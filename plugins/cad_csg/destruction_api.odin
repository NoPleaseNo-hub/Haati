package cad_csg

// ============================================================================
// UNIFIED DESTRUCTION PROCEDURE LIBRARY (`destruct_*`)
// ============================================================================
// Single shared runtime API backed by the CSG / `.fmesh` / SDF physics core,
// invoked uniformly from Odin gameplay scripts, `.bodin` hot-reload scripts
// (`Engine_Hot_API` / `hot.*`), Visual Graph nodes, and Code Studio.

import "base:runtime"
import "core:math/linalg"
import engine "haati:engine"
import gfx "haati:engine/gfx"

// Applies a nonlinear cantilevered plastic bend (`CSG_Soft_Deform_Mode.Bend_Beam`) to overlapping
// CSG / `.fmesh` volumes around `world_pos` along `beam_axis` deflected toward `hit_dir`.
// If the cumulative bend magnitude at the hinge reaches `auto_fracture_rad`, automatically fractures
// (slices) the member at the hinge into two independent dynamic/static bodies!
destruct_bend :: proc(
	world_pos:         [3]f32,
	hit_dir:           [3]f32,
	beam_axis:         [3]f32 = {0, 1, 0},
	radius:            f32 = 1.2,
	angle_rad:         f32 = 0.45,
	auto_fracture_rad: f32 = 1.05,
	target_vol:        ^CSGVolume = nil,
) -> (affected: i32, fractured: bool) {
	w := engine.ctx_world()
	if w == nil do return 0, false

	rad := clamp(radius, f32(0.15), f32(8.0))
	ang := clamp(angle_rad, f32(-1.35), f32(1.35))
	if abs(ang) < 1e-5 do return 0, false

	owners := make([dynamic]engine.Transform_Handle, 0, 8, context.temp_allocator)
	if target_vol != nil {
		if target_vol.enabled && target_vol.owner != {} {
			append(&owners, engine.Transform_Handle(target_vol.owner))
		}
	} else {
		it := engine.pool_iterator(csg_volumes(w))
		for vol, _ in engine.pool_next(&it) {
			if !vol.enabled || vol.owner == {} do continue
			append(&owners, engine.Transform_Handle(vol.owner))
		}
	}

	w_beam := linalg.normalize0(beam_axis)
	if linalg.length2(w_beam) < 0.25 do w_beam = {0, 1, 0}
	w_hit := linalg.normalize0(hit_dir)
	if linalg.length2(w_hit) < 0.25 do w_hit = {0, 0, 1}

	for oh in owners {
		_, vol := engine.transform_get_comp(oh, CSGVolume)
		if vol == nil || !vol.enabled do continue

		tw := engine.transform_world(oh)
		model := engine.trs_matrix(tw.position, tw.rotation, tw.scale)
		inv_m := linalg.inverse(model)
		local_p := (inv_m * [4]f32{world_pos.x, world_pos.y, world_pos.z, 1.0}).xyz

		if target_vol == nil {
			if vlo, vhi, vok := csg_volume_local_aabb(vol); vok {
				if !aabb_overlaps(vlo, vhi, local_p - [3]f32{rad, rad, rad}, local_p + [3]f32{rad, rad, rad}, 0.35) {
					continue
				}
			}
		}

		local_beam := linalg.normalize0((inv_m * [4]f32{w_beam.x, w_beam.y, w_beam.z, 0.0}).xyz)
		if linalg.length2(local_beam) < 0.25 do local_beam = {0, 1, 0}
		local_hit := linalg.normalize0((inv_m * [4]f32{w_hit.x, w_hit.y, w_hit.z, 0.0}).xyz)
		if linalg.length2(local_hit) < 0.25 do local_hit = {0, 0, 1}
		// `csg_deform_stamp_to_bend_warp` bends along `-local_normal`, so negate `local_hit`.
		local_n := -local_hit

		vol.soft_deform_enabled = true
		row := csg_get_material_row(vol.material_preset)
		add_depth := ang * rad
		max_depth := f32(1.35) * rad

		prev_alloc := context.allocator
		context.allocator = runtime.default_allocator()
		if vol.soft_deform_stamps == nil {
			vol.soft_deform_stamps = make([dynamic]CSG_Soft_Deform_Stamp, 0, 16)
		}

		merged_total_angle: f32 = ang
		merged := false
		for &st in vol.soft_deform_stamps {
			if st.mode == .Bend_Beam && linalg.length2(st.local_pos - local_p) <= 0.1225 {
				st.plastic_depth = clamp(st.plastic_depth + add_depth, -max_depth, max_depth)
				st.elastic_depth = 0.0
				st.radius        = max(st.radius, rad)
				st.bend_axis     = local_beam
				st.local_normal  = local_n
				st.age           = 0.0
				merged_total_angle = (st.plastic_depth + st.elastic_depth) / max(st.radius, f32(0.15))
				merged = true
				break
			}
		}
		if !merged {
			if len(vol.soft_deform_stamps) >= 64 {
				ordered_remove(&vol.soft_deform_stamps, 0)
			}
			append(&vol.soft_deform_stamps, CSG_Soft_Deform_Stamp{
				local_pos     = local_p,
				local_normal  = local_n,
				bend_axis     = local_beam,
				radius        = rad,
				plastic_depth = add_depth,
				elastic_depth = 0.0,
				elastic_vel   = 0.0,
				stiffness     = max(row.deform_stiffness, 4.0),
				damping       = max(row.elastic_recovery_rate, 0.8),
				mode          = .Bend_Beam,
				age           = 0.0,
			})
			merged_total_angle = add_depth / rad
		}
		context.allocator = prev_alloc

		if auto_fracture_rad > 0.0 && abs(merged_total_angle) >= auto_fracture_rad {
			slice_d := linalg.dot(local_beam, local_p)
			if csg_volume_clip_by_plane(vol, local_beam, slice_d, .Split_Both) > 0 {
				fractured = true
				affected += 1
				continue
			}
		}

		if merged && gfx.device() != nil && _csg_gpu_deform_has_volume(vol.owner) {
			vol.deform_gpu_dirty = true
			csg_volume_update_deform_colliders_fast(vol)
			affected += 1
			continue
		}

		vol.gpu_dirty = true
		for _, ch in vol.chunks {
			if ch != nil {
				ch.dirty_gpu = true
				ch.dirty_physics = true
			}
		}
		csg_volume_repack_gpu_mesh(vol)
		csg_volume_update_deform_colliders_fast(vol)
		affected += 1
	}
	return affected, fractured
}

