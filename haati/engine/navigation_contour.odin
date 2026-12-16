package engine

// =============================================================================
// Recast-Style NavMesh Region Pruning, Contour Simplification & Triangulation
// =============================================================================
// Operates on per-tile 2.5D heightfield masks (`navigation_tiled.odin`):
//   1. Connected-component small-island pruning (removes isolated box/crate/pillar
//      top scraps that don't touch tile borders and fall below minimum area/width).
//   2. Per-region grid-edge contour tracing (non-crossing saddle rule) + Douglas-Peucker
//      simplification preserving tile-border transition vertices for exact stitching.
//   3. Eberly rightmost-hole bridging + max-quality ear-clipping triangulation with
//      true per-vertex height sampling & sloped normals (plus automatic greedy-rect
//      fallback if any degenerate loop fails verification).

import "core:math"
import "core:math/linalg"
import "core:slice"

@(private = "package")
_HF_MAX_SPANS :: 4

@(private = "package")
_HF_Cell :: struct {
	ys:    [_HF_MAX_SPANS]f32,
	count: u8,
}

// 1. Prunes tiny isolated walkable islands (box tops, narrow barricades, pillar caps)
// that do NOT touch the outer apron boundary of the tile grid.
@(private = "package")
_nav_prune_small_islands :: proc(
	cells:           []_HF_Cell,
	walk_mask:       []u8,
	g:               int,
	step_height:     f32,
	min_cells:       int,
	min_span_cells:  int,
) {
	if min_cells <= 1 || g <= 2 do return
	total := g * g
	visited := make([]u8, total, context.temp_allocator)
	queue   := make([dynamic][3]i16, 0, 128, context.temp_allocator)
	comp    := make([dynamic][3]i16, 0, 128, context.temp_allocator)

	DX := [4]int{-1, 1, 0, 0}
	DZ := [4]int{0, 0, -1, 1}
	step_tol := step_height + 0.05

	for gz in 0 ..< g {
		for gx in 0 ..< g {
			cidx := gz * g + gx
			wm := walk_mask[cidx]
			if wm == 0 do continue
			cell := &cells[cidx]
			for si in 0 ..< int(cell.count) {
				bit := u8(1) << u32(si)
				if (wm & bit) == 0 || (visited[cidx] & bit) != 0 do continue

				clear(&queue)
				clear(&comp)
				visited[cidx] |= bit
				append(&queue, [3]i16{i16(gx), i16(gz), i16(si)})
				touches_outer := false
				min_x, max_x := gx, gx
				min_z, max_z := gz, gz

				head := 0
				for head < len(queue) {
					cur := queue[head]
					head += 1
					append(&comp, cur)
					cx, cz, csi := int(cur.x), int(cur.y), int(cur.z)
					if cx == 0 || cx == g - 1 || cz == 0 || cz == g - 1 {
						touches_outer = true
					}
					if cx < min_x do min_x = cx
					if cx > max_x do max_x = cx
					if cz < min_z do min_z = cz
					if cz > max_z do max_z = cz

					cy := cells[cz * g + cx].ys[csi]
					for d in 0 ..< 4 {
						nx := cx + DX[d]
						nz := cz + DZ[d]
						if nx < 0 || nx >= g || nz < 0 || nz >= g do continue
						nidx := nz * g + nx
						nwm := walk_mask[nidx]
						if nwm == 0 do continue
						ncell := &cells[nidx]
						for nsi in 0 ..< int(ncell.count) {
							nbit := u8(1) << u32(nsi)
							if (nwm & nbit) == 0 || (visited[nidx] & nbit) != 0 do continue
							if abs(ncell.ys[nsi] - cy) <= step_tol {
								visited[nidx] |= nbit
								append(&queue, [3]i16{i16(nx), i16(nz), i16(nsi)})
							}
						}
					}
				}

				span_w := max_x - min_x + 1
				span_h := max_z - min_z + 1
				if !touches_outer && (len(comp) < min_cells || min(span_w, span_h) < min_span_cells) {
					for item in comp {
						idx := int(item.y) * g + int(item.x)
						walk_mask[idx] &~= (u8(1) << u32(item.z))
					}
				}
			}
		}
	}
}

@(private = "file")
_Contour_Pt :: struct {
	x:      i32,
	z:      i32,
	border: bool,
}

@(private = "file")
_tri_signed_area_xz :: #force_inline proc(a, b, c: [2]f32) -> f32 {
	// Upward (+Y) CCW winding in right-handed (X right, Z forward): cross(b-a, c-a).y > 0
	return (b.y - a.y) * (c.x - a.x) - (b.x - a.x) * (c.y - a.y)
}

