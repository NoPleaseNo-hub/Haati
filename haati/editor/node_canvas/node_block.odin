package node_canvas

// Haati Auto-Sizing Node Blocks for `Node_Canvas`.
//
// Unlike fixed-size property cards that clip titles or collide labels with values,
// a Haati Node Block dynamically sizes both its width and height to fit its
// header, badges, telemetry rows, and inline interactive ImGui controls (combos,
// sliders, checkboxes, buttons). Lightweight nodes stay compact; rich nodes expand
// cleanly into titled parameter sections, and any block can be collapsed (`v`/`>`)
// down to its header + pin strip while keeping its wires anchored in place.

import im "haati:external/odin-imgui"
import "haati:editor/icons"
import thm "haati:editor/theme"
import widgets "haati:editor/widgets"

NODE_HEADER_H    :: f32(30.0)
NODE_PIN_STRIP_H :: f32(22.0)
NODE_PAD_X       :: f32(14.0)
NODE_PAD_BOTTOM  :: f32(10.0)
NODE_PIN_Y       :: NODE_HEADER_H + NODE_PIN_STRIP_H * 0.5

Node_Block_Spec :: struct {
	id:                  int,
	title:               cstring,
	header_icon:         cstring, // optional category/kind glyph drawn before `title`
	category:            cstring, // optional short module tag (e.g. "DUAL BASE", "FAKER GAS")
	step_badge:          cstring, // optional topological badge (e.g. "#1", "OFF", "ACTIVE")
	color:               im.Vec4, // category accent hue
	min_width:           f32,     // minimum canvas-unit width (defaults to 256 if <= 0)
	label_col_width:     f32,     // canvas-unit parameter label column width (defaults to 102 if <= 0)
	ctrl_col_width:      f32,     // canvas-unit parameter widget column width (defaults to 146 if <= 0)
	enabled_ptr:         ^bool,   // optional header `[check]` module enable/bypass toggle
	is_muted:            bool,    // clean mute/bypass visual state when `enabled_ptr == nil`
	suppress_title_text: bool,    // hides drawn title text while an inline rename box is active over the header
	has_code_btn:        bool,    // optional `</>` quick source code inspector button in header
	enable_tooltip:      cstring, // optional custom tooltip for header enable/bypass checkbox
	code_btn_tooltip:    cstring, // optional custom tooltip for header `</>` code button
	in_label:            cstring, // left pin strip label (e.g. "Exec In")
	out_label:           cstring, // right pin strip status/label (e.g. "LINKED -> Out")
	has_in_port:         bool,
	has_out_port:        bool,
	in_connected:        bool,
	port_col:            im.Vec4,
	all_node_positions:  []im.Vec2,
	base_node_id:        int,
}

Node_Block_Ctx :: struct {
	cv:                    ^Node_Canvas,
	dl:                    ^im.DrawList,
	spec:                  Node_Block_Spec,
	rmin:                  im.Vec2,
	zm:                    f32,
	hdr_h:                 f32,
	pin_h:                 f32,
	pad_x:                 f32,
	min_w_canvas:          f32,
	hdr_req_w_screen:      f32,
	pin_req_w_screen:      f32,
	est_w_screen:          f32,
	visual_inner_w:        f32,
	intrinsic_body_w:      f32,
	label_col_w_screen:    f32,
	ctrl_col_w_screen:     f32,
	selected:              bool,
	collapsed:             bool,
	enabled_val:           bool,
	body_open:             bool,
	toggled_enable:        bool,
	clicked_code:          bool,
	double_clicked_header: bool,
	double_clicked_title:  bool,
	header_drag_hovered:   bool,
}

// Pure multi-select drag delta helper shared by `Node_Block` and unit tests:
// moves ALL selected nodes in `all_node_positions` AND keeps `dragged_pos^` in lockstep
// so the caller's per-node writeback never clobbers the dragged node back to its old position!
canvas_apply_node_drag_delta :: proc(
	cv:                 ^Node_Canvas,
	dragged_id:         int,
	base_node_id:       int,
	dragged_pos:        ^im.Vec2,
	all_node_positions: []im.Vec2,
	delta:              im.Vec2,
) -> (moved_count: int) {
	if cv == nil || dragged_pos == nil do return 0
	if all_node_positions != nil && canvas_is_selected(cv, dragged_id) && canvas_selected_count(cv) > 1 {
		dragged_aliased := false
		for &np, idx in all_node_positions {
			if np.x <= -1e5 || np.y <= -1e5 do continue
			if canvas_is_selected(cv, base_node_id + idx) {
				np += delta
				moved_count += 1
				if rawptr(&np) == rawptr(dragged_pos) {
					dragged_aliased = true
				}
			}
		}
		if !dragged_aliased {
			dragged_pos^ += delta
		}
		return moved_count
	}
	dragged_pos^ += delta
	if all_node_positions != nil {
		local_idx := dragged_id - base_node_id
		if local_idx >= 0 && local_idx < len(all_node_positions) && rawptr(&all_node_positions[local_idx]) != rawptr(dragged_pos) {
			all_node_positions[local_idx] = dragged_pos^
		}
	}
	return 1
}

