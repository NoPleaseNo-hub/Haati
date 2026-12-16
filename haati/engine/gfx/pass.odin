// Render passes and the CPU draw batch. pass_begin_* only records the
// target; pass_end encodes one copy pass (vertex upload) followed by one
// render pass replaying the recorded draws — copy passes can't nest inside
// render passes, and this keeps mid-pass texture_create legal.
package gfx

import "base:runtime"
import "core:math"
import "core:slice"
import sdl "vendor:sdl3"
import "../core"
import "../crash_journal"

Render_Target :: struct {
	color, depth:         ^sdl.GPUTexture,
	hdr_color:            ^sdl.GPUTexture,
	albedo_tex:           ^sdl.GPUTexture,
	bloom_mips:           [BLOOM_MIP_COUNT]^sdl.GPUTexture,
	bloom_mip_w:          [BLOOM_MIP_COUNT]u32,
	bloom_mip_h:          [BLOOM_MIP_COUNT]u32,
	ao_tex:               ^sdl.GPUTexture,
	ao_blur_tex:          ^sdl.GPUTexture,
	bent_norm_tex:        ^sdl.GPUTexture,
	bent_norm_blur_tex:   ^sdl.GPUTexture,
	ssgi_tex:             ^sdl.GPUTexture,
	ssgi_blur_tex:        ^sdl.GPUTexture,
	lumen_hist_tex:       ^sdl.GPUTexture,
	lumen_hist_next_tex:  ^sdl.GPUTexture,
	sp_pos_tex:           ^sdl.GPUTexture,
	sp_norm_tex:          ^sdl.GPUTexture,
	sp_rad_tex:           ^sdl.GPUTexture,
	sp_prev_pos_tex:      ^sdl.GPUTexture,
	sp_prev_norm_tex:     ^sdl.GPUTexture,
	sp_prev_rad_tex:      ^sdl.GPUTexture,
	sp_sh_tex:            ^sdl.GPUTexture,
	fluid_depth_d32:      ^sdl.GPUTexture,
	fluid_depth_a:        ^sdl.GPUTexture,
	fluid_depth_b:        ^sdl.GPUTexture,
	fluid_thick:          ^sdl.GPUTexture,
	fluid_shaded:         ^sdl.GPUTexture,
	sp_has_prev:          bool,
	ao_w, ao_h:           u32,
	sp_cols, sp_rows:     u32,
	lumen_has_history:    bool,
	lumen_prev_view_proj: matrix[4, 4]f32,
	lumen_frame_idx:      u32,
	width, height:        i32,
}

MAX_RT_DIM :: i32(8192)

// Compact 2-byte draw flags packed via Odin native bit_field (eliminates bool padding holes in _Draw).
_Draw_Flags :: bit_field u16 {
	kind:         _Pipeline_Kind | 4,
	is_mesh:      bool           | 1,
	no_shadow:    bool           | 1,
	double_sided: bool           | 1,
	has_bounds:   bool           | 1,
	has_scissor:  bool           | 1,
	_pad:         u8             | 7,
}
#assert(size_of(_Draw_Flags) == 2)

// 1-to-1 shadow atlas tile visibility bitmask + caster metadata packed into one u32:
//   bits  0..2  = directional CSM tiles 0..2
//   bit   3     = primary spot tile 3
//   bits  4..9  = point0 cubemap tiles 4..9
//   bits 10..15 = point1 cubemap tiles 10..15
//   bit  16     = world-anchored probe directional atlas
_Shadow_Caster_Flags :: bit_field u32 {
	csm_mask:     u8             | 3,
	spot_vis:     bool           | 1,
	p0_face_mask: u8             | 6,
	p1_face_mask: u8             | 6,
	probe_vis:    bool           | 1,
	kind:         _Pipeline_Kind | 4,
	double_sided: bool           | 1,
	has_bounds:   bool           | 1,
	_pad:         u16            | 9,
}
#assert(size_of(_Shadow_Caster_Flags) == 4)

_SHADOW_ANY_TILE_MASK :: u32(0x1FFFF)

// Tight 128-byte (2 cache lines) shadow caster record with optional alpha-cutout texture + threshold.
_Shadow_Caster :: struct {
	model:         matrix[4, 4]f32,
	vbuf:          ^sdl.GPUBuffer,
	ibuf:          ^sdl.GPUBuffer,
	alpha_tex:     ^Texture,
	bounds_center: [3]f32,
	bounds_radius: f32,
	mesh_first:    u32,
	mesh_count:    u32,
	alpha_cutoff:  f32,
	color_alpha:   f32,
	flags:         _Shadow_Caster_Flags,
	base_vertex:   i32,
}
#assert(size_of(_Shadow_Caster) == 128)

// Per-instance payload uploaded to vertex RO storage buffer (std430: mat4 + vec4 = 80 bytes).
Mesh_Instance :: struct {
	model: matrix[4, 4]f32,
	color: [4]f32,
}
#assert(size_of(Mesh_Instance) == 80)

_Draw :: struct {
	model:          matrix[4, 4]f32,
	color:          [4]f32,
	bounds_center:  [3]f32, // conservative world-space bounding sphere center (for shadow culling)
	bounds_radius:  f32,    // >0 enables shadow frustum/range culling
	texture:        ^Texture, // nil = white
	mesh:           Mesh,     // mesh draws
	shader:         string,   // "" = DEFAULT_SHADER (meshes and batched quads)
	material:       []u8,     // fragment UBO slot 1 bytes (shader property block); nil = none
	extra_tex:      []^Texture, // fragment sampler bindings 1..N (multi-texture shaders); nil entries = white
	vp_index:       i32,
	first_vertex:   u32, // batch draws
	vertex_count:   u32,
	mesh_first:     u32, // index range within the mesh (submeshes)
	mesh_count:     u32,
	first_instance: u32, // offset into _pass.instances when instance_count > 0
	instance_count: u32, // >0 = GPU-instanced mesh draw
	scissor_rect:   [4]i32, // optional UI overlay scissor [x, y, w, h] when flags.has_scissor
	flags:          _Draw_Flags,
}

// Fragment sampler slots a single draw can bind (mirrors the importer's
// SHADER_MAX_SAMPLERS — pipelines are created with at most this many).
// Slots 0..9 are user material textures (10 samplers); slots 10..15 are engine globals.
MAX_FRAGMENT_SAMPLERS :: 16
SHADOW_SAMPLER_SLOT   :: 11
DDGI_IRRADIANCE_SLOT  :: 12
DDGI_DEPTH_SLOT       :: 13
_ENGINE_GLOBAL_SAMPLER_MASK :: u16((1 << 10) | (1 << 11) | (1 << 12) | (1 << 13) | (1 << 14) | (1 << 15))

// Must match the GLSL UBO (std140: mat4, mat4, vec4). Batch draws push
// model = identity (vertices are pre-transformed to world space).
_Uniform :: struct {
	view_proj: matrix[4, 4]f32,
	model:     matrix[4, 4]f32,
	tint:      [4]f32,
}

// Up to MAX_LIGHTS lights reach the shader in one UBO. Matches the Light
// component's pool max, so every enabled light in a scene fits.
MAX_LIGHTS :: 64

Light_Kind :: enum u32 {
	Directional,
	Point,
	Spot,
}

@(private)
_sampler_for_texture :: #force_inline proc(t: ^Texture, is_mesh: bool) -> ^sdl.GPUSampler {
	if t == nil do return is_mesh ? _gfx.sampler_repeat : _gfx.sampler_linear
	wrap_idx: int
	switch t.wrap {
	case .Default: wrap_idx = is_mesh ? 1 : 0
	case .Repeat:  wrap_idx = 1
	case .Clamp:   wrap_idx = 0
	case .Mirror:  wrap_idx = 2
	}
	if s := _gfx.samplers[t.filter][wrap_idx]; s != nil do return s
	return is_mesh ? _gfx.sampler_repeat : _gfx.sampler_linear
}

// One light as the renderer takes it (set_lights). Angles arrive as cosines of
// the HALF angle, so the shader compares dot products directly.
Light :: struct {
	kind:            Light_Kind,
	position:        [3]f32, // point/spot
	direction:       [3]f32, // the way the light travels
	color:           [3]f32,
	intensity:       f32,
	range:           f32,    // point/spot falloff end
	inner_cos:       f32,    // spot: full brightness inside
	outer_cos:       f32,    // spot: zero outside
	cast_shadows:    bool,
	shadow_strength: f32,
	shadow_bias:     f32,
}

// Must match the lit shader's GpuLight (fragment set=3 binding=0), std140:
// four vec4 per light.
_Gpu_Light :: struct {
	pos_type:    [4]f32, // xyz = position, w = kind (0 dir, 1 point, 2 spot)
	dir_range:   [4]f32, // xyz = normalized travel direction, w = range
	color_outer: [4]f32, // rgb premultiplied by intensity, w = cos outer half-angle
	params:      [4]f32, // x = cos inner half-angle, yzw reserved
}

// Must match the lit shader's LightUBO. cam_pos comes from the draw's view
// (set_view_proj), not set_lights — it's filled in at push time per view
// switch.
_Light_Uniform :: struct {
	ambient_count:     [4]f32, // x = ambient floor, y = light count, z = delta_time (s), w = preview debug view mode (0 = final)
	cam_pos:           [4]f32, // xyz = camera world position (specular shaders), w = elapsed time (s)
	lights:            [MAX_LIGHTS]_Gpu_Light,
	shadow_mats:       [16]matrix[4, 4]f32, // 0..2 dir CSM, 3 spot, 4..9 point0, 10..15 point1
	cascade_splits:    [4]f32,              // xyz = cascade max distances, w = spot caster light index (<0 if none)
	shadow_atlas_info: [4]f32,              // x = 1.0/atlas_dim, y = dir strength, z = spot strength, w = enabled (>0.5)
	point_shadow_info: [4]f32,              // x = point0 light idx (<0 none), y = point1 light idx (<0 none), z = p0 en, w = p1 en
	probe_info:        [4]f32,              // x = active count (0..32), y = spec_intensity, z = diffuse_gi_intensity, w = enabled (>0.5)
	probe_sky_top:     [4]f32,              // rgb = linear sky top color, w = 1.0 / 2048.0
	probe_sky_horizon: [4]f32,              // rgb = linear sky horizon color, w = unused
	probes:            [PROBE_UBO_MAX]Gpu_Probe,
	sdf_info:             [4]f32,              // x = enabled (>0.5), y = dfao_intensity, z = near_inv_extent, w = far_inv_extent
	sdf_near_origin_step: [4]f32,              // xyz = near origin, w = near step
	sdf_far_origin_step:  [4]f32,              // xyz = far origin,  w = far step
}

// Matches the previously baked-in lit shader constants, so scenes without a
// Light component keep looking the same: one white directional, 0.35 ambient.
_LIGHT_DEFAULT :: _Light_Uniform{
	ambient_count = {0.35, 1, 0, 0},
	lights = {
		0 = {
			pos_type    = {0, 0, 0, 0},
			dir_range   = {-0.42107597, -0.84215194, -0.33686078, 0}, // normalize({-0.5,-1,-0.4})
			color_outer = {1, 1, 1, 0},
			params      = {0, 0, 0, 0},
		},
	},
}

// One view entry per set_view_proj call: the matrix plus the camera world
// position fragment shaders see as cam_pos.
_View :: struct {
	vp:           matrix[4, 4]f32,
	cam_pos:      [3]f32,
	has_viewport: bool,
	viewport:     sdl.GPUViewport,
}

