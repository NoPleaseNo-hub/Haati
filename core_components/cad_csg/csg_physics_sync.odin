package cad_csg

// CSGVolume SDF physics body sync, deform warps, `.fmesh` Cut64 blasts, lazy collider tiers & dynamic rigidbodies.

import "base:runtime"
import "core:math"
import "core:math/linalg"
import engine "haati:engine"
import physics3d "haati:packages/physics3d"
import sdf "haati:packages/physics_sdf"

// ============================================================================
// SDF PHYSICS SYNC FOR STATIC CHUNKS & DYNAMIC DEBRIS
// ============================================================================

@(init)
@(private = "file")
_csg_register_physics_suppression_hook :: proc "contextless" () {
	physics3d.owner_has_active_csg_volume = proc(w: ^engine.World, owner: engine.Transform_Handle) -> bool {
		if w == nil || owner == {} || !engine.pool_valid(&w.transforms, engine.Handle(owner)) do return false
		_, vol := engine.transform_get_comp(owner, CSGVolume)
		return vol != nil && vol.enabled && vol.kind != .Ghoul_Bone
	}
}

@(private = "file")
_chunk_world_bounds :: proc(ch: ^CSG_Chunk, tw: engine.Transform_World) -> (wmin, wmax: [3]f32) {
	center := (ch.aabb_min + ch.aabb_max) * 0.5
	ext := (ch.aabb_max - ch.aabb_min) * 0.5
	abs_s := [3]f32{abs(tw.scale.x), abs(tw.scale.y), abs(tw.scale.z)}
	w_ext := [3]f32{ext.x * abs_s.x, ext.y * abs_s.y, ext.z * abs_s.z}
	max_r := max(w_ext.x, max(w_ext.y, w_ext.z)) * 1.75
	scaled_c := [3]f32{center.x * tw.scale.x, center.y * tw.scale.y, center.z * tw.scale.z}
	rot_q := engine.quat_to_native(tw.rotation)
	if linalg.length2(rot_q) < 1e-6 do rot_q = quaternion128(1)
	w_center := tw.position + linalg.quaternion128_mul_vector3(rot_q, scaled_c)
	return w_center - max_r, w_center + max_r
}

_csg_expand_local_aabb_for_bend_warps :: proc(lmin, lmax: [3]f32, warps: ^sdf.SDF_Bend_Warp_List) -> (emin, emax: [3]f32) {
	emin = lmin
	emax = lmax
	if warps == nil || warps.count == 0 do return
	cnt := min(int(warps.count), sdf.SDF_MAX_BEND_WARPS)
	for cz in 0 ..< 2 {
		for cy in 0 ..< 2 {
			for cx in 0 ..< 2 {
				p := [3]f32{
					lmin.x if cx == 0 else lmax.x,
					lmin.y if cy == 0 else lmax.y,
					lmin.z if cz == 0 else lmax.z,
				}
				for wi in 0 ..< cnt {
					p, _, _ = sdf.sdf_bend_point_forward(warps.warps[wi], p)
				}
				emin = linalg.min(emin, p)
				emax = linalg.max(emax, p)
			}
		}
	}
	pad := [3]f32{0.15, 0.15, 0.15}
	return emin - pad, emax + pad
}

_csg_expand_local_aabb_for_deform_stamps :: proc(lmin, lmax: [3]f32, stamps: ^sdf.SDF_Deform_Stamp_List) -> (emin, emax: [3]f32) {
	emin = lmin
	emax = lmax
	if stamps == nil || stamps.count == 0 do return
	cnt := min(int(stamps.count), sdf.SDF_MAX_DEFORM_STAMPS)
	for i in 0 ..< cnt {
		st := stamps.stamps[i]
		if abs(st.depth) < 1e-5 do continue
		R := max(st.radius, f32(0.15))
		smin := st.center - [3]f32{R, R, R}
		smax := st.center + [3]f32{R, R, R}
		if smax.x < lmin.x - 0.25 || smin.x > lmax.x + 0.25 ||
		   smax.y < lmin.y - 0.25 || smin.y > lmax.y + 0.25 ||
		   smax.z < lmin.z - 0.25 || smin.z > lmax.z + 0.25 {
			continue
		}
		reach := abs(st.depth) * 1.25 + 0.15
		near_c := linalg.clamp(st.center, lmin, lmax)
		emin = linalg.min(emin, near_c - [3]f32{reach, reach, reach})
		emax = linalg.max(emax, near_c + [3]f32{reach, reach, reach})
		emin = linalg.min(emin, linalg.max(smin, lmin) - [3]f32{reach, reach, reach})
		emax = linalg.max(emax, linalg.min(smax, lmax) + [3]f32{reach, reach, reach})
	}
	return
}

// Attaches active `.Bend_Beam` and non-bend (`Dent_Inward`, `Bulge_Outward`, `Shockwave_Ripple`, `Twist_Shear`)
// deform warps directly onto `b.shape`, shifting cleanly by `-b.com_local` and expanding broadphase bounds.
@(private = "package")
_csg_attach_deform_warps_to_sdf_body :: proc(
	vol:   ^CSGVolume,
	b:     ^sdf.SDF_Body,
	scale: [3]f32,
	alloc  := context.allocator,
) {
	if vol == nil || b == nil do return
	if b.shape.owns_bend_warps && b.shape.bend_warps != nil {
		free(b.shape.bend_warps, alloc)
		b.shape.bend_warps = nil
		b.shape.owns_bend_warps = false
	}
	if b.shape.owns_deform_stamps && b.shape.deform_stamps != nil {
		free(b.shape.deform_stamps, alloc)
		b.shape.deform_stamps = nil
		b.shape.owns_deform_stamps = false
	}

	if base_min, base_max, base_ok := sdf.sdf_compute_shape_base_local_aabb(&b.shape); base_ok {
		b.shape.local_aabb_min = base_min
		b.shape.local_aabb_max = base_max
	}

	if (.Soft_Deform not_in vol.flags) || len(vol.soft_deform_stamps) == 0 {
		sdf.sdf_update_body_world_aabb(b)
		return
	}

	abs_s := [3]f32{
		abs(scale.x) if abs(scale.x) > 1e-4 else 1.0,
		abs(scale.y) if abs(scale.y) > 1e-4 else 1.0,
		abs(scale.z) if abs(scale.z) > 1e-4 else 1.0,
	}
	max_s := max(abs_s.x, max(abs_s.y, abs_s.z))

	wlist: sdf.SDF_Bend_Warp_List
	slist: sdf.SDF_Deform_Stamp_List

	// Collect active bend & non-bend stamps so we always keep the newest up to `SDF_MAX_BEND_WARPS` / `SDF_MAX_DEFORM_STAMPS`.
	bend_indices     := make([dynamic]int, 0, len(vol.soft_deform_stamps), context.temp_allocator)
	non_bend_indices := make([dynamic]int, 0, len(vol.soft_deform_stamps), context.temp_allocator)
	for st, idx in vol.soft_deform_stamps {
		if st.mode == .Bend_Beam {
			if abs(st.plastic_depth + st.elastic_depth) > 1e-5 {
				append(&bend_indices, idx)
			}
		} else if abs(st.plastic_depth + st.elastic_depth) > 1e-5 {
			append(&non_bend_indices, idx)
		}
	}

	bend_start := max(0, len(bend_indices) - sdf.SDF_MAX_BEND_WARPS)
	for k in bend_start ..< len(bend_indices) {
		st := vol.soft_deform_stamps[bend_indices[k]]
		if int(wlist.count) < sdf.SDF_MAX_BEND_WARPS {
			if warp, ok := csg_deform_stamp_to_bend_warp(st, scale); ok {
				warp.pivot -= b.com_local
				wlist.warps[wlist.count] = warp
				wlist.count += 1
			}
		}
	}

	start_idx := max(0, len(non_bend_indices) - sdf.SDF_MAX_DEFORM_STAMPS)
	safe_s := [3]f32{
		scale.x >= 0 ? max(scale.x, f32(1e-4)) : min(scale.x, f32(-1e-4)),
		scale.y >= 0 ? max(scale.y, f32(1e-4)) : min(scale.y, f32(-1e-4)),
		scale.z >= 0 ? max(scale.z, f32(1e-4)) : min(scale.z, f32(-1e-4)),
	}
	for k in start_idx ..< len(non_bend_indices) {
		st := vol.soft_deform_stamps[non_bend_indices[k]]
		total_d := st.plastic_depth + st.elastic_depth
		n_raw := st.local_normal * safe_s
		n_len := linalg.length(n_raw)
		n_unit := (n_raw / n_len) if n_len > 1e-6 else [3]f32{0, 1, 0}
		eff_depth := total_d * n_len if (st.mode == .Dent_Inward || st.mode == .Bulge_Outward || st.mode == .Shockwave_Ripple) else total_d * max_s
		kind := sdf.SDF_Deform_Stamp_Kind.Dent_Inward
		#partial switch st.mode {
		case .Dent_Inward:      kind = .Dent_Inward
		case .Bulge_Outward:    kind = .Bulge_Outward
		case .Shockwave_Ripple: kind = .Shockwave_Ripple
		case .Twist_Shear:      kind = .Twist_Shear
		}
		slist.stamps[slist.count] = sdf.SDF_Deform_Stamp_Warp{
			center = st.local_pos * safe_s - b.com_local,
			normal = n_unit,
			radius = max(st.radius * max_s, f32(0.15)),
			depth  = eff_depth,
			age    = st.age,
			kind   = kind,
		}
		slist.count += 1
	}

	if slist.count > 0 {
		sptr := new(sdf.SDF_Deform_Stamp_List, alloc)
		sptr^ = slist
		b.shape.deform_stamps = sptr
		b.shape.owns_deform_stamps = true
		b.shape.local_aabb_min, b.shape.local_aabb_max = _csg_expand_local_aabb_for_deform_stamps(b.shape.local_aabb_min, b.shape.local_aabb_max, sptr)
	}

	if wlist.count > 0 {
		wptr := new(sdf.SDF_Bend_Warp_List, alloc)
		wptr^ = wlist
		b.shape.bend_warps = wptr
		b.shape.owns_bend_warps = true
		b.shape.local_aabb_min, b.shape.local_aabb_max = _csg_expand_local_aabb_for_bend_warps(b.shape.local_aabb_min, b.shape.local_aabb_max, wptr)
	}

	sdf.sdf_update_body_world_aabb(b)
}

