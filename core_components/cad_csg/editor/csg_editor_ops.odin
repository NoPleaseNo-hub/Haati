package cad_csg_editor

// Editor-only CSG authoring operations: Brush detach, split-all, duplicate, reorder,
// subtracts-to-end, pivot recenter, drop-to-ground, and non-destructive multi-volume merge.
// Kept in `cad_csg_editor` so standalone runtime `app` builds never ship authoring code.

import "core:fmt"
import "core:math"
import "core:math/linalg"
import "core:strings"
import "haati:editor/undo"
import engine "haati:engine"
import cad_csg "haati:packages/cad_csg"

@(private = "file")
_clone_brush_shifted :: proc(src: cad_csg.CSG_Brush, offset: [3]f32) -> cad_csg.CSG_Brush {
	dst := src
	dst.name = strings.clone(src.name)
	dst.center = src.center + offset
	if len(src.profile_points) > 0 {
		dst.profile_points = make([dynamic]cad_csg.CSG_Profile_Point, len(src.profile_points))
		copy(dst.profile_points[:], src.profile_points[:])
	} else {
		dst.profile_points = nil
	}
	return dst
}

// Detaches a single authored `CSG_Brush` (`brush_idx`) out of `vol` into its own standalone
// `CSGVolume` GameObject in the scene hierarchy, optionally enabling Dynamic Physics
// (`is_dynamic_rigidbody = enable_dynamic_physics`) on the new CSG object.
// Also copies any subsequent overlapping `.Subtract` boolean cutouts so doorway/window holes stay intact.
@(private = "file")
_csg_detach_brush_to_volume_impl :: proc(
	vol:                    ^cad_csg.CSGVolume,
	brush_idx:              int,
	enable_dynamic_physics: bool,
	wrap_undo:              bool,
) -> engine.Transform_Handle {
	if vol == nil || brush_idx < 0 || brush_idx >= len(vol.brushes) do return {}
	w := engine.ctx_world()
	scene := engine.sm_scene_get_active()
	if w == nil || scene == nil do return {}

	vol_owner := vol.owner
	g_undo: undo.Group_Scope
	sess: undo.Edit_Session
	has_sess := false
	if wrap_undo {
		g_undo = undo.group_begin("Detach CSG Brush")
		if vh, _ := engine.transform_get_comp(vol_owner, cad_csg.CSGVolume); vh.handle != {} {
			sess = undo.edit_session_begin({undo.edit_target_whole(vh.handle)}, "Detach CSG Brush")
			has_sess = true
		}
	}
	defer if wrap_undo {
		if has_sess do undo.edit_session_abort(&sess)
		undo.group_end(&g_undo)
	}

	if len(vol.brushes) == 1 {
		cad_csg.csg_set_flag(vol, .Dynamic_Rigidbody, enable_dynamic_physics)
		vol.brushes[0].anchored = !enable_dynamic_physics
		cad_csg.csg_volume_rebuild(vol)
		cad_csg.csg_volume_sync_colliders_only(vol)
		if wrap_undo {
			if has_sess {
				undo.edit_session_end(&sess)
				has_sess = false
			}
			undo.group_commit(&g_undo)
			csg_history_reset(vol)
		}
		scene.dirty = true
		return engine.Transform_Handle(vol_owner)
	}

	if (.Compiled not_in vol.runtime_flags) {
		cad_csg.csg_volume_rebuild(vol)
	}

	target_b := vol.brushes[brush_idx]
	b_aabb := vol.brush_aabbs[brush_idx] if brush_idx < len(vol.brush_aabbs) else [2][3]f32{target_b.center - target_b.size * 0.5, target_b.center + target_b.size * 0.5}
	local_pivot := target_b.center

	tw := engine.transform_world(vol_owner)
	model := engine.trs_matrix(tw.position, tw.rotation, tw.scale)
	world_pos := (model * [4]f32{local_pivot.x, local_pivot.y, local_pivot.z, 1.0}).xyz

	root_h := engine.Transform_Handle(scene.root.handle)
	new_name := fmt.tprintf("CSG_%s", target_b.name if len(target_b.name) > 0 else "Object")
	new_h := engine.transform_new(new_name, root_h)
	engine.transform_ensure_unique_name(new_h)
	if nt := engine.pool_get(&w.transforms, engine.Handle(new_h)); nt != nil {
		nt.position = world_pos
		nt.rotation = tw.rotation
		nt.scale    = tw.scale
	}

	_, new_ptr := engine.transform_add_comp(new_h, .CSGVolume)
	new_vol := cast(^cad_csg.CSGVolume)new_ptr
	if new_vol == nil do return {}
	cad_csg.reset_CSGVolume(new_vol)

	// Re-fetch `vol` in case `transform_add_comp` reallocated the `CSGVolume` component pool!
	_, vol_re := engine.transform_get_comp(vol_owner, cad_csg.CSGVolume)
	if vol_re == nil do return {}
	vol := vol_re

	new_vol.chunk_size                 = vol.chunk_size
	cad_csg.csg_set_flag(new_vol, .Dynamic_Rigidbody, enable_dynamic_physics)
	cad_csg.csg_set_flag(new_vol, .Spawn_Debris, (.Spawn_Debris in vol.flags))
	cad_csg.csg_set_flag(new_vol, .Cast_Planar_Shadows, !enable_dynamic_physics && (.Cast_Planar_Shadows in vol.flags))

	main_clone := _clone_brush_shifted(target_b, -local_pivot)
	main_clone.op = .Add
	if enable_dynamic_physics {
		main_clone.anchored = false
	}
	append(&new_vol.brushes, main_clone)

	if target_b.op == .Add {
		for k := brush_idx + 1; k < len(vol.brushes); k += 1 {
			sub_b := vol.brushes[k]
			if sub_b.op != .Subtract do continue
			sub_aabb := vol.brush_aabbs[k] if k < len(vol.brush_aabbs) else [2][3]f32{sub_b.center - sub_b.size * 0.5, sub_b.center + sub_b.size * 0.5}
			if cad_csg.aabb_overlaps(b_aabb[0], b_aabb[1], sub_aabb[0], sub_aabb[1], 0.05) {
				append(&new_vol.brushes, _clone_brush_shifted(sub_b, -local_pivot))
			}
		}
	}

	if len(vol.brushes[brush_idx].name) > 0 {
		delete(vol.brushes[brush_idx].name)
	}
	if vol.brushes[brush_idx].profile_points != nil {
		delete(vol.brushes[brush_idx].profile_points)
	}
	ordered_remove(&vol.brushes, brush_idx)

	cad_csg.csg_volume_rebuild(vol)
	cad_csg.csg_volume_sync_colliders_only(vol)
	cad_csg.csg_volume_rebuild(new_vol)
	cad_csg.csg_volume_sync_colliders_only(new_vol)
	undo.record_create(new_h, root_h)
	if wrap_undo {
		if has_sess {
			undo.edit_session_end(&sess)
			has_sess = false
		}
		undo.group_commit(&g_undo)
		csg_history_reset(vol)
	}
	scene.dirty = true
	return new_h
}

