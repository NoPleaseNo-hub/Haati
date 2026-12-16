// GPU device, pipelines, textures, meshes, and the frame lifecycle on
// SDL_GPU. One shader pair serves every pipeline; draws are batched CPU-side
// per pass (see pass.odin).
package gfx

import "base:runtime"
import "core:math"
import "core:os"
import "core:strings"
import sdl "vendor:sdl3"

@(private)
_gpu_validation_enabled :: proc() -> bool {
	for arg in os.args[1:] {
		if arg == "--gpu-debug" do return true
	}
	if v, ok := os.lookup_env("HAATI_GPU_DEBUG", context.temp_allocator); ok && v == "1" {
		return true
	}
	return false
}

// One vertex format for the CPU batch AND meshes. Normals are unused by the
// unlit shader; reserved for lighting.
Vertex :: struct {
	position: [3]f32,
	normal:   [3]f32,
	uv:       [2]f32,
	color:    [4]u8,
}

Texture_Filter :: enum u8 {
	Linear  = 0,
	Nearest = 1,
}

Texture_Wrap :: enum u8 {
	Default = 0, // Meshes -> Repeat, Quads/Sprites -> Clamp
	Repeat  = 1,
	Clamp   = 2,
	Mirror  = 3,
}

Texture :: struct {
	gpu:           ^sdl.GPUTexture,
	width, height: i32,
	format:        sdl.GPUTextureFormat, // readback needs the channel order
	filter:        Texture_Filter,
	wrap:          Texture_Wrap,
}

Mesh :: struct {
	vbuf, ibuf:  ^sdl.GPUBuffer,
	index_count: u32,
	base_vertex: i32,
}

Blend_Mode :: enum u8 {
	Opaque       = 0,
	Alpha_Cutout = 1,
	Alpha_Blend  = 2,
	Additive     = 3,
}

_Pipeline_Kind :: enum u8 {
	Tris,                // alpha-blended, depth test, NO depth write, cull NONE (sprites & two-sided transparent)
	Tris_Depth,          // opaque/cutout, depth test + write, CCW backface-culled (meshes)
	Tris_Depth_Front,    // opaque/cutout, depth test + write, CCW front-face culled (negative-scale mirrored meshes)
	Tris_Depth_TwoSided, // opaque/cutout, depth test + write, cull NONE (double-sided meshes)
	Tris_Overlay,        // alpha-blended, no depth test (gizmo solids, e.g. arrow cones)
	Lines,               // depth-tested lines (selection outline)
	Lines_Depth,         // depth test + WRITE (editor grid — occludes and is occluded
	                     // by meshes regardless of draw order; sprites still cover it)
	Lines_Overlay,       // no depth test (gizmos)
	Tris_Additive,       // additive HDR blend (SRC_ALPHA, ONE), depth test, NO depth write, cull NONE
	Tris_Alpha_Cull,              // alpha-blended, depth test, NO depth write, CCW backface-culled (single-sided glass/water)
	Tris_UI_Overlay,              // post-PostFX direct-sRGB LDR swapchain UI pass (alpha-blended, no depth target)
	Tris_Depth_Instanced,         // GPU-instanced opaque/cutout, depth test + write, CCW backface-culled
	Tris_Depth_Front_Instanced,   // GPU-instanced opaque/cutout, depth test + write, CCW front-face culled (negative scale)
	Tris_Depth_TwoSided_Instanced,// GPU-instanced opaque/cutout, depth test + write, cull NONE (double-sided)
}

// Returns true when the model matrix's 3x3 linear transform flips handedness
// (odd number of negative scale axes -> determinant < 0), inverting triangle winding.
model_has_negative_scale :: proc(m: matrix[4, 4]f32) -> bool {
	c0x, c0y, c0z := m[0, 0], m[1, 0], m[2, 0]
	c1x, c1y, c1z := m[0, 1], m[1, 1], m[2, 1]
	c2x, c2y, c2z := m[0, 2], m[1, 2], m[2, 2]
	det :=
		c0x * (c1y * c2z - c1z * c2y) -
		c1x * (c0y * c2z - c0z * c2y) +
		c2x * (c0y * c1z - c0z * c1y)
	return det < 0.0
}

// One pipeline per kind, per registered shader. All shaders share the Vertex
// format and the UBO layout (pass.odin _Uniform) — that contract is what lets
// pass_end switch shaders per draw without re-plumbing uniforms.
_Shader_Set :: [_Pipeline_Kind]^sdl.GPUGraphicsPipeline

_Shader_Entry :: struct {
	set:           _Shader_Set,
	samplers:      u32,
	ubos:          u32,
	vert_spv:      []u8,
	vert_msl:      []u8,
	frag_spv:      []u8,
	frag_msl:      []u8,
	writes_albedo: bool,
	owned_frag:    bool,
	alive:         bool,
}

DEFAULT_SHADER :: "unlit"

_DEPTH_FORMAT :: sdl.GPUTextureFormat.D32_FLOAT

_depth_format :: #force_inline proc() -> sdl.GPUTextureFormat {
	return _gfx.depth_format != .INVALID ? _gfx.depth_format : _DEPTH_FORMAT
}

_Deferred_GPU_Tex :: struct {
	gpu:        ^sdl.GPUTexture,
	free_frame: u64,
}

_Deferred_GPU_Buf :: struct {
	buf:        ^sdl.GPUBuffer,
	free_frame: u64,
}

_UPLOAD_RING_SLOTS :: 3
_UPLOAD_RING_BYTES :: 16 * 1024 * 1024

_Pending_Mesh_Upload :: struct {
	dst_buf:    ^sdl.GPUBuffer,
	cpu_offset: u32,
	size:       u32,
}

_Pending_Texture_Upload :: struct {
	dst_tex:     ^sdl.GPUTexture,
	cpu_offset:  u32,
	x, y, w, h:  u32,
	gen_mipmaps: bool,
}

_gfx: struct {
	device:           ^sdl.GPUDevice,
	swapchain_format:   sdl.GPUTextureFormat,
	hdr_format:         sdl.GPUTextureFormat,
	depth_format:       sdl.GPUTextureFormat,
	fluid_depth_format: sdl.GPUTextureFormat,
	cmd:                  ^sdl.GPUCommandBuffer, // valid between frame_begin/frame_end
	shader_table:         [dynamic]_Shader_Entry,
	shader_ids:           map[string]u16,
	default_shader_entry: _Shader_Entry,
	pipelines:            _Shader_Set, // = default_shader_entry.set (batch fast path)
	skin_pipeline:        ^sdl.GPUComputePipeline,
	deform_pipeline:      ^sdl.GPUComputePipeline,
	water_wave_pipeline:  ^sdl.GPUComputePipeline,
	sampler_linear:          ^sdl.GPUSampler,
	sampler_linear_no_aniso: ^sdl.GPUSampler, // non-anisotropic linear clamp for 1-mip atlases (probes, 3D SDF, post-FX)
	sampler_nearest:         ^sdl.GPUSampler,
	sampler_repeat:   ^sdl.GPUSampler, // linear + REPEAT — mesh draws (glTF's default wrap)
	// 2x3 sampler table: [Linear/Nearest][0=Clamp, 1=Repeat, 2=Mirror] (`REV-08`)
	samplers:         [Texture_Filter][3]^sdl.GPUSampler,
	white_tex:        ^Texture,
	window_hdr_rt:    ^Render_Target,
	// SDL 3.4.14's Metal backend answers QueryGPUFence with the fence's BUSY
	// state (3.4.16 answers signaled). Probed once at init, see _fence_probe.
	fence_query_inverted:   bool,
	multi_viewport_present: bool,
	main_mailbox_active:    bool,
	user_present_mode:      Present_Mode,
	applied_present_mode:   sdl.GPUPresentMode,
	applied_present_init:   bool,
	last_present_win_w:     i32,
	last_present_win_h:     i32,
	deferred_tex_releases:  [dynamic]_Deferred_GPU_Tex,
	deferred_buf_releases:  [dynamic]_Deferred_GPU_Buf,
	upload_ring:            [_UPLOAD_RING_SLOTS]^sdl.GPUTransferBuffer,
	upload_ring_cursor:     int,
	upload_staging_cpu:     [dynamic]u8,
	pending_mesh_uploads:   [dynamic]_Pending_Mesh_Upload,
	pending_tex_uploads:    [dynamic]_Pending_Texture_Upload,
	in_gpu_render_pass:     bool,
	shutting_down:          bool,
}

_defer_release_gpu_buffer :: proc(buf: ^sdl.GPUBuffer) {
	if buf == nil || _gfx.device == nil do return
	if _gfx.shutting_down || (frame_index == 0 && _gfx.cmd == nil) {
		sdl.ReleaseGPUBuffer(_gfx.device, buf)
		return
	}
	prev_alloc := context.allocator
	context.allocator = runtime.default_allocator()
	defer context.allocator = prev_alloc
	append(&_gfx.deferred_buf_releases, _Deferred_GPU_Buf{
		buf        = buf,
		free_frame = frame_index + 3,
	})
}

