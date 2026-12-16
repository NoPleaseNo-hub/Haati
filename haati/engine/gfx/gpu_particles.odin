// GPU-Only AAA SDF Particle Engine (`gpu_particles.odin`)
//
// Architecture:
//   - 262,144-particle GPU resident SoA/packed-AoS pool (16 MB VRAM, zero CPU particle loops)
//   - 65,536-bucket x 8-slot spatial hash grid for GPU particle-to-particle communication
//     (Boids, Fluid SPH repulsion, Ember-Smoke thermal coupling, Plasma chain)
//   - 2-Cascade World SDF collision (Bounce, Slide, Stick, Kill) + 0-latency GPU sub-spawns
//   - 1,024 simultaneous hardware-instanced 64-node camera-facing glowing ribbons
//   - Triple-buffered non-blocking `.DOWNLOAD` + `GPUFence` ring for async contact events & telemetry
//   - Real headless Vulkan/GPU stress benchmark harness for measured stage profiling & optimization
package gfx

import "base:runtime"
import "core:math"
import "core:slice"
import "core:time"
import sdl "vendor:sdl3"

VFX_MAX_PARTICLES  :: 262144
VFX_MAX_EMITTERS   :: 256
VFX_MAX_RIBBONS    :: 1024
VFX_RIBBON_HISTORY :: 64
VFX_HASH_BUCKETS   :: 65536
VFX_HASH_SLOTS     :: 16
VFX_MAX_CONTACTS   :: 1024
VFX_MAX_SPAWN_REQS :: 4096
VFX_HASH_CELL_SIZE :: f32(1.15)

_VFX_DOWNLOAD_RING  :: 3
_VFX_SIM_GROUP_SIZE :: u32(128)
_VFX_MAX_FRAG_LIGHTS :: 8

Vfx_Sdf_Mode :: enum u32 {
	None   = 0,
	Bounce = 1,
	Slide  = 2,
	Stick  = 3,
	Kill   = 4,
}

Vfx_P2P_Mode :: enum u32 {
	None       = 0,
	Boids      = 1,
	Fluid      = 2,
	Heat_Smoke = 3,
	Chain      = 4,
}

Vfx_Render_Mode :: enum u32 {
	Sprite  = 0,
	Smoke   = 1,
	Ribbon  = 2,
	Flame   = 3,
	Droplet = 4,
	Liquid  = 5,
}

Vfx_Blend_Mode :: enum u32 {
	Additive = 0,
	Alpha    = 1,
}

// 224 bytes matching vfx_common.glsl GpuVfxEmitter
Gpu_Vfx_Emitter :: struct {
	pos_radius:    [4]f32, // xyz = world pos, w = spawn radius
	dir_spread:    [4]f32, // xyz = dir, w = cone spread rad
	vel_life:      [4]f32, // speed_min, speed_max, life_min, life_max
	size_rot:      [4]f32, // size_start, size_end, vel_stretch, ang_vel
	color_start:   [4]f32, // linear HDR rgba
	color_end:     [4]f32, // linear HDR rgba
	physics:       [4]f32, // gravity, drag, restitution, friction
	turbulence:    [4]f32, // curl_amp, curl_freq, wind_mult, heat_emit
	sdf_params:    [4]f32, // sdf_mode, radius, report_contact (>0.5), reserved
	p2p_params:    [4]f32, // p2p_mode, neighbor_radius, sep_or_repel, align_or_absorb
	p2p_extra:     [4]f32, // coh_or_buoyancy, max_neighbors, sub_emit_idx (<0 none), sub_emit_count
	render_params: [4]f32, // render_mode, blend_mode, ribbon_w_or_density, ribbon_slot
	attractor_pos: [4]f32, // xyz = attractor pos, w = strength
	flags:         [4]u32, // active, emitter_id, flags_bits, reserved
}
#assert(size_of(Gpu_Vfx_Emitter) == 224)

// 64 bytes matching vfx_common.glsl GpuVfxSpawnReq
Gpu_Vfx_Spawn_Req :: struct {
	pos_speed:    [4]f32, // xyz = pos, w = speed override (<0 uses emitter)
	dir:          [3]f32, // direction (len==0 uses cone)
	count:        u32,    // raw uint count (never bit-cast through f32 — FTZ safe)
	col_override: [4]f32, // rgba (a < 0 uses emitter color_start)
	meta:         [4]u32, // emitter_idx, seed_offset, transmute(u32) heat_init, spawn_kind
}
#assert(size_of(Gpu_Vfx_Spawn_Req) == 64)

// 32 bytes matching vfx_common.glsl GpuVfxContact
Gpu_Vfx_Contact :: struct {
	pos_speed:   [4]f32, // xyz = world hit pos, w = impact speed
	normal:      [3]f32, // xyz = hit normal
	emitter_idx: u32,    // raw uint emitter index (never bit-cast through f32 — FTZ safe)
}
#assert(size_of(Gpu_Vfx_Contact) == 32)

// 48 bytes matching vfx_common.glsl GpuVfxTelemetry
Gpu_Vfx_Telemetry :: struct {
	alive_count:        u32,
	dead_count:         u32,
	sprite_add_drawn:   u32,
	sprite_alpha_drawn: u32,
	smoke_drawn:        u32,
	sub_spawns:         u32,
	collisions:         u32,
	p2p_pairs:          u32,
	hash_overflows:     u32,
	contact_count:      u32,
	active_ribbons:     u32,
	hash_inserts:       u32,
}
#assert(size_of(Gpu_Vfx_Telemetry) == 48)

// Shader binaries (only embed the active OS backend)
when ODIN_OS == .Darwin {
	_VFX_INIT_COMP_SPV       : []u8 = nil
	_VFX_INIT_COMP_MSL       := #load("shaders/compiled/vfx_init.comp.msl")
	_VFX_SPAWN_COMP_SPV      : []u8 = nil
	_VFX_SPAWN_COMP_MSL      := #load("shaders/compiled/vfx_spawn.comp.msl")
	_VFX_HASH_CLEAR_COMP_SPV : []u8 = nil
	_VFX_HASH_CLEAR_COMP_MSL := #load("shaders/compiled/vfx_hash_clear.comp.msl")
	_VFX_HASH_BUILD_COMP_SPV : []u8 = nil
	_VFX_HASH_BUILD_COMP_MSL := #load("shaders/compiled/vfx_hash_build.comp.msl")
	_VFX_SIM_COMP_SPV        : []u8 = nil
	_VFX_SIM_COMP_MSL        := #load("shaders/compiled/vfx_sim.comp.msl")
	_VFX_FINALIZE_COMP_SPV   : []u8 = nil
	_VFX_FINALIZE_COMP_MSL   := #load("shaders/compiled/vfx_finalize.comp.msl")

	_VFX_PARTICLE_VERT_SPV   : []u8 = nil
	_VFX_PARTICLE_VERT_MSL   := #load("shaders/compiled/vfx_particle.vert.msl")
	_VFX_PARTICLE_FRAG_SPV   : []u8 = nil
	_VFX_PARTICLE_FRAG_MSL   := #load("shaders/compiled/vfx_particle.frag.msl")
	_VFX_RIBBON_VERT_SPV     : []u8 = nil
	_VFX_RIBBON_VERT_MSL     := #load("shaders/compiled/vfx_ribbon.vert.msl")
	_VFX_RIBBON_FRAG_SPV     : []u8 = nil
	_VFX_RIBBON_FRAG_MSL     := #load("shaders/compiled/vfx_ribbon.frag.msl")
} else {
	_VFX_INIT_COMP_SPV       := #load("shaders/compiled/vfx_init.comp.spv")
	_VFX_INIT_COMP_MSL       : []u8 = nil
	_VFX_SPAWN_COMP_SPV      := #load("shaders/compiled/vfx_spawn.comp.spv")
	_VFX_SPAWN_COMP_MSL      : []u8 = nil
	_VFX_HASH_CLEAR_COMP_SPV := #load("shaders/compiled/vfx_hash_clear.comp.spv")
	_VFX_HASH_CLEAR_COMP_MSL : []u8 = nil
	_VFX_HASH_BUILD_COMP_SPV := #load("shaders/compiled/vfx_hash_build.comp.spv")
	_VFX_HASH_BUILD_COMP_MSL : []u8 = nil
	_VFX_SIM_COMP_SPV        := #load("shaders/compiled/vfx_sim.comp.spv")
	_VFX_SIM_COMP_MSL        : []u8 = nil
	_VFX_FINALIZE_COMP_SPV   := #load("shaders/compiled/vfx_finalize.comp.spv")
	_VFX_FINALIZE_COMP_MSL   : []u8 = nil

	_VFX_PARTICLE_VERT_SPV   := #load("shaders/compiled/vfx_particle.vert.spv")
	_VFX_PARTICLE_VERT_MSL   : []u8 = nil
	_VFX_PARTICLE_FRAG_SPV   := #load("shaders/compiled/vfx_particle.frag.spv")
	_VFX_PARTICLE_FRAG_MSL   : []u8 = nil
	_VFX_RIBBON_VERT_SPV     := #load("shaders/compiled/vfx_ribbon.vert.spv")
	_VFX_RIBBON_VERT_MSL     : []u8 = nil
	_VFX_RIBBON_FRAG_SPV     := #load("shaders/compiled/vfx_ribbon.frag.spv")
	_VFX_RIBBON_FRAG_MSL     : []u8 = nil
}

@(private = "file")
_Vfx_Vert_UBO :: struct {
	view_proj:       matrix[4, 4]f32,
	cam_right:       [3]f32,
	list_offset:     u32,
	cam_up_time:     [4]f32,
	cam_pos_stretch: [4]f32,
}

@(private = "file")
_Vfx_Frag_UBO :: struct {
	cam_pos:              [4]f32,
	sun_dir_amb:          [4]f32,
	sun_col_count:        [4]f32,
	sdf_info:             [4]f32,
	sdf_near_origin_step: [4]f32,
	sdf_far_origin_step:  [4]f32,
	vol_params:           [4]f32,
	point_pos_rad:        [_VFX_MAX_FRAG_LIGHTS][4]f32,
	point_col:            [_VFX_MAX_FRAG_LIGHTS][4]f32,
}

@(private = "file")
_Vfx_Ribbon_Vert_UBO :: struct {
	view_proj:     matrix[4, 4]f32,
	cam_pos_blend: [4]f32,
	time_unused:   [4]f32,
}

