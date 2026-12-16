package physics_sdf

import "base:runtime"
import "core:math"
import "core:math/linalg"

// ----------------------------------------------------------------------------
// Self-Contained Sparse 64^3 Test Voxel Grid (Backs production SDF_Voxel_Grid64_View)
// Shared by `sdf_benchmark.odin` and `physics_sdf_editor.odin` (replaces archived 24^3).
// ----------------------------------------------------------------------------

@(private = "file")
_TEST_VOXEL64_BRICK_PTS_TOTAL :: SDF_VOXEL64_BRICK_PTS * SDF_VOXEL64_BRICK_PTS * SDF_VOXEL64_BRICK_PTS

@(private = "file")
_Test_Voxel64_Brick :: struct {
	sdf:          [_TEST_VOXEL64_BRICK_PTS_TOTAL]i8,
	surface_mask: [SDF_VOXEL64_BRICK_CELLS]u64,
}

@(private = "file")
_Test_Voxel64_Cut_Brick :: struct {
	cut_sdf:  [_TEST_VOXEL64_BRICK_PTS_TOTAL]i8,
	cut_mask: [SDF_VOXEL64_BRICK_CELLS]u64,
}

SDF_Test_Voxel64 :: struct {
	origin:            [3]f32,
	voxel_size:        f32,
	cut_aabb_min:      [3]f32,
	cut_aabb_max:      [3]f32,
	has_cuts:          bool,
	brick_map:         [SDF_VOXEL64_BRICK_TOTAL]i16,
	active_mask:       [8]u64,
	cut_brick_mask:    [8]u64,
	sdf_ptrs:          [SDF_VOXEL64_BRICK_TOTAL][^]i8,
	surface_mask_ptrs: [SDF_VOXEL64_BRICK_TOTAL][^]u64,
	cut_sdf_ptrs:      [SDF_VOXEL64_BRICK_TOTAL][^]i8,
	cut_mask_ptrs:     [SDF_VOXEL64_BRICK_TOTAL][^]u64,
	bricks:            [SDF_VOXEL64_BRICK_TOTAL]^_Test_Voxel64_Brick,
	cut_bricks:        [SDF_VOXEL64_BRICK_TOTAL]^_Test_Voxel64_Cut_Brick,
	allocator:         runtime.Allocator,
}

sdf_test_voxel64_view :: proc(g: ^SDF_Test_Voxel64) -> SDF_Voxel_Grid64_View {
	if g == nil do return {}
	return SDF_Voxel_Grid64_View{
		origin            = &g.origin,
		voxel_size        = &g.voxel_size,
		cut_aabb_min      = &g.cut_aabb_min,
		cut_aabb_max      = &g.cut_aabb_max,
		has_cuts          = &g.has_cuts,
		cut_brick_mask    = &g.cut_brick_mask,
		cut_sdf_ptrs      = &g.cut_sdf_ptrs,
		cut_mask_ptrs     = &g.cut_mask_ptrs,
		brick_map         = &g.brick_map,
		active_mask       = &g.active_mask,
		sdf_ptrs          = &g.sdf_ptrs,
		surface_mask_ptrs = &g.surface_mask_ptrs,
	}
}

sdf_test_voxel64_destroy :: proc(g: ^SDF_Test_Voxel64) {
	if g == nil do return
	alloc := g.allocator
	for b in g.bricks {
		if b != nil do free(b, alloc)
	}
	for cb in g.cut_bricks {
		if cb != nil do free(cb, alloc)
	}
	free(g, alloc)
}

@(private = "file")
_test_v64_quantize :: #force_inline proc(d, inv_scale: f32) -> i8 {
	return i8(clamp(int(math.round(d * inv_scale)), -127, 127))
}

@(private = "file")
_test_v64_ensure_solid_brick :: proc(g: ^SDF_Test_Voxel64, bi: int, fill_val: i8) -> ^_Test_Voxel64_Brick {
	if b := g.bricks[bi]; b != nil do return b
	b := new(_Test_Voxel64_Brick, g.allocator)
	for &v in b.sdf do v = fill_val
	g.bricks[bi] = b
	g.brick_map[bi] = i16(bi)
	g.sdf_ptrs[bi] = &b.sdf[0]
	g.surface_mask_ptrs[bi] = &b.surface_mask[0]
	return b
}

@(private = "file")
_test_v64_ensure_cut_brick :: proc(g: ^SDF_Test_Voxel64, bi: int) -> ^_Test_Voxel64_Cut_Brick {
	if cb := g.cut_bricks[bi]; cb != nil do return cb
	cb := new(_Test_Voxel64_Cut_Brick, g.allocator)
	for &v in cb.cut_sdf do v = -127
	g.cut_bricks[bi] = cb
	g.cut_sdf_ptrs[bi] = &cb.cut_sdf[0]
	g.cut_mask_ptrs[bi] = &cb.cut_mask[0]
	return cb
}

