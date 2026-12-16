package tests

import "core:math"
import "core:math/linalg"
import "core:testing"
import "../engine"
import gfx "haati:engine/gfx"

// =============================================================================
// SPHERE / ELLIPSOID WORLD SDF & PROBE VISIBILITY TRUTH TESTS
// =============================================================================
// Verifies the root-cause fix for reflective spheres turning pitch-black when the
// camera moves inside the `u_world_sdf_near` (`8.64m`) cascade:
//   1. `mesh_detect_ellipsoid_shape` classifies UV spheres & ellipsoids as `true`,
//      and cubes/cylinders as `false`.
//   2. `SDF_OBB` (`center_pad.w = 1.0`) evaluates exact sphere/ellipsoid distance &
//      gradient across scalar, analytical, and 8-wide SIMD paths (never protruding
//      solid 1x1x1 cube corners around spheres).
//   3. Mirror of GLSL `eval_probe_sdf_vis` + `eval_sdf_segment_vis` produces >= 0.90
//      visibility across 100% of the front hemisphere (incl. 45-deg corners & bottom
//      above the pedestal) at both close and far distances, while still returning 0.0
//      through a real 0.40m room-divider wall.

@(private = "file")
_test_smoothstep :: proc(e0, e1, x: f32) -> f32 {
	t := clamp((x - e0) / max(e1 - e0, f32(1e-6)), f32(0.0), f32(1.0))
	return t * t * (3.0 - 2.0 * t)
}

@(private = "file")
_test_sdf_segment_vis :: proc(p0, p1: [3]f32) -> f32 {
	seg := p1 - p0
	seg_len := linalg.length(seg)
	if seg_len <= 0.25 do return 1.0
	dir := seg / seg_len
	near_step := max(engine.WORLD_SDF_NEAR_STEP, f32(0.14))
	t := max(near_step * 0.70, f32(0.14))
	t_end := seg_len - 0.18
	min_d := f32(100.0)
	for _ in 0 ..< 12 {
		if t >= t_end do break
		d := engine.world_sdf_query_distance(p0 + dir * t)
		min_d = min(min_d, d)
		if d <= -0.05 do return 0.0
		t += clamp(d * 0.85, f32(0.14), f32(1.20))
	}
	return _test_smoothstep(-0.04, 0.06, min_d)
}

@(private = "file")
_test_probe_sdf_vis :: proc(world_pos, n, cam_pos, probe_pos: [3]f32) -> f32 {
	to_cam := cam_pos - world_pos
	cam_dist := linalg.length(to_cam)
	v_cam := to_cam / max(cam_dist, f32(1e-6))

	cam_step := min(cam_dist * 0.45, f32(0.35))
	p_cam := world_pos + v_cam * cam_step
	p_air := p_cam + n * 0.06
	if engine.world_sdf_query_distance(p_air) < engine.world_sdf_query_distance(p_cam) {
		p_air = p_cam
	}

	direct_vis := _test_sdf_segment_vis(p_air, probe_pos)
	if direct_vis >= 0.90 do return direct_vis

	to_p := probe_pos - p_air
	dist := linalg.length(to_p)
	if dist <= 0.25 do return 1.0
	dir := to_p / dist

	up_ref := abs(dir.y) < 0.9 ? [3]f32{0, 1, 0} : [3]f32{1, 0, 0}
	t_horiz := linalg.normalize0(linalg.cross(dir, up_ref))
	t_vert := linalg.normalize0(linalg.cross(t_horiz, dir))
	if t_vert.y < 0.0 do t_vert = -t_vert

	extra_cam := min(cam_dist * 0.45, f32(0.60))
	cand := [5][3]f32{
		p_air + {0, 0.95, 0},
		p_air + t_horiz * 0.95,
		p_air - t_horiz * 0.95,
		p_air + t_vert * 1.35,
		p_air + v_cam * extra_cam + {0, 0.85, 0},
	}
	for k in 0 ..< 5 {
		cand_air := _test_smoothstep(-0.02, 0.10, engine.world_sdf_query_distance(cand[k]))
		if cand_air > 0.05 {
			v_leg1 := _test_sdf_segment_vis(p_air, cand[k])
			if v_leg1 > 0.05 {
				v_leg2 := _test_sdf_segment_vis(cand[k], probe_pos)
				direct_vis = max(direct_vis, min(cand_air, min(v_leg1, v_leg2)))
				if direct_vis >= 0.95 do break
			}
		}
	}
	return direct_vis
}

