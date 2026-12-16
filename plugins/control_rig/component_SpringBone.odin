package control_rig

// SpringBone: High-Stability Second-Order Particle-Tip Spring Dynamics.
// Designed for soft & secondary bone animation (breasts, hair, ponytails, skirts, capes, ears, tails, accessories).
//
// Key Features:
// 1. Particle-Tip Simulation: Avoids Euler gimbal lock and trigonometric flipping.
// 2. Hard Bone Length Invariant: Tip distance strictly preserved (no rubber-banding).
// 3. Hard Safety Cone Constraint: Restricts deflection to max_angle_deg, preventing internal body penetration.
// 4. Roll-Preserving Delta Math: Maintains authentic joint bind orientation and roll angles.

import "core:math"
import "core:math/linalg"
import "core:slice"
import engine "haati:engine"
import motion "haati:packages/motion"

@(component={menu="Physics/SpringBone"})
@(typ_guid={guid = "7c3b9e14-2a5d-4f81-9b0e-6c8d1f2a3e54"})
SpringBone :: struct {
	using base:       engine.CompData,

	// Physical simulation parameters
	stiffness:        f32,        // Restoring spring tension force (default 45.0, range 1.0 - 200.0)
	damping:          f32,        // Velocity dissipation coefficient (default 0.70, range 0.05 - 1.0)
	gravity:          [3]f32,     // Directional gravity pull in world space (default {0, -1.0, 0})
	drag:             f32,        // Aerodynamic drag / air resistance (default 0.05, range 0.0 - 0.5)
	max_angle_deg:    f32,        // Hard safety deflection limit cone in degrees (default 35.0, range 5.0 - 85.0)
	bone_length:      f32,        // Virtual tip length along local forward axis (default 0.10, range 0.01 - 0.50)
	forward_axis:     [3]f32,     // Local direction vector from base joint to tip (default {0, 0, 1})

	// Runtime simulation state (not serialized)
	current_tip_pos:  [3]f32      `json:"-" inspect:"-"`,
	prev_tip_pos:     [3]f32      `json:"-" inspect:"-"`,
	velocity:         [3]f32      `json:"-" inspect:"-"`,
	rest_local_rot:   [4]f32      `json:"-" inspect:"-"`,
	initialized:      bool        `json:"-" inspect:"-"`,
}

reset_SpringBone :: proc(sb: ^SpringBone) {
	sb.stiffness       = 45.0
	sb.damping         = 0.70
	sb.gravity         = {0, -1.0, 0}
	sb.drag            = 0.05
	sb.max_angle_deg   = 35.0
	sb.bone_length     = 0.10
	sb.forward_axis    = {0, 0, 1}
	sb.current_tip_pos = {}
	sb.prev_tip_pos    = {}
	sb.velocity        = {}
	sb.rest_local_rot  = {0, 0, 0, 1}
	sb.initialized     = false
}

cleanup_SpringBone :: proc(sb: ^SpringBone) {
	engine.comp_zero(sb)
}

on_destroy_SpringBone :: proc(sb: ^SpringBone) {
	cleanup_SpringBone(sb)
}

// Resets runtime state so the spring re-anchors to the current transform rest pose
spring_bone_reset_simulation :: proc(sb: ^SpringBone) {
	sb.initialized = false
}

@(private = "file")
_Spring_Bone_Order :: struct {
	sb:    ^SpringBone,
	depth: int,
}

@(private = "file")
_transform_depth :: proc(w: ^engine.World, h: engine.Transform_Handle) -> int {
	depth := 0
	curr := engine.Handle(h)
	for depth < 128 {
		t := engine.pool_get(&w.transforms, curr)
		if t == nil || t.parent.handle == {} do break
		curr = t.parent.handle
		depth += 1
	}
	return depth
}

