package control_rig_tests

import "core:math/linalg"
import "core:os"
import "core:testing"
import cgltf "vendor:cgltf"

import "haati:engine"
import hooks "haati:editor/plugin_hooks"
import "haati:engine_editor/asset_pipeline"
import crig "haati:packages/control_rig"
import crig_ed "haati:packages/control_rig/editor"
import motion "haati:packages/motion"
import motion_ed "haati:packages/motion/editor"
import common "haati:tests/common"

@(test)
test_phase4_control_rig_autokey_live_scrub_and_invert_roundtrip :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	src_dir :: "haati/tests/fixtures/_phase4_autokey"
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
	defer motion_ed.motion_studio_shutdown()
	defer {
		hooks.motion = {}
		hooks.rig = {}
	}

	tc := common.test_ctx_begin("")
	context.user_ptr = &tc.uc
	defer common.test_ctx_end(tc)

	motion_ed.motion_studio_register_hooks()
	crig_ed.control_rig_editor_register_hooks()

	asset_pipeline.asset_pipeline_init()
	engine.asset_db_init(src_dir)
	testing.expect(t, asset_pipeline.asset_pipeline_import_asset(glb_path))
	uid, gok := engine.asset_db_get_guid(glb_path)
	testing.expect(t, gok)
	mesh_guid = engine.Asset_GUID(uid)

	ent := engine.transform_new("Phase4Hero")
	_, mf_raw := engine.transform_add_comp(ent, .MeshFilter)
	(cast(^engine.MeshFilter)mf_raw).mesh = {guid = mesh_guid, local_id = 0}
	_, _ = engine.transform_add_comp(ent, .SkinnedMeshRenderer)
	_, rig := engine.transform_get_or_add_comp(ent, crig.ControlRig)
	_, mp := engine.transform_get_or_add_comp(ent, motion.MotionPlayer)
	testing.expect(t, rig != nil && mp != nil)
	if rig == nil || mp == nil do return

	crig.control_rig_sync_from_skeleton(rig)

	// 1. Arm Motion Studio Auto-Key & record modified Left_Hand + Left_Toe controls at t=0.5s
	motion_ed.motion_studio_new_control_rig_sequence("Phase4_AutoKey", duration = 1.5, sample_rate = 30.0)
	motion_ed.motion_studio_set_target_entity(ent, pin = true)
	motion_ed.motion_studio_set_auto_key(true)
	motion_ed.motion_studio_set_playhead(0.5)

	target_hand_pos := [3]f32{-0.18, 1.22, 0.34}
	target_toe_pitch := f32(0.28)
	rig.left_hand.position = target_hand_pos
	rig.left_toe_pitch = target_toe_pitch

	ctrls := bit_set[crig_ed.Active_Rig_Control]{.Left_Hand, .Left_Toe}
	rec := crig_ed.auto_key_rig_controls(rig, ctrls, include_pos = true, include_rot = true)
	// Left_Hand (3 pos + 4 rot) + Left_Toe (1 pitch) = 8 channels
	testing.expect_value(t, rec, 8)

	doc := motion_ed.motion_studio_doc()
	found_toe := false
	for &tr in doc.tracks {
		if tr.channel_id == u16(motion.Control_Channel_ID.Left_Toe_Pitch) {
			found_toe = true
			v := engine.fcurve_eval(&tr.curve, 0.5)
			testing.expectf(t, abs(v - target_toe_pitch) < 1e-3, "Left_Toe_Pitch @ 0.5s expected %f, got %f", target_toe_pitch, v)
		}
	}
	testing.expect(t, found_toe, "Left_Toe_Pitch track must be created by Auto-Key")

	// 2. Clobber rig effectors and scrub playhead back to t=0.5s -> must restore rig & compute SMR palette
	rig.left_hand.position = {0, 0, 0}
	rig.left_toe_pitch = 0.0
	testing.expect(t, motion_ed.motion_studio_preview_now(&tc.world))

	_, smr := engine.transform_get_comp(ent, engine.SkinnedMeshRenderer)
	testing.expect(t, smr != nil && len(smr.palette) > 20, "live scrubbing preview must populate SkinnedMeshRenderer palette")
	testing.expectf(t, linalg.length(rig.left_hand.position - target_hand_pos) < 2e-3, "live scrub must restore canonical Left_Hand pos (%v vs %v)", rig.left_hand.position, target_hand_pos)
	testing.expectf(t, abs(rig.left_toe_pitch - target_toe_pitch) < 1e-3, "live scrub must restore Left_Toe_Pitch (%f vs %f)", rig.left_toe_pitch, target_toe_pitch)

	// 3. In-editor Convert -> Control Rig Sequence hook on real UAL1_Standard Walk_Loop blob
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
	testing.expect(t, motion_ed.bake_gltf_motion_clip(cdata, &cdata.animations[walk_idx], nil, baked_path))
	walk_raw, wrerr := os.read_entire_file(baked_path, context.temp_allocator)
	testing.expect(t, wrerr == nil && len(walk_raw) > 0)
	if wrerr != nil do return

	conv_blob, conv_ok := hooks.rig_invert_clip_blob_for_entity(ent, walk_raw, context.temp_allocator)
	testing.expect(t, conv_ok && len(conv_blob) > 0, "rig_invert_clip_blob_for_entity hook must succeed")
	conv_clip, dec_ok := motion.motion_clip_decode(conv_blob, context.temp_allocator)
	testing.expect(t, dec_ok && conv_clip.kind == .Control_Rig_Sequence && len(conv_clip.tracks) > 20)
	if dec_ok do motion.motion_clip_destroy(&conv_clip)
}
