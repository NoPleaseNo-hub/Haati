package physics3d_tests

import "core:math/linalg"
import "core:testing"
import "haati:engine"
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

	// 2. Live SDF physics world with CharacterController3D + PhysicsJoint3D (Hinge) across 3 fixed steps.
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
	_, cc_ptr := engine.transform_add_comp(player, .CharacterController3D)
	cc := cast(^physics3d.CharacterController3D)cc_ptr
	cc.enabled = true
	cc.desired_velocity = {2, 0, 0}

	for _ in 0 ..< 3 {
		physics3d.physics_step(1.0 / 60.0)
	}
	testing.expect(t, jnt.constraint != nil, "expected live SDF Hinge joint")
	testing.expect(t, cc.character != nil, "expected live SDF Character")
	testing.expect(t, engine.pool_valid(&tc.world.transforms, engine.Handle(pendulum)), "pendulum survived physics steps")
	testing.expect(t, engine.pool_valid(&tc.world.transforms, engine.Handle(player)), "character controller survived physics steps")
}

@(test)
test_character_controller_inner_body_raycast_and_nav_bridge :: proc(t: ^testing.T) {
	tc := new(common.TestCtx)
	defer free(tc)
	common.setup(tc)
	context.user_ptr = &tc.uc
	defer common.teardown(tc)

	// Static floor on CHANNEL_SOLID_WORLD
	floor := engine.transform_new("Floor")
	engine.transform_set_world_position(floor, {0, -0.5, 0})
	_, fcol_ptr := engine.transform_add_comp(floor, .BoxCollider)
	fcol := cast(^physics3d.BoxCollider)fcol_ptr
	fcol.enabled = true
	fcol.size = {40, 1, 40}

	// Two overlapping CharacterControllers to exercise CharacterVsCharacterCollisionSimple + innerBodyShape
	c1_t := engine.transform_new("CharA")
	engine.transform_set_world_position(c1_t, {0, 0.2, 0})
	_, c1_ptr := engine.transform_add_comp(c1_t, .CharacterController3D)
	c1 := cast(^physics3d.CharacterController3D)c1_ptr
	c1.enabled = true

	c2_t := engine.transform_new("CharB")
	engine.transform_set_world_position(c2_t, {0.35, 0.2, 0})
	_, c2_ptr := engine.transform_add_comp(c2_t, .CharacterController3D)
	c2 := cast(^physics3d.CharacterController3D)c2_ptr
	c2.enabled = true

	// NavMeshAgent coupled to CharacterController3D
	agent_t := engine.transform_new("NavChar")
	engine.transform_set_world_position(agent_t, {5, 0.2, 0})
	_, acc_ptr := engine.transform_add_comp(agent_t, .CharacterController3D)
	acc := cast(^physics3d.CharacterController3D)acc_ptr
	acc.enabled = true
	_, ag_ptr := engine.transform_add_comp(agent_t, .NavMeshAgent)
	ag := cast(^engine.NavMeshAgent)ag_ptr
	ag.enabled = true

	for _ in 0 ..< 4 {
		physics3d.physics_step(1.0 / 60.0)
	}
	testing.expect(t, c1.character != nil && c2.character != nil && acc.character != nil, "characters should be live in SDF physics")

	p1 := engine.transform_world_position(c1_t)
	p2 := engine.transform_world_position(c2_t)
	testing.expectf(t, linalg.distance(p1, p2) > 0.45, "char-vs-char collision should separate overlapping capsules, got d=%.3f", linalg.distance(p1, p2))

	// Channel-filtered raycast must hit CharA innerBody on CHANNEL_CHARACTER without clobbering BodyFilter vtable
	hit_c, ok_c := physics3d.raycast_masked({-2.0, 0.9, 0}, {1, 0, 0}, 5.0, physics3d.CHANNEL_CHARACTER)
	testing.expect(t, ok_c && hit_c.owner == c1_t, "CHANNEL_CHARACTER raycast should hit CharA inner body")

	hit_w, ok_w := physics3d.raycast_masked({0, 5.0, 10.0}, {0, -1, 0}, 10.0, physics3d.CHANNEL_SOLID_WORLD, ignore_owner = c1_t)
	testing.expect(t, ok_w && hit_w.owner == floor, "ignored-owner CHANNEL_SOLID_WORLD raycast must still work after character raycast")

	// NavMeshAgent mover bridge drives CharacterController3D.desired_velocity rather than teleporting directly
	testing.expect(t, engine.nav_agent_set_destination(&tc.world, agent_t, {10, 0.2, 0}), "nav_agent_set_destination should succeed")
	engine.nav_agents_update(1.0 / 60.0)
	testing.expect(t, acc.desired_velocity.x > 1.0, "NavMeshAgent should steer CharacterController3D velocity along +X")

	// Fixed-step character pose interpolation runs safely after physics step
	physics3d.physics_interpolate_update(1.0 / 120.0)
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
