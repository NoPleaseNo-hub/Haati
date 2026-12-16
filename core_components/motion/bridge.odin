package motion

import "base:runtime"
import "haati:engine"

// Live Visual_Script_Anim_Bridge implementation backed by core_components/motion.
// Additive merge preserves `control_rig` (`set_ik_target`) and `sequencer` (`play_sequence` / `stop_sequence`).
@(init)
_install_motion_vs_bridge :: proc "contextless" () {
	context = runtime.default_context()
	engine.visual_script_install_anim_bridge(engine.Visual_Script_Anim_Bridge{
		play            = _vs_motion_play,
		stop            = _vs_motion_stop,
		set_speed       = _vs_motion_set_speed,
		set_blend_param = _vs_motion_set_blend_param,
		is_playing      = _vs_motion_is_playing,
		get_time        = _vs_motion_get_time,
	})
}

@(private = "file")
_vs_motion_play :: proc(target: engine.Transform_Handle, clip_or_state: string, fade_sec: f32, layer: i32) -> bool {
	_, mp, ok := engine.vs_resolve_entity_comp(engine.Handle(target), MotionPlayer)
	if !ok do return false
	_ = layer
	return motion_player_play_by_ref(mp, clip_or_state, fade_sec)
}

@(private = "file")
_vs_motion_stop :: proc(target: engine.Transform_Handle, layer: i32) {
	_, mp, ok := engine.vs_resolve_entity_comp(engine.Handle(target), MotionPlayer)
	if !ok do return
	_ = layer
	motion_player_stop(mp)
}

@(private = "file")
_vs_motion_set_speed :: proc(target: engine.Transform_Handle, speed: f32) {
	_, mp, ok := engine.vs_resolve_entity_comp(engine.Handle(target), MotionPlayer)
	if !ok do return
	motion_player_set_speed(mp, speed)
}

@(private = "file")
_vs_motion_set_blend_param :: proc(target: engine.Transform_Handle, entry_name: string, value: f32) -> bool {
	_, mp, ok := engine.vs_resolve_entity_comp(engine.Handle(target), MotionPlayer)
	if !ok do return false
	return motion_player_set_blend_param(mp, entry_name, value)
}

@(private = "file")
_vs_motion_is_playing :: proc(target: engine.Transform_Handle) -> bool {
	_, mp, ok := engine.vs_resolve_entity_comp(engine.Handle(target), MotionPlayer)
	if !ok do return false
	return mp.playing
}

@(private = "file")
_vs_motion_get_time :: proc(target: engine.Transform_Handle) -> f32 {
	_, mp, ok := engine.vs_resolve_entity_comp(engine.Handle(target), MotionPlayer)
	if !ok do return 0
	return mp.time
}
