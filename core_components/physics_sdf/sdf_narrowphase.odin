package physics_sdf

// Narrow-phase collision detection & contact manifold reduction:
// - Fast exact analytic pairs (Sphere-Sphere, Sphere-Plane, Sphere-Box, Box-Plane, Capsule-Plane)
// - Macklin et al. (2020) local optimization:
//     * Frank-Wolfe (conditional gradient, projection-free) on triangle simplices vs SDF
//     * Golden-Section Search (1D) on edges / capsule segments vs SDF
// - Normal-bucketed + area-maximizing contact manifold reduction (4 pts/bucket, 8..16/pair)

import "base:intrinsics"
import "core:math"
import "core:math/linalg"
import "core:simd"
import core "haati:engine/core"

@(private = "file")
_GOLDEN_INV_PHI :: f32(0.61803398875) // (sqrt(5) - 1) / 2

// 1D Golden-Section Search along segment `[p0, p1]` in `target`'s local space.
sdf_optimize_edge_gss_local :: proc(
	target: ^SDF_Shape,
	p0, p1: [3]f32,
	iters:  int = 7,
) -> (best_p: [3]f32, best_d: f32, best_g: [3]f32) {
	a := f32(0.0)
	b := f32(1.0)
	c := b - _GOLDEN_INV_PHI * (b - a)
	d := a + _GOLDEN_INV_PHI * (b - a)

	fc, gc := sdf_eval_local(target, linalg.lerp(p0, p1, c))
	fd, gd := sdf_eval_local(target, linalg.lerp(p0, p1, d))

	best_d = fc
	best_p = linalg.lerp(p0, p1, c)
	best_g = gc
	if fd < best_d {
		best_d = fd
		best_p = linalg.lerp(p0, p1, d)
		best_g = gd
	}

	for _ in 0 ..< iters {
		if fc < fd {
			b = d
			d = c
			fd = fc
			gd = gc
			c = b - _GOLDEN_INV_PHI * (b - a)
			fc, gc = sdf_eval_local(target, linalg.lerp(p0, p1, c))
			if fc < best_d {
				best_d = fc
				best_p = linalg.lerp(p0, p1, c)
				best_g = gc
			}
		} else {
			a = c
			c = d
			fc = fd
			gc = gd
			d = a + _GOLDEN_INV_PHI * (b - a)
			fd, gd = sdf_eval_local(target, linalg.lerp(p0, p1, d))
			if fd < best_d {
				best_d = fd
				best_p = linalg.lerp(p0, p1, d)
				best_g = gd
			}
		}
	}

	f0, g0 := sdf_eval_local(target, p0)
	if f0 < best_d { best_d = f0; best_p = p0; best_g = g0 }
	f1, g1 := sdf_eval_local(target, p1)
	if f1 < best_d { best_d = f1; best_p = p1; best_g = g1 }
	return
}

// Macklin et al. (2020) Frank-Wolfe conditional gradient optimization on triangle `(v0, v1, v2)`
// in `target`'s local space (projection-free on the barycentric simplex).
sdf_optimize_triangle_frank_wolfe_local :: proc(
	target:     ^SDF_Shape,
	v0, v1, v2: [3]f32,
	iters:      int = 6,
) -> (best_p: [3]f32, best_d: f32, best_g: [3]f32) {
	// Seed from deepest among centroid and vertices
	x := (v0 + v1 + v2) * (1.0 / 3.0)
	best_p = x
	best_d, best_g = sdf_eval_local(target, x)

	verts := [3][3]f32{v0, v1, v2}
	for v in verts {
		dv, gv := sdf_eval_local(target, v)
		if dv < best_d {
			best_d = dv
			best_p = v
			best_g = gv
			x = v
		}
	}

	cur_g := best_g
	for k in 0 ..< iters {
		// Linear Minimization Oracle over triangle simplex: argmin_v dot(v, grad)
		s := v0
		best_dot := linalg.dot(v0, cur_g)
		d1 := linalg.dot(v1, cur_g)
		if d1 < best_dot { best_dot = d1; s = v1 }
		d2 := linalg.dot(v2, cur_g)
		if d2 < best_dot { s = v2 }

		alpha := 2.0 / f32(k + 2)
		x = x + (s - x) * alpha
		dx, gx := sdf_eval_local(target, x)
		cur_g = gx
		if dx < best_d {
			best_d = dx
			best_p = x
			best_g = gx
		}
	}
	return
}

@(private = "file")
_emit_contact :: #force_inline proc(
	out:         ^[dynamic]SDF_Contact,
	a, b:        ^SDF_Body,
	pt_world:    [3]f32,
	normal:      [3]f32, // B -> A
	pen:         f32,
	spec_margin: f32 = 0.0,
) {
	if pen <= -spec_margin do return
	n := normal
	n2 := linalg.length2(n)
	if n2 < 1e-8 do return
	n /= math.sqrt(n2)

	append(out, SDF_Contact{
		body_a      = a.id,
		body_b      = b.id,
		point_world = pt_world,
		local_a     = sdf_quat_inv_rotate(a.rot, pt_world - a.pos),
		local_b     = sdf_quat_inv_rotate(b.rot, pt_world - b.pos),
		normal      = n,
		penetration = pen,
	})
}

@(private = "file")
_BOX_CORNERS :: [8][3]f32{
	{-1, -1, -1}, {1, -1, -1}, {1, 1, -1}, {-1, 1, -1},
	{-1, -1,  1}, {1, -1,  1}, {1, 1,  1}, {-1, 1,  1},
}

@(private = "file")
_BOX_TRIS :: [12][3]u8{
	{0, 2, 1}, {0, 3, 2},
	{4, 5, 6}, {4, 6, 7},
	{0, 1, 5}, {0, 5, 4},
	{3, 6, 2}, {3, 7, 6},
	{0, 4, 7}, {0, 7, 3},
	{1, 2, 6}, {1, 6, 5},
}

@(private = "file")
_BOX_EDGES :: [12][2]u8{
	{0, 1}, {1, 2}, {2, 3}, {3, 0},
	{4, 5}, {5, 6}, {6, 7}, {7, 4},
	{0, 4}, {1, 5}, {2, 6}, {3, 7},
}

@(private = "file")
_BOX_EDGES_U32 := [12][2]u32{
	{0, 1}, {1, 2}, {2, 3}, {3, 0},
	{4, 5}, {5, 6}, {6, 7}, {7, 4},
	{0, 4}, {1, 5}, {2, 6}, {3, 7},
}

@(private = "file")
_BOX_EDGE_DIRS := [3][3]f32{
	{1, 0, 0}, {0, 1, 0}, {0, 0, 1},
}

@(private = "file")
_eval_fm_cut :: #force_inline proc(fm: ^SDF_Faker_Mesh_Data, p: [3]f32) -> (d_cut: f32, g_cut: [3]f32, has_cut: bool) {
	return sdf_eval_faker_mesh_cut_only(fm, p)
}

@(private = "file")
_collide_sphere_vs_faker_mesh :: proc(
	c_dst:       [3]f32,
	r:           f32,
	fm:          ^SDF_Faker_Mesh_Data,
	dst, a, b:   ^SDF_Body,
	flip_normal: bool,
	raw_out:     ^[dynamic]SDF_Contact,
) {
	if fm == nil || fm.mesh_sdf == nil do return
	pm := sdf_quat_inv_rotate(fm.mesh_rot, c_dst - fm.mesh_offset) * fm.mesh_inv_scale
	d_mesh, g_mesh_local := sdf_eval_brickmap(fm.mesh_sdf, pm)
	min_s := _fm_min_abs_scale(fm)
	d_mesh *= min_s
	g_mesh := linalg.normalize0(sdf_quat_rotate(fm.mesh_rot, g_mesh_local * fm.mesh_inv_scale))
	if linalg.length2(g_mesh) < 1e-6 do g_mesh = {0, 1, 0}
	if d_mesh >= r do return

	d_cut, g_cut, has_cut := _eval_fm_cut(fm, c_dst)
	if has_cut && d_cut >= r do return

	emit_fm_pt :: #force_inline proc(
		raw_out:     ^[dynamic]SDF_Contact,
		dst, a, b:   ^SDF_Body,
		flip_normal: bool,
		p_dst, g_d:  [3]f32,
		pen:         f32,
	) {
		if pen <= 0.0 do return
		g_w := sdf_quat_rotate(dst.rot, g_d)
		p_w := dst.pos + sdf_quat_rotate(dst.rot, p_dst)
		n_w := -g_w if flip_normal else g_w
		_emit_contact(raw_out, a, b, p_w, n_w, pen)
	}

	p_m := c_dst - g_mesh * d_mesh
	cut_at_pm, _, pm_has_cut := _eval_fm_cut(fm, p_m)
	emitted := false
	if !pm_has_cut || cut_at_pm <= 0.002 {
		emit_fm_pt(raw_out, dst, a, b, flip_normal, (p_m + (c_dst - g_mesh * r)) * 0.5, g_mesh, r - d_mesh)
		emitted = true
	}

	if has_cut && d_cut < r {
		p_c := c_dst - g_cut * d_cut
		pm_c := sdf_quat_inv_rotate(fm.mesh_rot, p_c - fm.mesh_offset) * fm.mesh_inv_scale
		dm_c, _ := sdf_eval_brickmap(fm.mesh_sdf, pm_c)
		if dm_c * min_s <= 0.002 {
			emit_fm_pt(raw_out, dst, a, b, flip_normal, (p_c + (c_dst - g_cut * r)) * 0.5, g_cut, r - d_cut)
			emitted = true
		}
	}

	if !emitted && pm_has_cut && has_cut && cut_at_pm > 0.002 {
		t := linalg.normalize0(g_cut - linalg.dot(g_cut, g_mesh) * g_mesh)
		if linalg.length2(t) > 1e-4 {
			denom := max(linalg.dot(g_cut, t), f32(0.25))
			p_rim := p_m - t * (cut_at_pm / denom)
			diff := c_dst - p_rim
			d2 := linalg.length2(diff)
			if d2 < r * r && d2 > 1e-8 {
				dist := math.sqrt(d2)
				g_rim := diff / dist
				emit_fm_pt(raw_out, dst, a, b, flip_normal, (p_rim + (c_dst - g_rim * r)) * 0.5, g_rim, r - dist)
			}
		}
	}
}

@(private = "file")
_clip_edge_against_convex :: #force_inline proc(cp: ^SDF_Convex_Proxy, p0, p1: [3]f32, spec_margin: f32 = 0.0) -> (t_mid: f32, hit: bool) {
	t0 := f32(0.0)
	t1 := f32(1.0)
	if len(cp.plane_nx) > 0 {
		vp0x, vp0y, vp0z := simd.f32x8(p0.x), simd.f32x8(p0.y), simd.f32x8(p0.z)
		vp1x, vp1y, vp1z := simd.f32x8(p1.x), simd.f32x8(p1.y), simd.f32x8(p1.z)
		vspec := simd.f32x8(spec_margin)
		vzero := simd.f32x8(0.0)
		for ci in 0 ..< len(cp.plane_nx) {
			nx := cp.plane_nx[ci]
			ny := cp.plane_ny[ci]
			nz := cp.plane_nz[ci]
			weff := cp.plane_w[ci] + vspec
			d0 := nx * vp0x + ny * vp0y + nz * vp0z - weff
			d1 := nx * vp1x + ny * vp1y + nz * vp1z - weff
			out0 := simd.lanes_ge(d0, vzero)
			out1 := simd.lanes_ge(d1, vzero)
			if simd.reduce_any(simd.bit_and(out0, out1)) do return 0, false
			cmask := transmute(u8)simd.extract_msbs(simd.bit_xor(out0, out1))
			if cmask == 0 do continue
			d0_arr := transmute([8]f32)d0
			d1_arr := transmute([8]f32)d1
			for cmask != 0 {
				lane := int(intrinsics.count_trailing_zeros(cmask))
				cmask &= cmask - 1
				da := d0_arr[lane]
				db := d1_arr[lane]
				denom := da - db
				if abs(denom) < 1e-8 do continue
				t := da / denom
				if da > 0.0 {
					if t > t0 do t0 = t
				} else {
					if t < t1 do t1 = t
				}
				if t0 >= t1 do return 0, false
			}
		}
		return (t0 + t1) * 0.5, true
	}
	for pl in cp.planes {
		d0 := pl.x * p0.x + pl.y * p0.y + pl.z * p0.z - pl.w - spec_margin
		d1 := pl.x * p1.x + pl.y * p1.y + pl.z * p1.z - pl.w - spec_margin
		if d0 >= 0.0 && d1 >= 0.0 do return 0, false
		if d0 <= 0.0 && d1 <= 0.0 do continue
		denom := d0 - d1
		if abs(denom) < 1e-8 do continue
		t := d0 / denom
		if d0 > 0.0 {
			if t > t0 do t0 = t
		} else {
			if t < t1 do t1 = t
		}
		if t0 >= t1 do return 0, false
	}
	return (t0 + t1) * 0.5, true
}

@(private = "file")
_clip_edge_against_box :: #force_inline proc(he: [3]f32, p0, p1: [3]f32, spec_margin: f32 = 0.0) -> (t_mid: f32, hit: bool) {
	t0 := f32(0.0)
	t1 := f32(1.0)
	d := p1 - p0
	for axis in 0 ..< 3 {
		inv := d[axis]
		lo := -he[axis] - spec_margin
		hi :=  he[axis] + spec_margin
		if abs(inv) < 1e-8 {
			if p0[axis] <= lo || p0[axis] >= hi do return 0, false
			continue
		}
		ta := (lo - p0[axis]) / inv
		tb := (hi - p0[axis]) / inv
		if ta > tb do ta, tb = tb, ta
		if ta > t0 do t0 = ta
		if tb < t1 do t1 = tb
		if t0 >= t1 do return 0, false
	}
	return (t0 + t1) * 0.5, true
}

// Samples deformed stamp patches (13-point tangent-disk projected onto base rest surface)
// and subdivided bend edges on `src` against `dst` so concave dents, bulges, and bends collide accurately.
@(private = "file")
_sample_src_warp_features :: proc(
	src, dst:    ^SDF_Body,
	a, b:        ^SDF_Body,
	flip_normal: bool,
	margin:      f32,
	eff_spec:    f32,
	raw_out:     ^[dynamic]SDF_Contact,
) {
	if !sdf_shape_has_warps(&src.shape) do return
	dst_inv_rot := conj(dst.rot)
	is_plane := dst.shape.kind == .Plane

	test_warped_local_pt :: #force_inline proc(
		p_src_warped: [3]f32,
		src, dst, a, b: ^SDF_Body,
		dst_inv_rot: quaternion128,
		flip_normal: bool,
		is_plane:    bool,
		margin:      f32,
		eff_spec:    f32,
		raw_out:     ^[dynamic]SDF_Contact,
	) {
		pw := src.pos + sdf_quat_rotate(src.rot, p_src_warped)
		if !is_plane {
			if pw.x < dst.world_aabb_min.x - margin || pw.x > dst.world_aabb_max.x + margin ||
			   pw.y < dst.world_aabb_min.y - margin || pw.y > dst.world_aabb_max.y + margin ||
			   pw.z < dst.world_aabb_min.z - margin || pw.z > dst.world_aabb_max.z + margin {
				return
			}
		}
		p_dst := sdf_quat_rotate(dst_inv_rot, pw - dst.pos)
		d, g := sdf_eval_local(&dst.shape, p_dst)
		if d < eff_spec {
			g_w := sdf_quat_rotate(dst.rot, g)
			c_w := dst.pos + sdf_quat_rotate(dst.rot, p_dst - g * (d * 0.5))
			n_w := -g_w if flip_normal else g_w
			_emit_contact(raw_out, a, b, c_w, n_w, -d, eff_spec)
		}
	}

	if src.shape.deform_stamps != nil && src.shape.deform_stamps.count > 0 {
		COS6 := [6]f32{1.0, 0.5, -0.5, -1.0, -0.5, 0.5}
		SIN6 := [6]f32{0.0, 0.8660254, 0.8660254, 0.0, -0.8660254, -0.8660254}
		COS6_OFF := [6]f32{0.8660254, 0.0, -0.8660254, -0.8660254, 0.0, 0.8660254}
		SIN6_OFF := [6]f32{0.5, 1.0, 0.5, -0.5, -1.0, -0.5}

		cnt := min(int(src.shape.deform_stamps.count), SDF_MAX_DEFORM_STAMPS)
		for si in 0 ..< cnt {
			st := src.shape.deform_stamps.stamps[si]
			R := max(st.radius, f32(0.15))
			sc_w := src.pos + sdf_quat_rotate(src.rot, st.center)
			r_bound := R + abs(st.depth) * 1.45 + margin
			if !is_plane {
				if sc_w.x + r_bound < dst.world_aabb_min.x || sc_w.x - r_bound > dst.world_aabb_max.x ||
				   sc_w.y + r_bound < dst.world_aabb_min.y || sc_w.y - r_bound > dst.world_aabb_max.y ||
				   sc_w.z + r_bound < dst.world_aabb_min.z || sc_w.z - r_bound > dst.world_aabb_max.z {
					continue
				}
			}

			n := linalg.normalize0(st.normal)
			if linalg.length2(n) < 0.25 do n = {0, 1, 0}
			up_ref := [3]f32{0, 1, 0} if abs(n.y) < 0.9 else [3]f32{1, 0, 0}
			t1 := linalg.normalize0(linalg.cross(up_ref, n))
			t2 := linalg.normalize0(linalg.cross(n, t1))

			sample_disk_pt :: #force_inline proc(
				q_tan: [3]f32, R: f32, src, dst, a, b: ^SDF_Body,
				dst_inv_rot: quaternion128, flip_normal, is_plane: bool,
				margin, eff_spec: f32, raw_out: ^[dynamic]SDF_Contact,
			) {
				d0, g0 := sdf_eval_base_local(&src.shape, q_tan)
				if abs(d0) >= R * 0.85 do return
				q_rest := q_tan - g0 * d0
				q_warped := sdf_warp_point_forward(&src.shape, q_rest)
				test_warped_local_pt(q_warped, src, dst, a, b, dst_inv_rot, flip_normal, is_plane, margin, eff_spec, raw_out)
			}

			sample_disk_pt(st.center, R, src, dst, a, b, dst_inv_rot, flip_normal, is_plane, margin, eff_spec, raw_out)
			r1 := 0.35 * R
			r2 := 0.70 * R
			for k in 0 ..< 6 {
				q1 := st.center + t1 * (COS6[k] * r1) + t2 * (SIN6[k] * r1)
				sample_disk_pt(q1, R, src, dst, a, b, dst_inv_rot, flip_normal, is_plane, margin, eff_spec, raw_out)
				q2 := st.center + t1 * (COS6_OFF[k] * r2) + t2 * (SIN6_OFF[k] * r2)
				sample_disk_pt(q2, R, src, dst, a, b, dst_inv_rot, flip_normal, is_plane, margin, eff_spec, raw_out)
			}
		}
	}

	if src.shape.bend_warps != nil && src.shape.bend_warps.count > 0 {
		if src.shape.kind == .Box {
			he := src.shape.half_extents
			corners := _BOX_CORNERS
			for e in _BOX_EDGES {
				p0 := corners[e[0]] * he
				p1 := corners[e[1]] * he
				for k in 1 ..= 3 {
					q_w := sdf_warp_point_forward(&src.shape, linalg.lerp(p0, p1, f32(k) * 0.25))
					test_warped_local_pt(q_w, src, dst, a, b, dst_inv_rot, flip_normal, is_plane, margin, eff_spec, raw_out)
				}
			}
		} else if src.shape.kind == .CSG_Convex && src.shape.convex != nil {
			cp := src.shape.convex
			for e in cp.edges {
				p0 := cp.verts[e[0]]
				p1 := cp.verts[e[1]]
				for k in 1 ..= 3 {
					q_w := sdf_warp_point_forward(&src.shape, linalg.lerp(p0, p1, f32(k) * 0.25))
					test_warped_local_pt(q_w, src, dst, a, b, dst_inv_rot, flip_normal, is_plane, margin, eff_spec, raw_out)
				}
			}
		}
	}
}

