package tests

import "core:math"
import "core:math/linalg"
import "core:os"
import "core:strings"
import "core:testing"
import engine "haati:engine"
import gfx "haati:engine/gfx"

// =============================================================================
// CASCADE RENDERING OVERHAUL & BIT_FIELD OPTIMIZATION REGRESSION TESTS
// =============================================================================

@(private = "file")
_csm_make_cam_vp :: proc(pos, yaw_pitch: [2]f32, fov_deg: f32 = 60.0, aspect: f32 = 16.0 / 9.0) -> (vp: matrix[4, 4]f32, fwd: [3]f32) {
	yaw := yaw_pitch.x
	pitch := yaw_pitch.y
	cp := math.cos(pitch)
	fwd = linalg.normalize0([3]f32{
		math.sin(yaw) * cp,
		math.sin(pitch),
		-math.cos(yaw) * cp,
	})
	eye := [3]f32{pos.x, 2.0, pos.y}
	view := linalg.matrix4_look_at_f32(eye, eye + fwd, {0, 1, 0})
	proj := gfx.matrix4_perspective_z01(fov_deg * math.RAD_PER_DEG, aspect, 0.1, 300.0)
	return proj * view, fwd
}

@(test)
test_csm_frustum_rotation_invariance_and_texel_lock :: proc(t: ^testing.T) {
	sun_dir := linalg.normalize0([3]f32{-0.45, -0.82, -0.35})
	cam_pos := [3]f32{4.0, 2.0, -3.0}

	vp0, fwd0 := _csm_make_cam_vp({cam_pos.x, cam_pos.z}, {0.0, -0.10})
	mats0, radii0 := gfx.shadow_compute_directional_csm_frustum(sun_dir, cam_pos, fwd0, vp0, true)

	// Strictly increasing, tight frustum-fitted cascade radii
	testing.expect(t, radii0[0] > 3.0 && radii0[0] < radii0[1] && radii0[1] < radii0[2],
		"frustum-fitted CSM radii must strictly increase C0 < C1 < C2")

	// Rotating the camera across arbitrary yaw & pitch angles MUST keep every cascade's
	// bounding-sphere radius strictly invariant (constant texel_world -> zero swimming!)
	angles := [][2]f32{
		{0.35, -0.20},
		{1.10, 0.15},
		{-1.85, -0.35},
		{2.70, 0.05},
	}
	world_pt := [3]f32{6.25, 0.5, -6.75}
	for ang in angles {
		vpi, fwdi := _csm_make_cam_vp({cam_pos.x, cam_pos.z}, ang)
		matsi, radiii := gfx.shadow_compute_directional_csm_frustum(sun_dir, cam_pos, fwdi, vpi, true)
		for c in 0 ..< 3 {
			testing.expectf(t, abs(radiii[c] - radii0[c]) <= 1e-4,
				"cascade %d radius changed on camera rotation (%.4f vs %.4f) — would cause shadow shimmer!", c, radiii[c], radii0[c])
			// Fixed world point must land on the exact same sub-texel fractional offset in light XY!
			p0 := mats0[c] * [4]f32{world_pt.x, world_pt.y, world_pt.z, 1.0}
			pi := matsi[c] * [4]f32{world_pt.x, world_pt.y, world_pt.z, 1.0}
			tx0 := (p0.x * 0.5 + 0.5) * f32(gfx.SHADOW_DIR_TILE_SIZE)
			ty0 := (0.5 - p0.y * 0.5) * f32(gfx.SHADOW_DIR_TILE_SIZE)
			txi := (pi.x * 0.5 + 0.5) * f32(gfx.SHADOW_DIR_TILE_SIZE)
			tyi := (0.5 - pi.y * 0.5) * f32(gfx.SHADOW_DIR_TILE_SIZE)
			dx := abs((txi - tx0) - math.round(txi - tx0))
			dy := abs((tyi - ty0) - math.round(tyi - ty0))
			testing.expectf(t, dx < 2e-3 && dy < 2e-3,
				"cascade %d sub-texel alignment drifted under rotation (dx=%.5f, dy=%.5f)", c, dx, dy)
		}
	}

	// Moving along the light direction MUST produce smooth, monotonic light-space Z (no snapped_z steps)
	prev_z := f32(-1.0)
	for step in 0 ..< 8 {
		shifted_cam := cam_pos - sun_dir * (f32(step) * 0.004)
		vps, fwds := _csm_make_cam_vp({shifted_cam.x, shifted_cam.z}, {0.0, 0.0})
		matss, _ := gfx.shadow_compute_directional_csm_frustum(sun_dir, shifted_cam, fwds, vps, true)
		p := matss[0] * [4]f32{world_pt.x, world_pt.y, world_pt.z, 1.0}
		if step > 0 {
			dz := abs(p.z - prev_z)
			testing.expectf(t, dz < 1e-3, "light-space Z jumped discontinuously (dz=%.6f) — snapped_z regression!", dz)
		}
		prev_z = p.z
	}
}

