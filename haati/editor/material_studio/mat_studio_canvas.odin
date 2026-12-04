package material_studio

import "core:fmt"
import "core:math"
import "core:path/filepath"
import "core:strings"
import im "haati:external/odin-imgui"
import gfx "haati:engine/gfx"
import icons "haati:editor/icons"
import thm "haati:editor/theme"
import engine "haati:engine"
import cad_csg "haati:packages/cad_csg"
import widgets "haati:editor/widgets"
import nc "haati:editor/node_canvas"

// ─────────────────────────────────────────────────────────────────────────────
// MATERIAL STUDIO INTERACTIVE NODE GRAPH CANVAS (POWERED BY SHARED `node_canvas`)
// ─────────────────────────────────────────────────────────────────────────────

@(private = "file") _mg_tex_node_search_buf: [128]u8
@(private = "file") _mg_add_node_search_buf: [128]u8

@(private)
_mg_combo_search :: proc(buf: []u8, id: cstring, hint: cstring) -> []string {
	appearing := im.IsWindowAppearing()
	if appearing {
		for &b in buf do b = 0
	}
	sr := widgets.search_bar(buf, widgets.Search_Bar_Opts{
		id         = id,
		hint       = hint,
		mode       = .Popup,
		width      = 260,
		auto_focus = appearing,
	})
	if sr.escape_close {
		im.CloseCurrentPopup()
	}
	im.Separator()
	return widgets.search_terms(sr.query)
}

@(private = "file")
_auto_wire_pin_drop_node :: proc(new_id: i32) {
	if !_mat_graph.pin_drop_active || new_id <= 0 do return
	defer _mat_graph.pin_drop_active = false
	new_n := _find_mat_node(new_id)
	if new_n == nil || new_n.kind == .Comment_Box do return
	if !_mat_graph.pin_drop_from_input {
		if new_n.kind != .Color_Constant && new_n.kind != .Scalar_Constant &&
		   !(new_n.kind == .Named_Param && new_n.param_type != .Bool_Switch) {
			new_n.in_node_id[0]     = _mat_graph.pin_drop_node_id
			new_n.in_src_out_pin[0] = u8(clamp(_mat_graph.pin_drop_pin_idx, 0, 5))
		}
	} else if new_n.kind != .Material_Output {
		if dst := _find_mat_node(_mat_graph.pin_drop_node_id); dst != nil &&
		   _mat_graph.pin_drop_pin_idx >= 0 && _mat_graph.pin_drop_pin_idx < MAT_MAX_IN_PINS {
			dst.in_node_id[_mat_graph.pin_drop_pin_idx]     = new_id
			dst.in_src_out_pin[_mat_graph.pin_drop_pin_idx] = 0
		}
	}
	_mat_graph.preview_dirty = true
}

@(private = "file")
_draw_add_mat_node_menu_items :: proc(spawn_pos: [2]f32, auto_wire_pin_drop := false) -> bool {
	terms := _mg_combo_search(_mg_add_node_search_buf[:], "##MgAddNodeSearch", "Search nodes (Multiply, Lerp, Texture, UV, Fresnel...)")
	enter_hit := im.IsKeyPressed(.Enter, false) || im.IsKeyPressed(.KeypadEnter, false)
	spawned_any := false

	_Mat_Palette_Item :: struct {
		label:       cstring,
		search_text: string,
		kind:        Mat_Graph_Node_Kind,
		has_op:      bool,
		op:          Mat_Graph_Blend_Op,
		has_swiz:    bool,
		swiz:        Mat_Graph_Swizzle,
		ptype:       Mat_Graph_Param_Type,
		is_comment:  bool,
	}

	items := [?]_Mat_Palette_Item{
		{"Multiply (A * B)",            "multiply math blend mul a*b product",               .Math_Blend,      true, .Multiply,  false, .RGBA, .Float_Param, false},
		{"Add (A + B)",                 "add math blend sum plus a+b",                       .Math_Blend,      true, .Add,       false, .RGBA, .Float_Param, false},
		{"Subtract (A - B)",            "subtract math blend sub minus diff",                .Math_Blend,      true, .Subtract,  false, .RGBA, .Float_Param, false},
		{"Divide (A / B)",              "divide math blend div quotient",                    .Math_Blend,      true, .Divide,    false, .RGBA, .Float_Param, false},
		{"Lerp / Mix (Alpha Blend)",    "lerp mix blend interpolate alpha",                  .Math_Blend,      true, .Lerp_Mix,  false, .RGBA, .Float_Param, false},
		{"OneMinus (1 - A)",            "oneminus one minus invert 1-a complement",          .Math_Blend,      true, .One_Minus, false, .RGBA, .Float_Param, false},
		{"Power (A ^ Exp)",             "power pow exponent gamma",                          .Math_Blend,      true, .Power,     false, .RGBA, .Float_Param, false},
		{"Overlay Blend",               "overlay blend contrast",                            .Math_Blend,      true, .Overlay,   false, .RGBA, .Float_Param, false},
		{"Screen Blend",                "screen lighten blend glow",                         .Math_Blend,      true, .Screen,    false, .RGBA, .Float_Param, false},
		{"Min (A, B)",                  "min minimum darken clamp",                          .Math_Blend,      true, .Min_Val,   false, .RGBA, .Float_Param, false},
		{"Max (A, B)",                  "max maximum lighten clamp",                         .Math_Blend,      true, .Max_Val,   false, .RGBA, .Float_Param, false},
		{"Texture Sample (.png/.jpg)",  "texture sample image diffuse albedo map",           .Texture_Sample,  false, .Multiply, false, .RGBA, .Float_Param, false},
		{"UV Coordinates / Panner",     "uv panner coordinates tile offset rotate",          .UV_Panner,       false, .Multiply, false, .RGBA, .Float_Param, false},
		{"Procedural Pattern",          "procedural pattern brick concrete glass ice voronoi", .Proc_Pattern,  false, .Multiply, false, .RGBA, .Float_Param, false},
		{"Channel Mask / Adjust",       "channel mask swizzle r g b a contrast bright",      .Channel_Adjust,  false, .Multiply, false, .RGBA, .Float_Param, false},
		{"Invert Color (1 - RGB)",      "invert negative rgb mask",                          .Channel_Adjust,  false, .Multiply, true,  .Invert_RGB, .Float_Param, false},
		{"Fresnel (Halo Rim Glow)",     "fresnel rim halo edge glow",                        .Fresnel_Halo,    false, .Multiply, false, .RGBA, .Float_Param, false},
		{"Bump / Normal Map",           "bump normal relief height",                         .Bump_Normal,     false, .Multiply, false, .RGBA, .Float_Param, false},
		{"BumpOffset (Parallax Depth)", "bumpoffset parallax depth height",                  .Bump_Offset,     false, .Multiply, false, .RGBA, .Float_Param, false},
		{"Scalar / Float Constant",     "scalar float constant number value",                .Scalar_Constant, false, .Multiply, false, .RGBA, .Float_Param, false},
		{"Color / Vector4 Constant",    "color vec4 rgba constant tint",                     .Color_Constant,  false, .Multiply, false, .RGBA, .Float_Param, false},
		{"Param: Float (Scalar)",       "parameter float scalar uniform",                    .Named_Param,     false, .Multiply, false, .RGBA, .Float_Param, false},
		{"Param: Bool / Switch",        "parameter bool switch branch toggle",               .Named_Param,     false, .Multiply, false, .RGBA, .Bool_Switch, false},
		{"Param: Vector2 (UV)",         "parameter vector2 vec2 uv uniform",                 .Named_Param,     false, .Multiply, false, .RGBA, .Vec2_Param,  false},
		{"Param: Vector3 (RGB)",        "parameter vector3 vec3 rgb uniform",                .Named_Param,     false, .Multiply, false, .RGBA, .Vec3_Param,  false},
		{"Param: Vector4 (Color)",      "parameter vector4 vec4 color rgba uniform",         .Named_Param,     false, .Multiply, false, .RGBA, .Vec4_Param,  false},
		{"Comment Box / Group (C)",     "comment box group frame organize",                  .Comment_Box,     false, .Multiply, false, .RGBA, .Float_Param, true},
	}

	_spawn_entry := proc(it: _Mat_Palette_Item, spawn_pos: [2]f32, auto_wire: bool) {
		_mat_graph_push_undo()
		nid: i32 = 0
		if it.is_comment {
			nid = _spawn_comment_box_for_selection(spawn_pos)
		} else {
			nid = _spawn_mat_graph_node(it.kind, spawn_pos, "", it.ptype)
			if nn := _find_mat_node(nid); nn != nil {
				if it.has_op do nn.blend_op = it.op
				if it.has_swiz do nn.swizzle = it.swiz
			}
		}
		if auto_wire {
			_auto_wire_pin_drop_node(nid)
		}
		_clear_mat_selection()
		_set_mat_node_selected(nid, true)
		_ = _save_mat_graph_to_connected_mat(force_bake = false)
		_record_overwatch(fmt.tprintf("Spawned node '%s' (%d)", string(it.label), nid))
	}

	shown := 0
	for it in items {
		if len(terms) > 0 && !widgets.search_match(it.search_text, terms) do continue
		shown += 1
		pick := im.MenuItem(it.label)
		if !pick && enter_hit && shown == 1 && !spawned_any {
			pick = true
			im.CloseCurrentPopup()
		}
		if pick {
			_spawn_entry(it, spawn_pos, auto_wire_pin_drop)
			spawned_any = true
			break
		}
	}
	if shown == 0 {
		im.TextDisabled("No matching material nodes.")
	}
	return spawned_any
}

