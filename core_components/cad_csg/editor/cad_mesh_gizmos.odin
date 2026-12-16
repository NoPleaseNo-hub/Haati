package cad_csg_editor

// 3D viewport sub-object gizmos (vertex/edge/face), picking, axis-lock rendering & 3D wireframe drawing.

import "base:runtime"
import "core:fmt"
import "core:math/linalg"
import im "haati:external/odin-imgui"
import engine "haati:engine"
import "haati:engine/gizmos"
import input "haati:engine/input"
import "haati:editor/handles"
import cad_csg "haati:packages/cad_csg"
import hooks "haati:editor/plugin_hooks"

// ============================================================================
// 3D VIEWPORT GIZMOS, PICKING & AXIS LOCK RENDERING FOR MESH EDITOR MODE
// ============================================================================

// Draws and handles 3D Vertex (`1`), Edge (`2`), and Face (`3`) selection, AutoCAD 3D Wireframe
// point/edge placement, 1-push `X`/`Y`/`Z` Axis Constraints, sub-object Move / Rotate / Scale gizmos
// (following the Scene3D W / E / R toolbar), and Pivot / Origin editing (`O`) in `Scene3D`.
// Everything runs in WORLD space through the owner's full TRS matrix: verts are stored mesh-local,
// so rotated / scaled / parented objects pick and drag correctly.
draw_and_handle_mesh_editor_gizmos :: proc(tool: handles.Tool = .Translate) {
	_ensure_mesh_ed_init()
	_mesh_ed.hover_any = false
	if hooks.rig_get_viewport_mode() != .CAD_Blockout || _mesh_ed.workspace_tab != .Mesh_Editor do return

	_sync_mesh_editor_with_selection()
	f := handles.frame()
	if !f.valid do return

	w := engine.ctx_world()
	if w == nil || _mesh_ed.target_owner == {} || !engine.pool_valid(&w.transforms, engine.Handle(_mesh_ed.target_owner)) ||
	   (len(_mesh_ed.verts) == 0 && !_mesh_ed.wire_draw_mode) {
		_draw_mesh_editor_hint()
		return
	}

	// Follow the Scene3D Tools bar (W / E / R buttons & keys) whenever it changes
	if tool != _mesh_ed.last_tool {
		_mesh_ed.last_tool = tool
		#partial switch tool {
		case .Rotate: _mesh_ed.xform_mode = .Rotate
		case .Scale:  _mesh_ed.xform_mode = .Scale
		case:         _mesh_ed.xform_mode = .Move
		}
	}

	model, inv := _mesh_model()
	tw := engine.transform_world(_mesh_ed.target_owner)
	io := im.GetIO()

	// ---------------------------------------------------------------- Hotkeys
	rmb_down := im.IsMouseDown(.Right) || input.mouse_down(.Right)
	busy_drag := _mesh_ed.gizmo_dragging || _mesh_ed.face_extrude_dragging || _mesh_ed.face_inset_dragging || _mesh_ed.cutter_gizmo_dragging
	if f.input.hovered && !rmb_down && !io.WantTextInput && !busy_drag && !(io.KeyCtrl || io.KeySuper) && are_cad_hotkeys_enabled() {
		if are_subtool_number_hotkeys_enabled() {
			if _key_just_pressed(._1, ._1) { _mesh_ed.select_mode = .Vertex; _mesh_ed.wire_draw_mode = false }
			if _key_just_pressed(._2, ._2) { _mesh_ed.select_mode = .Edge;   _mesh_ed.wire_draw_mode = false }
			if _key_just_pressed(._3, ._3) { _mesh_ed.select_mode = .Face;   _mesh_ed.wire_draw_mode = false }
			if _key_just_pressed(._4, ._4) { _mesh_ed.select_mode = .Object; _mesh_ed.wire_draw_mode = false }
		}

		// Alt+Z toggles X-Ray Backfaces vs Occluded Front-Face Picking; X, Y, Z lock World Axes
		if io.KeyAlt && _key_just_pressed(.Z, .Z) {
			_mesh_ed.xray_mode = !_mesh_ed.xray_mode
		} else if are_axis_lock_hotkeys_enabled() {
			if _key_just_pressed(.X, .X) do set_axis_constraint(.X)
			if _key_just_pressed(.Y, .Y) do set_axis_constraint(.Y)
			if _key_just_pressed(.Z, .Z) do set_axis_constraint(.Z)
		}

		if are_modeling_op_hotkeys_enabled() {
			// Q / G = grab/move, E / R come from the Scene3D Tools bar
			if _key_just_pressed(.G, .G) || _key_just_pressed(.Q, .Q) do _mesh_ed.xform_mode = .Move
			// F = Make Face / Fill in Vertex/Edge mode; J = Connect Verts / Split Face in Vertex mode
			if (_mesh_ed.select_mode == .Vertex || _mesh_ed.select_mode == .Edge) && _key_just_pressed(.F, .F) {
				mesh_op_make_face_from_selected_verts()
			}
			if _mesh_ed.select_mode == .Vertex && _key_just_pressed(.J, .J) {
				mesh_op_connect_selected_verts()
			}
			// Shift+E = Extrude, I = Inset, B = Bevel (with live operator adjustment!)
			if io.KeyShift && _key_just_pressed(.E, .E) {
				_begin_active_op(.Extrude)
				mesh_op_extrude_selected(_mesh_ed.extrude_amount)
			}
			if _mesh_ed.select_mode == .Face && _key_just_pressed(.I, .I) {
				_begin_active_op(.Inset)
				mesh_op_inset_selected_face(_mesh_ed.inset_amount)
			}
			if _key_just_pressed(.B, .B) {
				if _mesh_ed.select_mode == .Edge {
					_begin_active_op(.Bevel_Edge)
					mesh_op_bevel_selected_edge(_mesh_ed.bevel_amount)
				} else if _mesh_ed.select_mode == .Face {
					_begin_active_op(.Bevel_Face)
					mesh_op_bevel_selected_face(_mesh_ed.bevel_amount, _mesh_ed.bevel_height)
				}
			}
			// O = toggle Pivot / Origin edit
			if _key_just_pressed(.O, .O) do _mesh_ed.pivot_edit = !_mesh_ed.pivot_edit
			// Enter when 3D Cutter Box Gizmo is open immediately carves the Cutter Box!
			if _mesh_ed.show_cutter_box_gizmo && (_key_just_pressed(.RETURN, .Enter) || _key_just_pressed(.KP_ENTER, .KeypadEnter)) {
				mesh_op_boolean_box(.Subtract)
			}
			// A = select all, Alt+A = deselect all
			if _key_just_pressed(.A, .A) {
				if io.KeyAlt {
					_mesh_clear_sub_selection()
				} else {
					_mesh_select_all()
				}
			}
		}
	}

	gizmos.in_world_space()
	gizmos.with_depth_test(false)

	// World-space vertex cache & front-face visibility cache for this frame
	normal_mat := linalg.transpose(inv)
	wverts := make([][3]f32, len(_mesh_ed.verts), context.temp_allocator)
	for v, i in _mesh_ed.verts do wverts[i] = _xf_point(model, v)

	face_front := make([]bool, len(_mesh_ed.faces), context.temp_allocator)
	vert_front := make([]bool, len(_mesh_ed.verts), context.temp_allocator)
	if len(_mesh_ed.faces) == 0 {
		for i in 0 ..< len(vert_front) do vert_front[i] = true
	} else {
		is_ortho_view := abs(f.view.proj[3, 3]) > 0.5
		cam_fwd_view  := [3]f32{-f.view.view[2, 0], -f.view.view[2, 1], -f.view.view[2, 2]}
		for poly_f, fi in _mesh_ed.faces {
			if len(poly_f.verts) < 3 do continue
			fn_l, fc_l := _face_normal_and_center(poly_f)
			fn_w := linalg.normalize0(_xf_vec(normal_mat, fn_l))
			fc_w := _xf_point(model, fc_l)
			view_dir := cam_fwd_view if is_ortho_view else linalg.normalize0(fc_w - f.view.cam_pos)
			if linalg.dot(fn_w, view_dir) < 0.12 {
				face_front[fi] = true
				for vi in poly_f.verts {
					if int(vi) < len(vert_front) do vert_front[vi] = true
				}
			}
		}
	}

	// Draw explicit AutoCAD 3D Wireframe Cage edges in bright cyan-green
	if len(_mesh_ed.wire_edges) > 0 {
		gizmos.with_color({0.20, 0.96, 0.72, 0.92})
		for we in _mesh_ed.wire_edges {
			if int(we[0]) < len(wverts) && int(we[1]) < len(wverts) {
				gizmos.line(wverts[we[0]], wverts[we[1]])
			}
		}
	}

	// ------------------------------------------- AutoCAD 3D Wireframe sketching
	if _mesh_ed.wire_draw_mode {
		_handle_wire_draw_mode(f, model, inv, wverts)
		return
	}

	// ------------------------------------------- Hover detection (occlusion-aware unless X-Ray is on!)
	mouse := f.input.mouse
	hov_vert := -1
	hov_face := -1
	hov_edge: [2]u32
	hov_edge_ok := false
	best_t := max(f32)
	if !busy_drag && f.input.hovered {
		// Face under cursor (nearest front-facing ray hit, or any face if X-Ray is enabled)
		for poly_f, fi in _mesh_ed.faces {
			m := len(poly_f.verts)
			if m < 3 do continue
			if !_mesh_ed.xray_mode && !face_front[fi] do continue
			v0 := wverts[poly_f.verts[0]]
			for t_i in 1 ..< m - 1 {
				if hit_t, hit_ok := engine.ray_hit_triangle(f.ray, v0, wverts[poly_f.verts[t_i]], wverts[poly_f.verts[t_i + 1]]); hit_ok && hit_t > 0.01 && hit_t < best_t {
					best_t = hit_t
					hov_face = fi
				}
			}
		}
		switch _mesh_ed.select_mode {
		case .Vertex:
			best_px := f32(14.0 * 14.0)
			has_t_lim := best_t < 1e15
			t_lim_sq := (best_t + 0.25) * (best_t + 0.25)
			for wp, vi in wverts {
				if !_mesh_ed.xray_mode {
					if !vert_front[vi] do continue
					if has_t_lim && linalg.length2(wp - f.ray.origin) > t_lim_sq do continue
				}
				if px, ok := gizmos.helper_project_in(f.view, wp); ok {
					if d2 := linalg.length2(px - mouse); d2 < best_px {
						best_px = d2
						hov_vert = vi
					}
				}
			}
		case .Edge:
			best_px := f32(10.0)
			for poly_f, fi in _mesh_ed.faces {
				if !_mesh_ed.xray_mode && !face_front[fi] do continue
				m := len(poly_f.verts)
				for i in 0 ..< m {
					u := poly_f.verts[i]
					v := poly_f.verts[(i + 1) % m]
					if int(u) >= len(wverts) || int(v) >= len(wverts) do continue
					if !_mesh_ed.xray_mode && best_t < max(f32) {
						mid_d := linalg.length((wverts[u] + wverts[v]) * 0.5 - f.ray.origin)
						if mid_d > best_t + 0.30 do continue
					}
					if d := _screen_seg_dist(f.view, mouse, wverts[u], wverts[v]); d < best_px {
						best_px = d
						hov_edge = {u, v}
						hov_edge_ok = true
					}
				}
			}
			for we in _mesh_ed.wire_edges {
				u, v := we[0], we[1]
				if int(u) < len(wverts) && int(v) < len(wverts) {
					if d := _screen_seg_dist(f.view, mouse, wverts[u], wverts[v]); d < best_px {
						best_px = d
						hov_edge = {u, v}
						hov_edge_ok = true
					}
				}
			}
		case .Face:
		case .Object:
			hov_face = -1
		}
		_mesh_ed.hover_any = (_mesh_ed.select_mode != .Object) && (hov_vert >= 0 || hov_edge_ok || hov_face >= 0)
	}

	// ------------------------------------------- Draw cage, selection & hover
	dense := len(_mesh_ed.faces) > 8000
	for poly_f, fi in _mesh_ed.faces {
		m := len(poly_f.verts)
		if m < 3 do continue
		is_sel := _mesh_ed.select_mode == .Face && _face_is_selected(fi)
		is_hov := _mesh_ed.select_mode == .Face && fi == hov_face
		if dense && !is_sel && !is_hov do continue

		if is_sel || is_hov {
			gizmos.with_depth_test(false)
			col := [4]f32{1.0, 0.78, 0.18, 0.98} if is_sel else [4]f32{1.0, 1.0, 1.0, 0.88}
			gizmos.with_color(col)
			for i in 0 ..< m {
				gizmos.line(wverts[poly_f.verts[i]], wverts[poly_f.verts[(i + 1) % m]])
			}
			gizmos.with_color({col.r, col.g, col.b, 0.24 if is_sel else 0.14})
			v0 := wverts[poly_f.verts[0]]
			for t_i in 1 ..< m - 1 {
				gizmos.solid_triangle(v0, wverts[poly_f.verts[t_i]], wverts[poly_f.verts[t_i + 1]])
			}
		} else if _mesh_ed.xray_mode || face_front[fi] {
			gizmos.with_depth_test(!_mesh_ed.xray_mode)
			gizmos.with_color({0.28, 0.82, 0.98, 0.45 if _mesh_ed.xray_mode else 0.82})
			for i in 0 ..< m {
				gizmos.line(wverts[poly_f.verts[i]], wverts[poly_f.verts[(i + 1) % m]])
			}
		}
	}
	gizmos.with_depth_test(false)

	// Draw unmistakable 3D Object Type Badge Pill (`[POLY MESH]`) above the editable mesh!
	if len(wverts) > 0 {
		w_lo := wverts[0]
		w_hi := wverts[0]
		for wp in wverts[1:] {
			w_lo = linalg.min(w_lo, wp)
			w_hi = linalg.max(w_hi, wp)
		}
		m_name := "Mesh"
		if tm := engine.pool_get(&w.transforms, engine.Handle(_mesh_ed.target_owner)); tm != nil && len(tm.name) > 0 {
			m_name = tm.name
		}
		top_pt := [3]f32{(w_lo.x + w_hi.x) * 0.5, w_hi.y + 0.32, (w_lo.z + w_hi.z) * 0.5}
		_draw_3d_tracked_pill(
			top_pt,
			fmt.tprintf("[POLY MESH] %s (%dV, %dF)", m_name, len(_mesh_ed.verts), len(_mesh_ed.faces)),
			{1.0, 0.58, 0.16, 1.0},
		)
	}

	// Highlight Boolean Target `Mesh B` (`_mesh_ed.bool_target_b`) in Scene3D if valid!
	if _mesh_ed.bool_target_b != {} && _mesh_ed.bool_target_b != _mesh_ed.target_owner &&
	   engine.pool_valid(&w.transforms, engine.Handle(_mesh_ed.bool_target_b)) {
		tw_b := engine.transform_world(_mesh_ed.bool_target_b)
		gizmos.with_color({1.0, 0.35, 0.92, 0.95})
		gizmos.wire_box(tw_b.position, linalg.max(tw_b.scale * 2.0, [3]f32{0.5, 0.5, 0.5}))
		b_name := "Mesh B"
		if tb := engine.pool_get(&w.transforms, engine.Handle(_mesh_ed.bool_target_b)); tb != nil && len(tb.name) > 0 {
			b_name = tb.name
		}
		_draw_3d_tracked_pill(tw_b.position + {0, 1.25, 0}, fmt.tprintf("Boolean Mesh B: %s", b_name), {1.0, 0.45, 0.95, 1.0})
	}

	// Non-compliant Open Boundary Edges (orange-red) and Concave Vertices (magenta)
	if len(_mesh_ed.report.open_edge_pairs) > 0 && !dense {
		gizmos.with_color({1.0, 0.28, 0.12, 1.0})
		for pair in _mesh_ed.report.open_edge_pairs {
			if int(pair[0]) < len(wverts) && int(pair[1]) < len(wverts) {
				gizmos.line(wverts[pair[0]], wverts[pair[1]])
			}
		}
	}
	if len(_mesh_ed.report.concave_verts) > 0 && !dense {
		gizmos.with_color({1.0, 0.18, 0.78, 1.0})
		for vi in _mesh_ed.report.concave_verts {
			if int(vi) < len(wverts) {
				gizmos.solid_sphere(wverts[vi], handles.world_per_pixels(wverts[vi], 4.5))
			}
		}
	}

	// Marked UV Seams (bright neon orange lines in 3D viewport)
	if len(_mesh_ed.uv_seams) > 0 {
		gizmos.with_color({1.0, 0.50, 0.08, 1.0})
		for seam in _mesh_ed.uv_seams {
			if int(seam[0]) < len(wverts) && int(seam[1]) < len(wverts) {
				gizmos.line(wverts[seam[0]], wverts[seam[1]])
			}
		}
	}

	switch _mesh_ed.select_mode {
	case .Vertex:
		for wp, vi in wverts {
			is_sel := false
			for sv in _mesh_ed.selected_verts do if int(sv) == vi { is_sel = true; break }
			if dense && !is_sel && vi != hov_vert do continue
			if !_mesh_ed.xray_mode && !is_sel && vi != hov_vert && !vert_front[vi] do continue
			col := [4]f32{0.30, 0.90, 1.0, 0.85}
			if vi == hov_vert do col = {1.0, 1.0, 1.0, 1.0}
			if is_sel do col = {1.0, 0.82, 0.18, 1.0}
			gizmos.with_color(col)
			gizmos.solid_sphere(wp, handles.world_per_pixels(wp, 5.5 if (is_sel || vi == hov_vert) else 3.5))
		}
	case .Edge:
		if hov_edge_ok {
			gizmos.with_color({1.0, 1.0, 1.0, 1.0})
			gizmos.line(wverts[hov_edge[0]], wverts[hov_edge[1]])
		}
		if _mesh_ed.has_selected_edge {
			u, v := _mesh_ed.selected_edge[0], _mesh_ed.selected_edge[1]
			if int(u) < len(wverts) && int(v) < len(wverts) {
				gizmos.with_color({1.0, 0.85, 0.18, 1.0})
				gizmos.line(wverts[u], wverts[v])
				mid := (wverts[u] + wverts[v]) * 0.5
				gizmos.solid_sphere(mid, handles.world_per_pixels(mid, 5))
			}
		}
	case .Face:
	case .Object:
	}

	gizmo_size :: proc(v: engine.Render_View, p: [3]f32) -> f32 {
		cam_fwd := [3]f32{-v.view[2, 0], -v.view[2, 1], -v.view[2, 2]}
		if abs(v.proj[3, 3]) > 0.5 && abs(v.proj[1, 1]) > 1e-6 {
			return (1.0 / abs(v.proj[1, 1])) * 2.41421356 * 0.14
		}
		depth := max(linalg.dot(p - v.cam_pos, cam_fwd), 0.25)
		return depth * (2.41421356 / max(abs(v.proj[1, 1]), 0.1)) * 0.14
	}

	// ------------------------------------------- 3D Plane Cut Preview (`_mesh_ed.show_cut_plane_preview`)
	if _mesh_ed.show_cut_plane_preview && len(_mesh_ed.verts) > 0 {
		m_lo := _mesh_ed.verts[0]
		m_hi := _mesh_ed.verts[0]
		for v in _mesh_ed.verts[1:] {
			m_lo = linalg.min(m_lo, v)
			m_hi = linalg.max(m_hi, v)
		}
		m_mid := (m_lo + m_hi) * 0.5
		m_ext := linalg.max((m_hi - m_lo) * 0.65, [3]f32{0.8, 0.8, 0.8})
		ax := clamp(_mesh_ed.cut_plane_axis, 0, 2)
		off := _mesh_ed.cut_plane_offset
		q_pts: [4][3]f32
		n_loc: [3]f32
		n_loc[ax] = -1.0 if _mesh_ed.cut_plane_keep_neg else 1.0
		if ax == 0 {
			q_pts = {{off, m_mid.y - m_ext.y, m_mid.z - m_ext.z}, {off, m_mid.y + m_ext.y, m_mid.z - m_ext.z}, {off, m_mid.y + m_ext.y, m_mid.z + m_ext.z}, {off, m_mid.y - m_ext.y, m_mid.z + m_ext.z}}
		} else if ax == 1 {
			q_pts = {{m_mid.x - m_ext.x, off, m_mid.z - m_ext.z}, {m_mid.x + m_ext.x, off, m_mid.z - m_ext.z}, {m_mid.x + m_ext.x, off, m_mid.z + m_ext.z}, {m_mid.x - m_ext.x, off, m_mid.z + m_ext.z}}
		} else {
			q_pts = {{m_mid.x - m_ext.x, m_mid.y - m_ext.y, off}, {m_mid.x + m_ext.x, m_mid.y - m_ext.y, off}, {m_mid.x + m_ext.x, m_mid.y + m_ext.y, off}, {m_mid.x - m_ext.x, m_mid.y + m_ext.y, off}}
		}
		wq: [4][3]f32
		for p, i in q_pts do wq[i] = _xf_point(model, p)
		gizmos.with_color({0.15, 0.96, 0.88, 0.92})
		for i in 0 ..< 4 do gizmos.line(wq[i], wq[(i + 1) % 4])
		gizmos.with_color({0.15, 0.96, 0.88, 0.16})
		gizmos.solid_triangle(wq[0], wq[1], wq[2])
		gizmos.solid_triangle(wq[0], wq[2], wq[3])
		pc_w := (wq[0] + wq[2]) * 0.5
		nw_w := linalg.normalize0(_xf_vec(model, n_loc))
		gizmos.with_color({0.25, 1.0, 0.50, 0.98})
		gizmos.line(pc_w, pc_w + nw_w * 0.65)
		gizmos.solid_sphere(pc_w + nw_w * 0.65, handles.world_per_pixels(pc_w, 5.0))
		ax_names := [3]string{"X", "Y", "Z"}
		_draw_3d_tracked_pill(pc_w + nw_w * 0.80, fmt.tprintf("Plane Cut %s = %+.2fm (Green Arrow = Kept Half)", ax_names[ax], off), {0.20, 0.98, 0.88, 1.0})
	}

	// ------------------------------------------- 3D Boolean Cutter Box Gizmo (`_mesh_ed.show_cutter_box_gizmo`)
	_MESH_CUTTER_GIZMO_ID :: u64(0x4D45_5348_4355_5442)
	if _mesh_ed.show_cutter_box_gizmo {
		c_world := _xf_point(model, _mesh_ed.bool_box_offset)
		sz_world := _mesh_ed.bool_box_size * tw.scale
		gizmos.with_depth_test(false)
		gizmos.with_color({1.0, 0.24, 0.20, 0.96})
		gizmos.wire_box(c_world, sz_world)
		// Draw X-Ray diagonal cross on the cutter box so it reads unmistakably as a boolean cutter
		hs := sz_world * 0.5
		gizmos.with_color({1.0, 0.35, 0.25, 0.55})
		gizmos.line(c_world - hs, c_world + hs)
		gizmos.line(c_world + {-hs.x, -hs.y, hs.z}, c_world + {hs.x, hs.y, -hs.z})

		c_size := gizmo_size(f.view, c_world)
		cd: handles.Drag
		if _mesh_ed.xform_mode == .Scale {
			if !_mesh_ed.cutter_gizmo_dragging do _mesh_ed.cutter_gizmo_scale = {1, 1, 1}
			cd = handles.scale_handle(_MESH_CUTTER_GIZMO_ID, &_mesh_ed.cutter_gizmo_scale, c_world, quaternion128(1), c_size, handles.PRIO_TOOL)
			if cd.started {
				_mesh_ed.cutter_gizmo_dragging = true
				_mesh_ed.cutter_gizmo_start_sz = _mesh_ed.bool_box_size
				_mesh_ed.cutter_gizmo_scale    = {1, 1, 1}
			}
			if _mesh_ed.cutter_gizmo_dragging && (cd.dragging || cd.released) {
				_mesh_ed.bool_box_size = {
					max(_mesh_ed.cutter_gizmo_start_sz.x * _mesh_ed.cutter_gizmo_scale.x, 0.10),
					max(_mesh_ed.cutter_gizmo_start_sz.y * _mesh_ed.cutter_gizmo_scale.y, 0.10),
					max(_mesh_ed.cutter_gizmo_start_sz.z * _mesh_ed.cutter_gizmo_scale.z, 0.10),
				}
			}
		} else {
			pos_c := _mesh_ed.cutter_gizmo_start_pos if _mesh_ed.cutter_gizmo_dragging else c_world
			cd = handles.position_handle(_MESH_CUTTER_GIZMO_ID, &pos_c, quaternion128(1), c_size, handles.PRIO_TOOL)
			if cd.started {
				_mesh_ed.cutter_gizmo_dragging  = true
				_mesh_ed.cutter_gizmo_start_pos = c_world
				_mesh_ed.cutter_gizmo_start_off = _mesh_ed.bool_box_offset
			}
			if _mesh_ed.cutter_gizmo_dragging && (cd.dragging || cd.released) {
				delta_w := _apply_axis_lock(pos_c - _mesh_ed.cutter_gizmo_start_pos)
				_mesh_ed.bool_box_offset = _mesh_ed.cutter_gizmo_start_off + _xf_vec(inv, delta_w)
			}
		}
		if cd.released || (_mesh_ed.cutter_gizmo_dragging && !cd.dragging) {
			_mesh_ed.cutter_gizmo_dragging = false
		}
		_draw_3d_tracked_pill(
			c_world + {0, hs.y + handles.world_per_pixels(c_world, 22), 0},
			fmt.tprintf("3D Cutter Box (%.2fx%.2fx%.2fm) [W=Move, R=Scale | Enter = -Cut Box]", _mesh_ed.bool_box_size.x, _mesh_ed.bool_box_size.y, _mesh_ed.bool_box_size.z),
			{1.0, 0.40, 0.32, 1.0},
		)
	}

	// ------------------------------------------- Direct 3D Interactive Face Extrude/Tunnel & Inset Handles
	if _mesh_ed.select_mode == .Face && _mesh_ed.selected_face >= 0 && _mesh_ed.selected_face < len(_mesh_ed.faces) &&
	   !_mesh_ed.pivot_edit && !_mesh_ed.show_cutter_box_gizmo && !_mesh_ed.gizmo_dragging {
		sel_fi := _mesh_ed.selected_face
		sel_f  := _mesh_ed.faces[sel_fi]
		if len(sel_f.verts) >= 3 {
			fn_l, fc_l := _face_normal_and_center(sel_f)
			fc_w := _xf_point(model, fc_l)
			fn_w := linalg.normalize0(_xf_vec(normal_mat, fn_l))
			ext_ax_w := fn_w
			if _mesh_ed.axis_lock == .X do ext_ax_w = {1, 0, 0} if fn_w.x >= -0.01 else {-1, 0, 0}
			if _mesh_ed.axis_lock == .Y do ext_ax_w = {0, 1, 0} if fn_w.y >= -0.01 else {0, -1, 0}
			if _mesh_ed.axis_lock == .Z do ext_ax_w = {0, 0, 1} if fn_w.z >= -0.01 else {0, 0, -1}

			f_giz_size := gizmo_size(f.view, fc_w)
			ext_knob_w := fc_w + ext_ax_w * (f_giz_size * 1.38)
			if _mesh_ed.face_extrude_dragging {
				ext_knob_w = _mesh_ed.face_extrude_origin_w + _mesh_ed.face_extrude_axis_w * _mesh_ed.face_extrude_delta
			}

			// 1. Gold 3D Face Extrude (+Out) / Carve Tunnel (-In) Knob
			ext_hot := _mesh_ed.face_extrude_dragging
			if !ext_hot && !_mesh_ed.face_inset_dragging && f.input.hovered {
				if px, ok := gizmos.helper_project_in(f.view, ext_knob_w); ok {
					if linalg.length2(px - mouse) <= 15.0 * 15.0 {
						ext_hot = true
						_mesh_ed.hover_any = true
					}
				}
			}

			ext_col := [4]f32{1.0, 0.96, 0.32, 1.0} if ext_hot else [4]f32{1.0, 0.72, 0.14, 0.98}
			gizmos.with_color(ext_col)
			gizmos.line(fc_w, ext_knob_w)
			gizmos.solid_sphere(ext_knob_w, handles.world_per_pixels(ext_knob_w, 8.0 if ext_hot else 6.5))
			gizmos.wire_circle(ext_knob_w, ext_ax_w, handles.world_per_pixels(ext_knob_w, 12.0), 20)

			if ext_hot && !_mesh_ed.face_extrude_dragging {
				_draw_3d_tracked_pill(
					ext_knob_w + ext_ax_w * handles.world_per_pixels(ext_knob_w, 22),
					"Drag Gold Handle: Extrude (+Out) / Carve Pocket or Tunnel (-In) [Hold Shift = Inset]",
					{1.0, 0.92, 0.28, 1.0},
				)
			}

			if !_mesh_ed.face_extrude_dragging && ext_hot && f.input.clicked {
				handles.claim_mouse(true)
				ins_ovr: f32 = _mesh_ed.inset_amount if (io.KeyShift || f.input.shift) else 0.0
				_begin_poly_face_interactive_extrude(_mesh_ed.target_owner, sel_fi, fc_w, fn_w, ext_ax_w, f.ray, ins_ovr)
				_mesh_ed.face_extrude_dragging = true
				_mesh_ed.face_extrude_origin_w = fc_w
				_mesh_ed.face_extrude_axis_w   = ext_ax_w
				_mesh_ed.face_extrude_start_s  = _ray_closest_dist_along_axis(f.ray, fc_w, ext_ax_w)
				_mesh_ed.face_extrude_delta    = 0
			}

			extrude_handled := false
			if _mesh_ed.face_extrude_dragging {
				extrude_handled = true
				handles.claim_mouse(true)
				if im.IsMouseClicked(.Right) || _key_just_pressed(.ESCAPE, .Escape) {
					_cancel_poly_face_interactive_extrude()
				} else {
					cur_s := _ray_closest_dist_along_axis(f.ray, _mesh_ed.face_extrude_origin_w, _mesh_ed.face_extrude_axis_w)
					raw_d := cur_s - _mesh_ed.face_extrude_start_s
					step_s: f32 = _ed.snap_step if io.KeyCtrl else 0.05
					delta_e := _snap_scalar(raw_d, step_s)
					_mesh_ed.face_extrude_delta = delta_e
					_apply_face_push_pull_delta(delta_e)

					act_tag := "EXTRUDE (+Out)" if delta_e >= 0 else "CARVE POCKET / TUNNEL (-In)"
					act_col := [4]f32{0.30, 1.0, 0.55, 1.0} if delta_e >= 0 else [4]f32{1.0, 0.45, 0.28, 1.0}
					_draw_3d_tracked_pill(
						ext_knob_w + _mesh_ed.face_extrude_axis_w * handles.world_per_pixels(ext_knob_w, 24),
						fmt.tprintf("%s: %+.2f m (Release to Commit, RMB = Cancel)", act_tag, delta_e),
						act_col,
					)

					if !f.input.down {
						_mesh_ed.face_extrude_dragging = false
						_ed.push_active = false
						_finish_poly_face_interactive_extrude(delta_e)
					}
				}
			}

			// 2. Cyan 3D Interactive Face Inset Knob (between face center and first corner vertex).
			// Skip on the same frame Gold Extrude ran/finished/cancelled and re-fetch `_mesh_ed.faces` live
			// so `_snapshot_restore` / `_carve_poly_prism_tunnel` can never leave `sel_f.verts` dangling!
			ins_v0_idx := -1
			if !extrude_handled && !_mesh_ed.face_extrude_dragging &&
			   _mesh_ed.selected_face >= 0 && _mesh_ed.selected_face < len(_mesh_ed.faces) {
				live_f := &_mesh_ed.faces[_mesh_ed.selected_face]
				if len(live_f.verts) > 0 && int(live_f.verts[0]) < len(wverts) {
					ins_v0_idx = int(live_f.verts[0])
				}
			}
			if ins_v0_idx >= 0 {
				v0_w := wverts[ins_v0_idx]
				ins_knob_w := linalg.lerp(fc_w, v0_w, 0.66)
				ins_hot := _mesh_ed.face_inset_dragging
				if !ins_hot && f.input.hovered {
					if px, ok := gizmos.helper_project_in(f.view, ins_knob_w); ok {
						if linalg.length2(px - mouse) <= 13.0 * 13.0 {
							ins_hot = true
							_mesh_ed.hover_any = true
						}
					}
				}
				ins_col := [4]f32{0.40, 1.0, 1.0, 1.0} if ins_hot else [4]f32{0.18, 0.88, 0.96, 0.92}
				gizmos.with_color(ins_col)
				gizmos.line(fc_w, ins_knob_w)
				gizmos.solid_sphere(ins_knob_w, handles.world_per_pixels(ins_knob_w, 6.5 if ins_hot else 5.0))
				if ins_hot && !_mesh_ed.face_inset_dragging {
					_draw_3d_tracked_pill(
						ins_knob_w + fn_w * handles.world_per_pixels(ins_knob_w, 20),
						"Drag Cyan Handle: Interactive Inset Face (I)",
						{0.25, 0.98, 1.0, 1.0},
					)
				}
				if !_mesh_ed.face_inset_dragging && ins_hot && f.input.clicked {
					handles.claim_mouse(true)
					if _mesh_ed.has_pre_extrude_snap do _snapshot_free(&_mesh_ed.pre_extrude_snap)
					_mesh_ed.pre_extrude_snap      = _snapshot_take()
					_mesh_ed.has_pre_extrude_snap  = true
					_mesh_ed.face_inset_dragging   = true
					_mesh_ed.face_inset_handle_pos = fc_w
					_mesh_ed.face_inset_start_dist = max(linalg.length(v0_w - fc_w), 0.10)
				}
				if _mesh_ed.face_inset_dragging {
					handles.claim_mouse(true)
					if im.IsMouseClicked(.Right) || _key_just_pressed(.ESCAPE, .Escape) {
						if _mesh_ed.has_pre_extrude_snap {
							_snapshot_restore(_mesh_ed.pre_extrude_snap, false)
							_snapshot_free(&_mesh_ed.pre_extrude_snap)
							_mesh_ed.has_pre_extrude_snap = false
							_mesh_ed.selected_face = sel_fi
							_rebuild_editable_mesh_gpu(commit = false)
						}
						_mesh_ed.face_inset_dragging = false
					} else {
						// Intersect mouse ray with face plane `(fc_w, fn_w)` to measure live inset ratio
						denom := linalg.dot(fn_w, f.ray.direction)
						cur_r := _mesh_ed.inset_amount
						if abs(denom) > 1e-4 {
							t_pl := linalg.dot(_mesh_ed.face_inset_handle_pos - f.ray.origin, fn_w) / denom
							hit_pl := f.ray.origin + f.ray.direction * t_pl
							dist_c := linalg.length(hit_pl - _mesh_ed.face_inset_handle_pos)
							cur_r = clamp(1.0 - (dist_c / _mesh_ed.face_inset_start_dist), 0.05, 0.85)
						}
						_mesh_ed.inset_amount = cur_r
						if _mesh_ed.has_pre_extrude_snap {
							_snapshot_restore(_mesh_ed.pre_extrude_snap, false)
							_mesh_ed.selected_face = sel_fi
							mesh_op_inset_selected_face(cur_r, commit = !f.input.down)
						}
						_draw_3d_tracked_pill(
							_mesh_ed.face_inset_handle_pos + fn_w * handles.world_per_pixels(_mesh_ed.face_inset_handle_pos, 26),
							fmt.tprintf("INSET FACE: %.0f%% (Release to Commit, RMB = Cancel)", cur_r * 100.0),
							{0.25, 0.98, 1.0, 1.0},
						)
						if !f.input.down {
							if _mesh_ed.has_pre_extrude_snap {
								_snapshot_free(&_mesh_ed.pre_extrude_snap)
								_mesh_ed.has_pre_extrude_snap = false
							}
							_mesh_ed.face_inset_dragging = false
						}
					}
				}
			}
		}
	}

	// ------------------------------------------- Gizmo (sub-object or pivot)
	active := make([dynamic]u32, 0, 32, context.temp_allocator)
	_collect_active_verts(&active)

	_MESH_SUB_GIZMO_ID   :: u64(0x4D45_5348_5355_4247)
	_MESH_PIVOT_GIZMO_ID :: u64(0x4D45_5348_5049_5654)

	if _mesh_ed.pivot_edit {
		// Pivot / Origin edit: move the object's origin, geometry & children stay put in the world
		start := _mesh_ed.pivot_drag_start if _mesh_ed.gizmo_dragging else tw.position
		pos := start
		d := handles.position_handle(_MESH_PIVOT_GIZMO_ID, &pos, quaternion128(1), gizmo_size(f.view, start), handles.PRIO_TOOL)
		if d.started {
			_mesh_ed.gizmo_dragging   = true
			_mesh_ed.pivot_drag_start = tw.position
			resize(&_mesh_ed.drag_orig_verts, len(_mesh_ed.verts))
			copy(_mesh_ed.drag_orig_verts[:], _mesh_ed.verts[:])
			clear(&_mesh_ed.pivot_children)
			if t := engine.pool_get(&w.transforms, engine.Handle(_mesh_ed.target_owner)); t != nil {
				for c in t.children {
					if engine.pool_valid(&w.transforms, c.handle) {
						ch := engine.Transform_Handle(c.handle)
						append(&_mesh_ed.pivot_children, Mesh_Child_Pos{ch, engine.transform_world(ch).position})
					}
				}
			}
		}
		if _mesh_ed.gizmo_dragging && (d.dragging || d.released) {
			delta := _apply_axis_lock(pos - _mesh_ed.pivot_drag_start)
			new_world := _mesh_ed.pivot_drag_start + delta
			local_off := _xf_vec(inv, delta)
			for i in 0 ..< min(len(_mesh_ed.verts), len(_mesh_ed.drag_orig_verts)) {
				_mesh_ed.verts[i] = _mesh_ed.drag_orig_verts[i] - local_off
			}
			engine.transform_set_world_position(_mesh_ed.target_owner, new_world)
			for k in _mesh_ed.pivot_children do engine.transform_set_world_position(k.tH, k.pos)
			_rebuild_editable_mesh_gpu(commit = d.released)
		}
		if _mesh_ed.gizmo_dragging && !d.dragging && !d.released {
			_mesh_ed.gizmo_dragging = false
			_rebuild_editable_mesh_gpu(commit = true)
		}
		if d.released do _mesh_ed.gizmo_dragging = false

		cur := engine.transform_world(_mesh_ed.target_owner).position
		gizmos.with_color({1.0, 0.45, 0.95, 1.0})
		gizmos.solid_sphere(cur, handles.world_per_pixels(cur, 7))
		_draw_3d_tracked_pill(cur + {0, handles.world_per_pixels(cur, 26), 0}, "PIVOT / ORIGIN EDIT (O to exit)", {1.0, 0.55, 0.95, 1.0})
	} else if len(active) > 0 && !_mesh_ed.show_cutter_box_gizmo && !_mesh_ed.face_extrude_dragging && !_mesh_ed.face_inset_dragging {
		pivot: [3]f32
		for vi in active do pivot += wverts[vi]
		pivot /= f32(len(active))
		if _mesh_ed.gizmo_dragging do pivot = _mesh_ed.gizmo_pivot_world

		// Compute Local / Face-Normal gizmo orientation quaternion when `_mesh_ed.local_gizmo_space` is active
		orient_q := quaternion128(1)
		if _mesh_ed.local_gizmo_space && _mesh_ed.axis_lock == .Free {
			if _mesh_ed.select_mode == .Face && _mesh_ed.selected_face >= 0 && _mesh_ed.selected_face < len(_mesh_ed.faces) {
				fn_l, _ := _face_normal_and_center(_mesh_ed.faces[_mesh_ed.selected_face])
				fn_w := linalg.normalize0(_xf_vec(normal_mat, fn_l))
				if linalg.length2(fn_w) > 0.5 {
					u_w, v_w := cad_csg.plane_tangent_basis(fn_w)
					orient_q = linalg.quaternion_from_matrix3_f32(matrix[3, 3]f32{
						u_w.x, v_w.x, fn_w.x,
						u_w.y, v_w.y, fn_w.y,
						u_w.z, v_w.z, fn_w.z,
					})
				}
			} else {
				orient_q = engine.quat_to_native(tw.rotation)
			}
		}

		// Infinite Blender-style axis constraint line through the pivot
		if _mesh_ed.axis_lock != .Free {
			ax_dir, ax_col, ax_name := _axis_lock_info()
			gizmos.with_color(ax_col)
			gizmos.line(pivot - ax_dir * 25.0, pivot + ax_dir * 25.0)
			_draw_3d_tracked_pill(pivot + {0, handles.world_per_pixels(pivot, 30), 0}, fmt.tprintf("LOCKED TO WORLD %s", ax_name), ax_col)
		}

		size := gizmo_size(f.view, pivot)
		d: handles.Drag
		switch _mesh_ed.xform_mode {
		case .Move:
			pos := pivot
			d = handles.position_handle(_MESH_SUB_GIZMO_ID, &pos, orient_q, size, handles.PRIO_TOOL)
			if d.started do _begin_sub_drag(pivot)
			if _mesh_ed.gizmo_dragging && (d.dragging || d.released) {
				delta := _apply_axis_lock(pos - _mesh_ed.gizmo_pivot_world)
				local_delta := _xf_vec(inv, delta)
				for vi in active {
					if int(vi) < len(_mesh_ed.drag_orig_verts) {
						_mesh_ed.verts[vi] = _mesh_ed.drag_orig_verts[vi] + local_delta
					}
				}
				_rebuild_editable_mesh_gpu(commit = d.released)
			}
		case .Rotate:
			if !_mesh_ed.gizmo_dragging do _mesh_ed.gizmo_rot = quaternion128(1)
			d = handles.rotation_handle(_MESH_SUB_GIZMO_ID, &_mesh_ed.gizmo_rot, pivot, size, false, handles.PRIO_TOOL)
			if d.started {
				_begin_sub_drag(pivot)
				_mesh_ed.gizmo_rot = quaternion128(1)
			}
			if _mesh_ed.gizmo_dragging && (d.dragging || d.released) {
				turn := _mesh_ed.gizmo_rot
				for vi in active {
					if int(vi) < len(_mesh_ed.drag_orig_verts) {
						wp := _xf_point(model, _mesh_ed.drag_orig_verts[vi])
						wp2 := pivot + linalg.quaternion128_mul_vector3(turn, wp - pivot)
						_mesh_ed.verts[vi] = _xf_point(inv, wp2)
					}
				}
				_rebuild_editable_mesh_gpu(commit = d.released)
			}
		case .Scale:
			if !_mesh_ed.gizmo_dragging do _mesh_ed.gizmo_scale = {1, 1, 1}
			d = handles.scale_handle(_MESH_SUB_GIZMO_ID, &_mesh_ed.gizmo_scale, pivot, orient_q, size, handles.PRIO_TOOL)
			if d.started {
				_begin_sub_drag(pivot)
				_mesh_ed.gizmo_scale = {1, 1, 1}
			}
			if _mesh_ed.gizmo_dragging && (d.dragging || d.released) {
				s := _mesh_ed.gizmo_scale
				switch _mesh_ed.axis_lock {
				case .Free:
				case .X: s = {s.x if s.x != 1 else (s.y if s.y != 1 else s.z), 1, 1}
				case .Y: s = {1, s.y if s.y != 1 else (s.x if s.x != 1 else s.z), 1}
				case .Z: s = {1, 1, s.z if s.z != 1 else (s.x if s.x != 1 else s.y)}
				}
				inv_orient := linalg.quaternion_inverse(orient_q)
				for vi in active {
					if int(vi) < len(_mesh_ed.drag_orig_verts) {
						wp := _xf_point(model, _mesh_ed.drag_orig_verts[vi])
						rel_local := linalg.quaternion128_mul_vector3(inv_orient, wp - pivot)
						wp_scaled := pivot + linalg.quaternion128_mul_vector3(orient_q, rel_local * s)
						_mesh_ed.verts[vi] = _xf_point(inv, wp_scaled)
					}
				}
				_rebuild_editable_mesh_gpu(commit = d.released)
			}
		}
		if _mesh_ed.gizmo_dragging && !d.dragging && !d.released {
			// Drag lost without a release frame (selection changed mid-drag): still record it
			_mesh_ed.gizmo_dragging = false
			_rebuild_editable_mesh_gpu(commit = true)
		}
		if d.released do _mesh_ed.gizmo_dragging = false
	}

	// ------------------------------------------- Click picking (when not on the gizmo)
	if f.input.clicked && f.input.hovered && !handles.consumes_mouse() && !busy_drag && !_mesh_ed.face_extrude_dragging && !_mesh_ed.face_inset_dragging && _mesh_ed.select_mode != .Object {
		_clear_active_op()
		multi_sel := f.input.shift || io.KeyCtrl || io.KeySuper || input.key_down(.LCTRL) || input.key_down(.RCTRL)
		switch _mesh_ed.select_mode {
		case .Vertex:
			if hov_vert >= 0 {
				if multi_sel {
					removed := false
					for sv, i in _mesh_ed.selected_verts {
						if int(sv) == hov_vert { ordered_remove(&_mesh_ed.selected_verts, i); removed = true; break }
					}
					if !removed do append(&_mesh_ed.selected_verts, u32(hov_vert))
				} else {
					clear(&_mesh_ed.selected_verts)
					append(&_mesh_ed.selected_verts, u32(hov_vert))
				}
			} else if !multi_sel {
				clear(&_mesh_ed.selected_verts)
			}
		case .Edge:
			if hov_edge_ok {
				_mesh_ed.selected_edge = hov_edge
				_mesh_ed.has_selected_edge = true
			} else if !multi_sel {
				_mesh_ed.has_selected_edge = false
			}
		case .Face:
			if hov_face >= 0 {
				if multi_sel {
					if _face_is_selected(hov_face) {
						if hov_face == _mesh_ed.selected_face {
							_mesh_ed.selected_face = pop(&_mesh_ed.sel_faces) if len(_mesh_ed.sel_faces) > 0 else -1
						} else {
							for sf, i in _mesh_ed.sel_faces do if sf == hov_face { ordered_remove(&_mesh_ed.sel_faces, i); break }
						}
					} else {
						if _mesh_ed.selected_face >= 0 do append(&_mesh_ed.sel_faces, _mesh_ed.selected_face)
						_mesh_ed.selected_face = hov_face
					}
				} else {
					clear(&_mesh_ed.sel_faces)
					_mesh_ed.selected_face = hov_face
				}
			} else if !multi_sel {
				clear(&_mesh_ed.sel_faces)
				_mesh_ed.selected_face = -1
			}
		case .Object:
		}
	}
}