_flush_deferred_gpu_buffers :: proc(force_all := false) {
	if _gfx.device == nil || len(_gfx.deferred_buf_releases) == 0 do return
	for i := 0; i < len(_gfx.deferred_buf_releases); {
		e := _gfx.deferred_buf_releases[i]
		if force_all || e.free_frame <= frame_index {
			if e.buf != nil do sdl.ReleaseGPUBuffer(_gfx.device, e.buf)
			unordered_remove(&_gfx.deferred_buf_releases, i)
		} else {
			i += 1
		}
	}
}

@(private)
_queue_buffer_upload :: proc(dst: ^sdl.GPUBuffer, data: rawptr, size: u32) -> bool {
	if _gfx.device == nil || _gfx.cmd == nil || _gfx.in_gpu_render_pass || dst == nil || data == nil || size == 0 {
		return false
	}
	prev_alloc := context.allocator
	context.allocator = runtime.default_allocator()
	defer context.allocator = prev_alloc

	aligned_off := (u32(len(_gfx.upload_staging_cpu)) + 15) & ~u32(15)
	needed := int(aligned_off) + int(size)
	if needed > _UPLOAD_RING_BYTES {
		return false
	}
	if cap(_gfx.upload_staging_cpu) < min(needed * 2, _UPLOAD_RING_BYTES) && len(_gfx.upload_staging_cpu) == 0 {
		reserve(&_gfx.upload_staging_cpu, 1024 * 1024)
	}
	resize(&_gfx.upload_staging_cpu, needed)
	runtime.mem_copy_non_overlapping(rawptr(uintptr(raw_data(_gfx.upload_staging_cpu)) + uintptr(aligned_off)), data, int(size))
	append(&_gfx.pending_mesh_uploads, _Pending_Mesh_Upload{
		dst_buf    = dst,
		cpu_offset = aligned_off,
		size       = size,
	})
	return true
}

@(private)
_queue_texture_upload :: proc(dst: ^sdl.GPUTexture, x, y, w, h: u32, pixels: []u8, gen_mipmaps: bool) -> bool {
	if _gfx.device == nil || _gfx.cmd == nil || _gfx.in_gpu_render_pass || dst == nil || len(pixels) == 0 {
		return false
	}
	prev_alloc := context.allocator
	context.allocator = runtime.default_allocator()
	defer context.allocator = prev_alloc

	aligned_off := (u32(len(_gfx.upload_staging_cpu)) + 15) & ~u32(15)
	needed := int(aligned_off) + len(pixels)
	if needed > _UPLOAD_RING_BYTES {
		return false
	}
	if cap(_gfx.upload_staging_cpu) < min(needed * 2, _UPLOAD_RING_BYTES) && len(_gfx.upload_staging_cpu) == 0 {
		reserve(&_gfx.upload_staging_cpu, 1024 * 1024)
	}
	resize(&_gfx.upload_staging_cpu, needed)
	runtime.mem_copy_non_overlapping(rawptr(uintptr(raw_data(_gfx.upload_staging_cpu)) + uintptr(aligned_off)), raw_data(pixels), len(pixels))
	append(&_gfx.pending_tex_uploads, _Pending_Texture_Upload{
		dst_tex     = dst,
		cpu_offset  = aligned_off,
		x           = x,
		y           = y,
		w           = w,
		h           = h,
		gen_mipmaps = gen_mipmaps,
	})
	return true
}

@(private)
_flush_pending_mesh_uploads :: proc(cmd: ^sdl.GPUCommandBuffer) {
	if _gfx.device == nil || cmd == nil || (len(_gfx.pending_mesh_uploads) == 0 && len(_gfx.pending_tex_uploads) == 0) || len(_gfx.upload_staging_cpu) == 0 {
		clear(&_gfx.pending_mesh_uploads)
		clear(&_gfx.pending_tex_uploads)
		clear(&_gfx.upload_staging_cpu)
		return
	}
	slot := _gfx.upload_ring_cursor
	_gfx.upload_ring_cursor = (_gfx.upload_ring_cursor + 1) % _UPLOAD_RING_SLOTS
	if _gfx.upload_ring[slot] == nil {
		prev_alloc := context.allocator
		context.allocator = runtime.default_allocator()
		_gfx.upload_ring[slot] = sdl.CreateGPUTransferBuffer(_gfx.device, {usage = .UPLOAD, size = _UPLOAD_RING_BYTES})
		context.allocator = prev_alloc
	}
	tb := _gfx.upload_ring[slot]
	if tb == nil {
		clear(&_gfx.pending_mesh_uploads)
		clear(&_gfx.pending_tex_uploads)
		clear(&_gfx.upload_staging_cpu)
		return
	}
	mapped := sdl.MapGPUTransferBuffer(_gfx.device, tb, true)
	if mapped == nil {
		clear(&_gfx.pending_mesh_uploads)
		clear(&_gfx.pending_tex_uploads)
		clear(&_gfx.upload_staging_cpu)
		return
	}
	runtime.mem_copy_non_overlapping(mapped, raw_data(_gfx.upload_staging_cpu), len(_gfx.upload_staging_cpu))
	sdl.UnmapGPUTransferBuffer(_gfx.device, tb)

	copy_pass := sdl.BeginGPUCopyPass(cmd)
	if copy_pass != nil {
		for u in _gfx.pending_mesh_uploads {
			if u.dst_buf == nil || u.size == 0 do continue
			sdl.UploadToGPUBuffer(copy_pass, {transfer_buffer = tb, offset = u.cpu_offset}, {buffer = u.dst_buf, size = u.size}, false)
		}
		for tu in _gfx.pending_tex_uploads {
			if tu.dst_tex == nil || tu.w == 0 || tu.h == 0 do continue
			sdl.UploadToGPUTexture(
				copy_pass,
				{transfer_buffer = tb, offset = tu.cpu_offset, pixels_per_row = tu.w, rows_per_layer = tu.h},
				{texture = tu.dst_tex, x = tu.x, y = tu.y, w = tu.w, h = tu.h, d = 1},
				false,
			)
		}
		sdl.EndGPUCopyPass(copy_pass)
		for tu in _gfx.pending_tex_uploads {
			if tu.gen_mipmaps && tu.dst_tex != nil {
				sdl.GenerateMipmapsForGPUTexture(cmd, tu.dst_tex)
			}
		}
	}
	clear(&_gfx.pending_mesh_uploads)
	clear(&_gfx.pending_tex_uploads)
	clear(&_gfx.upload_staging_cpu)
}

_defer_release_gpu_texture :: proc(gpu: ^sdl.GPUTexture) {
	if gpu == nil || _gfx.device == nil do return
	if _gfx.shutting_down || (frame_index == 0 && _gfx.cmd == nil) {
		sdl.ReleaseGPUTexture(_gfx.device, gpu)
		return
	}
	prev_alloc := context.allocator
	context.allocator = runtime.default_allocator()
	defer context.allocator = prev_alloc
	append(&_gfx.deferred_tex_releases, _Deferred_GPU_Tex{
		gpu        = gpu,
		free_frame = frame_index + 3,
	})
}

_flush_deferred_gpu_textures :: proc(force_all := false) {
	if _gfx.device == nil || len(_gfx.deferred_tex_releases) == 0 do return
	for i := 0; i < len(_gfx.deferred_tex_releases); {
		e := _gfx.deferred_tex_releases[i]
		if force_all || e.free_frame <= frame_index {
			if e.gpu != nil do sdl.ReleaseGPUTexture(_gfx.device, e.gpu)
			unordered_remove(&_gfx.deferred_tex_releases, i)
		} else {
			i += 1
		}
	}
}

Present_Mode :: enum u8 {
	VSync     = 0,
	Mailbox   = 1,
	Immediate = 2,
}

