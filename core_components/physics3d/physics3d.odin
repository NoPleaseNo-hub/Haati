package physics3d

// 3D Physics Wrapper around Haati's Macklin SDF Physics engine (`physics_sdf`,
// Miles Macklin 2020 local-optimization SDF collision):
//
// - Components are plain data; fixed step syncs them to `SDF_World`.
// - Units: 1 world unit = 1 meter.
// - A collider without a Rigidbody anywhere above it is STATIC (implicit static body).
//   A collider below a Rigidbody attaches as a compound sub-shape with CoM + parallel-axis inertia.
// - Contacts & triggers are polled via `contact_begin_events` / `sensor_begin_events` etc.
// - `BodyID` is 1-based (`0 = invalid`, `valid = sdf_id + 1`) so zero-initialized structs mean unset.

import "base:runtime"
import "core:fmt"
import "core:math"
import "core:math/linalg"
import "core:strings"
import "core:sync"
import sdf "haati:packages/physics_sdf"
import "haati:engine"
import "haati:engine/crash_journal"

GRAVITY_DEFAULT :: [3]f32{0, -9.81, 0}

BodyID          :: distinct u32 // 0 = invalid/unset; valid = sdf_id + 1
ObjectLayer     :: u16
SubShapeID      :: u32
INVALID_BODY_ID :: BodyID(0)

is_body_valid :: #force_inline proc(id: BodyID) -> bool {
	return id != 0 && u32(id) != max(u32)
}

body_id_from_sdf :: #force_inline proc(sdf_id: u32) -> BodyID {
	return 0 if sdf_id == sdf.SDF_INVALID_BODY else BodyID(sdf_id + 1)
}

body_id_to_sdf :: #force_inline proc(id: BodyID) -> u32 {
	return sdf.SDF_INVALID_BODY if !is_body_valid(id) else u32(id) - 1
}

// -----------------------------------------------------------------------------
// 8-Channel ObjectLayer & Raycast Trace Architecture
// -----------------------------------------------------------------------------
// 0: LAYER_NON_MOVING         — Solid static world (CSG chunks, floors, static walls)
// 1: LAYER_MOVING             — Dynamic rigidbodies, physics props, severed CSG islands
// 2: LAYER_CHARACTER          — Player & NPC character capsules / hitboxes
// 3: Channel 4 (Glass_Fenestration) — Transparent ballistic-blocking fenestration (blocks movement
//                                     & Weapon Traces, transparent to AI Vision/LOS)
// 4: LAYER_TRIGGER_SENSOR     — Trigger volumes & sensors (overlap-only, ignored by traces)
// 5: LAYER_DEBRIS_COSMETIC    — Detached cosmetic fragments (collides ONLY with Solid_World)
// 6: LAYER_CUSTOM_7           — User-configurable Channel 7
// 7: LAYER_CUSTOM_8           — User-configurable Channel 8
LAYER_NON_MOVING         : ObjectLayer : 0
LAYER_MOVING             : ObjectLayer : 1
LAYER_CHARACTER          : ObjectLayer : 2
LAYER_TRIGGER_SENSOR     : ObjectLayer : 4
LAYER_DEBRIS_COSMETIC    : ObjectLayer : 5
LAYER_CUSTOM_7           : ObjectLayer : 6
LAYER_CUSTOM_8           : ObjectLayer : 7
NUM_LAYERS               :: 8

BROAD_LAYER_NON_MOVING : u8 : 0
BROAD_LAYER_MOVING     : u8 : 1
NUM_BROAD_LAYERS       :: 2

Collision_Channel :: enum u8 {
	Solid_World        = 0,
	Dynamic_Body       = 1,
	Character          = 2,
	Glass_Fenestration = 3,
	Trigger_Sensor     = 4,
	Debris_Cosmetic    = 5,
	Custom_7           = 6,
	Custom_8           = 7,
}

Collision_Mask :: distinct u32

CHANNEL_SOLID_WORLD        :: Collision_Mask(1 << 0)
CHANNEL_DYNAMIC_BODY       :: Collision_Mask(1 << 1)
CHANNEL_CHARACTER          :: Collision_Mask(1 << 2)
CHANNEL_GLASS_FENESTRATION :: Collision_Mask(1 << 3)
CHANNEL_TRIGGER_SENSOR     :: Collision_Mask(1 << 4)
CHANNEL_DEBRIS_COSMETIC    :: Collision_Mask(1 << 5)
CHANNEL_CUSTOM_7           :: Collision_Mask(1 << 6)
CHANNEL_CUSTOM_8           :: Collision_Mask(1 << 7)

MASK_ALL            :: Collision_Mask(0xFF)
MASK_SOLID_MOVEMENT :: CHANNEL_SOLID_WORLD | CHANNEL_DYNAMIC_BODY | CHANNEL_CHARACTER | CHANNEL_GLASS_FENESTRATION
MASK_VISION_LOS     :: CHANNEL_SOLID_WORLD | CHANNEL_DYNAMIC_BODY
MASK_WEAPON_TRACE   :: CHANNEL_SOLID_WORLD | CHANNEL_DYNAMIC_BODY | CHANNEL_CHARACTER | CHANNEL_GLASS_FENESTRATION
MASK_CAMERA_BOOM    :: CHANNEL_SOLID_WORLD

Raycast_Hit :: struct {
	body_id:   BodyID,
	owner:     engine.Transform_Handle,
	layer:     ObjectLayer,
	channel:   Collision_Channel,
	position:  [3]f32,
	normal:    [3]f32,
	distance:  f32,
	fraction:  f32,
	sub_shape: SubShapeID,
}

Contact :: struct {
	a, b: engine.Transform_Handle, // sensor events: a = sensor, b = visitor
}

Physics_Hit_Event :: struct {
	a, b:         engine.Transform_Handle,
	point:        [3]f32,
	normal:       [3]f32,
	rel_velocity: [3]f32,
	impulse:      f32,
	penetration:  f32,
	channel_a:    Collision_Channel,
	channel_b:    Collision_Channel,
}

Physics_Overlap_Event :: struct {
	trigger: engine.Transform_Handle,
	other:   engine.Transform_Handle,
	entered: bool,
	point:   [3]f32,
	normal:  [3]f32,
}

@(private = "file")
_Mesh_Brickmap_Key :: struct {
	guid:        engine.Asset_GUID,
	local_id:    engine.Local_ID,
	mirror_mask: u8,
}

_state: struct {
	world:                  ^sdf.SDF_World,
	world_ready:            bool,
	world_generation:       u64,
	query_rw_mu:            sync.RW_Mutex,
	current_world:          ^engine.World,
	current_world_id:       u64,
	current_rb_pool:        rawptr,
	gravity:                [3]f32,
	gravity_initialized:    bool,
	body_owner:             map[BodyID]engine.Transform_Handle,
	owned_brickmaps:        map[_Mesh_Brickmap_Key]^sdf.SDF_Brickmap,
	owned_convexes:         map[engine.Asset_GUID]^sdf.SDF_Convex_Proxy,
	contact_begin:          [dynamic]Contact,
	contact_end:            [dynamic]Contact,
	sensor_begin:           [dynamic]Contact,
	sensor_end:             [dynamic]Contact,
	frame_hits:             [dynamic]Physics_Hit_Event,
	frame_overlaps:         [dynamic]Physics_Overlap_Event,
	events_ready_for_clear: bool,
	stepped_this_frame:     bool,
}

// --- Public API ---------------------------------------------------------------

physics_world_sdf :: proc() -> ^sdf.SDF_World {
	_ensure_world(engine.ctx_world())
	return _state.world
}

set_gravity :: proc(g: [3]f32) {
	_state.gravity = g
	_state.gravity_initialized = true
	if _state.world_ready && _state.world != nil {
		_state.world.config.gravity = _state.gravity
	}
}

body_of :: proc(tH: engine.Transform_Handle) -> (BodyID, bool) {
	w := engine.ctx_world()
	if w == nil do return 0, false
	t := engine.pool_get(&w.transforms, engine.Handle(tH))
	if t == nil do return 0, false
	owned, idx := engine.transform_find_comp(t, .Rigidbody)
	if idx < 0 do return 0, false
	pool := rigidbodies(w)
	if pool == nil do return 0, false
	rb := engine.pool_get(pool, owned.handle)
	if rb == nil || !is_body_valid(rb.body) do return 0, false
	return rb.body, true
}

// Resolves ANY live physics body owned by `tH`, including `.Rigidbody`, dynamic/static
// `CSGVolume` (`vol.dynamic_body` / chunks), and static colliders.
any_body_of :: proc(tH: engine.Transform_Handle) -> (BodyID, bool) {
	if bid, ok := body_of(tH); ok {
		return bid, true
	}
	if tH == {} || !_state.world_ready || _state.world == nil do return 0, false
	best: BodyID = 0
	best_rank := -1
	for bid, owner in _state.body_owner {
		if owner != tH || !is_body_valid(bid) do continue
		sid := body_id_to_sdf(bid)
		if !sdf.sdf_body_is_valid(_state.world, sid) do continue
		rank := 0
		switch _state.world.bodies[sid].body_type {
		case .Dynamic:   rank = 2
		case .Kinematic: rank = 1
		case .Static:    rank = 0
		}
		if rank > best_rank {
			best_rank = rank
			best = bid
			if rank == 2 do break
		}
	}
	return best, best != 0
}

contact_begin_events   :: proc() -> []Contact               { return _state.contact_begin[:] }
contact_end_events     :: proc() -> []Contact               { return _state.contact_end[:] }
sensor_begin_events    :: proc() -> []Contact               { return _state.sensor_begin[:] }
sensor_end_events      :: proc() -> []Contact               { return _state.sensor_end[:] }
physics_hit_events     :: proc() -> []Physics_Hit_Event     { return _state.frame_hits[:] }
physics_overlap_events :: proc() -> []Physics_Overlap_Event { return _state.frame_overlaps[:] }

physics_is_overlapping :: proc(a, b: engine.Transform_Handle) -> bool {
	if a == {} || b == {} || a == b do return false
	need_rlock := !_tls_write_lock_held
	if need_rlock do sync.rw_mutex_shared_lock(&_state.query_rw_mu)
	defer if need_rlock do sync.rw_mutex_shared_unlock(&_state.query_rw_mu)
	if !_state.world_ready || _state.world == nil do return false
	ba, oka := any_body_of(a)
	if !oka do return false
	bb, okb := any_body_of(b)
	if !okb do return false
	return sdf.sdf_is_overlapping(_state.world, body_id_to_sdf(ba), body_id_to_sdf(bb))
}

physics_body_set_trigger :: proc(bid: BodyID, is_trigger: bool, mask: Collision_Mask = MASK_ALL) {
	if !is_body_valid(bid) do return
	wlock := _acquire_physics_write()
	defer _release_physics_write(wlock)
	if !_state.world_ready || _state.world == nil do return
	sid := body_id_to_sdf(bid)
	if !sdf.sdf_body_is_valid(_state.world, sid) do return
	b := &_state.world.bodies[sid]
	if is_trigger {
		eff_mask := sdf.Collision_Mask(u32(mask if mask != 0 else MASK_ALL))
		if !b.is_trigger || b.channel != .Trigger_Sensor || b.blocks_channels != sdf.CHANNEL_TRIGGER_SENSOR || b.collision_mask != eff_mask {
			b.is_trigger = true
			b.channel = .Trigger_Sensor
			b.blocks_channels = sdf.CHANNEL_TRIGGER_SENSOR
			b.collision_mask = eff_mask
			_state.world._sap_dirty = true
		}
	} else if b.is_trigger {
		b.is_trigger = false
		_state.world._sap_dirty = true
	}
}

// Zero-allocation sphere overlap query against all active physics bodies in `SDF_World`.
// Deduplicates owners (e.g. multi-chunk CSG volumes) and excludes `ignore_owner` & its descendants.
physics_overlap_sphere_all :: proc(
	center:           [3]f32,
	radius:           f32,
	mask:             Collision_Mask = MASK_ALL,
	ignore_owner:     engine.Transform_Handle = {},
	out:              []engine.Transform_Handle,
	include_triggers: bool = true,
) -> int {
	if radius <= 0.0 || len(out) == 0 do return 0
	w := engine.ctx_world()
	world_id := w.id if w != nil else 0
	rb_pool := rawptr(rigidbodies(w)) if w != nil else nil
	need_rlock := !_tls_write_lock_held
	if need_rlock do sync.rw_mutex_shared_lock(&_state.query_rw_mu)
	if !_state.world_ready || _state.current_world != w || _state.current_world_id != world_id || world_id == 0 || _state.current_rb_pool != rb_pool {
		if need_rlock do sync.rw_mutex_shared_unlock(&_state.query_rw_mu)
		_ensure_world(w)
		if need_rlock do sync.rw_mutex_shared_lock(&_state.query_rw_mu)
	}
	defer if need_rlock do sync.rw_mutex_shared_unlock(&_state.query_rw_mu)
	if !_state.world_ready || _state.world == nil do return 0

	_Overlap_Filter_Ctx :: struct {
		w:            ^engine.World,
		ignore_owner: engine.Transform_Handle,
	}
	filter_ctx := _Overlap_Filter_Ctx{w = w, ignore_owner = ignore_owner}
	filter_fn: sdf.SDF_Body_Filter_Proc = nil
	if ignore_owner != {} {
		filter_fn = proc(b: ^sdf.SDF_Body, user: rawptr) -> bool {
			fc := cast(^_Overlap_Filter_Ctx)user
			owner := b.owner
			if owner == {} do owner = _resolve_sdf_owner(b.id)
			if owner != {} && _is_transform_or_descendant_raw(fc.w, owner, fc.ignore_owner) {
				return false
			}
			return true
		}
	}
	want_raw := max(len(out) * 4, 128)
	stack_buf: [128]u32
	raw_buf: []u32 = stack_buf[:] if want_raw <= len(stack_buf) else make([]u32, min(want_raw, 4096), context.temp_allocator)
	raw_n := sdf.sdf_overlap_sphere_all(
		_state.world,
		center,
		radius,
		sdf.Collision_Mask(u32(mask)),
		sdf.SDF_INVALID_BODY,
		raw_buf,
		include_triggers,
		filter_fn,
		&filter_ctx,
	)
	out_n := 0
	use_map := raw_n > 16
	seen_owners := use_map ? make(map[u64]bool, raw_n, context.temp_allocator) : nil
	for i in 0 ..< raw_n {
		owner := _resolve_sdf_owner(raw_buf[i])
		if owner == {} do continue
		if w != nil && !engine.pool_valid(&w.transforms, engine.Handle(owner)) do continue
		if use_map {
			oh := engine.Handle(owner)
			ek := (u64(oh.generation) << 32) | u64(oh.index)
			if seen_owners[ek] do continue
			seen_owners[ek] = true
		} else {
			dup := false
			for j in 0 ..< out_n {
				if out[j] == owner {
					dup = true
					break
				}
			}
			if dup do continue
		}
		out[out_n] = owner
		out_n += 1
		if out_n >= len(out) do break
	}
	return out_n
}

layer_to_channel_mask :: #force_inline proc(layer: ObjectLayer) -> Collision_Mask {
	if layer >= NUM_LAYERS do return 0
	return Collision_Mask(u32(1) << u32(layer))
}

should_layers_collide :: proc(layer1, layer2: ObjectLayer) -> bool {
	return sdf.sdf_should_layers_collide(layer1, layer2)
}

