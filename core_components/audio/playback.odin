package audio

// Playback: one lazily created SDL3_mixer device mixer, one track per
// playing AudioSource. Headless contexts (tests, tooling) fall back to a
// deviceless mixer — loading and decoding work, nothing is audible.
//
// The @(update) subscriber lands in the generated per-frame dispatcher, so
// sources tick in play mode (editor) and always (app), like Unity.

import "base:runtime"
import "core:fmt"
import "core:sync"
import sdl "vendor:sdl3"
import mix "vendor:sdl3/mixer"
import engine "haati:engine"

_audio_state: struct {
	lib_ready:      bool,
	mixer:          ^mix.Mixer,
	sample_rate_hz: u32,
}

audio_mixer_sample_rate :: proc() -> f32 {
	sr := sync.atomic_load_explicit(&_audio_state.sample_rate_hz, .Relaxed)
	if sr >= 8000 do return f32(sr)
	return 48000.0
}

_mix_lib_mu: sync.Mutex

_mix_lib_ensure :: proc() {
	sync.mutex_lock(&_mix_lib_mu)
	defer sync.mutex_unlock(&_mix_lib_mu)
	if _audio_state.lib_ready do return
	_audio_state.lib_ready = true
	if !mix.Init() {
		fmt.printf("[Audio] SDL3_mixer init failed: %s\n", sdl.GetError())
	}
}

// Tests/tooling: pin the process to a deviceless mixer before anything
// creates the device one. Loading works, mix.Generate drives playback,
// nothing is audible.
// Whoever asks for a mixer FIRST decides whether a playback device opens, and
// clip_load asks on its own through _mixer_ensure. So a test that opens a
// deviceless mixer in its own body is not enough: anything that loaded a clip
// earlier in the process already opened the device, and every later
// mixer_init_headless returns that one. Set this before any of it runs
// (audio/tests declares it at @(init)) and no device is ever opened.
@(private)
_force_deviceless: bool

// Never open a playback DEVICE in this process. A test binary says so once at
// startup: a device mixer is driven by its own audio callback, so mix.Generate
// pulls nothing from it and a test that steps a clip by hand hangs on tracks
// that never finish — besides playing the fixtures out loud.
audio_force_deviceless :: proc() {
	_force_deviceless = true
}

mixer_init_headless :: proc() -> bool {
	_force_deviceless = true
	if _audio_state.mixer != nil {
		audio_buses_ensure_groups(_audio_state.mixer)
		return true
	}
	_mix_lib_ensure()
	_audio_state.mixer = _create_deviceless_mixer()
	if _audio_state.mixer != nil {
		audio_buses_ensure_groups(_audio_state.mixer)
	}
	return _audio_state.mixer != nil
}

// CreateMixer requires an explicit spec (nil returns no mixer).
_create_deviceless_mixer :: proc() -> ^mix.Mixer {
	spec := sdl.AudioSpec{format = .F32, channels = 2, freq = 44100}
	m := mix.CreateMixer(&spec)
	if m != nil {
		sync.atomic_store_explicit(&_audio_state.sample_rate_hz, u32(spec.freq), .Relaxed)
	}
	return m
}

_mixer_ensure :: proc() -> bool {
	if _audio_state.mixer != nil {
		audio_buses_ensure_groups(_audio_state.mixer)
		return true
	}
	_mix_lib_ensure()
	m: ^mix.Mixer
	if !_force_deviceless do m = mix.CreateMixerDevice(sdl.AUDIO_DEVICE_DEFAULT_PLAYBACK, nil)
	if m == nil do m = _create_deviceless_mixer()
	_audio_state.mixer = m
	if m != nil {
		fmt_spec: sdl.AudioSpec
		if mix.GetMixerFormat(m, &fmt_spec) && fmt_spec.freq > 0 {
			sync.atomic_store_explicit(&_audio_state.sample_rate_hz, u32(fmt_spec.freq), .Relaxed)
		}
		audio_buses_ensure_groups(m)
	}
	return m != nil
}

