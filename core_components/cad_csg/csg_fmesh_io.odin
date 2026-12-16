package cad_csg

// Faker CSG mesh auto-fit, SDF brickmap cache, envelope sync & binary `.fmesh` save/spawn I/O.

import "base:runtime"
import "core:math"
import "core:math/linalg"
import "core:mem"
import "core:os"
import "core:path/filepath"
import "core:sync"
import engine "haati:engine"
import gfx "haati:engine/gfx"
import physics3d "haati:packages/physics3d"
import sdf "haati:packages/physics_sdf"

// ============================================================================
// FAKER CSG RUNTIME (CSG COLLIDER VOLUME `B` + INNER GPU MESH INSTANCE `A`)
// ============================================================================

// Computes the local-space AABB `[bmin, bmax]` of a `CSGVolume` across all its `runtime_hulls`, `chunks`, or `brushes`.
csg_get_volume_local_aabb :: proc(vol: ^CSGVolume) -> (bmin, bmax: [3]f32, ok: bool) {
	if vol == nil do return {-0.5, -0.5, -0.5}, {0.5, 0.5, 0.5}, false
	bmin = { 1e30,  1e30,  1e30}
	bmax = {-1e30, -1e30, -1e30}
	found := false

	for h in vol.runtime_hulls {
		bmin = linalg.min(bmin, h.aabb_min)
		bmax = linalg.max(bmax, h.aabb_max)
		found = true
	}
	if !found && vol.chunks != nil {
		for _, ch in vol.chunks {
			if ch == nil do continue
			for h in ch.destructible_hulls {
				bmin = linalg.min(bmin, h.aabb_min)
				bmax = linalg.max(bmax, h.aabb_max)
				found = true
			}
			for h in ch.indestructible_hulls {
				bmin = linalg.min(bmin, h.aabb_min)
				bmax = linalg.max(bmax, h.aabb_max)
				found = true
			}
		}
	}
	if !found {
		for b in vol.brushes {
			if b.op != .Add do continue
			half := b.size * 0.5
			bmin = linalg.min(bmin, b.center - half)
			bmax = linalg.max(bmax, b.center + half)
			found = true
		}
	}
	if !found {
		return {-0.5, -0.5, -0.5}, {0.5, 0.5, 0.5}, false
	}
	return bmin, bmax, true
}

// Auto-fits the inner Mesh Instance (`vol.faker_mesh_guid`) so its AABB is centered and scaled
// to fit cleanly inside the `CSGVolume`'s local bounds (leaving `vol.faker_margin` clearance).
csg_autofit_faker_mesh_to_volume :: proc(vol: ^CSGVolume) {
	fk := csg_faker(vol)
	if vol == nil || fk == nil || engine.asset_guid_is_empty(fk.mesh_guid) do return
	if (.Compiled not_in vol.runtime_flags) {
		csg_volume_rebuild(vol)
	}
	csg_min, csg_max, csg_ok := csg_get_volume_local_aabb(vol)
	if !csg_ok do return

	mf := engine.MeshFilter{mesh = engine.PPtr{guid = fk.mesh_guid, local_id = fk.mesh_local_id}}
	mesh, m_ok := engine.mesh_load_filter(&mf)
	if !m_ok do return

	mesh_ext := mesh.aabb_max - mesh.aabb_min
	if mesh_ext.x < 1e-4 && mesh_ext.y < 1e-4 && mesh_ext.z < 1e-4 do return

	csg_center := (csg_min + csg_max) * 0.5
	csg_ext    := csg_max - csg_min
	margin     := clamp(fk.margin, 0.0, 0.25)
	target_ext := [3]f32{
		max(csg_ext.x - margin * 2.0, csg_ext.x * 0.85),
		max(csg_ext.y - margin * 2.0, csg_ext.y * 0.85),
		max(csg_ext.z - margin * 2.0, csg_ext.z * 0.85),
	}

	sx := target_ext.x / max(mesh_ext.x, 1e-3)
	sy := target_ext.y / max(mesh_ext.y, 1e-3)
	sz := target_ext.z / max(mesh_ext.z, 1e-3)
	fk.mesh_scale = {sx, sy, sz}

	mesh_center := (mesh.aabb_min + mesh.aabb_max) * 0.5
	fk.mesh_offset = csg_center - mesh_center * fk.mesh_scale
}