// Tests vertices/edges/triangles of `src` (given as world-to-target-local helpers) against `dst`.
// When `flip_normal == false`, `src == a`, `dst == b`. When `flip_normal == true`, `src == b`, `dst == a`.
@(private = "file")
_sample_shape_against_sdf :: proc(
	src, dst:       ^SDF_Body,
	a, b:           ^SDF_Body,
	flip_normal:    bool,
	margin:         f32,
	raw_out:        ^[dynamic]SDF_Contact,
	spec_margin:    f32 = 0.0,
	allow_inner_mt: bool = false,
) {
	dst_kind := dst.shape.kind
	src_warped := sdf_shape_has_warps(&src.shape)
	dst_warped := sdf_shape_has_warps(&dst.shape)
	eff_spec := f32(0.0) if _is_concave_sdf_kind(dst_kind) else spec_margin
	eff_box_m := max(margin, eff_spec)

	// Transform from src local -> dst local
	dst_inv_rot := conj(dst.rot)
	to_dst_local :: #force_inline proc(src, dst: ^SDF_Body, dst_inv_rot: quaternion128, p_src: [3]f32) -> [3]f32 {
		pw := src.pos + sdf_quat_rotate(src.rot, p_src)
		return sdf_quat_rotate(dst_inv_rot, pw - dst.pos)
	}
	emit_dst_local :: #force_inline proc(
		raw_out: ^[dynamic]SDF_Contact,
		dst, a, b: ^SDF_Body,
		flip: bool,
		p_dst, g_dst: [3]f32,
		d: f32,
		spec_m: f32,
	) {
		if d >= spec_m do return
		pen := -d
		g_w := sdf_quat_rotate(dst.rot, g_dst)
		p_w := dst.pos + sdf_quat_rotate(dst.rot, p_dst - g_dst * (d * 0.5))
		n_w := -g_w if flip else g_w
		_emit_contact(raw_out, a, b, p_w, n_w, pen, spec_m)
	}

	dst_min := dst.shape.local_aabb_min - [3]f32{eff_box_m, eff_box_m, eff_box_m}
	dst_max := dst.shape.local_aabb_max + [3]f32{eff_box_m, eff_box_m, eff_box_m}
	is_plane := dst_kind == .Plane

	switch src.shape.kind {
	case .Sphere:
		c_dst := to_dst_local(src, dst, dst_inv_rot, {0, 0, 0})
		if dst_kind == .Faker_Mesh && dst.shape.faker_mesh != nil && !dst_warped {
			_collide_sphere_vs_faker_mesh(c_dst, src.shape.radius, dst.shape.faker_mesh, dst, a, b, flip_normal, raw_out)
		} else {
			d: f32
			g_dst: [3]f32
			if dst_kind == .CSG_Convex && dst.shape.convex != nil && !dst_warped {
				d_in, g_in, ins := sdf_eval_convex_planes_inside(dst.shape.convex, c_dst, src.shape.radius + 0.0005 + eff_spec)
				if !ins do return
				if d_in <= 0.0 {
					d, g_dst = d_in, g_in
				} else {
					d, g_dst = sdf_eval_convex(dst.shape.convex, c_dst)
				}
			} else {
				d, g_dst = sdf_eval_local(&dst.shape, c_dst)
			}
			eff_d := d - src.shape.radius
			if eff_d < 0.0005 + eff_spec {
				g_w := sdf_quat_rotate(dst.rot, g_dst)
				p_w := src.pos - g_w * ((src.shape.radius + d) * 0.5)
				n_w := -g_w if flip_normal else g_w
				_emit_contact(raw_out, a, b, p_w, n_w, -eff_d + 0.0005, eff_spec)
			}
		}

	case .Capsule:
		p0 := to_dst_local(src, dst, dst_inv_rot, {0, -src.shape.half_height, 0})
		p1 := to_dst_local(src, dst, dst_inv_rot, {0,  src.shape.half_height, 0})
		r := src.shape.radius
		if dst_kind == .Faker_Mesh && dst.shape.faker_mesh != nil && !dst_warped {
			bp, _, _ := sdf_optimize_edge_gss_local(&dst.shape, p0, p1, 7)
			_collide_sphere_vs_faker_mesh(bp, r, dst.shape.faker_mesh, dst, a, b, flip_normal, raw_out)
			_collide_sphere_vs_faker_mesh(p0, r, dst.shape.faker_mesh, dst, a, b, flip_normal, raw_out)
			_collide_sphere_vs_faker_mesh(p1, r, dst.shape.faker_mesh, dst, a, b, flip_normal, raw_out)
		} else {
			bp, bd, bg := sdf_optimize_edge_gss_local(&dst.shape, p0, p1, 7)
			if bd - r < 0.0005 + eff_spec {
				g_w := sdf_quat_rotate(dst.rot, bg)
				p_w := dst.pos + sdf_quat_rotate(dst.rot, bp - bg * ((r + bd) * 0.5))
				n_w := -g_w if flip_normal else g_w
				_emit_contact(raw_out, a, b, p_w, n_w, -(bd - r) + 0.0005, eff_spec)
			}
			eps := [2][3]f32{p0, p1}
			for ep in eps {
				ed, eg := sdf_eval_local(&dst.shape, ep)
				if ed - r < 0.0005 + eff_spec {
					g_w := sdf_quat_rotate(dst.rot, eg)
					p_w := dst.pos + sdf_quat_rotate(dst.rot, ep - eg * ((r + ed) * 0.5))
					n_w := -g_w if flip_normal else g_w
					_emit_contact(raw_out, a, b, p_w, n_w, -(ed - r) + 0.0005, eff_spec)
				}
			}
		}

	case .Cylinder:
		r := src.shape.radius
		hh := src.shape.half_height
		// Sample top & bottom cap centers and 12-point circular rims
		cap_c0 := to_dst_local(src, dst, dst_inv_rot, {0, -hh, 0})
		cap_c1 := to_dst_local(src, dst, dst_inv_rot, {0,  hh, 0})
		test_cyl_pt :: #force_inline proc(
			p_loc: [3]f32, src, dst, a, b: ^SDF_Body,
			dst_inv_rot: quaternion128, flip_normal: bool, eff_spec: f32, raw_out: ^[dynamic]SDF_Contact,
		) {
			pw := src.pos + sdf_quat_rotate(src.rot, p_loc)
			pd := sdf_quat_rotate(dst_inv_rot, pw - dst.pos)
			ed, eg := sdf_eval_local(&dst.shape, pd)
			if ed < 0.0005 + eff_spec {
				g_w := sdf_quat_rotate(dst.rot, eg)
				c_w := dst.pos + sdf_quat_rotate(dst.rot, pd - eg * (ed * 0.5))
				n_w := -g_w if flip_normal else g_w
				_emit_contact(raw_out, a, b, c_w, n_w, -ed + 0.0005, eff_spec)
			}
		}
		test_cyl_pt({0, -hh, 0}, src, dst, a, b, dst_inv_rot, flip_normal, eff_spec, raw_out)
		test_cyl_pt({0,  hh, 0}, src, dst, a, b, dst_inv_rot, flip_normal, eff_spec, raw_out)
		CYL_COS12 := [12]f32{1.0, 0.8660254, 0.5, 0.0, -0.5, -0.8660254, -1.0, -0.8660254, -0.5, 0.0, 0.5, 0.8660254}
		CYL_SIN12 := [12]f32{0.0, 0.5, 0.8660254, 1.0, 0.8660254, 0.5, 0.0, -0.5, -0.8660254, -1.0, -0.8660254, -0.5}
		for ri in 0 ..< 12 {
			rx := CYL_COS12[ri] * r
			rz := CYL_SIN12[ri] * r
			test_cyl_pt({rx, -hh, rz}, src, dst, a, b, dst_inv_rot, flip_normal, eff_spec, raw_out)
			test_cyl_pt({rx,  hh, rz}, src, dst, a, b, dst_inv_rot, flip_normal, eff_spec, raw_out)
		}
		// Analytical closest radial barrel generator toward `dst` for smooth circular rolling
		d_world_n: [3]f32
		if is_plane && !dst_warped {
			d_world_n = sdf_quat_rotate(dst.rot, -dst.shape.plane_normal)
		} else {
			_, _, bg := sdf_optimize_edge_gss_local(&dst.shape, cap_c0, cap_c1, 5)
			d_world_n = sdf_quat_rotate(dst.rot, -bg)
		}
		d_loc := sdf_quat_inv_rotate(src.rot, d_world_n)
		xz2 := d_loc.x * d_loc.x + d_loc.z * d_loc.z
		ux, uz := f32(1.0), f32(0.0)
		if xz2 > 1e-6 {
			inv_xz := 1.0 / math.sqrt(xz2)
			ux = d_loc.x * inv_xz
			uz = d_loc.z * inv_xz
		}
		gl_lo := [3]f32{ux * r, -hh, uz * r}
		gl_md := [3]f32{ux * r,  0,  uz * r}
		gl_hi := [3]f32{ux * r,  hh, uz * r}
		test_cyl_pt(gl_lo, src, dst, a, b, dst_inv_rot, flip_normal, eff_spec, raw_out)
		test_cyl_pt(gl_md, src, dst, a, b, dst_inv_rot, flip_normal, eff_spec, raw_out)
		test_cyl_pt(gl_hi, src, dst, a, b, dst_inv_rot, flip_normal, eff_spec, raw_out)
		if !is_plane {
			e0 := to_dst_local(src, dst, dst_inv_rot, gl_lo)
			e1 := to_dst_local(src, dst, dst_inv_rot, gl_hi)
			bp, bd, bg := sdf_optimize_edge_gss_local(&dst.shape, e0, e1, 6)
			if bd < 0.0005 + eff_spec {
				g_w := sdf_quat_rotate(dst.rot, bg)
				c_w := dst.pos + sdf_quat_rotate(dst.rot, bp - bg * (bd * 0.5))
				n_w := -g_w if flip_normal else g_w
				_emit_contact(raw_out, a, b, c_w, n_w, -bd + 0.0005, eff_spec)
			}
		}

	case .Box:
		he := src.shape.half_extents
		corners := _BOX_CORNERS
		rel_rot := dst_inv_rot * src.rot
		rel_pos := sdf_quat_rotate(dst_inv_rot, src.pos - dst.pos)
		if src.shape.radius > 1e-4 && !src_warped {
			// "Lazy Sphere-Box": 8 rounded corner mini-spheres (`core + r == he`) + 6 face centers.
			// Encloses 100% of `[-he, +he]` so corners never clip into floors, lands flat on 4 corners
			// so small pieces never roll like capsules, and skips all 12 edge GSS searches!
			min_he := min(he.x, min(he.y, he.z))
			r_bev := min(src.shape.radius, min_he * 0.90)
			core := he - [3]f32{r_bev, r_bev, r_bev}
			cx_v := sdf_quat_rotate(rel_rot, {core.x, 0, 0})
			cy_v := sdf_quat_rotate(rel_rot, {0, core.y, 0})
			cz_v := sdf_quat_rotate(rel_rot, {0, 0, core.z})
			for c in corners {
				p := rel_pos + cx_v * c.x + cy_v * c.y + cz_v * c.z
				d, g := sdf_eval_local(&dst.shape, p)
				eff_d := d - r_bev
				if eff_d < 0.0005 + eff_spec {
					g_w := sdf_quat_rotate(dst.rot, g)
					p_w := dst.pos + sdf_quat_rotate(dst.rot, p - g * ((r_bev + d) * 0.5))
					n_w := -g_w if flip_normal else g_w
					_emit_contact(raw_out, a, b, p_w, n_w, -eff_d + 0.0005, eff_spec)
				}
			}
			if !is_plane {
				faces := [6][3]f32{{he.x, 0, 0}, {-he.x, 0, 0}, {0, he.y, 0}, {0, -he.y, 0}, {0, 0, he.z}, {0, 0, -he.z}}
				for fc in faces {
					p := rel_pos + sdf_quat_rotate(rel_rot, fc)
					d, g := sdf_eval_local(&dst.shape, p)
					if d < 0.0005 + eff_spec {
						emit_dst_local(raw_out, dst, a, b, flip_normal, p, g, d, eff_spec)
					}
				}
			}
			return
		}
		rx := sdf_quat_rotate(rel_rot, {he.x, 0, 0})
		ry := sdf_quat_rotate(rel_rot, {0, he.y, 0})
		rz := sdf_quat_rotate(rel_rot, {0, 0, he.z})
		pts_dst: [8][3]f32
		v_dists: [8]f32
		for c, i in corners {
			p := to_dst_local(src, dst, dst_inv_rot, sdf_warp_point_forward(&src.shape, c * he)) if src_warped else (rel_pos + rx * c.x + ry * c.y + rz * c.z)
			pts_dst[i] = p
			if dst_warped {
				d, g := sdf_eval_local(&dst.shape, p)
				v_dists[i] = d
				emit_dst_local(raw_out, dst, a, b, flip_normal, p, g, d, eff_spec)
			} else {
				#partial switch dst_kind {
				case .Plane:
					d := linalg.dot(dst.shape.plane_normal, p) - dst.shape.plane_dist
					v_dists[i] = d
					emit_dst_local(raw_out, dst, a, b, flip_normal, p, dst.shape.plane_normal, d, eff_spec)
				case .Box:
					he_b := dst.shape.half_extents
					if abs(p.x) < he_b.x + eff_spec && abs(p.y) < he_b.y + eff_spec && abs(p.z) < he_b.z + eff_spec {
						d, g := sdf_eval_box(p, he_b)
						v_dists[i] = d
						emit_dst_local(raw_out, dst, a, b, flip_normal, p, g, d, eff_spec)
					} else {
						v_dists[i] = 1e6
					}
				case .CSG_Convex:
					cont_m := max(eff_spec, f32(1e-4))
					d, g, inside := sdf_eval_convex_planes_inside(dst.shape.convex, p, cont_m)
					if inside {
						v_dists[i] = d
						emit_dst_local(raw_out, dst, a, b, flip_normal, p, g, d, eff_spec)
					} else {
						v_dists[i] = 1e6
					}
				case .Sphere, .Capsule, .Cylinder, .Voxel_Grid, .Mesh_SDF, .Faker_Mesh, .Compound:
					d, g := sdf_eval_local(&dst.shape, p)
					v_dists[i] = d
					emit_dst_local(raw_out, dst, a, b, flip_normal, p, g, d, eff_spec)
				}
			}
		}
		if !is_plane {
			edges := _BOX_EDGES
			if dst_kind == .CSG_Convex && dst.shape.convex != nil && !dst_warped {
				for e in edges {
					p0, p1 := pts_dst[e[0]], pts_dst[e[1]]
					emin := linalg.min(p0, p1)
					emax := linalg.max(p0, p1)
					if emax.x < dst_min.x || emin.x > dst_max.x ||
					   emax.y < dst_min.y || emin.y > dst_max.y ||
					   emax.z < dst_min.z || emin.z > dst_max.z {
						continue
					}
					if t_mid, hit := _clip_edge_against_convex(dst.shape.convex, p0, p1, eff_spec); hit {
						bp := linalg.lerp(p0, p1, t_mid)
						bd, bg, ins := sdf_eval_convex_planes_inside(dst.shape.convex, bp, eff_spec)
						if ins do emit_dst_local(raw_out, dst, a, b, flip_normal, bp, bg, bd, eff_spec)
					}
				}
			} else if dst_kind == .Box && !dst_warped {
				he_b := dst.shape.half_extents
				for e in edges {
					p0, p1 := pts_dst[e[0]], pts_dst[e[1]]
					emin := linalg.min(p0, p1)
					emax := linalg.max(p0, p1)
					if emax.x < dst_min.x || emin.x > dst_max.x ||
					   emax.y < dst_min.y || emin.y > dst_max.y ||
					   emax.z < dst_min.z || emin.z > dst_max.z {
						continue
					}
					if t_mid, hit := _clip_edge_against_box(he_b, p0, p1, eff_spec); hit {
						bp := linalg.lerp(p0, p1, t_mid)
						bd, bg := sdf_eval_box(bp, he_b)
						emit_dst_local(raw_out, dst, a, b, flip_normal, bp, bg, bd, eff_spec)
					}
				}
			} else {
				for e in edges {
					p0, p1 := pts_dst[e[0]], pts_dst[e[1]]
					emin := linalg.min(p0, p1)
					emax := linalg.max(p0, p1)
					if emax.x < dst_min.x || emin.x > dst_max.x ||
					   emax.y < dst_min.y || emin.y > dst_max.y ||
					   emax.z < dst_min.z || emin.z > dst_max.z {
						continue
					}
					half_elen := 0.5 * linalg.length(p1 - p0)
					if v_dists[e[0]] > half_elen && v_dists[e[1]] > half_elen do continue
					bp, bd, bg := sdf_optimize_edge_gss_local(&dst.shape, p0, p1, 6)
					emit_dst_local(raw_out, dst, a, b, flip_normal, bp, bg, bd, eff_spec)
				}
				tris := _BOX_TRIS
				fw_iters := 4 if dst_warped else 2
				for t in tris {
					v0, v1, v2 := pts_dst[t[0]], pts_dst[t[1]], pts_dst[t[2]]
					tmin := linalg.min(v0, linalg.min(v1, v2))
					tmax := linalg.max(v0, linalg.max(v1, v2))
					if tmax.x < dst_min.x || tmin.x > dst_max.x ||
					   tmax.y < dst_min.y || tmin.y > dst_max.y ||
					   tmax.z < dst_min.z || tmin.z > dst_max.z {
						continue
					}
					max_e := max(linalg.length(v1 - v0), max(linalg.length(v2 - v1), linalg.length(v0 - v2)))
					if min(v_dists[t[0]], min(v_dists[t[1]], v_dists[t[2]])) > max_e do continue
					bp, bd, bg := sdf_optimize_triangle_frank_wolfe_local(&dst.shape, v0, v1, v2, fw_iters)
					emit_dst_local(raw_out, dst, a, b, flip_normal, bp, bg, bd, eff_spec)
				}
			}
		}
		if src_warped {
			_sample_src_warp_features(src, dst, a, b, flip_normal, margin, eff_spec, raw_out)
		}

	case .CSG_Convex:
		cp := src.shape.convex
		if cp == nil || len(cp.verts) == 0 do return
		rel_rot := dst_inv_rot * src.rot
		rel_pos := sdf_quat_rotate(dst_inv_rot, src.pos - dst.pos)
		rx := sdf_quat_rotate(rel_rot, {1, 0, 0})
		ry := sdf_quat_rotate(rel_rot, {0, 1, 0})
		rz := sdf_quat_rotate(rel_rot, {0, 0, 1})

		pts_stack: [64][3]f32
		dists_stack: [64]f32
		vn := len(cp.verts)
		pts_dst := pts_stack[:vn] if vn <= 64 else make([][3]f32, vn, context.temp_allocator)
		v_dists := dists_stack[:vn] if vn <= 64 else make([]f32, vn, context.temp_allocator)

		if len(cp.vert_x) > 0 && !is_plane && !src_warped && !dst_warped {
			vrpx, vrpy, vrpz := simd.f32x8(rel_pos.x), simd.f32x8(rel_pos.y), simd.f32x8(rel_pos.z)
			vrxx, vrxy, vrxz := simd.f32x8(rx.x), simd.f32x8(rx.y), simd.f32x8(rx.z)
			vryx, vryy, vryz := simd.f32x8(ry.x), simd.f32x8(ry.y), simd.f32x8(ry.z)
			vrzx, vrzy, vrzz := simd.f32x8(rz.x), simd.f32x8(rz.y), simd.f32x8(rz.z)
			vdminx, vdminy, vdminz := simd.f32x8(dst_min.x), simd.f32x8(dst_min.y), simd.f32x8(dst_min.z)
			vdmaxx, vdmaxy, vdmaxz := simd.f32x8(dst_max.x), simd.f32x8(dst_max.y), simd.f32x8(dst_max.z)
			has_eh := len(cp.edge_half_lens) == len(cp.edges)
			_ = has_eh

			for ci in 0 ..< len(cp.vert_x) {
				vx := cp.vert_x[ci]
				vy := cp.vert_y[ci]
				vz := cp.vert_z[ci]
				pxv := vrpx + vrxx * vx + vryx * vy + vrzx * vz
				pyv := vrpy + vrxy * vx + vryy * vy + vrzy * vz
				pzv := vrpz + vrxz * vx + vryz * vy + vrzz * vz
				pxa := transmute([8]f32)pxv
				pya := transmute([8]f32)pyv
				pza := transmute([8]f32)pzv

				in_box := simd.bit_and(
					simd.bit_and(simd.lanes_ge(pxv, vdminx), simd.lanes_le(pxv, vdmaxx)),
					simd.bit_and(
						simd.bit_and(simd.lanes_ge(pyv, vdminy), simd.lanes_le(pyv, vdmaxy)),
						simd.bit_and(simd.lanes_ge(pzv, vdminz), simd.lanes_le(pzv, vdmaxz)),
					),
				)
				in_mask := transmute(u8)simd.extract_msbs(in_box)
				base := ci * 8
				limit := min(8, vn - base)
				for lane in 0 ..< limit {
					idx := base + lane
					p := [3]f32{pxa[lane], pya[lane], pza[lane]}
					pts_dst[idx] = p
					if (in_mask & (u8(1) << u8(lane))) == 0 {
						v_dists[idx] = 1e6
						continue
					}
					#partial switch dst_kind {
					case .Box:
						he_b := dst.shape.half_extents
						cont_m := max(eff_spec, f32(1e-4))
						if abs(p.x) < he_b.x + cont_m && abs(p.y) < he_b.y + cont_m && abs(p.z) < he_b.z + cont_m {
							d, g := sdf_eval_box(p, he_b)
							v_dists[idx] = d
							emit_dst_local(raw_out, dst, a, b, flip_normal, p, g, d, eff_spec)
						} else {
							v_dists[idx] = 1e6
						}
					case .CSG_Convex:
						cont_m := max(eff_spec, f32(1e-4))
						d, g, inside := sdf_eval_convex_planes_inside(dst.shape.convex, p, cont_m)
						if inside {
							v_dists[idx] = d
							emit_dst_local(raw_out, dst, a, b, flip_normal, p, g, d, eff_spec)
						} else {
							v_dists[idx] = 1e6
						}
					case .Sphere, .Capsule, .Cylinder, .Voxel_Grid, .Mesh_SDF, .Faker_Mesh, .Plane, .Compound:
						d, g := sdf_eval_local(&dst.shape, p)
						v_dists[idx] = d
						emit_dst_local(raw_out, dst, a, b, flip_normal, p, g, d, eff_spec)
					}
				}
			}
		} else {
			for v, i in cp.verts {
				p := to_dst_local(src, dst, dst_inv_rot, sdf_warp_point_forward(&src.shape, v)) if src_warped else (rel_pos + rx * v.x + ry * v.y + rz * v.z)
				pts_dst[i] = p
				if dst_warped {
					d, g := sdf_eval_local(&dst.shape, p)
					v_dists[i] = d
					emit_dst_local(raw_out, dst, a, b, flip_normal, p, g, d, eff_spec)
				} else {
					#partial switch dst_kind {
					case .Plane:
						d := linalg.dot(dst.shape.plane_normal, p) - dst.shape.plane_dist
						v_dists[i] = d
						emit_dst_local(raw_out, dst, a, b, flip_normal, p, dst.shape.plane_normal, d, eff_spec)
					case .Box:
						he_b := dst.shape.half_extents
						cont_m := max(eff_spec, f32(1e-4))
						if abs(p.x) < he_b.x + cont_m && abs(p.y) < he_b.y + cont_m && abs(p.z) < he_b.z + cont_m {
							d, g := sdf_eval_box(p, he_b)
							v_dists[i] = d
							emit_dst_local(raw_out, dst, a, b, flip_normal, p, g, d, eff_spec)
						} else {
							v_dists[i] = 1e6
						}
					case .CSG_Convex:
						cont_m := max(eff_spec, f32(1e-4))
						d, g, inside := sdf_eval_convex_planes_inside(dst.shape.convex, p, cont_m)
						if inside {
							v_dists[i] = d
							emit_dst_local(raw_out, dst, a, b, flip_normal, p, g, d, eff_spec)
						} else {
							v_dists[i] = 1e6
						}
					case .Sphere, .Capsule, .Cylinder, .Voxel_Grid, .Mesh_SDF, .Faker_Mesh, .Compound:
						d, g := sdf_eval_local(&dst.shape, p)
						v_dists[i] = d
						emit_dst_local(raw_out, dst, a, b, flip_normal, p, g, d, eff_spec)
					}
				}
			}
		}
		if !is_plane {
			if dst_kind == .CSG_Convex && dst.shape.convex != nil && !dst_warped {
				dst_br := dst.shape.convex.bound_radius
				has_br := dst_br > 0.0
				has_eh := len(cp.edge_half_lens) == len(cp.edges)
				for e, ei in cp.edges {
					if v_dists[e[0]] < eff_spec && v_dists[e[1]] < eff_spec do continue
					p0, p1 := pts_dst[e[0]], pts_dst[e[1]]
					if has_br {
						mid := (p0 + p1) * 0.5
						half_el := cp.edge_half_lens[ei] if has_eh else (0.5 * linalg.length(p1 - p0))
						lim := dst_br + half_el + eff_spec
						if linalg.length2(mid) > lim * lim do continue
					}
					emin := linalg.min(p0, p1)
					emax := linalg.max(p0, p1)
					if emax.x < dst_min.x || emin.x > dst_max.x ||
					   emax.y < dst_min.y || emin.y > dst_max.y ||
					   emax.z < dst_min.z || emin.z > dst_max.z {
						continue
					}
					if t_mid, hit := _clip_edge_against_convex(dst.shape.convex, p0, p1, eff_spec); hit {
						bp := linalg.lerp(p0, p1, t_mid)
						bd, bg, ins := sdf_eval_convex_planes_inside(dst.shape.convex, bp, eff_spec)
						if ins do emit_dst_local(raw_out, dst, a, b, flip_normal, bp, bg, bd, eff_spec)
					}
				}
			} else if dst_kind == .Box && !dst_warped {
				he_b := dst.shape.half_extents
				for e in cp.edges {
					p0, p1 := pts_dst[e[0]], pts_dst[e[1]]
					emin := linalg.min(p0, p1)
					emax := linalg.max(p0, p1)
					if emax.x < dst_min.x || emin.x > dst_max.x ||
					   emax.y < dst_min.y || emin.y > dst_max.y ||
					   emax.z < dst_min.z || emin.z > dst_max.z {
						continue
					}
					if t_mid, hit := _clip_edge_against_box(he_b, p0, p1, eff_spec); hit {
						bp := linalg.lerp(p0, p1, t_mid)
						bd, bg := sdf_eval_box(bp, he_b)
						emit_dst_local(raw_out, dst, a, b, flip_normal, bp, bg, bd, eff_spec)
					}
				}
			} else {
				for e in cp.edges {
					p0, p1 := pts_dst[e[0]], pts_dst[e[1]]
					emin := linalg.min(p0, p1)
					emax := linalg.max(p0, p1)
					if emax.x < dst_min.x || emin.x > dst_max.x ||
					   emax.y < dst_min.y || emin.y > dst_max.y ||
					   emax.z < dst_min.z || emin.z > dst_max.z {
						continue
					}
					half_elen := 0.5 * linalg.length(p1 - p0)
					if v_dists[e[0]] > half_elen && v_dists[e[1]] > half_elen do continue
					bp, bd, bg := sdf_optimize_edge_gss_local(&dst.shape, p0, p1, 6 if dst_warped else 5)
					emit_dst_local(raw_out, dst, a, b, flip_normal, bp, bg, bd, eff_spec)
				}
				fw_iters := 4 if dst_warped else 2
				for t in cp.tris {
					v0, v1, v2 := pts_dst[t[0]], pts_dst[t[1]], pts_dst[t[2]]
					tmin := linalg.min(v0, linalg.min(v1, v2))
					tmax := linalg.max(v0, linalg.max(v1, v2))
					if tmax.x < dst_min.x || tmin.x > dst_max.x ||
					   tmax.y < dst_min.y || tmin.y > dst_max.y ||
					   tmax.z < dst_min.z || tmin.z > dst_max.z {
						continue
					}
					max_e := max(linalg.length(v1 - v0), max(linalg.length(v2 - v1), linalg.length(v0 - v2)))
					if min(v_dists[t[0]], min(v_dists[t[1]], v_dists[t[2]])) > max_e do continue
					bp, bd, bg := sdf_optimize_triangle_frank_wolfe_local(&dst.shape, v0, v1, v2, fw_iters)
					emit_dst_local(raw_out, dst, a, b, flip_normal, bp, bg, bd, eff_spec)
				}
			}
		}
		if src_warped {
			_sample_src_warp_features(src, dst, a, b, flip_normal, margin, eff_spec, raw_out)
		}

	case .Mesh_SDF:
		bm := src.shape.brickmap
		if bm == nil do return
		_sample_brickmap_features(bm, src, dst, a, b, flip_normal, margin, raw_out, nil, allow_inner_mt)
		if src_warped {
			_sample_src_warp_features(src, dst, a, b, flip_normal, margin, eff_spec, raw_out)
		}

	case .Faker_Mesh:
		fm := src.shape.faker_mesh
		if fm == nil || fm.mesh_sdf == nil do return
		_sample_brickmap_features(fm.mesh_sdf, src, dst, a, b, flip_normal, margin, raw_out, fm, allow_inner_mt)
		if len(fm.cut_planes) > 0 {
			_sample_faker_cut_plane_caps(fm, src, dst, a, b, flip_normal, margin, raw_out)
		}
		if fm.cut_grid64.has_cuts != nil && fm.cut_grid64.has_cuts^ {
			_sample_voxel_grid64_surface(fm.cut_grid64, src, dst, a, b, flip_normal, margin, raw_out, fm)
		}
		if src_warped {
			_sample_src_warp_features(src, dst, a, b, flip_normal, margin, eff_spec, raw_out)
		}

	case .Voxel_Grid:
		if sdf_voxel64_solid_view_valid(src.shape.voxel_grid64) {
			_sample_voxel_grid64_solid_surface(src.shape.voxel_grid64, src, dst, a, b, flip_normal, margin, raw_out)
		}
		if src_warped {
			_sample_src_warp_features(src, dst, a, b, flip_normal, margin, eff_spec, raw_out)
		}

	case .Compound:
		// Handled at the top of `sdf_collide_pair`.

	case .Plane:
		// Static plane is never sampled as source against another static/dynamic body; the other body samples against the plane.
	}
}

