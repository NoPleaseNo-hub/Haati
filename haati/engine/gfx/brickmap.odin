// 3-Level u64 Bitmask Sparse Voxel Brickmap + 6-Face Directional Surface Cache (`brickmap.odin`)
//   - Coverage: 102.4m x 51.2m x 102.4m around camera at sharp 0.20m voxel resolution
//   - Level 0 (Super-Grid): 32x16x32 u64 masks (each bit = 1 brick = 0.80m cube; empty skip = 3.20m)
//   - Level 1 (Brick-Grid): 128x64x128 u16 indices (0 = empty, 1..65535 = 1-based slot into compact pools)
//   - Level 2 (Brick Pool): up to 65,535 bricks, each storing u64 (lo/hi u32) occupancy + 6-face radiance
package gfx

import "base:runtime"
import "core:math"
import sdl "vendor:sdl3"

BRICKMAP_VOXEL_SIZE :: f32(0.20)
BRICKMAP_BRICK_SIZE :: f32(0.80) // 4 * 0.20m
BRICKMAP_SUPER_SIZE :: f32(3.20) // 4 * 0.80m

BRICKMAP_GX :: 128
BRICKMAP_GY :: 64
BRICKMAP_GZ :: 128
BRICKMAP_GRID_COUNT :: BRICKMAP_GX * BRICKMAP_GY * BRICKMAP_GZ // 1,048,576

BRICKMAP_SUPER_X :: 32
BRICKMAP_SUPER_Y :: 16
BRICKMAP_SUPER_Z :: 32
BRICKMAP_SUPER_COUNT :: BRICKMAP_SUPER_X * BRICKMAP_SUPER_Y * BRICKMAP_SUPER_Z // 16,384

BRICKMAP_MAX_BRICKS :: 65535

// std430-matched 48-byte sparse brick geometry + material record.
Brick_Geom :: struct {
	occ_lo:       u32,    // bits 0..31 of 4x4x4 u64 occupancy bitmask (bit = vz*16 + vy*4 + vx)
	occ_hi:       u32,    // bits 32..63
	coord_xy:     u32,    // (bx & 0xFFFF) | ((by & 0xFFFF) << 16)
	coord_z:      u32,    // bz
	albedo_rough: [4]f32, // rgb = linear albedo, w = roughness
	emissive_pad: [4]f32, // rgb = linear HDR emission, w = emissive flag
}

// std430-matched 96-byte 6-face directional surface radiance record (+X, -X, +Y, -Y, +Z, -Z).
Brick_Rad :: struct {
	face_rad: [6][4]f32,
}

Brickmap_Uniform_Data :: struct {
	bm_origin_voxel: [4]f32, // xyz = world min origin snapped to 3.2m, w = 0.20m
	bm_info:         [4]f32, // x = active (>0.5 when brick_count > 0), y = f32(brick_count), z = 1/0.20, w = 0
}

@(private = "file") _BM_SUPER_BYTES :: u32(BRICKMAP_SUPER_COUNT * size_of(u64))
@(private = "file") _BM_GRID_BYTES  :: u32(BRICKMAP_GRID_COUNT * size_of(u16))
@(private = "file") _BM_GEOM_BYTES  :: u32(BRICKMAP_MAX_BRICKS * size_of(Brick_Geom))
@(private = "file") _BM_RAD_BYTES   :: u32(BRICKMAP_MAX_BRICKS * size_of(Brick_Rad))

@(private = "file")
_Brickmap_Shade_UBO :: struct {
	bm_origin_voxel: [4]f32,
	counts:          [4]u32,
	sun_dir_int:     [4]f32,
	sun_col_amb:     [4]f32,
	sky_col_pad:     [4]f32,
	emitters:        [LUMEN_MAX_EMITTERS]Lumen_Emitter,
}

@(private = "file")
_Brickmap_Bounce_UBO :: struct {
	bm_origin_voxel: [4]f32,
	counts:          [4]u32,
	sky_col_pad:     [4]f32,
}

