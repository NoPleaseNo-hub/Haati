package cad_csg_tests

import "base:runtime"
import "core:math"
import "core:testing"
import cad_csg "haati:packages/cad_csg"

@(test)
test_r2_5_csg_convex_far_from_origin_beyond_2048m :: proc(t: ^testing.T) {
	alloc := runtime.default_allocator()
	far_center := [3]f32{5000.0, 120.0, -4000.0}
	hull, ok := cad_csg.csg_make_primitive_convex(.Box, far_center, {2.0, 2.0, 2.0}, alloc = alloc)
	defer cad_csg.convex_destroy(&hull)

	testing.expect(t, ok, "Box convex at (5000, 120, -4000) beyond ±2048m must NOT be annihilated")
	testing.expect(t, abs(hull.volume - 8.0) < 0.05, "Far-from-origin 2x2x2 box volume must equal 8.0")
	testing.expect(t, abs(hull.centroid.x - 5000.0) < 0.05, "Far-from-origin centroid.x must be 5000")
	testing.expect(t, abs(hull.centroid.z - (-4000.0)) < 0.05, "Far-from-origin centroid.z must be -4000")

	faces := make([dynamic]cad_csg.CSG_Face_Poly, 0, 8, context.temp_allocator)
	cad_csg.convex_extract_faces(hull, &faces, context.temp_allocator)
	testing.expect(t, len(faces) == 6, "Far-from-origin box must extract all 6 valid faces")
}

@(test)
test_r2_5_csg_convex_touches_rejects_coplanar_separated :: proc(t: ^testing.T) {
	alloc := runtime.default_allocator()
	// Two hulls sharing the plane y = 0 (opposing normals {0,1,0} and {0,-1,0}, pa.dist + pb.dist == 0)
	// whose AABBs overlap in X via a diagonal slant, yet whose convex bodies are strictly separated!
	// Even simpler: Box A on y in [-1, 0], x in [0, 1], z in [0, 1],
	// Box B on y in [0, 1], x in [1.02, 2.02], z in [0, 1], tested with touch_eps = 0.01 (gap = 0.02 > touch_eps)
	// wait: AABB overlap check uses touch_eps = 0.01 so gap 0.02 rejects at AABB.
	// Use two triangular prisms sharing y = 0 whose AABBs DO overlap on [0, 1]x[0, 1],
	// separated by plane x + z = 0.8 (A has x+z <= 0.6, B has x+z >= 1.2):
	make_tri_prism :: proc(y0, y1: f32, v0, v1, v2: [2]f32, alloc: runtime.Allocator) -> cad_csg.CSG_Convex {
		h := cad_csg.CSG_Convex{planes = make([dynamic]cad_csg.CSG_Plane, 0, 6, alloc)}
		append(&h.planes,
			cad_csg.CSG_Plane{normal = {0, 1, 0}, dist = y1},
			cad_csg.CSG_Plane{normal = {0, -1, 0}, dist = -y0},
		)
		pts := [3][2]f32{v0, v1, v2}
		for i in 0 ..< 3 {
			a := pts[i]
			b := pts[(i + 1) % 3]
			e := b - a
			n2 := [2]f32{e.y, -e.x}
			nl := math.sqrt(n2.x * n2.x + n2.y * n2.y)
			n3 := [3]f32{n2.x / nl, 0, n2.y / nl}
			d := n3.x * a.x + n3.z * a.y
			append(&h.planes, cad_csg.CSG_Plane{normal = n3, dist = d})
		}
		_ = cad_csg.convex_rebuild_bounds_and_prune(&h, true)
		return h
	}

	// Lower-left triangle in [0, 0.7]x[0, 0.7] on y in [-1, 0]
	a := make_tri_prism(-1.0, 0.0, {0, 0}, {0, 0.7}, {0.7, 0}, alloc)
	defer cad_csg.convex_destroy(&a)
	// Upper-right triangle in [0.5, 1.2]x[0.5, 1.2] on y in [0, 1] -> AABBs overlap on [0.5,0.7]x[0.5,0.7],
	// share coplanar opposing plane y=0, YET hypotenuse separation is > 0.2m!
	b := make_tri_prism(0.0, 1.0, {1.2, 1.2}, {1.2, 0.5}, {0.5, 1.2}, alloc)
	defer cad_csg.convex_destroy(&b)

	testing.expect(t, !cad_csg.convex_touches(a, b, 0.04), "Coplanar opposing planes with separated faces must NOT report convex_touches")

	// Touching pair stacked vertically at y = 0 must still return true
	c, cok := cad_csg.csg_make_primitive_convex(.Box, {0, 0.5, 0}, {1, 1, 1}, alloc = alloc)
	defer cad_csg.convex_destroy(&c)
	d, dok := cad_csg.csg_make_primitive_convex(.Box, {0, -0.5, 0}, {1, 1, 1}, alloc = alloc)
	defer cad_csg.convex_destroy(&d)
	testing.expect(t, cok && dok && cad_csg.convex_touches(c, d, 0.04), "Genuinely touching boxes must return true")
}