@(private = "file")
_Vfx_Sim_UBO :: struct {
	dt_time:              [4]f32,
	wind_sub:             [4]f32,
	sdf_info:             [4]f32,
	sdf_near_origin_step: [4]f32,
	sdf_far_origin_step:  [4]f32,
	flags:                [4]u32,
}

@(private = "file")
_Vfx_Download_Slot :: struct {
	transfer:   ^sdl.GPUTransferBuffer,
	fence:      ^sdl.GPUFence,
	pending:    bool,
	submit_seq: u64,
}

@(private = "file")
_Vfx_Graphics_Slot :: enum int {
	Sprite_Add   = 0,
	Sprite_Alpha = 1,
	Smoke_Alpha  = 2,
	Ribbon_Add   = 3,
	Ribbon_Alpha = 4,
}

@(private = "package")
_vfx_gpu: struct {
	initialized: bool,
	needs_init:  bool,

	// Compute pipelines
	init_pipe:       ^sdl.GPUComputePipeline,
	spawn_pipe:      ^sdl.GPUComputePipeline,
	hash_clear_pipe: ^sdl.GPUComputePipeline,
	hash_build_pipe: ^sdl.GPUComputePipeline,
	sim_pipe:        ^sdl.GPUComputePipeline,
	finalize_pipe:   ^sdl.GPUComputePipeline,

	// Graphics shaders & pipelines ([hdr?][slot])
	p_vert_shader: ^sdl.GPUShader,
	p_frag_shader: ^sdl.GPUShader,
	r_vert_shader: ^sdl.GPUShader,
	r_frag_shader: ^sdl.GPUShader,
	gfx_pipes:     [2][_Vfx_Graphics_Slot]^sdl.GPUGraphicsPipeline, // [0]=swapchain, [1]=HDR MRT

	// GPU Resident Buffers
	buf_particles:   [2]^sdl.GPUBuffer, // ping-pong particle SSBOs (2 * 16 MB; eliminates P2P read/write races!)
	buf_counters:    ^sdl.GPUBuffer,    // 20544 B (counters + ribbon rings + atomic ribbon_owner)
	buf_alive:       [2]^sdl.GPUBuffer, // ping-pong alive lists (2 * 1 MB)
	buf_dead_stack:  ^sdl.GPUBuffer, // 1 MB
	buf_emitters:    ^sdl.GPUBuffer, // 256 * 224B = ~56 KB
	buf_spawn_reqs:  ^sdl.GPUBuffer, // 4096 * 64B = 256 KB
	buf_sub_reqs:    ^sdl.GPUBuffer, // 4096 * 64B = 256 KB
	buf_hash_counts: ^sdl.GPUBuffer, // 65536 * 4B = 256 KB
	buf_hash_slots:  ^sdl.GPUBuffer, // 65536 * 8 * 4B = 2 MB
	buf_draw_lists:  ^sdl.GPUBuffer, // 4 * 262144 * 4B = 4 MB (add, alpha, smoke, liquid)
	buf_contacts:    ^sdl.GPUBuffer, // 1024 * 32B = 32 KB
	buf_ribbon:      ^sdl.GPUBuffer, // 1024 * 64 * 32B = 2 MB
	buf_indirect:    ^sdl.GPUBuffer, // 128 B (INDIRECT | COMPUTE_STORAGE_WRITE ONLY)
	buf_telemetry:   ^sdl.GPUBuffer, // 48 B

	// CPU staging upload transfer buffer (reused with cycle=true)
	upload_transfer:    ^sdl.GPUTransferBuffer,
	emitters_cpu:       [VFX_MAX_EMITTERS]Gpu_Vfx_Emitter,
	user_slot_occupied: [VFX_MAX_EMITTERS]bool,
	emitters_dirty:     bool,
	spawn_reqs_cpu:  [dynamic]Gpu_Vfx_Spawn_Req,

	// Triple-buffered non-blocking download ring
	download_ring:         [_VFX_DOWNLOAD_RING]_Vfx_Download_Slot,
	download_cursor:       int,
	queued_download_slot:  int, // -1 if none pending fence attachment in frame_end
	download_seq_counter:  u64,
	last_polled_seq:       u64,
	last_spawn_seq:        u64,

	// Latest async readback snapshot
	last_telemetry:     Gpu_Vfx_Telemetry,
	last_contacts:      [VFX_MAX_CONTACTS]Gpu_Vfx_Contact,
	last_contact_count: int,

	// Frame stepping state
	parity:       u32,
	step_pending: bool,
	step_dt:      f32,
	step_time:    f32,
	step_wind:    [3]f32,
	step_sub_en:         bool,
	has_activity:        bool,
	has_liquid_emitters: bool,
	frame_seed:          u32,

	// Volumetric look tuning (controllable from profiler & scripts)
	smoke_density:      f32,
	radiance_boost:     f32,
	forward_scatter_g:  f32,

	// Last benchmark state moved to editor-side `haati/engine_editor/vfx_bench`.
}

@(private = "file")
_vfx_create_graphics_pipe :: proc(
	vs:       ^sdl.GPUShader,
	fs:       ^sdl.GPUShader,
	additive: bool,
	hdr_mrt:  bool,
) -> ^sdl.GPUGraphicsPipeline {
	blend := sdl.GPUColorTargetBlendState{
		enable_blend          = true,
		src_color_blendfactor = .ONE,
		dst_color_blendfactor = additive ? .ONE : .ONE_MINUS_SRC_ALPHA,
		color_blend_op        = .ADD,
		src_alpha_blendfactor = additive ? .ZERO : .ONE,
		dst_alpha_blendfactor = additive ? .ONE : .ONE_MINUS_SRC_ALPHA,
		alpha_blend_op        = .ADD,
	}
	no_albedo := sdl.GPUColorTargetBlendState{
		enable_blend            = false,
		enable_color_write_mask = true,
		color_write_mask        = {},
	}

	targets: [2]sdl.GPUColorTargetDescription
	num_targets: u32 = 1
	if hdr_mrt {
		num_targets = 2
		targets[0] = {format = _gfx.hdr_format, blend_state = blend}
		targets[1] = {format = .R8G8B8A8_UNORM, blend_state = no_albedo}
	} else {
		targets[0] = {format = _gfx.swapchain_format, blend_state = blend}
	}

	info := sdl.GPUGraphicsPipelineCreateInfo{
		vertex_shader   = vs,
		fragment_shader = fs,
		primitive_type  = .TRIANGLELIST,
		rasterizer_state = {
			fill_mode = .FILL,
			cull_mode = .NONE,
		},
		multisample_state = {
			sample_count = ._1,
		},
		depth_stencil_state = {
			enable_depth_test  = true,
			enable_depth_write = false,
			compare_op         = .LESS_OR_EQUAL,
		},
		target_info = {
			color_target_descriptions = &targets[0],
			num_color_targets         = num_targets,
			depth_stencil_format      = _gfx.depth_format,
			has_depth_stencil_target  = true,
		},
	}
	return sdl.CreateGPUGraphicsPipeline(_gfx.device, info)
}

@(private = "file")
_vfx_create_buf :: proc(usage: sdl.GPUBufferUsageFlags, size: u32) -> ^sdl.GPUBuffer {
	return sdl.CreateGPUBuffer(_gfx.device, sdl.GPUBufferCreateInfo{
		usage = usage,
		size  = size,
	})
}

@(private)
_gpu_particles_ensure_init :: proc() -> bool {
	if _vfx_gpu.initialized do return true
	return _gpu_particles_init()
}

