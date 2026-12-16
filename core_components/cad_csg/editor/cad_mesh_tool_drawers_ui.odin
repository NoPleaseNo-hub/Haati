package cad_csg_editor

// Mesh editor drawers (Shapes, PolyEdit, Booleans, UV Suite, Save/CSG), cut material picker & deform drawer.

import "core:fmt"
import "core:math/linalg"
import "core:strings"
import im "haati:external/odin-imgui"
import engine "haati:engine"
import "haati:editor/icons"
import "haati:editor/widgets"
import wnd "haati:editor/window"
import cad_csg "haati:packages/cad_csg"
import hooks "haati:editor/plugin_hooks"

// ============================================================================
// MESH DRAWER 1: `1.Shapes` — SPAWN EDITABLE SHAPES & 3D WIREFRAME SKETCH
// ============================================================================

@(private = "package")
_draw_mesh_drawer_shapes :: proc(avail_w, half_w, third_w: f32) {
	im.TextColored({0.45, 0.95, 0.72, 1.0}, "Drawer 1: Spawn Editable Shapes & Wireframe")

	if im.Button("+ Box", {third_w, 24})    do spawn_editable_cad_mesh(0)
	widgets.tooltip("Spawn an editable box mesh and select it for editing")
	im.SameLine(0, 4)
	if im.Button("+ Cyl", {third_w, 24})    do spawn_editable_cad_mesh(1)
	widgets.tooltip("Spawn an editable cylinder mesh and select it for editing")
	im.SameLine(0, 4)
	if im.Button("+ Sphere", {third_w, 24}) do spawn_editable_cad_mesh(5)
	widgets.tooltip("Spawn an editable UV sphere mesh and select it for editing")

	if im.Button("+ Cone", {third_w, 24})   do spawn_editable_cad_mesh(3)
	widgets.tooltip("Spawn an editable cone / pyramid mesh and select it for editing")
	im.SameLine(0, 4)
	if im.Button("+ Torus", {third_w, 24})  do spawn_editable_cad_mesh(6)
	widgets.tooltip("Spawn an editable torus (ring) mesh and select it for editing")
	im.SameLine(0, 4)
	if im.Button("+ Wedge", {third_w, 24})  do spawn_editable_cad_mesh(2)
	widgets.tooltip("Spawn an editable wedge / ramp mesh and select it for editing")

	if im.Button("+ Stairs", {third_w, 24}) do spawn_editable_cad_mesh(7)
	widgets.tooltip("Spawn an editable linear staircase mesh and select it for editing")
	im.SameLine(0, 4)
	im.PushStyleColorImVec4(.Button, {0.16, 0.58, 0.44, 0.95})
	if im.Button("+ Car Wireframe", {avail_w - third_w - 4.0, 24}) do spawn_editable_cad_mesh(8)
	im.PopStyleColor(1)
	widgets.tooltip("Spawns a 3D AutoCAD-style Car Wireframe Cage + Polygon Coupe Chassis")

	im.Spacing()
	im.SetNextItemWidth(avail_w * 0.58)
	im.DragFloat3("Shape Size", &_mesh_ed.shape_dims, 0.05, 0.1, 20.0, "%.2f m")
	widgets.tooltip("Width / Height / Depth (m) for newly spawned shapes")

	im.SetNextItemWidth(avail_w * 0.58)
	segs_i32 := i32(_mesh_ed.shape_subdivs)
	if im.SliderInt("Segments", &segs_i32, 3, 24) {
		_mesh_ed.shape_subdivs = int(segs_i32)
	}
	widgets.tooltip("Circumference segments for Cylinder / Sphere / Cone / Torus")

	im.SeparatorText("AutoCAD 3D Wireframe Sketch")
	wf_act := _mesh_ed.wire_draw_mode
	if wf_act do im.PushStyleColorImVec4(.Button, {0.16, 0.68, 0.50, 0.98})
	if im.Button("3D Wireframe Draw: ON" if wf_act else "3D Wireframe Sketch Mode", {half_w, 24}) {
		_mesh_ed.wire_draw_mode = !_mesh_ed.wire_draw_mode
		_mesh_ed.wire_last_vert = -1
		if _mesh_ed.wire_draw_mode && _mesh_ed.target_owner == {} {
			spawn_editable_cad_mesh(8)
		}
	}
	if wf_act do im.PopStyleColor(1)
	widgets.tooltip("Click points in 3D to sketch wireframe edges (RMB ends chain, X/Y/Z locks axis)")
	im.SameLine(0, 4)
	if im.Button("Skin Wire -> Faces", {half_w, 24}) {
		mesh_op_skin_wireframe_to_faces()
	}
	widgets.tooltip("Detects closed 3-edge and 4-edge wireframe loops and skins them into polygon faces")
}

// ============================================================================
// MESH DRAWER 2: `2.PolyEdit` — CONTEXT-SENSITIVE VERT / EDGE / FACE / OBJECT
// ============================================================================