// Start (or restart) the source's clip on its track.
audio_play :: proc(src: ^AudioSource, fade_in_ms: i64 = 0) -> bool {
	clip, ok := clip_load(src.clip)
	if !ok do return false
	audio_buses_ensure_groups(_audio_state.mixer)
	if src.track == nil {
		src.track = mix.CreateTrack(_audio_state.mixer)
		if src.track == nil do return false
	}
	if grp := audio_bus_group(src.bus); grp != nil {
		if !src._has_bound_bus || src._bound_bus != src.bus {
			_ = mix.SetTrackGroup(src.track, grp)
			src._bound_bus = src.bus
			src._has_bound_bus = true
		}
	}
	if src.lpf == nil {
		src.lpf = new(Audio_Atomic_Biquad, runtime.default_allocator())
	}
	audio_biquad_reset(src.lpf)
	_ = mix.SetTrackCookedCallback(src.track, transmute(mix.TrackMixCallback)_track_cooked_lpf_cb, src.lpf)
	if !mix.SetTrackAudio(src.track, clip.audio) do return false
	src._bound_clip = src.clip
	_ = mix.SetTrackLoops(src.track, src.loop ? -1 : 0)
	// Apply full 3D spatial attenuation, pan, occlusion, bus gain, and pitch BEFORE starting
	// playback so 3D sources never emit a 1-buffer full-volume unpanned pop on frame 0.
	source_apply_gains(src.track, src, 1)
	props: sdl.PropertiesID
	if fade_in_ms > 0 {
		props = sdl.CreateProperties()
		_ = sdl.SetNumberProperty(props, mix.PROP_PLAY_FADE_IN_MILLISECONDS_NUMBER, sdl.Sint64(fade_in_ms))
	}
	defer if props != 0 do sdl.DestroyProperties(props)
	if !mix.PlayTrack(src.track, props) do return false
	if _play_paused do _ = mix.PauseTrack(src.track)
	return true
}

audio_stop :: proc(src: ^AudioSource, fade_out_ms: i64 = 0) {
	if src.track == nil do return
	frames: sdl.Sint64
	if fade_out_ms > 0 do frames = mix.TrackMSToFrames(src.track, sdl.Sint64(fade_out_ms))
	_ = mix.StopTrack(src.track, frames)
}

audio_is_playing :: proc(src: ^AudioSource) -> bool {
	return src.track != nil && bool(mix.TrackPlaying(src.track))
}

// --- One-shots ---------------------------------------------------------------

// Fire-and-forget transient tracks — no component owns them, the update
// sweep frees each one when its playback ends.

_One_Shot :: struct {
	track:    ^mix.Track,
	guid:     engine.Asset_GUID,
	position: [3]f32,
	volume:   f32,
	pitch:    f32,
	bus:      Audio_Bus_Kind,
	spatial:  bool,
}

_one_shots: [dynamic]_One_Shot

// The last known listener (refreshed by audio_update) — lets a one-shot
// spatialize on its very first frame.
_listener: struct {
	pos: [3]f32,
	rot: [4]f32,
	ok:  bool,
}

// 2D one-shot at plain volume, optional pitch & bus.
play_clip :: proc(guid: engine.Asset_GUID, volume: f32 = 1, pitch: f32 = 1, bus: Audio_Bus_Kind = .SFX) -> bool {
	return _one_shot_start(guid, {}, volume, pitch, bus, spatial = false)
}

// Unity's PlayClipAtPoint: a one-shot spatialized at a world position
// (full blend, default 1/500 distances), honoring pitch and mixer bus.
play_clip_at_point :: proc(guid: engine.Asset_GUID, position: [3]f32, volume: f32 = 1, pitch: f32 = 1, bus: Audio_Bus_Kind = .SFX) -> bool {
	return _one_shot_start(guid, position, volume, pitch, bus, spatial = true)
}

MAX_ONE_SHOT_VOICES :: 64

_free_one_shot_tracks: [dynamic]^mix.Track

_one_shot_spatial :: proc(shot: ^_One_Shot) -> Spatial_Gains {
	if shot.spatial && _listener.ok {
		return spatial_gains(_listener.pos, _listener.rot, shot.position, 1, 500, 1)
	}
	return Spatial_Gains{1, 1, 1}
}

_one_shot_apply :: proc(shot: ^_One_Shot) {
	sp := _one_shot_spatial(shot)
	_ = mix.SetTrackGain(shot.track, shot.volume * sp.gain * audio_bus_effective_gain(shot.bus))
	stereo := mix.StereoGains{sp.left, sp.right}
	_ = mix.SetTrackStereo(shot.track, &stereo)
	_ = mix.SetTrackFrequencyRatio(shot.track, clamp(shot.pitch > 0 ? shot.pitch : 1.0, 0.05, 8.0))
}

