package physics_sdf

// Mesh-to-SDF Sparse Brickmap Baker using:
// 1. Generalized Winding Numbers (van Oosterom & Strackee solid angle) for robust
//    inside/outside sign even on non-watertight or self-intersecting meshes.
// 2. Parallel narrow-band exact triangle distance evaluation (`core.job_parallel_for`).
// 3. Fast Sweeping Method (FSM) for clean Eikonal propagation & coarse fallback field.
// 4. Procedural watertight generators for Hexagonal CSG Balls, Concave Arches, and
//    Helical Threaded Bolts & Nuts.

import "base:runtime"
import "core:math"
import "core:math/linalg"
import "core:simd"
import core "haati:engine/core"

// Exact solid angle subtended by triangle `(a, b, c)` at point `p` (van Oosterom & Strackee 1983).
sdf_triangle_solid_angle :: #force_inline proc(p, a, b, c: [3]f32) -> f32 {
	va := a - p
	vb := b - p
	vc := c - p
	la := linalg.length(va)
	lb := linalg.length(vb)
	lc := linalg.length(vc)
	if la < 1e-7 || lb < 1e-7 || lc < 1e-7 do return 0.0
	det := linalg.dot(va, linalg.cross(vb, vc))
	denom := la * lb * lc + linalg.dot(va, vb) * lc + linalg.dot(vb, vc) * la + linalg.dot(vc, va) * lb
	return 2.0 * math.atan2(det, denom)
}

sdf_winding_number_point :: proc(p: [3]f32, verts: [][3]f32, indices: []u32) -> f32 {
	if len(verts) < 3 || len(indices) < 3 do return 0.0
	sum := f32(0.0)
	n_verts := len(verts)
	tri_n := len(indices) / 3
	for ti in 0 ..< tri_n {
		i0 := int(indices[ti * 3 + 0])
		i1 := int(indices[ti * 3 + 1])
		i2 := int(indices[ti * 3 + 2])
		if i0 >= n_verts || i1 >= n_verts || i2 >= n_verts do continue
		sum += sdf_triangle_solid_angle(p, verts[i0], verts[i1], verts[i2])
	}
	return sum / (4.0 * f32(math.PI))
}

@(private = "file")
_Tri_Pre :: struct {
	a, b, c:    [3]f32,
	bmin, bmax: [3]f32,
}

// Fast O(T + N^3) hole-tolerant 3-axis scanline parity-XOR majority-vote inside/outside classifier.
// Fires jittered orthogonal ray grids along +Z, +X, +Y across every triangle, vetoes any ray
// whose final parity is odd (hit an open hole / grazing edge), requires majority agreement among
// remaining valid rays, clamps outside the mesh AABB, and prunes isolated interior specks via BFS.
@(private = "file")
_compute_3axis_sign_grid :: proc(
	tris:       []_Tri_Pre,
	origin:     [3]f32,
	vox_sz:     f32,
	nx, ny, nz: int,
	bmin, bmax: [3]f32,
	alloc:      runtime.Allocator,
) -> []u8 {
	total := nx * ny * nz
	votes := make([]u8, total, alloc)
	if len(tris) == 0 || vox_sz <= 1e-7 do return votes

	xor_buf := make([]u8, total, alloc)
	defer delete(xor_buf, alloc)
	valid_rays := make([]u8, total, alloc)
	defer delete(valid_rays, alloc)

	inv_vox := 1.0 / vox_sz
	Axis_Pass :: struct {
		u_ax, v_ax, w_ax: int,
		nu, nv, nw:       int,
		su, sv, sw:       int,
		ju, jv:           f32,
	}
	passes := [3]Axis_Pass{
		{u_ax = 0, v_ax = 1, w_ax = 2, nu = nx, nv = ny, nw = nz, su = 1, sv = nx, sw = nx * ny, ju = 1.37e-4 * vox_sz, jv = 2.91e-4 * vox_sz},
		{u_ax = 1, v_ax = 2, w_ax = 0, nu = ny, nv = nz, nw = nx, su = nx, sv = nx * ny, sw = 1, ju = 1.73e-4 * vox_sz, jv = 3.19e-4 * vox_sz},
		{u_ax = 2, v_ax = 0, w_ax = 1, nu = nz, nv = nx, nw = ny, su = nx * ny, sv = 1, sw = nx, ju = 2.11e-4 * vox_sz, jv = 1.57e-4 * vox_sz},
	}

	for pass, pi in passes {
		if pi > 0 {
			for &xb in xor_buf do xb = 0
		}
		ou := origin[pass.u_ax] + pass.ju
		ov := origin[pass.v_ax] + pass.jv
		ow := origin[pass.w_ax]

		for &tp in tris {
			au, av := tp.a[pass.u_ax], tp.a[pass.v_ax]
			bu, bv := tp.b[pass.u_ax], tp.b[pass.v_ax]
			cu, cv := tp.c[pass.u_ax], tp.c[pass.v_ax]

			e1u, e1v := bu - au, bv - av
			e2u, e2v := cu - au, cv - av
			det := e1u * e2v - e1v * e2u
			if abs(det) < 1e-12 do continue
			inv_det := 1.0 / det

			u0 := max(int(math.ceil((tp.bmin[pass.u_ax] - ou) * inv_vox)), 0)
			u1 := min(int(math.floor((tp.bmax[pass.u_ax] - ou) * inv_vox)), pass.nu - 1)
			if u0 > u1 do continue
			v0 := max(int(math.ceil((tp.bmin[pass.v_ax] - ov) * inv_vox)), 0)
			v1 := min(int(math.floor((tp.bmax[pass.v_ax] - ov) * inv_vox)), pass.nv - 1)
			if v0 > v1 do continue

			aw := tp.a[pass.w_ax]
			dw1 := tp.b[pass.w_ax] - aw
			dw2 := tp.c[pass.w_ax] - aw

			for gv in v0 ..= v1 {
				dv := ov + f32(gv) * vox_sz - av
				uv_base := gv * pass.sv
				for gu in u0 ..= u1 {
					du := ou + f32(gu) * vox_sz - au
					b1 := (du * e2v - dv * e2u) * inv_det
					if b1 < 0.0 do continue
					b2 := (e1u * dv - e1v * du) * inv_det
					if b2 < 0.0 || (b1 + b2) > 1.0 do continue

					w_hit := aw + b1 * dw1 + b2 * dw2
					gw := max(int(math.ceil((w_hit - ow) * inv_vox)), 0)
					if gw < pass.nw {
						xor_buf[uv_base + gu * pass.su + gw * pass.sw] ~= 1
					}
				}
			}
		}

		for gv in 0 ..< pass.nv {
			v_off := gv * pass.sv
			for gu in 0 ..< pass.nu {
				col_base := v_off + gu * pass.su
				// Odd-final-parity veto: if the ray entered an open hole / grazing edge and never closed, discard it!
				total_xor := u8(0)
				for gw in 0 ..< pass.nw {
					total_xor ~= xor_buf[col_base + gw * pass.sw]
				}
				if total_xor != 0 do continue

				parity := u8(0)
				for gw in 0 ..< pass.nw {
					idx := col_base + gw * pass.sw
					parity ~= xor_buf[idx]
					votes[idx] += parity
					valid_rays[idx] += 1
				}
			}
		}
	}

	// Normalize majority vote into binary inside (2) vs air (0), clamped to mesh AABB
	nxy := nx * ny
	aab_tol := f32(1e-4)
	for gz in 0 ..< nz {
		pz := origin.z + f32(gz) * vox_sz
		z_out := pz < bmin.z - aab_tol || pz > bmax.z + aab_tol
		z_off := gz * nxy
		for gy in 0 ..< ny {
			py := origin.y + f32(gy) * vox_sz
			yz_out := z_out || py < bmin.y - aab_tol || py > bmax.y + aab_tol
			y_off := z_off + gy * nx
			for gx in 0 ..< nx {
				idx := y_off + gx
				px := origin.x + f32(gx) * vox_sz
				if yz_out || px < bmin.x - aab_tol || px > bmax.x + aab_tol {
					votes[idx] = 0
					continue
				}
				vr := valid_rays[idx]
				iv := votes[idx]
				inside := (vr >= 2 && iv * 2 > vr) || (vr == 1 && iv == 1)
				votes[idx] = 2 if inside else 0
			}
		}
	}

	// 6-neighbor exterior-air flood-fill BFS from the padded outer boundary faces to eliminate stray single-voxel specks
	air_vis := make([]u8, total, alloc)
	defer delete(air_vis, alloc)
	bfs_q := make([dynamic]i32, 0, min(total, 4096), alloc)
	defer delete(bfs_q)

	for gz in 0 ..< nz {
		z_bnd := gz == 0 || gz == nz - 1
		z_off := gz * nxy
		for gy in 0 ..< ny {
			yz_bnd := z_bnd || gy == 0 || gy == ny - 1
			y_off := z_off + gy * nx
			for gx in 0 ..< nx {
				if !yz_bnd && gx != 0 && gx != nx - 1 do continue
				idx := y_off + gx
				if votes[idx] == 0 {
					air_vis[idx] = 1
					append(&bfs_q, i32(idx))
				}
			}
		}
	}
	head := 0
	for head < len(bfs_q) {
		cur := int(bfs_q[head])
		head += 1
		cz := cur / nxy
		rem := cur - cz * nxy
		cy := rem / nx
		cx := rem - cy * nx

		if cx > 0 {
			nb := cur - 1
			if votes[nb] == 0 && air_vis[nb] == 0 { air_vis[nb] = 1; append(&bfs_q, i32(nb)) }
		}
		if cx + 1 < nx {
			nb := cur + 1
			if votes[nb] == 0 && air_vis[nb] == 0 { air_vis[nb] = 1; append(&bfs_q, i32(nb)) }
		}
		if cy > 0 {
			nb := cur - nx
			if votes[nb] == 0 && air_vis[nb] == 0 { air_vis[nb] = 1; append(&bfs_q, i32(nb)) }
		}
		if cy + 1 < ny {
			nb := cur + nx
			if votes[nb] == 0 && air_vis[nb] == 0 { air_vis[nb] = 1; append(&bfs_q, i32(nb)) }
		}
		if cz > 0 {
			nb := cur - nxy
			if votes[nb] == 0 && air_vis[nb] == 0 { air_vis[nb] = 1; append(&bfs_q, i32(nb)) }
		}
		if cz + 1 < nz {
			nb := cur + nxy
			if votes[nb] == 0 && air_vis[nb] == 0 { air_vis[nb] = 1; append(&bfs_q, i32(nb)) }
		}
	}

	// Clear any isolated single-voxel solid speck whose 6 neighbors are all confirmed exterior air
	for gz in 1 ..< nz - 1 {
		z_off := gz * nxy
		for gy in 1 ..< ny - 1 {
			y_off := z_off + gy * nx
			for gx in 1 ..< nx - 1 {
				idx := y_off + gx
				if votes[idx] != 0 {
					if air_vis[idx - 1] != 0 && air_vis[idx + 1] != 0 &&
					   air_vis[idx - nx] != 0 && air_vis[idx + nx] != 0 &&
					   air_vis[idx - nxy] != 0 && air_vis[idx + nxy] != 0 {
						votes[idx] = 0
					}
				}
			}
		}
	}
	return votes
}

