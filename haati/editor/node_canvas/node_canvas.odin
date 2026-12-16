package node_canvas

// Shared node-graph canvas (docs/PlayableGraph.md, Graph UI) — an editor
// subpackage like inspector/menu/undo, so package editors can draw with it:
// pan/zoom grid,
// node chrome with ports, bezier edge routing, node dragging and selection.
// Strictly presentation and interaction — no document model. Each client
// (the PlayableGraph visualizer today; Controller/ShaderGraph/VfxGraph
// canvases later) supplies node content, port meaning and what happens on
// edit. The first client is read-only, so ports render but do not interact —
// marquee selection and edit undo arrive with the first editing client.
//
// Coordinates: nodes live in CANVAS units (zoom-independent). screen =
// origin + (p + pan) * zoom. Client code converts through canvas_to_screen
// and the port helpers so pan/zoom stays the canvas's business.
//
// A node's body is a list of ROWS, each a label and a value, the same shape a
// property row has everywhere else in the editor. A row can carry an input
// port, so an edge lands on the row it feeds rather than at some fraction of
// the node's height — that is what makes a mixer with six inputs readable.

import "base:runtime"
import "core:fmt"
import "core:math"
import im "haati:external/odin-imgui"
import "haati:editor/icons"
import thm "haati:editor/theme"
import widgets "haati:editor/widgets"
import "haati:engine"

global_wire_style: Canvas_Wire_Style = .Electronic_45
on_global_wire_style_changed: proc(style: Canvas_Wire_Style)

set_global_wire_style :: proc(style: Canvas_Wire_Style, notify := true) {
	global_wire_style = style
	if notify && on_global_wire_style_changed != nil {
		on_global_wire_style_changed(style)
	}
}

draw_wire_style_combo :: proc(id: cstring = "##nc_global_wire_style", width: f32 = 152.0) -> bool {
	names := [5]cstring{"Wires: Smooth Bezier", "Wires: 45° Electronic", "Wires: Electric", "Wires: 90° Orthogonal", "Wires: 75° Electronic"}
	cur := clamp(i32(global_wire_style), 0, 4)
	im.SetNextItemWidth(width)
	changed := false
	if im.BeginCombo(id, names[cur]) {
		for nm, idx in names {
			if im.Selectable(nm, i32(idx) == cur) {
				set_global_wire_style(Canvas_Wire_Style(idx), true)
				changed = true
			}
		}
		im.EndCombo()
	}
	widgets.tooltip("Global Graph Wire Routing Style (persisted and synchronized across Gameplay, Anim, VFX, Material Shader & Audio graphs)")
	return changed
}

CANVAS_NODE_W :: f32(184) // node width, canvas units
CANVAS_HEADER_H :: f32(24) // node title bar
CANVAS_ROW_H :: f32(18) // one body row
CANVAS_PAD :: f32(7) // body inset, all four sides
CANVAS_PORT_R :: f32(4.5) // port dot radius
CANVAS_GRID :: f32(28)
CANVAS_GRID_MAJOR :: 4 // every Nth grid line draws brighter
CANVAS_ZOOM_MIN :: f32(0.15)
CANVAS_ZOOM_MAX :: f32(4.0)
CANVAS_ZOOM_WHEEL_FACTOR :: f32(1.15)
CANVAS_MAX_COMMENTS :: 32

// Port hues by what flows through them, so an edge says what it carries
// without following it to both ends.
PORT_POSE :: im.Vec4{0.56, 0.78, 0.44, 1}
PORT_VALUE :: im.Vec4{0.87, 0.44, 0.47, 1}

// Shared wire routing style used by Gameplay Blueprint, AnimGraph, VFX, Material, and Audio canvases.
Canvas_Wire_Style :: enum {
	Smooth_Bezier,
	Electronic_45,
	Electric_Jagged,
	Orthogonal_90,
	Electronic_75,
}

// Screen-space (or canvas-space) node card AABB obstacle for 2D wire routing avoidance.
Canvas_Obstacle_Rect :: struct {
	min:     im.Vec2,
	max:     im.Vec2,
	node_id: int,
}

// Fixed-capacity routed wire polyline (zero heap allocations per wire).
Canvas_Wire_Route :: struct {
	pts:   [16]im.Vec2,
	count: int,
}

// One body row. `value` is right-aligned in the value column, `label` left in
// the label column. `port` gives the row an input dot on the left edge.
Canvas_Row :: struct {
	label: cstring,
	value: cstring,
	port:  bool,
	col:   im.Vec4, // port hue; zero alpha takes PORT_POSE
}

// Interactive Comment Box frame stored directly on a `Node_Canvas`.
Canvas_Comment_Box :: struct {
	active:    bool,
	pos:       im.Vec2,
	size:      im.Vec2,
	color:     im.Vec4,
	title_buf: [64]u8,
}

Node_Canvas :: struct {
	pan:                   im.Vec2, // canvas-unit offset of the origin
	zoom:                  f32,
	sel:                   int, // primary selected node id, -1 = none
	selected_ids:          map[int]bool, // unbounded multi-selection set (runtime.default_allocator)
	marquee_active:        bool,
	marquee_start:         im.Vec2,
	marquee_end:           im.Vec2,
	ctx_hovered_id:        int, // node id right-clicked for context menu (-1 = empty canvas)
	ctx_handled:           bool,
	suppress_node_drag:    bool, // set by pin-wiring clients so dragging a port never drags the node card
	rmb_pressed_in_canvas: bool,
	rmb_pressed_node_id:   int,
	rmb_pan_travel:        f32,
	wire_style:            Canvas_Wire_Style,
	lock_local_wire_style: bool,
	default_collapsed:     bool, // bulk collapse default toggled by `canvas_set_all_collapsed`
	collapsed_ids:         map[int]bool, // per-node collapse overrides (unbounded ids)
	node_sizes:            map[int]im.Vec2, // live measured canvas-unit sizes (unbounded ids)
	comments:              [CANVAS_MAX_COMMENTS]Canvas_Comment_Box,

	// Per-frame, set by canvas_begin.
	origin: im.Vec2, // screen top-left of the canvas rect
	size:   im.Vec2,
}

canvas_init :: proc(cv: ^Node_Canvas) {
	cv.zoom = 1
	cv.sel = -1
	clear(&cv.selected_ids)
	cv.marquee_active = false
	cv.ctx_hovered_id = -1
	cv.rmb_pressed_in_canvas = false
	cv.rmb_pressed_node_id = -1
	cv.rmb_pan_travel = 0
	cv.default_collapsed = false
	clear(&cv.collapsed_ids)
	clear(&cv.node_sizes)
}

canvas_destroy :: proc(cv: ^Node_Canvas) {
	if cv == nil do return
	delete(cv.selected_ids)
	delete(cv.collapsed_ids)
	delete(cv.node_sizes)
	cv.selected_ids  = nil
	cv.collapsed_ids = nil
	cv.node_sizes    = nil
}

canvas_get_node_size :: proc(cv: ^Node_Canvas, id: int, fallback: im.Vec2 = {CANVAS_NODE_W, 96}) -> im.Vec2 {
	if cv != nil && id >= 0 && cv.node_sizes != nil {
		if sz, ok := cv.node_sizes[id]; ok && sz.x > 1.0 && sz.y > 1.0 {
			return sz
		}
	}
	return fallback
}

canvas_set_node_size :: proc(cv: ^Node_Canvas, id: int, sz_canvas: im.Vec2) {
	if cv == nil || id < 0 do return
	if cv.node_sizes == nil {
		cv.node_sizes = make(map[int]im.Vec2, 32, runtime.default_allocator())
	}
	cv.node_sizes[id] = sz_canvas
}

canvas_is_collapsed :: proc(cv: ^Node_Canvas, id: int) -> bool {
	if cv == nil || id < 0 do return false
	if cv.collapsed_ids != nil {
		if collapsed, ok := cv.collapsed_ids[id]; ok {
			return collapsed
		}
	}
	return cv.default_collapsed
}

canvas_set_collapsed :: proc(cv: ^Node_Canvas, id: int, collapsed: bool) {
	if cv == nil || id < 0 do return
	if collapsed == cv.default_collapsed {
		if cv.collapsed_ids != nil {
			delete_key(&cv.collapsed_ids, id)
		}
		return
	}
	if cv.collapsed_ids == nil {
		cv.collapsed_ids = make(map[int]bool, 16, runtime.default_allocator())
	}
	cv.collapsed_ids[id] = collapsed
}

canvas_set_all_collapsed :: proc(cv: ^Node_Canvas, collapsed: bool) {
	if cv == nil do return
	cv.default_collapsed = collapsed
	clear(&cv.collapsed_ids)
}

canvas_is_selected :: proc(cv: ^Node_Canvas, id: int) -> bool {
	if cv == nil do return false
	if cv.sel == id do return true
	if id >= 0 && cv.selected_ids != nil {
		return cv.selected_ids[id] or_else false
	}
	return false
}

canvas_set_selected :: proc(cv: ^Node_Canvas, id: int, selected: bool) {
	if cv == nil do return
	if id >= 0 {
		if selected {
			if cv.selected_ids == nil {
				cv.selected_ids = make(map[int]bool, 16, runtime.default_allocator())
			}
			cv.selected_ids[id] = true
			cv.sel = id
		} else {
			if cv.selected_ids != nil {
				delete_key(&cv.selected_ids, id)
			}
			if cv.sel == id do cv.sel = -1
		}
	} else if !selected && cv.sel == id {
		cv.sel = -1
	}
}

canvas_clear_selection :: proc(cv: ^Node_Canvas) {
	if cv == nil do return
	cv.sel = -1
	clear(&cv.selected_ids)
}

CANVAS_COMMENT_ID_BASE :: 0x4000_0000

canvas_selected_count :: proc(cv: ^Node_Canvas) -> int {
	if cv == nil do return 0
	cnt := 0
	if cv.selected_ids != nil {
		for _, sel in cv.selected_ids {
			if sel do cnt += 1
		}
	}
	if cnt == 0 && cv.sel >= 0 && cv.sel < CANVAS_COMMENT_ID_BASE {
		return 1
	}
	return cnt
}

canvas_to_screen :: proc(cv: ^Node_Canvas, p: im.Vec2) -> im.Vec2 {
	return cv.origin + (p + cv.pan) * cv.zoom
}

canvas_node_size :: proc(n_rows: int) -> im.Vec2 {
	return im.Vec2{CANVAS_NODE_W, CANVAS_HEADER_H + CANVAS_PAD * 2 + f32(n_rows) * CANVAS_ROW_H}
}

// Dynamically measures the unscaled canvas-unit size needed so neither `title` nor any
// `label + gutter + value` row ever clips or overlaps.
canvas_measure_node_size :: proc(title: cstring, rows: []Canvas_Row) -> im.Vec2 {
	req_w := CANVAS_NODE_W
	if title != nil {
		req_w = max(req_w, im.CalcTextSize(title).x + CANVAS_PAD * 2 + 12.0)
	}
	for row in rows {
		lw: f32 = row.label != nil ? im.CalcTextSize(row.label).x : 0.0
		vw: f32 = row.value != nil ? im.CalcTextSize(row.value).x : 0.0
		gutter: f32 = (row.label != nil && row.value != nil) ? 20.0 : 0.0
		req_w = max(req_w, lw + gutter + vw + CANVAS_PAD * 2 + 8.0)
	}
	return im.Vec2{req_w, CANVAS_HEADER_H + CANVAS_PAD * 2 + f32(len(rows)) * CANVAS_ROW_H}
}

// Centre of row `i`, in canvas units from the node's top-left.
@(private = "file")
_row_y :: proc(i: int) -> f32 {
	return CANVAS_HEADER_H + CANVAS_PAD + f32(i) * CANVAS_ROW_H + CANVAS_ROW_H * 0.5
}