_one_shot_release_track :: proc(track: ^mix.Track) {
	if track == nil do return
	_ = mix.StopTrack(track, 0)
	_ = mix.SetTrackAudio(track, nil)
	_ = mix.SetTrackLoops(track, 0)
	_ = mix.SetTrackGain(track, 1.0)
	_ = mix.SetTrackFrequencyRatio(track, 1.0)
	_ = mix.SetTrackStereo(track, nil)
	_ = mix.SetTrackCookedCallback(track, nil, nil)
	if len(_free_one_shot_tracks) < MAX_ONE_SHOT_VOICES {
		prev_alloc := context.allocator
		context.allocator = runtime.default_allocator()
		defer context.allocator = prev_alloc
		append(&_free_one_shot_tracks, track)
	} else {
		mix.DestroyTrack(track)
	}
}

_one_shot_reap_finished :: proc(apply_active := false) {
	for i := 0; i < len(_one_shots); {
		shot := &_one_shots[i]
		if !mix.TrackPlaying(shot.track) && !mix.TrackPaused(shot.track) {
			_one_shot_release_track(shot.track)
			ordered_remove(&_one_shots, i)
			continue
		}
		if apply_active do _one_shot_apply(shot)
		i += 1
	}
}

_one_shot_start :: proc(guid: engine.Asset_GUID, position: [3]f32, volume: f32, pitch: f32 = 1, bus: Audio_Bus_Kind = .SFX, spatial: bool = false) -> bool {
	clip, ok := clip_load(guid)
	if !ok do return false
	_one_shot_reap_finished()
	if len(_one_shots) >= MAX_ONE_SHOT_VOICES {
		victim_idx := 0
		best_gain := max(f32)
		for &s, idx in _one_shots {
			eff := s.volume * _one_shot_spatial(&s).gain
			if eff < best_gain {
				best_gain = eff
				victim_idx = idx
			}
		}
		victim := _one_shots[victim_idx]
		ordered_remove(&_one_shots, victim_idx)
		_one_shot_release_track(victim.track)
	}
	track: ^mix.Track
	if len(_free_one_shot_tracks) > 0 {
		track = pop(&_free_one_shot_tracks)
	} else {
		track = mix.CreateTrack(_audio_state.mixer)
	}
	if track == nil do return false
	if grp := audio_bus_group(bus); grp != nil {
		_ = mix.SetTrackGroup(track, grp)
	}
	if !mix.SetTrackAudio(track, clip.audio) {
		mix.DestroyTrack(track)
		return false
	}
	_ = mix.SetTrackLoops(track, 0)
	// Apply gain, pitch, and stereo pan BEFORE starting playback so recycled spatial tracks
	// never emit a 1-buffer full-volume/unpanned pop.
	shot := _One_Shot{track, guid, position, volume, pitch > 0 ? pitch : 1.0, bus, spatial}
	_one_shot_apply(&shot)
	if !mix.PlayTrack(track, 0) {
		_ = mix.SetTrackAudio(track, nil)
		mix.DestroyTrack(track)
		return false
	}
	if _play_paused do _ = mix.PauseTrack(track)
	context.allocator = runtime.default_allocator()
	append(&_one_shots, shot)
	return true
}

_one_shots_detach_guid :: proc(guid: engine.Asset_GUID) {
	for i := 0; i < len(_one_shots); {
		shot := &_one_shots[i]
		if guid == {} || shot.guid == guid {
			_one_shot_release_track(shot.track)
			ordered_remove(&_one_shots, i)
			continue
		}
		i += 1
	}
}

_one_shots_clear :: proc(free_arrays: bool = false) {
	context.allocator = runtime.default_allocator()
	for shot in _one_shots {
		if shot.track != nil {
			_ = mix.StopTrack(shot.track, 0)
			_ = mix.SetTrackAudio(shot.track, nil)
			mix.DestroyTrack(shot.track)
		}
	}
	clear(&_one_shots)
	for track in _free_one_shot_tracks {
		if track != nil {
			_ = mix.StopTrack(track, 0)
			_ = mix.SetTrackAudio(track, nil)
			mix.DestroyTrack(track)
		}
	}
	clear(&_free_one_shot_tracks)
	if free_arrays {
		delete(_one_shots)
		_one_shots = {}
		delete(_free_one_shot_tracks)
		_free_one_shot_tracks = {}
	}
}

// Inspector action buttons — auditioning a source without entering play
// mode (the editor's generated registration wires these to the component).

@(inspector_button={label="Play", row=0})
audio_btn_play :: proc(src: ^AudioSource) {
	_ = audio_play(src)
}

@(inspector_button={label="Stop", row=0})
audio_btn_stop :: proc(src: ^AudioSource) {
	audio_stop(src)
}

// --- Asset preview ---------------------------------------------------------

// One shared preview track, independent of any component — the asset
// inspector's Play button.

_preview_track: ^mix.Track
_preview_guid: engine.Asset_GUID

