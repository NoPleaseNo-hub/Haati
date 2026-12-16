package control_rig

import "base:runtime"
import "core:math"
import "core:math/linalg"
import engine "haati:engine"
import motion "haati:packages/motion"

MAX_RIG_SOLVER_JOINTS :: 512
CANON_PELVIS_HEIGHT :: f32(0.95)

// Height & proportion calibration between canonical Control_Frame space and target Skeleton_Data.
Skeleton_Proportion_Metrics :: struct {
	ground_y:        f32,
	pelvis_h:        f32,
	scale_to_target: f32,
	scale_to_canon:  f32,
}

@(init)
_register_control_rig_motion_solver :: proc "contextless" () {
	context = runtime.default_context()
	motion.motion_register_control_solver(solve_control_frame_to_pose_soa)
	motion.motion_register_control_extractor(extract_control_frame_from_pose_soa)
}

@(private = "package")
_quat_rotate :: #force_inline proc(q: [4]f32, v: [3]f32) -> [3]f32 {
	return linalg.quaternion128_mul_vector3(engine.quat_to_native(motion.quat_normalize_xyzw(q)), v)
}

fk_compute_actor_space :: proc(
	n:          int,
	skel:       engine.Skeleton_Data,
	local_pos:  [][3]f32,
	local_rot:  [][4]f32,
	local_scl:  [][3]f32,
	out_pos:    [][3]f32,
	out_rot:    [][4]f32,
	out_scl:    [][3]f32,
) {
	if n <= 0 || len(skel.topo_order) < n || len(skel.parent_indices) < n do return
	for ji_u16 in skel.topo_order[:n] {
		ji := int(ji_u16)
		if ji < 0 || ji >= n do continue
		lp := local_pos[ji]
		lr := motion.quat_normalize_xyzw(local_rot[ji])
		ls := local_scl[ji]
		p := int(skel.parent_indices[ji])
		if p >= 0 && p < n {
			out_pos[ji] = out_pos[p] + _quat_rotate(out_rot[p], out_scl[p] * lp)
			out_rot[ji] = motion.quat_mul(out_rot[p], lr)
			out_scl[ji] = out_scl[p] * ls
		} else {
			out_pos[ji] = lp
			out_rot[ji] = lr
			out_scl[ji] = ls
		}
	}
}

compute_skeleton_metrics :: proc(hmap: Humanoid_Skeleton_Map, rest_pos: [][3]f32) -> Skeleton_Proportion_Metrics {
	n := len(rest_pos)
	lf := int(hmap.slots[int(Humanoid_Bone_Slot.Left_Foot)])
	rf := int(hmap.slots[int(Humanoid_Bone_Slot.Right_Foot)])
	ground_y: f32 = 0.0
	if lf >= 0 && lf < n && rf >= 0 && rf < n {
		ground_y = 0.5 * (rest_pos[lf].y + rest_pos[rf].y)
	} else if lf >= 0 && lf < n {
		ground_y = rest_pos[lf].y
	} else if rf >= 0 && rf < n {
		ground_y = rest_pos[rf].y
	}

	pv := int(hmap.slots[int(Humanoid_Bone_Slot.Pelvis)])
	pelvis_h := CANON_PELVIS_HEIGHT
	if pv >= 0 && pv < n {
		pelvis_h = max(rest_pos[pv].y - ground_y, f32(0.1))
	}

	return Skeleton_Proportion_Metrics{
		ground_y        = ground_y,
		pelvis_h        = pelvis_h,
		scale_to_target = pelvis_h / CANON_PELVIS_HEIGHT,
		scale_to_canon  = CANON_PELVIS_HEIGHT / pelvis_h,
	}
}

@(private = "file")
_map_canon_to_target :: #force_inline proc(canon: [3]f32, m: Skeleton_Proportion_Metrics) -> [3]f32 {
	return {0.0, m.ground_y, 0.0} + canon * m.scale_to_target
}

@(private = "file")
_set_joint_actor_rot :: #force_inline proc(
	ji:               int,
	target_actor_rot: [4]f32,
	n:                int,
	skel:             engine.Skeleton_Data,
	cur_rot:          [][4]f32,
	pose:             ^motion.Pose_SOA,
) {
	if ji < 0 || ji >= n do return
	target := motion.quat_normalize_xyzw(target_actor_rot)
	p := int(skel.parent_indices[ji])
	if p >= 0 && p < n {
		pose.rot[ji] = motion.quat_mul(motion.quat_conj(cur_rot[p]), target)
	} else {
		pose.rot[ji] = target
	}
	cur_rot[ji] = target
}

