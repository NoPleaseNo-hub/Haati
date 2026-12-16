package cad_csg

// CSGVolume brush evaluation, texgen, hull welding, rebuild, dirty-AABB incremental rebuild, plane clipping & static mesh bake.

import "base:runtime"
import "core:math"
import "core:math/linalg"
import "core:strings"
import engine "haati:engine"
import gfx "haati:engine/gfx"
import physics3d "haati:packages/physics3d"
import sdf "haati:packages/physics_sdf"

// Propagates a `CSG_Brush`'s RealtimeCSG `TexGen` surface parameters (`uv_offset`, `uv_rot_deg`, `uv_lock_brush`)
// onto every half-space plane of `hull`.
@(private = "file")
_apply_brush_texgen_to_hull :: #force_inline proc(hull: ^CSG_Convex, b: CSG_Brush) {
	if hull == nil do return
	for &p in hull.planes {
		p.uv_offset     = b.uv_offset
		p.uv_rot_deg    = b.uv_rot_deg
		p.uv_lock_brush = b.uv_lock_brush
	}
}

// When a Mesh GameObject (e.g. `PhysCube`) is converted into a `CSGVolume` or `Faker CSG`,
// any legacy primitive `BoxCollider`, `SphereCollider`, `CapsuleCollider`, or `Rigidbody`
// on the same entity must be retired so physics ONLY collides with the exact CSG convex hulls
// (and does not draw or collide with an uncut phantom BoxCollider!).
csg_retire_legacy_primitive_colliders :: proc(owner: engine.Transform_Handle, vol: ^CSGVolume) {
	if owner == {} || vol == nil || !vol.enabled || (vol.kind == .Ghoul_Bone) do return
	w := engine.ctx_world()
	if w == nil || !engine.pool_valid(&w.transforms, engine.Handle(owner)) do return

	if _, rb := engine.transform_get_comp(owner, physics3d.Rigidbody); rb != nil {
		if rb.enabled && !rb.is_kinematic {
			vol.flags += {.Dynamic_Rigidbody}
		}
		engine.transform_destroy_comp(owner, physics3d.Rigidbody)
	}
	if _, bc := engine.transform_get_comp(owner, physics3d.BoxCollider); bc != nil {
		engine.transform_destroy_comp(owner, physics3d.BoxCollider)
	}
	if _, sc := engine.transform_get_comp(owner, physics3d.SphereCollider); sc != nil {
		engine.transform_destroy_comp(owner, physics3d.SphereCollider)
	}
	if _, cc := engine.transform_get_comp(owner, physics3d.CapsuleCollider); cc != nil {
		engine.transform_destroy_comp(owner, physics3d.CapsuleCollider)
	}
}

@(private = "file")
_CSG_Add_Entry :: struct {
	brush_idx:    int,
	destructible: bool,
	hulls:        [dynamic]CSG_Convex,
}

// Welds incoming `.Add` hulls onto existing `.Add` entries via `(A \ B) U B` so overlapping
// additive brushes never leave internal interpenetrating faces or duplicate colliders.
@(private = "file")
_csg_weld_add_hulls :: proc(entries: ^[dynamic]_CSG_Add_Entry, new_hulls: []CSG_Convex, alloc := context.allocator) {
	if len(entries^) == 0 || len(new_hulls) == 0 do return
	for &nh in new_hulls {
		for &e in entries^ {
			convex_list_subtract(&e.hulls, nh, alloc, allow_vaporize = false)
		}
	}
}

@(private = "package")
_csg_gather_neighbor_hulls :: proc(vol: ^CSGVolume, c_key: [3]i32, ch: ^CSG_Chunk, out: ^[dynamic]CSG_Convex) {
	clear(out)
	if vol == nil || ch == nil || len(vol.chunks) <= 1 do return
	for n_key, n_ch in vol.chunks {
		if n_key == c_key || n_ch == nil do continue
		if !aabb_overlaps(ch.aabb_min, ch.aabb_max, n_ch.aabb_min, n_ch.aabb_max, 0.05) do continue
		for nh in n_ch.destructible_hulls {
			if aabb_overlaps(ch.aabb_min, ch.aabb_max, nh.aabb_min, nh.aabb_max, 0.05) {
				append(out, nh)
			}
		}
		for nh in n_ch.indestructible_hulls {
			if aabb_overlaps(ch.aabb_min, ch.aabb_max, nh.aabb_min, nh.aabb_max, 0.05) {
				append(out, nh)
			}
		}
	}
}

@(private = "package")
_csg_vol_has_custom_material :: proc(vol: ^CSGVolume) -> bool {
	if vol == nil do return false
	if !engine.asset_guid_is_empty(vol.custom_material_guid) do return true
	if (vol.kind == .Faker_Mesh) && !engine.asset_guid_is_empty(csg_faker_material_guid(vol)) do return true
	if w := engine.ctx_world(); w != nil && vol.owner != {} && engine.pool_valid(&w.transforms, engine.Handle(vol.owner)) {
		if _, mr := engine.transform_get_comp(vol.owner, engine.MeshRenderer); mr != nil && len(mr.materials) > 0 {
			for mg in mr.materials {
				if !engine.asset_guid_is_empty(mg) do return true
			}
		}
	}
	return false
}

// Rebuilds the `CSGVolume` from its authored `brushes` array (and any detached `runtime_hulls`)
// into 8m^3 spatial chunks, subdividing oversized brushes along chunk boundaries so even huge
// single-volume CSG worlds stay fast and crash-free, updates SOA `brush_aabbs`, re-applies
// recorded blast craters per-chunk if `preserve_craters_on_rebuild` is enabled, triangulates all
// chunks, and marks the GPU mesh ready.
@(private = "package")
_csg_mark_world_sdf_dirty :: #force_inline proc() {
	if gfx.device() != nil {
		engine.world_sdf_mark_dirty_debounced(12)
	} else {
		engine.world_sdf_mark_dirty()
	}
}

@(private = "file")
_csg_clean_min_extent :: proc(vol: ^CSGVolume) -> (clean_min_extent: f32, rt_min_extent: f32) {
	clean_min_extent = f32(0.004)
	rt_min_extent    = clean_min_extent
	if vol != nil && vol.kind == .Ghoul_Bone && vol.owner != {} {
		if w_rt := engine.ctx_world(); w_rt != nil && engine.pool_valid(&w_rt.transforms, engine.Handle(vol.owner)) {
			btw := engine.transform_world(vol.owner)
			bs := max(max(abs(btw.scale.x), abs(btw.scale.y)), abs(btw.scale.z))
			if bs > 1e-4 {
				rt_min_extent = f32(0.004) / bs
				clean_min_extent = rt_min_extent
			}
		}
	}
	return
}

@(private = "file")
_csg_make_recorded_blast_cutter :: proc(
	rb:      CSG_Recorded_Blast,
	rb_rot:  quaternion128,
	rb_half: [3]f32,
	rb_q:    u8,
	rb_jag:  f32,
	rb_col:  [4]u8,
	rb_slot: u8,
	alloc:   runtime.Allocator,
) -> (CSG_Convex, bool) {
	if rb.shape == .Sphere && rb_q == 128 &&
	   abs(rb_half.x - rb_half.y) < 1e-3 && abs(rb_half.x - rb_half.z) < 1e-3 &&
	   rb_jag > 0.001 {
		return csg_make_blast_convex(rb.local_pos, rb_half.x, rb.seed, rb_jag, rb_col, alloc, rb_slot)
	}
	return csg_make_stamp_convex(rb.shape, rb.local_pos, rb_rot, rb_half, rb_q, rb.seed, rb_jag, rb_col, alloc, rb_slot)
}

@(private = "file")
_append_runtime_hull_entries :: proc(
	vol:          ^CSGVolume,
	entries:      ^[dynamic]_CSG_Add_Entry,
	chunk_size:   f32,
	min_extent:   f32,
	use_region:   bool,
	region_min:   [3]f32,
	region_max:   [3]f32,
	alloc:        runtime.Allocator,
) {
	if vol == nil || len(vol.runtime_hulls) == 0 do return
	rt_dest := make([dynamic]CSG_Convex, 0, len(vol.runtime_hulls), alloc)
	rt_ind  := make([dynamic]CSG_Convex, 0, 4, alloc)
	for rh in vol.runtime_hulls {
		if len(rh.planes) < 4 do continue
		if use_region && !aabb_overlaps(rh.aabb_min, rh.aabb_max, region_min, region_max, 0.05) do continue
		cloned := convex_clone(rh, alloc)
		if convex_rebuild_bounds_and_prune(&cloned, false, min_extent = min_extent) {
			if rh.indestructible {
				append(&rt_ind, cloned)
			} else {
				append(&rt_dest, cloned)
			}
		} else {
			convex_destroy(&cloned)
		}
	}
	if len(rt_dest) > 0 {
		csg_subdivide_hulls_by_grid(&rt_dest, chunk_size, alloc)
		append(entries, _CSG_Add_Entry{
			brush_idx    = -1,
			destructible = true,
			hulls        = rt_dest,
		})
	} else {
		delete(rt_dest)
	}
	if len(rt_ind) > 0 {
		csg_subdivide_hulls_by_grid(&rt_ind, chunk_size, alloc)
		append(entries, _CSG_Add_Entry{
			brush_idx    = -1,
			destructible = false,
			hulls        = rt_ind,
		})
	} else {
		delete(rt_ind)
	}
}

csg_volume_rebuild :: proc(vol: ^CSGVolume) {
	csg_volume_rebuild_impl(vol, false)
}

csg_volume_rebuild_hulls_only :: proc(vol: ^CSGVolume) {
	csg_volume_rebuild_impl(vol, true)
}