@(private = "file")
_Faker_SDF_Key :: struct {
	guid:     engine.Asset_GUID,
	local_id: engine.Local_ID,
}

@(private = "file")
_faker_sdf_cache_mutex: sync.Mutex
@(private = "file")
_faker_mesh_sdf_cache: map[_Faker_SDF_Key]^sdf.SDF_Brickmap

// Shared Mesh -> SDF_Brickmap cache for `.fmesh` bodies (baked once per mesh GUID + local_id, shared across all instances).
csg_get_or_bake_faker_mesh_sdf :: proc(mesh_guid: engine.Asset_GUID, local_id: engine.Local_ID = 0) -> ^sdf.SDF_Brickmap {
	if engine.asset_guid_is_empty(mesh_guid) do return nil

	cache_key := _Faker_SDF_Key{guid = mesh_guid, local_id = local_id}
	sync.mutex_lock(&_faker_sdf_cache_mutex)
	if bm, ok := _faker_mesh_sdf_cache[cache_key]; ok {
		sync.mutex_unlock(&_faker_sdf_cache_mutex)
		return bm
	}
	sync.mutex_unlock(&_faker_sdf_cache_mutex)

	tmp_mf := engine.MeshFilter{mesh = engine.PPtr{guid = mesh_guid, local_id = local_id}}
	part, pok := engine.mesh_filter_part(&tmp_mf)
	if !pok do return nil
	if gfx.device() != nil {
		_, _ = engine.mesh_load(mesh_guid, part)
	}
	src_verts, src_inds, ok := engine.mesh_read_cpu_geometry(&tmp_mf, context.temp_allocator)
	if !ok || len(src_verts) < 3 || len(src_inds) < 3 {
		return nil
	}
	pts := make([][3]f32, len(src_verts), runtime.default_allocator())
	defer delete(pts, runtime.default_allocator())
	for v, i in src_verts do pts[i] = v.position

	clean_inds := make([dynamic]u32, 0, len(src_inds), runtime.default_allocator())
	defer delete(clean_inds)
	n_pts := len(pts)
	tri_n := len(src_inds) / 3
	for ti in 0 ..< tri_n {
		i0 := src_inds[ti * 3 + 0]
		i1 := src_inds[ti * 3 + 1]
		i2 := src_inds[ti * 3 + 2]
		if int(i0) >= n_pts || int(i1) >= n_pts || int(i2) >= n_pts do continue
		append(&clean_inds, i0, i1, i2)
	}
	if len(clean_inds) < 3 do return nil

	bm := sdf.sdf_bake_mesh_brickmap(pts, clean_inds[:], 24, 3.0, true, runtime.default_allocator())
	if bm == nil do return nil

	sync.mutex_lock(&_faker_sdf_cache_mutex)
	if existing, found := _faker_mesh_sdf_cache[cache_key]; found {
		sync.mutex_unlock(&_faker_sdf_cache_mutex)
		sdf.sdf_brickmap_destroy(bm, runtime.default_allocator())
		return existing
	}
	if _faker_mesh_sdf_cache == nil {
		_faker_mesh_sdf_cache = make(map[_Faker_SDF_Key]^sdf.SDF_Brickmap, 16, runtime.default_allocator())
	}
	_faker_mesh_sdf_cache[cache_key] = bm
	sync.mutex_unlock(&_faker_sdf_cache_mutex)
	return bm
}

@(private = "package")
csg_faker_mesh_sdf_cache_extract_for_guid :: proc(
	mesh_guid: engine.Asset_GUID,
	allocator := context.temp_allocator,
) -> [dynamic]^sdf.SDF_Brickmap {
	out := make([dynamic]^sdf.SDF_Brickmap, 0, 4, allocator)
	if engine.asset_guid_is_empty(mesh_guid) do return out
	sync.mutex_lock(&_faker_sdf_cache_mutex)
	defer sync.mutex_unlock(&_faker_sdf_cache_mutex)
	if len(_faker_mesh_sdf_cache) == 0 do return out
	to_del := make([dynamic]_Faker_SDF_Key, 0, 4, context.temp_allocator)
	for k in _faker_mesh_sdf_cache {
		if k.guid == mesh_guid do append(&to_del, k)
	}
	for k in to_del {
		if bm, ok := _faker_mesh_sdf_cache[k]; ok {
			if bm != nil do append(&out, bm)
			delete_key(&_faker_mesh_sdf_cache, k)
		}
	}
	return out
}

