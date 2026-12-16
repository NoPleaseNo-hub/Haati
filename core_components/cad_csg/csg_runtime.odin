package cad_csg

// Core CAD/CSG project settings, procedural GUIDs, GPU mesh repacking, render collectors & WorldSDF/DDGI providers.

import "base:runtime"
import "core:encoding/endian"
import "core:fmt"
import "core:math"
import "core:math/linalg"
import "core:strings"
import engine "haati:engine"
import gfx "haati:engine/gfx"
import physics3d "haati:packages/physics3d"
import sdf "haati:packages/physics_sdf"

// ============================================================================
// PROJECT SETTINGS (`Edit -> Project Settings -> CAD & Destructible CSG`)
// ============================================================================

CAD_CSG_Settings :: struct {
	async_destruction_worker:      bool, // Offloads boolean crater carving + SDF collision sync to background worker thread
	max_chunk_swaps_per_tick:      i32,
	blast_jaggedness:              f32,
	blast_fx_duration_sec:         f32,

	// Configurable & Disableable CAD Mode Keybindings (never active outside CAD mode or while holding RMB!)
	enable_all_keybindings:        bool, // Master toggle to enable/disable all CAD keyboard shortcuts
	enable_transform_tool_hotkeys: bool, // Q/W/E/R/T tool switching (only in CAD mode, never in Play mode or RMB fly)
	enable_subtool_number_hotkeys: bool, // 1/2/3/4 sub-tool & vertex/edge/face mode hotkeys
	enable_axis_lock_hotkeys:      bool, // X/Y/Z/N/G axis constraint & boolean flip hotkeys
	enable_modeling_op_hotkeys:    bool, // Shift+E Extrude, I Inset, B Bevel/Blast, O Pivot, A Select All, [ ] Radius

	// Persisted Scene3D CAD Rail & Popover Drawer Layout (0 = Left, 1 = Right, 2 = Floating)
	cad_dock_side:                 u8   `inspect:"-"`,
	cad_drawer_width:              f32  `inspect:"-"`,
	cad_drawer_pinned:             bool `inspect:"-"`,
	cad_float_x:                   f32  `inspect:"-"`,
	cad_float_y:                   f32  `inspect:"-"`,
}

@(project_settings={name="CAD & Destructible CSG"})
csg_settings := CAD_CSG_Settings{
	async_destruction_worker      = true,
	max_chunk_swaps_per_tick      = 4,
	blast_jaggedness              = 0.14,
	blast_fx_duration_sec         = 0.45,
	enable_all_keybindings        = true,
	enable_transform_tool_hotkeys = true,
	enable_subtool_number_hotkeys = true,
	enable_axis_lock_hotkeys      = true,
	enable_modeling_op_hotkeys    = true,
	cad_dock_side                 = 0,
	cad_drawer_width              = 336.0,
	cad_drawer_pinned             = false,
	cad_float_x                   = 0.02,
	cad_float_y                   = 0.12,
}
// Deterministic procedural mesh GUID from a Transform_Handle and salt
make_procedural_guid :: proc(tH: engine.Transform_Handle, salt: u32 = 0) -> engine.Asset_GUID {
	raw: [16]u8
	h_bits := transmute(u64)tH
	// Prefix "CSG!"
	raw[0] = 0x43
	raw[1] = 0x53
	raw[2] = 0x47
	raw[3] = 0x21
	_ = endian.put_u64(raw[4:12], .Little, h_bits)
	_ = endian.put_u32(raw[12:16], .Little, salt)
	return engine.Asset_GUID(raw)
}

// Deterministic per-chunk procedural GPU mesh GUID from the owner Transform_Handle and 3D chunk coordinate.
// Bijective 10-bit packing across [-512..511]^3 (bit 31 set so 100% disjoint from volume salts 0..10, 'BAKE', 'MESH', 'STAT').
make_chunk_procedural_guid :: proc(tH: engine.Transform_Handle, coord: [3]i32) -> engine.Asset_GUID {
	salt: u32
	if coord.x >= -512 && coord.x <= 511 &&
	   coord.y >= -512 && coord.y <= 511 &&
	   coord.z >= -512 && coord.z <= 511 {
		ux := u32(coord.x + 512) & 0x3FF
		uy := u32(coord.y + 512) & 0x3FF
		uz := u32(coord.z + 512) & 0x3FF
		salt = u32(0x8000_0000) | (ux << 20) | (uy << 10) | uz
	} else {
		h := u32(coord.x) * 0x9E37_79B1 ~ u32(coord.y) * 0x85EB_CA77 ~ u32(coord.z) * 0xC2B2_AE3D
		h = (h ~ (h >> 16)) * 0x7FEB_352D
		h = (h ~ (h >> 15)) * 0x846C_A68B
		h = h ~ (h >> 16)
		salt = u32(0x8000_0000) | (h & 0x7FFF_FFFF)
	}
	return make_procedural_guid(tH, salt)
}

// ============================================================================
// CHUNK & VOLUME MEMORY MANAGEMENT
// ============================================================================

@(private = "package")
_csg_remove_sdf_body :: proc(bid: ^physics3d.BodyID) {
	if bid == nil || !physics3d.is_body_valid(bid^) do return
	wlock := physics3d.physics_write_lock()
	defer physics3d.physics_write_unlock(wlock)
	if physics3d._state.world_ready && physics3d._state.world != nil {
		delete_key(&physics3d._state.body_owner, bid^)
		sdf.sdf_remove_body(physics3d._state.world, physics3d.body_id_to_sdf(bid^))
	}
	bid^ = 0
}

@(private = "package")
_chunk_free :: proc(chunk: ^CSG_Chunk, destroy_physics_body := true) {
	if chunk == nil do return
	// CRITICAL: Remove SDF body BEFORE freeing `chunk.voxel_grid64` so no dangling view pointer remains!
	if destroy_physics_body {
		_csg_remove_sdf_body(&chunk.static_body)
	} else {
		chunk.static_body = 0
	}
	for &h in chunk.destructible_hulls do convex_destroy(&h)
	delete(chunk.destructible_hulls)
	for &h in chunk.indestructible_hulls do convex_destroy(&h)
	delete(chunk.indestructible_hulls)
	if chunk.voxel_grid64 != nil {
		csg_voxel64_free(chunk.voxel_grid64)
		chunk.voxel_grid64 = nil
	}
	delete(chunk.verts)
	delete(chunk.indices)
	delete(chunk.submeshes)
	if !engine.asset_guid_is_empty(chunk.chunk_mesh_guid) {
		engine.mesh_remove_procedural(chunk.chunk_mesh_guid)
		chunk.chunk_mesh_guid = {}
	}
	free(chunk, runtime.default_allocator())
}

csg_volume_free_runtime :: proc(vol: ^CSGVolume, clear_recorded_blasts := false, keep_faker_visual_cache := false) {
	if vol == nil do return
	_csg_invalidate_async_jobs(vol)
	prev_alloc := context.allocator
	context.allocator = runtime.default_allocator()
	defer context.allocator = prev_alloc

	if vol.chunks != nil {
		for _, ch in vol.chunks {
			_chunk_free(ch, true)
		}
		delete(vol.chunks)
		vol.chunks = nil
	}
	if vol.brush_aabbs != nil {
		delete(vol.brush_aabbs)
		vol.brush_aabbs = nil
	}
	if clear_recorded_blasts && vol.recorded_blasts != nil {
		delete(vol.recorded_blasts)
		vol.recorded_blasts = nil
	}
	if fk := csg_faker(vol); fk != nil {
		if clear_recorded_blasts && fk.slice_planes != nil {
			delete(fk.slice_planes)
			fk.slice_planes = nil
		}
	}
	if clear_recorded_blasts && vol.soft_deform_stamps != nil {
		delete(vol.soft_deform_stamps)
		vol.soft_deform_stamps = nil
	}
	if vol.owner != {} {
		csg_gpu_deform_free_volume(vol.owner)
		if !keep_faker_visual_cache {
			for g in ([2]engine.Asset_GUID{
				make_faker_clipped_guid(vol.owner),
				make_faker_cut_cap_guid(vol.owner),
			}) {
				if !engine.asset_guid_is_empty(g) {
					engine.mesh_remove_procedural(g)
				}
			}
		}
	}
	_csg_remove_sdf_body(&vol.faker_static_body)
	_csg_remove_sdf_body(&vol.dynamic_body)
	if fk := csg_faker(vol); fk != nil && fk.cut_grid64 != nil {
		csg_voxel64_free(fk.cut_grid64)
		fk.cut_grid64 = nil
	}
	if !engine.asset_guid_is_empty(vol.mesh_guid) {
		engine.mesh_remove_procedural(vol.mesh_guid)
		vol.mesh_guid = {}
	}
	vol.runtime_flags -= {.Compiled}
	vol.runtime_flags -= {.GPU_Dirty}
	vol.runtime_flags -= {.Deform_GPU_Dirty}
	_csg_mark_world_sdf_dirty()
	if w := engine.ctx_world(); w != nil && physics3d._state.world_ready {
		vol.physics_world_id  = w.id
		vol.physics_world_gen = physics3d._state.world_generation
	} else {
		vol.physics_world_id  = 0
		vol.physics_world_gen = 0
	}
	_csg_has_unsynced_volumes = true
}