// Per-thread reentrancy guard for `_state.query_rw_mu`. Must be `@(thread_local)` so a write lock
// held on the physics-step thread NEVER causes concurrent reader threads to skip taking the shared lock.
@(thread_local, private = "file")
_tls_write_lock_held: bool

@(private = "file")
_acquire_physics_write :: proc() -> bool {
	if _tls_write_lock_held do return false
	sync.rw_mutex_lock(&_state.query_rw_mu)
	_tls_write_lock_held = true
	return true
}

@(private = "file")
_release_physics_write :: proc(took: bool) {
	if !took do return
	_tls_write_lock_held = false
	sync.rw_mutex_unlock(&_state.query_rw_mu)
}

physics_write_lock :: proc() -> bool {
	return _acquire_physics_write()
}

physics_write_unlock :: proc(took: bool) {
	_release_physics_write(took)
}

physics_read_lock :: proc() -> bool {
	if _tls_write_lock_held do return false
	sync.rw_mutex_shared_lock(&_state.query_rw_mu)
	return true
}

physics_read_unlock :: proc(took: bool) {
	if !took do return
	sync.rw_mutex_shared_unlock(&_state.query_rw_mu)
}

physics_is_write_locked_on_current_thread :: proc() -> bool {
	return _tls_write_lock_held
}

@(private = "file")
_is_transform_or_descendant_raw :: proc(w: ^engine.World, candidate, ancestor: engine.Transform_Handle) -> bool {
	if w == nil || candidate == {} || ancestor == {} do return false
	cur := candidate
	for step := 0; step < 32 && engine.pool_valid(&w.transforms, engine.Handle(cur)); step += 1 {
		if cur == ancestor do return true
		t := engine.pool_get(&w.transforms, engine.Handle(cur))
		if t == nil do break
		next_h := t.parent.handle
		if next_h == {} && t.parent.pptr.local_id != 0 && t.scene != nil {
			if resolved_h, ok := engine.bimap_get(&t.scene.local_ids, t.parent.pptr.local_id); ok {
				next_h = resolved_h
			}
		}
		cur = engine.Transform_Handle(next_h)
	}
	return false
}

@(private = "file")
_Ray_Ignore_Ctx :: struct {
	world:         ^engine.World,
	ignore_owner:  engine.Transform_Handle,
	ignore_owner2: engine.Transform_Handle,
	query_mask:    Collision_Mask,
}

@(private = "file")
_ray_filter_proc :: proc(b: ^sdf.SDF_Body, user: rawptr) -> bool {
	if b == nil do return false
	ctx := cast(^_Ray_Ignore_Ctx)user
	if ctx == nil do return true
	owner := b.owner
	if owner == {} {
		if mapped, ok := _state.body_owner[body_id_from_sdf(b.id)]; ok {
			owner = mapped
		}
	}
	if ctx.ignore_owner != {} && _is_transform_or_descendant_raw(ctx.world, owner, ctx.ignore_owner) do return false
	if ctx.ignore_owner2 != {} && _is_transform_or_descendant_raw(ctx.world, owner, ctx.ignore_owner2) do return false
	return true
}

raycast_solid_ignore :: proc(
	origin:        [3]f32,
	direction:     [3]f32,
	max_distance:  f32 = 1000.0,
	ignore_owner:  engine.Transform_Handle = {},
	ignore_owner2: engine.Transform_Handle = {},
) -> (hit: Raycast_Hit, ok: bool) {
	return raycast_masked(origin, direction, max_distance, CHANNEL_SOLID_WORLD, ignore_owner, ignore_owner2)
}

raycast_masked :: proc(
	origin:        [3]f32,
	direction:     [3]f32,
	max_distance:  f32 = 1000.0,
	mask:          Collision_Mask = MASK_WEAPON_TRACE,
	ignore_owner:  engine.Transform_Handle = {},
	ignore_owner2: engine.Transform_Handle = {},
) -> (hit: Raycast_Hit, ok: bool) {
	w := engine.ctx_world()
	world_id := w.id if w != nil else 0
	rb_pool := rawptr(rigidbodies(w)) if w != nil else nil
	need_rlock := !_tls_write_lock_held
	if need_rlock do sync.rw_mutex_shared_lock(&_state.query_rw_mu)
	if !_state.world_ready || _state.current_world != w || _state.current_world_id != world_id || world_id == 0 || _state.current_rb_pool != rb_pool {
		if need_rlock do sync.rw_mutex_shared_unlock(&_state.query_rw_mu)
		_ensure_world(w)
		if need_rlock do sync.rw_mutex_shared_lock(&_state.query_rw_mu)
	}
	defer if need_rlock do sync.rw_mutex_shared_unlock(&_state.query_rw_mu)

	if !_state.world_ready || _state.world == nil || max_distance <= 1e-4 do return {}, false

	dir_n := linalg.normalize0(direction)
	if linalg.length2(dir_n) < 1e-6 do return {}, false

	ignore_ctx := _Ray_Ignore_Ctx{
		world         = w,
		ignore_owner  = ignore_owner,
		ignore_owner2 = ignore_owner2,
		query_mask    = mask,
	}

	h, hit_ok := sdf.sdf_raycast(
		_state.world,
		origin,
		dir_n,
		max_distance,
		sdf.Collision_Mask(u32(mask)),
		sdf.SDF_INVALID_BODY,
		_ray_filter_proc,
		&ignore_ctx,
	)
	if !hit_ok do return {}, false

	bid := body_id_from_sdf(h.body_id)
	owner := h.owner
	if owner == {} {
		if mapped, mok := _state.body_owner[bid]; mok {
			owner = mapped
		}
	}
	ch := Collision_Channel(min(u8(h.channel), u8(NUM_LAYERS - 1)))
	hit = Raycast_Hit{
		body_id   = bid,
		owner     = owner,
		layer     = ObjectLayer(ch),
		channel   = ch,
		position  = h.position,
		normal    = h.normal,
		distance  = h.distance,
		fraction  = clamp(h.distance / max_distance, f32(0.0), f32(1.0)),
		sub_shape = 0,
	}
	return hit, true
}

sphere_cast_masked :: proc(
	origin:        [3]f32,
	direction:     [3]f32,
	radius:        f32,
	max_distance:  f32 = 1000.0,
	mask:          Collision_Mask = MASK_WEAPON_TRACE,
	ignore_owner:  engine.Transform_Handle = {},
	ignore_owner2: engine.Transform_Handle = {},
) -> (hit: Raycast_Hit, ok: bool) {
	if radius <= 1e-4 {
		return raycast_masked(origin, direction, max_distance, mask, ignore_owner, ignore_owner2)
	}
	w := engine.ctx_world()
	world_id := w.id if w != nil else 0
	rb_pool := rawptr(rigidbodies(w)) if w != nil else nil
	need_rlock := !_tls_write_lock_held
	if need_rlock do sync.rw_mutex_shared_lock(&_state.query_rw_mu)
	if !_state.world_ready || _state.current_world != w || _state.current_world_id != world_id || world_id == 0 || _state.current_rb_pool != rb_pool {
		if need_rlock do sync.rw_mutex_shared_unlock(&_state.query_rw_mu)
		_ensure_world(w)
		if need_rlock do sync.rw_mutex_shared_lock(&_state.query_rw_mu)
	}
	defer if need_rlock do sync.rw_mutex_shared_unlock(&_state.query_rw_mu)

	if !_state.world_ready || _state.world == nil || max_distance <= 1e-4 do return {}, false

	dir_n := linalg.normalize0(direction)
	if linalg.length2(dir_n) < 1e-6 do return {}, false

	ignore_ctx := _Ray_Ignore_Ctx{
		world         = w,
		ignore_owner  = ignore_owner,
		ignore_owner2 = ignore_owner2,
		query_mask    = mask,
	}

	h, hit_ok := sdf.sdf_sphere_cast(
		_state.world,
		origin,
		dir_n,
		radius,
		max_distance,
		sdf.Collision_Mask(u32(mask)),
		sdf.SDF_INVALID_BODY,
		_ray_filter_proc,
		&ignore_ctx,
	)
	if !hit_ok do return {}, false

	bid := body_id_from_sdf(h.body_id)
	owner := h.owner
	if owner == {} {
		if mapped, mok := _state.body_owner[bid]; mok {
			owner = mapped
		}
	}
	ch := Collision_Channel(min(u8(h.channel), u8(NUM_LAYERS - 1)))
	hit = Raycast_Hit{
		body_id   = bid,
		owner     = owner,
		layer     = ObjectLayer(ch),
		channel   = ch,
		position  = h.position,
		normal    = h.normal,
		distance  = h.distance,
		fraction  = clamp(h.distance / max_distance, f32(0.0), f32(1.0)),
		sub_shape = 0,
	}
	return hit, true
}

// Fast any-hit line-of-sight query: returns `true` when the segment `from -> to` is unobstructed
// (early-outs on the very first blocking hit!).
raycast_line_of_sight :: proc(
	from:          [3]f32,
	to:            [3]f32,
	mask:          Collision_Mask = MASK_VISION_LOS,
	ignore_owner:  engine.Transform_Handle = {},
	ignore_owner2: engine.Transform_Handle = {},
) -> bool {
	delta := to - from
	dist := linalg.length(delta)
	if dist <= 1e-4 do return true
	dir_n := delta / dist

	w := engine.ctx_world()
	world_id := w.id if w != nil else 0
	rb_pool := rawptr(rigidbodies(w)) if w != nil else nil
	need_rlock := !_tls_write_lock_held
	if need_rlock do sync.rw_mutex_shared_lock(&_state.query_rw_mu)
	if !_state.world_ready || _state.current_world != w || _state.current_world_id != world_id || world_id == 0 || _state.current_rb_pool != rb_pool {
		if need_rlock do sync.rw_mutex_shared_unlock(&_state.query_rw_mu)
		_ensure_world(w)
		if need_rlock do sync.rw_mutex_shared_lock(&_state.query_rw_mu)
	}
	defer if need_rlock do sync.rw_mutex_shared_unlock(&_state.query_rw_mu)
	if !_state.world_ready || _state.world == nil do return true

	ignore_ctx := _Ray_Ignore_Ctx{
		world         = w,
		ignore_owner  = ignore_owner,
		ignore_owner2 = ignore_owner2,
		query_mask    = mask,
	}
	_, blocked := sdf.sdf_raycast(
		_state.world,
		from,
		dir_n,
		dist,
		sdf.Collision_Mask(u32(mask)),
		sdf.SDF_INVALID_BODY,
		_ray_filter_proc,
		&ignore_ctx,
		any_hit = true,
	)
	return !blocked
}

// Zero-allocation multi-hit raycast returning all hits sorted ascending by distance into `out`.
raycast_all_masked :: proc(
	origin:        [3]f32,
	direction:     [3]f32,
	max_distance:  f32,
	mask:          Collision_Mask,
	ignore_owner:  engine.Transform_Handle,
	out:           []Raycast_Hit,
	ignore_owner2: engine.Transform_Handle = {},
) -> int {
	if len(out) == 0 || max_distance <= 1e-4 do return 0
	dir_n := linalg.normalize0(direction)
	if linalg.length2(dir_n) < 1e-6 do return 0

	w := engine.ctx_world()
	world_id := w.id if w != nil else 0
	rb_pool := rawptr(rigidbodies(w)) if w != nil else nil
	need_rlock := !_tls_write_lock_held
	if need_rlock do sync.rw_mutex_shared_lock(&_state.query_rw_mu)
	if !_state.world_ready || _state.current_world != w || _state.current_world_id != world_id || world_id == 0 || _state.current_rb_pool != rb_pool {
		if need_rlock do sync.rw_mutex_shared_unlock(&_state.query_rw_mu)
		_ensure_world(w)
		if need_rlock do sync.rw_mutex_shared_lock(&_state.query_rw_mu)
	}
	defer if need_rlock do sync.rw_mutex_shared_unlock(&_state.query_rw_mu)
	if !_state.world_ready || _state.world == nil do return 0

	ignore_ctx := _Ray_Ignore_Ctx{
		world         = w,
		ignore_owner  = ignore_owner,
		ignore_owner2 = ignore_owner2,
		query_mask    = mask,
	}
	stack_hits: [64]sdf.SDF_Raycast_Hit
	sdf_buf: []sdf.SDF_Raycast_Hit = stack_hits[:len(out)] if len(out) <= len(stack_hits) else make([]sdf.SDF_Raycast_Hit, min(len(out), 1024), context.temp_allocator)
	n := sdf.sdf_raycast_all(
		_state.world,
		origin,
		dir_n,
		max_distance,
		sdf_buf,
		sdf.Collision_Mask(u32(mask)),
		sdf.SDF_INVALID_BODY,
		_ray_filter_proc,
		&ignore_ctx,
	)
	for i in 0 ..< n {
		h := sdf_buf[i]
		bid := body_id_from_sdf(h.body_id)
		owner := h.owner
		if owner == {} {
			if mapped, mok := _state.body_owner[bid]; mok do owner = mapped
		}
		ch := Collision_Channel(min(u8(h.channel), u8(NUM_LAYERS - 1)))
		out[i] = Raycast_Hit{
			body_id  = bid,
			owner    = owner,
			layer    = ObjectLayer(ch),
			channel  = ch,
			position = h.position,
			normal   = h.normal,
			distance = h.distance,
			fraction = clamp(h.distance / max_distance, f32(0.0), f32(1.0)),
		}
	}
	return n
}

capsule_cast_masked :: proc(
	p0, p1:        [3]f32,
	radius:        f32,
	direction:     [3]f32,
	max_distance:  f32 = 1000.0,
	mask:          Collision_Mask = MASK_WEAPON_TRACE,
	ignore_owner:  engine.Transform_Handle = {},
	ignore_owner2: engine.Transform_Handle = {},
) -> (hit: Raycast_Hit, ok: bool) {
	if radius <= 1e-4 {
		return raycast_masked((p0 + p1) * 0.5, direction, max_distance, mask, ignore_owner, ignore_owner2)
	}
	w := engine.ctx_world()
	world_id := w.id if w != nil else 0
	rb_pool := rawptr(rigidbodies(w)) if w != nil else nil
	need_rlock := !_tls_write_lock_held
	if need_rlock do sync.rw_mutex_shared_lock(&_state.query_rw_mu)
	if !_state.world_ready || _state.current_world != w || _state.current_world_id != world_id || world_id == 0 || _state.current_rb_pool != rb_pool {
		if need_rlock do sync.rw_mutex_shared_unlock(&_state.query_rw_mu)
		_ensure_world(w)
		if need_rlock do sync.rw_mutex_shared_lock(&_state.query_rw_mu)
	}
	defer if need_rlock do sync.rw_mutex_shared_unlock(&_state.query_rw_mu)
	if !_state.world_ready || _state.world == nil || max_distance <= 1e-4 do return {}, false

	dir_n := linalg.normalize0(direction)
	if linalg.length2(dir_n) < 1e-6 do return {}, false

	ignore_ctx := _Ray_Ignore_Ctx{
		world         = w,
		ignore_owner  = ignore_owner,
		ignore_owner2 = ignore_owner2,
		query_mask    = mask,
	}
	h, hit_ok := sdf.sdf_capsule_cast(
		_state.world,
		p0, p1,
		radius,
		dir_n,
		max_distance,
		sdf.Collision_Mask(u32(mask)),
		sdf.SDF_INVALID_BODY,
		_ray_filter_proc,
		&ignore_ctx,
	)
	if !hit_ok do return {}, false

	bid := body_id_from_sdf(h.body_id)
	owner := h.owner
	if owner == {} {
		if mapped, mok := _state.body_owner[bid]; mok do owner = mapped
	}
	ch := Collision_Channel(min(u8(h.channel), u8(NUM_LAYERS - 1)))
	hit = Raycast_Hit{
		body_id  = bid,
		owner    = owner,
		layer    = ObjectLayer(ch),
		channel  = ch,
		position = h.position,
		normal   = h.normal,
		distance = h.distance,
		fraction = clamp(h.distance / max_distance, f32(0.0), f32(1.0)),
	}
	return hit, true
}