// Fast ~2µs collider update for live Soft Deform stamps/bends (both Edit & Play mode, static & dynamic).
// Updates analytic warps directly on existing SDF bodies and wakes any sleeping bodies resting on them;
// falls back to full collider creation if the volume's SDF bodies haven't been built yet.
csg_volume_update_deform_colliders_fast :: proc(vol: ^CSGVolume) {
	if vol == nil || (.Faker_Hold_Physics in vol.runtime_flags) do return
	if !physics3d._state.world_ready || physics3d._state.world == nil {
		for _, ch in vol.chunks {
			if ch != nil do ch.dirty_physics = true
		}
		return
	}

	need_full_sync := false
	{
		wlock := physics3d.physics_write_lock()
		defer physics3d.physics_write_unlock(wlock)
		sw := physics3d._state.world
		if !physics3d._state.world_ready || sw == nil do return

		tw := engine.transform_world(vol.owner)
		alloc := runtime.default_allocator()
		updated_any := false

		update_body :: proc(vol: ^CSGVolume, sw: ^sdf.SDF_World, bid: physics3d.BodyID, scale: [3]f32, alloc: runtime.Allocator) -> bool {
			if !physics3d.is_body_valid(bid) do return false
			sid := physics3d.body_id_to_sdf(bid)
			if !sdf.sdf_body_is_valid(sw, sid) do return false
			b := &sw.bodies[sid]
			old_min, old_max := b.world_aabb_min, b.world_aabb_max
			_csg_attach_deform_warps_to_sdf_body(vol, b, scale, alloc)
			sdf.sdf_wake_bodies_overlapping_aabb(sw, old_min, old_max, 0.25)
			sdf.sdf_wake_bodies_overlapping_aabb(sw, b.world_aabb_min, b.world_aabb_max, 0.25)
			return true
		}

		if (.Dynamic_Rigidbody in vol.flags) {
			if update_body(vol, sw, vol.dynamic_body, tw.scale, alloc) {
				updated_any = true
			}
		} else {
			if _faker_mesh_eligible(vol) && update_body(vol, sw, vol.faker_static_body, tw.scale, alloc) {
				updated_any = true
			}
			for _, ch in vol.chunks {
				if ch == nil do continue
				if update_body(vol, sw, ch.static_body, tw.scale, alloc) {
					ch.dirty_physics = false
					updated_any = true
				}
			}
		}

		if updated_any {
			sw._sap_dirty = true
		} else {
			need_full_sync = true
		}
	}

	if need_full_sync {
		csg_volume_sync_colliders_only(vol)
	}
}

// Ensures `ch.destructible_hulls` reflects any carved `.Lazy_Voxel_SDF` state whenever a chunk
// needs convex hulls (non-unit scale static collider, `.Dynamic_Rigidbody`, or hull-based rebuild).
@(private = "package")
_csg_ensure_chunk_coarse_hulls :: proc(ch: ^CSG_Chunk, alloc: runtime.Allocator) {
	if ch == nil || ch.voxel_grid64 == nil || !ch.voxel_grid64.has_cuts do return
	if !ch.coarse_hulls_dirty && len(ch.destructible_hulls) > 0 do return
	csg_voxel64_build_coarse_hulls(ch.voxel_grid64, &ch.destructible_hulls, alloc)
	ch.coarse_hulls_dirty = false
}

@(private = "package")
_sync_chunk_physics_body :: proc(vol: ^CSGVolume, ch: ^CSG_Chunk) {
	wlock := physics3d.physics_write_lock()
	defer physics3d.physics_write_unlock(wlock)
	sw := physics3d._state.world
	if !physics3d._state.world_ready || sw == nil do return
	tw := engine.transform_world(vol.owner)

	// Remove existing static body only if chunk truly became empty (never during async-triangulate hull-only stage)
	has_geom := len(ch.indices) >= 3 || len(ch.destructible_hulls) > 0 || len(ch.indestructible_hulls) > 0 || (ch.voxel_grid64 != nil && ch.voxel_grid64.has_cuts)
	if !has_geom {
		if physics3d.is_body_valid(ch.static_body) {
			_csg_remove_sdf_body(&ch.static_body)
			wmin, wmax := _chunk_world_bounds(ch, tw)
			engine.navmesh_notify_geometry_changed(wmin, wmax)
		}
		ch.dirty_physics = false
		return
	}

	pos := tw.position
	rot := engine.quat_to_native(tw.rotation)
	unit_scale := abs(tw.scale.x - 1.0) < 1e-3 && abs(tw.scale.y - 1.0) < 1e-3 && abs(tw.scale.z - 1.0) < 1e-3
	alloc := runtime.default_allocator()

	sid := sdf.SDF_INVALID_BODY
	ch.has_analytic_pose = false

	// Path 1 (Invisible Collision_Only / Trigger_Volume fast path):
	// Single uncarved additive Box or Cylinder brush -> exact analytic SDF primitive (zero hulls, zero voxels).
	if vol.volume_role != .Solid_Rendered && len(vol.chunks) == 1 && len(vol.brushes) == 1 && len(vol.runtime_hulls) == 0 && (.Has_Been_Sliced not_in vol.flags) {
		br := vol.brushes[0]
		if br.op == .Add && (br.primitive == .Box || br.primitive == .Cylinder) {
			abs_s := [3]f32{max(abs(tw.scale.x), f32(1e-3)), max(abs(tw.scale.y), f32(1e-3)), max(abs(tw.scale.z), f32(1e-3))}
			local_c := br.center * tw.scale
			body_pos := pos + linalg.quaternion128_mul_vector3(rot, local_c)
			yaw_q := linalg.quaternion_angle_axis(math.to_radians(br.yaw_deg), [3]f32{0, 1, 0})
			body_rot := linalg.normalize(rot * yaw_q)
			if br.primitive == .Box && (abs(br.yaw_deg) <= 1e-3 || abs(abs_s.x - abs_s.z) < 1e-2) {
				_csg_remove_sdf_body(&ch.static_body)
				he := [3]f32{
					max(abs(br.size.x) * 0.5 * abs_s.x, f32(0.01)),
					max(abs(br.size.y) * 0.5 * abs_s.y, f32(0.01)),
					max(abs(br.size.z) * 0.5 * abs_s.z, f32(0.01)),
				}
				sid = sdf.sdf_add_box(sw, body_pos, he, body_rot, .Static)
			} else if br.primitive == .Cylinder && abs(abs_s.x - abs_s.z) < 1e-2 && abs(abs(br.size.x) - abs(br.size.z)) < 1e-2 {
				_csg_remove_sdf_body(&ch.static_body)
				rad := max(abs(br.size.x) * 0.5 * abs_s.x, f32(0.01))
				hh := max(abs(br.size.y) * 0.5 * abs_s.y, f32(0.01))
				sid = sdf.sdf_add_cylinder(sw, body_pos, rad, hh, body_rot, .Static)
			}
			if sid != sdf.SDF_INVALID_BODY {
				ch.has_analytic_pose   = true
				ch.analytic_local_pos  = br.center
				ch.analytic_local_rot  = yaw_q
				ch.last_analytic_scale = tw.scale
			}
		}
	}

	// Path 2A: Live Sparse 64^3 `.fcsg` Voxel SDF chunk (Zero Rebuild! Bind CSG_Voxel_Grid64 directly to SDF_World)
	if sid == sdf.SDF_INVALID_BODY && vol.volume_role == .Solid_Rendered && ch.voxel_grid64 != nil && unit_scale {
		if physics3d.is_body_valid(ch.static_body) {
			old_sid := physics3d.body_id_to_sdf(ch.static_body)
			if sdf.sdf_body_is_valid(sw, old_sid) && sw.bodies[old_sid].shape.kind == .Voxel_Grid {
				b := &sw.bodies[old_sid]
				b.shape.voxel_grid64 = csg_voxel64_sdf_view(ch.voxel_grid64)
				span := ch.voxel_grid64.voxel_size * f32(sdf.SDF_VOXEL64_RES)
				b.shape.local_aabb_min = ch.voxel_grid64.origin
				b.shape.local_aabb_max = ch.voxel_grid64.origin + [3]f32{span, span, span}
				sdf.sdf_body_set_pose(sw, old_sid, pos, rot, false)
				sdf.sdf_update_body_world_aabb(b)
				sw._sap_dirty = true
				_csg_attach_deform_warps_to_sdf_body(vol, b, tw.scale, alloc)
				wmin, wmax := _chunk_world_bounds(ch, tw)
				engine.navmesh_notify_geometry_changed(wmin, wmax)
				ch.dirty_physics = false
				return
			}
		}
		_csg_remove_sdf_body(&ch.static_body)
		sid = sdf.sdf_add_voxel_grid64(sw, csg_voxel64_sdf_view(ch.voxel_grid64), pos, rot, .Static)
	}

	// Path 3: Pristine Convex Polyhedra (or scaled voxel/mesh hulls) -> Compound / Single SDF_Convex_Proxy
	if sid == sdf.SDF_INVALID_BODY {
		if ch.voxel_grid64 != nil && ch.voxel_grid64.has_cuts {
			_csg_ensure_chunk_coarse_hulls(ch, alloc)
		}
		_csg_remove_sdf_body(&ch.static_body)
		idq: quaternion128 = quaternion(x = f32(0), y = f32(0), z = f32(0), w = f32(1))
		subs := make([dynamic]sdf.SDF_Sub_Shape, 0, len(ch.destructible_hulls) + len(ch.indestructible_hulls), context.temp_allocator)
		for pass in 0 ..< 2 {
			slice_h := ch.destructible_hulls[:] if pass == 0 else ch.indestructible_hulls[:]
			for h in slice_h {
				cp := _csg_hull_to_sdf_proxy(h, tw.scale, nil, alloc)
				if cp != nil {
					sh := sdf.SDF_Shape{
						kind           = .CSG_Convex,
						convex         = cp,
						owns_convex    = true,
						local_aabb_min = cp.aabb_min,
						local_aabb_max = cp.aabb_max,
					}
					append(&subs, sdf.SDF_Sub_Shape{local_pos = {0, 0, 0}, local_rot = idq, density = 1.0, shape = sh})
				}
			}
		}
		if len(subs) == 1 {
			sid = sdf.sdf_add_convex_proxy(sw, subs[0].shape.convex, true, pos, rot, .Static)
		} else if len(subs) > 1 {
			sid = sdf.sdf_add_compound(sw, subs[:], pos, rot, .Static, 1.0, .Solid_World)
		} else if vol.volume_role == .Solid_Rendered && len(ch.verts) >= 3 && len(ch.indices) >= 3 {
			pts := make([][3]f32, len(ch.verts), context.temp_allocator)
			for v, i in ch.verts do pts[i] = v.position * tw.scale
			if bm := sdf.sdf_bake_mesh_brickmap(pts, ch.indices[:], 24, 3.0, false, alloc); bm != nil {
				sid = sdf.sdf_add_mesh_sdf(sw, bm, true, pos, rot, .Static)
			}
		}
	}

	if !sdf.sdf_body_is_valid(sw, sid) {
		ch.dirty_physics = false
		return
	}

	b := &sw.bodies[sid]
	b.owner = vol.owner
	_apply_csg_volume_collision_filter(vol, b, false)
	b.static_friction = 0.75
	b.dynamic_friction = 0.65
	b.restitution = 0.10
	_csg_attach_deform_warps_to_sdf_body(vol, b, tw.scale, alloc)
	ch.static_body = physics3d.body_id_from_sdf(sid)
	physics3d._state.body_owner[ch.static_body] = vol.owner

	wmin, wmax := _chunk_world_bounds(ch, tw)
	engine.navmesh_notify_geometry_changed(wmin, wmax)
	ch.dirty_physics = false
}