// ============================================================================
// LOCK-FREE OFF-THREAD CONVEX SIMPLEX VALIDATION
// ============================================================================

// Verifies that `pts` form a non-degenerate 3D volume (bounding box >= 3cm and non-coplanar)
// before building an `SDF_Convex_Proxy`.
@(private = "file")
_points_form_3d_simplex :: proc(pts: [][3]f32) -> bool {
	if len(pts) < 4 do return false
	lo := pts[0]
	hi := pts[0]
	for p in pts[1:] {
		lo.x = min(lo.x, p.x); lo.y = min(lo.y, p.y); lo.z = min(lo.z, p.z)
		hi.x = max(hi.x, p.x); hi.y = max(hi.y, p.y); hi.z = max(hi.z, p.z)
	}
	ext := hi - lo
	if ext.x < 0.025 || ext.y < 0.025 || ext.z < 0.025 do return false

	p0 := pts[0]
	// Find furthest point p1
	p1 := p0
	best_d2: f32 = 0
	for p in pts[1:] {
		d2 := linalg.length2(p - p0)
		if d2 > best_d2 {
			best_d2 = d2
			p1 = p
		}
	}
	if best_d2 < 1e-4 do return false
	dir1 := linalg.normalize0(p1 - p0)

	// Find point p2 furthest from line (p0, dir1)
	p2 := p0
	best_line_d2: f32 = 0
	for p in pts[1:] {
		v := p - p0
		perp := v - dir1 * linalg.dot(v, dir1)
		d2 := linalg.length2(perp)
		if d2 > best_line_d2 {
			best_line_d2 = d2
			p2 = p
		}
	}
	if best_line_d2 < 1e-4 do return false
	plane_n := linalg.normalize0(linalg.cross(p1 - p0, p2 - p0))

	// Ensure at least one point lies >= 1.5cm off the plane (p0, p1, p2)
	for p in pts[1:] {
		if abs(linalg.dot(p - p0, plane_n)) >= 0.015 {
			return true
		}
	}
	return false
}

@(private = "package")
_csg_hull_to_sdf_proxy :: proc(
	h:             CSG_Convex,
	scale:         [3]f32,
	deform_stamps: []CSG_Soft_Deform_Stamp,
	alloc:         runtime.Allocator,
) -> ^sdf.SDF_Convex_Proxy {
	unit_scale := abs(scale.x - 1.0) < 1e-3 && abs(scale.y - 1.0) < 1e-3 && abs(scale.z - 1.0) < 1e-3
	if len(deform_stamps) == 0 && unit_scale && len(h.planes) >= 4 {
		planes := make([][4]f32, len(h.planes), context.temp_allocator)
		for pl, pi in h.planes {
			planes[pi] = {pl.normal.x, pl.normal.y, pl.normal.z, pl.dist}
		}
		return sdf.sdf_convex_proxy_from_planes(planes, alloc)
	}
	pts := make([dynamic][3]f32, 0, 32, context.temp_allocator)
	convex_extract_vertices(h, &pts)
	if len(deform_stamps) > 0 {
		for &p in pts {
			dp, _ := csg_eval_soft_deform_offset(deform_stamps, p)
			p = (p + dp) * scale
		}
	} else {
		for &p in pts do p *= scale
	}
	if !_points_form_3d_simplex(pts[:]) do return nil
	return sdf.sdf_convex_proxy_from_points(pts[:], alloc)
}

// ============================================================================
// VOLUME COMPILATION, PROJECTED PLANAR SHADOWS & RENDER COLLECTOR
// ============================================================================