// Window + GPU device + pipelines. show=false lets the caller apply saved
// window geometry before show_window().
init :: proc(title: cstring, width, height: i32, show := true, app_id: cstring = "com.haati.editor", fullscreen := false, borderless := false) -> bool {
	if !_platform_init(title, width, height, show, app_id, fullscreen, borderless) do return false

	gpu_debug := _gpu_validation_enabled()
	// On Windows, prefer the Vulkan backend explicitly so SPIR-V shaders are
	// guaranteed native ingestion rather than risking a D3D12 driver selection (`REV-01`).
	when ODIN_OS == .Windows {
		_gfx.device = sdl.CreateGPUDevice({.SPIRV, .MSL}, gpu_debug, "vulkan")
	}
	if _gfx.device == nil {
		_gfx.device = sdl.CreateGPUDevice({.SPIRV, .MSL}, gpu_debug, nil)
	}
	if _gfx.device == nil {
		shutdown()
		return false
	}
	if !sdl.ClaimWindowForGPUDevice(_gfx.device, _platform.window) {
		sdl.DestroyGPUDevice(_gfx.device)
		_gfx.device = nil
		_platform_shutdown()
		return false
	}
	_gfx.swapchain_format = sdl.GetGPUSwapchainTextureFormat(_gfx.device, _platform.window)
	_gfx.user_present_mode = .VSync
	_apply_main_present_mode(force = true)
	_gfx.hdr_format = _gfx.swapchain_format
	if sdl.GPUTextureSupportsFormat(_gfx.device, .R16G16B16A16_FLOAT, .D2, {.COLOR_TARGET, .SAMPLER}) {
		_gfx.hdr_format = .R16G16B16A16_FLOAT
	}
	_gfx.fluid_depth_format = .R16_FLOAT
	if sdl.GPUTextureSupportsFormat(_gfx.device, .R32_FLOAT, .D2, {.COLOR_TARGET, .SAMPLER}) {
		_gfx.fluid_depth_format = .R32_FLOAT
	}
	// Probe hardware depth format support (`REV-02`): prefer formats supporting BOTH
	// DEPTH_STENCIL_TARGET and SAMPLER so RT depth targets and graphics pipelines always agree!
	_gfx.depth_format = _DEPTH_FORMAT
	found_depth := false
	for candidate in ([?]sdl.GPUTextureFormat{.D32_FLOAT, .D24_UNORM, .D16_UNORM}) {
		if sdl.GPUTextureSupportsFormat(_gfx.device, candidate, .D2, {.DEPTH_STENCIL_TARGET, .SAMPLER}) {
			_gfx.depth_format = candidate
			found_depth = true
			break
		}
	}
	if !found_depth {
		for candidate in ([?]sdl.GPUTextureFormat{.D32_FLOAT, .D24_UNORM, .D16_UNORM}) {
			if sdl.GPUTextureSupportsFormat(_gfx.device, candidate, .D2, {.DEPTH_STENCIL_TARGET}) {
				_gfx.depth_format = candidate
				break
			}
		}
	}
	// Three frames in flight (with fallback to 2): lets CPU work and secondary multi-viewport window
	// command buffers overlap smoothly without stalling on swapchain fences.
	if !sdl.SetGPUAllowedFramesInFlight(_gfx.device, 3) {
		if !sdl.SetGPUAllowedFramesInFlight(_gfx.device, 2) {
			shutdown()
			return false
		}
	}
	when ODIN_OS == .Darwin {
		_fence_probe()
	}

	addr_modes := [3]sdl.GPUSamplerAddressMode{.CLAMP_TO_EDGE, .REPEAT, .MIRRORED_REPEAT}
	for f in Texture_Filter {
		sdl_f: sdl.GPUFilter = f == .Nearest ? .NEAREST : .LINEAR
		sdl_m: sdl.GPUSamplerMipmapMode = f == .Nearest ? .NEAREST : .LINEAR
		aniso := (f == .Linear)
		for addr, a_idx in addr_modes {
			_gfx.samplers[f][a_idx] = sdl.CreateGPUSampler(_gfx.device, sdl.GPUSamplerCreateInfo{
				min_filter        = sdl_f,
				mag_filter        = sdl_f,
				mipmap_mode       = sdl_m,
				address_mode_u    = addr,
				address_mode_v    = addr,
				address_mode_w    = addr,
				enable_anisotropy = aniso,
				max_anisotropy    = aniso ? 16.0 : 1.0,
				max_lod           = 1000.0,
			})
		}
	}
	_gfx.sampler_linear  = _gfx.samplers[.Linear][0]
	_gfx.sampler_repeat  = _gfx.samplers[.Linear][1]
	_gfx.sampler_nearest = _gfx.samplers[.Nearest][0]
	_gfx.sampler_linear_no_aniso = sdl.CreateGPUSampler(_gfx.device, sdl.GPUSamplerCreateInfo{
		min_filter        = .LINEAR,
		mag_filter        = .LINEAR,
		mipmap_mode       = .NEAREST,
		address_mode_u    = .CLAMP_TO_EDGE,
		address_mode_v    = .CLAMP_TO_EDGE,
		address_mode_w    = .CLAMP_TO_EDGE,
		enable_anisotropy = false,
		max_anisotropy    = 1.0,
		max_lod           = 0.0,
	})

	if !_create_pipelines() {
		shutdown()
		return false
	}
	// Heavy GPU pipelines and 3D render targets/compute buffers (postfx, skinning, deform,
	// shadow atlas, reflection probes, World SDF cascades, brickmap, SDFGI, GPU particles)
	// initialize lazily on first use — only 1x1 fallback textures & comparison sampler are
	// allocated at boot so shaders binding `sampler3D`/`sampler2DShadow` always see valid images.
	if !_shadow_init_fallback() {
		shutdown()
		return false
	}
	if !_sdf_init_fallbacks() {
		shutdown()
		return false
	}

	white := [4]u8{255, 255, 255, 255}
	_gfx.white_tex = texture_create(white[:], 1, 1, mipmaps = false)
	if _gfx.white_tex == nil {
		shutdown()
		return false
	}
	return true
}

shutdown :: proc() {
	if _gfx.device != nil {
		_ = sdl.WaitForGPUIdle(_gfx.device)
		_gfx.shutting_down = true
		_pass_shutdown()
		_post_fx_shutdown()
		_gpu_particles_shutdown()
		_sdfgi_shutdown()
		_brickmap_shutdown()
		_sdf_shutdown()
		_probe_gpu_shutdown()
		_shadow_shutdown()
		_deform_shutdown()
		_water_compute_shutdown()
		_skinning_shutdown()
		if _gfx.white_tex != nil do texture_destroy(_gfx.white_tex)
		if _gfx.window_hdr_rt != nil do rt_destroy(_gfx.window_hdr_rt)
		for &entry in _gfx.shader_table {
			if !entry.alive do continue
			for p in entry.set {
				if p != nil do sdl.ReleaseGPUGraphicsPipeline(_gfx.device, p)
			}
			if entry.owned_frag {
				delete(entry.frag_spv, runtime.default_allocator())
				delete(entry.frag_msl, runtime.default_allocator())
			}
		}
		delete(_gfx.shader_table)
		for name, _ in _gfx.shader_ids {
			delete(name, runtime.default_allocator())
		}
		delete(_gfx.shader_ids)
		if _gfx.sampler_linear_no_aniso != nil {
			sdl.ReleaseGPUSampler(_gfx.device, _gfx.sampler_linear_no_aniso)
		}
		for f in Texture_Filter {
			for s in _gfx.samplers[f] {
				if s != nil do sdl.ReleaseGPUSampler(_gfx.device, s)
			}
		}
		_flush_deferred_gpu_textures(true)
		delete(_gfx.deferred_tex_releases)
		_flush_deferred_gpu_buffers(true)
		delete(_gfx.deferred_buf_releases)
		for slot in 0 ..< _UPLOAD_RING_SLOTS {
			if _gfx.upload_ring[slot] != nil {
				sdl.ReleaseGPUTransferBuffer(_gfx.device, _gfx.upload_ring[slot])
				_gfx.upload_ring[slot] = nil
			}
		}
		delete(_gfx.upload_staging_cpu)
		delete(_gfx.pending_mesh_uploads)
		delete(_gfx.pending_tex_uploads)
		sdl.ReleaseWindowFromGPUDevice(_gfx.device, _platform.window)
		sdl.DestroyGPUDevice(_gfx.device)
	}
	_gfx = {}
	frame_index = 0
	_platform_shutdown()
}

device :: proc() -> ^sdl.GPUDevice {
	return _gfx.device
}

swapchain_format :: proc() -> sdl.GPUTextureFormat {
	return _gfx.swapchain_format
}

// Frames begun since startup, bumped before anything else in a frame, so the
// first frame is 1 and a zero stamp never matches a real one. Per-frame work
// that several views would otherwise repeat — CPU skinning, collected once per
// view — stamps itself with this and skips when the stamp already matches.
frame_index: u64

frame_begin :: proc() -> bool {
	frame_index += 1
	swapchain_waited_this_frame = false
	_platform_frame_tick()
	if _gfx.device == nil do return false
	_flush_deferred_gpu_textures(false)
	_flush_deferred_gpu_buffers(false)
	_gfx.cmd = sdl.AcquireGPUCommandBuffer(_gfx.device)
	return _gfx.cmd != nil
}

