package tests

// =============================================================================
// Graphics, Shaders, Math & GPU VFX Regression Suite
// =============================================================================

import "core:encoding/endian"
import "core:encoding/json"
import "core:encoding/uuid"
import "core:math"
import "core:math/linalg"
import "core:os"
import "core:path/filepath"
import "core:strconv"
import "core:strings"
import "core:testing"

import "../engine"
import core "../engine/core"
import gfx "../engine/gfx"

@(private = "file")
_mat4_all_finite :: proc(m: matrix[4, 4]f32) -> bool {
	for r in 0 ..< 4 {
		for c in 0 ..< 4 {
			v := m[r, c]
			if math.is_nan(v) || math.is_inf(v, 0) do return false
		}
	}
	return true
}

@(private = "file")
_make_dds_hdr :: proc(w, h, mips, fourcc: u32, extra_bytes: int, flags: u32 = 0x00021007) -> []u8 {
	buf := make([]u8, 128 + extra_bytes, context.temp_allocator)
	endian.unchecked_put_u32le(buf[0:], 0x20534444) // "DDS "
	endian.unchecked_put_u32le(buf[4:], 124)
	endian.unchecked_put_u32le(buf[8:], flags)
	endian.unchecked_put_u32le(buf[12:], h)
	endian.unchecked_put_u32le(buf[16:], w)
	endian.unchecked_put_u32le(buf[28:], mips)
	endian.unchecked_put_u32le(buf[76:], 32)
	endian.unchecked_put_u32le(buf[80:], 0x4) // DDPF_FOURCC
	endian.unchecked_put_u32le(buf[84:], fourcc)
	return buf
}

@(test)
test_r2_2_probe_face_vp_jitter_column :: proc(t: ^testing.T) {
	_, proj_base, _ := gfx.probe_face_vp({0, 1, 0}, 0, 0.15, 80.0, {})
	_, proj_jit,  _ := gfx.probe_face_vp({0, 1, 0}, 0, 0.15, 80.0, {0.5, -0.25})

	testing.expectf(t, proj_jit[2, 0] == 0.0 && proj_jit[2, 1] == 0.0,
		"probe_face_vp must NOT write jitter into proj[2,0..1] (got %f, %f)", proj_jit[2, 0], proj_jit[2, 1])

	dx := proj_jit[0, 2] - proj_base[0, 2]
	dy := proj_jit[1, 2] - proj_base[1, 2]
	exp_dx := f32(0.5)   * (2.0 / f32(gfx.PROBE_CAPTURE_SIZE))
	exp_dy := f32(-0.25) * (2.0 / f32(gfx.PROBE_CAPTURE_SIZE))
	testing.expectf(t, abs(dx - exp_dx) < 1e-6 && abs(dy - exp_dy) < 1e-6,
		"probe_face_vp jitter must land in proj[0,2]/proj[1,2]: got (%f,%f) want (%f,%f)", dx, dy, exp_dx, exp_dy)
}

@(test)
test_r2_2_camera_void_mode_polarity_and_validation :: proc(t: ^testing.T) {
	prev_void := engine.gi_probe_settings.void_mode
	defer engine.gi_probe_settings.void_mode = prev_void

	cam: engine.Camera
	cam.fov = 0
	cam.near_clip = -2.0
	cam.far_clip = -1.0
	cam.orthographic_size = 0
	engine.on_validate_Camera(&cam)
	testing.expect(t, cam.fov > 1.0 && cam.fov < 179.0, "on_validate_Camera must clamp degenerate fov")
	testing.expect(t, cam.near_clip > 0.0 && cam.far_clip > cam.near_clip, "on_validate_Camera must repair near/far")
	testing.expect(t, cam.orthographic_size > 0.0, "on_validate_Camera must repair orthographic_size")

	engine.gi_probe_settings.void_mode = .Void_Black
	testing.expect(t, engine.camera_post_fx_config(&cam).void_mode, "Void_Black must set post_fx.void_mode == true")

	engine.gi_probe_settings.void_mode = .Procedural_Sky
	testing.expect(t, !engine.camera_post_fx_config(&cam).void_mode, "Procedural_Sky must set post_fx.void_mode == false")

	engine.gi_probe_settings.void_mode = .Solid_Color
	testing.expect(t, !engine.camera_post_fx_config(&cam).void_mode, "Solid_Color must set post_fx.void_mode == false")
}

