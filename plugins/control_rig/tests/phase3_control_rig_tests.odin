package control_rig_tests

import "core:math"
import "core:math/linalg"
import "core:mem"
import "core:os"
import "core:testing"
import cgltf "vendor:cgltf"

import "haati:engine"
import "haati:engine/gfx"
import "haati:engine_editor/asset_pipeline"
import crig "haati:packages/control_rig"
import motion "haati:packages/motion"
import motion_editor "haati:packages/motion/editor"
import common "haati:tests/common"

@(private = "file")
_make_synthetic_skeleton :: proc(
	names:        []string,
	parents:      []i16,
	local_pos:    [][3]f32,
	local_rot:    [][4]f32,
	alloc := context.allocator,
) -> (
	skel:  engine.Skeleton_Data,
	ibind: []matrix[4, 4]f32,
) {
	n := len(names)
	skel.parent_indices = make([]i16, n, alloc)
	copy(skel.parent_indices, parents)

	skel.topo_order = make([]u16, n, alloc)
	for i in 0 ..< n do skel.topo_order[i] = u16(i)

	skel.rest_local_pos = make([][3]f32, n, alloc)
	copy(skel.rest_local_pos, local_pos)

	skel.rest_local_rot = make([][4]f32, n, alloc)
	copy(skel.rest_local_rot, local_rot)

	skel.rest_local_scale = make([][3]f32, n, alloc)
	for i in 0 ..< n do skel.rest_local_scale[i] = {1, 1, 1}

	skel.joint_name_hashes, skel.joint_norm_hashes = engine.skeleton_build_hashes(names, alloc)

	ibind = make([]matrix[4, 4]f32, n, alloc)
	for i in 0 ..< n do ibind[i] = linalg.MATRIX4F32_IDENTITY
	return skel, ibind
}

@(private = "file")
_is_unit_quat :: proc(q: [4]f32) -> bool {
	if math.is_nan(q.x) || math.is_nan(q.y) || math.is_nan(q.z) || math.is_nan(q.w) do return false
	l2 := q.x * q.x + q.y * q.y + q.z * q.z + q.w * q.w
	return abs(l2 - 1.0) < 1e-3
}

@(private = "file")
_is_finite_vec3 :: proc(v: [3]f32) -> bool {
	return !math.is_nan(v.x) && !math.is_nan(v.y) && !math.is_nan(v.z) &&
	       !math.is_inf(v.x, 0) && !math.is_inf(v.y, 0) && !math.is_inf(v.z, 0)
}

