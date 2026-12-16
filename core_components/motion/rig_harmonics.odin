package motion

import "core:math"
import "core:math/linalg"
import "haati:engine"

MOTION_RIG_STATE_BYTES :: 256
MOTION_RIG_CTX_MAGIC :: u64(0x4854524947435458) // "HTRIGCTX"

// Zero-allocation evaluation context passed as `user_data` to `Motion_Rig_Eval_Proc` workers.
// `ctx_magic` lives at offset 0 so any foreign rawptr fails validation safely without OOB reads;
// `state_owner_hash` auto-zeroes `state_buf` whenever the bound evaluator/state type changes.
Motion_Rig_Eval_Ctx :: struct {
	ctx_magic:        u64,
	state_owner_hash: u64,
	custom_user_data: rawptr,
	blend_params:     []Motion_Blend_Param,
	state_buf:        [MOTION_RIG_STATE_BYTES]u8,
}
#assert(offset_of(Motion_Rig_Eval_Ctx, ctx_magic) == 0)
#assert(offset_of(Motion_Rig_Eval_Ctx, state_buf) % 8 == 0)
#assert(align_of(Motion_Rig_Eval_Ctx) >= 8)

// Canonical humanoid rig control targets addressable by Body Harmonics scripts.
Rig_Control_Target :: enum u8 {
	Pelvis          = 0,
	Spine           = 1,
	Chest           = 2,
	Head            = 3,
	Look_At         = 4,
	Left_Foot       = 5,
	Right_Foot      = 6,
	Left_Knee_Pole  = 7,
	Right_Knee_Pole = 8,
	Left_Hand       = 9,
	Right_Hand      = 10,
	Left_Elbow_Pole = 11,
	Right_Elbow_Pole = 12,
	Left_Toe        = 13,
	Right_Toe       = 14,
	Residual        = 15,
}

@(private = "file")
_rig_ctx_from_ptr :: #force_inline proc(user_data: rawptr) -> ^Motion_Rig_Eval_Ctx {
	if user_data == nil do return nil
	ctx := (^Motion_Rig_Eval_Ctx)(user_data)
	if ctx.ctx_magic != MOTION_RIG_CTX_MAGIC do return nil
	return ctx
}

// Reads a named blend parameter from `Motion_Rig_Eval_Ctx.blend_params`, returning `fallback` if absent.
rig_eval_get_param :: proc(user_data: rawptr, name: string, fallback: f32 = 0.0) -> f32 {
	ctx := _rig_ctx_from_ptr(user_data)
	if ctx == nil || len(name) == 0 do return fallback
	for &p in ctx.blend_params {
		n := min(int(p.name_len), len(p.name_buf))
		if n == len(name) && string(p.name_buf[:n]) == name {
			return p.value
		}
	}
	return fallback
}

// Returns a typed pointer into the entity's pre-zeroed 256-byte inline persistent state buffer.
// Automatically zeroes `state_buf` on first use or whenever a different state type `T` binds.
rig_eval_state_ptr :: proc($T: typeid, user_data: rawptr) -> ^T {
	#assert(size_of(T) <= MOTION_RIG_STATE_BYTES)
	#assert(align_of(T) <= align_of(Motion_Rig_Eval_Ctx))
	ctx := _rig_ctx_from_ptr(user_data)
	if ctx == nil do return nil
	want_hash := u64(transmute(uintptr)typeid_of(T))
	if want_hash == 0 do want_hash = 1
	if ctx.state_owner_hash != want_hash {
		ctx.state_buf = {}
		ctx.state_owner_hash = want_hash
	}
	return (^T)(&ctx.state_buf[0])
}

