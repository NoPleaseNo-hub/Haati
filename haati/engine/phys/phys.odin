package phys

// =============================================================================
// PHYSICS SPATIAL QUERIES, DYNAMICS & COLLISION EVENTS (`import "haati:engine/phys"`)
// =============================================================================
// Slim L0 gameplay facade for World-SDF tracing, rigidbody impulses/forces/torques,
// gravity sampling, and On-Hit / On-Overlap callbacks (zero cycle against `physics3d`).

import hot "haati:engine/hot_api"

CHANNEL_SOLID_WORLD        :: hot.HOT_CHANNEL_SOLID_WORLD
CHANNEL_DYNAMIC_BODY       :: hot.HOT_CHANNEL_DYNAMIC_BODY
CHANNEL_CHARACTER          :: hot.HOT_CHANNEL_CHARACTER
CHANNEL_GLASS_FENESTRATION :: hot.HOT_CHANNEL_GLASS_FENESTRATION
CHANNEL_TRIGGER_SENSOR     :: hot.HOT_CHANNEL_TRIGGER_SENSOR
CHANNEL_DEBRIS_COSMETIC    :: hot.HOT_CHANNEL_DEBRIS_COSMETIC
CHANNEL_CUSTOM_7           :: hot.HOT_CHANNEL_CUSTOM_7
CHANNEL_CUSTOM_8           :: hot.HOT_CHANNEL_CUSTOM_8

MASK_ALL            :: hot.HOT_MASK_ALL
MASK_SOLID_MOVEMENT :: hot.HOT_MASK_SOLID_MOVEMENT
MASK_VISION_LOS     :: hot.HOT_MASK_VISION_LOS
MASK_WEAPON_TRACE   :: hot.HOT_MASK_WEAPON_TRACE
MASK_CAMERA_BOOM    :: hot.HOT_MASK_CAMERA_BOOM

Raycast_Hit  :: hot.Hot_Raycast_Hit
Hit_Info     :: hot.Hot_Hit_Info
Overlap_Info :: hot.Hot_Overlap_Info

// =============================================================================
// SPATIAL QUERIES & WORLD SDF
// =============================================================================

raycast_api :: #force_inline proc "c" (
	api:          ^hot.Engine_Hot_API,
	ignore_self:  hot.Hot_Entity,
	origin:       [3]f32,
	dir:          [3]f32,
	max_dist:     f32,
	channel_mask: u32 = 0,
	out_hit:      ^Raycast_Hit = nil,
) -> bool {
	if api == nil || api.physics_raycast == nil do return false
	return api.physics_raycast(ignore_self, origin, dir, max_dist, channel_mask, out_hit)
}
raycast_ctx :: #force_inline proc(
	ignore_self:  hot.Hot_Entity,
	origin:       [3]f32,
	dir:          [3]f32,
	max_dist:     f32,
	channel_mask: u32 = 0,
) -> (hit: Raycast_Hit, ok: bool) {
	ok = raycast_api(hot.current_api(), ignore_self, origin, dir, max_dist, channel_mask, &hit)
	return hit, ok
}
// Physics raycast / line trace from origin along direction, returning hit point, normal, and entity.
raycast :: proc{raycast_api, raycast_ctx}

raycast_all_api :: #force_inline proc(
	api:          ^hot.Engine_Hot_API,
	ignore_self:  hot.Hot_Entity,
	origin, dir:  [3]f32,
	max_dist:     f32,
	channel_mask: u32,
	out:          []Raycast_Hit,
) -> int {
	if api == nil || api.physics_raycast_all == nil || len(out) == 0 do return 0
	return int(api.physics_raycast_all(ignore_self, origin, dir, max_dist, channel_mask, raw_data(out), i32(len(out))))
}
raycast_all_ctx :: #force_inline proc(
	ignore_self:  hot.Hot_Entity,
	origin, dir:  [3]f32,
	max_dist:     f32,
	channel_mask: u32,
	out:          []Raycast_Hit,
) -> int {
	return raycast_all_api(hot.current_api(), ignore_self, origin, dir, max_dist, channel_mask, out)
}
// Zero-alloc multi-hit raycast returning all hits sorted ascending by distance into caller-owned `out`.
raycast_all :: proc{raycast_all_api, raycast_all_ctx}