csg_detach_brush_to_volume :: proc(
	vol:                    ^cad_csg.CSGVolume,
	brush_idx:              int,
	enable_dynamic_physics: bool = true,
) -> engine.Transform_Handle {
	return _csg_detach_brush_to_volume_impl(vol, brush_idx, enable_dynamic_physics, wrap_undo = true)
}

// Splits all additive brushes in `vol` (beyond the first brush) into individual standalone
// `CSGVolume` GameObjects in the scene hierarchy inside a single atomic undo group.
csg_split_all_brushes_to_volumes :: proc(vol: ^cad_csg.CSGVolume, enable_physics_on_unanchored: bool = false) -> int {
	if vol == nil || len(vol.brushes) <= 1 do return 0
	vol_owner := vol.owner
	g_sp := undo.group_begin("Split CSG Brushes")
	defer undo.group_end(&g_sp)
	sess: undo.Edit_Session
	has_sess := false
	if vh, _ := engine.transform_get_comp(vol_owner, cad_csg.CSGVolume); vh.handle != {} {
		sess = undo.edit_session_begin({undo.edit_target_whole(vh.handle)}, "Split CSG Brushes")
		has_sess = true
	}
	spawned := 0
	for i := len(vol.brushes) - 1; i >= 1; i -= 1 {
		_, cur_vol := engine.transform_get_comp(vol_owner, cad_csg.CSGVolume)
		if cur_vol == nil || i >= len(cur_vol.brushes) do break
		if cur_vol.brushes[i].op != .Add do continue
		dyn := enable_physics_on_unanchored && !cur_vol.brushes[i].anchored
		if h := _csg_detach_brush_to_volume_impl(cur_vol, i, dyn, wrap_undo = false); h != {} {
			spawned += 1
		}
	}
	if spawned > 0 {
		if has_sess do undo.edit_session_end(&sess)
		undo.group_commit(&g_sp)
		if _, vol_re := engine.transform_get_comp(vol_owner, cad_csg.CSGVolume); vol_re != nil {
			csg_history_reset(vol_re)
		}
	} else if has_sess {
		undo.edit_session_abort(&sess)
	}
	return spawned
}

