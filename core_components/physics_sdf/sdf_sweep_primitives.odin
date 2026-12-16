package physics_sdf

// =============================================================================
// COMPOSABLE SWEPT MOVEMENT PRIMITIVES (`sdf_sweep_primitives.odin`)
// =============================================================================
// Stateless, arbitrary-up-axis spatial primitives backed by SAP-accelerated
// `SDF_World` sweeps — zero monolithic character state, zero world-+Y lock-in,
// zero double-skin floor hover, and exact dual-plane crease corner solving:
//   - `sdf_depenetrate_shape`   : iterative SDF gradient push-out
//   - `sdf_probe_surface`       : generalized ground/wall/ceiling probe + moving-platform velocity
//   - `sdf_collide_and_slide`   : 3D collide-and-slide with crease `cross(n0, n1)` & dynamic push
//   - `sdf_try_step_up`         : progressive ceiling-safe stair step-up
//   - `sdf_stick_to_surface`    : exact single-skin downhill slope/stair snap

import "core:math"
import "core:math/linalg"
import engine "haati:engine"

SDF_Move_Shape_Kind :: enum u8 {
	Sphere  = 0,
	Capsule = 1,
	Box     = 2,
}

SDF_Move_Shape :: struct {
	kind:         SDF_Move_Shape_Kind,
	radius:       f32,
	half_height:  f32,
	half_extents: [3]f32,
	up_axis:      [3]f32,
	skin_width:   f32,
}

SDF_Surface_Contact :: struct {
	hit:          bool,
	walkable:     bool,
	body_id:      u32,
	owner:        engine.Transform_Handle,
	point:        [3]f32,
	normal:       [3]f32,
	distance:     f32,
	body_lin_vel: [3]f32, // World point velocity of hit body at `point`
}

SDF_Slide_Config :: struct {
	max_bounces:     i32,
	max_slope_deg:   f32,
	push_impulse:    f32,
	mask:            Collision_Mask,
	lock_up_on_wall: bool,
}

SDF_Slide_Result :: struct {
	new_pos:     [3]f32,
	new_vel:     [3]f32,
	hit_count:   i32,
	hit_wall:    bool,
	hit_ceiling: bool,
	hit_floor:   bool,
	primary_hit: SDF_Surface_Contact,
}

@(private = "file")
_move_shape_up :: #force_inline proc(sh: SDF_Move_Shape) -> [3]f32 {
	u := linalg.normalize0(sh.up_axis)
	return u if linalg.length2(u) >= 0.25 else [3]f32{0, 1, 0}
}

@(private = "file")
_move_shape_skin :: #force_inline proc(sh: SDF_Move_Shape) -> f32 {
	return clamp(sh.skin_width, f32(0.004), f32(0.15)) if sh.skin_width > 0 else f32(0.02)
}

@(private = "file")
_move_shape_eff_radius :: #force_inline proc(sh: SDF_Move_Shape) -> f32 {
	if sh.kind == .Box {
		return max(sh.radius, f32(0.01))
	}
	return max(sh.radius, f32(0.04))
}

@(private = "file")
_move_shape_box_inner_extents :: #force_inline proc(sh: SDF_Move_Shape) -> (he: [3]f32, r: f32) {
	raw_he := [3]f32{max(sh.half_extents.x, 0.04), max(sh.half_extents.y, 0.04), max(sh.half_extents.z, 0.04)}
	min_e := min(raw_he.x, min(raw_he.y, raw_he.z))
	r = clamp(sh.radius if sh.radius > 0 else min_e * 0.15, f32(0.01), min_e * 0.95)
	he = {max(raw_he.x - r, 0.0), max(raw_he.y - r, 0.0), max(raw_he.z - r, 0.0)}
	return
}

@(private = "file")
_move_shape_basis :: #force_inline proc(up: [3]f32) -> (right, fwd: [3]f32) {
	ref := [3]f32{1, 0, 0} if abs(up.x) < 0.9 else [3]f32{0, 0, 1}
	fwd = linalg.normalize0(linalg.cross(ref, up))
	right = linalg.normalize0(linalg.cross(up, fwd))
	return
}

