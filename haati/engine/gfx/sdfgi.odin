// 2-Cascade 360° Persistent World Radiance Cache & Godot-style Cascaded SDFGI (`sdfgi.odin`)
//   - Cascade 0: 16x8x16 @ 2.0m spacing (32x16x32m, forward-biased along camera look -> ~20m ahead)
//   - Cascade 1: 16x8x16 @ 5.5m spacing (88x44x88m)
//   - Total: 4096 persistent toroidal probes packed into 64x64 atlas of 8x8 tiles
//     (6x6 octahedral interior + 1px exact octahedral mirrored gutter -> 512x512 RGBA16F).
package gfx

import "core:math"
import sdl "vendor:sdl3"

SDFGI_CASCADES     :: 2
SDFGI_GX           :: 16
SDFGI_GY           :: 8
SDFGI_GZ           :: 16
SDFGI_PER_CASCADE  :: SDFGI_GX * SDFGI_GY * SDFGI_GZ // 2048
SDFGI_TOTAL_PROBES :: SDFGI_CASCADES * SDFGI_PER_CASCADE // 4096
SDFGI_ATLAS_COLS   :: 64
SDFGI_ATLAS_ROWS   :: 64
SDFGI_TILE         :: 8
SDFGI_ATLAS_DIM    :: u32(512)
SDFGI_NEAR_SPACING :: f32(2.0)
SDFGI_FAR_SPACING  :: f32(5.5)

@(private = "file")
_SDFGI_Update_UBO :: struct {
	origin_cell:          [2][4]i32,
	prev_origin_cell:     [2][4]i32,
	spacings:             [4]f32, // c0_sp, c1_sp, c0_reloc, c1_reloc
	update_params:        [4]f32, // frame_idx, force_all, base_hyst, emitter_count
	sdf_info:             [4]f32,
	sdf_near_origin_step: [4]f32,
	sdf_far_origin_step:  [4]f32,
	bm_origin_voxel:      [4]f32,
	bm_info:              [4]f32,
	sky_top:              [4]f32,
	sky_horizon:          [4]f32,
	emitters:             [LUMEN_MAX_EMITTERS]Lumen_Emitter,
}

@(private)
_sdfgi_gpu: struct {
	update_pipe:      ^sdl.GPUComputePipeline,
	rad_atlas:        [2]^sdl.GPUTexture,
	vis_atlas:        [2]^sdl.GPUTexture,
	meta_tex:         [2]^sdl.GPUTexture,
	active_idx:       int,
	initialized:      bool,
	force_reset:      bool,
	refresh_slices:   u32,
	frame_idx:         u32,
	stationary_frames: u32,
	last_step_frame:   u64,
	origin_cell:       [2][3]i32,
	prev_origin_cell:  [2][3]i32,
	has_origin:        bool,
	last_emit_hash:    u64,
	has_emit_hash:     bool,
}

sdfgi_reset_gpu_state :: proc() {
	_sdfgi_gpu.has_origin = false
	_sdfgi_gpu.has_emit_hash = false
	_sdfgi_gpu.force_reset = true
	_sdfgi_gpu.refresh_slices = 0
	_sdfgi_gpu.frame_idx = 0
	_sdfgi_gpu.stationary_frames = 0
	_sdfgi_gpu.last_step_frame = 0
}

sdfgi_notify_world_changed :: proc() {
	_sdfgi_gpu.refresh_slices = 4
	_sdfgi_gpu.stationary_frames = 0
}

@(private = "file")
_sdfgi_create_atlas_tex :: proc(dim: u32) -> ^sdl.GPUTexture {
	return sdl.CreateGPUTexture(_gfx.device, sdl.GPUTextureCreateInfo{
		type                 = .D2,
		format               = .R16G16B16A16_FLOAT,
		usage                = {.SAMPLER, .COMPUTE_STORAGE_WRITE},
		width                = dim,
		height               = dim,
		layer_count_or_depth = 1,
		num_levels           = 1,
	})
}

@(private)
_sdfgi_ensure_init :: proc() -> bool {
	if _sdfgi_gpu.initialized do return true
	return _sdfgi_init()
}