@(test)
test_phase3_ik_math_fixes_overextension_toe_axis_and_swing_twist :: proc(t: ^testing.T) {
	// 1. Canonical shortest-arc swing_twist_decompose: negative-W twist must flip to w >= 0.
	q_tw := linalg.quaternion_angle_axis_f32(1.2, {0, 1, 0})
	q_sw := linalg.quaternion_angle_axis_f32(0.4, {1, 0, 0})
	q_neg := -(q_sw * q_tw)
	swing, twist := crig.swing_twist_decompose(q_neg, {0, 1, 0})
	testing.expect(t, twist.w >= 0.0, "swing_twist_decompose must return canonical w >= 0 shortest-arc twist")
	rebuilt := swing * twist
	dot_r := abs(rebuilt.x * q_neg.x + rebuilt.y * q_neg.y + rebuilt.z * q_neg.z + rebuilt.w * q_neg.w)
	testing.expectf(t, abs(dot_r - 1.0) < 1e-4, "swing * twist must reconstruct input quat (dot=%f)", dot_r)

	// Minimal upright humanoid with 90-deg rolled left foot rest frame + complete legs/arms.
	names := [18]string{
		"pelvis", "spine", "chest", "head",
		"thigh_l", "calf_l", "foot_l", "toe_l",
		"thigh_r", "calf_r", "foot_r", "toe_r",
		"upperarm_l", "lowerarm_l", "hand_l",
		"upperarm_r", "lowerarm_r", "hand_r",
	}
	parents := [18]i16{
		-1, 0, 1, 2,
		0, 4, 5, 6,
		0, 8, 9, 10,
		2, 12, 13,
		2, 15, 16,
	}
	pos := [18][3]f32{
		{0, 0.95, 0}, {0, 0.20, 0}, {0, 0.25, 0}, {0, 0.25, 0},
		{0.18, -0.05, 0}, {0, -0.45, 0}, {0, -0.45, 0}, {0, 0, 0.15},
		{-0.18, -0.05, 0}, {0, -0.45, 0}, {0, -0.45, 0}, {0, 0, 0.15},
		{0.20, 0.15, 0}, {0.28, 0, 0}, {0.26, 0, 0},
		{-0.20, 0.15, 0}, {-0.28, 0, 0}, {-0.26, 0, 0},
	}
	rot: [18][4]f32
	for i in 0 ..< 18 do rot[i] = engine.QUAT_IDENTITY
	// Give left foot a 90-deg rest roll around Z; undo it on toe_l so toe rest world frame matches {1,0,0} right.
	rf := linalg.quaternion_angle_axis_f32(math.PI * 0.5, {0, 0, 1})
	rtf := linalg.quaternion_angle_axis_f32(-math.PI * 0.5, {0, 0, 1})
	rot[6] = {rf.x, rf.y, rf.z, rf.w}
	rot[7] = {rtf.x, rtf.y, rtf.z, rtf.w}
	pos[7] = {0, 0, 0.15}

	skel, ibind := _make_synthetic_skeleton(names[:], parents[:], pos[:], rot[:], context.allocator)
	defer engine.skeleton_data_destroy(&skel)
	defer delete(ibind)

	st: motion.Pose_SOA_Storage
	motion.pose_soa_storage_resize(&st, 18)
	defer motion.pose_soa_storage_destroy(&st)
	pose := motion.pose_soa_storage_view(&st)

	// 2. Over-extended and collapsed foot target test (clamped_target fix).
	for target_foot in ([2][3]f32{{0.18, -1.8, 0.0}, {0.18, 0.90, 0.0}}) {
		motion.pose_soa_reset_to_rest(&pose, skel)
		cf := motion.control_frame_default()
		cf.left_foot_pos = target_foot
		ok := crig.solve_control_frame_to_pose_soa(&cf, skel, names[:], ibind, &pose, nil)
		testing.expect(t, ok, "solver must handle over-extended/collapsed target cleanly")

		apos: [18][3]f32
		arot: [18][4]f32
		ascl: [18][3]f32
		crig.fk_compute_actor_space(18, skel, pose.pos, pose.rot, pose.scale, apos[:], arot[:], ascl[:])
		for ji in 0 ..< 18 {
			testing.expect(t, _is_unit_quat(pose.rot[ji]), "joint rotation must remain valid unit quat")
			testing.expect(t, _is_finite_vec3(apos[ji]), "joint FK pos must remain finite")
		}
		if target_foot.y < 0 {
			hip_to_target := linalg.normalize0(target_foot - apos[4])
			knee_to_foot  := linalg.normalize0(apos[6] - apos[5])
			testing.expectf(t, linalg.dot(hip_to_target, knee_to_foot) > 0.98, "over-extended calf must point along clamped hip-to-target ray (dot=%f)", linalg.dot(hip_to_target, knee_to_foot))
		}
	}

	// 3. Spine/Chest/Head parent-delta inheritance when pelvis rotates +45 deg Y.
	{
		motion.pose_soa_reset_to_rest(&pose, skel)
		cf := motion.control_frame_default()
		yaw45 := linalg.quaternion_angle_axis_f32(math.PI * 0.25, {0, 1, 0})
		cf.pelvis_rot = {yaw45.x, yaw45.y, yaw45.z, yaw45.w}
		cf.look_at_target = {0, 0, 0}
		ok := crig.solve_control_frame_to_pose_soa(&cf, skel, names[:], ibind, &pose, nil)
		testing.expect(t, ok)

		apos: [18][3]f32
		arot: [18][4]f32
		ascl: [18][3]f32
		crig.fk_compute_actor_space(18, skel, pose.pos, pose.rot, pose.scale, apos[:], arot[:], ascl[:])
		for ji in ([3]int{1, 2, 3}) {
			fwd := linalg.quaternion128_mul_vector3(engine.quat_to_native(arot[ji]), [3]f32{0, 0, 1})
			testing.expectf(t, fwd.x > 0.65 && fwd.z > 0.65, "torso bone %d must inherit pelvis +45Y yaw, got fwd=%v", ji, fwd)
		}
	}

	// 4. Anatomical toe pitch on 90-deg rest-rolled foot bone.
	{
		motion.pose_soa_reset_to_rest(&pose, skel)
		cf := motion.control_frame_default()
		cf.left_toe_pitch = 0.5
		ok := crig.solve_control_frame_to_pose_soa(&cf, skel, names[:], ibind, &pose, nil)
		testing.expect(t, ok)

		apos: [18][3]f32
		arot: [18][4]f32
		ascl: [18][3]f32
		crig.fk_compute_actor_space(18, skel, pose.pos, pose.rot, pose.scale, apos[:], arot[:], ascl[:])
		toe_fwd := linalg.quaternion128_mul_vector3(engine.quat_to_native(arot[7]), [3]f32{0, 0, 1})
		// Pitch +0.5 around +X tilts +Z forward vector downward in -Y while staying in YZ sagittal plane (x ~= 0).
		testing.expectf(t, abs(toe_fwd.x) < 0.05 && toe_fwd.y < -0.4, "rolled foot toe pitch must bend cleanly in YZ plane, got %v", toe_fwd)
	}
}

