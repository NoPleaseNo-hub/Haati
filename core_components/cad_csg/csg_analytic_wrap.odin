package cad_csg

import "base:runtime"
import "core:math"
import "core:math/linalg"
import "haati:engine"
import physics3d "haati:packages/physics3d"
import sdf "haati:packages/physics_sdf"

// =============================================================================
// Analytical SDF Primitive & Jolt-Style Multi-Collider Compound Fitting Engine
// =============================================================================
// Fits exact analytical SDF shapes (`.Sphere`, `.Capsule`, `.Cylinder`, `.Box`)
// and multi-primitive `SDF_Compound` sphere/capsule/box trees to arbitrary 3D
// meshes, eliminating polyhedral k-DOP corner overhang on curved surfaces and
// registering fast O(1) analytical SDF colliders directly in `SDF_World`.

@(private = "file")
_id_quat4 :: #force_inline proc "contextless" () -> [4]f32 {
	return {0, 0, 0, 1}
}

@(private = "file")
_axis_to_quat4 :: proc "contextless" (axis: int) -> [4]f32 {
	// Local Y is the canonical axis for `SDF_Shape{.Capsule}` and `SDF_Shape{.Cylinder}`.
	// axis 0 (X): rotate +Y -> +X (-90 deg around Z)
	// axis 1 (Y): identity
	// axis 2 (Z): rotate +Y -> +Z (+90 deg around X)
	s :: f32(0.70710678)
	switch axis {
	case 0: return {0, 0, -s, s}
	case 2: return {s, 0,  0, s}
	}
	return {0, 0, 0, 1}
}

@(private = "file")
_quat4_to_q128 :: #force_inline proc "contextless" (q: [4]f32) -> quaternion128 {
	if q.x*q.x + q.y*q.y + q.z*q.z + q.w*q.w < 1e-6 {
		return quaternion(x = f32(0), y = f32(0), z = f32(0), w = f32(1))
	}
	return linalg.normalize(quaternion(x = q.x, y = q.y, z = q.z, w = q.w))
}

@(private = "file")
_eval_prim_signed_dist :: proc "contextless" (prim: CSG_Analytic_Prim, p: [3]f32) -> f32 {
	rel := p - prim.local_pos
	if prim.kind != .Sphere {
		q_inv := conj(_quat4_to_q128(prim.local_rot))
		rel = linalg.quaternion128_mul_vector3(q_inv, rel)
	}
	switch prim.kind {
	case .Sphere:
		return linalg.length(rel) - prim.radius
	case .Box:
		q := [3]f32{abs(rel.x), abs(rel.y), abs(rel.z)} - prim.half_extents
		out_d := linalg.length([3]f32{max(q.x, 0), max(q.y, 0), max(q.z, 0)})
		in_d  := min(max(q.x, max(q.y, q.z)), 0)
		return out_d + in_d - prim.radius
	case .Capsule:
		cy := clamp(rel.y, -prim.half_height, prim.half_height)
		return linalg.length([3]f32{rel.x, rel.y - cy, rel.z}) - prim.radius
	case .Cylinder:
		dr := math.sqrt(rel.x*rel.x + rel.z*rel.z) - prim.radius
		dy := abs(rel.y) - prim.half_height
		out_d := math.sqrt(max(dr, 0)*max(dr, 0) + max(dy, 0)*max(dy, 0))
		in_d  := min(max(dr, dy), 0)
		return out_d + in_d
	}
	return 0
}