@(private)
_sdfgi_init :: proc() -> bool {
	if _gfx.device == nil do return false

	formats := sdl.GetGPUShaderFormats(_gfx.device)
	info := sdl.GPUComputePipelineCreateInfo{
		num_samplers                   = 9,
		num_readonly_storage_buffers   = 4,
		num_readwrite_storage_textures = 3,
		num_uniform_buffers            = 1,
		threadcount_x                  = 8,
		threadcount_y                  = 8,
		threadcount_z                  = 1,
	}
	if .MSL in formats {
		info.format     = {.MSL}
		info.entrypoint = "main0"
		info.code       = raw_data(_SDFGI_UPDATE_COMP_MSL)
		info.code_size  = len(_SDFGI_UPDATE_COMP_MSL)
	} else if .SPIRV in formats {
		info.format     = {.SPIRV}
		info.entrypoint = "main"
		info.code       = raw_data(_SDFGI_UPDATE_COMP_SPV)
		info.code_size  = len(_SDFGI_UPDATE_COMP_SPV)
	} else {
		return false
	}

	_sdfgi_gpu.update_pipe = sdl.CreateGPUComputePipeline(_gfx.device, info)
	for i in 0 ..< 2 {
		_sdfgi_gpu.rad_atlas[i] = _sdfgi_create_atlas_tex(SDFGI_ATLAS_DIM)
		_sdfgi_gpu.vis_atlas[i] = _sdfgi_create_atlas_tex(SDFGI_ATLAS_DIM)
		_sdfgi_gpu.meta_tex[i]  = _sdfgi_create_atlas_tex(SDFGI_ATLAS_COLS)
	}
	if _sdfgi_gpu.update_pipe == nil ||
	   _sdfgi_gpu.rad_atlas[0] == nil || _sdfgi_gpu.rad_atlas[1] == nil ||
	   _sdfgi_gpu.vis_atlas[0] == nil || _sdfgi_gpu.vis_atlas[1] == nil ||
	   _sdfgi_gpu.meta_tex[0]  == nil || _sdfgi_gpu.meta_tex[1]  == nil {
		_sdfgi_shutdown()
		return false
	}
	_sdfgi_gpu.initialized = true
	_sdfgi_gpu.force_reset = true
	return true
}

@(private)
_sdfgi_shutdown :: proc() {
	if _gfx.device != nil {
		if _sdfgi_gpu.update_pipe != nil do sdl.ReleaseGPUComputePipeline(_gfx.device, _sdfgi_gpu.update_pipe)
		for i in 0 ..< 2 {
			if _sdfgi_gpu.rad_atlas[i] != nil do sdl.ReleaseGPUTexture(_gfx.device, _sdfgi_gpu.rad_atlas[i])
			if _sdfgi_gpu.vis_atlas[i] != nil do sdl.ReleaseGPUTexture(_gfx.device, _sdfgi_gpu.vis_atlas[i])
			if _sdfgi_gpu.meta_tex[i]  != nil do sdl.ReleaseGPUTexture(_gfx.device, _sdfgi_gpu.meta_tex[i])
		}
	}
	_sdfgi_gpu = {}
}

@(private = "file")
_sdfgi_hash_emitters :: proc(emitters: []Lumen_Emitter, void_mode: bool, sky_top: [3]f32) -> u64 {
	q :: #force_inline proc(v: f32) -> u64 {
		return u64(i64(math.round(v * 20.0)))
	}
	q_pos :: #force_inline proc(v: f32) -> u64 {
		return u64(i64(math.round(v * 2.0)))
	}
	h := u64(len(emitters)) * 2654435761 ~ u64(void_mode ? 1 : 0)
	// Ignore SceneView's tiny 0.015 editor void fill so SceneView & Game share one stable emitter hash!
	stx := sky_top.x > 0.025 ? sky_top.x : 0.0
	sty := sky_top.y > 0.025 ? sky_top.y : 0.0
	stz := sky_top.z > 0.025 ? sky_top.z : 0.0
	h = h * 1315423911 + q(stx) * 31 + q(sty) * 17 + q(stz) * 13
	for &e in emitters {
		h = h * 1315423911 + q_pos(e.pos_radius.x) * 7 + q_pos(e.pos_radius.y) * 11 + q_pos(e.pos_radius.z) * 19 +
			q(e.rad_kind.x) * 23 + q(e.rad_kind.y) * 29 + q(e.rad_kind.z) * 37
	}
	return h
}

