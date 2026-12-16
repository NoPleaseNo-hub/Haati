package cad_csg_editor

// Movable/dockable CAD left rail & popover shell plus CSG drawers (Draw, Booleans, `.fmesh` Kitbash, Bake/IO).

import "base:runtime"
import "core:fmt"
import "core:math"
import "core:math/linalg"
import "core:os"
import "core:strings"
import im "haati:external/odin-imgui"
import engine "haati:engine"
import "haati:editor/icons"
import thm "haati:editor/theme"
import "haati:editor/undo"
import "haati:editor/widgets"
import wnd "haati:editor/window"
import cad_csg "haati:packages/cad_csg"
import hooks "haati:editor/plugin_hooks"

// ============================================================================
// MOVABLE, DOCKABLE (LEFT / RIGHT / FLOAT) & RESIZABLE CAD RAIL + DRAWER
// ============================================================================

draw_cad_left_drawer :: proc(img_min, img_max: im.Vec2, left_top_offset: f32 = 0, right_top_offset: f32 = 0) {
	_ensure_mesh_ed_init()
	_sync_viewport_mode()
	_mesh_ed.drawer_hovered = false

	_draw_csg_bool_preview_bar(img_min, img_max)

	in_cad_mode := (hooks.rig_get_viewport_mode() == .CAD_Blockout)
	if !in_cad_mode {
		_mesh_ed.drawer_anim_t   = 0.0
		_mesh_ed.obstruct_active = false
		_mesh_ed.dragging_rail   = false
		_mesh_ed.resizing_drawer = false
		return
	}

	// Always draw the docked Bottom CAD Command-Line & Live Telemetry Pill while in CAD Mode!
	draw_cad_bottom_telemetry_hud(img_min, img_max)

	// Smoothly animate slide-out width of the active category popover panel
	target_t: f32 = 1.0 if _mesh_ed.drawer_open else 0.0
	dt := clamp(im.GetIO().DeltaTime, 0.001, 0.1)
	_mesh_ed.drawer_anim_t = linalg.lerp(_mesh_ed.drawer_anim_t, target_t, clamp(dt * 16.0, 0.0, 1.0))
	if abs(_mesh_ed.drawer_anim_t - target_t) < 0.01 {
		_mesh_ed.drawer_anim_t = target_t
	}

	p      := thm.palette()
	mp     := im.GetIO().MousePos
	rail_w := thm.px(44.0)
	is_csg := (_mesh_ed.workspace_tab == .CSG_Editor)
	rail_h := thm.px(328.0 if !is_csg else 292.0)

	if cad_csg.csg_settings.cad_drawer_width < 296.0 {
		cad_csg.csg_settings.cad_drawer_width = 348.0
	}
	min_drawer_px := thm.px(296.0)
	max_allowed_w := clamp(img_max.x - img_min.x - rail_w - thm.px(24.0), min_drawer_px, thm.px(580.0))
	drawer_full_w := clamp(thm.px(cad_csg.csg_settings.cad_drawer_width), min_drawer_px, max_allowed_w)
	cur_w         := drawer_full_w * _mesh_ed.drawer_anim_t

	dock_side := CAD_Dock_Side(clamp(cad_csg.csg_settings.cad_dock_side, 0, 2))
	snap_zone_px := thm.px(36.0)

	// Update active rail/header drag before computing frame geometry
	effective_side := dock_side
	if _mesh_ed.dragging_rail {
		_mesh_ed.drawer_hovered = true
		im.SetMouseCursor(.ResizeAll)
		margin    :: f32(6.0)
		bot_limit := max(img_max.y - 38.0, img_min.y + 120.0)
		rh        := min(rail_h, max(bot_limit - (img_min.y + margin), 120.0))
		span_x    := max((img_max.x - margin) - (img_min.x + margin) - rail_w, 1.0)
		span_y    := max(bot_limit - (img_min.y + margin) - rh, 1.0)
		target_p  := mp - _mesh_ed.drag_grab_off
		cad_csg.csg_settings.cad_float_x = clamp((target_p.x - (img_min.x + margin)) / span_x, 0.0, 1.0)
		cad_csg.csg_settings.cad_float_y = clamp((target_p.y - (img_min.y + margin)) / span_y, 0.0, 1.0)
		effective_side = .Floating

		if !im.IsMouseDown(.Left) {
			_mesh_ed.dragging_rail = false
			if mp.x <= img_min.x + snap_zone_px {
				cad_csg.csg_settings.cad_dock_side = u8(CAD_Dock_Side.Left)
				effective_side = .Left
			} else if mp.x >= img_max.x - snap_zone_px {
				cad_csg.csg_settings.cad_dock_side = u8(CAD_Dock_Side.Right)
				effective_side = .Right
			} else {
				cad_csg.csg_settings.cad_dock_side = u8(CAD_Dock_Side.Floating)
				effective_side = .Floating
			}
		} else {
			// Draw crisp Left / Right snap-dock preview bands on Scene3D while dragging
			scene_dl := im.GetWindowDrawList()
			hot_l := mp.x <= img_min.x + snap_zone_px
			hot_r := mp.x >= img_max.x - snap_zone_px
			l_min := im.Vec2{img_min.x + 4.0, img_min.y + max(42.0, left_top_offset + 12.0)}
			l_max := im.Vec2{img_min.x + 4.0 + rail_w, max(img_max.y - 38.0, l_min.y + 80.0)}
			r_min := im.Vec2{img_max.x - 4.0 - rail_w, img_min.y + max(42.0, right_top_offset + 12.0)}
			r_max := im.Vec2{img_max.x - 4.0, max(img_max.y - 38.0, r_min.y + 80.0)}
			im.DrawList_AddRectFilled(scene_dl, l_min, l_max, im.GetColorU32ImVec4(thm.with_alpha(p.accent, hot_l ? 0.36 : 0.10)), 6.0)
			im.DrawList_AddRect(scene_dl, l_min, l_max, im.GetColorU32ImVec4(thm.with_alpha(p.accent, hot_l ? 0.90 : 0.35)), 6.0, hot_l ? 2.0 : 1.0)
			im.DrawList_AddRectFilled(scene_dl, r_min, r_max, im.GetColorU32ImVec4(thm.with_alpha(p.accent, hot_r ? 0.36 : 0.10)), 6.0)
			im.DrawList_AddRect(scene_dl, r_min, r_max, im.GetColorU32ImVec4(thm.with_alpha(p.accent, hot_r ? 0.90 : 0.35)), 6.0, hot_r ? 2.0 : 1.0)
		}
	}

	layout := compute_cad_drawer_layout(
		img_min, img_max,
		left_top_offset, right_top_offset,
		effective_side,
		{cad_csg.csg_settings.cad_float_x, cad_csg.csg_settings.cad_float_y},
		rail_w, rail_h,
		cur_w, thm.px(600.0),
	)
	_mesh_ed.obstruct_min    = layout.obstruct_min
	_mesh_ed.obstruct_max    = layout.obstruct_max
	_mesh_ed.obstruct_active = true

	rail_bg := thm.with_alpha(p.bg_panel, p.is_light ? f32(0.95) : f32(0.94))
	card_bg := thm.with_alpha(p.bg_elevated, p.is_light ? f32(0.97) : f32(0.96))
	bdr_col := thm.with_alpha(p.accent, p.is_light ? f32(0.50) : f32(0.68))

	// ------------------------------------------------------------------------
	// 1. SLIM 44PX ICON RAIL (Movable via top grip; snap-docks Left or Right!)
	// ------------------------------------------------------------------------
	rail_sz := layout.rail_max - layout.rail_min
	im.SetCursorScreenPos(layout.rail_min)
	im.PushStyleColorImVec4(.ChildBg, rail_bg)
	im.PushStyleColorImVec4(.Border, bdr_col)
	im.PushStyleVar(.ChildRounding, 7.0)
	im.PushStyleVar(.ChildBorderSize, 1.0)
	im.PushStyleVarImVec2(.WindowPadding, {5, 4})

	if im.BeginChild("##cad_multi_drawer_rail", {rail_sz.x, max(rail_sz.y, 1.0)}, {.Borders}, {.NoScrollbar, .NoScrollWithMouse}) {
		if im.IsWindowHovered(im.HoveredFlags_AllowWhenBlockedByActiveItem | im.HoveredFlags_ChildWindows) {
			_mesh_ed.drawer_hovered = true
		}

		btn_w := rail_w - thm.px(10.0)
		rail_btn_h := thm.px(32.0)

		// Dedicated 6-dot Drag Grip at top of rail (drag to float or snap Left/Right; double-click flips side!)
		grip_min := im.GetCursorScreenPos()
		grip_sz  := im.Vec2{btn_w, thm.px(15.0)}
		im.InvisibleButton("##cad_rail_drag_grip", grip_sz)
		grip_hov := im.IsItemHovered({})
		if grip_hov {
			im.SetMouseCursor(.ResizeAll)
			if im.IsMouseDoubleClicked(.Left) {
				next_s: CAD_Dock_Side = .Right if dock_side == .Left else .Left
				cad_csg.csg_settings.cad_dock_side = u8(next_s)
			}
		}
		if im.IsItemActive() && im.IsMouseDragging(.Left, 2.0) && !_mesh_ed.dragging_rail {
			_mesh_ed.dragging_rail = true
			_mesh_ed.drag_grab_off = mp - layout.rail_min
		}
		grip_col := im.GetColorU32(grip_hov || _mesh_ed.dragging_rail ? .Text : .TextDisabled)
		widgets.icon_draw_centered(icons.ICON_MD_DRAG_HANDLE, grip_min, grip_min + grip_sz, grip_col)
		widgets.tooltip("Drag to move CAD toolbar anywhere in Scene3D (drag to Left/Right edge to dock, double-click to flip side)")

		// Workspace Mode Switcher Icon (`CSG` vs `Mesh` crisp isometric vector symbol)
		ws_col := im.Vec4{0.18, 0.54, 0.78, 0.98} if is_csg else im.Vec4{0.82, 0.48, 0.16, 0.98}
		ws_tip: cstring = "Active Workspace: CSG Blockout Mode (click to switch to Polygon Mesh Mode)" if is_csg else "Active Workspace: Polygon Mesh Mode (click to switch to CSG Blockout Mode)"
		if widgets.cad_symbol_button(.CSG_Mode if is_csg else .Mesh_Mode, "##cad_dock_ws", {btn_w, thm.px(28.0)}, ws_tip, true, ws_col) {
			set_workspace_tab(.Mesh_Editor if is_csg else .CSG_Editor)
		}

		im.Separator()

		if is_csg {
			csg_drawers := [5]struct {
				id:       CAD_CSG_Drawer,
				use_vec:  bool,
				vec_sym:  widgets.CAD_Vector_Symbol,
				glyph:    cstring,
				btn_id:   cstring,
				tip:      cstring,
				col:      im.Vec4,
			}{
				{.Draw_Brushes,  false, .Spline,   icons.ICON_MD_DRAW,          "##csg_d1", "1. CSG Draw & Brushes: Active tool settings for Spline (1), Box (2), Extrude (3), Mesh Stamp (4), Clip Plane (5), Soft Deform (6).", {0.18, 0.54, 0.80, 0.98}},
				{.Booleans,      true,  .Subtract, "",                          "##csg_d2", "2. CSG Booleans: Ctrl+Click 2+ CSG Volumes in Scene3D for A + B (Union), A - B (Subtract), A & B (Intersect).",      {0.82, 0.36, 0.22, 0.98}},
				{.Faker_Mesh, false, .Box_Shape,icons.ICON_MD_BRICK,         "##csg_d3", "3. Faker CSG (.fmesh): Bind, auto-fit & configure destructible meshes.",                                             {0.16, 0.68, 0.52, 0.98}},
				{.Bake_Convert,  false, .CSG_Mode, icons.ICON_MD_STACK_HEXAGON, "##csg_d4", "4. CSG Bake & Convert: Bake & Save CSG, Convert CSG -> Editable Mesh, SDF Wrap Switcher & Destruction Backend.",     {0.20, 0.62, 0.40, 0.98}},
				{.Mat_Deform,    false, .Soft_Deform, icons.ICON_MD_PALETTE,    "##csg_d5", "5. Physical Material DataTable, Procedural Texture Studio & Soft Deformer / Bend Brush.",                              {0.78, 0.28, 0.72, 0.98}},
			}
			for item in csg_drawers {
				is_sel := (_mesh_ed.active_csg_drawer == item.id)
				col := item.col
				if is_sel && !_mesh_ed.drawer_open do col.w = 0.55
				clicked := item.use_vec \
					? widgets.cad_symbol_button(item.vec_sym, item.btn_id, {btn_w, rail_btn_h}, item.tip, is_sel, col) \
					: widgets.rect_icon_button(item.glyph, item.btn_id, {btn_w, rail_btn_h}, item.tip, is_sel, col)
				if clicked {
					if _mesh_ed.active_csg_drawer == item.id {
						_mesh_ed.drawer_open = !_mesh_ed.drawer_open
					} else {
						_mesh_ed.active_csg_drawer = item.id
						_mesh_ed.drawer_open = true
						if item.id == .Booleans {
							deactivate_cad_tool()
						}
					}
				}
			}
		} else {
			poly_sym: widgets.CAD_Vector_Symbol = .Face_Mode
			switch _mesh_ed.select_mode {
			case .Vertex: poly_sym = .Vertex_Mode
			case .Edge:   poly_sym = .Edge_Mode
			case .Face:   poly_sym = .Face_Mode
			case .Object: poly_sym = .Object_Mode
			}
			mesh_drawers := [6]struct {
				id:       CAD_Mesh_Drawer,
				use_vec:  bool,
				vec_sym:  widgets.CAD_Vector_Symbol,
				glyph:    cstring,
				btn_id:   cstring,
				tip:      cstring,
				col:      im.Vec4,
			}{
				{.Shapes,     false, .Box_Shape, icons.ICON_MD_SHAPES,        "##msh_d1", "1. Shapes & Wireframe: Spawn Box, Cyl, Sphere, Cone, Torus, Wedge, Stairs, Car Wireframe & 3D Sketch.",        {0.18, 0.58, 0.46, 0.98}},
				{.Poly_Edit,  true,  poly_sym,   "",                          "##msh_d2", "2. Poly Edit: [1] Vert, [2] Edge, [3] Face, [4] Object modes + Extrude, Inset, Bevel, Loop Cut, Weld.",        {0.20, 0.56, 0.82, 0.98}},
				{.Booleans,   true,  .Union,     "",                          "##msh_d3", "3. Mesh Booleans: Ctrl+Click 2+ Meshes in Scene3D for A + B (Union), A - B (Subtract), A & B (Intersect).",    {0.82, 0.36, 0.22, 0.98}},
				{.UV_Suite,   false, .Face_Mode, icons.ICON_MD_GRID_4X4,      "##msh_d4", "4. UV Suite: Open 2D UV Editor Window + Box/Planar/Cylinder/Sphere/Auto-Islands Unwrap & Pack.",               {0.22, 0.64, 0.78, 0.98}},
				{.Convert,    false, .CSG_Mode,  icons.ICON_MD_STACK_HEXAGON, "##msh_d5", "5. Save & Convert: Save Mesh (.glb + .obj), Multi-Pass Auto-Fix & SDF / CSG Wrapper.",                         {0.78, 0.52, 0.18, 0.98}},
				{.Mat_Deform, false, .Soft_Deform, icons.ICON_MD_PALETTE,     "##msh_d6", "6. Physical Material DataTable, Procedural Texture Studio & Soft Deformer Debug.",                             {0.78, 0.28, 0.72, 0.98}},
			}
			for item in mesh_drawers {
				is_sel := (_mesh_ed.active_mesh_drawer == item.id)
				col := item.col
				if is_sel && !_mesh_ed.drawer_open do col.w = 0.55
				clicked := item.use_vec \
					? widgets.cad_symbol_button(item.vec_sym, item.btn_id, {btn_w, rail_btn_h}, item.tip, is_sel, col) \
					: widgets.rect_icon_button(item.glyph, item.btn_id, {btn_w, rail_btn_h}, item.tip, is_sel, col)
				if clicked {
					if _mesh_ed.active_mesh_drawer == item.id {
						_mesh_ed.drawer_open = !_mesh_ed.drawer_open
					} else {
						_mesh_ed.active_mesh_drawer = item.id
						_mesh_ed.drawer_open = true
						if item.id == .Booleans {
							_mesh_ed.select_mode = .Object
							_mesh_ed.wire_draw_mode = false
							_clear_active_op()
						}
					}
				}
			}
		}

		im.Separator()
		exp_glyph: cstring
		if layout.drawer_opens_left {
			exp_glyph = icons.ICON_MD_CHEVRON_RIGHT if _mesh_ed.drawer_open else icons.ICON_MD_CHEVRON_LEFT
		} else {
			exp_glyph = icons.ICON_MD_CHEVRON_LEFT if _mesh_ed.drawer_open else icons.ICON_MD_CHEVRON_RIGHT
		}
		if widgets.rect_icon_button(
			exp_glyph,
			"##cad_dock_tog",
			{btn_w, thm.px(22.0)},
			"Open or collapse the tool drawer (your selected tool remains active when collapsed)",
		) {
			_mesh_ed.drawer_open = !_mesh_ed.drawer_open
		}
	}
	im.EndChild()
	im.PopStyleVar(3)
	im.PopStyleColor(2)

	if cur_w < 8.0 {
		_mesh_ed.resizing_drawer = false
		return
	}

	// ------------------------------------------------------------------------
	// 2. PIN-ABLE, MOVABLE & HORIZONTALLY RESIZABLE POPOVER DRAWER CARD
	// ------------------------------------------------------------------------
	drawer_sz := layout.drawer_max - layout.drawer_min
	im.SetCursorScreenPos(layout.drawer_min)
	im.PushStyleColorImVec4(.ChildBg, card_bg)
	im.PushStyleColorImVec4(.Border, bdr_col)
	im.PushStyleVar(.ChildRounding, 7.0)
	im.PushStyleVar(.ChildBorderSize, 1.0)
	im.PushStyleVarImVec2(.WindowPadding, {9, 8})

	if im.BeginChild("##cad_scene3d_left_drawer", {max(drawer_sz.x, 1.0), max(drawer_sz.y, 1.0)}, {.Borders}, {}) {
		if im.IsWindowHovered(im.HoveredFlags_AllowWhenBlockedByActiveItem | im.HoveredFlags_ChildWindows) {
			_mesh_ed.drawer_hovered = true
		}

		avail_w  := max(im.GetContentRegionAvail().x, 140.0)
		half_w   := (avail_w - 4.0) * 0.5
		third_w  := (avail_w - 8.0) / 3.0
		fourth_w := (avail_w - 12.0) * 0.25

		// Compact Draggable Header + Centered Dock/Pin/Close Icon Buttons
		card_title: cstring = "CAD Popover"
		if is_csg {
			switch _mesh_ed.active_csg_drawer {
			case .Draw_Brushes:  card_title = "1. Active Tool Settings"
			case .Booleans:      card_title = "2. CSG Booleans"
			case .Faker_Mesh: card_title = "3. Faker CSG (.fmesh)"
			case .Bake_Convert:  card_title = "4. Volume, Stack & Bake"
			case .Mat_Deform:    card_title = "5. Materials & Deform"
			}
		} else {
			switch _mesh_ed.active_mesh_drawer {
			case .Shapes:     card_title = "1. Shapes & Wireframe"
			case .Poly_Edit:  card_title = "2. Polygon Mesh Edit"
			case .Booleans:   card_title = "3. Mesh Booleans"
			case .UV_Suite:   card_title = "4. UV Suite"
			case .Convert:    card_title = "5. Save & Convert"
			case .Mat_Deform: card_title = "6. Materials & Deform"
			}
		}

		hdr_start := im.GetCursorScreenPos()
		hdr_h := max(thm.px(22.0), im.GetFrameHeight())
		hdr_btn_w := thm.px(24.0)
		hdr_gap := thm.px(3.0)
		hdr_btns_w := hdr_btn_w * 3.0 + hdr_gap * 2.0
		title_zone_w := max(avail_w - hdr_btns_w - thm.px(6.0), thm.px(60.0))
		im.InvisibleButton("##cad_hdr_drag", {title_zone_w, hdr_h})
		if im.IsItemHovered({}) {
			im.SetMouseCursor(.ResizeAll)
		}
		if im.IsItemActive() && im.IsMouseDragging(.Left, 2.0) && !_mesh_ed.dragging_rail {
			_mesh_ed.dragging_rail = true
			_mesh_ed.drag_grab_off = mp - layout.rail_min
		}
		widgets.tooltip("Drag title bar to move CAD drawer anywhere in Scene3D (drag to Left/Right edge to snap-dock)")

		hdr_dl := im.GetWindowDrawList()
		im.DrawList_PushClipRect(hdr_dl, hdr_start, {hdr_start.x + title_zone_w, hdr_start.y + hdr_h}, true)
		im.DrawList_AddText(
			hdr_dl,
			{hdr_start.x, math.round(hdr_start.y + (hdr_h - im.GetFontSize()) * 0.5)},
			im.GetColorU32ImVec4(p.accent),
			card_title,
		)
		im.DrawList_PopClipRect(hdr_dl)

		im.SameLine(0, thm.px(6.0))
		dock_sym: widgets.CAD_Vector_Symbol = .Dock_Left
		dock_tip: cstring = "Docked Left (click to dock Right, or drag header/rail to float)"
		switch dock_side {
		case .Left:
			dock_sym = .Dock_Left
			dock_tip = "Docked Left (click to dock Right, or drag rail/header to float anywhere)"
		case .Right:
			dock_sym = .Dock_Right
			dock_tip = "Docked Right (click to Float, or drag rail/header to move)"
		case .Floating:
			dock_sym = .Dock_Float
			dock_tip = "Floating Panel (click to snap-dock Left)"
		}
		if widgets.cad_symbol_button(dock_sym, "##cad_dock_cycle", {hdr_btn_w, hdr_h}, dock_tip, dock_side == .Floating) {
			next_side := CAD_Dock_Side((u8(dock_side) + 1) % 3)
			cad_csg.csg_settings.cad_dock_side = u8(next_side)
		}

		im.SameLine(0, hdr_gap)
		was_pinned := _mesh_ed.drawer_pinned
		pin_tip: cstring = "Pinned Open: drawer stays open while clicking in Scene3D (click to unpin)" if was_pinned else "Auto-Collapse Popover: collapses when clicking in Scene3D (click push-pin to keep open)"
		if widgets.cad_symbol_button(.Pin_Locked if was_pinned else .Pin_Unlocked, "##cad_pin_drawer", {hdr_btn_w, hdr_h}, pin_tip, was_pinned, {0.22, 0.58, 0.84, 0.98}) {
			_mesh_ed.drawer_pinned = !was_pinned
			cad_csg.csg_settings.cad_drawer_pinned = _mesh_ed.drawer_pinned
		}

		im.SameLine(0, hdr_gap)
		if widgets.rect_icon_button(icons.ICON_MD_CLOSE, "##cad_close_drawer", {hdr_btn_w, hdr_h}, "Collapse drawer back into the icon dock") {
			_mesh_ed.drawer_open = false
		}

		// Shared Header: CAD Session Memory Cache + Undo/Redo + Axis Lock
		_draw_cad_session_cache_and_axis_header(avail_w, half_w, third_w, fourth_w, is_csg)
		im.Separator()

		if is_csg {
			switch _mesh_ed.active_csg_drawer {
			case .Draw_Brushes:  _draw_csg_drawer_draw(avail_w, half_w)
			case .Booleans:      _draw_csg_drawer_booleans(avail_w, half_w, third_w)
			case .Faker_Mesh: _draw_csg_drawer_kitbash(avail_w, half_w)
			case .Bake_Convert:  _draw_csg_drawer_bake(avail_w, half_w)
			case .Mat_Deform:    _draw_csg_drawer_materials_and_deform(avail_w, half_w, third_w)
			}
		} else {
			switch _mesh_ed.active_mesh_drawer {
			case .Shapes:     _draw_mesh_drawer_shapes(avail_w, half_w, third_w)
			case .Poly_Edit:  _draw_mesh_drawer_poly_edit(avail_w, half_w, third_w, fourth_w)
			case .Booleans:   _draw_mesh_drawer_booleans(avail_w, half_w, third_w)
			case .UV_Suite:   _draw_mesh_drawer_uv_suite(avail_w, half_w, third_w)
			case .Convert:    _draw_mesh_drawer_convert(avail_w, half_w)
			case .Mat_Deform: _draw_csg_drawer_materials_and_deform(avail_w, half_w, third_w)
			}
		}
	}
	im.EndChild()
	im.PopStyleVar(3)
	im.PopStyleColor(2)

	// Interactive Horizontal Width Resize Edge along the outer border of the open drawer (`268..540 px`)
	if _mesh_ed.drawer_open && _mesh_ed.drawer_anim_t > 0.92 {
		edge_x := layout.drawer_min.x if layout.drawer_opens_left else layout.drawer_max.x
		rz_min := im.Vec2{edge_x - 4.0, layout.drawer_min.y + 4.0}
		rz_sz  := im.Vec2{8.0, max(drawer_sz.y - 8.0, 24.0)}
		im.SetCursorScreenPos(rz_min)
		im.InvisibleButton("##cad_drawer_resize", rz_sz)
		rz_hov := im.IsItemHovered({})
		if rz_hov || _mesh_ed.resizing_drawer {
			_mesh_ed.drawer_hovered = true
			im.SetMouseCursor(.ResizeEW)
		}
		if rz_hov && im.IsMouseDoubleClicked(.Left) {
			cad_csg.csg_settings.cad_drawer_width = 348.0
		}
		if im.IsItemActivated() {
			_mesh_ed.resizing_drawer = true
			_mesh_ed.resize_start_x  = mp.x
			_mesh_ed.resize_start_w  = cad_csg.csg_settings.cad_drawer_width
		}
		if _mesh_ed.resizing_drawer {
			if im.IsMouseDown(.Left) {
				inv_s := 1.0 / max(thm.get_ui_scale(), f32(0.5))
				dx := ((_mesh_ed.resize_start_x - mp.x) if layout.drawer_opens_left else (mp.x - _mesh_ed.resize_start_x)) * inv_s
				cad_csg.csg_settings.cad_drawer_width = clamp(_mesh_ed.resize_start_w + dx, 296.0, max_allowed_w * inv_s)
			} else {
				_mesh_ed.resizing_drawer = false
			}
		}
		scene_dl := im.GetWindowDrawList()
		mid_y := (layout.drawer_min.y + layout.drawer_max.y) * 0.5
		if rz_hov || _mesh_ed.resizing_drawer {
			im.DrawList_AddLine(scene_dl, {edge_x, layout.drawer_min.y + 6.0}, {edge_x, layout.drawer_max.y - 6.0}, im.GetColorU32ImVec4(p.accent), 2.2)
		}
		im.DrawList_AddLine(scene_dl, {edge_x, mid_y - 12.0}, {edge_x, mid_y + 12.0}, im.GetColorU32ImVec4(rz_hov || _mesh_ed.resizing_drawer ? p.accent_hover : thm.with_alpha(p.text_muted, 0.55)), 2.4)
		widgets.tooltip("Drag to resize CAD drawer width (double-click to reset to 336 px)")
	} else {
		_mesh_ed.resizing_drawer = false
	}

	// Auto-collapse unpinned popover card when clicking directly into the unobstructed 3D viewport!
	if _mesh_ed.drawer_open && !_mesh_ed.drawer_pinned && !_mesh_ed.drawer_hovered && !im.IsAnyItemHovered() && !im.IsPopupOpen(nil, im.PopupFlags_AnyPopupId) && im.IsMouseClicked(.Left) {
		in_viewport := mp.x >= img_min.x && mp.x <= img_max.x && mp.y >= img_min.y && mp.y <= img_max.y
		in_cad_rect := mp.x >= layout.obstruct_min.x - 4.0 && mp.x <= layout.obstruct_max.x + 4.0 && mp.y >= layout.obstruct_min.y - 4.0 && mp.y <= layout.obstruct_max.y + 4.0
		if in_viewport && !in_cad_rect {
			_mesh_ed.drawer_open = false
		}
	}
}

