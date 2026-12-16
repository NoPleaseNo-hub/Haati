package motion_tests

import "core:fmt"
import "core:math"
import "core:mem"
import "core:os"
import "core:testing"

import "haati:engine"
import "haati:engine/gfx"
import "haati:engine_editor/asset_pipeline"
import motion "haati:packages/motion"
import common "haati:tests/common"

@(private = "file")
_Phase5_Worker_State :: struct {
	ticks:      u32,
	accum_time: f32,
	last_val:   f32,
}
#assert(size_of(_Phase5_Worker_State) <= motion.MOTION_RIG_STATE_BYTES)

@(private = "file")
_phase5_test_worker_rig_eval :: proc(
	entity:    engine.Transform_Handle,
	dt:        f32,
	time:      f32,
	frame:     ^motion.Control_Frame,
	pose:      ^motion.Pose_SOA,
	user_data: rawptr,
) {
	_ = entity
	_ = pose
	if frame == nil do return
	lift := motion.rig_eval_get_param(user_data, "lift_h", 0.25)
	st := motion.rig_eval_state_ptr(_Phase5_Worker_State, user_data)
	if st != nil {
		st.ticks += 1
		st.accum_time = time
		st.last_val = motion.rig_damp_f32(st.last_val, lift, 0.02, dt)
	}
	base := motion.rig_get_control_pos(frame, .Pelvis)
	motion.rig_set_control(frame, .Pelvis, {base.x, 0.95 + lift, base.z}, motion.rig_euler_deg_to_quat({0, 15, 0}), 1.0)
}