@(private = "package")
_ensure_volume_guids :: proc(vol: ^CSGVolume) {
	if vol == nil || vol.owner == {} do return
	if engine.asset_guid_is_empty(vol.mesh_guid) {
		vol.mesh_guid = make_procedural_guid(vol.owner, 0)
	}
	// If a legacy scene attached a MeshFilter with a transient "CSG!" GUID, clear it
	// so `_collect_mesh_renderers` never attempts a failed disk lookup on `library/`.
	w := engine.ctx_world()
	if w != nil && engine.pool_valid(&w.transforms, engine.Handle(vol.owner)) {
		if _, mf := engine.transform_get_comp(vol.owner, engine.MeshFilter); mf != nil {
			raw := transmute([16]u8)mf.mesh.guid
			if raw[0] == 0x43 && raw[1] == 0x53 && raw[2] == 0x47 && raw[3] == 0x21 {
				mf.mesh.guid = {}
			}
		}
	}
}
// Repacks all chunks' cached vertex and index arrays into `vol.mesh_guid` (shadows use the GPU shadow atlas).
// Safe to call during `csg_render_collector` (before draw calls are encoded for the frame)
// or in headless unit tests.
csg_volume_upload_gpu_now :: proc(vol: ^CSGVolume) {
	if vol == nil || vol.owner == {} do return
	_ensure_volume_guids(vol)
	any_chunk_dirty := false
	has_nonempty_chunk := false

	total_v := 0
	total_i := 0
	has_deform := ((.Soft_Deform in vol.flags) && len(vol.soft_deform_stamps) > 0) || (.Deform_Debug_Heatmap in vol.runtime_flags)
	skip_hidden_outer_upload := gfx.device() != nil && (vol.kind == .Faker_Mesh) && (.Faker_Hide_Outer_Shell in vol.flags) &&
	                            !engine.asset_guid_is_empty(csg_faker_mesh_guid(vol)) && !has_deform
	for coord, ch in vol.chunks {
		if engine.asset_guid_is_empty(ch.chunk_mesh_guid) {
			ch.chunk_mesh_guid = make_chunk_procedural_guid(vol.owner, coord)
		}
		if len(ch.verts) > 0 && len(ch.indices) > 0 {
			has_nonempty_chunk = true
		}
		if skip_hidden_outer_upload {
			ch.dirty_gpu = false
		} else if ch.dirty_gpu || !engine.mesh_is_cached(ch.chunk_mesh_guid) {
			if len(ch.verts) > 0 && len(ch.indices) > 0 {
				up_ok := false
				if has_deform && gfx.device() != nil {
					up_ok = csg_gpu_deform_upload_and_dispatch(vol, ch.chunk_mesh_guid, ch.verts[:], ch.indices[:], ch.submeshes[:], mark_sdf_dirty = (.Dynamic_Rigidbody not_in vol.flags))
				}
				if !up_ok {
					csg_gpu_deform_free_guid(ch.chunk_mesh_guid)
					upload_verts: []gfx.Vertex            = ch.verts[:]
					upload_inds:  []u32                   = ch.indices[:]
					upload_subs:  []engine.Mesh_Submesh   = ch.submeshes[:]
					if has_deform {
						upload_verts, upload_inds, upload_subs = csg_tessellate_and_deform_mesh(vol, ch.verts[:], ch.indices[:], ch.submeshes[:], context.temp_allocator)
					}
					_, up_ok = engine.mesh_upsert_procedural(ch.chunk_mesh_guid, upload_verts, upload_inds, upload_subs, keep_cpu_buffers = false, mark_sdf_dirty = (.Dynamic_Rigidbody not_in vol.flags))
				}
				if up_ok {
					ch.dirty_gpu = false
				} else {
					ch.dirty_gpu = true
					any_chunk_dirty = true
				}
			} else {
				csg_gpu_deform_free_guid(ch.chunk_mesh_guid)
				if engine.mesh_is_cached(ch.chunk_mesh_guid) {
					engine.mesh_remove_procedural(ch.chunk_mesh_guid)
				}
				ch.dirty_gpu = false
			}
		}
		total_v += len(ch.verts)
		total_i += len(ch.indices)
	}
	csg_set_rflag(vol, .GPU_Dirty, any_chunk_dirty)
	vol.runtime_flags -= {.Deform_GPU_Dirty}

	if skip_hidden_outer_upload {
		_upload_faker_clipped_meshes_now(vol)
		if fk := csg_faker(vol); fk != nil do fk.stale_pivot_offset = {}
		vol.runtime_flags -= {.Faker_Hide_Until_Clipped}
		if .Faker_Hold_Physics in vol.runtime_flags {
			vol.runtime_flags -= {.Faker_Hold_Physics}
			csg_volume_sync_colliders_only(vol)
		}
		if engine.mesh_is_cached(vol.mesh_guid) {
			engine.mesh_remove_procedural(vol.mesh_guid, (.Dynamic_Rigidbody not_in vol.flags))
		}
		return
	}

	// Build clipped Faker CSG inner mesh (`A` inside `B`) and interior cut cap (`B` inside `A`)!
	_upload_faker_clipped_meshes_now(vol)
	if fk := csg_faker(vol); fk != nil do fk.stale_pivot_offset = {}
	vol.runtime_flags -= {.Faker_Hide_Until_Clipped}
	if .Faker_Hold_Physics in vol.runtime_flags {
		vol.runtime_flags -= {.Faker_Hold_Physics}
		csg_volume_sync_colliders_only(vol)
	}

	// Per-chunk meshes uploaded cleanly: skip duplicate unified `vol.mesh_guid` repack & GPU upload.
	if !any_chunk_dirty && has_nonempty_chunk {
		if engine.mesh_is_cached(vol.mesh_guid) {
			engine.mesh_remove_procedural(vol.mesh_guid, (.Dynamic_Rigidbody not_in vol.flags))
		}
		return
	}

	if total_v == 0 || total_i == 0 {
		if engine.mesh_is_cached(vol.mesh_guid) {
			engine.mesh_remove_procedural(vol.mesh_guid, (.Dynamic_Rigidbody not_in vol.flags))
		}
		return
	}

	all_verts := make([dynamic]gfx.Vertex, 0, total_v, context.temp_allocator)
	all_indices := make([dynamic]u32, 0, total_i, context.temp_allocator)
	all_submeshes := make([dynamic]engine.Mesh_Submesh, 0, 2, context.temp_allocator)

	Chunk_Base :: struct {
		ch:     ^CSG_Chunk,
		base_v: u32,
	}
	chunk_bases := make([dynamic]Chunk_Base, 0, len(vol.chunks), context.temp_allocator)
	for _, ch in vol.chunks {
		if len(ch.verts) == 0 || len(ch.indices) == 0 do continue
		bv := u32(len(all_verts))
		if has_deform {
			def_v, _, _ := csg_build_deformed_vertex_buffer(vol, ch.verts[:], context.temp_allocator)
			append(&all_verts, ..def_v[:])
		} else {
			append(&all_verts, ..ch.verts[:])
		}
		append(&chunk_bases, Chunk_Base{ch = ch, base_v = bv})
	}

	max_slots := 2
	for cb in chunk_bases {
		if len(cb.ch.submeshes) > max_slots {
			max_slots = min(len(cb.ch.submeshes), 8)
		}
	}

	for slot in 0 ..< max_slots {
		first_idx := u32(len(all_indices))
		for cb in chunk_bases {
			if slot >= len(cb.ch.submeshes) do continue
			sub := cb.ch.submeshes[slot]
			for k in 0 ..< sub.index_count {
				orig_idx := cb.ch.indices[sub.first_index + k]
				append(&all_indices, cb.base_v + orig_idx)
			}
		}
		count := u32(len(all_indices)) - first_idx
		append(&all_submeshes, engine.Mesh_Submesh{
			first_index = first_idx,
			index_count = count,
		})
	}
	for len(all_submeshes) > 0 && all_submeshes[len(all_submeshes) - 1].index_count == 0 {
		pop(&all_submeshes)
	}

	engine.mesh_upsert_procedural(vol.mesh_guid, all_verts[:], all_indices[:], all_submeshes[:], keep_cpu_buffers = false, mark_sdf_dirty = (.Dynamic_Rigidbody not_in vol.flags))
}

// Marks the volume's GPU mesh dirty so `csg_render_collector` uploads it safely before the next render pass
// (or uploads immediately in headless tests where `gfx.device() == nil`).
csg_volume_repack_gpu_mesh :: proc(vol: ^CSGVolume) {
	if vol == nil || vol.owner == {} do return
	_ensure_volume_guids(vol)
	vol.runtime_flags += {.GPU_Dirty}
	if fk := csg_faker(vol); fk != nil do fk.async_clip_gen = _csg_next_async_gen()
	vol.runtime_flags -= {.Faker_Async_In_Flight}
	if gfx.device() == nil {
		csg_volume_upload_gpu_now(vol)
	}
}

// Self-contained `Render_Collector` for `CSGVolume` (registered at `ImportersInit`).
// Ensures every `CSGVolume` is compiled, uploaded, and rendered in Edit Mode, Play Mode,
// after Undo/Redo, and after Scene Reloads without fragile fake `MeshFilter` disk GUIDs!
@(phase={key=engine.Phase.ImportersInit, order=4})
csg_render_collector_init :: proc() {
	@(static) registered := false
	if registered do return
	registered = true
	engine.render_register_collector(_collect_csg_volumes)
	engine.nav_register_geometry_provider(_csg_nav_geometry_provider)
	engine.world_sdf_register_csg_collector(_csg_world_sdf_collector)
	engine.world_sdf_register_csg_cut_collector(_csg_world_sdf_cut_collector)
	engine.world_sdf_register_csg_hash_provider(_csg_world_sdf_hash_provider)
	engine.ddgi_register_emissive_collector(_csg_ddgi_emissive_collector)
	engine.playtest_capture_register_csg_provider(_playtest_csg_count, _playtest_csg_report)
	engine.entity_register_surface_tag_hook(_csg_resolve_surface_tag)
	engine.entity_register_bounds_hook(_csg_resolve_world_bounds)
	engine.asset_pipeline_add_reimport_hook(_csg_on_mesh_reimported)
}

csg_volume_invalidate_faker_physics :: proc(vol: ^CSGVolume) {
	if vol == nil do return
	_csg_invalidate_async_jobs(vol)
	if fk := csg_faker(vol); fk != nil {
		fk.async_clip_gen = _csg_next_async_gen()
		fk.physics_guid = {}
		if fk.cut_grid64 != nil {
			wlock := physics3d.physics_write_lock()
			csg_voxel64_free(fk.cut_grid64)
			fk.cut_grid64 = nil
			physics3d.physics_write_unlock(wlock)
		}
	}
	vol.runtime_flags -= {.Faker_Async_In_Flight, .Compiled}
	vol.runtime_flags += {.GPU_Dirty}
	_csg_remove_sdf_body(&vol.faker_static_body)
	_csg_remove_sdf_body(&vol.dynamic_body)
	if vol.owner != {} {
		engine.mesh_remove_procedural(make_faker_clipped_guid(vol.owner))
		engine.mesh_remove_procedural(make_faker_cut_cap_guid(vol.owner))
	}
	_csg_mark_world_sdf_dirty()
	_csg_has_unsynced_volumes = true
}

@(private = "file")
_csg_invalidate_faker_volumes_in_world :: proc(w: ^engine.World, mesh_guid: engine.Asset_GUID, doomed_bms: []^sdf.SDF_Brickmap) {
	if w == nil do return
	pool := csg_volumes(w)
	if pool == nil do return
	it := engine.pool_iterator(pool)
	for vol, _ in engine.pool_next(&it) {
		fk := csg_faker(vol)
		if fk == nil do continue
		bm_match := false
		if fk.cut_grid64 != nil && fk.cut_grid64.mesh_sdf != nil {
			for dbm in doomed_bms {
				if fk.cut_grid64.mesh_sdf == dbm {
					bm_match = true
					break
				}
			}
		}
		if !bm_match && fk.mesh_guid != mesh_guid && fk.physics_guid != mesh_guid do continue
		csg_volume_invalidate_faker_physics(vol)
	}
}