// ============================================================================
// SHARED HEADER: CAD SESSION MEMORY CACHE + UNDO/REDO + AXIS LOCK
// ============================================================================

@(private = "file")
_draw_cad_session_cache_and_axis_header :: proc(avail_w, half_w, third_w, fourth_w: f32, is_csg: bool) {
	// 0. Unmistakable Active Object Type Badge (`[POLY MESH]` vs `[CSG VOLUME]` vs `[FAKER CSG]`)
	w_hdr := engine.ctx_world()
	sel_hdr := engine.inspector_active_selection()
	badge_lbl: cstring = "[NO MESH / CSG SELECTED]"
	badge_col := im.Vec4{0.24, 0.27, 0.32, 0.95}
	badge_tip: cstring = "Click any Mesh or CSG Volume in Scene3D (or spawn a shape) to see whether it is a [POLY MESH], [CSG VOLUME], or [FAKER CSG]!"

	if w_hdr != nil && sel_hdr != {} && engine.pool_valid(&w_hdr.transforms, engine.Handle(sel_hdr)) {
		obj_name := "Object"
		if t_hdr := engine.pool_get(&w_hdr.transforms, engine.Handle(sel_hdr)); t_hdr != nil && len(t_hdr.name) > 0 {
			obj_name = t_hdr.name
		}
		_, csg_hdr := engine.transform_get_comp(sel_hdr, cad_csg.CSGVolume)
		_, mf_hdr  := engine.transform_get_comp(sel_hdr, engine.MeshFilter)

		if csg_hdr != nil && csg_hdr.enabled {
			hulls_n := len(csg_hdr.runtime_hulls) + len(csg_hdr.brushes)
			if (csg_hdr.kind == .Faker_Mesh) {
				badge_lbl = fmt.ctprintf("[FAKER CSG] %s (%d Hulls + Instance)", obj_name, hulls_n)
				badge_col = {0.12, 0.68, 0.44, 0.98}
				badge_tip = "This object is a [FAKER CSG]: an outer destructible CSGVolume physics collider wrapping an inner GPU-Instanced 3D Mesh!"
			} else {
				badge_lbl = fmt.ctprintf("[CSG VOLUME] %s (%d Brushes, %d Hulls)", obj_name, len(csg_hdr.brushes), len(csg_hdr.runtime_hulls))
				badge_col = {0.14, 0.56, 0.84, 0.98}
				badge_tip = "This object is a [CSG VOLUME]: a half-space boolean & multi-hull destructible CSG solid collider (ready for Booleans, 2-Pt Slicing, Soft Deform, or Faker CSG!)."
			}
		} else if mf_hdr != nil || (_mesh_ed.target_owner == sel_hdr && len(_mesh_ed.verts) > 0) {
			badge_lbl = fmt.ctprintf("[POLY MESH] %s (%dV, %dF)", obj_name, len(_mesh_ed.verts), len(_mesh_ed.faces))
			badge_col = {0.84, 0.46, 0.12, 0.98}
			badge_tip = "This object is a [POLY MESH]: an editable polygon mesh (Vertices / Edges / Faces / UVs). Convert it to a [CSG VOLUME] in Drawer 5 (or Drawer 3) to use CSG & Faker CSG tools!"
		}
	}
	im.PushStyleColorImVec4(.Button, badge_col)
	im.PushStyleColorImVec4(.ButtonHovered, badge_col)
	im.PushStyleColorImVec4(.ButtonActive, badge_col)
	_ = im.Button(badge_lbl, {avail_w, 23})
	im.PopStyleColor(3)
	widgets.tooltip(badge_tip)

	// 1. CAD Session Memory Cache status + Undo / Redo buttons
	cache_on, m_undo_n, _, c_undo_n, c_redo_n, bytes_used := cad_mode_memory_cache_stats()
	kb_used := f32(bytes_used) / 1024.0
	im.TextColoredUnformatted({0.40, 0.96, 0.68, 1.0}, fmt.ctprintf("CAD Cache: %s (%.1f KB)", "Active" if cache_on else "Idle", kb_used))
	widgets.tooltip("Dedicated CAD Mode Session Memory Cache: allocated automatically when entering CAD Mode to store Mesh & CSG Undo/Redo snapshots, and freed 100%% when exiting CAD Mode!")

	if is_csg {
		us := undo.get()
		can_u := us != nil && undo.can_undo(us)
		can_r := us != nil && undo.can_redo(us)
		if !can_u do im.BeginDisabled()
		if im.Button(fmt.ctprintf("Undo CSG (%d)", c_undo_n), {half_w, 22}) && us != nil do undo.apply_undo(us)
		widgets.tooltip("Undo the last CSG brush, boolean, extrude, clip, or blast operation (Ctrl+Z)")
		if !can_u do im.EndDisabled()
		im.SameLine(0, 4)
		if !can_r do im.BeginDisabled()
		if im.Button(fmt.ctprintf("Redo CSG (%d)", c_redo_n), {half_w, 22}) && us != nil do undo.apply_redo(us)
		widgets.tooltip("Redo the last undone CSG operation (Ctrl+Shift+Z)")
		if !can_r do im.EndDisabled()
	} else {
		w := engine.ctx_world()
		has_target := w != nil && _mesh_ed.target_owner != {} && engine.pool_valid(&w.transforms, engine.Handle(_mesh_ed.target_owner)) && len(_mesh_ed.verts) > 0
		if has_target {
			name := "Mesh"
			if t := engine.pool_get(&w.transforms, engine.Handle(_mesh_ed.target_owner)); t != nil && len(t.name) > 0 do name = t.name
			im.TextColoredUnformatted({0.75, 0.95, 1.0, 1.0}, fmt.ctprintf("Target: %s (%dV, %dF)", name, len(_mesh_ed.verts), len(_mesh_ed.faces)))
		} else {
			im.TextColored({1.0, 0.72, 0.35, 1.0}, "Target: (Click a Mesh/CSG or Spawn Shape)")
		}
		can_u := len(_mesh_ed.undo_stack) > 0 && _mesh_ed.history_owner == _mesh_ed.target_owner
		can_r := len(_mesh_ed.redo_stack) > 0 && _mesh_ed.history_owner == _mesh_ed.target_owner
		if !can_u do im.BeginDisabled()
		if im.Button(fmt.ctprintf("Undo (%d)", m_undo_n), {half_w, 22}) do mesh_editor_undo()
		widgets.tooltip("Undo the last mesh edit or boolean in CAD Session Cache (Ctrl+Z)")
		if !can_u do im.EndDisabled()
		im.SameLine(0, 4)
		if !can_r do im.BeginDisabled()
		if im.Button(fmt.ctprintf("Redo (%d)", len(_mesh_ed.redo_stack)), {half_w, 22}) do mesh_editor_redo()
		widgets.tooltip("Redo the last undone mesh edit in CAD Session Cache (Ctrl+Shift+Z)")
		if !can_r do im.EndDisabled()
	}

	// 2. Compact 1-Push World Axis Lock Bar (`[Free]`, `[X]`, `[Y]`, `[Z]`)
	ax_items := [4]struct {
		mode: Axis_Constraint,
		lbl:  cstring,
		col:  im.Vec4,
	}{
		{.Free, "Free",   {0.32, 0.36, 0.42, 0.95}},
		{.X,    "X Axis", {0.82, 0.22, 0.22, 0.95}},
		{.Y,    "Y Axis", {0.20, 0.68, 0.30, 0.95}},
		{.Z,    "Z Axis", {0.22, 0.48, 0.88, 0.95}},
	}
	for item, idx in ax_items {
		if idx > 0 do im.SameLine(0, 4)
		active_ax := (_mesh_ed.axis_lock == item.mode)
		if active_ax do im.PushStyleColorImVec4(.Button, item.col)
		if im.Button(item.lbl, {fourth_w, 21}) {
			set_axis_constraint(item.mode)
			switch item.mode {
			case .Free: _ed.extrude_axis_mode = .Face_Normal
			case .X:    _ed.extrude_axis_mode = .World_X
			case .Y:    _ed.extrude_axis_mode = .World_Y
			case .Z:    _ed.extrude_axis_mode = .World_Z
			}
		}
		if active_ax do im.PopStyleColor(1)
		widgets.tooltip("Free: no axis lock" if item.mode == .Free else fmt.ctprintf("Lock to World %s (hotkey %s, press again to unlock)", item.lbl, "X" if item.mode == .X else ("Y" if item.mode == .Y else "Z")))
	}
}