@(private = "file")
_Bake_Job_Ctx :: struct {
	bm:           ^SDF_Brickmap,
	tris:         []_Tri_Pre,
	sign_votes:   []u8,
	nx, ny:       int,
	active_list:  []i32,
	brick_tri_off:[]int,
	brick_tri_cnt:[]int,
	brick_tri_ids:[]u32,
	narrow_band:  f32,
}

@(private = "file")
_bake_brick_worker :: proc(start_idx, end_idx: int, raw: rawptr) {
	ctx := cast(^_Bake_Job_Ctx)raw
	bm := ctx.bm
	bx_n := int(bm.grid_bricks.x)
	by_n := int(bm.grid_bricks.y)
	nx := ctx.nx
	nxy := ctx.nx * ctx.ny
	vox_sz := bm.voxel_size
	nb := ctx.narrow_band
	nb2 := nb * nb
	step_pad := vox_sz * 1.02

	for ai in start_idx ..< end_idx {
		b_flat := int(ctx.active_list[ai])
		brick_id := bm.brick_indices[b_flat]
		if brick_id < 0 do continue

		bz := b_flat / (bx_n * by_n)
		rem := b_flat - bz * (bx_n * by_n)
		by := rem / bx_n
		bx := rem - by * bx_n

		tri_start := ctx.brick_tri_off[b_flat]
		tri_count := ctx.brick_tri_cnt[b_flat]
		tri_slice := ctx.brick_tri_ids[tri_start : tri_start + tri_count]

		gx_base := bx * SDF_BRICK_DIM
		gy_base := by * SDF_BRICK_DIM
		gz_base := bz * SDF_BRICK_DIM
		b_origin := bm.origin + [3]f32{f32(gx_base), f32(gy_base), f32(gz_base)} * vox_sz
		samples := &bm.bricks[brick_id].samples

		for lz in 0 ..< SDF_BRICK_PTS {
			pz := b_origin.z + f32(lz) * vox_sz
			z_off := (gz_base + lz) * nxy
			for ly in 0 ..< SDF_BRICK_PTS {
				py := b_origin.y + f32(ly) * vox_sz
				row_base := (lz * SDF_BRICK_PTS + ly) * SDF_BRICK_PTS
				yz_off := z_off + (gy_base + ly) * nx + gx_base
				for lx in 0 ..< SDF_BRICK_PTS {
					px := b_origin.x + f32(lx) * vox_sz
					p := [3]f32{px, py, pz}

					min_d2 := nb2
					// 1-Lipschitz warm-start from already-computed neighbor sample shrinks search radius
					if lx > 0 {
						prev_d := abs(samples[row_base + lx - 1])
						if prev_d < nb {
							cand := prev_d + step_pad
							if cand * cand < min_d2 do min_d2 = cand * cand
						}
					} else if ly > 0 {
						prev_d := abs(samples[(lz * SDF_BRICK_PTS + ly - 1) * SDF_BRICK_PTS])
						if prev_d < nb {
							cand := prev_d + step_pad
							if cand * cand < min_d2 do min_d2 = cand * cand
						}
					} else if lz > 0 {
						prev_d := abs(samples[((lz - 1) * SDF_BRICK_PTS) * SDF_BRICK_PTS])
						if prev_d < nb {
							cand := prev_d + step_pad
							if cand * cand < min_d2 do min_d2 = cand * cand
						}
					}

					for tid in tri_slice {
						tp := &ctx.tris[tid]
						// Fast triangle AABB reject
						dx := max(tp.bmin.x - px, max(f32(0), px - tp.bmax.x))
						dy := max(tp.bmin.y - py, max(f32(0), py - tp.bmax.y))
						dz := max(tp.bmin.z - pz, max(f32(0), pz - tp.bmax.z))
						if dx*dx + dy*dy + dz*dz >= min_d2 do continue

						q := sdf_closest_point_on_triangle(p, tp.a, tp.b, tp.c)
						d2 := linalg.length2(p - q)
						if d2 < min_d2 do min_d2 = d2
					}

					// If local brick triangle list missed (near edge of band), check all triangles if small
					if min_d2 >= nb2 && len(ctx.tris) <= 512 {
						for &tp in ctx.tris {
							dx := max(tp.bmin.x - px, max(f32(0), px - tp.bmax.x))
							dy := max(tp.bmin.y - py, max(f32(0), py - tp.bmax.y))
							dz := max(tp.bmin.z - pz, max(f32(0), pz - tp.bmax.z))
							if dx*dx + dy*dy + dz*dz >= min_d2 do continue
							q := sdf_closest_point_on_triangle(p, tp.a, tp.b, tp.c)
							d2 := linalg.length2(p - q)
							if d2 < min_d2 do min_d2 = d2
						}
					}

					d := math.sqrt(min_d2)
					inside := ctx.sign_votes[yz_off + lx] >= 2
					samples[row_base + lx] = -d if inside else d
				}
			}
		}
	}
}

@(private = "file")
_Edge_Key :: struct {
	a, b: u32,
}

