// GPU device, pipelines, textures, meshes, and the frame lifecycle on
// SDL_GPU. One shader pair serves every pipeline; draws are batched CPU-side
// per pass (see pass.odin).
package gfx

import "base:runtime"
import "core:math"
import "core:strings"
import sdl "vendor:sdl3"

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
}

_Pipeline_Kind :: enum u8 {
	Tris,                // alpha-blended, depth test, NO depth write (sprites)
	Tris_Depth,          // opaque, depth test + write, CCW backface-culled (meshes)
	Tris_Depth_Front,    // opaque, depth test + write, CCW front-face culled (negative-scale mirrored meshes)
	Tris_Depth_TwoSided, // opaque, depth test + write, cull NONE (double-sided meshes)
	Tris_Overlay,        // alpha-blended, no depth test (gizmo solids, e.g. arrow cones)
	Lines,               // depth-tested lines (selection outline)
	Lines_Depth,         // depth test + WRITE (editor grid — occludes and is occluded
	                     // by meshes regardless of draw order; sprites still cover it)
	Lines_Overlay,       // no depth test (gizmos)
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
	set:      _Shader_Set,
	samplers: u32,
	ubos:     u32,
	alive:    bool,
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
	swapchain_format: sdl.GPUTextureFormat,
	hdr_format:       sdl.GPUTextureFormat,
	depth_format:     sdl.GPUTextureFormat,
	cmd:                  ^sdl.GPUCommandBuffer, // valid between frame_begin/frame_end
	shader_table:         [dynamic]_Shader_Entry,
	shader_ids:           map[string]u16,
	default_shader_entry: _Shader_Entry,
	pipelines:            _Shader_Set, // = default_shader_entry.set (batch fast path)
	skin_pipeline:        ^sdl.GPUComputePipeline,
	deform_pipeline:      ^sdl.GPUComputePipeline,
	sampler_linear:   ^sdl.GPUSampler,
	sampler_nearest:  ^sdl.GPUSampler,
	sampler_repeat:   ^sdl.GPUSampler, // linear + REPEAT — mesh draws (glTF's default wrap)
	// 2x3 sampler table: [Linear/Nearest][0=Clamp, 1=Repeat, 2=Mirror] (`REV-08`)
	samplers:         [Texture_Filter][3]^sdl.GPUSampler,
	white_tex:        ^Texture,
	window_hdr_rt:    ^Render_Target,
	window_depth:     ^sdl.GPUTexture, // lazily sized to the swapchain
	window_depth_w:   u32,
	window_depth_h:   u32,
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
init :: proc(title: cstring, width, height: i32, show := true) -> bool {
	if !_platform_init(title, width, height, show) do return false

	// On Windows, prefer the Vulkan backend explicitly so SPIR-V shaders are
	// guaranteed native ingestion rather than risking a D3D12 driver selection (`REV-01`).
	when ODIN_OS == .Windows {
		_gfx.device = sdl.CreateGPUDevice({.SPIRV, .MSL}, ODIN_DEBUG, "vulkan")
	}
	if _gfx.device == nil {
		_gfx.device = sdl.CreateGPUDevice({.SPIRV, .MSL}, ODIN_DEBUG, nil)
	}
	if _gfx.device == nil do return false
	if !sdl.ClaimWindowForGPUDevice(_gfx.device, _platform.window) do return false
	_gfx.swapchain_format = sdl.GetGPUSwapchainTextureFormat(_gfx.device, _platform.window)
	_gfx.user_present_mode = .VSync
	_apply_main_present_mode(force = true)
	_gfx.hdr_format = _gfx.swapchain_format
	if sdl.GPUTextureSupportsFormat(_gfx.device, .R16G16B16A16_FLOAT, .D2, {.COLOR_TARGET, .SAMPLER}) {
		_gfx.hdr_format = .R16G16B16A16_FLOAT
	}
	// Probe hardware depth format support (`REV-02`): D32_FLOAT -> D24_UNORM -> D16_UNORM
	_gfx.depth_format = _DEPTH_FORMAT
	for candidate in ([?]sdl.GPUTextureFormat{.D32_FLOAT, .D24_UNORM, .D16_UNORM}) {
		if sdl.GPUTextureSupportsFormat(_gfx.device, candidate, .D2, {.DEPTH_STENCIL_TARGET}) {
			_gfx.depth_format = candidate
			break
		}
	}
	// Three frames in flight (with fallback to 2): lets CPU work and secondary multi-viewport window
	// command buffers overlap smoothly without stalling on swapchain fences.
	if !sdl.SetGPUAllowedFramesInFlight(_gfx.device, 3) {
		if !sdl.SetGPUAllowedFramesInFlight(_gfx.device, 2) do return false
	}
	_fence_probe()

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

	if !_create_pipelines() do return false
	if !_post_fx_init() do return false
	if !_skinning_init() do return false
	if !_deform_init() do return false
	if !_shadow_init() do return false
	if !_probe_gpu_init() do return false
	if !_sdf_init() do return false
	if !_brickmap_init() do return false
	if !_sdfgi_init() do return false

	white := [4]u8{255, 255, 255, 255}
	_gfx.white_tex = texture_create(white[:], 1, 1, mipmaps = false)
	return _gfx.white_tex != nil
}

shutdown :: proc() {
	if _gfx.device != nil {
		_ = sdl.WaitForGPUIdle(_gfx.device)
		_gfx.shutting_down = true
		_pass_shutdown()
		_post_fx_shutdown()
		_sdfgi_shutdown()
		_brickmap_shutdown()
		_sdf_shutdown()
		_probe_gpu_shutdown()
		_shadow_shutdown()
		_deform_shutdown()
		_skinning_shutdown()
		if _gfx.white_tex != nil do texture_destroy(_gfx.white_tex)
		if _gfx.window_hdr_rt != nil do rt_destroy(_gfx.window_hdr_rt)
		if _gfx.window_depth != nil do sdl.ReleaseGPUTexture(_gfx.device, _gfx.window_depth)
		for &entry in _gfx.shader_table {
			if !entry.alive do continue
			for p in entry.set {
				if p != nil do sdl.ReleaseGPUGraphicsPipeline(_gfx.device, p)
			}
		}
		delete(_gfx.shader_table)
		for name, _ in _gfx.shader_ids {
			delete(name)
		}
		delete(_gfx.shader_ids)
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
		// A pending swapchain capture rides THIS buffer, so it needs the fence
		// this submit produces — the ordinary path takes the cheaper submit.
		if d := _swapchain_take_pending(); d != nil {
			d.fence = sdl.SubmitGPUCommandBufferAndAcquireFence(_gfx.cmd)
		} else {
			_ = sdl.SubmitGPUCommandBuffer(_gfx.cmd)
		}
		_gfx.cmd = nil
	} else {
		clear(&_pending_deform_dispatches)
		clear(&_pending_skin_dispatches)
	}
	// The swapchain image belongs to this frame only — a capture must not reach
	// for it after submit.
	_swapchain_frame_clear()
}

command_buffer :: proc() -> ^sdl.GPUCommandBuffer {
	return _gfx.cmd
}

_create_pipelines :: proc() -> bool {
	_gfx.shader_table = make([dynamic]_Shader_Entry, 0, 16)
	_gfx.shader_ids = make(map[string]u16)
	if !shader_register(DEFAULT_SHADER, _WORLD_VERT_SPV, _WORLD_VERT_MSL, _WORLD_FRAG_SPV, _WORLD_FRAG_MSL, writes_albedo = true) do return false
	if !shader_register("lit", _WORLD_VERT_SPV, _WORLD_VERT_MSL, _LIT_FRAG_SPV, _LIT_FRAG_MSL, frag_samplers = 12, frag_uniform_buffers = 2, writes_albedo = true) do return false
	if !shader_register("sdf_slime_lens", _WORLD_VERT_SPV, _WORLD_VERT_MSL, _SDF_SLIME_LENS_SPV, _SDF_SLIME_LENS_MSL, frag_samplers = 12, frag_uniform_buffers = 2, writes_albedo = true) do return false
	if id, ok := _gfx.shader_ids[DEFAULT_SHADER]; ok {
		_gfx.default_shader_entry = _gfx.shader_table[id]
		_gfx.pipelines = _gfx.default_shader_entry.set
	}
	return true
}

@(private)
_lookup_shader_entry :: #force_inline proc(name: string) -> _Shader_Entry {
	if name == "" do return _gfx.default_shader_entry
	if id, ok := _gfx.shader_ids[name]; ok {
		idx := int(id)
		if idx < len(_gfx.shader_table) && _gfx.shader_table[idx].alive {
			return _gfx.shader_table[idx]
		}
	}
	return _gfx.default_shader_entry
}