_pass: struct {
	active:              bool,
	target_rt:           ^Render_Target,
	target_color:        ^sdl.GPUTexture,
	target_albedo:       ^sdl.GPUTexture,
	target_depth:        ^sdl.GPUTexture, // nil = depth-less pass (imgui-only)
	resolve_dst:         ^sdl.GPUTexture,
	resolve_w:           u32,
	resolve_h:           u32,
	clear:               Maybe([4]f32),
	viewport:            Maybe(sdl.GPUViewport),
	depth_load_existing: bool,
	depth_store:         bool,
	light:               Maybe(_Light_Uniform), // nil = _LIGHT_DEFAULT; reset each pass_end
	post_fx:             Post_FX_Config,
	preview_debug_mode:    i32,        // 0 = final lit; 1..N = Material Studio preview debug channel; reset each pass_end
	preview_time_override: Maybe(f32), // nil = live elapsed_time(); reset each pass_end
	vps:            [dynamic]_View,
	vtx:            [dynamic]Vertex,
	instances:      [dynamic]Mesh_Instance,
	draws:          [dynamic]_Draw,
	ui_draws:       [dynamic]_Draw,
	shadow_casters: [dynamic]_Shadow_Caster,
	// GPU-side batch storage, grown on demand, reused across passes/frames
	vbuf:          ^sdl.GPUBuffer,
	transfer:      ^sdl.GPUTransferBuffer,
	vbuf_capacity: u32, // in vertices
	inst_buf:      ^sdl.GPUBuffer,
	inst_transfer: ^sdl.GPUTransferBuffer,
	inst_capacity: u32, // in Mesh_Instance entries
} = {
	post_fx = POST_FX_DEFAULT,
}

_pass_shutdown :: proc() {
	if _pass.vbuf != nil do sdl.ReleaseGPUBuffer(_gfx.device, _pass.vbuf)
	if _pass.transfer != nil do sdl.ReleaseGPUTransferBuffer(_gfx.device, _pass.transfer)
	if _pass.inst_buf != nil do sdl.ReleaseGPUBuffer(_gfx.device, _pass.inst_buf)
	if _pass.inst_transfer != nil do sdl.ReleaseGPUTransferBuffer(_gfx.device, _pass.inst_transfer)
	delete(_pass.vps)
	delete(_pass.vtx)
	delete(_pass.instances)
	delete(_pass.draws)
	delete(_pass.ui_draws)
	delete(_pass.shadow_casters)
	_pass = {post_fx = POST_FX_DEFAULT}
}

@(private = "file")
_rt_release_textures :: proc(rt: ^Render_Target) {
	if rt == nil || _gfx.device == nil do return
	if rt.color != nil do _defer_release_gpu_texture(rt.color)
	if rt.hdr_color != nil do _defer_release_gpu_texture(rt.hdr_color)
	if rt.albedo_tex != nil do _defer_release_gpu_texture(rt.albedo_tex)
	if rt.depth != nil do _defer_release_gpu_texture(rt.depth)
	for i in 0 ..< BLOOM_MIP_COUNT {
		if rt.bloom_mips[i] != nil do _defer_release_gpu_texture(rt.bloom_mips[i])
	}
	if rt.ao_tex != nil do _defer_release_gpu_texture(rt.ao_tex)
	if rt.ao_blur_tex != nil do _defer_release_gpu_texture(rt.ao_blur_tex)
	if rt.bent_norm_tex != nil do _defer_release_gpu_texture(rt.bent_norm_tex)
	if rt.bent_norm_blur_tex != nil do _defer_release_gpu_texture(rt.bent_norm_blur_tex)
	if rt.ssgi_tex != nil do _defer_release_gpu_texture(rt.ssgi_tex)
	if rt.ssgi_blur_tex != nil do _defer_release_gpu_texture(rt.ssgi_blur_tex)
	if rt.lumen_hist_tex != nil do _defer_release_gpu_texture(rt.lumen_hist_tex)
	if rt.lumen_hist_next_tex != nil do _defer_release_gpu_texture(rt.lumen_hist_next_tex)
	if rt.sp_pos_tex != nil do _defer_release_gpu_texture(rt.sp_pos_tex)
	if rt.sp_norm_tex != nil do _defer_release_gpu_texture(rt.sp_norm_tex)
	if rt.sp_rad_tex != nil do _defer_release_gpu_texture(rt.sp_rad_tex)
	if rt.sp_prev_pos_tex != nil do _defer_release_gpu_texture(rt.sp_prev_pos_tex)
	if rt.sp_prev_norm_tex != nil do _defer_release_gpu_texture(rt.sp_prev_norm_tex)
	if rt.sp_prev_rad_tex != nil do _defer_release_gpu_texture(rt.sp_prev_rad_tex)
	if rt.sp_sh_tex != nil do _defer_release_gpu_texture(rt.sp_sh_tex)
	if rt.fluid_depth_d32 != nil do _defer_release_gpu_texture(rt.fluid_depth_d32)
	if rt.fluid_depth_a != nil do _defer_release_gpu_texture(rt.fluid_depth_a)
	if rt.fluid_depth_b != nil do _defer_release_gpu_texture(rt.fluid_depth_b)
	if rt.fluid_thick != nil do _defer_release_gpu_texture(rt.fluid_thick)
	if rt.fluid_shaded != nil do _defer_release_gpu_texture(rt.fluid_shaded)
	rt.color = nil
	rt.hdr_color = nil
	rt.albedo_tex = nil
	rt.depth = nil
	rt.bloom_mips = {}
	rt.bloom_mip_w = {}
	rt.bloom_mip_h = {}
	rt.ao_tex = nil
	rt.ao_blur_tex = nil
	rt.bent_norm_tex = nil
	rt.bent_norm_blur_tex = nil
	rt.ssgi_tex = nil
	rt.ssgi_blur_tex = nil
	rt.lumen_hist_tex = nil
	rt.lumen_hist_next_tex = nil
	rt.sp_pos_tex = nil
	rt.sp_norm_tex = nil
	rt.sp_rad_tex = nil
	rt.sp_prev_pos_tex = nil
	rt.sp_prev_norm_tex = nil
	rt.sp_prev_rad_tex = nil
	rt.sp_sh_tex = nil
	rt.fluid_depth_d32 = nil
	rt.fluid_depth_a = nil
	rt.fluid_depth_b = nil
	rt.fluid_thick = nil
	rt.fluid_shaded = nil
	rt.sp_has_prev = false
	rt.ao_w = 0
	rt.ao_h = 0
	rt.sp_cols = 0
	rt.sp_rows = 0
	rt.lumen_has_history = false
	rt.lumen_prev_view_proj = {}
	rt.lumen_frame_idx = 0
}

@(private = "file")
_rt_populate :: proc(rt: ^Render_Target, width, height: i32, with_color: bool) -> bool {
	if _gfx.device == nil || rt == nil do return false
	w := clamp(width, 1, MAX_RT_DIM)
	h := clamp(height, 1, MAX_RT_DIM)

	color: ^sdl.GPUTexture
	if with_color {
		color = sdl.CreateGPUTexture(_gfx.device, sdl.GPUTextureCreateInfo{
			type                 = .D2,
			format               = _gfx.swapchain_format,
			usage                = {.COLOR_TARGET, .SAMPLER},
			width                = u32(w),
			height               = u32(h),
			layer_count_or_depth = 1,
			num_levels           = 1,
		})
	}
	hdr_color := sdl.CreateGPUTexture(_gfx.device, sdl.GPUTextureCreateInfo{
		type                 = .D2,
		format               = _gfx.hdr_format,
		usage                = {.COLOR_TARGET, .SAMPLER},
		width                = u32(w),
		height               = u32(h),
		layer_count_or_depth = 1,
		num_levels           = 1,
	})
	albedo_tex := sdl.CreateGPUTexture(_gfx.device, sdl.GPUTextureCreateInfo{
		type                 = .D2,
		format               = .R8G8B8A8_UNORM,
		usage                = {.COLOR_TARGET, .SAMPLER},
		width                = u32(w),
		height               = u32(h),
		layer_count_or_depth = 1,
		num_levels           = 1,
	})
	depth := sdl.CreateGPUTexture(_gfx.device, sdl.GPUTextureCreateInfo{
		type                 = .D2,
		format               = _depth_format(),
		usage                = {.DEPTH_STENCIL_TARGET, .SAMPLER},
		width                = u32(w),
		height               = u32(h),
		layer_count_or_depth = 1,
		num_levels           = 1,
	})
	if hdr_color == nil || albedo_tex == nil || depth == nil || (with_color && color == nil) {
		if color != nil do sdl.ReleaseGPUTexture(_gfx.device, color)
		if hdr_color != nil do sdl.ReleaseGPUTexture(_gfx.device, hdr_color)
		if albedo_tex != nil do sdl.ReleaseGPUTexture(_gfx.device, albedo_tex)
		if depth != nil do sdl.ReleaseGPUTexture(_gfx.device, depth)
		return false
	}

	rt.width = w
	rt.height = h
	rt.color = color
	rt.hdr_color = hdr_color
	rt.albedo_tex = albedo_tex
	rt.depth = depth

	// Compute half-res AO/GI and Screen-Probe grid dimensions upfront, but LAZY-ALLOCATE
	// those 15 heavyweight RGBA16F textures on first use so 2D/preview/GI-Off viewports
	// never burn ~75+ MB VRAM on unused GI/AO buffers!
	ao_w := max(u32(w) / 2, 1)
	ao_h := max(u32(h) / 2, 1)
	rt.ao_w = ao_w
	rt.ao_h = ao_h
	rt.sp_cols = max((ao_w + 7) / 8, 1)
	rt.sp_rows = max((ao_h + 7) / 8, 1)
	rt.sp_has_prev = false
	rt.lumen_has_history = false

	mw := u32(w)
	mh := u32(h)
	for i in 0 ..< BLOOM_MIP_COUNT {
		mw = max(mw / 2, 1)
		mh = max(mh / 2, 1)
		mip := sdl.CreateGPUTexture(_gfx.device, sdl.GPUTextureCreateInfo{
			type                 = .D2,
			format               = _gfx.hdr_format,
			usage                = {.COLOR_TARGET, .SAMPLER},
			width                = mw,
			height               = mh,
			layer_count_or_depth = 1,
			num_levels           = 1,
		})
		if mip == nil {
			_rt_release_textures(rt)
			return false
		}
		rt.bloom_mips[i] = mip
		rt.bloom_mip_w[i] = mw
		rt.bloom_mip_h[i] = mh
	}
	return true
}

// Lazily allocates half-res GTAO + Bent Normal ping-pong targets only when AO is enabled on this RT.
@(private)
_rt_ensure_ao_textures :: proc(rt: ^Render_Target) -> bool {
	if _gfx.device == nil || rt == nil || rt.ao_w == 0 || rt.ao_h == 0 do return false
	if rt.ao_tex != nil && rt.ao_blur_tex != nil && rt.bent_norm_tex != nil && rt.bent_norm_blur_tex != nil {
		return true
	}
	info := sdl.GPUTextureCreateInfo{
		type                 = .D2,
		format               = _gfx.hdr_format,
		usage                = {.COLOR_TARGET, .SAMPLER},
		width                = rt.ao_w,
		height               = rt.ao_h,
		layer_count_or_depth = 1,
		num_levels           = 1,
	}
	if rt.ao_tex == nil             do rt.ao_tex             = sdl.CreateGPUTexture(_gfx.device, info)
	if rt.ao_blur_tex == nil        do rt.ao_blur_tex        = sdl.CreateGPUTexture(_gfx.device, info)
	if rt.bent_norm_tex == nil      do rt.bent_norm_tex      = sdl.CreateGPUTexture(_gfx.device, info)
	if rt.bent_norm_blur_tex == nil do rt.bent_norm_blur_tex = sdl.CreateGPUTexture(_gfx.device, info)
	return rt.ao_tex != nil && rt.ao_blur_tex != nil && rt.bent_norm_tex != nil && rt.bent_norm_blur_tex != nil
}