preview_play :: proc(guid: engine.Asset_GUID) -> bool {
	clip, ok := clip_load(guid)
	if !ok do return false
	audio_buses_ensure_groups(_audio_state.mixer)
	if _preview_track == nil {
		_preview_track = mix.CreateTrack(_audio_state.mixer)
		if _preview_track == nil do return false
	}
	if grp := audio_bus_group(.UI); grp != nil {
		_ = mix.SetTrackGroup(_preview_track, grp)
	}
	if !mix.SetTrackAudio(_preview_track, clip.audio) do return false
	_ = mix.SetTrackGain(_preview_track, audio_bus_effective_gain(.UI))
	_preview_guid = guid
	return mix.PlayTrack(_preview_track, 0)
}

preview_sync_bus_gain :: proc() {
	if _preview_track != nil && bool(mix.TrackPlaying(_preview_track)) {
		_ = mix.SetTrackGain(_preview_track, audio_bus_effective_gain(.UI))
	}
}

audio_voice_stats :: proc() -> (one_shots, managed_voices: int, listener_ok: bool, listener_pos: [3]f32) {
	mv := 0
	for &v in _managed_voices {
		if v.active do mv += 1
	}
	return len(_one_shots), mv, _listener.ok, _listener.pos
}

preview_stop :: proc() {
	if _preview_track != nil do _ = mix.StopTrack(_preview_track, 0)
}

// True only while THIS asset previews — the pane's playhead check.
preview_playing :: proc(guid := engine.Asset_GUID{}) -> bool {
	if _preview_track == nil || !mix.TrackPlaying(_preview_track) do return false
	return guid == {} || guid == _preview_guid
}

// Playhead in sample frames of the previewed clip.
preview_position :: proc() -> i64 {
	if _preview_track == nil do return 0
	return i64(mix.GetTrackPlaybackPosition(_preview_track))
}

preview_seek :: proc(frames: i64) {
	if _preview_track != nil do _ = mix.SetTrackPlaybackPosition(_preview_track, frames)
}

@(update={order=3})
audio_update :: proc(dt: f32) {
	context.allocator = runtime.default_allocator()
	w := engine.ctx_world()
	if w == nil do return

	// The ear: the first enabled AudioListener with a live transform.
	_listener.ok = false
	_listener.rot = engine.QUAT_IDENTITY
	if lpool := audio_listeners(w); lpool != nil {
		lit := engine.pool_iterator(lpool)
		for l, _ in engine.pool_next(&lit) {
			if !l.enabled || !engine.pool_valid(&w.transforms, engine.Handle(l.owner)) do continue
			lw := engine.transform_world(l.owner)
			_listener.pos = lw.position
			_listener.rot = lw.rotation
			_listener.ok = true
			break
		}
	}

	// One-shots & controllable script voices: reap the finished, respatialize the rest.
	_one_shot_reap_finished(apply_active = true)
	_managed_voices_update()

	audio_buses_step(dt, from_play_tick = true)
	audio_step_multicore_occlusion(w, _listener.pos, dt)

	pool := audio_sources(w)
	if pool == nil do return
	it := engine.pool_iterator(pool)
	for src, _ in engine.pool_next(&it) {
		if !engine.pool_valid(&w.transforms, engine.Handle(src.owner)) do continue
		if !src.enabled {
			// Unity: a disabled source stops, and play-on-awake replays on
			// re-enable.
			if src.started {
				audio_stop(src)
				src.started = false
			}
			continue
		}
		if src.play_on_awake && !src.started {
			src.started = true
			audio_play(src)
		}
		if src.track == nil do continue

		// Live controls apply every frame — inspector edits (including bus changes) are audible.
		source_apply_gains(src.track, src, 1)
	}
}

