// Dual-filter HDR bloom (Jimenez 13-tap downsample w/ soft-knee + Karis average
// on mip 0, 9-tap additive tent upsample) and single-pass exposure + ACES fitted
// composite into sRGB display targets.
package gfx

import sdl "vendor:sdl3"

BLOOM_MIP_COUNT :: 5

Post_FX_Config :: struct {
	bloom_enabled:        bool,
	bloom_threshold:      f32,
	bloom_intensity:      f32,
	bloom_scatter:        f32,
	exposure:             f32,
	tonemap_enabled:      bool,
	tonemap_mode:         u8, // 0=Crisp_Vulkan (UT punchy), 1=ACES_Filmic, 2=Neutral_Clamp
	sharpen_strength:     f32,
	ao_enabled:           bool,
	sscs_enabled:         bool,
	ao_intensity:         f32,
	ao_radius:            f32,
	ao_power:             f32,
	lumen_mode:           u8, // 0=Off, 1=Screen_Probe_Lumen, 2=Cascaded_SDFGI, 3=Radiance_Cascades
	lumen_intensity:      f32,
	lumen_max_trace_m:    f32,
	lumen_temporal_blend: f32,
	proj:                 matrix[4, 4]f32,
	inv_proj:             matrix[4, 4]f32,
	has_inv_proj:         bool,
	view_proj:            matrix[4, 4]f32,
	inv_view:             matrix[4, 4]f32,
	has_world_xform:      bool,
	cam_pos:              [3]f32,
	sky_top:              [3]f32,
	sky_horizon:          [3]f32,
	void_mode:            bool,
	emitters:             [LUMEN_MAX_EMITTERS]Lumen_Emitter,
	emitter_count:        i32,
	key_light_view_dir:   [3]f32,
	has_key_light:        bool,
}

POST_FX_DEFAULT :: Post_FX_Config{
	bloom_enabled        = true,
	bloom_threshold      = 0.90,
	bloom_intensity      = 0.35,
	bloom_scatter        = 0.72,
	exposure             = 1.0,
	tonemap_enabled      = true,
	tonemap_mode         = 0,
	sharpen_strength     = 0.35,
	ao_enabled           = false,
	sscs_enabled         = true,
	ao_intensity         = 0.85,
	ao_radius            = 1.4,
	ao_power             = 1.6,
	lumen_mode           = 0,
	lumen_intensity      = 1.0,
	lumen_max_trace_m    = 20.0,
	lumen_temporal_blend = 0.78,
	sky_top              = {0.42, 0.56, 0.78},
	sky_horizon          = {0.58, 0.65, 0.72},
}

POST_FX_2D_DEFAULT :: Post_FX_Config{
	bloom_enabled   = false,
	bloom_threshold = 1.0,
	bloom_intensity = 0.0,
	bloom_scatter   = 0.72,
	exposure        = 1.0,
	tonemap_enabled = false,
	ao_enabled      = false,
}

// Sets Post-FX parameters for the active (or upcoming) HDR render pass.
// Resets to POST_FX_DEFAULT at the end of pass_end.
set_post_fx :: proc(cfg: Post_FX_Config) {
	_pass.post_fx = cfg
}

@(private = "file")
_Bloom_Down_UBO :: struct {
	params:    [4]f32, // xy = src_texel_size, z = is_first_pass (>0.5), w = unused
	threshold: [4]f32, // x = thresh, y = thresh - knee, z = 2 * knee, w = 0.25 / max(knee, 1e-4)
}

@(private = "file")
_Bloom_Up_UBO :: struct {
	params: [4]f32, // xy = filter_radius * src_texel_size, z = scatter, w = unused
}

@(private = "file")
_Gtao_UBO :: struct {
	inv_proj:       matrix[4, 4]f32,
	proj:           matrix[4, 4]f32,
	params:         [4]f32, // x = inv_w, y = inv_h, z = radius_m, w = power
	full_size:      [4]f32, // x = full_w, y = full_h, z = 1/full_w, w = 1/full_h
	light_dir_sscs: [4]f32, // xyz = view-space dir TOWARD key light, w = sscs enabled (>0.5)
}

@(private = "file")
_Gtao_Blur_UBO :: struct {
	inv_proj:  matrix[4, 4]f32,
	params:    [4]f32, // x = step_dx, y = step_dy, z = edge_sharpness, w = unused
	full_size: [4]f32, // x = full_w, y = full_h, z = 1/full_w, w = 1/full_h
}

@(private = "file")
_SDFGI_Apply_UBO :: struct {
	inv_proj:             matrix[4, 4]f32,
	inv_view:             matrix[4, 4]f32,
	view_proj:            matrix[4, 4]f32,
	full_size:            [4]f32,
	origin_cell:          [2][4]i32,
	spacings:             [4]f32,
	sdf_info:             [4]f32,
	sdf_near_origin_step: [4]f32,
	sdf_far_origin_step:  [4]f32,
	bm_origin_voxel:      [4]f32,
	bm_info:              [4]f32,
	gi_params:            [4]f32,
	cam_pos:              [4]f32,
	emitters:             [LUMEN_MAX_EMITTERS]Lumen_Emitter,
}

@(private = "file")
_Lumen_SP_Trace_UBO :: struct {
	inv_proj:             matrix[4, 4]f32,
	inv_view:             matrix[4, 4]f32,
	view_proj:            matrix[4, 4]f32,
	sp_grid_info:         [4]f32,
	full_size:            [4]f32,
	sdf_info:             [4]f32,
	sdf_near_origin_step: [4]f32,
	sdf_far_origin_step:  [4]f32,
	bm_origin_voxel:      [4]f32,
	bm_info:              [4]f32,
	sdfgi_origin_cell:    [2][4]i32,
	sdfgi_spacings:       [4]f32,
	sky_top:              [4]f32,
	sky_horizon:          [4]f32,
	cam_pos:              [4]f32,
	prev_view_proj:       matrix[4, 4]f32,
	prev_info:            [4]f32,
	emitters:             [LUMEN_MAX_EMITTERS]Lumen_Emitter,
}

@(private = "file")
_Lumen_SP_Filter_UBO :: struct {
	sp_dims: [4]f32,
}

@(private = "file")
_Lumen_SP_Gather_UBO :: struct {
	inv_proj:             matrix[4, 4]f32,
	inv_view:             matrix[4, 4]f32,
	view_proj:            matrix[4, 4]f32,
	grid_info:            [4]f32,
	full_size:            [4]f32,
	sdf_info:             [4]f32,
	sdf_near_origin_step: [4]f32,
	sdf_far_origin_step:  [4]f32,
	bm_origin_voxel:      [4]f32,
	bm_info:              [4]f32,
	sdfgi_origin_cell:    [2][4]i32,
	sdfgi_spacings:       [4]f32,
	gi_params:            [4]f32,
	cam_pos:              [4]f32,
	emitters:             [LUMEN_MAX_EMITTERS]Lumen_Emitter,
}

@(private = "file")
_Lumen_Temporal_UBO :: struct {
	inv_proj:       matrix[4, 4]f32,
	inv_view:       matrix[4, 4]f32,
	prev_view_proj: matrix[4, 4]f32,
	params:         [4]f32,
	full_size:      [4]f32,
}

@(private = "file")
_RC_Cascade_UBO :: struct {
	inv_proj:             matrix[4, 4]f32,
	inv_view:             matrix[4, 4]f32,
	view_proj:            matrix[4, 4]f32,
	grid_info:            [4]f32,
	full_size:            [4]f32,
	rc_params:            [4]f32,
	sdf_info:             [4]f32,
	sdf_near_origin_step: [4]f32,
	sdf_far_origin_step:  [4]f32,
	bm_origin_voxel:      [4]f32,
	bm_info:              [4]f32,
	sdfgi_origin_cell:    [2][4]i32,
	sdfgi_spacings:       [4]f32,
	sky_top:              [4]f32,
	sky_horizon:          [4]f32,
	cam_pos:              [4]f32,
}

@(private = "file")
_RC_Resolve_UBO :: struct {
	inv_proj:             matrix[4, 4]f32,
	inv_view:             matrix[4, 4]f32,
	view_proj:            matrix[4, 4]f32,
	grid_info:            [4]f32,
	full_size:            [4]f32,
	sdf_info:             [4]f32,
	sdf_near_origin_step: [4]f32,
	sdf_far_origin_step:  [4]f32,
	bm_origin_voxel:      [4]f32,
	bm_info:              [4]f32,
	sdfgi_origin_cell:    [2][4]i32,
	sdfgi_spacings:       [4]f32,
	gi_params:            [4]f32,
	cam_pos:              [4]f32,
	emitters:             [LUMEN_MAX_EMITTERS]Lumen_Emitter,
}

