package window

// Shared 4-edge animated DockSpace drawers (`dock_drawers.odin`).
// Used by BOTH the main editor DockSpace and nested "Inception" DockSpaces
// (e.g. Blueprint Studio's freely dockable Graph / My Blueprint / Details / Code panels).

import "core:fmt"
import "core:math"
import thm "haati:editor/theme"
import "haati:editor/widgets"
import im "haati:external/odin-imgui"

// ImGuiDockNodeFlagsPrivate_DockSpace — required on the DockBuilder root node.
DOCK_NODE_FLAG_DOCKSPACE :: 1 << 10

Dock_Drawer_Edge :: enum int {
	Left   = 0,
	Right  = 1,
	Bottom = 2,
	Top    = 3,
}

DOCK_DRAWER_MIN_COMPACT_X :: f32(48.0)
DOCK_DRAWER_MIN_COMPACT_Y :: f32(36.0)

Dock_Drawer_Anim_State :: struct {
	initialized:   bool,
	is_compact:    bool,
	animating:     bool,
	compact_size:  f32,
	expanded_size: f32,
	current_size:  f32,
}

Dock_Drawer_Edge_Setting :: struct {
	has_state:     bool,
	is_compact:    bool,
	compact_size:  f32,
	expanded_size: f32,
}

// Persistent drawer state for Blueprint Studio's nested DockSpace (saved/loaded via `editor_settings`).
bp_studio_dock_drawers: [4]Dock_Drawer_Anim_State

dock_drawer_apply_settings :: proc(drawers: ^[4]Dock_Drawer_Anim_State, settings: [4]Dock_Drawer_Edge_Setting) {
	if drawers == nil do return
	for i in 0 ..< 4 {
		s := settings[i]
		if !s.has_state do continue
		is_vert := (i == int(Dock_Drawer_Edge.Left) || i == int(Dock_Drawer_Edge.Right))
		min_c := thm.px(DOCK_DRAWER_MIN_COMPACT_X) if is_vert else thm.px(DOCK_DRAWER_MIN_COMPACT_Y)
		drawers[i].is_compact    = s.is_compact
		drawers[i].compact_size  = s.compact_size > 0 ? max(s.compact_size, min_c) : 0
		drawers[i].expanded_size = s.expanded_size > 0 ? max(s.expanded_size, min_c + thm.px(24.0)) : 0
		drawers[i].initialized   = false
		drawers[i].animating     = false
	}
}

dock_drawer_capture_settings :: proc(drawers: ^[4]Dock_Drawer_Anim_State) -> [4]Dock_Drawer_Edge_Setting {
	out: [4]Dock_Drawer_Edge_Setting
	if drawers == nil do return out
	for i in 0 ..< 4 {
		st := drawers[i]
		if st.initialized || st.compact_size > 0 || st.expanded_size > 0 {
			out[i] = Dock_Drawer_Edge_Setting{
				has_state     = true,
				is_compact    = st.is_compact,
				compact_size  = st.compact_size,
				expanded_size = st.expanded_size,
			}
		}
	}
	return out
}

dock_drawer_reset_states :: proc(drawers: ^[4]Dock_Drawer_Anim_State) {
	if drawers == nil do return
	for i in 0 ..< 4 {
		drawers[i].initialized = false
		drawers[i].animating   = false
		drawers[i].is_compact  = false
	}
}