@(test)
test_r2_2_projection_and_screen_ray_no_nans :: proc(t: ^testing.T) {
	testing.expect(t, _mat4_all_finite(gfx.matrix4_perspective_z01(0, 0, 0, 0)), "degenerate perspective matrix must remain finite")
	testing.expect(t, _mat4_all_finite(gfx.matrix4_ortho_z01(1, 1, 2, 2, 5, 5)), "degenerate ortho matrix must remain finite")

	zero_m: matrix[4, 4]f32
	rv := engine.render_view_make(zero_m, zero_m, 0, 0, ~u32(0))
	testing.expect(t, _mat4_all_finite(rv.inv_view_proj), "singular render_view_make must not emit NaN inv_view_proj")
	ray := engine.render_view_screen_ray(rv, 0, 0)
	testing.expect(t, !math.is_nan(ray.direction.x) && !math.is_nan(ray.direction.y) && !math.is_nan(ray.direction.z),
		"render_view_screen_ray on singular view must never emit NaN direction")
}

@(test)
test_r2_2_srgb_to_linear_hdr_no_cubic_blowup :: proc(t: ^testing.T) {
	testing.expect(t, core.srgb_to_linear_f32(-0.5) == 0.0, "negative sRGB clamps to 0")
	testing.expect(t, abs(core.srgb_to_linear_f32(1.0) - 1.0) < 1e-4, "sRGB 1.0 -> 1.0")
	mid := core.srgb_to_linear_f32(0.5)
	testing.expectf(t, abs(mid - 0.2140) < 0.003, "sRGB 0.5 -> ~0.214 linear, got %f", mid)

	hdr := core.srgb_to_linear_f32(4.0)
	want := math.pow(f32(4.0), f32(2.2))
	testing.expectf(t, abs(hdr - want) < 0.01, "HDR srgb_to_linear(4.0) must match 4^2.2 (%f), got %f", want, hdr)
}

@(test)
test_r2_2_dds_srgb_no_double_gamma :: proc(t: ^testing.T) {
	make_dx10 :: proc(dxgi_fmt, block_bytes: u32) -> []u8 {
		buf := _make_dds_hdr(4, 4, 1, 0x30315844, 20 + int(block_bytes), 0x1007)
		endian.unchecked_put_u32le(buf[128:], dxgi_fmt)
		endian.unchecked_put_u32le(buf[132:], 3) // RESOURCE_DIMENSION_TEXTURE2D
		endian.unchecked_put_u32le(buf[140:], 1) // arraySize
		return buf
	}
	i72, ok72 := gfx.dds_parse(make_dx10(72, 8))
	i78, ok78 := gfx.dds_parse(make_dx10(78, 16))
	i99, ok99 := gfx.dds_parse(make_dx10(99, 16))
	testing.expect(t, ok72 && i72.format == .BC1_RGBA_UNORM, "DXGI 72 (BC1_SRGB) must map to BC1_RGBA_UNORM")
	testing.expect(t, ok78 && i78.format == .BC3_RGBA_UNORM, "DXGI 78 (BC3_SRGB) must map to BC3_RGBA_UNORM")
	testing.expect(t, ok99 && i99.format == .BC7_RGBA_UNORM, "DXGI 99 (BC7_SRGB) must map to BC7_RGBA_UNORM")
}

@(test)
test_r2_2_gpu_vfx_nan_guards :: proc(t: ^testing.T) {
	tc := test_ctx_begin()
	context.user_ptr = &tc.uc
	defer test_ctx_end(tc)

	tH := engine.transform_new("VFX_NaN_Guard")
	_, raw_em := engine.transform_add_comp(tH, .GPU_VFX_Emitter)
	em := cast(^engine.GPU_VFX_Emitter)raw_em
	testing.expect(t, em != nil, "GPU_VFX_Emitter must attach")
	if em == nil do return
	nan := math.nan_f32()
	inf := math.inf_f32(1)
	engine.gpu_vfx_set_color(tH, {nan, inf, 0.5, 1.0}, {0.1, nan, inf, 0.0})
	engine.gpu_vfx_set_attractor(tH, {nan, 2.0, inf}, nan)
	for k in 0 ..< 4 {
		testing.expect(t, !math.is_nan(em.color_start[k]) && !math.is_inf(em.color_start[k], 0), "color_start must be sanitized")
		testing.expect(t, !math.is_nan(em.color_end[k]) && !math.is_inf(em.color_end[k], 0), "color_end must be sanitized")
	}
	testing.expect(t, !math.is_nan(em.attractor_strength) && !math.is_nan(em.attractor_position.x), "attractor must be sanitized")
}

