package physics_sdf

// Exact and trilinear Signed Distance Field evaluators + analytic gradients.
//
// Every evaluator returns `(dist, grad)` where:
// - `dist < 0` inside solid, `dist > 0` outside air, `dist == 0` on the isosurface.
// - `grad` is a unit-length outward surface normal (points toward increasing distance).

import "base:intrinsics"
import "core:math"
import "core:math/linalg"
import "core:simd"

// Exact closest point on triangle `(a, b, c)` to point `p`.
sdf_closest_point_on_triangle :: proc(p, a, b, c: [3]f32) -> [3]f32 {
	ab := b - a
	ac := c - a
	ap := p - a

	d1 := linalg.dot(ab, ap)
	d2 := linalg.dot(ac, ap)
	if d1 <= 0 && d2 <= 0 do return a

	bp := p - b
	d3 := linalg.dot(ab, bp)
	d4 := linalg.dot(ac, bp)
	if d3 >= 0 && d4 <= d3 do return b

	vc := d1 * d4 - d3 * d2
	if vc <= 0 && d1 >= 0 && d3 <= 0 {
		v := d1 / (d1 - d3)
		return a + ab * v
	}

	cp := p - c
	d5 := linalg.dot(ab, cp)
	d6 := linalg.dot(ac, cp)
	if d6 >= 0 && d5 <= d6 do return c

	vb := d5 * d2 - d1 * d6
	if vb <= 0 && d2 >= 0 && d6 <= 0 {
		w := d2 / (d2 - d6)
		return a + ac * w
	}

	va := d3 * d6 - d5 * d4
	if va <= 0 && (d4 - d3) >= 0 && (d5 - d6) >= 0 {
		w := (d4 - d3) / ((d4 - d3) + (d5 - d6))
		return b + (c - b) * w
	}

	denom := 1.0 / (va + vb + vc)
	v := vb * denom
	w := vc * denom
	return a + ab * v + ac * w
}

@(optimization_mode = "favor_size")
sdf_eval_box :: proc(p, he: [3]f32) -> (dist: f32, grad: [3]f32) #no_bounds_check {
	q := [3]f32{abs(p.x) - he.x, abs(p.y) - he.y, abs(p.z) - he.z}
	sx := f32(-1.0) if p.x < 0 else f32(1.0)
	sy := f32(-1.0) if p.y < 0 else f32(1.0)
	sz := f32(-1.0) if p.z < 0 else f32(1.0)

	out_v := [3]f32{max(q.x, 0.0), max(q.y, 0.0), max(q.z, 0.0)}
	out_len2 := linalg.length2(out_v)
	if out_len2 > 1e-12 {
		out_len := math.sqrt(out_len2)
		inv := 1.0 / out_len
		return out_len, {out_v.x * sx * inv, out_v.y * sy * inv, out_v.z * sz * inv}
	}

	// Strictly inside or on boundary: pick axis closest to face (prefer Y on exact ties so stacked boxes don't shear sideways)
	if q.y >= q.x && q.y >= q.z {
		return q.y, {0, sy, 0}
	} else if q.x >= q.z {
		return q.x, {sx, 0, 0}
	}
	return q.z, {0, 0, sz}
}

sdf_eval_capsule :: proc(p: [3]f32, half_h, radius: f32) -> (dist: f32, grad: [3]f32) {
	cy := clamp(p.y, -half_h, half_h)
	diff := [3]f32{p.x, p.y - cy, p.z}
	len2 := linalg.length2(diff)
	if len2 < 1e-12 {
		return -radius, {1, 0, 0}
	}
	d := math.sqrt(len2)
	return d - radius, diff / d
}

sdf_eval_cylinder :: proc(p: [3]f32, half_h, radius: f32) -> (dist: f32, grad: [3]f32) {
	r2 := p.x * p.x + p.z * p.z
	r := math.sqrt(r2)
	dr := r - radius
	dy := abs(p.y) - half_h
	sy := f32(-1.0) if p.y < 0.0 else f32(1.0)

	if dr <= 0.0 && dy <= 0.0 {
		if dy >= dr {
			return dy, {0, sy, 0}
		}
		if r > 1e-6 {
			inv_r := 1.0 / r
			return dr, {p.x * inv_r, 0, p.z * inv_r}
		}
		return dr, {1, 0, 0}
	}

	out_r := max(dr, f32(0.0))
	out_y := max(dy, f32(0.0))
	d := math.sqrt(out_r * out_r + out_y * out_y)
	if d < 1e-12 {
		return 0.0, {0, sy, 0}
	}
	inv_d := 1.0 / d
	gx, gz := f32(0.0), f32(0.0)
	if out_r > 0.0 && r > 1e-6 {
		s := (out_r * inv_d) / r
		gx = p.x * s
		gz = p.z * s
	}
	gy := (out_y * inv_d) * sy
	return d, {gx, gy, gz}
}

@(optimization_mode = "favor_size")
sdf_eval_convex :: proc(cp: ^SDF_Convex_Proxy, p: [3]f32) -> (dist: f32, grad: [3]f32) #no_bounds_check {
	if cp == nil || len(cp.planes) == 0 do return 1e6, {0, 1, 0}
	max_d := f32(-1e30)
	best_n := [3]f32{0, 1, 0}
	for pl in cp.planes {
		d := pl.x * p.x + pl.y * p.y + pl.z * p.z - pl.w
		if d > max_d {
			max_d = d
			best_n = {pl.x, pl.y, pl.z}
		}
	}
	if max_d <= 0.0 || len(cp.tris) == 0 {
		return max_d, best_n
	}
	// Outside convex hull: exact Euclidean distance to closest triangle gives smooth ||grad|| == 1 at corners/edges.
	best_d2 := f32(1e30)
	best_cp := p
	for tri in cp.tris {
		a := cp.verts[tri[0]]
		b := cp.verts[tri[1]]
		c := cp.verts[tri[2]]
		q := sdf_closest_point_on_triangle(p, a, b, c)
		d2 := linalg.length2(p - q)
		if d2 < best_d2 {
			best_d2 = d2
			best_cp = q
		}
	}
	if best_d2 <= 1e-12 {
		return max_d, best_n
	}
	d := math.sqrt(best_d2)
	return d, (p - best_cp) / d
}