line_of_sight_api :: #force_inline proc "c" (
	api:          ^hot.Engine_Hot_API,
	ignore_self:  hot.Hot_Entity,
	from, to:     [3]f32,
	channel_mask: u32 = MASK_VISION_LOS,
) -> bool {
	if api == nil || api.physics_line_of_sight == nil do return true
	return api.physics_line_of_sight(ignore_self, from, to, channel_mask)
}
line_of_sight_ctx :: #force_inline proc(
	ignore_self:  hot.Hot_Entity,
	from, to:     [3]f32,
	channel_mask: u32 = MASK_VISION_LOS,
) -> bool {
	return line_of_sight_api(hot.current_api(), ignore_self, from, to, channel_mask)
}
// Fast early-out line-of-sight trace from `from` to `to`; returns `true` when unobstructed (`!blocked`).
line_of_sight :: proc{line_of_sight_api, line_of_sight_ctx}

sphere_cast_api :: #force_inline proc "c" (
	api:          ^hot.Engine_Hot_API,
	ignore_self:  hot.Hot_Entity,
	origin, dir:  [3]f32,
	radius:       f32,
	max_dist:     f32,
	channel_mask: u32 = MASK_WEAPON_TRACE,
) -> (hit: Raycast_Hit, ok: bool) {
	if api == nil || api.physics_sphere_cast == nil do return {}, false
	ok = api.physics_sphere_cast(ignore_self, origin, dir, radius, max_dist, channel_mask, &hit)
	return
}
sphere_cast_ctx :: #force_inline proc(
	ignore_self:  hot.Hot_Entity,
	origin, dir:  [3]f32,
	radius:       f32,
	max_dist:     f32,
	channel_mask: u32 = MASK_WEAPON_TRACE,
) -> (hit: Raycast_Hit, ok: bool) {
	return sphere_cast_api(hot.current_api(), ignore_self, origin, dir, radius, max_dist, channel_mask)
}
// Swept sphere trace along `dir` up to `max_dist`, returning the first surface contact.
sphere_cast :: proc{sphere_cast_api, sphere_cast_ctx}

capsule_cast_api :: #force_inline proc "c" (
	api:          ^hot.Engine_Hot_API,
	ignore_self:  hot.Hot_Entity,
	p0, p1:       [3]f32,
	radius:       f32,
	dir:          [3]f32,
	max_dist:     f32,
	channel_mask: u32 = MASK_WEAPON_TRACE,
) -> (hit: Raycast_Hit, ok: bool) {
	if api == nil || api.physics_capsule_cast == nil do return {}, false
	ok = api.physics_capsule_cast(ignore_self, p0, p1, radius, dir, max_dist, channel_mask, &hit)
	return
}
capsule_cast_ctx :: #force_inline proc(
	ignore_self:  hot.Hot_Entity,
	p0, p1:       [3]f32,
	radius:       f32,
	dir:          [3]f32,
	max_dist:     f32,
	channel_mask: u32 = MASK_WEAPON_TRACE,
) -> (hit: Raycast_Hit, ok: bool) {
	return capsule_cast_api(hot.current_api(), ignore_self, p0, p1, radius, dir, max_dist, channel_mask)
}
// Swept capsule trace for segment `[p0, p1]` of `radius` moved along `dir` up to `max_dist`.
capsule_cast :: proc{capsule_cast_api, capsule_cast_ctx}