@(private = "file")
_begin_sub_drag :: proc(pivot: [3]f32) {
	_mesh_ed.gizmo_dragging    = true
	_mesh_ed.gizmo_start_pos   = pivot
	_mesh_ed.gizmo_pivot_world = pivot
	resize(&_mesh_ed.drag_orig_verts, len(_mesh_ed.verts))
	copy(_mesh_ed.drag_orig_verts[:], _mesh_ed.verts[:])
}

@(private = "file")
_apply_axis_lock :: proc(delta: [3]f32) -> [3]f32 {
	switch _mesh_ed.axis_lock {
	case .Free: return delta
	case .X:    return {delta.x, 0, 0}
	case .Y:    return {0, delta.y, 0}
	case .Z:    return {0, 0, delta.z}
	}
	return delta
}

@(private = "file")
_axis_lock_info :: proc() -> (dir: [3]f32, col: [4]f32, name: string) {
	switch _mesh_ed.axis_lock {
	case .Free, .X: return {1, 0, 0}, {1.0, 0.25, 0.25, 0.95}, "X"
	case .Y:        return {0, 1, 0}, {0.25, 0.95, 0.35, 0.95}, "Y"
	case .Z:        return {0, 0, 1}, {0.30, 0.62, 1.0, 0.95}, "Z"
	}
	return {1, 0, 0}, {1, 1, 1, 1}, "X"
}