@(private = "package")
csg_faker_mesh_sdf_cache_destroy_list :: proc(bms: []^sdf.SDF_Brickmap) {
	if len(bms) == 0 do return
	wlock := physics3d.physics_write_lock()
	defer physics3d.physics_write_unlock(wlock)
	alloc := runtime.default_allocator()
	orphan_ids := make([dynamic]u32, 0, 8, context.temp_allocator)
	for bm in bms {
		if bm == nil do continue
		if physics3d._state.world != nil {
			clear(&orphan_ids)
			sdf.sdf_world_remove_bodies_referencing_brickmap(physics3d._state.world, bm, &orphan_ids)
			for sid in orphan_ids {
				delete_key(&physics3d._state.body_owner, physics3d.body_id_from_sdf(sid))
			}
		}
		sdf.sdf_brickmap_destroy(bm, alloc)
	}
}

@(private = "package")
csg_faker_mesh_sdf_cache_invalidate :: proc(mesh_guid: engine.Asset_GUID) {
	doomed := csg_faker_mesh_sdf_cache_extract_for_guid(mesh_guid, context.temp_allocator)
	csg_faker_mesh_sdf_cache_destroy_list(doomed[:])
}

@(private = "package")
csg_faker_mesh_sdf_cache_shutdown :: proc() {
	sync.mutex_lock(&_faker_sdf_cache_mutex)
	alloc := runtime.default_allocator()
	for _, bm in _faker_mesh_sdf_cache {
		if bm != nil do sdf.sdf_brickmap_destroy(bm, alloc)
	}
	delete(_faker_mesh_sdf_cache)
	_faker_mesh_sdf_cache = nil
	sync.mutex_unlock(&_faker_sdf_cache_mutex)
}

// Ensures a `CSGVolume` configured as a Faker CSG has valid CSG geometry:
// - If `vol` ALREADY has `runtime_hulls` (e.g. from "Turn Mesh into CSG") or `brushes`, preserves them!
// - Only generates a fallback bounding brush if `vol` has zero hulls and zero brushes.
csg_update_faker_mesh_envelope :: proc(vol: ^CSGVolume) {
	if vol == nil || (vol.kind != .Faker_Mesh) do return
	fk := csg_ensure_faker(vol)

	margin := clamp(fk.margin, 0.005, 0.50)
	fk.margin = margin
	if linalg.length2(fk.mesh_scale) < 1e-4 {
		fk.mesh_scale = {1, 1, 1}
	}

	// If the CSGVolume already has converted mesh hulls (`runtime_hulls`) or authored `brushes`,
	// keep its exact CSG collision geometry intact!
	if len(vol.runtime_hulls) > 0 || len(vol.brushes) > 0 {
		csg_volume_rebuild(vol)
		csg_volume_sync_colliders_only(vol)
		return
	}

	// Fallback only when `vol` has no CSG geometry yet: fit a bounding CSG brush around `fk.mesh_guid`
	half_ext := [3]f32{0.5, 0.5, 0.5}
	center_off := [3]f32{0, 0, 0}
	if !engine.asset_guid_is_empty(fk.mesh_guid) {
		mf := engine.MeshFilter{mesh = engine.PPtr{guid = fk.mesh_guid, local_id = fk.mesh_local_id}}
		if mesh, ok := engine.mesh_load_filter(&mf); ok {
			ext := (mesh.aabb_max - mesh.aabb_min) * 0.5
			if linalg.length2(ext) > 1e-4 {
				half_ext = ext
				center_off = (mesh.aabb_min + mesh.aabb_max) * 0.5
			}
		}
	}

	scale := fk.mesh_scale
	padded_size := [3]f32{
		max(half_ext.x * abs(scale.x) + margin, 0.03) * 2.0,
		max(half_ext.y * abs(scale.y) + margin, 0.03) * 2.0,
		max(half_ext.z * abs(scale.z) + margin, 0.03) * 2.0,
	}
	b_center := center_off * scale + fk.mesh_offset
	row := csg_get_material_row(vol.material_preset)
	_ = csg_volume_add_brush(
		vol,
		"FakerCSG_Hull",
		.Add,
		.Box,
		b_center,
		padded_size,
		0.0,
		row.base_color,
		true,
		false,
	)
	csg_volume_rebuild(vol)
	csg_volume_sync_colliders_only(vol)
}

