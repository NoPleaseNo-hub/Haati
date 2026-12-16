package engine

// =============================================================================
// CPU Sparse 3-Level u64 Bitmask Brickmap Builder (`world_brickmap.odin`)
// =============================================================================
// Rasterizes static MeshRenderer OBBs + CSGVolume convex hulls + Cut Spheres into
// a 3-level u64 bitmask hierarchy (`512x256x512` @ 0.20m = `102.4 x 51.2 x 102.4m`)
// and uploads compact arrays directly to GPU SSBOs for hierarchical DDA raytracing.
//
// Zero-Hitch Optimizations:
//   1. Per-axis static-scene-bounds locking: whenever static geometry fits inside the
//      brickmap span along an axis, the origin locks permanently to the static bounds
//      center (0 scroll rebuilds forever during camera movement).
//   2. Separable O(1) 64-bit `4x4x4` AABB bitmask evaluation + axis-aligned CSG plane
//      folding (replaces 64x6 scalar dot-product loops with 12 compares + 3 bitshifts).
//   3. Lock-free multi-core Z-super-slice parallelization (`job_parallel_for`
//      across 32 disjoint `sz` slices with parallel L2-resident clearing and atomic
//      brick pool slot allocation).

import "base:intrinsics"
import "base:runtime"
import "core:math"
import "core:math/linalg"
import "core:mem"
import "core:time"
import gfx "gfx"

@(private = "file")
_world_bm: struct {
	slab:               []u8,
	super_grid:         []u64,
	brick_grid:         []u16,
	bricks:             []gfx.Brick_Geom,
	brick_count:        int,
	allocated:          bool,
	has_origin:         bool,
	origin:             [3]f32,
	last_rebuild_gen:   u64,
	last_cut_count:     int,
	last_obb_count:     int,
	last_hull_count:    int,
	last_geom_hash:     u64,
	cpu_build_ms:       f64,
	active_super_cells: int,
	rebuild_count:      u64,
}

@(private = "file")
_bm_ensure_alloc :: proc() {
	if _world_bm.allocated do return
	super_bytes :: gfx.BRICKMAP_SUPER_COUNT * size_of(u64)
	grid_bytes  :: gfx.BRICKMAP_GRID_COUNT * size_of(u16)
	geom_bytes  :: gfx.BRICKMAP_MAX_BRICKS * size_of(gfx.Brick_Geom)
	grid_off    :: ((super_bytes + 63) / 64) * 64
	geom_off    :: ((grid_off + grid_bytes + 63) / 64) * 64
	total_bytes :: geom_off + geom_bytes

	slab, err := mem.alloc_bytes(total_bytes, 64, runtime.default_allocator())
	if err != nil do return
	base := raw_data(slab)
	_world_bm.slab       = slab
	_world_bm.super_grid = ([^]u64)(base)[:gfx.BRICKMAP_SUPER_COUNT]
	_world_bm.brick_grid = ([^]u16)(&base[grid_off])[:gfx.BRICKMAP_GRID_COUNT]
	_world_bm.bricks     = ([^]gfx.Brick_Geom)(&base[geom_off])[:gfx.BRICKMAP_MAX_BRICKS]
	_world_bm.allocated  = true
}

world_brickmap_shutdown :: proc() {
	if _world_bm.allocated && _world_bm.slab != nil {
		mem.free_bytes(_world_bm.slab, runtime.default_allocator())
	}
	_world_bm = {}
	gfx.brickmap_reset_gpu_state()
}

world_brickmap_reset :: proc() {
	if _world_bm.allocated {
		runtime.mem_zero(raw_data(_world_bm.super_grid), len(_world_bm.super_grid) * size_of(u64))
		runtime.mem_zero(raw_data(_world_bm.brick_grid), len(_world_bm.brick_grid) * size_of(u16))
	}
	_world_bm.brick_count = 0
	_world_bm.has_origin = false
	_world_bm.origin = {}
	_world_bm.last_rebuild_gen = 0
	_world_bm.last_cut_count = 0
	_world_bm.last_obb_count = 0
	_world_bm.last_hull_count = 0
	_world_bm.last_geom_hash = 0
	_world_bm.cpu_build_ms = 0
	_world_bm.active_super_cells = 0
	_world_bm.rebuild_count = 0
	gfx.brickmap_reset_gpu_state()
}

// Separable branch-light 64-bit `4x4x4` voxel occupancy bitmask for an AABB `[bmin, bmax]`
// inside brick `[wx_b, wy_b, wz_b]` (`voxel_size = 0.20m`, centers at `+0.10, +0.30, +0.50, +0.70`).
@(private = "file")
_bm_aabb_brick_mask :: #force_inline proc(wx_b, wy_b, wz_b: f32, bmin, bmax: [3]f32) -> u64 {
	if wx_b + 0.10 >= bmin.x && wx_b + 0.70 <= bmax.x &&
	   wy_b + 0.10 >= bmin.y && wy_b + 0.70 <= bmax.y &&
	   wz_b + 0.10 >= bmin.z && wz_b + 0.70 <= bmax.z {
		return ~u64(0)
	}
	mx: u64 = 0
	if wx_b + 0.10 >= bmin.x && wx_b + 0.10 <= bmax.x do mx |= 1
	if wx_b + 0.30 >= bmin.x && wx_b + 0.30 <= bmax.x do mx |= 2
	if wx_b + 0.50 >= bmin.x && wx_b + 0.50 <= bmax.x do mx |= 4
	if wx_b + 0.70 >= bmin.x && wx_b + 0.70 <= bmax.x do mx |= 8
	if mx == 0 do return 0

	my: u64 = 0
	if wy_b + 0.10 >= bmin.y && wy_b + 0.10 <= bmax.y do my |= mx
	if wy_b + 0.30 >= bmin.y && wy_b + 0.30 <= bmax.y do my |= (mx << 4)
	if wy_b + 0.50 >= bmin.y && wy_b + 0.50 <= bmax.y do my |= (mx << 8)
	if wy_b + 0.70 >= bmin.y && wy_b + 0.70 <= bmax.y do my |= (mx << 12)
	if my == 0 do return 0

	mz: u64 = 0
	if wz_b + 0.10 >= bmin.z && wz_b + 0.10 <= bmax.z do mz |= my
	if wz_b + 0.30 >= bmin.z && wz_b + 0.30 <= bmax.z do mz |= (my << 16)
	if wz_b + 0.50 >= bmin.z && wz_b + 0.50 <= bmax.z do mz |= (my << 32)
	if wz_b + 0.70 >= bmin.z && wz_b + 0.70 <= bmax.z do mz |= (my << 48)
	return mz
}

