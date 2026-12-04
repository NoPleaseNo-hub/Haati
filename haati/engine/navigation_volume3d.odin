package engine

// =============================================================================
// 3D Volumetric Air Occupancy Grid (`NavVolume3D`) + 3D Flying A* Pathfinder
// =============================================================================
// - Sparse 16m x 16m x 16m chunks aligned 1:1 with `NAV_TILE_SIZE` XZ columns.
// - Each chunk stores 16x16x16 = 4096 1.0m voxels in `[64]u64` (512 bytes!).
// - Rasterized asynchronously on worker threads from the exact same triangle
//   snapshot used by the 2.5D tiled NavMesh (`job.tris`), so level geometry is
//   only gathered once.
// - Serves two systems in lockstep:
//     1. True 3D flying enemy A* (`nav3d_find_path`) with string-pull smoothing.
//     2. O(1) air-vs-solid checks & wall-clearance queries (`nav3d_is_point_free`,
//        `nav3d_point_clearance`) for 3D EQS & future dynamic cubemap probes.

import "base:intrinsics"
import "base:runtime"
import "core:math"
import "core:math/linalg"
import "core:slice"
import "core:sync"

NAV3D_CHUNK_SIZE   :: f32(16.0)
NAV3D_RES          :: i32(16)
NAV3D_VOXEL_SIZE   :: f32(1.0)
NAV3D_MAX_Y_CHUNKS :: i32(8)

Nav3D_Chunk :: struct {
	coord:      [3]i32,
	solid_bits: [64]u64, // bit_idx = (ly << 8) | (lz << 4) | lx; 1 = solid obstacle, 0 = open air
}

@(private = "file")
_nav3d: struct {
	mu:      sync.RW_Mutex,
	chunks:  map[[3]i32]Nav3D_Chunk,
	version: u64,
}

@(private = "file")
_world_to_voxel :: #force_inline proc(p: [3]f32) -> [3]i32 {
	return {
		i32(math.floor(p.x)),
		i32(math.floor(p.y)),
		i32(math.floor(p.z)),
	}
}

@(private = "file")
_voxel_to_chunk_local :: #force_inline proc(v: [3]i32) -> (cc: [3]i32, lx, ly, lz: i32) {
	inv := f32(1.0) / f32(NAV3D_RES)
	cc = {
		i32(math.floor(f32(v.x) * inv)),
		i32(math.floor(f32(v.y) * inv)),
		i32(math.floor(f32(v.z) * inv)),
	}
	lx = v.x - cc.x * NAV3D_RES
	ly = v.y - cc.y * NAV3D_RES
	lz = v.z - cc.z * NAV3D_RES
	return
}

@(private = "file")
_chunk_set_solid :: #force_inline proc(chunk: ^Nav3D_Chunk, lx, ly, lz: i32) {
	bit := u32((ly << 8) | (lz << 4) | lx)
	chunk.solid_bits[bit >> 6] |= u64(1) << (bit & 63)
}

@(private = "file")
_chunk_get_solid :: #force_inline proc(chunk: ^Nav3D_Chunk, lx, ly, lz: i32) -> bool {
	bit := u32((ly << 8) | (lz << 4) | lx)
	return (chunk.solid_bits[bit >> 6] & (u64(1) << (bit & 63))) != 0
}

@(private = "file")
_nav3d_is_voxel_solid_unlocked :: #force_inline proc(vx, vy, vz: i32) -> bool {
	if _nav3d.chunks == nil do return false
	cc, lx, ly, lz := _voxel_to_chunk_local({vx, vy, vz})
	if chunk, ok := &_nav3d.chunks[cc]; ok {
		return _chunk_get_solid(chunk, lx, ly, lz)
	}
	return false
}

@(private = "file")
_nav3d_is_voxel_baked_unlocked :: #force_inline proc(vx, vy, vz: i32) -> bool {
	if _nav3d.chunks == nil do return false
	cc, _, _, _ := _voxel_to_chunk_local({vx, vy, vz})
	return cc in _nav3d.chunks
}