@(private = "file")
_loop_signed_area :: proc(pts: []_Contour_Pt) -> i64 {
	n := len(pts)
	if n < 3 do return 0
	sum: i64 = 0
	for i in 0 ..< n {
		a := pts[i]
		b := pts[(i + 1) % n]
		sum += i64(a.z) * i64(b.x) - i64(a.x) * i64(b.z)
	}
	return sum
}

@(private = "file")
_pt_on_tile_border :: #force_inline proc(x, z, res: i32) -> bool {
	return x == 0 || x == res || z == 0 || z == res
}

@(private = "file")
_pt_is_tile_corner :: #force_inline proc(x, z, res: i32) -> bool {
	return (x == 0 || x == res) && (z == 0 || z == res)
}

@(private = "file")
_point_seg_dist2_xz :: proc(p, a, b: [2]f32) -> f32 {
	ab := b - a
	len2 := ab.x * ab.x + ab.y * ab.y
	if len2 < 1e-8 {
		d := p - a
		return d.x * d.x + d.y * d.y
	}
	t := clamp(((p.x - a.x) * ab.x + (p.y - a.y) * ab.y) / len2, f32(0.0), f32(1.0))
	proj := a + ab * t
	d := p - proj
	return d.x * d.x + d.y * d.y
}

@(private = "file")
_dp_mark_chain :: proc(pts: []_Contour_Pt, keep: []bool, i0, i1: int, max_err2: f32) {
	if i1 <= i0 + 1 do return
	a := [2]f32{f32(pts[i0].x), f32(pts[i0].z)}
	b := [2]f32{f32(pts[i1].x), f32(pts[i1].z)}
	best_idx := -1
	best_d2 := max_err2
	for i := i0 + 1; i < i1; i += 1 {
		d2 := _point_seg_dist2_xz({f32(pts[i].x), f32(pts[i].z)}, a, b)
		if d2 > best_d2 {
			best_d2 = d2
			best_idx = i
		}
	}
	if best_idx >= 0 {
		keep[best_idx] = true
		_dp_mark_chain(pts, keep, i0, best_idx, max_err2)
		_dp_mark_chain(pts, keep, best_idx, i1, max_err2)
	}
}

@(private = "file")
_simplify_contour_loop :: proc(raw: []_Contour_Pt, res: i32, max_err_cells: f32) -> [dynamic]_Contour_Pt {
	n := len(raw)
	out := make([dynamic]_Contour_Pt, 0, min(n, 32), context.temp_allocator)
	if n < 3 do return out

	// Step 1: remove purely collinear interior grid steps first (collapses straight runs to corners)
	corners := make([dynamic]_Contour_Pt, 0, n, context.temp_allocator)
	for i in 0 ..< n {
		p_prev := raw[(i + n - 1) % n]
		p_cur  := raw[i]
		p_next := raw[(i + 1) % n]
		dx1 := p_cur.x - p_prev.x
		dz1 := p_cur.z - p_prev.z
		dx2 := p_next.x - p_cur.x
		dz2 := p_next.z - p_cur.z
		border_trans := p_cur.border != p_prev.border || p_cur.border != p_next.border || _pt_is_tile_corner(p_cur.x, p_cur.z, res)
		if border_trans || (dx1 * dz2 - dz1 * dx2 != 0) {
			append(&corners, p_cur)
		}
	}
	m := len(corners)
	if m < 3 do return out

	// Step 2: identify mandatory anchor indices (all tile-border transition/corner vertices, or extreme diagonal pair)
	keep := make([]bool, m, context.temp_allocator)
	anchors := make([dynamic]int, 0, 16, context.temp_allocator)
	for i in 0 ..< m {
		c_prev := corners[(i + m - 1) % m]
		c_cur  := corners[i]
		c_next := corners[(i + 1) % m]
		// Any vertex touching the tile boundary where the boundary starts/ends/turns must stay exact for stitching!
		if c_cur.border && (!c_prev.border || !c_next.border || _pt_is_tile_corner(c_cur.x, c_cur.z, res) ||
			(c_cur.x - c_prev.x) * (c_next.z - c_cur.z) != (c_cur.z - c_prev.z) * (c_next.x - c_cur.x)) {
			keep[i] = true
			append(&anchors, i)
		}
	}
	if len(anchors) < 2 {
		clear(&anchors)
		min_i, max_i := 0, 0
		for i in 1 ..< m {
			if corners[i].x < corners[min_i].x || (corners[i].x == corners[min_i].x && corners[i].z < corners[min_i].z) {
				min_i = i
			}
			if corners[i].x > corners[max_i].x || (corners[i].x == corners[max_i].x && corners[i].z > corners[max_i].z) {
				max_i = i
			}
		}
		if min_i == max_i do max_i = (min_i + m / 2) % m
		if min_i > max_i do min_i, max_i = max_i, min_i
		keep[min_i] = true
		keep[max_i] = true
		append(&anchors, min_i)
		append(&anchors, max_i)
	}

	// Step 3: Douglas-Peucker between consecutive anchor pairs (wrapping around end -> start)
	max_err2 := max_err_cells * max_err_cells
	for ai in 0 ..< len(anchors) {
		a0 := anchors[ai]
		a1 := anchors[(ai + 1) % len(anchors)]
		// Skip simplifying segments that lie wholly along the tile border (already exact 2-point runs)
		if a1 > a0 {
			if corners[a0].border && corners[a1].border && a1 == a0 + 1 do continue
			_dp_mark_chain(corners[:], keep, a0, a1, max_err2)
		} else {
			// Wrapped segment [a0 .. m-1, 0 .. a1]
			span_len := (m - a0) + a1 + 1
			if span_len <= 2 do continue
			tmp_pts  := make([]_Contour_Pt, span_len, context.temp_allocator)
			tmp_keep := make([]bool, span_len, context.temp_allocator)
			for k in 0 ..< span_len {
				tmp_pts[k] = corners[(a0 + k) % m]
			}
			tmp_keep[0] = true
			tmp_keep[span_len - 1] = true
			_dp_mark_chain(tmp_pts, tmp_keep, 0, span_len - 1, max_err2)
			for k in 1 ..< span_len - 1 {
				if tmp_keep[k] {
					keep[(a0 + k) % m] = true
				}
			}
		}
	}

	for i in 0 ..< m {
		if keep[i] {
			append(&out, corners[i])
		}
	}
	// Ensure simplified loop stays non-degenerate (>= 3 vertices, non-zero area); else fall back to corners
	if len(out) < 3 || _loop_signed_area(out[:]) == 0 {
		clear(&out)
		for c in corners do append(&out, c)
	}
	return out
}

