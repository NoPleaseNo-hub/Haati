package cad_csg

// ============================================================================
// SPARSE 64^3 CSG VOXEL SDF PROTOTYPE (`CSG_Voxel_Grid64`)
// ============================================================================
// High-resolution 64^3 (8x8x8 sparse 8^3 bricks) Signed Distance Field engine:
//   - Level 0 (512-brick index grid + 4 x [8]u64 bitmasks = 1.25 KB): skips all
//     uniform air (`-1`) and interior solid (`-2`) bricks with ZERO brick memory!
//   - Level 1 (Active surface/crater bricks): cache-local 9x9x9 `i8` SDF + cut_sdf,
//     4-bit nibble materials, and `[8]u64` XY surface/cut bitmasks per brick.
//   - 64-bit `u64` X-row bitmasks (`pt_solid_rows`): entire 64-voxel X-row fits in a
//     single CPU register for 1-cycle surface-mask generation & bitwise crumb flood-fill.
//   - 8-wide SIMD (`#simd[8]f32`) brick corner initialization + Dirty-Brick Incremental
//     Surface Nets remeshing (only dirtied 8^3 bricks re-triangulate per blast).

import "base:intrinsics"
import "core:math"
import "core:math/linalg"
import "core:mem"
import "core:simd"
import engine "haati:engine"
import gfx "haati:engine/gfx"
import sdf "haati:packages/physics_sdf"

CSG64_RES         :: 64
CSG64_PTS         :: CSG64_RES + 1 // 65
CSG64_BRICK_CELLS :: 8
CSG64_BRICK_PTS   :: CSG64_BRICK_CELLS + 1 // 9
CSG64_BRICK_DIM   :: CSG64_RES / CSG64_BRICK_CELLS // 8 bricks per axis
CSG64_BRICK_TOTAL :: CSG64_BRICK_DIM * CSG64_BRICK_DIM * CSG64_BRICK_DIM // 512 bricks max

CSG64_BRICK_AIR   :: i16(-1)
CSG64_BRICK_SOLID :: i16(-2)

CSG64_Brick :: struct {
	sdf:            [CSG64_BRICK_PTS * CSG64_BRICK_PTS * CSG64_BRICK_PTS]i8, // 729 bytes
	cut_sdf:        [CSG64_BRICK_PTS * CSG64_BRICK_PTS * CSG64_BRICK_PTS]i8, // 729 bytes
	mat_packed:     [256]u8, // 512 cells x 4-bit nibble
	surface_masks:  [CSG64_BRICK_CELLS]u64, // bit `(ly << 3) | lx` = cell has surface crossing
	cut_masks:      [CSG64_BRICK_CELLS]u64, // bit `(ly << 3) | lx` = cell touched by cut_sdf > 0
	bx, by, bz:     u8,
	cached_verts:   [dynamic]gfx.Vertex,
	cached_indices: [dynamic]u32,
}

CSG_Voxel_Grid64 :: struct {
	origin:           [3]f32,
	voxel_size:       f32,
	inv_voxel_size:   f32,
	uv_scale:         f32,
	brick_map:        [CSG64_BRICK_TOTAL]i16, // -1 = air, -2 = solid, >= 0 = index into `bricks`
	active_mask:      [8]u64,                 // 512 bits (1 per brick, allocated in `bricks`)
	solid_brick_mask: [8]u64,                 // 512 bits (1 per solid sentinel brick)
	cut_brick_mask:   [8]u64,                 // 512 bits (1 per brick with active cuts)
	dirty_mesh_mask:  [8]u64,                 // 512 bits (1 per brick needing Surface Nets rebuild)
	pt_solid_rows:    [CSG64_PTS * CSG64_PTS]u64, // bit `x` (`0..63`) = `sdf[x, y, z] <= 0` (64 is always air border)
	bricks:           [dynamic]CSG64_Brick,
	has_cuts:         bool,
	cut_aabb_min:     [3]f32,
	cut_aabb_max:     [3]f32,
	base_color:       [4]u8,
	cut_color:        [4]u8,
	palette_colors:   [16][4]u8,
	palette_mat_slots:[16]u8,
	palette_count:    u8,
	allocator:        mem.Allocator,

	// Cut-only / Mesh-SDF-backed `.fmesh` mode (`cut_only_mode == true`):
	// Allocates sparse 8^3 bricks ONLY around carved craters, evaluating base solidity from `mesh_sdf`.
	cut_only_mode:    bool,
	mesh_sdf:         ^sdf.SDF_Brickmap,
	mesh_offset:      [3]f32,
	mesh_scale:       [3]f32,
	mesh_inv_scale:   [3]f32,
	mesh_rot:         quaternion128,
	mesh_inv_rot:     quaternion128,
	mesh_aabb_min:    [3]f32,
	mesh_aabb_max:    [3]f32,
	cut_sdf_ptrs:      [CSG64_BRICK_TOTAL][^]i8,
	cut_mask_ptrs:     [CSG64_BRICK_TOTAL][^]u64,
	sdf_ptrs:          [CSG64_BRICK_TOTAL][^]i8,
	surface_mask_ptrs: [CSG64_BRICK_TOTAL][^]u64,

	// `.fcsg` ("Faker CSG") razor-sharp outer CSG shell cache + bounding hulls:
	base_shell_verts:         [dynamic]gfx.Vertex,
	base_shell_indices:       [dynamic]u32,
	base_shell_hulls:         [dynamic]CSG_Convex,
	base_shell_submeshes:     [8]engine.Mesh_Submesh,
	base_shell_submesh_count: u8,
}

@(private = "file")
_CORNER_OFFSETS64 :: [8][3]int{
	{0, 0, 0}, {1, 0, 0}, {0, 1, 0}, {1, 1, 0},
	{0, 0, 1}, {1, 0, 1}, {0, 1, 1}, {1, 1, 1},
}

@(private = "file")
_CUBE_EDGES64 :: [12][2]int{
	{0, 1}, {2, 3}, {4, 5}, {6, 7}, // X edges
	{0, 2}, {1, 3}, {4, 6}, {5, 7}, // Y edges
	{0, 4}, {1, 5}, {2, 6}, {3, 7}, // Z edges
}

@(private = "file")
_b64_idx :: #force_inline proc "contextless" (bx, by, bz: int) -> int {
	return (bz * CSG64_BRICK_DIM + by) * CSG64_BRICK_DIM + bx
}

@(private = "file")
_b64_pt :: #force_inline proc "contextless" (lx, ly, lz: int) -> int {
	return (lz * CSG64_BRICK_PTS + ly) * CSG64_BRICK_PTS + lx
}

@(private = "file")
_b64_cell :: #force_inline proc "contextless" (lx, ly, lz: int) -> int {
	return (lz * CSG64_BRICK_CELLS + ly) * CSG64_BRICK_CELLS + lx
}

@(private = "file")
_b64_mask_set :: #force_inline proc "contextless" (m: ^[8]u64, bi: int) {
	m[bi >> 6] |= (u64(1) << uint(bi & 63))
}

@(private = "file")
_b64_mask_clear :: #force_inline proc "contextless" (m: ^[8]u64, bi: int) {
	m[bi >> 6] &~= (u64(1) << uint(bi & 63))
}

@(private = "file")
_b64_quantize :: #force_inline proc "contextless" (sd, vox_sz: f32) -> i8 {
	band := max(vox_sz * 2.5, 0.02)
	norm := clamp(sd / band, -1.0, 1.0)
	q := int(math.round(norm * 127.0))
	if q == 0 {
		return 0 if sd <= 0.0 else 1
	}
	return i8(clamp(q, -127, 127))
}

@(private = "file")
_b64_get_mat :: #force_inline proc "contextless" (b: ^CSG64_Brick, c_idx: int) -> u8 {
	val := b.mat_packed[c_idx >> 1]
	return (val >> 4) if (c_idx & 1) != 0 else (val & 0x0F)
}

@(private = "file")
_b64_set_mat :: #force_inline proc "contextless" (b: ^CSG64_Brick, c_idx: int, slot: u8) {
	idx := c_idx >> 1
	v := slot & 0x0F
	if (c_idx & 1) != 0 {
		b.mat_packed[idx] = (b.mat_packed[idx] & 0x0F) | (v << 4)
	} else {
		b.mat_packed[idx] = (b.mat_packed[idx] & 0xF0) | v
	}
}

@(private = "file")
_b64_sync_ptr_tables :: proc(g: ^CSG_Voxel_Grid64) {
	if g == nil do return
	g.cut_sdf_ptrs      = {}
	g.cut_mask_ptrs     = {}
	g.sdf_ptrs          = {}
	g.surface_mask_ptrs = {}
	for &b in g.bricks {
		bi := _b64_idx(int(b.bx), int(b.by), int(b.bz))
		g.cut_sdf_ptrs[bi]      = raw_data(b.cut_sdf[:])
		g.cut_mask_ptrs[bi]     = raw_data(b.cut_masks[:])
		g.sdf_ptrs[bi]          = raw_data(b.sdf[:])
		g.surface_mask_ptrs[bi] = raw_data(b.surface_masks[:])
	}
}

@(private = "file")
_b64_alloc_brick :: proc(g: ^CSG_Voxel_Grid64, bx, by, bz: int, fill_sdf, fill_cut: i8) -> ^CSG64_Brick {
	bi := _b64_idx(bx, by, bz)
	existing := g.brick_map[bi]
	if existing >= 0 {
		return &g.bricks[existing]
	}

	idx := i16(len(g.bricks))
	b := CSG64_Brick{
		bx             = u8(bx),
		by             = u8(by),
		bz             = u8(bz),
		cached_verts   = make([dynamic]gfx.Vertex, 0, 64, g.allocator),
		cached_indices = make([dynamic]u32, 0, 128, g.allocator),
	}
	for i in 0 ..< len(b.sdf) {
		b.sdf[i]     = fill_sdf
		b.cut_sdf[i] = fill_cut
	}
	old_cap := cap(g.bricks)
	append(&g.bricks, b)
	g.brick_map[bi] = idx
	_b64_mask_set(&g.active_mask, bi)
	_b64_mask_clear(&g.solid_brick_mask, bi)
	if cap(g.bricks) != old_cap {
		_b64_sync_ptr_tables(g)
	} else {
		brk := &g.bricks[idx]
		g.cut_sdf_ptrs[bi]      = raw_data(brk.cut_sdf[:])
		g.cut_mask_ptrs[bi]     = raw_data(brk.cut_masks[:])
		g.sdf_ptrs[bi]          = raw_data(brk.sdf[:])
		g.surface_mask_ptrs[bi] = raw_data(brk.surface_masks[:])
	}
	return &g.bricks[idx]
}

// Recomputes `surface_masks` and `cut_masks` for brick `b` using 1-cycle `u64` shifts over `pt_solid_rows`.
@(private = "file")
_b64_refresh_brick_masks :: proc(g: ^CSG_Voxel_Grid64, b: ^CSG64_Brick) {
	bx, by, bz := int(b.bx), int(b.by), int(b.bz)
	bi := _b64_idx(bx, by, bz)
	x_sh := uint(bx << 3)
	y_base := by << 3
	z_base := bz << 3
	has_cuts := g.has_cuts
	any_cut := false

	for lz in 0 ..< CSG64_BRICK_CELLS {
		z := z_base + lz
		z0 := z * CSG64_PTS
		z1 := (z + 1) * CSG64_PTS
		surf_z: u64 = 0
		cut_z: u64 = 0

		for ly in 0 ..< CSG64_BRICK_CELLS {
			y := y_base + ly
			r00 := g.pt_solid_rows[z0 + y]     >> x_sh
			r10 := g.pt_solid_rows[z0 + y + 1] >> x_sh
			r01 := g.pt_solid_rows[z1 + y]     >> x_sh
			r11 := g.pt_solid_rows[z1 + y + 1] >> x_sh

			any0 := r00 | (r00 >> 1) | r10 | (r10 >> 1)
			any1 := r01 | (r01 >> 1) | r11 | (r11 >> 1)
			all0 := r00 & (r00 >> 1) & r10 & (r10 >> 1)
			all1 := r01 & (r01 >> 1) & r11 & (r11 >> 1)

			surf8 := ((any0 | any1) & ~(all0 & all1)) & 0xFF
			surf_z |= (surf8 << uint(ly << 3))

			if has_cuts {
				p00 := _b64_pt(0, ly,     lz)
				p10 := _b64_pt(0, ly + 1, lz)
				p01 := _b64_pt(0, ly,     lz + 1)
				p11 := _b64_pt(0, ly + 1, lz + 1)
				for lx in 0 ..< CSG64_BRICK_CELLS {
					if b.cut_sdf[p00 + lx] > -48 || b.cut_sdf[p00 + lx + 1] > -48 ||
					   b.cut_sdf[p10 + lx] > -48 || b.cut_sdf[p10 + lx + 1] > -48 ||
					   b.cut_sdf[p01 + lx] > -48 || b.cut_sdf[p01 + lx + 1] > -48 ||
					   b.cut_sdf[p11 + lx] > -48 || b.cut_sdf[p11 + lx + 1] > -48 {
						cut_z |= (u64(1) << uint((ly << 3) | lx))
						any_cut = true
					}
				}
			}
		}
		b.surface_masks[lz] = surf_z
		b.cut_masks[lz]     = cut_z
	}

	if any_cut {
		_b64_mask_set(&g.cut_brick_mask, bi)
	} else {
		_b64_mask_clear(&g.cut_brick_mask, bi)
	}
}

