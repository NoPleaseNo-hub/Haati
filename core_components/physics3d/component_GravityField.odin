package physics3d

// =============================================================================
// CUSTOM GRAVITY FIELD — DIRECTIONAL, RADIAL ATTRACTOR & GRAVITY SCALE ZONES
// =============================================================================
// Supports per-zone or infinite-global custom gravity:
// - Directional: planet-wall/ceiling gravity (`direction * strength`) in local or world space
// - Radial_Attractor: planetoid/black-hole point gravity (+ pull, - repulsor) with falloff
// - Scale_Only: scales the active world gravity (`gravity * gravity_scale`, e.g. 0.0 zero-G, 2.0 heavy)

import "core:math/linalg"
import sdf "haati:packages/physics_sdf"
import "haati:engine"

Gravity_Field_Mode :: enum u8 {
	Directional      = 0,
	Radial_Attractor = 1,
	Scale_Only       = 2,
}

Gravity_Field_Shape :: enum u8 {
	Box_Or_Collider = 0, // Uses attached Box/Sphere/CapsuleCollider if present, else `box_size`
	Sphere_Radius   = 1, // Uses `sphere_radius` around volume center
	Global_Infinite = 2, // Applies everywhere in the world (subject to priority)
}

Gravity_Field_Falloff :: enum u8 {
	Constant       = 0,
	Linear         = 1,
	Inverse_Square = 2,
}

@(component={menu="Physics/GravityField"})
@(typ_guid={guid = "a8c4e1b2-7d3f-4e9a-b512-6f8c0d9e3a41"})
GravityField :: struct {
	using base:             engine.CompData,
	direction:              [3]f32,
	box_size:               [3]f32,
	center_offset:          [3]f32,
	priority:               i32,
	strength:               f32 `decor:range(-200, 200)`,
	gravity_scale:          f32 `decor:range(-10, 10)`,
	sphere_radius:          f32 `decor:min(0.05)`,
	min_falloff_distance:   f32 `decor:min(0.05)`,
	mode:                   Gravity_Field_Mode,
	shape_mode:             Gravity_Field_Shape,
	falloff_mode:           Gravity_Field_Falloff,
	override_world_gravity: bool,
	local_space_direction:  bool,
	affect_rigidbodies:     bool,
	affect_characters:      bool,
	affect_particles:       bool,
}

reset_GravityField :: proc(gf: ^GravityField) {
	cleanup_GravityField(gf)
	gf.mode                   = .Directional
	gf.shape_mode             = .Box_Or_Collider
	gf.falloff_mode           = .Constant
	gf.priority               = 0
	gf.override_world_gravity = true
	gf.local_space_direction  = true
	gf.direction              = {0, -1, 0}
	gf.strength               = 9.81
	gf.gravity_scale          = 0.25
	gf.box_size               = {8.0, 6.0, 8.0}
	gf.center_offset          = {0, 0, 0}
	gf.sphere_radius          = 5.0
	gf.min_falloff_distance   = 1.0
	gf.affect_rigidbodies     = true
	gf.affect_characters      = true
	gf.affect_particles       = true
}

cleanup_GravityField :: proc(gf: ^GravityField) {
	if gf == nil do return
	engine.comp_zero(gf)
}

on_destroy_GravityField :: proc(gf: ^GravityField) {
	cleanup_GravityField(gf)
}