// Opens an auto-sizing Haati Node-style module block. Always pair with `canvas_node_block_end(&b)`!
// Returns `b.body_open` (`true` when expanded so the caller should emit inline sections, KV rows, and controls).
canvas_node_block_begin :: proc(
	cv: ^Node_Canvas,
	pos: ^im.Vec2,
	spec: Node_Block_Spec,
) -> (b: Node_Block_Ctx, body_open: bool) {
	p  := thm.palette()
	dl := im.GetWindowDrawList()
	io := im.GetIO()
	zm := clamp(cv.zoom, CANVAS_ZOOM_MIN, CANVAS_ZOOM_MAX)
	st := im.GetStyle()

	im.PushIDInt(i32(spec.id))
	im.PushFontFloat(nil, clamp(st.FontSizeBase * zm, 6.0, 52.0))
	im.PushStyleVarImVec2(.FramePadding,     {6.0 * zm, 3.0 * zm})
	im.PushStyleVarImVec2(.ItemSpacing,      {6.0 * zm, 4.0 * zm})
	im.PushStyleVarImVec2(.ItemInnerSpacing, {5.0 * zm, 3.0 * zm})
	im.PushStyleVar(.FrameRounding,          4.0 * zm)

	// Recessed Haati Node dark/light field wells inside module cards
	well_bg  := p.is_light ? thm.lerp_col(p.bg_canvas, {0, 0, 0, 1}, 0.04) : thm.lerp_col(p.bg_canvas, {0, 0, 0, 1}, 0.25)
	well_hov := thm.lerp_col(well_bg, spec.color, 0.22)
	well_act := thm.lerp_col(well_bg, spec.color, 0.34)
	im.PushStyleColorImVec4(.FrameBg,        well_bg)
	im.PushStyleColorImVec4(.FrameBgHovered, well_hov)
	im.PushStyleColorImVec4(.FrameBgActive,  well_act)

	min_w_c   := spec.min_width       > 0.0 ? spec.min_width       : 264.0
	lbl_col_c := spec.label_col_width > 0.0 ? spec.label_col_width : 104.0
	ctl_col_c := spec.ctrl_col_width  > 0.0 ? spec.ctrl_col_width  : 148.0
	min_w_c    = max(min_w_c, lbl_col_c + ctl_col_c + NODE_PAD_X * 2 + 8.0)

	hdr_h := NODE_HEADER_H * zm
	pin_h := (spec.in_label != nil || spec.out_label != nil || spec.has_in_port || spec.has_out_port) ? (NODE_PIN_STRIP_H * zm) : 0.0
	pad_x := NODE_PAD_X * zm

	enabled_val := spec.enabled_ptr != nil ? spec.enabled_ptr^ : !spec.is_muted
	collapsed   := canvas_is_collapsed(cv, spec.id)
	selected    := canvas_is_selected(cv, spec.id)

	// Measure exact header & pin-strip intrinsic widths so titles/badges NEVER clip!
	left_chk_w:  f32 = spec.enabled_ptr != nil ? (22.0 * zm) : 0.0
	badge_w:     f32 = spec.step_badge  != nil ? (im.CalcTextSize(spec.step_badge).x + 12.0 * zm) : 0.0
	hdr_ic_w:    f32 = spec.header_icon != nil ? (im.CalcTextSize(spec.header_icon).x + 6.0 * zm) : 0.0
	title_w:     f32 = spec.title       != nil ? im.CalcTextSize(spec.title).x : 0.0
	cat_w:       f32 = spec.category    != nil ? (im.CalcTextSize(spec.category).x + 12.0 * zm) : 0.0
	code_btn_w:  f32 = spec.has_code_btn       ? (24.0 * zm) : 0.0
	coll_btn_w:  f32 = 22.0 * zm
	right_btns_w := code_btn_w + coll_btn_w + (spec.has_code_btn ? 4.0 * zm : 0.0)

	hdr_req_w := pad_x * 2 + left_chk_w + badge_w + hdr_ic_w + title_w + 18.0 * zm + cat_w + right_btns_w
	in_lbl_w:  f32 = spec.in_label  != nil ? im.CalcTextSize(spec.in_label).x  : 0.0
	out_lbl_w: f32 = spec.out_label != nil ? im.CalcTextSize(spec.out_label).x : 0.0
	pin_req_w: f32 = pin_h > 0.0 ? (in_lbl_w + out_lbl_w + 38.0 * zm) : 0.0

	prev_w_screen := canvas_get_node_size(cv, spec.id, {min_w_c, 64.0}).x * zm
	est_w_screen  := max(min_w_c * zm, max(prev_w_screen, max(hdr_req_w, pin_req_w)))

	rmin := canvas_to_screen(cv, pos^)

	// 1. Header Drag Handle FIRST (reserving left checkbox & right action buttons so they click cleanly!)
	drag_x0 := rmin.x + (left_chk_w > 0.0 ? (pad_x + left_chk_w) : 0.0)
	drag_x1 := rmin.x + est_w_screen - pad_x - right_btns_w
	drag_w  := max(drag_x1 - drag_x0, 24.0 * zm)

	im.SetCursorScreenPos({drag_x0, rmin.y})
	im.InvisibleButton("##node_hdr_drag", {drag_w, hdr_h})
	hdr_drag_hov := im.IsItemHovered()
	if im.IsItemClicked(.Left) && !cv.suppress_node_drag {
		if io.KeyCtrl || io.KeyShift {
			canvas_set_selected(cv, spec.id, !canvas_is_selected(cv, spec.id))
		} else if !canvas_is_selected(cv, spec.id) {
			canvas_clear_selection(cv)
			canvas_set_selected(cv, spec.id, true)
		} else {
			cv.sel = spec.id
		}
		selected = canvas_is_selected(cv, spec.id)
	}
	double_clicked := im.IsItemHovered() && im.IsMouseDoubleClicked(.Left) && !cv.suppress_node_drag
	title_hit_x0 := rmin.x + pad_x + left_chk_w + badge_w + hdr_ic_w
	title_hit_x1 := max(title_hit_x0 + title_w + 14.0 * zm, title_hit_x0 + 48.0 * zm)
	double_clicked_title := double_clicked && io.MousePos.x >= title_hit_x0 - 6.0 * zm && io.MousePos.x <= min(title_hit_x1, drag_x1)

	if !cv.suppress_node_drag && im.IsItemActive() && im.IsMouseDragging(.Left, 0) {
		delta := io.MouseDelta / zm
		_ = canvas_apply_node_drag_delta(cv, spec.id, spec.base_node_id, pos, spec.all_node_positions, delta)
		// Zero-lag same-frame screen anchor update!
		rmin = canvas_to_screen(cv, pos^)
		drag_x1 = rmin.x + est_w_screen - pad_x - right_btns_w
	}

	// 2. Split DrawList into Background Chrome (Channel 0) & Foreground Content/Widgets (Channel 1)
	im.DrawList_ChannelsSplit(dl, 2)
	im.DrawList_ChannelsSetCurrent(dl, 1)

	font_h   := im.GetFontSize()
	text_y   := rmin.y + (hdr_h - font_h) * 0.5
	cur_hx   := rmin.x + pad_x
	toggled  := false
	clk_code := false

	// Optional Haati Node `[check]` Module Enable / Bypass Pill in Header
	if spec.enabled_ptr != nil {
		chk_sz := 16.0 * zm
		chk_p0 := im.Vec2{cur_hx, rmin.y + (hdr_h - chk_sz) * 0.5}
		im.SetCursorScreenPos(chk_p0)
		if im.InvisibleButton("##node_en_chk", {chk_sz, chk_sz}) {
			spec.enabled_ptr^ = !spec.enabled_ptr^
			enabled_val       = spec.enabled_ptr^
			toggled           = true
		}
		chk_hov := im.IsItemHovered()
		widgets.tooltip(spec.enable_tooltip != nil ? spec.enable_tooltip : "Enable or Bypass this node")
		chk_bg  := enabled_val ? thm.with_alpha(spec.color, 0.88) : thm.with_alpha(p.bg_canvas, 0.75)
		chk_brd := chk_hov ? im.Vec4{1, 1, 1, 0.95} : thm.with_alpha(p.text_primary, 0.55)
		im.DrawList_AddRectFilled(dl, chk_p0, chk_p0 + {chk_sz, chk_sz}, im.GetColorU32ImVec4(chk_bg), 3.5 * zm)
		im.DrawList_AddRect(dl, chk_p0, chk_p0 + {chk_sz, chk_sz}, im.GetColorU32ImVec4(chk_brd), 3.5 * zm, 1.1 * zm)
		if enabled_val {
			ck_w := im.CalcTextSize(icons.ICON_MD_CHECK).x
			im.DrawList_AddText(dl, {chk_p0.x + (chk_sz - ck_w) * 0.5, rmin.y + (hdr_h - font_h) * 0.5}, im.GetColorU32ImVec4({1, 1, 1, 1}), icons.ICON_MD_CHECK)
		}
		cur_hx += left_chk_w
	}

	// Optional Execution Step / State Badge Pill (`#1`, `ACTIVE`, `OFF`)
	if spec.step_badge != nil {
		bt_sz  := im.CalcTextSize(spec.step_badge)
		bp_min := im.Vec2{cur_hx, rmin.y + (hdr_h - (bt_sz.y + 4.0 * zm)) * 0.5}
		bp_max := im.Vec2{cur_hx + bt_sz.x + 8.0 * zm, bp_min.y + bt_sz.y + 4.0 * zm}
		im.DrawList_AddRectFilled(dl, bp_min, bp_max, im.GetColorU32ImVec4(thm.with_alpha(p.bg_canvas, p.is_light ? 0.65 : 0.55)), 4.0 * zm)
		im.DrawList_AddRect(dl, bp_min, bp_max, im.GetColorU32ImVec4(thm.with_alpha(spec.color, 0.65)), 4.0 * zm, 1.0 * zm)
		im.DrawList_AddText(dl, {bp_min.x + 4.0 * zm, text_y}, im.GetColorU32ImVec4(enabled_val ? p.text_primary : p.text_muted), spec.step_badge)
		cur_hx = bp_max.x + 6.0 * zm
	}

	// Optional Node Header Icon
	if spec.header_icon != nil {
		ic_col := enabled_val ? thm.lerp_col(spec.color, p.text_primary, 0.35) : p.text_muted
		im.DrawList_AddText(dl, {cur_hx, text_y}, im.GetColorU32ImVec4(ic_col), spec.header_icon)
		cur_hx += hdr_ic_w
	}

	// Unclipped Module Title (hidden while inline rename pill owns the header)
	if spec.title != nil && !spec.suppress_title_text {
		t_col := enabled_val ? p.text_primary : p.text_muted
		im.DrawList_AddText(dl, {cur_hx, text_y}, im.GetColorU32ImVec4(t_col), spec.title)
		if !enabled_val && spec.enabled_ptr == nil {
			mute_x := cur_hx + title_w + 8.0 * zm
			msz := im.CalcTextSize("MUTED")
			if mute_x + msz.x + 8.0 * zm < drag_x1 {
				mp0 := im.Vec2{mute_x, rmin.y + (hdr_h - (msz.y + 3.0 * zm)) * 0.5}
				mp1 := im.Vec2{mute_x + msz.x + 8.0 * zm, mp0.y + msz.y + 3.0 * zm}
				im.DrawList_AddRectFilled(dl, mp0, mp1, im.GetColorU32ImVec4(thm.with_alpha(p.status_warning, 0.24)), 3.5 * zm)
				im.DrawList_AddText(dl, {mp0.x + 4.0 * zm, text_y}, im.GetColorU32ImVec4(p.status_warning), "MUTED")
			}
		}
	}

	// Right-Aligned Header Cluster: Category Tag + `</>` Code Button + `v`/`>` Collapse Button
	rx := rmin.x + est_w_screen - pad_x

	// Collapse / Expand Button (`v` / `>`)
	btn_h  := 18.0 * zm
	btn_y  := rmin.y + (hdr_h - btn_h) * 0.5
	coll_x := rx - 18.0 * zm
	im.SetCursorScreenPos({coll_x, btn_y})
	if im.InvisibleButton("##node_collapse", {18.0 * zm, btn_h}) {
		collapsed = !collapsed
		canvas_set_collapsed(cv, spec.id, collapsed)
	}
	coll_hov := im.IsItemHovered()
	widgets.tooltip(collapsed ? "Expand module parameters" : "Collapse module to compact header")
	if coll_hov {
		im.DrawList_AddRectFilled(dl, {coll_x, btn_y}, {coll_x + 18.0 * zm, btn_y + btn_h}, im.GetColorU32ImVec4(thm.with_alpha(p.text_primary, 0.14)), 3.5 * zm)
	}
	chev_ic := collapsed ? cstring(icons.ICON_MD_CHEVRON_RIGHT) : cstring(icons.ICON_MD_EXPAND_MORE)
	chev_w  := im.CalcTextSize(chev_ic).x
	im.DrawList_AddText(dl, {coll_x + (18.0 * zm - chev_w) * 0.5, text_y}, im.GetColorU32ImVec4(coll_hov ? p.text_primary : p.text_secondary), chev_ic)
	rx = coll_x - 4.0 * zm

	// Optional `</>` Quick Odin Code Inspector Button
	if spec.has_code_btn {
		code_w := 22.0 * zm
		code_x := rx - code_w
		im.SetCursorScreenPos({code_x, btn_y})
		if im.InvisibleButton("##node_code_btn", {code_w, btn_h}) {
			clk_code = true
		}
		code_hov := im.IsItemHovered()
		widgets.tooltip(spec.code_btn_tooltip != nil ? spec.code_btn_tooltip : "Inspect / Edit Source Code")
		bg_c := code_hov ? thm.with_alpha(spec.color, 0.42) : thm.with_alpha(p.bg_canvas, 0.45)
		im.DrawList_AddRectFilled(dl, {code_x, btn_y}, {code_x + code_w, btn_y + btn_h}, im.GetColorU32ImVec4(bg_c), 3.5 * zm)
		cd_ic := cstring(icons.ICON_MD_CODE)
		cd_w  := im.CalcTextSize(cd_ic).x
		im.DrawList_AddText(dl, {code_x + (code_w - cd_w) * 0.5, text_y}, im.GetColorU32ImVec4(code_hov ? p.text_primary : p.text_secondary), cd_ic)
		rx = code_x - 6.0 * zm
	}

	// Category Pill Tag
	if spec.category != nil {
		csz := im.CalcTextSize(spec.category)
		cx  := rx - csz.x - 8.0 * zm
		if cx > cur_hx + title_w + 8.0 * zm {
			cp_min := im.Vec2{cx, rmin.y + (hdr_h - (csz.y + 3.0 * zm)) * 0.5}
			cp_max := im.Vec2{rx, cp_min.y + csz.y + 3.0 * zm}
			cp_bg  := p.is_light ? thm.with_alpha(spec.color, 0.14) : im.Vec4{0.0, 0.0, 0.0, 0.30}
			cp_txt := p.is_light ? thm.lerp_col(p.text_primary, spec.color, 0.25) : thm.lerp_col(p.text_primary, spec.color, 0.35)
			im.DrawList_AddRectFilled(dl, cp_min, cp_max, im.GetColorU32ImVec4(cp_bg), 3.5 * zm)
			im.DrawList_AddText(dl, {cp_min.x + 4.0 * zm, text_y}, im.GetColorU32ImVec4(cp_txt), spec.category)
		}
	}

	// 3. Dedicated Pin / Execution Flow Strip (Always visible even when collapsed!)
	if pin_h > 0.0 {
		py_text := rmin.y + hdr_h + (pin_h - font_h) * 0.5
		if spec.in_label != nil {
			im.DrawList_AddText(dl, {rmin.x + 13.0 * zm, py_text}, im.GetColorU32ImVec4(p.text_secondary), spec.in_label)
		}
		if spec.out_label != nil {
			ow := im.CalcTextSize(spec.out_label).x
			ox := max(rmin.x + 13.0 * zm + in_lbl_w + 16.0 * zm, rmin.x + est_w_screen - 13.0 * zm - ow)
			out_c := enabled_val ? thm.lerp_col(p.text_secondary, spec.color, 0.45) : p.text_muted
			im.DrawList_AddText(dl, {ox, py_text}, im.GetColorU32ImVec4(out_c), spec.out_label)
		}
	}

	vis_inner_w := max(est_w_screen - pad_x * 2.0, (lbl_col_c + ctl_col_c) * zm)

	b = Node_Block_Ctx{
		cv                    = cv,
		dl                    = dl,
		spec                  = spec,
		rmin                  = rmin,
		zm                    = zm,
		hdr_h                 = hdr_h,
		pin_h                 = pin_h,
		pad_x                 = pad_x,
		min_w_canvas          = min_w_c,
		hdr_req_w_screen      = hdr_req_w,
		pin_req_w_screen      = pin_req_w,
		est_w_screen          = est_w_screen,
		visual_inner_w        = vis_inner_w,
		label_col_w_screen    = lbl_col_c * zm,
		ctrl_col_w_screen     = ctl_col_c * zm,
		selected              = selected,
		collapsed             = collapsed,
		enabled_val           = enabled_val,
		body_open             = !collapsed,
		toggled_enable        = toggled,
		clicked_code          = clk_code,
		double_clicked_header = double_clicked,
		double_clicked_title  = double_clicked_title,
		header_drag_hovered   = hdr_drag_hov,
	}

	if b.body_open {
		im.SetCursorScreenPos({rmin.x + pad_x, rmin.y + hdr_h + pin_h + 6.0 * zm})
		im.BeginGroup()
		im.PushItemWidth(b.ctrl_col_w_screen)
	}

	return b, b.body_open
}

