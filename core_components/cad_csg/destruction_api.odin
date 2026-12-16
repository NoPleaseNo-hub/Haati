package cad_csg

// ============================================================================
// UNIFIED DESTRUCTION PROCEDURE LIBRARY (`destruct_*`)
// ============================================================================
// Single shared runtime API backed by the CSG / `.fmesh` / SDF physics core,
// invoked uniformly from Odin gameplay scripts, `.bodin` hot-reload scripts
// (`Engine_Hot_API` / `hot.*`), Visual Graph nodes, and Code Studio.

import "base:runtime"
import "core:math"
import "core:math/linalg"
import engine "haati:engine"
import core "haati:engine/core"
import gfx "haati:engine/gfx"
import physics3d "haati:packages/physics3d"

// ============================================================================
// TYPED DESTRUCTION EVENT BUS (`core.Event_Bus(CSG_Destruction_Event)`)
// ============================================================================
// Zero-allocation double-buffered event bus emitted whenever CSG / `.fmesh`
// geometry is blasted, sliced, bent, or dented. Gameplay scripts, audio, VFX,
// and quest logic iterate `csg_destruction_events_read()` without coupling
// `cad_csg` to gameplay systems.

CSG_Destruction_Kind :: enum u8 {
	Blast_Crater  = 0,
	Plane_Slice   = 1,
	Beam_Bend     = 2,
	Soft_Dent     = 3,
}

CSG_Destruction_Event :: struct {
	entity:         engine.Transform_Handle,
	kind:           CSG_Destruction_Kind,
	world_pos:      [3]f32,
	world_normal:   [3]f32,
	radius:         f32,
	impulse:        f32,
	fractured:      bool,
	spawned_pieces: i32,
}

@(private = "package") _csg_destruct_bus: core.Event_Bus(CSG_Destruction_Event)
@(private = "package") _csg_destruct_bus_init: bool

@(private = "package") _csg_physics_synced_world_id: u64
@(private = "package") _csg_physics_synced_world_gen: u64
@(private = "package") _csg_has_unsynced_volumes: bool = true

@(private = "package")
_csg_emit_destruction_event :: proc(ev: CSG_Destruction_Event) {
	if !_csg_destruct_bus_init {
		core.event_bus_init(&_csg_destruct_bus, 32, runtime.default_allocator())
		_csg_destruct_bus_init = true
	}
	core.event_bus_push(&_csg_destruct_bus, ev)

	// Bridge every CSG destruction event onto the unified tag-routed `Hot_Gameplay_Event` bus
	// so any gameplay script / Blueprint can subscribe via `hot.bind_on_event(self, "CSG", ...)`.
	tag_name: string
	switch ev.kind {
	case .Blast_Crater:  tag_name = "CSG.Crater"
	case .Plane_Slice:   tag_name = "CSG.Slice"
	case .Beam_Bend:     tag_name = "CSG.Bend"
	case .Soft_Dent:     tag_name = "CSG.Dent"
	}
	flags := u32(1 if ev.fractured else 0) | (u32(clamp(ev.spawned_pieces, 0, 255)) << 8)
	_ = engine.gameplay_event_emit(
		tag_name,
		{},
		ev.entity,
		{ev.world_pos.x, ev.world_pos.y, ev.world_pos.z, ev.impulse},
		flags,
	)
}

csg_destruction_events_read :: proc() -> []CSG_Destruction_Event {
	if !_csg_destruct_bus_init do return nil
	return core.event_bus_read(&_csg_destruct_bus)
}

csg_destruction_events_pending :: proc() -> []CSG_Destruction_Event {
	if !_csg_destruct_bus_init do return nil
	return core.event_bus_pending(&_csg_destruct_bus)
}

csg_destruction_events_swap :: proc() {
	if !_csg_destruct_bus_init do return
	core.event_bus_swap(&_csg_destruct_bus)
}

csg_destruction_events_clear :: proc() {
	if !_csg_destruct_bus_init do return
	core.event_bus_clear(&_csg_destruct_bus)
}

csg_destruction_events_shutdown :: proc() {
	if !_csg_destruct_bus_init do return
	core.event_bus_destroy(&_csg_destruct_bus)
	_csg_destruct_bus_init = false
}

