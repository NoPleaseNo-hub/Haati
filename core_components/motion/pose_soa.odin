package motion

import "base:runtime"
import "core:math"
import "core:math/linalg"
import "core:slice"
import "core:strings"
import "core:sync"
import "haati:engine"

// Pure Structure-of-Arrays skeleton pose view (non-owning).
Pose_SOA :: struct {
	joint_count: int,
	pos:         [][3]f32,
	rot:         [][4]f32,
	scale:       [][3]f32,
}

// Reusable owned backing buffers per MotionPlayer so multi-core workers allocate nothing.
Pose_SOA_Storage :: struct {
	pos:   [dynamic][3]f32,
	rot:   [dynamic][4]f32,
	scale: [dynamic][3]f32,
}

pose_soa_storage_resize :: proc(s: ^Pose_SOA_Storage, count: int, alloc := context.allocator) {
	if s == nil do return
	prev := context.allocator
	context.allocator = alloc
	defer context.allocator = prev
	if len(s.pos) != count do resize(&s.pos, count)
	if len(s.rot) != count do resize(&s.rot, count)
	if len(s.scale) != count do resize(&s.scale, count)
}

pose_soa_storage_view :: #force_inline proc(s: ^Pose_SOA_Storage) -> Pose_SOA {
	if s == nil do return {}
	n := len(s.pos)
	return Pose_SOA{
		joint_count = n,
		pos         = s.pos[:n],
		rot         = s.rot[:n],
		scale       = s.scale[:n],
	}
}

pose_soa_storage_destroy :: proc(s: ^Pose_SOA_Storage) {
	if s == nil do return
	delete(s.pos)
	delete(s.rot)
	delete(s.scale)
	s^ = {}
}

quat_normalize_xyzw :: #force_inline proc(q: [4]f32) -> [4]f32 {
	len_sq := q.x * q.x + q.y * q.y + q.z * q.z + q.w * q.w
	if len_sq > 1e-12 && !math.is_inf(len_sq, 0) && !math.is_nan(len_sq) {
		inv := 1.0 / math.sqrt(len_sq)
		return q * inv
	}
	return engine.QUAT_IDENTITY
}

quat_nlerp :: #force_inline proc(a, b: [4]f32, t: f32) -> [4]f32 {
	bb := b
	if a.x * b.x + a.y * b.y + a.z * b.z + a.w * b.w < 0 {
		bb = -b
	}
	return quat_normalize_xyzw(linalg.lerp(a, bb, clamp(t, f32(0.0), f32(1.0))))
}

quat_mul :: #force_inline proc(a, b: [4]f32) -> [4]f32 {
	return quat_normalize_xyzw(engine.quat_from_native(engine.quat_to_native(a) * engine.quat_to_native(b)))
}

quat_conj :: #force_inline proc(q: [4]f32) -> [4]f32 {
	return {-q.x, -q.y, -q.z, q.w}
}

pose_soa_reset_to_rest :: proc(pose: ^Pose_SOA, skel: engine.Skeleton_Data) {
	if pose == nil do return
	n := min(pose.joint_count, len(skel.rest_local_pos))
	if n > 0 {
		copy(pose.pos[:n], skel.rest_local_pos[:n])
		copy(pose.rot[:n], skel.rest_local_rot[:n])
		copy(pose.scale[:n], skel.rest_local_scale[:n])
	}
	for i in n ..< pose.joint_count {
		pose.pos[i] = {}
		pose.rot[i] = engine.QUAT_IDENTITY
		pose.scale[i] = {1, 1, 1}
	}
}

pose_soa_blend :: proc(out: ^Pose_SOA, a, b: Pose_SOA, alpha: f32) {
	if out == nil do return
	t := clamp(alpha, f32(0.0), f32(1.0))
	n := min(out.joint_count, min(a.joint_count, b.joint_count))
	for i in 0 ..< n {
		out.pos[i] = linalg.lerp(a.pos[i], b.pos[i], t)
		out.rot[i] = quat_nlerp(a.rot[i], b.rot[i], t)
		out.scale[i] = linalg.lerp(a.scale[i], b.scale[i], t)
	}
}

pose_soa_blend_additive :: proc(out: ^Pose_SOA, base, delta, ref: Pose_SOA, weight: f32) {
	if out == nil do return
	w := clamp(weight, f32(0.0), f32(1.0))
	n := min(out.joint_count, min(base.joint_count, min(delta.joint_count, ref.joint_count)))
	for i in 0 ..< n {
		out.pos[i] = base.pos[i] + (delta.pos[i] - ref.pos[i]) * w
		diff_q := quat_mul(quat_conj(quat_normalize_xyzw(ref.rot[i])), quat_normalize_xyzw(delta.rot[i]))
		step_q := quat_nlerp(engine.QUAT_IDENTITY, diff_q, w)
		out.rot[i] = quat_mul(base.rot[i], step_q)
		out.scale[i] = base.scale[i] + (delta.scale[i] - ref.scale[i]) * w
	}
}