// Attaches a GPU Mesh Instance (`mesh_guid`) inside an existing `CSGVolume` (`vol`),
// converting the `CSGVolume` into a **Faker CSG** without destroying its existing CSG hulls!
csg_attach_mesh_instance_to_csg :: proc(
	vol:       ^CSGVolume,
	mesh_guid: engine.Asset_GUID,
	mat_guid:  engine.Asset_GUID = {},
	auto_fit:  bool              = false,
) -> bool {
	if vol == nil || engine.asset_guid_is_empty(mesh_guid) do return false

	vol.enabled = true
	vol.kind = .Faker_Mesh
	fk := csg_ensure_faker(vol)
	fk.mesh_guid = mesh_guid
	if !engine.asset_guid_is_empty(mat_guid) {
		fk.material_guid = mat_guid
	}
	if linalg.length2(fk.mesh_scale) < 1e-4 {
		fk.mesh_scale = {1, 1, 1}
	}
	vol.flags += {.Faker_Hide_Outer_Shell}
	vol.flags += {.Faker_Render_Cut_Interior}
	vol.flags += {.Faker_Transfer_Dents}
	vol.flags += {.Faker_Split_On_Slice}

	// If the same entity still had an enabled standalone MeshRenderer, disable it so the mesh isn't drawn twice
	if vol.owner != {} {
		if _, mr := engine.transform_get_comp(vol.owner, engine.MeshRenderer); mr != nil && mr.enabled {
			if engine.asset_guid_is_empty(fk.material_guid) && len(mr.materials) > 0 {
				fk.material_guid = mr.materials[0]
			}
			mr.enabled = false
		}
	}

	csg_update_faker_mesh_envelope(vol)
	if auto_fit {
		csg_autofit_faker_mesh_to_volume(vol)
	}
	if s := engine.sm_scene_get_active(); s != nil do s.dirty = true
	return true
}

// ============================================================================
// ZERO-JSON BINARY `.fmesh` ARCHETYPE FORMAT (NO JSON PARSING FOR PROJECTILES!)
// ============================================================================
// Binary `.fmesh` header + serialized CSG convex hulls so any Faker CSG (CSG Collider + Mesh Instance)
// can be saved to disk and spawned at runtime with zero JSON parsing!
CSG_FAKER_BINARY_MAGIC   :: u32(0x484D_4B46) // "FKMH"
CSG_FAKER_BINARY_VERSION :: u32(5)
CSG_FAKER_BINARY_MIN_VER :: u32(4)
CSG_FAKER_MAX_HULLS      :: u32(4096)
CSG_FAKER_MAX_ANALYTIC   :: u32(256)

// Explicit packed wire layout for `.fmesh` convex planes (zero uninitialized padding bytes).
CSG_Plane_Wire :: struct #packed {
	normal:        [3]f32,
	dist:          f32,
	mat_slot:      u8,
	uv_lock_brush: u8,
	color:         [4]u8,
	_pad:          [2]u8,
	uv_scale:      f32,
	uv_offset:     [2]f32,
	uv_rot_deg:    f32,
}

CSG_Analytic_Prim_Wire :: struct #packed {
	kind:         CSG_Analytic_Prim_Kind,
	_pad:         [3]u8,
	local_pos:    [3]f32,
	local_rot:    [4]f32,
	half_extents: [3]f32,
	radius:       f32,
	half_height:  f32,
}

CSG_Faker_Binary_Ext_V5 :: struct #packed {
	mesh_local_id:       engine.Local_ID,
	cut_material_guid:   engine.Asset_GUID,
	wrap_mode_used:      CSG_Mesh_Wrap_Mode,
	_pad:                [3]u8,
	analytic_prim_count: u32,
}