// Lazily allocates half-res GI resolve/denoise/temporal targets only when a GI solver runs on this RT.
@(private)
_rt_ensure_gi_textures :: proc(rt: ^Render_Target) -> bool {
	if _gfx.device == nil || rt == nil || rt.ao_w == 0 || rt.ao_h == 0 do return false
	if rt.ssgi_tex != nil && rt.ssgi_blur_tex != nil && rt.lumen_hist_tex != nil && rt.lumen_hist_next_tex != nil {
		return true
	}
	color_info := sdl.GPUTextureCreateInfo{
		type                 = .D2,
		format               = _gfx.hdr_format,
		usage                = {.COLOR_TARGET, .SAMPLER},
		width                = rt.ao_w,
		height               = rt.ao_h,
		layer_count_or_depth = 1,
		num_levels           = 1,
	}
	hist_info := sdl.GPUTextureCreateInfo{
		type                 = .D2,
		format               = _gfx.hdr_format,
		usage                = {.COLOR_TARGET, .SAMPLER},
		width                = rt.ao_w,
		height               = rt.ao_h,
		layer_count_or_depth = 1,
		num_levels           = 1,
	}
	if rt.ssgi_tex == nil            do rt.ssgi_tex            = sdl.CreateGPUTexture(_gfx.device, color_info)
	if rt.ssgi_blur_tex == nil       do rt.ssgi_blur_tex       = sdl.CreateGPUTexture(_gfx.device, color_info)
	if rt.lumen_hist_tex == nil      do rt.lumen_hist_tex      = sdl.CreateGPUTexture(_gfx.device, hist_info)
	if rt.lumen_hist_next_tex == nil do rt.lumen_hist_next_tex = sdl.CreateGPUTexture(_gfx.device, hist_info)
	return rt.ssgi_tex != nil && rt.ssgi_blur_tex != nil && rt.lumen_hist_tex != nil && rt.lumen_hist_next_tex != nil
}

// Lazily allocates Screen-Space Fluid Rendering (SSFR) targets ONLY when `.Liquid` emitters are active!
@(private)
_rt_ensure_fluid_textures :: proc(rt: ^Render_Target) -> bool {
	if _gfx.device == nil || rt == nil || rt.width <= 0 || rt.height <= 0 || rt.ao_w == 0 || rt.ao_h == 0 do return false
	if rt.fluid_depth_d32 != nil && rt.fluid_depth_a != nil && rt.fluid_depth_b != nil &&
	   rt.fluid_thick != nil && rt.fluid_shaded != nil {
		return true
	}
	w := u32(rt.width)
	h := u32(rt.height)
	if rt.fluid_depth_d32 == nil {
		rt.fluid_depth_d32 = sdl.CreateGPUTexture(_gfx.device, sdl.GPUTextureCreateInfo{
			type = .D2, format = _depth_format(), usage = {.DEPTH_STENCIL_TARGET},
			width = w, height = h, layer_count_or_depth = 1, num_levels = 1,
		})
	}
	dfmt := _vfx_fluid_depth_format()
	lin_info := sdl.GPUTextureCreateInfo{
		type = .D2, format = dfmt, usage = {.COLOR_TARGET, .SAMPLER},
		width = w, height = h, layer_count_or_depth = 1, num_levels = 1,
	}
	if rt.fluid_depth_a == nil do rt.fluid_depth_a = sdl.CreateGPUTexture(_gfx.device, lin_info)
	if rt.fluid_depth_b == nil do rt.fluid_depth_b = sdl.CreateGPUTexture(_gfx.device, lin_info)
	if rt.fluid_thick == nil {
		rt.fluid_thick = sdl.CreateGPUTexture(_gfx.device, sdl.GPUTextureCreateInfo{
			type = .D2, format = _gfx.hdr_format, usage = {.COLOR_TARGET, .SAMPLER},
			width = rt.ao_w, height = rt.ao_h, layer_count_or_depth = 1, num_levels = 1,
		})
	}
	if rt.fluid_shaded == nil {
		rt.fluid_shaded = sdl.CreateGPUTexture(_gfx.device, sdl.GPUTextureCreateInfo{
			type = .D2, format = _gfx.hdr_format, usage = {.COLOR_TARGET, .SAMPLER},
			width = w, height = h, layer_count_or_depth = 1, num_levels = 1,
		})
	}
	return rt.fluid_depth_d32 != nil && rt.fluid_depth_a != nil && rt.fluid_depth_b != nil &&
	       rt.fluid_thick != nil && rt.fluid_shaded != nil
}

// Lazily allocates the 7 Screen-Probe Lumen textures strictly when `Screen_Probe_Lumen` (Mode 1) is active.
@(private)
_rt_ensure_screen_probe_textures :: proc(rt: ^Render_Target) -> bool {
	if _gfx.device == nil || rt == nil || rt.sp_cols == 0 || rt.sp_rows == 0 do return false
	if rt.sp_pos_tex != nil && rt.sp_norm_tex != nil && rt.sp_rad_tex != nil &&
	   rt.sp_prev_pos_tex != nil && rt.sp_prev_norm_tex != nil && rt.sp_prev_rad_tex != nil &&
	   rt.sp_sh_tex != nil {
		return true
	}
	sp_pos_info := sdl.GPUTextureCreateInfo{
		type                 = .D2,
		format               = .R16G16B16A16_FLOAT,
		usage                = {.SAMPLER, .COMPUTE_STORAGE_WRITE},
		width                = rt.sp_cols,
		height               = rt.sp_rows * 2,
		layer_count_or_depth = 1,
		num_levels           = 1,
	}
	sp_rad_info := sdl.GPUTextureCreateInfo{
		type                 = .D2,
		format               = .R16G16B16A16_FLOAT,
		usage                = {.SAMPLER, .COMPUTE_STORAGE_WRITE},
		width                = rt.sp_cols * 8,
		height               = rt.sp_rows * 16,
		layer_count_or_depth = 1,
		num_levels           = 1,
	}
	sp_sh_info := sdl.GPUTextureCreateInfo{
		type                 = .D2,
		format               = .R16G16B16A16_FLOAT,
		usage                = {.SAMPLER, .COMPUTE_STORAGE_WRITE},
		width                = rt.sp_cols * 3,
		height               = rt.sp_rows * 2,
		layer_count_or_depth = 1,
		num_levels           = 1,
	}
	if rt.sp_pos_tex == nil       do rt.sp_pos_tex       = sdl.CreateGPUTexture(_gfx.device, sp_pos_info)
	if rt.sp_norm_tex == nil      do rt.sp_norm_tex      = sdl.CreateGPUTexture(_gfx.device, sp_pos_info)
	if rt.sp_rad_tex == nil       do rt.sp_rad_tex       = sdl.CreateGPUTexture(_gfx.device, sp_rad_info)
	if rt.sp_prev_pos_tex == nil  do rt.sp_prev_pos_tex  = sdl.CreateGPUTexture(_gfx.device, sp_pos_info)
	if rt.sp_prev_norm_tex == nil do rt.sp_prev_norm_tex = sdl.CreateGPUTexture(_gfx.device, sp_pos_info)
	if rt.sp_prev_rad_tex == nil  do rt.sp_prev_rad_tex  = sdl.CreateGPUTexture(_gfx.device, sp_rad_info)
	if rt.sp_sh_tex == nil        do rt.sp_sh_tex        = sdl.CreateGPUTexture(_gfx.device, sp_sh_info)
	return rt.sp_pos_tex != nil && rt.sp_norm_tex != nil && rt.sp_rad_tex != nil &&
	       rt.sp_prev_pos_tex != nil && rt.sp_prev_norm_tex != nil && rt.sp_prev_rad_tex != nil &&
	       rt.sp_sh_tex != nil
}

rt_create :: proc(width, height: i32) -> ^Render_Target {
	if _gfx.device == nil do return nil
	rt := new(Render_Target, runtime.default_allocator())
	if !_rt_populate(rt, width, height, true) {
		free(rt, runtime.default_allocator())
		return nil
	}
	return rt
}

// No-op when the size is unchanged. Callers must re-fetch rt_imgui_id after
// a resize (the color texture is recreated) — fetching it every frame is the
// normal pattern.
rt_resize :: proc(rt: ^Render_Target, width, height: i32) {
	if rt == nil do return
	w := clamp(width, 1, MAX_RT_DIM)
	h := clamp(height, 1, MAX_RT_DIM)
	need_color := rt.color != nil || rt.hdr_color == nil
	if rt.width == w && rt.height == h && (!need_color || rt.color != nil) && rt.hdr_color != nil && rt.albedo_tex != nil && rt.depth != nil do return
	tmp: Render_Target
	if !_rt_populate(&tmp, w, h, need_color) do return
	_rt_release_textures(rt)
	rt^ = tmp
}

rt_destroy :: proc(rt: ^Render_Target) {
	if rt == nil do return
	_rt_release_textures(rt)
	rt^ = {}
	free(rt, runtime.default_allocator())
}

@(private = "file")
_window_hdr_rt_ensure :: proc(width, height: i32) -> ^Render_Target {
	if _gfx.device == nil do return nil
	w := clamp(width, 1, MAX_RT_DIM)
	h := clamp(height, 1, MAX_RT_DIM)
	if _gfx.window_hdr_rt == nil {
		rt := new(Render_Target, runtime.default_allocator())
		if !_rt_populate(rt, w, h, false) {
			free(rt, runtime.default_allocator())
			return nil
		}
		_gfx.window_hdr_rt = rt
		return rt
	}
	rt := _gfx.window_hdr_rt
	if rt.width == w && rt.height == h && rt.hdr_color != nil && rt.albedo_tex != nil && rt.depth != nil {
		return rt
	}
	tmp: Render_Target
	if !_rt_populate(&tmp, w, h, false) do return nil
	_rt_release_textures(rt)
	rt^ = tmp
	return rt
}

// imgui 1.92.2+ SDLGPU3 convention: ImTextureID = raw ^sdl.GPUTexture.
rt_imgui_id :: proc(rt: ^Render_Target) -> rawptr {
	if rt == nil do return nil
	return rt.color
}

// Copies the RT's color into a new standalone sampled texture the caller owns
// (texture_destroy frees it). The blit records on the FRAME command buffer, so
// call it between passes, after the pass that filled the RT — ordering within
// the frame makes the copy valid for any later sampling, imgui included.
rt_snapshot :: proc(rt: ^Render_Target) -> ^Texture {
	assert(!_pass.active, "rt_snapshot must run between passes")
	if _gfx.cmd == nil || _gfx.device == nil || rt == nil || rt.color == nil || rt.width < 1 || rt.height < 1 do return nil
	gpu_tex := sdl.CreateGPUTexture(_gfx.device, sdl.GPUTextureCreateInfo{
		type                 = .D2,
		format               = _gfx.swapchain_format,
		usage                = {.SAMPLER, .COLOR_TARGET},
		width                = u32(rt.width),
		height               = u32(rt.height),
		layer_count_or_depth = 1,
		num_levels           = 1,
	})
	if gpu_tex == nil do return nil
	sdl.BlitGPUTexture(_gfx.cmd, sdl.GPUBlitInfo{
		source      = {texture = rt.color, w = u32(rt.width), h = u32(rt.height)},
		destination = {texture = gpu_tex, w = u32(rt.width), h = u32(rt.height)},
		load_op     = .DONT_CARE,
		filter      = .LINEAR,
	})
	tex := new(Texture, runtime.default_allocator())
	tex.gpu = gpu_tex
	tex.width = rt.width
	tex.height = rt.height
	tex.format = _gfx.swapchain_format
	return tex
}

// Async readback of the RT's color contents (texture_download_* protocol).
// The contents must come from an already SUBMITTED frame — calling this at
// the top of a frame reads what the previous frame drew.
rt_download_begin :: proc(rt: ^Render_Target) -> ^Texture_Download {
	if rt == nil || rt.color == nil || rt.width < 1 || rt.height < 1 do return nil
	tex := Texture{gpu = rt.color, width = rt.width, height = rt.height, format = _gfx.swapchain_format}
	return texture_download_begin(&tex)
}

