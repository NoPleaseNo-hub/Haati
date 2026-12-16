package physics_sdf

// Substepped XPBD Rigid-Body Joints (Distance, Ball-Socket, Hinge, Slider)
// Shares the generalized inverse mass and quaternion integration helpers from `sdf_solver_xpbd.odin`.

import "core:math"
import "core:math/linalg"

sdf_add_distance_joint :: proc(
	w:           ^SDF_World,
	body_a:      u32,
	body_b:      u32,
	local_a:     [3]f32,
	local_b:     [3]f32,
	target_dist: f32 = -1.0,
	compliance:  f32 = 0.0,
	break_force: f32 = 0.0,
) -> u32 {
	if w == nil || int(body_a) >= len(w.bodies) do return SDF_INVALID_BODY
	d := target_dist
	if d < 0.0 {
		ba := &w.bodies[body_a]
		pa := ba.pos + sdf_quat_rotate(ba.rot, local_a)
		pb := local_b
		if body_b != SDF_INVALID_BODY && int(body_b) < len(w.bodies) {
			bb := &w.bodies[body_b]
			pb = bb.pos + sdf_quat_rotate(bb.rot, local_b)
		}
		d = linalg.length(pa - pb)
	}
	id := u32(len(w.joints))
	append(&w.joints, SDF_Joint{
		active      = true,
		kind        = .Distance,
		body_a      = body_a,
		body_b      = body_b,
		local_a     = local_a,
		local_b     = local_b,
		axis_a      = {0, 1, 0},
		axis_b      = {0, 1, 0},
		target_dist = d,
		compliance  = compliance,
		break_force = break_force,
	})
	return id
}

sdf_add_ball_joint :: proc(
	w:           ^SDF_World,
	body_a:      u32,
	body_b:      u32,
	local_a:     [3]f32,
	local_b:     [3]f32,
	compliance:  f32 = 0.0,
	break_force: f32 = 0.0,
) -> u32 {
	if w == nil || int(body_a) >= len(w.bodies) do return SDF_INVALID_BODY
	id := u32(len(w.joints))
	append(&w.joints, SDF_Joint{
		active      = true,
		kind        = .Ball_Socket,
		body_a      = body_a,
		body_b      = body_b,
		local_a     = local_a,
		local_b     = local_b,
		axis_a      = {0, 1, 0},
		axis_b      = {0, 1, 0},
		target_dist = 0.0,
		compliance  = compliance,
		break_force = break_force,
	})
	return id
}

sdf_add_hinge_joint :: proc(
	w:                   ^SDF_World,
	body_a:              u32,
	body_b:              u32,
	local_a:             [3]f32,
	local_b:             [3]f32,
	axis_a:              [3]f32 = {0, 0, 1},
	axis_b:              [3]f32 = {0, 0, 1},
	compliance:          f32 = 0.0,
	break_force:         f32 = 0.0,
	normal_a:            [3]f32 = {1, 0, 0},
	normal_b:            [3]f32 = {1, 0, 0},
	use_limits:          bool = false,
	min_angle_rad:       f32 = -math.PI,
	max_angle_rad:       f32 =  math.PI,
	max_friction_torque: f32 = 0.0,
) -> u32 {
	if w == nil || int(body_a) >= len(w.bodies) do return SDF_INVALID_BODY
	na := linalg.normalize0(axis_a)
	nb := linalg.normalize0(axis_b)
	if linalg.length2(na) < 0.5 do na = {0, 0, 1}
	if linalg.length2(nb) < 0.5 do nb = {0, 0, 1}
	nma := linalg.normalize0(normal_a - na * linalg.dot(na, normal_a))
	if linalg.length2(nma) < 0.25 {
		fb := [3]f32{0, 1, 0} if abs(na.y) < 0.9 else [3]f32{1, 0, 0}
		nma = linalg.normalize0(linalg.cross(na, fb))
	}
	nmb := linalg.normalize0(normal_b - nb * linalg.dot(nb, normal_b))
	if linalg.length2(nmb) < 0.25 {
		fb := [3]f32{0, 1, 0} if abs(nb.y) < 0.9 else [3]f32{1, 0, 0}
		nmb = linalg.normalize0(linalg.cross(nb, fb))
	}
	id := u32(len(w.joints))
	append(&w.joints, SDF_Joint{
		active              = true,
		kind                = .Hinge,
		body_a              = body_a,
		body_b              = body_b,
		local_a             = local_a,
		local_b             = local_b,
		axis_a              = na,
		axis_b              = nb,
		axis_normal_a       = nma,
		axis_normal_b       = nmb,
		min_limit           = min(min_angle_rad, max_angle_rad),
		max_limit           = max(min_angle_rad, max_angle_rad),
		use_limits          = use_limits,
		max_friction_torque = max(max_friction_torque, 0.0),
		compliance          = compliance,
		break_force         = break_force,
	})
	return id
}