csg_voxel64_free :: proc(g: ^CSG_Voxel_Grid64) {
	if g == nil do return
	alloc := g.allocator
	for &b in g.bricks {
		if b.cached_verts != nil do delete(b.cached_verts)
		if b.cached_indices != nil do delete(b.cached_indices)
	}
	if g.bricks != nil do delete(g.bricks)
	if g.base_shell_verts != nil do delete(g.base_shell_verts)
	if g.base_shell_indices != nil do delete(g.base_shell_indices)
	for &bh in g.base_shell_hulls do convex_destroy(&bh)
	if g.base_shell_hulls != nil do delete(g.base_shell_hulls)
	free(g, alloc)
}

csg_voxel64_stats :: proc(g: ^CSG_Voxel_Grid64) -> (active_bricks, solid_bricks, air_bricks, total_ram_bytes: int) {
	if g == nil do return
	for w in g.active_mask do active_bricks += int(intrinsics.count_ones(w))
	for w in g.solid_brick_mask do solid_bricks += int(intrinsics.count_ones(w))
	air_bricks = CSG64_BRICK_TOTAL - active_bricks - solid_bricks
	total_ram_bytes = size_of(CSG_Voxel_Grid64) + len(g.bricks) * size_of(CSG64_Brick)
	return
}

// Evaluates exact hulls + builds sparse 8x8x8 bricks using analytical culling and SIMD8 corner sweeps.
csg_voxel64_init_from_hulls :: proc(
	hulls:     []CSG_Convex,
	chunk_min: [3]f32,
	chunk_max: [3]f32,
	alloc      := context.allocator,
) -> ^CSG_Voxel_Grid64 {
	if len(hulls) == 0 do return nil

	bmin := hulls[0].aabb_min
	bmax := hulls[0].aabb_max
	for h in hulls[1:] {
		bmin = linalg.min(bmin, h.aabb_min)
		bmax = linalg.max(bmax, h.aabb_max)
	}
	ext := bmax - bmin
	max_span := max(ext.x, max(ext.y, ext.z))
	if max_span < 0.08 {
		c_ext := chunk_max - chunk_min
		max_span = max(c_ext.x, max(c_ext.y, c_ext.z))
		bmin = chunk_min
		bmax = chunk_max
	}
	max_span = max(max_span, 0.25)

	vox_sz := max_span / f32(CSG64_RES - 4)
	half_grid := (f32(CSG64_RES) * vox_sz) * 0.5
	center := (bmin + bmax) * 0.5

	g := new(CSG_Voxel_Grid64, alloc)
	g.allocator      = alloc
	g.origin         = center - [3]f32{half_grid, half_grid, half_grid}
	g.voxel_size     = vox_sz
	g.inv_voxel_size = 1.0 / vox_sz
	g.uv_scale       = 0.5
	g.cut_aabb_min   = { 1e30,  1e30,  1e30}
	g.cut_aabb_max   = {-1e30, -1e30, -1e30}
	g.bricks         = make([dynamic]CSG64_Brick, 0, 96, alloc)
	for i in 0 ..< CSG64_BRICK_TOTAL do g.brick_map[i] = CSG64_BRICK_AIR

	default_col := [4]u8{210, 216, 224, 255}
	if len(hulls[0].planes) > 0 {
		default_col = hulls[0].planes[0].color
		g.uv_scale  = max(hulls[0].planes[0].uv_scale, 0.1)
	}
	g.base_color = default_col
	g.cut_color  = {92, 84, 78, 255}

	brick_span := f32(CSG64_BRICK_CELLS) * vox_sz
	band_lim := vox_sz * 3.0
	// Conservative bounding sphere radius covering all 9x9x9 corners + narrow band of a brick
	brick_cull_r := brick_span * 0.8660254 + band_lim + vox_sz
	brick_rad_only := brick_span * 0.8660254 + vox_sz * 0.5
	x_lane_offs := #simd[8]f32{0, 1, 2, 3, 4, 5, 6, 7} * #simd[8]f32{vox_sz, vox_sz, vox_sz, vox_sz, vox_sz, vox_sz, vox_sz, vox_sz}
	near_hulls := make([dynamic]int, 0, len(hulls), context.temp_allocator)

	for bz in 0 ..< CSG64_BRICK_DIM {
		bz_w := g.origin.z + f32(bz) * brick_span
		bz_c := bz_w + brick_span * 0.5
		for by in 0 ..< CSG64_BRICK_DIM {
			by_w := g.origin.y + f32(by) * brick_span
			by_c := by_w + brick_span * 0.5
			for bx in 0 ..< CSG64_BRICK_DIM {
				bx_w := g.origin.x + f32(bx) * brick_span
				bx_c := bx_w + brick_span * 0.5
				bi := _b64_idx(bx, by, bz)

				// Inner boundary bricks (`0` and `7`) contain the outer air border (`x/y/z == 0, 64`),
				// so only interior bricks `[1..6]^3` can ever be pure CSG64_BRICK_SOLID.
				can_be_solid := (bx >= 1 && bx <= 6 && by >= 1 && by <= 6 && bz >= 1 && bz <= 6)
				deep_solid := false
				clear(&near_hulls)

				b_box_min := [3]f32{bx_w, by_w, bz_w}
				b_box_max := [3]f32{bx_w + brick_span, by_w + brick_span, bz_w + brick_span}

				for h, hi in hulls {
					if len(h.planes) < 4 do continue
					if b_box_max.x + band_lim < h.aabb_min.x || b_box_min.x - band_lim > h.aabb_max.x ||
					   b_box_max.y + band_lim < h.aabb_min.y || b_box_min.y - band_lim > h.aabb_max.y ||
					   b_box_max.z + band_lim < h.aabb_min.z || b_box_min.z - band_lim > h.aabb_max.z {
						continue
					}
					max_c: f32 = -1e9
					for p in h.planes {
						d := p.normal.x * bx_c + p.normal.y * by_c + p.normal.z * bz_c - p.dist
						if d > max_c do max_c = d
					}
					if max_c > brick_cull_r do continue
					if can_be_solid && max_c <= -brick_rad_only {
						deep_solid = true
						break
					}
					append(&near_hulls, hi)
				}

				if deep_solid {
					g.brick_map[bi] = CSG64_BRICK_SOLID
					_b64_mask_set(&g.solid_brick_mask, bi)
					x_sh := uint(bx << 3)
					solid_9 := u64(0x1FF) << x_sh
					if bx == 7 do solid_9 &= (u64(0xFF) << x_sh)
					for lz in 0 ..= CSG64_BRICK_CELLS {
						z := (bz << 3) + lz
						for ly in 0 ..= CSG64_BRICK_CELLS {
							y := (by << 3) + ly
							g.pt_solid_rows[z * CSG64_PTS + y] |= solid_9
						}
					}
					continue
				}

				if len(near_hulls) == 0 do continue // stays CSG64_BRICK_AIR (0 memory, 0 eval)

				brk := _b64_alloc_brick(g, bx, by, bz, 64, -127)
				z_base := bz << 3
				y_base := by << 3
				x_base := bx << 3
				x_sh   := uint(x_base)
				any_surface := false

				for lz in 0 ..< CSG64_BRICK_PTS {
					gz := z_base + lz
					is_z_border := (gz == 0 || gz == CSG64_RES)
					pz := g.origin.z + f32(gz) * vox_sz
					for ly in 0 ..< CSG64_BRICK_PTS {
						gy := y_base + ly
						is_yz_border := is_z_border || (gy == 0 || gy == CSG64_RES)
						py := g.origin.y + f32(gy) * vox_sz
						p_base := _b64_pt(0, ly, lz)

						if is_yz_border {
							for lx in 0 ..< CSG64_BRICK_PTS {
								brk.sdf[p_base + lx] = 64
							}
							continue
						}

						px_base_v := #simd[8]f32{bx_w, bx_w, bx_w, bx_w, bx_w, bx_w, bx_w, bx_w} + x_lane_offs
						sd_v := #simd[8]f32{1e9, 1e9, 1e9, 1e9, 1e9, 1e9, 1e9, 1e9}
						px8 := bx_w + f32(8) * vox_sz
						sd8 := f32(1e9)

						for hi in near_hulls {
							h := &hulls[hi]
							h_v := #simd[8]f32{-1e9, -1e9, -1e9, -1e9, -1e9, -1e9, -1e9, -1e9}
							h8 := f32(-1e9)
							for p in h.planes {
								yz_term := p.normal.y * py + p.normal.z * pz - p.dist
								nx_v := #simd[8]f32{p.normal.x, p.normal.x, p.normal.x, p.normal.x, p.normal.x, p.normal.x, p.normal.x, p.normal.x}
								yz_v := #simd[8]f32{yz_term, yz_term, yz_term, yz_term, yz_term, yz_term, yz_term, yz_term}
								dv := nx_v * px_base_v + yz_v
								h_v = simd.max(h_v, dv)
								d8 := p.normal.x * px8 + yz_term
								if d8 > h8 do h8 = d8
							}
							sd_v = simd.min(sd_v, h_v)
							if h8 < sd8 do sd8 = h8
						}

						sd_arr := simd.to_array(sd_v)
						row_m: u64 = 0
						for lx in 0 ..< 8 {
							gx := x_base + lx
							if gx == 0 {
								brk.sdf[p_base + lx] = 64
								continue
							}
							q := _b64_quantize(sd_arr[lx], vox_sz)
							brk.sdf[p_base + lx] = q
							if q <= 0 {
								row_m |= (u64(1) << uint(lx))
								any_surface = true
							}
						}
						if x_base + 8 == CSG64_RES {
							brk.sdf[p_base + 8] = 64
						} else {
							q8 := _b64_quantize(sd8, vox_sz)
							brk.sdf[p_base + 8] = q8
							if q8 <= 0 {
								row_m |= (u64(1) << 8)
								any_surface = true
							}
						}
						if row_m != 0 {
							g.pt_solid_rows[gz * CSG64_PTS + gy] |= (row_m << x_sh)
						}
					}
				}

				_b64_refresh_brick_masks(g, brk)
				has_surf := false
				for sm in brk.surface_masks {
					if sm != 0 { has_surf = true; break }
				}
				if has_surf {
					_b64_mask_set(&g.dirty_mesh_mask, bi)
				} else if !any_surface {
					// Brick ended up purely air after hull plane clipping — reclaim immediately!
					delete(brk.cached_verts)
					delete(brk.cached_indices)
					pop(&g.bricks)
					g.brick_map[bi]         = CSG64_BRICK_AIR
					g.cut_sdf_ptrs[bi]      = nil
					g.cut_mask_ptrs[bi]     = nil
					g.sdf_ptrs[bi]          = nil
					g.surface_mask_ptrs[bi] = nil
					_b64_mask_clear(&g.active_mask, bi)
				}
			}
		}
	}
	return g
}