// The swapchain image this frame is drawing into, and its size. Valid between
// pass_begin_swapchain and frame_end. nil outside that window, or on a frame the
// acquire failed (minimized window).
//
// This is what makes an on-demand full-window capture possible: the swapchain
// holds EVERYTHING, imgui panels included, so a copy taken after the UI pass is
// a picture of the whole editor. See swapchain_capture.
@(private = "file")
_swapchain_this_frame: struct {
	tex:  ^sdl.GPUTexture,
	w, h: u32,
}

// Starts a readback of the current swapchain image — the finished frame,
// including every imgui panel.
//
// ONLY runs when someone asks for a screenshot: the cost is one full-screen copy
// plus a download on that single frame, and nothing at all otherwise. That is
// why the frame still renders straight to the swapchain, rather than through an
// offscreen target that would need blitting every frame forever just to keep a
// capture possible.
//
// Both the copy AND the download are encoded into the FRAME's command buffer,
// which is what makes this correct. texture_download_begin would otherwise
// acquire its own buffer and submit it immediately — running the download ahead
// of a copy that is still sitting unsubmitted in the frame buffer, and reading
// an untouched texture. (That produced a solid magenta image: uninitialized
// texture memory, not a broken capture path.)
//
// Call while the frame's command buffer is open and after the UI pass has ended.
// Returns nil when there is no swapchain image this frame.
swapchain_capture_begin :: proc() -> ^Texture_Download {
	if _gfx.device == nil || _swapchain_this_frame.tex == nil do return nil
	if _gfx.cmd == nil || _swapchain_pending_download != nil do return nil
	w := _swapchain_this_frame.w
	h := _swapchain_this_frame.h
	if w < 2 || h < 2 do return nil

	// A swapchain image cannot be downloaded from directly — it belongs to the
	// presentation engine. Copy into a texture that can be, then read that.
	dst := sdl.CreateGPUTexture(_gfx.device, sdl.GPUTextureCreateInfo{
		type                 = .D2,
		format               = _gfx.swapchain_format,
		usage                = {.SAMPLER},
		width                = w,
		height               = h,
		layer_count_or_depth = 1,
		num_levels           = 1,
	})
	if dst == nil do return nil

	byte_count := w * h * 4
	transfer := sdl.CreateGPUTransferBuffer(_gfx.device, {usage = .DOWNLOAD, size = byte_count})
	if transfer == nil {
		sdl.ReleaseGPUTexture(_gfx.device, dst)
		return nil
	}

	// One copy pass on the frame buffer: swapchain -> dst -> transfer buffer.
	copy_pass := sdl.BeginGPUCopyPass(_gfx.cmd)
	if copy_pass == nil {
		sdl.ReleaseGPUTransferBuffer(_gfx.device, transfer)
		sdl.ReleaseGPUTexture(_gfx.device, dst)
		return nil
	}
	sdl.CopyGPUTextureToTexture(copy_pass,
		sdl.GPUTextureLocation{texture = _swapchain_this_frame.tex},
		sdl.GPUTextureLocation{texture = dst}, w, h, 1, false)
	sdl.DownloadFromGPUTexture(copy_pass,
		{texture = dst, w = w, h = h, d = 1},
		{transfer_buffer = transfer, pixels_per_row = w, rows_per_layer = h})
	sdl.EndGPUCopyPass(copy_pass)

	// The frame's own submit carries this, so the fence comes from frame_end.
	d := new(Texture_Download, runtime.default_allocator())
	d.transfer = transfer
	d.fence = nil // set by frame_end
	d.width = i32(w)
	d.height = i32(h)
	d.bgra = _gfx.swapchain_format == .B8G8R8A8_UNORM || _gfx.swapchain_format == .B8G8R8A8_UNORM_SRGB
	d.scratch_texture = dst
	_swapchain_pending_download = d
	return d
}

// A capture whose copy rides this frame's command buffer, waiting for the
// submit in frame_end to give it a fence.
@(private = "file")
_swapchain_pending_download: ^Texture_Download

pass_begin_target :: proc(rt: ^Render_Target, clear: Maybe([4]f32)) {
	assert(!_pass.active, "gfx pass already active")
	_pass.active = true
	if rt != nil {
		_pass.target_rt = rt
		_pass.target_color = rt.hdr_color != nil ? rt.hdr_color : rt.color
		_pass.target_albedo = rt.albedo_tex
		_pass.target_depth = rt.depth
		_pass.resolve_dst = rt.hdr_color != nil ? rt.color : nil
		_pass.resolve_w = u32(max(rt.width, 0))
		_pass.resolve_h = u32(max(rt.height, 0))
	} else {
		_pass.target_rt = nil
		_pass.target_color = nil
		_pass.target_albedo = nil
		_pass.target_depth = nil
		_pass.resolve_dst = nil
		_pass.resolve_w = 0
		_pass.resolve_h = 0
	}
	_pass.clear = clear
}

// When `true` (set during active multi-viewport window drags), `pass_begin_swapchain`
// never block-stalls on `WaitAndAcquireGPUSwapchainTexture` if the main swapchain image
// is busy; this keeps dragged secondary OS windows moving at full 120-240 Hz without VSYNC serialization spikes!
skip_swapchain_wait_on_drag := false

// When `true` (any secondary OS viewport window exists), `pass_begin_swapchain`
// yields cleanly if the main swapchain has no free image instead of blocking on
// `WaitAndAcquireGPUSwapchainTexture`, preventing a maximized or covering secondary
// window from freezing the event loop on an occluded FIFO swapchain.
skip_swapchain_wait_secondary := false

// When `true` (a secondary OS viewport completely covers the main window),
// skip acquiring the main swapchain altogether this frame.
skip_main_swapchain := false

// True on frames where `WaitAndAcquireGPUSwapchainTexture` already waited on VSYNC.
swapchain_waited_this_frame := false

// Acquires the swapchain image; false when the window is minimized (skip
// drawing this frame). The window depth buffer is lazily (re)sized.
// depth=false makes a depth-less pass — REQUIRED when only external
// pipelines without a depth attachment draw in it (the editor's imgui pass);
// our own gfx pipelines must NOT draw in such a pass (they declare D32).
pass_begin_swapchain :: proc(clear: Maybe([4]f32), depth := true) -> bool {
	assert(!_pass.active, "gfx pass already active")
	swapchain_waited_this_frame = false
	if _gfx.cmd == nil || _gfx.device == nil || _platform.window == nil do return false
	swap_tex: ^sdl.GPUTexture
	w, h: u32

	flags := sdl.GetWindowFlags(_platform.window)
	if skip_main_swapchain || .MINIMIZED in flags || .HIDDEN in flags || .OCCLUDED in flags {
		return false
	}

	// Try acquiring swapchain texture without blocking indefinitely.
	// If unacquired (e.g. display standby, lock screen, or background occlusion),
	// only block-wait if the app currently has user focus and no secondary
	// OS windows/drags are active; otherwise yield so secondary viewports
	// and the frame pacer keep pumping smoothly.
	if !sdl.AcquireGPUSwapchainTexture(_gfx.cmd, _platform.window, &swap_tex, &w, &h) {
		return false
	}
	if swap_tex == nil {
		app_unfocused := sdl.GetKeyboardFocus() == nil && sdl.GetMouseFocus() == nil
		if skip_swapchain_wait_on_drag || skip_swapchain_wait_secondary || app_unfocused {
			return false
		}
		swapchain_waited_this_frame = true
		if !sdl.WaitAndAcquireGPUSwapchainTexture(_gfx.cmd, _platform.window, &swap_tex, &w, &h) {
			return false
		}
	}
	if swap_tex == nil || w == 0 || h == 0 do return false

	// Remembered for an on-demand capture later this frame (swapchain_capture).
	_swapchain_this_frame = {tex = swap_tex, w = w, h = h}

	if !depth {
		_pass.active = true
		_pass.target_rt = nil
		_pass.target_color = swap_tex
		_pass.target_albedo = nil
		_pass.target_depth = nil
		_pass.resolve_dst = nil
		_pass.resolve_w = 0
		_pass.resolve_h = 0
		_pass.clear = clear
		return true
	}

	hdr_rt := _window_hdr_rt_ensure(i32(w), i32(h))
	if hdr_rt == nil do return false

	_pass.active = true
	_pass.target_rt = hdr_rt
	_pass.target_color = hdr_rt.hdr_color
	_pass.target_albedo = hdr_rt.albedo_tex
	_pass.target_depth = hdr_rt.depth
	_pass.resolve_dst = swap_tex
	_pass.resolve_w = w
	_pass.resolve_h = h
	_pass.clear = clear
	return true
}

// Directional light for the CURRENT pass's lit-shader draws (one light —
// per-draw light lists are a later problem). Each direction is the way the
// light travels (sun → scene); zero-length falls back to straight down. Not
// calling this keeps the default (one white directional, 0.35 ambient).
set_lights :: proc(ls: []Light, ambient: f32) {
	u := _Light_Uniform{}
	n := min(len(ls), MAX_LIGHTS)
	u.ambient_count = {clamp(ambient, 0, 1), f32(n), 0, 0}
	for i in 0 ..< n {
		l := ls[i]
		d := l.direction
		len_sq := d.x * d.x + d.y * d.y + d.z * d.z
		if len_sq < 1e-12 {
			d = {0, -1, 0}
		} else {
			d /= math.sqrt(len_sq)
		}
		shadow_flag := f32(l.cast_shadows ? -2.0 : -1.0)
		strength := l.cast_shadows ? clamp(l.shadow_strength, 0.0, 1.0) : 0.0
		bias := l.shadow_bias > 0 ? l.shadow_bias : 0.0015
		u.lights[i] = _Gpu_Light{
			pos_type    = {l.position.x, l.position.y, l.position.z, f32(l.kind)},
			dir_range   = {d.x, d.y, d.z, max(l.range, 0)},
			color_outer = {l.color.r * l.intensity, l.color.g * l.intensity, l.color.b * l.intensity, l.outer_cos},
			params      = {l.inner_cos, shadow_flag, strength, bias},
		}
	}
	_pass.light = u
}

// Back to the built-in default (one white directional, 0.35 ambient) — for
// callers that set temporary lights (the inspector's preview headlight) and
// must not leak them into later passes of lightless scenes.
set_lights_default :: proc() {
	_pass.light = _LIGHT_DEFAULT
}

// May change mid-pass (multi-camera stacking, screen-space overlays).
// cam_pos is the camera's world position, exposed to fragment shaders for
// specular terms — screen-space/ortho callers can leave the zero default.
set_view_proj :: proc(vp: matrix[4, 4]f32, cam_pos := [3]f32{0, 0, 0}) {
	v := _View{vp = vp, cam_pos = cam_pos}
	if len(_pass.vps) > 0 && _pass.vps[len(_pass.vps)-1] == v do return
	append(&_pass.vps, v)
}

// Sets active view-projection matrix together with a per-view hardware sub-viewport
// inside the current render pass (used for single-pass 6-face 192x32 DDGI strip capture).
set_view_proj_viewport :: proc(vp: matrix[4, 4]f32, cam_pos: [3]f32, x, y, w, h: f32) {
	v := _View{
		vp           = vp,
		cam_pos      = cam_pos,
		has_viewport = true,
		viewport = sdl.GPUViewport{
			x         = x,
			y         = y,
			w         = w,
			h         = h,
			min_depth = 0.0,
			max_depth = 1.0,
		},
	}
	append(&_pass.vps, v)
}

_MAT4_IDENTITY :: matrix[4, 4]f32{
	1, 0, 0, 0,
	0, 1, 0, 0,
	0, 0, 1, 0,
	0, 0, 0, 1,
}

_current_vp :: proc() -> i32 {
	if len(_pass.vps) == 0 {
		append(&_pass.vps, _View{vp = _MAT4_IDENTITY})
	}
	return i32(len(_pass.vps) - 1)
}