// ============================================================================
// CSG DRAWER 1: `1.Draw` — AUTOCAD / CSG BLOCKOUT BRUSH TOOLS
// ============================================================================

@(private = "package")
_draw_csg_drawer_draw :: proc(avail_w, half_w: f32) {
	_ = half_w
	tool_names := [CAD_Sub_Tool]cstring{
		.Spline_Poly_Sketch = "1: Spline Sketch -> Extrude",
		.Box_Primitive      = "2: Box / Primitive Builder",
		.Face_Push_Pull     = "3: Face Extrude / Intrude",
		.Mesh_Stamp         = "4: Mesh Stamp Carver / Impact",
		.Clip_Brush_Plane   = "5: Clip Plane Slicer",
		.Soft_Deform_Brush  = "6: Soft Deform & Bend",
	}
	active_lbl: cstring = tool_names[_ed.sub_tool] if _ed.tool_active else "Select / Transform (Q/W/E/R)"
	im.TextColored({0.45, 0.88, 1.0, 1.0}, "Active Tool: %s", active_lbl)
	im.TextDisabled("Switch tools 1..6 & +Add/-Cut in the Top Context Strip.")

	if _ed.tool_active {
		if widgets.button_colored("Return to Select / Transform (Q/W/E/R)", {0.22, 0.54, 0.40, 0.95}, {avail_w, thm.px(24)}) {
			deactivate_cad_tool()
		}
		widgets.tooltip("Leave the active CAD drawing tool and return to Scene3D Picker / Move / Rotate / Scale")
	}

	im.Separator()
	switch _ed.sub_tool {
	case .Spline_Poly_Sketch: draw_spline_tool_right_click_settings()
	case .Box_Primitive:      draw_box_tool_right_click_settings()
	case .Face_Push_Pull:     draw_extrude_tool_right_click_settings()
	case .Mesh_Stamp:         draw_mesh_stamp_tool_right_click_settings()
	case .Clip_Brush_Plane:   draw_clip_plane_tool_right_click_settings()
	case .Soft_Deform_Brush:  draw_soft_deform_tool_right_click_settings()
	}

	// Quick RealtimeCSG TexGen UV Inspector when a CSG brush is selected
	if vol_tex, _ := _resolve_active_volume(false); vol_tex != nil && _ed.selected_brush_idx >= 0 && _ed.selected_brush_idx < len(vol_tex.brushes) {
		sb := &vol_tex.brushes[_ed.selected_brush_idx]
		im.Separator()
		im.TextColoredUnformatted({0.95, 0.85, 0.35, 1.0}, fmt.ctprintf("Brush TexGen UV (%s):", sb.name))
		tex_dirty := false
		tex_commit := false
		prev_lock  := sb.uv_lock_brush
		prev_scale := sb.uv_scale
		prev_off   := sb.uv_offset
		prev_rot   := sb.uv_rot_deg
		prev_col   := sb.color
		if im.Checkbox("Brush-Locked UVs (No Swim)", &sb.uv_lock_brush) {
			tex_dirty = true
			tex_commit = true
		}
		if sb.uv_scale <= 0.001 do sb.uv_scale = 0.5
		uv_w := max(avail_w * 0.56, thm.px(88.0))
		im.SetNextItemWidth(uv_w)
		if im.SliderFloat("UV Scale", &sb.uv_scale, 0.05, 4.0, "%.2f") do tex_dirty = true
		if im.IsItemDeactivatedAfterEdit() do tex_commit = true
		im.SetNextItemWidth(uv_w)
		if im.DragFloat2("UV Offset", &sb.uv_offset, 0.02, -10.0, 10.0, "%.2f") do tex_dirty = true
		if im.IsItemDeactivatedAfterEdit() do tex_commit = true
		im.SetNextItemWidth(uv_w)
		if im.SliderFloat("UV Rot", &sb.uv_rot_deg, -180.0, 180.0, "%.0f deg") do tex_dirty = true
		if im.IsItemDeactivatedAfterEdit() do tex_commit = true
		col_f := [4]f32{f32(sb.color.r) / 255.0, f32(sb.color.g) / 255.0, f32(sb.color.b) / 255.0, f32(sb.color.a) / 255.0}
		im.SetNextItemWidth(uv_w)
		if im.ColorEdit4("Brush Tint", &col_f) {
			sb.color = {
				u8(clamp(col_f.r * 255.0, 0, 255)),
				u8(clamp(col_f.g * 255.0, 0, 255)),
				u8(clamp(col_f.b * 255.0, 0, 255)),
				u8(clamp(col_f.a * 255.0, 0, 255)),
			}
			tex_dirty = true
		}
		if im.IsItemDeactivatedAfterEdit() do tex_commit = true
		if tex_dirty {
			if !undo.edit_session_active(&_mesh_ed.csg_undo_sess) {
				cur_lock, cur_scale, cur_off, cur_rot, cur_col := sb.uv_lock_brush, sb.uv_scale, sb.uv_offset, sb.uv_rot_deg, sb.color
				sb.uv_lock_brush, sb.uv_scale, sb.uv_offset, sb.uv_rot_deg, sb.color = prev_lock, prev_scale, prev_off, prev_rot, prev_col
				csg_history_ensure_baseline(vol_tex)
				sb.uv_lock_brush, sb.uv_scale, sb.uv_offset, sb.uv_rot_deg, sb.color = cur_lock, cur_scale, cur_off, cur_rot, cur_col
			}
			half_r := max(sb.size.x, max(sb.size.y, sb.size.z)) * 0.867 + 0.6
			if _ed.selected_brush_idx >= 0 && _ed.selected_brush_idx < len(vol_tex.brush_aabbs) {
				ba := vol_tex.brush_aabbs[_ed.selected_brush_idx]
				_ = cad_csg.csg_volume_rebuild_dirty_aabb(vol_tex, ba[0], ba[1])
			} else {
				_ = cad_csg.csg_volume_rebuild_dirty_aabb(vol_tex, sb.center - [3]f32{half_r, half_r, half_r}, sb.center + [3]f32{half_r, half_r, half_r})
			}
			if s := engine.sm_scene_get_active(); s != nil do s.dirty = true
		}
		if tex_commit {
			csg_history_commit(vol_tex)
		}
	}
}