overlap_sphere_api :: #force_inline proc "c" (
	api:          ^hot.Engine_Hot_API,
	ignore_self:  hot.Hot_Entity,
	center:       [3]f32,
	radius:       f32,
	channel_mask: u32 = 0,
	out_closest:  ^hot.Hot_Entity = nil,
) -> i32 {
	if api == nil || api.physics_overlap_sphere == nil do return 0
	return api.physics_overlap_sphere(ignore_self, center, radius, channel_mask, out_closest)
}
overlap_sphere_ctx :: #force_inline proc(
	ignore_self:  hot.Hot_Entity,
	center:       [3]f32,
	radius:       f32,
	channel_mask: u32 = 0,
) -> (count: i32, closest: hot.Hot_Entity) {
	count = overlap_sphere_api(hot.current_api(), ignore_self, center, radius, channel_mask, &closest)
	return count, closest
}
// Physics sphere overlap query returning overlapping entities inside a radius.
overlap_sphere :: proc{overlap_sphere_api, overlap_sphere_ctx}

overlap_sphere_all_api :: proc(
	api:          ^hot.Engine_Hot_API,
	ignore_self:  hot.Hot_Entity,
	center:       [3]f32,
	radius:       f32,
	channel_mask: u32,
	out:          []hot.Hot_Entity,
) -> int {
	if api == nil || api.physics_overlap_sphere_all == nil || len(out) == 0 do return 0
	return int(api.physics_overlap_sphere_all(ignore_self, center, radius, channel_mask, raw_data(out), i32(len(out))))
}
overlap_sphere_all_ctx :: proc(
	ignore_self:  hot.Hot_Entity,
	center:       [3]f32,
	radius:       f32,
	channel_mask: u32,
	out:          []hot.Hot_Entity,
) -> int {
	return overlap_sphere_all_api(hot.current_api(), ignore_self, center, radius, channel_mask, out)
}
// Zero-alloc sphere overlap query filling all overlapping entity handles into caller-owned `out`.
overlap_sphere_all :: proc{overlap_sphere_all_api, overlap_sphere_all_ctx}

sample_sdf_api :: #force_inline proc "c" (api: ^hot.Engine_Hot_API, world_pos: [3]f32) -> (dist: f32, normal: [3]f32) {
	if api == nil || api.physics_sample_sdf == nil do return 1e6, {0, 1, 0}
	dist = api.physics_sample_sdf(world_pos, &normal)
	return
}
sample_sdf_ctx :: #force_inline proc(world_pos: [3]f32) -> (dist: f32, normal: [3]f32) {
	return sample_sdf_api(hot.current_api(), world_pos)
}
// Samples the live World SDF (signed distance and outward surface gradient) at `world_pos`.
sample_sdf :: proc{sample_sdf_api, sample_sdf_ctx}

sample_gravity_api :: #force_inline proc "c" (
	api:       ^hot.Engine_Hot_API,
	world_pos: [3]f32,
) -> (gravity: [3]f32, overridden: bool) {
	gravity = {0, -9.81, 0}
	if api == nil || api.physics_sample_gravity == nil do return gravity, false
	overridden = api.physics_sample_gravity(world_pos, &gravity)
	return
}
sample_gravity_ctx :: #force_inline proc(world_pos: [3]f32) -> (gravity: [3]f32, overridden: bool) {
	return sample_gravity_api(hot.current_api(), world_pos)
}
// Samples the effective 3D gravity vector at `world_pos`, honoring world gravity and all overlapping `GravityField` volumes.
sample_gravity :: proc{sample_gravity_api, sample_gravity_ctx}

// =============================================================================
// RIGIDBODY DYNAMICS
// =============================================================================

add_impulse_api :: #force_inline proc "c" (api: ^hot.Engine_Hot_API, target: hot.Hot_Entity, impulse: [3]f32, is_vel_change: bool = false) {
	if api != nil && api.physics_add_impulse != nil {
		api.physics_add_impulse(target, impulse, is_vel_change)
	}
}
add_impulse_ctx :: #force_inline proc(target: hot.Hot_Entity, impulse: [3]f32, is_vel_change: bool = false) {
	add_impulse_api(hot.current_api(), target, impulse, is_vel_change)
}
// Apply an immediate physics impulse or velocity change push to a rigidbody entity.
add_impulse :: proc{add_impulse_api, add_impulse_ctx}