// Fast half-space inside check for convex hulls using AVX2 8-lane SIMD plane tests.
@(optimization_mode = "favor_size")
sdf_eval_convex_planes_inside :: #force_inline proc(cp: ^SDF_Convex_Proxy, p: [3]f32, max_d_limit: f32 = 0.0) -> (dist: f32, grad: [3]f32, inside: bool) #no_bounds_check {
	if cp == nil || len(cp.planes) == 0 do return 1e6, {0, 1, 0}, false
	if len(cp.plane_nx) > 0 {
		vpx := simd.f32x8(p.x)
		vpy := simd.f32x8(p.y)
		vpz := simd.f32x8(p.z)
		vlim := simd.f32x8(max_d_limit)
		best_max := f32(-1e30)
		best_ci := -1
		best_vec: simd.f32x8
		for ci in 0 ..< len(cp.plane_nx) {
			d := cp.plane_nx[ci] * vpx + cp.plane_ny[ci] * vpy + cp.plane_nz[ci] * vpz - cp.plane_w[ci]
			if simd.reduce_any(simd.lanes_ge(d, vlim)) {
				return max_d_limit, {0, 1, 0}, false
			}
			cmax := simd.reduce_max(d)
			if cmax > best_max {
				best_max = cmax
				best_ci = ci
				best_vec = d
			}
		}
		if best_ci >= 0 {
			msbs := transmute(u8)simd.extract_msbs(simd.lanes_eq(best_vec, simd.f32x8(best_max)))
			if msbs != 0 {
				pl_idx := best_ci * 8 + int(intrinsics.count_trailing_zeros(msbs))
				if pl_idx < len(cp.planes) {
					pl := cp.planes[pl_idx]
					return best_max, {pl.x, pl.y, pl.z}, true
				}
			}
		}
		return best_max, {0, 1, 0}, true
	}
	max_d := f32(-1e30)
	best_n := [3]f32{0, 1, 0}
	for pl in cp.planes {
		d := pl.x * p.x + pl.y * p.y + pl.z * p.z - pl.w
		if d >= max_d_limit do return d, {pl.x, pl.y, pl.z}, false
		if d > max_d {
			max_d = d
			best_n = {pl.x, pl.y, pl.z}
		}
	}
	return max_d, best_n, true
}

@(private = "file")
_trilinear_val_and_grad :: #force_inline proc(
	s000, s100, s010, s110, s001, s101, s011, s111: f32,
	fx, fy, fz: f32,
	inv_voxel_sz: f32,
) -> (val: f32, grad: [3]f32) {
	omx := 1.0 - fx
	omy := 1.0 - fy
	omz := 1.0 - fz

	c00 := s000 + (s100 - s000) * fx
	c10 := s010 + (s110 - s010) * fx
	c01 := s001 + (s101 - s001) * fx
	c11 := s011 + (s111 - s011) * fx
	c0  := c00  + (c10  - c00)  * fy
	c1  := c01  + (c11  - c01)  * fy
	val  = c0   + (c1   - c0)   * fz

	gx := ((s100 - s000) * omy * omz + (s110 - s010) * fy * omz +
	       (s101 - s001) * omy * fz  + (s111 - s011) * fy * fz) * inv_voxel_sz
	gy := ((s010 - s000) * omx * omz + (s110 - s100) * fx * omz +
	       (s011 - s001) * omx * fz  + (s111 - s101) * fx * fz) * inv_voxel_sz
	gz := ((s001 - s000) * omx * omy + (s101 - s100) * fx * omy +
	       (s011 - s010) * omx * fy  + (s111 - s110) * fx * fy) * inv_voxel_sz

	g := [3]f32{gx, gy, gz}
	g2 := linalg.length2(g)
	if g2 > 1e-10 {
		grad = g / math.sqrt(g2)
	} else {
		grad = {0, 1, 0}
	}
	return
}

// Evaluates a `SDF_Voxel_Grid_View` directly (zero copy!) with analytic trilinear gradient.
sdf_eval_voxel_grid :: proc(grid: SDF_Voxel_Grid_View, p: [3]f32) -> (dist: f32, grad: [3]f32) {
	if !sdf_voxel_view_valid(grid) do return 1e6, {0, 1, 0}
	vox_sz := grid.voxel_size^
	inv_vox := 1.0 / vox_sz
	max_coord := f32(SDF_VOXEL_RES)
	rel := (p - grid.origin^) * inv_vox

	// Outside grid bounds: clamp to boundary + add exact distance to box
	clamped := [3]f32{
		clamp(rel.x, 0.0, max_coord - 1e-4),
		clamp(rel.y, 0.0, max_coord - 1e-4),
		clamp(rel.z, 0.0, max_coord - 1e-4),
	}
	outside_v := (rel - clamped) * vox_sz
	out_len2 := linalg.length2(outside_v)

	ix := clamp(int(math.floor(clamped.x)), 0, SDF_VOXEL_RES - 1)
	iy := clamp(int(math.floor(clamped.y)), 0, SDF_VOXEL_RES - 1)
	iz := clamp(int(math.floor(clamped.z)), 0, SDF_VOXEL_RES - 1)
	fx := clamp(clamped.x - f32(ix), 0.0, 1.0)
	fy := clamp(clamped.y - f32(iy), 0.0, 1.0)
	fz := clamp(clamped.z - f32(iz), 0.0, 1.0)

	PTS :: SDF_VOXEL_PTS
	p00 := (iz * PTS + iy) * PTS + ix
	p10 := p00 + PTS
	p01 := p00 + PTS * PTS
	p11 := p01 + PTS

	scale := max(vox_sz * 2.5, 0.02) * (1.0 / 127.0)
	s000 := f32(grid.sdf[p00])     * scale
	s100 := f32(grid.sdf[p00 + 1]) * scale
	s010 := f32(grid.sdf[p10])     * scale
	s110 := f32(grid.sdf[p10 + 1]) * scale
	s001 := f32(grid.sdf[p01])     * scale
	s101 := f32(grid.sdf[p01 + 1]) * scale
	s011 := f32(grid.sdf[p11])     * scale
	s111 := f32(grid.sdf[p11 + 1]) * scale

	d, g := _trilinear_val_and_grad(s000, s100, s010, s110, s001, s101, s011, s111, fx, fy, fz, inv_vox)
	if out_len2 > 1e-10 {
		out_len := math.sqrt(out_len2)
		return max(d, 0.0) + out_len, outside_v / out_len
	}
	return d, g
}