@(test)
test_mesh_detect_ellipsoid_shape :: proc(t: ^testing.T) {
	// 1. UV Sphere (radius 0.5) -> ellipsoid = true
	sphere_verts := make([dynamic]gfx.Vertex, 0, 128, context.temp_allocator)
	for iy in 0 ..= 12 {
		phi := (f32(iy) / 12.0) * math.PI
		sp := math.sin(phi)
		cp := math.cos(phi)
		for ix in 0 ..< 16 {
			th := (f32(ix) / 16.0) * 2.0 * math.PI
			n := [3]f32{sp * math.cos(th), cp, sp * math.sin(th)}
			append(&sphere_verts, gfx.Vertex{position = n * 0.5, normal = n})
		}
	}
	testing.expect(
		t,
		engine.mesh_detect_ellipsoid_shape(sphere_verts[:], {-0.5, -0.5, -0.5}, {0.5, 0.5, 0.5}),
		"UV sphere must classify as ellipsoid SDF",
	)

	// 2. Non-uniform scaled ellipsoid -> ellipsoid = true
	ellip_verts := make([dynamic]gfx.Vertex, 0, len(sphere_verts), context.temp_allocator)
	for v in sphere_verts {
		ev := v
		ev.position = {v.position.x * 2.0, v.position.y * 0.6, v.position.z * 1.4}
		append(&ellip_verts, ev)
	}
	testing.expect(
		t,
		engine.mesh_detect_ellipsoid_shape(ellip_verts[:], {-1.0, -0.3, -0.7}, {1.0, 0.3, 0.7}),
		"Scaled ellipsoid must classify as ellipsoid SDF",
	)

	// 3. Cube (24 face vertices at +-0.5 corners) -> ellipsoid = false
	cube_verts := make([dynamic]gfx.Vertex, 0, 32, context.temp_allocator)
	for sx in ([2]f32{-0.5, 0.5}) {
		for sy in ([2]f32{-0.5, 0.5}) {
			for sz in ([2]f32{-0.5, 0.5}) {
				for _ in 0 ..< 3 {
					append(&cube_verts, gfx.Vertex{position = {sx, sy, sz}})
				}
			}
		}
	}
	testing.expect(
		t,
		!engine.mesh_detect_ellipsoid_shape(cube_verts[:], {-0.5, -0.5, -0.5}, {0.5, 0.5, 0.5}),
		"Cube must NOT classify as ellipsoid SDF",
	)

	// 4. Cylinder (cap rim vertices have r2 = 2.0) -> ellipsoid = false
	cyl_verts := make([dynamic]gfx.Vertex, 0, 64, context.temp_allocator)
	for y in ([2]f32{-0.5, 0.5}) {
		for ix in 0 ..< 16 {
			th := (f32(ix) / 16.0) * 2.0 * math.PI
			append(&cyl_verts, gfx.Vertex{position = {0.5 * math.cos(th), y, 0.5 * math.sin(th)}})
		}
	}
	testing.expect(
		t,
		!engine.mesh_detect_ellipsoid_shape(cyl_verts[:], {-0.5, -0.5, -0.5}, {0.5, 0.5, 0.5}),
		"Cylinder must NOT classify as ellipsoid SDF",
	)
}

