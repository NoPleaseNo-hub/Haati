package cad_csg_editor

// CAD/CSG Scene3D overlay, bottom HUD, dedicated dockable `CAD & CSG Blockout` panel, and Play/Shutdown hooks.

import "base:runtime"
import "core:fmt"
import "core:math"
import "core:math/linalg"
import im "haati:external/odin-imgui"
import engine "haati:engine"
import "haati:editor/handles"
import "haati:editor/icons"
import thm "haati:editor/theme"
import "haati:editor/widgets"
import wnd "haati:editor/window"
import cad_csg "haati:packages/cad_csg"
import hooks "haati:editor/plugin_hooks"

@(scene_overlay={id="cad_csg_mode", order=-90})
cad_csg_scene_overlay :: proc(vertical: bool) {
	_ = vertical
	_sync_viewport_mode()

	// Always tick and draw Red Faction blast shockwaves & dust clouds in Scene3D!
	cad_csg.csg_tick_and_draw_blast_fx(1.0 / 60.0)

	// Check if a CSGVolume is currently selected in standard Scene3D mode
	sel_vol: ^cad_csg.CSGVolume = nil
	sel_h: engine.Transform_Handle = {}
	if w := engine.ctx_world(); w != nil {
		sel := engine.inspector_active_selection()
		if sel != {} && engine.pool_valid(&w.transforms, engine.Handle(sel)) {
			sel_h = sel
			_, sel_vol = engine.transform_get_comp(sel, cad_csg.CSGVolume)
		}
	}

	if !_ed.tool_active && hooks.rig_get_viewport_mode() != .CAD_Blockout {
		wrap_short := [7]cstring{
			"0:ExactCSG",
			"1:GeoHull",
			"2:MultiSec",
			"3:Statue",
			"4:Analytic",
			"5:Compound",
			"6:.fmesh",
		}
		wrap_full := [7]cstring{
			"0: Exact CSG Face Decompose (Low-Poly CAD)",
			"1: Geodesic Single Hull (14..128 Smooth Planes)",
			"2: Multi-Section Geodesic Hulls (2..16 Slices)",
			"3: Anatomy Sliced Statue (Rig / Limbs)",
			"4: Analytic SDF Primitive (Exact Sphere/Capsule/Cyl/Box)",
			"5: Multi-Primitive SDF Compound (Spheres + Capsules + Boxes)",
			"6: .fmesh Cached Mesh-SDF + Sparse 64^3 Cuts",
		}

		// Plain MeshFilter / Skeletal Rig selected in Scene3D -> show instant SDF/CSG Wrapper bar + Options popup!
		if sel_vol == nil {
			if sel_h == {} || !can_wrap_any_selected_mesh(sel_h) do return
			wm_i := clamp(int(_ed.mesh_wrap_mode), 0, 6)
			im.SetNextItemWidth(104)
			if im.BeginCombo("##plain_mesh_wrap_mode", wrap_short[wm_i]) {
				for i in 0 ..< 7 {
					if im.Selectable(wrap_full[i], wm_i == i) {
						_ed.mesh_wrap_mode = cad_csg.CSG_Mesh_Wrap_Mode(i)
					}
				}
				im.EndCombo()
			}
			widgets.tooltip("Choose SDF / CSG Wrap Strategy (Analytic Sphere/Capsule/Box, Multi-Primitive SDF Compound, Geodesic Hulls, or .fmesh Brickmap).")
			im.SameLine(0, 4)

			if widgets.small_button_colored("Wrap Mesh", {0.14, 0.68, 0.42, 0.98}) {
				_ed.show_sdf_colliders = true
				_ = convert_editable_mesh_to_csg(make_dynamic_physics = _mesh_ed.fmesh_make_dynamic, append_to_active_volume = false)
				return
			}
			widgets.tooltip("Wrap the selected 3D mesh using the selected SDF / CSG strategy.")
			im.SameLine(0, 4)

			if widgets.small_button_colored("Wrap Options...", {0.20, 0.54, 0.80, 0.95}) {
				im.OpenPopup("##scene3d_wrap_opts_plain")
			}
			widgets.tooltip("Open full SDF / CSG Wrapper Options (Primitive Shape, Max Prims, Sphere Bias, Geodesic Planes, Fit Margin, Dynamic Physics).")
			if im.BeginPopup("##scene3d_wrap_opts_plain") {
				pop_w := thm.px(310.0)
				im.SeparatorText("SDF / CSG Wrapper Options")
				_draw_csg_wrap_mode_selector(pop_w)
				im.Checkbox("Dynamic Physics (Falls / Collides)", &_mesh_ed.fmesh_make_dynamic)
				if widgets.button_colored("Apply Wrap to Selected Mesh", {0.14, 0.68, 0.42, 0.98}, {pop_w, thm.px(26)}) {
					_ed.show_sdf_colliders = true
					_ = convert_editable_mesh_to_csg(make_dynamic_physics = _mesh_ed.fmesh_make_dynamic, append_to_active_volume = false)
					im.CloseCurrentPopup()
				}
				im.EndPopup()
			}
			return
		}

		// Direct 6-Face Live Parametric Resize Grips toggle
		if widgets.small_toggle_button("6-Face Grips", _ed.show_brush_face_grips, {0.16, 0.58, 0.52, 0.95}) {
			_ed.show_brush_face_grips = !_ed.show_brush_face_grips
		}
		widgets.ui_tool_script_loc(#location(_draw_and_handle_selected_brush_6face_grips), "Direct 6-Face Parametric CSG Resize Grips")
		widgets.tooltip("Show interactive push/pull dots on all 6 faces of the selected CSG brush (dragging one face keeps the opposite face anchored!).")
		im.SameLine(0, 4)

		if len(sel_vol.brushes) > 1 && _ed.selected_brush_idx >= 0 && _ed.selected_brush_idx < len(sel_vol.brushes) {
			sb := sel_vol.brushes[_ed.selected_brush_idx]
			gz_lbl: cstring = fmt.ctprintf("Gizmo: Brush [%s]", sb.name) if _ed.gizmo_edits_brush else "Gizmo: Whole Volume"
			if widgets.small_toggle_button(gz_lbl, _ed.gizmo_edits_brush, {0.20, 0.56, 0.78, 0.95}) {
				_ed.gizmo_edits_brush = !_ed.gizmo_edits_brush
				_ed.brush_gizmo_dragging = false
			}
			widgets.ui_tool_script_loc(#location(_draw_and_handle_selected_brush_gizmo), "CSG Per-Brush 3D Transform Gizmo")
			widgets.tooltip("Toggle whether W / E / R moves/rotates/scales ONLY the clicked CSG Brush vs. the entire CSGVolume!")
			im.SameLine(0, 4)

			if widgets.small_button_colored("Detach -> RB", {0.82, 0.44, 0.14, 0.95}) {
				if new_h := csg_detach_brush_to_volume(sel_vol, _ed.selected_brush_idx, true); new_h != {} {
					_ed.selected_brush_idx = 0
					engine.inspector_request_select(new_h)
				}
			}
			widgets.ui_tool_script_loc(#location(csg_detach_brush_to_volume), "Detach CSG Brush to Dynamic Physics Volume")
			widgets.tooltip("Pops this selected CSG Brush out into its own standalone Dynamic Rigidbody CSGVolume GameObject with 3D physics!")
			im.SameLine(0, 4)
		}

		// Quick Dynamic Physics toggle on single-brush or detached CSG objects
		if widgets.small_toggle_button("Dynamic RB" if (.Dynamic_Rigidbody in sel_vol.flags) else "Static Env", (.Dynamic_Rigidbody in sel_vol.flags), {0.18, 0.64, 0.36, 0.95}) {
			cad_csg.csg_set_flag(sel_vol, .Dynamic_Rigidbody, (.Dynamic_Rigidbody not_in sel_vol.flags))
			sel_vol.runtime_flags += {.GPU_Dirty}
			cad_csg.csg_volume_sync_colliders_only(sel_vol)
		}
		widgets.ui_tool_script_loc(#location(cad_csg.csg_volume_sync_colliders_only), "CSG Volume Physics Collider / Rigidbody Sync")
		widgets.tooltip("Toggle Dynamic Rigidbody physics on this CSGVolume.")
		im.SameLine(0, 4)

		// Voxel-like CSG Chunk Grid visualizer toggle
		if widgets.small_toggle_button(fmt.ctprintf("Chunks (%d)", len(sel_vol.chunks)), _ed.show_chunk_grid, {0.24, 0.58, 0.68, 0.95}) {
			_ed.show_chunk_grid = !_ed.show_chunk_grid
		}
		widgets.ui_tool_script_loc(#location(_draw_csg_chunk_grid), "CSG Spatial Chunk Grid Visualizer")
		widgets.tooltip("Show/Hide the 8m x 8m x 8m Voxel-like CSG Spatial Chunks and per-chunk hull/triangle telemetry in Scene3D.")
		im.SameLine(0, 4)

		if widgets.small_toggle_button("SDF Collider", _ed.show_sdf_colliders, {0.16, 0.72, 0.45, 0.96}) {
			_ed.show_sdf_colliders = !_ed.show_sdf_colliders
		}
		widgets.ui_tool_script_loc(#location(_draw_volume_sdf_collider_gizmo), "Live SDF Collider Wireframe Overlay")
		widgets.tooltip("Draws the live SDF physics collider shape (.fmesh brickmap + cut grid + slice planes, CSG convex hulls, or 64^3 voxel grid) in Scene3D.")
		im.SameLine(0, 4)

		// 1-click `.fmesh` toggle/upgrade shortcut right in the viewport top strip
		if (sel_vol.kind == .Faker_Mesh) || can_revert_or_rewrap_csg_mesh(sel_h) || !engine.asset_guid_is_empty(cad_csg.csg_faker_mesh_guid(sel_vol)) {
			if widgets.small_toggle_button(".fmesh [ON]" if (sel_vol.kind == .Faker_Mesh) else "Make .fmesh", (sel_vol.kind == .Faker_Mesh), {0.14, 0.66, 0.42, 0.96}) {
				if (sel_vol.kind == .Faker_Mesh) {
					if sel_vol.kind == .Faker_Mesh do sel_vol.kind = .Brush_Volume
					sel_vol.flags -= {.Faker_Hide_Outer_Shell}
					_ed.faker_edit_inner_instance_gizmo = false
					cad_csg.csg_volume_rebuild(sel_vol)
					cad_csg.csg_volume_sync_colliders_only(sel_vol)
				} else {
					_ = convert_selected_mesh_to_instant_fmesh(make_dynamic_physics = (.Dynamic_Rigidbody in sel_vol.flags))
				}
			}
			widgets.tooltip("1-click toggle for .fmesh (Mesh SDF − Sparse 64^3 Cut Collider)")
			im.SameLine(0, 4)
		}

		if can_revert_or_rewrap_csg_mesh(sel_h) {
			wm_i := clamp(int(_ed.mesh_wrap_mode), 0, 6)
			im.SetNextItemWidth(104)
			if im.BeginCombo("##top_wrap_mode", wrap_short[wm_i]) {
				for i in 0 ..< 7 {
					if im.Selectable(wrap_full[i], wm_i == i) {
						_ed.mesh_wrap_mode = cad_csg.CSG_Mesh_Wrap_Mode(i)
						_ed.show_sdf_colliders = true
						_ = convert_editable_mesh_to_csg(make_dynamic_physics = (.Dynamic_Rigidbody in sel_vol.flags), append_to_active_volume = false)
					}
				}
				im.EndCombo()
			}
			widgets.tooltip("Switch SDF / CSG Wrap Method (0..6) and immediately re-wrap the source mesh in-place!")
			im.SameLine(0, 4)

			if widgets.small_button_colored("Wrap Options...", {0.20, 0.54, 0.80, 0.95}) {
				_ed.show_sdf_colliders = true
				im.OpenPopup("##scene3d_wrap_opts_vol")
			}
			widgets.tooltip("Open live SDF / CSG Wrapper Tuner (adjust Sphere/Capsule/Box fit, Max Compound Prims, Sphere Bias, Geodesic Planes, and Fit Margin live!).")
			if im.BeginPopup("##scene3d_wrap_opts_vol") {
				pop_w := thm.px(310.0)
				btn_w := (pop_w - thm.px(6.0)) * 0.5
				im.SeparatorText("Live SDF / CSG Wrapper Tuner")
				_draw_csg_wrap_mode_selector(pop_w)
				if widgets.button_colored("Re-Wrap Now", {0.18, 0.56, 0.82, 0.98}, {btn_w, thm.px(25)}) {
					_ed.show_sdf_colliders = true
					_ = convert_editable_mesh_to_csg(make_dynamic_physics = (.Dynamic_Rigidbody in sel_vol.flags), append_to_active_volume = false)
				}
				im.SameLine(0, thm.px(6.0))
				if widgets.button_colored("Undo -> Mesh", {0.82, 0.36, 0.16, 0.96}, {btn_w, thm.px(25)}) {
					_ = revert_csg_to_original_mesh(sel_h)
					im.CloseCurrentPopup()
				}
				im.EndPopup()
			}
			im.SameLine(0, 4)

			if widgets.small_button_colored("Undo -> Mesh", {0.82, 0.36, 0.16, 0.95}) {
				_ = revert_csg_to_original_mesh(sel_h)
				return
			}
			widgets.tooltip("Undoes the Mesh -> CSG conversion and restores the original MeshFilter + MeshRenderer!")
			im.SameLine(0, 4)
		}

		if im.SmallButton("CSG Panel") {
			wnd.open("cad_csg_panel")
		}
		widgets.ui_tool_script_loc(#location(_draw_cad_csg_panel_contents), "CAD & CSG Blockout Panel")
		widgets.tooltip("Open the CAD & CSG Blockout Panel")
		return
	}

	// ========================================================================
	// VIEWPORT-FIRST MINIMALIST CAD CONTEXT BAR (Consolidated Single Strip!)
	// ========================================================================
	is_mesh_tab := (active_workspace_tab() == .Mesh_Editor)
	mode_lbl := fmt.ctprintf("%s Mesh" if is_mesh_tab else "%s CSG", icons.ICON_MD_MODELING if is_mesh_tab else icons.ICON_MD_VIEW_IN_AR)
	mode_col := im.Vec4{0.80, 0.46, 0.16, 0.95} if is_mesh_tab else im.Vec4{0.16, 0.50, 0.76, 0.95}
	if widgets.small_button_colored(mode_lbl, mode_col) {
		set_workspace_tab(.CSG_Editor if is_mesh_tab else .Mesh_Editor)
	}
	widgets.ui_tool_script_loc(#location(set_workspace_tab), "Switch CSG Editor vs Mesh Editor Mode")
	widgets.tooltip("Toggle between CSG Blockout Mode and Polygon Mesh Modeling Mode.")
	im.SameLine(0, 4)

	im.TextColored({0.5, 0.5, 0.5, 0.55}, "|")
	im.SameLine(0, 4)

	// Consolidated CAD Sub-Tool Strip (`1..6`) — ONE authoritative location, zero duplicate bars!
	sub_btns := [6]struct {
		tool: CAD_Sub_Tool,
		lbl:  cstring,
		tip:  cstring,
	}{
		{.Spline_Poly_Sketch, icons.ICON_MD_LINE_CURVE + " 1##cad_st1",   "1: 2D Polyline / Catmull-Rom Spline Sketch -> Extrude (Right-click for settings)"},
		{.Box_Primitive,      icons.ICON_MD_DEPLOYED_CODE + " 2##cad_st2","2: 3D Box / Primitive Builder (Right-click for shape & boolean settings)"},
		{.Face_Push_Pull,     icons.ICON_MD_OPEN_IN_FULL + " 3##cad_st3", "3: Face Extrude / Intrude (Works on both CSG Brushes & Polygon Meshes! Right-click for settings)"},
		{.Mesh_Stamp,         icons.ICON_MD_DESTRUCTION + " 4##cad_st4",  "4: Mesh Stamp Carver / Impact & Bend Tool (Right-click for mode, shape, quality & fill material)"},
		{.Clip_Brush_Plane,   icons.ICON_MD_CUT + " 5##cad_st5",          "5: 2-Point CSG Clip Plane Slicer (Tab cycles Split Both / Keep Back / Keep Front)"},
		{.Soft_Deform_Brush,  icons.ICON_MD_WAVES + " 6##cad_st6",        "6: Soft Deform & Bend Brush (Tab cycles Dent / Bulge / Ripple / Twist / Bend; Right-click for settings)"},
	}
	for sb_item in sub_btns {
		is_act := _ed.tool_active && _ed.sub_tool == sb_item.tool && (!is_mesh_tab || sb_item.tool == .Clip_Brush_Plane || sb_item.tool == .Soft_Deform_Brush)
		#partial switch sb_item.tool {
		case .Spline_Poly_Sketch: widgets.ui_tool_script_loc(tool_impl_location(.Spline_Poly_Sketch), "CAD 2D Spline Sketcher", draw_spline_tool_right_click_settings)
		case .Box_Primitive:      widgets.ui_tool_script_loc(tool_impl_location(.Box_Primitive), "CAD 3D Box / Primitive Builder", draw_box_tool_right_click_settings)
		case .Face_Push_Pull:     widgets.ui_tool_script_loc(tool_impl_location(.Face_Push_Pull), "CAD Face Extrude / Intrude", draw_extrude_tool_right_click_settings)
		case .Mesh_Stamp:         widgets.ui_tool_script_loc(tool_impl_location(.Mesh_Stamp), "Mesh Stamp Carver & Impact", draw_mesh_stamp_tool_right_click_settings)
		case .Clip_Brush_Plane:   widgets.ui_tool_script_loc(tool_impl_location(.Clip_Brush_Plane), "2-Point Clip Plane Slicer", draw_clip_plane_tool_right_click_settings)
		case .Soft_Deform_Brush:  widgets.ui_tool_script_loc(tool_impl_location(.Soft_Deform_Brush), "Soft Deform & Bend Brush", draw_soft_deform_tool_right_click_settings)
		}
		if widgets.small_toggle_button(sb_item.lbl, is_act, {0.20, 0.62, 0.88, 0.98}) {
			toggle_cad_tool(sb_item.tool)
		}
		widgets.tooltip(sb_item.tip)
		im.SameLine(0, 2)
	}

	im.SameLine(0, 4)
	im.TextColored({0.5, 0.5, 0.5, 0.55}, "|")
	im.SameLine(0, 4)

	// Boolean Operation Toggle (+Add Solid vs -Cut Hole)
	is_add := (_ed.brush_op == .Add)
	op_col := im.Vec4{0.16, 0.62, 0.34, 0.92} if is_add else im.Vec4{0.82, 0.22, 0.20, 0.95}
	op_lbl: cstring = "+Add (X)" if is_add else "-Cut (X)"
	if widgets.small_button_colored(op_lbl, op_col) {
		_ed.brush_op = .Subtract if is_add else .Add
		if _ed.draft_stage == .Extruding_Height {
			_ed.extrude_height = -abs(_ed.extrude_height) if _ed.brush_op == .Subtract else abs(_ed.extrude_height)
		}
	}
	widgets.ui_tool_script_loc(#location(cad_csg.convex_list_subtract), "CSG Half-Space Boolean Union / Subtract", draw_box_tool_right_click_settings)
	widgets.tooltip("Toggle CSG Boolean Operation (Shortcut: X): +Add Solid vs -Cut Hole.")
	im.SameLine(0, 4)

	// Context-specific compact controls for active sub-tool
	if _ed.tool_active && _ed.sub_tool == .Spline_Poly_Sketch {
		crv_col := im.Vec4{0.82, 0.58, 0.14, 0.95} if _ed.sketch_next_smooth else im.Vec4{0.24, 0.46, 0.68, 0.92}
		if widgets.small_button_colored("Smooth (C)" if _ed.sketch_next_smooth else "Corner (C)", crv_col) {
			_ed.sketch_next_smooth = !_ed.sketch_next_smooth
		}
		widgets.ui_tool_script_loc(#location(cad_csg.csg_eval_profile_2d), "Catmull-Rom Spline vs Sharp CAD Corner", draw_spline_tool_right_click_settings)
		widgets.tooltip("Toggle Sharp CAD Corner vs Smooth Catmull-Rom Curve (C, or Right-click a vertex).")
		im.SameLine(0, 3)

		if widgets.small_toggle_button("Wall Strip", _ed.spline_wall_strip, {0.18, 0.64, 0.52, 0.96}) {
			_ed.spline_wall_strip = !_ed.spline_wall_strip
		}
		widgets.tooltip("Wall-Strip Mode: Draw an open polyline (2+ points) and press Enter to thicken & extrude it into a corridor wall!")
		im.SameLine(0, 3)

		if _ed.spline_wall_strip {
			im.SetNextItemWidth(66)
			im.DragFloat("##wall_t_top", &_ed.spline_wall_thickness, 0.02, 0.08, 4.0, "T:%.2fm")
			widgets.tooltip("Corridor wall thickness in meters when Wall-Strip Mode is active.")
			im.SameLine(0, 3)
		}

		min_extrude_pts := 2 if _ed.spline_wall_strip else 3
		if len(_ed.sketch_points) >= min_extrude_pts && _ed.draft_stage == .Drawing_Footprint {
			if widgets.small_button_colored("Edit Spline (Enter)", {0.20, 0.56, 0.78, 0.95}) {
				_ed.draft_stage = .Editing_Profile_2D
				if _ed.sketch_selected_pt < 0 && len(_ed.sketch_points) > 0 {
					_ed.sketch_selected_pt = 0
				}
			}
			widgets.tooltip("Finish placing points and enter 2D Spline Edit mode (curve corners, Bezier handles, insert/move points).")
			im.SameLine(0, 3)
		}
		if len(_ed.sketch_points) >= min_extrude_pts && _ed.draft_stage == .Editing_Profile_2D {
			if _ed.sketch_selected_pt >= 0 && _ed.sketch_selected_pt < len(_ed.sketch_points) {
				sel_pt := &_ed.sketch_points[_ed.sketch_selected_pt]
				is_c := sel_pt.smooth || sel_pt.has_bezier
				if widgets.small_toggle_button("Pt:Bezier" if is_c else "Pt:Sharp", is_c) {
					_sketch_push_undo()
					_toggle_sketch_point_curve_mode(_ed.sketch_selected_pt)
				}
				widgets.tooltip("Toggle selected spline control point between Sharp Corner and Editable Bezier Curve (C or Right-Click point).")
				im.SameLine(0, 3)
			}
			if widgets.small_button_colored("Extrude 3D (Enter)", {0.20, 0.68, 0.38, 0.95}) {
				_begin_spline_extrude_stage(handles.frame().ray)
			}
			widgets.tooltip("Extrude this edited 2D spline profile into 3D geometry (Enter / Space).")
			im.SameLine(0, 3)
		}
		if len(_ed.sketch_points) >= min_extrude_pts && _ed.draft_stage == .Extruding_Height {
			if widgets.small_button_colored("Commit CSG (Click/Enter)", {0.18, 0.72, 0.36, 0.96}) {
				_commit_drafted_spline_profile_brush()
			}
			widgets.tooltip("Finalize and create the extruded CSG Volume right now (Left-Click in Scene3D or press Enter).")
			im.SameLine(0, 3)
		}
		if len(_ed.sketch_points) > 0 {
			if im.SmallButton("Clear") {
				clear(&_ed.sketch_points)
				_sketch_clear_history()
				_ed.sketch_selected_pt     = -1
				_ed.sketch_drag_handle     = 0
				_ed.draft_stage            = .Idle
				_ed.hud_angle_field_active = false
				_ed.hud_locked_len_valid   = false
			}
			widgets.tooltip("Discard current sketch points (Backspace removes only the last vertex!).")
			im.SameLine(0, 3)
		}
	} else if _ed.tool_active && _ed.sub_tool == .Box_Primitive {
		prim_names := [6]cstring{"Box", "Wedge", "Hex (6)", "Oct (8)", "Cyl (12)", "Bevel Box"}
		p_idx := clamp(int(_ed.primitive), 0, 5)
		im.SetNextItemWidth(90)
		if im.BeginCombo("##cad_prim", prim_names[p_idx]) {
			for i in 0 ..< 6 {
				if im.Selectable(prim_names[i], p_idx == i) {
					_ed.primitive = cad_csg.Brush_Primitive(i)
				}
			}
			im.EndCombo()
		}
		widgets.tooltip("Primitive shape drawn by Tool 2 (Hold Shift while dragging footprint for 1:1 Square!).")
		im.SameLine(0, 4)
		if _ed.draft_stage == .Extruding_Height {
			if widgets.small_button_colored("Commit CSG (Click/Enter)", {0.18, 0.72, 0.36, 0.96}) {
				_commit_drafted_box_brush()
				_ed.draft_stage = .Idle
				_ed.footprint_dragged = false
			}
			widgets.tooltip("Finalize and create the extruded CSG Volume right now (Left-Click in Scene3D or press Enter).")
			im.SameLine(0, 3)
		}
		if _ed.draft_stage != .Idle {
			if im.SmallButton("Cancel") {
				_ed.draft_stage = .Idle
				_ed.footprint_dragged = false
				_ed.num_len = 0
			}
			widgets.tooltip("Discard the active Box draft (Escape).")
			im.SameLine(0, 4)
		}
	} else if _ed.tool_active && _ed.sub_tool == .Mesh_Stamp {
		mode_names := [3]cstring{"Normal", "Impact", "Bend"}
		m_i := clamp(int(_ed.stamp_mode), 0, 2)
		im.SetNextItemWidth(76)
		if im.BeginCombo("##stamp_mode_top", mode_names[m_i], {}) {
			for mn, mi in mode_names {
				if im.Selectable(mn, mi == m_i) {
					_ed.stamp_mode = CAD_Stamp_Mode(mi)
				}
			}
			im.EndCombo()
		}
		widgets.tooltip("Mesh Stamp Mode (Tab cycles Normal / Impact / Bend)")
		im.SameLine(0, 3)
		shape_names := [4]cstring{"Sphere", "Box", "Cyl", "Slice"}
		sh_i := clamp(int(_ed.stamp_shape), 0, 3)
		im.SetNextItemWidth(70)
		if im.BeginCombo("##stamp_shape_top", shape_names[sh_i], {}) {
			for sn, si in shape_names {
				if im.Selectable(sn, si == sh_i) {
					_ed.stamp_shape = cad_csg.CSG_Stamp_Shape(si)
				}
			}
			im.EndCombo()
		}
		widgets.tooltip("Stamp Shape (Shift+Tab cycles Sphere / Box / Cylinder / Slice)")
		im.SameLine(0, 3)
		im.SetNextItemWidth(82)
		old_r := max(_ed.blast_radius, f32(0.12))
		if im.SliderFloat("##blast_rad_top", &_ed.blast_radius, 0.12, 8.0, "R:%.2fm") {
			ratio := _ed.blast_radius / old_r
			_ed.stamp_size = linalg.clamp(_ed.stamp_size * ratio, [3]f32{0.20, 0.20, 0.20}, [3]f32{16.0, 16.0, 16.0})
		}
		widgets.tooltip("Mesh Stamp Radius / Size ('[' and ']')")
		im.SameLine(0, 3)
		q_int := i32(_ed.stamp_quality if _ed.stamp_quality > 0 else u8(128))
		im.SetNextItemWidth(72)
		if im.SliderInt("##stamp_q_top", &q_int, 1, 255, "Q:%d") {
			_ed.stamp_quality = u8(clamp(q_int, 1, 255))
		}
		widgets.tooltip("Continuous Stamp Quality (1 = chunky/blocky, 128 = balanced, 255 = crisp high detail)")
		im.SameLine(0, 3)
		if im.ColorEdit4("Fill##blast_cut_alb_top", &_ed.tool_cut_albedo, {.NoInputs}) {
			_ed.tool_cut_albedo_enabled = true
			sync_cut_fill_material_and_active_volume(&_ed.tool_cut_material_guid)
		}
		widgets.tooltip("Stamp Interior Fill Albedo")
		im.SameLine(0, 3)
		if widgets.small_button_colored("Reset", {0.72, 0.28, 0.20, 0.95}) {
			if vol_r, _ := _resolve_active_volume(false); vol_r != nil {
				cad_csg.csg_volume_reset_craters(vol_r)
			}
			if sel_h != {} do reset_ghoul_wounds_if_any(sel_h)
		}
		widgets.tooltip("Reset blasted craters to pristine geometry.")
		im.SameLine(0, 4)
	} else if _ed.tool_active && _ed.sub_tool == .Clip_Brush_Plane {
		clip_names := [3]cstring{"Split Both", "Keep Back", "Keep Front"}
		cm_idx := clamp(int(_ed.clip_mode), 0, 2)
		im.SetNextItemWidth(96)
		if im.BeginCombo("##clip_mode_top", clip_names[cm_idx]) {
			for i in 0 ..< 3 {
				if im.Selectable(clip_names[i], cm_idx == i) {
					_ed.clip_mode = cad_csg.CSG_Clip_Mode(i)
				}
			}
			im.EndCombo()
		}
		widgets.tooltip("Clip Plane Mode (Tab cycles)")
		im.SameLine(0, 3)
		im.SetNextItemWidth(76)
		im.SliderFloat("##clip_gap_top", &_ed.clip_split_gap, 0.0, 0.50, "Gap:%.2f")
		widgets.tooltip("Split seam gap in meters")
		im.SameLine(0, 4)
	}

	// True Anchor-Origin Polar Protractor Selector (`Off`, custom degrees `0.5°..90°`, presets `<15°..90°`) + Origin Toggle (`Last` vs `P0`)
	polar_lbl := fmt.ctprintf("Polar: %.1f°", _ed.polar_step_deg) if _ed.axis_snap_enabled else cstring("Polar: Off")
	im.SetNextItemWidth(96)
	if im.BeginCombo("##cad_polar_step", polar_lbl) {
		if im.Selectable("Off (Shift = Polar)", !_ed.axis_snap_enabled) {
			_ed.axis_snap_enabled = false
		}
		im.SetNextItemWidth(120)
		p_custom := _ed.polar_step_deg
		if im.DragFloat("Custom (°)##polar_custom_top", &p_custom, 0.5, 0.5, 90.0, "%.1f°") {
			_ed.polar_step_deg    = clamp(p_custom, 0.5, 90.0)
			_ed.axis_snap_enabled = true
		}
		im.Separator()
		polar_steps := [8]f32{1.0, 5.0, 10.0, 15.0, 22.5, 30.0, 45.0, 90.0}
		for ps in polar_steps {
			is_p := _ed.axis_snap_enabled && abs(_ed.polar_step_deg - ps) < 0.05
			if im.Selectable(fmt.ctprintf("%.1f° Protractor", ps), is_p) {
				_ed.axis_snap_enabled = true
				_ed.polar_step_deg    = ps
			}
		}
		im.EndCombo()
	}
	widgets.ui_tool_script_loc(#location(compute_cad_polar_snap), "True Anchor-Origin Polar Protractor Math")
	widgets.tooltip("True Anchor-Origin Polar Angle Snapping: snaps strictly from your placed vertex (NEVER world {0,0}!).\n• Shift: Momentary 15° snap (or 1:1 Square in Box tool)\n• Alt: Momentary Free bypass")
	im.SameLine(0, 3)

	if _ed.axis_snap_enabled && _ed.sub_tool == .Spline_Poly_Sketch {
		if widgets.small_toggle_button("Orig:P0" if _ed.polar_origin_first_pt else "Orig:Last", _ed.polar_origin_first_pt, {0.24, 0.52, 0.72, 0.92}) {
			_ed.polar_origin_first_pt = !_ed.polar_origin_first_pt
		}
		widgets.tooltip("Polar Protractor Origin: snap angles relative to the Last Placed Vertex (default) vs. First Sketch Point P0!")
		im.SameLine(0, 3)
	}

	// Magnetic OSNAP Toggle (`□ Vertex`, `△ Midpoint`, `◎ Face Center`)
	if widgets.small_toggle_button("OSNAP", _ed.osnap_enabled, {0.18, 0.58, 0.44, 0.92}) {
		_ed.osnap_enabled = !_ed.osnap_enabled
	}
	widgets.ui_tool_script_loc(#location(_find_osnap_world_point), "Magnetic Object Snap (Vertex / Midpoint / Face Center)")
	widgets.tooltip("Magnetic OSNAP onto existing CSG corners ([Vertex]), edge midpoints ([Midpoint]), and face centers ([Center]). Hold Alt to bypass.")
	im.SameLine(0, 3)

	// Metric Grid Snap Step
	snap_presets := [5]f32{0.1, 0.25, 0.5, 1.0, 2.0}
	im.SetNextItemWidth(78)
	if im.BeginCombo("##cad_snap", fmt.ctprintf("%.2gm", _ed.snap_step)) {
		for sp in snap_presets {
			if im.Selectable(fmt.ctprintf("%.2g m", sp), abs(_ed.snap_step - sp) < 0.001) {
				_ed.snap_step = sp
			}
		}
		im.EndCombo()
	}
	widgets.tooltip("Metric grid & radial length snap step (in meters).")
	im.SameLine(0, 3)

	// Auto-Surface WorkPlane vs Locked Plane (`F` toggles Lock, `Shift+F` or Right-Click resets to Ground `Y=0`)
	pl_lbl := fmt.ctprintf("%s Plane (F)", icons.ICON_MD_LOCK if _ed.plane_locked else icons.ICON_MD_LOCK_OPEN)
	if widgets.small_toggle_button(pl_lbl, _ed.plane_locked, {0.78, 0.54, 0.14, 0.95}) {
		_ed.plane_locked = !_ed.plane_locked
	}
	if im.IsItemClicked(.Right) {
		_ed.plane_locked = false
		_reset_workplane_to_ground()
	}
	widgets.tooltip("WorkPlane Alignment:\n• Unlocked (Auto): Automatically aligns to any hovered CSG wall/ramp/floor before Point 1 is clicked, then locks during the sketch!\n• Locked (F): Keeps current WorkPlane fixed.\n• Right-Click or Shift+F: Reset to Ground Y=0.")
	im.SameLine(0, 3)

	// 6-Face Grips quick toggle when in Q/W/E/R/T mode inside CAD Blockout
	if !_ed.tool_active {
		if widgets.small_toggle_button("6-Face", _ed.show_brush_face_grips, {0.16, 0.58, 0.52, 0.95}) {
			_ed.show_brush_face_grips = !_ed.show_brush_face_grips
		}
		widgets.tooltip("Toggle Direct 6-Face Live Parametric Resize Grips on the selected CSG brush.")
		im.SameLine(0, 3)
	}

	if can_revert_or_rewrap_csg_mesh(sel_h) {
		if widgets.small_button_colored("Undo->Mesh", {0.82, 0.36, 0.16, 0.95}) {
			_ = revert_csg_to_original_mesh(sel_h)
			return
		}
		widgets.tooltip("Restore original MeshFilter + MeshRenderer.")
		im.SameLine(0, 3)
	}

	if im.SmallButton(icons.ICON_MD_TUNE + "##open_csg_panel") {
		wnd.open("cad_csg_panel")
	}
	widgets.ui_tool_script_loc(#location(_draw_cad_csg_panel_contents), "CAD & CSG Blockout Panel")
	widgets.tooltip("Open Full CAD & CSG Inspector Window")
}

// Crisp 28px Bottom-Center CAD Command & Telemetry Pill (Click-through HUD rendered on Scene3D DrawList).
draw_cad_bottom_telemetry_hud :: proc(img_min, img_max: im.Vec2) {
	_ensure_init()
	vp_w := img_max.x - img_min.x
	vp_h := img_max.y - img_min.y
	if vp_w < 340.0 || vp_h < 180.0 do return

	is_mesh := (active_workspace_tab() == .Mesh_Editor)
	tool_str: string
	if is_mesh && !(_ed.tool_active && (_ed.sub_tool == .Clip_Brush_Plane || _ed.sub_tool == .Soft_Deform_Brush)) {
		tool_str = "MESH EDITOR"
	} else if !_ed.tool_active {
		tool_str = "CSG SELECT · 6-FACE GRIPS"
	} else {
		op_s := "+ADD" if _ed.brush_op == .Add else "-CUT"
		switch _ed.sub_tool {
		case .Spline_Poly_Sketch:
			if _ed.draft_stage == .Editing_Profile_2D {
				tool_str = fmt.tprintf("1:EDIT SPLINE (%s)%s", op_s, " [WALL]" if _ed.spline_wall_strip else "")
			} else {
				tool_str = fmt.tprintf("1:SPLINE (%s)%s", op_s, " [WALL]" if _ed.spline_wall_strip else "")
			}
		case .Box_Primitive:      tool_str = fmt.tprintf("2:BOX/%v (%s)", _ed.primitive, op_s)
		case .Face_Push_Pull:     tool_str = "3:FACE EXTRUDE/INTRUDE"
		case .Mesh_Stamp:         tool_str = fmt.tprintf("4:STAMP R=%.2fm Q=%d", _ed.blast_radius, int(_ed.stamp_quality))
		case .Clip_Brush_Plane:   tool_str = "5:2-PT CLIP PLANE"
		case .Soft_Deform_Brush:  tool_str = "6:SOFT DEFORM"
		}
	}

	readout: string
	is_typing := (_ed.num_len > 0 || _ed.hud_locked_len_valid)
	if is_typing {
		typed := string(_ed.num_buf[:_ed.num_len])
		if _ed.sub_tool == .Spline_Poly_Sketch && _ed.draft_stage == .Drawing_Footprint && len(_ed.sketch_points) > 0 {
			if _ed.hud_angle_field_active {
				l_disp := _ed.hud_locked_len if _ed.hud_locked_len_valid else linalg.length(_ed.hover_uv - _ed.sketch_points[len(_ed.sketch_points) - 1].uv)
				readout = fmt.tprintf("L: %.2fm  |  [Angle]: %s_ deg  (Tab=Len, Enter=Place)", l_disp, typed)
			} else {
				readout = fmt.tprintf("[Length]: %s_ m  (Tab=Angle, Enter=Place)", typed)
			}
		} else if _ed.draft_stage == .Extruding_Height {
			readout = fmt.tprintf("[Height]: %s_ m  (Enter=Commit)", typed)
		} else {
			readout = fmt.tprintf("[Input]: %s_  (Tab=WxD, Enter=Commit)", typed)
		}
	} else if _ed.tool_active && _ed.sub_tool == .Spline_Poly_Sketch && len(_ed.sketch_points) > 0 {
		if _ed.draft_stage == .Editing_Profile_2D {
			readout = fmt.tprintf("Pts: %d | Drag Pt/Handle, '+' Insert, RMB/C Smooth, Del Remove, Enter Extrude", len(_ed.sketch_points))
		} else if _ed.draft_stage == .Extruding_Height {
			readout = fmt.tprintf("Pts: %d  |  H: %+.2f m  (Bksp=Back to 2D)", len(_ed.sketch_points), _ed.extrude_height)
		} else if _ed.hover_valid {
			last_uv := _ed.sketch_points[len(_ed.sketch_points) - 1].uv
			d := _ed.hover_uv - last_uv
			seg_l := linalg.length(d)
			seg_a := math.atan2(d.y, d.x) * (180.0 / math.PI)
			readout = fmt.tprintf("Pts: %d  |  L: %.2f m   Ang: %+.1f°", len(_ed.sketch_points), seg_l, seg_a)
		} else {
			readout = fmt.tprintf("Pts: %d", len(_ed.sketch_points))
		}
	} else if _ed.tool_active && _ed.sub_tool == .Box_Primitive && _ed.draft_stage != .Idle {
		w_u := max(abs(_ed.curr_uv.x - _ed.start_uv.x), _ed.snap_step)
		d_v := max(abs(_ed.curr_uv.y - _ed.start_uv.y), _ed.snap_step)
		h_n := _ed.extrude_height if _ed.draft_stage == .Extruding_Height else 0.0
		readout = fmt.tprintf("W: %.2f × D: %.2f × H: %+.2f m", w_u, d_v, h_n)
	} else if _ed.hover_valid && _ed.tool_active {
		readout = fmt.tprintf("U: %+.2f  V: %+.2f m", _ed.hover_uv.x, _ed.hover_uv.y)
	} else {
		readout = fmt.tprintf("Grid %.2gm", _ed.snap_step)
	}

	osnap_tag := ""
	if _ed.osnap_active {
		switch _ed.osnap_kind {
		case .None:        osnap_tag = ""
		case .Vertex:      osnap_tag = " | OSNAP:Vertex"
		case .Midpoint:    osnap_tag = " | OSNAP:Midpoint"
		case .Face_Center: osnap_tag = " | OSNAP:Center"
		}
	}
	polar_tag := fmt.tprintf("Polar %.1f°", _ed.polar_step_deg) if _ed.axis_snap_enabled else "Polar Off"
	plane_tag := "Locked" if _ed.plane_locked else ("Surface" if _ed.plane.is_custom else "Ground")
	full_txt  := fmt.ctprintf("%s   ·   %s   ·   %s | Plane:%s%s   ·   Shift:Polar/Sq  Alt:Free  Tab:L/Ang  Bksp:Undo", tool_str, readout, polar_tag, plane_tag, osnap_tag)

	ts := im.CalcTextSize(full_txt)
	pad_x :: f32(14.0)
	pad_y :: f32(5.0)
	pill_w := min(ts.x + pad_x * 2.0, vp_w - 24.0)
	pill_h := ts.y + pad_y * 2.0
	px := img_min.x + (vp_w - pill_w) * 0.5
	py := img_max.y - pill_h - 8.0

	dl := im.GetWindowDrawList()
	bg_col     := im.ColorConvertFloat4ToU32({0.07, 0.09, 0.12, 0.88})
	border_col := im.ColorConvertFloat4ToU32({0.88, 0.54, 0.96, 0.90} if is_typing else {0.26, 0.52, 0.76, 0.72})
	txt_col    := im.ColorConvertFloat4ToU32({1.0, 0.86, 1.0, 1.0} if is_typing else {0.88, 0.94, 1.0, 0.98})
	im.DrawList_AddRectFilled(dl, {px, py}, {px + pill_w, py + pill_h}, bg_col, 6.0)
	im.DrawList_AddRect(dl, {px, py}, {px + pill_w, py + pill_h}, border_col, 6.0, 1.0)
	im.DrawList_AddText(dl, {px + pad_x, py + pad_y}, txt_col, full_txt)
}
// ============================================================================
// DEDICATED DOCKABLE WINDOW: `CAD & CSG` (`Window -> CAD & CSG Blockout`)
// ============================================================================

@(private = "package")
_vol_flag_checkbox :: proc(label: cstring, vol: ^cad_csg.CSGVolume, flag: cad_csg.CSG_Volume_Flag) -> bool {
	v := flag in vol.flags
	if im.Checkbox(label, &v) {
		cad_csg.csg_set_flag(vol, flag, v)
		return true
	}
	return false
}

@(private = "package")
_vol_rflag_checkbox :: proc(label: cstring, vol: ^cad_csg.CSGVolume, flag: cad_csg.CSG_Runtime_Flag) -> bool {
	v := flag in vol.runtime_flags
	if im.Checkbox(label, &v) {
		cad_csg.csg_set_rflag(vol, flag, v)
		return true
	}
	return false
}

@(editor_window={id="cad_csg_panel", title="CAD & CSG Blockout", icon="MODELING", width=460, height=700})
draw_cad_csg_window :: proc() {
	_sync_viewport_mode()
	_draw_cad_csg_panel_contents()
}

// Unified Docked View of the exact same canonical Tool Properties & Volume Stack Drawers
// (single source of truth — zero duplicated radio buttons, wrap selectors, or drifting copy!).
@(private = "package")
_draw_cad_csg_panel_contents :: proc() {
	avail_w := max(im.GetContentRegionAvail().x, thm.px(200.0))
	half_w  := (avail_w - thm.px(4.0)) * 0.5
	third_w := (avail_w - thm.px(8.0)) / 3.0

	if im.BeginTabBar("##cad_csg_unified_tabs") {
		if im.BeginTabItem("Tool") {
			_draw_csg_drawer_draw(avail_w, half_w)
			im.EndTabItem()
		}
		if im.BeginTabItem("Volume & Stack") {
			_draw_csg_drawer_bake(avail_w, half_w, show_panel_btn = false)
			im.EndTabItem()
		}
		if im.BeginTabItem("Booleans") {
			_draw_csg_drawer_booleans(avail_w, half_w, third_w)
			im.EndTabItem()
		}
		if im.BeginTabItem("Faker CSG") {
			_draw_csg_drawer_kitbash(avail_w, half_w)
			im.EndTabItem()
		}
		if im.BeginTabItem("Materials & Deform") {
			_draw_csg_drawer_materials_and_deform(avail_w, half_w, third_w)
			im.EndTabItem()
		}
		if im.BeginTabItem("Keybinds") {
			im.SeparatorText("CAD & Modeling Keybindings")
			im.Checkbox("Enable CAD & Modeling Keyboard Shortcuts", &cad_csg.csg_settings.enable_all_keybindings)
			widgets.tooltip("Master toggle for all CAD & Modeling keyboard shortcuts (also in Edit -> Project Settings -> CAD & Destructible CSG).")
			if cad_csg.csg_settings.enable_all_keybindings {
				im.Checkbox("Q / W / E / R / T Transform Tool Shortcuts (CAD Mode Only)", &cad_csg.csg_settings.enable_transform_tool_hotkeys)
				im.Checkbox("1..6 Sub-Tool & Vertex/Edge/Face Mode Keys", &cad_csg.csg_settings.enable_subtool_number_hotkeys)
				im.Checkbox("X / Y / Z / N / G Axis Lock & Boolean Flip Keys", &cad_csg.csg_settings.enable_axis_lock_hotkeys)
				im.Checkbox("Shift+E / I / B / O / A / C / [ ] Modeling & Stamp Keys", &cad_csg.csg_settings.enable_modeling_op_hotkeys)
			}
			im.EndTabItem()
		}
		im.EndTabBar()
	}
}

@(phase={key=ExitingPlayMode, mode=Editor})
_cad_csg_editor_on_exit_play :: proc() {
	clear(&_pending_slice_queue)
}

@(phase={key=Shutdown, mode=Editor})
_cad_csg_editor_shutdown :: proc() {
	release_cad_mode_memory_cache()
	prev := context.allocator
	context.allocator = runtime.default_allocator()
	defer context.allocator = prev
	delete(_pending_slice_queue)
	_pending_slice_queue = nil
	delete(_ed.sketch_points)
	_ed.sketch_points = nil
	for &s in _ed.sketch_undo_stack do delete(s)
	delete(_ed.sketch_undo_stack)
	_ed.sketch_undo_stack = nil
	for &s in _ed.sketch_redo_stack do delete(s)
	delete(_ed.sketch_redo_stack)
	_ed.sketch_redo_stack = nil
	delete(_ed.push_poly_ring_verts)
	_ed.push_poly_ring_verts = nil
	delete(_ed.push_poly_base_pos)
	_ed.push_poly_base_pos = nil
	delete(_ed.push_orig_profile)
	_ed.push_orig_profile = nil
	delete(_ed.push_face_profile)
	_ed.push_face_profile = nil
	if _ed.proc_tex_export_status != "" {
		delete(_ed.proc_tex_export_status)
		_ed.proc_tex_export_status = ""
	}
	// `snap_guide_label` stores temp-allocated or literal strings; clear only (never `delete()`!).
	_ed.snap_guide_label = ""
}
