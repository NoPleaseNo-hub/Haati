// 16-tile variable-resolution 4096x4096 shadow atlas:
//   Tiles 0..2  : Directional CSM (3 x 2048x2048 cascades = 4x texel density)
//   Tile  3     : Primary Spot light (1024x1024)
//   Tiles 4..9  : Point light 0 cubemap (6 x 512x512)
//   Tiles 10..15: Point light 1 cubemap (6 x 512x512)
package gfx

import "core:math"
import "core:math/linalg"
import "core:simd"
import "core:slice"
import sdl "vendor:sdl3"

SHADOW_ATLAS_SIZE      :: 4096
SHADOW_DIR_TILE_SIZE   :: 2048
SHADOW_TILE_SIZE       :: 1024
SHADOW_POINT_TILE_SIZE :: 512
SHADOW_CASCADE_SPLITS  :: [3]f32{10.0, 32.0, 120.0}

// Returns pixel origin (x, y) and square side length inside the 4096x4096 shadow atlas.
shadow_tile_rect :: proc(tile: int) -> (x, y, size: i32) {
	switch tile {
	case 0:
		return 0, 0, SHADOW_DIR_TILE_SIZE
	case 1:
		return 2048, 0, SHADOW_DIR_TILE_SIZE
	case 2:
		return 0, 2048, SHADOW_DIR_TILE_SIZE
	case 3:
		return 2048, 2048, SHADOW_TILE_SIZE
	case 4 ..= 15:
		idx := tile - 4
		if idx < 4 {
			return 3072 + i32(idx % 2) * SHADOW_POINT_TILE_SIZE,
			       2048 + i32(idx / 2) * SHADOW_POINT_TILE_SIZE,
			       SHADOW_POINT_TILE_SIZE
		}
		k := idx - 4
		return 2048 + i32(k % 4) * SHADOW_POINT_TILE_SIZE,
		       3072 + i32(k / 4) * SHADOW_POINT_TILE_SIZE,
		       SHADOW_POINT_TILE_SIZE
	}
	return 0, 0, SHADOW_POINT_TILE_SIZE
}

@(private)
_shadow: struct {
	atlas:                  ^sdl.GPUTexture,
	probe_dir_atlas:        ^sdl.GPUTexture,
	fallback_depth:         ^sdl.GPUTexture,
	sampler:                ^sdl.GPUSampler,
	pipeline:               ^sdl.GPUGraphicsPipeline,
	fallback_cleared:       bool,
	last_shadow_mats:       [16]matrix[4, 4]f32,
	last_cascade_splits:    [4]f32,
	last_shadow_atlas_info: [4]f32,
	last_point_shadow_info: [4]f32,
	probe_dir_mat:          matrix[4, 4]f32,
	probe_dir_radius:       f32,
	smooth_cam_fwd:         [3]f32,
	prev_cam_pos:           [3]f32,
	prev_spot_pos:          [3]f32,
	prev_point_pos:         [2][3]f32,
	spot_alpha:             f32,
	point_alpha:            [2]f32,
	has_prev_spot:          bool,
	has_prev_point:         [2]bool,
	has_slot_history:       bool,
	has_valid_atlas:        bool,
	has_valid_probe_dir:    bool,
	need_probe_dir_shadow:  bool,
}

SHADOW_SLOT_FADE_STEP :: f32(0.065) // ~15 frames (~0.25s @ 60Hz) smooth cross-fade on light-slot handoff

// Advances a shadow-atlas slot blend weight in (0..1], snapping to 1.0 on cold start / camera cuts
// and ramping smoothly from SHADOW_SLOT_FADE_STEP -> 1.0 when a newly promoted light claims a slot.
shadow_eval_slot_handoff_alpha :: #force_inline proc(was_resident, cam_jumped: bool, prev_alpha: f32) -> f32 {
	if cam_jumped do return 1.0
	if was_resident do return min(max(prev_alpha, SHADOW_SLOT_FADE_STEP) + SHADOW_SLOT_FADE_STEP, 1.0)
	return SHADOW_SLOT_FADE_STEP
}

shadow_set_probe_dir_needed :: proc(needed: bool) {
	_shadow.need_probe_dir_shadow = needed
}

shadow_probe_dir_radius :: proc() -> f32 {
	return _shadow.probe_dir_radius > 1.0 ? _shadow.probe_dir_radius : f32(48.0)
}

shadow_has_valid_atlas :: proc() -> bool {
	return _shadow.has_valid_atlas && _shadow.atlas != nil
}

shadow_invalidate_atlas :: proc() {
	_shadow.has_valid_atlas = false
	_shadow.has_valid_probe_dir = false
	_shadow.has_slot_history = false
}

@(private)
_shadow_probe_depth_format :: proc() -> sdl.GPUTextureFormat {
	for candidate in ([?]sdl.GPUTextureFormat{.D32_FLOAT, .D24_UNORM, .D16_UNORM}) {
		if sdl.GPUTextureSupportsFormat(_gfx.device, candidate, .D2, {.DEPTH_STENCIL_TARGET, .SAMPLER}) {
			return candidate
		}
	}
	return _depth_format()
}