@(update={order=4})
spring_bone_tick :: proc(dt: f32) {
	if math.is_nan(dt) || math.is_inf(dt, 0) do return
	w := engine.ctx_world()
	if w == nil do return
	if dt <= 0.0001 && engine.unscaled_dt() <= 0.0001 do return

	ordered := make([dynamic]_Spring_Bone_Order, 0, 16, context.temp_allocator)
	it := engine.pool_iterator(spring_bones(w))
	for sb, _ in engine.pool_next(&it) {
		if !sb.enabled do continue
		bone_h := engine.Transform_Handle(sb.owner)
		if bone_h == {} || !engine.pool_valid(&w.transforms, engine.Handle(bone_h)) do continue
		if !engine.transform_active_in_hierarchy(bone_h) do continue
		append(&ordered, _Spring_Bone_Order{sb = sb, depth = _transform_depth(w, bone_h)})
	}
	if len(ordered) == 0 do return
	// Step parent spring bones strictly before child spring bones in chains.
	slice.sort_by(ordered[:], proc(a, b: _Spring_Bone_Order) -> bool {
		return a.depth < b.depth
	})

	for entry in ordered {
		sb := entry.sb
		bone_h := engine.Transform_Handle(sb.owner)
		raw_dt := engine.transform_dt(bone_h, dt)
		if math.is_nan(raw_dt) || math.is_inf(raw_dt, 0) || raw_dt <= 0.0001 do continue
		clamped_dt := min(raw_dt, 0.0333)

		_ensure_character_motion_bone_sync(w, bone_h)
		bt := engine.pool_get(&w.transforms, engine.Handle(bone_h))
		if bt == nil do continue

		// Base joint world position
		base_pos := engine.transform_world_position(bone_h)

		// Parent world rotation
		parent_world_rot := engine.QUAT_IDENTITY
		if bt.parent.handle != {} {
			parent_world_rot = engine.transform_world_rotation(engine.Transform_Handle(bt.parent.handle))
		}
		parent_world_q := safe_quat_native(engine.quat_to_native(parent_world_rot))
		rest_local_q   := safe_quat_native(engine.quat_to_native(sb.rest_local_rot))
		rest_world_q   := safe_quat_native(parent_world_q * rest_local_q)

		// Effective world-scaled bone length: `sb.bone_length` is authored in canonical
		// actor-space meters (`0.02..0.40 m`), so scale by the character actor root's scale
		// (NOT the bone's own scale, which on 0.01x Mixamo rigs includes the cm Armature wrapper!).
		avg_scl := f32(1.0)
		found_actor := false
		walk_h := bone_h
		for _ in 0 ..< 16 {
			if walk_h == {} || !engine.pool_valid(&w.transforms, engine.Handle(walk_h)) do break
			_, has_rig := engine.transform_get_comp(walk_h, ControlRig)
			_, has_adm := engine.transform_get_comp(walk_h, ArmatureDeformedMesh)
			_, has_smr := engine.transform_get_comp(walk_h, engine.SkinnedMeshRenderer)
			_, has_mp  := engine.transform_get_comp(walk_h, motion.MotionPlayer)
			is_actor_root := has_rig != nil || has_adm != nil || has_smr != nil || has_mp != nil
			wt := engine.pool_get(&w.transforms, engine.Handle(walk_h))
			if !is_actor_root && wt != nil {
				for ch in wt.children {
					if ch.handle == {} || !engine.pool_valid(&w.transforms, ch.handle) do continue
					ch_h := engine.Transform_Handle(ch.handle)
					_, ch_smr := engine.transform_get_comp(ch_h, engine.SkinnedMeshRenderer)
					_, ch_adm := engine.transform_get_comp(ch_h, ArmatureDeformedMesh)
					if ch_smr != nil || ch_adm != nil {
						is_actor_root = true
						break
					}
				}
			}
			if is_actor_root {
				ascl := engine.transform_world_scale(walk_h)
				avg_scl = max((abs(ascl.x) + abs(ascl.y) + abs(ascl.z)) / 3.0, f32(0.01))
				found_actor = true
				break
			}
			if wt == nil || wt.parent.handle == {} do break
			walk_h = engine.Transform_Handle(wt.parent.handle)
		}
		if !found_actor {
			world_scl := engine.transform_world_scale(bone_h)
			bone_avg := (abs(world_scl.x) + abs(world_scl.y) + abs(world_scl.z)) / 3.0
			avg_scl = bone_avg if bone_avg >= 0.1 else f32(1.0)
		}

		// Initialize rest orientation and tip tracking
		if !sb.initialized {
			sb.rest_local_rot = safe_quat(bt.rotation)
			rest_local_q = safe_quat_native(engine.quat_to_native(sb.rest_local_rot))
			rest_world_q = safe_quat_native(parent_world_q * rest_local_q)

			sb.forward_axis = safe_normalize(sb.forward_axis, {0, 0, 1})
			if sb.bone_length < 0.01 || math.is_nan(sb.bone_length) || math.is_inf(sb.bone_length, 0) do sb.bone_length = 0.10

			tip_offset := linalg.quaternion128_mul_vector3(rest_world_q, sb.forward_axis * (sb.bone_length * avg_scl))
			sb.current_tip_pos = base_pos + tip_offset
			sb.prev_tip_pos = sb.current_tip_pos
			sb.velocity = {}
			sb.initialized = true
		}

		eff_len := max(sb.bone_length, f32(0.01)) * avg_scl

		// Target rest tip position in world space this frame:
		rest_tip_dir := safe_normalize(linalg.quaternion128_mul_vector3(rest_world_q, sb.forward_axis), {0, 0, 1})
		target_tip_pos := base_pos + rest_tip_dir * eff_len

		// Teleport snap guard: reset spring state when character teleports far beyond bone reach.
		if linalg.vector_length(sb.current_tip_pos - target_tip_pos) > eff_len * 4.0 {
			sb.current_tip_pos = target_tip_pos
			sb.prev_tip_pos = target_tip_pos
			sb.velocity = {}
		}

		// Substepped semi-implicit Euler with unconditionally stable implicit damping divisor
		// so high stiffness/damping/drag never overshoot or explode even at 30 FPS.
		stiff := clamp(sb.stiffness, f32(0.01), f32(500.0))
		damp_coeff := 2.0 * clamp(sb.damping, f32(0.05), f32(2.0)) * math.sqrt(stiff)
		drag_coeff := clamp(sb.drag, f32(0.0), f32(50.0))
		substeps := 2 if clamped_dt > 0.0167 else 1
		sub_dt := clamped_dt / f32(substeps)
		damp_div := 1.0 + (damp_coeff + drag_coeff) * sub_dt
		for _ in 0 ..< substeps {
			disp := sb.current_tip_pos - target_tip_pos
			accel := -stiff * disp + sb.gravity
			sb.velocity = (sb.velocity + accel * sub_dt) / damp_div
			sb.current_tip_pos += sb.velocity * sub_dt
		}

		// 5. Hard bone length constraint: preserve exact distance from base_pos
		delta := sb.current_tip_pos - base_pos
		curr_len2 := linalg.vector_length2(delta)
		if curr_len2 > 1e-8 && !math.is_nan(curr_len2) && !math.is_inf(curr_len2, 0) {
			sim_dir := delta * (1.0 / math.sqrt(curr_len2))

			// 6. Hard safety cone constraint: clamp angle between sim_dir and rest_tip_dir
			max_rad := math.to_radians(clamp(sb.max_angle_deg, 5.0, 85.0))
			dot := linalg.vector_dot(rest_tip_dir, sim_dir)
			if dot < math.cos(max_rad) {
				// Tip has exceeded the safety cone! Clamp to cone boundary
				axis := linalg.vector_cross3(rest_tip_dir, sim_dir)
				axis_len2 := linalg.vector_length2(axis)
				if axis_len2 > 0.0001 && !math.is_nan(axis_len2) && !math.is_inf(axis_len2, 0) {
					axis = axis * (1.0 / math.sqrt(axis_len2))
					clamp_q := safe_quat_native(linalg.quaternion_angle_axis(max_rad, axis))
					sim_dir = safe_normalize(linalg.quaternion128_mul_vector3(clamp_q, rest_tip_dir), rest_tip_dir)
				} else {
					sim_dir = rest_tip_dir
				}
				// Remove outward tangential velocity + dt-independent cone wall friction.
				out_tan := safe_normalize(sim_dir - rest_tip_dir * linalg.vector_dot(sim_dir, rest_tip_dir), sim_dir)
				if v_out := linalg.vector_dot(sb.velocity, out_tan); v_out > 0 {
					sb.velocity -= out_tan * v_out
				}
				sb.velocity *= math.exp(-12.0 * clamped_dt)
			}

			// Project radial velocity component out so hard length clamping doesn't accumulate ghost velocity.
			v_rad := linalg.vector_dot(sb.velocity, sim_dir)
			sb.velocity -= sim_dir * v_rad

			sb.current_tip_pos = base_pos + sim_dir * eff_len

			// 7. Derive local rotation preserving rest roll:
			inv_parent_q := linalg.quaternion_inverse(parent_world_q)
			local_sim_dir := safe_normalize(linalg.quaternion128_mul_vector3(inv_parent_q, sim_dir), sb.forward_axis)

			rest_local_dir := safe_normalize(linalg.quaternion128_mul_vector3(rest_local_q, sb.forward_axis), sb.forward_axis)

			delta_rot := from_to_rotation(rest_local_dir, local_sim_dir)
			final_local_q := safe_quat_native(engine.quat_to_native(delta_rot) * rest_local_q)
			bt.rotation = engine.quat_from_native(final_local_q)
			engine.wg_mark_transform_dirty(engine.Handle(bone_h))
			invalidate_character_smr_palettes(w, bone_h)
		} else {
			// Guard against NaN velocity/tip poisoning from extreme forces or dt spikes.
			sb.current_tip_pos = target_tip_pos
			sb.velocity = {}
		}
	}
}
