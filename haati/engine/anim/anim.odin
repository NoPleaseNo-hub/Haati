package anim

// =============================================================================
// ANIMATION, CONTROL RIG IK & SEQUENCER API (`import "haati:engine/anim"`)
// =============================================================================
// Slim L0 gameplay facade for clip/state playback, crossfades, blend parameters,
// Control Rig IK effector targets, and Sequencer cutscene directors.

import hot "haati:engine/hot_api"

play_api :: #force_inline proc "c" (api: ^hot.Engine_Hot_API, target: hot.Hot_Entity, clip_or_state: cstring, fade_sec: f32 = 0.15, layer: i32 = 0) -> bool {
	if api == nil || api.anim_play == nil do return false
	return api.anim_play(target, clip_or_state, fade_sec, layer)
}
play_ctx :: proc(target: hot.Hot_Entity, clip_or_state: string, fade_sec: f32 = 0.15, layer: i32 = 0) -> bool {
	api := hot.current_api()
	buf: [260]byte
	return play_api(api, target, hot.to_cstr_temp(clip_or_state, buf[:], api), fade_sec, layer)
}
// Plays or crossfades an animation entry/clip by name or asset path on `target`'s `Animation` component.
play :: proc{play_api, play_ctx}

stop_api :: #force_inline proc "c" (api: ^hot.Engine_Hot_API, target: hot.Hot_Entity, layer: i32 = -1) {
	if api != nil && api.anim_stop != nil do api.anim_stop(target, layer)
}
stop_ctx :: #force_inline proc(target: hot.Hot_Entity, layer: i32 = -1) {
	stop_api(hot.current_api(), target, layer)
}
// Stops animation playback on `target` (`layer < 0` stops all layers).
stop :: proc{stop_api, stop_ctx}

set_speed_api :: #force_inline proc "c" (api: ^hot.Engine_Hot_API, target: hot.Hot_Entity, speed: f32) {
	if api != nil && api.anim_set_speed != nil do api.anim_set_speed(target, speed)
}
set_speed_ctx :: #force_inline proc(target: hot.Hot_Entity, speed: f32) {
	set_speed_api(hot.current_api(), target, speed)
}
// Sets the playback speed multiplier (`1.0` = authored, `0` = paused, `< 0` = reverse) on `target`.
set_speed :: proc{set_speed_api, set_speed_ctx}

set_blend_param_api :: #force_inline proc "c" (api: ^hot.Engine_Hot_API, target: hot.Hot_Entity, entry_name: cstring, value: f32) -> bool {
	if api == nil || api.anim_set_blend_param == nil do return false
	return api.anim_set_blend_param(target, entry_name, value)
}
set_blend_param_ctx :: proc(target: hot.Hot_Entity, entry_name: string, value: f32) -> bool {
	api := hot.current_api()
	buf: [128]byte
	return set_blend_param_api(api, target, hot.to_cstr_temp(entry_name, buf[:], api), value)
}
// Drives a 1D blend-tree parameter (`entry_name`, e.g. `"Locomotion"` speed) on `target`'s `Animation` component.
set_blend_param :: proc{set_blend_param_api, set_blend_param_ctx}

is_playing_api :: #force_inline proc "c" (api: ^hot.Engine_Hot_API, target: hot.Hot_Entity) -> bool {
	if api == nil || api.anim_is_playing == nil do return false
	return api.anim_is_playing(target)
}
is_playing_ctx :: #force_inline proc(target: hot.Hot_Entity) -> bool {
	return is_playing_api(hot.current_api(), target)
}
// Returns `true` if `target`'s `Animation` component is currently playing.
is_playing :: proc{is_playing_api, is_playing_ctx}

get_time_api :: #force_inline proc "c" (api: ^hot.Engine_Hot_API, target: hot.Hot_Entity) -> f32 {
	if api == nil || api.anim_get_time == nil do return 0
	return api.anim_get_time(target)
}
get_time_ctx :: #force_inline proc(target: hot.Hot_Entity) -> f32 {
	return get_time_api(hot.current_api(), target)
}
// Returns the current playback time (seconds, or normalized `[0..1]` phase for blend states) on layer 0.
get_time :: proc{get_time_api, get_time_ctx}

set_ik_target_api :: #force_inline proc "c" (api: ^hot.Engine_Hot_API, target: hot.Hot_Entity, effector_name: cstring, world_target: [3]f32, weight: f32 = 1.0) {
	if api != nil && api.anim_set_ik_target != nil do api.anim_set_ik_target(target, effector_name, world_target, weight)
}
set_ik_target_ctx :: proc(target: hot.Hot_Entity, effector_name: string, world_target: [3]f32, weight: f32 = 1.0) {
	api := hot.current_api()
	buf: [128]byte
	set_ik_target_api(api, target, hot.to_cstr_temp(effector_name, buf[:], api), world_target, weight)
}
// Sets a Control Rig IK effector (`left_foot`, `right_foot`, `left_hand`, `right_hand`, `pelvis`, `head`, `look_at`).
set_ik_target :: proc{set_ik_target_api, set_ik_target_ctx}

play_sequence_api :: #force_inline proc "c" (api: ^hot.Engine_Hot_API, target: hot.Hot_Entity) -> bool {
	if api == nil || api.anim_play_sequence == nil do return false
	return api.anim_play_sequence(target)
}
play_sequence_ctx :: #force_inline proc(target: hot.Hot_Entity) -> bool {
	return play_sequence_api(hot.current_api(), target)
}
// Starts playback on a `PlayableDirector` sequencer timeline component attached to `target`.
play_sequence :: proc{play_sequence_api, play_sequence_ctx}

stop_sequence_api :: #force_inline proc "c" (api: ^hot.Engine_Hot_API, target: hot.Hot_Entity) {
	if api != nil && api.anim_stop_sequence != nil do api.anim_stop_sequence(target)
}
stop_sequence_ctx :: #force_inline proc(target: hot.Hot_Entity) {
	stop_sequence_api(hot.current_api(), target)
}
// Stops a playing `PlayableDirector` sequencer timeline component on `target`.
stop_sequence :: proc{stop_sequence_api, stop_sequence_ctx}