sdf_add_fixed_joint :: proc(
	w:           ^SDF_World,
	body_a:      u32,
	body_b:      u32,
	local_a:     [3]f32 = {0, 0, 0},
	local_b:     [3]f32 = {0, 0, 0},
	compliance:  f32 = 0.0,
	break_force: f32 = 0.0,
) -> u32 {
	if w == nil || int(body_a) >= len(w.bodies) do return SDF_INVALID_BODY
	ba := &w.bodies[body_a]
	qa := ba.rot
	qb: quaternion128 = quaternion(x = f32(0), y = f32(0), z = f32(0), w = f32(1))
	if body_b != SDF_INVALID_BODY && int(body_b) < len(w.bodies) {
		qb = w.bodies[body_b].rot
	}
	// Reference relative orientation: conj(qb) * qa
	rel_q := linalg.normalize(conj(qb) * qa)
	id := u32(len(w.joints))
	append(&w.joints, SDF_Joint{
		active      = true,
		kind        = .Fixed,
		body_a      = body_a,
		body_b      = body_b,
		local_a     = local_a,
		local_b     = local_b,
		axis_a      = {1, 0, 0},
		axis_b      = {1, 0, 0},
		ref_rel_rot = rel_q,
		compliance  = compliance,
		break_force = break_force,
	})
	return id
}

sdf_add_swing_twist_joint :: proc(
	w:                   ^SDF_World,
	body_a:              u32,
	body_b:              u32,
	local_a:             [3]f32,
	local_b:             [3]f32,
	twist_a:             [3]f32 = {1, 0, 0},
	twist_b:             [3]f32 = {1, 0, 0},
	plane_a:             [3]f32 = {0, 1, 0},
	plane_b:             [3]f32 = {0, 1, 0},
	swing_half_cone_rad: f32 = 0.785398,
	twist_min_rad:       f32 = -0.523599,
	twist_max_rad:       f32 =  0.523599,
	max_friction_torque: f32 = 0.0,
	compliance:          f32 = 0.0,
	break_force:         f32 = 0.0,
) -> u32 {
	if w == nil || int(body_a) >= len(w.bodies) do return SDF_INVALID_BODY
	ta := linalg.normalize0(twist_a)
	tb := linalg.normalize0(twist_b)
	if linalg.length2(ta) < 0.5 do ta = {1, 0, 0}
	if linalg.length2(tb) < 0.5 do tb = {1, 0, 0}
	pa := linalg.normalize0(plane_a - ta * linalg.dot(ta, plane_a))
	if linalg.length2(pa) < 0.25 {
		fb := [3]f32{0, 1, 0} if abs(ta.y) < 0.9 else [3]f32{0, 0, 1}
		pa = linalg.normalize0(linalg.cross(ta, fb))
	}
	pb := linalg.normalize0(plane_b - tb * linalg.dot(tb, plane_b))
	if linalg.length2(pb) < 0.25 {
		fb := [3]f32{0, 1, 0} if abs(tb.y) < 0.9 else [3]f32{0, 0, 1}
		pb = linalg.normalize0(linalg.cross(tb, fb))
	}
	id := u32(len(w.joints))
	append(&w.joints, SDF_Joint{
		active              = true,
		kind                = .Swing_Twist,
		body_a              = body_a,
		body_b              = body_b,
		local_a             = local_a,
		local_b             = local_b,
		axis_a              = ta,
		axis_b              = tb,
		axis_normal_a       = pa,
		axis_normal_b       = pb,
		swing_half_cone     = clamp(swing_half_cone_rad, f32(0.01), f32(math.PI - 0.05)),
		twist_min           = min(twist_min_rad, twist_max_rad),
		twist_max           = max(twist_min_rad, twist_max_rad),
		use_limits          = true,
		max_friction_torque = max(max_friction_torque, 0.0),
		compliance          = compliance,
		break_force         = break_force,
	})
	return id
}