@(private = "file")
_fmesh_f32_finite :: proc(v: f32) -> bool {
	return !math.is_nan(v) && !math.is_inf(v, 0)
}

@(private = "file")
_fmesh_vec3_finite :: proc(v: [3]f32) -> bool {
	return _fmesh_f32_finite(v.x) && _fmesh_f32_finite(v.y) && _fmesh_f32_finite(v.z)
}

@(private = "file")
_fmesh_validate_arch :: proc(arch: ^CSG_Faker_Binary_Archetype) -> bool {
	if arch.magic != CSG_FAKER_BINARY_MAGIC do return false
	if arch.version < CSG_FAKER_BINARY_MIN_VER || arch.version > CSG_FAKER_BINARY_VERSION do return false
	if arch.hull_count > CSG_FAKER_MAX_HULLS do return false
	if arch._reserved_shape > 3 do return false
	if u8(arch.material_preset) > u8(max(CSG_Material_Preset)) do return false
	if !_fmesh_vec3_finite(arch.mesh_scale) || !_fmesh_vec3_finite(arch.mesh_offset) || !_fmesh_vec3_finite(arch.mesh_rot_deg) do return false
	if !_fmesh_f32_finite(arch.margin) || !_fmesh_f32_finite(arch.blast_resistance) do return false
	return true
}

CSG_Faker_Binary_Archetype_V2 :: struct #packed {
	magic:               u32,
	version:             u32,
	mesh_guid:           engine.Asset_GUID,
	material_guid:       engine.Asset_GUID,
	mesh_scale:          [3]f32,
	mesh_offset:         [3]f32,
	mesh_rot_deg:        [3]f32,
	margin:              f32,
	_reserved_shape:     u8,
	material_preset:     CSG_Material_Preset,
	hide_outer_shell:    bool,
	render_cut_interior: bool,
	transfer_dents:      bool,
	split_on_slice:      bool,
	is_dynamic_rb:       bool,
	_pad:                u8,
	hull_count:          u32,
}

CSG_Faker_Binary_Archetype :: struct #packed {
	using v2:            CSG_Faker_Binary_Archetype_V2,
	blast_resistance:    f32,
}

// Reads the binary `.fmesh` header for Void File Explorer preview & inspector.
csg_read_faker_binary_header :: proc(path: string) -> (arch: CSG_Faker_Binary_Archetype, ok: bool) {
	data, err := engine.vfs_read_entire_file(path, context.temp_allocator)
	if err != nil || len(data) < size_of(CSG_Faker_Binary_Archetype) {
		return {}, false
	}
	arch = (cast(^CSG_Faker_Binary_Archetype)raw_data(data))^
	if !_fmesh_validate_arch(&arch) {
		return {}, false
	}
	if arch.blast_resistance <= 0.01 do arch.blast_resistance = 1.0
	return arch, true
}

// Updates the material preset, blast resistance, slice splitting, and dynamic rigidbody flags directly in a `.fmesh` file on disk.
csg_update_faker_binary_settings :: proc(
	path:             string,
	material_preset:  CSG_Material_Preset,
	blast_resistance: f32,
	split_on_slice:   bool,
	is_dynamic_rb:    bool,
) -> bool {
	if !engine.path_is_writable_in_active_project(path) do return false
	data, err := os.read_entire_file(path, context.temp_allocator)
	if err != nil || len(data) < size_of(CSG_Faker_Binary_Archetype) do return false
	arch := (cast(^CSG_Faker_Binary_Archetype)raw_data(data))^
	if !_fmesh_validate_arch(&arch) do return false

	arch.material_preset  = material_preset
	arch.blast_resistance = clamp(blast_resistance, 0.1, 25.0)
	arch.split_on_slice   = split_on_slice
	arch.is_dynamic_rb    = is_dynamic_rb

	tail := data[size_of(CSG_Faker_Binary_Archetype):]
	out_buf := make([dynamic]u8, 0, size_of(CSG_Faker_Binary_Archetype) + len(tail), context.temp_allocator)
	hdr_bytes := ([^]u8)(&arch)[:size_of(CSG_Faker_Binary_Archetype)]
	append(&out_buf, ..hdr_bytes)
	append(&out_buf, ..tail)
	return engine.os_write_file_atomic(path, out_buf[:])
}