csg_volume_rebuild_impl :: proc(vol: ^CSGVolume, skip_triangulate: bool, keep_faker_visual_cache := false, preserve_ram_state := false) {
	_ = preserve_ram_state
	if vol == nil do return
	_csg_invalidate_async_jobs(vol)
	_ensure_volume_guids(vol)

	prev_alloc := context.allocator
	alloc := runtime.default_allocator()
	context.allocator = alloc
	defer context.allocator = prev_alloc

	csg_volume_free_runtime(vol, clear_recorded_blasts = false, keep_faker_visual_cache = keep_faker_visual_cache)
	_csg_has_unsynced_volumes = true
	if vol.chunk_size < 2.0 {
		vol.chunk_size = CSG_DEFAULT_CHUNK_SIZE
	}

	vol.chunks = make(map[[3]i32]^CSG_Chunk, alloc)
	vol.brush_aabbs = make([dynamic][2][3]f32, len(vol.brushes), alloc)

	// 1. Build convex hulls for all additive brushes and subtract all subsequent subtractive brushes
	entries := make([dynamic]_CSG_Add_Entry, 0, len(vol.brushes) + 1, context.temp_allocator)
	defer {
		for &e in entries {
			for &h in e.hulls do convex_destroy(&h)
			delete(e.hulls)
		}
	}

	// Include any pre-carved / baked `runtime_hulls` (from Mesh->CSG, Bake CSG, or detached/split pieces!)
	clean_min_extent, rt_min_extent := _csg_clean_min_extent(vol)
	_append_runtime_hull_entries(vol, &entries, vol.chunk_size, rt_min_extent, false, {}, {}, alloc)

	for &b, idx in vol.brushes {
		if b.id == 0 {
			if vol.next_brush_id == 0 do vol.next_brush_id = 1
			b.id = vol.next_brush_id
			vol.next_brush_id += 1
		}
		if b.uv_scale <= 0.001 do b.uv_scale = 0.5
		if b.color.a == 0 do b.color = {210, 216, 224, 255}

		mat_slot: u8 = 0 if b.op == .Add else 1

		// 2D Polyline / Catmull-Rom Spline Extrusion Brush (`Brush_Primitive.Profile_2D`)
		if b.primitive == .Profile_2D && len(b.profile_points) >= 3 {
			prof_hulls := make([dynamic]CSG_Convex, 0, 8, alloc)
			p_min, p_max, p_ok := csg_extrude_profile_2d_hulls(
				b.profile_points[:],
				b.center,
				b.plane_u,
				b.plane_v,
				b.plane_normal,
				b.extrude_height,
				b.color,
				b.uv_scale,
				mat_slot,
				b.anchored,
				b.id,
				&prof_hulls,
				alloc,
			)
			if !p_ok || len(prof_hulls) == 0 {
				delete(prof_hulls)
				vol.brush_aabbs[idx] = {b.center - {0.5, 0.5, 0.5}, b.center + {0.5, 0.5, 0.5}}
				continue
			}
			for &ph in prof_hulls do _apply_brush_texgen_to_hull(&ph, b)
			vol.brush_aabbs[idx] = {p_min, p_max}
			if b.op == .Add {
				csg_subdivide_hulls_by_grid(&prof_hulls, vol.chunk_size, alloc)
				_csg_weld_add_hulls(&entries, prof_hulls[:], alloc)
				append(&entries, _CSG_Add_Entry{
					brush_idx    = idx,
					destructible = b.destructible,
					hulls        = prof_hulls,
				})
			} else {
				for &ch_hull in prof_hulls {
					for &e in entries {
						convex_list_subtract(&e.hulls, ch_hull, alloc, allow_vaporize = false)
					}
					convex_destroy(&ch_hull)
				}
				delete(prof_hulls)
			}
			continue
		}

		hull, ok := csg_make_primitive_convex(
			b.primitive,
			b.center,
			b.size,
			b.yaw_deg,
			b.color,
			b.uv_scale,
			mat_slot,
			b.anchored,
			b.id,
			alloc,
		)
		if !ok {
			vol.brush_aabbs[idx] = {b.center - b.size * 0.5, b.center + b.size * 0.5}
			continue
		}
		_apply_brush_texgen_to_hull(&hull, b)
		// Record exact world/local AABB in contiguous SOA array
		vol.brush_aabbs[idx] = {hull.aabb_min, hull.aabb_max}

		if b.op == .Add {
			h_list := make([dynamic]CSG_Convex, 1, alloc)
			h_list[0] = hull
			// Partition oversized brushes along 8m spatial chunk grid boundaries!
			csg_subdivide_hulls_by_grid(&h_list, vol.chunk_size, alloc)
			_csg_weld_add_hulls(&entries, h_list[:], alloc)
			append(&entries, _CSG_Add_Entry{
				brush_idx    = idx,
				destructible = b.destructible,
				hulls        = h_list,
			})
		} else {
			// Subtract from all preceding additive brushes whose AABB overlaps (mark cut faces with `mat_slot = 1`)
			for &p in hull.planes do p.mat_slot = 1
			for &e in entries {
				convex_list_subtract(&e.hulls, hull, alloc, allow_vaporize = false)
			}
			convex_destroy(&hull)
		}
	}

	// 2. Assign each surviving convex polyhedron to its 8m x 8m x 8m spatial chunk based on its centroid
	inv_chunk := 1.0 / vol.chunk_size
	for &e in entries {
		for &h in e.hulls {
			coord := [3]i32{
				i32(math.floor((h.centroid.x + 1e-4) * inv_chunk)),
				i32(math.floor((h.centroid.y + 1e-4) * inv_chunk)),
				i32(math.floor((h.centroid.z + 1e-4) * inv_chunk)),
			}
			ch, exists := vol.chunks[coord]
			if !exists {
				ch = new(CSG_Chunk, alloc)
				ch.coord = coord
				ch.aabb_min = h.aabb_min
				ch.aabb_max = h.aabb_max
				ch.destructible_hulls = make([dynamic]CSG_Convex, 0, 8, alloc)
				ch.indestructible_hulls = make([dynamic]CSG_Convex, 0, 4, alloc)
				ch.verts = make([dynamic]gfx.Vertex, 0, 64, alloc)
				ch.indices = make([dynamic]u32, 0, 128, alloc)
				ch.submeshes = make([dynamic]engine.Mesh_Submesh, 0, 2, alloc)
				ch.chunk_mesh_guid = make_chunk_procedural_guid(vol.owner, coord)
				ch.dirty_physics = true
				ch.dirty_gpu = true
				vol.chunks[coord] = ch
				_csg_has_unsynced_volumes = true
			} else {
				ch.aabb_min.x = min(ch.aabb_min.x, h.aabb_min.x)
				ch.aabb_min.y = min(ch.aabb_min.y, h.aabb_min.y)
				ch.aabb_min.z = min(ch.aabb_min.z, h.aabb_min.z)
				ch.aabb_max.x = max(ch.aabb_max.x, h.aabb_max.x)
				ch.aabb_max.y = max(ch.aabb_max.y, h.aabb_max.y)
				ch.aabb_max.z = max(ch.aabb_max.z, h.aabb_max.z)
			}

			// Transfer ownership of `h` into chunk
			if e.destructible {
				h.indestructible = false
				append(&ch.destructible_hulls, h)
			} else {
				h.indestructible = true
				append(&ch.indestructible_hulls, h)
			}
			h.planes = nil
		}
		clear(&e.hulls)
	}

	// 2b. If `preserve_craters_on_rebuild` is enabled, re-apply recorded Red Faction blast craters
	// only to the specific spatial chunks whose AABB overlaps each blast; otherwise clear transient test blasts
	// and restore all CSG-bound detail instances & glass panes to their pristine `.scene` recipe state in RAM!
	if ((.Preserve_Craters in vol.flags) || vol.kind == .Ghoul_Bone) && len(vol.recorded_blasts) > 0 {
		scorch := [4]u8{255, 255, 255, 255} if !engine.asset_guid_is_empty(vol.faker_cut_material_guid) else [4]u8{88, 80, 74, 255}
		use_vox := (vol.destruction_backend == .Lazy_Voxel_SDF && (vol.kind != .Ghoul_Bone))
		use_faker64 := use_vox && _faker_mesh_eligible(vol)
		for rb in vol.recorded_blasts {
			rb_half := rb.local_half if (rb.has_stamp && (rb.local_half.x > 1e-4 || rb.local_half.y > 1e-4 || rb.local_half.z > 1e-4)) else [3]f32{rb.radius, rb.radius, rb.radius}
			rb_rot  := engine.quat_to_native(rb.local_rot) if (rb.has_stamp && linalg.length2(rb.local_rot) > 1e-4) else quaternion128(1)
			rb_jag  := rb.jaggedness if rb.has_stamp else csg_settings.blast_jaggedness
			rb_q    := rb.quality if rb.quality > 0 else u8(128)
			rb_r    := linalg.length(rb_half)
			b_min   := rb.local_pos - [3]f32{rb_r, rb_r, rb_r}
			b_max   := rb.local_pos + [3]f32{rb_r, rb_r, rb_r}
			rb_col  := rb.color if rb.color.a > 0 else scorch
			rb_slot := rb.mat_slot if rb.mat_slot > 0 else 1
			if use_faker64 {
				_ = _apply_faker_cut64_stamp(vol, rb.shape, rb.local_pos, rb_rot, rb_half, rb_q, rb.seed, rb_jag, rb_col, rb_slot, alloc)
			} else if use_vox {
				blast_margin := max(0.25, vol.chunk_size / f32(CSG64_RES - 4) * 2.0)
				nbr_hulls := make([dynamic]CSG_Convex, 0, 16, context.temp_allocator)
				white_vcol_r := _csg_vol_has_custom_material(vol)
				for c_key, ch in vol.chunks {
					if len(ch.destructible_hulls) == 0 && ch.voxel_grid64 == nil do continue
					if !aabb_overlaps(ch.aabb_min, ch.aabb_max, b_min, b_max, blast_margin) do continue
					if ch.voxel_grid64 == nil {
						_csg_gather_neighbor_hulls(vol, c_key, ch, &nbr_hulls)
						ch.voxel_grid64 = csg_voxel64_init_fcsg_from_hulls(ch.destructible_hulls[:], ch.aabb_min, ch.aabb_max, alloc, nbr_hulls[:], white_vcol_r)
					}
					_ = csg_voxel64_carve_stamp(ch.voxel_grid64, rb.shape, rb.local_pos, rb_rot, rb_half, rb_q, rb.seed, rb_jag, rb_col, rb_slot)
				}
			} else {
				cutter, c_ok := _csg_make_recorded_blast_cutter(rb, rb_rot, rb_half, rb_q, rb_jag, rb_col, rb_slot, context.temp_allocator)
				if c_ok {
					allow_vap := (vol.kind != .Ghoul_Bone)
					for _, ch in vol.chunks {
						if len(ch.destructible_hulls) == 0 do continue
						if !aabb_overlaps(ch.aabb_min, ch.aabb_max, b_min, b_max, 0.25) do continue
						convex_list_subtract(&ch.destructible_hulls, cutter, alloc, allow_vaporize = allow_vap, min_extent = clean_min_extent)
					}
				}
			}
		}
		need_coarse_vox := (.Dynamic_Rigidbody in vol.flags)
		if !need_coarse_vox && vol.owner != {} {
			tw_v := engine.transform_world(vol.owner)
			if abs(tw_v.scale.x - 1.0) >= 1e-3 || abs(tw_v.scale.y - 1.0) >= 1e-3 || abs(tw_v.scale.z - 1.0) >= 1e-3 {
				need_coarse_vox = true
			}
		}
		if use_vox && !use_faker64 {
			for _, ch in vol.chunks {
				if ch != nil && ch.voxel_grid64 != nil && ch.voxel_grid64.has_cuts {
					ch.coarse_hulls_dirty = true
					if need_coarse_vox {
						_csg_ensure_chunk_coarse_hulls(ch, alloc)
					}
				}
			}
		}
	} else {
		if (.Preserve_Craters not_in vol.flags) && vol.recorded_blasts != nil {
			clear(&vol.recorded_blasts)
		}
	}

	// 3. Smart-clean & triangulate each spatial chunk,
	//    passing touching hulls from neighboring chunks as `extra_sibling_hulls` so inter-chunk seam faces are 100% clipped!
	sun_vec := [3]f32{0, 0, 0}
	white_vcol := _csg_vol_has_custom_material(vol)
	csg_set_rflag(vol, .Last_Custom_Mat_White, white_vcol)
	for _, ch in vol.chunks {
		if ch.voxel_grid64 == nil && len(ch.destructible_hulls) > 0 {
			_ = csg_clean_and_simplify_hulls(&ch.destructible_hulls, alloc, clean_min_extent)
		}
		if len(ch.indestructible_hulls) > 0 {
			_ = csg_clean_and_simplify_hulls(&ch.indestructible_hulls, alloc, clean_min_extent)
		}
	}

	has_deform := ((.Soft_Deform in vol.flags) && len(vol.soft_deform_stamps) > 0) || (.Deform_Debug_Heatmap in vol.runtime_flags)
	skip_outer_mesh := (vol.kind == .Faker_Mesh) && (.Faker_Hide_Outer_Shell in vol.flags) &&
	                   !engine.asset_guid_is_empty(csg_faker_mesh_guid(vol)) && !has_deform

	eff_skip_tri := skip_triangulate || (vol.volume_role != .Solid_Rendered)
	combined_hulls := make([dynamic]CSG_Convex, 0, 32, context.temp_allocator)
	neighbor_hulls := make([dynamic]CSG_Convex, 0, 32, context.temp_allocator)
	for c_key, ch in vol.chunks {
		if ch.voxel_grid64 != nil && ch.voxel_grid64.has_cuts {
			if !eff_skip_tri {
				csg_voxel64_triangulate_fcsg_chunk(ch.voxel_grid64, ch.indestructible_hulls[:], &ch.verts, &ch.indices, &ch.submeshes, sun_vec, white_vcol)
				ch.dirty_gpu = true
			}
			ch.dirty_physics = true
			continue
		}
		if skip_outer_mesh || eff_skip_tri {
			clear(&ch.verts)
			clear(&ch.indices)
			clear(&ch.submeshes)
			c_min := [3]f32{ 1e30,  1e30,  1e30}
			c_max := [3]f32{-1e30, -1e30, -1e30}
			has_any_h := false
			for &h in ch.destructible_hulls {
				c_min = linalg.min(c_min, h.aabb_min)
				c_max = linalg.max(c_max, h.aabb_max)
				has_any_h = true
			}
			for &h in ch.indestructible_hulls {
				c_min = linalg.min(c_min, h.aabb_min)
				c_max = linalg.max(c_max, h.aabb_max)
				has_any_h = true
			}
			if has_any_h {
				ch.aabb_min = c_min
				ch.aabb_max = c_max
			} else {
				ch.aabb_min = {}
				ch.aabb_max = {}
			}
			ch.dirty_physics = true
			ch.dirty_gpu = false
			continue
		}
		clear(&combined_hulls)
		append(&combined_hulls, ..ch.destructible_hulls[:])
		append(&combined_hulls, ..ch.indestructible_hulls[:])
		_csg_gather_neighbor_hulls(vol, c_key, ch, &neighbor_hulls)
		csg_triangulate_hulls(combined_hulls[:], &ch.verts, &ch.indices, &ch.submeshes, sun_vec, neighbor_hulls[:], white_vcol)
		ch.dirty_physics = true
		ch.dirty_gpu = true
	}

	// 4. Mark compiled first, refresh O(1) cached local AABB, and repack into the volume's GPU mesh
	vol.runtime_flags += {.Compiled}
	vol.runtime_flags -= {.Has_Cached_Local_AABB}
	_, _, _ = csg_volume_local_aabb(vol)
	if !eff_skip_tri {
		csg_volume_repack_gpu_mesh(vol)
	}
	if (.Dynamic_Rigidbody not_in vol.flags) && vol.volume_role == .Solid_Rendered {
		_csg_mark_world_sdf_dirty()
	}
}

