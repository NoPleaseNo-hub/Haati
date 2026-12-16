package audio_editor

// Audio preview pane: transport + waveform in the Project Inspector's
// bottom Preview section for any audio source file. The waveform renders
// the ARTIFACT (mastered PCM), downsampled to a min/max envelope per
// column, cached per guid and evicted on reimport. Clicking the waveform
// seeks (starting playback when stopped).

import "base:runtime"
import "core:fmt"
import "core:strings"
import "core:sync"
import im "haati:external/odin-imgui"
import "haati:editor/inspector"
import hooks "haati:editor/plugin_hooks"
import engine "haati:engine"
import audio "haati:packages/audio"

// order=1 runs after editor_init (order=0), which creates the registry maps.
@(phase={key=engine.Phase.EditorInit, order=1, mode=Editor})
audio_editor_install :: proc() {
	inspector.mapAssetPreview[".mp3"]  = _draw_audio_preview
	inspector.mapAssetPreview[".wav"]  = _draw_audio_preview
	inspector.mapAssetPreview[".ogg"]  = _draw_audio_preview
	inspector.mapAssetPreview[".flac"] = _draw_audio_preview
	inspector.add_asset_wrapper("audio", _audio_settings_extras)
	engine.asset_pipeline_add_reimport_hook(_wave_evict)
	hooks.audio = hooks.Audio_Preview_Hooks{
		preview_playing  = audio.preview_playing,
		preview_play     = audio.preview_play,
		preview_stop     = audio.preview_stop,
		decode_file_f32  = _hook_decode_file_f32,
		probe_audio_file = _hook_probe_audio_file,
		set_play_paused  = audio.audio_set_play_paused,
	}
}

@(private = "file")
_hook_probe_audio_file :: proc(path: string) -> hooks.Audio_Probe_Info {
	r := audio.probe_file_summary(path)
	return hooks.Audio_Probe_Info{
		duration_sec = r.duration_sec,
		sample_rate  = r.sample_rate,
		channels     = r.channels,
		waveform     = r.waveform,
		ok           = r.ok,
	}
}

@(private = "file")
_hook_decode_file_f32 :: proc(path: string, allocator: runtime.Allocator) -> (pcm: []f32, channels: int, freq: int, ok: bool) {
	data, spec, dok := audio.decode_file_f32(path, allocator)
	if !dok do return nil, 0, 0, false
	return data, int(spec.channels), int(spec.freq), true
}

// Asset-funnel wrapper: clip stats under the default import settings
// (from the waveform cache — no decode on draw).
_audio_settings_extras :: proc(ctx: ^inspector.Asset_Ctx) {
	inspector.draw(ctx) // Apply + the reflected AudioSettings
	sync.mutex_lock(&_wave_mu)
	wf, ok := _wave_cache[ctx.guid]
	sync.mutex_unlock(&_wave_mu)
	if ok && wf.rate > 0 {
		im.Separator()
		im.TextUnformatted(fmt.ctprintf("%d Hz, %.2f s", wf.rate, f64(wf.frames) / f64(wf.rate)))
	}
}

// --- Async waveform cache (off UI thread via job_system Background lane) -----

_WAVE_COLUMNS :: 512

_Waveform :: struct {
	mins, maxs: [_WAVE_COLUMNS]f32, // per-column envelope inline (value copy is thread/eviction safe!)
	frames:     i64,
	rate:       i32,
	failed:     bool,
}

@(private = "file")
_Wave_Decode_Job :: struct {
	guid: engine.Asset_GUID,
	path: string,
	gen:  u64,
}

@(private = "file") _wave_mu:        sync.Mutex
@(private = "file") _wave_cache:     map[engine.Asset_GUID]_Waveform
@(private = "file") _wave_in_flight: map[engine.Asset_GUID]u64
@(private = "file") _wave_gen:       u64 = 1

_wave_evict :: proc(guid: engine.Asset_GUID) {
	sync.mutex_lock(&_wave_mu)
	defer sync.mutex_unlock(&_wave_mu)
	_wave_gen += 1
	delete_key(&_wave_cache, guid)
	delete_key(&_wave_in_flight, guid)
}

@(phase={key=engine.Phase.EditorShutdown, mode=Editor})
audio_editor_shutdown :: proc() {
	sync.mutex_lock(&_wave_mu)
	defer sync.mutex_unlock(&_wave_mu)
	_wave_gen += 1
	delete(_wave_cache)
	_wave_cache = nil
	delete(_wave_in_flight)
	_wave_in_flight = nil
}

@(private = "file")
_wave_decode_worker :: proc(user_data: rawptr) {
	job := cast(^_Wave_Decode_Job)user_data
	if job == nil do return
	def_alloc := runtime.default_allocator()
	defer {
		delete(job.path, def_alloc)
		free(job, def_alloc)
	}

	wf := _Waveform{failed = true}
	if pcm, spec, dok := audio.decode_file_f32(job.path, def_alloc); dok && len(pcm) > 0 {
		defer delete(pcm, def_alloc)
		channels := max(int(spec.channels), 1)
		frames := len(pcm) / channels
		wf = _Waveform{
			frames = i64(frames),
			rate   = i32(spec.freq),
			failed = false,
		}
		for col in 0 ..< _WAVE_COLUMNS {
			lo := col * frames / _WAVE_COLUMNS
			hi := max((col + 1) * frames / _WAVE_COLUMNS, lo + 1)
			mn, mx: f32
			for f in lo ..< min(hi, frames) {
				for c in 0 ..< channels {
					s := pcm[f * channels + c]
					if s < mn do mn = s
					if s > mx do mx = s
				}
			}
			wf.mins[col] = mn
			wf.maxs[col] = mx
		}
	}

	sync.mutex_lock(&_wave_mu)
	defer sync.mutex_unlock(&_wave_mu)
	if cur_gen, has := _wave_in_flight[job.guid]; !has || cur_gen != job.gen {
		return
	}
	delete_key(&_wave_in_flight, job.guid)
	if _wave_cache == nil do _wave_cache = make(map[engine.Asset_GUID]_Waveform, 16, def_alloc)
	_wave_cache[job.guid] = wf
}

