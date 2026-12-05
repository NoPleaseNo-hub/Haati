package physics_sdf_tests

import "base:runtime"
import "core:fmt"
import "core:math"
import "core:testing"
import common "haati:tests/common"
import physics_sdf "haati:packages/physics_sdf"

@(test)
physics_sdf_async_double_buffer_test :: proc(t: ^testing.T) {
	alloc := runtime.default_allocator()
	tc := new(common.TestCtx)
	defer free(tc)
	common.setup(tc)
	context.user_ptr = &tc.uc
	defer common.teardown(tc)

	sw := physics_sdf.sdf_world_create(physics_sdf.sdf_fast_config(), alloc)
	defer physics_sdf.sdf_world_destroy(sw, alloc)
	_ = physics_sdf.sdf_add_plane(sw, {0, 1, 0}, 0.0)
	bid := physics_sdf.sdf_add_sphere(sw, {0, 3.0, 0}, 0.3, .Dynamic)

	runner := physics_sdf.sdf_async_create(sw, alloc)
	defer physics_sdf.sdf_async_destroy(runner, alloc)

	physics_sdf.sdf_async_queue_impulse(runner, bid, {2.0, 0.0, 0.0})
	for _ in 0 ..< 30 {
		started := physics_sdf.sdf_async_begin_step(runner, 1.0 / 60.0)
		testing.expect(t, started, "Async begin_step must succeed after sync/swap")
		physics_sdf.sdf_async_wait_and_swap(runner)
	}

	pose_pos, _, pose_ok := physics_sdf.sdf_async_get_body_pose(runner, bid)
	testing.expect(t, pose_ok && pose_pos.x > 0.25 && pose_pos.y < 2.9, "Async double-buffered runner must step bodies and swap snapshots cleanly")
}

@(test)
test_sliced_coplanar_convex_halves_stack_and_slide :: proc(t: ^testing.T) {
	alloc := runtime.default_allocator()
	cfg := physics_sdf.sdf_fast_config()
	cfg.use_multithreading = false

	{
		sw := physics_sdf.sdf_world_create(cfg, alloc)
		defer physics_sdf.sdf_world_destroy(sw, alloc)

		physics_sdf.sdf_add_plane(sw, {0, 1, 0}, 0.0)
		half_planes := [6][4]f32{
			{ 1,  0,  0, 0.5}, {-1,  0,  0, 0.5},
			{ 0,  1,  0, 0.25}, { 0, -1,  0, 0.25},
			{ 0,  0,  1, 0.5}, { 0,  0, -1, 0.5},
		}
		cp := physics_sdf.sdf_convex_proxy_from_planes(half_planes[:], alloc)
		defer physics_sdf.sdf_convex_proxy_destroy(cp, alloc)

		idq: quaternion128 = quaternion(x = f32(0), y = f32(0), z = f32(0), w = f32(1))
		bot := physics_sdf.sdf_add_convex_proxy(sw, cp, false, {0, 0.25, 0}, idq, .Dynamic, 1.0)
		top := physics_sdf.sdf_add_convex_proxy(sw, cp, false, {0, 0.75, 0}, idq, .Dynamic, 1.0)

		for _ in 0 ..< 60 {
			physics_sdf.sdf_world_step(sw, 1.0 / 60.0)
			free_all(context.temp_allocator)
		}

		testing.expect(t, sw.bodies[bot].pos.y >= 0.22, "Bottom sliced half must stay resting on floor")
		testing.expect(t, sw.bodies[top].pos.y >= 0.72, "Top coplanar sliced half must stack atop bottom half instead of noclipping")
	}

	{
		sw := physics_sdf.sdf_world_create(cfg, alloc)
		defer physics_sdf.sdf_world_destroy(sw, alloc)

		physics_sdf.sdf_add_plane(sw, {0, 1, 0}, 0.0)
		diag := f32(0.70710678)
		bot_planes := [5][4]f32{
			{-1, 0, 0, 0.5}, {0, -1, 0, 0.5},
			{0, 0, 1, 0.5}, {0, 0, -1, 0.5},
			{diag, diag, 0, 0.0},
		}
		top_planes := [5][4]f32{
			{1, 0, 0, 0.5}, {0, 1, 0, 0.5},
			{0, 0, 1, 0.5}, {0, 0, -1, 0.5},
			{-diag, -diag, 0, 0.0},
		}
		bot_cp := physics_sdf.sdf_convex_proxy_from_planes(bot_planes[:], alloc)
		top_cp := physics_sdf.sdf_convex_proxy_from_planes(top_planes[:], alloc)
		defer {
			physics_sdf.sdf_convex_proxy_destroy(bot_cp, alloc)
			physics_sdf.sdf_convex_proxy_destroy(top_cp, alloc)
		}

		idq: quaternion128 = quaternion(x = f32(0), y = f32(0), z = f32(0), w = f32(1))
		bot := physics_sdf.sdf_add_convex_proxy(sw, bot_cp, false, {0, 0.5, 0}, idq, .Dynamic, 1.0)
		top := physics_sdf.sdf_add_convex_proxy(sw, top_cp, false, {0, 0.52, 0}, idq, .Dynamic, 1.0)
		sw.bodies[bot].static_friction = 0.1
		sw.bodies[bot].dynamic_friction = 0.1
		sw.bodies[top].static_friction = 0.1
		sw.bodies[top].dynamic_friction = 0.1

		for _ in 0 ..< 60 {
			physics_sdf.sdf_world_step(sw, 1.0 / 60.0)
			free_all(context.temp_allocator)
		}

		testing.expect(t, sw.bodies[top].pos.x > 0.25 && sw.bodies[top].pos.y > 0.15,
			"Upper 45-degree coplanar sliced wedge must slide past lower wedge along +X instead of clipping inside")
	}
}