@(private = "file")
_body_point_velocity :: #force_inline proc(w: ^SDF_World, body_id: u32, world_pt: [3]f32) -> [3]f32 {
	if !sdf_body_is_valid(w, body_id) do return {}
	b := &w.bodies[body_id]
	if b.body_type == .Static do return {}
	return b.vel + linalg.cross(b.ang_vel, world_pt - b.pos)
}

@(private = "file")
_make_surface_contact :: #force_inline proc(
	w:             ^SDF_World,
	hit:           SDF_Raycast_Hit,
	up:            [3]f32,
	max_slope_cos: f32,
	eff_dist:      f32,
) -> SDF_Surface_Contact {
	n := linalg.normalize0(hit.normal)
	if linalg.length2(n) < 0.25 do n = up
	return SDF_Surface_Contact{
		hit          = true,
		walkable     = linalg.dot(n, up) >= max_slope_cos,
		body_id      = hit.body_id,
		owner        = hit.owner,
		point        = hit.position,
		normal       = n,
		distance     = max(eff_dist, f32(0.0)),
		body_lin_vel = _body_point_velocity(w, hit.body_id, hit.position),
	}
}

// Sweeps a rounded box (`pos`, `up`, inner `he`, corner radius `r`) along unit `ndir` via multi-point SDF march.
@(private = "file")
_sdf_box_cast :: proc(
	w:             ^SDF_World,
	pos:           [3]f32,
	sh:            SDF_Move_Shape,
	ndir:          [3]f32,
	max_dist:      f32,
	mask:          Collision_Mask,
	ignore_body:   u32,
	custom_filter: SDF_Body_Filter_Proc,
	filter_user:   rawptr,
) -> (hit: SDF_Raycast_Hit, ok: bool) {
	up := _move_shape_up(sh)
	rgt, fwd := _move_shape_basis(up)
	he, r := _move_shape_box_inner_extents(sh)
	bound_r := linalg.length(he) + r

	end_p := pos + ndir * max_dist
	qpad := [3]f32{bound_r + 0.03, bound_r + 0.03, bound_r + 0.03}
	cands := make([dynamic]u32, 0, 32, context.temp_allocator)
	_sdf_query_aabb_candidates(w, linalg.min(pos, end_p) - qpad, linalg.max(pos, end_p) + qpad, mask, ignore_body, &cands)

	// 9 sample points on the inner core box (center + 8 corners) inflated by corner radius `r`.
	offs: [9][3]f32
	offs[0] = {}
	oi := 1
	for sx in ([2]f32{-1, 1}) {
		for sy in ([2]f32{-1, 1}) {
			for sz in ([2]f32{-1, 1}) {
				offs[oi] = rgt * (sx * he.x) + up * (sy * he.y) + fwd * (sz * he.z)
				oi += 1
			}
		}
	}

	best_t := max_dist
	for bid in cands {
		b := &w.bodies[bid]
		if custom_filter != nil && !custom_filter(b, filter_user) do continue
		if b.shape.kind != .Plane {
			te, _, aabb_ok := _ray_hit_aabb_minmax(pos, ndir, b.world_aabb_min - qpad, b.world_aabb_max + qpad)
			if !aabb_ok || te > best_t do continue
		}

		// Local-space offsets rotated once per body
		loc_offs: [9][3]f32
		for k in 0 ..< 9 {
			loc_offs[k] = sdf_quat_inv_rotate(b.rot, offs[k])
		}
		ro_loc := sdf_quat_inv_rotate(b.rot, pos - b.pos)
		rd_loc := linalg.normalize0(sdf_quat_inv_rotate(b.rot, ndir))

		eval_box_at :: #force_inline proc(sh_b: ^SDF_Shape, ro, rd: [3]f32, lo: ^[9][3]f32, t, rad: f32) -> (bp: [3]f32, min_d: f32, best_g: [3]f32) {
			c := ro + rd * t
			min_d = 1e30
			for k in 0 ..< 9 {
				pt := c + lo[k]
				d, g := _eval_cast_point(sh_b, pt, rad)
				if d < min_d {
					min_d = d
					bp = pt
					best_g = g
				}
			}
			return
		}

		t_start := f32(0.0)
		t_lim := best_t
		if b.shape.kind != .Plane {
			ts, te, loc_ok := _ray_hit_aabb_minmax(ro_loc, rd_loc, b.shape.local_aabb_min - qpad, b.shape.local_aabb_max + qpad)
			if !loc_ok || ts > best_t do continue
			t_start = ts
			t_lim = min(te, best_t)
		}

		t := t_start
		prev_t := t_start
		bp0, d0, g0 := eval_box_at(&b.shape, ro_loc, rd_loc, &loc_offs, t, r)
		if d0 <= r {
			nw := sdf_quat_rotate(b.rot, g0)
			bp_w := b.pos + sdf_quat_rotate(b.rot, bp0)
			best_t = t
			hit = SDF_Raycast_Hit{
				body_id  = b.id,
				owner    = b.owner,
				channel  = b.channel,
				position = bp_w - nw * r,
				normal   = nw,
				distance = t,
			}
			ok = true
			continue
		}

		has_warps := sdf_shape_has_warps(&b.shape)
		step_scale: f32 = 0.55 if has_warps else 0.8
		min_step, max_iters := _sdf_march_params(&b.shape, t_lim - t_start, has_warps, 64)
		for _ in 0 ..< max_iters {
			if t > t_lim do break
			_, d, _ := eval_box_at(&b.shape, ro_loc, rd_loc, &loc_offs, t, r)
			if d <= r + 1e-3 {
				lo_t := prev_t
				hi_t := t
				for _ in 0 ..< 4 {
					mid := 0.5 * (lo_t + hi_t)
					_, dm, _ := eval_box_at(&b.shape, ro_loc, rd_loc, &loc_offs, mid, r)
					if dm <= r {
						hi_t = mid
					} else {
						lo_t = mid
					}
				}
				t_hit := 0.5 * (lo_t + hi_t)
				if t_hit < best_t {
					bph, _, gh := eval_box_at(&b.shape, ro_loc, rd_loc, &loc_offs, t_hit, r)
					nw := sdf_quat_rotate(b.rot, gh)
					bp_w := b.pos + sdf_quat_rotate(b.rot, bph)
					best_t = t_hit
					hit = SDF_Raycast_Hit{
						body_id  = b.id,
						owner    = b.owner,
						channel  = b.channel,
						position = bp_w - nw * r,
						normal   = nw,
						distance = t_hit,
					}
					ok = true
				}
				break
			}
			prev_t = t
			t += max((d - r) * step_scale, min_step)
		}
	}
	return
}

