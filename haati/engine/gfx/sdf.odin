// 2-Cascade GPU 3D World Signed Distance Field + 3D Surface Radiance Cache (`64x64x64` D3 textures).
//   - Near Cascade (slot 10 SDF / rad_near): 0.5m voxels (32m cubic 360° coverage around camera)
//   - Far Cascade  (slot 11 SDF / rad_far):  2.0m voxels (128m cubic 360° coverage)
// Supports analytical static Mesh OBBs + CSG convex half-space hulls with linear albedo,
// direct sun visibility, and HDR emission baked by compute shaders independently of frustum culling.
package gfx

import "base:runtime"
import sdl "vendor:sdl3"

WORLD_SDF_DIM        :: 96
WORLD_SDF_MAX_OBBS   :: 1024
WORLD_SDF_MAX_HULLS  :: 2048
WORLD_SDF_MAX_PLANES :: 32768
WORLD_SDF_MAX_CUTS   :: 256
WORLD_SDF_NEAR_SLOT  :: 14
WORLD_SDF_FAR_SLOT   :: 15
LUMEN_MAX_EMITTERS   :: 32

SDF_OBB :: struct {
	center_pad:   [4]f32, // xyz = world center, w = shape_kind (0 = oriented box, 1 = ellipsoid/sphere)
	axis_x_hx:    [4]f32, // xyz = unit local X, w = half-extent X
	axis_y_hy:    [4]f32, // xyz = unit local Y, w = half-extent Y
	axis_z_hz:    [4]f32, // xyz = unit local Z, w = half-extent Z
	albedo_rough: [4]f32, // rgb = linear albedo, w = roughness
	emissive_pow: [4]f32, // rgb = linear HDR emission, w = emissive flag / radius hint
}

SDF_Hull :: struct {
	aabb_min_first: [4]f32, // xyz = world AABB min, w = f32(first_plane)
	aabb_max_count: [4]f32, // xyz = world AABB max, w = f32(plane_count)
	albedo_rough:   [4]f32, // rgb = linear albedo, w = roughness
	emissive_pow:   [4]f32, // rgb = linear HDR emission, w = emissive flag / radius hint
}

SDF_Plane :: [4]f32 // (nx, ny, nz, d) where dot(n, x) + d <= 0 is inside
SDF_Cut_Sphere :: [4]f32 // (cx, cy, cz, radius) negative-carve sphere in world space

Lumen_Emitter :: struct {
	pos_radius: [4]f32, // xyz = world pos, w = max influence range (m)
	rad_kind:   [4]f32, // rgb = linear HDR emission/light color * power, w = physical source radius (m)
}

World_SDF_Uniform_Data :: struct {
	sdf_info:             [4]f32, // x = enabled (>0.5), y = dfao_intensity, z = near_inv_extent, w = far_inv_extent
	sdf_near_origin_step: [4]f32, // xyz = near min origin, w = near voxel size
	sdf_far_origin_step:  [4]f32, // xyz = far min origin,  w = far voxel size
}

@(private = "file")
_SDF_Bake_UBO :: struct {
	origin_step: [4]f32, // xyz = min world origin, w = voxel size (m)
	counts:      [4]u32, // x = dim (64), y = obb_count, z = hull_count, w = plane_count
	sun_dir_int: [4]f32, // xyz = unit dir TOWARD sun, w = has_sun (>0.5)
	sun_col_amb: [4]f32, // rgb = linear sun color * intensity, w = ambient floor
	sky_col_pad: [4]f32, // rgb = linear sky tint, w = f32(cut_count)
}

@(private = "file") _SDF_OBB_BYTES   :: u32(WORLD_SDF_MAX_OBBS * size_of(SDF_OBB))
@(private = "file") _SDF_HULL_BYTES  :: u32(WORLD_SDF_MAX_HULLS * size_of(SDF_Hull))
@(private = "file") _SDF_PLANE_BYTES :: u32(WORLD_SDF_MAX_PLANES * size_of(SDF_Plane))
@(private = "file") _SDF_CUT_BYTES   :: u32(WORLD_SDF_MAX_CUTS * size_of(SDF_Cut_Sphere))