@(private = "package")
_faker_mesh_eligible :: #force_inline proc(vol: ^CSGVolume) -> bool {
	return vol != nil &&
	       (vol.kind == .Faker_Mesh) &&
	       !engine.asset_guid_is_empty(csg_faker_mesh_guid(vol))
}

@(private = "file")
_faker_mesh_local_aabb :: proc(
	bm:        ^sdf.SDF_Brickmap,
	offset:    [3]f32,
	scale:     [3]f32,
	rot_q:     quaternion128,
) -> (lmin, lmax: [3]f32) {
	if bm == nil do return offset - scale * 0.5, offset + scale * 0.5
	smin := bm.aabb_min * scale
	smax := bm.aabb_max * scale
	lmin = { 1e30,  1e30,  1e30}
	lmax = {-1e30, -1e30, -1e30}
	for cx in 0 ..< 2 {
		for cy in 0 ..< 2 {
			for cz in 0 ..< 2 {
				c := linalg.quaternion128_mul_vector3(rot_q, [3]f32{
					smin.x if cx == 0 else smax.x,
					smin.y if cy == 0 else smax.y,
					smin.z if cz == 0 else smax.z,
				}) + offset
				lmin = linalg.min(lmin, c)
				lmax = linalg.max(lmax, c)
			}
		}
	}
	return
}

@(private = "package")
_apply_faker_cut64_blast :: proc(
	vol:        ^CSGVolume,
	local_pos:  [3]f32,
	eff_radius: f32,
	seed:       u32,
	jaggedness: f32,
	scorch_col: [4]u8,
	blast_slot: u8,
	alloc:      runtime.Allocator,
) -> int {
	return _apply_faker_cut64_stamp(
		vol,
		.Sphere,
		local_pos,
		quaternion128(1),
		{eff_radius, eff_radius, eff_radius},
		128,
		seed,
		jaggedness,
		scorch_col,
		blast_slot,
		alloc,
	)
}

@(private = "package")
_apply_faker_cut64_stamp :: proc(
	vol:        ^CSGVolume,
	shape:      CSG_Stamp_Shape,
	local_pos:  [3]f32,
	local_rot:  quaternion128,
	half_size:  [3]f32,
	quality:    u8,
	seed:       u32,
	jaggedness: f32,
	scorch_col: [4]u8,
	blast_slot: u8,
	alloc:      runtime.Allocator,
) -> int {
	if vol == nil do return 0
	fk := csg_ensure_faker(vol)
	bm := csg_get_or_bake_faker_mesh_sdf(fk.mesh_guid, fk.mesh_local_id)
	scale := fk.mesh_scale
	if linalg.length2(scale) < 1e-4 do scale = {1, 1, 1}
	scale = {max(abs(scale.x), f32(1e-3)), max(abs(scale.y), f32(1e-3)), max(abs(scale.z), f32(1e-3))}

	rx := math.to_radians(fk.mesh_rot_deg.x)
	ry := math.to_radians(fk.mesh_rot_deg.y)
	rz := math.to_radians(fk.mesh_rot_deg.z)
	rot_q := linalg.normalize(linalg.quaternion_from_euler_angles_f32(ry, rx, rz, .YXZ))
	m_lo, m_hi := _faker_mesh_local_aabb(bm, fk.mesh_offset, scale, rot_q)

	bound_r := linalg.length(half_size)
	b_min := local_pos - [3]f32{bound_r, bound_r, bound_r}
	b_max := local_pos + [3]f32{bound_r, bound_r, bound_r}
	if !aabb_overlaps(m_lo, m_hi, b_min, b_max, 0.20) {
		return 0
	}

	if fk.cut_grid64 == nil {
		fk.cut_grid64 = csg_voxel64_init_for_faker_mesh(
			bm,
			fk.mesh_offset,
			scale,
			rot_q,
			m_lo,
			m_hi,
			alloc,
		)
	}
	if fk.cut_grid64 == nil do return 0

	dirty := csg_voxel64_carve_stamp(
		fk.cut_grid64,
		shape,
		local_pos,
		local_rot,
		half_size,
		quality,
		seed,
		jaggedness,
		scorch_col,
		blast_slot,
	)
	return max(dirty, 1 if fk.cut_grid64.has_cuts else 0)
}

// Classifies a world-scaled dynamic piece extent into Collider LOD tier:
//   0 = Standard dynamic piece
//   1 = Small dynamic piece (< 0.45m or thin slab) — still uses exact `CSG_Convex` collider
//   2 = Tiny cosmetic crumb (< 0.14m) on `LAYER_DEBRIS_COSMETIC` (eligible for minimal-embed ground-fuse)
csg_classify_lazy_collider_tier :: proc(ext: [3]f32) -> u8 {
	max_e := max(ext.x, max(ext.y, ext.z))
	min_e := min(ext.x, min(ext.y, ext.z))
	if max_e < 0.14 do return 2
	if max_e < 0.45 || (min_e < 0.06 && max_e < 0.75) do return 1
	return 0
}

// Retires a tiny settled crumb volume from dynamic physics simulation so it stays
// visually rendered at zero physics cost with negligible (<= 2mm) resting offset.
csg_fuse_debris_into_ground :: proc(vol: ^CSGVolume) -> bool {
	if vol == nil || (.Fused_Into_Ground in vol.runtime_flags) do return false
	_csg_remove_sdf_body(&vol.dynamic_body)
	_csg_remove_sdf_body(&vol.faker_static_body)
	for _, ch in vol.chunks {
		if ch != nil && physics3d.is_body_valid(ch.static_body) {
			_csg_remove_sdf_body(&ch.static_body)
		}
		if ch != nil do ch.dirty_physics = false
	}
	vol.flags -= {.Dynamic_Rigidbody}
	vol.runtime_flags += {.Fused_Into_Ground}
	vol.debris_settle_timer = 0
	if vol.owner != {} {
		tw := engine.transform_world(vol.owner)
		embed := f32(0.001)
		if vlo, vhi, vok := csg_volume_local_aabb(vol); vok {
			ext_y := (vhi.y - vlo.y) * abs(tw.scale.y)
			embed = clamp(ext_y * 0.03, f32(0.001), f32(0.002))
		}
		engine.transform_set_world_position(vol.owner, {tw.position.x, tw.position.y - embed, tw.position.z})
		vol.last_physics_pos = {tw.position.x, tw.position.y - embed, tw.position.z}
	}
	return true
}

@(private = "package")
_apply_csg_volume_collision_filter :: proc(vol: ^CSGVolume, b: ^sdf.SDF_Body, is_dynamic: bool) {
	if vol == nil || b == nil do return
	want_trigger := (vol.volume_role == .Trigger_Volume)
	ch: sdf.Collision_Channel
	blk: sdf.Collision_Mask
	msk: sdf.Collision_Mask
	if want_trigger {
		ch  = .Trigger_Sensor
		blk = sdf.CHANNEL_TRIGGER_SENSOR
		msk = sdf.Collision_Mask(u32(vol.collision_mask)) if vol.collision_mask != 0 else sdf.MASK_ALL
	} else if vol.blocks_channels == 0 && vol.collision_mask == 0 {
		if is_dynamic && vol.lazy_collider_tier == 2 {
			ch  = .Debris_Cosmetic
			blk = sdf.CHANNEL_DEBRIS_COSMETIC
			msk = sdf.CHANNEL_SOLID_WORLD | sdf.CHANNEL_DYNAMIC_BODY
		} else {
			ch  = .Dynamic_Body if is_dynamic else .Solid_World
			blk = sdf.CHANNEL_DYNAMIC_BODY if is_dynamic else sdf.CHANNEL_SOLID_WORLD
			msk = sdf.MASK_ALL
		}
	} else if is_dynamic && vol.collision_channel == .Solid_World && vol.blocks_channels == physics3d.CHANNEL_SOLID_WORLD {
		if vol.lazy_collider_tier == 2 {
			ch  = .Debris_Cosmetic
			blk = sdf.CHANNEL_DEBRIS_COSMETIC
			msk = sdf.CHANNEL_SOLID_WORLD | sdf.CHANNEL_DYNAMIC_BODY
		} else {
			ch  = .Dynamic_Body
			blk = sdf.CHANNEL_DYNAMIC_BODY
			msk = sdf.Collision_Mask(u32(vol.collision_mask))
		}
	} else {
		ch  = sdf.Collision_Channel(min(u8(vol.collision_channel), u8(physics3d.NUM_LAYERS - 1)))
		blk = sdf.Collision_Mask(u32(vol.blocks_channels))
		msk = sdf.Collision_Mask(u32(vol.collision_mask))
	}
	if b.channel != ch || b.blocks_channels != blk || b.collision_mask != msk || b.is_trigger != want_trigger {
		b.channel = ch
		b.blocks_channels = blk
		b.collision_mask = msk
		b.is_trigger = want_trigger
		if physics3d._state.world != nil {
			physics3d._state.world._sap_dirty = true
		}
	}
}

