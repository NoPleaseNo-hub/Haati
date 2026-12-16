package physics3d_tests

import "core:math/linalg"
import "core:testing"
import "haati:engine"
import hot "haati:engine/hot_api"
import "haati:engine/move"
import common "haati:tests/common"
import physics3d "haati:packages/physics3d"
import sdf "haati:packages/physics_sdf"

@(test)
test_physics3d_pose_interpolation_and_joints_controllers :: proc(t: ^testing.T) {
	// 1. Mid-step pose interpolation & >5.0m teleport snap.
	rb_dummy := physics3d.Rigidbody{
		interpolate   = true,
		has_prev_pose = true,
		prev_pos      = {0, 0, 0},
		curr_pos      = {1, 2, 2},
		prev_rot      = engine.QUAT_IDENTITY,
		curr_rot      = engine.QUAT_IDENTITY,
	}
	mid_pos, _ := physics3d.physics_interpolate_pose(&rb_dummy, 0.5)
	testing.expect(t, linalg.distance(mid_pos, [3]f32{0.5, 1, 1}) < 1e-4, "expected linear midpoint at alpha=0.5")

	rb_dummy.curr_pos = {10, 0, 0}
	snap_pos, _ := physics3d.physics_interpolate_pose(&rb_dummy, 0.5)
	testing.expect(t, linalg.distance(snap_pos, [3]f32{10, 0, 0}) < 1e-4, "expected >5m teleport snap without smearing")

	alpha := engine.fixed_interpolation_alpha()
	testing.expect(t, alpha >= 0.0 && alpha <= 1.0, "expected fixed_interpolation_alpha within [0, 1]")

	// 2. Live SDF physics world with PhysicsJoint3D (Hinge) across 3 fixed steps.
	tc := new(common.TestCtx)
	defer free(tc)
	common.setup(tc)
	context.user_ptr = &tc.uc
	defer common.teardown(tc)

	anchor := engine.transform_new("Anchor")
	engine.transform_set_world_position(anchor, {0, 5, 0})
	_, a_rb_ptr := engine.transform_add_comp(anchor, .Rigidbody)
	a_rb := cast(^physics3d.Rigidbody)a_rb_ptr
	a_rb.enabled = true
	a_rb.is_kinematic = true
	_, a_col_ptr := engine.transform_add_comp(anchor, .BoxCollider)
	a_col := cast(^physics3d.BoxCollider)a_col_ptr
	a_col.enabled = true
	a_col.size = {1, 1, 1}
	a_col.density = 1.0
	a_col.friction = 0.5

	pendulum := engine.transform_new("Pendulum")
	engine.transform_set_world_position(pendulum, {1, 4, 0})
	_, p_rb_ptr := engine.transform_add_comp(pendulum, .Rigidbody)
	p_rb := cast(^physics3d.Rigidbody)p_rb_ptr
	p_rb.enabled = true
	p_rb.use_gravity = true
	_, p_col_ptr := engine.transform_add_comp(pendulum, .BoxCollider)
	p_col := cast(^physics3d.BoxCollider)p_col_ptr
	p_col.enabled = true
	p_col.size = {0.5, 1.5, 0.5}
	p_col.density = 1.0
	p_col.friction = 0.5
	_, jnt_ptr := engine.transform_add_comp(pendulum, .PhysicsJoint3D)
	jnt := cast(^physics3d.PhysicsJoint3D)jnt_ptr
	jnt.enabled = true
	jnt.kind = .Hinge
	jnt.connected_body = engine.Ref{handle = engine.Handle(anchor)}

	player := engine.transform_new("Player")
	engine.transform_set_world_position(player, {5, 1, 0})
	shape := hot.Move_Shape{kind = .Capsule, radius = 0.35, half_height = 0.55, up_axis = {0, 1, 0}, skin_width = 0.02}

	for _ in 0 ..< 3 {
		physics3d.physics_step(1.0 / 60.0)
		p_now := engine.transform_world_position(player)
		sres := physics3d.physics_move_collide_and_slide(player, p_now, {2, 0, 0}, shape, {max_bounces = 4, max_slope_deg = 45.0}, 1.0 / 60.0)
		engine.transform_set_world_position(player, sres.new_pos)
	}
	testing.expect(t, jnt.constraint != nil, "expected live SDF Hinge joint")
	testing.expect(t, engine.transform_world_position(player).x > 5.05, "composable capsule mover should advance cleanly along +X")
	testing.expect(t, engine.pool_valid(&tc.world.transforms, engine.Handle(pendulum)), "pendulum survived physics steps")
	testing.expect(t, engine.pool_valid(&tc.world.transforms, engine.Handle(player)), "composable mover survived physics steps")
}