// --- Fixed step -----------------------------------------------------------------

@(private = "file")
_clear_frame_events :: proc() {
	clear(&_state.contact_begin)
	clear(&_state.contact_end)
	clear(&_state.sensor_begin)
	clear(&_state.sensor_end)
	clear(&_state.frame_hits)
	clear(&_state.frame_overlaps)
}

// Runs once per render frame BEFORE Blueprint (`-15`) and user `@(update)` (`0`).
// On >60 FPS frames where 0 fixed substeps ran, clears the previous frame's events so
// scripts never see stale duplicate hits/overlaps. On frames where 1..N fixed substeps
// ran, keeps all accumulated substep events intact and arms clearing for the next frame.
@(update={order=-90})
_physics_frame_events_prepare :: proc(dt: f32) {
	if !_state.world_ready do return
	if !_state.stepped_this_frame {
		_clear_frame_events()
	}
	_state.stepped_this_frame = false
	_state.events_ready_for_clear = true
}

@(fixed_update={order=1000})
physics_step :: proc(fixed_dt: f32) {
	prev_alloc := context.allocator
	context.allocator = runtime.default_allocator()
	defer context.allocator = prev_alloc
	w := engine.ctx_world()
	_ensure_world(w)
	if !_state.world_ready || _state.world == nil do return
	engine.world_scrub_non_finite_transforms(w)
	_settings_sync()

	step_dt := fixed_dt if engine.fixed_in_tick() else fixed_dt * engine.time_scale()

	if !engine.fixed_in_tick() || _state.events_ready_for_clear {
		_clear_frame_events()
		_state.events_ready_for_clear = false
	}
	_state.stepped_this_frame = true

	wlock := _acquire_physics_write()

	_sync_static_colliders(w)
	if step_dt <= 1e-6 {
		_release_physics_write(wlock)
		return
	}
	_sync_bodies(w, step_dt)
	_sync_joints(w)
	_sync_ropes(w)
	gravity_fields_step(w)

	sub := clamp(physics3d_settings.collision_steps, 1, 8)
	_state.world.config.si_substeps = sub
	_state.world.config.substeps = max(4, sub * 2)
	_state.world.config.contact_margin = clamp(physics3d_settings.contact_tolerance, 0.001, 0.1)

	crash_journal.enter_unrecoverable_zone()
	sdf.sdf_world_step(_state.world, step_dt)
	crash_journal.leave_unrecoverable_zone()

	_step_joints(w)
	_post_step_ropes(w)
	_write_back(w)
	// Release write lock before event drain & ECS time-dilation pass so concurrent
	// audio/EQS raycast threads don't stall behind ECS work.
	_release_physics_write(wlock)

	prev_sb := len(_state.sensor_begin)
	prev_se := len(_state.sensor_end)
	_drain_sdf_events()
	wall_dt := (engine.fixed_dt() / max(engine.time_scale(), f32(1.0))) if engine.fixed_in_tick() else fixed_dt
	time_dilation_volumes_step(w, wall_dt, _state.sensor_begin[prev_sb:], _state.sensor_end[prev_se:], true)
}

@(private = "file")
_resolve_sdf_owner :: #force_inline proc(sid: u32) -> engine.Transform_Handle {
	if sid == sdf.SDF_INVALID_BODY || int(sid) >= len(_state.world.bodies) do return {}
	b := &_state.world.bodies[sid]
	if b.owner != {} do return b.owner
	if mapped, ok := _state.body_owner[body_id_from_sdf(sid)]; ok {
		return mapped
	}
	return {}
}

@(private = "file")
_drain_sdf_events :: proc() {
	if _state.world == nil do return
	for ev in _state.world.contact_begin {
		ah := _resolve_sdf_owner(ev.body_a)
		bh := _resolve_sdf_owner(ev.body_b)
		if ah != {} && bh != {} {
			append(&_state.contact_begin, Contact{a = ah, b = bh})
			append(&_state.frame_hits, Physics_Hit_Event{
				a            = ah,
				b            = bh,
				point        = ev.point,
				normal       = ev.normal,
				rel_velocity = ev.rel_velocity,
				impulse      = ev.impulse,
				penetration  = ev.penetration,
				channel_a    = Collision_Channel(min(ev.channel_a, u8(NUM_LAYERS - 1))),
				channel_b    = Collision_Channel(min(ev.channel_b, u8(NUM_LAYERS - 1))),
			})
		}
	}
	for ev in _state.world.contact_end {
		ah := _resolve_sdf_owner(ev.body_a)
		if ah == {} do ah = ev.owner_a
		bh := _resolve_sdf_owner(ev.body_b)
		if bh == {} do bh = ev.owner_b
		if ah != {} && bh != {} {
			append(&_state.contact_end, Contact{a = ah, b = bh})
		}
	}
	for ev in _state.world.sensor_begin {
		ah := _resolve_sdf_owner(ev.body_a)
		bh := _resolve_sdf_owner(ev.body_b)
		if ah != {} && bh != {} {
			append(&_state.sensor_begin, Contact{a = ah, b = bh})
			append(&_state.frame_overlaps, Physics_Overlap_Event{
				trigger = ah,
				other   = bh,
				entered = true,
				point   = ev.point,
				normal  = ev.normal,
			})
		}
	}
	for ev in _state.world.sensor_end {
		ah := _resolve_sdf_owner(ev.body_a)
		if ah == {} do ah = ev.owner_a
		bh := _resolve_sdf_owner(ev.body_b)
		if bh == {} do bh = ev.owner_b
		if ah != {} && bh != {} {
			append(&_state.sensor_end, Contact{a = ah, b = bh})
			append(&_state.frame_overlaps, Physics_Overlap_Event{
				trigger = ah,
				other   = bh,
				entered = false,
				point   = ev.point,
				normal  = ev.normal,
			})
		}
	}
}

@(private = "file")
_audio_occlusion_raycast_threadsafe :: proc(origin: [3]f32, direction: [3]f32, max_dist: f32) -> bool {
	need_rlock := !_tls_write_lock_held
	if need_rlock do sync.rw_mutex_shared_lock(&_state.query_rw_mu)
	defer if need_rlock do sync.rw_mutex_shared_unlock(&_state.query_rw_mu)

	if !_state.world_ready || _state.world == nil || max_dist <= 1e-4 do return false
	dir_n := linalg.normalize0(direction)
	if linalg.length2(dir_n) < 1e-6 do return false
	_, ok := sdf.sdf_raycast(_state.world, origin, dir_n, max_dist, sdf.Collision_Mask(u32(CHANNEL_SOLID_WORLD)), any_hit = true)
	return ok
}

@(private = "file")
_eqs_raycast_threadsafe :: proc(origin: [3]f32, dir: [3]f32, max_dist: f32, solid_only: bool) -> (hit: bool, dist: f32, hit_pos: [3]f32, hit_normal: [3]f32) {
	need_rlock := !_tls_write_lock_held
	if need_rlock do sync.rw_mutex_shared_lock(&_state.query_rw_mu)
	defer if need_rlock do sync.rw_mutex_shared_unlock(&_state.query_rw_mu)

	if !_state.world_ready || _state.world == nil || max_dist <= 1e-4 {
		return false, max_dist, {}, {}
	}
	dir_n := linalg.normalize0(dir)
	if linalg.length2(dir_n) < 1e-6 {
		return false, max_dist, {}, {}
	}

	mask := sdf.Collision_Mask(u32(CHANNEL_SOLID_WORLD if solid_only else (CHANNEL_SOLID_WORLD | CHANNEL_DYNAMIC_BODY | CHANNEL_CHARACTER)))
	h, ok := sdf.sdf_raycast(_state.world, origin, dir_n, max_dist, mask)
	if !ok {
		return false, max_dist, {}, {}
	}
	return true, h.distance, h.position, h.normal
}

@(private = "file")
_world_sdf_physics_query_threadsafe :: proc(p: [3]f32) -> (dist: f32, grad: [3]f32, ok: bool) {
	need_rlock := !_tls_write_lock_held
	if need_rlock do sync.rw_mutex_shared_lock(&_state.query_rw_mu)
	defer if need_rlock do sync.rw_mutex_shared_unlock(&_state.query_rw_mu)

	sw := _state.world
	if !_state.world_ready || sw == nil || len(sw.bodies) == 0 do return 100.0, {0, 1, 0}, false

	best_d := f32(100.0)
	best_g := [3]f32{0, 1, 0}
	found := false
	for &b in sw.bodies {
		if !b.active || b.is_trigger || b.body_type == .Dynamic || b.channel != .Solid_World do continue
		found = true
		bmin := b.world_aabb_min
		bmax := b.world_aabb_max
		c := (bmin + bmax) * 0.5
		h := (bmax - bmin) * 0.5
		q := [3]f32{abs(p.x - c.x) - h.x, abs(p.y - c.y) - h.y, abs(p.z - c.z) - h.z}
		aabb_d := linalg.length([3]f32{max(q.x, f32(0)), max(q.y, f32(0)), max(q.z, f32(0))}) + min(max(q.x, max(q.y, q.z)), f32(0))
		if aabb_d >= best_d do continue
		d, g := sdf.sdf_eval_world(&b, p)
		if d < best_d {
			best_d = d
			best_g = g
		}
	}
	return best_d, best_g, found
}

@(private = "file")
_world_sdf_is_dynamic_body :: proc(h: engine.Transform_Handle) -> bool {
	w := engine.ctx_world()
	if w == nil || h == {} do return false
	cur := h
	for depth := 0; depth < 32 && cur != {}; depth += 1 {
		if t := engine.pool_get(&w.transforms, engine.Handle(cur)); t != nil {
			if _, rb_ptr := engine.transform_get_comp(cur, Rigidbody); rb_ptr != nil {
				rb := cast(^Rigidbody)rb_ptr
				if rb.enabled && !rb.is_kinematic {
					return true
				}
			}
			cur = engine.Transform_Handle(t.parent.handle)
		} else {
			break
		}
	}
	return false
}

physics_shutdown :: proc(touch_world_pools := true) {
	engine.register_audio_occlusion_raycast(nil)
	engine.eqs_register_physics_bridge({})
	engine.world_sdf_register_physics_query(nil)
	engine.world_sdf_register_dynamic_filter(nil)
	engine.playtest_capture_register_physics_provider(nil, nil)

	rope_meshes := make([dynamic]engine.Asset_GUID, 0, 8, context.temp_allocator)
	{
		wlock := _acquire_physics_write()
		defer _release_physics_write(wlock)
		time_dilation_volumes_shutdown()
		if !_state.world_ready do return

		if touch_world_pools && _state.current_world != nil && _state.world != nil {
			if jpool := physics_joint3_ds(_state.current_world); jpool != nil {
				jit := engine.pool_iterator(jpool)
				for j, _ in engine.pool_next(&jit) {
					_destroy_joint_runtime(j)
				}
			}
			if rpool2 := physics_rope3_ds(_state.current_world); rpool2 != nil {
				rpit := engine.pool_iterator(rpool2)
				for rp, _ in engine.pool_next(&rpit) {
					// Clear physics state under write lock, but defer GPU mesh removal until AFTER unlock
					// to preserve lock ordering (never hold `query_rw_mu` across `mesh_remove_procedural`).
					if rp.is_bound && rp.cable_id != sdf.SDF_INVALID_BODY && rp.bound_world_gen == _state.world_generation {
						sdf.sdf_remove_cable(_state.world, rp.cable_id)
					}
					if rp.mesh_uploaded && !engine.asset_guid_is_empty(rp.mesh_guid) {
						append(&rope_meshes, rp.mesh_guid)
					}
					rp.cable_id = sdf.SDF_INVALID_BODY
					rp.is_bound = false
					rp.bound_world_gen = 0
					rp.bound_segments = 0
					rp.bound_start_body = 0
					rp.bound_end_body = 0
					rp.is_cut = false
					rp.cut_count = 0
					rp.wrapped_length = 0
					rp.current_tension = 0
					rp.mesh_uploaded = false
					rp.last_visual_hash = 0
				}
			}
			if rpool := rigidbodies(_state.current_world); rpool != nil {
				rit := engine.pool_iterator(rpool)
				for rb, _ in engine.pool_next(&rit) {
					rb.body = 0
					rb.has_synced_transform = false
					rb.has_prev_pose = false
				}
			}
			if bp := box_colliders(_state.current_world); bp != nil {
				bit := engine.pool_iterator(bp)
				for c, _ in engine.pool_next(&bit) {
					c.static_body = 0
					c.has_built_shape = false
				}
			}
			if sp := sphere_colliders(_state.current_world); sp != nil {
				sit := engine.pool_iterator(sp)
				for c, _ in engine.pool_next(&sit) {
					c.static_body = 0
					c.has_built_shape = false
				}
			}
			if cp := capsule_colliders(_state.current_world); cp != nil {
				cit2 := engine.pool_iterator(cp)
				for c, _ in engine.pool_next(&cit2) {
					c.static_body = 0
					c.has_built_shape = false
				}
			}
			if cylp := cylinder_colliders(_state.current_world); cylp != nil {
				cyl_it := engine.pool_iterator(cylp)
				for c, _ in engine.pool_next(&cyl_it) {
					c.static_body = 0
					c.has_built_shape = false
				}
			}
			if mp := mesh_colliders(_state.current_world); mp != nil {
				mit := engine.pool_iterator(mp)
				for c, _ in engine.pool_next(&mit) {
					c.static_body = 0
					c.has_built_shape = false
				}
			}
		}

		prev_alloc := context.allocator
		context.allocator = runtime.default_allocator()
		defer context.allocator = prev_alloc

		if _state.world != nil {
			sdf.sdf_world_destroy(_state.world, runtime.default_allocator())
			_state.world = nil
		}
		for _, bm in _state.owned_brickmaps {
			sdf.sdf_brickmap_destroy(bm, runtime.default_allocator())
		}
		for _, cp in _state.owned_convexes {
			sdf.sdf_convex_proxy_destroy(cp, runtime.default_allocator())
		}
		delete(_state.owned_brickmaps)
		delete(_state.owned_convexes)
		delete(_state.body_owner)
		delete(_state.contact_begin)
		delete(_state.contact_end)
		delete(_state.sensor_begin)
		delete(_state.sensor_end)
		delete(_state.frame_hits)
		delete(_state.frame_overlaps)
		_state.owned_brickmaps = nil
		_state.owned_convexes = nil
		_state.body_owner = nil
		_state.contact_begin = nil
		_state.contact_end = nil
		_state.sensor_begin = nil
		_state.sensor_end = nil
		_state.frame_hits = nil
		_state.frame_overlaps = nil
		_state.events_ready_for_clear = false
		_state.stepped_this_frame = false
		_state.world_ready = false
		_state.current_world = nil
		_state.current_world_id = 0
		_state.current_rb_pool = nil
	}
	for guid in rope_meshes {
		engine.mesh_remove_procedural(guid)
	}
}

@(phase={key=ExitingPlayMode})
physics3d_exiting_play_mode :: proc() {
	physics_shutdown()
}

@(phase={key=Shutdown})
physics3d_shutdown :: proc() {
	physics3d_gizmo_cache_shutdown()
	physics_shutdown()
}