// Writes `q` into shared corner `(gx, gy, gz)` across its resident brick (or up to 4 bricks sharing edges/faces).
// In practice, iterating every brick whose `[bx*8 .. bx*8+8]` overlaps the carved region writes directly inside `_carve`.
@(private = "file")
_b64_get_sdf :: #force_inline proc(g: ^CSG_Voxel_Grid64, gx, gy, gz: int) -> i8 {
	if gx <= 0 || gx >= CSG64_RES || gy <= 0 || gy >= CSG64_RES || gz <= 0 || gz >= CSG64_RES {
		return 64
	}
	bx := min(gx >> 3, CSG64_BRICK_DIM - 1)
	by := min(gy >> 3, CSG64_BRICK_DIM - 1)
	bz := min(gz >> 3, CSG64_BRICK_DIM - 1)
	bi := _b64_idx(bx, by, bz)
	slot := g.brick_map[bi]
	if slot == CSG64_BRICK_AIR do return 64
	if slot == CSG64_BRICK_SOLID do return -127
	return g.bricks[slot].sdf[_b64_pt(gx - (bx << 3), gy - (by << 3), gz - (bz << 3))]
}

// Native 64-bit `u64` single-register X-row bitwise crumb pruning with POPCNT (`count_ones`).
csg_voxel64_prune_floating_crumbs :: proc(g: ^CSG_Voxel_Grid64) -> bool {
	if g == nil do return false
	unvisited := g.pt_solid_rows
	total_solid := 0
	first_zy := -1
	for zy in CSG64_PTS ..< CSG64_RES * CSG64_PTS {
		r := unvisited[zy]
		if r != 0 {
			total_solid += int(intrinsics.count_ones(r))
			if first_zy < 0 do first_zy = zy
		}
	}
	if total_solid <= 1 || first_zy < 0 do return false

	// Pack BFS queue as `(zy, mask)` so all 64 bits of X fit cleanly in a single register!
	Row_Span :: struct {
		zy:   int,
		mask: u64,
	}
	q := make([dynamic]Row_Span, 0, 1024, context.temp_allocator)

	fill_comp :: proc(unvis: ^[CSG64_PTS * CSG64_PTS]u64, q: ^[dynamic]Row_Span, start_zy: int, seed_bit: u64) -> (cnt, s_i, e_i: int) {
		s_i = len(q^)
		s0 := unvis[start_zy] & ~seed_bit
		m0 := seed_bit
		for {
			nx := ((m0 << 1) | (m0 >> 1)) & s0
			if nx == 0 do break
			m0 |= nx
			s0 &~= nx
		}
		unvis[start_zy] = s0
		cnt = int(intrinsics.count_ones(m0))
		append(q, Row_Span{zy = start_zy, mask = m0})
		head := s_i
		n_offs := [4]int{-1, +1, -CSG64_PTS, +CSG64_PTS}
		for head < len(q^) {
			cur := q[head]
			head += 1
			for off in n_offs {
				nzy := cur.zy + off
				if nzy < CSG64_PTS || nzy >= CSG64_RES * CSG64_PTS do continue
				ns := unvis[nzy]
				add := ns & cur.mask
				if add != 0 {
					ns &~= add
					nm := add
					for {
						nx := ((nm << 1) | (nm >> 1)) & ns
						if nx == 0 do break
						nm |= nx
						ns &~= nx
					}
					unvis[nzy] = ns
					cnt += int(intrinsics.count_ones(nm))
					append(q, Row_Span{zy = nzy, mask = nm})
				}
			}
		}
		e_i = len(q^)
		return
	}

	seed0 := unvisited[first_zy] & (0 - unvisited[first_zy])
	c0_cnt, c0_s, c0_e := fill_comp(&unvisited, &q, first_zy, seed0)
	if c0_cnt == total_solid do return false // Fast Path #1: single connected solid!

	prune_rows := make([dynamic]Row_Span, 0, 64, context.temp_allocator)
	rem := total_solid - c0_cnt
	if c0_cnt >= rem && rem < max(64, c0_cnt / 16) {
		for zy in first_zy ..< CSG64_RES * CSG64_PTS {
			if unvisited[zy] != 0 {
				append(&prune_rows, Row_Span{zy = zy, mask = unvisited[zy]})
			}
		}
	} else {
		Comp_Rec :: struct {
			cnt, s, e: int,
		}
		comps := make([dynamic]Comp_Rec, 0, 8, context.temp_allocator)
		append(&comps, Comp_Rec{cnt = c0_cnt, s = c0_s, e = c0_e})
		max_cnt := c0_cnt
		for zy in first_zy ..< CSG64_RES * CSG64_PTS {
			for unvisited[zy] != 0 {
				sb := unvisited[zy] & (0 - unvisited[zy])
				cc, cs, ce := fill_comp(&unvisited, &q, zy, sb)
				append(&comps, Comp_Rec{cnt = cc, s = cs, e = ce})
				if cc > max_cnt do max_cnt = cc
			}
		}
		min_keep := max(64, max_cnt / 16)
		for comp in comps {
			if comp.cnt < min_keep {
				for idx in comp.s ..< comp.e {
					append(&prune_rows, q[idx])
				}
			}
		}
	}

	if len(prune_rows) == 0 do return false

	dirty_b_mask: [8]u64
	for pr in prune_rows {
		y := pr.zy % CSG64_PTS
		z := pr.zy / CSG64_PTS
		g.pt_solid_rows[pr.zy] &~= pr.mask
		m := pr.mask
		for m != 0 {
			x := int(intrinsics.count_trailing_zeros(m))
			m &= m - 1
			bx0 := clamp((x - 1) >> 3, 0, CSG64_BRICK_DIM - 1)
			by0 := clamp((y - 1) >> 3, 0, CSG64_BRICK_DIM - 1)
			bz0 := clamp((z - 1) >> 3, 0, CSG64_BRICK_DIM - 1)
			bx1 := clamp(x >> 3, 0, CSG64_BRICK_DIM - 1)
			by1 := clamp(y >> 3, 0, CSG64_BRICK_DIM - 1)
			bz1 := clamp(z >> 3, 0, CSG64_BRICK_DIM - 1)
			for bz in bz0 ..= bz1 {
				for by in by0 ..= by1 {
					for bx in bx0 ..= bx1 {
						bi := _b64_idx(bx, by, bz)
						slot := g.brick_map[bi]
						if slot == CSG64_BRICK_AIR do continue
						brk := _b64_alloc_brick(g, bx, by, bz, -127, -127)
						lx := x - (bx << 3)
						ly := y - (by << 3)
						lz := z - (bz << 3)
						if lx >= 0 && lx <= 8 && ly >= 0 && ly <= 8 && lz >= 0 && lz <= 8 {
							p_i := _b64_pt(lx, ly, lz)
							brk.sdf[p_i]     = 64
							brk.cut_sdf[p_i] = 64
							_b64_mask_set(&dirty_b_mask, bi)
							_b64_mask_set(&g.dirty_mesh_mask, bi)
						}
					}
				}
			}
		}
	}

	for wi in 0 ..< 8 {
		w := dirty_b_mask[wi]
		for w != 0 {
			bit := int(intrinsics.count_trailing_zeros(w))
			w &= w - 1
			bi := (wi << 6) | bit
			slot := g.brick_map[bi]
			if slot >= 0 {
				_b64_refresh_brick_masks(g, &g.bricks[slot])
			}
		}
	}
	return true
}

// Returns a zero-copy `physics_sdf.SDF_Voxel_Grid64_View` pointing into `g`.
csg_voxel64_sdf_view :: proc(g: ^CSG_Voxel_Grid64) -> sdf.SDF_Voxel_Grid64_View {
	if g == nil do return {}
	return sdf.SDF_Voxel_Grid64_View{
		origin            = &g.origin,
		voxel_size        = &g.voxel_size,
		cut_aabb_min      = &g.cut_aabb_min,
		cut_aabb_max      = &g.cut_aabb_max,
		has_cuts          = &g.has_cuts,
		cut_brick_mask    = &g.cut_brick_mask,
		cut_sdf_ptrs      = &g.cut_sdf_ptrs,
		cut_mask_ptrs     = &g.cut_mask_ptrs,
		brick_map         = nil if g.cut_only_mode else &g.brick_map,
		active_mask       = nil if g.cut_only_mode else &g.active_mask,
		sdf_ptrs          = nil if g.cut_only_mode else &g.sdf_ptrs,
		surface_mask_ptrs = nil if g.cut_only_mode else &g.surface_mask_ptrs,
	}
}

// Allocates a Cut-Only / Mesh-SDF-backed 64^3 sparse grid for a `.fmesh`.
// Initially allocates ZERO bricks (`len(g.bricks) == 0`); bricks are faulted in
// lazily from `bm` (`SDF_Brickmap`) ONLY where craters are carved!
csg_voxel64_init_for_faker_mesh :: proc(
	bm:          ^sdf.SDF_Brickmap,
	mesh_offset: [3]f32,
	mesh_scale:  [3]f32,
	mesh_rot:    quaternion128,
	aabb_min:    [3]f32,
	aabb_max:    [3]f32,
	alloc        := context.allocator,
) -> ^CSG_Voxel_Grid64 {
	ext := aabb_max - aabb_min
	max_span := max(ext.x, max(ext.y, ext.z), f32(0.12))
	vox_sz := max_span / f32(CSG64_RES - 4)
	half_grid := (f32(CSG64_RES) * vox_sz) * 0.5
	center := (aabb_min + aabb_max) * 0.5

	g := new(CSG_Voxel_Grid64, alloc)
	g.allocator      = alloc
	g.origin         = center - [3]f32{half_grid, half_grid, half_grid}
	g.voxel_size     = vox_sz
	g.inv_voxel_size = 1.0 / vox_sz
	g.uv_scale       = 0.5
	g.cut_aabb_min   = { 1e30,  1e30,  1e30}
	g.cut_aabb_max   = {-1e30, -1e30, -1e30}
	g.base_color     = {220, 224, 230, 255}
	g.cut_color      = {92, 84, 78, 255}
	g.bricks         = make([dynamic]CSG64_Brick, 0, 32, alloc)
	for i in 0 ..< CSG64_BRICK_TOTAL do g.brick_map[i] = CSG64_BRICK_AIR

	eff_scale := [3]f32{
		max(abs(mesh_scale.x), f32(1e-3)),
		max(abs(mesh_scale.y), f32(1e-3)),
		max(abs(mesh_scale.z), f32(1e-3)),
	}
	g.cut_only_mode  = true
	g.mesh_sdf       = bm
	g.mesh_offset    = mesh_offset
	g.mesh_scale     = eff_scale
	g.mesh_inv_scale = {1.0 / eff_scale.x, 1.0 / eff_scale.y, 1.0 / eff_scale.z}
	g.mesh_rot       = linalg.normalize(mesh_rot)
	g.mesh_inv_rot   = conj(g.mesh_rot)
	g.mesh_aabb_min  = aabb_min
	g.mesh_aabb_max  = aabb_max
	return g
}

@(private = "file")
_b64_populate_brick_from_mesh_sdf :: proc(g: ^CSG_Voxel_Grid64, brk: ^CSG64_Brick) {
	vox_sz := g.voxel_size
	x_base := int(brk.bx) << 3
	y_base := int(brk.by) << 3
	z_base := int(brk.bz) << 3
	bm := g.mesh_sdf
	min_s := min(g.mesh_scale.x, min(g.mesh_scale.y, g.mesh_scale.z))

	for lz in 0 ..< CSG64_BRICK_PTS {
		gz := z_base + lz
		pz := g.origin.z + f32(gz) * vox_sz
		border_z := (gz == 0 || gz == CSG64_RES)
		for ly in 0 ..< CSG64_BRICK_PTS {
			gy := y_base + ly
			py := g.origin.y + f32(gy) * vox_sz
			border_yz := border_z || (gy == 0 || gy == CSG64_RES)
			zy_idx := gz * CSG64_PTS + gy
			row_mask := g.pt_solid_rows[zy_idx]
			p_base := _b64_pt(0, ly, lz)

			for lx in 0 ..< CSG64_BRICK_PTS {
				gx := x_base + lx
				if border_yz || gx == 0 || gx == CSG64_RES {
					brk.sdf[p_base + lx] = 127
					if gx < CSG64_RES {
						row_mask &~= (u64(1) << uint(gx))
					}
					continue
				}
				px := g.origin.x + f32(gx) * vox_sz
				p := [3]f32{px, py, pz}
				sd: f32
				if bm != nil {
					pm := sdf.sdf_quat_rotate(g.mesh_inv_rot, p - g.mesh_offset) * g.mesh_inv_scale
					dm, _ := sdf.sdf_eval_brickmap(bm, pm)
					sd = dm * min_s
				} else {
					c := (g.mesh_aabb_min + g.mesh_aabb_max) * 0.5
					h := (g.mesh_aabb_max - g.mesh_aabb_min) * 0.5
					ad := [3]f32{abs(p.x - c.x) - h.x, abs(p.y - c.y) - h.y, abs(p.z - c.z) - h.z}
					out_v := [3]f32{max(ad.x, f32(0)), max(ad.y, f32(0)), max(ad.z, f32(0))}
					sd = linalg.length(out_v) + min(max(ad.x, max(ad.y, ad.z)), f32(0))
				}
				q_sd := _b64_quantize(sd, vox_sz)
				brk.sdf[p_base + lx] = q_sd
				if gx < CSG64_RES {
					if q_sd <= 0 {
						row_mask |= (u64(1) << uint(gx))
					} else {
						row_mask &~= (u64(1) << uint(gx))
					}
				}
			}
			g.pt_solid_rows[zy_idx] = row_mask
		}
	}
}

