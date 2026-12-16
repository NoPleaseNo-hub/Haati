package control_rig_editor

import hooks "haati:editor/plugin_hooks"
import engine "haati:engine"
import "haati:engine/log"
import crig "haati:packages/control_rig"
import motion "haati:packages/motion"

@(private = "file")
_load_skinned_skeleton_in_subtree :: proc(w: ^engine.World, root: engine.Transform_Handle) -> (joint_names: []string, inverse_binds: []matrix[4, 4]f32, skel: engine.Skeleton_Data, ok: bool) {
	if w == nil || root == {} do return nil, nil, {}, false
	// Check ArmatureDeformedMesh first (default for glTF auto-spawned rigged characters),
	// then MeshFilter, skipping static unskinned meshes (`len(skel.parent_indices) == 0`).
	if _, adm := engine.transform_get_comp(root, crig.ArmatureDeformedMesh); adm != nil && !engine.asset_guid_is_empty(adm.mesh) {
		if jn, ib, sk, sk_ok := engine.mesh_load_skeleton(adm.mesh, adm.bound_part, context.temp_allocator); sk_ok && len(sk.parent_indices) > 0 {
			return jn, ib, sk, true
		}
	}
	if _, mf := engine.transform_get_comp(root, engine.MeshFilter); mf != nil && !engine.asset_guid_is_empty(mf.mesh.guid) {
		if part, part_ok := engine.mesh_filter_part(mf); part_ok {
			if jn, ib, sk, sk_ok := engine.mesh_load_skeleton(mf.mesh.guid, part, context.temp_allocator); sk_ok && len(sk.parent_indices) > 0 {
				return jn, ib, sk, true
			}
		}
	}
	t := engine.pool_get(&w.transforms, engine.Handle(root))
	if t == nil do return nil, nil, {}, false
	for ch in t.children {
		if jn, ib, sk, sk_ok := _load_skinned_skeleton_in_subtree(w, engine.Transform_Handle(ch.handle)); sk_ok {
			return jn, ib, sk, true
		}
	}
	return nil, nil, {}, false
}

@(private = "file")
_load_entity_skeleton_temp :: proc(w: ^engine.World, ent: engine.Transform_Handle) -> (joint_names: []string, inverse_binds: []matrix[4, 4]f32, skel: engine.Skeleton_Data, ok: bool) {
	return _load_skinned_skeleton_in_subtree(w, ent)
}

// Bakes an entity's attached MotionPlayer clip into a portable HTMOT001 `.Control_Rig_Sequence` `.motion` file.
bake_entity_clip_to_control_rig_sequence :: proc(
	ent:      engine.Transform_Handle,
	out_path: string,
	opts := crig.DEFAULT_INVERT_OPTIONS,
) -> bool {
	w := engine.ctx_world()
	if w == nil || ent == {} || !engine.pool_valid(&w.transforms, engine.Handle(ent)) || len(out_path) == 0 {
		return false
	}
	if !engine.path_is_writable_in_active_project(out_path) {
		log.errorf("[ControlRig] Refusing to write outside active project: %s", out_path)
		return false
	}

	_, mp := engine.transform_get_comp(ent, motion.MotionPlayer)
	if mp == nil || engine.asset_guid_is_empty(mp.clip) do return false

	src_clip, clip_ok := motion.motion_clip_load(mp.clip)
	if !clip_ok || src_clip == nil do return false

	jn, ib, skel, skel_ok := _load_entity_skeleton_temp(w, ent)
	if !skel_ok do return false

	blob, inv_ok := crig.invert_clip_to_control_rig_sequence(src_clip, skel, jn, ib, opts, context.temp_allocator)
	if !inv_ok || len(blob) == 0 do return false

	if !engine.os_write_file_atomic(out_path, blob) {
		log.errorf("[ControlRig] Failed to write baked Control_Rig_Sequence: %s", out_path)
		return false
	}
	return true
}

// Decodes an arbitrary HTMOT001 clip blob and inverts it into a Control_Rig_Sequence blob
// calibrated against `ent`'s skeleton (invoked in-editor by Motion & Curve Studio).
invert_clip_blob_for_entity :: proc(
	ent:          engine.Transform_Handle,
	src_clip_raw: []u8,
	alloc         := context.temp_allocator,
) -> (out_blob: []u8, ok: bool) {
	w := engine.ctx_world()
	if w == nil || ent == {} || len(src_clip_raw) == 0 do return nil, false
	if !engine.pool_valid(&w.transforms, engine.Handle(ent)) do return nil, false

	jn, ib, skel, skel_ok := _load_entity_skeleton_temp(w, ent)
	if !skel_ok do return nil, false

	src_clip, dec_ok := motion.motion_clip_decode(src_clip_raw, context.temp_allocator)
	if !dec_ok do return nil, false
	defer motion.motion_clip_destroy(&src_clip)

	return crig.invert_clip_to_control_rig_sequence(&src_clip, skel, jn, ib, crig.DEFAULT_INVERT_OPTIONS, alloc)
}