@(private = "package")
_draw_mesh_drawer_poly_edit :: proc(avail_w, half_w, third_w, fourth_w: f32) {
	im.TextColored({0.45, 0.88, 1.0, 1.0}, "Drawer 2: Poly Edit ([1]Vert [2]Edge [3]Face)")

	sel_modes := [4]struct {
		mode:   Mesh_Select_Mode,
		sym:    widgets.CAD_Vector_Symbol,
		lbl:    cstring,
		btn_id: cstring,
		tip:    cstring,
	}{
		{.Vertex, .Vertex_Mode, "1 Vert", "##m_sel_v", "Vertex Mode (1): pick, move, weld, connect, or fill polygon vertices"},
		{.Edge,   .Edge_Mode,   "2 Edge", "##m_sel_e", "Edge Mode (2): bevel, extrude, split, loop-cut, or mark UV seams on edges"},
		{.Face,   .Face_Mode,   "3 Face", "##m_sel_f", "Face Mode (3): extrude, inset, bevel, subdivide, or flip polygon faces"},
		{.Object, .Object_Mode, "4 Obj",  "##m_sel_o", "Object Mode (4): whole-mesh Q/E/R transform, pivot edit, and multi-mesh booleans"},
	}
	for sm, i in sel_modes {
		if i > 0 do im.SameLine(0, 4)
		act := (_mesh_ed.select_mode == sm.mode)
		if widgets.cad_symbol_label_button(sm.sym, sm.lbl, sm.btn_id, {fourth_w, 26}, sm.tip, act, {0.20, 0.58, 0.82, 0.98}) {
			_mesh_ed.select_mode = sm.mode
			_mesh_ed.wire_draw_mode = false
			_clear_active_op()
		}
	}

	if _mesh_ed.select_mode != .Object {
		modes := [3]struct {
			m:   Mesh_Xform_Mode,
			lbl: cstring,
		}{{.Move, "Move (Q/W)"}, {.Rotate, "Rotate (E)"}, {.Scale, "Scale (R)"}}
		for md, i in modes {
			if i > 0 do im.SameLine(0, 4)
			act := _mesh_ed.xform_mode == md.m && !_mesh_ed.pivot_edit
			if act do im.PushStyleColorImVec4(.Button, {0.20, 0.58, 0.82, 0.98})
			if im.Button(md.lbl, {third_w, 22}) {
				_mesh_ed.xform_mode = md.m
				_mesh_ed.pivot_edit = false
			}
			if act do im.PopStyleColor(1)
		}
		im.Checkbox("Local/Normal Gizmo", &_mesh_ed.local_gizmo_space)
		im.SameLine(0, 8)
		im.Checkbox("X-Ray (Alt+Z)", &_mesh_ed.xray_mode)
	}

	im.Separator()

	switch _mesh_ed.select_mode {
	case .Vertex:
		im.TextColoredUnformatted({1.0, 0.85, 0.30, 1.0}, fmt.ctprintf("Vertex Tools (%d selected):", len(_mesh_ed.selected_verts)))
		im.TextDisabled("Shift/Ctrl+Click 3+ verts -> Make Face (F)")

		can_make_face := len(_mesh_ed.selected_verts) >= 2
		if !can_make_face do im.BeginDisabled()
		im.PushStyleColorImVec4(.Button, {0.18, 0.62, 0.38, 0.98})
		if im.Button("Make Face / Fill (F)", {half_w, 25}) {
			mesh_op_make_face_from_selected_verts()
		}
		im.PopStyleColor(1)
		if !can_make_face do im.EndDisabled()
		widgets.tooltip("Select 3 or more vertices and click (or press F) to build a new polygon face!")

		im.SameLine(0, 4)
		if !can_make_face do im.BeginDisabled()
		if im.Button("Connect / Split (J)", {half_w, 25}) {
			mesh_op_connect_selected_verts()
		}
		if !can_make_face do im.EndDisabled()
		widgets.tooltip("Splits any face containing 2 selected vertices along the chord connecting them (Shortcut: J)")

		if im.Button("Weld Selected Verts", {half_w, 23}) {
			mesh_op_weld_vertices(_mesh_ed.weld_distance, collapse_selected = true)
		}
		im.SameLine(0, 4)
		if im.Button("Dissolve Verts", {half_w, 23}) {
			mesh_op_dissolve_selected_verts()
		}
		im.SetNextItemWidth(avail_w - 85.0)
		im.SliderFloat("Weld Dist", &_mesh_ed.weld_distance, 0.001, 0.50, "%.3f m")
		if im.Button("Delete Selected Verts (Del)", {avail_w, 22}) {
			mesh_editor_delete_selection()
		}

	case .Edge:
		im.TextColored({1.0, 0.85, 0.30, 1.0}, "Edge Tools:")
		has_e := _mesh_ed.has_selected_edge
		if !has_e do im.BeginDisabled()
		im.PushStyleColorImVec4(.Button, {0.20, 0.56, 0.82, 0.98})
		if im.Button("Bevel Edge (B)", {half_w, 25}) {
			_begin_active_op(.Bevel_Edge)
			mesh_op_bevel_selected_edge(_mesh_ed.bevel_amount)
		}
		im.PopStyleColor(1)
		im.SameLine(0, 4)
		if im.Button("Extrude Edge (E)", {half_w, 25}) {
			_begin_active_op(.Extrude)
			mesh_op_extrude_selected(_mesh_ed.extrude_amount)
		}
		if im.Button("Split Edge Midpoint", {half_w, 23}) {
			_clear_active_op()
			mesh_op_subdivide_selected()
		}
		im.SameLine(0, 4)
		if im.Button("Close Edge Hole (F)", {half_w, 23}) {
			_clear_active_op()
			mesh_op_close_open_holes()
		}
		if !has_e do im.EndDisabled()

		im.SetNextItemWidth(avail_w - 90.0)
		if im.SliderFloat("Bevel Width", &_mesh_ed.bevel_amount, 0.04, 0.65, "%.2f") {
			if _mesh_ed.active_op == .Bevel_Edge do _reapply_active_op(commit = false)
		}
		if im.IsItemDeactivatedAfterEdit() && _mesh_ed.active_op == .Bevel_Edge {
			_reapply_active_op(commit = true)
		}

		im.SetNextItemWidth(avail_w - 90.0)
		if im.SliderFloat("Extrude Dist", &_mesh_ed.extrude_amount, -3.0, 3.0, "%.2f m") {
			if _mesh_ed.active_op == .Extrude do _reapply_active_op(commit = false)
		}
		if im.IsItemDeactivatedAfterEdit() && _mesh_ed.active_op == .Extrude {
			_reapply_active_op(commit = true)
		}

		im.TextColored({0.75, 0.90, 1.0, 1.0}, "Edge Loop Cut:")
		if im.Button("Loop Cut X", {third_w, 22}) { _begin_active_op(.Loop_Cut); _mesh_ed.op_loop_axis = 0; mesh_op_loop_cut(0, _mesh_ed.cut_plane_offset) }
		im.SameLine(0, 4)
		if im.Button("Loop Cut Y", {third_w, 22}) { _begin_active_op(.Loop_Cut); _mesh_ed.op_loop_axis = 1; mesh_op_loop_cut(1, _mesh_ed.cut_plane_offset) }
		im.SameLine(0, 4)
		if im.Button("Loop Cut Z", {third_w, 22}) { _begin_active_op(.Loop_Cut); _mesh_ed.op_loop_axis = 2; mesh_op_loop_cut(2, _mesh_ed.cut_plane_offset) }
		im.SetNextItemWidth(avail_w * 0.52)
		if im.SliderFloat("Loop Offset", &_mesh_ed.cut_plane_offset, -3.0, 3.0, "%.2f m") {
			if _mesh_ed.active_op == .Loop_Cut do _reapply_active_op(commit = false)
		}
		if im.IsItemDeactivatedAfterEdit() && _mesh_ed.active_op == .Loop_Cut {
			_reapply_active_op(commit = true)
		}
		im.SameLine(0, 6)
		im.Checkbox("3D Plane", &_mesh_ed.show_cut_plane_preview)

		if has_e {
			if im.Button("Mark / Clear UV Seam (Orange)", {avail_w, 22}) do mesh_uv_toggle_selected_edge_seam()
			if im.Button("Delete Selected Edge (Del)", {avail_w, 22})   do mesh_editor_delete_selection()
		}

	case .Face:
		im.TextColored({1.0, 0.85, 0.30, 1.0}, "Face Tools (Gold Handle = +Extrude / -Tunnel):")
		has_f := _mesh_ed.selected_face >= 0 && _mesh_ed.selected_face < len(_mesh_ed.faces)

		if !has_f do im.BeginDisabled()
		im.PushStyleColorImVec4(.Button, {0.82, 0.56, 0.14, 0.98})
		if im.Button("Extrude (E)", {third_w, 25}) {
			_begin_active_op(.Extrude)
			mesh_op_extrude_selected(_mesh_ed.extrude_amount)
		}
		im.PopStyleColor(1)
		im.SameLine(0, 4)
		im.PushStyleColorImVec4(.Button, {0.16, 0.62, 0.74, 0.98})
		if im.Button("Inset (I)", {third_w, 25}) {
			_begin_active_op(.Inset)
			mesh_op_inset_selected_face(_mesh_ed.inset_amount)
		}
		im.PopStyleColor(1)
		im.SameLine(0, 4)
		im.PushStyleColorImVec4(.Button, {0.24, 0.54, 0.84, 0.98})
		if im.Button("Bevel (B)", {third_w, 25}) {
			_begin_active_op(.Bevel_Face)
			mesh_op_bevel_selected_face(_mesh_ed.bevel_amount, _mesh_ed.bevel_height)
		}
		im.PopStyleColor(1)

		if im.Button("Subdivide", {third_w, 22})   { _clear_active_op(); mesh_op_subdivide_selected() }
		im.SameLine(0, 4)
		if im.Button("Flip Normal", {third_w, 22}) { _clear_active_op(); mesh_op_flip_selected_face_normal() }
		im.SameLine(0, 4)
		if im.Button("Delete Face", {third_w, 22}) { mesh_editor_delete_selection() }
		if !has_f do im.EndDisabled()

		im.SetNextItemWidth(avail_w - 92.0)
		if im.SliderFloat("Extrude Dist", &_mesh_ed.extrude_amount, -3.0, 3.0, "%+.2f m") {
			if _mesh_ed.active_op == .Extrude do _reapply_active_op(commit = false)
		}
		if im.IsItemDeactivatedAfterEdit() && _mesh_ed.active_op == .Extrude do _reapply_active_op(commit = true)

		im.SetNextItemWidth(avail_w - 92.0)
		if im.SliderFloat("Inset Width", &_mesh_ed.inset_amount, 0.05, 0.80, "%.2f") {
			if _mesh_ed.active_op == .Inset do _reapply_active_op(commit = false)
		}
		if im.IsItemDeactivatedAfterEdit() && _mesh_ed.active_op == .Inset do _reapply_active_op(commit = true)

		im.SetNextItemWidth(avail_w - 92.0)
		if im.SliderFloat("Bevel Width", &_mesh_ed.bevel_amount, 0.04, 0.75, "%.2f") {
			if _mesh_ed.active_op == .Bevel_Face do _reapply_active_op(commit = false)
		}
		if im.IsItemDeactivatedAfterEdit() && _mesh_ed.active_op == .Bevel_Face do _reapply_active_op(commit = true)

		im.SetNextItemWidth(avail_w - 92.0)
		if im.SliderFloat("Bevel Height", &_mesh_ed.bevel_height, -1.0, 1.0, "%+.2f m") {
			if _mesh_ed.active_op == .Bevel_Face do _reapply_active_op(commit = false)
		}
		if im.IsItemDeactivatedAfterEdit() && _mesh_ed.active_op == .Bevel_Face do _reapply_active_op(commit = true)

	case .Object:
		im.TextColored({0.55, 0.95, 0.75, 1.0}, "Whole-Mesh Q/E/R Transform & Pivot:")
		piv := _mesh_ed.pivot_edit
		if piv do im.PushStyleColorImVec4(.Button, {0.78, 0.30, 0.74, 0.98})
		if im.Button("Edit Pivot / Origin: ON (O)" if piv else "Edit Pivot / Origin (O)", {avail_w, 23}) {
			_mesh_ed.pivot_edit = !_mesh_ed.pivot_edit
		}
		if piv do im.PopStyleColor(1)
		if im.Button("Origin->Center", {third_w, 22}) {
			if _, _, c, ok := _mesh_geometry_world_bounds(); ok do _mesh_set_origin_world(c)
		}
		im.SameLine(0, 4)
		if im.Button("Origin->Bottom", {third_w, 22}) {
			if lo, _, c, ok := _mesh_geometry_world_bounds(); ok do _mesh_set_origin_world({c.x, lo.y, c.z})
		}
		im.SameLine(0, 4)
		if im.Button("Mirror +X->-X", {third_w, 22}) {
			mesh_op_mirror_x()
		}
	}

	im.Spacing()
	im.PushStyleColorImVec4(.Button, {0.18, 0.56, 0.52, 0.96})
	if im.Button("Simplify / Clean Mesh (Reduce Pointless Verts)", {avail_w, 23}) {
		_clear_active_op()
		mesh_op_simplify_and_clean_mesh()
	}
	im.PopStyleColor(1)
}