frame_end :: proc() {
	if _gfx.cmd != nil {
		_flush_pending_mesh_uploads(_gfx.cmd)
		_flush_pending_deform(_gfx.cmd)
		_flush_pending_skinning(_gfx.cmd)
		_clear_pending_skinning()
		_flush_pending_water_waves(_gfx.cmd)
		// A pending swapchain capture rides THIS buffer, so it needs the fence
		// this submit produces — the ordinary path takes the cheaper submit.
		if d := _swapchain_take_pending(); d != nil {
			has_vfx_dl := _gpu_particles_has_queued_download()
			d.fence = sdl.SubmitGPUCommandBufferAndAcquireFence(_gfx.cmd)
			if has_vfx_dl {
				// Queue-ordered empty command buffer yields a dedicated non-blocking fence for the
				// VFX download ring (eliminating main-thread WaitForGPUFences stalls on capture frames).
				vfx_fence: ^sdl.GPUFence
				if f_cmd := sdl.AcquireGPUCommandBuffer(_gfx.device); f_cmd != nil {
					vfx_fence = sdl.SubmitGPUCommandBufferAndAcquireFence(f_cmd)
				}
				if vfx_fence != nil {
					_gpu_particles_attach_download_fence(vfx_fence)
				} else {
					if d.fence != nil {
						_ = sdl.WaitForGPUFences(_gfx.device, true, &d.fence, 1)
					}
					_gpu_particles_cancel_queued_download()
				}
			}
		} else if _gpu_particles_has_queued_download() {
			fence := sdl.SubmitGPUCommandBufferAndAcquireFence(_gfx.cmd)
			_gpu_particles_attach_download_fence(fence)
		} else {
			_ = sdl.SubmitGPUCommandBuffer(_gfx.cmd)
		}
		_gfx.cmd = nil
	} else {
		clear(&_pending_deform_dispatches)
		_clear_pending_skinning()
		_clear_pending_water_waves()
	}
	// The swapchain image belongs to this frame only — a capture must not reach
	// for it after submit.
	_swapchain_frame_clear()
}

command_buffer :: proc() -> ^sdl.GPUCommandBuffer {
	return _gfx.cmd
}

_create_pipelines :: proc() -> bool {
	_gfx.shader_table = make([dynamic]_Shader_Entry, 0, 16, runtime.default_allocator())
	_gfx.shader_ids = make(map[string]u16, 16, runtime.default_allocator())
	if !shader_register(DEFAULT_SHADER, _WORLD_VERT_SPV, _WORLD_VERT_MSL, _WORLD_FRAG_SPV, _WORLD_FRAG_MSL, writes_albedo = true) do return false
	if !shader_register("ui_overlay", _WORLD_VERT_SPV, _WORLD_VERT_MSL, _UI_QUAD_FRAG_SPV, _UI_QUAD_FRAG_MSL, writes_albedo = false) do return false
	if !shader_register("lit", _WORLD_VERT_SPV, _WORLD_VERT_MSL, _LIT_FRAG_SPV, _LIT_FRAG_MSL, frag_samplers = 16, frag_uniform_buffers = 2, writes_albedo = true) do return false
	if !shader_register("water", _WORLD_VERT_SPV, _WORLD_VERT_MSL, _WATER_FRAG_SPV, _WATER_FRAG_MSL, frag_samplers = 16, frag_uniform_buffers = 2, writes_albedo = true) do return false
	if id, ok := _gfx.shader_ids[DEFAULT_SHADER]; ok {
		_gfx.default_shader_entry = _gfx.shader_table[id]
		_gfx.pipelines = _gfx.default_shader_entry.set
	}
	return true
}

@(private)
_lookup_shader_id :: #force_inline proc(name: string) -> (int, _Shader_Entry) {
	if name != "" {
		if id, ok := _gfx.shader_ids[name]; ok {
			idx := int(id)
			if idx < len(_gfx.shader_table) && _gfx.shader_table[idx].alive {
				return idx, _gfx.shader_table[idx]
			}
		}
	}
	if len(_gfx.shader_table) > 0 && _gfx.shader_table[0].alive {
		return 0, _gfx.shader_table[0]
	}
	return 0, _gfx.default_shader_entry
}

@(private)
_shader_get_pipeline :: proc(entry_idx: int, kind: _Pipeline_Kind) -> ^sdl.GPUGraphicsPipeline {
	if _gfx.device == nil || entry_idx < 0 || entry_idx >= len(_gfx.shader_table) do return nil
	e := &_gfx.shader_table[entry_idx]
	if !e.alive do return nil
	if p := e.set[kind]; p != nil do return p

	is_instanced := kind == .Tris_Depth_Instanced || kind == .Tris_Depth_Front_Instanced || kind == .Tris_Depth_TwoSided_Instanced
	vert: ^sdl.GPUShader
	if is_instanced {
		vert = _create_shader(.VERTEX, 0, 1, _WORLD_INSTANCED_VERT_SPV, _WORLD_INSTANCED_VERT_MSL, num_storage_buffers = 1)
	} else {
		vert = _create_shader(.VERTEX, 0, 1, e.vert_spv, e.vert_msl)
	}
	frag := _create_shader(.FRAGMENT, e.samplers, e.ubos, e.frag_spv, e.frag_msl)
	if vert == nil || frag == nil {
		if vert != nil do sdl.ReleaseGPUShader(_gfx.device, vert)
		if frag != nil do sdl.ReleaseGPUShader(_gfx.device, frag)
		return nil
	}
	defer sdl.ReleaseGPUShader(_gfx.device, vert)
	defer sdl.ReleaseGPUShader(_gfx.device, frag)

	buffer_desc := sdl.GPUVertexBufferDescription{
		slot       = 0,
		pitch      = size_of(Vertex),
		input_rate = .VERTEX,
	}
	attributes := [4]sdl.GPUVertexAttribute{
		{location = 0, buffer_slot = 0, format = .FLOAT3, offset = u32(offset_of(Vertex, position))},
		{location = 1, buffer_slot = 0, format = .FLOAT3, offset = u32(offset_of(Vertex, normal))},
		{location = 2, buffer_slot = 0, format = .FLOAT2, offset = u32(offset_of(Vertex, uv))},
		{location = 3, buffer_slot = 0, format = .UBYTE4_NORM, offset = u32(offset_of(Vertex, color))},
	}
	alpha_blend := sdl.GPUColorTargetBlendState{
		src_color_blendfactor = .SRC_ALPHA,
		dst_color_blendfactor = .ONE_MINUS_SRC_ALPHA,
		color_blend_op        = .ADD,
		src_alpha_blendfactor = .ONE,
		dst_alpha_blendfactor = .ONE_MINUS_SRC_ALPHA,
		alpha_blend_op        = .ADD,
		enable_blend          = true,
	}
	additive_blend := sdl.GPUColorTargetBlendState{
		src_color_blendfactor = .SRC_ALPHA,
		dst_color_blendfactor = .ONE,
		color_blend_op        = .ADD,
		src_alpha_blendfactor = .ZERO,
		dst_alpha_blendfactor = .ONE,
		alpha_blend_op        = .ADD,
		enable_blend          = true,
	}
	// Never write or alpha-blend into MRT1 `out_albedo` on transparent (`!depth_write`) or
	// non-albedo pipelines so translucent geometry never corrupts SSR/GI surface albedo beneath it.
	albedo_no_write := sdl.GPUColorTargetBlendState{
		enable_color_write_mask = true,
		color_write_mask        = {},
	}

	primitive: sdl.GPUPrimitiveType = .TRIANGLELIST
	cull_mode: sdl.GPUCullMode = .NONE
	depth_test := true
	depth_write := false
	is_additive := false
	switch kind {
	case .Tris:
		primitive, depth_test, depth_write, cull_mode = .TRIANGLELIST, true, false, .NONE
	case .Tris_Alpha_Cull:
		primitive, depth_test, depth_write, cull_mode = .TRIANGLELIST, true, false, .BACK
	case .Tris_Additive:
		primitive, depth_test, depth_write, cull_mode, is_additive = .TRIANGLELIST, true, false, .NONE, true
	case .Tris_Depth:
		primitive, depth_test, depth_write, cull_mode = .TRIANGLELIST, true, true, .BACK
	case .Tris_Depth_Front:
		primitive, depth_test, depth_write, cull_mode = .TRIANGLELIST, true, true, .FRONT
	case .Tris_Depth_TwoSided:
		primitive, depth_test, depth_write, cull_mode = .TRIANGLELIST, true, true, .NONE
	case .Tris_Overlay:
		primitive, depth_test, depth_write, cull_mode = .TRIANGLELIST, false, false, .NONE
	case .Lines:
		primitive, depth_test, depth_write, cull_mode = .LINELIST, true, false, .NONE
	case .Lines_Depth:
		primitive, depth_test, depth_write, cull_mode = .LINELIST, true, true, .NONE
	case .Lines_Overlay:
		primitive, depth_test, depth_write, cull_mode = .LINELIST, false, false, .NONE
	case .Tris_UI_Overlay:
		primitive, depth_test, depth_write, cull_mode = .TRIANGLELIST, false, false, .NONE
	case .Tris_Depth_Instanced:
		primitive, depth_test, depth_write, cull_mode = .TRIANGLELIST, true, true, .BACK
	case .Tris_Depth_Front_Instanced:
		primitive, depth_test, depth_write, cull_mode = .TRIANGLELIST, true, true, .FRONT
	case .Tris_Depth_TwoSided_Instanced:
		primitive, depth_test, depth_write, cull_mode = .TRIANGLELIST, true, true, .NONE
	}

	color_blend := sdl.GPUColorTargetBlendState{}
	if !depth_write {
		color_blend = additive_blend if is_additive else alpha_blend
	}
	is_ui_ldr := kind == .Tris_UI_Overlay
	color_targets := [2]sdl.GPUColorTargetDescription{
		{
			format      = is_ui_ldr ? _gfx.swapchain_format : _gfx.hdr_format,
			blend_state = color_blend,
		},
		{
			format      = .R8G8B8A8_UNORM,
			blend_state = {} if (e.writes_albedo && depth_write) else albedo_no_write,
		},
	}
	info := sdl.GPUGraphicsPipelineCreateInfo{
		vertex_shader   = vert,
		fragment_shader = frag,
		vertex_input_state = {
			vertex_buffer_descriptions = &buffer_desc,
			num_vertex_buffers         = 1,
			vertex_attributes          = raw_data(attributes[:]),
			num_vertex_attributes      = len(attributes),
		},
		primitive_type = primitive,
		rasterizer_state = {
			front_face        = .COUNTER_CLOCKWISE,
			cull_mode         = cull_mode,
			enable_depth_clip = true,
		},
		depth_stencil_state = {
			compare_op         = .LESS_OR_EQUAL,
			enable_depth_test  = depth_test,
			enable_depth_write = depth_write,
		},
		target_info = {
			color_target_descriptions = &color_targets[0],
			num_color_targets         = is_ui_ldr ? 1 : 2,
			depth_stencil_format      = is_ui_ldr ? .INVALID : _depth_format(),
			has_depth_stencil_target  = !is_ui_ldr,
		},
	}
	p := sdl.CreateGPUGraphicsPipeline(_gfx.device, info)
	if p == nil do return nil
	e.set[kind] = p
	if entry_idx == 0 {
		_gfx.default_shader_entry.set[kind] = p
		_gfx.pipelines[kind] = p
	}
	return p
}