@(private = "file")
_physics3d_on_mesh_reimported :: proc(guid: engine.Asset_GUID) {
	if engine.asset_guid_is_empty(guid) do return
	physics3d_gizmo_cache_invalidate_mesh(guid)

	wlock := physics_write_lock()
	defer physics_write_unlock(wlock)

	// Invalidate live MeshCollider bodies referencing `guid` BEFORE freeing shared brickmaps
	// so no SDF_Body retains a dangling brickmap pointer.
	if w := engine.ctx_world(); w != nil {
		if mp := mesh_colliders(w); mp != nil {
			it := engine.pool_iterator(mp)
			for c, _ in engine.pool_next(&it) {
				pptr, ok := resolve_mesh_collider_pptr(w, c)
				if c.last_mesh_guid != guid && (!ok || pptr.guid != guid) do continue
				c.has_built_shape = false
				if is_body_valid(c.static_body) {
					_destroy_body(&c.static_body)
				}
			}
		}
		if rbp := rigidbodies(w); rbp != nil {
			it := engine.pool_iterator(rbp)
			for rb, _ in engine.pool_next(&it) {
				if is_body_valid(rb.body) {
					sig, dirty := _rb_collider_signature(w, rb.owner, !rb.is_kinematic)
					if dirty || sig != rb.cached_collider_sig {
						_destroy_body(&rb.body)
						rb.cached_collider_sig = 0
					}
				}
			}
		}
	}

	if len(_state.owned_brickmaps) > 0 {
		alloc := runtime.default_allocator()
		to_del := make([dynamic]_Mesh_Brickmap_Key, 0, 8, context.temp_allocator)
		for k in _state.owned_brickmaps {
			if k.guid == guid do append(&to_del, k)
		}
		orphan_ids := make([dynamic]u32, 0, 8, context.temp_allocator)
		for k in to_del {
			if bm, ok := _state.owned_brickmaps[k]; ok {
				if bm != nil {
					if _state.world != nil {
						clear(&orphan_ids)
						sdf.sdf_world_remove_bodies_referencing_brickmap(_state.world, bm, &orphan_ids)
						for sid in orphan_ids {
							delete_key(&_state.body_owner, body_id_from_sdf(sid))
						}
					}
					sdf.sdf_brickmap_destroy(bm, alloc)
				}
				delete_key(&_state.owned_brickmaps, k)
			}
		}
	}
}

@(phase={key=Init})
physics3d_nav_init :: proc() {
	engine.nav_register_geometry_provider(_physics3d_nav_geometry_provider)
	engine.asset_pipeline_add_reimport_hook(_physics3d_on_mesh_reimported)
}

@(private = "file")
_emit_nav_obb_tris :: proc(center, half: [3]f32, rot: quaternion128, qmin, qmax: [3]f32, emit: engine.Nav_Geometry_Emit_Proc, emit_user: rawptr) {
	rx := linalg.quaternion128_mul_vector3(rot, [3]f32{half.x, 0, 0})
	ry := linalg.quaternion128_mul_vector3(rot, [3]f32{0, half.y, 0})
	rz := linalg.quaternion128_mul_vector3(rot, [3]f32{0, 0, half.z})
	ext := [3]f32{
		abs(rx.x) + abs(ry.x) + abs(rz.x),
		abs(rx.y) + abs(ry.y) + abs(rz.y),
		abs(rx.z) + abs(ry.z) + abs(rz.z),
	}
	if center.x + ext.x < qmin.x || center.x - ext.x > qmax.x ||
	   center.z + ext.z < qmin.z || center.z - ext.z > qmax.z {
		return
	}
	v := [8][3]f32{
		center - rx - ry - rz,
		center + rx - ry - rz,
		center + rx + ry - rz,
		center - rx + ry - rz,
		center - rx - ry + rz,
		center + rx - ry + rz,
		center + rx + ry + rz,
		center - rx + ry + rz,
	}
	emit(emit_user, v[3], v[7], v[6])
	emit(emit_user, v[3], v[6], v[2])
	emit(emit_user, v[0], v[1], v[5])
	emit(emit_user, v[0], v[5], v[4])
	emit(emit_user, v[4], v[5], v[6]); emit(emit_user, v[4], v[6], v[7])
	emit(emit_user, v[1], v[0], v[3]); emit(emit_user, v[1], v[3], v[2])
	emit(emit_user, v[0], v[4], v[7]); emit(emit_user, v[0], v[7], v[3])
	emit(emit_user, v[5], v[1], v[2]); emit(emit_user, v[5], v[2], v[6])
}

@(private = "file")
_collider_is_dynamic_rb :: proc(w: ^engine.World, owner: engine.Transform_Handle) -> bool {
	body_owner, is_rb := _ancestor_body_owner(w, owner)
	if !is_rb do return false
	rb_pool := rigidbodies(w)
	if rb_pool == nil do return false
	if _, rb := engine.transform_get_comp(body_owner, Rigidbody); rb != nil {
		return !rb.is_kinematic
	}
	return false
}

@(private = "file")
_entity_has_static_mesh_for_nav :: proc(w: ^engine.World, owner: engine.Transform_Handle) -> bool {
	if _, nav := engine.transform_get_comp(owner, engine.NavMeshAgent); nav != nil {
		return true // Skip patrol/NPC agents entirely from static nav baking
	}
	_, mr := engine.transform_get_comp(owner, engine.MeshRenderer)
	if mr == nil || !mr.enabled do return false
	if mr.mobility != .Static do return true // Skip dynamic/movable renderers' colliders too
	_, mf := engine.transform_get_comp(owner, engine.MeshFilter)
	return mf != nil && !engine.asset_guid_is_empty(mf.mesh.guid)
}

@(private = "file")
_physics3d_nav_geometry_provider :: proc(
	w:         ^engine.World,
	aabb_min:  [3]f32,
	aabb_max:  [3]f32,
	emit:      engine.Nav_Geometry_Emit_Proc,
	emit_user: rawptr,
) {
	if w == nil || emit == nil do return
	_nav_skip_owner :: #force_inline proc(w: ^engine.World, owner: engine.Transform_Handle) -> bool {
		if !engine.transform_active_in_hierarchy(owner) do return true
		if _collider_is_dynamic_rb(w, owner) do return true
		if owner_has_active_csg_volume != nil && owner_has_active_csg_volume(w, owner) do return true
		return _entity_has_static_mesh_for_nav(w, owner)
	}
	if bp := box_colliders(w); bp != nil {
		it := engine.pool_iterator(bp)
		for c, _ in engine.pool_next(&it) {
			if !c.enabled || c.is_trigger || _nav_skip_owner(w, c.owner) do continue
			s := collider_scale(c.owner)
			sz, ctr := box_scaled(c, s)
			tw := engine.transform_world(c.owner)
			cw_q := _world_quat(tw.rotation)
			wc := tw.position + linalg.quaternion128_mul_vector3(cw_q, ctr)
			wq := linalg.normalize(cw_q * _world_quat(c.rotation))
			_emit_nav_obb_tris(wc, sz * 0.5, wq, aabb_min, aabb_max, emit, emit_user)
		}
	}
	if sp := sphere_colliders(w); sp != nil {
		it := engine.pool_iterator(sp)
		for c, _ in engine.pool_next(&it) {
			if !c.enabled || c.is_trigger || _nav_skip_owner(w, c.owner) do continue
			s := collider_scale(c.owner)
			r, ctr := sphere_scaled(c, s)
			tw := engine.transform_world(c.owner)
			cw_q := _world_quat(tw.rotation)
			wc := tw.position + linalg.quaternion128_mul_vector3(cw_q, ctr)
			_emit_nav_obb_tris(wc, {r, r, r}, cw_q, aabb_min, aabb_max, emit, emit_user)
		}
	}
	if cp := capsule_colliders(w); cp != nil {
		it := engine.pool_iterator(cp)
		for c, _ in engine.pool_next(&it) {
			if !c.enabled || c.is_trigger || _nav_skip_owner(w, c.owner) do continue
			s := collider_scale(c.owner)
			r, h, ctr := capsule_scaled(c, s)
			tw := engine.transform_world(c.owner)
			cw_q := _world_quat(tw.rotation)
			wc := tw.position + linalg.quaternion128_mul_vector3(cw_q, ctr)
			wq := linalg.normalize(cw_q * _world_quat(c.rotation) * _capsule_rot(c.direction))
			_emit_nav_obb_tris(wc, {r, max(h * 0.5, r), r}, wq, aabb_min, aabb_max, emit, emit_user)
		}
	}
	if cylp := cylinder_colliders(w); cylp != nil {
		it := engine.pool_iterator(cylp)
		for c, _ in engine.pool_next(&it) {
			if !c.enabled || c.is_trigger || _nav_skip_owner(w, c.owner) do continue
			s := collider_scale(c.owner)
			r, h, ctr := cylinder_scaled(c, s)
			tw := engine.transform_world(c.owner)
			cw_q := _world_quat(tw.rotation)
			wc := tw.position + linalg.quaternion128_mul_vector3(cw_q, ctr)
			wq := linalg.normalize(cw_q * _world_quat(c.rotation) * _capsule_rot(c.direction))
			_emit_nav_obb_tris(wc, {r, max(h * 0.5, 0.01), r}, wq, aabb_min, aabb_max, emit, emit_user)
		}
	}
	if mp := mesh_colliders(w); mp != nil {
		it := engine.pool_iterator(mp)
		for c, _ in engine.pool_next(&it) {
			if !c.enabled || c.is_trigger || _nav_skip_owner(w, c.owner) do continue
			pptr, ok := resolve_mesh_collider_pptr(w, c)
			if !ok do continue
			tmp_mf := engine.MeshFilter{mesh = pptr}
			s := collider_scale(c.owner)
			tw := engine.transform_world(c.owner)
			cw_q := _world_quat(tw.rotation)
			wc := tw.position + linalg.quaternion128_mul_vector3(cw_q, c.center * s)
			wq := linalg.normalize(cw_q * _world_quat(c.rotation))

			if part, part_ok := engine.mesh_filter_part(&tmp_mf); part_ok {
				if bmin, bmax, b_ok := engine.mesh_local_bounds(pptr.guid, part); b_ok && bmin != bmax {
					lo := linalg.min(bmin * s, bmax * s)
					hi := linalg.max(bmin * s, bmax * s)
					wmin := [3]f32{max(f32), max(f32), max(f32)}
					wmax := [3]f32{min(f32), min(f32), min(f32)}
					for ci in 0 ..< 8 {
						corner := [3]f32{
							(ci & 1) != 0 ? hi.x : lo.x,
							(ci & 2) != 0 ? hi.y : lo.y,
							(ci & 4) != 0 ? hi.z : lo.z,
						}
						wp := wc + linalg.quaternion128_mul_vector3(wq, corner)
						wmin.x = min(wmin.x, wp.x); wmin.y = min(wmin.y, wp.y); wmin.z = min(wmin.z, wp.z)
						wmax.x = max(wmax.x, wp.x); wmax.y = max(wmax.y, wp.y); wmax.z = max(wmax.z, wp.z)
					}
					if wmax.x < aabb_min.x || wmin.x > aabb_max.x ||
					   wmax.y < aabb_min.y || wmin.y > aabb_max.y ||
					   wmax.z < aabb_min.z || wmin.z > aabb_max.z {
						continue
					}
				}
			}

			verts, inds, g_ok := engine.mesh_read_cpu_geometry(&tmp_mf, context.temp_allocator)
			if !g_ok || len(verts) < 3 || len(inds) < 3 do continue
			flip_w := (s.x * s.y * s.z) < 0
			tri_count := len(inds) / 3
			for ti in 0 ..< tri_count {
				i0 := int(inds[ti * 3 + 0])
				i1 := int(inds[ti * 3 + 1])
				i2 := int(inds[ti * 3 + 2])
				if i0 >= len(verts) || i1 >= len(verts) || i2 >= len(verts) do continue
				p0 := wc + linalg.quaternion128_mul_vector3(wq, verts[i0].position * s)
				p1 := wc + linalg.quaternion128_mul_vector3(wq, verts[i1].position * s)
				p2 := wc + linalg.quaternion128_mul_vector3(wq, verts[i2].position * s)
				if flip_w {
					emit(emit_user, p0, p2, p1)
				} else {
					emit(emit_user, p0, p1, p2)
				}
			}
		}
	}
}

_ensure_world :: proc(w: ^engine.World) {
	wlock := _acquire_physics_write()
	defer _release_physics_write(wlock)
	world_id := w.id if w != nil else 0
	rb_pool := rawptr(rigidbodies(w)) if w != nil else nil
	if _state.world_ready {
		if _state.current_world != w || _state.current_world_id != world_id || world_id == 0 || _state.current_rb_pool != rb_pool {
			// Old world pointer may already have been destroyed/freed — never dereference its pools on swap.
			physics_shutdown(touch_world_pools = false)
		} else {
			return
		}
	}
	_settings_sync()
	if !_state.gravity_initialized {
		_state.gravity = GRAVITY_DEFAULT
		_state.gravity_initialized = true
	}

	alloc := runtime.default_allocator()
	cfg := sdf.sdf_fast_config()
	cfg.gravity = _state.gravity
	cfg.use_multithreading = physics3d_settings.async_multithreaded_solver
	cfg.track_contact_events = true
	sub := clamp(physics3d_settings.collision_steps, 1, 8)
	cfg.substeps = max(4, sub * 2)
	cfg.si_substeps = sub
	cfg.si_vel_iterations = 10
	cfg.si_pos_iterations = 3
	cfg.sleep_lin_vel_sq = 0.05 * 0.05
	cfg.sleep_ang_vel_sq = 0.06 * 0.06
	cfg.sleep_delay = 0.45
	cfg.contact_margin = clamp(physics3d_settings.contact_tolerance, 0.001, 0.1)

	_state.world = sdf.sdf_world_create(cfg, alloc)
	_state.body_owner = make(map[BodyID]engine.Transform_Handle, 128, alloc)
	_state.owned_brickmaps = make(map[_Mesh_Brickmap_Key]^sdf.SDF_Brickmap, 32, alloc)
	_state.owned_convexes = make(map[engine.Asset_GUID]^sdf.SDF_Convex_Proxy, 32, alloc)
	_state.contact_begin = make([dynamic]Contact, 0, 64, alloc)
	_state.contact_end = make([dynamic]Contact, 0, 64, alloc)
	_state.sensor_begin = make([dynamic]Contact, 0, 32, alloc)
	_state.sensor_end = make([dynamic]Contact, 0, 32, alloc)
	_state.frame_hits = make([dynamic]Physics_Hit_Event, 0, 64, alloc)
	_state.frame_overlaps = make([dynamic]Physics_Overlap_Event, 0, 32, alloc)
	_state.events_ready_for_clear = false
	_state.stepped_this_frame = false

	_state.current_world = w
	_state.current_world_id = world_id
	_state.current_rb_pool = rb_pool
	_state.world_generation += 1
	_state.world_ready = true

	engine.register_audio_occlusion_raycast(_audio_occlusion_raycast_threadsafe)
	engine.eqs_register_physics_bridge(engine.EQS_Physics_Bridge{
		raycast_threadsafe = _eqs_raycast_threadsafe,
	})
	engine.world_sdf_register_physics_query(_world_sdf_physics_query_threadsafe)
	engine.world_sdf_register_dynamic_filter(_world_sdf_is_dynamic_body)
	engine.playtest_capture_register_physics_provider(_playtest_physics_sample, _playtest_physics_report)
}

