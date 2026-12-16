package move

// =============================================================================
// COMPOSABLE MOVEMENT PRIMITIVES (`import "haati:engine/move"`)
// =============================================================================
// Lightweight, readable building blocks replacing monolithic black-box character
// controllers — usable identically in native Odin scripts & Blueprint Studio:
//   - Group A: Pure stateless kinematics, slope reorientation, friction,
//              Quake/Source wish-accel, gravity, coyote/jump-buffer timers,
//              hover-cushion lift, and raycast-wheel suspension forces.
//   - Group B: Accelerated World-SDF swept spatial queries (depenetrate,
//              surface probe with moving-platform velocity, dual-plane crease
//              collide-and-slide, progressive stair step-up, exact floor stick).

import "core:math"
import "core:math/linalg"
import hot "haati:engine/hot_api"

Shape_Kind        :: hot.Move_Shape_Kind
Shape             :: hot.Move_Shape
Surface_Contact   :: hot.Surface_Contact
Slide_Config      :: hot.Slide_Config
Slide_Result      :: hot.Slide_Result
Jump_Buffer_State :: hot.Jump_Buffer_State

MASK_SOLID :: hot.HOT_MASK_SOLID_MOVEMENT

// =============================================================================
// GROUP A — PURE STATELESS KINEMATICS & SURFACE MATH
// =============================================================================

// Projects vector `v` onto the plane perpendicular to unit normal `normal`.
project_on_plane :: #force_inline proc(v, normal: [3]f32) -> [3]f32 {
	n := linalg.normalize0(normal)
	if linalg.length2(n) < 0.25 do return v
	return v - n * linalg.dot(v, n)
}

// Reorients a horizontal movement vector `wish` along a walkable slope `ground_normal` while preserving speed.
reorient_on_slope :: #force_inline proc(wish, up, ground_normal: [3]f32) -> [3]f32 {
	spd := linalg.length(wish)
	if spd <= 1e-6 do return {}
	gn := linalg.normalize0(ground_normal)
	if linalg.length2(gn) < 0.25 do return wish
	u := linalg.normalize0(up)
	if linalg.length2(u) < 0.25 do u = {0, 1, 0}
	right := linalg.cross(wish, u)
	if linalg.length2(right) <= 1e-8 {
		proj := wish - gn * linalg.dot(wish, gn)
		return linalg.normalize0(proj) * spd
	}
	slope_dir := linalg.normalize0(linalg.cross(gn, right))
	if linalg.length2(slope_dir) < 0.25 do return wish
	return slope_dir * spd
}

// Clips velocity `vel` against surface `normal` (`overbounce = 1.001` for clean slide, `> 1.0` for bounce).
clip_velocity :: #force_inline proc(vel, normal: [3]f32, overbounce: f32 = 1.001) -> [3]f32 {
	n := linalg.normalize0(normal)
	if linalg.length2(n) < 0.25 do return vel
	backoff := linalg.dot(vel, n)
	if backoff >= 0.0 do return vel
	return vel - n * (backoff * max(overbounce, f32(1.0)))
}

// Applies tangential ground/air friction orthogonal to `up`, preserving vertical velocity along `up`.
apply_friction :: #force_inline proc(vel, up: [3]f32, friction, stop_speed, dt: f32) -> [3]f32 {
	if dt <= 0.0 || friction <= 0.0 do return vel
	u := linalg.normalize0(up)
	if linalg.length2(u) < 0.25 do u = {0, 1, 0}
	v_up := u * linalg.dot(vel, u)
	v_lat := vel - v_up
	spd := linalg.length(v_lat)
	if spd <= 1e-5 do return v_up
	control := max(spd, max(stop_speed, f32(0.0)))
	drop := control * friction * dt
	new_spd := max(spd - drop, f32(0.0))
	return v_up + v_lat * (new_spd / spd)
}

// Quake/Source-style projection acceleration along `wish_dir` orthogonal to `up` (supports crisp ground control & air-strafing).
apply_wish_accel :: #force_inline proc(vel, wish_dir, up: [3]f32, wish_speed, accel, dt: f32) -> [3]f32 {
	if dt <= 0.0 || wish_speed <= 0.0 || accel <= 0.0 do return vel
	u := linalg.normalize0(up)
	if linalg.length2(u) < 0.25 do u = {0, 1, 0}
	w := wish_dir - u * linalg.dot(wish_dir, u)
	w_len := linalg.length(w)
	if w_len <= 1e-5 do return vel
	w /= w_len
	cur_proj := linalg.dot(vel, w)
	add_speed := wish_speed - cur_proj
	if add_speed <= 0.0 do return vel
	accel_speed := min(accel * wish_speed * dt, add_speed)
	return vel + w * accel_speed
}

// Integrates arbitrary 3D gravity vector into velocity `vel`.
apply_gravity :: #force_inline proc(vel, gravity: [3]f32, dt: f32) -> [3]f32 {
	if dt <= 0.0 do return vel
	return vel + gravity * dt
}