@(private = "file")
_Composite_UBO :: struct {
	inv_proj:        matrix[4, 4]f32,
	proj:            matrix[4, 4]f32,
	params:          [4]f32, // x = exposure, y = bloom_intensity, z = tonemap_enabled (>0.5), w = bloom_enabled (>0.5)
	ao_params:       [4]f32, // x = ao_enabled (>0.5), y = ao_intensity, z = ao_power, w = sscs_enabled (>0.5)
	depth_params:    [4]f32, // x = 1/ao_w, y = 1/ao_h, z = ao_w, w = ao_h
	ssgi_params:     [4]f32, // x = gi_enabled (>0.5), y = gi_intensity, z = ssr_enabled (>0.5), w = unused
	gi_depth_params: [4]f32, // x = 1/gi_w, y = 1/gi_h, z = gi_w, w = gi_h
	sharp_params:    [4]f32, // x = 1/full_w, y = 1/full_h, z = sharpen_strength, w = tonemap_mode
}

@(private = "file")
_post_fx: struct {
	vert_shader:          ^sdl.GPUShader,
	down_pipe:            ^sdl.GPUGraphicsPipeline,
	up_pipe:              ^sdl.GPUGraphicsPipeline,
	gtao_pipe:            ^sdl.GPUGraphicsPipeline,
	gtao_blur_pipe:       ^sdl.GPUGraphicsPipeline,
	sdfgi_apply_pipe:     ^sdl.GPUGraphicsPipeline,
	lumen_sp_trace_pipe:  ^sdl.GPUComputePipeline,
	lumen_sp_filter_pipe: ^sdl.GPUComputePipeline,
	lumen_sp_gather_pipe: ^sdl.GPUGraphicsPipeline,
	lumen_temporal_pipe:  ^sdl.GPUGraphicsPipeline,
	lumen_denoise_pipe:   ^sdl.GPUGraphicsPipeline,
	rc_cascade_pipe:      ^sdl.GPUComputePipeline,
	rc_resolve_pipe:      ^sdl.GPUGraphicsPipeline,
	comp_pipe:            ^sdl.GPUGraphicsPipeline,
}

@(private = "file")
_create_postfx_compute_pipeline :: proc(num_samplers, num_rw_tex, num_ubos: u32, spv, msl: []u8, num_ro_bufs: u32 = 0) -> ^sdl.GPUComputePipeline {
	formats := sdl.GetGPUShaderFormats(_gfx.device)
	info := sdl.GPUComputePipelineCreateInfo{
		num_samplers                   = num_samplers,
		num_readonly_storage_buffers   = num_ro_bufs,
		num_readwrite_storage_textures = num_rw_tex,
		num_uniform_buffers            = num_ubos,
		threadcount_x                  = 8,
		threadcount_y                  = 8,
		threadcount_z                  = 1,
	}
	if .MSL in formats {
		info.format     = {.MSL}
		info.entrypoint = "main0"
		info.code       = raw_data(msl)
		info.code_size  = len(msl)
	} else if .SPIRV in formats {
		info.format     = {.SPIRV}
		info.entrypoint = "main"
		info.code       = raw_data(spv)
		info.code_size  = len(spv)
	} else {
		return nil
	}
	return sdl.CreateGPUComputePipeline(_gfx.device, info)
}

@(private)
_create_fullscreen_pipeline :: proc(
	vert: ^sdl.GPUShader,
	frag_samplers: u32,
	frag_ubos: u32,
	frag_spv, frag_msl: []u8,
	target_format: sdl.GPUTextureFormat,
	additive: bool,
	num_color_targets: u32 = 1,
	num_storage_buffers: u32 = 0,
) -> ^sdl.GPUGraphicsPipeline {
	frag := _create_shader(.FRAGMENT, frag_samplers, frag_ubos, frag_spv, frag_msl, num_storage_buffers)
	if frag == nil do return nil
	defer sdl.ReleaseGPUShader(_gfx.device, frag)

	n_ct := clamp(num_color_targets, u32(1), u32(2))
	color_targets: [2]sdl.GPUColorTargetDescription
	for ci in u32(0) ..< n_ct {
		color_targets[ci].format = target_format
		if additive && ci == 0 {
			color_targets[ci].blend_state = sdl.GPUColorTargetBlendState{
				src_color_blendfactor = .ONE,
				dst_color_blendfactor = .ONE,
				color_blend_op        = .ADD,
				src_alpha_blendfactor = .ONE,
				dst_alpha_blendfactor = .ONE,
				alpha_blend_op        = .ADD,
				enable_blend          = true,
			}
		}
	}

	info := sdl.GPUGraphicsPipelineCreateInfo{
		vertex_shader   = vert,
		fragment_shader = frag,
		primitive_type  = .TRIANGLELIST,
		rasterizer_state = {
			cull_mode         = .NONE,
			enable_depth_clip = true,
		},
		target_info = {
			color_target_descriptions = &color_targets[0],
			num_color_targets         = n_ct,
			has_depth_stencil_target  = false,
		},
	}
	return sdl.CreateGPUGraphicsPipeline(_gfx.device, info)
}

@(private = "file")
_post_fx_ensure_vert :: proc() -> ^sdl.GPUShader {
	if _post_fx.vert_shader == nil && _gfx.device != nil {
		_post_fx.vert_shader = _create_shader(.VERTEX, 0, 0, _POSTFX_VERT_SPV, _POSTFX_VERT_MSL)
	}
	return _post_fx.vert_shader
}

@(private = "file")
_post_fx_ensure_tonemap :: proc() -> bool {
	if _post_fx.comp_pipe != nil do return true
	vert := _post_fx_ensure_vert()
	if vert == nil do return false
	_post_fx.comp_pipe = _create_fullscreen_pipeline(vert, 6, 1, _COMP_TONEMAP_SPV, _COMP_TONEMAP_MSL, _gfx.swapchain_format, false)
	return _post_fx.comp_pipe != nil
}

@(private = "file")
_post_fx_ensure_bloom :: proc() -> bool {
	if _post_fx.down_pipe != nil && _post_fx.up_pipe != nil do return true
	vert := _post_fx_ensure_vert()
	if vert == nil do return false
	if _post_fx.down_pipe == nil {
		_post_fx.down_pipe = _create_fullscreen_pipeline(vert, 1, 1, _BLOOM_DOWN_SPV, _BLOOM_DOWN_MSL, _gfx.hdr_format, false)
	}
	if _post_fx.up_pipe == nil {
		_post_fx.up_pipe = _create_fullscreen_pipeline(vert, 1, 1, _BLOOM_UP_SPV, _BLOOM_UP_MSL, _gfx.hdr_format, true)
	}
	return _post_fx.down_pipe != nil && _post_fx.up_pipe != nil
}

@(private = "file")
_post_fx_ensure_gtao :: proc() -> bool {
	if _post_fx.gtao_pipe != nil && _post_fx.gtao_blur_pipe != nil do return true
	vert := _post_fx_ensure_vert()
	if vert == nil do return false
	if _post_fx.gtao_pipe == nil {
		_post_fx.gtao_pipe = _create_fullscreen_pipeline(vert, 1, 1, _GTAO_SPV, _GTAO_MSL, _gfx.hdr_format, false, 2)
	}
	if _post_fx.gtao_blur_pipe == nil {
		_post_fx.gtao_blur_pipe = _create_fullscreen_pipeline(vert, 3, 1, _GTAO_BLUR_SPV, _GTAO_BLUR_MSL, _gfx.hdr_format, false, 2)
	}
	return _post_fx.gtao_pipe != nil && _post_fx.gtao_blur_pipe != nil
}

@(private = "file")
_post_fx_ensure_lumen_denoise :: proc() -> bool {
	if _post_fx.lumen_denoise_pipe != nil do return true
	vert := _post_fx_ensure_vert()
	if vert == nil do return false
	_post_fx.lumen_denoise_pipe = _create_fullscreen_pipeline(vert, 2, 1, _LUMEN_DENOISE_SPV, _LUMEN_DENOISE_MSL, _gfx.hdr_format, false)
	return _post_fx.lumen_denoise_pipe != nil
}

