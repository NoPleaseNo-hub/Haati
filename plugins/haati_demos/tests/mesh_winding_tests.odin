package haati_demos_tests

import "core:math"
import "core:math/linalg"
import "core:testing"
import "haati:engine"
import pg "haati:packages/haati_demos"

// Verifies that Proving Ground's procedural calibration meshes have outward CCW
// winding matching Haati's `.Tris_Depth` pipeline (`front_face = .COUNTER_CLOCKWISE`,
// `cull_mode = .BACK`). Inverted CW winding causes the front hemisphere to be
// back-face culled so close-up cameras see the concave inside back wall, which
// then fails `u_world_sdf_near` visibility checks (`wall_vis = 0`).
@(test)
test_pg_uv_sphere_outward_ccw_winding :: proc(t: ^testing.T) {
	verts, inds := pg.pg_build_uv_sphere(64, 32, context.temp_allocator)
	testing.expect(t, len(verts) > 0 && len(inds) > 0 && len(inds) % 3 == 0, "UV sphere must emit valid triangles")

	signed_vol_6: f64 = 0
	tri_count := 0
	for i := 0; i < len(inds); i += 3 {
		v0 := verts[inds[i + 0]]
		v1 := verts[inds[i + 1]]
		v2 := verts[inds[i + 2]]

		e1 := v1.position - v0.position
		e2 := v2.position - v0.position
		face_cross := linalg.cross(e1, e2)
		area2 := linalg.length(face_cross)
		if area2 <= 1e-7 do continue
		tri_count += 1

		avg_n := linalg.normalize0(v0.normal + v1.normal + v2.normal)
		testing.expectf(
			t,
			linalg.dot(face_cross, avg_n) > 0,
			"UV sphere triangle %d has inward (CW) winding; front hemisphere would be back-face culled",
			i / 3,
		)

		centroid := (v0.position + v1.position + v2.position) / 3.0
		testing.expectf(
			t,
			linalg.dot(face_cross, centroid) > 0,
			"UV sphere triangle %d face normal points inward toward sphere center",
			i / 3,
		)

		signed_vol_6 += f64(linalg.dot(v0.position, linalg.cross(v1.position, v2.position)))
	}

	testing.expect(t, tri_count > 3000, "64x32 UV sphere must have >3000 non-degenerate triangles")

	// Exact volume of radius-0.5 sphere is (4/3) * pi * 0.5^3 = pi/6 ~= 0.5236 (positive iff outward CCW).
	vol := signed_vol_6 / 6.0
	expected_vol := f64(math.PI) / 6.0
	testing.expectf(
		t,
		vol > 0.50 && abs(vol - expected_vol) < 0.01,
		"UV sphere signed volume must be positive ~%.4f (outward CCW), got %.4f",
		expected_vol, vol,
	)

	testing.expect(
		t,
		engine.mesh_detect_ellipsoid_shape(verts[:], {-0.5, -0.5, -0.5}, {0.5, 0.5, 0.5}),
		"Proving Ground UV sphere must classify as ellipsoid SDF",
	)
}

@(test)
test_pg_beveled_crate_outward_ccw_winding :: proc(t: ^testing.T) {
	verts, inds := pg.pg_build_beveled_crate(context.temp_allocator)
	testing.expect(t, len(verts) > 0 && len(inds) > 0 && len(inds) % 3 == 0, "Beveled crate must emit valid triangles")

	signed_vol_6: f64 = 0
	for i := 0; i < len(inds); i += 3 {
		v0 := verts[inds[i + 0]]
		v1 := verts[inds[i + 1]]
		v2 := verts[inds[i + 2]]

		face_cross := linalg.cross(v1.position - v0.position, v2.position - v0.position)
		if linalg.length(face_cross) <= 1e-7 do continue

		avg_n := linalg.normalize0(v0.normal + v1.normal + v2.normal)
		testing.expectf(
			t,
			linalg.dot(face_cross, avg_n) > 0,
			"Beveled crate triangle %d has inward (CW) winding",
			i / 3,
		)
		signed_vol_6 += f64(linalg.dot(v0.position, linalg.cross(v1.position, v2.position)))
	}

	vol := signed_vol_6 / 6.0
	testing.expectf(t, vol > 0.80, "Beveled crate signed volume must be positive ~0.95 (outward CCW), got %.4f", vol)
}
