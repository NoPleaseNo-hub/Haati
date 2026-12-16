package control_rig

import "core:math"
import "core:math/linalg"
import engine "haati:engine"
import motion "haati:packages/motion"

Invert_Options :: struct {
	sample_rate:            f32,
	pos_tolerance:          f32,
	rot_tolerance:          f32,
	angle_tolerance:        f32,
	residual_tolerance:     f32,
	min_residual_angle_rad: f32,
	include_residuals:      bool,
}

DEFAULT_INVERT_OPTIONS :: Invert_Options{
	sample_rate            = 30.0,
	pos_tolerance          = 0.002,
	rot_tolerance          = 0.002,
	angle_tolerance        = 0.005,
	residual_tolerance     = 0.004,
	min_residual_angle_rad = 0.008,
	include_residuals      = true,
}

default_invert_options :: proc() -> Invert_Options {
	return DEFAULT_INVERT_OPTIONS
}

@(private = "file")
_inv_quat_rotate :: #force_inline proc(q: [4]f32, v: [3]f32) -> [3]f32 {
	return linalg.quaternion128_mul_vector3(engine.quat_to_native(motion.quat_normalize_xyzw(q)), v)
}

@(private = "file")
_smoothstep :: #force_inline proc(edge0, edge1, x: f32) -> f32 {
	t := clamp((x - edge0) / max(edge1 - edge0, f32(1e-6)), f32(0.0), f32(1.0))
	return t * t * (3.0 - 2.0 * t)
}

@(private = "file")
_dot4 :: #force_inline proc(a, b: [4]f32) -> f32 {
	return a.x * b.x + a.y * b.y + a.z * b.z + a.w * b.w
}

@(private = "file")
_quat_angle_rad :: #force_inline proc(q: [4]f32) -> f32 {
	w := clamp(abs(motion.quat_normalize_xyzw(q).w), f32(0.0), f32(1.0))
	return 2.0 * math.acos(w)
}

@(private = "file")
_to_canon_pos :: #force_inline proc(p_actor: [3]f32, m: Skeleton_Proportion_Metrics) -> [3]f32 {
	return (p_actor - {0.0, m.ground_y, 0.0}) * m.scale_to_canon
}

@(private = "file")
_extract_pole_singularity_safe :: proc(
	root_p, mid_p, tip_p: [3]f32,
	upper_len:            f32,
	upper_delta:          [4]f32,
	default_axis:         [3]f32,
	pole_dist:            f32,
	prev_pole_dir:        [3]f32,
	has_prev:             bool,
) -> (pole_pos, pole_dir: [3]f32) {
	chord := tip_p - root_p
	limb_dir := linalg.normalize0(chord)
	if linalg.length2(limb_dir) < 1e-6 {
		limb_dir = linalg.normalize0(mid_p - root_p)
		if linalg.length2(limb_dir) < 1e-6 do limb_dir = {0, -1, 0}
	}

	v := mid_p - root_p
	perp := v - limb_dir * linalg.dot(v, limb_dir)
	perp_len := linalg.length(perp)
	bend_ratio := perp_len / max(upper_len, f32(1e-4))

	fallback_raw := _inv_quat_rotate(upper_delta, default_axis)
	fb_perp := fallback_raw - limb_dir * linalg.dot(fallback_raw, limb_dir)
	fb_dir: [3]f32
	if linalg.length2(fb_perp) > 1e-6 {
		fb_dir = linalg.normalize0(fb_perp)
	} else {
		alt := linalg.cross(limb_dir, [3]f32{1, 0, 0})
		if linalg.length2(alt) < 1e-6 do alt = linalg.cross(limb_dir, [3]f32{0, 1, 0})
		fb_dir = linalg.normalize0(alt)
	}

	if has_prev {
		prev_perp := prev_pole_dir - limb_dir * linalg.dot(prev_pole_dir, limb_dir)
		if linalg.length2(prev_perp) > 1e-6 {
			prev_dir := linalg.normalize0(prev_perp)
			if linalg.dot(fb_dir, prev_dir) < 0 {
				fb_dir = prev_dir
			} else if bend_ratio < 0.12 {
				fb_dir = linalg.normalize0(linalg.lerp(fb_dir, prev_dir, f32(0.5)))
			}
		}
	}

	alpha := _smoothstep(0.03, 0.12, bend_ratio)
	geom_dir := (perp * (1.0 / max(perp_len, f32(1e-6)))) if perp_len > 1e-6 else fb_dir
	if has_prev && linalg.dot(geom_dir, fb_dir) < -0.5 && bend_ratio < 0.06 {
		geom_dir = fb_dir
	}

	pole_dir = linalg.normalize0(linalg.lerp(fb_dir, geom_dir, alpha))
	if linalg.length2(pole_dir) < 1e-6 do pole_dir = fb_dir
	pole_pos = mid_p + pole_dir * max(pole_dist, f32(0.35))
	return pole_pos, pole_dir
}