@(private = "file")
_sdf_shape_cast :: proc(
	w:             ^SDF_World,
	pos:           [3]f32,
	sh:            SDF_Move_Shape,
	dir:           [3]f32,
	max_dist:      f32,
	mask:          Collision_Mask,
	ignore_body:   u32,
	custom_filter: SDF_Body_Filter_Proc,
	filter_user:   rawptr,
) -> (hit: SDF_Raycast_Hit, ok: bool) {
	if w == nil || max_dist <= 0 do return {}, false
	ndir := linalg.normalize0(dir)
	if linalg.length2(ndir) < 0.5 do return {}, false
	eff_mask := mask if mask != 0 else MASK_SOLID_MOVEMENT

	switch sh.kind {
	case .Sphere:
		r := _move_shape_eff_radius(sh)
		return sdf_sphere_cast(w, pos, ndir, r, max_dist, eff_mask, ignore_body, custom_filter, filter_user)
	case .Capsule:
		r := _move_shape_eff_radius(sh)
		hh := max(sh.half_height, f32(0.005))
		up := _move_shape_up(sh)
		p0 := pos - up * hh
		p1 := pos + up * hh
		return sdf_capsule_cast(w, p0, p1, r, ndir, max_dist, eff_mask, ignore_body, custom_filter, filter_user)
	case .Box:
		return _sdf_box_cast(w, pos, sh, ndir, max_dist, eff_mask, ignore_body, custom_filter, filter_user)
	}
	return {}, false
}