// ============================================================================
// CSG DRAWER 2: `2.Booleans` — UNREAL-STYLE MULTI-CSG BOOLEANS (`Ctrl + Click`)
// ============================================================================

@(private = "package")
_draw_csg_drawer_booleans :: proc(avail_w, half_w, third_w: f32) {
	im.TextColored({1.0, 0.85, 0.30, 1.0}, "Drawer 2: Multi-CSG Booleans (A & B)")
	im.TextColored({0.55, 0.95, 0.75, 1.0}, "Scene3D Q/E/R moves CSG objects; Ctrl+Click selects 2+!")

	if _ed.tool_active {
		if im.Button("Switch to Q/E/R Select & Move Mode", {avail_w, 23}) {
			deactivate_cad_tool()
		}
	}

	// Quick Spawners for Separate Independent CSGVolume Objects so user can position & boolean them
	im.SeparatorText("Spawn Independent CSG Volume Objects")
	if im.Button("+ CSG Box", {third_w, 22}) {
		spawn_separate_csg_primitive_volume(.Box, _mesh_ed.shape_dims, {0, 1.0, 0})
	}
	widgets.tooltip("Spawns a separate movable CSGVolume Box object so you can move it with Q/E/R and Ctrl+Click boolean it with another CSGVolume!")
	im.SameLine(0, 4)
	if im.Button("+ CSG Cyl", {third_w, 22}) {
		spawn_separate_csg_primitive_volume(.Cylinder, _mesh_ed.shape_dims, {0.8, 1.0, 0})
	}
	widgets.tooltip("Spawns a separate movable CSGVolume Cylinder object")
	im.SameLine(0, 4)
	if im.Button("+ CSG Wedge", {third_w, 22}) {
		spawn_separate_csg_primitive_volume(.Wedge, _mesh_ed.shape_dims, {-0.8, 1.0, 0})
	}
	widgets.tooltip("Spawns a separate movable CSGVolume Wedge/Ramp object")

	if vol_sp, _ := _resolve_active_volume(false); vol_sp != nil && len(vol_sp.brushes) > 1 {
		if im.Button(fmt.ctprintf("Split %d Brushes -> Separate CSG Volumes", len(vol_sp.brushes)), {avail_w, 22}) {
			_ = csg_split_all_brushes_to_volumes(vol_sp, false)
			_ed.selected_brush_idx = 0
			deactivate_cad_tool()
		}
		widgets.tooltip("Splits every brush inside this CSGVolume into its own separate selectable CSGVolume GameObject so you can Ctrl+Click and boolean them!")
	}

	im.SeparatorText("Unreal Multi-CSG Booleans (Ctrl+Click)")
	w_b := engine.ctx_world()
	all_sel := engine.inspector_selection_all()
	sel_vols := make([dynamic]engine.Transform_Handle, 0, len(all_sel), context.temp_allocator)
	if w_b != nil {
		for sh in all_sel {
			if sh == {} || !engine.pool_valid(&w_b.transforms, engine.Handle(sh)) do continue
			_, csg_p := engine.transform_get_comp(sh, cad_csg.CSGVolume)
			_, mf_p  := engine.transform_get_comp(sh, engine.MeshFilter)
			adm_ex, _ := hooks.rig_has_armature_mesh(sh)
			if csg_p != nil || mf_p != nil || adm_ex {
				append(&sel_vols, sh)
			}
		}
	}

	target_h: engine.Transform_Handle = {}
	tool_h:   engine.Transform_Handle = {}
	extra_tools := make([dynamic]engine.Transform_Handle, 0, 4, context.temp_allocator)

	// Prefer the first selected object that has a CSGVolume as Target CSG A
	if len(sel_vols) >= 1 {
		for sv in sel_vols {
			if _, csg_v := engine.transform_get_comp(sv, cad_csg.CSGVolume); csg_v != nil && csg_v.enabled {
				target_h = sv
				break
			}
		}
		if target_h == {} do target_h = sel_vols[0]
		for sv in sel_vols {
			if sv == target_h do continue
			if tool_h == {} {
				tool_h = sv
			} else {
				append(&extra_tools, sv)
			}
		}
	} else if _, owner_a := _resolve_active_volume(false); owner_a != {} {
		target_h = owner_a
	}
	if tool_h == {} && _mesh_ed.bool_target_b != {} && _mesh_ed.bool_target_b != target_h &&
	   w_b != nil && engine.pool_valid(&w_b.transforms, engine.Handle(_mesh_ed.bool_target_b)) {
		tool_h = _mesh_ed.bool_target_b
	}

	target_name := "(Select a CSG Volume)"
	if w_b != nil && target_h != {} {
		if t := engine.pool_get(&w_b.transforms, engine.Handle(target_h)); t != nil && len(t.name) > 0 {
			target_name = t.name
		}
	}
	tool_name := "(None - Ctrl+Click in Scene3D)"
	if w_b != nil && tool_h != {} {
		if t := engine.pool_get(&w_b.transforms, engine.Handle(tool_h)); t != nil && len(t.name) > 0 {
			tool_name = t.name
		}
	}

	im.TextColoredUnformatted({0.25, 0.95, 0.45, 1.0}, fmt.ctprintf("Target (CSG A): %s", target_name))
	if tool_h != {} {
		extra_lbl := ""
		if len(extra_tools) > 0 do extra_lbl = fmt.tprintf(" (+ %d more)", len(extra_tools))
		im.TextColoredUnformatted({0.35, 0.85, 1.0, 1.0}, fmt.ctprintf("Tool(s) (CSG/Mesh B): %s%s", tool_name, extra_lbl))
		if im.Button("Swap (A <-> B)##csg_swap", {-1, 22}) {
			// Reorder selection so `tool_h` becomes Target A and `target_h` becomes Tool B
			engine.inspector_request_select(tool_h)
			_mesh_ed.bool_target_b = target_h
		}
		widgets.tooltip("Swaps Target CSG A and Tool CSG B")
	} else {
		im.TextColored({0.95, 0.85, 0.35, 1.0}, "Hold Ctrl + Click a 2nd CSG/Mesh in Scene3D!")
	}

	im.Checkbox("Delete Tool B After Boolean##csg_consume", &_mesh_ed.bool_consume_tools)
	widgets.tooltip("When checked (default), Tool B is deleted after joining/subtracting so it never lingers inside carved holes. Uncheck when stamping one cutter into multiple walls!")

	has_both := target_h != {} && tool_h != {}
	if !has_both do im.BeginDisabled()
	im.PushStyleColorImVec4(.Button, {0.14, 0.52, 0.48, 0.98})
	if im.Button("Join Brushes into CSG A (Keep Editable Stack)##csg", {avail_w, 25}) {
		all_tools := make([dynamic]engine.Transform_Handle, 0, len(extra_tools) + 1, context.temp_allocator)
		append(&all_tools, tool_h)
		append(&all_tools, ..extra_tools[:])
		if csg_merge_volumes_non_destructive(target_h, all_tools[:], false, _mesh_ed.bool_consume_tools, recenter_pivot = true) {
			if _mesh_ed.bool_consume_tools {
				_mesh_ed.bool_target_b = {}
				_mesh_ed.csg_bool_target_b = {}
			}
		}
	}
	im.PopStyleColor(1)
	widgets.tooltip("Non-destructively transfers all parametric brushes from Tool CSG B into Target CSG A's Brush Stack in world space!")

	if widgets.cad_symbol_label_button(.Union, "A+B Union", "##csg_bool_union", {third_w, 26}, "CSG Boolean Union (A + B): Combines Target CSG A and Tool B in world space!", true, {0.18, 0.62, 0.38, 0.98}) {
		all_tools := make([dynamic]engine.Transform_Handle, 0, len(extra_tools) + 1, context.temp_allocator)
		append(&all_tools, tool_h)
		append(&all_tools, ..extra_tools[:])
		csg_bool_preview_begin(target_h, all_tools[:], 0, _mesh_ed.bool_consume_tools)
	}

	im.SameLine(0, 4)
	if widgets.cad_symbol_label_button(.Subtract, "A-B Cut", "##csg_bool_sub", {third_w, 26}, "CSG Boolean Subtract (A - B): Carves Tool B out of Target CSG A in world space!", true, {0.84, 0.32, 0.22, 0.98}) {
		all_tools := make([dynamic]engine.Transform_Handle, 0, len(extra_tools) + 1, context.temp_allocator)
		append(&all_tools, tool_h)
		append(&all_tools, ..extra_tools[:])
		csg_bool_preview_begin(target_h, all_tools[:], 1, _mesh_ed.bool_consume_tools)
	}

	im.SameLine(0, 4)
	if widgets.cad_symbol_label_button(.Intersect, "A&B Inter", "##csg_bool_int", {third_w, 26}, "CSG Boolean Intersection (A & B): Keeps only the overlapping volume shared by Target CSG A and Tool B!", true, {0.35, 0.52, 0.88, 0.98}) {
		all_tools := make([dynamic]engine.Transform_Handle, 0, len(extra_tools) + 1, context.temp_allocator)
		append(&all_tools, tool_h)
		append(&all_tools, ..extra_tools[:])
		csg_bool_preview_begin(target_h, all_tools[:], 2, _mesh_ed.bool_consume_tools)
	}
	if !has_both do im.EndDisabled()

	im.TextDisabled("Tip: Right-click in Scene3D with 2+ CSG/Mesh objects selected for quick Booleans!")
}

