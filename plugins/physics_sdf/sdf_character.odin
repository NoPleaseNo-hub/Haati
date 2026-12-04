package physics_sdf

// SDF Kinematic Capsule Character Controller (`SDF_Character`):
// - Sweeps a capsule against `SDF_World` using `sdf_capsule_cast` (stairs, slopes,
//   floor-sticking, sliding, dynamic rigid-body impulse pushing, char-vs-char pushout).
// - Owns a kinematic capsule inner body in `SDF_World` on `.Character` channel so
//   masked weapon/vision traces hit characters accurately while ignoring self.

import "core:math"
import "core:math/linalg"
import engine "haati:engine"

SDF_Character :: struct {
	owner:               engine.Transform_Handle,
	inner_body_id:       u32,
	pos:                 [3]f32, // Character base / capsule center in world space
	rot:                 quaternion128,
	velocity:            [3]f32,
	radius:              f32,
	height:              f32,
	max_slope_cos:       f32,
	step_offset:         f32,
	skin_width:          f32,
	stick_to_floor_step: f32,
	mass:                f32,
	max_strength:        f32,
	gravity:             f32,
	is_grounded:         bool,
	ground_normal:       [3]f32,
}

sdf_character_create :: proc(
	w:                   ^SDF_World,
	owner:               engine.Transform_Handle,
	pos:                 [3]f32,
	radius:              f32 = 0.35,
	height:              f32 = 1.8,
	max_slope_deg:       f32 = 45.0,
	step_offset:         f32 = 0.35,
	skin_width:          f32 = 0.02,
	stick_to_floor_step: f32 = 0.4,
	mass:                f32 = 70.0,
	max_strength:        f32 = 100.0,
	gravity:             f32 = 20.0,
	alloc                := context.allocator,
) -> ^SDF_Character {
	r := max(radius, f32(0.05))
	h := max(height, r * 2.0 + 0.1)
	half_cyl := max((h - 2.0 * r) * 0.5, f32(0.05))

	inner_id := SDF_INVALID_BODY
	idq: quaternion128 = quaternion(x = f32(0), y = f32(0), z = f32(0), w = f32(1))
	if w != nil {
		inner_id = sdf_add_capsule(w, pos, r, half_cyl, idq, .Kinematic, 1.0)
		if sdf_body_is_valid(w, inner_id) {
			b := &w.bodies[inner_id]
			b.owner = owner
			b.channel = .Character
			b.blocks_channels = CHANNEL_CHARACTER
			b.collision_mask = MASK_SOLID_MOVEMENT
		}
	}

	ch := new(SDF_Character, alloc)
	ch^ = SDF_Character{
		owner               = owner,
		inner_body_id       = inner_id,
		pos                 = pos,
		rot                 = idq,
		radius              = r,
		height              = h,
		max_slope_cos       = math.cos(math.to_radians(clamp(max_slope_deg, f32(1.0), f32(89.0)))),
		step_offset         = max(step_offset, f32(0.0)),
		skin_width          = clamp(skin_width, f32(0.005), f32(0.25)),
		stick_to_floor_step = max(stick_to_floor_step, f32(0.0)),
		mass                = max(mass, f32(1.0)),
		max_strength        = max(max_strength, f32(0.0)),
		gravity             = max(gravity, f32(0.0)),
		ground_normal       = {0, 1, 0},
	}
	return ch
}

sdf_character_destroy :: proc(w: ^SDF_World, ch: ^SDF_Character, alloc := context.allocator) {
	if ch == nil do return
	if w != nil && sdf_body_is_valid(w, ch.inner_body_id) {
		sdf_remove_body(w, ch.inner_body_id)
	}
	free(ch, alloc)
}

sdf_character_set_pos :: proc(w: ^SDF_World, ch: ^SDF_Character, pos: [3]f32) {
	if ch == nil do return
	ch.pos = pos
	if w != nil && sdf_body_is_valid(w, ch.inner_body_id) {
		sdf_body_set_pose(w, ch.inner_body_id, pos, ch.rot, true)
	}
}