@(private = "file")
_BM_Decoded_OBB :: struct {
	bx0, bx1:     int,
	by0, by1:     int,
	bz0, bz1:     int,
	is_aabb:      bool,
	is_ellipsoid: bool,
	bmin:         [3]f32,
	bmax:         [3]f32,
	c:            [3]f32,
	ax:           [3]f32,
	ay:           [3]f32,
	az:           [3]f32,
	hx, hy, hz:   f32,
	albedo:       [4]f32,
	emissive:     [4]f32,
}

@(private = "file")
_BM_Decoded_Hull :: struct {
	bx0, bx1:     int,
	by0, by1:     int,
	bz0, bz1:     int,
	eff_min:      [3]f32,
	eff_max:      [3]f32,
	angled_first: int,
	angled_count: int,
	albedo:       [4]f32,
	emissive:     [4]f32,
}

@(private = "file")
_BM_Decoded_Cut :: struct {
	bx0, bx1: int,
	by0, by1: int,
	bz0, bz1: int,
	c:        [3]f32,
	r2:       f32,
}

@(private = "file")
_BM_Build_Ctx :: struct {
	origin:             [3]f32,
	super_grid:         []u64,
	brick_grid:         []u16,
	bricks:             []gfx.Brick_Geom,
	obbs:               []_BM_Decoded_OBB,
	hulls:              []_BM_Decoded_Hull,
	angled_planes:      []gfx.SDF_Plane,
	cuts:               []_BM_Decoded_Cut,
	brick_count:        u32,
	active_super_cells: int,
}

// Writes/merges `mask` into `(bx, by, bz)` within a disjoint `sz` worker slice.
@(private = "file")
_bm_or_brick_worker :: #force_inline proc(ctx: ^_BM_Build_Ctx, bx, by, bz: int, mask: u64, albedo, emissive: [4]f32) {
	if mask == 0 do return
	cell_idx := (bz * gfx.BRICKMAP_GY + by) * gfx.BRICKMAP_GX + bx
	bi1 := ctx.brick_grid[cell_idx]
	if bi1 == 0 {
		slot := intrinsics.atomic_add(&ctx.brick_count, 1)
		if slot >= gfx.BRICKMAP_MAX_BRICKS do return
		ctx.brick_grid[cell_idx] = u16(slot + 1)

		sx, sy, sz := bx >> 2, by >> 2, bz >> 2
		s_idx := (sz * gfx.BRICKMAP_SUPER_Y + sy) * gfx.BRICKMAP_SUPER_X + sx
		s_bit := u64(((bz & 3) << 4) | ((by & 3) << 2) | (bx & 3))
		ctx.super_grid[s_idx] |= (u64(1) << s_bit)

		ctx.bricks[slot] = gfx.Brick_Geom{
			occ_lo       = u32(mask & 0xFFFFFFFF),
			occ_hi       = u32(mask >> 32),
			coord_xy     = {bx = u16(bx), by = u16(by)},
			coord_z      = u32(bz),
			albedo_rough = albedo,
			emissive_pad = emissive,
		}
		return
	}

	g := &ctx.bricks[bi1 - 1]
	old_mask := u64(g.occ_lo) | (u64(g.occ_hi) << 32)
	merged := old_mask | mask
	g.occ_lo = u32(merged & 0xFFFFFFFF)
	g.occ_hi = u32(merged >> 32)

	old_w := f32(intrinsics.count_ones(old_mask))
	new_w := f32(intrinsics.count_ones(mask & ~old_mask))
	if new_w <= 0.0 do new_w = f32(intrinsics.count_ones(mask)) * 0.25
	tot := max(old_w + new_w, 1.0)
	inv_tot := 1.0 / tot
	g.albedo_rough.x = (g.albedo_rough.x * old_w + albedo.x * new_w) * inv_tot
	g.albedo_rough.y = (g.albedo_rough.y * old_w + albedo.y * new_w) * inv_tot
	g.albedo_rough.z = (g.albedo_rough.z * old_w + albedo.z * new_w) * inv_tot
	g.albedo_rough.w = min(g.albedo_rough.w, albedo.w)

	if emissive.w > 0.5 {
		em_mag_new := emissive.x + emissive.y + emissive.z
		em_mag_old := g.emissive_pad.x + g.emissive_pad.y + g.emissive_pad.z
		if g.emissive_pad.w < 0.5 || em_mag_new > em_mag_old {
			g.emissive_pad = emissive
		}
	}
}

