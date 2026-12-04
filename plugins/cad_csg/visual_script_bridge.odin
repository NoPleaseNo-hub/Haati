package cad_csg

import "base:runtime"
import "haati:engine"

install_visual_script_bridge :: proc() {
	engine.visual_script_install_csg_bridge(engine.Visual_Script_CSG_Bridge{
		brush_stamp      = _vs_brush_stamp,
		bend_beam        = _vs_bend_beam,
		dent_stamp       = _vs_dent_stamp,
		slice_plane      = _vs_slice_plane,
		paint_damage_mat = _vs_paint_damage_mat,
	})
}

@(init)
_install_csg_vs_bridge :: proc "contextless" () {
	context = runtime.default_context()
	install_visual_script_bridge()
}

_vs_brush_stamp :: proc(world_pos: [3]f32, radius, impulse: f32, cut_mat_str: string) -> i32 {
	guid, _ := engine.asset_db_lookup_guid_any(cut_mat_str)
	return destruct_stamp(world_pos, radius, impulse, guid)
}

_vs_bend_beam :: proc(world_pos, hit_dir, beam_axis: [3]f32, radius, angle_rad, auto_fracture_rad: f32) -> (i32, bool) {
	return destruct_bend(world_pos, hit_dir, beam_axis, radius, angle_rad, auto_fracture_rad)
}

_vs_dent_stamp :: proc(world_pos, normal: [3]f32, radius, depth: f32) -> i32 {
	return destruct_dent(world_pos, normal, radius, depth)
}

_vs_slice_plane :: proc(world_pos, plane_normal: [3]f32, split_gap: f32, cut_mat_str: string) -> i32 {
	guid, _ := engine.asset_db_lookup_guid_any(cut_mat_str)
	return destruct_slice(world_pos, plane_normal, split_gap, guid)
}

_vs_paint_damage_mat :: proc(target: engine.Transform_Handle, mat_str: string, strain_threshold: f32) -> bool {
	guid, _ := engine.asset_db_lookup_guid_any(mat_str)
	return destruct_paint_damage_material(target, guid, strain_threshold)
}