// Pure worker-thread rasterizer: converts an already-snapshotted triangle slice into
// a vertical column of `Nav3D_Chunk`s for `tile_xz` across `[min_y .. max_y]`.
nav3d_rasterize_column_from_tris :: proc(
	tile_xz:    [2]i32,
	min_y:      f32,
	max_y:      f32,
	tris:       [][3][3]f32,
	pad_radius: f32,
	allocator:  runtime.Allocator,
) -> [dynamic]Nav3D_Chunk {
	lo_y := min_y
	hi_y := max_y > min_y ? max_y : (min_y + 16.0)
	cy0 := i32(math.floor(lo_y / NAV3D_CHUNK_SIZE))
	cy1 := clamp(i32(math.floor(hi_y / NAV3D_CHUNK_SIZE)), cy0, cy0 + NAV3D_MAX_Y_CHUNKS - 1)
	num_y := int(cy1 - cy0 + 1)

	chunks := make([dynamic]Nav3D_Chunk, num_y, allocator)
	for i in 0 ..< num_y {
		chunks[i].coord = {tile_xz.x, cy0 + i32(i), tile_xz.y}
	}
	if len(tris) == 0 do return chunks

	// Keep half-extent strictly < 1.0m so planar walls/floors stay confined to adjacent voxels.
	pad := clamp(pad_radius, f32(0.15), f32(0.45))
	h := f32(0.5) + pad

	col_vx0 := tile_xz.x * NAV3D_RES
	col_vx1 := col_vx0 + NAV3D_RES - 1
	col_vz0 := tile_xz.y * NAV3D_RES
	col_vz1 := col_vz0 + NAV3D_RES - 1
	col_vy0 := cy0 * NAV3D_RES
	col_vy1 := (cy1 + 1) * NAV3D_RES - 1

	for tri in tris {
		a, b, c := tri[0], tri[1], tri[2]
		amin_x := min(a.x, min(b.x, c.x)) - h
		amax_x := max(a.x, max(b.x, c.x)) + h
		amin_y := min(a.y, min(b.y, c.y)) - h
		amax_y := max(a.y, max(b.y, c.y)) + h
		amin_z := min(a.z, min(b.z, c.z)) - h
		amax_z := max(a.z, max(b.z, c.z)) + h

		vx0 := clamp(i32(math.floor(amin_x)), col_vx0, col_vx1)
		vx1 := clamp(i32(math.floor(amax_x)), col_vx0, col_vx1)
		if i32(math.floor(amax_x)) < col_vx0 || i32(math.floor(amin_x)) > col_vx1 do continue

		vy0 := clamp(i32(math.floor(amin_y)), col_vy0, col_vy1)
		vy1 := clamp(i32(math.floor(amax_y)), col_vy0, col_vy1)
		if i32(math.floor(amax_y)) < col_vy0 || i32(math.floor(amin_y)) > col_vy1 do continue

		vz0 := clamp(i32(math.floor(amin_z)), col_vz0, col_vz1)
		vz1 := clamp(i32(math.floor(amax_z)), col_vz0, col_vz1)
		if i32(math.floor(amax_z)) < col_vz0 || i32(math.floor(amin_z)) > col_vz1 do continue

		for vy in vy0 ..= vy1 {
			cy := i32(math.floor(f32(vy) / f32(NAV3D_RES)))
			cidx := int(cy - cy0)
			if cidx < 0 || cidx >= num_y do continue
			ly := vy - cy * NAV3D_RES
			yc := f32(vy) + 0.5
			for vz in vz0 ..= vz1 {
				lz := vz - col_vz0
				zc := f32(vz) + 0.5
				for vx in vx0 ..= vx1 {
					lx := vx - col_vx0
					if _chunk_get_solid(&chunks[cidx], lx, ly, lz) do continue
					vc := [3]f32{f32(vx) + 0.5, yc, zc}
					cp := _closest_point_on_triangle(vc, a, b, c)
					if abs(cp.x - vc.x) <= h && abs(cp.y - vc.y) <= h && abs(cp.z - vc.z) <= h {
						_chunk_set_solid(&chunks[cidx], lx, ly, lz)
					}
				}
			}
		}
	}

	// Pass 2: Closed-solid vertical span interior fill across the 16x16 XZ columns.
	// Prevents large static volumes (BoxColliders, solid CSG brushes, closed meshes)
	// from staying hollow inside, while leaving open single-sided floor planes and
	// hollow room air intact.
	_Col_Hit :: struct {
		y:    f32,
		sign: i8, // -1 = enter underside, +1 = exit top surface
	}
	col_buckets := make([][dynamic]_Col_Hit, int(NAV3D_RES * NAV3D_RES), context.temp_allocator)
	for tri in tris {
		a, b, c := tri[0], tri[1], tri[2]
		area_xz := (b.x - a.x) * (c.z - a.z) - (b.z - a.z) * (c.x - a.x)
		if abs(area_xz) <= 1e-4 do continue
		inv_area := f32(1.0) / area_xz
		ny_sign := i8(area_xz < 0 ? 1 : -1) // `cross(b-a, c-a).y == -area_xz`

		tmin_x := min(a.x, min(b.x, c.x))
		tmax_x := max(a.x, max(b.x, c.x))
		tmin_z := min(a.z, min(b.z, c.z))
		tmax_z := max(a.z, max(b.z, c.z))

		vx0 := clamp(i32(math.floor(tmin_x - 0.5)), col_vx0, col_vx1)
		vx1 := clamp(i32(math.ceil(tmax_x - 0.5)), col_vx0, col_vx1)
		if i32(math.ceil(tmax_x - 0.5)) < col_vx0 || i32(math.floor(tmin_x - 0.5)) > col_vx1 do continue

		vz0 := clamp(i32(math.floor(tmin_z - 0.5)), col_vz0, col_vz1)
		vz1 := clamp(i32(math.ceil(tmax_z - 0.5)), col_vz0, col_vz1)
		if i32(math.ceil(tmax_z - 0.5)) < col_vz0 || i32(math.floor(tmin_z - 0.5)) > col_vz1 do continue

		for vz in vz0 ..= vz1 {
			lz := vz - col_vz0
			pz := f32(vz) + 0.5
			row_off := int(lz * NAV3D_RES)
			for vx in vx0 ..= vx1 {
				lx := vx - col_vx0
				px := f32(vx) + 0.5
				e0 := (b.x - a.x) * (pz - a.z) - (b.z - a.z) * (px - a.x)
				e1 := (c.x - b.x) * (pz - b.z) - (c.z - b.z) * (px - b.x)
				e2 := (a.x - c.x) * (pz - c.z) - (a.z - c.z) * (px - c.x)
				w2 := e0 * inv_area
				w0 := e1 * inv_area
				w1 := e2 * inv_area
				if w0 >= -1e-4 && w1 >= -1e-4 && w2 >= -1e-4 {
					hit_y := w0 * a.y + w1 * b.y + w2 * c.y
					bkt := &col_buckets[row_off + int(lx)]
					if bkt^ == nil {
						bkt^ = make([dynamic]_Col_Hit, 0, 8, context.temp_allocator)
					}
					append(bkt, _Col_Hit{y = hit_y, sign = ny_sign})
				}
			}
		}
	}

	for lz in i32(0) ..< NAV3D_RES {
		for lx in i32(0) ..< NAV3D_RES {
			hits := &col_buckets[int(lz * NAV3D_RES + lx)]
			if hits^ == nil || len(hits^) < 2 do continue
			slice.sort_by(hits[:], proc(h0, h1: _Col_Hit) -> bool {
				if h0.y != h1.y do return h0.y < h1.y
				return h0.sign < h1.sign
			})

			depth := 0
			enter_y := f32(0.0)
			has_prev := false
			prev_hit := _Col_Hit{}
			for h in hits {
				// Deduplicate coincident hits of matching orientation (shared quad diagonals / coplanar colliders).
				if has_prev && h.sign == prev_hit.sign && abs(h.y - prev_hit.y) <= 0.02 {
					continue
				}
				has_prev = true
				prev_hit = h

				if h.sign < 0 {
					if depth == 0 {
						enter_y = h.y
					}
					depth += 1
				} else if depth > 0 {
					depth -= 1
					if depth == 0 {
						fill_lo := clamp(i32(math.floor(enter_y)), col_vy0, col_vy1)
						fill_hi := clamp(i32(math.floor(h.y - 1e-3)), col_vy0, col_vy1)
						if i32(math.floor(h.y - 1e-3)) >= col_vy0 && i32(math.floor(enter_y)) <= col_vy1 && fill_lo <= fill_hi {
							for vy in fill_lo ..= fill_hi {
								cy := i32(math.floor(f32(vy) / f32(NAV3D_RES)))
								cidx := int(cy - cy0)
								if cidx < 0 || cidx >= num_y do continue
								ly := vy - cy * NAV3D_RES
								_chunk_set_solid(&chunks[cidx], lx, ly, lz)
							}
						}
					}
				}
			}
		}
	}
	return chunks
}