// Iterative SDF gradient depenetration for Sphere, Capsule, or Box movement shapes.
sdf_depenetrate_shape :: proc(
	w:             ^SDF_World,
	pos:           [3]f32,
	shape:         SDF_Move_Shape,
	mask:          Collision_Mask = MASK_SOLID_MOVEMENT,
	ignore_body:   u32 = SDF_INVALID_BODY,
	custom_filter: SDF_Body_Filter_Proc = nil,
	filter_user:   rawptr = nil,
	iters:         i32 = 4,
) -> (resolved_pos: [3]f32, was_penetrating: bool) {
	resolved_pos = pos
	if w == nil do return resolved_pos, false
	eff_mask := mask if mask != 0 else MASK_SOLID_MOVEMENT
	n_iters := clamp(int(iters), 1, 12)
	up := _move_shape_up(shape)
	skin := _move_shape_skin(shape)

	r: f32
	bound_r: f32
	hh := max(shape.half_height, f32(0.005))
	he: [3]f32
	rgt, fwd: [3]f32
	switch shape.kind {
	case .Sphere:
		r = _move_shape_eff_radius(shape)
		bound_r = r
	case .Capsule:
		r = _move_shape_eff_radius(shape)
		bound_r = hh + r
	case .Box:
		he, r = _move_shape_box_inner_extents(shape)
		bound_r = linalg.length(he) + r
		rgt, fwd = _move_shape_basis(up)
	}

	cands := make([dynamic]u32, 0, 24, context.temp_allocator)
	for _ in 0 ..< n_iters {
		pad := [3]f32{bound_r + skin + 0.04, bound_r + skin + 0.04, bound_r + skin + 0.04}
		_sdf_query_aabb_candidates(w, resolved_pos - pad, resolved_pos + pad, eff_mask, ignore_body, &cands)

		deepest_pen := f32(0.0)
		push_n := [3]f32{}
		for bid in cands {
			b := &w.bodies[bid]
			if custom_filter != nil && !custom_filter(b, filter_user) do continue
			d_best := f32(1e30)
			g_best := [3]f32{0, 1, 0}

			switch shape.kind {
			case .Sphere:
				pl := sdf_quat_inv_rotate(b.rot, resolved_pos - b.pos)
				d_best, g_best = _eval_cast_point(&b.shape, pl, r)
			case .Capsule:
				p0_loc := sdf_quat_inv_rotate(b.rot, (resolved_pos - up * hh) - b.pos)
				p1_loc := sdf_quat_inv_rotate(b.rot, (resolved_pos + up * hh) - b.pos)
				if b.shape.kind == .Faker_Mesh {
					for si in 0 ..= 4 {
						t_s := f32(si) * 0.25
						pt := p0_loc + (p1_loc - p0_loc) * t_s
						ds, gs := _eval_cast_point(&b.shape, pt, r)
						if ds < d_best {
							d_best = ds
							g_best = gs
						}
					}
				} else {
					_, d_best, g_best = sdf_optimize_edge_gss_local(&b.shape, p0_loc, p1_loc, 5)
				}
			case .Box:
				// Check center + 8 inner box corners
				c_loc := sdf_quat_inv_rotate(b.rot, resolved_pos - b.pos)
				d_best, g_best = _eval_cast_point(&b.shape, c_loc, r)
				for sx in ([2]f32{-1, 1}) {
					for sy in ([2]f32{-1, 1}) {
						for sz in ([2]f32{-1, 1}) {
							off_w := rgt * (sx * he.x) + up * (sy * he.y) + fwd * (sz * he.z)
							pl := sdf_quat_inv_rotate(b.rot, (resolved_pos + off_w) - b.pos)
							dc, gc := _eval_cast_point(&b.shape, pl, r)
							if dc < d_best {
								d_best = dc
								g_best = gc
							}
						}
					}
				}
			}

			pen := (r + skin * 0.25) - d_best
			if pen > deepest_pen {
				deepest_pen = pen
				nw := linalg.normalize0(sdf_quat_rotate(b.rot, g_best))
				if linalg.length2(nw) < 0.25 do nw = up
				push_n = nw
			}
		}

		if deepest_pen <= 1e-4 do break
		resolved_pos += push_n * (deepest_pen + 1e-4)
		was_penetrating = true
	}
	return
}