get_velocity_api :: #force_inline proc "c" (
	api:    ^hot.Engine_Hot_API,
	target: hot.Hot_Entity,
) -> (lin_vel: [3]f32, ang_vel: [3]f32, ok: bool) {
	if api == nil || api.physics_get_velocity == nil do return {}, {}, false
	ok = api.physics_get_velocity(target, &lin_vel, &ang_vel)
	return
}
get_velocity_ctx :: #force_inline proc(target: hot.Hot_Entity) -> (lin_vel: [3]f32, ang_vel: [3]f32, ok: bool) {
	return get_velocity_api(hot.current_api(), target)
}
// Reads linear and angular velocity of a RigidBody entity.
get_velocity :: proc{get_velocity_api, get_velocity_ctx}

set_velocity_api :: #force_inline proc "c" (
	api:     ^hot.Engine_Hot_API,
	target:  hot.Hot_Entity,
	lin_vel: [3]f32,
	ang_vel: [3]f32 = {},
) {
	if api != nil && api.physics_set_velocity != nil {
		api.physics_set_velocity(target, lin_vel, ang_vel)
	}
}
set_velocity_ctx :: #force_inline proc(target: hot.Hot_Entity, lin_vel: [3]f32, ang_vel: [3]f32 = {}) {
	set_velocity_api(hot.current_api(), target, lin_vel, ang_vel)
}
// Sets linear and angular velocity directly on a dynamic RigidBody entity and wakes it.
set_velocity :: proc{set_velocity_api, set_velocity_ctx}

add_force_at_point_api :: #force_inline proc "c" (
	api:         ^hot.Engine_Hot_API,
	target:      hot.Hot_Entity,
	force:       [3]f32,
	world_point: [3]f32,
	dt:          f32,
) {
	if api != nil && api.physics_add_force_at_point != nil {
		api.physics_add_force_at_point(target, force, world_point, dt)
	}
}
add_force_at_point_ctx :: #force_inline proc(target: hot.Hot_Entity, force, world_point: [3]f32, dt: f32) {
	add_force_at_point_api(hot.current_api(), target, force, world_point, dt)
}
// Applies a continuous force (integrated over `dt`) at `world_point`, generating both linear acceleration and lever-arm torque (ideal for raycast vehicles & hovercraft).
add_force_at_point :: proc{add_force_at_point_api, add_force_at_point_ctx}

add_torque_api :: #force_inline proc "c" (
	api:    ^hot.Engine_Hot_API,
	target: hot.Hot_Entity,
	torque: [3]f32,
	dt:     f32,
) {
	if api != nil && api.physics_add_torque != nil {
		api.physics_add_torque(target, torque, dt)
	}
}
add_torque_ctx :: #force_inline proc(target: hot.Hot_Entity, torque: [3]f32, dt: f32) {
	add_torque_api(hot.current_api(), target, torque, dt)
}
// Applies a world-space angular torque (integrated over `dt`) to a dynamic RigidBody (ideal for rolling physics balls, flight pitch/yaw/roll, and turrets).
add_torque :: proc{add_torque_api, add_torque_ctx}

// =============================================================================
// COLLISION & TRIGGER OVERLAP CALLBACK BINDINGS
// =============================================================================

bind_on_hit_api :: proc(api: ^hot.Engine_Hot_API, target: hot.Hot_Entity, target_proc: string) {
	if api == nil || api.bind_on_hit == nil do return
	t_buf: [128]byte
	api.bind_on_hit(target, hot.to_cstr_temp(target_proc, t_buf[:], api))
}
bind_on_hit_ctx :: proc(target: hot.Hot_Entity, target_proc: string) {
	bind_on_hit_api(hot.current_api(), target, target_proc)
}
// Binds a solid physics collision (`On Hit`) callback proc by name on `target` entity.
bind_on_hit :: proc{bind_on_hit_api, bind_on_hit_ctx}