@(private = "file")
_test_v64_update_brick_masks :: proc(g: ^SDF_Test_Voxel64, bi: int) {
	PTS :: SDF_VOXEL64_BRICK_PTS
	w_idx := bi >> 6
	w_bit := u64(1) << uint(bi & 63)

	if b := g.bricks[bi]; b != nil {
		any_surf := false
		all_neg, all_pos := true, true
		for lz in 0 ..< SDF_VOXEL64_BRICK_CELLS {
			m: u64 = 0
			for ly in 0 ..< SDF_VOXEL64_BRICK_CELLS {
				for lx in 0 ..< SDF_VOXEL64_BRICK_CELLS {
					p00 := (lz * PTS + ly) * PTS + lx
					p10 := p00 + PTS
					p01 := p00 + PTS * PTS
					p11 := p01 + PTS
					neg, pos := false, false
					corners := [8]int{p00, p00 + 1, p10, p10 + 1, p01, p01 + 1, p11, p11 + 1}
					for c in corners {
						sv := b.sdf[c]
						if sv <= 0 { neg = true; all_pos = false }
						if sv >= 0 { pos = true; all_neg = false }
					}
					if neg && pos {
						m |= u64(1) << uint((ly << 3) | lx)
						any_surf = true
					}
				}
			}
			b.surface_mask[lz] = m
		}
		if any_surf {
			g.active_mask[w_idx] |= w_bit
		} else {
			g.active_mask[w_idx] &= ~w_bit
			if all_pos {
				g.brick_map[bi] = -1
			} else if all_neg {
				g.brick_map[bi] = -2
			}
		}
	}

	if cb := g.cut_bricks[bi]; cb != nil {
		any_cut := false
		for lz in 0 ..< SDF_VOXEL64_BRICK_CELLS {
			m: u64 = 0
			for ly in 0 ..< SDF_VOXEL64_BRICK_CELLS {
				for lx in 0 ..< SDF_VOXEL64_BRICK_CELLS {
					p00 := (lz * PTS + ly) * PTS + lx
					p10 := p00 + PTS
					p01 := p00 + PTS * PTS
					p11 := p01 + PTS
					corners := [8]int{p00, p00 + 1, p10, p10 + 1, p01, p01 + 1, p11, p11 + 1}
					for c in corners {
						if cb.cut_sdf[c] > 0 {
							m |= u64(1) << uint((ly << 3) | lx)
							any_cut = true
							break
						}
					}
				}
			}
			cb.cut_mask[lz] = m
		}
		if any_cut {
			g.cut_brick_mask[w_idx] |= w_bit
		} else {
			g.cut_brick_mask[w_idx] &= ~w_bit
		}
	}
}

sdf_test_voxel64_init_box :: proc(he, bmin, bmax: [3]f32, alloc := context.allocator) -> ^SDF_Test_Voxel64 {
	g := new(SDF_Test_Voxel64, alloc)
	g.allocator = alloc
	span := max(bmax.x - bmin.x, max(bmax.y - bmin.y, bmax.z - bmin.z))
	g.voxel_size = span / f32(SDF_VOXEL64_RES)
	g.origin = bmin
	g.cut_aabb_min = {1e30, 1e30, 1e30}
	g.cut_aabb_max = {-1e30, -1e30, -1e30}
	scale := max(g.voxel_size * 2.5, 0.02)
	inv_scale := 127.0 / scale
	brick_span := g.voxel_size * f32(SDF_VOXEL64_BRICK_CELLS)
	brick_diag := brick_span * 0.87 + scale

	PTS :: SDF_VOXEL64_BRICK_PTS
	for bz in 0 ..< SDF_VOXEL64_BRICK_DIM {
		for by in 0 ..< SDF_VOXEL64_BRICK_DIM {
			for bx in 0 ..< SDF_VOXEL64_BRICK_DIM {
				bi := (bz * SDF_VOXEL64_BRICK_DIM + by) * SDF_VOXEL64_BRICK_DIM + bx
				bc := g.origin + [3]f32{f32(bx) + 0.5, f32(by) + 0.5, f32(bz) + 0.5} * brick_span
				dc, _ := sdf_eval_box(bc, he)
				if dc > brick_diag {
					g.brick_map[bi] = -1
					continue
				}
				if dc < -brick_diag {
					g.brick_map[bi] = -2
					continue
				}
				b := _test_v64_ensure_solid_brick(g, bi, 127)
				for lz in 0 ..< PTS {
					pz := g.origin.z + f32(bz * 8 + lz) * g.voxel_size
					for ly in 0 ..< PTS {
						py := g.origin.y + f32(by * 8 + ly) * g.voxel_size
						for lx in 0 ..< PTS {
							px := g.origin.x + f32(bx * 8 + lx) * g.voxel_size
							d, _ := sdf_eval_box({px, py, pz}, he)
							b.sdf[(lz * PTS + ly) * PTS + lx] = _test_v64_quantize(d, inv_scale)
						}
					}
				}
				_test_v64_update_brick_masks(g, bi)
			}
		}
	}
	return g
}

