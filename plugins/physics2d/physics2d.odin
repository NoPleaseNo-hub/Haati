package physics2d

// 2D physics on vendor:box2d with Unity-literal authoring (docs/Plugins.md
// picked the surface, memory holds the decisions):
//
// - Components are plain data; this fixed step syncs them to box2d. The
//   editor never simulates — bodies exist only while the app runs.
// - Units: 1 world unit = 1 meter (= 100 px on screen). No conversion here.
// - A collider without a Rigidbody2D anywhere above it is STATIC (implicit
//   static body). A collider below a Rigidbody2D attaches to that body as a
//   shape with its relative transform baked at creation (compound bodies).
// - Contacts are POLLED, not called back: the step buffers box2d's begin/end
//   contact + sensor events; read them from a @(fixed_update) subscriber
//   ordered AFTER this step (order > 1000), or next tick at any order.
// - Escape hatch: body_of(tH) returns the live b2.BodyId — use vendor:box2d
//   directly for forces, joints, filters, raycasts and runtime mutation.
//
// Transform scale affects shapes (Unity semantics — see collider_scale). The
// whole relative transform, scale included, is BAKED at shape creation:
// moving or rescaling a child collider afterwards doesn't re-bake, and
// component field edits at runtime don't re-sync (use the escape hatch).

import "base:runtime"
import "core:math"
import b2 "vendor:box2d"
import "haati:engine"

GRAVITY_DEFAULT :: [2]f32{0, -9.81}
_SUB_STEPS :: 4

Contact :: struct {
	a, b: engine.Transform_Handle, // sensor events: a = sensor, b = visitor
}

Physics2D_Hit_Event :: struct {
	a, b:           engine.Transform_Handle,
	point:          [2]f32,
	normal:         [2]f32,
	approach_speed: f32,
}

Physics2D_Overlap_Event :: struct {
	trigger: engine.Transform_Handle,
	other:   engine.Transform_Handle,
	entered: bool,
}

_state: struct {
	world:                  b2.WorldId,
	world_ready:            bool,
	current_world:          ^engine.World,
	current_world_id:       u64,
	current_rb_pool:        rawptr,
	gravity:                [2]f32,
	gravity_initialized:    bool,
	shape_owner:            map[u64]engine.Transform_Handle,
	deferred_evict_shapes:  [dynamic]u64,
	contact_begin:          [dynamic]Contact,
	contact_end:            [dynamic]Contact,
	sensor_begin:           [dynamic]Contact,
	sensor_end:             [dynamic]Contact,
	frame_hits:             [dynamic]Physics2D_Hit_Event,
	frame_overlaps:         [dynamic]Physics2D_Overlap_Event,
	events_ready_for_clear: bool,
	stepped_this_frame:     bool,
}

@(private = "file")
_b2_finite :: #force_inline proc(v, fallback: f32) -> f32 {
	return fallback if (math.is_nan(v) || math.is_inf(v, 0)) else v
}

@(private = "file")
_b2_finite2 :: #force_inline proc(v, fallback: [2]f32) -> [2]f32 {
	return {_b2_finite(v.x, fallback.x), _b2_finite(v.y, fallback.y)}
}

// --- Public API ---------------------------------------------------------------

set_gravity :: proc(g: [2]f32) {
	safe_g := _b2_finite2(g, GRAVITY_DEFAULT)
	_state.gravity = safe_g
	_state.gravity_initialized = true
	if _state.world_ready {
		b2.World_SetGravity(_state.world, safe_g)
	}
}

world :: proc() -> b2.WorldId {
	_ensure_world(engine.ctx_world())
	return _state.world
}

// The live body for a transform carrying a Rigidbody2D ({}, false before the
// first step or without the component).
body_of :: proc(tH: engine.Transform_Handle) -> (b2.BodyId, bool) {
	w := engine.ctx_world()
	if w == nil do return {}, false
	t := engine.pool_get(&w.transforms, engine.Handle(tH))
	if t == nil do return {}, false
	owned, idx := engine.transform_find_comp(t, .Rigidbody2D)
	if idx < 0 do return {}, false
	pool := rigidbody2_ds(w)
	if pool == nil do return {}, false
	rb := engine.pool_get(pool, owned.handle)
	if rb == nil || !b2.Body_IsValid(rb.body) do return {}, false
	return rb.body, true
}

