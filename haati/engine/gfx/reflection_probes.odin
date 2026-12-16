// Dynamic Cubemap Reflection Probe & Diffuse GI GPU Atlas (`2048x2048` HDR).
// Layout per mip inside the single 2048x2048 RGBA16F atlas (`PROBE_RESIDENT_SLOTS = 64`, 24 cols x 16 rows):
//   - Slot layout: col_base = (slot % 4) * 6, row = slot / 4 (faces 0..5 = +X,-X,+Y,-Y,+Z,-Z)
//   - Mip 0 (64x64 crisp reflections):   origin (0,   0),    span 1536x1024
//   - Mip 1 (32x32 glossy prefilter):    origin (0,   1024), span 768x512
//   - Mip 2 (16x16 diffuse irradiance):   origin (768, 1024), span 384x256
package gfx

import "core:math"
import "core:math/linalg"
import sdl "vendor:sdl3"

PROBE_RESIDENT_SLOTS :: 64
PROBE_MAX_SLOTS      :: PROBE_RESIDENT_SLOTS
PROBE_UBO_MAX        :: 32
PROBE_ATLAS_SIZE     :: 2048
PROBE_SLOTS_PER_ROW  :: 4
PROBE_CAPTURE_SIZE   :: 128
PROBE_FACE_MIP0      :: 64
PROBE_FACE_MIP1      :: 32
PROBE_FACE_MIP2      :: 16
PROBE_SAMPLER_SLOT   :: 10
PROBE_BOX_PROJ_FLAG  :: f32(128.0)

// Matches GpuProbe in lighting_common.glsl (std140: three vec4s = 48 bytes).
Gpu_Probe :: struct {
	pos_radius:   [4]f32, // xyz = probe world pos, w = influence radius (<= 0 inactive)
	box_min_int:  [4]f32, // xyz = parallax AABB min, w = intensity
	box_max_slot: [4]f32, // xyz = parallax AABB max, w = slot (0..63) + (box_proj ? 128.0 : 0.0)
}

Probe_Uniform_Data :: struct {
	probe_info:        [4]f32, // x = active count (0..32), y = spec_intensity, z = diffuse_gi_intensity, w = enabled (>0.5)
	probe_sky_top:     [4]f32, // rgb = linear sky top color, w = 1.0 / 2048.0
	probe_sky_horizon: [4]f32, // rgb = linear sky horizon color, w = unused
	probes:            [PROBE_UBO_MAX]Gpu_Probe,
}

@(private = "file")
_Probe_Prefilter_UBO :: struct {
	params: [4]f32, // x = slot, y = src_mip (0 or 1), z = cone_spread, w = 1.0 / 1024.0
}

@(private = "file")
_Probe_Accum_UBO :: struct {
	params: [4]f32, // x = atlas_x_px, y = atlas_y_px, z = blend_alpha, w = 1.0 / 2048.0
}

@(private)
_probe_gpu: struct {
	atlas:               ^sdl.GPUTexture,
	face_color:          ^sdl.GPUTexture,
	face_albedo:         ^sdl.GPUTexture,
	face_depth:          ^sdl.GPUTexture,
	face_accum_scratch:  ^sdl.GPUTexture, // 64x64 temporal accumulation output
	prefilter_mip1:      ^sdl.GPUTexture, // 192x32 (6 faces side-by-side)
	prefilter_mip2:      ^sdl.GPUTexture, // 96x16  (6 faces side-by-side)
	accum_pipe:          ^sdl.GPUGraphicsPipeline,
	prefilter_pipe:      ^sdl.GPUGraphicsPipeline,
	atlas_cleared:       bool,
	capture_active:      bool,
	capture_use_shadows: bool,
	uniform_data:        Probe_Uniform_Data,
}

// 8-sample Halton (2, 3) sub-pixel jitter in [-0.5, +0.5] capture texels.
probe_halton_jitter :: proc(sample_idx: int) -> [2]f32 {
	_halton :: proc(idx, base: int) -> f32 {
		f := f32(1.0)
		r := f32(0.0)
		i := idx
		for i > 0 {
			f /= f32(base)
			r += f * f32(i % base)
			i /= base
		}
		return r
	}
	k := (sample_idx % 8) + 1
	return {_halton(k, 2) - 0.5, _halton(k, 3) - 0.5}
}