// Gathers candidate `CSGVolume` owners for a world-space sphere query.
// - O(1) when `target_owner != {}` (targeted `OnHit` / raycast destruction).
// - Uses `physics3d.physics_overlap_sphere_all(..., include_triggers = false)` broadphase
//   when all CSGVolumes in `w` are physics-synced (O(k) in live Play mode!).
// - Falls back to filtered pool scan only when running headless/Editor with unsynced volumes.
@(private = "package")
_csg_gather_sphere_candidates :: proc(
	w:            ^engine.World,
	world_pos:    [3]f32,
	radius:       f32,
	target_owner: engine.Transform_Handle = {},
	allocator     := context.temp_allocator,
) -> [dynamic]engine.Transform_Handle {
	owners := make([dynamic]engine.Transform_Handle, 0, 8, allocator)
	if w == nil do return owners

	if target_owner != {} {
		_, vol := engine.transform_get_comp(target_owner, CSGVolume)
		if vol != nil && vol.enabled && vol.volume_role == .Solid_Rendered && engine.transform_active_in_hierarchy(target_owner) {
			append(&owners, target_owner)
		}
		return owners
	}

	if physics3d._state.world_ready &&
	   _csg_physics_synced_world_id == w.id &&
	   _csg_physics_synced_world_gen == physics3d._state.world_generation &&
	   !_csg_has_unsynced_volumes &&
	   radius > 0.0 {
		hit_buf: [256]engine.Transform_Handle
		n := physics3d.physics_overlap_sphere_all(
			world_pos,
			radius + 0.5,
			physics3d.MASK_ALL,
			{},
			hit_buf[:],
			include_triggers = false,
		)
		if n < len(hit_buf) {
			for i in 0 ..< n {
				h := hit_buf[i]
				if h == {} do continue
				_, vol := engine.transform_get_comp(h, CSGVolume)
				if vol == nil || !vol.enabled || vol.volume_role != .Solid_Rendered do continue
				if !engine.transform_active_in_hierarchy(h) do continue
				dup := false
				for ex in owners {
					if ex == h { dup = true; break }
				}
				if !dup do append(&owners, h)
			}
			return owners
		}
	}

	it := engine.pool_iterator(csg_volumes(w))
	for vol, _ in engine.pool_next(&it) {
		if !vol.enabled || vol.volume_role != .Solid_Rendered || vol.owner == {} do continue
		if !engine.transform_active_in_hierarchy(vol.owner) do continue
		append(&owners, engine.Transform_Handle(vol.owner))
	}
	return owners
}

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

	if target_vol != nil && target_vol.owner == {} do return 0, false
	target_h := target_vol != nil ? engine.Transform_Handle(target_vol.owner) : engine.Transform_Handle{}
	owners := _csg_gather_sphere_candidates(w, world_pos, rad + 0.35, target_h, context.temp_allocator)

	w_beam := linalg.normalize0(beam_axis)
	if linalg.length2(w_beam) < 0.25 do w_beam = {0, 1, 0}
	w_hit := linalg.normalize0(hit_dir)
	if linalg.length2(w_hit) < 0.25 do w_hit = {0, 0, 1}

	for oh in owners {
		_, vol := engine.transform_get_comp(oh, CSGVolume)
		if vol == nil || !vol.enabled || vol.volume_role != .Solid_Rendered do continue
		if target_vol != nil && vol != target_vol do continue

		tw := engine.transform_world(oh)
		model := engine.trs_matrix(tw.position, tw.rotation, tw.scale)
		det := linalg.determinant(model)
		if math.is_nan(det) || math.is_inf(det, 0) || abs(det) < 1e-15 do continue
		inv_m := linalg.inverse(model)
		local_p := (inv_m * [4]f32{world_pos.x, world_pos.y, world_pos.z, 1.0}).xyz
		beam_unnorm := (inv_m * [4]f32{w_beam.x, w_beam.y, w_beam.z, 0.0}).xyz
		beam_inv_s := linalg.length(beam_unnorm)
		if beam_inv_s < 1e-4 do beam_inv_s = 1.0
		local_rad := max(rad * beam_inv_s, f32(0.05))

		if target_vol == nil {
			if vlo, vhi, vok := csg_volume_local_aabb(vol); vok {
				if !aabb_overlaps(vlo, vhi, local_p - [3]f32{local_rad, local_rad, local_rad}, local_p + [3]f32{local_rad, local_rad, local_rad}, 0.35 * beam_inv_s) {
					continue
				}
			}
		}

		local_beam := linalg.normalize0(beam_unnorm)
		if linalg.length2(local_beam) < 0.25 do local_beam = {0, 1, 0}
		local_hit := linalg.normalize0((inv_m * [4]f32{w_hit.x, w_hit.y, w_hit.z, 0.0}).xyz)
		if linalg.length2(local_hit) < 0.25 do local_hit = {0, 0, 1}
		// `csg_deform_stamp_to_bend_warp` bends along `-local_normal`, so negate `local_hit`.
		local_n := -local_hit

		vol.flags += {.Soft_Deform}
		row := csg_get_material_row(vol.material_preset)
		add_depth := ang * local_rad
		max_depth := f32(2.60) * local_rad

		prev_alloc := context.allocator
		context.allocator = runtime.default_allocator()
		if vol.soft_deform_stamps == nil {
			vol.soft_deform_stamps = make([dynamic]CSG_Soft_Deform_Stamp, 0, 16)
		}

		merged_total_angle: f32 = ang
		merged := false
		merge_r2 := (0.35 * beam_inv_s) * (0.35 * beam_inv_s)
		for &st in vol.soft_deform_stamps {
			if st.mode == .Bend_Beam && linalg.length2(st.local_pos - local_p) <= merge_r2 {
				st.plastic_depth = clamp(st.plastic_depth + add_depth, -max_depth, max_depth)
				st.elastic_depth = 0.0
				st.radius        = max(st.radius, local_rad)
				st.bend_axis     = local_beam
				st.local_normal  = local_n
				st.age           = 0.0
				merged_total_angle = (st.plastic_depth + st.elastic_depth) / max(st.radius, f32(0.05))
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
				radius        = local_rad,
				plastic_depth = add_depth,
				elastic_depth = 0.0,
				elastic_vel   = 0.0,
				stiffness     = max(row.deform_stiffness, 4.0),
				damping       = max(row.elastic_recovery_rate, 0.8),
				mode          = .Bend_Beam,
				age           = 0.0,
			})
			merged_total_angle = add_depth / local_rad
		}
		context.allocator = prev_alloc

		if auto_fracture_rad > 0.0 && abs(merged_total_angle) >= auto_fracture_rad {
			slice_d := linalg.dot(local_beam, local_p)
			spawned_h := make([dynamic]engine.Transform_Handle, 0, 2, context.temp_allocator)
			if pieces := csg_volume_clip_by_plane(vol, local_beam, slice_d, .Split_Both, out_spawned = &spawned_h); pieces > 0 {
				fractured = true
				affected += 1
				_csg_emit_destruction_event(CSG_Destruction_Event{
					entity         = oh,
					kind           = .Beam_Bend,
					world_pos      = world_pos,
					world_normal   = w_hit,
					radius         = rad,
					impulse        = abs(ang),
					fractured      = true,
					spawned_pieces = i32(len(spawned_h)),
				})
				continue
			}
		}

		if merged && gfx.device() != nil && _csg_gpu_deform_has_volume(vol.owner) {
			vol.runtime_flags += {.Deform_GPU_Dirty}
			csg_volume_update_deform_colliders_fast(vol)
			affected += 1
			_csg_emit_destruction_event(CSG_Destruction_Event{
				entity       = oh,
				kind         = .Beam_Bend,
				world_pos    = world_pos,
				world_normal = w_hit,
				radius       = rad,
				impulse      = abs(ang),
			})
			continue
		}

		vol.runtime_flags += {.GPU_Dirty}
		for _, ch in vol.chunks {
			if ch != nil {
				ch.dirty_gpu = true
				ch.dirty_physics = true
			}
		}
		csg_volume_repack_gpu_mesh(vol)
		csg_volume_update_deform_colliders_fast(vol)
		affected += 1
		_csg_emit_destruction_event(CSG_Destruction_Event{
			entity       = oh,
			kind         = .Beam_Bend,
			world_pos    = world_pos,
			world_normal = w_hit,
			radius       = rad,
			impulse      = abs(ang),
		})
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

