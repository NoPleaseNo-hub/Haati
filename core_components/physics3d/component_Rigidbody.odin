package physics3d

// Unity-literal Rigidbody (3D): authored as plain data, synced to the native
// SDF physics world by the fixed step. A collider WITHOUT a Rigidbody above it
// is static; `is_kinematic` switches dynamic/kinematic.

import sdf "haati:packages/physics_sdf"
import "haati:engine"

@(component={menu="Physics/Rigidbody"})
@(typ_guid={guid = "82976d39-c450-4464-87e2-c260c430c157"})
Rigidbody :: struct {
	using base:      engine.CompData,
	channel:         Collision_Channel,
	use_gravity:     bool,
	gravity_scale:   f32 `decor:range(-10, 10)`,
	is_kinematic:    bool,
	linear_damping:  f32,
	angular_damping: f32,
	continuous:      bool, // continuous collision detection (speculative / swept)
	interpolate:     bool, // smooth render-frame interpolation between fixed steps
	freeze_position: [3]bool,
	freeze_rotation: [3]bool,

	body:                 BodyID `json:"-" inspect:"-"`,
	cached_collider_sig:  u64    `json:"-" inspect:"-"`,
	last_synced_pos:      [3]f32 `json:"-" inspect:"-"`,
	last_synced_rot:      [4]f32 `json:"-" inspect:"-"`,
	has_synced_transform: bool   `json:"-" inspect:"-"`,
	prev_pos:             [3]f32 `json:"-" inspect:"-"`,
	prev_rot:             [4]f32 `json:"-" inspect:"-"`,
	curr_pos:             [3]f32 `json:"-" inspect:"-"`,
	curr_rot:             [4]f32 `json:"-" inspect:"-"`,
	has_prev_pose:        bool   `json:"-" inspect:"-"`,

	// Relativistic Pre/Post-Step Time Dilation Bridge state (runtime-only)
	true_linear_vel:      [3]f32 `json:"-" inspect:"-"`,
	true_angular_vel:     [3]f32 `json:"-" inspect:"-"`,
	applied_time_scale:   f32    `json:"-" inspect:"-"`,
	has_dilated_vel:      bool   `json:"-" inspect:"-"`,
	frozen_by_time_scale: bool   `json:"-" inspect:"-"`,
}

reset_Rigidbody :: proc(comp: ^Rigidbody) {
	cleanup_Rigidbody(comp)
	comp.channel            = .Dynamic_Body
	comp.use_gravity        = true
	comp.gravity_scale      = 1.0
	comp.interpolate        = true
	comp.applied_time_scale = 1.0
}

cleanup_Rigidbody :: proc(comp: ^Rigidbody) {
	_destroy_body(&comp.body)
	engine.comp_zero(comp)
}

// Live destroy (transform_destroy_components) — the body must die with the
// component or it keeps colliding as a ghost.
on_destroy_Rigidbody :: proc(comp: ^Rigidbody) {
	_destroy_body(&comp.body)
}

// Sets the real-world linear (and optional angular) velocity on a `Rigidbody`.
rb_set_velocity :: proc(rb: ^Rigidbody, lin_vel: [3]f32, ang_vel: [3]f32 = {0, 0, 0}) {
	if rb == nil do return
	rb.true_linear_vel  = lin_vel
	rb.true_angular_vel = ang_vel
	if _state.world_ready && _state.world != nil && is_body_valid(rb.body) && !rb.frozen_by_time_scale {
		sdf.sdf_body_set_velocity(_state.world, body_id_to_sdf(rb.body), lin_vel, ang_vel)
	}
}

// Returns the real-world (un-dilated) linear velocity of a `Rigidbody`.
rb_get_velocity :: proc(rb: ^Rigidbody) -> [3]f32 {
	if rb == nil do return {}
	if rb.frozen_by_time_scale do return rb.true_linear_vel
	if _state.world_ready && _state.world != nil && is_body_valid(rb.body) {
		lv, _, _ := sdf.sdf_body_get_velocity(_state.world, body_id_to_sdf(rb.body))
		return lv
	}
	return rb.true_linear_vel
}