@(private)
_lookup_shader_entry :: #force_inline proc(name: string) -> _Shader_Entry {
	_, entry := _lookup_shader_id(name)
	return entry
}

shader_exists :: proc(name: string) -> bool {
	id, ok := _gfx.shader_ids[name]
	return ok && int(id) < len(_gfx.shader_table) && _gfx.shader_table[id].alive
}

// User shaders are fragment-only: the vertex stage is always the built-in
// world vertex shader (fixed Vertex format + _Uniform contract). Resource
// counts and MRT `writes_albedo` come from import-time reflection, not convention.
shader_register_fragment :: proc(name: string, frag_spv, frag_msl: []u8, num_samplers, num_uniform_buffers: u32, writes_albedo: bool = false) -> bool {
	if shader_exists(name) do return false
	if len(frag_spv) == 0 && len(frag_msl) == 0 do return false
	alloc := runtime.default_allocator()
	owned_spv := make([]u8, len(frag_spv), alloc)
	copy(owned_spv, frag_spv)
	owned_msl := make([]u8, len(frag_msl), alloc)
	copy(owned_msl, frag_msl)
	if !shader_register(name, _WORLD_VERT_SPV, _WORLD_VERT_MSL, owned_spv, owned_msl,
		frag_samplers = num_samplers, frag_uniform_buffers = num_uniform_buffers, writes_albedo = writes_albedo, owned_frag = true) {
		delete(owned_spv, alloc)
		delete(owned_msl, alloc)
		return false
	}
	return true
}

// Atomically replaces an existing fragment shader registration (used for live in-memory
// Material Studio preview shaders without touching disk assets).
shader_register_or_replace_fragment :: proc(name: string, frag_spv, frag_msl: []u8, num_samplers, num_uniform_buffers: u32, writes_albedo: bool = true) -> bool {
	if shader_exists(name) {
		shader_unregister(name)
	}
	return shader_register_fragment(name, frag_spv, frag_msl, num_samplers, num_uniform_buffers, writes_albedo)
}

// Releases the shader's pipelines (SDL_GPU defers actual destruction past
// in-flight frames). Used by shader hot-reload; unknown names are a no-op.
shader_unregister :: proc(name: string) {
	if name == DEFAULT_SHADER do return
	id, ok := _gfx.shader_ids[name]
	if !ok do return
	idx := int(id)
	if idx == 0 do return
	if idx < len(_gfx.shader_table) && _gfx.shader_table[idx].alive {
		if _gfx.device != nil {
			for p in _gfx.shader_table[idx].set {
				if p != nil do sdl.ReleaseGPUGraphicsPipeline(_gfx.device, p)
			}
		}
		if _gfx.shader_table[idx].owned_frag {
			delete(_gfx.shader_table[idx].frag_spv, runtime.default_allocator())
			delete(_gfx.shader_table[idx].frag_msl, runtime.default_allocator())
		}
		_gfx.shader_table[idx] = {}
	}
	key, _ := delete_key(&_gfx.shader_ids, name)
	delete(key, runtime.default_allocator())
}

// Registers a shader pair in `_gfx.shader_table`. Pipelines per `_Pipeline_Kind`
// compile lazily on first draw rather than upfront at boot.
shader_register :: proc(name: string, vert_spv, vert_msl, frag_spv, frag_msl: []u8, frag_samplers: u32 = 1, frag_uniform_buffers: u32 = 0, writes_albedo: bool = false, owned_frag: bool = false) -> bool {
	if shader_exists(name) do return false
	if (len(vert_spv) == 0 && len(vert_msl) == 0) || (len(frag_spv) == 0 && len(frag_msl) == 0) {
		return false
	}
	entry := _Shader_Entry{
		samplers      = frag_samplers,
		ubos          = frag_uniform_buffers,
		vert_spv      = vert_spv,
		vert_msl      = vert_msl,
		frag_spv      = frag_spv,
		frag_msl      = frag_msl,
		writes_albedo = writes_albedo,
		owned_frag    = owned_frag,
		alive         = true,
	}
	slot := -1
	for &e, i in _gfx.shader_table {
		if !e.alive {
			e = entry
			slot = i
			break
		}
	}
	if slot < 0 {
		if len(_gfx.shader_table) >= int(max(u16)) do return false
		slot = len(_gfx.shader_table)
		append(&_gfx.shader_table, entry)
	}
	_gfx.shader_ids[strings.clone(name, runtime.default_allocator())] = u16(slot)
	return true
}

// Uploads RGBA8 pixels into a new sampled texture. Uses its OWN short-lived
// command buffer so lazy loads mid-frame (between passes) stay legal.
texture_create :: proc(pixels: []u8, width, height: i32, mipmaps := true) -> ^Texture {
	if _gfx.device == nil || width < 1 || height < 1 do return nil
	assert(len(pixels) == int(width * height * 4))
	levels := u32(1)
	usage := sdl.GPUTextureUsageFlags{.SAMPLER}
	if mipmaps && width > 1 && height > 1 {
		levels = u32(math.floor(math.log2(f32(max(width, height))))) + 1
		usage = {.SAMPLER, .COLOR_TARGET}
	}
	gpu_tex := sdl.CreateGPUTexture(_gfx.device, sdl.GPUTextureCreateInfo{
		type                 = .D2,
		format               = .R8G8B8A8_UNORM,
		usage                = usage,
		width                = u32(width),
		height               = u32(height),
		layer_count_or_depth = 1,
		num_levels           = levels,
	})
	if gpu_tex == nil do return nil

	if !_queue_texture_upload(gpu_tex, 0, 0, u32(width), u32(height), pixels, levels > 1) {
		transfer := sdl.CreateGPUTransferBuffer(_gfx.device, sdl.GPUTransferBufferCreateInfo{
			usage = .UPLOAD,
			size  = u32(len(pixels)),
		})
		if transfer == nil {
			sdl.ReleaseGPUTexture(_gfx.device, gpu_tex)
			return nil
		}
		defer sdl.ReleaseGPUTransferBuffer(_gfx.device, transfer)

		mapped := sdl.MapGPUTransferBuffer(_gfx.device, transfer, false)
		if mapped == nil {
			sdl.ReleaseGPUTexture(_gfx.device, gpu_tex)
			return nil
		}
		runtime.mem_copy_non_overlapping(mapped, raw_data(pixels), len(pixels))
		sdl.UnmapGPUTransferBuffer(_gfx.device, transfer)

		cmd := sdl.AcquireGPUCommandBuffer(_gfx.device)
		if cmd == nil {
			sdl.ReleaseGPUTexture(_gfx.device, gpu_tex)
			return nil
		}
		copy_pass := sdl.BeginGPUCopyPass(cmd)
		if copy_pass == nil {
			_ = sdl.SubmitGPUCommandBuffer(cmd)
			sdl.ReleaseGPUTexture(_gfx.device, gpu_tex)
			return nil
		}
		sdl.UploadToGPUTexture(copy_pass,
			{transfer_buffer = transfer, pixels_per_row = u32(width), rows_per_layer = u32(height)},
			{texture = gpu_tex, w = u32(width), h = u32(height), d = 1},
			false)
		sdl.EndGPUCopyPass(copy_pass)
		if levels > 1 {
			sdl.GenerateMipmapsForGPUTexture(cmd, gpu_tex)
		}
		_ = sdl.SubmitGPUCommandBuffer(cmd)
	}

	tex := new(Texture, runtime.default_allocator())
	tex.gpu = gpu_tex
	tex.width = width
	tex.height = height
	tex.format = .R8G8B8A8_UNORM
	return tex
}

