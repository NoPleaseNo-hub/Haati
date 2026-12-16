package curve_editor

import "base:runtime"
import "core:math"
import engine "haati:engine"

curve_view_to_screen :: #force_inline proc(s: ^Curve_Editor_State, rmin, rmax: [2]f32, t, v: f32) -> [2]f32 {
	t_span := max(s.view_t_max - s.view_t_min, f32(1e-5))
	v_span := max(s.view_v_max - s.view_v_min, f32(1e-5))
	nx := (t - s.view_t_min) / t_span
	ny := (v - s.view_v_min) / v_span
	return {
		rmin.x + (rmax.x - rmin.x) * nx,
		rmax.y - (rmax.y - rmin.y) * ny,
	}
}

curve_screen_to_view :: #force_inline proc(s: ^Curve_Editor_State, rmin, rmax: [2]f32, px, py: f32) -> (t, v: f32) {
	w := max(rmax.x - rmin.x, f32(1.0))
	h := max(rmax.y - rmin.y, f32(1.0))
	nx := (px - rmin.x) / w
	ny := (rmax.y - py) / h
	return s.view_t_min + nx * (s.view_t_max - s.view_t_min),
	       s.view_v_min + ny * (s.view_v_max - s.view_v_min)
}

// Computes human-readable 1-2-5 adaptive grid intervals for time or value axes.
curve_nice_grid_step :: proc(span: f32, target_ticks: f32) -> f32 {
	raw := max(abs(span) / max(target_ticks, f32(1.0)), f32(1e-5))
	mag := math.pow(f32(10.0), math.floor(math.log10(raw)))
	norm := raw / mag
	mult: f32 = 1.0
	if norm >= 5.0 {
		mult = 10.0
	} else if norm >= 2.0 {
		mult = 5.0
	} else if norm >= 1.2 {
		mult = 2.0
	}
	return mag * mult
}

curve_key_is_selected :: #force_inline proc(k: engine.F_Curve_Key) -> bool {
	return (k.flags & CURVE_KEY_FLAG_SELECTED) != 0
}

curve_key_set_selected :: #force_inline proc(k: ^engine.F_Curve_Key, sel: bool) {
	if k == nil do return
	if sel {
		k.flags |= CURVE_KEY_FLAG_SELECTED
	} else {
		k.flags &= ~CURVE_KEY_FLAG_SELECTED
	}
}

curve_editor_clear_selection :: proc(tracks: []Curve_Track_View) {
	for tv in tracks {
		if tv.curve == nil do continue
		for &k in tv.curve.keys {
			k.flags &= ~CURVE_KEY_FLAG_SELECTED
		}
	}
}

curve_editor_select_all :: proc(tracks: []Curve_Track_View) -> int {
	count := 0
	for tv in tracks {
		if !tv.visible || tv.locked || tv.curve == nil do continue
		for &k in tv.curve.keys {
			k.flags |= CURVE_KEY_FLAG_SELECTED
			count += 1
		}
	}
	return count
}

curve_editor_selected_count :: proc(tracks: []Curve_Track_View) -> int {
	count := 0
	for tv in tracks {
		if !tv.visible || tv.curve == nil do continue
		for k in tv.curve.keys {
			if (k.flags & CURVE_KEY_FLAG_SELECTED) != 0 do count += 1
		}
	}
	return count
}

curve_editor_first_selected :: proc(tracks: []Curve_Track_View) -> (track_idx, key_idx: int, ok: bool) {
	for tv, ti in tracks {
		if !tv.visible || tv.curve == nil do continue
		for k, ki in tv.curve.keys {
			if (k.flags & CURVE_KEY_FLAG_SELECTED) != 0 {
				return ti, ki, true
			}
		}
	}
	return -1, -1, false
}