sdf_test_voxel64_carve_sphere :: proc(g: ^SDF_Test_Voxel64, center: [3]f32, radius: f32) {
	if g == nil do return
	scale := max(g.voxel_size * 2.5, 0.02)
	inv_scale := 127.0 / scale
	pad := radius + scale
	g.has_cuts = true
	g.cut_aabb_min = linalg.min(g.cut_aabb_min, center - [3]f32{pad, pad, pad})
	g.cut_aabb_max = linalg.max(g.cut_aabb_max, center + [3]f32{pad, pad, pad})

	brick_span := g.voxel_size * f32(SDF_VOXEL64_BRICK_CELLS)
	inv_b := 1.0 / brick_span
	bx0 := clamp(int(math.floor((center.x - pad - g.origin.x) * inv_b)), 0, SDF_VOXEL64_BRICK_DIM - 1)
	by0 := clamp(int(math.floor((center.y - pad - g.origin.y) * inv_b)), 0, SDF_VOXEL64_BRICK_DIM - 1)
	bz0 := clamp(int(math.floor((center.z - pad - g.origin.z) * inv_b)), 0, SDF_VOXEL64_BRICK_DIM - 1)
	bx1 := clamp(int(math.floor((center.x + pad - g.origin.x) * inv_b)), 0, SDF_VOXEL64_BRICK_DIM - 1)
	by1 := clamp(int(math.floor((center.y + pad - g.origin.y) * inv_b)), 0, SDF_VOXEL64_BRICK_DIM - 1)
	bz1 := clamp(int(math.floor((center.z + pad - g.origin.z) * inv_b)), 0, SDF_VOXEL64_BRICK_DIM - 1)

	PTS :: SDF_VOXEL64_BRICK_PTS
	for bz in bz0 ..= bz1 {
		for by in by0 ..= by1 {
			for bx in bx0 ..= bx1 {
				bi := (bz * SDF_VOXEL64_BRICK_DIM + by) * SDF_VOXEL64_BRICK_DIM + bx
				fill_v := i8(-127) if g.brick_map[bi] == -2 else i8(127)
				b := _test_v64_ensure_solid_brick(g, bi, fill_v)
				cb := _test_v64_ensure_cut_brick(g, bi)
				for lz in 0 ..< PTS {
					pz := g.origin.z + f32(bz * 8 + lz) * g.voxel_size
					for ly in 0 ..< PTS {
						py := g.origin.y + f32(by * 8 + ly) * g.voxel_size
						for lx in 0 ..< PTS {
							px := g.origin.x + f32(bx * 8 + lx) * g.voxel_size
							idx := (lz * PTS + ly) * PTS + lx
							diff := [3]f32{px - center.x, py - center.y, pz - center.z}
							dist := math.sqrt(diff.x * diff.x + diff.y * diff.y + diff.z * diff.z)
							cut_d := radius - dist
							q_cut := _test_v64_quantize(cut_d, inv_scale)
							if q_cut > cb.cut_sdf[idx] do cb.cut_sdf[idx] = q_cut
							q_cur := f32(b.sdf[idx]) * (scale / 127.0)
							if cut_d > q_cur do b.sdf[idx] = _test_v64_quantize(cut_d, inv_scale)
						}
					}
				}
				_test_v64_update_brick_masks(g, bi)
			}
		}
	}
}

sdf_test_voxel64_clip_x :: proc(g: ^SDF_Test_Voxel64, x_thresh: f32, keep_less_than: bool) {
	if g == nil do return
	scale := max(g.voxel_size * 2.5, 0.02)
	inv_scale := 127.0 / scale
	PTS :: SDF_VOXEL64_BRICK_PTS
	for bz in 0 ..< SDF_VOXEL64_BRICK_DIM {
		for by in 0 ..< SDF_VOXEL64_BRICK_DIM {
			for bx in 0 ..< SDF_VOXEL64_BRICK_DIM {
				bi := (bz * SDF_VOXEL64_BRICK_DIM + by) * SDF_VOXEL64_BRICK_DIM + bx
				if g.brick_map[bi] == -1 do continue
				fill_v := i8(-127) if g.brick_map[bi] == -2 else i8(127)
				b := _test_v64_ensure_solid_brick(g, bi, fill_v)
				for lz in 0 ..< PTS {
					for ly in 0 ..< PTS {
						for lx in 0 ..< PTS {
							px := g.origin.x + f32(bx * 8 + lx) * g.voxel_size
							idx := (lz * PTS + ly) * PTS + lx
							plane_d := (px - x_thresh) if keep_less_than else (x_thresh - px)
							q_cur := f32(b.sdf[idx]) * (scale / 127.0)
							if plane_d > q_cur do b.sdf[idx] = _test_v64_quantize(plane_d, inv_scale)
						}
					}
				}
				_test_v64_update_brick_masks(g, bi)
			}
		}
	}
}