// Carves a jagged crater into `g` touching ONLY overlapping sparse 8^3 bricks + marks them dirty for incremental remeshing.
csg_voxel64_carve_blast :: proc(
	g:                 ^CSG_Voxel_Grid64,
	center:            [3]f32,
	radius:            f32,
	seed:              u32 = 1,
	jaggedness:        f32 = 0.14,
	scorch_col:        [4]u8 = {92, 84, 78, 255},
	mat_slot:          u8 = 1,
	defer_crumb_prune: bool = false,
) -> (dirty_bricks: int) {
	if g == nil do return 0
	vox_sz := g.voxel_size
	if vox_sz <= 1e-5 do return 0

	r := max(radius, max(vox_sz * 1.1, 0.06))
	jag := clamp(jaggedness, 0.0, 0.35) * 0.45
	reach := r * (1.0 + jag) + vox_sz * 2.6

	rel_min := (center - [3]f32{reach, reach, reach} - g.origin) * g.inv_voxel_size
	rel_max := (center + [3]f32{reach, reach, reach} - g.origin) * g.inv_voxel_size

	ix0 := clamp(int(math.floor(rel_min.x)), 1, CSG64_RES - 1)
	iy0 := clamp(int(math.floor(rel_min.y)), 1, CSG64_RES - 1)
	iz0 := clamp(int(math.floor(rel_min.z)), 1, CSG64_RES - 1)
	ix1 := clamp(int(math.ceil(rel_max.x)),  1, CSG64_RES - 1)
	iy1 := clamp(int(math.ceil(rel_max.y)),  1, CSG64_RES - 1)
	iz1 := clamp(int(math.ceil(rel_max.z)),  1, CSG64_RES - 1)
	if ix0 > ix1 || iy0 > iy1 || iz0 > iz1 do return 0

	// Palette slot allocation
	eff_mat := clamp(mat_slot, 1, 7)
	p_id: u8 = 0
	for pi in u8(1) ..= g.palette_count {
		if g.palette_mat_slots[pi] == eff_mat && g.palette_colors[pi] == scorch_col {
			p_id = pi
			break
		}
	}
	if p_id == 0 {
		if g.palette_count < 15 {
			g.palette_count += 1
			p_id = g.palette_count
		} else {
			p_id = 15
		}
		g.palette_colors[p_id]    = scorch_col
		g.palette_mat_slots[p_id] = eff_mat
	}
	g.cut_color = scorch_col

	// Include `-1` brick along X/Y/Z if blast touches brick's low shared corner (`lx==8` of left neighbor brick);
	// in `cut_only_mode`, widen by 1 extra brick so Surface Nets crater-rim dual halos are populated.
	halo_pad := 2 if g.cut_only_mode else 1
	bx0 := clamp((ix0 - halo_pad) >> 3, 0, CSG64_BRICK_DIM - 1)
	by0 := clamp((iy0 - halo_pad) >> 3, 0, CSG64_BRICK_DIM - 1)
	bz0 := clamp((iz0 - halo_pad) >> 3, 0, CSG64_BRICK_DIM - 1)
	bx1 := clamp((ix1 + (1 if g.cut_only_mode else 0)) >> 3, 0, CSG64_BRICK_DIM - 1)
	by1 := clamp((iy1 + (1 if g.cut_only_mode else 0)) >> 3, 0, CSG64_BRICK_DIM - 1)
	bz1 := clamp((iz1 + (1 if g.cut_only_mode else 0)) >> 3, 0, CSG64_BRICK_DIM - 1)

	seed_f := f32(seed & 0xFFFF) * 0.0173
	scorch_extra := vox_sz * (f32(2.0) if g.cut_only_mode else f32(1.45))
	scorch_band := r * (1.0 + jag) + scorch_extra
	scorch_band2 := scorch_band * scorch_band
	brick_span := f32(CSG64_BRICK_CELLS) * vox_sz
	mesh_pad := vox_sz * 3.5

	// Iterate ONLY overlapping sparse bricks!
	for bz in bz0 ..= bz1 {
		z_base := bz << 3
		lz0 := max(iz0 - z_base, 0)
		lz1 := min(iz1 - z_base, CSG64_BRICK_CELLS)
		bz_lo := g.origin.z + f32(bz) * brick_span
		for by in by0 ..= by1 {
			y_base := by << 3
			ly0 := max(iy0 - y_base, 0)
			ly1 := min(iy1 - y_base, CSG64_BRICK_CELLS)
			by_lo := g.origin.y + f32(by) * brick_span
			for bx in bx0 ..= bx1 {
				bi := _b64_idx(bx, by, bz)
				was_unalloc := g.brick_map[bi] < 0
				bx_lo := g.origin.x + f32(bx) * brick_span
				b_dx := max(bx_lo - center.x, max(f32(0.0), center.x - (bx_lo + brick_span)))
				b_dy := max(by_lo - center.y, max(f32(0.0), center.y - (by_lo + brick_span)))
				b_dz := max(bz_lo - center.z, max(f32(0.0), center.z - (bz_lo + brick_span)))
				brick_reach := reach + (vox_sz if g.cut_only_mode else f32(0.0))
				if b_dx * b_dx + b_dy * b_dy + b_dz * b_dz > brick_reach * brick_reach {
					continue
				}
				if g.cut_only_mode {
					if bx_lo + brick_span + mesh_pad < g.mesh_aabb_min.x || bx_lo - mesh_pad > g.mesh_aabb_max.x ||
					   by_lo + brick_span + mesh_pad < g.mesh_aabb_min.y || by_lo - mesh_pad > g.mesh_aabb_max.y ||
					   bz_lo + brick_span + mesh_pad < g.mesh_aabb_min.z || bz_lo - mesh_pad > g.mesh_aabb_max.z {
						continue
					}
				} else if g.brick_map[bi] == CSG64_BRICK_AIR {
					continue
				}

				x_base := bx << 3
				x_sh   := uint(x_base)
				lx0 := max(ix0 - x_base, 0)
				lx1 := min(ix1 - x_base, CSG64_BRICK_CELLS)

				brk := _b64_alloc_brick(g, bx, by, bz, -127, -127)
				if was_unalloc && g.cut_only_mode {
					_b64_populate_brick_from_mesh_sdf(g, brk)
				}
				brick_touched := was_unalloc && g.cut_only_mode

				for lz in lz0 ..= lz1 {
					gz := z_base + lz
					if gz <= 0 || gz >= CSG64_RES do continue
					pz := g.origin.z + f32(gz) * vox_sz
					dz := pz - center.z
					for ly in ly0 ..= ly1 {
						gy := y_base + ly
						if gy <= 0 || gy >= CSG64_RES do continue
						py := g.origin.y + f32(gy) * vox_sz
						dy := py - center.y
						dyz2 := dy * dy + dz * dz
						zy_idx := gz * CSG64_PTS + gy
						row_mask := g.pt_solid_rows[zy_idx]
						p_base := _b64_pt(0, ly, lz)

						for lx in lx0 ..= lx1 {
							gx := x_base + lx
							if gx <= 0 || gx >= CSG64_RES do continue
							px := g.origin.x + f32(gx) * vox_sz
							dx := px - center.x
							dist2 := dx * dx + dyz2
							if dist2 > reach * reach do continue

							dist := math.sqrt(dist2)
							r_eff := r
							if dist > 1e-4 && jag > 0.005 {
								inv_d := 1.0 / dist
								dirx, diry, dirz := dx * inv_d, dy * inv_d, dz * inv_d
								n_val := math.sin(dirx * 5.7 + seed_f) * math.cos(diry * 6.3 - seed_f * 1.3) +
								         math.sin(dirz * 5.1 + seed_f * 0.7) * 0.5
								r_eff = r * (1.0 + clamp(n_val * 0.65, -1.0, 1.0) * jag)
							}

							q_carve := _b64_quantize(r_eff - dist, vox_sz)
							pi := p_base + lx
							if q_carve > brk.cut_sdf[pi] {
								brk.cut_sdf[pi] = q_carve
								brick_touched = true
							}
							if q_carve > brk.sdf[pi] {
								brk.sdf[pi] = q_carve
								g.has_cuts = true
								brick_touched = true
								if q_carve > 0 && gx < CSG64_RES {
									row_mask &~= (u64(1) << (x_sh + uint(lx)))
								}
							}
						}
						g.pt_solid_rows[zy_idx] = row_mask
					}
				}

				if brick_touched {
					cx0 := clamp(ix0 - 1 - x_base, 0, CSG64_BRICK_CELLS - 1)
					cy0 := clamp(iy0 - 1 - y_base, 0, CSG64_BRICK_CELLS - 1)
					cz0 := clamp(iz0 - 1 - z_base, 0, CSG64_BRICK_CELLS - 1)
					cx1 := clamp(ix1 - x_base,     0, CSG64_BRICK_CELLS - 1)
					cy1 := clamp(iy1 - y_base,     0, CSG64_BRICK_CELLS - 1)
					cz1 := clamp(iz1 - z_base,     0, CSG64_BRICK_CELLS - 1)
					for cz in cz0 ..= cz1 {
						wz := g.origin.z + (f32(z_base + cz) + 0.5) * vox_sz - center.z
						for cy in cy0 ..= cy1 {
							wy := g.origin.y + (f32(y_base + cy) + 0.5) * vox_sz - center.y
							wyz2 := wy * wy + wz * wz
							if wyz2 > scorch_band2 do continue
							for cx in cx0 ..= cx1 {
								wx := g.origin.x + (f32(x_base + cx) + 0.5) * vox_sz - center.x
								if wx * wx + wyz2 <= scorch_band2 {
									_b64_set_mat(brk, _b64_cell(cx, cy, cz), p_id)
								}
							}
						}
					}

					_b64_refresh_brick_masks(g, brk)
					_b64_mask_set(&g.dirty_mesh_mask, bi)
					dirty_bricks += 1
				}
			}
		}
	}

	if g.has_cuts {
		g.cut_aabb_min = linalg.min(g.cut_aabb_min, center - [3]f32{reach, reach, reach})
		g.cut_aabb_max = linalg.max(g.cut_aabb_max, center + [3]f32{reach, reach, reach})
	}

	if !g.cut_only_mode && !defer_crumb_prune {
		csg_voxel64_prune_floating_crumbs(g)
	}
	return dirty_bricks
}