@(private = "file")
_extract_toe_pitch :: proc(
	foot_ji, toe_ji: int,
	n:               int,
	rest_rot:        [][4]f32,
	orig_rot:        [][4]f32,
) -> f32 {
	if foot_ji < 0 || foot_ji >= n || toe_ji < 0 || toe_ji >= n do return 0
	rest_toe_rel := motion.quat_mul(motion.quat_conj(rest_rot[foot_ji]), rest_rot[toe_ji])
	natural_toe  := motion.quat_mul(orig_rot[foot_ji], rest_toe_rel)
	foot_delta   := motion.quat_mul(orig_rot[foot_ji], motion.quat_conj(rest_rot[foot_ji]))
	toe_axis     := linalg.normalize0(_inv_quat_rotate(foot_delta, {1, 0, 0}))
	if linalg.length2(toe_axis) < 1e-4 do toe_axis = {1, 0, 0}

	toe_dev := motion.quat_mul(orig_rot[toe_ji], motion.quat_conj(natural_toe))
	_, tw := swing_twist_decompose(engine.quat_to_native(toe_dev), toe_axis)
	sin_half := tw.x * toe_axis.x + tw.y * toe_axis.y + tw.z * toe_axis.z
	return 2.0 * math.atan2(sin_half, tw.w)
}

@(private = "file")
_continuity_quat :: #force_inline proc(q: [4]f32, prev: ^[4]f32, frame_idx: int) -> [4]f32 {
	out := motion.quat_normalize_xyzw(q)
	if frame_idx > 0 && _dot4(out, prev^) < 0 {
		out = -out
	}
	prev^ = out
	return out
}

@(private = "file")
_emit_simplified_track :: proc(
	b:           ^motion.Motion_Clip_Builder,
	name:        string,
	target_kind: motion.Motion_Target_Kind,
	times:       []f32,
	values:      []f32,
	tol:         f32,
	channel_id:  u16 = 0,
	target_hash: u64 = 0,
	norm_hash:   u64 = 0,
) {
	n := len(values)
	if n == 0 do return
	min_v := values[0]
	max_v := values[0]
	for v in values[1:] {
		if v < min_v do min_v = v
		if v > max_v do max_v = v
	}
	if n == 1 || (max_v - min_v) <= tol * 0.25 {
		k := [1]engine.F_Curve_Key{
			{t = times[0], value = values[0], interp = .Constant, handle_mode = .Vector},
		}
		motion.motion_clip_builder_add_track(b, name, target_kind, k[:], channel_id = channel_id, target_hash = target_hash, norm_hash = norm_hash)
		return
	}

	keys := engine.fcurve_simplify_rdp(times, values, tol, context.temp_allocator)
	if len(keys) > 0 {
		motion.motion_clip_builder_add_track(b, name, target_kind, keys, channel_id = channel_id, target_hash = target_hash, norm_hash = norm_hash)
	}
}

@(private = "file")
_Extract_Continuity :: struct {
	prev_lk, prev_rk, prev_le, prev_re: [3]f32,
	prev_quats:                         [8][4]f32,
	has_prev:                           bool,
}