@(test)
test_world_sdf_sphere_eval_and_simd_parity :: proc(t: ^testing.T) {
	defer engine.world_sdf_reset()

	sphere_obb := gfx.SDF_OBB{
		center_pad = {0, 1.45, 0, 1.0}, // shape_kind = 1.0 (sphere/ellipsoid)
		axis_x_hx  = {1, 0, 0, 0.5},
		axis_y_hy  = {0, 1, 0, 0.5},
		axis_z_hz  = {0, 0, 1, 0.5},
	}
	engine.world_sdf_set_test_primitives([]gfx.SDF_OBB{sphere_obb})

	// 45-degree corner outside the sphere (radius 0.5) yet INSIDE the 1x1x1 bounding cube:
	// distance from center = sqrt(3 * 0.35^2) = 0.6062 -> exact SDF = +0.1062m!
	p_corner := [3]f32{0.35, 1.45 + 0.35, 0.35}
	d_scalar := engine.world_sdf_eval_obb(p_corner, sphere_obb)
	d_grad, g := engine.world_sdf_eval_obb_grad(p_corner, sphere_obb)
	d_simd := engine.world_sdf_query_distance(p_corner)
	expected := math.sqrt(f32(3.0 * 0.35 * 0.35)) - 0.5

	testing.expectf(t, abs(d_scalar - expected) < 1e-4, "scalar sphere SDF corner expected %.4f got %.4f", expected, d_scalar)
	testing.expectf(t, abs(d_grad - expected) < 1e-4, "grad sphere SDF corner expected %.4f got %.4f", expected, d_grad)
	testing.expectf(t, abs(d_simd - expected) < 1e-4, "SIMD sphere SDF corner expected %.4f got %.4f", expected, d_simd)
	testing.expect(t, g.x > 0.55 && g.y > 0.55 && g.z > 0.55, "sphere corner gradient must point radially outward")

	// Surface point along 45-degree diagonal must evaluate to ~0.0 (not -0.21m inside a box OBB!)
	diag := f32(0.5) / math.sqrt(f32(3.0))
	p_surf := [3]f32{diag, 1.45 + diag, diag}
	d_surf := engine.world_sdf_query_distance(p_surf)
	testing.expectf(t, abs(d_surf) < 1e-4, "sphere 45-deg surface SDF must be ~0.0, got %.4f", d_surf)
}