@(private = "file")
_b64_eval_dual_cell :: proc(
	g:        ^CSG_Voxel_Grid64,
	b:        ^CSG64_Brick,
	gx, gy, gz: int,
	out_pos:  ^[3]f32,
	out_norm: ^[3]f32,
	out_mat:  ^u8,
	out_col:  ^[4]u8,
) -> bool {
	if gx < 0 || gx >= CSG64_RES || gy < 0 || gy >= CSG64_RES || gz < 0 || gz >= CSG64_RES {
		return false
	}
	bx := gx >> 3
	by := gy >> 3
	bz := gz >> 3
	lx := gx - (bx << 3)
	ly := gy - (by << 3)
	lz := gz - (bz << 3)

	src_b := b
	if bx != int(b.bx) || by != int(b.by) || bz != int(b.bz) {
		slot := g.brick_map[_b64_idx(bx, by, bz)]
		if slot < 0 do return false
		src_b = &g.bricks[slot]
	}

	p00 := _b64_pt(lx, ly,     lz)
	p10 := _b64_pt(lx, ly + 1, lz)
	p01 := _b64_pt(lx, ly,     lz + 1)
	p11 := _b64_pt(lx, ly + 1, lz + 1)
	s := [8]i8{
		src_b.sdf[p00],     src_b.sdf[p00 + 1],
		src_b.sdf[p10],     src_b.sdf[p10 + 1],
		src_b.sdf[p01],     src_b.sdf[p01 + 1],
		src_b.sdf[p11],     src_b.sdf[p11 + 1],
	}

	vox_sz := g.voxel_size
	cell_base := g.origin + [3]f32{f32(gx), f32(gy), f32(gz)} * vox_sz
	corner_offsets := _CORNER_OFFSETS64
	cube_edges := _CUBE_EDGES64
	avg_pt := [3]f32{0, 0, 0}
	cross_cnt := 0
	for e in cube_edges {
		c0, c1 := e[0], e[1]
		s0, s1 := s[c0], s[c1]
		if (s0 <= 0) != (s1 <= 0) {
			denom := f32(int(s1) - int(s0))
			t := clamp(f32(-int(s0)) / denom, 0.0, 1.0) if abs(denom) > 1e-4 else 0.5
			o0 := corner_offsets[c0]
			o1 := corner_offsets[c1]
			p0 := cell_base + [3]f32{f32(o0[0]), f32(o0[1]), f32(o0[2])} * vox_sz
			p1 := cell_base + [3]f32{f32(o1[0]), f32(o1[1]), f32(o1[2])} * vox_sz
			avg_pt += linalg.lerp(p0, p1, t)
			cross_cnt += 1
		}
	}
	if cross_cnt == 0 do return false

	out_pos^ = avg_pt / f32(cross_cnt)
	ng_x := f32((int(s[1]) - int(s[0])) + (int(s[3]) - int(s[2])) + (int(s[5]) - int(s[4])) + (int(s[7]) - int(s[6])))
	ng_y := f32((int(s[2]) - int(s[0])) + (int(s[3]) - int(s[1])) + (int(s[6]) - int(s[4])) + (int(s[7]) - int(s[5])))
	ng_z := f32((int(s[4]) - int(s[0])) + (int(s[5]) - int(s[1])) + (int(s[6]) - int(s[2])) + (int(s[7]) - int(s[3])))
	gn := linalg.normalize0([3]f32{ng_x, ng_y, ng_z})
	if linalg.length2(gn) < 0.25 do gn = {0, 1, 0}
	out_norm^ = gn

	p_id := _b64_get_mat(src_b, _b64_cell(lx, ly, lz))
	if p_id > 0 {
		if p_id <= g.palette_count && g.palette_mat_slots[p_id] > 0 {
			out_mat^ = g.palette_mat_slots[p_id]
			out_col^ = g.palette_colors[p_id]
		} else {
			out_mat^ = 1
			out_col^ = g.cut_color
		}
	} else {
		out_mat^ = 0
		out_col^ = g.base_color
	}
	return true
}

@(private = "file")
_b64_rebuild_brick_mesh :: proc(g: ^CSG_Voxel_Grid64, b: ^CSG64_Brick) {
	clear(&b.cached_verts)
	clear(&b.cached_indices)

	has_surf := false
	for sm in b.surface_masks {
		if sm != 0 { has_surf = true; break }
	}
	if !has_surf do return

	alloc := context.temp_allocator
	dual_pos  := make([dynamic][3]f32, 0, 128, alloc)
	dual_norm := make([dynamic][3]f32, 0, 128, alloc)
	dual_mat  := make([dynamic]u8,     0, 128, alloc)
	dual_col  := make([dynamic][4]u8,  0, 128, alloc)

	// Stack L1-resident `9x9x9` dual-vertex lookup covering halo `dl in -1..7` (`idx = dl + 1 in 0..8`).
	local_vi: [9 * 9 * 9]i16
	for i in 0 ..< len(local_vi) do local_vi[i] = -1

	x_base := int(b.bx) << 3
	y_base := int(b.by) << 3
	z_base := int(b.bz) << 3

	get_dual :: proc(
		g: ^CSG_Voxel_Grid64,
		b: ^CSG64_Brick,
		local_vi: ^[9 * 9 * 9]i16,
		dp: ^[dynamic][3]f32,
		dn: ^[dynamic][3]f32,
		dm: ^[dynamic]u8,
		dc: ^[dynamic][4]u8,
		dlx, dly, dlz: int,
		xb, yb, zb: int,
	) -> i16 {
		if dlx < -1 || dlx > 7 || dly < -1 || dly > 7 || dlz < -1 || dlz > 7 do return -1
		li := ((dlz + 1) * 9 + (dly + 1)) * 9 + (dlx + 1)
		existing := local_vi[li]
		if existing >= 0 do return existing
		if existing == -2 do return -1

		pos, norm: [3]f32
		ms: u8
		col: [4]u8
		if _b64_eval_dual_cell(g, b, xb + dlx, yb + dly, zb + dlz, &pos, &norm, &ms, &col) {
			ni := i16(len(dp^))
			append(dp, pos)
			append(dn, norm)
			append(dm, ms)
			append(dc, col)
			local_vi[li] = ni
			return ni
		}
		local_vi[li] = -2
		return -1
	}

	uv_s := max(g.uv_scale, 0.1)

	emit_quad :: proc(
		b: ^CSG64_Brick,
		i0, i1, i2, i3: i16,
		dp: [][3]f32,
		dn: [][3]f32,
		dm: []u8,
		dc: [][4]u8,
		uv_s: f32,
		cut_only: bool,
	) {
		if i0 < 0 || i1 < 0 || i2 < 0 || i3 < 0 do return
		p0, p1, p2, p3 := dp[i0], dp[i1], dp[i2], dp[i3]
		fn := linalg.normalize0(linalg.cross(p1 - p0, p2 - p0) + linalg.cross(p2 - p0, p3 - p0))
		if linalg.length2(fn) < 0.1 do return

		avg_grad := linalg.normalize0(dn[i0] + dn[i1] + dn[i2] + dn[i3])
		ii1, ii3 := i1, i3
		pp1, pp3 := p1, p3
		if linalg.dot(fn, avg_grad) < 0 {
			ii1, ii3 = i3, i1
			pp1, pp3 = p3, p1
			fn = -fn
		}

		u_ax, v_ax := plane_tangent_basis(fn)
		col := dc[i0]
		ms  := dm[i0]
		if dm[ii1] > 0 { ms = dm[ii1]; col = dc[ii1] } else if dm[i2] > 0 { ms = dm[i2]; col = dc[i2] } else if dm[ii3] > 0 { ms = dm[ii3]; col = dc[ii3] }
		if cut_only && ms == 0 {
			return
		}

		pts := [4][3]f32{p0, pp1, p2, pp3}
		idxs := [4]i16{i0, ii1, i2, ii3}
		bv := u32(len(b.cached_verts))
		for k in 0 ..< 4 {
			pos := pts[k]
			vn := fn if dm[idxs[k]] == 0 else linalg.normalize0(dn[idxs[k]] * 0.55 + fn * 0.45)
			append(&b.cached_verts, gfx.Vertex{
				position = pos,
				normal   = vn,
				uv       = {linalg.dot(pos, u_ax) * uv_s, linalg.dot(pos, v_ax) * uv_s},
				color    = col,
			})
		}
		append(&b.cached_indices, bv + 0, bv + 1, bv + 2, bv + 0, bv + 2, bv + 3)
	}

	// Iterate ONLY set cells in `b.surface_masks` via hardware TZCNT!
	// For `.fcsg` (`len(g.base_shell_indices) > 0`), outer flat walls are emitted from `base_shell_verts`,
	// so bricks only need to emit `cut_masks` crater quads!
	cut_only := g.cut_only_mode || len(g.base_shell_indices) > 0
	for lz in 0 ..< CSG64_BRICK_CELLS {
		sm := b.surface_masks[lz]
		if cut_only do sm &= b.cut_masks[lz]
		if sm == 0 do continue
		gz := z_base + lz
		if gz < 1 || gz >= CSG64_RES - 1 do continue

		for sm != 0 {
			bit := int(intrinsics.count_trailing_zeros(sm))
			sm &= sm - 1
			lx := bit & 7
			ly := (bit >> 3) & 7
			gx := x_base + lx
			gy := y_base + ly
			if gx < 1 || gy < 1 do continue

			p_idx := _b64_pt(lx, ly, lz)
			s0 := b.sdf[p_idx] <= 0
			v2 := get_dual(g, b, &local_vi, &dual_pos, &dual_norm, &dual_mat, &dual_col, lx, ly, lz, x_base, y_base, z_base)
			if v2 < 0 do continue

			if gx < CSG64_RES - 1 {
				sx := b.sdf[p_idx + 1] <= 0
				if s0 != sx {
					v0 := get_dual(g, b, &local_vi, &dual_pos, &dual_norm, &dual_mat, &dual_col, lx, ly - 1, lz - 1, x_base, y_base, z_base)
					v1 := get_dual(g, b, &local_vi, &dual_pos, &dual_norm, &dual_mat, &dual_col, lx, ly,     lz - 1, x_base, y_base, z_base)
					v3 := get_dual(g, b, &local_vi, &dual_pos, &dual_norm, &dual_mat, &dual_col, lx, ly - 1, lz,     x_base, y_base, z_base)
					if s0 {
						emit_quad(b, v0, v1, v2, v3, dual_pos[:], dual_norm[:], dual_mat[:], dual_col[:], uv_s, cut_only)
					} else {
						emit_quad(b, v0, v3, v2, v1, dual_pos[:], dual_norm[:], dual_mat[:], dual_col[:], uv_s, cut_only)
					}
				}
			}

			if gy < CSG64_RES - 1 {
				sy := b.sdf[p_idx + CSG64_BRICK_PTS] <= 0
				if s0 != sy {
					v0 := get_dual(g, b, &local_vi, &dual_pos, &dual_norm, &dual_mat, &dual_col, lx - 1, ly, lz - 1, x_base, y_base, z_base)
					v1 := get_dual(g, b, &local_vi, &dual_pos, &dual_norm, &dual_mat, &dual_col, lx - 1, ly, lz,     x_base, y_base, z_base)
					v3 := get_dual(g, b, &local_vi, &dual_pos, &dual_norm, &dual_mat, &dual_col, lx,     ly, lz - 1, x_base, y_base, z_base)
					if s0 {
						emit_quad(b, v0, v1, v2, v3, dual_pos[:], dual_norm[:], dual_mat[:], dual_col[:], uv_s, cut_only)
					} else {
						emit_quad(b, v0, v3, v2, v1, dual_pos[:], dual_norm[:], dual_mat[:], dual_col[:], uv_s, cut_only)
					}
				}
			}

			if gz < CSG64_RES - 1 {
				sz := b.sdf[p_idx + CSG64_BRICK_PTS * CSG64_BRICK_PTS] <= 0
				if s0 != sz {
					v0 := get_dual(g, b, &local_vi, &dual_pos, &dual_norm, &dual_mat, &dual_col, lx - 1, ly - 1, lz, x_base, y_base, z_base)
					v1 := get_dual(g, b, &local_vi, &dual_pos, &dual_norm, &dual_mat, &dual_col, lx,     ly - 1, lz, x_base, y_base, z_base)
					v3 := get_dual(g, b, &local_vi, &dual_pos, &dual_norm, &dual_mat, &dual_col, lx - 1, ly,     lz, x_base, y_base, z_base)
					if s0 {
						emit_quad(b, v0, v1, v2, v3, dual_pos[:], dual_norm[:], dual_mat[:], dual_col[:], uv_s, cut_only)
					} else {
						emit_quad(b, v0, v3, v2, v1, dual_pos[:], dual_norm[:], dual_mat[:], dual_col[:], uv_s, cut_only)
					}
				}
			}
		}
	}
}