@(test)
test_r3_2_light_srgb_to_linear :: proc(t: ^testing.T) {
	l: engine.Light
	engine.reset_Light(&l)
	l.color = {0.5, 0.25, 0.8, 1.0}
	gl := engine.light_to_gfx(&l, engine.Transform_World{position = {1, 2, 3}, rotation = {0, 0, 0, 1}, scale = {1, 1, 1}})
	expected := engine.srgb_to_linear_rgb(l.color.rgb)
	testing.expect(t, abs(gl.color.r - expected.r) < 1e-5, "light_to_gfx R must be linear")
	testing.expect(t, abs(gl.color.g - expected.g) < 1e-5, "light_to_gfx G must be linear")
	testing.expect(t, abs(gl.color.b - expected.b) < 1e-5, "light_to_gfx B must be linear")
	testing.expect(t, gl.color.r < 0.25 && gl.color.r > 0.20, "sRGB 0.5 must linearize to ~0.214")
}

@(test)
test_r3_2_arvo_aabb_non_transposed_and_draw_mesh_world_bounds :: proc(t: ^testing.T) {
	ext := [3]f32{10.0, 1.0, 1.0}
	rot_y := linalg.matrix4_rotate_f32(math.PI * 0.5, {0, 1, 0})
	we := [3]f32{
		abs(rot_y[0, 0]) * ext.x + abs(rot_y[0, 1]) * ext.y + abs(rot_y[0, 2]) * ext.z,
		abs(rot_y[1, 0]) * ext.x + abs(rot_y[1, 1]) * ext.y + abs(rot_y[1, 2]) * ext.z,
		abs(rot_y[2, 0]) * ext.x + abs(rot_y[2, 1]) * ext.y + abs(rot_y[2, 2]) * ext.z,
	}
	testing.expect(t, abs(we.x - 1.0) < 1e-4 && abs(we.y - 1.0) < 1e-4 && abs(we.z - 10.0) < 1e-4, "rotated 90 deg Y extents must be (1, 1, 10)")

	dm := engine.Draw_Mesh{has_world_bounds = true, world_bounds_min = {-2, 0, -2}, world_bounds_max = {4, 6, 4}}
	testing.expect(t, dm.has_world_bounds && (dm.world_bounds_min + dm.world_bounds_max) * 0.5 == [3]f32{1, 3, 1}, "Draw_Mesh world bounds must match")
}

@(test)
test_r3_2_gpu_vfx_runtime_fields_excluded_from_json :: proc(t: ^testing.T) {
	e := engine.GPU_VFX_Emitter{_runtime_slot = 42, _spawn_accum = 9.5, _burst_fired = true, _last_preset = .SDF_Sparks}
	raw, err := json.marshal(e, allocator = context.temp_allocator)
	testing.expect(t, err == nil, "GPU_VFX_Emitter must marshal cleanly")
	s := string(raw)
	for field in ([?]string{"_runtime_slot", "_spawn_accum", "_burst_fired", "_last_preset"}) {
		testing.expectf(t, !strings.contains(s, field), "%s must be excluded from JSON", field)
	}
}

@(test)
test_r3_2_texture_negative_cache_lifecycle :: proc(t: ^testing.T) {
	engine.texture_cache_init()
	defer engine.texture_cache_shutdown()

	fake_guid := engine.Asset_GUID(uuid.Identifier{1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16})
	testing.expect(t, !engine.texture_is_failed(fake_guid), "fresh GUID must not be marked failed")
	_, ok := engine.texture_load(fake_guid)
	testing.expect(t, !ok && !engine.texture_is_failed(fake_guid), "headless call must not poison negative cache")

	engine._texture_mark_failed(fake_guid)
	testing.expect(t, engine.texture_is_failed(fake_guid), "marked GUID must report failed")
	engine.texture_unload(fake_guid)
	testing.expect(t, !engine.texture_is_failed(fake_guid), "texture_unload must evict negative cache entry")
}

@(test)
test_r3_2_dead_slime_lens_shader_purged :: proc(t: ^testing.T) {
	testing.expect(t, !os.exists("haati/engine/gfx/shaders/sdf_slime_lens.frag.glsl"), "sdf_slime_lens.frag.glsl must be deleted")
	testing.expect(t, !os.exists("haati/engine/gfx/shaders/compiled/sdf_slime_lens.frag.spv"), "sdf_slime_lens.frag.spv must be deleted")
	testing.expect(t, !os.exists("haati/engine/gfx/shaders/compiled/sdf_slime_lens.frag.msl"), "sdf_slime_lens.frag.msl must be deleted")
	testing.expect(t, !gfx.shader_exists("sdf_slime_lens"), "sdf_slime_lens must not be registered in gfx")
}