probe_set_capture_use_shadows :: proc(enabled: bool) {
	_probe_gpu.capture_use_shadows = enabled
}

// Returns the forward & up basis vectors for cubemap face 0..5 (+X, -X, +Y, -Y, +Z, -Z),
// matching `probe_atlas_uv` in lighting_common.glsl and probe_prefilter.frag.glsl.
probe_face_basis :: proc(face: int) -> (dir, up: [3]f32) {
	switch face {
	case 0: return { 1,  0,  0}, {0, 1,  0}
	case 1: return {-1,  0,  0}, {0, 1,  0}
	case 2: return { 0,  1,  0}, {0, 0,  1}
	case 3: return { 0, -1,  0}, {0, 0, -1}
	case 4: return { 0,  0,  1}, {0, 1,  0}
	case 5: return { 0,  0, -1}, {0, 1,  0}
	}
	return {1, 0, 0}, {0, 1, 0}
}

// Computes exact 90-degree cubemap face view, projection, and view_proj matrices (SDL_GPU Z in [0, 1]),
// with optional sub-pixel jitter in capture texels for temporal supersampling.
probe_face_vp :: proc(pos: [3]f32, face: int, near_clip: f32 = 0.15, far_clip: f32 = 80.0, jitter: [2]f32 = {}) -> (view, proj, vp: matrix[4, 4]f32) {
	dir, up := probe_face_basis(face)
	view = linalg.matrix4_look_at_f32(pos, pos + dir, up)
	proj = matrix4_perspective_z01(f32(math.PI * 0.5), 1.0, max(near_clip, 0.05), max(far_clip, max(near_clip, 0.05) + 1.0))
	if jitter != {} {
		// Odin matrices are [row, col]: perspective XY sub-pixel jitter lives in column 2 (rows 0, 1).
		proj[0, 2] += jitter.x * (2.0 / f32(PROBE_CAPTURE_SIZE))
		proj[1, 2] += jitter.y * (2.0 / f32(PROBE_CAPTURE_SIZE))
	}
	vp = proj * view
	return view, proj, vp
}

// Inverse of `probe_dir_to_face_uv`: maps face `0..5` and UV `[0..1]^2` (top-left origin) to a unit 3D direction.
probe_face_uv_to_dir :: proc(face: int, u, v: f32) -> [3]f32 {
	s := u * 2.0 - 1.0
	t := 1.0 - v * 2.0
	raw: [3]f32
	switch face {
	case 0: raw = { 1,  t,  s}
	case 1: raw = {-1,  t, -s}
	case 2: raw = { s,  1,  t}
	case 3: raw = { s, -1, -t}
	case 4: raw = {-s,  t,  1}
	case 5: raw = { s,  t, -1}
	case:   raw = { 1,  t,  s}
	}
	return linalg.normalize0(raw)
}

// Forward direction -> (face 0..5, top-left UV in [0..1]^2), matching GLSL `probe_atlas_uv`.
probe_dir_to_face_uv :: proc(dir: [3]f32) -> (face: int, u, v: f32) {
	ax := abs(dir.x)
	ay := abs(dir.y)
	az := abs(dir.z)
	if ax >= ay && ax >= az {
		inv := 1.0 / max(ax, f32(1e-6))
		if dir.x >= 0 {
			return 0, 0.5 + 0.5 * (dir.z * inv), 0.5 - 0.5 * (dir.y * inv)
		}
		return 1, 0.5 - 0.5 * (dir.z * inv), 0.5 - 0.5 * (dir.y * inv)
	}
	if ay >= az {
		inv := 1.0 / max(ay, f32(1e-6))
		if dir.y >= 0 {
			return 2, 0.5 + 0.5 * (dir.x * inv), 0.5 - 0.5 * (dir.z * inv)
		}
		return 3, 0.5 + 0.5 * (dir.x * inv), 0.5 + 0.5 * (dir.z * inv)
	}
	inv := 1.0 / max(az, f32(1e-6))
	if dir.z >= 0 {
		return 4, 0.5 - 0.5 * (dir.x * inv), 0.5 - 0.5 * (dir.y * inv)
	}
	return 5, 0.5 + 0.5 * (dir.x * inv), 0.5 - 0.5 * (dir.y * inv)
}