// Updates coyote-time & jump-buffer timers and returns `true` on the exact tick a jump should fire.
step_jump_timers :: proc(
	state:        ^Jump_Buffer_State,
	grounded:     bool,
	jump_pressed: bool,
	coyote_sec:   f32,
	buffer_sec:   f32,
	dt:           f32,
) -> (should_jump: bool) {
	if state == nil do return grounded && jump_pressed
	eff_dt := max(dt, f32(0.0))
	if grounded {
		state.coyote_timer = max(coyote_sec, f32(0.0))
	} else {
		state.coyote_timer = max(state.coyote_timer - eff_dt, f32(0.0))
	}
	if jump_pressed {
		state.buffer_timer = max(buffer_sec, f32(0.0))
	} else {
		state.buffer_timer = max(state.buffer_timer - eff_dt, f32(0.0))
	}
	if (grounded || state.coyote_timer > 0.0) && (jump_pressed || state.buffer_timer > 0.0) {
		state.coyote_timer = 0.0
		state.buffer_timer = 0.0
		return true
	}
	return false
}

// Analytical Hooke spring-damper hover lift force (`0` when `hit_dist >= rest_height`).
compute_hover_force :: #force_inline proc(
	hit_dist, rest_height, vert_vel, stiffness, damping, max_force: f32,
) -> f32 {
	if rest_height <= 1e-5 || hit_dist >= rest_height do return 0.0
	compression := rest_height - max(hit_dist, f32(0.0))
	f := compression * stiffness - vert_vel * damping
	return clamp(f, f32(0.0), max(max_force, f32(0.0)))
}

// Single-wheel raycast suspension + longitudinal drive + lateral tire grip force in world space
// (Haati right-handed basis: `forward = -Z`, `right = +X`, `up = cross(right, forward) = +Y`).
compute_wheel_forces :: proc(
	hit_dist, prev_dist, rest_len: f32,
	spring_k, damper_c:            f32,
	tire_vel, forward, right:      [3]f32,
	drive_accel, lateral_grip, dt: f32,
) -> (force: [3]f32, compression: f32) {
	if rest_len <= 1e-5 || hit_dist >= rest_len {
		return {}, 0.0
	}
	eff_dt := max(dt, f32(1e-4))
	clamped_hit := max(hit_dist, f32(0.0))
	compression = clamp((rest_len - clamped_hit) / rest_len, f32(0.0), f32(1.0))
	prev_clamped := clamp(prev_dist, f32(0.0), rest_len)
	comp_vel := (prev_clamped - clamped_hit) / eff_dt
	susp_f := max((rest_len - clamped_hit) * spring_k + comp_vel * damper_c, f32(0.0))

	fwd := linalg.normalize0(forward)
	rgt := linalg.normalize0(right)
	up := linalg.normalize0(linalg.cross(rgt, fwd))
	if linalg.length2(up) < 0.25 do up = {0, 1, 0}

	lat_speed := linalg.dot(tire_vel, rgt)
	lat_f := -rgt * (lat_speed * max(lateral_grip, f32(0.0)) * compression)
	drv_f := fwd * (drive_accel * compression)
	force = up * susp_f + drv_f + lat_f
	if math.is_nan(force.x) || math.is_nan(force.y) || math.is_nan(force.z) {
		return {}, 0.0
	}
	return force, compression
}

// =============================================================================
// GROUP B — ACCELERATED SWEPT SPATIAL MOVEMENT PRIMITIVES
// =============================================================================

depenetrate_api :: #force_inline proc "c" (
	api:          ^hot.Engine_Hot_API,
	self:         hot.Hot_Entity,
	pos:          [3]f32,
	shape:        Shape,
	channel_mask: u32 = MASK_SOLID,
	iters:        i32 = 4,
) -> (resolved_pos: [3]f32, was_penetrating: bool) {
	resolved_pos = pos
	if api == nil || api.move_depenetrate == nil do return resolved_pos, false
	was_penetrating = api.move_depenetrate(self, pos, shape, channel_mask, iters, &resolved_pos)
	return
}
depenetrate_ctx :: #force_inline proc(
	self:         hot.Hot_Entity,
	pos:          [3]f32,
	shape:        Shape,
	channel_mask: u32 = MASK_SOLID,
	iters:        i32 = 4,
) -> (resolved_pos: [3]f32, was_penetrating: bool) {
	return depenetrate_api(hot.current_api(), self, pos, shape, channel_mask, iters)
}
// Pushes a movement shape out of overlapping solid geometry using iterative SDF gradient depenetration.
depenetrate :: proc{depenetrate_api, depenetrate_ctx}