// Input port of row `row`, on the node's left edge (screen coords).
canvas_port_in :: proc(cv: ^Node_Canvas, pos: im.Vec2, row: int) -> im.Vec2 {
	return canvas_to_screen(cv, im.Vec2{pos.x, pos.y + _row_y(row)})
}

// The output port on the node's right edge, on row `row` (screen coords).
// When `node_id >= 0`, uses that node's dynamically measured canvas width instead of `CANVAS_NODE_W`.
canvas_port_out :: proc(cv: ^Node_Canvas, pos: im.Vec2, row: int = 0, node_id: int = -1) -> im.Vec2 {
	w := CANVAS_NODE_W
	if node_id >= 0 {
		w = canvas_get_node_size(cv, node_id, {CANVAS_NODE_W, 96}).x
	}
	return canvas_to_screen(cv, im.Vec2{pos.x + w, pos.y + _row_y(row)})
}

// Child region + grid. Draw edges, then nodes, then canvas_end. The
// background pan surface is submitted by canvas_end: overlapping imgui items
// go to the FIRST submitted one, so the node buttons (submitted between
// begin and end) win their clicks and the background takes the rest.
canvas_begin :: proc(cv: ^Node_Canvas, id: cstring) -> bool {
	if cv.zoom == 0 do canvas_init(cv)
	if !cv.lock_local_wire_style {
		cv.wire_style = global_wire_style
	}
	// No window padding: the canvas IS the child's whole rect. With the default
	// padding the content region is inset, so the surface and the grid stop
	// short of the border and the panel colour shows through as a frame.
	im.PushStyleVarImVec2(.WindowPadding, im.Vec2{0, 0})
	open := im.BeginChild(id, im.Vec2{0, 0}, {.Borders}, {.NoScrollbar, .NoScrollWithMouse})
	im.PopStyleVar()
	if !open {
		im.EndChild()
		return false
	}
	cv.origin = im.GetCursorScreenPos()
	cv.size = im.GetContentRegionAvail()
	cv.ctx_handled = false
	if cv.size.x < 1 || cv.size.y < 1 {
		return true
	}

	// Track cumulative Right-Mouse travel across the gesture so holding RMB to pan
	// NEVER pops open the right-click menu on release (even if cursor slows down at the end).
	io := im.GetIO()
	in_rect := io.MousePos.x >= cv.origin.x && io.MousePos.x <= cv.origin.x + cv.size.x &&
	           io.MousePos.y >= cv.origin.y && io.MousePos.y <= cv.origin.y + cv.size.y
	if im.IsMouseClicked(.Right) && in_rect && im.IsWindowHovered(im.HoveredFlags_ChildWindows) {
		cv.rmb_pressed_in_canvas = true
		cv.rmb_pressed_node_id   = -1
		cv.rmb_pan_travel        = 0
	}
	if cv.rmb_pressed_in_canvas && im.IsMouseDown(.Right) {
		cv.rmb_pan_travel += math.hypot(io.MouseDelta.x, io.MouseDelta.y)
	}

	dl := im.GetWindowDrawList()
	canvas_draw_grid_surface(dl, cv.origin, cv.origin + cv.size, cv.pan, cv.zoom)
	return true
}

// Shared clean canvas surface + pan-pinned minor/major grid used by both Node_Canvas and Material Graph Editor.
canvas_draw_grid_surface :: proc(dl: ^im.DrawList, c_min, c_max, pan: im.Vec2, zoom: f32 = 1.0) {
	sz := c_max - c_min
	if sz.x < 1 || sz.y < 1 do return

	p := thm.palette()

	// Recessed canvas backdrop so elevated node cards lift cleanly in both dark and light themes.
	im.DrawList_AddRectFilled(dl, c_min, c_max, im.GetColorU32ImVec4(p.bg_canvas))

	// Grid, offset with the pan so it reads as a surface. Minor grid hairlines smoothly
	// fade out across zoom in [0.35, 0.65] so zooming out stays crisp with zero moiré clutter.
	minor_fade := clamp((zoom - 0.35) / 0.30, f32(0.0), f32(1.0))
	draw_minor := minor_fade > 0.02
	minor := im.GetColorU32ImVec4(thm.with_alpha(p.border_subtle, (p.is_light ? 0.52 : 0.38) * minor_fade))
	major := im.GetColorU32ImVec4(thm.with_alpha(p.border_strong, p.is_light ? 0.65 : 0.52))
	sp := CANVAS_GRID * max(zoom, 0.1)
	for x := math.mod(pan.x * zoom, sp); x < sz.x; x += sp {
		if x < 0 do continue
		idx := int(math.round((x / zoom - pan.x) / CANVAS_GRID))
		is_maj := (idx % CANVAS_GRID_MAJOR) == 0
		if !is_maj && !draw_minor do continue
		col := is_maj ? major : minor
		im.DrawList_AddLine(dl, im.Vec2{c_min.x + x, c_min.y}, im.Vec2{c_min.x + x, c_max.y}, col, 1)
	}
	for y := math.mod(pan.y * zoom, sp); y < sz.y; y += sp {
		if y < 0 do continue
		idx := int(math.round((y / zoom - pan.y) / CANVAS_GRID))
		is_maj := (idx % CANVAS_GRID_MAJOR) == 0
		if !is_maj && !draw_minor do continue
		col := is_maj ? major : minor
		im.DrawList_AddLine(dl, im.Vec2{c_min.x, c_min.y + y}, im.Vec2{c_max.x, c_min.y + y}, col, 1)
	}
	im.DrawList_AddRect(dl, c_min, c_max, im.GetColorU32ImVec4(p.border_subtle), 0.0, 1.0)
}

Tunnel_Frame_Spec :: struct {
	id:           i32,
	title:        cstring,
	signature:    cstring,
	is_pure:      bool,
	is_odin_body: bool,
	is_read_only: bool,
	show_pop_out: bool,
	depth:        int,
	has_tether:   bool,
	tether_from:  im.Vec2, // Canvas-space origin point for Option B Free-Space Pocket tether wire
	accent_color: im.Vec4,
	entry_label:  cstring,
	exit_label:   cstring,
}

Tunnel_Frame_Action :: struct {
	collapse_clicked: bool,
	code_clicked:     bool,
	pop_out_clicked:  bool,
	dragged_delta:    im.Vec2,
}