@(private = "file")
_BM_Tri_Ctx :: struct {
	bm:          ^SDF_Brickmap,
	fm:          ^SDF_Faker_Mesh_Data,
	src, dst:    ^SDF_Body,
	dst_inv_rot: quaternion128,
	dst_min:     [3]f32,
	dst_max:     [3]f32,
	cand_tris:   []u32,
	tri_step:    int,
	margin:      f32,
	flip_normal: bool,
	a_id:        u32,
	b_id:        u32,
	chunk_tris:  int,
	out:         [8][256]SDF_Contact,
	cnts:        [8]int,
}

@(private = "file")
_bm_tri_worker :: proc(s, e: int, raw: rawptr) {
	ctx := cast(^_BM_Tri_Ctx)raw
	bm := ctx.bm
	fm := ctx.fm
	src := ctx.src
	dst := ctx.dst
	dst_inv_rot := ctx.dst_inv_rot
	dst_min := ctx.dst_min
	dst_max := ctx.dst_max
	cand_tris := ctx.cand_tris
	tri_step := ctx.tri_step
	margin := ctx.margin
	flip_normal := ctx.flip_normal

	get_p_w :: #force_inline proc(
		vi: u32, bm: ^SDF_Brickmap, fm: ^SDF_Faker_Mesh_Data,
		src, dst: ^SDF_Body, dst_inv_rot: quaternion128, src_warped: bool,
	) -> [3]f32 {
		p_src := bm.surface_verts[vi]
		if fm != nil {
			p_src = fm.mesh_offset + sdf_quat_rotate(fm.mesh_rot, p_src * fm.mesh_scale)
		}
		if src_warped {
			p_src = sdf_warp_point_forward(&src.shape, p_src)
		}
		pw := src.pos + sdf_quat_rotate(src.rot, p_src)
		return sdf_quat_rotate(dst_inv_rot, pw - dst.pos)
	}

	src_warped := sdf_shape_has_warps(&src.shape)
	dst_warped := sdf_shape_has_warps(&dst.shape)
	n_cands := len(cand_tris)
	for tid in s ..< e {
		lo := tid * ctx.chunk_tris
		hi := min(lo + ctx.chunk_tris, n_cands)
		rem := lo % tri_step
		if rem != 0 do lo += (tri_step - rem)
		out_cnt := 0
		for ci := lo; ci < hi; ci += tri_step {
			t := bm.surface_tris[cand_tris[ci]]
			v0 := get_p_w(t[0], bm, fm, src, dst, dst_inv_rot, src_warped)
			v1 := get_p_w(t[1], bm, fm, src, dst, dst_inv_rot, src_warped)
			v2 := get_p_w(t[2], bm, fm, src, dst, dst_inv_rot, src_warped)

			tmin := linalg.min(v0, linalg.min(v1, v2))
			tmax := linalg.max(v0, linalg.max(v1, v2))
			if tmax.x < dst_min.x || tmin.x > dst_max.x ||
			   tmax.y < dst_min.y || tmin.y > dst_max.y ||
			   tmax.z < dst_min.z || tmin.z > dst_max.z {
				continue
			}

			cent := (v0 + v1 + v2) * (1.0 / 3.0)
			tri_r := max(linalg.length(v0 - cent), max(linalg.length(v1 - cent), linalg.length(v2 - cent)))
			if dst.shape.kind == .CSG_Convex && dst.shape.convex != nil && !dst_warped {
				if _, _, ins := sdf_eval_convex_planes_inside(dst.shape.convex, cent, tri_r + margin); !ins do continue
			} else {
				dc, _ := sdf_eval_local(&dst.shape, cent)
				if dc > tri_r + margin do continue
			}

			bp, bd, bg := sdf_optimize_triangle_frank_wolfe_local(&dst.shape, v0, v1, v2, 2)
			if bd < 0.0005 {
				if fm != nil {
					pw_bp := dst.pos + sdf_quat_rotate(dst.rot, bp)
					p_src_bp := sdf_quat_inv_rotate(src.rot, pw_bp - src.pos)
					if d_c, _, has_c := sdf_eval_faker_mesh_cut_only(fm, p_src_bp); has_c && d_c > 0.002 {
						continue
					}
				}
				g_w := sdf_quat_rotate(dst.rot, bg)
				n_w := -g_w if flip_normal else g_w
				n2 := linalg.length2(n_w)
				if n2 < 1e-8 do continue
				n_w /= math.sqrt(n2)
				c_w := dst.pos + sdf_quat_rotate(dst.rot, bp - bg * (bd * 0.5))
				if out_cnt < 256 {
					ctx.out[tid][out_cnt] = SDF_Contact{
						body_a      = ctx.a_id,
						body_b      = ctx.b_id,
						point_world = c_w,
						local_a     = sdf_quat_inv_rotate(ctx.src.rot if !flip_normal else ctx.dst.rot, c_w - (ctx.src.pos if !flip_normal else ctx.dst.pos)),
						local_b     = sdf_quat_inv_rotate(ctx.dst.rot if !flip_normal else ctx.src.rot, c_w - (ctx.dst.pos if !flip_normal else ctx.src.pos)),
						normal      = n_w,
						penetration = max(-bd, f32(0.0)) + 0.0005,
					}
					out_cnt += 1
				}
			}
		}
		ctx.cnts[tid] = out_cnt
	}
}

@(private = "file")
_sample_brickmap_features :: proc(
	bm:             ^SDF_Brickmap,
	src, dst:       ^SDF_Body,
	a, b:           ^SDF_Body,
	flip_normal:    bool,
	margin:         f32,
	raw_out:        ^[dynamic]SDF_Contact,
	fm:             ^SDF_Faker_Mesh_Data,
	allow_inner_mt: bool = false,
) {
	if bm == nil || len(bm.surface_verts) == 0 do return
	dst_inv_rot := conj(dst.rot)
	is_plane := dst.shape.kind == .Plane
	src_warped := sdf_shape_has_warps(&src.shape)
	dst_warped := sdf_shape_has_warps(&dst.shape)
	dst_min := dst.shape.local_aabb_min - [3]f32{margin, margin, margin}
	dst_max := dst.shape.local_aabb_max + [3]f32{margin, margin, margin}

	emit_bm_vert_direct :: #force_inline proc(
		mv:          [3]f32,
		src, dst:    ^SDF_Body,
		a, b:        ^SDF_Body,
		dst_inv_rot: quaternion128,
		flip_normal: bool,
		is_plane:    bool,
		margin:      f32,
		fm:          ^SDF_Faker_Mesh_Data,
		raw_out:     ^[dynamic]SDF_Contact,
		src_warped:  bool,
		dst_warped:  bool,
	) {
		p_src := mv
		if fm != nil {
			p_src = fm.mesh_offset + sdf_quat_rotate(fm.mesh_rot, mv * fm.mesh_scale)
			if cd, _, ok := sdf_eval_faker_mesh_cut_only(fm, p_src); ok && cd > 0.002 {
				return
			}
		}
		if src_warped {
			p_src = sdf_warp_point_forward(&src.shape, p_src)
		}
		pw := src.pos + sdf_quat_rotate(src.rot, p_src)
		if !is_plane {
			if pw.x < dst.world_aabb_min.x - margin || pw.x > dst.world_aabb_max.x + margin ||
			   pw.y < dst.world_aabb_min.y - margin || pw.y > dst.world_aabb_max.y + margin ||
			   pw.z < dst.world_aabb_min.z - margin || pw.z > dst.world_aabb_max.z + margin {
				return
			}
		}
		p_dst := sdf_quat_rotate(dst_inv_rot, pw - dst.pos)
		d: f32
		g: [3]f32
		if dst.shape.kind == .CSG_Convex && dst.shape.convex != nil && !dst_warped {
			d_in, g_in, ins := sdf_eval_convex_planes_inside(dst.shape.convex, p_dst, 0.0005)
			if !ins do return
			if d_in <= 0.0 {
				d, g = d_in, g_in
			} else {
				d, g = sdf_eval_convex(dst.shape.convex, p_dst)
			}
		} else if dst.shape.kind == .Box && !dst_warped {
			he := dst.shape.half_extents
			if abs(p_dst.x) >= he.x + 0.0005 || abs(p_dst.y) >= he.y + 0.0005 || abs(p_dst.z) >= he.z + 0.0005 {
				return
			}
			d, g = sdf_eval_box(p_dst, he)
		} else {
			d, g = sdf_eval_local(&dst.shape, p_dst)
		}
		if d < 0.0005 {
			g_w := sdf_quat_rotate(dst.rot, g)
			c_w := dst.pos + sdf_quat_rotate(dst.rot, p_dst - g * (d * 0.5))
			n_w := -g_w if flip_normal else g_w
			_emit_contact(raw_out, a, b, c_w, n_w, max(-d, f32(0.0)) + 0.0005)
		}
	}

	to_dst_pt :: #force_inline proc(
		vi: u32, bm: ^SDF_Brickmap, fm: ^SDF_Faker_Mesh_Data,
		src, dst: ^SDF_Body, dst_inv_rot: quaternion128, src_warped: bool,
	) -> [3]f32 {
		p_src := bm.surface_verts[vi]
		if fm != nil {
			p_src = fm.mesh_offset + sdf_quat_rotate(fm.mesh_rot, p_src * fm.mesh_scale)
		}
		if src_warped {
			p_src = sdf_warp_point_forward(&src.shape, p_src)
		}
		pw := src.pos + sdf_quat_rotate(src.rot, p_src)
		return sdf_quat_rotate(dst_inv_rot, pw - dst.pos)
	}

	total_bricks := int(bm.grid_bricks.x * bm.grid_bricks.y * bm.grid_bricks.z)
	use_brick_tri_cull := len(bm.brick_tri_off) == total_bricks && len(bm.brick_tri_ids) > 0 && total_bricks > 0 && !src_warped

	if use_brick_tri_cull {
		brick_span := bm.voxel_size * f32(SDF_BRICK_DIM)
		inv_b := 1.0 / brick_span
		bx_n := int(bm.grid_bricks.x)
		by_n := int(bm.grid_bricks.y)
		bz_n := int(bm.grid_bricks.z)

		bx0, by0, bz0 := 0, 0, 0
		bx1, by1, bz1 := bx_n - 1, by_n - 1, bz_n - 1
		if !is_plane {
			// Compute tight brick range in `bm` local space overlapping `dst.world_aabb`
			cw := (dst.world_aabb_min + dst.world_aabb_max) * 0.5
			ew := (dst.world_aabb_max - dst.world_aabb_min) * 0.5 + [3]f32{margin + bm.voxel_size, margin + bm.voxel_size, margin + bm.voxel_size}
			src_inv := conj(src.rot)
			c_src := sdf_quat_rotate(src_inv, cw - src.pos)
			ax := sdf_quat_rotate(src_inv, {1, 0, 0})
			ay := sdf_quat_rotate(src_inv, {0, 1, 0})
			az := sdf_quat_rotate(src_inv, {0, 0, 1})
			e_src := [3]f32{
				abs(ax.x) * ew.x + abs(ay.x) * ew.y + abs(az.x) * ew.z,
				abs(ax.y) * ew.x + abs(ay.y) * ew.y + abs(az.y) * ew.z,
				abs(ax.z) * ew.x + abs(ay.z) * ew.y + abs(az.z) * ew.z,
			}
			if fm != nil {
				c_src = sdf_quat_rotate(fm.mesh_inv_rot, c_src - fm.mesh_offset) * fm.mesh_inv_scale
				fax := sdf_quat_rotate(fm.mesh_inv_rot, {1, 0, 0}) * fm.mesh_inv_scale
				fay := sdf_quat_rotate(fm.mesh_inv_rot, {0, 1, 0}) * fm.mesh_inv_scale
				faz := sdf_quat_rotate(fm.mesh_inv_rot, {0, 0, 1}) * fm.mesh_inv_scale
				es_in := e_src
				e_src = {
					abs(fax.x) * es_in.x + abs(fay.x) * es_in.y + abs(faz.x) * es_in.z,
					abs(fax.y) * es_in.x + abs(fay.y) * es_in.y + abs(faz.y) * es_in.z,
					abs(fax.z) * es_in.x + abs(fay.z) * es_in.y + abs(faz.z) * es_in.z,
				}
			}
			bx0 = clamp(int(math.floor((c_src.x - e_src.x - bm.origin.x) * inv_b)), 0, bx_n - 1)
			by0 = clamp(int(math.floor((c_src.y - e_src.y - bm.origin.y) * inv_b)), 0, by_n - 1)
			bz0 = clamp(int(math.floor((c_src.z - e_src.z - bm.origin.z) * inv_b)), 0, bz_n - 1)
			bx1 = clamp(int(math.floor((c_src.x + e_src.x - bm.origin.x) * inv_b)), 0, bx_n - 1)
			by1 = clamp(int(math.floor((c_src.y + e_src.y - bm.origin.y) * inv_b)), 0, by_n - 1)
			bz1 = clamp(int(math.floor((c_src.z + e_src.z - bm.origin.z) * inv_b)), 0, bz_n - 1)
		}

		fm_max_s := _fm_max_abs_scale(fm)
		brick_half_diag := (brick_span * 0.8660254 + bm.voxel_size) * fm_max_s + margin
		has_bits := len(bm.brick_active_bits) > 0

		surviving_bricks := make([dynamic]int, 0, 64, context.temp_allocator)
		total_surv_tris := 0
		for bz in bz0 ..= bz1 {
			for by in by0 ..= by1 {
				for bx in bx0 ..= bx1 {
					bi := (bz * by_n + by) * bx_n + bx
					if has_bits && (bm.brick_active_bits[bi >> 6] & (u64(1) << uint(bi & 63))) == 0 do continue
					cnt := int(bm.brick_tri_cnt[bi])
					if cnt <= 0 do continue

					bc_bm := bm.origin + [3]f32{f32(bx) + 0.5, f32(by) + 0.5, f32(bz) + 0.5} * brick_span
					bc_src := (fm.mesh_offset + sdf_quat_rotate(fm.mesh_rot, bc_bm * fm.mesh_scale)) if fm != nil else bc_bm
					if fm != nil && len(fm.cut_planes) > 0 {
						clipped_out := false
						for pl in fm.cut_planes {
							if pl.x * bc_src.x + pl.y * bc_src.y + pl.z * bc_src.z - pl.w > brick_half_diag {
								clipped_out = true
								break
							}
						}
						if clipped_out do continue
					}
					if src_warped {
						bc_src = sdf_warp_point_forward(&src.shape, bc_src)
					}
					bc_w := src.pos + sdf_quat_rotate(src.rot, bc_src)
					bc_dst := sdf_quat_rotate(dst_inv_rot, bc_w - dst.pos)

					if is_plane && !dst_warped {
						if linalg.dot(dst.shape.plane_normal, bc_dst) - dst.shape.plane_dist > brick_half_diag do continue
					} else if dst.shape.kind == .CSG_Convex && dst.shape.convex != nil && !dst_warped {
						if _, _, ins := sdf_eval_convex_planes_inside(dst.shape.convex, bc_dst, brick_half_diag); !ins do continue
					} else if dst.shape.kind == .Box && !dst_warped {
						if db, _ := sdf_eval_box(bc_dst, dst.shape.half_extents); db > brick_half_diag do continue
					} else {
						if db, _ := sdf_eval_local(&dst.shape, bc_dst); db > brick_half_diag do continue
					}

					append(&surviving_bricks, bi)
					total_surv_tris += cnt
				}
			}
		}
		if len(surviving_bricks) == 0 do return

		seen_t: [1024]u32 // stores ti + 1 (0 = empty)
		cand_buf: [512]u32
		cand_cnt := 0

		ht_insert :: #force_inline proc(table: []u32, id: u32) -> (is_new: bool) {
			key := id + 1
			mask := u32(len(table) - 1)
			slot := (key * 2654435761) & mask
			for p in u32(0) ..< 8 {
				idx := (slot + p) & mask
				cur := table[idx]
				if cur == key do return false
				if cur == 0 {
					table[idx] = key
					return true
				}
			}
			return true
		}

		has_brick_pts := len(bm.brick_pt_off) == total_bricks && len(bm.brick_pts) > 0
		// Flat-faced convex targets (`.Plane`, `.Box`, `.CSG_Convex`) already test all sharp target
		// vertices/edges in the symmetric `dst -> src` pass, so pre-baked `brick_pts` need zero triangle FW!
		skip_tri_fw := !dst_warped && !src_warped && (is_plane || dst.shape.kind == .Box || dst.shape.kind == .CSG_Convex)
		if has_brick_pts {
			// Deterministic per-brick baked support points (zero frame-to-frame gather_step flicker!)
			for bi in surviving_bricks {
				p_off := int(bm.brick_pt_off[bi])
				p_cnt := int(bm.brick_pt_cnt[bi])
				for pi in 0 ..< p_cnt {
					emit_bm_vert_direct(bm.brick_pts[p_off + pi], src, dst, a, b, dst_inv_rot, flip_normal, is_plane, margin, fm, raw_out, src_warped, dst_warped)
				}
				if !skip_tri_fw {
					t_off := int(bm.brick_tri_off[bi])
					t_cnt := int(bm.brick_tri_cnt[bi])
					b_step := max(t_cnt / 4, 1)
					for k := 0; k < t_cnt; k += b_step {
						ti := bm.brick_tri_ids[t_off + k]
						if !ht_insert(seen_t[:], ti) do continue
						if cand_cnt < 48 {
							cand_buf[cand_cnt] = ti
							cand_cnt += 1
						}
					}
				}
			}
		} else {
			// Legacy strided fallback when pre-baked per-brick support points are unavailable
			MAX_SAMP_TRIS := 288 if fm != nil else 480
			gather_step := max(total_surv_tris / MAX_SAMP_TRIS, 1)
			seen_v: [1024]u32 // stores vi + 1 (0 = empty)
			for bi in surviving_bricks {
				off := int(bm.brick_tri_off[bi])
				cnt := int(bm.brick_tri_cnt[bi])
				for k := 0; k < cnt; k += gather_step {
					ti := bm.brick_tri_ids[off + k]
					if !ht_insert(seen_t[:], ti) do continue
					if !is_plane && cand_cnt < len(cand_buf) {
						cand_buf[cand_cnt] = ti
						cand_cnt += 1
					}
					t := bm.surface_tris[ti]
					if ht_insert(seen_v[:], t[0]) {
						emit_bm_vert_direct(bm.surface_verts[t[0]], src, dst, a, b, dst_inv_rot, flip_normal, is_plane, margin, fm, raw_out, src_warped, dst_warped)
					}
					if ht_insert(seen_v[:], t[1]) {
						emit_bm_vert_direct(bm.surface_verts[t[1]], src, dst, a, b, dst_inv_rot, flip_normal, is_plane, margin, fm, raw_out, src_warped, dst_warped)
					}
					if ht_insert(seen_v[:], t[2]) {
						emit_bm_vert_direct(bm.surface_verts[t[2]], src, dst, a, b, dst_inv_rot, flip_normal, is_plane, margin, fm, raw_out, src_warped, dst_warped)
					}
				}
			}
		}

		if is_plane || cand_cnt == 0 do return

		tri_budget := 160 if fm != nil else 256
		tri_step := max(cand_cnt / tri_budget, 1)
		cand_tris := cand_buf[:cand_cnt]

		if allow_inner_mt && (cand_cnt / tri_step) >= 256 {
			NUM_CHUNKS :: 8
			chunk_tris := (len(cand_tris) + NUM_CHUNKS - 1) / NUM_CHUNKS
			tri_ctx := _BM_Tri_Ctx{
				bm          = bm,
				fm          = fm,
				src         = src,
				dst         = dst,
				dst_inv_rot = dst_inv_rot,
				dst_min     = dst_min,
				dst_max     = dst_max,
				cand_tris   = cand_tris,
				tri_step    = tri_step,
				margin      = margin,
				flip_normal = flip_normal,
				a_id        = a.id,
				b_id        = b.id,
				chunk_tris  = chunk_tris,
			}
			core.job_parallel_for(NUM_CHUNKS, 1, _bm_tri_worker, &tri_ctx)
			for tid in 0 ..< NUM_CHUNKS {
				c := tri_ctx.cnts[tid]
				if c > 0 do append(raw_out, ..tri_ctx.out[tid][:c])
			}
			return
		}

		for ci := 0; ci < len(cand_tris); ci += tri_step {
			t := bm.surface_tris[cand_tris[ci]]
			v0 := to_dst_pt(t[0], bm, fm, src, dst, dst_inv_rot, src_warped)
			v1 := to_dst_pt(t[1], bm, fm, src, dst, dst_inv_rot, src_warped)
			v2 := to_dst_pt(t[2], bm, fm, src, dst, dst_inv_rot, src_warped)

			tmin := linalg.min(v0, linalg.min(v1, v2))
			tmax := linalg.max(v0, linalg.max(v1, v2))
			if tmax.x < dst_min.x || tmin.x > dst_max.x ||
			   tmax.y < dst_min.y || tmin.y > dst_max.y ||
			   tmax.z < dst_min.z || tmin.z > dst_max.z {
				continue
			}

			cent := (v0 + v1 + v2) * (1.0 / 3.0)
			tri_r := max(linalg.length(v0 - cent), max(linalg.length(v1 - cent), linalg.length(v2 - cent)))
			if dst.shape.kind == .CSG_Convex && dst.shape.convex != nil && !dst_warped {
				if _, _, ins := sdf_eval_convex_planes_inside(dst.shape.convex, cent, tri_r + margin); !ins do continue
			} else {
				dc, _ := sdf_eval_local(&dst.shape, cent)
				if dc > tri_r + margin do continue
			}

			bp, bd, bg := sdf_optimize_triangle_frank_wolfe_local(&dst.shape, v0, v1, v2, 2)
			if bd < 0.0005 {
				if fm != nil {
					pw_bp := dst.pos + sdf_quat_rotate(dst.rot, bp)
					p_src_bp := sdf_quat_inv_rotate(src.rot, pw_bp - src.pos)
					if d_c, _, has_c := sdf_eval_faker_mesh_cut_only(fm, p_src_bp); has_c && d_c > 0.002 {
						continue
					}
				}
				g_w := sdf_quat_rotate(dst.rot, bg)
				c_w := dst.pos + sdf_quat_rotate(dst.rot, bp - bg * (bd * 0.5))
				n_w := -g_w if flip_normal else g_w
				_emit_contact(raw_out, a, b, c_w, n_w, max(-bd, f32(0.0)) + 0.0005)
			}
		}
		return
	}

	// Strided fallback when brick triangle lists are unavailable
	v_step := max(len(bm.surface_verts) / 512, 1)
	for vi := 0; vi < len(bm.surface_verts); vi += v_step {
		emit_bm_vert_direct(bm.surface_verts[vi], src, dst, a, b, dst_inv_rot, flip_normal, is_plane, margin, fm, raw_out, src_warped, dst_warped)
	}

	if is_plane do return

	tri_step := max(len(bm.surface_tris) / 512, 1)
	for ti := 0; ti < len(bm.surface_tris); ti += tri_step {
		t := bm.surface_tris[ti]
		v0 := to_dst_pt(t[0], bm, fm, src, dst, dst_inv_rot, src_warped)
		v1 := to_dst_pt(t[1], bm, fm, src, dst, dst_inv_rot, src_warped)
		v2 := to_dst_pt(t[2], bm, fm, src, dst, dst_inv_rot, src_warped)

		tmin := linalg.min(v0, linalg.min(v1, v2))
		tmax := linalg.max(v0, linalg.max(v1, v2))
		if tmax.x < dst_min.x || tmin.x > dst_max.x ||
		   tmax.y < dst_min.y || tmin.y > dst_max.y ||
		   tmax.z < dst_min.z || tmin.z > dst_max.z {
			continue
		}

		cent := (v0 + v1 + v2) * (1.0 / 3.0)
		tri_r := max(linalg.length(v0 - cent), max(linalg.length(v1 - cent), linalg.length(v2 - cent)))
		if dst.shape.kind == .CSG_Convex && dst.shape.convex != nil && !dst_warped {
			if _, _, ins := sdf_eval_convex_planes_inside(dst.shape.convex, cent, tri_r + margin); !ins do continue
		} else {
			dc, _ := sdf_eval_local(&dst.shape, cent)
			if dc > tri_r + margin do continue
		}

		bp, bd, bg := sdf_optimize_triangle_frank_wolfe_local(&dst.shape, v0, v1, v2, 5)
		if bd < 0.0005 {
			if fm != nil {
				pw_bp := dst.pos + sdf_quat_rotate(dst.rot, bp)
				p_src_bp := sdf_quat_inv_rotate(src.rot, pw_bp - src.pos)
				if d_c, _, has_c := sdf_eval_faker_mesh_cut_only(fm, p_src_bp); has_c && d_c > 0.002 {
					continue
				}
			}
			g_w := sdf_quat_rotate(dst.rot, bg)
			c_w := dst.pos + sdf_quat_rotate(dst.rot, bp - bg * (bd * 0.5))
			n_w := -g_w if flip_normal else g_w
			_emit_contact(raw_out, a, b, c_w, n_w, max(-bd, f32(0.0)) + 0.0005)
		}
	}
}