@(private = "file")
_bm_rebuild_sz_worker :: proc(start_sz, end_sz: int, user_data: rawptr) {
	ctx := (^_BM_Build_Ctx)(user_data)
	vx :: gfx.BRICKMAP_VOXEL_SIZE // 0.20m
	bs :: gfx.BRICKMAP_BRICK_SIZE // 0.80m
	pad :: f32(0.025)
	brick_rad_bound :: f32(0.72)
	origin := ctx.origin

	super_slice_len :: gfx.BRICKMAP_SUPER_Y * gfx.BRICKMAP_SUPER_X // 512 u64s (4 KB)
	brick_slice_len :: 4 * gfx.BRICKMAP_GY * gfx.BRICKMAP_GX       // 32,768 u16s (64 KB)

	local_active_super := 0

	for sz in start_sz ..< end_sz {
		s_base := sz * super_slice_len
		b_base := sz * brick_slice_len
		runtime.mem_zero(&ctx.super_grid[s_base], super_slice_len * size_of(u64))
		runtime.mem_zero(&ctx.brick_grid[b_base], brick_slice_len * size_of(u16))

		bz_min := sz * 4
		bz_max := bz_min + 3

		// 1. Static OBBs overlapping this Z super-slice
		for &b in ctx.obbs {
			if b.bz1 < bz_min || b.bz0 > bz_max do continue
			z0 := max(b.bz0, bz_min)
			z1 := min(b.bz1, bz_max)

			if b.is_aabb {
				for bz in z0 ..= z1 {
					wz_b := origin.z + f32(bz) * bs
					for by in b.by0 ..= b.by1 {
						wy_b := origin.y + f32(by) * bs
						for bx in b.bx0 ..= b.bx1 {
							cell_idx := (bz * gfx.BRICKMAP_GY + by) * gfx.BRICKMAP_GX + bx
							bi1 := ctx.brick_grid[cell_idx]
							if bi1 != 0 {
								gp := &ctx.bricks[bi1 - 1]
								if (gp.occ_lo & gp.occ_hi) == 0xFFFFFFFF do continue
							} else if intrinsics.atomic_load(&ctx.brick_count) >= gfx.BRICKMAP_MAX_BRICKS {
								continue
							}
							wx_b := origin.x + f32(bx) * bs
							mask := _bm_aabb_brick_mask(wx_b, wy_b, wz_b, b.bmin, b.bmax)
							if mask != 0 {
								_bm_or_brick_worker(ctx, bx, by, bz, mask, b.albedo, b.emissive)
							}
						}
					}
				}
				continue
			}

			for bz in z0 ..= z1 {
				wz_b := origin.z + f32(bz) * bs
				for by in b.by0 ..= b.by1 {
					wy_b := origin.y + f32(by) * bs
					for bx in b.bx0 ..= b.bx1 {
						cell_idx := (bz * gfx.BRICKMAP_GY + by) * gfx.BRICKMAP_GX + bx
						bi1 := ctx.brick_grid[cell_idx]
						if bi1 != 0 {
							gp := &ctx.bricks[bi1 - 1]
							if (gp.occ_lo & gp.occ_hi) == 0xFFFFFFFF do continue
						} else if intrinsics.atomic_load(&ctx.brick_count) >= gfx.BRICKMAP_MAX_BRICKS {
							continue
						}

						wx_b := origin.x + f32(bx) * bs
						rel_b := [3]f32{wx_b + 0.5 * bs - b.c.x, wy_b + 0.5 * bs - b.c.y, wz_b + 0.5 * bs - b.c.z}
						dx := abs(linalg.dot(rel_b, b.ax))
						dy := abs(linalg.dot(rel_b, b.ay))
						dz := abs(linalg.dot(rel_b, b.az))
						if dx > b.hx + brick_rad_bound ||
						   dy > b.hy + brick_rad_bound ||
						   dz > b.hz + brick_rad_bound {
							continue
						}
						if !b.is_ellipsoid &&
						   dx <= b.hx - brick_rad_bound &&
						   dy <= b.hy - brick_rad_bound &&
						   dz <= b.hz - brick_rad_bound {
							_bm_or_brick_worker(ctx, bx, by, bz, ~u64(0), b.albedo, b.emissive)
							continue
						}
						mask: u64 = 0
						if b.is_ellipsoid {
							inv_hx := f32(1.0) / max(b.hx, f32(0.02))
							inv_hy := f32(1.0) / max(b.hy, f32(0.02))
							inv_hz := f32(1.0) / max(b.hz, f32(0.02))
							for vz in 0 ..< 4 {
								pz := wz_b + (f32(vz) + 0.5) * vx - b.c.z
								for vy in 0 ..< 4 {
									py := wy_b + (f32(vy) + 0.5) * vx - b.c.y
									row_bit := (vz << 4) | (vy << 2)
									for vx_i in 0 ..< 4 {
										px := wx_b + (f32(vx_i) + 0.5) * vx - b.c.x
										qx := (px * b.ax.x + py * b.ax.y + pz * b.ax.z) * inv_hx
										if abs(qx) > 1.0 do continue
										qy := (px * b.ay.x + py * b.ay.y + pz * b.ay.z) * inv_hy
										qxy2 := qx * qx + qy * qy
										if qxy2 > 1.0 do continue
										qz := (px * b.az.x + py * b.az.y + pz * b.az.z) * inv_hz
										if qxy2 + qz * qz <= 1.0 {
											mask |= (u64(1) << u64(row_bit | vx_i))
										}
									}
								}
							}
						} else {
							for vz in 0 ..< 4 {
								pz := wz_b + (f32(vz) + 0.5) * vx - b.c.z
								for vy in 0 ..< 4 {
									py := wy_b + (f32(vy) + 0.5) * vx - b.c.y
									row_bit := (vz << 4) | (vy << 2)
									for vx_i in 0 ..< 4 {
										px := wx_b + (f32(vx_i) + 0.5) * vx - b.c.x
										qx := px * b.ax.x + py * b.ax.y + pz * b.ax.z
										if abs(qx) > b.hx do continue
										qy := px * b.ay.x + py * b.ay.y + pz * b.ay.z
										if abs(qy) > b.hy do continue
										qz := px * b.az.x + py * b.az.y + pz * b.az.z
										if abs(qz) <= b.hz {
											mask |= (u64(1) << u64(row_bit | vx_i))
										}
									}
								}
							}
						}
						if mask != 0 {
							_bm_or_brick_worker(ctx, bx, by, bz, mask, b.albedo, b.emissive)
						}
					}
				}
			}
		}

		// 2. Static CSG convex hulls overlapping this Z super-slice
		for &h in ctx.hulls {
			if h.bz1 < bz_min || h.bz0 > bz_max do continue
			z0 := max(h.bz0, bz_min)
			z1 := min(h.bz1, bz_max)

			// Fast-path A: Purely axis-aligned CSG box hull (0 angled planes left)
			if h.angled_count == 0 {
				for bz in z0 ..= z1 {
					wz_b := origin.z + f32(bz) * bs
					for by in h.by0 ..= h.by1 {
						wy_b := origin.y + f32(by) * bs
						for bx in h.bx0 ..= h.bx1 {
							cell_idx := (bz * gfx.BRICKMAP_GY + by) * gfx.BRICKMAP_GX + bx
							bi1 := ctx.brick_grid[cell_idx]
							if bi1 != 0 {
								gp := &ctx.bricks[bi1 - 1]
								if (gp.occ_lo & gp.occ_hi) == 0xFFFFFFFF do continue
							} else if intrinsics.atomic_load(&ctx.brick_count) >= gfx.BRICKMAP_MAX_BRICKS {
								continue
							}
							wx_b := origin.x + f32(bx) * bs
							mask := _bm_aabb_brick_mask(wx_b, wy_b, wz_b, h.eff_min, h.eff_max)
							if mask != 0 {
								_bm_or_brick_worker(ctx, bx, by, bz, mask, h.albedo, h.emissive)
							}
						}
					}
				}
				continue
			}

			// Fast-path B: Angled convex hull — prune non-cutting planes per brick & iterate only set AABB bits
			active_pl: [64]gfx.SDF_Plane
			for bz in z0 ..= z1 {
				wz_b := origin.z + f32(bz) * bs
				cz_b := wz_b + 0.5 * bs
				for by in h.by0 ..= h.by1 {
					wy_b := origin.y + f32(by) * bs
					cy_b := wy_b + 0.5 * bs
					for bx in h.bx0 ..= h.bx1 {
						cell_idx := (bz * gfx.BRICKMAP_GY + by) * gfx.BRICKMAP_GX + bx
						bi1 := ctx.brick_grid[cell_idx]
						if bi1 != 0 {
							gp := &ctx.bricks[bi1 - 1]
							if (gp.occ_lo & gp.occ_hi) == 0xFFFFFFFF do continue
						} else if intrinsics.atomic_load(&ctx.brick_count) >= gfx.BRICKMAP_MAX_BRICKS {
							continue
						}

						wx_b := origin.x + f32(bx) * bs
						cx_b := wx_b + 0.5 * bs
						rejected := false
						n_act := 0
						overflow_planes := false
						for pi in h.angled_first ..< h.angled_first + h.angled_count {
							pl := ctx.angled_planes[pi]
							pd := pl.x * cx_b + pl.y * cy_b + pl.z * cz_b + pl.w
							if pd > brick_rad_bound {
								rejected = true
								break
							}
							if pd > -brick_rad_bound {
								if n_act < len(active_pl) {
									active_pl[n_act] = pl
									n_act += 1
								} else {
									overflow_planes = true
								}
							}
						}
						if rejected do continue

						mask := _bm_aabb_brick_mask(wx_b, wy_b, wz_b, h.eff_min, h.eff_max)
						if mask == 0 do continue

						if n_act == 0 && !overflow_planes {
							_bm_or_brick_worker(ctx, bx, by, bz, mask, h.albedo, h.emissive)
							continue
						}

						final_mask := mask
						for tmp := mask; tmp != 0; tmp &= tmp - 1 {
							bit := int(intrinsics.count_trailing_zeros(tmp))
							vx_i := bit & 3
							vy   := (bit >> 2) & 3
							vz   := (bit >> 4) & 3
							px := wx_b + (f32(vx_i) + 0.5) * vx
							py := wy_b + (f32(vy)   + 0.5) * vx
							pz := wz_b + (f32(vz)   + 0.5) * vx
							inside := true
							if overflow_planes {
								for pi in h.angled_first ..< h.angled_first + h.angled_count {
									pl := ctx.angled_planes[pi]
									if pl.x * px + pl.y * py + pl.z * pz + pl.w > pad {
										inside = false
										break
									}
								}
							} else {
								for ai in 0 ..< n_act {
									pl := active_pl[ai]
									if pl.x * px + pl.y * py + pl.z * pz + pl.w > pad {
										inside = false
										break
									}
								}
							}
							if !inside {
								final_mask &= ~(u64(1) << u64(bit))
							}
						}
						if final_mask != 0 {
							_bm_or_brick_worker(ctx, bx, by, bz, final_mask, h.albedo, h.emissive)
						}
					}
				}
			}
		}

		// 3. Negative-carve CSG cut spheres overlapping this Z super-slice
		for &cut in ctx.cuts {
			if cut.bz1 < bz_min || cut.bz0 > bz_max do continue
			z0 := max(cut.bz0, bz_min)
			z1 := min(cut.bz1, bz_max)
			for bz in z0 ..= z1 {
				wz_b := origin.z + f32(bz) * bs
				for by in cut.by0 ..= cut.by1 {
					wy_b := origin.y + f32(by) * bs
					for bx in cut.bx0 ..= cut.bx1 {
						cell_idx := (bz * gfx.BRICKMAP_GY + by) * gfx.BRICKMAP_GX + bx
						bi1 := ctx.brick_grid[cell_idx]
						if bi1 == 0 do continue
						g := &ctx.bricks[bi1 - 1]
						mask := u64(g.occ_lo) | (u64(g.occ_hi) << 32)
						wx_b := origin.x + f32(bx) * bs
						for vz in 0 ..< 4 {
							dz := wz_b + (f32(vz) + 0.5) * vx - cut.c.z
							dz2 := dz * dz
							if dz2 > cut.r2 do continue
							for vy in 0 ..< 4 {
								dy := wy_b + (f32(vy) + 0.5) * vx - cut.c.y
								dyz2 := dz2 + dy * dy
								if dyz2 > cut.r2 do continue
								row_bit := (vz << 4) | (vy << 2)
								for vx_i in 0 ..< 4 {
									dx := wx_b + (f32(vx_i) + 0.5) * vx - cut.c.x
									if dyz2 + dx * dx <= cut.r2 {
										mask &= ~(u64(1) << u64(row_bit | vx_i))
									}
								}
							}
						}
						g.occ_lo = u32(mask & 0xFFFFFFFF)
						g.occ_hi = u32(mask >> 32)
						if mask == 0 {
							ctx.brick_grid[cell_idx] = 0
							sx, sy := bx >> 2, by >> 2
							s_idx := (sz * gfx.BRICKMAP_SUPER_Y + sy) * gfx.BRICKMAP_SUPER_X + sx
							s_bit := u64(((bz & 3) << 4) | ((by & 3) << 2) | (bx & 3))
							ctx.super_grid[s_idx] &= ~(u64(1) << s_bit)
						}
					}
				}
			}
		}

		for i in 0 ..< super_slice_len {
			if ctx.super_grid[s_base + i] != 0 {
				local_active_super += 1
			}
		}
	}

	if local_active_super > 0 {
		intrinsics.atomic_add(&ctx.active_super_cells, local_active_super)
	}
}