@(test)
test_csm_frustum_full_coverage_and_overlap :: proc(t: ^testing.T) {
	sun_dir := linalg.normalize0([3]f32{-0.3, -0.9, -0.25})
	cam_pos := [3]f32{0.0, 2.0, 0.0}
	vp, fwd := _csm_make_cam_vp({0.0, 0.0}, {0.4, -0.15})
	mats, _ := gfx.shadow_compute_directional_csm_frustum(sun_dir, cam_pos, fwd, vp, true)

	inv_vp := linalg.inverse(vp)
	// Unproject near/far corners to verify every point in [0.5m, 110m] inside the frustum lands cleanly in >=1 cascade.
	ndc_pts := [][2]f32{{0, 0}, {-0.95, -0.95}, {0.95, -0.95}, {0.95, 0.95}, {-0.95, 0.95}}
	dists := []f32{0.5, 4.0, 9.0, 18.0, 27.0, 55.0, 105.0}
	for ndc in ndc_pts {
		pn := inv_vp * [4]f32{ndc.x, ndc.y, 0.0, 1.0}
		pf := inv_vp * [4]f32{ndc.x, ndc.y, 1.0, 1.0}
		p_near := pn.xyz / pn.w
		p_far  := pf.xyz / pf.w
		for d in dists {
			frac := clamp((d - 0.1) / (300.0 - 0.1), 0.0, 1.0)
			wp := p_near + (p_far - p_near) * frac
			covered := false
			for c in 0 ..< 3 {
				clip := mats[c] * [4]f32{wp.x, wp.y, wp.z, 1.0}
				uvx := clip.x * 0.5 + 0.5
				uvy := 0.5 - clip.y * 0.5
				if uvx > 0.005 && uvx < 0.995 && uvy > 0.005 && uvy < 0.995 && clip.z > 0.0 && clip.z < 1.0 {
					covered = true
					break
				}
			}
			testing.expectf(t, covered, "frustum point at dist=%.1fm ndc=(%.2f,%.2f) missed all 3 CSM cascades!", d, ndc.x, ndc.y)
		}
	}
}