// Commits a worker-baked column of 3D chunks for `tile_xz`, replacing any previous
// chunks in that column.
nav3d_commit_column :: proc(tile_xz: [2]i32, chunks: []Nav3D_Chunk) {
	prev_alloc := context.allocator
	context.allocator = runtime.default_allocator()
	defer context.allocator = prev_alloc

	sync.rw_mutex_lock(&_nav3d.mu)
	defer sync.rw_mutex_unlock(&_nav3d.mu)

	if _nav3d.chunks == nil {
		_nav3d.chunks = make(map[[3]i32]Nav3D_Chunk, 64)
	} else {
		stale := make([dynamic][3]i32, 0, 8, context.temp_allocator)
		for cc in _nav3d.chunks {
			if cc.x == tile_xz.x && cc.z == tile_xz.y {
				append(&stale, cc)
			}
		}
		for cc in stale {
			delete_key(&_nav3d.chunks, cc)
		}
	}

	for ch in chunks {
		_nav3d.chunks[ch.coord] = ch
	}
	_nav3d.version += 1
}

// Evicts all 3D chunks belonging to column `(tx, tz)` when a NavInvoker moves out of range.
nav3d_evict_column :: proc(tx, tz: i32) {
	sync.rw_mutex_lock(&_nav3d.mu)
	defer sync.rw_mutex_unlock(&_nav3d.mu)
	if _nav3d.chunks == nil || len(_nav3d.chunks) == 0 do return

	stale := make([dynamic][3]i32, 0, 8, context.temp_allocator)
	for cc in _nav3d.chunks {
		if cc.x == tx && cc.z == tz {
			append(&stale, cc)
		}
	}
	if len(stale) == 0 do return
	for cc in stale {
		delete_key(&_nav3d.chunks, cc)
	}
	_nav3d.version += 1
}