@(private = "file")
_sample_faker_cut_plane_caps :: proc(
	fm:          ^SDF_Faker_Mesh_Data,
	src, dst:    ^SDF_Body,
	a, b:        ^SDF_Body,
	flip_normal: bool,
	margin:      f32,
	raw_out:     ^[dynamic]SDF_Contact,
) {
	if fm == nil || fm.mesh_sdf == nil || len(fm.cut_planes) == 0 do return
	dst_inv_rot := conj(dst.rot)
	is_plane := dst.shape.kind == .Plane
	min_s := _fm_min_abs_scale(fm)
	ivs := fm.vol_inv_scale
	if ivs == {} do ivs = {1, 1, 1}

	lmin := src.shape.local_aabb_min
	lmax := src.shape.local_aabb_max
	corners := [8][3]f32{
		{lmin.x, lmin.y, lmin.z}, {lmax.x, lmin.y, lmin.z}, {lmax.x, lmax.y, lmin.z}, {lmin.x, lmax.y, lmin.z},
		{lmin.x, lmin.y, lmax.z}, {lmax.x, lmin.y, lmax.z}, {lmax.x, lmax.y, lmax.z}, {lmin.x, lmax.y, lmax.z},
	}

	N :: 7
	for pl, pi in fm.cut_planes {
		n := [3]f32{pl.x, pl.y, pl.z}
		up := [3]f32{0, 1, 0} if abs(n.y) < 0.9 else [3]f32{1, 0, 0}
		u := linalg.normalize0(linalg.cross(up, n))
		v := linalg.cross(n, u)

		u_min, v_min := f32( 1e30), f32( 1e30)
		u_max, v_max := f32(-1e30), f32(-1e30)
		for c in corners {
			cu := linalg.dot(c, u)
			cv := linalg.dot(c, v)
			u_min = min(u_min, cu); u_max = max(u_max, cu)
			v_min = min(v_min, cv); v_max = max(v_max, cv)
		}
		if (u_max - u_min) < 1e-4 || (v_max - v_min) < 1e-4 do continue

		base_p := n * pl.w
		for si in 0 ..< N {
			fu := 0.04 + 0.92 * (f32(si) / f32(N - 1))
			pu := u * linalg.lerp(u_min, u_max, fu)
			for ti in 0 ..< N {
				fv := 0.04 + 0.92 * (f32(ti) / f32(N - 1))
				p_src := base_p + pu + v * linalg.lerp(v_min, v_max, fv)

				// Skip if carved by another cut plane
				clipped_other := false
				for pl2, pj in fm.cut_planes {
					if pj == pi do continue
					if pl2.x * p_src.x + pl2.y * p_src.y + pl2.z * p_src.z - pl2.w > 0.002 {
						clipped_other = true
						break
					}
				}
				if clipped_other do continue

				// Keep only points inside the original baked mesh
				pm := sdf_quat_inv_rotate(fm.mesh_rot, p_src - fm.mesh_offset) * fm.mesh_inv_scale
				dm, _ := sdf_eval_brickmap(fm.mesh_sdf, pm)
				if dm * min_s > 0.015 do continue

				// Skip if carved away by voxel cut grid
				p_cut := (p_src + fm.cut_offset) * ivs
				if fm.cut_grid64.has_cuts != nil && fm.cut_grid64.has_cuts^ {
					if dc, _, ok := sdf_eval_voxel64_cut(fm.cut_grid64, p_cut); ok && dc > 0.002 do continue
				}

				pw := src.pos + sdf_quat_rotate(src.rot, p_src)
				if !is_plane {
					if pw.x < dst.world_aabb_min.x - margin || pw.x > dst.world_aabb_max.x + margin ||
					   pw.y < dst.world_aabb_min.y - margin || pw.y > dst.world_aabb_max.y + margin ||
					   pw.z < dst.world_aabb_min.z - margin || pw.z > dst.world_aabb_max.z + margin {
						continue
					}
				}
				p_dst := sdf_quat_rotate(dst_inv_rot, pw - dst.pos)
				d, g := sdf_eval_local(&dst.shape, p_dst)
				if d < 0.0005 {
					g_w := sdf_quat_rotate(dst.rot, g)
					c_w := dst.pos + sdf_quat_rotate(dst.rot, p_dst - g * (d * 0.5))
					n_w := -g_w if flip_normal else g_w
					_emit_contact(raw_out, a, b, c_w, n_w, max(-d, f32(0.0)) + 0.0005)
				}
			}
		}
	}
}

@(private = "file")
_sample_voxel_grid64_surface :: proc(
	grid:        SDF_Voxel_Grid64_View,
	src, dst:    ^SDF_Body,
	a, b:        ^SDF_Body,
	flip_normal: bool,
	margin:      f32,
	raw_out:     ^[dynamic]SDF_Contact,
	fm:          ^SDF_Faker_Mesh_Data,
) {
	if !sdf_voxel64_view_valid(grid) || grid.has_cuts == nil || !grid.has_cuts^ do return
	dst_inv_rot := conj(dst.rot)
	vox_sz := grid.voxel_size^

	vs := [3]f32{1, 1, 1}
	ivs := [3]f32{1, 1, 1}
	if fm != nil {
		if fm.vol_scale != {} do vs = fm.vol_scale
		if fm.vol_inv_scale != {} do ivs = fm.vol_inv_scale
	}
	abs_ivs := [3]f32{abs(ivs.x), abs(ivs.y), abs(ivs.z)}
	bx0, by0, bz0 := 0, 0, 0
	bx1, by1, bz1 := SDF_VOXEL64_BRICK_DIM - 1, SDF_VOXEL64_BRICK_DIM - 1, SDF_VOXEL64_BRICK_DIM - 1
	if dst.shape.kind != .Plane {
		cw := (dst.world_aabb_min + dst.world_aabb_max) * 0.5
		ew := (dst.world_aabb_max - dst.world_aabb_min) * 0.5 + [3]f32{margin + vox_sz, margin + vox_sz, margin + vox_sz}
		src_inv := conj(src.rot)
		ax := sdf_quat_rotate(src_inv, {1, 0, 0})
		ay := sdf_quat_rotate(src_inv, {0, 1, 0})
		az := sdf_quat_rotate(src_inv, {0, 0, 1})
		cs := sdf_quat_rotate(src_inv, cw - src.pos)
		if fm != nil do cs = (cs + fm.cut_offset) * ivs
		es := [3]f32{
			abs(ax.x) * ew.x + abs(ay.x) * ew.y + abs(az.x) * ew.z,
			abs(ax.y) * ew.x + abs(ay.y) * ew.y + abs(az.y) * ew.z,
			abs(ax.z) * ew.x + abs(ay.z) * ew.y + abs(az.z) * ew.z,
		} * abs_ivs
		inv_b := 1.0 / (f32(SDF_VOXEL64_BRICK_CELLS) * vox_sz)
		bx0 = clamp(int(math.floor((cs.x - es.x - grid.origin^.x) * inv_b)), 0, SDF_VOXEL64_BRICK_DIM - 1)
		by0 = clamp(int(math.floor((cs.y - es.y - grid.origin^.y) * inv_b)), 0, SDF_VOXEL64_BRICK_DIM - 1)
		bz0 = clamp(int(math.floor((cs.z - es.z - grid.origin^.z) * inv_b)), 0, SDF_VOXEL64_BRICK_DIM - 1)
		bx1 = clamp(int(math.floor((cs.x + es.x - grid.origin^.x) * inv_b)), 0, SDF_VOXEL64_BRICK_DIM - 1)
		by1 = clamp(int(math.floor((cs.y + es.y - grid.origin^.y) * inv_b)), 0, SDF_VOXEL64_BRICK_DIM - 1)
		bz1 = clamp(int(math.floor((cs.z + es.z - grid.origin^.z) * inv_b)), 0, SDF_VOXEL64_BRICK_DIM - 1)
	}

	PTS :: SDF_VOXEL64_BRICK_PTS
	min_fm_s := _fm_min_abs_scale(fm)

	for bz in bz0 ..= bz1 {
		z_base := bz << 3
		for by in by0 ..= by1 {
			y_base := by << 3
			for bx in bx0 ..= bx1 {
				bi := (bz * SDF_VOXEL64_BRICK_DIM + by) * SDF_VOXEL64_BRICK_DIM + bx
				if (grid.cut_brick_mask[bi >> 6] & (u64(1) << uint(bi & 63))) == 0 do continue
				cm := grid.cut_mask_ptrs[bi]
				sdf_ptr := grid.cut_sdf_ptrs[bi]
				if cm == nil || sdf_ptr == nil do continue
				x_base := bx << 3

				for lz in 0 ..< SDF_VOXEL64_BRICK_CELLS {
					mask := cm[lz]
					if mask == 0 do continue
					cz := z_base + lz
					for mask != 0 {
						bit := int(intrinsics.count_trailing_zeros(mask))
						mask &= mask - 1
						lx := bit & 7
						ly := (bit >> 3) & 7
						cx := x_base + lx
						cy := y_base + ly

						// Require at least one solid corner on this cell (skip deep carved interior air)
						p00 := (lz * PTS + ly) * PTS + lx
						p10 := p00 + PTS
						p01 := p00 + PTS * PTS
						p11 := p01 + PTS
						has_solid := sdf_ptr[p00] <= 0 || sdf_ptr[p00 + 1] <= 0 ||
						             sdf_ptr[p10] <= 0 || sdf_ptr[p10 + 1] <= 0 ||
						             sdf_ptr[p01] <= 0 || sdf_ptr[p01 + 1] <= 0 ||
						             sdf_ptr[p11] <= 0 || sdf_ptr[p11 + 1] <= 0
						if !has_solid do continue

						p_grid := grid.origin^ + [3]f32{f32(cx) + 0.5, f32(cy) + 0.5, f32(cz) + 0.5} * vox_sz
						if dc, gc, ok := sdf_eval_voxel64_cut(grid, p_grid); ok {
							if abs(dc) > vox_sz * 0.85 do continue
							p_grid -= gc * dc
						}
						p_src := (p_grid * vs - fm.cut_offset) if fm != nil else p_grid
						if fm != nil && fm.mesh_sdf != nil {
							pm := sdf_quat_inv_rotate(fm.mesh_rot, p_src - fm.mesh_offset) * fm.mesh_inv_scale
							dm, _ := sdf_eval_brickmap(fm.mesh_sdf, pm)
							if dm * min_fm_s > vox_sz * 0.45 do continue
						}
						pw := src.pos + sdf_quat_rotate(src.rot, p_src)
						if pw.x < dst.world_aabb_min.x - margin || pw.x > dst.world_aabb_max.x + margin ||
						   pw.y < dst.world_aabb_min.y - margin || pw.y > dst.world_aabb_max.y + margin ||
						   pw.z < dst.world_aabb_min.z - margin || pw.z > dst.world_aabb_max.z + margin {
							continue
						}
						p_dst := sdf_quat_rotate(dst_inv_rot, pw - dst.pos)
						d, g := sdf_eval_local(&dst.shape, p_dst)
						if d < 0.0005 {
							g_w := sdf_quat_rotate(dst.rot, g)
							c_w := dst.pos + sdf_quat_rotate(dst.rot, p_dst - g * (d * 0.5))
							n_w := -g_w if flip_normal else g_w
							_emit_contact(raw_out, a, b, c_w, n_w, max(-d, f32(0.0)) + 0.0005)
						}
					}
				}
			}
		}
	}
}

