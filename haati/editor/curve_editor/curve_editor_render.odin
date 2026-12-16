package curve_editor

import "core:fmt"
import "core:math"
import "core:math/ease"
import im "haati:external/odin-imgui"
import engine "haati:engine"
import thm "haati:editor/theme"
import widgets "haati:editor/widgets"

// Compact sparkline plot for property inspector fields and track badges.
curve_plot_mini :: proc(c: ^engine.F_Curve, p0, p1: im.Vec2, color: im.Vec4) {
	dl := im.GetWindowDrawList()
	p := thm.palette()
	im.DrawList_AddRectFilled(dl, p0, p1, im.GetColorU32ImVec4(p.bg_recessed), 3.0)
	im.DrawList_AddRect(dl, p0, p1, im.GetColorU32ImVec4(p.border_subtle), 3.0, 1.0)
	if c == nil || len(c.keys) == 0 {
		mid_y := 0.5 * (p0.y + p1.y)
		im.DrawList_AddLine(dl, {p0.x + 2, mid_y}, {p1.x - 2, mid_y}, im.GetColorU32ImVec4({color.x, color.y, color.z, 0.45}), 1.0)
		return
	}

	t0 := c.keys[0].t
	t1 := c.keys[len(c.keys) - 1].t
	if t1 - t0 < 1e-4 {
		t1 = t0 + 1.0
	}
	lo := c.keys[0].value
	hi := c.keys[0].value
	STEPS :: 36
	vals: [STEPS + 1]f32
	hint: u32 = 0
	for i in 0 ..= STEPS {
		t := math.lerp(t0, t1, f32(i) / f32(STEPS))
		v := engine.fcurve_eval_slice(c.keys[:], t, c.pre_extrap, c.post_extrap, &hint)
		vals[i] = v
		lo = min(lo, v)
		hi = max(hi, v)
	}
	pad := max((hi - lo) * 0.12, f32(0.05))
	lo -= pad
	hi += pad
	v_span := max(hi - lo, f32(1e-4))
	col_u32 := im.GetColorU32ImVec4(color)

	prev: im.Vec2
	for i in 0 ..= STEPS {
		frac := f32(i) / f32(STEPS)
		pt := im.Vec2{
			p0.x + 2.0 + (p1.x - p0.x - 4.0) * frac,
			p1.y - 2.0 - (p1.y - p0.y - 4.0) * clamp((vals[i] - lo) / v_span, f32(0.0), f32(1.0)),
		}
		if i > 0 {
			im.DrawList_AddLine(dl, prev, pt, col_u32, 1.5)
		}
		prev = pt
	}
}

@(private = "file")
_interp_label :: proc(interp: engine.F_Curve_Interp) -> cstring {
	switch interp {
	case .Constant: return "Constant"
	case .Linear:   return "Linear"
	case .Bezier:   return "Bezier"
	case .Hermite:  return "Hermite"
	case .Ease:     return "Ease"
	}
	return "Bezier"
}

@(private = "file")
_extrap_label :: proc(ex: engine.F_Curve_Extrap) -> cstring {
	switch ex {
	case .Hold:      return "Hold"
	case .Loop:      return "Loop"
	case .Ping_Pong: return "Ping-Pong"
	case .Linear:    return "Linear"
	}
	return "Hold"
}

@(private = "file")
_first_unlocked_visible_track :: proc(tracks: []Curve_Track_View, preferred: int) -> int {
	if preferred >= 0 && preferred < len(tracks) {
		tv := tracks[preferred]
		if tv.visible && !tv.locked && tv.curve != nil do return preferred
	}
	for tv, ti in tracks {
		if tv.visible && !tv.locked && tv.curve != nil do return ti
	}
	return -1
}

@(private = "file")
_draw_diamond :: proc(dl: ^im.DrawList, c: im.Vec2, r: f32, fill_col, rim_col: u32) {
	p0 := im.Vec2{c.x, c.y - r}
	p1 := im.Vec2{c.x + r, c.y}
	p2 := im.Vec2{c.x, c.y + r}
	p3 := im.Vec2{c.x - r, c.y}
	im.DrawList_AddQuadFilled(dl, p0, p1, p2, p3, fill_col)
	im.DrawList_AddQuad(dl, p0, p1, p2, p3, rim_col, 1.2)
}

@(private = "file")
_notify_before_edit :: #force_inline proc(cfg: Curve_Editor_Config, res: ^Curve_Editor_Result) {
	if !res.edit_started {
		res.edit_started = true
		if cfg.on_before_edit != nil {
			cfg.on_before_edit(cfg.on_before_edit_ud)
		}
	}
}

@(private = "file")
_toolbar_same_line_or_wrap :: proc(need_w: f32) {
	im.SameLine()
	if im.GetContentRegionAvail().x < need_w {
		im.NewLine()
	}
}