// Events accumulated across the frame's physics substeps (cleared cleanly on next frame).
contact_begin_events     :: proc() -> []Contact                 { return _state.contact_begin[:] }
contact_end_events       :: proc() -> []Contact                 { return _state.contact_end[:] }
sensor_begin_events      :: proc() -> []Contact                 { return _state.sensor_begin[:] }
sensor_end_events        :: proc() -> []Contact                 { return _state.sensor_end[:] }
physics2d_hit_events     :: proc() -> []Physics2D_Hit_Event     { return _state.frame_hits[:] }
physics2d_overlap_events :: proc() -> []Physics2D_Overlap_Event { return _state.frame_overlaps[:] }

@(private = "file")
_clear_frame_events_2d :: proc() {
	clear(&_state.contact_begin)
	clear(&_state.contact_end)
	clear(&_state.sensor_begin)
	clear(&_state.sensor_end)
	clear(&_state.frame_hits)
	clear(&_state.frame_overlaps)
}

@(update={order=-90})
_physics2d_frame_events_prepare :: proc(dt: f32) {
	if !_state.world_ready do return
	if !_state.stepped_this_frame {
		_clear_frame_events_2d()
	}
	_state.stepped_this_frame = false
	_state.events_ready_for_clear = true
}

// --- Fixed step -----------------------------------------------------------------

@(fixed_update={order=1000})
physics_step :: proc(fixed_dt: f32) {
	// Package-global state (shape map, event buffers) must never borrow the
	// caller's allocator — same rule as engine.component_register (the test
	// runner hands each test a scoped tracking allocator).
	prev_alloc := context.allocator
	context.allocator = runtime.default_allocator()
	defer context.allocator = prev_alloc
	w := engine.ctx_world()
	_settings_sync()
	_ensure_world(w)
	if w == nil || !_state.world_ready do return
	if !engine.fixed_in_tick() || _state.events_ready_for_clear {
		_clear_frame_events_2d()
		_state.events_ready_for_clear = false
	}
	_state.stepped_this_frame = true
	_sync_bodies(w, fixed_dt)
	_sync_colliders(w)
	if fixed_dt <= 1e-6 || math.is_nan(fixed_dt) || math.is_inf(fixed_dt, 0) do return
	b2.World_Step(_state.world, min(fixed_dt, f32(0.1)), _SUB_STEPS)
	_write_back(w)
	_collect_events(w)
}

_ensure_world :: proc(w: ^engine.World) {
	world_id := w.id if w != nil else 0
	rb_pool := rawptr(rigidbody2_ds(w)) if w != nil else nil
	if _state.world_ready {
		if _state.current_world != w || _state.current_world_id != world_id || world_id == 0 || _state.current_rb_pool != rb_pool {
			// Old world pointer may already have been destroyed/freed — never dereference its pools on swap.
			physics2d_shutdown(touch_world_pools = false)
		} else {
			return
		}
	}
	if !_state.gravity_initialized {
		_state.gravity = GRAVITY_DEFAULT
		_state.gravity_initialized = true
	}
	def := b2.DefaultWorldDef()
	def.gravity = _state.gravity
	_state.world = b2.CreateWorld(def)
	_state.current_world = w
	_state.current_world_id = world_id
	_state.current_rb_pool = rb_pool
	_state.world_ready = true
}

// --- Sync: components -> box2d --------------------------------------------------

_world_z_angle :: proc(rotation: [4]f32) -> f32 {
	return math.to_radians(engine.quat_to_euler_xyz(rotation).z)
}