// Updates and synchronizes SDF physics colliders from the CURRENT chunk geometry
// (including any blasted craters!) WITHOUT rebuilding or resetting destroyed meshes!
csg_volume_sync_colliders_only :: proc(vol: ^CSGVolume) {
	if vol == nil || (.Faker_Hold_Physics in vol.runtime_flags) do return
	if (.Compiled not_in vol.runtime_flags) {
		csg_volume_rebuild(vol)
	}
	if w := engine.ctx_world(); w != nil && physics3d._state.world_ready {
		_csg_sync_volume_world_epoch(vol, w)
	}
	faker_synced := false
	if physics3d._state.world_ready && (.Dynamic_Rigidbody not_in vol.flags) {
		faker_synced = _sync_analytic_prims_physics_body(vol, false)
		if !faker_synced {
			faker_synced = _sync_faker_mesh_physics_body(vol, false)
		}
	}
	if !faker_synced && (.Dynamic_Rigidbody not_in vol.flags) {
		_csg_remove_sdf_body(&vol.faker_static_body)
	}
	for _, ch in vol.chunks {
		if faker_synced {
			if physics3d.is_body_valid(ch.static_body) {
				_csg_remove_sdf_body(&ch.static_body)
			}
			ch.dirty_physics = false
		} else {
			ch.dirty_physics = true
			if physics3d._state.world_ready && (.Dynamic_Rigidbody not_in vol.flags) {
				_sync_chunk_physics_body(vol, ch)
			}
		}
	}
	if physics3d._state.world_ready && (.Dynamic_Rigidbody in vol.flags) {
		_sync_volume_dynamic_body(vol, true)
	}
	if w := engine.ctx_world(); w != nil && vol.owner != {} && engine.pool_valid(&w.transforms, engine.Handle(vol.owner)) {
		tw := engine.transform_world(vol.owner)
		vol.last_physics_pos   = tw.position
		vol.last_physics_rot   = tw.rotation
		vol.last_physics_scale = tw.scale
		vol.runtime_flags += {.Has_Physics_Sync}
	}
}

// Explicitly clears all recorded Red Faction blast craters, popped detail instances, and shattered glass cells
// in RAM and restores the volume to its pristine `.scene` CAD recipe!
csg_volume_reset_craters :: proc(vol: ^CSGVolume) {
	if vol == nil do return
	_csg_invalidate_async_jobs(vol)
	if vol.recorded_blasts != nil {
		clear(&vol.recorded_blasts)
	}
	csg_volume_reset_soft_deform(vol)
	csg_volume_rebuild(vol)
	csg_volume_sync_colliders_only(vol)
	if s := engine.sm_scene_get_active(); s != nil do s.dirty = true
}

// Removes a single recorded Red Faction blast crater by index (`blast_idx`) and rebuilds the volume.
csg_volume_remove_recorded_blast :: proc(vol: ^CSGVolume, blast_idx: int) {
	if vol == nil || blast_idx < 0 || blast_idx >= len(vol.recorded_blasts) do return
	ordered_remove(&vol.recorded_blasts, blast_idx)
	csg_volume_rebuild(vol)
	csg_volume_sync_colliders_only(vol)
	if s := engine.sm_scene_get_active(); s != nil do s.dirty = true
}

// Bakes all authored brushes, boolean subtractions, extrusions/intrusions, and recorded blast craters
// of `vol` into clean, self-contained `vol.runtime_hulls` (persisted in `.scene` for Scene Composition!).
// The baked `CSGVolume` remains 100% destructible at runtime and loads without re-running boolean history!
csg_volume_bake_changes :: proc(vol: ^CSGVolume) -> int {
	if vol == nil do return 0
	if (.Compiled not_in vol.runtime_flags) {
		csg_volume_rebuild(vol)
	}
	// Never silently wipe carved `.Faker_Mesh` cuts + `recorded_blasts` (`.Faker_Mesh` replays
	// recorded blasts into `faker_cut_grid64` and its clipped shell cannot be represented as raw brush hulls).
	if fk := csg_faker(vol); vol.kind == .Faker_Mesh && fk != nil && fk.cut_grid64 != nil && fk.cut_grid64.has_cuts {
		return 0
	}

	prev_alloc := context.allocator
	alloc := runtime.default_allocator()
	context.allocator = alloc
	defer context.allocator = prev_alloc

	baked_dest := make([dynamic]CSG_Convex, 0, 32, alloc)
	baked_ind  := make([dynamic]CSG_Convex, 0, 8, alloc)
	for _, ch in vol.chunks {
		if ch == nil do continue
		if ch.voxel_grid64 != nil && ch.voxel_grid64.has_cuts {
			// Default `.Lazy_Voxel_SDF` backend carves `ch.voxel_grid64` while leaving `ch.destructible_hulls`
			// uncarved on static volumes — extract carved coarse hulls before baking!
			carved := make([dynamic]CSG_Convex, 0, 16, alloc)
			csg_voxel64_build_coarse_hulls(ch.voxel_grid64, &carved, alloc)
			for h in carved {
				if len(h.planes) >= 4 {
					append(&baked_dest, h)
				} else {
					hh := h
					convex_destroy(&hh)
				}
			}
			delete(carved)
		} else {
			for h in ch.destructible_hulls {
				if len(h.planes) >= 4 {
					dc := convex_clone(h, alloc)
					dc.indestructible = false
					append(&baked_dest, dc)
				}
			}
		}
		for h in ch.indestructible_hulls {
			if len(h.planes) >= 4 {
				ic := convex_clone(h, alloc)
				ic.indestructible = true
				append(&baked_ind, ic)
			}
		}
	}
	if len(baked_dest) == 0 && len(baked_ind) == 0 {
		delete(baked_dest)
		delete(baked_ind)
		return 0
	}
	bake_min_ext, _ := _csg_clean_min_extent(vol)
	if len(baked_dest) > 1 {
		_ = csg_clean_and_simplify_hulls(&baked_dest, alloc, bake_min_ext)
	}
	if len(baked_ind) > 1 {
		_ = csg_clean_and_simplify_hulls(&baked_ind, alloc, bake_min_ext)
		for &ih in baked_ind do ih.indestructible = true
	}
	baked := baked_dest
	for ih in baked_ind do append(&baked, ih)
	delete(baked_ind)

	// Replace `runtime_hulls` with the baked convex polyhedra and clear the construction history
	if vol.runtime_hulls != nil {
		for &rh in vol.runtime_hulls do convex_destroy(&rh)
		delete(vol.runtime_hulls)
	}
	vol.runtime_hulls = baked

	csg_volume_clear_brushes(vol)
	if vol.recorded_blasts != nil {
		clear(&vol.recorded_blasts)
	}

	csg_volume_rebuild(vol)
	csg_volume_sync_colliders_only(vol)
	if s := engine.sm_scene_get_active(); s != nil do s.dirty = true
	return len(vol.runtime_hulls)
}

// Registers `mat_guid` in `vol.cut_material_palette` (slots `1..7`) and returns the `mat_slot` (`1..7`)
// so each cut or blast crater retains its own independent Fill Texture without overwriting earlier cuts!
csg_volume_register_cut_material :: proc(vol: ^CSGVolume, mat_guid: engine.Asset_GUID) -> u8 {
	if vol == nil do return 1
	eff_guid := mat_guid
	if engine.asset_guid_is_empty(eff_guid) {
		outer_mat := vol.custom_material_guid
		if engine.asset_guid_is_empty(outer_mat) {
			w := engine.ctx_world()
			if w != nil && vol.owner != {} && engine.pool_valid(&w.transforms, engine.Handle(vol.owner)) {
				if _, mr := engine.transform_get_comp(vol.owner, engine.MeshRenderer); mr != nil && len(mr.materials) > 0 {
					outer_mat = mr.materials[0]
				}
			}
		}
		eff_guid = outer_mat
		if engine.asset_guid_is_empty(eff_guid) do return 1
	}
	for existing, idx in vol.cut_material_palette {
		if existing == eff_guid {
			return u8(clamp(idx + 1, 1, 7))
		}
	}
	prev_a := context.allocator
	context.allocator = runtime.default_allocator()
	defer context.allocator = prev_a
	if vol.cut_material_palette == nil {
		vol.cut_material_palette = make([dynamic]engine.Asset_GUID, 0, 8)
	}
	if len(vol.cut_material_palette) < 7 {
		append(&vol.cut_material_palette, eff_guid)
		return u8(len(vol.cut_material_palette))
	}
	vol.cut_material_palette[6] = eff_guid
	return 7
}

