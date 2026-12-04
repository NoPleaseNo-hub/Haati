package material_studio

import "base:runtime"
import "core:encoding/uuid"
import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strings"
import im "haati:external/odin-imgui"
import gfx "haati:engine/gfx"
import wnd "haati:editor/window"
import icons "haati:editor/icons"
import thm "haati:editor/theme"
import inspector "haati:editor/inspector"
import engine "haati:engine"
import widgets "haati:editor/widgets"

// ─────────────────────────────────────────────────────────────────────────────
// MATERIAL STUDIO MAIN WINDOW (@(editor_window id="material_editor"))
// ─────────────────────────────────────────────────────────────────────────────

@(private = "file") _mg_mat_sel_search_buf:  [128]u8
@(private = "file") _mg_conn_tex_search_buf: [128]u8

@(editor_window={id="material_editor", title="Material Shader Graph", icon="PALETTE", width=980, height=700})
material_studio_window_draw :: proc() {
	_ensure_mat_graph_init()
	_mat_sandbox_tick()
	_flush_pending_material_disk_write()

	_mat_ed_window_hovered = im.IsWindowHovered(im.HoveredFlags_RootAndChildWindows)
	_mat_ed_window_focused = im.IsWindowFocused(im.FocusedFlags_RootAndChildWindows)
	_mat_ed_focus_frame    = gfx.frame_index + 1

	pal := thm.palette()
	btn_assign  := thm.lerp_col(pal.bg_elevated, pal.status_success, pal.is_light ? 0.35 : 0.45)
	btn_drop    := thm.lerp_col(pal.bg_elevated, pal.accent, 0.22)

	if _active_mat_path_len <= 0 {
		if !_try_connect_material_from_selected_3d_object() {
			all_mats := _collect_all_project_materials(context.temp_allocator)
			for mp in all_mats {
				if strings.contains(mp, "DamagedHelmet.mat") {
					_ = _connect_material_editor_to_mat(mp)
					break
				}
			}
			if _active_mat_path_len <= 0 && len(all_mats) > 0 {
				_ = _connect_material_editor_to_mat(all_mats[0])
			}
		}
	}

	active_mat_path := ""
	if _active_mat_path_len > 0 {
		active_mat_path = _resolve_disk_path_from_db_path(string(_active_mat_path_buf[:_active_mat_path_len]), context.temp_allocator)
	}

	// ── TOP BANNER: CONNECTED MATERIAL (.MAT) BAR ───────────────────────────
	im.TextColoredUnformatted(pal.status_info, fmt.ctprintf("%s  Connected .mat:", icons.ICON_MD_PALETTE))
	im.SameLine()
	im.SetNextItemWidth(290)
	mat_combo_lbl: cstring = "[Select or Drop a .mat File]"
	if len(active_mat_path) > 0 {
		mat_combo_lbl = fmt.ctprintf("%s  (%s)", filepath.base(active_mat_path), filepath.dir(active_mat_path))
	}
	if im.BeginCombo("##ConnectedMatSelector", mat_combo_lbl) {
		terms := _mg_combo_search(_mg_mat_sel_search_buf[:], "##MgMatSelSearch", "Search .mat files...")
		all_mats := _collect_all_project_materials(context.temp_allocator)
		for mp in all_mats {
			if len(terms) > 0 && !widgets.search_match(mp, terms) do continue
			lbl := fmt.ctprintf("%s  (%s)", filepath.base(mp), filepath.dir(mp))
			if im.Selectable(lbl, mp == active_mat_path) {
				_ = _connect_material_editor_to_mat(mp)
				active_mat_path = _resolve_disk_path_from_db_path(string(_active_mat_path_buf[:_active_mat_path_len]), context.temp_allocator)
			}
		}
		im.EndCombo()
	}
	if im.BeginDragDropTarget() {
		if payload := im.AcceptDragDropPayload("ASSET_PATH"); payload != nil && payload.Data != nil && payload.DataSize > 0 {
			dropped_p := strings.trim_right_null(string(([^]u8)(payload.Data)[:payload.DataSize]))
			if strings.has_suffix(strings.to_lower(dropped_p, context.temp_allocator), ".mat") {
				_ = _connect_material_editor_to_mat(dropped_p)
				active_mat_path = _resolve_disk_path_from_db_path(string(_active_mat_path_buf[:_active_mat_path_len]), context.temp_allocator)
			}
		}
		im.EndDragDropTarget()
	}

	im.SameLine()
	if im.Button("Get .mat from Selected 3D Object") {
		if _try_connect_material_from_selected_3d_object() {
			active_mat_path = _resolve_disk_path_from_db_path(string(_active_mat_path_buf[:_active_mat_path_len]), context.temp_allocator)
		} else {
			_set_mat_graph_status("Selected 3D object has no .mat assigned yet (click 'Assign .mat to Selected 3D Object' to assign).")
		}
	}
	im.SameLine()
	if len(active_mat_path) > 0 {
		if m_id, m_ok := engine.asset_db_lookup_guid_any(active_mat_path); m_ok {
			im.PushStyleColorImVec4(.Button, btn_assign)
			if im.Button("Assign .mat to Selected 3D Object") {
				if _apply_material_guid_to_selected_scene_object(m_id) {
					_set_mat_graph_status(fmt.tprintf("Assigned '%s' to selected 3D object!", filepath.base(active_mat_path)))
					_record_overwatch(fmt.tprintf("Assigned '%s' to selected object", filepath.base(active_mat_path)))
				}
			}
			im.PopStyleColor(1)
			im.SameLine()
		}
	}
	if im.Button("+ New .mat") {
		_ = os.make_directory("assets")
		_ = os.make_directory("assets/materials")
		new_mat_path := "assets/materials/New_Material.mat"
		for idx in 1 ..= 99 {
			cand := fmt.tprintf("assets/materials/New_Material_%d.mat", idx)
			if !os.exists(cand) {
				new_mat_path = cand
				break
			}
		}
		new_mat: engine.Material
		engine.reset_Material(&new_mat)
		_ = engine.material_save_to_file(new_mat_path, new_mat)
		engine.cleanup_Material(&new_mat)
		engine.asset_db_request_refresh()
		_ = _connect_material_editor_to_mat(new_mat_path)
		active_mat_path = _resolve_disk_path_from_db_path(string(_active_mat_path_buf[:_active_mat_path_len]), context.temp_allocator)
		_record_overwatch(fmt.tprintf("Created new material '%s'", filepath.base(new_mat_path)))
	}

	im.Separator()

	// ── SPLIT VIEW: LEFT = .MAT INSPECTOR | SHELF TAB | RIGHT = NODE GRAPH CANVAS ─
	avail := im.GetContentRegionAvail()
	pane_h := max(avail.y, 40.0)
	dt := clamp(im.GetIO().DeltaTime, 0.001, 0.1)
	max_left_w := max(f32(240.0), avail.x - 320.0 - widgets.SHELF_TAB_THICKNESS - widgets.SPLITTER_SIZE)
	left_w := widgets.shelf_step_size(&_mat_left_shelf, _mat_left_pane_w, 240.0, max_left_w, dt, false)
	right_w := max(320.0, avail.x - left_w - widgets.SHELF_TAB_THICKNESS - (widgets.SPLITTER_SIZE if left_w > 4.0 else 0.0))

	if left_w > 4.0 {
		im.BeginChild("##ConnectedMatLeftInspector", {left_w, pane_h}, {.Borders})
	if len(active_mat_path) == 0 {
		im.TextColored(pal.status_warning, "No .mat file connected.")
		im.TextWrapped("Select a .mat file in the dropdown above or click '+ New .mat'.")
	} else {
		if active_mat_path != string(_last_refreshed_mat_buf[:_last_refreshed_mat_len]) {
			engine.asset_db_request_refresh()
			n_copy := min(len(active_mat_path), len(_last_refreshed_mat_buf))
			if n_copy > 0 do copy(_last_refreshed_mat_buf[:n_copy], active_mat_path[:n_copy])
			_last_refreshed_mat_len = n_copy
			_cached_best_tex_mat_len = 0
		}
		if mat_guid, m_ok := engine.asset_db_lookup_guid_any(active_mat_path); m_ok {
			if mat_ptr, l_ok := engine.material_load(mat_guid); l_ok && mat_ptr != nil {
				mat_val := mat_ptr^
				mat_changed := false

				im.TextColoredUnformatted(pal.status_success, fmt.ctprintf("%s", filepath.base(active_mat_path)))
				im.TextDisabledUnformatted(fmt.ctprintf("%s", active_mat_path))
				im.Separator()

				// ── 1. ALBEDO / BASE TEXTURE ──
				im.TextColored(pal.status_warning, "1. Base / Albedo Texture (.png / .jpg)")

				tex_name: string = "None (Solid Color)"
				if !engine.asset_guid_is_empty(mat_val.texture) {
					if tp, pok := engine.asset_db_get_path(uuid.Identifier(mat_val.texture)); pok && len(tp) > 0 {
						tex_name = filepath.base(_resolve_disk_path_from_db_path(tp, context.temp_allocator))
					} else {
						tex_name = "Assigned Texture"
					}
				}

				if !engine.asset_guid_is_empty(mat_val.texture) {
					if tex_obj, tok := engine.texture_load(mat_val.texture); tok && tex_obj != nil && tex_obj.gfx != nil && tex_obj.gfx.gpu != nil {
						tid := im.TextureID(uintptr(gfx.texture_imgui_id(tex_obj.gfx)))
						im.Image(im.TextureRef{_TexID = tid}, {84, 84})
						im.SameLine()
					}
				}
				im.BeginGroup()
				im.TextWrappedUnformatted(fmt.ctprintf("%s", tex_name))
				im.PushStyleColorImVec4(.Button, btn_drop)
				im.Button("Drop .png / .jpg Texture Here", {-1, 32})
				im.PopStyleColor(1)
				if im.BeginDragDropTarget() {
					if payload := im.AcceptDragDropPayload("ASSET_PATH"); payload != nil && payload.Data != nil && payload.DataSize > 0 {
						dropped_p := strings.trim_right_null(string(([^]u8)(payload.Data)[:payload.DataSize]))
						lo_d := strings.to_lower(dropped_p, context.temp_allocator)
						if strings.has_suffix(lo_d, ".png") || strings.has_suffix(lo_d, ".jpg") || strings.has_suffix(lo_d, ".jpeg") || strings.has_suffix(lo_d, ".bmp") {
							engine.asset_db_request_refresh()
							_cached_best_tex_mat_len = 0
							if tid, tok := engine.asset_db_lookup_guid_any(dropped_p); tok {
								mat_val.texture = tid
								mat_changed = true
							}
						}
					}
					im.EndDragDropTarget()
				}
				im.EndGroup()

				im.SetNextItemWidth(-1)
				if im.BeginCombo("##ConnectedMatTexCombo", strings.clone_to_cstring(tex_name, context.temp_allocator)) {
					terms := _mg_combo_search(_mg_conn_tex_search_buf[:], "##MgConnTexSearch", "Search textures...")
					if len(terms) == 0 && im.Selectable("[None - Solid Color]", engine.asset_guid_is_empty(mat_val.texture)) {
						mat_val.texture = {}
						mat_changed = true
					}
					all_texs := _collect_all_project_textures(filepath.dir(active_mat_path), context.temp_allocator)
					for rel_t in all_texs {
						if len(terms) > 0 && !widgets.search_match(rel_t, terms) do continue
						if tid, tok := engine.asset_db_lookup_guid_any(rel_t); tok {
							disp_lbl := fmt.ctprintf("%s  (%s)", filepath.base(rel_t), filepath.dir(rel_t))
							if im.Selectable(disp_lbl, mat_val.texture == tid) {
								mat_val.texture = tid
								mat_changed = true
							}
						}
					}
					im.EndCombo()
				}

				if get_selected_file_path != nil {
					if sel_p, s_ok := get_selected_file_path(context.temp_allocator); s_ok && len(sel_p) > 0 {
						lo_ext := strings.to_lower(filepath.ext(sel_p), context.temp_allocator)
						if lo_ext == ".png" || lo_ext == ".jpg" || lo_ext == ".jpeg" || lo_ext == ".bmp" {
							im.PushStyleColorImVec4(.Button, btn_assign)
							if im.Button(fmt.ctprintf("Use Selected Explorer Texture: %s", filepath.base(sel_p)), {-1, 24}) {
								if tid, tok := engine.asset_db_lookup_guid_any(sel_p); tok {
									mat_val.texture = tid
									mat_changed = true
								}
							}
							im.PopStyleColor(1)
						}
					}
				}

				if active_mat_path != string(_cached_best_tex_mat_buf[:_cached_best_tex_mat_len]) {
					bt := _find_best_matching_texture_in_folder(active_mat_path, context.temp_allocator)
					nm := min(len(active_mat_path), len(_cached_best_tex_mat_buf))
					if nm > 0 do copy(_cached_best_tex_mat_buf[:nm], active_mat_path[:nm])
					_cached_best_tex_mat_len = nm
					nr := min(len(bt), len(_cached_best_tex_res_buf))
					if nr > 0 do copy(_cached_best_tex_res_buf[:nr], bt[:nr])
					_cached_best_tex_res_len = nr
				}
				best_folder_tex := string(_cached_best_tex_res_buf[:_cached_best_tex_res_len])
				if len(best_folder_tex) > 0 {
					if im.Button(fmt.ctprintf("Auto-Fix Texture (%s)", filepath.base(best_folder_tex)), {-1, 23}) {
						if tid, tok := engine.asset_db_lookup_guid_any(best_folder_tex); tok {
							mat_val.texture = tid
							mat_val.color   = {1, 1, 1, 1}
							mat_changed = true
						}
					}
				}
				if !engine.asset_guid_is_empty(mat_val.texture) {
					if im.SmallButton("Clear Texture (Solid Color)") {
						mat_val.texture = {}
						mat_changed = true
					}
				}

				im.Spacing()
				im.Separator()

				// ── 2. PBR SURFACE & HDR EMISSIVE ──
				im.TextColored(pal.status_warning, "2. PBR Surface & HDR Emissive")
				if !engine.asset_guid_is_empty(mat_val.custom_shader) {
					im.TextColored(pal.status_warning, "Custom .glsl shader is active (overrides built-in PBR & Emission)")
					if im.SmallButton("Switch to Built-in PBR Lit") {
						mat_val.custom_shader = {}
						mat_changed = true
					}
				}
				shader_names := [2]cstring{"Unlit (Flat)", "Lit (PBR + Shadows + GI)"}
				sh_idx := clamp(i32(mat_val.shader), 0, 1)
				im.SetNextItemWidth(-1)
				if im.ComboChar("##ConnectedMatShader", &sh_idx, raw_data(shader_names[:]), 2) {
					mat_val.shader = engine.Material_Shader(sh_idx)
					mat_changed = true
				}

				if im.ColorEdit4("Base Color / Tint", &mat_val.color) {
					mat_changed = true
				}
				if im.Checkbox("Double Sided", &mat_val.double_sided) {
					mat_changed = true
				}
				pbr_or_em_edited := false
				if widgets.drag_float_ue("Metallic", &mat_val.metallic, 0.005, true, 0.0, 1.0, "%.2f") {
					mat_changed = true
					pbr_or_em_edited = true
				}
				if widgets.drag_float_ue("Roughness", &mat_val.roughness, 0.005, true, 0.04, 1.0, "%.2f") {
					mat_changed = true
					pbr_or_em_edited = true
				}
				if widgets.drag_float_ue("Normal Scale", &mat_val.normal_scale, 0.01, true, 0.0, 16.0, "%.2f") {
					mat_changed = true
					pbr_or_em_edited = true
				}
				if widgets.drag_float_ue("AO Strength", &mat_val.ao_strength, 0.005, true, 0.0, 1.0, "%.2f") {
					mat_changed = true
					pbr_or_em_edited = true
				}
				if widgets.drag_float_ue("Alpha Cutoff", &mat_val.alpha_cutoff, 0.005, true, 0.0, 1.0, "%.2f") {
					mat_changed = true
					pbr_or_em_edited = true
				}
				im.Spacing()
				im.TextColored(pal.status_warning, "HDR Emission (Values >= 1 Trigger Bloom)")
				if im.ColorEdit3("Emission Color", &mat_val.emission_color) {
					mat_changed = true
					pbr_or_em_edited = true
				}
				if widgets.drag_float_ue("Emission Power", &mat_val.emission_intensity, 0.05, true, 0.0, 10000.0, "%.2f") {
					mat_changed = true
					pbr_or_em_edited = true
				}
				for pwr in ([6]f32{0, 1, 2, 4, 8, 16}) {
					if pwr > 0 do im.SameLine()
					if im.SmallButton(fmt.ctprintf("%.0f", pwr)) {
						mat_val.emission_intensity = pwr
						mat_changed = true
						pbr_or_em_edited = true
					}
				}
				if pbr_or_em_edited {
					if !engine.asset_guid_is_empty(mat_val.custom_shader) {
						if sp, sok := engine.asset_db_get_path(uuid.Identifier(mat_val.custom_shader)); sok && len(sp) > 0 {
							if strings.has_suffix(strings.to_lower(sp, context.temp_allocator), "_graph.glsl") {
								mat_val.custom_shader = {}
							}
						}
					}
					if mat_val.emission_intensity > 0.001 && mat_val.emission_color == {0, 0, 0} {
						max_c := max(mat_val.color.r, max(mat_val.color.g, mat_val.color.b))
						mat_val.emission_color = {mat_val.color.r, mat_val.color.g, mat_val.color.b} if max_c > 0.02 else {1, 1, 1}
					}
				}
				if im.SmallButton("Reset Tint White") {
					mat_val.color = {1, 1, 1, 1}
					mat_changed = true
				}
				im.SameLine()
				if im.SmallButton("Reset to Built-in PBR Lit") {
					fresh: engine.Material
					engine.reset_Material(&fresh)
					fresh.texture      = mat_val.texture
					fresh.normal_map   = mat_val.normal_map
					fresh.orm_map      = mat_val.orm_map
					fresh.emissive_map = mat_val.emissive_map
					if len(mat_val.graph_json) > 0 {
						prev_a := context.allocator
						context.allocator = runtime.default_allocator()
						fresh.graph_json = strings.clone(mat_val.graph_json)
						context.allocator = prev_a
					}
					_save_and_preview_connected_material(active_mat_path, mat_guid, fresh, sync_graph = true)
					_notify_material_saved()
					prev_c := context.allocator
					context.allocator = runtime.default_allocator()
					engine.cleanup_Material(&fresh)
					context.allocator = prev_c
					mat_changed = false
					_record_overwatch(fmt.tprintf("Reset '%s' to Built-in PBR Lit", filepath.base(active_mat_path)))
				}

				// ── 3. NAMED GRAPH PARAMETERS ──
				im.Spacing()
				im.Separator()
				im.TextColored(pal.status_warning, "3. Named Material Parameters")
				param_count := 0
				param_changed_from_insp := false
				for &gn in _mat_graph.nodes {
					if gn.kind != .Named_Param do continue
					param_count += 1
					im.PushIDInt(gn.id)
					pname := _node_param_name(&gn)
					switch gn.param_type {
					case .Float_Param:
						if widgets.drag_float_ue(strings.clone_to_cstring(pname, context.temp_allocator), &gn.scalar_val, 0.02, gn.clamp_enabled, gn.clamp_min, gn.clamp_max, "%.2f") {
							param_changed_from_insp = true
						}
					case .Bool_Switch:
						if im.Checkbox(strings.clone_to_cstring(pname, context.temp_allocator), &gn.param_bool) {
							gn.scalar_val           = 1.0 if gn.param_bool else 0.0
							param_changed_from_insp = true
						}
					case .Vec2_Param:
						v2 := [2]f32{gn.col_a.x, gn.col_a.y}
						if widgets.drag_float2_ue(strings.clone_to_cstring(pname, context.temp_allocator), &v2, 0.02, false, 0, 0, "%.2f") {
							gn.col_a.x              = v2.x
							gn.col_a.y              = v2.y
							param_changed_from_insp = true
						}
					case .Vec3_Param:
						v3 := [3]f32{gn.col_a.x, gn.col_a.y, gn.col_a.z}
						if widgets.drag_float3_ue(strings.clone_to_cstring(pname, context.temp_allocator), &v3, 0.02, false, 0, 0, "%.2f") {
							gn.col_a.x              = v3.x
							gn.col_a.y              = v3.y
							gn.col_a.z              = v3.z
							param_changed_from_insp = true
						}
					case .Vec4_Param:
						if im.ColorEdit4(strings.clone_to_cstring(pname, context.temp_allocator), &gn.col_a, {.NoInputs}) {
							param_changed_from_insp = true
						}
					}
					im.PopID()
				}
				if param_count == 0 {
					im.TextDisabled("No Named Parameter nodes in graph yet.")
				}
				if im.SmallButton("+ Float") { _ = _spawn_mat_graph_node(.Named_Param, {40, 200}, "", .Float_Param) }
				im.SameLine()
				if im.SmallButton("+ Bool")  { _ = _spawn_mat_graph_node(.Named_Param, {40, 230}, "", .Bool_Switch) }
				im.SameLine()
				if im.SmallButton("+ Vec2")  { _ = _spawn_mat_graph_node(.Named_Param, {40, 260}, "", .Vec2_Param) }
				im.SameLine()
				if im.SmallButton("+ Vec3")  { _ = _spawn_mat_graph_node(.Named_Param, {40, 290}, "", .Vec3_Param) }
				im.SameLine()
				if im.SmallButton("+ Vec4")  { _ = _spawn_mat_graph_node(.Named_Param, {40, 320}, "", .Vec4_Param) }
				if param_changed_from_insp {
					_mat_graph.preview_dirty = true
					_ = _save_mat_graph_to_connected_mat(force_bake = false)
					_notify_material_saved()
				}

				if mat_changed {
					_save_and_preview_connected_material(active_mat_path, mat_guid, mat_val, sync_graph = true)
					_notify_material_saved()
				}

				// ── 4. CUSTOM .GLSL SHADER & RAW UNIFORMS ──
				mat_doc := inspector.asset_doc_get(engine.asset_db_normalize_key(active_mat_path, context.temp_allocator))
				if mat_doc != nil {
					im.Spacing()
					im.Separator()
					if im.CollapsingHeader("4. Custom Shader (.glsl) & Raw Uniforms") {
						inspector.draw_asset_doc(mat_doc)
					}
				}
			} else {
				im.TextColored(pal.status_error, "Failed to parse .mat file.")
				if im.Button("Repair / Reset .mat File Now", {-1, 26}) {
					repaired: engine.Material
					engine.reset_Material(&repaired)
					best_t := _find_best_matching_texture_in_folder(active_mat_path, context.temp_allocator)
					if len(best_t) > 0 {
						if tid, tok := engine.asset_db_lookup_guid_any(best_t); tok {
							repaired.texture = tid
						}
					}
					_save_and_preview_connected_material(active_mat_path, mat_guid, repaired, sync_graph = true)
				}
			}
		}
	}
		im.EndChild()

		if !_mat_left_shelf.collapsed && !_mat_left_shelf.animating {
			im.SameLine(0, 0)
			if widgets.splitter("##mat_graph_split", true, &left_w, &right_w, 240, 320) {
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
		_mat_left_shelf.collapsed ? "Expand Material Properties Shelf" : "Collapse Material Properties Shelf",
	) {
		_ = widgets.shelf_step_size(&_mat_left_shelf, _mat_left_pane_w, 240.0, max_left_w, dt, true)
	}
	im.SameLine(0, 0)

	im.BeginChild("##ConnectedMatRightNodeGraph", {0, pane_h}, {.Borders})
	_draw_visual_material_node_graph_tab()
	im.EndChild()
}

@(menu_item={path="Window/Material Shader Graph", shortcut=""})
material_studio_window_open :: proc() {
	wnd.open("material_editor")
}