// Generalized ground / wall / ceiling probe along `dir` with exact single-skin clearance and moving-platform point velocity.
sdf_probe_surface :: proc(
	w:             ^SDF_World,
	pos:           [3]f32,
	shape:         SDF_Move_Shape,
	dir:           [3]f32,
	max_dist:      f32 = 0.08,
	max_slope_deg: f32 = 45.0,
	mask:          Collision_Mask = MASK_SOLID_MOVEMENT,
	ignore_body:   u32 = SDF_INVALID_BODY,
	custom_filter: SDF_Body_Filter_Proc = nil,
	filter_user:   rawptr = nil,
) -> SDF_Surface_Contact {
	if w == nil || max_dist <= 0 do return {}
	ndir := linalg.normalize0(dir)
	if linalg.length2(ndir) < 0.5 do return {}
	up := _move_shape_up(shape)
	skin := _move_shape_skin(shape)
	max_slope_cos := math.cos(clamp(max_slope_deg, f32(1.0), f32(89.0)) * (f32(math.PI) / 180.0))

	// Start slightly behind along `-ndir * skin` so resting contacts don't miss at `t = 0`,
	// then subtract `skin` ONCE (zero double-skin hover bug!).
	hit, ok := _sdf_shape_cast(w, pos - ndir * skin, shape, ndir, max_dist + skin, mask, ignore_body, custom_filter, filter_user)
	if !ok do return {}
	return _make_surface_contact(w, hit, up, max_slope_cos, hit.distance - skin)
}

