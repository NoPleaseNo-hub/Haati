package physics3d

import "base:runtime"
import "core:math/linalg"
import sdf "haati:packages/physics_sdf"
import "haati:engine"
import hot "haati:engine/hot_api"

@(init)
_install_physics_vs_bridge :: proc "contextless" () {
	context = runtime.default_context()
	engine.visual_script_install_physics_bridge(engine.Visual_Script_Physics_Bridge{
		raycast_masked      = _vs_raycast_masked,
		line_of_sight       = _vs_line_of_sight,
		raycast_all         = _vs_raycast_all,
		sphere_cast         = _vs_sphere_cast,
		capsule_cast        = _vs_capsule_cast,
		overlap_sphere      = _vs_overlap_sphere,
		overlap_sphere_all  = _vs_overlap_sphere_all,
		add_impulse         = _vs_add_impulse,
		poll_triggers       = _vs_poll_triggers,
		poll_hits           = _vs_poll_hits,
		poll_overlaps       = _vs_poll_overlaps,
		move_depenetrate    = physics_move_depenetrate,
		move_probe_surface  = physics_move_probe_surface,
		move_collide_slide  = physics_move_collide_and_slide,
		move_try_step_up    = physics_move_try_step_up,
		move_stick_surface  = physics_move_stick_to_surface,
		get_velocity        = physics_get_body_velocity,
		set_velocity        = physics_set_body_velocity,
		add_force_at_point  = physics_add_body_force_at_point,
		add_torque          = physics_add_body_torque,
		sample_gravity      = physics_sample_gravity_world,
		set_axis_locks      = _vs_set_axis_locks,
		get_axis_locks      = _vs_get_axis_locks,
	})
}

_vs_raycast_masked :: proc(
	origin, dir:  [3]f32,
	max_dist:     f32,
	mask:         u32,
	ignore_owner: engine.Transform_Handle,
) -> (out: hot.Hot_Raycast_Hit, ok: bool) {
	m := mask != 0 ? Collision_Mask(mask) : MASK_WEAPON_TRACE
	h, hit_ok := raycast_masked(origin, dir, max_dist, m, ignore_owner)
	if !hit_ok do return {}, false
	ho := engine.Handle(h.owner)
	return hot.Hot_Raycast_Hit{
		hit      = true,
		channel  = u8(h.channel),
		entity   = hot.Hot_Entity{index = u32(ho.index), generation = u16(ho.generation)},
		position = h.position,
		normal   = h.normal,
		distance = h.distance,
		fraction = h.fraction,
	}, true
}

_vs_line_of_sight :: proc(
	from, to:     [3]f32,
	mask:         u32,
	ignore_owner: engine.Transform_Handle,
) -> bool {
	m := mask != 0 ? Collision_Mask(mask) : MASK_VISION_LOS
	return raycast_line_of_sight(from, to, m, ignore_owner)
}

_vs_raycast_all :: proc(
	origin, dir:  [3]f32,
	max_dist:     f32,
	mask:         u32,
	ignore_owner: engine.Transform_Handle,
	out:          []hot.Hot_Raycast_Hit,
) -> int {
	if len(out) == 0 do return 0
	m := mask != 0 ? Collision_Mask(mask) : MASK_WEAPON_TRACE
	stack_tmp: [64]Raycast_Hit
	buf: []Raycast_Hit = stack_tmp[:len(out)] if len(out) <= len(stack_tmp) else make([]Raycast_Hit, min(len(out), 1024), context.temp_allocator)
	n := raycast_all_masked(origin, dir, max_dist, m, ignore_owner, buf)
	for i in 0 ..< n {
		h := buf[i]
		ho := engine.Handle(h.owner)
		out[i] = hot.Hot_Raycast_Hit{
			hit      = true,
			channel  = u8(h.channel),
			entity   = hot.Hot_Entity{index = u32(ho.index), generation = u16(ho.generation)},
			position = h.position,
			normal   = h.normal,
			distance = h.distance,
			fraction = h.fraction,
		}
	}
	return n
}

_vs_sphere_cast :: proc(
	origin, dir:  [3]f32,
	radius:       f32,
	max_dist:     f32,
	mask:         u32,
	ignore_owner: engine.Transform_Handle,
) -> (out: hot.Hot_Raycast_Hit, ok: bool) {
	m := mask != 0 ? Collision_Mask(mask) : MASK_WEAPON_TRACE
	h, hit_ok := sphere_cast_masked(origin, dir, radius, max_dist, m, ignore_owner)
	if !hit_ok do return {}, false
	ho := engine.Handle(h.owner)
	return hot.Hot_Raycast_Hit{
		hit      = true,
		channel  = u8(h.channel),
		entity   = hot.Hot_Entity{index = u32(ho.index), generation = u16(ho.generation)},
		position = h.position,
		normal   = h.normal,
		distance = h.distance,
		fraction = h.fraction,
	}, true
}