@(private)
_gpu_particles_init :: proc() -> bool {
	if _gfx.device == nil do return false
	if _vfx_gpu.initialized do return true

	_vfx_gpu.smoke_density     = 1.15
	_vfx_gpu.radiance_boost    = 1.10
	_vfx_gpu.forward_scatter_g = 0.55
	_vfx_gpu.queued_download_slot = -1
	_vfx_gpu.needs_init = true

	// 1. Compute pipelines
	_vfx_gpu.init_pipe       = _create_compute_pipeline(_VFX_INIT_COMP_SPV, _VFX_INIT_COMP_MSL, num_rw_buffers = 6, num_uniform_buffers = 1, threadcount_x = 256)
	_vfx_gpu.spawn_pipe      = _create_compute_pipeline(_VFX_SPAWN_COMP_SPV, _VFX_SPAWN_COMP_MSL, num_ro_buffers = 2, num_rw_buffers = 5, num_uniform_buffers = 1, threadcount_x = 64)
	_vfx_gpu.hash_clear_pipe = _create_compute_pipeline(_VFX_HASH_CLEAR_COMP_SPV, _VFX_HASH_CLEAR_COMP_MSL, num_rw_buffers = 2, num_uniform_buffers = 1, threadcount_x = 256)
	_vfx_gpu.hash_build_pipe = _create_compute_pipeline(_VFX_HASH_BUILD_COMP_SPV, _VFX_HASH_BUILD_COMP_MSL, num_ro_buffers = 3, num_rw_buffers = 3, num_uniform_buffers = 1, threadcount_x = 128)
	_vfx_gpu.sim_pipe        = _create_compute_pipeline(_VFX_SIM_COMP_SPV, _VFX_SIM_COMP_MSL, num_samplers = 2, num_ro_buffers = 5, num_rw_buffers = 8, num_uniform_buffers = 1, threadcount_x = 128)
	_vfx_gpu.finalize_pipe   = _create_compute_pipeline(_VFX_FINALIZE_COMP_SPV, _VFX_FINALIZE_COMP_MSL, num_rw_buffers = 3, num_uniform_buffers = 1, threadcount_x = 1)

	if _vfx_gpu.init_pipe == nil || _vfx_gpu.spawn_pipe == nil ||
	   _vfx_gpu.hash_clear_pipe == nil || _vfx_gpu.hash_build_pipe == nil ||
	   _vfx_gpu.sim_pipe == nil || _vfx_gpu.finalize_pipe == nil {
		_gpu_particles_shutdown()
		return false
	}

	// 2. Graphics shaders & pipelines (swapchain + HDR MRT)
	_vfx_gpu.p_vert_shader = _create_shader(.VERTEX, 0, 1, _VFX_PARTICLE_VERT_SPV, _VFX_PARTICLE_VERT_MSL, 3)
	_vfx_gpu.p_frag_shader = _create_shader(.FRAGMENT, 4, 1, _VFX_PARTICLE_FRAG_SPV, _VFX_PARTICLE_FRAG_MSL, 0)
	_vfx_gpu.r_vert_shader = _create_shader(.VERTEX, 0, 1, _VFX_RIBBON_VERT_SPV, _VFX_RIBBON_VERT_MSL, 2)
	_vfx_gpu.r_frag_shader = _create_shader(.FRAGMENT, 0, 1, _VFX_RIBBON_FRAG_SPV, _VFX_RIBBON_FRAG_MSL, 0)

	if _vfx_gpu.p_vert_shader == nil || _vfx_gpu.p_frag_shader == nil ||
	   _vfx_gpu.r_vert_shader == nil || _vfx_gpu.r_frag_shader == nil {
		_gpu_particles_shutdown()
		return false
	}

	for hdr_i in 0 ..< 2 {
		is_hdr := hdr_i == 1
		_vfx_gpu.gfx_pipes[hdr_i][.Sprite_Add]   = _vfx_create_graphics_pipe(_vfx_gpu.p_vert_shader, _vfx_gpu.p_frag_shader, true, is_hdr)
		_vfx_gpu.gfx_pipes[hdr_i][.Sprite_Alpha] = _vfx_create_graphics_pipe(_vfx_gpu.p_vert_shader, _vfx_gpu.p_frag_shader, false, is_hdr)
		// Smoke_Alpha shares identical particle shader + alpha blend state with Sprite_Alpha.
		_vfx_gpu.gfx_pipes[hdr_i][.Smoke_Alpha]  = _vfx_gpu.gfx_pipes[hdr_i][.Sprite_Alpha]
		_vfx_gpu.gfx_pipes[hdr_i][.Ribbon_Add]   = _vfx_create_graphics_pipe(_vfx_gpu.r_vert_shader, _vfx_gpu.r_frag_shader, true, is_hdr)
		_vfx_gpu.gfx_pipes[hdr_i][.Ribbon_Alpha] = _vfx_create_graphics_pipe(_vfx_gpu.r_vert_shader, _vfx_gpu.r_frag_shader, false, is_hdr)
		for slot in _Vfx_Graphics_Slot {
			if _vfx_gpu.gfx_pipes[hdr_i][slot] == nil {
				_gpu_particles_shutdown()
				return false
			}
		}
	}

	// 3. GPU SSBO Pool
	rw_ro_gfx := sdl.GPUBufferUsageFlags{.COMPUTE_STORAGE_READ, .COMPUTE_STORAGE_WRITE, .GRAPHICS_STORAGE_READ}
	rw_ro     := sdl.GPUBufferUsageFlags{.COMPUTE_STORAGE_READ, .COMPUTE_STORAGE_WRITE}
	ro_cmp    := sdl.GPUBufferUsageFlags{.COMPUTE_STORAGE_READ, .GRAPHICS_STORAGE_READ}
	ind_rw    := sdl.GPUBufferUsageFlags{.INDIRECT, .COMPUTE_STORAGE_WRITE}

	_vfx_gpu.buf_particles[0] = _vfx_create_buf(rw_ro_gfx, u32(VFX_MAX_PARTICLES * 64))
	_vfx_gpu.buf_particles[1] = _vfx_create_buf(rw_ro_gfx, u32(VFX_MAX_PARTICLES * 64))
	_vfx_gpu.buf_counters     = _vfx_create_buf(rw_ro_gfx, 20544)
	_vfx_gpu.buf_alive[0]    = _vfx_create_buf(rw_ro, u32(VFX_MAX_PARTICLES * 4))
	_vfx_gpu.buf_alive[1]    = _vfx_create_buf(rw_ro, u32(VFX_MAX_PARTICLES * 4))
	_vfx_gpu.buf_dead_stack  = _vfx_create_buf(rw_ro, u32(VFX_MAX_PARTICLES * 4))
	_vfx_gpu.buf_emitters    = _vfx_create_buf(ro_cmp, u32(VFX_MAX_EMITTERS * size_of(Gpu_Vfx_Emitter)))
	_vfx_gpu.buf_spawn_reqs  = _vfx_create_buf({.COMPUTE_STORAGE_READ}, u32(VFX_MAX_SPAWN_REQS * size_of(Gpu_Vfx_Spawn_Req)))
	_vfx_gpu.buf_sub_reqs    = _vfx_create_buf(rw_ro, u32(VFX_MAX_SPAWN_REQS * size_of(Gpu_Vfx_Spawn_Req)))
	_vfx_gpu.buf_hash_counts = _vfx_create_buf(rw_ro, u32(VFX_HASH_BUCKETS * 4))
	_vfx_gpu.buf_hash_slots  = _vfx_create_buf(rw_ro, u32(VFX_HASH_BUCKETS * VFX_HASH_SLOTS * 4))
	_vfx_gpu.buf_draw_lists  = _vfx_create_buf(rw_ro_gfx, u32(VFX_MAX_PARTICLES * 4 * 4))
	_vfx_gpu.buf_contacts    = _vfx_create_buf(rw_ro, u32(VFX_MAX_CONTACTS * size_of(Gpu_Vfx_Contact)))
	_vfx_gpu.buf_ribbon      = _vfx_create_buf(rw_ro_gfx, u32(VFX_MAX_RIBBONS * VFX_RIBBON_HISTORY * 32))
	_vfx_gpu.buf_indirect    = _vfx_create_buf(ind_rw, 128)
	_vfx_gpu.buf_telemetry   = _vfx_create_buf(rw_ro, u32(size_of(Gpu_Vfx_Telemetry)))

	upload_bytes := u32(VFX_MAX_EMITTERS * size_of(Gpu_Vfx_Emitter) + VFX_MAX_SPAWN_REQS * size_of(Gpu_Vfx_Spawn_Req))
	_vfx_gpu.upload_transfer = sdl.CreateGPUTransferBuffer(_gfx.device, sdl.GPUTransferBufferCreateInfo{
		usage = .UPLOAD,
		size  = upload_bytes,
	})

	dl_bytes := u32(size_of(Gpu_Vfx_Telemetry) + VFX_MAX_CONTACTS * size_of(Gpu_Vfx_Contact))
	for i in 0 ..< _VFX_DOWNLOAD_RING {
		_vfx_gpu.download_ring[i].transfer = sdl.CreateGPUTransferBuffer(_gfx.device, sdl.GPUTransferBufferCreateInfo{
			usage = .DOWNLOAD,
			size  = dl_bytes,
		})
	}

	if _vfx_gpu.buf_particles[0] == nil || _vfx_gpu.buf_particles[1] == nil || _vfx_gpu.buf_counters == nil ||
	   _vfx_gpu.buf_alive[0] == nil || _vfx_gpu.buf_alive[1] == nil ||
	   _vfx_gpu.buf_dead_stack == nil || _vfx_gpu.buf_emitters == nil ||
	   _vfx_gpu.buf_spawn_reqs == nil || _vfx_gpu.buf_sub_reqs == nil ||
	   _vfx_gpu.buf_hash_counts == nil || _vfx_gpu.buf_hash_slots == nil ||
	   _vfx_gpu.buf_draw_lists == nil || _vfx_gpu.buf_contacts == nil ||
	   _vfx_gpu.buf_ribbon == nil || _vfx_gpu.buf_indirect == nil ||
	   _vfx_gpu.buf_telemetry == nil || _vfx_gpu.upload_transfer == nil {
		_gpu_particles_shutdown()
		return false
	}
	for i in 0 ..< _VFX_DOWNLOAD_RING {
		if _vfx_gpu.download_ring[i].transfer == nil {
			_gpu_particles_shutdown()
			return false
		}
	}

	_vfx_gpu.initialized = true
	return true
}

@(private)
_gpu_particles_shutdown :: proc() {
	_vfx_fluid_shutdown()
	if _gfx.device != nil {
		release_buf :: proc(b: ^sdl.GPUBuffer) {
			if b != nil do sdl.ReleaseGPUBuffer(_gfx.device, b)
		}
		release_pipe :: proc(p: ^sdl.GPUComputePipeline) {
			if p != nil do sdl.ReleaseGPUComputePipeline(_gfx.device, p)
		}
		release_sh :: proc(s: ^sdl.GPUShader) {
			if s != nil do sdl.ReleaseGPUShader(_gfx.device, s)
		}

		release_pipe(_vfx_gpu.init_pipe)
		release_pipe(_vfx_gpu.spawn_pipe)
		release_pipe(_vfx_gpu.hash_clear_pipe)
		release_pipe(_vfx_gpu.hash_build_pipe)
		release_pipe(_vfx_gpu.sim_pipe)
		release_pipe(_vfx_gpu.finalize_pipe)

		for hdr_i in 0 ..< 2 {
			for slot in _Vfx_Graphics_Slot {
				if slot != .Smoke_Alpha && _vfx_gpu.gfx_pipes[hdr_i][slot] != nil {
					sdl.ReleaseGPUGraphicsPipeline(_gfx.device, _vfx_gpu.gfx_pipes[hdr_i][slot])
				}
			}
		}
		release_sh(_vfx_gpu.p_vert_shader)
		release_sh(_vfx_gpu.p_frag_shader)
		release_sh(_vfx_gpu.r_vert_shader)
		release_sh(_vfx_gpu.r_frag_shader)

		release_buf(_vfx_gpu.buf_particles[0])
		release_buf(_vfx_gpu.buf_particles[1])
		release_buf(_vfx_gpu.buf_counters)
		release_buf(_vfx_gpu.buf_alive[0])
		release_buf(_vfx_gpu.buf_alive[1])
		release_buf(_vfx_gpu.buf_dead_stack)
		release_buf(_vfx_gpu.buf_emitters)
		release_buf(_vfx_gpu.buf_spawn_reqs)
		release_buf(_vfx_gpu.buf_sub_reqs)
		release_buf(_vfx_gpu.buf_hash_counts)
		release_buf(_vfx_gpu.buf_hash_slots)
		release_buf(_vfx_gpu.buf_draw_lists)
		release_buf(_vfx_gpu.buf_contacts)
		release_buf(_vfx_gpu.buf_ribbon)
		release_buf(_vfx_gpu.buf_indirect)
		release_buf(_vfx_gpu.buf_telemetry)

		if _vfx_gpu.upload_transfer != nil {
			sdl.ReleaseGPUTransferBuffer(_gfx.device, _vfx_gpu.upload_transfer)
		}
		for i in 0 ..< _VFX_DOWNLOAD_RING {
			if _vfx_gpu.download_ring[i].fence != nil {
				sdl.ReleaseGPUFence(_gfx.device, _vfx_gpu.download_ring[i].fence)
			}
			if _vfx_gpu.download_ring[i].transfer != nil {
				sdl.ReleaseGPUTransferBuffer(_gfx.device, _vfx_gpu.download_ring[i].transfer)
			}
		}
	}
	delete(_vfx_gpu.spawn_reqs_cpu)
	_vfx_gpu = {}
	_vfx_gpu.queued_download_slot = -1
}