@(private = "file")
_sample_voxel_grid64_solid_surface :: proc(
	grid:        SDF_Voxel_Grid64_View,
	src, dst:    ^SDF_Body,
	a, b:        ^SDF_Body,
	flip_normal: bool,
	margin:      f32,
	raw_out:     ^[dynamic]SDF_Contact,
) {
	if !sdf_voxel64_solid_view_valid(grid) do return
	dst_inv_rot := conj(dst.rot)
	vox_sz := grid.voxel_size^
	src_warped := sdf_shape_has_warps(&src.shape)

	bx0, by0, bz0 := 0, 0, 0
	bx1, by1, bz1 := SDF_VOXEL64_BRICK_DIM - 1, SDF_VOXEL64_BRICK_DIM - 1, SDF_VOXEL64_BRICK_DIM - 1
	if dst.shape.kind != .Plane && !src_warped {
		cw := (dst.world_aabb_min + dst.world_aabb_max) * 0.5
		ew := (dst.world_aabb_max - dst.world_aabb_min) * 0.5 + [3]f32{margin + vox_sz, margin + vox_sz, margin + vox_sz}
		src_inv := conj(src.rot)
		ax := sdf_quat_rotate(src_inv, {1, 0, 0})
		ay := sdf_quat_rotate(src_inv, {0, 1, 0})
		az := sdf_quat_rotate(src_inv, {0, 0, 1})
		cs := sdf_quat_rotate(src_inv, cw - src.pos)
		es := [3]f32{
			abs(ax.x) * ew.x + abs(ay.x) * ew.y + abs(az.x) * ew.z,
			abs(ax.y) * ew.x + abs(ay.y) * ew.y + abs(az.y) * ew.z,
			abs(ax.z) * ew.x + abs(ay.z) * ew.y + abs(az.z) * ew.z,
		}
		inv_b := 1.0 / (f32(SDF_VOXEL64_BRICK_CELLS) * vox_sz)
		bx0 = clamp(int(math.floor((cs.x - es.x - grid.origin^.x) * inv_b)), 0, SDF_VOXEL64_BRICK_DIM - 1)
		by0 = clamp(int(math.floor((cs.y - es.y - grid.origin^.y) * inv_b)), 0, SDF_VOXEL64_BRICK_DIM - 1)
		bz0 = clamp(int(math.floor((cs.z - es.z - grid.origin^.z) * inv_b)), 0, SDF_VOXEL64_BRICK_DIM - 1)
		bx1 = clamp(int(math.floor((cs.x + es.x - grid.origin^.x) * inv_b)), 0, SDF_VOXEL64_BRICK_DIM - 1)
		by1 = clamp(int(math.floor((cs.y + es.y - grid.origin^.y) * inv_b)), 0, SDF_VOXEL64_BRICK_DIM - 1)
		bz1 = clamp(int(math.floor((cs.z + es.z - grid.origin^.z) * inv_b)), 0, SDF_VOXEL64_BRICK_DIM - 1)
	}

	for bz in bz0 ..= bz1 {
		z_base := bz << 3
		for by in by0 ..= by1 {
			y_base := by << 3
			for bx in bx0 ..= bx1 {
				bi := (bz * SDF_VOXEL64_BRICK_DIM + by) * SDF_VOXEL64_BRICK_DIM + bx
				if grid.brick_map[bi] < 0 do continue
				sm := grid.surface_mask_ptrs[bi]
				if sm == nil do continue
				x_base := bx << 3
				for lz in 0 ..< SDF_VOXEL64_BRICK_CELLS {
					mask := sm[lz]
					if mask == 0 do continue
					cz := z_base + lz
					for mask != 0 {
						bit := int(intrinsics.count_trailing_zeros(mask))
						mask &= mask - 1
						lx := bit & 7
						ly := (bit >> 3) & 7
						cx := x_base + lx
						cy := y_base + ly

						p_grid := grid.origin^ + [3]f32{f32(cx) + 0.5, f32(cy) + 0.5, f32(cz) + 0.5} * vox_sz
						ds, gs := sdf_eval_voxel_grid64(grid, p_grid)
						if abs(ds) <= vox_sz * 0.90 {
							p_grid -= gs * ds
						}
						if src_warped {
							p_grid = sdf_warp_point_forward(&src.shape, p_grid)
						}
						pw := src.pos + sdf_quat_rotate(src.rot, p_grid)
						if pw.x < dst.world_aabb_min.x - margin || pw.x > dst.world_aabb_max.x + margin ||
						   pw.y < dst.world_aabb_min.y - margin || pw.y > dst.world_aabb_max.y + margin ||
						   pw.z < dst.world_aabb_min.z - margin || pw.z > dst.world_aabb_max.z + margin {
							continue
						}
						p_dst := sdf_quat_rotate(dst_inv_rot, pw - dst.pos)
						d, g := sdf_eval_local(&dst.shape, p_dst)
						if d < 0.0005 {
							g_w := sdf_quat_rotate(dst.rot, g)
							c_w := dst.pos + sdf_quat_rotate(dst.rot, p_dst - g * (d * 0.5))
							n_w := -g_w if flip_normal else g_w
							_emit_contact(raw_out, a, b, c_w, n_w, max(-d, f32(0.0)) + 0.0005)
						}
					}
				}
			}
		}
	}
}

// Fast exact analytic pair detection (returns true if handled analytically).
@(private = "file")
_try_analytic_pair :: proc(
	a, b:        ^SDF_Body,
	margin:      f32,
	raw_out:     ^[dynamic]SDF_Contact,
	spec_margin: f32 = 0.0,
) -> bool {
	if sdf_shape_has_warps(&a.shape) || sdf_shape_has_warps(&b.shape) do return false
	ka, kb := a.shape.kind, b.shape.kind

	// Sphere - Sphere
	if ka == .Sphere && kb == .Sphere {
		diff := a.pos - b.pos
		r_sum := a.shape.radius + b.shape.radius
		d2 := linalg.length2(diff)
		lim := r_sum + 0.0005 + spec_margin
		if d2 >= lim * lim do return true
		d := math.sqrt(d2)
		n := diff / d if d > 1e-6 else [3]f32{0, 1, 0}
		pen := r_sum - d + 0.0005
		p_w := b.pos + n * (b.shape.radius + (d - r_sum) * 0.5)
		_emit_contact(raw_out, a, b, p_w, n, pen, spec_margin)
		return true
	}

	// Sphere - Plane (or Plane - Sphere)
	if (ka == .Sphere && kb == .Plane) || (ka == .Plane && kb == .Sphere) {
		sph := a if ka == .Sphere else b
		pln := b if ka == .Sphere else a
		n_pln := sdf_quat_rotate(pln.rot, pln.shape.plane_normal)
		d := linalg.dot(n_pln, sph.pos - pln.pos) - pln.shape.plane_dist
		eff := d - sph.shape.radius
		if eff < 0.0005 + spec_margin {
			p_w := sph.pos - n_pln * ((sph.shape.radius + d) * 0.5)
			n_out := n_pln if ka == .Sphere else -n_pln
			_emit_contact(raw_out, a, b, p_w, n_out, -eff + 0.0005, spec_margin)
		}
		return true
	}

	// Sphere - Box (or Box - Sphere)
	if (ka == .Sphere && kb == .Box) || (ka == .Box && kb == .Sphere) {
		sph := a if ka == .Sphere else b
		box := b if ka == .Sphere else a
		p_loc := sdf_quat_inv_rotate(box.rot, sph.pos - box.pos)
		d, g_loc := sdf_eval_box(p_loc, box.shape.half_extents)
		eff := d - sph.shape.radius
		if eff < 0.0005 + spec_margin {
			g_w := sdf_quat_rotate(box.rot, g_loc)
			p_w := sph.pos - g_w * ((sph.shape.radius + d) * 0.5)
			n_out := g_w if ka == .Sphere else -g_w
			_emit_contact(raw_out, a, b, p_w, n_out, -eff + 0.0005, spec_margin)
		}
		return true
	}

	// Box - Plane (or Plane - Box)
	if (ka == .Box && kb == .Plane) || (ka == .Plane && kb == .Box) {
		box := a if ka == .Box else b
		pln := b if ka == .Box else a
		n_pln := sdf_quat_rotate(pln.rot, pln.shape.plane_normal)
		he := box.shape.half_extents
		corners := _BOX_CORNERS
		for c in corners {
			pw := box.pos + sdf_quat_rotate(box.rot, c * he)
			d := linalg.dot(n_pln, pw - pln.pos) - pln.shape.plane_dist
			if d < 0.0005 + spec_margin {
				cw := pw - n_pln * (d * 0.5)
				n_out := n_pln if ka == .Box else -n_pln
				_emit_contact(raw_out, a, b, cw, n_out, -d + 0.0005, spec_margin)
			}
		}
		return true
	}

	// Box - Box: Analytic OBB-vs-OBB SAT + Sutherland-Hodgman face clipping
	if ka == .Box && kb == .Box {
		return _collide_box_box(a, b, raw_out, spec_margin)
	}

	// CSG_Convex - CSG_Convex: Full SAT + Sutherland-Hodgman face clipping (handles coplanar sliced faces cleanly)
	if ka == .CSG_Convex && kb == .CSG_Convex {
		return _collide_convex_convex(a, b, raw_out, spec_margin)
	}

	// CSG_Convex - Box (or Box - CSG_Convex): Analytic SAT + Sutherland-Hodgman clipping
	if (ka == .CSG_Convex && kb == .Box) || (ka == .Box && kb == .CSG_Convex) {
		return _collide_convex_box(a, b, raw_out, spec_margin)
	}

	return false
}

@(private = "file", optimization_mode = "favor_size")
_box_axes :: #force_inline proc(rot: quaternion128) -> [3][3]f32 #no_bounds_check {
	m := linalg.matrix3_from_quaternion(rot)
	return [3][3]f32{
		{m[0, 0], m[1, 0], m[2, 0]},
		{m[0, 1], m[1, 1], m[2, 1]},
		{m[0, 2], m[1, 2], m[2, 2]},
	}
}

@(private = "file", optimization_mode = "favor_size")
_clip_poly_plane :: proc(
	in_pts:  [][3]f32,
	out_pts: [][3]f32,
	origin:  [3]f32,
	normal:  [3]f32,
	limit:   f32,
) -> int #no_bounds_check {
	n := len(in_pts)
	if n == 0 do return 0
	out_n := 0
	max_out := len(out_pts)
	prev := in_pts[n - 1]
	prev_d := linalg.dot(prev - origin, normal) - limit
	for i in 0 ..< n {
		curr := in_pts[i]
		curr_d := linalg.dot(curr - origin, normal) - limit
		prev_in := prev_d <= 0.0
		curr_in := curr_d <= 0.0
		if prev_in != curr_in && out_n < max_out {
			denom := prev_d - curr_d
			t := clamp(prev_d / denom, f32(0.0), f32(1.0)) if abs(denom) > 1e-8 else f32(0.5)
			out_pts[out_n] = prev + (curr - prev) * t
			out_n += 1
		}
		if curr_in && out_n < max_out {
			out_pts[out_n] = curr
			out_n += 1
		}
		prev = curr
		prev_d = curr_d
	}
	return out_n
}

@(private = "file", optimization_mode = "favor_size")
_collide_box_box :: proc(
	a, b:        ^SDF_Body,
	raw_out:     ^[dynamic]SDF_Contact,
	spec_margin: f32 = 0.0,
) -> bool #no_bounds_check {
	ax := _box_axes(a.rot)
	bx := _box_axes(b.rot)
	ha := a.shape.half_extents
	hb := b.shape.half_extents
	t_ab := a.pos - b.pos
	lim := spec_margin + 0.0005

	r_mat: [3][3]f32
	abs_r: [3][3]f32
	for i in 0 ..< 3 {
		for j in 0 ..< 3 {
			r_mat[i][j] = linalg.dot(ax[i], bx[j])
			abs_r[i][j] = abs(r_mat[i][j])
		}
	}

	best_dist := f32(-1e30)
	best_face_dist := f32(-1e30)
	best_kind := -1 // 0..2: Face A, 3..5: Face B, 6: Edge-Edge
	best_n := [3]f32{0, 1, 0} // Always oriented B -> A
	best_ea := 0
	best_eb := 0
	t_a: [3]f32

	// 1. Face axes of A (0..2)
	for i in 0 ..< 3 {
		proj := linalg.dot(t_ab, ax[i])
		t_a[i] = proj
		ra := ha[i]
		rb := hb[0] * abs_r[i][0] + hb[1] * abs_r[i][1] + hb[2] * abs_r[i][2]
		dist := abs(proj) - (ra + rb)
		if dist > lim do return true
		n := ax[i] if proj >= 0.0 else -ax[i]
		if dist > best_dist {
			best_dist = dist
			best_face_dist = dist
			best_kind = i
			best_n = n
		}
	}

	// 2. Face axes of B (3..5)
	for j in 0 ..< 3 {
		proj := linalg.dot(t_ab, bx[j])
		ra := ha[0] * abs_r[0][j] + ha[1] * abs_r[1][j] + ha[2] * abs_r[2][j]
		rb := hb[j]
		dist := abs(proj) - (ra + rb)
		if dist > lim do return true
		n := bx[j] if proj >= 0.0 else -bx[j]
		if dist > best_dist + 1e-4 {
			best_dist = dist
			best_face_dist = dist
			best_kind = 3 + j
			best_n = n
		}
	}

	// 3. Gottschalk sqrt-free / cross-free OBB Edge-Edge SAT axes (only computes sqrt/cross if axis separates or wins!)
	lim2 := lim * lim
	for i in 0 ..< 3 {
		i1 := (i + 1) % 3
		i2 := (i + 2) % 3
		for j in 0 ..< 3 {
			len2 := r_mat[i1][j] * r_mat[i1][j] + r_mat[i2][j] * r_mat[i2][j]
			if len2 < 1e-6 do continue
			j1 := (j + 1) % 3
			j2 := (j + 2) % 3
			proj_u := abs(t_a[i2] * r_mat[i1][j] - t_a[i1] * r_mat[i2][j])
			ra_u   := ha[i1] * abs_r[i2][j] + ha[i2] * abs_r[i1][j]
			rb_u   := hb[j1] * abs_r[i][j2] + hb[j2] * abs_r[i][j1]
			diff_u := proj_u - (ra_u + rb_u)
			if diff_u > 0.0 {
				if diff_u * diff_u > lim2 * len2 do return true
			}
			win_thresh := max(best_face_dist + 0.004, best_dist)
			if diff_u <= 0.0 && win_thresh < 0.0 {
				if diff_u * diff_u >= win_thresh * win_thresh * len2 do continue
			}
			inv_len := 1.0 / math.sqrt(len2)
			dist := diff_u * inv_len
			if dist > lim do return true
			if dist > best_face_dist + 0.004 && dist > best_dist {
				axis := linalg.cross(ax[i], bx[j]) * inv_len
				if linalg.dot(t_ab, axis) < 0.0 do axis = -axis
				best_dist = dist
				best_kind = 6
				best_n = axis
				best_ea = i
				best_eb = j
			}
		}
	}

	if best_kind < 0 do return true

	if best_kind < 6 {
		// Face-face / face-vertex contact via Sutherland-Hodgman polygon clipping
		ref_is_a := best_kind < 3
		ref_pos := a.pos if ref_is_a else b.pos
		ref_axes := ax if ref_is_a else bx
		ref_he := ha if ref_is_a else hb
		ref_ax := best_kind if ref_is_a else (best_kind - 3)
		ref_n := -best_n if ref_is_a else best_n // Outward normal of reference face pointing toward incident body

		inc_pos := b.pos if ref_is_a else a.pos
		inc_axes := bx if ref_is_a else ax
		inc_he := hb if ref_is_a else ha

		inc_ax := 0
		inc_sign := f32(1.0)
		best_dot := f32(1e30)
		for k in 0 ..< 3 {
			d := linalg.dot(inc_axes[k], ref_n)
			if d < best_dot {
				best_dot = d
				inc_ax = k
				inc_sign = 1.0
			}
			if -d < best_dot {
				best_dot = -d
				inc_ax = k
				inc_sign = -1.0
			}
		}

		iu := (inc_ax + 1) % 3
		iv := (inc_ax + 2) % 3
		fc := inc_pos + inc_axes[inc_ax] * (inc_sign * inc_he[inc_ax])
		u_vec := inc_axes[iu] * inc_he[iu]
		v_vec := inc_axes[iv] * inc_he[iv]

		poly_a: [16][3]f32
		poly_b: [16][3]f32
		poly_a[0] = fc - u_vec - v_vec
		poly_a[1] = fc + u_vec - v_vec
		poly_a[2] = fc + u_vec + v_vec
		poly_a[3] = fc - u_vec + v_vec
		cnt := 4

		ru := (ref_ax + 1) % 3
		rv := (ref_ax + 2) % 3
		cnt = _clip_poly_plane(poly_a[:cnt], poly_b[:], ref_pos,  ref_axes[ru], ref_he[ru])
		cnt = _clip_poly_plane(poly_b[:cnt], poly_a[:], ref_pos, -ref_axes[ru], ref_he[ru])
		cnt = _clip_poly_plane(poly_a[:cnt], poly_b[:], ref_pos,  ref_axes[rv], ref_he[rv])
		cnt = _clip_poly_plane(poly_b[:cnt], poly_a[:], ref_pos, -ref_axes[rv], ref_he[rv])

		ref_plane_d := linalg.dot(ref_n, ref_pos) + ref_he[ref_ax]
		emitted := 0
		for pi in 0 ..< cnt {
			p := poly_a[pi]
			d := linalg.dot(ref_n, p) - ref_plane_d
			if d < lim {
				pw := p - ref_n * (d * 0.5)
				_emit_contact(raw_out, a, b, pw, best_n, -d + 0.0005, spec_margin)
				emitted += 1
			}
		}
		if emitted == 0 {
			_emit_contact(raw_out, a, b, (a.pos + b.pos) * 0.5, best_n, -best_dist + 0.0005, spec_margin)
		}
		return true
	}

	// Edge-edge contact: find support edges along `best_ea` on A (direction -best_n) and `best_eb` on B (+best_n)
	pa := a.pos
	for k in 0 ..< 3 {
		if k == best_ea do continue
		s := f32(-1.0) if linalg.dot(ax[k], best_n) >= 0.0 else f32(1.0)
		pa += ax[k] * (s * ha[k])
	}
	pb := b.pos
	for k in 0 ..< 3 {
		if k == best_eb do continue
		s := f32(1.0) if linalg.dot(bx[k], best_n) >= 0.0 else f32(-1.0)
		pb += bx[k] * (s * hb[k])
	}

	ua := ax[best_ea] * ha[best_ea]
	ub := bx[best_eb] * hb[best_eb]
	p1 := pa - ua
	q1 := pa + ua
	p2 := pb - ub
	q2 := pb + ub

	d1 := q1 - p1
	d2 := q2 - p2
	r_seg := p1 - p2
	a_len := linalg.length2(d1)
	e_len := linalg.length2(d2)
	f_dot := linalg.dot(d2, r_seg)

	s_param, t_param: f32
	if a_len <= 1e-8 && e_len <= 1e-8 {
		s_param, t_param = 0.0, 0.0
	} else if a_len <= 1e-8 {
		s_param = 0.0
		t_param = clamp(f_dot / e_len, f32(0.0), f32(1.0))
	} else {
		c_dot := linalg.dot(d1, r_seg)
		if e_len <= 1e-8 {
			t_param = 0.0
			s_param = clamp(-c_dot / a_len, f32(0.0), f32(1.0))
		} else {
			b_dot := linalg.dot(d1, d2)
			denom := a_len * e_len - b_dot * b_dot
			if denom != 0.0 {
				s_param = clamp((b_dot * f_dot - c_dot * e_len) / denom, f32(0.0), f32(1.0))
			} else {
				s_param = 0.5
			}
			t_param = (b_dot * s_param + f_dot) / e_len
			if t_param < 0.0 {
				t_param = 0.0
				s_param = clamp(-c_dot / a_len, f32(0.0), f32(1.0))
			} else if t_param > 1.0 {
				t_param = 1.0
				s_param = clamp((b_dot - c_dot) / a_len, f32(0.0), f32(1.0))
			}
		}
	}
	ca := p1 + d1 * s_param
	cb := p2 + d2 * t_param
	_emit_contact(raw_out, a, b, (ca + cb) * 0.5, best_n, -best_dist + 0.0005, spec_margin)
	return true
}

@(private = "file")
_Convex_View :: struct {
	planes:           [][4]f32,
	verts:            [][3]f32,
	edges:            [][2]u32,
	vert_x:           []simd.f32x8,
	vert_y:           []simd.f32x8,
	vert_z:           []simd.f32x8,
	unique_edge_dirs: [][3]f32,
}

@(private = "file")
_Box_Stack_Data :: struct {
	planes: [6][4]f32,
	verts:  [8][3]f32,
	vx:     [1]simd.f32x8,
	vy:     [1]simd.f32x8,
	vz:     [1]simd.f32x8,
}

@(private = "file")
_view_from_convex :: #force_inline proc(cp: ^SDF_Convex_Proxy) -> _Convex_View {
	return _Convex_View{
		planes           = cp.planes[:],
		verts            = cp.verts[:],
		edges            = cp.edges[:],
		vert_x           = cp.vert_x[:],
		vert_y           = cp.vert_y[:],
		vert_z           = cp.vert_z[:],
		unique_edge_dirs = cp.unique_edge_dirs[:cp.unique_edge_count],
	}
}

@(private = "file")
_fill_box_convex_view :: proc(bd: ^_Box_Stack_Data, he: [3]f32) -> _Convex_View {
	bd.planes = {
		{-1,  0,  0, he.x}, { 1,  0,  0, he.x},
		{ 0, -1,  0, he.y}, { 0,  1,  0, he.y},
		{ 0,  0, -1, he.z}, { 0,  0,  1, he.z},
	}
	vx_arr, vy_arr, vz_arr: [8]f32
	corners := _BOX_CORNERS
	for i in 0 ..< 8 {
		v := corners[i] * he
		bd.verts[i] = v
		vx_arr[i] = v.x
		vy_arr[i] = v.y
		vz_arr[i] = v.z
	}
	bd.vx[0] = transmute(simd.f32x8)vx_arr
	bd.vy[0] = transmute(simd.f32x8)vy_arr
	bd.vz[0] = transmute(simd.f32x8)vz_arr
	return _Convex_View{
		planes           = bd.planes[:],
		verts            = bd.verts[:],
		edges            = _BOX_EDGES_U32[:],
		vert_x           = bd.vx[:],
		vert_y           = bd.vy[:],
		vert_z           = bd.vz[:],
		unique_edge_dirs = _BOX_EDGE_DIRS[:],
	}
}