@(private)
_sdf_gpu: struct {
	pipe:             ^sdl.GPUComputePipeline,
	tex_near:         ^sdl.GPUTexture,
	tex_far:          ^sdl.GPUTexture,
	fallback_tex:     ^sdl.GPUTexture, // 1x1x1 +100m D3 fallback so sampler3D slots 10/11 are always valid
	rad_near:          ^sdl.GPUTexture,
	rad_far:           ^sdl.GPUTexture,
	rad_fallback_tex:  ^sdl.GPUTexture,
	norm_near:         ^sdl.GPUTexture,
	norm_far:          ^sdl.GPUTexture,
	norm_fallback_tex: ^sdl.GPUTexture,
	obb_buf:           ^sdl.GPUBuffer,
	hull_buf:         ^sdl.GPUBuffer,
	plane_buf:        ^sdl.GPUBuffer,
	cut_buf:          ^sdl.GPUBuffer,
	transfer:         ^sdl.GPUTransferBuffer,
	fallback_1x1_cleared: bool,
	fallback_cleared:     bool,
	has_baked:        [2]bool,
	uploaded_gen:     u64,
	uploaded_counts:  [4]int,
	uniform_data:     World_SDF_Uniform_Data,
}

sdf_reset_gpu_state :: proc() {
	_sdf_gpu.uploaded_gen    = 0
	_sdf_gpu.uploaded_counts = {}
	_sdf_gpu.has_baked       = {}
}

@(private)
_sdf_init_fallbacks :: proc() -> bool {
	if _gfx.device == nil do return false
	if _sdf_gpu.fallback_tex == nil {
		_sdf_gpu.fallback_tex = sdl.CreateGPUTexture(_gfx.device, sdl.GPUTextureCreateInfo{
			type                 = .D3,
			format               = .R16_FLOAT,
			usage                = {.SAMPLER, .COMPUTE_STORAGE_WRITE},
			width                = 1,
			height               = 1,
			layer_count_or_depth = 1,
			num_levels           = 1,
		})
	}
	if _sdf_gpu.rad_fallback_tex == nil {
		_sdf_gpu.rad_fallback_tex = sdl.CreateGPUTexture(_gfx.device, sdl.GPUTextureCreateInfo{
			type                 = .D3,
			format               = .R16G16B16A16_FLOAT,
			usage                = {.SAMPLER, .COMPUTE_STORAGE_WRITE},
			width                = 1,
			height               = 1,
			layer_count_or_depth = 1,
			num_levels           = 1,
		})
	}
	if _sdf_gpu.norm_fallback_tex == nil {
		_sdf_gpu.norm_fallback_tex = sdl.CreateGPUTexture(_gfx.device, sdl.GPUTextureCreateInfo{
			type                 = .D3,
			format               = .R8G8B8A8_UNORM,
			usage                = {.SAMPLER, .COMPUTE_STORAGE_WRITE},
			width                = 1,
			height               = 1,
			layer_count_or_depth = 1,
			num_levels           = 1,
		})
	}
	return _sdf_gpu.fallback_tex != nil && _sdf_gpu.rad_fallback_tex != nil && _sdf_gpu.norm_fallback_tex != nil
}