unbind_on_hit_api :: #force_inline proc "c" (api: ^hot.Engine_Hot_API, target: hot.Hot_Entity) {
	if api != nil && api.unbind_on_hit != nil do api.unbind_on_hit(target)
}
unbind_on_hit_ctx :: #force_inline proc(target: hot.Hot_Entity) {
	unbind_on_hit_api(hot.current_api(), target)
}
// Unbinds the `On Hit` physics collision callback on `target`.
unbind_on_hit :: proc{unbind_on_hit_api, unbind_on_hit_ctx}

bind_on_overlap_api :: proc(api: ^hot.Engine_Hot_API, target: hot.Hot_Entity, target_proc: string) {
	if api == nil || api.bind_on_overlap == nil do return
	t_buf: [128]byte
	api.bind_on_overlap(target, hot.to_cstr_temp(target_proc, t_buf[:], api))
}
bind_on_overlap_ctx :: proc(target: hot.Hot_Entity, target_proc: string) {
	bind_on_overlap_api(hot.current_api(), target, target_proc)
}
// Binds a trigger volume overlap enter/exit callback proc by name on `target` entity.
bind_on_overlap :: proc{bind_on_overlap_api, bind_on_overlap_ctx}

unbind_on_overlap_api :: #force_inline proc "c" (api: ^hot.Engine_Hot_API, target: hot.Hot_Entity) {
	if api != nil && api.unbind_on_overlap != nil do api.unbind_on_overlap(target)
}
unbind_on_overlap_ctx :: #force_inline proc(target: hot.Hot_Entity) {
	unbind_on_overlap_api(hot.current_api(), target)
}
// Unbinds the trigger overlap callback on `target`.
unbind_on_overlap :: proc{unbind_on_overlap_api, unbind_on_overlap_ctx}

// =============================================================================
// ZERO-OVERHEAD RIGIDBODY AXIS LOCKS (1-Byte `bit_set` — Masks InvMass/InvInertia)
// =============================================================================

Axis_Lock :: enum u8 {
	Pos_X = 0,
	Pos_Y = 1,
	Pos_Z = 2,
	Rot_X = 3,
	Rot_Y = 4,
	Rot_Z = 5,
}
Axis_Locks :: bit_set[Axis_Lock; u8]

LOCKS_UPRIGHT_CAPSULE :: Axis_Locks{.Rot_X, .Rot_Z}
LOCKS_NO_ROTATION     :: Axis_Locks{.Rot_X, .Rot_Y, .Rot_Z}
LOCKS_2D_XY_PLANE     :: Axis_Locks{.Pos_Z, .Rot_X, .Rot_Y}

set_axis_locks_api :: #force_inline proc "c" (api: ^hot.Engine_Hot_API, target: hot.Hot_Entity, locks: Axis_Locks) {
	if api != nil && api.physics_set_axis_locks != nil {
		api.physics_set_axis_locks(target, transmute(u8)locks)
	}
}
set_axis_locks_ctx :: #force_inline proc(target: hot.Hot_Entity, locks: Axis_Locks) {
	set_axis_locks_api(hot.current_api(), target, locks)
}
// Locks or unlocks linear/angular axes on `target`'s `Rigidbody` with zero solver overhead (e.g. `phys.LOCKS_UPRIGHT_CAPSULE` for capsules, `{}` for rolling balls).
set_axis_locks :: proc{set_axis_locks_api, set_axis_locks_ctx}

get_axis_locks_api :: #force_inline proc "c" (api: ^hot.Engine_Hot_API, target: hot.Hot_Entity) -> Axis_Locks {
	if api == nil || api.physics_get_axis_locks == nil do return {}
	return transmute(Axis_Locks)api.physics_get_axis_locks(target)
}
get_axis_locks_ctx :: #force_inline proc(target: hot.Hot_Entity) -> Axis_Locks {
	return get_axis_locks_api(hot.current_api(), target)
}
// Reads the currently active `Axis_Locks` bit_set from `target`'s `Rigidbody`.
get_axis_locks :: proc{get_axis_locks_api, get_axis_locks_ctx}