@(private = "file")
_set_joint_actor_pos :: #force_inline proc(
	ji:               int,
	target_actor_pos: [3]f32,
	n:                int,
	skel:             engine.Skeleton_Data,
	cur_pos:          [][3]f32,
	cur_rot:          [][4]f32,
	cur_scl:          [][3]f32,
	pose:             ^motion.Pose_SOA,
) {
	if ji < 0 || ji >= n do return
	p := int(skel.parent_indices[ji])
	if p >= 0 && p < n {
		delta := target_actor_pos - cur_pos[p]
		unrot := _quat_rotate(motion.quat_conj(cur_rot[p]), delta)
		ps := cur_scl[p]
		sx := abs(ps.x) > 1e-6 ? ps.x : f32(1.0)
		sy := abs(ps.y) > 1e-6 ? ps.y : f32(1.0)
		sz := abs(ps.z) > 1e-6 ? ps.z : f32(1.0)
		pose.pos[ji] = {unrot.x / sx, unrot.y / sy, unrot.z / sz}
	} else {
		pose.pos[ji] = target_actor_pos
	}
	cur_pos[ji] = target_actor_pos
}

// Recomputes actor-space FK strictly along the ancestor chain of `target_ji` (O(depth) <= 64),
// keeping intermediate bones (extra spine segments, neck, clavicles, twist bones) exact without
// redundant full-skeleton FK passes.
@(private = "file")
_propagate_chain_fk :: proc(
	target_ji, n: int,
	skel:         engine.Skeleton_Data,
	pose:         ^motion.Pose_SOA,
	cur_pos:      [][3]f32,
	cur_rot:      [][4]f32,
	cur_scl:      [][3]f32,
) {
	if target_ji < 0 || target_ji >= n do return
	chain: [64]int
	depth := 0
	curr := target_ji
	for curr >= 0 && curr < n && depth < len(chain) {
		chain[depth] = curr
		depth += 1
		curr = int(skel.parent_indices[curr])
	}
	for k := depth - 1; k >= 0; k -= 1 {
		ji := chain[k]
		p := int(skel.parent_indices[ji])
		lr := motion.quat_normalize_xyzw(pose.rot[ji])
		if p >= 0 && p < n {
			cur_pos[ji] = cur_pos[p] + _quat_rotate(cur_rot[p], cur_scl[p] * pose.pos[ji])
			cur_rot[ji] = motion.quat_mul(cur_rot[p], lr)
			cur_scl[ji] = cur_scl[p] * pose.scale[ji]
		} else {
			cur_pos[ji] = pose.pos[ji]
			cur_rot[ji] = lr
			cur_scl[ji] = pose.scale[ji]
		}
	}
}

