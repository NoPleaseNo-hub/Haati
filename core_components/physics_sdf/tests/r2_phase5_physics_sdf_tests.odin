package physics_sdf_tests

import "base:runtime"
import "core:math"
import "core:math/linalg"
import "core:testing"
import physics_sdf "haati:packages/physics_sdf"

@(test)
test_r2_5_sdf_si_kinematic_body_imparts_velocity :: proc(t: ^testing.T) {
	alloc := runtime.default_allocator()
	cfg := physics_sdf.sdf_fast_config()
	cfg.use_linearized_solver = true
	cfg.gravity = {0, 0, 0}
	sw := physics_sdf.sdf_world_create(cfg, alloc)
	defer physics_sdf.sdf_world_destroy(sw, alloc)

	kin := physics_sdf.sdf_add_box(sw, {0, 0, 0}, {0.5, 0.5, 0.5}, body_type = .Kinematic)
	dyn := physics_sdf.sdf_add_box(sw, {1.01, 0, 0}, {0.5, 0.5, 0.5}, body_type = .Dynamic)
	sw.bodies[kin].vel = {5.0, 0.0, 0.0}

	for _ in 0 ..< 8 {
		sw.bodies[kin].pos += sw.bodies[kin].vel * (1.0 / 60.0)
		physics_sdf.sdf_update_body_world_aabb(&sw.bodies[kin])
		physics_sdf.sdf_world_step(sw, 1.0 / 60.0)
	}

	testing.expect(t, sw.bodies[dyn].vel.x > 1.0, "SI solver must preserve kinematic body velocity and push contacting dynamic body")
}

@(test)
test_r2_5_sdf_move_primitives_no_tunnel_steep_slope :: proc(t: ^testing.T) {
	alloc := runtime.default_allocator()
	sw := physics_sdf.sdf_world_create(physics_sdf.sdf_fast_config(), alloc)
	defer physics_sdf.sdf_world_destroy(sw, alloc)

	// Steep 65-degree tilted infinite plane (normal.y = cos(65 deg) ~= 0.422 < max_slope_cos(45 deg) ~= 0.707)
	ramp_q := linalg.quaternion_angle_axis(f32(math.to_radians(f64(65.0))), [3]f32{0, 0, 1})
	ramp_n := physics_sdf.sdf_quat_rotate(ramp_q, {0, 1, 0})
	_ = physics_sdf.sdf_add_plane(sw, ramp_n, 0.0)

	shape := physics_sdf.SDF_Move_Shape{kind = .Capsule, radius = 0.35, half_height = 0.45, up_axis = {0, 1, 0}, skin_width = 0.02}
	pos := [3]f32{0, 2.0, 0}
	vel := [3]f32{0, -4.0, 0}

	// Step down for 1.5s; capsule must stop on and slide down the steep slope without ever tunneling through!
	for _ in 0 ..< 90 {
		vel.y -= 9.81 * (1.0 / 60.0)
		pos, _ = physics_sdf.sdf_depenetrate_shape(sw, pos, shape)
		res := physics_sdf.sdf_collide_and_slide(sw, pos, vel, shape, {max_bounces = 4, max_slope_deg = 45.0}, 1.0 / 60.0)
		pos = res.new_pos
		vel = res.new_vel
		signed_above := linalg.dot(pos, ramp_n)
		testing.expect(t, signed_above > 0.20, "Capsule sweep must NOT tunnel straight through a steep non-walkable slope")
	}
}

@(test)
test_r2_5_sdf_closest_point_degenerate_triangle_no_nan :: proc(t: ^testing.T) {
	a := [3]f32{1, 2, 3}
	cp1 := physics_sdf.sdf_closest_point_on_triangle({5, 6, 7}, a, a, a)
	testing.expect(t, !math.is_nan(cp1.x) && !math.is_nan(cp1.y) && !math.is_nan(cp1.z), "Zero-area point triangle must not return NaN")

	cp2 := physics_sdf.sdf_closest_point_on_triangle({2, 5, 0}, {0, 0, 0}, {1, 0, 0}, {2, 0, 0})
	testing.expect(t, !math.is_nan(cp2.x) && !math.is_nan(cp2.y) && !math.is_nan(cp2.z), "Collinear triangle must not return NaN")
}