pose_soa_apply_residual :: proc(pose: ^Pose_SOA, residual_rot: [][4]f32, residual_mask: []u8, weight: f32) {
	if pose == nil do return
	w := clamp(weight, f32(0.0), f32(1.0))
	if w <= 1e-5 do return
	n := min(pose.joint_count, min(len(residual_rot), len(residual_mask)))
	for i in 0 ..< n {
		if residual_mask[i] == 0 do continue
		delta_q := quat_nlerp(engine.QUAT_IDENTITY, quat_normalize_xyzw(residual_rot[i]), w)
		pose.rot[i] = quat_mul(pose.rot[i], delta_q)
	}
}

// Thread-safe linear-pass topological FK + inverse-bind skin matrix palette computation.
pose_soa_compute_fk_and_palette :: proc(
	pose:          Pose_SOA,
	skel:          engine.Skeleton_Data,
	inverse_binds: []matrix[4, 4]f32,
	root_world:    matrix[4, 4]f32,
	out_world:     []matrix[4, 4]f32,
	out_palette:   []matrix[4, 4]f32,
) {
	n := min(pose.joint_count, len(out_world))
	if n <= 0 || len(skel.topo_order) < n || len(skel.parent_indices) < n do return
	for ji_u16 in skel.topo_order[:n] {
		ji := int(ji_u16)
		if ji < 0 || ji >= n do continue
		local_m := engine.trs_matrix(pose.pos[ji], pose.rot[ji], pose.scale[ji])
		p := int(skel.parent_indices[ji])
		parent_m := out_world[p] if (p >= 0 && p < n) else root_world
		wm := parent_m * local_m
		out_world[ji] = wm
		if ji < len(out_palette) && ji < len(inverse_binds) {
			out_palette[ji] = wm * inverse_binds[ji]
		}
	}
}

Control_Group :: enum u8 {
	Pelvis     = 0,
	Spine      = 1,
	Chest      = 2,
	Head       = 3,
	Look_At    = 4,
	Left_Foot  = 5,
	Right_Foot = 6,
	Left_Hand  = 7,
	Right_Hand = 8,
	Poles      = 9,
	Toes       = 10,
	Residual   = 11,
}

Control_Channel_ID :: enum u8 {
	Pelvis_Pos_X = 0,
	Pelvis_Pos_Y,
	Pelvis_Pos_Z,
	Pelvis_Rot_X,
	Pelvis_Rot_Y,
	Pelvis_Rot_Z,
	Pelvis_Rot_W,

	Spine_Rot_X,
	Spine_Rot_Y,
	Spine_Rot_Z,
	Spine_Rot_W,

	Chest_Rot_X,
	Chest_Rot_Y,
	Chest_Rot_Z,
	Chest_Rot_W,

	Head_Pos_X,
	Head_Pos_Y,
	Head_Pos_Z,
	Head_Rot_X,
	Head_Rot_Y,
	Head_Rot_Z,
	Head_Rot_W,

	Look_At_X,
	Look_At_Y,
	Look_At_Z,

	Left_Foot_Pos_X,
	Left_Foot_Pos_Y,
	Left_Foot_Pos_Z,
	Left_Foot_Rot_X,
	Left_Foot_Rot_Y,
	Left_Foot_Rot_Z,
	Left_Foot_Rot_W,
	Left_Toe_Pitch,

	Right_Foot_Pos_X,
	Right_Foot_Pos_Y,
	Right_Foot_Pos_Z,
	Right_Foot_Rot_X,
	Right_Foot_Rot_Y,
	Right_Foot_Rot_Z,
	Right_Foot_Rot_W,
	Right_Toe_Pitch,

	Left_Knee_Pole_X,
	Left_Knee_Pole_Y,
	Left_Knee_Pole_Z,
	Right_Knee_Pole_X,
	Right_Knee_Pole_Y,
	Right_Knee_Pole_Z,

	Left_Hand_Pos_X,
	Left_Hand_Pos_Y,
	Left_Hand_Pos_Z,
	Left_Hand_Rot_X,
	Left_Hand_Rot_Y,
	Left_Hand_Rot_Z,
	Left_Hand_Rot_W,

	Right_Hand_Pos_X,
	Right_Hand_Pos_Y,
	Right_Hand_Pos_Z,
	Right_Hand_Rot_X,
	Right_Hand_Rot_Y,
	Right_Hand_Rot_Z,
	Right_Hand_Rot_W,

	Left_Elbow_Pole_X,
	Left_Elbow_Pole_Y,
	Left_Elbow_Pole_Z,
	Right_Elbow_Pole_X,
	Right_Elbow_Pole_Y,
	Right_Elbow_Pole_Z,

	Residual_Weight,
}

CONTROL_CHANNEL_COUNT :: len(Control_Channel_ID)