@(private = "file")
_extract_control_frame_from_actor_pose :: proc(
	hmap:     Humanoid_Skeleton_Map,
	n:        int,
	metrics:  Skeleton_Proportion_Metrics,
	rest_pos: [][3]f32,
	rest_rot: [][4]f32,
	orig_pos: [][3]f32,
	orig_rot: [][4]f32,
	cf:       ^motion.Control_Frame,
	cont:     ^_Extract_Continuity = nil,
) {
	p_ji    := int(hmap.slots[int(Humanoid_Bone_Slot.Pelvis)])
	s_ji    := int(hmap.slots[int(Humanoid_Bone_Slot.Spine)])
	c_ji    := int(hmap.slots[int(Humanoid_Bone_Slot.Chest)])
	h_ji    := int(hmap.slots[int(Humanoid_Bone_Slot.Head)])
	lt_ji   := int(hmap.slots[int(Humanoid_Bone_Slot.Left_Thigh)])
	lc_ji   := int(hmap.slots[int(Humanoid_Bone_Slot.Left_Calf)])
	lf_ji   := int(hmap.slots[int(Humanoid_Bone_Slot.Left_Foot)])
	ltoe_ji := int(hmap.slots[int(Humanoid_Bone_Slot.Left_Toe)])
	rt_ji   := int(hmap.slots[int(Humanoid_Bone_Slot.Right_Thigh)])
	rc_ji   := int(hmap.slots[int(Humanoid_Bone_Slot.Right_Calf)])
	rf_ji   := int(hmap.slots[int(Humanoid_Bone_Slot.Right_Foot)])
	rtoe_ji := int(hmap.slots[int(Humanoid_Bone_Slot.Right_Toe)])
	lua_ji  := int(hmap.slots[int(Humanoid_Bone_Slot.Left_UpperArm)])
	lla_ji  := int(hmap.slots[int(Humanoid_Bone_Slot.Left_LowerArm)])
	lh_ji   := int(hmap.slots[int(Humanoid_Bone_Slot.Left_Hand)])
	rua_ji  := int(hmap.slots[int(Humanoid_Bone_Slot.Right_UpperArm)])
	rla_ji  := int(hmap.slots[int(Humanoid_Bone_Slot.Right_LowerArm)])
	rh_ji   := int(hmap.slots[int(Humanoid_Bone_Slot.Right_Hand)])

	l_leg_u := linalg.length(rest_pos[lc_ji] - rest_pos[lt_ji]) if (lt_ji >= 0 && lc_ji >= 0) else f32(0.4)
	r_leg_u := linalg.length(rest_pos[rc_ji] - rest_pos[rt_ji]) if (rt_ji >= 0 && rc_ji >= 0) else f32(0.4)
	l_arm_u := linalg.length(rest_pos[lla_ji] - rest_pos[lua_ji]) if (lua_ji >= 0 && lla_ji >= 0) else f32(0.3)
	r_arm_u := linalg.length(rest_pos[rla_ji] - rest_pos[rua_ji]) if (rua_ji >= 0 && rla_ji >= 0) else f32(0.3)

	fi := 1 if (cont != nil && cont.has_prev) else 0
	cont_q :: #force_inline proc(q: [4]f32, cont: ^_Extract_Continuity, slot, fi: int) -> [4]f32 {
		if cont != nil do return _continuity_quat(q, &cont.prev_quats[slot], fi)
		return motion.quat_normalize_xyzw(q)
	}

	pelvis_delta := engine.QUAT_IDENTITY
	if p_ji >= 0 && p_ji < n {
		cf.pelvis_pos = _to_canon_pos(orig_pos[p_ji], metrics)
		raw_pq := motion.quat_mul(orig_rot[p_ji], motion.quat_conj(rest_rot[p_ji]))
		cf.pelvis_rot = cont_q(raw_pq, cont, 0, fi)
		pelvis_delta = cf.pelvis_rot
	}

	spine_delta := pelvis_delta
	if s_ji >= 0 && s_ji < n {
		raw_sq := motion.quat_mul(orig_rot[s_ji], motion.quat_conj(motion.quat_mul(pelvis_delta, rest_rot[s_ji])))
		cf.spine_rot = cont_q(raw_sq, cont, 1, fi)
		spine_delta = motion.quat_mul(orig_rot[s_ji], motion.quat_conj(rest_rot[s_ji]))
	}

	chest_delta := spine_delta
	if c_ji >= 0 && c_ji < n {
		raw_cq := motion.quat_mul(orig_rot[c_ji], motion.quat_conj(motion.quat_mul(spine_delta, rest_rot[c_ji])))
		cf.chest_rot = cont_q(raw_cq, cont, 2, fi)
		chest_delta = motion.quat_mul(orig_rot[c_ji], motion.quat_conj(rest_rot[c_ji]))
	}

	if h_ji >= 0 && h_ji < n {
		cf.head_pos = _to_canon_pos(orig_pos[h_ji], metrics)
		lean_neck_delta := engine.QUAT_IDENTITY
		if c_ji >= 0 && c_ji < n {
			rest_neck_dir := linalg.normalize0(rest_pos[h_ji] - rest_pos[c_ji])
			if linalg.length2(rest_neck_dir) < 0.001 do rest_neck_dir = {0, 1, 0}
			natural_neck_dir := linalg.normalize0(_quat_rotate(chest_delta, rest_neck_dir))
			to_head_target := orig_pos[h_ji] - orig_pos[c_ji]
			if linalg.length2(to_head_target) > 0.001 {
				target_neck_dir := linalg.normalize0(to_head_target)
				lean_neck_delta = from_to_rotation(natural_neck_dir, target_neck_dir)
			}
		}
		base_h_rot := motion.quat_mul(chest_delta, rest_rot[h_ji])
		raw_hq := motion.quat_mul(motion.quat_conj(lean_neck_delta), motion.quat_mul(orig_rot[h_ji], motion.quat_conj(base_h_rot)))
		cf.head_rot = cont_q(raw_hq, cont, 3, fi)
	}

	if lt_ji >= 0 && lc_ji >= 0 && lf_ji >= 0 {
		cf.left_foot_pos = _to_canon_pos(orig_pos[lf_ji], metrics)
		cf.left_foot_rot = cont_q(motion.quat_mul(orig_rot[lf_ji], motion.quat_conj(rest_rot[lf_ji])), cont, 4, fi)
		ud := motion.quat_mul(orig_rot[lt_ji], motion.quat_conj(rest_rot[lt_ji]))
		prev_d := cont.prev_lk if cont != nil else [3]f32{}
		pole_a, dir_a := _extract_pole_singularity_safe(orig_pos[lt_ji], orig_pos[lc_ji], orig_pos[lf_ji], l_leg_u, ud, {0, 0, 1}, l_leg_u * 1.1, prev_d, fi > 0)
		if cont != nil do cont.prev_lk = dir_a
		cf.left_knee_pole = _to_canon_pos(pole_a, metrics)
		cf.left_toe_pitch = _extract_toe_pitch(lf_ji, ltoe_ji, n, rest_rot[:n], orig_rot[:n])
	}

	if rt_ji >= 0 && rc_ji >= 0 && rf_ji >= 0 {
		cf.right_foot_pos = _to_canon_pos(orig_pos[rf_ji], metrics)
		cf.right_foot_rot = cont_q(motion.quat_mul(orig_rot[rf_ji], motion.quat_conj(rest_rot[rf_ji])), cont, 5, fi)
		ud := motion.quat_mul(orig_rot[rt_ji], motion.quat_conj(rest_rot[rt_ji]))
		prev_d := cont.prev_rk if cont != nil else [3]f32{}
		pole_a, dir_a := _extract_pole_singularity_safe(orig_pos[rt_ji], orig_pos[rc_ji], orig_pos[rf_ji], r_leg_u, ud, {0, 0, 1}, r_leg_u * 1.1, prev_d, fi > 0)
		if cont != nil do cont.prev_rk = dir_a
		cf.right_knee_pole = _to_canon_pos(pole_a, metrics)
		cf.right_toe_pitch = _extract_toe_pitch(rf_ji, rtoe_ji, n, rest_rot[:n], orig_rot[:n])
	}

	if lua_ji >= 0 && lla_ji >= 0 && lh_ji >= 0 {
		cf.left_hand_pos = _to_canon_pos(orig_pos[lh_ji], metrics)
		cf.left_hand_rot = cont_q(motion.quat_mul(orig_rot[lh_ji], motion.quat_conj(rest_rot[lh_ji])), cont, 6, fi)
		ud := motion.quat_mul(orig_rot[lua_ji], motion.quat_conj(rest_rot[lua_ji]))
		prev_d := cont.prev_le if cont != nil else [3]f32{}
		pole_a, dir_a := _extract_pole_singularity_safe(orig_pos[lua_ji], orig_pos[lla_ji], orig_pos[lh_ji], l_arm_u, ud, {0, 0, -1}, l_arm_u * 1.1, prev_d, fi > 0)
		if cont != nil do cont.prev_le = dir_a
		cf.left_elbow_pole = _to_canon_pos(pole_a, metrics)
	}

	if rua_ji >= 0 && rla_ji >= 0 && rh_ji >= 0 {
		cf.right_hand_pos = _to_canon_pos(orig_pos[rh_ji], metrics)
		cf.right_hand_rot = cont_q(motion.quat_mul(orig_rot[rh_ji], motion.quat_conj(rest_rot[rh_ji])), cont, 7, fi)
		ud := motion.quat_mul(orig_rot[rua_ji], motion.quat_conj(rest_rot[rua_ji]))
		prev_d := cont.prev_re if cont != nil else [3]f32{}
		pole_a, dir_a := _extract_pole_singularity_safe(orig_pos[rua_ji], orig_pos[rla_ji], orig_pos[rh_ji], r_arm_u, ud, {0, 0, -1}, r_arm_u * 1.1, prev_d, fi > 0)
		if cont != nil do cont.prev_re = dir_a
		cf.right_elbow_pole = _to_canon_pos(pole_a, metrics)
	}

	if cont != nil do cont.has_prev = true
}