_sync_bodies :: proc(w: ^engine.World, fixed_dt: f32) {
	it := engine.pool_iterator(rigidbody2_ds(w))
	for rb, _ in engine.pool_next(&it) {
		if !engine.pool_valid(&w.transforms, engine.Handle(rb.owner)) {
			if b2.Body_IsValid(rb.body) do _destroy_body(&rb.body)
			continue
		}
		want_enabled := rb.enabled && engine.transform_active_in_hierarchy(rb.owner)

		if !b2.Body_IsValid(rb.body) {
			if !want_enabled do continue
			tw := engine.transform_world(rb.owner)
			def := b2.DefaultBodyDef()
			switch rb.body_type {
			case .Dynamic:   def.type = .dynamicBody
			case .Kinematic: def.type = .kinematicBody
			case .Static:    def.type = .staticBody
			}
			def.position = _b2_finite2({tw.position.x, tw.position.y}, {0, 0})
			def.rotation = b2.MakeRot(_b2_finite(_world_z_angle(tw.rotation), 0))
			def.gravityScale = clamp(_b2_finite(rb.gravity_scale, 1), -100, 100)
			def.linearDamping = clamp(_b2_finite(rb.linear_damping, 0), 0, 1000)
			def.angularDamping = clamp(_b2_finite(rb.angular_damping, 0), 0, 1000)
			def.motionLocks.angularZ = rb.fixed_rotation
			def.isBullet = rb.continuous
			rb.body = b2.CreateBody(_state.world, def)
			continue
		}

		if want_enabled != b2.Body_IsEnabled(rb.body) {
			if want_enabled do b2.Body_Enable(rb.body)
			else do b2.Body_Disable(rb.body)
		}
		// Kinematic bodies follow their transforms (scripts move the
		// transform, physics obeys) — driven by VELOCITY, not teleport
		// (Unity MovePosition): the step itself moves the body, so contacts
		// push dynamic bodies. A Body_SetTransform teleport carries zero
		// velocity — dynamics would only depenetrate, never be pushed.
		// Static bodies keep the teleport (they aren't supposed to move),
		// dynamic transforms are owned by the write-back below.
		if rb.body_type != .Dynamic && want_enabled {
			tw := engine.transform_world(rb.owner)
			pos := b2.Body_GetPosition(rb.body)
			angle := b2.Rot_GetAngle(b2.Body_GetRotation(rb.body))
			want := [2]f32{tw.position.x, tw.position.y}
			want_angle := _world_z_angle(tw.rotation)
			if rb.body_type == .Kinematic {
				if fixed_dt > 1e-6 {
					inv_dt := 1.0 / fixed_dt
					b2.Body_SetLinearVelocity(rb.body, (want - pos) * inv_dt)
					// Shortest-arc angle delta, wrapped to [-pi, pi].
					dang := math.mod(want_angle - angle + math.PI, math.TAU)
					if dang < 0 do dang += math.TAU
					b2.Body_SetAngularVelocity(rb.body, (dang - math.PI) * inv_dt)
				} else {
					b2.Body_SetLinearVelocity(rb.body, {0, 0})
					b2.Body_SetAngularVelocity(rb.body, 0)
				}
			} else if pos != want || angle != want_angle {
				b2.Body_SetTransform(rb.body, want, b2.MakeRot(want_angle))
			}
		}
	}
}

// Nearest Rigidbody2D on tH or an ancestor, with its owning transform.
// Distinguishes "no ancestor RB exists" (`found_rb == false`) from
// "ancestor RB exists but is disabled / not built yet" (`found_rb == true, body_ready == false`).
_ancestor_body :: proc(w: ^engine.World, tH: engine.Transform_Handle) -> (body: b2.BodyId, body_tH: engine.Transform_Handle, found_rb: bool, body_ready: bool) {
	cur := tH
	for engine.pool_valid(&w.transforms, engine.Handle(cur)) {
		t := engine.pool_get(&w.transforms, engine.Handle(cur))
		owned, idx := engine.transform_find_comp(t, .Rigidbody2D)
		if idx >= 0 {
			pool := rigidbody2_ds(w)
			if pool != nil {
				rb := engine.pool_get(pool, owned.handle)
				if rb != nil && b2.Body_IsValid(rb.body) {
					return rb.body, cur, true, true
				}
			}
			return {}, {}, true, false // RB found but no body yet (disabled) — wait
		}
		cur = engine.Transform_Handle(t.parent.handle)
	}
	return {}, {}, false, false
}