@(private)
_sdf_clear_1x1_fallbacks :: proc(cmd: ^sdl.GPUCommandBuffer) {
	if _sdf_gpu.fallback_1x1_cleared || cmd == nil || _gfx.device == nil do return
	if !_sdf_init_fallbacks() do return
	// Zero/transition the three 1x1x1 D3 fallback textures once via CopyPass (no compute shader needed).
	tb := sdl.CreateGPUTransferBuffer(_gfx.device, {usage = .UPLOAD, size = 16})
	if tb == nil do return
	defer sdl.ReleaseGPUTransferBuffer(_gfx.device, tb)
	mapped := sdl.MapGPUTransferBuffer(_gfx.device, tb, false)
	if mapped == nil do return
	// [0..8): zero R16G16B16A16_FLOAT (8-byte aligned), [8..10): R16_FLOAT +100.0 (2-byte aligned),
	// [12..16): R8G8B8A8_UNORM fallback normal (4-byte aligned per Vulkan bufferOffset spec).
	bytes := (cast(^[16]u8)mapped)
	bytes^ = {}
	bytes[8]  = 0x40
	bytes[9]  = 0x56
	bytes[12] = 128
	bytes[13] = 255
	bytes[14] = 128
	bytes[15] = 255
	sdl.UnmapGPUTransferBuffer(_gfx.device, tb)

	cp := sdl.BeginGPUCopyPass(cmd)
	if cp == nil do return
	sdl.UploadToGPUTexture(cp, {transfer_buffer = tb, offset = 8,  pixels_per_row = 1, rows_per_layer = 1}, {texture = _sdf_gpu.fallback_tex, w = 1, h = 1, d = 1}, false)
	sdl.UploadToGPUTexture(cp, {transfer_buffer = tb, offset = 0,  pixels_per_row = 1, rows_per_layer = 1}, {texture = _sdf_gpu.rad_fallback_tex, w = 1, h = 1, d = 1}, false)
	sdl.UploadToGPUTexture(cp, {transfer_buffer = tb, offset = 12, pixels_per_row = 1, rows_per_layer = 1}, {texture = _sdf_gpu.norm_fallback_tex, w = 1, h = 1, d = 1}, false)
	sdl.EndGPUCopyPass(cp)
	_sdf_gpu.fallback_1x1_cleared = true
}

@(private = "file")
_sdf_release_cascade_resources :: proc() {
	if _gfx.device != nil {
		if _sdf_gpu.pipe      != nil do sdl.ReleaseGPUComputePipeline(_gfx.device, _sdf_gpu.pipe)
		if _sdf_gpu.tex_near  != nil do sdl.ReleaseGPUTexture(_gfx.device, _sdf_gpu.tex_near)
		if _sdf_gpu.tex_far   != nil do sdl.ReleaseGPUTexture(_gfx.device, _sdf_gpu.tex_far)
		if _sdf_gpu.rad_near  != nil do sdl.ReleaseGPUTexture(_gfx.device, _sdf_gpu.rad_near)
		if _sdf_gpu.rad_far   != nil do sdl.ReleaseGPUTexture(_gfx.device, _sdf_gpu.rad_far)
		if _sdf_gpu.norm_near != nil do sdl.ReleaseGPUTexture(_gfx.device, _sdf_gpu.norm_near)
		if _sdf_gpu.norm_far  != nil do sdl.ReleaseGPUTexture(_gfx.device, _sdf_gpu.norm_far)
		if _sdf_gpu.obb_buf   != nil do sdl.ReleaseGPUBuffer(_gfx.device, _sdf_gpu.obb_buf)
		if _sdf_gpu.hull_buf  != nil do sdl.ReleaseGPUBuffer(_gfx.device, _sdf_gpu.hull_buf)
		if _sdf_gpu.plane_buf != nil do sdl.ReleaseGPUBuffer(_gfx.device, _sdf_gpu.plane_buf)
		if _sdf_gpu.cut_buf   != nil do sdl.ReleaseGPUBuffer(_gfx.device, _sdf_gpu.cut_buf)
		if _sdf_gpu.transfer  != nil do sdl.ReleaseGPUTransferBuffer(_gfx.device, _sdf_gpu.transfer)
	}
	_sdf_gpu.pipe = nil
	_sdf_gpu.tex_near = nil
	_sdf_gpu.tex_far = nil
	_sdf_gpu.rad_near = nil
	_sdf_gpu.rad_far = nil
	_sdf_gpu.norm_near = nil
	_sdf_gpu.norm_far = nil
	_sdf_gpu.obb_buf = nil
	_sdf_gpu.hull_buf = nil
	_sdf_gpu.plane_buf = nil
	_sdf_gpu.cut_buf = nil
	_sdf_gpu.transfer = nil
	_sdf_gpu.has_baked = {}
	_sdf_gpu.uploaded_gen = 0
}