// Re-triangulates ONLY bricks flagged in `dirty_mesh_mask`, then concatenates cached brick buffers.
csg_voxel64_extract_mesh_incremental :: proc(
	g:           ^CSG_Voxel_Grid64,
	out_verts:   ^[dynamic]gfx.Vertex,
	out_indices: ^[dynamic]u32,
) -> (rebuilt_bricks: int) {
	clear(out_verts)
	clear(out_indices)
	if g == nil do return 0

	for wi in 0 ..< 8 {
		w := g.dirty_mesh_mask[wi]
		for w != 0 {
			bit := int(intrinsics.count_trailing_zeros(w))
			w &= w - 1
			bi := (wi << 6) | bit
			slot := g.brick_map[bi]
			if slot >= 0 {
				_b64_rebuild_brick_mesh(g, &g.bricks[slot])
				rebuilt_bricks += 1
			}
		}
		g.dirty_mesh_mask[wi] = 0
	}

	total_v := 0
	total_i := 0
	for &b in g.bricks {
		total_v += len(b.cached_verts)
		total_i += len(b.cached_indices)
	}
	reserve(out_verts, total_v)
	reserve(out_indices, total_i)

	for &b in g.bricks {
		if len(b.cached_indices) == 0 do continue
		bv := u32(len(out_verts^))
		append(out_verts, ..b.cached_verts[:])
		for idx in b.cached_indices {
			append(out_indices, bv + idx)
		}
	}
	return rebuilt_bricks
}

// 1-cycle sparse AABB-vs-cut-brick reject for triangle clipping (`cut_brick_mask` bit test).
csg_voxel64_aabb_has_cut :: proc(g: ^CSG_Voxel_Grid64, tmin, tmax: [3]f32) -> bool {
	if g == nil || !g.has_cuts || g.voxel_size <= 1e-5 do return false
	pad := g.voxel_size * 1.5
	if tmax.x < g.cut_aabb_min.x - pad || tmin.x > g.cut_aabb_max.x + pad ||
	   tmax.y < g.cut_aabb_min.y - pad || tmin.y > g.cut_aabb_max.y + pad ||
	   tmax.z < g.cut_aabb_min.z - pad || tmin.z > g.cut_aabb_max.z + pad {
		return false
	}
	inv_b := g.inv_voxel_size * (1.0 / f32(CSG64_BRICK_CELLS))
	bpad := pad * inv_b
	bx0 := clamp(int(math.floor((tmin.x - g.origin.x) * inv_b - bpad)), 0, CSG64_BRICK_DIM - 1)
	by0 := clamp(int(math.floor((tmin.y - g.origin.y) * inv_b - bpad)), 0, CSG64_BRICK_DIM - 1)
	bz0 := clamp(int(math.floor((tmin.z - g.origin.z) * inv_b - bpad)), 0, CSG64_BRICK_DIM - 1)
	bx1 := clamp(int(math.floor((tmax.x - g.origin.x) * inv_b + bpad)), 0, CSG64_BRICK_DIM - 1)
	by1 := clamp(int(math.floor((tmax.y - g.origin.y) * inv_b + bpad)), 0, CSG64_BRICK_DIM - 1)
	bz1 := clamp(int(math.floor((tmax.z - g.origin.z) * inv_b + bpad)), 0, CSG64_BRICK_DIM - 1)
	for bz in bz0 ..= bz1 {
		for by in by0 ..= by1 {
			for bx in bx0 ..= bx1 {
				bi := _b64_idx(bx, by, bz)
				if (g.cut_brick_mask[bi >> 6] & (u64(1) << uint(bi & 63))) != 0 {
					return true
				}
			}
		}
	}
	return false
}

// Samples continuous `cut_sdf` (`< 0` = untouched, `> 0` = carved air, `0` = crater rim) with 1-cycle brick & cell bitmask reject.
csg_voxel64_sample_cut_sdf_trilinear :: proc(g: ^CSG_Voxel_Grid64, pos: [3]f32) -> (sd: f32, is_cut: bool) {
	if g == nil || !g.has_cuts || g.voxel_size <= 1e-5 do return -1.0, false
	pad := g.voxel_size * 1.5
	if pos.x < g.cut_aabb_min.x - pad || pos.x > g.cut_aabb_max.x + pad ||
	   pos.y < g.cut_aabb_min.y - pad || pos.y > g.cut_aabb_max.y + pad ||
	   pos.z < g.cut_aabb_min.z - pad || pos.z > g.cut_aabb_max.z + pad {
		return -1.0, false
	}
	rel := (pos - g.origin) * g.inv_voxel_size
	if rel.x < 0.0 || rel.x >= f32(CSG64_RES) ||
	   rel.y < 0.0 || rel.y >= f32(CSG64_RES) ||
	   rel.z < 0.0 || rel.z >= f32(CSG64_RES) {
		return -1.0, false
	}
	ix := clamp(int(math.floor(rel.x)), 0, CSG64_RES - 1)
	iy := clamp(int(math.floor(rel.y)), 0, CSG64_RES - 1)
	iz := clamp(int(math.floor(rel.z)), 0, CSG64_RES - 1)
	bx, by, bz := ix >> 3, iy >> 3, iz >> 3
	bi := _b64_idx(bx, by, bz)
	if (g.cut_brick_mask[bi >> 6] & (u64(1) << uint(bi & 63))) == 0 {
		return -1.0, false
	}
	slot := g.brick_map[bi]
	if slot < 0 do return -1.0, false
	brk := &g.bricks[slot]
	lx, ly, lz := ix & 7, iy & 7, iz & 7
	if (brk.cut_masks[lz] & (u64(1) << uint((ly << 3) | lx))) == 0 {
		return -1.0, false
	}
	p00 := _b64_pt(lx, ly,     lz)
	p10 := _b64_pt(lx, ly + 1, lz)
	p01 := _b64_pt(lx, ly,     lz + 1)
	p11 := _b64_pt(lx, ly + 1, lz + 1)
	fx := rel.x - f32(ix)
	fy := rel.y - f32(iy)
	fz := rel.z - f32(iz)

	s000 := f32(brk.cut_sdf[p00])
	s100 := f32(brk.cut_sdf[p00 + 1])
	s010 := f32(brk.cut_sdf[p10])
	s110 := f32(brk.cut_sdf[p10 + 1])
	s001 := f32(brk.cut_sdf[p01])
	s101 := f32(brk.cut_sdf[p01 + 1])
	s011 := f32(brk.cut_sdf[p11])
	s111 := f32(brk.cut_sdf[p11 + 1])

	c00 := s000 + (s100 - s000) * fx
	c10 := s010 + (s110 - s010) * fx
	c01 := s001 + (s101 - s001) * fx
	c11 := s011 + (s111 - s011) * fx
	c0  := c00  + (c10  - c00)  * fy
	c1  := c01  + (c11  - c01)  * fy
	q_lerp := c0 + (c1 - c0) * fz

	scale := max(g.voxel_size * 2.5, 0.02) * (1.0 / 127.0)
	return q_lerp * scale, true
}

// ============================================================================
// `.FCSG` ("FAKER CSG"): CRISP OUTER CSG SHELL + SPARSE 64^3 CRATERS + AMORTIZED ISLANDS
// ============================================================================

// Initializes a sparse 64^3 `.fcsg` runtime destruction wrapper around `hulls`:
//   - Snapshots razor-sharp original CSG outer polygons (`base_shell_verts` / `base_shell_indices`) once.
//   - Initializes sparse 8x8x8 bricks using SIMD8 sweeps (`CSG64_BRICK_AIR` / `CSG64_BRICK_SOLID` cost 0 bytes).
csg_voxel64_init_fcsg_from_hulls :: proc(
	hulls:          []CSG_Convex,
	chunk_min:      [3]f32,
	chunk_max:      [3]f32,
	alloc           := context.allocator,
	neighbor_hulls: []CSG_Convex = nil,
	white_vcol:     bool = false,
) -> ^CSG_Voxel_Grid64 {
	g := csg_voxel64_init_from_hulls(hulls, chunk_min, chunk_max, alloc)
	if g == nil do return nil

	g.base_shell_verts   = make([dynamic]gfx.Vertex, 0, 128, alloc)
	g.base_shell_indices = make([dynamic]u32, 0, 256, alloc)
	g.base_shell_hulls   = make([dynamic]CSG_Convex, 0, len(hulls), alloc)
	for h in hulls {
		if len(h.planes) >= 4 {
			append(&g.base_shell_hulls, convex_clone(h, alloc))
		}
	}

	tmp_subs := make([dynamic]engine.Mesh_Submesh, 0, 4, context.temp_allocator)
	csg_triangulate_hulls(hulls, &g.base_shell_verts, &g.base_shell_indices, &tmp_subs, {0, 0, 0}, neighbor_hulls, white_vcol)
	sub_n := min(len(tmp_subs), len(g.base_shell_submeshes))
	for si in 0 ..< sub_n {
		g.base_shell_submeshes[si] = tmp_subs[si]
	}
	g.base_shell_submesh_count = u8(sub_n)

	// Clear initial `dirty_mesh_mask` on untouched outer-shell bricks so ONLY future crater bricks triangulate!
	g.dirty_mesh_mask = {}
	return g
}