// O(1) targeted crater/blast on a single `target` entity (ideal for physics `OnHit` / raycast callbacks).
destruct_stamp_entity :: proc(
	target:       engine.Transform_Handle,
	world_pos:    [3]f32,
	radius:       f32 = 1.2,
	impulse:      f32 = 12.0,
	cut_mat_guid: engine.Asset_GUID = {},
) -> i32 {
	if target == {} do return 0
	return i32(csg_trigger_blast(world_pos, max(radius, f32(0.05)), impulse, cut_mat_guid, target_owner = target))
}

@(private = "file")
_destruct_slice_one :: proc(
	oh:           engine.Transform_Handle,
	world_pos:    [3]f32,
	wn:           [3]f32,
	split_gap:    f32,
	cut_mat_guid: engine.Asset_GUID,
	enforce_dist: bool,
) -> bool {
	_, vol := engine.transform_get_comp(oh, CSGVolume)
	if vol == nil || !vol.enabled || vol.volume_role != .Solid_Rendered || !engine.transform_active_in_hierarchy(oh) do return false

	tw := engine.transform_world(oh)
	model := engine.trs_matrix(tw.position, tw.rotation, tw.scale)
	det := linalg.determinant(model)
	if math.is_nan(det) || math.is_inf(det, 0) || abs(det) < 1e-15 do return false
	inv_m := linalg.inverse(model)
	lp := (inv_m * [4]f32{world_pos.x, world_pos.y, world_pos.z, 1.0}).xyz

	m3 := matrix[3, 3]f32{
		model[0, 0], model[0, 1], model[0, 2],
		model[1, 0], model[1, 1], model[1, 2],
		model[2, 0], model[2, 1], model[2, 2],
	}
	ln := linalg.normalize0(linalg.transpose(m3) * wn)
	if linalg.length2(ln) < 0.25 do return false
	ld := linalg.dot(ln, lp)

	if vlo, vhi, vok := csg_volume_local_aabb(vol); vok {
		if enforce_dist {
			clamped_l := linalg.clamp(lp, vlo, vhi)
			clamped_w := (model * [4]f32{clamped_l.x, clamped_l.y, clamped_l.z, 1.0}).xyz
			if linalg.length(world_pos - clamped_w) > 16.0 do return false
		}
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
		if min_s >= -1e-3 || max_s <= 1e-3 do return false
	}

	spawned_h := make([dynamic]engine.Transform_Handle, 0, 2, context.temp_allocator)
	if pieces := csg_volume_clip_by_plane(vol, ln, ld, .Split_Both, split_gap, cut_mat_guid, out_spawned = &spawned_h); pieces > 0 {
		_csg_emit_destruction_event(CSG_Destruction_Event{
			entity         = oh,
			kind           = .Plane_Slice,
			world_pos      = world_pos,
			world_normal   = wn,
			fractured      = true,
			spawned_pieces = i32(len(spawned_h)),
		})
		return true
	}
	return false
}