// Saves a `CSGVolume` Faker CSG (including its inner Mesh Instance transform and its CSG convex hulls)
// as a compact raw binary `.fmesh` file (zero JSON!).
csg_save_faker_mesh_binary :: proc(vol: ^CSGVolume, path: string = "assets/meshes/faker_object.fmesh") -> bool {
	if vol == nil || (vol.kind != .Faker_Mesh) do return false
	if !engine.path_is_writable_in_active_project(path) do return false
	if dir := filepath.dir(path); dir != "" && dir != "." {
		_ = os.make_directory_all(dir)
	}

	if (.Compiled not_in vol.runtime_flags) {
		csg_volume_rebuild(vol)
	}
	if len(vol.runtime_hulls) == 0 && len(vol.brushes) > 0 {
		_ = csg_volume_bake_changes(vol)
	}
	hull_n := min(u32(len(vol.runtime_hulls)), CSG_FAKER_MAX_HULLS)

	fk := csg_faker(vol)
	arch := CSG_Faker_Binary_Archetype{
		v2 = CSG_Faker_Binary_Archetype_V2{
			magic               = CSG_FAKER_BINARY_MAGIC,
			version             = CSG_FAKER_BINARY_VERSION,
			mesh_guid           = fk.mesh_guid if fk != nil else {},
			material_guid       = fk.material_guid if fk != nil else {},
			mesh_scale          = fk.mesh_scale if fk != nil else {1, 1, 1},
			mesh_offset         = fk.mesh_offset if fk != nil else {},
			mesh_rot_deg        = fk.mesh_rot_deg if fk != nil else {},
			margin              = fk.margin if fk != nil else 0.04,
			_reserved_shape     = 0,
			material_preset     = vol.material_preset,
			hide_outer_shell    = (.Faker_Hide_Outer_Shell in vol.flags),
			render_cut_interior = (.Faker_Render_Cut_Interior in vol.flags),
			transfer_dents      = (.Faker_Transfer_Dents in vol.flags),
			split_on_slice      = (.Faker_Split_On_Slice in vol.flags),
			is_dynamic_rb       = (.Dynamic_Rigidbody in vol.flags),
			hull_count          = hull_n,
		},
		blast_resistance = vol.blast_resistance if vol.blast_resistance > 0.05 else 1.0,
	}

	ap_n := min(u32(len(vol.analytic_prims)), CSG_FAKER_MAX_ANALYTIC)
	ext_v5 := CSG_Faker_Binary_Ext_V5{
		mesh_local_id       = fk.mesh_local_id if fk != nil else 0,
		cut_material_guid   = vol.faker_cut_material_guid,
		wrap_mode_used      = vol.wrap_mode_used,
		analytic_prim_count = ap_n,
	}

	buf := make([dynamic]u8, 0, size_of(CSG_Faker_Binary_Archetype) + size_of(CSG_Faker_Binary_Ext_V5) + int(ap_n) * size_of(CSG_Analytic_Prim_Wire) + int(hull_n) * 128, context.temp_allocator)
	hdr_bytes := ([^]u8)(&arch)[:size_of(CSG_Faker_Binary_Archetype)]
	append(&buf, ..hdr_bytes)
	ext_bytes := ([^]u8)(&ext_v5)[:size_of(CSG_Faker_Binary_Ext_V5)]
	append(&buf, ..ext_bytes)
	for ai in 0 ..< int(ap_n) {
		ap := vol.analytic_prims[ai]
		apw := CSG_Analytic_Prim_Wire{
			kind         = ap.kind,
			local_pos    = ap.local_pos,
			local_rot    = ap.local_rot,
			half_extents = ap.half_extents,
			radius       = ap.radius,
			half_height  = ap.half_height,
		}
		apb := ([^]u8)(&apw)[:size_of(CSG_Analytic_Prim_Wire)]
		append(&buf, ..apb)
	}

	for hi in 0 ..< int(hull_n) {
		h := vol.runtime_hulls[hi]
		p_count := u32(min(len(h.planes), 256))
		pc_bytes := ([^]u8)(&p_count)[:size_of(u32)]
		append(&buf, ..pc_bytes)
		for pi in 0 ..< int(p_count) {
			p := h.planes[pi]
			pw := CSG_Plane_Wire{
				normal        = p.normal,
				dist          = p.dist,
				mat_slot      = p.mat_slot,
				uv_lock_brush = 1 if p.uv_lock_brush else 0,
				color         = p.color,
				uv_scale      = p.uv_scale,
				uv_offset     = p.uv_offset,
				uv_rot_deg    = p.uv_rot_deg,
			}
			pb := ([^]u8)(&pw)[:size_of(CSG_Plane_Wire)]
			append(&buf, ..pb)
		}
	}

	return engine.os_write_file_atomic(path, buf[:])
}