// Triangulates a `.fcsg` chunk:
//   - Submesh 0: Original razor-sharp CSG outer polygons clipped in O(1) via `cut_brick_mask` + trilinear `cut_sdf <= 0`!
//   - Submesh 1: Incremental 64^3 Surface Nets rocky crater interior (rebuilding ONLY dirtied 8^3 crater bricks, clipped inside `base_shell_hulls`)!
csg_voxel64_triangulate_fcsg_chunk :: proc(
	g:                    ^CSG_Voxel_Grid64,
	indestructible_hulls: []CSG_Convex,
	out_verts:            ^[dynamic]gfx.Vertex,
	out_indices:          ^[dynamic]u32,
	out_submeshes:        ^[dynamic]engine.Mesh_Submesh,
	sun_dir:              [3]f32 = {0, 0, 0},
	white_vcol:           bool = false,
) {
	clear(out_verts)
	clear(out_indices)
	clear(out_submeshes)
	if g == nil {
		if len(indestructible_hulls) > 0 {
			csg_triangulate_hulls(indestructible_hulls, out_verts, out_indices, out_submeshes, sun_dir, nil, white_vcol)
		}
		return
	}

	lerp_v :: #force_inline proc(a, b: gfx.Vertex, t: f32) -> gfx.Vertex {
		tc := clamp(t, 0.0, 1.0)
		return gfx.Vertex{
			position = linalg.lerp(a.position, b.position, tc),
			normal   = linalg.normalize0(linalg.lerp(a.normal, b.normal, tc)),
			uv       = linalg.lerp(a.uv, b.uv, tc),
			color    = {
				u8(clamp(f32(a.color.r) + (f32(b.color.r) - f32(a.color.r)) * tc, 0.0, 255.0)),
				u8(clamp(f32(a.color.g) + (f32(b.color.g) - f32(a.color.g)) * tc, 0.0, 255.0)),
				u8(clamp(f32(a.color.b) + (f32(b.color.b) - f32(a.color.b)) * tc, 0.0, 255.0)),
				u8(clamp(f32(a.color.a) + (f32(b.color.a) - f32(a.color.a)) * tc, 0.0, 255.0)),
			},
		}
	}

	// Returns `> 0` if `pos` has been carved OR erased by island detachment (`sdf > 0` inside cut AABB).
	eval_fcsg_cut :: #force_inline proc(g: ^CSG_Voxel_Grid64, pos: [3]f32) -> (sd: f32, cut: bool) {
		if sc, ok := csg_voxel64_sample_cut_sdf_trilinear(g, pos); ok {
			return sc, true
		}
		return -1.0, false
	}

	clip_shell_tri :: proc(
		g:          ^CSG_Voxel_Grid64,
		v0, v1, v2: gfx.Vertex,
		depth:      int,
		out_v:      ^[dynamic]gfx.Vertex,
		out_i:      ^[dynamic]u32,
	) {
		tmin := linalg.min(v0.position, linalg.min(v1.position, v2.position))
		tmax := linalg.max(v0.position, linalg.max(v1.position, v2.position))
		if !csg_voxel64_aabb_has_cut(g, tmin, tmax) {
			bv := u32(len(out_v^))
			append(out_v, v0, v1, v2)
			append(out_i, bv, bv + 1, bv + 2)
			return
		}

		vox_sz := max(g.voxel_size, f32(0.02))
		if depth < 2 {
			e01 := linalg.length(v1.position - v0.position)
			e12 := linalg.length(v2.position - v1.position)
			e20 := linalg.length(v0.position - v2.position)
			if max(e01, max(e12, e20)) > vox_sz * 1.65 {
				m01 := lerp_v(v0, v1, 0.5)
				m12 := lerp_v(v1, v2, 0.5)
				m20 := lerp_v(v2, v0, 0.5)
				clip_shell_tri(g, v0,  m01, m20, depth + 1, out_v, out_i)
				clip_shell_tri(g, m01, v1,  m12, depth + 1, out_v, out_i)
				clip_shell_tri(g, m20, m12, v2,  depth + 1, out_v, out_i)
				clip_shell_tri(g, m01, m12, m20, depth + 1, out_v, out_i)
				return
			}
		}

		s0, c0 := eval_fcsg_cut(g, v0.position)
		s1, c1 := eval_fcsg_cut(g, v1.position)
		s2, c2 := eval_fcsg_cut(g, v2.position)
		if !c0 && !c1 && !c2 {
			bv := u32(len(out_v^))
			append(out_v, v0, v1, v2)
			append(out_i, bv, bv + 1, bv + 2)
			return
		}
		if s0 > 0.0 && s1 > 0.0 && s2 > 0.0 do return
		if s0 <= 0.0 && s1 <= 0.0 && s2 <= 0.0 {
			bv := u32(len(out_v^))
			append(out_v, v0, v1, v2)
			append(out_i, bv, bv + 1, bv + 2)
			return
		}

		in_v := [3]gfx.Vertex{v0, v1, v2}
		in_s := [3]f32{s0, s1, s2}
		poly: [6]gfx.Vertex
		pn := 0
		for k in 0 ..< 3 {
			nk := (k + 1) % 3
			va, vb := in_v[k], in_v[nk]
			sa, sb := in_s[k], in_s[nk]
			if sa <= 0.0 {
				poly[pn] = va; pn += 1
			}
			if (sa <= 0.0) != (sb <= 0.0) {
				denom := sb - sa
				t := clamp(-sa / denom, 0.0, 1.0) if abs(denom) > 1e-6 else 0.5
				poly[pn] = lerp_v(va, vb, t); pn += 1
			}
		}
		if pn >= 3 {
			bv := u32(len(out_v^))
			for k in 0 ..< pn do append(out_v, poly[k])
			for k in 0 ..< u32(pn - 2) {
				append(out_i, bv, bv + k + 1, bv + k + 2)
			}
		}
	}

	// 1. Emit clipped razor-sharp outer CSG shell (`slot 0`)
	slot0_first := u32(0)
	if len(g.base_shell_indices) >= 3 {
		for ti := 0; ti + 2 < len(g.base_shell_indices); ti += 3 {
			i0 := g.base_shell_indices[ti + 0]
			i1 := g.base_shell_indices[ti + 1]
			i2 := g.base_shell_indices[ti + 2]
			if int(i0) >= len(g.base_shell_verts) || int(i1) >= len(g.base_shell_verts) || int(i2) >= len(g.base_shell_verts) do continue
			clip_shell_tri(g, g.base_shell_verts[i0], g.base_shell_verts[i1], g.base_shell_verts[i2], 0, out_verts, out_indices)
		}
	}
	if len(indestructible_hulls) > 0 {
		ind_v := make([dynamic]gfx.Vertex, 0, 64, context.temp_allocator)
		ind_i := make([dynamic]u32, 0, 128, context.temp_allocator)
		ind_s := make([dynamic]engine.Mesh_Submesh, 0, 2, context.temp_allocator)
		csg_triangulate_hulls(indestructible_hulls, &ind_v, &ind_i, &ind_s, sun_dir, nil, white_vcol)
		if len(ind_i) >= 3 {
			bv := u32(len(out_verts^))
			append(out_verts, ..ind_v[:])
			for idx in ind_i do append(out_indices, bv + idx)
		}
	}
	if white_vcol {
		for &v in out_verts^ {
			v.color = {255, 255, 255, v.color.a > 0 ? v.color.a : 255}
		}
	}
	slot0_count := u32(len(out_indices^)) - slot0_first
	append(out_submeshes, engine.Mesh_Submesh{first_index = slot0_first, index_count = slot0_count})

	// 2. Rebuild ONLY dirtied 8^3 crater bricks & emit clipped crater interior (`slot 1`)
	crater_v := make([dynamic]gfx.Vertex, 0, 256, context.temp_allocator)
	crater_i := make([dynamic]u32, 0, 512, context.temp_allocator)
	_ = csg_voxel64_extract_mesh_incremental(g, &crater_v, &crater_i)

	slot1_first := u32(len(out_indices^))
	if len(crater_i) >= 3 {
		if len(g.base_shell_hulls) > 0 {
			poly_a := make([dynamic]gfx.Vertex, 0, 12, context.temp_allocator)
			poly_b := make([dynamic]gfx.Vertex, 0, 12, context.temp_allocator)
			clip_plane :: proc(in_p: []gfx.Vertex, pl: CSG_Plane, inset: f32, out_p: ^[dynamic]gfx.Vertex) {
				clear(out_p)
				n := len(in_p)
				if n == 0 do return
				for k in 0 ..< n {
					va := in_p[k]
					vb := in_p[(k + 1) % n]
					da := linalg.dot(pl.normal, va.position) - (pl.dist - inset)
					db := linalg.dot(pl.normal, vb.position) - (pl.dist - inset)
					if da <= 0.0 do append(out_p, va)
					if (da <= 0.0) != (db <= 0.0) {
						denom := db - da
						t := clamp(-da / denom, 0.0, 1.0) if abs(denom) > 1e-6 else 0.5
						append(out_p, gfx.Vertex{
							position = linalg.lerp(va.position, vb.position, t),
							normal   = linalg.normalize0(linalg.lerp(va.normal, vb.normal, t)),
							uv       = linalg.lerp(va.uv, vb.uv, t),
							color    = va.color,
						})
					}
				}
			}

			for ti := 0; ti + 2 < len(crater_i); ti += 3 {
				cv0 := crater_v[crater_i[ti + 0]]
				cv1 := crater_v[crater_i[ti + 1]]
				cv2 := crater_v[crater_i[ti + 2]]
				cmid := (cv0.position + cv1.position + cv2.position) * (1.0 / 3.0)

				// Find the base CSG hull containing (or nearest to) `cmid` and clip crater lip cleanly inside it!
				best_hi := -1
				best_max_d := f32(1e30)
				for bh, hi in g.base_shell_hulls {
					if !aabb_overlaps(cmid, cmid, bh.aabb_min, bh.aabb_max, g.voxel_size * 1.5) do continue
					md := f32(-1e30)
					for bp in bh.planes {
						d := linalg.dot(bp.normal, cmid) - bp.dist
						if d > md do md = d
					}
					if md < best_max_d {
						best_max_d = md
						best_hi = hi
					}
				}
				if best_hi < 0 || best_max_d > g.voxel_size * 1.25 do continue

				bh_ext := g.base_shell_hulls[best_hi].aabb_max - g.base_shell_hulls[best_hi].aabb_min
				inset := min(f32(0.003), min(bh_ext.x, min(bh_ext.y, bh_ext.z)) * 0.15)
				clear(&poly_a)
				append(&poly_a, cv0, cv1, cv2)
				for bp in g.base_shell_hulls[best_hi].planes {
					clip_plane(poly_a[:], bp, inset, &poly_b)
					poly_a, poly_b = poly_b, poly_a
					if len(poly_a) < 3 do break
				}
				if len(poly_a) >= 3 {
					bv := u32(len(out_verts^))
					for pv in poly_a do append(out_verts, pv)
					for k in 0 ..< u32(len(poly_a) - 2) {
						append(out_indices, bv, bv + k + 1, bv + k + 2)
					}
				}
			}
		} else {
			bv := u32(len(out_verts^))
			append(out_verts, ..crater_v[:])
			for idx in crater_i do append(out_indices, bv + idx)
		}
	}
	slot1_count := u32(len(out_indices^)) - slot1_first
	if slot1_count > 0 {
		append(out_submeshes, engine.Mesh_Submesh{first_index = slot1_first, index_count = slot1_count})
	}
}