// ============================================================================
// MESH DRAWER 3: `3.Booleans` — UNREAL-STYLE MULTI-MESH BOOLEANS (`Ctrl+Click`)
// ============================================================================

@(private = "package")
_draw_mesh_drawer_booleans :: proc(avail_w, half_w, third_w: f32) {
	im.TextColored({1.0, 0.85, 0.30, 1.0}, "Drawer 3: Multi-Mesh Booleans (A & B)")
	im.TextColored({0.55, 0.95, 0.75, 1.0}, "Scene3D Q/E/R moves meshes; Ctrl+Click selects 2+!")

	if _mesh_ed.select_mode != .Object {
		if im.Button("Switch to [4] Whole-Mesh Object Mode (Q/E/R)", {avail_w, 23}) {
			_mesh_ed.select_mode = .Object
			_mesh_ed.wire_draw_mode = false
		}
	}

	w_b := engine.ctx_world()
	all_sel := engine.inspector_selection_all()
	sel_meshes := make([dynamic]engine.Transform_Handle, 0, len(all_sel), context.temp_allocator)
	if w_b != nil {
		for sh in all_sel {
			if sh == {} || !engine.pool_valid(&w_b.transforms, engine.Handle(sh)) do continue
			_, mf_p  := engine.transform_get_comp(sh, engine.MeshFilter)
			_, csg_p := engine.transform_get_comp(sh, cad_csg.CSGVolume)
			adm_ex, _ := hooks.rig_has_armature_mesh(sh)
			if mf_p != nil || csg_p != nil || adm_ex {
				append(&sel_meshes, sh)
			}
		}
	}

	target_h := _mesh_ed.target_owner
	tool_h: engine.Transform_Handle = {}
	extra_tools := make([dynamic]engine.Transform_Handle, 0, 4, context.temp_allocator)

	if len(sel_meshes) >= 2 {
		is_target_in_sel := false
		for sm in sel_meshes do if sm == target_h { is_target_in_sel = true; break }
		if !is_target_in_sel {
			target_h = sel_meshes[0]
		}
		for sm in sel_meshes {
			if sm == target_h do continue
			if tool_h == {} {
				tool_h = sm
			} else {
				append(&extra_tools, sm)
			}
		}
	} else if _mesh_ed.bool_target_b != {} && _mesh_ed.bool_target_b != target_h &&
	          w_b != nil && engine.pool_valid(&w_b.transforms, engine.Handle(_mesh_ed.bool_target_b)) {
		tool_h = _mesh_ed.bool_target_b
	}

	target_name := "Mesh A"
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

	im.TextColoredUnformatted({0.25, 0.95, 0.45, 1.0}, fmt.ctprintf("Target (Mesh A): %s", target_name))
	if tool_h != {} {
		extra_lbl := ""
		if len(extra_tools) > 0 do extra_lbl = fmt.tprintf(" (+ %d more)", len(extra_tools))
		im.TextColoredUnformatted({0.35, 0.85, 1.0, 1.0}, fmt.ctprintf("Tool(s) (Mesh B): %s%s", tool_name, extra_lbl))
		if im.Button("Swap (A <-> B)", {-1, 22}) {
			_mesh_ed.target_owner = {}
			engine.inspector_request_select(tool_h)
			_sync_mesh_editor_with_selection()
			_mesh_ed.bool_target_b = target_h
		}
		widgets.tooltip("Swaps Target Mesh A and Tool Mesh B")
	} else {
		im.TextColored({0.95, 0.85, 0.35, 1.0}, "Hold Ctrl + Click a 2nd mesh in Scene3D!")
	}

	im.Checkbox("Delete Tool B After Boolean##mesh_consume", &_mesh_ed.bool_consume_tools)
	widgets.tooltip("When checked (default), Tool Mesh B is deleted after joining/subtracting so it never blocks carved holes.")

	has_tools := (tool_h != {})
	if !has_tools do im.BeginDisabled()
	if widgets.cad_symbol_label_button(.Union, "A+B Union", "##mesh_bool_union", {third_w, 26}, "Boolean Union (A + B): Welds Target A and Tool B together in world space, removing internal intersecting faces!", true, {0.18, 0.62, 0.38, 0.98}) {
		all_tools := make([dynamic]engine.Transform_Handle, 0, len(extra_tools) + 1, context.temp_allocator)
		append(&all_tools, tool_h)
		append(&all_tools, ..extra_tools[:])
		mesh_op_boolean_multi(target_h, all_tools[:], 0, _mesh_ed.bool_consume_tools)
	}

	im.SameLine(0, 4)
	if widgets.cad_symbol_label_button(.Subtract, "A-B Cut", "##mesh_bool_sub", {third_w, 26}, "Boolean Subtract / Difference (A - B): Carves Tool Mesh B out of Target Mesh A in world space!", true, {0.84, 0.32, 0.22, 0.98}) {
		all_tools := make([dynamic]engine.Transform_Handle, 0, len(extra_tools) + 1, context.temp_allocator)
		append(&all_tools, tool_h)
		append(&all_tools, ..extra_tools[:])
		mesh_op_boolean_multi(target_h, all_tools[:], 1, _mesh_ed.bool_consume_tools)
	}

	im.SameLine(0, 4)
	if widgets.cad_symbol_label_button(.Intersect, "A&B Inter", "##mesh_bool_int", {third_w, 26}, "Boolean Intersection (A & B): Keeps only the overlapping volume shared by Target A and Tool B!", true, {0.35, 0.52, 0.88, 0.98}) {
		all_tools := make([dynamic]engine.Transform_Handle, 0, len(extra_tools) + 1, context.temp_allocator)
		append(&all_tools, tool_h)
		append(&all_tools, ..extra_tools[:])
		mesh_op_boolean_multi(target_h, all_tools[:], 2, _mesh_ed.bool_consume_tools)
	}
	if !has_tools do im.EndDisabled()

	im.TextDisabled("Tip: Right-click in Scene3D with 2+ Meshes/CSGs selected for quick Booleans!")

	im.SeparatorText("Plane Cut (PlnCut) & 3D Cutter Box")
	im.SetNextItemWidth(avail_w * 0.52)
	im.SliderFloat("Cut Offset", &_mesh_ed.cut_plane_offset, -3.0, 3.0, "%.2f m")
	im.SameLine(0, 6)
	im.Checkbox("3D Plane", &_mesh_ed.show_cut_plane_preview)
	if im.Button("PlnCut Y", {third_w, 22}) { _mesh_ed.cut_plane_axis = 1; mesh_op_plane_cut(1, _mesh_ed.cut_plane_offset, true) }
	im.SameLine(0, 4)
	if im.Button("PlnCut X", {third_w, 22}) { _mesh_ed.cut_plane_axis = 0; mesh_op_plane_cut(0, _mesh_ed.cut_plane_offset, true) }
	im.SameLine(0, 4)
	if im.Button("PlnCut Z", {third_w, 22}) { _mesh_ed.cut_plane_axis = 2; mesh_op_plane_cut(2, _mesh_ed.cut_plane_offset, true) }

	im.Checkbox("3D Cutter Box Gizmo (Enter = Cut)", &_mesh_ed.show_cutter_box_gizmo)
	if _mesh_ed.show_cutter_box_gizmo {
		if im.Button("-Cut Box", {half_w, 22}) do mesh_op_boolean_box(.Subtract)
		im.SameLine(0, 4)
		if im.Button("+Union Box", {half_w, 22}) do mesh_op_boolean_box(.Add)
	}
}

// ============================================================================
// MESH DRAWER 4: `4.UV Suite` — UV UNWRAPPER & 2D UV EDITOR WINDOW
// ============================================================================

@(private = "package")
_draw_mesh_drawer_uv_suite :: proc(avail_w, half_w, third_w: f32) {
	im.TextColored({0.35, 0.90, 1.0, 1.0}, "Drawer 4: UV Unwrapper & 2D UV Editor")

	im.PushStyleColorImVec4(.Button, {0.18, 0.55, 0.78, 0.98})
	if im.Button(fmt.ctprintf("%s Open 2D UV Editor Window", icons.ICON_MD_IMAGE), {avail_w, 28}) {
		open_uv_editor_window()
	}
	im.PopStyleColor(1)
	widgets.tooltip("Opens the interactive 2D UV Editor Window with texture backdrop, UV island selection, and vertex/face dragging!")

	im.SeparatorText("1-Click UV Projection & Unwrapping")
	if im.Button("Box Unwrap", {third_w, 24})   do mesh_uv_unwrap_box(1.0, fit_01 = true)
	widgets.tooltip("Cubic 6-axis box unwrap: projects every face onto its closest cardinal axis")
	im.SameLine(0, 4)
	if im.Button("Planar View", {third_w, 24})  do mesh_uv_unwrap_planar(3, 1.0, fit_01 = true)
	widgets.tooltip("Projects faces onto the normal/view plane")
	im.SameLine(0, 4)
	if im.Button("Auto-Islands", {third_w, 24}) do mesh_uv_auto_unwrap_islands(0.02)
	widgets.tooltip("Automatically segments faces by angle & seams into UV islands, flattens them, and packs into [0, 1]!")

	if im.Button("Cylinder", {third_w, 23})     do mesh_uv_unwrap_cylinder(1, fit_01 = true)
	im.SameLine(0, 4)
	if im.Button("Sphere", {third_w, 23})       do mesh_uv_unwrap_sphere(fit_01 = true)
	im.SameLine(0, 4)
	if im.Button("Pack Islands", {third_w, 23}) do mesh_uv_pack_islands(0.02)

	im.SeparatorText("UV Transform & Seams")
	if im.Button("Fit 0-1", {third_w, 22})      do mesh_uv_fit_01()
	im.SameLine(0, 4)
	if im.Button("Rot 90 deg", {third_w, 22})   do mesh_uv_rotate_90(true)
	im.SameLine(0, 4)
	if im.Button("Flip U", {third_w, 22})       do mesh_uv_flip(true, false)

	if im.Button("Flip V", {half_w, 22})        do mesh_uv_flip(false, true)
	im.SameLine(0, 4)
	if im.Button(fmt.ctprintf("Clear Seams (%d)", len(_mesh_ed.uv_seams)), {half_w, 22}) {
		mesh_uv_clear_all_seams()
	}
}