world_brickmap_rebuild :: proc(
	origin: [3]f32,
	obbs: []gfx.SDF_OBB,
	hulls: []gfx.SDF_Hull,
	planes: []gfx.SDF_Plane,
	cuts: []gfx.SDF_Cut_Sphere,
) {
	t0 := time.tick_now()
	_bm_ensure_alloc()
	if !_world_bm.allocated do return

	_world_bm.origin = origin
	_world_bm.has_origin = true

	bs :: gfx.BRICKMAP_BRICK_SIZE // 0.80m
	inv_bs :: f32(1.0) / bs
	pad :: f32(0.025)
	dom_max := origin + [3]f32{
		f32(gfx.BRICKMAP_GX) * bs,
		f32(gfx.BRICKMAP_GY) * bs,
		f32(gfx.BRICKMAP_GZ) * bs,
	}

	// Pre-decode overlapping OBBs
	dec_obbs := make([dynamic]_BM_Decoded_OBB, 0, len(obbs), context.temp_allocator)
	for &b in obbs {
		c  := b.center_pad.xyz
		ax := b.axis_x_hx.xyz
		ay := b.axis_y_hy.xyz
		az := b.axis_z_hz.xyz
		hx := max(b.axis_x_hx.w, f32(0.02)) + pad
		hy := max(b.axis_y_hy.w, f32(0.02)) + pad
		hz := max(b.axis_z_hz.w, f32(0.02)) + pad

		ex := abs(ax.x) * hx + abs(ay.x) * hy + abs(az.x) * hz
		ey := abs(ax.y) * hx + abs(ay.y) * hy + abs(az.y) * hz
		ez := abs(ax.z) * hx + abs(ay.z) * hy + abs(az.z) * hz
		bmin := c - [3]f32{ex, ey, ez}
		bmax := c + [3]f32{ex, ey, ez}
		if bmax.x < origin.x || bmin.x > dom_max.x ||
		   bmax.y < origin.y || bmin.y > dom_max.y ||
		   bmax.z < origin.z || bmin.z > dom_max.z {
			continue
		}

		bx0 := clamp(int(math.floor((bmin.x - origin.x) * inv_bs)), 0, gfx.BRICKMAP_GX - 1)
		bx1 := clamp(int(math.floor((bmax.x - origin.x) * inv_bs)), 0, gfx.BRICKMAP_GX - 1)
		by0 := clamp(int(math.floor((bmin.y - origin.y) * inv_bs)), 0, gfx.BRICKMAP_GY - 1)
		by1 := clamp(int(math.floor((bmax.y - origin.y) * inv_bs)), 0, gfx.BRICKMAP_GY - 1)
		bz0 := clamp(int(math.floor((bmin.z - origin.z) * inv_bs)), 0, gfx.BRICKMAP_GZ - 1)
		bz1 := clamp(int(math.floor((bmax.z - origin.z) * inv_bs)), 0, gfx.BRICKMAP_GZ - 1)
		if bx0 > bx1 || by0 > by1 || bz0 > bz1 do continue

		max_h := max(hx, max(hy, hz))
		axis_aligned :: #force_inline proc(v: [3]f32, mh: f32) -> bool {
			return (abs(v.y) + abs(v.z)) * mh <= 0.005 ||
			       (abs(v.x) + abs(v.z)) * mh <= 0.005 ||
			       (abs(v.x) + abs(v.y)) * mh <= 0.005
		}
		is_ellipsoid := b.center_pad.w > 0.5
		is_aabb := !is_ellipsoid && axis_aligned(ax, max_h) && axis_aligned(ay, max_h) && axis_aligned(az, max_h)

		append(&dec_obbs, _BM_Decoded_OBB{
			bx0          = bx0, bx1 = bx1,
			by0          = by0, by1 = by1,
			bz0          = bz0, bz1 = bz1,
			is_aabb      = is_aabb,
			is_ellipsoid = is_ellipsoid,
			bmin     = bmin,
			bmax     = bmax,
			c        = c,
			ax       = ax,
			ay       = ay,
			az       = az,
			hx       = hx, hy = hy, hz = hz,
			albedo   = b.albedo_rough,
			emissive = b.emissive_pow,
		})
	}

	// Pre-decode overlapping CSG convex hulls, folding axis-aligned planes into `eff_min`/`eff_max`
	n_planes := len(planes)
	dec_hulls := make([dynamic]_BM_Decoded_Hull, 0, len(hulls), context.temp_allocator)
	angled_planes := make([dynamic]gfx.SDF_Plane, 0, min(n_planes, 512), context.temp_allocator)

	for &h in hulls {
		eff_min := h.aabb_min_first.xyz - pad
		eff_max := h.aabb_max_count.xyz + pad
		if eff_max.x < origin.x || eff_min.x > dom_max.x ||
		   eff_max.y < origin.y || eff_min.y > dom_max.y ||
		   eff_max.z < origin.z || eff_min.z > dom_max.z {
			continue
		}

		first_p := int(max(h.aabb_min_first.w + 0.5, f32(0)))
		cnt_p   := int(max(h.aabb_max_count.w + 0.5, f32(0)))
		use_planes := cnt_p > 0 && first_p >= 0 && first_p + cnt_p <= n_planes

		angled_first := len(angled_planes)
		if use_planes {
			mid := (eff_min + eff_max) * 0.5
			span_h := max(eff_max.x - eff_min.x, max(eff_max.y - eff_min.y, eff_max.z - eff_min.z))
			for pi in first_p ..< first_p + cnt_p {
				pl := planes[pi]
				if (abs(pl.y) + abs(pl.z)) * span_h <= 0.005 && abs(pl.x) > 0.999 {
					rhs := (pad - pl.w - pl.y * mid.y - pl.z * mid.z) / pl.x
					if pl.x > 0 {
						eff_max.x = min(eff_max.x, rhs)
					} else {
						eff_min.x = max(eff_min.x, rhs)
					}
				} else if (abs(pl.x) + abs(pl.z)) * span_h <= 0.005 && abs(pl.y) > 0.999 {
					rhs := (pad - pl.w - pl.x * mid.x - pl.z * mid.z) / pl.y
					if pl.y > 0 {
						eff_max.y = min(eff_max.y, rhs)
					} else {
						eff_min.y = max(eff_min.y, rhs)
					}
				} else if (abs(pl.x) + abs(pl.y)) * span_h <= 0.005 && abs(pl.z) > 0.999 {
					rhs := (pad - pl.w - pl.x * mid.x - pl.y * mid.y) / pl.z
					if pl.z > 0 {
						eff_max.z = min(eff_max.z, rhs)
					} else {
						eff_min.z = max(eff_min.z, rhs)
					}
				} else {
					append(&angled_planes, pl)
				}
			}
		}
		if eff_min.x > eff_max.x || eff_min.y > eff_max.y || eff_min.z > eff_max.z {
			resize(&angled_planes, angled_first)
			continue
		}

		bx0 := clamp(int(math.floor((eff_min.x - origin.x) * inv_bs)), 0, gfx.BRICKMAP_GX - 1)
		bx1 := clamp(int(math.floor((eff_max.x - origin.x) * inv_bs)), 0, gfx.BRICKMAP_GX - 1)
		by0 := clamp(int(math.floor((eff_min.y - origin.y) * inv_bs)), 0, gfx.BRICKMAP_GY - 1)
		by1 := clamp(int(math.floor((eff_max.y - origin.y) * inv_bs)), 0, gfx.BRICKMAP_GY - 1)
		bz0 := clamp(int(math.floor((eff_min.z - origin.z) * inv_bs)), 0, gfx.BRICKMAP_GZ - 1)
		bz1 := clamp(int(math.floor((eff_max.z - origin.z) * inv_bs)), 0, gfx.BRICKMAP_GZ - 1)
		if bx0 > bx1 || by0 > by1 || bz0 > bz1 {
			resize(&angled_planes, angled_first)
			continue
		}

		append(&dec_hulls, _BM_Decoded_Hull{
			bx0          = bx0, bx1 = bx1,
			by0          = by0, by1 = by1,
			bz0          = bz0, bz1 = bz1,
			eff_min      = eff_min,
			eff_max      = eff_max,
			angled_first = angled_first,
			angled_count = len(angled_planes) - angled_first,
			albedo       = h.albedo_rough,
			emissive     = h.emissive_pow,
		})
	}

	// Pre-decode overlapping cut spheres
	dec_cuts := make([dynamic]_BM_Decoded_Cut, 0, len(cuts), context.temp_allocator)
	for &cut in cuts {
		c := cut.xyz
		r := cut.w
		if r <= 0.01 do continue
		if c.x + r < origin.x || c.x - r > dom_max.x ||
		   c.y + r < origin.y || c.y - r > dom_max.y ||
		   c.z + r < origin.z || c.z - r > dom_max.z {
			continue
		}
		bx0 := clamp(int(math.floor((c.x - r - origin.x) * inv_bs)), 0, gfx.BRICKMAP_GX - 1)
		bx1 := clamp(int(math.floor((c.x + r - origin.x) * inv_bs)), 0, gfx.BRICKMAP_GX - 1)
		by0 := clamp(int(math.floor((c.y - r - origin.y) * inv_bs)), 0, gfx.BRICKMAP_GY - 1)
		by1 := clamp(int(math.floor((c.y + r - origin.y) * inv_bs)), 0, gfx.BRICKMAP_GY - 1)
		bz0 := clamp(int(math.floor((c.z - r - origin.z) * inv_bs)), 0, gfx.BRICKMAP_GZ - 1)
		bz1 := clamp(int(math.floor((c.z + r - origin.z) * inv_bs)), 0, gfx.BRICKMAP_GZ - 1)
		if bx0 > bx1 || by0 > by1 || bz0 > bz1 do continue
		append(&dec_cuts, _BM_Decoded_Cut{
			bx0 = bx0, bx1 = bx1,
			by0 = by0, by1 = by1,
			bz0 = bz0, bz1 = bz1,
			c   = c,
			r2  = r * r,
		})
	}

	bctx := _BM_Build_Ctx{
		origin        = origin,
		super_grid    = _world_bm.super_grid,
		brick_grid    = _world_bm.brick_grid,
		bricks        = _world_bm.bricks,
		obbs          = dec_obbs[:],
		hulls         = dec_hulls[:],
		angled_planes = angled_planes[:],
		cuts          = dec_cuts[:],
	}

	if (len(dec_obbs) + len(dec_hulls) > 0) && job_system_worker_count() > 1 {
		job_parallel_for(gfx.BRICKMAP_SUPER_Z, 1, _bm_rebuild_sz_worker, &bctx)
	} else {
		_bm_rebuild_sz_worker(0, gfx.BRICKMAP_SUPER_Z, &bctx)
	}

	_world_bm.brick_count        = min(int(bctx.brick_count), gfx.BRICKMAP_MAX_BRICKS)
	_world_bm.active_super_cells = bctx.active_super_cells
	_world_bm.last_obb_count     = len(obbs)
	_world_bm.last_hull_count    = len(hulls)
	_world_bm.last_cut_count     = len(cuts)
	_world_bm.rebuild_count     += 1
	_world_bm.cpu_build_ms       = time.duration_milliseconds(time.tick_since(t0))
	gfx.brickmap_upload(origin, _world_bm.super_grid, _world_bm.brick_grid, _world_bm.bricks[:_world_bm.brick_count])
}

