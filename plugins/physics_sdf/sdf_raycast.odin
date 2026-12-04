package physics_sdf

// SDF Sphere-Tracing + Binary Bisection Raycaster (`sdf_raycast`).
// Works identically on analytic primitives, CSG convex hulls, live `CSG_Voxel_Grid`,
// baked `SDF_Brickmap`, and live carved `.fmesh` (`mesh_sdf - cut_sdf`) with zero
// collider rebuilds!

import "core:math"
import "core:math/linalg"
import engine "haati:engine"

@(private = "file")
_eval_cast_point :: #force_inline proc(s: ^SDF_Shape, p_loc: [3]f32, r: f32) -> (dist: f32, grad: [3]f32) {
	if sdf_shape_has_warps(s) {
		return sdf_eval_local(s, p_loc)
	}
	if s.kind != .Faker_Mesh || s.faker_mesh == nil || s.faker_mesh.mesh_sdf == nil {
		return sdf_eval_local(s, p_loc)
	}
	fm := s.faker_mesh
	pm := sdf_quat_inv_rotate(fm.mesh_rot, p_loc - fm.mesh_offset) * fm.mesh_inv_scale
	d_mesh, g_ml := sdf_eval_brickmap(fm.mesh_sdf, pm)
	min_s := min(fm.mesh_scale.x, min(fm.mesh_scale.y, fm.mesh_scale.z))
	d_mesh *= min_s
	g_mesh := linalg.normalize0(sdf_quat_rotate(fm.mesh_rot, g_ml * fm.mesh_inv_scale))
	if linalg.length2(g_mesh) < 1e-6 do g_mesh = {0, 1, 0}

	d_cut, g_cut, has_cut := sdf_eval_faker_mesh_cut_only(fm, p_loc)
	if !has_cut do return d_mesh, g_mesh

	if d_mesh < r + 0.01 {
		p_m := p_loc - g_mesh * d_mesh
		cut_pm, _, pm_cut := sdf_eval_faker_mesh_cut_only(fm, p_m)
		if !pm_cut || cut_pm <= 0.002 {
			return d_mesh, g_mesh
		}
		if d_cut < r + 0.01 {
			p_c := p_loc - g_cut * d_cut
			pmc := sdf_quat_inv_rotate(fm.mesh_rot, p_c - fm.mesh_offset) * fm.mesh_inv_scale
			dmc, _ := sdf_eval_brickmap(fm.mesh_sdf, pmc)
			if dmc * min_s <= 0.002 {
				return d_cut, g_cut
			}
		}
		// Inside carved hole air: allow cast to pass freely until it hits real wall
		return max(d_mesh, d_cut) + r + 0.02, g_cut
	}
	return max(d_mesh, d_cut), g_mesh if d_mesh >= d_cut else g_cut
}

@(private = "file")
_ray_hit_aabb_minmax :: proc(ro, rd, bmin, bmax: [3]f32) -> (t_enter, t_exit: f32, hit: bool) {
	t_enter = -1e30
	t_exit  =  1e30
	for axis in 0 ..< 3 {
		d := rd[axis]
		o := ro[axis]
		if abs(d) < 1e-12 {
			if o < bmin[axis] || o > bmax[axis] do return 0, 0, false
			continue
		}
		inv := 1.0 / d
		t0 := (bmin[axis] - o) * inv
		t1 := (bmax[axis] - o) * inv
		if t0 > t1 do t0, t1 = t1, t0
		if t0 > t_enter do t_enter = t0
		if t1 < t_exit  do t_exit  = t1
	}
	if t_enter > t_exit || t_exit < 0.0 do return 0, 0, false
	return max(t_enter, 0.0), t_exit, true
}