@(private = "file")
_extract_canonical_frame_for_rig :: proc(w: ^engine.World, rig: ^crig.ControlRig) -> motion.Control_Frame {
	if rig == nil do return motion.control_frame_default()
	if _, _, skel, skel_ok := _load_entity_skeleton_temp(w, rig.owner); skel_ok {
		return crig.control_frame_from_rig_canonical(rig, skel)
	}
	return crig.control_frame_from_rig(rig)
}

extract_canonical_control_frame_for_entity :: proc(ent: engine.Transform_Handle, out_vals: []f32) -> int {
	w := engine.ctx_world()
	if w == nil || ent == {} || !engine.pool_valid(&w.transforms, engine.Handle(ent)) do return 0
	_, rig := engine.transform_get_comp(ent, crig.ControlRig)
	if rig == nil do return 0

	cf := _extract_canonical_frame_for_rig(w, rig)
	n := min(len(out_vals), motion.CONTROL_CHANNEL_COUNT)
	for i in 0 ..< n {
		out_vals[i] = motion.control_frame_get_channel(&cf, motion.Control_Channel_ID(i))
	}
	return n
}

apply_canonical_control_frame_for_entity :: proc(ent: engine.Transform_Handle, vals: []f32) -> bool {
	w := engine.ctx_world()
	if w == nil || ent == {} || !engine.pool_valid(&w.transforms, engine.Handle(ent)) do return false
	_, rig := engine.transform_get_comp(ent, crig.ControlRig)
	if rig == nil do return false

	cf := motion.control_frame_default()
	// Preserve authored ControlRig rotation_weight values (canonical clip frames do not store per-control rot weights).
	cf.pelvis_rot_weight     = rig.pelvis.rotation_weight
	cf.spine_rot_weight      = rig.spine.rotation_weight
	cf.chest_rot_weight      = rig.chest.rotation_weight
	cf.head_rot_weight       = rig.head.rotation_weight
	cf.left_foot_rot_weight  = rig.left_foot.rotation_weight
	cf.right_foot_rot_weight = rig.right_foot.rotation_weight
	cf.left_hand_rot_weight  = rig.left_hand.rotation_weight
	cf.right_hand_rot_weight = rig.right_hand.rotation_weight
	n := min(len(vals), motion.CONTROL_CHANNEL_COUNT)
	for i in 0 ..< n {
		motion.control_frame_set_channel(&cf, motion.Control_Channel_ID(i), vals[i])
	}
	motion.control_frame_normalize_quats(&cf)

	if _, _, skel, skel_ok := _load_entity_skeleton_temp(w, rig.owner); skel_ok {
		crig.control_frame_apply_to_rig_canonical(rig, cf, skel)
	} else {
		crig.control_frame_apply_to_rig(rig, cf)
	}
	return true
}

extract_preview_spine_chest_for_entity :: proc(ent: engine.Transform_Handle) -> (spine_pos, chest_pos: [3]f32, ok: bool) {
	w := engine.ctx_world()
	if w == nil || ent == {} || !engine.pool_valid(&w.transforms, engine.Handle(ent)) do return {}, {}, false
	_, rig := engine.transform_get_comp(ent, crig.ControlRig)
	if rig == nil do return {}, {}, false
	return rig.spine.position, rig.chest.position, true
}

apply_preview_spine_chest_for_entity :: proc(ent: engine.Transform_Handle, spine_pos, chest_pos: [3]f32) {
	w := engine.ctx_world()
	if w == nil || ent == {} || !engine.pool_valid(&w.transforms, engine.Handle(ent)) do return
	_, rig := engine.transform_get_comp(ent, crig.ControlRig)
	if rig == nil do return
	rig.spine.position = spine_pos
	rig.chest.position = chest_pos
}