// Public Engine Controls (called from haati/engine gpu_vfx.odin & Editor Profiler)

@(private = "file")
_gpu_particles_recompute_liquid_flag :: proc() {
	// Only scan occupied user emitter slots (0..<248; 248..255 are static sub-emitter templates)
	// so scenes without any user `.Liquid` emitter allocate zero SSFR GPU targets, while paused
	// `.Liquid` emitters keep SSFR active so in-flight liquid particles finish draining out.
	USER_SLOTS :: VFX_MAX_EMITTERS - 8
	has_liq := false
	for i in 0 ..< USER_SLOTS {
		if !_vfx_gpu.user_slot_occupied[i] do continue
		em := &_vfx_gpu.emitters_cpu[i]
		if u32(em.render_params.x + 0.5) == u32(Vfx_Render_Mode.Liquid) {
			has_liq = true
			break
		}
		sub_idx := int(em.p2p_extra.z)
		if sub_idx >= 0 && sub_idx < VFX_MAX_EMITTERS && em.p2p_extra.w > 0.5 {
			if u32(_vfx_gpu.emitters_cpu[sub_idx].render_params.x + 0.5) == u32(Vfx_Render_Mode.Liquid) {
				has_liq = true
				break
			}
		}
	}
	_vfx_gpu.has_liquid_emitters = has_liq
}

gpu_particles_queue_emitter :: proc(slot: int, emitter: Gpu_Vfx_Emitter) {
	if slot < 0 || slot >= VFX_MAX_EMITTERS do return
	if !_gpu_particles_ensure_init() do return
	_vfx_gpu.emitters_cpu[slot] = emitter
	_vfx_gpu.user_slot_occupied[slot] = true
	_vfx_gpu.emitters_dirty = true
	_gpu_particles_recompute_liquid_flag()
}

gpu_particles_clear_emitter :: proc(slot: int) {
	if slot < 0 || slot >= VFX_MAX_EMITTERS do return
	if !_vfx_gpu.initialized do return
	_vfx_gpu.emitters_cpu[slot] = {}
	_vfx_gpu.user_slot_occupied[slot] = false
	_vfx_gpu.emitters_dirty = true
	_gpu_particles_recompute_liquid_flag()
}

gpu_particles_queue_spawn :: proc(req: Gpu_Vfx_Spawn_Req) {
	if !_gpu_particles_ensure_init() do return
	if len(_vfx_gpu.spawn_reqs_cpu) >= VFX_MAX_SPAWN_REQS do return
	prev := context.allocator
	context.allocator = runtime.default_allocator()
	defer context.allocator = prev
	append(&_vfx_gpu.spawn_reqs_cpu, req)
	_vfx_gpu.has_activity = true
	_vfx_gpu.last_spawn_seq = _vfx_gpu.download_seq_counter + 1
}

gpu_particles_clear_pool :: proc() {
	_vfx_gpu.needs_init = true
	_vfx_gpu.parity = 0
	clear(&_vfx_gpu.spawn_reqs_cpu)
	_vfx_gpu.has_activity = false
	_vfx_gpu.has_liquid_emitters = false
	_vfx_gpu.user_slot_occupied = {}
	_vfx_gpu.emitters_cpu = {}
	_vfx_gpu.emitters_dirty = true
	_vfx_gpu.last_telemetry = {}
	_vfx_gpu.last_contact_count = 0
	_vfx_gpu.last_spawn_seq = 0
	// Advance `last_polled_seq` past any in-flight GPU readbacks from the previous scene/play session
	// so old-world fences still release cleanly on poll without dispatching stale contacts!
	_vfx_gpu.last_polled_seq = _vfx_gpu.download_seq_counter + 1
}

gpu_particles_step :: proc(dt, time_sec: f32, wind: [3]f32, sub_emit_enable := true) {
	if !_gpu_particles_ensure_init() do return
	_vfx_gpu.step_pending = true
	_vfx_gpu.step_dt      = clamp(dt, 0.0001, 0.05)
	_vfx_gpu.step_time    = time_sec
	_vfx_gpu.step_wind    = wind
	_vfx_gpu.step_sub_en  = sub_emit_enable
	_vfx_gpu.frame_seed  += 1
}

gpu_particles_set_volumetric_tuning :: proc(smoke_density, radiance_boost, forward_scatter_g: f32) {
	_vfx_gpu.smoke_density     = clamp(smoke_density, 0.1, 4.0)
	_vfx_gpu.radiance_boost    = clamp(radiance_boost, 0.0, 4.0)
	_vfx_gpu.forward_scatter_g = clamp(forward_scatter_g, -0.7, 0.8)
}

gpu_particles_get_volumetric_tuning :: proc() -> (smoke_density, radiance_boost, forward_scatter_g: f32) {
	return _vfx_gpu.smoke_density, _vfx_gpu.radiance_boost, _vfx_gpu.forward_scatter_g
}

// Non-blocking poll of triple-buffered async GPU contact events & telemetry
gpu_particles_poll_async_results :: proc() -> (telemetry: Gpu_Vfx_Telemetry, contacts: []Gpu_Vfx_Contact, updated: bool) {
	if _gfx.device == nil || !_vfx_gpu.initialized {
		return _vfx_gpu.last_telemetry, nil, false
	}

	dl_size := u32(size_of(Gpu_Vfx_Telemetry) + VFX_MAX_CONTACTS * size_of(Gpu_Vfx_Contact))
	// Poll ready download ring slots in strictly ascending `submit_seq` order so a stale
	// earlier readback with `alive_count == 0` can never overwrite a newer burst's telemetry
	// or prematurely clear `has_activity` and freeze live particles.
	// Accumulate contacts across ALL slots completed in this poll (never overwrite earlier slots!).
	acc_contacts := 0
	for _ in 0 ..< _VFX_DOWNLOAD_RING {
		best_i := -1
		best_seq := u64(max(u64))
		for i in 0 ..< _VFX_DOWNLOAD_RING {
			slot := &_vfx_gpu.download_ring[i]
			if !slot.pending || slot.fence == nil do continue
			if sdl.QueryGPUFence(_gfx.device, slot.fence) == _gfx.fence_query_inverted do continue
			if slot.submit_seq < best_seq {
				best_seq = slot.submit_seq
				best_i = i
			}
		}
		if best_i < 0 do break

		slot := &_vfx_gpu.download_ring[best_i]
		_ = sdl.WaitForGPUFences(_gfx.device, true, &slot.fence, 1)

		if slot.submit_seq >= _vfx_gpu.last_polled_seq {
			mapped := sdl.MapGPUTransferBuffer(_gfx.device, slot.transfer, false)
			if mapped != nil {
				bytes := ([^]u8)(mapped)[:dl_size]
				mem_tel := (^Gpu_Vfx_Telemetry)(raw_data(bytes[:size_of(Gpu_Vfx_Telemetry)]))^
				_vfx_gpu.last_telemetry = mem_tel

				cnt := min(int(mem_tel.contact_count), VFX_MAX_CONTACTS)
				if cnt > 0 && acc_contacts < VFX_MAX_CONTACTS {
					take := min(cnt, VFX_MAX_CONTACTS - acc_contacts)
					src_contacts := slice.reinterpret([]Gpu_Vfx_Contact, bytes[size_of(Gpu_Vfx_Telemetry):])
					copy(_vfx_gpu.last_contacts[acc_contacts : acc_contacts + take], src_contacts[:take])
					acc_contacts += take
				}
				sdl.UnmapGPUTransferBuffer(_gfx.device, slot.transfer)
				_vfx_gpu.last_polled_seq = slot.submit_seq
				updated = true
			}
		}
		sdl.ReleaseGPUFence(_gfx.device, slot.fence)
		slot.fence   = nil
		slot.pending = false
	}
	if updated {
		_vfx_gpu.last_contact_count = acc_contacts
	}

	any_pending := _vfx_gpu.queued_download_slot >= 0
	if !any_pending {
		for i in 0 ..< _VFX_DOWNLOAD_RING {
			if _vfx_gpu.download_ring[i].pending {
				any_pending = true
				break
			}
		}
	}
	if updated &&
	   !any_pending &&
	   _vfx_gpu.last_polled_seq >= _vfx_gpu.download_seq_counter &&
	   _vfx_gpu.last_polled_seq >= _vfx_gpu.last_spawn_seq &&
	   _vfx_gpu.last_telemetry.alive_count == 0 &&
	   len(_vfx_gpu.spawn_reqs_cpu) == 0 &&
	   _vfx_gpu.last_telemetry.sub_spawns == 0 {
		_vfx_gpu.has_activity = false
	}
	return _vfx_gpu.last_telemetry, _vfx_gpu.last_contacts[:_vfx_gpu.last_contact_count], updated
}

gpu_particles_is_active :: proc() -> bool {
	if !_vfx_gpu.initialized do return false
	if _vfx_gpu.has_activity ||
	   len(_vfx_gpu.spawn_reqs_cpu) > 0 ||
	   _vfx_gpu.last_telemetry.alive_count > 0 ||
	   _vfx_gpu.last_telemetry.sub_spawns > 0 ||
	   _vfx_gpu.queued_download_slot >= 0 {
		return true
	}
	for i in 0 ..< _VFX_DOWNLOAD_RING {
		if _vfx_gpu.download_ring[i].pending do return true
	}
	return false
}

gpu_particles_last_telemetry :: proc() -> Gpu_Vfx_Telemetry {
	return _vfx_gpu.last_telemetry
}

// Frame fence integration helpers called from gfx.odin frame_end()
@(private)
_gpu_particles_has_queued_download :: proc() -> bool {
	return _vfx_gpu.initialized && _vfx_gpu.queued_download_slot >= 0
}

@(private)
_gpu_particles_attach_download_fence :: proc(fence: ^sdl.GPUFence) {
	idx := _vfx_gpu.queued_download_slot
	_vfx_gpu.queued_download_slot = -1
	if idx < 0 || idx >= _VFX_DOWNLOAD_RING {
		if fence != nil && _gfx.device != nil do sdl.ReleaseGPUFence(_gfx.device, fence)
		return
	}
	if fence == nil {
		_vfx_gpu.download_ring[idx].pending = false
		return
	}
	_vfx_gpu.download_ring[idx].fence   = fence
	_vfx_gpu.download_ring[idx].pending = true
}