// Reusable Framed Scoped Tunnel Bubble Container (`haati/editor/node_canvas`).
// Renders a recessed translucent bubble with docked Entry/Exit wall strips, a crisp
// 1.5px accent border, pinned signature header bar (`[Collapse]`, `[Pop Out]`, `[Code]`,
// `Pure/Exec`, `Odin/Visual`, `Read-Only`), optional Option B dashed free-space pocket tether,
// nested depth visual hierarchy (`depth >= 1`), and atomic header dragging in canvas space.
canvas_draw_tunnel_frame :: proc(
	cv:    ^Node_Canvas,
	c_min: im.Vec2,
	c_max: im.Vec2,
	spec:  Tunnel_Frame_Spec,
) -> (act: Tunnel_Frame_Action) {
	if cv == nil do return
	dl := im.GetWindowDrawList()
	if dl == nil do return
	p  := thm.palette()
	zm := clamp(cv.zoom, CANVAS_ZOOM_MIN, CANVAS_ZOOM_MAX)
	io := im.GetIO()

	s_min := canvas_to_screen(cv, c_min)
	s_max := canvas_to_screen(cv, c_max)
	if s_max.x - s_min.x < 40.0 || s_max.y - s_min.y < 40.0 do return

	hdr_h := 30.0 * zm
	rnd   := max((10.0 - f32(min(spec.depth, 3)) * 1.5) * zm, 4.0)
	acc   := spec.accent_color.w > 0.01 ? spec.accent_color : p.accent
	if spec.depth > 0 {
		// Subtle hue shift per nesting level so nested sub-bubbles visually separate from parent bubbles
		nest_tint := (spec.depth % 2 == 1) ? p.status_info : p.status_success
		acc = thm.lerp_col(acc, nest_tint, 0.38)
	}

	im.PushIDInt(spec.id)
	defer im.PopID()

	// 0. Optional Option B Free-Space Pocket dashed bezier tether wire connecting origin -> bubble
	if spec.has_tether {
		t_a := canvas_to_screen(cv, spec.tether_from)
		// Attach to nearest horizontal side of the bubble
		t_b := im.Vec2{s_min.x, (s_min.y + s_max.y) * 0.5}
		dir := f32(1.0)
		if t_a.x > s_max.x {
			t_b.x = s_max.x
			dir = -1.0
		} else if t_a.x >= s_min.x && t_a.x <= s_max.x {
			t_b = {(s_min.x + s_max.x) * 0.5, t_a.y < s_min.y ? s_min.y : s_max.y}
		}
		span := max(abs(t_b.x - t_a.x) * 0.45, 48.0 * zm)
		cp1  := im.Vec2{t_a.x + span * dir, t_a.y}
		cp2  := im.Vec2{t_b.x - span * dir, t_b.y}
		tcol := im.GetColorU32ImVec4(thm.with_alpha(acc, 0.72))
		STEPS :: 18
		for si := 0; si < STEPS; si += 2 {
			u0 := f32(si) / f32(STEPS)
			u1 := f32(min(si + 1, STEPS)) / f32(STEPS)
			_eval_cubic :: #force_inline proc(p0, p1, p2, p3: im.Vec2, t: f32) -> im.Vec2 {
				u := 1.0 - t
				return p0 * (u * u * u) + p1 * (3.0 * u * u * t) + p2 * (3.0 * u * t * t) + p3 * (t * t * t)
			}
			q0 := _eval_cubic(t_a, cp1, cp2, t_b, u0)
			q1 := _eval_cubic(t_a, cp1, cp2, t_b, u1)
			im.DrawList_AddLine(dl, q0, q1, tcol, max(2.0 * zm, 1.25))
		}
		im.DrawList_AddCircleFilled(dl, t_a, max(4.0 * zm, 2.5), tcol)
		im.DrawList_AddCircleFilled(dl, t_b, max(4.0 * zm, 2.5), tcol)
	}

	// 1. Soft 2-layer drop shadow + recessed translucent interior fill (slightly deeper per nesting level)
	base_fill := spec.depth > 0 ? thm.lerp_col(p.bg_recessed, p.bg_canvas, p.is_light ? 0.14 : 0.28) : p.bg_recessed
	fill_alpha := spec.depth > 0 ? f32(p.is_light ? 0.92 : 0.88) : f32(p.is_light ? 0.88 : 0.84)
	im.DrawList_AddRectFilled(dl, s_min + {-3 * zm, 6 * zm}, s_max + {3 * zm, 10 * zm}, im.GetColorU32ImVec4({0, 0, 0, p.is_light ? 0.08 : 0.22}), rnd + 3 * zm)
	im.DrawList_AddRectFilled(dl, s_min, s_max, im.GetColorU32ImVec4(thm.with_alpha(base_fill, fill_alpha)), rnd)

	// 2. Subtle docked Entry (left) and Exit (right) inner wall rail strips
	rail_w := min(26.0 * zm, (s_max.x - s_min.x) * 0.14)
	body_top := s_min.y + hdr_h
	im.DrawList_AddRectFilled(dl, {s_min.x + 1, body_top}, {s_min.x + rail_w, s_max.y - 1}, im.GetColorU32ImVec4(thm.with_alpha(acc, 0.07)), rnd, im.DrawFlags_RoundCornersBottomLeft)
	im.DrawList_AddRectFilled(dl, {s_max.x - rail_w, body_top}, {s_max.x - 1, s_max.y - 1}, im.GetColorU32ImVec4(thm.with_alpha(p.status_success, 0.06)), rnd, im.DrawFlags_RoundCornersBottomRight)
	im.DrawList_AddLine(dl, {s_min.x + rail_w, body_top}, {s_min.x + rail_w, s_max.y - 1}, im.GetColorU32ImVec4(thm.with_alpha(acc, 0.22)), 1.0)
	im.DrawList_AddLine(dl, {s_max.x - rail_w, body_top}, {s_max.x - rail_w, s_max.y - 1}, im.GetColorU32ImVec4(thm.with_alpha(p.status_success, 0.20)), 1.0)

	// 3. Pinned Header Bar with subtle accent tint & crisp 2px top accent edge
	hdr_bg := thm.lerp_col(p.bg_elevated, acc, p.is_light ? 0.14 : 0.18)
	im.DrawList_AddRectFilled(dl, s_min, {s_max.x, body_top}, im.GetColorU32ImVec4(thm.with_alpha(hdr_bg, 0.96)), rnd, im.DrawFlags_RoundCornersTop)
	im.DrawList_AddRectFilled(dl, s_min, {s_max.x, s_min.y + max(2.5 * zm, 1.5)}, im.GetColorU32ImVec4(thm.with_alpha(acc, 0.95)), rnd, im.DrawFlags_RoundCornersTop)
	im.DrawList_AddLine(dl, {s_min.x + 1, body_top}, {s_max.x - 1, body_top}, im.GetColorU32ImVec4(thm.with_alpha(acc, 0.32)), 1.0)

	// Outer 1.5px accent border
	im.DrawList_AddRect(dl, s_min, s_max, im.GetColorU32ImVec4(thm.with_alpha(acc, spec.depth > 0 ? 0.72 : 0.62)), rnd, max(1.5 * zm, 1.0))

	// 4. Interactive Header Buttons (`[Collapse]`, `[Pop Out]`, `[Code]`) & Atomic Header Drag (clipped strictly to header rect!)
	im.DrawList_PushClipRect(dl, s_min, {s_max.x, body_top}, true)
	btn_h  := max(hdr_h - 8.0 * zm, 12.0)
	btn_y  := s_min.y + (hdr_h - btn_h) * 0.5
	cur_x  := s_min.x + 10.0 * zm

	im.PushStyleVar(.FrameBorderSize, 0.0)
	im.PushStyleVarImVec2(.FramePadding, {5 * zm, 2 * zm})

	// Collapse button
	im.SetCursorScreenPos({cur_x, btn_y})
	im.PushStyleColorImVec4(.Button, thm.with_alpha(p.bg_canvas, 0.55))
	im.PushStyleColorImVec4(.ButtonHovered, thm.with_alpha(acc, 0.32))
	if im.Button(fmt.ctprintf("%s Collapse##tf_col", icons.ICON_MD_CLOSE_FULLSCREEN), {0, btn_h}) {
		act.collapse_clicked = true
	}
	col_w := im.GetItemRectSize().x
	im.PopStyleColor(2)
	cur_x += col_w + 5.0 * zm

	// Optional Pop Out to full-screen Sub-Tab button (Option C Hybrid A+B)
	if spec.show_pop_out {
		im.SetCursorScreenPos({cur_x, btn_y})
		im.PushStyleColorImVec4(.Button, thm.with_alpha(p.bg_canvas, 0.55))
		im.PushStyleColorImVec4(.ButtonHovered, thm.with_alpha(acc, 0.36))
		if im.Button(fmt.ctprintf("%s Pop Out##tf_pop", icons.ICON_MD_OPEN_IN_NEW), {0, btn_h}) {
			act.pop_out_clicked = true
		}
		pop_w := im.GetItemRectSize().x
		im.PopStyleColor(2)
		cur_x += pop_w + 5.0 * zm
	}

	// Code button
	im.SetCursorScreenPos({cur_x, btn_y})
	im.PushStyleColorImVec4(.Button, thm.with_alpha(acc, 0.22))
	im.PushStyleColorImVec4(.ButtonHovered, thm.with_alpha(acc, 0.40))
	if im.Button(fmt.ctprintf("%s Code##tf_code", icons.ICON_MD_CODE), {0, btn_h}) {
		act.code_clicked = true
	}
	code_w := im.GetItemRectSize().x
	im.PopStyleColor(2)
	cur_x += code_w + 8.0 * zm
	im.PopStyleVar(2)

	// Status pills (`Pure`/`Exec`, `L1` nesting badge, `Odin Body`, `Read-Only`) + signature label
	draw_pill :: proc(dl: ^im.DrawList, x, y, h, zm: f32, txt: cstring, col: im.Vec4) -> f32 {
		tsz := im.CalcTextSize(txt)
		pw := tsz.x + 10.0 * zm
		im.DrawList_AddRectFilled(dl, {x, y}, {x + pw, y + h}, im.GetColorU32ImVec4(thm.with_alpha(col, 0.20)), 4.0 * zm)
		im.DrawList_AddText(dl, {x + 5.0 * zm, y + (h - tsz.y) * 0.5}, im.GetColorU32ImVec4(col), txt)
		return pw + 5.0 * zm
	}
	cur_x += draw_pill(dl, cur_x, btn_y, btn_h, zm, spec.is_pure ? "PURE" : "EXEC", spec.is_pure ? p.status_success : acc)
	if spec.depth > 0 {
		cur_x += draw_pill(dl, cur_x, btn_y, btn_h, zm, fmt.ctprintf("L%d", spec.depth), acc)
	}
	if spec.is_odin_body {
		cur_x += draw_pill(dl, cur_x, btn_y, btn_h, zm, "ODIN BODY", p.status_info)
	}
	if spec.is_read_only {
		cur_x += draw_pill(dl, cur_x, btn_y, btn_h, zm, "READ-ONLY", p.status_warning)
	}

	lbl := spec.signature != nil ? spec.signature : spec.title
	if lbl != nil && cur_x + 24.0 < s_max.x - 10.0 {
		lsz := im.CalcTextSize(lbl)
		im.DrawList_AddText(dl, {cur_x + 4.0 * zm, s_min.y + (hdr_h - lsz.y) * 0.5}, im.GetColorU32ImVec4(p.text_primary), lbl)
	}
	im.DrawList_PopClipRect(dl)

	// Remaining header strip acts as atomic drag handle moving all contained nodes (omitted if no room)
	drag_w := s_max.x - cur_x - 8.0 * zm
	if drag_w >= 12.0 {
		im.SetCursorScreenPos({cur_x, s_min.y})
		im.InvisibleButton("##tf_hdr_drag", {drag_w, max(hdr_h, 1.0)})
		if im.IsItemHovered() {
			im.SetMouseCursor(.ResizeAll)
		}
		if im.IsItemActive() && im.IsMouseDragging(.Left, 0) {
			act.dragged_delta = io.MouseDelta / zm
		}
	}

	// Subtle Entry / Exit labels at bottom of docked rails
	if zm >= 0.55 {
		el := spec.entry_label != nil ? spec.entry_label : "IN"
		xl := spec.exit_label  != nil ? spec.exit_label  : "OUT"
		im.DrawList_AddText(dl, {s_min.x + 5.0 * zm, body_top + 6.0 * zm}, im.GetColorU32ImVec4(thm.with_alpha(acc, 0.72)), el)
		xsz := im.CalcTextSize(xl)
		im.DrawList_AddText(dl, {s_max.x - xsz.x - 5.0 * zm, body_top + 6.0 * zm}, im.GetColorU32ImVec4(thm.with_alpha(p.status_success, 0.72)), xl)
	}

	im.SetCursorScreenPos(cv.origin)
	return act
}

// Processes empty-canvas interactions (Left-Drag Marquee Box Selection, Middle/Right-Drag Panning,
// Mouse-Wheel Zoom, and Right-Click Context Menu) and returns true if the context menu popup is open
// so the caller can append custom menu items before calling `im.EndPopup()`.
canvas_begin_context_menu :: proc(
	cv: ^Node_Canvas,
	node_positions: []im.Vec2 = nil,
	base_node_id: int = 0,
	suppress_marquee: bool = false,
	client_owns_marquee: bool = false,
) -> bool {
	if cv == nil do return false
	cv.ctx_handled = true
	if cv.size.x >= 1 && cv.size.y >= 1 {
		io := im.GetIO()
		dl := im.GetWindowDrawList()

		bg_clicked_left := false
		bg_active_left  := false
		bg_hovered      := false

		// Only submit a full-canvas background button when this call owns marquee selection.
		// Clients with their own `SetNextItemAllowOverlap()` node cards (e.g. Material Graph)
		// pass `suppress_marquee = true`, and a later overlapping `##canvas_bg` button would
		// otherwise steal hover and left-click dragging from every earlier `AllowOverlap` node!
		if !suppress_marquee {
			im.SetCursorScreenPos(cv.origin)
			im.InvisibleButton("##canvas_bg", {max(cv.size.x, 1.0), max(cv.size.y, 1.0)})
			bg_clicked_left = im.IsItemClicked(.Left)
			bg_active_left  = im.IsItemActive() && im.IsMouseDown(.Left)
			bg_hovered      = im.IsItemHovered()
		} else {
			in_canvas := io.MousePos.x >= cv.origin.x && io.MousePos.x <= cv.origin.x + cv.size.x &&
			             io.MousePos.y >= cv.origin.y && io.MousePos.y <= cv.origin.y + cv.size.y
			bg_hovered = in_canvas && im.IsWindowHovered(im.HoveredFlags_ChildWindows)
		}

		// 1. Left-Click / Left-Drag on Empty Space -> Marquee Box Multi-Selection!
		if !suppress_marquee {
			if bg_clicked_left {
				if !io.KeyCtrl && !io.KeyShift {
					canvas_clear_selection(cv)
				}
				cv.marquee_active = true
				cv.marquee_start  = io.MousePos
				cv.marquee_end    = io.MousePos
			}
			if cv.marquee_active {
				if bg_active_left || im.IsMouseDown(.Left) {
					cv.marquee_end = io.MousePos
					m_min := im.Vec2{min(cv.marquee_start.x, cv.marquee_end.x), min(cv.marquee_start.y, cv.marquee_end.y)}
					m_max := im.Vec2{max(cv.marquee_start.x, cv.marquee_end.x), max(cv.marquee_start.y, cv.marquee_end.y)}
					canvas_draw_marquee(dl, m_min, m_max)

					if (m_max.x - m_min.x) > 3.0 || (m_max.y - m_min.y) > 3.0 {
						if !io.KeyCtrl && !io.KeyShift {
							canvas_clear_selection(cv)
						}
						for np, idx in node_positions {
							node_sz := canvas_get_node_size(cv, base_node_id + idx, canvas_node_size(4)) * cv.zoom
							n_min := canvas_to_screen(cv, np)
							n_max := n_min + node_sz
							if n_max.x >= m_min.x && n_min.x <= m_max.x && n_max.y >= m_min.y && n_min.y <= m_max.y {
								canvas_set_selected(cv, base_node_id + idx, true)
							}
						}
					}
				} else {
					cv.marquee_active = false
				}
			}
		} else if !client_owns_marquee {
			cv.marquee_active = false
		}

		// 2. Middle-Mouse Drag OR Right-Mouse Drag -> Pan Canvas!
		// Works whether RMB started on empty space OR over a node card.
		if im.IsWindowHovered(im.HoveredFlags_ChildWindows) || (cv.rmb_pressed_in_canvas && im.IsMouseDown(.Right)) {
			if im.IsMouseDragging(.Middle, 0) || (cv.rmb_pressed_in_canvas && im.IsMouseDown(.Right) && cv.rmb_pan_travel >= 3.0) {
				cv.pan += io.MouseDelta / max(cv.zoom, 0.1)
			}
		}
		if im.IsWindowHovered(im.HoveredFlags_ChildWindows) && !im.IsPopupOpen("", im.PopupFlags_AnyPopup) {
			wheel := io.MouseWheel
			if wheel != 0 && !im.IsAnyItemActive() {
				mp := im.GetMousePos()
				world := (mp - cv.origin) / cv.zoom - cv.pan
				cv.zoom = clamp(cv.zoom * math.pow(CANVAS_ZOOM_WHEEL_FACTOR, wheel), CANVAS_ZOOM_MIN, CANVAS_ZOOM_MAX)
				cv.pan = (mp - cv.origin) / cv.zoom - world
			}
		}

		// 3. Right-Click Release (ONLY when cumulative travel < 5px — never after RMB drag-panning!)
		if im.IsMouseReleased(.Right) {
			if cv.rmb_pressed_in_canvas && cv.rmb_pan_travel < 5.0 && (bg_hovered || cv.rmb_pressed_node_id >= 0) {
				cv.ctx_hovered_id = cv.rmb_pressed_node_id
				im.OpenPopup("##nc_context_popup")
			}
			cv.rmb_pressed_in_canvas = false
			cv.rmb_pressed_node_id   = -1
		} else if !im.IsMouseDown(.Right) {
			cv.rmb_pressed_in_canvas = false
		}
	}
	return im.BeginPopup("##nc_context_popup")
}