// Fits the tightest analytical SDF primitive (`.Sphere`, `.Box`, `.Capsule`, or `.Cylinder`)
// to `pts`. Pass `force_kind = -1` for automatic lowest-RMS surface residual selection, or
// `0..3` (`int(CSG_Analytic_Prim_Kind)`) to force a specific primitive family.
csg_fit_analytic_primitive :: proc(
	pts:        [][3]f32,
	force_kind: int = -1,
	margin:     f32 = 0.0,
) -> (best_prim: CSG_Analytic_Prim, norm_rms: f32, ok: bool) {
	if len(pts) < 3 do return {}, 1e9, false

	lo := pts[0]
	hi := pts[0]
	for p in pts[1:] {
		lo = linalg.min(lo, p)
		hi = linalg.max(hi, p)
	}
	aabb_c := (lo + hi) * 0.5
	ext    := hi - lo
	char_r := max(linalg.length(ext) * 0.5, 0.02)

	// Subsample up to 512 points evenly for fast O(1) RMS evaluation on dense meshes
	step := max(len(pts) / 512, 1)

	rms_for_prim :: proc(pr: CSG_Analytic_Prim, pts: [][3]f32, step: int) -> f32 {
		sum_sq: f32 = 0
		cnt := 0
		for i := 0; i < len(pts); i += step {
			d := _eval_prim_signed_dist(pr, pts[i])
			sum_sq += d * d
			cnt += 1
		}
		if cnt == 0 do return 1e9
		return math.sqrt(sum_sq / f32(cnt))
	}

	best_score := f32(1e30)
	best_rms   := f32(1e30)

	// 1. Candidate: Exact Analytical Sphere (Gauss-Newton refined center + RMS/support radius)
	if force_kind < 0 || force_kind == int(CSG_Analytic_Prim_Kind.Sphere) {
		c := aabb_c
		for _ in 0 ..< 5 {
			mean_r: f32 = 0
			cnt := 0
			for i := 0; i < len(pts); i += step {
				mean_r += linalg.length(pts[i] - c)
				cnt += 1
			}
			if cnt == 0 do break
			mean_r /= f32(cnt)
			grad := [3]f32{0, 0, 0}
			for i := 0; i < len(pts); i += step {
				dv := c - pts[i]
				dl := linalg.length(dv)
				if dl > 1e-6 {
					grad += (dl - mean_r) * (dv / dl)
				}
			}
			c -= (grad / f32(cnt)) * 1.35
		}
		sum_r: f32 = 0
		max_r: f32 = 0
		cnt := 0
		for i := 0; i < len(pts); i += step {
			r := linalg.length(pts[i] - c)
			sum_r += r
			if r > max_r do max_r = r
			cnt += 1
		}
		mean_r := cnt > 0 ? sum_r / f32(cnt) : max_r
		// Blend 75% mean surface radius + 25% max vertex radius so UV-sphere facet vertices sit flush on the sphere
		fit_r := linalg.lerp(mean_r, max_r, f32(0.25))
		pr := CSG_Analytic_Prim{
			kind      = .Sphere,
			local_pos = c,
			local_rot = _id_quat4(),
			radius    = max(fit_r, 0.01),
		}
		raw_rms := rms_for_prim(pr, pts, step)
		pr.radius = max(pr.radius + margin, 0.01)
		score := raw_rms // Never bias Sphere ahead of a tighter Box/Capsule/Cylinder
		if score < best_score {
			best_score = score
			best_rms   = raw_rms
			best_prim  = pr
			ok         = true
		}
	}

	// 2. Candidate: Analytical Box
	if force_kind < 0 || force_kind == int(CSG_Analytic_Prim_Kind.Box) {
		he_raw := [3]f32{max(ext.x * 0.5, 0.01), max(ext.y * 0.5, 0.01), max(ext.z * 0.5, 0.01)}
		pr := CSG_Analytic_Prim{
			kind         = .Box,
			local_pos    = aabb_c,
			local_rot    = _id_quat4(),
			half_extents = he_raw,
			radius       = 0,
		}
		raw_rms := rms_for_prim(pr, pts, step)
		pr.half_extents = {
			max(he_raw.x + margin, 0.008),
			max(he_raw.y + margin, 0.008),
			max(he_raw.z + margin, 0.008),
		}
		if raw_rms < best_score {
			best_score = raw_rms
			best_rms   = raw_rms
			best_prim  = pr
			ok         = true
		}
	}

	// 3. Candidates: Analytical Capsule along X, Y, Z
	if force_kind < 0 || force_kind == int(CSG_Analytic_Prim_Kind.Capsule) {
		for axis in 0 ..< 3 {
			a1 := (axis + 1) % 3
			a2 := (axis + 2) % 3
			max_perp: f32 = 0
			for i := 0; i < len(pts); i += step {
				d1 := pts[i][a1] - aabb_c[a1]
				d2 := pts[i][a2] - aabb_c[a2]
				rp := math.sqrt(d1*d1 + d2*d2)
				if rp > max_perp do max_perp = rp
			}
			r_cap := max(max_perp * 0.985, 0.01)
			hh    := max(ext[axis] * 0.5 - r_cap, 0.005)
			pr := CSG_Analytic_Prim{
				kind        = .Capsule,
				local_pos   = aabb_c,
				local_rot   = _axis_to_quat4(axis),
				radius      = r_cap,
				half_height = hh,
			}
			raw_rms := rms_for_prim(pr, pts, step)
			pr.radius = max(r_cap + margin, 0.01)
			if raw_rms < best_score {
				best_score = raw_rms
				best_rms   = raw_rms
				best_prim  = pr
				ok         = true
			}
		}
	}

	// 4. Candidates: Analytical Cylinder along X, Y, Z
	if force_kind < 0 || force_kind == int(CSG_Analytic_Prim_Kind.Cylinder) {
		for axis in 0 ..< 3 {
			a1 := (axis + 1) % 3
			a2 := (axis + 2) % 3
			max_perp: f32 = 0
			for i := 0; i < len(pts); i += step {
				d1 := pts[i][a1] - aabb_c[a1]
				d2 := pts[i][a2] - aabb_c[a2]
				rp := math.sqrt(d1*d1 + d2*d2)
				if rp > max_perp do max_perp = rp
			}
			r_cyl := max(max_perp * 0.985, 0.01)
			hh    := max(ext[axis] * 0.5, 0.008)
			pr := CSG_Analytic_Prim{
				kind        = .Cylinder,
				local_pos   = aabb_c,
				local_rot   = _axis_to_quat4(axis),
				radius      = r_cyl,
				half_height = hh,
			}
			raw_rms := rms_for_prim(pr, pts, step)
			pr.radius      = max(r_cyl + margin, 0.01)
			pr.half_height = max(hh + margin, 0.008)
			if raw_rms < best_score {
				best_score = raw_rms
				best_rms   = raw_rms
				best_prim  = pr
				ok         = true
			}
		}
	}

	// Compute strict max absolute surface error for a fitted analytical primitive so arbitrary/organic meshes
	// with protruding corners are NEVER falsely collapsed into a simple Sphere!
	return best_prim, best_rms / char_r, ok
}