sdf_remove_joint :: proc(w: ^SDF_World, joint_id: u32) {
	if w == nil || int(joint_id) >= len(w.joints) do return
	w.joints[joint_id].active = false
}

sdf_add_slider_joint :: proc(
	w:           ^SDF_World,
	body_a:      u32,
	body_b:      u32,
	local_a:     [3]f32,
	local_b:     [3]f32,
	axis_a:      [3]f32 = {0, 1, 0},
	axis_b:      [3]f32 = {0, 1, 0},
	min_limit:   f32 = -1.0,
	max_limit:   f32 =  1.0,
	use_limits:  bool = false,
	compliance:  f32 = 0.0,
	break_force: f32 = 0.0,
) -> u32 {
	if w == nil || int(body_a) >= len(w.bodies) do return SDF_INVALID_BODY
	na := linalg.normalize0(axis_a)
	nb := linalg.normalize0(axis_b)
	if linalg.length2(na) < 0.5 do na = {0, 1, 0}
	if linalg.length2(nb) < 0.5 do nb = {0, 1, 0}
	id := u32(len(w.joints))
	append(&w.joints, SDF_Joint{
		active      = true,
		kind        = .Slider,
		body_a      = body_a,
		body_b      = body_b,
		local_a     = local_a,
		local_b     = local_b,
		axis_a      = na,
		axis_b      = nb,
		min_limit   = min(min_limit, max_limit),
		max_limit   = max(min_limit, max_limit),
		use_limits  = use_limits,
		compliance  = compliance,
		break_force = break_force,
	})
	return id
}

@(private = "file")
_joint_solve_point_pair :: proc(
	ba, bb:        ^SDF_Body,
	local_a:       [3]f32,
	local_b:       [3]f32,
	target_dist:   f32,
	alpha_tilde:   f32,
) -> (force_lambda: f32) {
	ra := sdf_quat_rotate(ba.rot, local_a)
	pa := ba.pos + ra
	pb := local_b
	rb := [3]f32{0, 0, 0}
	if bb != nil {
		rb = sdf_quat_rotate(bb.rot, local_b)
		pb = bb.pos + rb
	}

	diff := pa - pb
	dist := linalg.length(diff)
	err := dist - target_dist
	if abs(err) <= 1e-6 do return 0.0

	dir := [3]f32{0, 1, 0}
	if dist > 1e-6 {
		dir = diff / dist
	}
	wa := sdf_gen_inv_mass(ba, ra, dir)
	wb := sdf_gen_inv_mass(bb, rb, dir) if bb != nil else f32(0.0)
	w_sum := wa + wb + alpha_tilde
	if w_sum <= 1e-9 do return 0.0

	dl := -err / w_sum
	imp := dir * dl
	sdf_apply_pos_impulse(ba, ra, imp)
	if bb != nil {
		sdf_apply_pos_impulse(bb, rb, -imp)
	}
	return abs(dl)
}

