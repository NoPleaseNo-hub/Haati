package cad_csg

// Runtime Compiler, Async Worker Thread, Batched SDF Collider Swapper,
// Debris Spawner ("Drunken Sphere" & 8-Vert Convex Hull), and Red Faction
// Visual Latency Masking for `CSGVolume`.

import "base:runtime"
import "core:encoding/endian"
import "core:math"
import "core:math/linalg"
import "core:sync"
import "core:time"
import engine "haati:engine"
import gfx "haati:engine/gfx"
import "haati:engine/gizmos"
import physics3d "haati:packages/physics3d"
import sdf "haati:packages/physics_sdf"

// ============================================================================
// PROJECT SETTINGS (`Edit -> Project Settings -> CAD & Destructible CSG`)
// ============================================================================

CAD_CSG_Settings :: struct {
	async_destruction_worker:      bool, // Offloads boolean crater carving + SDF collision sync to background worker thread
	default_chunk_size:            f32,
	max_chunk_swaps_per_tick:      i32,
	blast_jaggedness:              f32,
	debris_count_per_blast:        i32  `inspect:"-"`,
	debris_lifetime_sec:           f32  `inspect:"-"`,
	drunken_sphere_com_offset:     f32  `inspect:"-"`,
	drunken_sphere_ang_damp:       f32  `inspect:"-"`,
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
	default_chunk_size            = 8.0,
	max_chunk_swaps_per_tick      = 4,
	blast_jaggedness              = 0.14,
	debris_count_per_blast        = 0,
	debris_lifetime_sec           = 6.0,
	drunken_sphere_com_offset     = 0.38,
	drunken_sphere_ang_damp       = 6.5,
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

// ============================================================================
// ASYNC WORKER & VISUAL LATENCY MASKING STATE
// ============================================================================

CSG_Async_Chunk_Input :: struct {
	coord:                [3]i32,
	aabb_min:             [3]f32,
	aabb_max:             [3]f32,
	destructible_hulls:   [dynamic]CSG_Convex,
	indestructible_hulls: [dynamic]CSG_Convex,
	neighbor_hulls:       [dynamic]CSG_Convex,
}

CSG_Async_Blast_Job :: struct {
	volume_owner:      engine.Transform_Handle,
	world_id:          u64,
	local_blast_pos:   [3]f32,
	world_blast_pos:   [3]f32,
	blast_radius:      f32,
	blast_impulse:     f32,
	blast_jaggedness:  f32,
	scorch_color:      [4]u8,
	blast_mat_slot:    u8,
	ground_y:          f32,
	collapse_islands:  bool,
	spawn_debris:      bool,
	debris_mode:       Debris_Collider_Mode,
	seed:              u32,
	touched_chunks:    [dynamic]CSG_Async_Chunk_Input,
}

CSG_Async_Chunk_Output :: struct {
	coord:                [3]i32,
	destructible_hulls:   [dynamic]CSG_Convex,
	indestructible_hulls: [dynamic]CSG_Convex,
	detached_islands:     [dynamic]CSG_Convex,
	verts:                [dynamic]gfx.Vertex,
	indices:              [dynamic]u32,
	submeshes:            [dynamic]engine.Mesh_Submesh,
}

CSG_Async_Blast_Result :: struct {
	volume_owner:    engine.Transform_Handle,
	world_id:        u64,
	world_blast_pos: [3]f32,
	blast_radius:    f32,
	blast_impulse:   f32,
	spawn_debris:    bool,
	debris_mode:     Debris_Collider_Mode,
	seed:            u32,
	chunk_outputs:   [dynamic]CSG_Async_Chunk_Output,
}

// Red Faction style immediate visual explosion/dust effect (masks 1-2 frame async CSG swap)
CSG_Blast_FX :: struct {
	world_pos: [3]f32,
	radius:    f32,
	age:       f32,
	duration:  f32,
	seed:      u32,
}

// Live dynamic debris entity tracked for automatic cleanup after `debris_lifetime_sec`
CSG_Active_Debris :: struct {
	tH:        engine.Transform_Handle,
	mesh_guid: engine.Asset_GUID,
	body_id:   physics3d.BodyID,
	ttl:       f32,
}

@(private = "file")
_worker_state: struct {
	mutex:           sync.Mutex,
	running:         bool,
	in_flight_fence: engine.Job_Fence,
	results:         [dynamic]CSG_Async_Blast_Result,
	blast_fx:        [dynamic]CSG_Blast_FX,
	debris_list:     [dynamic]CSG_Active_Debris,
	blast_Links:     u32,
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
@(private = "package")
_make_chunk_procedural_guid :: proc(tH: engine.Transform_Handle, coord: [3]i32) -> engine.Asset_GUID {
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

// Exported alias for cross-package regression tests verifying zero chunk GUID collisions.
make_chunk_procedural_guid :: proc(tH: engine.Transform_Handle, coord: [3]i32) -> engine.Asset_GUID {
	return _make_chunk_procedural_guid(tH, coord)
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

@(private = "file")
_chunk_free :: proc(chunk: ^CSG_Chunk, destroy_physics_body := true) {
	if chunk == nil do return
	context.allocator = runtime.default_allocator()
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
	free(chunk)
}

csg_volume_free_runtime :: proc(vol: ^CSGVolume, clear_recorded_blasts := false) {
	if vol == nil do return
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
	if clear_recorded_blasts && vol.faker_slice_planes != nil {
		delete(vol.faker_slice_planes)
		vol.faker_slice_planes = nil
	}
	if clear_recorded_blasts && vol.soft_deform_stamps != nil {
		delete(vol.soft_deform_stamps)
		vol.soft_deform_stamps = nil
	}
	for &gp in vol.glass_panes {
		_free_glass_pane_runtime(&gp)
	}
	if vol.owner != {} {
		csg_gpu_deform_free_volume(vol.owner)
		dg_guid := make_detail_and_glass_guid(vol.owner)
		if !engine.asset_guid_is_empty(dg_guid) {
			engine.mesh_remove_procedural(dg_guid)
		}
		gp_guid := make_glass_pane_guid(vol.owner)
		if !engine.asset_guid_is_empty(gp_guid) {
			engine.mesh_remove_procedural(gp_guid)
		}
	}
	_csg_remove_sdf_body(&vol.faker_static_body)
	_csg_remove_sdf_body(&vol.dynamic_body)
	if vol.faker_cut_grid64 != nil {
		csg_voxel64_free(vol.faker_cut_grid64)
		vol.faker_cut_grid64 = nil
	}
	if !engine.asset_guid_is_empty(vol.mesh_guid) {
		engine.mesh_remove_procedural(vol.mesh_guid)
		vol.mesh_guid = {}
	}
	vol.compiled = false
	vol.gpu_dirty = false
	vol.deform_gpu_dirty = false
	_csg_mark_world_sdf_dirty()
	if w := engine.ctx_world(); w != nil && physics3d._state.world_ready {
		vol.physics_world_id = w.id
	} else {
		vol.physics_world_id = 0
	}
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

@(private = "file")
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

@(private = "file")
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

// ============================================================================
// GROUND RECEIVER DETECTION & PLANAR SHADOW CLIPPING
// ============================================================================

// Represents an actual floor/ground surface in the scene at `y ≈ ground_y` that can receive
// projected planar drop shadows. If no ground receivers exist at `ground_y`, planar shadows
// are suppressed so shadows never float in empty air; if a shadow extends past the edge of
// a floor receiver (or over a blasted hole through the floor), it is clipped to the receiver!
CSG_Ground_Receiver :: struct {
	min_xz:      [2]f32, // World-space [min_x, min_z]
	max_xz:      [2]f32, // World-space [max_x, max_z]
	top_y:       f32,    // World-space top floor surface Y
	plane_count: int,    // >0 when the floor hull has non-cardinal horizontal edges (spline floor or blasted crater rim)
	planes:      [16]CSG_Plane,
}

// Collects all valid floor/ground receiver surfaces near `ground_y` across static `CSGVolume`s,
// floor `MeshRenderer`s, and static `BoxCollider`s, merging adjacent axis-aligned floor chunks.
csg_collect_ground_receivers :: proc(ground_y: f32, alloc := context.temp_allocator) -> (receivers: [dynamic]CSG_Ground_Receiver, sig: u64) {
	receivers = make([dynamic]CSG_Ground_Receiver, 0, 16, alloc)
	w := engine.ctx_world()
	if w == nil do return

	hash_f :: #force_inline proc(h: u64, v: f32) -> u64 {
		q := i32(math.round(v * 100.0))
		return (h ~ u64(u32(q))) * 1099511628211
	}
	sig = 14695981039346656037

	// 1. Static CSGVolume floor hulls (`!vol.is_dynamic_rigidbody`)
	v_it := engine.pool_iterator(csg_volumes(w))
	for vol, _ in engine.pool_next(&v_it) {
		if !vol.enabled || vol.is_dynamic_rigidbody do continue
		if !engine.transform_active_in_hierarchy(vol.owner) do continue
		tw := engine.transform_world(vol.owner)
		vol_pos := tw.position

		for _, ch in vol.chunks {
			if ch == nil do continue
			for pass in 0 ..< 2 {
				h_slice := ch.destructible_hulls[:] if pass == 0 else ch.indestructible_hulls[:]
				for h in h_slice {
					w_min := h.aabb_min + vol_pos
					w_max := h.aabb_max + vol_pos
					// Must span or touch `ground_y` and have its top surface near `ground_y` (not a tall wall or sphere!)
					if w_min.y > ground_y + 0.25 || w_max.y < ground_y - 0.35 || w_max.y > ground_y + 0.45 {
						continue
					}
					if (w_max.x - w_min.x) < 0.45 || (w_max.z - w_min.z) < 0.45 {
						continue
					}

					has_flat_top := false
					is_axis_box  := true
					rec := CSG_Ground_Receiver{
						min_xz = {w_min.x, w_min.z},
						max_xz = {w_max.x, w_max.z},
						top_y  = w_max.y,
					}

					for p in h.planes {
						if p.normal.y > 0.85 {
							wp_d := p.dist + linalg.dot(p.normal, vol_pos)
							if abs(wp_d - w_max.y * p.normal.y) <= 0.18 {
								has_flat_top = true
							}
							continue
						}
						if p.normal.y < -0.80 do continue

						// Side boundary plane (`abs(p.normal.y) <= 0.85`)
						is_card_xz := (abs(p.normal.x) > 0.999 && abs(p.normal.y) < 0.01) ||
						              (abs(p.normal.z) > 0.999 && abs(p.normal.y) < 0.01)
						if !is_card_xz {
							is_axis_box = false
						}
						if rec.plane_count < len(rec.planes) {
							wp := p
							wp.dist = p.dist + linalg.dot(p.normal, vol_pos)
							rec.planes[rec.plane_count] = wp
							rec.plane_count += 1
						}
					}
					if !has_flat_top do continue
					if is_axis_box {
						rec.plane_count = 0
					}
					append(&receivers, rec)
				}
			}
		}
	}

	// 2. Standard MeshRenderer floor slabs (excluding CSGVolumes and non-floor props/spheres)
	mr_it := engine.pool_iterator(engine.mesh_renderers(w))
	for mr, _ in engine.pool_next(&mr_it) {
		if !mr.enabled do continue
		owner_h := engine.Transform_Handle(mr.owner)
		if !engine.transform_active_in_hierarchy(owner_h) do continue
		if _, has_csg := engine.transform_get_comp(owner_h, CSGVolume); has_csg != nil do continue
		_, mf := engine.transform_get_comp(owner_h, engine.MeshFilter)
		if mf == nil || engine.asset_guid_is_empty(mf.mesh.guid) do continue
		mesh, ok := engine.mesh_load_filter(mf)
		if !ok do continue

		tw := engine.transform_world(owner_h)
		model := engine.trs_matrix(tw.position, tw.rotation, tw.scale)
		lo := mesh.aabb_min
		hi := mesh.aabb_max
		corners := [8][3]f32{
			{lo.x, lo.y, lo.z}, {hi.x, lo.y, lo.z}, {hi.x, hi.y, lo.z}, {lo.x, hi.y, lo.z},
			{lo.x, lo.y, hi.z}, {hi.x, lo.y, hi.z}, {hi.x, hi.y, hi.z}, {lo.x, hi.y, hi.z},
		}
		w_min := [3]f32{max(f32), max(f32), max(f32)}
		w_max := [3]f32{-max(f32), -max(f32), -max(f32)}
		for c in corners {
			wp := (model * [4]f32{c.x, c.y, c.z, 1.0}).xyz
			w_min = linalg.min(w_min, wp)
			w_max = linalg.max(w_max, wp)
		}
		if w_min.y <= ground_y + 0.25 && w_max.y >= ground_y - 0.35 && w_max.y <= ground_y + 0.45 &&
		   (w_max.y - w_min.y) <= 1.25 && (w_max.x - w_min.x) >= 1.5 && (w_max.z - w_min.z) >= 1.5 {
			append(&receivers, CSG_Ground_Receiver{
				min_xz = {w_min.x, w_min.z},
				max_xz = {w_max.x, w_max.z},
				top_y  = w_max.y,
			})
		}
	}

	// 3. Static BoxCollider floor slabs (in case a floor has a BoxCollider without a MeshRenderer or CSGVolume)
	bc_it := engine.pool_iterator(physics3d.box_colliders(w))
	for bc, _ in engine.pool_next(&bc_it) {
		if !bc.enabled || bc.is_trigger do continue
		owner_h := engine.Transform_Handle(bc.owner)
		if !engine.transform_active_in_hierarchy(owner_h) do continue
		if _, has_csg := engine.transform_get_comp(owner_h, CSGVolume); has_csg != nil do continue
		if _, rb := engine.transform_get_comp(owner_h, physics3d.Rigidbody); rb != nil && !rb.is_kinematic do continue

		tw := engine.transform_world(owner_h)
		half := bc.size * tw.scale * 0.5
		c_w  := tw.position + bc.center * tw.scale
		w_min := c_w - half
		w_max := c_w + half
		if w_min.y <= ground_y + 0.25 && w_max.y >= ground_y - 0.35 && w_max.y <= ground_y + 0.45 &&
		   (w_max.y - w_min.y) <= 1.25 && (w_max.x - w_min.x) >= 1.5 && (w_max.z - w_min.z) >= 1.5 {
			append(&receivers, CSG_Ground_Receiver{
				min_xz = {w_min.x, w_min.z},
				max_xz = {w_max.x, w_max.z},
				top_y  = w_max.y,
			})
		}
	}

	// 4. Merge adjacent/overlapping axis-aligned rectangular floor chunks (`plane_count == 0`)
	//    so un-blasted multi-chunk floors collapse into single large rectangles!
	merged_any := true
	for merged_any && len(receivers) > 1 {
		merged_any = false
		outer_m: for i := 0; i < len(receivers); i += 1 {
			ra := receivers[i]
			if ra.plane_count > 0 do continue
			for j := i + 1; j < len(receivers); j += 1 {
				rb := receivers[j]
				if rb.plane_count > 0 || abs(ra.top_y - rb.top_y) > 0.03 do continue

				// Check if one rectangle completely contains the other
				if ra.min_xz.x <= rb.min_xz.x + 0.02 && ra.max_xz.x >= rb.max_xz.x - 0.02 &&
				   ra.min_xz.y <= rb.min_xz.y + 0.02 && ra.max_xz.y >= rb.max_xz.y - 0.02 {
					ordered_remove(&receivers, j)
					merged_any = true
					break outer_m
				}
				if rb.min_xz.x <= ra.min_xz.x + 0.02 && rb.max_xz.x >= ra.max_xz.x - 0.02 &&
				   rb.min_xz.y <= ra.min_xz.y + 0.02 && rb.max_xz.y >= ra.max_xz.y - 0.02 {
					receivers[i] = rb
					ordered_remove(&receivers, j)
					merged_any = true
					break outer_m
				}

				// Same Z span and touching/overlapping X span
				if abs(ra.min_xz.y - rb.min_xz.y) <= 0.03 && abs(ra.max_xz.y - rb.max_xz.y) <= 0.03 &&
				   ra.max_xz.x >= rb.min_xz.x - 0.05 && rb.max_xz.x >= ra.min_xz.x - 0.05 {
					receivers[i].min_xz.x = min(ra.min_xz.x, rb.min_xz.x)
					receivers[i].max_xz.x = max(ra.max_xz.x, rb.max_xz.x)
					ordered_remove(&receivers, j)
					merged_any = true
					break outer_m
				}

				// Same X span and touching/overlapping Z span
				if abs(ra.min_xz.x - rb.min_xz.x) <= 0.03 && abs(ra.max_xz.x - rb.max_xz.x) <= 0.03 &&
				   ra.max_xz.y >= rb.min_xz.y - 0.05 && rb.max_xz.y >= ra.min_xz.y - 0.05 {
					receivers[i].min_xz.y = min(ra.min_xz.y, rb.min_xz.y)
					receivers[i].max_xz.y = max(ra.max_xz.y, rb.max_xz.y)
					ordered_remove(&receivers, j)
					merged_any = true
					break outer_m
				}
			}
		}
	}

	for r in receivers {
		sig = hash_f(sig, r.min_xz.x)
		sig = hash_f(sig, r.min_xz.y)
		sig = hash_f(sig, r.max_xz.x)
		sig = hash_f(sig, r.max_xz.y)
		sig = hash_f(sig, r.top_y)
		sig = (sig ~ u64(r.plane_count)) * 1099511628211
	}
	return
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
	has_deform := (vol.soft_deform_enabled && len(vol.soft_deform_stamps) > 0) || vol.deform_debug_heatmap
	skip_hidden_outer_upload := gfx.device() != nil && vol.is_faker_mesh && vol.faker_hide_outer_shell &&
	                            !engine.asset_guid_is_empty(vol.faker_mesh_guid) && !has_deform &&
	                            len(vol.detail_instances) == 0 && len(vol.glass_panes) == 0
	for coord, ch in vol.chunks {
		if engine.asset_guid_is_empty(ch.chunk_mesh_guid) {
			ch.chunk_mesh_guid = _make_chunk_procedural_guid(vol.owner, coord)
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
					up_ok = csg_gpu_deform_upload_and_dispatch(vol, ch.chunk_mesh_guid, ch.verts[:], ch.indices[:], ch.submeshes[:], mark_sdf_dirty = !vol.is_dynamic_rigidbody)
				}
				if !up_ok {
					csg_gpu_deform_free_guid(ch.chunk_mesh_guid)
					upload_verts: []gfx.Vertex            = ch.verts[:]
					upload_inds:  []u32                   = ch.indices[:]
					upload_subs:  []engine.Mesh_Submesh   = ch.submeshes[:]
					if has_deform {
						upload_verts, upload_inds, upload_subs = csg_tessellate_and_deform_mesh(vol, ch.verts[:], ch.indices[:], ch.submeshes[:], context.temp_allocator)
					}
					_, up_ok = engine.mesh_upsert_procedural(ch.chunk_mesh_guid, upload_verts, upload_inds, upload_subs, keep_cpu_buffers = false, mark_sdf_dirty = !vol.is_dynamic_rigidbody)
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
	vol.gpu_dirty = any_chunk_dirty
	vol.deform_gpu_dirty = false

	if skip_hidden_outer_upload {
		_upload_faker_clipped_meshes_now(vol)
		if engine.mesh_is_cached(vol.mesh_guid) {
			engine.mesh_remove_procedural(vol.mesh_guid, !vol.is_dynamic_rigidbody)
		}
		return
	}

	// 1. Build batched GPU mesh for surviving procedural `CSG_Detail_Instance` items (opaque):
	dg_guid := make_detail_and_glass_guid(vol.owner)
	dg_verts_slice: []gfx.Vertex = nil
	dg_indices_slice: []u32 = nil
	sun_vec := [3]f32{0, 0, 0}
	if len(vol.detail_instances) > 0 {
		dg_verts := make([dynamic]gfx.Vertex, 0, 256, context.temp_allocator)
		dg_indices := make([dynamic]u32, 0, 512, context.temp_allocator)
		_append_detail_instances_and_glass_to_gpu_mesh(vol, &dg_verts, &dg_indices, sun_vec, include_glass = false)
		dg_verts_slice = dg_verts[:]
		dg_indices_slice = dg_indices[:]
	}
	if len(dg_verts_slice) > 0 && len(dg_indices_slice) > 0 {
		upload_dg := dg_verts_slice
		if has_deform {
			upload_dg, _, _ = csg_build_deformed_vertex_buffer(vol, dg_verts_slice, context.temp_allocator)
		}
		engine.mesh_upsert_procedural(dg_guid, upload_dg, dg_indices_slice, nil, keep_cpu_buffers = true)
	} else if engine.mesh_is_cached(dg_guid) {
		engine.mesh_remove_procedural(dg_guid)
	}

	// 2. Build dedicated translucent see-through `CSG_Glass_Pane` mesh (`glass_guid`), sorted after opaque geometry!
	glass_guid := make_glass_pane_guid(vol.owner)
	if len(vol.glass_panes) > 0 {
		glass_verts := make([dynamic]gfx.Vertex, 0, 256, context.temp_allocator)
		glass_indices := make([dynamic]u32, 0, 512, context.temp_allocator)
		_append_glass_panes_to_gpu_mesh(vol, &glass_verts, &glass_indices, sun_vec)
		if len(glass_verts) > 0 && len(glass_indices) > 0 {
			engine.mesh_upsert_procedural(glass_guid, glass_verts[:], glass_indices[:], nil, keep_cpu_buffers = true)
		} else if engine.mesh_is_cached(glass_guid) {
			engine.mesh_remove_procedural(glass_guid)
		}
	} else if engine.mesh_is_cached(glass_guid) {
		engine.mesh_remove_procedural(glass_guid)
	}

	// 3. Build clipped Faker CSG inner mesh (`A` inside `B`) and interior cut cap (`B` inside `A`)!
	_upload_faker_clipped_meshes_now(vol)

	// Per-chunk meshes uploaded cleanly: skip duplicate unified `vol.mesh_guid` repack & GPU upload.
	if !any_chunk_dirty && has_nonempty_chunk {
		if engine.mesh_is_cached(vol.mesh_guid) {
			engine.mesh_remove_procedural(vol.mesh_guid, !vol.is_dynamic_rigidbody)
		}
		return
	}

	if total_v == 0 || total_i == 0 {
		if engine.mesh_is_cached(vol.mesh_guid) {
			engine.mesh_remove_procedural(vol.mesh_guid, !vol.is_dynamic_rigidbody)
		}
		return
	}

	all_verts := make([dynamic]gfx.Vertex, 0, total_v + len(dg_verts_slice), context.temp_allocator)
	all_indices := make([dynamic]u32, 0, total_i + len(dg_indices_slice), context.temp_allocator)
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
		if slot == 0 && len(dg_verts_slice) > 0 && len(dg_indices_slice) > 0 {
			dg_base := u32(len(all_verts))
			append(&all_verts, ..dg_verts_slice)
			for di in dg_indices_slice {
				append(&all_indices, dg_base + di)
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

	engine.mesh_upsert_procedural(vol.mesh_guid, all_verts[:], all_indices[:], all_submeshes[:], keep_cpu_buffers = false, mark_sdf_dirty = !vol.is_dynamic_rigidbody)
}

// Marks the volume's GPU mesh dirty so `csg_render_collector` uploads it safely before the next render pass
// (or uploads immediately in headless tests where `gfx.device() == nil`).
csg_volume_repack_gpu_mesh :: proc(vol: ^CSGVolume) {
	if vol == nil || vol.owner == {} do return
	_ensure_volume_guids(vol)
	vol.gpu_dirty = true
	vol.faker_async_clip_gen += 1
	vol.faker_async_in_flight = false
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
		if !vol.enabled || vol.is_dynamic_rigidbody do continue
		h = h * 1315423911 + u64(vol.owner.index) * 31 + u64(vol.owner.generation)
		flags := (vol.enabled ? u64(1) : u64(0)) | ((vol.is_dynamic_rigidbody ? u64(2) : u64(0))) | ((vol.compiled ? u64(4) : u64(0)))
		h ~= flags * 2654435761
		m0 := transmute([2]u64)vol.custom_material_guid
		m1 := transmute([2]u64)vol.faker_material_guid
		h ~= m0[0] * 17 ~ m0[1] * 31 ~ m1[0] * 13 ~ m1[1] * 7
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
		if !vol.enabled do continue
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
		_check_mat(vol.custom_material_guid, &max_p, &best_col)
		_check_mat(vol.faker_material_guid, &max_p, &best_col)
		_check_mat(vol.faker_cut_material_guid, &max_p, &best_col)
		for mg in vol.cut_material_palette {
			_check_mat(mg, &max_p, &best_col)
		}
		if max_p <= 0.1 && engine.asset_guid_is_empty(vol.custom_material_guid) && engine.asset_guid_is_empty(vol.faker_material_guid) {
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
			if !has_b && vol.has_cached_local_aabb {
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

csg_collect_ddgi_emissive_samples :: proc(cam_pos: [3]f32, out: ^[dynamic]engine.DDGI_Emissive_Sample) {
	_csg_ddgi_emissive_collector(cam_pos, out)
}

@(private = "file")
_csg_world_sdf_cut_collector :: proc(out_cuts: ^[dynamic]gfx.SDF_Cut_Sphere) {
	w := engine.ctx_world()
	if w == nil || out_cuts == nil do return
	it := engine.pool_iterator(csg_volumes(w))
	for vol, _ in engine.pool_next(&it) {
		if !vol.enabled || vol.is_dynamic_rigidbody || !vol.compiled do continue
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
		if !vol.enabled || vol.is_dynamic_rigidbody do continue
		if !engine.transform_active_in_hierarchy(vol.owner) do continue
		if !vol.compiled do continue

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
		vol_mat := vol.faker_material_guid if (vol.is_faker_mesh && vol.faker_material_guid != {}) else vol.custom_material_guid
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
		if !vol.enabled || vol.is_dynamic_rigidbody do continue
		if !engine.transform_active_in_hierarchy(vol.owner) do continue
		if !vol.compiled do continue

		tw := engine.transform_world(vol.owner)
		model := engine.trs_matrix(tw.position, tw.rotation, tw.scale)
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
					emit(emit_user, p0, p1, p2)
				}
			} else {
				faces := make([dynamic]CSG_Face_Poly, 0, 16, context.temp_allocator)
				emit_hull_list_nav :: proc(hulls: []CSG_Convex, model: matrix[4, 4]f32, faces: ^[dynamic]CSG_Face_Poly, emit: engine.Nav_Geometry_Emit_Proc, emit_user: rawptr) {
					for h in hulls {
						clear(faces)
						convex_extract_faces(h, faces, context.temp_allocator)
						for fp in faces {
							if len(fp.verts) < 3 do continue
							p0 := (model * [4]f32{fp.verts[0].x, fp.verts[0].y, fp.verts[0].z, 1.0}).xyz
							for k in 1 ..< len(fp.verts) - 1 {
								p1 := (model * [4]f32{fp.verts[k].x,     fp.verts[k].y,     fp.verts[k].z,     1.0}).xyz
								p2 := (model * [4]f32{fp.verts[k + 1].x, fp.verts[k + 1].y, fp.verts[k + 1].z, 1.0}).xyz
								emit(emit_user, p0, p1, p2)
							}
						}
					}
				}
				emit_hull_list_nav(ch.destructible_hulls[:], model, &faces, emit, emit_user)
				emit_hull_list_nav(ch.indestructible_hulls[:], model, &faces, emit, emit_user)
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
	if !vol.has_cached_local_aabb || len(vol.detail_instances) > 0 || len(vol.glass_panes) > 0 {
		return {}, {}, false
	}
	pad := f32(0.50) if vol.is_faker_mesh else f32(0.15)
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
	if vols.count >= 32 && view.has_frustum && engine.job_system_worker_count() > 0 {
		items := make([dynamic]_CSG_Cull_Item, 0, vols.count, context.temp_allocator)
		it := engine.pool_iterator(vols)
		for vol, _ in engine.pool_next(&it) {
			if !vol.enabled do continue
			owner_h := engine.Transform_Handle(vol.owner)
			t := engine.pool_get(&w.transforms, engine.Handle(owner_h))
			if t == nil || !engine.transform_active_in_hierarchy(vol.owner) do continue
			if t.render_layer & view.layer_mask == 0 do continue
			if !vol.compiled || len(vol.brush_aabbs) != len(vol.brushes) {
				csg_volume_rebuild(vol)
			}
			bmin, bmax, can_pre_cull := _csg_vol_pre_cull_bounds(vol)
			append(&items, _CSG_Cull_Item{
				vol          = vol,
				owner_h      = owner_h,
				tw           = engine.transform_world(owner_h),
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
		if !vol.enabled do continue
		// Fast-skip non-shadow dynamic rubble during 360° shadow/probe passes (0 map lookups, 0 allocations!)
		if !view.has_frustum && vol.is_dynamic_rigidbody && !vol.cast_planar_shadows do continue

		owner_h := engine.Transform_Handle(vol.owner)
		t := engine.pool_get(&w.transforms, engine.Handle(owner_h))
		if t == nil || !engine.transform_active_in_hierarchy(vol.owner) do continue
		if t.render_layer & view.layer_mask == 0 do continue

		if !vol.compiled || len(vol.brush_aabbs) != len(vol.brushes) {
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

		small_chunks: [8]^CSG_Chunk
		small_cnt := 0
		var_chunks: [dynamic]^CSG_Chunk
		use_dyn_chunks := len(vol.chunks) > len(small_chunks)
		if use_dyn_chunks {
			var_chunks = make([dynamic]^CSG_Chunk, 0, len(vol.chunks), context.temp_allocator)
		}
		is_hidden_faker := gfx.device() != nil && vol.is_faker_mesh && vol.faker_hide_outer_shell &&
		                   !engine.asset_guid_is_empty(vol.faker_mesh_guid) && len(vol.detail_instances) == 0 && len(vol.glass_panes) == 0
		any_chunk_needs_upload := vol.gpu_dirty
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

		if vol.deform_gpu_dirty && !any_chunk_needs_upload && gfx.device() != nil {
			if !csg_gpu_deform_dispatch_volume(vol) {
				vol.gpu_dirty = true
				any_chunk_needs_upload = true
			}
		}

		if any_chunk_needs_upload {
			if is_hidden_faker {
				if !vol.faker_async_in_flight {
					if !csg_dispatch_async_faker_clip(vol) {
						csg_volume_upload_gpu_now(vol)
					}
				}
			} else {
				csg_volume_upload_gpu_now(vol)
			}
		}

		has_faker := vol.is_faker_mesh && !engine.asset_guid_is_empty(vol.faker_mesh_guid)
		has_dg := false
		dg_guid: engine.Asset_GUID
		if len(vol.detail_instances) > 0 {
			dg_guid = make_detail_and_glass_guid(vol.owner)
			has_dg = !engine.asset_guid_is_empty(dg_guid) && engine.mesh_is_cached(dg_guid)
		}
		has_glass := false
		glass_guid: engine.Asset_GUID
		if len(vol.glass_panes) > 0 {
			glass_guid = make_glass_pane_guid(vol.owner)
			has_glass = !engine.asset_guid_is_empty(glass_guid) && engine.mesh_is_cached(glass_guid)
		}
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
		if !has_nonempty_chunk && !has_unified && !has_dg && !has_glass && !has_faker {
			return
		}

		var_mats: []engine.Asset_GUID = nil
		outer_mat := vol.custom_material_guid
		if engine.asset_guid_is_empty(outer_mat) && (!vol.is_faker_mesh || engine.asset_guid_is_empty(vol.faker_material_guid)) {
			if _, mr := engine.transform_get_comp(owner_h, engine.MeshRenderer); mr != nil && len(mr.materials) > 0 {
				outer_mat = mr.materials[0]
			}
		}
		cut_mat := vol.faker_cut_material_guid if !engine.asset_guid_is_empty(vol.faker_cut_material_guid) else outer_mat
		if vol.soft_deform_enabled && len(vol.soft_deform_stamps) > 0 && !engine.asset_guid_is_empty(vol.damage_material_guid) {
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

		// If an explicit custom `.mat` was assigned or removed live in the Inspector, sync `white_vcol` immediately!
		has_cmat := !engine.asset_guid_is_empty(outer_mat)
		if has_cmat != vol.last_custom_mat_white && !vol.is_faker_mesh {
			vol.last_custom_mat_white = has_cmat
			csg_volume_rebuild(vol)
		}

		// "Faker Mesh" Hybrid Rendering Rule:
		// If `vol.is_faker_mesh` is enabled:
		//   - Inner Mesh `A` (`vol.faker_mesh_guid`) is ALWAYS rendered as an instance inside `B`
		//     (clipped to `B` if `B` was boolean-carved/sliced, and soft-deformed if `vol.faker_transfer_dents` is on).
		//   - Outer CSG Collider `B` (`vol`) is hidden on the outside (`vol.faker_hide_outer_shell`),
		//     and only renders `B`'s interior cut surfaces where `B` cuts INSIDE `A`!
		skip_outer_csg_chunks := false
		if vol.is_faker_mesh && !engine.asset_guid_is_empty(vol.faker_mesh_guid) {
			skip_outer_csg_chunks = _collect_faker_mesh_commands(vol, owner_h, model_mat, var_mats, out)
		} else if (vol.is_faker_mesh || vol.is_ghoul_bone_csg) && vol.faker_hide_outer_shell {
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
								unlit_heatmap = vol.deform_debug_heatmap,
								no_shadow     = !vol.cast_planar_shadows,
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
							unlit_heatmap = vol.deform_debug_heatmap,
							no_shadow     = !vol.cast_planar_shadows,
						},
					})
				}
			}
		}

		// 1. Opaque Detail Instances mesh
		if has_dg {
			visible := true
			if view.has_frustum {
				if bmin, bmax, has_b := engine.mesh_cached_bounds(dg_guid, 0); has_b {
					visible = engine.render_view_frustum_test_aabb(view, bmin, bmax, model_mat)
				}
			}
			if visible {
				append(out, engine.Render_Command{
					owner   = owner_h,
					variant = engine.Draw_Mesh{
						mesh          = dg_guid,
						part          = 0,
						model         = model_mat,
						unlit_heatmap = vol.deform_debug_heatmap,
						no_shadow     = !vol.cast_planar_shadows,
					},
				})
			}
		}
		// 2. Translucent See-Through Glass Panes mesh (bound to `csg_glass_material_guid()` which sorts LAST after opaque meshes!)
		if has_glass {
			visible := true
			if view.has_frustum {
				if bmin, bmax, has_b := engine.mesh_cached_bounds(glass_guid, 0); has_b {
					visible = engine.render_view_frustum_test_aabb(view, bmin, bmax, model_mat)
				}
			}
			if visible {
				glass_mat_guid := csg_ensure_glass_material_ready()
				glass_mats := make([]engine.Asset_GUID, 1, context.temp_allocator)
				glass_mats[0] = glass_mat_guid
				append(out, engine.Render_Command{
					owner   = owner_h,
					variant = engine.Draw_Mesh{
						mesh      = glass_guid,
						part      = 0,
						model     = model_mat,
						materials = glass_mats,
						no_shadow = true,
					},
				})
			}
		}

		// Render any surviving `Custom_Mesh_Asset` CSG-bound detail instances (`!inst.destroyed_in_ram`)
		for inst in vol.detail_instances {
			if inst.destroyed_in_ram || inst.preset != .Custom_Mesh_Asset || engine.asset_guid_is_empty(inst.custom_mesh) do continue
			q_yaw := linalg.quaternion_angle_axis_f32(inst.yaw_deg * (math.PI / 180.0), [3]f32{0, 1, 0})
			inst_local_mat := engine.trs_matrix(inst.local_pos, {q_yaw.x, q_yaw.y, q_yaw.z, q_yaw.w}, inst.scale)
			append(out, engine.Render_Command{
				owner   = owner_h,
				variant = engine.Draw_Mesh{
					mesh      = inst.custom_mesh,
					part      = 0,
					model     = model_mat * inst_local_mat,
					no_shadow = !vol.cast_planar_shadows,
				},
			})
		}
}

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
	if owner == {} || vol == nil || !vol.enabled || vol.is_ghoul_bone_csg do return
	w := engine.ctx_world()
	if w == nil || !engine.pool_valid(&w.transforms, engine.Handle(owner)) do return

	if _, rb := engine.transform_get_comp(owner, physics3d.Rigidbody); rb != nil {
		if rb.enabled && !rb.is_kinematic {
			vol.is_dynamic_rigidbody = true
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
			convex_list_subtract(&e.hulls, nh, alloc)
		}
	}
}

@(private = "file")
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

@(private = "file")
_csg_vol_has_custom_material :: proc(vol: ^CSGVolume) -> bool {
	if vol == nil do return false
	if !engine.asset_guid_is_empty(vol.custom_material_guid) do return true
	if vol.is_faker_mesh && !engine.asset_guid_is_empty(vol.faker_material_guid) do return true
	if _, mr := engine.transform_get_comp(vol.owner, engine.MeshRenderer); mr != nil && len(mr.materials) > 0 {
		for mg in mr.materials {
			if !engine.asset_guid_is_empty(mg) do return true
		}
	}
	return false
}

// Rebuilds the `CSGVolume` from its authored `brushes` array (and any detached `runtime_hulls`)
// into 8m^3 spatial chunks, subdividing oversized brushes along chunk boundaries so even huge
// single-volume CSG worlds stay fast and crash-free, updates SOA `brush_aabbs`, re-applies
// recorded blast craters per-chunk if `preserve_craters_on_rebuild` is enabled, triangulates all
// chunks, and marks the GPU mesh ready.
@(private = "file")
_csg_mark_world_sdf_dirty :: #force_inline proc() {
	if gfx.device() != nil {
		engine.world_sdf_mark_dirty_debounced(12)
	} else {
		engine.world_sdf_mark_dirty()
	}
}

csg_volume_rebuild :: proc(vol: ^CSGVolume) {
	csg_volume_rebuild_impl(vol, false)
}

csg_volume_rebuild_hulls_only :: proc(vol: ^CSGVolume) {
	csg_volume_rebuild_impl(vol, true)
}

csg_volume_rebuild_impl :: proc(vol: ^CSGVolume, skip_triangulate: bool) {
	if vol == nil do return
	vol.csg_tri_async_gen += 1
	csg_retire_legacy_primitive_colliders(vol.owner, vol)
	_ensure_volume_guids(vol)

	prev_alloc := context.allocator
	alloc := runtime.default_allocator()
	context.allocator = alloc
	defer context.allocator = prev_alloc

	csg_volume_free_runtime(vol, clear_recorded_blasts = false)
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
	if len(vol.runtime_hulls) > 0 {
		rt_list := make([dynamic]CSG_Convex, 0, len(vol.runtime_hulls), alloc)
		for rh in vol.runtime_hulls {
			if len(rh.planes) >= 4 {
				cloned := convex_clone(rh, alloc)
				if convex_rebuild_bounds_and_prune(&cloned, false) {
					append(&rt_list, cloned)
				} else {
					convex_destroy(&cloned)
				}
			}
		}
		if len(rt_list) > 0 {
			csg_subdivide_hulls_by_grid(&rt_list, vol.chunk_size, alloc)
			append(&entries, _CSG_Add_Entry{
				brush_idx    = -1,
				destructible = true,
				hulls        = rt_list,
			})
		} else {
			delete(rt_list)
		}
	}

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
						convex_list_subtract(&e.hulls, ch_hull, alloc)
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
				convex_list_subtract(&e.hulls, hull, alloc)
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
				ch.chunk_mesh_guid = _make_chunk_procedural_guid(vol.owner, coord)
				ch.dirty_physics = true
				ch.dirty_gpu = true
				vol.chunks[coord] = ch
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
				append(&ch.destructible_hulls, h)
			} else {
				append(&ch.indestructible_hulls, h)
			}
			h.planes = nil
		}
		clear(&e.hulls)
	}

	// 2b. If `preserve_craters_on_rebuild` is enabled, re-apply recorded Red Faction blast craters
	// only to the specific spatial chunks whose AABB overlaps each blast; otherwise clear transient test blasts
	// and restore all CSG-bound detail instances & glass panes to their pristine `.scene` recipe state in RAM!
	if vol.preserve_craters_on_rebuild && len(vol.recorded_blasts) > 0 {
		scorch := [4]u8{255, 255, 255, 255} if !engine.asset_guid_is_empty(vol.faker_cut_material_guid) else [4]u8{88, 80, 74, 255}
		use_vox := (vol.destruction_backend == .Lazy_Voxel_SDF && !vol.is_ghoul_bone_csg)
		use_faker64 := use_vox && _faker_mesh_eligible(vol)
		for rb in vol.recorded_blasts {
			b_min := rb.local_pos - [3]f32{rb.radius, rb.radius, rb.radius}
			b_max := rb.local_pos + [3]f32{rb.radius, rb.radius, rb.radius}
			rb_col  := rb.color if rb.color.a > 0 else scorch
			rb_slot := rb.mat_slot if rb.mat_slot > 0 else 1
			if use_faker64 {
				_ = _apply_faker_cut64_blast(vol, rb.local_pos, rb.radius, rb.seed, csg_settings.blast_jaggedness, rb_col, rb_slot, alloc)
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
					_ = csg_voxel64_carve_blast(ch.voxel_grid64, rb.local_pos, rb.radius, rb.seed, csg_settings.blast_jaggedness, rb_col, rb_slot)
				}
			} else {
				cutter, c_ok := csg_make_blast_convex(rb.local_pos, rb.radius, rb.seed, csg_settings.blast_jaggedness, rb_col, context.temp_allocator, rb_slot)
				if c_ok {
					for _, ch in vol.chunks {
						if len(ch.destructible_hulls) == 0 do continue
						if !aabb_overlaps(ch.aabb_min, ch.aabb_max, b_min, b_max, 0.25) do continue
						convex_list_subtract(&ch.destructible_hulls, cutter, alloc)
					}
				}
			}
		}
		if use_vox && !use_faker64 && vol.is_dynamic_rigidbody {
			for _, ch in vol.chunks {
				if ch != nil && ch.voxel_grid64 != nil && ch.voxel_grid64.has_cuts {
					csg_voxel64_build_coarse_hulls(ch.voxel_grid64, &ch.destructible_hulls, alloc)
				}
			}
		}
		for rb in vol.recorded_blasts {
			_csg_apply_blast_to_instances_and_glass(vol, rb.local_pos, rb.local_pos, rb.radius, 0.0, rb.seed, false)
		}
	} else {
		if !vol.preserve_craters_on_rebuild && vol.recorded_blasts != nil {
			clear(&vol.recorded_blasts)
		}
		csg_volume_restore_ram_state(vol)
	}

	// 3. Smart-clean & triangulate each spatial chunk,
	//    passing touching hulls from neighboring chunks as `extra_sibling_hulls` so inter-chunk seam faces are 100% clipped!
	sun_vec := [3]f32{0, 0, 0}
	white_vcol := _csg_vol_has_custom_material(vol)
	vol.last_custom_mat_white = white_vcol
	for _, ch in vol.chunks {
		if ch.voxel_grid64 == nil && len(ch.destructible_hulls) > 0 {
			_ = csg_clean_and_simplify_hulls(&ch.destructible_hulls, alloc)
		}
		if len(ch.indestructible_hulls) > 0 {
			_ = csg_clean_and_simplify_hulls(&ch.indestructible_hulls, alloc)
		}
	}

	has_deform := (vol.soft_deform_enabled && len(vol.soft_deform_stamps) > 0) || vol.deform_debug_heatmap
	skip_outer_mesh := vol.is_faker_mesh && vol.faker_hide_outer_shell &&
	                   !engine.asset_guid_is_empty(vol.faker_mesh_guid) && !has_deform &&
	                   len(vol.detail_instances) == 0 && len(vol.glass_panes) == 0

	combined_hulls := make([dynamic]CSG_Convex, 0, 32, context.temp_allocator)
	neighbor_hulls := make([dynamic]CSG_Convex, 0, 32, context.temp_allocator)
	for c_key, ch in vol.chunks {
		if ch.voxel_grid64 != nil && ch.voxel_grid64.has_cuts {
			if !skip_triangulate {
				csg_voxel64_triangulate_fcsg_chunk(ch.voxel_grid64, ch.indestructible_hulls[:], &ch.verts, &ch.indices, &ch.submeshes, sun_vec, white_vcol)
				ch.dirty_gpu = true
			}
			ch.dirty_physics = true
			continue
		}
		if skip_outer_mesh || skip_triangulate {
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
	vol.compiled = true
	vol.has_cached_local_aabb = false
	_, _, _ = csg_volume_local_aabb(vol)
	if !skip_triangulate {
		csg_volume_repack_gpu_mesh(vol)
	}
	if !vol.is_dynamic_rigidbody {
		_csg_mark_world_sdf_dirty()
	}
}

// Updates and synchronizes SDF physics colliders from the CURRENT chunk geometry
// (including any blasted craters!) WITHOUT rebuilding or resetting destroyed meshes!
csg_volume_sync_colliders_only :: proc(vol: ^CSGVolume) {
	if vol == nil || vol.faker_hold_physics_until_clipped do return
	csg_retire_legacy_primitive_colliders(vol.owner, vol)
	if !vol.compiled {
		csg_volume_rebuild(vol)
	}
	if w := engine.ctx_world(); w != nil && physics3d._state.world_ready {
		vol.physics_world_id = w.id
	}
	faker_synced := false
	if physics3d._state.world_ready && !vol.is_dynamic_rigidbody {
		faker_synced = _sync_analytic_prims_physics_body(vol, false)
		if !faker_synced {
			faker_synced = _sync_faker_mesh_physics_body(vol, false)
		}
	}
	if !faker_synced && !vol.is_dynamic_rigidbody {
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
			if physics3d._state.world_ready && !vol.is_dynamic_rigidbody {
				_sync_chunk_physics_body(vol, ch)
			}
		}
	}
	for &gp in vol.glass_panes {
		gp.dirty_physics = true
		if physics3d._state.world_ready {
			csg_sync_glass_pane_physics(vol, &gp)
		}
	}
	if physics3d._state.world_ready && vol.is_dynamic_rigidbody {
		_sync_volume_dynamic_body(vol, true)
	}
	if w := engine.ctx_world(); w != nil && vol.owner != {} && engine.pool_valid(&w.transforms, engine.Handle(vol.owner)) {
		tw := engine.transform_world(vol.owner)
		vol.last_physics_pos = tw.position
		vol.last_physics_rot = tw.rotation
		vol.has_physics_sync = true
	}
}

// Explicitly clears all recorded Red Faction blast craters, popped detail instances, and shattered glass cells
// in RAM and restores the volume to its pristine `.scene` CAD recipe!
csg_volume_reset_craters :: proc(vol: ^CSGVolume) {
	if vol == nil do return
	if vol.recorded_blasts != nil {
		clear(&vol.recorded_blasts)
	}
	csg_volume_reset_soft_deform(vol)
	csg_volume_restore_ram_state(vol)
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
	if !vol.compiled {
		csg_volume_rebuild(vol)
	}

	prev_alloc := context.allocator
	alloc := runtime.default_allocator()
	context.allocator = alloc
	defer context.allocator = prev_alloc

	baked := make([dynamic]CSG_Convex, 0, 32, alloc)
	for _, ch in vol.chunks {
		if ch == nil do continue
		for h in ch.destructible_hulls {
			if len(h.planes) >= 4 {
				append(&baked, convex_clone(h, alloc))
			}
		}
		for h in ch.indestructible_hulls {
			if len(h.planes) >= 4 {
				append(&baked, convex_clone(h, alloc))
			}
		}
	}
	if len(baked) == 0 {
		delete(baked)
		return 0
	}
	if len(baked) > 1 {
		_ = csg_clean_and_simplify_hulls(&baked, alloc)
	}

	// Replace `runtime_hulls` with the baked convex polyhedra and clear the construction history
	if vol.runtime_hulls != nil {
		for &rh in vol.runtime_hulls do convex_destroy(&rh)
		delete(vol.runtime_hulls)
	}
	vol.runtime_hulls = baked

	if vol.brushes != nil {
		context.allocator = prev_alloc
		for &b in vol.brushes {
			if len(b.name) > 0 do delete(b.name)
			if b.profile_points != nil do delete(b.profile_points)
		}
		clear(&vol.brushes)
		context.allocator = alloc
	}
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
	if vol == nil do return 0
	if !engine.asset_guid_is_empty(cut_material_override) && engine.asset_guid_is_empty(vol.faker_cut_material_guid) {
		vol.faker_cut_material_guid = cut_material_override
	}
	cap_slot := csg_volume_register_cut_material(vol, cut_material_override)
	cap_col  := cut_albedo_override
	if cap_col.a == 0 && !engine.asset_guid_is_empty(cut_material_override) {
		cap_col = {255, 255, 255, 255}
	}
	_flush_in_flight_worker_blasts()
	if !vol.compiled {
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

	prev_alloc := context.allocator
	alloc := runtime.default_allocator()
	context.allocator = alloc
	defer context.allocator = prev_alloc

	saved_vox_blasts := make([dynamic]CSG_Recorded_Blast, 0, len(vol.recorded_blasts), context.temp_allocator)
	if vol.destruction_backend == .Lazy_Voxel_SDF && len(vol.recorded_blasts) > 0 && !vol.is_ghoul_bone_csg {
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
					append(&extracted, ic)
				}
			}
		}
		if len(extracted) > 0 {
			for &rh in vol.runtime_hulls do convex_destroy(&rh)
			delete(vol.runtime_hulls)
			vol.runtime_hulls = extracted
			context.allocator = prev_alloc
			for &b in vol.brushes {
				if len(b.name) > 0 do delete(b.name)
				if b.profile_points != nil do delete(b.profile_points)
			}
			context.allocator = alloc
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
	if vol.is_ghoul_bone_csg && eff_mode == .Split_Both {
		is_trunk := false
		if w != nil && vol.owner != {} {
			if bt := engine.pool_get(&w.transforms, engine.Handle(vol.owner)); bt != nil {
				// Check if parent transform also has a Ghoul CSGVolume; if not (or name is Hips/Pelvis/Spine/Chest/Root), it's a trunk bone!
				if bt.parent.handle == {} {
					is_trunk = true
				} else {
					_, p_vol := engine.transform_get_comp(engine.Transform_Handle(bt.parent.handle), CSGVolume)
					if p_vol == nil || !p_vol.is_ghoul_bone_csg {
						is_trunk = true
					}
				}
				// Also check bone name for Spine / Chest / Pelvis / Hips / Torso
				if !is_trunk && len(bt.name) >= 4 {
					low_buf: [64]u8
					n_len := min(len(bt.name), 64)
					for ci in 0 ..< n_len {
						ch_c := bt.name[ci]
						if ch_c >= 'A' && ch_c <= 'Z' do ch_c += 32
						low_buf[ci] = ch_c
					}
					low_s := string(low_buf[:n_len])
					has_sub :: proc(s, sub: string) -> bool {
						if len(sub) > len(s) do return false
						for i in 0 ..= len(s) - len(sub) {
							if s[i:i + len(sub)] == sub do return true
						}
						return false
					}
					if (has_sub(low_s, "hip") || has_sub(low_s, "pelvis") || has_sub(low_s, "spine") ||
					    has_sub(low_s, "chest") || has_sub(low_s, "torso") || has_sub(low_s, "waist")) &&
					   !has_sub(low_s, "leg") && !has_sub(low_s, "arm") {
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

	if ghoul_in_place_split {
		g_gap    := max(split_gap, 0.016)
		combined := make([dynamic]CSG_Convex, 0, len(vol.runtime_hulls) * 2, alloc)
		for &h in vol.runtime_hulls {
			sb := csg_clip_convex_by_plane(h, local_normal, local_dist, .Keep_Back,  &combined, g_gap, alloc, cap_slot, cap_col)
			sf := csg_clip_convex_by_plane(h, local_normal, local_dist, .Keep_Front, &combined, g_gap, alloc, cap_slot, cap_col)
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

		// Reject empty air-corner splits on `.fmesh` volumes: if all surviving `.fmesh` sample points lie
		// strictly on one side of the cut, prune the 0-mesh side instead of spawning a ghost rigidbody!
		if vol.is_faker_mesh && !engine.asset_guid_is_empty(vol.faker_mesh_guid) && len(back_hulls) > 0 && len(front_hulls) > 0 {
			if bm_chk := csg_get_or_bake_faker_mesh_sdf(vol.faker_mesh_guid, vol.faker_mesh_local_id); bm_chk != nil {
				if len(bm_chk.brick_pts) > 0 || len(bm_chk.surface_samples) > 0 {
					fsc := vol.faker_mesh_scale
					if linalg.length2(fsc) < 1e-4 do fsc = {1, 1, 1}
					fsc = {max(abs(fsc.x), f32(1e-3)), max(abs(fsc.y), f32(1e-3)), max(abs(fsc.z), f32(1e-3))}
					rx_c := math.to_radians(vol.faker_mesh_rot_deg.x)
					ry_c := math.to_radians(vol.faker_mesh_rot_deg.y)
					rz_c := math.to_radians(vol.faker_mesh_rot_deg.z)
					rq_c := linalg.normalize(linalg.quaternion_from_euler_angles_f32(ry_c, rx_c, rz_c, .YXZ))
					n_chk := linalg.normalize0(local_normal)
					hgap  := clamp(split_gap * 0.5, f32(0.0), f32(0.5))
					has_back_pts  := false
					has_front_pts := false
					pt_in_hulls :: #force_inline proc(p: [3]f32, hs: []CSG_Convex) -> bool {
						for h in hs {
							if !aabb_overlaps(p, p, h.aabb_min, h.aabb_max, 8e-3) do continue
							ok_h := true
							for pl in h.planes {
								if linalg.dot(pl.normal, p) - pl.dist > 8e-3 { ok_h = false; break }
							}
							if ok_h do return true
						}
						return false
					}
					// Check both coarse brick centers AND dense surface samples so thin valid slivers (<10cm) survive!
					sample_sets := [2][][3]f32{bm_chk.brick_pts[:], bm_chk.surface_samples[:]}
					outer_sets: for pts in sample_sets {
						for pt in pts {
							ploc := linalg.quaternion128_mul_vector3(rq_c, pt * fsc) + vol.faker_mesh_offset
							surv := true
							for sp in vol.faker_slice_planes {
								if sp.x * ploc.x + sp.y * ploc.y + sp.z * ploc.z - sp.w > 4e-3 { surv = false; break }
							}
							if !surv do continue
							if !has_back_pts && linalg.dot(n_chk, ploc) - (local_dist - hgap) <= 8e-3 && pt_in_hulls(ploc, back_hulls[:]) {
								has_back_pts = true
							}
							if !has_front_pts && linalg.dot(-n_chk, ploc) - (-local_dist - hgap) <= 8e-3 && pt_in_hulls(ploc, front_hulls[:]) {
								has_front_pts = true
							}
							if has_back_pts && has_front_pts do break outer_sets
						}
					}
					if has_back_pts && !has_front_pts {
						for &fh in front_hulls do convex_destroy(&fh)
						clear(&front_hulls)
					} else if has_front_pts && !has_back_pts {
						for &bh in back_hulls do convex_destroy(&bh)
						clear(&back_hulls)
					}
				}
			}
		}

		if len(back_hulls) > 0 && len(front_hulls) > 0 {
			// Helper to compute AABB center of a hull list and shift all planes by `-pivot`
			recenter_hull_list :: proc(list: ^[dynamic]CSG_Convex) -> [3]f32 {
				bmin := [3]f32{ 1e30,  1e30,  1e30}
				bmax := [3]f32{-1e30, -1e30, -1e30}
				for &ch in list^ {
					bmin = linalg.min(bmin, ch.aabb_min)
					bmax = linalg.max(bmax, ch.aabb_max)
				}
				pivot := (bmin + bmax) * 0.5
				if linalg.length2(pivot) > 1e-6 {
					for &ch in list^ {
						for &p in ch.planes {
							p.dist -= linalg.dot(p.normal, pivot)
						}
						convex_rebuild_bounds_and_prune(&ch, prune_redundant = false)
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
			if vol.is_dynamic_rigidbody && physics3d._state.world_ready && physics3d._state.world != nil && physics3d.is_body_valid(vol.dynamic_body) {
				if sw_s := physics3d.physics_world_sdf(); sw_s != nil {
					saved_lin_vel, saved_ang_vel, had_saved_vel = sdf.sdf_body_get_velocity(sw_s, physics3d.body_id_to_sdf(vol.dynamic_body))
				}
			}

			// Free all existing physics static/dynamic bodies on `vol` BEFORE shifting `tr_orig.position`
			// so zero pre-slice ghost colliders remain at the old origin!
			csg_volume_free_runtime(vol, clear_recorded_blasts = false)

			back_pivot  := recenter_hull_list(&back_hulls)
			front_pivot := recenter_hull_list(&front_hulls)

			vol.runtime_hulls = back_hulls
			orig_faker_offset := vol.faker_mesh_offset
			if vol.is_faker_mesh {
				vol.faker_mesh_offset = orig_faker_offset - back_pivot
			}

			parent_h := engine.Transform_Handle(scene.root.handle)
			orig_name := "CSG_Sliced"
			orig_local_rot := tw.rotation
			orig_local_scl := tw.scale
			inv_parent_m := linalg.MATRIX4F32_IDENTITY
			sep_world := [3]f32{0, 0, 0}
			if vol.is_dynamic_rigidbody && split_gap < 0.006 {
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
						inv_parent_m = linalg.inverse(engine.trs_matrix(ptw.position, ptw.rotation, ptw.scale))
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
					new_vol.chunk_size                 = vol_re.chunk_size
					new_vol.ground_y                   = vol_re.ground_y - front_pivot.y
					new_vol.is_dynamic_rigidbody       = vol_re.is_dynamic_rigidbody
					new_vol.enable_structural_collapse = vol_re.enable_structural_collapse
					new_vol.spawn_debris               = vol_re.spawn_debris
					if vol_re.is_dynamic_rigidbody {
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
						new_vol.cast_planar_shadows = vol_re.cast_planar_shadows && max(f_ext.x, max(f_ext.y, f_ext.z)) >= 0.85
						if max(b_ext.x, max(b_ext.y, b_ext.z)) < 0.85 {
							vol_re.cast_planar_shadows = false
						}
					} else {
						new_vol.cast_planar_shadows = vol_re.cast_planar_shadows
					}
					new_vol.debris_collider_mode       = vol_re.debris_collider_mode
					new_vol.material_preset            = vol_re.material_preset
					new_vol.custom_material_guid       = vol_re.custom_material_guid
					new_vol.damage_material_guid       = vol_re.damage_material_guid
					new_vol.damage_strain_threshold    = vol_re.damage_strain_threshold
					new_vol.soft_deform_enabled        = vol_re.soft_deform_enabled
					new_vol.is_faker_mesh              = vol_re.is_faker_mesh
					new_vol.faker_mesh_guid            = vol_re.faker_mesh_guid
					new_vol.faker_mesh_local_id        = vol_re.faker_mesh_local_id
					new_vol.faker_material_guid        = vol_re.faker_material_guid
					new_vol.faker_cut_material_guid    = vol_re.faker_cut_material_guid
					new_vol.faker_shape_kind           = vol_re.faker_shape_kind
					new_vol.faker_margin               = vol_re.faker_margin
					new_vol.faker_mesh_scale           = vol_re.faker_mesh_scale
					new_vol.faker_mesh_rot_deg         = vol_re.faker_mesh_rot_deg
					new_vol.faker_mesh_offset          = orig_faker_offset - front_pivot
					new_vol.faker_hide_outer_shell     = vol_re.faker_hide_outer_shell
					new_vol.faker_render_cut_interior  = vol_re.faker_render_cut_interior
					new_vol.faker_transfer_dents       = vol_re.faker_transfer_dents
					new_vol.faker_split_on_slice       = vol_re.faker_split_on_slice
					new_vol.destruction_backend        = vol_re.destruction_backend
					new_vol.collision_channel          = vol_re.collision_channel
					new_vol.blocks_channels            = vol_re.blocks_channels
					new_vol.collision_mask             = vol_re.collision_mask
					new_vol.wrap_mode_used             = vol_re.wrap_mode_used
					new_vol.preserve_craters_on_rebuild = true
					vol_re.preserve_craters_on_rebuild  = true
					vol_re.has_been_sliced             = true
					new_vol.has_been_sliced            = true
					if len(vol_re.analytic_prims) > 0 {
						orig_prims := make([]CSG_Analytic_Prim, len(vol_re.analytic_prims), context.temp_allocator)
						copy(orig_prims, vol_re.analytic_prims[:])
						clear(&vol_re.analytic_prims)
						clear(&new_vol.analytic_prims)
						half_gap := clamp(split_gap * 0.5, f32(0.0), f32(0.5))
						csg_partition_analytic_prims_by_plane(
							orig_prims,
							vol_re.is_faker_mesh,
							orig_faker_offset,
							vol_re.faker_mesh_scale,
							vol_re.faker_mesh_rot_deg,
							local_normal,
							local_dist,
							half_gap,
							back_pivot,
							front_pivot,
							&vol_re.analytic_prims,
							&new_vol.analytic_prims,
						)
					}
					if vol_re.is_faker_mesh {
						orig_planes := make([][4]f32, len(vol_re.faker_slice_planes), context.temp_allocator)
						copy(orig_planes, vol_re.faker_slice_planes[:])
						clear(&vol_re.faker_slice_planes)
						clear(&new_vol.faker_slice_planes)
						for pl in orig_planes {
							p_back  := pl
							p_front := pl
							p_back.w  -= pl.x * back_pivot.x  + pl.y * back_pivot.y  + pl.z * back_pivot.z
							p_front.w -= pl.x * front_pivot.x + pl.y * front_pivot.y + pl.z * front_pivot.z
							append(&vol_re.faker_slice_planes, p_back)
							append(&new_vol.faker_slice_planes, p_front)
						}
						n_sl := linalg.normalize0(local_normal)
						if linalg.length2(n_sl) > 0.5 {
							half_gap := clamp(split_gap * 0.5, f32(0.0), f32(0.5))
							d_back  :=  (local_dist - half_gap) - linalg.dot( n_sl, back_pivot)
							d_front := (-local_dist - half_gap) - linalg.dot(-n_sl, front_pivot)
							append(&vol_re.faker_slice_planes, [4]f32{ n_sl.x,  n_sl.y,  n_sl.z, d_back})
							append(&new_vol.faker_slice_planes, [4]f32{-n_sl.x, -n_sl.y, -n_sl.z, d_front})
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
					if vol_re.is_dynamic_rigidbody && had_saved_vel {
						vol_re.pending_lin_vel = saved_lin_vel
						vol_re.pending_ang_vel = saved_ang_vel
						vol_re.has_pending_vel = true
						new_vol.pending_lin_vel = saved_lin_vel
						new_vol.pending_ang_vel = saved_ang_vel
						new_vol.has_pending_vel = true
					}
					if new_vol.runtime_hulls != nil {
						delete(new_vol.runtime_hulls)
					}
					new_vol.runtime_hulls = front_hulls

					if gfx.device() != nil && vol_re.is_faker_mesh && vol_re.faker_hide_outer_shell && !engine.asset_guid_is_empty(vol_re.faker_mesh_guid) {
						// Build SDF Cube_Array / Convex physics colliders IMMEDIATELY on Frame 0 so sliced .fmesh
						// halves never have a 1..4 frame collider-less window while async visual triangle clipping runs!
						vol_re.faker_stale_pivot_offset = -back_pivot
						new_vol.faker_hide_until_clipped = true

						csg_volume_rebuild(vol_re)
						csg_volume_sync_colliders_only(vol_re)
						csg_volume_rebuild(new_vol)
						csg_volume_sync_colliders_only(new_vol)

						if !csg_dispatch_async_faker_clip(vol_re) {
							vol_re.faker_stale_pivot_offset = {}
						}
						if !csg_dispatch_async_faker_clip(new_vol) {
							new_vol.faker_hide_until_clipped = false
						}
					} else if gfx.device() != nil && engine.job_system_worker_count() > 0 && !vol_re.is_faker_mesh {
						csg_volume_rebuild_hulls_only(vol_re)
						csg_volume_sync_colliders_only(vol_re)
						if !csg_dispatch_async_csg_triangulate(vol_re) {
							csg_volume_rebuild(vol_re)
							csg_volume_sync_colliders_only(vol_re)
						}
						csg_volume_rebuild_hulls_only(new_vol)
						csg_volume_sync_colliders_only(new_vol)
						if !csg_dispatch_async_csg_triangulate(new_vol) {
							csg_volume_rebuild(new_vol)
							csg_volume_sync_colliders_only(new_vol)
						}
					} else {
						csg_volume_rebuild(vol_re)
						csg_volume_sync_colliders_only(vol_re)
						csg_volume_rebuild(new_vol)
						csg_volume_sync_colliders_only(new_vol)
					}
					if new_vol.is_dynamic_rigidbody {
						_csg_register_sliced_debris_volume(engine.Transform_Handle(new_vol.owner), new_vol)
					}
				} else {
					csg_volume_rebuild(new_vol)
					csg_volume_sync_colliders_only(new_vol)
				}
				// Wake sleeping dynamic bodies tightly overlapping the sliced region
				if physics3d._state.world_ready && physics3d._state.world != nil {
					wake_r: f32 = 1.5
					if vlo, vhi, vok := csg_volume_local_aabb(new_vol); vok {
						he := (vhi - vlo) * 0.5 * [3]f32{abs(tw.scale.x), abs(tw.scale.y), abs(tw.scale.z)}
						wake_r = clamp(max(he.x, max(he.y, he.z)) + 0.35, f32(0.5), f32(2.5))
					}
					sdf.sdf_notify_csg_carved(physics3d._state.world, tw.position, wake_r)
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
				vol.has_been_sliced = true
				if len(vol.analytic_prims) > 0 {
					orig_prims := make([]CSG_Analytic_Prim, len(vol.analytic_prims), context.temp_allocator)
					copy(orig_prims, vol.analytic_prims[:])
					clear(&vol.analytic_prims)
					half_gap := clamp(split_gap * 0.5, f32(0.0), f32(0.5))
					csg_partition_analytic_prims_by_plane(
						orig_prims, vol.is_faker_mesh, vol.faker_mesh_offset,
						vol.faker_mesh_scale, vol.faker_mesh_rot_deg,
						local_normal, local_dist, half_gap, {}, {},
						&vol.analytic_prims, nil,
					)
				}
			}
		} else {
			delete(back_hulls)
			vol.runtime_hulls = front_hulls
			if sliced_count > 0 {
				vol.has_been_sliced = true
				if len(vol.analytic_prims) > 0 {
					orig_prims := make([]CSG_Analytic_Prim, len(vol.analytic_prims), context.temp_allocator)
					copy(orig_prims, vol.analytic_prims[:])
					clear(&vol.analytic_prims)
					half_gap := clamp(split_gap * 0.5, f32(0.0), f32(0.5))
					csg_partition_analytic_prims_by_plane(
						orig_prims, vol.is_faker_mesh, vol.faker_mesh_offset,
						vol.faker_mesh_scale, vol.faker_mesh_rot_deg,
						local_normal, local_dist, half_gap, {}, {},
						nil, &vol.analytic_prims,
					)
				}
			}
		}
	} else {
		sliced_count = csg_clip_hull_list_by_plane(&vol.runtime_hulls, local_normal, local_dist, eff_mode, split_gap, alloc, cap_slot, cap_col)
		if sliced_count > 0 {
			vol.has_been_sliced = true
			if len(vol.analytic_prims) > 0 {
				orig_prims := make([]CSG_Analytic_Prim, len(vol.analytic_prims), context.temp_allocator)
				copy(orig_prims, vol.analytic_prims[:])
				clear(&vol.analytic_prims)
				half_gap := clamp(split_gap * 0.5, f32(0.0), f32(0.5))
				keep_back := eff_mode == .Keep_Back
				csg_partition_analytic_prims_by_plane(
					orig_prims, vol.is_faker_mesh, vol.faker_mesh_offset,
					vol.faker_mesh_scale, vol.faker_mesh_rot_deg,
					local_normal, local_dist, half_gap, {}, {},
					&vol.analytic_prims if keep_back else nil,
					nil if keep_back else &vol.analytic_prims,
				)
			}
		}
		if vol.is_faker_mesh && sliced_count > 0 {
			n_sl := linalg.normalize0(local_normal)
			if linalg.length2(n_sl) > 0.5 {
				half_gap := clamp(split_gap * 0.5, f32(0.0), f32(0.5))
				if eff_mode == .Keep_Back {
					append(&vol.faker_slice_planes, [4]f32{ n_sl.x,  n_sl.y,  n_sl.z,  local_dist - half_gap})
				} else if eff_mode == .Keep_Front {
					append(&vol.faker_slice_planes, [4]f32{-n_sl.x, -n_sl.y, -n_sl.z, -local_dist - half_gap})
				}
			}
		}
	}

	if len(saved_vox_blasts) > 0 {
		vol.preserve_craters_on_rebuild = true
		for sb in saved_vox_blasts {
			append(&vol.recorded_blasts, sb)
		}
	}
	csg_volume_rebuild(vol)
	// Pop/hide any CSG-bound detail instances whose backing CSG hull was sliced away by `Keep_Back` / `Keep_Front`!
	if eff_mode != .Split_Both && len(vol.detail_instances) > 0 {
		_csg_apply_blast_to_instances_and_glass(vol, {}, {}, 0.0, 5.0, 777)
		csg_volume_repack_gpu_mesh(vol)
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
	if !vol.compiled || vol.chunks == nil || len(vol.chunks) <= 1 || len(vol.brushes) <= 1 {
		csg_volume_rebuild(vol)
		return len(vol.chunks)
	}

	_ensure_volume_guids(vol)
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
	if len(vol.runtime_hulls) > 0 {
		rt_list := make([dynamic]CSG_Convex, 0, len(vol.runtime_hulls), alloc)
		for rh in vol.runtime_hulls {
			if len(rh.planes) >= 4 && aabb_overlaps(rh.aabb_min, rh.aabb_max, region_min, region_max, 0.05) {
				cloned := convex_clone(rh, alloc)
				if convex_rebuild_bounds_and_prune(&cloned, false) {
					append(&rt_list, cloned)
				} else {
					convex_destroy(&cloned)
				}
			}
		}
		if len(rt_list) > 0 {
			csg_subdivide_hulls_by_grid(&rt_list, cs, alloc)
			append(&entries, _CSG_Add_Entry{
				brush_idx    = -1,
				destructible = true,
				hulls        = rt_list,
			})
		} else {
			delete(rt_list)
		}
	}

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
					for &e in entries do convex_list_subtract(&e.hulls, ch_hull, alloc)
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
				convex_list_subtract(&e.hulls, hull, alloc)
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
				ch.chunk_mesh_guid = _make_chunk_procedural_guid(vol.owner, coord)
				ch.dirty_physics = true
				ch.dirty_gpu = true
				vol.chunks[coord] = ch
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
	if vol.preserve_craters_on_rebuild && len(vol.recorded_blasts) > 0 && len(touched_chunks) > 0 {
		scorch := [4]u8{255, 255, 255, 255} if !engine.asset_guid_is_empty(vol.faker_cut_material_guid) else [4]u8{88, 80, 74, 255}
		use_vox := (vol.destruction_backend == .Lazy_Voxel_SDF && !vol.is_ghoul_bone_csg)
		for rb in vol.recorded_blasts {
			b_min := rb.local_pos - [3]f32{rb.radius, rb.radius, rb.radius}
			b_max := rb.local_pos + [3]f32{rb.radius, rb.radius, rb.radius}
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
					_ = csg_voxel64_carve_blast(ch.voxel_grid64, rb.local_pos, rb.radius, rb.seed, csg_settings.blast_jaggedness, rb_col, rb_slot)
				}
			} else {
				cutter, c_ok := csg_make_blast_convex(rb.local_pos, rb.radius, rb.seed, csg_settings.blast_jaggedness, rb_col, context.temp_allocator, rb_slot)
				if c_ok {
					for _, ch in touched_chunks {
						if len(ch.destructible_hulls) == 0 do continue
						if !aabb_overlaps(ch.aabb_min, ch.aabb_max, b_min, b_max, 0.25) do continue
						convex_list_subtract(&ch.destructible_hulls, cutter, alloc)
					}
				}
			}
		}
		if use_vox && vol.is_dynamic_rigidbody {
			for _, ch in touched_chunks {
				if ch != nil && ch.voxel_grid64 != nil && ch.voxel_grid64.has_cuts {
					csg_voxel64_build_coarse_hulls(ch.voxel_grid64, &ch.destructible_hulls, alloc)
				}
			}
		}
	}

	// 6. Smart-clean & re-triangulate ONLY the touched dirty chunks!
	sun_vec := [3]f32{0, 0, 0}
	white_vcol_t := _csg_vol_has_custom_material(vol)
	combined_hulls := make([dynamic]CSG_Convex, 0, 32, context.temp_allocator)
	neighbor_hulls := make([dynamic]CSG_Convex, 0, 32, context.temp_allocator)
	for c_key, ch in touched_chunks {
		if ch.voxel_grid64 != nil && ch.voxel_grid64.has_cuts {
			if len(ch.indestructible_hulls) > 0 {
				_ = csg_clean_and_simplify_hulls(&ch.indestructible_hulls, alloc)
			}
			csg_voxel64_triangulate_fcsg_chunk(ch.voxel_grid64, ch.indestructible_hulls[:], &ch.verts, &ch.indices, &ch.submeshes, sun_vec, white_vcol_t)
		} else {
			if len(ch.destructible_hulls) > 0 {
				_ = csg_clean_and_simplify_hulls(&ch.destructible_hulls, alloc)
			}
			if len(ch.indestructible_hulls) > 0 {
				_ = csg_clean_and_simplify_hulls(&ch.indestructible_hulls, alloc)
			}
			clear(&combined_hulls)
			append(&combined_hulls, ..ch.destructible_hulls[:])
			append(&combined_hulls, ..ch.indestructible_hulls[:])
			_csg_gather_neighbor_hulls(vol, c_key, ch, &neighbor_hulls)
			csg_triangulate_hulls(combined_hulls[:], &ch.verts, &ch.indices, &ch.submeshes, sun_vec, neighbor_hulls[:], white_vcol_t)
		}
		ch.dirty_physics = true
		ch.dirty_gpu = true
		rebuilt_chunks += 1
	}

	csg_volume_repack_gpu_mesh(vol)
	vol.compiled = true
	engine.world_sdf_mark_dirty()
	return max(rebuilt_chunks, len(dirty_coords))
}

// Smart CSG Simplifier & Lazy Cleaner for an entire `CSGVolume`:
// Prunes degenerate/lingering sliver hulls, merges sibling split hulls, clips internal seam polygons,
// dissolves collinear vertices, and re-triangulates all chunks.
csg_volume_smart_clean_and_simplify :: proc(vol: ^CSGVolume) -> (cleaned_ops: int) {
	if vol == nil do return 0
	if !vol.compiled {
		csg_volume_rebuild(vol)
		return 1
	}
	prev_alloc := context.allocator
	alloc := runtime.default_allocator()
	context.allocator = alloc
	defer context.allocator = prev_alloc

	sun_vec := [3]f32{0, 0, 0}
	white_vcol_s := _csg_vol_has_custom_material(vol)
	combined_hulls := make([dynamic]CSG_Convex, 0, 32, context.temp_allocator)
	neighbor_hulls := make([dynamic]CSG_Convex, 0, 32, context.temp_allocator)

	for c_key, ch in vol.chunks {
		if ch == nil do continue
		before_tris := len(ch.indices) / 3
		if ch.voxel_grid64 != nil && ch.voxel_grid64.has_cuts {
			csg_voxel64_prune_floating_crumbs(ch.voxel_grid64)
			if vol.is_dynamic_rigidbody {
				csg_voxel64_build_coarse_hulls(ch.voxel_grid64, &ch.destructible_hulls, alloc)
			}
			cleaned_ops += csg_clean_and_simplify_hulls(&ch.indestructible_hulls, alloc)
			csg_voxel64_triangulate_fcsg_chunk(ch.voxel_grid64, ch.indestructible_hulls[:], &ch.verts, &ch.indices, &ch.submeshes, sun_vec, white_vcol_s)
		} else {
			cleaned_ops += csg_clean_and_simplify_hulls(&ch.destructible_hulls, alloc)
			cleaned_ops += csg_clean_and_simplify_hulls(&ch.indestructible_hulls, alloc)
			clear(&combined_hulls)
			append(&combined_hulls, ..ch.destructible_hulls[:])
			append(&combined_hulls, ..ch.indestructible_hulls[:])
			_csg_gather_neighbor_hulls(vol, c_key, ch, &neighbor_hulls)
			csg_triangulate_hulls(combined_hulls[:], &ch.verts, &ch.indices, &ch.submeshes, sun_vec, neighbor_hulls[:], white_vcol_s)
		}
		after_tris := len(ch.indices) / 3
		if before_tris != after_tris {
			cleaned_ops += abs(before_tris - after_tris)
		}
		ch.dirty_gpu = true
		ch.dirty_physics = true
	}
	csg_volume_repack_gpu_mesh(vol)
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
	if !vol.compiled {
		csg_volume_rebuild(vol)
	}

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
	all_verts := make([dynamic]gfx.Vertex, 0, 128, context.temp_allocator)
	all_inds  := make([dynamic]u32, 0, 256, context.temp_allocator)
	all_subs  := make([dynamic]engine.Mesh_Submesh, 0, 2, context.temp_allocator)
	csg_triangulate_hulls(unified_hulls[:], &all_verts, &all_inds, &all_subs, sun_vec, nil, _csg_vol_has_custom_material(vol))
	if len(all_verts) < 3 || len(all_inds) < 3 do return {}

	tw := engine.transform_world(vol.owner)
	root_h := engine.Transform_Handle(scene.root.handle)
	new_h := engine.transform_new("Baked_CSG_Mesh", root_h)
	engine.transform_ensure_unique_name(new_h)
	if nt := engine.pool_get(&w.transforms, engine.Handle(new_h)); nt != nil {
		nt.position = tw.position
		nt.rotation = tw.rotation
		nt.scale    = tw.scale
	}

	_, mf_ptr := engine.transform_add_comp(new_h, .MeshFilter)
	mf := cast(^engine.MeshFilter)mf_ptr
	_, mr_ptr := engine.transform_add_comp(new_h, .MeshRenderer)
	mr := cast(^engine.MeshRenderer)mr_ptr
	if mr != nil do mr.cast_shadows = true

	m_guid := make_procedural_guid(new_h, 0x4241_4B45)
	engine.mesh_upsert_procedural(m_guid, all_verts[:], all_inds[:], nil, keep_cpu_buffers = true)
	if mf != nil {
		mf.mesh = engine.PPtr{guid = m_guid, local_id = 0}
	}
	scene.dirty = true
	return new_h
}

// ============================================================================
// SDF PHYSICS SYNC FOR STATIC CHUNKS & DYNAMIC DEBRIS
// ============================================================================

@(private = "file")
_chunk_world_bounds :: proc(ch: ^CSG_Chunk, tw: engine.Transform_World) -> (wmin, wmax: [3]f32) {
	center := (ch.aabb_min + ch.aabb_max) * 0.5
	ext := (ch.aabb_max - ch.aabb_min) * 0.5
	abs_s := [3]f32{abs(tw.scale.x), abs(tw.scale.y), abs(tw.scale.z)}
	w_ext := [3]f32{ext.x * abs_s.x, ext.y * abs_s.y, ext.z * abs_s.z}
	max_r := max(w_ext.x, max(w_ext.y, w_ext.z)) * 1.75
	w_center := tw.position + [3]f32{center.x * tw.scale.x, center.y * tw.scale.y, center.z * tw.scale.z}
	return w_center - max_r, w_center + max_r
}

_csg_expand_local_aabb_for_bend_warps :: proc(lmin, lmax: [3]f32, warps: ^sdf.SDF_Bend_Warp_List) -> (emin, emax: [3]f32) {
	emin = lmin
	emax = lmax
	if warps == nil || warps.count == 0 do return
	cnt := min(int(warps.count), sdf.SDF_MAX_BEND_WARPS)
	for cz in 0 ..< 2 {
		for cy in 0 ..< 2 {
			for cx in 0 ..< 2 {
				p := [3]f32{
					lmin.x if cx == 0 else lmax.x,
					lmin.y if cy == 0 else lmax.y,
					lmin.z if cz == 0 else lmax.z,
				}
				for wi in 0 ..< cnt {
					p, _, _ = sdf.sdf_bend_point_forward(warps.warps[wi], p)
				}
				emin = linalg.min(emin, p)
				emax = linalg.max(emax, p)
			}
		}
	}
	pad := [3]f32{0.15, 0.15, 0.15}
	return emin - pad, emax + pad
}

_csg_expand_local_aabb_for_deform_stamps :: proc(lmin, lmax: [3]f32, stamps: ^sdf.SDF_Deform_Stamp_List) -> (emin, emax: [3]f32) {
	emin = lmin
	emax = lmax
	if stamps == nil || stamps.count == 0 do return
	cnt := min(int(stamps.count), sdf.SDF_MAX_DEFORM_STAMPS)
	for i in 0 ..< cnt {
		st := stamps.stamps[i]
		if abs(st.depth) < 1e-5 do continue
		R := max(st.radius, f32(0.15))
		smin := st.center - [3]f32{R, R, R}
		smax := st.center + [3]f32{R, R, R}
		if smax.x < lmin.x - 0.25 || smin.x > lmax.x + 0.25 ||
		   smax.y < lmin.y - 0.25 || smin.y > lmax.y + 0.25 ||
		   smax.z < lmin.z - 0.25 || smin.z > lmax.z + 0.25 {
			continue
		}
		reach := abs(st.depth) * 1.25 + 0.15
		near_c := linalg.clamp(st.center, lmin, lmax)
		emin = linalg.min(emin, near_c - [3]f32{reach, reach, reach})
		emax = linalg.max(emax, near_c + [3]f32{reach, reach, reach})
		emin = linalg.min(emin, linalg.max(smin, lmin) - [3]f32{reach, reach, reach})
		emax = linalg.max(emax, linalg.min(smax, lmax) + [3]f32{reach, reach, reach})
	}
	return
}

// Attaches active `.Bend_Beam` and non-bend (`Dent_Inward`, `Bulge_Outward`, `Shockwave_Ripple`, `Twist_Shear`)
// deform warps directly onto `b.shape`, shifting cleanly by `-b.com_local` and expanding broadphase bounds.
@(private = "package")
_csg_attach_deform_warps_to_sdf_body :: proc(
	vol:   ^CSGVolume,
	b:     ^sdf.SDF_Body,
	scale: [3]f32,
	alloc  := context.allocator,
) {
	if vol == nil || b == nil do return
	if b.shape.owns_bend_warps && b.shape.bend_warps != nil {
		free(b.shape.bend_warps, alloc)
		b.shape.bend_warps = nil
		b.shape.owns_bend_warps = false
	}
	if b.shape.owns_deform_stamps && b.shape.deform_stamps != nil {
		free(b.shape.deform_stamps, alloc)
		b.shape.deform_stamps = nil
		b.shape.owns_deform_stamps = false
	}

	if base_min, base_max, base_ok := sdf.sdf_compute_shape_base_local_aabb(&b.shape); base_ok {
		b.shape.local_aabb_min = base_min
		b.shape.local_aabb_max = base_max
	}

	if !vol.soft_deform_enabled || len(vol.soft_deform_stamps) == 0 {
		sdf.sdf_update_body_world_aabb(b)
		return
	}

	abs_s := [3]f32{
		abs(scale.x) if abs(scale.x) > 1e-4 else 1.0,
		abs(scale.y) if abs(scale.y) > 1e-4 else 1.0,
		abs(scale.z) if abs(scale.z) > 1e-4 else 1.0,
	}
	max_s := max(abs_s.x, max(abs_s.y, abs_s.z))

	wlist: sdf.SDF_Bend_Warp_List
	slist: sdf.SDF_Deform_Stamp_List

	// Count non-bend active stamps so we always keep the newest up to `SDF_MAX_DEFORM_STAMPS`.
	non_bend_indices := make([dynamic]int, 0, len(vol.soft_deform_stamps), context.temp_allocator)
	for st, idx in vol.soft_deform_stamps {
		if st.mode == .Bend_Beam {
			if int(wlist.count) < sdf.SDF_MAX_BEND_WARPS {
				if warp, ok := csg_deform_stamp_to_bend_warp(st, scale); ok {
					warp.pivot -= b.com_local
					wlist.warps[wlist.count] = warp
					wlist.count += 1
				}
			}
		} else if abs(st.plastic_depth + st.elastic_depth) > 1e-5 {
			append(&non_bend_indices, idx)
		}
	}

	start_idx := max(0, len(non_bend_indices) - sdf.SDF_MAX_DEFORM_STAMPS)
	for k in start_idx ..< len(non_bend_indices) {
		st := vol.soft_deform_stamps[non_bend_indices[k]]
		total_d := st.plastic_depth + st.elastic_depth
		n_raw := st.local_normal * abs_s
		n_len := linalg.length(n_raw)
		n_unit := (n_raw / n_len) if n_len > 1e-6 else [3]f32{0, 1, 0}
		eff_depth := total_d * n_len if (st.mode == .Dent_Inward || st.mode == .Bulge_Outward || st.mode == .Shockwave_Ripple) else total_d * max_s
		kind := sdf.SDF_Deform_Stamp_Kind.Dent_Inward
		#partial switch st.mode {
		case .Dent_Inward:      kind = .Dent_Inward
		case .Bulge_Outward:    kind = .Bulge_Outward
		case .Shockwave_Ripple: kind = .Shockwave_Ripple
		case .Twist_Shear:      kind = .Twist_Shear
		}
		slist.stamps[slist.count] = sdf.SDF_Deform_Stamp_Warp{
			center = st.local_pos * scale - b.com_local,
			normal = n_unit,
			radius = max(st.radius * max_s, f32(0.15)),
			depth  = eff_depth,
			age    = st.age,
			kind   = kind,
		}
		slist.count += 1
	}

	if slist.count > 0 {
		sptr := new(sdf.SDF_Deform_Stamp_List, alloc)
		sptr^ = slist
		b.shape.deform_stamps = sptr
		b.shape.owns_deform_stamps = true
		b.shape.local_aabb_min, b.shape.local_aabb_max = _csg_expand_local_aabb_for_deform_stamps(b.shape.local_aabb_min, b.shape.local_aabb_max, sptr)
	}

	if wlist.count > 0 {
		wptr := new(sdf.SDF_Bend_Warp_List, alloc)
		wptr^ = wlist
		b.shape.bend_warps = wptr
		b.shape.owns_bend_warps = true
		b.shape.local_aabb_min, b.shape.local_aabb_max = _csg_expand_local_aabb_for_bend_warps(b.shape.local_aabb_min, b.shape.local_aabb_max, wptr)
	}

	sdf.sdf_update_body_world_aabb(b)
}

// Fast ~2µs collider update for live Soft Deform stamps/bends (both Edit & Play mode, static & dynamic).
// Updates analytic warps directly on existing SDF bodies and wakes any sleeping bodies resting on them;
// falls back to full collider creation if the volume's SDF bodies haven't been built yet.
csg_volume_update_deform_colliders_fast :: proc(vol: ^CSGVolume) {
	if vol == nil || vol.faker_hold_physics_until_clipped do return
	if !physics3d._state.world_ready || physics3d._state.world == nil {
		for _, ch in vol.chunks {
			if ch != nil do ch.dirty_physics = true
		}
		return
	}

	need_full_sync := false
	{
		wlock := physics3d.physics_write_lock()
		defer physics3d.physics_write_unlock(wlock)
		sw := physics3d._state.world
		if !physics3d._state.world_ready || sw == nil do return

		tw := engine.transform_world(vol.owner)
		alloc := runtime.default_allocator()
		updated_any := false

		update_body :: proc(vol: ^CSGVolume, sw: ^sdf.SDF_World, bid: physics3d.BodyID, scale: [3]f32, alloc: runtime.Allocator) -> bool {
			if !physics3d.is_body_valid(bid) do return false
			sid := physics3d.body_id_to_sdf(bid)
			if !sdf.sdf_body_is_valid(sw, sid) do return false
			b := &sw.bodies[sid]
			old_min, old_max := b.world_aabb_min, b.world_aabb_max
			_csg_attach_deform_warps_to_sdf_body(vol, b, scale, alloc)
			sdf.sdf_wake_bodies_overlapping_aabb(sw, old_min, old_max, 0.25)
			sdf.sdf_wake_bodies_overlapping_aabb(sw, b.world_aabb_min, b.world_aabb_max, 0.25)
			return true
		}

		if vol.is_dynamic_rigidbody {
			if update_body(vol, sw, vol.dynamic_body, tw.scale, alloc) {
				updated_any = true
			}
		} else {
			if _faker_mesh_eligible(vol) && update_body(vol, sw, vol.faker_static_body, tw.scale, alloc) {
				updated_any = true
			}
			for _, ch in vol.chunks {
				if ch == nil do continue
				if update_body(vol, sw, ch.static_body, tw.scale, alloc) {
					ch.dirty_physics = false
					updated_any = true
				}
			}
		}

		if updated_any {
			sw._sap_dirty = true
		} else {
			need_full_sync = true
		}
	}

	if need_full_sync {
		csg_volume_sync_colliders_only(vol)
	}
}

@(private = "file")
_sync_chunk_physics_body :: proc(vol: ^CSGVolume, ch: ^CSG_Chunk) {
	wlock := physics3d.physics_write_lock()
	defer physics3d.physics_write_unlock(wlock)
	sw := physics3d._state.world
	if !physics3d._state.world_ready || sw == nil do return
	tw := engine.transform_world(vol.owner)

	// Remove existing static body only if chunk truly became empty (never during async-triangulate hull-only stage)
	has_geom := len(ch.indices) >= 3 || len(ch.destructible_hulls) > 0 || len(ch.indestructible_hulls) > 0 || (ch.voxel_grid64 != nil && ch.voxel_grid64.has_cuts)
	if !has_geom {
		if physics3d.is_body_valid(ch.static_body) {
			_csg_remove_sdf_body(&ch.static_body)
			wmin, wmax := _chunk_world_bounds(ch, tw)
			engine.navmesh_notify_geometry_changed(wmin, wmax)
		}
		ch.dirty_physics = false
		return
	}

	pos := tw.position
	rot := engine.quat_to_native(tw.rotation)
	unit_scale := abs(tw.scale.x - 1.0) < 1e-3 && abs(tw.scale.y - 1.0) < 1e-3 && abs(tw.scale.z - 1.0) < 1e-3
	alloc := runtime.default_allocator()

	sid := sdf.SDF_INVALID_BODY

	// Path 2A: Live Sparse 64^3 `.fcsg` Voxel SDF chunk (Zero Rebuild! Bind CSG_Voxel_Grid64 directly to SDF_World)
	if sid == sdf.SDF_INVALID_BODY && ch.voxel_grid64 != nil && unit_scale {
		if physics3d.is_body_valid(ch.static_body) {
			old_sid := physics3d.body_id_to_sdf(ch.static_body)
			if sdf.sdf_body_is_valid(sw, old_sid) && sw.bodies[old_sid].shape.kind == .Voxel_Grid {
				b := &sw.bodies[old_sid]
				b.shape.voxel_grid   = {}
				b.shape.voxel_grid64 = csg_voxel64_sdf_view(ch.voxel_grid64)
				span := ch.voxel_grid64.voxel_size * f32(sdf.SDF_VOXEL64_RES)
				b.shape.local_aabb_min = ch.voxel_grid64.origin
				b.shape.local_aabb_max = ch.voxel_grid64.origin + [3]f32{span, span, span}
				sdf.sdf_body_set_pose(sw, old_sid, pos, rot, false)
				_csg_attach_deform_warps_to_sdf_body(vol, b, tw.scale, alloc)
				wmin, wmax := _chunk_world_bounds(ch, tw)
				engine.navmesh_notify_geometry_changed(wmin, wmax)
				ch.dirty_physics = false
				return
			}
		}
		_csg_remove_sdf_body(&ch.static_body)
		sid = sdf.sdf_add_voxel_grid64(sw, csg_voxel64_sdf_view(ch.voxel_grid64), pos, rot, .Static)
	}

	// Path 3: Pristine Convex Polyhedra (or scaled voxel/mesh hulls) -> Compound / Single SDF_Convex_Proxy
	if sid == sdf.SDF_INVALID_BODY {
		_csg_remove_sdf_body(&ch.static_body)
		idq: quaternion128 = quaternion(x = f32(0), y = f32(0), z = f32(0), w = f32(1))
		subs := make([dynamic]sdf.SDF_Sub_Shape, 0, len(ch.destructible_hulls) + len(ch.indestructible_hulls), context.temp_allocator)
		for pass in 0 ..< 2 {
			slice_h := ch.destructible_hulls[:] if pass == 0 else ch.indestructible_hulls[:]
			for h in slice_h {
				cp := _csg_hull_to_sdf_proxy(h, tw.scale, nil, alloc)
				if cp != nil {
					sh := sdf.SDF_Shape{
						kind           = .CSG_Convex,
						convex         = cp,
						owns_convex    = true,
						local_aabb_min = cp.aabb_min,
						local_aabb_max = cp.aabb_max,
					}
					append(&subs, sdf.SDF_Sub_Shape{local_pos = {0, 0, 0}, local_rot = idq, density = 1.0, shape = sh})
				}
			}
		}
		if len(subs) == 1 {
			sid = sdf.sdf_add_convex_proxy(sw, subs[0].shape.convex, true, pos, rot, .Static)
		} else if len(subs) > 1 {
			sid = sdf.sdf_add_compound(sw, subs[:], pos, rot, .Static, 1.0, .Solid_World)
		} else if len(ch.verts) >= 3 && len(ch.indices) >= 3 {
			pts := make([][3]f32, len(ch.verts), context.temp_allocator)
			for v, i in ch.verts do pts[i] = v.position * tw.scale
			if bm := sdf.sdf_bake_mesh_brickmap(pts, ch.indices[:], 24, 3.0, false, alloc); bm != nil {
				sid = sdf.sdf_add_mesh_sdf(sw, bm, true, pos, rot, .Static)
			}
		}
	}

	if !sdf.sdf_body_is_valid(sw, sid) {
		ch.dirty_physics = false
		return
	}

	b := &sw.bodies[sid]
	b.owner = vol.owner
	_apply_csg_volume_collision_filter(vol, b, false)
	b.static_friction = 0.75
	b.dynamic_friction = 0.65
	b.restitution = 0.10
	_csg_attach_deform_warps_to_sdf_body(vol, b, tw.scale, alloc)
	ch.static_body = physics3d.body_id_from_sdf(sid)
	physics3d._state.body_owner[ch.static_body] = vol.owner

	wmin, wmax := _chunk_world_bounds(ch, tw)
	engine.navmesh_notify_geometry_changed(wmin, wmax)
	ch.dirty_physics = false
}

@(private = "file")
_faker_mesh_eligible :: #force_inline proc(vol: ^CSGVolume) -> bool {
	return vol != nil &&
	       vol.is_faker_mesh &&
	       !engine.asset_guid_is_empty(vol.faker_mesh_guid) &&
	       !vol.is_ghoul_bone_csg
}

@(private = "file")
_faker_mesh_local_aabb :: proc(
	bm:        ^sdf.SDF_Brickmap,
	offset:    [3]f32,
	scale:     [3]f32,
	rot_q:     quaternion128,
) -> (lmin, lmax: [3]f32) {
	if bm == nil do return offset - scale * 0.5, offset + scale * 0.5
	smin := bm.aabb_min * scale
	smax := bm.aabb_max * scale
	lmin = { 1e30,  1e30,  1e30}
	lmax = {-1e30, -1e30, -1e30}
	for cx in 0 ..< 2 {
		for cy in 0 ..< 2 {
			for cz in 0 ..< 2 {
				c := linalg.quaternion128_mul_vector3(rot_q, [3]f32{
					smin.x if cx == 0 else smax.x,
					smin.y if cy == 0 else smax.y,
					smin.z if cz == 0 else smax.z,
				}) + offset
				lmin = linalg.min(lmin, c)
				lmax = linalg.max(lmax, c)
			}
		}
	}
	return
}

@(private = "file")
_apply_faker_cut64_blast :: proc(
	vol:        ^CSGVolume,
	local_pos:  [3]f32,
	eff_radius: f32,
	seed:       u32,
	jaggedness: f32,
	scorch_col: [4]u8,
	blast_slot: u8,
	alloc:      runtime.Allocator,
) -> int {
	if vol == nil do return 0
	bm := csg_get_or_bake_faker_mesh_sdf(vol.faker_mesh_guid, vol.faker_mesh_local_id)
	scale := vol.faker_mesh_scale
	if linalg.length2(scale) < 1e-4 do scale = {1, 1, 1}
	scale = {max(abs(scale.x), f32(1e-3)), max(abs(scale.y), f32(1e-3)), max(abs(scale.z), f32(1e-3))}

	rx := math.to_radians(vol.faker_mesh_rot_deg.x)
	ry := math.to_radians(vol.faker_mesh_rot_deg.y)
	rz := math.to_radians(vol.faker_mesh_rot_deg.z)
	rot_q := linalg.normalize(linalg.quaternion_from_euler_angles_f32(ry, rx, rz, .YXZ))
	m_lo, m_hi := _faker_mesh_local_aabb(bm, vol.faker_mesh_offset, scale, rot_q)

	b_min := local_pos - [3]f32{eff_radius, eff_radius, eff_radius}
	b_max := local_pos + [3]f32{eff_radius, eff_radius, eff_radius}
	if !aabb_overlaps(m_lo, m_hi, b_min, b_max, 0.20) {
		return 0
	}

	if vol.faker_cut_grid64 == nil {
		vol.faker_cut_grid64 = csg_voxel64_init_for_faker_mesh(
			bm,
			vol.faker_mesh_offset,
			scale,
			rot_q,
			m_lo,
			m_hi,
			alloc,
		)
	}
	if vol.faker_cut_grid64 == nil do return 0

	dirty := csg_voxel64_carve_blast(
		vol.faker_cut_grid64,
		local_pos,
		eff_radius,
		seed,
		jaggedness,
		scorch_col,
		blast_slot,
	)
	return max(dirty, 1 if vol.faker_cut_grid64.has_cuts else 0)
}

// Classifies a world-scaled dynamic piece extent into Collider LOD tier:
//   0 = Standard dynamic piece
//   1 = Small dynamic piece (< 0.45m or thin slab) — still uses exact `CSG_Convex` collider
//   2 = Tiny cosmetic crumb (< 0.14m) on `LAYER_DEBRIS_COSMETIC` (eligible for minimal-embed ground-fuse)
csg_classify_lazy_collider_tier :: proc(ext: [3]f32) -> u8 {
	max_e := max(ext.x, max(ext.y, ext.z))
	min_e := min(ext.x, min(ext.y, ext.z))
	if max_e < 0.14 do return 2
	if max_e < 0.45 || (min_e < 0.06 && max_e < 0.75) do return 1
	return 0
}

// Retires a tiny settled crumb volume from dynamic physics simulation so it stays
// visually rendered at zero physics cost with negligible (<= 2mm) resting offset.
csg_fuse_debris_into_ground :: proc(vol: ^CSGVolume) -> bool {
	if vol == nil || vol.fused_into_ground do return false
	_csg_remove_sdf_body(&vol.dynamic_body)
	_csg_remove_sdf_body(&vol.faker_static_body)
	for _, ch in vol.chunks {
		if ch != nil && physics3d.is_body_valid(ch.static_body) {
			_csg_remove_sdf_body(&ch.static_body)
		}
		if ch != nil do ch.dirty_physics = false
	}
	vol.is_dynamic_rigidbody = false
	vol.fused_into_ground = true
	vol.debris_settle_timer = 0
	if vol.owner != {} {
		tw := engine.transform_world(vol.owner)
		embed := f32(0.001)
		if vlo, vhi, vok := csg_volume_local_aabb(vol); vok {
			ext_y := (vhi.y - vlo.y) * abs(tw.scale.y)
			embed = clamp(ext_y * 0.03, f32(0.001), f32(0.002))
		}
		engine.transform_set_world_position(vol.owner, {tw.position.x, tw.position.y - embed, tw.position.z})
		vol.last_physics_pos = {tw.position.x, tw.position.y - embed, tw.position.z}
	}
	return true
}

@(private = "package")
_apply_csg_volume_collision_filter :: proc(vol: ^CSGVolume, b: ^sdf.SDF_Body, is_dynamic: bool) {
	if vol == nil || b == nil do return
	ch: sdf.Collision_Channel
	blk: sdf.Collision_Mask
	msk: sdf.Collision_Mask
	if vol.blocks_channels == 0 && vol.collision_mask == 0 {
		if is_dynamic && vol.lazy_collider_tier == 2 {
			ch  = .Debris_Cosmetic
			blk = sdf.CHANNEL_DEBRIS_COSMETIC
			msk = sdf.CHANNEL_SOLID_WORLD | sdf.CHANNEL_DYNAMIC_BODY
		} else {
			ch  = .Dynamic_Body if is_dynamic else .Solid_World
			blk = sdf.CHANNEL_DYNAMIC_BODY if is_dynamic else sdf.CHANNEL_SOLID_WORLD
			msk = sdf.MASK_ALL
		}
	} else if is_dynamic && vol.collision_channel == .Solid_World && vol.blocks_channels == physics3d.CHANNEL_SOLID_WORLD {
		if vol.lazy_collider_tier == 2 {
			ch  = .Debris_Cosmetic
			blk = sdf.CHANNEL_DEBRIS_COSMETIC
			msk = sdf.CHANNEL_SOLID_WORLD | sdf.CHANNEL_DYNAMIC_BODY
		} else {
			ch  = .Dynamic_Body
			blk = sdf.CHANNEL_DYNAMIC_BODY
			msk = sdf.Collision_Mask(u32(vol.collision_mask))
		}
	} else {
		ch  = sdf.Collision_Channel(min(u8(vol.collision_channel), u8(physics3d.NUM_LAYERS - 1)))
		blk = sdf.Collision_Mask(u32(vol.blocks_channels))
		msk = sdf.Collision_Mask(u32(vol.collision_mask))
	}
	if b.channel != ch || b.blocks_channels != blk || b.collision_mask != msk {
		b.channel = ch
		b.blocks_channels = blk
		b.collision_mask = msk
		if physics3d._state.world != nil {
			physics3d._state.world._sap_dirty = true
		}
	}
}

// Binds or updates a Static `.fmesh` entity's native `SDF_Faker_Mesh_Data` collider (`mesh_sdf - cut_grid64`).
// Dynamic `.fmesh` rigidbodies intentionally return `false` here so `_sync_volume_dynamic_body` builds
// tight shrink-wrapped `CSG_Convex` hull proxy colliders on the fast warm-started SIMD `SI` solver!
@(private = "file")
_sync_faker_mesh_physics_body :: proc(vol: ^CSGVolume, is_dynamic: bool) -> bool {
	if is_dynamic || !_faker_mesh_eligible(vol) do return false
	wlock := physics3d.physics_write_lock()
	defer physics3d.physics_write_unlock(wlock)
	sw := physics3d._state.world
	if !physics3d._state.world_ready || sw == nil do return false

	bm := csg_get_or_bake_faker_mesh_sdf(vol.faker_mesh_guid, vol.faker_mesh_local_id)
	if bm == nil do return false

	tw := engine.transform_world(vol.owner)
	pos := tw.position
	rot := engine.quat_to_native(tw.rotation)
	fscale := vol.faker_mesh_scale
	if linalg.length2(fscale) < 1e-4 do fscale = {1, 1, 1}
	eff_scale := [3]f32{
		max(abs(fscale.x * tw.scale.x), f32(1e-3)),
		max(abs(fscale.y * tw.scale.y), f32(1e-3)),
		max(abs(fscale.z * tw.scale.z), f32(1e-3)),
	}
	eff_offset := vol.faker_mesh_offset * tw.scale
	rx := math.to_radians(vol.faker_mesh_rot_deg.x)
	ry := math.to_radians(vol.faker_mesh_rot_deg.y)
	rz := math.to_radians(vol.faker_mesh_rot_deg.z)
	mesh_rot := linalg.normalize(linalg.quaternion_from_euler_angles_f32(ry, rx, rz, .YXZ))
	cut_view64 := csg_voxel64_sdf_view(vol.faker_cut_grid64) if vol.faker_cut_grid64 != nil else sdf.SDF_Voxel_Grid64_View{}

	scaled_planes := make([dynamic][4]f32, 0, len(vol.faker_slice_planes), context.temp_allocator)
	if len(vol.faker_slice_planes) > 0 {
		inv_sx := 1.0 / max(abs(tw.scale.x), f32(1e-3))
		inv_sy := 1.0 / max(abs(tw.scale.y), f32(1e-3))
		inv_sz := 1.0 / max(abs(tw.scale.z), f32(1e-3))
		for pl in vol.faker_slice_planes {
			ns := [3]f32{pl.x * inv_sx, pl.y * inv_sy, pl.z * inv_sz}
			nlen := linalg.length(ns)
			if nlen > 1e-6 {
				append(&scaled_planes, [4]f32{ns.x / nlen, ns.y / nlen, ns.z / nlen, pl.w / nlen})
			}
		}
	}

	target_bid := &vol.dynamic_body if is_dynamic else &vol.faker_static_body
	if physics3d.is_body_valid(target_bid^) {
		old_sid := physics3d.body_id_to_sdf(target_bid^)
		if sdf.sdf_body_is_valid(sw, old_sid) && sw.bodies[old_sid].shape.kind == .Faker_Mesh {
			b := &sw.bodies[old_sid]
			fm := b.shape.faker_mesh
			planes_match := fm != nil && len(fm.cut_planes) == len(scaled_planes)
			if planes_match {
				for sp, pi in scaled_planes {
					fp := fm.cut_planes[pi]
					fp_w := fp.w + fp.x * fm.cut_offset.x + fp.y * fm.cut_offset.y + fp.z * fm.cut_offset.z
					if (fp.x * sp.x + fp.y * sp.y + fp.z * sp.z) < 0.9999 || abs(fp_w - sp.w) > 1e-4 {
						planes_match = false
						break
					}
				}
			}
			if fm != nil && fm.mesh_sdf == bm && planes_match &&
			   linalg.length2(fm.mesh_scale - eff_scale) < 1e-6 &&
			   linalg.length2((fm.mesh_offset + fm.cut_offset) - eff_offset) < 1e-6 {
				fm.mesh_rot = mesh_rot
				fm.mesh_inv_rot = conj(mesh_rot)
				fm.cut_grid64 = cut_view64
				_apply_csg_volume_collision_filter(vol, b, is_dynamic)
				sdf.sdf_body_set_pose(sw, old_sid, pos, rot, !is_dynamic)
				b.shape.local_aabb_min, b.shape.local_aabb_max = _faker_mesh_local_aabb(bm, eff_offset, eff_scale, mesh_rot)
				_csg_attach_deform_warps_to_sdf_body(vol, b, tw.scale, runtime.default_allocator())
				if vol.faker_cut_grid64 != nil && vol.faker_cut_grid64.has_cuts {
					engine.navmesh_notify_geometry_changed(b.world_aabb_min, b.world_aabb_max)
				}
				return true
			}
		}
	}

	prev_lin_vel, prev_ang_vel: [3]f32
	had_vel := false
	if is_dynamic && physics3d.is_body_valid(vol.dynamic_body) {
		prev_lin_vel, prev_ang_vel, had_vel = sdf.sdf_body_get_velocity(sw, physics3d.body_id_to_sdf(vol.dynamic_body))
	} else if is_dynamic && vol.has_pending_vel {
		prev_lin_vel = vol.pending_lin_vel
		prev_ang_vel = vol.pending_ang_vel
		had_vel = true
		vol.has_pending_vel = false
	}
	_csg_remove_sdf_body(target_bid)

	btype := sdf.SDF_Body_Type.Dynamic if is_dynamic else sdf.SDF_Body_Type.Static
	sid := sdf.sdf_add_faker_mesh(
		sw,
		bm,
		{},
		pos,
		rot,
		eff_offset,
		eff_scale,
		mesh_rot,
		btype,
		1.0,
		cut_view64,
		scaled_planes[:],
	)
	if !sdf.sdf_body_is_valid(sw, sid) do return false

	b := &sw.bodies[sid]
	b.owner = vol.owner
	if is_dynamic {
		b.restitution = 0.12
		b.linear_damping = 0.05
		b.angular_damping = 0.08
	} else {
		b.restitution = 0.10
	}
	_apply_csg_volume_collision_filter(vol, b, is_dynamic)
	b.static_friction = 0.75
	b.dynamic_friction = 0.65
	_csg_attach_deform_warps_to_sdf_body(vol, b, tw.scale, runtime.default_allocator())

	target_bid^ = physics3d.body_id_from_sdf(sid)
	physics3d._state.body_owner[target_bid^] = vol.owner
	if had_vel && is_dynamic {
		sdf.sdf_body_set_velocity(sw, sid, prev_lin_vel, prev_ang_vel)
	}
	engine.navmesh_notify_geometry_changed(b.world_aabb_min, b.world_aabb_max)
	return true
}

// Stack-allocated Jolt-style 6x6x6 Greedy Voxel Cube_Array + Lazy Sphere-Box builder (< 4 us, zero heap allocs).
// - Pieces < 0.16m -> 1 tight Lazy Sphere-Box (8 rounded corners enclose 100% of mesh, zero rolling capsules!)
// - Pieces >= 0.16m -> 1..8 greedy-merged boxes with minimum-dead-air agglomerative cap for 4-wide SIMD Cube_Array!
@(private = "file")
_build_greedy_cube_array_subs :: proc(
	pts_scaled: [][3]f32,
	subs:       ^[dynamic]sdf.SDF_Sub_Shape,
) -> (ok: bool, out_ext: [3]f32) {
	if len(pts_scaled) == 0 do return false, {}
	idq: quaternion128 = quaternion(x = f32(0), y = f32(0), z = f32(0), w = f32(1))

	bmin := pts_scaled[0]
	bmax := pts_scaled[0]
	mean := [3]f32{0, 0, 0}
	for p in pts_scaled {
		bmin = linalg.min(bmin, p)
		bmax = linalg.max(bmax, p)
		mean += p
	}
	mean /= f32(len(pts_scaled))
	ext := bmax - bmin
	out_ext = ext
	max_e := max(ext.x, max(ext.y, ext.z))

	if max_e < 0.14 || len(pts_scaled) <= 6 {
		he := [3]f32{max(ext.x * 0.5, f32(0.014)), max(ext.y * 0.5, f32(0.014)), max(ext.z * 0.5, f32(0.014))}
		sh := sdf.SDF_Shape{
			kind           = .Box,
			half_extents   = he,
			radius         = 0.0,
			local_aabb_min = -he,
			local_aabb_max = he,
		}
		append(subs, sdf.SDF_Sub_Shape{local_pos = (bmin + bmax) * 0.5, local_rot = idq, density = 1.0, shape = sh})
		return true, ext
	}

	G :: 6
	grid: [G][G]u8 // bit `x` of `grid[z][y]`
	safe_ext := [3]f32{max(ext.x, f32(0.024)), max(ext.y, f32(0.024)), max(ext.z, f32(0.024))}
	cell := safe_ext * (1.0 / f32(G))
	inv_c := [3]f32{1.0 / cell.x, 1.0 / cell.y, 1.0 / cell.z}

	for p in pts_scaled {
		rel := (p - bmin) * inv_c
		ix := clamp(int(rel.x), 0, G - 1)
		iy := clamp(int(rel.y), 0, G - 1)
		iz := clamp(int(rel.z), 0, G - 1)
		grid[iz][iy] |= (u8(1) << uint(ix))

		// Fill midpoint toward centroid so surface-sampled meshes don't leave hollow interiors
		mid := (p + mean) * 0.5
		mrel := (mid - bmin) * inv_c
		mx := clamp(int(mrel.x), 0, G - 1)
		my := clamp(int(mrel.y), 0, G - 1)
		mz := clamp(int(mrel.z), 0, G - 1)
		grid[mz][my] |= (u8(1) << uint(mx))
	}

	_Raw_Box :: struct {
		lo, hi: [3]f32,
	}
	raw_boxes: [64]_Raw_Box
	raw_n := 0

	for z in 0 ..< G {
		for y in 0 ..< G {
			for x in 0 ..< G {
				if (grid[z][y] & (u8(1) << uint(x))) == 0 do continue
				w := 1
				for x + w < G && (grid[z][y] & (u8(1) << uint(x + w))) != 0 {
					w += 1
				}
				row_mask := u8(((1 << uint(w)) - 1) << uint(x))
				h := 1
				for y + h < G && (grid[z][y + h] & row_mask) == row_mask {
					h += 1
				}
				d := 1
				expand_z: for z + d < G {
					for yy in y ..< y + h {
						if (grid[z + d][yy] & row_mask) != row_mask do break expand_z
					}
					d += 1
				}
				for zz in z ..< z + d {
					for yy in y ..< y + h {
						grid[zz][yy] &= ~row_mask
					}
				}
				lo := [3]f32{
					bmin.x if x == 0 else bmin.x + f32(x) * cell.x,
					bmin.y if y == 0 else bmin.y + f32(y) * cell.y,
					bmin.z if z == 0 else bmin.z + f32(z) * cell.z,
				}
				hi := [3]f32{
					bmax.x if (x + w == G && ext.x >= 0.024) else (bmin.x + f32(x + w) * cell.x),
					bmax.y if (y + h == G && ext.y >= 0.024) else (bmin.y + f32(y + h) * cell.y),
					bmax.z if (z + d == G && ext.z >= 0.024) else (bmin.z + f32(z + d) * cell.z),
				}
				if raw_n < len(raw_boxes) {
					raw_boxes[raw_n] = _Raw_Box{lo = lo, hi = linalg.max(hi, lo + [3]f32{0.016, 0.016, 0.016})}
					raw_n += 1
				}
			}
		}
	}

	if raw_n == 0 do return false, ext

	box_vol :: #force_inline proc(b: _Raw_Box) -> f32 {
		e := b.hi - b.lo
		return max(e.x, 1e-4) * max(e.y, 1e-4) * max(e.z, 1e-4)
	}

	// Minimum-dead-air agglomerative merge down to <= 8 boxes (fits into 2 x f32x4 SIMD Cube_Array!)
	for raw_n > sdf.SDF_CUBE_ARRAY_MAX {
		best_a, best_b := 0, 1
		best_cost := f32(1e30)
		for i in 0 ..< raw_n {
			vi := box_vol(raw_boxes[i])
			for j in i + 1 ..< raw_n {
				u := _Raw_Box{
					lo = linalg.min(raw_boxes[i].lo, raw_boxes[j].lo),
					hi = linalg.max(raw_boxes[i].hi, raw_boxes[j].hi),
				}
				dead_air := box_vol(u) - vi - box_vol(raw_boxes[j])
				if dead_air < best_cost {
					best_cost = dead_air
					best_a = i
					best_b = j
				}
			}
		}
		raw_boxes[best_a] = _Raw_Box{
			lo = linalg.min(raw_boxes[best_a].lo, raw_boxes[best_b].lo),
			hi = linalg.max(raw_boxes[best_a].hi, raw_boxes[best_b].hi),
		}
		raw_boxes[best_b] = raw_boxes[raw_n - 1]
		raw_n -= 1
	}

	for i in 0 ..< raw_n {
		rb := raw_boxes[i]
		he := [3]f32{
			max((rb.hi.x - rb.lo.x) * 0.5, f32(0.014)),
			max((rb.hi.y - rb.lo.y) * 0.5, f32(0.014)),
			max((rb.hi.z - rb.lo.z) * 0.5, f32(0.014)),
		}
		sh := sdf.SDF_Shape{
			kind           = .Box,
			half_extents   = he,
			radius         = 0.0,
			local_aabb_min = -he,
			local_aabb_max = he,
		}
		append(subs, sdf.SDF_Sub_Shape{local_pos = (rb.lo + rb.hi) * 0.5, local_rot = idq, density = 1.0, shape = sh})
	}
	return len(subs^) > 0, ext
}

// Builds tight Jolt-style SIMD `Cube_Array` (1..8 greedy voxel boxes) or 14-DOP proxies for a Dynamic / Sliced `.fmesh`!
@(private = "file")
_build_dynamic_faker_mesh_convex_subs :: proc(
	vol:   ^CSGVolume,
	scale: [3]f32,
	subs:  ^[dynamic]sdf.SDF_Sub_Shape,
	alloc: runtime.Allocator,
) -> bool {
	if !_faker_mesh_eligible(vol) do return false

	hulls := make([dynamic]CSG_Convex, 0, 16, context.temp_allocator)
	for _, ch in vol.chunks {
		if ch == nil do continue
		append(&hulls, ..ch.destructible_hulls[:])
		append(&hulls, ..ch.indestructible_hulls[:])
	}
	if len(hulls) == 0 && len(vol.runtime_hulls) > 0 {
		append(&hulls, ..vol.runtime_hulls[:])
	}
	if len(hulls) == 0 do return false

	bm := csg_get_or_bake_faker_mesh_sdf(vol.faker_mesh_guid, vol.faker_mesh_local_id)
	fscale := vol.faker_mesh_scale
	if linalg.length2(fscale) < 1e-4 do fscale = {1, 1, 1}
	fscale = {max(abs(fscale.x), f32(1e-3)), max(abs(fscale.y), f32(1e-3)), max(abs(fscale.z), f32(1e-3))}
	eff_s := [3]f32{max(abs(scale.x), f32(1e-3)), max(abs(scale.y), f32(1e-3)), max(abs(scale.z), f32(1e-3))}
	inv_s := [3]f32{1.0 / eff_s.x, 1.0 / eff_s.y, 1.0 / eff_s.z}

	rx := math.to_radians(vol.faker_mesh_rot_deg.x)
	ry := math.to_radians(vol.faker_mesh_rot_deg.y)
	rz := math.to_radians(vol.faker_mesh_rot_deg.z)
	rot_q := linalg.normalize(linalg.quaternion_from_euler_angles_f32(ry, rx, rz, .YXZ))

	surv_local := make([dynamic][3]f32, 0, 320, context.temp_allocator)
	surv_scaled := make([dynamic][3]f32, 0, 320, context.temp_allocator)
	if bm != nil {
		g64 := vol.faker_cut_grid64
		has_g64 := g64 != nil && g64.has_cuts
		add_bm_pts :: proc(
			pts: [][3]f32, step: int, rot_q: quaternion128, fscale, offset, eff_s: [3]f32,
			slice_planes: [][4]f32, g64: ^CSG_Voxel_Grid64, has_g64: bool,
			surv_local, surv_scaled: ^[dynamic][3]f32,
		) {
			for i := 0; i < len(pts); i += step {
				pt := pts[i]
				ploc := linalg.quaternion128_mul_vector3(rot_q, pt * fscale) + offset
				clipped := false
				for sp in slice_planes {
					if sp.x * ploc.x + sp.y * ploc.y + sp.z * ploc.z - sp.w > 2e-3 {
						clipped = true
						break
					}
				}
				if clipped do continue
				if has_g64 {
					if sd_c, is_c := csg_voxel64_sample_cut_sdf_trilinear(g64, ploc); is_c && sd_c > 0.0 {
						continue
					}
				}
				append(surv_local, ploc)
				append(surv_scaled, ploc * eff_s)
			}
		}
		if len(bm.brick_pts) > 0 {
			add_bm_pts(bm.brick_pts[:], 1, rot_q, fscale, vol.faker_mesh_offset, eff_s, vol.faker_slice_planes[:], g64, has_g64, &surv_local, &surv_scaled)
		}
		if len(bm.surface_samples) > 0 {
			s_step := max(len(bm.surface_samples) / 192, 1)
			add_bm_pts(bm.surface_samples[:], s_step, rot_q, fscale, vol.faker_mesh_offset, eff_s, vol.faker_slice_planes[:], g64, has_g64, &surv_local, &surv_scaled)
		}
		// Exact cut-plane edge intersection sampling so slicing long-edge meshes (crates, beams, blades)
		// places exact support vertices right on every slice plane even when no original vertices sit near it!
		if len(vol.faker_slice_planes) > 0 && len(bm.surface_edges) > 0 && len(bm.surface_verts) > 0 {
			e_step := max(len(bm.surface_edges) / 640, 1)
			for ei := 0; ei < len(bm.surface_edges); ei += e_step {
				e := bm.surface_edges[ei]
				if int(e[0]) >= len(bm.surface_verts) || int(e[1]) >= len(bm.surface_verts) do continue
				pa := linalg.quaternion128_mul_vector3(rot_q, bm.surface_verts[e[0]] * fscale) + vol.faker_mesh_offset
				pb := linalg.quaternion128_mul_vector3(rot_q, bm.surface_verts[e[1]] * fscale) + vol.faker_mesh_offset
				for sp, spi in vol.faker_slice_planes {
					da := sp.x * pa.x + sp.y * pa.y + sp.z * pa.z - sp.w
					db := sp.x * pb.x + sp.y * pb.y + sp.z * pb.z - sp.w
					if (da <= 2e-3) == (db <= 2e-3) || abs(da - db) <= 1e-6 do continue
					t := clamp(da / (da - db), f32(0.0), f32(1.0))
					pc := pa + (pb - pa) * t
					valid_cut := true
					for osp, ospi in vol.faker_slice_planes {
						if ospi == spi do continue
						if osp.x * pc.x + osp.y * pc.y + osp.z * pc.z - osp.w > 3e-3 {
							valid_cut = false
							break
						}
					}
					if !valid_cut do continue
					if has_g64 {
						if sd_c, is_c := csg_voxel64_sample_cut_sdf_trilinear(g64, pc); is_c && sd_c > 0.0 {
							continue
						}
					}
					append(&surv_local, pc)
					append(&surv_scaled, pc * eff_s)
				}
			}
		}
	}

	// 0. Untouched `.fmesh` sphere / capsule / cylinder / box auto-upgrade:
	//    Fits an exact analytical SDF primitive (`norm_rms <= 0.048`) so dynamic spheres & capsules
	//    use O(1) mathematical SDF collision with ZERO 14-DOP corner bloat!
	is_uncut := len(vol.faker_slice_planes) == 0 && (vol.faker_cut_grid64 == nil || !vol.faker_cut_grid64.has_cuts)
	if is_uncut && len(surv_local) >= 8 {
		if fit_pr, nrms, fit_ok := csg_fit_analytic_primitive(surv_local[:], -1, 0.0); fit_ok && nrms <= 0.048 {
			append(subs, csg_analytic_prim_to_sdf_sub(fit_pr, eff_s))
			return true
		}
	}

	// Only use SIMD `Cube_Array` for actual concave blasted craters (`faker_cut_grid64`).
	// Sliced pieces ALWAYS proceed to exact Primitives + `CSG_Convex` (14-DOP + exact cut planes)!
	use_cube_array := vol.faker_cut_grid64 != nil && vol.faker_cut_grid64.has_cuts
	if use_cube_array && len(surv_scaled) > 0 {
		if ca_ok, _ := _build_greedy_cube_array_subs(surv_scaled[:], subs); ca_ok {
			return true
		}
	}

	make_dop14_proxy :: proc(
		pts_local:    [][3]f32,
		base_h:       CSG_Convex,
		eff_s, inv_s: [3]f32,
		slice_planes: [][4]f32,
		alloc:        runtime.Allocator,
	) -> ^sdf.SDF_Convex_Proxy {
		if len(pts_local) == 0 {
			return nil
		}
		if len(pts_local) < 4 {
			return _csg_hull_to_sdf_proxy(base_h, eff_s, nil, alloc)
		}
		planes := make([dynamic][4]f32, 0, len(base_h.planes) + len(slice_planes) + 14, context.temp_allocator)
		add_scaled_plane :: proc(out: ^[dynamic][4]f32, n: [3]f32, d: f32, inv_s: [3]f32) {
			ns := n * inv_s
			nl := linalg.length(ns)
			if nl < 1e-6 do return
			un := ns / nl
			ud := d / nl
			for &ep in out^ {
				if ep.x * un.x + ep.y * un.y + ep.z * un.z > 0.995 {
					if ud < ep.w do ep.w = ud
					return
				}
			}
			append(out, [4]f32{un.x, un.y, un.z, ud})
		}
		for hp in base_h.planes {
			add_scaled_plane(&planes, hp.normal, hp.dist, inv_s)
		}
		for sp in slice_planes {
			add_scaled_plane(&planes, {sp.x, sp.y, sp.z}, sp.w, inv_s)
		}

		golden_ang :: f32(2.39996323)
		for gi in 0 ..< 38 {
			gy := 1.0 - (f32(gi) / 37.0) * 2.0
			gr := math.sqrt(max(1.0 - gy * gy, 0.0))
			gt := golden_ang * f32(gi)
			d  := [3]f32{math.cos(gt) * gr, gy, math.sin(gt) * gr}
			max_p := f32(-1e30)
			min_p := f32( 1e30)
			for pl in pts_local {
				ps := pl * eff_s
				pr := d.x * ps.x + d.y * ps.y + d.z * ps.z
				if pr > max_p do max_p = pr
				if pr < min_p do min_p = pr
			}
			pad := max(f32(0.002), (0.025 - (max_p - min_p)) * 0.5)
			wd := max_p + pad
			merged := false
			for &ep in planes {
				if ep.x * d.x + ep.y * d.y + ep.z * d.z > 0.990 {
					if wd < ep.w do ep.w = wd
					merged = true
					break
				}
			}
			if !merged {
				append(&planes, [4]f32{d.x, d.y, d.z, wd})
			}
		}

		s3 :: f32(0.57735027)
		dop_dirs := [6][3]f32{
			{+1, 0, 0}, {-1, 0, 0},
			{0, +1, 0}, {0, -1, 0},
			{0, 0, +1}, {0, 0, -1},
		}
		_ = s3
		for d in dop_dirs {
			max_p := f32(-1e30)
			min_p := f32( 1e30)
			for pl in pts_local {
				ps := pl * eff_s
				pr := d.x * ps.x + d.y * ps.y + d.z * ps.z
				if pr > max_p do max_p = pr
				if pr < min_p do min_p = pr
			}
			// Ensure minimum 2.5cm thickness along every DOP axis so flat sheets never collapse to 0 volume
			pad := max(f32(0.002), (0.025 - (max_p - min_p)) * 0.5)
			wd := max_p + pad
			merged := false
			for &ep in planes {
				if ep.x * d.x + ep.y * d.y + ep.z * d.z > 0.990 {
					if wd < ep.w do ep.w = wd
					merged = true
					break
				}
			}
			if !merged {
				append(&planes, [4]f32{d.x, d.y, d.z, wd})
			}
		}

		if cp := sdf.sdf_convex_proxy_from_planes(planes[:], alloc); cp != nil {
			return cp
		}
		return _csg_hull_to_sdf_proxy(base_h, eff_s, nil, alloc)
	}

	idq: quaternion128 = quaternion(x = f32(0), y = f32(0), z = f32(0), w = f32(1))

	// Hybrid Primitives + CSG SDF path for sliced `.fmesh` with surviving untouched analytical primitives:
	// keeps O(1) primitives on high-density/curved uncut regions and emits an exact sliced `CSG_Convex` for the cut zone!
	if len(vol.analytic_prims) > 0 && len(vol.faker_slice_planes) > 0 {
		inv_rot_q := conj(rot_q)
		inv_fscale := [3]f32{1.0 / fscale.x, 1.0 / fscale.y, 1.0 / fscale.z}
		for pr in vol.analytic_prims {
			sub := csg_analytic_prim_to_sdf_sub(pr, eff_s * fscale)
			sub.local_pos = linalg.quaternion128_mul_vector3(rot_q, pr.local_pos * fscale) * eff_s + vol.faker_mesh_offset * eff_s
			sub.local_rot = linalg.normalize(rot_q * sub.local_rot)
			append(subs, sub)
		}
		cut_pts := make([dynamic][3]f32, 0, len(surv_local), context.temp_allocator)
		for p in surv_local {
			near_cut := false
			for sp in vol.faker_slice_planes {
				if abs(sp.x*p.x + sp.y*p.y + sp.z*p.z - sp.w) <= 0.04 {
					near_cut = true
					break
				}
			}
			if !near_cut {
				p_mesh := linalg.quaternion128_mul_vector3(inv_rot_q, p - vol.faker_mesh_offset) * inv_fscale
				if csg_point_inside_analytic_prims(vol.analytic_prims[:], p_mesh, 0.008) {
					continue
				}
			}
			append(&cut_pts, p)
		}
		if len(cut_pts) >= 4 {
			if cp := make_dop14_proxy(cut_pts[:], hulls[0], eff_s, inv_s, vol.faker_slice_planes[:], alloc); cp != nil {
				append(subs, sdf.SDF_Sub_Shape{
					local_pos = {0, 0, 0},
					local_rot = idq,
					density   = 1.0,
					shape     = sdf.SDF_Shape{
						kind           = .CSG_Convex,
						convex         = cp,
						owns_convex    = true,
						local_aabb_min = cp.aabb_min,
						local_aabb_max = cp.aabb_max,
					},
				})
			}
		}
		if len(subs^) > 0 do return true
	}

	// Concave / L-shaped `.fmesh` (both unsliced & sliced) auto-compound (2..6 octant 14-DOP convex proxies):
	if len(hulls) == 1 && len(surv_local) >= 24 && bm != nil && bm.volume > 1e-5 {
		pmin := surv_local[0]
		pmax := surv_local[0]
		for p in surv_local[1:] {
			pmin = linalg.min(pmin, p)
			pmax = linalg.max(pmax, p)
		}
		ext := pmax - pmin
		aabb_vol := max(ext.x, 1e-3) * max(ext.y, 1e-3) * max(ext.z, 1e-3)
		solid_vol := bm.volume * fscale.x * fscale.y * fscale.z
		if aabb_vol > solid_vol * 2.6 {
			mid := (pmin + pmax) * 0.5
			oct_pts: [8][dynamic][3]f32
			for oi in 0 ..< 8 {
				oct_pts[oi] = make([dynamic][3]f32, 0, 32, context.temp_allocator)
			}
			for p in surv_local {
				oi := (1 if p.x >= mid.x else 0) | (2 if p.y >= mid.y else 0) | (4 if p.z >= mid.z else 0)
				append(&oct_pts[oi], p)
			}
			// Merge tiny octants (< 5 pts) into nearest populated octant
			for oi in 0 ..< 8 {
				if len(oct_pts[oi]) > 0 && len(oct_pts[oi]) < 5 {
					best_j := -1
					best_cnt := 0
					for oj in 0 ..< 8 {
						if oj != oi && len(oct_pts[oj]) >= 5 && len(oct_pts[oj]) > best_cnt {
							best_cnt = len(oct_pts[oj])
							best_j = oj
						}
					}
					if best_j >= 0 {
						append(&oct_pts[best_j], ..oct_pts[oi][:])
						clear(&oct_pts[oi])
					}
				}
			}
			pop_cnt := 0
			for oi in 0 ..< 8 {
				if len(oct_pts[oi]) >= 4 do pop_cnt += 1
			}
			if pop_cnt >= 2 && pop_cnt <= 8 {
				for oi in 0 ..< 8 {
					if len(oct_pts[oi]) < 4 do continue
					if cp := make_dop14_proxy(oct_pts[oi][:], hulls[0], eff_s, inv_s, vol.faker_slice_planes[:], alloc); cp != nil {
						append(subs, sdf.SDF_Sub_Shape{
							local_pos = {0, 0, 0},
							local_rot = idq,
							density   = 1.0,
							shape     = sdf.SDF_Shape{
								kind           = .CSG_Convex,
								convex         = cp,
								owns_convex    = true,
								local_aabb_min = cp.aabb_min,
								local_aabb_max = cp.aabb_max,
							},
						})
						if len(subs^) >= 6 do break
					}
				}
				if len(subs^) > 0 do return true
			}
		}
	}

	// Standard compact OR katana-sliced `.fmesh`: 1 tight shrink-wrapped 14-DOP convex proxy per CSG hull!
	in_pts := make([dynamic][3]f32, 0, len(surv_local), context.temp_allocator)
	for h in hulls {
		clear(&in_pts)
		for p in surv_local {
			if !aabb_overlaps(p, p, h.aabb_min, h.aabb_max, 0.015) do continue
			inside := true
			for hp in h.planes {
				if linalg.dot(hp.normal, p) - hp.dist > 0.015 {
					inside = false
					break
				}
			}
			if inside do append(&in_pts, p)
		}
		if len(surv_local) > 0 && len(in_pts) == 0 do continue
		pts_for_proxy := in_pts[:] if bm != nil else nil
		if bm == nil {
			if cp := _csg_hull_to_sdf_proxy(h, eff_s, nil, alloc); cp != nil {
				append(subs, sdf.SDF_Sub_Shape{
					local_pos = {0, 0, 0},
					local_rot = idq,
					density   = 1.0,
					shape     = sdf.SDF_Shape{
						kind           = .CSG_Convex,
						convex         = cp,
						owns_convex    = true,
						local_aabb_min = cp.aabb_min,
						local_aabb_max = cp.aabb_max,
					},
				})
			}
			continue
		}
		if cp := make_dop14_proxy(pts_for_proxy, h, eff_s, inv_s, vol.faker_slice_planes[:], alloc); cp != nil {
			append(subs, sdf.SDF_Sub_Shape{
				local_pos = {0, 0, 0},
				local_rot = idq,
				density   = 1.0,
				shape     = sdf.SDF_Shape{
					kind           = .CSG_Convex,
					convex         = cp,
					owns_convex    = true,
					local_aabb_min = cp.aabb_min,
					local_aabb_max = cp.aabb_max,
				},
			})
			if len(subs^) >= 16 do break
		}
	}
	return len(subs^) > 0
}

// Synchronizes the entire `CSGVolume` as a single Dynamic SDF Rigidbody when `vol.is_dynamic_rigidbody == true`.
@(private = "file")
_sync_volume_dynamic_body :: proc(vol: ^CSGVolume, force_rebuild_shape := false) {
	wlock := physics3d.physics_write_lock()
	defer physics3d.physics_write_unlock(wlock)
	sw := physics3d._state.world
	if !physics3d._state.world_ready || sw == nil do return
	tw := engine.transform_world(vol.owner)

	any_chunk_dirty := false
	for _, ch in vol.chunks {
		if ch.dirty_physics do any_chunk_dirty = true
		if physics3d.is_body_valid(ch.static_body) {
			_csg_remove_sdf_body(&ch.static_body)
		}
		ch.dirty_physics = false
	}
	if physics3d.is_body_valid(vol.faker_static_body) {
		_csg_remove_sdf_body(&vol.faker_static_body)
		any_chunk_dirty = true
	}

	if vol.fused_into_ground {
		_csg_remove_sdf_body(&vol.dynamic_body)
		return
	}
	if vol.faker_hold_physics_until_clipped do return
	if !force_rebuild_shape && !any_chunk_dirty && physics3d.is_body_valid(vol.dynamic_body) {
		return
	}

	if _sync_analytic_prims_physics_body(vol, true) {
		return
	}
	if _sync_faker_mesh_physics_body(vol, true) {
		return
	}

	alloc := runtime.default_allocator()
	idq: quaternion128 = quaternion(x = f32(0), y = f32(0), z = f32(0), w = f32(1))
	subs := make([dynamic]sdf.SDF_Sub_Shape, 0, 16, context.temp_allocator)
	has_non_bend_deform := _csg_has_non_bend_deform_stamps(vol)
	has_bend_deform     := _csg_has_bend_deform_stamps(vol)

	// 1. Dynamic / Sliced `.fmesh` ALWAYS builds from actual inner `.fmesh` surviving geometry first
	//    (never hijacked by outer CSG envelope AABB!).
	tier := u8(0)
	is_fm := !has_bend_deform && !has_non_bend_deform && _build_dynamic_faker_mesh_convex_subs(vol, tw.scale, &subs, alloc)
	if is_fm && len(subs) > 0 {
		smin := [3]f32{ 1e30,  1e30,  1e30}
		smax := [3]f32{-1e30, -1e30, -1e30}
		for &sub in subs {
			smin = linalg.min(smin, sub.local_pos + sub.shape.local_aabb_min)
			smax = linalg.max(smax, sub.local_pos + sub.shape.local_aabb_max)
		}
		tier = csg_classify_lazy_collider_tier(smax - smin)
	}

	// 2. Plain CSG (including sliced pieces & small tier-1/2 pieces): ALWAYS preserve exact `CSG_Convex` hulls!
	//    When sliced with surviving untouched `analytic_prims`, emit a Hybrid Primitives + `CSG_Convex` compound.
	if !is_fm && !has_bend_deform && !has_non_bend_deform {
		if vlo, vhi, vok := csg_volume_local_aabb(vol); vok {
			abs_sc := [3]f32{abs(tw.scale.x), abs(tw.scale.y), abs(tw.scale.z)}
			ext := (vhi - vlo) * abs_sc
			tier = csg_classify_lazy_collider_tier(ext)
		}
	}
	vol.lazy_collider_tier = tier

	if !is_fm && !has_bend_deform && !has_non_bend_deform && vol.has_been_sliced && len(vol.analytic_prims) > 0 {
		for pr in vol.analytic_prims {
			append(&subs, csg_analytic_prim_to_sdf_sub(pr, tw.scale))
		}
		h_verts := make([dynamic][3]f32, 0, 24, context.temp_allocator)
		outer_hybrid: for _, ch in vol.chunks {
			if ch == nil do continue
			for pass in 0 ..< 2 {
				slice_h := ch.destructible_hulls[:] if pass == 0 else ch.indestructible_hulls[:]
				for h in slice_h {
					clear(&h_verts)
					convex_extract_vertices(h, &h_verts)
					all_covered := len(h_verts) > 0
					for v in h_verts {
						if !csg_point_inside_analytic_prims(vol.analytic_prims[:], v, 0.01) {
							all_covered = false
							break
						}
					}
					if all_covered do continue
					cp := _csg_hull_to_sdf_proxy(h, tw.scale, nil, alloc)
					if cp != nil {
						sh := sdf.SDF_Shape{
							kind           = .CSG_Convex,
							convex         = cp,
							owns_convex    = true,
							local_aabb_min = cp.aabb_min,
							local_aabb_max = cp.aabb_max,
						}
						append(&subs, sdf.SDF_Sub_Shape{local_pos = {0, 0, 0}, local_rot = idq, density = 1.0, shape = sh})
						if len(subs) >= 32 do break outer_hybrid
					}
				}
			}
		}
	}

	if len(subs) == 0 {
		outer_chunks: for _, ch in vol.chunks {
		if ch == nil do continue
		is_vox_chunk := ((ch.voxel_grid64 != nil && ch.voxel_grid64.has_cuts) && !has_non_bend_deform)
		for pass in 0 ..< 2 {
			slice_h := ch.destructible_hulls[:] if pass == 0 else ch.indestructible_hulls[:]
			step := max(len(slice_h) / 24, 1) if (is_vox_chunk && pass == 0 && len(slice_h) > 24) else 1
			for hi := 0; hi < len(slice_h); hi += step {
				h := slice_h[hi]
				if is_vox_chunk && pass == 0 && len(h.planes) == 6 {
					half_ext := (h.aabb_max - h.aabb_min) * 0.5 * tw.scale
					if half_ext.x >= 0.015 && half_ext.y >= 0.015 && half_ext.z >= 0.015 {
						center_p := (h.aabb_min + h.aabb_max) * 0.5 * tw.scale
						sh := sdf.SDF_Shape{kind = .Box, half_extents = half_ext, local_aabb_min = -half_ext, local_aabb_max = half_ext}
						append(&subs, sdf.SDF_Sub_Shape{local_pos = center_p, local_rot = idq, density = 1.0, shape = sh})
						if len(subs) >= 32 do break outer_chunks
						continue
					}
				}
				cp := _csg_hull_to_sdf_proxy(h, tw.scale, nil, alloc)
				if cp != nil {
					sh := sdf.SDF_Shape{
						kind           = .CSG_Convex,
						convex         = cp,
						owns_convex    = true,
						local_aabb_min = cp.aabb_min,
						local_aabb_max = cp.aabb_max,
					}
					append(&subs, sdf.SDF_Sub_Shape{local_pos = {0, 0, 0}, local_rot = idq, density = 1.0, shape = sh})
					if len(subs) >= 32 do break outer_chunks
				}
			}
		}
		}
	}

	// Degenerate sliver fallback only: flat crisp OBB Box (`radius = 0.0`, never rounded rolling mini-ball!)
	if len(subs) == 0 && !is_fm {
		if vlo, vhi, vok := csg_volume_local_aabb(vol); vok {
			abs_sc := [3]f32{abs(tw.scale.x), abs(tw.scale.y), abs(tw.scale.z)}
			ext := (vhi - vlo) * abs_sc
			center_p := (vlo + vhi) * 0.5 * tw.scale
			half_ext := [3]f32{max(ext.x * 0.5, f32(0.014)), max(ext.y * 0.5, f32(0.014)), max(ext.z * 0.5, f32(0.014))}
			sh := sdf.SDF_Shape{kind = .Box, half_extents = half_ext, radius = 0.0, local_aabb_min = -half_ext, local_aabb_max = half_ext}
			append(&subs, sdf.SDF_Sub_Shape{local_pos = center_p, local_rot = idq, density = 1.0, shape = sh})
		}
	}

	if len(subs) == 0 {
		_csg_remove_sdf_body(&vol.dynamic_body)
		return
	}

	prev_lin_vel, prev_ang_vel: [3]f32
	had_vel := false
	if physics3d.is_body_valid(vol.dynamic_body) {
		prev_lin_vel, prev_ang_vel, had_vel = sdf.sdf_body_get_velocity(sw, physics3d.body_id_to_sdf(vol.dynamic_body))
		_csg_remove_sdf_body(&vol.dynamic_body)
	} else if vol.has_pending_vel {
		prev_lin_vel = vol.pending_lin_vel
		prev_ang_vel = vol.pending_ang_vel
		had_vel = true
		vol.has_pending_vel = false
	}

	pos := tw.position
	rot := engine.quat_to_native(tw.rotation)
	sid := sdf.SDF_INVALID_BODY
	if len(subs) == 1 && linalg.length2(subs[0].local_pos) < 1e-6 &&
	   (subs[0].shape.kind == .Box || subs[0].shape.kind == .Sphere || subs[0].shape.kind == .Capsule || subs[0].shape.kind == .Cylinder ||
	    subs[0].shape.convex == nil || linalg.length2(subs[0].shape.convex.centroid) < 1e-5) {
		s0    := subs[0].shape
		w_rot := rot * subs[0].local_rot
		#partial switch s0.kind {
		case .Box:
			sid = sdf.sdf_add_box(sw, pos, s0.half_extents, w_rot, .Dynamic, 1.0)
			if s0.radius > 0.0 && sdf.sdf_body_is_valid(sw, sid) {
				sw.bodies[sid].shape.radius = s0.radius
			}
		case .Sphere:
			sid = sdf.sdf_add_sphere(sw, pos, s0.radius, .Dynamic, 1.0)
		case .Capsule:
			sid = sdf.sdf_add_capsule(sw, pos, s0.radius, s0.half_height, w_rot, .Dynamic, 1.0)
		case .Cylinder:
			sid = sdf.sdf_add_cylinder(sw, pos, s0.radius, s0.half_height, w_rot, .Dynamic, 1.0)
		case .CSG_Convex:
			if s0.convex != nil {
				sid = sdf.sdf_add_convex_proxy(sw, s0.convex, true, pos, rot, .Dynamic, 1.0)
			}
		}
	}
	if !sdf.sdf_body_is_valid(sw, sid) {
		sid = sdf.sdf_add_compound(sw, subs[:], pos, rot, .Dynamic, 1.0, .Dynamic_Body)
	}

	if !sdf.sdf_body_is_valid(sw, sid) {
		for &sub in subs do sdf.sdf_shape_destroy(&sub.shape, alloc)
		return
	}

	b := &sw.bodies[sid]
	b.owner = vol.owner
	_apply_csg_volume_collision_filter(vol, b, true)
	b.static_friction = 0.75
	b.dynamic_friction = 0.65
	b.restitution = 0.10
	lin_damp: f32 = 0.08
	ang_damp: f32 = 0.18
	if vlo, vhi, vok := csg_volume_local_aabb(vol); vok {
		ext := (vhi - vlo) * [3]f32{abs(tw.scale.x), abs(tw.scale.y), abs(tw.scale.z)}
		if max(ext.x, max(ext.y, ext.z)) < 0.65 {
			lin_damp = max(lin_damp, 0.16)
			ang_damp = max(ang_damp, 0.28)
		}
	}
	b.linear_damping = lin_damp
	b.angular_damping = ang_damp
	_csg_attach_deform_warps_to_sdf_body(vol, b, tw.scale, alloc)
	vol.dynamic_body = physics3d.body_id_from_sdf(sid)
	physics3d._state.body_owner[vol.dynamic_body] = vol.owner
	if had_vel {
		sdf.sdf_body_set_velocity(sw, sid, prev_lin_vel, prev_ang_vel)
	}
}

// Creates a "Drunken Sphere" or 8-Vertex Convex Hull dynamic debris shard in SDF physics + Scene!
@(private = "package")
_spawn_debris_shard :: proc(
	world_pos:    [3]f32,
	shard_size:   [3]f32,
	blast_center: [3]f32,
	impulse:      f32,
	mode:         Debris_Collider_Mode,
	seed:         u32,
	custom_hull:  Maybe(CSG_Convex) = nil,
) {
	// Geo-Mod rubble balls (`CSG_Debris_Rock`) are disabled so blasts carve clean craters without spawning rubble spheres.
	_ = world_pos
	_ = shard_size
	_ = blast_center
	_ = impulse
	_ = mode
	_ = seed
	_ = custom_hull
}

// Spawns a severed structural island (`island_hulls`) as a brand-new standalone `CSGVolume`
// GameObject (`CSG_Detached_Piece`) with `is_dynamic_rigidbody = true` and its own native SDF
// compound physics body so split/destroyed CSG pieces become independent physics objects!
@(private = "file")
_spawn_detached_csg_island_volume :: proc(
	parent_vol:   ^CSGVolume,
	island_hulls: []CSG_Convex,
	blast_center: [3]f32,
	impulse:      f32,
	seed:         u32,
) -> engine.Transform_Handle {
	if parent_vol == nil || len(island_hulls) == 0 do return {}
	w := engine.ctx_world()
	scene := engine.sm_scene_get_active()
	if w == nil || scene == nil do return {}

	alloc := runtime.default_allocator()

	// Compute local AABB and centroid of the severed island
	isl_min := island_hulls[0].aabb_min
	isl_max := island_hulls[0].aabb_max
	for h in island_hulls[1:] {
		isl_min.x = min(isl_min.x, h.aabb_min.x)
		isl_min.y = min(isl_min.y, h.aabb_min.y)
		isl_min.z = min(isl_min.z, h.aabb_min.z)
		isl_max.x = max(isl_max.x, h.aabb_max.x)
		isl_max.y = max(isl_max.y, h.aabb_max.y)
		isl_max.z = max(isl_max.z, h.aabb_max.z)
	}
	local_center := (isl_min + isl_max) * 0.5

	// Cache `parent_vol` fields before `transform_add_comp` in case the `CSGVolume` pool reallocates!
	parent_owner       := parent_vol.owner
	parent_chunk_size  := parent_vol.chunk_size
	parent_ground_y    := parent_vol.ground_y
	parent_debris      := parent_vol.spawn_debris
	parent_debris_mode := parent_vol.debris_collider_mode
	parent_mat_preset  := parent_vol.material_preset
	parent_cust_mat    := parent_vol.custom_material_guid
	parent_is_faker    := parent_vol.is_faker_mesh && parent_vol.faker_split_on_slice
	parent_f_mesh      := parent_vol.faker_mesh_guid
	parent_f_lid       := parent_vol.faker_mesh_local_id
	parent_f_mat       := parent_vol.faker_material_guid
	parent_f_cut_mat   := parent_vol.faker_cut_material_guid
	parent_f_scale     := parent_vol.faker_mesh_scale
	parent_f_rot_deg   := parent_vol.faker_mesh_rot_deg
	parent_f_offset    := parent_vol.faker_mesh_offset
	parent_f_hide      := parent_vol.faker_hide_outer_shell
	parent_f_cut_int   := parent_vol.faker_render_cut_interior
	parent_f_dents     := parent_vol.faker_transfer_dents
	parent_f_planes    := make([dynamic][4]f32, len(parent_vol.faker_slice_planes), context.temp_allocator)
	for sp, spi in parent_vol.faker_slice_planes {
		parent_f_planes[spi] = sp
	}
	parent_cut_pal     := make([dynamic]engine.Asset_GUID, len(parent_vol.cut_material_palette), context.temp_allocator)
	for pg, pi in parent_vol.cut_material_palette {
		parent_cut_pal[pi] = pg
	}

	tw := engine.transform_world(parent_owner)
	model := engine.trs_matrix(tw.position, tw.rotation, tw.scale)
	world_center := (model * [4]f32{local_center.x, local_center.y, local_center.z, 1.0}).xyz

	root_h := engine.Transform_Handle(scene.root.handle)
	piece_h := engine.transform_new("CSG_Detached_Piece", root_h)
	engine.transform_ensure_unique_name(piece_h)
	if pt := engine.pool_get(&w.transforms, engine.Handle(piece_h)); pt != nil {
		pt.position = world_center
		pt.rotation = tw.rotation
		pt.scale    = tw.scale
	}

	_, vol_ptr := engine.transform_add_comp(piece_h, .CSGVolume)
	new_vol := cast(^CSGVolume)vol_ptr
	if new_vol == nil do return {}
	reset_CSGVolume(new_vol)

	new_vol.chunk_size                  = parent_chunk_size
	new_vol.ground_y                    = parent_ground_y - world_center.y
	new_vol.material_preset             = parent_mat_preset
	new_vol.custom_material_guid        = parent_cust_mat
	new_vol.is_dynamic_rigidbody        = true
	new_vol.enable_structural_collapse  = true
	new_vol.spawn_debris                = parent_debris
	new_vol.preserve_craters_on_rebuild = false
	new_vol.cast_planar_shadows         = false
	new_vol.debris_collider_mode        = parent_debris_mode
	new_vol.is_faker_mesh               = parent_is_faker
	new_vol.faker_mesh_guid             = parent_f_mesh
	new_vol.faker_mesh_local_id         = parent_f_lid
	new_vol.faker_material_guid         = parent_f_mat
	new_vol.faker_cut_material_guid     = parent_f_cut_mat
	new_vol.faker_mesh_scale            = parent_f_scale
	new_vol.faker_mesh_rot_deg          = parent_f_rot_deg
	new_vol.faker_mesh_offset           = parent_f_offset - local_center
	new_vol.faker_hide_outer_shell      = parent_f_hide
	new_vol.faker_render_cut_interior   = parent_f_cut_int
	new_vol.faker_transfer_dents        = parent_f_dents
	if len(parent_f_planes) > 0 {
		new_vol.faker_slice_planes = make([dynamic][4]f32, len(parent_f_planes), alloc)
		for sp, spi in parent_f_planes {
			shifted := sp
			shifted.w -= sp.x * local_center.x + sp.y * local_center.y + sp.z * local_center.z
			new_vol.faker_slice_planes[spi] = shifted
		}
	}
	if len(parent_cut_pal) > 0 {
		new_vol.cut_material_palette = make([dynamic]engine.Asset_GUID, len(parent_cut_pal), alloc)
		for pg, pi in parent_cut_pal {
			new_vol.cut_material_palette[pi] = pg
		}
	}
	new_vol.runtime_hulls               = make([dynamic]CSG_Convex, 0, len(island_hulls), alloc)

	for h in island_hulls {
		cloned := convex_clone(h, alloc)
		cloned.anchored = false
		for &p in cloned.planes {
			p.dist -= linalg.dot(p.normal, local_center)
		}
		if convex_rebuild_bounds_and_prune(&cloned, false) {
			append(&new_vol.runtime_hulls, cloned)
		} else {
			convex_destroy(&cloned)
		}
	}

	if len(new_vol.runtime_hulls) == 0 {
		engine.transform_destroy(piece_h)
		return {}
	}

	csg_volume_rebuild(new_vol)

	// Immediately create and activate the SDF dynamic body if Physics is running
	if physics3d._state.world_ready && physics3d._state.world != nil {
		wlock := physics3d.physics_write_lock()
		defer physics3d.physics_write_unlock(wlock)
		_sync_volume_dynamic_body(new_vol, true)
		if physics3d.is_body_valid(new_vol.dynamic_body) {
			dir := linalg.normalize0((world_center - blast_center) + [3]f32{0, 0.35, 0})
			vel := dir * clamp(impulse, 1.0, 12.0)
			ang_vel := [3]f32{
				f32(int(seed % 7) - 3) * 0.85,
				f32(int((seed >> 3) % 7) - 3) * 0.85,
				f32(int((seed >> 6) % 7) - 3) * 0.85,
			}
			sdf.sdf_body_set_velocity(physics3d._state.world, physics3d.body_id_to_sdf(new_vol.dynamic_body), vel, ang_vel)
		}
	}
	return piece_h
}

// Performs a volume-wide structural connectivity check across ALL `CSG_Chunk`s of `vol`.
// - For grounded/static volumes (`!vol.is_dynamic_rigidbody`): seeds BFS from hulls touching `vol.ground_y`
//   or touching any `indestructible_hull` (e.g. `Foundation_Floor`), and extracts any upper pillar/wall/bridge
//   hulls that are no longer connected to the foundation.
// - For dynamic/floating volumes (`vol.is_dynamic_rigidbody` or no ground seeds): partitions hulls into
//   connected components, keeps the largest connected component in `vol`, and extracts all split-off pieces!
@(private = "file")
_extract_volume_detached_islands :: proc(vol: ^CSGVolume, out_detached: ^[dynamic]CSG_Convex) {
	if vol == nil || len(vol.chunks) == 0 do return

	Hull_Ref :: struct {
		ch:   ^CSG_Chunk,
		idx:  int,
		hull: CSG_Convex,
	}
	refs := make([dynamic]Hull_Ref, 0, 64, context.temp_allocator)
	ind_hulls := make([dynamic]CSG_Convex, 0, 16, context.temp_allocator)

	for _, ch in vol.chunks {
		if ch == nil do continue
		// Voxel SDF chunks prune disconnected crumbs directly inside `csg_voxel64_prune_floating_crumbs`;
		// never detach individual greedy collider boxes from a Voxel SDF chunk as square blocky islands!
		if ch.voxel_grid64 != nil && ch.voxel_grid64.has_cuts do continue
		for h, idx in ch.destructible_hulls {
			append(&refs, Hull_Ref{ch = ch, idx = idx, hull = h})
		}
		for ih in ch.indestructible_hulls {
			append(&ind_hulls, ih)
		}
	}

	n := len(refs)
	if n == 0 do return

	keep := make([]bool, n, context.temp_allocator)
	queue := make([dynamic]int, 0, n, context.temp_allocator)

	if !vol.is_dynamic_rigidbody {
		for r, i in refs {
			grounded := r.hull.aabb_min.y <= vol.ground_y + 0.12 || (r.hull.anchored && r.hull.aabb_min.y <= vol.ground_y + 0.35)
			if !grounded {
				for ih in ind_hulls {
					if convex_touches(r.hull, ih) {
						grounded = true
						break
					}
				}
			}
			if grounded {
				keep[i] = true
				append(&queue, i)
			}
		}
	}

	if len(queue) > 0 {
		head := 0
		for head < len(queue) {
			curr := queue[head]
			head += 1
			for j in 0 ..< n {
				if keep[j] do continue
				if convex_touches(refs[curr].hull, refs[j].hull) {
					keep[j] = true
					append(&queue, j)
				}
			}
		}
	} else if vol.is_dynamic_rigidbody || len(ind_hulls) == 0 {
		if n <= 1 do return
		// Floating or dynamic CSGVolume: keep the largest connected component and detach any split-off pieces!
		comp_id := make([]int, n, context.temp_allocator)
		for i in 0 ..< n do comp_id[i] = -1
		best_comp := 0
		best_vol: f32 = -1.0
		num_comps := 0

		for start in 0 ..< n {
			if comp_id[start] >= 0 do continue
			cid := num_comps
			num_comps += 1
			clear(&queue)
			comp_id[start] = cid
			append(&queue, start)
			c_vol: f32 = 0.0
			head := 0
			for head < len(queue) {
				curr := queue[head]
				head += 1
				ext := refs[curr].hull.aabb_max - refs[curr].hull.aabb_min
				c_vol += max(ext.x, 0.05) * max(ext.y, 0.05) * max(ext.z, 0.05)
				for j in 0 ..< n {
					if comp_id[j] >= 0 do continue
					if convex_touches(refs[curr].hull, refs[j].hull) {
						comp_id[j] = cid
						append(&queue, j)
					}
				}
			}
			if c_vol > best_vol {
				best_vol = c_vol
				best_comp = cid
			}
		}

		if num_comps <= 1 do return
		for i in 0 ..< n {
			keep[i] = (comp_id[i] == best_comp)
		}
	}

	// Count how many hulls detached
	detached_count := 0
	for k in keep {
		if !k do detached_count += 1
	}
	if detached_count == 0 do return

	// Remove detached hulls from their chunks, re-triangulate affected chunks, and update their SDF shapes
	affected_chunks := make(map[^CSG_Chunk]bool, context.temp_allocator)
	for i := n - 1; i >= 0; i -= 1 {
		if keep[i] do continue
		r := refs[i]
		det_h := r.ch.destructible_hulls[r.idx]
		append(out_detached, det_h)
		ordered_remove(&r.ch.destructible_hulls, r.idx)
		affected_chunks[r.ch] = true
	}

	sun_vec := [3]f32{0, 0, 0}
	white_vcol_isl := _csg_vol_has_custom_material(vol)
	combined := make([dynamic]CSG_Convex, 0, 32, context.temp_allocator)

	for ch, _ in affected_chunks {
		if ch.voxel_grid64 != nil && ch.voxel_grid64.has_cuts {
			csg_voxel64_triangulate_fcsg_chunk(ch.voxel_grid64, ch.indestructible_hulls[:], &ch.verts, &ch.indices, &ch.submeshes, sun_vec, white_vcol_isl)
		} else {
			clear(&combined)
			append(&combined, ..ch.destructible_hulls[:])
			append(&combined, ..ch.indestructible_hulls[:])
			csg_triangulate_hulls(combined[:], &ch.verts, &ch.indices, &ch.submeshes, sun_vec, nil, white_vcol_isl)
		}
		if len(ch.verts) > 0 {
			lo := ch.verts[0].position
			hi := ch.verts[0].position
			for v in ch.verts[1:] {
				lo.x = min(lo.x, v.position.x); lo.y = min(lo.y, v.position.y); lo.z = min(lo.z, v.position.z)
				hi.x = max(hi.x, v.position.x); hi.y = max(hi.y, v.position.y); hi.z = max(hi.z, v.position.z)
			}
			ch.aabb_min = lo
			ch.aabb_max = hi
		}
		ch.dirty_gpu = true
		ch.dirty_physics = true
		if physics3d._state.world_ready && !vol.is_dynamic_rigidbody {
			_sync_chunk_physics_body(vol, ch)
		}
	}
}

// ============================================================================
// BACKGROUND WORKER THREAD & ASYNC BLAST PIPELINE
// ============================================================================

@(private = "file")
_execute_blast_job :: proc(job: ^CSG_Async_Blast_Job) -> CSG_Async_Blast_Result {
	prev_alloc := context.allocator
	alloc := runtime.default_allocator()
	context.allocator = alloc
	defer context.allocator = prev_alloc

	res := CSG_Async_Blast_Result{
		volume_owner    = job.volume_owner,
		world_id        = job.world_id,
		world_blast_pos = job.world_blast_pos,
		blast_radius    = job.blast_radius,
		blast_impulse   = job.blast_impulse,
		spawn_debris    = job.spawn_debris,
		debris_mode     = job.debris_mode,
		seed            = job.seed,
		chunk_outputs   = make([dynamic]CSG_Async_Chunk_Output, 0, len(job.touched_chunks), alloc),
	}

	jaggedness := job.blast_jaggedness if job.blast_jaggedness > 0.001 else csg_settings.blast_jaggedness
	scorch_col := job.scorch_color if job.scorch_color[3] > 0 else [4]u8{88, 80, 74, 255}
	b_slot     := job.blast_mat_slot if job.blast_mat_slot > 0 else 1
	cutter, ok := csg_make_blast_convex(
		job.local_blast_pos,
		job.blast_radius,
		job.seed,
		jaggedness,
		scorch_col,
		alloc,
		b_slot,
	)
	defer if ok do convex_destroy(&cutter)

	for &in_ch in job.touched_chunks {
		out_ch := CSG_Async_Chunk_Output{
			coord                = in_ch.coord,
			destructible_hulls   = in_ch.destructible_hulls,
			indestructible_hulls = in_ch.indestructible_hulls,
			detached_islands     = make([dynamic]CSG_Convex, 0, 4, alloc),
			verts                = make([dynamic]gfx.Vertex, 0, 128, alloc),
			indices              = make([dynamic]u32, 0, 256, alloc),
			submeshes            = make([dynamic]engine.Mesh_Submesh, 0, 2, alloc),
		}

		if ok {
			convex_list_subtract(&out_ch.destructible_hulls, cutter, alloc)
			if len(out_ch.destructible_hulls) <= 36 {
				_ = csg_clean_and_simplify_hulls(&out_ch.destructible_hulls, alloc)
			} else {
				for hi := len(out_ch.destructible_hulls) - 1; hi >= 0; hi -= 1 {
					if !convex_rebuild_bounds_and_prune(&out_ch.destructible_hulls[hi], prune_redundant = false, min_extent = 0.006) {
						convex_destroy(&out_ch.destructible_hulls[hi])
						ordered_remove(&out_ch.destructible_hulls, hi)
					}
				}
			}
		}

		combined := make([dynamic]CSG_Convex, 0, len(out_ch.destructible_hulls) + len(out_ch.indestructible_hulls), context.temp_allocator)
		append(&combined, ..out_ch.destructible_hulls[:])
		append(&combined, ..out_ch.indestructible_hulls[:])
		csg_triangulate_hulls(combined[:], &out_ch.verts, &out_ch.indices, &out_ch.submeshes)

		append(&res.chunk_outputs, out_ch)
		in_ch.destructible_hulls = nil
		in_ch.indestructible_hulls = nil
		for &nh in in_ch.neighbor_hulls do convex_destroy(&nh)
		delete(in_ch.neighbor_hulls)
		in_ch.neighbor_hulls = nil
	}
	delete(job.touched_chunks)
	return res
}

@(private = "file")
_csg_blast_job_worker :: proc(raw: rawptr) {
	job := cast(^CSG_Async_Blast_Job)raw
	if job == nil do return
	res := _execute_blast_job(job)
	free(job, runtime.default_allocator())
	sync.lock(&_worker_state.mutex)
	if _worker_state.running {
		append(&_worker_state.results, res)
	} else {
		prev := context.allocator
		alloc := runtime.default_allocator()
		context.allocator = alloc
		for &co in res.chunk_outputs {
			for &h in co.destructible_hulls do convex_destroy(&h)
			delete(co.destructible_hulls)
			for &h in co.indestructible_hulls do convex_destroy(&h)
			delete(co.indestructible_hulls)
			for &h in co.detached_islands do convex_destroy(&h)
			delete(co.detached_islands)
			delete(co.verts)
			delete(co.indices)
			delete(co.submeshes)
		}
		delete(res.chunk_outputs)
		context.allocator = prev
	}
	sync.unlock(&_worker_state.mutex)
}

@(private = "file")
_ensure_worker_started :: proc() {
	sync.lock(&_worker_state.mutex)
	defer sync.unlock(&_worker_state.mutex)
	if _worker_state.running do return
	prev := context.allocator
	alloc := runtime.default_allocator()
	context.allocator = alloc
	defer context.allocator = prev
	_worker_state.results = make([dynamic]CSG_Async_Blast_Result, alloc)
	_worker_state.blast_fx = make([dynamic]CSG_Blast_FX, alloc)
	_worker_state.debris_list = make([dynamic]CSG_Active_Debris, alloc)
	_worker_state.running = true
}

@(private = "package")
_csg_worker_fence :: proc() -> ^engine.Job_Fence {
	_ensure_worker_started()
	return &_worker_state.in_flight_fence
}

// Ensures any queued or in-flight async blast jobs finish and commit to `vol.chunks`
// before a new blast snapshots `ch.destructible_hulls`, so rapid-fire blast spam never drops a crater
// or overwrites newer craters with an older in-flight snapshot ("turning back time")!
@(private = "file")
_flush_in_flight_worker_blasts :: proc() {
	if !_worker_state.running do return
	engine.job_wait(&_worker_state.in_flight_fence, assist_bg = true)
	csg_drain_completed_results()
}

// Enqueues a Red Faction style runtime boolean blast at `world_pos` with `radius`.
// - Spawns immediate visual shockwave/dust particles on frame T0 to hide the 1-frame async latency.
// - Dispatches the touched 8m^3 chunks to the background worker thread (or executes immediately if worker unavailable).
csg_trigger_blast :: proc(
	world_pos:             [3]f32,
	radius:                f32 = 1.6,
	impulse:               f32 = 12.0,
	cut_material_override: engine.Asset_GUID = {},
	cut_albedo_override:   [4]u8 = {0, 0, 0, 0},
) -> int {
	w := engine.ctx_world()
	if w == nil do return 0
	_ensure_worker_started()

	// Drain any completed or in-flight async blasts before snapshotting chunk hulls so rapid-fire blast spam
	// always carves cumulatively into the latest geometry!
	_flush_in_flight_worker_blasts()

	prev_alloc := context.allocator
	alloc := runtime.default_allocator()
	context.allocator = alloc
	defer context.allocator = prev_alloc

	_worker_state.blast_Links += 1
	seed := _worker_state.blast_Links * 2654435761 + u32(transmute(u32)world_pos.x)

	// 1. Immediate Frame T0 Visual Latency Masking (Shockwave + Dust Cloud + Sparks)
	append(&_worker_state.blast_fx, CSG_Blast_FX{
		world_pos = world_pos,
		radius    = radius,
		age       = 0.0,
		duration  = max(csg_settings.blast_fx_duration_sec, 0.25),
		seed      = seed,
	})
	physics3d.rope_cut_at_point(w, world_pos, radius)

	// 2. Find all CSGVolumes and their 8m^3 spatial chunks overlapping the blast AABB
	Pending_Vox_Detach :: struct {
		vol_owner: engine.Transform_Handle,
		hulls:     [dynamic]CSG_Convex,
		radius:    f32,
	}
	pending_vox_detaches := make([dynamic]Pending_Vox_Detach, 0, 4, context.temp_allocator)
	touched_count := 0
	it := engine.pool_iterator(csg_volumes(w))
	for vol, _ in engine.pool_next(&it) {
		if !vol.enabled || !engine.transform_active_in_hierarchy(vol.owner) do continue
		if !vol.compiled || len(vol.brush_aabbs) != len(vol.brushes) {
			csg_volume_rebuild(vol)
		}

		tw := engine.transform_world(vol.owner)
		inv_m := linalg.inverse(engine.trs_matrix(tw.position, tw.rotation, tw.scale))
		lp4 := inv_m * [4]f32{world_pos.x, world_pos.y, world_pos.z, 1.0}
		local_pos := lp4.xyz

		// Evaluate Material Properties DataTable (`vol.material_preset`) & `vol.blast_resistance` against `impulse` & `radius`:
		res_mult := vol.blast_resistance if vol.blast_resistance > 0.05 else 1.0
		adj_impulse := impulse / res_mult
		adj_radius  := radius / math.sqrt(res_mult)
		should_fracture, eff_radius, jaggedness, scorch_col, _ := csg_eval_blast_against_material(vol.material_preset, adj_radius, adj_impulse)
		if !engine.asset_guid_is_empty(cut_material_override) && engine.asset_guid_is_empty(vol.faker_cut_material_guid) {
			vol.faker_cut_material_guid = cut_material_override
		}
		blast_slot := csg_volume_register_cut_material(vol, cut_material_override)
		if cut_albedo_override.a > 0 {
			scorch_col = cut_albedo_override
		} else if !engine.asset_guid_is_empty(cut_material_override) {
			scorch_col = {255, 255, 255, 255}
		}

		// Even if the main structural volume doesn't fracture (e.g. Steel_Plate / Soft_Metal_Panel / Reinforced_Concrete),
		// still test attached detail instances and fragile glass panes against the blast!
		if !should_fracture {
			_csg_apply_blast_to_instances_and_glass(vol, local_pos, world_pos, radius, impulse, seed)
			continue
		}

		b_min := local_pos - [3]f32{eff_radius, eff_radius, eff_radius}
		b_max := local_pos + [3]f32{eff_radius, eff_radius, eff_radius}

		use_vox_sdf := (vol.destruction_backend == .Lazy_Voxel_SDF && !vol.is_ghoul_bone_csg)

		// =========================================================================
		// ULTRA-FAST SPARSE 64^3 CUT-ONLY .FMESH BLAST PATH:
		// Allocates bricks ONLY inside the crater using cached Mesh `SDF_Brickmap`,
		// clips visual triangles via bitmask, and keeps physics on `Mesh_SDF - Cut64`!
		// =========================================================================
		if use_vox_sdf && _faker_mesh_eligible(vol) {
			carved_n := _apply_faker_cut64_blast(vol, local_pos, eff_radius, seed, jaggedness, scorch_col, blast_slot, alloc)
			if carved_n == 0 {
				_csg_apply_blast_to_instances_and_glass(vol, local_pos, world_pos, radius, impulse, seed)
				continue
			}
			touched_count += 1
			if !engine.asset_guid_is_empty(cut_material_override) && engine.asset_guid_is_empty(vol.faker_cut_material_guid) {
				vol.faker_cut_material_guid = cut_material_override
			}
			if vol.recorded_blasts == nil {
				vol.recorded_blasts = make([dynamic]CSG_Recorded_Blast, 0, 16, alloc)
			}
			append(&vol.recorded_blasts, CSG_Recorded_Blast{
				local_pos = local_pos,
				radius    = eff_radius,
				seed      = seed,
				mat_slot  = blast_slot,
				color     = scorch_col,
			})
			if len(vol.detail_instances) > 0 || len(vol.glass_panes) > 0 {
				context.allocator = prev_alloc
				_csg_apply_blast_to_instances_and_glass(vol, local_pos, world_pos, eff_radius, impulse, seed, true)
				context.allocator = alloc
			}
			if physics3d._state.world_ready {
				if vol.is_dynamic_rigidbody {
					_sync_volume_dynamic_body(vol, true)
				} else {
					_ = _sync_faker_mesh_physics_body(vol, false)
				}
				if physics3d._state.world != nil {
					wlock := physics3d.physics_write_lock()
					sdf.sdf_notify_csg_carved(physics3d._state.world, world_pos, eff_radius * 1.75)
					physics3d.physics_write_unlock(wlock)
				}
			}
			csg_volume_repack_gpu_mesh(vol)
			continue
		}

		// =========================================================================
		// FAST IN-PLACE `.FCSG` SPARSE 64^3 BLAST PATH (< 0.25 ms HIT FRAME,
		// CRISP OUTER CSG SHELL + AMORTIZED 1-CHUNK/TICK ISLAND SNATCHING!):
		// =========================================================================
		if use_vox_sdf {
			sun_vec := [3]f32{0, 0, 0}
			vol_touched := 0
			vox_detached := make([dynamic]CSG_Convex, 0, 8, alloc)
			blast_margin := max(0.25, vol.chunk_size / f32(CSG64_RES - 4) * 2.0)
			nbr_sync := make([dynamic]CSG_Convex, 0, 16, context.temp_allocator)

			for c_key, ch in vol.chunks {
				if len(ch.destructible_hulls) == 0 && ch.voxel_grid64 == nil do continue
				if !aabb_overlaps(ch.aabb_min, ch.aabb_max, b_min, b_max, blast_margin) do continue

				if ch.voxel_grid64 == nil {
					_csg_gather_neighbor_hulls(vol, c_key, ch, &nbr_sync)
					ch.voxel_grid64 = csg_voxel64_init_fcsg_from_hulls(
						ch.destructible_hulls[:],
						ch.aabb_min,
						ch.aabb_max,
						alloc,
						nbr_sync[:],
						_csg_vol_has_custom_material(vol),
					)
				}
				if ch.voxel_grid64 == nil do continue

				_ = csg_voxel64_carve_blast(
					ch.voxel_grid64,
					local_pos,
					eff_radius,
					seed,
					jaggedness,
					scorch_col,
					blast_slot,
					defer_crumb_prune = true,
				)
				if vol.is_dynamic_rigidbody {
					csg_voxel64_build_coarse_hulls(ch.voxel_grid64, &ch.destructible_hulls, alloc)
				}
				csg_voxel64_triangulate_fcsg_chunk(
					ch.voxel_grid64,
					ch.indestructible_hulls[:],
					&ch.verts,
					&ch.indices,
					&ch.submeshes,
					sun_vec,
					_csg_vol_has_custom_material(vol),
				)
				if len(ch.verts) > 0 {
					lo := ch.verts[0].position
					hi := ch.verts[0].position
					for v in ch.verts[1:] {
						lo = linalg.min(lo, v.position)
						hi = linalg.max(hi, v.position)
					}
					ch.aabb_min = lo
					ch.aabb_max = hi
				}
				ch.dirty_gpu     = true
				ch.dirty_physics = true
				if physics3d._state.world_ready && !vol.is_dynamic_rigidbody {
					_sync_chunk_physics_body(vol, ch)
				}
				// Defer 64-bit bitwise crumb pruning & structural island snatching off the hit frame (1 chunk/tick max!)
				_fcsg_enqueue_amortized_chunk(vol.owner, c_key, world_pos, impulse, eff_radius, seed, 1)
				vol_touched   += 1
				touched_count += 1
			}

			if vol_touched == 0 {
				_csg_apply_blast_to_instances_and_glass(vol, local_pos, world_pos, radius, impulse, seed)
				continue
			}

			if !engine.asset_guid_is_empty(cut_material_override) && engine.asset_guid_is_empty(vol.faker_cut_material_guid) {
				vol.faker_cut_material_guid = cut_material_override
			}
			if vol.recorded_blasts == nil {
				vol.recorded_blasts = make([dynamic]CSG_Recorded_Blast, 0, 16, alloc)
			}
			append(&vol.recorded_blasts, CSG_Recorded_Blast{
				local_pos = local_pos,
				radius    = eff_radius,
				seed      = seed,
				mat_slot  = blast_slot,
				color     = scorch_col,
			})

			if len(vol.detail_instances) > 0 || len(vol.glass_panes) > 0 {
				context.allocator = prev_alloc
				_csg_apply_blast_to_instances_and_glass(vol, local_pos, world_pos, eff_radius, impulse, seed, true)
				context.allocator = alloc
			}
			if physics3d._state.world_ready && vol.is_dynamic_rigidbody {
				_sync_volume_dynamic_body(vol, true)
			}
			if vol.spawn_debris {
				shard_count := clamp(int(eff_radius * 2.5), 1, 4)
				context.allocator = prev_alloc
				for s_i in 0 ..< shard_count {
					s_seed := seed + u32(s_i + 1) * 193
					ang    := f32(s_seed & 0xFF) * (2.0 * math.PI / 255.0)
					r_off  := eff_radius * 0.35
					sp_pos := world_pos + [3]f32{math.cos(ang) * r_off, 0.15, math.sin(ang) * r_off}
					sz     := clamp(eff_radius * 0.24, 0.10, 0.35)
					_spawn_debris_shard(sp_pos, {sz, sz * 0.8, sz * 0.9}, world_pos, impulse, vol.debris_collider_mode, s_seed)
				}
				context.allocator = alloc
			}
			if physics3d._state.world_ready && physics3d._state.world != nil {
				wlock := physics3d.physics_write_lock()
				sdf.sdf_notify_csg_carved(physics3d._state.world, world_pos, eff_radius * 1.75)
				physics3d.physics_write_unlock(wlock)
			}
			csg_volume_repack_gpu_mesh(vol)
			if len(vox_detached) > 0 {
				append(&pending_vox_detaches, Pending_Vox_Detach{
					vol_owner = vol.owner,
					hulls     = vox_detached,
					radius    = eff_radius,
				})
			} else {
				delete(vox_detached)
			}
			continue
		}

		touched := make([dynamic]CSG_Async_Chunk_Input, 0, 8, alloc)
		blast_margin := max(0.25, vol.chunk_size / f32(CSG64_RES - 4) * 1.5)
		for coord, ch in vol.chunks {
			if len(ch.destructible_hulls) == 0 do continue
			// Check if chunk AABB overlaps blast AABB
			if !aabb_overlaps(ch.aabb_min, ch.aabb_max, b_min, b_max, blast_margin) do continue

			// Deep-clone only the touched chunk's hulls for the background worker
			d_clone := make([dynamic]CSG_Convex, len(ch.destructible_hulls), alloc)
			for h, i in ch.destructible_hulls {
				d_clone[i] = convex_clone(h, alloc)
			}
			i_clone := make([dynamic]CSG_Convex, len(ch.indestructible_hulls), alloc)
			for h, i in ch.indestructible_hulls {
				i_clone[i] = convex_clone(h, alloc)
			}
			append(&touched, CSG_Async_Chunk_Input{
				coord                = coord,
				aabb_min             = ch.aabb_min,
				aabb_max             = ch.aabb_max,
				destructible_hulls   = d_clone,
				indestructible_hulls = i_clone,
			})
			touched_count += 1
		}

		if len(touched) == 0 {
			delete(touched)
			_csg_apply_blast_to_instances_and_glass(vol, local_pos, world_pos, radius, impulse, seed)
			continue
		}

		if !engine.asset_guid_is_empty(cut_material_override) && engine.asset_guid_is_empty(vol.faker_cut_material_guid) {
			vol.faker_cut_material_guid = cut_material_override
		}

		// Record blast on the volume so individual craters can be inspected/reset, or re-applied on rebuild
		// when `preserve_craters_on_rebuild` is enabled.
		if vol.recorded_blasts == nil {
			vol.recorded_blasts = make([dynamic]CSG_Recorded_Blast, 0, 16, alloc)
		}
		append(&vol.recorded_blasts, CSG_Recorded_Blast{
			local_pos = local_pos,
			radius    = eff_radius,
			seed      = seed,
			mat_slot  = blast_slot,
			color     = scorch_col,
		})

		job := CSG_Async_Blast_Job{
			volume_owner     = vol.owner,
			world_id         = w.id,
			local_blast_pos  = local_pos,
			world_blast_pos  = world_pos,
			blast_radius     = eff_radius,
			blast_impulse    = impulse,
			blast_jaggedness = jaggedness,
			scorch_color     = scorch_col,
			blast_mat_slot   = blast_slot,
			ground_y         = vol.ground_y,
			collapse_islands = vol.enable_structural_collapse,
			spawn_debris     = vol.spawn_debris,
			debris_mode      = vol.debris_collider_mode,
			seed             = seed,
			touched_chunks   = touched,
		}

		if csg_settings.async_destruction_worker {
			jp := new(CSG_Async_Blast_Job, alloc)
			jp^ = job
			engine.job_dispatch(_csg_blast_job_worker, jp, &_worker_state.in_flight_fence, lane = .Background)
		} else {
			res := _execute_blast_job(&job)
			sync.lock(&_worker_state.mutex)
			append(&_worker_state.results, res)
			sync.unlock(&_worker_state.mutex)
			context.allocator = prev_alloc
			csg_drain_completed_results()
			context.allocator = alloc
		}
	}

	for &pd in pending_vox_detaches {
		if len(pd.hulls) > 0 {
			_, src_vol := engine.transform_get_comp(pd.vol_owner, CSGVolume)
			if src_vol != nil {
				islands := csg_group_hulls_into_islands(&pd.hulls, alloc)
				for &isl, isl_idx in islands {
					if len(isl) > 0 {
						lo := isl[0].aabb_min
						hi := isl[0].aabb_max
						for h in isl[1:] {
							lo.x = min(lo.x, h.aabb_min.x); lo.y = min(lo.y, h.aabb_min.y); lo.z = min(lo.z, h.aabb_min.z)
							hi.x = max(hi.x, h.aabb_max.x); hi.y = max(hi.y, h.aabb_max.y); hi.z = max(hi.z, h.aabb_max.z)
						}
						ext := hi - lo
						max_ext := max(ext.x, max(ext.y, ext.z))
						if max_ext >= 0.25 {
							context.allocator = prev_alloc
							_, src_vol = engine.transform_get_comp(pd.vol_owner, CSGVolume)
							if src_vol != nil {
								_ = _spawn_detached_csg_island_volume(
									src_vol,
									isl[:],
									world_pos,
									impulse * 0.40,
									seed + u32(isl_idx + 1) * 97,
								)
							}
							context.allocator = alloc
						}
					}
					for &h in isl do convex_destroy(&h)
					delete(isl)
				}
				delete(islands)
			} else {
				for &h in pd.hulls do convex_destroy(&h)
			}
		}
		delete(pd.hulls)
	}

	if touched_count > 0 {
		pad := [3]f32{radius + 0.5, radius + 0.5, radius + 0.5}
		engine.nav_quarantine_begin(world_pos - pad, world_pos + pad, 0.45, world_pos, radius)
	}

	return touched_count
}

// ============================================================================
// PRE-PHYSICS BATCH COMMIT & VISUAL LATENCY MASKING
// ============================================================================

// Drains completed async CSG results, swaps GPU meshes, performs batched SDF
// collider shape updates, wakes sleeping bodies in the blast AABB, and spawns debris.
csg_drain_completed_results :: proc() {
	if !_worker_state.running do return
	w := engine.ctx_world()
	if w == nil do return

	world_alloc := context.allocator
	alloc := runtime.default_allocator()
	context.allocator = alloc
	defer context.allocator = world_alloc

	max_swaps := int(max(csg_settings.max_chunk_swaps_per_tick, 1))
	swaps_done := 0

	for swaps_done < max_swaps {
		has_res := false
		res: CSG_Async_Blast_Result

		sync.lock(&_worker_state.mutex)
		if len(_worker_state.results) > 0 {
			res = _worker_state.results[0]
			ordered_remove(&_worker_state.results, 0)
			has_res = true
		}
		sync.unlock(&_worker_state.mutex)

		if !has_res do break
		swaps_done += 1

		// Validate target volume still exists in active world
		vol: ^CSGVolume = nil
		if res.world_id == w.id && res.volume_owner != {} && engine.pool_valid(&w.transforms, engine.Handle(res.volume_owner)) {
			_, vol = engine.transform_get_comp(res.volume_owner, CSGVolume)
		}

		if vol == nil || !vol.compiled {
			for &co in res.chunk_outputs {
				for &h in co.destructible_hulls do convex_destroy(&h)
				delete(co.destructible_hulls)
				for &h in co.indestructible_hulls do convex_destroy(&h)
				delete(co.indestructible_hulls)
				for &h in co.detached_islands do convex_destroy(&h)
				delete(co.detached_islands)
				delete(co.verts)
				delete(co.indices)
				delete(co.submeshes)
			}
			delete(res.chunk_outputs)
			continue
		}

		// Apply each modified chunk in a single batch
		for &co in res.chunk_outputs {
			ch, exists := vol.chunks[co.coord]
			if exists && ch != nil {
				for &h in ch.destructible_hulls do convex_destroy(&h)
				delete(ch.destructible_hulls)
				for &h in ch.indestructible_hulls do convex_destroy(&h)
				delete(ch.indestructible_hulls)
				delete(ch.verts)
				delete(ch.indices)
				delete(ch.submeshes)

				ch.destructible_hulls = co.destructible_hulls
				ch.indestructible_hulls = co.indestructible_hulls
				ch.verts = co.verts
				ch.indices = co.indices
				ch.submeshes = co.submeshes
				ch.dirty_gpu = true
				ch.dirty_physics = true

				if len(ch.verts) > 0 {
					lo := ch.verts[0].position
					hi := ch.verts[0].position
					for v in ch.verts[1:] {
						lo.x = min(lo.x, v.position.x)
						lo.y = min(lo.y, v.position.y)
						lo.z = min(lo.z, v.position.z)
						hi.x = max(hi.x, v.position.x)
						hi.y = max(hi.y, v.position.y)
						hi.z = max(hi.z, v.position.z)
					}
					ch.aabb_min = lo
					ch.aabb_max = hi
				}

				if physics3d._state.world_ready && !vol.is_dynamic_rigidbody {
					_sync_chunk_physics_body(vol, ch)
				} else {
					_csg_remove_sdf_body(&ch.static_body)
				}
			} else {
				for &h in co.destructible_hulls do convex_destroy(&h)
				delete(co.destructible_hulls)
				for &h in co.indestructible_hulls do convex_destroy(&h)
				delete(co.indestructible_hulls)
				delete(co.verts)
				delete(co.indices)
				delete(co.submeshes)
			}

			for &island in co.detached_islands do convex_destroy(&island)
			delete(co.detached_islands)
		}
		delete(res.chunk_outputs)

		// Perform volume-wide structural island extraction and spawn severed islands as
		// standalone Dynamic `CSGVolume` physics objects (`CSG_Detached_Piece`)!
		if vol.enable_structural_collapse {
			detached_hulls := make([dynamic]CSG_Convex, 0, 8, alloc)
			_extract_volume_detached_islands(vol, &detached_hulls)
			if len(detached_hulls) > 0 {
				islands := csg_group_hulls_into_islands(&detached_hulls, alloc)
				for &isl, isl_idx in islands {
					if len(isl) > 0 {
						lo := isl[0].aabb_min
						hi := isl[0].aabb_max
						for h in isl[1:] {
							lo.x = min(lo.x, h.aabb_min.x); lo.y = min(lo.y, h.aabb_min.y); lo.z = min(lo.z, h.aabb_min.z)
							hi.x = max(hi.x, h.aabb_max.x); hi.y = max(hi.y, h.aabb_max.y); hi.z = max(hi.z, h.aabb_max.z)
						}
						ext := hi - lo
						max_ext := max(ext.x, max(ext.y, ext.z))
						context.allocator = world_alloc
						if max_ext >= 0.25 {
							_ = _spawn_detached_csg_island_volume(
								vol,
								isl[:],
								res.world_blast_pos,
								res.blast_impulse * 0.40,
								res.seed + u32(isl_idx + 1) * 97,
							)
							_, vol = engine.transform_get_comp(res.volume_owner, CSGVolume)
						}
						context.allocator = alloc
					}
					for &h in isl do convex_destroy(&h)
					delete(isl)
				}
				delete(islands)
			}
			delete(detached_hulls)
		}

		if vol != nil {
			// Pop/hide any CSG-bound detail instances whose backing CSG hull was blasted away,
			// and shatter any 2D glass panes overlapped by the blast in RAM!
			if len(vol.detail_instances) > 0 || len(vol.glass_panes) > 0 {
				tw_v := engine.transform_world(vol.owner)
				model_v := engine.trs_matrix(tw_v.position, tw_v.rotation, tw_v.scale)
				inv_m := linalg.inverse(model_v)
				local_b := (inv_m * [4]f32{res.world_blast_pos.x, res.world_blast_pos.y, res.world_blast_pos.z, 1.0}).xyz
				context.allocator = world_alloc
				_csg_apply_blast_to_instances_and_glass(
					vol,
					local_b,
					res.world_blast_pos,
					res.blast_radius,
					res.blast_impulse,
					res.seed,
					true,
				)
				context.allocator = alloc
			}

			if physics3d._state.world_ready && vol.is_dynamic_rigidbody {
				_sync_volume_dynamic_body(vol, true)
			}

			// Repack combined GPU mesh for the volume
			csg_volume_repack_gpu_mesh(vol)
			rpad := [3]f32{res.blast_radius + 1.0, res.blast_radius + 1.0, res.blast_radius + 1.0}
			engine.navmesh_notify_geometry_changed(res.world_blast_pos - rpad, res.world_blast_pos + rpad)
			_csg_mark_world_sdf_dirty()
		}

		// Wake up any sleeping dynamic rigidbodies inside the blast radius so crates/ragdolls fall into the crater!
		if physics3d._state.world_ready && physics3d._state.world != nil {
			wlock := physics3d.physics_write_lock()
			sdf.sdf_notify_csg_carved(physics3d._state.world, res.world_blast_pos, res.blast_radius * 1.75)
			physics3d.physics_write_unlock(wlock)
		}
	}
}

// Pre-Physics Fixed Step (`order=950`, right before `physics3d`'s `order=1000` step!)
// Ensures all compiled CSG chunks have static SDF bodies and commits batched async swaps.
@(fixed_update={order=950})
csg_fixed_step :: proc(fixed_dt: f32) {
	w := engine.ctx_world()
	if w == nil do return

	// Always drain completed async CSG blasts & 1 amortized `.fcsg` island check per tick even in headless/Edit tests!
	csg_drain_completed_results()
	_ = csg_pump_faker_commits(8, 2.0)
	_ = csg_pump_csg_tri_commits(6, 1.5)
	csg_pump_amortized_fcsg(1)

	sw := physics3d.physics_world_sdf()
	if !physics3d._state.world_ready || sw == nil do return
	wlock := physics3d.physics_write_lock()
	defer physics3d.physics_write_unlock(wlock)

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

	// 1. Sync any newly compiled or dirty CSGVolume chunks to SDF
	it := engine.pool_iterator(csg_volumes(w))
	for vol, _ in engine.pool_next(&it) {
		if !vol.enabled do continue
		t_self := engine.pool_get(&w.transforms, engine.Handle(vol.owner))
		is_direct_root := root_is_identity && t_self != nil && t_self.parent.handle == root_h
		if is_direct_root {
			if !t_self.is_active do continue
		} else {
			if !engine.transform_active_in_hierarchy(vol.owner) do continue
		}
		if !vol.compiled || len(vol.brush_aabbs) != len(vol.brushes) {
			csg_volume_rebuild(vol)
		}
		if vol.physics_world_id != w.id {
			if vol.physics_world_id != 0 {
				for _, ch in vol.chunks {
					ch.static_body = 0
					ch.dirty_physics = true
				}
				for &gp in vol.glass_panes {
					gp.glass_body = 0
					gp.dirty_physics = true
				}
				vol.dynamic_body = 0
				vol.faker_static_body = 0
				vol.has_physics_sync = false
			}
			vol.physics_world_id = w.id
		}
		for &gp in vol.glass_panes {
			if gp.dirty_physics || (!physics3d.is_body_valid(gp.glass_body) && !gp.completely_shattered) {
				csg_sync_glass_pane_physics(vol, &gp)
			}
		}
		tw_cur: engine.Transform_World
		if is_direct_root {
			tw_cur = engine.Transform_World{
				position = t_self.position,
				rotation = t_self.rotation,
				scale    = t_self.scale,
			}
		} else {
			tw_cur = engine.transform_world(vol.owner)
		}
		if vol.faker_hold_physics_until_clipped {
			continue
		}
		if vol.fused_into_ground {
			if physics3d.is_body_valid(vol.dynamic_body) {
				_csg_remove_sdf_body(&vol.dynamic_body)
			}
			if physics3d.is_body_valid(vol.faker_static_body) {
				_csg_remove_sdf_body(&vol.faker_static_body)
			}
			for _, ch in vol.chunks {
				if ch != nil && physics3d.is_body_valid(ch.static_body) {
					_csg_remove_sdf_body(&ch.static_body)
				}
				if ch != nil do ch.dirty_physics = false
			}
			continue
		}
		if vol.is_dynamic_rigidbody {
			need_dyn_sync := !physics3d.is_body_valid(vol.dynamic_body)
			if !need_dyn_sync {
				for _, ch in vol.chunks {
					if ch.dirty_physics || physics3d.is_body_valid(ch.static_body) {
						need_dyn_sync = true
						break
					}
				}
			}
			if need_dyn_sync {
				_sync_volume_dynamic_body(vol, false)
			}
			if physics3d.is_body_valid(vol.dynamic_body) {
				sid := physics3d.body_id_to_sdf(vol.dynamic_body)
				if sdf.sdf_body_is_valid(sw, sid) {
					_apply_csg_volume_collision_filter(vol, &sw.bodies[sid], true)
				}
				q_dot := abs(linalg.dot(tw_cur.rotation, vol.last_physics_rot))
				if vol.has_physics_sync &&
				   (linalg.length2(tw_cur.position - vol.last_physics_pos) > 1e-6 || q_dot < 0.999995) {
					t_rot := engine.quat_to_native(tw_cur.rotation)
					sdf.sdf_body_set_pose(sw, sid, tw_cur.position, t_rot, true)
					sdf.sdf_body_set_velocity(sw, sid, {0, 0, 0}, {0, 0, 0})
					vol.last_physics_pos = tw_cur.position
					vol.last_physics_rot = tw_cur.rotation
					vol.debris_settle_timer = 0
				} else if !vol.has_physics_sync || !sw.bodies[sid].sleeping {
					if pos, q, ok := sdf.sdf_body_get_pose(sw, sid); ok {
						rot_v := engine.quat_from_native(q)
						engine.transform_set_world_position(vol.owner, pos)
						engine.transform_set_world_rotation(vol.owner, rot_v)
						vol.last_physics_pos = pos
						vol.last_physics_rot = rot_v
						vol.has_physics_sync = true
					}
				}

				// Only tiny settled crumbs (`tier == 2`, < 0.14m) retire into the ground after resting cleanly.
				if vol.lazy_collider_tier == 2 && sdf.sdf_body_is_valid(sw, sid) {
					lv, av, _ := sdf.sdf_body_get_velocity(sw, sid)
					resting := sw.bodies[sid].sleeping || (linalg.length2(lv) < 0.08 * 0.08 && linalg.length2(av) < 0.15 * 0.15)
					if resting {
						vol.debris_settle_timer += fixed_dt
						if vol.debris_settle_timer >= 2.0 {
							_ = csg_fuse_debris_into_ground(vol)
						}
					} else {
						vol.debris_settle_timer = 0
					}
				}
			}
		} else {
			if physics3d.is_body_valid(vol.dynamic_body) {
				_csg_remove_sdf_body(&vol.dynamic_body)
			}
			moved_static := vol.has_physics_sync &&
			                (linalg.length2(tw_cur.position - vol.last_physics_pos) > 1e-6 ||
			                 linalg.length2(tw_cur.rotation - vol.last_physics_rot) > 1e-5)
			if _faker_mesh_eligible(vol) {
				need_fm := !physics3d.is_body_valid(vol.faker_static_body)
				if !need_fm {
					for _, ch in vol.chunks {
						if ch.dirty_physics || physics3d.is_body_valid(ch.static_body) {
							need_fm = true
							break
						}
					}
				}
				if need_fm {
					if _sync_faker_mesh_physics_body(vol, false) {
						for _, ch in vol.chunks {
							if physics3d.is_body_valid(ch.static_body) {
								_csg_remove_sdf_body(&ch.static_body)
							}
							ch.dirty_physics = false
						}
					}
				} else if physics3d.is_body_valid(vol.faker_static_body) {
					fsid := physics3d.body_id_to_sdf(vol.faker_static_body)
					if sdf.sdf_body_is_valid(sw, fsid) {
						_apply_csg_volume_collision_filter(vol, &sw.bodies[fsid], false)
					}
					if moved_static {
						t_rot := engine.quat_to_native(tw_cur.rotation)
						sdf.sdf_body_set_pose(sw, fsid, tw_cur.position, t_rot, true)
					}
				}
			}
			if !physics3d.is_body_valid(vol.faker_static_body) {
				for _, ch in vol.chunks {
					if ch.dirty_physics {
						_sync_chunk_physics_body(vol, ch)
					} else if physics3d.is_body_valid(ch.static_body) {
						csid := physics3d.body_id_to_sdf(ch.static_body)
						if sdf.sdf_body_is_valid(sw, csid) {
							_apply_csg_volume_collision_filter(vol, &sw.bodies[csid], false)
						}
						if moved_static {
							t_rot := engine.quat_to_native(tw_cur.rotation)
							sdf.sdf_body_set_pose(sw, csid, tw_cur.position, t_rot, true)
						}
					}
				}
			} else if !_faker_mesh_eligible(vol) {
				_csg_remove_sdf_body(&vol.faker_static_body)
			}
			vol.last_physics_pos = tw_cur.position
			vol.last_physics_rot = tw_cur.rotation
			vol.has_physics_sync = true
		}
	}

	// (Async blast & amortized `.fcsg` island queues already pumped at top of `csg_fixed_step`.)

	// 3. Tick and sync dynamic debris transforms from SDF
	for i := len(_worker_state.debris_list) - 1; i >= 0; i -= 1 {
		deb := &_worker_state.debris_list[i]
		deb.ttl -= fixed_dt
		valid_t := deb.tH != {} && engine.pool_valid(&w.transforms, engine.Handle(deb.tH))
		if deb.ttl <= 0 || !valid_t {
			_csg_remove_sdf_body(&deb.body_id)
			if !engine.asset_guid_is_empty(deb.mesh_guid) {
				engine.mesh_remove_procedural(deb.mesh_guid)
			}
			if valid_t {
				engine.transform_destroy(deb.tH)
			}
			ordered_remove(&_worker_state.debris_list, i)
			continue
		}

		if physics3d.is_body_valid(deb.body_id) {
			if pos, q, ok := sdf.sdf_body_get_pose(sw, physics3d.body_id_to_sdf(deb.body_id)); ok {
				if t := engine.pool_get(&w.transforms, engine.Handle(deb.tH)); t != nil {
					t.position = pos
					t.rotation = engine.quat_from_native(q)
				}
			}
		}
	}
}

// Tick and render Red Faction Blast Visual FX (shockwave rings, dust cloud billboards, flying sparks)
// in both Editor Scene3D and Game views!
csg_tick_and_draw_blast_fx :: proc(dt: f32) {
	// Also drain any completed async blasts when testing in Editor mode (outside Play mode)
	if !physics3d._state.world_ready {
		csg_drain_completed_results()
	}
	// Advance soft-deformer ripple oscillations & elastic springback recovery
	csg_tick_soft_deform_stamps(dt)

	if len(_worker_state.blast_fx) == 0 do return
	gizmos.in_world_space()
	gizmos.with_depth_test(true)

	for i := len(_worker_state.blast_fx) - 1; i >= 0; i -= 1 {
		fx := &_worker_state.blast_fx[i]
		fx.age += max(dt, 0.001)
		if fx.age >= fx.duration {
			ordered_remove(&_worker_state.blast_fx, i)
			continue
		}

		t := clamp(fx.age / fx.duration, 0.0, 1.0)
		inv_t := 1.0 - t

		// Expanding UT2003 Shockwave Rings & Flying Spark Streaks (no solid_sphere balls!)
		ring_r := fx.radius * (0.35 + math.sqrt(t) * 1.35)
		gizmos.with_color({1.0, 0.55, 0.15, inv_t * 0.90})
		gizmos.wire_circle(fx.world_pos, {0, 1, 0}, ring_r, 28)
		gizmos.wire_circle(fx.world_pos, {1, 0, 0}, ring_r * 0.85, 24)
		gizmos.wire_circle(fx.world_pos, {0, 0, 1}, ring_r * 0.85, 24)

		puff_count :: 10
		for p in 0 ..< puff_count {
			ang := f32(p) * (2.0 * math.PI / f32(puff_count)) + f32(fx.seed & 0xFF) * 0.02
			elev := (f32(p % 3) - 0.5) * 0.55
			dir := linalg.normalize0([3]f32{math.cos(ang), elev, math.sin(ang)})

			// Flying orange spark streak
			spark_start := fx.world_pos + dir * (fx.radius * t * 1.1)
			spark_end   := fx.world_pos + dir * (fx.radius * (t * 1.5 + 0.25))
			gizmos.with_color({1.0, 0.82, 0.30, inv_t * 0.95})
			gizmos.line(spark_start, spark_end)
		}
	}
}

@(phase={key=ExitingPlayMode})
csg_exiting_play_mode :: proc() {
	w := engine.ctx_world()
	if w != nil {
		it := engine.pool_iterator(csg_volumes(w))
		for vol, _ in engine.pool_next(&it) {
			vol.physics_world_id = 0
			vol.dynamic_body = 0
			vol.faker_static_body = 0
			for _, ch in vol.chunks {
				ch.static_body = 0
				ch.dirty_physics = true
			}
			for &gp in vol.glass_panes {
				gp.glass_body = 0
				gp.dirty_physics = true
			}
			csg_volume_restore_ram_state(vol)
		}
	}
	for &deb in _worker_state.debris_list {
		if !engine.asset_guid_is_empty(deb.mesh_guid) {
			engine.mesh_remove_procedural(deb.mesh_guid)
		}
	}
	clear(&_worker_state.debris_list)
	clear(&_worker_state.blast_fx)
}

@(phase={key=Shutdown})
csg_shutdown :: proc() {
	if _worker_state.running {
		engine.job_wait(&_worker_state.in_flight_fence, assist_bg = true)
		_ = engine.job_flush_commits()
		csg_flush_faker_commits_shutdown()
		sync.lock(&_worker_state.mutex)
		_worker_state.running = false
		sync.unlock(&_worker_state.mutex)
	} else {
		csg_flush_faker_commits_shutdown()
	}
	csg_faker_src_cache_shutdown()
	csg_gpu_deform_shutdown()
	csg_flush_csg_tri_commits_shutdown()
	_csg_reset_sliced_debris_ring()
	prev := context.allocator
	alloc := runtime.default_allocator()
	context.allocator = alloc
	defer context.allocator = prev

	for &res in _worker_state.results {
		for &co in res.chunk_outputs {
			for &h in co.destructible_hulls do convex_destroy(&h)
			delete(co.destructible_hulls)
			for &h in co.indestructible_hulls do convex_destroy(&h)
			delete(co.indestructible_hulls)
			for &h in co.detached_islands do convex_destroy(&h)
			delete(co.detached_islands)
			delete(co.verts)
			delete(co.indices)
			delete(co.submeshes)
		}
		delete(res.chunk_outputs)
	}
	delete(_worker_state.results)
	_worker_state.results = nil
	delete(_worker_state.blast_fx)
	_worker_state.blast_fx = nil
	delete(_worker_state.debris_list)
	_worker_state.debris_list = nil
	_fcsg_amortized_count = 0
}

// ============================================================================
// ZERO-ALLOCATION AMORTIZED `.FCSG` ISLAND SNATCHER & CRUMB PRUNER QUEUE
// ============================================================================

@(private = "file")
FCSG_AMORTIZED_MAX :: 128

@(private = "file")
FCSG_Amortized_Task :: struct {
	vol_owner:   engine.Transform_Handle,
	coord:       [3]i32,
	blast_pos:   [3]f32,
	impulse:     f32,
	radius:      f32,
	seed:        u32,
	delay_ticks: i32,
}

@(private = "file")
_fcsg_amortized_queue: [FCSG_AMORTIZED_MAX]FCSG_Amortized_Task

@(private = "file")
_fcsg_amortized_count: int

@(private = "file")
_fcsg_enqueue_amortized_chunk :: proc(
	vol_owner:   engine.Transform_Handle,
	coord:       [3]i32,
	blast_pos:   [3]f32,
	impulse:     f32,
	radius:      f32,
	seed:        u32,
	delay_ticks: i32 = 8,
) {
	// Coalesce repeated hits on the same chunk so rapid-fire blasts only run 1 island check after settling!
	for i in 0 ..< _fcsg_amortized_count {
		t := &_fcsg_amortized_queue[i]
		if t.vol_owner == vol_owner && t.coord == coord {
			t.blast_pos   = blast_pos
			t.impulse     = max(t.impulse, impulse)
			t.radius      = max(t.radius, radius)
			t.seed        = seed
			t.delay_ticks = delay_ticks
			return
		}
	}
	if _fcsg_amortized_count >= FCSG_AMORTIZED_MAX {
		// Evict oldest entry immediately rather than dropping or allocating
		for i in 1 ..< FCSG_AMORTIZED_MAX {
			_fcsg_amortized_queue[i - 1] = _fcsg_amortized_queue[i]
		}
		_fcsg_amortized_count = FCSG_AMORTIZED_MAX - 1
	}
	_fcsg_amortized_queue[_fcsg_amortized_count] = FCSG_Amortized_Task{
		vol_owner   = vol_owner,
		coord       = coord,
		blast_pos   = blast_pos,
		impulse     = impulse,
		radius      = radius,
		seed        = seed,
		delay_ticks = delay_ticks,
	}
	_fcsg_amortized_count += 1
}

// Pumps up to `budget_chunks` ready `.fcsg` background island-snatching & crumb-pruning tasks.
csg_pump_amortized_fcsg :: proc(budget_chunks := 1, ignore_delay := false) -> (processed: int) {
	if _fcsg_amortized_count == 0 do return 0
	w := engine.ctx_world()
	if w == nil {
		_fcsg_amortized_count = 0
		return 0
	}

	if !ignore_delay {
		for i in 0 ..< _fcsg_amortized_count {
			if _fcsg_amortized_queue[i].delay_ticks > 0 {
				_fcsg_amortized_queue[i].delay_ticks -= 1
			}
		}
	}

	prev_alloc := context.allocator
	alloc := runtime.default_allocator()
	defer context.allocator = prev_alloc

	idx := 0
	for idx < _fcsg_amortized_count && processed < max(budget_chunks, 1) {
		task := _fcsg_amortized_queue[idx]
		if !ignore_delay && task.delay_ticks > 0 {
			idx += 1
			continue
		}
		for k in idx + 1 ..< _fcsg_amortized_count {
			_fcsg_amortized_queue[k - 1] = _fcsg_amortized_queue[k]
		}
		_fcsg_amortized_count -= 1

		if !engine.pool_valid(&w.transforms, engine.Handle(task.vol_owner)) do continue
		_, vol := engine.transform_get_comp(task.vol_owner, CSGVolume)
		if vol == nil || !vol.enabled || vol.chunks == nil do continue
		ch, cok := vol.chunks[task.coord]
		if !cok || ch == nil || ch.voxel_grid64 == nil || !ch.voxel_grid64.has_cuts do continue

		processed += 1
		context.allocator = alloc
		detached := make([dynamic]CSG_Convex, 0, 4, alloc)
		out_ptr := &detached if vol.enable_structural_collapse else nil
		modified := csg_voxel64_extract_ungrounded_islands(
			ch.voxel_grid64,
			vol.ground_y,
			ch.indestructible_hulls[:],
			vol.is_dynamic_rigidbody,
			out_ptr,
			alloc,
		)
		if modified {
			if vol.is_dynamic_rigidbody {
				csg_voxel64_build_coarse_hulls(ch.voxel_grid64, &ch.destructible_hulls, alloc)
			}
			csg_voxel64_triangulate_fcsg_chunk(
				ch.voxel_grid64,
				ch.indestructible_hulls[:],
				&ch.verts,
				&ch.indices,
				&ch.submeshes,
				{0, 0, 0},
				_csg_vol_has_custom_material(vol),
			)
			if len(ch.verts) > 0 {
				lo := ch.verts[0].position
				hi := ch.verts[0].position
				for v in ch.verts[1:] {
					lo = linalg.min(lo, v.position)
					hi = linalg.max(hi, v.position)
				}
				ch.aabb_min = lo
				ch.aabb_max = hi
			}
			ch.dirty_gpu     = true
			ch.dirty_physics = true
			if physics3d._state.world_ready {
				if vol.is_dynamic_rigidbody {
					_sync_volume_dynamic_body(vol, true)
				} else {
					_sync_chunk_physics_body(vol, ch)
				}
			}
			csg_volume_repack_gpu_mesh(vol)
		}

		if len(detached) > 0 {
			for &isl, isl_i in detached {
				isl_slice := [1]CSG_Convex{isl}
				context.allocator = prev_alloc
				_ = _spawn_detached_csg_island_volume(
					vol,
					isl_slice[:],
					task.blast_pos,
					task.impulse * 0.40,
					task.seed + u32(isl_i + 1) * 97,
				)
				_, vol = engine.transform_get_comp(task.vol_owner, CSGVolume)
				context.allocator = alloc
				convex_destroy(&isl)
			}
		}
		delete(detached)
	}
	return processed
}

// ============================================================================
// ASYNC REGULAR CSG TRIANGULATION (JOBS V2 `.Background` + TIME-BUDGETED PUMP)
// ============================================================================

@(private = "file")
_Async_CSG_Tri_Chunk_In :: struct {
	coord:     [3]i32,
	hulls:     [dynamic]CSG_Convex,
	neighbors: [dynamic]CSG_Convex,
}

@(private = "file")
_Async_CSG_Tri_Chunk_Out :: struct {
	coord:     [3]i32,
	verts:     [dynamic]gfx.Vertex,
	indices:   [dynamic]u32,
	submeshes: [dynamic]engine.Mesh_Submesh,
}

@(private = "file")
_Async_CSG_Tri_Job :: struct {
	world_id:   u64,
	owner:      engine.Transform_Handle,
	gen:        u32,
	white_vcol: bool,
	in_chunks:  [dynamic]_Async_CSG_Tri_Chunk_In,
	out_chunks: [dynamic]_Async_CSG_Tri_Chunk_Out,
}

@(private = "file")
_pending_csg_tri_commits: [dynamic]^_Async_CSG_Tri_Job
@(private = "file")
_csg_tri_mu: sync.Mutex
@(private = "file")
_csg_tri_fence: engine.Job_Fence

@(private = "file")
_free_async_csg_tri_inputs :: proc(job: ^_Async_CSG_Tri_Job) {
	if job == nil do return
	for &ic in job.in_chunks {
		for &h in ic.hulls do convex_destroy(&h)
		delete(ic.hulls)
		for &nh in ic.neighbors do convex_destroy(&nh)
		delete(ic.neighbors)
	}
	delete(job.in_chunks)
	job.in_chunks = nil
}

@(private = "file")
_free_async_csg_tri_job :: proc(job: ^_Async_CSG_Tri_Job) {
	if job == nil do return
	_free_async_csg_tri_inputs(job)
	for &oc in job.out_chunks {
		delete(oc.verts)
		delete(oc.indices)
		delete(oc.submeshes)
	}
	delete(job.out_chunks)
	free(job, runtime.default_allocator())
}

@(private = "file")
_async_csg_tri_worker :: proc(raw: rawptr) {
	job := cast(^_Async_CSG_Tri_Job)raw
	if job == nil do return
	prev_alloc := context.allocator
	alloc := runtime.default_allocator()
	context.allocator = alloc
	defer {
		context.allocator = prev_alloc
		free_all(context.temp_allocator)
	}

	job.out_chunks = make([dynamic]_Async_CSG_Tri_Chunk_Out, 0, len(job.in_chunks), alloc)
	for &ic in job.in_chunks {
		oc := _Async_CSG_Tri_Chunk_Out{
			coord     = ic.coord,
			verts     = make([dynamic]gfx.Vertex, 0, max(len(ic.hulls) * 24, 16), alloc),
			indices   = make([dynamic]u32, 0, max(len(ic.hulls) * 36, 24), alloc),
			submeshes = make([dynamic]engine.Mesh_Submesh, 0, 2, alloc),
		}
		csg_triangulate_hulls(
			ic.hulls[:],
			&oc.verts,
			&oc.indices,
			&oc.submeshes,
			{0, 0, 0},
			ic.neighbors[:],
			job.white_vcol,
		)
		append(&job.out_chunks, oc)
	}
	_free_async_csg_tri_inputs(job)

	sync.mutex_lock(&_csg_tri_mu)
	append(&_pending_csg_tri_commits, job)
	sync.mutex_unlock(&_csg_tri_mu)
}

@(private = "package")
csg_dispatch_async_csg_triangulate :: proc(vol: ^CSGVolume) -> bool {
	if vol == nil || vol.owner == {} || gfx.device() == nil do return false
	if engine.job_system_worker_count() == 0 || vol.is_faker_mesh || vol.chunks == nil do return false
	for _, ch in vol.chunks {
		if ch != nil && ch.voxel_grid64 != nil && ch.voxel_grid64.has_cuts {
			return false
		}
	}
	w := engine.ctx_world()
	if w == nil do return false

	alloc := runtime.default_allocator()
	prev_alloc := context.allocator
	context.allocator = alloc
	defer context.allocator = prev_alloc

	job := new(_Async_CSG_Tri_Job, alloc)
	vol.csg_tri_async_gen += 1
	job.world_id   = w.id
	job.owner      = vol.owner
	job.gen        = vol.csg_tri_async_gen
	job.white_vcol = _csg_vol_has_custom_material(vol)
	job.in_chunks  = make([dynamic]_Async_CSG_Tri_Chunk_In, 0, len(vol.chunks), alloc)

	neighbor_scratch := make([dynamic]CSG_Convex, 0, 16, context.temp_allocator)
	for coord, ch in vol.chunks {
		if ch == nil do continue
		ic := _Async_CSG_Tri_Chunk_In{
			coord     = coord,
			hulls     = make([dynamic]CSG_Convex, 0, len(ch.destructible_hulls) + len(ch.indestructible_hulls), alloc),
			neighbors = make([dynamic]CSG_Convex, 0, 8, alloc),
		}
		for &h in ch.destructible_hulls   do append(&ic.hulls, convex_clone(h, alloc))
		for &h in ch.indestructible_hulls do append(&ic.hulls, convex_clone(h, alloc))
		clear(&neighbor_scratch)
		_csg_gather_neighbor_hulls(vol, coord, ch, &neighbor_scratch)
		for &nh in neighbor_scratch do append(&ic.neighbors, convex_clone(nh, alloc))
		append(&job.in_chunks, ic)
	}

	engine.job_dispatch(_async_csg_tri_worker, job, &_csg_tri_fence, lane = .Background)
	return true
}

csg_pump_csg_tri_commits :: proc(max_jobs := 6, budget_ms := f64(1.5)) -> int {
	t0 := time.tick_now()
	committed := 0
	prev_alloc := context.allocator
	alloc := runtime.default_allocator()
	context.allocator = alloc
	defer context.allocator = prev_alloc

	for committed < max_jobs {
		sync.mutex_lock(&_csg_tri_mu)
		if len(_pending_csg_tri_commits) == 0 {
			sync.mutex_unlock(&_csg_tri_mu)
			break
		}
		job := _pending_csg_tri_commits[0]
		ordered_remove(&_pending_csg_tri_commits, 0)
		sync.mutex_unlock(&_csg_tri_mu)

		if job != nil {
			w := engine.ctx_world()
			if w != nil && w.id == job.world_id && engine.pool_valid(&w.transforms, engine.Handle(job.owner)) {
				if _, vol := engine.transform_get_comp(job.owner, CSGVolume); vol != nil && vol.csg_tri_async_gen == job.gen {
					for &oc in job.out_chunks {
						if ch, ok := vol.chunks[oc.coord]; ok && ch != nil {
							delete(ch.verts)
							delete(ch.indices)
							delete(ch.submeshes)
							ch.verts = oc.verts
							ch.indices = oc.indices
							ch.submeshes = oc.submeshes
							oc.verts = nil
							oc.indices = nil
							oc.submeshes = nil
							ch.dirty_gpu = true
							if !vol.is_dynamic_rigidbody && !physics3d.is_body_valid(ch.static_body) {
								ch.dirty_physics = true
							}
						}
					}
					vol.gpu_dirty = true
					csg_volume_upload_gpu_now(vol)
					committed += 1
				}
			}
			_free_async_csg_tri_job(job)
		}
		if time.duration_milliseconds(time.tick_since(t0)) >= budget_ms {
			break
		}
	}
	return committed
}

csg_flush_csg_tri_commits_shutdown :: proc() {
	engine.job_wait(&_csg_tri_fence, assist_bg = true)
	sync.mutex_lock(&_csg_tri_mu)
	prev_alloc := context.allocator
	context.allocator = runtime.default_allocator()
	for job in _pending_csg_tri_commits {
		_free_async_csg_tri_job(job)
	}
	delete(_pending_csg_tri_commits)
	_pending_csg_tri_commits = nil
	context.allocator = prev_alloc
	sync.mutex_unlock(&_csg_tri_mu)
}

// ============================================================================
// BOUNDED DYNAMIC SLICED DEBRIS RING
// ============================================================================

MAX_SLICED_DEBRIS_VOLUMES :: 256

@(private = "file")
_sliced_debris_ring: [dynamic]engine.Transform_Handle

@(private = "file")
_csg_register_sliced_debris_volume :: proc(owner: engine.Transform_Handle, vol: ^CSGVolume) {
	if owner == {} || vol == nil || !vol.is_dynamic_rigidbody do return
	tw := engine.transform_world(owner)
	vlo, vhi, vok := csg_volume_local_aabb(vol)
	if !vok do return
	ext := (vhi - vlo) * [3]f32{abs(tw.scale.x), abs(tw.scale.y), abs(tw.scale.z)}
	if max(ext.x, max(ext.y, ext.z)) >= 0.65 do return

	prev_alloc := context.allocator
	context.allocator = runtime.default_allocator()
	defer context.allocator = prev_alloc

	append(&_sliced_debris_ring, owner)
	w := engine.ctx_world()
	for len(_sliced_debris_ring) > MAX_SLICED_DEBRIS_VOLUMES {
		old_h := _sliced_debris_ring[0]
		ordered_remove(&_sliced_debris_ring, 0)
		if w != nil && old_h != {} && engine.pool_valid(&w.transforms, engine.Handle(old_h)) {
			engine.transform_destroy(old_h)
		}
	}
}

@(private = "file")
_csg_reset_sliced_debris_ring :: proc() {
	delete(_sliced_debris_ring)
	_sliced_debris_ring = nil
}