// Returns true if any baked 3D NavVolume3D chunk intersects a sphere of `radius` around `pos`.
nav3d_has_chunk_near_point :: proc(pos: [3]f32, radius: f32) -> bool {
	sync.rw_mutex_shared_lock(&_nav3d.mu)
	defer sync.rw_mutex_shared_unlock(&_nav3d.mu)
	if _nav3d.chunks == nil || len(_nav3d.chunks) == 0 do return false

	r := max(radius, 0.5)
	cmin, _, _, _ := _voxel_to_chunk_local(_world_to_voxel(pos - {r, r, r}))
	cmax, _, _, _ := _voxel_to_chunk_local(_world_to_voxel(pos + {r, r, r}))
	for cy in cmin.y ..= cmax.y {
		for cz in cmin.z ..= cmax.z {
			for cx in cmin.x ..= cmax.x {
				if ([3]i32{cx, cy, cz}) in _nav3d.chunks do return true
			}
		}
	}
	return false
}

// Immediately clears solid voxels inside a blast sphere so flying agents and 3D EQS
// can path through freshly carved CSG openings before the Fine rebake settles.
nav3d_clear_sphere :: proc(center: [3]f32, radius: f32) -> int {
	if radius <= 0 do return 0
	sync.rw_mutex_lock(&_nav3d.mu)
	defer sync.rw_mutex_unlock(&_nav3d.mu)
	if _nav3d.chunks == nil || len(_nav3d.chunks) == 0 do return 0

	vx0 := i32(math.floor(center.x - radius))
	vx1 := i32(math.floor(center.x + radius))
	vy0 := i32(math.floor(center.y - radius))
	vy1 := i32(math.floor(center.y + radius))
	vz0 := i32(math.floor(center.z - radius))
	vz1 := i32(math.floor(center.z + radius))
	r2 := radius * radius
	cleared := 0

	for vy in vy0 ..= vy1 {
		yc := f32(vy) + 0.5
		dy := yc - center.y
		for vz in vz0 ..= vz1 {
			zc := f32(vz) + 0.5
			dz := zc - center.z
			for vx in vx0 ..= vx1 {
				xc := f32(vx) + 0.5
				dx := xc - center.x
				if dx * dx + dy * dy + dz * dz > r2 do continue
				cc, lx, ly, lz := _voxel_to_chunk_local({vx, vy, vz})
				if chunk, ok := &_nav3d.chunks[cc]; ok {
					bit := u32((ly << 8) | (lz << 4) | lx)
					mask := u64(1) << (bit & 63)
					if (chunk.solid_bits[bit >> 6] & mask) != 0 {
						chunk.solid_bits[bit >> 6] &= ~mask
						cleared += 1
					}
				}
			}
		}
	}
	if cleared > 0 {
		_nav3d.version += 1
	}
	return cleared
}

// Clears all baked 3D volumetric chunks cleanly on PlayMode exit / shutdown.
nav3d_clear :: proc() {
	sync.rw_mutex_lock(&_nav3d.mu)
	defer sync.rw_mutex_unlock(&_nav3d.mu)
	if _nav3d.chunks != nil {
		delete(_nav3d.chunks)
		_nav3d.chunks = nil
	}
	_nav3d.version = 0
}

nav3d_version :: proc() -> u64 {
	sync.rw_mutex_shared_lock(&_nav3d.mu)
	defer sync.rw_mutex_shared_unlock(&_nav3d.mu)
	return _nav3d.version
}

nav3d_chunk_count :: proc() -> int {
	sync.rw_mutex_shared_lock(&_nav3d.mu)
	defer sync.rw_mutex_shared_unlock(&_nav3d.mu)
	return len(_nav3d.chunks)
}

Nav3D_Chunk_Debug_Info :: struct {
	coord:       [3]i32,
	world_min:   [3]f32,
	world_max:   [3]f32,
	solid_count: i32,
}

Nav3D_Voxel_Debug_Sample :: struct {
	center:    [3]f32,
	is_solid:  bool,
	clearance: f32,
}

nav3d_collect_chunk_debug_info :: proc(allocator := context.temp_allocator) -> []Nav3D_Chunk_Debug_Info {
	sync.rw_mutex_shared_lock(&_nav3d.mu)
	defer sync.rw_mutex_shared_unlock(&_nav3d.mu)
	if _nav3d.chunks == nil || len(_nav3d.chunks) == 0 do return nil

	out := make([dynamic]Nav3D_Chunk_Debug_Info, 0, len(_nav3d.chunks), allocator)
	for cc, &ch in _nav3d.chunks {
		solid := i32(0)
		for w in ch.solid_bits {
			if w != 0 {
				solid += i32(intrinsics.count_ones(w))
			}
		}
		wmin := [3]f32{f32(cc.x), f32(cc.y), f32(cc.z)} * NAV3D_CHUNK_SIZE
		append(&out, Nav3D_Chunk_Debug_Info{
			coord       = cc,
			world_min   = wmin,
			world_max   = wmin + NAV3D_CHUNK_SIZE,
			solid_count = solid,
		})
	}
	return out[:]
}