// Fast distance-only trilinear evaluation of `SDF_Voxel_Grid_View` (zero gradient, zero sqrt inside interior).
sdf_eval_voxel_grid_dist_only :: #force_inline proc(grid: SDF_Voxel_Grid_View, p: [3]f32) -> f32 {
	if !sdf_voxel_view_valid(grid) do return 1e6
	vox_sz := grid.voxel_size^
	inv_vox := 1.0 / vox_sz
	max_coord := f32(SDF_VOXEL_RES)
	rel := (p - grid.origin^) * inv_vox
	clamped := [3]f32{
		clamp(rel.x, 0.0, max_coord - 1e-4),
		clamp(rel.y, 0.0, max_coord - 1e-4),
		clamp(rel.z, 0.0, max_coord - 1e-4),
	}
	out_v := (rel - clamped) * vox_sz
	out_len2 := linalg.length2(out_v)

	ix := clamp(int(math.floor(clamped.x)), 0, SDF_VOXEL_RES - 1)
	iy := clamp(int(math.floor(clamped.y)), 0, SDF_VOXEL_RES - 1)
	iz := clamp(int(math.floor(clamped.z)), 0, SDF_VOXEL_RES - 1)
	fx := clamp(clamped.x - f32(ix), 0.0, 1.0)
	fy := clamp(clamped.y - f32(iy), 0.0, 1.0)
	fz := clamp(clamped.z - f32(iz), 0.0, 1.0)

	PTS :: SDF_VOXEL_PTS
	p00 := (iz * PTS + iy) * PTS + ix
	p10 := p00 + PTS
	p01 := p00 + PTS * PTS
	p11 := p01 + PTS

	scale := max(vox_sz * 2.5, 0.02) * (1.0 / 127.0)
	s000 := f32(grid.sdf[p00])     * scale
	s100 := f32(grid.sdf[p00 + 1]) * scale
	s010 := f32(grid.sdf[p10])     * scale
	s110 := f32(grid.sdf[p10 + 1]) * scale
	s001 := f32(grid.sdf[p01])     * scale
	s101 := f32(grid.sdf[p01 + 1]) * scale
	s011 := f32(grid.sdf[p11])     * scale
	s111 := f32(grid.sdf[p11 + 1]) * scale

	c00 := s000 + (s100 - s000) * fx
	c10 := s010 + (s110 - s010) * fx
	c01 := s001 + (s101 - s001) * fx
	c11 := s011 + (s111 - s011) * fx
	c0  := c00  + (c10  - c00)  * fy
	c1  := c01  + (c11  - c01)  * fy
	d   := c0   + (c1   - c0)   * fz
	if out_len2 > 1e-10 {
		return max(d, 0.0) + math.sqrt(out_len2)
	}
	return d
}

// Evaluates `grid.cut_sdf` (> 0 = carved away air, < 0 = untouched) with analytic trilinear gradient.
// Uses 1-instruction `u64` brick bitmask reject when far from any cut.
sdf_eval_voxel_cut :: proc(grid: SDF_Voxel_Grid_View, p: [3]f32) -> (cut_dist: f32, cut_grad: [3]f32, active: bool) {
	if !sdf_voxel_view_valid(grid) || grid.has_cuts == nil || !grid.has_cuts^ || grid.cut_aabb_min == nil || grid.cut_aabb_max == nil || len(grid.cut_sdf) == 0 || len(grid.cut_bricks) == 0 {
		return -1e6, {0, 1, 0}, false
	}
	vox_sz := grid.voxel_size^
	pad := vox_sz * 1.5
	cmin := grid.cut_aabb_min^
	cmax := grid.cut_aabb_max^
	if p.x < cmin.x - pad || p.x > cmax.x + pad ||
	   p.y < cmin.y - pad || p.y > cmax.y + pad ||
	   p.z < cmin.z - pad || p.z > cmax.z + pad {
		return -1e6, {0, 1, 0}, false
	}
	inv_vox := 1.0 / vox_sz
	rel := (p - grid.origin^) * inv_vox
	if rel.x < 0.0 || rel.x >= f32(SDF_VOXEL_RES) ||
	   rel.y < 0.0 || rel.y >= f32(SDF_VOXEL_RES) ||
	   rel.z < 0.0 || rel.z >= f32(SDF_VOXEL_RES) {
		return -1e6, {0, 1, 0}, false
	}

	ix := clamp(int(math.floor(rel.x)), 0, SDF_VOXEL_RES - 1)
	iy := clamp(int(math.floor(rel.y)), 0, SDF_VOXEL_RES - 1)
	iz := clamp(int(math.floor(rel.z)), 0, SDF_VOXEL_RES - 1)

	bx, by, bz := ix >> 2, iy >> 2, iz >> 2
	b_idx := (bz * SDF_VOXEL_BRICK_DIM + by) * SDF_VOXEL_BRICK_DIM + bx
	bit_mask := u64(1) << (uint(iz & 3) << 4 | uint(iy & 3) << 2 | uint(ix & 3))
	if (grid.cut_bricks[b_idx] & bit_mask) == 0 {
		return -1e6, {0, 1, 0}, false
	}

	fx := rel.x - f32(ix)
	fy := rel.y - f32(iy)
	fz := rel.z - f32(iz)

	PTS :: SDF_VOXEL_PTS
	p00 := (iz * PTS + iy) * PTS + ix
	p10 := p00 + PTS
	p01 := p00 + PTS * PTS
	p11 := p01 + PTS

	scale := max(vox_sz * 2.5, 0.02) * (1.0 / 127.0)
	s000 := f32(grid.cut_sdf[p00])     * scale
	s100 := f32(grid.cut_sdf[p00 + 1]) * scale
	s010 := f32(grid.cut_sdf[p10])     * scale
	s110 := f32(grid.cut_sdf[p10 + 1]) * scale
	s001 := f32(grid.cut_sdf[p01])     * scale
	s101 := f32(grid.cut_sdf[p01 + 1]) * scale
	s011 := f32(grid.cut_sdf[p11])     * scale
	s111 := f32(grid.cut_sdf[p11 + 1]) * scale

	d, g := _trilinear_val_and_grad(s000, s100, s010, s110, s001, s101, s011, s111, fx, fy, fz, inv_vox)
	return d, g, true
}

// Evaluates sparse 64^3 `cut_sdf` (> 0 = carved away air, < 0 = untouched) with 1-cycle brick & cell bitmask reject.
sdf_eval_voxel64_cut :: proc(grid: SDF_Voxel_Grid64_View, p: [3]f32) -> (cut_dist: f32, cut_grad: [3]f32, active: bool) {
	if !sdf_voxel64_view_valid(grid) || grid.has_cuts == nil || !grid.has_cuts^ || grid.cut_aabb_min == nil || grid.cut_aabb_max == nil {
		return -1e6, {0, 1, 0}, false
	}
	vox_sz := grid.voxel_size^
	pad := vox_sz * 1.5
	cmin := grid.cut_aabb_min^
	cmax := grid.cut_aabb_max^
	if p.x < cmin.x - pad || p.x > cmax.x + pad ||
	   p.y < cmin.y - pad || p.y > cmax.y + pad ||
	   p.z < cmin.z - pad || p.z > cmax.z + pad {
		return -1e6, {0, 1, 0}, false
	}
	inv_vox := 1.0 / vox_sz
	rel := (p - grid.origin^) * inv_vox
	if rel.x < 0.0 || rel.x >= f32(SDF_VOXEL64_RES) ||
	   rel.y < 0.0 || rel.y >= f32(SDF_VOXEL64_RES) ||
	   rel.z < 0.0 || rel.z >= f32(SDF_VOXEL64_RES) {
		return -1e6, {0, 1, 0}, false
	}

	ix := clamp(int(math.floor(rel.x)), 0, SDF_VOXEL64_RES - 1)
	iy := clamp(int(math.floor(rel.y)), 0, SDF_VOXEL64_RES - 1)
	iz := clamp(int(math.floor(rel.z)), 0, SDF_VOXEL64_RES - 1)

	bx, by, bz := ix >> 3, iy >> 3, iz >> 3
	bi := (bz * SDF_VOXEL64_BRICK_DIM + by) * SDF_VOXEL64_BRICK_DIM + bx
	if (grid.cut_brick_mask[bi >> 6] & (u64(1) << uint(bi & 63))) == 0 {
		return -1e6, {0, 1, 0}, false
	}
	cm := grid.cut_mask_ptrs[bi]
	sdf_ptr := grid.cut_sdf_ptrs[bi]
	if cm == nil || sdf_ptr == nil {
		return -1e6, {0, 1, 0}, false
	}

	lx := ix & 7
	ly := iy & 7
	lz := iz & 7
	if (cm[lz] & (u64(1) << uint((ly << 3) | lx))) == 0 {
		return -1e6, {0, 1, 0}, false
	}

	fx := rel.x - f32(ix)
	fy := rel.y - f32(iy)
	fz := rel.z - f32(iz)

	PTS :: SDF_VOXEL64_BRICK_PTS
	p00 := (lz * PTS + ly) * PTS + lx
	p10 := p00 + PTS
	p01 := p00 + PTS * PTS
	p11 := p01 + PTS

	scale := max(vox_sz * 2.5, 0.02) * (1.0 / 127.0)
	s000 := f32(sdf_ptr[p00])     * scale
	s100 := f32(sdf_ptr[p00 + 1]) * scale
	s010 := f32(sdf_ptr[p10])     * scale
	s110 := f32(sdf_ptr[p10 + 1]) * scale
	s001 := f32(sdf_ptr[p01])     * scale
	s101 := f32(sdf_ptr[p01 + 1]) * scale
	s011 := f32(sdf_ptr[p11])     * scale
	s111 := f32(sdf_ptr[p11 + 1]) * scale

	d, g := _trilinear_val_and_grad(s000, s100, s010, s110, s001, s101, s011, s111, fx, fy, fz, inv_vox)
	return d, g, true
}