@(private = "file")
_csg_on_mesh_reimported :: proc(mesh_guid: engine.Asset_GUID) {
	if engine.asset_guid_is_empty(mesh_guid) do return
	doomed := csg_faker_mesh_sdf_cache_extract_for_guid(mesh_guid, context.temp_allocator)
	w := engine.ctx_world()
	_csg_invalidate_faker_volumes_in_world(w, mesh_guid, doomed[:])
	if physics3d._state.current_world != nil && physics3d._state.current_world != w {
		_csg_invalidate_faker_volumes_in_world(physics3d._state.current_world, mesh_guid, doomed[:])
	}
	csg_faker_mesh_sdf_cache_destroy_list(doomed[:])
	csg_faker_src_cache_invalidate(mesh_guid)
}

@(private = "file")
_csg_resolve_surface_tag :: proc(ent: engine.Transform_Handle) -> engine.Gameplay_Tag {
	if ent == {} do return engine.GAMEPLAY_TAG_NONE
	_, vol := engine.transform_get_comp(ent, CSGVolume)
	if vol == nil do return engine.GAMEPLAY_TAG_NONE
	if vol.surface_tag != "" {
		return engine.gameplay_tag_make(vol.surface_tag)
	}
	if vol.custom_material_guid != {} {
		if mat, ok := engine.material_load(vol.custom_material_guid); ok && mat != nil && mat.surface_tag != "" {
			return engine.gameplay_tag_make(mat.surface_tag)
		}
	}
	if vol.kind == .Faker_Mesh {
		if fmat := csg_faker_material_guid(vol); fmat != {} {
			if mat, ok := engine.material_load(fmat); ok && mat != nil && mat.surface_tag != "" {
				return engine.gameplay_tag_make(mat.surface_tag)
			}
		}
	}
	return engine.GAMEPLAY_TAG_NONE
}

@(private = "file")
_csg_resolve_world_bounds :: proc(ent: engine.Transform_Handle) -> (center: [3]f32, radius: f32, ok: bool) {
	if ent == {} do return {}, 0, false
	_, vol := engine.transform_get_comp(ent, CSGVolume)
	if vol == nil do return {}, 0, false
	tw := engine.transform_world(ent)
	lmin := [3]f32{1e18, 1e18, 1e18}
	lmax := [3]f32{-1e18, -1e18, -1e18}
	has_b := false
	if .Has_Cached_Local_AABB in vol.runtime_flags {
		lmin = vol.cached_local_aabb_min
		lmax = vol.cached_local_aabb_max
		has_b = true
	} else {
		for b in vol.brushes {
			if b.op != .Add do continue
			h := b.size * 0.5
			lmin = {min(lmin.x, b.center.x - h.x), min(lmin.y, b.center.y - h.y), min(lmin.z, b.center.z - h.z)}
			lmax = {max(lmax.x, b.center.x + h.x), max(lmax.y, b.center.y + h.y), max(lmax.z, b.center.z + h.z)}
			has_b = true
		}
	}
	if !has_b do return tw.position, max(abs(tw.scale.x), max(abs(tw.scale.y), abs(tw.scale.z))) * 0.5, true
	lctr := (lmin + lmax) * 0.5
	lhalf := (lmax - lmin) * 0.5
	m := engine.trs_matrix(tw.position, tw.rotation, tw.scale)
	wc := m * [4]f32{lctr.x, lctr.y, lctr.z, 1.0}
	sx := abs(m[0, 0]) * lhalf.x + abs(m[0, 1]) * lhalf.y + abs(m[0, 2]) * lhalf.z
	sy := abs(m[1, 0]) * lhalf.x + abs(m[1, 1]) * lhalf.y + abs(m[1, 2]) * lhalf.z
	sz := abs(m[2, 0]) * lhalf.x + abs(m[2, 1]) * lhalf.y + abs(m[2, 2]) * lhalf.z
	return wc.xyz, max(math.sqrt(sx*sx + sy*sy + sz*sz), 0.25), true
}

@(private = "file")
_playtest_csg_count :: proc() -> int {
	w := engine.ctx_world()
	if w == nil do return 0
	return csg_volumes(w).count
}

@(private = "file")
_playtest_csg_report :: proc(allocator := context.temp_allocator) -> string {
	b := strings.builder_make(0, 512, allocator)
	w := engine.ctx_world()
	if w == nil {
		strings.write_string(&b, "[CSG] no active world\n")
		return strings.to_string(b)
	}
	vols := csg_volumes(w)
	total, dyn_n, fmesh_n, sliced_n, spheres_n := 0, 0, 0, 0, 0
	sw := physics3d.physics_world_sdf()
	it := engine.pool_iterator(vols)
	for vol, _ in engine.pool_next(&it) {
		if !vol.enabled do continue
		total += 1
		if (.Dynamic_Rigidbody in vol.flags) do dyn_n += 1
		if (vol.kind == .Faker_Mesh) do fmesh_n += 1
		if (.Has_Been_Sliced in vol.flags) do sliced_n += 1
		if sw != nil && physics3d.is_body_valid(vol.dynamic_body) {
			sid := physics3d.body_id_to_sdf(vol.dynamic_body)
			if sdf.sdf_body_is_valid(sw, sid) && sw.bodies[sid].shape.kind == .Sphere {
				spheres_n += 1
			}
		}
	}
	fmt.sbprintf(&b, "[CSG] volumes=%d dynamic=%d fmesh=%d sliced=%d sphere_colliders=%d debris_ring=%d/%d\n",
		total, dyn_n, fmesh_n, sliced_n, spheres_n, len(_sliced_debris_ring), MAX_SLICED_DEBRIS_VOLUMES)
	return strings.to_string(b)
}

@(private = "file")
_csg_world_sdf_hash_provider :: proc() -> u64 {
	w := engine.ctx_world()
	if w == nil do return 0
	q_hash :: #force_inline proc(v: f32) -> u64 {
		return u64(i64(math.round(v * 20.0)))
	}
	h := u64(0x9e3779b97f4a7c15)
	it := engine.pool_iterator(csg_volumes(w))
	for vol, _ in engine.pool_next(&it) {
		if !vol.enabled || (.Dynamic_Rigidbody in vol.flags) || vol.volume_role != .Solid_Rendered do continue
		h = h * 1315423911 + u64(vol.owner.index) * 31 + u64(vol.owner.generation)
		flags := (vol.enabled ? u64(1) : u64(0)) | (((.Dynamic_Rigidbody in vol.flags) ? u64(2) : u64(0))) | (((.Compiled in vol.runtime_flags) ? u64(4) : u64(0)))
		h ~= flags * 2654435761
		m0 := transmute([2]u64)vol.custom_material_guid
		fmat_g := csg_faker_material_guid(vol)
		m1 := transmute([2]u64)fmat_g
		h ~= m0[0] * 17 ~ m0[1] * 31 ~ m1[0] * 13 ~ m1[1] * 7
		h = h * 1315423911 + u64(len(vol.brushes)) * 19349663
		for &b in vol.brushes {
			h ~= u64(b.op) * 131 ~ u64(b.primitive) * 257
			h ~= q_hash(b.center.x) * 53 ~ q_hash(b.center.y) * 59 ~ q_hash(b.center.z) * 61
			h ~= q_hash(b.size.x) * 67 ~ q_hash(b.size.y) * 71 ~ q_hash(b.size.z) * 73
		}
		tw := engine.transform_world(vol.owner)
		h ~= q_hash(tw.position.x) * 73856093
		h ~= q_hash(tw.position.y) * 19349663
		h ~= q_hash(tw.position.z) * 83492791
		h ~= q_hash(tw.rotation.x) * 11 ~ q_hash(tw.rotation.y) * 19 ~ q_hash(tw.rotation.z) * 29 ~ q_hash(tw.rotation.w) * 37
		h ~= q_hash(tw.scale.x) * 41 ~ q_hash(tw.scale.y) * 43 ~ q_hash(tw.scale.z) * 47
		h = h * 1315423911 + u64(len(vol.recorded_blasts)) * 2654435761
		for rb in vol.recorded_blasts {
			h ~= q_hash(rb.local_pos.x) * 101 ~ q_hash(rb.local_pos.y) * 103 ~ q_hash(rb.local_pos.z) * 107
			h ~= q_hash(rb.radius) * 109 ~ u64(rb.seed) * 113
		}
	}
	return h
}