// Background interaction (Left-Drag Marquee selects nodes, Middle/Right-Drag pans,
// wheel zooms around the cursor, Right-Click opens context menu), then closes child.
canvas_end :: proc(cv: ^Node_Canvas, node_positions: []im.Vec2 = nil, base_node_id: int = 0) {
	if cv != nil && !cv.ctx_handled {
		if canvas_begin_context_menu(cv, node_positions, base_node_id, false) {
			canvas_draw_default_context_menu_items(cv, node_positions, base_node_id)
			im.EndPopup()
		}
	}
	im.EndChild()
}

// Default context menu items shared across all `Node_Canvas` graphs (Wrap in Comment Box, Select All, Reset View).
// Note: Global wire routing style lives in Toolbar `Tools v -> Wire Style` and Editor Settings to keep RMB lean.
canvas_draw_default_context_menu_items :: proc(cv: ^Node_Canvas, node_positions: []im.Vec2 = nil, base_node_id: int = 0) {
	if cv == nil do return
	sel_cnt := canvas_selected_count(cv)
	cmt_lbl: cstring = sel_cnt > 0 ? fmt.ctprintf("+ Wrap %d Selected Node(s) in Comment Box (C)", sel_cnt) : "+ Add Comment Box Here (C)"
	if im.MenuItem(cmt_lbl) {
		_ = canvas_spawn_comment_for_selection(cv, node_positions, base_node_id, "Comment Group")
	}
	if node_positions != nil && len(node_positions) > 0 {
		if im.MenuItem("Select All Nodes") {
			for np, idx in node_positions {
				if np.x <= -1e5 || np.y <= -1e5 do continue
				canvas_set_selected(cv, base_node_id + idx, true)
			}
		}
	}
	if sel_cnt > 0 {
		if im.MenuItem("Clear Selection") {
			canvas_clear_selection(cv)
		}
	}
	im.Separator()
	if im.MenuItem("Reset Canvas View (Pan & Zoom)") {
		cv.pan  = {0, 0}
		cv.zoom = 1.0
	}
}

// One node: a header tinted by `color` with the title centred in it, `rows` in
// the body, an input dot on every row that asks for one, and one output dot on
// `out_row`. Draggable (writes `pos` back in canvas units, and moves all selected
// nodes in `all_node_positions` together when multi-selected), click selects,
// right-click opens context menu.
canvas_node :: proc(
	cv: ^Node_Canvas,
	id: int,
	pos: ^im.Vec2,
	title: cstring,
	color: im.Vec4,
	rows: []Canvas_Row,
	has_out: bool,
	out_row: int = 0,
	all_node_positions: []im.Vec2 = nil,
	base_node_id: int = 0,
) {
	dl := im.GetWindowDrawList()
	io := im.GetIO()
	sz := canvas_measure_node_size(title, rows)
	canvas_set_node_size(cv, id, sz)
	rmin := canvas_to_screen(cv, pos^)
	rmax := rmin + sz * cv.zoom
	font := im.GetFont()
	font_sz := max(im.GetFontSize() * cv.zoom, 7)
	selected := canvas_is_selected(cv, id)

	// Interaction first: the button claims hover over the background surface,
	// the visuals draw over both.
	im.SetCursorScreenPos(rmin)
	btn_sz := rmax - rmin
	im.InvisibleButton(fmt.ctprintf("##canvas_node_%d", id), {max(btn_sz.x, 1.0), max(btn_sz.y, 1.0)})
	if im.IsItemClicked(.Left) && !cv.suppress_node_drag {
		if io.KeyCtrl || io.KeyShift {
			canvas_set_selected(cv, id, !canvas_is_selected(cv, id))
		} else if !canvas_is_selected(cv, id) {
			canvas_clear_selection(cv)
			canvas_set_selected(cv, id, true)
		} else {
			cv.sel = id
		}
		selected = canvas_is_selected(cv, id)
	}
	if im.IsItemClicked(.Right) {
		if !canvas_is_selected(cv, id) {
			canvas_clear_selection(cv)
			canvas_set_selected(cv, id, true)
			selected = true
		} else {
			cv.sel = id
		}
		// Record node for RMB release; do NOT open popup on mouse-down so RMB-hold pans cleanly!
		cv.rmb_pressed_in_canvas = true
		cv.rmb_pressed_node_id   = id
	}
	if !cv.suppress_node_drag && im.IsItemActive() && im.IsMouseDragging(.Left, 0) {
		delta := io.MouseDelta / cv.zoom
		_ = canvas_apply_node_drag_delta(cv, id, base_node_id, pos, all_node_positions, delta)
		// Immediately recompute rmin/rmax in the same frame so card chrome, text,
		// and ports all render at the exact same position with zero 1-frame lag!
		rmin = canvas_to_screen(cv, pos^)
		rmax = rmin + sz * cv.zoom
	}

	// Shared high-contrast Faker-style card chrome (drop shadow, dark body, top-rounded
	// hue-scaled header, outer selection halo, and bright hue-tinted border).
	header_h := CANVAS_HEADER_H * cv.zoom
	canvas_draw_card_chrome(dl, rmin, rmax, header_h, color, selected, im.IsItemHovered(), cv.zoom, 6.0)

	// Text stays inside the node: a long clip name would otherwise run across
	// the canvas and over its neighbours. Popped before the ports, which sit ON
	// the edge and would be cut in half by it.
	im.DrawList_PushClipRect(dl, rmin, rmax, true)

	p := thm.palette()
	pad := CANVAS_PAD * cv.zoom
	tw := im.CalcTextSize(title).x * cv.zoom
	title_x := max(rmin.x + pad, rmin.x + (rmax.x - rmin.x - tw) * 0.5)
	im.DrawList_AddTextImFontPtr(dl, font, font_sz,
		im.Vec2{title_x, rmin.y + (header_h - font_sz) * 0.5},
		im.GetColorU32ImVec4(p.text_primary), title)

	label_col := im.GetColorU32ImVec4(p.text_secondary)
	value_col := im.GetColorU32ImVec4(p.text_primary)
	for row, i in rows {
		y := rmin.y + (_row_y(i) * cv.zoom) - font_sz * 0.5
		lw: f32 = 0.0
		if row.label != nil {
			lw = im.CalcTextSize(row.label).x * cv.zoom
			im.DrawList_AddTextImFontPtr(dl, font, font_sz, im.Vec2{rmin.x + pad, y}, label_col, row.label)
		}
		if row.value != nil {
			vw := im.CalcTextSize(row.value).x * cv.zoom
			vx := max(rmin.x + pad + lw + 14.0 * cv.zoom, rmax.x - pad - vw)
			im.DrawList_AddTextImFontPtr(dl, font, font_sz, im.Vec2{vx, y}, value_col, row.value)
		}
	}

	im.DrawList_PopClipRect(dl)

	for row, i in rows {
		if !row.port do continue
		_port(dl, cv, canvas_port_in(cv, pos^, i), row.col)
	}
	if has_out do _port(dl, cv, canvas_port_out(cv, pos^, out_row, id), PORT_POSE)
}

// Shared Antigravity-clean node card chrome used by both Body Harmonics Graph and Void Material Graph Editor.
canvas_draw_card_chrome :: proc(
	dl: ^im.DrawList,
	rmin, rmax: im.Vec2,
	header_h: f32,
	color: im.Vec4,
	selected: bool,
	hovered: bool = false,
	zoom: f32 = 1.0,
	rounding_base: f32 = 6.0,
) {
	p := thm.palette()
	rounding := rounding_base * zoom
	// Subtle soft drop shadow so cards lift cleanly off the grid
	im.DrawList_AddRectFilled(
		dl,
		rmin + im.Vec2{2, 3} * zoom,
		rmax + im.Vec2{2, 3} * zoom,
		im.GetColorU32ImVec4({0.0, 0.0, 0.0, p.is_light ? 0.10 : 0.32}),
		rounding,
	)

	// Clean elevated card surface (pure white card in daylight, soft obsidian-slate in dark mode)
	body_base := p.is_light ? p.bg_recessed : p.bg_elevated
	body := hovered ? p.bg_hover : body_base
	im.DrawList_AddRectFilled(dl, rmin, rmax, im.GetColorU32ImVec4(body), rounding)

	// Calm tonal header wash tinted by the node's category hue
	hdr_col := thm.lerp_col(body_base, color, p.is_light ? 0.20 : 0.30)
	im.DrawList_AddRectFilled(
		dl,
		rmin,
		im.Vec2{rmax.x, rmin.y + header_h},
		im.GetColorU32ImVec4(hdr_col),
		rounding,
		im.DrawFlags_RoundCornersTop,
	)

	// Crisp 1px divider line beneath the header
	im.DrawList_AddLine(
		dl,
		im.Vec2{rmin.x + 1, rmin.y + header_h},
		im.Vec2{rmax.x - 1, rmin.y + header_h},
		im.GetColorU32ImVec4(thm.lerp_col(p.border_subtle, color, 0.38)),
		1.0 * zoom,
	)

	// Hairline border at rest; crisp accent ring + soft halo when selected
	border := selected ? p.accent : thm.lerp_col(p.border_subtle, color, hovered ? 0.50 : 0.20)
	if selected {
		im.DrawList_AddRect(
			dl,
			rmin - im.Vec2{2.0, 2.0} * zoom,
			rmax + im.Vec2{2.0, 2.0} * zoom,
			im.GetColorU32ImVec4(thm.with_alpha(p.accent, p.is_light ? 0.22 : 0.30)),
			rounding + 2.0 * zoom,
			2.6 * zoom,
		)
	}
	im.DrawList_AddRect(dl, rmin, rmax, im.GetColorU32ImVec4(border), rounding, (selected ? 1.8 : 1.0) * zoom)
}

// Shared port dot renderer with dark outer ring, hover/magnetic glow, and connected/unconnected indicator.
canvas_draw_port :: proc(
	dl: ^im.DrawList,
	at: im.Vec2,
	col: im.Vec4,
	hovered: bool = false,
	magnetic: bool = false,
	connected: bool = true,
	zoom: f32 = 1.0,
) {
	c := col
	if c.w == 0 do c = PORT_POSE
	r := (hovered || magnetic ? (CANVAS_PORT_R + 1.5) : CANVAS_PORT_R) * zoom

	if hovered || magnetic {
		im.DrawList_AddCircleFilled(dl, at, r + 3.5 * zoom, im.GetColorU32ImVec4(_tint(c, 0.4, 0.32)))
	}
	im.DrawList_AddCircleFilled(dl, at, r, im.GetColorU32ImVec4(c))
	if !connected && !hovered && !magnetic {
		// Subtle dark inner core for unconnected pins while keeping the bright colored ring
		im.DrawList_AddCircleFilled(dl, at, max(r * 0.45, 1.5), im.GetColorU32ImVec4(_scale(c, 0.25, 0.95)))
	}
	im.DrawList_AddCircle(
		dl,
		at,
		r,
		hovered || magnetic ? im.GetColorU32ImVec4({1, 1, 1, 0.95}) : im.GetColorU32ImVec4(_scale(c, 0.28, 1.0)),
		0,
		(hovered || magnetic ? 1.8 : 1.3) * zoom,
	)
}

