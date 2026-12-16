package physics3d

// =============================================================================
// COMPOSABLE MOVEMENT PRIMITIVES HOST BRIDGE (`movement_primitives.odin`)
// =============================================================================
// Wires `physics_sdf` accelerated sweep/depenetration primitives, `Rigidbody`
// force/torque/velocity operations, and 3D `GravityField` sampling into both
// native `physics3d` Odin callers AND `Engine_Hot_API` V22 / Blueprint Studio.

import sdf "haati:packages/physics_sdf"
import "haati:engine"
import hot "haati:engine/hot_api"

@(private = "file")
_to_sdf_move_shape :: #force_inline proc(sh: hot.Move_Shape) -> sdf.SDF_Move_Shape {
	return sdf.SDF_Move_Shape{
		kind         = sdf.SDF_Move_Shape_Kind(sh.kind),
		radius       = sh.radius,
		half_height  = sh.half_height,
		half_extents = sh.half_extents,
		up_axis      = sh.up_axis,
		skin_width   = sh.skin_width,
	}
}

@(private = "file")
_to_hot_surface_contact :: #force_inline proc(c: sdf.SDF_Surface_Contact) -> hot.Surface_Contact {
	if !c.hit do return {}
	ho := engine.Handle(c.owner)
	tag := c.owner != {} ? engine.entity_resolve_surface_tag(c.owner) : engine.GAMEPLAY_TAG_NONE
	return hot.Surface_Contact{
		hit          = true,
		walkable     = c.walkable,
		entity       = hot.Hot_Entity{index = u32(ho.index), generation = u16(ho.generation)},
		point        = c.point,
		normal       = c.normal,
		distance     = c.distance,
		surface_tag  = tag,
		body_lin_vel = c.body_lin_vel,
	}
}

@(private = "file")
_move_owner_filter :: proc(b: ^sdf.SDF_Body, user: rawptr) -> bool {
	if user == nil do return true
	ign := (cast(^engine.Transform_Handle)user)^
	if ign != {} && b.owner == ign do return false
	return true
}

@(private = "file")
_ensure_world_if_needed :: proc(w: ^engine.World) {
	// Fast path: never acquire an exclusive write lock inside `_ensure_world` when already ready,
	// avoiding shared->exclusive self-deadlock for callers holding `physics_read_lock()` and
	// avoiding writer serialization on concurrent read queries.
	if !_state.world_ready || _state.world == nil {
		_ensure_world(w)
	}
}

@(private = "file")
_resolve_rb_body_id :: proc(target: engine.Transform_Handle) -> (u32, bool) {
	if target == {} do return sdf.SDF_INVALID_BODY, false
	w := engine.ctx_world()
	if w == nil || !engine.pool_valid(&w.transforms, engine.Handle(target)) do return sdf.SDF_INVALID_BODY, false
	_ensure_world_if_needed(w)
	if !_state.world_ready || _state.world == nil do return sdf.SDF_INVALID_BODY, false
	_, rb := engine.transform_get_comp(target, Rigidbody)
	if rb == nil || !is_body_valid(rb.body) do return sdf.SDF_INVALID_BODY, false
	return body_id_to_sdf(rb.body), true
}

// Pushes a movement shape out of overlapping solid world SDF colliders.
physics_move_depenetrate :: proc(
	ignore_owner: engine.Transform_Handle,
	pos:          [3]f32,
	shape:        hot.Move_Shape,
	mask:         u32 = u32(MASK_SOLID_MOVEMENT),
	iters:        i32 = 4,
) -> (resolved_pos: [3]f32, was_penetrating: bool) {
	w := engine.ctx_world()
	_ensure_world_if_needed(w)
	rlock := physics_read_lock()
	defer physics_read_unlock(rlock)
	if !_state.world_ready || _state.world == nil do return pos, false
	ign := ignore_owner
	m := sdf.Collision_Mask(mask) if mask != 0 else sdf.MASK_SOLID_MOVEMENT
	return sdf.sdf_depenetrate_shape(_state.world, pos, _to_sdf_move_shape(shape), m, sdf.SDF_INVALID_BODY, _move_owner_filter, &ign, iters)
}