// Worker-safe stack-only Two-Bone Analytical IK solver for Pose_SOA.
@(private = "file")
_solve_two_bone_soa :: proc(
	root_ji, mid_ji, tip_ji: int,
	n:                       int,
	rest_pos:                [][3]f32,
	rest_rot:                [][4]f32,
	cur_pos:                 [][3]f32,
	cur_rot:                 [][4]f32,
	cur_scl:                 [][3]f32,
	skel:                    engine.Skeleton_Data,
	pose:                    ^motion.Pose_SOA,
	target_pos:              [3]f32,
	pole_pos:                [3]f32,
	tip_rot_delta:           [4]f32,
	tip_rot_weight:          f32,
	default_pole_dir:        [3]f32,
	wrist_twist_ratio:       f32,
) {
	if root_ji < 0 || mid_ji < 0 || tip_ji < 0 do return
	if root_ji >= n || mid_ji >= n || tip_ji >= n do return

	_propagate_chain_fk(root_ji, n, skel, pose, cur_pos, cur_rot, cur_scl)
	root_pos := cur_pos[root_ji]
	upper_len := linalg.length(rest_pos[mid_ji] - rest_pos[root_ji])
	lower_len := linalg.length(rest_pos[tip_ji] - rest_pos[mid_ji])
	if upper_len < 0.0001 || lower_len < 0.0001 do return

	to_target := target_pos - root_pos
	dist := linalg.length(to_target)
	min_dist := max(f32(0.001), abs(upper_len - lower_len))
	max_dist := (upper_len + lower_len) * 0.9999
	clamped_dist := clamp(dist, min_dist, max_dist)
	target_dir := linalg.normalize0(to_target)
	if linalg.length2(target_dir) < 0.0001 {
		target_dir = {0, 0, 1}
	}

	cos_alpha := (upper_len * upper_len + clamped_dist * clamped_dist - lower_len * lower_len) / (2.0 * upper_len * clamped_dist)
	cos_alpha = clamp(cos_alpha, f32(-1.0), f32(1.0))
	sin_alpha := math.sqrt(max(f32(0.0), 1.0 - cos_alpha * cos_alpha))

	orig_upper_dir := linalg.normalize0(rest_pos[mid_ji] - rest_pos[root_ji])
	orig_lower_dir := linalg.normalize0(rest_pos[tip_ji] - rest_pos[mid_ji])

	rest_pole_dir := linalg.normalize0(default_pole_dir)
	if linalg.length2(rest_pole_dir) < 0.0001 {
		rest_bend := linalg.cross(orig_upper_dir, orig_lower_dir)
		if linalg.length2(rest_bend) < 0.0001 {
			fb: [3]f32 = {1, 0, 0} if abs(orig_upper_dir.y) > 0.9 else {0, 1, 0}
			rest_bend = linalg.cross(fb, orig_upper_dir)
		}
		rest_pole_dir = linalg.normalize0(linalg.cross(linalg.normalize0(rest_bend), orig_upper_dir))
	}

	to_pole := pole_pos - root_pos
	pole_perp := to_pole - target_dir * linalg.dot(to_pole, target_dir)
	pole_dir: [3]f32
	if linalg.length2(pole_perp) > 0.0001 {
		pole_dir = linalg.normalize0(pole_perp)
	} else {
		delta_to_target := from_to_rotation(orig_upper_dir, target_dir)
		cand_pole := linalg.normalize0(_quat_rotate(delta_to_target, rest_pole_dir))
		cand_perp := cand_pole - target_dir * linalg.dot(cand_pole, target_dir)
		pole_dir = rest_pole_dir if linalg.length2(cand_perp) < 0.0001 else linalg.normalize0(cand_perp)
	}

	proj_pos := root_pos + target_dir * (upper_len * cos_alpha)
	solved_mid_pos := proj_pos + pole_dir * (upper_len * sin_alpha)
	clamped_target := root_pos + target_dir * clamped_dist

	solved_upper_dir := linalg.normalize0(solved_mid_pos - root_pos)
	solved_lower_dir := linalg.normalize0(clamped_target - solved_mid_pos)

	delta_upper_dir := from_to_rotation(orig_upper_dir, solved_upper_dir)
	orig_bend_plane_normal := linalg.normalize0(linalg.cross(orig_upper_dir, rest_pole_dir))
	solved_bend_normal     := linalg.normalize0(linalg.cross(target_dir, pole_dir))

	solved_upper_rot: [4]f32
	if linalg.length2(orig_bend_plane_normal) > 0.0001 && linalg.length2(solved_bend_normal) > 0.0001 {
		interim_normal := _quat_rotate(delta_upper_dir, orig_bend_plane_normal)
		delta_twist: [4]f32
		if linalg.dot(interim_normal, solved_bend_normal) < -0.9999 && linalg.length2(solved_upper_dir) > 0.0001 {
			delta_twist = engine.quat_from_native(safe_quat_native(linalg.quaternion_angle_axis_f32(math.PI, solved_upper_dir)))
		} else {
			delta_twist = from_to_rotation(interim_normal, solved_bend_normal)
		}
		solved_upper_rot = motion.quat_mul(delta_twist, motion.quat_mul(delta_upper_dir, rest_rot[root_ji]))
	} else {
		solved_upper_rot = motion.quat_mul(delta_upper_dir, rest_rot[root_ji])
	}
	_set_joint_actor_rot(root_ji, solved_upper_rot, n, skel, cur_rot, pose)
	_propagate_chain_fk(mid_ji, n, skel, pose, cur_pos, cur_rot, cur_scl)

	// Lower bone with 180-degree hinge-flip guard along solved_bend_normal.
	upper_rot_change := motion.quat_mul(solved_upper_rot, motion.quat_conj(rest_rot[root_ji]))
	current_lower_dir := linalg.normalize0(_quat_rotate(upper_rot_change, orig_lower_dir))
	delta_lower_dir: [4]f32
	if linalg.dot(current_lower_dir, solved_lower_dir) < -0.999 && linalg.length2(solved_bend_normal) > 0.0001 {
		delta_lower_dir = engine.quat_from_native(safe_quat_native(linalg.quaternion_angle_axis_f32(math.PI, solved_bend_normal)))
	} else {
		delta_lower_dir = from_to_rotation(current_lower_dir, solved_lower_dir)
	}
	solved_lower_rot := motion.quat_mul(delta_lower_dir, motion.quat_mul(upper_rot_change, rest_rot[mid_ji]))
	_set_joint_actor_rot(mid_ji, solved_lower_rot, n, skel, cur_rot, pose)
	_propagate_chain_fk(tip_ji, n, skel, pose, cur_pos, cur_rot, cur_scl)

	// Tip bone orientation blending.
	lower_rot_change := motion.quat_mul(solved_lower_rot, motion.quat_conj(rest_rot[mid_ji]))
	natural_tip_rot := motion.quat_mul(lower_rot_change, rest_rot[tip_ji])
	control_tip_rot := motion.quat_mul(safe_quat(tip_rot_delta), rest_rot[tip_ji])
	alpha := clamp(tip_rot_weight, f32(0.0), f32(1.0))
	final_tip_rot: [4]f32
	if alpha >= 0.999 {
		final_tip_rot = control_tip_rot
	} else if alpha <= 0.015 {
		final_tip_rot = natural_tip_rot
	} else {
		final_tip_rot = motion.quat_nlerp(natural_tip_rot, control_tip_rot, alpha)
	}
	_set_joint_actor_rot(tip_ji, final_tip_rot, n, skel, cur_rot, pose)

	// Optional forearm wrist twist distribution along lower limb axis.
	if wrist_twist_ratio > 0.001 && linalg.length2(solved_lower_dir) > 0.0001 {
		lower_n := safe_quat_native(engine.quat_to_native(solved_lower_rot))
		tip_n := safe_quat_native(engine.quat_to_native(final_tip_rot))
		rel_wrist_rot := linalg.quaternion_inverse(lower_n) * tip_n
		local_axis := linalg.quaternion128_mul_vector3(linalg.quaternion_inverse(lower_n), solved_lower_dir)

		rest_mid_n := safe_quat_native(engine.quat_to_native(rest_rot[mid_ji]))
		rest_tip_n := safe_quat_native(engine.quat_to_native(rest_rot[tip_ji]))
		expected_rest_rel := safe_quat_native(linalg.quaternion_inverse(rest_mid_n) * rest_tip_n)

		active_wrist_delta := rel_wrist_rot * linalg.quaternion_inverse(expected_rest_rel)
		_, twist := swing_twist_decompose(active_wrist_delta, local_axis)
		forearm_twist := linalg.quaternion_slerp(quaternion128(1), twist, clamp(wrist_twist_ratio, f32(0.0), f32(1.0)))
		new_forearm_rot := motion.quat_normalize_xyzw(engine.quat_from_native(safe_quat_native(lower_n * forearm_twist)))
		_set_joint_actor_rot(mid_ji, new_forearm_rot, n, skel, cur_rot, pose)
		_propagate_chain_fk(tip_ji, n, skel, pose, cur_pos, cur_rot, cur_scl)
		_set_joint_actor_rot(tip_ji, final_tip_rot, n, skel, cur_rot, pose)
	}
}