// Records Motion Studio keyframes for the modified ControlRig handles when Auto-Key is armed.
auto_key_rig_controls :: proc(
	rig:         ^crig.ControlRig,
	ctrls:       bit_set[Active_Rig_Control],
	include_pos: bool,
	include_rot: bool,
) -> int {
	if rig == nil || !hooks.motion_is_auto_key_armed() do return 0
	if !include_pos && !include_rot do return 0
	w := engine.ctx_world()
	if w == nil do return 0

	cf := _extract_canonical_frame_for_rig(w, rig)
	ids := make([dynamic]u16, 0, 24, context.temp_allocator)
	vals := make([dynamic]f32, 0, 24, context.temp_allocator)

	push_ch :: proc(ids: ^[dynamic]u16, vals: ^[dynamic]f32, cf: ^motion.Control_Frame, ch: motion.Control_Channel_ID) {
		append(ids, u16(ch))
		append(vals, motion.control_frame_get_channel(cf, ch))
	}
	push_pos :: proc(ids: ^[dynamic]u16, vals: ^[dynamic]f32, cf: ^motion.Control_Frame, x, y, z: motion.Control_Channel_ID) {
		push_ch(ids, vals, cf, x)
		push_ch(ids, vals, cf, y)
		push_ch(ids, vals, cf, z)
	}
	push_rot :: proc(ids: ^[dynamic]u16, vals: ^[dynamic]f32, cf: ^motion.Control_Frame, x, y, z, w: motion.Control_Channel_ID) {
		push_ch(ids, vals, cf, x)
		push_ch(ids, vals, cf, y)
		push_ch(ids, vals, cf, z)
		push_ch(ids, vals, cf, w)
	}

	for c in ctrls {
		switch c {
		case .Pelvis:
			if include_pos do push_pos(&ids, &vals, &cf, .Pelvis_Pos_X, .Pelvis_Pos_Y, .Pelvis_Pos_Z)
			if include_rot do push_rot(&ids, &vals, &cf, .Pelvis_Rot_X, .Pelvis_Rot_Y, .Pelvis_Rot_Z, .Pelvis_Rot_W)
		case .Spine:
			if include_rot do push_rot(&ids, &vals, &cf, .Spine_Rot_X, .Spine_Rot_Y, .Spine_Rot_Z, .Spine_Rot_W)
		case .Chest:
			if include_rot do push_rot(&ids, &vals, &cf, .Chest_Rot_X, .Chest_Rot_Y, .Chest_Rot_Z, .Chest_Rot_W)
		case .Head:
			if include_pos do push_pos(&ids, &vals, &cf, .Head_Pos_X, .Head_Pos_Y, .Head_Pos_Z)
			if include_rot do push_rot(&ids, &vals, &cf, .Head_Rot_X, .Head_Rot_Y, .Head_Rot_Z, .Head_Rot_W)
		case .Look_At:
			if include_pos do push_pos(&ids, &vals, &cf, .Look_At_X, .Look_At_Y, .Look_At_Z)
		case .Left_Foot:
			if include_pos do push_pos(&ids, &vals, &cf, .Left_Foot_Pos_X, .Left_Foot_Pos_Y, .Left_Foot_Pos_Z)
			if include_rot do push_rot(&ids, &vals, &cf, .Left_Foot_Rot_X, .Left_Foot_Rot_Y, .Left_Foot_Rot_Z, .Left_Foot_Rot_W)
		case .Right_Foot:
			if include_pos do push_pos(&ids, &vals, &cf, .Right_Foot_Pos_X, .Right_Foot_Pos_Y, .Right_Foot_Pos_Z)
			if include_rot do push_rot(&ids, &vals, &cf, .Right_Foot_Rot_X, .Right_Foot_Rot_Y, .Right_Foot_Rot_Z, .Right_Foot_Rot_W)
		case .Left_Toe:
			push_ch(&ids, &vals, &cf, .Left_Toe_Pitch)
		case .Right_Toe:
			push_ch(&ids, &vals, &cf, .Right_Toe_Pitch)
		case .Left_Knee_Pole:
			if include_pos do push_pos(&ids, &vals, &cf, .Left_Knee_Pole_X, .Left_Knee_Pole_Y, .Left_Knee_Pole_Z)
		case .Right_Knee_Pole:
			if include_pos do push_pos(&ids, &vals, &cf, .Right_Knee_Pole_X, .Right_Knee_Pole_Y, .Right_Knee_Pole_Z)
		case .Left_Hand:
			if include_pos do push_pos(&ids, &vals, &cf, .Left_Hand_Pos_X, .Left_Hand_Pos_Y, .Left_Hand_Pos_Z)
			if include_rot do push_rot(&ids, &vals, &cf, .Left_Hand_Rot_X, .Left_Hand_Rot_Y, .Left_Hand_Rot_Z, .Left_Hand_Rot_W)
		case .Right_Hand:
			if include_pos do push_pos(&ids, &vals, &cf, .Right_Hand_Pos_X, .Right_Hand_Pos_Y, .Right_Hand_Pos_Z)
			if include_rot do push_rot(&ids, &vals, &cf, .Right_Hand_Rot_X, .Right_Hand_Rot_Y, .Right_Hand_Rot_Z, .Right_Hand_Rot_W)
		case .Left_Elbow_Pole:
			if include_pos do push_pos(&ids, &vals, &cf, .Left_Elbow_Pole_X, .Left_Elbow_Pole_Y, .Left_Elbow_Pole_Z)
		case .Right_Elbow_Pole:
			if include_pos do push_pos(&ids, &vals, &cf, .Right_Elbow_Pole_X, .Right_Elbow_Pole_Y, .Right_Elbow_Pole_Z)
		case .Eye_Level_Socket:
		}
	}

	if len(ids) == 0 do return 0
	return hooks.motion_record_control_channels(rig.owner, ids[:], vals[:])
}