shader_exists :: proc(name: string) -> bool {
	id, ok := _gfx.shader_ids[name]
	return ok && int(id) < len(_gfx.shader_table) && _gfx.shader_table[id].alive
}

// User shaders are fragment-only: the vertex stage is always the built-in
// world vertex shader (fixed Vertex format + _Uniform contract). Resource
// counts come from import-time reflection, not convention.
shader_register_fragment :: proc(name: string, frag_spv, frag_msl: []u8, num_samplers, num_uniform_buffers: u32) -> bool {
	return shader_register(name, _WORLD_VERT_SPV, _WORLD_VERT_MSL, frag_spv, frag_msl,
		frag_samplers = num_samplers, frag_uniform_buffers = num_uniform_buffers)
}

// Releases the shader's pipelines (SDL_GPU defers actual destruction past
// in-flight frames). Used by shader hot-reload; unknown names are a no-op.
shader_unregister :: proc(name: string) {
	id, ok := _gfx.shader_ids[name]
	if !ok do return
	idx := int(id)
	if idx < len(_gfx.shader_table) && _gfx.shader_table[idx].alive {
		for p in _gfx.shader_table[idx].set {
			if p != nil do sdl.ReleaseGPUGraphicsPipeline(_gfx.device, p)
		}
		_gfx.shader_table[idx] = {}
	}
	key, _ := delete_key(&_gfx.shader_ids, name)
	delete(key)
}