@(test)
test_phase5_rig_harmonics_math_controls_and_zero_alloc_workers :: proc(t: ^testing.T) {
	// Part A: Strict Tracking_Allocator verification on all rig_harmonics primitives & inline ctx state.
	{
		track: mem.Tracking_Allocator
		mem.tracking_allocator_init(&track, context.allocator)
		prev_alloc := context.allocator
		context.allocator = mem.tracking_allocator(&track)
		defer {
			context.allocator = prev_alloc
			testing.expectf(t, len(track.allocation_map) == 0, "rig_harmonics unit block leaked %d allocations", len(track.allocation_map))
			testing.expectf(t, len(track.bad_free_array) == 0, "rig_harmonics unit block had %d bad frees", len(track.bad_free_array))
			mem.tracking_allocator_destroy(&track)
		}

		t_pelvis, ok_p := motion.rig_control_target_from_name("Pelvis")
		t_rhand, ok_rh := motion.rig_control_target_from_name("RightHand")
		t_res, ok_res := motion.rig_control_target_from_name("Residual")
		_, ok_bad := motion.rig_control_target_from_name("Invalid_Bone_Name")
		testing.expect(t, ok_p && t_pelvis == .Pelvis)
		testing.expect(t, ok_rh && t_rhand == .Right_Hand)
		testing.expect(t, ok_res && t_res == .Residual)
		testing.expect(t, !ok_bad)

		cf := motion.control_frame_default()
		q_90y := motion.rig_euler_deg_to_quat({0, 90, 0})
		testing.expect(t, abs(q_90y.w - math.cos(f32(math.PI * 0.25))) < 1e-4, "rig_euler_deg_to_quat must produce unit 90-deg quaternion")

		motion.rig_set_control(&cf, .Left_Hand, {0.5, 1.4, 0.3}, q_90y, 1.0)
		got_pos := motion.rig_get_control_pos(&cf, .Left_Hand)
		got_rot := motion.rig_get_control_rot(&cf, .Left_Hand)
		testing.expect(t, abs(got_pos.y - 1.4) < 1e-4 && abs(got_rot.y - q_90y.y) < 1e-4)

		// Half-weight blend from current {0.5, 1.4, 0.3} toward {1.5, 1.4, 0.3}.
		motion.rig_set_control(&cf, .Left_Hand, {1.5, 1.4, 0.3}, {}, 0.5)
		testing.expect(t, abs(motion.rig_get_control_pos(&cf, .Left_Hand).x - 1.0) < 1e-4, "weight=0.5 must lerp position")
		testing.expect(t, abs(motion.rig_get_control_rot(&cf, .Left_Hand).y - q_90y.y) < 1e-4, "zero quat must preserve existing rotation")

		motion.rig_set_control_scalar(&cf, .Right_Toe, 18.5)
		testing.expect(t, abs(motion.rig_get_control_scalar(&cf, .Right_Toe) - 18.5) < 1e-4)

		// Critical exponential damp + second-order spring convergence.
		d := f32(0.0)
		d3 := [3]f32{0, 0, 0}
		sp := f32(0.0)
		sp_v := f32(0.0)
		sp3 := [3]f32{0, 0, 0}
		sp3_v := [3]f32{0, 0, 0}
		for _ in 0 ..< 120 {
			d = motion.rig_damp_f32(d, 10.0, 0.05, 1.0 / 60.0)
			d3 = motion.rig_damp_vec3(d3, {1, 2, 3}, 0.05, 1.0 / 60.0)
			motion.rig_spring_f32(&sp, &sp_v, 5.0, 220.0, 26.0, 1.0 / 60.0)
			motion.rig_spring_vec3(&sp3, &sp3_v, {2, -1, 4}, 220.0, 26.0, 1.0 / 60.0)
		}
		testing.expect(t, abs(d - 10.0) < 1e-3 && abs(d3.z - 3.0) < 1e-3)
		testing.expect(t, abs(sp - 5.0) < 1e-2 && abs(sp3.z - 4.0) < 1e-2)

		// Inline Motion_Rig_Eval_Ctx param lookup & magic guard.
		ctx := motion.Motion_Rig_Eval_Ctx{ctx_magic = motion.MOTION_RIG_CTX_MAGIC}
		p := motion.Motion_Blend_Param{name_len = u8(len("stride")), value = 2.75}
		copy(p.name_buf[:], "stride")
		params := [1]motion.Motion_Blend_Param{p}
		ctx.blend_params = params[:]
		testing.expect(t, abs(motion.rig_eval_get_param(rawptr(&ctx), "stride", 0.0) - 2.75) < 1e-5)
		testing.expect(t, abs(motion.rig_eval_get_param(rawptr(&ctx), "missing", 9.5) - 9.5) < 1e-5)

		bad_ctx := motion.Motion_Rig_Eval_Ctx{ctx_magic = 0}
		testing.expect(t, abs(motion.rig_eval_get_param(rawptr(&bad_ctx), "stride", 4.25) - 4.25) < 1e-5)

		st_ptr := motion.rig_eval_state_ptr(_Phase5_Worker_State, rawptr(&ctx))
		testing.expect(t, st_ptr != nil)
		if st_ptr != nil {
			st_ptr.ticks = 7
			testing.expect_value(t, st_ptr.ticks, u32(7))
		}
	}

	// Part B: Parallel Stage 1 `MotionPlayer` worker execution using inline `rig_eval_ctx` with zero worker allocs.
	defer free_all(context.temp_allocator)

	src_dir :: "haati/tests/fixtures/_phase5_motion_rig_eval"
	glb_path :: src_dir + "/UAL1_Standard.glb"
	_ = os.make_directory(src_dir)

	glb_bytes, rerr := os.read_entire_file("core_components/essentials/assets/meshes/characters/UAL1_Standard.glb", context.temp_allocator)
	testing.expect(t, rerr == nil && len(glb_bytes) > 0, "UAL1_Standard.glb must exist")
	if rerr != nil {
		common.remove_tree(src_dir)
		return
	}
	testing.expect(t, os.write_entire_file(glb_path, glb_bytes) == nil)

	mesh_guid: engine.Asset_GUID
	defer common.remove_tree("library")
	defer common.remove_tree(src_dir)
	defer if !engine.asset_guid_is_empty(mesh_guid) {
		engine.mesh_unload(mesh_guid)
	}
	defer engine.asset_db_shutdown()
	defer motion.motion_clip_cache_clear()

	tc := common.test_ctx_begin("")
	context.user_ptr = &tc.uc
	defer common.test_ctx_end(tc)

	asset_pipeline.asset_pipeline_init()
	engine.asset_db_init(src_dir)
	testing.expect(t, asset_pipeline.asset_pipeline_import_asset(glb_path), "UAL1_Standard.glb import must succeed")

	uid, gok := engine.asset_db_get_guid(glb_path)
	testing.expect(t, gok)
	mesh_guid = engine.Asset_GUID(uid)

	_, _, skel, skel_ok := engine.mesh_load_skeleton(mesh_guid, 0, context.temp_allocator)
	testing.expect(t, skel_ok)
	if !skel_ok do return

	skel_hash := motion.motion_compute_skeleton_hash(skel.joint_norm_hashes)
	cb: motion.Motion_Clip_Builder
	motion.motion_clip_builder_init(&cb, kind = .Control_Rig_Sequence, wrap = .Loop, sample_rate = 60.0, source_skeleton_hash = skel_hash, alloc = context.temp_allocator)
	defer motion.motion_clip_builder_destroy(&cb)
	kx := [2]engine.F_Curve_Key{{t = 0.0, value = 0.0, interp = .Linear}, {t = 1.0, value = 0.0, interp = .Linear}}
	motion.motion_clip_builder_add_track(&cb, "Pelvis_Pos_X", .Control_Float, kx[:], channel_id = u16(motion.Control_Channel_ID.Pelvis_Pos_X))
	raw_clip := motion.motion_clip_encode(&cb, context.temp_allocator)

	clip_guid := engine.asset_db_new_guid()
	_, reg_ok := motion.motion_clip_register_memory(clip_guid, raw_clip)
	testing.expect(t, reg_ok)

	PROC_NM :: "_phase5_test_worker_rig_eval"
	motion.motion_register_rig_eval_proc(PROC_NM, _phase5_test_worker_rig_eval)
	listed := motion.motion_list_rig_eval_procs(context.temp_allocator)
	found_listed := false
	for nm in listed {
		if nm == PROC_NM {
			found_listed = true
			break
		}
	}
	testing.expect(t, found_listed, "motion_list_rig_eval_procs must expose registered test proc")

	NUM_ENTS :: 4
	ents: [NUM_ENTS]engine.Transform_Handle
	for i in 0 ..< NUM_ENTS {
		ent := engine.transform_new(fmt.tprintf("HarmonicHero_%d", i))
		ents[i] = ent
		_, mf_raw := engine.transform_add_comp(ent, .MeshFilter)
		(cast(^engine.MeshFilter)mf_raw).mesh = {guid = mesh_guid, local_id = 0}
		_, _ = engine.transform_add_comp(ent, .SkinnedMeshRenderer)
		_, mp := engine.transform_get_or_add_comp(ent, motion.MotionPlayer)
		testing.expect(t, mp != nil)
		if mp == nil do return
		mp.clip = clip_guid
		mp.play_automatically = true
		motion.motion_player_set_rig_eval_proc(mp, PROC_NM)
		_ = motion.motion_player_set_blend_param(mp, "lift_h", f32(i + 1) * 0.2)
	}

	for _ in 0 ..< 3 {
		motion.motion_player_step_world(&tc.world, 1.0 / 60.0)
	}

	for i in 0 ..< NUM_ENTS {
		_, mp := engine.transform_get_comp(ents[i], motion.MotionPlayer)
		_, smr := engine.transform_get_comp(ents[i], engine.SkinnedMeshRenderer)
		testing.expect(t, mp != nil && smr != nil && smr.external_palette_frame == gfx.frame_index)
		if mp != nil {
			expected_lift := f32(i + 1) * 0.2
			testing.expectf(t, abs(mp.control_frame.pelvis_pos.y - (0.95 + expected_lift)) < 1e-4, "entity %d pelvis_pos.y expected %f, got %f", i, 0.95 + expected_lift, mp.control_frame.pelvis_pos.y)
			st := motion.rig_eval_state_ptr(_Phase5_Worker_State, rawptr(&mp.rig_eval_ctx))
			testing.expectf(t, st != nil && st.ticks == 3, "entity %d inline state ticks expected 3, got %d", i, st != nil ? st.ticks : 0)
		}
	}

	// Verify motion_player_stop stops ticking even when rig_eval_proc is bound.
	_, mp0 := engine.transform_get_comp(ents[0], motion.MotionPlayer)
	if mp0 != nil {
		motion.motion_player_stop(mp0)
		before_ticks := motion.rig_eval_state_ptr(_Phase5_Worker_State, rawptr(&mp0.rig_eval_ctx)).ticks
		motion.motion_player_step_world(&tc.world, 1.0 / 60.0)
		after_ticks := motion.rig_eval_state_ptr(_Phase5_Worker_State, rawptr(&mp0.rig_eval_ctx)).ticks
		testing.expectf(t, after_ticks == before_ticks, "motion_player_stop must halt rig_eval_proc ticks (before=%d after=%d)", before_ticks, after_ticks)
	}
}