@(private)
_gpu_particles_cancel_queued_download :: proc() {
	idx := _vfx_gpu.queued_download_slot
	_vfx_gpu.queued_download_slot = -1
	if idx >= 0 && idx < _VFX_DOWNLOAD_RING {
		_vfx_gpu.download_ring[idx].pending = false
	}
}

@(private = "file")
_vfx_dispatch_init :: proc(cmd: ^sdl.GPUCommandBuffer) {
	rw := [6]sdl.GPUStorageBufferReadWriteBinding{
		{buffer = _vfx_gpu.buf_particles[0], cycle = true},
		{buffer = _vfx_gpu.buf_counters, cycle = true},
		{buffer = _vfx_gpu.buf_dead_stack, cycle = true},
		{buffer = _vfx_gpu.buf_hash_counts, cycle = true},
		{buffer = _vfx_gpu.buf_indirect, cycle = true},
		{buffer = _vfx_gpu.buf_ribbon, cycle = true},
	}
	cp := sdl.BeginGPUComputePass(cmd, nil, 0, &rw[0], 6)
	if cp == nil do return
	sdl.BindGPUComputePipeline(cp, _vfx_gpu.init_pipe)
	ubo := [4]u32{VFX_MAX_PARTICLES, VFX_HASH_BUCKETS, VFX_MAX_RIBBONS * VFX_RIBBON_HISTORY, 0}
	sdl.PushGPUComputeUniformData(cmd, 0, &ubo, size_of(ubo))
	sdl.DispatchGPUCompute(cp, u32((VFX_MAX_PARTICLES + 255) / 256), 1, 1)
	sdl.EndGPUComputePass(cp)
	_vfx_gpu.needs_init = false
	_vfx_gpu.parity = 0
}

@(private = "file")
_vfx_execute_step_passes :: proc(
	cmd:            ^sdl.GPUCommandBuffer,
	queue_download: bool,
	force_sync_dl:  bool = false,
	dt_override:    f32 = -1,
	enable_sdf:     bool = true,
	enable_p2p:     bool = true,
) {
	if _vfx_gpu.needs_init {
		_vfx_dispatch_init(cmd)
		if _vfx_gpu.needs_init do return
	}

	req_count := min(len(_vfx_gpu.spawn_reqs_cpu), VFX_MAX_SPAWN_REQS)
	if req_count > 0 {
		_vfx_gpu.has_activity = true
	}

	// Upload dirty emitters & spawn requests in ONE copy pass
	req_uploaded := false
	if _vfx_gpu.emitters_dirty || req_count > 0 {
		mapped := sdl.MapGPUTransferBuffer(_gfx.device, _vfx_gpu.upload_transfer, true)
		if mapped != nil {
			emit_bytes := u32(VFX_MAX_EMITTERS * size_of(Gpu_Vfx_Emitter))
			req_bytes  := u32(req_count * size_of(Gpu_Vfx_Spawn_Req))
			dst_slice  := ([^]u8)(mapped)[:emit_bytes + req_bytes]
			if _vfx_gpu.emitters_dirty {
				copy(dst_slice[:emit_bytes], slice.reinterpret([]u8, _vfx_gpu.emitters_cpu[:]))
			}
			if req_count > 0 {
				copy(dst_slice[emit_bytes:emit_bytes + req_bytes], slice.reinterpret([]u8, _vfx_gpu.spawn_reqs_cpu[:req_count]))
			}
			sdl.UnmapGPUTransferBuffer(_gfx.device, _vfx_gpu.upload_transfer)

			cp_up := sdl.BeginGPUCopyPass(cmd)
			if cp_up != nil {
				if _vfx_gpu.emitters_dirty {
					sdl.UploadToGPUBuffer(
						cp_up,
						sdl.GPUTransferBufferLocation{transfer_buffer = _vfx_gpu.upload_transfer, offset = 0},
						sdl.GPUBufferRegion{buffer = _vfx_gpu.buf_emitters, offset = 0, size = emit_bytes},
						true,
					)
					_vfx_gpu.emitters_dirty = false
				}
				if req_count > 0 {
					sdl.UploadToGPUBuffer(
						cp_up,
						sdl.GPUTransferBufferLocation{transfer_buffer = _vfx_gpu.upload_transfer, offset = emit_bytes},
						sdl.GPUBufferRegion{buffer = _vfx_gpu.buf_spawn_reqs, offset = 0, size = req_bytes},
						true,
					)
					req_uploaded = true
				}
				sdl.EndGPUCopyPass(cp_up)
			}
		}
	}

	if !_vfx_gpu.has_activity {
		return
	}

	alive_in  := _vfx_gpu.buf_alive[_vfx_gpu.parity & 1]
	alive_out := _vfx_gpu.buf_alive[(_vfx_gpu.parity + 1) & 1]
	part_in   := _vfx_gpu.buf_particles[_vfx_gpu.parity & 1]
	part_out  := _vfx_gpu.buf_particles[(_vfx_gpu.parity + 1) & 1]

	// 1. Hash clear & frame counters reset
	{
		rw := [2]sdl.GPUStorageBufferReadWriteBinding{
			{buffer = _vfx_gpu.buf_counters, cycle = false},
			{buffer = _vfx_gpu.buf_hash_counts, cycle = false},
		}
		if cp := sdl.BeginGPUComputePass(cmd, nil, 0, &rw[0], 2); cp != nil {
			sdl.BindGPUComputePipeline(cp, _vfx_gpu.hash_clear_pipe)
			ubo := [4]u32{enable_p2p ? VFX_HASH_BUCKETS : 0, _vfx_gpu.frame_seed, 0, 0}
			sdl.PushGPUComputeUniformData(cmd, 0, &ubo, size_of(ubo))
			gx := enable_p2p ? u32((VFX_HASH_BUCKETS + 255) / 256) : u32(1)
			sdl.DispatchGPUCompute(cp, gx, 1, 1)
			sdl.EndGPUComputePass(cp)
		}
	}

	// 2. CPU Spawn pass (pass_mode = 0 -> alive_in)
	if req_uploaded && req_count > 0 {
		max_cnt: u32 = 1
		for i in 0 ..< req_count {
			c := min(_vfx_gpu.spawn_reqs_cpu[i].count, u32(VFX_MAX_PARTICLES))
			if c > max_cnt do max_cnt = c
		}
		rw := [5]sdl.GPUStorageBufferReadWriteBinding{
			{buffer = part_in, cycle = false},
			{buffer = _vfx_gpu.buf_counters, cycle = false},
			{buffer = alive_in, cycle = false},
			{buffer = _vfx_gpu.buf_dead_stack, cycle = false},
			{buffer = _vfx_gpu.buf_draw_lists, cycle = false},
		}
		if cp := sdl.BeginGPUComputePass(cmd, nil, 0, &rw[0], 5); cp != nil {
			sdl.BindGPUComputePipeline(cp, _vfx_gpu.spawn_pipe)
			ro := [2]^sdl.GPUBuffer{_vfx_gpu.buf_emitters, _vfx_gpu.buf_spawn_reqs}
			sdl.BindGPUComputeStorageBuffers(cp, 0, &ro[0], 2)
			ubo := [4]u32{u32(req_count), 0, _vfx_gpu.frame_seed, VFX_MAX_PARTICLES}
			sdl.PushGPUComputeUniformData(cmd, 0, &ubo, size_of(ubo))
			gx := max((max_cnt + 63) / 64, 1)
			sdl.DispatchGPUCompute(cp, gx, u32(req_count), 1)
			sdl.EndGPUComputePass(cp)
			clear(&_vfx_gpu.spawn_reqs_cpu)
		}

		// 3. Pre-sim finalize (only needed when CPU spawns grew alive_in)
		rw_f2 := [3]sdl.GPUStorageBufferReadWriteBinding{
			{buffer = _vfx_gpu.buf_counters, cycle = false},
			{buffer = _vfx_gpu.buf_indirect, cycle = false},
			{buffer = _vfx_gpu.buf_telemetry, cycle = false},
		}
		if cp := sdl.BeginGPUComputePass(cmd, nil, 0, &rw_f2[0], 3); cp != nil {
			sdl.BindGPUComputePipeline(cp, _vfx_gpu.finalize_pipe)
			ubo := [4]u32{2, VFX_MAX_PARTICLES, _VFX_SIM_GROUP_SIZE, 0}
			sdl.PushGPUComputeUniformData(cmd, 0, &ubo, size_of(ubo))
			sdl.DispatchGPUCompute(cp, 1, 1, 1)
			sdl.EndGPUComputePass(cp)
		}
	}

	// 4. Spatial Hash Build (indirect disp_sim at offset 0)
	if enable_p2p {
		rw := [3]sdl.GPUStorageBufferReadWriteBinding{
			{buffer = _vfx_gpu.buf_counters, cycle = false},
			{buffer = _vfx_gpu.buf_hash_counts, cycle = false},
			{buffer = _vfx_gpu.buf_hash_slots, cycle = false},
		}
		if cp := sdl.BeginGPUComputePass(cmd, nil, 0, &rw[0], 3); cp != nil {
			sdl.BindGPUComputePipeline(cp, _vfx_gpu.hash_build_pipe)
			ro := [3]^sdl.GPUBuffer{part_in, alive_in, _vfx_gpu.buf_emitters}
			sdl.BindGPUComputeStorageBuffers(cp, 0, &ro[0], 3)
			ubo := [4]f32{1.0 / VFX_HASH_CELL_SIZE, 0, 0, 0}
			sdl.PushGPUComputeUniformData(cmd, 0, &ubo, size_of(ubo))
			sdl.DispatchGPUComputeIndirect(cp, _vfx_gpu.buf_indirect, 0)
			sdl.EndGPUComputePass(cp)
		}
	}

	// 5. Core Physics + 2-Cascade World SDF + 2x2x2 P2P Spatial Hash Simulation
	sdf_near, sdf_far, _, _, _, _, sdf_u := _sdf_gpu_textures_and_uniforms()
	if !enable_sdf {
		sdf_u.sdf_info.x = 0.0
	}
	dt := dt_override > 0 ? dt_override : _vfx_gpu.step_dt
	{
		rw := [8]sdl.GPUStorageBufferReadWriteBinding{
			{buffer = part_out, cycle = false},
			{buffer = _vfx_gpu.buf_counters, cycle = false},
			{buffer = alive_out, cycle = false},
			{buffer = _vfx_gpu.buf_dead_stack, cycle = false},
			{buffer = _vfx_gpu.buf_draw_lists, cycle = false},
			{buffer = _vfx_gpu.buf_contacts, cycle = false},
			{buffer = _vfx_gpu.buf_sub_reqs, cycle = false},
			{buffer = _vfx_gpu.buf_ribbon, cycle = false},
		}
		if cp := sdl.BeginGPUComputePass(cmd, nil, 0, &rw[0], 8); cp != nil {
			sdl.BindGPUComputePipeline(cp, _vfx_gpu.sim_pipe)
			smp := _gfx.sampler_linear_no_aniso != nil ? _gfx.sampler_linear_no_aniso : _gfx.sampler_linear
			smps := [2]sdl.GPUTextureSamplerBinding{
				{texture = sdf_near, sampler = smp},
				{texture = sdf_far, sampler = smp},
			}
			sdl.BindGPUComputeSamplers(cp, 0, &smps[0], 2)
			ro := [5]^sdl.GPUBuffer{alive_in, _vfx_gpu.buf_emitters, _vfx_gpu.buf_hash_counts, _vfx_gpu.buf_hash_slots, part_in}
			sdl.BindGPUComputeStorageBuffers(cp, 0, &ro[0], 5)
			ubo := _Vfx_Sim_UBO{
				dt_time              = {dt, _vfx_gpu.step_time, 1.0 / VFX_HASH_CELL_SIZE, f32(VFX_MAX_PARTICLES)},
				wind_sub             = {_vfx_gpu.step_wind.x, _vfx_gpu.step_wind.y, _vfx_gpu.step_wind.z, _vfx_gpu.step_sub_en ? 1.0 : 0.0},
				sdf_info             = sdf_u.sdf_info,
				sdf_near_origin_step = sdf_u.sdf_near_origin_step,
				sdf_far_origin_step  = sdf_u.sdf_far_origin_step,
				flags                = {_vfx_gpu.frame_seed, VFX_MAX_CONTACTS, VFX_MAX_SPAWN_REQS, enable_p2p ? 1 : 0},
			}
			sdl.PushGPUComputeUniformData(cmd, 0, &ubo, size_of(ubo))
			sdl.DispatchGPUComputeIndirect(cp, _vfx_gpu.buf_indirect, 0)
			sdl.EndGPUComputePass(cp)
		}
	}

	// 6 & 7. Same-frame 0-latency GPU Sub-Spawn pass (only dispatched if enabled)
	if _vfx_gpu.step_sub_en {
		rw_f0 := [3]sdl.GPUStorageBufferReadWriteBinding{
			{buffer = _vfx_gpu.buf_counters, cycle = false},
			{buffer = _vfx_gpu.buf_indirect, cycle = false},
			{buffer = _vfx_gpu.buf_telemetry, cycle = false},
		}
		if cp := sdl.BeginGPUComputePass(cmd, nil, 0, &rw_f0[0], 3); cp != nil {
			sdl.BindGPUComputePipeline(cp, _vfx_gpu.finalize_pipe)
			ubo := [4]u32{0, VFX_MAX_PARTICLES, _VFX_SIM_GROUP_SIZE, 0}
			sdl.PushGPUComputeUniformData(cmd, 0, &ubo, size_of(ubo))
			sdl.DispatchGPUCompute(cp, 1, 1, 1)
			sdl.EndGPUComputePass(cp)
		}

		rw := [5]sdl.GPUStorageBufferReadWriteBinding{
			{buffer = part_out, cycle = false},
			{buffer = _vfx_gpu.buf_counters, cycle = false},
			{buffer = alive_out, cycle = false},
			{buffer = _vfx_gpu.buf_dead_stack, cycle = false},
			{buffer = _vfx_gpu.buf_draw_lists, cycle = false},
		}
		if cp := sdl.BeginGPUComputePass(cmd, nil, 0, &rw[0], 5); cp != nil {
			sdl.BindGPUComputePipeline(cp, _vfx_gpu.spawn_pipe)
			ro := [2]^sdl.GPUBuffer{_vfx_gpu.buf_emitters, _vfx_gpu.buf_sub_reqs}
			sdl.BindGPUComputeStorageBuffers(cp, 0, &ro[0], 2)
			ubo := [4]u32{0, 1, _vfx_gpu.frame_seed + 1337, VFX_MAX_PARTICLES}
			sdl.PushGPUComputeUniformData(cmd, 0, &ubo, size_of(ubo))
			sdl.DispatchGPUComputeIndirect(cp, _vfx_gpu.buf_indirect, 16)
			sdl.EndGPUComputePass(cp)
		}
	}

	// 8. Finalize stage=1 -> flips parity, sets draw indirect commands, copies telemetry summary
	{
		rw := [3]sdl.GPUStorageBufferReadWriteBinding{
			{buffer = _vfx_gpu.buf_counters, cycle = false},
			{buffer = _vfx_gpu.buf_indirect, cycle = false},
			{buffer = _vfx_gpu.buf_telemetry, cycle = false},
		}
		if cp := sdl.BeginGPUComputePass(cmd, nil, 0, &rw[0], 3); cp != nil {
			sdl.BindGPUComputePipeline(cp, _vfx_gpu.finalize_pipe)
			ubo := [4]u32{1, VFX_MAX_PARTICLES, _VFX_SIM_GROUP_SIZE, 0}
			sdl.PushGPUComputeUniformData(cmd, 0, &ubo, size_of(ubo))
			sdl.DispatchGPUCompute(cp, 1, 1, 1)
			sdl.EndGPUComputePass(cp)
		}
	}

	_vfx_gpu.parity ~= 1

	// 9. Async Non-Blocking Download into Triple-Buffered Ring
	if queue_download && _vfx_gpu.queued_download_slot < 0 {
		slot_idx := -1
		for offset in 0 ..< _VFX_DOWNLOAD_RING {
			idx := (_vfx_gpu.download_cursor + offset) % _VFX_DOWNLOAD_RING
			if force_sync_dl || !_vfx_gpu.download_ring[idx].pending {
				slot_idx = idx
				break
			}
		}
		if slot_idx >= 0 {
			_vfx_gpu.download_cursor = (slot_idx + 1) % _VFX_DOWNLOAD_RING
			dl_cp := sdl.BeginGPUCopyPass(cmd)
			if dl_cp != nil {
				tb := _vfx_gpu.download_ring[slot_idx].transfer
				tel_sz := u32(size_of(Gpu_Vfx_Telemetry))
				con_sz := u32(VFX_MAX_CONTACTS * size_of(Gpu_Vfx_Contact))
				sdl.DownloadFromGPUBuffer(
					dl_cp,
					sdl.GPUBufferRegion{buffer = _vfx_gpu.buf_telemetry, offset = 0, size = tel_sz},
					sdl.GPUTransferBufferLocation{transfer_buffer = tb, offset = 0},
				)
				sdl.DownloadFromGPUBuffer(
					dl_cp,
					sdl.GPUBufferRegion{buffer = _vfx_gpu.buf_contacts, offset = 0, size = con_sz},
					sdl.GPUTransferBufferLocation{transfer_buffer = tb, offset = tel_sz},
				)
				sdl.EndGPUCopyPass(dl_cp)
				_vfx_gpu.download_seq_counter += 1
				_vfx_gpu.download_ring[slot_idx].submit_seq = _vfx_gpu.download_seq_counter
				_vfx_gpu.queued_download_slot = slot_idx
			}
		}
	}
}