@(private = "file")
_raycast_voxel_grid_dda :: proc(
	grid:     SDF_Voxel_Grid_View,
	ro_loc:   [3]f32,
	rd_loc:   [3]f32,
	t_start:  f32,
	t_lim:    f32,
) -> (t_hit: f32, g_loc: [3]f32, hit: bool) {
	if !sdf_voxel_view_valid(grid) || len(grid.surface_bricks) == 0 do return 0, {0, 1, 0}, false
	init_d := sdf_eval_voxel_grid_dist_only(grid, ro_loc + rd_loc * t_start)
	if init_d <= 0.0 {
		_, g0 := sdf_eval_voxel_grid(grid, ro_loc + rd_loc * t_start)
		return t_start, g0, true
	}

	vox_sz := grid.voxel_size^
	brick_span := vox_sz * 4.0
	inv_brick := 1.0 / brick_span
	N_B :: SDF_VOXEL_BRICK_DIM
	PTS :: SDF_VOXEL_PTS
	min_step := max(vox_sz * 0.25, 0.004)

	p0 := ro_loc + rd_loc * (t_start + 1e-5)
	rel := (p0 - grid.origin^) * inv_brick
	bx := clamp(int(math.floor(rel.x)), 0, N_B - 1)
	by := clamp(int(math.floor(rel.y)), 0, N_B - 1)
	bz := clamp(int(math.floor(rel.z)), 0, N_B - 1)

	step_x := 1 if rd_loc.x >= 0 else -1
	step_y := 1 if rd_loc.y >= 0 else -1
	step_z := 1 if rd_loc.z >= 0 else -1

	t_dx := abs(brick_span / rd_loc.x) if abs(rd_loc.x) > 1e-8 else f32(1e30)
	t_dy := abs(brick_span / rd_loc.y) if abs(rd_loc.y) > 1e-8 else f32(1e30)
	t_dz := abs(brick_span / rd_loc.z) if abs(rd_loc.z) > 1e-8 else f32(1e30)

	next_bx := grid.origin^.x + f32(bx + (1 if step_x > 0 else 0)) * brick_span
	next_by := grid.origin^.y + f32(by + (1 if step_y > 0 else 0)) * brick_span
	next_bz := grid.origin^.z + f32(bz + (1 if step_z > 0 else 0)) * brick_span

	t_max_x := ((next_bx - p0.x) / rd_loc.x + t_start) if abs(rd_loc.x) > 1e-8 else f32(1e30)
	t_max_y := ((next_by - p0.y) / rd_loc.y + t_start) if abs(rd_loc.y) > 1e-8 else f32(1e30)
	t_max_z := ((next_bz - p0.z) / rd_loc.z + t_start) if abs(rd_loc.z) > 1e-8 else f32(1e30)

	t_cur := t_start
	for _ in 0 ..< (N_B * 3 + 4) {
		if t_cur > t_lim do break
		t_exit := min(t_max_x, min(t_max_y, t_max_z))
		t_seg := min(t_exit, t_lim)

		b_idx := (bz * N_B + by) * N_B + bx
		if grid.surface_bricks[b_idx] == 0 {
			// Skip solid-empty brick cleanly unless interior solid
			vx := bx * 4 + 2
			vy := by * 4 + 2
			vz := bz * 4 + 2
			if grid.sdf[(vz * PTS + vy) * PTS + vx] <= 0 {
				_, g := sdf_eval_voxel_grid(grid, ro_loc + rd_loc * t_cur)
				return t_cur, g, true
			}
		} else {
			t := t_cur
			prev_t := t_cur
			for _ in 0 ..< 48 {
				if t > t_seg do break
				d := sdf_eval_voxel_grid_dist_only(grid, ro_loc + rd_loc * t)
				if d <= 1e-3 {
					lo := prev_t
					hi := t
					for _ in 0 ..< 3 {
						mid := 0.5 * (lo + hi)
						if sdf_eval_voxel_grid_dist_only(grid, ro_loc + rd_loc * mid) <= 0.0 {
							hi = mid
						} else {
							lo = mid
						}
					}
					th := 0.5 * (lo + hi)
					_, gh := sdf_eval_voxel_grid(grid, ro_loc + rd_loc * th)
					return th, gh, true
				}
				prev_t = t
				t += max(d * 0.85, min_step)
			}
		}

		t_cur = t_exit
		if t_max_x <= t_max_y && t_max_x <= t_max_z {
			t_max_x += t_dx
			bx += step_x
			if bx < 0 || bx >= N_B do break
		} else if t_max_y <= t_max_z {
			t_max_y += t_dy
			by += step_y
			if by < 0 || by >= N_B do break
		} else {
			t_max_z += t_dz
			bz += step_z
			if bz < 0 || bz >= N_B do break
		}
	}
	return 0, {0, 1, 0}, false
}

SDF_Body_Filter_Proc :: #type proc(b: ^SDF_Body, user: rawptr) -> bool