// Pure deterministic width resolver (never feeds `grp_span_w` back across frames -> 0 oscillation!).
compute_node_block_width :: proc(min_w_screen, hdr_req_w, pin_req_w, intrinsic_body_w, pad_x: f32) -> f32 {
	body_req_w := intrinsic_body_w > 0.0 ? (intrinsic_body_w + pad_x * 2.0) : 0.0
	return max(min_w_screen, max(hdr_req_w, max(pin_req_w, body_req_w)))
}

// Records the exact screen width of a custom body widget row into `b.intrinsic_body_w`.
canvas_node_note_body_width :: proc(b: ^Node_Block_Ctx, item_w_screen: f32) {
	if b != nil {
		b.intrinsic_body_w = max(b.intrinsic_body_w, item_w_screen)
	}
}

// Draws colored body text while measuring its exact pixel width into `b.intrinsic_body_w`
// so wide lines widen the block deterministically on frame 1 with zero 2-frame strobe!
canvas_node_text :: proc(b: ^Node_Block_Ctx, text: cstring, col: im.Vec4) {
	if b == nil || text == nil do return
	tsz := im.CalcTextSize(text)
	b.intrinsic_body_w = max(b.intrinsic_body_w, tsz.x + 8.0 * b.zm)
	im.TextColoredUnformatted(col, text)
}