@(private)
_draw_visual_material_node_graph_tab :: proc() {
	_ensure_mat_graph_init()
	_flush_pending_material_disk_write()

	active_mat_path := ""
	if _active_mat_path_len > 0 {
		active_mat_path = string(_active_mat_path_buf[:_active_mat_path_len])
	}

	_mat_sandbox_tick()
	_, cached := engine.texture_load(_mat_graph.preview_guid)
	if _mat_graph.preview_dirty || (!cached && !_mat_graph.preview_uploaded) {
		_mat_graph.preview_dirty = false
		pixels := _eval_mat_graph_pixels(128, 128, context.temp_allocator)
		engine.texture_queue_procedural_upsert(_mat_graph.preview_guid, pixels, 128, 128)
		_mat_graph.preview_uploaded = true
	}

	pal := thm.palette()
	btn_primary := pal.accent
	btn_subtle  := pal.bg_elevated
	btn_save    := thm.lerp_col(pal.bg_elevated, pal.status_success, pal.is_light ? 0.35 : 0.48)
	btn_compile := thm.lerp_col(pal.bg_elevated, pal.status_info, pal.is_light ? 0.35 : 0.50)

	// Top Action Bar for the Visual Node Graph
	im.PushStyleColorImVec4(.Button, btn_primary)
	if im.Button("+ Add Node...") {
		_mat_graph.ctx_spawn_pos = {240.0 - _mat_graph.cv.pan.x, 120.0 - _mat_graph.cv.pan.y}
		im.OpenPopup("##AddMatNodeTopPopup")
	}
	im.PopStyleColor(1)
	if im.BeginPopup("##AddMatNodeTopPopup") {
		_draw_add_mat_node_menu_items(_mat_graph.ctx_spawn_pos)
		im.EndPopup()
	}

	im.SameLine()
	im.PushStyleColorImVec4(.Button, btn_subtle)
	if im.SmallButton("+ Comment (C)") {
		_mat_graph_push_undo()
		cid := _spawn_comment_box_for_selection({200.0 - _mat_graph.cv.pan.x, 90.0 - _mat_graph.cv.pan.y})
		_record_overwatch(fmt.tprintf("Added Comment Box (%d)", cid))
	}
	im.PopStyleColor(1)
	if im.IsItemHovered() {
		widgets.tooltip_unchecked("Spawns a resizable Comment Box (wraps currently selected nodes if any!). Dragging a Comment Box moves all nodes inside it.")
	}

	im.SameLine()
	nc.draw_wire_style_combo("##MatWireStyle", 168.0)

	_frame_all_mat_nodes :: proc() {
		if len(_mat_graph.nodes) == 0 do return
		min_p := [2]f32{ 1e9,  1e9}
		max_p := [2]f32{-1e9, -1e9}
		for n in _mat_graph.nodes {
			if n.kind == .Comment_Box do continue
			csz := _mat_node_card_size(n)
			min_p.x = min(min_p.x, n.pos.x)
			min_p.y = min(min_p.y, n.pos.y)
			max_p.x = max(max_p.x, n.pos.x + csz.x)
			max_p.y = max(max_p.y, n.pos.y + csz.y)
		}
		if min_p.x > max_p.x do return
		span := max_p - min_p
		avail := _mat_graph.cv.size
		if avail.x < 60 do avail.x = 640
		if avail.y < 60 do avail.y = 400
		zx := (avail.x - 80.0) / max(span.x, 120.0)
		zy := (avail.y - 80.0) / max(span.y, 120.0)
		nz := clamp(min(zx, zy), 0.35, 1.35)
		center := (min_p + max_p) * 0.5
		_mat_graph.cv.zoom = nz
		_mat_graph.cv.pan  = (avail * 0.5) / nz - center
	}

	im.SameLine()
	if im.SmallButton("Frame All (F)") {
		_frame_all_mat_nodes()
	}
	im.SameLine()
	if im.SmallButton("Reset View") {
		_mat_graph.cv.pan  = {0, 0}
		_mat_graph.cv.zoom = 1.0
	}
	im.SameLine()
	if im.SmallButton("Reset Graph") {
		_mat_graph_push_undo()
		if len(active_mat_path) > 0 {
			_reset_default_mat_graph()
			_ = _connect_material_editor_to_mat(active_mat_path)
		} else {
			_reset_default_mat_graph()
		}
		_record_overwatch("Reset material graph to default")
	}
	im.SameLine()
	im.PushStyleColorImVec4(.Button, btn_save)
	if im.Button(fmt.ctprintf("%s  Save / Apply Graph to %s", icons.ICON_MD_SAVE, filepath.base(active_mat_path) if len(active_mat_path) > 0 else ".mat")) {
		_ = _save_mat_graph_to_connected_mat(force_bake = true)
	}
	im.PopStyleColor(1)

	im.SameLine()
	im.PushStyleColorImVec4(.Button, btn_compile)
	if im.Button("Compile Graph to .glsl") {
		_ = _compile_mat_graph_to_glsl_shader()
	}
	im.PopStyleColor(1)
	if im.IsItemHovered() {
		widgets.tooltip_unchecked("Generates a full recursive #version 450 PBR + DDGI + HDR Emissive fragment shader in assets/shaders/, validated through the Asset Pipeline toolchain before hot-swapping!")
	}

	zm_disp := _mat_graph.cv.zoom > 0 ? _mat_graph.cv.zoom : 1.0
	im.TextDisabledUnformatted(fmt.ctprintf("Zoom: %.0f%%  |  Empty Drag=Box Select  |  F=Frame All  |  C=Comment Box  |  Ctrl+Drag Pin=Move Wire  |  Alt+Click Pin=Disconnect", zm_disp * 100.0))

	if _mat_graph.status_len > 0 {
		status_txt := string(_mat_graph.status_buf[:_mat_graph.status_len])
		status_col := pal.status_success
		if strings.contains(status_txt, "error") || strings.contains(status_txt, "REJECTED") || strings.contains(status_txt, "blocked") {
			status_col = pal.status_error
		} else if strings.contains(status_txt, "Compiling") || strings.contains(status_txt, "no .mat") {
			status_col = pal.status_warning
		}
		im.TextColoredUnformatted(status_col, cstring(&_mat_graph.status_buf[0]))
	}

	// Interactive Node Graph Canvas via Centralized `nc.Node_Canvas`
	if !nc.canvas_begin(&_mat_graph.cv, "##MatNodeGraphCanvas") {
		return
	}
	canvas_p0      := _mat_graph.cv.origin
	canvas_sz      := _mat_graph.cv.size
	dl             := im.GetWindowDrawList()
	io             := im.GetIO()
	canvas_hovered := im.IsWindowHovered(im.HoveredFlags_ChildWindows)
	zm             := _mat_graph.cv.zoom > 0 ? _mat_graph.cv.zoom : 1.0

	node_screen_pos :: proc(n: Mat_Graph_Node) -> im.Vec2 {
		return nc.canvas_to_screen(&_mat_graph.cv, {n.pos.x, n.pos.y})
	}
	node_out_pin_count :: proc(n: Mat_Graph_Node) -> int {
		if n.kind == .Material_Output || n.kind == .Comment_Box do return 0
		if n.kind == .Texture_Sample  do return 6
		return 1
	}
	node_out_pin_label :: proc(n: Mat_Graph_Node, out_idx: int) -> cstring {
		if n.kind == .Texture_Sample {
			switch out_idx {
			case 0: return "RGBA (All)"
			case 1: return "RGB (No Alpha, A=1)"
			case 2: return "R (Red / AO)"
			case 3: return "G (Green / Roughness)"
			case 4: return "B (Blue / Metallic)"
			case 5: return "A (Alpha Mask)"
			}
		}
		return "Output"
	}
	node_out_pin_short_tag :: proc(out_idx: int) -> cstring {
		switch out_idx {
		case 0: return "RGBA"
		case 1: return "RGB"
		case 2: return "R"
		case 3: return "G"
		case 4: return "B"
		case 5: return "A"
		}
		return "Out"
	}
	node_out_pin_color :: proc(n: Mat_Graph_Node, out_idx: int, pal: thm.Theme_Palette) -> im.Vec4 {
		if n.kind == .Texture_Sample {
			switch out_idx {
			case 0: return pal.text_primary
			case 1: return pal.status_info
			case 2: return pal.axis_x
			case 3: return pal.axis_y
			case 4: return pal.axis_z
			case 5: return pal.text_secondary
			}
		}
		return pal.status_success
	}
	node_out_pin_screen :: proc(n: Mat_Graph_Node, out_idx: int) -> im.Vec2 {
		sp := node_screen_pos(n)
		sz := _mat_node_card_size(n) * _mat_graph.cv.zoom
		if n.kind == .Texture_Sample {
			y_off: f32 = 38.0 + f32(clamp(out_idx, 0, 5)) * 28.0
			return {sp.x + sz.x, sp.y + y_off * _mat_graph.cv.zoom}
		}
		return {sp.x + sz.x, sp.y + sz.y * 0.5}
	}
	node_in_pin_screen :: proc(n: Mat_Graph_Node, pin_idx: int) -> im.Vec2 {
		sp := node_screen_pos(n)
		if n.kind == .Material_Output {
			return {sp.x, sp.y + (38.0 + f32(pin_idx) * 23.0) * _mat_graph.cv.zoom}
		}
		y_off: f32 = 46.0 + f32(pin_idx) * 32.0
		return {sp.x, sp.y + y_off * _mat_graph.cv.zoom}
	}
	node_in_pin_short_label :: proc(n: Mat_Graph_Node, pin_idx: int) -> cstring {
		switch n.kind {
		case .Material_Output:
			switch pin_idx {
			case 0: return "Base Color"
			case 1: return "Metallic"
			case 2: return "Roughness"
			case 3: return "Normal"
			case 4: return "Emissive"
			case 5: return "Emis Power"
			case 6: return "AO"
			case 7: return "Opacity"
			}
		case .Math_Blend:
			switch pin_idx {
			case 0: return "A"
			case 1: return "B"
			case 2: return "F"
			}
		case .Named_Param:
			return "T" if pin_idx == 0 else "F"
		case .Bump_Offset:
			return "UV" if pin_idx == 0 else "H"
		case .Bump_Normal:
			return "H" if pin_idx == 0 else "Col"
		case .Fresnel_Halo:
			return "N" if pin_idx == 0 else "Col"
		case .UV_Panner, .Texture_Sample, .Proc_Pattern, .Channel_Adjust, .Color_Constant, .Scalar_Constant, .Comment_Box:
			return ""
		}
		return ""
	}
	node_in_pin_label :: proc(n: Mat_Graph_Node, pin_idx: int) -> cstring {
		switch n.kind {
		case .UV_Panner, .Texture_Sample, .Proc_Pattern:
			return "UV Coords"
		case .Math_Blend:
			if pin_idx == 0 do return "In A"
			if pin_idx == 1 do return "In B"
			return "Factor / Alpha"
		case .Channel_Adjust:
			return "RGBA In"
		case .Material_Output:
			switch pin_idx {
			case 0: return "Base Color (Albedo RGB)"
			case 1: return "Metallic (0=Dielectric .. 1=Metal)"
			case 2: return "Roughness (0.04=Mirror .. 1=Matte)"
			case 3: return "Normal (Tangent-Space Normal Map)"
			case 4: return "Emissive (HDR Self-Lit Color)"
			case 5: return "Emissive Power (HDR Intensity > 1 Blooms)"
			case 6: return "Ambient Occlusion (0=Crevice .. 1=Open)"
			case 7: return "Opacity / Alpha Cutoff"
			}
			return "Base Color"
		case .Named_Param:
			return "True Branch (A)" if pin_idx == 0 else "False Branch (B)"
		case .Bump_Offset:
			return "UV Coords" if pin_idx == 0 else "Height Map (Depth)"
		case .Bump_Normal:
			return "Height / Bump Map" if pin_idx == 0 else "Base Color (Optional)"
		case .Fresnel_Halo:
			return "Normal Perturb" if pin_idx == 0 else "Base Color (Optional)"
		case .Color_Constant, .Scalar_Constant, .Comment_Box:
			return "In"
		}
		return "Input"
	}

	// Magnetic Pin Hit-Testing
	auto_sync_to_mat := false
	pin_click_radius := max(11.5 * zm, 8.5)
	snap_radius      := max(20.0 * zm, 14.0)
	hover_in_node_id : i32 = 0
	hover_in_pin_idx : int = -1
	hover_in_dist2   : f32 = pin_click_radius * pin_click_radius
	hover_out_node_id: i32 = 0
	hover_out_pin_idx: int = 0
	hover_out_dist2  : f32 = pin_click_radius * pin_click_radius

	if canvas_hovered && !im.IsAnyItemActive() {
		for n in _mat_graph.nodes {
			p_cnt := _mat_node_in_pin_count(n)
			for pi in 0 ..< p_cnt {
				p_in := node_in_pin_screen(n, pi)
				dx   := io.MousePos.x - p_in.x
				dy   := io.MousePos.y - p_in.y
				d2   := dx * dx + dy * dy
				if d2 < hover_in_dist2 {
					hover_in_dist2   = d2
					hover_in_node_id = n.id
					hover_in_pin_idx = pi
				}
			}
			out_cnt := node_out_pin_count(n)
			for oi in 0 ..< out_cnt {
				p_out := node_out_pin_screen(n, oi)
				dx    := io.MousePos.x - p_out.x
				dy    := io.MousePos.y - p_out.y
				d2    := dx * dx + dy * dy
				if d2 < hover_out_dist2 {
					hover_out_dist2   = d2
					hover_out_node_id = n.id
					hover_out_pin_idx = oi
				}
			}
		}
		if hover_in_node_id > 0 && hover_out_node_id > 0 {
			if hover_in_dist2 <= hover_out_dist2 {
				hover_out_node_id = 0
			} else {
				hover_in_node_id = 0
				hover_in_pin_idx = -1
			}
		}
	}

	// Pin Click / Disconnect / Ctrl+Drag Wire Move
	if canvas_hovered && !_mat_graph.wire_dragging {
		if hover_in_node_id > 0 && hover_in_pin_idx >= 0 {
			if hn := _find_mat_node(hover_in_node_id); hn != nil {
				p_lbl := node_in_pin_label(hn^, hover_in_pin_idx)
				widgets.tooltip_unchecked(fmt.ctprintf(
					"%s (Pin %d)\n• Drag from or to this pin to connect\n• Ctrl + Drag to move existing wire to another pin\n• Alt + Click (or Right-Click) to disconnect",
					p_lbl, hover_in_pin_idx + 1,
				))
				if im.IsMouseClicked(.Right) || (im.IsMouseClicked(.Left) && io.KeyAlt) {
					_mat_graph_push_undo()
					hn.in_node_id[hover_in_pin_idx]     = 0
					hn.in_src_out_pin[hover_in_pin_idx] = 0
					_mat_graph.preview_dirty = true
					auto_sync_to_mat         = true
					_set_mat_graph_status(fmt.tprintf("Disconnected %s.", p_lbl))
				} else if im.IsMouseClicked(.Left) {
					if io.KeyCtrl && hn.in_node_id[hover_in_pin_idx] > 0 {
						_mat_graph_push_undo()
						orig_src := hn.in_node_id[hover_in_pin_idx]
						orig_out := int(hn.in_src_out_pin[hover_in_pin_idx])
						hn.in_node_id[hover_in_pin_idx]     = 0
						hn.in_src_out_pin[hover_in_pin_idx] = 0
						_mat_graph.wire_dragging            = true
						_mat_graph.wire_drag_from_input     = false
						_mat_graph.wire_from_node_id        = orig_src
						_mat_graph.wire_from_out_pin        = orig_out
						_mat_graph.wire_drag_start_pos      = {io.MousePos.x, io.MousePos.y}
						_mat_graph.preview_dirty            = true
						auto_sync_to_mat                    = true
						_set_mat_graph_status("Moving wire connection (drop on any Input pin)...")
					} else {
						_mat_graph.wire_dragging        = true
						_mat_graph.wire_drag_from_input = true
						_mat_graph.wire_to_node_id      = hn.id
						_mat_graph.wire_to_pin_idx      = hover_in_pin_idx
						_mat_graph.wire_drag_start_pos  = {io.MousePos.x, io.MousePos.y}
					}
				}
			}
		} else if hover_out_node_id > 0 {
			if hn := _find_mat_node(hover_out_node_id); hn != nil {
				out_lbl := node_out_pin_label(hn^, hover_out_pin_idx)
				widgets.tooltip_unchecked(fmt.ctprintf(
					"Output Pin: %s\n• Drag to any Input Pin to connect\n• Ctrl + Drag to move outgoing wire to another Output Pin\n• Alt + Click (or Right-Click) to disconnect wires from this pin",
					out_lbl,
				))
				if im.IsMouseClicked(.Right) || (im.IsMouseClicked(.Left) && io.KeyAlt) {
					_mat_graph_push_undo()
					for &other in _mat_graph.nodes {
						for k in 0 ..< MAT_MAX_IN_PINS {
							if other.in_node_id[k] == hn.id && int(other.in_src_out_pin[k]) == hover_out_pin_idx {
								other.in_node_id[k]     = 0
								other.in_src_out_pin[k] = 0
							}
						}
					}
					_mat_graph.preview_dirty = true
					auto_sync_to_mat         = true
					_set_mat_graph_status(fmt.tprintf("Disconnected wires from %s.", out_lbl))
				} else if im.IsMouseClicked(.Left) {
					moved_existing := false
					if io.KeyCtrl {
						outer_move: for &other in _mat_graph.nodes {
							for k in 0 ..< MAT_MAX_IN_PINS {
								if other.in_node_id[k] == hn.id && int(other.in_src_out_pin[k]) == hover_out_pin_idx {
									_mat_graph_push_undo()
									other.in_node_id[k]              = 0
									other.in_src_out_pin[k]          = 0
									_mat_graph.wire_dragging         = true
									_mat_graph.wire_drag_from_input  = true
									_mat_graph.wire_to_node_id       = other.id
									_mat_graph.wire_to_pin_idx       = k
									_mat_graph.wire_drag_start_pos   = {io.MousePos.x, io.MousePos.y}
									_mat_graph.preview_dirty         = true
									auto_sync_to_mat                 = true
									_set_mat_graph_status("Moving wire to a new Output pin...")
									moved_existing                   = true
									break outer_move
								}
							}
						}
					}
					if !moved_existing {
						_mat_graph.wire_dragging        = true
						_mat_graph.wire_drag_from_input = false
						_mat_graph.wire_from_node_id    = hn.id
						_mat_graph.wire_from_out_pin    = hover_out_pin_idx
						_mat_graph.wire_drag_start_pos  = {io.MousePos.x, io.MousePos.y}
					}
				}
			}
		}
	}

	// Magnetic Snap Target Selection
	snap_target_node_id : i32 = 0
	snap_target_pin_idx : int = -1
	snap_target_pos     : im.Vec2 = io.MousePos
	has_snap_target     := false

	if _mat_graph.wire_dragging {
		if !_mat_graph.wire_drag_from_input {
			best_d2 := (snap_radius * 1.35) * (snap_radius * 1.35)
			for n in _mat_graph.nodes {
				if n.id == _mat_graph.wire_from_node_id do continue
				if _mat_graph_would_create_cycle(_mat_graph.wire_from_node_id, n.id) do continue
				p_cnt := _mat_node_in_pin_count(n)
				for pi in 0 ..< p_cnt {
					p_in := node_in_pin_screen(n, pi)
					dx   := io.MousePos.x - p_in.x
					dy   := io.MousePos.y - p_in.y
					d2   := dx * dx + dy * dy
					if d2 < best_d2 {
						best_d2             = d2
						snap_target_node_id = n.id
						snap_target_pin_idx = pi
						snap_target_pos     = p_in
						has_snap_target     = true
					}
				}
			}
			if !has_snap_target {
				for n in _mat_graph.nodes {
					if n.id == _mat_graph.wire_from_node_id do continue
					if _mat_graph_would_create_cycle(_mat_graph.wire_from_node_id, n.id) do continue
					p_cnt := _mat_node_in_pin_count(n)
					if p_cnt <= 0 do continue
					sp  := node_screen_pos(n)
					bsz := _mat_node_card_size(n) * zm
					if io.MousePos.x >= sp.x - 10.0 && io.MousePos.x <= sp.x + bsz.x + 10.0 &&
					   io.MousePos.y >= sp.y && io.MousePos.y <= sp.y + bsz.y {
						best_pi := 0
						best_py := f32(1e9)
						for pi in 0 ..< p_cnt {
							p_in := node_in_pin_screen(n, pi)
							dy   := abs(io.MousePos.y - p_in.y)
							if dy < best_py {
								best_py = dy
								best_pi = pi
							}
						}
						snap_target_node_id = n.id
						snap_target_pin_idx = best_pi
						snap_target_pos     = node_in_pin_screen(n, best_pi)
						has_snap_target     = true
						break
					}
				}
			}
		} else {
			best_d2 := (snap_radius * 1.35) * (snap_radius * 1.35)
			for n in _mat_graph.nodes {
				if n.id == _mat_graph.wire_to_node_id || n.kind == .Material_Output do continue
				if _mat_graph_would_create_cycle(n.id, _mat_graph.wire_to_node_id) do continue
				out_cnt := node_out_pin_count(n)
				for oi in 0 ..< out_cnt {
					p_out := node_out_pin_screen(n, oi)
					dx    := io.MousePos.x - p_out.x
					dy    := io.MousePos.y - p_out.y
					d2    := dx * dx + dy * dy
					if d2 < best_d2 {
						best_d2             = d2
						snap_target_node_id = n.id
						snap_target_pin_idx = oi
						snap_target_pos     = p_out
						has_snap_target     = true
					}
				}
			}
			if !has_snap_target {
				for n in _mat_graph.nodes {
					if n.id == _mat_graph.wire_to_node_id || n.kind == .Material_Output do continue
					if _mat_graph_would_create_cycle(n.id, _mat_graph.wire_to_node_id) do continue
					out_cnt := node_out_pin_count(n)
					if out_cnt <= 0 do continue
					sp  := node_screen_pos(n)
					bsz := _mat_node_card_size(n) * zm
					if io.MousePos.x >= sp.x - 10.0 && io.MousePos.x <= sp.x + bsz.x + 10.0 &&
					   io.MousePos.y >= sp.y && io.MousePos.y <= sp.y + bsz.y {
						best_oi := 0
						best_oy := f32(1e9)
						for oi in 0 ..< out_cnt {
							p_out := node_out_pin_screen(n, oi)
							dy    := abs(io.MousePos.y - p_out.y)
							if dy < best_oy {
								best_oy = dy
								best_oi = oi
							}
						}
						snap_target_node_id = n.id
						snap_target_pin_idx = best_oi
						snap_target_pos     = node_out_pin_screen(n, best_oi)
						has_snap_target     = true
						break
					}
				}
			}
		}
	}

	// Draw Comment Boxes FIRST (background layer behind wires and shader nodes)
	delete_node_id: i32 = 0
	any_comment_or_node_active := false
	any_card_or_cmt_hovered    := false
	any_node_widget_hovered    := false
	hovered_card_node_id: i32  = 0

	for &cn in _mat_graph.nodes {
		if cn.kind != .Comment_Box do continue
		im.PushIDInt(cn.id)
		sp    := node_screen_pos(cn)
		bsz   := _mat_node_card_size(cn)
		sz    := im.Vec2{bsz.x * zm, bsz.y * zm}
		hdr_h := 28.0 * zm
		is_sel := _is_mat_node_selected(cn.id)
		is_cmt_hdr_hov := io.MousePos.x >= sp.x && io.MousePos.x <= sp.x + sz.x && io.MousePos.y >= sp.y && io.MousePos.y <= sp.y + hdr_h
		if is_cmt_hdr_hov {
			any_card_or_cmt_hovered = true
			hovered_card_node_id = cn.id
		}

		nc.canvas_draw_comment_box(dl, sp, {sp.x + sz.x, sp.y + sz.y}, hdr_h, cn.col_a, nil, is_sel, zm)

		im.SetCursorScreenPos(sp)
		im.SetNextItemAllowOverlap()
		im.InvisibleButton("##CmtHdrDrag", {max(sz.x - 52.0 * zm, 24.0), hdr_h})
		if im.IsItemHovered() do any_node_widget_hovered = true
		if im.IsItemClicked(.Left) {
			_mat_graph_push_undo()
			if io.KeyCtrl || io.KeyShift {
				_set_mat_node_selected(cn.id, !_is_mat_node_selected(cn.id))
			} else if !_is_mat_node_selected(cn.id) {
				_clear_mat_selection()
				_set_mat_node_selected(cn.id, true)
			}
		}
		if !_mat_graph.wire_dragging && im.IsItemActive() {
			any_comment_or_node_active = true
			if im.IsMouseDragging(.Left) {
				dx := io.MouseDelta.x / zm
				dy := io.MouseDelta.y / zm
				old_min := cn.pos
				old_max := cn.pos + bsz
				cn.pos.x += dx
				cn.pos.y += dy
				for &inner in _mat_graph.nodes {
					if inner.id == cn.id do continue
					ic := inner.pos + _mat_node_card_size(inner) * 0.5
					if ic.x >= old_min.x && ic.x <= old_max.x && ic.y >= old_min.y && ic.y <= old_max.y {
						inner.pos.x += dx
						inner.pos.y += dy
					}
				}
			}
		}

		im.SetCursorScreenPos({sp.x + sz.x - 22.0 * zm, sp.y + 4.0 * zm})
		if im.SmallButton("X") {
			delete_node_id = cn.id
		}
		if im.IsItemHovered() do any_node_widget_hovered = true
		im.SetCursorScreenPos({sp.x + sz.x - 48.0 * zm, sp.y + 3.0 * zm})
		im.ColorEdit4("##CmtCol", &cn.col_a, {.NoInputs, .NoLabel})
		if im.IsItemHovered() do any_node_widget_hovered = true

		im.SetCursorScreenPos({sp.x + 8.0 * zm, sp.y + 4.0 * zm})
		im.PushItemWidth(max(sz.x - 120.0 * zm, 70.0))
		if im.InputText("##CmtTitle", cstring(&cn.param_name_buf[0]), len(cn.param_name_buf)) {
			cn.param_name_len = len(strings.trim_right_null(string(cn.param_name_buf[:])))
		}
		if im.IsItemHovered() do any_node_widget_hovered = true
		im.PopItemWidth()

		grip_sz := 16.0 * zm
		grip_p0 := im.Vec2{sp.x + sz.x - grip_sz, sp.y + sz.y - grip_sz}
		im.SetCursorScreenPos(grip_p0)
		im.InvisibleButton("##CmtResize", {grip_sz, grip_sz})
		if im.IsItemHovered() do any_node_widget_hovered = true
		if im.IsItemActive() {
			any_comment_or_node_active = true
			if im.IsMouseDragging(.Left) {
				cn.comment_size.x = max(cn.comment_size.x + io.MouseDelta.x / zm, 200.0)
				cn.comment_size.y = max(cn.comment_size.y + io.MouseDelta.y / zm, 120.0)
			}
		}
		im.PopID()
	}

	// Draw Wires via Shared Global `node_canvas` Renderer
	draw_wire :: proc(dl: ^im.DrawList, p_out, p_in: im.Vec2, col: im.Vec4, flow: f32 = 0.72) {
		c_u32 := im.ColorConvertFloat4ToU32(col)
		nc.canvas_draw_wire(dl, p_out, p_in, c_u32, nc.global_wire_style, 2.2, flow, _mat_graph.cv.zoom, nil)
	}

	for dst_n in _mat_graph.nodes {
		p_cnt := _mat_node_in_pin_count(dst_n)
		for pi in 0 ..< p_cnt {
			src_id  := dst_n.in_node_id[pi]
			src_out := int(dst_n.in_src_out_pin[pi])
			if src_id > 0 {
				if src_n := _find_mat_node(src_id); src_n != nil {
					p_out := node_out_pin_screen(src_n^, src_out)
					p_in  := node_in_pin_screen(dst_n, pi)
					w_col := thm.with_alpha(pal.status_info, 0.95)
					if src_n.kind == .Texture_Sample && src_out > 0 {
						w_col = node_out_pin_color(src_n^, src_out, pal)
					} else if pi == 1 {
						w_col = thm.with_alpha(pal.status_warning, 0.95)
					} else if pi == 2 {
						w_col = thm.with_alpha(pal.accent, 0.95)
					} else if pi == 3 {
						w_col = thm.with_alpha(pal.status_error, 0.95)
					}
					draw_wire(dl, p_out, p_in, w_col)
				}
			}
		}
	}

	if _mat_graph.wire_dragging {
		wire_col := pal.status_success if has_snap_target else pal.status_warning
		if !_mat_graph.wire_drag_from_input {
			if src_n := _find_mat_node(_mat_graph.wire_from_node_id); src_n != nil {
				p_out := node_out_pin_screen(src_n^, _mat_graph.wire_from_out_pin)
				draw_wire(dl, p_out, snap_target_pos, wire_col)
			}
		} else {
			if dst_n := _find_mat_node(_mat_graph.wire_to_node_id); dst_n != nil {
				p_in := node_in_pin_screen(dst_n^, _mat_graph.wire_to_pin_idx)
				draw_wire(dl, snap_target_pos, p_in, wire_col)
			}
		}
		if has_snap_target {
			im.DrawList_AddCircle(dl, snap_target_pos, max(11.0 * zm, 8.0), im.GetColorU32ImVec4(pal.status_success), 0, 2.5)
		}
	}

	pin_drop_opened_this_frame := false
	if _mat_graph.wire_dragging && !im.IsMouseDown(.Left) {
		if has_snap_target && snap_target_node_id > 0 {
			_mat_graph_push_undo()
			if !_mat_graph.wire_drag_from_input {
				if dst_n := _find_mat_node(snap_target_node_id); dst_n != nil && snap_target_pin_idx >= 0 && snap_target_pin_idx < MAT_MAX_IN_PINS {
					dst_n.in_node_id[snap_target_pin_idx]     = _mat_graph.wire_from_node_id
					dst_n.in_src_out_pin[snap_target_pin_idx] = u8(clamp(_mat_graph.wire_from_out_pin, 0, 5))
					_mat_graph.preview_dirty = true
					auto_sync_to_mat         = true
					_set_mat_graph_status(fmt.tprintf("Connected to %s!", node_in_pin_label(dst_n^, snap_target_pin_idx)))
				}
			} else {
				if dst_n := _find_mat_node(_mat_graph.wire_to_node_id); dst_n != nil && _mat_graph.wire_to_pin_idx >= 0 && _mat_graph.wire_to_pin_idx < MAT_MAX_IN_PINS {
					dst_n.in_node_id[_mat_graph.wire_to_pin_idx]     = snap_target_node_id
					dst_n.in_src_out_pin[_mat_graph.wire_to_pin_idx] = u8(clamp(snap_target_pin_idx, 0, 5))
					_mat_graph.preview_dirty = true
					auto_sync_to_mat         = true
					_set_mat_graph_status(fmt.tprintf("Connected %s!", node_in_pin_label(dst_n^, _mat_graph.wire_to_pin_idx)))
				}
			}
		} else {
			dist2 := math.pow(io.MousePos.x - _mat_graph.wire_drag_start_pos.x, 2) + math.pow(io.MousePos.y - _mat_graph.wire_drag_start_pos.y, 2)
			if dist2 >= 64.0 && canvas_hovered {
				_mat_graph.pin_drop_active     = true
				_mat_graph.pin_drop_from_input = _mat_graph.wire_drag_from_input
				_mat_graph.pin_drop_node_id    = _mat_graph.wire_to_node_id if _mat_graph.wire_drag_from_input else _mat_graph.wire_from_node_id
				_mat_graph.pin_drop_pin_idx    = _mat_graph.wire_to_pin_idx if _mat_graph.wire_drag_from_input else _mat_graph.wire_from_out_pin
				_mat_graph.ctx_spawn_pos = {
					(io.MousePos.x - canvas_p0.x) / max(zm, 0.1) - _mat_graph.cv.pan.x,
					(io.MousePos.y - canvas_p0.y) / max(zm, 0.1) - _mat_graph.cv.pan.y,
				}
				im.OpenPopup("##PinDropMatNodePopup")
				pin_drop_opened_this_frame = true
			}
		}
		_mat_graph.wire_dragging = false
	}

	if !_mat_graph.wire_dragging && _mat_graph.pin_drop_active {
		if pin_drop_opened_this_frame || im.IsPopupOpen("##PinDropMatNodePopup") {
			drop_scr := nc.canvas_to_screen(&_mat_graph.cv, {_mat_graph.ctx_spawn_pos.x, _mat_graph.ctx_spawn_pos.y})
			if !_mat_graph.pin_drop_from_input {
				if src_n := _find_mat_node(_mat_graph.pin_drop_node_id); src_n != nil {
					p_out := node_out_pin_screen(src_n^, _mat_graph.pin_drop_pin_idx)
					draw_wire(dl, p_out, drop_scr, pal.status_info)
				}
			} else {
				if dst_n := _find_mat_node(_mat_graph.pin_drop_node_id); dst_n != nil {
					p_in := node_in_pin_screen(dst_n^, _mat_graph.pin_drop_pin_idx)
					draw_wire(dl, drop_scr, p_in, pal.status_info)
				}
			}
			im.DrawList_AddCircleFilled(dl, drop_scr, max(5.0 * zm, 4.0), im.GetColorU32ImVec4(pal.status_info))
		} else {
			_mat_graph.pin_drop_active = false
		}
	}

	pat_names := [9]cstring{
		"Frosted Glass", "Wired Glass", "Sheet Ice", "Pitted Concrete",
		"Brick Masonry", "Brushed Metal", "Voronoi Cracks", "Gradient Ramp", "UV Checker",
	}
	blend_names := [11]cstring{
		"Multiply (A*B)", "Add (A+B)", "Subtract (A-B)", "Divide (A/B)",
		"Lerp / Mix", "Overlay", "Screen", "Power (A^Pow)",
		"OneMinus (1-A)", "Min (A, B)", "Max (A, B)",
	}
	swiz_names := [7]cstring{
		"RGBA (All)", "RGB (No Alpha, A=1)", "RRRR (Red Mask)", "GGGG (Green Mask)",
		"BBBB (Blue Mask)", "AAAA (Alpha Mask)", "Invert (1-RGB)",
	}
	param_type_names := [5]cstring{
		"Float (Scalar)", "Bool / Switch", "Vector2 (XY)", "Vector3 (XYZ)", "Vector4 (RGBA)",
	}

	// Draw Node Cards, Pins & Dynamic Auto-Measured Bodies
	mat_st     := im.GetStyle()
	well_bg_m  := pal.is_light ? thm.lerp_col(pal.bg_canvas, {0, 0, 0, 1}, 0.04) : thm.lerp_col(pal.bg_canvas, {0, 0, 0, 1}, 0.25)
	for &n in _mat_graph.nodes {
		if n.kind == .Comment_Box do continue
		im.PushIDInt(n.id)
		im.PushFontFloat(nil, clamp(mat_st.FontSizeBase * zm, 8.0, 36.0))
		im.PushStyleVarImVec2(.FramePadding,     {5.0 * zm, 2.5 * zm})
		im.PushStyleVarImVec2(.ItemSpacing,      {5.0 * zm, 3.5 * zm})
		im.PushStyleVarImVec2(.ItemInnerSpacing, {4.0 * zm, 2.5 * zm})
		im.PushStyleVar(.FrameRounding,          3.5 * zm)

		sp     := node_screen_pos(n)
		def_sz := _mat_node_default_size(n)
		bsz    := _mat_node_card_size(n)
		sz     := im.Vec2{bsz.x * zm, bsz.y * zm}
		hdr_h  := 24.0 * zm
		is_sel := _is_mat_node_selected(n.id)
		is_col := _is_mat_node_collapsed(n)

		hdr_col := pal.accent
		title: cstring = "Node"
		switch n.kind {
		case .UV_Panner:       _, _, hdr_col = thm.studio_namespace_style(.Transform); title = "UV Coordinates"
		case .Texture_Sample:  _, _, hdr_col = thm.studio_namespace_style(.VFX);       title = "Texture Sample"
		case .Proc_Pattern:    _, _, hdr_col = thm.studio_namespace_style(.Odin);      title = "Procedural Pattern"
		case .Color_Constant:  _, _, hdr_col = thm.studio_namespace_style(.Variable);  title = "Color Constant"
		case .Scalar_Constant: _, _, hdr_col = thm.studio_namespace_style(.Flow);      title = "Scalar Constant"
		case .Math_Blend:      _, _, hdr_col = thm.studio_namespace_style(.Math);      title = "Math / Blend"
		case .Channel_Adjust:  _, _, hdr_col = thm.studio_namespace_style(.Event);     title = "Channel / Contrast"
		case .Material_Output: _, _, hdr_col = thm.studio_namespace_style(.AI);        title = "Material Output"
		case .Named_Param:     _, _, hdr_col = thm.studio_namespace_style(.Delegate);  title = "Named Parameter"
		case .Bump_Offset:     _, _, hdr_col = thm.studio_namespace_style(.Input);     title = "BumpOffset (Parallax)"
		case .Bump_Normal:     _, _, hdr_col = thm.studio_namespace_style(.Audio);     title = "Bump / Normal Map"
		case .Fresnel_Halo:    _, _, hdr_col = thm.studio_namespace_style(.Anim);      title = "Fresnel (Halo Rim)"
		case .Comment_Box:     hdr_col = pal.bg_elevated;                              title = "Comment"
		}

		well_hov_m := thm.lerp_col(well_bg_m, hdr_col, 0.22)
		well_act_m := thm.lerp_col(well_bg_m, hdr_col, 0.34)
		im.PushStyleColorImVec4(.FrameBg,        well_bg_m)
		im.PushStyleColorImVec4(.FrameBgHovered, well_hov_m)
		im.PushStyleColorImVec4(.FrameBgActive,  well_act_m)

		is_card_hov := io.MousePos.x >= sp.x && io.MousePos.x <= sp.x + sz.x && io.MousePos.y >= sp.y && io.MousePos.y <= sp.y + sz.y
		if is_card_hov {
			any_card_or_cmt_hovered = true
			hovered_card_node_id = n.id
		}
		if hover_in_node_id == 0 && hover_out_node_id == 0 && !_mat_graph.wire_dragging {
			im.SetCursorScreenPos(sp)
			im.SetNextItemAllowOverlap()
			im.InvisibleButton("##CardDrag", {max(sz.x, 1.0), max(sz.y, 1.0)})
			if im.IsItemHovered() do any_node_widget_hovered = true
			if im.IsItemClicked(.Left) {
				_mat_graph_push_undo()
				if io.KeyCtrl || io.KeyShift {
					_set_mat_node_selected(n.id, !_is_mat_node_selected(n.id))
				} else if !_is_mat_node_selected(n.id) {
					_clear_mat_selection()
					_set_mat_node_selected(n.id, true)
				}
				is_sel = _is_mat_node_selected(n.id)
			}
			if im.IsItemActive() {
				any_comment_or_node_active = true
				if im.IsMouseDragging(.Left) {
					dx := io.MouseDelta.x / zm
					dy := io.MouseDelta.y / zm
					sel_ids := _collect_selected_mat_ids(context.temp_allocator)
					if _is_mat_node_selected(n.id) && len(sel_ids) > 1 {
						for sid in sel_ids {
							if sn := _find_mat_node(sid); sn != nil {
								sn.pos.x += dx
								sn.pos.y += dy
							}
						}
					} else {
						n.pos.x += dx
						n.pos.y += dy
					}
					sp = node_screen_pos(n)
				}
			}
		}

		nc.canvas_draw_node_chrome(dl, sp, {sp.x + sz.x, sp.y + sz.y}, hdr_h, 0.0, hdr_col, is_sel, is_card_hov, true, zm)
		im.DrawList_AddText(dl, {sp.x + 8.0 * zm, sp.y + 4.0 * zm}, im.GetColorU32ImVec4(pal.text_primary), title)

		coll_x := sp.x + sz.x - (22.0 * zm if n.kind == .Material_Output else 42.0 * zm)
		im.SetCursorScreenPos({coll_x, sp.y + 3.0 * zm})
		if im.InvisibleButton("##MatColl", {18.0 * zm, 18.0 * zm}) {
			_set_mat_node_collapsed(&n, !is_col)
			is_col = _is_mat_node_collapsed(n)
		}
		if im.IsItemHovered() do any_node_widget_hovered = true
		chev_ic := is_col ? cstring(icons.ICON_MD_CHEVRON_RIGHT) : cstring(icons.ICON_MD_EXPAND_MORE)
		im.DrawList_AddText(dl, {coll_x + 3.0 * zm, sp.y + 4.0 * zm}, im.GetColorU32ImVec4(pal.text_secondary), chev_ic)

		if n.kind != .Material_Output {
			im.SetCursorScreenPos({sp.x + sz.x - 22.0 * zm, sp.y + 2.0 * zm})
			if im.SmallButton("X") {
				delete_node_id = n.id
			}
			if im.IsItemHovered() do any_node_widget_hovered = true
		}

		// Input Pins
		p_cnt := _mat_node_in_pin_count(n)
		pin_r := max(6.5 * zm, 5.0)
		for pi in 0 ..< p_cnt {
			p_in     := node_in_pin_screen(n, pi)
			has_conn := n.in_node_id[pi] > 0
			is_hov   := (hover_in_node_id == n.id && hover_in_pin_idx == pi)
			is_mag   := (has_snap_target && !_mat_graph.wire_drag_from_input && snap_target_node_id == n.id && snap_target_pin_idx == pi)
			p_col    := pal.status_info if has_conn else pal.text_muted
			if n.kind == .Material_Output && (pi == 4 || pi == 5) {
				p_col = pal.status_warning if has_conn else thm.with_alpha(pal.status_warning, 0.72)
			}
			nc.canvas_draw_port(dl, p_in, p_col, is_hov, is_mag, has_conn, zm)
			short_lbl := node_in_pin_short_label(n, pi)
			if len(short_lbl) > 0 && (!is_col || n.kind == .Material_Output) {
				tsz := im.CalcTextSize(short_lbl)
				lbl_col := p_col if has_conn else pal.text_secondary
				im.DrawList_AddText(dl, {p_in.x + pin_r + 5.0 * zm, p_in.y - tsz.y * 0.5}, im.GetColorU32ImVec4(lbl_col), short_lbl)
			}
		}

		// Output Pins
		out_cnt := node_out_pin_count(n)
		for oi in 0 ..< out_cnt {
			p_out  := node_out_pin_screen(n, oi)
			is_hov := (hover_out_node_id == n.id && hover_out_pin_idx == oi)
			is_mag := (has_snap_target && _mat_graph.wire_drag_from_input && snap_target_node_id == n.id && snap_target_pin_idx == oi)
			o_col  := node_out_pin_color(n, oi, pal)
			nc.canvas_draw_port(dl, p_out, o_col, is_hov, is_mag, true, zm)
			if n.kind == .Texture_Sample {
				tag := node_out_pin_short_tag(oi)
				tsz := im.CalcTextSize(tag)
				im.DrawList_AddText(dl, {p_out.x - tsz.x - pin_r - 4.0 * zm, p_out.y - tsz.y * 0.5}, im.GetColorU32ImVec4(o_col), tag)
			}
		}

		// Node Body Controls (auto-measured into `nc.canvas_set_node_size`)
		if !is_col {
			body_x := sp.x + (116.0 * zm if n.kind == .Material_Output else (36.0 * zm if p_cnt > 1 else 18.0 * zm))
			im.SetCursorScreenPos({body_x, sp.y + hdr_h + 6.0 * zm})
			im.BeginGroup()
			right_pad: f32 = 172.0 if n.kind == .Material_Output else (112.0 if n.kind == .Texture_Sample else (96.0 if p_cnt > 1 else 82.0))
			item_w := max((def_sz.x - right_pad) * zm, 60.0)
			im.PushItemWidth(item_w)
			prev_dirty_before_node := _mat_graph.preview_dirty

			switch n.kind {
			case .UV_Panner:
				if widgets.drag_float2_ue("Tile", &n.uv_scale, 0.05, false, 0, 0, "%.2f") do _mat_graph.preview_dirty = true
				if widgets.drag_float2_ue("Pan",  &n.uv_offset, 0.02, false, 0, 0, "%.2f") do _mat_graph.preview_dirty = true
				if widgets.drag_float_ue("Rot",   &n.uv_rot_deg, 0.5, false, 0, 0, "%.0f°") do _mat_graph.preview_dirty = true

			case .Texture_Sample:
				tex_lbl: cstring = "[Drop .png/.jpg Here]"
				if len(n.tex_path) > 0 {
					tex_lbl = strings.clone_to_cstring(filepath.base(n.tex_path), context.temp_allocator)
				}
				if im.BeginCombo("Tex", tex_lbl) {
					terms := _mg_combo_search(_mg_tex_node_search_buf[:], "##MgTexNodeSearch", "Search textures...")
					all_texs := _collect_all_project_textures(filepath.dir(active_mat_path), context.temp_allocator)
					for rel_t in all_texs {
						if len(terms) > 0 && !widgets.search_match(rel_t, terms) do continue
						disp_lbl := fmt.ctprintf("%s  (%s)", filepath.base(rel_t), filepath.dir(rel_t))
						if im.Selectable(disp_lbl, n.tex_path == rel_t) {
							if _load_node_cpu_texture(&n, rel_t) {
								auto_sync_to_mat = true
							}
						}
					}
					im.EndCombo()
				}
				if im.BeginDragDropTarget() {
					if payload := im.AcceptDragDropPayload("ASSET_PATH"); payload != nil && payload.Data != nil && payload.DataSize > 0 {
						dropped_p := strings.trim_right_null(string(([^]u8)(payload.Data)[:payload.DataSize]))
						if _load_node_cpu_texture(&n, dropped_p) {
							auto_sync_to_mat = true
						}
					}
					im.EndDragDropTarget()
				}
				if widgets.drag_float2_ue("Tile", &n.uv_scale, 0.05, false, 0, 0, "%.2f") do _mat_graph.preview_dirty = true
				if im.ColorEdit4("Tint", &n.col_a, {.NoInputs}) {
					_mat_graph.preview_dirty = true
					auto_sync_to_mat = true
				}
				if !engine.asset_guid_is_empty(n.tex_guid) {
					if t_obj, tok := engine.texture_load(n.tex_guid); tok && t_obj != nil && t_obj.gfx != nil && t_obj.gfx.gpu != nil {
						im.SameLine()
						tid := im.TextureID(uintptr(gfx.texture_imgui_id(t_obj.gfx)))
						im.Image(im.TextureRef{_TexID = tid}, {54 * zm, 54 * zm})
					}
				}

			case .Proc_Pattern:
				pi := clamp(i32(n.proc_pat), 0, 8)
				if im.ComboChar("Pat", &pi, raw_data(pat_names[:]), 9) {
					n.proc_pat = cad_csg.CSG_Proc_Texture_Pattern(pi)
					_mat_graph.preview_dirty = true
				}
				if widgets.drag_float_ue("Scale", &n.proc_scale, 0.05, true, 0.1, 64.0, "%.1f") do _mat_graph.preview_dirty = true
				if im.ColorEdit4("Col A", &n.col_a, {.NoInputs}) do _mat_graph.preview_dirty = true
				im.SameLine()
				if im.ColorEdit4("Col B", &n.col_b, {.NoInputs}) do _mat_graph.preview_dirty = true

			case .Color_Constant:
				if im.ColorEdit4("Color", &n.col_a) do _mat_graph.preview_dirty = true

			case .Scalar_Constant:
				if widgets.drag_float_ue("Val", &n.scalar_val, 0.02, n.clamp_enabled, n.clamp_min, n.clamp_max, "%.2f") do _mat_graph.preview_dirty = true
				if im.Checkbox("Clamp", &n.clamp_enabled) {
					if n.clamp_enabled && n.clamp_max <= n.clamp_min do n.clamp_max = max(n.clamp_min + 1.0, 1.0)
					n.scalar_val = mat_graph_eval_scalar_node(n.scalar_val, n.clamp_enabled, n.clamp_min, n.clamp_max)
					_mat_graph.preview_dirty = true
				}
				if n.clamp_enabled {
					im.PushItemWidth(54 * zm)
					if widgets.drag_float_ue("Min", &n.clamp_min, 0.02, false, 0, 0, "%.2f") {
						n.scalar_val = mat_graph_eval_scalar_node(n.scalar_val, true, n.clamp_min, n.clamp_max)
						_mat_graph.preview_dirty = true
					}
					im.SameLine()
					if widgets.drag_float_ue("Max", &n.clamp_max, 0.02, false, 0, 0, "%.2f") {
						n.scalar_val = mat_graph_eval_scalar_node(n.scalar_val, true, n.clamp_min, n.clamp_max)
						_mat_graph.preview_dirty = true
					}
					im.PopItemWidth()
				}

			case .Named_Param:
				pt_i := clamp(i32(n.param_type), 0, 4)
				if im.ComboChar("Type", &pt_i, raw_data(param_type_names[:]), 5) {
					n.param_type             = Mat_Graph_Param_Type(pt_i)
					_mat_graph.preview_dirty = true
					auto_sync_to_mat         = true
				}
				if im.InputText("Name", cstring(&n.param_name_buf[0]), len(n.param_name_buf)) {
					n.param_name_len         = len(strings.trim_right_null(string(n.param_name_buf[:])))
					_mat_graph.preview_dirty = true
					auto_sync_to_mat         = true
				}
				switch n.param_type {
				case .Float_Param:
					if widgets.drag_float_ue("Val", &n.scalar_val, 0.02, n.clamp_enabled, n.clamp_min, n.clamp_max, "%.2f") {
						_mat_graph.preview_dirty = true
						auto_sync_to_mat         = true
					}
					if im.Checkbox("Clamp", &n.clamp_enabled) {
						if n.clamp_enabled && n.clamp_max <= n.clamp_min do n.clamp_max = max(n.clamp_min + 1.0, 1.0)
						n.scalar_val             = mat_graph_eval_scalar_node(n.scalar_val, n.clamp_enabled, n.clamp_min, n.clamp_max)
						_mat_graph.preview_dirty = true
						auto_sync_to_mat         = true
					}
					if n.clamp_enabled {
						im.PushItemWidth(54 * zm)
						if widgets.drag_float_ue("Min", &n.clamp_min, 0.02, false, 0, 0, "%.2f") {
							n.scalar_val = mat_graph_eval_scalar_node(n.scalar_val, true, n.clamp_min, n.clamp_max)
							_mat_graph.preview_dirty = true
							auto_sync_to_mat         = true
						}
						im.SameLine()
						if widgets.drag_float_ue("Max", &n.clamp_max, 0.02, false, 0, 0, "%.2f") {
							n.scalar_val = mat_graph_eval_scalar_node(n.scalar_val, true, n.clamp_min, n.clamp_max)
							_mat_graph.preview_dirty = true
							auto_sync_to_mat         = true
						}
						im.PopItemWidth()
					}
				case .Bool_Switch:
					if im.Checkbox("Active (Pin1 / Pin2)", &n.param_bool) {
						n.scalar_val             = 1.0 if n.param_bool else 0.0
						_mat_graph.preview_dirty = true
						auto_sync_to_mat         = true
					}
				case .Vec2_Param:
					v2 := [2]f32{n.col_a.x, n.col_a.y}
					if widgets.drag_float2_ue("XY", &v2, 0.02, false, 0, 0, "%.2f") {
						n.col_a.x                = v2.x
						n.col_a.y                = v2.y
						_mat_graph.preview_dirty = true
						auto_sync_to_mat         = true
					}
				case .Vec3_Param:
					v3 := [3]f32{n.col_a.x, n.col_a.y, n.col_a.z}
					if widgets.drag_float3_ue("XYZ", &v3, 0.02, false, 0, 0, "%.2f") {
						n.col_a.x                = v3.x
						n.col_a.y                = v3.y
						n.col_a.z                = v3.z
						_mat_graph.preview_dirty = true
						auto_sync_to_mat         = true
					}
				case .Vec4_Param:
					if im.ColorEdit4("RGBA", &n.col_a) {
						_mat_graph.preview_dirty = true
						auto_sync_to_mat         = true
					}
				}

			case .Bump_Offset:
				if widgets.drag_float_ue("Depth",  &n.bump_height_ratio, 0.005, false, 0, 0, "%.3f") do _mat_graph.preview_dirty = true
				if widgets.drag_float_ue("RefPl",  &n.bump_ref_plane, 0.01, false, 0, 0, "%.2f") do _mat_graph.preview_dirty = true
				if widgets.drag_float2_ue("ViewXY", &n.bump_view_dir, 0.02, false, 0, 0, "%.2f") do _mat_graph.preview_dirty = true
				im.TextDisabled("Pin1: UV  |  Pin2: HeightMap")

			case .Bump_Normal:
				if widgets.drag_float_ue("BumpStr", &n.bump_strength, 0.02, true, 0.0, 16.0, "%.2f") do _mat_graph.preview_dirty = true
				im.TextDisabled("Pin1: Height  |  Pin2: Albedo")

			case .Fresnel_Halo:
				if widgets.drag_float_ue("Power", &n.fresnel_exp, 0.03, true, 0.05, 64.0, "%.2f") do _mat_graph.preview_dirty = true
				if widgets.drag_float_ue("Base",  &n.fresnel_base, 0.005, true, 0.0, 1.0, "%.2f") do _mat_graph.preview_dirty = true
				if im.ColorEdit4("HaloCol", &n.col_a, {.NoInputs}) do _mat_graph.preview_dirty = true
				im.SameLine()
				im.TextDisabled("Rim Glow")

			case .Math_Blend:
				bi := clamp(i32(n.blend_op), 0, 10)
				if im.ComboChar("Op", &bi, raw_data(blend_names[:]), 11) {
					n.blend_op = Mat_Graph_Blend_Op(bi)
					_mat_graph.preview_dirty = true
				}
				if n.blend_op == .Power {
					if widgets.drag_float_ue("Exp", &n.contrast_pow, 0.02, true, 0.01, 64.0, "%.2f") do _mat_graph.preview_dirty = true
				} else if n.in_node_id[2] == 0 {
					if widgets.drag_float_ue("Mix", &n.mix_factor, 0.005, true, 0.0, 1.0, "%.2f") do _mat_graph.preview_dirty = true
				} else {
					im.TextDisabled("Factor: Driven by Pin 3")
				}
				if n.in_node_id[0] == 0 {
					if im.ColorEdit4("Def A", &n.col_a, {.NoInputs}) do _mat_graph.preview_dirty = true
					im.SameLine()
				}
				if n.in_node_id[1] == 0 {
					if im.ColorEdit4("Def B", &n.col_b, {.NoInputs}) do _mat_graph.preview_dirty = true
				}

			case .Channel_Adjust:
				si := clamp(i32(n.swizzle), 0, 6)
				if im.ComboChar("Mask", &si, raw_data(swiz_names[:]), 7) {
					n.swizzle = Mat_Graph_Swizzle(si)
					_mat_graph.preview_dirty = true
				}
				if widgets.drag_float_ue("Bright", &n.brightness, 0.01, false, 0, 0, "%.2f") do _mat_graph.preview_dirty = true
				if widgets.drag_float_ue("Contr",  &n.contrast_pow, 0.01, true, 0.05, 16.0, "%.2f") do _mat_graph.preview_dirty = true

			case .Material_Output:
				sh_names := [2]cstring{"Unlit", "Lit (PBR)"}
				sh_i := clamp(i32(n.out_shader), 0, 1)
				if im.ComboChar("Shd", &sh_i, raw_data(sh_names[:]), 2) {
					n.out_shader = engine.Material_Shader(sh_i)
					auto_sync_to_mat = true
				}
				if im.ColorEdit4("Tint", &n.col_a, {.NoInputs}) {
					_mat_graph.preview_dirty = true
					auto_sync_to_mat = true
				}
				if n.in_node_id[1] == 0 {
					if widgets.drag_float_ue("Met", &n.out_metallic, 0.005, true, 0.0, 1.0, "%.2f") {
						auto_sync_to_mat = true
					}
				}
				if n.in_node_id[2] == 0 {
					if widgets.drag_float_ue("Rgh", &n.out_roughness, 0.005, true, 0.04, 1.0, "%.2f") {
						auto_sync_to_mat = true
					}
				}
				if n.in_node_id[5] == 0 {
					if widgets.drag_float_ue("EmP", &n.out_emission_intensity, 0.05, true, 0.0, 10000.0, "%.2f") {
						auto_sync_to_mat = true
					}
				}
				if tex_obj, tok := engine.texture_load(_mat_graph.preview_guid); tok && tex_obj != nil && tex_obj.gfx != nil && tex_obj.gfx.gpu != nil {
					tid := im.TextureID(uintptr(gfx.texture_imgui_id(tex_obj.gfx)))
					im.Image(im.TextureRef{_TexID = tid}, {108 * zm, 108 * zm})
				}
			case .Comment_Box:
			}

			if im.IsItemDeactivatedAfterEdit() {
				_mat_graph_push_undo()
			}
			if (_mat_graph.preview_dirty && !prev_dirty_before_node && !im.IsMouseDown(.Left)) || im.IsItemDeactivatedAfterEdit() {
				auto_sync_to_mat = true
			}

			im.PopItemWidth()
			im.EndGroup()

			// Dynamically record measured card width & height into `nc.Node_Canvas` so labels and rows never clip!
			grp_max    := im.GetItemRectMax()
			extra_r    := f32(42.0) if n.kind == .Texture_Sample else f32(14.0)
			measured_w := max(def_sz.x, (grp_max.x - sp.x) / max(zm, 0.1) + extra_r)
			measured_h := max(def_sz.y, (max(im.GetCursorScreenPos().y, grp_max.y) - sp.y) / max(zm, 0.1) + 8.0)
			nc.canvas_set_node_size(&_mat_graph.cv, int(n.id), im.Vec2{measured_w, measured_h})
		}

		im.PopStyleColor(3)
		im.PopStyleVar(4)
		im.PopFont()
		im.PopID()
	}

	// Marquee Box Drag Selection (synced to `nc.Node_Canvas` marquee & selection state)
	if canvas_hovered && !_mat_graph.wire_dragging && !any_comment_or_node_active && hover_in_node_id == 0 && hover_out_node_id == 0 && !any_card_or_cmt_hovered && !any_node_widget_hovered && !im.IsAnyItemActive() && !im.IsPopupOpen("", im.PopupFlags_AnyPopup) {
		if im.IsMouseClicked(.Left) {
			if !io.KeyCtrl && !io.KeyShift {
				_clear_mat_selection()
			}
			_mat_graph.cv.marquee_active = true
			_mat_graph.cv.marquee_start  = {io.MousePos.x, io.MousePos.y}
			_mat_graph.cv.marquee_end    = {io.MousePos.x, io.MousePos.y}
		}
	}
	if _mat_graph.cv.marquee_active {
		_mat_graph.cv.marquee_end = {io.MousePos.x, io.MousePos.y}
		m_min := im.Vec2{min(_mat_graph.cv.marquee_start.x, _mat_graph.cv.marquee_end.x), min(_mat_graph.cv.marquee_start.y, _mat_graph.cv.marquee_end.y)}
		m_max := im.Vec2{max(_mat_graph.cv.marquee_start.x, _mat_graph.cv.marquee_end.x), max(_mat_graph.cv.marquee_start.y, _mat_graph.cv.marquee_end.y)}
		nc.canvas_draw_marquee(dl, m_min, m_max)

		if (m_max.x - m_min.x) > 3.0 || (m_max.y - m_min.y) > 3.0 {
			if !io.KeyCtrl && !io.KeyShift {
				_clear_mat_selection()
			}
			for n in _mat_graph.nodes {
				if n.kind == .Comment_Box do continue
				sp  := node_screen_pos(n)
				bsz := _mat_node_card_size(n) * zm
				if sp.x + bsz.x >= m_min.x && sp.x <= m_max.x && sp.y + bsz.y >= m_min.y && sp.y <= m_max.y {
					_set_mat_node_selected(n.id, true)
				}
			}
		}
		if !im.IsMouseDown(.Left) {
			_mat_graph.cv.marquee_active = false
		}
	}

	// Keyboard shortcuts when canvas is hovered and not typing
	if canvas_hovered && !io.WantTextInput {
		if im.IsKeyPressed(.F, false) {
			_frame_all_mat_nodes()
		}
		if im.IsKeyPressed(.C, false) {
			_mat_graph_push_undo()
			spawn_p := [2]f32{
				(io.MousePos.x - canvas_p0.x) / max(zm, 0.1) - _mat_graph.cv.pan.x,
				(io.MousePos.y - canvas_p0.y) / max(zm, 0.1) - _mat_graph.cv.pan.y,
			}
			cid := _spawn_comment_box_for_selection(spawn_p)
			auto_sync_to_mat = true
			_record_overwatch(fmt.tprintf("Added Comment Box (%d)", cid))
		}
		sel_ids := _collect_selected_mat_ids(context.temp_allocator)
		if (im.IsKeyPressed(.Delete, false) || im.IsKeyPressed(.Backspace, false)) && len(sel_ids) > 0 {
			_mat_graph_push_undo()
			deleted_any := false
			for sid in sel_ids {
				if _delete_mat_node_by_id(sid) {
					deleted_any = true
				}
			}
			_clear_mat_selection()
			if deleted_any {
				auto_sync_to_mat = true
				_record_overwatch("Deleted selected material node(s)")
			}
		}
	}

	if auto_sync_to_mat {
		_ = _save_mat_graph_to_connected_mat(force_bake = false)
	}

	if delete_node_id > 0 {
		_mat_graph_push_undo()
		if _delete_mat_node_by_id(delete_node_id) {
			_ = _save_mat_graph_to_connected_mat(force_bake = false)
			_record_overwatch(fmt.tprintf("Deleted material node %d", delete_node_id))
		}
	}

	if im.BeginPopup("##PinDropMatNodePopup") {
		im.TextColored(pal.status_info, "Connect New Shader Node")
		im.Separator()
		_ = _draw_add_mat_node_menu_items(_mat_graph.ctx_spawn_pos, auto_wire_pin_drop = true)
		im.EndPopup()
	}

	if _mat_graph.wire_dragging || hover_in_node_id != 0 || hover_out_node_id != 0 {
		_mat_graph.cv.rmb_pressed_in_canvas = false
	}
	if nc.canvas_begin_context_menu(&_mat_graph.cv, nil, 0, true, true) {
		if im.IsWindowAppearing() {
			_mat_graph.ctx_spawn_pos = {
				(io.MousePos.x - canvas_p0.x) / max(zm, 0.1) - _mat_graph.cv.pan.x,
				(io.MousePos.y - canvas_p0.y) / max(zm, 0.1) - _mat_graph.cv.pan.y,
			}
			_mat_graph.rmb_target_node_id = hovered_card_node_id
		}
		if _mat_graph.rmb_target_node_id > 0 {
			if tn := _find_mat_node(_mat_graph.rmb_target_node_id); tn != nil {
				tn_coll := _is_mat_node_collapsed(tn^)
				im.TextColored(pal.status_warning, "Node Actions")
				if im.MenuItem(tn_coll ? "Expand Node" : "Collapse Node") {
					_set_mat_node_collapsed(tn, !tn_coll)
				}
				if im.MenuItem("Disconnect All Wires on Node") {
					_mat_graph_push_undo()
					_disconnect_mat_node_wires(tn.id)
					_mat_graph.preview_dirty = true
					_ = _save_mat_graph_to_connected_mat(force_bake = false)
				}
				if tn.kind != .Material_Output {
					if im.MenuItem("Duplicate Node(s) (Ctrl+D)") {
						if !_is_mat_node_selected(tn.id) {
							_clear_mat_selection()
							_set_mat_node_selected(tn.id, true)
						}
						_ = mat_editor_duplicate_selected()
					}
					if im.MenuItem("Delete Node (Del)") {
						_mat_graph_push_undo()
						_ = _delete_mat_node_by_id(tn.id)
						_ = _save_mat_graph_to_connected_mat(force_bake = false)
					}
				}
				im.Separator()
			}
		}
		im.TextColored(pal.status_info, "Add Material Graph Node")
		im.Separator()
		_ = _draw_add_mat_node_menu_items(_mat_graph.ctx_spawn_pos)
		im.Separator()
		nc.canvas_draw_default_context_menu_items(&_mat_graph.cv, nil, 0)
		im.EndPopup()
	}

	if im.GetDragDropPayload() != nil {
		im.SetCursorScreenPos(canvas_p0)
		im.Dummy(canvas_sz)
		if im.BeginDragDropTarget() {
			if payload := im.AcceptDragDropPayload("ASSET_PATH"); payload != nil && payload.Data != nil && payload.DataSize > 0 {
				dropped_p := strings.trim_right_null(string(([^]u8)(payload.Data)[:payload.DataSize]))
				lo_d := strings.to_lower(dropped_p, context.temp_allocator)
				if strings.has_suffix(lo_d, ".png") || strings.has_suffix(lo_d, ".jpg") || strings.has_suffix(lo_d, ".jpeg") || strings.has_suffix(lo_d, ".bmp") {
					drop_pos := [2]f32{
						(io.MousePos.x - canvas_p0.x) / max(zm, 0.1) - _mat_graph.cv.pan.x,
						(io.MousePos.y - canvas_p0.y) / max(zm, 0.1) - _mat_graph.cv.pan.y,
					}
					nid := _spawn_mat_graph_node(.Texture_Sample, drop_pos, dropped_p)
					_set_mat_graph_status(fmt.tprintf("Spawned Texture Sample node for '%s'!", filepath.base(dropped_p)))
					_record_overwatch(fmt.tprintf("Dropped texture '%s' (%d)", filepath.base(dropped_p), nid))
				} else if strings.has_suffix(lo_d, ".mat") {
					_ = _connect_material_editor_to_mat(dropped_p)
				}
			}
			im.EndDragDropTarget()
		}
	}

	nc.canvas_end(&_mat_graph.cv, nil, 0)
}
