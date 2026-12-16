package audio

// =============================================================================
// SPATIAL 3D AUDIO & MIXER BUS API (`import "haati:engine/audio"`)
// =============================================================================
// Slim L0 gameplay facade for 3D spatial sound cue playback and audio bus sends
// (zero compile-time dependency on the `plugins/audio` mixer backend).

import hot "haati:engine/hot_api"

play_spatial_3d_api :: #force_inline proc "c" (
	api:       ^hot.Engine_Hot_API,
	self:      hot.Hot_Entity,
	cue_str:   cstring,
	world_pos: [3]f32,
	volume:    f32 = 1.0,
	pitch:     f32 = 1.0,
) {
	if api != nil && api.audio_play_spatial_3d != nil {
		api.audio_play_spatial_3d(self, cue_str, world_pos, volume, pitch)
	}
}
play_spatial_3d_ctx :: proc(
	self:      hot.Hot_Entity,
	cue_str:   string,
	world_pos: [3]f32,
	volume:    f32 = 1.0,
	pitch:     f32 = 1.0,
) {
	api := hot.current_api()
	buf: [260]byte
	play_spatial_3d_api(api, self, hot.to_cstr_temp(cue_str, buf[:], api), world_pos, volume, pitch)
}
// Play a 3D spatial sound / audio cue at a world position with volume and pitch.
play_spatial_3d :: proc{play_spatial_3d_api, play_spatial_3d_ctx}

set_bus_send_api :: #force_inline proc "c" (api: ^hot.Engine_Hot_API, bus_name: cstring, send_level: f32, lowpass_hz: f32 = 0.0) {
	if api != nil && api.audio_set_bus_send != nil {
		api.audio_set_bus_send(bus_name, send_level, lowpass_hz)
	}
}
set_bus_send_ctx :: proc(bus_name: string, send_level: f32, lowpass_hz: f32 = 0.0) {
	api := hot.current_api()
	buf: [128]byte
	set_bus_send_api(api, hot.to_cstr_temp(bus_name, buf[:], api), send_level, lowpass_hz)
}
// Adjusts a named audio mixer bus send level and optional lowpass filter cutoff (Hz; `<= 0` clears filter).
set_bus_send :: proc{set_bus_send_api, set_bus_send_ctx}

play_2d_api :: #force_inline proc "c" (
	api:      ^hot.Engine_Hot_API,
	cue_str:  cstring,
	volume:   f32 = 1.0,
	pitch:    f32 = 1.0,
	bus_name: cstring = "SFX",
	loop:     bool = false,
) -> u32 {
	if api == nil || api.audio_play_2d == nil do return 0
	return api.audio_play_2d(cue_str, volume, pitch, bus_name, loop)
}
play_2d_ctx :: proc(
	cue_str:  string,
	volume:   f32 = 1.0,
	pitch:    f32 = 1.0,
	bus_name: string = "SFX",
	loop:     bool = false,
) -> u32 {
	api := hot.current_api()
	cbuf: [260]byte
	bbuf: [64]byte
	return play_2d_api(api, hot.to_cstr_temp(cue_str, cbuf[:], api), volume, pitch, hot.to_cstr_temp(bus_name, bbuf[:], api), loop)
}
// Plays a non-spatial 2D audio cue (UI/Music/Dialogue/SFX) on `bus_name`, returning a controllable `voice_id` handle (`0` on failure).
play_2d :: proc{play_2d_api, play_2d_ctx}