curve_editor_box_select :: proc(tracks: []Curve_Track_View, t0, t1, v0, v1: f32, additive: bool) -> int {
	lo_t := min(t0, t1)
	hi_t := max(t0, t1)
	lo_v := min(v0, v1)
	hi_v := max(v0, v1)

	if !additive {
		curve_editor_clear_selection(tracks)
	}
	count := 0
	for tv in tracks {
		if !tv.visible || tv.locked || tv.curve == nil do continue
		for &k in tv.curve.keys {
			if k.t >= lo_t && k.t <= hi_t && k.value >= lo_v && k.value <= hi_v {
				k.flags |= CURVE_KEY_FLAG_SELECTED
			}
			if (k.flags & CURVE_KEY_FLAG_SELECTED) != 0 {
				count += 1
			}
		}
	}
	return count
}

curve_editor_frame_bounds :: proc(s: ^Curve_Editor_State, tracks: []Curve_Track_View, selected_only: bool, pad: f32 = 0.14) {
	if s == nil do return
	min_t := max(f32)
	max_t := -max(f32)
	min_v := max(f32)
	max_v := -max(f32)
	found := false

	for tv in tracks {
		if !tv.visible || tv.curve == nil do continue
		for k in tv.curve.keys {
			if selected_only && !curve_key_is_selected(k) do continue
			min_t = min(min_t, k.t)
			max_t = max(max_t, k.t)
			min_v = min(min_v, k.value)
			max_v = max(max_v, k.value)
			found = true
		}
	}

	if !found {
		if selected_only {
			curve_editor_frame_bounds(s, tracks, false, pad)
			return
		}
		s.view_t_min = -0.1
		s.view_t_max = 1.2
		s.view_v_min = -1.2
		s.view_v_max = 1.2
		s.initialized = true
		return
	}

	t_span := max_t - min_t
	if t_span < 0.2 {
		c_t := 0.5 * (min_t + max_t)
		min_t = c_t - 0.5
		max_t = c_t + 0.5
		t_span = 1.0
	}
	v_span := max_v - min_v
	if v_span < 0.2 {
		c_v := 0.5 * (min_v + max_v)
		min_v = c_v - 0.5
		max_v = c_v + 0.5
		v_span = 1.0
	}

	p_t := t_span * clamp(pad, f32(0.05), f32(0.5))
	p_v := v_span * clamp(pad, f32(0.05), f32(0.5))
	s.view_t_min = min_t - p_t
	s.view_t_max = max_t + p_t
	s.view_v_min = min_v - p_v
	s.view_v_max = max_v + p_v
	s.initialized = true
}

curve_editor_frame_all :: proc(s: ^Curve_Editor_State, tracks: []Curve_Track_View, pad: f32 = 0.14) {
	curve_editor_frame_bounds(s, tracks, false, pad)
}

curve_editor_frame_selected :: proc(s: ^Curve_Editor_State, tracks: []Curve_Track_View, pad: f32 = 0.18) {
	curve_editor_frame_bounds(s, tracks, true, pad)
}

curve_editor_snap_time :: #force_inline proc(t, sample_rate: f32, snap: bool) -> f32 {
	if !snap || sample_rate <= 1e-4 do return t
	return math.round(t * sample_rate) / sample_rate
}

curve_editor_insert_key_at :: proc(
	c:           ^engine.F_Curve,
	t, v:        f32,
	interp:      engine.F_Curve_Interp = .Bezier,
	handle_mode: engine.F_Curve_Handle_Mode = .Auto_Clamped,
	select_new := true,
) -> int {
	if c == nil do return -1
	k := engine.F_Curve_Key{
		t           = t,
		value       = v,
		interp      = interp,
		handle_mode = handle_mode,
		flags       = CURVE_KEY_FLAG_SELECTED if select_new else 0,
	}
	return engine.fcurve_insert_key(c, k)
}

curve_editor_delete_selected :: proc(tracks: []Curve_Track_View) -> int {
	removed := 0
	for tv in tracks {
		if !tv.visible || tv.locked || tv.curve == nil do continue
		changed_track := false
		for i := len(tv.curve.keys) - 1; i >= 0; i -= 1 {
			if curve_key_is_selected(tv.curve.keys[i]) {
				ordered_remove(&tv.curve.keys, i)
				removed += 1
				changed_track = true
			}
		}
		if changed_track {
			engine.fcurve_recompute_handles(tv.curve.keys[:])
		}
	}
	return removed
}