// Bakes an arbitrary triangle mesh into a GPU-ready Sparse Narrow-Band SDF Brickmap.
sdf_bake_mesh_brickmap :: proc(
	verts:              [][3]f32,
	indices:            []u32,
	target_res:         int = 32,
	narrow_band_voxels: f32 = 3.0,
	use_parallel:       bool = true,
	alloc               := context.allocator,
) -> ^SDF_Brickmap {
	if len(verts) < 3 || len(indices) < 3 do return nil

	bm := new(SDF_Brickmap, alloc)
	bm.brick_indices = make([dynamic]i32, 0, 64, alloc)
	bm.brick_active_bits = make([dynamic]u64, 0, 4, alloc)
	bm.coarse_sdf = make([dynamic]f32, 0, 128, alloc)
	bm.bricks = make([dynamic]SDF_Brick, 0, 64, alloc)
	bm.surface_verts = make([dynamic][3]f32, len(verts), alloc)
	copy(bm.surface_verts[:], verts)

	tri_n := len(indices) / 3
	bm.surface_tris = make([dynamic][3]u32, 0, tri_n, alloc)
	bm.surface_edges = make([dynamic][2]u32, 0, tri_n * 2, alloc)
	bm.surface_samples = make([dynamic][3]f32, 0, min(len(verts), 512), alloc)

	scratch := runtime.default_allocator()
	edge_set := make(map[_Edge_Key]struct{}, tri_n * 2, scratch)
	defer delete(edge_set)
	for ti in 0 ..< tri_n {
		i0 := indices[ti * 3 + 0]
		i1 := indices[ti * 3 + 1]
		i2 := indices[ti * 3 + 2]
		if int(i0) >= len(verts) || int(i1) >= len(verts) || int(i2) >= len(verts) do continue
		append(&bm.surface_tris, [3]u32{i0, i1, i2})
		pairs := [3][2]u32{{i0, i1}, {i1, i2}, {i2, i0}}
		for e in pairs {
			ea, eb := min(e[0], e[1]), max(e[0], e[1])
			k := _Edge_Key{ea, eb}
			if k not_in edge_set {
				edge_set[k] = {}
				append(&bm.surface_edges, [2]u32{ea, eb})
			}
		}
	}
	if len(bm.surface_tris) == 0 {
		sdf_brickmap_destroy(bm, alloc)
		return nil
	}

	// Stride surface sample points for fast SDF-vs-SDF broad contact seeding
	samp_step := max(len(verts) / 512, 1)
	for vi := 0; vi < len(verts) && len(bm.surface_samples) < 512; vi += samp_step {
		append(&bm.surface_samples, verts[vi])
	}

	bmin := verts[0]
	bmax := verts[0]
	for v in verts[1:] {
		bmin = linalg.min(bmin, v)
		bmax = linalg.max(bmax, v)
	}
	bm.aabb_min = bmin
	bm.aabb_max = bmax

	ext := bmax - bmin
	max_span := max(ext.x, max(ext.y, ext.z), 0.05)
	eff_res := max(target_res, 16)
	vox_sz := max_span / f32(eff_res - 4)
	pad := vox_sz * 2.5
	grid_min := bmin - [3]f32{pad, pad, pad}
	grid_max := bmax + [3]f32{pad, pad, pad}
	grid_ext := grid_max - grid_min

	brick_span := vox_sz * f32(SDF_BRICK_DIM)
	bx_n := max(int(math.ceil(grid_ext.x / brick_span)), 1)
	by_n := max(int(math.ceil(grid_ext.y / brick_span)), 1)
	bz_n := max(int(math.ceil(grid_ext.z / brick_span)), 1)

	// Center padded grid around mesh AABB center
	total_ext := [3]f32{f32(bx_n), f32(by_n), f32(bz_n)} * brick_span
	mesh_center := (bmin + bmax) * 0.5
	bm.origin = mesh_center - total_ext * 0.5
	bm.voxel_size = vox_sz
	bm.inv_voxel_size = 1.0 / vox_sz
	bm.narrow_band = max(vox_sz * narrow_band_voxels, vox_sz * 2.0)
	bm.grid_bricks = {i32(bx_n), i32(by_n), i32(bz_n)}

	total_bricks := bx_n * by_n * bz_n
	resize(&bm.brick_indices, total_bricks)
	for i in 0 ..< total_bricks do bm.brick_indices[i] = SDF_BRICK_EMPTY_AIR
	words := (total_bricks + 63) / 64
	resize(&bm.brick_active_bits, words)

	// Precompute triangle AABBs and bin into active narrow-band bricks
	tris_pre := make([]_Tri_Pre, len(bm.surface_tris), scratch)
	defer delete(tris_pre, scratch)
	tri_counts := make([]int, total_bricks, scratch)
	defer delete(tri_counts, scratch)
	nb := bm.narrow_band
	nb_pad := [3]f32{nb + vox_sz, nb + vox_sz, nb + vox_sz}
	inv_brick := 1.0 / brick_span

	for t, ti in bm.surface_tris {
		a := verts[t[0]]
		b := verts[t[1]]
		c := verts[t[2]]
		tmin := linalg.min(a, linalg.min(b, c))
		tmax := linalg.max(a, linalg.max(b, c))
		tris_pre[ti] = _Tri_Pre{a = a, b = b, c = c, bmin = tmin, bmax = tmax}

		lo := (tmin - nb_pad - bm.origin) * inv_brick
		hi := (tmax + nb_pad - bm.origin) * inv_brick
		x0 := clamp(int(math.floor(lo.x)), 0, bx_n - 1)
		y0 := clamp(int(math.floor(lo.y)), 0, by_n - 1)
		z0 := clamp(int(math.floor(lo.z)), 0, bz_n - 1)
		x1 := clamp(int(math.floor(hi.x)), 0, bx_n - 1)
		y1 := clamp(int(math.floor(hi.y)), 0, by_n - 1)
		z1 := clamp(int(math.floor(hi.z)), 0, bz_n - 1)
		for bz in z0 ..= z1 {
			for by in y0 ..= y1 {
				for bx in x0 ..= x1 {
					bi := (bz * by_n + by) * bx_n + bx
					tri_counts[bi] += 1
				}
			}
		}
	}

	tri_offsets := make([]int, total_bricks, scratch)
	defer delete(tri_offsets, scratch)
	active_list := make([dynamic]i32, 0, total_bricks, scratch)
	defer delete(active_list)
	total_refs := 0
	for bi in 0 ..< total_bricks {
		tri_offsets[bi] = total_refs
		total_refs += tri_counts[bi]
		if tri_counts[bi] > 0 {
			bm.brick_indices[bi] = i32(len(bm.bricks))
			append(&bm.bricks, SDF_Brick{})
			append(&active_list, i32(bi))
			bm.brick_active_bits[bi >> 6] |= (u64(1) << uint(bi & 63))
		}
	}

	tri_ids := make([]u32, max(total_refs, 1), scratch)
	defer delete(tri_ids, scratch)
	tri_cursor := make([]int, total_bricks, scratch)
	defer delete(tri_cursor, scratch)
	copy(tri_cursor, tri_offsets)
	for &tp, ti in tris_pre {
		lo := (tp.bmin - nb_pad - bm.origin) * inv_brick
		hi := (tp.bmax + nb_pad - bm.origin) * inv_brick
		x0 := clamp(int(math.floor(lo.x)), 0, bx_n - 1)
		y0 := clamp(int(math.floor(lo.y)), 0, by_n - 1)
		z0 := clamp(int(math.floor(lo.z)), 0, bz_n - 1)
		x1 := clamp(int(math.floor(hi.x)), 0, bx_n - 1)
		y1 := clamp(int(math.floor(hi.y)), 0, by_n - 1)
		z1 := clamp(int(math.floor(hi.z)), 0, bz_n - 1)
		for bz in z0 ..= z1 {
			for by in y0 ..= y1 {
				for bx in x0 ..= x1 {
					bi := (bz * by_n + by) * bx_n + bx
					tri_ids[tri_cursor[bi]] = u32(ti)
					tri_cursor[bi] += 1
				}
			}
		}
	}

	nx := bx_n * SDF_BRICK_DIM + 1
	ny := by_n * SDF_BRICK_DIM + 1
	nz := bz_n * SDF_BRICK_DIM + 1
	sign_votes := _compute_3axis_sign_grid(tris_pre, bm.origin, vox_sz, nx, ny, nz, bmin, bmax, scratch)
	defer delete(sign_votes, scratch)

	job_ctx := _Bake_Job_Ctx{
		bm            = bm,
		tris          = tris_pre,
		sign_votes    = sign_votes,
		nx            = nx,
		ny            = ny,
		active_list   = active_list[:],
		brick_tri_off = tri_offsets,
		brick_tri_cnt = tri_counts,
		brick_tri_ids = tri_ids,
		narrow_band   = nb,
	}
	if use_parallel && len(active_list) >= 4 {
		core.job_parallel_for(len(active_list), 1, _bake_brick_worker, &job_ctx)
	} else {
		_bake_brick_worker(0, len(active_list), &job_ctx)
	}

	// Classify remaining inactive bricks as interior solid (-2) or exterior air (-1)
	nxy := nx * ny
	for bz in 0 ..< bz_n {
		cg_z := bz * SDF_BRICK_DIM + 4
		for by in 0 ..< by_n {
			cg_y := by * SDF_BRICK_DIM + 4
			for bx in 0 ..< bx_n {
				bi := (bz * by_n + by) * bx_n + bx
				if bm.brick_indices[bi] >= 0 do continue
				center := bm.origin + [3]f32{f32(bx) + 0.5, f32(by) + 0.5, f32(bz) + 0.5} * brick_span
				if center.x < bmin.x || center.x > bmax.x ||
				   center.y < bmin.y || center.y > bmax.y ||
				   center.z < bmin.z || center.z > bmax.z {
					continue
				}
				cg_x := bx * SDF_BRICK_DIM + 4
				if sign_votes[cg_z * nxy + cg_y * nx + cg_x] >= 2 {
					bm.brick_indices[bi] = SDF_BRICK_SOLID_INNER
				}
			}
		}
	}

	// Build coarse brick-corner SDF + 2-pass Fast Sweeping for smooth far-field gradient fallback
	px_n := bx_n + 1
	py_n := by_n + 1
	pz_n := bz_n + 1
	resize(&bm.coarse_sdf, px_n * py_n * pz_n)
	for cz in 0 ..< pz_n {
		gz := cz * SDF_BRICK_DIM
		for cy in 0 ..< py_n {
			gy := cy * SDF_BRICK_DIM
			for cx in 0 ..< px_n {
				idx := (cz * py_n + cy) * px_n + cx
				// Try to read exact sample from an adjacent active brick
				got := false
				if cx < bx_n && cy < by_n && cz < bz_n {
					bi := (cz * by_n + cy) * bx_n + cx
					if bid := bm.brick_indices[bi]; bid >= 0 {
						bm.coarse_sdf[idx] = bm.bricks[bid].samples[0]
						got = true
					}
				}
				if !got && cx > 0 && cy < by_n && cz < bz_n {
					bi := (cz * by_n + cy) * bx_n + (cx - 1)
					if bid := bm.brick_indices[bi]; bid >= 0 {
						bm.coarse_sdf[idx] = bm.bricks[bid].samples[SDF_BRICK_DIM]
						got = true
					}
				}
				if !got {
					gx := cx * SDF_BRICK_DIM
					inside := sign_votes[gz * nxy + gy * nx + gx] >= 2
					bm.coarse_sdf[idx] = -1e4 if inside else 1e4
				}
			}
		}
	}

	// Fast Sweeping passes on coarse grid so far-field distance/gradients are Euclidean
	sweeps := [4][3]int{{1, 1, 1}, {-1, -1, -1}, {1, -1, 1}, {-1, 1, -1}}
	for sw in sweeps {
		sx := 0 if sw.x > 0 else (px_n - 1)
		sy := 0 if sw.y > 0 else (py_n - 1)
		sz := 0 if sw.z > 0 else (pz_n - 1)
		for cz := sz; cz >= 0 && cz < pz_n; cz += sw.z {
			for cy := sy; cy >= 0 && cy < py_n; cy += sw.y {
				for cx := sx; cx >= 0 && cx < px_n; cx += sw.x {
					idx := (cz * py_n + cy) * px_n + cx
					cur := bm.coarse_sdf[idx]
					sgn := f32(-1.0) if cur < 0 else f32(1.0)
					best_abs := abs(cur)
					nbs := [6][3]int{{-1, 0, 0}, {1, 0, 0}, {0, -1, 0}, {0, 1, 0}, {0, 0, -1}, {0, 0, 1}}
					for d in nbs {
						nx, ny, nz := cx + d.x, cy + d.y, cz + d.z
						if nx < 0 || nx >= px_n || ny < 0 || ny >= py_n || nz < 0 || nz >= pz_n do continue
						nv := bm.coarse_sdf[(nz * py_n + ny) * px_n + nx]
						if (nv < 0) == (cur < 0) {
							cand := abs(nv) + brick_span
							if cand < best_abs do best_abs = cand
						} else {
							cand := max(brick_span - abs(nv), 0.1 * brick_span)
							if cand < best_abs do best_abs = cand
						}
					}
					bm.coarse_sdf[idx] = sgn * best_abs
				}
			}
		}
	}

	// Compute signed mesh volume, COM (with open-mesh grid fallback), and box-approximated inertia tensor
	vol_sum := f32(0.0)
	com_sum := [3]f32{0, 0, 0}
	for t in bm.surface_tris {
		a := verts[t[0]]
		b := verts[t[1]]
		c := verts[t[2]]
		v6 := linalg.dot(a, linalg.cross(b, c))
		vol_sum += v6
		com_sum += (a + b + c) * (v6 * 0.25)
	}
	bm.volume = max(abs(vol_sum / 6.0), 1e-4)
	if abs(vol_sum) > 1e-5 {
		bm.center_of_mass = com_sum / vol_sum
	} else {
		bm.center_of_mass = (bmin + bmax) * 0.5
	}
	com_oob := bm.center_of_mass.x < bmin.x - 0.01 || bm.center_of_mass.x > bmax.x + 0.01 ||
	           bm.center_of_mass.y < bmin.y - 0.01 || bm.center_of_mass.y > bmax.y + 0.01 ||
	           bm.center_of_mass.z < bmin.z - 0.01 || bm.center_of_mass.z > bmax.z + 0.01
	if abs(vol_sum) <= 1e-5 || com_oob {
		vox_cnt := 0
		vox_sum := [3]f32{0, 0, 0}
		for gz in 0 ..< nz {
			pz := bm.origin.z + f32(gz) * vox_sz
			z_off := gz * nxy
			for gy in 0 ..< ny {
				py := bm.origin.y + f32(gy) * vox_sz
				y_off := z_off + gy * nx
				for gx in 0 ..< nx {
					if sign_votes[y_off + gx] >= 2 {
						px := bm.origin.x + f32(gx) * vox_sz
						vox_sum += {px, py, pz}
						vox_cnt += 1
					}
				}
			}
		}
		if vox_cnt > 0 {
			bm.center_of_mass = vox_sum / f32(vox_cnt)
			bm.volume = max(f32(vox_cnt) * vox_sz * vox_sz * vox_sz, f32(1e-4))
		} else {
			bm.center_of_mass = (bmin + bmax) * 0.5
			bm.volume = max(ext.x * ext.y * ext.z * 0.25, f32(1e-4))
		}
	}
	bm.inertia_diag = {
		(ext.y*ext.y + ext.z*ext.z) / 12.0,
		(ext.x*ext.x + ext.z*ext.z) / 12.0,
		(ext.x*ext.x + ext.y*ext.y) / 12.0,
	}

	// Build tight brick-indexed triangle lists for local Mesh_SDF feature culling
	surf_counts := make([]int, total_bricks, scratch)
	defer delete(surf_counts, scratch)
	tight_pad := [3]f32{vox_sz * 0.5, vox_sz * 0.5, vox_sz * 0.5}
	for &tp in tris_pre {
		lo := (tp.bmin - tight_pad - bm.origin) * inv_brick
		hi := (tp.bmax + tight_pad - bm.origin) * inv_brick
		x0 := clamp(int(math.floor(lo.x)), 0, bx_n - 1)
		y0 := clamp(int(math.floor(lo.y)), 0, by_n - 1)
		z0 := clamp(int(math.floor(lo.z)), 0, bz_n - 1)
		x1 := clamp(int(math.floor(hi.x)), 0, bx_n - 1)
		y1 := clamp(int(math.floor(hi.y)), 0, by_n - 1)
		z1 := clamp(int(math.floor(hi.z)), 0, bz_n - 1)
		for bz in z0 ..= z1 {
			for by in y0 ..= y1 {
				for bx in x0 ..= x1 {
					bi := (bz * by_n + by) * bx_n + bx
					surf_counts[bi] += 1
				}
			}
		}
	}
	bm.brick_tri_off = make([dynamic]i32, total_bricks, alloc)
	bm.brick_tri_cnt = make([dynamic]i32, total_bricks, alloc)
	surf_total := 0
	for bi in 0 ..< total_bricks {
		bm.brick_tri_off[bi] = i32(surf_total)
		bm.brick_tri_cnt[bi] = i32(surf_counts[bi])
		surf_total += surf_counts[bi]
	}
	bm.brick_tri_ids = make([dynamic]u32, surf_total, alloc)
	surf_cursor := make([]int, total_bricks, scratch)
	defer delete(surf_cursor, scratch)
	for bi in 0 ..< total_bricks {
		surf_cursor[bi] = int(bm.brick_tri_off[bi])
	}
	for &tp, ti in tris_pre {
		lo := (tp.bmin - tight_pad - bm.origin) * inv_brick
		hi := (tp.bmax + tight_pad - bm.origin) * inv_brick
		x0 := clamp(int(math.floor(lo.x)), 0, bx_n - 1)
		y0 := clamp(int(math.floor(lo.y)), 0, by_n - 1)
		z0 := clamp(int(math.floor(lo.z)), 0, bz_n - 1)
		x1 := clamp(int(math.floor(hi.x)), 0, bx_n - 1)
		y1 := clamp(int(math.floor(hi.y)), 0, by_n - 1)
		z1 := clamp(int(math.floor(hi.z)), 0, bz_n - 1)
		for bz in z0 ..= z1 {
			for by in y0 ..= y1 {
				for bx in x0 ..= x1 {
					bi := (bz * by_n + by) * bx_n + bx
					bm.brick_tri_ids[surf_cursor[bi]] = u32(ti)
					surf_cursor[bi] += 1
				}
			}
		}
	}

	// Build deterministic per-brick extremal + 2x2x2 deduped support points (eliminates substep gather_step flicker)
	bm.brick_pt_off = make([dynamic]i32, total_bricks, alloc)
	bm.brick_pt_cnt = make([dynamic]i32, total_bricks, alloc)
	bm.brick_pts    = make([dynamic][3]f32, 0, len(active_list) * 16, alloc)
	SUPPORT_DIRS :: [14][3]f32{
		{ 1,  0,  0}, {-1,  0,  0},
		{ 0,  1,  0}, { 0, -1,  0},
		{ 0,  0,  1}, { 0,  0, -1},
		{ 1,  1,  1}, {-1,  1,  1}, { 1, -1,  1}, {-1, -1,  1},
		{ 1,  1, -1}, {-1,  1, -1}, { 1, -1, -1}, {-1, -1, -1},
	}
	dedup_d2 := (0.15 * vox_sz) * (0.15 * vox_sz)
	pad_v := 0.5 * vox_sz
	for bz in 0 ..< bz_n {
		for by in 0 ..< by_n {
			for bx in 0 ..< bx_n {
				bi := (bz * by_n + by) * bx_n + bx
				pt_off := i32(len(bm.brick_pts))
				bm.brick_pt_off[bi] = pt_off
				t_cnt := int(bm.brick_tri_cnt[bi])
				if t_cnt <= 0 {
					bm.brick_pt_cnt[bi] = 0
					continue
				}
				t_off := int(bm.brick_tri_off[bi])
				t_ids := bm.brick_tri_ids[t_off : t_off + t_cnt]

				b_lo := bm.origin + [3]f32{f32(bx), f32(by), f32(bz)} * brick_span
				b_hi := b_lo + [3]f32{brick_span, brick_span, brick_span}
				b_mid := (b_lo + b_hi) * 0.5
				p_lo := b_lo - [3]f32{pad_v, pad_v, pad_v}
				p_hi := b_hi + [3]f32{pad_v, pad_v, pad_v}

				ext_best_dot: [14]f32
				for di in 0 ..< 14 do ext_best_dot[di] = -1e30
				ext_best_pt: [14][3]f32
				ext_has: [14]bool

				cell_best_r2: [8]f32
				for ci in 0 ..< 8 do cell_best_r2[ci] = -1.0
				cell_best_pt: [8][3]f32
				cell_has: [8]bool

				found_inside := 0
				update_cands :: #force_inline proc(
					v: [3]f32, b_mid, mesh_center: [3]f32, dirs: [14][3]f32,
					ext_best_dot: ^[14]f32, ext_best_pt: ^[14][3]f32, ext_has: ^[14]bool,
					cell_best_r2: ^[8]f32, cell_best_pt: ^[8][3]f32, cell_has: ^[8]bool,
				) {
					for d_v, di in dirs {
						dot_val := d_v.x * v.x + d_v.y * v.y + d_v.z * v.z
						if dot_val > ext_best_dot[di] {
							ext_best_dot[di] = dot_val
							ext_best_pt[di] = v
							ext_has[di] = true
						}
					}
					ci := (1 if v.x >= b_mid.x else 0) | ((1 if v.y >= b_mid.y else 0) << 1) | ((1 if v.z >= b_mid.z else 0) << 2)
					r2 := linalg.length2(v - mesh_center)
					if r2 > cell_best_r2[ci] {
						cell_best_r2[ci] = r2
						cell_best_pt[ci] = v
						cell_has[ci] = true
					}
				}

				for tid in t_ids {
					t := bm.surface_tris[tid]
					for k in 0 ..< 3 {
						v := verts[t[k]]
						if v.x >= p_lo.x && v.x <= p_hi.x && v.y >= p_lo.y && v.y <= p_hi.y && v.z >= p_lo.z && v.z <= p_hi.z {
							found_inside += 1
							update_cands(v, b_mid, mesh_center, SUPPORT_DIRS, &ext_best_dot, &ext_best_pt, &ext_has, &cell_best_r2, &cell_best_pt, &cell_has)
						}
					}
				}
				if found_inside == 0 {
					for tid in t_ids {
						t := bm.surface_tris[tid]
						v0, v1, v2 := verts[t[0]], verts[t[1]], verts[t[2]]
						cent := (v0 + v1 + v2) * (1.0 / 3.0)
						update_cands(cent, b_mid, mesh_center, SUPPORT_DIRS, &ext_best_dot, &ext_best_pt, &ext_has, &cell_best_r2, &cell_best_pt, &cell_has)
						update_cands(v0, b_mid, mesh_center, SUPPORT_DIRS, &ext_best_dot, &ext_best_pt, &ext_has, &cell_best_r2, &cell_best_pt, &cell_has)
						update_cands(v1, b_mid, mesh_center, SUPPORT_DIRS, &ext_best_dot, &ext_best_pt, &ext_has, &cell_best_r2, &cell_best_pt, &cell_has)
						update_cands(v2, b_mid, mesh_center, SUPPORT_DIRS, &ext_best_dot, &ext_best_pt, &ext_has, &cell_best_r2, &cell_best_pt, &cell_has)
					}
				}

				accepted: [22][3]f32
				acc_cnt := 0
				try_accept :: #force_inline proc(pt: [3]f32, accepted: ^[22][3]f32, acc_cnt: ^int, dedup_d2: f32) {
					for i in 0 ..< acc_cnt^ {
						if linalg.length2(accepted[i] - pt) <= dedup_d2 do return
					}
					if acc_cnt^ < len(accepted^) {
						accepted[acc_cnt^] = pt
						acc_cnt^ += 1
					}
				}
				for di in 0 ..< 14 {
					if ext_has[di] do try_accept(ext_best_pt[di], &accepted, &acc_cnt, dedup_d2)
				}
				for ci in 0 ..< 8 {
					if cell_has[ci] do try_accept(cell_best_pt[ci], &accepted, &acc_cnt, dedup_d2)
				}
				for i in 0 ..< acc_cnt {
					append(&bm.brick_pts, accepted[i])
				}
				bm.brick_pt_cnt[bi] = i32(acc_cnt)
			}
		}
	}
	return bm
}