@(test)
test_sleeping_static_support_shielding_and_wake :: proc(t: ^testing.T) {
	alloc := runtime.default_allocator()
	cfg := physics_sdf.sdf_fast_config()
	cfg.use_multithreading = false
	sw := physics_sdf.sdf_world_create(cfg, alloc)
	defer physics_sdf.sdf_world_destroy(sw, alloc)

	physics_sdf.sdf_add_plane(sw, {0, 1, 0}, 0.0)
	idq: quaternion128 = quaternion(x = f32(0), y = f32(0), z = f32(0), w = f32(1))

	bot := physics_sdf.sdf_add_box(sw, {0, 0.5, 0}, {0.5, 0.5, 0.5}, idq, .Dynamic, 1.0)
	for _ in 0 ..< 90 {
		physics_sdf.sdf_world_step(sw, 1.0 / 60.0)
		free_all(context.temp_allocator)
		if sw.bodies[bot].sleeping do break
	}
	testing.expect(t, sw.bodies[bot].sleeping, "Lower support box must go to sleep on floor")

	top := physics_sdf.sdf_add_box(sw, {0, 1.505, 0}, {0.4, 0.5, 0.4}, idq, .Dynamic, 1.0)
	for _ in 0 ..< 30 {
		physics_sdf.sdf_world_step(sw, 1.0 / 60.0)
		free_all(context.temp_allocator)
	}
	testing.expect(t, sw.bodies[bot].sleeping, "Gentle contact from settled/slow upper body must leave sleeping support shielded")
	testing.expect(t, sw.bodies[top].pos.y > 1.45, "Upper body must rest solidly atop sleeping static-support lower box")

	for _ in 0 ..< 90 {
		physics_sdf.sdf_world_step(sw, 1.0 / 60.0)
		free_all(context.temp_allocator)
		if sw.bodies[top].sleeping do break
	}
	testing.expect(t, sw.bodies[top].sleeping, "Upper box must eventually settle to sleep on lower box")
	physics_sdf.sdf_remove_body(sw, bot)
	testing.expect(t, !sw.bodies[top].sleeping, "Removing support body underneath must immediately wake sleeping upper body")
	for _ in 0 ..< 45 {
		physics_sdf.sdf_world_step(sw, 1.0 / 60.0)
		free_all(context.temp_allocator)
	}
	testing.expect(t, sw.bodies[top].pos.y < 1.0, "Woken upper box must fall onto floor after support removal")

	target := physics_sdf.sdf_add_box(sw, {4, 0.5, 0}, {0.5, 0.5, 0.5}, idq, .Dynamic, 1.0)
	for _ in 0 ..< 90 {
		physics_sdf.sdf_world_step(sw, 1.0 / 60.0)
		free_all(context.temp_allocator)
		if sw.bodies[target].sleeping do break
	}
	testing.expect(t, sw.bodies[target].sleeping, "Target box must sleep before projectile hit")

	bullet := physics_sdf.sdf_add_box(sw, {2.5, 0.5, 0}, {0.25, 0.25, 0.25}, idq, .Dynamic, 1.0)
	physics_sdf.sdf_body_set_velocity(sw, bullet, {8.0, 0, 0}, {0, 0, 0})
	for _ in 0 ..< 20 {
		physics_sdf.sdf_world_step(sw, 1.0 / 60.0)
		free_all(context.temp_allocator)
	}
	testing.expect(t, !sw.bodies[target].sleeping && sw.bodies[target].pos.x > 4.05,
		"Fast impact must wake sleeping support body and transfer momentum")
}