_vs_capsule_cast :: proc(
	p0, p1:       [3]f32,
	radius:       f32,
	dir:          [3]f32,
	max_dist:     f32,
	mask:         u32,
	ignore_owner: engine.Transform_Handle,
) -> (out: hot.Hot_Raycast_Hit, ok: bool) {
	m := mask != 0 ? Collision_Mask(mask) : MASK_WEAPON_TRACE
	h, hit_ok := capsule_cast_masked(p0, p1, radius, dir, max_dist, m, ignore_owner)
	if !hit_ok do return {}, false
	ho := engine.Handle(h.owner)
	return hot.Hot_Raycast_Hit{
		hit      = true,
		channel  = u8(h.channel),
		entity   = hot.Hot_Entity{index = u32(ho.index), generation = u16(ho.generation)},
		position = h.position,
		normal   = h.normal,
		distance = h.distance,
		fraction = h.fraction,
	}, true
}

_vs_check_overlap_candidate :: proc(
	w:          ^engine.World,
	owner:      engine.Transform_Handle,
	ignore:     engine.Transform_Handle,
	channel:    Collision_Channel,
	mask:       u32,
	local_off:  [3]f32,
	bound_r:    f32,
	center:     [3]f32,
	radius:     f32,
	seen:       ^map[u64]bool,
	best_d:     ^f32,
	best_owner: ^engine.Transform_Handle,
	count:      ^i32,
) {
	if owner == {} || owner == ignore do return
	oh := engine.Handle(owner)
	if !engine.pool_valid(&w.transforms, oh) do return
	bit := u32(1) << u32(channel)
	if mask != 0 && (mask & bit) == 0 do return
	ek := (u64(oh.index) << 32) | u64(oh.generation)
	if seen^[ek] do return

	tw := engine.transform_world(owner)
	pos := tw.position + local_off
	d := linalg.distance(center, pos) - max(bound_r, 0.0)
	if d <= radius {
		seen^[ek] = true
		count^ += 1
		if d < best_d^ {
			best_d^ = d
			best_owner^ = owner
		}
	}
}

_vs_overlap_sphere :: proc(
	center:       [3]f32,
	radius:       f32,
	mask:         u32,
	ignore_owner: engine.Transform_Handle,
) -> (count: i32, closest: engine.Transform_Handle) {
	w := engine.ctx_world()
	if w == nil || radius <= 0 do return 0, {}

	// Primary path: query the live SDF_World directly (handles CSG volumes, OBBs, capsules,
	// cylinders, mesh colliders, triggers, and compounds accurately with zero heap allocs).
	if _state.world_ready && _state.world != nil {
		hits: [64]engine.Transform_Handle
		eff_mask := Collision_Mask(mask) if mask != 0 else MASK_ALL
		n := physics_overlap_sphere_all(center, radius, eff_mask, ignore_owner, hits[:], true)
		best_d2 := f32(1e30)
		for i in 0 ..< n {
			h := hits[i]
			tw := engine.transform_world(h)
			d2 := linalg.length2(tw.position - center)
			if d2 < best_d2 {
				best_d2 = d2
				closest = h
			}
		}
		return i32(n), closest
	}

	seen := make(map[u64]bool, 16, context.temp_allocator)
	best_d := f32(1e30)

	if spool := sphere_colliders(w); spool != nil {
		it := engine.pool_iterator(spool)
		for sc, _ in engine.pool_next(&it) {
			if !sc.enabled do continue
			_vs_check_overlap_candidate(w, sc.owner, ignore_owner, sc.channel, mask, sc.center, sc.radius, center, radius, &seen, &best_d, &closest, &count)
		}
	}
	if bpool := box_colliders(w); bpool != nil {
		it := engine.pool_iterator(bpool)
		for bc, _ in engine.pool_next(&it) {
			if !bc.enabled do continue
			br := 0.5 * linalg.length(bc.size)
			_vs_check_overlap_candidate(w, bc.owner, ignore_owner, bc.channel, mask, bc.center, br, center, radius, &seen, &best_d, &closest, &count)
		}
	}
	if cpool := capsule_colliders(w); cpool != nil {
		it := engine.pool_iterator(cpool)
		for cc, _ in engine.pool_next(&it) {
			if !cc.enabled do continue
			br := max(cc.radius, cc.height * 0.5)
			_vs_check_overlap_candidate(w, cc.owner, ignore_owner, cc.channel, mask, cc.center, br, center, radius, &seen, &best_d, &closest, &count)
		}
	}
	if rpool := rigidbodies(w); rpool != nil {
		it := engine.pool_iterator(rpool)
		for rb, _ in engine.pool_next(&it) {
			if !rb.enabled do continue
			_vs_check_overlap_candidate(w, rb.owner, ignore_owner, rb.channel, mask, {}, 0.0, center, radius, &seen, &best_d, &closest, &count)
		}
	}
	return count, closest
}