// ============================================================================
// MESH DRAWER 5: `5.Save/CSG` — SAVE TO DISK & MULTI-PASS MESH <-> CSG
// ============================================================================

@(private = "package")
_draw_mesh_drawer_convert :: proc(avail_w, half_w: f32) {
	im.TextColored({0.95, 0.85, 0.35, 1.0}, "Drawer 5: Save to Disk & Convert <-> CSG")
	if len(_mesh_ed.verts) == 0 {
		im.TextDisabled("Select any Mesh/CSG in Scene3D or spawn a shape in Drawer 1.")
		return
	}

	im.PushStyleColorImVec4(.Button, {0.20, 0.52, 0.78, 0.98})
	if im.Button(fmt.ctprintf("%s Save Mesh to Disk (.glb + .obj)", icons.ICON_MD_SAVE), {avail_w, 26}) {
		_, _ = mesh_op_save_to_disk()
	}
	im.PopStyleColor(1)
	widgets.tooltip("Writes this mesh to disk as 'assets/meshes/<Name>.glb' (glTF 2.0 binary) and '.obj', imports into AssetDB, and binds to MeshFilter!")
	if len(_mesh_ed.save_status) > 0 {
		im.TextColoredUnformatted({0.35, 0.98, 0.55, 1.0}, strings.clone_to_cstring(_mesh_ed.save_status, context.temp_allocator))
	}

	im.SeparatorText("Convert to .fmesh / CSG")
	if _mesh_ed.report_dirty {
		_evaluate_mesh_csg_compliance()
	}
	r := &_mesh_ed.report
	is_dense_mesh := r.face_count > 1200
	is_watertight_ready := r.has_valid_volume && r.open_boundary_edges == 0 && r.inverted_normal_faces == 0
	if is_dense_mesh {
		im.PushStyleColorImVec4(.Text, {0.35, 0.95, 0.65, 1.0})
		im.TextWrappedUnformatted(fmt.ctprintf("%s High-Poly Mesh (%dV, %dF) — Ready for 1-Click .fmesh (no CAD repair needed)", icons.ICON_MD_CHECK, r.vert_count, r.face_count))
		im.PopStyleColor(1)
		if im.TreeNode("Optional: Low-Poly Mesh Repair") {
			if im.Button("Recalculate Outward Normals", {avail_w, 22}) {
				mesh_op_recalculate_outward_normals()
			}
			if r.open_boundary_edges > 0 {
				if im.Button("Close Small Open Holes", {avail_w, 22}) {
					mesh_op_close_open_holes()
					_rebuild_editable_mesh_gpu(commit = true)
				}
			}
			im.TreePop()
		}
	} else if is_watertight_ready {
		im.PushStyleColorImVec4(.Text, {0.28, 0.96, 0.48, 1.0})
		if r.concave_face_count == 0 {
			im.TextWrappedUnformatted(fmt.ctprintf("%s Watertight Convex Mesh (%dV, %dF)", icons.ICON_MD_CHECK, r.vert_count, r.face_count))
		} else {
			im.TextWrappedUnformatted(fmt.ctprintf("%s Watertight Concave / Tunnel Mesh (%dV, %dF) — Ready for Multi-Hull CSG!", icons.ICON_MD_CHECK, r.vert_count, r.face_count))
		}
		im.PopStyleColor(1)
	} else {
		im.PushStyleColorImVec4(.Text, {1.0, 0.52, 0.28, 1.0})
		im.TextWrappedUnformatted(fmt.ctprintf("%s Repair Needed (%d open edges, %d flipped):", icons.ICON_MD_WARNING, r.open_boundary_edges, r.inverted_normal_faces))
		im.PopStyleColor(1)
		if r.open_boundary_edges > 0 {
			if im.Button("Auto-Fix: Multi-Pass Stitch & Close Holes", {avail_w, 22}) {
				_stitch_and_miter_clean_coplanar_faces()
				_evaluate_mesh_csg_compliance()
				if _mesh_ed.report.open_boundary_edges > 0 {
					mesh_op_close_open_holes()
				}
				_rebuild_editable_mesh_gpu(commit = true)
			}
		}
		if r.inverted_normal_faces > 0 {
			if im.Button("Auto-Fix: Flip Normals Outward", {avail_w, 22}) do mesh_op_recalculate_outward_normals()
		}
	}

	im.Spacing()
	im.SeparatorText("SDF / CSG Wrapper & Live Collider Tuner")
	_draw_csg_wrap_mode_selector(avail_w)
	im.Checkbox("Dynamic Physics (Falls / Collides)", &_mesh_ed.fmesh_make_dynamic)
	widgets.tooltip("When checked, the wrapped volume simulates as a falling/colliding dynamic SDF rigidbody.")

	if can_revert_or_rewrap_csg_mesh() {
		if widgets.button_colored("Re-Wrap with Selected Strategy", {0.18, 0.56, 0.82, 0.98}, {half_w, 26}) {
			_ed.show_sdf_colliders = true
			_ = convert_editable_mesh_to_csg(make_dynamic_physics = _mesh_ed.fmesh_make_dynamic, append_to_active_volume = false)
		}
		im.SameLine(0, 4)
		if widgets.button_colored("Undo: Revert -> Mesh", {0.82, 0.36, 0.16, 0.98}, {half_w, 26}) {
			_ = revert_csg_to_original_mesh()
		}
	} else {
		if widgets.button_colored("Wrap Mesh -> SDF / CSG Volume", {0.14, 0.68, 0.42, 0.98}, {avail_w, 28}) {
			_ed.show_sdf_colliders = true
			_ = convert_editable_mesh_to_csg(make_dynamic_physics = _mesh_ed.fmesh_make_dynamic, append_to_active_volume = false)
		}
		widgets.tooltip("Wraps the selected mesh with the chosen strategy (Analytic SDF Primitive, Jolt Multi-Prim Compound, Geodesic Hulls, or .fmesh Brickmap)!")
	}

	if im.Button("-> Append Hulls into Active CSG Volume", {avail_w, 23}) {
		_ = convert_editable_mesh_to_csg(make_dynamic_physics = false, append_to_active_volume = true)
	}
}

// ============================================================================
// PER-TOOL RIGHT-CLICK DROPDOWN SETTINGS CALLBACKS
// ============================================================================

// Responsive field width helper for CAD drawers & right-click settings popups so
// trailing ImGui widget labels never clip on the right edge at narrow or default widths.
@(private = "file")
_cad_ctrl_width :: #force_inline proc(label_reserve: f32 = 118.0) -> f32 {
	avail := im.GetContentRegionAvail().x
	if avail <= 40.0 do return 160.0
	return clamp(avail - label_reserve, 86.0, 260.0)
}