@(private = "file")
_screen_seg_dist :: proc(view: engine.Render_View, mouse: [2]f32, a, b: [3]f32) -> f32 {
	sa, oka := gizmos.helper_project_in(view, a)
	sb, okb := gizmos.helper_project_in(view, b)
	if !oka || !okb do return max(f32)
	ab := sb - sa
	t: f32 = 0
	if l2 := linalg.dot(ab, ab); l2 > 0 do t = clamp(linalg.dot(mouse - sa, ab) / l2, 0, 1)
	return linalg.length(mouse - (sa + ab * t))
}

@(private = "package")
_mesh_select_all :: proc() {
	switch _mesh_ed.select_mode {
	case .Vertex:
		clear(&_mesh_ed.selected_verts)
		for i in 0 ..< len(_mesh_ed.verts) do append(&_mesh_ed.selected_verts, u32(i))
	case .Edge:
		// Edges are single-select: switch to Vertex mode with everything selected
		_mesh_ed.select_mode = .Vertex
		_mesh_select_all()
	case .Face:
		clear(&_mesh_ed.sel_faces)
		_mesh_ed.selected_face = 0 if len(_mesh_ed.faces) > 0 else -1
		for i in 1 ..< len(_mesh_ed.faces) do append(&_mesh_ed.sel_faces, i)
	case .Object:
	}
}

