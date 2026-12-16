package material_studio

// =============================================================================
// SHADER STUDIO V2 MAIN DOCKABLE WINDOW (`mat_studio_ui.odin`)
// =============================================================================
// `@(editor_window id="material_editor")` hosting:
//   - Connected Zero-JSON `.mat` (`HTMAT001`) selector, Blend Mode & PBR instance controls
//   - Embedded Live 3D Material Preview (`gfx.Render_Target` + PBR debug channel inspector)
//   - 0ms Live `MaterialUBO` parameter sliders
//   - Split Visual Graph (`node_canvas`) + GLSL Code Editor (`code_canvas`) workspace!
// Zero `context.allocator =` mutations.

import "core:encoding/uuid"
import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strings"
import icons "haati:editor/icons"
import inspector "haati:editor/inspector"
import thm "haati:editor/theme"
import widgets "haati:editor/widgets"
import wnd "haati:editor/window"
import engine "haati:engine"
import gfx "haati:engine/gfx"
import "haati:engine_editor/asset_pipeline"
import im "haati:external/odin-imgui"

@(private = "file") _mg_mat_sel_search_buf:  [128]u8
@(private = "file") _mg_conn_tex_search_buf: [128]u8
@(private = "file") _mat_left_pane_w:        f32 = 310.0
@(private = "file") _mat_left_shelf:         widgets.Shelf_State