// Evaluates zero-copy sparse 64^3 `.fcsg` solid `SDF_Voxel_Grid64_View` with 1-cycle air/solid brick sentinels.
sdf_eval_voxel_grid64 :: proc(grid: SDF_Voxel_Grid64_View, p: [3]f32) -> (dist: f32, grad: [3]f32) {
	if !sdf_voxel64_solid_view_valid(grid) do return 1e6, {0, 1, 0}
	vox_sz := grid.voxel_size^
	inv_vox := 1.0 / vox_sz
	max_coord := f32(SDF_VOXEL64_RES)
	rel := (p - grid.origin^) * inv_vox

	clamped := [3]f32{
		clamp(rel.x, 0.0, max_coord - 1e-4),
		clamp(rel.y, 0.0, max_coord - 1e-4),
		clamp(rel.z, 0.0, max_coord - 1e-4),
	}
	out_v := (rel - clamped) * vox_sz
	out_len2 := linalg.length2(out_v)

	ix := clamp(int(math.floor(clamped.x)), 0, SDF_VOXEL64_RES - 1)
	iy := clamp(int(math.floor(clamped.y)), 0, SDF_VOXEL64_RES - 1)
	iz := clamp(int(math.floor(clamped.z)), 0, SDF_VOXEL64_RES - 1)
	bx, by, bz := ix >> 3, iy >> 3, iz >> 3
	bi := (bz * SDF_VOXEL64_BRICK_DIM + by) * SDF_VOXEL64_BRICK_DIM + bx
	slot := grid.brick_map[bi]
	band := max(vox_sz * 2.5, 0.02)

	if slot == -1 { // CSG64_BRICK_AIR
		if out_len2 > 1e-10 {
			ol := math.sqrt(out_len2)
			return band + ol, out_v / ol
		}
		// Point gradient away from grid center so outer sphere-traces & probes push outward cleanly
		half_c := grid.origin^ + [3]f32{max_coord * 0.5, max_coord * 0.5, max_coord * 0.5} * vox_sz
		dir_out := linalg.normalize0(p - half_c)
		if linalg.length2(dir_out) < 0.25 do dir_out = {0, 1, 0}
		return band, dir_out
	}
	if slot == -2 { // CSG64_BRICK_SOLID
		half_c := grid.origin^ + [3]f32{max_coord * 0.5, max_coord * 0.5, max_coord * 0.5} * vox_sz
		dir_out := linalg.normalize0(p - half_c)
		if linalg.length2(dir_out) < 0.25 do dir_out = {0, 1, 0}
		return -band, dir_out
	}

	sdf_ptr := grid.sdf_ptrs[bi]
	if sdf_ptr == nil {
		return band, {0, 1, 0}
	}

	lx, ly, lz := ix & 7, iy & 7, iz & 7
	fx := clamp(clamped.x - f32(ix), 0.0, 1.0)
	fy := clamp(clamped.y - f32(iy), 0.0, 1.0)
	fz := clamp(clamped.z - f32(iz), 0.0, 1.0)

	PTS :: SDF_VOXEL64_BRICK_PTS
	p00 := (lz * PTS + ly) * PTS + lx
	p10 := p00 + PTS
	p01 := p00 + PTS * PTS
	p11 := p01 + PTS

	scale := band * (1.0 / 127.0)
	s000 := f32(sdf_ptr[p00])     * scale
	s100 := f32(sdf_ptr[p00 + 1]) * scale
	s010 := f32(sdf_ptr[p10])     * scale
	s110 := f32(sdf_ptr[p10 + 1]) * scale
	s001 := f32(sdf_ptr[p01])     * scale
	s101 := f32(sdf_ptr[p01 + 1]) * scale
	s011 := f32(sdf_ptr[p11])     * scale
	s111 := f32(sdf_ptr[p11 + 1]) * scale

	d, g := _trilinear_val_and_grad(s000, s100, s010, s110, s001, s101, s011, s111, fx, fy, fz, inv_vox)
	if out_len2 > 1e-10 {
		ol := math.sqrt(out_len2)
		return max(d, 0.0) + ol, out_v / ol
	}
	return d, g
}

// Evaluates coarse brick-corner SDF when query falls outside active narrow-band bricks.
@(private = "file")
_eval_coarse_brickmap :: proc(bm: ^SDF_Brickmap, rel_brick: [3]f32) -> (dist: f32, grad: [3]f32) {
	bx_n := int(bm.grid_bricks.x)
	by_n := int(bm.grid_bricks.y)
	bz_n := int(bm.grid_bricks.z)
	if len(bm.coarse_sdf) == 0 || bx_n <= 0 || by_n <= 0 || bz_n <= 0 {
		return bm.narrow_band, {0, 1, 0}
	}
	cx := clamp(int(math.floor(rel_brick.x)), 0, bx_n - 1)
	cy := clamp(int(math.floor(rel_brick.y)), 0, by_n - 1)
	cz := clamp(int(math.floor(rel_brick.z)), 0, bz_n - 1)
	fx := clamp(rel_brick.x - f32(cx), 0.0, 1.0)
	fy := clamp(rel_brick.y - f32(cy), 0.0, 1.0)
	fz := clamp(rel_brick.z - f32(cz), 0.0, 1.0)

	px_n := bx_n + 1
	py_n := by_n + 1
	p00 := (cz * py_n + cy) * px_n + cx
	p10 := p00 + px_n
	p01 := p00 + px_n * py_n
	p11 := p01 + px_n

	inv_brick_size := bm.inv_voxel_size / f32(SDF_BRICK_DIM)
	return _trilinear_val_and_grad(
		bm.coarse_sdf[p00],     bm.coarse_sdf[p00 + 1],
		bm.coarse_sdf[p10],     bm.coarse_sdf[p10 + 1],
		bm.coarse_sdf[p01],     bm.coarse_sdf[p01 + 1],
		bm.coarse_sdf[p11],     bm.coarse_sdf[p11 + 1],
		fx, fy, fz, inv_brick_size,
	)
}

