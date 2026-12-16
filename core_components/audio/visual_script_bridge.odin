package audio

import "base:runtime"
import "core:strings"
import "haati:engine"

@(init)
_install_audio_vs_bridge :: proc "contextless" () {
	context = runtime.default_context()
	engine.visual_script_install_audio_bridge(engine.Visual_Script_Audio_Bridge{
		bus_send            = _vs_bus_send,
		play_spatial_3d     = _vs_play_spatial_3d,
		play_2d             = _vs_play_2d,
		play_3d_handle      = _vs_play_3d_handle,
		stop_voice          = voice_stop_handle,
		pause_voice         = voice_pause_handle,
		set_voice_pos       = voice_set_pos_handle,
		set_voice_vol_pitch = voice_set_vol_pitch_handle,
		is_voice_playing    = voice_is_playing_handle,
	})
}

_parse_bus_kind :: proc(bus_name: string) -> Audio_Bus_Kind {
	s := strings.to_lower(strings.trim_space(bus_name), context.temp_allocator)
	switch s {
	case "master":                  return .Master
	case "music":                   return .Music
	case "sfx":                     return .SFX
	case "voice", "voice_dialogue", "dialogue": return .Voice_Dialogue
	case "ui":                      return .UI
	case "ambience", "ambient":     return .Ambience
	}
	return .SFX
}

_vs_bus_send :: proc(bus_name: string, volume, cutoff_hz: f32) {
	bus := _parse_bus_kind(bus_name)
	audio_bus_set_volume(bus, volume)
	// Passing `<= 0` or `>= 20000` clears/bypasses the bus lowpass filter (allows un-muffling!).
	audio_bus_set_lowpass(bus, cutoff_hz > 0 ? cutoff_hz : 22000.0)
}

_vs_play_spatial_3d :: proc(self: engine.Transform_Handle, cue_name: string, pos: [3]f32, volume, pitch: f32) {
	vol := clamp(volume, 0.0, 4.0)
	pit := max(pitch, 0.05)
	if cue_name != "" {
		if guid, ok := engine.asset_db_lookup_guid_any(cue_name); ok {
			_ = play_clip_at_point(guid, pos, vol, pit, .SFX)
			return
		}
	}
	if _, src, ok := engine.vs_resolve_entity_comp(engine.Handle(self), AudioSource); ok {
		src.volume = vol
		src.pitch = pit
		src.spatial_blend = 1.0
		if src.clip != {} {
			_ = audio_play(src)
		}
	}
}

_vs_play_2d :: proc(cue_name: string, volume, pitch: f32, bus_name: string, loop: bool) -> u32 {
	if cue_name == "" do return 0
	guid, ok := engine.asset_db_lookup_guid_any(cue_name)
	if !ok do return 0
	return voice_play_managed(guid, {}, volume, pitch, _parse_bus_kind(bus_name), spatial = false, loop = loop)
}

_vs_play_3d_handle :: proc(cue_name: string, pos: [3]f32, volume, pitch: f32, bus_name: string, loop: bool) -> u32 {
	if cue_name == "" do return 0
	guid, ok := engine.asset_db_lookup_guid_any(cue_name)
	if !ok do return 0
	return voice_play_managed(guid, pos, volume, pitch, _parse_bus_kind(bus_name), spatial = true, loop = loop)
}