// SabreCSG / RealtimeCSG 2-Point Clip Plane Slicer for a `CSGVolume`:
// Consolidates authored brushes into `vol.runtime_hulls` (if not already baked) and slices all
// straddling hulls along `(local_normal, local_dist)` using `mode` (`Split_Both`, `Keep_Back`, or `Keep_Front`).
// When `mode == .Split_Both` in an active scene and both halves are non-empty, detaches the `+N` front half
// into a second standalone `CSGVolume` GameObject (`<Name>_SplitHalf`) with its own centered Transform & SDF collider!
csg_volume_clip_by_plane :: proc(
	vol:                   ^CSGVolume,
	local_normal:          [3]f32,
	local_dist:            f32,
	mode:                  CSG_Clip_Mode,
	split_gap:             f32 = 0.0,
	cut_material_override: engine.Asset_GUID = {},
	cut_albedo_override:   [4]u8 = {0, 0, 0, 0},
	out_spawned:           ^[dynamic]engine.Transform_Handle = nil,
) -> (sliced_count: int) {
	if vol == nil || vol.volume_role != .Solid_Rendered do return 0
	if !engine.asset_guid_is_empty(cut_material_override) && engine.asset_guid_is_empty(vol.faker_cut_material_guid) {
		vol.faker_cut_material_guid = cut_material_override
	}
	cap_slot := csg_volume_register_cut_material(vol, cut_material_override)
	cap_col  := cut_albedo_override
	if cap_col.a == 0 && !engine.asset_guid_is_empty(cut_material_override) {
		cap_col = {255, 255, 255, 255}
	}
	_flush_in_flight_worker_blasts()
	if (.Compiled not_in vol.runtime_flags) {
		csg_volume_rebuild(vol)
	}

	// O(1) Fast Plane-vs-AABB Reject: if the cutting plane does not actually clip or straddle `vol`,
	// exit immediately in O(1) without baking, cloning, or rebuilding anything!
	if lo, hi, aok := csg_volume_local_aabb(vol); aok {
		min_s: f32 =  1e30
		max_s: f32 = -1e30
		for cx in 0 ..< 2 {
			for cy in 0 ..< 2 {
				for cz in 0 ..< 2 {
					c_pt := [3]f32{
						lo.x if cx == 0 else hi.x,
						lo.y if cy == 0 else hi.y,
						lo.z if cz == 0 else hi.z,
					}
					s := linalg.dot(local_normal, c_pt) - local_dist
					min_s = min(min_s, s)
					max_s = max(max_s, s)
				}
			}
		}
		if mode == .Split_Both && (min_s >= -1e-3 || max_s <= 1e-3) {
			return 0
		}
		if mode == .Keep_Back && max_s <= 1e-3 {
			return 0
		}
		if mode == .Keep_Front && min_s >= -1e-3 {
			return 0
		}
	}

	// Pre-test exact chunk/runtime hulls against the slice plane BEFORE baking into `vol.runtime_hulls`
	// or clearing authored `vol.brushes`/`vol.recorded_blasts` — prevents empty AABB-corner misses from
	// destructively baking non-destructive brush volumes!
	{
		has_any_hull := false
		any_back     := false
		any_front    := false
		any_straddle := false
		vbuf := make([dynamic][3]f32, 0, 24, context.temp_allocator)
		test_hull_vs_plane :: proc(
			h: CSG_Convex, n: [3]f32, d: f32, vbuf: ^[dynamic][3]f32,
			has_any, any_b, any_f, any_s: ^bool,
		) {
			if len(h.planes) < 4 do return
			has_any^ = true
			hmin := f32( 1e30)
			hmax := f32(-1e30)
			for cz in 0 ..< 2 {
				for cy in 0 ..< 2 {
					for cx in 0 ..< 2 {
						c := [3]f32{
							h.aabb_min.x if cx == 0 else h.aabb_max.x,
							h.aabb_min.y if cy == 0 else h.aabb_max.y,
							h.aabb_min.z if cz == 0 else h.aabb_max.z,
						}
						sd := linalg.dot(n, c) - d
						if sd < hmin do hmin = sd
						if sd > hmax do hmax = sd
					}
				}
			}
			if hmin < -1e-3 && hmax > 1e-3 {
				clear(vbuf)
				convex_extract_vertices(h, vbuf)
				if len(vbuf^) > 0 {
					hmin =  1e30
					hmax = -1e30
					for v in vbuf^ {
						sd := linalg.dot(n, v) - d
						if sd < hmin do hmin = sd
						if sd > hmax do hmax = sd
					}
				}
			}
			if hmin < -1e-3 && hmax > 1e-3 {
				any_s^ = true
				any_b^ = true
				any_f^ = true
			} else if hmax <= 1e-3 {
				any_b^ = true
			} else if hmin >= -1e-3 {
				any_f^ = true
			}
		}
		if len(vol.chunks) > 0 {
			for _, ch in vol.chunks {
				if ch == nil do continue
				if ch.voxel_grid64 != nil && len(ch.voxel_grid64.base_shell_hulls) > 0 {
					for h in ch.voxel_grid64.base_shell_hulls {
						test_hull_vs_plane(h, local_normal, local_dist, &vbuf, &has_any_hull, &any_back, &any_front, &any_straddle)
					}
				} else {
					for h in ch.destructible_hulls {
						test_hull_vs_plane(h, local_normal, local_dist, &vbuf, &has_any_hull, &any_back, &any_front, &any_straddle)
					}
				}
				for h in ch.indestructible_hulls {
					test_hull_vs_plane(h, local_normal, local_dist, &vbuf, &has_any_hull, &any_back, &any_front, &any_straddle)
				}
			}
		} else {
			for h in vol.runtime_hulls {
				test_hull_vs_plane(h, local_normal, local_dist, &vbuf, &has_any_hull, &any_back, &any_front, &any_straddle)
			}
		}
		if !has_any_hull do return 0
		if mode == .Split_Both && !any_straddle && !(any_back && any_front) do return 0
		if mode == .Keep_Back && !any_front do return 0
		if mode == .Keep_Front && !any_back do return 0
	}

	prev_alloc := context.allocator
	alloc := runtime.default_allocator()
	context.allocator = alloc
	defer context.allocator = prev_alloc

	saved_vox_blasts := make([dynamic]CSG_Recorded_Blast, 0, len(vol.recorded_blasts), context.temp_allocator)
	if vol.destruction_backend == .Lazy_Voxel_SDF && len(vol.recorded_blasts) > 0 && (vol.kind != .Ghoul_Bone) {
		append(&saved_vox_blasts, ..vol.recorded_blasts[:])
		clear(&vol.recorded_blasts)
	}

	// Consolidate active chunk hulls directly into `vol.runtime_hulls` in a single O(N) pass
	// (WITHOUT running a redundant pre-slice `csg_volume_rebuild` or `csg_clean_and_simplify_hulls`!).
	// Crucial for `.fmesh`-hybrid Voxel SDF chunks: extract `ch.voxel_grid64.base_shell_hulls` (the razor-sharp
	// original CSG outer polyhedra) instead of `ch.destructible_hulls` (which are the greedy voxel collision boxes!),
	// then re-carve `saved_vox_blasts` after slicing so sliced voxel objects stay 100% razor-sharp!
	if len(vol.brushes) > 0 || len(vol.chunks) > 0 {
		extracted := make([dynamic]CSG_Convex, 0, max(len(vol.runtime_hulls), 8), alloc)
		for _, ch in vol.chunks {
			if ch == nil do continue
			if ch.voxel_grid64 != nil && len(ch.voxel_grid64.base_shell_hulls) > 0 {
				for h in ch.voxel_grid64.base_shell_hulls {
					if len(h.planes) >= 4 {
						append(&extracted, convex_clone(h, alloc))
					}
				}
			} else {
				for h in ch.destructible_hulls {
					if len(h.planes) >= 4 {
						append(&extracted, convex_clone(h, alloc))
					}
				}
			}
			for h in ch.indestructible_hulls {
				if len(h.planes) >= 4 {
					ic := convex_clone(h, alloc)
					ic.anchored = true
					ic.indestructible = true
					append(&extracted, ic)
				}
			}
		}
		if len(extracted) > 0 {
			for &rh in vol.runtime_hulls do convex_destroy(&rh)
			delete(vol.runtime_hulls)
			vol.runtime_hulls = extracted
			b_alloc := vol.brushes.allocator
			if b_alloc.procedure == nil do b_alloc = alloc
			for &b in vol.brushes {
				if len(b.name) > 0 do delete(b.name, b_alloc)
				if b.profile_points != nil do delete(b.profile_points)
			}
			clear(&vol.brushes)
			if len(saved_vox_blasts) == 0 {
				clear(&vol.recorded_blasts)
			}
		} else {
			delete(extracted)
		}
	}
	if len(vol.runtime_hulls) == 0 do return 0

	w := engine.ctx_world()
	scene := engine.sm_scene_get_active()
	has_scene_owner := w != nil && scene != nil && vol.owner != {} &&
	                   engine.pool_get(&w.transforms, engine.Handle(vol.owner)) != nil

	// For bone-attached Ghoul CSG volumes, never split a skeleton bone into two Transform entities or move the bone joint:
	// - For core trunk bones (`Hips`, `Pelvis`, `Spine`, `Chest`, `Torso`, `Root`), `Split_Both` slices `runtime_hulls`
	//   into BOTH `back_hulls` and `front_hulls` in-place with a wound gash gap so the upper body never disappears!
	// - For appendicular limb bones (`Arm`, `ForeArm`, `UpLeg`, `Leg`), `Split_Both` keeps the proximal `{0,0,0}` half.
	eff_mode := mode
	ghoul_in_place_split := false
	if (vol.kind == .Ghoul_Bone) && eff_mode == .Split_Both {
		is_trunk := false
		if w != nil && vol.owner != {} {
			if bt := engine.pool_get(&w.transforms, engine.Handle(vol.owner)); bt != nil {
				// Classify trunk strictly by root status or humanoid trunk bone name so limbs
				// attached to non-Ghoul parents (e.g. upperarm under clavicle) still sever cleanly.
				if bt.parent.handle == {} {
					is_trunk = true
				} else if len(bt.name) >= 3 {
					low_buf: [64]u8
					n_len := min(len(bt.name), 64)
					for ci in 0 ..< n_len {
						ch_c := bt.name[ci]
						if ch_c >= 'A' && ch_c <= 'Z' do ch_c += 32
						low_buf[ci] = ch_c
					}
					low_s := string(low_buf[:n_len])
					is_limb := strings.contains(low_s, "leg") || strings.contains(low_s, "arm") ||
						strings.contains(low_s, "hand") || strings.contains(low_s, "foot") ||
						strings.contains(low_s, "thigh") || strings.contains(low_s, "calf") ||
						strings.contains(low_s, "shin") || strings.contains(low_s, "clavicle") ||
						strings.contains(low_s, "shoulder")
					if !is_limb && (strings.contains(low_s, "hip") || strings.contains(low_s, "pelvis") ||
						strings.contains(low_s, "spine") || strings.contains(low_s, "chest") ||
						strings.contains(low_s, "torso") || strings.contains(low_s, "waist") ||
						strings.contains(low_s, "neck") || strings.contains(low_s, "head") ||
						strings.contains(low_s, "root")) {
						is_trunk = true
					}
				}
			}
		}
		if is_trunk {
			ghoul_in_place_split = true
		} else {
			eff_mode = .Keep_Back if local_dist >= 0.0 else .Keep_Front
		}
	}

	ghoul_inv_scale := f32(1.0)
	if vol.kind == .Ghoul_Bone && w != nil && vol.owner != {} && engine.pool_valid(&w.transforms, engine.Handle(vol.owner)) {
		btw := engine.transform_world(vol.owner)
		bs := max(max(abs(btw.scale.x), abs(btw.scale.y)), abs(btw.scale.z))
		if bs > 1e-4 do ghoul_inv_scale = f32(1.0) / bs
	}

	if ghoul_in_place_split {
		g_gap      := max(split_gap * ghoul_inv_scale, 0.016 * ghoul_inv_scale)
		g_max_half := max(f32(0.5), g_gap * 0.5)
		g_min_ext  := f32(0.004) * ghoul_inv_scale
		combined := make([dynamic]CSG_Convex, 0, len(vol.runtime_hulls) * 2, alloc)
		for &h in vol.runtime_hulls {
			sb := csg_clip_convex_by_plane(h, local_normal, local_dist, .Keep_Back,  &combined, g_gap, alloc, cap_slot, cap_col, g_max_half, g_min_ext)
			sf := csg_clip_convex_by_plane(h, local_normal, local_dist, .Keep_Front, &combined, g_gap, alloc, cap_slot, cap_col, g_max_half, g_min_ext)
			if sb || sf {
				sliced_count += 1
			}
			convex_destroy(&h)
		}
		delete(vol.runtime_hulls)
		vol.runtime_hulls = combined
	} else if eff_mode == .Split_Both && has_scene_owner {
		back_hulls  := make([dynamic]CSG_Convex, 0, len(vol.runtime_hulls), alloc)
		front_hulls := make([dynamic]CSG_Convex, 0, len(vol.runtime_hulls), alloc)

		for &h in vol.runtime_hulls {
			sb := csg_clip_convex_by_plane(h, local_normal, local_dist, .Keep_Back,  &back_hulls,  split_gap, alloc, cap_slot, cap_col)
			sf := csg_clip_convex_by_plane(h, local_normal, local_dist, .Keep_Front, &front_hulls, split_gap, alloc, cap_slot, cap_col)
			if sb || sf {
				sliced_count += 1
			}
			convex_destroy(&h)
		}
		delete(vol.runtime_hulls)

		// Reject genuinely empty outer-margin air splits on `.fmesh` volumes WITHOUT ever deleting
		// valid flat-face wedges, thin slivers, or pure interior core chunks:
		// a half survives if ANY hull interior sample lies inside the baked mesh SDF OR ANY source
		// triangle clips into the half with non-zero area (or fallback brick/surface samples match).
		if fk_chk := csg_faker(vol); (vol.kind == .Faker_Mesh) && fk_chk != nil && !engine.asset_guid_is_empty(fk_chk.mesh_guid) && len(back_hulls) > 0 && len(front_hulls) > 0 {
			if bm_chk := csg_get_or_bake_faker_mesh_sdf(fk_chk.mesh_guid, fk_chk.mesh_local_id); bm_chk != nil {
				fsc := fk_chk.mesh_scale
				if linalg.length2(fsc) < 1e-4 do fsc = {1, 1, 1}
				fsc = {max(abs(fsc.x), f32(1e-3)), max(abs(fsc.y), f32(1e-3)), max(abs(fsc.z), f32(1e-3))}
				inv_fsc := [3]f32{1.0 / fsc.x, 1.0 / fsc.y, 1.0 / fsc.z}
				rx_c := math.to_radians(fk_chk.mesh_rot_deg.x)
				ry_c := math.to_radians(fk_chk.mesh_rot_deg.y)
				rz_c := math.to_radians(fk_chk.mesh_rot_deg.z)
				rq_c := linalg.normalize(linalg.quaternion_from_euler_angles_f32(ry_c, rx_c, rz_c, .YXZ))
				inv_rq_c := linalg.quaternion_inverse(rq_c)
				n_chk := linalg.normalize0(local_normal)
				hgap  := clamp(split_gap * 0.5, f32(0.0), f32(0.5))

				_half_has_solid_mesh :: proc(
					hs:          []CSG_Convex,
					bm:          ^sdf.SDF_Brickmap,
					fsc, inv_fsc:[3]f32,
					rq, inv_rq:  quaternion128,
					off:         [3]f32,
					prev_slices: [][4]f32,
					cut_n:       [3]f32,
					cut_d:       f32,
				) -> bool {
					// 1. Exact O(H) SDF check at each hull centroid & inset vertices (strictly inside solid `A`: `d_sd <= -0.002`
					//    so pure interior cores survive while empty outer `+faker_margin` air corners are cleanly rejected!)
					hv := make([dynamic][3]f32, 0, 24, context.temp_allocator)
					for h in hs {
						p_mesh := linalg.quaternion128_mul_vector3(inv_rq, h.centroid - off) * inv_fsc
						if d_sd, _ := sdf.sdf_eval_brickmap(bm, p_mesh); d_sd <= -0.002 {
							return true
						}
						clear(&hv)
						convex_extract_vertices(h, &hv)
						for v in hv {
							p_in := linalg.lerp(v, h.centroid, f32(0.20))
							pm := linalg.quaternion128_mul_vector3(inv_rq, p_in - off) * inv_fsc
							if d_sd, _ := sdf.sdf_eval_brickmap(bm, pm); d_sd <= -0.002 {
								return true
							}
						}
					}
					// 2. Exact Sutherland-Hodgman triangle overlap against `bm.surface_tris` / `bm.surface_verts` (catches flat-face slices with 0 vertex hits!)
					if len(bm.surface_tris) > 0 && len(bm.surface_verts) > 0 {
						pa := make([dynamic][3]f32, 0, 16, context.temp_allocator)
						pb := make([dynamic][3]f32, 0, 16, context.temp_allocator)
						nv := u32(len(bm.surface_verts))
						for tri in bm.surface_tris {
							if tri[0] >= nv || tri[1] >= nv || tri[2] >= nv do continue
							v0 := linalg.quaternion128_mul_vector3(rq, bm.surface_verts[tri[0]] * fsc) + off
							v1 := linalg.quaternion128_mul_vector3(rq, bm.surface_verts[tri[1]] * fsc) + off
							v2 := linalg.quaternion128_mul_vector3(rq, bm.surface_verts[tri[2]] * fsc) + off
							tri_n := linalg.normalize0(linalg.cross(v1 - v0, v2 - v0))
							tmin := linalg.min(v0, linalg.min(v1, v2))
							tmax := linalg.max(v0, linalg.max(v1, v2))
							for h in hs {
								if !aabb_overlaps(tmin, tmax, h.aabb_min, h.aabb_max, 4e-3) do continue
								clear(&pa)
								append(&pa, v0, v1, v2)
								for pl in h.planes {
									clip_polygon_by_plane(pa[:], pl, &pb)
									pa, pb = pb, pa
									if len(pa) < 3 do break
								}
								if len(pa) >= 3 && polygon_area(pa[:]) > 1e-5 {
									// Confirm the solid side behind the surface triangle (`c_tri - tri_n * 3mm`)
									// actually lies inside `h` so grazing empty `+faker_margin` air films are rejected!
									c_tri := [3]f32{}
									for vp in pa do c_tri += vp
									c_tri /= f32(len(pa))
									p_in := c_tri - tri_n * 0.003
									in_h := true
									for pl in h.planes {
										if linalg.dot(pl.normal, p_in) - pl.dist > 1e-4 {
											in_h = false
											break
										}
									}
									if in_h do return true
								}
							}
						}
					}
					// 3. Fallback sparse brick/surface samples for non-closed meshes without surface_tris
					for pts in ([2][][3]f32{bm.brick_pts[:], bm.surface_samples[:]}) {
						for pt in pts {
							ploc := linalg.quaternion128_mul_vector3(rq, pt * fsc) + off
							if linalg.dot(cut_n, ploc) - cut_d > 8e-3 do continue
							surv := true
							for sp in prev_slices {
								if sp.x * ploc.x + sp.y * ploc.y + sp.z * ploc.z - sp.w > 4e-3 { surv = false; break }
							}
							if !surv do continue
							for h in hs {
								if !aabb_overlaps(ploc, ploc, h.aabb_min, h.aabb_max, 8e-3) do continue
								ok_h := true
								for pl in h.planes {
									if linalg.dot(pl.normal, ploc) - pl.dist > 8e-3 { ok_h = false; break }
								}
								if ok_h do return true
							}
						}
					}
					return false
				}

				has_back_pts  := _half_has_solid_mesh(back_hulls[:],  bm_chk, fsc, inv_fsc, rq_c, inv_rq_c, fk_chk.mesh_offset, fk_chk.slice_planes[:],  n_chk,  local_dist - hgap)
				has_front_pts := _half_has_solid_mesh(front_hulls[:], bm_chk, fsc, inv_fsc, rq_c, inv_rq_c, fk_chk.mesh_offset, fk_chk.slice_planes[:], -n_chk, -local_dist - hgap)
				if has_back_pts && !has_front_pts {
					for &fh in front_hulls do convex_destroy(&fh)
					clear(&front_hulls)
				} else if has_front_pts && !has_back_pts {
					for &bh in back_hulls do convex_destroy(&bh)
					clear(&back_hulls)
				}
			}
		}

		if len(back_hulls) > 0 && len(front_hulls) > 0 {
			// Helper to compute AABB center of a hull list and shift all planes by `-pivot`
			recenter_hull_list :: proc(list: ^[dynamic]CSG_Convex, min_ext: f32) -> [3]f32 {
				bmin := [3]f32{ 1e30,  1e30,  1e30}
				bmax := [3]f32{-1e30, -1e30, -1e30}
				for &ch in list^ {
					bmin = linalg.min(bmin, ch.aabb_min)
					bmax = linalg.max(bmax, ch.aabb_max)
				}
				pivot := (bmin + bmax) * 0.5
				if linalg.length2(pivot) > 1e-6 {
					for i := len(list^) - 1; i >= 0; i -= 1 {
						ch := &list^[i]
						for &p in ch.planes {
							p.dist -= linalg.dot(p.normal, pivot)
						}
						if !convex_rebuild_bounds_and_prune(ch, prune_redundant = false, min_extent = min_ext) {
							convex_destroy(ch)
							ordered_remove(list, i)
						}
					}
				}
				return pivot
			}

			vol_owner := engine.Transform_Handle(vol.owner)
			tw := engine.transform_world(vol_owner)
			model := engine.trs_matrix(tw.position, tw.rotation, tw.scale)

			// Capture existing rigidbody velocity BEFORE freeing `vol` so dynamic sliced pieces
			// inherit the exact pre-slice momentum cleanly once their async clip meshes commit.
			saved_lin_vel, saved_ang_vel: [3]f32
			had_saved_vel := false
			if (.Dynamic_Rigidbody in vol.flags) && physics3d._state.world_ready && physics3d._state.world != nil && physics3d.is_body_valid(vol.dynamic_body) {
				if sw_s := physics3d.physics_world_sdf(); sw_s != nil {
					saved_lin_vel, saved_ang_vel, had_saved_vel = sdf.sdf_body_get_velocity(sw_s, physics3d.body_id_to_sdf(vol.dynamic_body))
				}
			}

			// Free all existing physics static/dynamic bodies on `vol` BEFORE shifting `tr_orig.position`
			// so zero pre-slice ghost colliders remain at the old origin! Preserve the previous clipped
			// `.fmesh` GPU visual cache while async slice workers run so zero invisible 1-frame blink occurs.
			csg_volume_free_runtime(vol, clear_recorded_blasts = false, keep_faker_visual_cache = (vol.kind == .Faker_Mesh))

			split_min_ext, _ := _csg_clean_min_extent(vol)
			back_pivot  := recenter_hull_list(&back_hulls, split_min_ext)
			front_pivot := recenter_hull_list(&front_hulls, split_min_ext)

			vol.runtime_hulls = back_hulls
			orig_faker_offset := csg_faker_offset(vol)
			if (vol.kind == .Faker_Mesh) {
				csg_ensure_faker(vol).mesh_offset = orig_faker_offset - back_pivot
			}

			parent_h := engine.Transform_Handle(scene.root.handle)
			orig_name := "CSG_Sliced"
			orig_local_rot := tw.rotation
			orig_local_scl := tw.scale
			inv_parent_m := linalg.MATRIX4F32_IDENTITY
			sep_world := [3]f32{0, 0, 0}
			if (.Dynamic_Rigidbody in vol.flags) && split_gap < 0.006 {
				wn_sep := linalg.normalize0(linalg.quaternion128_mul_vector3(engine.quat_to_native(tw.rotation), local_normal))
				sep_world = wn_sep * 0.0025
			}
			if tr_orig := engine.pool_get(&w.transforms, engine.Handle(vol_owner)); tr_orig != nil {
				if len(tr_orig.name) > 0 do orig_name = tr_orig.name
				orig_local_rot = tr_orig.rotation
				orig_local_scl = tr_orig.scale
				if tr_orig.parent.handle != {} {
					parent_h = engine.Transform_Handle(tr_orig.parent.handle)
					if parent_h != engine.Transform_Handle(scene.root.handle) {
						ptw := engine.transform_world(parent_h)
						pm := engine.trs_matrix(ptw.position, ptw.rotation, ptw.scale)
						pdet := linalg.determinant(pm)
						if !math.is_nan(pdet) && !math.is_inf(pdet, 0) && abs(pdet) >= 1e-8 {
							inv_parent_m = linalg.inverse(pm)
						}
					}
				}
				world_back_p := (model * [4]f32{back_pivot.x, back_pivot.y, back_pivot.z, 1.0}).xyz - sep_world
				tr_orig.position = (inv_parent_m * [4]f32{world_back_p.x, world_back_p.y, world_back_p.z, 1.0}).xyz
			}

			context.allocator = prev_alloc
			new_h := engine.transform_new(orig_name, parent_h)
			engine.transform_ensure_unique_name(new_h)
			if out_spawned != nil {
				append(out_spawned, new_h)
			}
			if nt := engine.pool_get(&w.transforms, engine.Handle(new_h)); nt != nil {
				world_front_p := (model * [4]f32{front_pivot.x, front_pivot.y, front_pivot.z, 1.0}).xyz + sep_world
				nt.position = (inv_parent_m * [4]f32{world_front_p.x, world_front_p.y, world_front_p.z, 1.0}).xyz
				nt.rotation = orig_local_rot
				nt.scale    = orig_local_scl
			}

			_, new_ptr := engine.transform_add_comp(new_h, .CSGVolume)
			context.allocator = alloc
			new_vol := cast(^CSGVolume)new_ptr
			if new_vol != nil {
				reset_CSGVolume(new_vol)
				// Re-fetch `vol` in case `transform_add_comp` reallocated the `CSGVolume` component pool!
				_, vol_re := engine.transform_get_comp(vol_owner, CSGVolume)
				if vol_re != nil {
					new_vol.volume_role                = vol_re.volume_role
					new_vol.chunk_size                 = vol_re.chunk_size
					csg_set_flag(new_vol, .Dynamic_Rigidbody, (.Dynamic_Rigidbody in vol_re.flags))
					csg_set_flag(new_vol, .Spawn_Debris, (.Spawn_Debris in vol_re.flags))
					if (.Dynamic_Rigidbody in vol_re.flags) {
						f_bmin := [3]f32{ 1e30,  1e30,  1e30}
						f_bmax := [3]f32{-1e30, -1e30, -1e30}
						for &fh in front_hulls {
							f_bmin = linalg.min(f_bmin, fh.aabb_min)
							f_bmax = linalg.max(f_bmax, fh.aabb_max)
						}
						b_bmin := [3]f32{ 1e30,  1e30,  1e30}
						b_bmax := [3]f32{-1e30, -1e30, -1e30}
						for &bh in back_hulls {
							b_bmin = linalg.min(b_bmin, bh.aabb_min)
							b_bmax = linalg.max(b_bmax, bh.aabb_max)
						}
						f_ext := (f_bmax - f_bmin) * [3]f32{abs(tw.scale.x), abs(tw.scale.y), abs(tw.scale.z)}
						b_ext := (b_bmax - b_bmin) * [3]f32{abs(tw.scale.x), abs(tw.scale.y), abs(tw.scale.z)}
						csg_set_flag(new_vol, .Cast_Planar_Shadows, (.Cast_Planar_Shadows in vol_re.flags) && max(f_ext.x, max(f_ext.y, f_ext.z)) >= 0.85)
						if max(b_ext.x, max(b_ext.y, b_ext.z)) < 0.85 {
							vol_re.flags -= {.Cast_Planar_Shadows}
						}
					} else {
						csg_set_flag(new_vol, .Cast_Planar_Shadows, (.Cast_Planar_Shadows in vol_re.flags))
					}
					new_vol.material_preset            = vol_re.material_preset
					new_vol.custom_material_guid       = vol_re.custom_material_guid
					new_vol.damage_material_guid       = vol_re.damage_material_guid
					new_vol.damage_strain_threshold    = vol_re.damage_strain_threshold
					csg_set_flag(new_vol, .Soft_Deform, (.Soft_Deform in vol_re.flags))
					if (vol_re.kind == .Faker_Mesh) { new_vol.kind = .Faker_Mesh } else if new_vol.kind == .Faker_Mesh { new_vol.kind = .Brush_Volume }
					new_vol.faker_cut_material_guid    = vol_re.faker_cut_material_guid
					if fk_src := csg_faker(vol_re); fk_src != nil && vol_re.kind == .Faker_Mesh {
						fk_dst := csg_ensure_faker(new_vol)
						fk_dst.mesh_guid     = fk_src.mesh_guid
						fk_dst.mesh_local_id = fk_src.mesh_local_id
						fk_dst.material_guid = fk_src.material_guid
						fk_dst.margin        = fk_src.margin
						fk_dst.mesh_scale    = fk_src.mesh_scale
						fk_dst.mesh_rot_deg  = fk_src.mesh_rot_deg
						fk_dst.mesh_offset   = orig_faker_offset - front_pivot
					}
					csg_set_flag(new_vol, .Faker_Hide_Outer_Shell, (.Faker_Hide_Outer_Shell in vol_re.flags))
					csg_set_flag(new_vol, .Faker_Render_Cut_Interior, (.Faker_Render_Cut_Interior in vol_re.flags))
					csg_set_flag(new_vol, .Faker_Prune_Empty_Lips, (.Faker_Prune_Empty_Lips in vol_re.flags))
					csg_set_flag(new_vol, .Faker_Transfer_Dents, (.Faker_Transfer_Dents in vol_re.flags))
					csg_set_flag(new_vol, .Faker_Split_On_Slice, (.Faker_Split_On_Slice in vol_re.flags))
					new_vol.destruction_backend        = vol_re.destruction_backend
					new_vol.collision_channel          = vol_re.collision_channel
					new_vol.blocks_channels            = vol_re.blocks_channels
					new_vol.collision_mask             = vol_re.collision_mask
					new_vol.wrap_mode_used             = vol_re.wrap_mode_used
					new_vol.flags += {.Preserve_Craters}
					vol_re.flags += {.Preserve_Craters}
					vol_re.flags += {.Has_Been_Sliced}
					new_vol.flags += {.Has_Been_Sliced}
					if len(vol_re.analytic_prims) > 0 {
						orig_prims := make([]CSG_Analytic_Prim, len(vol_re.analytic_prims), context.temp_allocator)
						copy(orig_prims, vol_re.analytic_prims[:])
						clear(&vol_re.analytic_prims)
						clear(&new_vol.analytic_prims)
						half_gap := clamp(split_gap * 0.5, f32(0.0), f32(0.5))
						csg_partition_analytic_prims_by_plane(
							orig_prims,
							(vol_re.kind == .Faker_Mesh),
							orig_faker_offset,
							csg_faker_scale(vol_re),
							csg_faker_rot_deg(vol_re),
							local_normal,
							local_dist,
							half_gap,
							back_pivot,
							front_pivot,
							&vol_re.analytic_prims,
							&new_vol.analytic_prims,
						)
					}
					if (vol_re.kind == .Faker_Mesh) {
						fk_b := csg_ensure_faker(vol_re)
						fk_f := csg_ensure_faker(new_vol)
						orig_planes := make([][4]f32, len(fk_b.slice_planes), context.temp_allocator)
						copy(orig_planes, fk_b.slice_planes[:])
						clear(&fk_b.slice_planes)
						clear(&fk_f.slice_planes)
						for pl in orig_planes {
							p_back  := pl
							p_front := pl
							p_back.w  -= pl.x * back_pivot.x  + pl.y * back_pivot.y  + pl.z * back_pivot.z
							p_front.w -= pl.x * front_pivot.x + pl.y * front_pivot.y + pl.z * front_pivot.z
							append(&fk_b.slice_planes, p_back)
							append(&fk_f.slice_planes, p_front)
						}
						n_sl := linalg.normalize0(local_normal)
						if linalg.length2(n_sl) > 0.5 {
							half_gap := clamp(split_gap * 0.5, f32(0.0), f32(0.5))
							d_back  :=  (local_dist - half_gap) - linalg.dot( n_sl, back_pivot)
							d_front := (-local_dist - half_gap) - linalg.dot(-n_sl, front_pivot)
							append(&fk_b.slice_planes, [4]f32{ n_sl.x,  n_sl.y,  n_sl.z, d_back})
							append(&fk_f.slice_planes, [4]f32{-n_sl.x, -n_sl.y, -n_sl.z, d_front})
						}
					}
					if len(vol_re.cut_material_palette) > 0 {
						clear(&new_vol.cut_material_palette)
						append(&new_vol.cut_material_palette, ..vol_re.cut_material_palette[:])
					}
					if len(saved_vox_blasts) > 0 {
						for sb in saved_vox_blasts {
							sb_back  := sb
							sb_front := sb
							sb_back.local_pos  -= back_pivot
							sb_front.local_pos -= front_pivot
							append(&vol_re.recorded_blasts, sb_back)
							append(&new_vol.recorded_blasts, sb_front)
						}
					}
					// Partition & recenter soft_deform_stamps onto back (`vol_re`) and front (`new_vol`)!
					if len(vol_re.soft_deform_stamps) > 0 {
						n_sl_s := linalg.normalize0(local_normal)
						if new_vol.soft_deform_stamps == nil {
							new_vol.soft_deform_stamps = make([dynamic]CSG_Soft_Deform_Stamp, 0, len(vol_re.soft_deform_stamps), alloc)
						}
						for si := len(vol_re.soft_deform_stamps) - 1; si >= 0; si -= 1 {
							st := vol_re.soft_deform_stamps[si]
							sd_s := linalg.dot(n_sl_s, st.local_pos) - local_dist
							if sd_s + st.radius >= 0.0 {
								front_st := st
								front_st.local_pos -= front_pivot
								append(&new_vol.soft_deform_stamps, front_st)
							}
							if sd_s - st.radius <= 0.0 {
								vol_re.soft_deform_stamps[si].local_pos -= back_pivot
							} else {
								ordered_remove(&vol_re.soft_deform_stamps, si)
							}
						}
					}
					if (.Dynamic_Rigidbody in vol_re.flags) && had_saved_vel {
						vol_re.pending_lin_vel = saved_lin_vel
						vol_re.pending_ang_vel = saved_ang_vel
						vol_re.runtime_flags += {.Has_Pending_Vel}
						new_vol.pending_lin_vel = saved_lin_vel
						new_vol.pending_ang_vel = saved_ang_vel
						new_vol.runtime_flags += {.Has_Pending_Vel}
					}
					if new_vol.runtime_hulls != nil {
						delete(new_vol.runtime_hulls)
					}
					new_vol.runtime_hulls = front_hulls

					if gfx.device() != nil && (vol_re.kind == .Faker_Mesh) && (.Faker_Hide_Outer_Shell in vol_re.flags) && !engine.asset_guid_is_empty(csg_faker_mesh_guid(vol_re)) {
						// Preserve existing clipped visual cache on `vol_re` during rebuild so it NEVER flashes
						// the unmasked source `.fmesh` on frame 0! Fast-path sync-clip `<= 4096` tri meshes
						// immediately; for heavier meshes hold physics & commit both halves atomically via `pair_id`.
						if fk_b := csg_faker(vol_re); fk_b != nil do fk_b.stale_pivot_offset = -back_pivot
						new_vol.runtime_flags += {.Faker_Hide_Until_Clipped}

						csg_volume_rebuild_impl(vol_re, false, keep_faker_visual_cache = true, preserve_ram_state = true)
						csg_volume_rebuild_impl(new_vol, false, keep_faker_visual_cache = false, preserve_ram_state = true)

						sync_a := csg_clip_faker_mesh_sync_if_fast(vol_re, 4096)
						sync_b := csg_clip_faker_mesh_sync_if_fast(new_vol, 4096)
						if sync_a && sync_b {
							csg_volume_sync_colliders_only(vol_re)
							csg_volume_sync_colliders_only(new_vol)
						} else {
							pair_id := csg_next_faker_clip_pair_id()
							if !sync_a {
								vol_re.runtime_flags += {.Faker_Hold_Physics}
							}
							if !sync_b {
								new_vol.runtime_flags += {.Faker_Hold_Physics}
							}
							csg_volume_sync_colliders_only(vol_re)
							csg_volume_sync_colliders_only(new_vol)
							if !sync_a && !csg_dispatch_async_faker_clip(vol_re, pair_id) {
								if fk_b := csg_faker(vol_re); fk_b != nil do fk_b.stale_pivot_offset = {}
								vol_re.runtime_flags -= {.Faker_Hold_Physics}
								csg_volume_sync_colliders_only(vol_re)
							}
							if !sync_b && !csg_dispatch_async_faker_clip(new_vol, pair_id) {
								new_vol.runtime_flags -= {.Faker_Hide_Until_Clipped, .Faker_Hold_Physics}
								csg_volume_sync_colliders_only(new_vol)
							}
						}
					} else if gfx.device() != nil && engine.job_system_worker_count() > 0 && (vol_re.kind != .Faker_Mesh) {
						csg_volume_rebuild_impl(vol_re, true, preserve_ram_state = true)
						csg_volume_sync_colliders_only(vol_re)
						if !csg_dispatch_async_csg_triangulate(vol_re) {
							csg_volume_rebuild_impl(vol_re, false, preserve_ram_state = true)
							csg_volume_sync_colliders_only(vol_re)
						}
						csg_volume_rebuild_impl(new_vol, true, preserve_ram_state = true)
						csg_volume_sync_colliders_only(new_vol)
						if !csg_dispatch_async_csg_triangulate(new_vol) {
							csg_volume_rebuild_impl(new_vol, false, preserve_ram_state = true)
							csg_volume_sync_colliders_only(new_vol)
						}
					} else {
						csg_volume_rebuild_impl(vol_re, false, preserve_ram_state = true)
						csg_volume_sync_colliders_only(vol_re)
						csg_volume_rebuild_impl(new_vol, false, preserve_ram_state = true)
						csg_volume_sync_colliders_only(new_vol)
					}
					if (.Dynamic_Rigidbody in new_vol.flags) {
						_csg_register_sliced_debris_volume(engine.Transform_Handle(new_vol.owner), new_vol)
					}
				} else {
					csg_volume_rebuild_impl(new_vol, false, preserve_ram_state = true)
					csg_volume_sync_colliders_only(new_vol)
				}
				// Wake sleeping dynamic bodies tightly overlapping the sliced region
				if physics3d._state.world_ready && physics3d._state.world != nil {
					wake_r: f32 = 1.5
					if vlo, vhi, vok := csg_volume_local_aabb(new_vol); vok {
						he := (vhi - vlo) * 0.5 * [3]f32{abs(tw.scale.x), abs(tw.scale.y), abs(tw.scale.z)}
						wake_r = clamp(max(he.x, max(he.y, he.z)) + 0.35, f32(0.5), f32(2.5))
					}
					{
						wlock_carve := physics3d.physics_write_lock()
						sdf.sdf_notify_csg_carved(physics3d._state.world, tw.position, wake_r)
						physics3d.physics_write_unlock(wlock_carve)
					}
					world_n := linalg.normalize0(linalg.quaternion128_mul_vector3(engine.quat_to_native(tw.rotation), local_normal))
					local_pt := local_normal * local_dist
					world_pt := (model * [4]f32{local_pt.x, local_pt.y, local_pt.z, 1.0}).xyz
					physics3d.rope_cut_by_plane(w, world_pt, world_n, 4.0)
				}
			} else {
				for &fh in front_hulls do convex_destroy(&fh)
				delete(front_hulls)
			}
			scene.dirty = true
			return sliced_count
		} else if len(back_hulls) > 0 {
			delete(front_hulls)
			vol.runtime_hulls = back_hulls
			if sliced_count > 0 {
				vol.flags += {.Has_Been_Sliced}
				if (vol.kind == .Faker_Mesh) {
					n_sl := linalg.normalize0(local_normal)
					if linalg.length2(n_sl) > 0.5 {
						half_gap := clamp(split_gap * 0.5, f32(0.0), f32(0.5))
						append(&csg_ensure_faker(vol).slice_planes, [4]f32{n_sl.x, n_sl.y, n_sl.z, local_dist - half_gap})
					}
				}
				if len(vol.analytic_prims) > 0 {
					orig_prims := make([]CSG_Analytic_Prim, len(vol.analytic_prims), context.temp_allocator)
					copy(orig_prims, vol.analytic_prims[:])
					clear(&vol.analytic_prims)
					half_gap := clamp(split_gap * 0.5, f32(0.0), f32(0.5))
					csg_partition_analytic_prims_by_plane(
						orig_prims, (vol.kind == .Faker_Mesh), csg_faker_offset(vol),
						csg_faker_scale(vol), csg_faker_rot_deg(vol),
						local_normal, local_dist, half_gap, {}, {},
						&vol.analytic_prims, nil,
					)
				}
			}
		} else {
			delete(back_hulls)
			vol.runtime_hulls = front_hulls
			if sliced_count > 0 {
				vol.flags += {.Has_Been_Sliced}
				if (vol.kind == .Faker_Mesh) {
					n_sl := linalg.normalize0(local_normal)
					if linalg.length2(n_sl) > 0.5 {
						half_gap := clamp(split_gap * 0.5, f32(0.0), f32(0.5))
						append(&csg_ensure_faker(vol).slice_planes, [4]f32{-n_sl.x, -n_sl.y, -n_sl.z, -local_dist - half_gap})
					}
				}
				if len(vol.analytic_prims) > 0 {
					orig_prims := make([]CSG_Analytic_Prim, len(vol.analytic_prims), context.temp_allocator)
					copy(orig_prims, vol.analytic_prims[:])
					clear(&vol.analytic_prims)
					half_gap := clamp(split_gap * 0.5, f32(0.0), f32(0.5))
					csg_partition_analytic_prims_by_plane(
						orig_prims, (vol.kind == .Faker_Mesh), csg_faker_offset(vol),
						csg_faker_scale(vol), csg_faker_rot_deg(vol),
						local_normal, local_dist, half_gap, {}, {},
						nil, &vol.analytic_prims,
					)
				}
			}
		}
	} else {
		eff_gap      := vol.kind == .Ghoul_Bone ? (split_gap * ghoul_inv_scale) : split_gap
		eff_max_half := max(f32(0.5), eff_gap * 0.5)
		eff_min_ext  := vol.kind == .Ghoul_Bone ? (f32(0.004) * ghoul_inv_scale) : f32(0.004)
		sliced_count = csg_clip_hull_list_by_plane(&vol.runtime_hulls, local_normal, local_dist, eff_mode, eff_gap, alloc, cap_slot, cap_col, eff_max_half, eff_min_ext)
		if sliced_count > 0 {
			vol.flags += {.Has_Been_Sliced}
			if len(vol.analytic_prims) > 0 {
				orig_prims := make([]CSG_Analytic_Prim, len(vol.analytic_prims), context.temp_allocator)
				copy(orig_prims, vol.analytic_prims[:])
				clear(&vol.analytic_prims)
				half_gap := clamp(split_gap * 0.5, f32(0.0), f32(0.5))
				keep_back := eff_mode == .Keep_Back
				csg_partition_analytic_prims_by_plane(
					orig_prims, (vol.kind == .Faker_Mesh), csg_faker_offset(vol),
					csg_faker_scale(vol), csg_faker_rot_deg(vol),
					local_normal, local_dist, half_gap, {}, {},
					&vol.analytic_prims if keep_back else nil,
					nil if keep_back else &vol.analytic_prims,
				)
			}
			if len(vol.soft_deform_stamps) > 0 {
				for si := len(vol.soft_deform_stamps) - 1; si >= 0; si -= 1 {
					sd := linalg.dot(local_normal, vol.soft_deform_stamps[si].local_pos) - local_dist
					discard := (sd > 0.05) if eff_mode == .Keep_Back else (sd < -0.05)
					if discard do ordered_remove(&vol.soft_deform_stamps, si)
				}
			}
		}
		if (vol.kind == .Faker_Mesh) && sliced_count > 0 {
			n_sl := linalg.normalize0(local_normal)
			if linalg.length2(n_sl) > 0.5 {
				half_gap := clamp(split_gap * 0.5, f32(0.0), f32(0.5))
				if eff_mode == .Keep_Back {
					append(&csg_ensure_faker(vol).slice_planes, [4]f32{ n_sl.x,  n_sl.y,  n_sl.z,  local_dist - half_gap})
				} else if eff_mode == .Keep_Front {
					append(&csg_ensure_faker(vol).slice_planes, [4]f32{-n_sl.x, -n_sl.y, -n_sl.z, -local_dist - half_gap})
				}
			}
		}
	}

	if len(saved_vox_blasts) > 0 {
		vol.flags += {.Preserve_Craters}
		for sb in saved_vox_blasts {
			append(&vol.recorded_blasts, sb)
		}
	}
	is_faker_clip := gfx.device() != nil && (vol.kind == .Faker_Mesh) && (.Faker_Hide_Outer_Shell in vol.flags) && !engine.asset_guid_is_empty(csg_faker_mesh_guid(vol))
	csg_volume_rebuild_impl(vol, false, keep_faker_visual_cache = is_faker_clip, preserve_ram_state = true)
	if is_faker_clip {
		if !csg_clip_faker_mesh_sync_if_fast(vol, 4096) {
			_ = csg_dispatch_async_faker_clip(vol)
		}
	}
	csg_volume_sync_colliders_only(vol)
	if scene != nil do scene.dirty = true
	return sliced_count
}

