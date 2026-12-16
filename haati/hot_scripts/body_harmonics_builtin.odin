package hot_scripts

import "core:math"
import hot "haati:engine/hot_api"
import motion "haati:packages/motion"

// Inline zero-allocation per-entity harmonic locomotion state stored inside `Motion_Rig_Eval_Ctx`.
Body_Harmonics_Locomotion_State :: struct {
	phase:           f32,
	pelvis_offset_y: f32,
	pelvis_vel_y:    f32,
	smoothed_speed:  f32,
	smoothed_lean:   [3]f32,
	initialized:     bool,
}
#assert(size_of(Body_Harmonics_Locomotion_State) <= motion.MOTION_RIG_STATE_BYTES)

// Built-in native Body Harmonics additive procedural locomotion overlay.
// Runs in parallel inside `MotionPlayer` Stage 1 `job_parallel_for` workers without heap allocation.
// Composes additively onto `frame` so underlying clips remain intact at idle and blend smoothly under motion.
@(event = "rig_eval:Body_Harmonics_Locomotion")
body_harmonics_locomotion_eval :: proc(
	entity:    hot.Hot_Entity,
	dt:        f32,
	time:      f32,
	frame:     ^motion.Control_Frame,
	pose:      ^motion.Pose_SOA,
	user_data: rawptr,
) {
	_ = entity
	_ = time
	_ = pose
	if frame == nil do return

	speed := max(motion.rig_eval_get_param(user_data, "move_speed", 0.0), f32(0.0))
	stride_freq := max(motion.rig_eval_get_param(user_data, "stride_freq", 1.85), f32(0.1))
	stride_len := max(motion.rig_eval_get_param(user_data, "stride_len", 0.42), f32(0.0))
	foot_lift := max(motion.rig_eval_get_param(user_data, "foot_lift", 0.14), f32(0.0))
	lean_deg := motion.rig_eval_get_param(user_data, "lean_deg", 7.5)
	arm_swing_deg := motion.rig_eval_get_param(user_data, "arm_swing_deg", 24.0)

	st := motion.rig_eval_state_ptr(Body_Harmonics_Locomotion_State, user_data)
	phase: f32 = 0.0
	eff_speed := speed
	lean_vec: [3]f32
	pelvis_bob_y: f32 = 0.0

	if st != nil {
		if !st.initialized {
			st.smoothed_speed = speed
			st.initialized = true
		}
		st.smoothed_speed = motion.rig_damp_f32(st.smoothed_speed, speed, 0.08, dt)
		eff_speed = st.smoothed_speed
		move_w := clamp(eff_speed, f32(0.0), f32(1.0))

		rate := stride_freq * (0.25 + 0.75 * clamp(eff_speed, f32(0.0), f32(2.0)))
		st.phase += max(dt, f32(0.0)) * rate * 2.0 * math.PI
		if st.phase > 200.0 * math.PI {
			st.phase -= 200.0 * math.PI
		}
		phase = st.phase

		target_bob := (math.abs(math.sin(phase)) - 0.5) * 0.055 * move_w + math.sin(phase * 0.5) * 0.008 * (1.0 - move_w)
		motion.rig_spring_f32(&st.pelvis_offset_y, &st.pelvis_vel_y, target_bob, 190.0, 22.0, dt)
		pelvis_bob_y = st.pelvis_offset_y

		target_lean := [3]f32{
			lean_deg * move_w,
			math.sin(phase) * 4.5 * move_w,
			math.cos(phase) * 2.0 * move_w,
		}
		st.smoothed_lean = motion.rig_damp_vec3(st.smoothed_lean, target_lean, 0.07, dt)
		lean_vec = st.smoothed_lean
	} else {
		move_w := clamp(eff_speed, f32(0.0), f32(1.0))
		lean_vec = {lean_deg * move_w, 0.0, 0.0}
	}

	move_w := clamp(eff_speed, f32(0.0), f32(1.0))
	s := math.sin(phase)
	c := math.cos(phase)

	// Additive pelvis bob & subtle sway (preserves underlying clip pose cleanly at idle).
	pelvis_rot := motion.rig_euler_deg_to_quat({lean_vec.x * 0.35, -lean_vec.y * 0.5, lean_vec.z})
	motion.rig_add_control_offset(frame, .Pelvis, {c * 0.018 * move_w, pelvis_bob_y, 0.0}, pelvis_rot, 1.0)
	if move_w > 1e-4 {
		motion.rig_add_control_offset(frame, .Spine, {}, motion.rig_euler_deg_to_quat({lean_vec.x * 0.45, lean_vec.y * 0.65, -lean_vec.z * 0.4}), 1.0)
		motion.rig_add_control_offset(frame, .Chest, {}, motion.rig_euler_deg_to_quat({lean_vec.x * 0.55, lean_vec.y * 1.15, -lean_vec.z * 0.6}), 1.0)

		// Forward +Z gait: sin(phase) > 0 lifts left foot while -cos(phase) advances +Z (d/dt(-cos) = +sin > 0).
		lf_air := max(s, f32(0.0))
		rf_air := max(-s, f32(0.0))
		lf_lift := lf_air * foot_lift * move_w
		rf_lift := rf_air * foot_lift * move_w
		lf_step := -c * stride_len * 0.5 * move_w
		rf_step := c * stride_len * 0.5 * move_w

		// Tilt foot only while airborne so the grounded stance foot stays flat on the floor.
		motion.rig_add_control_offset(
			frame,
			.Left_Foot,
			{0.0, lf_lift, lf_step},
			motion.rig_euler_deg_to_quat({-lf_air * 14.0 * move_w, 0.0, 0.0}),
			1.0,
		)
		motion.rig_add_control_offset(
			frame,
			.Right_Foot,
			{0.0, rf_lift, rf_step},
			motion.rig_euler_deg_to_quat({-rf_air * 14.0 * move_w, 0.0, 0.0}),
			1.0,
		)

		// Control_Frame toe pitch is in RADIANS (consumed by quaternion_angle_axis_f32 in pose_soa_solver).
		max_toe_rad := math.to_radians(f32(20.0))
		motion.rig_add_control_offset(frame, .Left_Toe, {max(c, f32(0.0)) * max_toe_rad * move_w, 0, 0}, {}, 1.0)
		motion.rig_add_control_offset(frame, .Right_Toe, {max(-c, f32(0.0)) * max_toe_rad * move_w, 0, 0}, {}, 1.0)

		// Counter-phase arm swing (+Z forward when opposite leg swings forward).
		arm_fwd := stride_len * 0.45 * move_w
		motion.rig_add_control_offset(
			frame,
			.Left_Hand,
			{0.0, math.abs(s) * 0.03 * move_w, c * arm_fwd},
			motion.rig_euler_deg_to_quat({-c * arm_swing_deg * move_w, 0.0, 0.0}),
			1.0,
		)
		motion.rig_add_control_offset(
			frame,
			.Right_Hand,
			{0.0, math.abs(s) * 0.03 * move_w, -c * arm_fwd},
			motion.rig_euler_deg_to_quat({c * arm_swing_deg * move_w, 0.0, 0.0}),
			1.0,
		)
	}
}