@(private = "file", optimization_mode = "favor_size")
_view_max_support :: #force_inline proc(cv: _Convex_View, dir: [3]f32) -> f32 #no_bounds_check {
	if len(cv.vert_x) > 0 {
		dx, dy, dz := simd.f32x8(dir.x), simd.f32x8(dir.y), simd.f32x8(dir.z)
		vm := simd.f32x8(-1e30)
		for ci in 0 ..< len(cv.vert_x) {
			vm = simd.max(vm, cv.vert_x[ci] * dx + cv.vert_y[ci] * dy + cv.vert_z[ci] * dz)
		}
		return simd.reduce_max(vm)
	}
	best := f32(-1e30)
	for v in cv.verts {
		d := linalg.dot(v, dir)
		if d > best do best = d
	}
	return best
}

@(private = "file", optimization_mode = "favor_size")
_collide_convex_views :: proc(
	a, b:        ^SDF_Body,
	ca, cb:      _Convex_View,
	raw_out:     ^[dynamic]SDF_Contact,
	spec_margin: f32 = 0.0,
) -> bool #no_bounds_check {
	if len(ca.planes) == 0 || len(cb.planes) == 0 || len(ca.verts) == 0 || len(cb.verts) == 0 {
		return false
	}

	lim := spec_margin + 0.0005
	q_ba := conj(a.rot) * b.rot
	R_ba := linalg.matrix3_from_quaternion(q_ba)
	R_ab := linalg.transpose(R_ba)
	rel_b_in_a := sdf_quat_inv_rotate(a.rot, b.pos - a.pos)
	rel_a_in_b := sdf_quat_inv_rotate(b.rot, a.pos - b.pos)

	// Directional SAT Pre-Check: test the single plane of A most aligned with `rel_b_in_a` FIRST
	// so separated broadphase pairs exit in 1 support query instead of scanning 10..20 faces!
	if len(ca.planes) > 6 {
		best_pa := 0
		best_align := f32(-1e30)
		for pl, pi in ca.planes {
			al := pl.x * rel_b_in_a.x + pl.y * rel_b_in_a.y + pl.z * rel_b_in_a.z - pl.w
			if al > best_align {
				best_align = al
				best_pa = pi
			}
		}
		pl0 := ca.planes[best_pa]
		na0 := [3]f32{pl0.x, pl0.y, pl0.z}
		if best_align - _view_max_support(cb, -(R_ab * na0)) > lim {
			return true
		}
	}

	best_sep := f32(-1e30)
	best_face_sep := f32(-1e30)
	best_kind := -1 // 0: Face A, 1: Face B, 2: Edge-Edge
	best_plane_idx := 0
	best_na_loc := [3]f32{0, 1, 0}
	best_nb_loc := [3]f32{0, 1, 0}
	best_axis_a := [3]f32{0, 1, 0}

	// 1. Face axes of A (evaluated using precomputed R_ab without per-plane quat rotates)
	for pl, pi in ca.planes {
		na := [3]f32{pl.x, pl.y, pl.z}
		nb_neg := -(R_ab * na)
		sep := linalg.dot(rel_b_in_a, na) - _view_max_support(cb, nb_neg) - pl.w
		if sep > lim do return true
		if sep > best_sep {
			best_sep = sep
			best_face_sep = sep
			best_kind = 0
			best_plane_idx = pi
			best_na_loc = na
		}
	}

	// 2. Face axes of B (prefer static floor/wall face B on near-ties so contact normal stays rock-steady)
	b_tie_bias := f32(-2e-4) if (b.inv_mass == 0.0 && a.inv_mass > 0.0) else f32(1e-4)
	for pl, pi in cb.planes {
		nb := [3]f32{pl.x, pl.y, pl.z}
		na_neg := -(R_ba * nb)
		sep := linalg.dot(rel_a_in_b, nb) - _view_max_support(ca, na_neg) - pl.w
		if sep > lim do return true
		if sep > best_sep + b_tie_bias {
			best_sep = sep
			best_face_sep = sep
			best_kind = 1
			best_plane_idx = pi
			best_nb_loc = nb
		}
	}

	// 3. Edge-Edge cross axes in A-local frame (covers cylinders, beveled boxes & >10-plane CSG hulls too;
	//    bounded by the pre-deduplicated <=12 unique edge directions per hull).
	best_edge_pt_a := [3]f32{}
	best_edge_pt_b := [3]f32{}
	if len(ca.unique_edge_dirs) > 0 && len(cb.unique_edge_dirs) > 0 {
		// Verifies that A and B have boundary support edges matching `(ea_loc, eb_loc)`
		// whose projections onto the plane perpendicular to `axis_a` ACTUALLY CROSS
		// (`s_raw, t_raw in [-0.05, 1.05]`), and returns their exact A-local closest points.
		_find_crossing_support_edges_a :: proc(
			ca, cb:    _Convex_View,
			R_ba:      matrix[3, 3]f32,
			rel_b_in_a:[3]f32,
			ea_loc:    [3]f32,
			eb_loc:    [3]f32,
			axis_a:    [3]f32,
			axis_b:    [3]f32,
			supp_a:    f32,
			supp_b:    f32,
		) -> (pt_a, pt_b: [3]f32, ok: bool) {
			for ea in ca.edges {
				a0 := ca.verts[ea[0]]
				a1 := ca.verts[ea[1]]
				da := a1 - a0
				da2 := linalg.length2(da)
				if da2 < 1e-10 do continue
				if abs(linalg.dot(da, ea_loc)) < 0.99 * math.sqrt(da2) do continue
				if linalg.dot(a0, -axis_a) < supp_a - 2e-3 || linalg.dot(a1, -axis_a) < supp_a - 2e-3 do continue

				for eb in cb.edges {
					b0_loc := cb.verts[eb[0]]
					b1_loc := cb.verts[eb[1]]
					db_loc := b1_loc - b0_loc
					db2 := linalg.length2(db_loc)
					if db2 < 1e-10 do continue
					if abs(linalg.dot(db_loc, eb_loc)) < 0.99 * math.sqrt(db2) do continue
					if linalg.dot(b0_loc, axis_b) < supp_b - 2e-3 || linalg.dot(b1_loc, axis_b) < supp_b - 2e-3 do continue

					b0 := rel_b_in_a + R_ba * b0_loc
					b1 := rel_b_in_a + R_ba * b1_loc
					d2 := b1 - b0
					b_dot := linalg.dot(da, d2)
					e_len := linalg.length2(d2)
					denom := da2 * e_len - b_dot * b_dot
					if denom <= 1e-10 do continue
					r_seg := a0 - b0
					c_dot := linalg.dot(da, r_seg)
					f_dot := linalg.dot(d2, r_seg)
					s_raw := (b_dot * f_dot - c_dot * e_len) / denom
					t_raw := (da2 * f_dot - b_dot * c_dot) / denom
					if s_raw >= -0.05 && s_raw <= 1.05 && t_raw >= -0.05 && t_raw <= 1.05 {
						s_cl := clamp(s_raw, f32(0.0), f32(1.0))
						t_cl := clamp(t_raw, f32(0.0), f32(1.0))
						return a0 + da * s_cl, b0 + d2 * t_cl, true
					}
				}
			}
			return {}, {}, false
		}

		eb_in_a: [12][3]f32
		ea_n := min(len(ca.unique_edge_dirs), 12)
		eb_n := min(len(cb.unique_edge_dirs), 12)
		for ib in 0 ..< eb_n {
			eb_in_a[ib] = R_ba * cb.unique_edge_dirs[ib]
		}
		t_ab_a := -rel_b_in_a
		for ia in 0 ..< ea_n {
			ea_loc := ca.unique_edge_dirs[ia]
			for ib in 0 ..< eb_n {
				c := linalg.cross(ea_loc, eb_in_a[ib])
				c2 := linalg.length2(c)
				if c2 < 1e-6 do continue
				axis_a := c / math.sqrt(c2)
				if linalg.dot(t_ab_a, axis_a) < 0.0 do axis_a = -axis_a
				axis_b := R_ab * axis_a
				supp_a := _view_max_support(ca, -axis_a)
				supp_b := _view_max_support(cb, axis_b)
				sep := linalg.dot(t_ab_a, axis_a) - supp_a - supp_b
				if sep > lim do return true
				if sep > best_face_sep + 0.004 && sep > best_sep {
					// Promote to an edge-edge contact ONLY when two boundary support edges
					// actually cross over each other in the contact plane (true Minkowski edge-edge).
					if pa, pb, cross_ok := _find_crossing_support_edges_a(
						ca, cb, R_ba, rel_b_in_a, ea_loc, cb.unique_edge_dirs[ib],
						axis_a, axis_b, supp_a, supp_b,
					); cross_ok {
						best_sep = sep
						best_kind = 2
						best_axis_a = axis_a
						best_edge_pt_a = pa
						best_edge_pt_b = pb
					}
				}
			}
		}
	}

	if best_kind < 0 do return true

	best_n_b_to_a: [3]f32
	if best_kind == 0 {
		best_n_b_to_a = -sdf_quat_rotate(a.rot, best_na_loc)
	} else if best_kind == 1 {
		best_n_b_to_a = sdf_quat_rotate(b.rot, best_nb_loc)
	} else {
		best_n_b_to_a = sdf_quat_rotate(a.rot, best_axis_a)
	}

	if best_kind == 0 || best_kind == 1 {
		ref_is_a := (best_kind == 0)
		ref_body := a if ref_is_a else b
		inc_body := b if ref_is_a else a
		ref_cp := ca if ref_is_a else cb
		inc_cp := cb if ref_is_a else ca

		ref_pl := ref_cp.planes[best_plane_idx]
		ref_n_loc := [3]f32{ref_pl.x, ref_pl.y, ref_pl.z}
		ref_d := ref_pl.w
		ref_n_w := sdf_quat_rotate(ref_body.rot, ref_n_loc)

		// Find most antiparallel incident face on inc_cp
		target_inc := sdf_quat_inv_rotate(inc_body.rot, ref_n_w)
		inc_pi := 0
		best_dot := f32(1e30)
		for pl, pi in inc_cp.planes {
			d := linalg.dot([3]f32{pl.x, pl.y, pl.z}, target_inc)
			if d < best_dot {
				best_dot = d
				inc_pi = pi
			}
		}

		inc_pl := inc_cp.planes[inc_pi]
		inc_n := [3]f32{inc_pl.x, inc_pl.y, inc_pl.z}

		// Relative thickness-aware incident face tolerance so paper-thin shards never grab opposite face vertices
		max_proj := f32(-1e30)
		min_proj := f32(1e30)
		for v in inc_cp.verts {
			p := linalg.dot(inc_n, v)
			if p > max_proj do max_proj = p
			if p < min_proj do min_proj = p
		}
		thickness := max(max_proj - min_proj, f32(0.0))
		face_tol := min(f32(2e-3), max(thickness * 0.15, f32(1e-5)))

		face_verts: [16][3]f32
		fv_cnt := 0
		c_inc := [3]f32{0, 0, 0}
		for v in inc_cp.verts {
			if abs(linalg.dot(inc_n, v) - max_proj) <= face_tol {
				dup := false
				for k in 0 ..< fv_cnt {
					if linalg.length2(face_verts[k] - v) < 1e-8 {
						dup = true
						break
					}
				}
				if !dup && fv_cnt < 16 {
					face_verts[fv_cnt] = v
					c_inc += v
					fv_cnt += 1
				}
			}
		}

		poly_a: [32][3]f32
		poly_b: [32][3]f32
		emitted := 0

		if fv_cnt >= 3 {
			c_inc /= f32(fv_cnt)
			ref_t := [3]f32{0, 1, 0} if abs(inc_n.y) < 0.9 else [3]f32{1, 0, 0}
			fu := linalg.normalize0(linalg.cross(ref_t, inc_n))
			fv := linalg.cross(inc_n, fu)
			angs: [16]f32
			for i in 0 ..< fv_cnt {
				dv := face_verts[i] - c_inc
				angs[i] = math.atan2(linalg.dot(dv, fv), linalg.dot(dv, fu))
			}
			for i in 1 ..< fv_cnt {
				kv := face_verts[i]
				ka_ang := angs[i]
				j := i - 1
				for j >= 0 && angs[j] > ka_ang {
					face_verts[j + 1] = face_verts[j]
					angs[j + 1] = angs[j]
					j -= 1
				}
				face_verts[j + 1] = kv
				angs[j + 1] = ka_ang
			}

			ref_inv_rot := conj(ref_body.rot)
			for i in 0 ..< fv_cnt {
				pw := inc_body.pos + sdf_quat_rotate(inc_body.rot, face_verts[i])
				poly_a[i] = sdf_quat_rotate(ref_inv_rot, pw - ref_body.pos)
			}

			// Project every non-parallel half-space of `ref_cp` orthogonally onto the
			// reference face plane (`p_perp = p - dot(p, ref_n) * ref_n`, `d_perp = (w - dn*ref_d)/|p_perp|`).
			// This yields the exact perpendicular extrusion prism of the reference face:
			// acute CSG knife-edge wedges clip cleanly with zero penetration-depth drift,
			// and thin wafer back-faces never slice away penetrating contact manifolds.
			cnt := fv_cnt
			use_a := true
			for pl, pi in ref_cp.planes {
				if pi == best_plane_idx do continue
				pn := [3]f32{pl.x, pl.y, pl.z}
				dn := linalg.dot(pn, ref_n_loc)
				// Skip near-parallel/antiparallel faces (within ~10 deg) so paper-thin wafer
				// opposite faces cannot numerically amplify plane quantization into the reference face.
				if abs(dn) >= 0.985 do continue
				p_perp := pn - ref_n_loc * dn
				p_len := linalg.length(p_perp)
				if p_len <= 1e-4 do continue
				inv_len := 1.0 / p_len
				clip_n := p_perp * inv_len
				clip_d := (pl.w - dn * ref_d + 2e-4) * inv_len
				if use_a {
					cnt = _clip_poly_plane(poly_a[:cnt], poly_b[:], {0, 0, 0}, clip_n, clip_d)
				} else {
					cnt = _clip_poly_plane(poly_b[:cnt], poly_a[:], {0, 0, 0}, clip_n, clip_d)
				}
				use_a = !use_a
				if cnt == 0 do break
			}

			clipped := poly_a[:cnt] if use_a else poly_b[:cnt]
			for pi_v in 0 ..< cnt {
				p := clipped[pi_v]
				d := linalg.dot(ref_n_loc, p) - ref_d
				if d < lim {
					pw := ref_body.pos + sdf_quat_rotate(ref_body.rot, p - ref_n_loc * (d * 0.5))
					_emit_contact(raw_out, a, b, pw, best_n_b_to_a, -d + 0.0005, spec_margin)
					emitted += 1
				}
			}
		}
		if emitted == 0 {
			supp_dir := sdf_quat_inv_rotate(inc_body.rot, -ref_n_w)
			best_v := inc_cp.verts[0]
			best_sv := linalg.dot(best_v, supp_dir)
			for v in inc_cp.verts[1:] {
				sv := linalg.dot(v, supp_dir)
				if sv > best_sv {
					best_sv = sv
					best_v = v
				}
			}
			pw := inc_body.pos + sdf_quat_rotate(inc_body.rot, best_v)
			_emit_contact(raw_out, a, b, pw, best_n_b_to_a, -best_sep + 0.0005, spec_margin)
		}
		return true
	}

	// Edge-Edge contact: emit midpoint of the exact verified crossing support edges.
	mid_a_loc := (best_edge_pt_a + best_edge_pt_b) * 0.5
	mid_w := a.pos + sdf_quat_rotate(a.rot, mid_a_loc)
	_emit_contact(raw_out, a, b, mid_w, best_n_b_to_a, -best_sep + 0.0005, spec_margin)
	return true
}

@(private = "file")
_collide_convex_convex :: proc(
	a, b:        ^SDF_Body,
	raw_out:     ^[dynamic]SDF_Contact,
	spec_margin: f32 = 0.0,
) -> bool {
	ca := a.shape.convex
	cb := b.shape.convex
	if ca == nil || cb == nil do return false
	return _collide_convex_views(a, b, _view_from_convex(ca), _view_from_convex(cb), raw_out, spec_margin)
}

@(private = "file")
_collide_convex_box :: proc(
	a, b:        ^SDF_Body,
	raw_out:     ^[dynamic]SDF_Contact,
	spec_margin: f32 = 0.0,
) -> bool {
	bd: _Box_Stack_Data
	if a.shape.kind == .CSG_Convex {
		ca := a.shape.convex
		if ca == nil do return false
		vb := _fill_box_convex_view(&bd, b.shape.half_extents)
		return _collide_convex_views(a, b, _view_from_convex(ca), vb, raw_out, spec_margin)
	}
	cb := b.shape.convex
	if cb == nil do return false
	va := _fill_box_convex_view(&bd, a.shape.half_extents)
	return _collide_convex_views(a, b, va, _view_from_convex(cb), raw_out, spec_margin)
}

// Normal-bucketed + area-maximizing manifold reduction (stack fast-path avoids temp allocations).
@(optimization_mode = "favor_size")
sdf_reduce_contacts :: proc(
	raw:          []SDF_Contact,
	max_contacts: int,
	out:          ^[dynamic]SDF_Contact,
) #no_bounds_check {
	if len(raw) == 0 do return
	if len(raw) <= max_contacts {
		append(out, ..raw)
		return
	}

	if len(raw) <= 64 {
		Stack_Bucket :: struct {
			normal:  [3]f32,
			max_pen: f32,
			count:   int,
			indices: [64]int,
		}
		bks: [8]Stack_Bucket
		nb := 0
		for c, ci in raw {
			placed := false
			for bi in 0 ..< nb {
				if linalg.dot(bks[bi].normal, c.normal) >= 0.85 {
					bks[bi].indices[bks[bi].count] = ci
					bks[bi].count += 1
					if c.penetration > bks[bi].max_pen do bks[bi].max_pen = c.penetration
					placed = true
					break
				}
			}
			if !placed && nb < 8 {
				bks[nb].normal = c.normal
				bks[nb].max_pen = c.penetration
				bks[nb].indices[0] = ci
				bks[nb].count = 1
				nb += 1
			}
		}
		for i in 1 ..< nb {
			key := bks[i]
			j := i - 1
			for j >= 0 && bks[j].max_pen < key.max_pen {
				bks[j + 1] = bks[j]
				j -= 1
			}
			bks[j + 1] = key
		}
		rem := max_contacts
		for bi in 0 ..< nb {
			if rem <= 0 do break
			cnt := bks[bi].count
			idxs := bks[bi].indices[:cnt]
			if cnt <= min(4, rem) {
				for idx in idxs {
					append(out, raw[idx])
					rem -= 1
					if rem <= 0 do break
				}
				continue
			}
			i0 := idxs[0]
			for idx in idxs[1:] {
				if raw[idx].penetration > raw[i0].penetration do i0 = idx
			}
			append(out, raw[i0]); rem -= 1; if rem <= 0 do break
			i1 := -1; best_d2 := f32(-1.0); p0 := raw[i0].point_world
			for idx in idxs {
				if idx == i0 do continue
				d2 := linalg.length2(raw[idx].point_world - p0)
				if d2 > best_d2 { best_d2 = d2; i1 = idx }
			}
			if i1 < 0 || best_d2 < 1e-8 do continue
			append(out, raw[i1]); rem -= 1; if rem <= 0 do break
			p1 := raw[i1].point_world; e01 := p1 - p0
			i2 := -1; best_area := f32(-1.0)
			for idx in idxs {
				if idx == i0 || idx == i1 do continue
				ar := linalg.length2(linalg.cross(raw[idx].point_world - p0, e01))
				if ar > best_area { best_area = ar; i2 = idx }
			}
			if i2 < 0 || best_area < 1e-10 do continue
			append(out, raw[i2]); rem -= 1; if rem <= 0 do break
			p2 := raw[i2].point_world; tri_c := (p0 + p1 + p2) * (1.0 / 3.0)
			i3 := -1; best_q := f32(-1.0)
			for idx in idxs {
				if idx == i0 || idx == i1 || idx == i2 do continue
				pw := raw[idx].point_world
				dmin := min(linalg.length2(pw - p0), min(linalg.length2(pw - p1), linalg.length2(pw - p2)))
				sc := dmin + 0.25 * linalg.length2(pw - tri_c)
				if sc > best_q { best_q = sc; i3 = idx }
			}
			if i3 >= 0 && best_q > 1e-8 {
				append(out, raw[i3]); rem -= 1
			}
		}
		return
	}

	Bucket :: struct {
		normal:  [3]f32,
		max_pen: f32,
		indices: [dynamic]int,
	}
	buckets := make([dynamic]Bucket, 0, 8, context.temp_allocator)
	for c, ci in raw {
		placed := false
		for &bk in buckets {
			if linalg.dot(bk.normal, c.normal) >= 0.85 {
				append(&bk.indices, ci)
				if c.penetration > bk.max_pen do bk.max_pen = c.penetration
				placed = true
				break
			}
		}
		if !placed {
			idxs := make([dynamic]int, 0, 16, context.temp_allocator)
			append(&idxs, ci)
			append(&buckets, Bucket{normal = c.normal, max_pen = c.penetration, indices = idxs})
		}
	}

	// Sort buckets by deepest penetration descending (insertion sort on <= ~16 buckets)
	for i in 1 ..< len(buckets) {
		key := buckets[i]
		j := i - 1
		for j >= 0 && buckets[j].max_pen < key.max_pen {
			buckets[j + 1] = buckets[j]
			j -= 1
		}
		buckets[j + 1] = key
	}

	remaining := max_contacts
	for &bk in buckets {
		if remaining <= 0 do break
		if len(bk.indices) <= min(4, remaining) {
			for idx in bk.indices {
				append(out, raw[idx])
				remaining -= 1
				if remaining <= 0 do break
			}
			continue
		}

		// Pick up to 4 well-spread points in this normal patch:
		// 0: deepest penetration
		i0 := bk.indices[0]
		for idx in bk.indices[1:] {
			if raw[idx].penetration > raw[i0].penetration do i0 = idx
		}
		append(out, raw[i0])
		remaining -= 1
		if remaining <= 0 do break

		// 1: farthest from i0
		i1 := -1
		best_d2 := f32(-1.0)
		p0 := raw[i0].point_world
		for idx in bk.indices {
			if idx == i0 do continue
			d2 := linalg.length2(raw[idx].point_world - p0)
			if d2 > best_d2 { best_d2 = d2; i1 = idx }
		}
		if i1 < 0 || best_d2 < 1e-8 do continue
		append(out, raw[i1])
		remaining -= 1
		if remaining <= 0 do break

		// 2: maximizes triangle area (i0, i1, i2)
		p1 := raw[i1].point_world
		e01 := p1 - p0
		i2 := -1
		best_area := f32(-1.0)
		for idx in bk.indices {
			if idx == i0 || idx == i1 do continue
			ar := linalg.length2(linalg.cross(raw[idx].point_world - p0, e01))
			if ar > best_area { best_area = ar; i2 = idx }
		}
		if i2 < 0 || best_area < 1e-10 do continue
		append(out, raw[i2])
		remaining -= 1
		if remaining <= 0 do break

		// 3: maximizes distance from triangle/centroid to complete 4-point quad
		p2 := raw[i2].point_world
		tri_c := (p0 + p1 + p2) * (1.0 / 3.0)
		i3 := -1
		best_q := f32(-1.0)
		for idx in bk.indices {
			if idx == i0 || idx == i1 || idx == i2 do continue
			pw := raw[idx].point_world
			dmin := min(linalg.length2(pw - p0), min(linalg.length2(pw - p1), linalg.length2(pw - p2)))
			score := dmin + 0.25 * linalg.length2(pw - tri_c)
			if score > best_q { best_q = score; i3 = idx }
		}
		if i3 >= 0 && best_q > 1e-8 {
			append(out, raw[i3])
			remaining -= 1
		}
	}
}