// A port dot with a dark ring, so it stays visible against both the node body
// and the canvas behind it.
@(private = "file")
_port :: proc(dl: ^im.DrawList, cv: ^Node_Canvas, at: im.Vec2, col: im.Vec4) {
	canvas_draw_port(dl, at, col, false, false, true, cv.zoom)
}

// Shared Comment Box chrome used by both Material Graph Editor and Faker State Machine Graph.
canvas_draw_comment_box :: proc(
	dl: ^im.DrawList,
	bmin, bmax: im.Vec2,
	header_h: f32,
	color: im.Vec4,
	title: cstring,
	selected: bool,
	zoom: f32 = 1.0,
) {
	p := thm.palette()
	rounding := 6.0 * zoom
	fill_col := im.Vec4{color.x, color.y, color.z, clamp(color.w, 0.08, 0.22)}
	hdr_col  := thm.lerp_col(p.bg_elevated, im.Vec4{color.x, color.y, color.z, 1.0}, p.is_light ? 0.24 : 0.34)
	brd_col  := selected ? p.accent : thm.lerp_col(p.border_strong, im.Vec4{color.x, color.y, color.z, 1.0}, 0.45)

	im.DrawList_AddRectFilled(dl, bmin, bmax, im.GetColorU32ImVec4(fill_col), rounding)
	im.DrawList_AddRectFilled(dl, bmin, {bmax.x, bmin.y + header_h}, im.GetColorU32ImVec4(hdr_col), rounding, im.DrawFlags_RoundCornersTop)
	if selected {
		im.DrawList_AddRect(dl, bmin - im.Vec2{2, 2} * zoom, bmax + im.Vec2{2, 2} * zoom, im.GetColorU32ImVec4(thm.with_alpha(p.accent, 0.26)), rounding + 2 * zoom, 2.2 * zoom)
	}
	im.DrawList_AddRect(dl, bmin, bmax, im.GetColorU32ImVec4(brd_col), rounding, (selected ? 1.8 : 1.0) * zoom)

	if title != nil {
		im.DrawList_AddText(dl, {bmin.x + 10 * zoom, bmin.y + (header_h - im.GetFontSize()) * 0.5}, im.GetColorU32ImVec4(p.text_primary), title)
	}
	// Resize grip lines in bottom-right corner
	im.DrawList_AddLine(dl, {bmax.x - 12 * zoom, bmax.y - 3 * zoom}, {bmax.x - 3 * zoom, bmax.y - 12 * zoom}, im.GetColorU32ImVec4(brd_col), 1.5)
	im.DrawList_AddLine(dl, {bmax.x - 7 * zoom,  bmax.y - 3 * zoom}, {bmax.x - 3 * zoom, bmax.y - 7 * zoom},  im.GetColorU32ImVec4(brd_col), 1.5)
}

// Spawns a new interactive Comment Box on `cv` (wrapping the given position/size).
canvas_spawn_comment :: proc(cv: ^Node_Canvas, pos: im.Vec2, size: im.Vec2 = {320, 190}, title: string = "Comment Group") -> bool {
	if cv == nil do return false
	for &c in cv.comments {
		if !c.active {
			c.active = true
			c.pos    = pos
			c.size   = {max(size.x, 180.0), max(size.y, 110.0)}
			c.color  = {0.26, 0.52, 0.78, 0.18}
			c.title_buf = {}
			n_copy := min(len(title), len(c.title_buf) - 1)
			for i in 0 ..< n_copy {
				c.title_buf[i] = title[i]
			}
			return true
		}
	}
	return false
}

// Spawns a Comment Box that automatically wraps all currently selected visible nodes in `node_positions`
// (or spawns at the cursor/center if no nodes are selected).
canvas_spawn_comment_for_selection :: proc(
	cv: ^Node_Canvas,
	node_positions: []im.Vec2 = nil,
	base_node_id: int = 0,
	title: string = "Comment Group",
) -> bool {
	if cv == nil do return false
	zm := max(cv.zoom, CANVAS_ZOOM_MIN)

	if node_positions != nil && len(node_positions) > 0 {
		found := false
		bmin := im.Vec2{ 1e9,  1e9}
		bmax := im.Vec2{-1e9, -1e9}
		for np, idx in node_positions {
			if np.x <= -1e5 || np.y <= -1e5 do continue
			if canvas_is_selected(cv, base_node_id + idx) {
				node_sz := canvas_get_node_size(cv, base_node_id + idx, canvas_node_size(4))
				found = true
				bmin.x = min(bmin.x, np.x)
				bmin.y = min(bmin.y, np.y)
				bmax.x = max(bmax.x, np.x + node_sz.x)
				bmax.y = max(bmax.y, np.y + node_sz.y)
			}
		}
		if found {
			pos := im.Vec2{bmin.x - 24.0, bmin.y - 42.0}
			sz  := im.Vec2{max((bmax.x - bmin.x) + 48.0, 240.0), max((bmax.y - bmin.y) + 64.0, 150.0)}
			return canvas_spawn_comment(cv, pos, sz, title)
		}
	}

	if im.GetCurrentContext() != nil {
		io := im.GetIO()
		if io.MousePos.x >= cv.origin.x && io.MousePos.x <= cv.origin.x + cv.size.x &&
		   io.MousePos.y >= cv.origin.y && io.MousePos.y <= cv.origin.y + cv.size.y {
			spawn_pos := (io.MousePos - cv.origin) / zm - cv.pan - im.Vec2{40, 28}
			return canvas_spawn_comment(cv, spawn_pos, {320, 190}, title)
		}
	}
	center_world := (cv.size * 0.5) / zm - cv.pan - im.Vec2{160, 90}
	return canvas_spawn_comment(cv, center_world, {340, 190}, title)
}

// Returns true only when bare `C` (without Ctrl/Alt/Shift or active text input)
// is pressed on a focused/hovered canvas, preventing `Ctrl+C` copy collisions.
canvas_should_spawn_comment_shortcut :: proc(
	canvas_ready, want_text_input, key_ctrl, key_alt, key_shift, key_c_pressed: bool,
) -> bool {
	return canvas_ready && !want_text_input && !key_ctrl && !key_alt && !key_shift && key_c_pressed
}

// Draws and handles interactive dragging/resizing/editing of Comment Boxes on `cv`
// (plus the `C` keyboard shortcut to spawn a Comment Box wrapping selected nodes or at the cursor).
// Dragging a Comment Box header automatically moves all node positions in `node_positions` enclosed inside it!
canvas_update_and_draw_comments :: proc(cv: ^Node_Canvas, node_positions: []im.Vec2 = nil, base_node_id: int = 0) {
	if cv == nil do return
	dl := im.GetWindowDrawList()
	io := im.GetIO()
	zm := max(cv.zoom, CANVAS_ZOOM_MIN)

	// Press bare `C` (never `Ctrl+C` / `Alt+C` / `Shift+C`) when canvas is hovered or focused to wrap selected nodes!
	cmt_canvas_ready := (im.IsWindowHovered(im.HoveredFlags_ChildWindows) || im.IsWindowFocused({.ChildWindows})) && !im.IsAnyItemActive() && !im.IsPopupOpen("", im.PopupFlags_AnyPopup)
	if canvas_should_spawn_comment_shortcut(cmt_canvas_ready, io.WantTextInput, io.KeyCtrl, io.KeyAlt, io.KeyShift, im.IsKeyPressed(.C, false)) {
		_ = canvas_spawn_comment_for_selection(cv, node_positions, base_node_id, "Comment Group")
	}

	for &c, c_idx in cv.comments {
		if !c.active do continue
		cmt_id := CANVAS_COMMENT_ID_BASE + c_idx
		im.PushIDInt(i32(cmt_id))
		sp    := canvas_to_screen(cv, c.pos)
		bsz   := im.Vec2{max(c.size.x, 180.0), max(c.size.y, 110.0)}
		sz    := bsz * zm
		hdr_h := 26.0 * zm
		is_sel := cv.sel == cmt_id

		// 1. Wide Header Drag Handle FIRST so `sp` updates before drawing (zero 1-frame lag!)
		title_w := clamp(sz.x * 0.52, 68.0 * zm, max(sz.x - 110.0 * zm, 68.0 * zm))
		drag_x0 := sp.x + 12.0 * zm + title_w
		drag_w  := max(sz.x - (12.0 * zm + title_w) - 52.0 * zm, 28.0 * zm)
		im.SetCursorScreenPos({drag_x0, sp.y})
		im.InvisibleButton("##nc_cmt_hdr_drag", {drag_w, max(hdr_h, 1.0)})
		if im.IsItemHovered() {
			im.SetMouseCursor(.ResizeAll)
		}
		if im.IsItemClicked(.Left) {
			cv.sel = cmt_id
			is_sel = true
		}
		if im.IsItemActive() && im.IsMouseDragging(.Left, 0) {
			delta := io.MouseDelta / zm
			old_min := c.pos
			old_max := c.pos + bsz
			c.pos += delta
			sp = canvas_to_screen(cv, c.pos)
			for &np, n_i in node_positions {
				if np.x <= -1e5 || np.y <= -1e5 do continue
				nsz := canvas_get_node_size(cv, base_node_id + n_i, canvas_node_size(4))
				nc_center := np + nsz * 0.5
				if nc_center.x >= old_min.x && nc_center.x <= old_max.x &&
				   nc_center.y >= old_min.y && nc_center.y <= old_max.y {
					np += delta
				}
			}
		}

		// 2. Bottom-Right Resize Grip
		grip_sz := max(16.0 * zm, 1.0)
		im.SetCursorScreenPos({sp.x + sz.x - grip_sz, sp.y + sz.y - grip_sz})
		im.InvisibleButton("##nc_cmt_resize", {grip_sz, grip_sz})
		if im.IsItemHovered() {
			im.SetMouseCursor(.ResizeNWSE)
		}
		if im.IsItemActive() && im.IsMouseDragging(.Left, 0) {
			c.size.x = max(c.size.x + io.MouseDelta.x / zm, 180.0)
			c.size.y = max(c.size.y + io.MouseDelta.y / zm, 110.0)
			bsz = c.size
			sz  = bsz * zm
		}

		// 3. Draw Comment Box Frame
		canvas_draw_comment_box(dl, sp, sp + sz, hdr_h, c.color, nil, is_sel, zm)

		// 4. Editable Title, Color Swatch & Delete `[X]` Button
		im.SetCursorScreenPos({sp.x + 8.0 * zm, sp.y + 3.0 * zm})
		im.PushItemWidth(title_w)
		_ = im.InputText("##nc_cmt_title", cstring(&c.title_buf[0]), len(c.title_buf))
		im.PopItemWidth()

		im.SetCursorScreenPos({sp.x + sz.x - 46.0 * zm, sp.y + 3.0 * zm})
		_ = im.ColorEdit4("##nc_cmt_col", &c.color, {.NoInputs, .NoLabel})

		im.SetCursorScreenPos({sp.x + sz.x - 22.0 * zm, sp.y + 3.0 * zm})
		if im.SmallButton("X") {
			c.active = false
		}
		im.PopID()
	}
	im.SetCursorScreenPos(cv.origin)
}

// Shared Marquee selection rectangle.
canvas_draw_marquee :: proc(dl: ^im.DrawList, m_min, m_max: im.Vec2) {
	p := thm.palette()
	im.DrawList_AddRectFilled(dl, m_min, m_max, im.GetColorU32ImVec4(thm.with_alpha(p.accent, 0.14)), 4.0)
	im.DrawList_AddRect(dl, m_min, m_max, im.GetColorU32ImVec4(thm.with_alpha(p.accent, 0.85)), 4.0, 1.2)
}