@(private = "file")
_pt_in_tri_strict_or_edge :: proc(p, a, b, c: [2]f32) -> bool {
	s1 := _tri_signed_area_xz(a, b, p)
	s2 := _tri_signed_area_xz(b, c, p)
	s3 := _tri_signed_area_xz(c, a, p)
	return s1 >= -1e-4 && s2 >= -1e-4 && s3 >= -1e-4
}

@(private = "file")
_bridge_hole_into_outer :: proc(outer: ^[dynamic][2]f32, hole: [][2]f32) -> bool {
	if len(outer^) < 3 || len(hole) < 3 do return false
	// Find rightmost vertex `m_idx` of hole
	m_idx := 0
	for i in 1 ..< len(hole) {
		if hole[i].x > hole[m_idx].x || (hole[i].x == hole[m_idx].x && hole[i].y < hole[m_idx].y) {
			m_idx = i
		}
	}
	M := hole[m_idx]

	// Cast +X ray from M to find closest intersection with outer boundary edge facing -X
	best_ix := f32(1e30)
	best_edge := -1
	on := len(outer^)
	for i in 0 ..< on {
		a := outer^[i]
		b := outer^[(i + 1) % on]
		// Outer boundary is CCW (+Y): edge facing left (-X) goes -Z (a.y >= M.y >= b.y, a.y > b.y)
		if a.y < M.y || b.y > M.y do continue
		if a.y == b.y do continue
		t := (M.y - b.y) / (a.y - b.y)
		ix := b.x + t * (a.x - b.x)
		if ix >= M.x - 1e-4 && ix < best_ix {
			best_ix = ix
			best_edge = i
		}
	}
	if best_edge < 0 do return false

	ea := outer^[best_edge]
	eb := outer^[(best_edge + 1) % on]
	I := [2]f32{best_ix, M.y}

	vis_idx := -1
	// If ray hit a vertex directly
	if abs(ea.y - M.y) < 1e-4 && abs(ea.x - best_ix) < 1e-4 {
		vis_idx = best_edge
	} else if abs(eb.y - M.y) < 1e-4 && abs(eb.x - best_ix) < 1e-4 {
		vis_idx = (best_edge + 1) % on
	} else {
		p_idx := ea.x >= eb.x ? best_edge : ((best_edge + 1) % on)
		P := outer^[p_idx]
		vis_idx = p_idx
		best_tan := f32(1e30)
		best_dist2 := f32(1e30)

		// Orient triangle (M, I, P) positively for containment test
		t0, t1, t2 := M, I, P
		if _tri_signed_area_xz(t0, t1, t2) < 0 {
			t1, t2 = t2, t1
		}
		for i in 0 ..< on {
			if i == p_idx do continue
			R := outer^[i]
			if R == M || R == P do continue
			// Check if R is a reflex vertex (negative turn)
			prev_v := outer^[(i + on - 1) % on]
			next_v := outer^[(i + 1) % on]
			if _tri_signed_area_xz(prev_v, R, next_v) >= 0 do continue
			if _pt_in_tri_strict_or_edge(R, t0, t1, t2) {
				dx := max(R.x - M.x, 1e-6)
				dy := abs(R.y - M.y)
				tan_a := dy / dx
				d2 := (R.x - M.x) * (R.x - M.x) + dy * dy
				if tan_a < best_tan - 1e-5 || (abs(tan_a - best_tan) <= 1e-5 && d2 < best_dist2) {
					best_tan = tan_a
					best_dist2 = d2
					vis_idx = i
				}
			}
		}
	}
	if vis_idx < 0 do return false

	// Splice: outer[0..=vis_idx] + hole[m_idx..] + hole[0..=m_idx] + outer[vis_idx..]
	merged := make([dynamic][2]f32, 0, on + len(hole) + 2, context.temp_allocator)
	for i in 0 ..= vis_idx do append(&merged, outer^[i])
	hn := len(hole)
	for k in 0 ..< hn do append(&merged, hole[(m_idx + k) % hn])
	append(&merged, hole[m_idx])
	for i := vis_idx; i < on; i += 1 do append(&merged, outer^[i])
	outer^ = merged
	return true
}

