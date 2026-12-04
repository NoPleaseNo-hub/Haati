package audio_tests

// One-shot lifecycle: play_clip spawns a transient track, Generate drives
// the deviceless mixer through the clip, and the update sweep frees the
// finished track. Fades ride the same track APIs.

import "core:encoding/json"
import "core:encoding/uuid"
import "core:math"
import "core:os"
import "core:testing"
import mix "vendor:sdl3/mixer"
import "haati:engine"
import "haati:engine_editor/asset_pipeline"
import audio "haati:packages/audio"
import audio_editor "haati:packages/audio/editor"
import common "haati:tests/common"

@(private = "file")
_write_test_wav :: proc(path: string) -> bool {
	SAMPLE_RATE :: 22050
	FRAMES :: 2205
	AMPLITUDE :: 0.5
	data_size := u32(FRAMES * 2)
	out := make([dynamic]u8, 0, int(data_size) + 44, context.temp_allocator)
	w_u16 :: proc(out: ^[dynamic]u8, v: u16) { append(out, u8(v), u8(v >> 8)) }
	w_u32 :: proc(out: ^[dynamic]u8, v: u32) {
		append(out, u8(v), u8(v >> 8), u8(v >> 16), u8(v >> 24))
	}
	append(&out, "RIFF")
	w_u32(&out, 36 + data_size)
	append(&out, "WAVE")
	append(&out, "fmt ")
	w_u32(&out, 16)
	w_u16(&out, 1)
	w_u16(&out, 1)
	w_u32(&out, SAMPLE_RATE)
	w_u32(&out, SAMPLE_RATE * 2)
	w_u16(&out, 2)
	w_u16(&out, 16)
	append(&out, "data")
	w_u32(&out, data_size)
	for i in 0 ..< FRAMES {
		s := AMPLITUDE * math.sin(2 * math.PI * 440 * f64(i) / SAMPLE_RATE)
		v := i16(s * 32767)
		w_u16(&out, u16(v))
	}
	return os.write_entire_file(path, out[:]) == nil
}

@(test)
test_one_shot_lifecycle :: proc(t: ^testing.T) {
	tc := new(common.TestCtx)
	defer free(tc)
	common.setup(tc)
	audio_editor.audio_importers_init()
	context.user_ptr = &tc.uc
	defer common.teardown(tc)
	audio.mixer_init_headless()

	src_dir :: "haati/tests/fixtures/_audio_shot_tmp"
	wav :: src_dir + "/probe.wav"
	os.make_directory(src_dir)
	testing.expect(t, _write_test_wav(wav))
	defer {
		audio.clip_cache_shutdown()
		os.remove(wav)
		os.remove(wav + ".meta")
		os.remove(src_dir)
		common.remove_tree("library")
	}

	asset_pipeline.asset_pipeline_init()
	asset_pipeline.asset_pipeline_ensure_import_meta(wav)
	Meta :: struct {
		guid: string,
	}
	meta: Meta
	meta_data, _ := os.read_entire_file(wav + ".meta", context.temp_allocator)
	testing.expect(t, json.unmarshal(meta_data, &meta, allocator = context.temp_allocator) == nil)
	raw_guid, _ := uuid.read(meta.guid)
	guid := engine.Asset_GUID(raw_guid)
	testing.expect(t, asset_pipeline.asset_pipeline_import_asset(wav))

	// Spawn a 2D one-shot and a spatial one (no listener: it plays centered).
	testing.expect(t, audio.play_clip(guid, 0.8), "2D one-shot starts")
	testing.expect(t, audio.play_clip_at_point(guid, {5, 0, 0}), "spatial one-shot starts")
	testing.expect_value(t, len(audio._one_shots), 2)

	// Drive the deviceless mixer through the whole clip (0.1 s), then let
	// the update sweep reap the finished tracks.
	mixer := audio._audio_state.mixer
	buf: [16384]u8
	for _ in 0 ..< 200 {
		if mix.Generate(mixer, raw_data(buf[:]), i32(len(buf))) <= 0 do break
		still := false
		for shot in audio._one_shots {
			if mix.TrackPlaying(shot.track) do still = true
		}
		if !still do break
	}
	audio.audio_update(1.0 / 60.0)
	testing.expect_value(t, len(audio._one_shots), 0)

	// Fade smoke test: a faded stop keeps the track playing while it fades.
	owner := engine.transform_new("Speaker")
	_, ptr := engine.transform_add_comp(owner, .AudioSource)
	src := cast(^audio.AudioSource)ptr
	src.clip = guid
	testing.expect(t, audio.audio_play(src, fade_in_ms = 20), "fade-in play starts")
	audio.audio_stop(src, fade_out_ms = 30)
	testing.expect(t, audio.audio_is_playing(src), "faded stop is still audible")
	audio.audio_stop(src)
	testing.expect(t, !audio.audio_is_playing(src), "hard stop is immediate")
}