@(private = "file")
_playtest_physics_sample :: proc() -> engine.Playtest_Physics_Frame_Stats {
	if !_state.world_ready || _state.world == nil do return {}
	st := _state.world.stats
	return engine.Playtest_Physics_Frame_Stats{
		step_ms          = f32(st.step_ms),
		broadphase_ms    = f32(st.broadphase_ms),
		narrowphase_ms   = f32(st.narrowphase_ms),
		solver_ms        = f32(st.solver_ms),
		active_bodies    = st.active_bodies,
		sleeping_bodies  = st.sleeping_bodies,
		broadphase_pairs = st.broadphase_pairs,
		reduced_contacts = st.reduced_contacts,
	}
}

@(private = "file")
_playtest_physics_report :: proc(allocator := context.temp_allocator) -> string {
	b := strings.builder_make(0, 2048, allocator)
	if !_state.world_ready || _state.world == nil {
		strings.write_string(&b, "[Physics] SDF world not initialized\n")
		return strings.to_string(b)
	}
	sw := _state.world
	st := sw.stats
	fmt.sbprintf(&b, "[Physics] step=%.2fms (bp=%.2f np=%.2f sol=%.2f) pairs=%d contacts=%d->%d active=%d sleeping=%d\n",
		st.step_ms, st.broadphase_ms, st.narrowphase_ms, st.solver_ms,
		st.broadphase_pairs, st.raw_contacts, st.reduced_contacts, st.active_bodies, st.sleeping_bodies)

	kind_cnts: [sdf.SDF_Shape_Kind]int
	Awake_Rec :: struct {
		sid:     u32,
		kind:    sdf.SDF_Shape_Kind,
		pos:     [3]f32,
		v_spd:   f32,
		w_spd:   f32,
		timer:   f32,
		in_c:    bool,
		owner:   engine.Transform_Handle,
	}
	awake := make([dynamic]Awake_Rec, 0, 64, context.temp_allocator)
	for &bd in sw.bodies {
		if !bd.active do continue
		kind_cnts[bd.shape.kind] += 1
		if bd.body_type == .Dynamic && !bd.sleeping {
			append(&awake, Awake_Rec{
				sid   = bd.id,
				kind  = bd.shape.kind,
				pos   = bd.pos,
				v_spd = linalg.length(bd.vel),
				w_spd = linalg.length(bd.ang_vel),
				timer = bd.sleep_timer,
				in_c  = bd.sleep_in_contact,
				owner = bd.owner,
			})
		}
	}
	strings.write_string(&b, "Shapes:")
	for k in sdf.SDF_Shape_Kind {
		if kind_cnts[k] > 0 {
			fmt.sbprintf(&b, " %v=%d", k, kind_cnts[k])
		}
	}
	strings.write_byte(&b, '\n')

	// Partial top-15 sort by highest linear+angular speed
	top_n := min(len(awake), 15)
	for i in 0 ..< top_n {
		best := i
		best_s := awake[i].v_spd + awake[i].w_spd * 0.5
		for j in i + 1 ..< len(awake) {
			s := awake[j].v_spd + awake[j].w_spd * 0.5
			if s > best_s {
				best_s = s
				best = j
			}
		}
		if best != i {
			awake[i], awake[best] = awake[best], awake[i]
		}
	}
	fmt.sbprintf(&b, "Top %d Non-Sleeping Dynamic Bodies (of %d awake):\n", top_n, len(awake))
	w := engine.ctx_world()
	for i in 0 ..< top_n {
		r := awake[i]
		oname := ""
		if w != nil && r.owner != {} {
			if tr := engine.pool_get(&w.transforms, engine.Handle(r.owner)); tr != nil {
				oname = tr.name
			}
		}
		fmt.sbprintf(&b, "  #%2d sid=%4d %-11v pos=(%6.2f,%6.2f,%6.2f) |v|=%6.3f |w|=%6.3f timer=%.2f in_c=%v name=%q\n",
			i + 1, r.sid, r.kind, r.pos.x, r.pos.y, r.pos.z, r.v_spd, r.w_spd, r.timer, r.in_c, oname)
	}
	return strings.to_string(b)
}

// --- Scale & Dimensions (Unity semantics) --------------------------------------

collider_scale :: proc(owner: engine.Transform_Handle) -> [3]f32 {
	tw := engine.transform_world(owner)
	return tw.scale
}

box_scaled :: proc(c: ^BoxCollider, s: [3]f32) -> (size, center: [3]f32) {
	as := [3]f32{abs(s.x), abs(s.y), abs(s.z)}
	return c.size * as, c.center * s
}

sphere_scaled :: proc(c: ^SphereCollider, s: [3]f32) -> (radius: f32, center: [3]f32) {
	return c.radius * max(abs(s.x), abs(s.y), abs(s.z)), c.center * s
}

capsule_scaled :: proc(c: ^CapsuleCollider, s: [3]f32) -> (radius, height: f32, center: [3]f32) {
	as := [3]f32{abs(s.x), abs(s.y), abs(s.z)}
	switch c.direction {
	case .X_Axis: return c.radius * max(as.y, as.z), c.height * as.x, c.center * s
	case .Y_Axis: return c.radius * max(as.x, as.z), c.height * as.y, c.center * s
	case .Z_Axis: return c.radius * max(as.x, as.y), c.height * as.z, c.center * s
	}
	return c.radius, c.height, c.center * s
}

cylinder_scaled :: proc(c: ^CylinderCollider, s: [3]f32) -> (radius, height: f32, center: [3]f32) {
	as := [3]f32{abs(s.x), abs(s.y), abs(s.z)}
	switch c.direction {
	case .X_Axis: return c.radius * max(as.y, as.z), c.height * as.x, c.center * s
	case .Y_Axis: return c.radius * max(as.x, as.z), c.height * as.y, c.center * s
	case .Z_Axis: return c.radius * max(as.x, as.y), c.height * as.z, c.center * s
	}
	return c.radius, c.height, c.center * s
}

_capsule_rot :: proc(dir: Capsule_Direction) -> quaternion128 {
	switch dir {
	case .X_Axis: return linalg.quaternion_angle_axis(f32(math.PI * 0.5), [3]f32{0, 0, 1})
	case .Y_Axis: return quaternion(x = f32(0), y = f32(0), z = f32(0), w = f32(1))
	case .Z_Axis: return linalg.quaternion_angle_axis(f32(math.PI * 0.5), [3]f32{1, 0, 0})
	}
	return quaternion(x = f32(0), y = f32(0), z = f32(0), w = f32(1))
}

_world_quat :: proc(rotation: [4]f32) -> quaternion128 {
	q := rotation
	if linalg.length2(q) < 1e-6 {
		q = {0, 0, 0, 1}
	} else {
		q = linalg.normalize(q)
	}
	return engine.quat_to_native(q)
}

@(private = "file")
_quat_approx_equal :: #force_inline proc(a, b: [4]f32, min_abs_dot: f32 = 0.999995) -> bool {
	d := a.x*b.x + a.y*b.y + a.z*b.z + a.w*b.w
	return abs(d) >= min_abs_dot
}

@(private = "file")
_scale_from_world :: #force_inline proc(tw: engine.Transform_World) -> [3]f32 {
	return tw.scale
}

resolve_mesh_collider_pptr :: proc(w: ^engine.World, c: ^MeshCollider) -> (engine.PPtr, bool) {
	if c == nil do return {}, false
	if !engine.asset_guid_is_empty(c.mesh.guid) {
		return c.mesh, true
	}
	if w == nil || c.owner == {} || !engine.pool_valid(&w.transforms, engine.Handle(c.owner)) {
		return {}, false
	}
	_, mf := engine.transform_get_comp(c.owner, engine.MeshFilter)
	if mf == nil || engine.asset_guid_is_empty(mf.mesh.guid) do return {}, false
	return mf.mesh, true
}

@(private = "file")
_make_box_sdf_shape :: proc(c: ^BoxCollider, s: [3]f32) -> sdf.SDF_Shape {
	size, _ := box_scaled(c, s)
	he := [3]f32{max(size.x * 0.5, 0.005), max(size.y * 0.5, 0.005), max(size.z * 0.5, 0.005)}
	return sdf.SDF_Shape{kind = .Box, half_extents = he, local_aabb_min = -he, local_aabb_max = he}
}

@(private = "file")
_make_sphere_sdf_shape :: proc(c: ^SphereCollider, s: [3]f32) -> sdf.SDF_Shape {
	rad, _ := sphere_scaled(c, s)
	r := max(rad, 0.005)
	return sdf.SDF_Shape{kind = .Sphere, radius = r, local_aabb_min = {-r, -r, -r}, local_aabb_max = {r, r, r}}
}

@(private = "file")
_make_capsule_sdf_shape :: proc(c: ^CapsuleCollider, s: [3]f32) -> sdf.SDF_Shape {
	rad, h, _ := capsule_scaled(c, s)
	r := max(rad, 0.005)
	hh := max(h * 0.5 - r, 0.001)
	return sdf.SDF_Shape{
		kind           = .Capsule,
		radius         = r,
		half_height    = hh,
		local_aabb_min = {-r, -(hh + r), -r},
		local_aabb_max = { r,  (hh + r),  r},
	}
}

@(private = "file")
_make_cylinder_sdf_shape :: proc(c: ^CylinderCollider, s: [3]f32) -> sdf.SDF_Shape {
	rad, h, _ := cylinder_scaled(c, s)
	r := max(rad, 0.005)
	hh := max(h * 0.5, 0.005)
	return sdf.SDF_Shape{
		kind           = .Cylinder,
		radius         = r,
		half_height    = hh,
		local_aabb_min = {-r, -hh, -r},
		local_aabb_max = { r,  hh,  r},
	}
}

@(private = "file")
_make_mesh_sdf_shape :: proc(w: ^engine.World, c: ^MeshCollider, s: [3]f32, force_convex: bool) -> (sdf.SDF_Shape, bool) {
	pptr, ok := resolve_mesh_collider_pptr(w, c)
	if !ok do return {}, false

	tmp_mf := engine.MeshFilter{mesh = pptr}
	verts, inds, g_ok := engine.mesh_read_cpu_geometry(&tmp_mf, context.temp_allocator)
	if !g_ok || len(verts) < 3 do return {}, false

	alloc := runtime.default_allocator()
	use_convex := c.convex || force_convex || len(inds) < 3
	if use_convex {
		pts := make([][3]f32, len(verts), context.temp_allocator)
		for v, i in verts {
			pts[i] = v.position * s
		}
		cp := sdf.sdf_convex_proxy_from_points(pts, alloc)
		if cp == nil do return {}, false
		return sdf.SDF_Shape{
			kind           = .CSG_Convex,
			convex         = cp,
			owns_convex    = true,
			local_aabb_min = cp.aabb_min,
			local_aabb_max = cp.aabb_max,
		}, true
	}

	unit_scale := abs(abs(s.x) - 1.0) < 1e-3 && abs(abs(s.y) - 1.0) < 1e-3 && abs(abs(s.z) - 1.0) < 1e-3
	mirror_mask := (u8(1) if s.x < 0 else 0) | (u8(2) if s.y < 0 else 0) | (u8(4) if s.z < 0 else 0)
	bm_key := _Mesh_Brickmap_Key{guid = pptr.guid, local_id = pptr.local_id, mirror_mask = mirror_mask}
	if unit_scale && pptr.guid != {} {
		if cached, hit := _state.owned_brickmaps[bm_key]; hit && cached != nil {
			return sdf.SDF_Shape{
				kind           = .Mesh_SDF,
				brickmap       = cached,
				owns_brickmap  = false,
				local_aabb_min = cached.aabb_min,
				local_aabb_max = cached.aabb_max,
			}, true
		}
	}

	scaled_pts := make([][3]f32, len(verts), context.temp_allocator)
	for v, i in verts {
		scaled_pts[i] = v.position * s
	}
	bake_inds := inds
	if (s.x * s.y * s.z) < 0 {
		flipped := make([]u32, len(inds), context.temp_allocator)
		for ti := 0; ti + 2 < len(inds); ti += 3 {
			flipped[ti + 0] = inds[ti + 0]
			flipped[ti + 1] = inds[ti + 2]
			flipped[ti + 2] = inds[ti + 1]
		}
		bake_inds = flipped
	}
	bm := sdf.sdf_bake_mesh_brickmap(scaled_pts, bake_inds, 32, 3.0, physics3d_settings.async_multithreaded_solver, alloc)
	if bm == nil do return {}, false

	owns_bm := true
	if unit_scale && pptr.guid != {} {
		_state.owned_brickmaps[bm_key] = bm
		owns_bm = false
	}
	return sdf.SDF_Shape{
		kind           = .Mesh_SDF,
		brickmap       = bm,
		owns_brickmap  = owns_bm,
		local_aabb_min = bm.aabb_min,
		local_aabb_max = bm.aabb_max,
	}, true
}

_Sub_Shape :: struct {
	sdf_sub:  sdf.SDF_Sub_Shape,
	owner:    engine.Transform_Handle,
	channel:  Collision_Channel,
	blocks:   Collision_Mask,
	col_mask: Collision_Mask,
	fric:     f32,
	restit:   f32,
	sensor:   bool,
}

_ancestor_body_owner :: proc(w: ^engine.World, tH: engine.Transform_Handle) -> (body_owner: engine.Transform_Handle, is_rb: bool) {
	cur := tH
	for engine.pool_valid(&w.transforms, engine.Handle(cur)) {
		t := engine.pool_get(&w.transforms, engine.Handle(cur))
		_, idx := engine.transform_find_comp(t, .Rigidbody)
		if idx >= 0 {
			return cur, true
		}
		cur = engine.Transform_Handle(t.parent.handle)
	}
	return tH, false
}