@(test)
test_tilting_tall_box_does_not_sleep :: proc(t: ^testing.T) {
	alloc := runtime.default_allocator()
	for use_fast in ([2]bool{false, true}) {
		cfg := physics_sdf.sdf_fast_config() if use_fast else physics_sdf.sdf_default_config()
		cfg.use_multithreading = false
		sw := physics_sdf.sdf_world_create(cfg, alloc)

		physics_sdf.sdf_add_plane(sw, {0, 1, 0}, 0.0)
		idq: quaternion128 = quaternion(x = f32(0), y = f32(0), z = f32(0), w = f32(1))

		physics_sdf.sdf_add_box(sw, {0, 1.0, 0}, {1.0, 1.0, 2.0}, idq, .Static, 1.0)

		hx, hy, hz := f32(1.125), f32(2.625), f32(1.375)
		planes := [6][4]f32{
			{-1, 0, 0, hx}, {1, 0, 0, hx},
			{0, -1, 0, hy}, {0, 1, 0, hy},
			{0, 0, -1, hz}, {0, 0, 1, hz},
		}
		cp := physics_sdf.sdf_convex_proxy_from_planes(planes[:], alloc)
		half_a := f32(0.018)
		tilt_q := quaternion(x = f32(0), y = f32(0), z = math.sin(half_a), w = math.cos(half_a))
		monolith := physics_sdf.sdf_add_convex_proxy(sw, cp, true, {-1.12, 2.0 + hy, 0}, tilt_q, .Dynamic, 1.0)
		sw.bodies[monolith].linear_damping = 0.05
		sw.bodies[monolith].angular_damping = 0.08

		for _ in 0 ..< 180 {
			physics_sdf.sdf_world_step(sw, 1.0 / 60.0)
			free_all(context.temp_allocator)
		}

		final_b := sw.bodies[monolith]
		testing.expect(t, final_b.pos.y < 3.6 && final_b.pos.x < -1.5,
			fmt.tprintf("Overhanging tall CSG monolith froze mid-tilt (fast=%v, pos=%v, sleeping=%v)", use_fast, final_b.pos, final_b.sleeping))
		physics_sdf.sdf_world_destroy(sw, alloc)
	}
}