// corners in draw order: bottom-left, bottom-right, top-right, top-left
// (two CCW triangles). tex=nil draws untextured white. shader/material work
// like draw_mesh's (sprite materials); normal is the quad's facing, consumed
// by lighting shaders. Same-state consecutive quads merge into one draw —
// distinct material slices don't merge (compared by pointer). depth_test=false
// draws over everything (gizmo icons).
draw_quad_colors :: proc(corners: [4][3]f32, uvs: [4][2]f32, colors: [4][4]f32, tex: ^Texture, shader := "", material: []u8 = nil, normal := [3]f32{0, 0, 1}, extra_tex: []^Texture = nil, depth_test := true, blend_mode: Blend_Mode = .Opaque, ui_overlay := false, has_scissor := false, scissor_rect := [4]i32{}) {
	c0 := _color_u8(colors[0])
	c1 := _color_u8(colors[1])
	c2 := _color_u8(colors[2])
	c3 := _color_u8(colors[3])
	first := u32(len(_pass.vtx))
	n := normal
	append(&_pass.vtx,
		Vertex{corners[0], n, uvs[0], c0},
		Vertex{corners[1], n, uvs[1], c1},
		Vertex{corners[2], n, uvs[2], c2},
		Vertex{corners[0], n, uvs[0], c0},
		Vertex{corners[2], n, uvs[2], c2},
		Vertex{corners[3], n, uvs[3], c3},
	)
	if ui_overlay {
		_batch_append_ui(tex, first, 6, shader, material, extra_tex, has_scissor, scissor_rect)
		return
	}
	kind: _Pipeline_Kind = .Tris_Overlay
	if depth_test {
		kind = blend_mode == .Additive ? .Tris_Additive : .Tris
	}
	_batch_append(kind, tex, first, 6, shader, material, extra_tex)
}

draw_quad :: proc(corners: [4][3]f32, uvs: [4][2]f32, color: [4]f32, tex: ^Texture, shader := "", material: []u8 = nil, normal := [3]f32{0, 0, 1}, extra_tex: []^Texture = nil, depth_test := true, blend_mode: Blend_Mode = .Opaque, ui_overlay := false, has_scissor := false, scissor_rect := [4]i32{}) {
	draw_quad_colors(corners, uvs, {color, color, color, color}, tex, shader, material, normal, extra_tex, depth_test, blend_mode, ui_overlay, has_scissor, scissor_rect)
}

// Untextured filled triangle (white 1x1 texture bound at draw). Winding is
// irrelevant — the pipelines don't cull.
draw_triangle :: proc(a, b, c: [3]f32, color: [4]f32, depth_test := true) {
	col := _color_u8(color)
	first := u32(len(_pass.vtx))
	n := [3]f32{0, 0, 1}
	append(&_pass.vtx, Vertex{a, n, {}, col}, Vertex{b, n, {}, col}, Vertex{c, n, {}, col})
	_batch_append(depth_test ? .Tris : .Tris_Overlay, nil, first, 3)
}

// depth_write=true makes the line participate in occlusion both ways (editor
// grid): later depth-tested draws can't paint over closer line pixels.
draw_line :: proc(a, b: [3]f32, color: [4]f32, depth_test := true, depth_write := false) {
	c := _color_u8(color)
	first := u32(len(_pass.vtx))
	n := [3]f32{0, 0, 1}
	kind: _Pipeline_Kind = depth_test ? (depth_write ? .Lines_Depth : .Lines) : .Lines_Overlay
	append(&_pass.vtx, Vertex{a, n, {}, c}, Vertex{b, n, {}, c})
	_batch_append(kind, nil, first, 2)
}

// shader picks a registered shader set (shader_register); ""/unknown names
// fall back to DEFAULT_SHADER. The caller keeps `shader` alive through
// pass_end (material cache / string literals — never temp per-frame builds);
// `material` (property-block UBO bytes for fragment slot 1) may be
// temp-allocated — it's read at pass_end within the same frame.
// index_count=0 draws the whole mesh; a submesh passes its index range.
draw_mesh :: proc(mesh: Mesh, tex: ^Texture, model: matrix[4, 4]f32, color: [4]f32, shader := "", first_index: u32 = 0, index_count: u32 = 0, material: []u8 = nil, extra_tex: []^Texture = nil, no_shadow: bool = false, bounds_center: [3]f32 = {}, bounds_radius: f32 = 0, double_sided: bool = false, transparent: bool = false, blend_mode: Blend_Mode = .Opaque) {
	if mesh.index_count == 0 || mesh.vbuf == nil || mesh.ibuf == nil do return
	count := index_count == 0 ? mesh.index_count : index_count
	if first_index >= mesh.index_count do return
	count = min(count, mesh.index_count - first_index)
	if count == 0 do return
	eff_blend := blend_mode
	if eff_blend == .Opaque && (transparent || color.a < 0.999) {
		eff_blend = .Alpha_Blend
	}
	kind: _Pipeline_Kind = .Tris_Depth
	eff_no_shadow := no_shadow
	switch eff_blend {
	case .Opaque, .Alpha_Cutout:
		if double_sided {
			kind = .Tris_Depth_TwoSided
		} else if model_has_negative_scale(model) {
			kind = .Tris_Depth_Front
		}
	case .Alpha_Blend:
		kind = (double_sided || model_has_negative_scale(model)) ? .Tris : .Tris_Alpha_Cull
		eff_no_shadow = true
	case .Additive:
		kind = .Tris_Additive
		eff_no_shadow = true
	}
	append(&_pass.draws, _Draw{
		flags = {
			kind         = kind,
			is_mesh      = true,
			no_shadow    = eff_no_shadow,
			double_sided = double_sided,
			has_bounds   = bounds_radius > 0,
		},
		texture       = tex,
		vp_index      = _current_vp(),
		mesh          = mesh,
		mesh_first    = first_index,
		mesh_count    = count,
		model         = model,
		color         = color,
		shader        = shader,
		material      = material,
		extra_tex     = extra_tex,
		bounds_center = bounds_center,
		bounds_radius = bounds_radius,
	})
}

// Draws N opaque/alpha-cutout copies of `mesh` in 1 GPU indexed instanced draw call.
// Every built-in and custom fragment shader works automatically via world_instanced.vert.
draw_mesh_instanced :: proc(
	mesh:           Mesh,
	tex:            ^Texture,
	instances:      []Mesh_Instance,
	shader          := "",
	first_index:    u32 = 0,
	index_count:    u32 = 0,
	material:       []u8 = nil,
	extra_tex:      []^Texture = nil,
	double_sided:   bool = false,
	negative_scale: bool = false,
) {
	if len(instances) == 0 || mesh.index_count == 0 || mesh.vbuf == nil || mesh.ibuf == nil do return
	count := index_count == 0 ? mesh.index_count : index_count
	if first_index >= mesh.index_count do return
	count = min(count, mesh.index_count - first_index)
	if count == 0 do return

	kind: _Pipeline_Kind = .Tris_Depth_Instanced
	if double_sided {
		kind = .Tris_Depth_TwoSided_Instanced
	} else if negative_scale {
		kind = .Tris_Depth_Front_Instanced
	}

	first_inst := u32(len(_pass.instances))
	append(&_pass.instances, ..instances)
	append(&_pass.draws, _Draw{
		flags = {
			kind         = kind,
			is_mesh      = true,
			no_shadow    = true,
			double_sided = double_sided,
		},
		texture        = tex,
		vp_index       = _current_vp(),
		mesh           = mesh,
		mesh_first     = first_index,
		mesh_count     = count,
		first_instance = first_inst,
		instance_count = u32(len(instances)),
		shader         = shader,
		material       = material,
		extra_tex      = extra_tex,
	})
}

// Registers an explicit 360-degree shadow caster draw for the active pass
// (independent of camera frustum culling so off-screen roofs/walls keep blocking light).
draw_shadow_caster :: proc(
	mesh:          Mesh,
	model:         matrix[4, 4]f32,
	first_index:   u32 = 0,
	count:         u32 = 0,
	bounds_center: [3]f32 = {},
	bounds_radius: f32 = 0,
	double_sided:  bool = false,
	alpha_tex:     ^Texture = nil,
	alpha_cutoff:  f32 = 0,
	color_alpha:   f32 = 1.0,
) {
	if mesh.index_count == 0 || mesh.vbuf == nil || mesh.ibuf == nil do return
	if first_index >= mesh.index_count do return
	eff_count := min(count > 0 ? count : mesh.index_count, mesh.index_count - first_index)
	if eff_count == 0 do return
	append(&_pass.shadow_casters, _Shadow_Caster{
		model         = model,
		vbuf          = mesh.vbuf,
		ibuf          = mesh.ibuf,
		alpha_tex     = alpha_tex,
		bounds_center = bounds_center,
		bounds_radius = bounds_radius,
		mesh_first    = first_index,
		mesh_count    = eff_count,
		alpha_cutoff  = alpha_cutoff,
		color_alpha   = color_alpha,
		flags         = {
			kind         = double_sided ? .Tris_Depth_TwoSided : .Tris_Depth,
			double_sided = double_sided,
			has_bounds   = bounds_radius > 0,
		},
		base_vertex   = mesh.base_vertex,
	})
}

// Draws indexed lines using a mesh's line index buffer and vertex buffer.
// Used for hardware-accelerated 3D wireframe overlays on skinned or static meshes.
draw_mesh_lines :: proc(mesh: Mesh, model: matrix[4, 4]f32, color: [4]f32, depth_test := true) {
	if mesh.index_count == 0 || mesh.vbuf == nil || mesh.ibuf == nil do return
	append(&_pass.draws, _Draw{
		flags      = {kind = depth_test ? .Lines : .Lines_Overlay, is_mesh = true},
		texture    = nil,
		vp_index   = _current_vp(),
		mesh       = mesh,
		mesh_first = 0,
		mesh_count = mesh.index_count,
		model      = model,
		color      = color,
		shader     = "",
	})
}

_color_u8 :: proc(c: [4]f32) -> [4]u8 {
	return {
		u8(clamp(c.r, 0, 1) * 255),
		u8(clamp(c.g, 0, 1) * 255),
		u8(clamp(c.b, 0, 1) * 255),
		u8(clamp(c.a, 0, 1) * 255),
	}
}

// Extends the previous draw when pipeline/texture/view/shader/material
// match — the common case for sprite runs and grid lines. Material slices
// compare by pointer: callers reuse one packed slice per material to merge.
_batch_append :: proc(kind: _Pipeline_Kind, tex: ^Texture, first: u32, count: u32, shader := "", material: []u8 = nil, extra_tex: []^Texture = nil) {
	vp := _current_vp()
	if len(_pass.draws) > 0 {
		last := &_pass.draws[len(_pass.draws)-1]
		if !last.flags.is_mesh && last.flags.kind == kind && last.texture == tex && last.vp_index == vp &&
		   last.shader == shader &&
		   raw_data(last.material) == raw_data(material) && len(last.material) == len(material) &&
		   raw_data(last.extra_tex) == raw_data(extra_tex) && len(last.extra_tex) == len(extra_tex) &&
		   last.first_vertex + last.vertex_count == first {
			last.vertex_count += count
			return
		}
	}
	append(&_pass.draws, _Draw{
		flags        = {kind = kind},
		texture      = tex,
		vp_index     = vp,
		first_vertex = first,
		vertex_count = count,
		shader       = shader,
		material     = material,
		extra_tex    = extra_tex,
	})
}

_batch_append_ui :: proc(tex: ^Texture, first: u32, count: u32, shader := "", material: []u8 = nil, extra_tex: []^Texture = nil, has_scissor := false, scissor_rect := [4]i32{}) {
	vp := _current_vp()
	if len(_pass.ui_draws) > 0 {
		last := &_pass.ui_draws[len(_pass.ui_draws) - 1]
		if !last.flags.is_mesh && last.flags.kind == .Tris_UI_Overlay && last.texture == tex && last.vp_index == vp &&
		   last.shader == shader &&
		   last.flags.has_scissor == has_scissor && (!has_scissor || last.scissor_rect == scissor_rect) &&
		   raw_data(last.material) == raw_data(material) && len(last.material) == len(material) &&
		   raw_data(last.extra_tex) == raw_data(extra_tex) && len(last.extra_tex) == len(extra_tex) &&
		   last.first_vertex + last.vertex_count == first {
			last.vertex_count += count
			return
		}
	}
	append(&_pass.ui_draws, _Draw{
		flags        = {kind = .Tris_UI_Overlay, has_scissor = has_scissor},
		texture      = tex,
		vp_index     = vp,
		first_vertex = first,
		vertex_count = count,
		shader       = shader,
		material     = material,
		extra_tex    = extra_tex,
		scissor_rect = scissor_rect,
	})
}