@(test)
test_composable_movement_primitives_and_decoupled_nav :: proc(t: ^testing.T) {
	tc := new(common.TestCtx)
	defer free(tc)
	common.setup(tc)
	context.user_ptr = &tc.uc
	defer common.teardown(tc)
	defer physics3d.physics_shutdown()

	// Static floor on CHANNEL_SOLID_WORLD (top surface at y = 0)
	floor := engine.transform_new("Floor")
	engine.transform_set_world_position(floor, {0, -0.5, 0})
	_, fcol_ptr := engine.transform_add_comp(floor, .BoxCollider)
	fcol := cast(^physics3d.BoxCollider)fcol_ptr
	fcol.enabled = true
	fcol.size = {40, 1, 40}

	// Acute corner formed by two walls meeting at x = 2, z = 2 (tests dual-plane crease slide)
	wall_x := engine.transform_new("WallX")
	engine.transform_set_world_position(wall_x, {2.5, 1.5, 0})
	_, wx_ptr := engine.transform_add_comp(wall_x, .BoxCollider)
	(cast(^physics3d.BoxCollider)wx_ptr).size = {1, 3, 10}

	wall_z := engine.transform_new("WallZ")
	engine.transform_set_world_position(wall_z, {0, 1.5, 2.5})
	_, wz_ptr := engine.transform_add_comp(wall_z, .BoxCollider)
	(cast(^physics3d.BoxCollider)wz_ptr).size = {10, 3, 1}

	// Rolling Physics Ball (Rigidbody + SphereCollider + NavMeshAgent -> must NOT wall-teleport!)
	ball_t := engine.transform_new("RollingBall")
	engine.transform_set_world_position(ball_t, {-4, 0.5, 0})
	_, bsc_ptr := engine.transform_add_comp(ball_t, .SphereCollider)
	(cast(^physics3d.SphereCollider)bsc_ptr).radius = 0.5
	_, brb_ptr := engine.transform_add_comp(ball_t, .Rigidbody)
	brb := cast(^physics3d.Rigidbody)brb_ptr
	brb.enabled = true
	brb.use_gravity = true
	_, bag_ptr := engine.transform_add_comp(ball_t, .NavMeshAgent)
	bag := cast(^engine.NavMeshAgent)bag_ptr
	bag.enabled = true

	physics3d.physics_step(1.0 / 60.0)

	// 1. Exact single-skin depenetration & floor stick (zero double-skin hover bug!)
	cap_shape := hot.Move_Shape{kind = .Capsule, radius = 0.35, half_height = 0.55, up_axis = {0, 1, 0}, skin_width = 0.02}
	dep_pos, was_pen := physics3d.physics_move_depenetrate({}, {0, 0.60, 0}, cap_shape)
	testing.expect(t, was_pen && dep_pos.y >= 0.89, "depenetrate must push overlapping capsule out of floor")

	stick_pos, stick_c := physics3d.physics_move_stick_to_surface({}, {0, 1.05, 0}, cap_shape, 0.35, 45.0)
	testing.expect(t, stick_c.hit && stick_c.walkable, "stick_to_surface must detect walkable floor")
	// Bottom of capsule = y - (half_height + radius) = y - 0.90; exact single-skin landing sits at ~0.90 (NOT 0.94!)
	testing.expectf(t, abs(stick_pos.y - 0.90) < 0.03, "stick_to_surface must snap cleanly without double-skin hover (got y=%.4f)", stick_pos.y)

	// 2. Dual-plane crease corner collide-and-slide must stay strictly outside both walls (x < 2.0 - r, z < 2.0 - r)
	corner_pos := [3]f32{1.5, 1.0, 1.5}
	sres := physics3d.physics_move_collide_and_slide({}, corner_pos, {12.0, 0, 12.0}, cap_shape, {max_bounces = 4, max_slope_deg = 45.0}, 1.0 / 60.0)
	testing.expect(t, sres.hit_wall && sres.new_pos.x < 1.67 && sres.new_pos.z < 1.67, "collide_and_slide must stop cleanly at dual-plane corner without tunneling")

	// 3. NavMeshAgent publishes desired_velocity without wall-teleporting Rigidbody, and physics_add_body_torque rolls the ball!
	pos_before_nav := engine.transform_world_position(ball_t)
	testing.expect(t, engine.nav_agent_set_destination(&tc.world, ball_t, {6, 0.5, 0}), "nav_agent_set_destination should succeed")
	engine.nav_agents_update(1.0 / 60.0)
	pos_after_nav := engine.transform_world_position(ball_t)
	testing.expect(t, linalg.distance(pos_before_nav, pos_after_nav) < 1e-4, "NavMeshAgent must NEVER silently wall-teleport a Rigidbody entity")
	des_v, has_p := engine.nav_agent_get_desired_velocity(&tc.world, ball_t)
	testing.expect(t, has_p && des_v.x > 1.0, "nav_agent_get_desired_velocity must expose +X steering velocity for custom movers")

	// Apply rolling torque driven by NavMeshAgent steering + verify velocity getter/setter
	roll_axis := linalg.cross([3]f32{0, 1, 0}, linalg.normalize0(des_v))
	physics3d.physics_add_body_torque(ball_t, roll_axis * 40.0, 1.0 / 60.0)
	_, ang_v, vok := physics3d.physics_get_body_velocity(ball_t)
	testing.expect(t, vok && linalg.length(ang_v) > 0.1, "physics_add_body_torque must spin rolling ball rigidbody")

	// 4. Pure stateless math primitives (`haati:engine/move`: coyote/jump buffer, hover spring-damper)
	js: move.Jump_Buffer_State
	testing.expect(t, !move.step_jump_timers(&js, true, false, 0.12, 0.12, 0.016), "grounded without press must not jump")
	testing.expect(t, move.step_jump_timers(&js, false, true, 0.12, 0.12, 0.05), "coyote jump within 0.12s after leaving ground must fire")
	hf := move.compute_hover_force(0.8, 1.5, 0.0, 60.0, 10.0, 200.0)
	testing.expect(t, hf > 30.0 && hf <= 200.0, "hover spring-damper must compute positive lift below rest height")
}