@(test)
test_shadow_bitfield_culling_and_brick_coord_packing :: proc(t: ^testing.T) {
	// 1. Verify Brick_Coord_XY bit_field matches std430 GLSL `(bx & 0xFFFF) | ((by & 0xFFFF) << 16)` bit-for-bit,
	//    and Brick_Rad is packed to 48 bytes fp16 (half VRAM & bandwidth vs 96-byte fp32).
	testing.expect(t, size_of(gfx.Brick_Coord_XY) == 4, "Brick_Coord_XY must be 4 bytes")
	testing.expect(t, size_of(gfx.Brick_Geom) == 48, "Brick_Geom must stay 48 bytes std430")
	testing.expect(t, size_of(gfx.Brick_Rad) == 48, "Brick_Rad must be 48 bytes fp16-packed std430")
	bc := gfx.Brick_Coord_XY{bx = 123, by = 45}
	raw_u32 := transmute(u32)bc
	expected := u32(123) | (u32(45) << 16)
	testing.expectf(t, raw_u32 == expected, "Brick_Coord_XY bit layout mismatch: got 0x%08x expected 0x%08x", raw_u32, expected)

	// 2. Verify single-pass shadow_eval_caster_csm_mask produces accurate 3-bit cascade masks.
	sun_dir := linalg.normalize0([3]f32{0.0, -1.0, 0.0})
	cam_pos := [3]f32{0.0, 2.0, 0.0}
	vp, fwd := _csm_make_cam_vp({0.0, 0.0}, {0.0, 0.0})
	cam_planes, has_cam := gfx.frustum_extract_planes(vp)
	testing.expect(t, has_cam, "camera frustum extraction must succeed")

	mats, _ := gfx.shadow_compute_directional_csm_frustum(sun_dir, cam_pos, fwd, vp, true)
	csm_planes: [3][6][4]f32
	csm_has: [3]bool
	for c in 0 ..< 3 {
		csm_planes[c], csm_has[c] = gfx.frustum_extract_planes(mats[c])
	}
	min_r := [3]f32{0.008, 0.025, 0.085}

	// Near 1m boulder right in front of camera (z = -5m): visible in C0, C1, C2
	mask_near := gfx.shadow_eval_caster_csm_mask({0, 1, -5}, 1.0, csm_planes, csm_has, min_r, true, cam_planes, sun_dir)
	testing.expectf(t, (mask_near & 1) != 0, "near boulder at -5m must be visible in Cascade 0 (mask=0x%x)", mask_near)

	// Micro-debris (r = 0.015m) at -5m: visible in C0 (>0.008m), culled in C1 (<0.025m) and C2 (<0.085m)
	mask_micro := gfx.shadow_eval_caster_csm_mask({0, 1, -5}, 0.015, csm_planes, csm_has, min_r, true, cam_planes, sun_dir)
	testing.expectf(t, mask_micro == 0x1, "micro-debris (r=1.5cm) must only draw in C0 (got mask=0x%x)", mask_micro)

	// Far 2m tower at -65m: culled from C0, visible in C2
	mask_far := gfx.shadow_eval_caster_csm_mask({0, 2, -65}, 2.0, csm_planes, csm_has, min_r, true, cam_planes, sun_dir)
	testing.expectf(t, (mask_far & 1) == 0 && (mask_far & 4) != 0, "far tower at -65m should be in C2, not C0 (mask=0x%x)", mask_far)

	// Caster 200m behind camera with overhead sun (cannot cast shadow into frustum): culled completely (mask == 0)
	mask_behind := gfx.shadow_eval_caster_csm_mask({0, 1, 200}, 1.0, csm_planes, csm_has, min_r, true, cam_planes, sun_dir)
	testing.expectf(t, mask_behind == 0, "object 200m behind camera must cull to 0 (mask=0x%x)", mask_behind)
}