// Finalizes auto-sizing measurement, renders the UE5 Node module chrome on Channel 0,
// merges DrawList channels, and renders optional default port dots.
canvas_node_block_end :: proc(b: ^Node_Block_Ctx) {
	measured_h: f32 = b.hdr_h + b.pin_h + 3.0 * b.zm

	if b.body_open {
		im.PopItemWidth()
		im.EndGroup()
		gmax      := im.GetItemRectMax()
		measured_h = max((gmax.y - b.rmin.y) + NODE_PAD_BOTTOM * b.zm, b.hdr_h + b.pin_h + 12.0 * b.zm)
	}

	// Deterministic width from explicit intrinsic measurements ONLY (zero ImGui group-feedback oscillation!).
	raw_w_screen  := compute_node_block_width(b.min_w_canvas * b.zm, b.hdr_req_w_screen, b.pin_req_w_screen, b.intrinsic_body_w, b.pad_x)
	draw_w_screen := raw_w_screen
	rmax          := im.Vec2{b.rmin.x + draw_w_screen, b.rmin.y + measured_h}

	canvas_set_node_size(b.cv, b.spec.id, im.Vec2{raw_w_screen / b.zm, measured_h / b.zm})

	io := im.GetIO()
	card_hovered := io.MousePos.x >= b.rmin.x && io.MousePos.x <= rmax.x &&
	                io.MousePos.y >= b.rmin.y && io.MousePos.y <= rmax.y &&
	                im.IsWindowHovered(im.HoveredFlags_ChildWindows)

	// Clicking anywhere inside the block selects it; Right-Clicking arms context menu on release (unless panned)
	if card_hovered {
		if im.IsMouseClicked(.Left) && !b.cv.suppress_node_drag {
			if !canvas_is_selected(b.cv, b.spec.id) && !io.KeyCtrl && !io.KeyShift {
				canvas_clear_selection(b.cv)
				canvas_set_selected(b.cv, b.spec.id, true)
				b.selected = true
			} else if !io.KeyCtrl && !io.KeyShift {
				b.cv.sel = b.spec.id
			}
		}
		if im.IsMouseClicked(.Right) {
			if !canvas_is_selected(b.cv, b.spec.id) {
				canvas_clear_selection(b.cv)
				canvas_set_selected(b.cv, b.spec.id, true)
				b.selected = true
			} else {
				b.cv.sel = b.spec.id
			}
			b.cv.rmb_pressed_in_canvas = true
			b.cv.rmb_pressed_node_id   = b.spec.id
		}
	}

	// Draw Node module Chrome on Channel 0 (behind all foreground text & ImGui widgets)
	im.DrawList_ChannelsSetCurrent(b.dl, 0)
	canvas_draw_node_chrome(
		b.dl,
		b.rmin,
		rmax,
		b.hdr_h,
		b.pin_h,
		b.spec.color,
		b.selected,
		card_hovered,
		b.enabled_val,
		b.zm,
	)
	im.DrawList_ChannelsMerge(b.dl)

	// Draw Pin Strip Ports on top of the card edge
	pcol := b.spec.port_col.w > 0.0 ? b.spec.port_col : PORT_POSE
	pin_sy := b.rmin.y + NODE_PIN_Y * b.zm
	if b.spec.has_in_port {
		canvas_draw_port(b.dl, {b.rmin.x, pin_sy}, pcol, false, false, b.spec.in_connected, b.zm)
	}
	if b.spec.has_out_port {
		canvas_draw_port(b.dl, {rmax.x, pin_sy}, pcol, false, false, true, b.zm)
	}

	// Reset child cursor to canvas origin so off-screen nodes never perturb child bounds
	im.SetCursorScreenPos(b.cv.origin)

	im.PopStyleColor(3)
	im.PopStyleVar(4)
	im.PopFont()
	im.PopID()
}

