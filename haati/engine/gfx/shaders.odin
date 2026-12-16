// Compiled shader blobs embedded at build time; the runtime picks the format
// the device accepts. MSL entry point is main0 (spirv-cross convention),
// SPIR-V is main. See `mh shaders`.
//
// Built-in shaders (one vertex shader, per-shader fragment): "unlit" and
// "lit", registered in init. shader_register is the seam a future custom
// shader importer plugs into — pipelines are name-keyed (see gfx.odin).
package gfx

import sdl "vendor:sdl3"

when ODIN_OS == .Darwin {
	@(private) _WORLD_VERT_SPV           : []u8 = nil
	@(private) _WORLD_INSTANCED_VERT_SPV : []u8 = nil
	@(private) _WORLD_FRAG_SPV           : []u8 = nil
	@(private) _WORLD_VERT_MSL           := #load("shaders/compiled/world.vert.msl")
	@(private) _WORLD_INSTANCED_VERT_MSL := #load("shaders/compiled/world_instanced.vert.msl")
	@(private) _WORLD_FRAG_MSL           := #load("shaders/compiled/world.frag.msl")
	@(private) _UI_QUAD_FRAG_SPV     : []u8 = nil
	@(private) _UI_QUAD_FRAG_MSL     := #load("shaders/compiled/ui_quad.frag.msl")
	@(private) _LIT_FRAG_SPV         : []u8 = nil
	@(private) _LIT_FRAG_MSL         := #load("shaders/compiled/lit.frag.msl")
	@(private) _WATER_FRAG_SPV       : []u8 = nil
	@(private) _WATER_FRAG_MSL       := #load("shaders/compiled/water.frag.msl")
	@(private) _DEPTH_FRAG_SPV        : []u8 = nil
	@(private) _DEPTH_FRAG_MSL        := #load("shaders/compiled/depth.frag.msl")
	@(private) _DEPTH_CUTOUT_FRAG_SPV : []u8 = nil
	@(private) _DEPTH_CUTOUT_FRAG_MSL := #load("shaders/compiled/depth_cutout.frag.msl")
	@(private) _POSTFX_VERT_SPV      : []u8 = nil
	@(private) _POSTFX_VERT_MSL      := #load("shaders/compiled/postfx.vert.msl")
	@(private) _BLOOM_DOWN_SPV       : []u8 = nil
	@(private) _BLOOM_DOWN_MSL       := #load("shaders/compiled/bloom_downsample.frag.msl")
	@(private) _BLOOM_UP_SPV         : []u8 = nil
	@(private) _BLOOM_UP_MSL         := #load("shaders/compiled/bloom_upsample.frag.msl")
	@(private) _COMP_TONEMAP_SPV     : []u8 = nil
	@(private) _COMP_TONEMAP_MSL     := #load("shaders/compiled/composite_tonemap.frag.msl")
	@(private) _PROBE_PREFILTER_SPV  : []u8 = nil
	@(private) _PROBE_PREFILTER_MSL  := #load("shaders/compiled/probe_prefilter.frag.msl")
	@(private) _PROBE_ACCUM_SPV      : []u8 = nil
	@(private) _PROBE_ACCUM_MSL      := #load("shaders/compiled/probe_accum.frag.msl")
	@(private) _GTAO_SPV             : []u8 = nil
	@(private) _GTAO_MSL             := #load("shaders/compiled/gtao.frag.msl")
	@(private) _GTAO_BLUR_SPV        : []u8 = nil
	@(private) _GTAO_BLUR_MSL        := #load("shaders/compiled/gtao_blur.frag.msl")
	@(private) _LUMEN_TEMPORAL_SPV   : []u8 = nil
	@(private) _LUMEN_TEMPORAL_MSL   := #load("shaders/compiled/lumen_temporal.frag.msl")
	@(private) _LUMEN_DENOISE_SPV    : []u8 = nil
	@(private) _LUMEN_DENOISE_MSL    := #load("shaders/compiled/lumen_denoise.frag.msl")
	@(private) _SDF_BAKE_COMP_SPV    : []u8 = nil
	@(private) _SDF_BAKE_COMP_MSL    := #load("shaders/compiled/sdf_bake.comp.msl")
	@(private) _BRICKMAP_SHADE_SPV   : []u8 = nil
	@(private) _BRICKMAP_SHADE_MSL   := #load("shaders/compiled/brickmap_shade.comp.msl")
	@(private) _BRICKMAP_BOUNCE_SPV  : []u8 = nil
	@(private) _BRICKMAP_BOUNCE_MSL  := #load("shaders/compiled/brickmap_bounce.comp.msl")
	@(private) _SDFGI_UPDATE_COMP_SPV : []u8 = nil
	@(private) _SDFGI_UPDATE_COMP_MSL := #load("shaders/compiled/sdfgi_update.comp.msl")
	@(private) _SDFGI_APPLY_FRAG_SPV  : []u8 = nil
	@(private) _SDFGI_APPLY_FRAG_MSL  := #load("shaders/compiled/sdfgi_apply.frag.msl")
	@(private) _LUMEN_SP_TRACE_SPV   : []u8 = nil
	@(private) _LUMEN_SP_TRACE_MSL   := #load("shaders/compiled/lumen_sp_trace.comp.msl")
	@(private) _LUMEN_SP_FILTER_SPV  : []u8 = nil
	@(private) _LUMEN_SP_FILTER_MSL  := #load("shaders/compiled/lumen_sp_filter_sh.comp.msl")
	@(private) _LUMEN_SP_GATHER_SPV  : []u8 = nil
	@(private) _LUMEN_SP_GATHER_MSL  := #load("shaders/compiled/lumen_sp_gather.frag.msl")
} else {
	@(private) _WORLD_VERT_SPV           := #load("shaders/compiled/world.vert.spv")
	@(private) _WORLD_INSTANCED_VERT_SPV := #load("shaders/compiled/world_instanced.vert.spv")
	@(private) _WORLD_FRAG_SPV           := #load("shaders/compiled/world.frag.spv")
	@(private) _WORLD_VERT_MSL           : []u8 = nil
	@(private) _WORLD_INSTANCED_VERT_MSL : []u8 = nil
	@(private) _WORLD_FRAG_MSL           : []u8 = nil
	@(private) _UI_QUAD_FRAG_SPV     := #load("shaders/compiled/ui_quad.frag.spv")
	@(private) _UI_QUAD_FRAG_MSL     : []u8 = nil
	@(private) _LIT_FRAG_SPV         := #load("shaders/compiled/lit.frag.spv")
	@(private) _LIT_FRAG_MSL         : []u8 = nil
	@(private) _WATER_FRAG_SPV       := #load("shaders/compiled/water.frag.spv")
	@(private) _WATER_FRAG_MSL       : []u8 = nil
	@(private) _DEPTH_FRAG_SPV        := #load("shaders/compiled/depth.frag.spv")
	@(private) _DEPTH_FRAG_MSL        : []u8 = nil
	@(private) _DEPTH_CUTOUT_FRAG_SPV := #load("shaders/compiled/depth_cutout.frag.spv")
	@(private) _DEPTH_CUTOUT_FRAG_MSL : []u8 = nil
	@(private) _POSTFX_VERT_SPV      := #load("shaders/compiled/postfx.vert.spv")
	@(private) _POSTFX_VERT_MSL      : []u8 = nil
	@(private) _BLOOM_DOWN_SPV       := #load("shaders/compiled/bloom_downsample.frag.spv")
	@(private) _BLOOM_DOWN_MSL       : []u8 = nil
	@(private) _BLOOM_UP_SPV         := #load("shaders/compiled/bloom_upsample.frag.spv")
	@(private) _BLOOM_UP_MSL         : []u8 = nil
	@(private) _COMP_TONEMAP_SPV     := #load("shaders/compiled/composite_tonemap.frag.spv")
	@(private) _COMP_TONEMAP_MSL     : []u8 = nil
	@(private) _PROBE_PREFILTER_SPV  := #load("shaders/compiled/probe_prefilter.frag.spv")
	@(private) _PROBE_PREFILTER_MSL  : []u8 = nil
	@(private) _PROBE_ACCUM_SPV      := #load("shaders/compiled/probe_accum.frag.spv")
	@(private) _PROBE_ACCUM_MSL      : []u8 = nil
	@(private) _GTAO_SPV             := #load("shaders/compiled/gtao.frag.spv")
	@(private) _GTAO_MSL             : []u8 = nil
	@(private) _GTAO_BLUR_SPV        := #load("shaders/compiled/gtao_blur.frag.spv")
	@(private) _GTAO_BLUR_MSL        : []u8 = nil
	@(private) _LUMEN_TEMPORAL_SPV   := #load("shaders/compiled/lumen_temporal.frag.spv")
	@(private) _LUMEN_TEMPORAL_MSL   : []u8 = nil
	@(private) _LUMEN_DENOISE_SPV    := #load("shaders/compiled/lumen_denoise.frag.spv")
	@(private) _LUMEN_DENOISE_MSL    : []u8 = nil
	@(private) _SDF_BAKE_COMP_SPV    := #load("shaders/compiled/sdf_bake.comp.spv")
	@(private) _SDF_BAKE_COMP_MSL    : []u8 = nil
	@(private) _BRICKMAP_SHADE_SPV   := #load("shaders/compiled/brickmap_shade.comp.spv")
	@(private) _BRICKMAP_SHADE_MSL   : []u8 = nil
	@(private) _BRICKMAP_BOUNCE_SPV  := #load("shaders/compiled/brickmap_bounce.comp.spv")
	@(private) _BRICKMAP_BOUNCE_MSL  : []u8 = nil
	@(private) _SDFGI_UPDATE_COMP_SPV := #load("shaders/compiled/sdfgi_update.comp.spv")
	@(private) _SDFGI_UPDATE_COMP_MSL : []u8 = nil
	@(private) _SDFGI_APPLY_FRAG_SPV  := #load("shaders/compiled/sdfgi_apply.frag.spv")
	@(private) _SDFGI_APPLY_FRAG_MSL  : []u8 = nil
	@(private) _LUMEN_SP_TRACE_SPV   := #load("shaders/compiled/lumen_sp_trace.comp.spv")
	@(private) _LUMEN_SP_TRACE_MSL   : []u8 = nil
	@(private) _LUMEN_SP_FILTER_SPV  := #load("shaders/compiled/lumen_sp_filter_sh.comp.spv")
	@(private) _LUMEN_SP_FILTER_MSL  : []u8 = nil
	@(private) _LUMEN_SP_GATHER_SPV  := #load("shaders/compiled/lumen_sp_gather.frag.spv")
	@(private) _LUMEN_SP_GATHER_MSL  : []u8 = nil
}