// Applies a localized inward dent (`CSG_Soft_Deform_Mode.Dent_Inward`) and updates physics colliders.
destruct_dent :: proc(
	world_pos:    [3]f32,
	world_normal: [3]f32,
	radius:       f32 = 1.2,
	depth:        f32 = 0.35,
	target_vol:   ^CSGVolume = nil,
) -> i32 {
	applied := csg_apply_soft_deform_impulse(world_pos, world_normal, radius, depth, .Dent_Inward, target_vol)
	return i32(applied)
}

// Stamps a spherical boolean crater/blast at `world_pos` across active CSG / `.fmesh` volumes.
destruct_stamp :: proc(
	world_pos:    [3]f32,
	radius:       f32 = 1.2,
	impulse:      f32 = 12.0,
	cut_mat_guid: engine.Asset_GUID = {},
) -> i32 {
	return i32(csg_trigger_blast(world_pos, max(radius, f32(0.05)), impulse, cut_mat_guid))
}

// Slices all CSG / `.fmesh` volumes intersected by the world plane `(world_pos, plane_normal)` in two.
destruct_slice :: proc(
	world_pos:    [3]f32,
	plane_normal: [3]f32,
	split_gap:    f32 = 0.0,
	cut_mat_guid: engine.Asset_GUID = {},
) -> i32 {
	w := engine.ctx_world()
	if w == nil do return 0
	wn := linalg.normalize0(plane_normal)
	if linalg.length2(wn) < 0.25 do return 0

	owners := make([dynamic]engine.Transform_Handle, 0, 8, context.temp_allocator)
	it := engine.pool_iterator(csg_volumes(w))
	for vol, _ in engine.pool_next(&it) {
		if vol.enabled && vol.owner != {} {
			append(&owners, engine.Transform_Handle(vol.owner))
		}
	}

	sliced_total: i32 = 0
	for oh in owners {
		_, vol := engine.transform_get_comp(oh, CSGVolume)
		if vol == nil || !vol.enabled do continue

		tw := engine.transform_world(oh)
		model := engine.trs_matrix(tw.position, tw.rotation, tw.scale)
		inv_m := linalg.inverse(model)
		lp := (inv_m * [4]f32{world_pos.x, world_pos.y, world_pos.z, 1.0}).xyz

		m3 := matrix[3, 3]f32{
			model[0, 0], model[0, 1], model[0, 2],
			model[1, 0], model[1, 1], model[1, 2],
			model[2, 0], model[2, 1], model[2, 2],
		}
		ln := linalg.normalize0(linalg.transpose(m3) * wn)
		if linalg.length2(ln) < 0.25 do continue
		ld := linalg.dot(ln, lp)

		if vlo, vhi, vok := csg_volume_local_aabb(vol); vok {
			if linalg.length(lp - linalg.clamp(lp, vlo, vhi)) > 16.0 do continue
			min_s: f32 = 1e30
			max_s: f32 = -1e30
			for cz in 0 ..< 2 {
				for cy in 0 ..< 2 {
					for cx in 0 ..< 2 {
						c := [3]f32{vlo.x if cx == 0 else vhi.x, vlo.y if cy == 0 else vhi.y, vlo.z if cz == 0 else vhi.z}
						s := linalg.dot(ln, c) - ld
						min_s = min(min_s, s)
						max_s = max(max_s, s)
					}
				}
			}
			if min_s >= -1e-3 || max_s <= 1e-3 do continue
		}

		if csg_volume_clip_by_plane(vol, ln, ld, .Split_Both, split_gap, cut_mat_guid) > 0 {
			sliced_total += 1
		}
	}
	return sliced_total
}

// Assigns `mat_guid` as the strained/bent/scarred damage submesh material (slot 1) on `target`.
destruct_paint_damage_material :: proc(
	target:           engine.Transform_Handle,
	mat_guid:         engine.Asset_GUID,
	strain_threshold: f32 = 0.35,
) -> bool {
	if target == {} do return false
	_, vol := engine.transform_get_comp(target, CSGVolume)
	if vol == nil do return false
	vol.damage_material_guid = mat_guid
	vol.damage_strain_threshold = clamp(strain_threshold if strain_threshold > 1e-4 else f32(0.35), f32(0.05), f32(0.99))
	vol.gpu_dirty = true
	for _, ch in vol.chunks {
		if ch != nil do ch.dirty_gpu = true
	}
	csg_volume_repack_gpu_mesh(vol)
	return true
}