// Returns pixel origin (x, y) and side length (size) inside the 2048x2048 probe atlas.
probe_atlas_face_rect :: proc(slot, face, mip: int) -> (x, y, size: u32) {
	s := clamp(slot, 0, PROBE_RESIDENT_SLOTS - 1)
	f := clamp(face, 0, 5)
	m := clamp(mip, 0, 2)
	col := u32((s % PROBE_SLOTS_PER_ROW) * 6 + f)
	row := u32(s / PROBE_SLOTS_PER_ROW)
	switch m {
	case 0:
		size = PROBE_FACE_MIP0
		x = col * size
		y = row * size
	case 1:
		size = PROBE_FACE_MIP1
		x = col * size
		y = 1024 + row * size
	case 2:
		size = PROBE_FACE_MIP2
		x = 768 + col * size
		y = 1024 + row * size
	}
	return x, y, size
}

@(private)
_probe_gpu_ensure_init :: proc() -> bool {
	if _probe_gpu.atlas != nil && _probe_gpu.accum_pipe != nil do return true
	return _probe_gpu_init()
}

@(private)
_probe_gpu_init :: proc() -> bool {
	if _gfx.device == nil do return false

	_probe_gpu.atlas = sdl.CreateGPUTexture(_gfx.device, sdl.GPUTextureCreateInfo{
		type                 = .D2,
		format               = _gfx.hdr_format,
		usage                = {.COLOR_TARGET, .SAMPLER},
		width                = PROBE_ATLAS_SIZE,
		height               = PROBE_ATLAS_SIZE,
		layer_count_or_depth = 1,
		num_levels           = 1,
	})
	_probe_gpu.face_color = sdl.CreateGPUTexture(_gfx.device, sdl.GPUTextureCreateInfo{
		type                 = .D2,
		format               = _gfx.hdr_format,
		usage                = {.COLOR_TARGET, .SAMPLER},
		width                = PROBE_CAPTURE_SIZE,
		height               = PROBE_CAPTURE_SIZE,
		layer_count_or_depth = 1,
		num_levels           = 1,
	})
	_probe_gpu.face_albedo = sdl.CreateGPUTexture(_gfx.device, sdl.GPUTextureCreateInfo{
		type                 = .D2,
		format               = .R8G8B8A8_UNORM,
		usage                = {.COLOR_TARGET},
		width                = PROBE_CAPTURE_SIZE,
		height               = PROBE_CAPTURE_SIZE,
		layer_count_or_depth = 1,
		num_levels           = 1,
	})
	_probe_gpu.face_depth = sdl.CreateGPUTexture(_gfx.device, sdl.GPUTextureCreateInfo{
		type                 = .D2,
		format               = _depth_format(),
		usage                = {.DEPTH_STENCIL_TARGET},
		width                = PROBE_CAPTURE_SIZE,
		height               = PROBE_CAPTURE_SIZE,
		layer_count_or_depth = 1,
		num_levels           = 1,
	})
	_probe_gpu.face_accum_scratch = sdl.CreateGPUTexture(_gfx.device, sdl.GPUTextureCreateInfo{
		type                 = .D2,
		format               = _gfx.hdr_format,
		usage                = {.COLOR_TARGET, .SAMPLER},
		width                = PROBE_FACE_MIP0,
		height               = PROBE_FACE_MIP0,
		layer_count_or_depth = 1,
		num_levels           = 1,
	})
	_probe_gpu.prefilter_mip1 = sdl.CreateGPUTexture(_gfx.device, sdl.GPUTextureCreateInfo{
		type                 = .D2,
		format               = _gfx.hdr_format,
		usage                = {.COLOR_TARGET, .SAMPLER},
		width                = PROBE_FACE_MIP1 * 6,
		height               = PROBE_FACE_MIP1,
		layer_count_or_depth = 1,
		num_levels           = 1,
	})
	_probe_gpu.prefilter_mip2 = sdl.CreateGPUTexture(_gfx.device, sdl.GPUTextureCreateInfo{
		type                 = .D2,
		format               = _gfx.hdr_format,
		usage                = {.COLOR_TARGET, .SAMPLER},
		width                = PROBE_FACE_MIP2 * 6,
		height               = PROBE_FACE_MIP2,
		layer_count_or_depth = 1,
		num_levels           = 1,
	})

	vert := _create_shader(.VERTEX, 0, 0, _POSTFX_VERT_SPV, _POSTFX_VERT_MSL)
	if vert != nil {
		defer sdl.ReleaseGPUShader(_gfx.device, vert)
		_probe_gpu.accum_pipe     = _create_fullscreen_pipeline(vert, 2, 1, _PROBE_ACCUM_SPV, _PROBE_ACCUM_MSL, _gfx.hdr_format, false)
		_probe_gpu.prefilter_pipe = _create_fullscreen_pipeline(vert, 1, 1, _PROBE_PREFILTER_SPV, _PROBE_PREFILTER_MSL, _gfx.hdr_format, false)
	}

	if _probe_gpu.atlas == nil || _probe_gpu.face_color == nil || _probe_gpu.face_albedo == nil || _probe_gpu.face_depth == nil ||
	   _probe_gpu.face_accum_scratch == nil ||
	   _probe_gpu.prefilter_mip1 == nil || _probe_gpu.prefilter_mip2 == nil ||
	   _probe_gpu.accum_pipe == nil || _probe_gpu.prefilter_pipe == nil {
		_probe_gpu_shutdown()
		return false
	}
	return true
}