@(private)
_shadow_init_fallback :: proc() -> bool {
	if _gfx.device == nil do return false
	if _shadow.sampler == nil {
		_shadow.sampler = sdl.CreateGPUSampler(_gfx.device, sdl.GPUSamplerCreateInfo{
			min_filter     = .LINEAR,
			mag_filter     = .LINEAR,
			mipmap_mode    = .NEAREST,
			address_mode_u = .CLAMP_TO_EDGE,
			address_mode_v = .CLAMP_TO_EDGE,
			address_mode_w = .CLAMP_TO_EDGE,
			compare_op     = .LESS_OR_EQUAL,
			enable_compare = true,
		})
	}
	if _shadow.fallback_depth == nil {
		fmt := _shadow_probe_depth_format()
		_shadow.fallback_depth = sdl.CreateGPUTexture(_gfx.device, sdl.GPUTextureCreateInfo{
			type                 = .D2,
			format               = fmt,
			usage                = {.DEPTH_STENCIL_TARGET, .SAMPLER},
			width                = 1,
			height               = 1,
			layer_count_or_depth = 1,
			num_levels           = 1,
		})
	}
	return _shadow.sampler != nil && _shadow.fallback_depth != nil
}

@(private)
_shadow_ensure_fallback_cleared :: proc(cmd: ^sdl.GPUCommandBuffer) {
	if _shadow.fallback_cleared || _pass.active || cmd == nil || _shadow.fallback_depth == nil do return
	_shadow.fallback_cleared = true
	ds := sdl.GPUDepthStencilTargetInfo{
		texture          = _shadow.fallback_depth,
		clear_depth      = 1.0,
		load_op          = .CLEAR,
		store_op         = .STORE,
		stencil_load_op  = .DONT_CARE,
		stencil_store_op = .DONT_CARE,
	}
	if rp := sdl.BeginGPURenderPass(cmd, nil, 0, &ds); rp != nil {
		sdl.EndGPURenderPass(rp)
	}
}

@(private)
_shadow_ensure_init :: proc() -> bool {
	if _shadow.pipeline != nil && _shadow.atlas != nil && _shadow.probe_dir_atlas != nil do return true
	return _shadow_init()
}

@(private)
_shadow_init :: proc() -> bool {
	if _gfx.device == nil do return false
	if !_shadow_init_fallback() do return false
	fmt := _shadow_probe_depth_format()
	_shadow.atlas = sdl.CreateGPUTexture(_gfx.device, sdl.GPUTextureCreateInfo{
		type                 = .D2,
		format               = fmt,
		usage                = {.DEPTH_STENCIL_TARGET, .SAMPLER},
		width                = SHADOW_ATLAS_SIZE,
		height               = SHADOW_ATLAS_SIZE,
		layer_count_or_depth = 1,
		num_levels           = 1,
	})
	if _shadow.atlas == nil do return false

	_shadow.probe_dir_atlas = sdl.CreateGPUTexture(_gfx.device, sdl.GPUTextureCreateInfo{
		type                 = .D2,
		format               = fmt,
		usage                = {.DEPTH_STENCIL_TARGET, .SAMPLER},
		width                = SHADOW_DIR_TILE_SIZE,
		height               = SHADOW_DIR_TILE_SIZE,
		layer_count_or_depth = 1,
		num_levels           = 1,
	})

	vert := _create_shader(.VERTEX, 0, 1, _WORLD_VERT_SPV, _WORLD_VERT_MSL)
	frag := _create_shader(.FRAGMENT, 0, 0, _DEPTH_FRAG_SPV, _DEPTH_FRAG_MSL)
	if vert == nil || frag == nil {
		if vert != nil do sdl.ReleaseGPUShader(_gfx.device, vert)
		if frag != nil do sdl.ReleaseGPUShader(_gfx.device, frag)
		_shadow_shutdown()
		return false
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

	_shadow.pipeline = sdl.CreateGPUGraphicsPipeline(_gfx.device, sdl.GPUGraphicsPipelineCreateInfo{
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
			depth_bias_constant_factor = 0.35,
			depth_bias_slope_factor    = 1.15,
			enable_depth_bias          = true,
			enable_depth_clip          = true,
		},
		depth_stencil_state = {
			compare_op         = .LESS_OR_EQUAL,
			enable_depth_test  = true,
			enable_depth_write = true,
		},
		target_info = {
			num_color_targets        = 0,
			depth_stencil_format     = fmt,
			has_depth_stencil_target = true,
		},
	})
	if _shadow.pipeline == nil {
		_shadow_shutdown()
		return false
	}
	return true
}

@(private)
_shadow_shutdown :: proc() {
	if _gfx.device != nil {
		if _shadow.pipeline != nil do sdl.ReleaseGPUGraphicsPipeline(_gfx.device, _shadow.pipeline)
		if _shadow.sampler != nil do sdl.ReleaseGPUSampler(_gfx.device, _shadow.sampler)
		if _shadow.fallback_depth != nil do sdl.ReleaseGPUTexture(_gfx.device, _shadow.fallback_depth)
		if _shadow.probe_dir_atlas != nil do sdl.ReleaseGPUTexture(_gfx.device, _shadow.probe_dir_atlas)
		if _shadow.atlas != nil do sdl.ReleaseGPUTexture(_gfx.device, _shadow.atlas)
	}
	_shadow = {}
}