@(test)
test_physics3d_sleeping_writeback_and_sign_invariant_quat :: proc(t: ^testing.T) {
	tc := new(common.TestCtx)
	defer free(tc)
	common.setup(tc)
	context.user_ptr = &tc.uc
	defer common.teardown(tc)

	floor := engine.transform_new("SleepFloor")
	engine.transform_set_world_position(floor, {0, -0.5, 0})
	_, fcol_ptr := engine.transform_add_comp(floor, .BoxCollider)
	fcol := cast(^physics3d.BoxCollider)fcol_ptr
	fcol.enabled = true
	fcol.size = {20, 1, 20}

	ball := engine.transform_new("SleepBall")
	engine.transform_set_world_position(ball, {0, 0.5, 0})
	_, bcol_ptr := engine.transform_add_comp(ball, .SphereCollider)
	bcol := cast(^physics3d.SphereCollider)bcol_ptr
	bcol.enabled = true
	bcol.radius = 0.5
	_, rb_ptr := engine.transform_add_comp(ball, .Rigidbody)
	rb := cast(^physics3d.Rigidbody)rb_ptr
	rb.enabled = true
	rb.use_gravity = true
	rb.interpolate = true

	physics3d.physics_step(1.0 / 60.0)
	testing.expect(t, physics3d.is_body_valid(rb.body), "ball rigidbody must be created")

	sw := physics3d._state.world
	sid := physics3d.body_id_to_sdf(rb.body)
	testing.expect(t, sw != nil && sdf.sdf_body_is_valid(sw, sid), "SDF body must be valid")
	if sw == nil || !sdf.sdf_body_is_valid(sw, sid) do return

	// Put body to sleep cleanly after settling and step once so prev_pos == curr_pos.
	sw.bodies[sid].vel = {}
	sw.bodies[sid].ang_vel = {}
	sw.bodies[sid].sleeping = true
	physics3d.physics_step(1.0 / 60.0)
	testing.expect(t, sw.bodies[sid].sleeping, "stationary resting body should stay asleep")

	// Flipping quaternion sign (-q) represents the exact same orientation and must NOT wake the sleeping body.
	tr := engine.pool_get(&tc.world.transforms, engine.Handle(ball))
	testing.expect(t, tr != nil, "ball transform must exist")
	if tr == nil do return
	ver_before := tr._world_ver
	tr.rotation = -tr.rotation
	physics3d.physics_step(1.0 / 60.0)
	testing.expect(t, sw.bodies[sid].sleeping, "-q sign flip must not falsely wake sleeping rigidbody")

	// Settled sleeping write-back + interpolation must skip dirtying the resting transform.
	_ = ver_before
	engine.transform_world(ball)
	tr_after_sync := engine.pool_get(&tc.world.transforms, engine.Handle(ball))
	v_idle_0 := tr_after_sync._world_ver
	physics3d.physics_step(1.0 / 60.0)
	physics3d.physics_interpolate_update(1.0 / 120.0)
	testing.expect_value(t, tr_after_sync._world_ver, v_idle_0)
}