_collect_colliders_for_body :: proc(w: ^engine.World, body_owner: engine.Transform_Handle) -> [dynamic]_Sub_Shape {
	subs := make([dynamic]_Sub_Shape, context.temp_allocator)
	bw := engine.transform_world(body_owner)
	inv_bq := linalg.quaternion_inverse(_world_quat(bw.rotation))

	bt := engine.pool_get(&w.transforms, engine.Handle(body_owner))
	if bt == nil do return subs
	rb_owned, body_has_rb := engine.transform_find_comp(bt, .Rigidbody)
	has_rb := body_has_rb >= 0
	is_dynamic_rb := false
	if has_rb {
		if rb_pool := rigidbodies(w); rb_pool != nil {
			if rb_comp := engine.pool_get(rb_pool, rb_owned.handle); rb_comp != nil {
				is_dynamic_rb = !rb_comp.is_kinematic
			}
		}
	}

	_visit_node :: proc(
		w:             ^engine.World,
		tH:            engine.Transform_Handle,
		bw:            engine.Transform_World,
		inv_bq:        quaternion128,
		is_root:       bool,
		recurse_rb:    bool,
		is_dynamic_rb: bool,
		box_pool:      ^engine.Pool(BoxCollider),
		sphere_pool:   ^engine.Pool(SphereCollider),
		cap_pool:      ^engine.Pool(CapsuleCollider),
		cyl_pool:      ^engine.Pool(CylinderCollider),
		mesh_pool:     ^engine.Pool(MeshCollider),
		subs:          ^[dynamic]_Sub_Shape,
	) {
		if !engine.pool_valid(&w.transforms, engine.Handle(tH)) do return
		t := engine.pool_get(&w.transforms, engine.Handle(tH))
		if t == nil || !t.is_active do return

		if !is_root {
			if _, rb_idx := engine.transform_find_comp(t, .Rigidbody); rb_idx >= 0 do return
		}

		for owned in t.components {
			#partial switch owned.handle.type_key {
			case .BoxCollider:
				if box_pool == nil do continue
				c := engine.pool_get(box_pool, owned.handle)
				if c == nil || !c.enabled do continue
				s := collider_scale(tH)
				sh := _make_box_sdf_shape(c, s)
				c.last_size = c.size
				c.last_scale = s
				c.last_center = c.center
				c.last_rot = c.rotation
				c.last_is_trigger = c.is_trigger
				c.has_built_shape = true
				cw := is_root ? bw : engine.transform_world(tH)
				local_q := _world_quat(c.rotation)
				cw_q := _world_quat(cw.rotation)
				rel_q := linalg.normalize(inv_bq * cw_q * local_q)
				_, center := box_scaled(c, s)
				rel_p := linalg.quaternion128_mul_vector3(inv_bq, cw.position - bw.position) + linalg.quaternion128_mul_vector3(inv_bq * cw_q, center)
				append(subs, _Sub_Shape{
					sdf_sub  = {local_pos = rel_p, local_rot = rel_q, density = max(c.density, 0.01), is_trigger = c.is_trigger, shape = sh},
					owner    = tH,
					channel  = c.channel,
					blocks   = c.blocks_channels,
					col_mask = c.collision_mask,
					fric     = c.friction,
					restit   = c.bounciness,
					sensor   = c.is_trigger,
				})
			case .SphereCollider:
				if sphere_pool == nil do continue
				c := engine.pool_get(sphere_pool, owned.handle)
				if c == nil || !c.enabled do continue
				s := collider_scale(tH)
				sh := _make_sphere_sdf_shape(c, s)
				c.last_radius = c.radius
				c.last_scale = s
				c.last_center = c.center
				c.last_is_trigger = c.is_trigger
				c.has_built_shape = true
				cw := is_root ? bw : engine.transform_world(tH)
				rel_q := linalg.normalize(inv_bq * _world_quat(cw.rotation))
				_, center := sphere_scaled(c, s)
				rel_p := linalg.quaternion128_mul_vector3(inv_bq, cw.position - bw.position) + linalg.quaternion128_mul_vector3(rel_q, center)
				append(subs, _Sub_Shape{
					sdf_sub  = {local_pos = rel_p, local_rot = rel_q, density = max(c.density, 0.01), is_trigger = c.is_trigger, shape = sh},
					owner    = tH,
					channel  = c.channel,
					blocks   = c.blocks_channels,
					col_mask = c.collision_mask,
					fric     = c.friction,
					restit   = c.bounciness,
					sensor   = c.is_trigger,
				})
			case .CapsuleCollider:
				if cap_pool == nil do continue
				c := engine.pool_get(cap_pool, owned.handle)
				if c == nil || !c.enabled do continue
				s := collider_scale(tH)
				sh := _make_capsule_sdf_shape(c, s)
				c.last_radius = c.radius
				c.last_height = c.height
				c.last_dir = c.direction
				c.last_scale = s
				c.last_center = c.center
				c.last_rot = c.rotation
				c.last_is_trigger = c.is_trigger
				c.has_built_shape = true
				cw := is_root ? bw : engine.transform_world(tH)
				local_q := _world_quat(c.rotation)
				cw_q := _world_quat(cw.rotation)
				rel_q := linalg.normalize(inv_bq * cw_q * local_q * _capsule_rot(c.direction))
				_, _, center := capsule_scaled(c, s)
				rel_p := linalg.quaternion128_mul_vector3(inv_bq, cw.position - bw.position) + linalg.quaternion128_mul_vector3(inv_bq * cw_q, center)
				append(subs, _Sub_Shape{
					sdf_sub  = {local_pos = rel_p, local_rot = rel_q, density = max(c.density, 0.01), is_trigger = c.is_trigger, shape = sh},
					owner    = tH,
					channel  = c.channel,
					blocks   = c.blocks_channels,
					col_mask = c.collision_mask,
					fric     = c.friction,
					restit   = c.bounciness,
					sensor   = c.is_trigger,
				})
			case .CylinderCollider:
				if cyl_pool == nil do continue
				c := engine.pool_get(cyl_pool, owned.handle)
				if c == nil || !c.enabled do continue
				s := collider_scale(tH)
				sh := _make_cylinder_sdf_shape(c, s)
				c.last_radius = c.radius
				c.last_height = c.height
				c.last_dir = c.direction
				c.last_scale = s
				c.last_center = c.center
				c.last_rot = c.rotation
				c.last_is_trigger = c.is_trigger
				c.has_built_shape = true
				cw := is_root ? bw : engine.transform_world(tH)
				local_q := _world_quat(c.rotation)
				cw_q := _world_quat(cw.rotation)
				rel_q := linalg.normalize(inv_bq * cw_q * local_q * _capsule_rot(c.direction))
				_, _, center := cylinder_scaled(c, s)
				rel_p := linalg.quaternion128_mul_vector3(inv_bq, cw.position - bw.position) + linalg.quaternion128_mul_vector3(inv_bq * cw_q, center)
				append(subs, _Sub_Shape{
					sdf_sub  = {local_pos = rel_p, local_rot = rel_q, density = max(c.density, 0.01), is_trigger = c.is_trigger, shape = sh},
					owner    = tH,
					channel  = c.channel,
					blocks   = c.blocks_channels,
					col_mask = c.collision_mask,
					fric     = c.friction,
					restit   = c.bounciness,
					sensor   = c.is_trigger,
				})
			case .MeshCollider:
				if mesh_pool == nil do continue
				c := engine.pool_get(mesh_pool, owned.handle)
				if c == nil || !c.enabled do continue
				s := collider_scale(tH)
				pptr, _ := resolve_mesh_collider_pptr(w, c)
				use_convex := c.convex || is_dynamic_rb
				sh, sh_ok := _make_mesh_sdf_shape(w, c, s, is_dynamic_rb)
				if !sh_ok do continue
				c.last_mesh_guid = pptr.guid
				c.last_mesh_local_id = pptr.local_id
				c.last_convex = use_convex
				c.last_scale = s
				c.last_center = c.center
				c.last_rot = c.rotation
				c.last_is_trigger = c.is_trigger
				c.has_built_shape = true
				cw := is_root ? bw : engine.transform_world(tH)
				local_q := _world_quat(c.rotation)
				cw_q := _world_quat(cw.rotation)
				rel_q := linalg.normalize(inv_bq * cw_q * local_q)
				center := c.center * s
				rel_p := linalg.quaternion128_mul_vector3(inv_bq, cw.position - bw.position) + linalg.quaternion128_mul_vector3(inv_bq * cw_q, center)
				append(subs, _Sub_Shape{
					sdf_sub  = {local_pos = rel_p, local_rot = rel_q, density = max(c.density, 0.01), is_trigger = c.is_trigger, shape = sh},
					owner    = tH,
					channel  = c.channel,
					blocks   = c.blocks_channels,
					col_mask = c.collision_mask,
					fric     = c.friction,
					restit   = c.bounciness,
					sensor   = c.is_trigger,
				})
			}
		}

		if recurse_rb {
			for child in t.children {
				_visit_node(w, engine.Transform_Handle(child.handle), bw, inv_bq, false, true, is_dynamic_rb, box_pool, sphere_pool, cap_pool, cyl_pool, mesh_pool, subs)
			}
		}
	}

	_visit_node(w, body_owner, bw, inv_bq, true, has_rb, is_dynamic_rb, box_colliders(w), sphere_colliders(w), capsule_colliders(w), cylinder_colliders(w), mesh_colliders(w), &subs)
	return subs
}

@(private = "file")
_sync_body_filter_and_mat :: proc(
	b:        ^sdf.SDF_Body,
	channel:  Collision_Channel,
	blocks:   Collision_Mask,
	cmask:    Collision_Mask,
	fric:     f32,
	restit:   f32,
	sensor:   bool,
) {
	if b == nil do return
	eff_ch := sdf.Collision_Channel.Trigger_Sensor if sensor else sdf.Collision_Channel(min(u8(channel), u8(NUM_LAYERS - 1)))
	eff_blk: sdf.Collision_Mask
	eff_msk: sdf.Collision_Mask
	if sensor {
		eff_blk = sdf.CHANNEL_TRIGGER_SENSOR
		eff_msk = sdf.Collision_Mask(u32(cmask if cmask != 0 else MASK_ALL))
	} else if blocks == 0 && cmask == 0 {
		eff_blk = sdf.Collision_Mask(u32(1) << u32(eff_ch))
		eff_msk = sdf.MASK_ALL
	} else {
		eff_blk = sdf.Collision_Mask(u32(blocks))
		eff_msk = sdf.Collision_Mask(u32(cmask))
	}
	if b.channel != eff_ch || b.is_trigger != sensor || b.blocks_channels != eff_blk || b.collision_mask != eff_msk {
		b.channel = eff_ch
		b.is_trigger = sensor
		b.blocks_channels = eff_blk
		b.collision_mask = eff_msk
		if _state.world != nil do _state.world._sap_dirty = true
	}
	b.static_friction = fric
	b.dynamic_friction = fric * 0.85
	b.restitution = restit
}

@(private = "file")
_rb_primary_collider_props :: proc(
	w:       ^engine.World,
	owner:   engine.Transform_Handle,
	is_root: bool = true,
) -> (channel: Collision_Channel, blocks, cmask: Collision_Mask, fric, restit: f32, sensor, found: bool) {
	if w == nil || !engine.pool_valid(&w.transforms, engine.Handle(owner)) do return
	t := engine.pool_get(&w.transforms, engine.Handle(owner))
	if t == nil || !t.is_active do return
	if !is_root {
		if _, rb_idx := engine.transform_find_comp(t, .Rigidbody); rb_idx >= 0 do return
	}
	try_props :: proc(pool: ^engine.Pool($T), h: engine.Handle) -> (Collision_Channel, Collision_Mask, Collision_Mask, f32, f32, bool, bool) {
		if pool == nil do return {}, 0, 0, 0, 0, false, false
		if c := engine.pool_get(pool, h); c != nil && c.enabled {
			return c.channel, c.blocks_channels, c.collision_mask, c.friction, c.bounciness, c.is_trigger, true
		}
		return {}, 0, 0, 0, 0, false, false
	}
	// Prefer the first non-trigger enabled collider across the hierarchy so mixed
	// solid+trigger compound Rigidbodies never inherit Trigger_Sensor channel/blocks.
	has_trig_fb := false
	fb_ch: Collision_Channel
	fb_blk, fb_msk: Collision_Mask
	fb_fr, fb_rs: f32
	for owned in t.components {
		c_ch: Collision_Channel
		c_blk, c_msk: Collision_Mask
		c_fr, c_rs: f32
		c_sn, c_ok: bool
		#partial switch owned.handle.type_key {
		case .BoxCollider:      c_ch, c_blk, c_msk, c_fr, c_rs, c_sn, c_ok = try_props(box_colliders(w), owned.handle)
		case .SphereCollider:   c_ch, c_blk, c_msk, c_fr, c_rs, c_sn, c_ok = try_props(sphere_colliders(w), owned.handle)
		case .CapsuleCollider:  c_ch, c_blk, c_msk, c_fr, c_rs, c_sn, c_ok = try_props(capsule_colliders(w), owned.handle)
		case .CylinderCollider: c_ch, c_blk, c_msk, c_fr, c_rs, c_sn, c_ok = try_props(cylinder_colliders(w), owned.handle)
		case .MeshCollider:     c_ch, c_blk, c_msk, c_fr, c_rs, c_sn, c_ok = try_props(mesh_colliders(w), owned.handle)
		}
		if c_ok {
			if !c_sn do return c_ch, c_blk, c_msk, c_fr, c_rs, false, true
			if !has_trig_fb {
				has_trig_fb = true
				fb_ch, fb_blk, fb_msk, fb_fr, fb_rs = c_ch, c_blk, c_msk, c_fr, c_rs
			}
		}
	}
	for child in t.children {
		ch, blk, msk, fr, rs, sn, ok := _rb_primary_collider_props(w, engine.Transform_Handle(child.handle), false)
		if ok {
			if !sn do return ch, blk, msk, fr, rs, false, true
			if !has_trig_fb {
				has_trig_fb = true
				fb_ch, fb_blk, fb_msk, fb_fr, fb_rs = ch, blk, msk, fr, rs
			}
		}
	}
	if has_trig_fb do return fb_ch, fb_blk, fb_msk, fb_fr, fb_rs, true, true
	return
}

// --- Add Helper for Static SDF Body -------------------------------------------

@(private = "file")
_add_sdf_static_shape :: proc(
	sh:      sdf.SDF_Shape,
	pos:     [3]f32,
	rot:     quaternion128,
	owner:   engine.Transform_Handle,
	channel: Collision_Channel,
	blocks:  Collision_Mask,
	cmask:   Collision_Mask,
	fric:    f32,
	restit:  f32,
	sensor:  bool,
) -> BodyID {
	sw := _state.world
	if sw == nil do return 0
	sid := sdf.SDF_INVALID_BODY
	#partial switch sh.kind {
	case .Box:
		sid = sdf.sdf_add_box(sw, pos, sh.half_extents, rot, .Static)
	case .Sphere:
		sid = sdf.sdf_add_sphere(sw, pos, sh.radius, .Static)
	case .Capsule:
		sid = sdf.sdf_add_capsule(sw, pos, sh.radius, sh.half_height, rot, .Static)
	case .Cylinder:
		sid = sdf.sdf_add_cylinder(sw, pos, sh.radius, sh.half_height, rot, .Static)
	case .CSG_Convex:
		sid = sdf.sdf_add_convex_proxy(sw, sh.convex, sh.owns_convex, pos, rot, .Static)
	case .Mesh_SDF:
		sid = sdf.sdf_add_mesh_sdf(sw, sh.brickmap, sh.owns_brickmap, pos, rot, .Static)
	}
	if !sdf.sdf_body_is_valid(sw, sid) do return 0
	b := &sw.bodies[sid]
	b.owner = owner
	_sync_body_filter_and_mat(b, channel, blocks, cmask, fric, restit, sensor)

	bid := body_id_from_sdf(sid)
	_state.body_owner[bid] = owner
	return bid
}

// --- Sync Static Colliders -----------------------------------------------------

// Optional runtime callback set by `cad_csg` so entities with an active non-Ghoul `CSGVolume`
// cleanly suppress legacy primitive colliders/rigidbodies WITHOUT passively destroying ECS components.
owner_has_active_csg_volume: proc(w: ^engine.World, owner: engine.Transform_Handle) -> bool