// Pure POD character-local Control Rig effector snapshot (thread-safe, zero ECS pointers).
Control_Frame :: struct {
	pelvis_pos:            [3]f32,
	pelvis_rot:            [4]f32,
	pelvis_rot_weight:     f32,

	spine_rot:             [4]f32,
	spine_rot_weight:      f32,

	chest_rot:             [4]f32,
	chest_rot_weight:      f32,

	head_pos:              [3]f32,
	head_rot:              [4]f32,
	head_rot_weight:       f32,
	look_at_target:        [3]f32,
	look_at_weight:        f32,

	left_foot_pos:         [3]f32,
	left_foot_rot:         [4]f32,
	left_foot_rot_weight:  f32,
	left_toe_pitch:        f32,

	right_foot_pos:        [3]f32,
	right_foot_rot:        [4]f32,
	right_foot_rot_weight: f32,
	right_toe_pitch:       f32,

	left_knee_pole:        [3]f32,
	right_knee_pole:       [3]f32,

	left_hand_pos:         [3]f32,
	left_hand_rot:         [4]f32,
	left_hand_rot_weight:  f32,

	right_hand_pos:        [3]f32,
	right_hand_rot:        [4]f32,
	right_hand_rot_weight: f32,

	left_elbow_pole:       [3]f32,
	right_elbow_pole:      [3]f32,

	residual_weight:       f32,
}

control_frame_default :: proc() -> Control_Frame {
	return Control_Frame{
		pelvis_pos            = {0.0, 0.95, 0.0},
		pelvis_rot            = engine.QUAT_IDENTITY,
		pelvis_rot_weight     = 1.0,
		spine_rot             = engine.QUAT_IDENTITY,
		spine_rot_weight      = 1.0,
		chest_rot             = engine.QUAT_IDENTITY,
		chest_rot_weight      = 1.0,
		head_pos              = {0.0, 1.65, 0.0},
		head_rot              = engine.QUAT_IDENTITY,
		head_rot_weight       = 1.0,
		look_at_target        = {0.0, 0.0, 0.0},
		look_at_weight        = 1.0,
		left_foot_pos         = {0.18, 0.0, 0.0},
		left_foot_rot         = engine.QUAT_IDENTITY,
		left_foot_rot_weight  = 1.0,
		right_foot_pos        = {-0.18, 0.0, 0.0},
		right_foot_rot        = engine.QUAT_IDENTITY,
		right_foot_rot_weight = 1.0,
		left_knee_pole        = {0.18, 0.5, 0.6},
		right_knee_pole       = {-0.18, 0.5, 0.6},
		left_hand_pos         = {0.42, 0.95, 0.0},
		left_hand_rot         = engine.QUAT_IDENTITY,
		left_hand_rot_weight  = 1.0,
		right_hand_pos        = {-0.42, 0.95, 0.0},
		right_hand_rot        = engine.QUAT_IDENTITY,
		right_hand_rot_weight = 1.0,
		left_elbow_pole       = {0.55, 1.15, -0.4},
		right_elbow_pole      = {-0.55, 1.15, -0.4},
		residual_weight       = 1.0,
	}
}

control_frame_normalize_quats :: proc(f: ^Control_Frame) {
	if f == nil do return
	f.pelvis_rot = quat_normalize_xyzw(f.pelvis_rot)
	f.spine_rot = quat_normalize_xyzw(f.spine_rot)
	f.chest_rot = quat_normalize_xyzw(f.chest_rot)
	f.head_rot = quat_normalize_xyzw(f.head_rot)
	f.left_foot_rot = quat_normalize_xyzw(f.left_foot_rot)
	f.right_foot_rot = quat_normalize_xyzw(f.right_foot_rot)
	f.left_hand_rot = quat_normalize_xyzw(f.left_hand_rot)
	f.right_hand_rot = quat_normalize_xyzw(f.right_hand_rot)
}

