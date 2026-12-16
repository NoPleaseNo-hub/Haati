package widgets

// Shared collapsible side-shelf chrome: deterministic 0 <-> expanded state
// stepper plus a high-contrast pull tab so side panels retract cleanly and stay
// unmistakable against dark docks.

import "core:math"
import im "haati:external/odin-imgui"
import icons "haati:editor/icons"
import thm "haati:editor/theme"

Shelf_Edge :: enum int {
	Left   = 0,
	Right  = 1,
	Bottom = 2,
	Top    = 3,
}

Shelf_State :: struct {
	initialized:   bool,
	collapsed:     bool,
	animating:     bool,
	expanded_size: f32,
	current_size:  f32,
}

SHELF_TAB_THICKNESS :: f32(22.0)
SHELF_TAB_LENGTH    :: f32(58.0)

// Steps a 0 <-> expanded panel shelf width/height and preserves the user's
// last dragged expanded size across collapse/expand cycles.
shelf_step_size :: proc(
	st:               ^Shelf_State,
	default_expanded: f32,
	min_expanded:     f32,
	max_expanded:     f32,
	dt:               f32,
	toggle_clicked:   bool,
) -> f32 {
	if st == nil do return default_expanded
	max_e := max(max_expanded, min_expanded)
	if !st.initialized {
		st.initialized = true
		if st.expanded_size <= 0 {
			st.expanded_size = clamp(default_expanded, min_expanded, max_e)
		} else {
			st.expanded_size = clamp(st.expanded_size, min_expanded, max_e)
		}
		st.current_size = 0.0 if st.collapsed else st.expanded_size
	} else if !st.collapsed && !st.animating {
		st.expanded_size = clamp(st.expanded_size > 0 ? st.expanded_size : default_expanded, min_expanded, max_e)
	}

	if toggle_clicked {
		if !st.collapsed && st.current_size >= min_expanded {
			st.expanded_size = clamp(st.current_size, min_expanded, max_e)
		}
		st.collapsed = !st.collapsed
		st.animating = true
	}

	if st.animating {
		target := f32(0.0) if st.collapsed else clamp(st.expanded_size, min_expanded, max_e)
		step_dt := clamp(dt, 0.001, 0.05)
		alpha := 1.0 - math.exp(-step_dt * 16.0)
		st.current_size = st.current_size + (target - st.current_size) * alpha
		if abs(target - st.current_size) <= 0.75 {
			st.current_size = target
			st.animating = false
		}
		return max(st.current_size, 0.0)
	}

	if st.collapsed {
		st.current_size = 0.0
	} else {
		st.expanded_size = clamp(st.expanded_size, min_expanded, max_e)
		st.current_size = st.expanded_size
	}
	return st.current_size
}

@(private = "file")
_shelf_chevron :: #force_inline proc(edge: Shelf_Edge, collapsed: bool) -> cstring {
	switch edge {
	case .Left:
		return icons.ICON_MD_CHEVRON_RIGHT if collapsed else icons.ICON_MD_CHEVRON_LEFT
	case .Right:
		return icons.ICON_MD_CHEVRON_LEFT if collapsed else icons.ICON_MD_CHEVRON_RIGHT
	case .Bottom:
		return icons.ICON_MD_EXPAND_LESS if collapsed else icons.ICON_MD_EXPAND_MORE
	case .Top:
		return icons.ICON_MD_EXPAND_MORE if collapsed else icons.ICON_MD_EXPAND_LESS
	}
	return icons.ICON_MD_CHEVRON_RIGHT
}