@(private = "file")
_pack_convex_simd :: proc(cp: ^SDF_Convex_Proxy, alloc := context.allocator) {
	// Pack planes into 8-wide SIMD SoA lanes (pad unused lanes with w=1e30 -> dot - w = -1e30, strictly inside)
	p_chunks := max((len(cp.planes) + 7) / 8, 1)
	cp.plane_nx = make([dynamic]simd.f32x8, p_chunks, alloc)
	cp.plane_ny = make([dynamic]simd.f32x8, p_chunks, alloc)
	cp.plane_nz = make([dynamic]simd.f32x8, p_chunks, alloc)
	cp.plane_w  = make([dynamic]simd.f32x8, p_chunks, alloc)
	for ci in 0 ..< p_chunks {
		anx, any, anz, aw: [8]f32
		for lane in 0 ..< 8 {
			pi := ci * 8 + lane
			if pi < len(cp.planes) {
				pl := cp.planes[pi]
				anx[lane] = pl.x
				any[lane] = pl.y
				anz[lane] = pl.z
				aw[lane]  = pl.w
			} else {
				anx[lane] = 0.0
				any[lane] = 0.0
				anz[lane] = 0.0
				aw[lane]  = 1e30
			}
		}
		cp.plane_nx[ci] = transmute(simd.f32x8)anx
		cp.plane_ny[ci] = transmute(simd.f32x8)any
		cp.plane_nz[ci] = transmute(simd.f32x8)anz
		cp.plane_w[ci]  = transmute(simd.f32x8)aw
	}

	// Pack vertices into 8-wide SIMD SoA lanes (pad unused lanes with verts[0])
	if len(cp.verts) > 0 {
		v_chunks := (len(cp.verts) + 7) / 8
		cp.vert_x = make([dynamic]simd.f32x8, v_chunks, alloc)
		cp.vert_y = make([dynamic]simd.f32x8, v_chunks, alloc)
		cp.vert_z = make([dynamic]simd.f32x8, v_chunks, alloc)
		v0 := cp.verts[0]
		for ci in 0 ..< v_chunks {
			avx, avy, avz: [8]f32
			for lane in 0 ..< 8 {
				vi := ci * 8 + lane
				v := cp.verts[vi] if vi < len(cp.verts) else v0
				avx[lane] = v.x
				avy[lane] = v.y
				avz[lane] = v.z
			}
			cp.vert_x[ci] = transmute(simd.f32x8)avx
			cp.vert_y[ci] = transmute(simd.f32x8)avy
			cp.vert_z[ci] = transmute(simd.f32x8)avz
		}
	} else {
		cp.vert_x = make([dynamic]simd.f32x8, 0, 0, alloc)
		cp.vert_y = make([dynamic]simd.f32x8, 0, 0, alloc)
		cp.vert_z = make([dynamic]simd.f32x8, 0, 0, alloc)
	}

	// Precompute edge half-lengths so narrowphase edge culling needs zero sqrt() per edge
	cp.edge_half_lens = make([dynamic]f32, len(cp.edges), alloc)
	for e, ei in cp.edges {
		cp.edge_half_lens[ei] = 0.5 * linalg.length(cp.verts[e[1]] - cp.verts[e[0]])
	}

	// Precompute deduplicated unit edge directions in local space for O(1) SAT cross-axes
	u_cnt := 0
	for e in cp.edges {
		d := cp.verts[e[1]] - cp.verts[e[0]]
		d2 := linalg.length2(d)
		if d2 < 1e-10 do continue
		du := d / math.sqrt(d2)
		dup := false
		for k in 0 ..< u_cnt {
			if abs(linalg.dot(cp.unique_edge_dirs[k], du)) > 0.999 {
				dup = true
				break
			}
		}
		if !dup && u_cnt < 12 {
			cp.unique_edge_dirs[u_cnt] = du
			u_cnt += 1
		}
	}
	cp.unique_edge_count = u8(u_cnt)
}