_Shape_Target :: struct {
	body:   b2.BodyId,
	center: [2]f32, // shape center in body-local space
	angle:  f32,    // shape rotation in body-local space
}

_rotate2 :: proc(v: [2]f32, angle: f32) -> [2]f32 {
	s, c := math.sin(angle), math.cos(angle)
	return {v.x * c - v.y * s, v.x * s + v.y * c}
}

// --- Scale (Unity semantics) ----------------------------------------------------
// The owner's ABSOLUTE world scale affects collider dims: box/capsule size
// scales per-axis, circle radius by the LARGER axis, offsets scale too.
// Shared by the sync and the editor gizmos; baked at shape creation like the
// rest of the relative transform (rescaling later doesn't re-bake).

collider_scale :: proc(owner: engine.Transform_Handle) -> [2]f32 {
	tw := engine.transform_world(owner)
	return {abs(tw.scale.x), abs(tw.scale.y)}
}

box_scaled :: proc(c: ^BoxCollider2D, s: [2]f32) -> (size, offset: [2]f32) {
	return c.size * s, c.offset * s
}

circle_scaled :: proc(c: ^CircleCollider2D, s: [2]f32) -> (radius: f32, offset: [2]f32) {
	return c.radius * max(s.x, s.y), c.offset * s
}

capsule_scaled :: proc(c: ^CapsuleCollider2D, s: [2]f32) -> (size, offset: [2]f32) {
	return c.size * s, c.offset * s
}

// Resolve which body a collider attaches to and the baked relative
// transform. Creates the implicit static body when no RB is above.
_shape_target :: proc(w: ^engine.World, owner: engine.Transform_Handle, offset: [2]f32, static_body: ^b2.BodyId) -> (_Shape_Target, bool) {
	body, body_tH, found_rb, body_ready := _ancestor_body(w, owner)
	if found_rb {
		if !body_ready do return {}, false
		cw := engine.transform_world(owner)
		bw := engine.transform_world(body_tH)
		body_angle := _world_z_angle(bw.rotation)
		col_angle := _world_z_angle(cw.rotation)
		rel_angle := col_angle - body_angle
		rel_pos := _rotate2({cw.position.x - bw.position.x, cw.position.y - bw.position.y}, -body_angle)
		return {body = body, center = rel_pos + _rotate2(offset, rel_angle), angle = rel_angle}, true
	}
	// No rigidbody above: implicit static body at the collider's transform.
	if !b2.Body_IsValid(static_body^) {
		tw := engine.transform_world(owner)
		def := b2.DefaultBodyDef()
		def.type = .staticBody
		def.position = _b2_finite2({tw.position.x, tw.position.y}, {0, 0})
		def.rotation = b2.MakeRot(_b2_finite(_world_z_angle(tw.rotation), 0))
		static_body^ = b2.CreateBody(_state.world, def)
	}
	return {body = static_body^, center = _b2_finite2(offset, {0, 0}), angle = 0}, true
}

_shape_def :: proc(density, friction, bounciness: f32, is_trigger: bool) -> b2.ShapeDef {
	def := b2.DefaultShapeDef()
	def.density = clamp(_b2_finite(density, 1), 0, 1e5)
	def.material.friction = clamp(_b2_finite(friction, 0.4), 0, 100)
	def.material.restitution = clamp(_b2_finite(bounciness, 0), 0, 10)
	def.isSensor = is_trigger
	def.enableContactEvents = true
	def.enableHitEvents = true
	def.enableSensorEvents = true
	return def
}

_shape_key :: proc(s: b2.ShapeId) -> u64 {
	return transmute(u64)s
}