// Liang-Barsky open-interior segment-vs-AABB test (grazing the outer corridor boundary returns false).
@(private = "file")
_seg_hits_rect_open :: proc(a, b, rmin, rmax: im.Vec2) -> bool {
	eps :: f32(0.25)
	x0 := rmin.x + eps
	x1 := rmax.x - eps
	y0 := rmin.y + eps
	y1 := rmax.y - eps
	if x0 >= x1 || y0 >= y1 do return false

	t_min: f32 = 0.0
	t_max: f32 = 1.0

	dx := b.x - a.x
	if abs(dx) < 1e-6 {
		if a.x <= x0 || a.x >= x1 do return false
	} else {
		tx1 := (x0 - a.x) / dx
		tx2 := (x1 - a.x) / dx
		t_min = max(t_min, min(tx1, tx2))
		t_max = min(t_max, max(tx1, tx2))
	}

	dy := b.y - a.y
	if abs(dy) < 1e-6 {
		if a.y <= y0 || a.y >= y1 do return false
	} else {
		ty1 := (y0 - a.y) / dy
		ty2 := (y1 - a.y) / dy
		t_min = max(t_min, min(ty1, ty2))
		t_max = min(t_max, max(ty1, ty2))
	}

	return t_max > t_min + 1e-4
}

@(private = "file")
_append_route_pt :: proc(r: ^Canvas_Wire_Route, pt: im.Vec2) {
	if r.count > 0 {
		last := r.pts[r.count - 1]
		if abs(pt.x - last.x) < 0.25 && abs(pt.y - last.y) < 0.25 {
			return
		}
	}
	if r.count >= 2 {
		p0 := r.pts[r.count - 2]
		p1 := r.pts[r.count - 1]
		// Collapse strictly collinear consecutive orthogonal OR diagonal forward segments
		v1 := p1 - p0
		v2 := pt - p1
		cross := abs(v1.x * v2.y - v1.y * v2.x)
		dot   := v1.x * v2.x + v1.y * v2.y
		l1    := math.hypot(v1.x, v1.y)
		l2    := math.hypot(v2.x, v2.y)
		if dot >= 0.0 && cross <= 0.02 * max(l1 * l2, 1.0) {
			r.pts[r.count - 1] = pt
			return
		}
	}
	if r.count < len(r.pts) {
		r.pts[r.count] = pt
		r.count += 1
	}
}

@(private = "file")
_route_total_length :: proc(r: Canvas_Wire_Route) -> f32 {
	if r.count < 2 do return 0.0
	tot: f32 = 0.0
	for i in 0 ..< r.count - 1 {
		d := r.pts[i + 1] - r.pts[i]
		tot += math.hypot(d.x, d.y)
	}
	return tot
}

@(private = "file")
_route_find_hit :: proc(
	r: Canvas_Wire_Route,
	obstacles: []Canvas_Obstacle_Rect,
	ignore_a, ignore_b: int,
	pad: f32,
	include_endpoints_on_inner_segs: bool,
) -> (hit: bool, obs_idx: int, seg_idx: int) {
	if r.count < 2 || len(obstacles) == 0 do return false, -1, -1
	last_seg := r.count - 2
	for s in 0 ..< r.count - 1 {
		a := r.pts[s]
		b := r.pts[s + 1]
		for obs, oi in obstacles {
			if obs.node_id == ignore_a {
				if !include_endpoints_on_inner_segs || s == 0 do continue
			}
			if obs.node_id == ignore_b {
				if !include_endpoints_on_inner_segs || s == last_seg do continue
			}
			rmin := obs.min - im.Vec2{pad, pad}
			rmax := obs.max + im.Vec2{pad, pad}
			if _seg_hits_rect_open(a, b, rmin, rmax) {
				return true, oi, s
			}
		}
	}
	return false, -1, -1
}

@(private = "file")
_seg_hits_any_raw_obs :: proc(
	a, b: im.Vec2,
	obstacles: []Canvas_Obstacle_Rect,
	ignore_a, ignore_b: int,
	include_endpoints: bool,
) -> bool {
	for obs in obstacles {
		if !include_endpoints && (obs.node_id == ignore_a || obs.node_id == ignore_b) do continue
		if _seg_hits_rect_open(a, b, obs.min, obs.max) {
			return true
		}
	}
	return false
}

@(private = "file")
_build_ortho_6pt :: proc(from: im.Vec2, x_out, y_corr, x_in: f32, to: im.Vec2) -> Canvas_Wire_Route {
	r: Canvas_Wire_Route
	_append_route_pt(&r, from)
	_append_route_pt(&r, {x_out, from.y})
	_append_route_pt(&r, {x_out, y_corr})
	_append_route_pt(&r, {x_in, y_corr})
	_append_route_pt(&r, {x_in, to.y})
	_append_route_pt(&r, to)
	return r
}

@(private = "file")
_solve_corridor_route :: proc(
	from, to: im.Vec2,
	x_out_init, x_in_init, y_init: f32,
	dir_y: f32, // -1.0 push upward, +1.0 push downward, 0.0 keep fixed
	pad, zm: f32,
	obstacles: []Canvas_Obstacle_Rect,
	ignore_a, ignore_b: int,
	is_backward: bool,
) -> (route: Canvas_Wire_Route, clear: bool) {
	x_out := x_out_init
	x_in  := x_in_init
	y_c   := y_init
	for _ in 0 ..< 10 {
		route = _build_ortho_6pt(from, x_out, y_c, x_in, to)
		hit, oi, si := _route_find_hit(route, obstacles, ignore_a, ignore_b, pad, is_backward)
		if !hit {
			return route, true
		}
		obs := obstacles[oi]
		// If a vertical exit/entry leg is clipped by an adjacent node, try shifting x_out/x_in into the clear gap first
		a := route.pts[si]
		b := route.pts[si + 1]
		is_vert := abs(a.x - b.x) < 0.25
		if is_vert {
			// Shifting `y_c` can NEVER clear a vertical leg collision (and causes runaway chimney-stack wires!).
			// Shift `x_out` / `x_in` laterally around the obstacle instead, or terminate cleanly if blocked.
			shifted_x := false
			if abs(a.x - x_out) < 0.5 {
				if is_backward {
					cand_x := obs.max.x + pad + 1.0
					if cand_x > x_out + 0.5 && cand_x <= from.x + max(240.0 * zm, pad * 12.0) {
						x_out = cand_x
						shifted_x = true
					}
				} else if x_out > from.x + 4.0 * zm {
					cand_x := obs.min.x - pad - 1.0
					if cand_x >= from.x + 4.0 * zm && cand_x < x_out - 0.5 {
						x_out = cand_x
						shifted_x = true
					}
				}
			}
			if !shifted_x && abs(a.x - x_in) < 0.5 {
				if is_backward {
					cand_x := obs.min.x - pad - 1.0
					if cand_x < x_in - 0.5 && cand_x >= to.x - max(240.0 * zm, pad * 12.0) {
						x_in = cand_x
						shifted_x = true
					}
				} else if x_in < to.x - 4.0 * zm {
					cand_x := obs.max.x + pad + 1.0
					if cand_x <= to.x - 4.0 * zm && cand_x > x_in + 0.5 {
						x_in = cand_x
						shifted_x = true
					}
				}
			}
			if shifted_x do continue
			return route, false
		}
		// Horizontal corridor collision: advance strictly past the blocking obstacle's Y bound (never blind infinite stepping).
		if dir_y < 0.0 {
			next_y := obs.min.y - pad - 1.0
			if next_y < y_c - 0.25 {
				y_c = next_y
			} else {
				return route, false
			}
		} else if dir_y > 0.0 {
			next_y := obs.max.y + pad + 1.0
			if next_y > y_c + 0.25 {
				y_c = next_y
			} else {
				return route, false
			}
		} else {
			return route, false
		}
	}
	route = _build_ortho_6pt(from, x_out, y_c, x_in, to)
	hit, _, _ := _route_find_hit(route, obstacles, ignore_a, ignore_b, pad, is_backward)
	return route, !hit
}

@(private = "file")
_chamfer_electronic_route :: proc(
	backbone: Canvas_Wire_Route,
	cot_angle: f32, // 1.0 for 45°, 0.26794919 for 75°
	pad, zm: f32,
	obstacles: []Canvas_Obstacle_Rect,
	ignore_a, ignore_b: int,
	is_backward: bool,
) -> Canvas_Wire_Route {
	m := backbone.count
	if m <= 2 do return backbone

	out: Canvas_Wire_Route
	_append_route_pt(&out, backbone.pts[0])

	min_stub := max(12.0 * zm, 6.0)
	is_detour := m > 4

	for i in 1 ..< m - 1 {
		prev := backbone.pts[i - 1]
		curr := backbone.pts[i]
		next := backbone.pts[i + 1]

		vin  := curr - prev
		vout := next - curr
		lin  := math.hypot(vin.x, vin.y)
		lout := math.hypot(vout.x, vout.y)
		if lin < 1.0 || lout < 1.0 {
			_append_route_pt(&out, curr)
			continue
		}

		in_h  := abs(vin.x) >= abs(vin.y)
		out_h := abs(vout.x) >= abs(vout.y)
		if in_h == out_h {
			_append_route_pt(&out, curr)
			continue
		}

		avail_in  := (i == 1)     ? max(lin - min(lin * 0.45, min_stub), 0.0)   : lin * 0.5
		avail_out := (i == m - 2) ? max(lout - min(lout * 0.45, min_stub), 0.0) : lout * 0.5
		avail_h   := in_h ? avail_in : avail_out
		avail_v   := in_h ? avail_out : avail_in

		max_v := is_detour ? min(avail_v, max(pad * 0.90, 14.0 * zm)) : avail_v
		max_h := is_detour ? min(avail_h, max(pad * 0.90, 14.0 * zm)) : avail_h

		ch_v := min(max_v, max_h / max(cot_angle, 0.05))
		ch_h := ch_v * cot_angle

		if ch_v < 1.5 * zm || ch_h < 0.8 * zm {
			_append_route_pt(&out, curr)
			continue
		}

		uin  := vin / lin
		uout := vout / lout
		p_before := curr - uin * (in_h ? ch_h : ch_v)
		p_after  := curr + uout * (out_h ? ch_h : ch_v)

		if len(obstacles) > 0 && _seg_hits_any_raw_obs(p_before, p_after, obstacles, ignore_a, ignore_b, is_backward) {
			_append_route_pt(&out, curr)
			continue
		}

		_append_route_pt(&out, p_before)
		_append_route_pt(&out, p_after)
	}

	_append_route_pt(&out, backbone.pts[m - 1])
	return out
}