control_frame_blend :: proc(a, b: Control_Frame, alpha: f32) -> Control_Frame {
	t := clamp(alpha, f32(0.0), f32(1.0))
	a_has_la := linalg.length2(a.look_at_target) > 0.001 && a.look_at_weight > 0.0001
	b_has_la := linalg.length2(b.look_at_target) > 0.001 && b.look_at_weight > 0.0001
	la_target: [3]f32
	la_weight: f32
	if a_has_la && b_has_la {
		la_target = linalg.lerp(a.look_at_target, b.look_at_target, t)
		la_weight = math.lerp(a.look_at_weight, b.look_at_weight, t)
	} else if a_has_la {
		la_target = a.look_at_target
		la_weight = a.look_at_weight * (1.0 - t)
	} else if b_has_la {
		la_target = b.look_at_target
		la_weight = b.look_at_weight * t
	}
	return Control_Frame{
		pelvis_pos            = linalg.lerp(a.pelvis_pos, b.pelvis_pos, t),
		pelvis_rot            = quat_nlerp(a.pelvis_rot, b.pelvis_rot, t),
		pelvis_rot_weight     = math.lerp(a.pelvis_rot_weight, b.pelvis_rot_weight, t),
		spine_rot             = quat_nlerp(a.spine_rot, b.spine_rot, t),
		spine_rot_weight      = math.lerp(a.spine_rot_weight, b.spine_rot_weight, t),
		chest_rot             = quat_nlerp(a.chest_rot, b.chest_rot, t),
		chest_rot_weight      = math.lerp(a.chest_rot_weight, b.chest_rot_weight, t),
		head_pos              = linalg.lerp(a.head_pos, b.head_pos, t),
		head_rot              = quat_nlerp(a.head_rot, b.head_rot, t),
		head_rot_weight       = math.lerp(a.head_rot_weight, b.head_rot_weight, t),
		look_at_target        = la_target,
		look_at_weight        = la_weight,
		left_foot_pos         = linalg.lerp(a.left_foot_pos, b.left_foot_pos, t),
		left_foot_rot         = quat_nlerp(a.left_foot_rot, b.left_foot_rot, t),
		left_foot_rot_weight  = math.lerp(a.left_foot_rot_weight, b.left_foot_rot_weight, t),
		left_toe_pitch        = math.lerp(a.left_toe_pitch, b.left_toe_pitch, t),
		right_foot_pos        = linalg.lerp(a.right_foot_pos, b.right_foot_pos, t),
		right_foot_rot        = quat_nlerp(a.right_foot_rot, b.right_foot_rot, t),
		right_foot_rot_weight = math.lerp(a.right_foot_rot_weight, b.right_foot_rot_weight, t),
		right_toe_pitch       = math.lerp(a.right_toe_pitch, b.right_toe_pitch, t),
		left_knee_pole        = linalg.lerp(a.left_knee_pole, b.left_knee_pole, t),
		right_knee_pole       = linalg.lerp(a.right_knee_pole, b.right_knee_pole, t),
		left_hand_pos         = linalg.lerp(a.left_hand_pos, b.left_hand_pos, t),
		left_hand_rot         = quat_nlerp(a.left_hand_rot, b.left_hand_rot, t),
		left_hand_rot_weight  = math.lerp(a.left_hand_rot_weight, b.left_hand_rot_weight, t),
		right_hand_pos        = linalg.lerp(a.right_hand_pos, b.right_hand_pos, t),
		right_hand_rot        = quat_nlerp(a.right_hand_rot, b.right_hand_rot, t),
		right_hand_rot_weight = math.lerp(a.right_hand_rot_weight, b.right_hand_rot_weight, t),
		left_elbow_pole       = linalg.lerp(a.left_elbow_pole, b.left_elbow_pole, t),
		right_elbow_pole      = linalg.lerp(a.right_elbow_pole, b.right_elbow_pole, t),
		residual_weight       = math.lerp(a.residual_weight, b.residual_weight, t),
	}
}