_vs_overlap_sphere_all :: proc(
	center:       [3]f32,
	radius:       f32,
	mask:         u32,
	ignore_owner: engine.Transform_Handle,
	out:          []engine.Transform_Handle,
) -> int {
	if radius <= 0.0 || len(out) == 0 do return 0
	eff_mask := Collision_Mask(mask) if mask != 0 else MASK_ALL
	return physics_overlap_sphere_all(center, radius, eff_mask, ignore_owner, out, true)
}

_vs_poll_hits :: proc(allocator: runtime.Allocator) -> []engine.Visual_Script_Hit_Event {
	hits := physics_hit_events()
	if len(hits) == 0 do return nil
	out := make([]engine.Visual_Script_Hit_Event, len(hits), allocator)
	for h, i in hits {
		out[i] = engine.Visual_Script_Hit_Event{
			a            = h.a,
			b            = h.b,
			point        = h.point,
			normal       = h.normal,
			rel_velocity = h.rel_velocity,
			impulse      = h.impulse,
			penetration  = h.penetration,
			channel_a    = u8(h.channel_a),
			channel_b    = u8(h.channel_b),
		}
	}
	return out
}

_vs_poll_overlaps :: proc(allocator: runtime.Allocator) -> []engine.Visual_Script_Overlap_Event {
	ovs := physics_overlap_events()
	if len(ovs) == 0 do return nil
	out := make([]engine.Visual_Script_Overlap_Event, len(ovs), allocator)
	for o, i in ovs {
		out[i] = engine.Visual_Script_Overlap_Event{
			trigger = o.trigger,
			other   = o.other,
			entered = o.entered,
			point   = o.point,
			normal  = o.normal,
		}
	}
	return out
}

_vs_add_impulse :: proc(target: engine.Transform_Handle, impulse: [3]f32, is_velocity_change: bool) {
	_, rb, ok := engine.vs_resolve_entity_comp(engine.Handle(target), Rigidbody)
	if !ok do return

	if is_velocity_change {
		rb_set_velocity(rb, rb_get_velocity(rb) + impulse, rb.true_angular_vel)
		return
	}
	wlock := physics_write_lock()
	if _state.world_ready && _state.world != nil && is_body_valid(rb.body) && !rb.frozen_by_time_scale {
		sdf.sdf_body_add_impulse(_state.world, body_id_to_sdf(rb.body), impulse)
		rb.true_linear_vel = rb_get_velocity(rb)
		physics_write_unlock(wlock)
	} else {
		physics_write_unlock(wlock)
		rb.true_linear_vel += impulse
	}
}

_vs_poll_triggers :: proc(allocator: runtime.Allocator) -> []engine.Visual_Script_Trigger_Hit {
	sb := sensor_begin_events()
	cb := contact_begin_events()
	total := len(sb) + len(cb)
	if total == 0 do return nil

	out := make([dynamic]engine.Visual_Script_Trigger_Hit, 0, total * 2, allocator)
	for c in sb {
		if c.a != {} && c.b != {} {
			append(&out, engine.Visual_Script_Trigger_Hit{self_entity = c.a, other_entity = c.b})
			if c.a != c.b {
				append(&out, engine.Visual_Script_Trigger_Hit{self_entity = c.b, other_entity = c.a})
			}
		}
	}
	for c in cb {
		if c.a != {} && c.b != {} {
			append(&out, engine.Visual_Script_Trigger_Hit{self_entity = c.a, other_entity = c.b})
			if c.a != c.b {
				append(&out, engine.Visual_Script_Trigger_Hit{self_entity = c.b, other_entity = c.a})
			}
		}
	}
	return out[:]
}

_vs_set_axis_locks :: proc(target: engine.Transform_Handle, lock_bits: u8) {
	_, rb, ok := engine.vs_resolve_entity_comp(engine.Handle(target), Rigidbody)
	if !ok do return
	rb.freeze_position = {
		(lock_bits & (1 << 0)) != 0,
		(lock_bits & (1 << 1)) != 0,
		(lock_bits & (1 << 2)) != 0,
	}
	rb.freeze_rotation = {
		(lock_bits & (1 << 3)) != 0,
		(lock_bits & (1 << 4)) != 0,
		(lock_bits & (1 << 5)) != 0,
	}
	if _state.world_ready && _state.world != nil && is_body_valid(rb.body) {
		wlock := physics_write_lock()
		sdf.sdf_body_set_dof_locks(_state.world, body_id_to_sdf(rb.body), rb.freeze_position, rb.freeze_rotation)
		physics_write_unlock(wlock)
	}
}

_vs_get_axis_locks :: proc(target: engine.Transform_Handle) -> u8 {
	_, rb, ok := engine.vs_resolve_entity_comp(engine.Handle(target), Rigidbody)
	if !ok do return 0
	bits: u8
	if rb.freeze_position.x do bits |= (1 << 0)
	if rb.freeze_position.y do bits |= (1 << 1)
	if rb.freeze_position.z do bits |= (1 << 2)
	if rb.freeze_rotation.x do bits |= (1 << 3)
	if rb.freeze_rotation.y do bits |= (1 << 4)
	if rb.freeze_rotation.z do bits |= (1 << 5)
	return bits
}