@(private = "file")
_carve_cuts_internal :: proc(origin: [3]f32, cuts: []gfx.SDF_Cut_Sphere) {
	vx :: gfx.BRICKMAP_VOXEL_SIZE
	bs :: gfx.BRICKMAP_BRICK_SIZE
	inv_bs :: f32(1.0) / bs
	for &cut in cuts {
		c := cut.xyz
		r := cut.w
		if r <= 0.01 do continue
		r2 := r * r
		bx0 := clamp(int(math.floor((c.x - r - origin.x) * inv_bs)), 0, gfx.BRICKMAP_GX - 1)
		bx1 := clamp(int(math.floor((c.x + r - origin.x) * inv_bs)), 0, gfx.BRICKMAP_GX - 1)
		by0 := clamp(int(math.floor((c.y - r - origin.y) * inv_bs)), 0, gfx.BRICKMAP_GY - 1)
		by1 := clamp(int(math.floor((c.y + r - origin.y) * inv_bs)), 0, gfx.BRICKMAP_GY - 1)
		bz0 := clamp(int(math.floor((c.z - r - origin.z) * inv_bs)), 0, gfx.BRICKMAP_GZ - 1)
		bz1 := clamp(int(math.floor((c.z + r - origin.z) * inv_bs)), 0, gfx.BRICKMAP_GZ - 1)
		if bx0 > bx1 || by0 > by1 || bz0 > bz1 do continue

		for bz in bz0 ..= bz1 {
			wz_b := origin.z + f32(bz) * bs
			for by in by0 ..= by1 {
				wy_b := origin.y + f32(by) * bs
				for bx in bx0 ..= bx1 {
					cell_idx := (bz * gfx.BRICKMAP_GY + by) * gfx.BRICKMAP_GX + bx
					bi1 := _world_bm.brick_grid[cell_idx]
					if bi1 == 0 || int(bi1) > _world_bm.brick_count do continue
					g := &_world_bm.bricks[bi1 - 1]
					mask := u64(g.occ_lo) | (u64(g.occ_hi) << 32)
					wx_b := origin.x + f32(bx) * bs
					for vz in 0 ..< 4 {
						dz := wz_b + (f32(vz) + 0.5) * vx - c.z
						dz2 := dz * dz
						if dz2 > r2 do continue
						for vy in 0 ..< 4 {
							dy := wy_b + (f32(vy) + 0.5) * vx - c.y
							dyz2 := dz2 + dy * dy
							if dyz2 > r2 do continue
							row_bit := (vz << 4) | (vy << 2)
							for vx_i in 0 ..< 4 {
								dx := wx_b + (f32(vx_i) + 0.5) * vx - c.x
								if dyz2 + dx * dx <= r2 {
									mask &= ~(u64(1) << u64(row_bit | vx_i))
								}
							}
						}
					}
					g.occ_lo = u32(mask & 0xFFFFFFFF)
					g.occ_hi = u32(mask >> 32)
					if mask == 0 {
						_world_bm.brick_grid[cell_idx] = 0
						sx, sy, sz := bx >> 2, by >> 2, bz >> 2
						s_idx := (sz * gfx.BRICKMAP_SUPER_Y + sy) * gfx.BRICKMAP_SUPER_X + sx
						s_bit := u64(((bz & 3) << 4) | ((by & 3) << 2) | (bx & 3))
						_world_bm.super_grid[s_idx] &= ~(u64(1) << s_bit)
						if _world_bm.super_grid[s_idx] == 0 && _world_bm.active_super_cells > 0 {
							_world_bm.active_super_cells -= 1
						}
					}
				}
			}
		}
	}
}