// Writes a source's live controls onto ONE mixer track: volume × `weight` ×
// spatial attenuation (mute wins), stereo pan, pitch. The source's own track
// passes weight 1; the timeline's per-clip voices pass the clip weight, which
// is what makes an overlap a crossfade and an ease a fade.
source_apply_gains :: proc(track: ^mix.Track, src: ^AudioSource, weight: f32) {
	if track == nil do return
	sp := Spatial_Gains{1, 1, 1}
	if _listener.ok && src.spatial_blend > 0 {
		sw := engine.transform_world(src.owner)
		sp = spatial_gains(_listener.pos, _listener.rot, sw.position,
			src.min_distance, src.max_distance, src.spatial_blend, src.rolloff_mode)
	}
	air_hz := src.air_absorption ? audio_air_absorption_cutoff_hz(src.last_distance) : f32(22000.0)
	occ_gain, _ := audio_compute_acoustics_gain_and_cutoff(
		src.occlusion_factor,
		src.diffraction_factor,
		src.room_enclosure,
		air_hz,
		src.occlusion_lowpass_hz,
	)
	bus_gain := audio_bus_effective_gain(src.bus)
	if grp := audio_bus_group(src.bus); grp != nil {
		if track == src.track {
			if !src._has_bound_bus || src._bound_bus != src.bus {
				_ = mix.SetTrackGroup(track, grp)
				src._bound_bus = src.bus
				src._has_bound_bus = true
			}
		} else if v, ok := &_active_voices[track]; ok {
			if !v.has_bus || v.bus != src.bus {
				_ = mix.SetTrackGroup(track, grp)
				v.bus = src.bus
				v.has_bus = true
			}
		} else {
			_ = mix.SetTrackGroup(track, grp)
		}
	}
	gain := src.mute ? 0 : src.volume * weight * sp.gain * bus_gain * occ_gain
	_ = mix.SetTrackGain(track, gain)
	stereo := mix.StereoGains{sp.left, sp.right}
	_ = mix.SetTrackStereo(track, &stereo)
	_ = mix.SetTrackFrequencyRatio(track, max(src.pitch, 0.01))
}

_Active_Voice :: struct {
	guid:    engine.Asset_GUID,
	bus:     Audio_Bus_Kind,
	has_bus: bool,
}

// Active external/sequencer voices tracked so asset reimport (`_clip_reimported`),
// `clip_unload`, and `audio_shutdown` can stop & detach `mix.Audio` before destroying
// the audio clip (prevents audio-thread UAF!), and so bus group binding only happens
// when the bus changes instead of contending on SDL3_mixer's mutex every frame.
@(private = "package")
_active_voices: map[^mix.Track]_Active_Voice

@(private = "package")
_voices_detach_guid :: proc(guid: engine.Asset_GUID) {
	for tr, v in _active_voices {
		if tr == nil do continue
		if guid == {} || v.guid == guid {
			_ = mix.StopTrack(tr, 0)
			_ = mix.SetTrackAudio(tr, nil)
		}
	}
}

// Detaches every live track (preview, one-shots, sequencer voices, and world AudioSources)
// referencing `guid` (or all clips when `guid == {}`) before destroying `mix.Audio`.
@(private = "package")
_detach_tracks_for_guid :: proc(guid: engine.Asset_GUID, reset_started := false) {
	if _preview_track != nil && (guid == {} || _preview_guid == guid) {
		_ = mix.StopTrack(_preview_track, 0)
		_ = mix.SetTrackAudio(_preview_track, nil)
		if guid == _preview_guid do _preview_guid = {}
	}
	_one_shots_detach_guid(guid)
	_managed_voices_detach_guid(guid)
	_voices_detach_guid(guid)
	if w := engine.ctx_world(); w != nil {
		if pool := audio_sources(w); pool != nil {
			it := engine.pool_iterator(pool)
			for src, _ in engine.pool_next(&it) {
				if src.track == nil do continue
				if guid != {} && src.clip != guid && src._bound_clip != guid do continue
				_ = mix.StopTrack(src.track, 0)
				_ = mix.SetTrackAudio(src.track, nil)
				src._bound_clip = {}
				if reset_started do src.started = false
			}
		}
	}
}

// A fresh mixer track playing `guid` from `seconds` in, or nil. The
// timeline's clip voices are made here; call `voice_destroy` when done.
// When `src != nil`, initial gain/pan/bus routing is applied BEFORE `PlayTrack`
// so muted, occluded, or eased-in clips never emit a frame-0 full-volume pop.
voice_start :: proc(guid: engine.Asset_GUID, seconds: f32, src: ^AudioSource = nil, weight: f32 = 1.0) -> ^mix.Track {
	clip, ok := clip_load(guid)
	if !ok do return nil
	if !_mixer_ensure() do return nil
	track := mix.CreateTrack(_audio_state.mixer)
	if track == nil do return nil
	if !mix.SetTrackAudio(track, clip.audio) {
		mix.DestroyTrack(track)
		return nil
	}
	// Configure gains/bus/pan BEFORE PlayTrack (no frame-0 full-volume pop), and pass
	// start offset via SDL3_mixer play options so PlayTrack begins at `seconds` instead of t=0.
	if src != nil {
		source_apply_gains(track, src, weight)
	}
	play_opts: sdl.PropertiesID = 0
	if seconds > 0 {
		play_opts = sdl.CreateProperties()
		if play_opts != 0 {
			_ = sdl.SetNumberProperty(play_opts, mix.PROP_PLAY_START_MILLISECOND_NUMBER, sdl.Sint64(seconds * 1000))
		}
	}
	defer if play_opts != 0 {
		sdl.DestroyProperties(play_opts)
	}
	if !mix.PlayTrack(track, play_opts) {
		mix.DestroyTrack(track)
		return nil
	}
	if _play_paused do _ = mix.PauseTrack(track)
	prev_a := context.allocator
	context.allocator = runtime.default_allocator()
	if _active_voices == nil do _active_voices = make(map[^mix.Track]_Active_Voice, 16)
	_active_voices[track] = _Active_Voice{guid = guid}
	context.allocator = prev_a
	return track
}