@(private)
_probe_gpu_shutdown :: proc() {
	if _gfx.device != nil {
		if _probe_gpu.prefilter_pipe     != nil do sdl.ReleaseGPUGraphicsPipeline(_gfx.device, _probe_gpu.prefilter_pipe)
		if _probe_gpu.accum_pipe         != nil do sdl.ReleaseGPUGraphicsPipeline(_gfx.device, _probe_gpu.accum_pipe)
		if _probe_gpu.prefilter_mip2     != nil do sdl.ReleaseGPUTexture(_gfx.device, _probe_gpu.prefilter_mip2)
		if _probe_gpu.prefilter_mip1     != nil do sdl.ReleaseGPUTexture(_gfx.device, _probe_gpu.prefilter_mip1)
		if _probe_gpu.face_accum_scratch != nil do sdl.ReleaseGPUTexture(_gfx.device, _probe_gpu.face_accum_scratch)
		if _probe_gpu.face_depth         != nil do sdl.ReleaseGPUTexture(_gfx.device, _probe_gpu.face_depth)
		if _probe_gpu.face_albedo        != nil do sdl.ReleaseGPUTexture(_gfx.device, _probe_gpu.face_albedo)
		if _probe_gpu.face_color         != nil do sdl.ReleaseGPUTexture(_gfx.device, _probe_gpu.face_color)
		if _probe_gpu.atlas              != nil do sdl.ReleaseGPUTexture(_gfx.device, _probe_gpu.atlas)
	}
	_probe_gpu = {}
}

set_reflection_probes :: proc(data: ^Probe_Uniform_Data) {
	if data == nil {
		_probe_gpu.uniform_data = {}
		return
	}
	_probe_gpu.uniform_data = data^
}

get_reflection_probes :: proc() -> Probe_Uniform_Data {
	return _probe_gpu.uniform_data
}

probe_invalidate_atlas :: proc() {
	_probe_gpu.atlas_cleared = false
}

pass_is_active :: proc() -> bool {
	return _pass.active
}

@(private)
_probe_ensure_atlas_cleared_raw :: proc(cmd: ^sdl.GPUCommandBuffer) {
	if _probe_gpu.atlas_cleared || cmd == nil || _probe_gpu.atlas == nil do return
	ct := sdl.GPUColorTargetInfo{
		texture     = _probe_gpu.atlas,
		clear_color = {0, 0, 0, 1},
		load_op     = .CLEAR,
		store_op    = .STORE,
	}
	rp := sdl.BeginGPURenderPass(cmd, &ct, 1, nil)
	if rp != nil {
		sdl.EndGPURenderPass(rp)
		_probe_gpu.atlas_cleared = true
	}
}

