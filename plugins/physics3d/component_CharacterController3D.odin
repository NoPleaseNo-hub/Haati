package physics3d

// CharacterController3D: SDF swept capsule controller supporting slopes,
// stair-stepping, floor-sticking, and external transform teleports.

import "base:runtime"
import "core:math/linalg"
import sdf "haati:packages/physics_sdf"
import "haati:engine"

@(init)
_init_nav_controller_bridge :: proc "contextless" () {
	context = runtime.default_context()
	engine.nav_agent_register_controller_mover(_nav_move_character_controller)
}

@(private = "file")
_nav_move_character_controller :: proc(owner: engine.Transform_Handle, desired_horizontal_vel: [3]f32, dt: f32) -> bool {
	w := engine.ctx_world()
	if w == nil do return false
	_, cc := engine.transform_get_comp(owner, CharacterController3D)
	if cc == nil || !cc.enabled do return false
	character_move(cc, desired_horizontal_vel)
	return true
}

@(component={menu="Physics/CharacterController3D"})
@(typ_guid={guid = "d3e4f5a6-1122-4c3d-8e9f-001122334455"})
CharacterController3D :: struct {
	using base:          engine.CompData,
	radius:              f32 `decor:min(0.05)`,
	height:              f32 `decor:min(0.2)`,
	max_slope_deg:       f32 `decor:range(1,89)`,
	step_offset:         f32 `decor:min(0)`,
	skin_width:          f32 `decor:min(0.005)`,
	stick_to_floor_step: f32 `decor:min(0)`,
	mass:                f32 `decor:min(1)`,
	max_strength:        f32 `decor:min(0)`,
	gravity:             f32 `decor:min(0)`,

	desired_velocity:    [3]f32 `json:"-"`,
	velocity:            [3]f32 `json:"-"`,
	is_grounded:         bool   `json:"-"`,
	ground_normal:       [3]f32 `json:"-"`,

	character:           ^sdf.SDF_Character `json:"-" inspect:"-"`,
	last_synced_pos:     [3]f32             `json:"-" inspect:"-"`,
	has_synced:          bool               `json:"-" inspect:"-"`,
	built_radius:        f32                `json:"-" inspect:"-"`,
	built_height:        f32                `json:"-" inspect:"-"`,
}

reset_CharacterController3D :: proc(cc: ^CharacterController3D) {
	cleanup_CharacterController3D(cc)
	cc.radius              = 0.35
	cc.height              = 1.8
	cc.max_slope_deg       = 45.0
	cc.step_offset         = 0.35
	cc.skin_width          = 0.02
	cc.stick_to_floor_step = 0.4
	cc.mass                = 70.0
	cc.max_strength        = 100.0
	cc.gravity             = 20.0
	cc.ground_normal       = {0, 1, 0}
}

_destroy_character_runtime :: proc(cc: ^CharacterController3D) {
	if cc == nil do return
	if cc.character != nil {
		if _state.world_ready && _state.world != nil {
			inner_id := body_id_from_sdf(cc.character.inner_body_id)
			if is_body_valid(inner_id) {
				delete_key(&_state.body_owner, inner_id)
			}
			for existing, idx in _state.characters {
				if existing == cc.character {
					unordered_remove(&_state.characters, idx)
					break
				}
			}
		}
		sdf.sdf_character_destroy(_state.world, cc.character, runtime.default_allocator())
		cc.character = nil
	}
	delete_key(&_state.char_prev_pos, cc.owner)
	delete_key(&_state.char_curr_pos, cc.owner)
	cc.has_synced = false
}

cleanup_CharacterController3D :: proc(cc: ^CharacterController3D) {
	_destroy_character_runtime(cc)
	engine.comp_zero(cc)
}

on_destroy_CharacterController3D :: proc(cc: ^CharacterController3D) {
	_destroy_character_runtime(cc)
}

// Sets horizontal movement velocity for the next fixed physics step.
character_move :: proc(cc: ^CharacterController3D, horizontal_vel: [3]f32) {
	if cc == nil do return
	cc.desired_velocity = horizontal_vel
}

// Applies an upward jump impulse if currently grounded, returning true when applied.
character_try_jump :: proc(cc: ^CharacterController3D, jump_speed: f32) -> bool {
	if cc == nil || !cc.is_grounded do return false
	cc.velocity.y = max(jump_speed, 0.0)
	cc.is_grounded = false
	return true
}