// Sweeps a movement shape along `dir` to probe ground/wall/ceiling contact (including moving-platform velocity & surface tag).
physics_move_probe_surface :: proc(
	ignore_owner:  engine.Transform_Handle,
	pos:           [3]f32,
	shape:         hot.Move_Shape,
	dir:           [3]f32,
	max_dist:      f32 = 0.08,
	max_slope_deg: f32 = 45.0,
	mask:          u32 = u32(MASK_SOLID_MOVEMENT),
) -> hot.Surface_Contact {
	w := engine.ctx_world()
	_ensure_world_if_needed(w)
	rlock := physics_read_lock()
	defer physics_read_unlock(rlock)
	if !_state.world_ready || _state.world == nil do return {}
	ign := ignore_owner
	m := sdf.Collision_Mask(mask) if mask != 0 else sdf.MASK_SOLID_MOVEMENT
	c := sdf.sdf_probe_surface(_state.world, pos, _to_sdf_move_shape(shape), dir, max_dist, max_slope_deg, m, sdf.SDF_INVALID_BODY, _move_owner_filter, &ign)
	return _to_hot_surface_contact(c)
}

// Unified 3D swept collide-and-slide with dual-plane corner crease solving & optional dynamic rigidbody pushing.
physics_move_collide_and_slide :: proc(
	ignore_owner: engine.Transform_Handle,
	pos, vel:     [3]f32,
	shape:        hot.Move_Shape,
	cfg:          hot.Slide_Config,
	dt:           f32,
) -> hot.Slide_Result {
	w := engine.ctx_world()
	_ensure_world_if_needed(w)
	scfg := sdf.SDF_Slide_Config{
		max_bounces     = cfg.max_bounces,
		max_slope_deg   = cfg.max_slope_deg,
		push_impulse    = cfg.push_impulse,
		mask            = sdf.Collision_Mask(cfg.channel_mask) if cfg.channel_mask != 0 else sdf.MASK_SOLID_MOVEMENT,
		lock_up_on_wall = cfg.lock_up_on_wall,
	}
	ign := ignore_owner
	sres: sdf.SDF_Slide_Result
	if scfg.push_impulse > 0 {
		wlock := physics_write_lock()
		if !_state.world_ready || _state.world == nil {
			physics_write_unlock(wlock)
			return hot.Slide_Result{new_pos = pos + vel * max(dt, f32(0.0)), new_vel = vel}
		}
		sres = sdf.sdf_collide_and_slide(_state.world, pos, vel, _to_sdf_move_shape(shape), scfg, dt, sdf.SDF_INVALID_BODY, _move_owner_filter, &ign)
		physics_write_unlock(wlock)
	} else {
		rlock := physics_read_lock()
		if !_state.world_ready || _state.world == nil {
			physics_read_unlock(rlock)
			return hot.Slide_Result{new_pos = pos + vel * max(dt, f32(0.0)), new_vel = vel}
		}
		sres = sdf.sdf_collide_and_slide(_state.world, pos, vel, _to_sdf_move_shape(shape), scfg, dt, sdf.SDF_INVALID_BODY, _move_owner_filter, &ign)
		physics_read_unlock(rlock)
	}
	return hot.Slide_Result{
		new_pos     = sres.new_pos,
		new_vel     = sres.new_vel,
		hit_count   = sres.hit_count,
		hit_wall    = sres.hit_wall,
		hit_ceiling = sres.hit_ceiling,
		hit_floor   = sres.hit_floor,
		primary_hit = _to_hot_surface_contact(sres.primary_hit),
	}
}