// Builds the full pipeline set for a vertex+fragment shader pair and registers
// it under `name` (draw_mesh's shader parameter). The vertex stage must
// declare 1 UBO (_Uniform layout); fragment resource counts must match the
// shader's declarations (sampler2D at set=2, optional Light UBO at set=3).
// Re-registering a name is an error (false).
shader_register :: proc(name: string, vert_spv, vert_msl, frag_spv, frag_msl: []u8, frag_samplers: u32 = 1, frag_uniform_buffers: u32 = 0, writes_albedo: bool = false) -> bool {
	if shader_exists(name) do return false
	vert := _create_shader(.VERTEX, 0, 1, vert_spv, vert_msl)
	frag := _create_shader(.FRAGMENT, frag_samplers, frag_uniform_buffers, frag_spv, frag_msl)
	if vert == nil || frag == nil do return false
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
	albedo_blend := alpha_blend
	albedo_blend.enable_color_write_mask = true
	if !writes_albedo {
		// Custom 1-output user shaders leave MRT slot 1 untouched cleanly.
		albedo_blend.color_write_mask = {}
	} else {
		// Non-depth-writing overlays/grid lines preserve underlying opaque surface roughness in MRT slot 1 alpha.
		albedo_blend.color_write_mask = {.R, .G, .B}
	}
	color_targets := [2]sdl.GPUColorTargetDescription{
		{
			format      = _gfx.hdr_format,
			blend_state = alpha_blend,
		},
		{
			format      = .R8G8B8A8_UNORM,
			blend_state = albedo_blend,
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
		primitive_type = .TRIANGLELIST,
		rasterizer_state = {
			front_face        = .COUNTER_CLOCKWISE,
			enable_depth_clip = true,
		},
		target_info = {
			color_target_descriptions = &color_targets[0],
			num_color_targets         = 2,
			depth_stencil_format      = _depth_format(),
			has_depth_stencil_target  = true,
		},
	}

	make_pipeline :: proc(
		info: ^sdl.GPUGraphicsPipelineCreateInfo,
		color_targets: ^[2]sdl.GPUColorTargetDescription,
		base_albedo_blend: sdl.GPUColorTargetBlendState,
		writes_albedo: bool,
		primitive: sdl.GPUPrimitiveType,
		depth_test, depth_write: bool,
		cull_mode: sdl.GPUCullMode = .NONE,
	) -> ^sdl.GPUGraphicsPipeline {
		info.primitive_type = primitive
		info.rasterizer_state.cull_mode = cull_mode
		info.rasterizer_state.front_face = .COUNTER_CLOCKWISE
		info.depth_stencil_state = {
			compare_op         = .LESS_OR_EQUAL,
			enable_depth_test  = depth_test,
			enable_depth_write = depth_write,
		}
		color_targets[1].blend_state = {} if (writes_albedo && depth_write) else base_albedo_blend
		return sdl.CreateGPUGraphicsPipeline(_gfx.device, info^)
	}

	set: _Shader_Set
	set[.Tris]                = make_pipeline(&info, &color_targets, albedo_blend, writes_albedo, .TRIANGLELIST, true,  false, .NONE)
	set[.Tris_Depth]          = make_pipeline(&info, &color_targets, albedo_blend, writes_albedo, .TRIANGLELIST, true,  true,  .BACK)
	set[.Tris_Depth_Front]    = make_pipeline(&info, &color_targets, albedo_blend, writes_albedo, .TRIANGLELIST, true,  true,  .FRONT)
	set[.Tris_Depth_TwoSided] = make_pipeline(&info, &color_targets, albedo_blend, writes_albedo, .TRIANGLELIST, true,  true,  .NONE)
	set[.Tris_Overlay]        = make_pipeline(&info, &color_targets, albedo_blend, writes_albedo, .TRIANGLELIST, false, false, .NONE)
	set[.Lines]               = make_pipeline(&info, &color_targets, albedo_blend, writes_albedo, .LINELIST,     true,  false, .NONE)
	set[.Lines_Depth]         = make_pipeline(&info, &color_targets, albedo_blend, writes_albedo, .LINELIST,     true,  true,  .NONE)
	set[.Lines_Overlay]       = make_pipeline(&info, &color_targets, albedo_blend, writes_albedo, .LINELIST,     false, false, .NONE)
	for p in set {
		if p == nil {
			for q in set {
				if q != nil do sdl.ReleaseGPUGraphicsPipeline(_gfx.device, q)
			}
			return false
		}
	}
	entry := _Shader_Entry{
		set      = set,
		samplers = frag_samplers,
		ubos     = frag_uniform_buffers,
		alive    = true,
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
		slot = len(_gfx.shader_table)
		append(&_gfx.shader_table, entry)
	}
	_gfx.shader_ids[strings.clone(name)] = u16(slot)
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
	assert(len(pixels) == int(width * height * 4))
	if _queue_texture_upload(tex.gpu, u32(x), u32(y), u32(width), u32(height), pixels, false) {
		return true
	}
	transfer := sdl.CreateGPUTransferBuffer(_gfx.device, sdl.GPUTransferBufferCreateInfo{usage = .UPLOAD, size = u32(len(pixels))})
	if transfer == nil do return false
	defer sdl.ReleaseGPUTransferBuffer(_gfx.device, transfer)
	mapped := sdl.MapGPUTransferBuffer(_gfx.device, transfer, false)
	if mapped == nil do return false
	runtime.mem_copy_non_overlapping(mapped, raw_data(pixels), len(pixels))
	sdl.UnmapGPUTransferBuffer(_gfx.device, transfer)
	cmd := sdl.AcquireGPUCommandBuffer(_gfx.device)
	if cmd == nil do return false
	copy_pass := sdl.BeginGPUCopyPass(cmd)
	if copy_pass == nil {
		_ = sdl.SubmitGPUCommandBuffer(cmd)
		return false
	}
	sdl.UploadToGPUTexture(copy_pass,
		{transfer_buffer = transfer, pixels_per_row = u32(width), rows_per_layer = u32(height)},
		{texture = tex.gpu, x = u32(x), y = u32(y), w = u32(width), h = u32(height), d = 1},
		false)
	sdl.EndGPUCopyPass(copy_pass)
	_ = sdl.SubmitGPUCommandBuffer(cmd)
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
	byte_count := u32(tex.width * tex.height * 4)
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
	if d.fence == nil do return false
	return _fence_signaled(d.fence)
}

// A fence that has been waited on is signaled by definition, so a false
// answer from QueryGPUFence means this SDL build reports the inverse.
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

@(private = "file")
_fence_signaled :: proc(fence: ^sdl.GPUFence) -> bool {
	return sdl.QueryGPUFence(_gfx.device, fence) != _gfx.fence_query_inverted
}

// The pixels as RGBA8 rows top-down, allocated with `allocator`. Frees the
// download — call once, after texture_download_ready. nil slice on map failure.
texture_download_take :: proc(d: ^Texture_Download, allocator := context.allocator) -> []u8 {
	defer texture_download_cancel(d)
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
	pixels := make([]u8, int(d.width * d.height * 4), allocator)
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
	if d.fence != nil do sdl.ReleaseGPUFence(_gfx.device, d.fence)
	sdl.ReleaseGPUTransferBuffer(_gfx.device, d.transfer)
	if d.scratch_texture != nil do sdl.ReleaseGPUTexture(_gfx.device, d.scratch_texture)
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
		if _queue_buffer_upload(vbuf, raw_data(vertices), vsize) &&
		   _queue_buffer_upload(ibuf, raw_data(indices), isize) {
			return Mesh{vbuf = vbuf, ibuf = ibuf, index_count = u32(len(indices))}
		}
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
	if cmd == nil {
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