// Estimates an interior/corner reference point of `planes` by intersecting the 3 most orthogonal
// planes via Cramer's rule so clipping quads center on the hull at any world offset (not `{0,0,0}`).
@(private = "file")
_planes_estimate_ref_point :: proc(planes: [][4]f32) -> [3]f32 {
	n := len(planes)
	if n < 3 do return {0, 0, 0}
	p0 := planes[0]
	n0 := [3]f32{p0.x, p0.y, p0.z}
	i1 := -1
	best_c1 := f32(0.0)
	for i in 1 ..< n {
		ni := [3]f32{planes[i].x, planes[i].y, planes[i].z}
		c := linalg.length2(linalg.cross(n0, ni))
		if c > best_c1 {
			best_c1 = c
			i1 = i
		}
	}
	if i1 < 0 || best_c1 < 1e-6 do return n0 * p0.w

	p1 := planes[i1]
	n1 := [3]f32{p1.x, p1.y, p1.z}
	n0xn1 := linalg.cross(n0, n1)
	i2 := -1
	best_det := f32(0.0)
	for i in 1 ..< n {
		if i == i1 do continue
		ni := [3]f32{planes[i].x, planes[i].y, planes[i].z}
		d := abs(linalg.dot(n0xn1, ni))
		if d > best_det {
			best_det = d
			i2 = i
		}
	}
	if i2 < 0 || best_det < 1e-5 do return n0 * p0.w

	p2 := planes[i2]
	n2 := [3]f32{p2.x, p2.y, p2.z}
	det := linalg.dot(n0, linalg.cross(n1, n2))
	if abs(det) < 1e-5 do return n0 * p0.w
	return (p0.w * linalg.cross(n1, n2) +
	        p1.w * linalg.cross(n2, n0) +
	        p2.w * linalg.cross(n0, n1)) / det
}