voice_destroy :: proc(track: ^mix.Track) {
	if track == nil do return
	delete_key(&_active_voices, track)
	_ = mix.StopTrack(track, 0)
	_ = mix.SetTrackAudio(track, nil)
	mix.DestroyTrack(track)
}

voice_seek :: proc(track: ^mix.Track, seconds: f32) {
	frames := mix.TrackMSToFrames(track, sdl.Sint64(seconds * 1000))
	_ = mix.SetTrackPlaybackPosition(track, frames)
}

// Playhead in seconds into the voice's clip.
voice_position :: proc(track: ^mix.Track) -> f32 {
	if track == nil do return 0
	return f32(mix.TrackFramesToMS(track, mix.GetTrackPlaybackPosition(track))) / 1000
}

// Syncs bus/mute/volume gains onto every live world AudioSource track (used by the Audio Mixer in Edit Mode).
audio_sync_all_source_gains :: proc(w: ^engine.World) -> (any_playing: bool) {
	if w == nil do return false
	pool := audio_sources(w)
	if pool == nil do return false
	it := engine.pool_iterator(pool)
	for src, _ in engine.pool_next(&it) {
		if src.track == nil do continue
		source_apply_gains(src.track, src, 1)
		if audio_is_playing(src) do any_playing = true
	}
	return any_playing
}

@(private = "file")
_play_paused: bool

// Pauses or resumes all active Play-Mode mixer tracks (AudioSources, one-shots,
// timeline voices, and non-user-paused managed script voices) when the editor
// pauses/resumes simulation.
audio_set_play_paused :: proc(paused: bool) {
	if _play_paused == paused do return
	_play_paused = paused
	if _audio_state.mixer == nil do return

	if w := engine.ctx_world(); w != nil {
		if pool := audio_sources(w); pool != nil {
			it := engine.pool_iterator(pool)
			for src, _ in engine.pool_next(&it) {
				if src.track == nil do continue
				if paused {
					if mix.TrackPlaying(src.track) do _ = mix.PauseTrack(src.track)
				} else {
					if mix.TrackPaused(src.track) do _ = mix.ResumeTrack(src.track)
				}
			}
		}
	}
	for &shot in _one_shots {
		if shot.track == nil do continue
		if paused {
			if mix.TrackPlaying(shot.track) do _ = mix.PauseTrack(shot.track)
		} else {
			if mix.TrackPaused(shot.track) do _ = mix.ResumeTrack(shot.track)
		}
	}
	for tr, _ in _active_voices {
		if tr == nil do continue
		if paused {
			if mix.TrackPlaying(tr) do _ = mix.PauseTrack(tr)
		} else {
			if mix.TrackPaused(tr) do _ = mix.ResumeTrack(tr)
		}
	}
	for &v in _managed_voices {
		if !v.active || v.track == nil || v.paused do continue
		if paused {
			if mix.TrackPlaying(v.track) do _ = mix.PauseTrack(v.track)
		} else {
			if mix.TrackPaused(v.track) do _ = mix.ResumeTrack(v.track)
		}
	}
}

@(phase={key=EnteredPlayMode})
audio_entering_play_mode :: proc() {
	_play_paused = false
	if _preview_track != nil {
		_ = mix.StopTrack(_preview_track, 0)
		_ = mix.SetTrackAudio(_preview_track, nil)
		_preview_guid = {}
	}
	_one_shots_clear(free_arrays = false)
	_managed_voices_clear()
	_listener = {rot = engine.QUAT_IDENTITY}
	if _audio_state.mixer != nil do _ = mix.StopAllTracks(_audio_state.mixer, 0)
	if w := engine.ctx_world(); w != nil {
		if pool := audio_sources(w); pool != nil {
			it := engine.pool_iterator(pool)
			for src, _ in engine.pool_next(&it) {
				src.started = false
			}
		}
	}
	audio_buses_snapshot_play_mode()
	audio_buses_reset_runtime()
}