// Overwrites a region of a sampled RGBA8 texture (a dynamic font atlas adding
// a glyph). Batches onto the triple-buffered staging ring when mid-frame outside
// a render pass, falling back to its own command buffer otherwise.
texture_upload_region :: proc(tex: ^Texture, x, y, width, height: i32, pixels: []u8) -> bool {
	if _gfx.device == nil || tex == nil || tex.gpu == nil || x < 0 || y < 0 || width < 1 || height < 1 do return false
	if i64(x) + i64(width) > i64(tex.width) || i64(y) + i64(height) > i64(tex.height) do return false
	expected_bytes := i64(width) * i64(height) * 4
	if expected_bytes <= 0 || i64(len(pixels)) != expected_bytes do return false
	if _queue_texture_upload(tex.gpu, u32(x), u32(y), u32(width), u32(height), pixels, false) {
		return true
	}
	// If the 16 MB staging ring filled mid-frame outside a render pass, flush queued uploads
	// onto `_gfx.cmd` first so upload order on this texture is strictly FIFO, then retry.
	if _gfx.cmd != nil && !_gfx.in_gpu_render_pass {
		_flush_pending_mesh_uploads(_gfx.cmd)
		if _queue_texture_upload(tex.gpu, u32(x), u32(y), u32(width), u32(height), pixels, false) {
			return true
		}
	}
	transfer := sdl.CreateGPUTransferBuffer(_gfx.device, sdl.GPUTransferBufferCreateInfo{usage = .UPLOAD, size = u32(len(pixels))})
	if transfer == nil do return false
	defer sdl.ReleaseGPUTransferBuffer(_gfx.device, transfer)
	mapped := sdl.MapGPUTransferBuffer(_gfx.device, transfer, false)
	if mapped == nil do return false
	runtime.mem_copy_non_overlapping(mapped, raw_data(pixels), len(pixels))
	sdl.UnmapGPUTransferBuffer(_gfx.device, transfer)
	use_frame_cmd := _gfx.cmd != nil && !_gfx.in_gpu_render_pass
	cmd := use_frame_cmd ? _gfx.cmd : sdl.AcquireGPUCommandBuffer(_gfx.device)
	if cmd == nil do return false
	copy_pass := sdl.BeginGPUCopyPass(cmd)
	if copy_pass == nil {
		if !use_frame_cmd do _ = sdl.SubmitGPUCommandBuffer(cmd)
		return false
	}
	sdl.UploadToGPUTexture(copy_pass,
		{transfer_buffer = transfer, pixels_per_row = u32(width), rows_per_layer = u32(height)},
		{texture = tex.gpu, x = u32(x), y = u32(y), w = u32(width), h = u32(height), d = 1},
		false)
	sdl.EndGPUCopyPass(copy_pass)
	if !use_frame_cmd {
		_ = sdl.SubmitGPUCommandBuffer(cmd)
	}
	return true
}

// An in-flight GPU→CPU pixel readback. The copy runs on its own command
// buffer, queued after everything already submitted — poll readiness each
// frame instead of blocking on the fence.
Texture_Download :: struct {
	transfer:      ^sdl.GPUTransferBuffer,
	fence:         ^sdl.GPUFence,
	width, height: i32,
	bgra:          bool,
	// Intermediate texture a swapchain capture copies through, freed with the
	// download. nil for the ordinary render-target path, which reads the RT
	// texture directly.
	scratch_texture: ^sdl.GPUTexture,
}

// Starts an async readback of the texture's pixels. The pass that produced the
// contents must already be SUBMITTED (frame_end) — queue order then guarantees
// the copy sees the finished pixels. Follow with texture_download_ready polls,
// then texture_download_take (or _cancel). nil on failure.
texture_download_begin :: proc(tex: ^Texture) -> ^Texture_Download {
	if _gfx.device == nil || tex == nil || tex.gpu == nil || tex.width < 1 || tex.height < 1 do return nil
	// Only 4-byte-per-pixel RGBA8/BGRA8 formats fit the w*h*4 transfer layout.
	#partial switch tex.format {
	case .R8G8B8A8_UNORM, .R8G8B8A8_UNORM_SRGB, .B8G8R8A8_UNORM, .B8G8R8A8_UNORM_SRGB:
	case:
		return nil
	}
	total_bytes := u64(tex.width) * u64(tex.height) * 4
	if total_bytes == 0 || total_bytes > u64(max(u32)) do return nil
	byte_count := u32(total_bytes)
	transfer := sdl.CreateGPUTransferBuffer(_gfx.device, {usage = .DOWNLOAD, size = byte_count})
	if transfer == nil do return nil
	cmd := sdl.AcquireGPUCommandBuffer(_gfx.device)
	if cmd == nil {
		sdl.ReleaseGPUTransferBuffer(_gfx.device, transfer)
		return nil
	}
	copy_pass := sdl.BeginGPUCopyPass(cmd)
	if copy_pass == nil {
		_ = sdl.CancelGPUCommandBuffer(cmd)
		sdl.ReleaseGPUTransferBuffer(_gfx.device, transfer)
		return nil
	}
	sdl.DownloadFromGPUTexture(copy_pass,
		{texture = tex.gpu, w = u32(tex.width), h = u32(tex.height), d = 1},
		{transfer_buffer = transfer, pixels_per_row = u32(tex.width), rows_per_layer = u32(tex.height)})
	sdl.EndGPUCopyPass(copy_pass)
	fence := sdl.SubmitGPUCommandBufferAndAcquireFence(cmd)
	if fence == nil {
		sdl.ReleaseGPUTransferBuffer(_gfx.device, transfer)
		return nil
	}
	d := new(Texture_Download, runtime.default_allocator())
	d.transfer = transfer
	d.fence = fence
	d.width = tex.width
	d.height = tex.height
	d.bgra = tex.format == .B8G8R8A8_UNORM || tex.format == .B8G8R8A8_UNORM_SRGB
	return d
}

texture_download_ready :: proc(d: ^Texture_Download) -> bool {
	// A swapchain capture has no fence until the frame it rides is submitted.
	if d == nil || _gfx.device == nil || d.fence == nil do return false
	return _fence_signaled(d.fence)
}

// A fence that has been waited on is signaled by definition, so a false
// answer from QueryGPUFence means this SDL build reports the inverse (macOS Metal).
when ODIN_OS == .Darwin {
	@(private = "file")
	_fence_probe :: proc() {
		cmd := sdl.AcquireGPUCommandBuffer(_gfx.device)
		if cmd == nil do return
		fence := sdl.SubmitGPUCommandBufferAndAcquireFence(cmd)
		if fence == nil do return
		defer sdl.ReleaseGPUFence(_gfx.device, fence)
		fences := [1]^sdl.GPUFence{fence}
		_ = sdl.WaitForGPUFences(_gfx.device, true, raw_data(fences[:]), 1)
		_gfx.fence_query_inverted = !sdl.QueryGPUFence(_gfx.device, fence)
	}
}

@(private = "file")
_fence_signaled :: proc(fence: ^sdl.GPUFence) -> bool {
	return sdl.QueryGPUFence(_gfx.device, fence) != _gfx.fence_query_inverted
}

// The pixels as RGBA8 rows top-down, allocated with `allocator`. Frees the
// download — call once, after texture_download_ready. nil slice on map failure.
texture_download_take :: proc(d: ^Texture_Download, allocator := context.allocator) -> []u8 {
	if d == nil do return nil
	defer texture_download_cancel(d)
	if _gfx.device == nil || d.transfer == nil || d.width < 1 || d.height < 1 do return nil
	// QueryGPUFence only reports that the fence signalled; block until the
	// buffer's contents are actually visible to the host before mapping.
	// Without this the map raced the GPU's writes and the tail of the image
	// came back as untouched memory (alpha 0), a different row count each time.
	if d.fence != nil {
		fences := [1]^sdl.GPUFence{d.fence}
		_ = sdl.WaitForGPUFences(_gfx.device, true, raw_data(fences[:]), 1)
	}
	mapped := sdl.MapGPUTransferBuffer(_gfx.device, d.transfer, false)
	if mapped == nil do return nil
	pixels := make([]u8, int(u64(d.width) * u64(d.height) * 4), allocator)
	runtime.mem_copy_non_overlapping(raw_data(pixels), mapped, len(pixels))
	sdl.UnmapGPUTransferBuffer(_gfx.device, d.transfer)
	if d.bgra {
		for i := 0; i < len(pixels); i += 4 {
			pixels[i], pixels[i + 2] = pixels[i + 2], pixels[i]
		}
	}
	return pixels
}