// Self-contained convex half-space boundary builder (`dot(n, x) - d <= 0` is inside).
// Clips an oversized polygon on each plane against all other half-spaces to extract
// exact vertices, unique edges, triangulated faces, bounds, volume, and SIMD SoA lanes.
// Returns `nil` if the half-space intersection is empty or degenerate (< 4 vertices / < 4 tris).
sdf_convex_proxy_from_planes :: proc(planes: [][4]f32, alloc := context.allocator) -> ^SDF_Convex_Proxy {
	cp := new(SDF_Convex_Proxy, alloc)
	cp.planes = make([dynamic][4]f32, 0, len(planes), alloc)
	for pl in planes {
		n := linalg.normalize0([3]f32{pl.x, pl.y, pl.z})
		nl := linalg.length([3]f32{pl.x, pl.y, pl.z})
		if nl < 1e-6 do continue
		append(&cp.planes, [4]f32{n.x, n.y, n.z, pl.w / nl})
	}
	if len(cp.planes) < 4 {
		sdf_convex_proxy_destroy(cp, alloc)
		return nil
	}
	cp.verts = make([dynamic][3]f32, 0, 32, alloc)
	cp.edges = make([dynamic][2]u32, 0, 48, alloc)
	cp.tris = make([dynamic][3]u32, 0, 32, alloc)

	edge_set := make(map[_Edge_Key]struct{}, 64, context.temp_allocator)
	poly := make([dynamic][3]f32, 0, 32, context.temp_allocator)
	poly_next := make([dynamic][3]f32, 0, 32, context.temp_allocator)

	find_or_add_vert :: proc(verts: ^[dynamic][3]f32, v: [3]f32) -> u32 {
		for ev, idx in verts^ {
			if linalg.length2(ev - v) < 1e-8 do return u32(idx)
		}
		append(verts, v)
		return u32(len(verts^) - 1)
	}

	EPS :: f32(5e-5)
	BIG :: f32(2048.0)
	ref_pt := _planes_estimate_ref_point(cp.planes[:])
	used_planes := make([dynamic][4]f32, 0, len(cp.planes), context.temp_allocator)
	for pi_idx in 0 ..< len(cp.planes) {
		pl := cp.planes[pi_idx]
		n := [3]f32{pl.x, pl.y, pl.z}
		ref := [3]f32{0, 1, 0} if abs(n.y) < 0.9 else [3]f32{1, 0, 0}
		u := linalg.normalize0(linalg.cross(ref, n))
		v := linalg.normalize0(linalg.cross(n, u))
		c := ref_pt + n * (pl.w - linalg.dot(n, ref_pt))

		clear(&poly)
		append(&poly, c - u * BIG - v * BIG)
		append(&poly, c + u * BIG - v * BIG)
		append(&poly, c + u * BIG + v * BIG)
		append(&poly, c - u * BIG + v * BIG)

		for pj_idx in 0 ..< len(cp.planes) {
			if pj_idx == pi_idx do continue
			cp_j := cp.planes[pj_idx]
			nj := [3]f32{cp_j.x, cp_j.y, cp_j.z}
			dj := cp_j.w
			clear(&poly_next)
			pn := len(poly)
			if pn < 3 do break
			for k in 0 ..< pn {
				a := poly[k]
				b := poly[(k + 1) % pn]
				da := linalg.dot(nj, a) - dj
				db := linalg.dot(nj, b) - dj
				in_a := da <= EPS
				in_b := db <= EPS
				if in_a && in_b {
					append(&poly_next, b)
				} else if in_a && !in_b {
					denom := da - db
					t := clamp(da / denom, f32(0.0), f32(1.0)) if abs(denom) > 1e-12 else f32(0.5)
					append(&poly_next, a + (b - a) * t)
				} else if !in_a && in_b {
					denom := da - db
					t := clamp(da / denom, f32(0.0), f32(1.0)) if abs(denom) > 1e-12 else f32(0.5)
					append(&poly_next, a + (b - a) * t)
					append(&poly_next, b)
				}
			}
			clear(&poly)
			append(&poly, ..poly_next[:])
		}

		if len(poly) < 3 do continue
		face_ids := make([dynamic]u32, 0, len(poly), context.temp_allocator)
		for fv in poly {
			vid := find_or_add_vert(&cp.verts, fv)
			if len(face_ids) == 0 || face_ids[len(face_ids) - 1] != vid {
				append(&face_ids, vid)
			}
		}
		if len(face_ids) >= 2 && face_ids[len(face_ids) - 1] == face_ids[0] {
			pop(&face_ids)
		}
		if len(face_ids) < 3 do continue
		append(&used_planes, pl)

		// Ensure CCW winding matches face normal `n`
		e1 := cp.verts[face_ids[1]] - cp.verts[face_ids[0]]
		e2 := cp.verts[face_ids[2]] - cp.verts[face_ids[0]]
		if linalg.dot(linalg.cross(e1, e2), n) < 0 {
			for i := 0; i < len(face_ids) / 2; i += 1 {
				face_ids[i], face_ids[len(face_ids) - 1 - i] = face_ids[len(face_ids) - 1 - i], face_ids[i]
			}
		}

		for fi in 0 ..< len(face_ids) {
			a := face_ids[fi]
			b := face_ids[(fi + 1) % len(face_ids)]
			k := _Edge_Key{min(a, b), max(a, b)}
			if k not_in edge_set {
				edge_set[k] = {}
				append(&cp.edges, [2]u32{a, b})
			}
		}
		for fi in 1 ..< len(face_ids) - 1 {
			append(&cp.tris, [3]u32{face_ids[0], face_ids[fi], face_ids[fi + 1]})
		}
	}

	if len(cp.verts) < 4 || len(cp.tris) < 4 {
		sdf_convex_proxy_destroy(cp, alloc)
		return nil
	}

	if len(used_planes) >= 4 && len(used_planes) < len(cp.planes) {
		clear(&cp.planes)
		append(&cp.planes, ..used_planes[:])
	}

	if len(cp.verts) > 0 {
		vmin := cp.verts[0]
		vmax := cp.verts[0]
		sum_v := [3]f32{0, 0, 0}
		max_r2 := f32(0.0)
		for v in cp.verts {
			vmin = linalg.min(vmin, v)
			vmax = linalg.max(vmax, v)
			sum_v += v
			r2 := linalg.length2(v)
			if r2 > max_r2 do max_r2 = r2
		}
		cp.aabb_min = vmin
		cp.aabb_max = vmax
		cp.bound_radius = math.sqrt(max_r2)
		// Exact analytical volume & volume-weighted tetrahedral center of mass (not raw vertex average,
		// which shifts COM toward dense-vertex faces on sliced wedges and chamfered hulls!).
		ref_v := cp.verts[0]
		vol6 := f32(0.0)
		com_num := [3]f32{0, 0, 0}
		for t in cp.tris {
			a := cp.verts[t[0]] - ref_v
			b := cp.verts[t[1]] - ref_v
			c := cp.verts[t[2]] - ref_v
			dv := linalg.dot(a, linalg.cross(b, c))
			vol6 += dv
			com_num += (a + b + c) * dv
		}
		if abs(vol6) > 1e-8 {
			cp.centroid = ref_v + com_num / (4.0 * vol6)
			cp.volume = max(abs(vol6) / 6.0, 1e-4)
		} else {
			cp.centroid = sum_v / f32(len(cp.verts))
			cp.volume = 1e-4
		}
	} else {
		cp.volume = 1e-4
	}

	_pack_convex_simd(cp, alloc)
	return cp
}

// Recenters `cp` in-place so `cp.centroid == {0,0,0}`, updating vertices, planes, AABB,
// bound_radius, and SIMD SoA lanes with zero heap allocations. Returns the original centroid offset.
sdf_convex_proxy_recenter_to_com :: proc(cp: ^SDF_Convex_Proxy) -> [3]f32 {
	if cp == nil || len(cp.verts) == 0 do return {}
	c := cp.centroid
	if linalg.length2(c) <= 1e-10 do return {}

	vmin := [3]f32{ 1e30,  1e30,  1e30}
	vmax := [3]f32{-1e30, -1e30, -1e30}
	max_r2 := f32(0.0)
	for &v in cp.verts {
		v -= c
		vmin = linalg.min(vmin, v)
		vmax = linalg.max(vmax, v)
		r2 := linalg.length2(v)
		if r2 > max_r2 do max_r2 = r2
	}
	for &pl in cp.planes {
		pl.w -= pl.x * c.x + pl.y * c.y + pl.z * c.z
	}
	cp.aabb_min = vmin
	cp.aabb_max = vmax
	cp.bound_radius = math.sqrt(max_r2)
	cp.centroid = {0, 0, 0}

	// Update SIMD SoA plane distances & vertices in-place (zero allocations)
	for ci in 0 ..< len(cp.plane_w) {
		aw: [8]f32
		for lane in 0 ..< 8 {
			pi := ci * 8 + lane
			aw[lane] = cp.planes[pi].w if pi < len(cp.planes) else f32(1e30)
		}
		cp.plane_w[ci] = transmute(simd.f32x8)aw
	}
	vcx := simd.f32x8(c.x)
	vcy := simd.f32x8(c.y)
	vcz := simd.f32x8(c.z)
	for ci in 0 ..< len(cp.vert_x) {
		cp.vert_x[ci] -= vcx
		cp.vert_y[ci] -= vcy
		cp.vert_z[ci] -= vcz
	}
	return c
}