_sync_static_colliders :: proc(w: ^engine.World) {
	if _state.world == nil do return

	_sync_existing_or_clear :: proc(
		static_body: ^BodyID,
		last_pos:    ^[3]f32,
		last_rot:    ^[4]f32,
		tw:          engine.Transform_World,
		offset:      [3]f32,
		local_q:     quaternion128,
		has_dirty:   bool,
	) -> bool {
		if has_dirty {
			if is_body_valid(static_body^) {
				_destroy_body(static_body)
			}
			return true
		}
		if is_body_valid(static_body^) {
			cw_q := _world_quat(tw.rotation)
			target_pos := tw.position + linalg.quaternion128_mul_vector3(cw_q, offset)
			target_rot := linalg.normalize(cw_q * local_q)
			target_rot_arr := engine.quat_from_native(target_rot)
			if linalg.length2(target_pos - last_pos^) > 1e-6 || !_quat_approx_equal(target_rot_arr, last_rot^, 0.999995) {
				sdf.sdf_body_set_pose(_state.world, body_id_to_sdf(static_body^), target_pos, target_rot, true)
				last_pos^ = target_pos
				last_rot^ = target_rot_arr
			}
			return false
		}
		return true
	}

	_static_collider_should_skip :: proc(w: ^engine.World, c: ^$T) -> bool {
		if !c.enabled || !engine.pool_valid(&w.transforms, engine.Handle(c.owner)) {
			_destroy_body(&c.static_body)
			return true
		}
		if owner_has_active_csg_volume != nil && owner_has_active_csg_volume(w, c.owner) {
			_destroy_body(&c.static_body)
			return true
		}
		if _, is_rb := _ancestor_body_owner(w, c.owner); is_rb || !engine.transform_active_in_hierarchy(c.owner) {
			_destroy_body(&c.static_body)
			return true
		}
		return false
	}

	_sync_static_collider_common :: proc(
		c: ^$T,
		tw: engine.Transform_World,
		center: [3]f32,
		local_q: quaternion128,
		dirty: bool,
	) -> (need_build: bool, bpos: [3]f32, brot: quaternion128) {
		if !_sync_existing_or_clear(&c.static_body, &c.last_sync_pos, &c.last_sync_rot, tw, center, local_q, dirty) {
			if is_body_valid(c.static_body) {
				sid := body_id_to_sdf(c.static_body)
				if sdf.sdf_body_is_valid(_state.world, sid) {
					_sync_body_filter_and_mat(&_state.world.bodies[sid], c.channel, c.blocks_channels, c.collision_mask, c.friction, c.bounciness, c.is_trigger)
				}
			}
			return false, {}, {}
		}
		cw_q := _world_quat(tw.rotation)
		return true, tw.position + linalg.quaternion128_mul_vector3(cw_q, center), linalg.normalize(cw_q * local_q)
	}

	_commit_static_collider_shape :: proc(c: ^$T, sh_in: sdf.SDF_Shape, bpos: [3]f32, brot: quaternion128, s: [3]f32) -> bool {
		sh := sh_in
		c.static_body = _add_sdf_static_shape(sh, bpos, brot, c.owner, c.channel, c.blocks_channels, c.collision_mask, c.friction, c.bounciness, c.is_trigger)
		if c.static_body == 0 {
			if _state.world != nil do sdf.sdf_shape_destroy(&sh, _state.world.bodies.allocator)
			return false
		}
		c.last_scale = s
		c.has_built_shape = true
		c.last_sync_pos = bpos
		c.last_sync_rot = engine.quat_from_native(brot)
		return true
	}

	{
		it := engine.pool_iterator(box_colliders(w))
		for c, _ in engine.pool_next(&it) {
			if _static_collider_should_skip(w, c) do continue
			tw := engine.transform_world(c.owner)
			s := _scale_from_world(tw)
			dirty := is_body_valid(c.static_body) && (c.size != c.last_size || linalg.length2(s - c.last_scale) > 1e-6)
			_, center := box_scaled(c, s)
			need, bpos, brot := _sync_static_collider_common(c, tw, center, _world_quat(c.rotation), dirty)
			if !need do continue
			if _commit_static_collider_shape(c, _make_box_sdf_shape(c, s), bpos, brot, s) {
				c.last_size = c.size
			}
		}
	}
	{
		idq: quaternion128 = quaternion(x = f32(0), y = f32(0), z = f32(0), w = f32(1))
		it := engine.pool_iterator(sphere_colliders(w))
		for c, _ in engine.pool_next(&it) {
			if _static_collider_should_skip(w, c) do continue
			tw := engine.transform_world(c.owner)
			s := _scale_from_world(tw)
			dirty := is_body_valid(c.static_body) && (abs(c.radius - c.last_radius) > 1e-6 || linalg.length2(s - c.last_scale) > 1e-6)
			_, center := sphere_scaled(c, s)
			need, bpos, brot := _sync_static_collider_common(c, tw, center, idq, dirty)
			if !need do continue
			if _commit_static_collider_shape(c, _make_sphere_sdf_shape(c, s), bpos, brot, s) {
				c.last_radius = c.radius
			}
		}
	}
	{
		it := engine.pool_iterator(capsule_colliders(w))
		for c, _ in engine.pool_next(&it) {
			if _static_collider_should_skip(w, c) do continue
			tw := engine.transform_world(c.owner)
			s := _scale_from_world(tw)
			dirty := is_body_valid(c.static_body) && (abs(c.radius - c.last_radius) > 1e-6 || abs(c.height - c.last_height) > 1e-6 || c.direction != c.last_dir || linalg.length2(s - c.last_scale) > 1e-6)
			_, _, center := capsule_scaled(c, s)
			cap_q := linalg.normalize(_world_quat(c.rotation) * _capsule_rot(c.direction))
			need, bpos, brot := _sync_static_collider_common(c, tw, center, cap_q, dirty)
			if !need do continue
			if _commit_static_collider_shape(c, _make_capsule_sdf_shape(c, s), bpos, brot, s) {
				c.last_radius = c.radius
				c.last_height = c.height
				c.last_dir = c.direction
			}
		}
	}
	{
		it := engine.pool_iterator(cylinder_colliders(w))
		for c, _ in engine.pool_next(&it) {
			if _static_collider_should_skip(w, c) do continue
			tw := engine.transform_world(c.owner)
			s := _scale_from_world(tw)
			dirty := is_body_valid(c.static_body) && (abs(c.radius - c.last_radius) > 1e-6 || abs(c.height - c.last_height) > 1e-6 || c.direction != c.last_dir || linalg.length2(s - c.last_scale) > 1e-6)
			_, _, center := cylinder_scaled(c, s)
			cyl_q := linalg.normalize(_world_quat(c.rotation) * _capsule_rot(c.direction))
			need, bpos, brot := _sync_static_collider_common(c, tw, center, cyl_q, dirty)
			if !need do continue
			if _commit_static_collider_shape(c, _make_cylinder_sdf_shape(c, s), bpos, brot, s) {
				c.last_radius = c.radius
				c.last_height = c.height
				c.last_dir = c.direction
			}
		}
	}
	{
		it := engine.pool_iterator(mesh_colliders(w))
		for c, _ in engine.pool_next(&it) {
			if _static_collider_should_skip(w, c) do continue
			tw := engine.transform_world(c.owner)
			s := _scale_from_world(tw)
			pptr, _ := resolve_mesh_collider_pptr(w, c)
			dirty := is_body_valid(c.static_body) && (pptr.guid != c.last_mesh_guid || pptr.local_id != c.last_mesh_local_id || c.convex != c.last_convex || linalg.length2(s - c.last_scale) > 1e-6)
			need, bpos, brot := _sync_static_collider_common(c, tw, c.center * s, _world_quat(c.rotation), dirty)
			if !need do continue
			sh, sh_ok := _make_mesh_sdf_shape(w, c, s, false)
			if !sh_ok do continue
			if _commit_static_collider_shape(c, sh, bpos, brot, s) {
				c.last_mesh_guid = pptr.guid
				c.last_mesh_local_id = pptr.local_id
				c.last_convex = c.convex
			}
		}
	}
}

@(private = "file")
_fnv_mix_u64 :: #force_inline proc(h: u64, v: u64) -> u64 {
	return (h ~ v) * 1099511628211
}

@(private = "file")
_fnv_mix_f32 :: #force_inline proc(h: u64, v: f32) -> u64 {
	// Quantize slightly (~0.5 mm) so tiny floating-point jitter doesn't churn compound rebuilds.
	q := i64(v * 2000.0)
	return _fnv_mix_u64(h, transmute(u64)q)
}

@(private = "file")
_rb_collider_sig_walk :: proc(w: ^engine.World, owner: engine.Transform_Handle, is_root: bool, is_dynamic_rb: bool, sig: ^u64, dirty: ^bool) {
	if !engine.pool_valid(&w.transforms, engine.Handle(owner)) do return
	t := engine.pool_get(&w.transforms, engine.Handle(owner))
	if t == nil || !t.is_active do return
	if !is_root {
		if _, rb_idx := engine.transform_find_comp(t, .Rigidbody); rb_idx >= 0 do return
	}
	for owned in t.components {
		h_mix := (u64(owned.handle.type_key) << 48) | (u64(owned.handle.generation) << 24) | u64(owned.handle.index)
		#partial switch owned.handle.type_key {
		case .BoxCollider:
			if pool := box_colliders(w); pool != nil {
				if c := engine.pool_get(pool, owned.handle); c != nil && c.enabled {
					sig^ = _fnv_mix_u64(sig^, h_mix)
					if !c.has_built_shape || c.size != c.last_size || c.is_trigger != c.last_is_trigger || linalg.length2(c.center - c.last_center) > 1e-6 || linalg.length2(c.rotation - c.last_rot) > 1e-6 || linalg.length2(collider_scale(owner) - c.last_scale) > 1e-6 {
						dirty^ = true
					}
					if !is_root {
						sig^ = _fnv_mix_f32(_fnv_mix_f32(_fnv_mix_f32(sig^, t.position.x), t.position.y), t.position.z)
						sig^ = _fnv_mix_f32(_fnv_mix_f32(_fnv_mix_f32(_fnv_mix_f32(sig^, t.rotation.x), t.rotation.y), t.rotation.z), t.rotation.w)
					}
				}
			}
		case .SphereCollider:
			if pool := sphere_colliders(w); pool != nil {
				if c := engine.pool_get(pool, owned.handle); c != nil && c.enabled {
					sig^ = _fnv_mix_u64(sig^, h_mix)
					if !c.has_built_shape || abs(c.radius - c.last_radius) > 1e-6 || c.is_trigger != c.last_is_trigger || linalg.length2(c.center - c.last_center) > 1e-6 || linalg.length2(collider_scale(owner) - c.last_scale) > 1e-6 {
						dirty^ = true
					}
					if !is_root {
						sig^ = _fnv_mix_f32(_fnv_mix_f32(_fnv_mix_f32(sig^, t.position.x), t.position.y), t.position.z)
					}
				}
			}
		case .CapsuleCollider:
			if pool := capsule_colliders(w); pool != nil {
				if c := engine.pool_get(pool, owned.handle); c != nil && c.enabled {
					sig^ = _fnv_mix_u64(sig^, h_mix)
					if !c.has_built_shape || abs(c.radius - c.last_radius) > 1e-6 || abs(c.height - c.last_height) > 1e-6 || c.direction != c.last_dir || c.is_trigger != c.last_is_trigger || linalg.length2(c.center - c.last_center) > 1e-6 || linalg.length2(c.rotation - c.last_rot) > 1e-6 || linalg.length2(collider_scale(owner) - c.last_scale) > 1e-6 {
						dirty^ = true
					}
					if !is_root {
						sig^ = _fnv_mix_f32(_fnv_mix_f32(_fnv_mix_f32(sig^, t.position.x), t.position.y), t.position.z)
						sig^ = _fnv_mix_f32(_fnv_mix_f32(_fnv_mix_f32(_fnv_mix_f32(sig^, t.rotation.x), t.rotation.y), t.rotation.z), t.rotation.w)
					}
				}
			}
		case .CylinderCollider:
			if pool := cylinder_colliders(w); pool != nil {
				if c := engine.pool_get(pool, owned.handle); c != nil && c.enabled {
					sig^ = _fnv_mix_u64(sig^, h_mix)
					if !c.has_built_shape || abs(c.radius - c.last_radius) > 1e-6 || abs(c.height - c.last_height) > 1e-6 || c.direction != c.last_dir || c.is_trigger != c.last_is_trigger || linalg.length2(c.center - c.last_center) > 1e-6 || linalg.length2(c.rotation - c.last_rot) > 1e-6 || linalg.length2(collider_scale(owner) - c.last_scale) > 1e-6 {
						dirty^ = true
					}
					if !is_root {
						sig^ = _fnv_mix_f32(_fnv_mix_f32(_fnv_mix_f32(sig^, t.position.x), t.position.y), t.position.z)
						sig^ = _fnv_mix_f32(_fnv_mix_f32(_fnv_mix_f32(_fnv_mix_f32(sig^, t.rotation.x), t.rotation.y), t.rotation.z), t.rotation.w)
					}
				}
			}
		case .MeshCollider:
			if pool := mesh_colliders(w); pool != nil {
				if c := engine.pool_get(pool, owned.handle); c != nil && c.enabled {
					sig^ = _fnv_mix_u64(sig^, h_mix)
					sig^ = _fnv_mix_u64(sig^, u64(c.convex ? 1 : 0))
					pptr, _ := resolve_mesh_collider_pptr(w, c)
					eff_convex := c.convex || is_dynamic_rb
					if !c.has_built_shape || pptr.guid != c.last_mesh_guid || pptr.local_id != c.last_mesh_local_id || eff_convex != c.last_convex || c.is_trigger != c.last_is_trigger || linalg.length2(c.center - c.last_center) > 1e-6 || linalg.length2(c.rotation - c.last_rot) > 1e-6 || linalg.length2(collider_scale(owner) - c.last_scale) > 1e-6 {
						dirty^ = true
					}
					if !is_root {
						sig^ = _fnv_mix_f32(_fnv_mix_f32(_fnv_mix_f32(sig^, t.position.x), t.position.y), t.position.z)
						sig^ = _fnv_mix_f32(_fnv_mix_f32(_fnv_mix_f32(_fnv_mix_f32(sig^, t.rotation.x), t.rotation.y), t.rotation.z), t.rotation.w)
					}
				}
			}
		}
	}
	for child in t.children {
		_rb_collider_sig_walk(w, engine.Transform_Handle(child.handle), false, is_dynamic_rb, sig, dirty)
	}
}

@(private = "file")
_rb_collider_signature :: proc(w: ^engine.World, owner: engine.Transform_Handle, is_dynamic_rb: bool = true) -> (sig: u64, dirty: bool) {
	sig = 14695981039346656037
	_rb_collider_sig_walk(w, owner, true, is_dynamic_rb, &sig, &dirty)
	return sig, dirty
}

// --- Sync Dynamic/Kinematic Bodies ---------------------------------------------