// Amortized background island snatcher & crumb pruner for `.fcsg` (`CSG_Voxel_Grid64`):
// Runs 64-bit single-register bitwise flood-fill (`pt_solid_rows`) to prune dust crumbs AND
// snatch disconnected ungrounded solid islands out as tight 14-DOP `CSG_Convex` debris hulls!
csg_voxel64_extract_ungrounded_islands :: proc(
	g:                    ^CSG_Voxel_Grid64,
	ground_y:             f32,
	indestructible_hulls: []CSG_Convex,
	is_dynamic_vol:       bool,
	out_detached:         ^[dynamic]CSG_Convex,
	alloc                 := context.allocator,
) -> (modified: bool) {
	if g == nil do return false

	unvisited := g.pt_solid_rows
	total_solid := 0
	first_zy := -1
	for zy in CSG64_PTS ..< CSG64_RES * CSG64_PTS {
		r := unvisited[zy]
		if r != 0 {
			total_solid += int(intrinsics.count_ones(r))
			if first_zy < 0 do first_zy = zy
		}
	}
	if total_solid <= 1 || first_zy < 0 do return false

	Row_Span :: struct {
		zy:   int,
		mask: u64,
	}
	q := make([dynamic]Row_Span, 0, 1024, context.temp_allocator)

	fill_comp :: proc(unvis: ^[CSG64_PTS * CSG64_PTS]u64, q: ^[dynamic]Row_Span, start_zy: int, seed_bit: u64) -> (cnt, s_i, e_i: int) {
		s_i = len(q^)
		s0 := unvis[start_zy] & ~seed_bit
		m0 := seed_bit
		for {
			nx := ((m0 << 1) | (m0 >> 1)) & s0
			if nx == 0 do break
			m0 |= nx
			s0 &~= nx
		}
		unvis[start_zy] = s0
		cnt = int(intrinsics.count_ones(m0))
		append(q, Row_Span{zy = start_zy, mask = m0})
		head := s_i
		n_offs := [4]int{-1, +1, -CSG64_PTS, +CSG64_PTS}
		for head < len(q^) {
			cur := q[head]
			head += 1
			for off in n_offs {
				nzy := cur.zy + off
				if nzy < CSG64_PTS || nzy >= CSG64_RES * CSG64_PTS do continue
				ns := unvis[nzy]
				add := ns & cur.mask
				if add != 0 {
					ns &~= add
					nm := add
					for {
						nx := ((nm << 1) | (nm >> 1)) & ns
						if nx == 0 do break
						nm |= nx
						ns &~= nx
					}
					unvis[nzy] = ns
					cnt += int(intrinsics.count_ones(nm))
					append(q, Row_Span{zy = nzy, mask = nm})
				}
			}
		}
		e_i = len(q^)
		return
	}

	Comp_Rec :: struct {
		cnt, s, e: int,
		anchored:  bool,
	}
	comps := make([dynamic]Comp_Rec, 0, 8, context.temp_allocator)
	max_cnt := 0
	max_idx := 0

	for zy in first_zy ..< CSG64_RES * CSG64_PTS {
		for unvisited[zy] != 0 {
			sb := unvisited[zy] & (0 - unvisited[zy])
			cc, cs, ce := fill_comp(&unvisited, &q, zy, sb)
			ci := len(comps)
			append(&comps, Comp_Rec{cnt = cc, s = cs, e = ce})
			if cc > max_cnt {
				max_cnt = cc
				max_idx = ci
			}
		}
	}

	if len(comps) == 0 do return false

	vox_sz := g.voxel_size
	ground_tol := ground_y + max(f32(0.25), vox_sz * 1.5)
	ind_pad := max(f32(0.12), vox_sz * 1.25)
	if is_dynamic_vol {
		if len(comps) <= 1 do return false
		comps[max_idx].anchored = true
	} else {
		for &comp in comps {
			for idx in comp.s ..< comp.e {
				sp := q[idx]
				gy := sp.zy % CSG64_PTS
				gz := sp.zy / CSG64_PTS
				py := g.origin.y + f32(gy) * vox_sz
				if py <= ground_tol {
					comp.anchored = true
					break
				}
				if len(indestructible_hulls) > 0 {
					pz := g.origin.z + f32(gz) * vox_sz
					lx0 := int(intrinsics.count_trailing_zeros(sp.mask))
					lx1 := 63 - int(intrinsics.count_leading_zeros(sp.mask))
					rmin := [3]f32{g.origin.x + f32(lx0) * vox_sz, py, pz}
					rmax := [3]f32{g.origin.x + f32(lx1) * vox_sz, py, pz}
					for ih in indestructible_hulls {
						if aabb_overlaps(rmin, rmax, ih.aabb_min, ih.aabb_max, ind_pad) {
							comp.anchored = true
							break
						}
					}
					if comp.anchored do break
				}
			}
		}
	}

	erase_spans := make([dynamic]Row_Span, 0, 128, context.temp_allocator)
	s3 :: f32(0.57735027)
	dop_dirs := [14][3]f32{
		{+1, 0, 0}, {-1, 0, 0},
		{0, +1, 0}, {0, -1, 0},
		{0, 0, +1}, {0, 0, -1},
		{+s3, +s3, +s3}, {-s3, +s3, +s3}, {+s3, -s3, +s3}, {-s3, -s3, +s3},
		{+s3, +s3, -s3}, {-s3, +s3, -s3}, {+s3, -s3, -s3}, {-s3, -s3, -s3},
	}

	for comp in comps {
		if comp.anchored do continue
		for idx in comp.s ..< comp.e {
			append(&erase_spans, q[idx])
		}
		// Snatch non-crumb severed islands (`>= 24` solid corners & `>= 0.25m` span) as tight 14-DOP convex debris!
		if out_detached != nil && comp.cnt >= 24 {
			dop_max: [14]f32
			for di in 0 ..< 14 do dop_max[di] = -1e30
			imin := [3]f32{ 1e30,  1e30,  1e30}
			imax := [3]f32{-1e30, -1e30, -1e30}
			for idx in comp.s ..< comp.e {
				sp := q[idx]
				gy := sp.zy % CSG64_PTS
				gz := sp.zy / CSG64_PTS
				py := g.origin.y + f32(gy) * vox_sz
				pz := g.origin.z + f32(gz) * vox_sz
				m := sp.mask
				// Sample row endpoints + strided interior bits in O(1)
				lx_lo := int(intrinsics.count_trailing_zeros(m))
				lx_hi := 63 - int(intrinsics.count_leading_zeros(m))
				pts2 := [2][3]f32{
					{g.origin.x + f32(lx_lo) * vox_sz, py, pz},
					{g.origin.x + f32(lx_hi) * vox_sz, py, pz},
				}
				for pt in pts2 {
					imin = linalg.min(imin, pt)
					imax = linalg.max(imax, pt)
					for d, di in dop_dirs {
						pr := d.x * pt.x + d.y * pt.y + d.z * pt.z
						if pr > dop_max[di] do dop_max[di] = pr
					}
				}
			}
			ext := imax - imin
			if max(ext.x, max(ext.y, ext.z)) >= 0.25 {
				half_v := vox_sz * 0.5
				planes := make([dynamic]CSG_Plane, 0, 14, alloc)
				for d, di in dop_dirs {
					append(&planes, CSG_Plane{
						normal   = d,
						dist     = dop_max[di] + half_v,
						uv_scale = g.uv_scale,
						color    = g.base_color,
					})
				}
				isl_h := CSG_Convex{
					planes   = planes,
					aabb_min = imin - [3]f32{half_v, half_v, half_v},
					aabb_max = imax + [3]f32{half_v, half_v, half_v},
				}
				convex_rebuild_bounds_and_prune(&isl_h, prune_redundant = true)
				if len(isl_h.planes) >= 4 {
					append(out_detached, isl_h)
				} else {
					convex_destroy(&isl_h)
				}
			}
		}
	}

	if len(erase_spans) == 0 do return false

	dirty_b_mask: [8]u64
	erased_min := [3]f32{ 1e30,  1e30,  1e30}
	erased_max := [3]f32{-1e30, -1e30, -1e30}
	for pr in erase_spans {
		y := pr.zy % CSG64_PTS
		z := pr.zy / CSG64_PTS
		g.pt_solid_rows[pr.zy] &~= pr.mask
		m := pr.mask
		for m != 0 {
			x := int(intrinsics.count_trailing_zeros(m))
			m &= m - 1
			wp := g.origin + [3]f32{f32(x), f32(y), f32(z)} * vox_sz
			erased_min = linalg.min(erased_min, wp)
			erased_max = linalg.max(erased_max, wp)
			bx0 := clamp((x - 1) >> 3, 0, CSG64_BRICK_DIM - 1)
			by0 := clamp((y - 1) >> 3, 0, CSG64_BRICK_DIM - 1)
			bz0 := clamp((z - 1) >> 3, 0, CSG64_BRICK_DIM - 1)
			bx1 := clamp(x >> 3, 0, CSG64_BRICK_DIM - 1)
			by1 := clamp(y >> 3, 0, CSG64_BRICK_DIM - 1)
			bz1 := clamp(z >> 3, 0, CSG64_BRICK_DIM - 1)
			for bz in bz0 ..= bz1 {
				for by in by0 ..= by1 {
					for bx in bx0 ..= bx1 {
						bi := _b64_idx(bx, by, bz)
						if g.brick_map[bi] == CSG64_BRICK_AIR do continue
						brk := _b64_alloc_brick(g, bx, by, bz, -127, -127)
						lx := x - (bx << 3)
						ly := y - (by << 3)
						lz := z - (bz << 3)
						if lx >= 0 && lx <= 8 && ly >= 0 && ly <= 8 && lz >= 0 && lz <= 8 {
							p_i := _b64_pt(lx, ly, lz)
							brk.sdf[p_i]     = 64
							brk.cut_sdf[p_i] = 64
							_b64_mask_set(&dirty_b_mask, bi)
							_b64_mask_set(&g.dirty_mesh_mask, bi)
						}
					}
				}
			}
		}
	}

	g.has_cuts = true
	pad_v := [3]f32{vox_sz * 2.0, vox_sz * 2.0, vox_sz * 2.0}
	g.cut_aabb_min = linalg.min(g.cut_aabb_min, erased_min - pad_v)
	g.cut_aabb_max = linalg.max(g.cut_aabb_max, erased_max + pad_v)

	for wi in 0 ..< 8 {
		w := dirty_b_mask[wi]
		for w != 0 {
			bit := int(intrinsics.count_trailing_zeros(w))
			w &= w - 1
			bi := (wi << 6) | bit
			slot := g.brick_map[bi]
			if slot >= 0 {
				_b64_refresh_brick_masks(g, &g.bricks[slot])
			}
		}
	}
	return true
}

// Builds up to 24 merged brick-level box hulls from `CSG_Voxel_Grid64` for dynamic rigidbody fallback.
csg_voxel64_build_coarse_hulls :: proc(
	g:         ^CSG_Voxel_Grid64,
	out_hulls: ^[dynamic]CSG_Convex,
	alloc      := context.allocator,
) {
	if g == nil || out_hulls == nil do return
	for &oh in out_hulls^ do convex_destroy(&oh)
	clear(out_hulls)

	brick_occ: [CSG64_BRICK_TOTAL]bool
	for bz in 0 ..< CSG64_BRICK_DIM {
		for by in 0 ..< CSG64_BRICK_DIM {
			for bx in 0 ..< CSG64_BRICK_DIM {
				bi := _b64_idx(bx, by, bz)
				slot := g.brick_map[bi]
				if slot == CSG64_BRICK_SOLID {
					brick_occ[bi] = true
				} else if slot >= 0 {
					brk := &g.bricks[slot]
					for lz in 0 ..< CSG64_BRICK_PTS {
						for ly in 0 ..< CSG64_BRICK_PTS {
							z := (bz << 3) + lz
							y := (by << 3) + ly
							if z < CSG64_PTS && y < CSG64_PTS {
								if ((g.pt_solid_rows[z * CSG64_PTS + y] >> uint(bx << 3)) & 0xFF) != 0 {
									brick_occ[bi] = true
									break
								}
							}
						}
						if brick_occ[bi] do break
					}
					_ = brk
				}
			}
		}
	}

	used: [CSG64_BRICK_TOTAL]bool
	brick_span := f32(CSG64_BRICK_CELLS) * g.voxel_size
	for bz in 0 ..< CSG64_BRICK_DIM {
		for by in 0 ..< CSG64_BRICK_DIM {
			for bx in 0 ..< CSG64_BRICK_DIM {
				bi := _b64_idx(bx, by, bz)
				if !brick_occ[bi] || used[bi] do continue
				// Greedy 3D brick merge across the 8x8x8 brick grid -> typically 1..8 boxes!
				ex := bx
				for ex + 1 < CSG64_BRICK_DIM && brick_occ[_b64_idx(ex + 1, by, bz)] && !used[_b64_idx(ex + 1, by, bz)] {
					ex += 1
				}
				ey := by
				can_y := true
				for can_y && ey + 1 < CSG64_BRICK_DIM {
					for tx in bx ..= ex {
						if !brick_occ[_b64_idx(tx, ey + 1, bz)] || used[_b64_idx(tx, ey + 1, bz)] { can_y = false; break }
					}
					if can_y do ey += 1
				}
				ez := bz
				can_z := true
				for can_z && ez + 1 < CSG64_BRICK_DIM {
					for ty in by ..= ey {
						for tx in bx ..= ex {
							if !brick_occ[_b64_idx(tx, ty, ez + 1)] || used[_b64_idx(tx, ty, ez + 1)] { can_z = false; break }
						}
						if !can_z do break
					}
					if can_z do ez += 1
				}
				for tz in bz ..= ez {
					for ty in by ..= ey {
						for tx in bx ..= ex {
							used[_b64_idx(tx, ty, tz)] = true
						}
					}
				}
				bmin := g.origin + [3]f32{f32(bx), f32(by), f32(bz)} * brick_span
				bmax := g.origin + [3]f32{f32(ex + 1), f32(ey + 1), f32(ez + 1)} * brick_span
				// Clamp tightly to `base_shell_hulls` union AABB so 8-voxel brick borders don't overshoot walls!
				if len(g.base_shell_hulls) > 0 {
					smin := g.base_shell_hulls[0].aabb_min
					smax := g.base_shell_hulls[0].aabb_max
					for sh in g.base_shell_hulls[1:] {
						smin = linalg.min(smin, sh.aabb_min)
						smax = linalg.max(smax, sh.aabb_max)
					}
					bmin = linalg.max(bmin, smin)
					bmax = linalg.min(bmax, smax)
				}
				if bmax.x - bmin.x < 0.02 || bmax.y - bmin.y < 0.02 || bmax.z - bmin.z < 0.02 do continue
				planes := make([dynamic]CSG_Plane, 6, alloc)
				planes[0] = CSG_Plane{normal = {+1, 0, 0}, dist =  bmax.x, uv_scale = g.uv_scale, color = g.base_color}
				planes[1] = CSG_Plane{normal = {-1, 0, 0}, dist = -bmin.x, uv_scale = g.uv_scale, color = g.base_color}
				planes[2] = CSG_Plane{normal = {0, +1, 0}, dist =  bmax.y, uv_scale = g.uv_scale, color = g.base_color}
				planes[3] = CSG_Plane{normal = {0, -1, 0}, dist = -bmin.y, uv_scale = g.uv_scale, color = g.base_color}
				planes[4] = CSG_Plane{normal = {0, 0, +1}, dist =  bmax.z, uv_scale = g.uv_scale, color = g.base_color}
				planes[5] = CSG_Plane{normal = {0, 0, -1}, dist = -bmin.z, uv_scale = g.uv_scale, color = g.base_color}
				append(out_hulls, CSG_Convex{planes = planes, aabb_min = bmin, aabb_max = bmax})
			}
		}
	}
}