// Frees an in-flight download without taking the pixels (SDL defers the
// actual GPU-side destruction past any pending work).
texture_download_cancel :: proc(d: ^Texture_Download) {
	if d == nil do return
	_swapchain_clear_pending_if(d)
	if _gfx.device != nil {
		if d.fence != nil do sdl.ReleaseGPUFence(_gfx.device, d.fence)
		if d.transfer != nil do sdl.ReleaseGPUTransferBuffer(_gfx.device, d.transfer)
		if d.scratch_texture != nil do sdl.ReleaseGPUTexture(_gfx.device, d.scratch_texture)
	}
	free(d, runtime.default_allocator())
}

texture_destroy :: proc(tex: ^Texture) {
	if tex == nil do return
	if tex.gpu != nil {
		_defer_release_gpu_texture(tex.gpu)
		tex.gpu = nil
	}
	free(tex, runtime.default_allocator())
}

// For imgui: since imgui 1.92.2 the SDLGPU3 backend's ImTextureID is the raw
// SDL_GPUTexture pointer (NOT a sampler-binding struct — passing one crashes,
// see the backend's 2025-08-08 breaking change).
texture_imgui_id :: proc(tex: ^Texture) -> rawptr {
	if tex == nil do return nil
	return tex.gpu
}

mesh_create :: proc(vertices: []Vertex, indices: []u32) -> Mesh {
	if _gfx.device == nil || len(vertices) == 0 || len(indices) == 0 do return {}
	vsize := u32(len(vertices) * size_of(Vertex))
	isize := u32(len(indices) * size_of(u32))
	vbuf := sdl.CreateGPUBuffer(_gfx.device, {usage = {.VERTEX}, size = vsize})
	ibuf := sdl.CreateGPUBuffer(_gfx.device, {usage = {.INDEX}, size = isize})
	if vbuf == nil || ibuf == nil {
		if vbuf != nil do sdl.ReleaseGPUBuffer(_gfx.device, vbuf)
		if ibuf != nil do sdl.ReleaseGPUBuffer(_gfx.device, ibuf)
		return {}
	}

	// Fast path: triple-buffered persistent staging ring inside active frame command buffer
	// (zero transfer-buffer allocation and zero synchronous SubmitGPUCommandBuffer stall).
	if _gfx.cmd != nil && (int(len(_gfx.upload_staging_cpu)) + int(vsize) + int(isize) + 32) <= _UPLOAD_RING_BYTES {
		saved_cpu_len := len(_gfx.upload_staging_cpu)
		saved_pend_len := len(_gfx.pending_mesh_uploads)
		if _queue_buffer_upload(vbuf, raw_data(vertices), vsize) &&
		   _queue_buffer_upload(ibuf, raw_data(indices), isize) {
			return Mesh{vbuf = vbuf, ibuf = ibuf, index_count = u32(len(indices))}
		}
		// Roll back any partial vbuf upload so releasing `vbuf` on fallback failure can never GPU-UAF.
		resize(&_gfx.upload_staging_cpu, saved_cpu_len)
		resize(&_gfx.pending_mesh_uploads, saved_pend_len)
	}

	transfer := sdl.CreateGPUTransferBuffer(_gfx.device, {usage = .UPLOAD, size = vsize + isize})
	if transfer == nil {
		sdl.ReleaseGPUBuffer(_gfx.device, vbuf)
		sdl.ReleaseGPUBuffer(_gfx.device, ibuf)
		return {}
	}
	defer sdl.ReleaseGPUTransferBuffer(_gfx.device, transfer)

	mapped := sdl.MapGPUTransferBuffer(_gfx.device, transfer, false)
	if mapped == nil {
		sdl.ReleaseGPUBuffer(_gfx.device, vbuf)
		sdl.ReleaseGPUBuffer(_gfx.device, ibuf)
		return {}
	}
	runtime.mem_copy_non_overlapping(mapped, raw_data(vertices), int(vsize))
	runtime.mem_copy_non_overlapping(rawptr(uintptr(mapped) + uintptr(vsize)), raw_data(indices), int(isize))
	sdl.UnmapGPUTransferBuffer(_gfx.device, transfer)

	cmd := sdl.AcquireGPUCommandBuffer(_gfx.device)
	if cmd == nil {
		sdl.ReleaseGPUBuffer(_gfx.device, vbuf)
		sdl.ReleaseGPUBuffer(_gfx.device, ibuf)
		return {}
	}
	copy_pass := sdl.BeginGPUCopyPass(cmd)
	if copy_pass == nil {
		_ = sdl.CancelGPUCommandBuffer(cmd)
		sdl.ReleaseGPUBuffer(_gfx.device, vbuf)
		sdl.ReleaseGPUBuffer(_gfx.device, ibuf)
		return {}
	}
	sdl.UploadToGPUBuffer(copy_pass, {transfer_buffer = transfer}, {buffer = vbuf, size = vsize}, false)
	sdl.UploadToGPUBuffer(copy_pass, {transfer_buffer = transfer, offset = vsize}, {buffer = ibuf, size = isize}, false)
	sdl.EndGPUCopyPass(copy_pass)
	_ = sdl.SubmitGPUCommandBuffer(cmd)

	return Mesh{vbuf = vbuf, ibuf = ibuf, index_count = u32(len(indices))}
}

// A mesh whose VERTICES are rewritten every frame and whose indices never
// change — what CPU skinning needs: the index buffer is the bind mesh's, the
// vertex buffer is the posed result.
//
// The transfer buffer is kept rather than recreated per update, and both it and
// the vertex buffer cycle on write so the GPU is never asked to read a buffer
// that is being overwritten.
Dynamic_Mesh :: struct {
	using mesh:    Mesh,
	transfer:      ^sdl.GPUTransferBuffer,
	vertex_capacity: u32,
}

dynamic_mesh_create :: proc(vertex_capacity: int, indices: []u32) -> Dynamic_Mesh {
	vsize := u32(vertex_capacity * size_of(Vertex))
	isize := u32(len(indices) * size_of(u32))
	if _gfx.device == nil || vsize == 0 || isize == 0 do return {}

	vbuf := sdl.CreateGPUBuffer(_gfx.device, {usage = {.VERTEX}, size = vsize})
	ibuf := sdl.CreateGPUBuffer(_gfx.device, {usage = {.INDEX}, size = isize})
	transfer := sdl.CreateGPUTransferBuffer(_gfx.device, {usage = .UPLOAD, size = max(vsize, isize)})
	if vbuf == nil || ibuf == nil || transfer == nil {
		if vbuf != nil do sdl.ReleaseGPUBuffer(_gfx.device, vbuf)
		if ibuf != nil do sdl.ReleaseGPUBuffer(_gfx.device, ibuf)
		if transfer != nil do sdl.ReleaseGPUTransferBuffer(_gfx.device, transfer)
		return {}
	}

	// Indices go up once.
	mapped := sdl.MapGPUTransferBuffer(_gfx.device, transfer, false)
	if mapped == nil {
		sdl.ReleaseGPUBuffer(_gfx.device, vbuf)
		sdl.ReleaseGPUBuffer(_gfx.device, ibuf)
		sdl.ReleaseGPUTransferBuffer(_gfx.device, transfer)
		return {}
	}
	runtime.mem_copy_non_overlapping(mapped, raw_data(indices), int(isize))
	sdl.UnmapGPUTransferBuffer(_gfx.device, transfer)
	cmd := sdl.AcquireGPUCommandBuffer(_gfx.device)
	if cmd == nil {
		sdl.ReleaseGPUBuffer(_gfx.device, vbuf)
		sdl.ReleaseGPUBuffer(_gfx.device, ibuf)
		sdl.ReleaseGPUTransferBuffer(_gfx.device, transfer)
		return {}
	}
	copy_pass := sdl.BeginGPUCopyPass(cmd)
	if copy_pass == nil {
		_ = sdl.CancelGPUCommandBuffer(cmd)
		sdl.ReleaseGPUBuffer(_gfx.device, vbuf)
		sdl.ReleaseGPUBuffer(_gfx.device, ibuf)
		sdl.ReleaseGPUTransferBuffer(_gfx.device, transfer)
		return {}
	}
	sdl.UploadToGPUBuffer(copy_pass, {transfer_buffer = transfer}, {buffer = ibuf, size = isize}, false)
	sdl.EndGPUCopyPass(copy_pass)
	_ = sdl.SubmitGPUCommandBuffer(cmd)

	return Dynamic_Mesh{
		mesh = Mesh{vbuf = vbuf, ibuf = ibuf, index_count = u32(len(indices))},
		transfer = transfer,
		vertex_capacity = u32(vertex_capacity),
	}
}