curve_editor_copy_selected :: proc(state: ^Curve_Editor_State, tracks: []Curve_Track_View) -> int {
	if state == nil do return 0
	clear(&state.clipboard)
	min_t := max(f32)
	for tv in tracks {
		if !tv.visible || tv.curve == nil do continue
		for k in tv.curve.keys {
			if curve_key_is_selected(k) && k.t < min_t do min_t = k.t
		}
	}
	if min_t == max(f32) do return 0
	for tv, ti in tracks {
		if !tv.visible || tv.curve == nil do continue
		for k in tv.curve.keys {
			if !curve_key_is_selected(k) do continue
			kk := k
			curve_key_set_selected(&kk, true)
			append(&state.clipboard, Curve_Clipboard_Key{
				track_idx = ti,
				dt_offset = k.t - min_t,
				key       = kk,
			})
		}
	}
	return len(state.clipboard)
}

curve_editor_paste_at_time :: proc(
	state:       ^Curve_Editor_State,
	tracks:      []Curve_Track_View,
	anchor_t:    f32,
	sample_rate: f32,
	clamp_min_t: bool,
	min_t:       f32,
) -> int {
	if state == nil || len(state.clipboard) == 0 do return 0
	curve_editor_clear_selection(tracks)
	pasted := 0
	for ck in state.clipboard {
		if ck.track_idx < 0 || ck.track_idx >= len(tracks) do continue
		tv := tracks[ck.track_idx]
		if tv.locked || tv.curve == nil do continue
		t_dst := anchor_t + ck.dt_offset
		if state.snap_to_frames do t_dst = curve_editor_snap_time(t_dst, sample_rate, true)
		if clamp_min_t do t_dst = max(t_dst, min_t)
		idx := curve_editor_insert_key_at(tv.curve, t_dst, ck.key.value, ck.key.interp, ck.key.handle_mode, true)
		if idx >= 0 && idx < len(tv.curve.keys) {
			tv.curve.keys[idx].in_dt = ck.key.in_dt
			tv.curve.keys[idx].in_dv = ck.key.in_dv
			tv.curve.keys[idx].out_dt = ck.key.out_dt
			tv.curve.keys[idx].out_dv = ck.key.out_dv
			tv.curve.keys[idx].ease_type = ck.key.ease_type
			engine.fcurve_recompute_handles(tv.curve.keys[:])
			pasted += 1
		}
	}
	return pasted
}