// Unified 3D swept collide-and-slide with exact dual-plane crease `cross(n0, n1)`,
// tri-plane corner stop, dynamic rigidbody pushing, and arbitrary `shape.up_axis`.
sdf_collide_and_slide :: proc(
	w:             ^SDF_World,
	pos:           [3]f32,
	vel:           [3]f32,
	shape:         SDF_Move_Shape,
	cfg:           SDF_Slide_Config = SDF_Slide_Config{max_bounces = 4, max_slope_deg = 45.0, mask = MASK_SOLID_MOVEMENT},
	dt:            f32 = 1.0 / 60.0,
	ignore_body:   u32 = SDF_INVALID_BODY,
	custom_filter: SDF_Body_Filter_Proc = nil,
	filter_user:   rawptr = nil,
) -> (res: SDF_Slide_Result) {
	res.new_pos = pos
	res.new_vel = vel
	if w == nil || dt <= 1e-6 do return

	up := _move_shape_up(shape)
	skin := _move_shape_skin(shape)
	max_bounces := clamp(int(cfg.max_bounces if cfg.max_bounces > 0 else 4), 1, 8)
	slope_deg := cfg.max_slope_deg if cfg.max_slope_deg > 0 else f32(45.0)
	max_slope_cos := math.cos(clamp(slope_deg, f32(1.0), f32(89.0)) * (f32(math.PI) / 180.0))
	eff_mask := cfg.mask if cfg.mask != 0 else MASK_SOLID_MOVEMENT

	cur_pos := pos
	cur_vel := vel
	rem := vel * dt
	planes: [6][3]f32
	plane_cnt := 0

	for _ in 0 ..< max_bounces {
		rem_len := linalg.length(rem)
		if rem_len <= 1e-5 do break
		dir := rem / rem_len

		hit, ok := _sdf_shape_cast(w, cur_pos, shape, dir, rem_len + skin, eff_mask, ignore_body, custom_filter, filter_user)
		if !ok {
			cur_pos += rem
			break
		}

		safe_d := max(hit.distance - skin, f32(0.0))
		cur_pos += dir * safe_d

		n := linalg.normalize0(hit.normal)
		if linalg.length2(n) < 0.25 do n = -dir

		c := _make_surface_contact(w, hit, up, max_slope_cos, safe_d)
		if res.hit_count == 0 {
			res.primary_hit = c
		}
		res.hit_count += 1

		up_dot := linalg.dot(n, up)
		if up_dot >= max_slope_cos {
			res.hit_floor = true
		} else if up_dot <= -0.5 {
			res.hit_ceiling = true
		} else {
			res.hit_wall = true
		}

		// Push dynamic rigidbodies cleanly if configured
		if cfg.push_impulse > 0 && sdf_body_is_valid(w, hit.body_id) {
			hb := &w.bodies[hit.body_id]
			if hb.body_type == .Dynamic && hb.inv_mass > 0 {
				vn := linalg.dot(cur_vel, n)
				if vn < 0 {
					push_mag := min(-vn * 1.15 / max(hb.inv_mass, 1e-3), cfg.push_impulse)
					sdf_body_add_impulse_at_point(w, hit.body_id, -n * push_mag, hit.position)
				}
			}
		}

		// Dedup nearly parallel hit planes
		prev_plane_cnt := plane_cnt
		dup := false
		for pi in 0 ..< plane_cnt {
			if linalg.dot(planes[pi], n) > 0.995 {
				dup = true
				break
			}
		}
		if !dup && plane_cnt < len(planes) {
			planes[plane_cnt] = n
			plane_cnt += 1
		}

		leftover := rem - dir * safe_d
		if linalg.length2(leftover) <= 1e-10 {
			// Still clip velocity against the contact plane
			vn := linalg.dot(cur_vel, n)
			if vn < 0 do cur_vel -= n * vn
			break
		}

		// Clip leftover displacement & velocity against the active plane set:
		//   - 1 plane: project onto plane (with optional wall vertical-climb lock)
		//   - 2 planes: project onto exact crease `cross(n0, n1)` (prevents acute-corner ping-pong!)
		//   - 3+ independent planes: stop cleanly in tri-plane corner pocket
		slide_rem := leftover
		slide_vel := cur_vel

		// First clip against current normal. When `lock_up_on_wall` is active on a steep
		// unwalkable slope, only flatten `clip_n` to horizontal if raw clipping would push
		// the character UPWARD (preventing wall-climb while still allowing smooth downhill slide!).
		clip_n := n
		if cfg.lock_up_on_wall && !c.walkable && up_dot > -0.5 && up_dot < max_slope_cos {
			raw_dn := linalg.dot(leftover, n)
			raw_rem := raw_dn < 0 ? (leftover - n * raw_dn) : leftover
			if linalg.dot(raw_rem, up) > linalg.dot(leftover, up) + 1e-5 {
				horiz_n := linalg.normalize0(n - up * up_dot)
				if linalg.length2(horiz_n) >= 0.25 {
					clip_n = horiz_n
				}
			}
		}
		if dn := linalg.dot(slide_rem, clip_n); dn < 0 {
			slide_rem -= clip_n * dn
		}
		if vn := linalg.dot(slide_vel, clip_n); vn < 0 {
			slide_vel -= clip_n * vn
		}

		// Check if the clipped motion violates any PREVIOUSLY hit plane (excluding current `n`)
		// -> solve exact 2-plane crease or 3-plane corner pocket!
		violated_idx := -1
		for pi in 0 ..< prev_plane_cnt {
			if linalg.dot(slide_rem, planes[pi]) < -1e-5 {
				violated_idx = pi
				break
			}
		}
		if violated_idx >= 0 {
			crease := linalg.normalize0(linalg.cross(planes[violated_idx], n))
			if linalg.length2(crease) < 0.25 {
				slide_rem = {}
				slide_vel = {}
			} else {
				slide_rem = crease * linalg.dot(leftover, crease)
				slide_vel = crease * linalg.dot(cur_vel, crease)
				// Verify crease doesn't penetrate a 3rd plane (tri-plane pocket stop)
				for pj in 0 ..< plane_cnt {
					if pj == violated_idx do continue
					if linalg.dot(slide_rem, planes[pj]) < -1e-5 {
						slide_rem = {}
						slide_vel = {}
						break
					}
				}
			}
		}

		// Stop if motion reversed against original velocity direction (dead-end wedge)
		if linalg.dot(slide_rem, vel) <= 0.0 && plane_cnt >= 2 {
			slide_rem = {}
		}

		rem = slide_rem
		cur_vel = slide_vel
	}

	res.new_pos = cur_pos
	res.new_vel = cur_vel
	return
}