// Tests whether `world_pt` lies inside `gf` and returns the world-space center + max radius.
gravity_field_contains_point :: proc(
	w:        ^engine.World,
	gf:       ^GravityField,
	world_pt: [3]f32,
) -> (inside: bool, center_world: [3]f32, max_radius: f32) {
	if w == nil || gf == nil || gf.owner == {} || !engine.pool_valid(&w.transforms, engine.Handle(gf.owner)) {
		return false, {}, 1.0
	}
	t := engine.pool_get(&w.transforms, engine.Handle(gf.owner))
	if t == nil || !engine.transform_active_in_hierarchy(gf.owner) do return false, {}, 1.0

	tw := engine.transform_world(gf.owner)
	s  := [3]f32{max(abs(tw.scale.x), 1e-4), max(abs(tw.scale.y), 1e-4), max(abs(tw.scale.z), 1e-4)}
	wq := _world_quat(tw.rotation)
	center_world = tw.position + linalg.quaternion128_mul_vector3(wq, gf.center_offset * s)

	if gf.shape_mode == .Global_Infinite {
		return true, center_world, 1e6
	}

	inv_q := linalg.quaternion_inverse(wq)
	local_pt := linalg.quaternion128_mul_vector3(inv_q, world_pt - tw.position)

	if gf.shape_mode == .Sphere_Radius {
		center := gf.center_offset * s
		r := max(gf.sphere_radius * max(s.x, max(s.y, s.z)), 0.05)
		center_world = tw.position + linalg.quaternion128_mul_vector3(wq, center)
		return linalg.length2(local_pt - center) <= r * r, center_world, r
	}

	if owned, idx := engine.transform_find_comp(t, .BoxCollider); idx >= 0 {
		if pool := box_colliders(w); pool != nil {
			if c := engine.pool_get(pool, owned.handle); c != nil && c.enabled {
				size, center := box_scaled(c, s)
				half := size * 0.5
				p_rel := local_pt - center
				if c.rotation != {} && c.rotation != {0, 0, 0, 1} {
					p_rel = linalg.quaternion128_mul_vector3(linalg.quaternion_inverse(_world_quat(c.rotation)), p_rel)
				}
				center_world = tw.position + linalg.quaternion128_mul_vector3(wq, center)
				return abs(p_rel.x) <= half.x && abs(p_rel.y) <= half.y && abs(p_rel.z) <= half.z, center_world, linalg.length(half)
			}
		}
	}

	if owned, idx := engine.transform_find_comp(t, .SphereCollider); idx >= 0 {
		if pool := sphere_colliders(w); pool != nil {
			if c := engine.pool_get(pool, owned.handle); c != nil && c.enabled {
				radius, center := sphere_scaled(c, s)
				center_world = tw.position + linalg.quaternion128_mul_vector3(wq, center)
				return linalg.length2(local_pt - center) <= radius * radius, center_world, radius
			}
		}
	}

	if owned, idx := engine.transform_find_comp(t, .CapsuleCollider); idx >= 0 {
		if pool := capsule_colliders(w); pool != nil {
			if c := engine.pool_get(pool, owned.handle); c != nil && c.enabled {
				radius, height, center := capsule_scaled(c, s)
				half_seg := max(height * 0.5 - radius, 0.0)
				p_rel := local_pt - center
				if c.rotation != {} && c.rotation != {0, 0, 0, 1} {
					p_rel = linalg.quaternion128_mul_vector3(linalg.quaternion_inverse(_world_quat(c.rotation)), p_rel)
				}
				axis_coord: f32
				switch c.direction {
				case .X_Axis: axis_coord = clamp(p_rel.x, -half_seg, half_seg); p_rel.x -= axis_coord
				case .Y_Axis: axis_coord = clamp(p_rel.y, -half_seg, half_seg); p_rel.y -= axis_coord
				case .Z_Axis: axis_coord = clamp(p_rel.z, -half_seg, half_seg); p_rel.z -= axis_coord
				}
				center_world = tw.position + linalg.quaternion128_mul_vector3(wq, center)
				return linalg.length2(p_rel) <= radius * radius, center_world, max(height * 0.5, radius)
			}
		}
	}

	bsize := [3]f32{
		max(gf.box_size.x, 0.05) * s.x,
		max(gf.box_size.y, 0.05) * s.y,
		max(gf.box_size.z, 0.05) * s.z,
	}
	bhalf   := bsize * 0.5
	bcenter := gf.center_offset * s
	diff    := local_pt - bcenter
	return abs(diff.x) <= bhalf.x && abs(diff.y) <= bhalf.y && abs(diff.z) <= bhalf.z, center_world, linalg.length(bhalf)
}

@(private = "file")
_ensure_gravity_colliders_are_triggers :: proc(w: ^engine.World, gf: ^GravityField) {
	if w == nil || gf == nil || gf.owner == {} do return
	t := engine.pool_get(&w.transforms, engine.Handle(gf.owner))
	if t == nil do return
	if _, rb_idx := engine.transform_find_comp(t, .Rigidbody); rb_idx >= 0 do return

	if owned, idx := engine.transform_find_comp(t, .BoxCollider); idx >= 0 {
		if pool := box_colliders(w); pool != nil {
			if c := engine.pool_get(pool, owned.handle); c != nil && !c.is_trigger {
				c.is_trigger = true
				c.channel    = .Trigger_Sensor
				_destroy_body(&c.static_body)
			}
		}
	}
	if owned, idx := engine.transform_find_comp(t, .SphereCollider); idx >= 0 {
		if pool := sphere_colliders(w); pool != nil {
			if c := engine.pool_get(pool, owned.handle); c != nil && !c.is_trigger {
				c.is_trigger = true
				c.channel    = .Trigger_Sensor
				_destroy_body(&c.static_body)
			}
		}
	}
	if owned, idx := engine.transform_find_comp(t, .CapsuleCollider); idx >= 0 {
		if pool := capsule_colliders(w); pool != nil {
			if c := engine.pool_get(pool, owned.handle); c != nil && !c.is_trigger {
				c.is_trigger = true
				c.channel    = .Trigger_Sensor
				_destroy_body(&c.static_body)
			}
		}
	}
}