@(test)
test_cascade_shader_artifacts_and_invariants :: proc(t: ^testing.T) {
	// Verify all active GI + PBR shaders (Screen-Probe Lumen & Cascaded SDFGI) have valid compiled SPIR-V & MSL.
	names := []string{
		"lit.frag",
		"composite_tonemap.frag",
		"lumen_sp_trace.comp",
		"lumen_sp_gather.frag",
		"sdfgi_update.comp",
		"sdfgi_apply.frag",
	}
	for name in names {
		spv_path := strings.concatenate({"haati/engine/gfx/shaders/compiled/", name, ".spv"}, context.temp_allocator)
		msl_path := strings.concatenate({"haati/engine/gfx/shaders/compiled/", name, ".msl"}, context.temp_allocator)
		spv_bytes, err_spv := os.read_entire_file(spv_path, context.temp_allocator)
		msl_bytes, err_msl := os.read_entire_file(msl_path, context.temp_allocator)
		testing.expectf(t, err_spv == nil && len(spv_bytes) >= 20, "missing compiled SPIR-V for %s", name)
		testing.expectf(t, err_msl == nil && len(msl_bytes) >= 32, "missing compiled MSL for %s", name)
		if err_spv == nil && len(spv_bytes) >= 4 {
			magic := u32(spv_bytes[0]) | (u32(spv_bytes[1]) << 8) | (u32(spv_bytes[2]) << 16) | (u32(spv_bytes[3]) << 24)
			testing.expectf(t, magic == 0x07230203, "invalid SPIR-V magic in %s: 0x%08x", name, magic)
		}
	}

	// Verify dead DDGI was completely purged from lighting_common.glsl.
	lc_bytes, err_lc := os.read_entire_file("haati/engine/gfx/shaders/lighting_common.glsl", context.temp_allocator)
	testing.expect(t, err_lc == nil && !strings.contains(string(lc_bytes), "eval_ddgi_irradiance"),
		"dead DDGI must remain removed from lighting_common.glsl")

	// Verify dead Radiance Cascades shader blobs remain deleted.
	testing.expect(t, !os.exists("haati/engine/gfx/shaders/compiled/rc_cascade.comp.spv"),
		"dead rc_cascade.comp.spv must remain deleted")
	testing.expect(t, !os.exists("haati/engine/gfx/shaders/compiled/rc_resolve.frag.spv"),
		"dead rc_resolve.frag.spv must remain deleted")
}

@(test)
test_phase2_gi_solver_modes_and_lazy_rt_invariants :: proc(t: ^testing.T) {
	// 1. GI_Solver_Mode retains only Off, Screen_Probe_Lumen, and Cascaded_SDFGI (no dead Radiance Cascades).
	testing.expectf(t, len(engine.GI_Solver_Mode) == 3,
		"expected 3 GI_Solver_Mode variants (Off, Screen_Probe_Lumen, Cascaded_SDFGI), got %d", len(engine.GI_Solver_Mode))
	testing.expect(t, int(engine.GI_Solver_Mode.Off) == 0, "GI_Solver_Mode.Off must stay 0")
	testing.expect(t, int(engine.GI_Solver_Mode.Screen_Probe_Lumen) == 1, "GI_Solver_Mode.Screen_Probe_Lumen must stay 1")
	testing.expect(t, int(engine.GI_Solver_Mode.Cascaded_SDFGI) == 2, "GI_Solver_Mode.Cascaded_SDFGI must stay 2")

	// 2. Render_Target lazy-allocation invariant: all 15 GI/AO/Screen-Probe textures start nil.
	rt: gfx.Render_Target
	testing.expect(t, rt.ao_tex == nil && rt.ao_blur_tex == nil && rt.bent_norm_tex == nil && rt.bent_norm_blur_tex == nil,
		"AO textures must start nil (lazy-allocated)")
	testing.expect(t, rt.ssgi_tex == nil && rt.ssgi_blur_tex == nil && rt.lumen_hist_tex == nil && rt.lumen_hist_next_tex == nil,
		"GI / SDFGI textures must start nil (lazy-allocated)")
	testing.expect(t, rt.sp_pos_tex == nil && rt.sp_norm_tex == nil && rt.sp_rad_tex == nil &&
		rt.sp_prev_pos_tex == nil && rt.sp_prev_norm_tex == nil && rt.sp_prev_rad_tex == nil && rt.sp_sh_tex == nil,
		"Screen-Probe Lumen textures must start nil (lazy-allocated)")
	testing.expect(t, !rt.sp_has_prev && !rt.lumen_has_history,
		"lazy GI/SP temporal history flags must start false")
}