// Thread-safe, distance-culled and sample-budgeted debug snapshot of 3D volumetric voxels
// around `focus_pos`. Surface solid voxels only emit when adjacent to open air; open-air
// samples step by `air_stride` and estimate clearance from neighbor occupancy.
nav3d_collect_debug_voxels :: proc(
	focus_pos:           [3]f32,
	max_dist:            f32,
	include_solid_surface: bool,
	include_free_air:    bool,
	air_stride:          i32 = 2,
	max_samples:         int = 1024,
	allocator            := context.temp_allocator,
) -> []Nav3D_Voxel_Debug_Sample {
	sync.rw_mutex_shared_lock(&_nav3d.mu)
	defer sync.rw_mutex_shared_unlock(&_nav3d.mu)

	limit := clamp(max_samples, 0, 4096)
	rad := clamp(max_dist, f32(1.0), f32(64.0))
	stride := clamp(air_stride, i32(1), i32(4))
	if _nav3d.chunks == nil || len(_nav3d.chunks) == 0 || limit == 0 || (!include_solid_surface && !include_free_air) {
		return nil
	}

	rad2 := rad * rad
	_Chunk_Candidate :: struct {
		coord: [3]i32,
		dist2: f32,
	}
	candidates := make([dynamic]_Chunk_Candidate, 0, len(_nav3d.chunks), context.temp_allocator)
	for cc in _nav3d.chunks {
		bmin := [3]f32{f32(cc.x), f32(cc.y), f32(cc.z)} * NAV3D_CHUNK_SIZE
		bmax := bmin + NAV3D_CHUNK_SIZE
		cx := clamp(focus_pos.x, bmin.x, bmax.x)
		cy := clamp(focus_pos.y, bmin.y, bmax.y)
		cz := clamp(focus_pos.z, bmin.z, bmax.z)
		dx := focus_pos.x - cx
		dy := focus_pos.y - cy
		dz := focus_pos.z - cz
		d2 := dx * dx + dy * dy + dz * dz
		if d2 <= rad2 {
			append(&candidates, _Chunk_Candidate{coord = cc, dist2 = d2})
		}
	}
	if len(candidates) == 0 do return nil

	slice.sort_by(candidates[:], proc(a, b: _Chunk_Candidate) -> bool {
		return a.dist2 < b.dist2
	})

	out := make([dynamic]Nav3D_Voxel_Debug_Sample, 0, min(limit, 512), allocator)
	solid_budget := include_free_air ? max((limit * 2) / 3, 1) : limit

	if include_solid_surface {
		solid_outer: for cand in candidates {
			if len(out) >= solid_budget do break
			ch, ok := &_nav3d.chunks[cand.coord]
			if !ok do continue
			bx := cand.coord.x * NAV3D_RES
			by := cand.coord.y * NAV3D_RES
			bz := cand.coord.z * NAV3D_RES
			for wi in 0 ..< 64 {
				w := ch.solid_bits[wi]
				if w == 0 do continue
				base_bit := u32(wi) * 64
				for w != 0 {
					if len(out) >= solid_budget do break solid_outer
					tz := u32(intrinsics.count_trailing_zeros(w))
					w &= w - 1
					bit := base_bit + tz
					lx := i32(bit & 15)
					lz := i32((bit >> 4) & 15)
					ly := i32((bit >> 8) & 15)
					wx := bx + lx
					wy := by + ly
					wz := bz + lz
					center := [3]f32{f32(wx) + 0.5, f32(wy) + 0.5, f32(wz) + 0.5}
					d := center - focus_pos
					if d.x * d.x + d.y * d.y + d.z * d.z > rad2 do continue
					// Emit only boundary voxels adjacent to open air to keep clutter and draw cost minimal.
					is_surface :=
						!_nav3d_is_voxel_solid_unlocked(wx + 1, wy, wz) ||
						!_nav3d_is_voxel_solid_unlocked(wx - 1, wy, wz) ||
						!_nav3d_is_voxel_solid_unlocked(wx, wy + 1, wz) ||
						!_nav3d_is_voxel_solid_unlocked(wx, wy - 1, wz) ||
						!_nav3d_is_voxel_solid_unlocked(wx, wy, wz + 1) ||
						!_nav3d_is_voxel_solid_unlocked(wx, wy, wz - 1)
					if is_surface {
						append(&out, Nav3D_Voxel_Debug_Sample{center = center, is_solid = true, clearance = 0.0})
					}
				}
			}
		}
	}

	if include_free_air && len(out) < limit {
		air_outer: for cand in candidates {
			if len(out) >= limit do break
			ch, ok := &_nav3d.chunks[cand.coord]
			if !ok do continue
			bx := cand.coord.x * NAV3D_RES
			by := cand.coord.y * NAV3D_RES
			bz := cand.coord.z * NAV3D_RES
			for ly := i32(0); ly < NAV3D_RES; ly += stride {
				wy := by + ly
				cy := f32(wy) + 0.5
				dy := cy - focus_pos.y
				if dy * dy > rad2 do continue
				for lz := i32(0); lz < NAV3D_RES; lz += stride {
					wz := bz + lz
					cz := f32(wz) + 0.5
					dz := cz - focus_pos.z
					if dy * dy + dz * dz > rad2 do continue
					for lx := i32(0); lx < NAV3D_RES; lx += stride {
						if len(out) >= limit do break air_outer
						if _chunk_get_solid(ch, lx, ly, lz) do continue
						wx := bx + lx
						center := [3]f32{f32(wx) + 0.5, cy, cz}
						dx := center.x - focus_pos.x
						if dx * dx + dy * dy + dz * dz > rad2 do continue

						clr := f32(3.0)
						if _nav3d_is_voxel_solid_unlocked(wx + 1, wy, wz) ||
						   _nav3d_is_voxel_solid_unlocked(wx - 1, wy, wz) ||
						   _nav3d_is_voxel_solid_unlocked(wx, wy + 1, wz) ||
						   _nav3d_is_voxel_solid_unlocked(wx, wy - 1, wz) ||
						   _nav3d_is_voxel_solid_unlocked(wx, wy, wz + 1) ||
						   _nav3d_is_voxel_solid_unlocked(wx, wy, wz - 1) {
							clr = 0.5
						} else if _nav3d_is_voxel_solid_unlocked(wx + 2, wy, wz) ||
						          _nav3d_is_voxel_solid_unlocked(wx - 2, wy, wz) ||
						          _nav3d_is_voxel_solid_unlocked(wx, wy + 2, wz) ||
						          _nav3d_is_voxel_solid_unlocked(wx, wy - 2, wz) ||
						          _nav3d_is_voxel_solid_unlocked(wx, wy, wz + 2) ||
						          _nav3d_is_voxel_solid_unlocked(wx, wy, wz - 2) {
							clr = 1.5
						}
						append(&out, Nav3D_Voxel_Debug_Sample{center = center, is_solid = false, clearance = clr})
					}
				}
			}
		}
	}

	return out[:]
}