// Haati Node Stack / Module Card Chrome
canvas_draw_node_chrome :: proc(
	dl: ^im.DrawList,
	rmin, rmax: im.Vec2,
	hdr_h: f32,
	pin_h: f32,
	color: im.Vec4,
	selected: bool,
	hovered: bool,
	enabled: bool,
	zoom: f32,
) {
	p        := thm.palette()
	rounding := 8.0 * zoom
	accent_c := enabled ? color : im.Vec4{0.42, 0.45, 0.50, 1.0}

	// 1. Soft 2-layer ambient + contact drop shadow so cards float cleanly over the grid
	im.DrawList_AddRectFilled(
		dl,
		rmin + im.Vec2{0.0, 6.0} * zoom,
		rmax + im.Vec2{4.0, 10.0} * zoom,
		im.GetColorU32ImVec4({0.0, 0.0, 0.0, p.is_light ? 0.08 : 0.24}),
		rounding + 4.0 * zoom,
	)
	im.DrawList_AddRectFilled(
		dl,
		rmin + im.Vec2{1.0, 3.0} * zoom,
		rmax + im.Vec2{2.0, 4.0} * zoom,
		im.GetColorU32ImVec4({0.0, 0.0, 0.0, p.is_light ? 0.14 : 0.44}),
		rounding + 1.0 * zoom,
	)

	// 2. Deep dark-glass card body surface + subtle muted wash when bypassed
	body_base := p.is_light ? p.bg_recessed : thm.lerp_col(p.bg_elevated, p.bg_canvas, 0.22)
	if !enabled {
		body_base = thm.lerp_col(body_base, p.bg_canvas, 0.55)
	}
	im.DrawList_AddRectFilled(dl, rmin, rmax, im.GetColorU32ImVec4(body_base), rounding)

	// 3. Calm tonal Node header gradient + crisp 2.5px saturated top-edge accent bar
	hdr_top := thm.lerp_col(body_base, accent_c, p.is_light ? 0.24 : 0.24)
	hdr_bot := thm.lerp_col(body_base, accent_c, p.is_light ? 0.09 : 0.08)
	im.DrawList_AddRectFilled(
		dl,
		rmin,
		{rmax.x, rmin.y + hdr_h},
		im.GetColorU32ImVec4(hdr_top),
		rounding,
		im.DrawFlags_RoundCornersTop,
	)
	grad_y0 := min(rmin.y + rounding * 0.65, rmin.y + hdr_h)
	if grad_y0 < rmin.y + hdr_h {
		im.DrawList_AddRectFilledMultiColor(
			dl,
			{rmin.x + 1.0, grad_y0},
			{rmax.x - 1.0, rmin.y + hdr_h},
			im.GetColorU32ImVec4(hdr_top),
			im.GetColorU32ImVec4(hdr_top),
			im.GetColorU32ImVec4(hdr_bot),
			im.GetColorU32ImVec4(hdr_bot),
		)
	}
	im.DrawList_AddRectFilled(
		dl,
		rmin,
		{rmax.x, rmin.y + max(2.5 * zoom, 1.5)},
		im.GetColorU32ImVec4(thm.with_alpha(accent_c, 0.96)),
		rounding,
		im.DrawFlags_RoundCornersTop,
	)
	// Crisp 1px top inner specular sheen
	im.DrawList_AddLine(
		dl,
		{rmin.x + rounding, rmin.y + max(2.5 * zoom, 1.5) + 0.5},
		{rmax.x - rounding, rmin.y + max(2.5 * zoom, 1.5) + 0.5},
		im.GetColorU32ImVec4({1.0, 1.0, 1.0, p.is_light ? 0.22 : 0.11}),
		1.0,
	)

	// 4. Dedicated Pin / Execution Flow Sub-Header Strip
	if pin_h > 0.0 {
		pin_bg := thm.lerp_col(body_base, p.bg_canvas, p.is_light ? 0.40 : 0.50)
		im.DrawList_AddRectFilled(
			dl,
			{rmin.x + 1.0, rmin.y + hdr_h},
			{rmax.x - 1.0, rmin.y + hdr_h + pin_h},
			im.GetColorU32ImVec4(pin_bg),
		)
		im.DrawList_AddLine(
			dl,
			{rmin.x + 1.0, rmin.y + hdr_h + pin_h},
			{rmax.x - 1.0, rmin.y + hdr_h + pin_h},
			im.GetColorU32ImVec4(p.border_subtle),
			1.0 * zoom,
		)
	}

	// Header bottom divider
	im.DrawList_AddLine(
		dl,
		{rmin.x + 1.0, rmin.y + hdr_h},
		{rmax.x - 1.0, rmin.y + hdr_h},
		im.GetColorU32ImVec4(thm.lerp_col(p.border_subtle, accent_c, 0.55)),
		1.0 * zoom,
	)

	// 5. Outer selection / hover halo & crisp beveled border
	border_c := selected ? p.accent : thm.lerp_col(p.border_subtle, accent_c, hovered ? 0.65 : 0.30)
	if selected {
		im.DrawList_AddRect(
			dl,
			rmin - im.Vec2{2.5, 2.5} * zoom,
			rmax + im.Vec2{2.5, 2.5} * zoom,
			im.GetColorU32ImVec4(thm.with_alpha(p.accent, p.is_light ? 0.28 : 0.40)),
			rounding + 2.5 * zoom,
			2.8 * zoom,
		)
	} else if hovered {
		im.DrawList_AddRect(
			dl,
			rmin - im.Vec2{1.5, 1.5} * zoom,
			rmax + im.Vec2{1.5, 1.5} * zoom,
			im.GetColorU32ImVec4(thm.with_alpha(accent_c, 0.24)),
			rounding + 1.5 * zoom,
			1.8 * zoom,
		)
	}
	im.DrawList_AddRect(dl, rmin, rmax, im.GetColorU32ImVec4(border_c), rounding, (selected ? 1.9 : 1.1) * zoom)
}