@(test)
test_r8_line_of_sight_raycast_all_and_capsule_cast :: proc(t: ^testing.T) {
	tc := new(common.TestCtx)
	defer free(tc)
	common.setup(tc)
	context.user_ptr = &tc.uc
	defer common.teardown(tc)
	defer physics3d.physics_shutdown()

	// Two static obstacles along +X: WallA at x=4, WallB at x=9
	wall_a := engine.transform_new("WallA")
	engine.transform_set_world_position(wall_a, {4, 1, 0})
	_, wa_col := engine.transform_add_comp(wall_a, .BoxCollider)
	(cast(^physics3d.BoxCollider)wa_col).size = {1, 2, 2}

	wall_b := engine.transform_new("WallB")
	engine.transform_set_world_position(wall_b, {9, 1, 0})
	_, wb_col := engine.transform_add_comp(wall_b, .BoxCollider)
	(cast(^physics3d.BoxCollider)wb_col).size = {1, 2, 2}

	physics3d.physics_step(1.0 / 60.0)

	// 1. Line of sight blocked across WallA, clear high above it
	testing.expect(t, !physics3d.raycast_line_of_sight({0, 1, 0}, {6, 1, 0}), "LOS through WallA must be blocked")
	testing.expect(t, physics3d.raycast_line_of_sight({0, 5, 0}, {12, 5, 0}), "LOS above walls must be clear")
	testing.expect(t, physics3d.raycast_line_of_sight({0, 1, 0}, {6, 1, 0}, physics3d.MASK_VISION_LOS, wall_a), "LOS ignoring WallA must be clear")

	// 2. Multi-hit `raycast_all_masked` returns [WallA, WallB] in ascending distance order
	all_hits: [4]physics3d.Raycast_Hit
	n := physics3d.raycast_all_masked({0, 1, 0}, {1, 0, 0}, 20.0, physics3d.MASK_WEAPON_TRACE, {}, all_hits[:])
	testing.expectf(t, n == 2, "raycast_all_masked must hit both WallA and WallB (got %d)", n)
	if n == 2 {
		testing.expect(t, all_hits[0].owner == wall_a && all_hits[1].owner == wall_b, "raycast_all_masked must sort hits nearest-first")
		testing.expect(t, all_hits[0].distance < all_hits[1].distance, "raycast_all_masked distances must be ascending")
	}

	// 3. `capsule_cast_masked` sweeps a vertical capsule into WallA
	chit, cok := physics3d.capsule_cast_masked({0, 0.5, 0}, {0, 1.5, 0}, 0.4, {1, 0, 0}, 10.0)
	testing.expect(t, cok && chit.owner == wall_a, "capsule_cast_masked must hit WallA")
	testing.expectf(t, abs(chit.distance - 3.1) < 0.08, "capsule_cast_masked distance to WallA front face (x=3.5, r=0.4) should be ~3.1 (got %.3f)", chit.distance)

	// 4. Trigger collider raycast with `CHANNEL_TRIGGER_SENSOR` must NOT be blocked by `_owner_effective_masks`
	trig := engine.transform_new("SensorZone")
	engine.transform_set_world_position(trig, {0, 1, 5})
	_, tr_col := engine.transform_add_comp(trig, .BoxCollider)
	tc_box := cast(^physics3d.BoxCollider)tr_col
	tc_box.size = {2, 2, 2}
	tc_box.is_trigger = true
	physics3d.physics_step(1.0 / 60.0)
	thit, tok := physics3d.raycast_masked({0, 1, 0}, {0, 0, 1}, 12.0, physics3d.CHANNEL_TRIGGER_SENSOR)
	testing.expect(t, tok && thit.owner == trig, "raycast_masked with CHANNEL_TRIGGER_SENSOR must hit trigger collider")
}