_is_concave_sdf_kind :: #force_inline proc(k: SDF_Shape_Kind) -> bool {
	return k == .Mesh_SDF || k == .Faker_Mesh || k == .Voxel_Grid
}

_body_bound_radius :: #force_inline proc(b: ^SDF_Body) -> (r: f32, ok: bool) {
	if sdf_shape_has_warps(&b.shape) {
		ext := linalg.max(linalg.abs(b.shape.local_aabb_min), linalg.abs(b.shape.local_aabb_max))
		return linalg.length(ext), true
	}
	switch b.shape.kind {
	case .Sphere:
		return b.shape.radius, true
	case .Capsule:
		return b.shape.half_height + b.shape.radius, true
	case .Cylinder:
		return math.sqrt(b.shape.radius * b.shape.radius + b.shape.half_height * b.shape.half_height), true
	case .Box:
		return linalg.length(b.shape.half_extents), true
	case .CSG_Convex:
		if b.shape.convex != nil && b.shape.convex.bound_radius > 0.0 {
			return b.shape.convex.bound_radius, true
		}
	case .Compound:
		if b.shape.compound != nil && b.shape.compound.bound_radius > 0.0 {
			return b.shape.compound.bound_radius, true
		}
	case .Plane, .Voxel_Grid, .Mesh_SDF, .Faker_Mesh:
	}
	return 0.0, false
}

// 8-wide AVX2 OBB-in-dst-local AABB overlap mask (`vmovmskps`) across all 1..8 sub-boxes of `cd`.
@(private = "file", optimization_mode = "favor_size")
_cube_array_overlap_mask8 :: #force_inline proc(
	cd:               ^SDF_Compound_Data,
	rel_pos:          [3]f32,
	ux, uy, uz:       [3]f32,
	dst_min, dst_max: [3]f32,
) -> u32 #no_bounds_check {
	cx := simd.f32x8(rel_pos.x) + cd.cube_cx * simd.f32x8(ux.x) + cd.cube_cy * simd.f32x8(uy.x) + cd.cube_cz * simd.f32x8(uz.x)
	cy := simd.f32x8(rel_pos.y) + cd.cube_cx * simd.f32x8(ux.y) + cd.cube_cy * simd.f32x8(uy.y) + cd.cube_cz * simd.f32x8(uz.y)
	cz := simd.f32x8(rel_pos.z) + cd.cube_cx * simd.f32x8(ux.z) + cd.cube_cy * simd.f32x8(uy.z) + cd.cube_cz * simd.f32x8(uz.z)

	ex := cd.cube_raw_hx * simd.f32x8(abs(ux.x)) + cd.cube_raw_hy * simd.f32x8(abs(uy.x)) + cd.cube_raw_hz * simd.f32x8(abs(uz.x))
	ey := cd.cube_raw_hx * simd.f32x8(abs(ux.y)) + cd.cube_raw_hy * simd.f32x8(abs(uy.y)) + cd.cube_raw_hz * simd.f32x8(abs(uz.y))
	ez := cd.cube_raw_hx * simd.f32x8(abs(ux.z)) + cd.cube_raw_hy * simd.f32x8(abs(uy.z)) + cd.cube_raw_hz * simd.f32x8(abs(uz.z))

	cmp := simd.lanes_ge(cx + ex, simd.f32x8(dst_min.x)) &
	       simd.lanes_le(cx - ex, simd.f32x8(dst_max.x)) &
	       simd.lanes_ge(cy + ey, simd.f32x8(dst_min.y)) &
	       simd.lanes_le(cy - ey, simd.f32x8(dst_max.y)) &
	       simd.lanes_ge(cz + ez, simd.f32x8(dst_min.z)) &
	       simd.lanes_le(cz - ez, simd.f32x8(dst_max.z))
	return u32(transmute(u8)simd.extract_msbs(cmp)) & u32(cd.valid_mask)
}

@(private = "file", optimization_mode = "favor_size")
_make_ca_sub_box_body :: #force_inline proc(parent: ^SDF_Body, sub: ^SDF_Sub_Shape) -> SDF_Body #no_bounds_check {
	sb: SDF_Body
	sb.id        = parent.id
	sb.active    = true
	sb.body_type = parent.body_type
	sb.inv_mass  = parent.inv_mass
	sb.pos       = parent.pos + sdf_quat_rotate(parent.rot, sub.local_pos)
	sb.rot       = parent.rot
	sb.shape     = sub.shape
	return sb
}

// Zero-heap Jolt-style Cube_Array sampler against general/concave SDF targets (`Voxel_Grid`, `Faker_Mesh`, etc.).
@(private = "file", optimization_mode = "favor_size")
_sample_cube_array_against_dst :: proc(
	src, dst:    ^SDF_Body,
	a, b:        ^SDF_Body,
	flip_normal: bool,
	margin:      f32,
	spec_margin: f32,
	raw_out:     ^[dynamic]SDF_Contact,
) #no_bounds_check {
	cd := src.shape.compound
	if cd == nil || !cd.is_cube_array do return
	dst_kind := dst.shape.kind
	eff_spec := f32(0.0) if _is_concave_sdf_kind(dst_kind) else spec_margin
	eff_m := margin + eff_spec
	is_plane := dst_kind == .Plane
	dst_inv_rot := conj(dst.rot)
	rel_rot := dst_inv_rot * src.rot
	rel_pos := sdf_quat_rotate(dst_inv_rot, src.pos - dst.pos)
	rm := linalg.matrix3_from_quaternion(rel_rot)
	ux := [3]f32{rm[0, 0], rm[1, 0], rm[2, 0]}
	uy := [3]f32{rm[0, 1], rm[1, 1], rm[2, 1]}
	uz := [3]f32{rm[0, 2], rm[1, 2], rm[2, 2]}

	mask := u32(cd.valid_mask)
	if !is_plane {
		dst_min := dst.shape.local_aabb_min - [3]f32{eff_m, eff_m, eff_m}
		dst_max := dst.shape.local_aabb_max + [3]f32{eff_m, eff_m, eff_m}
		mask = _cube_array_overlap_mask8(cd, rel_pos, ux, uy, uz, dst_min, dst_max)
		if mask == 0 do return
	}

	corners := _BOX_CORNERS
	edges   := _BOX_EDGES

	emit_ca_pt :: #force_inline proc(
		p: [3]f32, r_bev: f32, dst, a, b: ^SDF_Body,
		flip_normal, is_plane: bool, eff_spec: f32, raw_out: ^[dynamic]SDF_Contact,
	) {
		d: f32
		g: [3]f32
		if is_plane {
			d = linalg.dot(dst.shape.plane_normal, p) - dst.shape.plane_dist
			g = dst.shape.plane_normal
		} else {
			d, g = sdf_eval_local(&dst.shape, p)
		}
		eff_d := d - r_bev
		if eff_d < 0.0005 + eff_spec {
			g_w := sdf_quat_rotate(dst.rot, g)
			p_w := dst.pos + sdf_quat_rotate(dst.rot, p - g * ((r_bev + d) * 0.5))
			n_w := -g_w if flip_normal else g_w
			_emit_contact(raw_out, a, b, p_w, n_w, -eff_d + 0.0005, eff_spec)
		}
	}

	r_bev := cd.cube_bevel
	for m := mask; m != 0; m &= m - 1 {
		i := int(intrinsics.count_trailing_zeros(m))
		sub := &cd.subs[i]
		he := sub.shape.half_extents
		core := [3]f32{max(he.x - r_bev, f32(1e-4)), max(he.y - r_bev, f32(1e-4)), max(he.z - r_bev, f32(1e-4))}
		c_dst := rel_pos + ux * sub.local_pos.x + uy * sub.local_pos.y + uz * sub.local_pos.z

		rx := ux * core.x
		ry := uy * core.y
		rz := uz * core.z
		pts: [8][3]f32
		for c, ci in corners {
			p := c_dst + rx * c.x + ry * c.y + rz * c.z
			pts[ci] = p
			emit_ca_pt(p, r_bev, dst, a, b, flip_normal, is_plane, eff_spec, raw_out)
		}
		if !is_plane {
			for e in edges {
				mid := (pts[e[0]] + pts[e[1]]) * 0.5
				emit_ca_pt(mid, r_bev, dst, a, b, flip_normal, false, eff_spec, raw_out)
			}
		}
	}
}

@(private = "file")
_make_sub_body :: #force_inline proc(parent: ^SDF_Body, sub: ^SDF_Sub_Shape) -> SDF_Body {
	sb := parent^
	sb.pos = parent.pos + sdf_quat_rotate(parent.rot, sub.local_pos)
	sb.rot = linalg.normalize(parent.rot * sub.local_rot)
	sb.shape = sub.shape
	sb.is_trigger = parent.is_trigger || sub.is_trigger
	sdf_update_body_world_aabb(&sb)
	return sb
}

@(private = "file", optimization_mode = "favor_size")
_collide_compound_raw :: proc(
	a, b:           ^SDF_Body,
	margin:         f32,
	spec_margin:    f32,
	allow_inner_mt: bool,
	raw_out:        ^[dynamic]SDF_Contact,
) #no_bounds_check {
	a_ca := a.shape.kind == .Compound && a.shape.compound != nil && a.shape.compound.is_cube_array
	b_ca := b.shape.kind == .Compound && b.shape.compound != nil && b.shape.compound.is_cube_array
	eff_m := margin + spec_margin

	// 1. Cube_Array vs Cube_Array: Jolt StaticCompound 8-wide AVX2 bitmask prune -> direct analytical OBB SAT!
	if a_ca && b_ca {
		ca := a.shape.compound
		cb := b.shape.compound
		rel_rot_ab := conj(b.rot) * a.rot
		rel_pos_ab := sdf_quat_inv_rotate(b.rot, a.pos - b.pos)
		rm_ab := linalg.matrix3_from_quaternion(rel_rot_ab)
		ux := [3]f32{rm_ab[0, 0], rm_ab[1, 0], rm_ab[2, 0]}
		uy := [3]f32{rm_ab[0, 1], rm_ab[1, 1], rm_ab[2, 1]}
		uz := [3]f32{rm_ab[0, 2], rm_ab[1, 2], rm_ab[2, 2]}

		b_min := b.shape.local_aabb_min - [3]f32{eff_m, eff_m, eff_m}
		b_max := b.shape.local_aabb_max + [3]f32{eff_m, eff_m, eff_m}
		mask_a := _cube_array_overlap_mask8(ca, rel_pos_ab, ux, uy, uz, b_min, b_max)
		if mask_a == 0 do return

		rel_pos_ba := sdf_quat_inv_rotate(a.rot, b.pos - a.pos)
		bx_a := [3]f32{rm_ab[0, 0], rm_ab[0, 1], rm_ab[0, 2]}
		by_a := [3]f32{rm_ab[1, 0], rm_ab[1, 1], rm_ab[1, 2]}
		bz_a := [3]f32{rm_ab[2, 0], rm_ab[2, 1], rm_ab[2, 2]}
		a_min := a.shape.local_aabb_min - [3]f32{eff_m, eff_m, eff_m}
		a_max := a.shape.local_aabb_max + [3]f32{eff_m, eff_m, eff_m}
		mask_b := _cube_array_overlap_mask8(cb, rel_pos_ba, bx_a, by_a, bz_a, a_min, a_max)
		if mask_b == 0 do return

		for ma := mask_a; ma != 0; ma &= ma - 1 {
			ia := int(intrinsics.count_trailing_zeros(ma))
			sub_a := &ca.subs[ia]
			ha := sub_a.shape.half_extents
			ca_in_b := rel_pos_ab + ux * sub_a.local_pos.x + uy * sub_a.local_pos.y + uz * sub_a.local_pos.z
			exa := abs(ux.x) * ha.x + abs(uy.x) * ha.y + abs(uz.x) * ha.z + eff_m
			eya := abs(ux.y) * ha.x + abs(uy.y) * ha.y + abs(uz.y) * ha.z + eff_m
			eza := abs(ux.z) * ha.x + abs(uy.z) * ha.y + abs(uz.z) * ha.z + eff_m

			cmp_b := simd.lanes_ge(cb.cube_cx + cb.cube_raw_hx, simd.f32x8(ca_in_b.x - exa)) &
			         simd.lanes_le(cb.cube_cx - cb.cube_raw_hx, simd.f32x8(ca_in_b.x + exa)) &
			         simd.lanes_ge(cb.cube_cy + cb.cube_raw_hy, simd.f32x8(ca_in_b.y - eya)) &
			         simd.lanes_le(cb.cube_cy - cb.cube_raw_hy, simd.f32x8(ca_in_b.y + eya)) &
			         simd.lanes_ge(cb.cube_cz + cb.cube_raw_hz, simd.f32x8(ca_in_b.z - eza)) &
			         simd.lanes_le(cb.cube_cz - cb.cube_raw_hz, simd.f32x8(ca_in_b.z + eza))
			pair_mb := u32(transmute(u8)simd.extract_msbs(cmp_b)) & mask_b
			if pair_mb == 0 do continue

			ba_sub := _make_ca_sub_box_body(a, sub_a)
			for mb := pair_mb; mb != 0; mb &= mb - 1 {
				ib := int(intrinsics.count_trailing_zeros(mb))
				sub_b := &cb.subs[ib]
				bb_sub := _make_ca_sub_box_body(b, sub_b)
				prev_n := len(raw_out)
				_collide_box_box(&ba_sub, &bb_sub, raw_out, spec_margin)
				for k in prev_n ..< len(raw_out) {
					raw_out[k].local_a += sub_a.local_pos
					raw_out[k].local_b += sub_b.local_pos
				}
			}
		}
		return
	}

	// 2. Cube_Array vs Analytic Primitive/Convex (`.Box`, `.Plane`, `.CSG_Convex`, `.Sphere`):
	if a_ca && b.shape.kind != .Compound {
		bk := b.shape.kind
		if !sdf_shape_has_warps(&b.shape) && (bk == .Box || bk == .Plane || bk == .CSG_Convex || bk == .Sphere) {
			ca := a.shape.compound
			mask := u32(ca.valid_mask)
			if bk != .Plane {
				rel_rot := conj(b.rot) * a.rot
				rel_pos := sdf_quat_inv_rotate(b.rot, a.pos - b.pos)
				rm := linalg.matrix3_from_quaternion(rel_rot)
				ux := [3]f32{rm[0, 0], rm[1, 0], rm[2, 0]}
				uy := [3]f32{rm[0, 1], rm[1, 1], rm[2, 1]}
				uz := [3]f32{rm[0, 2], rm[1, 2], rm[2, 2]}
				b_min := b.shape.local_aabb_min - [3]f32{eff_m, eff_m, eff_m}
				b_max := b.shape.local_aabb_max + [3]f32{eff_m, eff_m, eff_m}
				mask = _cube_array_overlap_mask8(ca, rel_pos, ux, uy, uz, b_min, b_max)
			}
			if mask == 0 do return
			all_analytic := true
			for m := mask; m != 0; m &= m - 1 {
				ia := int(intrinsics.count_trailing_zeros(m))
				sub_a := &ca.subs[ia]
				ba_sub := _make_ca_sub_box_body(a, sub_a)
				prev_n := len(raw_out)
				if !_try_analytic_pair(&ba_sub, b, margin, raw_out, spec_margin) {
					all_analytic = false
					break
				}
				for k in prev_n ..< len(raw_out) {
					raw_out[k].local_a += sub_a.local_pos
				}
			}
			if all_analytic do return
			clear(raw_out)
		}
		_sample_cube_array_against_dst(a, b, a, b, false, margin, spec_margin, raw_out)
		if b.shape.kind != .Plane {
			_sample_shape_against_sdf(b, a, a, b, true, margin, raw_out, spec_margin, allow_inner_mt)
		}
		return
	}
	if b_ca && a.shape.kind != .Compound {
		ak := a.shape.kind
		if !sdf_shape_has_warps(&a.shape) && (ak == .Box || ak == .Plane || ak == .CSG_Convex || ak == .Sphere) {
			cb := b.shape.compound
			mask := u32(cb.valid_mask)
			if ak != .Plane {
				rel_rot := conj(a.rot) * b.rot
				rel_pos := sdf_quat_inv_rotate(a.rot, b.pos - a.pos)
				rm := linalg.matrix3_from_quaternion(rel_rot)
				ux := [3]f32{rm[0, 0], rm[1, 0], rm[2, 0]}
				uy := [3]f32{rm[0, 1], rm[1, 1], rm[2, 1]}
				uz := [3]f32{rm[0, 2], rm[1, 2], rm[2, 2]}
				a_min := a.shape.local_aabb_min - [3]f32{eff_m, eff_m, eff_m}
				a_max := a.shape.local_aabb_max + [3]f32{eff_m, eff_m, eff_m}
				mask = _cube_array_overlap_mask8(cb, rel_pos, ux, uy, uz, a_min, a_max)
			}
			if mask == 0 do return
			all_analytic := true
			for m := mask; m != 0; m &= m - 1 {
				ib := int(intrinsics.count_trailing_zeros(m))
				sub_b := &cb.subs[ib]
				bb_sub := _make_ca_sub_box_body(b, sub_b)
				prev_n := len(raw_out)
				if !_try_analytic_pair(a, &bb_sub, margin, raw_out, spec_margin) {
					all_analytic = false
					break
				}
				for k in prev_n ..< len(raw_out) {
					raw_out[k].local_b += sub_b.local_pos
				}
			}
			if all_analytic do return
			clear(raw_out)
		}
		if a.shape.kind != .Plane {
			_sample_shape_against_sdf(a, b, a, b, false, margin, raw_out, spec_margin, allow_inner_mt)
		}
		_sample_cube_array_against_dst(b, a, a, b, true, margin, spec_margin, raw_out)
		return
	}
	// Scratch contact arrays per sub-pair (use local dynamic buffer in temp_allocator so raw_out is never cleared!)
	sub_out := make([dynamic]SDF_Contact, 0, 16, context.temp_allocator)
	sub_raw := make([dynamic]SDF_Contact, 0, 32, context.temp_allocator)

	remap_and_append :: proc(dst_raw: ^[dynamic]SDF_Contact, src_list: []SDF_Contact, parent_a, parent_b: ^SDF_Body, trig_a, trig_b: bool) {
		is_sens := trig_a || trig_b || parent_a.is_trigger || parent_b.is_trigger
		t_is_b  := (trig_b || parent_b.is_trigger) && !(trig_a || parent_a.is_trigger)
		for &c in src_list {
			nc := c
			nc.body_a = parent_a.id
			nc.body_b = parent_b.id
			nc.local_a = sdf_quat_inv_rotate(parent_a.rot, nc.point_world - parent_a.pos)
			nc.local_b = sdf_quat_inv_rotate(parent_b.rot, nc.point_world - parent_b.pos)
			if is_sens {
				nc.is_sensor = true
				nc.trigger_is_b = t_is_b
			}
			append(dst_raw, nc)
		}
	}

	if a.shape.kind == .Compound && b.shape.kind == .Compound {
		if a.shape.compound == nil || b.shape.compound == nil do return
		for &sa in a.shape.compound.subs {
			ba_sub := _make_sub_body(a, &sa)
			if ba_sub.shape.kind != .Plane {
				if ba_sub.world_aabb_max.x + eff_m < b.world_aabb_min.x || ba_sub.world_aabb_min.x - eff_m > b.world_aabb_max.x ||
				   ba_sub.world_aabb_max.y + eff_m < b.world_aabb_min.y || ba_sub.world_aabb_min.y - eff_m > b.world_aabb_max.y ||
				   ba_sub.world_aabb_max.z + eff_m < b.world_aabb_min.z || ba_sub.world_aabb_min.z - eff_m > b.world_aabb_max.z {
					continue
				}
			}
			for &sb_entry in b.shape.compound.subs {
				if ba_sub.is_trigger && (b.is_trigger || sb_entry.is_trigger) do continue
				bb_sub := _make_sub_body(b, &sb_entry)
				clear(&sub_out)
				sdf_collide_pair(&ba_sub, &bb_sub, margin, 8, &sub_raw, &sub_out, spec_margin, allow_inner_mt)
				remap_and_append(raw_out, sub_out[:], a, b, sa.is_trigger, sb_entry.is_trigger)
			}
		}
		return
	}

	if a.shape.kind == .Compound {
		if a.shape.compound == nil do return
		for &sa in a.shape.compound.subs {
			if (a.is_trigger || sa.is_trigger) && b.is_trigger do continue
			ba_sub := _make_sub_body(a, &sa)
			clear(&sub_out)
			sdf_collide_pair(&ba_sub, b, margin, 8, &sub_raw, &sub_out, spec_margin, allow_inner_mt)
			remap_and_append(raw_out, sub_out[:], a, b, sa.is_trigger, false)
		}
		return
	}

	if b.shape.kind == .Compound {
		if b.shape.compound == nil do return
		for &sb_entry in b.shape.compound.subs {
			if a.is_trigger && (b.is_trigger || sb_entry.is_trigger) do continue
			bb_sub := _make_sub_body(b, &sb_entry)
			clear(&sub_out)
			sdf_collide_pair(a, &bb_sub, margin, 8, &sub_raw, &sub_out, spec_margin, allow_inner_mt)
			remap_and_append(raw_out, sub_out[:], a, b, false, sb_entry.is_trigger)
		}
	}
}