play_3d_handle_api :: #force_inline proc "c" (
	api:       ^hot.Engine_Hot_API,
	cue_str:   cstring,
	world_pos: [3]f32,
	volume:    f32 = 1.0,
	pitch:     f32 = 1.0,
	bus_name:  cstring = "SFX",
	loop:      bool = false,
) -> u32 {
	if api == nil || api.audio_play_3d_handle == nil do return 0
	return api.audio_play_3d_handle(cue_str, world_pos, volume, pitch, bus_name, loop)
}
play_3d_handle_ctx :: proc(
	cue_str:   string,
	world_pos: [3]f32,
	volume:    f32 = 1.0,
	pitch:     f32 = 1.0,
	bus_name:  string = "SFX",
	loop:      bool = false,
) -> u32 {
	api := hot.current_api()
	cbuf: [260]byte
	bbuf: [64]byte
	return play_3d_handle_api(api, hot.to_cstr_temp(cue_str, cbuf[:], api), world_pos, volume, pitch, hot.to_cstr_temp(bus_name, bbuf[:], api), loop)
}
// Plays a spatial 3D audio cue at `world_pos` and returns a controllable `voice_id` handle (`0` on failure).
play_3d_handle :: proc{play_3d_handle_api, play_3d_handle_ctx}

stop_voice_api :: #force_inline proc "c" (api: ^hot.Engine_Hot_API, voice_id: u32, fade_ms: i32 = 0) {
	if api != nil && api.audio_stop_voice != nil do api.audio_stop_voice(voice_id, fade_ms)
}
stop_voice_ctx :: #force_inline proc(voice_id: u32, fade_ms: i32 = 0) {
	stop_voice_api(hot.current_api(), voice_id, fade_ms)
}
// Stops an active audio voice returned by `audio.play_2d` or `audio.play_3d_handle` with optional fade-out (`fade_ms`).
stop_voice :: proc{stop_voice_api, stop_voice_ctx}

pause_voice_api :: #force_inline proc "c" (api: ^hot.Engine_Hot_API, voice_id: u32, paused: bool) {
	if api != nil && api.audio_pause_voice != nil do api.audio_pause_voice(voice_id, paused)
}
pause_voice_ctx :: #force_inline proc(voice_id: u32, paused: bool) {
	pause_voice_api(hot.current_api(), voice_id, paused)
}
// Pauses (`true`) or resumes (`false`) an active audio voice handle.
pause_voice :: proc{pause_voice_api, pause_voice_ctx}

set_voice_pos_api :: #force_inline proc "c" (api: ^hot.Engine_Hot_API, voice_id: u32, world_pos: [3]f32) {
	if api != nil && api.audio_set_voice_pos != nil do api.audio_set_voice_pos(voice_id, world_pos)
}
set_voice_pos_ctx :: #force_inline proc(voice_id: u32, world_pos: [3]f32) {
	set_voice_pos_api(hot.current_api(), voice_id, world_pos)
}
// Updates the 3D world position of an active spatial audio voice (e.g. moving looping engine or projectile).
set_voice_pos :: proc{set_voice_pos_api, set_voice_pos_ctx}

set_voice_volume_pitch_api :: #force_inline proc "c" (api: ^hot.Engine_Hot_API, voice_id: u32, volume: f32, pitch: f32 = 1.0) {
	if api != nil && api.audio_set_voice_vol_pitch != nil do api.audio_set_voice_vol_pitch(voice_id, volume, pitch)
}
set_voice_volume_pitch_ctx :: #force_inline proc(voice_id: u32, volume: f32, pitch: f32 = 1.0) {
	set_voice_volume_pitch_api(hot.current_api(), voice_id, volume, pitch)
}
// Live-updates volume and pitch ratio on an active audio voice handle.
set_voice_volume_pitch :: proc{set_voice_volume_pitch_api, set_voice_volume_pitch_ctx}

is_voice_playing_api :: #force_inline proc "c" (api: ^hot.Engine_Hot_API, voice_id: u32) -> bool {
	if api == nil || api.audio_is_voice_playing == nil do return false
	return api.audio_is_voice_playing(voice_id)
}
is_voice_playing_ctx :: #force_inline proc(voice_id: u32) -> bool {
	return is_voice_playing_api(hot.current_api(), voice_id)
}
// Returns `true` if `voice_id` is currently active and playing.
is_voice_playing :: proc{is_voice_playing_api, is_voice_playing_ctx}