@(private = "file")
_ear_clip_polygon :: proc(poly: [][2]f32) -> (tris: [dynamic][3][2]f32, ok: bool) {
	n := len(poly)
	tris = make([dynamic][3][2]f32, 0, max(n - 2, 0), context.temp_allocator)
	if n < 3 do return tris, false

	idx := make([dynamic]int, n, context.temp_allocator)
	for i in 0 ..< n do idx[i] = i

	guard := n * n + 8
	for len(idx) > 3 && guard > 0 {
		guard -= 1
		m := len(idx)
		best_i := -1
		best_quality := f32(-1e30)

		for i in 0 ..< m {
			p0 := poly[idx[(i + m - 1) % m]]
			p1 := poly[idx[i]]
			p2 := poly[idx[(i + 1) % m]]
			area := _tri_signed_area_xz(p0, p1, p2)
			if area <= 1e-4 do continue

			// Ensure no other polygon vertex lies inside or on triangle (p0, p1, p2)
			blocked := false
			for j in 0 ..< m {
				if j == i || j == (i + m - 1) % m || j == (i + 1) % m do continue
				pv := poly[idx[j]]
				if pv == p0 || pv == p1 || pv == p2 do continue
				if _pt_in_tri_strict_or_edge(pv, p0, p1, p2) {
					blocked = true
					break
				}
			}
			if blocked do continue

			// Prefer well-shaped ears (high area / perimeter^2 -> avoids razor-thin needles)
			d0 := p1 - p0; d1 := p2 - p1; d2 := p0 - p2
			perim2 := (d0.x * d0.x + d0.y * d0.y) + (d1.x * d1.x + d1.y * d1.y) + (d2.x * d2.x + d2.y * d2.y)
			q := area / max(perim2, 1e-6)
			if q > best_quality {
				best_quality = q
				best_i = i
			}
		}

		if best_i < 0 {
			// Handle degenerate collinear bridge vertices (zero-area ear removal)
			removed_col := false
			for i in 0 ..< m {
				p0 := poly[idx[(i + m - 1) % m]]
				p1 := poly[idx[i]]
				p2 := poly[idx[(i + 1) % m]]
				if abs(_tri_signed_area_xz(p0, p1, p2)) <= 1e-4 {
					ordered_remove(&idx, i)
					removed_col = true
					break
				}
			}
			if !removed_col do return tris, false
			continue
		}

		a := poly[idx[(best_i + m - 1) % m]]
		b := poly[idx[best_i]]
		c := poly[idx[(best_i + 1) % m]]
		append(&tris, [3][2]f32{a, b, c})
		ordered_remove(&idx, best_i)
	}

	if len(idx) == 3 {
		a := poly[idx[0]]
		b := poly[idx[1]]
		c := poly[idx[2]]
		if _tri_signed_area_xz(a, b, c) > 1e-4 {
			append(&tris, [3][2]f32{a, b, c})
		}
	}
	return tris, len(tris) > 0
}

