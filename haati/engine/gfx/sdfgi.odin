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
SDFGI_NEAR_SPACING :: f32(1.35)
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
	atlases_cleared:  bool,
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
		usage                = {.SAMPLER, .COMPUTE_STORAGE_WRITE, .COLOR_TARGET},
		width                = dim,
		height               = dim,
		layer_count_or_depth = 1,
		num_levels           = 1,
	})
}

@(private = "file")
_sdfgi_clear_atlases_once :: proc(cmd: ^sdl.GPUCommandBuffer) -> bool {
	if _sdfgi_gpu.atlases_cleared do return true
	if cmd == nil do return false
	all_ok := true
	for i in 0 ..< 2 {
		for tex in ([3]^sdl.GPUTexture{_sdfgi_gpu.rad_atlas[i], _sdfgi_gpu.vis_atlas[i], _sdfgi_gpu.meta_tex[i]}) {
			if tex == nil {
				all_ok = false
				continue
			}
			ct := sdl.GPUColorTargetInfo{
				texture     = tex,
				clear_color = {0, 0, 0, 0},
				load_op     = .CLEAR,
				store_op    = .STORE,
			}
			if rp := sdl.BeginGPURenderPass(cmd, &ct, 1, nil); rp != nil {
				sdl.EndGPURenderPass(rp)
			} else {
				all_ok = false
			}
		}
	}
	if all_ok {
		_sdfgi_gpu.atlases_cleared = true
	}
	return all_ok
}

@(private)
_sdfgi_ensure_init :: proc() -> bool {
	if _sdfgi_gpu.initialized do return true
	return _sdfgi_init()
}

@(private)
_sdfgi_init :: proc() -> bool {
	if _gfx.device == nil do return false
	if !sdl.GPUTextureSupportsFormat(_gfx.device, .R16G16B16A16_FLOAT, .D2, {.SAMPLER, .COMPUTE_STORAGE_WRITE, .COLOR_TARGET}) {
		return false
	}

	_sdfgi_gpu.update_pipe = _create_compute_pipeline(
		_SDFGI_UPDATE_COMP_SPV, _SDFGI_UPDATE_COMP_MSL,
		num_samplers = 9, num_ro_buffers = 4, num_rw_textures = 3, num_uniform_buffers = 1,
		threadcount_x = 8, threadcount_y = 8,
	)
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
	if !_sdfgi_clear_atlases_once(cmd) do return

	// Step the shared 3D world-space SDFGI cascades at most once per rendered frame so Scene3D + Game
	// viewports never ping-pong `origin_cell` or `last_emit_hash` against each other!
	cur_frame := u64(frame_index)
	if !_sdfgi_gpu.force_reset && _sdfgi_gpu.has_origin && cur_frame != 0 && _sdfgi_gpu.last_step_frame == cur_frame {
		return
	}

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

	// Keep both cascades centered on `cam_pos` with a 0.35-cell toroidal hysteresis deadzone so
	// rotating the camera or micro-strafing NEVER churns `origin_cell` or pops the C0/C1 border.
	new_origin: [2][3]i32
	for c in 0 ..< 2 {
		sp := spacings[c]
		desired := [3]i32{
			i32(math.floor((cfg.cam_pos.x - half_spans[c].x) / sp)),
			i32(math.floor((cfg.cam_pos.y - half_spans[c].y) / sp)),
			i32(math.floor((cfg.cam_pos.z - half_spans[c].z) / sp)),
		}
		if _sdfgi_gpu.has_origin && !_sdfgi_gpu.force_reset {
			prev := _sdfgi_gpu.origin_cell[c]
			cur_center := [3]f32{
				(f32(prev.x) + f32(SDFGI_GX) * 0.5) * sp,
				(f32(prev.y) + f32(SDFGI_GY) * 0.5) * sp,
				(f32(prev.z) + f32(SDFGI_GZ) * 0.5) * sp,
			}
			deadzone := sp * 0.85
			if abs(cfg.cam_pos.x - cur_center.x) < deadzone do desired.x = prev.x
			if abs(cfg.cam_pos.y - cur_center.y) < deadzone do desired.y = prev.y
			if abs(cfg.cam_pos.z - cur_center.z) < deadzone do desired.z = prev.z
		}
		new_origin[c] = desired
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
		// Record frame stamp even on odd-frame skips so secondary viewports (e.g. Game View
		// after Scene View) never bypass the per-frame guard and thrash `origin_cell`.
		_sdfgi_gpu.last_step_frame = cur_frame
		return
	}
	reset_mode: f32 = 0.0
	next_refresh_slices := _sdfgi_gpu.refresh_slices
	if cold_start {
		reset_mode = 2.0
		next_refresh_slices = 0
	} else if emit_changed {
		reset_mode = 1.0
		if next_refresh_slices < 4 do next_refresh_slices = 4
	} else if next_refresh_slices > 0 {
		reset_mode = 0.5
		next_refresh_slices -= 1
	}

	src_idx := _sdfgi_gpu.active_idx
	dst_idx := 1 - src_idx

	out_rw := [3]sdl.GPUStorageTextureReadWriteBinding{
		{texture = _sdfgi_gpu.rad_atlas[dst_idx], layer = 0, mip_level = 0, cycle = true},
		{texture = _sdfgi_gpu.vis_atlas[dst_idx], layer = 0, mip_level = 0, cycle = true},
		{texture = _sdfgi_gpu.meta_tex[dst_idx],  layer = 0, mip_level = 0, cycle = true},
	}
	cpass := sdl.BeginGPUComputePass(cmd, &out_rw[0], 3, nil, 0)
	if cpass == nil do return

	_sdfgi_gpu.last_step_frame = cur_frame
	_sdfgi_gpu.refresh_slices = next_refresh_slices
	_sdfgi_gpu.prev_origin_cell = prev_origin
	_sdfgi_gpu.origin_cell = new_origin
	_sdfgi_gpu.has_origin = true
	_sdfgi_gpu.last_emit_hash = ehash
	_sdfgi_gpu.has_emit_hash = true
	_sdfgi_gpu.force_reset = false

	sdl.BindGPUComputePipeline(cpass, _sdfgi_gpu.update_pipe)
	lin_smp := _gfx.sampler_linear_no_aniso != nil ? _gfx.sampler_linear_no_aniso : _gfx.sampler_linear
	smps := [9]sdl.GPUTextureSamplerBinding{
		{texture = _sdfgi_gpu.rad_atlas[src_idx], sampler = lin_smp},
		{texture = _sdfgi_gpu.vis_atlas[src_idx], sampler = lin_smp},
		{texture = _sdfgi_gpu.meta_tex[src_idx],  sampler = _gfx.sampler_nearest},
		{texture = sdf_near,                      sampler = lin_smp},
		{texture = sdf_far,                       sampler = lin_smp},
		{texture = rad_near,                      sampler = lin_smp},
		{texture = rad_far,                       sampler = lin_smp},
		{texture = norm_near,                     sampler = lin_smp},
		{texture = norm_far,                      sampler = lin_smp},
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