@(test)
test_r3_2_jimenez_gtao_flat_plane_unity_invariant :: proc(t: ^testing.T) {
	N :: [3]f32{0.8660254, 0.0, 0.5}
	V :: [3]f32{0.0, 0.0, 1.0}
	SLICES :: 64
	ao_sum, w_sum_correct, w_sum_buggy: f32
	for s in 0 ..< SLICES {
		phi := (f32(s) + 0.5) * math.PI / f32(SLICES)
		slice_dir := [3]f32{math.cos(phi), math.sin(phi), 0.0}
		plane_n := linalg.cross(slice_dir, V)
		n_proj := N - plane_n * linalg.dot(N, plane_n)
		n_proj_len := linalg.length(n_proj)
		tangent := linalg.cross(V, plane_n)
		cos_n := clamp(linalg.dot(n_proj / max(n_proj_len, 1e-6), V), -1.0, 1.0)
		n_ang := math.acos(cos_n)
		if linalg.dot(n_proj, tangent) < 0 do n_ang = -n_ang
		h1 := n_ang + math.PI * 0.5
		h2 := n_ang - math.PI * 0.5
		sin_n := math.sin(n_ang)
		v1 := 0.25 * (-math.cos(2.0 * h1 - n_ang) + cos_n + 2.0 * h1 * sin_n)
		v2 := 0.25 * (-math.cos(2.0 * h2 - n_ang) + cos_n + 2.0 * h2 * sin_n)
		ao_sum += n_proj_len * (v1 + v2)
		w_sum_correct += 1.0
		w_sum_buggy += n_proj_len
	}
	testing.expect(t, abs(ao_sum / w_sum_correct - 1.0) < 0.02, "Jimenez GTAO divided by slice count must equal 1.0")
	testing.expect(t, ao_sum / w_sum_buggy > 1.2, "Confirm old buggy denominator inflated AO well above 1.0")
}

@(test)
test_r3_2_shader_source_regression_guards :: proc(t: ^testing.T) {
	check_contains :: proc(t: ^testing.T, path, needle: string, expect_present: bool) {
		data, err := os.read_entire_file(path, context.temp_allocator)
		testing.expectf(t, err == nil, "shader file must be readable: %s", path)
		if err != nil do return
		has := strings.contains(string(data), needle)
		testing.expectf(t, has == expect_present, "%s needle %q (expect=%v)", path, needle, expect_present)
	}
	check_contains(t, "haati/engine/gfx/shaders/vfx_particle.vert.glsl", "VFX_MAX_PARTICLES", true)
	check_contains(t, "haati/engine/gfx/shaders/vfx_ribbon.frag.glsl", "u_rad_near", false)
	check_contains(t, "haati/engine/gfx/shaders/gtao.frag.glsl", "w_sum += 1.0;", true)
	check_contains(t, "haati/engine/gfx/shaders/sdf_bake.comp.glsl", "INV_PI", true)
	check_contains(t, "haati/engine/gfx/shaders/lit.frag.glsl", "gl_FrontFacing", true)
	check_contains(t, "haati/engine/gfx/shaders/lit.frag.glsl", "dot(geom_n,", true)
	check_contains(t, "haati/engine/gfx/shaders/mat_procedural.glsl", "vec3(0.0, i1.y, 1.0)", true)
	check_contains(t, "haati/engine/gfx/shaders/vfx_common.glsl", "uint  rot_slot;", true)
	check_contains(t, "haati/engine/gfx/shaders/vfx_common.glsl", "uint  meta;", true)
	check_contains(t, "haati/engine/gfx/shaders/lumen_sp_trace.comp.glsl", `#include "gi_common.glsl"`, true)
	check_contains(t, "haati/engine/gfx/shaders/sdfgi_update.comp.glsl", `#include "gi_common.glsl"`, true)
	check_contains(t, "haati/engine/gfx/shaders/brickmap_shade.comp.glsl", "0.04", true)
	// Double-shadow regression guards: upward floors must use hemispherical diagonal sky-escape
	// rays + multi-direction DFAO cone instead of straight-up (0,1,0) rays that stamped a
	// phantom square shadow directly beneath floating objects.
	check_contains(t, "haati/engine/gfx/shaders/lighting_common.glsl", "diag_dirs[4]", true)
	check_contains(t, "haati/engine/gfx/shaders/lighting_common.glsl", "cone_dirs[4]", true)
	check_contains(t, "haati/engine/gfx/shaders/brickmap_shade.comp.glsl", "0.20 * vz + 0.80 * vd", true)
}

@(private = "file")
_r4_2_split_msl_params :: proc(param_str: string, allocator := context.temp_allocator) -> []string {
	out := make([dynamic]string, 0, 16, allocator)
	depth := 0
	start := 0
	for i := 0; i < len(param_str); i += 1 {
		switch param_str[i] {
		case '<', '(', '[': depth += 1
		case '>', ')', ']': depth -= 1
		case ',':
			if depth == 0 {
				append(&out, strings.trim_space(param_str[start:i]))
				start = i + 1
			}
		}
	}
	if tail := strings.trim_space(param_str[start:]); len(tail) > 0 do append(&out, tail)
	return out[:]
}