// Computes a single world-anchored texel-snapped orthographic matrix covering a probe GI volume.
shadow_compute_world_anchored_dir :: proc(light_dir, world_center: [3]f32, radius: f32) -> matrix[4, 4]f32 {
	dir := linalg.normalize0(light_dir)
	if linalg.length2(dir) < 1e-8 do dir = {0, -1, 0}
	up_ref := [3]f32{0, 1, 0}
	if abs(linalg.dot(dir, up_ref)) > 0.99 do up_ref = {0, 0, 1}
	fwd := -dir
	right := linalg.normalize0(linalg.cross(up_ref, fwd))
	cam_up := linalg.cross(fwd, right)
	r := max(radius, 8.0)
	texel_world := (2.0 * r) / f32(SHADOW_DIR_TILE_SIZE)
	sx := math.floor(linalg.dot(world_center, right) / texel_world) * texel_world
	sy := math.floor(linalg.dot(world_center, cam_up) / texel_world) * texel_world
	sz := linalg.dot(world_center, fwd)
	center := right * sx + cam_up * sy + fwd * sz
	depth_range := max(r * 2.5, 110.0)
	eye := center + fwd * depth_range
	view := linalg.matrix4_look_at_f32(eye, center, cam_up)
	proj := matrix4_ortho_z01(-r, r, -r, r, 0.1, depth_range * 2.0)
	return proj * view
}

// Computes 3 world-texel-snapped orthographic shadow view-projection matrices
// (SDL_GPU Z in [0, 1]) shifted forward along `cam_forward` so high-res near
// cascades cover what the camera looks at instead of wasting half behind it.
shadow_compute_directional_csm :: proc(light_dir, cam_pos: [3]f32, cam_forward: [3]f32 = {}, splits := SHADOW_CASCADE_SPLITS) -> (mats: [3]matrix[4, 4]f32) {
	dir := linalg.normalize0(light_dir)
	if linalg.length2(dir) < 1e-8 {
		dir = {0, -1, 0}
	}
	up_ref := [3]f32{0, 1, 0}
	if abs(linalg.dot(dir, up_ref)) > 0.99 {
		up_ref = {0, 0, 1}
	}
	// Right-handed basis: viewer looks along `dir` (so view +Z points along `-dir`).
	fwd := -dir
	right := linalg.normalize0(linalg.cross(up_ref, fwd))
	cam_up := linalg.cross(fwd, right)

	has_cfwd := linalg.length2(cam_forward) > 1e-6
	cfwd := has_cfwd ? linalg.normalize0(cam_forward) : [3]f32{}

	for i in 0 ..< 3 {
		radius := max(splits[i], 1.0)
		focus_pos := has_cfwd ? (cam_pos + cfwd * (radius * 0.42)) : cam_pos
		cam_lx := linalg.dot(focus_pos, right)
		cam_ly := linalg.dot(focus_pos, cam_up)
		cam_lz := linalg.dot(focus_pos, fwd)

		texel_world := (2.0 * radius) / f32(SHADOW_DIR_TILE_SIZE)
		snapped_x := math.floor(cam_lx / texel_world) * texel_world
		snapped_y := math.floor(cam_ly / texel_world) * texel_world
		snapped_z := math.floor(cam_lz / texel_world) * texel_world
		center := right * snapped_x + cam_up * snapped_y + fwd * snapped_z

		depth_range := max(radius * 2.5, 90.0)
		eye := center + fwd * depth_range
		view := linalg.matrix4_look_at_f32(eye, center, cam_up)
		proj := matrix4_ortho_z01(-radius, radius, -radius, radius, 0.1, depth_range * 2.0)
		mats[i] = proj * view
	}
	return mats
}

// Computes a perspective shadow view-projection matrix (SDL_GPU Z in [0, 1])
// covering a spot light's outer cone up to `range`.
shadow_compute_spot_matrix :: proc(pos, dir: [3]f32, outer_cos, range: f32) -> matrix[4, 4]f32 {
	d := linalg.normalize0(dir)
	if linalg.length2(d) < 1e-8 {
		d = {0, -1, 0}
	}
	half_angle := math.acos(clamp(outer_cos, 0.01, 0.9999))
	fov := clamp(half_angle * 2.0, 0.1, math.PI * 0.95)
	up := [3]f32{0, 1, 0}
	if abs(linalg.dot(d, up)) > 0.99 {
		up = {0, 0, 1}
	}
	r := max(range, 1.0)
	near_clip := clamp(r * 0.012, 0.18, 0.60)
	view := linalg.matrix4_look_at_f32(pos, pos + d, up)
	proj := matrix4_perspective_z01(fov, 1.0, near_clip, max(r, near_clip + 0.5))
	return proj * view
}