@(editor_window={id="material_editor", title="Material Shader Graph", icon="PALETTE", width=1160, height=740})
material_studio_window_draw :: proc() {
	_ensure_studio_v2_init()
	_mat_sandbox_tick()
	_flush_pending_material_disk_write()

	_studio_v2.window_hovered = im.IsWindowHovered(im.HoveredFlags_RootAndChildWindows)
	_studio_v2.window_focused = im.IsWindowFocused(im.FocusedFlags_RootAndChildWindows)
	_studio_v2.focus_frame    = gfx.frame_index + 1

	pal := thm.palette()
	btn_assign := thm.lerp_col(pal.bg_elevated, pal.status_success, pal.is_light ? 0.35 : 0.45)

	if _studio_v2.active_mat_path == "" {
		if !_try_connect_material_from_selected_3d_object() {
			all_mats := _collect_all_project_materials(context.temp_allocator)
			if len(all_mats) > 0 {
				_ = _connect_material_editor_to_mat(all_mats[0])
			}
		}
	}

	if _studio_v2.left_drag_undo_armed && !im.IsAnyItemActive() && !im.IsMouseDown(.Left) {
		_studio_v2.left_drag_undo_armed = false
	}

	active_mat_path := _studio_v2.active_mat_path

	// ── TOP BANNER: CONNECTED `.MAT` BAR ──
	im.TextColoredUnformatted(pal.status_info, fmt.ctprintf("%s  Material (.mat):", icons.ICON_MD_PALETTE))
	im.SameLine()
	im.SetNextItemWidth(270)
	mat_combo_lbl: cstring = "[Select or Drop a .mat File]"
	if active_mat_path != "" {
		mat_combo_lbl = fmt.ctprintf("%s  (%s)", filepath.base(active_mat_path), filepath.dir(active_mat_path))
	}
	if im.BeginCombo("##ConnectedMatSelector", mat_combo_lbl) {
		im.SetNextItemWidth(-1)
		im.InputTextWithHint("##MgMatSelSearch", "Search .mat files...", cstring(&_mg_mat_sel_search_buf[0]), len(_mg_mat_sel_search_buf))
		terms := widgets.search_terms(strings.trim_right_null(string(_mg_mat_sel_search_buf[:])))
		all_mats := _collect_all_project_materials(context.temp_allocator)
		for mp in all_mats {
			if len(terms) > 0 && !widgets.search_match(mp, terms) do continue
			lbl := fmt.ctprintf("%s  (%s)", filepath.base(mp), filepath.dir(mp))
			if im.Selectable(lbl, mp == active_mat_path) {
				_ = _connect_material_editor_to_mat(mp)
				active_mat_path = _studio_v2.active_mat_path
			}
		}
		im.EndCombo()
	}
	if im.BeginDragDropTarget() {
		if payload := im.AcceptDragDropPayload("ASSET_PATH"); payload != nil && payload.Data != nil && payload.DataSize > 0 {
			dropped_p := strings.trim_right_null(string(([^]u8)(payload.Data)[:payload.DataSize]))
			if strings.has_suffix(strings.to_lower(dropped_p, context.temp_allocator), ".mat") {
				_ = _connect_material_editor_to_mat(dropped_p)
				active_mat_path = _studio_v2.active_mat_path
			}
		}
		im.EndDragDropTarget()
	}

	im.SameLine()
	if im.Button("From Selected 3D") {
		if _try_connect_material_from_selected_3d_object() {
			active_mat_path = _studio_v2.active_mat_path
		} else {
			_studio_v2_set_status("Selected 3D object has no .mat assigned yet.")
		}
	}
	im.SameLine()
	if !engine.asset_guid_is_empty(_studio_v2.active_mat_guid) {
		im.PushStyleColorImVec4(.Button, btn_assign)
		if im.Button("Assign to Selected") {
			if _apply_material_guid_to_selected_scene_object(_studio_v2.active_mat_guid) {
				_studio_v2_set_status(fmt.tprintf("Assigned '%s' to selected 3D object", filepath.base(active_mat_path)))
				_record_overwatch(fmt.tprintf("Assigned '%s'", filepath.base(active_mat_path)))
			}
		}
		im.PopStyleColor(1)
		im.SameLine()
	}
	if im.Button("+ New .mat") {
		_ = os.make_directory_all("assets/materials")
		new_mat_path := "assets/materials/New_Material.mat"
		if os.exists(new_mat_path) {
			new_mat_path = ""
			for idx in 1 ..= 9999 {
				cand := fmt.tprintf("assets/materials/New_Material_%d.mat", idx)
				if !os.exists(cand) {
					new_mat_path = cand
					break
				}
			}
		}
		if new_mat_path != "" {
			new_mat: engine.Material
			engine.reset_Material(&new_mat)
			_ = engine.material_save_to_file(new_mat_path, new_mat)
			engine.cleanup_Material(&new_mat)
			_, _ = asset_pipeline.asset_db_register_file(new_mat_path)
			_ = _connect_material_editor_to_mat(new_mat_path)
			active_mat_path = _studio_v2.active_mat_path
			_record_overwatch(fmt.tprintf("Created material '%s'", filepath.base(new_mat_path)))
		}
	}

	im.Separator()

	// ── SPLIT: LEFT MATERIAL INSTANCE + 3D PREVIEW | RIGHT SHADER STUDIO V2 WORKSPACE ──
	avail := im.GetContentRegionAvail()
	pane_h := max(avail.y, 40.0)
	dt := clamp(im.GetIO().DeltaTime, 0.001, 0.1)
	max_left_w := max(f32(250.0), avail.x - 360.0 - widgets.SHELF_TAB_THICKNESS - widgets.SPLITTER_SIZE)
	left_w := widgets.shelf_step_size(&_mat_left_shelf, _mat_left_pane_w, 250.0, max_left_w, dt, false)
	right_w := max(360.0, avail.x - left_w - widgets.SHELF_TAB_THICKNESS - (widgets.SPLITTER_SIZE if left_w > 4.0 else 0.0))

	if left_w > 4.0 {
		im.BeginChild("##MatV2LeftInspector", {left_w, pane_h}, {.Borders})

		// Live 3D Material Preview
		pv_w := max(im.GetContentRegionAvail().x, 120.0)
		_draw_live_3d_preview(pv_w, min(pv_w * 0.72, 210.0))
		im.Separator()

		if active_mat_path == "" || engine.asset_guid_is_empty(_studio_v2.active_mat_guid) {
			im.TextColored(pal.status_warning, "No .mat file connected.")
			im.TextWrapped("Select a .mat file above or click '+ New .mat'.")
		} else if mat_ptr, lok := engine.material_load(_studio_v2.active_mat_guid); lok && mat_ptr != nil {
			// Deep-clone into temp allocator so editing `mat_val.properties` never mutates `mat_ptr^`
			// in place BEFORE `undo.edit_session_begin` captures the pre-edit snapshot!
			mat_val := engine.material_clone(mat_ptr^, context.temp_allocator)
			mat_changed := false
			mat_readonly := _mat_path_is_readonly_engine_pkg(active_mat_path)

			im.TextColoredUnformatted(pal.status_success, fmt.ctprintf("%s", filepath.base(active_mat_path)))
			im.TextDisabledUnformatted(fmt.ctprintf("HTMAT001 (Zero-JSON) • %s", active_mat_path))
			if mat_readonly {
				im.TextColored(pal.status_warning, "Read-Only Engine Material (clone into assets/ to edit)")
			}
			im.Separator()
			im.BeginDisabled(mat_readonly)

			// Blend Mode & Surface Settings
			blend_labels := [4]cstring{"Opaque", "Alpha Cutout", "Alpha Blend (Transparent)", "Additive"}
			cur_b := clamp(i32(mat_val.blend_mode), 0, 3)
			if im.ComboChar("Blend Mode", &cur_b, &blend_labels[0], 4) {
				mat_val.blend_mode = engine.Material_Blend_Mode(cur_b)
				if mat_val.blend_mode == .Alpha_Cutout && mat_val.alpha_cutoff <= 0.001 {
					mat_val.alpha_cutoff = 0.5
				}
				mat_changed = true
			}
			if mat_val.blend_mode == .Alpha_Cutout {
				if im.SliderFloat("Alpha Cutoff", &mat_val.alpha_cutoff, 0.01, 0.99, "%.2f") {
					mat_changed = true
				}
			}
			if im.Checkbox("Double Sided", &mat_val.double_sided) do mat_changed = true

			// Base Color & Texture
			if im.ColorEdit4("Base Color", &mat_val.color) do mat_changed = true
			if im.SliderFloat("Metallic", &mat_val.metallic, 0.0, 1.0, "%.2f") do mat_changed = true
			if im.SliderFloat("Roughness", &mat_val.roughness, 0.04, 1.0, "%.2f") do mat_changed = true
			if im.SliderFloat("AO Strength", &mat_val.ao_strength, 0.0, 1.0, "%.2f") do mat_changed = true
			if im.ColorEdit3("Emission", &mat_val.emission_color) do mat_changed = true
			if im.DragFloat("Emission Power", &mat_val.emission_intensity, 0.05, 0.0, 64.0, "%.2f") do mat_changed = true

			// Albedo Texture Selector
			tex_lbl := "None (Solid)"
			if !engine.asset_guid_is_empty(mat_val.texture) {
				if tp, tok := engine.asset_db_get_path(uuid.Identifier(mat_val.texture)); tok && tp != "" {
					tex_lbl = filepath.base(tp)
				}
			}
			if im.BeginCombo("Albedo Tex", fmt.ctprintf("%s", tex_lbl)) {
				im.SetNextItemWidth(-1)
				im.InputTextWithHint("##MgConnTexSearch", "Search textures...", cstring(&_mg_conn_tex_search_buf[0]), len(_mg_conn_tex_search_buf))
				terms := widgets.search_terms(strings.trim_right_null(string(_mg_conn_tex_search_buf[:])))
				if len(terms) == 0 && im.Selectable("[None]", engine.asset_guid_is_empty(mat_val.texture)) {
					mat_val.texture = {}; mat_changed = true
					for &gn in _studio_v2.graph.nodes {
						if gn.kind == .Sampler_Decl && gn.sampler_binding == 0 {
							gn.tex_guid = {}
							if gn.tex_path != "" { delete(gn.tex_path, _studio_v2.graph.allocator); gn.tex_path = "" }
						}
					}
				}
				for rt in collect_all_project_textures("", context.temp_allocator) {
					if len(terms) > 0 && !widgets.search_match(rt, terms) do continue
					if tid, tok := engine.asset_db_lookup_guid_any(rt); tok {
						if im.Selectable(fmt.ctprintf("%s (%s)", filepath.base(rt), filepath.dir(rt)), mat_val.texture == tid) {
							mat_val.texture = tid; mat_changed = true
							for &gn in _studio_v2.graph.nodes {
								if gn.kind == .Sampler_Decl && gn.sampler_binding == 0 {
									gn.tex_guid = tid
									if gn.tex_path != "" do delete(gn.tex_path, _studio_v2.graph.allocator)
									gn.tex_path = strings.clone(rt, _studio_v2.graph.allocator)
								}
							}
						}
					}
				}
				im.EndCombo()
			}

			// Extra Shader Texture Sampler Slots (bindings 1..9 from `.Sampler_Decl` nodes)
			_, ui_node_ident, ui_slot_by_node, ui_id_ok, _ := mat_v2_build_node_idents(&_studio_v2.graph, context.temp_allocator)
			has_extra_samplers := false
			for &gn in _studio_v2.graph.nodes {
				if gn.kind != .Sampler_Decl do continue
				sb := (ui_id_ok && (gn.id in ui_slot_by_node)) ? ui_slot_by_node[gn.id] : gn.sampler_binding
				if sb > 0 { has_extra_samplers = true; break }
			}
			if has_extra_samplers {
				im.Separator()
				im.TextColored(pal.status_info, "Shader Samplers (set=2, bindings 1..9)")
				for &gn in _studio_v2.graph.nodes {
					if gn.kind != .Sampler_Decl do continue
					sb := (ui_id_ok && (gn.id in ui_slot_by_node)) ? ui_slot_by_node[gn.id] : gn.sampler_binding
					if sb == 0 do continue
					sname := (ui_id_ok && (gn.id in ui_node_ident)) ? ui_node_ident[gn.id] : gn.var_name
					im.PushIDInt(gn.id)
					slbl := "None (White)"
					if !engine.asset_guid_is_empty(gn.tex_guid) {
						if tp, tok := engine.asset_db_get_path(uuid.Identifier(gn.tex_guid)); tok && tp != "" {
							slbl = filepath.base(tp)
						}
					}
					if im.BeginCombo(fmt.ctprintf("%s [b=%d]", sname, sb), fmt.ctprintf("%s", slbl)) {
						im.SetNextItemWidth(-1)
						im.InputTextWithHint("##MgExtraTexSearch", "Search textures...", cstring(&_mg_conn_tex_search_buf[0]), len(_mg_conn_tex_search_buf))
						terms := widgets.search_terms(strings.trim_right_null(string(_mg_conn_tex_search_buf[:])))
						if len(terms) == 0 && im.Selectable("[None]", engine.asset_guid_is_empty(gn.tex_guid)) {
							gn.tex_guid = {}
							if gn.tex_path != "" { delete(gn.tex_path, _studio_v2.graph.allocator); gn.tex_path = "" }
							for &mt in mat_val.textures {
								if mt.name == sname || mt.name == gn.var_name { mt.texture = {}; break }
							}
							mat_changed = true
						}
						for rt in collect_all_project_textures("", context.temp_allocator) {
							if len(terms) > 0 && !widgets.search_match(rt, terms) do continue
							if tid, tok := engine.asset_db_lookup_guid_any(rt); tok {
								if im.Selectable(fmt.ctprintf("%s (%s)", filepath.base(rt), filepath.dir(rt)), gn.tex_guid == tid) {
									gn.tex_guid = tid
									if gn.tex_path != "" do delete(gn.tex_path, _studio_v2.graph.allocator)
									gn.tex_path = strings.clone(rt, _studio_v2.graph.allocator)
									// Mirror onto connected Material.textures list immediately (temp-allocated slice)
									found_mt := false
									for &mt in mat_val.textures {
										if mt.name == sname || mt.name == gn.var_name { mt.texture = tid; found_mt = true; break }
									}
									if !found_mt {
										append(&mat_val.textures, engine.Material_Texture{
											name    = strings.clone(sname, context.temp_allocator),
											texture = tid,
										})
									}
									mat_changed = true
								}
							}
						}
						im.EndCombo()
					}
					im.PopID()
				}
			}

			// Live 0ms MaterialUBO Parameters
			if len(mat_val.properties) > 0 {
				im.Separator()
				im.TextColored(pal.status_info, "MaterialUBO Parameters (0ms Live)")
				for &mp, pi in mat_val.properties {
					im.PushIDInt(i32(pi))
					if im.DragFloat4(fmt.ctprintf("%s", mp.name), &mp.value, 0.02) {
						// Mirror left-inspector uniform edits onto matching graph Uniform_Param node so 0ms preview & Save stay 1:1!
						for &gn in _studio_v2.graph.nodes {
							if gn.kind != .Uniform_Param do continue
							uname := (ui_id_ok && (gn.id in ui_node_ident)) ? ui_node_ident[gn.id] : gn.var_name
							if uname == mp.name || gn.var_name == mp.name {
								gn.const_val = mp.value
								break
							}
						}
						mat_changed = true
					}
					im.PopID()
				}
			}
			im.EndDisabled()

			if mat_changed && !mat_readonly {
				if !_studio_v2.left_drag_undo_armed {
					_studio_v2_push_inspector_undo(active_mat_path, _studio_v2.active_mat_guid, mat_ptr^)
					_studio_v2.left_drag_undo_armed = true
				}
				save_and_preview_connected_material(active_mat_path, _studio_v2.active_mat_guid, mat_val, sync_graph = false)
				if !im.IsAnyItemActive() && !im.IsMouseDown(.Left) {
					_studio_v2.left_drag_undo_armed = false
				}
				_notify_material_saved()
			}

			if mat_doc := inspector.asset_doc_get(engine.asset_db_normalize_key(active_mat_path, context.temp_allocator)); mat_doc != nil {
				im.Separator()
				if im.CollapsingHeader("Raw Asset Inspector") {
					inspector.draw_asset_doc(mat_doc)
				}
			}
		}
		im.EndChild()

		if !_mat_left_shelf.collapsed && !_mat_left_shelf.animating {
			im.SameLine(0, 0)
			if widgets.splitter("##mat_v2_left_split", true, &left_w, &right_w, 250, 360) {
				_mat_left_pane_w = left_w
				_mat_left_shelf.expanded_size = left_w
			}
		}
		im.SameLine(0, 0)
	}

	if widgets.shelf_pull_tab_strip(
		"##mat_left_shelf_tab",
		.Left,
		_mat_left_shelf.collapsed,
		pane_h,
		_mat_left_shelf.collapsed ? "Expand Material Properties & Preview" : "Collapse Material Properties & Preview",
	) {
		_ = widgets.shelf_step_size(&_mat_left_shelf, _mat_left_pane_w, 250.0, max_left_w, dt, true)
	}
	im.SameLine(0, 0)

	im.BeginChild("##MatV2RightWorkspace", {0, pane_h}, {.Borders})
	_draw_shader_studio_v2_workspace()
	im.EndChild()
}

@(phase={key=engine.Phase.EditorShutdown, mode=Editor})
_material_studio_ui_shutdown :: proc() {
	_studio_v2.left_drag_undo_armed = false
}

@(menu_item={path="Window/Material Shader Graph", shortcut=""})
material_studio_window_open :: proc() {
	wnd.open("material_editor")
}