// Evaluates a Sparse Narrow-Band SDF Brickmap with analytic trilinear gradient (zero neighbor brick fetches!).
sdf_eval_brickmap :: proc(bm: ^SDF_Brickmap, p: [3]f32) -> (dist: f32, grad: [3]f32) {
	if bm == nil || bm.voxel_size <= 1e-6 do return 1e6, {0, 1, 0}

	vox_sz := bm.voxel_size
	inv_vox := bm.inv_voxel_size
	max_vox := [3]f32{
		f32(bm.grid_bricks.x * SDF_BRICK_DIM) - 1e-4,
		f32(bm.grid_bricks.y * SDF_BRICK_DIM) - 1e-4,
		f32(bm.grid_bricks.z * SDF_BRICK_DIM) - 1e-4,
	}
	rel := (p - bm.origin) * inv_vox
	clamped := [3]f32{
		clamp(rel.x, 0.0, max_vox.x),
		clamp(rel.y, 0.0, max_vox.y),
		clamp(rel.z, 0.0, max_vox.z),
	}
	out_v := (rel - clamped) * vox_sz
	out_len2 := linalg.length2(out_v)

	gx := clamp(int(math.floor(clamped.x)), 0, int(bm.grid_bricks.x * SDF_BRICK_DIM) - 1)
	gy := clamp(int(math.floor(clamped.y)), 0, int(bm.grid_bricks.y * SDF_BRICK_DIM) - 1)
	gz := clamp(int(math.floor(clamped.z)), 0, int(bm.grid_bricks.z * SDF_BRICK_DIM) - 1)

	bx := gx / SDF_BRICK_DIM
	by := gy / SDF_BRICK_DIM
	bz := gz / SDF_BRICK_DIM
	b_flat := (bz * int(bm.grid_bricks.y) + by) * int(bm.grid_bricks.x) + bx
	brick_id := bm.brick_indices[b_flat]

	d: f32
	g: [3]f32
	if brick_id >= 0 {
		lx := gx - bx * SDF_BRICK_DIM
		ly := gy - by * SDF_BRICK_DIM
		lz := gz - bz * SDF_BRICK_DIM
		fx := clamp(clamped.x - f32(gx), 0.0, 1.0)
		fy := clamp(clamped.y - f32(gy), 0.0, 1.0)
		fz := clamp(clamped.z - f32(gz), 0.0, 1.0)

		samples := &bm.bricks[brick_id].samples
		p00 := (lz * SDF_BRICK_PTS + ly) * SDF_BRICK_PTS + lx
		p10 := p00 + SDF_BRICK_PTS
		p01 := p00 + SDF_BRICK_PTS * SDF_BRICK_PTS
		p11 := p01 + SDF_BRICK_PTS

		d, g = _trilinear_val_and_grad(
			samples[p00],     samples[p00 + 1],
			samples[p10],     samples[p10 + 1],
			samples[p01],     samples[p01 + 1],
			samples[p11],     samples[p11 + 1],
			fx, fy, fz, inv_vox,
		)
	} else {
		rel_b := clamped * (1.0 / f32(SDF_BRICK_DIM))
		d, g = _eval_coarse_brickmap(bm, rel_b)
		if brick_id == SDF_BRICK_EMPTY_AIR && d < 0.05 * bm.narrow_band {
			d = 0.05 * bm.narrow_band
		} else if brick_id == SDF_BRICK_SOLID_INNER && d > -0.05 * bm.narrow_band {
			d = -0.05 * bm.narrow_band
		}
	}

	if out_len2 > 1e-10 {
		out_len := math.sqrt(out_len2)
		return max(d, 0.0) + out_len, out_v / out_len
	}
	return d, g
}

sdf_eval_faker_mesh_cut_only :: #force_inline proc(fm: ^SDF_Faker_Mesh_Data, p: [3]f32) -> (d_cut: f32, g_cut: [3]f32, has_cut: bool) {
	d_cut = -1e30
	g_cut = {0, 1, 0}
	if fm == nil do return
	p_cut := p + fm.cut_offset
	if fm.cut_grid.has_cuts != nil && fm.cut_grid.has_cuts^ {
		if cg_d, cg_g, cg_ok := sdf_eval_voxel_cut(fm.cut_grid, p_cut); cg_ok {
			d_cut = cg_d
			g_cut = cg_g
			has_cut = true
		}
	}
	if fm.cut_grid64.has_cuts != nil && fm.cut_grid64.has_cuts^ {
		if cg_d, cg_g, cg_ok := sdf_eval_voxel64_cut(fm.cut_grid64, p_cut); cg_ok && cg_d > d_cut {
			d_cut = cg_d
			g_cut = cg_g
			has_cut = true
		}
	}
	for pl in fm.cut_planes {
		dp := pl.x * p.x + pl.y * p.y + pl.z * p.z - pl.w
		if dp > d_cut {
			d_cut = dp
			g_cut = {pl.x, pl.y, pl.z}
			has_cut = true
		}
	}
	return
}

// Evaluates Faker Mesh (`mesh_sdf - cut_sdf / cut_planes`) with branch-selected exact gradient
// to eliminate non-Euclidean CSG seam ridge artifacts.
sdf_eval_faker_mesh :: proc(fm: ^SDF_Faker_Mesh_Data, p: [3]f32) -> (dist: f32, grad: [3]f32) {
	if fm == nil || fm.mesh_sdf == nil do return 1e6, {0, 1, 0}

	pm := sdf_quat_inv_rotate(fm.mesh_rot, p - fm.mesh_offset) * fm.mesh_inv_scale
	d_mesh, g_mesh_local := sdf_eval_brickmap(fm.mesh_sdf, pm)
	min_s := min(fm.mesh_scale.x, min(fm.mesh_scale.y, fm.mesh_scale.z))
	d_mesh *= min_s
	g_mesh := linalg.normalize0(sdf_quat_rotate(fm.mesh_rot, g_mesh_local * fm.mesh_inv_scale))
	if linalg.length2(g_mesh) < 1e-6 do g_mesh = {0, 1, 0}

	d_cut, g_cut, has_cut := sdf_eval_faker_mesh_cut_only(fm, p)

	if !has_cut || d_cut <= -1e6 {
		return d_mesh, g_mesh
	}

	// CSG subtraction: A \ C => max(d_mesh, d_cut) since d_cut > 0 inside carved air!
	dist = max(d_mesh, d_cut)
	BLEND_BAND :: f32(0.004)
	if d_mesh > d_cut + BLEND_BAND {
		grad = g_mesh
	} else if d_cut > d_mesh + BLEND_BAND {
		grad = g_cut
	} else {
		t := clamp((d_cut - d_mesh + BLEND_BAND) / (2.0 * BLEND_BAND), 0.0, 1.0)
		g := linalg.lerp(g_mesh, g_cut, t)
		g2 := linalg.length2(g)
		if g2 > 1e-4 {
			grad = g / math.sqrt(g2)
		} else {
			grad = g_mesh if d_mesh >= d_cut else g_cut
		}
	}
	return
}