@(private)
_sdf_ensure_init :: proc() -> bool {
	if _sdf_gpu.pipe != nil && _sdf_gpu.tex_near != nil && _sdf_gpu.transfer != nil do return true
	return _sdf_init()
}

@(private)
_sdf_init :: proc() -> bool {
	if _gfx.device == nil do return false
	if !_sdf_init_fallbacks() do return false
	if !sdl.GPUTextureSupportsFormat(_gfx.device, .R16_FLOAT, .D3, {.SAMPLER, .COMPUTE_STORAGE_WRITE}) ||
	   !sdl.GPUTextureSupportsFormat(_gfx.device, .R16G16B16A16_FLOAT, .D3, {.SAMPLER, .COMPUTE_STORAGE_WRITE}) ||
	   !sdl.GPUTextureSupportsFormat(_gfx.device, .R8G8B8A8_UNORM, .D3, {.SAMPLER, .COMPUTE_STORAGE_WRITE}) {
		return false
	}

	_sdf_gpu.pipe = _create_compute_pipeline(
		_SDF_BAKE_COMP_SPV, _SDF_BAKE_COMP_MSL,
		num_ro_buffers = 4, num_rw_textures = 3, num_uniform_buffers = 1,
		threadcount_x = 4, threadcount_y = 4, threadcount_z = 4,
	)
	if _sdf_gpu.pipe == nil {
		_sdf_release_cascade_resources()
		return false
	}

	vol_info := sdl.GPUTextureCreateInfo{
		type                 = .D3,
		format               = .R16_FLOAT,
		usage                = {.SAMPLER, .COMPUTE_STORAGE_WRITE},
		width                = WORLD_SDF_DIM,
		height               = WORLD_SDF_DIM,
		layer_count_or_depth = WORLD_SDF_DIM,
		num_levels           = 1,
	}
	rad_info := sdl.GPUTextureCreateInfo{
		type                 = .D3,
		format               = .R16G16B16A16_FLOAT,
		usage                = {.SAMPLER, .COMPUTE_STORAGE_WRITE},
		width                = WORLD_SDF_DIM,
		height               = WORLD_SDF_DIM,
		layer_count_or_depth = WORLD_SDF_DIM,
		num_levels           = 1,
	}
	_sdf_gpu.tex_near = sdl.CreateGPUTexture(_gfx.device, vol_info)
	_sdf_gpu.tex_far  = sdl.CreateGPUTexture(_gfx.device, vol_info)
	_sdf_gpu.rad_near = sdl.CreateGPUTexture(_gfx.device, rad_info)
	_sdf_gpu.rad_far  = sdl.CreateGPUTexture(_gfx.device, rad_info)
	norm_info := sdl.GPUTextureCreateInfo{
		type                 = .D3,
		format               = .R8G8B8A8_UNORM,
		usage                = {.SAMPLER, .COMPUTE_STORAGE_WRITE},
		width                = WORLD_SDF_DIM,
		height               = WORLD_SDF_DIM,
		layer_count_or_depth = WORLD_SDF_DIM,
		num_levels           = 1,
	}
	_sdf_gpu.norm_near = sdl.CreateGPUTexture(_gfx.device, norm_info)
	_sdf_gpu.norm_far  = sdl.CreateGPUTexture(_gfx.device, norm_info)
	_sdf_gpu.obb_buf   = sdl.CreateGPUBuffer(_gfx.device, {usage = {.COMPUTE_STORAGE_READ}, size = _SDF_OBB_BYTES})
	_sdf_gpu.hull_buf  = sdl.CreateGPUBuffer(_gfx.device, {usage = {.COMPUTE_STORAGE_READ}, size = _SDF_HULL_BYTES})
	_sdf_gpu.plane_buf = sdl.CreateGPUBuffer(_gfx.device, {usage = {.COMPUTE_STORAGE_READ}, size = _SDF_PLANE_BYTES})
	_sdf_gpu.cut_buf   = sdl.CreateGPUBuffer(_gfx.device, {usage = {.COMPUTE_STORAGE_READ}, size = _SDF_CUT_BYTES})
	_sdf_gpu.transfer  = sdl.CreateGPUTransferBuffer(_gfx.device, {
		usage = .UPLOAD,
		size  = _SDF_OBB_BYTES + _SDF_HULL_BYTES + _SDF_PLANE_BYTES + _SDF_CUT_BYTES,
	})
	if _sdf_gpu.tex_near == nil || _sdf_gpu.tex_far == nil || _sdf_gpu.fallback_tex == nil ||
	   _sdf_gpu.rad_near == nil || _sdf_gpu.rad_far == nil || _sdf_gpu.rad_fallback_tex == nil ||
	   _sdf_gpu.norm_near == nil || _sdf_gpu.norm_far == nil || _sdf_gpu.norm_fallback_tex == nil ||
	   _sdf_gpu.obb_buf == nil || _sdf_gpu.hull_buf == nil || _sdf_gpu.plane_buf == nil || _sdf_gpu.cut_buf == nil || _sdf_gpu.transfer == nil {
		_sdf_release_cascade_resources()
		return false
	}
	return true
}