// Builds a tight `SDF_Convex_Proxy` around an arbitrary 3D point cloud via incremental
// 3D quickhull/giftwrap planes (or AABB box planes if points are degenerate).
sdf_convex_proxy_from_points :: proc(pts: [][3]f32, alloc := context.allocator) -> ^SDF_Convex_Proxy {
	if len(pts) == 0 {
		box := [6][4]f32{{-1,0,0,0.05},{1,0,0,0.05},{0,-1,0,0.05},{0,1,0,0.05},{0,0,-1,0.05},{0,0,1,0.05}}
		return sdf_convex_proxy_from_planes(box[:], alloc)
	}
	vmin, vmax := pts[0], pts[0]
	for p in pts {
		vmin = linalg.min(vmin, p)
		vmax = linalg.max(vmax, p)
	}
	ext := vmax - vmin
	if len(pts) < 4 || ext.x < 1e-4 || ext.y < 1e-4 || ext.z < 1e-4 {
		lo := linalg.min(vmin, vmax - [3]f32{0.01, 0.01, 0.01})
		hi := linalg.max(vmax, vmin + [3]f32{0.01, 0.01, 0.01})
		box := [6][4]f32{
			{ 1, 0, 0,  hi.x}, {-1, 0, 0, -lo.x},
			{ 0, 1, 0,  hi.y}, { 0,-1, 0, -lo.y},
			{ 0, 0, 1,  hi.z}, { 0, 0,-1, -lo.z},
		}
		return sdf_convex_proxy_from_planes(box[:], alloc)
	}

	// Find an extreme non-coplanar tetrahedron
	i0 := 0
	for p, i in pts {
		if p.x < pts[i0].x do i0 = i
	}
	i1 := 0
	best_d2 := f32(-1.0)
	for p, i in pts {
		d2 := linalg.length2(p - pts[i0])
		if d2 > best_d2 { best_d2 = d2; i1 = i }
	}
	e01 := pts[i1] - pts[i0]
	i2 := 0
	best_area := f32(-1.0)
	for p, i in pts {
		ar := linalg.length2(linalg.cross(p - pts[i0], e01))
		if ar > best_area { best_area = ar; i2 = i }
	}
	fn := linalg.normalize0(linalg.cross(pts[i1] - pts[i0], pts[i2] - pts[i0]))
	if linalg.length2(fn) < 1e-6 {
		box := [6][4]f32{
			{ 1, 0, 0,  vmax.x}, {-1, 0, 0, -vmin.x},
			{ 0, 1, 0,  vmax.y}, { 0,-1, 0, -vmin.y},
			{ 0, 0, 1,  vmax.z}, { 0, 0,-1, -vmin.z},
		}
		return sdf_convex_proxy_from_planes(box[:], alloc)
	}
	i3 := 0
	best_h := f32(-1.0)
	for p, i in pts {
		h := abs(linalg.dot(p - pts[i0], fn))
		if h > best_h { best_h = h; i3 = i }
	}
	if best_h < 1e-4 {
		box := [6][4]f32{
			{ 1, 0, 0,  vmax.x + 0.005}, {-1, 0, 0, -vmin.x + 0.005},
			{ 0, 1, 0,  vmax.y + 0.005}, { 0,-1, 0, -vmin.y + 0.005},
			{ 0, 0, 1,  vmax.z + 0.005}, { 0, 0,-1, -vmin.z + 0.005},
		}
		return sdf_convex_proxy_from_planes(box[:], alloc)
	}

	Hull_Face :: struct {
		a, b, c: int,
		n:       [3]f32,
		d:       f32,
		alive:   bool,
	}
	cent := (pts[i0] + pts[i1] + pts[i2] + pts[i3]) * 0.25
	make_face :: proc(pts: [][3]f32, a, b, c: int, interior: [3]f32) -> Hull_Face {
		n := linalg.normalize0(linalg.cross(pts[b] - pts[a], pts[c] - pts[a]))
		if linalg.dot(n, pts[a] - interior) < 0 {
			b2, c2 := c, b
			n = -n
			d := linalg.dot(n, pts[a])
			return Hull_Face{a = a, b = b2, c = c2, n = n, d = d, alive = true}
		}
		d := linalg.dot(n, pts[a])
		return Hull_Face{a = a, b = b, c = c, n = n, d = d, alive = true}
	}

	faces := make([dynamic]Hull_Face, 0, 64, context.temp_allocator)
	append(&faces, make_face(pts, i0, i1, i2, cent))
	append(&faces, make_face(pts, i0, i1, i3, cent))
	append(&faces, make_face(pts, i1, i2, i3, cent))
	append(&faces, make_face(pts, i2, i0, i3, cent))

	H_Edge :: struct { u, v: int }
	horizon := make([dynamic]H_Edge, 0, 32, context.temp_allocator)

	for _ in 0 ..< min(len(pts), 64) {
		best_pt := -1
		best_dist := f32(2e-4)
		for p, pi in pts {
			for &f in faces {
				if !f.alive do continue
				d := linalg.dot(f.n, p) - f.d
				if d > best_dist {
					best_dist = d
					best_pt = pi
				}
			}
		}
		if best_pt < 0 do break

		p := pts[best_pt]
		clear(&horizon)
		for &f in faces {
			if !f.alive do continue
			if linalg.dot(f.n, p) - f.d > 1e-4 {
				f.alive = false
				edges := [3]H_Edge{{f.a, f.b}, {f.b, f.c}, {f.c, f.a}}
				for ed in edges {
					// If reverse edge is already in horizon, cancel interior edge; else add.
					matched := false
					for hi := len(horizon) - 1; hi >= 0; hi -= 1 {
						if horizon[hi].u == ed.v && horizon[hi].v == ed.u {
							unordered_remove(&horizon, hi)
							matched = true
							break
						}
					}
					if !matched {
						append(&horizon, ed)
					}
				}
			}
		}
		for ed in horizon {
			nf := make_face(pts, ed.u, ed.v, best_pt, cent)
			if linalg.length2(nf.n) > 0.5 {
				append(&faces, nf)
			}
		}
	}

	planes := make([dynamic][4]f32, 0, 32, context.temp_allocator)
	for &f in faces {
		if !f.alive || linalg.length2(f.n) < 0.5 do continue
		dup := false
		for pl in planes {
			if linalg.dot(f.n, [3]f32{pl.x, pl.y, pl.z}) > 0.998 && abs(f.d - pl.w) < 1e-3 {
				dup = true
				break
			}
		}
		if !dup {
			append(&planes, [4]f32{f.n.x, f.n.y, f.n.z, f.d})
		}
	}
	if len(planes) >= 4 {
		if cp := sdf_convex_proxy_from_planes(planes[:], alloc); cp != nil {
			return cp
		}
	}
	box := [6][4]f32{
		{ 1, 0, 0,  vmax.x + 0.005}, {-1, 0, 0, -vmin.x + 0.005},
		{ 0, 1, 0,  vmax.y + 0.005}, { 0,-1, 0, -vmin.y + 0.005},
		{ 0, 0, 1,  vmax.z + 0.005}, { 0, 0,-1, -vmin.z + 0.005},
	}
	return sdf_convex_proxy_from_planes(box[:], alloc)
}

// ============================================================================
// PROCEDURAL MESH & CONVEX GENERATORS (Hex Balls, Concave Arch, Bolt & Nut)
// ============================================================================

// Creates half-space planes for a faceted Hexagonal Ball (20 planes).
sdf_gen_hex_ball_planes :: proc(radius: f32 = 0.25, alloc := context.allocator) -> [dynamic][4]f32 {
	planes := make([dynamic][4]f32, 0, 20, alloc)
	add_p :: proc(pls: ^[dynamic][4]f32, n: [3]f32, d: f32) {
		nn := linalg.normalize0(n)
		append(pls, [4]f32{nn.x, nn.y, nn.z, d})
	}
	add_p(&planes, {0,  1, 0}, radius)
	add_p(&planes, {0, -1, 0}, radius)
	for i in 0 ..< 6 {
		ang := f32(i) * (f32(math.PI) / 3.0)
		cx := math.cos(ang)
		sz := math.sin(ang)
		add_p(&planes, {cx, 0, sz}, radius)
		add_p(&planes, {cx * 0.7071,  0.7071, sz * 0.7071}, radius * 0.96)
		add_p(&planes, {cx * 0.7071, -0.7071, sz * 0.7071}, radius * 0.96)
	}
	return planes
}

