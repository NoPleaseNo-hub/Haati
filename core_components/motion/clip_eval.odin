package motion

import "core:math"
import "haati:engine"

// Binds every bone/residual track of `clip` to a joint index in `skel` (-1 if unmatched).
// Prefers exact lowercase hash first, then normalized cross-rig bone hash fallback.
motion_bind_clip_to_skeleton :: proc(clip: ^Motion_Clip, skel: engine.Skeleton_Data, out_map: ^[dynamic]i16) {
	if out_map == nil do return
	if clip == nil || len(clip.tracks) == 0 {
		clear(out_map)
		return
	}
	n_tracks := len(clip.tracks)
	resize(out_map, n_tracks)
	j_count := min(len(skel.joint_name_hashes), len(skel.joint_norm_hashes))
	for tr, ti in clip.tracks {
		if tr.target_kind == .Control_Float || tr.target_kind == .User_Curve || j_count == 0 {
			out_map[ti] = -1
			continue
		}
		matched: i16 = -1
		if tr.target_hash != 0 {
			for ji in 0 ..< j_count {
				if skel.joint_name_hashes[ji] == tr.target_hash {
					matched = i16(ji)
					break
				}
			}
		}
		if matched < 0 && tr.norm_hash != 0 {
			for ji in 0 ..< j_count {
				if skel.joint_norm_hashes[ji] == tr.norm_hash {
					matched = i16(ji)
					break
				}
			}
		}
		out_map[ti] = matched
	}
}

motion_wrap_time :: proc(t, duration: f32, wrap: Motion_Wrap_Mode) -> (wrapped_t: f32, did_wrap: bool) {
	if math.is_nan(t) || math.is_inf(t, 0) || math.is_nan(duration) || math.is_inf(duration, 0) || duration <= 1e-6 do return 0, false
	switch wrap {
	case .Clamp:
		if t <= 0 do return 0, false
		if t >= duration do return duration, false
		return t, false
	case .Loop:
		if t >= 0 && t < duration do return t, false
		w := math.mod(t, duration)
		if w < 0 do w += duration
		return clamp(w, f32(0.0), duration), true
	case .Ping_Pong:
		period := 2.0 * duration
		did := t < 0 || t >= period
		w := math.mod(t, period)
		if w < 0 do w += period
		if w > duration do w = period - w
		return clamp(w, f32(0.0), duration), did
	}
	return clamp(t, f32(0.0), duration), false
}

// Advances a clip clock cleanly across Clamp / Loop / Ping_Pong with full NaN/Inf guards.
// Shared by `MotionPlayer` runtime and `Motion Studio` editor preview so Ping_Pong direction
// and boundary semantics stay 1:1 identical.
motion_advance_clip_clock :: proc(
	cur_t, eff_dt, duration: f32,
	wrap:                    Motion_Wrap_Mode,
	pp_dir:                  ^i8,
) -> (next_t: f32, did_wrap: bool, reverse: bool, hit_clamp_end: bool) {
	if math.is_nan(cur_t) || math.is_inf(cur_t, 0) ||
	   math.is_nan(eff_dt) || math.is_inf(eff_dt, 0) ||
	   math.is_nan(duration) || math.is_inf(duration, 0) {
		if pp_dir != nil && pp_dir^ == 0 do pp_dir^ = 1
		return 0, false, false, false
	}
	if eff_dt == 0 {
		return clamp(cur_t, f32(0.0), max(duration, f32(0.0))), false, false, false
	}
	dir: i8 = 1
	if pp_dir != nil && pp_dir^ < 0 do dir = -1
	reverse = (eff_dt * f32(dir)) < 0
	if duration <= 1e-6 {
		return max(cur_t + eff_dt, f32(0.0)), false, eff_dt < 0, false
	}
	switch wrap {
	case .Clamp:
		raw_t := cur_t + eff_dt
		if eff_dt >= 0 && raw_t >= duration {
			return duration, false, false, true
		}
		if eff_dt < 0 && raw_t <= 0 {
			return 0, false, true, true
		}
		return clamp(raw_t, f32(0.0), duration), false, eff_dt < 0, false
	case .Loop:
		nt, wrapped := motion_wrap_time(cur_t + eff_dt, duration, .Loop)
		return nt, wrapped, eff_dt < 0, false
	case .Ping_Pong:
		period := 2.0 * duration
		unfolded := (dir >= 0 ? cur_t : period - cur_t) + eff_dt
		u := math.mod(unfolded, period)
		if u < 0 do u += period
		new_dir: i8 = u <= duration ? 1 : -1
		if pp_dir != nil do pp_dir^ = new_dir
		bounced := new_dir != dir || unfolded < 0 || unfolded >= period
		next_val := u if u <= duration else (period - u)
		return clamp(next_val, f32(0.0), duration), bounced, reverse, false
	}
	return clamp(cur_t + eff_dt, f32(0.0), duration), false, eff_dt < 0, false
}

