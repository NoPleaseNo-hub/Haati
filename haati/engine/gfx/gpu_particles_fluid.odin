// Screen-Space Fluid Rendering (SSFR) for `.Liquid` GPU VFX particles:
// renders flowing liquids / Portal-2-style cohesive gels as ONE continuous glossy
// surface (hardware D32 + linear R32F depth splat -> half-res additive thickness/tint ->
// separable narrow-range bilateral depth blur -> smooth normal + Beer-Lambert absorption
// + depth-guarded refraction + Fresnel probe reflection + GGX specular).
// Zero GPU passes & zero RT memory when no `.Liquid` emitter is active!
package gfx

import "core:math/linalg"
import sdl "vendor:sdl3"

when ODIN_OS == .Darwin {
	_VFX_FLUID_DEPTH_VERT_SPV : []u8 = nil
	_VFX_FLUID_DEPTH_VERT_MSL := #load("shaders/compiled/vfx_fluid_depth.vert.msl")
	_VFX_FLUID_DEPTH_FRAG_SPV : []u8 = nil
	_VFX_FLUID_DEPTH_FRAG_MSL := #load("shaders/compiled/vfx_fluid_depth.frag.msl")
	_VFX_FLUID_THICK_VERT_SPV : []u8 = nil
	_VFX_FLUID_THICK_VERT_MSL := #load("shaders/compiled/vfx_fluid_thick.vert.msl")
	_VFX_FLUID_THICK_FRAG_SPV : []u8 = nil
	_VFX_FLUID_THICK_FRAG_MSL := #load("shaders/compiled/vfx_fluid_thick.frag.msl")
	_VFX_FLUID_BLUR_FRAG_SPV  : []u8 = nil
	_VFX_FLUID_BLUR_FRAG_MSL  := #load("shaders/compiled/vfx_fluid_blur.frag.msl")
	_VFX_FLUID_SHADE_FRAG_SPV : []u8 = nil
	_VFX_FLUID_SHADE_FRAG_MSL := #load("shaders/compiled/vfx_fluid_shade.frag.msl")
} else {
	_VFX_FLUID_DEPTH_VERT_SPV := #load("shaders/compiled/vfx_fluid_depth.vert.spv")
	_VFX_FLUID_DEPTH_VERT_MSL : []u8 = nil
	_VFX_FLUID_DEPTH_FRAG_SPV := #load("shaders/compiled/vfx_fluid_depth.frag.spv")
	_VFX_FLUID_DEPTH_FRAG_MSL : []u8 = nil
	_VFX_FLUID_THICK_VERT_SPV := #load("shaders/compiled/vfx_fluid_thick.vert.spv")
	_VFX_FLUID_THICK_VERT_MSL : []u8 = nil
	_VFX_FLUID_THICK_FRAG_SPV := #load("shaders/compiled/vfx_fluid_thick.frag.spv")
	_VFX_FLUID_THICK_FRAG_MSL : []u8 = nil
	_VFX_FLUID_BLUR_FRAG_SPV  := #load("shaders/compiled/vfx_fluid_blur.frag.spv")
	_VFX_FLUID_BLUR_FRAG_MSL  : []u8 = nil
	_VFX_FLUID_SHADE_FRAG_SPV := #load("shaders/compiled/vfx_fluid_shade.frag.spv")
	_VFX_FLUID_SHADE_FRAG_MSL : []u8 = nil
}

@(private = "file")
_Fluid_Vert_UBO :: struct {
	view:      matrix[4, 4]f32,
	proj:      matrix[4, 4]f32,
	list_info: [4]f32, // x = list_offset, y = radius_scale
}

@(private = "file")
_Fluid_Depth_UBO :: struct {
	proj:    matrix[4, 4]f32,
	inv_res: [4]f32,
}

@(private = "file")
_Fluid_Blur_UBO :: struct {
	dir_params:  [4]f32, // xy = dir, zw = 1/w, 1/h
	blur_params: [4]f32, // x = proj_x_scale, y = world_radius, z = depth_thresh, w = max_px_radius
}

@(private = "file")
_Fluid_Shade_UBO :: struct {
	inv_proj:       matrix[4, 4]f32,
	inv_view:       matrix[4, 4]f32,
	inv_res_params: [4]f32, // xy = 1/w, 1/h, z = refract_strength, w = probe_slot
	sun_dir_amb:    [4]f32,
	sun_col_gel:    [4]f32,
	sky_top:        [4]f32,
	sky_horizon:    [4]f32,
}