@(test)
test_phase3_pose_soa_solver_threadsafe_zero_alloc :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	testing.expect(t, motion.motion_get_control_solver() != nil, "control_rig @init must register Pose_SOA control solver")

	// Prepare tracking allocator at top proc scope (never inner block scope) and isolate fixture import before counting.
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	prev_alloc := context.allocator
	context.allocator = mem.tracking_allocator(&track)
	defer {
		context.allocator = prev_alloc
		testing.expectf(t, len(track.allocation_map) == 0, "Phase 3 zero-alloc solver test leaked %d allocations", len(track.allocation_map))
		testing.expectf(t, len(track.bad_free_array) == 0, "Phase 3 zero-alloc solver test had %d bad frees", len(track.bad_free_array))
		mem.tracking_allocator_destroy(&track)
	}

	src_dir :: "haati/tests/fixtures/_phase3_zero_alloc"
	glb_path :: src_dir + "/UAL1_Standard.glb"
	_ = os.make_directory(src_dir)
	defer common.remove_tree("library")
	defer common.remove_tree(src_dir)
	defer engine.asset_db_shutdown()

	glb_bytes, rerr := os.read_entire_file("core_components/essentials/assets/meshes/characters/UAL1_Standard.glb", context.temp_allocator)
	testing.expect(t, rerr == nil && len(glb_bytes) > 0)
	if rerr != nil do return
	testing.expect(t, os.write_entire_file(glb_path, glb_bytes) == nil)

	asset_pipeline.asset_pipeline_init()
	engine.asset_db_init(src_dir)
	testing.expect(t, asset_pipeline.asset_pipeline_import_asset(glb_path))

	uid, gok := engine.asset_db_get_guid(glb_path)
	testing.expect(t, gok)
	mesh_guid := engine.Asset_GUID(uid)
	defer engine.mesh_unload(mesh_guid)

	jn, ib, skel, sok := engine.mesh_load_skeleton(mesh_guid, 0, context.allocator)
	testing.expect(t, sok && len(jn) > 10)
	if !sok do return
	defer {
		for s in jn do delete(s)
		delete(jn)
		delete(ib)
		engine.skeleton_data_destroy(&skel)
	}

	n := len(jn)
	st: motion.Pose_SOA_Storage
	motion.pose_soa_storage_resize(&st, n)
	defer motion.pose_soa_storage_destroy(&st)
	pose := motion.pose_soa_storage_view(&st)
	motion.pose_soa_reset_to_rest(&pose, skel)

	rpos: [crig.MAX_RIG_SOLVER_JOINTS][3]f32
	rrot: [crig.MAX_RIG_SOLVER_JOINTS][4]f32
	rscl: [crig.MAX_RIG_SOLVER_JOINTS][3]f32
	crig.fk_compute_actor_space(n, skel, skel.rest_local_pos, skel.rest_local_rot, skel.rest_local_scale, rpos[:n], rrot[:n], rscl[:n])
	hmap := crig.humanoid_map_from_skeleton(skel)
	metrics := crig.compute_skeleton_metrics(hmap, rpos[:n])

	lf_ji := int(hmap.slots[int(crig.Humanoid_Bone_Slot.Left_Foot)])
	lh_ji := int(hmap.slots[int(crig.Humanoid_Bone_Slot.Left_Hand)])
	testing.expect(t, hmap.valid && lf_ji >= 0 && lh_ji >= 0, "UAL1_Standard.glb must map humanoid slots cleanly")

	cf := motion.control_frame_default()
	cf.look_at_target = {0, 0, 0}
	cf.pelvis_pos = ((rpos[int(hmap.slots[int(crig.Humanoid_Bone_Slot.Pelvis)])] + {0, -0.05, 0}) - {0, metrics.ground_y, 0}) * metrics.scale_to_canon
	cf.left_foot_pos = ((rpos[lf_ji] + {0, 0.12, 0.15}) - {0, metrics.ground_y, 0}) * metrics.scale_to_canon
	cf.right_foot_pos = (rpos[int(hmap.slots[int(crig.Humanoid_Bone_Slot.Right_Foot)])] - {0, metrics.ground_y, 0}) * metrics.scale_to_canon
	// Reach inward-forward so target lies well inside upper+lower arm reach sphere from A-pose.
	cf.left_hand_pos = ((rpos[lh_ji] + {-0.18, 0.15, 0.25}) - {0, metrics.ground_y, 0}) * metrics.scale_to_canon
	cf.right_hand_pos = (rpos[int(hmap.slots[int(crig.Humanoid_Bone_Slot.Right_Hand)])] - {0, metrics.ground_y, 0}) * metrics.scale_to_canon

	// Assert strictly ZERO heap/tracking allocations inside solve_control_frame_to_pose_soa.
	allocs_before := track.total_allocation_count
	solved_ok := crig.solve_control_frame_to_pose_soa(&cf, skel, jn, ib, &pose, nil)
	allocs_after := track.total_allocation_count
	testing.expect(t, solved_ok, "solve_control_frame_to_pose_soa must succeed on UAL1_Standard")
	testing.expectf(t, allocs_after == allocs_before, "solver must do ZERO heap allocations, did %d", allocs_after - allocs_before)

	apos: [crig.MAX_RIG_SOLVER_JOINTS][3]f32
	arot: [crig.MAX_RIG_SOLVER_JOINTS][4]f32
	ascl: [crig.MAX_RIG_SOLVER_JOINTS][3]f32
	crig.fk_compute_actor_space(n, skel, pose.pos, pose.rot, pose.scale, apos[:n], arot[:n], ascl[:n])

	exp_lf := rpos[lf_ji] + {0, 0.12, 0.15}
	exp_lh := rpos[lh_ji] + {-0.18, 0.15, 0.25}
	testing.expectf(t, linalg.length(apos[lf_ji] - exp_lf) < 0.02, "left foot err=%f", linalg.length(apos[lf_ji] - exp_lf))
	testing.expectf(t, linalg.length(apos[lh_ji] - exp_lh) < 0.02, "left hand err=%f", linalg.length(apos[lh_ji] - exp_lh))
}