// Parses a canonical control target name (case-sensitive canonical names + common aliases).
rig_control_target_from_name :: proc(name: string) -> (Rig_Control_Target, bool) {
	switch name {
	case "Pelvis", "pelvis":
		return .Pelvis, true
	case "Spine", "spine":
		return .Spine, true
	case "Chest", "chest":
		return .Chest, true
	case "Head", "head":
		return .Head, true
	case "Look_At", "LookAt", "look_at":
		return .Look_At, true
	case "Left_Foot", "LeftFoot", "left_foot":
		return .Left_Foot, true
	case "Right_Foot", "RightFoot", "right_foot":
		return .Right_Foot, true
	case "Left_Knee_Pole", "LeftKneePole", "left_knee_pole":
		return .Left_Knee_Pole, true
	case "Right_Knee_Pole", "RightKneePole", "right_knee_pole":
		return .Right_Knee_Pole, true
	case "Left_Hand", "LeftHand", "left_hand":
		return .Left_Hand, true
	case "Right_Hand", "RightHand", "right_hand":
		return .Right_Hand, true
	case "Left_Elbow_Pole", "LeftElbowPole", "left_elbow_pole":
		return .Left_Elbow_Pole, true
	case "Right_Elbow_Pole", "RightElbowPole", "right_elbow_pole":
		return .Right_Elbow_Pole, true
	case "Left_Toe", "LeftToe", "left_toe":
		return .Left_Toe, true
	case "Right_Toe", "RightToe", "right_toe":
		return .Right_Toe, true
	case "Residual", "residual":
		return .Residual, true
	}
	return .Pelvis, false
}

// Reads the canonical position vector for `target` from `frame`.
rig_get_control_pos :: proc(frame: ^Control_Frame, target: Rig_Control_Target) -> [3]f32 {
	if frame == nil do return {}
	switch target {
	case .Pelvis:           return frame.pelvis_pos
	case .Head:             return frame.head_pos
	case .Look_At:          return frame.look_at_target
	case .Left_Foot:        return frame.left_foot_pos
	case .Right_Foot:       return frame.right_foot_pos
	case .Left_Knee_Pole:   return frame.left_knee_pole
	case .Right_Knee_Pole:  return frame.right_knee_pole
	case .Left_Hand:        return frame.left_hand_pos
	case .Right_Hand:       return frame.right_hand_pos
	case .Left_Elbow_Pole:  return frame.left_elbow_pole
	case .Right_Elbow_Pole: return frame.right_elbow_pole
	case .Spine, .Chest, .Left_Toe, .Right_Toe, .Residual:
		return {}
	}
	return {}
}

// Reads the canonical rotation quaternion `[x, y, z, w]` for `target` from `frame`.
rig_get_control_rot :: proc(frame: ^Control_Frame, target: Rig_Control_Target) -> [4]f32 {
	if frame == nil do return engine.QUAT_IDENTITY
	switch target {
	case .Pelvis:     return frame.pelvis_rot
	case .Spine:      return frame.spine_rot
	case .Chest:      return frame.chest_rot
	case .Head:       return frame.head_rot
	case .Left_Foot:  return frame.left_foot_rot
	case .Right_Foot: return frame.right_foot_rot
	case .Left_Hand:  return frame.left_hand_rot
	case .Right_Hand: return frame.right_hand_rot
	case .Look_At, .Left_Knee_Pole, .Right_Knee_Pole, .Left_Elbow_Pole, .Right_Elbow_Pole, .Left_Toe, .Right_Toe, .Residual:
		return engine.QUAT_IDENTITY
	}
	return engine.QUAT_IDENTITY
}

// Reads the canonical scalar channel (rotation weight, toe pitch, or residual weight) for `target`.
rig_get_control_scalar :: proc(frame: ^Control_Frame, target: Rig_Control_Target) -> f32 {
	if frame == nil do return 0
	switch target {
	case .Pelvis:     return frame.pelvis_rot_weight
	case .Spine:      return frame.spine_rot_weight
	case .Chest:      return frame.chest_rot_weight
	case .Head:       return frame.head_rot_weight
	case .Left_Foot:  return frame.left_foot_rot_weight
	case .Right_Foot: return frame.right_foot_rot_weight
	case .Left_Hand:  return frame.left_hand_rot_weight
	case .Right_Hand: return frame.right_hand_rot_weight
	case .Left_Toe:   return frame.left_toe_pitch
	case .Right_Toe:  return frame.right_toe_pitch
	case .Residual:   return frame.residual_weight
	case .Look_At, .Left_Knee_Pole, .Right_Knee_Pole, .Left_Elbow_Pole, .Right_Elbow_Pole:
		return 1.0
	}
	return 0
}

@(private = "file")
_rig_apply_rot_weighted :: #force_inline proc(cur_rot: ^[4]f32, cur_w: ^f32, rot: [4]f32, w: f32) {
	len_sq := rot.x * rot.x + rot.y * rot.y + rot.z * rot.z + rot.w * rot.w
	if len_sq > 1e-12 {
		cur_rot^ = quat_nlerp(cur_rot^, quat_normalize_xyzw(rot), w)
		cur_w^ = max(cur_w^, w)
	}
}