// num_* counts must match the shader's declared resources per SDL_GPU
// convention (vertex UBO set=1, fragment sampler2D+storage set=2 in the GLSL source).
_create_shader :: proc(stage: sdl.GPUShaderStage, num_samplers, num_uniform_buffers: u32, spv, msl: []u8, num_storage_buffers: u32 = 0) -> ^sdl.GPUShader {
	formats := sdl.GetGPUShaderFormats(_gfx.device)
	info := sdl.GPUShaderCreateInfo{
		stage                = stage,
		num_samplers         = num_samplers,
		num_storage_buffers  = num_storage_buffers,
		num_uniform_buffers  = num_uniform_buffers,
	}
	if .MSL in formats {
		info.format = {.MSL}
		info.entrypoint = "main0"
		info.code = raw_data(msl)
		info.code_size = len(msl)
	} else if .SPIRV in formats {
		info.format = {.SPIRV}
		info.entrypoint = "main"
		info.code = raw_data(spv)
		info.code_size = len(spv)
	} else {
		return nil
	}
	return sdl.CreateGPUShader(_gfx.device, info)
}

_create_compute_pipeline :: proc(
	spv, msl: []u8,
	num_samplers: u32 = 0,
	num_ro_textures: u32 = 0,
	num_ro_buffers: u32 = 0,
	num_rw_textures: u32 = 0,
	num_rw_buffers: u32 = 0,
	num_uniform_buffers: u32 = 0,
	threadcount_x: u32 = 1,
	threadcount_y: u32 = 1,
	threadcount_z: u32 = 1,
) -> ^sdl.GPUComputePipeline {
	if _gfx.device == nil do return nil
	formats := sdl.GetGPUShaderFormats(_gfx.device)
	info := sdl.GPUComputePipelineCreateInfo{
		num_samplers                   = num_samplers,
		num_readonly_storage_textures  = num_ro_textures,
		num_readonly_storage_buffers   = num_ro_buffers,
		num_readwrite_storage_textures = num_rw_textures,
		num_readwrite_storage_buffers  = num_rw_buffers,
		num_uniform_buffers            = num_uniform_buffers,
		threadcount_x                  = threadcount_x,
		threadcount_y                  = threadcount_y,
		threadcount_z                  = threadcount_z,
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