// ============================================================================
// CSG DRAWER 3: `.fmesh` DESTRUCTIBLE MESH WORKFLOW
// ============================================================================

@(private = "file")
_Cached_Fmesh_Asset :: struct {
	name: string,
	guid: engine.Asset_GUID,
}

@(private = "file")
_cached_fmesh_assets: [dynamic]_Cached_Fmesh_Asset

@(private = "file")
_fmesh_combo_was_open: bool

@(private = "file")
_refresh_cached_fmesh_assets :: proc() {
	alloc := runtime.default_allocator()
	for &item in _cached_fmesh_assets do delete(item.name, alloc)
	clear(&_cached_fmesh_assets)
	if dir_fd, d_err := os.open("assets/meshes"); d_err == nil {
		defer os.close(dir_fd)
		if fis, r_err := os.read_dir(dir_fd, -1, context.temp_allocator); r_err == nil {
			defer os.file_info_slice_delete(fis, context.temp_allocator)
			for fi in fis {
				if fi.type == .Directory do continue
				lo_n := strings.to_lower(fi.name, context.temp_allocator)
				if !strings.has_suffix(lo_n, ".glb") && !strings.has_suffix(lo_n, ".gltf") && !strings.has_suffix(lo_n, ".obj") {
					continue
				}
				rel_m := fmt.tprintf("assets/meshes/%s", fi.name)
				if disk_id, g_ok := engine.asset_db_get_guid(rel_m); g_ok {
					append(&_cached_fmesh_assets, _Cached_Fmesh_Asset{
						name = strings.clone(fi.name, alloc),
						guid = engine.Asset_GUID(disk_id),
					})
				}
			}
		}
	}
}

@(phase={key=engine.Phase.Shutdown, mode=Editor})
_cad_mesh_editor_fmesh_cache_shutdown :: proc() {
	alloc := runtime.default_allocator()
	for &item in _cached_fmesh_assets do delete(item.name, alloc)
	delete(_cached_fmesh_assets)
	_cached_fmesh_assets = nil
	_fmesh_combo_was_open = false
}