_sync_bodies :: proc(w: ^engine.World, fixed_dt: f32) {
	sw := _state.world
	if sw == nil do return

	it := engine.pool_iterator(rigidbodies(w))
	for rb, _ in engine.pool_next(&it) {
		if !engine.pool_valid(&w.transforms, engine.Handle(rb.owner)) || !engine.transform_active_in_hierarchy(rb.owner) ||
		   (owner_has_active_csg_volume != nil && owner_has_active_csg_volume(w, rb.owner)) {
			if is_body_valid(rb.body) {
				_destroy_body(&rb.body)
				rb.has_synced_transform = false
				rb.has_prev_pose = false
			}
			continue
		}

		if is_body_valid(rb.body) && !rb.enabled {
			_destroy_body(&rb.body)
			rb.has_synced_transform = false
			rb.has_prev_pose = false
			continue
		}

		restore_vel := false
		prev_lin_v, prev_ang_v: [3]f32
		if is_body_valid(rb.body) {
			cur_sid := body_id_to_sdf(rb.body)
			type_changed := sdf.sdf_body_is_valid(sw, cur_sid) && (rb.is_kinematic != (sw.bodies[cur_sid].body_type == .Kinematic))
			cur_sig, field_dirty := _rb_collider_signature(w, rb.owner, !rb.is_kinematic)
			if type_changed || field_dirty || cur_sig != rb.cached_collider_sig {
				if !rb.is_kinematic && sdf.sdf_body_is_valid(sw, cur_sid) {
					prev_lin_v, prev_ang_v, _ = sdf.sdf_body_get_velocity(sw, cur_sid)
					restore_vel = true
				}
				_destroy_body(&rb.body)
				rb.cached_collider_sig = 0
			}
		}

		if !is_body_valid(rb.body) {
			if !rb.enabled do continue
			subs := _collect_colliders_for_body(w, rb.owner)
			if len(subs) == 0 {
				rb.cached_collider_sig = 0
				continue
			}

			tw := engine.transform_world(rb.owner)
			pos := tw.position
			rot := _world_quat(tw.rotation)
			btype: sdf.SDF_Body_Type = .Kinematic if rb.is_kinematic else .Dynamic
			all_sensors := true
			primary_idx := 0
			for &sub, si in subs {
				if !sub.sensor {
					if all_sensors do primary_idx = si
					all_sensors = false
				}
			}
			psub := subs[primary_idx]
			rb_chan := rb.channel if rb.channel != .Solid_World else (psub.channel if psub.channel != .Solid_World else .Dynamic_Body)
			eff_chan := sdf.Collision_Channel.Trigger_Sensor if all_sensors else sdf.Collision_Channel(min(u8(rb_chan), u8(NUM_LAYERS - 1)))

			sid := sdf.SDF_INVALID_BODY
			idq: quaternion128 = quaternion(x = f32(0), y = f32(0), z = f32(0), w = f32(1))
			is_centered_single := len(subs) == 1 && linalg.length2(subs[0].sdf_sub.local_pos) <= 1e-8 && subs[0].sdf_sub.local_rot == idq
			if is_centered_single {
				sh := subs[0].sdf_sub.shape
				dens := subs[0].sdf_sub.density
				#partial switch sh.kind {
				case .Box:
					sid = sdf.sdf_add_box(sw, pos, sh.half_extents, rot, btype, dens)
				case .Sphere:
					sid = sdf.sdf_add_sphere(sw, pos, sh.radius, btype, dens)
					if sdf.sdf_body_is_valid(sw, sid) do sw.bodies[sid].rot = rot
				case .Capsule:
					sid = sdf.sdf_add_capsule(sw, pos, sh.radius, sh.half_height, rot, btype, dens)
				case .Cylinder:
					sid = sdf.sdf_add_cylinder(sw, pos, sh.radius, sh.half_height, rot, btype, dens)
				case .CSG_Convex:
					sid = sdf.sdf_add_convex_proxy(sw, sh.convex, sh.owns_convex, pos, rot, btype, dens)
				case .Mesh_SDF:
					sid = sdf.sdf_add_mesh_sdf(sw, sh.brickmap, sh.owns_brickmap, pos, rot, btype, dens)
				}
			} else {
				sdf_subs := make([]sdf.SDF_Sub_Shape, len(subs), context.temp_allocator)
				for sub, si in subs {
					sdf_subs[si] = sub.sdf_sub
				}
				sid = sdf.sdf_add_compound(sw, sdf_subs, pos, rot, btype, 1.0, eff_chan)
			}

			if !sdf.sdf_body_is_valid(sw, sid) {
				for &sub in subs do sdf.sdf_shape_destroy(&sub.sdf_sub.shape, runtime.default_allocator())
				continue
			}

			b := &sw.bodies[sid]
			b.owner = rb.owner
			_sync_body_filter_and_mat(b, rb_chan, psub.blocks, psub.col_mask, psub.fric, psub.restit, all_sensors)
			b.linear_damping = rb.linear_damping
			b.angular_damping = rb.angular_damping
			b.use_gravity = rb.use_gravity && !rb.is_kinematic
			b.gravity_scale = rb.gravity_scale if rb.use_gravity else 0.0
			b.dof_lock_pos = rb.freeze_position
			b.dof_lock_rot = rb.freeze_rotation
			b.continuous_cd = rb.continuous || physics3d_settings.enable_continuous_cd

			rb.body = body_id_from_sdf(sid)
			rb.cached_collider_sig, _ = _rb_collider_signature(w, rb.owner)
			_state.body_owner[rb.body] = rb.owner
			if restore_vel {
				sdf.sdf_body_set_velocity(sw, sid, prev_lin_v, prev_ang_v)
			}
			rb.last_synced_pos      = pos
			rb.last_synced_rot      = tw.rotation
			rb.prev_pos             = pos
			rb.prev_rot             = tw.rotation
			rb.curr_pos             = pos
			rb.curr_rot             = tw.rotation
			rb.has_prev_pose        = true
			rb.has_synced_transform = true
		} else {
			sid := body_id_to_sdf(rb.body)
			if !sdf.sdf_body_is_valid(sw, sid) {
				rb.body = 0
				continue
			}
			b := &sw.bodies[sid]
			if ch, blk, msk, fr, rs, sn, has_p := _rb_primary_collider_props(w, rb.owner); has_p {
				rb_chan := rb.channel if rb.channel != .Solid_World else (ch if ch != .Solid_World else .Dynamic_Body)
				// Preserve mixed compound bodies (parent is solid while trigger subshapes carry `sub.is_trigger`).
				eff_sn := sn
				if b.shape.kind == .Compound && b.shape.compound != nil {
					all_t := true
					for &sub in b.shape.compound.subs {
						if !sub.is_trigger {
							all_t = false
							break
						}
					}
					eff_sn = all_t
				}
				_sync_body_filter_and_mat(b, rb_chan, blk, msk, fr, rs, eff_sn)
			}
			b.use_gravity = rb.use_gravity && !rb.is_kinematic
			if !rb.has_dilated_vel && !rb.frozen_by_time_scale {
				b.gravity_scale = rb.gravity_scale if rb.use_gravity else 0.0
			}
			b.linear_damping = rb.linear_damping
			b.angular_damping = rb.angular_damping
			b.dof_lock_pos = rb.freeze_position
			b.dof_lock_rot = rb.freeze_rotation
			b.continuous_cd = rb.continuous || physics3d_settings.enable_continuous_cd

			if rb.is_kinematic && rb.enabled {
				tw := engine.transform_world(rb.owner)
				target_rot := _world_quat(tw.rotation)
				sdf.sdf_body_move_kinematic(sw, sid, tw.position, target_rot, fixed_dt)
				rb.last_synced_pos      = tw.position
				rb.last_synced_rot      = tw.rotation
				rb.prev_pos             = rb.curr_pos if rb.has_prev_pose else tw.position
				rb.prev_rot             = rb.curr_rot if rb.has_prev_pose else tw.rotation
				rb.curr_pos             = tw.position
				rb.curr_rot             = tw.rotation
				rb.has_prev_pose        = true
				rb.has_synced_transform = true
			} else if !rb.is_kinematic && rb.enabled && rb.has_synced_transform {
				tw := engine.transform_world(rb.owner)
				if linalg.length2(tw.position - rb.last_synced_pos) > 1e-6 ||
				   !_quat_approx_equal(tw.rotation, rb.last_synced_rot, 0.999995) {
					target_rot := _world_quat(tw.rotation)
					sdf.sdf_body_set_pose(sw, sid, tw.position, target_rot, true)
					sdf.sdf_body_set_velocity(sw, sid, {0, 0, 0}, {0, 0, 0})
					rb.last_synced_pos = tw.position
					rb.last_synced_rot = tw.rotation
					rb.prev_pos        = tw.position
					rb.prev_rot        = tw.rotation
					rb.curr_pos        = tw.position
					rb.curr_rot        = tw.rotation
					rb.has_prev_pose   = true
				}
			}
		}

		// Per-Object Relativistic Time Dilation (s * v, s^2 * g)
		if !rb.is_kinematic && rb.enabled && is_body_valid(rb.body) {
			sid := body_id_to_sdf(rb.body)
			s := engine.transform_hierarchy_time_scale(rb.owner)
			if engine.transform_ignores_global_in_hierarchy(rb.owner) && engine.time_scale() > 1e-4 {
				s /= engine.time_scale()
			}
			base_grav: f32 = rb.gravity_scale if rb.use_gravity else 0.0

			if s <= 1e-5 {
				if !rb.frozen_by_time_scale {
					rb.true_linear_vel, rb.true_angular_vel, _ = sdf.sdf_body_get_velocity(sw, sid)
					sdf.sdf_body_set_velocity(sw, sid, {0, 0, 0}, {0, 0, 0})
					sdf.sdf_body_set_gravity_scale(sw, sid, 0.0)
					rb.frozen_by_time_scale = true
				}
				rb.applied_time_scale = 0.0
				rb.has_dilated_vel    = true
			} else {
				if rb.frozen_by_time_scale {
					sdf.sdf_body_set_velocity(sw, sid, rb.true_linear_vel, rb.true_angular_vel)
					sdf.sdf_body_set_gravity_scale(sw, sid, base_grav)
					sdf.sdf_body_wake(sw, sid)
					rb.frozen_by_time_scale = false
				}
				if abs(s - 1.0) > 1e-4 {
					rb.true_linear_vel, rb.true_angular_vel, _ = sdf.sdf_body_get_velocity(sw, sid)
					sdf.sdf_body_set_velocity(sw, sid, rb.true_linear_vel * s, rb.true_angular_vel * s)
					sdf.sdf_body_set_gravity_scale(sw, sid, base_grav * s * s)
					if s < 1.0 && (linalg.length2(rb.true_linear_vel) > 1e-4 || linalg.length2(rb.true_angular_vel) > 1e-4 || rb.use_gravity) {
						sdf.sdf_body_reset_sleep_timer(sw, sid)
					}
					rb.applied_time_scale = s
					rb.has_dilated_vel    = true
				} else if rb.has_dilated_vel {
					sdf.sdf_body_set_gravity_scale(sw, sid, base_grav)
					rb.applied_time_scale = 1.0
					rb.has_dilated_vel    = false
				}
			}
		}
	}
}

// --- Write back: SDF -> transforms ---------------------------------------------

_write_back :: proc(w: ^engine.World) {
	sw := _state.world
	if sw == nil do return

	it := engine.pool_iterator(rigidbodies(w))
	for rb, _ in engine.pool_next(&it) {
		if rb.is_kinematic || !rb.enabled || !is_body_valid(rb.body) do continue
		if !engine.pool_valid(&w.transforms, engine.Handle(rb.owner)) do continue
		sid := body_id_to_sdf(rb.body)
		if !sdf.sdf_body_is_valid(sw, sid) do continue

		if rb.frozen_by_time_scale {
			target_rot := _world_quat(rb.last_synced_rot)
			sdf.sdf_body_set_pose(sw, sid, rb.last_synced_pos, target_rot, false)
			sdf.sdf_body_set_velocity(sw, sid, {0, 0, 0}, {0, 0, 0})
			continue
		}

		pos, q, p_ok := sdf.sdf_body_get_pose(sw, sid)
		if !p_ok do continue
		rot_v := engine.quat_from_native(q)
		if rb.has_synced_transform && rb.has_prev_pose && sw.bodies[sid].sleeping && !rb.has_dilated_vel {
			if rb.prev_pos == rb.curr_pos && _quat_approx_equal(rb.prev_rot, rb.curr_rot, 0.9999995) &&
			   linalg.length2(pos - rb.curr_pos) <= 1e-10 && _quat_approx_equal(rot_v, rb.curr_rot, 0.9999995) {
				continue
			}
		}
		prev_p := rb.curr_pos if rb.has_prev_pose else pos
		prev_r := rb.curr_rot if rb.has_prev_pose else rot_v
		if linalg.length2(pos - prev_p) > 25.0 {
			prev_p = pos
			prev_r = rot_v
		}
		rb.prev_pos             = prev_p
		rb.prev_rot             = prev_r
		rb.curr_pos             = pos
		rb.curr_rot             = rot_v
		rb.has_prev_pose        = true

		engine.transform_set_world_position(rb.owner, pos)
		engine.transform_set_world_rotation(rb.owner, rot_v)
		rb.last_synced_pos      = pos
		rb.last_synced_rot      = rot_v
		rb.has_synced_transform = true

		if rb.has_dilated_vel && rb.applied_time_scale > 1e-5 && abs(rb.applied_time_scale - 1.0) > 1e-4 {
			post_lin, post_ang, _ := sdf.sdf_body_get_velocity(sw, sid)
			inv_s := 1.0 / rb.applied_time_scale
			rb.true_linear_vel  = post_lin * inv_s
			rb.true_angular_vel = post_ang * inv_s
			sdf.sdf_body_set_velocity(sw, sid, rb.true_linear_vel, rb.true_angular_vel)
		}
	}
}

physics_interpolate_pose :: proc(rb: ^Rigidbody, alpha: f32) -> (pos: [3]f32, rot: [4]f32) {
	if rb == nil do return {}, {0, 0, 0, 1}
	if !rb.interpolate || !rb.has_prev_pose {
		return rb.curr_pos, rb.curr_rot
	}
	if linalg.length2(rb.curr_pos - rb.prev_pos) > 25.0 {
		return rb.curr_pos, rb.curr_rot
	}
	a := clamp(alpha, f32(0.0), f32(1.0))
	pos = linalg.lerp(rb.prev_pos, rb.curr_pos, a)
	q0 := engine.quat_to_native(rb.prev_rot)
	q1 := engine.quat_to_native(rb.curr_rot)
	if q0.x*q1.x + q0.y*q1.y + q0.z*q1.z + q0.w*q1.w < 0 {
		q1 = -q1
	}
	rot = engine.quat_from_native(linalg.quaternion_normalize(linalg.quaternion_slerp(q0, q1, a)))
	return pos, rot
}

@(update={order=1000})
physics_interpolate_update :: proc(dt: f32) {
	w := engine.ctx_world()
	if w == nil || !_state.world_ready || _state.current_world != w do return
	if engine.time_scale() <= 1e-5 do return

	alpha := engine.fixed_interpolation_alpha()
	if pool := rigidbodies(w); pool != nil {
		it := engine.pool_iterator(pool)
		for rb, _ in engine.pool_next(&it) {
			if !rb.interpolate || !rb.has_prev_pose || !rb.has_synced_transform do continue
			if rb.is_kinematic || !rb.enabled || rb.frozen_by_time_scale || !is_body_valid(rb.body) do continue
			if !engine.pool_valid(&w.transforms, engine.Handle(rb.owner)) do continue

			if linalg.length2(rb.curr_pos - rb.prev_pos) <= 1e-10 &&
			   _quat_approx_equal(rb.curr_rot, rb.prev_rot, 0.9999995) &&
			   linalg.length2(rb.curr_pos - rb.last_synced_pos) <= 1e-10 &&
			   _quat_approx_equal(rb.curr_rot, rb.last_synced_rot, 0.9999995) {
				continue
			}

			tw := engine.transform_world(rb.owner)
			if linalg.length2(tw.position - rb.last_synced_pos) > 1e-5 ||
			   !_quat_approx_equal(tw.rotation, rb.last_synced_rot, 0.99995) {
				continue
			}

			pos, rot := physics_interpolate_pose(rb, alpha)
			engine.transform_set_world_position(rb.owner, pos)
			engine.transform_set_world_rotation(rb.owner, rot)
			rb.last_synced_pos = pos
			rb.last_synced_rot = rot
		}
	}
}

// --- Teardown -----------------------------------------------------------------

_destroy_body :: proc(body: ^BodyID) {
	if body == nil do return
	wlock := _acquire_physics_write()
	defer _release_physics_write(wlock)
	if _state.world_ready && _state.world != nil && is_body_valid(body^) {
		delete_key(&_state.body_owner, body^)
		sdf.sdf_remove_body(_state.world, body_id_to_sdf(body^))
	}
	body^ = 0
}