// Worker-thread-safe O(1) check whether world position `pos` is in open air.
nav3d_is_point_free :: proc(pos: [3]f32) -> bool {
	sync.rw_mutex_shared_lock(&_nav3d.mu)
	defer sync.rw_mutex_shared_unlock(&_nav3d.mu)
	v := _world_to_voxel(pos)
	return !_nav3d_is_voxel_solid_unlocked(v.x, v.y, v.z)
}

nav3d_is_point_baked :: proc(pos: [3]f32) -> bool {
	sync.rw_mutex_shared_lock(&_nav3d.mu)
	defer sync.rw_mutex_shared_unlock(&_nav3d.mu)
	v := _world_to_voxel(pos)
	return _nav3d_is_voxel_baked_unlocked(v.x, v.y, v.z)
}

// Worker-thread-safe wall-clearance query in meters. Returns `0` when inside a solid
// voxel; otherwise returns minimum surface distance up to `max_search_voxels` meters.
nav3d_point_clearance :: proc(pos: [3]f32, max_search_voxels: i32 = 4) -> f32 {
	sync.rw_mutex_shared_lock(&_nav3d.mu)
	defer sync.rw_mutex_shared_unlock(&_nav3d.mu)

	v := _world_to_voxel(pos)
	if _nav3d_is_voxel_solid_unlocked(v.x, v.y, v.z) do return 0.0

	r := clamp(max_search_voxels, 1, 6)
	best := f32(r)
	for dy in -r ..= r {
		wy := v.y + dy
		sy := f32(wy) + 0.5
		py := sy - pos.y
		for dz in -r ..= r {
			wz := v.z + dz
			sz := f32(wz) + 0.5
			pz := sz - pos.z
			for dx in -r ..= r {
				if dx == 0 && dy == 0 && dz == 0 do continue
				wx := v.x + dx
				if !_nav3d_is_voxel_solid_unlocked(wx, wy, wz) do continue
				px := (f32(wx) + 0.5) - pos.x
				dist := max(math.sqrt(px * px + py * py + pz * pz) - 0.5, f32(0.0))
				if dist < best {
					best = dist
				}
			}
		}
	}
	return best
}

@(private = "file")
_nav3d_line_clear_unlocked :: proc(a, b: [3]f32) -> bool {
	d := b - a
	dist := linalg.length(d)
	if dist <= 1e-4 {
		v := _world_to_voxel(a)
		return !_nav3d_is_voxel_solid_unlocked(v.x, v.y, v.z)
	}
	steps := max(int(math.ceil(dist / 0.35)), 1)
	inv_s := f32(1.0) / f32(steps)
	for s in 0 ..= steps {
		t := f32(s) * inv_s
		p := a + d * t
		v := _world_to_voxel(p)
		if _nav3d_is_voxel_solid_unlocked(v.x, v.y, v.z) do return false
	}
	return true
}