@(test)
test_r2_5_sdf_compound_recompute_updates_cube_array :: proc(t: ^testing.T) {
	alloc := runtime.default_allocator()
	sw := physics_sdf.sdf_world_create(physics_sdf.sdf_fast_config(), alloc)
	defer physics_sdf.sdf_world_destroy(sw, alloc)

	box_shape := physics_sdf.SDF_Shape{
		kind           = .Box,
		half_extents   = {0.5, 0.5, 0.5},
		local_aabb_min = {-0.5, -0.5, -0.5},
		local_aabb_max = {0.5, 0.5, 0.5},
	}
	subs := []physics_sdf.SDF_Sub_Shape{
		{local_pos = {0, 0, 0}, local_rot = quaternion(x=0, y=0, z=0, w=1), density = 1.0, shape = box_shape},
		{local_pos = {2, 0, 0}, local_rot = quaternion(x=0, y=0, z=0, w=1), density = 1.0, shape = box_shape},
	}
	id := physics_sdf.sdf_add_compound(sw, subs, {0, 0, 0}, body_type = .Dynamic)
	b := &sw.bodies[id]
	testing.expect(t, b.shape.compound != nil && b.shape.compound.is_cube_array, "Compound of 2 boxes should build SIMD cube_array")

	// Shift second box further out and recompute CoM + inertia
	b.shape.compound.subs[1].local_pos.x += 4.0
	physics_sdf.sdf_recompute_body_mass_inertia(sw, id, 1.0)

	cx := transmute([8]f32)b.shape.compound.cube_cx
	testing.expect(t, abs(cx[0] - b.shape.compound.subs[0].local_pos.x) < 1e-4, "cube_cx[0] must stay synced after sdf_recompute_body_mass_inertia")
	testing.expect(t, abs(cx[1] - b.shape.compound.subs[1].local_pos.x) < 1e-4, "cube_cx[1] must stay synced after sdf_recompute_body_mass_inertia")
}

@(test)
test_r2_5_sdf_hinge_180_anti_parallel_unwinds :: proc(t: ^testing.T) {
	alloc := runtime.default_allocator()
	cfg := physics_sdf.sdf_fast_config()
	cfg.gravity = {0, 0, 0}
	sw := physics_sdf.sdf_world_create(cfg, alloc)
	defer physics_sdf.sdf_world_destroy(sw, alloc)

	a := physics_sdf.sdf_add_box(sw, {0, 0, 0}, {0.5, 0.5, 0.5}, body_type = .Dynamic)
	// Start rotated 180 degrees around X so body_a's local Z axis points to -Z (anti-parallel to world +Z)
	sw.bodies[a].rot = linalg.quaternion_angle_axis(f32(math.PI), [3]f32{1, 0, 0})
	sw.bodies[a].prev_rot = sw.bodies[a].rot
	_ = physics_sdf.sdf_add_hinge_joint(sw, a, physics_sdf.SDF_INVALID_BODY, {0, 0, 0}, {0, 0, 0}, {0, 0, 1}, {0, 0, 1})

	for _ in 0 ..< 20 {
		physics_sdf.sdf_world_step(sw, 1.0 / 60.0)
	}
	wa := physics_sdf.sdf_quat_rotate(sw.bodies[a].rot, {0, 0, 1})
	testing.expect(t, linalg.dot(wa, [3]f32{0, 0, 1}) > 0.5, "180-degree anti-parallel hinge axis must unwind instead of deadlocking")
}

@(test)
test_r2_7_sparse_voxel64_carve_and_clip_standalone :: proc(t: ^testing.T) {
	// Behavioral check: sparse 64^3 SDF_Test_Voxel64 init -> carve -> clip -> eval -> destroy (0 leaks).
	g := physics_sdf.sdf_test_voxel64_init_box({2.0, 0.5, 2.0}, {-2, -0.5, -2}, {2, 0.5, 2}, context.allocator)
	testing.expect(t, g != nil, "sdf_test_voxel64_init_box must return valid grid")
	defer physics_sdf.sdf_test_voxel64_destroy(g)

	v := physics_sdf.sdf_test_voxel64_view(g)
	testing.expect(t, physics_sdf.sdf_voxel64_view_valid(v), "sparse 64^3 view must be valid")

	d_inside, _ := physics_sdf.sdf_eval_voxel_grid64(v, {0, 0, 0})
	testing.expectf(t, d_inside < -0.1, "center of solid box must be inside (sd < -0.1), got %f", d_inside)

	physics_sdf.sdf_test_voxel64_carve_sphere(g, {0, 0, 0}, 0.8)
	v2 := physics_sdf.sdf_test_voxel64_view(g)
	d_carved, _ := physics_sdf.sdf_eval_voxel_grid64(v2, {0, 0, 0})
	testing.expectf(t, d_carved > 0.10, "carved sphere center must be outside (sd > 0.10), got %f", d_carved)

	physics_sdf.sdf_test_voxel64_clip_x(g, 1.0, true)
	v3 := physics_sdf.sdf_test_voxel64_view(g)
	d_clipped, _ := physics_sdf.sdf_eval_voxel_grid64(v3, {1.5, 0, 0})
	testing.expectf(t, d_clipped > 0.1, "x > 1.0 region must be clipped away (sd > 0.1), got %f", d_clipped)
}