// Binds or updates a Static `.fmesh` entity's native `SDF_Faker_Mesh_Data` collider (`mesh_sdf - cut_grid64`).
// Dynamic `.fmesh` rigidbodies intentionally return `false` here so `_sync_volume_dynamic_body` builds
// tight shrink-wrapped `CSG_Convex` hull proxy colliders on the fast warm-started SIMD `SI` solver!
@(private = "package")
_sync_faker_mesh_physics_body :: proc(vol: ^CSGVolume, is_dynamic: bool) -> bool {
	if is_dynamic || !_faker_mesh_eligible(vol) do return false
	wlock := physics3d.physics_write_lock()
	defer physics3d.physics_write_unlock(wlock)
	sw := physics3d._state.world
	if !physics3d._state.world_ready || sw == nil do return false

	fk := csg_faker(vol)
	if fk == nil do return false
	bm := csg_get_or_bake_faker_mesh_sdf(fk.mesh_guid, fk.mesh_local_id)
	if bm == nil do return false

	tw := engine.transform_world(vol.owner)
	pos := tw.position
	rot := engine.quat_to_native(tw.rotation)
	fscale := fk.mesh_scale
	if linalg.length2(fscale) < 1e-4 do fscale = {1, 1, 1}
	raw_es := fscale * tw.scale
	eff_scale := [3]f32{
		raw_es.x >= 0 ? max(raw_es.x, f32(1e-3)) : min(raw_es.x, f32(-1e-3)),
		raw_es.y >= 0 ? max(raw_es.y, f32(1e-3)) : min(raw_es.y, f32(-1e-3)),
		raw_es.z >= 0 ? max(raw_es.z, f32(1e-3)) : min(raw_es.z, f32(-1e-3)),
	}
	eff_offset := fk.mesh_offset * tw.scale
	rx := math.to_radians(fk.mesh_rot_deg.x)
	ry := math.to_radians(fk.mesh_rot_deg.y)
	rz := math.to_radians(fk.mesh_rot_deg.z)
	mesh_rot := linalg.normalize(linalg.quaternion_from_euler_angles_f32(ry, rx, rz, .YXZ))
	cut_view64 := csg_voxel64_sdf_view(fk.cut_grid64) if fk.cut_grid64 != nil else sdf.SDF_Voxel_Grid64_View{}

	safe_vs := [3]f32{
		tw.scale.x >= 0 ? max(tw.scale.x, f32(1e-3)) : min(tw.scale.x, f32(-1e-3)),
		tw.scale.y >= 0 ? max(tw.scale.y, f32(1e-3)) : min(tw.scale.y, f32(-1e-3)),
		tw.scale.z >= 0 ? max(tw.scale.z, f32(1e-3)) : min(tw.scale.z, f32(-1e-3)),
	}
	scaled_planes := make([dynamic][4]f32, 0, len(fk.slice_planes), context.temp_allocator)
	if len(fk.slice_planes) > 0 {
		inv_sx := 1.0 / safe_vs.x
		inv_sy := 1.0 / safe_vs.y
		inv_sz := 1.0 / safe_vs.z
		for pl in fk.slice_planes {
			ns := [3]f32{pl.x * inv_sx, pl.y * inv_sy, pl.z * inv_sz}
			nlen := linalg.length(ns)
			if nlen > 1e-6 {
				append(&scaled_planes, [4]f32{ns.x / nlen, ns.y / nlen, ns.z / nlen, pl.w / nlen})
			}
		}
	}

	target_bid := &vol.dynamic_body if is_dynamic else &vol.faker_static_body
	if physics3d.is_body_valid(target_bid^) {
		old_sid := physics3d.body_id_to_sdf(target_bid^)
		if sdf.sdf_body_is_valid(sw, old_sid) && sw.bodies[old_sid].shape.kind == .Faker_Mesh {
			b := &sw.bodies[old_sid]
			fm := b.shape.faker_mesh
			planes_match := fm != nil && len(fm.cut_planes) == len(scaled_planes)
			if planes_match {
				for sp, pi in scaled_planes {
					fp := fm.cut_planes[pi]
					fp_w := fp.w + fp.x * fm.cut_offset.x + fp.y * fm.cut_offset.y + fp.z * fm.cut_offset.z
					if (fp.x * sp.x + fp.y * sp.y + fp.z * sp.z) < 0.9999 || abs(fp_w - sp.w) > 1e-4 {
						planes_match = false
						break
					}
				}
			}
			if fm != nil && fm.mesh_sdf == bm && planes_match &&
			   linalg.length2(fm.vol_scale - safe_vs) < 1e-6 &&
			   linalg.length2(fm.mesh_scale - eff_scale) < 1e-6 &&
			   linalg.length2((fm.mesh_offset + fm.cut_offset) - eff_offset) < 1e-6 {
				fm.mesh_rot = mesh_rot
				fm.mesh_inv_rot = conj(mesh_rot)
				fm.cut_grid64 = cut_view64
				_apply_csg_volume_collision_filter(vol, b, is_dynamic)
				sdf.sdf_body_set_pose(sw, old_sid, pos, rot, !is_dynamic)
				b.shape.local_aabb_min, b.shape.local_aabb_max = _faker_mesh_local_aabb(bm, eff_offset, eff_scale, mesh_rot)
				sdf.sdf_update_body_world_aabb(b)
				sw._sap_dirty = true
				_csg_attach_deform_warps_to_sdf_body(vol, b, tw.scale, runtime.default_allocator())
				if fk.cut_grid64 != nil && fk.cut_grid64.has_cuts {
					engine.navmesh_notify_geometry_changed(b.world_aabb_min, b.world_aabb_max)
				}
				fk.physics_guid = fk.mesh_guid
				return true
			}
		}
	}

	prev_lin_vel, prev_ang_vel: [3]f32
	had_vel := false
	if is_dynamic && physics3d.is_body_valid(vol.dynamic_body) {
		prev_lin_vel, prev_ang_vel, had_vel = sdf.sdf_body_get_velocity(sw, physics3d.body_id_to_sdf(vol.dynamic_body))
	} else if is_dynamic && (.Has_Pending_Vel in vol.runtime_flags) {
		prev_lin_vel = vol.pending_lin_vel
		prev_ang_vel = vol.pending_ang_vel
		had_vel = true
		vol.runtime_flags -= {.Has_Pending_Vel}
	}
	_csg_remove_sdf_body(target_bid)

	btype := sdf.SDF_Body_Type.Dynamic if is_dynamic else sdf.SDF_Body_Type.Static
	sid := sdf.sdf_add_faker_mesh(
		sw,
		bm,
		cut_view64,
		pos,
		rot,
		eff_offset,
		eff_scale,
		mesh_rot,
		btype,
		1.0,
		scaled_planes[:],
		safe_vs,
	)
	if !sdf.sdf_body_is_valid(sw, sid) do return false

	b := &sw.bodies[sid]
	b.owner = vol.owner
	if is_dynamic {
		b.restitution = 0.12
		b.linear_damping = 0.05
		b.angular_damping = 0.08
	} else {
		b.restitution = 0.10
	}
	_apply_csg_volume_collision_filter(vol, b, is_dynamic)
	b.static_friction = 0.75
	b.dynamic_friction = 0.65
	_csg_attach_deform_warps_to_sdf_body(vol, b, tw.scale, runtime.default_allocator())

	target_bid^ = physics3d.body_id_from_sdf(sid)
	physics3d._state.body_owner[target_bid^] = vol.owner
	fk.physics_guid = fk.mesh_guid
	if had_vel && is_dynamic {
		sdf.sdf_body_set_velocity(sw, sid, prev_lin_vel, prev_ang_vel)
	}
	engine.navmesh_notify_geometry_changed(b.world_aabb_min, b.world_aabb_max)
	return true
}