@(phase={key=ExitingPlayMode})
audio_exiting_play_mode :: proc() {
	_play_paused = false
	_one_shots_clear(free_arrays = true)
	_managed_voices_clear()
	_listener = {rot = engine.QUAT_IDENTITY}
	audio_buses_restore_play_mode()
	audio_buses_reset_runtime()
	if _audio_state.mixer != nil do _ = mix.StopAllTracks(_audio_state.mixer, 0)
}

@(phase={key=Shutdown})
audio_shutdown :: proc() {
	// 1. Stop, clear cooked callbacks, and destroy any live world AudioSource tracks first
	//    so audio threads cannot touch freed AudioSource.lpf or clip audio buffers.
	if w := engine.ctx_world(); w != nil {
		if pool := audio_sources(w); pool != nil {
			it := engine.pool_iterator(pool)
			for src, _ in engine.pool_next(&it) {
				_destroy_track(src)
			}
		}
	}
	if _preview_track != nil {
		_ = mix.StopTrack(_preview_track, 0)
		_ = mix.SetTrackAudio(_preview_track, nil)
		mix.DestroyTrack(_preview_track)
		_preview_track = nil
		_preview_guid  = {}
	}
	_voices_detach_guid({})
	delete(_active_voices)
	_active_voices = nil
	_managed_voices_clear()
	_one_shots_clear(free_arrays = true)
	audio_buses_destroy_groups()
	// 2. Destroy the mixer BEFORE destroying cached clips so the audio device/callback
	//    thread is completely stopped and joined before any mix.Audio or streaming backing is freed.
	if _audio_state.mixer != nil {
		mix.DestroyMixer(_audio_state.mixer)
		_audio_state.mixer = nil
	}
	clip_cache_shutdown()
	if _audio_state.lib_ready {
		mix.Quit()
		_audio_state.lib_ready = false
	}
	_audio_state = {}
}

// --- Controllable Generational Script Voice Handles (audio.play_2d / play_3d_handle) ---

MAX_MANAGED_VOICES :: 64

_Managed_Voice :: struct {
	track:    ^mix.Track,
	guid:     engine.Asset_GUID,
	position: [3]f32,
	volume:   f32,
	pitch:    f32,
	bus:      Audio_Bus_Kind,
	gen:      u16,
	active:   bool,
	spatial:  bool,
	loop:     bool,
	paused:   bool,
}

@(private = "file")
_managed_voices: [MAX_MANAGED_VOICES]_Managed_Voice

@(private = "file")
_managed_voice_pack :: #force_inline proc(slot: int, gen: u16) -> u32 {
	return (u32(gen) << 16) | u32(slot + 1)
}

@(private = "file")
_managed_voice_get :: proc(handle: u32) -> ^_Managed_Voice {
	if handle == 0 do return nil
	slot := int(handle & 0xFFFF) - 1
	gen  := u16(handle >> 16)
	if slot < 0 || slot >= MAX_MANAGED_VOICES do return nil
	v := &_managed_voices[slot]
	if !v.active || v.gen != gen || v.track == nil do return nil
	return v
}

@(private = "file")
_managed_voice_apply :: proc(v: ^_Managed_Voice) {
	if v == nil || v.track == nil do return
	sp := Spatial_Gains{1, 1, 1}
	if v.spatial && _listener.ok {
		sp = spatial_gains(_listener.pos, _listener.rot, v.position, 1, 500, 1)
	}
	_ = mix.SetTrackGain(v.track, v.volume * sp.gain * audio_bus_effective_gain(v.bus))
	stereo := mix.StereoGains{sp.left, sp.right}
	_ = mix.SetTrackStereo(v.track, &stereo)
	_ = mix.SetTrackFrequencyRatio(v.track, clamp(v.pitch > 0 ? v.pitch : 1.0, 0.05, 8.0))
}

@(private = "file")
_managed_voice_release :: proc(v: ^_Managed_Voice) {
	if v == nil do return
	if v.track != nil {
		_one_shot_release_track(v.track)
		v.track = nil
	}
	v.active = false
	v.paused = false
	v.guid = {}
	v.gen += 1
	if v.gen == 0 do v.gen = 1
}

@(private = "package")
_managed_voices_update :: proc() {
	for &v in _managed_voices {
		if !v.active do continue
		if v.track == nil || (!v.paused && !_play_paused && !mix.TrackPlaying(v.track) && !mix.TrackPaused(v.track)) {
			_managed_voice_release(&v)
			continue
		}
		_managed_voice_apply(&v)
	}
}