// Pure, zero-allocation 2D obstacle-avoiding wire router for Orthogonal 90°, Electronic 45°,
// and Electronic 75° (Unreal Electronic Nodes style). Routes cleanly around intermediate,
// source, and destination node cards without slicing through cards.
canvas_route_wire_avoiding_obstacles :: proc(
	from, to: im.Vec2,
	style: Canvas_Wire_Style,
	zoom: f32,
	obstacles: []Canvas_Obstacle_Rect = nil,
	ignore_a: int = -1,
	ignore_b: int = -1,
) -> Canvas_Wire_Route {
	zm   := max(zoom, CANVAS_ZOOM_MIN)
	stub := max(18.0 * zm, 10.0)
	pad  := max(14.0 * zm, 8.0)

	// Locate own source & destination node cards (for clean backward/loop-back clearance)
	has_src := false
	has_dst := false
	src_rect, dst_rect: Canvas_Obstacle_Rect
	for obs in obstacles {
		if ignore_a >= 0 && obs.node_id == ignore_a {
			src_rect = obs
			has_src  = true
		}
		if ignore_b >= 0 && obs.node_id == ignore_b {
			dst_rect = obs
			has_dst  = true
		}
	}

	p_out_x := from.x + stub
	p_in_x  := to.x - stub
	is_backward := p_in_x < p_out_x

	backbone: Canvas_Wire_Route

	if !is_backward {
		// 1. Try clean 4-point forward orthogonal route down the midpoint
		mid_x := (p_out_x + p_in_x) * 0.5
		naive: Canvas_Wire_Route
		_append_route_pt(&naive, from)
		_append_route_pt(&naive, {mid_x, from.y})
		_append_route_pt(&naive, {mid_x, to.y})
		_append_route_pt(&naive, to)

		hit, oi, _ := _route_find_hit(naive, obstacles, ignore_a, ignore_b, pad, false)
		if !hit {
			backbone = naive
		} else {
			// 2. Try simple vertical-lane shift just left or right of the blocking obstacle
			best_r: Canvas_Wire_Route
			best_len := f32(1e18)
			found_clear := false

			blk := obstacles[oi]
			shift_xs := [2]f32{blk.min.x - pad - 1.0, blk.max.x + pad + 1.0}
			for sx in shift_xs {
				if sx >= p_out_x && sx <= p_in_x {
					cand: Canvas_Wire_Route
					_append_route_pt(&cand, from)
					_append_route_pt(&cand, {sx, from.y})
					_append_route_pt(&cand, {sx, to.y})
					_append_route_pt(&cand, to)
					ch, _, _ := _route_find_hit(cand, obstacles, ignore_a, ignore_b, pad, false)
					if !ch {
						clen := _route_total_length(cand)
						if clen < best_len {
							best_len    = clen
							best_r      = cand
							found_clear = true
						}
					}
				}
			}

			// 3. Try 2D corridor detours ABOVE and BELOW the blocking obstacle(s)
			if !found_clear {
				top_r, top_ok := _solve_corridor_route(
					from, to, p_out_x, p_in_x, min(from.y, to.y, blk.min.y - pad - 1.0),
					-1.0, pad, zm, obstacles, ignore_a, ignore_b, false,
				)
				bot_r, bot_ok := _solve_corridor_route(
					from, to, p_out_x, p_in_x, max(from.y, to.y, blk.max.y + pad + 1.0),
					+1.0, pad, zm, obstacles, ignore_a, ignore_b, false,
				)
				top_cost := _route_total_length(top_r) + (top_ok ? 0.0 : 1e6)
				bot_cost := _route_total_length(bot_r) + (bot_ok ? 0.0 : 1e6)
				backbone = top_cost <= bot_cost ? top_r : bot_r
			} else {
				backbone = best_r
			}
		}
	} else {
		// Backward / loop-back wire: clear source card on right, target card on left, and route around cards
		x_out := has_src ? max(p_out_x, src_rect.max.x + pad) : p_out_x
		x_in  := has_dst ? min(p_in_x,  dst_rect.min.x - pad) : p_in_x

		best_r: Canvas_Wire_Route
		best_cost := f32(1e18)

		// Candidate 1: Open horizontal alley BETWEEN source and target when they don't overlap vertically
		has_mid_gap := false
		y_mid: f32 = (from.y + to.y) * 0.5
		if has_src && has_dst {
			if src_rect.max.y + pad < dst_rect.min.y - pad {
				y_mid       = (src_rect.max.y + dst_rect.min.y) * 0.5
				has_mid_gap = true
			} else if dst_rect.max.y + pad < src_rect.min.y - pad {
				y_mid       = (dst_rect.max.y + src_rect.min.y) * 0.5
				has_mid_gap = true
			}
		} else if abs(to.y - from.y) >= 2.0 * pad {
			has_mid_gap = true
		}
		if has_mid_gap {
			mid_r, mid_ok := _solve_corridor_route(
				from, to, x_out, x_in, y_mid,
				0.0, pad, zm, obstacles, ignore_a, ignore_b, true,
			)
			if mid_ok {
				mc := _route_total_length(mid_r)
				if mc < best_cost {
					best_cost = mc
					best_r    = mid_r
				}
			}
		}

		// Candidate 2: Route ABOVE both source & target cards
		y_top_init := min(from.y, to.y) - pad - 1.0
		if has_src do y_top_init = min(y_top_init, src_rect.min.y - pad - 1.0)
		if has_dst do y_top_init = min(y_top_init, dst_rect.min.y - pad - 1.0)
		top_r, top_ok := _solve_corridor_route(
			from, to, x_out, x_in, y_top_init,
			-1.0, pad, zm, obstacles, ignore_a, ignore_b, true,
		)
		top_cost := _route_total_length(top_r) + (top_ok ? 0.0 : 1e6)
		if top_cost < best_cost {
			best_cost = top_cost
			best_r    = top_r
		}

		// Candidate 3: Route BELOW both source & target cards
		y_bot_init := max(from.y, to.y) + pad + 1.0
		if has_src do y_bot_init = max(y_bot_init, src_rect.max.y + pad + 1.0)
		if has_dst do y_bot_init = max(y_bot_init, dst_rect.max.y + pad + 1.0)
		bot_r, bot_ok := _solve_corridor_route(
			from, to, x_out, x_in, y_bot_init,
			+1.0, pad, zm, obstacles, ignore_a, ignore_b, true,
		)
		bot_cost := _route_total_length(bot_r) + (bot_ok ? 0.0 : 1e6)
		if bot_cost < best_cost {
			best_r = bot_r
		}

		backbone = best_r
	}

	#partial switch style {
	case .Electronic_45:
		return _chamfer_electronic_route(backbone, 1.0, pad, zm, obstacles, ignore_a, ignore_b, is_backward)
	case .Electronic_75:
		// cot(75°) = cos(75°)/sin(75°) ≈ 0.26794919 (sleek steep Unreal Electronic Nodes angle)
		return _chamfer_electronic_route(backbone, 0.26794919, pad, zm, obstacles, ignore_a, ignore_b, is_backward)
	}
	return backbone
}

@(private = "file")
_bezier_ctrl_pts :: proc(
	from, to: im.Vec2,
	zm: f32,
	obstacles: []Canvas_Obstacle_Rect = nil,
	ignore_a: int = -1,
	ignore_b: int = -1,
) -> (c1, c2: im.Vec2) {
	d := clamp(abs(to.x - from.x) * 0.5, 32.0 * zm, 130.0 * zm)
	if to.x < from.x {
		d = clamp(abs(to.x - from.x) * 0.45 + 48.0 * zm, 64.0 * zm, 180.0 * zm)
	}
	c1 = from + im.Vec2{d, 0}
	c2 = to - im.Vec2{d, 0}
	if len(obstacles) > 0 {
		// Check if naive Bezier chord crosses an intermediate node card; if so, arch control points into clear corridor
		mid := _bezier(from, c1, c2, to, 0.5)
		blocked := false
		for obs in obstacles {
			if obs.node_id == ignore_a || obs.node_id == ignore_b do continue
			if _seg_hits_rect_open(from, mid, obs.min, obs.max) || _seg_hits_rect_open(mid, to, obs.min, obs.max) {
				blocked = true
				break
			}
		}
		if blocked {
			detour := canvas_route_wire_avoiding_obstacles(from, to, .Orthogonal_90, zm, obstacles, ignore_a, ignore_b)
			if detour.count >= 5 {
				y_corr := detour.pts[2].y
				c1.y = from.y + (y_corr - from.y) * 1.15
				c2.y = to.y + (y_corr - to.y) * 1.15
			}
		}
	}
	return c1, c2
}

@(private = "file")
_seg_dist :: proc(pt, a, b: im.Vec2) -> f32 {
	ab := b - a
	len_sq := ab.x * ab.x + ab.y * ab.y
	if len_sq < 0.0001 {
		d := pt - a
		return math.hypot(d.x, d.y)
	}
	t := clamp(((pt.x - a.x) * ab.x + (pt.y - a.y) * ab.y) / len_sq, 0.0, 1.0)
	proj := a + ab * t
	d := pt - proj
	return math.hypot(d.x, d.y)
}

@(private = "file")
_route_segment_lengths :: #force_inline proc(r: Canvas_Wire_Route) -> (lens: [15]f32, tot: f32) {
	if r.count <= 1 do return
	n_seg := min(r.count - 1, len(lens))
	for i in 0 ..< n_seg {
		d := r.pts[i + 1] - r.pts[i]
		l := math.hypot(d.x, d.y)
		lens[i] = l
		tot += l
	}
	return
}

@(private = "file")
_sample_route_cached :: #force_inline proc(r: Canvas_Wire_Route, lens: ^[15]f32, tot: f32, t: f32) -> im.Vec2 {
	if r.count <= 0 do return {}
	if r.count == 1 || tot < 0.001 do return r.pts[0]
	n_seg := min(r.count - 1, len(lens^))
	target := clamp(t, 0.0, 1.0) * tot
	for i in 0 ..< n_seg {
		l := lens[i]
		if target <= l || i == n_seg - 1 {
			u := l > 0.0001 ? clamp(target / l, 0.0, 1.0) : 0.0
			return r.pts[i] + (r.pts[i + 1] - r.pts[i]) * u
		}
		target -= l
	}
	return r.pts[r.count - 1]
}

@(private = "file")
_sample_route :: proc(r: Canvas_Wire_Route, t: f32) -> im.Vec2 {
	lens, tot := _route_segment_lengths(r)
	return _sample_route_cached(r, &lens, tot, t)
}

// Minimum screen distance from `pt` to the routed wire curve/polyline between `from` and `to`.
canvas_dist_point_to_wire :: proc(
	pt, from, to: im.Vec2,
	style: Canvas_Wire_Style,
	zoom: f32,
	obstacles: []Canvas_Obstacle_Rect = nil,
	ignore_a: int = -1,
	ignore_b: int = -1,
) -> f32 {
	zm := max(zoom, CANVAS_ZOOM_MIN)
	switch style {
	case .Electronic_45, .Electronic_75, .Orthogonal_90:
		route := canvas_route_wire_avoiding_obstacles(from, to, style, zm, obstacles, ignore_a, ignore_b)
		best := f32(1e9)
		for s in 0 ..< route.count - 1 {
			best = min(best, _seg_dist(pt, route.pts[s], route.pts[s + 1]))
		}
		return best
	case .Electric_Jagged:
		return _seg_dist(pt, from, to)
	case .Smooth_Bezier:
		c1, c2 := _bezier_ctrl_pts(from, to, zm, obstacles, ignore_a, ignore_b)
		best := f32(1e9)
		prev := from
		for s in 1 ..= 10 {
			cur := _bezier(from, c1, c2, to, f32(s) / 10.0)
			best = min(best, _seg_dist(pt, prev, cur))
			prev = cur
		}
		return best
	}
	return _seg_dist(pt, from, to)
}

// Unified wire renderer supporting Smooth Bezier, Electronic 45°, Electronic 75° (Unreal
@(private = "file")
_wire_anim_last_frame: i32 = -1

// Returns true when any visible node graph rendered animated flow beads or electric wires
// on the current or immediately preceding frame so the editor loop keeps animating smoothly
// even while the user's mouse is stationary.
canvas_has_active_wire_anim :: proc() -> bool {
	if im.GetCurrentContext() == nil do return false
	cur := im.GetFrameCount()
	return _wire_anim_last_frame >= 0 && cur - _wire_anim_last_frame <= 1
}

Canvas_Wire_Route_Req :: struct {
	from:     im.Vec2,
	to:       im.Vec2,
	ignore_a: int,
	ignore_b: int,
}

@(private = "file")
_Wire_Batch_Ctx :: struct {
	reqs:      []Canvas_Wire_Route_Req,
	out:       []Canvas_Wire_Route,
	style:     Canvas_Wire_Style,
	zm:        f32,
	obstacles: []Canvas_Obstacle_Rect,
}