@(private = "file")
_Phase5_Alt_State :: struct {
	sentinel: u64,
}

@(test)
test_track_b_motion_ping_pong_reverse_events_rdp_and_ctx_safety :: proc(t: ^testing.T) {
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	prev_alloc := context.allocator
	context.allocator = mem.tracking_allocator(&track)
	defer {
		context.allocator = prev_alloc
		testing.expectf(t, len(track.allocation_map) == 0, "Track B regression test leaked %d allocations", len(track.allocation_map))
		testing.expectf(t, len(track.bad_free_array) == 0, "Track B regression test had %d bad frees", len(track.bad_free_array))
		mem.tracking_allocator_destroy(&track)
	}

	// 1. Motion_Rig_Eval_Ctx: foreign pointer fails magic at offset 0; switching state type auto-zeroes state_buf.
	foreign_val: u64 = 0x123456789ABCDEF0
	testing.expect(t, motion.rig_eval_state_ptr(_Phase5_Worker_State, &foreign_val) == nil, "foreign rawptr must fail ctx_magic check at offset 0")
	ctx := motion.Motion_Rig_Eval_Ctx{ctx_magic = motion.MOTION_RIG_CTX_MAGIC}
	s1 := motion.rig_eval_state_ptr(_Phase5_Worker_State, &ctx)
	testing.expect(t, s1 != nil)
	if s1 != nil {
		s1.ticks = 42
		s2 := motion.rig_eval_state_ptr(_Phase5_Alt_State, &ctx)
		testing.expect(t, s2 != nil && s2.sentinel == 0, "switching state type must auto-zero inline state_buf")
	}

	// 2. rig_add_control_offset layers additively without clobbering existing pose.
	cf := motion.control_frame_default()
	cf.pelvis_pos = {0.2, 0.9, -0.1}
	motion.rig_add_control_offset(&cf, .Pelvis, {0.0, 0.05, 0.3}, engine.QUAT_IDENTITY, 1.0)
	testing.expect(t, abs(cf.pelvis_pos.x - 0.2) < 1e-5 && abs(cf.pelvis_pos.y - 0.95) < 1e-5 && abs(cf.pelvis_pos.z - 0.2) < 1e-5)

	// 3. Reverse .Loop wrap event collection fires events crossing 0 -> duration.
	cb: motion.Motion_Clip_Builder
	motion.motion_clip_builder_init(&cb, kind = .Skeleton_Clip, wrap = .Loop, sample_rate = 60.0, alloc = context.temp_allocator)
	defer motion.motion_clip_builder_destroy(&cb)
	ks := [2]engine.F_Curve_Key{{t = 0.0, value = 0.0, interp = .Linear}, {t = 1.0, value = 1.0, interp = .Linear}}
	motion.motion_clip_builder_add_track(&cb, "Hips", .Bone_Pos_Y, ks[:])
	motion.motion_clip_builder_add_event(&cb, "Step", 0.95, 1.0)
	motion.motion_clip_builder_add_event(&cb, "Mid", 0.50, 2.0)
	raw := motion.motion_clip_encode(&cb, context.temp_allocator)
	clip, dec_ok := motion.motion_clip_decode(raw, context.temp_allocator)
	testing.expect(t, dec_ok)
	if dec_ok {
		ev_out := make([dynamic]motion.Motion_Event_Desc, 0, 4, context.temp_allocator)
		motion.motion_clip_collect_events(&clip, 0.05, 0.90, true, &ev_out, reverse = true)
		testing.expectf(t, len(ev_out) == 1 && motion.motion_clip_event_name(&clip, ev_out[0]) == "Step", "reverse wrap must fire Step at 0.95 (got %d events)", len(ev_out))
	}

	// 4. O(N log N) fcurve_simplify_rdp simplifies 4000-sample sine wave accurately & fast.
	N :: 4000
	times := make([]f32, N, context.temp_allocator)
	vals  := make([]f32, N, context.temp_allocator)
	for i in 0 ..< N {
		tt := f32(i) / 1000.0
		times[i] = tt
		vals[i] = math.sin(tt * math.PI)
	}
	simplified := engine.fcurve_simplify_rdp(times, vals, 0.002, context.temp_allocator)
	testing.expectf(t, len(simplified) >= 4 && len(simplified) < 300, "RDP must compress 4000 sine samples cleanly, got %d keys", len(simplified))
	max_rdp_err: f32 = 0
	for i in 0 ..< N {
		ev := engine.fcurve_eval_slice(simplified, times[i], .Hold, .Hold)
		err := abs(ev - vals[i])
		if err > max_rdp_err do max_rdp_err = err
	}
	testing.expectf(t, max_rdp_err <= 0.01, "RDP simplified curve error must be <= 0.01, got %f", max_rdp_err)
}