// O(1) targeted plane slice on a single `target` entity (for sword slash / laser `OnHit` callbacks).
destruct_slice_entity :: proc(
	target:       engine.Transform_Handle,
	world_pos:    [3]f32,
	plane_normal: [3]f32,
	split_gap:    f32 = 0.0,
	cut_mat_guid: engine.Asset_GUID = {},
) -> i32 {
	if target == {} do return 0
	wn := linalg.normalize0(plane_normal)
	if linalg.length2(wn) < 0.25 do return 0
	return _destruct_slice_one(target, world_pos, wn, split_gap, cut_mat_guid, false) ? 1 : 0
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

	owners := _csg_gather_sphere_candidates(w, world_pos, 16.0, {}, context.temp_allocator)
	sliced_total: i32 = 0
	for oh in owners {
		if _destruct_slice_one(oh, world_pos, wn, split_gap, cut_mat_guid, true) {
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
	if vol == nil || !vol.enabled || vol.volume_role != .Solid_Rendered do return false
	vol.damage_material_guid = mat_guid
	vol.damage_strain_threshold = clamp(strain_threshold if strain_threshold > 1e-4 else f32(0.35), f32(0.05), f32(0.99))
	vol.runtime_flags += {.GPU_Dirty}
	for _, ch in vol.chunks {
		if ch != nil do ch.dirty_gpu = true
	}
	csg_volume_repack_gpu_mesh(vol)
	return true
}

// Pure gameplay geometric carve/slice stamp on CSG or `.fmesh` volumes:
//   - Ignores material yield force and emits ZERO explosion FX / debris / rope cuts.
//   - `target == {}` queries broadphase around `world_pos`; non-empty `target` hits that entity in O(1).
//   - `quality: u8` (`1..255`, `0` -> `128`): continuous detail from blocky (`1..63`) to smooth (`64..191`) to razor-crisp (`192..255`).
//   - For `.Plane_Slice`: `world_rot` rotates `+Y` into the slice plane normal and `size.x` sets `split_gap`.
destruct_mesh_stamp :: proc(
	target:              engine.Transform_Handle,
	shape:               CSG_Stamp_Shape = .Sphere,
	world_pos:           [3]f32 = {},
	world_rot:           [4]f32 = {0, 0, 0, 1},
	size:                [3]f32 = {1, 1, 1},
	quality:             u8 = 128,
	cut_mat_guid:        engine.Asset_GUID = {},
	cut_albedo_override: [4]u8 = {},
) -> i32 {
	q_rot := engine.quat_to_native(world_rot)
	if linalg.length2(q_rot) < 1e-4 {
		q_rot = quaternion128(1)
	} else {
		q_rot = linalg.normalize(q_rot)
	}
	if shape == .Plane_Slice {
		plane_n := linalg.normalize0(linalg.quaternion128_mul_vector3(q_rot, [3]f32{0, 1, 0}))
		if linalg.length2(plane_n) < 0.25 do plane_n = {0, 1, 0}
		gap := max(size.x, f32(0.0))
		if target != {} {
			return destruct_slice_entity(target, world_pos, plane_n, gap, cut_mat_guid)
		}
		return destruct_slice(world_pos, plane_n, gap, cut_mat_guid)
	}
	return i32(csg_apply_stamp_core(
		shape                 = shape,
		world_pos             = world_pos,
		world_rot             = q_rot,
		world_size            = size,
		quality               = quality if quality > 0 else u8(128),
		impulse               = 0.0,
		emit_fx               = false,
		ignore_yield          = true,
		jaggedness_override   = 0.0,
		cut_material_override = cut_mat_guid,
		cut_albedo_override   = cut_albedo_override,
		target_owner          = target,
	))
}

// Physics-aware collision/impact response on CSG or `.fmesh` volumes:
//   - Evaluates the target's `CSG_Material_Preset` DataTable (`yield_blast_force`, `soft_dent_depth`, `fracture_pattern`):
//       * Ductile/Metallic surfaces (or `force_bend == true` / sub-yield deformable impacts) -> automatically routes to `destruct_bend`
//         on elongated beams/columns (aspect >= 2.2, transverse hit) or `destruct_dent` on plates/panels!
//       * Brittle impacts above yield -> carves a material-scaled impact stamp (`shape`, `world_rot`, `size`) at continuous `quality: u8` (`1..255`).
destruct_mesh_stamp_impact :: proc(
	target:              engine.Transform_Handle,
	hit_pos:             [3]f32,
	hit_normal:          [3]f32,
	impulse:             f32 = 12.0,
	radius:              f32 = 0.85,
	quality:             u8 = 128,
	cut_mat_guid:        engine.Asset_GUID = {},
	shape:               CSG_Stamp_Shape = .Sphere,
	world_rot:           [4]f32 = {0, 0, 0, 1},
	size:                [3]f32 = {},
	force_bend:          bool = false,
	cut_albedo_override: [4]u8 = {},
) -> i32 {
	w := engine.ctx_world()
	if w == nil do return 0

	q_rot := engine.quat_to_native(world_rot)
	if linalg.length2(q_rot) < 1e-4 {
		q_rot = quaternion128(1)
	} else {
		q_rot = linalg.normalize(q_rot)
	}
	has_custom_size := size.x > 1e-4 || size.y > 1e-4 || size.z > 1e-4
	rad := max(max(size.x, max(size.y, size.z)) * 0.5, f32(0.08)) if has_custom_size else max(radius, f32(0.08))
	wn := linalg.normalize0(hit_normal)
	if linalg.length2(wn) < 0.25 do wn = {0, 1, 0}
	stamp_q := quality if quality > 0 else u8(128)

	broadphase_r := max(rad * 3.0, rad + 1.0)
	candidates := _csg_gather_sphere_candidates(w, hit_pos, broadphase_r, target, context.temp_allocator)
	if len(candidates) == 0 do return 0

	total_affected: i32 = 0
	for oh in candidates {
		_, vol := engine.transform_get_comp(oh, CSGVolume)
		if vol == nil || !vol.enabled || vol.volume_role != .Solid_Rendered || !engine.transform_active_in_hierarchy(oh) do continue
		if (.Compiled not_in vol.runtime_flags) || len(vol.brush_aabbs) != len(vol.brushes) {
			csg_volume_rebuild(vol)
		}

		res_mult := vol.blast_resistance if vol.blast_resistance > 0.05 else 1.0
		adj_impulse := impulse / res_mult
		adj_radius  := rad / math.sqrt(res_mult)
		row := csg_get_material_row(vol.material_preset)
		should_fracture, eff_radius, jaggedness, _, soft_dent_depth := csg_eval_blast_against_material(vol.material_preset, adj_radius, adj_impulse)
		if force_bend {
			should_fracture = false
			soft_dent_depth = max(soft_dent_depth, clamp(impulse * 0.015, f32(0.08), f32(0.65)))
		}

		// Ductile / metallic / sub-yield deformable response -> auto-route to `destruct_bend` (beams) or `destruct_dent` (panels)
		if !should_fracture {
			if soft_dent_depth > 0.005 || row.fracture_pattern == .Plastic_Dent_Only {
				dent_depth := max(soft_dent_depth, f32(0.04))
				routed_bend := false
				if vlo, vhi, vok := csg_volume_local_aabb(vol); vok {
					tw := engine.transform_world(oh)
					ext := (vhi - vlo) * [3]f32{abs(tw.scale.x), abs(tw.scale.y), abs(tw.scale.z)}
					// Identify longest & second-longest local axes to detect elongated structural beams/columns
					axis_idx := 0
					a_max, a_mid := ext.x, max(ext.y, ext.z)
					if ext.y > a_max {
						a_max = ext.y
						axis_idx = 1
						a_mid = max(ext.x, ext.z)
					}
					if ext.z > a_max {
						a_max = ext.z
						axis_idx = 2
						a_mid = max(ext.x, ext.y)
					}
					if a_mid > 0.02 && (a_max / a_mid) >= (1.35 if force_bend else 2.2) {
						local_axis := [3]f32{1, 0, 0} if axis_idx == 0 else ([3]f32{0, 1, 0} if axis_idx == 1 else [3]f32{0, 0, 1})
						w_beam := linalg.normalize0(linalg.quaternion128_mul_vector3(engine.quat_to_native(tw.rotation), local_axis))
						if abs(linalg.dot(wn, w_beam)) < 0.75 {
							q_scale := 0.75 + 0.50 * (f32(stamp_q) / 255.0)
							ang := clamp((dent_depth / max(rad, f32(0.25))) * 0.90 * q_scale, f32(0.08), f32(1.15))
							aff_b, _ := destruct_bend(hit_pos, -wn, w_beam, max(rad * 1.25, f32(0.35)), ang, 1.05, vol)
							// `destruct_bend` may auto-fracture and spawn a new CSGVolume, reallocating the pool!
							_, vol = engine.transform_get_comp(oh, CSGVolume)
							if vol == nil do continue
							if aff_b > 0 {
								total_affected += aff_b
								routed_bend = true
							}
						}
					}
				}
				if !routed_bend {
					aff_d := destruct_dent(hit_pos, wn, max(rad, f32(0.25)), dent_depth, vol)
					total_affected += aff_d
				}
			}
			continue
		}

		// Brittle impact above yield -> carve stamp shape at continuous `quality` (and shatter attached glass panes)
		eff_size: [3]f32
		if has_custom_size {
			scale_r := max(eff_radius / max(rad, f32(0.05)), f32(0.25))
			eff_size = {max(size.x * scale_r, f32(0.12)), max(size.y * scale_r, f32(0.12)), max(size.z * scale_r, f32(0.12))}
		} else {
			diam := max(eff_radius, f32(0.06)) * 2.0
			eff_size = {diam, diam, diam}
		}
		carved := csg_apply_stamp_core(
			shape                 = shape if shape != .Plane_Slice else .Sphere,
			world_pos             = hit_pos,
			world_rot             = q_rot,
			world_size            = eff_size,
			quality               = stamp_q,
			impulse               = impulse,
			emit_fx               = true,
			ignore_yield          = true,
			jaggedness_override   = jaggedness,
			cut_material_override = cut_mat_guid,
			cut_albedo_override   = cut_albedo_override,
			target_owner          = oh,
		)
		total_affected += i32(carved)
	}
	return total_affected
}
