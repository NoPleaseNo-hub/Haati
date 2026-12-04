package physics3d

// PhysicsJoint3D: SDF Two-Body Constraint component supporting Fixed, Hinge,
// and SwingTwist joints between two Rigidbodies (or anchored to the world).

import "base:runtime"
import "core:math"
import "core:math/linalg"
import sdf "haati:packages/physics_sdf"
import "haati:engine"

PhysicsJoint_Kind :: enum u8 {
	Fixed       = 0,
	Hinge       = 1,
	Swing_Twist = 2,
}

Joint_Runtime :: struct {
	id: u32,
}

@(component={menu="Physics/PhysicsJoint3D"})
@(typ_guid={guid = "e4f5a6b7-2233-4d4e-9f00-112233445566"})
PhysicsJoint3D :: struct {
	using base:          engine.CompData,
	kind:                PhysicsJoint_Kind,
	connected_body:      engine.Ref,
	anchor_local:        [3]f32,
	axis:                [3]f32,
	normal_axis:         [3]f32,
	use_limits:          bool,
	min_angle_deg:       f32,
	max_angle_deg:       f32,
	swing_half_cone_deg: f32 `decor:range(1,175)`,
	twist_min_deg:       f32 `decor:range(-180,0)`,
	twist_max_deg:       f32 `decor:range(0,180)`,
	max_friction_torque: f32 `decor:min(0)`,
	break_force:         f32 `decor:min(0)`,

	is_broken:           bool `json:"-"`,

	constraint:          ^Joint_Runtime    `json:"-" inspect:"-"`,
	bound_kind:          PhysicsJoint_Kind `json:"-" inspect:"-"`,
	bound_body_a:        BodyID            `json:"-" inspect:"-"`,
	bound_body_b:        BodyID            `json:"-" inspect:"-"`,
}

reset_PhysicsJoint3D :: proc(joint: ^PhysicsJoint3D) {
	cleanup_PhysicsJoint3D(joint)
	joint.kind                = .Hinge
	joint.axis                = {1, 0, 0}
	joint.normal_axis         = {0, 1, 0}
	joint.min_angle_deg       = -45.0
	joint.max_angle_deg       = 45.0
	joint.swing_half_cone_deg = 45.0
	joint.twist_min_deg       = -30.0
	joint.twist_max_deg       = 30.0
}

_destroy_joint_runtime :: proc(joint: ^PhysicsJoint3D) {
	if joint == nil do return
	if joint.constraint != nil {
		if _state.world_ready && _state.world != nil {
			sdf.sdf_remove_joint(_state.world, joint.constraint.id)
		}
		free(joint.constraint, runtime.default_allocator())
		joint.constraint = nil
	}
	joint.bound_body_a = 0
	joint.bound_body_b = 0
}

cleanup_PhysicsJoint3D :: proc(joint: ^PhysicsJoint3D) {
	_destroy_joint_runtime(joint)
	engine.comp_zero(joint)
}

on_destroy_PhysicsJoint3D :: proc(joint: ^PhysicsJoint3D) {
	_destroy_joint_runtime(joint)
}

_resolve_joint_axes :: proc(axis, normal_axis: [3]f32) -> (ax, norm: [3]f32) {
	ax = linalg.normalize0(axis)
	if linalg.length2(ax) < 1e-6 do ax = {1, 0, 0}
	norm = linalg.normalize0(normal_axis)
	if linalg.length2(norm) < 1e-6 || abs(linalg.dot(ax, norm)) > 0.99 {
		fallback := [3]f32{0, 1, 0}
		if abs(linalg.dot(ax, fallback)) > 0.99 do fallback = {0, 0, 1}
		norm = linalg.normalize0(linalg.cross(ax, fallback))
	} else {
		norm = linalg.normalize0(norm - ax * linalg.dot(ax, norm))
	}
	return ax, norm
}