// Pure thread-safe, zero-allocation Control_Frame -> Pose_SOA analytical IK solver.
// Registered into `core_components/motion` at `@(init)` so `MotionPlayer` workers execute
// `Control_Rig_Sequence` clips in parallel via `job_parallel_for` without touching ECS.
solve_control_frame_to_pose_soa :: proc(
	frame:         ^motion.Control_Frame,
	skel:          engine.Skeleton_Data,
	joint_names:   []string,
	inverse_binds: []matrix[4, 4]f32,
	out_pose:      ^motion.Pose_SOA,
	user_data:     rawptr,
) -> bool {
	_ = joint_names
	_ = inverse_binds
	_ = user_data
	if frame == nil || out_pose == nil do return false

	n := min(out_pose.joint_count, min(len(skel.parent_indices), len(skel.topo_order)))
	if n <= 0 || n > MAX_RIG_SOLVER_JOINTS do return false
	if len(skel.rest_local_pos) < n || len(skel.rest_local_rot) < n || len(skel.rest_local_scale) < n do return false

	hmap := humanoid_map_from_skeleton(skel)
	if !hmap.valid do return false

	rest_pos_buf: [MAX_RIG_SOLVER_JOINTS][3]f32
	rest_rot_buf: [MAX_RIG_SOLVER_JOINTS][4]f32
	rest_scl_buf: [MAX_RIG_SOLVER_JOINTS][3]f32
	cur_pos:      [MAX_RIG_SOLVER_JOINTS][3]f32
	cur_rot:      [MAX_RIG_SOLVER_JOINTS][4]f32
	cur_scl:      [MAX_RIG_SOLVER_JOINTS][3]f32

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
	fk_compute_actor_space(n, skel, out_pose.pos, out_pose.rot, out_pose.scale, cur_pos[:n], cur_rot[:n], cur_scl[:n])

	// 1. Pelvis position & rotation relative to rest pose.
	p_ji := int(hmap.slots[int(Humanoid_Bone_Slot.Pelvis)])
	pelvis_delta := engine.QUAT_IDENTITY
	if p_ji >= 0 && p_ji < n {
		_propagate_chain_fk(p_ji, n, skel, out_pose, cur_pos[:n], cur_rot[:n], cur_scl[:n])
		target_p_pos := _map_canon_to_target(frame.pelvis_pos, metrics)
		_set_joint_actor_pos(p_ji, target_p_pos, n, skel, cur_pos[:n], cur_rot[:n], cur_scl[:n], out_pose)

		p_q := motion.quat_nlerp(engine.QUAT_IDENTITY, motion.quat_normalize_xyzw(frame.pelvis_rot), clamp(frame.pelvis_rot_weight, f32(0.0), f32(1.0)))
		target_p_rot := motion.quat_mul(p_q, rest_rot[p_ji])
		_set_joint_actor_rot(p_ji, target_p_rot, n, skel, cur_rot[:n], out_pose)
		pelvis_delta = motion.quat_mul(cur_rot[p_ji], motion.quat_conj(rest_rot[p_ji]))
	}

	// 2. Spine (inherits pelvis_delta; propagate chain so intermediate spine bones don't double-rotate)
	s_ji := int(hmap.slots[int(Humanoid_Bone_Slot.Spine)])
	spine_delta := pelvis_delta
	if s_ji >= 0 && s_ji < n {
		_propagate_chain_fk(s_ji, n, skel, out_pose, cur_pos[:n], cur_rot[:n], cur_scl[:n])
		s_q := motion.quat_nlerp(engine.QUAT_IDENTITY, motion.quat_normalize_xyzw(frame.spine_rot), clamp(frame.spine_rot_weight, f32(0.0), f32(1.0)))
		target_s_rot := motion.quat_mul(s_q, motion.quat_mul(pelvis_delta, rest_rot[s_ji]))
		_set_joint_actor_rot(s_ji, target_s_rot, n, skel, cur_rot[:n], out_pose)
		spine_delta = motion.quat_mul(cur_rot[s_ji], motion.quat_conj(rest_rot[s_ji]))
	}

	// 3. Chest (inherits spine_delta)
	c_ji := int(hmap.slots[int(Humanoid_Bone_Slot.Chest)])
	chest_delta := spine_delta
	if c_ji >= 0 && c_ji < n {
		_propagate_chain_fk(c_ji, n, skel, out_pose, cur_pos[:n], cur_rot[:n], cur_scl[:n])
		c_q := motion.quat_nlerp(engine.QUAT_IDENTITY, motion.quat_normalize_xyzw(frame.chest_rot), clamp(frame.chest_rot_weight, f32(0.0), f32(1.0)))
		target_c_rot := motion.quat_mul(c_q, motion.quat_mul(spine_delta, rest_rot[c_ji]))
		_set_joint_actor_rot(c_ji, target_c_rot, n, skel, cur_rot[:n], out_pose)
		chest_delta = motion.quat_mul(cur_rot[c_ji], motion.quat_conj(rest_rot[c_ji]))
	}

	// 4. Head (inherits chest_delta + neck-lean from head_pos + optional clamped LookAt)
	h_ji := int(hmap.slots[int(Humanoid_Bone_Slot.Head)])
	if h_ji >= 0 && h_ji < n {
		_propagate_chain_fk(h_ji, n, skel, out_pose, cur_pos[:n], cur_rot[:n], cur_scl[:n])
		lean_neck_delta := engine.QUAT_IDENTITY
		if c_ji >= 0 && c_ji < n && linalg.length2(frame.head_pos) > 1e-6 {
			rest_neck_dir := linalg.normalize0(rest_pos[h_ji] - rest_pos[c_ji])
			if linalg.length2(rest_neck_dir) < 0.001 do rest_neck_dir = {0, 1, 0}
			natural_neck_dir := linalg.normalize0(_quat_rotate(chest_delta, rest_neck_dir))
			target_head_pos := _map_canon_to_target(frame.head_pos, metrics)
			to_head_target := target_head_pos - cur_pos[c_ji]
			if linalg.length2(to_head_target) > 0.001 {
				target_neck_dir := linalg.normalize0(to_head_target)
				lean_neck_delta = from_to_rotation(natural_neck_dir, target_neck_dir)
			}
		}
		h_q := motion.quat_nlerp(engine.QUAT_IDENTITY, motion.quat_normalize_xyzw(frame.head_rot), clamp(frame.head_rot_weight, f32(0.0), f32(1.0)))
		cur_h_rot := motion.quat_mul(lean_neck_delta, motion.quat_mul(h_q, motion.quat_mul(chest_delta, rest_rot[h_ji])))

		la_w := clamp(frame.look_at_weight, f32(0.0), f32(1.0))
		if linalg.length2(frame.look_at_target) > 0.001 && la_w > 0.0001 {
			head_local_fwd := linalg.normalize0(_quat_rotate(motion.quat_conj(rest_rot[h_ji]), {0, 0, 1}))
			head_local_up  := linalg.normalize0(_quat_rotate(motion.quat_conj(rest_rot[h_ji]), {0, 1, 0}))
			face_fwd := linalg.normalize0(_quat_rotate(cur_h_rot, head_local_fwd))
			face_up  := linalg.normalize0(_quat_rotate(cur_h_rot, head_local_up))

			look_pos := _map_canon_to_target(frame.look_at_target, metrics)
			to_look := look_pos - cur_pos[h_ji]
			if linalg.length2(to_look) > 0.0001 {
				target_dir := linalg.normalize0(to_look)
				dot := clamp(linalg.dot(face_fwd, target_dir), f32(-1.0), f32(1.0))
				ang_deg := linalg.to_degrees(math.acos(dot))
				max_deg := f32(85.0)
				if ang_deg > max_deg {
					axis := linalg.normalize0(linalg.cross(face_fwd, target_dir))
					if linalg.length2(axis) < 0.0001 do axis = face_up
					clamp_q := engine.quat_from_native(safe_quat_native(linalg.quaternion_angle_axis_f32(linalg.to_radians(max_deg), axis)))
					target_dir = linalg.normalize0(_quat_rotate(clamp_q, face_fwd))
				}
				aim_q := from_to_rotation(face_fwd, target_dir)
				if la_w < 0.999 {
					aim_q = motion.quat_nlerp(engine.QUAT_IDENTITY, aim_q, la_w)
				}
				cur_h_rot = motion.quat_mul(aim_q, cur_h_rot)
			}
		}
		_set_joint_actor_rot(h_ji, cur_h_rot, n, skel, cur_rot[:n], out_pose)
	}

	// 5. Left & Right Legs + Toes
	lt_ji := int(hmap.slots[int(Humanoid_Bone_Slot.Left_Thigh)])
	lc_ji := int(hmap.slots[int(Humanoid_Bone_Slot.Left_Calf)])
	lf_ji := int(hmap.slots[int(Humanoid_Bone_Slot.Left_Foot)])
	if lt_ji >= 0 && lc_ji >= 0 && lf_ji >= 0 {
		_solve_two_bone_soa(
			lt_ji, lc_ji, lf_ji, n,
			rest_pos, rest_rot, cur_pos[:n], cur_rot[:n], cur_scl[:n], skel, out_pose,
			_map_canon_to_target(frame.left_foot_pos, metrics),
			_map_canon_to_target(frame.left_knee_pole, metrics),
			frame.left_foot_rot,
			frame.left_foot_rot_weight,
			{0, 0, 1},
			0.0,
		)
		ltoe_ji := int(hmap.slots[int(Humanoid_Bone_Slot.Left_Toe)])
		if ltoe_ji >= 0 && ltoe_ji < n {
			_propagate_chain_fk(ltoe_ji, n, skel, out_pose, cur_pos[:n], cur_rot[:n], cur_scl[:n])
			rest_toe_rel := motion.quat_mul(motion.quat_conj(rest_rot[lf_ji]), rest_rot[ltoe_ji])
			natural_toe := motion.quat_mul(cur_rot[lf_ji], rest_toe_rel)
			if abs(frame.left_toe_pitch) > 0.001 {
				foot_delta := motion.quat_mul(cur_rot[lf_ji], motion.quat_conj(rest_rot[lf_ji]))
				toe_axis := linalg.normalize0(_quat_rotate(foot_delta, {1, 0, 0}))
				if linalg.length2(toe_axis) < 0.0001 do toe_axis = {1, 0, 0}
				toe_q := engine.quat_from_native(safe_quat_native(linalg.quaternion_angle_axis_f32(frame.left_toe_pitch, toe_axis)))
				_set_joint_actor_rot(ltoe_ji, motion.quat_mul(toe_q, natural_toe), n, skel, cur_rot[:n], out_pose)
			} else {
				_set_joint_actor_rot(ltoe_ji, natural_toe, n, skel, cur_rot[:n], out_pose)
			}
		}
	}

	rt_ji := int(hmap.slots[int(Humanoid_Bone_Slot.Right_Thigh)])
	rc_ji := int(hmap.slots[int(Humanoid_Bone_Slot.Right_Calf)])
	rf_ji := int(hmap.slots[int(Humanoid_Bone_Slot.Right_Foot)])
	if rt_ji >= 0 && rc_ji >= 0 && rf_ji >= 0 {
		_solve_two_bone_soa(
			rt_ji, rc_ji, rf_ji, n,
			rest_pos, rest_rot, cur_pos[:n], cur_rot[:n], cur_scl[:n], skel, out_pose,
			_map_canon_to_target(frame.right_foot_pos, metrics),
			_map_canon_to_target(frame.right_knee_pole, metrics),
			frame.right_foot_rot,
			frame.right_foot_rot_weight,
			{0, 0, 1},
			0.0,
		)
		rtoe_ji := int(hmap.slots[int(Humanoid_Bone_Slot.Right_Toe)])
		if rtoe_ji >= 0 && rtoe_ji < n {
			_propagate_chain_fk(rtoe_ji, n, skel, out_pose, cur_pos[:n], cur_rot[:n], cur_scl[:n])
			rest_toe_rel := motion.quat_mul(motion.quat_conj(rest_rot[rf_ji]), rest_rot[rtoe_ji])
			natural_toe := motion.quat_mul(cur_rot[rf_ji], rest_toe_rel)
			if abs(frame.right_toe_pitch) > 0.001 {
				foot_delta := motion.quat_mul(cur_rot[rf_ji], motion.quat_conj(rest_rot[rf_ji]))
				toe_axis := linalg.normalize0(_quat_rotate(foot_delta, {1, 0, 0}))
				if linalg.length2(toe_axis) < 0.0001 do toe_axis = {1, 0, 0}
				toe_q := engine.quat_from_native(safe_quat_native(linalg.quaternion_angle_axis_f32(frame.right_toe_pitch, toe_axis)))
				_set_joint_actor_rot(rtoe_ji, motion.quat_mul(toe_q, natural_toe), n, skel, cur_rot[:n], out_pose)
			} else {
				_set_joint_actor_rot(rtoe_ji, natural_toe, n, skel, cur_rot[:n], out_pose)
			}
		}
	}

	// 6. Left & Right Arms (with forearm wrist twist distribution)
	lua_ji := int(hmap.slots[int(Humanoid_Bone_Slot.Left_UpperArm)])
	lla_ji := int(hmap.slots[int(Humanoid_Bone_Slot.Left_LowerArm)])
	lh_ji  := int(hmap.slots[int(Humanoid_Bone_Slot.Left_Hand)])
	if lua_ji >= 0 && lla_ji >= 0 && lh_ji >= 0 {
		_solve_two_bone_soa(
			lua_ji, lla_ji, lh_ji, n,
			rest_pos, rest_rot, cur_pos[:n], cur_rot[:n], cur_scl[:n], skel, out_pose,
			_map_canon_to_target(frame.left_hand_pos, metrics),
			_map_canon_to_target(frame.left_elbow_pole, metrics),
			frame.left_hand_rot,
			frame.left_hand_rot_weight,
			{0, 0, -1},
			0.5,
		)
	}

	rua_ji := int(hmap.slots[int(Humanoid_Bone_Slot.Right_UpperArm)])
	rla_ji := int(hmap.slots[int(Humanoid_Bone_Slot.Right_LowerArm)])
	rh_ji  := int(hmap.slots[int(Humanoid_Bone_Slot.Right_Hand)])
	if rua_ji >= 0 && rla_ji >= 0 && rh_ji >= 0 {
		_solve_two_bone_soa(
			rua_ji, rla_ji, rh_ji, n,
			rest_pos, rest_rot, cur_pos[:n], cur_rot[:n], cur_scl[:n], skel, out_pose,
			_map_canon_to_target(frame.right_hand_pos, metrics),
			_map_canon_to_target(frame.right_elbow_pole, metrics),
			frame.right_hand_rot,
			frame.right_hand_rot_weight,
			{0, 0, -1},
			0.5,
		)
	}

	return true
}