// =============================================================================
// Haati Node Inline Section, Telemetry & Parameter Row Helpers
// =============================================================================

// Draws a subtle Haati Node section divider strip (`POSE SLOTS`, `PARAMETERS`, `LIVE TELEMETRY`).
canvas_node_section :: proc(b: ^Node_Block_Ctx, label: cstring) {
	p     := thm.palette()
	cur   := im.GetCursorScreenPos()
	ts    := im.CalcTextSize(label)
	row_h := ts.y + 4.0 * b.zm
	w     := max(b.visual_inner_w, ts.x + 28.0 * b.zm)

	im.DrawList_AddText(
		b.dl,
		{cur.x, cur.y + 2.0 * b.zm},
		im.GetColorU32ImVec4(thm.lerp_col(p.text_muted, b.spec.color, 0.45)),
		label,
	)
	line_x0 := cur.x + ts.x + 8.0 * b.zm
	line_y  := cur.y + row_h * 0.55
	if line_x0 < cur.x + w {
		im.DrawList_AddLine(
			b.dl,
			{line_x0, line_y},
			{cur.x + w, line_y},
			im.GetColorU32ImVec4(thm.with_alpha(p.border_subtle, 0.75)),
			1.0 * b.zm,
		)
	}
	im.Dummy({ts.x + 28.0 * b.zm, row_h})
	b.intrinsic_body_w = max(b.intrinsic_body_w, ts.x + 28.0 * b.zm)
}