// Applies weighted position & orientation overrides onto `frame` for the specified `target`.
// Non-zero quaternions are normalized and nlerped into the current control orientation by `weight`.
rig_set_control :: proc(frame: ^Control_Frame, target: Rig_Control_Target, pos: [3]f32, rot: [4]f32, weight: f32 = 1.0) {
	if frame == nil do return
	w := clamp(weight, f32(0.0), f32(1.0))
	if w <= 0.0 do return

	switch target {
	case .Pelvis:
		frame.pelvis_pos = linalg.lerp(frame.pelvis_pos, pos, w)
		_rig_apply_rot_weighted(&frame.pelvis_rot, &frame.pelvis_rot_weight, rot, w)
	case .Spine:
		_rig_apply_rot_weighted(&frame.spine_rot, &frame.spine_rot_weight, rot, w)
	case .Chest:
		_rig_apply_rot_weighted(&frame.chest_rot, &frame.chest_rot_weight, rot, w)
	case .Head:
		frame.head_pos = linalg.lerp(frame.head_pos, pos, w)
		_rig_apply_rot_weighted(&frame.head_rot, &frame.head_rot_weight, rot, w)
	case .Look_At:
		if linalg.length2(pos) <= 0.001 {
			frame.look_at_weight *= (1.0 - w)
			if w >= 0.999 do frame.look_at_target = {0.0, 0.0, 0.0}
		} else if linalg.length2(frame.look_at_target) <= 0.001 || frame.look_at_weight <= 0.0001 {
			frame.look_at_target = pos
			frame.look_at_weight = w
		} else {
			frame.look_at_target = linalg.lerp(frame.look_at_target, pos, w)
			frame.look_at_weight = math.lerp(frame.look_at_weight, f32(1.0), w)
		}
	case .Left_Foot:
		frame.left_foot_pos = linalg.lerp(frame.left_foot_pos, pos, w)
		_rig_apply_rot_weighted(&frame.left_foot_rot, &frame.left_foot_rot_weight, rot, w)
	case .Right_Foot:
		frame.right_foot_pos = linalg.lerp(frame.right_foot_pos, pos, w)
		_rig_apply_rot_weighted(&frame.right_foot_rot, &frame.right_foot_rot_weight, rot, w)
	case .Left_Knee_Pole:
		frame.left_knee_pole = linalg.lerp(frame.left_knee_pole, pos, w)
	case .Right_Knee_Pole:
		frame.right_knee_pole = linalg.lerp(frame.right_knee_pole, pos, w)
	case .Left_Hand:
		frame.left_hand_pos = linalg.lerp(frame.left_hand_pos, pos, w)
		_rig_apply_rot_weighted(&frame.left_hand_rot, &frame.left_hand_rot_weight, rot, w)
	case .Right_Hand:
		frame.right_hand_pos = linalg.lerp(frame.right_hand_pos, pos, w)
		_rig_apply_rot_weighted(&frame.right_hand_rot, &frame.right_hand_rot_weight, rot, w)
	case .Left_Elbow_Pole:
		frame.left_elbow_pole = linalg.lerp(frame.left_elbow_pole, pos, w)
	case .Right_Elbow_Pole:
		frame.right_elbow_pole = linalg.lerp(frame.right_elbow_pole, pos, w)
	case .Left_Toe:
		frame.left_toe_pitch = linalg.lerp(frame.left_toe_pitch, pos.x, w)
	case .Right_Toe:
		frame.right_toe_pitch = linalg.lerp(frame.right_toe_pitch, pos.x, w)
	case .Residual:
		frame.residual_weight = linalg.lerp(frame.residual_weight, clamp(pos.x, f32(0.0), f32(1.0)), w)
	}
}

@(private = "file")
_rig_add_rot_weighted :: #force_inline proc(cur_rot: ^[4]f32, cur_w: ^f32, delta_rot: [4]f32, w: f32) {
	len_sq := delta_rot.x * delta_rot.x + delta_rot.y * delta_rot.y + delta_rot.z * delta_rot.z + delta_rot.w * delta_rot.w
	if len_sq > 1e-12 {
		step := quat_nlerp(engine.QUAT_IDENTITY, quat_normalize_xyzw(delta_rot), w)
		cur_rot^ = quat_mul(step, cur_rot^)
		cur_w^ = max(cur_w^, w)
	}
}