_sync_joints :: proc(w: ^engine.World) {
	pool := physics_joint3_ds(w)
	if pool == nil || !_state.world_ready || _state.world == nil do return

	it := engine.pool_iterator(pool)
	for joint, _ in engine.pool_next(&it) {
		if !joint.enabled || joint.is_broken {
			if joint.constraint != nil do _destroy_joint_runtime(joint)
			continue
		}
		if !engine.pool_valid(&w.transforms, engine.Handle(joint.owner)) || !engine.transform_active_in_hierarchy(joint.owner) {
			if joint.constraint != nil do _destroy_joint_runtime(joint)
			continue
		}

		body_a_id, has_a := body_of(joint.owner)
		if !has_a || !is_body_valid(body_a_id) {
			if joint.constraint != nil do _destroy_joint_runtime(joint)
			continue
		}

		body_b_id: BodyID = 0
		other_h: engine.Transform_Handle
		if engine.pool_valid(&w.transforms, joint.connected_body.handle) {
			other_h = engine.Transform_Handle(joint.connected_body.handle)
		}
		if other_h != {} && other_h != joint.owner {
			if bid, has_b := body_of(other_h); has_b && is_body_valid(bid) {
				body_b_id = bid
			} else {
				if joint.constraint != nil do _destroy_joint_runtime(joint)
				continue
			}
		}

		if joint.constraint != nil &&
		   joint.bound_kind == joint.kind &&
		   joint.bound_body_a == body_a_id &&
		   joint.bound_body_b == body_b_id {
			continue
		}

		_destroy_joint_runtime(joint)

		ba_sdf := body_id_to_sdf(body_a_id)
		bb_sdf := body_id_to_sdf(body_b_id) if is_body_valid(body_b_id) else sdf.SDF_INVALID_BODY
		if !sdf.sdf_body_is_valid(_state.world, ba_sdf) do continue
		ba := &_state.world.bodies[ba_sdf]
		bb: ^sdf.SDF_Body = &_state.world.bodies[bb_sdf] if (bb_sdf != sdf.SDF_INVALID_BODY && sdf.sdf_body_is_valid(_state.world, bb_sdf)) else nil

		tw := engine.transform_world(joint.owner)
		q := _world_quat(tw.rotation)
		world_anchor := tw.position + linalg.quaternion128_mul_vector3(q, joint.anchor_local)
		ax_local, norm_local := _resolve_joint_axes(joint.axis, joint.normal_axis)
		ax_world := linalg.quaternion128_mul_vector3(q, ax_local)
		norm_world := linalg.quaternion128_mul_vector3(q, norm_local)

		local_a := sdf.sdf_quat_inv_rotate(ba.rot, world_anchor - ba.pos)
		local_b := sdf.sdf_quat_inv_rotate(bb.rot, world_anchor - bb.pos) if bb != nil else world_anchor
		ax_a := sdf.sdf_quat_inv_rotate(ba.rot, ax_world)
		ax_b := sdf.sdf_quat_inv_rotate(bb.rot, ax_world) if bb != nil else ax_world
		na_a := sdf.sdf_quat_inv_rotate(ba.rot, norm_world)
		na_b := sdf.sdf_quat_inv_rotate(bb.rot, norm_world) if bb != nil else norm_world

		jid := sdf.SDF_INVALID_BODY
		switch joint.kind {
		case .Fixed:
			jid = sdf.sdf_add_fixed_joint(_state.world, ba_sdf, bb_sdf, local_a, local_b, 0.0, joint.break_force)
		case .Hinge:
			min_lim := math.to_radians(joint.min_angle_deg) if joint.use_limits else -math.PI
			max_lim := math.to_radians(joint.max_angle_deg) if joint.use_limits else math.PI
			jid = sdf.sdf_add_hinge_joint(
				_state.world, ba_sdf, bb_sdf,
				local_a, local_b, ax_a, ax_b,
				0.0, joint.break_force,
				na_a, na_b, joint.use_limits, min_lim, max_lim, max(joint.max_friction_torque, 0.0),
			)
		case .Swing_Twist:
			half_cone := math.to_radians(clamp(joint.swing_half_cone_deg > 0 ? joint.swing_half_cone_deg : f32(45.0), f32(1.0), f32(175.0)))
			jid = sdf.sdf_add_swing_twist_joint(
				_state.world, ba_sdf, bb_sdf,
				local_a, local_b, ax_a, ax_b, na_a, na_b,
				half_cone, math.to_radians(joint.twist_min_deg), math.to_radians(joint.twist_max_deg),
				max(joint.max_friction_torque, 0.0), 0.0, joint.break_force,
			)
		}

		if jid != sdf.SDF_INVALID_BODY {
			rt := new(Joint_Runtime, runtime.default_allocator())
			rt.id = jid
			joint.constraint   = rt
			joint.bound_kind   = joint.kind
			joint.bound_body_a = body_a_id
			joint.bound_body_b = body_b_id
		}
	}
}

_step_joints :: proc(w: ^engine.World) {
	pool := physics_joint3_ds(w)
	if pool == nil || !_state.world_ready || _state.world == nil do return

	it := engine.pool_iterator(pool)
	for joint, _ in engine.pool_next(&it) {
		if joint.constraint == nil || joint.is_broken || joint.break_force <= 0.0 do continue
		jid := int(joint.constraint.id)
		if jid < 0 || jid >= len(_state.world.joints) do continue
		j := &_state.world.joints[jid]
		if !j.active || j.broken || j.last_impulse_mag > joint.break_force {
			joint.is_broken = true
			_destroy_joint_runtime(joint)
		}
	}
}