control_frame_from_rig :: proc(rig: ^ControlRig) -> motion.Control_Frame {
	if rig == nil do return motion.control_frame_default()
	return motion.Control_Frame{
		pelvis_pos            = rig.pelvis.position,
		pelvis_rot            = safe_quat(rig.pelvis.rotation),
		pelvis_rot_weight     = rig.pelvis.rotation_weight,

		spine_rot             = safe_quat(rig.spine.rotation),
		spine_rot_weight      = rig.spine.rotation_weight,

		chest_rot             = safe_quat(rig.chest.rotation),
		chest_rot_weight      = rig.chest.rotation_weight,

		head_pos              = rig.head.position,
		head_rot              = safe_quat(rig.head.rotation),
		head_rot_weight       = rig.head.rotation_weight,
		look_at_target        = rig.look_at_target,
		look_at_weight        = 1.0,

		left_foot_pos         = rig.left_foot.position,
		left_foot_rot         = safe_quat(rig.left_foot.rotation),
		left_foot_rot_weight  = rig.left_foot.rotation_weight,
		left_toe_pitch        = rig.left_toe_pitch,

		right_foot_pos        = rig.right_foot.position,
		right_foot_rot        = safe_quat(rig.right_foot.rotation),
		right_foot_rot_weight = rig.right_foot.rotation_weight,
		right_toe_pitch       = rig.right_toe_pitch,

		left_knee_pole        = rig.left_knee_pole,
		right_knee_pole       = rig.right_knee_pole,

		left_hand_pos         = rig.left_hand.position,
		left_hand_rot         = safe_quat(rig.left_hand.rotation),
		left_hand_rot_weight  = rig.left_hand.rotation_weight,

		right_hand_pos        = rig.right_hand.position,
		right_hand_rot        = safe_quat(rig.right_hand.rotation),
		right_hand_rot_weight = rig.right_hand.rotation_weight,

		left_elbow_pole       = rig.left_elbow_pole,
		right_elbow_pole      = rig.right_elbow_pole,

		residual_weight       = 1.0,
	}
}