_register_shape :: proc(shape: b2.ShapeId, owner: engine.Transform_Handle) {
	_state.shape_owner[_shape_key(shape)] = owner
}

_sync_colliders :: proc(w: ^engine.World) {
	{
		it := engine.pool_iterator(box_collider2_ds(w))
		for c, _ in engine.pool_next(&it) {
			active := c.enabled && engine.pool_valid(&w.transforms, engine.Handle(c.owner)) && engine.transform_active_in_hierarchy(c.owner)
			if !active {
				if b2.Shape_IsValid(c.shape) || b2.Body_IsValid(c.static_body) {
					_destroy_shape(&c.shape, &c.static_body)
				}
				continue
			}
			if b2.Shape_IsValid(c.shape) do continue
			size, offset := box_scaled(c, collider_scale(c.owner))
			target, ok := _shape_target(w, c.owner, offset, &c.static_body)
			if !ok do continue
			def := _shape_def(c.density, c.friction, c.bounciness, c.is_trigger)
			hx := clamp(_b2_finite(size.x * 0.5, 0.5), f32(0.005), f32(1e4))
			hy := clamp(_b2_finite(size.y * 0.5, 0.5), f32(0.005), f32(1e4))
			box := b2.MakeOffsetBox(hx, hy, _b2_finite2(target.center, {0, 0}), b2.MakeRot(_b2_finite(target.angle, 0)))
			c.shape = b2.CreatePolygonShape(target.body, def, box)
			_register_shape(c.shape, c.owner)
		}
	}
	{
		it := engine.pool_iterator(circle_collider2_ds(w))
		for c, _ in engine.pool_next(&it) {
			active := c.enabled && engine.pool_valid(&w.transforms, engine.Handle(c.owner)) && engine.transform_active_in_hierarchy(c.owner)
			if !active {
				if b2.Shape_IsValid(c.shape) || b2.Body_IsValid(c.static_body) {
					_destroy_shape(&c.shape, &c.static_body)
				}
				continue
			}
			if b2.Shape_IsValid(c.shape) do continue
			radius, offset := circle_scaled(c, collider_scale(c.owner))
			target, ok := _shape_target(w, c.owner, offset, &c.static_body)
			if !ok do continue
			def := _shape_def(c.density, c.friction, c.bounciness, c.is_trigger)
			circle := b2.Circle{center = _b2_finite2(target.center, {0, 0}), radius = clamp(_b2_finite(radius, 0.5), f32(0.005), f32(1e4))}
			c.shape = b2.CreateCircleShape(target.body, def, circle)
			_register_shape(c.shape, c.owner)
		}
	}
	{
		it := engine.pool_iterator(capsule_collider2_ds(w))
		for c, _ in engine.pool_next(&it) {
			active := c.enabled && engine.pool_valid(&w.transforms, engine.Handle(c.owner)) && engine.transform_active_in_hierarchy(c.owner)
			if !active {
				if b2.Shape_IsValid(c.shape) || b2.Body_IsValid(c.static_body) {
					_destroy_shape(&c.shape, &c.static_body)
				}
				continue
			}
			if b2.Shape_IsValid(c.shape) do continue
			size, offset := capsule_scaled(c, collider_scale(c.owner))
			target, ok := _shape_target(w, c.owner, offset, &c.static_body)
			if !ok do continue
			def := _shape_def(c.density, c.friction, c.bounciness, c.is_trigger)
			radius, half: f32
			axis: [2]f32
			if c.direction == .Vertical {
				radius = clamp(_b2_finite(size.x * 0.5, 0.25), f32(0.005), f32(1e4))
				half = clamp(_b2_finite(size.y * 0.5 - radius, 0), f32(0.0), f32(1e4))
				axis = {0, 1}
			} else {
				radius = clamp(_b2_finite(size.y * 0.5, 0.25), f32(0.005), f32(1e4))
				half = clamp(_b2_finite(size.x * 0.5 - radius, 0), f32(0.0), f32(1e4))
				axis = {1, 0}
			}
			axis = _rotate2(axis, _b2_finite(target.angle, 0))
			ctr := _b2_finite2(target.center, {0, 0})
			capsule := b2.Capsule{
				center1 = ctr - axis * half,
				center2 = ctr + axis * half,
				radius  = radius,
			}
			c.shape = b2.CreateCapsuleShape(target.body, def, capsule)
			_register_shape(c.shape, c.owner)
		}
	}
}