// Duplicates `brush_idx` inside `vol` with an optional local-space offset (`{0.25, 0, 0.25}`),
// returning the newly appended brush index.
csg_volume_duplicate_brush :: proc(vol: ^cad_csg.CSGVolume, brush_idx: int, local_offset: [3]f32 = {0.25, 0, 0.25}) -> int {
	if vol == nil || brush_idx < 0 || brush_idx >= len(vol.brushes) do return -1
	if vol.next_brush_id == 0 do vol.next_brush_id = u32(len(vol.brushes) + 1)
	new_id := vol.next_brush_id
	vol.next_brush_id += 1

	src := vol.brushes[brush_idx]
	dup := _clone_brush_shifted(src, local_offset)
	dup.id = new_id
	delete(dup.name)
	dup.name = fmt.aprintf("%s_Copy", src.name if len(src.name) > 0 else "Brush")
	append(&vol.brushes, dup)

	cad_csg.csg_volume_rebuild(vol)
	cad_csg.csg_volume_sync_colliders_only(vol)
	if s := engine.sm_scene_get_active(); s != nil do s.dirty = true
	return len(vol.brushes) - 1
}

// Moves `brush_idx` up (`delta = -1`) or down (`delta = +1`) in the CSG Brush Stack,
// returning the new index of the moved brush.
csg_volume_move_brush_order :: proc(vol: ^cad_csg.CSGVolume, brush_idx: int, delta: int) -> int {
	if vol == nil || brush_idx < 0 || brush_idx >= len(vol.brushes) || delta == 0 do return brush_idx
	dst := clamp(brush_idx + delta, 0, len(vol.brushes) - 1)
	if dst == brush_idx do return brush_idx

	tmp := vol.brushes[brush_idx]
	if dst < brush_idx {
		for i := brush_idx; i > dst; i -= 1 {
			vol.brushes[i] = vol.brushes[i - 1]
		}
	} else {
		for i := brush_idx; i < dst; i += 1 {
			vol.brushes[i] = vol.brushes[i + 1]
		}
	}
	vol.brushes[dst] = tmp

	cad_csg.csg_volume_rebuild(vol)
	cad_csg.csg_volume_sync_colliders_only(vol)
	if s := engine.sm_scene_get_active(); s != nil do s.dirty = true
	return dst
}

// Reorders `vol.brushes` stably so all `.Add` solid brushes evaluate BEFORE `.Subtract` brushes.
csg_volume_move_subtracts_to_end :: proc(vol: ^cad_csg.CSGVolume) -> int {
	if vol == nil || len(vol.brushes) <= 1 do return 0
	adds := make([dynamic]cad_csg.CSG_Brush, 0, len(vol.brushes), context.temp_allocator)
	subs := make([dynamic]cad_csg.CSG_Brush, 0, len(vol.brushes), context.temp_allocator)
	moved := 0
	seen_sub := false
	for b in vol.brushes {
		if b.op == .Subtract {
			seen_sub = true
			append(&subs, b)
		} else {
			if seen_sub do moved += 1
			append(&adds, b)
		}
	}
	if moved == 0 do return 0
	idx := 0
	for b in adds { vol.brushes[idx] = b; idx += 1 }
	for b in subs { vol.brushes[idx] = b; idx += 1 }
	cad_csg.csg_volume_rebuild(vol)
	cad_csg.csg_volume_sync_colliders_only(vol)
	if s := engine.sm_scene_get_active(); s != nil do s.dirty = true
	return moved
}