// Stack-allocated Jolt-style 6x6x6 Greedy Voxel Cube_Array + Lazy Sphere-Box builder (< 4 us, zero heap allocs).
// - Pieces < 0.16m -> 1 tight Lazy Sphere-Box (8 rounded corners enclose 100% of mesh, zero rolling capsules!)
// - Pieces >= 0.16m -> 1..8 greedy-merged boxes with minimum-dead-air agglomerative cap for 4-wide SIMD Cube_Array!
@(private = "file")
_build_greedy_cube_array_subs :: proc(
	pts_scaled: [][3]f32,
	subs:       ^[dynamic]sdf.SDF_Sub_Shape,
) -> (ok: bool, out_ext: [3]f32) {
	if len(pts_scaled) == 0 do return false, {}
	idq: quaternion128 = quaternion(x = f32(0), y = f32(0), z = f32(0), w = f32(1))

	bmin := pts_scaled[0]
	bmax := pts_scaled[0]
	mean := [3]f32{0, 0, 0}
	for p in pts_scaled {
		bmin = linalg.min(bmin, p)
		bmax = linalg.max(bmax, p)
		mean += p
	}
	mean /= f32(len(pts_scaled))
	ext := bmax - bmin
	out_ext = ext
	max_e := max(ext.x, max(ext.y, ext.z))

	if max_e < 0.14 || len(pts_scaled) <= 6 {
		he := [3]f32{max(ext.x * 0.5, f32(0.014)), max(ext.y * 0.5, f32(0.014)), max(ext.z * 0.5, f32(0.014))}
		sh := sdf.SDF_Shape{
			kind           = .Box,
			half_extents   = he,
			radius         = 0.0,
			local_aabb_min = -he,
			local_aabb_max = he,
		}
		append(subs, sdf.SDF_Sub_Shape{local_pos = (bmin + bmax) * 0.5, local_rot = idq, density = 1.0, shape = sh})
		return true, ext
	}

	G :: 6
	grid: [G][G]u8 // bit `x` of `grid[z][y]`
	safe_ext := [3]f32{max(ext.x, f32(0.024)), max(ext.y, f32(0.024)), max(ext.z, f32(0.024))}
	cell := safe_ext * (1.0 / f32(G))
	inv_c := [3]f32{1.0 / cell.x, 1.0 / cell.y, 1.0 / cell.z}

	for p in pts_scaled {
		rel := (p - bmin) * inv_c
		ix := clamp(int(rel.x), 0, G - 1)
		iy := clamp(int(rel.y), 0, G - 1)
		iz := clamp(int(rel.z), 0, G - 1)
		grid[iz][iy] |= (u8(1) << uint(ix))

		// Fill midpoint toward centroid so surface-sampled meshes don't leave hollow interiors
		mid := (p + mean) * 0.5
		mrel := (mid - bmin) * inv_c
		mx := clamp(int(mrel.x), 0, G - 1)
		my := clamp(int(mrel.y), 0, G - 1)
		mz := clamp(int(mrel.z), 0, G - 1)
		grid[mz][my] |= (u8(1) << uint(mx))
	}

	_Raw_Box :: struct {
		lo, hi: [3]f32,
	}
	raw_boxes: [64]_Raw_Box
	raw_n := 0

	for z in 0 ..< G {
		for y in 0 ..< G {
			for x in 0 ..< G {
				if (grid[z][y] & (u8(1) << uint(x))) == 0 do continue
				w := 1
				for x + w < G && (grid[z][y] & (u8(1) << uint(x + w))) != 0 {
					w += 1
				}
				row_mask := u8(((1 << uint(w)) - 1) << uint(x))
				h := 1
				for y + h < G && (grid[z][y + h] & row_mask) == row_mask {
					h += 1
				}
				d := 1
				expand_z: for z + d < G {
					for yy in y ..< y + h {
						if (grid[z + d][yy] & row_mask) != row_mask do break expand_z
					}
					d += 1
				}
				for zz in z ..< z + d {
					for yy in y ..< y + h {
						grid[zz][yy] &= ~row_mask
					}
				}
				lo := [3]f32{
					bmin.x if x == 0 else bmin.x + f32(x) * cell.x,
					bmin.y if y == 0 else bmin.y + f32(y) * cell.y,
					bmin.z if z == 0 else bmin.z + f32(z) * cell.z,
				}
				hi := [3]f32{
					bmax.x if (x + w == G && ext.x >= 0.024) else (bmin.x + f32(x + w) * cell.x),
					bmax.y if (y + h == G && ext.y >= 0.024) else (bmin.y + f32(y + h) * cell.y),
					bmax.z if (z + d == G && ext.z >= 0.024) else (bmin.z + f32(z + d) * cell.z),
				}
				if raw_n < len(raw_boxes) {
					raw_boxes[raw_n] = _Raw_Box{lo = lo, hi = linalg.max(hi, lo + [3]f32{0.016, 0.016, 0.016})}
					raw_n += 1
				}
			}
		}
	}

	if raw_n == 0 do return false, ext

	box_vol :: #force_inline proc(b: _Raw_Box) -> f32 {
		e := b.hi - b.lo
		return max(e.x, 1e-4) * max(e.y, 1e-4) * max(e.z, 1e-4)
	}

	// Minimum-dead-air agglomerative merge down to <= 8 boxes (fits into 2 x f32x4 SIMD Cube_Array!)
	for raw_n > sdf.SDF_CUBE_ARRAY_MAX {
		best_a, best_b := 0, 1
		best_cost := f32(1e30)
		for i in 0 ..< raw_n {
			vi := box_vol(raw_boxes[i])
			for j in i + 1 ..< raw_n {
				u := _Raw_Box{
					lo = linalg.min(raw_boxes[i].lo, raw_boxes[j].lo),
					hi = linalg.max(raw_boxes[i].hi, raw_boxes[j].hi),
				}
				dead_air := box_vol(u) - vi - box_vol(raw_boxes[j])
				if dead_air < best_cost {
					best_cost = dead_air
					best_a = i
					best_b = j
				}
			}
		}
		raw_boxes[best_a] = _Raw_Box{
			lo = linalg.min(raw_boxes[best_a].lo, raw_boxes[best_b].lo),
			hi = linalg.max(raw_boxes[best_a].hi, raw_boxes[best_b].hi),
		}
		raw_boxes[best_b] = raw_boxes[raw_n - 1]
		raw_n -= 1
	}

	for i in 0 ..< raw_n {
		rb := raw_boxes[i]
		he := [3]f32{
			max((rb.hi.x - rb.lo.x) * 0.5, f32(0.014)),
			max((rb.hi.y - rb.lo.y) * 0.5, f32(0.014)),
			max((rb.hi.z - rb.lo.z) * 0.5, f32(0.014)),
		}
		sh := sdf.SDF_Shape{
			kind           = .Box,
			half_extents   = he,
			radius         = 0.0,
			local_aabb_min = -he,
			local_aabb_max = he,
		}
		append(subs, sdf.SDF_Sub_Shape{local_pos = (rb.lo + rb.hi) * 0.5, local_rot = idq, density = 1.0, shape = sh})
	}
	return len(subs^) > 0, ext
}