@(private = "file")
_eval_gravity_field_vector :: proc(
	gf:           ^GravityField,
	base_grav:    [3]f32,
	world_pt:     [3]f32,
	center_world: [3]f32,
	max_radius:   f32,
) -> [3]f32 {
	switch gf.mode {
	case .Directional:
		d := linalg.normalize0(gf.direction)
		if linalg.length2(d) < 1e-6 do d = {0, -1, 0}
		if gf.local_space_direction && gf.owner != {} {
			tw := engine.transform_world(gf.owner)
			d = linalg.normalize0(linalg.quaternion128_mul_vector3(_world_quat(tw.rotation), d))
		}
		return d * gf.strength
	case .Radial_Attractor:
		to_c := center_world - world_pt
		dist := linalg.length(to_c)
		if dist < 1e-5 do return {}
		dir := to_c / dist
		att := f32(1.0)
		switch gf.falloff_mode {
		case .Constant:
			att = 1.0
		case .Linear:
			att = clamp(1.0 - dist / max(max_radius, 0.05), 0.0, 1.0)
		case .Inverse_Square:
			min_d := max(gf.min_falloff_distance, 0.05)
			att = (min_d * min_d) / max(dist * dist, min_d * min_d)
		}
		return dir * (gf.strength * att)
	case .Scale_Only:
		return base_grav * gf.gravity_scale
	}
	return base_grav
}

// Samples effective world gravity at `world_pt`, resolving highest-priority override fields
// plus additive non-override `GravityField`s. Returns `has_override = true` when at least one
// active matching field affects `world_pt`.
physics_sample_gravity_at :: proc(
	w:             ^engine.World,
	world_pt:      [3]f32,
	for_rigidbody: bool = true,
	for_character: bool = false,
) -> (gravity: [3]f32, has_override: bool) {
	base_g := _state.gravity if _state.gravity_initialized else GRAVITY_DEFAULT
	if w == nil do return base_g, false

	gf_pool := gravity_fields(w)
	if gf_pool == nil do return base_g, false

	has_prio_override := false
	best_prio := min(i32)
	override_vec: [3]f32
	additive_vec: [3]f32
	any_additive := false

	it := engine.pool_iterator(gf_pool)
	for gf, _ in engine.pool_next(&it) {
		if !gf.enabled do continue
		if for_rigidbody && !gf.affect_rigidbodies do continue
		if for_character && !gf.affect_characters do continue
		if !for_rigidbody && !for_character && !gf.affect_particles do continue

		inside, c_w, max_r := gravity_field_contains_point(w, gf, world_pt)
		if !inside do continue

		vec := _eval_gravity_field_vector(gf, base_g, world_pt, c_w, max_r)
		if gf.override_world_gravity {
			if !has_prio_override || gf.priority >= best_prio {
				has_prio_override = true
				best_prio = gf.priority
				override_vec = vec
			}
		} else {
			additive_vec += vec
			any_additive = true
		}
	}

	if !has_prio_override && !any_additive {
		return base_g, false
	}
	result := override_vec if has_prio_override else base_g
	if any_additive {
		result += additive_vec
	}
	return result, true
}

// Updates per-body `custom_gravity` on active dynamic Rigidbodies overlapping any `GravityField`.
gravity_fields_step :: proc(w: ^engine.World) {
	if w == nil || !_state.world_ready || _state.world == nil do return
	sw := _state.world

	gf_pool := gravity_fields(w)
	if gf_pool != nil {
		it_g := engine.pool_iterator(gf_pool)
		for gf, _ in engine.pool_next(&it_g) {
			if gf.enabled do _ensure_gravity_colliders_are_triggers(w, gf)
		}
	}

	rbs := rigidbodies(w)
	if rbs == nil do return
	it_r := engine.pool_iterator(rbs)
	for rb, _ in engine.pool_next(&it_r) {
		if rb.is_kinematic || !rb.enabled || !is_body_valid(rb.body) do continue
		sid := body_id_to_sdf(rb.body)
		if !sdf.sdf_body_is_valid(sw, sid) do continue
		if !rb.use_gravity || gf_pool == nil {
			sdf.sdf_body_set_custom_gravity(sw, sid, {}, false)
			continue
		}
		tw := engine.transform_world(rb.owner)
		g, has_ov := physics_sample_gravity_at(w, tw.position, for_rigidbody = true, for_character = false)
		sdf.sdf_body_set_custom_gravity(sw, sid, g, has_ov)
	}
}