// Pure 2-size drawer state stepper: remembers custom user-dragged compact and expanded sizes,
// enforces a non-zero minimum compact size so panels never vanish completely, and smoothly eases between sizes.
dock_drawer_step_state :: proc(
	st:                 ^Dock_Drawer_Anim_State,
	observed_size:      f32,
	max_avail:          f32,
	is_vertical_edge:   bool,
	dt:                 f32,
	toggle_clicked:     bool,
	is_dragging_resize: bool,
) -> (desired_size: f32, should_apply: bool) {
	if st == nil do return observed_size, false
	min_c := thm.px(DOCK_DRAWER_MIN_COMPACT_X) if is_vertical_edge else thm.px(DOCK_DRAWER_MIN_COMPACT_Y)
	max_sz := max(max_avail * 0.72, min_c + thm.px(40.0))
	def_compact := clamp(thm.px(72.0) if is_vertical_edge else thm.px(54.0), min_c, max_sz)

	init_apply := false
	if !st.initialized {
		st.initialized = true
		if st.compact_size <= 0 {
			st.compact_size = def_compact
		} else {
			st.compact_size = clamp(st.compact_size, min_c, max_sz)
		}
		if st.expanded_size <= 0 {
			st.expanded_size = clamp(max(observed_size, min_c + 60.0), min_c + 24.0, max_sz)
		} else {
			st.expanded_size = clamp(st.expanded_size, min_c + 24.0, max_sz)
		}
		if st.is_compact {
			st.current_size = st.compact_size
			init_apply = observed_size > 0 && abs(observed_size - st.compact_size) > 1.0
		} else {
			st.current_size = clamp(observed_size > 0 ? observed_size : st.expanded_size, min_c, max_sz)
		}
	}

	st.compact_size  = clamp(st.compact_size, min_c, max_sz)
	st.expanded_size = clamp(st.expanded_size, max(st.compact_size + 16.0, min_c + 24.0), max_sz)

	if toggle_clicked {
		if !st.animating && observed_size >= min_c {
			cur_clamped := clamp(observed_size, min_c, max_sz)
			if st.is_compact {
				st.compact_size = cur_clamped
			} else {
				st.expanded_size = cur_clamped
			}
			st.current_size = cur_clamped
		}
		st.is_compact = !st.is_compact
		st.animating = true
	}

	if st.animating {
		if is_dragging_resize && !toggle_clicked {
			st.animating = false
			cur_clamped := clamp(observed_size >= min_c ? observed_size : st.current_size, min_c, max_sz)
			if st.is_compact {
				st.compact_size = cur_clamped
			} else {
				st.expanded_size = cur_clamped
			}
			st.current_size = cur_clamped
			return st.current_size, false
		}
		target := st.compact_size if st.is_compact else st.expanded_size
		step_dt := clamp(dt, 0.001, 0.05)
		alpha := 1.0 - math.exp(-step_dt * 14.0)
		st.current_size = st.current_size + (target - st.current_size) * alpha
		if abs(target - st.current_size) <= 0.75 {
			st.current_size = target
			st.animating = false
		}
		return clamp(st.current_size, min_c, max_sz), true
	}

	if init_apply {
		return clamp(st.current_size, min_c, max_sz), true
	}

	if observed_size > 1.0 && observed_size < min_c - 0.5 && max_avail > min_c * 2.2 {
		st.current_size = min_c
		if st.is_compact {
			st.compact_size = min_c
		}
		return min_c, true
	}

	if observed_size >= min_c && abs(observed_size - st.current_size) > 0.5 {
		cur_clamped := clamp(observed_size, min_c, max_sz)
		if st.is_compact {
			st.compact_size = cur_clamped
		} else {
			st.expanded_size = cur_clamped
		}
		st.current_size = cur_clamped
	}
	return clamp(st.current_size, min_c, max_sz), false
}

@(private = "file")
_dock_node_contains :: proc(node: ^im.DockNode, target_id: im.ID, depth := 0) -> bool {
	if node == nil || depth > 12 do return false
	if node.ID_ == target_id do return true
	return _dock_node_contains(node.ChildNodes[0], target_id, depth + 1) ||
	       _dock_node_contains(node.ChildNodes[1], target_id, depth + 1)
}

@(private = "file")
_dock_find_largest_leaf :: proc(node: ^im.DockNode, depth := 0) -> ^im.DockNode {
	if node == nil || depth > 12 do return nil
	if node.ChildNodes[0] == nil && node.ChildNodes[1] == nil {
		return node
	}
	l0 := _dock_find_largest_leaf(node.ChildNodes[0], depth + 1)
	l1 := _dock_find_largest_leaf(node.ChildNodes[1], depth + 1)
	if l0 == nil do return l1
	if l1 == nil do return l0
	a0 := l0.Size.x * l0.Size.y
	a1 := l1.Size.x * l1.Size.y
	return a0 >= a1 ? l0 : l1
}