@(test)
test_phase3_clip_inverter_roundtrip_singularity_and_cross_rig_retarget :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	// -------------------------------------------------------------------------
	// A. Singularity Pole Safety: leg bending 45 deg -> 0 deg (straight) -> 45 deg
	// -------------------------------------------------------------------------
	{
		names := [10]string{
			"pelvis", "spine", "chest", "head",
			"thigh_l", "calf_l", "foot_l",
			"thigh_r", "calf_r", "foot_r",
		}
		parents := [10]i16{-1, 0, 1, 2, 0, 4, 5, 0, 7, 8}
		pos := [10][3]f32{
			{0, 0.95, 0}, {0, 0.2, 0}, {0, 0.2, 0}, {0, 0.25, 0},
			{0.18, -0.05, 0}, {0, -0.45, 0}, {0, -0.45, 0},
			{-0.18, -0.05, 0}, {0, -0.45, 0}, {0, -0.45, 0},
		}
		rot: [10][4]f32
		for i in 0 ..< 10 do rot[i] = engine.QUAT_IDENTITY

		skel, ibind := _make_synthetic_skeleton(names[:], parents[:], pos[:], rot[:], context.temp_allocator)

		NUM_F :: 31
		tq_keys: [4][NUM_F]engine.F_Curve_Key
		cq_keys: [4][NUM_F]engine.F_Curve_Key
		for fi in 0 ..< NUM_F {
			tt := f32(fi) / f32(NUM_F - 1)
			bend := abs(1.0 - 2.0 * tt) * 0.78539816 // 45 deg -> 0 deg straight singularity -> 45 deg
			qt := linalg.quaternion_angle_axis_f32(-bend * 0.5, {1, 0, 0})
			qc := linalg.quaternion_angle_axis_f32(bend, {1, 0, 0})
			qtv := [4]f32{qt.x, qt.y, qt.z, qt.w}
			qcv := [4]f32{qc.x, qc.y, qc.z, qc.w}
			for c in 0 ..< 4 {
				tq_keys[c][fi] = {t = tt, value = qtv[c], interp = .Linear}
				cq_keys[c][fi] = {t = tt, value = qcv[c], interp = .Linear}
			}
		}

		b: motion.Motion_Clip_Builder
		motion.motion_clip_builder_init(&b, kind = .Skeleton_Clip, wrap = .Clamp, sample_rate = 30.0, alloc = context.temp_allocator)
		ROTS := [4]motion.Motion_Target_Kind{.Bone_Rot_X, .Bone_Rot_Y, .Bone_Rot_Z, .Bone_Rot_W}
		for c in 0 ..< 4 {
			motion.motion_clip_builder_add_track(&b, "thigh_l", ROTS[c], tq_keys[c][:])
			motion.motion_clip_builder_add_track(&b, "calf_l", ROTS[c], cq_keys[c][:])
		}
		src_raw := motion.motion_clip_encode(&b, context.temp_allocator)
		src_clip, src_ok := motion.motion_clip_decode(src_raw, context.temp_allocator)
		testing.expect(t, src_ok)

		opts := crig.DEFAULT_INVERT_OPTIONS
		opts.include_residuals = false
		inv_raw, inv_ok := crig.invert_clip_to_control_rig_sequence(&src_clip, skel, names[:], ibind, opts, context.temp_allocator)
		testing.expect(t, inv_ok && len(inv_raw) > 0, "singularity leg clip inversion must succeed")
		inv_clip, dec_ok := motion.motion_clip_decode(inv_raw, context.temp_allocator)
		testing.expect(t, dec_ok && inv_clip.kind == .Control_Rig_Sequence)

		// Sample across entire duration and verify Left_Knee_Pole stays strictly forward (+Z > 0.1), never flipping 180 deg backward.
		hints := make([]u32, len(inv_clip.tracks), context.temp_allocator)
		for s in 0 ..< 31 {
			tt := f32(s) / 30.0
			cf := motion.control_frame_default()
			motion.motion_clip_sample(&inv_clip, nil, tt, hints, nil, nil, nil, &cf)
			testing.expect(t, _is_finite_vec3(cf.left_knee_pole), "knee pole must stay finite through straight singularity")
			testing.expectf(t, cf.left_knee_pole.z > 0.1, "knee pole Z must stay strictly forward (>0.1) at t=%f, got %f", tt, cf.left_knee_pole.z)
		}
	}

	// -------------------------------------------------------------------------
	// B. Real UAL1_Standard.glb Walk_Loop Roundtrip (< 0.02m via MotionPlayer)
	// -------------------------------------------------------------------------
	src_dir :: "haati/tests/fixtures/_phase3_roundtrip"
	glb_path :: src_dir + "/UAL1_Standard.glb"
	baked_path :: src_dir + "/walk_src.motion"
	_ = os.make_directory(src_dir)

	glb_bytes, rerr := os.read_entire_file("core_components/essentials/assets/meshes/characters/UAL1_Standard.glb", context.temp_allocator)
	testing.expect(t, rerr == nil && len(glb_bytes) > 0)
	if rerr != nil {
		common.remove_tree(src_dir)
		return
	}
	testing.expect(t, os.write_entire_file(glb_path, glb_bytes) == nil)

	mesh_guid: engine.Asset_GUID
	defer common.remove_tree("library")
	defer common.remove_tree(src_dir)
	defer if !engine.asset_guid_is_empty(mesh_guid) do engine.mesh_unload(mesh_guid)
	defer engine.asset_db_shutdown()
	defer motion.motion_clip_cache_clear()

	tc := common.test_ctx_begin("")
	context.user_ptr = &tc.uc
	defer common.test_ctx_end(tc)

	asset_pipeline.asset_pipeline_init()
	engine.asset_db_init(src_dir)
	testing.expect(t, asset_pipeline.asset_pipeline_import_asset(glb_path))
	uid, gok := engine.asset_db_get_guid(glb_path)
	testing.expect(t, gok)
	mesh_guid = engine.Asset_GUID(uid)

	jn, ib, skel, sok := engine.mesh_load_skeleton(mesh_guid, 0, context.temp_allocator)
	testing.expect(t, sok && len(jn) > 20)
	if !sok do return

	cgltf_opts: cgltf.options
	cdata, pres := cgltf.parse_file(cgltf_opts, glb_path)
	testing.expect(t, pres == .success && cdata != nil)
	if cdata == nil do return
	defer cgltf.free(cdata)
	testing.expect(t, cgltf.load_buffers(cgltf_opts, cdata, glb_path) == .success)

	walk_idx := 0
	for &an, ai in cdata.animations {
		if an.name != nil && string(an.name) == "Walk_Loop" {
			walk_idx = ai
			break
		}
	}
	testing.expect(t, motion_editor.bake_gltf_motion_clip(cdata, &cdata.animations[walk_idx], nil, baked_path))
	walk_raw, wrerr := os.read_entire_file(baked_path, context.temp_allocator)
	testing.expect(t, wrerr == nil && len(walk_raw) > 0)
	if wrerr != nil do return
	src_clip, src_ok := motion.motion_clip_decode(walk_raw, context.temp_allocator)
	testing.expect(t, src_ok && src_clip.duration > 0.1)

	ctrl_raw, inv_ok := crig.invert_clip_to_control_rig_sequence(&src_clip, skel, jn, ib, crig.DEFAULT_INVERT_OPTIONS, context.temp_allocator)
	testing.expect(t, inv_ok && len(ctrl_raw) > 0, "Walk_Loop inversion must succeed")
	ctrl_clip, ctrl_ok := motion.motion_clip_decode(ctrl_raw, context.temp_allocator)
	testing.expect(t, ctrl_ok && ctrl_clip.kind == .Control_Rig_Sequence && ctrl_clip.source_skeleton_hash == src_clip.source_skeleton_hash)

	ctrl_guid := engine.asset_db_new_guid()
	_, reg_ok := motion.motion_clip_register_memory(ctrl_guid, ctrl_raw)
	testing.expect(t, reg_ok)

	ent := engine.transform_new("RoundtripHero")
	_, mf_raw := engine.transform_add_comp(ent, .MeshFilter)
	(cast(^engine.MeshFilter)mf_raw).mesh = {guid = mesh_guid, local_id = 0}
	_, _ = engine.transform_add_comp(ent, .SkinnedMeshRenderer)
	_, mp := engine.transform_get_or_add_comp(ent, motion.MotionPlayer)
	testing.expect(t, mp != nil)
	if mp == nil do return
	mp.clip = ctrl_guid
	mp.play_automatically = true

	n := len(jn)
	src_bind := make([dynamic]i16, context.temp_allocator)
	motion.motion_bind_clip_to_skeleton(&src_clip, skel, &src_bind)
	src_hints := make([]u32, len(src_clip.tracks), context.temp_allocator)
	src_st: motion.Pose_SOA_Storage
	motion.pose_soa_storage_resize(&src_st, n, context.temp_allocator)
	src_pose := motion.pose_soa_storage_view(&src_st)

	src_pos := make([][3]f32, n, context.temp_allocator)
	src_rot := make([][4]f32, n, context.temp_allocator)
	src_scl := make([][3]f32, n, context.temp_allocator)
	rec_pos := make([][3]f32, n, context.temp_allocator)
	rec_rot := make([][4]f32, n, context.temp_allocator)
	rec_scl := make([][3]f32, n, context.temp_allocator)

	max_err: f32 = 0.0
	step_dt := src_clip.duration * 0.25
	for si in 0 ..< 4 {
		dt := step_dt if si > 0 else f32(0.0)
		motion.motion_player_step_world(&tc.world, dt)

		_, smr := engine.transform_get_comp(ent, engine.SkinnedMeshRenderer)
		testing.expect(t, smr != nil && smr.external_palette_frame == gfx.frame_index, "MotionPlayer Stage 3 must submit inverted palette")

		motion.pose_soa_reset_to_rest(&src_pose, skel)
		motion.motion_clip_sample(&src_clip, src_bind[:], mp.time, src_hints, &src_pose)
		crig.fk_compute_actor_space(n, skel, src_pose.pos, src_pose.rot, src_pose.scale, src_pos, src_rot, src_scl)

		rec_pose := motion.pose_soa_storage_view(&mp.runtime_pose)
		crig.fk_compute_actor_space(n, skel, rec_pose.pos, rec_pose.rot, rec_pose.scale, rec_pos, rec_rot, rec_scl)

		for ji in 0 ..< n {
			err := linalg.length(rec_pos[ji] - src_pos[ji])
			if err > max_err do max_err = err
		}
	}
	testing.expectf(t, max_err < 0.02, "UAL1_Standard Walk_Loop roundtrip max joint error must be < 0.02m, got %fm", max_err)

	// -------------------------------------------------------------------------
	// C. Cross-Skeleton Retargeting (UAL1_Standard Walk_Loop -> 1.5x Taller Mixamo)
	// -------------------------------------------------------------------------
	mix_names := [19]string{
		"mixamorig:Hips",
		"mixamorig:Spine",
		"mixamorig:Spine2",
		"mixamorig:Neck",
		"mixamorig:Head",
		"mixamorig:LeftUpLeg",
		"mixamorig:LeftLeg",
		"mixamorig:LeftFoot",
		"mixamorig:RightUpLeg",
		"mixamorig:RightLeg",
		"mixamorig:RightFoot",
		"mixamorig:LeftShoulder",
		"mixamorig:LeftArm",
		"mixamorig:LeftForeArm",
		"mixamorig:LeftHand",
		"mixamorig:RightShoulder",
		"mixamorig:RightArm",
		"mixamorig:RightForeArm",
		"mixamorig:RightHand",
	}
	mix_parents := [19]i16{
		-1, 0, 1, 2, 3,
		0, 5, 6,
		0, 8, 9,
		2, 11, 12, 13,
		2, 15, 16, 17,
	}
	// 1.5x taller character proportions with non-identity bone rest axes.
	mix_pos := [19][3]f32{
		{0, 1.425, 0}, {0, 0.25, 0}, {0, 0.35, 0}, {0, 0.25, 0}, {0, 0.20, 0},
		{0.18, -0.075, 0}, {0, -0.675, 0}, {0, -0.675, 0},
		{-0.18, -0.075, 0}, {0, -0.675, 0}, {0, -0.675, 0},
		{0.12, 0.20, 0}, {0.15, 0, 0}, {0.42, 0, 0}, {0.39, 0, 0},
		{-0.12, 0.20, 0}, {-0.15, 0, 0}, {-0.42, 0, 0}, {-0.39, 0, 0},
	}
	// Rotate clavicle / thigh rest axes to prove orientation independence across skeletons.
	rq_y := linalg.quaternion_angle_axis_f32(0.35, {0, 1, 0})
	rq_yn := linalg.quaternion_angle_axis_f32(-0.35, {0, 1, 0})
	mix_rot: [19][4]f32
	for i in 0 ..< 19 do mix_rot[i] = engine.QUAT_IDENTITY
	mix_rot[1] = {rq_y.x, rq_y.y, rq_y.z, rq_y.w}
	mix_rot[2] = {rq_yn.x, rq_yn.y, rq_yn.z, rq_yn.w}

	mix_skel, mix_ib := _make_synthetic_skeleton(mix_names[:], mix_parents[:], mix_pos[:], mix_rot[:], context.temp_allocator)
	mix_hmap := crig.humanoid_map_from_skeleton(mix_skel)
	testing.expect(t, mix_hmap.valid, "Mixamo skeleton must bind cleanly")

	mix_st: motion.Pose_SOA_Storage
	motion.pose_soa_storage_resize(&mix_st, 19, context.temp_allocator)
	mix_pose := motion.pose_soa_storage_view(&mix_st)

	ctrl_hints := make([]u32, len(ctrl_clip.tracks), context.temp_allocator)
	min_lf_z: f32 = 1e9
	max_lf_z: f32 = -1e9
	min_lf_y: f32 = 1e9

	mix_apos: [19][3]f32
	mix_arot: [19][4]f32
	mix_ascl: [19][3]f32

	for k in 0 ..< 8 {
		tt := src_clip.duration * (f32(k) / 8.0)
		motion.pose_soa_reset_to_rest(&mix_pose, mix_skel)
		cf := motion.control_frame_default()
		motion.motion_clip_sample(&ctrl_clip, nil, tt, ctrl_hints, nil, nil, nil, &cf)
		testing.expect(t, crig.solve_control_frame_to_pose_soa(&cf, mix_skel, mix_names[:], mix_ib, &mix_pose, nil), "cross-rig solve must succeed")
		crig.fk_compute_actor_space(19, mix_skel, mix_pose.pos, mix_pose.rot, mix_pose.scale, mix_apos[:], mix_arot[:], mix_ascl[:])

		for ji in 0 ..< 19 {
			testing.expect(t, _is_unit_quat(mix_pose.rot[ji]), "cross-rig joint quat must remain unit")
			testing.expect(t, _is_finite_vec3(mix_apos[ji]), "cross-rig joint pos must remain finite")
		}
		lf_p := mix_apos[int(mix_hmap.slots[int(crig.Humanoid_Bone_Slot.Left_Foot)])]
		if lf_p.z < min_lf_z do min_lf_z = lf_p.z
		if lf_p.z > max_lf_z do max_lf_z = lf_p.z
		if lf_p.y < min_lf_y do min_lf_y = lf_p.y
	}
	stride_z := max_lf_z - min_lf_z
	testing.expectf(t, stride_z > 0.20, "retargeted 1.5x Mixamo walk stride must swing Z > 0.20m, got %f", stride_z)
	testing.expectf(t, min_lf_y > -0.25 && min_lf_y < 0.35, "retargeted Mixamo foot must stay near ground plane, got min_y=%f", min_lf_y)
}