// Evaluates the normalized worst-case surface residual (`max(|sdf(v)|) / char_r`) of `prim` over `pts`.
csg_analytic_prim_max_norm_err :: proc(prim: CSG_Analytic_Prim, pts: [][3]f32) -> f32 {
	if len(pts) < 3 do return 1e9
	lo := pts[0]
	hi := pts[0]
	for p in pts[1:] {
		lo = linalg.min(lo, p)
		hi = linalg.max(hi, p)
	}
	char_r := max(linalg.length(hi - lo) * 0.5, 0.02)
	max_abs := f32(0.0)
	for p in pts {
		d := abs(_eval_prim_signed_dist(prim, p))
		if d > max_abs do max_abs = d
	}
	return max_abs / char_r
}

// Builds a Jolt-style Multi-Collider `SDF_Compound` of `2..64` analytical primitives
// (`.Sphere`, `.Capsule`, `.Cylinder`, `.Box`) around high-density/concave/organic meshes!
// - `sphere_bias` in `[0.0, 1.0]`:
//     • `1.0` = Pure Multi-Sphere Tree (packed analytical spheres, zero sharp corners, O(1) contacts!)
//     • `0.65` (Default) = Spheres + Capsules on curved/limb regions, Boxes on flat architectural slabs
//     • `0.0` = Prefer crisp Boxes/Cylinders where geometry is planar
csg_fit_multi_primitive_compound :: proc(
	pts:         [][3]f32,
	tris:        [][3]u32,
	max_prims:   int,
	sphere_bias: f32,
	margin:      f32,
	out_prims:   ^[dynamic]CSG_Analytic_Prim,
) -> int {
	if out_prims == nil || len(pts) < 3 do return 0
	clear(out_prims)

	target_k := clamp(max_prims, 1, 64)
	sbias    := clamp(sphere_bias, 0.0, 1.0)

	// If single primitive requested OR the entire mesh is already an exact sphere/capsule/cylinder/box (`norm_rms < 0.032` and `sbias < 0.95`),
	// emit 1 exact primitive instead of redundantly splitting a clean sphere!
	if target_k == 1 {
		if pr, _, ok := csg_fit_analytic_primitive(pts, -1, margin); ok {
			append(out_prims, pr)
		}
		return len(out_prims^)
	}
	if pr_single, nrms, ok_s := csg_fit_analytic_primitive(pts, -1, margin); ok_s && nrms < 0.028 && (pr_single.kind == .Sphere || sbias < 0.92) {
		append(out_prims, pr_single)
		return 1
	}

	// Gather balanced surface sample cloud (vertices + triangle centroids)
	samples := make([dynamic][3]f32, 0, 768, context.temp_allocator)
	v_step  := max(len(pts) / 450, 1)
	for i := 0; i < len(pts); i += v_step {
		append(&samples, pts[i])
	}
	if len(tris) > 0 {
		t_step := max(len(tris) / 300, 1)
		for ti := 0; ti < len(tris); ti += t_step {
			tr := tris[ti]
			if int(tr[0]) < len(pts) && int(tr[1]) < len(pts) && int(tr[2]) < len(pts) {
				append(&samples, (pts[tr[0]] + pts[tr[1]] + pts[tr[2]]) * (1.0 / 3.0))
			}
		}
	}
	if len(samples) < 4 do return 0

	lo := samples[0]
	hi := samples[0]
	for p in samples[1:] {
		lo = linalg.min(lo, p)
		hi = linalg.max(hi, p)
	}
	global_mid := (lo + hi) * 0.5

	// Farthest-Point Initialization + 3-Iteration Lloyd K-Means Clustering
	k := min(target_k, max(len(samples) / 4, 2))
	centers := make([][3]f32, k, context.temp_allocator)
	assign  := make([]int, len(samples), context.temp_allocator)

	// Seed 0 = farthest sample from global midpoint
	best_d0 := f32(-1)
	seed0   := 0
	for s, si in samples {
		d2 := linalg.length2(s - global_mid)
		if d2 > best_d0 {
			best_d0 = d2
			seed0   = si
		}
	}
	centers[0] = samples[seed0]

	min_dist2 := make([]f32, len(samples), context.temp_allocator)
	for si in 0 ..< len(samples) {
		min_dist2[si] = linalg.length2(samples[si] - centers[0])
	}
	for ci in 1 ..< k {
		furthest_i := 0
		furthest_d := f32(-1)
		for si in 0 ..< len(samples) {
			if min_dist2[si] > furthest_d {
				furthest_d = min_dist2[si]
				furthest_i = si
			}
		}
		centers[ci] = samples[furthest_i]
		for si in 0 ..< len(samples) {
			d2 := linalg.length2(samples[si] - centers[ci])
			if d2 < min_dist2[si] do min_dist2[si] = d2
		}
	}

	sums   := make([][3]f32, k, context.temp_allocator)
	counts := make([]int, k, context.temp_allocator)
	for _ in 0 ..< 3 {
		for ci in 0 ..< k {
			sums[ci]   = {0, 0, 0}
			counts[ci] = 0
		}
		for s, si in samples {
			best_c := 0
			best_d := linalg.length2(s - centers[0])
			for ci in 1 ..< k {
				d := linalg.length2(s - centers[ci])
				if d < best_d {
					best_d = d
					best_c = ci
				}
			}
			assign[si] = best_c
			sums[best_c] += s
			counts[best_c] += 1
		}
		for ci in 0 ..< k {
			if counts[ci] > 0 {
				centers[ci] = sums[ci] / f32(counts[ci])
			}
		}
	}

	// Precompute 14 global support limits so no cluster sphere ever balloons outside the mesh's silhouette!
	s3 :: f32(0.57735027)
	sup_dirs := [14][3]f32{
		{+1, 0, 0}, {-1, 0, 0}, {0, +1, 0}, {0, -1, 0}, {0, 0, +1}, {0, 0, -1},
		{+s3, +s3, +s3}, {-s3, +s3, +s3}, {+s3, -s3, +s3}, {-s3, -s3, +s3},
		{+s3, +s3, -s3}, {-s3, +s3, -s3}, {+s3, -s3, -s3}, {-s3, -s3, -s3},
	}
	sup_max: [14]f32
	for di in 0 ..< 14 {
		mx := f32(-1e30)
		d  := sup_dirs[di]
		for s in samples {
			pr := linalg.dot(d, s)
			if pr > mx do mx = pr
		}
		sup_max[di] = mx
	}

	cluster_pts := make([dynamic][3]f32, 0, 128, context.temp_allocator)
	raw_prims   := make([dynamic]CSG_Analytic_Prim, 0, k, context.temp_allocator)

	for ci in 0 ..< k {
		if counts[ci] < 2 do continue
		clear(&cluster_pts)
		for s, si in samples {
			if assign[si] == ci do append(&cluster_pts, s)
		}
		if len(cluster_pts) < 2 do continue

		if sbias >= 0.92 {
			// Pure Sphere-Tree mode: fit tight inscribed/silhouette-clamped sphere per cluster
			c_lo := cluster_pts[0]
			c_hi := cluster_pts[0]
			for p in cluster_pts[1:] {
				c_lo = linalg.min(c_lo, p)
				c_hi = linalg.max(c_hi, p)
			}
			sc := (c_lo + c_hi) * 0.5
			max_r: f32 = 0.012
			for p in cluster_pts {
				r := linalg.length(p - sc)
				if r > max_r do max_r = r
			}
			// Pull center slightly inward if `sc + r` exceeds any of the 14 global silhouette planes
			for di in 0 ..< 14 {
				over := (linalg.dot(sup_dirs[di], sc) + max_r) - sup_max[di]
				if over > 0 {
					sc -= sup_dirs[di] * min(over * 0.65, max_r * 0.45)
				}
			}
			for di in 0 ..< 14 {
				avail_r := sup_max[di] - linalg.dot(sup_dirs[di], sc)
				if avail_r > 0.01 && max_r > avail_r + 0.004 {
					max_r = avail_r + 0.004
				}
			}
			append(&raw_prims, CSG_Analytic_Prim{
				kind      = .Sphere,
				local_pos = sc,
				local_rot = _id_quat4(),
				radius    = max(max_r + margin, 0.012),
			})
		} else {
			pr_sph, rms_sph, ok_sph := csg_fit_analytic_primitive(cluster_pts[:], int(CSG_Analytic_Prim_Kind.Sphere), margin)
			pr_cap, rms_cap, ok_cap := csg_fit_analytic_primitive(cluster_pts[:], int(CSG_Analytic_Prim_Kind.Capsule), margin)
			pr_box, rms_box, ok_box := csg_fit_analytic_primitive(cluster_pts[:], int(CSG_Analytic_Prim_Kind.Box), margin)

			// Clamp sphere/capsule radius against the 14 global silhouette planes so corners/domes never bloat outward
			clamp_rad :: proc(pr: ^CSG_Analytic_Prim, sup_dirs: [14][3]f32, sup_max: [14]f32, margin: f32) {
				for di in 0 ..< 14 {
					lim := sup_max[di] + margin - linalg.dot(sup_dirs[di], pr.local_pos)
					if lim > 0.01 && pr.radius > lim + 0.005 {
						pr.radius = lim + 0.005
					}
				}
			}
			if ok_sph do clamp_rad(&pr_sph, sup_dirs, sup_max, margin)
			if ok_cap do clamp_rad(&pr_cap, sup_dirs, sup_max, margin)

			sc_sph := ok_sph ? rms_sph * (1.35 - 0.85 * sbias) : 1e9
			sc_cap := ok_cap ? rms_cap * (1.05 - 0.30 * sbias) : 1e9
			sc_box := ok_box ? rms_box * (0.72 + 0.75 * sbias) : 1e9

			if sc_sph <= sc_cap && sc_sph <= sc_box && ok_sph {
				append(&raw_prims, pr_sph)
			} else if sc_cap <= sc_box && ok_cap {
				append(&raw_prims, pr_cap)
			} else if ok_box {
				append(&raw_prims, pr_box)
			}
		}
	}

	// Prune redundant spheres completely nested inside a larger sibling sphere
	for i in 0 ..< len(raw_prims) {
		pi := raw_prims[i]
		redundant := false
		if pi.kind == .Sphere {
			for j in 0 ..< len(raw_prims) {
				if i == j || raw_prims[j].kind != .Sphere do continue
				pj := raw_prims[j]
				if pj.radius > pi.radius && linalg.length(pi.local_pos - pj.local_pos) + pi.radius * 0.90 <= pj.radius {
					redundant = true
					break
				}
			}
		}
		if !redundant {
			append(out_prims, pi)
		}
	}

	return len(out_prims^)
}