@(private = "file")
_csg_ddgi_emissive_collector :: proc(cam_pos: [3]f32, out: ^[dynamic]engine.DDGI_Emissive_Sample) {
	w := engine.ctx_world()
	if w == nil || out == nil do return
	it := engine.pool_iterator(csg_volumes(w))
	for vol, _ in engine.pool_next(&it) {
		if !vol.enabled || vol.volume_role != .Solid_Rendered do continue
		if !engine.transform_active_in_hierarchy(vol.owner) do continue
		tw := engine.transform_world(vol.owner)
		pos := tw.position
		if linalg.length2(pos - cam_pos) > 48.0 * 48.0 do continue

		max_p := f32(0.0)
		best_col := [3]f32{1, 1, 1}
		_check_mat :: proc(mguid: engine.Asset_GUID, best: ^f32, bcol: ^[3]f32) {
			if mguid == {} do return
			if m, mok := &engine.material_cache[mguid]; mok && m.emission_intensity > best^ {
				best^ = m.emission_intensity
				em_c := m.emission_color
				if em_c == {0, 0, 0} {
					em_c = {m.color.r, m.color.g, m.color.b}
				}
				bcol^ = engine.srgb_to_linear_rgb(em_c)
			}
		}
		fmat_ddgi := csg_faker_material_guid(vol)
		_check_mat(vol.custom_material_guid, &max_p, &best_col)
		_check_mat(fmat_ddgi, &max_p, &best_col)
		_check_mat(vol.faker_cut_material_guid, &max_p, &best_col)
		for mg in vol.cut_material_palette {
			_check_mat(mg, &max_p, &best_col)
		}
		if max_p <= 0.1 && engine.asset_guid_is_empty(vol.custom_material_guid) && engine.asset_guid_is_empty(fmat_ddgi) {
			if _, mr := engine.transform_get_comp(vol.owner, engine.MeshRenderer); mr != nil {
				for mg in mr.materials {
					_check_mat(mg, &max_p, &best_col)
				}
			}
		}
		if max_p > 0.1 {
			eff_pos := pos
			eff_rad := f32(1.0)
			has_b := false
			bmin := [3]f32{1e30, 1e30, 1e30}
			bmax := [3]f32{-1e30, -1e30, -1e30}
			model := engine.trs_matrix(tw.position, tw.rotation, tw.scale)
			for _, ch in vol.chunks {
				if ch == nil do continue
				has_b = true
				lc := (ch.aabb_min + ch.aabb_max) * 0.5
				le := (ch.aabb_max - ch.aabb_min) * 0.5
				wc := (model * [4]f32{lc.x, lc.y, lc.z, 1.0}).xyz
				wx := abs(model[0, 0]) * le.x + abs(model[0, 1]) * le.y + abs(model[0, 2]) * le.z
				wy := abs(model[1, 0]) * le.x + abs(model[1, 1]) * le.y + abs(model[1, 2]) * le.z
				wz := abs(model[2, 0]) * le.x + abs(model[2, 1]) * le.y + abs(model[2, 2]) * le.z
				bmin = linalg.min(bmin, wc - [3]f32{wx, wy, wz})
				bmax = linalg.max(bmax, wc + [3]f32{wx, wy, wz})
			}
			if !has_b && (.Has_Cached_Local_AABB in vol.runtime_flags) {
				has_b = true
				lc := (vol.cached_local_aabb_min + vol.cached_local_aabb_max) * 0.5
				le := (vol.cached_local_aabb_max - vol.cached_local_aabb_min) * 0.5
				wc := (model * [4]f32{lc.x, lc.y, lc.z, 1.0}).xyz
				wx := abs(model[0, 0]) * le.x + abs(model[0, 1]) * le.y + abs(model[0, 2]) * le.z
				wy := abs(model[1, 0]) * le.x + abs(model[1, 1]) * le.y + abs(model[1, 2]) * le.z
				wz := abs(model[2, 0]) * le.x + abs(model[2, 1]) * le.y + abs(model[2, 2]) * le.z
				bmin = wc - [3]f32{wx, wy, wz}
				bmax = wc + [3]f32{wx, wy, wz}
			}
			surf_area := f32(6.0)
			if has_b {
				eff_pos = (bmin + bmax) * 0.5
				sz := linalg.max(bmax - bmin, [3]f32{0.02, 0.02, 0.02})
				surf_area = 2.0 * (sz.x * sz.y + sz.y * sz.z + sz.z * sz.x)
			} else {
				sz := linalg.max([3]f32{abs(tw.scale.x), abs(tw.scale.y), abs(tw.scale.z)}, [3]f32{0.02, 0.02, 0.02})
				surf_area = 2.0 * (sz.x * sz.y + sz.y * sz.z + sz.z * sz.x)
			}
			// Scale radiance by physical emitting surface area so full fixtures/blocks stay bright
			// while tiny sliced shards cannot glow like full blocks ("emissive soup").
			area_scale := surf_area > 2.5 ? clamp(math.sqrt(surf_area / 2.5), 1.0, 2.2) : clamp(surf_area / 2.5, 0.002, 1.0)
			scaled_power := max_p * area_scale
			if scaled_power < 0.02 do continue
			eff_rad = clamp(math.sqrt(surf_area / (4.0 * math.PI)), 0.04, 6.0)
			append(out, engine.DDGI_Emissive_Sample{
				owner  = vol.owner,
				pos    = eff_pos,
				power  = scaled_power,
				color  = best_col * scaled_power * 2.0,
				radius = eff_rad,
			})
		}
	}
}

@(private = "file")
_csg_world_sdf_cut_collector :: proc(out_cuts: ^[dynamic]gfx.SDF_Cut_Sphere) {
	w := engine.ctx_world()
	if w == nil || out_cuts == nil do return
	it := engine.pool_iterator(csg_volumes(w))
	for vol, _ in engine.pool_next(&it) {
		if !vol.enabled || (.Dynamic_Rigidbody in vol.flags) || (.Compiled not_in vol.runtime_flags) || vol.volume_role != .Solid_Rendered do continue
		if !engine.transform_active_in_hierarchy(vol.owner) do continue
		if len(vol.recorded_blasts) == 0 do continue

		tw := engine.transform_world(vol.owner)
		model := engine.trs_matrix(tw.position, tw.rotation, tw.scale)
		max_s := max(abs(tw.scale.x), max(abs(tw.scale.y), abs(tw.scale.z)))
		for rb in vol.recorded_blasts {
			if len(out_cuts^) >= gfx.WORLD_SDF_MAX_CUTS do return
			wp := (model * [4]f32{rb.local_pos.x, rb.local_pos.y, rb.local_pos.z, 1.0}).xyz
			rad := rb.radius * max_s
			if rad > 1e-3 {
				append(out_cuts, gfx.SDF_Cut_Sphere{wp.x, wp.y, wp.z, rad})
			}
		}
	}
}

