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

_Shadow_State_Flags :: bit_field u16 {
	fallback_cleared:      bool | 1,
	has_prev_spot:         bool | 1,
	has_prev_point0:       bool | 1,
	has_prev_point1:       bool | 1,
	has_slot_history:      bool | 1,
	has_valid_atlas:       bool | 1,
	has_valid_probe_dir:   bool | 1,
	need_probe_dir_shadow: bool | 1,
	_pad:                  u8   | 8,
}
#assert(size_of(_Shadow_State_Flags) == 2)

@(private)
_shadow: struct {
	atlas:                  ^sdl.GPUTexture,
	probe_dir_atlas:        ^sdl.GPUTexture,
	fallback_depth:         ^sdl.GPUTexture,
	sampler:                ^sdl.GPUSampler,
	pipeline:               ^sdl.GPUGraphicsPipeline,
	cutout_pipeline:        ^sdl.GPUGraphicsPipeline,
	last_shadow_mats:       [16]matrix[4, 4]f32,
	last_cascade_splits:    [4]f32,
	last_shadow_atlas_info: [4]f32,
	last_point_shadow_info: [4]f32,
	probe_dir_mat:          matrix[4, 4]f32,
	probe_dir_radius:       f32,
	prev_cam_pos:           [3]f32,
	prev_spot_pos:          [3]f32,
	prev_point_pos:         [2][3]f32,
	spot_alpha:             f32,
	point_alpha:            [2]f32,
	flags:                  _Shadow_State_Flags,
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
	_shadow.flags.need_probe_dir_shadow = needed
}

shadow_probe_dir_radius :: proc() -> f32 {
	return _shadow.probe_dir_radius > 1.0 ? _shadow.probe_dir_radius : f32(48.0)
}

shadow_has_valid_atlas :: proc() -> bool {
	return _shadow.flags.has_valid_atlas && _shadow.atlas != nil
}

shadow_invalidate_atlas :: proc() {
	_shadow.flags.has_valid_atlas = false
	_shadow.flags.has_valid_probe_dir = false
	_shadow.flags.has_slot_history = false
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
	if _shadow.flags.fallback_cleared || cmd == nil || _shadow.fallback_depth == nil do return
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
		_shadow.flags.fallback_cleared = true
	}
}