@(private = "file")
_vfx_fluid: struct {
	depth_pipe: ^sdl.GPUGraphicsPipeline,
	thick_pipe: ^sdl.GPUGraphicsPipeline,
	blur_pipe:  ^sdl.GPUGraphicsPipeline,
	shade_pipe: ^sdl.GPUGraphicsPipeline,
}

@(private)
_vfx_fluid_depth_format :: #force_inline proc() -> sdl.GPUTextureFormat {
	return _gfx.fluid_depth_format != .INVALID ? _gfx.fluid_depth_format : .R16_FLOAT
}

@(private)
_vfx_fluid_ensure_pipes :: proc() -> bool {
	if _vfx_fluid.depth_pipe != nil && _vfx_fluid.thick_pipe != nil &&
	   _vfx_fluid.blur_pipe != nil && _vfx_fluid.shade_pipe != nil {
		return true
	}
	if _gfx.device == nil do return false
	fs_vert := _post_fx_ensure_vert()
	if fs_vert == nil do return false

	depth_fmt := _vfx_fluid_depth_format()

	if _vfx_fluid.depth_pipe == nil {
		vs := _create_shader(.VERTEX, 0, 1, _VFX_FLUID_DEPTH_VERT_SPV, _VFX_FLUID_DEPTH_VERT_MSL, 2)
		fs := _create_shader(.FRAGMENT, 1, 1, _VFX_FLUID_DEPTH_FRAG_SPV, _VFX_FLUID_DEPTH_FRAG_MSL)
		if vs != nil && fs != nil {
			ct := sdl.GPUColorTargetDescription{format = depth_fmt}
			_vfx_fluid.depth_pipe = sdl.CreateGPUGraphicsPipeline(_gfx.device, sdl.GPUGraphicsPipelineCreateInfo{
				vertex_shader     = vs,
				fragment_shader   = fs,
				primitive_type    = .TRIANGLELIST,
				rasterizer_state  = {fill_mode = .FILL, cull_mode = .NONE},
				multisample_state = {sample_count = ._1},
				depth_stencil_state = {
					enable_depth_test  = true,
					enable_depth_write = true,
					compare_op         = .LESS_OR_EQUAL,
				},
				target_info = {
					color_target_descriptions = &ct,
					num_color_targets         = 1,
					depth_stencil_format      = _depth_format(),
					has_depth_stencil_target  = true,
				},
			})
		}
		if vs != nil do sdl.ReleaseGPUShader(_gfx.device, vs)
		if fs != nil do sdl.ReleaseGPUShader(_gfx.device, fs)
	}

	if _vfx_fluid.thick_pipe == nil {
		vs := _create_shader(.VERTEX, 0, 1, _VFX_FLUID_THICK_VERT_SPV, _VFX_FLUID_THICK_VERT_MSL, 2)
		fs := _create_shader(.FRAGMENT, 1, 1, _VFX_FLUID_THICK_FRAG_SPV, _VFX_FLUID_THICK_FRAG_MSL)
		if vs != nil && fs != nil {
			ct := sdl.GPUColorTargetDescription{
				format = _gfx.hdr_format,
				blend_state = {
					enable_blend          = true,
					src_color_blendfactor = .ONE,
					dst_color_blendfactor = .ONE,
					color_blend_op        = .ADD,
					src_alpha_blendfactor = .ONE,
					dst_alpha_blendfactor = .ONE,
					alpha_blend_op        = .ADD,
				},
			}
			_vfx_fluid.thick_pipe = sdl.CreateGPUGraphicsPipeline(_gfx.device, sdl.GPUGraphicsPipelineCreateInfo{
				vertex_shader     = vs,
				fragment_shader   = fs,
				primitive_type    = .TRIANGLELIST,
				rasterizer_state  = {fill_mode = .FILL, cull_mode = .NONE},
				multisample_state = {sample_count = ._1},
				target_info = {
					color_target_descriptions = &ct,
					num_color_targets         = 1,
				},
			})
		}
		if vs != nil do sdl.ReleaseGPUShader(_gfx.device, vs)
		if fs != nil do sdl.ReleaseGPUShader(_gfx.device, fs)
	}

	if _vfx_fluid.blur_pipe == nil {
		_vfx_fluid.blur_pipe = _create_fullscreen_pipeline(fs_vert, 1, 1, _VFX_FLUID_BLUR_FRAG_SPV, _VFX_FLUID_BLUR_FRAG_MSL, depth_fmt, false)
	}
	if _vfx_fluid.shade_pipe == nil {
		_vfx_fluid.shade_pipe = _create_fullscreen_pipeline(fs_vert, 5, 1, _VFX_FLUID_SHADE_FRAG_SPV, _VFX_FLUID_SHADE_FRAG_MSL, _gfx.hdr_format, false)
	}
	return _vfx_fluid.depth_pipe != nil && _vfx_fluid.thick_pipe != nil &&
	       _vfx_fluid.blur_pipe != nil && _vfx_fluid.shade_pipe != nil
}