@(private = "file")
_sample_warped_compound_src :: proc(
	src, dst:    ^SDF_Body,
	a, b:        ^SDF_Body,
	flip_normal: bool,
	margin:      f32,
	spec_margin: f32,
	raw_out:     ^[dynamic]SDF_Contact,
) {
	if src.shape.compound == nil do return
	dst_kind := dst.shape.kind
	eff_spec := f32(0.0) if _is_concave_sdf_kind(dst_kind) else spec_margin
	dst_inv_rot := conj(dst.rot)
	is_plane := dst_kind == .Plane

	src_warped := sdf_shape_has_warps(&src.shape)

	test_pt := #force_inline proc(
		p_src_rest: [3]f32,
		src, dst, a, b: ^SDF_Body,
		dst_inv_rot: quaternion128,
		flip_normal, is_plane: bool,
		margin, eff_spec: f32,
		raw_out: ^[dynamic]SDF_Contact,
		r_expand: f32 = 0.0,
	) {
		p_w_src := sdf_warp_point_forward(&src.shape, p_src_rest)
		pw := src.pos + sdf_quat_rotate(src.rot, p_w_src)
		pad := margin + r_expand
		if !is_plane {
			if pw.x < dst.world_aabb_min.x - pad || pw.x > dst.world_aabb_max.x + pad ||
			   pw.y < dst.world_aabb_min.y - pad || pw.y > dst.world_aabb_max.y + pad ||
			   pw.z < dst.world_aabb_min.z - pad || pw.z > dst.world_aabb_max.z + pad {
				return
			}
		}
		p_dst := sdf_quat_rotate(dst_inv_rot, pw - dst.pos)
		d, g := sdf_eval_local(&dst.shape, p_dst)
		eff_d := d - r_expand
		if eff_d < eff_spec {
			g_w := sdf_quat_rotate(dst.rot, g)
			c_w := dst.pos + sdf_quat_rotate(dst.rot, p_dst - g * ((r_expand + d) * 0.5))
			n_w := -g_w if flip_normal else g_w
			_emit_contact(raw_out, a, b, c_w, n_w, -eff_d, eff_spec)
		}
	}

	RING8_COS := [8]f32{1.0, 0.70710678, 0.0, -0.70710678, -1.0, -0.70710678, 0.0, 0.70710678}
	RING8_SIN := [8]f32{0.0, 0.70710678, 1.0,  0.70710678,  0.0, -0.70710678, -1.0, -0.70710678}
	SPHERE_DIRS14 := [14][3]f32{
		{ 1, 0, 0}, {-1, 0, 0}, {0,  1, 0}, {0, -1, 0}, {0, 0,  1}, {0, 0, -1},
		{ 0.57735027,  0.57735027,  0.57735027}, {-0.57735027,  0.57735027,  0.57735027},
		{ 0.57735027, -0.57735027,  0.57735027}, {-0.57735027, -0.57735027,  0.57735027},
		{ 0.57735027,  0.57735027, -0.57735027}, {-0.57735027,  0.57735027, -0.57735027},
		{ 0.57735027, -0.57735027, -0.57735027}, {-0.57735027, -0.57735027, -0.57735027},
	}

	for &sub in src.shape.compound.subs {
		if sub.is_trigger {
			before_n := len(raw_out^)
			#partial switch sub.shape.kind {
			case .Box:
				he := sub.shape.half_extents
				for c in _BOX_CORNERS {
					test_pt(sub.local_pos + sdf_quat_rotate(sub.local_rot, c * he), src, dst, a, b, dst_inv_rot, flip_normal, is_plane, margin, 0.0, raw_out)
				}
			case .Sphere:
				r := sub.shape.radius
				if !src_warped {
					test_pt(sub.local_pos, src, dst, a, b, dst_inv_rot, flip_normal, is_plane, margin, 0.0, raw_out, r)
				} else {
					test_pt(sub.local_pos, src, dst, a, b, dst_inv_rot, flip_normal, is_plane, margin, 0.0, raw_out)
					for dir in SPHERE_DIRS14 {
						test_pt(sub.local_pos + sdf_quat_rotate(sub.local_rot, dir * r), src, dst, a, b, dst_inv_rot, flip_normal, is_plane, margin, 0.0, raw_out)
					}
				}
			case .Capsule:
				r := sub.shape.radius
				hh := sub.shape.half_height
				spine3 := [3]f32{-hh, 0.0, hh}
				if !src_warped {
					for sy in spine3 {
						test_pt(sub.local_pos + sdf_quat_rotate(sub.local_rot, {0, sy, 0}), src, dst, a, b, dst_inv_rot, flip_normal, is_plane, margin, 0.0, raw_out, r)
					}
				} else {
					test_pt(sub.local_pos + sdf_quat_rotate(sub.local_rot, {0, -(hh + r), 0}), src, dst, a, b, dst_inv_rot, flip_normal, is_plane, margin, 0.0, raw_out)
					test_pt(sub.local_pos + sdf_quat_rotate(sub.local_rot, {0,  (hh + r), 0}), src, dst, a, b, dst_inv_rot, flip_normal, is_plane, margin, 0.0, raw_out)
					for ri in 0 ..< 8 {
						rx, rz := RING8_COS[ri] * r, RING8_SIN[ri] * r
						for sy in spine3 {
							test_pt(sub.local_pos + sdf_quat_rotate(sub.local_rot, {rx, sy, rz}), src, dst, a, b, dst_inv_rot, flip_normal, is_plane, margin, 0.0, raw_out)
						}
					}
				}
			case .Cylinder:
				r := sub.shape.radius
				hh := sub.shape.half_height
				test_pt(sub.local_pos + sdf_quat_rotate(sub.local_rot, {0, -hh, 0}), src, dst, a, b, dst_inv_rot, flip_normal, is_plane, margin, 0.0, raw_out)
				test_pt(sub.local_pos + sdf_quat_rotate(sub.local_rot, {0,  hh, 0}), src, dst, a, b, dst_inv_rot, flip_normal, is_plane, margin, 0.0, raw_out)
				for ri in 0 ..< 8 {
					rx, rz := RING8_COS[ri] * r, RING8_SIN[ri] * r
					test_pt(sub.local_pos + sdf_quat_rotate(sub.local_rot, {rx, -hh, rz}), src, dst, a, b, dst_inv_rot, flip_normal, is_plane, margin, 0.0, raw_out)
					test_pt(sub.local_pos + sdf_quat_rotate(sub.local_rot, {rx,  hh, rz}), src, dst, a, b, dst_inv_rot, flip_normal, is_plane, margin, 0.0, raw_out)
				}
			case .CSG_Convex:
				if cp := sub.shape.convex; cp != nil {
					for v in cp.verts {
						test_pt(sub.local_pos + sdf_quat_rotate(sub.local_rot, v), src, dst, a, b, dst_inv_rot, flip_normal, is_plane, margin, 0.0, raw_out)
					}
				}
			}
			for ci in before_n ..< len(raw_out^) {
				raw_out^[ci].is_sensor = true
				raw_out^[ci].trigger_is_b = (src == b)
			}
			continue
		}
		#partial switch sub.shape.kind {
		case .Box:
			he := sub.shape.half_extents
			corners := _BOX_CORNERS
			for c in corners {
				p_rest := sub.local_pos + sdf_quat_rotate(sub.local_rot, c * he)
				test_pt(p_rest, src, dst, a, b, dst_inv_rot, flip_normal, is_plane, margin, eff_spec, raw_out)
			}
			for e in _BOX_EDGES {
				p0 := sub.local_pos + sdf_quat_rotate(sub.local_rot, corners[e[0]] * he)
				p1 := sub.local_pos + sdf_quat_rotate(sub.local_rot, corners[e[1]] * he)
				for k in 1 ..= 3 {
					test_pt(linalg.lerp(p0, p1, f32(k) * 0.25), src, dst, a, b, dst_inv_rot, flip_normal, is_plane, margin, eff_spec, raw_out)
				}
			}
		case .Sphere:
			r := sub.shape.radius
			if !src_warped {
				test_pt(sub.local_pos, src, dst, a, b, dst_inv_rot, flip_normal, is_plane, margin, eff_spec, raw_out, r)
			} else {
				test_pt(sub.local_pos, src, dst, a, b, dst_inv_rot, flip_normal, is_plane, margin, eff_spec, raw_out)
				for dir in SPHERE_DIRS14 {
					p_rest := sub.local_pos + sdf_quat_rotate(sub.local_rot, dir * r)
					test_pt(p_rest, src, dst, a, b, dst_inv_rot, flip_normal, is_plane, margin, eff_spec, raw_out)
				}
			}
		case .Capsule:
			r := sub.shape.radius
			hh := sub.shape.half_height
			if !src_warped {
				spine5 := [5]f32{-hh, -0.5 * hh, 0.0, 0.5 * hh, hh}
				for sy in spine5 {
					p_rest := sub.local_pos + sdf_quat_rotate(sub.local_rot, {0, sy, 0})
					test_pt(p_rest, src, dst, a, b, dst_inv_rot, flip_normal, is_plane, margin, eff_spec, raw_out, r)
				}
			} else {
				spine3 := [3]f32{-hh, 0.0, hh}
				test_pt(sub.local_pos + sdf_quat_rotate(sub.local_rot, {0, -(hh + r), 0}), src, dst, a, b, dst_inv_rot, flip_normal, is_plane, margin, eff_spec, raw_out)
				test_pt(sub.local_pos + sdf_quat_rotate(sub.local_rot, {0,  (hh + r), 0}), src, dst, a, b, dst_inv_rot, flip_normal, is_plane, margin, eff_spec, raw_out)
				cap_r := r * 0.70710678
				cap_y := hh + cap_r
				for ri in 0 ..< 8 {
					rx, rz := RING8_COS[ri] * r, RING8_SIN[ri] * r
					for sy in spine3 {
						test_pt(sub.local_pos + sdf_quat_rotate(sub.local_rot, {rx, sy, rz}), src, dst, a, b, dst_inv_rot, flip_normal, is_plane, margin, eff_spec, raw_out)
					}
					if (ri & 1) == 0 {
						cx, cz := RING8_COS[ri] * cap_r, RING8_SIN[ri] * cap_r
						test_pt(sub.local_pos + sdf_quat_rotate(sub.local_rot, {cx, -cap_y, cz}), src, dst, a, b, dst_inv_rot, flip_normal, is_plane, margin, eff_spec, raw_out)
						test_pt(sub.local_pos + sdf_quat_rotate(sub.local_rot, {cx,  cap_y, cz}), src, dst, a, b, dst_inv_rot, flip_normal, is_plane, margin, eff_spec, raw_out)
					}
				}
			}
		case .Cylinder:
			r := sub.shape.radius
			hh := sub.shape.half_height
			test_pt(sub.local_pos + sdf_quat_rotate(sub.local_rot, {0, -hh, 0}), src, dst, a, b, dst_inv_rot, flip_normal, is_plane, margin, eff_spec, raw_out)
			test_pt(sub.local_pos + sdf_quat_rotate(sub.local_rot, {0,  hh, 0}), src, dst, a, b, dst_inv_rot, flip_normal, is_plane, margin, eff_spec, raw_out)
			for ri in 0 ..< 8 {
				rx, rz := RING8_COS[ri] * r, RING8_SIN[ri] * r
				test_pt(sub.local_pos + sdf_quat_rotate(sub.local_rot, {rx, -hh, rz}), src, dst, a, b, dst_inv_rot, flip_normal, is_plane, margin, eff_spec, raw_out)
				test_pt(sub.local_pos + sdf_quat_rotate(sub.local_rot, {rx,  0.0, rz}), src, dst, a, b, dst_inv_rot, flip_normal, is_plane, margin, eff_spec, raw_out)
				test_pt(sub.local_pos + sdf_quat_rotate(sub.local_rot, {rx,  hh, rz}), src, dst, a, b, dst_inv_rot, flip_normal, is_plane, margin, eff_spec, raw_out)
			}
		case .CSG_Convex:
			if cp := sub.shape.convex; cp != nil {
				for v in cp.verts {
					p_rest := sub.local_pos + sdf_quat_rotate(sub.local_rot, v)
					test_pt(p_rest, src, dst, a, b, dst_inv_rot, flip_normal, is_plane, margin, eff_spec, raw_out)
				}
				for e in cp.edges {
					p0 := sub.local_pos + sdf_quat_rotate(sub.local_rot, cp.verts[e[0]])
					p1 := sub.local_pos + sdf_quat_rotate(sub.local_rot, cp.verts[e[1]])
					for k in 1 ..= 3 {
						test_pt(linalg.lerp(p0, p1, f32(k) * 0.25), src, dst, a, b, dst_inv_rot, flip_normal, is_plane, margin, eff_spec, raw_out)
					}
				}
			}
		}
	}
	_sample_src_warp_features(src, dst, a, b, flip_normal, margin, eff_spec, raw_out)
}

@(private = "file")
_collide_warped_compound_raw :: proc(
	a, b:           ^SDF_Body,
	margin:         f32,
	spec_margin:    f32,
	allow_inner_mt: bool,
	raw_out:        ^[dynamic]SDF_Contact,
) {
	if a.shape.kind == .Compound && b.shape.kind == .Compound {
		_sample_warped_compound_src(a, b, a, b, false, margin, spec_margin, raw_out)
		_sample_warped_compound_src(b, a, a, b, true, margin, spec_margin, raw_out)
		return
	}
	if a.shape.kind == .Compound {
		_sample_warped_compound_src(a, b, a, b, false, margin, spec_margin, raw_out)
		_sample_shape_against_sdf(b, a, a, b, true, margin, raw_out, spec_margin, allow_inner_mt)
		return
	}
	if b.shape.kind == .Compound {
		_sample_shape_against_sdf(a, b, a, b, false, margin, raw_out, spec_margin, allow_inner_mt)
		_sample_warped_compound_src(b, a, a, b, true, margin, spec_margin, raw_out)
	}
}

// Fast bounding-sphere distance check for keeping active pairs across substeps.
sdf_pair_is_near :: #force_inline proc(a, b: ^SDF_Body, pad: f32) -> bool {
	if a == nil || b == nil || !a.active || !b.active do return false
	ra, oka := _body_bound_radius(a)
	rb, okb := _body_bound_radius(b)
	if !oka || !okb do return true // Planes / concave volumes stay active if already overlapping AABB
	r_lim := ra + rb + pad
	return linalg.length2(a.pos - b.pos) <= r_lim * r_lim
}

// Collides body `a` and `b`, appending reduced contacts (normal B -> A) into `out`.
@(optimization_mode = "favor_size")
sdf_collide_pair :: proc(
	a, b:           ^SDF_Body,
	margin:         f32,
	max_contacts:   int,
	raw_scratch:    ^[dynamic]SDF_Contact,
	out:            ^[dynamic]SDF_Contact,
	spec_margin:    f32 = 0.0,
	allow_inner_mt: bool = false,
) -> int #no_bounds_check {
	if a == nil || b == nil || !a.active || !b.active do return 0
	if a.body_type == .Static && b.body_type == .Static do return 0
	eff_m := margin + spec_margin
	if a.world_aabb_max.x + eff_m < b.world_aabb_min.x || a.world_aabb_min.x - eff_m > b.world_aabb_max.x ||
	   a.world_aabb_max.y + eff_m < b.world_aabb_min.y || a.world_aabb_min.y - eff_m > b.world_aabb_max.y ||
	   a.world_aabb_max.z + eff_m < b.world_aabb_min.z || a.world_aabb_min.z - eff_m > b.world_aabb_max.z {
		return 0
	}
	if ra, oka := _body_bound_radius(a); oka {
		if rb, okb := _body_bound_radius(b); okb {
			r_lim := ra + rb + eff_m
			if linalg.length2(a.pos - b.pos) > r_lim * r_lim {
				return 0
			}
		}
	}
	a_warped := sdf_shape_has_warps(&a.shape)
	b_warped := sdf_shape_has_warps(&b.shape)
	any_warped := a_warped || b_warped
	if a.shape.kind == .Compound || b.shape.kind == .Compound {
		clear(raw_scratch)
		if any_warped {
			_collide_warped_compound_raw(a, b, margin, spec_margin, allow_inner_mt, raw_scratch)
		} else {
			_collide_compound_raw(a, b, margin, spec_margin, allow_inner_mt, raw_scratch)
		}
		raw_cnt := len(raw_scratch)
		if raw_cnt == 0 do return 0
		cap_c := max(max_contacts, 8) if any_warped else max_contacts
		has_solid := false
		has_sens := false
		best_sens_idx := -1
		best_sens_pen := f32(-1e30)
		for &rc, idx in raw_scratch {
			if rc.is_sensor {
				has_sens = true
				if rc.penetration > best_sens_pen {
					best_sens_pen = rc.penetration
					best_sens_idx = idx
				}
			} else {
				has_solid = true
			}
		}
		if has_solid && has_sens {
			// Mixed compound (solid + trigger subshapes): keep solid contacts for solver AND deepest sensor contact!
			solid_tmp := make([dynamic]SDF_Contact, 0, raw_cnt, context.temp_allocator)
			for &rc in raw_scratch {
				if !rc.is_sensor do append(&solid_tmp, rc)
			}
			sdf_reduce_contacts(solid_tmp[:], cap_c, out)
			if best_sens_idx >= 0 {
				append(out, raw_scratch[best_sens_idx])
			}
		} else {
			sdf_reduce_contacts(raw_scratch[:], cap_c, out)
		}
		return raw_cnt
	}
	if a.shape.kind == .CSG_Convex && b.shape.kind == .CSG_Convex && !any_warped {
		ca := a.shape.convex
		cb := b.shape.convex
		if ca != nil && cb != nil {
			diff := b.pos - a.pos
			d2 := linalg.length2(diff)
			if d2 > 1e-8 {
				dist := math.sqrt(d2)
				u := diff / dist
				ua := sdf_quat_inv_rotate(a.rot, u)
				ub := sdf_quat_inv_rotate(b.rot, -u)
				max_a := f32(-1e30)
				max_b := f32(-1e30)
				if len(ca.vert_x) > 0 && len(cb.vert_x) > 0 {
					uax, uay, uaz := simd.f32x8(ua.x), simd.f32x8(ua.y), simd.f32x8(ua.z)
					vma := simd.f32x8(-1e30)
					for ci in 0 ..< len(ca.vert_x) {
						vma = simd.max(vma, ca.vert_x[ci] * uax + ca.vert_y[ci] * uay + ca.vert_z[ci] * uaz)
					}
					max_a = simd.reduce_max(vma)
					ubx, uby, ubz := simd.f32x8(ub.x), simd.f32x8(ub.y), simd.f32x8(ub.z)
					vmb := simd.f32x8(-1e30)
					for ci in 0 ..< len(cb.vert_x) {
						vmb = simd.max(vmb, cb.vert_x[ci] * ubx + cb.vert_y[ci] * uby + cb.vert_z[ci] * ubz)
					}
					max_b = simd.reduce_max(vmb)
				} else {
					for v in ca.verts {
						p := linalg.dot(v, ua)
						if p > max_a do max_a = p
					}
					for v in cb.verts {
						p := linalg.dot(v, ub)
						if p > max_b do max_b = p
					}
				}
				if max_a + max_b + eff_m < dist {
					return 0
				}
			}
		}
	}

	clear(raw_scratch)
	if !_try_analytic_pair(a, b, margin, raw_scratch, spec_margin) {
		ka, kb := a.shape.kind, b.shape.kind
		if ka == .Plane {
			_sample_shape_against_sdf(b, a, a, b, true, margin, raw_scratch, spec_margin, allow_inner_mt)
		} else if kb == .Plane {
			_sample_shape_against_sdf(a, b, a, b, false, margin, raw_scratch, spec_margin, allow_inner_mt)
		} else {
			// Dual symmetric query so narrowphase contact generation never depends on body order (a, b) vs (b, a).
			_sample_shape_against_sdf(a, b, a, b, false, margin, raw_scratch, spec_margin, allow_inner_mt)
			_sample_shape_against_sdf(b, a, a, b, true, margin, raw_scratch, spec_margin, allow_inner_mt)
		}
	}

	raw_cnt := len(raw_scratch)
	if raw_cnt == 0 do return 0

	eff_cap := max_contacts
	if any_warped {
		eff_cap = max(max_contacts, 8)
	} else if _is_concave_sdf_kind(a.shape.kind) && _is_concave_sdf_kind(b.shape.kind) {
		eff_cap = max(max_contacts, 16)
	} else if a.shape.kind == .CSG_Convex && b.shape.kind == .CSG_Convex {
		eff_cap = min(max_contacts, 4)
	} else if !_is_concave_sdf_kind(a.shape.kind) && !_is_concave_sdf_kind(b.shape.kind) {
		eff_cap = min(max_contacts, 4)
	}
	sdf_reduce_contacts(raw_scratch[:], eff_cap, out)
	return raw_cnt
}