// --- Write back: box2d -> transforms --------------------------------------------

_write_back :: proc(w: ^engine.World) {
	it := engine.pool_iterator(rigidbody2_ds(w))
	for rb, _ in engine.pool_next(&it) {
		if rb.body_type != .Dynamic || !rb.enabled || !b2.Body_IsValid(rb.body) do continue
		if !engine.pool_valid(&w.transforms, engine.Handle(rb.owner)) do continue
		pos := b2.Body_GetPosition(rb.body)
		angle := b2.Rot_GetAngle(b2.Body_GetRotation(rb.body))
		z := engine.transform_world(rb.owner).position.z
		engine.transform_set_world_position(rb.owner, {pos.x, pos.y, z})
		engine.transform_set_world_rotation(rb.owner, engine.quat_from_euler_xyz(0, 0, math.to_degrees(angle)))
	}
}

// --- Events ---------------------------------------------------------------------

_owner_of_shape :: proc(w: ^engine.World, shape: b2.ShapeId) -> (engine.Transform_Handle, bool) {
	tH, found := _state.shape_owner[_shape_key(shape)]
	if !found || !engine.pool_valid(&w.transforms, engine.Handle(tH)) do return {}, false
	return tH, true
}

// End-event owner lookup: still resolves a destroyed/disabled collider's owner handle so
// the surviving entity receives `contact_end` / `sensor_end` when the other party vanishes.
_owner_of_shape_raw :: proc(shape: b2.ShapeId) -> (engine.Transform_Handle, bool) {
	tH, found := _state.shape_owner[_shape_key(shape)]
	return tH, found && tH != {}
}

_collect_events :: proc(w: ^engine.World) {
	ce := b2.World_GetContactEvents(_state.world)
	for i in 0 ..< ce.beginCount {
		a, aok := _owner_of_shape(w, ce.beginEvents[i].shapeIdA)
		b, bok := _owner_of_shape(w, ce.beginEvents[i].shapeIdB)
		if aok && bok do append(&_state.contact_begin, Contact{a, b})
	}
	for i in 0 ..< ce.endCount {
		a, aok := _owner_of_shape_raw(ce.endEvents[i].shapeIdA)
		b, bok := _owner_of_shape_raw(ce.endEvents[i].shapeIdB)
		if aok && bok do append(&_state.contact_end, Contact{a, b})
	}
	for i in 0 ..< ce.hitCount {
		he := ce.hitEvents[i]
		a, aok := _owner_of_shape(w, he.shapeIdA)
		b, bok := _owner_of_shape(w, he.shapeIdB)
		if aok && bok {
			append(&_state.frame_hits, Physics2D_Hit_Event{
				a              = a,
				b              = b,
				point          = he.point,
				normal         = he.normal,
				approach_speed = he.approachSpeed,
			})
		}
	}

	se := b2.World_GetSensorEvents(_state.world)
	for i in 0 ..< se.beginCount {
		a, aok := _owner_of_shape(w, se.beginEvents[i].sensorShapeId)
		b, bok := _owner_of_shape(w, se.beginEvents[i].visitorShapeId)
		if aok && bok {
			append(&_state.sensor_begin, Contact{a, b})
			append(&_state.frame_overlaps, Physics2D_Overlap_Event{trigger = a, other = b, entered = true})
		}
	}
	for i in 0 ..< se.endCount {
		a, aok := _owner_of_shape_raw(se.endEvents[i].sensorShapeId)
		b, bok := _owner_of_shape_raw(se.endEvents[i].visitorShapeId)
		if aok && bok {
			append(&_state.sensor_end, Contact{a, b})
			append(&_state.frame_overlaps, Physics2D_Overlap_Event{trigger = a, other = b, entered = false})
		}
	}

	for k in _state.deferred_evict_shapes {
		delete_key(&_state.shape_owner, k)
	}
	clear(&_state.deferred_evict_shapes)
}