// Selects cubemap face index 0..5 (+X, -X, +Y, -Y, +Z, -Z) for `offset = world_pos - light_pos`.
shadow_select_point_face :: proc(offset: [3]f32) -> int {
	ax := abs(offset.x)
	ay := abs(offset.y)
	az := abs(offset.z)
	if ax >= ay && ax >= az {
		return offset.x >= 0 ? 0 : 1
	}
	if ay >= az {
		return offset.y >= 0 ? 2 : 3
	}
	return offset.z >= 0 ? 4 : 5
}

// Computes perspective shadow view-projection matrix (SDL_GPU Z in [0, 1])
// for cubemap face 0..5 of a point light with a 92-degree FOV guard band.
shadow_point_face_vp :: proc(light_pos: [3]f32, face: int, range: f32) -> matrix[4, 4]f32 {
	dir, up: [3]f32
	switch face {
	case 0:
		dir = {1, 0, 0}
		up = {0, 1, 0}
	case 1:
		dir = {-1, 0, 0}
		up = {0, 1, 0}
	case 2:
		dir = {0, 1, 0}
		up = {0, 0, -1}
	case 3:
		dir = {0, -1, 0}
		up = {0, 0, 1}
	case 4:
		dir = {0, 0, 1}
		up = {0, 1, 0}
	case 5:
		dir = {0, 0, -1}
		up = {0, 1, 0}
	case:
		dir = {1, 0, 0}
		up = {0, 1, 0}
	}
	fov := f32(92.0 * math.RAD_PER_DEG)
	r := max(range, 1.0)
	near_clip := clamp(r * 0.010, 0.12, 0.50)
	view := linalg.matrix4_look_at_f32(light_pos, light_pos + dir, up)
	proj := matrix4_perspective_z01(fov, 1.0, near_clip, max(r, near_clip + 0.5))
	return proj * view
}

// Gribb-Hartmann normalized frustum plane extraction (nx, ny, nz, d): L, R, B, T, Near, Far (z01).
frustum_extract_planes :: proc(vp: matrix[4, 4]f32) -> (planes: [6][4]f32, valid: bool) {
	r0 := [4]f32{vp[0, 0], vp[0, 1], vp[0, 2], vp[0, 3]}
	r1 := [4]f32{vp[1, 0], vp[1, 1], vp[1, 2], vp[1, 3]}
	r2 := [4]f32{vp[2, 0], vp[2, 1], vp[2, 2], vp[2, 3]}
	r3 := [4]f32{vp[3, 0], vp[3, 1], vp[3, 2], vp[3, 3]}

	raw_planes := [6][4]f32{
		r3 + r0, // Left
		r3 - r0, // Right
		r3 + r1, // Bottom
		r3 - r1, // Top
		r2,      // Near (z01: 0 <= z_clip <= w_clip)
		r3 - r2, // Far
	}
	for i in 0 ..< 6 {
		p := raw_planes[i]
		n_len := math.sqrt(p.x * p.x + p.y * p.y + p.z * p.z)
		if n_len < 1e-6 do return {}, false
		planes[i] = p / n_len
	}
	return planes, true
}

// Tests whether a world-space sphere intersects or lies inside the frustum.
// Set skip_near=true for directional shadow cascades so upstream casters behind the near plane still cast shadows.
frustum_sphere_visible :: #force_inline proc(planes: [6][4]f32, has_frustum: bool, center: [3]f32, radius: f32, skip_near: bool = false) -> bool {
	if !has_frustum do return true
	// Evaluate L, R, B, T side planes simultaneously in 4-wide SIMD.
	p0, p1, p2, p3 := planes[0], planes[1], planes[2], planes[3]
	px4 := #simd[4]f32{p0.x, p1.x, p2.x, p3.x}
	py4 := #simd[4]f32{p0.y, p1.y, p2.y, p3.y}
	pz4 := #simd[4]f32{p0.z, p1.z, p2.z, p3.z}
	pw4 := #simd[4]f32{p0.w, p1.w, p2.w, p3.w}
	cx4 := #simd[4]f32{center.x, center.x, center.x, center.x}
	cy4 := #simd[4]f32{center.y, center.y, center.y, center.y}
	cz4 := #simd[4]f32{center.z, center.z, center.z, center.z}
	nr4 := #simd[4]f32{-radius, -radius, -radius, -radius}
	dist4 := px4 * cx4 + py4 * cy4 + pz4 * cz4 + pw4
	if simd.reduce_or(simd.lanes_lt(dist4, nr4)) != 0 {
		return false
	}
	if !skip_near {
		pn := planes[4]
		if pn.x * center.x + pn.y * center.y + pn.z * center.z + pn.w < -radius do return false
	}
	pf := planes[5]
	if pf.x * center.x + pf.y * center.y + pf.z * center.z + pf.w < -radius do return false
	return true
}

@(private = "file")
_shadow_sort_src: []_Draw

@(private = "file")
_is_shadow_caster_kind :: #force_inline proc(k: _Pipeline_Kind) -> bool {
	return k == .Tris || k == .Tris_Depth || k == .Tris_Depth_Front || k == .Tris_Depth_TwoSided
}