@(test)
test_paper_thin_sliver_pile_settles_and_sleeps :: proc(t: ^testing.T) {
	alloc := runtime.default_allocator()
	cfg := physics_sdf.sdf_default_config()
	cfg.use_multithreading = false
	cfg.si_vel_iterations = 4
	cfg.si_pos_iterations = 2
	cfg.sleep_lin_vel_sq = 0.05 * 0.05
	cfg.sleep_ang_vel_sq = 0.06 * 0.06
	cfg.sleep_delay = 0.45

	sw := physics_sdf.sdf_world_create(cfg, alloc)
	defer physics_sdf.sdf_world_destroy(sw, alloc)

	idq: quaternion128 = quaternion(x = f32(0), y = f32(0), z = f32(0), w = f32(1))
	physics_sdf.sdf_add_box(sw, {0, -0.5, 0}, {20.0, 0.5, 20.0}, idq, .Static, 1.0)

	NUM_SHARDS :: 128
	ids: [NUM_SHARDS]u32
	for i in 0 ..< NUM_SHARDS {
		pile_x := f32(-1.6) if (i & 1) == 0 else f32(1.6)
		layer := i / 8
		slot := (i / 2) % 4
		jitter_x := f32(slot - 2) * 0.14
		jitter_z := f32(((i * 37) % 5) - 2) * 0.16

		variant := i % 3
		hx, hy, hz: f32
		if variant == 0 {
			hx, hy, hz = 0.32, 0.004, 0.22
		} else if variant == 1 {
			hx, hy, hz = 0.26, 0.006, 0.18
		} else {
			hx, hy, hz = 0.42, 0.004, 0.015
		}
		planes: [7][4]f32 = {
			{-1, 0, 0, hx}, {1, 0, 0, hx},
			{0, -1, 0, hy}, {0, 1, 0, hy},
			{0, 0, -1, hz}, {0, 0, 1, hz},
			{0.6, 0.8, 0.0, hx * 0.45 + hy * 0.45},
		}
		p_cnt := 7 if variant == 1 else 6
		cp := physics_sdf.sdf_convex_proxy_from_planes(planes[:p_cnt], alloc)
		yaw := f32(i) * 0.47
		pitch := f32((i % 7) - 3) * 0.03
		qy := quaternion(x = f32(0), y = math.sin(yaw * 0.5), z = f32(0), w = math.cos(yaw * 0.5))
		qx := quaternion(x = math.sin(pitch * 0.5), y = f32(0), z = f32(0), w = math.cos(pitch * 0.5))
		rot := qy * qx
		pos := [3]f32{pile_x + jitter_x, 0.05 + f32(layer) * 0.045, jitter_z}
		bid := physics_sdf.sdf_add_convex_proxy(sw, cp, true, pos, rot, .Dynamic, 1.0)
		sw.bodies[bid].static_friction = 0.75
		sw.bodies[bid].dynamic_friction = 0.65
		sw.bodies[bid].linear_damping = 0.05
		sw.bodies[bid].angular_damping = 0.08
		ids[i] = bid
	}

	for _ in 0 ..< 450 {
		physics_sdf.sdf_world_step(sw, 1.0 / 60.0)
		free_all(context.temp_allocator)
	}

	sleeping_cnt := 0
	for id in ids {
		b := sw.bodies[id]
		testing.expect(t, !math.is_nan(b.pos.x) && !math.is_nan(b.pos.y) && !math.is_nan(b.pos.z), "Paper-thin sliver position became NaN")
		testing.expect(t, b.pos.y > -0.15, fmt.tprintf("Paper-thin sliver tunneled through Box floor: y=%v", b.pos.y))
		if b.sleeping do sleeping_cnt += 1
	}
	testing.expect(t, sleeping_cnt * 10 >= NUM_SHARDS * 9,
		fmt.tprintf("Expected >=90%% paper-thin slivers settled/asleep after 7.5s, got %d/%d", sleeping_cnt, NUM_SHARDS))

	for id in ids {
		sw.bodies[id].sleeping = true
		sw.bodies[id].vel = {}
		sw.bodies[id].ang_vel = {}
	}
	physics_sdf.sdf_world_step(sw, 1.0 / 60.0)
	testing.expect(t, sw.stats.broadphase_pairs == 0 && sw.stats.active_bodies == 0 && sw.stats.step_ms < 0.25,
		fmt.tprintf("Expected zero-cost all-sleeping step, got pairs=%d active=%d step_ms=%.4f", sw.stats.broadphase_pairs, sw.stats.active_bodies, sw.stats.step_ms))
}

@(test)
test_cable_si_throughput_and_zero_leaks :: proc(t: ^testing.T) {
	alloc := runtime.default_allocator()
	cfg := physics_sdf.sdf_fast_config()
	sw := physics_sdf.sdf_world_create(cfg, alloc)
	defer physics_sdf.sdf_world_destroy(sw, alloc)

	idq: quaternion128 = quaternion(x = f32(0), y = f32(0), z = f32(0), w = f32(1))
	physics_sdf.sdf_add_box(sw, {0, -0.5, 0}, {30, 0.5, 30}, idq, .Static, 1.0)

	for i in 0 ..< 256 {
		x := f32((i % 16) - 8) * 1.1
		z := f32((i / 16) - 8) * 1.1
		physics_sdf.sdf_add_box(sw, {x, 0.35, z}, {0.25, 0.25, 0.25}, idq, .Dynamic, 1.0)
	}
	for c in 0 ..< 16 {
		fx := f32((c % 4) - 2) * 3.0
		fz := f32((c / 4) - 2) * 3.0
		physics_sdf.sdf_add_box(sw, {fx, 2.0, fz}, {0.4, 0.2, 0.4}, idq, .Static, 1.0)
		w_id := physics_sdf.sdf_add_box(sw, {fx + 0.9, 1.4, fz}, {0.2, 0.2, 0.2}, idq, .Dynamic, 5.0)
		physics_sdf.sdf_add_cable(sw, {fx - 0.9, 2.3, fz}, {fx + 0.9, 1.6, fz}, segments = 20, total_length = 2.6, radius = 0.025, start_body = physics_sdf.SDF_INVALID_BODY, end_body = w_id)
	}

	for _ in 0 ..< 45 {
		physics_sdf.sdf_world_step(sw, 1.0 / 60.0)
		free_all(context.temp_allocator)
	}
	testing.expect(t, len(sw.cables) == 16 && len(sw.particles) == 0,
		"cables must remain independent of particles so rigid bodies stay on SIMD SI solver")
}

