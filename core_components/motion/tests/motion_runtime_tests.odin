package motion_tests

import "core:encoding/uuid"
import "core:fmt"
import "core:math/linalg"
import "core:mem"
import "core:os"
import "core:testing"
import cgltf "vendor:cgltf"

import "haati:engine"
import "haati:engine/gfx"
import hot "haati:engine/hot_api"
import "haati:engine_editor/asset_pipeline"
import motion "haati:packages/motion"
import motion_editor "haati:packages/motion/editor"
import common "haati:tests/common"

@(test)
test_phase2_htmot001_codec_and_corruption_guards :: proc(t: ^testing.T) {
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	prev_alloc := context.allocator
	context.allocator = mem.tracking_allocator(&track)
	defer {
		context.allocator = prev_alloc
		testing.expectf(t, len(track.allocation_map) == 0, "HTMOT001 test leaked %d allocations", len(track.allocation_map))
		testing.expectf(t, len(track.bad_free_array) == 0, "HTMOT001 test had %d bad frees", len(track.bad_free_array))
		mem.tracking_allocator_destroy(&track)
	}

	b: motion.Motion_Clip_Builder
	motion.motion_clip_builder_init(&b, kind = .Control_Rig_Sequence, wrap = .Loop, sample_rate = 60.0, source_skeleton_hash = 0x123456789ABCDEF0, alloc = context.allocator)
	defer motion.motion_clip_builder_destroy(&b)

	k_pelvis := [2]engine.F_Curve_Key{
		{t = 0.0, value = 0.95, out_dt = 0.0, interp = .Hermite, handle_mode = .Free},
		{t = 1.0, value = 1.25, in_dt = 0.0, interp = .Hermite, handle_mode = .Free},
	}
	k_spine := [2]engine.F_Curve_Key{
		{t = 0.0, value = 0.1, interp = .Linear},
		{t = 1.0, value = 0.4, interp = .Linear},
	}
	motion.motion_clip_builder_add_track(
		&b,
		"Pelvis.Y",
		.Control_Float,
		k_pelvis[:],
		channel_id = u16(motion.Control_Channel_ID.Pelvis_Pos_Y),
	)
	motion.motion_clip_builder_add_track(&b, "mixamorig:Spine", .Residual_Rot_Y, k_spine[:])
	motion.motion_clip_builder_add_event(&b, "Anim.Step", 0.5, payload_f32 = 9.0, flags = 3)

	raw := motion.motion_clip_encode(&b, context.allocator)
	defer delete(raw)
	testing.expect(t, len(raw) >= size_of(motion.Motion_File_Header), "encoded HTMOT001 blob must be valid")

	clip, ok := motion.motion_clip_decode(raw, context.allocator)
	testing.expect(t, ok, "valid HTMOT001 blob must decode")
	if !ok do return
	defer motion.motion_clip_destroy(&clip)

	testing.expect(t, clip.kind == .Control_Rig_Sequence && clip.wrap == .Loop)
	testing.expect(t, clip.source_skeleton_hash == 0x123456789ABCDEF0)
	testing.expect(t, len(clip.tracks) == 2 && len(clip.events) == 1 && len(clip.keys) == 4)
	testing.expect(t, motion.motion_clip_track_name(&clip, clip.tracks[0]) == "Pelvis.Y")
	testing.expect(t, motion.motion_clip_event_name(&clip, clip.events[0]) == "Anim.Step")

	// Corruption guards:
	// 1. Bad magic
	bad_magic := make([]u8, len(raw), context.temp_allocator)
	copy(bad_magic, raw)
	bad_magic[0] = 'X'
	_, ok_m := motion.motion_clip_decode(bad_magic, context.allocator)
	testing.expect(t, !ok_m, "bad magic must fail decode")

	// 2. Truncated length
	_, ok_len := motion.motion_clip_decode(raw[:len(raw) - 1], context.allocator)
	testing.expect(t, !ok_len, "truncated blob must fail decode")

	// 3. Payload byte flip (checksum rejection)
	bad_sum := make([]u8, len(raw), context.temp_allocator)
	copy(bad_sum, raw)
	bad_sum[len(bad_sum) - 1] ~= 0xFF
	_, ok_s := motion.motion_clip_decode(bad_sum, context.allocator)
	testing.expect(t, !ok_s, "corrupt payload checksum must fail decode")
}

