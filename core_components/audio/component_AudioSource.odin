package audio

// Unity-literal AudioSource: a clip reference plus per-instance mixing
// controls. The live SDL3_mixer track is runtime-only.

import "base:runtime"
import mix "vendor:sdl3/mixer"
import engine "haati:engine"

// ref_tags="Output": something a timeline track can drive. A `has:"@Output"`
// picker offers objects carrying one.
@(component={menu="Audio/AudioSource", ref_tags="Output"})
@(typ_guid={guid="6f7fb020-d764-4ce1-bc09-d8088356bd22"})
AudioSource :: struct {
	using base:    engine.CompData,
	clip:                 engine.Asset_GUID `ext:"mp3,wav,ogg,flac"`,
	volume:               f32,
	pitch:                f32, // playback frequency ratio (1 = as authored)
	mute:                 bool,
	loop:                 bool,
	play_on_awake:        bool,
	// 0 = 2D (full volume, centered), 1 = 3D (attenuated + panned relative
	// to the AudioListener). Unity's Spatial Blend.
	spatial_blend:        f32,
	min_distance:         f32, // full volume inside this radius
	max_distance:         f32, // attenuation stops falling past this radius
	rolloff_mode:         Audio_Rolloff_Mode,
	bus:                  Audio_Bus_Kind,
	enable_occlusion:     bool,
	air_absorption:       bool, // atmospheric distance HF rolloff + WorldSDF room/diffraction acoustics
	occlusion_lowpass_hz: f32,

	track:               ^mix.Track `json:"-" inspect:"-"`,
	started:             bool `json:"-" inspect:"-"`,
	occlusion_factor:    f32 `json:"-" inspect:"-"`,
	diffraction_factor:  f32 `json:"-" inspect:"-"`,
	room_enclosure:      f32 `json:"-" inspect:"-"`,
	effective_cutoff_hz: f32 `json:"-" inspect:"-"`,
	last_distance:       f32 `json:"-" inspect:"-"`,
	// Heap-allocated stable biquad state so SDL3_mixer's audio thread never dereferences
	// an AudioSource pool slot pointer that can move when Pool(AudioSource) grows.
	lpf:              ^Audio_Atomic_Biquad `json:"-" inspect:"-"`,
	_bound_bus:       Audio_Bus_Kind `json:"-" inspect:"-"`,
	_has_bound_bus:   bool `json:"-" inspect:"-"`,
	_bound_clip:      engine.Asset_GUID `json:"-" inspect:"-"`,
}

reset_AudioSource :: proc(comp: ^AudioSource) {
	cleanup_AudioSource(comp)
	comp.volume = 1
	comp.pitch = 1
	comp.play_on_awake = true
	comp.min_distance = 1
	comp.max_distance = 500
	comp.bus = .SFX
	comp.air_absorption = true
	comp.occlusion_lowpass_hz = 1400.0
	comp.effective_cutoff_hz = 22000.0
}

cleanup_AudioSource :: proc(comp: ^AudioSource) {
	_destroy_track(comp)
	engine.comp_zero(comp)
}

// Live destroy — the track must die with the component or it keeps playing.
on_destroy_AudioSource :: proc(comp: ^AudioSource) {
	_destroy_track(comp)
}

on_validate_AudioSource :: proc(comp: ^AudioSource) {
	if comp == nil do return
	comp.bus = Audio_Bus_Kind(_audio_bus_idx(comp.bus))
	if comp.track == nil do return
	source_apply_gains(comp.track, comp, 1)
}

_destroy_track :: proc(comp: ^AudioSource) {
	if comp.track != nil {
		_ = mix.StopTrack(comp.track, 0)
		_ = mix.SetTrackAudio(comp.track, nil)
		_ = mix.SetTrackCookedCallback(comp.track, nil, nil)
		mix.DestroyTrack(comp.track)
		comp.track = nil
	}
	comp._has_bound_bus = false
	comp._bound_clip = {}
	if comp.lpf != nil {
		free(comp.lpf, runtime.default_allocator())
		comp.lpf = nil
	}
}