// Samples true world Y at integer grid vertex `(vx, vz)` from the region's adjacent cells.
@(private = "file")
_sample_region_vertex_y :: proc(
	vx, vz:   i32,
	res:      int,
	reg_id:   i32,
	cell_reg: []i32,
	cell_y:   []f32,
	fallback: f32,
) -> f32 {
	sum := f32(0.0)
	cnt := 0
	for dz in -1 ..= 0 {
		cz := int(vz) + dz
		if cz < 0 || cz >= res do continue
		for dx in -1 ..= 0 {
			cx := int(vx) + dx
			if cx < 0 || cx >= res do continue
			cidx := cz * res + cx
			if cell_reg[cidx] == reg_id {
				sum += cell_y[cidx]
				cnt += 1
			}
		}
	}
	if cnt > 0 do return sum / f32(cnt)
	return fallback
}

// Builds clean simplified contour triangles for all walkable spans in `[0..<res, 0..<res]`.
// Splits flat floors from sloped ramps along crease lines so slopes never flatten or fold,
// simplifies rotated-obstacle staircases into crisp straight edges, and falls back per-region
// to greedy rectangle merging if any complex saddle fails verification.
@(private = "package")
_nav_build_contour_polys :: proc(
	cells:           []_HF_Cell,
	walk_final_mask: []u8,
	res:             int,
	apron:           int,
	min_xz:          [2]f32,
	cs:              f32,
	step_height:     f32,
	is_coarse:       bool,
	out_polys:       ^[dynamic]Nav_Poly,
) {
	g := res + apron * 2
	n_cells := res * res
	used_mask   := make([]u8, n_cells, context.temp_allocator)
	cell_sloped := make([]u8, n_cells, context.temp_allocator)
	cell_reg    := make([]i32, n_cells, context.temp_allocator)
	cell_y      := make([]f32, n_cells, context.temp_allocator)
	reg_cells   := make([dynamic][3]i16, 0, 256, context.temp_allocator)
	queue       := make([dynamic][3]i16, 0, 256, context.temp_allocator)

	DX := [4]int{-1, 1, 0, 0}
	DZ := [4]int{0, 0, -1, 1}
	SLOPE_STEP_TOL :: f32(0.045)
	flat_step_tol  := min(step_height * 0.65, f32(0.24))
	step_tol       := step_height + 0.05
	max_err_cells  := is_coarse ? f32(0.65) : f32(1.15)
	next_reg_id    := i32(1)

	// Pre-classify genuinely sloped ramp cells (monotonic incline across an axis, or isolated
	// slope tip with no flat neighbors) so flat floors next to a discrete step/curb NEVER get
	// misclassified as sloped and swallowed into a ramp region.
	for iz in 0 ..< res {
		for ix in 0 ..< res {
			uidx := iz * res + ix
			gidx := (iz + apron) * g + (ix + apron)
			fm := walk_final_mask[gidx]
			if fm == 0 do continue
			cell0 := &cells[gidx]
			for si in 0 ..< int(cell0.count) {
				bit := u8(1) << u32(si)
				if (fm & bit) == 0 do continue
				y0 := cell0.ys[si]
				nb_y:   [4]f32
				nb_has: [4]bool
				flat_nb  := 0
				slope_nb := 0
				for d in 0 ..< 4 {
					nx, nz := ix + DX[d], iz + DZ[d]
					if nx < 0 || nx >= res || nz < 0 || nz >= res do continue
					ng := (nz + apron) * g + (nx + apron)
					nfm := walk_final_mask[ng]
					if nfm == 0 do continue
					best_dy := f32(1e30)
					best_y  := y0
					for nsi in 0 ..< int(cells[ng].count) {
						if (nfm & (u8(1) << u32(nsi))) == 0 do continue
						ny := cells[ng].ys[nsi]
						dy := abs(ny - y0)
						if dy <= step_tol && dy < best_dy {
							best_dy = dy
							best_y  = ny
						}
					}
					if best_dy <= step_tol {
						nb_has[d] = true
						nb_y[d]   = best_y
						if best_dy <= SLOPE_STEP_TOL {
							flat_nb += 1
						} else {
							slope_nb += 1
						}
					}
				}
				mono_x := nb_has[0] && nb_has[1] && ((nb_y[1] - y0) * (y0 - nb_y[0]) > 0) && abs(nb_y[1] - nb_y[0]) > SLOPE_STEP_TOL * 1.8
				mono_z := nb_has[2] && nb_has[3] && ((nb_y[3] - y0) * (y0 - nb_y[2]) > 0) && abs(nb_y[3] - nb_y[2]) > SLOPE_STEP_TOL * 1.8
				if mono_x || mono_z || (slope_nb >= 1 && flat_nb == 0) {
					cell_sloped[uidx] |= bit
				}
			}
		}
	}

	// Hoist reusable directed half-edge table once per tile (avoids 66 KB allocation per region!)
	_Half_Edge :: struct {
		sx, sz: i32,
		ex, ez: i32,
		dir:    u8,
		used:   bool,
	}
	vstride := res + 1
	out_edge_head := make([]i32, vstride * vstride * 4, context.temp_allocator)
	for k in 0 ..< len(out_edge_head) do out_edge_head[k] = -1
	edges := make([dynamic]_Half_Edge, 0, 512, context.temp_allocator)

	_add_he :: proc(edges: ^[dynamic]_Half_Edge, head_tbl: []i32, vstride: int, sx, sz, ex, ez: i32, dir: u8) {
		eidx := i32(len(edges^))
		append(edges, _Half_Edge{sx = sx, sz = sz, ex = ex, ez = ez, dir = dir})
		head_tbl[(int(sz) * vstride + int(sx)) * 4 + int(dir)] = eidx
	}

	for iz in 0 ..< res {
		for ix in 0 ..< res {
			uidx := iz * res + ix
			gidx := (iz + apron) * g + (ix + apron)
			fm := walk_final_mask[gidx]
			if fm == 0 do continue
			cell0 := &cells[gidx]
			for si in 0 ..< int(cell0.count) {
				bit := u8(1) << u32(si)
				if (fm & bit) == 0 || (used_mask[uidx] & bit) != 0 do continue

				reg_id := next_reg_id
				next_reg_id += 1
				seed_y := cell0.ys[si]
				seed_sloped := (cell_sloped[uidx] & bit) != 0

				// Flood-fill height-coherent 2D region (max 1 span per (ix, iz) so contour is strictly 2D!)
				clear(&reg_cells)
				clear(&queue)
				used_mask[uidx] |= bit
				cell_reg[uidx] = reg_id
				cell_y[uidx]   = seed_y
				append(&queue, [3]i16{i16(ix), i16(iz), i16(si)})

				y_sum := f32(0.0)
				reg_min_y := seed_y
				reg_max_y := seed_y
				head := 0
				for head < len(queue) {
					cur := queue[head]
					head += 1
					append(&reg_cells, cur)
					cx, cz, csi := int(cur.x), int(cur.y), int(cur.z)
					cy := cells[(cz + apron) * g + (cx + apron)].ys[csi]
					y_sum += cy
					if cy < reg_min_y do reg_min_y = cy
					if cy > reg_max_y do reg_max_y = cy

					for d in 0 ..< 4 {
						nx, nz := cx + DX[d], cz + DZ[d]
						if nx < 0 || nx >= res || nz < 0 || nz >= res do continue
						nu := nz * res + nx
						if cell_reg[nu] == reg_id do continue // 1 span per (x,z) per region
						ng := (nz + apron) * g + (nx + apron)
						nfm := walk_final_mask[ng]
						if nfm == 0 do continue
						ncell := &cells[ng]
						best_nsi := -1
						best_dy := f32(1e30)
						for nsi in 0 ..< int(ncell.count) {
							nbit := u8(1) << u32(nsi)
							if (nfm & nbit) == 0 || (used_mask[nu] & nbit) != 0 do continue
							nb_sloped := (cell_sloped[nu] & nbit) != 0
							if nb_sloped != seed_sloped do continue
							ny := ncell.ys[nsi]
							dy := abs(ny - cy)
							if seed_sloped {
								if dy <= step_tol && dy < best_dy {
									best_dy = dy
									best_nsi = nsi
								}
							} else {
								// Keep flat regions coplanar so ramps never fold into flat floors
								if dy <= SLOPE_STEP_TOL && abs(ny - seed_y) <= flat_step_tol && dy < best_dy {
									best_dy = dy
									best_nsi = nsi
								}
							}
						}
						if best_nsi >= 0 {
							used_mask[nu] |= (u8(1) << u32(best_nsi))
							cell_reg[nu] = reg_id
							cell_y[nu]   = ncell.ys[best_nsi]
							append(&queue, [3]i16{i16(nx), i16(nz), i16(best_nsi)})
						}
					}
				}

				avg_y := y_sum / f32(max(len(reg_cells), 1))
				use_per_vertex_y := seed_sloped || (reg_max_y - reg_min_y > 0.02)

				// Trace directed boundary half-edges on the (res+1)x(res+1) vertex grid
				// Directions: 0 = +Z (South), 1 = +X (East), 2 = -Z (North), 3 = -X (West)
				clear(&edges)

				for rc in reg_cells {
					rx, rz := int(rc.x), int(rc.y)
					// West neighbor missing -> +Z edge (rx, rz) -> (rx, rz+1)
					if rx == 0 || cell_reg[rz * res + (rx - 1)] != reg_id {
						_add_he(&edges, out_edge_head, vstride, i32(rx), i32(rz), i32(rx), i32(rz + 1), 0)
					}
					// South neighbor missing -> +X edge (rx, rz+1) -> (rx+1, rz+1)
					if rz == res - 1 || cell_reg[(rz + 1) * res + rx] != reg_id {
						_add_he(&edges, out_edge_head, vstride, i32(rx), i32(rz + 1), i32(rx + 1), i32(rz + 1), 1)
					}
					// East neighbor missing -> -Z edge (rx+1, rz+1) -> (rx+1, rz)
					if rx == res - 1 || cell_reg[rz * res + (rx + 1)] != reg_id {
						_add_he(&edges, out_edge_head, vstride, i32(rx + 1), i32(rz + 1), i32(rx + 1), i32(rz), 2)
					}
					// North neighbor missing -> -X edge (rx+1, rz) -> (rx, rz)
					if rz == 0 || cell_reg[(rz - 1) * res + rx] != reg_id {
						_add_he(&edges, out_edge_head, vstride, i32(rx + 1), i32(rz), i32(rx), i32(rz), 3)
					}
				}

				// Trace closed non-crossing loops using left-turn saddle priority: (dir+1)%4, dir, (dir+3)%4
				outer_loops := make([dynamic][dynamic]_Contour_Pt, 0, 2, context.temp_allocator)
				hole_loops  := make([dynamic][dynamic]_Contour_Pt, 0, 4, context.temp_allocator)
				trace_ok := true

				for ei in 0 ..< len(edges) {
					if edges[ei].used do continue
					loop := make([dynamic]_Contour_Pt, 0, 32, context.temp_allocator)
					cur_e := i32(ei)
					start_x := edges[ei].sx
					start_z := edges[ei].sz
					steps := 0
					max_steps := len(edges) + 2
					for cur_e >= 0 && steps < max_steps {
						steps += 1
						e := &edges[cur_e]
						if e.used {
							trace_ok = false
							break
						}
						e.used = true
						append(&loop, _Contour_Pt{
							x      = e.sx,
							z      = e.sz,
							border = _pt_on_tile_border(e.sx, e.sz, i32(res)),
						})
						if e.ex == start_x && e.ez == start_z {
							break
						}
						vbase := (int(e.ez) * vstride + int(e.ex)) * 4
						d_try := [3]u8{(e.dir + 1) & 3, e.dir, (e.dir + 3) & 3}
						next_e := i32(-1)
						for td in d_try {
							cand := out_edge_head[vbase + int(td)]
							if cand >= 0 && !edges[cand].used {
								next_e = cand
								break
							}
						}
						cur_e = next_e
					}
					if cur_e < 0 || steps >= max_steps || len(loop) < 3 {
						trace_ok = false
						break
					}
					simp := _simplify_contour_loop(loop[:], i32(res), max_err_cells)
					if len(simp) < 3 {
						trace_ok = false
						break
					}
					area2 := _loop_signed_area(simp[:])
					if area2 > 0 {
						append(&outer_loops, simp)
					} else if area2 < 0 {
						append(&hole_loops, simp)
					}
				}

				// Reset only entries touched by this region so the shared half-edge table stays clean at O(|edges|) cost.
				for e in edges {
					out_edge_head[(int(e.sz) * vstride + int(e.sx)) * 4 + int(e.dir)] = -1
				}

				tri_ok := trace_ok && len(outer_loops) == 1
				reg_tris: [dynamic][3][2]f32
				if tri_ok {
					outer_f := make([dynamic][2]f32, len(outer_loops[0]), context.temp_allocator)
					for pt, pi in outer_loops[0] {
						outer_f[pi] = {f32(pt.x), f32(pt.z)}
					}
					if len(hole_loops) > 0 {
						// Sort holes rightmost-X descending (Eberly requirement)
						_Hole_Sort :: struct {
							idx:   int,
							max_x: i32,
						}
						hs := make([]_Hole_Sort, len(hole_loops), context.temp_allocator)
						for hl, hi in hole_loops {
							mx := hl[0].x
							for pt in hl do if pt.x > mx do mx = pt.x
							hs[hi] = {idx = hi, max_x = mx}
						}
						slice.sort_by(hs, proc(a, b: _Hole_Sort) -> bool {
							return a.max_x > b.max_x
						})
						for h_item in hs {
							hl := hole_loops[h_item.idx]
							hf := make([][2]f32, len(hl), context.temp_allocator)
							for pt, pi in hl do hf[pi] = {f32(pt.x), f32(pt.z)}
							if !_bridge_hole_into_outer(&outer_f, hf) {
								tri_ok = false
								break
							}
						}
					}
					if tri_ok {
						reg_tris, tri_ok = _ear_clip_polygon(outer_f[:])
						if tri_ok {
							// Verify total triangulated area is consistent with region cells (safety guard)
							tri_area2 := f32(0.0)
							for tr in reg_tris {
								a2 := _tri_signed_area_xz(tr[0], tr[1], tr[2])
								if a2 <= 1e-4 {
									tri_ok = false
									break
								}
								tri_area2 += a2
							}
							exp_area2 := f32(len(reg_cells)) * 2.0
							if tri_area2 < exp_area2 * 0.45 || tri_area2 > exp_area2 * 1.65 {
								tri_ok = false
							}
						}
					}
				}

				if tri_ok {
					for tr in reg_tris {
						v: [3][3]f32
						for vi in 0 ..< 3 {
							gx_i := i32(math.round(tr[vi].x))
							gz_i := i32(math.round(tr[vi].y))
							vy := use_per_vertex_y \
								? _sample_region_vertex_y(gx_i, gz_i, res, reg_id, cell_reg, cell_y, avg_y) \
								: avg_y
							v[vi] = {min_xz.x + tr[vi].x * cs, vy, min_xz.y + tr[vi].y * cs}
						}
						nrm := linalg.normalize0(linalg.cross(v[1] - v[0], v[2] - v[0]))
						if nrm.y < 0.01 do nrm = {0, 1, 0}
						append(out_polys, Nav_Poly{
							verts     = v,
							center    = (v[0] + v[1] + v[2]) / 3.0,
							normal    = nrm,
							neighbors = {-1, -1, -1},
							walkable  = true,
						})
					}
				} else {
					// Guaranteed fallback: greedy 2D rectangle merge strictly over this region's cells
					_nav_emit_region_greedy_rects(res, reg_id, cell_reg, cell_y, min_xz, cs, out_polys)
				}
			}
		}
	}
}