_waveform_get :: proc(guid: engine.Asset_GUID) -> (wf: _Waveform, ready: bool, pending: bool) {
	def_alloc := runtime.default_allocator()
	sync.mutex_lock(&_wave_mu)
	if cached, ok := _wave_cache[guid]; ok {
		sync.mutex_unlock(&_wave_mu)
		return cached, !cached.failed, false
	}
	if _, inflight := _wave_in_flight[guid]; inflight {
		sync.mutex_unlock(&_wave_mu)
		return {}, false, true
	}
	gen := _wave_gen
	sync.mutex_unlock(&_wave_mu)

	path, pok := engine.asset_pipeline_artifact_path(guid)
	if !pok || path == "" do return {}, false, false

	sync.mutex_lock(&_wave_mu)
	if cached, ok := _wave_cache[guid]; ok {
		sync.mutex_unlock(&_wave_mu)
		return cached, !cached.failed, false
	}
	if _, inflight := _wave_in_flight[guid]; inflight {
		sync.mutex_unlock(&_wave_mu)
		return {}, false, true
	}
	if _wave_gen != gen {
		gen = _wave_gen
	}
	if _wave_in_flight == nil do _wave_in_flight = make(map[engine.Asset_GUID]u64, 8, def_alloc)
	_wave_in_flight[guid] = gen
	sync.mutex_unlock(&_wave_mu)

	job := new(_Wave_Decode_Job, def_alloc)
	job^ = _Wave_Decode_Job{
		guid = guid,
		path = strings.clone(path, def_alloc),
		gen  = gen,
	}
	engine.job_dispatch(_wave_decode_worker, job, lane = .Background)
	return {}, false, true
}

// --- Pane --------------------------------------------------------------------

_draw_audio_preview :: proc(path: string) {
	raw_guid, gok := engine.asset_db_get_guid(path)
	if !gok do return
	guid := engine.Asset_GUID(raw_guid)

	playing := audio.preview_playing(guid)
	if playing {
		if im.Button("Stop") do audio.preview_stop()
	} else if im.Button("Play") {
		audio.preview_play(guid)
	}

	wf, wok, wpending := _waveform_get(guid)
	if wpending {
		im.SameLine()
		im.TextDisabled("Decoding waveform...")
		return
	}
	if !wok do return

	im.SameLine()
	pos_s := (playing && wf.rate > 0) ? f64(audio.preview_position()) / f64(wf.rate) : 0
	dur_s := wf.rate > 0 ? f64(wf.frames) / f64(wf.rate) : 0
	im.TextUnformatted(fmt.ctprintf("%.2f / %.2f s", pos_s, dur_s))

	avail := im.GetContentRegionAvail()
	if avail.x < 16 || avail.y < 16 do return
	im.InvisibleButton("##waveform", avail)
	r_min := im.GetItemRectMin()
	r_max := im.GetItemRectMax()
	w := r_max.x - r_min.x
	mid := (r_min.y + r_max.y) * 0.5
	half := (r_max.y - r_min.y) * 0.5

	dl := im.GetWindowDrawList()
	im.DrawList_AddRectFilled(dl, r_min, r_max, im.GetColorU32ImVec4(im.Vec4{0.1, 0.1, 0.1, 1}))
	wave_col := im.GetColorU32ImVec4(im.Vec4{0.55, 0.75, 0.4, 1})
	for col in 0 ..< _WAVE_COLUMNS {
		x := r_min.x + w * f32(col) / _WAVE_COLUMNS
		// The mastered artifact can exceed full scale (gain/normalize above
		// 1) — the display clips to the rect like any DAW.
		hi := clamp(wf.maxs[col], -1, 1)
		lo := clamp(wf.mins[col], -1, 1)
		im.DrawList_AddLine(dl,
			im.Vec2{x, mid - hi * half},
			im.Vec2{x, mid - lo * half},
			wave_col, 1)
	}
	if playing && wf.frames > 0 {
		px := r_min.x + w * f32(f64(audio.preview_position()) / f64(wf.frames))
		im.DrawList_AddLine(dl, im.Vec2{px, r_min.y}, im.Vec2{px, r_max.y},
			im.GetColorU32ImVec4(im.Vec4{1, 1, 1, 0.8}), 1)
	}

	// Click to seek while playing. A stopped preview stays stopped.
	if playing && im.IsItemClicked() && w > 0 {
		frac := clamp((im.GetMousePos().x - r_min.x) / w, 0, 1)
		audio.preview_seek(i64(f64(frac) * f64(wf.frames)))
	}
}