// Builds tight Jolt-style SIMD `Cube_Array` (1..8 greedy voxel boxes) or 14-DOP proxies for a Dynamic / Sliced `.fmesh`!
@(private = "file")
_build_dynamic_faker_mesh_convex_subs :: proc(
	vol:   ^CSGVolume,
	scale: [3]f32,
	subs:  ^[dynamic]sdf.SDF_Sub_Shape,
	alloc: runtime.Allocator,
) -> bool {
	if !_faker_mesh_eligible(vol) do return false

	hulls := make([dynamic]CSG_Convex, 0, 16, context.temp_allocator)
	for _, ch in vol.chunks {
		if ch == nil do continue
		append(&hulls, ..ch.destructible_hulls[:])
		append(&hulls, ..ch.indestructible_hulls[:])
	}
	if len(hulls) == 0 && len(vol.runtime_hulls) > 0 {
		append(&hulls, ..vol.runtime_hulls[:])
	}
	if len(hulls) == 0 do return false

	fk := csg_faker(vol)
	if fk == nil do return false
	bm := csg_get_or_bake_faker_mesh_sdf(fk.mesh_guid, fk.mesh_local_id)
	fscale := fk.mesh_scale
	if linalg.length2(fscale) < 1e-4 do fscale = {1, 1, 1}
	fscale = {
		fscale.x >= 0 ? max(fscale.x, f32(1e-3)) : min(fscale.x, f32(-1e-3)),
		fscale.y >= 0 ? max(fscale.y, f32(1e-3)) : min(fscale.y, f32(-1e-3)),
		fscale.z >= 0 ? max(fscale.z, f32(1e-3)) : min(fscale.z, f32(-1e-3)),
	}
	eff_s := [3]f32{
		scale.x >= 0 ? max(scale.x, f32(1e-3)) : min(scale.x, f32(-1e-3)),
		scale.y >= 0 ? max(scale.y, f32(1e-3)) : min(scale.y, f32(-1e-3)),
		scale.z >= 0 ? max(scale.z, f32(1e-3)) : min(scale.z, f32(-1e-3)),
	}
	inv_s := [3]f32{1.0 / eff_s.x, 1.0 / eff_s.y, 1.0 / eff_s.z}

	rx := math.to_radians(fk.mesh_rot_deg.x)
	ry := math.to_radians(fk.mesh_rot_deg.y)
	rz := math.to_radians(fk.mesh_rot_deg.z)
	rot_q := linalg.normalize(linalg.quaternion_from_euler_angles_f32(ry, rx, rz, .YXZ))

	surv_local := make([dynamic][3]f32, 0, 512, context.temp_allocator)
	surv_scaled := make([dynamic][3]f32, 0, 512, context.temp_allocator)
	if bm != nil {
		g64 := fk.cut_grid64
		has_g64 := g64 != nil && g64.has_cuts
		add_bm_pts :: proc(
			pts: [][3]f32, step: int, rot_q: quaternion128, fscale, offset, eff_s: [3]f32,
			slice_planes: [][4]f32, g64: ^CSG_Voxel_Grid64, has_g64: bool,
			surv_local, surv_scaled: ^[dynamic][3]f32,
		) {
			for i := 0; i < len(pts); i += step {
				pt := pts[i]
				ploc := linalg.quaternion128_mul_vector3(rot_q, pt * fscale) + offset
				clipped := false
				for sp in slice_planes {
					if sp.x * ploc.x + sp.y * ploc.y + sp.z * ploc.z - sp.w > 2e-3 {
						clipped = true
						break
					}
				}
				if clipped do continue
				if has_g64 {
					if sd_c, is_c := csg_voxel64_sample_cut_sdf_trilinear(g64, ploc); is_c && sd_c > 0.0 {
						continue
					}
				}
				append(surv_local, ploc)
				append(surv_scaled, ploc * eff_s)
			}
		}
		// Exact Sutherland-Hodgman polygon clipping across 100% of `bm.surface_tris` when sliced:
		// captures EVERY surviving visual vertex AND multi-plane cut-cap intersection (`P1 ∩ P2 ∩ Tri`)
		// millimeter-for-millimeter identical to the rendered clipped visual mesh!
		if len(fk.slice_planes) > 0 && len(bm.surface_tris) > 0 && len(bm.surface_verts) > 0 {
			poly_a: [32][3]f32
			poly_b: [32][3]f32
			for tr in bm.surface_tris {
				if int(tr[0]) >= len(bm.surface_verts) || int(tr[1]) >= len(bm.surface_verts) || int(tr[2]) >= len(bm.surface_verts) do continue
				poly_a[0] = linalg.quaternion128_mul_vector3(rot_q, bm.surface_verts[tr[0]] * fscale) + fk.mesh_offset
				poly_a[1] = linalg.quaternion128_mul_vector3(rot_q, bm.surface_verts[tr[1]] * fscale) + fk.mesh_offset
				poly_a[2] = linalg.quaternion128_mul_vector3(rot_q, bm.surface_verts[tr[2]] * fscale) + fk.mesh_offset
				cnt := 3
				for sp in fk.slice_planes {
					if cnt == 0 do break
					out_c := 0
					for k in 0 ..< cnt {
						pa := poly_a[k]
						pb := poly_a[(k + 1) % cnt]
						da := sp.x * pa.x + sp.y * pa.y + sp.z * pa.z - sp.w
						db := sp.x * pb.x + sp.y * pb.y + sp.z * pb.z - sp.w
						in_a := da <= 1e-4
						in_b := db <= 1e-4
						if in_a {
							if out_c < len(poly_b) {
								poly_b[out_c] = pa
								out_c += 1
							}
							if !in_b {
								denom := da - db
								if abs(denom) > 1e-7 && out_c < len(poly_b) {
									t := clamp(da / denom, f32(0.0), f32(1.0))
									poly_b[out_c] = pa + (pb - pa) * t
									out_c += 1
								}
							}
						} else if in_b {
							denom := da - db
							if abs(denom) > 1e-7 && out_c < len(poly_b) {
								t := clamp(da / denom, f32(0.0), f32(1.0))
								poly_b[out_c] = pa + (pb - pa) * t
								out_c += 1
							}
						}
					}
					for k in 0 ..< out_c do poly_a[k] = poly_b[k]
					cnt = out_c
				}
				for k in 0 ..< cnt {
					pc := poly_a[k]
					if has_g64 {
						if sd_c, is_c := csg_voxel64_sample_cut_sdf_trilinear(g64, pc); is_c && sd_c > 0.0 {
							continue
						}
					}
					append(&surv_local, pc)
					append(&surv_scaled, pc * eff_s)
				}
			}
		} else if len(bm.surface_verts) > 0 {
			add_bm_pts(bm.surface_verts[:], 1, rot_q, fscale, fk.mesh_offset, eff_s, fk.slice_planes[:], g64, has_g64, &surv_local, &surv_scaled)
		} else if len(bm.surface_samples) > 0 {
			add_bm_pts(bm.surface_samples[:], 1, rot_q, fscale, fk.mesh_offset, eff_s, fk.slice_planes[:], g64, has_g64, &surv_local, &surv_scaled)
		} else if len(bm.brick_pts) > 0 {
			add_bm_pts(bm.brick_pts[:], 1, rot_q, fscale, fk.mesh_offset, eff_s, fk.slice_planes[:], g64, has_g64, &surv_local, &surv_scaled)
		}
	}

	// 0. Strict mathematical primitive auto-upgrade ONLY for genuine exact analytical shapes
	//    (norm_rms <= 0.012 AND worst-case surface deviation <= 2.5% of radius), evaluated over
	//    BOTH vertices AND triangle centroids! (Without triangle centroids, all 8 corners of a cube
	//    lie on a sphere of radius sqrt(3)/2 and would falsely collapse every box into a Sphere!)
	is_uncut := len(fk.slice_planes) == 0 && (fk.cut_grid64 == nil || !fk.cut_grid64.has_cuts)
	if is_uncut && len(surv_local) >= 8 {
		fit_cloud := make([dynamic][3]f32, 0, len(surv_local) + 256, context.temp_allocator)
		append(&fit_cloud, ..surv_local[:])
		if bm != nil && len(bm.surface_tris) > 0 && len(bm.surface_verts) > 0 {
			t_step := max(len(bm.surface_tris) / 256, 1)
			for ti := 0; ti < len(bm.surface_tris); ti += t_step {
				tr := bm.surface_tris[ti]
				if int(tr[0]) >= len(bm.surface_verts) || int(tr[1]) >= len(bm.surface_verts) || int(tr[2]) >= len(bm.surface_verts) do continue
				c_m := (bm.surface_verts[tr[0]] + bm.surface_verts[tr[1]] + bm.surface_verts[tr[2]]) * (1.0 / 3.0)
				c_l := linalg.quaternion128_mul_vector3(rot_q, c_m * fscale) + fk.mesh_offset
				append(&fit_cloud, c_l)
			}
		}
		if fit_pr, nrms, fit_ok := csg_fit_analytic_primitive(fit_cloud[:], -1, 0.0); fit_ok && nrms <= 0.012 {
			if csg_analytic_prim_max_norm_err(fit_pr, fit_cloud[:]) <= 0.025 {
				append(subs, csg_analytic_prim_to_sdf_sub(fit_pr, eff_s))
				return true
			}
		}
	}

	// Only use SIMD `Cube_Array` for actual concave blasted craters (`fk.cut_grid64`).
	// Sliced pieces ALWAYS proceed to crisp flat-resting `CSG_Convex` (26-DOP + exact cut planes)!
	use_cube_array := fk.cut_grid64 != nil && fk.cut_grid64.has_cuts
	if use_cube_array && len(surv_scaled) > 0 {
		if ca_ok, _ := _build_greedy_cube_array_subs(surv_scaled[:], subs); ca_ok {
			return true
		}
	}

	make_dop26_proxy :: proc(
		pts_local:    [][3]f32,
		base_h:       CSG_Convex,
		eff_s, inv_s: [3]f32,
		slice_planes: [][4]f32,
		alloc:        runtime.Allocator,
	) -> ^sdf.SDF_Convex_Proxy {
		if len(pts_local) == 0 {
			return nil
		}
		if len(pts_local) < 4 {
			return _csg_hull_to_sdf_proxy(base_h, eff_s, nil, alloc)
		}
		planes := make([dynamic][4]f32, 0, len(base_h.planes) + len(slice_planes) + 26, context.temp_allocator)
		add_scaled_plane :: proc(out: ^[dynamic][4]f32, n: [3]f32, d: f32, inv_s: [3]f32, pts_local: [][3]f32, eff_s: [3]f32) {
			ns := n * inv_s
			nl := linalg.length(ns)
			if nl < 1e-6 do return
			un := ns / nl
			ud := d / nl
			// Guarantee every surviving visual vertex stays strictly inside `dot(un, v*eff_s) <= ud`
			// so sliced pieces never clip visually into the floor by float/margin mismatch!
			max_pt := f32(-1e30)
			for pl in pts_local {
				ps := pl * eff_s
				pr := un.x * ps.x + un.y * ps.y + un.z * ps.z
				if pr > max_pt do max_pt = pr
			}
			if max_pt > ud {
				ud = max_pt + 0.001
			}
			for &ep in out^ {
				if ep.x * un.x + ep.y * un.y + ep.z * un.z > 0.995 {
					if ud < ep.w {
						max_ep := f32(-1e30)
						for pl in pts_local {
							ps := pl * eff_s
							pr := ep.x * ps.x + ep.y * ps.y + ep.z * ps.z
							if pr > max_ep do max_ep = pr
						}
						ep.w = max(ud, max_ep + 0.001)
					}
					return
				}
			}
			append(out, [4]f32{un.x, un.y, un.z, ud})
		}
		for hp in base_h.planes {
			add_scaled_plane(&planes, hp.normal, hp.dist, inv_s, pts_local, eff_s)
		}
		for sp in slice_planes {
			add_scaled_plane(&planes, {sp.x, sp.y, sp.z}, sp.w, inv_s, pts_local, eff_s)
		}

		// Crisp staged 26-DOP shrink-wrap (6 cardinal + 12 edge + 8 corner normals):
		// Only adds or tightens a DOP plane when the current `base_h + slice_planes` convex hull
		// isn't closed yet OR the plane genuinely trims real empty overhang (`>= shave_min`).
		// This keeps curved/octagonal/octant `.fmesh` proxies tightly shrink-wrapped while
		// preserving 100% crisp flat-sided faces on boxes, slabs, and multi-sliced wedges
		// instead of shaving 1-3mm corner bevels that create 19-plane rocking pebbles!
		dop_all     := CSG_DOP26_DIRS
		dop_primary := dop_all[0:6]
		dop_edges   := dop_all[6:18]
		dop_corners := dop_all[18:26]

		p_min := pts_local[0] * eff_s
		p_max := p_min
		for pl in pts_local[1:] {
			ps := pl * eff_s
			p_min = linalg.min(p_min, ps)
			p_max = linalg.max(p_max, ps)
		}
		p_rad_lim := max(linalg.length(p_max - p_min) * 4.0, f32(20.0))

		cur_cp := sdf.sdf_convex_proxy_from_planes(planes[:], context.temp_allocator) if len(planes) >= 4 else nil
		has_hull := cur_cp != nil && len(cur_cp.verts) >= 4 && cur_cp.bound_radius < p_rad_lim

		apply_dop_stage :: proc(
			planes:     ^[dynamic][4]f32,
			cur_cp:     ^^sdf.SDF_Convex_Proxy,
			has_hull:   ^bool,
			p_rad_lim:  f32,
			dirs:       [][3]f32,
			is_primary: bool,
			shave_min:  f32,
			pts_local:  [][3]f32,
			eff_s:      [3]f32,
		) {
			changed := false
			for d in dirs {
				max_p := f32(-1e30)
				min_p := f32( 1e30)
				for pl in pts_local {
					ps := pl * eff_s
					pr := d.x * ps.x + d.y * ps.y + d.z * ps.z
					if pr > max_p do max_p = pr
					if pr < min_p do min_p = pr
				}
				if !is_primary && (max_p - min_p) < 0.035 {
					continue
				}
				pad := is_primary ? max(f32(0.002), (0.014 - (max_p - min_p)) * 0.5) : f32(0.002)
				wd := max_p + pad

				if has_hull^ {
					cur_max := f32(-1e30)
					for cv in cur_cp^.verts {
						pr := d.x * cv.x + d.y * cv.y + d.z * cv.z
						if pr > cur_max do cur_max = pr
					}
					if cur_max - wd < shave_min {
						continue
					}
				}

				merged := false
				for &ep in planes^ {
					if ep.x * d.x + ep.y * d.y + ep.z * d.z > 0.990 {
						if wd < ep.w {
							max_ep := f32(-1e30)
							for pl in pts_local {
								ps := pl * eff_s
								pr := ep.x * ps.x + ep.y * ps.y + ep.z * ps.z
								if pr > max_ep do max_ep = pr
							}
							new_w := max(wd, max_ep + 0.001)
							if new_w < ep.w - 1e-4 {
								ep.w = new_w
								changed = true
							}
						}
						merged = true
						break
					}
				}
				if !merged {
					append(planes, [4]f32{d.x, d.y, d.z, wd})
					changed = true
				}
			}
			if changed && len(planes^) >= 4 {
				next_cp := sdf.sdf_convex_proxy_from_planes(planes[:], context.temp_allocator)
				if next_cp != nil && len(next_cp.verts) >= 4 && next_cp.bound_radius < p_rad_lim {
					cur_cp^ = next_cp
					has_hull^ = true
				}
			}
		}

		apply_dop_stage(&planes, &cur_cp, &has_hull, p_rad_lim, dop_primary[:], true,  0.012, pts_local, eff_s)
		apply_dop_stage(&planes, &cur_cp, &has_hull, p_rad_lim, dop_edges[:],   false, 0.015, pts_local, eff_s)
		apply_dop_stage(&planes, &cur_cp, &has_hull, p_rad_lim, dop_corners[:], false, 0.015, pts_local, eff_s)

		if cp := sdf.sdf_convex_proxy_from_planes(planes[:], alloc); cp != nil {
			return cp
		}
		return _csg_hull_to_sdf_proxy(base_h, eff_s, nil, alloc)
	}

	idq: quaternion128 = quaternion(x = f32(0), y = f32(0), z = f32(0), w = f32(1))

	// Hybrid Primitives + CSG SDF path for sliced `.fmesh` with surviving untouched analytical primitives:
	// keeps O(1) primitives on high-density/curved uncut regions and emits an exact sliced `CSG_Convex` for the cut zone!
	if len(vol.analytic_prims) > 0 && len(fk.slice_planes) > 0 {
		inv_rot_q := conj(rot_q)
		inv_fscale := [3]f32{1.0 / fscale.x, 1.0 / fscale.y, 1.0 / fscale.z}
		for pr in vol.analytic_prims {
			sub := csg_analytic_prim_to_sdf_sub(pr, eff_s * fscale)
			sub.local_pos = linalg.quaternion128_mul_vector3(rot_q, pr.local_pos * fscale) * eff_s + fk.mesh_offset * eff_s
			sub.local_rot = linalg.normalize(rot_q * sub.local_rot)
			append(subs, sub)
		}
		cut_pts := make([dynamic][3]f32, 0, len(surv_local), context.temp_allocator)
		for p in surv_local {
			near_cut := false
			for sp in fk.slice_planes {
				if abs(sp.x*p.x + sp.y*p.y + sp.z*p.z - sp.w) <= 0.04 {
					near_cut = true
					break
				}
			}
			if !near_cut {
				p_mesh := linalg.quaternion128_mul_vector3(inv_rot_q, p - fk.mesh_offset) * inv_fscale
				if csg_point_inside_analytic_prims(vol.analytic_prims[:], p_mesh, 0.008) {
					continue
				}
			}
			append(&cut_pts, p)
		}
		if len(cut_pts) >= 4 {
			if cp := make_dop26_proxy(cut_pts[:], hulls[0], eff_s, inv_s, fk.slice_planes[:], alloc); cp != nil {
				append(subs, sdf.SDF_Sub_Shape{
					local_pos = {0, 0, 0},
					local_rot = idq,
					density   = 1.0,
					shape     = sdf.SDF_Shape{
						kind           = .CSG_Convex,
						convex         = cp,
						owns_convex    = true,
						local_aabb_min = cp.aabb_min,
						local_aabb_max = cp.aabb_max,
					},
				})
			}
		}
		if len(subs^) > 0 do return true
	}

	// Concave / L-shaped `.fmesh` (both unsliced & sliced) auto-compound (2..6 octant 14-DOP convex proxies):
	if len(hulls) == 1 && len(surv_local) >= 24 && bm != nil && bm.volume > 1e-5 {
		pmin := surv_local[0]
		pmax := surv_local[0]
		for p in surv_local[1:] {
			pmin = linalg.min(pmin, p)
			pmax = linalg.max(pmax, p)
		}
		ext := pmax - pmin
		aabb_vol := max(ext.x, 1e-3) * max(ext.y, 1e-3) * max(ext.z, 1e-3)
		solid_vol := bm.volume * fscale.x * fscale.y * fscale.z
		if aabb_vol > solid_vol * 2.6 {
			mid := (pmin + pmax) * 0.5
			oct_pts: [8][dynamic][3]f32
			for oi in 0 ..< 8 {
				oct_pts[oi] = make([dynamic][3]f32, 0, 32, context.temp_allocator)
			}
			for p in surv_local {
				oi := (1 if p.x >= mid.x else 0) | (2 if p.y >= mid.y else 0) | (4 if p.z >= mid.z else 0)
				append(&oct_pts[oi], p)
			}
			// Merge tiny octants (< 5 pts) into nearest populated octant
			for oi in 0 ..< 8 {
				if len(oct_pts[oi]) > 0 && len(oct_pts[oi]) < 5 {
					best_j := -1
					best_cnt := 0
					for oj in 0 ..< 8 {
						if oj != oi && len(oct_pts[oj]) >= 5 && len(oct_pts[oj]) > best_cnt {
							best_cnt = len(oct_pts[oj])
							best_j = oj
						}
					}
					if best_j >= 0 {
						append(&oct_pts[best_j], ..oct_pts[oi][:])
						clear(&oct_pts[oi])
					}
				}
			}
			pop_cnt := 0
			for oi in 0 ..< 8 {
				if len(oct_pts[oi]) >= 4 do pop_cnt += 1
			}
			if pop_cnt >= 2 && pop_cnt <= 8 {
				for oi in 0 ..< 8 {
					if len(oct_pts[oi]) < 4 do continue
					if cp := make_dop26_proxy(oct_pts[oi][:], hulls[0], eff_s, inv_s, fk.slice_planes[:], alloc); cp != nil {
						append(subs, sdf.SDF_Sub_Shape{
							local_pos = {0, 0, 0},
							local_rot = idq,
							density   = 1.0,
							shape     = sdf.SDF_Shape{
								kind           = .CSG_Convex,
								convex         = cp,
								owns_convex    = true,
								local_aabb_min = cp.aabb_min,
								local_aabb_max = cp.aabb_max,
							},
						})
						if len(subs^) >= 8 do break
					}
				}
				if len(subs^) > 0 do return true
			}
		}
	}

	// Standard compact OR katana-sliced `.fmesh`: 1 tight shrink-wrapped 26-DOP + exact cut-plane convex proxy per CSG hull!
	in_pts := make([dynamic][3]f32, 0, len(surv_local), context.temp_allocator)
	for h in hulls {
		clear(&in_pts)
		if len(hulls) == 1 && len(surv_local) > 0 {
			// Single-hull `.fmesh`: include 100% of exact clipped visual vertices without dropping any corner!
			append(&in_pts, ..surv_local[:])
		} else {
			for p in surv_local {
				if !aabb_overlaps(p, p, h.aabb_min, h.aabb_max, 0.015) do continue
				inside := true
				for hp in h.planes {
					if linalg.dot(hp.normal, p) - hp.dist > 0.015 {
						inside = false
						break
					}
				}
				if inside do append(&in_pts, p)
			}
		}
		if len(surv_local) > 0 && len(in_pts) == 0 do continue
		pts_for_proxy := in_pts[:] if bm != nil else nil
		if bm == nil {
			if cp := _csg_hull_to_sdf_proxy(h, eff_s, nil, alloc); cp != nil {
				append(subs, sdf.SDF_Sub_Shape{
					local_pos = {0, 0, 0},
					local_rot = idq,
					density   = 1.0,
					shape     = sdf.SDF_Shape{
						kind           = .CSG_Convex,
						convex         = cp,
						owns_convex    = true,
						local_aabb_min = cp.aabb_min,
						local_aabb_max = cp.aabb_max,
					},
				})
			}
			continue
		}
		if cp := make_dop26_proxy(pts_for_proxy, h, eff_s, inv_s, fk.slice_planes[:], alloc); cp != nil {
			append(subs, sdf.SDF_Sub_Shape{
				local_pos = {0, 0, 0},
				local_rot = idq,
				density   = 1.0,
				shape     = sdf.SDF_Shape{
					kind           = .CSG_Convex,
					convex         = cp,
					owns_convex    = true,
					local_aabb_min = cp.aabb_min,
					local_aabb_max = cp.aabb_max,
				},
			})
			if len(subs^) >= 16 do break
		}
	}
	return len(subs^) > 0
}