// Recenters `vol`'s Transform pivot to the exact geometric center of its compiled CSG AABB
// without moving any vertex in 3D World Space.
csg_volume_recenter_pivot :: proc(vol: ^cad_csg.CSGVolume) -> bool {
	if vol == nil do return false
	w := engine.ctx_world()
	owner := engine.Transform_Handle(vol.owner)
	if w == nil || owner == {} || !engine.pool_valid(&w.transforms, engine.Handle(owner)) do return false

	lo, hi, ok := cad_csg.csg_volume_local_aabb(vol)
	if !ok do return false
	local_c := (lo + hi) * 0.5
	if linalg.length2(local_c) < 1e-6 do return false

	tw := engine.transform_world(owner)
	model := engine.trs_matrix(tw.position, tw.rotation, tw.scale)
	world_c := (model * [4]f32{local_c.x, local_c.y, local_c.z, 1.0}).xyz
	world_delta := world_c - tw.position

	nt := engine.pool_get(&w.transforms, engine.Handle(owner))
	if nt == nil do return false

	if nt.parent.handle != {} && engine.pool_valid(&w.transforms, nt.parent.handle) {
		ptw := engine.transform_world(engine.Transform_Handle(nt.parent.handle))
		pmat := engine.trs_matrix(ptw.position, ptw.rotation, ptw.scale)
		if abs(linalg.determinant(pmat)) < 1e-8 do return false
		inv_p := linalg.inverse(pmat)
		nt.position = (inv_p * [4]f32{world_c.x, world_c.y, world_c.z, 1.0}).xyz
	} else {
		nt.position += world_delta
	}

	off := -local_c
	for &b in vol.brushes            { b.center += off }
	for &rb in vol.recorded_blasts   { rb.local_pos += off }
	for &sd in vol.soft_deform_stamps { sd.local_pos += off }
	if fk := cad_csg.csg_faker(vol); fk != nil {
		if !engine.asset_guid_is_empty(fk.mesh_guid) {
			fk.mesh_offset += off
		}
		for &pl in fk.slice_planes {
			pl.w += pl.x * off.x + pl.y * off.y + pl.z * off.z
		}
	}
	if vol.kind != .Faker_Mesh {
		for &ap in vol.analytic_prims {
			ap.local_pos += off
		}
	}
	for &h in vol.runtime_hulls {
		for &p in h.planes {
			p.dist += linalg.dot(p.normal, off)
		}
		h.aabb_min += off
		h.aabb_max += off
		h.centroid += off
	}
	engine.wg_mark_transform_dirty(engine.Handle(owner))

	cad_csg.csg_volume_rebuild(vol)
	cad_csg.csg_volume_sync_colliders_only(vol)
	if s := engine.sm_scene_get_active(); s != nil do s.dirty = true
	return true
}

// Shifts `vol`'s entity vertically so the lowest point of its compiled CSG geometry rests flush on `ground_y`.
csg_volume_drop_to_ground :: proc(vol: ^cad_csg.CSGVolume, ground_y: f32 = 0.0) -> bool {
	if vol == nil do return false
	w := engine.ctx_world()
	owner := engine.Transform_Handle(vol.owner)
	if w == nil || owner == {} || !engine.pool_valid(&w.transforms, engine.Handle(owner)) do return false

	lo, hi, ok := cad_csg.csg_volume_local_aabb(vol)
	if !ok do return false
	tw := engine.transform_world(owner)
	model := engine.trs_matrix(tw.position, tw.rotation, tw.scale)

	corners := [8][3]f32{
		{lo.x, lo.y, lo.z}, {hi.x, lo.y, lo.z},
		{lo.x, hi.y, lo.z}, {hi.x, hi.y, lo.z},
		{lo.x, lo.y, hi.z}, {hi.x, lo.y, hi.z},
		{lo.x, hi.y, hi.z}, {hi.x, hi.y, hi.z},
	}
	min_wy := (model * [4]f32{corners[0].x, corners[0].y, corners[0].z, 1.0}).y
	for c in corners[1:] {
		wy := (model * [4]f32{c.x, c.y, c.z, 1.0}).y
		if wy < min_wy do min_wy = wy
	}

	dy := ground_y - min_wy
	if abs(dy) < 1e-5 do return true
	engine.transform_set_world_position(owner, tw.position + [3]f32{0, dy, 0})
	engine.wg_mark_transform_dirty(engine.Handle(owner))
	cad_csg.csg_volume_sync_colliders_only(vol)
	if s := engine.sm_scene_get_active(); s != nil do s.dirty = true
	return true
}