// Called from pass.odin pass_end BEFORE the first render pass
@(private)
_gpu_particles_flush_compute :: proc(cmd: ^sdl.GPUCommandBuffer) {
	if cmd == nil || !_vfx_gpu.initialized || !_vfx_gpu.step_pending do return
	_vfx_gpu.step_pending = false
	_vfx_execute_step_passes(cmd, queue_download = true)
}

// Called from pass.odin pass_end INSIDE the 3D render pass (both HDR Scene/Game & swapchain)
@(private)
_gpu_particles_draw_in_pass :: proc(
	cmd:      ^sdl.GPUCommandBuffer,
	rp:       ^sdl.GPURenderPass,
	is_hdr:   bool,
	vp:       matrix[4, 4]f32,
	cam_pos:  [3]f32,
	inv_view: matrix[4, 4]f32,
	light_u:  _Light_Uniform,
) {
	if cmd == nil || rp == nil || !_vfx_gpu.initialized || !_vfx_gpu.has_activity || _vfx_gpu.needs_init do return

	hdr_i := is_hdr ? 1 : 0
	// Extract camera right & up from inv_view columns (fallback if identity)
	right := [3]f32{inv_view[0, 0], inv_view[1, 0], inv_view[2, 0]}
	up    := [3]f32{inv_view[0, 1], inv_view[1, 1], inv_view[2, 1]}
	rlen := math.sqrt(right.x*right.x + right.y*right.y + right.z*right.z)
	ulen := math.sqrt(up.x*up.x + up.y*up.y + up.z*up.z)
	if rlen > 1e-4 {
		right /= rlen
	} else {
		right = {1, 0, 0}
	}
	if ulen > 1e-4 {
		up /= ulen
	} else {
		up = {0, 1, 0}
	}

	sdf_near, sdf_far, rad_near, rad_far, _, _, sdf_u := _sdf_gpu_textures_and_uniforms()
	frag_smps := [4]sdl.GPUTextureSamplerBinding{
		{texture = sdf_near, sampler = _gfx.sampler_linear_no_aniso},
		{texture = sdf_far, sampler = _gfx.sampler_linear_no_aniso},
		{texture = rad_near, sampler = _gfx.sampler_linear_no_aniso},
		{texture = rad_far, sampler = _gfx.sampler_linear_no_aniso},
	}

	// Build compact Fragment Lighting UBO from scene lights
	frag_ubo := _Vfx_Frag_UBO{
		cam_pos              = {cam_pos.x, cam_pos.y, cam_pos.z, 1},
		sun_dir_amb          = {0.42, 0.84, 0.34, clamp(light_u.ambient_count.x, 0.05, 1.5)},
		sun_col_count        = {1.0, 0.98, 0.95, 0},
		sdf_info             = sdf_u.sdf_info,
		sdf_near_origin_step = sdf_u.sdf_near_origin_step,
		sdf_far_origin_step  = sdf_u.sdf_far_origin_step,
		vol_params           = {_vfx_gpu.step_time, _vfx_gpu.smoke_density, _vfx_gpu.radiance_boost, _vfx_gpu.forward_scatter_g},
	}
	total_lights := min(int(light_u.ambient_count.y + 0.5), MAX_LIGHTS)
	found_dir := false
	pt_n := 0
	for li in 0 ..< total_lights {
		l := light_u.lights[li]
		if l.pos_type.w < 0.5 && !found_dir {
			found_dir = true
			to_sun := [3]f32{-l.dir_range.x, -l.dir_range.y, -l.dir_range.z}
			slen := math.sqrt(to_sun.x*to_sun.x + to_sun.y*to_sun.y + to_sun.z*to_sun.z)
			if slen > 1e-4 do to_sun /= slen
			frag_ubo.sun_dir_amb = {to_sun.x, to_sun.y, to_sun.z, frag_ubo.sun_dir_amb.w}
			frag_ubo.sun_col_count.rgb = l.color_outer.rgb
		} else if l.pos_type.w >= 0.5 && pt_n < _VFX_MAX_FRAG_LIGHTS {
			frag_ubo.point_pos_rad[pt_n] = {l.pos_type.x, l.pos_type.y, l.pos_type.z, max(l.dir_range.w, 1.0)}
			frag_ubo.point_col[pt_n]     = {l.color_outer.r, l.color_outer.g, l.color_outer.b, 1}
			pt_n += 1
		}
	}
	frag_ubo.sun_col_count.w = f32(pt_n)

	p_vs_bufs := [3]^sdl.GPUBuffer{_vfx_gpu.buf_particles[_vfx_gpu.parity & 1], _vfx_gpu.buf_draw_lists, _vfx_gpu.buf_emitters}
	sdl.PushGPUFragmentUniformData(cmd, 0, &frag_ubo, size_of(frag_ubo))

	draw_billboard_pass :: proc(
		cmd: ^sdl.GPUCommandBuffer,
		rp:  ^sdl.GPURenderPass,
		pipe: ^sdl.GPUGraphicsPipeline,
		vs_bufs: ^[3]^sdl.GPUBuffer,
		frag_smps: ^[4]sdl.GPUTextureSamplerBinding,
		vp: matrix[4, 4]f32,
		right, up, cam_pos: [3]f32,
		list_offset: u32,
		indirect_byte_off: u32,
	) {
		sdl.BindGPUGraphicsPipeline(rp, pipe)
		sdl.BindGPUVertexStorageBuffers(rp, 0, &vs_bufs[0], 3)
		sdl.BindGPUFragmentSamplers(rp, 0, &frag_smps[0], 4)
		v_ubo := _Vfx_Vert_UBO{
			view_proj       = vp,
			cam_right       = right,
			list_offset     = list_offset,
			cam_up_time     = {up.x, up.y, up.z, _vfx_gpu.step_time},
			cam_pos_stretch = {cam_pos.x, cam_pos.y, cam_pos.z, 1},
		}
		sdl.PushGPUVertexUniformData(cmd, 0, &v_ubo, size_of(v_ubo))
		sdl.DrawGPUPrimitivesIndirect(rp, _vfx_gpu.buf_indirect, indirect_byte_off, 1)
	}

	// 1. Volumetric Alpha Smoke (offset = 2 * VFX_MAX_PARTICLES, indirect offset = 64)
	draw_billboard_pass(cmd, rp, _vfx_gpu.gfx_pipes[hdr_i][.Smoke_Alpha], &p_vs_bufs, &frag_smps, vp, right, up, cam_pos, u32(2 * VFX_MAX_PARTICLES), 64)
	// 2. Alpha Sprites (offset = VFX_MAX_PARTICLES, indirect offset = 48)
	draw_billboard_pass(cmd, rp, _vfx_gpu.gfx_pipes[hdr_i][.Sprite_Alpha], &p_vs_bufs, &frag_smps, vp, right, up, cam_pos, u32(VFX_MAX_PARTICLES), 48)
	// 3. Additive Glowing Sparks & Fire (offset = 0, indirect offset = 32)
	draw_billboard_pass(cmd, rp, _vfx_gpu.gfx_pipes[hdr_i][.Sprite_Add], &p_vs_bufs, &frag_smps, vp, right, up, cam_pos, 0, 32)

	// 4 & 5. Ribbons (Alpha = 96, Additive = 80)
	r_vs_bufs := [2]^sdl.GPUBuffer{_vfx_gpu.buf_counters, _vfx_gpu.buf_ribbon}
	r_frag_ubo := [4]f32{_vfx_gpu.step_time, 1.8, 1.4, 16.0}
	sdl.PushGPUFragmentUniformData(cmd, 0, &r_frag_ubo, size_of(r_frag_ubo))

	for r_pass in 0 ..< 2 {
		is_add := r_pass == 1
		pipe := _vfx_gpu.gfx_pipes[hdr_i][is_add ? .Ribbon_Add : .Ribbon_Alpha]
		sdl.BindGPUGraphicsPipeline(rp, pipe)
		sdl.BindGPUVertexStorageBuffers(rp, 0, &r_vs_bufs[0], 2)
		r_ubo := _Vfx_Ribbon_Vert_UBO{
			view_proj     = vp,
			cam_pos_blend = {cam_pos.x, cam_pos.y, cam_pos.z, is_add ? 0.0 : 1.0},
			time_unused   = {_vfx_gpu.step_time, 0, 0, 0},
		}
		sdl.PushGPUVertexUniformData(cmd, 0, &r_ubo, size_of(r_ubo))
		sdl.DrawGPUPrimitivesIndirect(rp, _vfx_gpu.buf_indirect, is_add ? 80 : 96, 1)
	}
}