draw_spline_tool_right_click_settings :: proc() {
	_ensure_init()
	im.Text("2D Spline / Polyline Sketch Settings:")
	im.Checkbox("Smooth Catmull-Rom Spline (C)", &_ed.sketch_next_smooth)
	widgets.tooltip("The next placed point is a smooth curve point instead of a sharp corner (C toggles)")
	im.Checkbox("Wall-Strip Mode (Open Line -> Wall)", &_ed.spline_wall_strip)
	widgets.tooltip("Press Enter on 2+ open points to thicken the polyline into an architectural wall strip of exact thickness!")
	if _ed.spline_wall_strip {
		im.SetNextItemWidth(_cad_ctrl_width(118.0))
		im.SliderFloat("Wall Thick (m)", &_ed.spline_wall_thickness, 0.08, 3.0, "%.2f m")
		widgets.tooltip("Thickness in meters when extruding an open polyline wall strip")
	}
	im.SetNextItemWidth(_cad_ctrl_width(118.0))
	im.SliderFloat("Curve Tension", &_ed.sketch_tension, 0.0, 0.85, "%.2f")
	widgets.tooltip("How tightly smooth points curve: 0 = round and loose, higher = tighter")
	im.SetNextItemWidth(_cad_ctrl_width(118.0))
	im.SliderFloat("Extrude Height", &_ed.extrude_height, -10.0, 10.0, "%.2f m")
	widgets.tooltip("Default height a sketch is extruded to (negative = downward)")
	im.Separator()
	im.Checkbox("True Anchor Polar Angle Snap", &_ed.axis_snap_enabled)
	widgets.tooltip("Projects angle rays strictly from your clicked anchor point (never snaps to world {0,0} before Point 1!). Hold Alt for momentary Free angle")
	if _ed.axis_snap_enabled {
		im.SetNextItemWidth(_cad_ctrl_width(118.0))
		p_custom := _ed.polar_step_deg
		if im.DragFloat("Polar Step (°)", &p_custom, 0.5, 0.5, 90.0, "%.1f°") {
			_ed.polar_step_deg = clamp(p_custom, 0.5, 90.0)
		}
		im.SetNextItemWidth(_cad_ctrl_width(118.0))
		if im.BeginCombo("Polar Preset", fmt.ctprintf("%.1f°", _ed.polar_step_deg)) {
			steps := [8]f32{1.0, 5.0, 10.0, 15.0, 22.5, 30.0, 45.0, 90.0}
			for st in steps {
				if im.Selectable(fmt.ctprintf("%.1f°", st), abs(_ed.polar_step_deg - st) < 0.05) {
					_ed.polar_step_deg = st
				}
			}
			im.EndCombo()
		}
		widgets.tooltip("Angular protractor increment around your anchor point (supports <15° custom angles!)")
		im.Checkbox("Polar Origin: First Point (P0)", &_ed.polar_origin_first_pt)
		widgets.tooltip("Unchecked = measure angle from the last placed segment vertex; Checked = measure radial angle from the very first clicked point (P0)")
	}
	im.Checkbox("Magnetic OSNAP (Vert / Mid / Center)", &_ed.osnap_enabled)
	widgets.tooltip("Magnetically snaps to existing CSG vertices, edge midpoints, and face centers (hold Alt to bypass)")
	im.SetNextItemWidth(_cad_ctrl_width(118.0))
	im.SliderFloat("Grid Snap Step", &_ed.snap_step, 0.05, 2.0, "%.2f m")
	widgets.tooltip("Radial / metric grid step in meters for drawing and extrusion")
}

draw_box_tool_right_click_settings :: proc() {
	_ensure_init()
	im.Text("3D Box / Primitive Builder Settings:")
	prim_names := [6]cstring{"Box", "Wedge (Ramp)", "Hex Pillar (6)", "Oct Column (8)", "Cylinder (12)", "Bevel Box"}
	p_idx := clamp(int(_ed.primitive), 0, 5)
	im.SetNextItemWidth(_cad_ctrl_width(118.0))
	if im.BeginCombo("Primitive Shape", prim_names[p_idx]) {
		for i in 0 ..< 6 {
			if im.Selectable(prim_names[i], p_idx == i) {
				_ed.primitive = cad_csg.Brush_Primitive(i)
			}
		}
		im.EndCombo()
	}
	widgets.tooltip("Shape the Box tool draws: Box, Wedge ramp, Hex pillar, Octagonal column, Cylinder or Bevelled box")
	is_sub := (_ed.brush_op == .Subtract)
	if im.Checkbox("Boolean Cut Hole (-Subtract)", &is_sub) {
		_ed.brush_op = .Subtract if is_sub else .Add
	}
	widgets.tooltip("The drawn shape carves a hole into existing CSG instead of adding solid geometry")
	im.Checkbox("6-Face Brush Resize Grips on Select", &_ed.show_brush_face_grips)
	widgets.tooltip("Shows 6 Hammer/TrenchBroom-style face handles on the selected brush to push/pull individual faces while keeping the opposite face anchored!")
	im.Checkbox("Destructible Brush", &_ed.brush_destructible)
	widgets.tooltip("The new brush can be carved by the Mesh Stamp tool")
	im.Checkbox("Magnetic OSNAP (Vert / Mid / Center)", &_ed.osnap_enabled)
	widgets.tooltip("Magnetically snaps footprint corners to existing CSG vertices, edge midpoints, and face centers (Shift = 1:1 Square lock, Alt = Free)")
	im.SetNextItemWidth(_cad_ctrl_width(118.0))
	im.SliderFloat("Grid Snap Step", &_ed.snap_step, 0.05, 2.0, "%.2f m")
	widgets.tooltip("Grid step in meters for footprint dimensions and height (type WxD + Enter for exact size!)")
	im.SetNextItemWidth(_cad_ctrl_width(96.0))
	im.ColorEdit4("Brush Tint", &_ed.brush_color)
	widgets.tooltip("Color of newly drawn CSG brushes")
}


draw_extrude_tool_right_click_settings :: proc() {
	_ensure_init()
	im.TextColored({1.0, 0.85, 0.25, 1.0}, "Blender-Style Face Extrude / Intrude Settings:")

	axis_names := [5]cstring{
		"Face Normal (Key: N)",
		"World X Axis (Key: X)",
		"World Y Axis (Key: Y)",
		"World Z Axis (Key: Z)",
		"Free Cursor 3D (Key: G)",
	}
	ax_idx := clamp(int(_ed.extrude_axis_mode), 0, 4)
	im.SetNextItemWidth(_cad_ctrl_width(114.0))
	if im.BeginCombo("Extrude Axis", axis_names[ax_idx]) {
		for i in 0 ..< 5 {
			if im.Selectable(axis_names[i], ax_idx == i) {
				_ed.extrude_axis_mode = Extrude_Axis_Mode(i)
			}
		}
		im.EndCombo()
	}
	widgets.tooltip("Direction faces are extruded: face normal, world X / Y / Z or free cursor (hotkeys N / X / Y / Z / G)")

	beh_names := [2]cstring{
		"Extrude (+Out) / Intrude Pocket (-In)",
		"Move / Resize Existing Face Plane",
	}
	b_idx := clamp(int(_ed.extrude_csg_behavior), 0, 1)
	im.SetNextItemWidth(_cad_ctrl_width(114.0))
	if im.BeginCombo("CSG Mode (Tab)", beh_names[b_idx]) {
		for i in 0 ..< 2 {
			if im.Selectable(beh_names[i], b_idx == i) {
				_ed.extrude_csg_behavior = Extrude_CSG_Behavior(i)
			}
		}
		im.EndCombo()
	}
	widgets.tooltip("On CSG volumes: extrude a new segment / carve a pocket, or move the existing face plane (Tab switches)")

	im.SetNextItemWidth(_cad_ctrl_width(118.0))
	im.SliderFloat("Inset Margin", &_ed.extrude_inset_margin, 0.0, 0.75, "%.2f")
	widgets.tooltip("Inset of the new face ring when extruding a mesh face (0 = the whole face)")
	im.SetNextItemWidth(_cad_ctrl_width(118.0))
	im.SliderFloat("Snap Step (m)", &_ed.snap_step, 0.05, 2.0, "%.2f m")
	widgets.tooltip("Snap step for the extrude distance in meters")
	im.Checkbox("Edit Single Brush in Gizmo Mode", &_ed.gizmo_edits_brush)
	widgets.tooltip("W / E / R moves only the clicked CSG brush instead of the whole volume")
	im.TextDisabled("Drag outward = Extrude, Drag inward = Intrude!")
}

// Deterministic runtime Material GUID for Cut / Crater Fill Albedo & Texture overrides when no `.mat` file is selected.
@(private = "file")
_make_tool_cut_fill_mat_guid :: proc() -> engine.Asset_GUID {
	return engine.Asset_GUID([16]u8{
		0x43, 0x55, 0x54, 0x5F, 0x46, 0x49, 0x4C, 0x4C, // "CUT_FILL"
		0x5F, 0x4D, 0x41, 0x54, 0x5F, 0x30, 0x30, 0x31,
	})
}

// Updates the active Cut / Crater Fill Material (`guid_ptr^`) with `_ed.tool_cut_tex_guid`.
// Per-blast / per-slice Albedo color (`_ed.tool_cut_albedo`) is baked directly into vertex color `[4]u8`
// on each individual blast or clip plane so changing the tool's Fill Texture or Fill Albedo Color
// applies ONLY to future cuts/blasts and never overwrites previously carved craters or cuts!
@(private = "package")
sync_cut_fill_material_and_active_volume :: proc(guid_ptr: ^engine.Asset_GUID) {
	if guid_ptr == nil do return

	if _ed.tool_cut_albedo_enabled || !engine.asset_guid_is_empty(_ed.tool_cut_tex_guid) {
		if engine.asset_guid_is_empty(guid_ptr^) {
			guid_ptr^ = _make_tool_cut_fill_mat_guid()
		}
		tex_to_use := _ed.tool_cut_tex_guid
		shd_to_use := engine.Material_Shader.Lit
		if m_existing, mok := engine.material_load(guid_ptr^); mok {
			shd_to_use = m_existing.shader
			if engine.asset_guid_is_empty(tex_to_use) && guid_ptr^ != _make_tool_cut_fill_mat_guid() {
				tex_to_use = m_existing.texture
				_ed.tool_cut_tex_guid = tex_to_use
			}
		}
		// Keep the material's base color at `{1, 1, 1, 1}` so each blast/cut's per-vertex `[4]u8` albedo color
		// tints the texture independently per blast/slice!
		mat_data := engine.Material{
			shader  = shd_to_use,
			texture = tex_to_use,
			color   = {1.0, 1.0, 1.0, 1.0},
		}
		m_path, pok := engine.asset_db_get_path(auto_cast guid_ptr^)
		if guid_ptr^ == _make_tool_cut_fill_mat_guid() || (pok && strings.has_prefix(m_path, "assets/materials/Cut_")) {
			engine.material_preview(guid_ptr^, mat_data)
			if pok && strings.has_prefix(m_path, "assets/materials/Cut_") {
				_ = engine.material_save_to_file(m_path, mat_data)
			}
		}
	}

	if s := engine.sm_scene_get_active(); s != nil do s.dirty = true
}