@(private)
_vfx_fluid_shutdown :: proc() {
	if _gfx.device != nil {
		if _vfx_fluid.depth_pipe != nil do sdl.ReleaseGPUGraphicsPipeline(_gfx.device, _vfx_fluid.depth_pipe)
		if _vfx_fluid.thick_pipe != nil do sdl.ReleaseGPUGraphicsPipeline(_gfx.device, _vfx_fluid.thick_pipe)
		if _vfx_fluid.blur_pipe  != nil do sdl.ReleaseGPUGraphicsPipeline(_gfx.device, _vfx_fluid.blur_pipe)
		if _vfx_fluid.shade_pipe != nil do sdl.ReleaseGPUGraphicsPipeline(_gfx.device, _vfx_fluid.shade_pipe)
	}
	_vfx_fluid = {}
}

@(private)
_gpu_particles_has_liquid :: #force_inline proc() -> bool {
	return _vfx_gpu.initialized && _vfx_gpu.has_activity && _vfx_gpu.has_liquid_emitters && !_vfx_gpu.needs_init
}

@(private)
_vfx_fluid_render_passes :: proc(
	cmd:   ^sdl.GPUCommandBuffer,
	rt:    ^Render_Target,
	cfg:   Post_FX_Config,
	light: _Light_Uniform,
) -> bool {
	if cmd == nil || rt == nil || rt.depth == nil || rt.hdr_color == nil do return false
	if !_gpu_particles_has_liquid() || !cfg.has_inv_proj || !cfg.has_world_xform do return false
	if !_rt_ensure_fluid_textures(rt) do return false
	if !_vfx_fluid_ensure_pipes() do return false

	w_f := f32(max(rt.width, 1))
	h_f := f32(max(rt.height, 1))
	hw_f := f32(max(rt.ao_w, 1))
	hh_f := f32(max(rt.ao_h, 1))
	view_mat := linalg.inverse(cfg.inv_view)

	depth_smp := _gfx.sampler_nearest != nil ? _gfx.sampler_nearest : _gfx.sampler_linear
	lin_smp   := _gfx.sampler_linear_no_aniso != nil ? _gfx.sampler_linear_no_aniso : _gfx.sampler_linear
	p_buf     := _vfx_gpu.buf_particles[_vfx_gpu.parity & 1]
	if p_buf == nil || _vfx_gpu.buf_draw_lists == nil || _vfx_gpu.buf_indirect == nil do return false

	// Indirect offset for `draw_liquid`: 7 previous uint[4] entries = 7 * 16 = 112 bytes
	LIQUID_INDIRECT_OFF :: u32(112)
	list_off := f32(VFX_MAX_PARTICLES * 3)

	// Pass 1: Hardware D32_FLOAT + linear R32F/R16F fluid depth splat
	{
		ct := sdl.GPUColorTargetInfo{
			texture     = rt.fluid_depth_a,
			clear_color = {0, 0, 0, 0},
			load_op     = .CLEAR,
			store_op    = .STORE,
		}
		dt := sdl.GPUDepthStencilTargetInfo{
			texture          = rt.fluid_depth_d32,
			clear_depth      = 1.0,
			load_op          = .CLEAR,
			store_op         = .DONT_CARE,
			stencil_load_op  = .DONT_CARE,
			stencil_store_op = .DONT_CARE,
		}
		rp := sdl.BeginGPURenderPass(cmd, &ct, 1, &dt)
		if rp == nil do return false
		sdl.BindGPUGraphicsPipeline(rp, _vfx_fluid.depth_pipe)
		v_ssbos := [2]^sdl.GPUBuffer{p_buf, _vfx_gpu.buf_draw_lists}
		sdl.BindGPUVertexStorageBuffers(rp, 0, &v_ssbos[0], 2)
		v_ubo := _Fluid_Vert_UBO{
			view      = view_mat,
			proj      = cfg.proj,
			list_info = {list_off, 0.85, 0, 0},
		}
		sdl.PushGPUVertexUniformData(cmd, 0, &v_ubo, size_of(_Fluid_Vert_UBO))
		f_bind := sdl.GPUTextureSamplerBinding{texture = rt.depth, sampler = depth_smp}
		sdl.BindGPUFragmentSamplers(rp, 0, &f_bind, 1)
		f_ubo := _Fluid_Depth_UBO{
			proj    = cfg.proj,
			inv_res = {1.0 / w_f, 1.0 / h_f, w_f, h_f},
		}
		sdl.PushGPUFragmentUniformData(cmd, 0, &f_ubo, size_of(_Fluid_Depth_UBO))
		sdl.DrawGPUPrimitivesIndirect(rp, _vfx_gpu.buf_indirect, LIQUID_INDIRECT_OFF, 1)
		sdl.EndGPURenderPass(rp)
	}

	// Pass 2: Half-res additive thickness + weighted linear color splat
	{
		ct := sdl.GPUColorTargetInfo{
			texture     = rt.fluid_thick,
			clear_color = {0, 0, 0, 0},
			load_op     = .CLEAR,
			store_op    = .STORE,
		}
		rp := sdl.BeginGPURenderPass(cmd, &ct, 1, nil)
		if rp == nil do return false
		sdl.BindGPUGraphicsPipeline(rp, _vfx_fluid.thick_pipe)
		v_ssbos := [2]^sdl.GPUBuffer{p_buf, _vfx_gpu.buf_draw_lists}
		sdl.BindGPUVertexStorageBuffers(rp, 0, &v_ssbos[0], 2)
		v_ubo := _Fluid_Vert_UBO{
			view      = view_mat,
			proj      = cfg.proj,
			list_info = {list_off, 0.90, 0, 0},
		}
		sdl.PushGPUVertexUniformData(cmd, 0, &v_ubo, size_of(_Fluid_Vert_UBO))
		f_bind := sdl.GPUTextureSamplerBinding{texture = rt.depth, sampler = depth_smp}
		sdl.BindGPUFragmentSamplers(rp, 0, &f_bind, 1)
		f_ubo := _Fluid_Depth_UBO{
			proj    = cfg.proj,
			inv_res = {1.0 / hw_f, 1.0 / hh_f, hw_f, hh_f},
		}
		sdl.PushGPUFragmentUniformData(cmd, 0, &f_ubo, size_of(_Fluid_Depth_UBO))
		sdl.DrawGPUPrimitivesIndirect(rp, _vfx_gpu.buf_indirect, LIQUID_INDIRECT_OFF, 1)
		sdl.EndGPURenderPass(rp)
	}

	// Pass 3: Separable narrow-range bilateral depth blur (2 iterations H+V for silky cohesive fluid)
	proj_x_scale := abs(cfg.proj[0, 0]) * 0.5 * w_f
	for iter in 0 ..< 2 {
		world_rad := iter == 0 ? f32(0.32) : f32(0.22)
		// Horizontal: fluid_depth_a -> fluid_depth_b
		{
			ct := sdl.GPUColorTargetInfo{texture = rt.fluid_depth_b, load_op = .DONT_CARE, store_op = .STORE}
			rp := sdl.BeginGPURenderPass(cmd, &ct, 1, nil)
			if rp == nil do return false
			sdl.BindGPUGraphicsPipeline(rp, _vfx_fluid.blur_pipe)
			b_bind := sdl.GPUTextureSamplerBinding{texture = rt.fluid_depth_a, sampler = depth_smp}
			sdl.BindGPUFragmentSamplers(rp, 0, &b_bind, 1)
			b_ubo := _Fluid_Blur_UBO{
				dir_params  = {1.0, 0.0, 1.0 / w_f, 1.0 / h_f},
				blur_params = {proj_x_scale, world_rad, 0.36, 16.0},
			}
			sdl.PushGPUFragmentUniformData(cmd, 0, &b_ubo, size_of(_Fluid_Blur_UBO))
			sdl.DrawGPUPrimitives(rp, 3, 1, 0, 0)
			sdl.EndGPURenderPass(rp)
		}
		// Vertical: fluid_depth_b -> fluid_depth_a
		{
			ct := sdl.GPUColorTargetInfo{texture = rt.fluid_depth_a, load_op = .DONT_CARE, store_op = .STORE}
			rp := sdl.BeginGPURenderPass(cmd, &ct, 1, nil)
			if rp == nil do return false
			sdl.BindGPUGraphicsPipeline(rp, _vfx_fluid.blur_pipe)
			b_bind := sdl.GPUTextureSamplerBinding{texture = rt.fluid_depth_b, sampler = depth_smp}
			sdl.BindGPUFragmentSamplers(rp, 0, &b_bind, 1)
			b_ubo := _Fluid_Blur_UBO{
				dir_params  = {0.0, 1.0, 1.0 / w_f, 1.0 / h_f},
				blur_params = {proj_x_scale, world_rad, 0.36, 16.0},
			}
			sdl.PushGPUFragmentUniformData(cmd, 0, &b_ubo, size_of(_Fluid_Blur_UBO))
			sdl.DrawGPUPrimitives(rp, 3, 1, 0, 0)
			sdl.EndGPURenderPass(rp)
		}
	}

	// Pass 4: Smooth normal reconstruction + Beer-Lambert absorption + refraction + Fresnel reflection + GGX specular
	{
		// Extract directional sun light from active pass lights
		sun_dir := [3]f32{0.45, 0.80, 0.35}
		sun_col := [3]f32{1.0, 0.96, 0.90}
		lcnt := int(light.ambient_count.y)
		for li in 0 ..< min(lcnt, MAX_LIGHTS) {
			if light.lights[li].pos_type.w < 0.5 {
				sun_dir = -light.lights[li].dir_range.xyz
				sun_col = light.lights[li].color_outer.xyz
				break
			}
		}

		// Pick closest active captured reflection probe slot (skip darkness volumes with intensity <= 1e-4)
		best_probe_slot := f32(-1.0)
		best_probe_int  := f32(0.0)
		if _probe_gpu.atlas != nil && _probe_gpu.uniform_data.probe_info.w > 0.5 {
			pcnt := min(int(_probe_gpu.uniform_data.probe_info.x), PROBE_UBO_MAX)
			best_d2 := f32(1e30)
			for pi in 0 ..< pcnt {
				pr := _probe_gpu.uniform_data.probes[pi]
				if pr.pos_radius.w <= 0.0 || pr.box_min_int.w <= 1e-4 do continue
				dp := pr.pos_radius.xyz - cfg.cam_pos
				d2 := dp.x * dp.x + dp.y * dp.y + dp.z * dp.z
				if d2 < best_d2 {
					best_d2 = d2
					raw_slot := int(pr.box_max_slot.w + 0.5)
					best_probe_slot = f32(raw_slot & 63)
					best_probe_int  = pr.box_min_int.w
				}
			}
		}

		ct := sdl.GPUColorTargetInfo{
			texture     = rt.fluid_shaded,
			clear_color = {0, 0, 0, 0},
			load_op     = .CLEAR,
			store_op    = .STORE,
		}
		rp := sdl.BeginGPURenderPass(cmd, &ct, 1, nil)
		if rp == nil do return false
		sdl.BindGPUGraphicsPipeline(rp, _vfx_fluid.shade_pipe)
		probe_tex := _probe_gpu.atlas != nil ? _probe_gpu.atlas : (_gfx.white_tex != nil ? _gfx.white_tex.gpu : rt.hdr_color)
		bindings := [5]sdl.GPUTextureSamplerBinding{
			{texture = rt.fluid_depth_a, sampler = depth_smp},
			{texture = rt.fluid_thick,   sampler = lin_smp},
			{texture = rt.hdr_color,     sampler = lin_smp},
			{texture = rt.depth,         sampler = depth_smp},
			{texture = probe_tex,        sampler = lin_smp},
		}
		sdl.BindGPUFragmentSamplers(rp, 0, &bindings[0], 5)
		s_ubo := _Fluid_Shade_UBO{
			inv_proj       = cfg.inv_proj,
			inv_view       = cfg.inv_view,
			inv_res_params = {1.0 / w_f, 1.0 / h_f, 0.032, best_probe_slot},
			sun_dir_amb    = {sun_dir.x, sun_dir.y, sun_dir.z, light.ambient_count.x},
			sun_col_gel    = {sun_col.x, sun_col.y, sun_col.z, 2.2},
			sky_top        = {cfg.sky_top.x, cfg.sky_top.y, cfg.sky_top.z, cfg.void_mode ? 1.0 : 0.0},
			sky_horizon    = {cfg.sky_horizon.x, cfg.sky_horizon.y, cfg.sky_horizon.z, _probe_gpu.uniform_data.probe_info.y * best_probe_int},
		}
		sdl.PushGPUFragmentUniformData(cmd, 0, &s_ubo, size_of(_Fluid_Shade_UBO))
		sdl.DrawGPUPrimitives(rp, 3, 1, 0, 0)
		sdl.EndGPURenderPass(rp)
	}

	return true
}