// Chisel / RealtimeCSG Dirty-Brush-AABB Partial Chunk Rebuilder:
// When dragging a brush gizmo (Move / Rotate / Scale) inside a large multi-chunk `CSGVolume`,
// only rebuilds the spatial chunks overlapping `[dirty_min, dirty_max]` (`old_aabb ∪ new_aabb`),
// leaving all non-overlapping chunks untouched! Returns the number of chunks rebuilt.
csg_volume_rebuild_dirty_aabb :: proc(vol: ^CSGVolume, dirty_min, dirty_max: [3]f32) -> (rebuilt_chunks: int) {
	if vol == nil do return 0
	if (.Compiled not_in vol.runtime_flags) || vol.chunks == nil || len(vol.chunks) <= 1 || len(vol.brushes) <= 1 {
		csg_volume_rebuild(vol)
		return len(vol.chunks)
	}

	_ensure_volume_guids(vol)
	_csg_invalidate_async_jobs(vol)
	vol.runtime_flags -= {.Has_Cached_Local_AABB}
	if vol.chunk_size < 2.0 {
		vol.chunk_size = CSG_DEFAULT_CHUNK_SIZE
	}

	prev_alloc := context.allocator
	alloc := runtime.default_allocator()
	context.allocator = alloc
	defer context.allocator = prev_alloc

	cs := vol.chunk_size
	inv_chunk := 1.0 / cs
	margin :: f32(0.25)
	lo_m := linalg.min(dirty_min, dirty_max) - [3]f32{margin, margin, margin}
	hi_m := linalg.max(dirty_min, dirty_max) + [3]f32{margin, margin, margin}

	c_min := [3]i32{
		i32(math.floor(lo_m.x * inv_chunk)),
		i32(math.floor(lo_m.y * inv_chunk)),
		i32(math.floor(lo_m.z * inv_chunk)),
	}
	c_max := [3]i32{
		i32(math.floor(hi_m.x * inv_chunk)),
		i32(math.floor(hi_m.y * inv_chunk)),
		i32(math.floor(hi_m.z * inv_chunk)),
	}
	region_min := [3]f32{f32(c_min.x) * cs, f32(c_min.y) * cs, f32(c_min.z) * cs}
	region_max := [3]f32{f32(c_max.x + 1) * cs, f32(c_max.y + 1) * cs, f32(c_max.z + 1) * cs}

	if len(vol.brush_aabbs) != len(vol.brushes) {
		delete(vol.brush_aabbs)
		vol.brush_aabbs = make([dynamic][2][3]f32, len(vol.brushes), alloc)
	}

	entries := make([dynamic]_CSG_Add_Entry, 0, len(vol.brushes) + 1, context.temp_allocator)
	defer {
		for &e in entries {
			for &h in e.hulls do convex_destroy(&h)
			delete(e.hulls)
		}
	}

	// 1. Include any `runtime_hulls` overlapping the dirty chunk region
	dirty_clean_min_rt, dirty_rt_min := _csg_clean_min_extent(vol)
	_ = dirty_clean_min_rt
	_append_runtime_hull_entries(vol, &entries, cs, dirty_rt_min, true, region_min, region_max, alloc)

	// 2. Evaluate brushes overlapping `[region_min, region_max]` (and update SOA `brush_aabbs`)
	for &b, idx in vol.brushes {
		if b.id == 0 {
			if vol.next_brush_id == 0 do vol.next_brush_id = 1
			b.id = vol.next_brush_id
			vol.next_brush_id += 1
		}
		if b.uv_scale <= 0.001 do b.uv_scale = 0.5
		if b.color.a == 0 do b.color = {210, 216, 224, 255}
		mat_slot: u8 = 0 if b.op == .Add else 1

		if b.primitive == .Profile_2D && len(b.profile_points) >= 3 {
			prof_hulls := make([dynamic]CSG_Convex, 0, 8, alloc)
			p_min, p_max, p_ok := csg_extrude_profile_2d_hulls(
				b.profile_points[:], b.center, b.plane_u, b.plane_v, b.plane_normal,
				b.extrude_height, b.color, b.uv_scale, mat_slot, b.anchored, b.id, &prof_hulls, alloc,
			)
			if !p_ok || len(prof_hulls) == 0 {
				delete(prof_hulls)
				vol.brush_aabbs[idx] = {b.center - {0.5, 0.5, 0.5}, b.center + {0.5, 0.5, 0.5}}
				continue
			}
			for &ph in prof_hulls do _apply_brush_texgen_to_hull(&ph, b)
			vol.brush_aabbs[idx] = {p_min, p_max}
			if !aabb_overlaps(p_min, p_max, region_min, region_max, 0.05) {
				for &ph in prof_hulls do convex_destroy(&ph)
				delete(prof_hulls)
				continue
			}
			if b.op == .Add {
				csg_subdivide_hulls_by_grid(&prof_hulls, cs, alloc)
				_csg_weld_add_hulls(&entries, prof_hulls[:], alloc)
				append(&entries, _CSG_Add_Entry{brush_idx = idx, destructible = b.destructible, hulls = prof_hulls})
			} else {
				for &ch_hull in prof_hulls {
					for &e in entries do convex_list_subtract(&e.hulls, ch_hull, alloc, allow_vaporize = false)
					convex_destroy(&ch_hull)
				}
				delete(prof_hulls)
			}
			continue
		}

		// Fast AABB pre-check for standard primitives before building full convex hull if clearly far away
		max_half := max(b.size.x, max(b.size.y, b.size.z)) * 0.867 + 0.25
		est_min := b.center - [3]f32{max_half, max_half, max_half}
		est_max := b.center + [3]f32{max_half, max_half, max_half}
		if !aabb_overlaps(est_min, est_max, region_min, region_max, 0.1) {
			if vol.brush_aabbs[idx][0] == {} && vol.brush_aabbs[idx][1] == {} {
				vol.brush_aabbs[idx] = {est_min, est_max}
			}
			continue
		}

		hull, ok := csg_make_primitive_convex(
			b.primitive, b.center, b.size, b.yaw_deg, b.color, b.uv_scale, mat_slot, b.anchored, b.id, alloc,
		)
		if !ok {
			vol.brush_aabbs[idx] = {b.center - b.size * 0.5, b.center + b.size * 0.5}
			continue
		}
		_apply_brush_texgen_to_hull(&hull, b)
		vol.brush_aabbs[idx] = {hull.aabb_min, hull.aabb_max}

		if !aabb_overlaps(hull.aabb_min, hull.aabb_max, region_min, region_max, 0.05) {
			convex_destroy(&hull)
			continue
		}

		if b.op == .Add {
			h_list := make([dynamic]CSG_Convex, 1, alloc)
			h_list[0] = hull
			csg_subdivide_hulls_by_grid(&h_list, cs, alloc)
			_csg_weld_add_hulls(&entries, h_list[:], alloc)
			append(&entries, _CSG_Add_Entry{brush_idx = idx, destructible = b.destructible, hulls = h_list})
		} else {
			for &e in entries {
				convex_list_subtract(&e.hulls, hull, alloc, allow_vaporize = false)
			}
			convex_destroy(&hull)
		}
	}

	// 3. Free & remove ONLY the existing chunks whose `coord` falls inside `[c_min .. c_max]`
	dirty_coords := make([dynamic][3]i32, 0, 16, context.temp_allocator)
	for coord, ch in vol.chunks {
		if coord.x >= c_min.x && coord.x <= c_max.x &&
		   coord.y >= c_min.y && coord.y <= c_max.y &&
		   coord.z >= c_min.z && coord.z <= c_max.z {
			append(&dirty_coords, coord)
			_chunk_free(ch, true)
		}
	}
	for dc in dirty_coords {
		delete_key(&vol.chunks, dc)
	}

	// 4. Repopulate ONLY the chunks in `[c_min .. c_max]`
	touched_chunks := make(map[[3]i32]^CSG_Chunk, 16, context.temp_allocator)
	for &e in entries {
		for &h in e.hulls {
			coord := [3]i32{
				i32(math.floor((h.centroid.x + 1e-4) * inv_chunk)),
				i32(math.floor((h.centroid.y + 1e-4) * inv_chunk)),
				i32(math.floor((h.centroid.z + 1e-4) * inv_chunk)),
			}
			if coord.x < c_min.x || coord.x > c_max.x ||
			   coord.y < c_min.y || coord.y > c_max.y ||
			   coord.z < c_min.z || coord.z > c_max.z {
				convex_destroy(&h)
				h.planes = nil
				continue
			}

			ch, exists := vol.chunks[coord]
			if !exists {
				ch = new(CSG_Chunk, alloc)
				ch.coord = coord
				ch.aabb_min = h.aabb_min
				ch.aabb_max = h.aabb_max
				ch.destructible_hulls = make([dynamic]CSG_Convex, 0, 8, alloc)
				ch.indestructible_hulls = make([dynamic]CSG_Convex, 0, 4, alloc)
				ch.verts = make([dynamic]gfx.Vertex, 0, 64, alloc)
				ch.indices = make([dynamic]u32, 0, 128, alloc)
				ch.submeshes = make([dynamic]engine.Mesh_Submesh, 0, 2, alloc)
				ch.chunk_mesh_guid = make_chunk_procedural_guid(vol.owner, coord)
				ch.dirty_physics = true
				ch.dirty_gpu = true
				vol.chunks[coord] = ch
				_csg_has_unsynced_volumes = true
			} else {
				ch.aabb_min.x = min(ch.aabb_min.x, h.aabb_min.x)
				ch.aabb_min.y = min(ch.aabb_min.y, h.aabb_min.y)
				ch.aabb_min.z = min(ch.aabb_min.z, h.aabb_min.z)
				ch.aabb_max.x = max(ch.aabb_max.x, h.aabb_max.x)
				ch.aabb_max.y = max(ch.aabb_max.y, h.aabb_max.y)
				ch.aabb_max.z = max(ch.aabb_max.z, h.aabb_max.z)
			}
			touched_chunks[coord] = ch

			if e.destructible {
				append(&ch.destructible_hulls, h)
			} else {
				append(&ch.indestructible_hulls, h)
			}
			h.planes = nil
		}
		clear(&e.hulls)
	}

	// 5. Re-apply recorded craters ONLY to the dirty chunks
	if (.Preserve_Craters in vol.flags) && len(vol.recorded_blasts) > 0 && len(touched_chunks) > 0 {
		scorch := [4]u8{255, 255, 255, 255} if !engine.asset_guid_is_empty(vol.faker_cut_material_guid) else [4]u8{88, 80, 74, 255}
		use_vox := (vol.destruction_backend == .Lazy_Voxel_SDF && (vol.kind != .Ghoul_Bone))
		for rb in vol.recorded_blasts {
			rb_half := rb.local_half if (rb.has_stamp && (rb.local_half.x > 1e-4 || rb.local_half.y > 1e-4 || rb.local_half.z > 1e-4)) else [3]f32{rb.radius, rb.radius, rb.radius}
			rb_rot  := engine.quat_to_native(rb.local_rot) if (rb.has_stamp && linalg.length2(rb.local_rot) > 1e-4) else quaternion128(1)
			rb_jag  := rb.jaggedness if rb.has_stamp else csg_settings.blast_jaggedness
			rb_q    := rb.quality if rb.quality > 0 else u8(128)
			rb_r    := linalg.length(rb_half)
			b_min   := rb.local_pos - [3]f32{rb_r, rb_r, rb_r}
			b_max   := rb.local_pos + [3]f32{rb_r, rb_r, rb_r}
			if !aabb_overlaps(region_min, region_max, b_min, b_max, 0.25) do continue
			rb_col  := rb.color if rb.color.a > 0 else scorch
			rb_slot := rb.mat_slot if rb.mat_slot > 0 else 1
			if use_vox {
				blast_margin := max(0.25, vol.chunk_size / f32(CSG64_RES - 4) * 2.0)
				nbr_vox := make([dynamic]CSG_Convex, 0, 16, context.temp_allocator)
				for c_key, ch in touched_chunks {
					if len(ch.destructible_hulls) == 0 && ch.voxel_grid64 == nil do continue
					if !aabb_overlaps(ch.aabb_min, ch.aabb_max, b_min, b_max, blast_margin) do continue
					if ch.voxel_grid64 == nil {
						_csg_gather_neighbor_hulls(vol, c_key, ch, &nbr_vox)
						ch.voxel_grid64 = csg_voxel64_init_fcsg_from_hulls(ch.destructible_hulls[:], ch.aabb_min, ch.aabb_max, alloc, nbr_vox[:])
					}
					_ = csg_voxel64_carve_stamp(ch.voxel_grid64, rb.shape, rb.local_pos, rb_rot, rb_half, rb_q, rb.seed, rb_jag, rb_col, rb_slot)
				}
			} else {
				cutter, c_ok := _csg_make_recorded_blast_cutter(rb, rb_rot, rb_half, rb_q, rb_jag, rb_col, rb_slot, context.temp_allocator)
				if c_ok {
					dirty_min_ext, _ := _csg_clean_min_extent(vol)
					allow_vap := (vol.kind != .Ghoul_Bone)
					for _, ch in touched_chunks {
						if len(ch.destructible_hulls) == 0 do continue
						if !aabb_overlaps(ch.aabb_min, ch.aabb_max, b_min, b_max, 0.25) do continue
						convex_list_subtract(&ch.destructible_hulls, cutter, alloc, allow_vaporize = allow_vap, min_extent = dirty_min_ext)
					}
				}
			}
		}
		if use_vox {
			need_coarse_dirty := (.Dynamic_Rigidbody in vol.flags)
			if !need_coarse_dirty && vol.owner != {} {
				tw_d := engine.transform_world(vol.owner)
				if abs(tw_d.scale.x - 1.0) >= 1e-3 || abs(tw_d.scale.y - 1.0) >= 1e-3 || abs(tw_d.scale.z - 1.0) >= 1e-3 {
					need_coarse_dirty = true
				}
			}
			for _, ch in touched_chunks {
				if ch != nil && ch.voxel_grid64 != nil && ch.voxel_grid64.has_cuts {
					ch.coarse_hulls_dirty = true
					if need_coarse_dirty {
						_csg_ensure_chunk_coarse_hulls(ch, alloc)
					}
				}
			}
		}
	}

	// 6. Smart-clean & re-triangulate ONLY the touched dirty chunks!
	sun_vec := [3]f32{0, 0, 0}
	dirty_clean_min, _ := _csg_clean_min_extent(vol)
	white_vcol_t := _csg_vol_has_custom_material(vol)
	combined_hulls := make([dynamic]CSG_Convex, 0, 32, context.temp_allocator)
	neighbor_hulls := make([dynamic]CSG_Convex, 0, 32, context.temp_allocator)
	is_rendered_dirty := vol.volume_role == .Solid_Rendered
	for c_key, ch in touched_chunks {
		if is_rendered_dirty && ch.voxel_grid64 != nil && ch.voxel_grid64.has_cuts {
			if len(ch.indestructible_hulls) > 0 {
				_ = csg_clean_and_simplify_hulls(&ch.indestructible_hulls, alloc, dirty_clean_min)
			}
			csg_voxel64_triangulate_fcsg_chunk(ch.voxel_grid64, ch.indestructible_hulls[:], &ch.verts, &ch.indices, &ch.submeshes, sun_vec, white_vcol_t)
		} else {
			if len(ch.destructible_hulls) > 0 {
				_ = csg_clean_and_simplify_hulls(&ch.destructible_hulls, alloc, dirty_clean_min)
			}
			if len(ch.indestructible_hulls) > 0 {
				_ = csg_clean_and_simplify_hulls(&ch.indestructible_hulls, alloc, dirty_clean_min)
			}
			if is_rendered_dirty {
				clear(&combined_hulls)
				append(&combined_hulls, ..ch.destructible_hulls[:])
				append(&combined_hulls, ..ch.indestructible_hulls[:])
				_csg_gather_neighbor_hulls(vol, c_key, ch, &neighbor_hulls)
				csg_triangulate_hulls(combined_hulls[:], &ch.verts, &ch.indices, &ch.submeshes, sun_vec, neighbor_hulls[:], white_vcol_t)
			} else {
				clear(&ch.verts)
				clear(&ch.indices)
				clear(&ch.submeshes)
			}
		}
		ch.dirty_physics = true
		ch.dirty_gpu = is_rendered_dirty
		rebuilt_chunks += 1
	}

	if is_rendered_dirty {
		csg_volume_repack_gpu_mesh(vol)
		engine.world_sdf_mark_dirty()
	}
	vol.runtime_flags -= {.Has_Cached_Local_AABB}
	vol.runtime_flags += {.Compiled}
	return max(rebuilt_chunks, len(dirty_coords))
}