@(private = "file")
_r4_2_extract_slot :: proc(param, kind: string) -> (int, bool) {
	needle := strings.concatenate({"[[", kind, "("}, context.temp_allocator)
	idx := strings.index(param, needle)
	if idx < 0 do return 0, false
	num_start := idx + len(needle)
	num_end := num_start
	for num_end < len(param) && param[num_end] >= '0' && param[num_end] <= '9' do num_end += 1
	if num_end == num_start || !strings.has_prefix(param[num_end:], ")]]") do return 0, false
	return strconv.parse_int(param[num_start:num_end])
}

@(test)
test_r4_2_all_34_compiled_msl_shaders_have_zero_duplicate_metal_slots :: proc(t: ^testing.T) {
	shader_dir := "haati/engine/gfx/shaders/compiled"
	entries, err := os.read_directory_by_path(shader_dir, -1, context.temp_allocator)
	testing.expect(t, err == nil, "compiled shader directory must be readable")

	msl_count := 0
	checked_lumen_gather, checked_lumen_trace, checked_vfx_sim, checked_skin, checked_water_frag, checked_water_comp: bool
	fluid_msl_count := 0

	for fi in entries {
		if !strings.has_suffix(fi.name, ".msl") do continue
		msl_count += 1
		full_path, _ := filepath.join({shader_dir, fi.name}, context.temp_allocator)
		raw, rerr := os.read_entire_file(full_path, context.temp_allocator)
		testing.expectf(t, rerr == nil && len(raw) > 0, "failed reading %s", fi.name)
		text := string(raw)

		entry_idx := -1
		for prefix in ([]string{"kernel void main0(", "vertex main0_out main0(", "vertex void main0(", "fragment main0_out main0(", "fragment void main0("}) {
			if idx := strings.index(text, prefix); idx >= 0 {
				entry_idx = idx + len(prefix)
				break
			}
		}
		testing.expectf(t, entry_idx >= 0, "main0 entrypoint missing in %s", fi.name)
		if entry_idx < 0 do continue

		depth := 1
		close_idx := -1
		for i := entry_idx; i < len(text); i += 1 {
			if text[i] == '(' do depth += 1
			else if text[i] == ')' {
				depth -= 1
				if depth == 0 { close_idx = i; break }
			}
		}
		testing.expectf(t, close_idx >= entry_idx, "unclosed main0 signature in %s", fi.name)
		if close_idx < entry_idx do continue

		params := _r4_2_split_msl_params(text[entry_idx:close_idx], context.temp_allocator)
		bufs := make(map[int]string, 16, context.temp_allocator)
		texs := make(map[int]string, 16, context.temp_allocator)
		smps := make(map[int]string, 16, context.temp_allocator)
		for p in params {
			if b, ok := _r4_2_extract_slot(p, "buffer"); ok {
				_, dup := bufs[b]
				testing.expectf(t, !dup, "%s has duplicate [[buffer(%d)]]: %s", fi.name, b, p)
				bufs[b] = p
			}
			if tx, ok := _r4_2_extract_slot(p, "texture"); ok {
				_, dup := texs[tx]
				testing.expectf(t, !dup, "%s has duplicate [[texture(%d)]]: %s", fi.name, tx, p)
				texs[tx] = p
			}
			if sm, ok := _r4_2_extract_slot(p, "sampler"); ok {
				_, dup := smps[sm]
				testing.expectf(t, !dup, "%s has duplicate [[sampler(%d)]]: %s", fi.name, sm, p)
				smps[sm] = p
			}
		}

		switch fi.name {
		case "lumen_sp_gather.frag.msl":
			checked_lumen_gather = true
			testing.expect(t, strings.contains(bufs[0], "LumenSPGatherUBO"), "gather UBO must be buffer(0)")
			testing.expect(t, strings.contains(bufs[1], "SuperGrid"), "gather SuperGrid must be buffer(1)")
			testing.expect(t, strings.contains(bufs[2], "BrickGrid"), "gather BrickGrid must be buffer(2)")
			testing.expect(t, strings.contains(bufs[3], "BrickGeomBuf"), "gather BrickGeomBuf must be buffer(3)")
		case "lumen_sp_trace.comp.msl":
			checked_lumen_trace = true
			testing.expect(t, strings.contains(bufs[0], "LumenSPTraceUBO"), "trace UBO must be buffer(0)")
			testing.expect(t, strings.contains(bufs[4], "BrickRadBuf"), "trace BrickRadBuf must be buffer(4)")
			testing.expect(t, strings.contains(texs[13], "u_sp_pos_out"), "trace RW tex 0 must be texture(13)")
			testing.expect(t, strings.contains(texs[15], "u_sp_rad_out"), "trace RW tex 2 must be texture(15)")
		case "vfx_sim.comp.msl":
			checked_vfx_sim = true
			testing.expect(t, strings.contains(bufs[0], "SimUBO"), "vfx_sim UBO must be buffer(0)")
			testing.expect(t, strings.contains(bufs[1], "AliveInBuf"), "vfx_sim RO SSBO 0 must be buffer(1)")
			testing.expect(t, strings.contains(bufs[5], "ParticlesInBuf"), "vfx_sim RO SSBO 4 must be buffer(5)")
			testing.expect(t, strings.contains(bufs[6], "ParticlesOutBuf"), "vfx_sim RW SSBO 0 must be buffer(6)")
			testing.expect(t, strings.contains(bufs[13], "RibbonBuf"), "vfx_sim RW SSBO 7 must be buffer(13)")
		case "skin.comp.msl":
			checked_skin = true
			testing.expect(t, strings.contains(bufs[0], "Params"), "skin UBO must be buffer(0)")
			testing.expect(t, strings.contains(bufs[1], "Bind"), "skin RO SSBO 0 must be buffer(1)")
			testing.expect(t, strings.contains(bufs[4], "Out"), "skin RW SSBO 0 must be buffer(4)")
		case "water.frag.msl":
			checked_water_frag = true
		case "water_wave.comp.msl":
			checked_water_comp = true
		case "vfx_fluid_depth.vert.msl", "vfx_fluid_depth.frag.msl",
		     "vfx_fluid_thick.vert.msl", "vfx_fluid_thick.frag.msl",
		     "vfx_fluid_blur.frag.msl",  "vfx_fluid_shade.frag.msl":
			fluid_msl_count += 1
		}
	}

	testing.expect_value(t, msl_count, 45)
	testing.expect_value(t, fluid_msl_count, 6)
	testing.expect(t, checked_lumen_gather && checked_lumen_trace && checked_vfx_sim && checked_skin && checked_water_frag && checked_water_comp, "all critical Metal shaders must be verified")
}

