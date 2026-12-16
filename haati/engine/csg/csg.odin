package csg

// =============================================================================
// REAL-TIME CSG & `.fmesh` DESTRUCTION API (`import "haati:engine/csg"`)
// =============================================================================
// Slim L0 gameplay facade for Mesh Stamp carving, impact responses, plane slicing,
// ductile metal bending/denting, and strain damage material painting.

import hot "haati:engine/hot_api"

Stamp_Shape :: hot.Hot_CSG_Stamp_Shape

stamp_brush_api :: #force_inline proc "c" (api: ^hot.Engine_Hot_API, world_pos: [3]f32, radius: f32, impulse: f32 = 12.0, cut_mat_str: cstring = "") -> i32 {
	if api == nil || api.csg_stamp_brush == nil do return 0
	return api.csg_stamp_brush(world_pos, radius, impulse, cut_mat_str)
}
stamp_brush_ctx :: proc(world_pos: [3]f32, radius: f32, impulse: f32 = 12.0, cut_mat_str: string = "") -> i32 {
	api := hot.current_api()
	buf: [260]byte
	return stamp_brush_api(api, world_pos, radius, impulse, hot.to_cstr_temp(cut_mat_str, buf[:], api))
}
// Carves a radial blast crater into nearby destructible CSG & `.fmesh` volumes and applies outward impulse.
stamp_brush :: proc{stamp_brush_api, stamp_brush_ctx}

mesh_stamp_api :: #force_inline proc "c" (
	api:         ^hot.Engine_Hot_API,
	target:      hot.Hot_Entity = {},
	shape:       Stamp_Shape    = .Sphere,
	world_pos:   [3]f32         = {},
	world_rot:   [4]f32         = {0, 0, 0, 1},
	size:        [3]f32         = {1, 1, 1},
	quality:     u8             = 128,
	cut_mat_str: string         = "",
) -> i32 {
	if api == nil || api.csg_mesh_stamp == nil do return 0
	buf: [128]byte
	return api.csg_mesh_stamp(target, shape, world_pos, world_rot, size, quality, hot.copy_cstr_buf(buf[:], cut_mat_str))
}
mesh_stamp_ctx :: #force_inline proc(
	target:      hot.Hot_Entity = {},
	shape:       Stamp_Shape    = .Sphere,
	world_pos:   [3]f32         = {},
	world_rot:   [4]f32         = {0, 0, 0, 1},
	size:        [3]f32         = {1, 1, 1},
	quality:     u8             = 128,
	cut_mat_str: string         = "",
) -> i32 {
	return mesh_stamp_api(hot.current_api(), target, shape, world_pos, world_rot, size, quality, cut_mat_str)
}
// Pure gameplay geometric carve/slice on CSG or `.fmesh` (`quality`: 1=blocky .. 255=razor-crisp, zero blast FX).
mesh_stamp :: proc{mesh_stamp_api, mesh_stamp_ctx}

mesh_stamp_impact_api :: #force_inline proc "c" (
	api:         ^hot.Engine_Hot_API,
	target:      hot.Hot_Entity = {},
	hit_pos:     [3]f32         = {},
	hit_normal:  [3]f32         = {0, 1, 0},
	impulse:     f32            = 12.0,
	radius:      f32            = 0.85,
	quality:     u8             = 128,
	cut_mat_str: string         = "",
) -> i32 {
	if api == nil || api.csg_mesh_stamp_impact == nil do return 0
	buf: [128]byte
	return api.csg_mesh_stamp_impact(target, hit_pos, hit_normal, impulse, radius, quality, hot.copy_cstr_buf(buf[:], cut_mat_str))
}
mesh_stamp_impact_ctx :: #force_inline proc(
	target:      hot.Hot_Entity = {},
	hit_pos:     [3]f32         = {},
	hit_normal:  [3]f32         = {0, 1, 0},
	impulse:     f32            = 12.0,
	radius:      f32            = 0.85,
	quality:     u8             = 128,
	cut_mat_str: string         = "",
) -> i32 {
	return mesh_stamp_impact_api(hot.current_api(), target, hit_pos, hit_normal, impulse, radius, quality, cut_mat_str)
}
// Physics-aware collision response: craters brittle rock/concrete, shatters glass, and bends/dents ductile metal.
mesh_stamp_impact :: proc{mesh_stamp_impact_api, mesh_stamp_impact_ctx}

stamp_entity_api :: #force_inline proc "c" (
	api:         ^hot.Engine_Hot_API,
	target:      hot.Hot_Entity,
	world_pos:   [3]f32,
	radius:      f32    = 1.2,
	impulse:     f32    = 12.0,
	cut_mat_str: string = "",
) -> i32 {
	if api == nil || api.csg_stamp_entity == nil do return 0
	buf: [128]byte
	return api.csg_stamp_entity(target, world_pos, radius, impulse, hot.copy_cstr_buf(buf[:], cut_mat_str))
}
stamp_entity_ctx :: #force_inline proc(
	target:      hot.Hot_Entity,
	world_pos:   [3]f32,
	radius:      f32    = 1.2,
	impulse:     f32    = 12.0,
	cut_mat_str: string = "",
) -> i32 {
	return stamp_entity_api(hot.current_api(), target, world_pos, radius, impulse, cut_mat_str)
}
// O(1) targeted crater blast on a single entity (for `OnHit` / raycast callbacks).
stamp_entity :: proc{stamp_entity_api, stamp_entity_ctx}