@(test)
test_one_shot_pool_cap_stealing_and_shutdown :: proc(t: ^testing.T) {
	tc := new(common.TestCtx)
	defer free(tc)
	common.setup(tc)
	audio_editor.audio_importers_init()
	context.user_ptr = &tc.uc
	defer common.teardown(tc)
	audio.mixer_init_headless()

	src_dir :: "haati/tests/fixtures/_audio_cap_tmp"
	wav :: src_dir + "/cap.wav"
	os.make_directory(src_dir)
	testing.expect(t, _write_test_wav(wav))
	defer {
		audio.clip_cache_shutdown()
		os.remove(wav)
		os.remove(wav + ".meta")
		os.remove(src_dir)
		common.remove_tree("library")
	}

	asset_pipeline.asset_pipeline_init()
	asset_pipeline.asset_pipeline_ensure_import_meta(wav)
	Meta :: struct { guid: string }
	meta: Meta
	meta_data, _ := os.read_entire_file(wav + ".meta", context.temp_allocator)
	testing.expect(t, json.unmarshal(meta_data, &meta, allocator = context.temp_allocator) == nil)
	raw_guid, _ := uuid.read(meta.guid)
	guid := engine.Asset_GUID(raw_guid)
	testing.expect(t, asset_pipeline.asset_pipeline_import_asset(wav))

	// Play and finish 10 one-shots to populate _free_one_shot_tracks
	for _ in 0 ..< 10 {
		testing.expect(t, audio.play_clip(guid, 0.5), "pool seed one-shot should start")
	}
	mixer := audio._audio_state.mixer
	buf: [16384]u8
	for _ in 0 ..< 200 {
		if mix.Generate(mixer, raw_data(buf[:]), i32(len(buf))) <= 0 do break
		still := false
		for shot in audio._one_shots {
			if mix.TrackPlaying(shot.track) do still = true
		}
		if !still do break
	}
	audio.audio_update(1.0 / 60.0)
	testing.expect_value(t, len(audio._one_shots), 0)
	testing.expect_value(t, len(audio._free_one_shot_tracks), 10)

	// Fire 100 rapid one-shots with ascending gain so quietest voices (0.01..0.36) get stolen at cap=64
	for i in 0 ..< 100 {
		vol := f32(i + 1) * 0.01
		testing.expect(t, audio.play_clip(guid, vol), "rapid one-shot should start or steal")
	}
	testing.expect(t, len(audio._one_shots) == audio.MAX_ONE_SHOT_VOICES, "active one-shots must cap at MAX_ONE_SHOT_VOICES (64)")
	for shot in audio._one_shots {
		testing.expectf(t, shot.volume >= 0.365, "quietest one-shots should have been stolen, kept vol=%.2f", shot.volume)
	}

	audio.clip_cache_shutdown()
	testing.expect_value(t, len(audio._one_shots), 0)
	testing.expect_value(t, len(audio._free_one_shot_tracks), 0)
}