@(private = "file")
_raycast_shape_against_pose :: proc(
	shape:   ^SDF_Shape,
	b_pos:   [3]f32,
	b_rot:   quaternion128,
	b_id:    u32,
	owner:   engine.Transform_Handle,
	channel: Collision_Channel,
	origin:  [3]f32,
	ndir:    [3]f32,
	best_t:  f32,
) -> (out_hit: SDF_Raycast_Hit, hit_t: f32, ok: bool) {
	hit_t = best_t
	has_warps := sdf_shape_has_warps(shape)
	if shape.kind == .Plane && !has_warps {
		ro_loc := sdf_quat_inv_rotate(b_rot, origin - b_pos)
		rd_loc := linalg.normalize0(sdf_quat_inv_rotate(b_rot, ndir))
		denom := linalg.dot(shape.plane_normal, rd_loc)
		if abs(denom) > 1e-6 {
			t := (shape.plane_dist - linalg.dot(shape.plane_normal, ro_loc)) / denom
			if t >= 0.0 && t < hit_t {
				return SDF_Raycast_Hit{
					body_id  = b_id,
					owner    = owner,
					channel  = channel,
					position = origin + ndir * t,
					normal   = sdf_quat_rotate(b_rot, shape.plane_normal),
					distance = t,
				}, t, true
			}
		}
		return {}, best_t, false
	}

	if shape.kind == .Compound && shape.compound != nil && !has_warps {
		best := best_t
		for &sub in shape.compound.subs {
			sp := b_pos + sdf_quat_rotate(b_rot, sub.local_pos)
			sr := linalg.normalize(b_rot * sub.local_rot)
			if sub_h, sub_t, sub_ok := _raycast_shape_against_pose(&sub.shape, sp, sr, b_id, owner, channel, origin, ndir, best); sub_ok && sub_t < best {
				best = sub_t
				out_hit = sub_h
				hit_t = sub_t
				ok = true
			}
		}
		return
	}

	// Analytic Sphere fast path
	if shape.kind == .Sphere && !has_warps {
		oc := origin - b_pos
		hb := linalg.dot(oc, ndir)
		c_val := linalg.length2(oc) - shape.radius * shape.radius
		disc := hb * hb - c_val
		if disc >= 0.0 {
			sq := math.sqrt(disc)
			t := -hb - sq
			if t < 0.0 && (-hb + sq) >= 0.0 do t = 0.0
			if t >= 0.0 && t < hit_t {
				pw := origin + ndir * t
				return SDF_Raycast_Hit{
					body_id  = b_id,
					owner    = owner,
					channel  = channel,
					position = pw,
					normal   = linalg.normalize0(pw - b_pos),
					distance = t,
				}, t, true
			}
		}
		return {}, best_t, false
	}

	ro_loc := sdf_quat_inv_rotate(b_rot, origin - b_pos)
	rd_loc := linalg.normalize0(sdf_quat_inv_rotate(b_rot, ndir))

	// Analytic Box fast path
	if shape.kind == .Box && !has_warps {
		he := shape.half_extents
		ts, _, box_ok := _ray_hit_aabb_minmax(ro_loc, rd_loc, -he, he)
		if box_ok && ts < hit_t {
			p_hit := ro_loc + rd_loc * ts
			g_loc: [3]f32
			if ts == 0.0 {
				_, g_loc = sdf_eval_box(p_hit, he)
			} else {
				dx := abs(abs(p_hit.x) - he.x)
				dy := abs(abs(p_hit.y) - he.y)
				dz := abs(abs(p_hit.z) - he.z)
				if dy <= dx && dy <= dz {
					g_loc = {0, 1.0 if p_hit.y >= 0 else -1.0, 0}
				} else if dx <= dz {
					g_loc = {1.0 if p_hit.x >= 0 else -1.0, 0, 0}
				} else {
					g_loc = {0, 0, 1.0 if p_hit.z >= 0 else -1.0}
				}
			}
			return SDF_Raycast_Hit{
				body_id  = b_id,
				owner    = owner,
				channel  = channel,
				position = origin + ndir * ts,
				normal   = sdf_quat_rotate(b_rot, g_loc),
				distance = ts,
			}, ts, true
		}
		return {}, best_t, false
	}

	// Analytic Cylinder fast path
	if shape.kind == .Cylinder && !has_warps {
		r := shape.radius
		hh := shape.half_height
		t_in := f32(0.0)
		t_out := hit_t
		hit_n := [3]f32{0, 1, 0}

		// Clip against Y slabs [-hh, +hh]
		if abs(rd_loc.y) < 1e-8 {
			if abs(ro_loc.y) > hh do return {}, best_t, false
		} else {
			inv_y := 1.0 / rd_loc.y
			ty0 := (-hh - ro_loc.y) * inv_y
			ty1 := ( hh - ro_loc.y) * inv_y
			ny0 := [3]f32{0, -1, 0}
			ny1 := [3]f32{0,  1, 0}
			if ty0 > ty1 {
				ty0, ty1 = ty1, ty0
				ny0, ny1 = ny1, ny0
			}
			_ = ny1
			if ty0 > t_in {
				t_in = ty0
				hit_n = ny0
			}
			if ty1 < t_out do t_out = ty1
			if t_in > t_out do return {}, best_t, false
		}

		// Clip against infinite barrel x^2 + z^2 <= r^2
		a_cyl := rd_loc.x * rd_loc.x + rd_loc.z * rd_loc.z
		b_cyl := ro_loc.x * rd_loc.x + ro_loc.z * rd_loc.z
		c_cyl := ro_loc.x * ro_loc.x + ro_loc.z * ro_loc.z - r * r
		if a_cyl < 1e-10 {
			if c_cyl > 0.0 do return {}, best_t, false
		} else {
			disc := b_cyl * b_cyl - a_cyl * c_cyl
			if disc < 0.0 do return {}, best_t, false
			sq := math.sqrt(disc)
			inv_a := 1.0 / a_cyl
			tc0 := (-b_cyl - sq) * inv_a
			tc1 := (-b_cyl + sq) * inv_a
			if tc0 > t_in {
				t_in = tc0
				hp := ro_loc + rd_loc * tc0
				hit_n = linalg.normalize0([3]f32{hp.x, 0, hp.z})
				if linalg.length2(hit_n) < 1e-6 do hit_n = {1, 0, 0}
			}
			if tc1 < t_out do t_out = tc1
			if t_in > t_out do return {}, best_t, false
		}

		if t_in < hit_t && t_in >= 0.0 {
			if t_in == 0.0 {
				_, hit_n = sdf_eval_cylinder(ro_loc, hh, r)
			}
			return SDF_Raycast_Hit{
				body_id  = b_id,
				owner    = owner,
				channel  = channel,
				position = origin + ndir * t_in,
				normal   = sdf_quat_rotate(b_rot, hit_n),
				distance = t_in,
			}, t_in, true
		}
		return {}, best_t, false
	}

	// Analytic Convex hull plane clipping fast path
	if shape.kind == .CSG_Convex && shape.convex != nil && !has_warps {
		cp := shape.convex
		t_in := f32(0.0)
		t_out := hit_t
		hit_n := [3]f32{0, 1, 0}
		missed := false
		for pl in cp.planes {
			n := [3]f32{pl.x, pl.y, pl.z}
			denom := linalg.dot(n, rd_loc)
			dist0 := linalg.dot(n, ro_loc) - pl.w
			if abs(denom) < 1e-8 {
				if dist0 > 0.0 { missed = true; break }
				continue
			}
			t_p := -dist0 / denom
			if denom < 0.0 {
				if t_p > t_in { t_in = t_p; hit_n = n }
			} else {
				if t_p < t_out { t_out = t_p }
			}
			if t_in > t_out { missed = true; break }
		}
		if !missed && t_in < hit_t {
			if t_in == 0.0 do _, hit_n = sdf_eval_convex(cp, ro_loc)
			return SDF_Raycast_Hit{
				body_id  = b_id,
				owner    = owner,
				channel  = channel,
				position = origin + ndir * t_in,
				normal   = sdf_quat_rotate(b_rot, hit_n),
				distance = t_in,
			}, t_in, true
		}
		return {}, best_t, false
	}

	t_start, t_end: f32
	loc_ok: bool
	if shape.kind == .Plane {
		t_start, t_end, loc_ok = 0.0, hit_t, true
	} else {
		t_start, t_end, loc_ok = _ray_hit_aabb_minmax(ro_loc, rd_loc, shape.local_aabb_min - {0.02, 0.02, 0.02}, shape.local_aabb_max + {0.02, 0.02, 0.02})
	}
	if !loc_ok || t_start > hit_t do return {}, best_t, false
	t_lim := min(t_end, hit_t)

	// Brick-DDA fast path for Voxel_Grid
	if shape.kind == .Voxel_Grid && sdf_voxel_view_valid(shape.voxel_grid) && !has_warps {
		if t_hit, gh, v_ok := _raycast_voxel_grid_dda(shape.voxel_grid, ro_loc, rd_loc, t_start, t_lim); v_ok && t_hit < hit_t {
			return SDF_Raycast_Hit{
				body_id  = b_id,
				owner    = owner,
				channel  = channel,
				position = origin + ndir * t_hit,
				normal   = sdf_quat_rotate(b_rot, gh),
				distance = t_hit,
			}, t_hit, true
		}
		return {}, best_t, false
	}

	t := t_start
	prev_t := t_start
	init_d, _ := sdf_eval_local(shape, ro_loc + rd_loc * t)
	if init_d <= 0.0 {
		_, g0 := sdf_eval_local(shape, ro_loc + rd_loc * t)
		return SDF_Raycast_Hit{
			body_id  = b_id,
			owner    = owner,
			channel  = channel,
			position = origin + ndir * t,
			normal   = sdf_quat_rotate(b_rot, g0),
			distance = t,
		}, t, true
	}

	min_step := max((t_lim - t_start) * 0.0025, f32(0.002)) if has_warps else max((t_lim - t_start) * 0.005, f32(0.004))
	max_iters := 160 if has_warps else 96
	step_scale := f32(0.55) if has_warps else f32(0.85)
	for _ in 0 ..< max_iters {
		if t > t_lim do break
		p := ro_loc + rd_loc * t
		d, _ := sdf_eval_local(shape, p)
		if d <= 1e-3 {
			lo := prev_t
			hi := t
			for _ in 0 ..< 4 {
				mid := 0.5 * (lo + hi)
				dm, _ := sdf_eval_local(shape, ro_loc + rd_loc * mid)
				if dm <= 0.0 {
					hi = mid
				} else {
					lo = mid
				}
			}
			t_hit := 0.5 * (lo + hi)
			if t_hit < hit_t {
				_, gh := sdf_eval_local(shape, ro_loc + rd_loc * t_hit)
				return SDF_Raycast_Hit{
					body_id  = b_id,
					owner    = owner,
					channel  = channel,
					position = origin + ndir * t_hit,
					normal   = sdf_quat_rotate(b_rot, gh),
					distance = t_hit,
				}, t_hit, true
			}
			break
		}
		prev_t = t
		t += max(d * step_scale, min_step)
	}
	return {}, best_t, false
}