// Generates a watertight concave arch/notched block mesh (`verts`, `indices`) centered at origin.
sdf_gen_concave_arch_mesh :: proc(
	width:  f32 = 2.0,
	height: f32 = 2.0,
	depth:  f32 = 1.2,
	arch_w: f32 = 1.1,
	arch_h: f32 = 1.25,
	alloc   := context.allocator,
) -> (verts: [dynamic][3]f32, indices: [dynamic]u32) {
	verts = make([dynamic][3]f32, 0, 64, alloc)
	indices = make([dynamic]u32, 0, 128, alloc)

	add_box :: proc(vs: ^[dynamic][3]f32, is: ^[dynamic]u32, c, hs: [3]f32) {
		base := u32(len(vs^))
		corners := [8][3]f32{
			{c.x - hs.x, c.y - hs.y, c.z - hs.z},
			{c.x + hs.x, c.y - hs.y, c.z - hs.z},
			{c.x + hs.x, c.y + hs.y, c.z - hs.z},
			{c.x - hs.x, c.y + hs.y, c.z - hs.z},
			{c.x - hs.x, c.y - hs.y, c.z + hs.z},
			{c.x + hs.x, c.y - hs.y, c.z + hs.z},
			{c.x + hs.x, c.y + hs.y, c.z + hs.z},
			{c.x - hs.x, c.y + hs.y, c.z + hs.z},
		}
		for cr in corners do append(vs, cr)
		tris := [12][3]u32{
			{0, 2, 1}, {0, 3, 2}, // -Z
			{4, 5, 6}, {4, 6, 7}, // +Z
			{0, 1, 5}, {0, 5, 4}, // -Y
			{3, 6, 2}, {3, 7, 6}, // +Y
			{0, 4, 7}, {0, 7, 3}, // -X
			{1, 2, 6}, {1, 6, 5}, // +X
		}
		for t in tris {
			append(is, base + t[0], base + t[1], base + t[2])
		}
	}

	hw := width * 0.5
	hh := height * 0.5
	hd := depth * 0.5
	pillar_w := max((width - arch_w) * 0.5, 0.15)
	lintel_h := max(height - arch_h, 0.2)

	// Left pillar, right pillar, and top lintel forming an open concave archway in the middle!
	add_box(&verts, &indices, {-hw + pillar_w * 0.5, -hh + arch_h * 0.5, 0}, {pillar_w * 0.5, arch_h * 0.5, hd})
	add_box(&verts, &indices, { hw - pillar_w * 0.5, -hh + arch_h * 0.5, 0}, {pillar_w * 0.5, arch_h * 0.5, hd})
	add_box(&verts, &indices, {0, hh - lintel_h * 0.5, 0}, {hw, lintel_h * 0.5, hd})
	return
}

// Generates a watertight helical V-thread Bolt shaft along local Y axis (`0 .. turns * pitch`).
sdf_gen_threaded_bolt_mesh :: proc(
	root_r:        f32 = 0.24,
	outer_r:       f32 = 0.34,
	pitch:         f32 = 0.28,
	turns:         f32 = 4.0,
	segs_per_turn: int = 20,
	alloc          := context.allocator,
) -> (verts: [dynamic][3]f32, indices: [dynamic]u32) {
	verts = make([dynamic][3]f32, 0, 512, alloc)
	indices = make([dynamic]u32, 0, 2048, alloc)

	total_segs := max(int(math.round(turns * f32(segs_per_turn))), segs_per_turn)
	rings := total_segs + 1
	// Profile per angular slice (3 vertices): root-bottom, crest-mid, root-top
	// Wait: a continuous helical sweep uses 2 rings per turn offset by `pitch * theta / 2pi`!
	// Even cleaner and 100% watertight: build a solid cylinder with radius modulated by a
	// helical triangle wave in (theta, y) across `(y_steps x segs_per_turn)`!
	y_steps := max(int(math.round(turns * 20.0)), 24)
	total_h := turns * pitch
	half_h := total_h * 0.5

	for iy in 0 ..= y_steps {
		v := f32(iy) / f32(y_steps)
		y := -half_h + v * total_h
		for iseg in 0 ..< segs_per_turn {
			theta := (f32(iseg) / f32(segs_per_turn)) * (2.0 * f32(math.PI))
			// Phase referenced to y=0 so Nut & Bolt align cleanly at y = k * pitch
			phase := math.mod(y / pitch - theta / (2.0 * f32(math.PI)), 1.0)
			if phase < 0 do phase += 1.0
			tri_wave := 1.0 - abs(2.0 * phase - 1.0) // 0 at root, 1 at crest
			end_fade := clamp(min(v * 10.0, (1.0 - v) * 10.0), 0.0, 1.0)
			r := root_r + (outer_r - root_r) * tri_wave * end_fade
			append(&verts, [3]f32{r * math.cos(theta), y, r * math.sin(theta)})
		}
	}

	bot_center := u32(len(verts))
	append(&verts, [3]f32{0, -half_h, 0})
	top_center := u32(len(verts))
	append(&verts, [3]f32{0,  half_h, 0})

	for iy in 0 ..< y_steps {
		r0 := u32(iy * segs_per_turn)
		r1 := u32((iy + 1) * segs_per_turn)
		for iseg in 0 ..< segs_per_turn {
			next := u32((iseg + 1) % segs_per_turn)
			cur  := u32(iseg)
			a := r0 + cur
			b := r0 + next
			c := r1 + next
			d := r1 + cur
			// Outward normal (CCW when viewed from outside)
			append(&indices, a, c, b)
			append(&indices, a, d, c)
		}
	}
	for iseg in 0 ..< segs_per_turn {
		cur  := u32(iseg)
		next := u32((iseg + 1) % segs_per_turn)
		append(&indices, bot_center, cur, next)
		top_r := u32(y_steps * segs_per_turn)
		append(&indices, top_center, top_r + next, top_r + cur)
	}
	_ = rings
	return
}

// Generates a watertight helical V-thread Nut mesh (inner helical bore + outer hexagonal collar).
sdf_gen_threaded_nut_mesh :: proc(
	inner_minor_r: f32 = 0.295,
	inner_major_r: f32 = 0.395,
	outer_r:       f32 = 0.62,
	pitch:         f32 = 0.28,
	turns:         f32 = 1.6,
	segs_per_turn: int = 24,
	alloc          := context.allocator,
) -> (verts: [dynamic][3]f32, indices: [dynamic]u32) {
	verts = make([dynamic][3]f32, 0, 512, alloc)
	indices = make([dynamic]u32, 0, 2048, alloc)

	y_steps := max(int(math.round(turns * 20.0)), 20)
	total_h := turns * pitch
	half_h := total_h * 0.5

	// Inner helical bore rings (`0 .. y_steps`) + outer hexagonal rings (`y_steps+1 .. 2*y_steps+1`)
	for iy in 0 ..= y_steps {
		v := f32(iy) / f32(y_steps)
		y := -half_h + v * total_h
		for iseg in 0 ..< segs_per_turn {
			theta := (f32(iseg) / f32(segs_per_turn)) * (2.0 * f32(math.PI))
			phase := math.mod(y / pitch - theta / (2.0 * f32(math.PI)), 1.0)
			if phase < 0 do phase += 1.0
			tri_wave := 1.0 - abs(2.0 * phase - 1.0) // 0 -> minor, 1 -> major groove
			r := inner_minor_r + (inner_major_r - inner_minor_r) * tri_wave
			append(&verts, [3]f32{r * math.cos(theta), y, r * math.sin(theta)})
		}
	}

	outer_base := u32(len(verts))
	for iy in 0 ..= y_steps {
		v := f32(iy) / f32(y_steps)
		y := -half_h + v * total_h
		for iseg in 0 ..< segs_per_turn {
			theta := (f32(iseg) / f32(segs_per_turn)) * (2.0 * f32(math.PI))
			// Hexagonal outer profile: r(theta) = outer_r / cos(mod(theta, pi/3) - pi/6)
			sector := math.mod(theta, f32(math.PI) / 3.0) - f32(math.PI) / 6.0
			r := outer_r / max(math.cos(sector), 0.75)
			append(&verts, [3]f32{r * math.cos(theta), y, r * math.sin(theta)})
		}
	}

	// Inner bore wall (normals point INWARD toward Y axis!)
	for iy in 0 ..< y_steps {
		r0 := u32(iy * segs_per_turn)
		r1 := u32((iy + 1) * segs_per_turn)
		for iseg in 0 ..< segs_per_turn {
			cur  := u32(iseg)
			next := u32((iseg + 1) % segs_per_turn)
			a := r0 + cur
			b := r0 + next
			c := r1 + next
			d := r1 + cur
			append(&indices, a, b, c)
			append(&indices, a, c, d)
		}
	}

	// Outer hex wall (normals point OUTWARD)
	for iy in 0 ..< y_steps {
		r0 := outer_base + u32(iy * segs_per_turn)
		r1 := outer_base + u32((iy + 1) * segs_per_turn)
		for iseg in 0 ..< segs_per_turn {
			cur  := u32(iseg)
			next := u32((iseg + 1) % segs_per_turn)
			a := r0 + cur
			b := r0 + next
			c := r1 + next
			d := r1 + cur
			append(&indices, a, c, b)
			append(&indices, a, d, c)
		}
	}

	// Bottom and Top annular caps
	bot_in  := u32(0)
	bot_out := outer_base
	top_in  := u32(y_steps * segs_per_turn)
	top_out := outer_base + u32(y_steps * segs_per_turn)
	for iseg in 0 ..< segs_per_turn {
		cur  := u32(iseg)
		next := u32((iseg + 1) % segs_per_turn)
		// Bottom cap (-Y)
		append(&indices, bot_in + cur, bot_out + cur, bot_out + next)
		append(&indices, bot_in + cur, bot_out + next, bot_in + next)
		// Top cap (+Y)
		append(&indices, top_in + cur, top_out + next, top_out + cur)
		append(&indices, top_in + cur, top_in + next, top_out + next)
	}
	return
}