// 2-column pin row with an inline clickable toggle-switch pill right beside the left label
// (e.g. Copy Value `T` vs Mutable Reference `^T` switch on `Odin_Function_Node` pins).
canvas_node_kv_with_switch :: proc(
	b:                ^Node_Block_Ctx,
	label:            cstring,
	switch_id:        cstring,
	switch_on:        bool,
	switch_col:       im.Vec4,
	value:            cstring,
	custom_val_col:   im.Vec4 = {},
	switch_on_label:  cstring = "^T",
	switch_off_label: cstring = "T",
) -> (toggled: bool, switch_hovered: bool) {
	p      := thm.palette()
	cur    := im.GetCursorScreenPos()
	lw     := label != nil ? im.CalcTextSize(label).x : 0.0
	vw     := value != nil ? im.CalcTextSize(value).x : 0.0
	font_h := im.GetFontSize()
	row_h  := font_h + 3.0 * b.zm
	pill_txt: cstring = switch_on ? switch_on_label : switch_off_label
	pt_sz := im.CalcTextSize(pill_txt)
	sw_w := max(pt_sz.x + 10.0 * b.zm, 24.0 * b.zm)
	sw_h := clamp(font_h + 2.0 * b.zm, 14.0, row_h)
	sw_gap := 6.0 * b.zm
	sw_tot := sw_gap + sw_w
	gutter := value != nil ? (16.0 * b.zm) : 0.0
	req_w  := lw + sw_tot + gutter + vw
	span_w := max(b.visual_inner_w, req_w)

	if label != nil {
		im.DrawList_AddText(b.dl, {cur.x, cur.y + 1.0 * b.zm}, im.GetColorU32ImVec4(p.text_primary), label)
	}

	sx0 := cur.x + lw + sw_gap
	sy0 := cur.y + (row_h - sw_h) * 0.5
	sx1 := sx0 + sw_w
	sy1 := sy0 + sw_h
	im.SetCursorScreenPos({sx0, sy0})
	if im.InvisibleButton(switch_id, {sw_w, sw_h}) {
		toggled = true
	}
	switch_hovered = im.IsItemHovered()
	if switch_hovered {
		im.SetMouseCursor(.Hand)
	}

	track_c := switch_on \
		? thm.with_alpha(switch_col, switch_hovered ? 0.44 : 0.28) \
		: thm.with_alpha(p.bg_canvas, switch_hovered ? 0.85 : 0.58)
	border_c := switch_on ? switch_col : (switch_hovered ? p.accent : p.border_subtle)
	im.DrawList_AddRectFilled(b.dl, {sx0, sy0}, {sx1, sy1}, im.GetColorU32ImVec4(track_c), 4.0 * b.zm)
	im.DrawList_AddRect(b.dl, {sx0, sy0}, {sx1, sy1}, im.GetColorU32ImVec4(border_c), 4.0 * b.zm, max(1.0 * b.zm, 1.0))
	txt_c := switch_on ? switch_col : p.text_muted
	im.DrawList_AddText(b.dl, {sx0 + (sw_w - pt_sz.x) * 0.5, sy0 + (sw_h - pt_sz.y) * 0.5}, im.GetColorU32ImVec4(txt_c), pill_txt)

	if value != nil {
		vc := custom_val_col.w > 0.0 ? custom_val_col : p.text_primary
		im.DrawList_AddText(b.dl, {cur.x + span_w - vw, cur.y + 1.0 * b.zm}, im.GetColorU32ImVec4(vc), value)
	}
	im.SetCursorScreenPos(cur)
	im.Dummy({req_w, row_h})
	b.intrinsic_body_w = max(b.intrinsic_body_w, req_w)
	return toggled, switch_hovered
}

// Left-column label + Right-column widget cursor setup for inline Node parameters (`Combo`, `DragFloat`, `SliderFloat`).
// Call right before an `##id`-labeled ImGui widget!
canvas_node_param :: proc(b: ^Node_Block_Ctx, label: cstring) -> f32 {
	p     := thm.palette()
	cur   := im.GetCursorScreenPos()
	lw    := im.CalcTextSize(label).x
	lbl_w := max(b.label_col_w_screen, lw + 10.0 * b.zm)
	ctl_w := max(b.visual_inner_w - lbl_w, b.ctrl_col_w_screen)

	b.intrinsic_body_w = max(b.intrinsic_body_w, lbl_w + b.ctrl_col_w_screen)

	im.AlignTextToFramePadding()
	im.TextColoredUnformatted(p.text_secondary, label)
	im.SameLine()
	im.SetCursorScreenPos({cur.x + lbl_w, cur.y})
	im.SetNextItemWidth(ctl_w)
	return ctl_w
}

// Unified single-row Blueprint pin band context (Unreal / Blender style):
// places left input label + optional compact inline value widget/bind pill + right output label
// on ONE row and reports its exact sub-pixel vertical center Y so pin sockets & wires align 1:1!
Node_Pin_Row_Ctx :: struct {
	row_origin:      im.Vec2,
	font_h:          f32,
	min_row_h:       f32,
	left_lbl_w:      f32,
	widget_start_x:  f32,
	widget_est_w:    f32,
	has_widget:      bool,
	out_label:       cstring,
	out_col:         im.Vec4,
	out_w:           f32,
}