@(private = "file")
_nav_emit_region_greedy_rects :: proc(
	res:       int,
	reg_id:    i32,
	cell_reg:  []i32,
	cell_y:    []f32,
	min_xz:    [2]f32,
	cs:        f32,
	out_polys: ^[dynamic]Nav_Poly,
) {
	done := make([]bool, res * res, context.temp_allocator)
	for iz in 0 ..< res {
		for ix in 0 ..< res {
			uidx := iz * res + ix
			if cell_reg[uidx] != reg_id || done[uidx] do continue
			base_y := cell_y[uidx]
			w := 1
			for ix + w < res {
				nu := iz * res + (ix + w)
				if cell_reg[nu] != reg_id || done[nu] || abs(cell_y[nu] - base_y) > 0.12 do break
				w += 1
			}
			h := 1
			row_l: for iz + h < res {
				for kx in 0 ..< w {
					nu := (iz + h) * res + (ix + kx)
					if cell_reg[nu] != reg_id || done[nu] || abs(cell_y[nu] - base_y) > 0.12 do break row_l
				}
				h += 1
			}
			ys := f32(0.0)
			for kz in 0 ..< h {
				for kx in 0 ..< w {
					nu := (iz + kz) * res + (ix + kx)
					done[nu] = true
					ys += cell_y[nu]
				}
			}
			ay := ys / f32(w * h)
			x0 := min_xz.x + f32(ix) * cs
			x1 := min_xz.x + f32(ix + w) * cs
			z0 := min_xz.y + f32(iz) * cs
			z1 := min_xz.y + f32(iz + h) * cs
			v00 := [3]f32{x0, ay, z0}
			v01 := [3]f32{x0, ay, z1}
			v11 := [3]f32{x1, ay, z1}
			v10 := [3]f32{x1, ay, z0}
			append(out_polys, Nav_Poly{verts = {v00, v01, v11}, center = (v00 + v01 + v11) / 3.0, normal = {0, 1, 0}, neighbors = {-1, -1, -1}, walkable = true})
			append(out_polys, Nav_Poly{verts = {v00, v11, v10}, center = (v00 + v11 + v10) / 3.0, normal = {0, 1, 0}, neighbors = {-1, -1, -1}, walkable = true})
		}
	}
}