// O(1) 4-wide SIMD swept-capsule vs camera frustum test (~6 CPU cycles, zero raycasts):
// Tests whether either the caster sphere `(center, radius)` OR any point along its cast shadow ray
// `[center, center + light_dir * throw_len]` intersects the camera view frustum.
// If BOTH endpoints lie strictly outside ANY single camera frustum half-space, neither the object
// nor its shadow can appear on screen!
@(private = "file")
_swept_shadow_hits_cam_frustum :: #force_inline proc(
	cam_planes: [6][4]f32,
	center:     [3]f32,
	radius:     f32,
	light_dir:  [3]f32,
) -> bool {
	// Generous throw + 1.25m frustum guard band so long low-angle off-screen shadows are already
	// resident in the cascade before the camera turns onto them (zero off-screen pop).
	throw_len := clamp(radius * 45.0 + 38.0, 42.0, 135.0)
	end_pt := center + light_dir * throw_len
	eff_r := radius + 1.25

	p0, p1, p2, p3 := cam_planes[0], cam_planes[1], cam_planes[2], cam_planes[3]
	px4 := #simd[4]f32{p0.x, p1.x, p2.x, p3.x}
	py4 := #simd[4]f32{p0.y, p1.y, p2.y, p3.y}
	pz4 := #simd[4]f32{p0.z, p1.z, p2.z, p3.z}
	pw4 := #simd[4]f32{p0.w, p1.w, p2.w, p3.w}

	d0 := px4 * #simd[4]f32{center.x, center.x, center.x, center.x} +
	      py4 * #simd[4]f32{center.y, center.y, center.y, center.y} +
	      pz4 * #simd[4]f32{center.z, center.z, center.z, center.z} + pw4
	d1 := px4 * #simd[4]f32{end_pt.x, end_pt.x, end_pt.x, end_pt.x} +
	      py4 * #simd[4]f32{end_pt.y, end_pt.y, end_pt.y, end_pt.y} +
	      pz4 * #simd[4]f32{end_pt.z, end_pt.z, end_pt.z, end_pt.z} + pw4
	nr4 := #simd[4]f32{-eff_r, -eff_r, -eff_r, -eff_r}
	if simd.reduce_or(simd.lanes_lt(simd.max(d0, d1), nr4)) != 0 {
		return false
	}

	pn := cam_planes[4]
	dn0 := pn.x * center.x + pn.y * center.y + pn.z * center.z + pn.w
	dn1 := pn.x * end_pt.x + pn.y * end_pt.y + pn.z * end_pt.z + pn.w
	if max(dn0, dn1) < -eff_r do return false

	pf := cam_planes[5]
	df0 := pf.x * center.x + pf.y * center.y + pf.z * center.z + pf.w
	df1 := pf.x * end_pt.x + pf.y * end_pt.y + pf.z * end_pt.z + pf.w
	if max(df0, df1) < -eff_r do return false

	return true
}

@(private = "file")
_render_shadow_tile :: proc(
	rp:              ^sdl.GPURenderPass,
	tile:            int,
	vp:              matrix[4, 4]f32,
	draw_list:       []_Draw,
	casters:         []int,
	is_ortho:        bool = false,
	light_pos:       [3]f32 = {},
	light_range:     f32 = 0,
	min_caster_r:    f32 = 0,
	has_cam_frustum: bool = false,
	cam_planes:      [6][4]f32 = {},
	dir_light_vec:   [3]f32 = {},
) {
	rx, ry, rsz := shadow_tile_rect(tile)
	_render_shadow_tile_rect(rp, rx, ry, rsz, vp, draw_list, casters, is_ortho, light_pos, light_range, min_caster_r, has_cam_frustum, cam_planes, dir_light_vec)
}