@(test)
test_phase2_gltf_cubicspline_and_real_glb_bake :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	fix_dir :: "haati/tests/fixtures/_phase2_gltf_cubic"
	_ = os.make_directory(fix_dir)
	defer common.remove_tree(fix_dir)

	// Part A: Build a real glTF + binary buffer testing STEP translation and CUBICSPLINE rotation
	// with a hemisphere flip on key 1 (-q for +90 deg Y) so quaternion continuity + Hermite slopes are verified.
	bin_buf: [dynamic]u8
	defer delete(bin_buf)

	push_f32s :: proc(buf: ^[dynamic]u8, vals: []f32) -> (byte_off, byte_len: int) {
		byte_off = len(buf^)
		for v in vals {
			b := transmute([4]u8)v
			append(buf, ..b[:])
		}
		byte_len = len(buf^) - byte_off
		return
	}

	times := [2]f32{0.0, 1.0}
	step_pos := [6]f32{1.0, 2.0, 3.0, 10.0, 20.0, 30.0}
	// CUBICSPLINE 2 keys * 3 vec4s:
	// Key 0: in={0,0,0,0}, val={0,0,0,1}, out={0,0.4,0,0}
	// Key 1: in={0,-0.4,0,0} (already negated matching val = -q90), val={0,-0.70710678,0,-0.70710678}, out={0,0,0,0}
	cubic_rot := [24]f32{
		0, 0, 0, 0,
		0, 0, 0, 1,
		0, 0.4, 0, 0,
		0, -0.4, 0, 0,
		0, -0.70710678, 0, -0.70710678,
		0, 0, 0, 0,
	}

	t_off, t_len := push_f32s(&bin_buf, times[:])
	p_off, p_len := push_f32s(&bin_buf, step_pos[:])
	r_off, r_len := push_f32s(&bin_buf, cubic_rot[:])

	bin_path :: fix_dir + "/cubic.bin"
	gltf_path :: fix_dir + "/cubic.gltf"
	out_motion_path :: fix_dir + "/cubic.motion"
	testing.expect(t, os.write_entire_file(bin_path, bin_buf[:]) == nil)

	gltf_src := fmt.tprintf(`{{
  "asset": {{"version": "2.0"}},
  "buffers": [{{"uri": "cubic.bin", "byteLength": %d}}],
  "bufferViews": [
    {{"buffer": 0, "byteOffset": %d, "byteLength": %d}},
    {{"buffer": 0, "byteOffset": %d, "byteLength": %d}},
    {{"buffer": 0, "byteOffset": %d, "byteLength": %d}}
  ],
  "accessors": [
    {{"bufferView": 0, "componentType": 5126, "count": 2, "type": "SCALAR", "min": [0.0], "max": [1.0]}},
    {{"bufferView": 1, "componentType": 5126, "count": 2, "type": "VEC3"}},
    {{"bufferView": 2, "componentType": 5126, "count": 6, "type": "VEC4"}}
  ],
  "nodes": [{{"name": "Arm_L"}}],
  "animations": [{{
    "name": "Swing",
    "samplers": [
      {{"input": 0, "interpolation": "STEP", "output": 1}},
      {{"input": 0, "interpolation": "CUBICSPLINE", "output": 2}}
    ],
    "channels": [
      {{"sampler": 0, "target": {{"node": 0, "path": "translation"}}}},
      {{"sampler": 1, "target": {{"node": 0, "path": "rotation"}}}}
    ]
  }}]
}}`, len(bin_buf), t_off, t_len, p_off, p_len, r_off, r_len)
	testing.expect(t, os.write_entire_file(gltf_path, transmute([]u8)gltf_src) == nil)

	opts: cgltf.options
	cdata, pres := cgltf.parse_file(opts, gltf_path)
	testing.expect(t, pres == .success && cdata != nil, "synthetic gltf parse_file must succeed")
	if cdata != nil {
		defer cgltf.free(cdata)
		lres := cgltf.load_buffers(opts, cdata, gltf_path)
		testing.expect(t, lres == .success && len(cdata.animations) == 1)
		if lres == .success && len(cdata.animations) == 1 {
			ok_bake := motion_editor.bake_gltf_motion_clip(cdata, &cdata.animations[0], nil, out_motion_path)
			testing.expect(t, ok_bake, "bake_gltf_motion_clip on synthetic CUBICSPLINE gltf must succeed")

			raw, rerr := os.read_entire_file(out_motion_path, context.temp_allocator)
			testing.expect(t, rerr == nil && len(raw) > 0)
			if rerr == nil {
				clip, dec_ok := motion.motion_clip_decode(raw, context.temp_allocator)
				testing.expect(t, dec_ok)
				if dec_ok {
					defer motion.motion_clip_destroy(&clip)
					testing.expectf(t, len(clip.tracks) == 7, "expected 3 pos + 4 rot tracks, got %d", len(clip.tracks))
					// Verify STEP translation holds k0 until k1
					px := engine.fcurve_eval_slice(clip.keys[clip.tracks[0].first_key:][:clip.tracks[0].key_count], 0.5)
					testing.expectf(t, abs(px - 1.0) < 1e-4, "STEP translation must hold 1.0 at t=0.5, got %f", px)

					// Verify CUBICSPLINE rotation kept .Hermite slopes and flipped k1 into +Y/+W hemisphere
					ry_tr := clip.tracks[4]
					rw_tr := clip.tracks[6]
					k1_ry := clip.keys[ry_tr.first_key + 1]
					k1_rw := clip.keys[rw_tr.first_key + 1]
					testing.expect(t, clip.keys[ry_tr.first_key].interp == .Hermite, "CUBICSPLINE must map to F_Curve_Interp.Hermite")
					testing.expectf(t, abs(clip.keys[ry_tr.first_key].out_dt - 0.4) < 1e-4, "Hermite out_dt must preserve glTF out_tangent 0.4")
					testing.expectf(t, k1_ry.value > 0.7 && k1_rw.value > 0.7, "hemisphere flip must yield positive y/w at k1, got (%f, %f)", k1_ry.value, k1_rw.value)
					testing.expectf(t, abs(k1_ry.in_dt - 0.4) < 1e-4, "flipped k1 must also negate in_tangent slope (+0.4), got %f", k1_ry.in_dt)
				}
			}
		}
	}

	// Part B: Bake a real checked-in glTF/GLB asset with animations (`UAL1_Standard.glb`).
	real_glb :: "core_components/essentials/assets/meshes/characters/UAL1_Standard.glb"
	real_out :: fix_dir + "/ual1_clip0.motion"
	rdata, rres := cgltf.parse_file(opts, real_glb)
	testing.expect(t, rres == .success && rdata != nil && len(rdata.animations) > 0, "UAL1_Standard.glb must parse and contain animations")
	if rdata != nil {
		defer cgltf.free(rdata)
		if cgltf.load_buffers(opts, rdata, real_glb) == .success && len(rdata.animations) > 0 {
			ok_real := motion_editor.bake_gltf_motion_clip(rdata, &rdata.animations[0], nil, real_out)
			testing.expect(t, ok_real, "bake_gltf_motion_clip on real UAL1_Standard.glb clip 0 must succeed")
			raw_r, rerr2 := os.read_entire_file(real_out, context.temp_allocator)
			testing.expect(t, rerr2 == nil && len(raw_r) > 0)
			if rerr2 == nil {
				clip_r, dec_r := motion.motion_clip_decode(raw_r, context.temp_allocator)
				testing.expect(t, dec_r)
				if dec_r {
					defer motion.motion_clip_destroy(&clip_r)
					testing.expect(t, len(clip_r.tracks) > 0 && clip_r.duration > 0 && clip_r.source_skeleton_hash != 0, "baked UAL1 clip must have tracks, duration > 0, and skeleton hash")
				}
			}
		}
	}
}