// Low-level headless GPU command/profiler primitives consumed by editor-side `vfx_bench`.
@(private = "file")
_vfx_submit_and_wait :: proc(cmd: ^sdl.GPUCommandBuffer) -> (ms: f64, ok: bool) {
	t0 := time.tick_now()
	f := sdl.SubmitGPUCommandBufferAndAcquireFence(cmd)
	if f == nil do return time.duration_milliseconds(time.tick_since(t0)), false
	wait_ok := sdl.WaitForGPUFences(_gfx.device, true, &f, 1)
	sdl.ReleaseGPUFence(_gfx.device, f)
	return time.duration_milliseconds(time.tick_since(t0)), wait_ok
}

gpu_particles_bench_prepare :: proc() -> bool {
	if _gfx.device == nil || !_gpu_particles_ensure_init() do return false
	_ = sdl.WaitForGPUIdle(_gfx.device)
	_vfx_gpu.queued_download_slot = -1
	for i in 0 ..< _VFX_DOWNLOAD_RING {
		if _vfx_gpu.download_ring[i].fence != nil {
			sdl.ReleaseGPUFence(_gfx.device, _vfx_gpu.download_ring[i].fence)
			_vfx_gpu.download_ring[i].fence = nil
		}
		_vfx_gpu.download_ring[i].pending = false
	}
	gpu_particles_clear_pool()
	return true
}

gpu_particles_bench_formats :: proc() -> (hdr_fmt, depth_fmt: sdl.GPUTextureFormat) {
	return _gfx.hdr_format, _gfx.depth_format
}

gpu_particles_bench_step_sync :: proc(
	dt, elapsed: f32,
	wind: [3]f32,
	sub_en, enable_sdf, enable_p2p, queue_dl, clear_sdf_fallbacks: bool,
	rt_color, rt_albedo, rt_depth: ^sdl.GPUTexture,
) -> (ms: f64, ok: bool) {
	if _gfx.device == nil || !_vfx_gpu.initialized do return 0, false
	_vfx_gpu.step_dt     = dt
	_vfx_gpu.step_time   = elapsed
	_vfx_gpu.step_wind   = wind
	_vfx_gpu.step_sub_en = sub_en
	_vfx_gpu.frame_seed += 1
	cmd := sdl.AcquireGPUCommandBuffer(_gfx.device)
	if cmd == nil do return 0, false
	if clear_sdf_fallbacks do _sdf_clear_1x1_fallbacks(cmd)
	_vfx_execute_step_passes(cmd, queue_download = queue_dl, force_sync_dl = true, dt_override = dt, enable_sdf = enable_sdf, enable_p2p = enable_p2p)
	if rt_color != nil && rt_albedo != nil && rt_depth != nil {
		cts := [2]sdl.GPUColorTargetInfo{
			{texture = rt_color, load_op = .CLEAR, store_op = .STORE},
			{texture = rt_albedo, load_op = .CLEAR, store_op = .STORE},
		}
		dt_info := sdl.GPUDepthStencilTargetInfo{texture = rt_depth, load_op = .CLEAR, store_op = .STORE, clear_depth = 1.0}
		if rp := sdl.BeginGPURenderPass(cmd, &cts[0], 2, &dt_info); rp != nil {
			_gpu_particles_draw_in_pass(cmd, rp, true, _MAT4_IDENTITY, {0, 2, 10}, _MAT4_IDENTITY, _LIGHT_DEFAULT)
			sdl.EndGPURenderPass(rp)
		}
	}
	ms, ok = _vfx_submit_and_wait(cmd)
	if !ok do _vfx_gpu.queued_download_slot = -1
	return ms, ok
}

gpu_particles_bench_readback :: proc() -> (tel: Gpu_Vfx_Telemetry, contacts_n: i32) {
	if _gfx.device == nil || !_vfx_gpu.initialized || _vfx_gpu.queued_download_slot < 0 || _vfx_gpu.queued_download_slot >= _VFX_DOWNLOAD_RING {
		return _vfx_gpu.last_telemetry, 0
	}
	idx := _vfx_gpu.queued_download_slot
	_vfx_gpu.queued_download_slot = -1
	tb := _vfx_gpu.download_ring[idx].transfer
	dl_size := u32(size_of(Gpu_Vfx_Telemetry) + VFX_MAX_CONTACTS * size_of(Gpu_Vfx_Contact))
	if mapped := sdl.MapGPUTransferBuffer(_gfx.device, tb, false); mapped != nil {
		bytes := ([^]u8)(mapped)[:dl_size]
		tel = (^Gpu_Vfx_Telemetry)(raw_data(bytes[:size_of(Gpu_Vfx_Telemetry)]))^
		_vfx_gpu.last_telemetry = tel
		cnt := min(int(tel.contact_count), VFX_MAX_CONTACTS)
		contacts_n = i32(cnt)
		if cnt > 0 {
			src := slice.reinterpret([]Gpu_Vfx_Contact, bytes[size_of(Gpu_Vfx_Telemetry):])
			copy(_vfx_gpu.last_contacts[:cnt], src[:cnt])
			_vfx_gpu.last_contact_count = cnt
		}
		sdl.UnmapGPUTransferBuffer(_gfx.device, tb)
	}
	_vfx_gpu.download_ring[idx].pending = false
	return tel, contacts_n
}