@(private = "file")
_csg_world_sdf_collector :: proc(out_hulls: ^[dynamic]gfx.SDF_Hull, out_planes: ^[dynamic]gfx.SDF_Plane) {
	w := engine.ctx_world()
	if w == nil || out_hulls == nil || out_planes == nil do return
	it := engine.pool_iterator(csg_volumes(w))
	for vol, _ in engine.pool_next(&it) {
		if !vol.enabled || (.Dynamic_Rigidbody in vol.flags) || vol.volume_role != .Solid_Rendered do continue
		if !engine.transform_active_in_hierarchy(vol.owner) do continue
		if (.Compiled not_in vol.runtime_flags) do continue

		tw := engine.transform_world(vol.owner)
		model := engine.trs_matrix(tw.position, tw.rotation, tw.scale)
		inv_scale := [3]f32{
			abs(tw.scale.x) > 1e-5 ? 1.0 / tw.scale.x : 1.0,
			abs(tw.scale.y) > 1e-5 ? 1.0 / tw.scale.y : 1.0,
			abs(tw.scale.z) > 1e-5 ? 1.0 / tw.scale.z : 1.0,
		}
		rot := engine.quat_to_matrix3(tw.rotation)

		mat_albedo := [4]f32{0.65, 0.65, 0.65, 0.75}
		mat_emis   := [4]f32{0.0, 0.0, 0.0, 0.0}
		fmat_sdf := csg_faker_material_guid(vol)
		vol_mat := fmat_sdf if ((vol.kind == .Faker_Mesh) && fmat_sdf != {}) else vol.custom_material_guid
		if vol_mat == {} && len(vol.cut_material_palette) > 0 {
			vol_mat = vol.cut_material_palette[0]
		}
		if vol_mat != {} {
			if m, mok := &engine.material_cache[vol_mat]; mok {
				albedo_lin := engine.srgb_to_linear_rgb(m.color.rgb)
				mat_albedo = {
					albedo_lin.x,
					albedo_lin.y,
					albedo_lin.z,
					clamp(m.roughness, 0.04, 1.0),
				}
				if m.emission_intensity > 0.01 {
					ec := m.emission_color
					if ec == {0, 0, 0} do ec = {m.color.r, m.color.g, m.color.b}
					em_lin := engine.srgb_to_linear_rgb(ec) * (m.emission_intensity * 2.0)
					mat_emis = {
						em_lin.x,
						em_lin.y,
						em_lin.z,
						1.0,
					}
				}
			}
		}

		append_hull := proc(
			hull: ^CSG_Convex,
			model: matrix[4, 4]f32,
			rot: matrix[3, 3]f32,
			inv_scale: [3]f32,
			albedo_rough: [4]f32,
			emissive_pow: [4]f32,
			out_hulls: ^[dynamic]gfx.SDF_Hull,
			out_planes: ^[dynamic]gfx.SDF_Plane,
		) {
			if len(out_hulls^) >= gfx.WORLD_SDF_MAX_HULLS do return
			cnt := len(hull.planes)
			if cnt == 0 || len(out_planes^) + cnt > gfx.WORLD_SDF_MAX_PLANES do return
			first_p := len(out_planes^)
			for pl in hull.planes {
				local_pt := pl.normal * pl.dist
				wp := (model * [4]f32{local_pt.x, local_pt.y, local_pt.z, 1.0}).xyz
				scaled_n := [3]f32{pl.normal.x * inv_scale.x, pl.normal.y * inv_scale.y, pl.normal.z * inv_scale.z}
				wn := linalg.normalize0(rot * scaled_n)
				if linalg.length2(wn) < 1e-8 do wn = {0, 1, 0}
				wd := -linalg.dot(wn, wp)
				append(out_planes, gfx.SDF_Plane{wn.x, wn.y, wn.z, wd})
			}
			wmin := [3]f32{1e30, 1e30, 1e30}
			wmax := [3]f32{-1e30, -1e30, -1e30}
			for cz in 0 ..< 2 {
				for cy in 0 ..< 2 {
					for cx in 0 ..< 2 {
						cp := [4]f32{
							cx == 0 ? hull.aabb_min.x : hull.aabb_max.x,
							cy == 0 ? hull.aabb_min.y : hull.aabb_max.y,
							cz == 0 ? hull.aabb_min.z : hull.aabb_max.z,
							1.0,
						}
						wp := (model * cp).xyz
						wmin.x = min(wmin.x, wp.x); wmin.y = min(wmin.y, wp.y); wmin.z = min(wmin.z, wp.z)
						wmax.x = max(wmax.x, wp.x); wmax.y = max(wmax.y, wp.y); wmax.z = max(wmax.z, wp.z)
					}
				}
			}
			append(out_hulls, gfx.SDF_Hull{
				aabb_min_first = {wmin.x, wmin.y, wmin.z, f32(first_p)},
				aabb_max_count = {wmax.x, wmax.y, wmax.z, f32(cnt)},
				albedo_rough   = albedo_rough,
				emissive_pow   = emissive_pow,
			})
		}

		_hull_albedo :: proc(vol: ^CSGVolume, hull: ^CSG_Convex, has_mat: bool, mat_alb: [4]f32) -> [4]f32 {
			if hull.brush_id != 0 {
				for &b in vol.brushes {
					if b.id != hull.brush_id do continue
					if b.color.a > 0 {
						bc := [3]f32{
							math.pow(max(f32(b.color.r) / 255.0, 0), f32(2.2)),
							math.pow(max(f32(b.color.g) / 255.0, 0), f32(2.2)),
							math.pow(max(f32(b.color.b) / 255.0, 0), f32(2.2)),
						}
						if has_mat {
							return {mat_alb.r * bc.r, mat_alb.g * bc.g, mat_alb.b * bc.b, mat_alb.w}
						}
						return {bc.r, bc.g, bc.b, mat_alb.w}
					}
					break
				}
			}
			return mat_alb
		}
		has_vol_mat := vol_mat != {}

		if len(vol.chunks) > 0 {
			for _, ch in vol.chunks {
				if ch == nil do continue
				for &h in ch.destructible_hulls {
					ha := _hull_albedo(vol, &h, has_vol_mat, mat_albedo)
					append_hull(&h, model, rot, inv_scale, ha, mat_emis, out_hulls, out_planes)
				}
				for &h in ch.indestructible_hulls {
					ha := _hull_albedo(vol, &h, has_vol_mat, mat_albedo)
					append_hull(&h, model, rot, inv_scale, ha, mat_emis, out_hulls, out_planes)
				}
			}
		} else if len(vol.runtime_hulls) > 0 {
			for &h in vol.runtime_hulls {
				ha := _hull_albedo(vol, &h, has_vol_mat, mat_albedo)
				append_hull(&h, model, rot, inv_scale, ha, mat_emis, out_hulls, out_planes)
			}
		}
	}
}

@(private = "file")
_csg_nav_geometry_provider :: proc(
	w:         ^engine.World,
	aabb_min:  [3]f32,
	aabb_max:  [3]f32,
	emit:      engine.Nav_Geometry_Emit_Proc,
	emit_user: rawptr,
) {
	if w == nil || emit == nil do return
	it := engine.pool_iterator(csg_volumes(w))
	for vol, _ in engine.pool_next(&it) {
		if !vol.enabled || (.Dynamic_Rigidbody in vol.flags) || vol.volume_role != .Solid_Rendered do continue
		if !engine.transform_active_in_hierarchy(vol.owner) do continue
		if (.Compiled not_in vol.runtime_flags) do continue

		tw := engine.transform_world(vol.owner)
		model := engine.trs_matrix(tw.position, tw.rotation, tw.scale)
		flip_w := (tw.scale.x * tw.scale.y * tw.scale.z) < 0
		for _, ch in vol.chunks {
			if ch == nil do continue
			has_mesh_tris := len(ch.verts) >= 3 && len(ch.indices) >= 3
			if !has_mesh_tris && len(ch.destructible_hulls) == 0 && len(ch.indestructible_hulls) == 0 do continue
			lo := ch.aabb_min
			hi := ch.aabb_max
			w_min := [3]f32{1e30, 1e30, 1e30}
			w_max := [3]f32{-1e30, -1e30, -1e30}
			for cz in 0 ..< 2 {
				for cy in 0 ..< 2 {
					for cx in 0 ..< 2 {
						corner := [4]f32{cx == 0 ? lo.x : hi.x, cy == 0 ? lo.y : hi.y, cz == 0 ? lo.z : hi.z, 1.0}
						wp := (model * corner).xyz
						w_min.x = min(w_min.x, wp.x); w_min.y = min(w_min.y, wp.y); w_min.z = min(w_min.z, wp.z)
						w_max.x = max(w_max.x, wp.x); w_max.y = max(w_max.y, wp.y); w_max.z = max(w_max.z, wp.z)
					}
				}
			}
			if w_max.x < aabb_min.x || w_min.x > aabb_max.x ||
			   w_max.z < aabb_min.z || w_min.z > aabb_max.z {
				continue
			}
			if has_mesh_tris {
				tri_count := len(ch.indices) / 3
				for ti in 0 ..< tri_count {
					i0 := int(ch.indices[ti * 3 + 0])
					i1 := int(ch.indices[ti * 3 + 1])
					i2 := int(ch.indices[ti * 3 + 2])
					if i0 >= len(ch.verts) || i1 >= len(ch.verts) || i2 >= len(ch.verts) do continue
					p0 := (model * [4]f32{ch.verts[i0].position.x, ch.verts[i0].position.y, ch.verts[i0].position.z, 1.0}).xyz
					p1 := (model * [4]f32{ch.verts[i1].position.x, ch.verts[i1].position.y, ch.verts[i1].position.z, 1.0}).xyz
					p2 := (model * [4]f32{ch.verts[i2].position.x, ch.verts[i2].position.y, ch.verts[i2].position.z, 1.0}).xyz
					if flip_w {
						emit(emit_user, p0, p2, p1)
					} else {
						emit(emit_user, p0, p1, p2)
					}
				}
			} else {
				faces := make([dynamic]CSG_Face_Poly, 0, 16, context.temp_allocator)
				emit_hull_list_nav :: proc(hulls: []CSG_Convex, model: matrix[4, 4]f32, flip_w: bool, faces: ^[dynamic]CSG_Face_Poly, emit: engine.Nav_Geometry_Emit_Proc, emit_user: rawptr) {
					for h in hulls {
						clear(faces)
						convex_extract_faces(h, faces, context.temp_allocator)
						for fp in faces {
							if len(fp.verts) < 3 do continue
							p0 := (model * [4]f32{fp.verts[0].x, fp.verts[0].y, fp.verts[0].z, 1.0}).xyz
							for k in 1 ..< len(fp.verts) - 1 {
								p1 := (model * [4]f32{fp.verts[k].x,     fp.verts[k].y,     fp.verts[k].z,     1.0}).xyz
								p2 := (model * [4]f32{fp.verts[k + 1].x, fp.verts[k + 1].y, fp.verts[k + 1].z, 1.0}).xyz
								if flip_w {
									emit(emit_user, p0, p2, p1)
								} else {
									emit(emit_user, p0, p1, p2)
								}
							}
						}
					}
				}
				emit_hull_list_nav(ch.destructible_hulls[:], model, flip_w, &faces, emit, emit_user)
				emit_hull_list_nav(ch.indestructible_hulls[:], model, flip_w, &faces, emit, emit_user)
			}
		}
	}
}

