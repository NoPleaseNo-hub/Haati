package widgets

// Shared cursor-anchored scroll-zoom helpers for every scrollable UI surface
// (windows, lists, trees, tables, code panes, and reflowing thumbnail grids).
//
// Invariant: when zoom changes from `old_scale` to `new_scale` via Ctrl+Wheel,
// the content point directly beneath the mouse cursor stays visually fixed:
//   content_under_cursor = (old_scroll + cursor_rel) / old_scale
//   new_scroll           = max(0, content_under_cursor * new_scale - cursor_rel)

import "core:math"
import im "haati:external/odin-imgui"

// Pure math for 1D cursor-anchored scroll zoom.
// `cursor_rel` is the mouse coordinate relative to the scroll viewport origin.
compute_mouse_anchored_scroll :: proc(
	old_scroll:      f32,
	cursor_rel:      f32,
	old_scale:       f32,
	new_scale:       f32,
	viewport_extent: f32 = 0,
) -> f32 {
	if old_scale <= 1e-4 || new_scale <= 1e-4 do return max(old_scroll, 0)
	rel := cursor_rel
	if viewport_extent > 0 {
		rel = clamp(rel, 0, viewport_extent)
	} else {
		rel = max(rel, 0)
	}
	ratio := new_scale / old_scale
	return max((old_scroll + rel) * ratio - rel, 0)
}

// Pure math for wrapped tile-grid cursor-anchored scroll zoom when changing tile
// size alters column count (`old_cols -> new_cols`) and row pitch.
// Identifies the exact item index beneath `(cursor_rel_x, cursor_rel_y)` before
// reflow, then scrolls so that same item stays pinned at `cursor_rel_y` after reflow.
compute_grid_reflow_anchored_scroll :: proc(
	old_scroll_y:  f32,
	cursor_rel_x:  f32,
	cursor_rel_y:  f32,
	old_cols:      int,
	old_col_pitch: f32,
	old_row_pitch: f32,
	new_cols:      int,
	new_row_pitch: f32,
	total_items:   int,
) -> f32 {
	if old_cols <= 0 || new_cols <= 0 || old_col_pitch <= 1e-4 || old_row_pitch <= 1e-4 || new_row_pitch <= 1e-4 {
		return max(old_scroll_y, 0)
	}
	cy := max(cursor_rel_y, 0)
	cx := max(cursor_rel_x, 0)
	content_y := max(old_scroll_y + cy, 0)
	old_row := int(math.floor(content_y / old_row_pitch))
	old_col := clamp(int(math.floor(cx / old_col_pitch)), 0, old_cols - 1)
	frac_y  := (content_y / old_row_pitch) - f32(old_row)
	item_idx := old_row * old_cols + old_col
	if total_items > 0 {
		item_idx = clamp(item_idx, 0, total_items - 1)
	}
	new_row := item_idx / new_cols
	new_content_y := (f32(new_row) + frac_y) * new_row_pitch
	return max(new_content_y - cy, 0)
}

// Anchors the current ImGui window/child's scroll offset under the mouse cursor
// when its content scale changes from `old_scale` to `new_scale`.
apply_mouse_anchored_scroll_zoom :: proc(
	old_scale: f32,
	new_scale: f32,
	anchor_x := false,
) {
	if abs(new_scale - old_scale) <= 1e-5 || old_scale <= 1e-4 || new_scale <= 1e-4 do return
	wpos := im.GetWindowPos()
	wsz  := im.GetWindowSize()
	mpos := im.GetIO().MousePos
	if im.GetScrollMaxY() > 0 || im.GetScrollY() > 0 {
		rel_y := clamp(mpos.y - wpos.y, 0, max(wsz.y, 1))
		im.SetScrollY(compute_mouse_anchored_scroll(im.GetScrollY(), rel_y, old_scale, new_scale, wsz.y))
	}
	if anchor_x && (im.GetScrollMaxX() > 0 || im.GetScrollX() > 0) {
		rel_x := clamp(mpos.x - wpos.x, 0, max(wsz.x, 1))
		im.SetScrollX(compute_mouse_anchored_scroll(im.GetScrollX(), rel_x, old_scale, new_scale, wsz.x))
	}
}

// Nested-child propagation scope so scrollable sub-panes inside a zoomed parent
// window can anchor their own scrollbar in one line without threading parameters.
Scroll_Zoom_Step_Scope :: struct {
	prev_old:     f32,
	prev_new:     f32,
	prev_changed: bool,
}

@(private = "file") _active_zoom_old:     f32 = 1.0
@(private = "file") _active_zoom_new:     f32 = 1.0
@(private = "file") _active_zoom_changed: bool = false

scroll_zoom_push_step :: proc(old_scale, new_scale: f32) -> (s: Scroll_Zoom_Step_Scope) {
	s = {
		prev_old     = _active_zoom_old,
		prev_new     = _active_zoom_new,
		prev_changed = _active_zoom_changed,
	}
	if abs(new_scale - old_scale) > 1e-5 && old_scale > 1e-4 && new_scale > 1e-4 {
		_active_zoom_old     = old_scale
		_active_zoom_new     = new_scale
		_active_zoom_changed = true
	} else {
		_active_zoom_changed = false
	}
	return s
}

scroll_zoom_pop_step :: proc(s: Scroll_Zoom_Step_Scope) {
	_active_zoom_old     = s.prev_old
	_active_zoom_new     = s.prev_new
	_active_zoom_changed = s.prev_changed
}

// Call inside any nested scrollable child or table to anchor its scroll under the
// mouse when the enclosing zoomed window just changed scale this frame.
apply_pending_scroll_zoom_if_hovered :: proc(anchor_x := false) {
	if !_active_zoom_changed do return
	if im.IsWindowHovered(im.HoveredFlags_AllowWhenBlockedByActiveItem) {
		apply_mouse_anchored_scroll_zoom(_active_zoom_old, _active_zoom_new, anchor_x)
	}
}