// Resolves a `.mat` or texture asset path via shared `resolve_dropped_material_guid`,
// syncing `_ed.tool_cut_tex_guid` / `_ed.tool_cut_albedo` for cut-interior preview.
@(private = "file")
_resolve_or_create_material_from_asset_path :: proc(raw_path: string) -> (engine.Asset_GUID, bool) {
	mat_guid, tex_guid, ok := resolve_dropped_material_guid(raw_path)
	if !ok do return {}, false
	_ed.tool_cut_tex_guid = tex_guid
	if m_loaded, mok := engine.material_load(mat_guid); mok && m_loaded != nil {
		_ed.tool_cut_albedo = m_loaded.color
	}
	return mat_guid, true
}

// Reusable UI widget for selecting or drag-and-dropping an optional Cut / Crater Interior Material or Texture
// + Cut / Crater Fill Albedo Color (with a 1-click default fallback to the object's own texture!).
@(private = "package")
_draw_cut_material_override_picker :: proc(
	id_suffix:      string,
	guid_ptr:       ^engine.Asset_GUID,
	avail_w:        f32,
	fallback_label: cstring,
) -> (changed: bool) {
	if guid_ptr == nil do return false
	has_override := !engine.asset_guid_is_empty(guid_ptr^)

	cur_lbl: cstring = fallback_label
	if has_override {
		if m_path, pok := engine.asset_db_get_path(auto_cast guid_ptr^); pok && len(m_path) > 0 {
			cur_lbl = fmt.ctprintf("Override: %s", m_path)
		} else if !engine.asset_guid_is_empty(_ed.tool_cut_tex_guid) {
			if t_path, tok := engine.asset_db_get_path(auto_cast _ed.tool_cut_tex_guid); tok && len(t_path) > 0 {
				cur_lbl = fmt.ctprintf("Fill Tex: %s", t_path)
			} else {
				cur_lbl = "Fill: Procedural Studio Texture + Albedo"
			}
		} else {
			cur_lbl = fmt.ctprintf("Fill: Solid Albedo (%.2f, %.2f, %.2f)", _ed.tool_cut_albedo.r, _ed.tool_cut_albedo.g, _ed.tool_cut_albedo.b)
		}
	}

	im.TextColored({0.95, 0.82, 0.35, 1.0} if has_override else {0.45, 0.95, 0.65, 1.0}, "Cut / Crater Fill Texture & Albedo:")
	btn_w := (avail_w - 64.0) if has_override else avail_w
	im.SetNextItemWidth(btn_w)
	if im.BeginCombo(fmt.ctprintf("##cut_mat_combo_%s", id_suffix), cur_lbl) {
		if im.Selectable(fallback_label, !has_override) {
			guid_ptr^ = {}
			_ed.tool_cut_tex_guid       = {}
			_ed.tool_cut_albedo_enabled = false
			_ed.tool_cut_albedo         = {1, 1, 1, 1}
			sync_cut_fill_material_and_active_volume(guid_ptr)
			changed = true
		}
		if im.Selectable("[Solid Albedo Fill Only (No Texture)]", has_override && engine.asset_guid_is_empty(_ed.tool_cut_tex_guid)) {
			_ed.tool_cut_tex_guid       = {}
			_ed.tool_cut_albedo_enabled = true
			guid_ptr^                   = _make_tool_cut_fill_mat_guid()
			sync_cut_fill_material_and_active_volume(guid_ptr)
			changed = true
		}
		if im.Selectable("[Procedural Texture Studio Pattern]", false) {
			_ensure_proc_tex_preview()
			_ed.tool_cut_tex_guid       = _ed.proc_tex_preview_guid
			_ed.tool_cut_albedo_enabled = true
			guid_ptr^                   = _make_tool_cut_fill_mat_guid()
			sync_cut_fill_material_and_active_volume(guid_ptr)
			changed = true
		}
		for p, g in engine.asset_db.path_to_guid {
			p_lo := strings.to_lower(p, context.temp_allocator)
			if strings.has_suffix(p_lo, ".mat") {
				eg := engine.Asset_GUID(g)
				if im.Selectable(fmt.ctprintf("Mat: %s", p), guid_ptr^ == eg) {
					guid_ptr^ = eg
					if m_loaded, mok := engine.material_load(eg); mok {
						_ed.tool_cut_tex_guid = m_loaded.texture
						_ed.tool_cut_albedo   = m_loaded.color
					}
					sync_cut_fill_material_and_active_volume(guid_ptr)
					changed = true
				}
			}
		}
		picked_tex := ""
		for p, _ in engine.asset_db.path_to_guid {
			p_lo := strings.to_lower(p, context.temp_allocator)
			if strings.has_suffix(p_lo, ".png") || strings.has_suffix(p_lo, ".jpg") || strings.has_suffix(p_lo, ".jpeg") {
				if im.Selectable(fmt.ctprintf("Tex: %s", p), false) {
					picked_tex = strings.clone(p, context.temp_allocator)
					break
				}
			}
		}
		if picked_tex != "" {
			if mg, mok := _resolve_or_create_material_from_asset_path(picked_tex); mok {
				guid_ptr^ = mg
				sync_cut_fill_material_and_active_volume(guid_ptr)
				changed = true
			}
		}
		im.EndCombo()
	}
	widgets.tooltip("• Default Fallback (Empty): Filled slice cross-sections and Mesh Stamp craters automatically use the mesh's own outer texture.\n• Solid Albedo or Texture Override: Pick any .mat, .png/.jpg texture, Procedural Studio pattern, or Solid Albedo color to fill the cut/crater interior!")

	// Also allow dragging and dropping any `.mat` or `.png`/`.jpg` directly onto the combo box!
	if im.BeginDragDropTarget() {
		if payload := im.AcceptDragDropPayload("ASSET_PATH"); payload != nil && payload.Data != nil && payload.DataSize > 0 {
			raw_bytes := ([^]u8)(payload.Data)[:payload.DataSize]
			dropped_str := strings.trim_right_null(string(raw_bytes))
			if mg, mok := _resolve_or_create_material_from_asset_path(dropped_str); mok {
				guid_ptr^ = mg
				sync_cut_fill_material_and_active_volume(guid_ptr)
				changed = true
			}
		}
		im.EndDragDropTarget()
	}

	if has_override {
		im.SameLine(0, 4)
		if im.Button(fmt.ctprintf("Fallback##rst_%s", id_suffix), {60, 0}) {
			guid_ptr^ = {}
			_ed.tool_cut_tex_guid       = {}
			_ed.tool_cut_albedo_enabled = false
			_ed.tool_cut_albedo         = {1, 1, 1, 1}
			sync_cut_fill_material_and_active_volume(guid_ptr)
			changed = true
		}
		widgets.tooltip("Clear override and revert to Default Fallback (uses the mesh's own texture)")
	}

	// Cut / Crater Fill Albedo Color Picker (works both as a solid fill color OR as an albedo tint over the chosen Fill Texture!)
	im.SetNextItemWidth(avail_w - 95.0)
	if im.ColorEdit4(fmt.ctprintf("Fill Albedo##cut_alb_%s", id_suffix), &_ed.tool_cut_albedo) {
		_ed.tool_cut_albedo_enabled = true
		sync_cut_fill_material_and_active_volume(guid_ptr)
		changed = true
	}
	widgets.tooltip("Albedo RGBA color for Cut / Crater interior faces! Pick any color to tint the selected Cut Fill Texture (or to fill cuts/craters with a solid Albedo color even without a texture).")
	return changed
}