@(private)
_probe_ensure_atlas_cleared :: proc(cmd: ^sdl.GPUCommandBuffer) {
	if _pass.active do return
	_probe_ensure_atlas_cleared_raw(cmd)
}

// Opens an offscreen 64x64 linear HDR pass for capturing one cubemap face.
// Caller supplies already-linear RGB clear_color and ends with `pass_end()`.
pass_begin_probe_face :: proc(clear_color: [4]f32) -> bool {
	assert(!_pass.active, "gfx pass already active")
	if !_probe_gpu_ensure_init() do return false
	if _gfx.device == nil || _gfx.cmd == nil || _probe_gpu.face_color == nil || _probe_gpu.face_albedo == nil || _probe_gpu.face_depth == nil {
		return false
	}
	_probe_gpu.capture_active = true
	_pass.active = true
	_pass.target_rt = nil
	_pass.target_color = _probe_gpu.face_color
	_pass.target_albedo = _probe_gpu.face_albedo
	_pass.target_depth = _probe_gpu.face_depth
	_pass.resolve_dst = nil
	_pass.resolve_w = 0
	_pass.resolve_h = 0
	_pass.clear = clear_color
	return true
}

// Temporally accumulates & downsamples the 128x128 face capture into Mip 0 (64x64) of `slot`'s atlas region.
probe_commit_face :: proc(slot, face: int, blend_alpha: f32 = 1.0) {
	assert(!_pass.active, "probe_commit_face must run between passes")
	if !_probe_gpu_ensure_init() do return
	if _gfx.cmd == nil || _probe_gpu.atlas == nil || _probe_gpu.face_color == nil || _probe_gpu.face_accum_scratch == nil || _probe_gpu.accum_pipe == nil {
		return
	}
	if slot < 0 || slot >= PROBE_MAX_SLOTS || face < 0 || face >= 6 do return

	_probe_ensure_atlas_cleared(_gfx.cmd)

	dx, dy, sz := probe_atlas_face_rect(slot, face, 0)
	smp_src := _gfx.sampler_linear_no_aniso != nil ? _gfx.sampler_linear_no_aniso : (_gfx.sampler_linear != nil ? _gfx.sampler_linear : _gfx.sampler_nearest)
	if smp_src == nil do return

	ct := sdl.GPUColorTargetInfo{
		texture  = _probe_gpu.face_accum_scratch,
		load_op  = .DONT_CARE,
		store_op = .STORE,
	}
	if rp := sdl.BeginGPURenderPass(_gfx.cmd, &ct, 1, nil); rp != nil {
		sdl.BindGPUGraphicsPipeline(rp, _probe_gpu.accum_pipe)
		ubo := _Probe_Accum_UBO{
			params = {f32(dx), f32(dy), clamp(blend_alpha, f32(0.05), f32(1.0)), 1.0 / f32(PROBE_ATLAS_SIZE)},
		}
		sdl.PushGPUFragmentUniformData(_gfx.cmd, 0, &ubo, size_of(ubo))
		smps := [2]sdl.GPUTextureSamplerBinding{
			{texture = _probe_gpu.face_color, sampler = smp_src},
			{texture = _probe_gpu.atlas, sampler = smp_src},
		}
		sdl.BindGPUFragmentSamplers(rp, 0, &smps[0], 2)
		sdl.DrawGPUPrimitives(rp, 3, 1, 0, 0)
		sdl.EndGPURenderPass(rp)
	}

	cp := sdl.BeginGPUCopyPass(_gfx.cmd)
	if cp == nil do return
	sdl.CopyGPUTextureToTexture(
		cp,
		sdl.GPUTextureLocation{texture = _probe_gpu.face_accum_scratch},
		sdl.GPUTextureLocation{texture = _probe_gpu.atlas, x = dx, y = dy},
		sz, sz, 1, false,
	)
	sdl.EndGPUCopyPass(cp)
}