gpu_particles_bench_profile_stages :: proc(
	enable_sdf, enable_p2p: bool,
	rt_color, rt_albedo, rt_depth: ^sdl.GPUTexture,
	iters: int = 4,
) -> (clear_ms, hash_ms, base_ms, sdf_ms, p2p_ms, fin_ms, rnd_ms: f64) {
	if _gfx.device == nil || !_vfx_gpu.initialized || _vfx_gpu.needs_init do return
	sdf_near, sdf_far, _, _, _, _, sdf_u := _sdf_gpu_textures_and_uniforms()
	run_clear :: proc(buckets: u32) -> f64 {
		cmd := sdl.AcquireGPUCommandBuffer(_gfx.device)
		if cmd == nil do return 0
		rw := [2]sdl.GPUStorageBufferReadWriteBinding{{buffer = _vfx_gpu.buf_counters}, {buffer = _vfx_gpu.buf_hash_counts}}
		if cp := sdl.BeginGPUComputePass(cmd, nil, 0, &rw[0], 2); cp != nil {
			sdl.BindGPUComputePipeline(cp, _vfx_gpu.hash_clear_pipe)
			ubo := [4]u32{buckets, _vfx_gpu.frame_seed, 0, 0}
			sdl.PushGPUComputeUniformData(cmd, 0, &ubo, size_of(ubo))
			sdl.DispatchGPUCompute(cp, buckets > 0 ? u32((buckets + 255) / 256) : u32(1), 1, 1)
			sdl.EndGPUComputePass(cp)
		}
		ms, _ := _vfx_submit_and_wait(cmd)
		return ms
	}
	run_sim :: proc(sdf_en, p2p_en: bool, ai, ao, pi, po: ^sdl.GPUBuffer, sn, sf: ^sdl.GPUTexture, su_in: World_SDF_Uniform_Data) -> f64 {
		cmd := sdl.AcquireGPUCommandBuffer(_gfx.device)
		if cmd == nil do return 0
		rw := [8]sdl.GPUStorageBufferReadWriteBinding{
			{buffer = po}, {buffer = _vfx_gpu.buf_counters}, {buffer = ao}, {buffer = _vfx_gpu.buf_dead_stack},
			{buffer = _vfx_gpu.buf_draw_lists}, {buffer = _vfx_gpu.buf_contacts}, {buffer = _vfx_gpu.buf_sub_reqs}, {buffer = _vfx_gpu.buf_ribbon},
		}
		if cp := sdl.BeginGPUComputePass(cmd, nil, 0, &rw[0], 8); cp != nil {
			sdl.BindGPUComputePipeline(cp, _vfx_gpu.sim_pipe)
			smp := _gfx.sampler_linear_no_aniso != nil ? _gfx.sampler_linear_no_aniso : _gfx.sampler_linear
			smps := [2]sdl.GPUTextureSamplerBinding{{texture = sn, sampler = smp}, {texture = sf, sampler = smp}}
			sdl.BindGPUComputeSamplers(cp, 0, &smps[0], 2)
			ro := [5]^sdl.GPUBuffer{ai, _vfx_gpu.buf_emitters, _vfx_gpu.buf_hash_counts, _vfx_gpu.buf_hash_slots, pi}
			sdl.BindGPUComputeStorageBuffers(cp, 0, &ro[0], 5)
			su := su_in
			if !sdf_en do su.sdf_info.x = 0
			ubo := _Vfx_Sim_UBO{
				dt_time = {0.0001, 0, p2p_en ? (1.0 / VFX_HASH_CELL_SIZE) : 1.0, f32(VFX_MAX_PARTICLES)},
				sdf_info = su.sdf_info, sdf_near_origin_step = su.sdf_near_origin_step, sdf_far_origin_step = su.sdf_far_origin_step,
				flags = {1, VFX_MAX_CONTACTS, VFX_MAX_SPAWN_REQS, p2p_en ? 1 : 0},
			}
			sdl.PushGPUComputeUniformData(cmd, 0, &ubo, size_of(ubo))
			sdl.DispatchGPUComputeIndirect(cp, _vfx_gpu.buf_indirect, 0)
			sdl.EndGPUComputePass(cp)
		}
		ms, _ := _vfx_submit_and_wait(cmd)
		return ms
	}
	n := max(iters, 1)
	for _ in 0 ..< n {
		ai, ao := _vfx_gpu.buf_alive[_vfx_gpu.parity & 1], _vfx_gpu.buf_alive[(_vfx_gpu.parity + 1) & 1]
		pi, po := _vfx_gpu.buf_particles[_vfx_gpu.parity & 1], _vfx_gpu.buf_particles[(_vfx_gpu.parity + 1) & 1]
		clear_ms += run_clear(VFX_HASH_BUCKETS)
		if cmd := sdl.AcquireGPUCommandBuffer(_gfx.device); cmd != nil {
			rw := [3]sdl.GPUStorageBufferReadWriteBinding{{buffer = _vfx_gpu.buf_counters}, {buffer = _vfx_gpu.buf_hash_counts}, {buffer = _vfx_gpu.buf_hash_slots}}
			if cp := sdl.BeginGPUComputePass(cmd, nil, 0, &rw[0], 3); cp != nil {
				sdl.BindGPUComputePipeline(cp, _vfx_gpu.hash_build_pipe)
				ro := [3]^sdl.GPUBuffer{pi, ai, _vfx_gpu.buf_emitters}
				sdl.BindGPUComputeStorageBuffers(cp, 0, &ro[0], 3)
				ubo := [4]f32{1.0 / VFX_HASH_CELL_SIZE, 0, 0, 0}
				sdl.PushGPUComputeUniformData(cmd, 0, &ubo, size_of(ubo))
				sdl.DispatchGPUComputeIndirect(cp, _vfx_gpu.buf_indirect, 0)
				sdl.EndGPUComputePass(cp)
			}
			ms_h, _ := _vfx_submit_and_wait(cmd)
			hash_ms += ms_h
		}
		base_ms += run_sim(false, false, ai, ao, pi, po, sdf_near, sdf_far, sdf_u)
		if enable_sdf {
			_ = run_clear(0)
			sdf_ms += run_sim(true, false, ai, ao, pi, po, sdf_near, sdf_far, sdf_u)
		}
		if enable_p2p {
			_ = run_clear(0)
			p2p_ms += run_sim(enable_sdf, true, ai, ao, pi, po, sdf_near, sdf_far, sdf_u)
		}
		if cmd := sdl.AcquireGPUCommandBuffer(_gfx.device); cmd != nil {
			rw := [3]sdl.GPUStorageBufferReadWriteBinding{{buffer = _vfx_gpu.buf_counters}, {buffer = _vfx_gpu.buf_indirect}, {buffer = _vfx_gpu.buf_telemetry}}
			if cp := sdl.BeginGPUComputePass(cmd, nil, 0, &rw[0], 3); cp != nil {
				sdl.BindGPUComputePipeline(cp, _vfx_gpu.finalize_pipe)
				ubo := [4]u32{1, VFX_MAX_PARTICLES, _VFX_SIM_GROUP_SIZE, 0}
				sdl.PushGPUComputeUniformData(cmd, 0, &ubo, size_of(ubo))
				sdl.DispatchGPUCompute(cp, 1, 1, 1)
				sdl.EndGPUComputePass(cp)
			}
			ms_f, _ := _vfx_submit_and_wait(cmd)
			fin_ms += ms_f
			_vfx_gpu.parity ~= 1
		}
		if rt_color != nil && rt_albedo != nil && rt_depth != nil {
			if cmd := sdl.AcquireGPUCommandBuffer(_gfx.device); cmd != nil {
				cts := [2]sdl.GPUColorTargetInfo{{texture = rt_color, load_op = .CLEAR, store_op = .STORE}, {texture = rt_albedo, load_op = .CLEAR, store_op = .STORE}}
				dt_info := sdl.GPUDepthStencilTargetInfo{texture = rt_depth, load_op = .CLEAR, store_op = .STORE, clear_depth = 1.0}
				if rp := sdl.BeginGPURenderPass(cmd, &cts[0], 2, &dt_info); rp != nil {
					_gpu_particles_draw_in_pass(cmd, rp, true, _MAT4_IDENTITY, {0, 2, 10}, _MAT4_IDENTITY, _LIGHT_DEFAULT)
					sdl.EndGPURenderPass(rp)
				}
				ms_r, _ := _vfx_submit_and_wait(cmd)
				rnd_ms += ms_r
			}
		}
	}
	inv := 1.0 / f64(n)
	return clear_ms * inv, hash_ms * inv, base_ms * inv, sdf_ms * inv, p2p_ms * inv, fin_ms * inv, rnd_ms * inv
}

sdf_bake_standalone_obbs :: proc(obbs: []SDF_OBB, near_origin: [3]f32, near_voxel: f32, far_origin: [3]f32, far_voxel: f32) -> bool {
	if _gfx.device == nil || !_sdf_ensure_init() do return false
	cmd := sdl.AcquireGPUCommandBuffer(_gfx.device)
	if cmd == nil do return false
	prev_cmd := _gfx.cmd
	_gfx.cmd = cmd
	sdf_bake_cascade(0, near_origin, near_voxel, obbs, nil, nil, has_sun = true, ambient = 0.35, prim_gen = 9991)
	sdf_bake_cascade(1, far_origin, far_voxel, obbs, nil, nil, has_sun = true, ambient = 0.35, prim_gen = 9991)
	sdf_u := World_SDF_Uniform_Data{
		sdf_info             = {1.0, 0.5, 1.0 / (f32(WORLD_SDF_DIM) * near_voxel), 1.0 / (f32(WORLD_SDF_DIM) * far_voxel)},
		sdf_near_origin_step = {near_origin.x, near_origin.y, near_origin.z, near_voxel},
		sdf_far_origin_step  = {far_origin.x, far_origin.y, far_origin.z, far_voxel},
	}
	set_world_sdf_uniforms(&sdf_u)
	_gfx.cmd = prev_cmd
	_, ok := _vfx_submit_and_wait(cmd)
	return ok
}