canvas_node_pin_row_begin :: proc(
	b:                ^Node_Block_Ctx,
	in_label:         cstring,
	in_col:           im.Vec4,
	has_inline_ctrl:  bool,
	inline_w_screen:  f32,
	out_label:        cstring,
	out_col:          im.Vec4,
	row_idx:          int = 0,
) -> Node_Pin_Row_Ctx {
	p      := thm.palette()
	cur    := im.GetCursorScreenPos()
	font_h := im.GetFontSize()
	frm_h  := im.GetFrameHeight()
	min_h  := has_inline_ctrl ? max(frm_h + 2.0 * b.zm, font_h + 5.0 * b.zm) : (font_h + 5.0 * b.zm)
	lw     := in_label  != nil ? im.CalcTextSize(in_label).x  : 0.0
	ow     := out_label != nil ? im.CalcTextSize(out_label).x : 0.0

	// Subtle alternating row band for rapid visual scanning on multi-pin nodes
	if (row_idx & 1) == 1 {
		band_c := p.is_light ? im.Vec4{0, 0, 0, 0.025} : im.Vec4{1, 1, 1, 0.024}
		im.DrawList_AddRectFilled(
			b.dl,
			{b.rmin.x + 2.0 * b.zm, cur.y - 1.0 * b.zm},
			{b.rmin.x + b.est_w_screen - 2.0 * b.zm, cur.y + min_h + 1.0 * b.zm},
			im.GetColorU32ImVec4(band_c),
			2.5 * b.zm,
		)
	}

	if in_label != nil {
		lc := in_col.w > 0.0 ? in_col : p.text_secondary
		im.DrawList_AddText(b.dl, {cur.x, cur.y + (min_h - font_h) * 0.5}, im.GetColorU32ImVec4(lc), in_label)
	}

	w_start_x := cur.x + lw + (in_label != nil ? 8.0 * b.zm : 0.0)
	if has_inline_ctrl {
		// Align compact inline widgets to a consistent left column for labeled input pins;
		// for output-only rows (`in_label == nil`, e.g. Custom Event param edit buttons), flush cleanly to left edge!
		if in_label != nil {
			w_start_x = cur.x + max(lw + 8.0 * b.zm, min(b.label_col_w_screen, 108.0 * b.zm))
		} else {
			w_start_x = cur.x
		}
		im.SetCursorScreenPos({w_start_x, cur.y + max((min_h - frm_h) * 0.5, 0.0)})
		im.BeginGroup()
	}

	return Node_Pin_Row_Ctx{
		row_origin     = cur,
		font_h         = font_h,
		min_row_h      = min_h,
		left_lbl_w     = lw,
		widget_start_x = w_start_x,
		widget_est_w   = has_inline_ctrl ? inline_w_screen : 0.0,
		has_widget     = has_inline_ctrl,
		out_label      = out_label,
		out_col        = out_col,
		out_w          = ow,
	}
}

canvas_node_pin_row_end :: proc(b: ^Node_Block_Ctx, r: ^Node_Pin_Row_Ctx) -> (center_y_screen: f32) {
	p     := thm.palette()
	row_h := r.min_row_h
	left_span := r.left_lbl_w
	if r.has_widget {
		im.EndGroup()
		gmax := im.GetItemRectMax()
		gmin := im.GetItemRectMin()
		actual_w := max(gmax.x - gmin.x, r.widget_est_w)
		actual_h := gmax.y - r.row_origin.y
		row_h = max(row_h, actual_h + 2.0 * b.zm)
		left_span = max(left_span, (r.widget_start_x - r.row_origin.x) + actual_w)
	}

	gutter := (left_span > 0.0 && r.out_label != nil) ? (18.0 * b.zm) : 0.0
	req_w  := left_span + gutter + r.out_w
	span_w := max(b.visual_inner_w, req_w)
	if r.out_label != nil {
		vc := r.out_col.w > 0.0 ? r.out_col : p.text_primary
		im.DrawList_AddText(
			b.dl,
			{r.row_origin.x + span_w - r.out_w, r.row_origin.y + (row_h - r.font_h) * 0.5},
			im.GetColorU32ImVec4(vc),
			r.out_label,
		)
	}

	im.SetCursorScreenPos(r.row_origin)
	im.Dummy({req_w, row_h})
	b.intrinsic_body_w = max(b.intrinsic_body_w, req_w)
	return r.row_origin.y + row_h * 0.5
}

// Canonical Haati Blueprint Node (`BP_Node`) aliases for visual-scripting / node-canvas graphs.
BP_NODE_HEADER_H               :: NODE_HEADER_H
BP_NODE_PIN_STRIP_H            :: NODE_PIN_STRIP_H
BP_NODE_PAD_X                  :: NODE_PAD_X
BP_NODE_PAD_BOTTOM             :: NODE_PAD_BOTTOM
BP_NODE_PIN_Y                  :: NODE_PIN_Y
BP_Node_Spec                   :: Node_Block_Spec
BP_Node_Ctx                    :: Node_Block_Ctx
BP_Node_Pin_Row_Ctx            :: Node_Pin_Row_Ctx
canvas_bp_node_begin           :: canvas_node_block_begin
canvas_bp_node_note_body_width :: canvas_node_note_body_width
canvas_bp_node_text            :: canvas_node_text
canvas_bp_node_end             :: canvas_node_block_end
canvas_bp_node_section         :: canvas_node_section
canvas_bp_node_kv_with_switch  :: canvas_node_kv_with_switch
canvas_bp_node_pin_row_begin   :: canvas_node_pin_row_begin
canvas_bp_node_pin_row_end     :: canvas_node_pin_row_end
canvas_bp_node_param           :: canvas_node_param