_rodrigues_rotate :: #force_inline proc(v, axis: [3]f32, angle: f32) -> [3]f32 {
	if abs(angle) < 1e-6 do return v
	c := math.cos(angle)
	s := math.sin(angle)
	return v * c + linalg.cross(axis, v) * s + axis * (linalg.dot(axis, v) * (1.0 - c))
}

_bend_smoothstep :: #force_inline proc(u: f32) -> f32 {
	t := clamp(u, f32(0.0), f32(1.0))
	return t * t * (3.0 - 2.0 * t)
}

// Forward non-linear cantilevered bend transform: maps rest-space point `p_rest` -> bent space `p_bent`.
sdf_bend_point_forward :: proc(w: SDF_Bend_Warp, p_rest: [3]f32) -> (p_bent: [3]f32, angle: f32, u: f32) {
	rel := p_rest - w.pivot
	s := linalg.dot(rel, w.beam_axis)
	if s <= 0.0 || abs(w.max_angle) < 1e-6 {
		return p_rest, 0.0, 0.0
	}
	span := max(w.half_span, f32(0.15))
	u = clamp(s / span, f32(0.0), f32(1.0))
	angle = w.max_angle * _bend_smoothstep(u)
	return w.pivot + _rodrigues_rotate(rel, w.hinge_rot, angle), angle, u
}

// Inverse non-linear bend transform: pulls deformed query point `p_bent` back into rest space for SDF evaluation.
sdf_bend_point_inverse :: proc(w: SDF_Bend_Warp, p_bent: [3]f32) -> (p_rest: [3]f32, angle: f32) {
	rel_b := p_bent - w.pivot
	if abs(w.max_angle) < 1e-6 do return p_bent, 0.0
	span := max(w.half_span, f32(0.15))

	// Seed angle estimate on the bent side (handles large angles cleanly without collapsing cos(theta))
	s_lin := linalg.dot(rel_b, w.beam_axis)
	d_lin := linalg.dot(rel_b, w.bend_dir)
	if s_lin <= 0.0 && d_lin * w.max_angle <= 0.0 {
		return p_bent, 0.0
	}
	r_max := _rodrigues_rotate(rel_b, w.hinge_rot, -w.max_angle)
	s_max := linalg.dot(r_max, w.beam_axis)
	u_init := clamp(max(s_lin, s_max) / span, f32(0.0), f32(1.0))
	angle = w.max_angle * _bend_smoothstep(u_init)

	for _ in 0 ..< 4 {
		unrot := _rodrigues_rotate(rel_b, w.hinge_rot, -angle)
		s_est := linalg.dot(unrot, w.beam_axis)
		target := w.max_angle * _bend_smoothstep(s_est / span)
		angle = 0.45 * angle + 0.55 * target
	}
	if abs(angle) < 1e-6 do return p_bent, 0.0
	return w.pivot + _rodrigues_rotate(rel_b, w.hinge_rot, -angle), angle
}

sdf_shape_has_warps :: #force_inline proc(s: ^SDF_Shape) -> bool {
	if s == nil do return false
	return (s.bend_warps != nil && s.bend_warps.count > 0) ||
	       (s.deform_stamps != nil && s.deform_stamps.count > 0)
}

sdf_deform_stamp_delta :: #force_inline proc(st: SDF_Deform_Stamp_Warp, p_rest: [3]f32) -> [3]f32 {
	if abs(st.depth) < 1e-5 do return {0, 0, 0}
	rel := p_rest - st.center
	r2 := linalg.length2(rel)
	R := max(st.radius, f32(0.15))
	if r2 >= R * R do return {0, 0, 0}

	r := math.sqrt(r2)
	q := r / R
	one_minus_q2 := 1.0 - q * q
	w := one_minus_q2 * one_minus_q2
	n := st.normal

	switch st.kind {
	case .Dent_Inward:
		rim_bulge := 0.22 * math.sin(q * math.PI) * w
		tangent := rel - n * linalg.dot(rel, n)
		t_dir := linalg.normalize0(tangent) if linalg.length2(tangent) > 1e-5 else [3]f32{0, 0, 0}
		return (-n * (st.depth * w)) + t_dir * (st.depth * rim_bulge)
	case .Bulge_Outward:
		return n * (st.depth * w)
	case .Shockwave_Ripple:
		wave := math.cos(q * math.PI * 3.0 - st.age * 8.0) * w
		return n * (st.depth * wave)
	case .Twist_Shear:
		swirl_dir := linalg.cross(n, rel)
		return swirl_dir * (st.depth * w * 1.35 / R)
	}
	return {0, 0, 0}
}

sdf_deform_stamps_delta_sum :: proc(list: ^SDF_Deform_Stamp_List, p_rest: [3]f32) -> [3]f32 {
	if list == nil || list.count == 0 do return {0, 0, 0}
	cnt := min(int(list.count), SDF_MAX_DEFORM_STAMPS)
	delta := [3]f32{0, 0, 0}
	for i in 0 ..< cnt {
		delta += sdf_deform_stamp_delta(list.stamps[i], p_rest)
	}
	return delta
}

// Forward domain warp: maps rest shape-local point `p_rest` -> deformed shape-local point `p_def`.
sdf_warp_point_forward :: proc(shape: ^SDF_Shape, p_rest: [3]f32) -> [3]f32 {
	p := p_rest
	if shape == nil do return p
	if shape.deform_stamps != nil && shape.deform_stamps.count > 0 {
		p += sdf_deform_stamps_delta_sum(shape.deform_stamps, p_rest)
	}
	if shape.bend_warps != nil && shape.bend_warps.count > 0 {
		cnt := min(int(shape.bend_warps.count), SDF_MAX_BEND_WARPS)
		for wi in 0 ..< cnt {
			p, _, _ = sdf_bend_point_forward(shape.bend_warps.warps[wi], p)
		}
	}
	return p
}