// Runs two cross-face seamless GPU prefilter passes for `slot`:
//   Mip 0 (64x64) -> Mip 1 (32x32 glossy specular) -> Mip 2 (16x16 diffuse irradiance).
probe_prefilter_slot :: proc(slot: int) {
	assert(!_pass.active, "probe_prefilter_slot must run between passes")
	if !_probe_gpu_ensure_init() do return
	if _gfx.cmd == nil || _probe_gpu.atlas == nil || _probe_gpu.prefilter_pipe == nil do return
	if _probe_gpu.prefilter_mip1 == nil || _probe_gpu.prefilter_mip2 == nil || _gfx.sampler_linear == nil do return
	if slot < 0 || slot >= PROBE_MAX_SLOTS do return

	// Pass 1: Mip 0 -> Mip 1 (192x32)
	ct1 := sdl.GPUColorTargetInfo{
		texture  = _probe_gpu.prefilter_mip1,
		load_op  = .DONT_CARE,
		store_op = .STORE,
	}
	if rp := sdl.BeginGPURenderPass(_gfx.cmd, &ct1, 1, nil); rp != nil {
		sdl.BindGPUGraphicsPipeline(rp, _probe_gpu.prefilter_pipe)
		ubo := _Probe_Prefilter_UBO{params = {f32(slot), 0.0, 0.35, 1.0 / f32(PROBE_ATLAS_SIZE)}}
		sdl.PushGPUFragmentUniformData(_gfx.cmd, 0, &ubo, size_of(ubo))
		smp := sdl.GPUTextureSamplerBinding{texture = _probe_gpu.atlas, sampler = _gfx.sampler_linear_no_aniso != nil ? _gfx.sampler_linear_no_aniso : _gfx.sampler_linear}
		sdl.BindGPUFragmentSamplers(rp, 0, &smp, 1)
		sdl.DrawGPUPrimitives(rp, 3, 1, 0, 0)
		sdl.EndGPURenderPass(rp)
	}

	m1x, m1y, m1sz := probe_atlas_face_rect(slot, 0, 1)
	if cp := sdl.BeginGPUCopyPass(_gfx.cmd); cp != nil {
		sdl.CopyGPUTextureToTexture(
			cp,
			sdl.GPUTextureLocation{texture = _probe_gpu.prefilter_mip1},
			sdl.GPUTextureLocation{texture = _probe_gpu.atlas, x = m1x, y = m1y},
			m1sz * 6, m1sz, 1, false,
		)
		sdl.EndGPUCopyPass(cp)
	}

	// Pass 2: Mip 1 -> Mip 2 (96x16)
	ct2 := sdl.GPUColorTargetInfo{
		texture  = _probe_gpu.prefilter_mip2,
		load_op  = .DONT_CARE,
		store_op = .STORE,
	}
	if rp := sdl.BeginGPURenderPass(_gfx.cmd, &ct2, 1, nil); rp != nil {
		sdl.BindGPUGraphicsPipeline(rp, _probe_gpu.prefilter_pipe)
		ubo := _Probe_Prefilter_UBO{params = {f32(slot), 1.0, 1.0, 1.0 / f32(PROBE_ATLAS_SIZE)}}
		sdl.PushGPUFragmentUniformData(_gfx.cmd, 0, &ubo, size_of(ubo))
		smp := sdl.GPUTextureSamplerBinding{texture = _probe_gpu.atlas, sampler = _gfx.sampler_linear_no_aniso != nil ? _gfx.sampler_linear_no_aniso : _gfx.sampler_linear}
		sdl.BindGPUFragmentSamplers(rp, 0, &smp, 1)
		sdl.DrawGPUPrimitives(rp, 3, 1, 0, 0)
		sdl.EndGPURenderPass(rp)
	}

	m2x, m2y, m2sz := probe_atlas_face_rect(slot, 0, 2)
	if cp := sdl.BeginGPUCopyPass(_gfx.cmd); cp != nil {
		sdl.CopyGPUTextureToTexture(
			cp,
			sdl.GPUTextureLocation{texture = _probe_gpu.prefilter_mip2},
			sdl.GPUTextureLocation{texture = _probe_gpu.atlas, x = m2x, y = m2y},
			m2sz * 6, m2sz, 1, false,
		)
		sdl.EndGPUCopyPass(cp)
	}
}