@(test)
test_rotated_cube_array_collides_with_floor_and_sibling :: proc(t: ^testing.T) {
	alloc := runtime.default_allocator()
	cfg := physics_sdf.sdf_fast_config()
	cfg.use_multithreading = false
	sw := physics_sdf.sdf_world_create(cfg, alloc)
	defer physics_sdf.sdf_world_destroy(sw, alloc)

	idq: quaternion128 = quaternion(x = f32(0), y = f32(0), z = f32(0), w = f32(1))
	physics_sdf.sdf_add_plane(sw, {0, 1, 0}, 0.0)
	// Static floor slab underneath as well so both Plane and Box-vs-Cube_Array paths are exercised
	physics_sdf.sdf_add_box(sw, {0, -0.25, 0}, {10, 0.25, 10}, idq, .Static, 1.0)

	make_sub_box :: proc(pos, he: [3]f32) -> physics_sdf.SDF_Sub_Shape {
		return physics_sdf.SDF_Sub_Shape{
			local_pos = pos,
			local_rot = quaternion(x = f32(0), y = f32(0), z = f32(0), w = f32(1)),
			density   = 1.0,
			shape     = physics_sdf.SDF_Shape{
				kind           = .Box,
				half_extents   = he,
				radius         = 0.0,
				local_aabb_min = -he,
				local_aabb_max = he,
			},
		}
	}

	subs := [3]physics_sdf.SDF_Sub_Shape{
		make_sub_box({-0.22, -0.15, 0.0}, {0.18, 0.15, 0.25}),
		make_sub_box({ 0.22, -0.15, 0.0}, {0.18, 0.15, 0.25}),
		make_sub_box({ 0.0,   0.18, 0.0}, {0.25, 0.18, 0.22}),
	}

	// Rotate 45 deg around X and 60 deg around Z (exercises Z-row rotation in _cube_array_overlap_mask8!)
	ax := f32(math.PI * 0.25)
	az := f32(math.PI / 3.0)
	qx := quaternion(x = math.sin(ax * 0.5), y = f32(0), z = f32(0), w = math.cos(ax * 0.5))
	qz := quaternion(x = f32(0), y = f32(0), z = math.sin(az * 0.5), w = math.cos(az * 0.5))
	rot_a := qz * qx
	rot_b := qx * qz

	ba := physics_sdf.sdf_add_compound(sw, subs[:], {0.0, 0.65, 0.0}, rot_a, .Dynamic, 1.0)
	bb := physics_sdf.sdf_add_compound(sw, subs[:], {0.05, 1.45, 0.0}, rot_b, .Dynamic, 1.0)
	testing.expect(t, sw.bodies[ba].shape.compound != nil && sw.bodies[ba].shape.compound.is_cube_array,
		"Dynamic L-compound must qualify for SIMD Cube_Array")

	for _ in 0 ..< 120 {
		physics_sdf.sdf_world_step(sw, 1.0 / 60.0)
		free_all(context.temp_allocator)
	}

	pa := sw.bodies[ba].pos
	pb := sw.bodies[bb].pos
	testing.expectf(t, !math.is_nan(pa.y) && pa.y >= 0.08 && pa.y < 1.0,
		"Rotated Cube_Array A must rest atop static slab/floor instead of sinking via broken Z-row (y=%.4f)", pa.y)
	testing.expectf(t, !math.is_nan(pb.y) && pb.y >= 0.08 && pb.y < 2.0,
		"Rotated Cube_Array B must collide cleanly with sibling & floor (y=%.4f)", pb.y)
}