// Viewport hint when CAD Mesh Editor is open but nothing editable is loaded
@(private = "file")
_draw_mesh_editor_hint :: proc() {
	w := engine.ctx_world()
	if w == nil do return
	sel := engine.inspector_active_selection()
	if sel == {} || !engine.pool_valid(&w.transforms, engine.Handle(sel)) do return
	msg := _mesh_ed.load_error if len(_mesh_ed.load_error) > 0 else "Mesh Editor: select a mesh object to edit its vertices / edges / faces"
	p := engine.transform_world(sel).position
	_draw_3d_tracked_pill(p + {0, handles.world_per_pixels(p, 40), 0}, msg, {1.0, 0.62, 0.30, 1.0})
}

// AutoCAD 3D Wireframe Cage interactive sketching (`_mesh_ed.wire_draw_mode`), in world space
@(private = "file")
_handle_wire_draw_mode :: proc(f: handles.Frame, model, inv: matrix[4, 4]f32, wverts: [][3]f32) {
	_mesh_ed.hover_any = true // wireframe drawing owns every viewport click
	wp_pt, _, wp_ok := _raycast_workplane(f.ray)
	local_pt := _xf_point(inv, wp_pt) if wp_ok else [3]f32{0, 0, 0}
	if _mesh_ed.wire_last_vert >= 0 && _mesh_ed.wire_last_vert < len(_mesh_ed.verts) && _mesh_ed.axis_lock != .Free {
		last_v := _mesh_ed.verts[_mesh_ed.wire_last_vert]
		switch _mesh_ed.axis_lock {
		case .Free:
		case .X: local_pt = {local_pt.x, last_v.y, last_v.z}
		case .Y: local_pt = {last_v.x, local_pt.y, last_v.z}
		case .Z: local_pt = {last_v.x, last_v.y, local_pt.z}
		}
	}
	// Snap onto an existing vertex to close a wireframe loop
	snap_vi := -1
	for wp, vi in wverts {
		if px, ok := gizmos.helper_project_in(f.view, wp); ok {
			if linalg.length2(px - f.input.mouse) < 18.0 * 18.0 {
				snap_vi = vi
				local_pt = _mesh_ed.verts[vi]
				break
			}
		}
	}
	cursor_w := _xf_point(model, local_pt)
	gizmos.with_color({1.0, 0.90, 0.25, 1.0})
	gizmos.solid_sphere(cursor_w, handles.world_per_pixels(cursor_w, 6))
	if _mesh_ed.wire_last_vert >= 0 && _mesh_ed.wire_last_vert < len(wverts) {
		gizmos.line(wverts[_mesh_ed.wire_last_vert], cursor_w)
	}
	_draw_3d_tracked_pill(cursor_w + {0, handles.world_per_pixels(cursor_w, 24), 0}, "3D Wireframe: Click = Add Point (RMB = End Chain, X/Y/Z = Lock Axis)", {0.25, 0.98, 0.78, 1.0})

	if im.IsMouseClicked(.Right) && f.input.hovered {
		_mesh_ed.wire_last_vert = -1
	}
	if f.input.clicked && f.input.hovered {
		handles.claim_mouse(true)
		prev := context.allocator
		context.allocator = runtime.default_allocator()
		defer context.allocator = prev

		new_vi: u32
		if snap_vi >= 0 {
			new_vi = u32(snap_vi)
		} else {
			new_vi = u32(len(_mesh_ed.verts))
			append(&_mesh_ed.verts, local_pt)
		}
		if _mesh_ed.wire_last_vert >= 0 && _mesh_ed.wire_last_vert < len(_mesh_ed.verts) {
			_add_wire_edge(u32(_mesh_ed.wire_last_vert), new_vi)
		}
		if _mesh_ed.wire_mirror_x && abs(local_pt.x) > 0.05 && snap_vi < 0 {
			mir_vi := u32(len(_mesh_ed.verts))
			append(&_mesh_ed.verts, [3]f32{-local_pt.x, local_pt.y, local_pt.z})
			_add_wire_edge(new_vi, mir_vi)
		}
		_mesh_ed.wire_last_vert = int(new_vi)
		_history_commit()
	}
}