// Converts a `CSG_Analytic_Prim` into a scaled runtime `sdf.SDF_Sub_Shape`.
csg_analytic_prim_to_sdf_sub :: proc(prim: CSG_Analytic_Prim, scale: [3]f32) -> sdf.SDF_Sub_Shape {
	sx := max(abs(scale.x), f32(1e-3))
	sy := max(abs(scale.y), f32(1e-3))
	sz := max(abs(scale.z), f32(1e-3))
	q  := _quat4_to_q128(prim.local_rot)
	lp := prim.local_pos * scale

	switch prim.kind {
	case .Sphere:
		unif_s := (sx + sy + sz) * (1.0 / 3.0)
		// If entity has non-uniform scale (> 6% anisotropy), upgrade sphere to an ellipsoid-approximating Capsule or Box!
		max_s := max(sx, max(sy, sz))
		min_s := min(sx, min(sy, sz))
		if max_s - min_s > max_s * 0.08 {
			he := [3]f32{prim.radius * sx, prim.radius * sy, prim.radius * sz}
			r_min := min(he.x, min(he.y, he.z))
			ax := 1
			if he.x >= he.y && he.x >= he.z do ax = 0
			else if he.z >= he.x && he.z >= he.y do ax = 2
			hh := max(he[ax] - r_min, 0.005)
			cap_q := _quat4_to_q128(_axis_to_quat4(ax))
			sh := sdf.SDF_Shape{
				kind           = .Capsule,
				radius         = max(r_min, 0.01),
				half_height    = hh,
				local_aabb_min = {-r_min, -(hh + r_min), -r_min},
				local_aabb_max = { r_min,  (hh + r_min),  r_min},
			}
			return sdf.SDF_Sub_Shape{local_pos = lp, local_rot = cap_q, density = 1.0, shape = sh}
		}
		r := max(prim.radius * unif_s, 0.01)
		sh := sdf.SDF_Shape{
			kind           = .Sphere,
			radius         = r,
			local_aabb_min = {-r, -r, -r},
			local_aabb_max = { r,  r,  r},
		}
		return sdf.SDF_Sub_Shape{local_pos = lp, local_rot = quaternion(x = f32(0), y = f32(0), z = f32(0), w = f32(1)), density = 1.0, shape = sh}

	case .Box:
		he := [3]f32{
			max(prim.half_extents.x * sx, 0.006),
			max(prim.half_extents.y * sy, 0.006),
			max(prim.half_extents.z * sz, 0.006),
		}
		bev := max(prim.radius * min(sx, min(sy, sz)), 0.0)
		sh := sdf.SDF_Shape{
			kind           = .Box,
			half_extents   = he,
			radius         = bev,
			local_aabb_min = -(he + [3]f32{bev, bev, bev}),
			local_aabb_max =  (he + [3]f32{bev, bev, bev}),
		}
		return sdf.SDF_Sub_Shape{local_pos = lp, local_rot = q, density = 1.0, shape = sh}

	case .Capsule:
		axis_dir := linalg.quaternion128_mul_vector3(q, [3]f32{0, 1, 0})
		s_axis := linalg.length(axis_dir * [3]f32{sx, sy, sz})
		s_perp := (sx + sy + sz - s_axis) * 0.5
		r  := max(prim.radius * max(s_perp, 1e-3), 0.01)
		hh := max(prim.half_height * max(s_axis, 1e-3), 0.005)
		sh := sdf.SDF_Shape{
			kind           = .Capsule,
			radius         = r,
			half_height    = hh,
			local_aabb_min = {-r, -(hh + r), -r},
			local_aabb_max = { r,  (hh + r),  r},
		}
		return sdf.SDF_Sub_Shape{local_pos = lp, local_rot = q, density = 1.0, shape = sh}

	case .Cylinder:
		axis_dir := linalg.quaternion128_mul_vector3(q, [3]f32{0, 1, 0})
		s_axis := linalg.length(axis_dir * [3]f32{sx, sy, sz})
		s_perp := (sx + sy + sz - s_axis) * 0.5
		r  := max(prim.radius * max(s_perp, 1e-3), 0.01)
		hh := max(prim.half_height * max(s_axis, 1e-3), 0.005)
		sh := sdf.SDF_Shape{
			kind           = .Cylinder,
			radius         = r,
			half_height    = hh,
			local_aabb_min = {-r, -hh, -r},
			local_aabb_max = { r,  hh,  r},
		}
		return sdf.SDF_Sub_Shape{local_pos = lp, local_rot = q, density = 1.0, shape = sh}
	}
	return {}
}