@(private = "file")
_shadow_release_atlas_resources :: proc() {
	if _gfx.device != nil {
		if _shadow.cutout_pipeline != nil do sdl.ReleaseGPUGraphicsPipeline(_gfx.device, _shadow.cutout_pipeline)
		if _shadow.pipeline != nil do sdl.ReleaseGPUGraphicsPipeline(_gfx.device, _shadow.pipeline)
		if _shadow.probe_dir_atlas != nil do sdl.ReleaseGPUTexture(_gfx.device, _shadow.probe_dir_atlas)
		if _shadow.atlas != nil do sdl.ReleaseGPUTexture(_gfx.device, _shadow.atlas)
	}
	_shadow.cutout_pipeline = nil
	_shadow.pipeline = nil
	_shadow.probe_dir_atlas = nil
	_shadow.atlas = nil
	_shadow.flags.has_valid_atlas = false
	_shadow.flags.has_valid_probe_dir = false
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
	if _shadow.atlas == nil {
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
	}

	if _shadow.probe_dir_atlas == nil {
		_shadow.probe_dir_atlas = sdl.CreateGPUTexture(_gfx.device, sdl.GPUTextureCreateInfo{
			type                 = .D2,
			format               = fmt,
			usage                = {.DEPTH_STENCIL_TARGET, .SAMPLER},
			width                = SHADOW_DIR_TILE_SIZE,
			height               = SHADOW_DIR_TILE_SIZE,
			layer_count_or_depth = 1,
			num_levels           = 1,
		})
		if _shadow.probe_dir_atlas == nil {
			_shadow_release_atlas_resources()
			return false
		}
	}

	if _shadow.pipeline != nil do return true
	vert := _create_shader(.VERTEX, 0, 1, _WORLD_VERT_SPV, _WORLD_VERT_MSL)
	frag := _create_shader(.FRAGMENT, 0, 0, _DEPTH_FRAG_SPV, _DEPTH_FRAG_MSL)
	if vert == nil || frag == nil {
		if vert != nil do sdl.ReleaseGPUShader(_gfx.device, vert)
		if frag != nil do sdl.ReleaseGPUShader(_gfx.device, frag)
		_shadow_release_atlas_resources()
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
			depth_bias_constant_factor = 0.30,
			depth_bias_slope_factor    = 1.75,
			enable_depth_bias          = true,
			enable_depth_clip          = false, // Hardware depth clamp so tall sun-side casters behind near plane still cast shadows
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
		_shadow_release_atlas_resources()
		return false
	}
	if frag_cutout := _create_shader(.FRAGMENT, 1, 1, _DEPTH_CUTOUT_FRAG_SPV, _DEPTH_CUTOUT_FRAG_MSL); frag_cutout != nil {
		defer sdl.ReleaseGPUShader(_gfx.device, frag_cutout)
		_shadow.cutout_pipeline = sdl.CreateGPUGraphicsPipeline(_gfx.device, sdl.GPUGraphicsPipelineCreateInfo{
			vertex_shader   = vert,
			fragment_shader = frag_cutout,
			vertex_input_state = {
				vertex_buffer_descriptions = &buffer_desc,
				num_vertex_buffers         = 1,
				vertex_attributes          = raw_data(attributes[:]),
				num_vertex_attributes      = len(attributes),
			},
			primitive_type = .TRIANGLELIST,
			rasterizer_state = {
				depth_bias_constant_factor = 0.30,
				depth_bias_slope_factor    = 1.75,
				enable_depth_bias          = true,
				enable_depth_clip          = false,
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
	}
	return true
}

@(private)
_shadow_shutdown :: proc() {
	if _gfx.device != nil {
		if _shadow.cutout_pipeline != nil do sdl.ReleaseGPUGraphicsPipeline(_gfx.device, _shadow.cutout_pipeline)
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

// Builds a single texel-snapped orthographic directional cascade matrix around `world_center`
// with exact rotation-invariant radius `r` and hardware depth-clamped Z span (no Z snapping).
@(private = "file")
_shadow_build_ortho_cascade :: #force_inline proc(
	right, cam_up, fwd: [3]f32,
	world_center:       [3]f32,
	radius:             f32,
) -> matrix[4, 4]f32 {
	r := max(radius, 1.0)
	texel_world := (2.0 * r) / f32(SHADOW_DIR_TILE_SIZE)
	lx := linalg.dot(world_center, right)
	ly := linalg.dot(world_center, cam_up)
	lz := linalg.dot(world_center, fwd)

	// Snap ONLY XY to world-locked light texels. Never snap Z: snapping Z shifts near/far
	// planes discretely along the light axis and causes slope depth-quantization shimmer.
	snapped_x := math.floor(lx / texel_world) * texel_world
	snapped_y := math.floor(ly / texel_world) * texel_world
	center := right * snapped_x + cam_up * snapped_y + fwd * lz

	// Tight Z span preserves D32 depth precision; enable_depth_clip=false clamps upstream casters.
	depth_half := max(r * 2.2, 65.0)
	eye := center + fwd * depth_half
	view := linalg.matrix4_look_at_f32(eye, center, cam_up)
	proj := matrix4_ortho_z01(-r, r, -r, r, 0.05, depth_half * 2.0)
	return proj * view
}

// Computes 3 frustum-fitted, minimal-bounding-sphere-stabilized directional CSM matrices
// (Practical Split Scheme, SDL_GPU Z in [0, 1]) and returns the exact ortho radius of each cascade.
// Because each cascade's radius is computed analytically from the camera frustum slice (independent
// of camera yaw/pitch/position) and light XY is texel-snapped, shadow edges have zero swimming,
// zero camera-turn lag, and ~2-3x higher effective texel density in front of the viewer.
shadow_compute_directional_csm_frustum :: proc(
	light_dir, cam_pos: [3]f32,
	cam_forward:        [3]f32 = {},
	cam_vp:             matrix[4, 4]f32 = {},
	has_cam_vp:         bool = false,
	max_shadow_dist:    f32 = SHADOW_CASCADE_SPLITS[2],
	split_lambda:       f32 = 0.78,
) -> (mats: [3]matrix[4, 4]f32, radii: [3]f32) {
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

	// Try true camera frustum fitting when a valid view-projection matrix is supplied.
	if has_cam_vp {
		det := linalg.determinant(cam_vp)
		if abs(det) > 1e-10 && !math.is_nan(det) && !math.is_inf(det) {
			inv_vp := linalg.inverse(cam_vp)
			ndc_xy := [4][2]f32{{-1, -1}, {1, -1}, {1, 1}, {-1, 1}}
			n_pts: [4][3]f32
			f_pts: [4][3]f32
			corners_ok := true
			for k in 0 ..< 4 {
				pn := inv_vp * [4]f32{ndc_xy[k].x, ndc_xy[k].y, 0.0, 1.0}
				pf := inv_vp * [4]f32{ndc_xy[k].x, ndc_xy[k].y, 1.0, 1.0}
				if abs(pn.w) <= 1e-6 || abs(pf.w) <= 1e-6 {
					corners_ok = false
					break
				}
				n_pts[k] = pn.xyz / pn.w
				f_pts[k] = pf.xyz / pf.w
			}
			if corners_ok {
				near_c := (n_pts[0] + n_pts[1] + n_pts[2] + n_pts[3]) * 0.25
				far_c  := (f_pts[0] + f_pts[1] + f_pts[2] + f_pts[3]) * 0.25
				axis_v := far_c - near_c
				axis_l := linalg.length(axis_v)
				if axis_l > 0.5 && !math.is_nan(axis_l) && !math.is_inf(axis_l) {
					axis_d := axis_v / axis_l
					near_d := max(linalg.dot(near_c - cam_pos, axis_d), 0.05)
					far_d  := near_d + axis_l
					eff_near := max(near_d, 0.20)
					eff_far  := clamp(min(far_d, max(max_shadow_dist, 12.0)), eff_near + 6.0, 320.0)
					lam := clamp(split_lambda, 0.0, 1.0)

					z_splits: [4]f32
					z_splits[0] = near_d
					for i in 1 ..= 3 {
						p := f32(i) / 3.0
						d_log := eff_near * math.pow(eff_far / eff_near, p)
						d_uni := eff_near + (eff_far - eff_near) * p
						z_splits[i] = clamp(lam * d_log + (1.0 - lam) * d_uni, z_splits[i - 1] + 2.0, eff_far)
					}
					z_splits[3] = eff_far

					inv_span := 1.0 / max(far_d - near_d, 1e-4)
					for c in 0 ..< 3 {
						// Pull slice start slightly back for cascades 1..2 so C(c-1)'s 0.84..0.98 blend band
						// is guaranteed to overlap inside C(c) with zero transition holes.
						s_near := c == 0 ? z_splits[0] : (z_splits[c] * 0.82)
						s_far  := z_splits[c + 1]
						fn := clamp((s_near - near_d) * inv_span, 0.0, 1.0)
						ff := clamp((s_far  - near_d) * inv_span, 0.0, 1.0)

						sn: [4][3]f32
						sf: [4][3]f32
						for k in 0 ..< 4 {
							sn[k] = n_pts[k] + (f_pts[k] - n_pts[k]) * fn
							sf[k] = n_pts[k] + (f_pts[k] - n_pts[k]) * ff
						}
						cn := (sn[0] + sn[1] + sn[2] + sn[3]) * 0.25
						cf := (sf[0] + sf[1] + sf[2] + sf[3]) * 0.25
						slice_v := cf - cn
						slice_l := linalg.length(slice_v)

						a_r := f32(0.0)
						b_r := f32(0.0)
						for k in 0 ..< 4 {
							a_r = max(a_r, linalg.length(sn[k] - cn))
							b_r = max(b_r, linalg.length(sf[k] - cf))
						}

						// Exact analytic minimal enclosing sphere of the frustum slice (rotation-invariant!).
						sphere_c: [3]f32
						raw_r: f32
						if slice_l <= 1e-4 {
							sphere_c = cf
							raw_r = max(a_r, b_r)
						} else if slice_l * slice_l + a_r * a_r <= b_r * b_r {
							sphere_c = cf
							raw_r = b_r
						} else {
							t := (slice_l * slice_l + b_r * b_r - a_r * a_r) / (2.0 * slice_l)
							sphere_c = cn + (slice_v / slice_l) * t
							raw_r = math.sqrt(t * t + a_r * a_r)
						}
						// Quantize radius to 1/16m so camera yaw/pitch fp32 rounding never alters texel_world.
						radius := math.ceil(max(raw_r * 1.02, 2.0) * 16.0) / 16.0
						radii[c] = radius
						mats[c] = _shadow_build_ortho_cascade(right, cam_up, fwd, sphere_c, radius)
					}
					return mats, radii
				}
			}
		}
	}

	// Fallback when no camera view-projection is available: world-locked spheres shifted along cam_forward.
	has_cfwd := linalg.length2(cam_forward) > 1e-6
	cfwd := has_cfwd ? linalg.normalize0(cam_forward) : [3]f32{}
	default_splits := SHADOW_CASCADE_SPLITS
	for i in 0 ..< 3 {
		radius := max(default_splits[i], 1.0)
		focus_pos := has_cfwd ? (cam_pos + cfwd * (radius * 0.42)) : cam_pos
		radii[i] = radius
		mats[i] = _shadow_build_ortho_cascade(right, cam_up, fwd, focus_pos, radius)
	}
	return mats, radii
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
		if !(n_len >= 1e-6) || math.is_inf(n_len, 0) || math.is_nan(p.w) || math.is_inf(p.w, 0) do return {}, false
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
_shadow_sort_src: []_Shadow_Caster

@(private = "file")
_is_shadow_caster_kind :: #force_inline proc(k: _Pipeline_Kind) -> bool {
	return k == .Tris || k == .Tris_Depth || k == .Tris_Depth_Front || k == .Tris_Depth_TwoSided
}

// Evaluates a single caster's 3-bit directional CSM visibility mask (bits 0..2) in one pass:
// tests swept camera frustum ONCE and tests each cascade's min-radius + ortho frustum.
shadow_eval_caster_csm_mask :: proc(
	center:          [3]f32,
	radius:          f32,
	csm_planes:      [3][6][4]f32,
	csm_has_planes:  [3]bool,
	min_r_casc:      [3]f32,
	has_cam_frustum: bool,
	cam_planes:      [6][4]f32,
	sun_dir:         [3]f32,
) -> u8 {
	if radius <= 0 do return 0x7
	if has_cam_frustum && !_swept_shadow_hits_cam_frustum(cam_planes, center, radius, sun_dir) {
		return 0
	}
	mask := u8(0)
	for c in 0 ..< 3 {
		if radius < min_r_casc[c] do continue
		if csm_has_planes[c] && !frustum_sphere_visible(csm_planes[c], true, center, radius, skip_near = true) {
			continue
		}
		mask |= (u8(1) << u8(c))
	}
	return mask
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
_render_shadow_tile_masked :: proc(
	rp:          ^sdl.GPURenderPass,
	rx, ry, rsz: i32,
	vp:          matrix[4, 4]f32,
	casters:     []_Shadow_Caster,
	indices:     []int,
	tile_bit:    u32,
) {
	sdl.SetGPUViewport(rp, sdl.GPUViewport{
		x         = f32(rx),
		y         = f32(ry),
		w         = f32(rsz),
		h         = f32(rsz),
		min_depth = 0.0,
		max_depth = 1.0,
	})
	sdl.SetGPUScissor(rp, sdl.Rect{x = rx, y = ry, w = rsz, h = rsz})
	bound_vb: ^sdl.GPUBuffer
	bound_ib: ^sdl.GPUBuffer
	bound_cutout := false
	bound_tex: ^sdl.GPUTexture
	bound_smp: ^sdl.GPUSampler
	last_cutout_ubo := [4]f32{-1, -1, 0, 0}
	for idx in indices {
		c := &casters[idx]
		// Single-cycle bitmask check against precomputed 17-bit shadow atlas visibility mask!
		if (transmute(u32)c.flags & tile_bit) == 0 do continue
		want_cutout := c.alpha_cutoff > 0.001 && _shadow.cutout_pipeline != nil
		if want_cutout != bound_cutout {
			sdl.BindGPUGraphicsPipeline(rp, _shadow.cutout_pipeline if want_cutout else _shadow.pipeline)
			bound_cutout = want_cutout
			bound_tex = nil
			bound_smp = nil
			last_cutout_ubo = {-1, -1, 0, 0}
		}
		if want_cutout {
			gpu_tex := c.alpha_tex != nil && c.alpha_tex.gpu != nil ? c.alpha_tex.gpu : (_gfx.white_tex != nil ? _gfx.white_tex.gpu : nil)
			smp := _sampler_for_texture(c.alpha_tex, true)
			if gpu_tex != nil && (gpu_tex != bound_tex || smp != bound_smp) {
				binding := sdl.GPUTextureSamplerBinding{
					texture = gpu_tex,
					sampler = smp,
				}
				sdl.BindGPUFragmentSamplers(rp, 0, &binding, 1)
				bound_tex = gpu_tex
				bound_smp = smp
			}
			cutout_ubo := [4]f32{c.alpha_cutoff, clamp(c.color_alpha, 0.0, 1.0), 0, 0}
			if cutout_ubo != last_cutout_ubo {
				sdl.PushGPUFragmentUniformData(_gfx.cmd, 0, &cutout_ubo, size_of([4]f32))
				last_cutout_ubo = cutout_ubo
			}
		}
		if c.vbuf != bound_vb {
			vb := sdl.GPUBufferBinding{buffer = c.vbuf}
			sdl.BindGPUVertexBuffers(rp, 0, &vb, 1)
			bound_vb = c.vbuf
		}
		if c.ibuf != bound_ib {
			ib := sdl.GPUBufferBinding{buffer = c.ibuf}
			sdl.BindGPUIndexBuffer(rp, ib, ._32BIT)
			bound_ib = c.ibuf
		}
		u := _Uniform{view_proj = vp, model = c.model, tint = {1, 1, 1, 1}}
		sdl.PushGPUVertexUniformData(_gfx.cmd, 0, &u, size_of(_Uniform))
		sdl.DrawGPUIndexedPrimitives(rp, c.mesh_count, 1, c.mesh_first, c.base_vertex, 0)
	}
	if bound_cutout {
		sdl.BindGPUGraphicsPipeline(rp, _shadow.pipeline)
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
			if _shadow.flags.has_slot_history && _shadow.flags.has_prev_spot && linalg.length2(gl.pos_type.xyz - _shadow.prev_spot_pos) < 0.64 {
				sc *= 0.76 // Schmitt-trigger hysteresis prevents slot ping-pong
			}
			if sc < spot_score {
				spot_score = sc
				spot_idx = i
			}
		} else {
			delta := gl.pos_type.xyz - cam_pos
			d2 := linalg.dot(delta, delta)
			if _shadow.flags.has_slot_history {
				if (_shadow.flags.has_prev_point0 && linalg.length2(gl.pos_type.xyz - _shadow.prev_point_pos[0]) < 0.64) ||
				   (_shadow.flags.has_prev_point1 && linalg.length2(gl.pos_type.xyz - _shadow.prev_point_pos[1]) < 0.64) {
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
		_shadow.flags.has_prev_spot    = false
		_shadow.flags.has_prev_point0  = false
		_shadow.flags.has_prev_point1  = false
		_shadow.spot_alpha             = 0.0
		_shadow.point_alpha            = {}
		_shadow.flags.has_valid_atlas  = false
		_shadow.flags.has_valid_probe_dir = false
		_pass.light = light
		return
	}

	cam_jump := !_shadow.flags.has_slot_history || linalg.length2(cam_pos - _shadow.prev_cam_pos) > 36.0
	// Instantaneous camera forward (zero smooth_cam_fwd lag): minimal-sphere frustum cascades
	// are rotation-invariant and light-XY texel-snapped.
	eff_cam_fwd := linalg.length2(cam_forward) > 1e-6 ? linalg.normalize0(cam_forward) : [3]f32{}

	spot_alpha := f32(0.0)
	if spot_idx >= 0 {
		spos := light.lights[spot_idx].pos_type.xyz
		was_res := _shadow.flags.has_prev_spot && linalg.length2(spos - _shadow.prev_spot_pos) < 0.81
		spot_alpha = shadow_eval_slot_handoff_alpha(was_res, cam_jump, _shadow.spot_alpha)
		_shadow.prev_spot_pos       = spos
		_shadow.spot_alpha          = spot_alpha
		_shadow.flags.has_prev_spot = true
	} else {
		_shadow.flags.has_prev_spot = false
		_shadow.spot_alpha          = 0.0
	}

	old_p_pos := _shadow.prev_point_pos
	old_p_has := [2]bool{_shadow.flags.has_prev_point0, _shadow.flags.has_prev_point1}
	old_p_alp := _shadow.point_alpha
	p_sel := [2]int{point0_idx, point1_idx}
	new_p_has: [2]bool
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
			new_p_has[sk] = true
		} else {
			new_p_has[sk] = false
			_shadow.point_alpha[sk] = 0.0
		}
	}
	_shadow.flags.has_prev_point0  = new_p_has[0]
	_shadow.flags.has_prev_point1  = new_p_has[1]
	_shadow.prev_cam_pos           = cam_pos
	_shadow.flags.has_slot_history = true

	_flush_pending_mesh_uploads(_gfx.cmd)
	_flush_pending_deform(_gfx.cmd)
	_flush_pending_skinning(_gfx.cmd)

	csm_radii := SHADOW_CASCADE_SPLITS
	if dir_idx >= 0 {
		gl := light.lights[dir_idx]
		has_vp := len(_pass.vps) >= 1
		primary_vp := has_vp ? _pass.vps[0].vp : matrix[4, 4]f32{}
		csm_mats: [3]matrix[4, 4]f32
		csm_mats, csm_radii = shadow_compute_directional_csm_frustum(gl.dir_range.xyz, cam_pos, eff_cam_fwd, primary_vp, has_vp)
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

	light.cascade_splits = {csm_radii[0], csm_radii[1], csm_radii[2], f32(spot_idx)}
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
	_pass.light = light

	// Build compact 112-byte caster slice (zero copy when draw_shadow_caster populated _pass.shadow_casters).
	caster_slice: []_Shadow_Caster
	if len(_pass.shadow_casters) > 0 {
		caster_slice = _pass.shadow_casters[:]
	} else {
		fallback_casters := make([dynamic]_Shadow_Caster, 0, len(_pass.draws), context.temp_allocator)
		for &d in _pass.draws {
			if d.flags.is_mesh && !d.flags.no_shadow && d.mesh.vbuf != nil && d.mesh.ibuf != nil && d.mesh_count > 0 && _is_shadow_caster_kind(d.flags.kind) {
				append(&fallback_casters, _Shadow_Caster{
					model         = d.model,
					vbuf          = d.mesh.vbuf,
					ibuf          = d.mesh.ibuf,
					bounds_center = d.bounds_center,
					bounds_radius = d.bounds_radius,
					mesh_first    = d.mesh_first,
					mesh_count    = d.mesh_count,
					flags         = {
						kind         = d.flags.kind,
						double_sided = d.flags.double_sided,
						has_bounds   = d.flags.has_bounds,
					},
					base_vertex   = d.mesh.base_vertex,
				})
			}
		}
		caster_slice = fallback_casters[:]
	}
	if len(caster_slice) == 0 {
		// No shadow casters in scene: invalidate the atlas flag so stale depth from a prior frame
		// cannot project frozen ghost shadows in mid-air.
		light.shadow_atlas_info.w      = 0.0
		_shadow.last_shadow_atlas_info = light.shadow_atlas_info
		_shadow.flags.has_valid_atlas  = false
		_shadow.flags.has_valid_probe_dir = false
		_pass.light                    = light
		return
	}

	cam_planes: [6][4]f32
	has_cam_frustum := false
	if len(_pass.vps) == 1 {
		cam_planes, has_cam_frustum = frustum_extract_planes(_pass.vps[0].vp)
	}

	// Pre-extract all active light frustums ONCE before the single-pass caster visibility sweep.
	csm_planes: [3][6][4]f32
	csm_has:    [3]bool
	sun_dir := [3]f32{0, -1, 0}
	min_r_casc := [3]f32{0.008, 0.025, 0.085}
	if dir_idx >= 0 {
		sun_dir = linalg.normalize0(light.lights[dir_idx].dir_range.xyz)
		if linalg.length2(sun_dir) < 1e-8 do sun_dir = {0, -1, 0}
		for c in 0 ..< 3 {
			csm_planes[c], csm_has[c] = frustum_extract_planes(light.shadow_mats[c])
		}
	}

	spot_active := false
	spot_pos: [3]f32
	spot_range: f32
	spot_planes: [6][4]f32
	spot_has := false
	if spot_idx >= 0 {
		gl := light.lights[spot_idx]
		if !has_cam_frustum || frustum_sphere_visible(cam_planes, true, gl.pos_type.xyz, gl.dir_range.w) {
			spot_active = true
			spot_pos    = gl.pos_type.xyz
			spot_range  = gl.dir_range.w
			spot_planes, spot_has = frustum_extract_planes(light.shadow_mats[3])
		}
	}

	p0_active := false
	p0_pos: [3]f32
	p0_range: f32
	p0_planes: [6][6][4]f32
	p0_has:    [6]bool
	if point0_idx >= 0 {
		gl := light.lights[point0_idx]
		if !has_cam_frustum || frustum_sphere_visible(cam_planes, true, gl.pos_type.xyz, gl.dir_range.w) {
			p0_active = true
			p0_pos    = gl.pos_type.xyz
			p0_range  = gl.dir_range.w
			for f in 0 ..< 6 {
				p0_planes[f], p0_has[f] = frustum_extract_planes(light.shadow_mats[4 + f])
			}
		}
	}

	p1_active := false
	p1_pos: [3]f32
	p1_range: f32
	p1_planes: [6][6][4]f32
	p1_has:    [6]bool
	if point1_idx >= 0 {
		gl := light.lights[point1_idx]
		if !has_cam_frustum || frustum_sphere_visible(cam_planes, true, gl.pos_type.xyz, gl.dir_range.w) {
			p1_active = true
			p1_pos    = gl.pos_type.xyz
			p1_range  = gl.dir_range.w
			for f in 0 ..< 6 {
				p1_planes[f], p1_has[f] = frustum_extract_planes(light.shadow_mats[10 + f])
			}
		}
	}

	probe_dir_active := dir_idx >= 0 && _shadow.probe_dir_atlas != nil && _shadow.flags.need_probe_dir_shadow
	probe_planes: [6][4]f32
	probe_has := false
	if probe_dir_active {
		p_radius := f32(48.0)
		_shadow.probe_dir_mat = shadow_compute_world_anchored_dir(light.lights[dir_idx].dir_range.xyz, cam_pos, p_radius)
		_shadow.probe_dir_radius = p_radius
		probe_planes, probe_has = frustum_extract_planes(_shadow.probe_dir_mat)
	}

	// Single linear pass: compute the full 17-bit visibility mask for every caster in L1 cache.
	active_indices := make([dynamic]int, 0, len(caster_slice), context.temp_allocator)
	for &c, idx in caster_slice {
		if c.vbuf == nil || c.ibuf == nil || c.mesh_count == 0 || !_is_shadow_caster_kind(c.flags.kind) {
			continue
		}
		c.flags.csm_mask     = 0
		c.flags.spot_vis     = false
		c.flags.p0_face_mask = 0
		c.flags.p1_face_mask = 0
		c.flags.probe_vis    = false

		has_b := c.bounds_radius > 0
		if dir_idx >= 0 {
			c.flags.csm_mask = shadow_eval_caster_csm_mask(
				c.bounds_center, c.bounds_radius,
				csm_planes, csm_has, min_r_casc,
				has_cam_frustum, cam_planes, sun_dir,
			)
		}
		if spot_active {
			vis := true
			if has_b {
				delta := c.bounds_center - spot_pos
				d2 := linalg.dot(delta, delta)
				max_d := spot_range + c.bounds_radius
				if d2 > max_d * max_d || (d2 > 9.0 && c.bounds_radius * c.bounds_radius < d2 * (0.006 * 0.006)) {
					vis = false
				} else if spot_has && !frustum_sphere_visible(spot_planes, true, c.bounds_center, c.bounds_radius, skip_near = false) {
					vis = false
				}
			}
			c.flags.spot_vis = vis
		}
		if p0_active {
			if !has_b {
				c.flags.p0_face_mask = 0x3F
			} else {
				delta := c.bounds_center - p0_pos
				d2 := linalg.dot(delta, delta)
				max_d := p0_range + c.bounds_radius
				if d2 <= max_d * max_d && !(d2 > 9.0 && c.bounds_radius * c.bounds_radius < d2 * (0.006 * 0.006)) {
					fmask := u8(0)
					for f in 0 ..< 6 {
						if !p0_has[f] || frustum_sphere_visible(p0_planes[f], true, c.bounds_center, c.bounds_radius, skip_near = false) {
							fmask |= (u8(1) << u8(f))
						}
					}
					c.flags.p0_face_mask = fmask
				}
			}
		}
		if p1_active {
			if !has_b {
				c.flags.p1_face_mask = 0x3F
			} else {
				delta := c.bounds_center - p1_pos
				d2 := linalg.dot(delta, delta)
				max_d := p1_range + c.bounds_radius
				if d2 <= max_d * max_d && !(d2 > 9.0 && c.bounds_radius * c.bounds_radius < d2 * (0.006 * 0.006)) {
					fmask := u8(0)
					for f in 0 ..< 6 {
						if !p1_has[f] || frustum_sphere_visible(p1_planes[f], true, c.bounds_center, c.bounds_radius, skip_near = false) {
							fmask |= (u8(1) << u8(f))
						}
					}
					c.flags.p1_face_mask = fmask
				}
			}
		}
		if probe_dir_active {
			c.flags.probe_vis = !has_b || !probe_has || frustum_sphere_visible(probe_planes, true, c.bounds_center, c.bounds_radius, skip_near = true)
		}

		if (transmute(u32)c.flags & _SHADOW_ANY_TILE_MASK) != 0 {
			append(&active_indices, idx)
		}
	}
	if len(active_indices) == 0 {
		// All casters were frustum-culled: invalidate atlas so previous frame's depth cannot ghost.
		light.shadow_atlas_info.w      = 0.0
		_shadow.last_shadow_atlas_info = light.shadow_atlas_info
		_shadow.flags.has_valid_atlas  = false
		_shadow.flags.has_valid_probe_dir = false
		_pass.light                    = light
		return
	}
	if len(active_indices) > 1 {
		_shadow_sort_src = caster_slice
		slice.sort_by(active_indices[:], proc(a, b: int) -> bool {
			ca := &_shadow_sort_src[a]
			cb := &_shadow_sort_src[b]
			cut_a := ca.alpha_cutoff > 0.001
			cut_b := cb.alpha_cutoff > 0.001
			if cut_a != cut_b do return !cut_a // Opaque casters first, then alpha-cutout casters
			va := uintptr(ca.vbuf)
			vb := uintptr(cb.vbuf)
			if va != vb do return va < vb
			return uintptr(ca.ibuf) < uintptr(cb.ibuf)
		})
		_shadow_sort_src = nil
	}
	caster_indices := active_indices[:]

	depth_info := sdl.GPUDepthStencilTargetInfo{
		texture          = _shadow.atlas,
		clear_depth      = 1.0,
		load_op          = .CLEAR,
		store_op         = .STORE,
		stencil_load_op  = .DONT_CARE,
		stencil_store_op = .DONT_CARE,
	}
	rp := sdl.BeginGPURenderPass(_gfx.cmd, nil, 0, &depth_info)
	if rp == nil {
		light.shadow_atlas_info.w         = 0.0
		_shadow.last_shadow_atlas_info    = light.shadow_atlas_info
		_shadow.flags.has_valid_atlas     = false
		_shadow.flags.has_valid_probe_dir = false
		_pass.light                       = light
		return
	}
	sdl.BindGPUGraphicsPipeline(rp, _shadow.pipeline)

	if dir_idx >= 0 {
		for tile in 0 ..< 3 {
			rx, ry, rsz := shadow_tile_rect(tile)
			_render_shadow_tile_masked(rp, rx, ry, rsz, light.shadow_mats[tile], caster_slice, caster_indices, u32(1) << u32(tile))
		}
	}
	if spot_active {
		rx, ry, rsz := shadow_tile_rect(3)
		_render_shadow_tile_masked(rp, rx, ry, rsz, light.shadow_mats[3], caster_slice, caster_indices, u32(1) << 3)
	}
	if p0_active {
		for f in 0 ..< 6 {
			tile := 4 + f
			rx, ry, rsz := shadow_tile_rect(tile)
			_render_shadow_tile_masked(rp, rx, ry, rsz, light.shadow_mats[tile], caster_slice, caster_indices, u32(1) << u32(tile))
		}
	}
	if p1_active {
		for f in 0 ..< 6 {
			tile := 10 + f
			rx, ry, rsz := shadow_tile_rect(tile)
			_render_shadow_tile_masked(rp, rx, ry, rsz, light.shadow_mats[tile], caster_slice, caster_indices, u32(1) << u32(tile))
		}
	}
	sdl.EndGPURenderPass(rp)
	_shadow.flags.has_valid_atlas = true

	// Also bake dedicated world-anchored directional shadow map when dirty reflection probes request it.
	if probe_dir_active {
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
			_render_shadow_tile_masked(prp, 0, 0, SHADOW_DIR_TILE_SIZE, _shadow.probe_dir_mat, caster_slice, caster_indices, u32(1) << 16)
			sdl.EndGPURenderPass(prp)
			_shadow.flags.has_valid_probe_dir = true
		} else {
			_shadow.flags.has_valid_probe_dir = false
		}
	} else {
		_shadow.flags.has_valid_probe_dir = false
	}
}