control_channel_name :: proc(id: Control_Channel_ID) -> string {
	switch id {
	case .Pelvis_Pos_X:      return "pelvis.pos.x"
	case .Pelvis_Pos_Y:      return "pelvis.pos.y"
	case .Pelvis_Pos_Z:      return "pelvis.pos.z"
	case .Pelvis_Rot_X:      return "pelvis.rot.x"
	case .Pelvis_Rot_Y:      return "pelvis.rot.y"
	case .Pelvis_Rot_Z:      return "pelvis.rot.z"
	case .Pelvis_Rot_W:      return "pelvis.rot.w"
	case .Spine_Rot_X:       return "spine.rot.x"
	case .Spine_Rot_Y:       return "spine.rot.y"
	case .Spine_Rot_Z:       return "spine.rot.z"
	case .Spine_Rot_W:       return "spine.rot.w"
	case .Chest_Rot_X:       return "chest.rot.x"
	case .Chest_Rot_Y:       return "chest.rot.y"
	case .Chest_Rot_Z:       return "chest.rot.z"
	case .Chest_Rot_W:       return "chest.rot.w"
	case .Head_Pos_X:        return "head.pos.x"
	case .Head_Pos_Y:        return "head.pos.y"
	case .Head_Pos_Z:        return "head.pos.z"
	case .Head_Rot_X:        return "head.rot.x"
	case .Head_Rot_Y:        return "head.rot.y"
	case .Head_Rot_Z:        return "head.rot.z"
	case .Head_Rot_W:        return "head.rot.w"
	case .Look_At_X:         return "look_at.x"
	case .Look_At_Y:         return "look_at.y"
	case .Look_At_Z:         return "look_at.z"
	case .Left_Foot_Pos_X:   return "left_foot.pos.x"
	case .Left_Foot_Pos_Y:   return "left_foot.pos.y"
	case .Left_Foot_Pos_Z:   return "left_foot.pos.z"
	case .Left_Foot_Rot_X:   return "left_foot.rot.x"
	case .Left_Foot_Rot_Y:   return "left_foot.rot.y"
	case .Left_Foot_Rot_Z:   return "left_foot.rot.z"
	case .Left_Foot_Rot_W:   return "left_foot.rot.w"
	case .Left_Toe_Pitch:    return "left_toe.pitch"
	case .Right_Foot_Pos_X:  return "right_foot.pos.x"
	case .Right_Foot_Pos_Y:  return "right_foot.pos.y"
	case .Right_Foot_Pos_Z:  return "right_foot.pos.z"
	case .Right_Foot_Rot_X:  return "right_foot.rot.x"
	case .Right_Foot_Rot_Y:  return "right_foot.rot.y"
	case .Right_Foot_Rot_Z:  return "right_foot.rot.z"
	case .Right_Foot_Rot_W:  return "right_foot.rot.w"
	case .Right_Toe_Pitch:   return "right_toe.pitch"
	case .Left_Knee_Pole_X:  return "left_knee_pole.x"
	case .Left_Knee_Pole_Y:  return "left_knee_pole.y"
	case .Left_Knee_Pole_Z:  return "left_knee_pole.z"
	case .Right_Knee_Pole_X: return "right_knee_pole.x"
	case .Right_Knee_Pole_Y: return "right_knee_pole.y"
	case .Right_Knee_Pole_Z: return "right_knee_pole.z"
	case .Left_Hand_Pos_X:   return "left_hand.pos.x"
	case .Left_Hand_Pos_Y:   return "left_hand.pos.y"
	case .Left_Hand_Pos_Z:   return "left_hand.pos.z"
	case .Left_Hand_Rot_X:   return "left_hand.rot.x"
	case .Left_Hand_Rot_Y:   return "left_hand.rot.y"
	case .Left_Hand_Rot_Z:   return "left_hand.rot.z"
	case .Left_Hand_Rot_W:   return "left_hand.rot.w"
	case .Right_Hand_Pos_X:  return "right_hand.pos.x"
	case .Right_Hand_Pos_Y:  return "right_hand.pos.y"
	case .Right_Hand_Pos_Z:  return "right_hand.pos.z"
	case .Right_Hand_Rot_X:  return "right_hand.rot.x"
	case .Right_Hand_Rot_Y:  return "right_hand.rot.y"
	case .Right_Hand_Rot_Z:  return "right_hand.rot.z"
	case .Right_Hand_Rot_W:  return "right_hand.rot.w"
	case .Left_Elbow_Pole_X: return "left_elbow_pole.x"
	case .Left_Elbow_Pole_Y: return "left_elbow_pole.y"
	case .Left_Elbow_Pole_Z: return "left_elbow_pole.z"
	case .Right_Elbow_Pole_X:return "right_elbow_pole.x"
	case .Right_Elbow_Pole_Y:return "right_elbow_pole.y"
	case .Right_Elbow_Pole_Z:return "right_elbow_pole.z"
	case .Residual_Weight:   return "residual.weight"
	}
	return "unknown"
}

control_channel_group :: proc(id: Control_Channel_ID) -> Control_Group {
	switch id {
	case .Pelvis_Pos_X ..= .Pelvis_Rot_W:
		return .Pelvis
	case .Spine_Rot_X ..= .Spine_Rot_W:
		return .Spine
	case .Chest_Rot_X ..= .Chest_Rot_W:
		return .Chest
	case .Head_Pos_X ..= .Head_Rot_W:
		return .Head
	case .Look_At_X ..= .Look_At_Z:
		return .Look_At
	case .Left_Foot_Pos_X ..= .Left_Foot_Rot_W:
		return .Left_Foot
	case .Left_Toe_Pitch, .Right_Toe_Pitch:
		return .Toes
	case .Right_Foot_Pos_X ..= .Right_Foot_Rot_W:
		return .Right_Foot
	case .Left_Knee_Pole_X ..= .Right_Knee_Pole_Z, .Left_Elbow_Pole_X ..= .Right_Elbow_Pole_Z:
		return .Poles
	case .Left_Hand_Pos_X ..= .Left_Hand_Rot_W:
		return .Left_Hand
	case .Right_Hand_Pos_X ..= .Right_Hand_Rot_W:
		return .Right_Hand
	case .Residual_Weight:
		return .Residual
	}
	return .Pelvis
}