// Incrementally carves new CSG cut spheres into the resident sparse brickmap without rebuilding hulls.
world_brickmap_carve_cuts :: proc(new_cuts: []gfx.SDF_Cut_Sphere) {
	if !_world_bm.has_origin || !_world_bm.allocated || len(new_cuts) == 0 do return
	t0 := time.tick_now()
	_carve_cuts_internal(_world_bm.origin, new_cuts)
	_world_bm.cpu_build_ms = time.duration_milliseconds(time.tick_since(t0))
	gfx.brickmap_upload(_world_bm.origin, _world_bm.super_grid, _world_bm.brick_grid, _world_bm.bricks[:_world_bm.brick_count])
}

world_brickmap_update :: proc(
	cam_pos: [3]f32,
	sun_dir, sun_col: [3]f32,
	has_sun: bool,
	ambient: f32,
	sky_col: [3]f32,
) -> (rebuilt: bool) {
	gfx.brickmap_set_lighting(sun_dir, sun_col, has_sun, ambient, sky_col)

	spans := [3]f32{
		f32(gfx.BRICKMAP_GX) * gfx.BRICKMAP_BRICK_SIZE, // 102.4m
		f32(gfx.BRICKMAP_GY) * gfx.BRICKMAP_BRICK_SIZE, // 51.2m
		f32(gfx.BRICKMAP_GZ) * gfx.BRICKMAP_BRICK_SIZE, // 102.4m
	}
	snap := gfx.BRICKMAP_SUPER_SIZE // 3.2m
	target_org := [3]f32{
		math.floor((cam_pos.x - spans[0] * 0.5) / snap) * snap,
		math.floor((cam_pos.y - spans[1] * 0.5) / snap) * snap,
		math.floor((cam_pos.z - spans[2] * 0.5) / snap) * snap,
	}

	// Lock per-axis origin permanently when static scene bounds fit inside the brickmap span,
	// or clamp to static scene bounds on oversized axes so flying outside never scrolls into void.
	if _world_sdf.has_static_bounds {
		for a in 0 ..< 3 {
			lo_snap := math.floor((_world_sdf.static_bmin[a] - gfx.BRICKMAP_BRICK_SIZE) / snap) * snap
			hi_snap := math.ceil((_world_sdf.static_bmax[a]  + gfx.BRICKMAP_BRICK_SIZE) / snap) * snap
			ext_snap := hi_snap - lo_snap
			if ext_snap <= spans[a] {
				total_cells := int(math.round(spans[a] / snap))
				used_cells  := int(math.round(ext_snap / snap))
				slack_cells := max((total_cells - used_cells) / 2, 0)
				target_org[a] = lo_snap - f32(slack_cells) * snap
			} else {
				target_org[a] = clamp(target_org[a], lo_snap, hi_snap - spans[a])
			}
		}
	}

	geom_changed := _world_bm.last_rebuild_gen != _world_sdf.rebuild_gen
	scroll_moved := false
	if _world_bm.has_origin {
		delta := target_org - _world_bm.origin
		scroll_moved = max(abs(delta.x), max(abs(delta.y), abs(delta.z))) >= 22.4 // 7 * 3.2m super-cells
	}

	if !_world_bm.has_origin || geom_changed || scroll_moved {
		if len(_world_sdf.obbs) + len(_world_sdf.hulls) > 0 {
			// Fast path: only carve incrementally when static geometry hash is unchanged AND cuts strictly grew.
			cuts_only_grew := _world_bm.has_origin && _world_bm.allocated && !scroll_moved &&
				_world_bm.last_geom_hash == _world_sdf.last_geom_hash &&
				len(_world_sdf.obbs) == _world_bm.last_obb_count &&
				len(_world_sdf.hulls) == _world_bm.last_hull_count &&
				len(_world_sdf.cuts) > _world_bm.last_cut_count &&
				_world_bm.last_cut_count >= 0
			if cuts_only_grew {
				world_brickmap_carve_cuts(_world_sdf.cuts[_world_bm.last_cut_count:])
				_world_bm.last_cut_count = len(_world_sdf.cuts)
			} else {
				world_brickmap_rebuild(target_org, _world_sdf.obbs[:], _world_sdf.hulls[:], _world_sdf.planes[:], _world_sdf.cuts[:])
				_world_bm.last_geom_hash = _world_sdf.last_geom_hash
			}
			_world_bm.last_rebuild_gen = _world_sdf.rebuild_gen
			if geom_changed {
				gfx.sdfgi_notify_world_changed()
			}
			return true
		}
	} else if _world_bm.brick_count > 0 && gfx.brickmap_needs_gpu_upload() {
		gfx.brickmap_upload(_world_bm.origin, _world_bm.super_grid, _world_bm.brick_grid, _world_bm.bricks[:_world_bm.brick_count])
		return true
	}
	return false
}