@(private = "file")
_joint_solve_axis_align :: proc(
	ba, bb:      ^SDF_Body,
	axis_a_loc:  [3]f32,
	axis_b_loc:  [3]f32,
	alpha_tilde: f32,
) -> (ang_lambda: f32) {
	wa_ax := linalg.normalize0(sdf_quat_rotate(ba.rot, axis_a_loc))
	wb_ax := linalg.normalize0(sdf_quat_rotate(bb.rot, axis_b_loc)) if bb != nil else axis_b_loc
	err := linalg.cross(wa_ax, wb_ax)
	e2 := linalg.length2(err)
	axis: [3]f32
	e_len: f32
	if e2 <= 1e-10 {
		if linalg.dot(wa_ax, wb_ax) >= 0.0 do return 0.0
		// 180-degree anti-parallel deadlock: choose a deterministic perpendicular axis to unwind.
		fb := [3]f32{1, 0, 0} if abs(wa_ax.x) < 0.9 else [3]f32{0, 1, 0}
		axis = linalg.normalize0(linalg.cross(wa_ax, fb))
		if linalg.length2(axis) < 0.25 do return 0.0
		e_len = math.PI
	} else {
		e_len = math.sqrt(e2)
		axis = err / e_len
	}
	wa := sdf_ang_inv_mass(ba, axis)
	wb := sdf_ang_inv_mass(bb, axis)
	w_sum := wa + wb + alpha_tilde
	if w_sum <= 1e-9 do return 0.0

	dl := e_len / w_sum
	dl = min(dl, f32(0.25) / max(wa + wb, 1e-9))
	ang_imp := axis * dl
	sdf_apply_ang_pos_impulse(ba,  ang_imp)
	if bb != nil {
		sdf_apply_ang_pos_impulse(bb, -ang_imp)
	}
	return dl
}

@(private = "file")
_joint_solve_ang_correction :: proc(
	ba, bb:      ^SDF_Body,
	axis:        [3]f32,
	err_rad:     f32, // rotation of A relative to B to undo (positive -> rotate A by -err)
	alpha_tilde: f32,
) -> (ang_lambda: f32) {
	if abs(err_rad) <= 1e-6 do return 0.0
	wa := sdf_ang_inv_mass(ba, axis)
	wb := sdf_ang_inv_mass(bb, axis)
	w_sum := wa + wb + alpha_tilde
	if w_sum <= 1e-9 do return 0.0
	dl := clamp(-err_rad / w_sum, -0.25 / max(wa + wb, 1e-9), 0.25 / max(wa + wb, 1e-9))
	imp := axis * dl
	sdf_apply_ang_pos_impulse(ba,  imp)
	if bb != nil do sdf_apply_ang_pos_impulse(bb, -imp)
	return abs(dl)
}

@(private = "file")
_joint_rel_ang_step :: proc(ba, bb: ^SDF_Body, axis: [3]f32) -> (w_sum: f32, rel_ang: f32) {
	wa := sdf_ang_inv_mass(ba, axis)
	wb := sdf_ang_inv_mass(bb, axis)
	w_sum = wa + wb
	if w_sum <= 1e-9 do return 0.0, 0.0
	dq_a := ba.rot * conj(ba.prev_rot)
	w_a := [3]f32{imag(dq_a), jmag(dq_a), kmag(dq_a)} * (2.0 if real(dq_a) >= 0 else -2.0)
	w_b := [3]f32{0, 0, 0}
	if bb != nil {
		dq_b := bb.rot * conj(bb.prev_rot)
		w_b = [3]f32{imag(dq_b), jmag(dq_b), kmag(dq_b)} * (2.0 if real(dq_b) >= 0 else -2.0)
	}
	return w_sum, linalg.dot(w_a - w_b, axis)
}

@(private = "file")
_joint_solve_ang_friction :: proc(
	ba, bb:      ^SDF_Body,
	axis:        [3]f32,
	max_torque:  f32,
	h:           f32,
) {
	if max_torque <= 1e-6 do return
	w_sum, rel_ang := _joint_rel_ang_step(ba, bb, axis)
	if w_sum <= 1e-9 || abs(rel_ang) <= 1e-6 do return
	max_dl := max_torque * h * h
	dl := clamp(-rel_ang / w_sum, -max_dl, max_dl)
	imp := axis * dl
	sdf_apply_ang_pos_impulse(ba,  imp)
	if bb != nil do sdf_apply_ang_pos_impulse(bb, -imp)
}

@(private = "file")
_joint_solve_ang_damping :: proc(
	ba, bb:  ^SDF_Body,
	axis:    [3]f32,
	damping: f32,
	h:       f32,
) {
	if damping <= 1e-5 do return
	w_sum, rel_ang := _joint_rel_ang_step(ba, bb, axis)
	if w_sum <= 1e-9 || abs(rel_ang) <= 1e-6 do return
	// XPBD viscous damping: rel_ang == rel_omega * h, compliance = (1 / c) / h.
	damp_alpha := (1.0 / damping) / h
	dl := -rel_ang / (w_sum + damp_alpha)
	imp := axis * dl
	sdf_apply_ang_pos_impulse(ba,  imp)
	if bb != nil do sdf_apply_ang_pos_impulse(bb, -imp)
}