@(private = "file")
_char_filter_inner :: proc(b: ^SDF_Body, user: rawptr) -> bool {
	if b.channel == .Character || b.channel == .Debris_Cosmetic || b.is_trigger do return false
	if ch := cast(^SDF_Character)user; ch != nil && ch.owner != {} && b.owner == ch.owner do return false
	return true
}

@(private = "file")
_char_capsule_endpoints :: #force_inline proc(ch: ^SDF_Character, center: [3]f32) -> (p0, p1: [3]f32) {
	half_cyl := max((ch.height - 2.0 * ch.radius) * 0.5, f32(0.05))
	p0 = center - [3]f32{0, half_cyl, 0}
	p1 = center + [3]f32{0, half_cyl, 0}
	return
}

// Steps a character controller by `dt` seconds with desired linear velocity `move_vel` (XZ + Y).
// Also resolves soft horizontal separation against sibling `SDF_Character` instances.
sdf_character_update :: proc(
	w:         ^SDF_World,
	ch:        ^SDF_Character,
	move_vel:  [3]f32,
	dt:        f32,
	all_chars: []^SDF_Character = nil,
) {
	if w == nil || ch == nil || dt <= 1e-6 do return

	ch.velocity = move_vel
	r := ch.radius
	skin := ch.skin_width

	// 1. Character-vs-character horizontal capsule separation
	for other in all_chars {
		if other == nil || other == ch do continue
		dy := abs(ch.pos.y - other.pos.y)
		if dy > (ch.height + other.height) * 0.5 do continue
		dx := ch.pos.x - other.pos.x
		dz := ch.pos.z - other.pos.z
		d2 := dx*dx + dz*dz
		min_d := ch.radius + other.radius
		if d2 < min_d * min_d {
			d := math.sqrt(d2)
			nx, nz := f32(1.0), f32(0.0)
			if d > 1e-5 {
				nx = dx / d
				nz = dz / d
			} else if ch.owner != other.owner {
				nx = -1.0 if uintptr(ch) < uintptr(other) else 1.0
				nz = 0.0
			}
			push := (min_d - d) * 0.5 + 0.002
			ch.pos.x += nx * push
			ch.pos.z += nz * push
			other.pos.x -= nx * push
			other.pos.z -= nz * push
		}
	}

	// 2. Horizontal move + stair step-up + slide loop
	// Raise horizontal sweep origin slightly by `skin` when touching/resting on floor so
	// grazing floor normals at d <= r don't block lateral movement, while steep walls remain blocked.
	horiz := [3]f32{move_vel.x * dt, 0, move_vel.z * dt}
	if linalg.length2(horiz) > 1e-10 {
		rem := horiz
		for _ in 0 ..< 3 {
			dist := linalg.length(rem)
			if dist <= 1e-5 do break
			dir := rem / dist
			lift := [3]f32{0, skin * 1.1, 0}
			p0, p1 := _char_capsule_endpoints(ch, ch.pos + lift)
			hit, ok := sdf_capsule_cast(w, p0, p1, r, dir, dist + skin, MASK_SOLID_MOVEMENT, ch.inner_body_id, _char_filter_inner, ch)
			if !ok {
				ch.pos += rem
				break
			}
			// Walkable slope or grazing contact at t~0: allow sliding along slope plane cleanly
			if hit.distance <= skin * 0.5 && linalg.dot(dir, hit.normal) >= -1e-3 {
				ch.pos += rem
				break
			}
			// Advance up to contact minus skin
			safe_d := max(hit.distance - skin, f32(0.0))
			ch.pos += dir * safe_d

			// Push dynamic rigidbodies we hit
			if sdf_body_is_valid(w, hit.body_id) && w.bodies[hit.body_id].body_type == .Dynamic {
				push_mag := min(ch.max_strength * dt, ch.mass * 0.5)
				sdf_body_add_impulse_at_point(w, hit.body_id, dir * push_mag, hit.position)
			}

			// Attempt stair step-up if steep wall and step_offset > 0
			stepped := false
			if hit.normal.y < ch.max_slope_cos && ch.step_offset > 0.01 && ch.is_grounded {
				up_p := ch.pos + [3]f32{0, ch.step_offset, 0}
				up_p0, up_p1 := _char_capsule_endpoints(ch, up_p)
				rem_after := dist - safe_d
				if rem_after > 1e-4 {
					_, up_blocked := sdf_capsule_cast(w, up_p0, up_p1, r, dir, rem_after + skin, MASK_SOLID_MOVEMENT, ch.inner_body_id, _char_filter_inner, ch)
					if !up_blocked {
						step_pos := up_p + dir * rem_after
						sp0, sp1 := _char_capsule_endpoints(ch, step_pos)
						dn_hit, dn_ok := sdf_capsule_cast(w, sp0, sp1, r, {0, -1, 0}, ch.step_offset + skin, MASK_SOLID_MOVEMENT, ch.inner_body_id, _char_filter_inner, ch)
						if dn_ok && dn_hit.normal.y >= ch.max_slope_cos {
							ch.pos = step_pos + [3]f32{0, -max(dn_hit.distance - skin, f32(0.0)), 0}
							stepped = true
						}
					}
				}
			}
			if stepped do break

			// Slide remaining motion along wall tangent plane (keep horizontal)
			leftover := rem - dir * safe_d
			slide_n := hit.normal
			if slide_n.y < ch.max_slope_cos {
				slide_n.y = 0
				if linalg.length2(slide_n) > 1e-5 {
					slide_n = linalg.normalize0(slide_n)
				} else {
					slide_n = hit.normal
				}
			}
			rem = leftover - slide_n * linalg.dot(leftover, slide_n)
		}
	}

	// 3. Vertical motion / gravity & ground support sweep (plus stick-to-floor)
	was_grounded := ch.is_grounded
	ch.is_grounded = false
	ch.ground_normal = {0, 1, 0}

	dy_move := move_vel.y * dt
	probe_down := abs(dy_move) + skin + (ch.stick_to_floor_step if (was_grounded && dy_move <= 0.0) else f32(0.04))
	if dy_move <= 0.0 {
		// Cast from slightly above current position so initial overlap at `skin` depth resolves cleanly
		p0, p1 := _char_capsule_endpoints(ch, ch.pos + [3]f32{0, skin, 0})
		ghit, gok := sdf_capsule_cast(w, p0, p1, r, {0, -1, 0}, probe_down + skin, MASK_SOLID_MOVEMENT, ch.inner_body_id, _char_filter_inner, ch)
		if gok && ghit.normal.y >= ch.max_slope_cos {
			ground_gap := ghit.distance - skin
			snap_d := ground_gap - skin
			if ground_gap <= abs(dy_move) + skin + (ch.stick_to_floor_step if was_grounded else f32(0.04)) {
				ch.pos.y -= snap_d
				ch.is_grounded = true
				ch.ground_normal = ghit.normal
				if ch.velocity.y < 0.0 do ch.velocity.y = 0.0
			} else {
				ch.pos.y += dy_move
			}
		} else {
			ch.pos.y += dy_move
		}
	} else {
		p0, p1 := _char_capsule_endpoints(ch, ch.pos)
		uhit, uok := sdf_capsule_cast(w, p0, p1, r, {0, 1, 0}, dy_move + skin, MASK_SOLID_MOVEMENT, ch.inner_body_id, _char_filter_inner, ch)
		if uok {
			ch.pos.y += max(uhit.distance - skin, f32(0.0))
			if ch.velocity.y > 0.0 do ch.velocity.y = 0.0
		} else {
			ch.pos.y += dy_move
		}
	}

	// 4. Sync kinematic inner body pose for raycasts
	if sdf_body_is_valid(w, ch.inner_body_id) {
		sdf_body_set_pose(w, ch.inner_body_id, ch.pos, ch.rot, true)
	}
}