@(private = "package")
_managed_voices_detach_guid :: proc(guid: engine.Asset_GUID) {
	for &v in _managed_voices {
		if !v.active do continue
		if guid == {} || v.guid == guid {
			_managed_voice_release(&v)
		}
	}
}

@(private = "package")
_managed_voices_clear :: proc() {
	for &v in _managed_voices {
		if v.track != nil {
			_ = mix.StopTrack(v.track, 0)
			_ = mix.SetTrackAudio(v.track, nil)
			mix.DestroyTrack(v.track)
			v.track = nil
		}
		v.active = false
		v.paused = false
		v.guid = {}
		v.gen += 1
		if v.gen == 0 do v.gen = 1
	}
}

voice_play_managed :: proc(guid: engine.Asset_GUID, pos: [3]f32, volume, pitch: f32, bus: Audio_Bus_Kind, spatial, loop: bool) -> u32 {
	clip, ok := clip_load(guid)
	if !ok do return 0
	if !_mixer_ensure() do return 0
	_managed_voices_update()

	slot := -1
	for i in 0 ..< MAX_MANAGED_VOICES {
		if !_managed_voices[i].active {
			slot = i
			break
		}
	}
	if slot < 0 {
		// Evict quietest non-looping voice first, else slot 0
		victim := 0
		best_g := max(f32)
		for i in 0 ..< MAX_MANAGED_VOICES {
			if !_managed_voices[i].loop && _managed_voices[i].volume < best_g {
				best_g = _managed_voices[i].volume
				victim = i
			}
		}
		_managed_voice_release(&_managed_voices[victim])
		slot = victim
	}

	track: ^mix.Track
	if len(_free_one_shot_tracks) > 0 {
		track = pop(&_free_one_shot_tracks)
	} else {
		track = mix.CreateTrack(_audio_state.mixer)
	}
	if track == nil do return 0
	if grp := audio_bus_group(bus); grp != nil {
		_ = mix.SetTrackGroup(track, grp)
	}
	if !mix.SetTrackAudio(track, clip.audio) {
		mix.DestroyTrack(track)
		return 0
	}
	_ = mix.SetTrackLoops(track, loop ? -1 : 0)

	v := &_managed_voices[slot]
	gen := v.gen + 1
	if gen == 0 do gen = 1
	v^ = _Managed_Voice{
		track    = track,
		guid     = guid,
		position = pos,
		volume   = clamp(volume, 0.0, 4.0),
		pitch    = clamp(pitch > 0 ? pitch : 1.0, 0.05, 8.0),
		bus      = bus,
		gen      = gen,
		active   = true,
		spatial  = spatial,
		loop     = loop,
		paused   = false,
	}
	_managed_voice_apply(v)
	if !mix.PlayTrack(track, 0) {
		_managed_voice_release(v)
		return 0
	}
	if _play_paused do _ = mix.PauseTrack(track)
	return _managed_voice_pack(slot, gen)
}

voice_stop_handle :: proc(handle: u32, fade_ms: i32 = 0) {
	v := _managed_voice_get(handle)
	if v == nil do return
	if fade_ms > 0 {
		frames := mix.TrackMSToFrames(v.track, sdl.Sint64(fade_ms))
		_ = mix.StopTrack(v.track, frames)
		v.loop = false
		v.paused = false
		return
	}
	_managed_voice_release(v)
}

voice_pause_handle :: proc(handle: u32, paused: bool) {
	v := _managed_voice_get(handle)
	if v == nil do return
	if paused {
		if _play_paused || mix.PauseTrack(v.track) do v.paused = true
	} else {
		if _play_paused {
			v.paused = false
		} else if mix.ResumeTrack(v.track) {
			v.paused = false
		}
	}
}

voice_set_pos_handle :: proc(handle: u32, pos: [3]f32) {
	v := _managed_voice_get(handle)
	if v == nil do return
	v.position = pos
	_managed_voice_apply(v)
}

voice_set_vol_pitch_handle :: proc(handle: u32, volume, pitch: f32) {
	v := _managed_voice_get(handle)
	if v == nil do return
	v.volume = clamp(volume, 0.0, 4.0)
	v.pitch  = clamp(pitch > 0 ? pitch : 1.0, 0.05, 8.0)
	_managed_voice_apply(v)
}

voice_is_playing_handle :: proc(handle: u32) -> bool {
	v := _managed_voice_get(handle)
	if v == nil do return false
	return bool(mix.TrackPlaying(v.track)) && !v.paused
}