// Applies an upward jump impulse if currently grounded.
character_jump :: proc(cc: ^CharacterController3D, jump_speed: f32) {
	_ = character_try_jump(cc, jump_speed)
}

_step_character_controllers :: proc(w: ^engine.World, dt: f32) {
	pool := character_controller3_ds(w)
	if pool == nil || !_state.world_ready || _state.world == nil do return

	it := engine.pool_iterator(pool)
	for cc, _ in engine.pool_next(&it) {
		if !cc.enabled || !engine.pool_valid(&w.transforms, engine.Handle(cc.owner)) do continue
		if !engine.transform_active_in_hierarchy(cc.owner) do continue

		r := max(cc.radius, f32(0.05))
		h := max(cc.height, r * 2.0 + 0.1)

		if cc.character != nil && (abs(cc.built_radius - r) > 1e-4 || abs(cc.built_height - h) > 1e-4) {
			_destroy_character_runtime(cc)
		}

		tw := engine.transform_world(cc.owner)
		if cc.character == nil {
			alloc := runtime.default_allocator()
			slope_deg := clamp(cc.max_slope_deg > 0 ? cc.max_slope_deg : 45.0, f32(1.0), f32(89.0))
			skin := clamp(cc.skin_width > 0 ? cc.skin_width : f32(0.02), f32(0.005), f32(0.25))
			cc.character = sdf.sdf_character_create(
				_state.world,
				cc.owner,
				tw.position,
				r,
				h,
				slope_deg,
				max(cc.step_offset, f32(0.0)),
				skin,
				max(cc.stick_to_floor_step, f32(0.0)),
				max(cc.mass, f32(1.0)),
				max(cc.max_strength, f32(0.0)),
				max(cc.gravity, f32(0.0)),
				alloc,
			)
			if cc.character == nil do continue

			append(&_state.characters, cc.character)
			inner_id := body_id_from_sdf(cc.character.inner_body_id)
			if is_body_valid(inner_id) {
				_state.body_owner[inner_id] = cc.owner
			}
			_state.char_prev_pos[cc.owner] = tw.position
			_state.char_curr_pos[cc.owner] = tw.position
			cc.built_radius = r
			cc.built_height = h
			cc.last_synced_pos = tw.position
			cc.has_synced = true
		} else if cc.has_synced && linalg.length2(tw.position - cc.last_synced_pos) > 1e-6 {
			sdf.sdf_character_set_pos(_state.world, cc.character, tw.position)
			_state.char_prev_pos[cc.owner] = tw.position
			_state.char_curr_pos[cc.owner] = tw.position
			cc.last_synced_pos = tw.position
		}

		time_scale := max(engine.transform_hierarchy_time_scale(cc.owner), f32(0.0))
		char_dt := dt * time_scale
		if char_dt <= 1e-6 {
			continue
		}

		gf_g, gf_ov := physics_sample_gravity_at(w, tw.position, for_rigidbody = false, for_character = true)
		if gf_ov {
			if cc.is_grounded && linalg.dot(cc.velocity, gf_g) > 0.0 {
				gn := linalg.normalize0(gf_g)
				cc.velocity -= gn * linalg.dot(cc.velocity, gn)
			} else {
				cc.velocity += gf_g * char_dt
			}
		} else {
			if cc.is_grounded && cc.velocity.y < 0.0 {
				cc.velocity.y = 0.0
			} else {
				cc.velocity.y -= max(cc.gravity, f32(0.0)) * char_dt
			}
		}

		move_vel := [3]f32{cc.desired_velocity.x, cc.velocity.y, cc.desired_velocity.z}
		sdf.sdf_character_update(_state.world, cc.character, move_vel, char_dt, _state.characters[:])

		out_pos := cc.character.pos
		cc.velocity = cc.character.velocity
		cc.is_grounded = cc.character.is_grounded
		cc.ground_normal = cc.character.ground_normal

		prev_p := out_pos
		if cur_p, has_cur := _state.char_curr_pos[cc.owner]; has_cur && linalg.length2(out_pos - cur_p) <= 25.0 {
			prev_p = cur_p
		}
		_state.char_prev_pos[cc.owner] = prev_p
		_state.char_curr_pos[cc.owner] = out_pos

		engine.transform_set_world_position(cc.owner, out_pos)
		cc.last_synced_pos = out_pos
		cc.has_synced = true
	}
}