@(private = "file")
_pass_finish_reset :: proc() {
	clear(&_pass.vtx)
	clear(&_pass.instances)
	clear(&_pass.draws)
	clear(&_pass.ui_draws)
	clear(&_pass.shadow_casters)
	clear(&_pass.vps)
	_pass.active = false
	_pass.target_rt = nil
	_pass.target_color = nil
	_pass.target_albedo = nil
	_pass.target_depth = nil
	_pass.resolve_dst = nil
	_pass.resolve_w = 0
	_pass.resolve_h = 0
	_pass.viewport = nil
	_pass.depth_load_existing = false
	_pass.depth_store = false
	_pass.light = nil
	_pass.post_fx = POST_FX_DEFAULT
	_pass.preview_debug_mode = 0
	_pass.preview_time_override = nil
	_probe_gpu.capture_active = false
}

// Scoped to the active/next pass and auto-cleared in pass_end so scene/game views stay unaffected.
set_preview_debug_mode :: proc(mode: i32) {
	_pass.preview_debug_mode = mode
}

// Overrides LightUBO elapsed time (`cam_pos.w`) for the active/next pass (e.g. paused/scrubbed Material Studio preview).
set_preview_time_override :: proc(t: Maybe(f32)) {
	_pass.preview_time_override = t
}

@(private = "file")
_apply_viewport_scissor :: #force_inline proc(rp: ^sdl.GPURenderPass, vp: sdl.GPUViewport) {
	v := vp
	sdl.SetGPUViewport(rp, v)
	sc := sdl.Rect{
		x = i32(v.x),
		y = i32(v.y),
		w = max(i32(v.w), 1),
		h = max(i32(v.h), 1),
	}
	sdl.SetGPUScissor(rp, sc)
}

// Aborts an active CPU-recorded render pass (e.g. after a WolfGuard UI sandbox `longjmp`
// unwound past `pass_end` before any SDL_GPU pass began), resetting `_pass` so subsequent
// guarded views and the unguarded main swapchain pass never hit `assert(!_pass.active)`.
pass_abort_if_active :: proc() {
	if !_pass.active || _gfx.in_gpu_render_pass do return
	_pass_finish_reset()
}