world_brickmap_stats :: proc() -> (bricks, super_cells: int, build_ms: f64) {
	return _world_bm.brick_count, _world_bm.active_super_cells, _world_bm.cpu_build_ms
}

world_brickmap_rebuild_count :: proc() -> u64 {
	return _world_bm.rebuild_count
}

world_brickmap_test_voxel_solid :: proc(world_p: [3]f32) -> bool {
	if !_world_bm.has_origin || !_world_bm.allocated do return false
	inv_vx :: f32(1.0) / gfx.BRICKMAP_VOXEL_SIZE
	ix := int(math.floor((world_p.x - _world_bm.origin.x) * inv_vx))
	iy := int(math.floor((world_p.y - _world_bm.origin.y) * inv_vx))
	iz := int(math.floor((world_p.z - _world_bm.origin.z) * inv_vx))
	if ix < 0 || ix >= gfx.BRICKMAP_GX * 4 ||
	   iy < 0 || iy >= gfx.BRICKMAP_GY * 4 ||
	   iz < 0 || iz >= gfx.BRICKMAP_GZ * 4 {
		return false
	}
	bx, by, bz := ix >> 2, iy >> 2, iz >> 2
	bi1 := _world_bm.brick_grid[(bz * gfx.BRICKMAP_GY + by) * gfx.BRICKMAP_GX + bx]
	if bi1 == 0 || int(bi1) > _world_bm.brick_count do return false
	g := _world_bm.bricks[bi1 - 1]
	bit := u32(((iz & 3) << 4) | ((iy & 3) << 2) | (ix & 3))
	if bit < 32 {
		return ((g.occ_lo >> bit) & 1) != 0
	}
	return ((g.occ_hi >> (bit - 32)) & 1) != 0
}