// Captures baseline key slices per touched track so dragging past neighbor keys
// remains strictly reversible with zero cumulative floating-point drift.
curve_editor_capture_drag_snapshots :: proc(s: ^Curve_Editor_State, tracks: []Curve_Track_View) {
	if s == nil do return
	curve_editor_clear_drag_snapshots(s)
	alloc := s.allocator if s.allocator.procedure != nil else runtime.default_allocator()
	prev_alloc := context.allocator
	context.allocator = alloc
	defer context.allocator = prev_alloc

	for tv, ti in tracks {
		if !tv.visible || tv.locked || tv.curve == nil do continue
		has_sel := false
		for k in tv.curve.keys {
			if curve_key_is_selected(k) {
				has_sel = true
				break
			}
		}
		if !has_sel do continue
		copied := make([]engine.F_Curve_Key, len(tv.curve.keys), alloc)
		copy(copied, tv.curve.keys[:])
		append(&s.drag_track_bases, Curve_Track_Drag_Base{
			track_idx = ti,
			keys      = copied,
		})
	}
}

curve_editor_translate_selected :: proc(
	s:           ^Curve_Editor_State,
	tracks:      []Curve_Track_View,
	dt, dv:      f32,
	sample_rate: f32,
	snap_frames: bool,
	clamp_min_t: bool,
	min_t:       f32,
) -> bool {
	if s == nil || len(s.drag_track_bases) == 0 do return false
	any_changed := false
	for base in s.drag_track_bases {
		if base.track_idx < 0 || base.track_idx >= len(tracks) do continue
		c := tracks[base.track_idx].curve
		if c == nil do continue

		resize(&c.keys, len(base.keys))
		copy(c.keys[:], base.keys)

		for &k in c.keys {
			if !curve_key_is_selected(k) do continue
			nt := k.t + dt
			if snap_frames {
				nt = curve_editor_snap_time(nt, sample_rate, true)
			}
			if clamp_min_t {
				nt = max(nt, min_t)
			}
			k.t = nt
			k.value += dv
			any_changed = true
		}

		engine.fcurve_sort_keys(c.keys[:])
		for ki := 1; ki < len(c.keys); ki += 1 {
			if c.keys[ki].t <= c.keys[ki - 1].t + 1e-5 {
				c.keys[ki].t = c.keys[ki - 1].t + 1e-5
			}
		}
		engine.fcurve_recompute_handles(c.keys[:])
	}
	return any_changed
}

curve_editor_set_selected_interp :: proc(
	tracks:    []Curve_Track_View,
	interp:    engine.F_Curve_Interp,
	ease_type: u8 = 0,
) -> int {
	updated := 0
	for tv in tracks {
		if !tv.visible || tv.locked || tv.curve == nil do continue
		c := tv.curve
		n := len(c.keys)
		changed_track := false

		for i in 0 ..< n {
			k := &c.keys[i]
			if !curve_key_is_selected(k^) do continue

			old_interp := k.interp
			if old_interp != interp {
				if old_interp == .Hermite && interp == .Bezier {
					dt_in := max((k.t - c.keys[i - 1].t) / 3.0, f32(0.05)) if i > 0 else f32(0.1)
					dt_out := max((c.keys[i + 1].t - k.t) / 3.0, f32(0.05)) if i + 1 < n else f32(0.1)
					s_in := k.in_dt
					s_out := k.out_dt
					k.in_dt = -dt_in
					k.in_dv = s_in * (-dt_in)
					k.out_dt = dt_out
					k.out_dv = s_out * dt_out
					k.handle_mode = .Aligned if abs(s_in - s_out) < 1e-3 else .Free
				} else if old_interp == .Bezier && interp == .Hermite {
					s_in := (k.in_dv / k.in_dt) if abs(k.in_dt) > 1e-4 else f32(0.0)
					s_out := (k.out_dv / k.out_dt) if abs(k.out_dt) > 1e-4 else f32(0.0)
					k.in_dt = clamp(s_in, f32(-1e4), f32(1e4))
					k.in_dv = 0
					k.out_dt = clamp(s_out, f32(-1e4), f32(1e4))
					k.out_dv = 0
				}
			}

			k.interp = interp
			if interp == .Ease {
				k.ease_type = ease_type
			}
			updated += 1
			changed_track = true
		}

		if changed_track {
			engine.fcurve_recompute_handles(c.keys[:])
		}
	}
	return updated
}