draw_mesh_stamp_tool_right_click_settings :: proc() {
	_ensure_init()
	im.Text("Mesh Stamp Settings:")
	mode_names := [3]cstring{"Normal Stamp (Carve)", "Impact Physics (Yield/Dent)", "Impact Bend (Metallic)"}
	m_idx := clamp(int(_ed.stamp_mode), 0, 2)
	im.SetNextItemWidth(_cad_ctrl_width(160.0))
	if im.BeginCombo("Mode (Tab)", mode_names[m_idx], {}) {
		for nm, mi in mode_names {
			if im.Selectable(nm, mi == m_idx) {
				_ed.stamp_mode = CAD_Stamp_Mode(mi)
			}
		}
		im.EndCombo()
	}
	shape_names := [4]cstring{"Sphere", "Box", "Cylinder", "Plane Slice"}
	s_idx := clamp(int(_ed.stamp_shape), 0, 3)
	im.SetNextItemWidth(_cad_ctrl_width(160.0))
	if im.BeginCombo("Shape (Shift+Tab)", shape_names[s_idx], {}) {
		for sn, si in shape_names {
			if im.Selectable(sn, si == s_idx) {
				_ed.stamp_shape = cad_csg.CSG_Stamp_Shape(si)
			}
		}
		im.EndCombo()
	}
	im.SetNextItemWidth(_cad_ctrl_width(122.0))
	old_r := max(_ed.blast_radius, f32(0.12))
	if im.SliderFloat("Radius ([ / ])", &_ed.blast_radius, 0.12, 8.0, "%.2f m") {
		ratio := _ed.blast_radius / old_r
		_ed.stamp_size = linalg.clamp(_ed.stamp_size * ratio, [3]f32{0.20, 0.20, 0.20}, [3]f32{16.0, 16.0, 16.0})
	}
	widgets.tooltip("Stamp radius / uniform scale in meters (also [ and ] in Scene3D)")
	if _ed.stamp_shape == .Box || _ed.stamp_shape == .Cylinder {
		im.SetNextItemWidth(_cad_ctrl_width(160.0))
		if im.DragFloat3("Size (W,H,D)", &_ed.stamp_size, 0.05, 0.20, 16.0, "%.2f") {
			_ed.blast_radius = clamp(max(_ed.stamp_size.x, max(_ed.stamp_size.y, _ed.stamp_size.z)) * 0.5, 0.12, 8.0)
		}
		im.SetNextItemWidth(_cad_ctrl_width(122.0))
		im.SliderFloat("Yaw (deg)", &_ed.stamp_yaw_deg, -180.0, 180.0, "%.0f deg")
	}
	q_i := i32(_ed.stamp_quality if _ed.stamp_quality > 0 else u8(128))
	im.SetNextItemWidth(_cad_ctrl_width(122.0))
	if im.SliderInt("Quality (1..255)", &q_i, 1, 255, "%d") {
		_ed.stamp_quality = u8(clamp(q_i, 1, 255))
	}
	widgets.tooltip("Continuous stamp voxel resolution: 1..63 chunky/blocky, 64..191 smooth, 192..255 crisp high detail")
	if _ed.stamp_mode != .Normal_Stamp {
		im.SetNextItemWidth(_cad_ctrl_width(122.0))
		im.SliderFloat("Impact Impulse", &_ed.blast_impulse, 1.0, 40.0, "%.1f")
		widgets.tooltip("Collision impulse used for material yield checks, metallic bending, and detached island velocity")
	}
	pick_w := max(im.GetContentRegionAvail().x, 240.0)
	_ = _draw_cut_material_override_picker("blast_tool", &_ed.tool_cut_material_guid, pick_w, "[Keep Mesh's Own Texture]")
	im.PushStyleColorImVec4(.Button, {0.72, 0.28, 0.20, 0.95})
	if im.Button("Reset Carved Stamps (Restore CSG)", {-1, 24}) {
		if vol_r, _ := _resolve_active_volume(false); vol_r != nil {
			cad_csg.csg_volume_reset_craters(vol_r)
		}
	}
	im.PopStyleColor(1)
	widgets.tooltip("Restores the CSGVolume to its clean, un-stamped CAD geometry")
}

draw_clip_plane_tool_right_click_settings :: proc() {
	_ensure_init()
	im.TextColored({0.35, 0.95, 1.0, 1.0}, "2-Point CSG Clip Plane Slicer:")
	clip_names := [3]cstring{
		"Split Both Halves (Two Hulls)",
		"Keep Back (-Normal Half)",
		"Keep Front (+Normal Half)",
	}
	cm_idx := clamp(int(_ed.clip_mode), 0, 2)
	im.SetNextItemWidth(_cad_ctrl_width(114.0))
	if im.BeginCombo("Clip Mode (Tab)", clip_names[cm_idx]) {
		for i in 0 ..< 3 {
			if im.Selectable(clip_names[i], cm_idx == i) {
				_ed.clip_mode = cad_csg.CSG_Clip_Mode(i)
			}
		}
		im.EndCombo()
	}
	widgets.tooltip("• Split Both Halves: Slices the CSG volume into two separate watertight convex pieces across the plane.\n• Keep Back / Keep Front: Shaves off one side of the cutting plane to bevel or trim the volume (Shortcut: Tab).")
	im.SetNextItemWidth(_cad_ctrl_width(118.0))
	im.SliderFloat("Split Seam Gap", &_ed.clip_split_gap, 0.0, 0.50, "%.2f m")
	widgets.tooltip("Optional gap width in meters between the two sliced halves")
	im.SetNextItemWidth(_cad_ctrl_width(118.0))
	im.SliderFloat("Grid Snap Step", &_ed.snap_step, 0.05, 2.0, "%.2f m")
	widgets.tooltip("Grid step in meters for snapping Clip Point A and Point B")
	pick_w := max(im.GetContentRegionAvail().x, 240.0)
	_ = _draw_cut_material_override_picker("clip_tool", &_ed.tool_cut_material_guid, pick_w, "[Default Cut: Keep Mesh's Own Texture]")
	if _ed.clip_has_pt_a {
		if im.SmallButton("Cancel Point A (RMB)") {
			_ed.clip_has_pt_a = false
		}
		widgets.tooltip("Cancel the currently placed Point A")
	}
	im.TextDisabled("Click Point A -> Click Point B in Scene3D to slice!")
}

draw_soft_deform_tool_right_click_settings :: proc() {
	_ensure_init()
	im.TextColored({0.95, 0.55, 1.0, 1.0}, "Soft Deformer Body Brush:")
	mode_names := [5]cstring{
		"Dent Inward (-Normal)",
		"Bulge Outward (+Normal)",
		"Shockwave Ripple (Wave)",
		"Twist Shear (Vortex)",
		"Bend Beam (Cantilever)",
	}
	dm_idx := clamp(int(_ed.deform_mode), 0, 4)
	im.SetNextItemWidth(_cad_ctrl_width(118.0))
	if im.BeginCombo("Deform Mode", mode_names[dm_idx]) {
		for i in 0 ..< 5 {
			if im.Selectable(mode_names[i], dm_idx == i) {
				_ed.deform_mode = cad_csg.CSG_Soft_Deform_Mode(i)
			}
		}
		im.EndCombo()
	}
	widgets.tooltip("Deformation field mode: Dent Inward, Bulge Outward, Shockwave Ripple, Twist Shear, or Bend Beam (Tab cycles)")
	im.SetNextItemWidth(_cad_ctrl_width(118.0))
	im.SliderFloat("Radius (m)", &_ed.deform_radius, 0.30, 8.0, "%.2f m")
	im.SetNextItemWidth(_cad_ctrl_width(118.0))
	im.SliderFloat("Amplitude (m)", &_ed.deform_amplitude, 0.05, 2.50, "%.2f m")
	im.Checkbox("Show 3D Offset Vectors (p0 -> p')", &_ed.show_deform_vectors)
	widgets.tooltip("Draws 3D displacement vector arrows from undeformed collision vertices (p0) to deformed visual vertices (p')!")

	if vol, _ := _resolve_active_volume(false); vol != nil {
		if _vol_rflag_checkbox("Render Strain Heatmap on Mesh", vol, .Deform_Debug_Heatmap) {
			cad_csg.csg_volume_repack_gpu_mesh(vol)
		}
		widgets.tooltip("Colors deformed vertices with an unlit strain heatmap (Blue = 0 -> Cyan -> Green -> Yellow -> Red = Max Strain)!")
		if len(vol.soft_deform_stamps) > 0 {
			im.PushStyleColorImVec4(.Button, {0.72, 0.28, 0.20, 0.95})
			if im.Button(fmt.ctprintf("Clear %d Soft Deform Stamp(s)", len(vol.soft_deform_stamps)), {-1, 23}) {
				cad_csg.csg_volume_reset_soft_deform(vol)
			}
			im.PopStyleColor(1)
		}
	}
}

// ============================================================================
// DRAWER 5 (CSG) / DRAWER 6 (MESH):
// PHYSICAL MATERIAL DATATABLE, GODOT-STYLE PROCEDURAL TEXTURE STUDIO & SOFT DEFORMER MATH
// ============================================================================

@(private = "file")
_build_current_proc_tex_params :: proc(sz_override: i32 = 0) -> cad_csg.CSG_Proc_Texture_Params {
	sz := sz_override if sz_override > 0 else clamp(_ed.proc_tex_size, 32, 512)
	params := cad_csg.csg_default_proc_texture_params(_ed.proc_tex_pattern)
	params.width           = sz
	params.height          = sz
	params.primary_color   = _ed.proc_tex_color_a
	params.secondary_color = _ed.proc_tex_color_b
	params.scale           = max(_ed.proc_tex_scale, 0.5)
	params.roughness_frost = clamp(_ed.proc_tex_contrast * 0.35, 0.0, 1.0)
	return params
}