@(private = "file")
_csg_upload_budget_frame: u64
@(private = "file")
_csg_heavy_uploads_this_frame: int

@(private = "file")
_CSG_Cull_Item :: struct {
	vol:          ^CSGVolume,
	owner_h:      engine.Transform_Handle,
	tw:           engine.Transform_World,
	bmin:         [3]f32,
	bmax:         [3]f32,
	can_pre_cull: bool,
}

@(private = "file")
_CSG_Cull_Ctx :: struct {
	view:       engine.Render_View,
	items:      []_CSG_Cull_Item,
	out_models: []matrix[4, 4]f32,
	out_vis:    []u8,
}

@(private = "file")
_csg_cull_worker :: proc(start_idx, end_idx: int, raw: rawptr) {
	ctx := cast(^_CSG_Cull_Ctx)raw
	for i in start_idx ..< end_idx {
		it := &ctx.items[i]
		m := engine.trs_matrix(it.tw.position, it.tw.rotation, it.tw.scale)
		ctx.out_models[i] = m
		if !it.can_pre_cull || engine.render_view_frustum_test_aabb(ctx.view, it.bmin, it.bmax, m) {
			ctx.out_vis[i] = 1
		}
	}
}

@(private = "file")
_csg_vol_pre_cull_bounds :: #force_inline proc(vol: ^CSGVolume) -> (bmin, bmax: [3]f32, ok: bool) {
	if .Has_Cached_Local_AABB not_in vol.runtime_flags {
		return {}, {}, false
	}
	pad := f32(0.50) if (vol.kind == .Faker_Mesh) else f32(0.15)
	return vol.cached_local_aabb_min - {pad, pad, pad}, vol.cached_local_aabb_max + {pad, pad, pad}, true
}

@(private = "file")
_collect_csg_volumes :: proc(view: engine.Render_View, out: ^[dynamic]engine.Render_Command) {
	w := engine.ctx_world()
	if w == nil do return

	// Drain any completed async Editor-mode blasts BEFORE collecting draw commands
	if !physics3d._state.world_ready {
		csg_drain_completed_results()
	}

	if gfx.device() != nil && gfx.frame_index != _csg_upload_budget_frame {
		_csg_upload_budget_frame = gfx.frame_index
		_csg_heavy_uploads_this_frame = 0
		_ = csg_pump_faker_commits(4, 1.5)
		_ = csg_pump_csg_tri_commits(6, 1.5)
	}

	vols := csg_volumes(w)
	scene := engine.sm_scene_get_active()
	root_h := engine.Handle{}
	root_is_identity := false
	if scene != nil && engine.pool_valid(&w.transforms, scene.root.handle) {
		root_t := engine.pool_get(&w.transforms, scene.root.handle)
		if root_t != nil && root_t.is_active && root_t.parent.handle == {} &&
		   root_t.position == {} &&
		   root_t.scale == {1, 1, 1} &&
		   abs(root_t.rotation[3]) > 0.999999 &&
		   (root_t.rotation[0]*root_t.rotation[0] + root_t.rotation[1]*root_t.rotation[1] + root_t.rotation[2]*root_t.rotation[2]) < 1e-12 {
			root_h = scene.root.handle
			root_is_identity = true
		}
	}
	if vols.count >= 32 && view.has_frustum && engine.job_system_worker_count() > 0 {
		items := make([dynamic]_CSG_Cull_Item, 0, vols.count, context.temp_allocator)
		it := engine.pool_iterator(vols)
		for vol, _ in engine.pool_next(&it) {
			if !vol.enabled || vol.volume_role != .Solid_Rendered do continue
			owner_h := engine.Transform_Handle(vol.owner)
			t := engine.pool_get(&w.transforms, engine.Handle(owner_h))
			if t == nil do continue
			is_direct_root := root_is_identity && t.parent.handle == root_h
			if is_direct_root {
				if !t.is_active do continue
			} else {
				if !engine.transform_active_in_hierarchy(vol.owner) do continue
			}
			if t.render_layer & view.layer_mask == 0 do continue
			if (.Compiled not_in vol.runtime_flags) || len(vol.brush_aabbs) != len(vol.brushes) {
				csg_volume_rebuild(vol)
			}
			bmin, bmax, can_pre_cull := _csg_vol_pre_cull_bounds(vol)
			tw_item := engine.Transform_World{position = t.position, rotation = t.rotation, scale = t.scale} if is_direct_root else engine.transform_world(owner_h)
			append(&items, _CSG_Cull_Item{
				vol          = vol,
				owner_h      = owner_h,
				tw           = tw_item,
				bmin         = bmin,
				bmax         = bmax,
				can_pre_cull = can_pre_cull,
			})
		}
		if len(items) == 0 do return
		out_models := make([]matrix[4, 4]f32, len(items), context.temp_allocator)
		out_vis    := make([]u8, len(items), context.temp_allocator)
		cctx := _CSG_Cull_Ctx{
			view       = view,
			items      = items[:],
			out_models = out_models,
			out_vis    = out_vis,
		}
		engine.job_parallel_for(len(items), 16, _csg_cull_worker, &cctx, lane = .Frame)
		for v, i in out_vis {
			if v != 0 {
				_emit_csg_volume_commands(view, items[i].vol, items[i].owner_h, out_models[i], out)
			}
		}
		return
	}

	it := engine.pool_iterator(vols)
	for vol, _ in engine.pool_next(&it) {
		if !vol.enabled || vol.volume_role != .Solid_Rendered do continue
		// Fast-skip non-shadow dynamic rubble during 360° shadow/probe passes (0 map lookups, 0 allocations!)
		if !view.has_frustum && (.Dynamic_Rigidbody in vol.flags) && (.Cast_Planar_Shadows not_in vol.flags) do continue

		owner_h := engine.Transform_Handle(vol.owner)
		t := engine.pool_get(&w.transforms, engine.Handle(owner_h))
		if t == nil || !engine.transform_active_in_hierarchy(vol.owner) do continue
		if t.render_layer & view.layer_mask == 0 do continue

		if (.Compiled not_in vol.runtime_flags) || len(vol.brush_aabbs) != len(vol.brushes) {
			csg_volume_rebuild(vol)
		}

		tw := engine.transform_world(owner_h)
		model_mat := engine.trs_matrix(tw.position, tw.rotation, tw.scale)

		// O(1) Volume-level frustum pre-rejection BEFORE chunk array allocations & mesh_cache map lookups!
		if view.has_frustum {
			if bmin, bmax, ok_b := _csg_vol_pre_cull_bounds(vol); ok_b {
				if !engine.render_view_frustum_test_aabb(view, bmin, bmax, model_mat) {
					continue
				}
			}
		}
		_emit_csg_volume_commands(view, vol, owner_h, model_mat, out)
	}
}

csg_collect_render_commands :: proc(view: engine.Render_View, out: ^[dynamic]engine.Render_Command) {
	_collect_csg_volumes(view, out)
}