@(test)
test_probe_sdf_vis_no_sphere_self_occlusion_and_blocks_walls :: proc(t: ^testing.T) {
	defer engine.world_sdf_reset()

	// Reproduce exact D0_Hero_Probe_Alcove layout (spheres + pedestals + alcove walls + probe behind spheres).
	ax :: f32(8.0)
	az :: f32(-1.5)
	probe_pos := [3]f32{ax, 2.2, az - 0.5}

	obbs := make([dynamic]gfx.SDF_OBB, 0, 12, context.temp_allocator)
	// Alcove BackWall, WestWall, EastWall, Roof, Floor
	append(&obbs,
		gfx.SDF_OBB{center_pad = {ax, 2.5, az - 5.0, 0}, axis_x_hx = {1, 0, 0, 7.0}, axis_y_hy = {0, 1, 0, 2.5}, axis_z_hz = {0, 0, 1, 0.2}},
		gfx.SDF_OBB{center_pad = {ax - 6.8, 2.5, az, 0}, axis_x_hx = {1, 0, 0, 0.2}, axis_y_hy = {0, 1, 0, 2.5}, axis_z_hz = {0, 0, 1, 5.2}},
		gfx.SDF_OBB{center_pad = {ax + 6.8, 2.5, az, 0}, axis_x_hx = {1, 0, 0, 0.2}, axis_y_hy = {0, 1, 0, 2.5}, axis_z_hz = {0, 0, 1, 5.2}},
		gfx.SDF_OBB{center_pad = {ax, 5.2, az - 1.5, 0}, axis_x_hx = {1, 0, 0, 7.0}, axis_y_hy = {0, 1, 0, 0.2}, axis_z_hz = {0, 0, 1, 3.7}},
		gfx.SDF_OBB{center_pad = {ax, -0.2, az, 0},      axis_x_hx = {1, 0, 0, 10.0}, axis_y_hy = {0, 1, 0, 0.2}, axis_z_hz = {0, 0, 1, 10.0}},
	)
	// Three Hero Spheres (exact ellipsoid SDF) + Three Dark Basalt Pedestals (box OBB)
	sphere_xs := [3]f32{ax - 5.0, ax - 3.0, ax - 1.0}
	for hx in sphere_xs {
		append(&obbs,
			gfx.SDF_OBB{center_pad = {hx, 0.45, az + 1.2, 0.0}, axis_x_hx = {1, 0, 0, 0.45}, axis_y_hy = {0, 1, 0, 0.45}, axis_z_hz = {0, 0, 1, 0.45}},
			gfx.SDF_OBB{center_pad = {hx, 1.45, az + 1.2, 1.0}, axis_x_hx = {1, 0, 0, 0.50}, axis_y_hy = {0, 1, 0, 0.50}, axis_z_hz = {0, 0, 1, 0.50}},
		)
	}
	engine.world_sdf_set_test_primitives(obbs[:])

	// Test at far (13m), near-cascade entry (8m), close (2.5m), and very close (0.9m) camera positions!
	cam_positions := [4][3]f32{
		{ax - 4.0, 1.7, az + 14.2},
		{ax - 4.0, 1.7, az + 9.2},
		{ax - 4.0, 1.6, az + 3.7},
		{ax - 4.8, 1.5, az + 2.1},
	}

	// Sample directions covering center, 45-deg corners, top, rims, and bottom near the pedestal!
	sample_dirs := [13][3]f32{
		{ 0.0,  0.0,  1.0},
		{ 0.577,  0.577,  0.577},
		{-0.577,  0.577,  0.577},
		{ 0.577, -0.577,  0.577},
		{-0.577, -0.577,  0.577},
		{ 0.707,  0.0,    0.707},
		{-0.707,  0.0,    0.707},
		{ 0.0,    0.707,  0.707},
		{ 0.0,   -0.707,  0.707},
		{ 0.0,   -0.96,   0.28},
		{ 0.35,  -0.88,   0.32},
		{-0.35,  -0.88,   0.32},
		{ 0.95,   0.0,    0.31},
	}

	for cam_pos in cam_positions {
		for hx in sphere_xs {
			sc := [3]f32{hx, 1.45, az + 1.2}
			for raw_n in sample_dirs {
				n := linalg.normalize0(raw_n)
				wp := sc + n * 0.50
				// Only test front-facing points visible from `cam_pos`
				if linalg.dot(n, linalg.normalize0(cam_pos - wp)) <= 0.05 do continue
				vis := _test_probe_sdf_vis(wp, n, cam_pos, probe_pos)
				testing.expectf(
					t,
					vis >= 0.90,
					"sphere at x=%.1f n=(%.2f,%.2f,%.2f) cam_z=%.1f must NOT self-occlude probe (got vis=%.3f)",
					hx, n.x, n.y, n.z, cam_pos.z, vis,
				)
			}
		}
	}

	// Now verify a REAL 0.40m solid room-divider wall between Room B (fragment+camera) and Room A (probe)
	// is STILL 100% blocked (`vis == 0.0`) so adjacent-room probes never bleed through solid walls!
	wall_obbs := [1]gfx.SDF_OBB{
		{
			center_pad = {0, 2.5, 0.0, 0.0}, // 14m wide x 5m tall x 0.40m thick divider wall at z = 0
			axis_x_hx  = {1, 0, 0, 7.0},
			axis_y_hy  = {0, 1, 0, 2.5},
			axis_z_hz  = {0, 0, 1, 0.20},
		},
	}
	engine.world_sdf_set_test_primitives(wall_obbs[:])

	room_a_probe := [3]f32{0, 2.2, -3.0}
	room_b_cam   := [3]f32{0, 1.8,  5.0}
	wall_face_pt := [3]f32{0, 1.6,  0.20}
	prop_in_b_pt := [3]f32{0.5, 1.5, 2.0}

	vis_wall := _test_probe_sdf_vis(wall_face_pt, {0, 0, 1}, room_b_cam, room_a_probe)
	vis_prop := _test_probe_sdf_vis(prop_in_b_pt, {0, 0, 1}, room_b_cam, room_a_probe)
	testing.expectf(t, vis_wall <= 0.01, "solid 0.40m divider wall must block probe on wall face (got vis=%.3f)", vis_wall)
	testing.expectf(t, vis_prop <= 0.01, "solid 0.40m divider wall must block probe for prop in adjacent room (got vis=%.3f)", vis_prop)
}