probe_surface_api :: #force_inline proc "c" (
	api:           ^hot.Engine_Hot_API,
	self:          hot.Hot_Entity,
	pos:           [3]f32,
	shape:         Shape,
	dir:           [3]f32,
	max_dist:      f32 = 0.08,
	max_slope_deg: f32 = 45.0,
	channel_mask:  u32 = MASK_SOLID,
) -> (contact: Surface_Contact) {
	if api == nil || api.move_probe_surface == nil do return {}
	_ = api.move_probe_surface(self, pos, shape, dir, max_dist, max_slope_deg, channel_mask, &contact)
	return
}
probe_surface_ctx :: #force_inline proc(
	self:          hot.Hot_Entity,
	pos:           [3]f32,
	shape:         Shape,
	dir:           [3]f32,
	max_dist:      f32 = 0.08,
	max_slope_deg: f32 = 45.0,
	channel_mask:  u32 = MASK_SOLID,
) -> Surface_Contact {
	return probe_surface_api(hot.current_api(), self, pos, shape, dir, max_dist, max_slope_deg, channel_mask)
}
// Sweeps a movement shape along `dir` to detect ground, wall, or ceiling contact (including walkable flag, surface tag, and moving-platform point velocity).
probe_surface :: proc{probe_surface_api, probe_surface_ctx}

collide_and_slide_api :: #force_inline proc "c" (
	api:   ^hot.Engine_Hot_API,
	self:  hot.Hot_Entity,
	pos:   [3]f32,
	vel:   [3]f32,
	shape: Shape,
	cfg:   Slide_Config = Slide_Config{max_bounces = 4, max_slope_deg = 45.0, channel_mask = MASK_SOLID},
	dt:    f32 = 1.0 / 60.0,
) -> (res: Slide_Result) {
	res.new_pos = pos + vel * max(dt, f32(0.0))
	res.new_vel = vel
	if api == nil || api.move_collide_and_slide == nil do return res
	_ = api.move_collide_and_slide(self, pos, vel, shape, cfg, dt, &res)
	return
}
collide_and_slide_ctx :: #force_inline proc(
	self:  hot.Hot_Entity,
	pos:   [3]f32,
	vel:   [3]f32,
	shape: Shape,
	cfg:   Slide_Config = Slide_Config{max_bounces = 4, max_slope_deg = 45.0, channel_mask = MASK_SOLID},
	dt:    f32 = 1.0 / 60.0,
) -> Slide_Result {
	return collide_and_slide_api(hot.current_api(), self, pos, vel, shape, cfg, dt)
}
// Sweeps a movement shape through world SDF colliders with dual-plane corner crease sliding, dynamic rigidbody pushing, and arbitrary up-axis support.
collide_and_slide :: proc{collide_and_slide_api, collide_and_slide_ctx}

try_step_up_api :: #force_inline proc "c" (
	api:           ^hot.Engine_Hot_API,
	self:          hot.Hot_Entity,
	pos:           [3]f32,
	delta:         [3]f32,
	shape:         Shape,
	max_step:      f32 = 0.35,
	max_slope_deg: f32 = 45.0,
	channel_mask:  u32 = MASK_SOLID,
) -> (new_pos: [3]f32, stepped: bool) {
	new_pos = pos
	if api == nil || api.move_try_step_up == nil do return pos, false
	stepped = api.move_try_step_up(self, pos, delta, shape, max_step, max_slope_deg, channel_mask, &new_pos)
	return
}
try_step_up_ctx :: #force_inline proc(
	self:          hot.Hot_Entity,
	pos:           [3]f32,
	delta:         [3]f32,
	shape:         Shape,
	max_step:      f32 = 0.35,
	max_slope_deg: f32 = 45.0,
	channel_mask:  u32 = MASK_SOLID,
) -> (new_pos: [3]f32, stepped: bool) {
	return try_step_up_api(hot.current_api(), self, pos, delta, shape, max_step, max_slope_deg, channel_mask)
}
// Tests progressive ceiling-safe stair step-up heights along `shape.up_axis` and lands on a walkable tread.
try_step_up :: proc{try_step_up_api, try_step_up_ctx}

stick_to_surface_api :: #force_inline proc "c" (
	api:           ^hot.Engine_Hot_API,
	self:          hot.Hot_Entity,
	pos:           [3]f32,
	shape:         Shape,
	snap_dist:     f32 = 0.35,
	max_slope_deg: f32 = 45.0,
	channel_mask:  u32 = MASK_SOLID,
) -> (new_pos: [3]f32, contact: Surface_Contact) {
	new_pos = pos
	if api == nil || api.move_stick_to_surface == nil do return pos, {}
	_ = api.move_stick_to_surface(self, pos, shape, snap_dist, max_slope_deg, channel_mask, &new_pos, &contact)
	return
}
stick_to_surface_ctx :: #force_inline proc(
	self:          hot.Hot_Entity,
	pos:           [3]f32,
	shape:         Shape,
	snap_dist:     f32 = 0.35,
	max_slope_deg: f32 = 45.0,
	channel_mask:  u32 = MASK_SOLID,
) -> (new_pos: [3]f32, contact: Surface_Contact) {
	return stick_to_surface_api(hot.current_api(), self, pos, shape, snap_dist, max_slope_deg, channel_mask)
}
// Snaps a grounded movement shape onto descending slopes or stairs with exact single-skin clearance.
stick_to_surface :: proc{stick_to_surface_api, stick_to_surface_ctx}