@(private)
_brickmap_gpu: struct {
	shade_pipe:     ^sdl.GPUComputePipeline,
	bounce_pipe:    ^sdl.GPUComputePipeline,
	super_buf:      ^sdl.GPUBuffer,
	grid_buf:       ^sdl.GPUBuffer,
	geom_buf:       ^sdl.GPUBuffer,
	rad_direct_buf: ^sdl.GPUBuffer,
	rad_buf:        ^sdl.GPUBuffer,
	transfer:      ^sdl.GPUTransferBuffer,
	initialized:   bool,
	brick_count:   u32,
	gpu_dirty:     bool,
	shade_dirty:   bool,
	uniform_data:  Brickmap_Uniform_Data,
	sun_dir:       [3]f32,
	sun_col:       [3]f32,
	has_sun:       bool,
	ambient:       f32,
	sky_col:       [3]f32,
	last_hash:     u64,
	has_hash:      bool,
}

brickmap_reset_gpu_state :: proc() {
	_brickmap_gpu.brick_count = 0
	_brickmap_gpu.uniform_data = {}
	_brickmap_gpu.gpu_dirty = true
	_brickmap_gpu.shade_dirty = true
	_brickmap_gpu.has_hash = false
}

brickmap_needs_gpu_upload :: proc() -> bool {
	return _brickmap_gpu.gpu_dirty && _brickmap_gpu.brick_count > 0
}

brickmap_set_lighting :: proc(sun_dir, sun_col: [3]f32, has_sun: bool, ambient: f32, sky_col: [3]f32) {
	if _brickmap_gpu.sun_dir != sun_dir ||
	   _brickmap_gpu.sun_col != sun_col ||
	   _brickmap_gpu.has_sun != has_sun ||
	   abs(_brickmap_gpu.ambient - ambient) > 1e-4 ||
	   _brickmap_gpu.sky_col != sky_col {
		_brickmap_gpu.sun_dir = sun_dir
		_brickmap_gpu.sun_col = sun_col
		_brickmap_gpu.has_sun = has_sun
		_brickmap_gpu.ambient = ambient
		_brickmap_gpu.sky_col = sky_col
		_brickmap_gpu.shade_dirty = true
	}
}

@(private)
_brickmap_ensure_init :: proc() -> bool {
	if _brickmap_gpu.initialized do return true
	return _brickmap_init()
}

@(private)
_brickmap_init :: proc() -> bool {
	if _gfx.device == nil do return false

	formats := sdl.GetGPUShaderFormats(_gfx.device)
	info := sdl.GPUComputePipelineCreateInfo{
		num_readonly_storage_buffers  = 3,
		num_readwrite_storage_buffers = 1,
		num_uniform_buffers           = 1,
		threadcount_x                 = 64,
		threadcount_y                 = 1,
		threadcount_z                 = 1,
	}
	if .MSL in formats {
		info.format     = {.MSL}
		info.entrypoint = "main0"
		info.code       = raw_data(_BRICKMAP_SHADE_MSL)
		info.code_size  = len(_BRICKMAP_SHADE_MSL)
	} else if .SPIRV in formats {
		info.format     = {.SPIRV}
		info.entrypoint = "main"
		info.code       = raw_data(_BRICKMAP_SHADE_SPV)
		info.code_size  = len(_BRICKMAP_SHADE_SPV)
	} else {
		return false
	}

	_brickmap_gpu.shade_pipe = sdl.CreateGPUComputePipeline(_gfx.device, info)

	binfo := sdl.GPUComputePipelineCreateInfo{
		num_readonly_storage_buffers  = 4,
		num_readwrite_storage_buffers = 1,
		num_uniform_buffers           = 1,
		threadcount_x                 = 64,
		threadcount_y                 = 1,
		threadcount_z                 = 1,
	}
	if .MSL in formats {
		binfo.format     = {.MSL}
		binfo.entrypoint = "main0"
		binfo.code       = raw_data(_BRICKMAP_BOUNCE_MSL)
		binfo.code_size  = len(_BRICKMAP_BOUNCE_MSL)
	} else if .SPIRV in formats {
		binfo.format     = {.SPIRV}
		binfo.entrypoint = "main"
		binfo.code       = raw_data(_BRICKMAP_BOUNCE_SPV)
		binfo.code_size  = len(_BRICKMAP_BOUNCE_SPV)
	}
	_brickmap_gpu.bounce_pipe = sdl.CreateGPUComputePipeline(_gfx.device, binfo)

	ro_usage := sdl.GPUBufferUsageFlags{.COMPUTE_STORAGE_READ, .GRAPHICS_STORAGE_READ}
	rw_usage := sdl.GPUBufferUsageFlags{.COMPUTE_STORAGE_READ, .COMPUTE_STORAGE_WRITE, .GRAPHICS_STORAGE_READ}
	_brickmap_gpu.super_buf      = sdl.CreateGPUBuffer(_gfx.device, {usage = ro_usage, size = _BM_SUPER_BYTES})
	_brickmap_gpu.grid_buf       = sdl.CreateGPUBuffer(_gfx.device, {usage = ro_usage, size = _BM_GRID_BYTES})
	_brickmap_gpu.geom_buf       = sdl.CreateGPUBuffer(_gfx.device, {usage = ro_usage, size = _BM_GEOM_BYTES})
	_brickmap_gpu.rad_direct_buf = sdl.CreateGPUBuffer(_gfx.device, {usage = rw_usage, size = _BM_RAD_BYTES})
	_brickmap_gpu.rad_buf        = sdl.CreateGPUBuffer(_gfx.device, {usage = rw_usage, size = _BM_RAD_BYTES})
	_brickmap_gpu.transfer       = sdl.CreateGPUTransferBuffer(_gfx.device, {
		usage = .UPLOAD,
		size  = _BM_SUPER_BYTES + _BM_GRID_BYTES + _BM_GEOM_BYTES,
	})
	if _brickmap_gpu.shade_pipe == nil ||
	   _brickmap_gpu.super_buf == nil || _brickmap_gpu.grid_buf == nil ||
	   _brickmap_gpu.geom_buf == nil || _brickmap_gpu.rad_direct_buf == nil ||
	   _brickmap_gpu.rad_buf == nil || _brickmap_gpu.transfer == nil {
		_brickmap_shutdown()
		return false
	}
	_brickmap_gpu.initialized = true
	_brickmap_gpu.shade_dirty = true
	return true
}