// Inverse stamp warp: maps deformed query point `p_def` back to rest coordinates `p_rest`.
// Uses tangent-plane projection seeding so deep dents (`|depth| > R`) invert robustly.
sdf_deform_stamps_inverse :: proc(list: ^SDF_Deform_Stamp_List, p_def: [3]f32) -> (p_rest: [3]f32, active: bool) {
	if list == nil || list.count == 0 do return p_def, false
	cnt := min(int(list.count), SDF_MAX_DEFORM_STAMPS)
	seed_delta := [3]f32{0, 0, 0}
	for i in 0 ..< cnt {
		st := list.stamps[i]
		if abs(st.depth) < 1e-5 do continue
		R := max(st.radius, f32(0.15))
		rel := p_def - st.center
		reach := R + abs(st.depth) * 1.65 + 0.06
		if linalg.length2(rel) >= reach * reach do continue
		active = true
		d_n := linalg.dot(rel, st.normal)
		rel_tan := rel - st.normal * d_n
		if linalg.length2(rel_tan) < R * R && abs(d_n) <= R + abs(st.depth) * 1.4 {
			seed_delta += sdf_deform_stamp_delta(st, st.center + rel_tan)
		}
	}
	if !active do return p_def, false

	p_est := p_def - seed_delta
	for _ in 0 ..< 5 {
		err := (p_est + sdf_deform_stamps_delta_sum(list, p_est)) - p_def
		if linalg.length2(err) < 1e-8 do break
		p_est -= err * 0.65
	}
	return p_est, true
}

// Computes the clean unwarped local AABB from the underlying shape geometry so repeated
// in-place warp updates expand from the true base bounds without monotonic bloat.
sdf_compute_shape_base_local_aabb :: proc(s: ^SDF_Shape) -> (lmin, lmax: [3]f32, ok: bool) {
	if s == nil do return {}, {}, false
	switch s.kind {
	case .Sphere:
		r := s.radius
		return {-r, -r, -r}, {r, r, r}, true
	case .Box:
		return -s.half_extents, s.half_extents, true
	case .Capsule:
		r := s.radius
		hh := s.half_height
		return {-r, -(hh + r), -r}, {r, hh + r, r}, true
	case .Cylinder:
		r := s.radius
		hh := s.half_height
		return {-r, -hh, -r}, {r, hh, r}, true
	case .CSG_Convex:
		if s.convex != nil do return s.convex.aabb_min, s.convex.aabb_max, true
	case .Mesh_SDF:
		if s.brickmap != nil do return s.brickmap.aabb_min, s.brickmap.aabb_max, true
	case .Voxel_Grid:
		if sdf_voxel64_solid_view_valid(s.voxel_grid64) {
			span := s.voxel_grid64.voxel_size^ * f32(SDF_VOXEL64_RES)
			return s.voxel_grid64.origin^, s.voxel_grid64.origin^ + [3]f32{span, span, span}, true
		}
		if sdf_voxel_view_valid(s.voxel_grid) {
			span := s.voxel_grid.voxel_size^ * f32(SDF_VOXEL_RES)
			return s.voxel_grid.origin^, s.voxel_grid.origin^ + [3]f32{span, span, span}, true
		}
	case .Faker_Mesh:
		if s.faker_mesh != nil && s.faker_mesh.mesh_sdf != nil {
			fm := s.faker_mesh
			bm := fm.mesh_sdf
			smin := bm.aabb_min * fm.mesh_scale
			smax := bm.aabb_max * fm.mesh_scale
			bmin := [3]f32{ 1e30,  1e30,  1e30}
			bmax := [3]f32{-1e30, -1e30, -1e30}
			for cz in 0 ..< 2 {
				for cy in 0 ..< 2 {
					for cx in 0 ..< 2 {
						c := fm.mesh_offset + sdf_quat_rotate(fm.mesh_rot, {
							smin.x if cx == 0 else smax.x,
							smin.y if cy == 0 else smax.y,
							smin.z if cz == 0 else smax.z,
						})
						bmin = linalg.min(bmin, c)
						bmax = linalg.max(bmax, c)
					}
				}
			}
			return bmin, bmax, true
		}
	case .Compound:
		if s.compound != nil && len(s.compound.subs) > 0 {
			bmin := [3]f32{ 1e30,  1e30,  1e30}
			bmax := [3]f32{-1e30, -1e30, -1e30}
			for &sub in s.compound.subs {
				smin, smax, sok := sdf_compute_shape_base_local_aabb(&sub.shape)
				if !sok {
					smin, smax = sub.shape.local_aabb_min, sub.shape.local_aabb_max
				}
				lc := (smin + smax) * 0.5
				le := (smax - smin) * 0.5
				R := linalg.matrix3_from_quaternion(sub.local_rot)
				wc := sub.local_pos + R * lc
				we := [3]f32{
					abs(R[0, 0]) * le.x + abs(R[0, 1]) * le.y + abs(R[0, 2]) * le.z,
					abs(R[1, 0]) * le.x + abs(R[1, 1]) * le.y + abs(R[1, 2]) * le.z,
					abs(R[2, 0]) * le.x + abs(R[2, 1]) * le.y + abs(R[2, 2]) * le.z,
				}
				bmin = linalg.min(bmin, wc - we)
				bmax = linalg.max(bmax, wc + we)
			}
			return bmin, bmax, true
		}
	case .Plane:
	}
	return s.local_aabb_min, s.local_aabb_max, false
}

// Single-pass 8-wide AVX2 distance & gradient evaluation across a Jolt-style Cube_Array (1..8 merged voxel boxes).
@(optimization_mode = "favor_size")
sdf_eval_cube_array_simd :: #force_inline proc(cd: ^SDF_Compound_Data, p: [3]f32) -> (dist: f32, grad: [3]f32) #no_bounds_check {
	cnt := int(cd.cube_count)
	if cnt <= 0 do return 1e6, {0, 1, 0}
	px := simd.f32x8(p.x)
	py := simd.f32x8(p.y)
	pz := simd.f32x8(p.z)
	z8 := simd.f32x8(0.0)

	dx := simd.abs(px - cd.cube_cx) - cd.cube_hx
	dy := simd.abs(py - cd.cube_cy) - cd.cube_hy
	dz := simd.abs(pz - cd.cube_cz) - cd.cube_hz
	qx := simd.max(dx, z8)
	qy := simd.max(dy, z8)
	qz := simd.max(dz, z8)
	d8 := simd.sqrt(qx*qx + qy*qy + qz*qz) + simd.min(simd.max(dx, simd.max(dy, dz)), z8)
	best_d := simd.reduce_min(d8)
	eq_mask := u32(transmute(u8)simd.extract_msbs(simd.lanes_le(d8, simd.f32x8(best_d)))) & u32(cd.valid_mask)
	best_i := int(intrinsics.count_trailing_zeros(eq_mask)) if eq_mask != 0 else 0

	sub := &cd.subs[best_i]
	_, g := sdf_eval_box(p - sub.local_pos, sub.shape.half_extents)
	return best_d - cd.cube_bevel, g
}