// Progressive ceiling-safe stair step-up along `shape.up_axis`.
physics_move_try_step_up :: proc(
	ignore_owner:  engine.Transform_Handle,
	pos, delta:    [3]f32,
	shape:         hot.Move_Shape,
	max_step:      f32 = 0.35,
	max_slope_deg: f32 = 45.0,
	mask:          u32 = u32(MASK_SOLID_MOVEMENT),
) -> (new_pos: [3]f32, stepped: bool) {
	w := engine.ctx_world()
	_ensure_world_if_needed(w)
	rlock := physics_read_lock()
	defer physics_read_unlock(rlock)
	if !_state.world_ready || _state.world == nil do return pos, false
	ign := ignore_owner
	m := sdf.Collision_Mask(mask) if mask != 0 else sdf.MASK_SOLID_MOVEMENT
	return sdf.sdf_try_step_up(_state.world, pos, delta, _to_sdf_move_shape(shape), max_step, max_slope_deg, m, sdf.SDF_INVALID_BODY, _move_owner_filter, &ign)
}

// Exact single-skin floor-snap onto descending slopes or stairs.
physics_move_stick_to_surface :: proc(
	ignore_owner:  engine.Transform_Handle,
	pos:           [3]f32,
	shape:         hot.Move_Shape,
	snap_dist:     f32 = 0.35,
	max_slope_deg: f32 = 45.0,
	mask:          u32 = u32(MASK_SOLID_MOVEMENT),
) -> (new_pos: [3]f32, contact: hot.Surface_Contact) {
	w := engine.ctx_world()
	_ensure_world_if_needed(w)
	rlock := physics_read_lock()
	defer physics_read_unlock(rlock)
	if !_state.world_ready || _state.world == nil do return pos, {}
	ign := ignore_owner
	m := sdf.Collision_Mask(mask) if mask != 0 else sdf.MASK_SOLID_MOVEMENT
	np, sc := sdf.sdf_stick_to_surface(_state.world, pos, _to_sdf_move_shape(shape), snap_dist, max_slope_deg, m, sdf.SDF_INVALID_BODY, _move_owner_filter, &ign)
	return np, _to_hot_surface_contact(sc)
}

physics_get_body_velocity :: proc(target: engine.Transform_Handle) -> (lin_vel, ang_vel: [3]f32, ok: bool) {
	sid, valid := _resolve_rb_body_id(target)
	if !valid do return {}, {}, false
	rlock := physics_read_lock()
	defer physics_read_unlock(rlock)
	if !_state.world_ready || _state.world == nil do return {}, {}, false
	return sdf.sdf_body_get_velocity(_state.world, sid)
}

physics_set_body_velocity :: proc(target: engine.Transform_Handle, lin_vel, ang_vel: [3]f32) {
	sid, valid := _resolve_rb_body_id(target)
	if !valid do return
	wlock := physics_write_lock()
	defer physics_write_unlock(wlock)
	if !_state.world_ready || _state.world == nil do return
	sdf.sdf_body_set_velocity(_state.world, sid, lin_vel, ang_vel)
}

physics_add_body_force_at_point :: proc(target: engine.Transform_Handle, force, world_point: [3]f32, dt: f32) {
	if dt <= 0.0 do return
	sid, valid := _resolve_rb_body_id(target)
	if !valid do return
	wlock := physics_write_lock()
	defer physics_write_unlock(wlock)
	if !_state.world_ready || _state.world == nil do return
	sdf.sdf_body_add_force_at_point(_state.world, sid, force, world_point, dt)
}

physics_add_body_torque :: proc(target: engine.Transform_Handle, torque: [3]f32, dt: f32) {
	if dt <= 0.0 do return
	sid, valid := _resolve_rb_body_id(target)
	if !valid do return
	wlock := physics_write_lock()
	defer physics_write_unlock(wlock)
	if !_state.world_ready || _state.world == nil do return
	sdf.sdf_body_add_torque(_state.world, sid, torque, dt)
}

physics_sample_gravity_world :: proc(world_pos: [3]f32) -> (gravity: [3]f32, overridden: bool) {
	return physics_sample_gravity_at(engine.ctx_world(), world_pos, for_rigidbody = true, for_character = true)
}