// Worker-safe, zero-allocation single-frame Pose_SOA -> Control_Frame extractor so
// Body Harmonics `rig_eval_proc` callbacks can modify Control_Frame effectors cleanly
// on top of any `Skeleton_Clip` or mixed crossfade pose.
extract_control_frame_from_pose_soa :: proc(
	pose:      motion.Pose_SOA,
	skel:      engine.Skeleton_Data,
	out_frame: ^motion.Control_Frame,
) -> bool {
	if out_frame == nil do return false
	n := min(pose.joint_count, min(len(skel.parent_indices), len(skel.topo_order)))
	if n <= 0 || n > MAX_RIG_SOLVER_JOINTS do return false
	if len(skel.rest_local_pos) < n || len(skel.rest_local_rot) < n || len(skel.rest_local_scale) < n do return false

	hmap := humanoid_map_from_skeleton(skel)
	if !hmap.valid do return false

	rest_pos_buf: [MAX_RIG_SOLVER_JOINTS][3]f32
	rest_rot_buf: [MAX_RIG_SOLVER_JOINTS][4]f32
	rest_scl_buf: [MAX_RIG_SOLVER_JOINTS][3]f32
	rest_pos: [][3]f32
	rest_rot: [][4]f32
	if len(skel.rest_actor_pos) >= n && len(skel.rest_actor_rot) >= n && len(skel.rest_actor_scale) >= n {
		rest_pos = skel.rest_actor_pos[:n]
		rest_rot = skel.rest_actor_rot[:n]
	} else {
		fk_compute_actor_space(n, skel, skel.rest_local_pos, skel.rest_local_rot, skel.rest_local_scale, rest_pos_buf[:n], rest_rot_buf[:n], rest_scl_buf[:n])
		rest_pos = rest_pos_buf[:n]
		rest_rot = rest_rot_buf[:n]
	}
	metrics := compute_skeleton_metrics(hmap, rest_pos)

	orig_pos: [MAX_RIG_SOLVER_JOINTS][3]f32
	orig_rot: [MAX_RIG_SOLVER_JOINTS][4]f32
	orig_scl: [MAX_RIG_SOLVER_JOINTS][3]f32
	fk_compute_actor_space(n, skel, pose.pos, pose.rot, pose.scale, orig_pos[:n], orig_rot[:n], orig_scl[:n])

	out_frame^ = motion.control_frame_default()
	_extract_control_frame_from_actor_pose(hmap, n, metrics, rest_pos, rest_rot, orig_pos[:n], orig_rot[:n], out_frame, nil)
	return true
}