sdf_raycast :: proc(
	w:             ^SDF_World,
	origin:        [3]f32,
	dir:           [3]f32,
	max_dist:      f32 = 100.0,
	mask:          Collision_Mask = MASK_WEAPON_TRACE,
	ignore_body:   u32 = SDF_INVALID_BODY,
	custom_filter: SDF_Body_Filter_Proc = nil,
	filter_user:   rawptr = nil,
) -> (hit: SDF_Raycast_Hit, ok: bool) {
	if w == nil || max_dist <= 0 do return {}, false
	ndir := linalg.normalize0(dir)
	if linalg.length2(ndir) < 0.5 do return {}, false

	best_t := max_dist

	for &b in w.bodies {
		if !b.active || b.id == ignore_body do continue
		if b.is_trigger && (mask & CHANNEL_TRIGGER_SENSOR) == 0 do continue
		eff_blk := b.blocks_channels
		if b.is_trigger && eff_blk == 0 do eff_blk = CHANNEL_TRIGGER_SENSOR
		if (mask & eff_blk) == 0 do continue
		if custom_filter != nil && !custom_filter(&b, filter_user) do continue

		if b.shape.kind != .Plane {
			te, _, aabb_ok := _ray_hit_aabb_minmax(origin, ndir, b.world_aabb_min, b.world_aabb_max)
			if !aabb_ok || te > best_t do continue
		}

		if sub_h, sub_t, sub_ok := _raycast_shape_against_pose(&b.shape, b.pos, b.rot, b.id, b.owner, b.channel, origin, ndir, best_t); sub_ok && sub_t < best_t {
			best_t = sub_t
			hit = sub_h
			ok = true
		}
	}
	return
}