// Composes additive position & orientation offsets onto `frame` without clobbering underlying clip poses.
rig_add_control_offset :: proc(frame: ^Control_Frame, target: Rig_Control_Target, delta_pos: [3]f32, delta_rot: [4]f32, weight: f32 = 1.0) {
	if frame == nil do return
	w := clamp(weight, f32(0.0), f32(1.0))
	if w <= 0.0 do return
	dp := delta_pos * w

	switch target {
	case .Pelvis:
		frame.pelvis_pos += dp
		_rig_add_rot_weighted(&frame.pelvis_rot, &frame.pelvis_rot_weight, delta_rot, w)
	case .Spine:
		_rig_add_rot_weighted(&frame.spine_rot, &frame.spine_rot_weight, delta_rot, w)
	case .Chest:
		_rig_add_rot_weighted(&frame.chest_rot, &frame.chest_rot_weight, delta_rot, w)
	case .Head:
		frame.head_pos += dp
		_rig_add_rot_weighted(&frame.head_rot, &frame.head_rot_weight, delta_rot, w)
	case .Look_At:
		frame.look_at_target += dp
	case .Left_Foot:
		frame.left_foot_pos += dp
		_rig_add_rot_weighted(&frame.left_foot_rot, &frame.left_foot_rot_weight, delta_rot, w)
	case .Right_Foot:
		frame.right_foot_pos += dp
		_rig_add_rot_weighted(&frame.right_foot_rot, &frame.right_foot_rot_weight, delta_rot, w)
	case .Left_Knee_Pole:
		frame.left_knee_pole += dp
	case .Right_Knee_Pole:
		frame.right_knee_pole += dp
	case .Left_Hand:
		frame.left_hand_pos += dp
		_rig_add_rot_weighted(&frame.left_hand_rot, &frame.left_hand_rot_weight, delta_rot, w)
	case .Right_Hand:
		frame.right_hand_pos += dp
		_rig_add_rot_weighted(&frame.right_hand_rot, &frame.right_hand_rot_weight, delta_rot, w)
	case .Left_Elbow_Pole:
		frame.left_elbow_pole += dp
	case .Right_Elbow_Pole:
		frame.right_elbow_pole += dp
	case .Left_Toe:
		frame.left_toe_pitch += dp.x
	case .Right_Toe:
		frame.right_toe_pitch += dp.x
	case .Residual:
		frame.residual_weight = clamp(frame.residual_weight + dp.x, f32(0.0), f32(1.0))
	}
}

// Writes the canonical scalar channel (rotation weight, toe pitch, or residual weight) for `target`.
rig_set_control_scalar :: proc(frame: ^Control_Frame, target: Rig_Control_Target, val: f32) {
	if frame == nil do return
	switch target {
	case .Pelvis:     frame.pelvis_rot_weight = clamp(val, f32(0.0), f32(1.0))
	case .Spine:      frame.spine_rot_weight = clamp(val, f32(0.0), f32(1.0))
	case .Chest:      frame.chest_rot_weight = clamp(val, f32(0.0), f32(1.0))
	case .Head:       frame.head_rot_weight = clamp(val, f32(0.0), f32(1.0))
	case .Left_Foot:  frame.left_foot_rot_weight = clamp(val, f32(0.0), f32(1.0))
	case .Right_Foot: frame.right_foot_rot_weight = clamp(val, f32(0.0), f32(1.0))
	case .Left_Hand:  frame.left_hand_rot_weight = clamp(val, f32(0.0), f32(1.0))
	case .Right_Hand: frame.right_hand_rot_weight = clamp(val, f32(0.0), f32(1.0))
	case .Left_Toe:   frame.left_toe_pitch = val
	case .Right_Toe:  frame.right_toe_pitch = val
	case .Residual:   frame.residual_weight = clamp(val, f32(0.0), f32(1.0))
	case .Look_At, .Left_Knee_Pole, .Right_Knee_Pole, .Left_Elbow_Pole, .Right_Elbow_Pole:
	}
}