// Progressive ceiling-safe stair step-up along `shape.up_axis`: tests incremental heights
// (clamped by actual ceiling clearance), sweeps laterally, and lands on a walkable tread.
sdf_try_step_up :: proc(
	w:             ^SDF_World,
	pos:           [3]f32,
	delta:         [3]f32,
	shape:         SDF_Move_Shape,
	max_step:      f32 = 0.35,
	max_slope_deg: f32 = 45.0,
	mask:          Collision_Mask = MASK_SOLID_MOVEMENT,
	ignore_body:   u32 = SDF_INVALID_BODY,
	custom_filter: SDF_Body_Filter_Proc = nil,
	filter_user:   rawptr = nil,
) -> (new_pos: [3]f32, stepped: bool) {
	new_pos = pos
	if w == nil || max_step <= 1e-4 do return pos, false
	up := _move_shape_up(shape)
	skin := _move_shape_skin(shape)
	eff_mask := mask if mask != 0 else MASK_SOLID_MOVEMENT
	max_slope_cos := math.cos(clamp(max_slope_deg, f32(1.0), f32(89.0)) * (f32(math.PI) / 180.0))

	lat := delta - up * linalg.dot(delta, up)
	lat_len := linalg.length(lat)
	if lat_len <= 1e-4 do return pos, false
	lat_dir := lat / lat_len

	// Ceiling clearance cap along `+up`
	avail_up := max_step
	if ceil_hit, cok := _sdf_shape_cast(w, pos, shape, up, max_step + skin, eff_mask, ignore_body, custom_filter, filter_user); cok {
		avail_up = max(ceil_hit.distance - skin, f32(0.0))
	}
	if avail_up <= 0.03 do return pos, false

	// Progressive step heights (handles low overhangs cleanly instead of only trying `max_step`!)
	fracs := [3]f32{0.40, 0.72, 1.00}
	for f in fracs {
		h := avail_up * f
		if h <= 0.025 do continue
		lifted := pos + up * h
		// Sweep laterally across step lip
		fwd_dist := max(lat_len, skin * 1.5)
		fwd_hit, fok := _sdf_shape_cast(w, lifted, shape, lat_dir, fwd_dist + skin, eff_mask, ignore_body, custom_filter, filter_user)
		travel := fwd_dist
		if fok {
			travel = max(fwd_hit.distance - skin, f32(0.0))
		}
		if travel <= max(lat_len * 0.25, f32(0.01)) do continue

		over_pos := lifted + lat_dir * travel
		down_hit, dok := _sdf_shape_cast(w, over_pos, shape, -up, h + skin * 2.0, eff_mask, ignore_body, custom_filter, filter_user)
		if !dok do continue
		dn := linalg.normalize0(down_hit.normal)
		if linalg.dot(dn, up) < max_slope_cos do continue

		land_pos := over_pos - up * max(down_hit.distance - skin, f32(0.0))
		if linalg.dot(land_pos - pos, up) > 0.005 {
			return land_pos, true
		}
	}
	return pos, false
}

// Downhill slope / stair floor-snap with exact single-skin clearance (fixes the old double-skin hover bug).
sdf_stick_to_surface :: proc(
	w:             ^SDF_World,
	pos:           [3]f32,
	shape:         SDF_Move_Shape,
	snap_dist:     f32 = 0.35,
	max_slope_deg: f32 = 45.0,
	mask:          Collision_Mask = MASK_SOLID_MOVEMENT,
	ignore_body:   u32 = SDF_INVALID_BODY,
	custom_filter: SDF_Body_Filter_Proc = nil,
	filter_user:   rawptr = nil,
) -> (new_pos: [3]f32, contact: SDF_Surface_Contact) {
	new_pos = pos
	if w == nil || snap_dist <= 0 do return pos, {}
	up := _move_shape_up(shape)
	skin := _move_shape_skin(shape)
	max_slope_cos := math.cos(clamp(max_slope_deg, f32(1.0), f32(89.0)) * (f32(math.PI) / 180.0))

	hit, ok := _sdf_shape_cast(w, pos + up * skin, shape, -up, snap_dist + skin, mask, ignore_body, custom_filter, filter_user)
	if !ok do return pos, {}
	ground_gap := hit.distance - skin
	contact = _make_surface_contact(w, hit, up, max_slope_cos, ground_gap)
	if contact.walkable && ground_gap > 1e-4 && ground_gap <= snap_dist {
		new_pos = pos - up * ground_gap
		contact.distance = 0.0
	}
	return new_pos, contact
}