@(private)
_brickmap_shutdown :: proc() {
	if _gfx.device != nil {
		if _brickmap_gpu.shade_pipe     != nil do sdl.ReleaseGPUComputePipeline(_gfx.device, _brickmap_gpu.shade_pipe)
		if _brickmap_gpu.bounce_pipe    != nil do sdl.ReleaseGPUComputePipeline(_gfx.device, _brickmap_gpu.bounce_pipe)
		if _brickmap_gpu.super_buf      != nil do sdl.ReleaseGPUBuffer(_gfx.device, _brickmap_gpu.super_buf)
		if _brickmap_gpu.grid_buf       != nil do sdl.ReleaseGPUBuffer(_gfx.device, _brickmap_gpu.grid_buf)
		if _brickmap_gpu.geom_buf       != nil do sdl.ReleaseGPUBuffer(_gfx.device, _brickmap_gpu.geom_buf)
		if _brickmap_gpu.rad_direct_buf != nil do sdl.ReleaseGPUBuffer(_gfx.device, _brickmap_gpu.rad_direct_buf)
		if _brickmap_gpu.rad_buf        != nil do sdl.ReleaseGPUBuffer(_gfx.device, _brickmap_gpu.rad_buf)
		if _brickmap_gpu.transfer   != nil do sdl.ReleaseGPUTransferBuffer(_gfx.device, _brickmap_gpu.transfer)
	}
	_brickmap_gpu = {}
}