// Smart CSG Simplifier & Lazy Cleaner for an entire `CSGVolume`:
// Prunes degenerate/lingering sliver hulls, merges sibling split hulls, clips internal seam polygons,
// dissolves collinear vertices, and re-triangulates all chunks.
csg_volume_smart_clean_and_simplify :: proc(vol: ^CSGVolume) -> (cleaned_ops: int) {
	if vol == nil do return 0
	_csg_invalidate_async_jobs(vol)
	if (.Compiled not_in vol.runtime_flags) {
		csg_volume_rebuild(vol)
		return 1
	}
	prev_alloc := context.allocator
	alloc := runtime.default_allocator()
	context.allocator = alloc
	defer context.allocator = prev_alloc

	// Hold physics write lock while mutating live chunk voxel grids / hulls that
	// background raycasts (`_audio_occlusion_raycast_threadsafe`, EQS) may sample via zero-copy views.
	wlock := physics3d.physics_write_lock() if physics3d._state.world_ready else false
	defer if wlock do physics3d.physics_write_unlock(wlock)

	sun_vec := [3]f32{0, 0, 0}
	smart_clean_min, _ := _csg_clean_min_extent(vol)
	white_vcol_s := _csg_vol_has_custom_material(vol)
	combined_hulls := make([dynamic]CSG_Convex, 0, 32, context.temp_allocator)
	neighbor_hulls := make([dynamic]CSG_Convex, 0, 32, context.temp_allocator)

	is_rendered_s := vol.volume_role == .Solid_Rendered
	for c_key, ch in vol.chunks {
		if ch == nil do continue
		before_tris := len(ch.indices) / 3
		if is_rendered_s && ch.voxel_grid64 != nil && ch.voxel_grid64.has_cuts {
			csg_voxel64_prune_floating_crumbs(ch.voxel_grid64)
			ch.coarse_hulls_dirty = true
			need_coarse_sc := (.Dynamic_Rigidbody in vol.flags)
			if !need_coarse_sc && vol.owner != {} {
				tw_s := engine.transform_world(vol.owner)
				if abs(tw_s.scale.x - 1.0) >= 1e-3 || abs(tw_s.scale.y - 1.0) >= 1e-3 || abs(tw_s.scale.z - 1.0) >= 1e-3 {
					need_coarse_sc = true
				}
			}
			if need_coarse_sc {
				_csg_ensure_chunk_coarse_hulls(ch, alloc)
			}
			cleaned_ops += csg_clean_and_simplify_hulls(&ch.indestructible_hulls, alloc, smart_clean_min)
			csg_voxel64_triangulate_fcsg_chunk(ch.voxel_grid64, ch.indestructible_hulls[:], &ch.verts, &ch.indices, &ch.submeshes, sun_vec, white_vcol_s)
		} else {
			cleaned_ops += csg_clean_and_simplify_hulls(&ch.destructible_hulls, alloc, smart_clean_min)
			cleaned_ops += csg_clean_and_simplify_hulls(&ch.indestructible_hulls, alloc, smart_clean_min)
			if is_rendered_s {
				clear(&combined_hulls)
				append(&combined_hulls, ..ch.destructible_hulls[:])
				append(&combined_hulls, ..ch.indestructible_hulls[:])
				_csg_gather_neighbor_hulls(vol, c_key, ch, &neighbor_hulls)
				csg_triangulate_hulls(combined_hulls[:], &ch.verts, &ch.indices, &ch.submeshes, sun_vec, neighbor_hulls[:], white_vcol_s)
			} else {
				clear(&ch.verts)
				clear(&ch.indices)
				clear(&ch.submeshes)
			}
		}
		after_tris := len(ch.indices) / 3
		if before_tris != after_tris {
			cleaned_ops += abs(before_tris - after_tris)
		}
		ch.dirty_gpu = is_rendered_s
		ch.dirty_physics = true
	}
	if is_rendered_s {
		csg_volume_repack_gpu_mesh(vol)
	}
	csg_volume_sync_colliders_only(vol)
	return cleaned_ops
}