@(private)
_sdf_shutdown :: proc() {
	if _gfx.device != nil {
		if _sdf_gpu.pipe              != nil do sdl.ReleaseGPUComputePipeline(_gfx.device, _sdf_gpu.pipe)
		if _sdf_gpu.tex_near          != nil do sdl.ReleaseGPUTexture(_gfx.device, _sdf_gpu.tex_near)
		if _sdf_gpu.tex_far           != nil do sdl.ReleaseGPUTexture(_gfx.device, _sdf_gpu.tex_far)
		if _sdf_gpu.fallback_tex      != nil do sdl.ReleaseGPUTexture(_gfx.device, _sdf_gpu.fallback_tex)
		if _sdf_gpu.rad_near          != nil do sdl.ReleaseGPUTexture(_gfx.device, _sdf_gpu.rad_near)
		if _sdf_gpu.rad_far           != nil do sdl.ReleaseGPUTexture(_gfx.device, _sdf_gpu.rad_far)
		if _sdf_gpu.rad_fallback_tex  != nil do sdl.ReleaseGPUTexture(_gfx.device, _sdf_gpu.rad_fallback_tex)
		if _sdf_gpu.norm_near         != nil do sdl.ReleaseGPUTexture(_gfx.device, _sdf_gpu.norm_near)
		if _sdf_gpu.norm_far          != nil do sdl.ReleaseGPUTexture(_gfx.device, _sdf_gpu.norm_far)
		if _sdf_gpu.norm_fallback_tex != nil do sdl.ReleaseGPUTexture(_gfx.device, _sdf_gpu.norm_fallback_tex)
		if _sdf_gpu.obb_buf           != nil do sdl.ReleaseGPUBuffer(_gfx.device, _sdf_gpu.obb_buf)
		if _sdf_gpu.hull_buf          != nil do sdl.ReleaseGPUBuffer(_gfx.device, _sdf_gpu.hull_buf)
		if _sdf_gpu.plane_buf         != nil do sdl.ReleaseGPUBuffer(_gfx.device, _sdf_gpu.plane_buf)
		if _sdf_gpu.cut_buf           != nil do sdl.ReleaseGPUBuffer(_gfx.device, _sdf_gpu.cut_buf)
		if _sdf_gpu.transfer          != nil do sdl.ReleaseGPUTransferBuffer(_gfx.device, _sdf_gpu.transfer)
	}
	_sdf_gpu = {}
}