// Replace the vertex data. Silently does nothing past the capacity the mesh was
// created with, which is the bind mesh's vertex count and never changes.
dynamic_mesh_update :: proc(m: ^Dynamic_Mesh, vertices: []Vertex) {
	if _gfx.device == nil || m == nil || m.vbuf == nil || m.transfer == nil do return
	n := min(u32(len(vertices)), m.vertex_capacity)
	if n == 0 do return
	vsize := n * size_of(Vertex)

	mapped := sdl.MapGPUTransferBuffer(_gfx.device, m.transfer, true) // cycle
	if mapped == nil do return
	runtime.mem_copy_non_overlapping(mapped, raw_data(vertices), int(vsize))
	sdl.UnmapGPUTransferBuffer(_gfx.device, m.transfer)

	cmd := _gfx.cmd
	own_cmd := false
	if cmd == nil || _gfx.in_gpu_render_pass {
		cmd = sdl.AcquireGPUCommandBuffer(_gfx.device)
		own_cmd = true
	}
	if cmd == nil do return

	copy_pass := sdl.BeginGPUCopyPass(cmd)
	if copy_pass != nil {
		sdl.UploadToGPUBuffer(copy_pass, {transfer_buffer = m.transfer}, {buffer = m.vbuf, size = vsize}, true)
		sdl.EndGPUCopyPass(copy_pass)
	}
	if own_cmd {
		_ = sdl.SubmitGPUCommandBuffer(cmd)
	}
}

dynamic_mesh_destroy :: proc(m: ^Dynamic_Mesh) {
	if m == nil do return
	if _gfx.device != nil && m.transfer != nil do sdl.ReleaseGPUTransferBuffer(_gfx.device, m.transfer)
	mesh_destroy(&m.mesh)
	m^ = {}
}

mesh_destroy :: proc(mesh: ^Mesh) {
	if mesh == nil do return
	if _gfx.device != nil {
		if mesh.vbuf != nil do _defer_release_gpu_buffer(mesh.vbuf)
		if mesh.ibuf != nil do _defer_release_gpu_buffer(mesh.ibuf)
	}
	mesh^ = {}
}

// Builds a GPU line index buffer for wireframe rendering of triangle indices.
// Deduplicates shared triangle edges so every edge is rendered exactly once with uniform alpha.
dynamic_mesh_create_wire_indices :: proc(triangle_indices: []u32, vbuf: ^sdl.GPUBuffer) -> Mesh {
	if _gfx.device == nil || len(triangle_indices) < 3 || vbuf == nil do return {}

	seen_edges := make(map[u64]bool, len(triangle_indices), context.temp_allocator)
	lines := make([dynamic]u32, 0, len(triangle_indices) * 2, context.temp_allocator)

	add_edge :: proc(seen: ^map[u64]bool, lines: ^[dynamic]u32, a, b: u32) {
		mi := min(a, b)
		ma := max(a, b)
		key := (u64(mi) << 32) | u64(ma)
		if key in seen do return
		seen[key] = true
		append(lines, a, b)
	}

	for i := 0; i + 2 < len(triangle_indices); i += 3 {
		i0, i1, i2 := triangle_indices[i], triangle_indices[i + 1], triangle_indices[i + 2]
		add_edge(&seen_edges, &lines, i0, i1)
		add_edge(&seen_edges, &lines, i1, i2)
		add_edge(&seen_edges, &lines, i2, i0)
	}

	if len(lines) == 0 do return {}
	isize := u32(len(lines) * size_of(u32))

	ibuf := sdl.CreateGPUBuffer(_gfx.device, {usage = {.INDEX}, size = isize})
	if ibuf == nil do return {}
	if !_queue_buffer_upload(ibuf, raw_data(lines), isize) {
		transfer := sdl.CreateGPUTransferBuffer(_gfx.device, {usage = .UPLOAD, size = isize})
		if transfer == nil {
			sdl.ReleaseGPUBuffer(_gfx.device, ibuf)
			return {}
		}

		mapped := sdl.MapGPUTransferBuffer(_gfx.device, transfer, false)
		if mapped == nil {
			sdl.ReleaseGPUBuffer(_gfx.device, ibuf)
			sdl.ReleaseGPUTransferBuffer(_gfx.device, transfer)
			return {}
		}
		runtime.mem_copy_non_overlapping(mapped, raw_data(lines), int(isize))
		sdl.UnmapGPUTransferBuffer(_gfx.device, transfer)

		cmd := sdl.AcquireGPUCommandBuffer(_gfx.device)
		if cmd == nil {
			sdl.ReleaseGPUBuffer(_gfx.device, ibuf)
			sdl.ReleaseGPUTransferBuffer(_gfx.device, transfer)
			return {}
		}
		copy_pass := sdl.BeginGPUCopyPass(cmd)
		if copy_pass == nil {
			_ = sdl.CancelGPUCommandBuffer(cmd)
			sdl.ReleaseGPUBuffer(_gfx.device, ibuf)
			sdl.ReleaseGPUTransferBuffer(_gfx.device, transfer)
			return {}
		}
		sdl.UploadToGPUBuffer(copy_pass, {transfer_buffer = transfer}, {buffer = ibuf, size = isize}, false)
		sdl.EndGPUCopyPass(copy_pass)
		_ = sdl.SubmitGPUCommandBuffer(cmd)
		sdl.ReleaseGPUTransferBuffer(_gfx.device, transfer)
	}

	return Mesh{
		vbuf        = vbuf,
		ibuf        = ibuf,
		index_count = u32(len(lines)),
	}
}

dynamic_mesh_destroy_wire_indices :: proc(wire_mesh: ^Mesh) {
	if wire_mesh == nil do return
	if _gfx.device != nil && wire_mesh.ibuf != nil do _defer_release_gpu_buffer(wire_mesh.ibuf)
	wire_mesh.ibuf = nil
	wire_mesh.vbuf = nil
	wire_mesh.index_count = 0
}

@(private)
_apply_main_present_mode :: proc(force := false) {
	if _gfx.device == nil || _platform.window == nil do return
	pw, ph: i32
	_ = sdl.GetWindowSizeInPixels(_platform.window, &pw, &ph)
	if pw <= 0 || ph <= 0 do return
	size_changed := pw != _gfx.last_present_win_w || ph != _gfx.last_present_win_h
	_gfx.last_present_win_w = pw
	_gfx.last_present_win_h = ph

	desired := sdl.GPUPresentMode.VSYNC
	if _gfx.multi_viewport_present || _gfx.user_present_mode == .Mailbox {
		if sdl.WindowSupportsGPUPresentMode(_gfx.device, _platform.window, .MAILBOX) {
			desired = .MAILBOX
		} else if sdl.WindowSupportsGPUPresentMode(_gfx.device, _platform.window, .IMMEDIATE) {
			desired = .IMMEDIATE
		}
	} else if _gfx.user_present_mode == .Immediate {
		if sdl.WindowSupportsGPUPresentMode(_gfx.device, _platform.window, .IMMEDIATE) {
			desired = .IMMEDIATE
		} else if sdl.WindowSupportsGPUPresentMode(_gfx.device, _platform.window, .MAILBOX) {
			desired = .MAILBOX
		}
	}

	if !force && _gfx.applied_present_init && desired == _gfx.applied_present_mode && !size_changed {
		return
	}
	if sdl.SetGPUSwapchainParameters(_gfx.device, _platform.window, .SDR, desired) {
		_gfx.applied_present_mode = desired
		_gfx.applied_present_init = true
		_gfx.main_mailbox_active = (desired != .VSYNC)
	} else if !_gfx.applied_present_init {
		_gfx.applied_present_mode = .VSYNC
		_gfx.applied_present_init = true
		_gfx.main_mailbox_active = false
	}
}

set_user_present_mode :: proc(mode: Present_Mode) {
	_gfx.user_present_mode = mode
	_apply_main_present_mode()
}

get_user_present_mode :: proc() -> Present_Mode {
	return _gfx.user_present_mode
}

// Switches the main swapchain to non-blocking IMMEDIATE/MAILBOX while secondary OS viewports
// are active (and re-applies across swapchain pixel-size changes on maximize/restore) so
// higher-Hz secondary monitors never stall behind main FIFO queue backpressure.
set_multi_viewport_present_mode :: proc(multi_active: bool) {
	if _gfx.device == nil || _platform.window == nil do return
	pw, ph: i32
	_ = sdl.GetWindowSizeInPixels(_platform.window, &pw, &ph)
	if _gfx.applied_present_init && multi_active == _gfx.multi_viewport_present && pw == _gfx.last_present_win_w && ph == _gfx.last_present_win_h {
		return
	}
	_gfx.multi_viewport_present = multi_active
	_apply_main_present_mode()
}

is_main_mailbox_active :: proc() -> bool {
	return _gfx.main_mailbox_active
}