slice_entity_api :: #force_inline proc "c" (
	api:          ^hot.Engine_Hot_API,
	target:       hot.Hot_Entity,
	world_pos:    [3]f32,
	plane_normal: [3]f32,
	split_gap:    f32    = 0.0,
	cut_mat_str:  string = "",
) -> i32 {
	if api == nil || api.csg_slice_entity == nil do return 0
	buf: [128]byte
	return api.csg_slice_entity(target, world_pos, plane_normal, split_gap, hot.copy_cstr_buf(buf[:], cut_mat_str))
}
slice_entity_ctx :: #force_inline proc(
	target:       hot.Hot_Entity,
	world_pos:    [3]f32,
	plane_normal: [3]f32,
	split_gap:    f32    = 0.0,
	cut_mat_str:  string = "",
) -> i32 {
	return slice_entity_api(hot.current_api(), target, world_pos, plane_normal, split_gap, cut_mat_str)
}
// O(1) targeted plane slice on a single entity (for sword slash / laser `OnHit` callbacks).
slice_entity :: proc{slice_entity_api, slice_entity_ctx}

bend_api :: #force_inline proc "c" (
	api:               ^hot.Engine_Hot_API,
	world_pos:         [3]f32,
	hit_dir:           [3]f32,
	beam_axis:         [3]f32 = {0, 1, 0},
	radius:            f32 = 1.2,
	angle_rad:         f32 = 0.45,
	auto_fracture_rad: f32 = 1.05,
	out_fractured:     ^bool = nil,
) -> i32 {
	if api == nil || api.destruct_bend == nil {
		if out_fractured != nil do out_fractured^ = false
		return 0
	}
	return api.destruct_bend(world_pos, hit_dir, beam_axis, radius, angle_rad, auto_fracture_rad, out_fractured)
}
bend_ctx :: proc(
	world_pos:         [3]f32,
	hit_dir:           [3]f32,
	beam_axis:         [3]f32 = {0, 1, 0},
	radius:            f32 = 1.2,
	angle_rad:         f32 = 0.45,
	auto_fracture_rad: f32 = 1.05,
	out_fractured:     ^bool = nil,
) -> i32 {
	return bend_api(hot.current_api(), world_pos, hit_dir, beam_axis, radius, angle_rad, auto_fracture_rad, out_fractured)
}
// Plastic-bends elongated ductile metal CSG/fmesh beams along `beam_axis`, auto-fracturing beyond `auto_fracture_rad`.
bend :: proc{bend_api, bend_ctx}

dent_api :: #force_inline proc "c" (api: ^hot.Engine_Hot_API, world_pos: [3]f32, normal: [3]f32 = {0, 1, 0}, radius: f32 = 1.2, depth: f32 = 0.35) -> i32 {
	if api == nil || api.destruct_dent == nil do return 0
	return api.destruct_dent(world_pos, normal, radius, depth)
}
dent_ctx :: proc(world_pos: [3]f32, normal: [3]f32 = {0, 1, 0}, radius: f32 = 1.2, depth: f32 = 0.35) -> i32 {
	return dent_api(hot.current_api(), world_pos, normal, radius, depth)
}
// Indents ductile metal panels along `normal` within `radius` by `depth` meters.
dent :: proc{dent_api, dent_ctx}

slice_api :: #force_inline proc "c" (api: ^hot.Engine_Hot_API, world_pos: [3]f32, plane_normal: [3]f32 = {0, 1, 0}, split_gap: f32 = 0.0, cut_mat_str: cstring = "") -> i32 {
	if api == nil || api.destruct_slice == nil do return 0
	return api.destruct_slice(world_pos, plane_normal, split_gap, cut_mat_str)
}
slice_ctx :: proc(world_pos: [3]f32, plane_normal: [3]f32 = {0, 1, 0}, split_gap: f32 = 0.0, cut_mat_str: string = "") -> i32 {
	api := hot.current_api()
	buf: [260]byte
	return slice_api(api, world_pos, plane_normal, split_gap, hot.to_cstr_temp(cut_mat_str, buf[:], api))
}
// Slices all overlapping destructible CSG & `.fmesh` volumes along the plane `(world_pos, plane_normal)`.
slice :: proc{slice_api, slice_ctx}

paint_damage_material_api :: #force_inline proc "c" (api: ^hot.Engine_Hot_API, target: hot.Hot_Entity, mat_str: cstring, strain_threshold: f32 = 0.35) -> bool {
	if api == nil || api.destruct_paint_damage_material == nil do return false
	return api.destruct_paint_damage_material(target, mat_str, strain_threshold)
}
paint_damage_material_ctx :: proc(target: hot.Hot_Entity, mat_str: string, strain_threshold: f32 = 0.35) -> bool {
	api := hot.current_api()
	buf: [260]byte
	return paint_damage_material_api(api, target, hot.to_cstr_temp(mat_str, buf[:], api), strain_threshold)
}
// Applies a scorched/damaged material onto deformed CSG faces exceeding `strain_threshold`.
paint_damage_material :: proc{paint_damage_material_api, paint_damage_material_ctx}