control_frame_set_channel :: proc(f: ^Control_Frame, id: Control_Channel_ID, val: f32) {
	if f == nil do return
	switch id {
	case .Pelvis_Pos_X:      f.pelvis_pos.x = val
	case .Pelvis_Pos_Y:      f.pelvis_pos.y = val
	case .Pelvis_Pos_Z:      f.pelvis_pos.z = val
	case .Pelvis_Rot_X:      f.pelvis_rot.x = val
	case .Pelvis_Rot_Y:      f.pelvis_rot.y = val
	case .Pelvis_Rot_Z:      f.pelvis_rot.z = val
	case .Pelvis_Rot_W:      f.pelvis_rot.w = val
	case .Spine_Rot_X:       f.spine_rot.x = val
	case .Spine_Rot_Y:       f.spine_rot.y = val
	case .Spine_Rot_Z:       f.spine_rot.z = val
	case .Spine_Rot_W:       f.spine_rot.w = val
	case .Chest_Rot_X:       f.chest_rot.x = val
	case .Chest_Rot_Y:       f.chest_rot.y = val
	case .Chest_Rot_Z:       f.chest_rot.z = val
	case .Chest_Rot_W:       f.chest_rot.w = val
	case .Head_Pos_X:        f.head_pos.x = val
	case .Head_Pos_Y:        f.head_pos.y = val
	case .Head_Pos_Z:        f.head_pos.z = val
	case .Head_Rot_X:        f.head_rot.x = val
	case .Head_Rot_Y:        f.head_rot.y = val
	case .Head_Rot_Z:        f.head_rot.z = val
	case .Head_Rot_W:        f.head_rot.w = val
	case .Look_At_X:         f.look_at_target.x = val
	case .Look_At_Y:         f.look_at_target.y = val
	case .Look_At_Z:         f.look_at_target.z = val
	case .Left_Foot_Pos_X:   f.left_foot_pos.x = val
	case .Left_Foot_Pos_Y:   f.left_foot_pos.y = val
	case .Left_Foot_Pos_Z:   f.left_foot_pos.z = val
	case .Left_Foot_Rot_X:   f.left_foot_rot.x = val
	case .Left_Foot_Rot_Y:   f.left_foot_rot.y = val
	case .Left_Foot_Rot_Z:   f.left_foot_rot.z = val
	case .Left_Foot_Rot_W:   f.left_foot_rot.w = val
	case .Left_Toe_Pitch:    f.left_toe_pitch = val
	case .Right_Foot_Pos_X:  f.right_foot_pos.x = val
	case .Right_Foot_Pos_Y:  f.right_foot_pos.y = val
	case .Right_Foot_Pos_Z:  f.right_foot_pos.z = val
	case .Right_Foot_Rot_X:  f.right_foot_rot.x = val
	case .Right_Foot_Rot_Y:  f.right_foot_rot.y = val
	case .Right_Foot_Rot_Z:  f.right_foot_rot.z = val
	case .Right_Foot_Rot_W:  f.right_foot_rot.w = val
	case .Right_Toe_Pitch:   f.right_toe_pitch = val
	case .Left_Knee_Pole_X:  f.left_knee_pole.x = val
	case .Left_Knee_Pole_Y:  f.left_knee_pole.y = val
	case .Left_Knee_Pole_Z:  f.left_knee_pole.z = val
	case .Right_Knee_Pole_X: f.right_knee_pole.x = val
	case .Right_Knee_Pole_Y: f.right_knee_pole.y = val
	case .Right_Knee_Pole_Z: f.right_knee_pole.z = val
	case .Left_Hand_Pos_X:   f.left_hand_pos.x = val
	case .Left_Hand_Pos_Y:   f.left_hand_pos.y = val
	case .Left_Hand_Pos_Z:   f.left_hand_pos.z = val
	case .Left_Hand_Rot_X:   f.left_hand_rot.x = val
	case .Left_Hand_Rot_Y:   f.left_hand_rot.y = val
	case .Left_Hand_Rot_Z:   f.left_hand_rot.z = val
	case .Left_Hand_Rot_W:   f.left_hand_rot.w = val
	case .Right_Hand_Pos_X:  f.right_hand_pos.x = val
	case .Right_Hand_Pos_Y:  f.right_hand_pos.y = val
	case .Right_Hand_Pos_Z:  f.right_hand_pos.z = val
	case .Right_Hand_Rot_X:  f.right_hand_rot.x = val
	case .Right_Hand_Rot_Y:  f.right_hand_rot.y = val
	case .Right_Hand_Rot_Z:  f.right_hand_rot.z = val
	case .Right_Hand_Rot_W:  f.right_hand_rot.w = val
	case .Left_Elbow_Pole_X: f.left_elbow_pole.x = val
	case .Left_Elbow_Pole_Y: f.left_elbow_pole.y = val
	case .Left_Elbow_Pole_Z: f.left_elbow_pole.z = val
	case .Right_Elbow_Pole_X:f.right_elbow_pole.x = val
	case .Right_Elbow_Pole_Y:f.right_elbow_pole.y = val
	case .Right_Elbow_Pole_Z:f.right_elbow_pole.z = val
	case .Residual_Weight:   f.residual_weight = val
	}
}