// Encodes the pass: batch upload (copy pass), then the render pass replaying
// draws. before_end runs inside the render pass (the editor renders imgui
// draw data there).
pass_end :: proc(before_end: proc(cmd: ^sdl.GPUCommandBuffer, rp: ^sdl.GPURenderPass) = nil) {
	assert(_pass.active, "gfx pass not active")
	if _gfx.cmd == nil || _gfx.device == nil || _pass.target_color == nil {
		_pass_finish_reset()
		return
	}
	crash_journal.enter_unrecoverable_zone()
	defer crash_journal.leave_unrecoverable_zone()
	_flush_pending_mesh_uploads(_gfx.cmd)
	_flush_pending_deform(_gfx.cmd)
	_flush_pending_water_waves(_gfx.cmd)
	_flush_pending_skinning(_gfx.cmd)
	_shadow_ensure_fallback_cleared(_gfx.cmd)
	_sdf_clear_1x1_fallbacks(_gfx.cmd)
	if _probe_gpu.atlas != nil && !_probe_gpu.capture_active && !_probe_gpu.atlas_cleared {
		_probe_ensure_atlas_cleared_raw(_gfx.cmd)
	}
	_gpu_particles_flush_compute(_gfx.cmd)
	batch_ok := _upload_batch()
	inst_ok  := _upload_instances()

	// World pipelines declare 2-MRT HDR+Albedo+Depth attachments; never bind them onto a 1-target
	// depth-less swapchain pass (which also hosts ImGui in `before_end`). Reflection probe face
	// captures intentionally leave `_pass.target_rt == nil` while supplying valid 2-MRT HDR+Albedo+Depth
	// attachments, so only intercept passes that lack MRT albedo or depth!
	overlay_after_hdr := false
	overlay_swap_tex: ^sdl.GPUTexture
	if _pass.target_rt == nil && !_probe_gpu.capture_active && (_pass.target_albedo == nil || _pass.target_depth == nil) && len(_pass.draws) > 0 {
		if _pass.target_color == _swapchain_this_frame.tex && _swapchain_this_frame.w > 0 && _swapchain_this_frame.h > 0 {
			if hdr_rt := _window_hdr_rt_ensure(i32(_swapchain_this_frame.w), i32(_swapchain_this_frame.h)); hdr_rt != nil {
				overlay_swap_tex = _swapchain_this_frame.tex
				overlay_after_hdr = (before_end != nil)
				_pass.target_rt = hdr_rt
				_pass.target_color = hdr_rt.hdr_color
				_pass.target_albedo = hdr_rt.albedo_tex
				_pass.target_depth = hdr_rt.depth
				_pass.resolve_dst = overlay_swap_tex
				_pass.resolve_w = _swapchain_this_frame.w
				_pass.resolve_h = _swapchain_this_frame.h
			} else {
				clear(&_pass.draws)
			}
		} else {
			clear(&_pass.draws)
		}
	}

	color_info := sdl.GPUColorTargetInfo{
		texture  = _pass.target_color,
		load_op  = .LOAD,
		store_op = .STORE,
	}
	if clear, ok := _pass.clear.?; ok {
		color_info.load_op = .CLEAR
		if _pass.target_rt != nil && _pass.post_fx.skybox_enabled && _pass.post_fx.has_world_xform {
			// Clear HDR to zero RGB + zero coverage alpha when procedural skybox is active so
			// alpha-blended meshes, water, 3D quads, and particles accumulate premultiplied RGB +
			// coverage A and composite cleanly over the procedural sky in composite_tonemap.
			color_info.clear_color = {0, 0, 0, 0}
		} else if _pass.target_rt != nil && _gfx.hdr_format != _gfx.swapchain_format {
			lin := core.srgb_to_linear_rgb({clear.r, clear.g, clear.b})
			color_info.clear_color = {lin.x, lin.y, lin.z, clear.a}
		} else {
			color_info.clear_color = {clear.r, clear.g, clear.b, clear.a}
		}
	}
	color_targets := [2]sdl.GPUColorTargetInfo{color_info, {}}
	num_color_targets := u32(1)
	if _pass.target_albedo != nil {
		num_color_targets = 2
		color_targets[1] = sdl.GPUColorTargetInfo{
			texture     = _pass.target_albedo,
			clear_color = {1.0, 1.0, 1.0, 1.0},
			load_op     = _pass.clear != nil ? .CLEAR : .LOAD,
			store_op    = _pass.target_rt != nil ? .STORE : .DONT_CARE,
		}
	}
	// Pre-warm all graphic pipelines BEFORE BeginGPURenderPass so CreateGPUShader /
	// CreateGPUGraphicsPipeline never run inside an active render pass.
	{
		prev_sh := ""
		prev_id := -1
		for &d in _pass.draws {
			if !d.flags.is_mesh && (!batch_ok || _pass.vbuf == nil) do continue
			if d.flags.is_mesh && (d.mesh.vbuf == nil || d.mesh.ibuf == nil || d.mesh_count == 0) do continue
			if prev_id < 0 || d.shader != prev_sh {
				prev_id, _ = _lookup_shader_id(d.shader)
				prev_sh = d.shader
			}
			_ = _shader_get_pipeline(prev_id, d.flags.kind)
		}
	}

	rp: ^sdl.GPURenderPass
	if _pass.target_depth != nil {
		keep_depth := _pass.depth_store || (_pass.target_rt != nil && _pass.resolve_dst != nil && _pass.post_fx.has_inv_proj)
		depth_info := sdl.GPUDepthStencilTargetInfo{
			texture          = _pass.target_depth,
			clear_depth      = 1,
			load_op          = _pass.depth_load_existing ? .LOAD : .CLEAR,
			store_op         = keep_depth ? .STORE : .DONT_CARE,
			stencil_load_op  = .DONT_CARE,
			stencil_store_op = .DONT_CARE,
		}
		rp = sdl.BeginGPURenderPass(_gfx.cmd, &color_targets[0], num_color_targets, &depth_info)
	} else {
		rp = sdl.BeginGPURenderPass(_gfx.cmd, &color_targets[0], num_color_targets, nil)
	}
	if rp == nil {
		_pass_finish_reset()
		return
	}
	_gfx.in_gpu_render_pass = true
	default_vp := sdl.GPUViewport{
		x         = 0,
		y         = 0,
		w         = f32(_pass.target_rt != nil ? max(_pass.target_rt.width, 1) : (_probe_gpu.capture_active ? PROBE_CAPTURE_SIZE : i32(max(_swapchain_this_frame.w, 1)))),
		h         = f32(_pass.target_rt != nil ? max(_pass.target_rt.height, 1) : (_probe_gpu.capture_active ? PROBE_CAPTURE_SIZE : i32(max(_swapchain_this_frame.h, 1)))),
		min_depth = 0.0,
		max_depth = 1.0,
	}
	if vp, has_vp := _pass.viewport.?; has_vp {
		default_vp = vp
		_apply_viewport_scissor(rp, vp)
	}

	// Light + camera uniforms (fragment slot 0) are re-pushed on view switch —
	// cam_pos is per-view (multi-camera passes). Only pipelines that declare
	// the fragment UBO (lit, user shaders) consume them.
	light := _pass.light.? or_else _LIGHT_DEFAULT
	light.ambient_count.z = _platform.delta
	light.ambient_count.w = f32(_pass.preview_debug_mode)
	eff_time := _pass.preview_time_override.? or_else elapsed_time()
	capturing_probe := _probe_gpu.capture_active
	if !capturing_probe {
		light.probe_info             = _probe_gpu.uniform_data.probe_info
		light.probe_sky_top          = _probe_gpu.uniform_data.probe_sky_top
		light.probe_sky_horizon      = _probe_gpu.uniform_data.probe_sky_horizon
		light.probes                 = _probe_gpu.uniform_data.probes
		light.sdf_info               = _sdf_gpu.uniform_data.sdf_info
		light.sdf_near_origin_step   = _sdf_gpu.uniform_data.sdf_near_origin_step
		light.sdf_far_origin_step    = _sdf_gpu.uniform_data.sdf_far_origin_step
	} else {
		light.sdf_info               = {}
		light.sdf_near_origin_step   = {}
		light.sdf_far_origin_step    = {}
		use_probe_dir := _probe_gpu.capture_use_shadows && _shadow.flags.has_valid_probe_dir && _shadow.probe_dir_atlas != nil
		if use_probe_dir {
			light.shadow_mats[0]    = _shadow.probe_dir_mat
			light.cascade_splits    = {shadow_probe_dir_radius(), 0.0, 0.0, -1.0}
			light.shadow_atlas_info = {1.0 / f32(SHADOW_DIR_TILE_SIZE), 1.0, 0.0, 2.0}
			light.point_shadow_info = {-1, -1, 0, 0}
		} else if _probe_gpu.capture_use_shadows && _shadow.flags.has_valid_atlas {
			light.shadow_mats       = _shadow.last_shadow_mats
			light.cascade_splits    = _shadow.last_cascade_splits
			light.shadow_atlas_info = _shadow.last_shadow_atlas_info
			light.point_shadow_info = _shadow.last_point_shadow_info
		} else {
			light.shadow_atlas_info = {}
			light.point_shadow_info = {-1, -1, 0, 0}
		}
		light.probe_info        = {}
	}

	// Precompute pass-invariant global sampler bindings (slots 6..11) and UBO defaults outside the draw loop.
	white_gpu := _gfx.white_tex.gpu
	mesh_default_smp := _sampler_for_texture(_gfx.white_tex, true)
	quad_default_smp := _sampler_for_texture(_gfx.white_tex, false)

	atlas_smp := _gfx.sampler_linear_no_aniso != nil ? _gfx.sampler_linear_no_aniso : _gfx.sampler_linear
	probe_tex := (!capturing_probe && _probe_gpu.atlas != nil) ? _probe_gpu.atlas : white_gpu
	probe_smp := (!capturing_probe && _probe_gpu.atlas != nil) ? atlas_smp : mesh_default_smp
	probe_binding_mesh := sdl.GPUTextureSamplerBinding{texture = probe_tex, sampler = probe_smp}
	probe_binding_quad := sdl.GPUTextureSamplerBinding{texture = probe_tex, sampler = (!capturing_probe && _probe_gpu.atlas != nil) ? atlas_smp : quad_default_smp}

	use_probe_dir_tex := capturing_probe && _probe_gpu.capture_use_shadows && _shadow.flags.has_valid_probe_dir && _shadow.probe_dir_atlas != nil
	shadow_fallback := _shadow.fallback_depth != nil ? _shadow.fallback_depth : white_gpu
	shadow_tex := use_probe_dir_tex ? _shadow.probe_dir_atlas : ((_shadow.flags.has_valid_atlas && _shadow.atlas != nil) ? _shadow.atlas : shadow_fallback)
	shadow_smp := _shadow.sampler != nil ? _shadow.sampler : _gfx.sampler_nearest
	shadow_binding := sdl.GPUTextureSamplerBinding{texture = shadow_tex, sampler = shadow_smp}

	can_sample_sdf := !capturing_probe && _sdf_gpu.uniform_data.sdf_info.x > 0.5 && _sdf_gpu.fallback_cleared
	sdf_near_tex := (can_sample_sdf && _sdf_gpu.has_baked[0] && _sdf_gpu.tex_near != nil) ? _sdf_gpu.tex_near : _sdf_gpu.fallback_tex
	sdf_far_tex  := (can_sample_sdf && _sdf_gpu.has_baked[1] && _sdf_gpu.tex_far != nil) ? _sdf_gpu.tex_far : _sdf_gpu.fallback_tex
	sdf_near_binding := sdl.GPUTextureSamplerBinding{texture = sdf_near_tex != nil ? sdf_near_tex : white_gpu, sampler = atlas_smp}
	sdf_far_binding  := sdl.GPUTextureSamplerBinding{texture = sdf_far_tex != nil ? sdf_far_tex : white_gpu, sampler = atlas_smp}

	default_lit_ubo := [3][4]f32{
		{0, 0, 0, 0},       // u_emission
		{0, 0.65, 1.0, 1.0}, // u_pbr: metallic=0, roughness=0.65, normal_scale=1, ao_strength=1
		{0, 0, 0, 0},       // u_flags
	}

	bound: ^sdl.GPUGraphicsPipeline
	batch_bound := false
	inst_bound := false
	bound_vbuf: ^sdl.GPUBuffer
	bound_ibuf: ^sdl.GPUBuffer
	bound_samplers: [MAX_FRAGMENT_SAMPLERS]sdl.GPUTextureSamplerBinding
	bound_num_samplers: u32
	last_shader_name: string
	last_shader_id: int
	last_shader_entry: _Shader_Entry
	has_last_shader := false
	last_tex: ^Texture
	last_tex_is_mesh := false
	last_req_samplers: u32
	last_extra_ptr: rawptr
	last_extra_len: int
	pushed_vp := i32(-1)
	pushed_light_vp := i32(-1)
	pushed_mesh := false
	pushed_mat: []u8
	pushed_mat_is_zero := false
	custom_vp_applied := false
	for &d in _pass.draws {
		if !d.flags.is_mesh && (!batch_ok || _pass.vbuf == nil) do continue
		if d.flags.is_mesh && (d.mesh.vbuf == nil || d.mesh.ibuf == nil || d.mesh_count == 0) do continue
		if d.instance_count > 0 && (!inst_ok || _pass.inst_buf == nil) do continue
		if pushed_light_vp != d.vp_index {
			if _pass.vps[d.vp_index].has_viewport {
				_apply_viewport_scissor(rp, _pass.vps[d.vp_index].viewport)
				custom_vp_applied = true
			} else if custom_vp_applied {
				_apply_viewport_scissor(rp, default_vp)
				custom_vp_applied = false
			}
			light.cam_pos.xyz = _pass.vps[d.vp_index].cam_pos
			light.cam_pos.w = eff_time
			sdl.PushGPUFragmentUniformData(_gfx.cmd, 0, &light, size_of(_Light_Uniform))
			pushed_light_vp = d.vp_index
		}
		eff_kind := d.flags.kind
		d_is_mesh := d.flags.is_mesh
		if !has_last_shader || d.shader != last_shader_name {
			last_shader_id, last_shader_entry = _lookup_shader_id(d.shader)
			last_shader_name = d.shader
			has_last_shader = true
		}
		pipeline := _shader_get_pipeline(last_shader_id, eff_kind)
		if pipeline == nil do continue
		if pipeline != bound {
			sdl.BindGPUGraphicsPipeline(rp, pipeline)
			bound = pipeline
			batch_bound = false // vertex buffer binding survives, but re-bind cheaply per pipeline switch
			inst_bound = false
			bound_num_samplers = 0
			last_tex = nil
			last_extra_ptr = nil
			last_extra_len = 0
			pushed_mat = nil
			pushed_mat_is_zero = false
		}
		tex := (d.texture != nil && d.texture.gpu != nil) ? d.texture : _gfx.white_tex
		req_samplers := min(last_shader_entry.samplers, MAX_FRAGMENT_SAMPLERS)

		extra_len := len(d.extra_tex)
		extra_ptr := extra_len > 0 ? rawptr(raw_data(d.extra_tex)) : nil
		if req_samplers == 0 {
			bound_num_samplers = 0
		} else if !(bound_num_samplers > 0 && tex == last_tex && d_is_mesh == last_tex_is_mesh && req_samplers == last_req_samplers && extra_len == last_extra_len && extra_ptr == last_extra_ptr) {
			bindings: [MAX_FRAGMENT_SAMPLERS]sdl.GPUTextureSamplerBinding
			default_smp := d_is_mesh ? mesh_default_smp : quad_default_smp
			tex_gpu := (tex != nil && tex.gpu != nil) ? tex.gpu : white_gpu
			bindings[0] = {texture = tex_gpu, sampler = _sampler_for_texture(tex, d_is_mesh)}
			for i in u32(1) ..< MAX_FRAGMENT_SAMPLERS {
				bindings[i] = {texture = white_gpu, sampler = default_smp}
			}
			for et, idx in d.extra_tex {
				slot := u32(idx + 1)
				if slot >= MAX_FRAGMENT_SAMPLERS do break
				// Single-cycle bitmask check protects engine global sampler slots 10..15.
				if ((_ENGINE_GLOBAL_SAMPLER_MASK & (u16(1) << slot)) != 0) && req_samplers > slot {
					continue
				}
				t := (et != nil && et.gpu != nil) ? et : _gfx.white_tex
				t_gpu := (t != nil && t.gpu != nil) ? t.gpu : white_gpu
				bindings[slot] = {texture = t_gpu, sampler = _sampler_for_texture(t, d_is_mesh)}
			}
			if req_samplers > PROBE_SAMPLER_SLOT {
				bindings[PROBE_SAMPLER_SLOT] = d_is_mesh ? probe_binding_mesh : probe_binding_quad
			}
			if req_samplers > SHADOW_SAMPLER_SLOT {
				bindings[SHADOW_SAMPLER_SLOT] = shadow_binding
			}
			if req_samplers > WORLD_SDF_NEAR_SLOT {
				bindings[WORLD_SDF_NEAR_SLOT] = sdf_near_binding
			}
			if req_samplers > WORLD_SDF_FAR_SLOT {
				bindings[WORLD_SDF_FAR_SLOT] = sdf_far_binding
			}
			num_bindings := min(req_samplers, MAX_FRAGMENT_SAMPLERS)
			samplers_changed := num_bindings != bound_num_samplers
			if !samplers_changed {
				for si in u32(0) ..< num_bindings {
					if bindings[si] != bound_samplers[si] {
						samplers_changed = true
						break
					}
				}
			}
			if samplers_changed && num_bindings > 0 {
				sdl.BindGPUFragmentSamplers(rp, 0, &bindings[0], num_bindings)
				for si in u32(0) ..< num_bindings {
					bound_samplers[si] = bindings[si]
				}
				bound_num_samplers = num_bindings
			} else if num_bindings == 0 {
				bound_num_samplers = 0
			}
			last_tex = tex
			last_tex_is_mesh = d_is_mesh
			last_req_samplers = req_samplers
			last_extra_ptr = extra_ptr
			last_extra_len = extra_len
		}

		req_ubos := last_shader_entry.ubos
		if len(d.material) > 0 {
			same_mat := !pushed_mat_is_zero && len(pushed_mat) == len(d.material) && (raw_data(pushed_mat) == raw_data(d.material) || slice.equal(pushed_mat, d.material))
			if !same_mat {
				// Shader property block (custom shaders' MaterialUBO / LitMaterialUBO, slot 1).
				sdl.PushGPUFragmentUniformData(_gfx.cmd, 1, raw_data(d.material), u32(len(d.material)))
				pushed_mat = d.material
				pushed_mat_is_zero = false
			}
		} else if req_ubos > 1 {
			if !pushed_mat_is_zero {
				if last_shader_name == "lit" {
					sdl.PushGPUFragmentUniformData(_gfx.cmd, 1, &default_lit_ubo, size_of(default_lit_ubo))
				} else {
					zero_mat_ubo: [256]u8
					sdl.PushGPUFragmentUniformData(_gfx.cmd, 1, &zero_mat_ubo[0], size_of(zero_mat_ubo))
				}
				pushed_mat = nil
				pushed_mat_is_zero = true
			}
		}

		if d_is_mesh {
			if d.instance_count > 0 {
				u := _Uniform{view_proj = _pass.vps[d.vp_index].vp, model = _MAT4_IDENTITY, tint = {f32(d.first_instance), 0, 0, 0}}
				sdl.PushGPUVertexUniformData(_gfx.cmd, 0, &u, size_of(_Uniform))
				if !inst_bound {
					ib := _pass.inst_buf
					sdl.BindGPUVertexStorageBuffers(rp, 0, &ib, 1)
					inst_bound = true
				}
			} else {
				u := _Uniform{view_proj = _pass.vps[d.vp_index].vp, model = d.model, tint = d.color}
				sdl.PushGPUVertexUniformData(_gfx.cmd, 0, &u, size_of(_Uniform))
			}
			pushed_vp = -1
			pushed_mesh = true

			if d.mesh.vbuf != bound_vbuf {
				vb := sdl.GPUBufferBinding{buffer = d.mesh.vbuf}
				sdl.BindGPUVertexBuffers(rp, 0, &vb, 1)
				bound_vbuf = d.mesh.vbuf
			}
			if d.mesh.ibuf != bound_ibuf {
				sdl.BindGPUIndexBuffer(rp, {buffer = d.mesh.ibuf}, ._32BIT)
				bound_ibuf = d.mesh.ibuf
			}
			inst_n := d.instance_count > 0 ? d.instance_count : u32(1)
			sdl.DrawGPUIndexedPrimitives(rp, d.mesh_count, inst_n, d.mesh_first, d.mesh.base_vertex, 0)
			batch_bound = false
		} else {
			if pushed_vp != d.vp_index || pushed_mesh {
				u := _Uniform{view_proj = _pass.vps[d.vp_index].vp, model = _MAT4_IDENTITY, tint = {1, 1, 1, 1}}
				sdl.PushGPUVertexUniformData(_gfx.cmd, 0, &u, size_of(_Uniform))
				pushed_vp = d.vp_index
				pushed_mesh = false
			}
			if !batch_bound {
				if bound_vbuf != _pass.vbuf {
					vb := sdl.GPUBufferBinding{buffer = _pass.vbuf}
					sdl.BindGPUVertexBuffers(rp, 0, &vb, 1)
					bound_vbuf = _pass.vbuf
				}
				batch_bound = true
			}
			sdl.DrawGPUPrimitives(rp, d.vertex_count, 1, d.first_vertex, 0)
		}
	}

	if _pass.target_depth != nil && _pass.post_fx.has_world_xform && !_probe_gpu.capture_active && len(_pass.vps) > 0 {
		if _pass.vps[0].has_viewport {
			_apply_viewport_scissor(rp, _pass.vps[0].viewport)
			custom_vp_applied = true
		} else if custom_vp_applied {
			_apply_viewport_scissor(rp, default_vp)
			custom_vp_applied = false
		}
		_gpu_particles_draw_in_pass(_gfx.cmd, rp, _pass.target_rt != nil, _pass.vps[0].vp, _pass.vps[0].cam_pos, _pass.post_fx.inv_view, light)
	}
	if !overlay_after_hdr && before_end != nil {
		if custom_vp_applied {
			_apply_viewport_scissor(rp, default_vp)
		}
		before_end(_gfx.cmd, rp)
	}
	sdl.EndGPURenderPass(rp)
	_gfx.in_gpu_render_pass = false

	if _pass.target_rt != nil && _pass.resolve_dst != nil {
		_post_fx_resolve(_gfx.cmd, _pass.target_rt, _pass.resolve_dst, _pass.resolve_w, _pass.resolve_h, _pass.post_fx, light)
	}
	// Post-PostFX LDR HUD UI Overlay Pass: draws ScreenSpaceOverlay / 3DTracked Game UI directly onto
	// the resolved LDR target with zero bloom, tonemap, RCAS oversharpening, double-gamma, or 3D depth clip!
	if len(_pass.ui_draws) > 0 && batch_ok && _pass.vbuf != nil {
		ui_dst := _pass.resolve_dst != nil ? _pass.resolve_dst : _pass.target_color
		if ui_dst != nil {
			ui_color := sdl.GPUColorTargetInfo{
				texture  = ui_dst,
				load_op  = .LOAD,
				store_op = .STORE,
			}
			if ui_rp := sdl.BeginGPURenderPass(_gfx.cmd, &ui_color, 1, nil); ui_rp != nil {
				_gfx.in_gpu_render_pass = true
				ui_vp := default_vp
				if vp_ov, has_vp := _pass.viewport.?; has_vp {
					ui_vp = vp_ov
				}
				_apply_viewport_scissor(ui_rp, ui_vp)
				vb_ui := sdl.GPUBufferBinding{buffer = _pass.vbuf}
				sdl.BindGPUVertexBuffers(ui_rp, 0, &vb_ui, 1)

				ui_bound: ^sdl.GPUGraphicsPipeline
				ui_vp_idx := i32(-1)
				ui_has_custom_sc := false
				ui_last_sc: [4]i32
				for &ud in _pass.ui_draws {
					if ud.vertex_count == 0 do continue
					sh_name := ud.shader != "" ? ud.shader : "ui_overlay"
					sh_id, sh_entry := _lookup_shader_id(sh_name)
					pipe := _shader_get_pipeline(sh_id, .Tris_UI_Overlay)
					if pipe == nil do continue
					if pipe != ui_bound {
						sdl.BindGPUGraphicsPipeline(ui_rp, pipe)
						ui_bound = pipe
					}
					if ud.flags.has_scissor {
						if !ui_has_custom_sc || ui_last_sc != ud.scissor_rect {
							sc := sdl.Rect{
								x = max(ud.scissor_rect[0], 0),
								y = max(ud.scissor_rect[1], 0),
								w = max(ud.scissor_rect[2], 0),
								h = max(ud.scissor_rect[3], 0),
							}
							sdl.SetGPUScissor(ui_rp, sc)
							ui_has_custom_sc = true
							ui_last_sc = ud.scissor_rect
						}
					} else if ui_has_custom_sc {
						_apply_viewport_scissor(ui_rp, ui_vp)
						ui_has_custom_sc = false
					}
					if ui_vp_idx != ud.vp_index && int(ud.vp_index) < len(_pass.vps) {
						u := _Uniform{view_proj = _pass.vps[ud.vp_index].vp, model = _MAT4_IDENTITY, tint = {1, 1, 1, 1}}
						sdl.PushGPUVertexUniformData(_gfx.cmd, 0, &u, size_of(_Uniform))
						ui_vp_idx = ud.vp_index
					}
					req_smp := max(sh_entry.samplers, u32(1))
					if req_smp > MAX_FRAGMENT_SAMPLERS do req_smp = MAX_FRAGMENT_SAMPLERS
					ui_smps: [MAX_FRAGMENT_SAMPLERS]sdl.GPUTextureSamplerBinding
					t0_gpu := (ud.texture != nil && ud.texture.gpu != nil) ? ud.texture.gpu : white_gpu
					t0_smp := _sampler_for_texture(ud.texture, false)
					ui_smps[0] = {texture = t0_gpu, sampler = t0_smp}
					for si := u32(1); si < req_smp; si += 1 {
						ex_t: ^Texture
						if int(si - 1) < len(ud.extra_tex) do ex_t = ud.extra_tex[si - 1]
						ui_smps[si] = {
							texture = (ex_t != nil && ex_t.gpu != nil) ? ex_t.gpu : white_gpu,
							sampler = _sampler_for_texture(ex_t, false),
						}
					}
					sdl.BindGPUFragmentSamplers(ui_rp, 0, &ui_smps[0], req_smp)
					if sh_entry.ubos >= 2 && len(ud.material) > 0 {
						sdl.PushGPUFragmentUniformData(_gfx.cmd, 1, raw_data(ud.material), u32(len(ud.material)))
					}
					sdl.DrawGPUPrimitives(ui_rp, ud.vertex_count, 1, ud.first_vertex, 0)
				}
				sdl.EndGPURenderPass(ui_rp)
				_gfx.in_gpu_render_pass = false
			}
		}
	}
	if overlay_after_hdr && before_end != nil && overlay_swap_tex != nil {
		ov_color := sdl.GPUColorTargetInfo{
			texture  = overlay_swap_tex,
			load_op  = .LOAD,
			store_op = .STORE,
		}
		if ov_rp := sdl.BeginGPURenderPass(_gfx.cmd, &ov_color, 1, nil); ov_rp != nil {
			_gfx.in_gpu_render_pass = true
			if vp, has_vp := _pass.viewport.?; has_vp {
				_apply_viewport_scissor(ov_rp, vp)
			}
			before_end(_gfx.cmd, ov_rp)
			sdl.EndGPURenderPass(ov_rp)
			_gfx.in_gpu_render_pass = false
		}
	}
	_pass_finish_reset()
}