brickmap_upload :: proc(origin: [3]f32, super_grid: []u64, brick_grid: []u16, bricks: []Brick_Geom) {
	n_bricks := min(len(bricks), BRICKMAP_MAX_BRICKS)
	_brickmap_gpu.brick_count = u32(n_bricks)
	if n_bricks <= 0 {
		_brickmap_gpu.uniform_data = {}
		_brickmap_gpu.gpu_dirty = false
		_brickmap_gpu.shade_dirty = false
		return
	}

	_brickmap_gpu.uniform_data = Brickmap_Uniform_Data{
		bm_origin_voxel = {origin.x, origin.y, origin.z, BRICKMAP_VOXEL_SIZE},
		bm_info         = {1.0, f32(n_bricks), 1.0 / BRICKMAP_VOXEL_SIZE, 0.0},
	}
	_brickmap_gpu.gpu_dirty = true

	if _pass.active || _gfx.cmd == nil || _gfx.device == nil {
		return
	}
	if !_brickmap_ensure_init() {
		return
	}
	if len(super_grid) < BRICKMAP_SUPER_COUNT || len(brick_grid) < BRICKMAP_GRID_COUNT {
		return
	}

	raw := sdl.MapGPUTransferBuffer(_gfx.device, _brickmap_gpu.transfer, true)
	if raw == nil do return
	mapped := ([^]u8)(raw)
	runtime.mem_copy_non_overlapping(&mapped[0], raw_data(super_grid), int(_BM_SUPER_BYTES))
	runtime.mem_copy_non_overlapping(&mapped[_BM_SUPER_BYTES], raw_data(brick_grid), int(_BM_GRID_BYTES))
	geom_bytes := n_bricks * size_of(Brick_Geom)
	runtime.mem_copy_non_overlapping(&mapped[_BM_SUPER_BYTES + _BM_GRID_BYTES], raw_data(bricks), geom_bytes)
	sdl.UnmapGPUTransferBuffer(_gfx.device, _brickmap_gpu.transfer)

	if cp := sdl.BeginGPUCopyPass(_gfx.cmd); cp != nil {
		sdl.UploadToGPUBuffer(cp, {transfer_buffer = _brickmap_gpu.transfer, offset = 0}, {buffer = _brickmap_gpu.super_buf, size = _BM_SUPER_BYTES}, false)
		sdl.UploadToGPUBuffer(cp, {transfer_buffer = _brickmap_gpu.transfer, offset = _BM_SUPER_BYTES}, {buffer = _brickmap_gpu.grid_buf, size = _BM_GRID_BYTES}, false)
		sdl.UploadToGPUBuffer(cp, {transfer_buffer = _brickmap_gpu.transfer, offset = _BM_SUPER_BYTES + _BM_GRID_BYTES}, {buffer = _brickmap_gpu.geom_buf, size = u32(geom_bytes)}, false)
		sdl.EndGPUCopyPass(cp)
	}
	_brickmap_gpu.gpu_dirty = false
	_brickmap_gpu.shade_dirty = true
}

@(private = "file")
_brickmap_hash_state :: proc(cfg: Post_FX_Config, n_emit: int) -> u64 {
	q :: #force_inline proc(v: f32) -> u64 {
		return u64(i64(math.round(v * 20.0)))
	}
	q_pos :: #force_inline proc(v: f32) -> u64 {
		// Quantize emitter positions to 0.5m cells so moving patrols don't churn the full brickmap every frame.
		return u64(i64(math.round(v * 2.0)))
	}
	h := u64(_brickmap_gpu.brick_count) * 2654435761 ~ u64(n_emit) * 1315423911
	h = h * 1315423911 + u64(_brickmap_gpu.has_sun ? 1 : 0)
	h = h * 1315423911 + q(_brickmap_gpu.sun_dir.x) * 7 + q(_brickmap_gpu.sun_dir.y) * 11 + q(_brickmap_gpu.sun_dir.z) * 19
	h = h * 1315423911 + q(_brickmap_gpu.sun_col.x) * 23 + q(_brickmap_gpu.sun_col.y) * 29 + q(_brickmap_gpu.sun_col.z) * 37
	h = h * 1315423911 + q(_brickmap_gpu.ambient) + q(_brickmap_gpu.sky_col.x) * 41 + q(_brickmap_gpu.sky_col.y) * 43 + q(_brickmap_gpu.sky_col.z) * 47
	emitters := cfg.emitters
	for i in 0 ..< n_emit {
		e := emitters[i]
		h = h * 1315423911 + q_pos(e.pos_radius.x) * 7 + q_pos(e.pos_radius.y) * 11 + q_pos(e.pos_radius.z) * 19 +
			q(e.rad_kind.x) * 23 + q(e.rad_kind.y) * 29 + q(e.rad_kind.z) * 37
	}
	return h
}