// Non-Destructive Multi-CSG Brush Join: transforms all authored `CSG_Brush` entries and blasts
// of `tool_handles` from World Space into `target_h`'s local space.
csg_merge_volumes_non_destructive :: proc(
	target_h:         engine.Transform_Handle,
	tool_handles:     []engine.Transform_Handle,
	flip_to_subtract: bool = false,
	consume_tools:    bool = true,
	recenter_pivot:   bool = false,
) -> bool {
	w := engine.ctx_world()
	if w == nil || target_h == {} || len(tool_handles) == 0 do return false
	if !engine.pool_valid(&w.transforms, engine.Handle(target_h)) do return false
	vol_a_h, vol_a := engine.transform_get_comp(target_h, cad_csg.CSGVolume)
	if vol_a == nil || !vol_a.enabled do return false

	tw_a   := engine.transform_world(target_h)
	mat_a  := engine.trs_matrix(tw_a.position, tw_a.rotation, tw_a.scale)
	if abs(linalg.determinant(mat_a)) < 1e-8 do return false

	g_merge := undo.group_begin("Merge CSG Volumes")
	defer undo.group_end(&g_merge)
	sess: undo.Edit_Session
	has_sess := false
	if tr_a := engine.pool_get(&w.transforms, engine.Handle(target_h)); tr_a != nil && vol_a_h.handle != {} {
		sess = undo.edit_session_begin({
			undo.edit_target_transform(target_h, &tr_a.position, typeid_of([3]f32)),
			undo.edit_target_whole(vol_a_h.handle),
		}, "Merge CSG Volumes")
		has_sess = true
	}
	defer if has_sess do undo.edit_session_abort(&sess)
	inv_a  := linalg.inverse(mat_a)
	qa     := quaternion(x = tw_a.rotation.x, y = tw_a.rotation.y, z = tw_a.rotation.z, w = tw_a.rotation.w)
	inv_qa := linalg.quaternion_inverse(qa)
	safe_sa := [3]f32{
		abs(tw_a.scale.x) > 1e-4 ? tw_a.scale.x : 1.0,
		abs(tw_a.scale.y) > 1e-4 ? tw_a.scale.y : 1.0,
		abs(tw_a.scale.z) > 1e-4 ? tw_a.scale.z : 1.0,
	}

	if vol_a.next_brush_id == 0 do vol_a.next_brush_id = u32(len(vol_a.brushes) + 1)
	merged_any := false
	to_destroy := make([dynamic]engine.Transform_Handle, 0, len(tool_handles), context.temp_allocator)

	for th in tool_handles {
		if th == {} || th == target_h || !engine.pool_valid(&w.transforms, engine.Handle(th)) do continue
		_, vol_b := engine.transform_get_comp(th, cad_csg.CSGVolume)
		if vol_b == nil || (len(vol_b.brushes) == 0 && len(vol_b.runtime_hulls) == 0) do continue

		tw_b  := engine.transform_world(th)
		mat_b := engine.trs_matrix(tw_b.position, tw_b.rotation, tw_b.scale)
		mat_b_to_a := inv_a * mat_b
		qb    := quaternion(x = tw_b.rotation.x, y = tw_b.rotation.y, z = tw_b.rotation.z, w = tw_b.rotation.w)
		rel_q := inv_qa * qb
		fwd_x := linalg.quaternion128_mul_vector3(rel_q, [3]f32{1, 0, 0})
		delta_yaw_deg := math.atan2(-fwd_x.z, fwd_x.x) * (180.0 / math.PI)
		scale_ratio := [3]f32{
			abs(tw_b.scale.x / safe_sa.x),
			abs(tw_b.scale.y / safe_sa.y),
			abs(tw_b.scale.z / safe_sa.z),
		}

		for src_b in vol_b.brushes {
			nb := _clone_brush_shifted(src_b, {0, 0, 0})
			nb.id = vol_a.next_brush_id
			vol_a.next_brush_id += 1
			if flip_to_subtract {
				nb.op = (src_b.op == .Add) ? .Subtract : .Add
			}

			w_cent := (mat_b * [4]f32{src_b.center.x, src_b.center.y, src_b.center.z, 1.0}).xyz
			nb.center  = (inv_a * [4]f32{w_cent.x, w_cent.y, w_cent.z, 1.0}).xyz
			nb.size    = src_b.size * scale_ratio
			nb.yaw_deg = src_b.yaw_deg + delta_yaw_deg

			if src_b.primitive == .Profile_2D {
				wu := (mat_b_to_a * [4]f32{src_b.plane_u.x, src_b.plane_u.y, src_b.plane_u.z, 0.0}).xyz
				wv := (mat_b_to_a * [4]f32{src_b.plane_v.x, src_b.plane_v.y, src_b.plane_v.z, 0.0}).xyz
				wn := (mat_b_to_a * [4]f32{src_b.plane_normal.x, src_b.plane_normal.y, src_b.plane_normal.z, 0.0}).xyz
				u_len := max(linalg.length(wu), f32(1e-4))
				v_len := max(linalg.length(wv), f32(1e-4))
				n_len := max(linalg.length(wn), f32(1e-4))
				nb.plane_u        = wu / u_len
				nb.plane_v        = wv / v_len
				nb.plane_normal   = wn / n_len
				nb.extrude_height = src_b.extrude_height * n_len
				for &pt in nb.profile_points {
					pt.uv.x *= u_len
					pt.uv.y *= v_len
				}
			}
			append(&vol_a.brushes, nb)
			merged_any = true
		}

		if len(vol_b.runtime_hulls) > 0 && !flip_to_subtract {
			if det_ba := linalg.determinant(mat_b_to_a); !math.is_nan(det_ba) && !math.is_inf(det_ba, 0) && abs(det_ba) >= 1e-12 {
				inv_t_ba := linalg.transpose(linalg.matrix4_inverse(mat_b_to_a))
				if vol_a.runtime_hulls == nil {
					vol_a.runtime_hulls = make([dynamic]cad_csg.CSG_Convex, 0, len(vol_b.runtime_hulls))
				}
				for rh in vol_b.runtime_hulls {
					nh := cad_csg.CSG_Convex{
						planes         = make([dynamic]cad_csg.CSG_Plane, 0, len(rh.planes)),
						anchored       = rh.anchored,
						indestructible = rh.indestructible,
						brush_id       = rh.brush_id,
					}
					for p in rh.planes {
						pt_b := p.normal * p.dist
						pt_a := (mat_b_to_a * [4]f32{pt_b.x, pt_b.y, pt_b.z, 1.0}).xyz
						n_a := linalg.normalize0((inv_t_ba * [4]f32{p.normal.x, p.normal.y, p.normal.z, 0.0}).xyz)
						if linalg.length2(n_a) < 0.25 do n_a = p.normal
						np := p
						np.normal = n_a
						np.dist   = linalg.dot(n_a, pt_a)
						append(&nh.planes, np)
					}
					if cad_csg.convex_rebuild_bounds_and_prune(&nh, prune_redundant = false) {
						append(&vol_a.runtime_hulls, nh)
						merged_any = true
					} else {
						cad_csg.convex_destroy(&nh)
					}
				}
			}
		}

		for rb in vol_b.recorded_blasts {
			w_bp := (mat_b * [4]f32{rb.local_pos.x, rb.local_pos.y, rb.local_pos.z, 1.0}).xyz
			nrb := rb
			nrb.local_pos = (inv_a * [4]f32{w_bp.x, w_bp.y, w_bp.z, 1.0}).xyz
			nrb.radius   *= (scale_ratio.x + scale_ratio.y + scale_ratio.z) / 3.0
			if nrb.has_stamp {
				nrb.local_half = {nrb.local_half.x * scale_ratio.x, nrb.local_half.y * scale_ratio.y, nrb.local_half.z * scale_ratio.z}
				if linalg.length2(nrb.local_rot) > 1e-6 {
					q_rel := linalg.normalize(linalg.quaternion_inverse(engine.quat_to_native(tw_a.rotation)) * engine.quat_to_native(tw_b.rotation))
					nrb.local_rot = engine.quat_from_native(linalg.normalize(q_rel * engine.quat_to_native(nrb.local_rot)))
				}
			}
			append(&vol_a.recorded_blasts, nrb)
		}

		if consume_tools {
			append(&to_destroy, th)
		}
	}

	if !merged_any do return false
	if recenter_pivot {
		if _, vol_rc := engine.transform_get_comp(target_h, cad_csg.CSGVolume); vol_rc != nil {
			_ = csg_volume_recenter_pivot(vol_rc)
		}
	}
	if _, vol_re := engine.transform_get_comp(target_h, cad_csg.CSGVolume); vol_re != nil {
		cad_csg.csg_volume_rebuild(vol_re)
		cad_csg.csg_volume_sync_colliders_only(vol_re)
	}
	if has_sess {
		undo.edit_session_end(&sess)
		has_sess = false
	}
	for dh in to_destroy {
		if engine.pool_valid(&w.transforms, engine.Handle(dh)) {
			del_cmd, del_ok := undo.record_delete_pre(dh)
			engine.transform_destroy(dh)
			if del_ok do undo.record_commit(&del_cmd)
		}
	}
	undo.group_commit(&g_merge)
	if _, vol_after := engine.transform_get_comp(target_h, cad_csg.CSGVolume); vol_after != nil {
		csg_history_reset(vol_after)
	}
	if s := engine.sm_scene_get_active(); s != nil do s.dirty = true
	return true
}
