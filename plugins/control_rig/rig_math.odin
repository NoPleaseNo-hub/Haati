package control_rig

// Pure Math Library for Procedural Animation & Control Rig Solvers.
// Ported and enhanced from Godot's RigFunctions (Zero-iteration analytical IK).

import "core:math"
import "core:math/linalg"
import engine "haati:engine"

// Computes rotation aiming forward at target with given up reference
look_rotation :: proc(forward, up: [3]f32) -> [4]f32 {
	f_len2 := linalg.length2(forward)
	if f_len2 < 0.000001 || math.is_nan(f_len2) || math.is_inf(f_len2, 0) do return engine.QUAT_IDENTITY

	f := forward * (1.0 / math.sqrt(f_len2))
	u := safe_normalize(up, {0, 1, 0})

	r := linalg.cross(u, f)
	r_len2 := linalg.length2(r)
	if r_len2 < 0.0001 || math.is_nan(r_len2) || math.is_inf(r_len2, 0) {
		r = linalg.cross([3]f32{1, 0, 0}, f)
		r_len2 = linalg.length2(r)
		if r_len2 < 0.0001 || math.is_nan(r_len2) || math.is_inf(r_len2, 0) {
			r = linalg.cross([3]f32{0, 0, 1}, f)
		}
	}
	r = safe_normalize(r, {1, 0, 0})
	u = safe_normalize(linalg.cross(f, r), {0, 1, 0})

	m := linalg.Matrix3f32{
		r.x, u.x, f.x,
		r.y, u.y, f.y,
		r.z, u.z, f.z,
	}
	q := safe_quat_native(linalg.quaternion_from_matrix3(m))
	return engine.quat_from_native(q)
}

// Shortest rotation from vector 'from' to vector 'to'
from_to_rotation :: proc(from, to: [3]f32) -> [4]f32 {
	f_len2 := linalg.length2(from)
	t_len2 := linalg.length2(to)
	if f_len2 < 0.000001 || t_len2 < 0.000001 ||
	   math.is_nan(f_len2) || math.is_inf(f_len2, 0) ||
	   math.is_nan(t_len2) || math.is_inf(t_len2, 0) {
		return engine.QUAT_IDENTITY
	}

	f := from * (1.0 / math.sqrt(f_len2))
	t := to * (1.0 / math.sqrt(t_len2))
	dot := linalg.dot(f, t)
	if math.is_nan(dot) || math.is_inf(dot, 0) do return engine.QUAT_IDENTITY

	if dot > 0.99999 do return engine.QUAT_IDENTITY
	if dot < -0.99999 {
		perp := abs(f.y) < 0.9 ? [3]f32{0, 1, 0} : [3]f32{1, 0, 0}
		axis := safe_normalize(linalg.cross(f, perp), {0, 1, 0})
		q := safe_quat_native(linalg.quaternion_angle_axis(math.PI, axis))
		return engine.quat_from_native(q)
	}

	c := linalg.cross(f, t)
	q := safe_quat_native(quaternion(x = c.x, y = c.y, z = c.z, w = 1.0 + dot))
	return engine.quat_from_native(q)
}

// Aim from_pos toward toward_pos
look_at :: proc(from_pos, toward_pos, world_up: [3]f32) -> [4]f32 {
	forward := toward_pos - from_pos
	f_len2 := linalg.length2(forward)
	if f_len2 < 0.000001 || math.is_nan(f_len2) || math.is_inf(f_len2, 0) do return engine.QUAT_IDENTITY
	return look_rotation(forward, world_up)
}

// Aim with pitch and yaw clamping in degrees relative to base_rot
look_at_clamped :: proc(
	from_pos, toward_pos, world_up: [3]f32,
	base_rot: [4]f32,
	yaw_limit_deg, pitch_limit_deg: f32,
) -> [4]f32 {
	full_rot := look_at(from_pos, toward_pos, world_up)
	if yaw_limit_deg <= 0 && pitch_limit_deg <= 0 do return full_rot

	base_q := safe_quat_native(engine.quat_to_native(base_rot))
	full_q := safe_quat_native(engine.quat_to_native(full_rot))
	inv_base := linalg.quaternion_inverse(base_q)
	delta := safe_quat_native(inv_base * full_q)

	// Odin `.YXZ` Euler order is `(t1=Y yaw, t2=X pitch, t3=Z roll)` for both extraction and reconstruction.
	yaw_rad, pitch_rad, roll_rad := linalg.euler_angles_from_quaternion(delta, .YXZ)
	if math.is_nan(yaw_rad) || math.is_nan(pitch_rad) || math.is_nan(roll_rad) {
		return engine.quat_from_native(base_q)
	}

	if yaw_limit_deg > 0 {
		max_yaw := math.to_radians(yaw_limit_deg)
		yaw_rad = math.clamp(yaw_rad, -max_yaw, max_yaw)
	}
	if pitch_limit_deg > 0 {
		max_pitch := math.to_radians(pitch_limit_deg)
		pitch_rad = math.clamp(pitch_rad, -max_pitch, max_pitch)
	}

	clamped_delta := safe_quat_native(linalg.quaternion_from_euler_angles(yaw_rad, pitch_rad, roll_rad, .YXZ))
	final_q := safe_quat_native(base_q * clamped_delta)
	return engine.quat_from_native(final_q)
}