// Draws an interactive rounded pull-tab at screen `pos` with accent-tinted
// fill, crisp border, grip bars, and centered directional chevron.
shelf_pull_tab :: proc(
	id:           cstring,
	edge:         Shelf_Edge,
	collapsed:    bool,
	pos:          im.Vec2,
	tooltip_text: cstring = "",
) -> bool {
	is_vert := edge == .Left || edge == .Right
	t_thick := thm.px(SHELF_TAB_THICKNESS)
	t_len   := thm.px(SHELF_TAB_LENGTH)
	sz := im.Vec2{t_thick, t_len} if is_vert else im.Vec2{t_len, t_thick}

	im.SetCursorScreenPos(pos)
	clicked := im.InvisibleButton(id, sz)
	hovered := im.IsItemHovered()
	active := im.IsItemActive()
	if hovered {
		im.SetMouseCursor(.Hand)
	}
	if tooltip_text != nil && len(string(tooltip_text)) > 0 {
		tooltip(tooltip_text)
	}

	p := thm.palette()
	fill_t := f32(0.72) if active else (f32(0.50) if hovered else (f32(0.34) if collapsed else f32(0.22)))
	fill_col := thm.lerp_col(p.bg_elevated, p.accent, fill_t)
	fill_col.w = 0.96
	border_col := thm.with_alpha(p.accent, hovered || active ? 1.0 : 0.72)
	text_col := im.Vec4{1, 1, 1, 1} if (hovered || active) else p.text_primary
	grip_col := thm.with_alpha(p.text_secondary, hovered || active ? 0.92 : 0.65)

	dl := im.GetWindowDrawList()
	pmax := im.Vec2{pos.x + sz.x, pos.y + sz.y}
	im.DrawList_AddRectFilled(dl, pos, pmax, im.GetColorU32ImVec4(fill_col), 6.0)
	im.DrawList_AddRect(dl, pos, pmax, im.GetColorU32ImVec4(border_col), 6.0, 1.25)

	cx := pos.x + sz.x * 0.5
	cy := pos.y + sz.y * 0.5
	if is_vert {
		for sgn in ([2]f32{-1.0, 1.0}) {
			gy := cy + sgn * 16.0
			im.DrawList_AddLine(dl, {cx - 4.0, gy}, {cx + 4.0, gy}, im.GetColorU32ImVec4(grip_col), 1.5)
			im.DrawList_AddLine(dl, {cx - 3.0, gy + sgn * 3.0}, {cx + 3.0, gy + sgn * 3.0}, im.GetColorU32ImVec4(grip_col), 1.25)
		}
	} else {
		for sgn in ([2]f32{-1.0, 1.0}) {
			gx := cx + sgn * 16.0
			im.DrawList_AddLine(dl, {gx, cy - 4.0}, {gx, cy + 4.0}, im.GetColorU32ImVec4(grip_col), 1.5)
			im.DrawList_AddLine(dl, {gx + sgn * 3.0, cy - 3.0}, {gx + sgn * 3.0, cy + 3.0}, im.GetColorU32ImVec4(grip_col), 1.25)
		}
	}

	glyph := _shelf_chevron(edge, collapsed)
	glyph_sz := im.CalcTextSize(glyph)
	text_pos := im.Vec2{cx - glyph_sz.x * 0.5, cy - glyph_sz.y * 0.5}
	im.DrawList_AddText(dl, text_pos, im.GetColorU32ImVec4(text_col), glyph)

	return clicked
}

// Inline vertical shelf strip (`SHELF_TAB_THICKNESS` x `height`) placing a centered pull tab.
shelf_pull_tab_strip :: proc(
	id:           cstring,
	edge:         Shelf_Edge,
	collapsed:    bool,
	height:       f32,
	tooltip_text: cstring = "",
) -> bool {
	t_thick := thm.px(SHELF_TAB_THICKNESS)
	t_len   := thm.px(SHELF_TAB_LENGTH)
	h := max(height, t_len + 4.0)
	pos := im.GetCursorScreenPos()
	im.BeginGroup()
	im.PushStyleVarImVec2(.ItemSpacing, {0, 0})
	im.Dummy({t_thick, h})
	im.PopStyleVar()

	p := thm.palette()
	dl := im.GetWindowDrawList()
	mid_x := pos.x + t_thick * 0.5
	im.DrawList_AddLine(dl, {mid_x, pos.y + 4.0}, {mid_x, pos.y + h - 4.0}, im.GetColorU32ImVec4(thm.with_alpha(p.border_subtle, 0.55)), 1.0)

	tab_pos := im.Vec2{pos.x, pos.y + max((h - t_len) * 0.5, 2.0)}
	clicked := shelf_pull_tab(id, edge, collapsed, tab_pos, tooltip_text)
	im.EndGroup()
	return clicked
}