@(private = "file")
_post_fx_ensure_lumen_sp :: proc() -> bool {
	vert := _post_fx_ensure_vert()
	if vert == nil do return false
	if _post_fx.lumen_sp_trace_pipe == nil {
		_post_fx.lumen_sp_trace_pipe = _create_postfx_compute_pipeline(13, 3, 1, _LUMEN_SP_TRACE_SPV, _LUMEN_SP_TRACE_MSL, 4)
	}
	if _post_fx.lumen_sp_filter_pipe == nil {
		_post_fx.lumen_sp_filter_pipe = _create_postfx_compute_pipeline(3, 1, 1, _LUMEN_SP_FILTER_SPV, _LUMEN_SP_FILTER_MSL)
	}
	if _post_fx.lumen_sp_gather_pipe == nil {
		_post_fx.lumen_sp_gather_pipe = _create_fullscreen_pipeline(vert, 10, 1, _LUMEN_SP_GATHER_SPV, _LUMEN_SP_GATHER_MSL, _gfx.hdr_format, false, 1, 3)
	}
	if _post_fx.lumen_temporal_pipe == nil {
		_post_fx.lumen_temporal_pipe = _create_fullscreen_pipeline(vert, 3, 1, _LUMEN_TEMPORAL_SPV, _LUMEN_TEMPORAL_MSL, _gfx.hdr_format, false)
	}
	_ = _post_fx_ensure_lumen_denoise()
	return _post_fx.lumen_sp_trace_pipe != nil && _post_fx.lumen_sp_filter_pipe != nil &&
	       _post_fx.lumen_sp_gather_pipe != nil && _post_fx.lumen_temporal_pipe != nil
}

@(private = "file")
_post_fx_ensure_sdfgi_apply :: proc() -> bool {
	if _post_fx.sdfgi_apply_pipe == nil {
		vert := _post_fx_ensure_vert()
		if vert == nil do return false
		_post_fx.sdfgi_apply_pipe = _create_fullscreen_pipeline(vert, 6, 1, _SDFGI_APPLY_FRAG_SPV, _SDFGI_APPLY_FRAG_MSL, _gfx.hdr_format, false, 1, 4)
	}
	_ = _post_fx_ensure_lumen_denoise()
	return _post_fx.sdfgi_apply_pipe != nil
}

@(private = "file")
_post_fx_ensure_rc :: proc() -> bool {
	if _post_fx.rc_cascade_pipe == nil {
		_post_fx.rc_cascade_pipe = _create_postfx_compute_pipeline(11, 1, 1, _RC_CASCADE_SPV, _RC_CASCADE_MSL, 4)
	}
	if _post_fx.rc_resolve_pipe == nil {
		vert := _post_fx_ensure_vert()
		if vert == nil do return false
		_post_fx.rc_resolve_pipe = _create_fullscreen_pipeline(vert, 7, 1, _RC_RESOLVE_SPV, _RC_RESOLVE_MSL, _gfx.hdr_format, false, 1, 3)
	}
	_ = _post_fx_ensure_lumen_denoise()
	return _post_fx.rc_cascade_pipe != nil && _post_fx.rc_resolve_pipe != nil
}

_post_fx_shutdown :: proc() {
	if _gfx.device != nil {
		if _post_fx.vert_shader          != nil do sdl.ReleaseGPUShader(_gfx.device, _post_fx.vert_shader)
		if _post_fx.down_pipe            != nil do sdl.ReleaseGPUGraphicsPipeline(_gfx.device, _post_fx.down_pipe)
		if _post_fx.up_pipe              != nil do sdl.ReleaseGPUGraphicsPipeline(_gfx.device, _post_fx.up_pipe)
		if _post_fx.gtao_pipe            != nil do sdl.ReleaseGPUGraphicsPipeline(_gfx.device, _post_fx.gtao_pipe)
		if _post_fx.gtao_blur_pipe       != nil do sdl.ReleaseGPUGraphicsPipeline(_gfx.device, _post_fx.gtao_blur_pipe)
		if _post_fx.sdfgi_apply_pipe     != nil do sdl.ReleaseGPUGraphicsPipeline(_gfx.device, _post_fx.sdfgi_apply_pipe)
		if _post_fx.lumen_sp_trace_pipe  != nil do sdl.ReleaseGPUComputePipeline(_gfx.device, _post_fx.lumen_sp_trace_pipe)
		if _post_fx.lumen_sp_filter_pipe != nil do sdl.ReleaseGPUComputePipeline(_gfx.device, _post_fx.lumen_sp_filter_pipe)
		if _post_fx.lumen_sp_gather_pipe != nil do sdl.ReleaseGPUGraphicsPipeline(_gfx.device, _post_fx.lumen_sp_gather_pipe)
		if _post_fx.lumen_temporal_pipe  != nil do sdl.ReleaseGPUGraphicsPipeline(_gfx.device, _post_fx.lumen_temporal_pipe)
		if _post_fx.lumen_denoise_pipe   != nil do sdl.ReleaseGPUGraphicsPipeline(_gfx.device, _post_fx.lumen_denoise_pipe)
		if _post_fx.rc_cascade_pipe      != nil do sdl.ReleaseGPUComputePipeline(_gfx.device, _post_fx.rc_cascade_pipe)
		if _post_fx.rc_resolve_pipe      != nil do sdl.ReleaseGPUGraphicsPipeline(_gfx.device, _post_fx.rc_resolve_pipe)
		if _post_fx.comp_pipe            != nil do sdl.ReleaseGPUGraphicsPipeline(_gfx.device, _post_fx.comp_pipe)
	}
	_post_fx = {}
}

@(private = "file")
_Lumen_Denoise_UBO :: struct {
	inv_proj:  matrix[4, 4]f32,
	params:    [4]f32, // x = step_dx, y = step_dy, z = normal_power, w = depth_sigma
	full_size: [4]f32, // x = full_w, y = full_h, z = 1/full_w, w = 1/full_h
}

@(private = "file")
_run_lumen_denoise_step :: proc(
	cmd: ^sdl.GPUCommandBuffer,
	src_tex, dst_tex, depth_tex: ^sdl.GPUTexture,
	inv_proj: matrix[4, 4]f32,
	stride, inv_w, inv_h, full_w, full_h: f32,
) {
	fsize := [4]f32{full_w, full_h, 1.0 / max(full_w, 1.0), 1.0 / max(full_h, 1.0)}
	ct := sdl.GPUColorTargetInfo{
		texture  = dst_tex,
		load_op  = .DONT_CARE,
		store_op = .STORE,
	}
	if rp := sdl.BeginGPURenderPass(cmd, &ct, 1, nil); rp != nil {
		sdl.BindGPUGraphicsPipeline(rp, _post_fx.lumen_denoise_pipe)
		smps := [2]sdl.GPUTextureSamplerBinding{
			{texture = src_tex, sampler = _gfx.sampler_nearest},
			{texture = depth_tex, sampler = _gfx.sampler_nearest},
		}
		sdl.BindGPUFragmentSamplers(rp, 0, &smps[0], 2)
		ubo := _Lumen_Denoise_UBO{
			inv_proj  = inv_proj,
			params    = {inv_w, inv_h, stride, 140.0},
			full_size = fsize,
		}
		sdl.PushGPUFragmentUniformData(cmd, 0, &ubo, size_of(_Lumen_Denoise_UBO))
		sdl.DrawGPUPrimitives(rp, 3, 1, 0, 0)
		sdl.EndGPURenderPass(rp)
	}
}

@(private = "file")
_run_lumen_denoise :: proc(
	cmd: ^sdl.GPUCommandBuffer,
	src_tex, scratch_tex, dst_tex, depth_tex: ^sdl.GPUTexture,
	inv_proj: matrix[4, 4]f32,
	inv_w, inv_h, full_w, full_h: f32,
	wide_rc: bool = false,
) {
	if _post_fx.lumen_denoise_pipe == nil || src_tex == nil || scratch_tex == nil || dst_tex == nil || depth_tex == nil do return
	_run_lumen_denoise_step(cmd, src_tex, scratch_tex, depth_tex, inv_proj, 1.0, inv_w, inv_h, full_w, full_h)
	_run_lumen_denoise_step(cmd, scratch_tex, dst_tex, depth_tex, inv_proj, 2.0, inv_w, inv_h, full_w, full_h)
	if wide_rc {
		_run_lumen_denoise_step(cmd, dst_tex, scratch_tex, depth_tex, inv_proj, 4.0, inv_w, inv_h, full_w, full_h)
		_run_lumen_denoise_step(cmd, scratch_tex, dst_tex, depth_tex, inv_proj, 1.0, inv_w, inv_h, full_w, full_h)
	}
}