control_frame_apply_to_rig :: proc(rig: ^ControlRig, frame: motion.Control_Frame) {
	if rig == nil do return
	rig.pelvis.position          = frame.pelvis_pos
	rig.pelvis.rotation          = frame.pelvis_rot
	rig.pelvis.rotation_weight   = frame.pelvis_rot_weight

	rig.spine.rotation           = frame.spine_rot
	rig.spine.rotation_weight    = frame.spine_rot_weight

	rig.chest.rotation           = frame.chest_rot
	rig.chest.rotation_weight    = frame.chest_rot_weight

	// Recompute spine & chest FK positions along the solved pelvis/spine chain so `HumanoidIkSolver`
	// never bends the torso back toward stale standing `spine.position` / `chest.position` during Auto-Key.
	if rig.bones.pelvis_rest.valid && rig.bones.spine_rest.valid {
		p_q := motion.quat_nlerp(engine.QUAT_IDENTITY, motion.quat_normalize_xyzw(frame.pelvis_rot), clamp(frame.pelvis_rot_weight, f32(0.0), f32(1.0)))
		rig.spine.position = frame.pelvis_pos + _quat_rotate(p_q, rig.bones.spine_rest.pos - rig.bones.pelvis_rest.pos)
		if rig.bones.chest_rest.valid {
			s_q := motion.quat_nlerp(engine.QUAT_IDENTITY, motion.quat_normalize_xyzw(frame.spine_rot), clamp(frame.spine_rot_weight, f32(0.0), f32(1.0)))
			sp_q := motion.quat_mul(s_q, p_q)
			rig.chest.position = rig.spine.position + _quat_rotate(sp_q, rig.bones.chest_rest.pos - rig.bones.spine_rest.pos)
		}
	}

	rig.head.position            = frame.head_pos
	rig.head.rotation            = frame.head_rot
	rig.head.rotation_weight     = frame.head_rot_weight
	rig.look_at_target           = frame.look_at_target

	rig.left_foot.position       = frame.left_foot_pos
	rig.left_foot.rotation       = frame.left_foot_rot
	rig.left_foot.rotation_weight = frame.left_foot_rot_weight
	rig.left_toe_pitch           = frame.left_toe_pitch

	rig.right_foot.position      = frame.right_foot_pos
	rig.right_foot.rotation      = frame.right_foot_rot
	rig.right_foot.rotation_weight = frame.right_foot_rot_weight
	rig.right_toe_pitch          = frame.right_toe_pitch

	rig.left_knee_pole           = frame.left_knee_pole
	rig.right_knee_pole          = frame.right_knee_pole

	rig.left_hand.position       = frame.left_hand_pos
	rig.left_hand.rotation       = frame.left_hand_rot
	rig.left_hand.rotation_weight = frame.left_hand_rot_weight

	rig.right_hand.position      = frame.right_hand_pos
	rig.right_hand.rotation      = frame.right_hand_rot
	rig.right_hand.rotation_weight = frame.right_hand_rot_weight

	rig.left_elbow_pole          = frame.left_elbow_pole
	rig.right_elbow_pole         = frame.right_elbow_pole
}