@(private)
_sdf_ensure_fallback_initialized :: proc(cmd: ^sdl.GPUCommandBuffer) {
	if _sdf_gpu.fallback_cleared || cmd == nil do return
	if !_sdf_ensure_init() do return
	inputs := [4]^sdl.GPUBuffer{_sdf_gpu.obb_buf, _sdf_gpu.hull_buf, _sdf_gpu.plane_buf, _sdf_gpu.cut_buf}
	all_ok := true
	for tex in ([3]struct {s: ^sdl.GPUTexture, r: ^sdl.GPUTexture, n: ^sdl.GPUTexture, d: u32}{
		{_sdf_gpu.fallback_tex, _sdf_gpu.rad_fallback_tex, _sdf_gpu.norm_fallback_tex, 1},
		{_sdf_gpu.tex_near, _sdf_gpu.rad_near, _sdf_gpu.norm_near, WORLD_SDF_DIM},
		{_sdf_gpu.tex_far, _sdf_gpu.rad_far, _sdf_gpu.norm_far, WORLD_SDF_DIM},
	}) {
		if tex.s == nil || tex.r == nil || tex.n == nil {
			all_ok = false
			continue
		}
		out_rw := [3]sdl.GPUStorageTextureReadWriteBinding{
			{texture = tex.s, layer = 0, mip_level = 0, cycle = false},
			{texture = tex.r, layer = 0, mip_level = 0, cycle = false},
			{texture = tex.n, layer = 0, mip_level = 0, cycle = false},
		}
		cpass := sdl.BeginGPUComputePass(cmd, &out_rw[0], 3, nil, 0)
		if cpass == nil {
			all_ok = false
			continue
		}
		sdl.BindGPUComputePipeline(cpass, _sdf_gpu.pipe)
		sdl.BindGPUComputeStorageBuffers(cpass, 0, raw_data(inputs[:]), 4)
		ubo := _SDF_Bake_UBO{origin_step = {0, 0, 0, 100.0}, counts = {tex.d, 0, 0, 0}}
		sdl.PushGPUComputeUniformData(cmd, 0, &ubo, size_of(ubo))
		groups := max(tex.d / 4, 1)
		sdl.DispatchGPUCompute(cpass, groups, groups, groups)
		sdl.EndGPUComputePass(cpass)
	}
	if all_ok {
		_sdf_gpu.fallback_cleared = true
	}
}

set_world_sdf_uniforms :: proc(data: ^World_SDF_Uniform_Data) {
	if data == nil {
		_sdf_gpu.uniform_data = {}
		return
	}
	_sdf_gpu.uniform_data = data^
}