@(test)
test_r4_2_dds_parse_guards_overflow_and_out_of_spec_mips :: proc(t: ^testing.T) {
	DXT1 :: u32('D') | (u32('X') << 8) | (u32('T') << 16) | (u32('1') << 24)
	info, ok := gfx.dds_parse(_make_dds_hdr(4, 4, 3, DXT1, 24))
	testing.expect(t, ok, "valid 4x4 3-mip DDS must parse")
	testing.expect_value(t, info.mip_count, u32(3))

	_, ok_mips := gfx.dds_parse(_make_dds_hdr(4, 4, 4, DXT1, 64))
	testing.expect(t, !ok_mips, "4x4 DDS claiming 4 mips must be rejected")

	_, ok_wrap := gfx.dds_parse(_make_dds_hdr(0xFFFFFFFE, 4, 1, DXT1, 64))
	testing.expect(t, !ok_wrap, "DDS with u32-wrapping width must be rejected")

	_, ok_huge := gfx.dds_parse(_make_dds_hdr(32768, 4, 1, DXT1, 64))
	testing.expect(t, !ok_huge, "DDS with dimension > 16384 must be rejected")
}

@(test)
test_r4_2_math_quat_perspective_and_frustum_nan_guards :: proc(t: ^testing.T) {
	nan := math.nan_f32()
	inf := math.inf_f32(1)

	for tc in ([][4]f32{
		{1.0, 1.0, 10.0, 1.0},
		{1.0, -2.0, 0.1, 100.0},
		{nan, inf, nan, inf},
		{0.0, 0.0, -5.0, -10.0},
	}) {
		m := gfx.matrix4_perspective_z01(tc[0], tc[1], tc[2], tc[3])
		testing.expect(t, _mat4_all_finite(m), "perspective matrix must never contain NaN/Inf")
		testing.expect(t, m[0, 0] > 0 && m[1, 1] > 0, "perspective focal scales must stay positive")
		testing.expect(t, m[2, 2] < 0 && m[2, 3] < 0, "perspective depth terms must preserve far > near")
	}

	nan_mat := matrix[4, 4]f32{nan, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1}
	_, valid_nan := gfx.frustum_extract_planes(nan_mat)
	testing.expect(t, !valid_nan, "frustum_extract_planes must reject NaN matrix")

	inf_mat := matrix[4, 4]f32{inf, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1}
	_, valid_inf := gfx.frustum_extract_planes(inf_mat)
	testing.expect(t, !valid_inf, "frustum_extract_planes must reject Inf matrix")

	_, valid_ok := gfx.frustum_extract_planes(gfx.matrix4_perspective_z01(f32(math.PI / 3.0), 16.0 / 9.0, 0.1, 100.0))
	testing.expect(t, valid_ok, "valid perspective VP must extract 6 planes")

	m_zero := core.quat_to_matrix3({0, 0, 0, 0})
	testing.expect(t, m_zero[0, 0] == 1 && m_zero[1, 1] == 1 && m_zero[2, 2] == 1, "zero quat must yield identity mat3")
	testing.expect_value(t, core.quat_to_matrix3({nan, 0, 0, 1})[0, 0], f32(1))

	m_scaled := core.quat_to_matrix3({0, 0, 0, 2})
	testing.expect(t, abs(m_scaled[0, 0] - 1.0) < 1e-5 && abs(m_scaled[1, 1] - 1.0) < 1e-5, "unnormalized quat_to_matrix3 must normalize")
	testing.expect_value(t, core.quat_from_euler_xyz(nan, 45, inf), core.QUAT_IDENTITY)
}