sdf_solve_joints_positional :: proc(w: ^SDF_World, h: f32) {
	if w == nil || len(w.joints) == 0 || h < 1e-5 || math.is_nan(h) || math.is_inf(h, 0) do return
	inv_h2 := 1.0 / (h * h)

	for &j in w.joints {
		if !j.active || j.broken do continue
		j.last_lambda = 0.0
		j.last_ang_lambda = 0.0
		j.last_impulse_mag = 0.0
		j.last_torque_mag = 0.0
	}

	for iter in 0 ..< 2 {
		for &j in w.joints {
			if !j.active || j.broken do continue
			if int(j.body_a) >= len(w.bodies) do continue
			ba := &w.bodies[j.body_a]
			if !ba.active do continue
			bb: ^SDF_Body = nil
			if j.body_b != SDF_INVALID_BODY {
				if int(j.body_b) >= len(w.bodies) do continue
				bb = &w.bodies[j.body_b]
				if !bb.active do continue
			}
			// Allow two sleeping jointed bodies to remain asleep unless actuated by a
			// motor or spring; otherwise wake a sleeping dynamic body when its non-static
			// partner is awake and register it in `w._active_dyn_ids`.
			actuated := j.use_motor || (j.use_spring && j.spring_stiffness > 1e-5)
			a_awake := !ba.sleeping || ba.body_type != .Dynamic
			b_awake := bb != nil && (!bb.sleeping || bb.body_type != .Dynamic)
			if ba.sleeping && ba.body_type == .Dynamic && (actuated || (bb != nil && b_awake && bb.body_type != .Static)) {
				sdf_wake_body_active(w, ba)
			}
			if bb != nil && bb.sleeping && bb.body_type == .Dynamic && (actuated || (a_awake && ba.body_type != .Static)) {
				sdf_wake_body_active(w, bb)
			}
			if (ba.sleeping || ba.body_type == .Static) && (bb == nil || bb.sleeping || bb.body_type == .Static) {
				continue
			}

			alpha_t := max(j.compliance, f32(0.0)) * inv_h2
			lin_dl := f32(0.0)
			ang_dl := f32(0.0)

			switch j.kind {
			case .Distance:
				eff_alpha := alpha_t
				eff_dist := j.target_dist
				if j.use_spring && j.spring_stiffness > 1e-5 {
					eff_alpha = (1.0 / j.spring_stiffness) * inv_h2
					if j.spring_target > 0.0 do eff_dist = j.spring_target
				}
				lin_dl = _joint_solve_point_pair(ba, bb, j.local_a, j.local_b, eff_dist, eff_alpha)
				if iter == 1 && j.use_spring && j.spring_damping > 1e-5 {
					ra := sdf_quat_rotate(ba.rot, j.local_a)
					pa := ba.pos + ra
					pb := j.local_b
					rb := [3]f32{}
					if bb != nil { rb = sdf_quat_rotate(bb.rot, j.local_b); pb = bb.pos + rb }
					dir := linalg.normalize0(pa - pb)
					if linalg.length2(dir) > 0.25 {
						va := (ba.pos - ba.prev_pos) / h
						vb := (bb.pos - bb.prev_pos) / h if bb != nil else [3]f32{}
						rel_v := linalg.dot(va - vb, dir)
						wa := sdf_gen_inv_mass(ba, ra, dir)
						wb := sdf_gen_inv_mass(bb, rb, dir) if bb != nil else f32(0.0)
						w_sum := wa + wb
						if w_sum > 1e-9 && abs(rel_v) > 1e-6 {
							damp_alpha := (1.0 / max(j.spring_damping, 1e-5)) / h
							dl := -rel_v * h / (w_sum + damp_alpha)
							imp := dir * dl
							sdf_apply_pos_impulse(ba, ra, imp)
							if bb != nil do sdf_apply_pos_impulse(bb, rb, -imp)
						}
					}
				}

			case .Ball_Socket:
				lin_dl = _joint_solve_point_pair(ba, bb, j.local_a, j.local_b, 0.0, alpha_t)

			case .Hinge:
				lin_dl += _joint_solve_point_pair(ba, bb, j.local_a, j.local_b, 0.0, alpha_t)
				ang_dl += _joint_solve_axis_align(ba, bb, j.axis_a, j.axis_b, alpha_t)
				ax_w := linalg.normalize0(sdf_quat_rotate(bb.rot, j.axis_b)) if bb != nil else j.axis_b
				need_ang := j.use_limits || (j.use_spring && j.spring_stiffness > 1e-5)
				cur_ang := f32(0.0)
				has_ang := false
				if need_ang {
					na_w := sdf_quat_rotate(ba.rot, j.axis_normal_a)
					nb_w := sdf_quat_rotate(bb.rot, j.axis_normal_b) if bb != nil else j.axis_normal_b
					na_proj := linalg.normalize0(na_w - ax_w * linalg.dot(na_w, ax_w))
					nb_proj := linalg.normalize0(nb_w - ax_w * linalg.dot(nb_w, ax_w))
					if linalg.length2(na_proj) > 0.25 && linalg.length2(nb_proj) > 0.25 {
						cur_ang = math.atan2(linalg.dot(linalg.cross(nb_proj, na_proj), ax_w), linalg.dot(nb_proj, na_proj))
						has_ang = true
					}
				}
				if j.use_limits && has_ang {
					clamped := clamp(cur_ang, j.min_limit, j.max_limit)
					ang_dl += _joint_solve_ang_correction(ba, bb, ax_w, cur_ang - clamped, alpha_t)
				}
				if j.use_spring && j.spring_stiffness > 1e-5 && has_ang {
					sp_alpha := (1.0 / j.spring_stiffness) * inv_h2
					ang_dl += _joint_solve_ang_correction(ba, bb, ax_w, cur_ang - j.spring_target, sp_alpha)
					if iter == 1 && j.spring_damping > 1e-5 {
						_joint_solve_ang_damping(ba, bb, ax_w, j.spring_damping, h)
					}
				}
				if iter == 1 && j.use_motor {
					_joint_solve_ang_motor(ba, bb, ax_w, j.motor_target_vel, j.motor_max_force, h)
				}
				if iter == 1 && j.max_friction_torque > 0.0 {
					_joint_solve_ang_friction(ba, bb, ax_w, j.max_friction_torque, h)
				}

			case .Fixed:
				lin_dl += _joint_solve_point_pair(ba, bb, j.local_a, j.local_b, 0.0, alpha_t)
				qb := bb.rot if bb != nil else quaternion(x = f32(0), y = f32(0), z = f32(0), w = f32(1))
				q_target := linalg.normalize(qb * j.ref_rel_rot)
				q_err := ba.rot * conj(q_target)
				if real(q_err) < 0 {
					q_err = -q_err
				}
				err_v := [3]f32{imag(q_err), jmag(q_err), kmag(q_err)} * 2.0
				e_len := linalg.length(err_v)
				if e_len > 1e-6 {
					ang_dl += _joint_solve_ang_correction(ba, bb, err_v / e_len, e_len, alpha_t)
				}

			case .Swing_Twist:
				lin_dl += _joint_solve_point_pair(ba, bb, j.local_a, j.local_b, 0.0, alpha_t)
				ta_w := linalg.normalize0(sdf_quat_rotate(ba.rot, j.axis_a))
				tb_w := linalg.normalize0(sdf_quat_rotate(bb.rot, j.axis_b)) if bb != nil else j.axis_b
				dot_t := clamp(linalg.dot(ta_w, tb_w), f32(-1.0), f32(1.0))
				swing_ang := math.acos(dot_t)
				if swing_ang > j.swing_half_cone {
					swing_axis := linalg.normalize0(linalg.cross(tb_w, ta_w))
					if linalg.length2(swing_axis) <= 0.25 {
						fb := [3]f32{1, 0, 0} if abs(tb_w.x) < 0.9 else [3]f32{0, 1, 0}
						swing_axis = linalg.normalize0(linalg.cross(tb_w, fb))
					}
					if linalg.length2(swing_axis) > 0.25 {
						ang_dl += _joint_solve_ang_correction(ba, bb, swing_axis, swing_ang - j.swing_half_cone, alpha_t)
					}
				}
				pa_w := sdf_quat_rotate(ba.rot, j.axis_normal_a)
				pb_w := sdf_quat_rotate(bb.rot, j.axis_normal_b) if bb != nil else j.axis_normal_b
				// Remove swing between ta_w and tb_w to measure pure twist around tb_w
				swing_q: quaternion128 = quaternion(x = f32(0), y = f32(0), z = f32(0), w = f32(1))
				if dot_t < 0.99999 {
					cr := linalg.cross(ta_w, tb_w)
					if linalg.length2(cr) > 1e-10 {
						swing_q = linalg.normalize(quaternion(x = cr.x, y = cr.y, z = cr.z, w = 1.0 + dot_t))
					}
				}
				pa_aligned := sdf_quat_rotate(swing_q, pa_w)
				pa_proj := linalg.normalize0(pa_aligned - tb_w * linalg.dot(pa_aligned, tb_w))
				pb_proj := linalg.normalize0(pb_w - tb_w * linalg.dot(pb_w, tb_w))
				if linalg.length2(pa_proj) > 0.25 && linalg.length2(pb_proj) > 0.25 {
					twist_ang := math.atan2(linalg.dot(linalg.cross(pb_proj, pa_proj), tb_w), linalg.dot(pb_proj, pa_proj))
					clamped_tw := clamp(twist_ang, j.twist_min, j.twist_max)
					ang_dl += _joint_solve_ang_correction(ba, bb, tb_w, twist_ang - clamped_tw, alpha_t)
				}
				if iter == 1 && j.max_friction_torque > 0.0 {
					_joint_solve_ang_friction(ba, bb, tb_w, j.max_friction_torque, h)
				}

			case .Slider:
				ang_dl += _joint_solve_axis_align(ba, bb, j.axis_a, j.axis_b, alpha_t)
				ax_w := linalg.normalize0(sdf_quat_rotate(bb.rot, j.axis_b)) if bb != nil else j.axis_b
				ra := sdf_quat_rotate(ba.rot, j.local_a)
				pa := ba.pos + ra
				pb := j.local_b
				rb := [3]f32{0, 0, 0}
				if bb != nil {
					rb = sdf_quat_rotate(bb.rot, j.local_b)
					pb = bb.pos + rb
				}
				diff := pb - pa
				along := linalg.dot(diff, ax_w)
				lat := diff - ax_w * along
				lat_len := linalg.length(lat)
				if lat_len > 1e-6 {
					dir := lat / lat_len
					wa := sdf_gen_inv_mass(ba, ra, dir)
					wb := sdf_gen_inv_mass(bb, rb, dir) if bb != nil else f32(0.0)
					w_sum := wa + wb + alpha_t
					if w_sum > 1e-9 {
						dl := -lat_len / w_sum
						imp := dir * dl
						if bb != nil do sdf_apply_pos_impulse(bb, rb,  imp)
						sdf_apply_pos_impulse(ba, ra, -imp)
						lin_dl += abs(dl)
					}
				}
				if j.use_limits {
					clamped := clamp(along, j.min_limit, j.max_limit)
					ax_err := along - clamped
					if abs(ax_err) > 1e-6 {
						wa := sdf_gen_inv_mass(ba, ra, ax_w)
						wb := sdf_gen_inv_mass(bb, rb, ax_w) if bb != nil else f32(0.0)
						w_sum := wa + wb + alpha_t
						if w_sum > 1e-9 {
							dl := -ax_err / w_sum
							imp := ax_w * dl
							if bb != nil do sdf_apply_pos_impulse(bb, rb,  imp)
							sdf_apply_pos_impulse(ba, ra, -imp)
							lin_dl += abs(dl)
						}
					}
				}
				if j.use_spring && j.spring_stiffness > 1e-5 {
					sp_err := along - j.spring_target
					if abs(sp_err) > 1e-6 {
						wa := sdf_gen_inv_mass(ba, ra, ax_w)
						wb := sdf_gen_inv_mass(bb, rb, ax_w) if bb != nil else f32(0.0)
						sp_alpha := (1.0 / j.spring_stiffness) * inv_h2
						w_sum := wa + wb + sp_alpha
						if w_sum > 1e-9 {
							dl := -sp_err / w_sum
							imp := ax_w * dl
							if bb != nil do sdf_apply_pos_impulse(bb, rb,  imp)
							sdf_apply_pos_impulse(ba, ra, -imp)
							lin_dl += abs(dl)
						}
					}
					if iter == 1 && j.spring_damping > 1e-5 {
						va := (ba.pos - ba.prev_pos) / h
						vb := (bb.pos - bb.prev_pos) / h if bb != nil else [3]f32{}
						rel_v := linalg.dot(vb - va, ax_w)
						wa := sdf_gen_inv_mass(ba, ra, ax_w)
						wb := sdf_gen_inv_mass(bb, rb, ax_w) if bb != nil else f32(0.0)
						w_sum := wa + wb
						if w_sum > 1e-9 && abs(rel_v) > 1e-6 {
							damp_alpha := (1.0 / j.spring_damping) / h
							dl := -rel_v * h / (w_sum + damp_alpha)
							imp := ax_w * dl
							if bb != nil do sdf_apply_pos_impulse(bb, rb,  imp)
							sdf_apply_pos_impulse(ba, ra, -imp)
						}
					}
				}
				if iter == 1 && j.use_motor {
					va := (ba.pos - ba.prev_pos) / h
					vb := (bb.pos - bb.prev_pos) / h if bb != nil else [3]f32{}
					// Match `along = dot(pb - pa, ax_w)` (B relative to A): positive motor_target_vel drives B in +ax_w.
					cur_v := linalg.dot(vb - va, ax_w)
					dv := j.motor_target_vel - cur_v
					wa := sdf_gen_inv_mass(ba, ra, ax_w)
					wb := sdf_gen_inv_mass(bb, rb, ax_w) if bb != nil else f32(0.0)
					w_sum := wa + wb
					if w_sum > 1e-9 && abs(dv) > 1e-5 {
						dl := (dv * h) / w_sum
						if j.motor_max_force > 0.0 {
							max_dl := j.motor_max_force * h * h
							dl = clamp(dl, -max_dl, max_dl)
						}
						imp := ax_w * dl
						if bb != nil do sdf_apply_pos_impulse(bb, rb,  imp)
						sdf_apply_pos_impulse(ba, ra, -imp)
					}
				}
			}

			// Accumulate linear (kg*m -> Force = lambda / h^2 in N) and angular (kg*m^2*rad -> Torque = ang_lambda / h^2 in N*m) separately!
			j.last_lambda     += lin_dl
			j.last_ang_lambda += ang_dl
		}
	}

	for &j in w.joints {
		if !j.active || j.broken do continue
		j.last_impulse_mag = j.last_lambda * inv_h2
		j.last_torque_mag  = j.last_ang_lambda * inv_h2
		if (j.break_force > 0.0 && j.last_impulse_mag > j.break_force) ||
		   (j.break_torque > 0.0 && j.last_torque_mag > j.break_torque) {
			j.broken = true
		}
	}
}

@(private = "file")
_joint_solve_ang_motor :: proc(
	ba, bb:     ^SDF_Body,
	axis:       [3]f32,
	target_vel: f32,
	max_torque: f32,
	h:          f32,
) {
	w_sum, cur_ang_step := _joint_rel_ang_step(ba, bb, axis)
	if w_sum <= 1e-9 do return
	err_step := target_vel * h - cur_ang_step
	if abs(err_step) <= 1e-6 do return
	dl := err_step / w_sum
	if max_torque > 0.0 {
		max_dl := max_torque * h * h
		dl = clamp(dl, -max_dl, max_dl)
	}
	imp := axis * dl
	sdf_apply_ang_pos_impulse(ba,  imp)
	if bb != nil do sdf_apply_ang_pos_impulse(bb, -imp)
}