@(private)
_brickmap_shade_step :: proc(cmd: ^sdl.GPUCommandBuffer, cfg: Post_FX_Config) {
	if cmd == nil || _brickmap_gpu.brick_count == 0 do return
	if !_brickmap_ensure_init() || _brickmap_gpu.shade_pipe == nil {
		return
	}
	n_emit := int(clamp(cfg.emitter_count, 0, LUMEN_MAX_EMITTERS))
	ehash := _brickmap_hash_state(cfg, n_emit)
	if !_brickmap_gpu.shade_dirty && _brickmap_gpu.has_hash && _brickmap_gpu.last_hash == ehash {
		return
	}

	has_bounce := _brickmap_gpu.bounce_pipe != nil && _brickmap_gpu.rad_direct_buf != nil
	pass1_dst := _brickmap_gpu.rad_direct_buf if has_bounce else _brickmap_gpu.rad_buf
	rw := sdl.GPUStorageBufferReadWriteBinding{
		buffer = pass1_dst,
		cycle  = false,
	}
	cp := sdl.BeginGPUComputePass(cmd, nil, 0, &rw, 1)
	if cp == nil do return

	sdl.BindGPUComputePipeline(cp, _brickmap_gpu.shade_pipe)
	ro := [3]^sdl.GPUBuffer{_brickmap_gpu.super_buf, _brickmap_gpu.grid_buf, _brickmap_gpu.geom_buf}
	sdl.BindGPUComputeStorageBuffers(cp, 0, &ro[0], 3)

	ubo := _Brickmap_Shade_UBO{
		bm_origin_voxel = _brickmap_gpu.uniform_data.bm_origin_voxel,
		counts          = {_brickmap_gpu.brick_count, u32(n_emit), 0, 0},
		sun_dir_int     = {_brickmap_gpu.sun_dir.x, _brickmap_gpu.sun_dir.y, _brickmap_gpu.sun_dir.z, _brickmap_gpu.has_sun ? 1.0 : 0.0},
		sun_col_amb     = {_brickmap_gpu.sun_col.x, _brickmap_gpu.sun_col.y, _brickmap_gpu.sun_col.z, clamp(_brickmap_gpu.ambient, 0.0, 2.0)},
		sky_col_pad     = {_brickmap_gpu.sky_col.x, _brickmap_gpu.sky_col.y, _brickmap_gpu.sky_col.z, 0.0},
		emitters        = cfg.emitters,
	}
	sdl.PushGPUComputeUniformData(cmd, 0, &ubo, size_of(_Brickmap_Shade_UBO))
	groups := (_brickmap_gpu.brick_count + 63) / 64
	sdl.DispatchGPUCompute(cp, groups, 1, 1)
	sdl.EndGPUComputePass(cp)

	if has_bounce {
		rw2 := sdl.GPUStorageBufferReadWriteBinding{
			buffer = _brickmap_gpu.rad_buf,
			cycle  = false,
		}
		if cp2 := sdl.BeginGPUComputePass(cmd, nil, 0, &rw2, 1); cp2 != nil {
			sdl.BindGPUComputePipeline(cp2, _brickmap_gpu.bounce_pipe)
			ro2 := [4]^sdl.GPUBuffer{
				_brickmap_gpu.super_buf,
				_brickmap_gpu.grid_buf,
				_brickmap_gpu.geom_buf,
				_brickmap_gpu.rad_direct_buf,
			}
			sdl.BindGPUComputeStorageBuffers(cp2, 0, &ro2[0], 4)
			b_ubo := _Brickmap_Bounce_UBO{
				bm_origin_voxel = _brickmap_gpu.uniform_data.bm_origin_voxel,
				counts          = {_brickmap_gpu.brick_count, 0, 0, 0},
				sky_col_pad     = {_brickmap_gpu.sky_col.x, _brickmap_gpu.sky_col.y, _brickmap_gpu.sky_col.z, clamp(_brickmap_gpu.ambient, 0.0, 2.0)},
			}
			sdl.PushGPUComputeUniformData(cmd, 0, &b_ubo, size_of(_Brickmap_Bounce_UBO))
			sdl.DispatchGPUCompute(cp2, groups, 1, 1)
			sdl.EndGPUComputePass(cp2)
		}
	}

	_brickmap_gpu.shade_dirty = false
	_brickmap_gpu.last_hash = ehash
	_brickmap_gpu.has_hash = true
}

@(private)
_brickmap_gpu_buffers_and_uniforms :: proc() -> (
	super_buf, grid_buf, geom_buf, rad_buf: ^sdl.GPUBuffer,
	uniform_data: Brickmap_Uniform_Data,
) {
	return _brickmap_gpu.super_buf, _brickmap_gpu.grid_buf, _brickmap_gpu.geom_buf, _brickmap_gpu.rad_buf, _brickmap_gpu.uniform_data
}