// Draws animated 2-size pull-tab drawer handles along the active Left/Right/Bottom/Top
// docked edges surrounding `dockspace_id`'s central node. Works on both the main editor
// dockspace and nested studio dockspaces (Blueprint Studio, Material Editor, etc.).
// Set `bring_to_front = true` for nested dockspaces inside normal focusable host windows
// so handles stay visible above the studio's docked panels (while automatically yielding to popups).
dock_draw_drawer_handles :: proc(
	dockspace_id:     im.ID,
	dock_size:        im.Vec2,
	drawers:          ^[4]Dock_Drawer_Anim_State,
	id_prefix:        string = "dock",
	host_viewport_id: im.ID = 0,
	bring_to_front:   bool = false,
) {
	if drawers == nil || dockspace_id == 0 do return
	if dock_size.x < 180.0 || dock_size.y < 140.0 do return
	root := im.DockBuilderGetNode(dockspace_id)
	if root == nil do return
	central := im.DockBuilderGetCentralNode(dockspace_id)
	if central == nil || root.ID_ == central.ID_ {
		// Fallback when a nested dockspace was reloaded from imgui.ini without CentralNode bit:
		// pick the largest leaf split so Left/Right/Bottom/Top drawer handles still appear!
		central = _dock_find_largest_leaf(root)
	}
	if central == nil || root.ID_ == central.ID_ do return

	edge_nodes:    [4]^im.DockNode
	parent_nodes:  [4]^im.DockNode
	sibling_nodes: [4]^im.DockNode

	cur := root
	for step := 0; step < 8 && cur != nil && cur.ID_ != central.ID_; step += 1 {
		c0 := cur.ChildNodes[0]
		c1 := cur.ChildNodes[1]
		if c0 == nil || c1 == nil do break
		c0_center := _dock_node_contains(c0, central.ID_)
		c1_center := !c0_center && _dock_node_contains(c1, central.ID_)
		if !c0_center && !c1_center do break

		if cur.SplitAxis == .X {
			if c1_center {
				if edge_nodes[int(Dock_Drawer_Edge.Left)] == nil {
					edge_nodes[int(Dock_Drawer_Edge.Left)]    = c0
					parent_nodes[int(Dock_Drawer_Edge.Left)]  = cur
					sibling_nodes[int(Dock_Drawer_Edge.Left)] = c1
				}
				cur = c1
			} else {
				if edge_nodes[int(Dock_Drawer_Edge.Right)] == nil {
					edge_nodes[int(Dock_Drawer_Edge.Right)]    = c1
					parent_nodes[int(Dock_Drawer_Edge.Right)]  = cur
					sibling_nodes[int(Dock_Drawer_Edge.Right)] = c0
				}
				cur = c0
			}
		} else if cur.SplitAxis == .Y {
			if c1_center {
				if edge_nodes[int(Dock_Drawer_Edge.Top)] == nil {
					edge_nodes[int(Dock_Drawer_Edge.Top)]    = c0
					parent_nodes[int(Dock_Drawer_Edge.Top)]  = cur
					sibling_nodes[int(Dock_Drawer_Edge.Top)] = c1
				}
				cur = c1
			} else {
				if edge_nodes[int(Dock_Drawer_Edge.Bottom)] == nil {
					edge_nodes[int(Dock_Drawer_Edge.Bottom)]    = c1
					parent_nodes[int(Dock_Drawer_Edge.Bottom)]  = cur
					sibling_nodes[int(Dock_Drawer_Edge.Bottom)] = c0
				}
				cur = c0
			}
		} else {
			break
		}
	}

	dt := im.GetIO().DeltaTime
	dragging := im.IsMouseDragging(.Left, 1.0)
	vp_id := host_viewport_id != 0 ? host_viewport_id : im.GetMainViewport().ID_
	sep := im.GetStyle().DockingSeparatorSize
	btn_flags := im.WindowFlags{.NoTitleBar, .NoResize, .NoMove, .NoScrollbar, .NoSavedSettings, .NoDocking, .NoBackground, .NoFocusOnAppearing}

	for ei in 0 ..< 4 {
		en := edge_nodes[ei]
		par := parent_nodes[ei]
		sib := sibling_nodes[ei]
		if en == nil || par == nil || sib == nil do continue
		if en.Size.x < 8.0 || en.Size.y < 8.0 do continue

		edge := Dock_Drawer_Edge(ei)
		is_vert := (edge == .Left || edge == .Right)
		observed := en.Size.x if is_vert else en.Size.y
		max_avail := max(par.Size.x if is_vert else par.Size.y, observed + (sib.Size.x if is_vert else sib.Size.y))

		st := &drawers[ei]
		btn_w: f32 = thm.px(widgets.SHELF_TAB_THICKNESS) if is_vert else thm.px(widgets.SHELF_TAB_LENGTH)
		btn_h: f32 = thm.px(widgets.SHELF_TAB_LENGTH) if is_vert else thm.px(widgets.SHELF_TAB_THICKNESS)
		win_pos: im.Vec2
		switch edge {
		case .Left:
			win_pos = {en.Pos.x + en.Size.x - btn_w - 2.0, en.Pos.y + (en.Size.y - btn_h) * 0.5}
		case .Right:
			win_pos = {en.Pos.x + 2.0, en.Pos.y + (en.Size.y - btn_h) * 0.5}
		case .Bottom:
			win_pos = {en.Pos.x + (en.Size.x - btn_w) * 0.5, en.Pos.y + 2.0}
		case .Top:
			win_pos = {en.Pos.x + (en.Size.x - btn_w) * 0.5, en.Pos.y + en.Size.y - btn_h - 2.0}
		}

		win_id := fmt.ctprintf("##%s_drawer_handle_%d", id_prefix, ei)
		clicked := false
		im.SetNextWindowViewport(vp_id)
		im.SetNextWindowPos(win_pos, .Always, {0, 0})
		im.SetNextWindowSize({btn_w, btn_h}, .Always)
		im.PushStyleVarImVec2(.WindowPadding, {0, 0})
		im.PushStyleVar(.WindowBorderSize, 0)
		im.PushStyleVarImVec2(.WindowMinSize, {btn_w, btn_h})
		if im.Begin(win_id, nil, btn_flags) {
			if bring_to_front && !im.IsPopupOpen("", im.PopupFlags_AnyPopupId) {
				if cw := im.GetCurrentWindow(); cw != nil {
					im.BringWindowToDisplayFront(cw)
				}
			}
			tip := cstring(st.is_compact \
				? "Expand drawer (restores your custom dragged size; drag border to resize compact bar)" \
				: "Collapse drawer to compact bar (drag border in either mode to customize its size)")
			clicked = widgets.shelf_pull_tab(win_id, widgets.Shelf_Edge(ei), st.is_compact, win_pos, tip)
		}
		im.End()
		im.PopStyleVar(3)

		desired, should_apply := dock_drawer_step_state(st, observed, max_avail, is_vert, dt, clicked, dragging)
		if should_apply {
			if is_vert {
				sib_w := max(max_avail - desired - sep, 120.0)
				im.DockBuilderSetNodeSize(en.ID_, {desired, en.Size.y})
				im.DockBuilderSetNodeSize(sib.ID_, {sib_w, sib.Size.y})
				en.SizeRef.x  = desired
				sib.SizeRef.x = sib_w
			} else {
				sib_h := max(max_avail - desired - sep, 120.0)
				im.DockBuilderSetNodeSize(en.ID_, {en.Size.x, desired})
				im.DockBuilderSetNodeSize(sib.ID_, {sib.Size.x, sib_h})
				en.SizeRef.y  = desired
				sib.SizeRef.y = sib_h
			}
		}
	}
}