curve_editor_set_selected_handle_mode :: proc(tracks: []Curve_Track_View, mode: engine.F_Curve_Handle_Mode) -> int {
	updated := 0
	for tv in tracks {
		if !tv.visible || tv.locked || tv.curve == nil do continue
		c := tv.curve
		changed_track := false
		for &k in c.keys {
			if !curve_key_is_selected(k) do continue
			if k.interp == .Bezier || k.interp == .Hermite {
				k.handle_mode = mode
				if k.interp == .Hermite && mode == .Aligned {
					avg := 0.5 * (k.in_dt + k.out_dt)
					k.in_dt = avg
					k.out_dt = avg
				}
				updated += 1
				changed_track = true
			}
		}
		if changed_track {
			engine.fcurve_recompute_handles(c.keys[:])
		}
	}
	return updated
}

curve_editor_set_extrap :: proc(tracks: []Curve_Track_View, pre, post: engine.F_Curve_Extrap) -> int {
	has_sel := curve_editor_selected_count(tracks) > 0
	updated := 0
	for tv in tracks {
		if !tv.visible || tv.locked || tv.curve == nil do continue
		apply := !has_sel
		if has_sel {
			for k in tv.curve.keys {
				if curve_key_is_selected(k) {
					apply = true
					break
				}
			}
		}
		if !apply do continue
		tv.curve.pre_extrap = pre
		tv.curve.post_extrap = post
		updated += 1
	}
	return updated
}

curve_key_handle_pos :: proc(c: ^engine.F_Curve, key_idx: int, side: Curve_Handle_Side) -> (ht, hv: f32, ok: bool) {
	if c == nil || key_idx < 0 || key_idx >= len(c.keys) || side == .None do return 0, 0, false
	keys := c.keys[:]
	n := len(keys)
	k := keys[key_idx]

	#partial switch k.interp {
	case .Bezier:
		if side == .In {
			dt := min(k.in_dt, f32(-1e-4))
			return k.t + dt, k.value + k.in_dv, true
		}
		dt := max(k.out_dt, f32(1e-4))
		return k.t + dt, k.value + k.out_dv, true
	case .Hermite:
		if side == .In {
			arm := max((k.t - keys[key_idx - 1].t) / 3.0, f32(0.08)) if key_idx > 0 else f32(0.1)
			return k.t - arm, k.value - k.in_dt * arm, true
		}
		arm := max((keys[key_idx + 1].t - k.t) / 3.0, f32(0.08)) if key_idx + 1 < n else f32(0.1)
		return k.t + arm, k.value + k.out_dt * arm, true
	}
	return 0, 0, false
}