// Bakes the compiled `CSGVolume` into a standalone static `MeshFilter + MeshRenderer` GameObject
// in the active scene, unifying hulls across all chunks first so inter-chunk seam faces are 100% culled,
// coplanar polygons are merged, and pointless collinear vertices are dissolved!
csg_volume_bake_to_static_mesh :: proc(vol: ^CSGVolume) -> engine.Transform_Handle {
	if vol == nil do return {}
	w := engine.ctx_world()
	scene := engine.sm_scene_get_active()
	if w == nil || scene == nil do return {}
	if (.Compiled not_in vol.runtime_flags) {
		csg_volume_rebuild(vol)
	}

	all_verts := make([dynamic]gfx.Vertex, 0, 128, context.temp_allocator)
	all_inds  := make([dynamic]u32, 0, 256, context.temp_allocator)
	all_subs  := make([dynamic]engine.Mesh_Submesh, 0, 2, context.temp_allocator)

	has_carved_vox := false
	for _, ch in vol.chunks {
		if ch != nil && ch.voxel_grid64 != nil && ch.voxel_grid64.has_cuts && len(ch.verts) >= 3 && len(ch.indices) >= 3 {
			has_carved_vox = true
			break
		}
	}
	if has_carved_vox {
		// Preserve exact carved voxel crater geometry from chunk vertex buffers instead of uncarved hulls.
		for _, ch in vol.chunks {
			if ch == nil || len(ch.verts) < 3 || len(ch.indices) < 3 do continue
			v_base := u32(len(all_verts))
			append(&all_verts, ..ch.verts[:])
			for idx in ch.indices {
				append(&all_inds, v_base + idx)
			}
		}
		if len(all_inds) >= 3 {
			append(&all_subs, engine.Mesh_Submesh{first_index = 0, index_count = u32(len(all_inds))})
		}
	} else {
		// Gather all hulls across all chunks into one unified list and merge sibling chunk-split hulls
		// so baking `CSG -> Static Mesh` has ZERO internal seam polygons across chunk or boolean boundaries!
		unified_hulls := make([dynamic]CSG_Convex, 0, 32, context.temp_allocator)
		for _, ch in vol.chunks {
			if ch == nil do continue
			for h in ch.destructible_hulls {
				if len(h.planes) >= 4 {
					append(&unified_hulls, convex_clone(h, context.temp_allocator))
				}
			}
			for h in ch.indestructible_hulls {
				if len(h.planes) >= 4 {
					append(&unified_hulls, convex_clone(h, context.temp_allocator))
				}
			}
		}
		if len(unified_hulls) == 0 do return {}

		_ = csg_clean_and_simplify_hulls(&unified_hulls, context.temp_allocator)

		sun_vec := [3]f32{0, 0, 0}
		csg_triangulate_hulls(unified_hulls[:], &all_verts, &all_inds, &all_subs, sun_vec, nil, _csg_vol_has_custom_material(vol))
	}
	if len(all_verts) < 3 || len(all_inds) < 3 do return {}

	tw := engine.transform_world(vol.owner)
	root_h := engine.Transform_Handle(scene.root.handle)
	src_name := "Baked_CSG_Mesh"
	if ot := engine.pool_get(&w.transforms, engine.Handle(vol.owner)); ot != nil && len(ot.name) > 0 {
		src_name = strings.concatenate({ot.name, "_Baked"}, context.temp_allocator)
	}
	new_h := engine.transform_new(src_name, root_h)
	engine.transform_ensure_unique_name(new_h)
	if nt := engine.pool_get(&w.transforms, engine.Handle(new_h)); nt != nil {
		nt.position = tw.position
		nt.rotation = tw.rotation
		nt.scale    = tw.scale
		if len(nt.name) > 0 do src_name = nt.name
	}

	m_guid: engine.Asset_GUID
	if len(engine.asset_db.root_path) > 0 {
		_, disk_guid, saved_ok := engine.mesh_save_glb_to_project(src_name, all_verts[:], all_inds[:], context.temp_allocator)
		if !saved_ok || engine.asset_guid_is_empty(disk_guid) {
			engine.transform_destroy(new_h)
			return {}
		}
		m_guid = disk_guid
	} else {
		m_guid = make_procedural_guid(new_h, 0x4241_4B45)
		engine.mesh_upsert_procedural(m_guid, all_verts[:], all_inds[:], nil, keep_cpu_buffers = true)
	}

	_, mf_ptr := engine.transform_add_comp(new_h, .MeshFilter)
	mf := cast(^engine.MeshFilter)mf_ptr
	_, mr_ptr := engine.transform_add_comp(new_h, .MeshRenderer)
	mr := cast(^engine.MeshRenderer)mr_ptr
	if mr != nil do mr.cast_shadows = true
	if mf != nil {
		mf.mesh = engine.PPtr{guid = m_guid, local_id = 0}
	}
	scene.dirty = true
	return new_h
}