@(private = "file")
_render_shadow_tile_rect :: proc(
	rp:              ^sdl.GPURenderPass,
	rx, ry, rsz:     i32,
	vp:              matrix[4, 4]f32,
	draw_list:       []_Draw,
	casters:         []int,
	is_ortho:        bool = false,
	light_pos:       [3]f32 = {},
	light_range:     f32 = 0,
	min_caster_r:    f32 = 0,
	has_cam_frustum: bool = false,
	cam_planes:      [6][4]f32 = {},
	dir_light_vec:   [3]f32 = {},
) {
	sdl.SetGPUViewport(rp, sdl.GPUViewport{
		x         = f32(rx),
		y         = f32(ry),
		w         = f32(rsz),
		h         = f32(rsz),
		min_depth = 0.0,
		max_depth = 1.0,
	})
	planes, has_frustum := frustum_extract_planes(vp)
	bound_vb: ^sdl.GPUBuffer
	bound_ib: ^sdl.GPUBuffer
	for idx in casters {
		d := &draw_list[idx]
		if d.bounds_radius > 0 {
			if d.bounds_radius < min_caster_r {
				continue
			}
			if light_range > 0 {
				delta := d.bounds_center - light_pos
				d2 := linalg.dot(delta, delta)
				max_d := light_range + d.bounds_radius
				if d2 > max_d * max_d do continue
				// Skip only microscopic sub-pixel dust far from point/spot lights (< ~0.4 deg subtended angle)
				if d2 > 9.0 && d.bounds_radius * d.bounds_radius < d2 * (0.006 * 0.006) {
					continue
				}
			}
			if has_cam_frustum && !_swept_shadow_hits_cam_frustum(cam_planes, d.bounds_center, d.bounds_radius, dir_light_vec) {
				continue
			}
			if has_frustum && !frustum_sphere_visible(planes, true, d.bounds_center, d.bounds_radius, skip_near = is_ortho) {
				continue
			}
		}
		if d.mesh.vbuf != bound_vb {
			vb := sdl.GPUBufferBinding{buffer = d.mesh.vbuf}
			sdl.BindGPUVertexBuffers(rp, 0, &vb, 1)
			bound_vb = d.mesh.vbuf
		}
		if d.mesh.ibuf != bound_ib {
			ib := sdl.GPUBufferBinding{buffer = d.mesh.ibuf}
			sdl.BindGPUIndexBuffer(rp, ib, ._32BIT)
			bound_ib = d.mesh.ibuf
		}
		u := _Uniform{view_proj = vp, model = d.model, tint = {1, 1, 1, 1}}
		sdl.PushGPUVertexUniformData(_gfx.cmd, 0, &u, size_of(_Uniform))
		sdl.DrawGPUIndexedPrimitives(rp, d.mesh_count, 1, d.mesh_first, 0, 0)
	}
}