curve_editor_drag_handle :: proc(c: ^engine.F_Curve, key_idx: int, side: Curve_Handle_Side, target_t, target_v: f32) -> bool {
	if c == nil || key_idx < 0 || key_idx >= len(c.keys) || side == .None do return false
	k := &c.keys[key_idx]
	n := len(c.keys)

	#partial switch k.interp {
	case .Bezier:
		if k.handle_mode == .Auto_Clamped || k.handle_mode == .Vector {
			k.handle_mode = .Aligned
		}
		if side == .In {
			dt := min(target_t - k.t, f32(-1e-4))
			dv := target_v - k.value
			k.in_dt = dt
			k.in_dv = dv
			if k.handle_mode == .Aligned {
				l_in := math.sqrt(dt * dt + dv * dv)
				l_out := math.sqrt(k.out_dt * k.out_dt + k.out_dv * k.out_dv)
				if l_out <= 1e-5 {
					l_out = max((c.keys[key_idx + 1].t - k.t) / 3.0, f32(0.1)) if key_idx + 1 < n else f32(0.1)
				}
				ux := -dt / max(l_in, f32(1e-6))
				uy := -dv / max(l_in, f32(1e-6))
				k.out_dt = max(ux * l_out, f32(1e-4))
				k.out_dv = uy * l_out
			}
			return true
		} else {
			dt := max(target_t - k.t, f32(1e-4))
			dv := target_v - k.value
			k.out_dt = dt
			k.out_dv = dv
			if k.handle_mode == .Aligned {
				l_out := math.sqrt(dt * dt + dv * dv)
				l_in := math.sqrt(k.in_dt * k.in_dt + k.in_dv * k.in_dv)
				if l_in <= 1e-5 {
					l_in = max((k.t - c.keys[key_idx - 1].t) / 3.0, f32(0.1)) if key_idx > 0 else f32(0.1)
				}
				ux := dt / max(l_out, f32(1e-6))
				uy := dv / max(l_out, f32(1e-6))
				k.in_dt = min(-ux * l_in, f32(-1e-4))
				k.in_dv = -uy * l_in
			}
			return true
		}
	case .Hermite:
		if k.handle_mode == .Auto_Clamped || k.handle_mode == .Vector {
			k.handle_mode = .Aligned
		}
		if side == .In {
			dt := min(target_t - k.t, f32(-1e-3))
			slope := clamp((target_v - k.value) / dt, f32(-1e4), f32(1e4))
			k.in_dt = slope
			if k.handle_mode == .Aligned {
				k.out_dt = slope
			}
			return true
		} else {
			dt := max(target_t - k.t, f32(1e-3))
			slope := clamp((target_v - k.value) / dt, f32(-1e4), f32(1e4))
			k.out_dt = slope
			if k.handle_mode == .Aligned {
				k.in_dt = slope
			}
			return true
		}
	}
	return false
}

curve_editor_simplify_tracks :: proc(tracks: []Curve_Track_View, sample_rate, tolerance: f32) -> int {
	has_sel := curve_editor_selected_count(tracks) > 0
	rate := sample_rate > 1e-3 ? sample_rate : f32(30.0)
	tol := max(tolerance, f32(1e-4))
	simplified := 0

	for tv in tracks {
		if !tv.visible || tv.locked || tv.curve == nil do continue
		c := tv.curve
		if len(c.keys) <= 2 do continue
		use_track := !has_sel
		if has_sel {
			for k in c.keys {
				if curve_key_is_selected(k) {
					use_track = true
					break
				}
			}
		}
		if !use_track do continue

		t0 := c.keys[0].t
		t1 := c.keys[len(c.keys) - 1].t
		dur := t1 - t0
		if dur <= 1e-5 do continue

		sample_count := clamp(int(math.ceil(dur * rate)) + 1, 3, 2048)
		st := make([]f32, sample_count, context.temp_allocator)
		sv := make([]f32, sample_count, context.temp_allocator)
		hint: u32 = 0
		for i in 0 ..< sample_count {
			frac := f32(i) / f32(sample_count - 1)
			t := math.lerp(t0, t1, frac)
			st[i] = t
			sv[i] = engine.fcurve_eval_slice(c.keys[:], t, c.pre_extrap, c.post_extrap, &hint)
		}

		dec := engine.fcurve_simplify_rdp(st, sv, tol, context.temp_allocator)
		if len(dec) > 0 && len(dec) < len(c.keys) {
			resize(&c.keys, len(dec))
			copy(c.keys[:], dec)
			simplified += 1
		}
	}
	return simplified
}