@(private = "file")
_ensure_proc_tex_preview :: proc() {
	if engine.asset_guid_is_empty(_ed.proc_tex_preview_guid) {
		_ed.proc_tex_preview_guid = engine.Asset_GUID([16]u8{
			0x50, 0x52, 0x4F, 0x43, 0x5F, 0x54, 0x45, 0x58,
			0x5F, 0x50, 0x52, 0x56, 0x00, 0x00, 0x00, 0x01,
		})
		_ed.proc_tex_dirty = true
	}
	_, cached := engine.texture_load(_ed.proc_tex_preview_guid)
	if _ed.proc_tex_dirty || !cached {
		_ed.proc_tex_dirty = false
		params := _build_current_proc_tex_params()
		pixels := cad_csg.csg_generate_procedural_texture_rgba(params, context.temp_allocator)
		engine.texture_upsert_procedural(_ed.proc_tex_preview_guid, pixels, params.width, params.height)
	}
}

@(private = "package")
_draw_csg_drawer_materials_and_deform :: proc(avail_w, half_w, third_w: f32) {
	im.TextColored({0.95, 0.58, 1.0, 1.0}, "Material DataTable, Texture Studio & Soft Deformer")

	im.PushStyleColorImVec4(.Button, {0.58, 0.24, 0.72, 0.98})
	if im.Button(fmt.ctprintf("%s Open Material Editor & Node Graph", icons.ICON_MD_PALETTE), {avail_w, 26}) {
		wnd.open("material_editor")
	}
	im.PopStyleColor(1)
	widgets.tooltip("Opens the Material Editor (Material Inspector, Visual Node Graph & Physical CSG Material Studio)!")

	vol, _ := _resolve_active_volume(false)

	// ------------------------------------------------------------------------
	// 1. PHYSICAL & DESTRUCTIBLE MATERIAL PROPERTIES DATATABLE
	// ------------------------------------------------------------------------
	im.SeparatorText("1. Physical Material Properties DataTable")
	cad_csg.csg_init_material_datatable()
	preset_names: [10]cstring
	for pi in 0 ..< 10 {
		pr := cad_csg.csg_material_datatable[cad_csg.CSG_Material_Preset(pi)]
		preset_names[pi] = fmt.ctprintf("%s (%.1f N*s)", pr.name, pr.yield_blast_force)
	}
	cur_preset: cad_csg.CSG_Material_Preset = vol.material_preset if vol != nil else _ed.prefab_material
	p_idx := clamp(i32(cur_preset), 0, 9)
	ctrl_w := avail_w * 0.56
	im.SetNextItemWidth(ctrl_w)
	if im.ComboChar("Material", &p_idx, raw_data(preset_names[:]), 10) {
		cur_preset = cad_csg.CSG_Material_Preset(p_idx)
		_ed.prefab_material = cur_preset
		if vol != nil {
			vol.material_preset = cur_preset
			// Enable soft deformer automatically on deformable presets
			row_sel := cad_csg.csg_get_material_properties(cur_preset)
			if row_sel.deform_enabled {
				vol.flags += {.Soft_Deform}
			}
			// Tint brush colors to match material preset
			col_f := [4]f32{
				f32(row_sel.base_color[0]) / 255.0,
				f32(row_sel.base_color[1]) / 255.0,
				f32(row_sel.base_color[2]) / 255.0,
				1.0,
			}
			_ed.brush_color = col_f
			for &b in vol.brushes {
				if b.op == .Add do b.color = row_sel.base_color
			}
			cad_csg.csg_volume_rebuild(vol)
		}
	}
	widgets.tooltip("Selects the Physical & Destructible Material Preset for this CSGVolume (governs blast yield force, crater scale, glass shatter resistance, and soft deformation!)")

	row := &cad_csg.csg_material_datatable[cur_preset]
	im.SetNextItemWidth(ctrl_w)
	im.SliderFloat("Yield Force", &row.yield_blast_force, 0.5, 65.0, "%.1f N*s")
	widgets.tooltip("Minimum blast impulse (N*s) required to fracture/carve this material! Blasts below this threshold dent deformable materials instead of carving holes.")
	im.SetNextItemWidth(ctrl_w)
	im.SliderFloat("Crater Scale", &row.crater_radius_scale, 0.0, 2.0, "%.2fx")
	im.SetNextItemWidth(ctrl_w)
	im.SliderFloat("Stiffness", &row.deform_stiffness, 1.0, 100.0, "%.1f")
	widgets.tooltip("Lower stiffness = deeper elastic/plastic dents on impact (Soft Rubber = 12, Soft Metal = 18, Steel = 28)")

	// ------------------------------------------------------------------------
	// 2. SOFT DEFORMER BRUSH (WORKS ON MESH, CSG VOLUME & FAKER CSG + COLLISION!)
	// ------------------------------------------------------------------------
	im.SeparatorText("2. Soft Deformer & Bend Brush")
	sd_act := _ed.tool_active && _ed.sub_tool == .Soft_Deform_Brush
	if widgets.toggle_button("Soft Deformer Brush (Key: 6)", sd_act, {avail_w, 0}, {0.78, 0.28, 0.86, 0.98}) {
		toggle_cad_tool(.Soft_Deform_Brush)
	}
	widgets.tooltip("Click any [POLY MESH], [CSG VOLUME], or [FAKER CSG] surface in Scene3D to dent, bulge, ripple, twist, or bend geometry AND update physics colliders! (Right-click rotates camera normally)")

	mode_names_sd := [5]cstring{
		"Dent Inward (-Normal)",
		"Bulge Outward (+Normal)",
		"Shockwave Ripple (Wave)",
		"Twist Shear (Vortex)",
		"Bend Beam (Cantilever)",
	}
	dm_idx_sd := clamp(i32(_ed.deform_mode), 0, 4)
	im.SetNextItemWidth(ctrl_w)
	if im.ComboChar("Deform Mode", &dm_idx_sd, raw_data(mode_names_sd[:]), 5) {
		_ed.deform_mode = cad_csg.CSG_Soft_Deform_Mode(dm_idx_sd)
	}
	im.SetNextItemWidth(ctrl_w)
	im.SliderFloat("Brush Radius", &_ed.deform_radius, 0.25, 8.0, "%.2f m")
	im.SetNextItemWidth(ctrl_w)
	im.SliderFloat("Brush Depth", &_ed.deform_amplitude, 0.05, 2.50, "%.2f m")

	if vol != nil {
		tw_vol := engine.transform_world(vol.owner)
		if im.Button("+ Test Dent Stamp", {half_w, 23}) {
			csg_history_ensure_baseline(vol)
			vol.flags += {.Soft_Deform}
			lo, hi, _ := cad_csg.csg_volume_local_aabb(vol)
			mid := (lo + hi) * 0.5
			wp := tw_vol.position + [3]f32{mid.x, mid.y, hi.z}
			_ = cad_csg.csg_apply_soft_deform_impulse(wp, {0, 0, 1}, _ed.deform_radius, _ed.deform_amplitude, .Dent_Inward, vol)
			csg_history_commit(vol)
		}
		widgets.tooltip("Stamps an inward dent on the front of the volume and updates its physics collider!")
		im.SameLine(0, 4)
		if im.Button("+ Test Wave Ripple", {half_w, 23}) {
			csg_history_ensure_baseline(vol)
			vol.flags += {.Soft_Deform}
			lo, hi, _ := cad_csg.csg_volume_local_aabb(vol)
			mid := (lo + hi) * 0.5
			wp := tw_vol.position + [3]f32{mid.x, mid.y, hi.z}
			_ = cad_csg.csg_apply_soft_deform_impulse(wp, {0, 0, 1}, _ed.deform_radius * 1.4, _ed.deform_amplitude, .Shockwave_Ripple, vol)
			csg_history_commit(vol)
		}
		widgets.tooltip("Stamps an oscillating damped sinusoidal shockwave ripple across the mesh coordinates!")

		im.Checkbox("3D Vectors (p0 -> p') & Cage", &_ed.show_deform_vectors)
		if _vol_rflag_checkbox("Strain Heatmap Shader Mode", vol, .Deform_Debug_Heatmap) {
			cad_csg.csg_volume_repack_gpu_mesh(vol)
		}
		if len(vol.soft_deform_stamps) > 0 {
			if im.Button(fmt.ctprintf("Clear Soft Deform Stamps (%d)", len(vol.soft_deform_stamps)), {avail_w, 22}) {
				cad_csg.csg_volume_reset_soft_deform(vol)
			}
		}
	} else if len(_mesh_ed.verts) > 0 && _mesh_ed.target_owner != {} {
		if im.Button("+ Test Dent on Selected Poly Mesh", {avail_w, 23}) {
			if _, hi_w, c_w, ok_b := _mesh_geometry_world_bounds(); ok_b {
				_ = apply_soft_deform_to_editable_poly_mesh({c_w.x, hi_w.y, c_w.z}, {0, 1, 0}, _ed.deform_radius, _ed.deform_amplitude, _ed.deform_mode)
			}
		}
		widgets.tooltip("Applies a Soft Deformer dent directly to the selected [POLY MESH] (use Ctrl+Z to undo!)")
	}
}