// --- Teardown (component cleanup/on_destroy hooks) --------------------------------

_destroy_body :: proc(body: ^b2.BodyId) {
	if _state.world_ready && b2.Body_IsValid(body^) {
		// Defer `shape_owner` eviction until after the next `_collect_events()` so Box2D's
		// queued end events for this body still resolve both owner handles!
		if cnt := b2.Body_GetShapeCount(body^); cnt > 0 {
			shapes := make([]b2.ShapeId, int(cnt), context.temp_allocator)
			for s in b2.Body_GetShapes(body^, shapes) {
				append(&_state.deferred_evict_shapes, _shape_key(s))
			}
		}
		b2.DestroyBody(body^)
	}
	body^ = {}
}

_destroy_shape :: proc(shape: ^b2.ShapeId, static_body: ^b2.BodyId) {
	if _state.world_ready && b2.Shape_IsValid(shape^) {
		append(&_state.deferred_evict_shapes, _shape_key(shape^))
		b2.DestroyShape(shape^, true)
	}
	shape^ = {}
	// The implicit static body belongs to this collider alone.
	_destroy_body(static_body)
}

@(private = "file")
_clear_world_handles :: proc(w: ^engine.World) {
	if w == nil do return
	if rbs := rigidbody2_ds(w); rbs != nil {
		it := engine.pool_iterator(rbs)
		for rb, _ in engine.pool_next(&it) {
			rb.body = {}
		}
	}
	if bcs := box_collider2_ds(w); bcs != nil {
		it := engine.pool_iterator(bcs)
		for c, _ in engine.pool_next(&it) {
			c.shape = {}
			c.static_body = {}
		}
	}
	if ccs := circle_collider2_ds(w); ccs != nil {
		it := engine.pool_iterator(ccs)
		for c, _ in engine.pool_next(&it) {
			c.shape = {}
			c.static_body = {}
		}
	}
	if capcs := capsule_collider2_ds(w); capcs != nil {
		it := engine.pool_iterator(capcs)
		for c, _ in engine.pool_next(&it) {
			c.shape = {}
			c.static_body = {}
		}
	}
}

physics2d_shutdown :: proc(touch_world_pools := true) {
	if touch_world_pools {
		// Only walk component pools when caller guarantees `_state.current_world` / `ctx_world()` are alive.
		cur := engine.ctx_world()
		if cur != nil {
			_clear_world_handles(cur)
		}
		if _state.current_world != nil && _state.current_world == cur {
			// Already cleared above
		} else if _state.current_world != nil && cur == nil {
			_clear_world_handles(_state.current_world)
		}
	}
	if _state.world_ready {
		b2.DestroyWorld(_state.world)
		_state.world = {}
		_state.world_ready = false
	}
	_state.current_world = nil
	_state.current_world_id = 0
	_state.current_rb_pool = nil
	delete(_state.shape_owner)
	_state.shape_owner = nil
	delete(_state.deferred_evict_shapes)
	_state.deferred_evict_shapes = nil
	delete(_state.contact_begin)
	_state.contact_begin = nil
	delete(_state.contact_end)
	_state.contact_end = nil
	delete(_state.sensor_begin)
	_state.sensor_begin = nil
	delete(_state.sensor_end)
	_state.sensor_end = nil
	delete(_state.frame_hits)
	_state.frame_hits = nil
	delete(_state.frame_overlaps)
	_state.frame_overlaps = nil
	_state.events_ready_for_clear = false
	_state.stepped_this_frame = false
}

@(phase={key=ExitingPlayMode})
_physics2d_on_exit_play :: proc() {
	physics2d_shutdown()
}

@(phase={key=Shutdown})
_physics2d_on_shutdown :: proc() {
	physics2d_shutdown()
}
