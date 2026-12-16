package physics_sdf

// SDF Sphere-Tracing + Binary Bisection Raycaster (`sdf_raycast`).
// Works identically on analytic primitives, CSG convex hulls, live `CSG_Voxel_Grid`,
// baked `SDF_Brickmap`, and live carved `.fmesh` (`mesh_sdf - cut_sdf`) with zero
// collider rebuilds!

import "core:math"
import "core:math/linalg"
import engine "haati:engine"

@(private = "package")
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
	min_s := _fm_min_abs_scale(fm)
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
		// Inside carved hole air or outside a sharp rim: `max(d_mesh, d_cut)` is an exact
		// conservative lower bound (passes cleanly through holes when `d_cut > r`, never overshoots rims).
		g_out := g_mesh if d_mesh >= d_cut else g_cut
		if d_mesh > 0.0 && d_cut > 0.0 {
			g_rim := linalg.normalize0(g_mesh + g_cut)
			if linalg.length2(g_rim) > 0.25 do g_out = g_rim
		}
		return max(d_mesh, d_cut), g_out
	}
	return max(d_mesh, d_cut), g_mesh if d_mesh >= d_cut else g_cut
}

@(private = "package")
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

SDF_Body_Filter_Proc :: #type proc(b: ^SDF_Body, user: rawptr) -> bool