@(private)
_sdf_upload_primitives :: proc(
	obbs:   []SDF_OBB,
	hulls:  []SDF_Hull,
	planes: []SDF_Plane,
	cuts:   []SDF_Cut_Sphere = nil,
) -> (n_obb, n_hull, n_plane, n_cut: int, ok: bool) {
	n_obb   = min(len(obbs), WORLD_SDF_MAX_OBBS)
	n_hull  = min(len(hulls), WORLD_SDF_MAX_HULLS)
	n_plane = min(len(planes), WORLD_SDF_MAX_PLANES)
	n_cut   = min(len(cuts), WORLD_SDF_MAX_CUTS)

	if n_obb > 0 || n_hull > 0 || n_plane > 0 || n_cut > 0 {
		mapped := cast([^]u8)sdl.MapGPUTransferBuffer(_gfx.device, _sdf_gpu.transfer, true)
		if mapped == nil do return 0, 0, 0, 0, false
		off := 0
		if n_obb > 0 {
			sz := n_obb * size_of(SDF_OBB)
			runtime.mem_copy_non_overlapping(&mapped[off], raw_data(obbs), sz)
		}
		off += int(_SDF_OBB_BYTES)
		if n_hull > 0 {
			sz := n_hull * size_of(SDF_Hull)
			runtime.mem_copy_non_overlapping(&mapped[off], raw_data(hulls), sz)
		}
		off += int(_SDF_HULL_BYTES)
		if n_plane > 0 {
			sz := n_plane * size_of(SDF_Plane)
			runtime.mem_copy_non_overlapping(&mapped[off], raw_data(planes), sz)
		}
		off += int(_SDF_PLANE_BYTES)
		if n_cut > 0 {
			sz := n_cut * size_of(SDF_Cut_Sphere)
			runtime.mem_copy_non_overlapping(&mapped[off], raw_data(cuts), sz)
		}
		sdl.UnmapGPUTransferBuffer(_gfx.device, _sdf_gpu.transfer)

		cp := sdl.BeginGPUCopyPass(_gfx.cmd)
		if cp == nil do return 0, 0, 0, 0, false
		if n_obb > 0 {
			sdl.UploadToGPUBuffer(cp, {transfer_buffer = _sdf_gpu.transfer, offset = 0}, {buffer = _sdf_gpu.obb_buf, size = u32(n_obb * size_of(SDF_OBB))}, false)
		}
		if n_hull > 0 {
			sdl.UploadToGPUBuffer(cp, {transfer_buffer = _sdf_gpu.transfer, offset = _SDF_OBB_BYTES}, {buffer = _sdf_gpu.hull_buf, size = u32(n_hull * size_of(SDF_Hull))}, false)
		}
		if n_plane > 0 {
			sdl.UploadToGPUBuffer(cp, {transfer_buffer = _sdf_gpu.transfer, offset = _SDF_OBB_BYTES + _SDF_HULL_BYTES}, {buffer = _sdf_gpu.plane_buf, size = u32(n_plane * size_of(SDF_Plane))}, false)
		}
		if n_cut > 0 {
			sdl.UploadToGPUBuffer(cp, {transfer_buffer = _sdf_gpu.transfer, offset = _SDF_OBB_BYTES + _SDF_HULL_BYTES + _SDF_PLANE_BYTES}, {buffer = _sdf_gpu.cut_buf, size = u32(n_cut * size_of(SDF_Cut_Sphere))}, false)
		}
		sdl.EndGPUCopyPass(cp)
	}
	return n_obb, n_hull, n_plane, n_cut, true
}