@(private)
_sdfgi_step :: proc(cmd: ^sdl.GPUCommandBuffer, cfg: Post_FX_Config) {
	if cmd == nil do return
	if !_sdfgi_ensure_init() || _sdfgi_gpu.update_pipe == nil do return

	// Step the shared 3D world-space SDFGI cascades at most once per rendered frame so Scene3D + Game
	// viewports never ping-pong `origin_cell` or `last_emit_hash` against each other!
	cur_frame := u64(frame_index)
	if !_sdfgi_gpu.force_reset && _sdfgi_gpu.has_origin && cur_frame != 0 && _sdfgi_gpu.last_step_frame == cur_frame {
		return
	}
	_sdfgi_gpu.last_step_frame = cur_frame

	sdf_near, sdf_far, rad_near, rad_far, norm_near, norm_far, sdf_u := _sdf_gpu_textures_and_uniforms()
	bm_super, bm_grid, bm_geom, bm_rad, bm_u := _brickmap_gpu_buffers_and_uniforms()
	if sdf_near == nil || sdf_far == nil || rad_near == nil || rad_far == nil || norm_near == nil || norm_far == nil ||
	   bm_super == nil || bm_grid == nil || bm_geom == nil || bm_rad == nil {
		return
	}

	spacings := [2]f32{SDFGI_NEAR_SPACING, SDFGI_FAR_SPACING}
	half_spans := [2][3]f32{
		{f32(SDFGI_GX) * spacings[0] * 0.5, f32(SDFGI_GY) * spacings[0] * 0.5, f32(SDFGI_GZ) * spacings[0] * 0.5},
		{f32(SDFGI_GX) * spacings[1] * 0.5, f32(SDFGI_GY) * spacings[1] * 0.5, f32(SDFGI_GZ) * spacings[1] * 0.5},
	}

	// Forward-bias Cascade 0 horizontally along camera look (+4.0m) so crisp near probes cover ~20m ahead
	// instead of wasting half behind the observer (and without churning vertical cells on camera pitch).
	c0_anchor := cfg.cam_pos
	if cfg.has_world_xform {
		fx := -cfg.inv_view[0, 2]
		fz := -cfg.inv_view[2, 2]
		flen := math.sqrt(fx * fx + fz * fz)
		if flen > 1e-4 {
			c0_anchor.x += (fx / flen) * 4.0
			c0_anchor.z += (fz / flen) * 4.0
		}
	}

	new_origin: [2][3]i32
	for c in 0 ..< 2 {
		sp := spacings[c]
		anchor := (c == 0) ? c0_anchor : cfg.cam_pos
		new_origin[c] = {
			i32(math.floor((anchor.x - half_spans[c].x) / sp)),
			i32(math.floor((anchor.y - half_spans[c].y) / sp)),
			i32(math.floor((anchor.z - half_spans[c].z) / sp)),
		}
	}

	n_emit := clamp(cfg.emitter_count, 0, LUMEN_MAX_EMITTERS)
	emitters_copy := cfg.emitters
	ehash := _sdfgi_hash_emitters(emitters_copy[:n_emit], cfg.void_mode, cfg.sky_top)

	prev_origin := _sdfgi_gpu.has_origin ? _sdfgi_gpu.origin_cell : new_origin
	cold_start := !_sdfgi_gpu.has_origin || _sdfgi_gpu.force_reset
	emit_changed := !_sdfgi_gpu.has_emit_hash || (_sdfgi_gpu.last_emit_hash != ehash)
	if cold_start || emit_changed || _sdfgi_gpu.refresh_slices > 0 || new_origin != prev_origin {
		_sdfgi_gpu.stationary_frames = 0
	} else if _sdfgi_gpu.stationary_frames < 1000 {
		_sdfgi_gpu.stationary_frames += 1
	}
	// Once converged (`stationary_frames >= 8` for primary Cascaded_SDFGI, immediate for secondary modes),
	// skip odd frames while stationary to halve 4,096-workgroup 3D raymarch compute traffic!
	min_stat: u32 = (cfg.lumen_mode == 2) ? 8 : 0
	if _sdfgi_gpu.stationary_frames >= min_stat && !cold_start && !emit_changed &&
	   _sdfgi_gpu.refresh_slices == 0 && new_origin == prev_origin && (frame_index & 1) == 1 {
		return
	}
	reset_mode: f32 = 0.0
	if cold_start {
		reset_mode = 2.0
		_sdfgi_gpu.refresh_slices = 0
	} else if emit_changed {
		reset_mode = 1.0
		if _sdfgi_gpu.refresh_slices < 4 do _sdfgi_gpu.refresh_slices = 4
	} else if _sdfgi_gpu.refresh_slices > 0 {
		reset_mode = 0.5
		_sdfgi_gpu.refresh_slices -= 1
	}

	_sdfgi_gpu.prev_origin_cell = prev_origin
	_sdfgi_gpu.origin_cell = new_origin
	_sdfgi_gpu.has_origin = true
	_sdfgi_gpu.last_emit_hash = ehash
	_sdfgi_gpu.has_emit_hash = true
	_sdfgi_gpu.force_reset = false

	src_idx := _sdfgi_gpu.active_idx
	dst_idx := 1 - src_idx

	out_rw := [3]sdl.GPUStorageTextureReadWriteBinding{
		{texture = _sdfgi_gpu.rad_atlas[dst_idx], layer = 0, mip_level = 0, cycle = true},
		{texture = _sdfgi_gpu.vis_atlas[dst_idx], layer = 0, mip_level = 0, cycle = true},
		{texture = _sdfgi_gpu.meta_tex[dst_idx],  layer = 0, mip_level = 0, cycle = true},
	}
	cpass := sdl.BeginGPUComputePass(cmd, &out_rw[0], 3, nil, 0)
	if cpass == nil do return

	sdl.BindGPUComputePipeline(cpass, _sdfgi_gpu.update_pipe)
	smps := [9]sdl.GPUTextureSamplerBinding{
		{texture = _sdfgi_gpu.rad_atlas[src_idx], sampler = _gfx.sampler_linear},
		{texture = _sdfgi_gpu.vis_atlas[src_idx], sampler = _gfx.sampler_linear},
		{texture = _sdfgi_gpu.meta_tex[src_idx],  sampler = _gfx.sampler_nearest},
		{texture = sdf_near,                      sampler = _gfx.sampler_linear},
		{texture = sdf_far,                       sampler = _gfx.sampler_linear},
		{texture = rad_near,                      sampler = _gfx.sampler_linear},
		{texture = rad_far,                       sampler = _gfx.sampler_linear},
		{texture = norm_near,                     sampler = _gfx.sampler_linear},
		{texture = norm_far,                      sampler = _gfx.sampler_linear},
	}
	sdl.BindGPUComputeSamplers(cpass, 0, &smps[0], 9)
	bm_ro := [4]^sdl.GPUBuffer{bm_super, bm_grid, bm_geom, bm_rad}
	sdl.BindGPUComputeStorageBuffers(cpass, 0, &bm_ro[0], 4)

	ubo := _SDFGI_Update_UBO{
		origin_cell = {
			{new_origin[0].x, new_origin[0].y, new_origin[0].z, 0},
			{new_origin[1].x, new_origin[1].y, new_origin[1].z, 0},
		},
		prev_origin_cell = {
			{prev_origin[0].x, prev_origin[0].y, prev_origin[0].z, 0},
			{prev_origin[1].x, prev_origin[1].y, prev_origin[1].z, 0},
		},
		spacings             = {SDFGI_NEAR_SPACING, SDFGI_FAR_SPACING, SDFGI_NEAR_SPACING * 0.42, SDFGI_FAR_SPACING * 0.42},
		update_params        = {f32(_sdfgi_gpu.frame_idx & 65535), reset_mode, 0.78, f32(n_emit)},
		sdf_info             = sdf_u.sdf_info,
		sdf_near_origin_step = sdf_u.sdf_near_origin_step,
		sdf_far_origin_step  = sdf_u.sdf_far_origin_step,
		bm_origin_voxel      = bm_u.bm_origin_voxel,
		bm_info              = bm_u.bm_info,
		sky_top              = {cfg.sky_top.x, cfg.sky_top.y, cfg.sky_top.z, cfg.void_mode ? 1.0 : 0.0},
		sky_horizon          = {cfg.sky_horizon.x, cfg.sky_horizon.y, cfg.sky_horizon.z, 0.0},
		emitters             = cfg.emitters,
	}
	sdl.PushGPUComputeUniformData(cmd, 0, &ubo, size_of(_SDFGI_Update_UBO))
	sdl.DispatchGPUCompute(cpass, SDFGI_ATLAS_COLS, SDFGI_ATLAS_ROWS, 1)
	sdl.EndGPUComputePass(cpass)

	_sdfgi_gpu.active_idx = dst_idx
	_sdfgi_gpu.frame_idx += 1
}

@(private)
_sdfgi_gpu_textures_and_origins :: proc() -> (
	rad_tex:  ^sdl.GPUTexture,
	vis_tex:  ^sdl.GPUTexture,
	meta_tex: ^sdl.GPUTexture,
	origins:  [2][4]i32,
	spacings: [2]f32,
) {
	idx := _sdfgi_gpu.active_idx
	rad_tex  = _sdfgi_gpu.rad_atlas[idx]
	vis_tex  = _sdfgi_gpu.vis_atlas[idx]
	meta_tex = _sdfgi_gpu.meta_tex[idx]
	origins  = {
		{_sdfgi_gpu.origin_cell[0].x, _sdfgi_gpu.origin_cell[0].y, _sdfgi_gpu.origin_cell[0].z, 0},
		{_sdfgi_gpu.origin_cell[1].x, _sdfgi_gpu.origin_cell[1].y, _sdfgi_gpu.origin_cell[1].z, 0},
	}
	spacings = {SDFGI_NEAR_SPACING, SDFGI_FAR_SPACING}
	return
}