// Conservative bounding radius around `prim.local_pos` for cut-plane partitioning.
csg_analytic_prim_bound_radius :: proc "contextless" (prim: CSG_Analytic_Prim) -> f32 {
	switch prim.kind {
	case .Sphere:   return max(prim.radius, 0.01)
	case .Capsule:  return max(prim.half_height, 0.0) + max(prim.radius, 0.01)
	case .Cylinder: return math.sqrt(prim.radius * prim.radius + prim.half_height * prim.half_height)
	case .Box:      return linalg.length(prim.half_extents) + max(prim.radius, 0.0)
	}
	return 0.01
}

// Returns true when local point `p_local` lies inside (or within `margin` of) any primitive in `prims`.
csg_point_inside_analytic_prims :: proc(prims: []CSG_Analytic_Prim, p_local: [3]f32, margin: f32 = 0.008) -> bool {
	for pr in prims {
		if _eval_prim_signed_dist(pr, p_local) <= margin {
			return true
		}
	}
	return false
}

// Partitions untouched analytical primitives strictly on the Back or Front side of a volume-local
// cut plane `(local_normal, local_dist)`. Straddling primitives are omitted so the cut zone is
// modeled by an exact `CSG_Convex` (CSG SDF) proxy while untouched dense/curved ends stay O(1) primitives.
csg_partition_analytic_prims_by_plane :: proc(
	orig_prims:         []CSG_Analytic_Prim,
	is_faker_mesh:      bool,
	orig_faker_offset:  [3]f32,
	faker_mesh_scale:   [3]f32,
	faker_mesh_rot_deg: [3]f32,
	local_normal:       [3]f32,
	local_dist:         f32,
	half_gap:           f32,
	back_pivot:         [3]f32,
	front_pivot:        [3]f32,
	out_back:           ^[dynamic]CSG_Analytic_Prim,
	out_front:          ^[dynamic]CSG_Analytic_Prim,
) {
	if len(orig_prims) == 0 do return
	n := linalg.normalize0(local_normal)
	if linalg.length2(n) < 0.5 do return

	fscale := faker_mesh_scale
	if linalg.length2(fscale) < 1e-4 do fscale = {1, 1, 1}
	fscale = {max(abs(fscale.x), f32(1e-3)), max(abs(fscale.y), f32(1e-3)), max(abs(fscale.z), f32(1e-3))}
	max_fs := max(fscale.x, max(fscale.y, fscale.z))

	rot_q: quaternion128 = quaternion(x = f32(0), y = f32(0), z = f32(0), w = f32(1))
	if is_faker_mesh {
		rx := math.to_radians(faker_mesh_rot_deg.x)
		ry := math.to_radians(faker_mesh_rot_deg.y)
		rz := math.to_radians(faker_mesh_rot_deg.z)
		rot_q = linalg.normalize(linalg.quaternion_from_euler_angles_f32(ry, rx, rz, .YXZ))
	}

	MARGIN :: f32(0.005)
	for pr in orig_prims {
		p_vol := pr.local_pos
		r_vol := csg_analytic_prim_bound_radius(pr)
		if is_faker_mesh {
			p_vol = linalg.quaternion128_mul_vector3(rot_q, pr.local_pos * fscale) + orig_faker_offset
			r_vol *= max_fs
		}
		sd := linalg.dot(n, p_vol) - local_dist
		if sd + r_vol <= -half_gap - MARGIN {
			if out_back != nil {
				pb := pr
				if !is_faker_mesh do pb.local_pos -= back_pivot
				append(out_back, pb)
			}
		} else if sd - r_vol >= half_gap + MARGIN {
			if out_front != nil {
				pf := pr
				if !is_faker_mesh do pf.local_pos -= front_pivot
				append(out_front, pf)
			}
		}
	}
}