@(private = "package")
_draw_csg_drawer_kitbash :: proc(avail_w, half_w: f32) {
	im.TextColored({0.25, 0.96, 0.65, 1.0}, "Drawer 3: .fmesh Destructible Mesh (Mesh SDF − 64^3 Cuts)")
	im.TextDisabled("1-click conversion: renders sharp mesh, collides with Mesh SDF − 64^3 crater cuts")

	w := engine.ctx_world()
	sel_h := engine.inspector_active_selection()
	vol: ^cad_csg.CSGVolume = nil
	owner_h: engine.Transform_Handle = {}
	if w != nil && sel_h != {} && engine.pool_valid(&w.transforms, engine.Handle(sel_h)) {
		_, csg_sel := engine.transform_get_comp(sel_h, cad_csg.CSGVolume)
		if csg_sel != nil && csg_sel.enabled {
			vol     = csg_sel
			owner_h = sel_h
		}
	}
	if vol == nil {
		vol, owner_h = _resolve_active_volume(false)
	}

	// Check if the user currently has a Polygon Mesh or Posed Skeletal Rig selected instead of a CSGVolume
	is_poly_mesh_selected := false
	is_rig_selected       := false
	if w != nil && sel_h != {} && engine.pool_valid(&w.transforms, engine.Handle(sel_h)) {
		_, csg_c := engine.transform_get_comp(sel_h, cad_csg.CSGVolume)
		_, mf_c  := engine.transform_get_comp(sel_h, engine.MeshFilter)
		if arm_ex, arm_en := hooks.rig_has_armature_mesh(sel_h); arm_ex && arm_en {
			is_rig_selected = true
		} else if t_node := engine.pool_get(&w.transforms, engine.Handle(sel_h)); t_node != nil {
			for ch_ref in t_node.children {
				ch_h := engine.Transform_Handle(ch_ref.handle)
				if arm_ex, arm_en := hooks.rig_has_armature_mesh(ch_h); arm_ex && arm_en {
					is_rig_selected = true
					break
				}
			}
		}
		if (csg_c == nil || !csg_c.enabled) && (mf_c != nil || is_rig_selected || (_mesh_ed.target_owner == sel_h && len(_mesh_ed.verts) > 0)) {
			is_poly_mesh_selected = true
		}
	}

	if is_poly_mesh_selected {
		im.Spacing()
		im.PushStyleColorImVec4(.Text, {0.35, 0.95, 0.65, 1.0})
		if is_rig_selected {
			im.TextWrapped("Skeletal Rig selected: freeze current pose into an instant destructible .fmesh!")
		} else {
			im.TextWrapped("3D Mesh selected: convert it to an instant SDF-backed .fmesh in 1 click!")
		}
		im.PopStyleColor(1)

		im.SeparatorText("Mesh -> SDF / CSG Wrapper & Live Tuner")
		_draw_csg_wrap_mode_selector(avail_w)
		im.Checkbox("Dynamic Physics (Falls / Collides)", &_mesh_ed.fmesh_make_dynamic)
		widgets.tooltip("When checked, the wrapped object simulates as a falling/colliding dynamic SDF rigidbody.")

		if widgets.button_colored(
			"Apply Selected SDF / CSG Wrap" if !is_rig_selected else "Freeze Pose & Apply SDF / CSG Wrap",
			{0.14, 0.68, 0.42, 0.98},
			{avail_w, 28},
		) {
			if !is_rig_selected && _ed.mesh_wrap_mode == .Exact_Face_Decompose {
				_sync_mesh_editor_with_selection()
			}
			_ed.show_sdf_colliders = true
			conv_h := convert_editable_mesh_to_csg(make_dynamic_physics = _mesh_ed.fmesh_make_dynamic, append_to_active_volume = false)
			if conv_h != {} {
				_mesh_ed.active_csg_drawer = .Faker_Mesh
				engine.inspector_request_select(conv_h)
			}
		}
		widgets.tooltip("Wraps the selected mesh using the chosen SDF/CSG strategy above (Analytic Sphere/Capsule/Box, Multi-Prim SDF Compound, Geodesic Hulls, or .fmesh Brickmap)!")
		im.Separator()
	}

	if vol == nil {
		im.TextColored({1.0, 0.75, 0.35, 1.0}, "Select any 3D Mesh or CSGVolume in the scene to turn it into a .fmesh.")
		return
	}

	fmesh_guid  := cad_csg.csg_faker_mesh_guid(vol)
	source_guid := fmesh_guid
	if engine.asset_guid_is_empty(source_guid) do source_guid = _ed_orig_source_mesh_guid(owner_h)
	if engine.asset_guid_is_empty(source_guid) && owner_h != {} {
		if _, mf_s := engine.transform_get_comp(owner_h, engine.MeshFilter); mf_s != nil {
			source_guid = mf_s.mesh.guid
		}
	}

	if vol.kind == .Faker_Mesh {
		im.TextColored({0.35, 0.96, 0.65, 1.0}, "[ACTIVE .fmesh] Mesh SDF - 64^3 Cut Collider")
		if _vol_flag_checkbox("Dynamic Physics (Rigidbody)", vol, .Dynamic_Rigidbody) {
			vol.runtime_flags += {.GPU_Dirty}
			cad_csg.csg_volume_sync_colliders_only(vol)
			if s := engine.sm_scene_get_active(); s != nil do s.dirty = true
		}
		widgets.tooltip("Toggle between Static world geometry and a Dynamic rigidbody for this .fmesh.")
	} else if !engine.asset_guid_is_empty(source_guid) {
		if widgets.button_colored("Make Destructible .fmesh", {0.14, 0.68, 0.44, 0.98}, {avail_w, 28}) {
			csg_history_ensure_baseline(vol)
			_ = convert_selected_mesh_to_instant_fmesh(make_dynamic_physics = .Dynamic_Rigidbody in vol.flags)
			csg_history_commit(vol)
		}
		widgets.tooltip("Replaces heavy CSG hulls with cached Mesh SDF collision and sparse 64^3 cuts!")
	}

	// ------------------------------------------------------------------------
	// ATTACH / REPLACE MESH INSTANCE (DRAG-AND-DROP OR DROPDOWN)
	// ------------------------------------------------------------------------
	drop_lbl: cstring = "[ Drop Mesh (.glb / .obj / .fmesh) Here ]"
	if (vol.kind == .Faker_Mesh) && !engine.asset_guid_is_empty(fmesh_guid) {
		if m_path, pok := engine.asset_db_get_path(auto_cast fmesh_guid); pok && len(m_path) > 0 {
			drop_lbl = fmt.ctprintf("Mesh: %s (Drop to Replace)", m_path)
		} else {
			drop_lbl = fmt.ctprintf("Mesh: 0x%X (Drop to Replace)", fmesh_guid)
		}
	}
	im.PushStyleColorImVec4(.Button, {0.14, 0.48, 0.38, 0.95} if (vol.kind == .Faker_Mesh) else {0.18, 0.30, 0.42, 0.95})
	im.PushStyleColorImVec4(.ButtonHovered, {0.20, 0.62, 0.48, 1.00})
	_ = im.Button(drop_lbl, {avail_w, 28})
	im.PopStyleColor(2)
	widgets.tooltip("Drag any .glb, .gltf, .obj, or .fmesh file from File Explorer and drop it here!")

	if im.BeginDragDropTarget() {
		if payload := im.AcceptDragDropPayload("ASSET_PATH"); payload != nil && payload.Data != nil && payload.DataSize > 0 {
			raw_bytes := ([^]u8)(payload.Data)[:payload.DataSize]
			dropped_str := strings.trim_right_null(string(raw_bytes))
			ext_lo := strings.to_lower(dropped_str, context.temp_allocator)
			if strings.has_suffix(ext_lo, ".fmesh") {
				bh := cad_csg.csg_spawn_faker_mesh_from_binary(engine.transform_world(owner_h).position, dropped_str)
				if bh != {} do engine.inspector_request_select(bh)
			} else if strings.has_suffix(ext_lo, ".glb") || strings.has_suffix(ext_lo, ".gltf") || strings.has_suffix(ext_lo, ".obj") {
				engine.asset_db_request_refresh()
				if disk_guid, g_ok := engine.asset_db_lookup_guid_any(dropped_str); g_ok && !engine.asset_guid_is_empty(disk_guid) {
					csg_history_ensure_baseline(vol)
					_ = cad_csg.csg_attach_mesh_instance_to_csg(vol, disk_guid, {}, auto_fit = true)
					_ = cad_csg.csg_get_or_bake_faker_mesh_sdf(disk_guid)
					csg_history_commit(vol)
				}
			}
		}
		im.EndDragDropTarget()
	}

	picker_preview: cstring = "Pick Scene Mesh or Asset..."
	if !engine.asset_guid_is_empty(fmesh_guid) {
		if p_str, pok := engine.asset_db_get_path(auto_cast fmesh_guid); pok && len(p_str) > 0 {
			picker_preview = strings.clone_to_cstring(p_str, context.temp_allocator)
		} else {
			picker_preview = fmt.ctprintf("Attached Mesh (0x%X)", fmesh_guid)
		}
	}
	im.SetNextItemWidth(avail_w)
	if im.BeginCombo("##faker_mesh_picker", picker_preview) {
		if owner_h != {} {
			if _, mf_self := engine.transform_get_comp(owner_h, engine.MeshFilter); mf_self != nil && !engine.asset_guid_is_empty(mf_self.mesh.guid) {
				is_cur := (fmesh_guid == mf_self.mesh.guid && (vol.kind == .Faker_Mesh))
				if im.Selectable("[This Object's Original Source Mesh]", is_cur) {
					csg_history_ensure_baseline(vol)
					_ = cad_csg.csg_attach_mesh_instance_to_csg(vol, mf_self.mesh.guid, {}, auto_fit = false)
					_ = cad_csg.csg_get_or_bake_faker_mesh_sdf(mf_self.mesh.guid)
					csg_history_commit(vol)
				}
			}
		}
		if w != nil {
			mf_it := engine.pool_iterator(engine.mesh_filters(w))
			for mf_other, _ in engine.pool_next(&mf_it) {
				if engine.asset_guid_is_empty(mf_other.mesh.guid) do continue
				mh_owner := engine.Transform_Handle(mf_other.owner)
				m_name := "Scene Mesh"
				if tm := engine.pool_get(&w.transforms, engine.Handle(mh_owner)); tm != nil && len(tm.name) > 0 {
					m_name = tm.name
				}
				lbl_c := fmt.ctprintf("Scene Mesh: %s", m_name)
				if im.Selectable(lbl_c, fmesh_guid == mf_other.mesh.guid && (vol.kind == .Faker_Mesh)) {
					mat_g: engine.Asset_GUID = {}
					if _, mr_o := engine.transform_get_comp(mh_owner, engine.MeshRenderer); mr_o != nil && len(mr_o.materials) > 0 {
						mat_g = mr_o.materials[0]
					}
					csg_history_ensure_baseline(vol)
					_ = cad_csg.csg_attach_mesh_instance_to_csg(vol, mf_other.mesh.guid, mat_g, auto_fit = true)
					_ = cad_csg.csg_get_or_bake_faker_mesh_sdf(mf_other.mesh.guid)
					csg_history_commit(vol)
				}
			}
		}
		if !_fmesh_combo_was_open {
			_refresh_cached_fmesh_assets()
			_fmesh_combo_was_open = true
		}
		for item in _cached_fmesh_assets {
			if im.Selectable(fmt.ctprintf("Asset: %s", item.name), fmesh_guid == item.guid && (vol.kind == .Faker_Mesh)) {
				csg_history_ensure_baseline(vol)
				_ = cad_csg.csg_attach_mesh_instance_to_csg(vol, item.guid, {}, auto_fit = true)
				_ = cad_csg.csg_get_or_bake_faker_mesh_sdf(item.guid)
				csg_history_commit(vol)
			}
		}
		im.EndCombo()
	} else {
		_fmesh_combo_was_open = false
	}

	if (vol.kind == .Faker_Mesh) {
		im.Spacing()
		if (.Faker_Render_Cut_Interior in vol.flags) {
			if _draw_cut_material_override_picker("faker_vol", &vol.faker_cut_material_guid, avail_w, "[Crater Material: Same as Mesh]") {
				vol.runtime_flags += {.GPU_Dirty}
				if s := engine.sm_scene_get_active(); s != nil do s.dirty = true
			}
		}

		obj_slug := "faker_object"
		if w != nil && owner_h != {} {
			if t_o := engine.pool_get(&w.transforms, engine.Handle(owner_h)); t_o != nil && len(t_o.name) > 0 {
				obj_slug = t_o.name
			}
		}
		fmesh_path := fmt.tprintf("assets/meshes/%s.fmesh", obj_slug)
		if im.Button(fmt.ctprintf("%s Save .fmesh", icons.ICON_MD_SAVE), {half_w, 24}) {
			_ = cad_csg.csg_save_faker_mesh_binary(vol, fmesh_path)
		}
		widgets.tooltip(fmt.ctprintf("Saves this .fmesh archetype as '%s' (zero JSON)", fmesh_path))
		im.SameLine(0, 4)
		if im.Button("+ Spawn Copy", {half_w, 24}) {
			bh := cad_csg.csg_spawn_faker_mesh_from_binary(engine.transform_world(owner_h).position + {1.2, 0, 0}, fmesh_path)
			if bh != {} do engine.inspector_request_select(bh)
		}

		if can_revert_or_rewrap_csg_mesh(owner_h) {
			if widgets.button_colored("Revert -> Normal Mesh", {0.78, 0.36, 0.16, 0.95}, {half_w, 22}) {
				if revert_csg_to_original_mesh(owner_h) do return
			}
			im.SameLine(0, 4)
			if widgets.button_colored("Detach -> Pure CSG", {0.58, 0.24, 0.20, 0.95}, {half_w, 22}) {
				if vol.kind == .Faker_Mesh do vol.kind = .Brush_Volume
				vol.flags -= {.Faker_Hide_Outer_Shell}
				_ed.faker_edit_inner_instance_gizmo = false
				cad_csg.csg_volume_rebuild(vol)
				cad_csg.csg_volume_sync_colliders_only(vol)
				if s := engine.sm_scene_get_active(); s != nil do s.dirty = true
			}
		} else if widgets.button_colored("Detach Inner Mesh (Revert to Pure CSG)", {0.68, 0.24, 0.20, 0.95}, {avail_w, 22}) {
			if vol.kind == .Faker_Mesh do vol.kind = .Brush_Volume
			vol.flags -= {.Faker_Hide_Outer_Shell}
			_ed.faker_edit_inner_instance_gizmo = false
			cad_csg.csg_volume_rebuild(vol)
			cad_csg.csg_volume_sync_colliders_only(vol)
			if s := engine.sm_scene_get_active(); s != nil do s.dirty = true
		}

		if im.TreeNode("Fine-Tune Inner Mesh Fit & Gizmo") {
			giz_act := _ed.faker_edit_inner_instance_gizmo
			if giz_act do im.PushStyleColorImVec4(.Button, {0.88, 0.64, 0.12, 0.98})
			if im.Button(
				"3D Gizmo: Editing INNER MESH (W/E/R) [ON]" if giz_act else "Edit Inner Mesh with 3D Gizmo (W/E/R)",
				{avail_w, 24},
			) {
				_ed.faker_edit_inner_instance_gizmo = !_ed.faker_edit_inner_instance_gizmo
				if _ed.faker_edit_inner_instance_gizmo do deactivate_cad_tool()
			}
			if giz_act do im.PopStyleColor(1)

			if im.Button("Auto-Fit to CSG", {half_w, 22}) {
				csg_history_ensure_baseline(vol)
				cad_csg.csg_autofit_faker_mesh_to_volume(vol)
				csg_history_commit(vol)
				if s := engine.sm_scene_get_active(); s != nil do s.dirty = true
			}
			im.SameLine(0, 4)
			if im.Button("Reset Fit", {half_w, 22}) {
				fk := cad_csg.csg_ensure_faker(vol)
				fk.mesh_offset  = {0, 0, 0}
				fk.mesh_rot_deg = {0, 0, 0}
				fk.mesh_scale   = {1, 1, 1}
				vol.runtime_flags += {.GPU_Dirty}
				cad_csg.csg_volume_sync_colliders_only(vol)
				if s := engine.sm_scene_get_active(); s != nil do s.dirty = true
			}

			fm_changed := false
			fk := cad_csg.csg_ensure_faker(vol)
			field_w := max(avail_w * 0.62, thm.px(110.0))
			im.SetNextItemWidth(field_w)
			if im.DragFloat3("Pos", &fk.mesh_offset, 0.01, -25.0, 25.0, "%.3f m") do fm_changed = true
			im.SetNextItemWidth(field_w)
			if im.DragFloat3("Rot", &fk.mesh_rot_deg, 0.5, -180.0, 180.0, "%.1f deg") do fm_changed = true
			im.SetNextItemWidth(field_w)
			if im.DragFloat3("Scale", &fk.mesh_scale, 0.01, 0.01, 50.0, "%.3f") do fm_changed = true
			im.SetNextItemWidth(field_w)
			if im.SliderFloat("Margin (m)", &fk.margin, 0.0, 0.25, "%.3f m") do fm_changed = true
			if fm_changed {
				vol.runtime_flags += {.GPU_Dirty}
				cad_csg.csg_volume_sync_colliders_only(vol)
				if s := engine.sm_scene_get_active(); s != nil do s.dirty = true
			}
			im.TreePop()
		}

		if im.TreeNode("Advanced: Shell Rules & Legacy CSG Wrap") {
			if _vol_flag_checkbox("Hide Outer CSG Shell (Show Inner Mesh)", vol, .Faker_Hide_Outer_Shell) {
				vol.runtime_flags += {.GPU_Dirty}
				if s := engine.sm_scene_get_active(); s != nil do s.dirty = true
			}
			if _vol_flag_checkbox("Render Cut Interior When Blasted/Sliced", vol, .Faker_Render_Cut_Interior) {
				vol.runtime_flags += {.GPU_Dirty}
				if s := engine.sm_scene_get_active(); s != nil do s.dirty = true
			}
			if _vol_flag_checkbox("Transfer Soft-Deform Dents", vol, .Faker_Transfer_Dents) {
				vol.runtime_flags += {.GPU_Dirty}
				if s := engine.sm_scene_get_active(); s != nil do s.dirty = true
			}
			_vol_flag_checkbox("Split .fmesh on Clip Plane Slice", vol, .Faker_Split_On_Slice)
			im.TreePop()
		}
	}
}