@(private = "file")
_raycast_shape_against_pose :: proc(
	shape:            ^SDF_Shape,
	b_pos:            [3]f32,
	b_rot:            quaternion128,
	b_id:             u32,
	owner:            engine.Transform_Handle,
	channel:          Collision_Channel,
	origin:           [3]f32,
	ndir:             [3]f32,
	best_t:           f32,
	include_triggers: bool = false,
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
			if !include_triggers && sub.is_trigger do continue
			sp := b_pos + sdf_quat_rotate(b_rot, sub.local_pos)
			sr := linalg.normalize(b_rot * sub.local_rot)
			if sub_h, sub_t, sub_ok := _raycast_shape_against_pose(&sub.shape, sp, sr, b_id, owner, channel, origin, ndir, best, include_triggers); sub_ok && sub_t < best {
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

	// Analytic Capsule fast path (vertical local segment [-hh, +hh] on Y with radius r)
	if shape.kind == .Capsule && !has_warps {
		r  := shape.radius
		hh := shape.half_height
		if d0, g0 := sdf_eval_capsule(ro_loc, hh, r); d0 <= 0.0 {
			return SDF_Raycast_Hit{
				body_id  = b_id,
				owner    = owner,
				channel  = channel,
				position = origin,
				normal   = sdf_quat_rotate(b_rot, g0),
				distance = 0.0,
			}, 0.0, true
		}

		best_cap_t := hit_t
		best_cap_n := [3]f32{0, 1, 0}
		cap_hit    := false

		// 1. Finite cylinder barrel x^2 + z^2 = r^2, y in [-hh, +hh]
		a_cyl := rd_loc.x * rd_loc.x + rd_loc.z * rd_loc.z
		b_cyl := ro_loc.x * rd_loc.x + ro_loc.z * rd_loc.z
		c_cyl := ro_loc.x * ro_loc.x + ro_loc.z * ro_loc.z - r * r
		if a_cyl > 1e-10 {
			disc := b_cyl * b_cyl - a_cyl * c_cyl
			if disc >= 0.0 {
				t_bar := (-b_cyl - math.sqrt(disc)) / a_cyl
				if t_bar >= 0.0 && t_bar < best_cap_t {
					py := ro_loc.y + rd_loc.y * t_bar
					if py >= -hh && py <= hh {
						best_cap_t = t_bar
						hp := ro_loc + rd_loc * t_bar
						best_cap_n = linalg.normalize0([3]f32{hp.x, 0, hp.z})
						if linalg.length2(best_cap_n) < 1e-6 do best_cap_n = {1, 0, 0}
						cap_hit = true
					}
				}
			}
		}

		// 2. Top & bottom hemispherical end-caps at (0, +/-hh, 0)
		for cap_y in ([2]f32{hh, -hh}) {
			oc := [3]f32{ro_loc.x, ro_loc.y - cap_y, ro_loc.z}
			hb := linalg.dot(oc, rd_loc)
			cv := linalg.length2(oc) - r * r
			disc := hb * hb - cv
			if disc >= 0.0 {
				t_s := -hb - math.sqrt(disc)
				if t_s >= 0.0 && t_s < best_cap_t {
					best_cap_t = t_s
					hp := ro_loc + rd_loc * t_s
					best_cap_n = linalg.normalize0([3]f32{hp.x, hp.y - cap_y, hp.z})
					if linalg.length2(best_cap_n) < 1e-6 do best_cap_n = {0, cap_y >= 0 ? 1.0 : -1.0, 0}
					cap_hit = true
				}
			}
		}

		if cap_hit {
			return SDF_Raycast_Hit{
				body_id  = b_id,
				owner    = owner,
				channel  = channel,
				position = origin + ndir * best_cap_t,
				normal   = sdf_quat_rotate(b_rot, best_cap_n),
				distance = best_cap_t,
			}, best_cap_t, true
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
		if len(cp.planes) == 0 do return {}, best_t, false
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

	t := t_start
	prev_t := t_start
	init_d, g0 := sdf_eval_local(shape, ro_loc + rd_loc * t, include_triggers)
	if init_d <= 0.0 {
		return SDF_Raycast_Hit{
			body_id  = b_id,
			owner    = owner,
			channel  = channel,
			position = origin + ndir * t,
			normal   = sdf_quat_rotate(b_rot, g0),
			distance = t,
		}, t, true
	}

	min_step, max_iters := _sdf_march_params(shape, t_lim - t_start, has_warps, 160 if has_warps else 96)
	step_scale := f32(0.55) if has_warps else f32(0.85)
	for _ in 0 ..< max_iters {
		if t > t_lim do break
		p := ro_loc + rd_loc * t
		d, _ := sdf_eval_local(shape, p, include_triggers)
		if d <= 1e-3 {
			lo := prev_t
			hi := t
			for _ in 0 ..< 4 {
				mid := 0.5 * (lo + hi)
				dm, _ := sdf_eval_local(shape, ro_loc + rd_loc * mid, include_triggers)
				if dm <= 0.0 {
					hi = mid
				} else {
					lo = mid
				}
			}
			t_hit := 0.5 * (lo + hi)
			if t_hit < hit_t {
				_, gh := sdf_eval_local(shape, ro_loc + rd_loc * t_hit, include_triggers)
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

@(private = "package")
_sdf_march_params :: #force_inline proc(
	shape:      ^SDF_Shape,
	span:       f32,
	has_warps:  bool,
	base_iters: int,
) -> (min_step: f32, max_iters: int) {
	// Cap `min_step` to a thin-wall-safe upper bound so long chords across 60-120m level SDFs
	// never step cleanly across 0.10-0.25m walls/floors.
	cap_step := f32(0.025)
	if shape != nil {
		#partial switch shape.kind {
		case .Mesh_SDF:
			if shape.brickmap != nil && shape.brickmap.voxel_size > 0 {
				cap_step = min(cap_step, max(shape.brickmap.voxel_size * 0.5, f32(0.008)))
			}
		case .Faker_Mesh:
			if shape.faker_mesh != nil && shape.faker_mesh.mesh_sdf != nil && shape.faker_mesh.mesh_sdf.voxel_size > 0 {
				cap_step = min(cap_step, max(shape.faker_mesh.mesh_sdf.voxel_size * 0.5, f32(0.008)))
			}
		case .Voxel_Grid:
			if shape.voxel_grid64.voxel_size != nil && shape.voxel_grid64.voxel_size^ > 0 {
				cap_step = min(cap_step, max(shape.voxel_grid64.voxel_size^ * 0.5, f32(0.008)))
			}
		}
	}
	eff_span := max(span, f32(0.0))
	if has_warps {
		min_step = clamp(eff_span * 0.0025, f32(0.002), min(cap_step, f32(0.015)))
	} else {
		min_step = clamp(eff_span * 0.002, f32(0.004), cap_step)
	}
	needed := int(eff_span / max(min_step, f32(0.004))) + 16
	max_iters = clamp(max(base_iters, min(needed, 512)), base_iters, 512)
	return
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
	any_hit:       bool = false,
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

		// Reject non-intersecting AABBs BEFORE invoking indirect `custom_filter` (eliminates >95% of filter calls!)
		if b.shape.kind != .Plane {
			te, _, aabb_ok := _ray_hit_aabb_minmax(origin, ndir, b.world_aabb_min, b.world_aabb_max)
			if !aabb_ok || te > best_t do continue
		}
		if custom_filter != nil && !custom_filter(&b, filter_user) do continue

		inc_trig := b.is_trigger || ((u32(mask) & u32(CHANNEL_TRIGGER_SENSOR)) != 0)
		if sub_h, sub_t, sub_ok := _raycast_shape_against_pose(&b.shape, b.pos, b.rot, b.id, b.owner, b.channel, origin, ndir, best_t, inc_trig); sub_ok && sub_t < best_t {
			best_t = sub_t
			hit = sub_h
			ok = true
			if any_hit do return hit, true
		}
	}
	return
}

// Zero-allocation multi-hit raycast returning all hits along `[origin, origin + ndir * max_dist]`
// sorted ascending by distance into caller-owned `out_hits`.
sdf_raycast_all :: proc(
	w:             ^SDF_World,
	origin:        [3]f32,
	dir:           [3]f32,
	max_dist:      f32,
	out_hits:      []SDF_Raycast_Hit,
	mask:          Collision_Mask = MASK_WEAPON_TRACE,
	ignore_body:   u32 = SDF_INVALID_BODY,
	custom_filter: SDF_Body_Filter_Proc = nil,
	filter_user:   rawptr = nil,
) -> int {
	if w == nil || max_dist <= 0 || len(out_hits) == 0 do return 0
	ndir := linalg.normalize0(dir)
	if linalg.length2(ndir) < 0.5 do return 0

	count := 0
	for &b in w.bodies {
		if !b.active || b.id == ignore_body do continue
		if b.is_trigger && (mask & CHANNEL_TRIGGER_SENSOR) == 0 do continue
		eff_blk := b.blocks_channels
		if b.is_trigger && eff_blk == 0 do eff_blk = CHANNEL_TRIGGER_SENSOR
		if (mask & eff_blk) == 0 do continue

		limit_t := count == len(out_hits) ? out_hits[count - 1].distance : max_dist
		if b.shape.kind != .Plane {
			te, _, aabb_ok := _ray_hit_aabb_minmax(origin, ndir, b.world_aabb_min, b.world_aabb_max)
			if !aabb_ok || te > limit_t do continue
		}
		if custom_filter != nil && !custom_filter(&b, filter_user) do continue

		inc_trig := b.is_trigger || ((u32(mask) & u32(CHANNEL_TRIGGER_SENSOR)) != 0)
		if sub_h, sub_t, sub_ok := _raycast_shape_against_pose(&b.shape, b.pos, b.rot, b.id, b.owner, b.channel, origin, ndir, limit_t, inc_trig); sub_ok && sub_t < limit_t {
			// Insertion-sort ascending by distance into `out_hits` (zero heap alloc!)
			ins := count
			if ins < len(out_hits) {
				count += 1
			} else {
				ins = len(out_hits) - 1
			}
			for ins > 0 && out_hits[ins - 1].distance > sub_h.distance {
				out_hits[ins] = out_hits[ins - 1]
				ins -= 1
			}
			out_hits[ins] = sub_h
		}
	}
	return count
}

// Collects candidate body IDs overlapping `[qmin, qmax]` using the cached sorted-X static SAP
// (`O(log N_static + K)`) whenever broadphase data is fresh, falling back cleanly to `w.bodies`.
@(private = "package")
_sdf_query_aabb_candidates :: proc(
	w:       ^SDF_World,
	qmin:    [3]f32,
	qmax:    [3]f32,
	mask:    Collision_Mask,
	ignore:  u32,
	out_ids: ^[dynamic]u32,
) {
	clear(out_ids)
	if w == nil || len(w.bodies) == 0 do return

	use_sap := !w._sap_dirty && w._bp_static_ready &&
		len(w._bp_static_entries) == len(w._bp_static_prefix_max) &&
		(len(w._bp_static_entries) + len(w._bp_infinite_static_ids) + len(w._bp_dyn_ids) > 0)

	if use_sap {
		for sid in w._bp_infinite_static_ids {
			if sid == ignore || int(sid) >= len(w.bodies) do continue
			b := &w.bodies[sid]
			if !b.active || b.is_trigger || (mask & b.blocks_channels) == 0 do continue
			append(out_ids, sid)
		}
		se_len := len(w._bp_static_entries)
		if se_len > 0 {
			lo := 0
			hi := se_len
			for lo < hi {
				mid := lo + ((hi - lo) >> 1)
				if w._bp_static_entries[mid].min_a <= qmax.x {
					lo = mid + 1
				} else {
					hi = mid
				}
			}
			for idx := hi - 1; idx >= 0; idx -= 1 {
				if w._bp_static_prefix_max[idx] < qmin.x do break
				se := w._bp_static_entries[idx]
				if se.id == ignore do continue
				if (se.flags & 2) != 0 do continue // is_trigger
				if (u32(mask) & ((se.flags >> 2) & 0xFF)) == 0 do continue
				if se.max_a >= qmin.x &&
				   se.min_b <= qmax.y && se.max_b >= qmin.y &&
				   se.min_c <= qmax.z && se.max_c >= qmin.z {
					append(out_ids, se.id)
				}
			}
		}
		for did in w._bp_dyn_ids {
			if did == ignore || int(did) >= len(w.bodies) do continue
			b := &w.bodies[did]
			if !b.active || b.is_trigger || (mask & b.blocks_channels) == 0 do continue
			if b.shape.kind == .Plane ||
			   (b.world_aabb_max.x >= qmin.x && b.world_aabb_min.x <= qmax.x &&
			    b.world_aabb_max.y >= qmin.y && b.world_aabb_min.y <= qmax.y &&
			    b.world_aabb_max.z >= qmin.z && b.world_aabb_min.z <= qmax.z) {
				append(out_ids, did)
			}
		}
		return
	}

	for &b in w.bodies {
		if !b.active || b.id == ignore || b.is_trigger do continue
		if (mask & b.blocks_channels) == 0 do continue
		if b.shape.kind == .Plane ||
		   (b.world_aabb_max.x >= qmin.x && b.world_aabb_min.x <= qmax.x &&
		    b.world_aabb_max.y >= qmin.y && b.world_aabb_min.y <= qmax.y &&
		    b.world_aabb_max.z >= qmin.z && b.world_aabb_min.z <= qmax.z) {
			append(out_ids, b.id)
		}
	}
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
	end_p := origin + ndir * max_dist
	qpad := [3]f32{r + 0.03, r + 0.03, r + 0.03}
	qmin := linalg.min(origin, end_p) - qpad
	qmax := linalg.max(origin, end_p) + qpad
	cands := make([dynamic]u32, 0, 32, context.temp_allocator)
	_sdf_query_aabb_candidates(w, qmin, qmax, mask, ignore_body, &cands)

	for bid in cands {
		b := &w.bodies[bid]

		if b.shape.kind != .Plane {
			r_pad := [3]f32{r + 0.02, r + 0.02, r + 0.02}
			te, _, aabb_ok := _ray_hit_aabb_minmax(origin, ndir, b.world_aabb_min - r_pad, b.world_aabb_max + r_pad)
			if !aabb_ok || te > best_t do continue
		}
		if custom_filter != nil && !custom_filter(b, filter_user) do continue

		ro_loc := sdf_quat_inv_rotate(b.rot, origin - b.pos)
		rd_loc := linalg.normalize0(sdf_quat_inv_rotate(b.rot, ndir))

		has_warps := sdf_shape_has_warps(&b.shape)
		if b.shape.kind == .Plane && !has_warps {
			d0 := linalg.dot(b.shape.plane_normal, ro_loc) - b.shape.plane_dist
			if d0 <= r {
				if 0.0 < best_t {
					nw := sdf_quat_rotate(b.rot, b.shape.plane_normal)
					best_t = 0.0
					hit = SDF_Raycast_Hit{
						body_id  = b.id,
						owner    = b.owner,
						channel  = b.channel,
						position = origin - nw * r,
						normal   = nw,
						distance = 0.0,
					}
					ok = true
				}
			} else {
				denom := linalg.dot(b.shape.plane_normal, rd_loc)
				if denom < -1e-6 {
					t := (r - d0) / denom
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

		min_step, max_iters := _sdf_march_params(&b.shape, t_lim - t_start, has_warps, 160 if has_warps else 96)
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
	end_c := cap_c + ndir * max_dist
	qpad := [3]f32{cap_r + 0.03, cap_r + 0.03, cap_r + 0.03}
	qmin := linalg.min(cap_c, end_c) - qpad
	qmax := linalg.max(cap_c, end_c) + qpad
	cands := make([dynamic]u32, 0, 32, context.temp_allocator)
	_sdf_query_aabb_candidates(w, qmin, qmax, mask, ignore_body, &cands)

	for bid in cands {
		b := &w.bodies[bid]

		if b.shape.kind != .Plane {
			pad := [3]f32{cap_r + 0.02, cap_r + 0.02, cap_r + 0.02}
			te, _, aabb_ok := _ray_hit_aabb_minmax(cap_c, ndir, b.world_aabb_min - pad, b.world_aabb_max + pad)
			if !aabb_ok || te > best_t do continue
		}
		if custom_filter != nil && !custom_filter(b, filter_user) do continue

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

		has_warps := sdf_shape_has_warps(&b.shape)
		step_scale: f32 = 0.55 if has_warps else 0.8
		min_step, max_iters := _sdf_march_params(&b.shape, t_lim - t_start, has_warps, 80)
		for _ in 0 ..< max_iters {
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
			t += max((d - r) * step_scale, min_step)
		}
	}
	return
}

// Zero-allocation sphere overlap query against all active SDF bodies (analytic primitives,
// convex hulls, CSG voxel grids, brickmaps, compound shapes, and optional triggers).
sdf_overlap_sphere_all :: proc(
	w:                ^SDF_World,
	center:           [3]f32,
	radius:           f32,
	mask:             Collision_Mask = MASK_ALL,
	ignore_body:      u32 = SDF_INVALID_BODY,
	out_bodies:       []u32,
	include_triggers: bool = true,
	filter:           SDF_Body_Filter_Proc = nil,
	filter_user:      rawptr = nil,
) -> int {
	if w == nil || radius <= 0.0 || len(out_bodies) == 0 do return 0
	smin := center - [3]f32{radius, radius, radius}
	smax := center + [3]f32{radius, radius, radius}
	count := 0
	for &b in w.bodies {
		if !b.active || b.id == ignore_body do continue
		if b.is_trigger && !include_triggers do continue

		eff_blk := b.blocks_channels
		if b.is_trigger && eff_blk == 0 do eff_blk = CHANNEL_TRIGGER_SENSOR
		if mask != 0 && (u32(mask) & u32(eff_blk)) == 0 {
			ch_bit := u32(1) << u32(b.channel)
			if (u32(mask) & ch_bit) == 0 do continue
		}
		if b.shape.kind != .Plane {
			if b.world_aabb_max.x < smin.x || b.world_aabb_min.x > smax.x ||
			   b.world_aabb_max.y < smin.y || b.world_aabb_min.y > smax.y ||
			   b.world_aabb_max.z < smin.z || b.world_aabb_min.z > smax.z {
				continue
			}
		}
		if filter != nil && !filter(&b, filter_user) do continue

		p_loc := sdf_quat_inv_rotate(b.rot, center - b.pos)
		d, _ := sdf_eval_local(&b.shape, p_loc, include_triggers || b.is_trigger)
		if d <= radius {
			out_bodies[count] = b.id
			count += 1
			if count >= len(out_bodies) do break
		}
	}
	return count
}

// =============================================================================
// TRUE SWEPT TOI CONTINUOUS COLLISION DETECTION (`sdf_sweep_resolve_fast_ccd_bodies`)
// =============================================================================
// Prevents high-speed `continuous_cd` projectiles (> 0.45 * inner_radius per substep,
// e.g. 50..400 m/s bullets against thin walls) from tunneling in BOTH SI and XPBD,
// with ZERO cost on slow bodies.

@(private = "file")
_ccd_body_inner_radius :: #force_inline proc(b: ^SDF_Body) -> f32 {
	#partial switch b.shape.kind {
	case .Sphere:
		return max(b.shape.radius, f32(0.02))
	case .Capsule, .Cylinder:
		return max(b.shape.radius, f32(0.02))
	case .Box:
		he := b.shape.half_extents
		return max(min(he.x, min(he.y, he.z)), f32(0.02))
	}
	ext := (b.shape.local_aabb_max - b.shape.local_aabb_min) * 0.5
	return max(min(ext.x, min(ext.y, ext.z)), f32(0.02))
}

@(private = "file")
_ccd_solid_filter :: proc(cand: ^SDF_Body, user: rawptr) -> bool {
	mover := cast(^SDF_Body)user
	if cand == nil || mover == nil || !cand.active || cand.is_trigger do return false
	if cand.id == mover.id do return false
	return _layers_compatible(mover, cand)
}

@(private = "package")
sdf_sweep_resolve_fast_ccd_bodies :: proc(w: ^SDF_World, h: f32) {
	if w == nil || len(w._active_dyn_ids) == 0 || h <= 1e-6 do return

	initial_n := len(w._active_dyn_ids)
	for i in 0 ..< initial_n {
		bid := w._active_dyn_ids[i]
		if int(bid) >= len(w.bodies) do continue
		b := &w.bodies[bid]
		if !b.active || !b.continuous_cd || b.is_trigger || b.body_type != .Dynamic || b.inv_mass <= 0.0 do continue

		disp := b.pos - b.prev_pos
		dist2 := linalg.length2(disp)
		r_in := _ccd_body_inner_radius(b)
		thresh := r_in * 0.45
		if dist2 <= thresh * thresh do continue

		dist := math.sqrt(dist2)
		dir := disp / dist
		sweep_r := max(r_in * 0.92, f32(0.015))
		eff_mask := b.collision_mask if b.collision_mask != 0 else MASK_ALL

		hit, ok := sdf_sphere_cast(
			w,
			b.prev_pos,
			dir,
			sweep_r,
			dist,
			eff_mask,
			b.id,
			_ccd_solid_filter,
			rawptr(b),
		)
		if !ok || int(hit.body_id) >= len(w.bodies) do continue
		other := &w.bodies[hit.body_id]
		if !other.active do continue

		// Ignore grazing/receding contacts when already overlapping at t=0 and moving away
		rel_v_pre := b.vel - other.vel
		vn := linalg.dot(rel_v_pre, hit.normal)
		if hit.distance <= 1e-4 && vn >= 0.0 do continue

		// Clamp mover cleanly to TOI impact surface (never tunneling through thin walls!)
		skin := min(sweep_r * 0.05, f32(0.002))
		safe_t := max(hit.distance - skin, f32(0.0))
		b.pos = b.prev_pos + dir * safe_t
		sdf_update_body_world_aabb(b)

		// Apply TOI normal restitution & Coulomb friction impulse
		j_mag := f32(0.0)
		if vn < 0.0 {
			w_sum := b.inv_mass + (other.inv_mass if other.body_type == .Dynamic else f32(0.0))
			if w_sum > 1e-9 {
				e := max(b.restitution, other.restitution)
				if abs(vn) < 1.0 do e = 0.0
				j_n := -(1.0 + e) * vn / w_sum
				j_mag = abs(j_n)
				imp_n := hit.normal * j_n
				b.vel = _apply_dof_locks_vec(b.vel + imp_n * b.inv_mass, b.dof_lock_pos)
				if other.body_type == .Dynamic && other.inv_mass > 0.0 {
					if other.sleeping do sdf_wake_body_active(w, other)
					other.vel = _apply_dof_locks_vec(other.vel - imp_n * other.inv_mass, other.dof_lock_pos)
				}

				// Tangential sliding friction at TOI impact
				vt := (b.vel - other.vel) - hit.normal * linalg.dot(b.vel - other.vel, hit.normal)
				vt_len := linalg.length(vt)
				if vt_len > 1e-5 {
					mu := math.sqrt(max(b.dynamic_friction, 0.0) * max(other.dynamic_friction, 0.0))
					j_t := min(vt_len / w_sum, mu * j_mag)
					imp_t := -(vt / vt_len) * j_t
					b.vel = _apply_dof_locks_vec(b.vel + imp_t * b.inv_mass, b.dof_lock_pos)
					if other.body_type == .Dynamic && other.inv_mass > 0.0 {
						other.vel = _apply_dof_locks_vec(other.vel - imp_t * other.inv_mass, other.dof_lock_pos)
					}
				}
			}
		}
		// Keep `prev_pos` consistent with the post-impulse TOI velocity so XPBD's `_derive_vel_worker`
		// (`(pos - prev_pos) / h`) preserves CCD restitution, Coulomb friction, and momentum transfer!
		b.prev_pos = b.pos - b.vel * h
		if other.body_type == .Dynamic && other.inv_mass > 0.0 && !other.sleeping {
			other.prev_pos = other.pos - other.vel * h
		}

		// Record immediate contact event so `phys.bind_on_hit` / `physics_hit_events()` fires on the exact impact frame
		if w.config.track_contact_events {
			lo := min(b.id, other.id)
			hi := max(b.id, other.id)
			key := (u64(lo + 1) << 32) | u64(hi + 1)
			ev := SDF_Contact_Event{
				body_a       = b.id,
				body_b       = other.id,
				owner_a      = b.owner,
				owner_b      = other.owner,
				point        = hit.position,
				normal       = hit.normal,
				rel_velocity = rel_v_pre,
				impulse      = j_mag,
				penetration  = max(dist - safe_t, f32(0.001)),
				channel_a    = u8(b.channel),
				channel_b    = u8(other.channel),
			}
			if prev, exists := w._curr_contact_pairs[key]; exists {
				ev.impulse = max(ev.impulse, prev.impulse)
			}
			w._curr_contact_pairs[key] = ev
		}
	}
}