// One copy pass uploading this pass's vertices. cycle=true keeps earlier
// encoded passes (and in-flight frames) reading their own allocation.
_upload_batch :: proc() -> bool {
	count := u32(len(_pass.vtx))
	if count == 0 do return true

	if count > _pass.vbuf_capacity {
		new_cap := max(u32(4096), _pass.vbuf_capacity)
		for new_cap < count do new_cap *= 2
		if _pass.vbuf != nil do _defer_release_gpu_buffer(_pass.vbuf)
		if _pass.transfer != nil do sdl.ReleaseGPUTransferBuffer(_gfx.device, _pass.transfer)
		_pass.vbuf = nil
		_pass.transfer = nil
		_pass.vbuf_capacity = 0
		size := new_cap * size_of(Vertex)
		vbuf := sdl.CreateGPUBuffer(_gfx.device, {usage = {.VERTEX}, size = size})
		transfer := sdl.CreateGPUTransferBuffer(_gfx.device, {usage = .UPLOAD, size = size})
		if vbuf == nil || transfer == nil {
			if vbuf != nil do sdl.ReleaseGPUBuffer(_gfx.device, vbuf)
			if transfer != nil do sdl.ReleaseGPUTransferBuffer(_gfx.device, transfer)
			return false
		}
		_pass.vbuf = vbuf
		_pass.transfer = transfer
		_pass.vbuf_capacity = new_cap
	}
	if _pass.vbuf == nil || _pass.transfer == nil do return false

	byte_count := int(count) * size_of(Vertex)
	mapped := sdl.MapGPUTransferBuffer(_gfx.device, _pass.transfer, true)
	if mapped == nil do return false
	runtime.mem_copy_non_overlapping(mapped, raw_data(_pass.vtx), byte_count)
	sdl.UnmapGPUTransferBuffer(_gfx.device, _pass.transfer)

	copy_pass := sdl.BeginGPUCopyPass(_gfx.cmd)
	if copy_pass == nil do return false
	sdl.UploadToGPUBuffer(copy_pass, {transfer_buffer = _pass.transfer},
		{buffer = _pass.vbuf, size = u32(byte_count)}, true)
	sdl.EndGPUCopyPass(copy_pass)
	return true
}

// Uploads per-frame GPU instancing transforms into a cycled vertex RO storage buffer.
// Zero cost when no instanced draws are queued this pass.
_upload_instances :: proc() -> bool {
	count := u32(len(_pass.instances))
	if count == 0 do return true

	if count > _pass.inst_capacity {
		new_cap := max(u32(256), _pass.inst_capacity)
		for new_cap < count do new_cap *= 2
		if _pass.inst_buf != nil do _defer_release_gpu_buffer(_pass.inst_buf)
		if _pass.inst_transfer != nil do sdl.ReleaseGPUTransferBuffer(_gfx.device, _pass.inst_transfer)
		_pass.inst_buf = nil
		_pass.inst_transfer = nil
		_pass.inst_capacity = 0
		size := new_cap * size_of(Mesh_Instance)
		ibuf := sdl.CreateGPUBuffer(_gfx.device, {usage = {.GRAPHICS_STORAGE_READ}, size = size})
		transfer := sdl.CreateGPUTransferBuffer(_gfx.device, {usage = .UPLOAD, size = size})
		if ibuf == nil || transfer == nil {
			if ibuf != nil do sdl.ReleaseGPUBuffer(_gfx.device, ibuf)
			if transfer != nil do sdl.ReleaseGPUTransferBuffer(_gfx.device, transfer)
			return false
		}
		_pass.inst_buf = ibuf
		_pass.inst_transfer = transfer
		_pass.inst_capacity = new_cap
	}
	if _pass.inst_buf == nil || _pass.inst_transfer == nil do return false

	byte_count := int(count) * size_of(Mesh_Instance)
	mapped := sdl.MapGPUTransferBuffer(_gfx.device, _pass.inst_transfer, true)
	if mapped == nil do return false
	runtime.mem_copy_non_overlapping(mapped, raw_data(_pass.instances), byte_count)
	sdl.UnmapGPUTransferBuffer(_gfx.device, _pass.inst_transfer)

	copy_pass := sdl.BeginGPUCopyPass(_gfx.cmd)
	if copy_pass == nil do return false
	sdl.UploadToGPUBuffer(copy_pass, {transfer_buffer = _pass.inst_transfer},
		{buffer = _pass.inst_buf, size = u32(byte_count)}, true)
	sdl.EndGPUCopyPass(copy_pass)
	return true
}

// Frame teardown: the swapchain image is only valid until submit.
_swapchain_frame_clear :: proc() {
	_swapchain_this_frame = {}
}

// Hands the frame's pending capture to frame_end, which submits with a fence.
_swapchain_take_pending :: proc() -> ^Texture_Download {
	d := _swapchain_pending_download
	_swapchain_pending_download = nil
	return d
}

@(private)
_swapchain_clear_pending_if :: proc(d: ^Texture_Download) {
	if d != nil && _swapchain_pending_download == d {
		_swapchain_pending_download = nil
	}
}