curve_editor_draw :: proc(
	id:     cstring,
	state:  ^Curve_Editor_State,
	tracks: []Curve_Track_View,
	cfg     := DEFAULT_CURVE_EDITOR_CONFIG,
	events: []Curve_Event_Marker = nil,
) -> (res: Curve_Editor_Result) {
	if state == nil do return
	im.PushID(id)
	defer im.PopID()

	if !state.initialized {
		curve_editor_frame_all(state, tracks)
		state.snap_to_frames = cfg.snap_to_frames
		state.show_frames = cfg.show_time_as_frames
	}

	p := thm.palette()
	sample_rate := cfg.sample_rate > 1e-3 ? cfg.sample_rate : f32(30.0)
	sel_count := curve_editor_selected_count(tracks)
	sel_ti, sel_ki, has_sel := curve_editor_first_selected(tracks)

	// 1. Compact Toolbar
	if cfg.show_toolbar {
		cur_interp := engine.F_Curve_Interp.Bezier
		cur_handle := engine.F_Curve_Handle_Mode.Auto_Clamped
		cur_ease: u8 = 0
		cur_pre := engine.F_Curve_Extrap.Hold
		cur_post := engine.F_Curve_Extrap.Hold
		if has_sel && tracks[sel_ti].curve != nil {
			sk := tracks[sel_ti].curve.keys[sel_ki]
			cur_interp = sk.interp
			cur_handle = sk.handle_mode
			cur_ease = sk.ease_type
			cur_pre = tracks[sel_ti].curve.pre_extrap
			cur_post = tracks[sel_ti].curve.post_extrap
		} else if first_ti := _first_unlocked_visible_track(tracks, state.active_track); first_ti >= 0 {
			cur_pre = tracks[first_ti].curve.pre_extrap
			cur_post = tracks[first_ti].curve.post_extrap
		}

		im.PushStyleVarImVec2(.ItemSpacing, {4, 4})
		im.BeginDisabled(cfg.read_only || sel_count == 0)
		im.SetNextItemWidth(82)
		if im.BeginCombo("##interp", _interp_label(cur_interp)) {
			for mode in engine.F_Curve_Interp {
				is_cur := mode == cur_interp
				if im.Selectable(_interp_label(mode), is_cur) && !is_cur {
					_notify_before_edit(cfg, &res)
					if curve_editor_set_selected_interp(tracks, mode, cur_ease) > 0 {
						res.changed = true
						res.edit_finished = true
					}
				}
				if is_cur do im.SetItemDefaultFocus()
			}
			im.EndCombo()
		}
		if cur_interp == .Ease {
			_toolbar_same_line_or_wrap(110)
			im.SetNextItemWidth(105)
			ease_ord := clamp(int(cur_ease), 0, int(max(ease.Ease)))
			if im.BeginCombo("##ease", fmt.ctprint(ease.Ease(ease_ord))) {
				for e_idx in 0 ..= int(max(ease.Ease)) {
					e_name := fmt.ctprint(ease.Ease(e_idx))
					is_cur := e_idx == ease_ord
					if im.Selectable(e_name, is_cur) && !is_cur {
						_notify_before_edit(cfg, &res)
						if curve_editor_set_selected_interp(tracks, .Ease, u8(e_idx)) > 0 {
							res.changed = true
							res.edit_finished = true
						}
					}
					if is_cur do im.SetItemDefaultFocus()
				}
				im.EndCombo()
			}
		}

		_toolbar_same_line_or_wrap(175)
		_handle_btn :: proc(lbl: cstring, mode, cur: engine.F_Curve_Handle_Mode, tracks: []Curve_Track_View, cfg: Curve_Editor_Config, r: ^Curve_Editor_Result) {
			if widgets.small_toggle_button(lbl, mode == cur) && mode != cur {
				_notify_before_edit(cfg, r)
				if curve_editor_set_selected_handle_mode(tracks, mode) > 0 {
					r.changed = true
					r.edit_finished = true
				}
			}
		}
		_handle_btn("Auto", .Auto_Clamped, cur_handle, tracks, cfg, &res)
		im.SameLine()
		_handle_btn("Align", .Aligned, cur_handle, tracks, cfg, &res)
		im.SameLine()
		_handle_btn("Vec", .Vector, cur_handle, tracks, cfg, &res)
		im.SameLine()
		_handle_btn("Free", .Free, cur_handle, tracks, cfg, &res)
		im.EndDisabled()

		_toolbar_same_line_or_wrap(145)
		im.BeginDisabled(cfg.read_only)
		im.SetNextItemWidth(68)
		if im.BeginCombo("##pre_ex", _extrap_label(cur_pre)) {
			for ex in engine.F_Curve_Extrap {
				if im.Selectable(_extrap_label(ex), ex == cur_pre) && ex != cur_pre {
					_notify_before_edit(cfg, &res)
					if curve_editor_set_extrap(tracks, ex, cur_post) > 0 {
						res.changed = true
						res.edit_finished = true
					}
				}
			}
			im.EndCombo()
		}
		widgets.tooltip("Pre-Extrapolation (before first key)")
		im.SameLine()
		im.SetNextItemWidth(68)
		if im.BeginCombo("##post_ex", _extrap_label(cur_post)) {
			for ex in engine.F_Curve_Extrap {
				if im.Selectable(_extrap_label(ex), ex == cur_post) && ex != cur_post {
					_notify_before_edit(cfg, &res)
					if curve_editor_set_extrap(tracks, cur_pre, ex) > 0 {
						res.changed = true
						res.edit_finished = true
					}
				}
			}
			im.EndCombo()
		}
		widgets.tooltip("Post-Extrapolation (after last key)")
		im.EndDisabled()

		_toolbar_same_line_or_wrap(290)
		if widgets.small_toggle_button("Snap", state.snap_to_frames) {
			state.snap_to_frames = !state.snap_to_frames
		}
		im.SameLine()
		if widgets.small_toggle_button("Handles", state.show_handles) {
			state.show_handles = !state.show_handles
		}
		im.SameLine()
		if widgets.small_toggle_button("Frames", state.show_frames) {
			state.show_frames = !state.show_frames
		}
		im.SameLine()
		if im.SmallButton("Frame All") {
			curve_editor_frame_all(state, tracks)
		}
		im.SameLine()
		if im.SmallButton("Frame Sel") {
			curve_editor_frame_selected(state, tracks)
		}

		// Selected key numeric readout (capture pre-edit undo strictly BEFORE applying DragFloat mutation)
		if has_sel && !cfg.read_only && tracks[sel_ti].curve != nil && !tracks[sel_ti].locked {
			c := tracks[sel_ti].curve
			k := &c.keys[sel_ki]
			_toolbar_same_line_or_wrap(185)
			widgets.text_disabled("t:")
			im.SameLine()
			im.SetNextItemWidth(64)
			kt := k.t
			t_mod := im.DragFloat("##key_t", &kt, 0.005, cfg.clamp_min_t ? cfg.min_t : -1e5, 1e5, "%.3f")
			if im.IsItemActivated() do _notify_before_edit(cfg, &res)
			if t_mod {
				// Snap BEFORE clamping against min_t and neighbors so monotonicity can never break.
				if state.snap_to_frames {
					kt = curve_editor_snap_time(kt, sample_rate, true)
				}
				if cfg.clamp_min_t do kt = max(kt, cfg.min_t)
				if sel_ki > 0 do kt = max(kt, c.keys[sel_ki - 1].t + 1e-4)
				if sel_ki + 1 < len(c.keys) do kt = min(kt, c.keys[sel_ki + 1].t - 1e-4)
				k.t = kt
				engine.fcurve_recompute_handles(c.keys[:])
				res.changed = true
			}
			if im.IsItemDeactivatedAfterEdit() do res.edit_finished = true

			im.SameLine()
			widgets.text_disabled("v:")
			im.SameLine()
			im.SetNextItemWidth(68)
			kv := k.value
			v_mod := im.DragFloat("##key_v", &kv, 0.005, 0, 0, "%.3f")
			if im.IsItemActivated() do _notify_before_edit(cfg, &res)
			if v_mod {
				k.value = kv
				engine.fcurve_recompute_handles(c.keys[:])
				res.changed = true
			}
			if im.IsItemDeactivatedAfterEdit() do res.edit_finished = true
		}
		im.PopStyleVar()
	}

	avail := im.GetContentRegionAvail()
	total_h := cfg.height > 10 ? cfg.height : max(avail.y, f32(180.0))
	ruler_h := f32(22.0) if cfg.show_ruler else f32(0.0)
	canvas_w := max(avail.x, f32(120.0))
	canvas_h := max(total_h - ruler_h - 4.0, f32(80.0))

	dl := im.GetWindowDrawList()
	mouse := im.GetMousePos()
	io := im.GetIO()

	// 2. Time Ruler + Event Markers + Playhead Scrubbing
	ruler_min := im.GetCursorScreenPos()
	ruler_max := im.Vec2{ruler_min.x + canvas_w, ruler_min.y + ruler_h}
	if cfg.show_ruler {
		im.InvisibleButton("##curve_ruler", {canvas_w, ruler_h})
		ruler_hovered := im.IsItemHovered()
		if im.IsItemActivated() {
			state.drag_mode = .Scrub_Playhead
		}
		if state.drag_mode == .Scrub_Playhead {
			if im.IsMouseDown(.Left) {
				t_raw, _ := curve_screen_to_view(state, {ruler_min.x, ruler_min.y}, {ruler_max.x, ruler_max.y}, mouse.x, mouse.y)
				if state.snap_to_frames do t_raw = curve_editor_snap_time(t_raw, sample_rate, true)
				if cfg.clamp_min_t do t_raw = max(t_raw, cfg.min_t)
				state.playhead_time = t_raw
				res.playhead_scrubbed = true
				res.playhead_time = t_raw
			} else {
				state.drag_mode = .None
			}
		}

		im.DrawList_AddRectFilled(dl, ruler_min, ruler_max, im.GetColorU32ImVec4(p.bg_canvas), 0.0)
		im.DrawList_AddLine(dl, {ruler_min.x, ruler_max.y}, {ruler_max.x, ruler_max.y}, im.GetColorU32ImVec4(p.border_subtle), 1.0)

		t_step := curve_nice_grid_step(state.view_t_max - state.view_t_min, max(canvas_w / 90.0, f32(3.0)))
		t_start := math.floor(state.view_t_min / t_step) * t_step
		im.DrawList_PushClipRect(dl, ruler_min, ruler_max, true)
		tick_idx := 0
		for t_val := t_start; t_val <= state.view_t_max + t_step * 0.5 && tick_idx < 128; t_val += t_step {
			tick_idx += 1
			sp := curve_view_to_screen(state, {ruler_min.x, ruler_min.y}, {ruler_max.x, ruler_max.y}, t_val, 0)
			im.DrawList_AddLine(dl, {sp.x, ruler_max.y - 6}, {sp.x, ruler_max.y}, im.GetColorU32ImVec4(p.text_muted), 1.0)
			lbl := fmt.ctprintf("f%d", int(math.round(t_val * sample_rate))) if state.show_frames else fmt.ctprintf("%.2fs", t_val)
			im.DrawList_AddText(dl, {sp.x + 3, ruler_min.y + 3}, im.GetColorU32ImVec4(p.text_secondary), lbl)
		}

		// Event markers in ruler
		for ev in events {
			esp := curve_view_to_screen(state, {ruler_min.x, ruler_min.y}, {ruler_max.x, ruler_max.y}, ev.time, 0)
			cy := ruler_max.y - 6.0
			col_u32 := im.GetColorU32ImVec4(ev.color)
			_draw_diamond(dl, {esp.x, cy}, 4.5, col_u32, im.GetColorU32ImVec4(p.text_primary))
			if ruler_hovered && abs(mouse.x - esp.x) <= 7.0 {
				widgets.tooltip(fmt.ctprintf("%s @ %.3fs", ev.label, ev.time))
			}
		}

		if cfg.show_playhead {
			psp := curve_view_to_screen(state, {ruler_min.x, ruler_min.y}, {ruler_max.x, ruler_max.y}, state.playhead_time, 0)
			ph_col := im.GetColorU32ImVec4(p.accent)
			im.DrawList_AddTriangleFilled(dl, {psp.x - 5, ruler_min.y + 2}, {psp.x + 5, ruler_min.y + 2}, {psp.x, ruler_max.y}, ph_col)
		}
		im.DrawList_PopClipRect(dl)
	}

	// 3. Main Interactive Plot Canvas
	p0 := im.GetCursorScreenPos()
	p1 := im.Vec2{p0.x + canvas_w, p0.y + canvas_h}
	rmin := [2]f32{p0.x, p0.y}
	rmax := [2]f32{p1.x, p1.y}

	im.InvisibleButton("##curve_plot", {canvas_w, canvas_h})
	canvas_hovered := im.IsItemHovered()
	win_focused := im.IsWindowFocused(im.FocusedFlags_RootAndChildWindows)
	canvas_focused := win_focused && (im.IsItemFocused() || canvas_hovered)

	im.DrawList_AddRectFilled(dl, p0, p1, im.GetColorU32ImVec4(p.bg_recessed), 3.0)
	im.DrawList_AddRect(dl, p0, p1, im.GetColorU32ImVec4(p.border_subtle), 3.0, 1.0)
	im.DrawList_PushClipRect(dl, p0, p1, true)

	// Adaptive background grid & axes
	t_span := max(state.view_t_max - state.view_t_min, f32(1e-5))
	v_span := max(state.view_v_max - state.view_v_min, f32(1e-5))
	grid_t_step := curve_nice_grid_step(t_span, max(canvas_w / 90.0, f32(3.0)))
	grid_v_step := curve_nice_grid_step(v_span, max(canvas_h / 45.0, f32(3.0)))
	grid_col := im.GetColorU32ImVec4({p.border_subtle.x, p.border_subtle.y, p.border_subtle.z, 0.35})
	axis_col := im.GetColorU32ImVec4({p.text_muted.x, p.text_muted.y, p.text_muted.z, 0.55})

	gx := 0
	for gt := math.floor(state.view_t_min / grid_t_step) * grid_t_step; gt <= state.view_t_max + grid_t_step * 0.5 && gx < 128; gt += grid_t_step {
		gx += 1
		sp := curve_view_to_screen(state, rmin, rmax, gt, 0)
		is_zero := abs(gt) <= grid_t_step * 0.01
		im.DrawList_AddLine(dl, {sp.x, p0.y}, {sp.x, p1.y}, axis_col if is_zero else grid_col, 1.4 if is_zero else 1.0)
	}
	gy := 0
	for gv := math.floor(state.view_v_min / grid_v_step) * grid_v_step; gv <= state.view_v_max + grid_v_step * 0.5 && gy < 128; gv += grid_v_step {
		gy += 1
		sp := curve_view_to_screen(state, rmin, rmax, 0, gv)
		is_zero := abs(gv) <= grid_v_step * 0.01
		im.DrawList_AddLine(dl, {p0.x, sp.y}, {p1.x, sp.y}, axis_col if is_zero else grid_col, 1.4 if is_zero else 1.0)
		im.DrawList_AddText(dl, {p0.x + 4, sp.y - 13}, im.GetColorU32ImVec4(p.text_muted), fmt.ctprintf("%.2f", gv))
	}

	// Zoom centered on mouse wheel
	if canvas_hovered && abs(io.MouseWheel) > 1e-4 {
		mt, mv := curve_screen_to_view(state, rmin, rmax, mouse.x, mouse.y)
		factor := math.pow(f32(0.86), io.MouseWheel)
		zoom_x := !io.KeyShift
		zoom_y := !io.KeyCtrl
		if zoom_x {
			new_t_span := clamp(t_span * factor, f32(0.02), f32(1000.0))
			fx := (mt - state.view_t_min) / t_span
			state.view_t_min = mt - fx * new_t_span
			state.view_t_max = state.view_t_min + new_t_span
		}
		if zoom_y {
			new_v_span := clamp(v_span * factor, f32(0.01), f32(10000.0))
			fy := (mv - state.view_v_min) / v_span
			state.view_v_min = mv - fy * new_v_span
			state.view_v_max = state.view_v_min + new_v_span
		}
	}

	// Hit-test existing Bezier/Hermite handles first (selected or hovered keys)
	hit_handle_ti := -1
	hit_handle_ki := -1
	hit_handle_side := Curve_Handle_Side.None
	best_h_d2 := f32(9.0 * 9.0)

	if state.show_handles && !cfg.read_only {
		for tv, ti in tracks {
			if !tv.visible || tv.locked || tv.curve == nil do continue
			for k, ki in tv.curve.keys {
				show_k_h := curve_key_is_selected(k) || (state.hovered_track == ti && state.hovered_key == ki)
				if !show_k_h do continue
				for side in ([2]Curve_Handle_Side{.In, .Out}) {
					ht, hv, h_ok := curve_key_handle_pos(tv.curve, ki, side)
					if !h_ok do continue
					hsp := curve_view_to_screen(state, rmin, rmax, ht, hv)
					dx := mouse.x - hsp.x
					dy := mouse.y - hsp.y
					d2 := dx * dx + dy * dy
					if d2 < best_h_d2 {
						best_h_d2 = d2
						hit_handle_ti = ti
						hit_handle_ki = ki
						hit_handle_side = side
					}
				}
			}
		}
	}

	// Hit-test keyframe markers
	hit_key_ti := -1
	hit_key_ki := -1
	best_k_d2 := f32(8.5 * 8.5)
	for tv, ti in tracks {
		if !tv.visible || tv.curve == nil do continue
		for k, ki in tv.curve.keys {
			ksp := curve_view_to_screen(state, rmin, rmax, k.t, k.value)
			dx := mouse.x - ksp.x
			dy := mouse.y - ksp.y
			d2 := dx * dx + dy * dy
			if d2 < best_k_d2 {
				best_k_d2 = d2
				hit_key_ti = ti
				hit_key_ki = ki
			}
		}
	}
	state.hovered_track = hit_key_ti
	state.hovered_key = hit_key_ki

	// Mouse down transitions
	if canvas_hovered {
		if im.IsMouseClicked(.Middle) || (im.IsMouseClicked(.Left) && io.KeyAlt) {
			state.drag_mode = .Pan
			state.drag_start_mouse = {mouse.x, mouse.y}
			state.drag_start_view = {state.view_t_min, state.view_t_max, state.view_v_min, state.view_v_max}
		} else if im.IsMouseClicked(.Left) {
			if hit_handle_ti >= 0 && !cfg.read_only {
				state.drag_mode = .Drag_Handle
				state.drag_moved = false
				state.drag_start_mouse = {mouse.x, mouse.y}
				state.active_track = hit_handle_ti
				state.active_key = hit_handle_ki
				state.active_handle = hit_handle_side
			} else if hit_key_ti >= 0 {
				tv := tracks[hit_key_ti]
				k := &tv.curve.keys[hit_key_ki]
				if io.KeyShift {
					curve_key_set_selected(k, !curve_key_is_selected(k^))
				} else if !curve_key_is_selected(k^) {
					curve_editor_clear_selection(tracks)
					curve_key_set_selected(k, true)
				}
				state.active_track = hit_key_ti
				state.active_key = hit_key_ki
				if !cfg.read_only && !tv.locked {
					state.drag_mode = .Move_Keys
					state.drag_moved = false
					state.drag_start_mouse = {mouse.x, mouse.y}
					state.drag_start_t, state.drag_start_v = curve_screen_to_view(state, rmin, rmax, mouse.x, mouse.y)
					curve_editor_capture_drag_snapshots(state, tracks)
				}
			} else if cfg.allow_add_delete && !cfg.read_only && im.IsMouseDoubleClicked(.Left) {
				target_ti := _first_unlocked_visible_track(tracks, state.active_track)
				if target_ti >= 0 {
					mt, mv := curve_screen_to_view(state, rmin, rmax, mouse.x, mouse.y)
					if state.snap_to_frames do mt = curve_editor_snap_time(mt, sample_rate, true)
					if cfg.clamp_min_t do mt = max(mt, cfg.min_t)
					curve_editor_clear_selection(tracks)
					_notify_before_edit(cfg, &res)
					new_idx := curve_editor_insert_key_at(tracks[target_ti].curve, mt, mv, .Bezier, .Auto_Clamped, true)
					state.active_track = target_ti
					state.active_key = new_idx
					res.changed = true
					res.edit_finished = true
				}
			} else {
				if !io.KeyShift do curve_editor_clear_selection(tracks)
				state.drag_mode = .Box_Select
				state.box_min_px = {mouse.x, mouse.y}
				state.box_max_px = {mouse.x, mouse.y}
			}
		}
	}

	// Active drag processing (3px deadzone prevents mere clicks from snapping/dirtying/pushing undo)
	DRAG_THRESH_SQ :: f32(3.0 * 3.0)
	switch state.drag_mode {
	case .None, .Scrub_Playhead:
	case .Pan:
		if im.IsMouseDown(.Middle) || (im.IsMouseDown(.Left) && io.KeyAlt) {
			dx := mouse.x - state.drag_start_mouse.x
			dy := mouse.y - state.drag_start_mouse.y
			s0 := state.drag_start_view
			dt := -(dx / max(canvas_w, f32(1.0))) * (s0[1] - s0[0])
			dv := (dy / max(canvas_h, f32(1.0))) * (s0[3] - s0[2])
			state.view_t_min = s0[0] + dt
			state.view_t_max = s0[1] + dt
			state.view_v_min = s0[2] + dv
			state.view_v_max = s0[3] + dv
		} else {
			state.drag_mode = .None
		}
	case .Move_Keys:
		if im.IsMouseDown(.Left) {
			if !state.drag_moved {
				dx := mouse.x - state.drag_start_mouse.x
				dy := mouse.y - state.drag_start_mouse.y
				if dx * dx + dy * dy >= DRAG_THRESH_SQ {
					state.drag_moved = true
					_notify_before_edit(cfg, &res)
				}
			}
			if state.drag_moved {
				cur_t, cur_v := curve_screen_to_view(state, rmin, rmax, mouse.x, mouse.y)
				if curve_editor_translate_selected(
					state,
					tracks,
					cur_t - state.drag_start_t,
					cur_v - state.drag_start_v,
					sample_rate,
					state.snap_to_frames,
					cfg.clamp_min_t,
					cfg.min_t,
				) {
					res.changed = true
				}
			}
		} else {
			curve_editor_clear_drag_snapshots(state)
			if state.drag_moved do res.edit_finished = true
			state.drag_moved = false
			state.drag_mode = .None
		}
	case .Drag_Handle:
		if im.IsMouseDown(.Left) {
			if !state.drag_moved {
				dx := mouse.x - state.drag_start_mouse.x
				dy := mouse.y - state.drag_start_mouse.y
				if dx * dx + dy * dy >= DRAG_THRESH_SQ {
					state.drag_moved = true
					_notify_before_edit(cfg, &res)
				}
			}
			if state.drag_moved && state.active_track >= 0 && state.active_track < len(tracks) {
				c := tracks[state.active_track].curve
				mt, mv := curve_screen_to_view(state, rmin, rmax, mouse.x, mouse.y)
				if curve_editor_drag_handle(c, state.active_key, state.active_handle, mt, mv) {
					res.changed = true
				}
			}
		} else {
			if state.drag_moved do res.edit_finished = true
			state.drag_moved = false
			state.drag_mode = .None
			state.active_handle = .None
		}
	case .Box_Select:
		if im.IsMouseDown(.Left) {
			state.box_max_px = {mouse.x, mouse.y}
			bx0 := min(state.box_min_px.x, state.box_max_px.x)
			bx1 := max(state.box_min_px.x, state.box_max_px.x)
			by0 := min(state.box_min_px.y, state.box_max_px.y)
			by1 := max(state.box_min_px.y, state.box_max_px.y)
			t0, v0 := curve_screen_to_view(state, rmin, rmax, bx0, by1)
			t1, v1 := curve_screen_to_view(state, rmin, rmax, bx1, by0)
			_ = curve_editor_box_select(tracks, t0, t1, v0, v1, io.KeyShift)
		} else {
			state.drag_mode = .None
		}
	}

	// Keyboard shortcuts only when owning window is focused and no popup/text input is active.
	if canvas_focused && !im.GetIO().WantTextInput && !im.IsPopupOpen("", im.PopupFlags_AnyPopupId) {
		no_mod := !io.KeyCtrl && !io.KeyAlt
		if no_mod && (im.IsKeyPressed(.F, false) || im.IsKeyPressed(.Home, false)) {
			curve_editor_frame_all(state, tracks)
		}
		if no_mod && im.IsKeyPressed(.A, false) {
			_ = curve_editor_select_all(tracks)
		}
		if io.KeyCtrl && !io.KeyAlt && im.IsKeyPressed(.C, false) {
			_ = curve_editor_copy_selected(state, tracks)
		}
		if cfg.allow_add_delete && !cfg.read_only {
			if io.KeyCtrl && !io.KeyAlt && im.IsKeyPressed(.V, false) && len(state.clipboard) > 0 {
				_notify_before_edit(cfg, &res)
				if curve_editor_paste_at_time(state, tracks, state.playhead_time, sample_rate, cfg.clamp_min_t, cfg.min_t) > 0 {
					res.changed = true
					res.edit_finished = true
				}
			}
			if no_mod && (im.IsKeyPressed(.Delete, false) || im.IsKeyPressed(.X, false)) {
				if curve_editor_selected_count(tracks) > 0 {
					_notify_before_edit(cfg, &res)
					if curve_editor_delete_selected(tracks) > 0 {
						res.changed = true
						res.edit_finished = true
					}
				}
			}
			if no_mod && im.IsKeyPressed(.I, false) {
				if target_ti := _first_unlocked_visible_track(tracks, state.active_track); target_ti >= 0 {
					mt, mv := curve_screen_to_view(state, rmin, rmax, mouse.x, mouse.y)
					if state.snap_to_frames do mt = curve_editor_snap_time(mt, sample_rate, true)
					if cfg.clamp_min_t do mt = max(mt, cfg.min_t)
					curve_editor_clear_selection(tracks)
					_notify_before_edit(cfg, &res)
					new_idx := curve_editor_insert_key_at(tracks[target_ti].curve, mt, mv, .Bezier, .Auto_Clamped, true)
					state.active_track = target_ti
					state.active_key = new_idx
					res.changed = true
					res.edit_finished = true
				}
			}
		}
	}

	// Draw curves
	SAMPLE_COUNT :: 192
	for tv in tracks {
		if !tv.visible || tv.curve == nil || len(tv.curve.keys) == 0 do continue
		c := tv.curve
		alpha := tv.color.w * (0.35 if tv.muted else 1.0)
		col_u32 := im.GetColorU32ImVec4({tv.color.x, tv.color.y, tv.color.z, alpha})
		thickness: f32 = 2.2 if !tv.muted else 1.2

		prev_sp: im.Vec2
		hint: u32 = 0
		for si in 0 ..= SAMPLE_COUNT {
			frac := f32(si) / f32(SAMPLE_COUNT)
			t := state.view_t_min + frac * t_span
			v := engine.fcurve_eval_slice(c.keys[:], t, c.pre_extrap, c.post_extrap, &hint)
			sp := curve_view_to_screen(state, rmin, rmax, t, v)
			if si > 0 {
				im.DrawList_AddLine(dl, prev_sp, {sp.x, sp.y}, col_u32, thickness)
			}
			prev_sp = {sp.x, sp.y}
		}
	}

	// Draw Bezier / Hermite handles and keyframes
	sel_fill := im.GetColorU32ImVec4(p.status_warning)
	sel_rim := im.GetColorU32ImVec4(p.text_primary)
	handle_arm_col := im.GetColorU32ImVec4({p.text_secondary.x, p.text_secondary.y, p.text_secondary.z, 0.72})
	handle_tip_col := im.GetColorU32ImVec4(p.accent)

	for tv, ti in tracks {
		if !tv.visible || tv.curve == nil do continue
		c := tv.curve
		k_col := im.GetColorU32ImVec4({tv.color.x, tv.color.y, tv.color.z, tv.muted ? 0.45 : 1.0})

		for k, ki in c.keys {
			is_sel := curve_key_is_selected(k)
			ksp := curve_view_to_screen(state, rmin, rmax, k.t, k.value)

			if state.show_handles && (is_sel || (state.hovered_track == ti && state.hovered_key == ki)) {
				for side in ([2]Curve_Handle_Side{.In, .Out}) {
					ht, hv, h_ok := curve_key_handle_pos(c, ki, side)
					if !h_ok do continue
					hsp := curve_view_to_screen(state, rmin, rmax, ht, hv)
					im.DrawList_AddLine(dl, {ksp.x, ksp.y}, {hsp.x, hsp.y}, handle_arm_col, 1.3)
					is_active_h := hit_handle_ti == ti && hit_handle_ki == ki && hit_handle_side == side
					im.DrawList_AddCircleFilled(dl, {hsp.x, hsp.y}, 4.5 if is_active_h else 3.5, sel_fill if is_active_h else handle_tip_col)
				}
			}

			is_hov := hit_key_ti == ti && hit_key_ki == ki
			radius: f32 = 5.5 if (is_sel || is_hov) else 4.0
			_draw_diamond(dl, {ksp.x, ksp.y}, radius, sel_fill if is_sel else k_col, sel_rim if is_sel else im.GetColorU32ImVec4(p.bg_canvas))
		}
	}

	// Marquee selection box overlay
	if state.drag_mode == .Box_Select {
		bx0 := min(state.box_min_px.x, state.box_max_px.x)
		bx1 := max(state.box_min_px.x, state.box_max_px.x)
		by0 := min(state.box_min_px.y, state.box_max_px.y)
		by1 := max(state.box_min_px.y, state.box_max_px.y)
		im.DrawList_AddRectFilled(dl, {bx0, by0}, {bx1, by1}, im.GetColorU32ImVec4({p.accent.x, p.accent.y, p.accent.z, 0.16}))
		im.DrawList_AddRect(dl, {bx0, by0}, {bx1, by1}, im.GetColorU32ImVec4(p.accent), 0.0, 1.0)
	}

	// Playhead vertical line
	if cfg.show_playhead {
		psp := curve_view_to_screen(state, rmin, rmax, state.playhead_time, 0)
		im.DrawList_AddLine(dl, {psp.x, p0.y}, {psp.x, p1.y}, im.GetColorU32ImVec4(p.accent), 1.6)
	}

	im.DrawList_PopClipRect(dl)
	return res
}