control_frame_get_channel :: proc(f: ^Control_Frame, id: Control_Channel_ID) -> f32 {
	if f == nil do return 0
	switch id {
	case .Pelvis_Pos_X:      return f.pelvis_pos.x
	case .Pelvis_Pos_Y:      return f.pelvis_pos.y
	case .Pelvis_Pos_Z:      return f.pelvis_pos.z
	case .Pelvis_Rot_X:      return f.pelvis_rot.x
	case .Pelvis_Rot_Y:      return f.pelvis_rot.y
	case .Pelvis_Rot_Z:      return f.pelvis_rot.z
	case .Pelvis_Rot_W:      return f.pelvis_rot.w
	case .Spine_Rot_X:       return f.spine_rot.x
	case .Spine_Rot_Y:       return f.spine_rot.y
	case .Spine_Rot_Z:       return f.spine_rot.z
	case .Spine_Rot_W:       return f.spine_rot.w
	case .Chest_Rot_X:       return f.chest_rot.x
	case .Chest_Rot_Y:       return f.chest_rot.y
	case .Chest_Rot_Z:       return f.chest_rot.z
	case .Chest_Rot_W:       return f.chest_rot.w
	case .Head_Pos_X:        return f.head_pos.x
	case .Head_Pos_Y:        return f.head_pos.y
	case .Head_Pos_Z:        return f.head_pos.z
	case .Head_Rot_X:        return f.head_rot.x
	case .Head_Rot_Y:        return f.head_rot.y
	case .Head_Rot_Z:        return f.head_rot.z
	case .Head_Rot_W:        return f.head_rot.w
	case .Look_At_X:         return f.look_at_target.x
	case .Look_At_Y:         return f.look_at_target.y
	case .Look_At_Z:         return f.look_at_target.z
	case .Left_Foot_Pos_X:   return f.left_foot_pos.x
	case .Left_Foot_Pos_Y:   return f.left_foot_pos.y
	case .Left_Foot_Pos_Z:   return f.left_foot_pos.z
	case .Left_Foot_Rot_X:   return f.left_foot_rot.x
	case .Left_Foot_Rot_Y:   return f.left_foot_rot.y
	case .Left_Foot_Rot_Z:   return f.left_foot_rot.z
	case .Left_Foot_Rot_W:   return f.left_foot_rot.w
	case .Left_Toe_Pitch:    return f.left_toe_pitch
	case .Right_Foot_Pos_X:  return f.right_foot_pos.x
	case .Right_Foot_Pos_Y:  return f.right_foot_pos.y
	case .Right_Foot_Pos_Z:  return f.right_foot_pos.z
	case .Right_Foot_Rot_X:  return f.right_foot_rot.x
	case .Right_Foot_Rot_Y:  return f.right_foot_rot.y
	case .Right_Foot_Rot_Z:  return f.right_foot_rot.z
	case .Right_Foot_Rot_W:  return f.right_foot_rot.w
	case .Right_Toe_Pitch:   return f.right_toe_pitch
	case .Left_Knee_Pole_X:  return f.left_knee_pole.x
	case .Left_Knee_Pole_Y:  return f.left_knee_pole.y
	case .Left_Knee_Pole_Z:  return f.left_knee_pole.z
	case .Right_Knee_Pole_X: return f.right_knee_pole.x
	case .Right_Knee_Pole_Y: return f.right_knee_pole.y
	case .Right_Knee_Pole_Z: return f.right_knee_pole.z
	case .Left_Hand_Pos_X:   return f.left_hand_pos.x
	case .Left_Hand_Pos_Y:   return f.left_hand_pos.y
	case .Left_Hand_Pos_Z:   return f.left_hand_pos.z
	case .Left_Hand_Rot_X:   return f.left_hand_rot.x
	case .Left_Hand_Rot_Y:   return f.left_hand_rot.y
	case .Left_Hand_Rot_Z:   return f.left_hand_rot.z
	case .Left_Hand_Rot_W:   return f.left_hand_rot.w
	case .Right_Hand_Pos_X:  return f.right_hand_pos.x
	case .Right_Hand_Pos_Y:  return f.right_hand_pos.y
	case .Right_Hand_Pos_Z:  return f.right_hand_pos.z
	case .Right_Hand_Rot_X:  return f.right_hand_rot.x
	case .Right_Hand_Rot_Y:  return f.right_hand_rot.y
	case .Right_Hand_Rot_Z:  return f.right_hand_rot.z
	case .Right_Hand_Rot_W:  return f.right_hand_rot.w
	case .Left_Elbow_Pole_X: return f.left_elbow_pole.x
	case .Left_Elbow_Pole_Y: return f.left_elbow_pole.y
	case .Left_Elbow_Pole_Z: return f.left_elbow_pole.z
	case .Right_Elbow_Pole_X:return f.right_elbow_pole.x
	case .Right_Elbow_Pole_Y:return f.right_elbow_pole.y
	case .Right_Elbow_Pole_Z:return f.right_elbow_pole.z
	case .Residual_Weight:   return f.residual_weight
	}
	return 0
}