// Worker-thread-safe 3D line-of-flight check through the volumetric occupancy grid.
nav3d_line_clear :: proc(a, b: [3]f32) -> bool {
	sync.rw_mutex_shared_lock(&_nav3d.mu)
	defer sync.rw_mutex_shared_unlock(&_nav3d.mu)
	return _nav3d_line_clear_unlocked(a, b)
}

@(private = "file")
_nav3d_snap_to_free_unlocked :: proc(v: [3]i32) -> (out: [3]i32, ok: bool) {
	if !_nav3d_is_voxel_solid_unlocked(v.x, v.y, v.z) do return v, true
	best_d2 := i32(999)
	for dy in i32(-2) ..= 2 {
		for dz in i32(-2) ..= 2 {
			for dx in i32(-2) ..= 2 {
				d2 := dx * dx + dy * dy + dz * dz
				if d2 == 0 || d2 >= best_d2 do continue
				c := [3]i32{v.x + dx, v.y + dy, v.z + dz}
				if !_nav3d_is_voxel_solid_unlocked(c.x, c.y, c.z) {
					best_d2 = d2
					out = c
					ok = true
				}
			}
		}
	}
	return
}

@(private = "file")
_nav3d_voxel_center :: #force_inline proc(v: [3]i32) -> [3]f32 {
	return {f32(v.x) + 0.5, f32(v.y) + 0.5, f32(v.z) + 0.5}
}