@(private = "file")
_wire_batch_worker :: proc(start, end: int, ud: rawptr) {
	c := (^_Wire_Batch_Ctx)(ud)
	hi := min(end, min(len(c.reqs), len(c.out)))
	for i := max(start, 0); i < hi; i += 1 {
		r := c.reqs[i]
		c.out[i] = canvas_route_wire_avoiding_obstacles(r.from, r.to, c.style, c.zm, c.obstacles, r.ignore_a, r.ignore_b)
	}
}

// Computes obstacle-avoiding polyline wire routes across the multi-core `engine.job_parallel_for`
// worker pool so large Blueprint/Material graphs keep wire pathfinding off the main thread.
canvas_route_wires_batch_parallel :: proc(
	reqs:      []Canvas_Wire_Route_Req,
	out:       []Canvas_Wire_Route,
	style:     Canvas_Wire_Style,
	zoom:      f32,
	obstacles: []Canvas_Obstacle_Rect,
) {
	n := min(len(reqs), len(out))
	if n <= 0 do return
	is_poly := (style == .Electronic_45 || style == .Electronic_75 || style == .Orthogonal_90)
	if !is_poly do return
	zm := max(zoom, CANVAS_ZOOM_MIN)
	ctx := _Wire_Batch_Ctx{
		reqs      = reqs[:n],
		out       = out[:n],
		style     = style,
		zm        = zm,
		obstacles = obstacles,
	}
	if n >= 12 && engine.job_system_worker_count() > 0 {
		batch := max(n / 8, 4)
		engine.job_parallel_for(n, batch, _wire_batch_worker, &ctx, .Frame)
	} else {
		_wire_batch_worker(0, n, &ctx)
	}
}

// Electronic Nodes style), Orthogonal 90°, and Electric Jagged styles with 2D node obstacle
// avoidance, crisp dark outer casing, soft glow halo, animated flow beads, and midpoint label.
canvas_draw_wire :: proc(
	dl: ^im.DrawList,
	from, to: im.Vec2,
	col: u32,
	style: Canvas_Wire_Style = .Smooth_Bezier,
	thickness: f32 = 2.0,
	flow: f32 = 0.0,
	zoom: f32 = 1.0,
	label: cstring = nil,
	draw_arrow: bool = false,
	obstacles: []Canvas_Obstacle_Rect = nil,
	ignore_a: int = -1,
	ignore_b: int = -1,
	pre_route: ^Canvas_Wire_Route = nil,
	draw_halo: bool = true,
	max_beads: int = 8,
	clip_min: im.Vec2 = {},
	clip_max: im.Vec2 = {},
) {
	zm := max(zoom, CANVAS_ZOOM_MIN)
	th := thickness * zm
	casing_col := im.GetColorU32ImVec4({0.04, 0.05, 0.08, 0.88})
	halo_col   := (col & 0x00FFFFFF) | (u32(42) << 24)
	has_clip   := clip_max.x > clip_min.x && clip_max.y > clip_min.y
	want_beads := flow > 0.001 && zm >= 0.40 && max_beads > 0
	if (want_beads || style == .Electric_Jagged) && im.GetCurrentContext() != nil {
		_wire_anim_last_frame = im.GetFrameCount()
	}

	c1, c2: im.Vec2
	route: Canvas_Wire_Route
	is_poly_style := (style == .Electronic_45 || style == .Electronic_75 || style == .Orthogonal_90)
	if is_poly_style {
		if pre_route != nil && pre_route.count >= 2 {
			route = pre_route^
		} else {
			route = canvas_route_wire_avoiding_obstacles(from, to, style, zm, obstacles, ignore_a, ignore_b)
		}
	} else if style == .Smooth_Bezier {
		c1, c2 = _bezier_ctrl_pts(from, to, zm, obstacles, ignore_a, ignore_b)
	}

	use_halo := draw_halo && zm >= 0.45
	switch style {
	case .Smooth_Bezier:
		if use_halo do im.DrawList_AddBezierCubic(dl, from, c1, c2, to, halo_col, th + 4.0 * zm)
		im.DrawList_AddBezierCubic(dl, from, c1, c2, to, casing_col, th + 2.2 * zm)
		im.DrawList_AddBezierCubic(dl, from, c1, c2, to, col, th)
	case .Electronic_45, .Electronic_75, .Orthogonal_90:
		if route.count >= 2 {
			if use_halo do im.DrawList_AddPolyline(dl, &route.pts[0], i32(route.count), halo_col, th + 4.4 * zm, {})
			im.DrawList_AddPolyline(dl, &route.pts[0], i32(route.count), casing_col, th + 2.6 * zm, {})
			im.DrawList_AddPolyline(dl, &route.pts[0], i32(route.count), col, th, {})
		}
	case .Electric_Jagged:
		segments :: 14
		prev_pt := from
		t_sec := f32(im.GetTime())
		dx := to.x - from.x
		dy := to.y - from.y
		len_w := max(math.sqrt(dx * dx + dy * dy), 1.0)
		nx := -dy / len_w
		ny :=  dx / len_w
		for s := 1; s <= segments; s += 1 {
			t := f32(s) / f32(segments)
			bx := from.x + dx * t
			by := from.y + dy * t
			if s < segments {
				envelope := math.sin(t * math.PI)
				jitter := (math.sin(t * 37.0 + t_sec * 24.0 + from.x * 0.13) * 0.65 +
				           math.cos(t * 73.0 - t_sec * 39.0 + from.y * 0.17) * 0.35) * 8.5 * envelope * zm
				bx += nx * jitter
				by += ny * jitter
			}
			next_pt := im.Vec2{bx, by}
			if use_halo do im.DrawList_AddLine(dl, prev_pt, next_pt, halo_col, th + 4.0 * zm)
			im.DrawList_AddLine(dl, prev_pt, next_pt, col, th)
			prev_pt = next_pt
		}
	}

	if draw_arrow {
		prev: im.Vec2
		if is_poly_style && route.count >= 2 {
			prev = route.pts[route.count - 2]
		} else if style == .Smooth_Bezier {
			prev = _bezier(from, c1, c2, to, 0.92)
		} else {
			prev = from
		}
		dir := to - prev
		dl_len := math.hypot(dir.x, dir.y)
		if dl_len < 0.001 {
			dir = {1.0, 0.0}
		} else {
			dir /= dl_len
		}
		perp := im.Vec2{-dir.y, dir.x}
		arrow_len := 9.5 * zm
		arrow_hw  := 4.8 * zm
		tip := to
		b1  := to - dir * arrow_len + perp * arrow_hw
		b2  := to - dir * arrow_len - perp * arrow_hw
		im.DrawList_AddTriangleFilled(dl, tip, b1, b2, col)
	}

	route_lens: [15]f32
	route_tot:  f32
	route_lens_ready := false
	if want_beads {
		if is_poly_style {
			route_lens, route_tot = _route_segment_lengths(route)
			route_lens_ready = true
		}
		span := route_tot if is_poly_style else max(abs(to.x - from.x), abs(to.y - from.y))
		n := clamp(int(span / (BEAD_SPACING * zm)), 1, max_beads)
		phase := f32(math.mod(im.GetTime() * f64((0.25 + 0.75 * flow) * BEAD_SPEED), 1))
		r := (thickness + 0.7) * zm
		bead := (col & 0x00FFFFFF) | (u32(clamp(105 + 150 * flow, 0, 255)) << 24)
		want_bead_halo := draw_halo && flow >= 0.65 && zm >= 0.60
		bead_halo := (col & 0x00FFFFFF) | (u32(clamp(45 + 70 * flow, 0, 255)) << 24)
		segs: i32 = 6 if r < 3.5 else 8
		pad_r := r + (2.5 * zm if want_bead_halo else 0.5)
		for i in 0 ..< n {
			t := math.mod(phase + f32(i) / f32(n), 1)
			pt: im.Vec2
			if is_poly_style {
				pt = _sample_route_cached(route, &route_lens, route_tot, t)
			} else if style == .Smooth_Bezier {
				pt = _bezier(from, c1, c2, to, t)
			} else {
				pt = from + (to - from) * t
			}
			if has_clip {
				if pt.x + pad_r < clip_min.x || pt.x - pad_r > clip_max.x || pt.y + pad_r < clip_min.y || pt.y - pad_r > clip_max.y {
					continue
				}
			}
			if want_bead_halo {
				im.DrawList_AddCircleFilled(dl, pt, r + 2.0 * zm, bead_halo, segs)
			}
			im.DrawList_AddCircleFilled(dl, pt, r, bead, segs)
		}
	}

	if label != nil && zm >= 0.45 {
		p := thm.palette()
		mid: im.Vec2
		if is_poly_style {
			if !route_lens_ready {
				route_lens, route_tot = _route_segment_lengths(route)
			}
			mid = _sample_route_cached(route, &route_lens, route_tot, 0.5)
		} else if style == .Smooth_Bezier {
			mid = _bezier(from, c1, c2, to, 0.5)
		} else {
			mid = (from + to) * 0.5
		}
		font_sz := max(im.GetFontSize() * zm * 0.9, 7)
		ts := im.CalcTextSize(label) * (font_sz / max(im.GetFontSize(), 1.0))
		lpos := mid + im.Vec2{-ts.x * 0.5, -font_sz - 4 * zm}
		p_min := lpos - im.Vec2{5, 2} * zm
		p_max := lpos + ts + im.Vec2{5, 2} * zm
		im.DrawList_AddRectFilled(dl, p_min, p_max, im.GetColorU32ImVec4(p.bg_popup), 4.0 * zm)
		im.DrawList_AddRect(dl, p_min, p_max, im.GetColorU32ImVec4(p.border_subtle), 4.0 * zm, 1.0)
		im.DrawList_AddTextImFontPtr(dl, im.GetFont(), font_sz, lpos, im.GetColorU32ImVec4(p.text_primary), label)
	}
}

// Bezier/Electronic/Orthogonal/Electric edge between two port positions (screen coords).
canvas_link :: proc(
	cv: ^Node_Canvas,
	from, to: im.Vec2,
	col: u32,
	thickness: f32 = 1.5,
	flow: f32 = 0,
	label: cstring = nil,
	draw_arrow: bool = false,
	obstacles: []Canvas_Obstacle_Rect = nil,
	ignore_a: int = -1,
	ignore_b: int = -1,
	pre_route: ^Canvas_Wire_Route = nil,
	draw_halo: bool = true,
	max_beads: int = 8,
) {
	dl := im.GetWindowDrawList()
	cmin := cv.origin
	cmax := cv.origin + cv.size
	canvas_draw_wire(dl, from, to, col, cv.wire_style, thickness, flow, cv.zoom, label, draw_arrow, obstacles, ignore_a, ignore_b, pre_route, draw_halo, max_beads, cmin, cmax)
}

// Screen pixels between flowing beads at zoom 1.
BEAD_SPACING :: f32(26)
// Bead travel, in edge-lengths per second at full weight.
BEAD_SPEED :: f32(0.75)

@(private = "file")
_bezier :: proc(p0, p1, p2, p3: im.Vec2, t: f32) -> im.Vec2 {
	u := 1 - t
	return p0 * (u * u * u) + p1 * (3 * u * u * t) + p2 * (3 * u * t * t) + p3 * (t * t * t)
}

// Multiplies a colour toward black, for a muted fill of the same hue.
@(private = "file")
_scale :: proc(c: im.Vec4, f: f32, a: f32) -> im.Vec4 {
	return im.Vec4{c.x * f, c.y * f, c.z * f, a}
}

// Mixes a colour toward white, for a bright border of the same hue.
@(private = "file")
_tint :: proc(c: im.Vec4, t: f32, a: f32 = 1) -> im.Vec4 {
	return im.Vec4{c.x + (1 - c.x) * t, c.y + (1 - c.y) * t, c.z + (1 - c.z) * t, a}
}