// Populates shadow matrices on the current pass's light uniform and renders the
// 4096x4096 16-tile variable-resolution depth atlas (tiles 0..2 dir 2048px CSM,
// 3 spot 1024px, 4..9 point0 512px, 10..15 point1 512px).
shadow_render_pass :: proc(cam_pos: [3]f32, cam_forward: [3]f32 = {}) {
	if !_pass.active || _gfx.cmd == nil do return
	if !_shadow_ensure_init() do return
	if _shadow.atlas == nil || _shadow.pipeline == nil do return

	light := _pass.light.? or_else _LIGHT_DEFAULT
	count := min(int(light.ambient_count.y), MAX_LIGHTS)

	dir_idx := -1
	spot_idx := -1
	spot_score := f32(1e30)
	point0_idx := -1
	point1_idx := -1
	point0_d2 := f32(1e30)
	point1_d2 := f32(1e30)
	for i in 0 ..< count {
		gl := light.lights[i]
		if gl.params.y >= -1.5 do continue
		if gl.pos_type.w < 0.5 {
			if dir_idx < 0 do dir_idx = i
		} else if gl.pos_type.w > 1.5 {
			delta := gl.pos_type.xyz - cam_pos
			sc := linalg.dot(delta, delta)
			if _shadow.has_slot_history && _shadow.has_prev_spot && linalg.length2(gl.pos_type.xyz - _shadow.prev_spot_pos) < 0.64 {
				sc *= 0.76 // Schmitt-trigger hysteresis prevents slot ping-pong
			}
			if sc < spot_score {
				spot_score = sc
				spot_idx = i
			}
		} else {
			delta := gl.pos_type.xyz - cam_pos
			d2 := linalg.dot(delta, delta)
			if _shadow.has_slot_history {
				if (_shadow.has_prev_point[0] && linalg.length2(gl.pos_type.xyz - _shadow.prev_point_pos[0]) < 0.64) ||
				   (_shadow.has_prev_point[1] && linalg.length2(gl.pos_type.xyz - _shadow.prev_point_pos[1]) < 0.64) {
					d2 *= 0.76
				}
			}
			if d2 < point0_d2 {
				point1_idx = point0_idx
				point1_d2 = point0_d2
				point0_idx = i
				point0_d2 = d2
			} else if d2 < point1_d2 {
				point1_idx = i
				point1_d2 = d2
			}
		}
	}

	if dir_idx < 0 && spot_idx < 0 && point0_idx < 0 {
		light.shadow_atlas_info = {}
		light.cascade_splits.w = -1.0
		light.point_shadow_info = {-1.0, -1.0, 0.0, 0.0}
		_shadow.last_shadow_mats       = light.shadow_mats
		_shadow.last_cascade_splits    = light.cascade_splits
		_shadow.last_shadow_atlas_info = light.shadow_atlas_info
		_shadow.last_point_shadow_info = light.point_shadow_info
		_shadow.has_prev_spot          = false
		_shadow.has_prev_point         = {}
		_shadow.spot_alpha             = 0.0
		_shadow.point_alpha            = {}
		_shadow.has_valid_atlas        = true
		_pass.light = light
		return
	}

	cam_jump := !_shadow.has_slot_history || linalg.length2(cam_pos - _shadow.prev_cam_pos) > 36.0
	eff_cam_fwd := cam_forward
	if linalg.length2(cam_forward) > 1e-6 {
		nfwd := linalg.normalize0(cam_forward)
		if cam_jump || linalg.length2(_shadow.smooth_cam_fwd) < 1e-6 {
			_shadow.smooth_cam_fwd = nfwd
		} else {
			_shadow.smooth_cam_fwd = linalg.normalize0(linalg.lerp(_shadow.smooth_cam_fwd, nfwd, f32(0.22)))
		}
		eff_cam_fwd = _shadow.smooth_cam_fwd
	}

	spot_alpha := f32(0.0)
	if spot_idx >= 0 {
		spos := light.lights[spot_idx].pos_type.xyz
		was_res := _shadow.has_prev_spot && linalg.length2(spos - _shadow.prev_spot_pos) < 0.81
		spot_alpha = shadow_eval_slot_handoff_alpha(was_res, cam_jump, _shadow.spot_alpha)
		_shadow.prev_spot_pos = spos
		_shadow.spot_alpha    = spot_alpha
		_shadow.has_prev_spot = true
	} else {
		_shadow.has_prev_spot = false
		_shadow.spot_alpha    = 0.0
	}

	old_p_pos := _shadow.prev_point_pos
	old_p_has := _shadow.has_prev_point
	old_p_alp := _shadow.point_alpha
	p_sel := [2]int{point0_idx, point1_idx}
	for sk in 0 ..< 2 {
		pidx := p_sel[sk]
		if pidx >= 0 {
			ppos := light.lights[pidx].pos_type.xyz
			was_res := false
			prev_a  := f32(0.0)
			if old_p_has[0] && linalg.length2(ppos - old_p_pos[0]) < 0.81 {
				was_res = true
				prev_a  = old_p_alp[0]
			} else if old_p_has[1] && linalg.length2(ppos - old_p_pos[1]) < 0.81 {
				was_res = true
				prev_a  = old_p_alp[1]
			}
			alp := shadow_eval_slot_handoff_alpha(was_res, cam_jump, prev_a)
			_shadow.prev_point_pos[sk] = ppos
			_shadow.point_alpha[sk]    = alp
			_shadow.has_prev_point[sk] = true
		} else {
			_shadow.has_prev_point[sk] = false
			_shadow.point_alpha[sk]    = 0.0
		}
	}
	_shadow.prev_cam_pos = cam_pos
	_shadow.has_slot_history = true

	_flush_pending_mesh_uploads(_gfx.cmd)
	_flush_pending_deform(_gfx.cmd)
	_flush_pending_skinning(_gfx.cmd)

	if dir_idx >= 0 {
		gl := light.lights[dir_idx]
		csm_mats := shadow_compute_directional_csm(gl.dir_range.xyz, cam_pos, eff_cam_fwd)
		light.shadow_mats[0] = csm_mats[0]
		light.shadow_mats[1] = csm_mats[1]
		light.shadow_mats[2] = csm_mats[2]
	}

	if spot_idx >= 0 {
		gl := light.lights[spot_idx]
		light.shadow_mats[3] = shadow_compute_spot_matrix(gl.pos_type.xyz, gl.dir_range.xyz, gl.color_outer.w, gl.dir_range.w)
	}

	if point0_idx >= 0 {
		gl := light.lights[point0_idx]
		for f in 0 ..< 6 {
			light.shadow_mats[4 + f] = shadow_point_face_vp(gl.pos_type.xyz, f, gl.dir_range.w)
		}
	}

	if point1_idx >= 0 {
		gl := light.lights[point1_idx]
		for f in 0 ..< 6 {
			light.shadow_mats[10 + f] = shadow_point_face_vp(gl.pos_type.xyz, f, gl.dir_range.w)
		}
	}

	light.cascade_splits = {SHADOW_CASCADE_SPLITS[0], SHADOW_CASCADE_SPLITS[1], SHADOW_CASCADE_SPLITS[2], f32(spot_idx)}
	light.shadow_atlas_info = {
		1.0 / f32(SHADOW_ATLAS_SIZE),
		dir_idx >= 0 ? 1.0 : 0.0,
		spot_idx >= 0 ? spot_alpha : 0.0,
		1.0,
	}
	light.point_shadow_info = {
		f32(point0_idx),
		f32(point1_idx),
		point0_idx >= 0 ? _shadow.point_alpha[0] : 0.0,
		point1_idx >= 0 ? _shadow.point_alpha[1] : 0.0,
	}
	_shadow.last_shadow_mats       = light.shadow_mats
	_shadow.last_cascade_splits    = light.cascade_splits
	_shadow.last_shadow_atlas_info = light.shadow_atlas_info
	_shadow.last_point_shadow_info = light.point_shadow_info
	_shadow.has_valid_atlas        = true
	_pass.light = light

	draw_list := len(_pass.shadow_casters) > 0 ? _pass.shadow_casters[:] : _pass.draws[:]
	casters := make([dynamic]int, 0, len(draw_list), context.temp_allocator)
	for &d, idx in draw_list {
		if d.is_mesh && !d.no_shadow && d.mesh.vbuf != nil && d.mesh.ibuf != nil && d.mesh_count > 0 && _is_shadow_caster_kind(d.kind) {
			append(&casters, idx)
		}
	}
	if len(casters) == 0 do return
	if len(casters) > 1 {
		_shadow_sort_src = draw_list
		slice.sort_by(casters[:], proc(a, b: int) -> bool {
			da := &_shadow_sort_src[a]
			db := &_shadow_sort_src[b]
			va := uintptr(da.mesh.vbuf)
			vb := uintptr(db.mesh.vbuf)
			if va != vb do return va < vb
			return uintptr(da.mesh.ibuf) < uintptr(db.mesh.ibuf)
		})
		_shadow_sort_src = nil
	}
	caster_indices := casters[:]

	depth_info := sdl.GPUDepthStencilTargetInfo{
		texture          = _shadow.atlas,
		clear_depth      = 1.0,
		load_op          = .CLEAR,
		store_op         = .STORE,
		stencil_load_op  = .DONT_CARE,
		stencil_store_op = .DONT_CARE,
	}
	rp := sdl.BeginGPURenderPass(_gfx.cmd, nil, 0, &depth_info)
	if rp == nil do return
	sdl.BindGPUGraphicsPipeline(rp, _shadow.pipeline)
	cam_planes: [6][4]f32
	has_cam_frustum := false
	if len(_pass.vps) == 1 {
		cam_planes, has_cam_frustum = frustum_extract_planes(_pass.vps[0].vp)
	}

	if dir_idx >= 0 {
		gl := light.lights[dir_idx]
		sun_dir := linalg.normalize0(gl.dir_range.xyz)
		if linalg.length2(sun_dir) < 1e-8 do sun_dir = {0, -1, 0}
		// Cascade min-caster radius: 0 = 8mm, 1 = 2.5cm, 2 = 8.5cm (any culled micro-debris alpha-fades across the wide 0.55..0.96 cascade blend!)
		min_r_casc := [3]f32{0.008, 0.025, 0.085}
		for tile in 0 ..< 3 {
			_render_shadow_tile(
				rp,
				tile,
				light.shadow_mats[tile],
				draw_list,
				caster_indices,
				is_ortho        = true,
				min_caster_r    = min_r_casc[tile],
				has_cam_frustum = has_cam_frustum,
				cam_planes      = cam_planes,
				dir_light_vec   = sun_dir,
			)
		}
	}
	if spot_idx >= 0 {
		gl := light.lights[spot_idx]
		if !has_cam_frustum || frustum_sphere_visible(cam_planes, true, gl.pos_type.xyz, gl.dir_range.w) {
			_render_shadow_tile(rp, 3, light.shadow_mats[3], draw_list, caster_indices, is_ortho = false, light_pos = gl.pos_type.xyz, light_range = gl.dir_range.w)
		}
	}
	if point0_idx >= 0 {
		gl := light.lights[point0_idx]
		if !has_cam_frustum || frustum_sphere_visible(cam_planes, true, gl.pos_type.xyz, gl.dir_range.w) {
			for f in 0 ..< 6 {
				tile := 4 + f
				_render_shadow_tile(rp, tile, light.shadow_mats[tile], draw_list, caster_indices, is_ortho = false, light_pos = gl.pos_type.xyz, light_range = gl.dir_range.w)
			}
		}
	}
	if point1_idx >= 0 {
		gl := light.lights[point1_idx]
		if !has_cam_frustum || frustum_sphere_visible(cam_planes, true, gl.pos_type.xyz, gl.dir_range.w) {
			for f in 0 ..< 6 {
				tile := 10 + f
				_render_shadow_tile(rp, tile, light.shadow_mats[tile], draw_list, caster_indices, is_ortho = false, light_pos = gl.pos_type.xyz, light_range = gl.dir_range.w)
			}
		}
	}
	sdl.EndGPURenderPass(rp)

	// Also bake dedicated world-anchored directional shadow map when dirty reflection probes request it.
	if dir_idx >= 0 && _shadow.probe_dir_atlas != nil && _shadow.need_probe_dir_shadow {
		gl := light.lights[dir_idx]
		p_center := cam_pos
		p_radius := f32(48.0)
		_shadow.probe_dir_mat = shadow_compute_world_anchored_dir(gl.dir_range.xyz, p_center, p_radius)
		_shadow.probe_dir_radius = p_radius
		probe_depth_info := sdl.GPUDepthStencilTargetInfo{
			texture          = _shadow.probe_dir_atlas,
			clear_depth      = 1.0,
			load_op          = .CLEAR,
			store_op         = .STORE,
			stencil_load_op  = .DONT_CARE,
			stencil_store_op = .DONT_CARE,
		}
		if prp := sdl.BeginGPURenderPass(_gfx.cmd, nil, 0, &probe_depth_info); prp != nil {
			sdl.BindGPUGraphicsPipeline(prp, _shadow.pipeline)
			_render_shadow_tile_rect(prp, 0, 0, SHADOW_DIR_TILE_SIZE, _shadow.probe_dir_mat, draw_list, caster_indices, is_ortho = true)
			sdl.EndGPURenderPass(prp)
			_shadow.has_valid_probe_dir = true
		}
	} else {
		_shadow.has_valid_probe_dir = false
	}
}