// Worker-safe zero-allocation F_Curve track evaluator.
// Caller is responsible for seeding `pose` (e.g. `pose_soa_reset_to_rest`) and
// `out_frame` (`control_frame_default`) before sampling partial clips.
motion_clip_sample :: proc(
	clip:              ^Motion_Clip,
	binding:           []i16,
	t:                 f32,
	hints:             []u32,
	pose:              ^Pose_SOA,
	out_residual_rot:  [][4]f32 = nil,
	out_residual_mask: []u8 = nil,
	out_frame:         ^Control_Frame = nil,
) {
	if clip == nil || math.is_nan(t) || math.is_inf(t, 0) do return
	if out_residual_mask != nil {
		for &m in out_residual_mask do m = 0
	}

	n_tracks := len(clip.tracks)
	for ti in 0 ..< n_tracks {
		tr := clip.tracks[ti]
		if tr.key_count == 0 do continue
		hint_ptr: ^u32 = &hints[ti] if ti < len(hints) else nil
		k_slice := clip.keys[int(tr.first_key):int(tr.first_key) + int(tr.key_count)]
		val := engine.fcurve_eval_slice(k_slice, t, tr.pre_extrap, tr.post_extrap, hint_ptr)
		if math.is_nan(val) || math.is_inf(val, 0) do continue

		switch tr.target_kind {
		case .Control_Float:
			if out_frame != nil && int(tr.channel_id) < CONTROL_CHANNEL_COUNT {
				control_frame_set_channel(out_frame, Control_Channel_ID(tr.channel_id), val)
			}
		case .Bone_Pos_X ..= .Bone_Scale_Z:
			if pose == nil || ti >= len(binding) do continue
			ji := int(binding[ti])
			if ji < 0 || ji >= pose.joint_count do continue
			#partial switch tr.target_kind {
			case .Bone_Pos_X:   pose.pos[ji].x = val
			case .Bone_Pos_Y:   pose.pos[ji].y = val
			case .Bone_Pos_Z:   pose.pos[ji].z = val
			case .Bone_Rot_X:   pose.rot[ji].x = val
			case .Bone_Rot_Y:   pose.rot[ji].y = val
			case .Bone_Rot_Z:   pose.rot[ji].z = val
			case .Bone_Rot_W:   pose.rot[ji].w = val
			case .Bone_Scale_X: pose.scale[ji].x = val
			case .Bone_Scale_Y: pose.scale[ji].y = val
			case .Bone_Scale_Z: pose.scale[ji].z = val
			}
		case .Residual_Rot_X ..= .Residual_Rot_W:
			if out_residual_rot == nil || out_residual_mask == nil || ti >= len(binding) do continue
			ji := int(binding[ti])
			if ji < 0 || ji >= len(out_residual_rot) || ji >= len(out_residual_mask) do continue
			if out_residual_mask[ji] == 0 {
				out_residual_rot[ji] = engine.QUAT_IDENTITY
				out_residual_mask[ji] = 1
			}
			#partial switch tr.target_kind {
			case .Residual_Rot_X: out_residual_rot[ji].x = val
			case .Residual_Rot_Y: out_residual_rot[ji].y = val
			case .Residual_Rot_Z: out_residual_rot[ji].z = val
			case .Residual_Rot_W: out_residual_rot[ji].w = val
			}
		case .User_Curve:
			// Evaluated by caller querying custom curve tracks.
		}
	}

	if pose != nil {
		for ji in 0 ..< pose.joint_count {
			pose.rot[ji] = quat_normalize_xyzw(pose.rot[ji])
		}
	}
	if out_residual_rot != nil && out_residual_mask != nil {
		n_res := min(len(out_residual_rot), len(out_residual_mask))
		for ji in 0 ..< n_res {
			if out_residual_mask[ji] != 0 {
				out_residual_rot[ji] = quat_normalize_xyzw(out_residual_rot[ji])
			}
		}
	}
	if out_frame != nil {
		control_frame_normalize_quats(out_frame)
	}
}

// Appends events whose timestamps were crossed during a step [prev_t -> curr_t].
motion_clip_collect_events :: proc(
	clip:       ^Motion_Clip,
	prev_t:     f32,
	curr_t:     f32,
	did_wrap:   bool,
	out_events: ^[dynamic]Motion_Event_Desc,
	reverse:    bool = false,
) {
	if out_events == nil do return
	clear(out_events)
	if clip == nil || len(clip.events) == 0 do return
	for ev in clip.events {
		if !did_wrap {
			if !reverse && curr_t >= prev_t {
				if ev.time > prev_t && ev.time <= curr_t {
					append(out_events, ev)
				}
			} else if reverse || curr_t < prev_t {
				if ev.time >= curr_t && ev.time < prev_t {
					append(out_events, ev)
				}
			}
		} else {
			if clip.wrap == .Loop {
				if reverse {
					if (ev.time >= 0 && ev.time < prev_t) || (ev.time >= curr_t && ev.time <= clip.duration) {
						append(out_events, ev)
					}
				} else {
					if (ev.time > prev_t && ev.time <= clip.duration) || (ev.time >= 0 && ev.time <= curr_t) {
						append(out_events, ev)
					}
				}
			} else if clip.wrap == .Ping_Pong {
				if reverse {
					if (ev.time >= 0 && ev.time < prev_t) || (ev.time > 0 && ev.time <= curr_t) {
						append(out_events, ev)
					}
				} else {
					if (ev.time > prev_t && ev.time <= clip.duration) || (ev.time >= curr_t && ev.time < clip.duration) {
						append(out_events, ev)
					}
				}
			} else if ev.time >= min(prev_t, curr_t) && ev.time <= max(prev_t, curr_t) {
				append(out_events, ev)
			}
		}
	}
}