// -----------------------------------------------------------------------------
// Zero-Cycle Control Solver & Native Body Harmonics Eval Hooks (Phases 3 & 5)
// -----------------------------------------------------------------------------

Control_Frame_Solver_Proc :: proc(
	frame:         ^Control_Frame,
	skel:          engine.Skeleton_Data,
	joint_names:   []string,
	inverse_binds: []matrix[4, 4]f32,
	out_pose:      ^Pose_SOA,
	user_data:     rawptr,
) -> bool

Control_Frame_Extractor_Proc :: proc(
	pose:      Pose_SOA,
	skel:      engine.Skeleton_Data,
	out_frame: ^Control_Frame,
) -> bool

Motion_Rig_Eval_Proc :: proc(
	entity:    engine.Transform_Handle,
	dt:        f32,
	time:      f32,
	frame:     ^Control_Frame,
	pose:      ^Pose_SOA,
	user_data: rawptr,
)

@(private = "file") _control_solver_mu: sync.RW_Mutex
@(private = "file") _control_solver_fn: Control_Frame_Solver_Proc
@(private = "file") _control_extractor_fn: Control_Frame_Extractor_Proc

@(private = "file") _rig_eval_mu: sync.RW_Mutex
@(private = "file") _rig_eval_procs: map[string]Motion_Rig_Eval_Proc

motion_register_control_solver :: proc(fn: Control_Frame_Solver_Proc) {
	sync.rw_mutex_lock(&_control_solver_mu)
	defer sync.rw_mutex_unlock(&_control_solver_mu)
	_control_solver_fn = fn
}

motion_get_control_solver :: proc() -> Control_Frame_Solver_Proc {
	sync.rw_mutex_shared_lock(&_control_solver_mu)
	defer sync.rw_mutex_shared_unlock(&_control_solver_mu)
	return _control_solver_fn
}

motion_register_control_extractor :: proc(fn: Control_Frame_Extractor_Proc) {
	sync.rw_mutex_lock(&_control_solver_mu)
	defer sync.rw_mutex_unlock(&_control_solver_mu)
	_control_extractor_fn = fn
}

motion_get_control_extractor :: proc() -> Control_Frame_Extractor_Proc {
	sync.rw_mutex_shared_lock(&_control_solver_mu)
	defer sync.rw_mutex_shared_unlock(&_control_solver_mu)
	return _control_extractor_fn
}

motion_register_rig_eval_proc :: proc(name: string, fn: Motion_Rig_Eval_Proc) {
	if len(name) == 0 do return
	sync.rw_mutex_lock(&_rig_eval_mu)
	defer sync.rw_mutex_unlock(&_rig_eval_mu)
	alloc := runtime.default_allocator()
	if _rig_eval_procs == nil {
		_rig_eval_procs = make(map[string]Motion_Rig_Eval_Proc, 16, alloc)
	}
	if fn == nil {
		// Safely delete owned key if removing.
		for k in _rig_eval_procs {
			if k == name {
				delete_key(&_rig_eval_procs, k)
				delete(k, alloc)
				break
			}
		}
		return
	}
	if _, exists := _rig_eval_procs[name]; !exists {
		_rig_eval_procs[strings.clone(name, alloc)] = fn
	} else {
		_rig_eval_procs[name] = fn
	}
}

motion_find_rig_eval_proc :: proc(name: string) -> Motion_Rig_Eval_Proc {
	if len(name) == 0 do return nil
	sync.rw_mutex_shared_lock(&_rig_eval_mu)
	defer sync.rw_mutex_shared_unlock(&_rig_eval_mu)
	if _rig_eval_procs == nil do return nil
	return _rig_eval_procs[name] or_else nil
}

// Returns a sorted slice of registered `Motion_Rig_Eval_Proc` names (allocated on `alloc`).
motion_list_rig_eval_procs :: proc(alloc := context.temp_allocator) -> []string {
	sync.rw_mutex_shared_lock(&_rig_eval_mu)
	defer sync.rw_mutex_shared_unlock(&_rig_eval_mu)
	if len(_rig_eval_procs) == 0 do return nil
	out := make([]string, len(_rig_eval_procs), alloc)
	idx := 0
	for k in _rig_eval_procs {
		out[idx] = strings.clone(k, alloc)
		idx += 1
	}
	slice.sort(out)
	return out
}

@(phase={key=engine.Phase.Shutdown, order=21})
_motion_hooks_shutdown :: proc() {
	sync.rw_mutex_lock(&_rig_eval_mu)
	defer sync.rw_mutex_unlock(&_rig_eval_mu)
	alloc := runtime.default_allocator()
	for k in _rig_eval_procs do delete(k, alloc)
	delete(_rig_eval_procs)
	_rig_eval_procs = nil
}