@(private = "file")
_emit_csg_volume_commands :: proc(
	view:      engine.Render_View,
	vol:       ^CSGVolume,
	owner_h:   engine.Transform_Handle,
	model_mat: matrix[4, 4]f32,
	out:       ^[dynamic]engine.Render_Command,
) {
		var_mats: []engine.Asset_GUID = nil
		outer_mat := vol.custom_material_guid
		fmat_em := csg_faker_material_guid(vol)
		fmesh_em := csg_faker_mesh_guid(vol)
		if engine.asset_guid_is_empty(outer_mat) && ((vol.kind != .Faker_Mesh) || engine.asset_guid_is_empty(fmat_em)) {
			if _, mr := engine.transform_get_comp(owner_h, engine.MeshRenderer); mr != nil && len(mr.materials) > 0 {
				outer_mat = mr.materials[0]
			}
		}
		// Sync `white_vcol` BEFORE collecting `nonempty_chunks` pointers so `csg_volume_rebuild(vol)`
		// never frees chunk pointers already captured in `small_chunks` / `var_chunks` (zero UAF!).
		has_cmat := !engine.asset_guid_is_empty(outer_mat)
		if has_cmat != (.Last_Custom_Mat_White in vol.runtime_flags) && (vol.kind != .Faker_Mesh) {
			csg_set_rflag(vol, .Last_Custom_Mat_White, has_cmat)
			csg_volume_rebuild(vol)
		}

		small_chunks: [8]^CSG_Chunk
		small_cnt := 0
		var_chunks: [dynamic]^CSG_Chunk
		use_dyn_chunks := len(vol.chunks) > len(small_chunks)
		if use_dyn_chunks {
			var_chunks = make([dynamic]^CSG_Chunk, 0, len(vol.chunks), context.temp_allocator)
		}
		is_hidden_faker := gfx.device() != nil && (vol.kind == .Faker_Mesh) && (.Faker_Hide_Outer_Shell in vol.flags) &&
		                   !engine.asset_guid_is_empty(fmesh_em)
		any_chunk_needs_upload := (.GPU_Dirty in vol.runtime_flags)
		for _, ch in vol.chunks {
			if ch == nil || len(ch.verts) == 0 || len(ch.indices) == 0 do continue
			if use_dyn_chunks {
				append(&var_chunks, ch)
			} else {
				small_chunks[small_cnt] = ch
				small_cnt += 1
			}
			if is_hidden_faker {
				ch.dirty_gpu = false
			} else if !any_chunk_needs_upload {
				if ch.dirty_gpu || engine.asset_guid_is_empty(ch.chunk_mesh_guid) || !engine.mesh_is_cached(ch.chunk_mesh_guid) {
					any_chunk_needs_upload = true
				}
			}
		}
		nonempty_chunks: []^CSG_Chunk = var_chunks[:] if use_dyn_chunks else small_chunks[:small_cnt]

		if (.Deform_GPU_Dirty in vol.runtime_flags) && !any_chunk_needs_upload && gfx.device() != nil {
			if !csg_gpu_deform_dispatch_volume(vol) {
				vol.runtime_flags += {.GPU_Dirty}
				any_chunk_needs_upload = true
			}
		}

		if any_chunk_needs_upload {
			if is_hidden_faker {
				if (.Faker_Async_In_Flight not_in vol.runtime_flags) {
					if !csg_dispatch_async_faker_clip(vol) {
						csg_volume_upload_gpu_now(vol)
					}
				}
			} else {
				csg_volume_upload_gpu_now(vol)
			}
		}

		has_faker := (vol.kind == .Faker_Mesh) && !engine.asset_guid_is_empty(fmesh_em)
		has_nonempty_chunk := len(nonempty_chunks) > 0
		all_chunks_cached := !any_chunk_needs_upload
		if any_chunk_needs_upload {
			all_chunks_cached = true
			for ch in nonempty_chunks {
				if engine.asset_guid_is_empty(ch.chunk_mesh_guid) || !engine.mesh_is_cached(ch.chunk_mesh_guid) {
					all_chunks_cached = false
					break
				}
			}
		}
		has_unified := (!all_chunks_cached || !has_nonempty_chunk) && engine.mesh_is_cached(vol.mesh_guid)
		if !has_nonempty_chunk && !has_unified && !has_faker {
			return
		}

		cut_mat := vol.faker_cut_material_guid if !engine.asset_guid_is_empty(vol.faker_cut_material_guid) else outer_mat
		if (.Soft_Deform in vol.flags) && len(vol.soft_deform_stamps) > 0 && !engine.asset_guid_is_empty(vol.damage_material_guid) {
			cut_mat = vol.damage_material_guid
		}
		pal_len := len(vol.cut_material_palette)
		if !engine.asset_guid_is_empty(outer_mat) || !engine.asset_guid_is_empty(cut_mat) || pal_len > 0 {
			slot_cnt := max(2, min(pal_len + 1, 8))
			mat_slice := make([]engine.Asset_GUID, slot_cnt, context.temp_allocator)
			mat_slice[0] = outer_mat
			mat_slice[1] = cut_mat
			for pk in 0 ..< min(pal_len, 7) {
				pg := vol.cut_material_palette[pk]
				mat_slice[pk + 1] = pg if !engine.asset_guid_is_empty(pg) else cut_mat
			}
			var_mats = mat_slice
		}

		// "Faker Mesh" Hybrid Rendering Rule:
		// If `vol.is_faker_mesh` is enabled:
		//   - Inner Mesh `A` (`vol.faker_mesh_guid`) is ALWAYS rendered as an instance inside `B`
		//     (clipped to `B` if `B` was boolean-carved/sliced, and soft-deformed if `vol.faker_transfer_dents` is on).
		//   - Outer CSG Collider `B` (`vol`) is hidden on the outside (`vol.faker_hide_outer_shell`),
		//     and only renders `B`'s interior cut surfaces where `B` cuts INSIDE `A`!
		skip_outer_csg_chunks := false
		if (vol.kind == .Faker_Mesh) && !engine.asset_guid_is_empty(fmesh_em) {
			skip_outer_csg_chunks = _collect_faker_mesh_commands(vol, owner_h, model_mat, var_mats, out)
		} else if ((vol.kind == .Faker_Mesh) || (vol.kind == .Ghoul_Bone)) && (.Faker_Hide_Outer_Shell in vol.flags) {
			// Bone-attached Ghoul CSG collider (outer shell hidden while ArmatureDeformedMesh renders the character skin!)
			skip_outer_csg_chunks = true
		}

		// Render per-chunk GPU meshes only when all non-empty chunks are cached; otherwise draw the unified `vol.mesh_guid` fallback so no chunk holes ever appear.
		rendered_chunks := false
		if !skip_outer_csg_chunks {
			if has_nonempty_chunk && (all_chunks_cached || !has_unified) {
				for ch in nonempty_chunks {
					if engine.asset_guid_is_empty(ch.chunk_mesh_guid) do continue
					if all_chunks_cached || engine.mesh_is_cached(ch.chunk_mesh_guid) {
						rendered_chunks = true
						if view.has_frustum {
							if bmin, bmax, has_b := engine.mesh_cached_bounds(ch.chunk_mesh_guid, 0); has_b {
								if !engine.render_view_frustum_test_aabb(view, bmin, bmax, model_mat) do continue
							}
						}
						append(out, engine.Render_Command{
							owner   = owner_h,
							variant = engine.Draw_Mesh{
								mesh          = ch.chunk_mesh_guid,
								part          = 0,
								model         = model_mat,
								materials     = var_mats,
								unlit_heatmap = (.Deform_Debug_Heatmap in vol.runtime_flags),
								no_shadow     = (.Cast_Planar_Shadows not_in vol.flags),
							},
						})
					}
				}
			}
			if !rendered_chunks && has_unified {
				visible := true
				if view.has_frustum {
					if bmin, bmax, has_b := engine.mesh_cached_bounds(vol.mesh_guid, 0); has_b {
						visible = engine.render_view_frustum_test_aabb(view, bmin, bmax, model_mat)
					}
				}
				if visible {
					append(out, engine.Render_Command{
						owner   = owner_h,
						variant = engine.Draw_Mesh{
							mesh          = vol.mesh_guid,
							part          = 0,
							model         = model_mat,
							materials     = var_mats,
							unlit_heatmap = (.Deform_Debug_Heatmap in vol.runtime_flags),
							no_shadow     = (.Cast_Planar_Shadows not_in vol.flags),
						},
					})
				}
			}
		}
}