@(private = "file")
_skeleton_metrics_for_data :: proc(skel: engine.Skeleton_Data) -> (Skeleton_Proportion_Metrics, bool) {
	n := min(len(skel.parent_indices), len(skel.topo_order))
	if n <= 0 || n > MAX_RIG_SOLVER_JOINTS do return {}, false
	if len(skel.rest_local_pos) < n || len(skel.rest_local_rot) < n || len(skel.rest_local_scale) < n {
		return {}, false
	}
	hmap := humanoid_map_from_skeleton(skel)
	if !hmap.valid do return {}, false

	if len(skel.rest_actor_pos) >= n {
		return compute_skeleton_metrics(hmap, skel.rest_actor_pos[:n]), true
	}
	rest_pos: [MAX_RIG_SOLVER_JOINTS][3]f32
	rest_rot: [MAX_RIG_SOLVER_JOINTS][4]f32
	rest_scl: [MAX_RIG_SOLVER_JOINTS][3]f32
	fk_compute_actor_space(n, skel, skel.rest_local_pos, skel.rest_local_rot, skel.rest_local_scale, rest_pos[:n], rest_rot[:n], rest_scl[:n])
	return compute_skeleton_metrics(hmap, rest_pos[:n]), true
}

@(private = "file")
_scale_frame_positions :: proc(f: ^motion.Control_Frame, m: Skeleton_Proportion_Metrics, to_canon: bool) {
	if f == nil do return
	ptrs := [10]^[3]f32{
		&f.pelvis_pos, &f.head_pos,
		&f.left_foot_pos, &f.right_foot_pos,
		&f.left_knee_pole, &f.right_knee_pole,
		&f.left_hand_pos, &f.right_hand_pos,
		&f.left_elbow_pole, &f.right_elbow_pole,
	}
	for p in ptrs {
		if to_canon {
			p^ = (p^ - {0.0, m.ground_y, 0.0}) * m.scale_to_canon
		} else {
			p^ = _map_canon_to_target(p^, m)
		}
	}
	// Preserve `{0,0,0}` disabled sentinel on look_at_target instead of shifting it by `ground_y`.
	if linalg.length2(f.look_at_target) > 0.0001 {
		if to_canon {
			f.look_at_target = (f.look_at_target - {0.0, m.ground_y, 0.0}) * m.scale_to_canon
		} else {
			f.look_at_target = _map_canon_to_target(f.look_at_target, m)
		}
	}
}

// Extracts ControlRig effectors normalized into canonical CANON_PELVIS_HEIGHT space
// for proportion-independent Control_Rig_Sequence keyframing.
control_frame_from_rig_canonical :: proc(rig: ^ControlRig, skel: engine.Skeleton_Data) -> motion.Control_Frame {
	cf := control_frame_from_rig(rig)
	if m, ok := _skeleton_metrics_for_data(skel); ok {
		_scale_frame_positions(&cf, m, to_canon = true)
	}
	return cf
}

// Applies a canonical Control_Frame back onto an entity's actor-space ControlRig.
control_frame_apply_to_rig_canonical :: proc(rig: ^ControlRig, frame: motion.Control_Frame, skel: engine.Skeleton_Data) {
	if rig == nil do return
	mapped := frame
	if m, ok := _skeleton_metrics_for_data(skel); ok {
		_scale_frame_positions(&mapped, m, to_canon = false)
	}
	control_frame_apply_to_rig(rig, mapped)
}