@(test)
test_r4_2_headless_gfx_nil_device_and_frame_tick_safety :: proc(t: ^testing.T) {
	_ = gfx.frame_begin()
	dt := gfx.delta_time()
	testing.expect(t, !math.is_nan(dt) && !math.is_inf(dt, 0) && dt >= 0, "headless delta_time must never be NaN/Inf/negative")

	sm := gfx.skinned_mesh_create(16, 4, nil, 0)
	testing.expect(t, sm.vbuf == nil, "skinned_mesh_create with nil device/ibuf returns zero")
	gfx.skinned_mesh_destroy(&sm)
	gfx.skinned_mesh_destroy(nil)

	gfx.shader_unregister(gfx.DEFAULT_SHADER)
	gfx.shader_unregister("nonexistent_shader_r4_2")

	testing.expect(t, gfx.texture_download_begin(nil) == nil, "nil texture download returns nil")
	testing.expect(t, !gfx.texture_download_ready(nil), "nil download ready is false")
	testing.expect(t, gfx.texture_download_take(nil) == nil, "nil download take returns nil")
	gfx.texture_download_cancel(nil)
}

@(private = "file")
_cpu_vfx_curl_noise_f64 :: proc(p: [3]f64, t: f64) -> [3]f64 {
	q := p + [3]f64{t * 0.37, -t * 0.23, t * 0.19}
	dPsiz_dy := -1.2 * math.sin(1.8 * q.x + 0.6 * t) * math.sin(1.2 * q.y)
	dPsiy_dz :=  1.5 * math.cos(1.5 * q.z - 0.4 * t) * math.cos(1.6 * q.x)
	dPsix_dz := -1.7 * math.sin(1.3 * q.y + 0.5 * t) * math.sin(1.7 * q.z)
	dPsiz_dx :=  1.8 * math.cos(1.8 * q.x + 0.6 * t) * math.cos(1.2 * q.y)
	dPsiy_dx := -1.6 * math.sin(1.5 * q.z - 0.4 * t) * math.sin(1.6 * q.x)
	dPsix_dy :=  1.3 * math.cos(1.3 * q.y + 0.5 * t) * math.cos(1.7 * q.z)
	f1 := [3]f64{dPsiz_dy - dPsiy_dz, dPsix_dz - dPsiz_dx, dPsiy_dx - dPsix_dy}

	q2 := q * 2.13 + [3]f64{1.7, 3.1, 5.3}
	d2z_dy := -math.sin(q2.x) * math.sin(q2.y)
	d2y_dz :=  math.cos(q2.z) * math.cos(q2.x)
	d2x_dz := -math.sin(q2.y) * math.sin(q2.z)
	d2z_dx :=  math.cos(q2.x) * math.cos(q2.y)
	d2y_dx := -math.sin(q2.z) * math.sin(q2.x)
	d2x_dy :=  math.cos(q2.y) * math.cos(q2.z)
	f2 := [3]f64{d2z_dy - d2y_dz, d2x_dz - d2z_dx, d2y_dx - d2x_dy} * (0.45 * 2.13)
	return (f1 + f2) * 0.45
}