// Spawns a Faker CSG directly from a binary `.fmesh` file with ZERO JSON parsing!
csg_spawn_faker_mesh_from_binary :: proc(
	world_pos: [3]f32 = {0, 1.6, 0},
	path:      string = "assets/meshes/faker_object.fmesh",
) -> engine.Transform_Handle {
	data, err := engine.vfs_read_entire_file(path, context.temp_allocator)
	if err != nil || len(data) < size_of(CSG_Faker_Binary_Archetype) {
		return {}
	}
	arch := (cast(^CSG_Faker_Binary_Archetype)raw_data(data))^
	if !_fmesh_validate_arch(&arch) {
		return {}
	}
	hdr_offset := size_of(CSG_Faker_Binary_Archetype)
	has_ext_v5 := arch.version >= 5
	ext_v5: CSG_Faker_Binary_Ext_V5
	ap_start := hdr_offset
	if has_ext_v5 {
		if len(data) < hdr_offset + size_of(CSG_Faker_Binary_Ext_V5) do return {}
		mem.copy(&ext_v5, &data[hdr_offset], size_of(CSG_Faker_Binary_Ext_V5))
		hdr_offset += size_of(CSG_Faker_Binary_Ext_V5)
		if u8(ext_v5.wrap_mode_used) > u8(max(CSG_Mesh_Wrap_Mode)) do return {}
		if ext_v5.analytic_prim_count > CSG_FAKER_MAX_ANALYTIC do return {}
		ap_bytes := u64(ext_v5.analytic_prim_count) * u64(size_of(CSG_Analytic_Prim_Wire))
		if ap_bytes > u64(len(data) - hdr_offset) do return {}
		ap_start = hdr_offset
		hdr_offset += int(ap_bytes)
	}
	// Reject OOM-bomb hull counts before allocating or mutating the world.
	min_hull_bytes := u64(size_of(u32) + size_of(CSG_Plane_Wire))
	if u64(arch.hull_count) * min_hull_bytes > u64(len(data) - hdr_offset) {
		return {}
	}

	w := engine.ctx_world()
	scene := engine.sm_scene_get_active()
	if w == nil || scene == nil do return {}

	root_h := engine.Transform_Handle(scene.root.handle)
	h := engine.transform_new("FakerCSG_Instance", root_h)
	engine.transform_ensure_unique_name(h)
	if t := engine.pool_get(&w.transforms, engine.Handle(h)); t != nil {
		t.position = world_pos
	}

	_, ptr := engine.transform_add_comp(h, .CSGVolume)
	vol := cast(^CSGVolume)ptr
	if vol == nil do return {}
	reset_CSGVolume(vol)

	vol.enabled = true
	vol.kind    = .Faker_Mesh
	fk := csg_ensure_faker(vol)
	fk.mesh_guid     = arch.mesh_guid
	fk.material_guid = arch.material_guid
	if has_ext_v5 {
		fk.mesh_local_id            = ext_v5.mesh_local_id
		vol.faker_cut_material_guid = ext_v5.cut_material_guid
		vol.wrap_mode_used          = ext_v5.wrap_mode_used
		if ext_v5.analytic_prim_count > 0 {
			alloc_ap := runtime.default_allocator()
			vol.analytic_prims = make([dynamic]CSG_Analytic_Prim, 0, int(ext_v5.analytic_prim_count), alloc_ap)
			ap_off := ap_start
			for _ in 0 ..< ext_v5.analytic_prim_count {
				apw: CSG_Analytic_Prim_Wire
				mem.copy(&apw, &data[ap_off], size_of(CSG_Analytic_Prim_Wire))
				ap_off += size_of(CSG_Analytic_Prim_Wire)
				if u8(apw.kind) > u8(max(CSG_Analytic_Prim_Kind)) do continue
				if !_fmesh_vec3_finite(apw.local_pos) || !_fmesh_vec3_finite(apw.half_extents) ||
				   !_fmesh_f32_finite(apw.local_rot.x) || !_fmesh_f32_finite(apw.local_rot.y) ||
				   !_fmesh_f32_finite(apw.local_rot.z) || !_fmesh_f32_finite(apw.local_rot.w) ||
				   !_fmesh_f32_finite(apw.radius) || !_fmesh_f32_finite(apw.half_height) {
					continue
				}
				append(&vol.analytic_prims, CSG_Analytic_Prim{
					kind         = apw.kind,
					local_pos    = apw.local_pos,
					local_rot    = apw.local_rot,
					half_extents = apw.half_extents,
					radius       = apw.radius,
					half_height  = apw.half_height,
				})
			}
		}
	}
	fk.mesh_scale   = arch.mesh_scale
	fk.mesh_offset  = arch.mesh_offset
	fk.mesh_rot_deg = arch.mesh_rot_deg
	fk.margin       = clamp(arch.margin, 0.005, 0.50)
	vol.material_preset           = arch.material_preset
	vol.blast_resistance          = arch.blast_resistance if arch.blast_resistance > 0.05 else 1.0
	csg_set_flag(vol, .Faker_Hide_Outer_Shell, arch.hide_outer_shell)
	csg_set_flag(vol, .Faker_Render_Cut_Interior, arch.render_cut_interior)
	csg_set_flag(vol, .Faker_Transfer_Dents, arch.transfer_dents)
	csg_set_flag(vol, .Faker_Split_On_Slice, arch.split_on_slice)
	csg_set_flag(vol, .Dynamic_Rigidbody, arch.is_dynamic_rb)
	vol.flags += {.Spawn_Debris}

	// Restore binary CSG convex hulls if present in the `.fmesh` file
	if arch.hull_count > 0 {
		offset := hdr_offset
		alloc := runtime.default_allocator()
		vol.runtime_hulls = make([dynamic]CSG_Convex, 0, int(arch.hull_count), alloc)
		for _ in 0 ..< arch.hull_count {
			if offset + size_of(u32) > len(data) do break
			p_count: u32
			mem.copy(&p_count, &data[offset], size_of(u32))
			offset += size_of(u32)
			if p_count == 0 || p_count > 256 || u64(p_count) * u64(size_of(CSG_Plane_Wire)) > u64(len(data) - offset) do break
			hull_end := offset + int(p_count) * size_of(CSG_Plane_Wire)
			ch := CSG_Convex{
				planes = make([dynamic]CSG_Plane, 0, int(p_count), alloc),
			}
			hull_ok := true
			for _ in 0 ..< int(p_count) {
				pw: CSG_Plane_Wire
				mem.copy(&pw, &data[offset], size_of(CSG_Plane_Wire))
				offset += size_of(CSG_Plane_Wire)
				if !_fmesh_vec3_finite(pw.normal) || !_fmesh_f32_finite(pw.dist) ||
				   !_fmesh_f32_finite(pw.uv_scale) || !_fmesh_f32_finite(pw.uv_offset.x) ||
				   !_fmesh_f32_finite(pw.uv_offset.y) || !_fmesh_f32_finite(pw.uv_rot_deg) {
					hull_ok = false
					break
				}
				append(&ch.planes, CSG_Plane{
					normal        = pw.normal,
					dist          = pw.dist,
					mat_slot      = pw.mat_slot,
					uv_scale      = pw.uv_scale,
					uv_offset     = pw.uv_offset,
					uv_rot_deg    = pw.uv_rot_deg,
					uv_lock_brush = pw.uv_lock_brush != 0,
					color         = pw.color,
				})
			}
			offset = hull_end
			if hull_ok && convex_rebuild_bounds_and_prune(&ch, prune_redundant = false) {
				append(&vol.runtime_hulls, ch)
			} else {
				convex_destroy(&ch)
			}
		}
	}

	csg_update_faker_mesh_envelope(vol)
	scene.dirty = true
	return h
}