sdf_eval_base_local :: #force_inline proc(shape: ^SDF_Shape, q_p: [3]f32) -> (dist: f32, grad: [3]f32) {
	switch shape.kind {
	case .Sphere:
		len2 := linalg.length2(q_p)
		if len2 < 1e-12 {
			return -shape.radius, {0, 1, 0}
		}
		d := math.sqrt(len2)
		return d - shape.radius, q_p / d
	case .Box:
		if shape.radius > 1e-5 {
			min_he := min(shape.half_extents.x, min(shape.half_extents.y, shape.half_extents.z))
			r := min(shape.radius, min_he * 0.90)
			d_core, g_core := sdf_eval_box(q_p, shape.half_extents - [3]f32{r, r, r})
			return d_core - r, g_core
		}
		return sdf_eval_box(q_p, shape.half_extents)
	case .Capsule:
		return sdf_eval_capsule(q_p, shape.half_height, shape.radius)
	case .Cylinder:
		return sdf_eval_cylinder(q_p, shape.half_height, shape.radius)
	case .Plane:
		return linalg.dot(shape.plane_normal, q_p) - shape.plane_dist, shape.plane_normal
	case .CSG_Convex:
		return sdf_eval_convex(shape.convex, q_p)
	case .Voxel_Grid:
		if sdf_voxel64_solid_view_valid(shape.voxel_grid64) {
			return sdf_eval_voxel_grid64(shape.voxel_grid64, q_p)
		}
		return sdf_eval_voxel_grid(shape.voxel_grid, q_p)
	case .Mesh_SDF:
		return sdf_eval_brickmap(shape.brickmap, q_p)
	case .Faker_Mesh:
		return sdf_eval_faker_mesh(shape.faker_mesh, q_p)
	case .Compound:
		if shape.compound == nil || len(shape.compound.subs) == 0 {
			return 1e6, {0, 1, 0}
		}
		if shape.compound.is_cube_array {
			return sdf_eval_cube_array_simd(shape.compound, q_p)
		}
		best_d := f32(1e30)
		best_g := [3]f32{0, 1, 0}
		for &sub in shape.compound.subs {
			sp := sdf_quat_inv_rotate(sub.local_rot, q_p - sub.local_pos)
			if sub.shape.local_aabb_max != sub.shape.local_aabb_min {
				c := (sub.shape.local_aabb_min + sub.shape.local_aabb_max) * 0.5
				h := (sub.shape.local_aabb_max - sub.shape.local_aabb_min) * 0.5
				ad := [3]f32{abs(sp.x - c.x) - h.x, abs(sp.y - c.y) - h.y, abs(sp.z - c.z) - h.z}
				out_v := [3]f32{max(ad.x, f32(0)), max(ad.y, f32(0)), max(ad.z, f32(0))}
				aabb_d := linalg.length(out_v) + min(max(ad.x, max(ad.y, ad.z)), f32(0))
				if aabb_d >= best_d do continue
			}
			sd, sg := sdf_eval_local(&sub.shape, sp)
			if sd < best_d {
				best_d = sd
				best_g = sdf_quat_rotate(sub.local_rot, sg)
			}
		}
		return best_d, best_g
	case:
		return 1e6, {0, 1, 0}
	}
}

@(private = "file")
_sdf_eval_warped_dist_only :: proc(shape: ^SDF_Shape, p: [3]f32) -> f32 {
	q_p := p
	if shape.bend_warps != nil && shape.bend_warps.count > 0 {
		cnt := min(int(shape.bend_warps.count), SDF_MAX_BEND_WARPS)
		for wi := cnt - 1; wi >= 0; wi -= 1 {
			q_p, _ = sdf_bend_point_inverse(shape.bend_warps.warps[wi], q_p)
		}
	}
	if shape.deform_stamps != nil && shape.deform_stamps.count > 0 {
		q_p, _ = sdf_deform_stamps_inverse(shape.deform_stamps, q_p)
	}
	d, _ := sdf_eval_base_local(shape, q_p)
	return d
}

sdf_eval_local :: proc(shape: ^SDF_Shape, p: [3]f32) -> (dist: f32, grad: [3]f32) {
	if shape == nil do return 1e6, {0, 1, 0}
	if !sdf_shape_has_warps(shape) {
		return sdf_eval_base_local(shape, p)
	}

	q_p := p
	warp_angles: [SDF_MAX_BEND_WARPS]f32
	warp_count := 0
	if shape.bend_warps != nil && shape.bend_warps.count > 0 {
		warp_count = min(int(shape.bend_warps.count), SDF_MAX_BEND_WARPS)
		for wi := warp_count - 1; wi >= 0; wi -= 1 {
			q_p, warp_angles[wi] = sdf_bend_point_inverse(shape.bend_warps.warps[wi], q_p)
		}
	}

	hit_deform := false
	if shape.deform_stamps != nil && shape.deform_stamps.count > 0 {
		q_p, hit_deform = sdf_deform_stamps_inverse(shape.deform_stamps, q_p)
	}

	dist, grad = sdf_eval_base_local(shape, q_p)

	if hit_deform {
		// Exact warped normal and first-order Eikonal distance scaling via 4-tap tetrahedron central diff
		EPS :: f32(0.006)
		E0 := [3]f32{ 1, -1, -1}
		E1 := [3]f32{-1, -1,  1}
		E2 := [3]f32{-1,  1, -1}
		E3 := [3]f32{ 1,  1,  1}
		d0 := _sdf_eval_warped_dist_only(shape, p + E0 * EPS)
		d1 := _sdf_eval_warped_dist_only(shape, p + E1 * EPS)
		d2 := _sdf_eval_warped_dist_only(shape, p + E2 * EPS)
		d3 := _sdf_eval_warped_dist_only(shape, p + E3 * EPS)
		g_raw := E0 * d0 + E1 * d1 + E2 * d2 + E3 * d3
		g_len := linalg.length(g_raw)
		if g_len > 1e-6 {
			grad = g_raw / g_len
			eikonal := clamp(g_len / (4.0 * EPS), f32(1.0), f32(3.0))
			dist /= eikonal
		} else if warp_count > 0 {
			for wi in 0 ..< warp_count {
				grad = _rodrigues_rotate(grad, shape.bend_warps.warps[wi].hinge_rot, warp_angles[wi])
			}
			grad = linalg.normalize0(grad)
			if linalg.length2(grad) < 0.25 do grad = {0, 1, 0}
		}
	} else if warp_count > 0 {
		for wi in 0 ..< warp_count {
			grad = _rodrigues_rotate(grad, shape.bend_warps.warps[wi].hinge_rot, warp_angles[wi])
		}
		grad = linalg.normalize0(grad)
		if linalg.length2(grad) < 0.25 do grad = {0, 1, 0}
	}
	return dist, grad
}

sdf_eval_world :: #force_inline proc(b: ^SDF_Body, p_world: [3]f32) -> (dist: f32, grad_world: [3]f32) {
	p_local := sdf_quat_inv_rotate(b.rot, p_world - b.pos)
	d, g_local := sdf_eval_local(&b.shape, p_local)
	return d, sdf_quat_rotate(b.rot, g_local)
}

// Helper for counting active bits in voxel brickmasks if needed externally
_popcnt_u64 :: #force_inline proc(v: u64) -> int {
	return int(intrinsics.count_ones(v))
}