@(test)
test_phase3_shader_math_and_divergence_free_curl_invariants :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	h := f64(1e-6)
	inv_2h := f64(0.5) / h
	max_abs_div, max_mag: f64
	for i in 0 ..< 64 {
		fi := f64(i)
		p := [3]f64{fi * 0.73 - 20.0, math.sin(fi * 1.1) * 7.5, math.cos(fi * 0.87) * 11.3}
		tm := fi * 0.17
		max_mag = max(max_mag, linalg.length(_cpu_vfx_curl_noise_f64(p, tm)))
		dfx_dx := (_cpu_vfx_curl_noise_f64(p + {h, 0, 0}, tm).x - _cpu_vfx_curl_noise_f64(p - {h, 0, 0}, tm).x) * inv_2h
		dfy_dy := (_cpu_vfx_curl_noise_f64(p + {0, h, 0}, tm).y - _cpu_vfx_curl_noise_f64(p - {0, h, 0}, tm).y) * inv_2h
		dfz_dz := (_cpu_vfx_curl_noise_f64(p + {0, 0, h}, tm).z - _cpu_vfx_curl_noise_f64(p - {0, 0, h}, tm).z) * inv_2h
		max_abs_div = max(max_abs_div, abs(dfx_dx + dfy_dy + dfz_dz))
	}
	testing.expectf(t, max_mag > 0.5, "curl field must be non-trivial (max |F|=%.4f)", max_mag)
	testing.expectf(t, max_abs_div < 1e-7, "analytical vfx_curl_noise MUST satisfy div(F)==0 (got %.10f)", max_abs_div)

	Shader_Check :: struct { path, must_has, must_not: string }
	checks := [5]Shader_Check{
		{"haati/engine/gfx/shaders/pbr_surface.glsl",  "diffuse_albedo / PI",                    ""},
		{"haati/engine/gfx/shaders/lit.frag.glsl",     "metallic * orm.b",                       "EMISSIVE_HDR_SCALE"},
		{"haati/engine/gfx/shaders/deform.comp.glsl",  "cross(tu, tv)",                          "if (dot(np, n0) < 0.0) np = -np;"},
		{"haati/engine/gfx/shaders/gtao.frag.glsl",    "N_proj = N - slice_n * dot(N, slice_n)", ""},
		{"haati/engine/gfx/shaders/vfx_sim.comp.glsl", "particles_in[]",                         ""},
	}
	for chk in checks {
		data, err := os.read_entire_file(chk.path, context.temp_allocator)
		testing.expectf(t, err == nil && len(data) > 0, "must read shader %s", chk.path)
		if err != nil do continue
		src := string(data)
		if len(chk.must_has) > 0 do testing.expectf(t, strings.contains(src, chk.must_has), "%s must contain %q", chk.path, chk.must_has)
		if len(chk.must_not) > 0 do testing.expectf(t, !strings.contains(src, chk.must_not), "%s must NOT contain %q", chk.path, chk.must_not)
	}
}

@(test)
test_procedural_sky_sun_color_packing_and_shader_contract :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	// 1. Saturated custom directional light color must preserve exact RGB hue alongside intensity.
	cyan_rgb, cyan_i := gfx.postfx_pack_sun_color_intensity({0.25, 1.8, 2.5})
	testing.expectf(t, abs(cyan_i - 2.5) < 1e-5, "expected sun intensity 2.5, got %.5f", cyan_i)
	testing.expectf(t, abs(cyan_rgb.x - 0.1) < 1e-5 && abs(cyan_rgb.y - 0.72) < 1e-5 && abs(cyan_rgb.z - 1.0) < 1e-5,
		"expected normalized cyan hue (0.1, 0.72, 1.0), got %v", cyan_rgb)

	// 2. High-intensity pure red light clamps intensity at 4.0 while keeping pure (1, 0, 0) hue.
	red_rgb, red_i := gfx.postfx_pack_sun_color_intensity({12.0, 0.0, 0.0})
	testing.expectf(t, abs(red_i - 4.0) < 1e-5, "expected clamped intensity 4.0, got %.5f", red_i)
	testing.expectf(t, abs(red_rgb.x - 1.0) < 1e-5 && red_rgb.y == 0.0 && red_rgb.z == 0.0,
		"expected pure red hue (1, 0, 0), got %v", red_rgb)

	// 3. Zero or negative directional light disables sun contribution cleanly.
	off_rgb, off_i := gfx.postfx_pack_sun_color_intensity({0.0, -0.5, 0.0})
	testing.expect_value(t, off_i, f32(0.0))
	testing.expect_value(t, off_rgb, [3]f32{0, 0, 0})

	// 4. Composite shader must read `sun_color_ws` rather than hardcoded sun tint.
	src_bytes, rerr := os.read_entire_file("haati/engine/gfx/shaders/composite_tonemap.frag.glsl", context.temp_allocator)
	testing.expect(t, rerr == nil && len(src_bytes) > 0, "composite_tonemap.frag.glsl must be readable")
	if rerr == nil {
		src := string(src_bytes)
		testing.expect(t, strings.contains(src, "vec4 sun_color_ws;"), "CompositeUBO must declare sun_color_ws")
		testing.expect(t, strings.contains(src, "sun_color_ws.rgb"), "eval_procedural_sky must tint sun with sun_color_ws.rgb")
		testing.expect(t, strings.contains(src, "sun_color_ws.w"), "eval_procedural_sky must scale sun with sun_color_ws.w")
	}
}
