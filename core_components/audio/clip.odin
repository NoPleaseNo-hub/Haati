package audio

// GUID-keyed clip cache, mirror of the engine's texture cache. A clip loads
// from its library ARTIFACT (float32 WAV with import settings baked in),
// never from the source file. Missing artifact: import on demand.

import "base:runtime"
import "core:encoding/uuid"
import "core:os"
import "core:strings"
import sdl "vendor:sdl3"
import mix "vendor:sdl3/mixer"
import engine "haati:engine"

// Clips larger than 2 MB (~11s stereo float32 WAV) stream from disk by default
// instead of stalling the main thread to predecode into uncompressed RAM.
STREAM_THRESHOLD_BYTES :: 2 * 1024 * 1024

Audio_Clip :: struct {
	guid:        engine.Asset_GUID,
	audio:       ^mix.Audio,
	frames:      i64,
	channels:    i32,
	sample_rate: i32,
	backing:     []u8,
}

clip_cache: map[engine.Asset_GUID]Audio_Clip

clip_load :: proc(guid: engine.Asset_GUID) -> (^Audio_Clip, bool) {
	if guid == {} do return nil, false
	if clip, ok := &clip_cache[guid]; ok do return clip, true
	if !_mixer_ensure() do return nil, false

	path, path_ok := engine.asset_pipeline_artifact_path(guid)
	if !path_ok {
		// Self-heal is editor-only (asset_pipeline_request_import is nil in a
		// game binary — a missing artifact there is a load error).
		src, src_ok := engine.asset_db_get_path(uuid.Identifier(guid))
		if !src_ok do return nil, false
		_ = engine.asset_pipeline_request_import(src, force = false)
		path, path_ok = engine.asset_pipeline_artifact_path(guid)
		if !path_ok do return nil, false
	}

	predecode := true
	in_vfs := engine.vfs_has_file(path)
	if !in_vfs {
		if fi, serr := os.stat(path, context.temp_allocator); serr == nil {
			if fi.size >= STREAM_THRESHOLD_BYTES {
				predecode = false
			}
		}
	}
	if src_path, sok := engine.asset_db_get_path(uuid.Identifier(guid)); sok {
		if settings, set_ok := engine.asset_pipeline_get_settings(src_path, context.temp_allocator); set_ok {
			if as, is_audio := settings.(AudioSettings); is_audio && as.stream_from_disk {
				predecode = false
			}
		}
	}

	audio: ^mix.Audio
	backing: []u8
	if in_vfs {
		// Zero-copy streaming fast-path: point SDL_mixer directly at the read-only mmapped `.pak`
		// view instead of duplicating multi-megabyte OGG/MP3 music tracks onto permanent heap RAM!
		if mm, mm_ok := engine.vfs_mmap_slice(path); mm_ok && len(mm) > 0 {
			if len(mm) >= STREAM_THRESHOLD_BYTES {
				predecode = false
			}
			if io := sdl.IOFromConstMem(raw_data(mm), uint(len(mm))); io != nil {
				audio = mix.LoadAudio_IO(_audio_state.mixer, io, predecode = predecode, closeio = true)
			}
		}
		if audio == nil {
			data, rerr := engine.vfs_read_entire_file(path, runtime.default_allocator())
			if rerr != nil || len(data) == 0 {
				if data != nil do delete(data, runtime.default_allocator())
				return nil, false
			}
			if len(data) >= STREAM_THRESHOLD_BYTES {
				predecode = false
			}
			io := sdl.IOFromConstMem(raw_data(data), uint(len(data)))
			if io == nil {
				delete(data, runtime.default_allocator())
				return nil, false
			}
			audio = mix.LoadAudio_IO(_audio_state.mixer, io, predecode = predecode, closeio = true)
			if audio == nil {
				delete(data, runtime.default_allocator())
				return nil, false
			}
			if predecode {
				delete(data, runtime.default_allocator())
			} else {
				backing = data
			}
		}
	} else {
		cpath := strings.clone_to_cstring(path, context.temp_allocator)
		audio = mix.LoadAudio(_audio_state.mixer, cpath, predecode = predecode)
	}
	if audio == nil do return nil, false

	spec: sdl.AudioSpec
	_ = mix.GetAudioFormat(audio, &spec)

	// Package-global state never borrows the caller's allocator.
	context.allocator = runtime.default_allocator()
	if clip_cache == nil do clip_cache = make(map[engine.Asset_GUID]Audio_Clip)
	clip_cache[guid] = Audio_Clip{
		guid        = guid,
		audio       = audio,
		frames      = i64(mix.GetAudioDuration(audio)),
		channels    = i32(spec.channels),
		sample_rate = i32(spec.freq),
		backing     = backing,
	}
	return &clip_cache[guid], true
}

// Reimport hook: a changed artifact evicts its clip so the next play loads
// the new master. Tracks may hold the dying mix.Audio — detach them first.
_clip_reimported :: proc(guid: engine.Asset_GUID) {
	if guid not_in clip_cache do return
	_detach_tracks_for_guid(guid, reset_started = true)
	clip_unload(guid)
}

clip_unload :: proc(guid: engine.Asset_GUID) {
	if clip, ok := &clip_cache[guid]; ok {
		_detach_tracks_for_guid(guid)
		mix.DestroyAudio(clip.audio)
		if clip.backing != nil {
			delete(clip.backing, runtime.default_allocator())
		}
		delete_key(&clip_cache, guid)
	}
}

clip_cache_shutdown :: proc() {
	_one_shots_clear(free_arrays = true)
	for _, &clip in clip_cache {
		mix.DestroyAudio(clip.audio)
		if clip.backing != nil {
			delete(clip.backing, runtime.default_allocator())
		}
	}
	delete(clip_cache)
	clip_cache = nil
}