// Inverts a skeleton Motion_Clip into a portable `HTMOT001` `.Control_Rig_Sequence`.
// Produces height/proportion-normalized Control_Frame F_Curve tracks with singularity-safe
// pole extraction, optional per-bone residual delta rotations, and copied clip events.
invert_clip_to_control_rig_sequence :: proc(
	src_clip:      ^motion.Motion_Clip,
	skel:          engine.Skeleton_Data,
	joint_names:   []string,
	inverse_binds: []matrix[4, 4]f32,
	opts := DEFAULT_INVERT_OPTIONS,
	alloc := context.allocator,
) -> (raw_htmot: []u8, ok: bool) {
	_ = inverse_binds
	if src_clip == nil do return nil, false
	n := min(len(skel.parent_indices), len(skel.topo_order))
	if n <= 0 || n > MAX_RIG_SOLVER_JOINTS do return nil, false
	if len(skel.rest_local_pos) < n || len(skel.rest_local_rot) < n || len(skel.rest_local_scale) < n {
		return nil, false
	}

	hmap := humanoid_map_from_skeleton(skel)
	if !hmap.valid do return nil, false

	eff_rate := opts.sample_rate > 1.0 ? opts.sample_rate : 30.0
	dur := max(src_clip.duration, f32(0.0))
	frame_count := 1
	if dur > 1e-5 {
		frame_count = max(int(math.ceil(dur * eff_rate)) + 1, 2)
	}

	times := make([]f32, frame_count, context.temp_allocator)
	for fi in 0 ..< frame_count {
		times[fi] = dur * (f32(fi) / f32(frame_count - 1)) if frame_count > 1 else 0.0
	}

	binding := make([dynamic]i16, context.temp_allocator)
	motion.motion_bind_clip_to_skeleton(src_clip, skel, &binding)
	hints := make([]u32, len(src_clip.tracks), context.temp_allocator)

	rest_pos: [MAX_RIG_SOLVER_JOINTS][3]f32
	rest_rot: [MAX_RIG_SOLVER_JOINTS][4]f32
	rest_scl: [MAX_RIG_SOLVER_JOINTS][3]f32
	fk_compute_actor_space(n, skel, skel.rest_local_pos, skel.rest_local_rot, skel.rest_local_scale, rest_pos[:n], rest_rot[:n], rest_scl[:n])
	metrics := compute_skeleton_metrics(hmap, rest_pos[:n])

	orig_storage: motion.Pose_SOA_Storage
	motion.pose_soa_storage_resize(&orig_storage, n, context.temp_allocator)
	orig_pose := motion.pose_soa_storage_view(&orig_storage)

	// Mark joints driven directly by the analytical ControlRig solver so residuals are baked
	// strictly for secondary non-IK bones (clavicles, extra spine/neck segments, fingers).
	ctrl_driven: [MAX_RIG_SOLVER_JOINTS]bool
	for si in 0 ..< HUMANOID_SLOT_COUNT {
		ji := int(hmap.slots[si])
		if ji >= 0 && ji < n do ctrl_driven[ji] = true
	}

	// Flatten channel curves across frames in SoA layout for direct RDP decimation.
	chan_samples := make([][]f32, motion.CONTROL_CHANNEL_COUNT, context.temp_allocator)
	for ci in 0 ..< motion.CONTROL_CHANNEL_COUNT {
		chan_samples[ci] = make([]f32, frame_count, context.temp_allocator)
	}

	res_samples: [4][][]f32
	max_res_angle: []f32
	prev_res: [][4]f32
	if opts.include_residuals {
		for c in 0 ..< 4 {
			res_samples[c] = make([][]f32, n, context.temp_allocator)
			for ji in 0 ..< n {
				res_samples[c][ji] = make([]f32, frame_count, context.temp_allocator)
			}
		}
		max_res_angle = make([]f32, n, context.temp_allocator)
		prev_res = make([][4]f32, n, context.temp_allocator)
		for ji in 0 ..< n do prev_res[ji] = engine.QUAT_IDENTITY
	}

	cont := _Extract_Continuity{
		prev_quats = {
			engine.QUAT_IDENTITY, engine.QUAT_IDENTITY, engine.QUAT_IDENTITY, engine.QUAT_IDENTITY,
			engine.QUAT_IDENTITY, engine.QUAT_IDENTITY, engine.QUAT_IDENTITY, engine.QUAT_IDENTITY,
		},
	}

	orig_pos: [MAX_RIG_SOLVER_JOINTS][3]f32
	orig_rot: [MAX_RIG_SOLVER_JOINTS][4]f32
	orig_scl: [MAX_RIG_SOLVER_JOINTS][3]f32

	for fi in 0 ..< frame_count {
		t := times[fi]
		motion.pose_soa_reset_to_rest(&orig_pose, skel)
		cf := motion.control_frame_default()

		motion.motion_clip_sample(src_clip, binding[:], t, hints[:], &orig_pose, nil, nil, &cf)
		fk_compute_actor_space(n, skel, orig_pose.pos, orig_pose.rot, orig_pose.scale, orig_pos[:n], orig_rot[:n], orig_scl[:n])
		_extract_control_frame_from_actor_pose(hmap, n, metrics, rest_pos[:n], rest_rot[:n], orig_pos[:n], orig_rot[:n], &cf, &cont)

		cf.residual_weight = 1.0 if opts.include_residuals else 0.0
		for ci in 0 ..< motion.CONTROL_CHANNEL_COUNT {
			chan_samples[ci][fi] = motion.control_frame_get_channel(&cf, motion.Control_Channel_ID(ci))
		}

		if opts.include_residuals {
			for ji in 0 ..< n {
				if ctrl_driven[ji] do continue
				rq := motion.quat_mul(motion.quat_conj(skel.rest_local_rot[ji]), orig_pose.rot[ji])
				ang := _quat_angle_rad(rq)
				if ang > max_res_angle[ji] do max_res_angle[ji] = ang
				rq = _continuity_quat(rq, &prev_res[ji], fi)
				res_samples[0][ji][fi] = rq.x
				res_samples[1][ji][fi] = rq.y
				res_samples[2][ji][fi] = rq.z
				res_samples[3][ji][fi] = rq.w
			}
		}
	}

	skel_hash := motion.motion_compute_skeleton_hash(skel.joint_norm_hashes)
	builder: motion.Motion_Clip_Builder
	motion.motion_clip_builder_init(
		&builder,
		kind                 = .Control_Rig_Sequence,
		wrap                 = src_clip.wrap,
		sample_rate          = eff_rate,
		source_skeleton_hash = skel_hash,
		alloc                = context.temp_allocator,
	)
	defer motion.motion_clip_builder_destroy(&builder)
	builder.duration = dur
	builder.flags = src_clip.flags

	for ci in 0 ..< motion.CONTROL_CHANNEL_COUNT {
		cid := motion.Control_Channel_ID(ci)
		tol := opts.pos_tolerance
		#partial switch cid {
		case .Pelvis_Rot_X ..= .Pelvis_Rot_W,
		     .Spine_Rot_X ..= .Spine_Rot_W,
		     .Chest_Rot_X ..= .Chest_Rot_W,
		     .Head_Rot_X ..= .Head_Rot_W,
		     .Left_Foot_Rot_X ..= .Left_Foot_Rot_W,
		     .Right_Foot_Rot_X ..= .Right_Foot_Rot_W,
		     .Left_Hand_Rot_X ..= .Left_Hand_Rot_W,
		     .Right_Hand_Rot_X ..= .Right_Hand_Rot_W:
			tol = opts.rot_tolerance
		case .Left_Toe_Pitch, .Right_Toe_Pitch, .Residual_Weight:
			tol = opts.angle_tolerance
		}

		cname := motion.control_channel_name(cid)
		grp := motion.control_channel_group(cid)
		_emit_simplified_track(
			&builder,
			cname,
			.Control_Float,
			times,
			chan_samples[ci],
			tol,
			channel_id  = u16(cid),
			target_hash = u64(cid) + 1,
			norm_hash   = u64(grp),
		)
	}

	if opts.include_residuals {
		RES_KINDS := [4]motion.Motion_Target_Kind{.Residual_Rot_X, .Residual_Rot_Y, .Residual_Rot_Z, .Residual_Rot_W}
		for ji in 0 ..< n {
			if ctrl_driven[ji] do continue
			if max_res_angle[ji] < opts.min_residual_angle_rad do continue
			if ji >= len(joint_names) || len(joint_names[ji]) == 0 do continue
			jname := joint_names[ji]
			th := skel.joint_name_hashes[ji] if ji < len(skel.joint_name_hashes) else 0
			nh := skel.joint_norm_hashes[ji] if ji < len(skel.joint_norm_hashes) else 0
			for c in 0 ..< 4 {
				_emit_simplified_track(
					&builder,
					jname,
					RES_KINDS[c],
					times,
					res_samples[c][ji],
					opts.residual_tolerance,
					target_hash = th,
					norm_hash   = nh,
				)
			}
		}
	}

	for ev in src_clip.events {
		ename := motion.motion_clip_event_name(src_clip, ev)
		if len(ename) > 0 {
			motion.motion_clip_builder_add_event(&builder, ename, ev.time, ev.payload_f32, ev.flags)
		}
	}

	blob := motion.motion_clip_encode(&builder, alloc)
	return blob, len(blob) > 0
}