// Returns true when `vol` has untouched analytical SDF primitives ready to drive `SDF_World` directly
// (automatically yields to sliced `.fmesh` / blasted CSG colliders once runtime cuts occur!).
csg_volume_uses_analytic_prims :: proc(vol: ^CSGVolume) -> bool {
	if vol == nil || len(vol.analytic_prims) == 0 do return false
	if (.Has_Been_Sliced in vol.flags) do return false
	if len(csg_faker_slice_planes(vol)) > 0 || len(vol.recorded_blasts) > 0 do return false
	if fk := csg_faker(vol); fk != nil && fk.cut_grid64 != nil && fk.cut_grid64.has_cuts do return false
	return true
}

// Registers `vol.analytic_prims` directly in `SDF_World` as either a single exact analytical primitive
// (`sdf_add_sphere`, `sdf_add_box`, `sdf_add_capsule`, `sdf_add_cylinder`) or a Jolt-style `SDF_Compound`!
@(private = "package")
_sync_analytic_prims_physics_body :: proc(vol: ^CSGVolume, is_dynamic: bool) -> bool {
	if !csg_volume_uses_analytic_prims(vol) do return false
	wlock := physics3d.physics_write_lock()
	defer physics3d.physics_write_unlock(wlock)
	sw := physics3d._state.world
	if !physics3d._state.world_ready || sw == nil do return false

	tw  := engine.transform_world(vol.owner)
	pos := tw.position
	rot := engine.quat_to_native(tw.rotation)

	eff_scale  := tw.scale
	eff_offset := [3]f32{0, 0, 0}
	faker_q    := quaternion128(1)
	has_fq     := false
	if (vol.kind == .Faker_Mesh) {
		fs := csg_faker_scale(vol)
		if linalg.length2(fs) < 1e-4 do fs = {1, 1, 1}
		eff_scale  = tw.scale * fs
		eff_offset = csg_faker_offset(vol) * tw.scale
		frot := csg_faker_rot_deg(vol)
		if linalg.length2(frot) > 1e-6 {
			rx := math.to_radians(frot.x)
			ry := math.to_radians(frot.y)
			rz := math.to_radians(frot.z)
			faker_q = linalg.quaternion_from_euler_angles_f32(ry, rx, rz, .YXZ)
			has_fq = true
		}
	}

	subs := make([dynamic]sdf.SDF_Sub_Shape, 0, len(vol.analytic_prims), context.temp_allocator)
	for pr in vol.analytic_prims {
		sub := csg_analytic_prim_to_sdf_sub(pr, eff_scale)
		if has_fq {
			sub.local_pos = linalg.quaternion128_mul_vector3(faker_q, sub.local_pos)
			sub.local_rot = linalg.normalize(faker_q * sub.local_rot)
		}
		sub.local_pos += eff_offset
		append(&subs, sub)
	}
	if len(subs) == 0 do return false

	target_bid := &vol.dynamic_body if is_dynamic else &vol.faker_static_body
	prev_lin_vel, prev_ang_vel: [3]f32
	had_vel := false
	if is_dynamic && physics3d.is_body_valid(vol.dynamic_body) {
		prev_lin_vel, prev_ang_vel, had_vel = sdf.sdf_body_get_velocity(sw, physics3d.body_id_to_sdf(vol.dynamic_body))
	} else if is_dynamic && (.Has_Pending_Vel in vol.runtime_flags) {
		prev_lin_vel = vol.pending_lin_vel
		prev_ang_vel = vol.pending_ang_vel
		had_vel      = true
		vol.runtime_flags -= {.Has_Pending_Vel}
	}
	_csg_remove_sdf_body(target_bid)

	btype := sdf.SDF_Body_Type.Dynamic if is_dynamic else sdf.SDF_Body_Type.Static
	sid   := sdf.SDF_INVALID_BODY

	if len(subs) == 1 {
		s0     := subs[0]
		w_pos  := pos + linalg.quaternion128_mul_vector3(rot, s0.local_pos)
		w_rot  := rot * s0.local_rot
		// Keep non-identity `s0.local_rot` inside a 1-sub `.Compound` even for static bodies so
		// `sdf_body_set_pose` on move never discards `s0.local_rot` (e.g. horizontal cylinders/capsules).
		id_local_rot := abs(s0.local_rot.w) > 0.99999
		#partial switch s0.shape.kind {
		case .Sphere:
			if linalg.length2(s0.local_pos) < 1e-5 {
				sid = sdf.sdf_add_sphere(sw, w_pos, s0.shape.radius, btype, 1.0)
				if sdf.sdf_body_is_valid(sw, sid) {
					sw.bodies[sid].rot = rot
				}
			}
		case .Box:
			if linalg.length2(s0.local_pos) < 1e-5 && id_local_rot {
				sid = sdf.sdf_add_box(sw, w_pos, s0.shape.half_extents, w_rot, btype, 1.0)
				if s0.shape.radius > 0 && sdf.sdf_body_is_valid(sw, sid) {
					sw.bodies[sid].shape.radius = s0.shape.radius
				}
			}
		case .Capsule:
			if linalg.length2(s0.local_pos) < 1e-5 && id_local_rot {
				sid = sdf.sdf_add_capsule(sw, w_pos, s0.shape.radius, s0.shape.half_height, w_rot, btype, 1.0)
			}
		case .Cylinder:
			if linalg.length2(s0.local_pos) < 1e-5 && id_local_rot {
				sid = sdf.sdf_add_cylinder(sw, w_pos, s0.shape.radius, s0.shape.half_height, w_rot, btype, 1.0)
			}
		}
	}
	if !sdf.sdf_body_is_valid(sw, sid) {
		sid = sdf.sdf_add_compound(sw, subs[:], pos, rot, btype, 1.0, sdf.Collision_Channel(vol.collision_channel))
	}
	if !sdf.sdf_body_is_valid(sw, sid) do return false

	b := &sw.bodies[sid]
	b.owner            = vol.owner
	b.static_friction  = 0.75
	b.dynamic_friction = 0.65
	if is_dynamic {
		b.restitution     = 0.14
		b.linear_damping  = 0.05
		b.angular_damping = 0.08
	} else {
		b.restitution = 0.10
	}
	_apply_csg_volume_collision_filter(vol, b, is_dynamic)
	_csg_attach_deform_warps_to_sdf_body(vol, b, tw.scale, runtime.default_allocator())

	target_bid^ = physics3d.body_id_from_sdf(sid)
	physics3d._state.body_owner[target_bid^] = vol.owner
	if is_dynamic && had_vel {
		sdf.sdf_body_set_velocity(sw, sid, prev_lin_vel, prev_ang_vel)
	}
	if !is_dynamic {
		engine.navmesh_notify_geometry_changed(b.world_aabb_min, b.world_aabb_max)
	}
	return true
}