@(private = "file")
_is_finite_f32 :: #force_inline proc(v: f32) -> bool {
	return !math.is_nan(v) && !math.is_inf(v, 0)
}

@(private = "file")
_is_finite_vec3 :: #force_inline proc(v: [3]f32) -> bool {
	return _is_finite_f32(v.x) && _is_finite_f32(v.y) && _is_finite_f32(v.z)
}

// Frame-rate-independent exponential smoothing towards `target` with `half_life` seconds.
rig_damp_f32 :: #force_inline proc(cur, target, half_life, dt: f32) -> f32 {
	safe_target := _is_finite_f32(target) ? target : f32(0.0)
	if !_is_finite_f32(cur) do return safe_target
	if !_is_finite_f32(dt) || dt <= 0.0 do return cur
	if !_is_finite_f32(half_life) do return cur
	if half_life <= 1e-5 do return safe_target
	alpha := 1.0 - math.exp(-0.69314718 * dt / half_life)
	return cur + (safe_target - cur) * clamp(alpha, f32(0.0), f32(1.0))
}

// Frame-rate-independent 3D vector exponential smoothing towards `target` with `half_life` seconds.
rig_damp_vec3 :: #force_inline proc(cur, target: [3]f32, half_life, dt: f32) -> [3]f32 {
	safe_target := _is_finite_vec3(target) ? target : [3]f32{}
	if !_is_finite_vec3(cur) do return safe_target
	if !_is_finite_f32(dt) || dt <= 0.0 do return cur
	if !_is_finite_f32(half_life) do return cur
	if half_life <= 1e-5 do return safe_target
	alpha := 1.0 - math.exp(-0.69314718 * dt / half_life)
	return linalg.lerp(cur, safe_target, clamp(alpha, f32(0.0), f32(1.0)))
}

// Unconditionally stable semi-implicit harmonic spring update for a scalar coordinate.
rig_spring_f32 :: proc(cur: ^f32, vel: ^f32, target, stiffness, damping, dt: f32) {
	if cur == nil || vel == nil do return
	safe_target := _is_finite_f32(target) ? target : f32(0.0)
	if !_is_finite_f32(cur^) || !_is_finite_f32(vel^) {
		cur^ = safe_target
		vel^ = 0.0
		return
	}
	if !_is_finite_f32(dt) || dt <= 0.0 || !_is_finite_f32(stiffness) || !_is_finite_f32(damping) do return
	step_dt := clamp(dt, f32(0.0), f32(0.05))
	substeps :: 2
	h := step_dt / f32(substeps)
	k := clamp(stiffness, f32(0.0), f32(2000.0))
	c := clamp(damping, f32(0.0), f32(200.0))
	damp_div := 1.0 + c * h
	for _ in 0 ..< substeps {
		vel^ = (vel^ + (safe_target - cur^) * k * h) / damp_div
		cur^ += vel^ * h
	}
}

// Unconditionally stable semi-implicit harmonic spring update for a 3D control target.
rig_spring_vec3 :: proc(cur: ^[3]f32, vel: ^[3]f32, target: [3]f32, stiffness, damping, dt: f32) {
	if cur == nil || vel == nil do return
	safe_target := _is_finite_vec3(target) ? target : [3]f32{}
	if !_is_finite_vec3(cur^) || !_is_finite_vec3(vel^) {
		cur^ = safe_target
		vel^ = {}
		return
	}
	if !_is_finite_f32(dt) || dt <= 0.0 || !_is_finite_f32(stiffness) || !_is_finite_f32(damping) do return
	step_dt := clamp(dt, f32(0.0), f32(0.05))
	substeps :: 2
	h := step_dt / f32(substeps)
	k := clamp(stiffness, f32(0.0), f32(2000.0))
	c := clamp(damping, f32(0.0), f32(200.0))
	damp_div := 1.0 + c * h
	for _ in 0 ..< substeps {
		vel^ = (vel^ + (safe_target - cur^) * k * h) / damp_div
		cur^ += vel^ * h
	}
}

// Converts XYZ Euler angles in degrees to an xyzw normalized quaternion via engine core math.
rig_euler_deg_to_quat :: #force_inline proc(euler_deg: [3]f32) -> [4]f32 {
	return engine.quat_from_euler_xyz(euler_deg.x, euler_deg.y, euler_deg.z)
}