// Bakes one 64x64x64 3D World SDF + Radiance cascade (cascade_idx 0=near, 1=far) via compute pass.
sdf_bake_cascade :: proc(
	cascade_idx: int,
	origin: [3]f32,
	voxel_size: f32,
	obbs: []SDF_OBB,
	hulls: []SDF_Hull,
	planes: []SDF_Plane,
	sun_dir: [3]f32 = {0.42, 0.84, 0.34},
	sun_color: [3]f32 = {1, 1, 1},
	has_sun: bool = false,
	ambient: f32 = 0.25,
	sky_color: [3]f32 = {0.5, 0.65, 0.85},
	cuts: []SDF_Cut_Sphere = nil,
	prim_gen: u64 = 0,
) {
	if _pass.active || _gfx.cmd == nil || _gfx.device == nil do return
	if !_sdf_ensure_init() do return
	if cascade_idx < 0 || cascade_idx > 1 do return
	dst_sdf  := cascade_idx == 0 ? _sdf_gpu.tex_near : _sdf_gpu.tex_far
	dst_rad  := cascade_idx == 0 ? _sdf_gpu.rad_near : _sdf_gpu.rad_far
	dst_norm := cascade_idx == 0 ? _sdf_gpu.norm_near : _sdf_gpu.norm_far
	if dst_sdf == nil || dst_rad == nil || dst_norm == nil do return

	_sdf_ensure_fallback_initialized(_gfx.cmd)

	n_obb, n_hull, n_plane, n_cut: int
	if prim_gen != 0 && _sdf_gpu.uploaded_gen == prim_gen {
		n_obb   = _sdf_gpu.uploaded_counts[0]
		n_hull  = _sdf_gpu.uploaded_counts[1]
		n_plane = _sdf_gpu.uploaded_counts[2]
		n_cut   = _sdf_gpu.uploaded_counts[3]
	} else {
		up_ok: bool
		n_obb, n_hull, n_plane, n_cut, up_ok = _sdf_upload_primitives(obbs, hulls, planes, cuts)
		if !up_ok do return
		_sdf_gpu.uploaded_gen    = prim_gen
		_sdf_gpu.uploaded_counts = {n_obb, n_hull, n_plane, n_cut}
	}

	out_rw := [3]sdl.GPUStorageTextureReadWriteBinding{
		{texture = dst_sdf, layer = 0, mip_level = 0, cycle = true},
		{texture = dst_rad, layer = 0, mip_level = 0, cycle = true},
		{texture = dst_norm, layer = 0, mip_level = 0, cycle = true},
	}
	cpass := sdl.BeginGPUComputePass(_gfx.cmd, &out_rw[0], 3, nil, 0)
	if cpass == nil do return
	sdl.BindGPUComputePipeline(cpass, _sdf_gpu.pipe)
	inputs := [4]^sdl.GPUBuffer{_sdf_gpu.obb_buf, _sdf_gpu.hull_buf, _sdf_gpu.plane_buf, _sdf_gpu.cut_buf}
	sdl.BindGPUComputeStorageBuffers(cpass, 0, raw_data(inputs[:]), 4)
	ubo := _SDF_Bake_UBO{
		origin_step = {origin.x, origin.y, origin.z, max(voxel_size, 0.05)},
		counts      = {WORLD_SDF_DIM, u32(n_obb), u32(n_hull), u32(n_plane)},
		sun_dir_int = {sun_dir.x, sun_dir.y, sun_dir.z, has_sun ? 1.0 : 0.0},
		sun_col_amb = {sun_color.x, sun_color.y, sun_color.z, clamp(ambient, 0.0, 2.0)},
		sky_col_pad = {sky_color.x, sky_color.y, sky_color.z, f32(n_cut)},
	}
	sdl.PushGPUComputeUniformData(_gfx.cmd, 0, &ubo, size_of(ubo))
	groups := u32(WORLD_SDF_DIM / 4)
	sdl.DispatchGPUCompute(cpass, groups, groups, groups)
	sdl.EndGPUComputePass(cpass)
	_sdf_gpu.has_baked[cascade_idx] = true
}

// Internal helper for GI passes in postfx.odin / sdfgi.odin: returns valid 3D SDF,
// Surface Radiance & Normal textures plus current World SDF uniforms.
@(private)
_sdf_gpu_textures_and_uniforms :: proc() -> (
	sdf_near:  ^sdl.GPUTexture,
	sdf_far:   ^sdl.GPUTexture,
	rad_near:  ^sdl.GPUTexture,
	rad_far:   ^sdl.GPUTexture,
	norm_near: ^sdl.GPUTexture,
	norm_far:  ^sdl.GPUTexture,
	u: World_SDF_Uniform_Data,
) {
	sdf_near  = _sdf_gpu.has_baked[0] && _sdf_gpu.tex_near  != nil ? _sdf_gpu.tex_near  : _sdf_gpu.fallback_tex
	sdf_far   = _sdf_gpu.has_baked[1] && _sdf_gpu.tex_far   != nil ? _sdf_gpu.tex_far   : _sdf_gpu.fallback_tex
	rad_near  = _sdf_gpu.has_baked[0] && _sdf_gpu.rad_near  != nil ? _sdf_gpu.rad_near  : _sdf_gpu.rad_fallback_tex
	rad_far   = _sdf_gpu.has_baked[1] && _sdf_gpu.rad_far   != nil ? _sdf_gpu.rad_far   : _sdf_gpu.rad_fallback_tex
	norm_near = _sdf_gpu.has_baked[0] && _sdf_gpu.norm_near != nil ? _sdf_gpu.norm_near : _sdf_gpu.norm_fallback_tex
	norm_far  = _sdf_gpu.has_baked[1] && _sdf_gpu.norm_far  != nil ? _sdf_gpu.norm_far  : _sdf_gpu.norm_fallback_tex
	u = _sdf_gpu.uniform_data
	return
}