_post_fx_resolve :: proc(
	cmd: ^sdl.GPUCommandBuffer,
	rt: ^Render_Target,
	dst_color: ^sdl.GPUTexture,
	dst_w, dst_h: u32,
	cfg: Post_FX_Config,
) {
	if cmd == nil || _gfx.device == nil || rt == nil || rt.hdr_color == nil || dst_color == nil || dst_w == 0 || dst_h == 0 {
		return
	}
	if !_post_fx_ensure_tonemap() do return

	mip_count := 0
	for i in 0 ..< BLOOM_MIP_COUNT {
		if rt.bloom_mips[i] == nil || rt.bloom_mip_w[i] == 0 || rt.bloom_mip_h[i] == 0 {
			break
		}
		mip_count += 1
	}

	bloom_wanted := cfg.bloom_enabled && cfg.bloom_intensity > 1e-4 && mip_count > 0
	bloom_active := bloom_wanted && _post_fx_ensure_bloom()
	if bloom_active {
		thresh := max(cfg.bloom_threshold, f32(0.0))
		knee := thresh * 0.5
		thresh_vec := [4]f32{thresh, thresh - knee, 2.0 * knee, 0.25 / max(knee, 1e-4)}

		// 1. Progressive 13-tap downsample pyramid from hdr_color -> mips[0..mip_count-1].
		for i in 0 ..< mip_count {
			src_tex := i == 0 ? rt.hdr_color : rt.bloom_mips[i - 1]
			src_w := i == 0 ? u32(max(rt.width, 1)) : rt.bloom_mip_w[i - 1]
			src_h := i == 0 ? u32(max(rt.height, 1)) : rt.bloom_mip_h[i - 1]

			ct := sdl.GPUColorTargetInfo{
				texture  = rt.bloom_mips[i],
				load_op  = .DONT_CARE,
				store_op = .STORE,
			}
			rp := sdl.BeginGPURenderPass(cmd, &ct, 1, nil)
			if rp == nil do continue
			sdl.BindGPUGraphicsPipeline(rp, _post_fx.down_pipe)
			smp := sdl.GPUTextureSamplerBinding{texture = src_tex, sampler = _gfx.sampler_linear}
			sdl.BindGPUFragmentSamplers(rp, 0, &smp, 1)
			ubo := _Bloom_Down_UBO{
				params    = {1.0 / f32(max(src_w, 1)), 1.0 / f32(max(src_h, 1)), i == 0 ? 1.0 : 0.0, 0.0},
				threshold = thresh_vec,
			}
			sdl.PushGPUFragmentUniformData(cmd, 0, &ubo, size_of(_Bloom_Down_UBO))
			sdl.DrawGPUPrimitives(rp, 3, 1, 0, 0)
			sdl.EndGPURenderPass(rp)
		}

		// 2. Additive 9-tap tent upsample from coarsest mip back into bloom_mips[0].
		scatter := clamp(cfg.bloom_scatter, f32(0.0), f32(1.0))
		for i := mip_count - 1; i >= 1; i -= 1 {
			src_tex := rt.bloom_mips[i]
			src_w := rt.bloom_mip_w[i]
			src_h := rt.bloom_mip_h[i]

			ct := sdl.GPUColorTargetInfo{
				texture  = rt.bloom_mips[i - 1],
				load_op  = .LOAD,
				store_op = .STORE,
			}
			rp := sdl.BeginGPURenderPass(cmd, &ct, 1, nil)
			if rp == nil do continue
			sdl.BindGPUGraphicsPipeline(rp, _post_fx.up_pipe)
			smp := sdl.GPUTextureSamplerBinding{texture = src_tex, sampler = _gfx.sampler_linear}
			sdl.BindGPUFragmentSamplers(rp, 0, &smp, 1)
			ubo := _Bloom_Up_UBO{
				params = {1.0 / f32(max(src_w, 1)), 1.0 / f32(max(src_h, 1)), scatter, 0.0},
			}
			sdl.PushGPUFragmentUniformData(cmd, 0, &ubo, size_of(_Bloom_Up_UBO))
			sdl.DrawGPUPrimitives(rp, 3, 1, 0, 0)
			sdl.EndGPURenderPass(rp)
		}
	}

	// 2b. Half-res Horizon-Based GTAO + Bent Normal + 8-step SSCS + 2-Pass Separable Cross-Bilateral Blur
	ao_wanted := cfg.ao_enabled && cfg.ao_intensity > 1e-4 && cfg.has_inv_proj &&
		rt.depth != nil && rt.ao_tex != nil && rt.ao_blur_tex != nil &&
		rt.bent_norm_tex != nil && rt.bent_norm_blur_tex != nil &&
		rt.ao_w > 0 && rt.ao_h > 0 && _gfx.sampler_nearest != nil
	ao_active := ao_wanted && _post_fx_ensure_gtao()
	sscs_on := ao_active && cfg.sscs_enabled && cfg.has_key_light
	if ao_active {
		inv_ao_w := 1.0 / f32(rt.ao_w)
		inv_ao_h := 1.0 / f32(rt.ao_h)
		full_w := f32(max(rt.width, 1))
		full_h := f32(max(rt.height, 1))
		ct_raw := [2]sdl.GPUColorTargetInfo{
			{texture = rt.ao_tex,        load_op = .DONT_CARE, store_op = .STORE},
			{texture = rt.bent_norm_tex, load_op = .DONT_CARE, store_op = .STORE},
		}
		if rp := sdl.BeginGPURenderPass(cmd, &ct_raw[0], 2, nil); rp != nil {
			sdl.BindGPUGraphicsPipeline(rp, _post_fx.gtao_pipe)
			smp := sdl.GPUTextureSamplerBinding{texture = rt.depth, sampler = _gfx.sampler_nearest}
			sdl.BindGPUFragmentSamplers(rp, 0, &smp, 1)
			ubo := _Gtao_UBO{
				inv_proj       = cfg.inv_proj,
				proj           = cfg.proj,
				params         = {inv_ao_w, inv_ao_h, clamp(cfg.ao_radius, 0.25, 4.0), clamp(cfg.ao_power, 0.5, 4.0)},
				full_size      = {full_w, full_h, 1.0 / full_w, 1.0 / full_h},
				light_dir_sscs = {cfg.key_light_view_dir.x, cfg.key_light_view_dir.y, cfg.key_light_view_dir.z, sscs_on ? 1.0 : 0.0},
			}
			sdl.PushGPUFragmentUniformData(cmd, 0, &ubo, size_of(_Gtao_UBO))
			sdl.DrawGPUPrimitives(rp, 3, 1, 0, 0)
			sdl.EndGPURenderPass(rp)
		}

		// Pass A: Horizontal cross-bilateral blur (ao_tex + bent_norm_tex -> ao_blur_tex + bent_norm_blur_tex)
		ct_blur_h := [2]sdl.GPUColorTargetInfo{
			{texture = rt.ao_blur_tex,        load_op = .DONT_CARE, store_op = .STORE},
			{texture = rt.bent_norm_blur_tex, load_op = .DONT_CARE, store_op = .STORE},
		}
		if rp := sdl.BeginGPURenderPass(cmd, &ct_blur_h[0], 2, nil); rp != nil {
			sdl.BindGPUGraphicsPipeline(rp, _post_fx.gtao_blur_pipe)
			smps := [3]sdl.GPUTextureSamplerBinding{
				{texture = rt.ao_tex,        sampler = _gfx.sampler_nearest},
				{texture = rt.depth,         sampler = _gfx.sampler_nearest},
				{texture = rt.bent_norm_tex, sampler = _gfx.sampler_nearest},
			}
			sdl.BindGPUFragmentSamplers(rp, 0, &smps[0], 3)
			ubo := _Gtao_Blur_UBO{
				inv_proj  = cfg.inv_proj,
				params    = {inv_ao_w, 0.0, 4.0, 0.0},
				full_size = {full_w, full_h, 1.0 / full_w, 1.0 / full_h},
			}
			sdl.PushGPUFragmentUniformData(cmd, 0, &ubo, size_of(_Gtao_Blur_UBO))
			sdl.DrawGPUPrimitives(rp, 3, 1, 0, 0)
			sdl.EndGPURenderPass(rp)
		}

		// Pass B: Vertical cross-bilateral blur (ao_blur_tex + bent_norm_blur_tex -> ao_tex + bent_norm_tex)
		ct_blur_v := [2]sdl.GPUColorTargetInfo{
			{texture = rt.ao_tex,        load_op = .DONT_CARE, store_op = .STORE},
			{texture = rt.bent_norm_tex, load_op = .DONT_CARE, store_op = .STORE},
		}
		if rp := sdl.BeginGPURenderPass(cmd, &ct_blur_v[0], 2, nil); rp != nil {
			sdl.BindGPUGraphicsPipeline(rp, _post_fx.gtao_blur_pipe)
			smps := [3]sdl.GPUTextureSamplerBinding{
				{texture = rt.ao_blur_tex,        sampler = _gfx.sampler_nearest},
				{texture = rt.depth,              sampler = _gfx.sampler_nearest},
				{texture = rt.bent_norm_blur_tex, sampler = _gfx.sampler_nearest},
			}
			sdl.BindGPUFragmentSamplers(rp, 0, &smps[0], 3)
			ubo := _Gtao_Blur_UBO{
				inv_proj  = cfg.inv_proj,
				params    = {0.0, inv_ao_h, 4.0, 0.0},
				full_size = {full_w, full_h, 1.0 / full_w, 1.0 / full_h},
			}
			sdl.PushGPUFragmentUniformData(cmd, 0, &ubo, size_of(_Gtao_Blur_UBO))
			sdl.DrawGPUPrimitives(rp, 3, 1, 0, 0)
			sdl.EndGPURenderPass(rp)
		}
	}

	// 2c. 3-Candidate Global Illumination Pipeline:
	//   Mode 1 (Screen_Probe_Lumen): UE5 Screen-Probe (16x16 x 64 rays + L1 SH + SDFGI cache + responsive temporal + denoise)
	//   Mode 2 (Cascaded_SDFGI):     Godot-style 360° rolling 3D clipmap + Chebyshev depth visibility (zero temporal smear)
	//   Mode 3 (Radiance_Cascades):  2-Cascade deterministic screen-space + 3D SDF intervals + SDFGI fallback (zero smear/noise)
	gi_wanted := cfg.lumen_mode >= 1 && cfg.lumen_mode <= 3 && cfg.lumen_intensity > 1e-4 &&
		cfg.has_inv_proj && cfg.has_world_xform && rt.depth != nil &&
		rt.ssgi_tex != nil && rt.ssgi_blur_tex != nil &&
		_gfx.sampler_nearest != nil && _gfx.sampler_linear != nil

	gi_active := false
	if gi_wanted {
		switch cfg.lumen_mode {
		case 1: _ = _post_fx_ensure_lumen_sp()
		case 2: _ = _post_fx_ensure_sdfgi_apply()
		case 3: _ = _post_fx_ensure_rc()
		}
		_sdf_ensure_fallback_initialized(cmd)
		_brickmap_shade_step(cmd, cfg)
		_sdfgi_step(cmd, cfg)
		sdf_near, sdf_far, rad_near, rad_far, norm_near, norm_far, sdf_u := _sdf_gpu_textures_and_uniforms()
		sdfgi_rad, sdfgi_vis, sdfgi_meta, sdfgi_orgs, sdfgi_sp := _sdfgi_gpu_textures_and_origins()
		bm_super, bm_grid, bm_geom, bm_rad, bm_u := _brickmap_gpu_buffers_and_uniforms()
		if sdf_near != nil && sdf_far != nil && rad_near != nil && rad_far != nil &&
		   norm_near != nil && norm_far != nil && sdfgi_rad != nil && sdfgi_vis != nil && sdfgi_meta != nil &&
		   bm_super != nil && bm_grid != nil && bm_geom != nil && bm_rad != nil {
			ao_w_u := max(rt.ao_w, 1)
			ao_h_u := max(rt.ao_h, 1)
			ao_w := f32(ao_w_u)
			ao_h := f32(ao_h_u)
			full_w := f32(max(rt.width, 1))
			full_h := f32(max(rt.height, 1))
			n_emit := clamp(cfg.emitter_count, 0, LUMEN_MAX_EMITTERS)
			max_trace := clamp(cfg.lumen_max_trace_m > 0 ? cfg.lumen_max_trace_m : 20.0, 4.0, 64.0)
			bm_ro4 := [4]^sdl.GPUBuffer{bm_super, bm_grid, bm_geom, bm_rad}
			bm_ro3 := [3]^sdl.GPUBuffer{bm_super, bm_grid, bm_geom}

			switch cfg.lumen_mode {
			case 1: // Screen-Probe Lumen
				if rt.sp_pos_tex != nil && rt.sp_norm_tex != nil && rt.sp_rad_tex != nil && rt.sp_sh_tex != nil &&
				   rt.sp_prev_pos_tex != nil && rt.sp_prev_norm_tex != nil && rt.sp_prev_rad_tex != nil &&
				   rt.lumen_hist_tex != nil && rt.lumen_hist_next_tex != nil &&
				   _post_fx.lumen_sp_trace_pipe != nil && _post_fx.lumen_sp_filter_pipe != nil &&
				   _post_fx.lumen_sp_gather_pipe != nil && _post_fx.lumen_temporal_pipe != nil {
					sp_cols := max(rt.sp_cols, 1)
					sp_rows := max(rt.sp_rows, 1)
					if !rt.lumen_has_history {
						rt.sp_has_prev = false
					}
					prev_ok := rt.sp_has_prev
					fallback_white := _gfx.white_tex != nil ? _gfx.white_tex.gpu : rt.hdr_color
					prev_pos_t  := prev_ok ? rt.sp_prev_pos_tex  : fallback_white
					prev_norm_t := prev_ok ? rt.sp_prev_norm_tex : fallback_white
					prev_rad_t  := prev_ok ? rt.sp_prev_rad_tex  : fallback_white

					// Pass 1: Place 2-layer screen probes (uniform + adaptive) + trace 64 importance-sampled upper-hemisphere rays
					out1 := [3]sdl.GPUStorageTextureReadWriteBinding{
						{texture = rt.sp_pos_tex,  layer = 0, mip_level = 0, cycle = true},
						{texture = rt.sp_norm_tex, layer = 0, mip_level = 0, cycle = true},
						{texture = rt.sp_rad_tex,  layer = 0, mip_level = 0, cycle = true},
					}
					if cp := sdl.BeginGPUComputePass(cmd, &out1[0], 3, nil, 0); cp != nil {
						sdl.BindGPUComputePipeline(cp, _post_fx.lumen_sp_trace_pipe)
						smps := [13]sdl.GPUTextureSamplerBinding{
							{texture = rt.hdr_color, sampler = _gfx.sampler_linear},
							{texture = rt.depth,     sampler = _gfx.sampler_nearest},
							{texture = sdf_near,     sampler = _gfx.sampler_linear},
							{texture = sdf_far,      sampler = _gfx.sampler_linear},
							{texture = rad_near,     sampler = _gfx.sampler_linear},
							{texture = rad_far,      sampler = _gfx.sampler_linear},
							{texture = norm_near,    sampler = _gfx.sampler_linear},
							{texture = norm_far,     sampler = _gfx.sampler_linear},
							{texture = sdfgi_rad,    sampler = _gfx.sampler_linear},
							{texture = sdfgi_meta,   sampler = _gfx.sampler_nearest},
							{texture = prev_pos_t,   sampler = _gfx.sampler_nearest},
							{texture = prev_norm_t,  sampler = _gfx.sampler_nearest},
							{texture = prev_rad_t,   sampler = _gfx.sampler_nearest},
						}
						sdl.BindGPUComputeSamplers(cp, 0, &smps[0], 13)
						sdl.BindGPUComputeStorageBuffers(cp, 0, &bm_ro4[0], 4)
						ubo1 := _Lumen_SP_Trace_UBO{
							inv_proj             = cfg.inv_proj,
							inv_view             = cfg.inv_view,
							view_proj            = cfg.view_proj,
							sp_grid_info         = {f32(sp_cols), f32(sp_rows), f32(rt.lumen_frame_idx & 255), max_trace},
							full_size            = {full_w, full_h, 1.0 / full_w, 1.0 / full_h},
							sdf_info             = sdf_u.sdf_info,
							sdf_near_origin_step = sdf_u.sdf_near_origin_step,
							sdf_far_origin_step  = sdf_u.sdf_far_origin_step,
							bm_origin_voxel      = bm_u.bm_origin_voxel,
							bm_info              = bm_u.bm_info,
							sdfgi_origin_cell    = sdfgi_orgs,
							sdfgi_spacings       = {sdfgi_sp[0], sdfgi_sp[1], 0.0, 0.0},
							sky_top              = {cfg.sky_top.x, cfg.sky_top.y, cfg.sky_top.z, cfg.void_mode ? 1.0 : 0.0},
							sky_horizon          = {cfg.sky_horizon.x, cfg.sky_horizon.y, cfg.sky_horizon.z, 0.0},
							cam_pos              = {cfg.cam_pos.x, cfg.cam_pos.y, cfg.cam_pos.z, 0.0},
							prev_view_proj       = rt.lumen_prev_view_proj,
							prev_info            = {prev_ok ? 1.0 : 0.0, f32(n_emit), f32(sp_rows), 0.0},
							emitters             = cfg.emitters,
						}
						sdl.PushGPUComputeUniformData(cmd, 0, &ubo1, size_of(_Lumen_SP_Trace_UBO))
						sdl.DispatchGPUCompute(cp, sp_cols, sp_rows * 2, 1)
						sdl.EndGPUComputePass(cp)
					}

					// Pass 2: Hit-distance parallax-corrected 3x3 spatial neighbor reuse + upper-hemisphere L1 SH projection
					out2 := [1]sdl.GPUStorageTextureReadWriteBinding{
						{texture = rt.sp_sh_tex, layer = 0, mip_level = 0, cycle = true},
					}
					if cp := sdl.BeginGPUComputePass(cmd, &out2[0], 1, nil, 0); cp != nil {
						sdl.BindGPUComputePipeline(cp, _post_fx.lumen_sp_filter_pipe)
						smps := [3]sdl.GPUTextureSamplerBinding{
							{texture = rt.sp_pos_tex,  sampler = _gfx.sampler_nearest},
							{texture = rt.sp_norm_tex, sampler = _gfx.sampler_nearest},
							{texture = rt.sp_rad_tex,  sampler = _gfx.sampler_nearest},
						}
						sdl.BindGPUComputeSamplers(cp, 0, &smps[0], 3)
						ubo2 := _Lumen_SP_Filter_UBO{sp_dims = {f32(sp_cols), f32(sp_rows), f32(sp_rows * 2), 0.0}}
						sdl.PushGPUComputeUniformData(cmd, 0, &ubo2, size_of(_Lumen_SP_Filter_UBO))
						sdl.DispatchGPUCompute(cp, sp_cols, sp_rows * 2, 1)
						sdl.EndGPUComputePass(cp)
					}

					// Pass 3: Jittered 2-layer adaptive SH gather (bent-normal Geomerics) + dynamic 360 emitters -> rt.ssgi_tex
					bent_tex := ao_active ? rt.bent_norm_tex : fallback_white
					ct_g := sdl.GPUColorTargetInfo{texture = rt.ssgi_tex, load_op = .DONT_CARE, store_op = .STORE}
					if rp := sdl.BeginGPURenderPass(cmd, &ct_g, 1, nil); rp != nil {
						sdl.BindGPUGraphicsPipeline(rp, _post_fx.lumen_sp_gather_pipe)
						smps := [10]sdl.GPUTextureSamplerBinding{
							{texture = rt.depth,       sampler = _gfx.sampler_nearest},
							{texture = rt.sp_pos_tex,  sampler = _gfx.sampler_nearest},
							{texture = rt.sp_norm_tex, sampler = _gfx.sampler_nearest},
							{texture = rt.sp_sh_tex,   sampler = _gfx.sampler_nearest},
							{texture = sdfgi_rad,      sampler = _gfx.sampler_linear},
							{texture = sdfgi_vis,      sampler = _gfx.sampler_linear},
							{texture = sdfgi_meta,     sampler = _gfx.sampler_nearest},
							{texture = sdf_near,       sampler = _gfx.sampler_linear},
							{texture = sdf_far,        sampler = _gfx.sampler_linear},
							{texture = bent_tex,       sampler = _gfx.sampler_linear},
						}
						sdl.BindGPUFragmentSamplers(rp, 0, &smps[0], 10)
						sdl.BindGPUFragmentStorageBuffers(rp, 0, &bm_ro3[0], 3)
						ubo3 := _Lumen_SP_Gather_UBO{
							inv_proj             = cfg.inv_proj,
							inv_view             = cfg.inv_view,
							view_proj            = cfg.view_proj,
							grid_info            = {ao_w, ao_h, f32(sp_cols), f32(sp_rows)},
							full_size            = {full_w, full_h, 1.0 / full_w, 1.0 / full_h},
							sdf_info             = sdf_u.sdf_info,
							sdf_near_origin_step = sdf_u.sdf_near_origin_step,
							sdf_far_origin_step  = sdf_u.sdf_far_origin_step,
							bm_origin_voxel      = bm_u.bm_origin_voxel,
							bm_info              = bm_u.bm_info,
							sdfgi_origin_cell    = sdfgi_orgs,
							sdfgi_spacings       = {sdfgi_sp[0], sdfgi_sp[1], 0.0, 0.0},
							gi_params            = {f32(n_emit), f32(rt.lumen_frame_idx & 255), ao_active ? 1.0 : 0.0, 0.0},
							cam_pos              = {cfg.cam_pos.x, cfg.cam_pos.y, cfg.cam_pos.z, 0.0},
							emitters             = cfg.emitters,
						}
						sdl.PushGPUFragmentUniformData(cmd, 0, &ubo3, size_of(_Lumen_SP_Gather_UBO))
						sdl.DrawGPUPrimitives(rp, 3, 1, 0, 0)
						sdl.EndGPURenderPass(rp)
					}

					// Pass 4: Responsive temporal stabilization + variance clamp
					ct_temp := sdl.GPUColorTargetInfo{texture = rt.lumen_hist_next_tex, load_op = .DONT_CARE, store_op = .STORE}
					if rp := sdl.BeginGPURenderPass(cmd, &ct_temp, 1, nil); rp != nil {
						sdl.BindGPUGraphicsPipeline(rp, _post_fx.lumen_temporal_pipe)
						hist_tex := rt.lumen_has_history ? rt.lumen_hist_tex : fallback_white
						smps := [3]sdl.GPUTextureSamplerBinding{
							{texture = rt.ssgi_tex, sampler = _gfx.sampler_nearest},
							{texture = hist_tex,    sampler = _gfx.sampler_linear},
							{texture = rt.depth,    sampler = _gfx.sampler_nearest},
						}
						sdl.BindGPUFragmentSamplers(rp, 0, &smps[0], 3)
						t_ubo := _Lumen_Temporal_UBO{
							inv_proj       = cfg.inv_proj,
							inv_view       = cfg.inv_view,
							prev_view_proj = rt.lumen_prev_view_proj,
							params         = {clamp(cfg.lumen_temporal_blend, 0.0, 0.85), rt.lumen_has_history ? 1.0 : 0.0, 1.0 / ao_w, 1.0 / ao_h},
							full_size      = {full_w, full_h, 1.0 / full_w, 1.0 / full_h},
						}
						sdl.PushGPUFragmentUniformData(cmd, 0, &t_ubo, size_of(_Lumen_Temporal_UBO))
						sdl.DrawGPUPrimitives(rp, 3, 1, 0, 0)
						sdl.EndGPURenderPass(rp)
					}
					rt.lumen_hist_tex, rt.lumen_hist_next_tex = rt.lumen_hist_next_tex, rt.lumen_hist_tex
					_run_lumen_denoise(cmd, rt.lumen_hist_tex, rt.ssgi_blur_tex, rt.ssgi_tex, rt.depth, cfg.inv_proj, 1.0 / ao_w, 1.0 / ao_h, full_w, full_h)
					rt.sp_pos_tex,  rt.sp_prev_pos_tex  = rt.sp_prev_pos_tex,  rt.sp_pos_tex
					rt.sp_norm_tex, rt.sp_prev_norm_tex = rt.sp_prev_norm_tex, rt.sp_norm_tex
					rt.sp_rad_tex,  rt.sp_prev_rad_tex  = rt.sp_prev_rad_tex,  rt.sp_rad_tex
					rt.sp_has_prev = true
					rt.lumen_has_history = true
					rt.lumen_prev_view_proj = cfg.view_proj
					rt.lumen_frame_idx += 1
					gi_active = true
				}

			case 2: // Godot-style Cascaded SDFGI (no temporal history -> 0 smear)
				if _post_fx.sdfgi_apply_pipe != nil {
					ct_s := sdl.GPUColorTargetInfo{texture = rt.ssgi_tex, load_op = .DONT_CARE, store_op = .STORE}
					if rp := sdl.BeginGPURenderPass(cmd, &ct_s, 1, nil); rp != nil {
						sdl.BindGPUGraphicsPipeline(rp, _post_fx.sdfgi_apply_pipe)
						smps := [6]sdl.GPUTextureSamplerBinding{
							{texture = rt.depth,     sampler = _gfx.sampler_nearest},
							{texture = sdfgi_rad,    sampler = _gfx.sampler_linear},
							{texture = sdfgi_vis,    sampler = _gfx.sampler_linear},
							{texture = sdfgi_meta,   sampler = _gfx.sampler_nearest},
							{texture = sdf_near,     sampler = _gfx.sampler_linear},
							{texture = sdf_far,      sampler = _gfx.sampler_linear},
						}
						sdl.BindGPUFragmentSamplers(rp, 0, &smps[0], 6)
						sdl.BindGPUFragmentStorageBuffers(rp, 0, &bm_ro4[0], 4)
						ubo_s := _SDFGI_Apply_UBO{
							inv_proj             = cfg.inv_proj,
							inv_view             = cfg.inv_view,
							view_proj            = cfg.view_proj,
							full_size            = {full_w, full_h, 1.0 / full_w, 1.0 / full_h},
							origin_cell          = sdfgi_orgs,
							spacings             = {sdfgi_sp[0], sdfgi_sp[1], ao_w, ao_h},
							sdf_info             = sdf_u.sdf_info,
							sdf_near_origin_step = sdf_u.sdf_near_origin_step,
							sdf_far_origin_step  = sdf_u.sdf_far_origin_step,
							bm_origin_voxel      = bm_u.bm_origin_voxel,
							bm_info              = bm_u.bm_info,
							gi_params            = {f32(n_emit), 0.11, 0.04, f32(rt.lumen_frame_idx & 255)},
							cam_pos              = {cfg.cam_pos.x, cfg.cam_pos.y, cfg.cam_pos.z, 0.0},
							emitters             = cfg.emitters,
						}
						sdl.PushGPUFragmentUniformData(cmd, 0, &ubo_s, size_of(_SDFGI_Apply_UBO))
						sdl.DrawGPUPrimitives(rp, 3, 1, 0, 0)
						sdl.EndGPURenderPass(rp)
					}
					_run_lumen_denoise(cmd, rt.ssgi_tex, rt.ssgi_blur_tex, rt.ssgi_tex, rt.depth, cfg.inv_proj, 1.0 / ao_w, 1.0 / ao_h, full_w, full_h)
					rt.sp_has_prev = false
					rt.lumen_has_history = false
					rt.lumen_frame_idx += 1
					gi_active = true
				}

			case 3: // Hybrid Screen-Space Radiance Cascades (zero smear/noise)
				if rt.lumen_hist_tex != nil && rt.lumen_hist_next_tex != nil &&
				   _post_fx.rc_cascade_pipe != nil && _post_fx.rc_resolve_pipe != nil {
					white_gpu := _gfx.white_tex != nil ? _gfx.white_tex.gpu : rt.hdr_color

					rc_gx := max((u32(ao_w) + 7) / 8, 1)
					rc_gy := max((u32(ao_h) + 7) / 8, 1)

					// Cascade 1: far interval [depth_split, max_trace] -> rt.lumen_hist_next_tex (8x8 compute)
					c1_rw := sdl.GPUStorageTextureReadWriteBinding{texture = rt.lumen_hist_next_tex, cycle = true}
					if cp := sdl.BeginGPUComputePass(cmd, &c1_rw, 1, nil, 0); cp != nil {
						sdl.BindGPUComputePipeline(cp, _post_fx.rc_cascade_pipe)
						smps := [11]sdl.GPUTextureSamplerBinding{
							{texture = rt.hdr_color, sampler = _gfx.sampler_linear},
							{texture = rt.depth,     sampler = _gfx.sampler_nearest},
							{texture = white_gpu,    sampler = _gfx.sampler_nearest},
							{texture = sdf_near,     sampler = _gfx.sampler_linear},
							{texture = sdf_far,      sampler = _gfx.sampler_linear},
							{texture = rad_near,     sampler = _gfx.sampler_linear},
							{texture = rad_far,      sampler = _gfx.sampler_linear},
							{texture = norm_near,    sampler = _gfx.sampler_linear},
							{texture = norm_far,     sampler = _gfx.sampler_linear},
							{texture = sdfgi_rad,    sampler = _gfx.sampler_linear},
							{texture = sdfgi_meta,   sampler = _gfx.sampler_nearest},
						}
						sdl.BindGPUComputeSamplers(cp, 0, &smps[0], 11)
						sdl.BindGPUComputeStorageBuffers(cp, 0, &bm_ro4[0], 4)
						ubo_c1 := _RC_Cascade_UBO{
							inv_proj             = cfg.inv_proj,
							inv_view             = cfg.inv_view,
							view_proj            = cfg.view_proj,
							grid_info            = {ao_w, ao_h, 1.0 / ao_w, 1.0 / ao_h},
							full_size            = {full_w, full_h, 1.0 / full_w, 1.0 / full_h},
							rc_params            = {1.0, 8.0, 1.20, max_trace},
							sdf_info             = sdf_u.sdf_info,
							sdf_near_origin_step = sdf_u.sdf_near_origin_step,
							sdf_far_origin_step  = sdf_u.sdf_far_origin_step,
							bm_origin_voxel      = bm_u.bm_origin_voxel,
							bm_info              = bm_u.bm_info,
							sdfgi_origin_cell    = sdfgi_orgs,
							sdfgi_spacings       = {sdfgi_sp[0], sdfgi_sp[1], 0.0, 0.0},
							sky_top              = {cfg.sky_top.x, cfg.sky_top.y, cfg.sky_top.z, cfg.void_mode ? 1.0 : 0.0},
							sky_horizon          = {cfg.sky_horizon.x, cfg.sky_horizon.y, cfg.sky_horizon.z, 0.0},
							cam_pos              = {cfg.cam_pos.x, cfg.cam_pos.y, cfg.cam_pos.z, 0.0},
						}
						sdl.PushGPUComputeUniformData(cmd, 0, &ubo_c1, size_of(_RC_Cascade_UBO))
						sdl.DispatchGPUCompute(cp, rc_gx, rc_gy, 1)
						sdl.EndGPUComputePass(cp)
					}

					// Cascade 0: depth-scaled near interval -> rt.lumen_hist_tex (merges C1, 8x8 compute)
					c0_rw := sdl.GPUStorageTextureReadWriteBinding{texture = rt.lumen_hist_tex, cycle = true}
					if cp := sdl.BeginGPUComputePass(cmd, &c0_rw, 1, nil, 0); cp != nil {
						sdl.BindGPUComputePipeline(cp, _post_fx.rc_cascade_pipe)
						smps := [11]sdl.GPUTextureSamplerBinding{
							{texture = rt.hdr_color,           sampler = _gfx.sampler_linear},
							{texture = rt.depth,               sampler = _gfx.sampler_nearest},
							{texture = rt.lumen_hist_next_tex, sampler = _gfx.sampler_nearest},
							{texture = sdf_near,               sampler = _gfx.sampler_linear},
							{texture = sdf_far,                sampler = _gfx.sampler_linear},
							{texture = rad_near,               sampler = _gfx.sampler_linear},
							{texture = rad_far,                sampler = _gfx.sampler_linear},
							{texture = norm_near,              sampler = _gfx.sampler_linear},
							{texture = norm_far,               sampler = _gfx.sampler_linear},
							{texture = sdfgi_rad,              sampler = _gfx.sampler_linear},
							{texture = sdfgi_meta,             sampler = _gfx.sampler_nearest},
						}
						sdl.BindGPUComputeSamplers(cp, 0, &smps[0], 11)
						sdl.BindGPUComputeStorageBuffers(cp, 0, &bm_ro4[0], 4)
						ubo_c0 := _RC_Cascade_UBO{
							inv_proj             = cfg.inv_proj,
							inv_view             = cfg.inv_view,
							view_proj            = cfg.view_proj,
							grid_info            = {ao_w, ao_h, 1.0 / ao_w, 1.0 / ao_h},
							full_size            = {full_w, full_h, 1.0 / full_w, 1.0 / full_h},
							rc_params            = {0.0, 4.0, 0.08, 1.20},
							sdf_info             = sdf_u.sdf_info,
							sdf_near_origin_step = sdf_u.sdf_near_origin_step,
							sdf_far_origin_step  = sdf_u.sdf_far_origin_step,
							bm_origin_voxel      = bm_u.bm_origin_voxel,
							bm_info              = bm_u.bm_info,
							sdfgi_origin_cell    = sdfgi_orgs,
							sdfgi_spacings       = {sdfgi_sp[0], sdfgi_sp[1], 0.0, 0.0},
							sky_top              = {cfg.sky_top.x, cfg.sky_top.y, cfg.sky_top.z, cfg.void_mode ? 1.0 : 0.0},
							sky_horizon          = {cfg.sky_horizon.x, cfg.sky_horizon.y, cfg.sky_horizon.z, 0.0},
							cam_pos              = {cfg.cam_pos.x, cfg.cam_pos.y, cfg.cam_pos.z, 0.0},
						}
						sdl.PushGPUComputeUniformData(cmd, 0, &ubo_c0, size_of(_RC_Cascade_UBO))
						sdl.DispatchGPUCompute(cp, rc_gx, rc_gy, 1)
						sdl.EndGPUComputePass(cp)
					}

					// Pass 3: Resolve Cascade 0 -> rt.ssgi_tex
					ct_r := sdl.GPUColorTargetInfo{texture = rt.ssgi_tex, load_op = .DONT_CARE, store_op = .STORE}
					if rp := sdl.BeginGPURenderPass(cmd, &ct_r, 1, nil); rp != nil {
						sdl.BindGPUGraphicsPipeline(rp, _post_fx.rc_resolve_pipe)
						smps := [7]sdl.GPUTextureSamplerBinding{
							{texture = rt.depth,          sampler = _gfx.sampler_nearest},
							{texture = rt.lumen_hist_tex, sampler = _gfx.sampler_nearest},
							{texture = sdfgi_rad,         sampler = _gfx.sampler_linear},
							{texture = sdfgi_vis,         sampler = _gfx.sampler_linear},
							{texture = sdfgi_meta,        sampler = _gfx.sampler_nearest},
							{texture = sdf_near,          sampler = _gfx.sampler_linear},
							{texture = sdf_far,           sampler = _gfx.sampler_linear},
						}
						sdl.BindGPUFragmentSamplers(rp, 0, &smps[0], 7)
						sdl.BindGPUFragmentStorageBuffers(rp, 0, &bm_ro3[0], 3)
						ubo_r := _RC_Resolve_UBO{
							inv_proj             = cfg.inv_proj,
							inv_view             = cfg.inv_view,
							view_proj            = cfg.view_proj,
							grid_info            = {ao_w, ao_h, 1.0 / ao_w, 1.0 / ao_h},
							full_size            = {full_w, full_h, 1.0 / full_w, 1.0 / full_h},
							sdf_info             = sdf_u.sdf_info,
							sdf_near_origin_step = sdf_u.sdf_near_origin_step,
							sdf_far_origin_step  = sdf_u.sdf_far_origin_step,
							bm_origin_voxel      = bm_u.bm_origin_voxel,
							bm_info              = bm_u.bm_info,
							sdfgi_origin_cell    = sdfgi_orgs,
							sdfgi_spacings       = {sdfgi_sp[0], sdfgi_sp[1], 0.0, 0.0},
							gi_params            = {f32(n_emit), 0.0, 0.0, 0.0},
							cam_pos              = {cfg.cam_pos.x, cfg.cam_pos.y, cfg.cam_pos.z, 0.0},
							emitters             = cfg.emitters,
						}
						sdl.PushGPUFragmentUniformData(cmd, 0, &ubo_r, size_of(_RC_Resolve_UBO))
						sdl.DrawGPUPrimitives(rp, 3, 1, 0, 0)
						sdl.EndGPURenderPass(rp)
					}

					_run_lumen_denoise(cmd, rt.ssgi_tex, rt.ssgi_blur_tex, rt.ssgi_tex, rt.depth, cfg.inv_proj, 1.0 / ao_w, 1.0 / ao_h, full_w, full_h, wide_rc = false)
					rt.sp_has_prev = false
					rt.lumen_has_history = false
					rt.lumen_frame_idx += 1
					gi_active = true
				}
			}
		}
	} else {
		rt.sp_has_prev = false
		rt.lumen_has_history = false
	}

	// 3. Final composite + Normal+Depth-Bilateral AO/SSCS/GI Upsample + HDR Emissive Protect + Tonemap -> sRGB
	ct := sdl.GPUColorTargetInfo{
		texture  = dst_color,
		load_op  = .DONT_CARE,
		store_op = .STORE,
	}
	rp := sdl.BeginGPURenderPass(cmd, &ct, 1, nil)
	if rp == nil do return
	sdl.BindGPUGraphicsPipeline(rp, _post_fx.comp_pipe)
	bloom_tex := bloom_active ? rt.bloom_mips[0] : (_gfx.white_tex != nil ? _gfx.white_tex.gpu : rt.hdr_color)
	ao_tex := ao_active ? rt.ao_tex : (_gfx.white_tex != nil ? _gfx.white_tex.gpu : rt.hdr_color)
	ssr_active := cfg.has_inv_proj && cfg.tonemap_enabled && rt.depth != nil && rt.albedo_tex != nil
	depth_tex := ((ao_active || gi_active || ssr_active) && rt.depth != nil) ? rt.depth : (_gfx.white_tex != nil ? _gfx.white_tex.gpu : rt.hdr_color)
	gi_tex := gi_active ? rt.ssgi_tex : (_gfx.white_tex != nil ? _gfx.white_tex.gpu : rt.hdr_color)
	gi_w := f32(max(rt.ao_w, 1))
	gi_h := f32(max(rt.ao_h, 1))
	gi_int := gi_active ? clamp(cfg.lumen_intensity, 0.0, 2.5) : f32(0.0)
	ao_smp := ao_active ? _gfx.sampler_nearest : _gfx.sampler_linear
	depth_smp := _gfx.sampler_nearest != nil ? _gfx.sampler_nearest : _gfx.sampler_linear
	gi_smp := gi_active ? _gfx.sampler_nearest : _gfx.sampler_linear
	albedo_tex := rt.albedo_tex != nil ? rt.albedo_tex : (_gfx.white_tex != nil ? _gfx.white_tex.gpu : rt.hdr_color)
	bindings := [6]sdl.GPUTextureSamplerBinding{
		{texture = rt.hdr_color, sampler = _gfx.sampler_linear},
		{texture = bloom_tex, sampler = _gfx.sampler_linear},
		{texture = ao_tex, sampler = ao_smp},
		{texture = depth_tex, sampler = depth_smp},
		{texture = gi_tex, sampler = gi_smp},
		{texture = albedo_tex, sampler = depth_smp},
	}
	sdl.BindGPUFragmentSamplers(rp, 0, &bindings[0], 6)
	ao_w := f32(max(rt.ao_w, 1))
	ao_h := f32(max(rt.ao_h, 1))
	comp_ubo := _Composite_UBO{
		inv_proj = cfg.inv_proj,
		proj     = cfg.proj,
		params = {
			cfg.exposure > 0 ? cfg.exposure : 1.0,
			max(cfg.bloom_intensity, f32(0.0)),
			cfg.tonemap_enabled ? 1.0 : 0.0,
			bloom_active ? 1.0 : 0.0,
		},
		ao_params = {
			ao_active ? 1.0 : 0.0,
			clamp(cfg.ao_intensity, 0.0, 2.0),
			clamp(cfg.ao_power > 0 ? cfg.ao_power : 1.6, 0.25, 4.0),
			sscs_on ? 1.0 : 0.0,
		},
		depth_params = {
			1.0 / ao_w,
			1.0 / ao_h,
			ao_w,
			ao_h,
		},
		ssgi_params = {
			gi_active ? 1.0 : 0.0,
			gi_int,
			ssr_active ? 1.0 : 0.0,
			0.0,
		},
		gi_depth_params = {
			1.0 / gi_w,
			1.0 / gi_h,
			gi_w,
			gi_h,
		},
		sharp_params = {
			1.0 / f32(max(rt.width, 1)),
			1.0 / f32(max(rt.height, 1)),
			clamp(cfg.sharpen_strength, 0.0, 1.0),
			f32(cfg.tonemap_mode),
		},
	}
	sdl.PushGPUFragmentUniformData(cmd, 0, &comp_ubo, size_of(_Composite_UBO))
	sdl.DrawGPUPrimitives(rp, 3, 1, 0, 0)
	sdl.EndGPURenderPass(rp)
}