// Synchronizes the entire `CSGVolume` as a single Dynamic SDF Rigidbody when `vol.is_dynamic_rigidbody == true`.
@(private = "package")
_sync_volume_dynamic_body :: proc(vol: ^CSGVolume, force_rebuild_shape := false) {
	wlock := physics3d.physics_write_lock()
	defer physics3d.physics_write_unlock(wlock)
	sw := physics3d._state.world
	if !physics3d._state.world_ready || sw == nil do return
	tw := engine.transform_world(vol.owner)

	any_chunk_dirty := false
	for _, ch in vol.chunks {
		if ch.dirty_physics do any_chunk_dirty = true
		if physics3d.is_body_valid(ch.static_body) {
			_csg_remove_sdf_body(&ch.static_body)
		}
		ch.dirty_physics = false
	}
	if physics3d.is_body_valid(vol.faker_static_body) {
		_csg_remove_sdf_body(&vol.faker_static_body)
		any_chunk_dirty = true
	}

	if (.Fused_Into_Ground in vol.runtime_flags) {
		_csg_remove_sdf_body(&vol.dynamic_body)
		return
	}
	if (.Faker_Hold_Physics in vol.runtime_flags) do return
	if !force_rebuild_shape && !any_chunk_dirty && physics3d.is_body_valid(vol.dynamic_body) {
		return
	}

	if _sync_analytic_prims_physics_body(vol, true) {
		return
	}
	if _sync_faker_mesh_physics_body(vol, true) {
		return
	}

	alloc := runtime.default_allocator()
	idq: quaternion128 = quaternion(x = f32(0), y = f32(0), z = f32(0), w = f32(1))
	subs := make([dynamic]sdf.SDF_Sub_Shape, 0, 16, context.temp_allocator)
	has_non_bend_deform := _csg_has_non_bend_deform_stamps(vol)
	has_bend_deform     := _csg_has_bend_deform_stamps(vol)

	// 1. Dynamic / Sliced `.fmesh` ALWAYS builds from actual inner `.fmesh` surviving geometry first
	//    (never hijacked by outer CSG envelope AABB!).
	tier := u8(0)
	is_fm := !has_bend_deform && !has_non_bend_deform && _build_dynamic_faker_mesh_convex_subs(vol, tw.scale, &subs, alloc)
	if is_fm && len(subs) > 0 {
		smin := [3]f32{ 1e30,  1e30,  1e30}
		smax := [3]f32{-1e30, -1e30, -1e30}
		for &sub in subs {
			smin = linalg.min(smin, sub.local_pos + sub.shape.local_aabb_min)
			smax = linalg.max(smax, sub.local_pos + sub.shape.local_aabb_max)
		}
		tier = csg_classify_lazy_collider_tier(smax - smin)
	}

	// 2. Plain CSG (including sliced pieces & small tier-1/2 pieces): ALWAYS preserve exact `CSG_Convex` hulls!
	//    When sliced with surviving untouched `analytic_prims`, emit a Hybrid Primitives + `CSG_Convex` compound.
	if !is_fm && !has_bend_deform && !has_non_bend_deform {
		if vlo, vhi, vok := csg_volume_local_aabb(vol); vok {
			abs_sc := [3]f32{abs(tw.scale.x), abs(tw.scale.y), abs(tw.scale.z)}
			ext := (vhi - vlo) * abs_sc
			tier = csg_classify_lazy_collider_tier(ext)
		}
	}
	vol.lazy_collider_tier = tier

	if !is_fm && !has_bend_deform && !has_non_bend_deform && (.Has_Been_Sliced in vol.flags) && len(vol.analytic_prims) > 0 {
		for pr in vol.analytic_prims {
			append(&subs, csg_analytic_prim_to_sdf_sub(pr, tw.scale))
		}
		h_verts := make([dynamic][3]f32, 0, 24, context.temp_allocator)
		outer_hybrid: for _, ch in vol.chunks {
			if ch == nil do continue
			for pass in 0 ..< 2 {
				slice_h := ch.destructible_hulls[:] if pass == 0 else ch.indestructible_hulls[:]
				for h in slice_h {
					clear(&h_verts)
					convex_extract_vertices(h, &h_verts)
					all_covered := len(h_verts) > 0
					for v in h_verts {
						if !csg_point_inside_analytic_prims(vol.analytic_prims[:], v, 0.01) {
							all_covered = false
							break
						}
					}
					if all_covered do continue
					cp := _csg_hull_to_sdf_proxy(h, tw.scale, nil, alloc)
					if cp != nil {
						sh := sdf.SDF_Shape{
							kind           = .CSG_Convex,
							convex         = cp,
							owns_convex    = true,
							local_aabb_min = cp.aabb_min,
							local_aabb_max = cp.aabb_max,
						}
						append(&subs, sdf.SDF_Sub_Shape{local_pos = {0, 0, 0}, local_rot = idq, density = 1.0, shape = sh})
						if len(subs) >= 32 do break outer_hybrid
					}
				}
			}
		}
	}

	if len(subs) == 0 {
		outer_chunks: for _, ch in vol.chunks {
		if ch == nil do continue
		is_vox_chunk := ((ch.voxel_grid64 != nil && ch.voxel_grid64.has_cuts) && !has_non_bend_deform)
		if ch.voxel_grid64 != nil && ch.voxel_grid64.has_cuts {
			_csg_ensure_chunk_coarse_hulls(ch, alloc)
		}
		for pass in 0 ..< 2 {
			slice_h := ch.destructible_hulls[:] if pass == 0 else ch.indestructible_hulls[:]
			step := max(len(slice_h) / 24, 1) if (is_vox_chunk && pass == 0 && len(slice_h) > 24) else 1
			for hi := 0; hi < len(slice_h); hi += step {
				h := slice_h[hi]
				if is_vox_chunk && pass == 0 && len(h.planes) == 6 {
					half_ext := (h.aabb_max - h.aabb_min) * 0.5 * tw.scale
					if half_ext.x >= 0.015 && half_ext.y >= 0.015 && half_ext.z >= 0.015 {
						center_p := (h.aabb_min + h.aabb_max) * 0.5 * tw.scale
						sh := sdf.SDF_Shape{kind = .Box, half_extents = half_ext, local_aabb_min = -half_ext, local_aabb_max = half_ext}
						append(&subs, sdf.SDF_Sub_Shape{local_pos = center_p, local_rot = idq, density = 1.0, shape = sh})
						if len(subs) >= 32 do break outer_chunks
						continue
					}
				}
				cp := _csg_hull_to_sdf_proxy(h, tw.scale, nil, alloc)
				if cp != nil {
					sh := sdf.SDF_Shape{
						kind           = .CSG_Convex,
						convex         = cp,
						owns_convex    = true,
						local_aabb_min = cp.aabb_min,
						local_aabb_max = cp.aabb_max,
					}
					append(&subs, sdf.SDF_Sub_Shape{local_pos = {0, 0, 0}, local_rot = idq, density = 1.0, shape = sh})
					if len(subs) >= 32 do break outer_chunks
				}
			}
		}
		}
	}

	// Degenerate sliver fallback only: flat crisp OBB Box (`radius = 0.0`, never rounded rolling mini-ball!)
	if len(subs) == 0 && !is_fm {
		if vlo, vhi, vok := csg_volume_local_aabb(vol); vok {
			abs_sc := [3]f32{abs(tw.scale.x), abs(tw.scale.y), abs(tw.scale.z)}
			ext := (vhi - vlo) * abs_sc
			center_p := (vlo + vhi) * 0.5 * tw.scale
			half_ext := [3]f32{max(ext.x * 0.5, f32(0.014)), max(ext.y * 0.5, f32(0.014)), max(ext.z * 0.5, f32(0.014))}
			sh := sdf.SDF_Shape{kind = .Box, half_extents = half_ext, radius = 0.0, local_aabb_min = -half_ext, local_aabb_max = half_ext}
			append(&subs, sdf.SDF_Sub_Shape{local_pos = center_p, local_rot = idq, density = 1.0, shape = sh})
		}
	}

	if len(subs) == 0 {
		_csg_remove_sdf_body(&vol.dynamic_body)
		return
	}

	prev_lin_vel, prev_ang_vel: [3]f32
	had_vel := false
	if physics3d.is_body_valid(vol.dynamic_body) {
		prev_lin_vel, prev_ang_vel, had_vel = sdf.sdf_body_get_velocity(sw, physics3d.body_id_to_sdf(vol.dynamic_body))
		_csg_remove_sdf_body(&vol.dynamic_body)
	} else if (.Has_Pending_Vel in vol.runtime_flags) {
		prev_lin_vel = vol.pending_lin_vel
		prev_ang_vel = vol.pending_ang_vel
		had_vel = true
		vol.runtime_flags -= {.Has_Pending_Vel}
	}

	pos := tw.position
	rot := engine.quat_to_native(tw.rotation)
	sid := sdf.SDF_INVALID_BODY
	if len(subs) == 1 && linalg.length2(subs[0].local_pos) < 1e-6 &&
	   (subs[0].shape.kind == .Box || subs[0].shape.kind == .Sphere || subs[0].shape.kind == .Capsule || subs[0].shape.kind == .Cylinder ||
	    subs[0].shape.kind == .CSG_Convex) {
		s0 := subs[0].shape
		id_local_rot := abs(subs[0].local_rot.w) > 0.99999
		#partial switch s0.kind {
		case .Box:
			if id_local_rot {
				sid = sdf.sdf_add_box(sw, pos, s0.half_extents, rot, .Dynamic, 1.0)
				if s0.radius > 0.0 && sdf.sdf_body_is_valid(sw, sid) {
					sw.bodies[sid].shape.radius = s0.radius
				}
			}
		case .Sphere:
			sid = sdf.sdf_add_sphere(sw, pos, s0.radius, .Dynamic, 1.0)
			if sdf.sdf_body_is_valid(sw, sid) {
				sw.bodies[sid].rot = rot
			}
		case .Capsule:
			if id_local_rot {
				sid = sdf.sdf_add_capsule(sw, pos, s0.radius, s0.half_height, rot, .Dynamic, 1.0)
			}
		case .Cylinder:
			if id_local_rot {
				sid = sdf.sdf_add_cylinder(sw, pos, s0.radius, s0.half_height, rot, .Dynamic, 1.0)
			}
		case .CSG_Convex:
			if id_local_rot && s0.convex != nil {
				sid = sdf.sdf_add_convex_proxy(sw, s0.convex, true, pos, rot, .Dynamic, 1.0)
			}
		}
	}
	if !sdf.sdf_body_is_valid(sw, sid) {
		sid = sdf.sdf_add_compound(sw, subs[:], pos, rot, .Dynamic, 1.0, .Dynamic_Body)
	}

	if !sdf.sdf_body_is_valid(sw, sid) {
		for &sub in subs do sdf.sdf_shape_destroy(&sub.shape, alloc)
		return
	}

	b := &sw.bodies[sid]
	b.owner = vol.owner
	_apply_csg_volume_collision_filter(vol, b, true)
	b.static_friction = 0.75
	b.dynamic_friction = 0.65
	b.restitution = 0.10
	lin_damp: f32 = 0.08
	ang_damp: f32 = 0.18
	if vlo, vhi, vok := csg_volume_local_aabb(vol); vok {
		ext := (vhi - vlo) * [3]f32{abs(tw.scale.x), abs(tw.scale.y), abs(tw.scale.z)}
		mass_est := b.inv_mass > 0.0 ? (1.0 / b.inv_mass) : f32(1.0)
		if max(ext.x, max(ext.y, ext.z)) < 0.65 || mass_est < 0.35 {
			lin_damp = max(lin_damp, 0.18)
			ang_damp = max(ang_damp, 0.35)
		}
	}
	b.linear_damping = lin_damp
	b.angular_damping = ang_damp
	_csg_attach_deform_warps_to_sdf_body(vol, b, tw.scale, alloc)
	vol.dynamic_body = physics3d.body_id_from_sdf(sid)
	physics3d._state.body_owner[vol.dynamic_body] = vol.owner
	if had_vel {
		sdf.sdf_body_set_velocity(sw, sid, prev_lin_vel, prev_ang_vel)
	}
}