@(test)
test_phase2_motion_player_parallel_4stage_and_anim_bridge :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	// Guard: moonhug_animation must remain unlinked (State B) while anim.* routes live via motion.
	testing.expect(t, !os.exists("haati/packages/moonhug_animation"), "moonhug_animation must stay unlinked in State B")

	src_dir :: "haati/tests/fixtures/_phase2_motion_rt"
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
	testing.expect(t, gok, "imported UAL1_Standard.glb must have GUID")
	mesh_guid = engine.Asset_GUID(uid)

	jnames, _, skel, skel_ok := engine.mesh_load_skeleton(mesh_guid, 0, context.temp_allocator)
	testing.expect(t, skel_ok && len(jnames) > 2, "RIGMESH3 skeleton must load")
	if !skel_ok || len(jnames) <= 2 do return

	// Register two procedural HTMOT001 test clips (including a t == 0 event + t == 0.05 event).
	target_bone := jnames[1]
	skel_hash := motion.motion_compute_skeleton_hash(skel.joint_norm_hashes)

	ba: motion.Motion_Clip_Builder
	motion.motion_clip_builder_init(&ba, kind = .Skeleton_Clip, wrap = .Loop, sample_rate = 60.0, source_skeleton_hash = skel_hash, alloc = context.temp_allocator)
	defer motion.motion_clip_builder_destroy(&ba)
	q0 := engine.QUAT_IDENTITY
	qf := linalg.quaternion_angle_axis_f32(1.0, {0, 1, 0})
	q1 := [4]f32{qf.x, qf.y, qf.z, qf.w}
	kx := [2]engine.F_Curve_Key{{t = 0.0, value = q0.x, interp = .Linear}, {t = 0.4, value = q1.x, interp = .Linear}}
	ky := [2]engine.F_Curve_Key{{t = 0.0, value = q0.y, interp = .Linear}, {t = 0.4, value = q1.y, interp = .Linear}}
	kz := [2]engine.F_Curve_Key{{t = 0.0, value = q0.z, interp = .Linear}, {t = 0.4, value = q1.z, interp = .Linear}}
	kw := [2]engine.F_Curve_Key{{t = 0.0, value = q0.w, interp = .Linear}, {t = 0.4, value = q1.w, interp = .Linear}}
	motion.motion_clip_builder_add_track(&ba, target_bone, .Bone_Rot_X, kx[:])
	motion.motion_clip_builder_add_track(&ba, target_bone, .Bone_Rot_Y, ky[:])
	motion.motion_clip_builder_add_track(&ba, target_bone, .Bone_Rot_Z, kz[:])
	motion.motion_clip_builder_add_track(&ba, target_bone, .Bone_Rot_W, kw[:])
	motion.motion_clip_builder_add_event(&ba, "Anim.Footstep", 0.0, payload_f32 = 42.0)
	motion.motion_clip_builder_add_event(&ba, "Anim.Swing", 0.05, payload_f32 = 7.0)
	raw_a := motion.motion_clip_encode(&ba, context.temp_allocator)

	bb: motion.Motion_Clip_Builder
	motion.motion_clip_builder_init(&bb, kind = .Skeleton_Clip, wrap = .Loop, sample_rate = 60.0, source_skeleton_hash = skel_hash, alloc = context.temp_allocator)
	defer motion.motion_clip_builder_destroy(&bb)
	q2f := linalg.quaternion_angle_axis_f32(1.2, {1, 0, 0})
	q2 := [4]f32{q2f.x, q2f.y, q2f.z, q2f.w}
	k2x := [2]engine.F_Curve_Key{{t = 0.0, value = q0.x, interp = .Linear}, {t = 0.4, value = q2.x, interp = .Linear}}
	k2y := [2]engine.F_Curve_Key{{t = 0.0, value = q0.y, interp = .Linear}, {t = 0.4, value = q2.y, interp = .Linear}}
	k2z := [2]engine.F_Curve_Key{{t = 0.0, value = q0.z, interp = .Linear}, {t = 0.4, value = q2.z, interp = .Linear}}
	k2w := [2]engine.F_Curve_Key{{t = 0.0, value = q0.w, interp = .Linear}, {t = 0.4, value = q2.w, interp = .Linear}}
	motion.motion_clip_builder_add_track(&bb, target_bone, .Bone_Rot_X, k2x[:])
	motion.motion_clip_builder_add_track(&bb, target_bone, .Bone_Rot_Y, k2y[:])
	motion.motion_clip_builder_add_track(&bb, target_bone, .Bone_Rot_Z, k2z[:])
	motion.motion_clip_builder_add_track(&bb, target_bone, .Bone_Rot_W, k2w[:])
	raw_b := motion.motion_clip_encode(&bb, context.temp_allocator)

	clip_a_guid := engine.asset_db_new_guid()
	clip_b_guid := engine.asset_db_new_guid()
	_, reg_a := motion.motion_clip_register_memory(clip_a_guid, raw_a)
	_, reg_b := motion.motion_clip_register_memory(clip_b_guid, raw_b)
	testing.expect(t, reg_a && reg_b, "in-memory HTMOT001 clip registration must succeed")

	// Flush prior bus state.
	engine.gameplay_event_pump(0)

	// Spawn 8 skinned characters running parallel 4-stage evaluation.
	NUM_CHARS :: 8
	entities: [NUM_CHARS]engine.Transform_Handle
	sync_bone_h: engine.Transform_Handle
	folded_bone_h: engine.Transform_Handle

	for i in 0 ..< NUM_CHARS {
		ent := engine.transform_new(fmt.tprintf("Hero_%d", i))
		entities[i] = ent

		_, mf_raw := engine.transform_add_comp(ent, .MeshFilter)
		(cast(^engine.MeshFilter)mf_raw).mesh = {guid = mesh_guid, local_id = 0}
		_, _ = engine.transform_add_comp(ent, .SkinnedMeshRenderer)
		_, mp_comp := engine.transform_get_or_add_comp(ent, motion.MotionPlayer)
		testing.expect(t, mp_comp != nil)
		if mp_comp == nil do return

		mp_comp.clip = clip_a_guid
		mp_comp.play_automatically = true
		if i == 0 {
			mp_comp.sync_bone_transforms = true
			p_idx := int(skel.parent_indices[1])
			parent_h := ent
			if p_idx >= 0 && p_idx < len(jnames) {
				parent_h = engine.transform_new(jnames[p_idx])
				engine.transform_set_parent(parent_h, ent)
			}
			bh := engine.transform_new(target_bone)
			engine.transform_set_parent(bh, parent_h)
			sync_bone_h = bh
		} else if i == 1 {
			// Directly parent joint 1 under root with parent joint omitted -> must fold ancestor transform cleanly.
			mp_comp.sync_bone_transforms = true
			bh := engine.transform_new(target_bone)
			engine.transform_set_parent(bh, ent)
			folded_bone_h = bh
		}
	}

	// Step 1: parallel dispatch across all 8 characters, fires t==0 event once.
	motion.motion_player_step_world(&tc.world, 0.02)
	engine.gameplay_event_pump(0.02)

	for i in 0 ..< NUM_CHARS {
		_, smr := engine.transform_get_comp(entities[i], engine.SkinnedMeshRenderer)
		testing.expect(t, smr != nil && smr.external_palette_frame == gfx.frame_index, "Stage 3 must submit palette with external_palette_frame == gfx.frame_index")
		testing.expect(t, smr.posed_ok && len(smr.palette) == len(jnames), "Stage 3 must compute posed bounds & full palette")
	}

	// Check child bone transform sync on entity 0 (direct skeleton parent) and entity 1 (folded missing parent).
	if sync_bone_h != {} {
		_, mp0 := engine.transform_get_comp(entities[0], motion.MotionPlayer)
		bt := engine.pool_get(&tc.world.transforms, engine.Handle(sync_bone_h))
		testing.expect(t, bt != nil && linalg.length(bt.rotation - mp0.runtime_pose.rot[1]) < 1e-4, "sync_bone_transforms must mirror Pose_SOA onto child joint transform")
		if folded_bone_h != {} {
			w0 := engine.transform_world(sync_bone_h)
			w1 := engine.transform_world(folded_bone_h)
			dot_q := abs(w0.rotation.x * w1.rotation.x + w0.rotation.y * w1.rotation.y + w0.rotation.z * w1.rotation.z + w0.rotation.w * w1.rotation.w)
			testing.expect(t, dot_q > 0.9999, "folded unmapped-parent bone must match full skeleton world orientation")
		}
	}

	// Verify Anim.Footstep (t==0) fired once on step 1.
	ev_buf: [16]hot.Hot_Gameplay_Event
	n_ev1 := engine.gameplay_event_poll("Anim.", entities[0], ev_buf[:])
	testing.expectf(t, n_ev1 == 1, "expected 1 event at step 1 (t==0), got %d", n_ev1)
	if n_ev1 == 1 {
		testing.expectf(t, abs(ev_buf[0].vec.x - 42.0) < 1e-4, "Anim.Footstep payload expected 42.0, got %f", ev_buf[0].vec.x)
	}

	// Step 2 (dt=0.04 -> t=0.06): Anim.Swing (0.05) must fire and t==0 must NOT duplicate.
	motion.motion_player_step_world(&tc.world, 0.04)
	engine.gameplay_event_pump(0.04)
	n_ev2 := engine.gameplay_event_poll("Anim.", entities[0], ev_buf[:])
	testing.expectf(t, n_ev2 == 1, "expected 1 event at step 2 (Anim.Swing), got %d", n_ev2)
	if n_ev2 == 1 {
		testing.expectf(t, abs(ev_buf[0].vec.x - 7.0) < 1e-4, "Anim.Swing payload expected 7.0, got %f", ev_buf[0].vec.x)
	}

	// Live anim.* C-ABI bridge test + crossfade promotion.
	api := engine.hot_cartridge_api()
	testing.expect(t, api != nil && api.anim_play != nil, "Engine_Hot_API anim bridge must be active")
	ent0_hot := engine.transform_to_hot_entity(entities[0])
	testing.expect(t, api.anim_is_playing(ent0_hot), "anim_is_playing must be true")
	testing.expect(t, api.anim_get_time(ent0_hot) > 0.05, "anim_get_time must advance")

	clip_b_str := uuid.to_string(uuid.Identifier(clip_b_guid), context.temp_allocator)
	clip_b_cstr := fmt.ctprintf("%s", clip_b_str)
	testing.expect(t, api.anim_play(ent0_hot, clip_b_cstr, 0.08, 0), "anim_play crossfade to clip_b must succeed")

	api.anim_set_speed(ent0_hot, 1.5)
	testing.expect(t, api.anim_set_blend_param(ent0_hot, "MoveSpeed", 0.75), "anim_set_blend_param must succeed")
	_, mp0 := engine.transform_get_comp(entities[0], motion.MotionPlayer)
	bv, bv_ok := motion.motion_player_get_blend_param(mp0, "MoveSpeed")
	testing.expect(t, bv_ok && abs(bv - 0.75) < 1e-4 && abs(mp0.speed - 1.5) < 1e-4, "speed and blend param must update on MotionPlayer")

	// Crossfade past 0.08s promotes clip_b_guid into primary mp.clip.
	motion.motion_player_step_world(&tc.world, 0.1)
	testing.expect(t, mp0.clip == clip_b_guid && engine.asset_guid_is_empty(mp0.active_blend_clip), "completed crossfade must promote blend clip to primary")

	api.anim_stop(ent0_hot, 0)
	testing.expect(t, !api.anim_is_playing(ent0_hot), "anim_stop must halt playback")
}