// Worker-thread-safe 26-neighbor 3D volumetric A* with diagonal corner-cutting prevention
// and 3D line-of-sight string-pull smoothing for flying agents.
nav3d_find_path :: proc(
	start:          [3]f32,
	goal:           [3]f32,
	agent_radius:   f32 = 0.4,
	allocator       := context.allocator,
	max_expansions: int = 4096,
) -> (waypoints: [][3]f32, ok: bool) {
	sync.rw_mutex_shared_lock(&_nav3d.mu)
	defer sync.rw_mutex_shared_unlock(&_nav3d.mu)

	if _nav3d_line_clear_unlocked(start, goal) {
		out := make([][3]f32, 2, allocator)
		out[0] = start
		out[1] = goal
		return out, true
	}

	sv, sok := _nav3d_snap_to_free_unlocked(_world_to_voxel(start))
	gv, gok := _nav3d_snap_to_free_unlocked(_world_to_voxel(goal))
	if !sok || !gok do return nil, false

	if sv == gv {
		out := make([][3]f32, 2, allocator)
		out[0] = start
		out[1] = goal
		return out, true
	}

	limit := clamp(max_expansions, 64, 16384)
	start_pos := _nav3d_voxel_center(sv)
	goal_pos := _nav3d_voxel_center(gv)
	// Hard search bounding box so unreachable queries bail fast rather than wandering forever.
	box_pad := i32(clamp(int(math.ceil(linalg.distance(start_pos, goal_pos))) + 24, 24, 96))
	bmin := [3]i32{min(sv.x, gv.x) - box_pad, min(sv.y, gv.y) - 16, min(sv.z, gv.z) - box_pad}
	bmax := [3]i32{max(sv.x, gv.x) + box_pad, max(sv.y, gv.y) + 16, max(sv.z, gv.z) + box_pad}

	coords     := make([dynamic][3]i32, 0, 512, context.temp_allocator)
	g_score    := make([dynamic]f32, 0, 512, context.temp_allocator)
	f_score    := make([dynamic]f32, 0, 512, context.temp_allocator)
	came_from  := make([dynamic]i32, 0, 512, context.temp_allocator)
	closed     := make([dynamic]bool, 0, 512, context.temp_allocator)
	heap_pos   := make([dynamic]i32, 0, 512, context.temp_allocator)
	open       := make([dynamic]i32, 0, 256, context.temp_allocator)
	coord_map  := make(map[[3]i32]i32, 512, context.temp_allocator)

	add_node :: proc(
		c: [3]i32,
		coords: ^[dynamic][3]i32,
		g_score, f_score: ^[dynamic]f32,
		came_from, heap_pos: ^[dynamic]i32,
		closed: ^[dynamic]bool,
		coord_map: ^map[[3]i32]i32,
	) -> i32 {
		idx := i32(len(coords))
		append(coords, c)
		append(g_score, f32(1e30))
		append(f_score, f32(1e30))
		append(came_from, i32(-1))
		append(closed, false)
		append(heap_pos, i32(-1))
		coord_map[c] = idx
		return idx
	}

	sp := add_node(sv, &coords, &g_score, &f_score, &came_from, &heap_pos, &closed, &coord_map)
	g_score[sp] = 0
	f_score[sp] = linalg.distance(start_pos, goal_pos)
	heap_pos[sp] = 0
	append(&open, sp)

	wall_bias := agent_radius > 0.35
	goal_node := i32(-1)
	expansions := 0

	for len(open) > 0 && expansions < limit {
		cur := open[0]
		heap_pos[cur] = -1
		last := pop(&open)
		if len(open) > 0 {
			open[0] = last
			heap_pos[last] = 0
			_nav_heap_sift_down(open[:], heap_pos[:], f_score[:], len(open), 0)
		}
		closed[cur] = true
		expansions += 1

		cv := coords[cur]
		if cv == gv {
			goal_node = cur
			break
		}

		for dy in i32(-1) ..= 1 {
			ny := cv.y + dy
			if ny < bmin.y || ny > bmax.y do continue
			for dz in i32(-1) ..= 1 {
				nz := cv.z + dz
				if nz < bmin.z || nz > bmax.z do continue
				for dx in i32(-1) ..= 1 {
					if dx == 0 && dy == 0 && dz == 0 do continue
					nx := cv.x + dx
					if nx < bmin.x || nx > bmax.x do continue
					if _nav3d_is_voxel_solid_unlocked(nx, ny, nz) do continue

					// Prevent clipping through diagonal wall corners.
					axes := (dx != 0 ? 1 : 0) + (dy != 0 ? 1 : 0) + (dz != 0 ? 1 : 0)
					if axes > 1 {
						if dx != 0 && _nav3d_is_voxel_solid_unlocked(cv.x + dx, cv.y, cv.z) do continue
						if dy != 0 && _nav3d_is_voxel_solid_unlocked(cv.x, cv.y + dy, cv.z) do continue
						if dz != 0 && _nav3d_is_voxel_solid_unlocked(cv.x, cv.y, cv.z + dz) do continue
					}

					nc := [3]i32{nx, ny, nz}
					ni, has := coord_map[nc]
					if !has {
						if len(coords) >= limit * 6 do continue
						ni = add_node(nc, &coords, &g_score, &f_score, &came_from, &heap_pos, &closed, &coord_map)
					}
					if closed[ni] do continue

					step_dist := math.sqrt(f32(dx * dx + dy * dy + dz * dz))
					if wall_bias {
						if _nav3d_is_voxel_solid_unlocked(nx + 1, ny, nz) ||
						   _nav3d_is_voxel_solid_unlocked(nx - 1, ny, nz) ||
						   _nav3d_is_voxel_solid_unlocked(nx, ny, nz + 1) ||
						   _nav3d_is_voxel_solid_unlocked(nx, ny, nz - 1) {
							step_dist += 0.35
						}
					}

					tentative_g := g_score[cur] + step_dist
					if tentative_g < g_score[ni] {
						came_from[ni] = cur
						g_score[ni] = tentative_g
						f_score[ni] = tentative_g + linalg.distance(_nav3d_voxel_center(nc), goal_pos)
						hp := int(heap_pos[ni])
						if hp < 0 {
							hp = len(open)
							heap_pos[ni] = i32(hp)
							append(&open, ni)
						}
						_nav_heap_sift_up(open[:], heap_pos[:], f_score[:], hp)
					}
				}
			}
		}
	}

	if goal_node < 0 do return nil, false

	raw_pts := make([dynamic][3]f32, 0, 32, context.temp_allocator)
	rev := make([dynamic]i32, 0, 32, context.temp_allocator)
	walk := goal_node
	for walk >= 0 {
		append(&rev, walk)
		if walk == sp do break
		walk = came_from[walk]
	}

	append(&raw_pts, _nav3d_is_voxel_solid_unlocked(_world_to_voxel(start).x, _world_to_voxel(start).y, _world_to_voxel(start).z) ? start_pos : start)
	for i := len(rev) - 2; i >= 1; i -= 1 {
		append(&raw_pts, _nav3d_voxel_center(coords[rev[i]]))
	}
	append(&raw_pts, _nav3d_is_voxel_solid_unlocked(_world_to_voxel(goal).x, _world_to_voxel(goal).y, _world_to_voxel(goal).z) ? goal_pos : goal)

	// 3D string-pull smoothing: greedily skip intermediate waypoints with clear flight line.
	smoothed := make([dynamic][3]f32, 0, len(raw_pts), allocator)
	append(&smoothed, raw_pts[0])
	anchor := 0
	for anchor < len(raw_pts) - 1 {
		next_idx := anchor + 1
		for probe := len(raw_pts) - 1; probe > anchor + 1; probe -= 1 {
			if _nav3d_line_clear_unlocked(raw_pts[anchor], raw_pts[probe]) {
				next_idx = probe
				break
			}
		}
		if linalg.distance(smoothed[len(smoothed) - 1], raw_pts[next_idx]) > 0.01 {
			append(&smoothed, raw_pts[next_idx])
		}
		anchor = next_idx
	}
	if len(smoothed) == 1 {
		append(&smoothed, raw_pts[len(raw_pts) - 1])
	}
	return smoothed[:], true
}