// Swept sphere cast along `[origin, origin + ndir * max_dist]`.
sdf_sphere_cast :: proc(
	w:             ^SDF_World,
	origin:        [3]f32,
	dir:           [3]f32,
	radius:        f32,
	max_dist:      f32 = 100.0,
	mask:          Collision_Mask = MASK_WEAPON_TRACE,
	ignore_body:   u32 = SDF_INVALID_BODY,
	custom_filter: SDF_Body_Filter_Proc = nil,
	filter_user:   rawptr = nil,
) -> (hit: SDF_Raycast_Hit, ok: bool) {
	if w == nil || max_dist <= 0 || radius <= 0 do return {}, false
	ndir := linalg.normalize0(dir)
	if linalg.length2(ndir) < 0.5 do return {}, false

	best_t := max_dist
	r := radius

	for &b in w.bodies {
		if !b.active || b.id == ignore_body || b.is_trigger do continue
		if (mask & b.blocks_channels) == 0 do continue
		if custom_filter != nil && !custom_filter(&b, filter_user) do continue

		if b.shape.kind != .Plane {
			r_pad := [3]f32{r + 0.02, r + 0.02, r + 0.02}
			te, _, aabb_ok := _ray_hit_aabb_minmax(origin, ndir, b.world_aabb_min - r_pad, b.world_aabb_max + r_pad)
			if !aabb_ok || te > best_t do continue
		}

		ro_loc := sdf_quat_inv_rotate(b.rot, origin - b.pos)
		rd_loc := linalg.normalize0(sdf_quat_inv_rotate(b.rot, ndir))

		has_warps := sdf_shape_has_warps(&b.shape)
		if b.shape.kind == .Plane && !has_warps {
			denom := linalg.dot(b.shape.plane_normal, rd_loc)
			if abs(denom) > 1e-6 {
				t := (b.shape.plane_dist + r - linalg.dot(b.shape.plane_normal, ro_loc)) / denom
				if t >= 0.0 && t < best_t {
					nw := sdf_quat_rotate(b.rot, b.shape.plane_normal)
					best_t = t
					hit = SDF_Raycast_Hit{
						body_id  = b.id,
						owner    = b.owner,
						channel  = b.channel,
						position = origin + ndir * t - nw * r,
						normal   = nw,
						distance = t,
					}
					ok = true
				}
			}
			continue
		}

		r_pad := [3]f32{r + 0.02, r + 0.02, r + 0.02}
		t_start, t_end, loc_ok := _ray_hit_aabb_minmax(ro_loc, rd_loc, b.shape.local_aabb_min - r_pad, b.shape.local_aabb_max + r_pad)
		if !loc_ok || t_start > best_t do continue
		t_lim := min(t_end, best_t)

		t := t_start
		prev_t := t_start
		d0, g0 := _eval_cast_point(&b.shape, ro_loc + rd_loc * t, r)
		if d0 <= r {
			nw := sdf_quat_rotate(b.rot, g0)
			best_t = t
			hit = SDF_Raycast_Hit{
				body_id  = b.id,
				owner    = b.owner,
				channel  = b.channel,
				position = origin + ndir * t - nw * r,
				normal   = nw,
				distance = t,
			}
			ok = true
			continue
		}

		min_step := max((t_lim - t_start) * 0.0025, f32(0.002)) if has_warps else max((t_lim - t_start) * 0.005, f32(0.004))
		max_iters := 160 if has_warps else 96
		step_scale := f32(0.55) if has_warps else f32(0.85)
		for _ in 0 ..< max_iters {
			if t > t_lim do break
			d, _ := _eval_cast_point(&b.shape, ro_loc + rd_loc * t, r)
			if d <= r + 1e-3 {
				lo := prev_t
				hi := t
				for _ in 0 ..< 4 {
					mid := 0.5 * (lo + hi)
					dm, _ := _eval_cast_point(&b.shape, ro_loc + rd_loc * mid, r)
					if dm <= r {
						hi = mid
					} else {
						lo = mid
					}
				}
				t_hit := 0.5 * (lo + hi)
				if t_hit < best_t {
					_, gh := _eval_cast_point(&b.shape, ro_loc + rd_loc * t_hit, r)
					nw := sdf_quat_rotate(b.rot, gh)
					best_t = t_hit
					hit = SDF_Raycast_Hit{
						body_id  = b.id,
						owner    = b.owner,
						channel  = b.channel,
						position = origin + ndir * t_hit - nw * r,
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

// Swept capsule cast for segment `[p0, p1]` of radius `radius` moved along `ndir`.
sdf_capsule_cast :: proc(
	w:             ^SDF_World,
	p0, p1:        [3]f32,
	radius:        f32,
	dir:           [3]f32,
	max_dist:      f32 = 100.0,
	mask:          Collision_Mask = MASK_WEAPON_TRACE,
	ignore_body:   u32 = SDF_INVALID_BODY,
	custom_filter: SDF_Body_Filter_Proc = nil,
	filter_user:   rawptr = nil,
) -> (hit: SDF_Raycast_Hit, ok: bool) {
	if w == nil || max_dist <= 0 || radius <= 0 do return {}, false
	ndir := linalg.normalize0(dir)
	if linalg.length2(ndir) < 0.5 do return {}, false

	best_t := max_dist
	r := radius
	cap_c := (p0 + p1) * 0.5
	seg_half := linalg.length(p1 - p0) * 0.5
	cap_r := seg_half + r

	for &b in w.bodies {
		if !b.active || b.id == ignore_body || b.is_trigger do continue
		if (mask & b.blocks_channels) == 0 do continue
		if custom_filter != nil && !custom_filter(&b, filter_user) do continue

		if b.shape.kind != .Plane {
			pad := [3]f32{cap_r + 0.02, cap_r + 0.02, cap_r + 0.02}
			te, _, aabb_ok := _ray_hit_aabb_minmax(cap_c, ndir, b.world_aabb_min - pad, b.world_aabb_max + pad)
			if !aabb_ok || te > best_t do continue
		}

		p0_loc := sdf_quat_inv_rotate(b.rot, p0 - b.pos)
		p1_loc := sdf_quat_inv_rotate(b.rot, p1 - b.pos)
		rd_loc := linalg.normalize0(sdf_quat_inv_rotate(b.rot, ndir))

		eval_cap_at :: #force_inline proc(sh: ^SDF_Shape, a0, a1, rdl: [3]f32, t, rad: f32) -> (bp: [3]f32, d: f32, g: [3]f32) {
			s0 := a0 + rdl * t
			s1 := a1 + rdl * t
			bp, d, g = sdf_optimize_edge_gss_local(sh, s0, s1, 5)
			if sh.kind == .Faker_Mesh {
				d_eval, g_eval := _eval_cast_point(sh, bp, rad)
				if d_eval > d {
					d = d_eval
					g = g_eval
				}
			}
			return
		}

		t_start := f32(0.0)
		t_lim := best_t
		if b.shape.kind != .Plane {
			pad := [3]f32{cap_r + 0.02, cap_r + 0.02, cap_r + 0.02}
			ts, te, loc_ok := _ray_hit_aabb_minmax((p0_loc + p1_loc) * 0.5, rd_loc, b.shape.local_aabb_min - pad, b.shape.local_aabb_max + pad)
			if !loc_ok || ts > best_t do continue
			t_start = ts
			t_lim = min(te, best_t)
		}

		t := t_start
		prev_t := t_start
		bp0, d0, g0 := eval_cap_at(&b.shape, p0_loc, p1_loc, rd_loc, t, r)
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

		min_step := max((t_lim - t_start) * 0.006, 0.005)
		for _ in 0 ..< 80 {
			if t > t_lim do break
			bp, d, g := eval_cap_at(&b.shape, p0_loc, p1_loc, rd_loc, t, r)
			if d <= r + 1e-3 {
				lo := prev_t
				hi := t
				for _ in 0 ..< 4 {
					mid := 0.5 * (lo + hi)
					_, dm, _ := eval_cap_at(&b.shape, p0_loc, p1_loc, rd_loc, mid, r)
					if dm <= r {
						hi = mid
					} else {
						lo = mid
					}
				}
				t_hit := 0.5 * (lo + hi)
				if t_hit < best_t {
					bph, _, gh := eval_cap_at(&b.shape, p0_loc, p1_loc, rd_loc, t_hit, r)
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
			_ = bp
			_ = g
			prev_t = t
			t += max((d - r) * 0.8, min_step)
		}
	}
	return
}