// ============================================================================
// CSG DRAWER 4: `4.Volume & Bake` — CANONICAL VOLUME STACK, DESTRUCTION, WRAP & BAKE
// ============================================================================

@(private = "package")
_draw_csg_drawer_bake :: proc(avail_w, half_w: f32, show_panel_btn: bool = true) {
	im.TextColored({0.45, 0.95, 0.65, 1.0}, "4. Volume Stack, Destruction & Bake")
	if vol_act, act_h := _resolve_active_volume(false); vol_act != nil {
		if can_revert_or_rewrap_csg_mesh(act_h) {
			im.SeparatorText("Mesh -> CSG Wrap Strategy")
			_draw_csg_wrap_mode_selector(avail_w)
			if widgets.button_colored("Re-Wrap Selected", {0.18, 0.56, 0.82, 0.98}, {half_w, thm.px(25)}) {
				_ed.show_sdf_colliders = true
				_ = convert_editable_mesh_to_csg(make_dynamic_physics = (.Dynamic_Rigidbody in vol_act.flags), append_to_active_volume = false)
			}
			widgets.tooltip("Re-wraps the original source mesh using the selected CSG Wrap Mode.")
			im.SameLine(0, 4)
			if widgets.button_colored("Revert -> Mesh", {0.82, 0.36, 0.16, 0.98}, {half_w, thm.px(25)}) {
				if revert_csg_to_original_mesh(act_h) {
					return
				}
			}
			widgets.tooltip("Undoes the Mesh -> CSG conversion and restores the original MeshFilter + MeshRenderer.")
			im.Separator()
		}

		// Canonical Destruction Backend, Physics & Chunk Controls
		im.SeparatorText(fmt.ctprintf("Destruction & Physics (%d Chunks)", len(vol_act.chunks)))
		if widgets.button_colored("Sync Colliders (Keep Craters)", {0.18, 0.52, 0.76, 0.95}, {half_w, thm.px(24)}) {
			cad_csg.csg_volume_sync_colliders_only(vol_act)
		}
		widgets.tooltip("Synchronizes SDF physics colliders from current geometry without erasing craters.")
		im.SameLine(0, 4)
		if im.Button("Rebuild Meshes", {half_w, thm.px(24)}) {
			cad_csg.csg_volume_rebuild(vol_act)
		}
		widgets.tooltip("Recompile all brushes into meshes and colliders.")

		if _vol_flag_checkbox("Dynamic RB", vol_act, .Dynamic_Rigidbody) {
			vol_act.runtime_flags += {.GPU_Dirty}
			cad_csg.csg_volume_sync_colliders_only(vol_act)
		}
		im.SameLine(0, 6)
		_vol_flag_checkbox("Keep Craters", vol_act, .Preserve_Craters)
		is_vox := (vol_act.destruction_backend == .Lazy_Voxel_SDF)
		if im.RadioButton("64^3 Voxel SDF", is_vox) {
			vol_act.destruction_backend = .Lazy_Voxel_SDF
			cad_csg.csg_volume_rebuild(vol_act)
		}
		widgets.tooltip("Default: untouched chunks stay crisp CAD polygons; hit chunks lazily allocate a 64^3 sparse 8^3-brick Voxel SDF grid.")
		im.SameLine(0, 6)
		if im.RadioButton("Convex CSG", !is_vox) {
			vol_act.destruction_backend = .Pure_Convex_CSG
			cad_csg.csg_volume_rebuild(vol_act)
		}

		im.SetNextItemWidth(max(avail_w * 0.56, thm.px(88.0)))
		if im.SliderFloat("Chunk Size", &vol_act.chunk_size, 4.0, 24.0, "%.1f m") {
			cad_csg.csg_volume_rebuild(vol_act)
		}
		im.SameLine(0, 4)
		if im.SmallButton("8m")  { vol_act.chunk_size = 8.0;  cad_csg.csg_volume_rebuild(vol_act) }
		im.SameLine(0, 2)
		if im.SmallButton("16m") { vol_act.chunk_size = 16.0; cad_csg.csg_volume_rebuild(vol_act) }
		im.SameLine(0, 2)
		if im.SmallButton("24m") { vol_act.chunk_size = 24.0; cad_csg.csg_volume_rebuild(vol_act) }

		im.Checkbox("Chunk Grid", &_ed.show_chunk_grid)
		im.SameLine(0, 6)
		im.Checkbox("SDF Colliders", &_ed.show_sdf_colliders)
		im.SameLine(0, 6)
		im.Checkbox("All", &_ed.show_all_sdf_colliders)
		im.Checkbox("Cut & Stamp Wireframes", &_ed.show_cut_and_blast_wireframes)

		if len(vol_act.recorded_blasts) > 0 {
			if widgets.button_colored(fmt.ctprintf("Reset %d Crater(s)", len(vol_act.recorded_blasts)), {0.72, 0.28, 0.20, 0.92}, {avail_w, thm.px(23)}) {
				cad_csg.csg_volume_reset_craters(vol_act)
			}
		}

		// Collapsible Authored Brush Stack (single canonical stack!)
		if im.TreeNode(fmt.ctprintf("Brushes (%d) & Stamps (%d)##csg_vol_stack", len(vol_act.brushes), len(vol_act.recorded_blasts))) {
			if len(vol_act.brushes) > 1 {
				if im.SmallButton("Move '-' Cuts Last") {
					csg_history_ensure_baseline(vol_act)
					if csg_volume_move_subtracts_to_end(vol_act) > 0 do csg_history_commit(vol_act)
					else do csg_history_reset(vol_act)
				}
				im.SameLine(0, 4)
				if im.SmallButton("Split All -> CSG") {
					_ = csg_split_all_brushes_to_volumes(vol_act, false)
					_ed.selected_brush_idx = 0
				}
				if im.RadioButton("Gizmo: Brush", _ed.gizmo_edits_brush) do _ed.gizmo_edits_brush = true
				im.SameLine(0, 6)
				if im.RadioButton("Whole Volume", !_ed.gizmo_edits_brush) do _ed.gizmo_edits_brush = false
			}

			remove_idx := -1
			detach_phys_idx := -1
			dup_idx := -1
			move_idx := -1
			move_dir := 0
			for &b, idx in vol_act.brushes {
				im.PushIDInt(i32(idx))
				is_sel := (_ed.selected_brush_idx == idx)
				op_tag := "[+]" if b.op == .Add else "[-]"
				lbl := fmt.ctprintf("%s %s##br_sel", op_tag, b.name)
				row_sel_w := max(im.GetContentRegionAvail().x - thm.px(124.0), thm.px(64.0))
				if im.Selectable(lbl, is_sel, {}, {row_sel_w, 0}) {
					_ed.selected_brush_idx = idx
				}
				im.SameLine(0, 2)
				if im.SmallButton(icons.ICON_MD_ARROW_DROP_UP + "##bu") && idx > 0 { move_idx = idx; move_dir = -1 }
				im.SameLine(0, 2)
				if im.SmallButton(icons.ICON_MD_ARROW_DROP_DOWN + "##bd") && idx + 1 < len(vol_act.brushes) { move_idx = idx; move_dir = 1 }
				im.SameLine(0, 2)
				if im.SmallButton("D##dup") { dup_idx = idx }
				widgets.tooltip("Duplicate brush")
				im.SameLine(0, 2)
				if im.SmallButton("RB##det") { detach_phys_idx = idx }
				widgets.tooltip("Detach into Dynamic Rigidbody CSGVolume")
				im.SameLine(0, 2)
				if im.SmallButton("+/-##flip") {
					csg_history_ensure_baseline(vol_act)
					b.op = .Subtract if b.op == .Add else .Add
					cad_csg.csg_volume_rebuild(vol_act)
					csg_history_commit(vol_act)
				}
				im.SameLine(0, 2)
				if im.SmallButton("X##del") { remove_idx = idx }
				im.PopID()
			}
			if move_idx >= 0 && move_dir != 0 {
				csg_history_ensure_baseline(vol_act)
				_ed.selected_brush_idx = csg_volume_move_brush_order(vol_act, move_idx, move_dir)
				csg_history_commit(vol_act)
			} else if dup_idx >= 0 {
				csg_history_ensure_baseline(vol_act)
				_ed.selected_brush_idx = csg_volume_duplicate_brush(vol_act, dup_idx)
				csg_history_commit(vol_act)
			} else if detach_phys_idx >= 0 {
				if new_h := csg_detach_brush_to_volume(vol_act, detach_phys_idx, true); new_h != {} {
					_ed.selected_brush_idx = 0
					engine.inspector_request_select(new_h)
				}
			} else if remove_idx >= 0 {
				csg_history_ensure_baseline(vol_act)
				if len(vol_act.brushes[remove_idx].name) > 0 do delete(vol_act.brushes[remove_idx].name)
				if vol_act.brushes[remove_idx].profile_points != nil do delete(vol_act.brushes[remove_idx].profile_points)
				ordered_remove(&vol_act.brushes, remove_idx)
				if _ed.selected_brush_idx >= len(vol_act.brushes) do _ed.selected_brush_idx = len(vol_act.brushes) - 1
				cad_csg.csg_volume_rebuild(vol_act)
				csg_history_commit(vol_act)
			}

			if len(vol_act.recorded_blasts) > 0 {
				im.Separator()
				remove_blast_idx := -1
				for &rb, b_idx in vol_act.recorded_blasts {
					im.PushIDInt(i32(10000 + b_idx))
					is_sel_b := (_ed.selected_blast_idx == b_idx)
					sh_lbl := "Sph" if rb.shape == .Sphere else ("Box" if rb.shape == .Box else ("Cyl" if rb.shape == .Cylinder else "Slc"))
					q_disp := int(rb.quality if rb.quality > 0 else u8(128))
					if im.Selectable(fmt.ctprintf("#%d %s Q:%d##st_sel", b_idx + 1, sh_lbl, q_disp), is_sel_b, {}, {max(avail_w * 0.36, thm.px(76.0)), 0}) {
						_ed.selected_blast_idx = b_idx
						_ed.selected_brush_idx = -1
					}
					im.SameLine(0, 3)
					im.SetNextItemWidth(max(avail_w * 0.28, thm.px(56.0)))
					prev_r := max(rb.radius, f32(0.08))
					if im.SliderFloat("##rb_rad", &rb.radius, 0.12, 8.0, "R:%.2f") {
						if rb.has_stamp && (rb.local_half.x > 1e-4 || rb.local_half.y > 1e-4 || rb.local_half.z > 1e-4) {
							rb.local_half *= rb.radius / prev_r
						} else {
							rb.local_half = {rb.radius, rb.radius, rb.radius}
						}
						cad_csg.csg_volume_rebuild(vol_act)
					}
					im.SameLine(0, 3)
					q_rb := i32(rb.quality if rb.quality > 0 else u8(128))
					im.SetNextItemWidth(max(avail_w * 0.18, thm.px(42.0)))
					if im.SliderInt("##rb_q", &q_rb, 1, 255, "Q:%d") {
						rb.quality = u8(clamp(q_rb, 1, 255))
						cad_csg.csg_volume_rebuild(vol_act)
					}
					im.SameLine(0, 3)
					if im.SmallButton("X##del_rb") do remove_blast_idx = b_idx
					im.PopID()
				}
				if remove_blast_idx >= 0 {
					cad_csg.csg_volume_remove_recorded_blast(vol_act, remove_blast_idx)
					if _ed.selected_blast_idx >= len(vol_act.recorded_blasts) do _ed.selected_blast_idx = len(vol_act.recorded_blasts) - 1
				}
			}
			im.TreePop()
		}

		// Canonical Bake & Convert actions
		im.SeparatorText("Bake & Convert")
		im.PushStyleColorImVec4(.Button, {0.18, 0.58, 0.36, 0.95})
		if im.Button("Bake & Save CSG Changes", {avail_w, thm.px(25)}) {
			csg_history_ensure_baseline(vol_act)
			_ = cad_csg.csg_volume_bake_changes(vol_act)
			_ed.selected_brush_idx = -1
			csg_history_commit(vol_act)
			if !engine.application_is_playing() {
				if sc := engine.sm_scene_get_active(); sc != nil && len(sc.path) > 0 {
					_ = engine.scene_save(sc, sc.path)
				}
			}
		}
		im.PopStyleColor(1)
		widgets.tooltip("Bakes all CSG brushes, booleans, extrusions, and craters into persistent convex hulls and saves .scene.")

		im.PushStyleColorImVec4(.Button, {0.78, 0.46, 0.16, 0.98})
		if im.Button("Convert CSG -> Editable Mesh", {avail_w, thm.px(25)}) {
			convert_active_csg_to_editable_mesh()
		}
		im.PopStyleColor(1)
		widgets.tooltip("Converts this CSGVolume in place into an Editable Polygon Mesh and switches to Modeling / Mesh mode.")

		if im.Button("Bake -> Static Mesh", {half_w, thm.px(23)}) {
			if mh := cad_csg.csg_volume_bake_to_static_mesh(vol_act); mh != {} {
				engine.inspector_request_select(mh)
			}
		}
		im.SameLine(0, 4)
		if im.Button("Smart Clean CSG", {half_w, thm.px(23)}) {
			csg_history_ensure_baseline(vol_act)
			_ = cad_csg.csg_volume_smart_clean_and_simplify(vol_act)
			csg_history_commit(vol_act)
			if s := engine.sm_scene_get_active(); s != nil do s.dirty = true
		}

		if im.Button("Center Pivot", {half_w, thm.px(22)}) {
			csg_history_ensure_baseline(vol_act)
			if csg_volume_recenter_pivot(vol_act) do csg_history_commit(vol_act)
			else do csg_history_reset(vol_act)
		}
		im.SameLine(0, 4)
		if im.Button("Drop to Y=0", {half_w, thm.px(22)}) {
			_ = csg_volume_drop_to_ground(vol_act, 0.0)
		}
	} else {
		im.TextDisabled("Select a CSGVolume in Scene3D.")
	}

	im.Separator()
	if show_panel_btn {
		if im.Button("Reset WorkPlane (Y=0)", {half_w, thm.px(22)}) {
			_reset_workplane_to_ground()
		}
		im.SameLine(0, 4)
		if im.Button("Dock Inspector", {half_w, thm.px(22)}) {
			wnd.open("cad_csg_panel")
		}
	} else {
		if im.Button("Reset WorkPlane (Y=0)", {avail_w, thm.px(22)}) {
			_reset_workplane_to_ground()
		}
	}
}
