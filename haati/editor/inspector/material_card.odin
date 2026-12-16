package inspector

// Godot-inspired Material Resource Cards, Visual Texture Swatch Cards with
// searchable Thumbnail Grid Picker, and grouped inline Material Inspector.
//
// Zero package cycles: top-level `editor` installs `inspector_thumbnail_get`
// and `inspector_open_material_fn` at startup (`project_selection_state.odin`).

import "core:encoding/uuid"
import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:reflect"
import "core:slice"
import "core:strings"
import icons "haati:editor/icons"
import thm "haati:editor/theme"
import "../undo"
import widgets "haati:editor/widgets"
import engine "../../engine"
import gfx "../../engine/gfx"
import "haati:engine_editor/asset_pipeline"
import im "haati:external/odin-imgui"

// Cross-editor hooks wired by L5 `editor/project_selection_state.odin`.
inspector_thumbnail_get:    proc(path: string) -> (id: rawptr, ok: bool)
inspector_open_material_fn: proc(mat_path: string)

@(private = "package")
_Tex_Picker_Scope :: enum u8 {
	All     = 0,
	Project = 1,
	Engine  = 2,
}

@(private = "file") _tex_picker_scope: _Tex_Picker_Scope = .All
@(private = "file") _mat_picker_scope: _Tex_Picker_Scope = .All

// Scratch handoff for `field_edit_row` material card drawer wrappers.
@(private = "package") _mat_card_allow_remove:   bool = false
@(private = "package") _mat_card_last_expanded:  bool = false
@(private = "package") _mat_card_last_remove:    bool = false

// `field_edit_row`-compatible drawer wrapper for Godot-style Material Resource Cards.
_draw_material_card_property :: proc(ptr: rawptr, tid: typeid, label: cstring) {
	_ = tid
	guid_ptr := cast(^engine.Asset_GUID)ptr
	slot_lbl := label != nil ? string(label) : ""
	_mat_card_last_expanded, _mat_card_last_remove = draw_material_card_slot(guid_ptr, slot_lbl, _mat_card_allow_remove)
}

// Returns true when `current_field_ext_filter` specifically targets `.mat` material assets.
_ext_is_material_filter :: proc() -> bool {
	if current_field_ext_filter == "" do return false
	rem := current_field_ext_filter
	has_mat := false
	for tok in strings.split_iterator(&rem, ",") {
		t := strings.to_lower(strings.trim_space(tok), context.temp_allocator)
		if t == "mat" || t == "material" {
			has_mat = true
		} else if t != "" {
			return false
		}
	}
	return has_mat
}

// Returns true when `current_field_ext_filter` targets image/texture assets.
_ext_is_image_filter :: proc() -> bool {
	if current_field_ext_filter == "" do return false
	rem := current_field_ext_filter
	has_img := false
	for tok in strings.split_iterator(&rem, ",") {
		t := strings.to_lower(strings.trim_space(tok), context.temp_allocator)
		switch t {
		case "png", "jpg", "jpeg", "bmp", "tga", "dds", "webp", "gif":
			has_img = true
		case "":
		case:
			return false
		}
	}
	return has_img
}

// Classifies an asset-DB path into Engine (`packages/...`) vs Project (`assets/...`).
@(private = "package")
_asset_path_is_engine :: proc(path: string) -> bool {
	return engine.path_is_readonly_engine_asset(path)
}

// Counts how many renderer material slots in the live world share `guid`.
@(private = "file")
_count_material_users_in_world :: proc(guid: engine.Asset_GUID) -> int {
	if engine.asset_guid_is_empty(guid) do return 0
	w := engine.ctx_world()
	if w == nil do return 0
	count := 0
	mr_it := engine.pool_iterator(engine.mesh_renderers(w))
	for mr, _ in engine.pool_next(&mr_it) {
		for mg in mr.materials {
			if mg == guid {
				count += 1
				break
			}
		}
	}
	smr_it := engine.pool_iterator(engine.skinned_mesh_renderers(w))
	for smr, _ in engine.pool_next(&smr_it) {
		for mg in smr.materials {
			if mg == guid {
				count += 1
				break
			}
		}
	}
	return count
}

// Creates a new `.mat` asset on disk under `assets/materials/` (cloning `src_guid`
// when provided so "Make Unique" preserves all live & unsaved edits!), registers it
// in AssetDB immediately, and returns its new GUID and path.
create_material_asset_on_disk :: proc(
	src_guid: engine.Asset_GUID = {},
	base_stem := "New_Material",
	albedo_tex: engine.Asset_GUID = {},
	alloc := context.temp_allocator,
) -> (new_guid: engine.Asset_GUID, new_path: string, ok: bool) {
	_ = os.make_directory_all("assets/materials")

	stem := strings.trim_space(base_stem)
	if stem == "" do stem = "New_Material"
	cand := fmt.tprintf("assets/materials/%s.mat", stem)
	if os.exists(cand) {
		cand = ""
		for idx in 1 ..= 9999 {
			try_p := fmt.tprintf("assets/materials/%s_%d.mat", stem, idx)
			if !os.exists(try_p) {
				cand = try_p
				break
			}
		}
	}
	if cand == "" do return {}, "", false

	new_mat: engine.Material
	copied := false
	if !engine.asset_guid_is_empty(src_guid) {
		// Prefer open Asset_Doc so unsaved inline edits are preserved by Make Unique!
		if src_p, pok := engine.asset_db_get_path(uuid.Identifier(src_guid)); pok && src_p != "" {
			if doc := asset_doc_get(src_p); doc != nil && doc.data.id == typeid_of(engine.Material) && doc.data.data != nil {
				new_mat = engine.material_clone((^engine.Material)(doc.data.data)^, context.temp_allocator)
				copied = true
			}
		}
		if !copied {
			if mp, mok := engine.material_load(src_guid); mok && mp != nil {
				new_mat = engine.material_clone(mp^, context.temp_allocator)
				copied = true
			}
		}
	}
	if !copied {
		engine.reset_Material(&new_mat)
	}
	if !engine.asset_guid_is_empty(albedo_tex) {
		new_mat.texture = albedo_tex
	}

	if !engine.material_save_to_file(cand, new_mat) {
		return {}, "", false
	}
	reg_guid, reg_ok := asset_pipeline.asset_db_register_file(cand)
	if !reg_ok {
		if g2, ok2 := engine.asset_db_get_guid(cand); ok2 {
			reg_guid = engine.Asset_GUID(g2)
			reg_ok = true
		}
	}
	if !reg_ok do return {}, "", false
	return reg_guid, strings.clone(cand, alloc), true
}

// Draws a checkerboard background inside `[p0, p1]` for transparent thumbnails.
@(private = "package")
_draw_swatch_checkerboard :: proc(dl: ^im.DrawList, p0, p1: im.Vec2, cell: f32 = 6.0) {
	c_a := im.GetColorU32ImVec4({0.22, 0.24, 0.28, 1.0})
	c_b := im.GetColorU32ImVec4({0.14, 0.16, 0.20, 1.0})
	im.DrawList_AddRectFilled(dl, p0, p1, c_b, 3.0)
	y := p0.y
	row := 0
	for y < p1.y {
		x := p0.x
		col := row & 1
		y2 := min(y + cell, p1.y)
		for x < p1.x {
			x2 := min(x + cell, p1.x)
			if (col & 1) == 0 {
				im.DrawList_AddRectFilled(dl, {x, y}, {x2, y2}, c_a)
			}
			x += cell
			col += 1
		}
		y += cell
		row += 1
	}
}

// Resolves a GPU ImGui texture ID for a texture GUID or asset path (non-blocking).
@(private = "file")
_resolve_asset_preview_tex :: proc(guid: engine.Asset_GUID, path: string, load_tex_direct := false) -> (tex_id: im.TextureID, w, h: i32, ok: bool) {
	if path != "" && inspector_thumbnail_get != nil {
		if tid, tok := inspector_thumbnail_get(path); tok && tid != nil {
			// Grab dimensions cheaply if texture is already loaded
			if load_tex_direct && !engine.asset_guid_is_empty(guid) {
				if t, t_ok := engine.texture_load(guid); t_ok && t != nil {
					return im.TextureID(uintptr(tid)), t.width, t.height, true
				}
			}
			return im.TextureID(uintptr(tid)), 0, 0, true
		}
	}
	if load_tex_direct && !engine.asset_guid_is_empty(guid) {
		if t, t_ok := engine.texture_load(guid); t_ok && t != nil && t.gfx != nil {
			if raw := gfx.texture_imgui_id(t.gfx); raw != nil {
				return im.TextureID(uintptr(raw)), t.width, t.height, true
			}
		}
	}
	return 0, 0, 0, false
}

// ─────────────────────────────────────────────────────────────
// VISUAL TEXTURE SWATCH CARD + SEARCHABLE THUMBNAIL GRID PICKER
// ─────────────────────────────────────────────────────────────

draw_texture_swatch_property :: proc(guid_ptr: ^engine.Asset_GUID, label: cstring) {
	guid_val := uuid.Identifier(guid_ptr^)
	has_value := guid_val != (uuid.Identifier{}) && !current_field_mixed
	p := thm.palette()
	readonly := engine.inspector_is_readonly()

	tex_path := ""
	display := "None (Solid)"
	if current_field_mixed {
		display = MIXED_VALUE_TEXT
	} else if has_value {
		if tp, tok := engine.asset_db_get_path(guid_val); tok && tp != "" {
			tex_path = tp
			display = filepath_base(tp)
		} else {
			display = fmt.tprintf("%v", guid_val)
		}
	}

	popup_id := strings.clone_to_cstring(fmt.tprintf("tex_grid_picker##%s", label), context.temp_allocator)
	field_row(label)

	fh := im.GetFrameHeight()
	swatch_sz := max(fh + 8.0, 28.0)
	btn_w := fh
	actions_w := btn_w + (has_value ? (btn_w * 2.0 + 4.0) : 0.0)
	avail := im.GetContentRegionAvail().x
	card_w := max(avail - actions_w - current_field_trailing_w - 4.0, 72.0)

	dl := im.GetWindowDrawList()
	p0 := im.GetCursorScreenPos()
	p1 := im.Vec2{p0.x + card_w, p0.y + swatch_sz}

	// Clickable texture swatch + name well (opens visual grid picker on click, accepts drag-drop)
	open_picker := false
	if im.InvisibleButton(fmt.ctprintf("##tex_swatch_%s", label), {card_w, swatch_sz}) && !readonly {
		open_picker = true
	}
	hov := im.IsItemHovered()
	bg_col := hov ? p.bg_hover : p.bg_elevated
	brd_col := hov ? p.accent : p.border_subtle
	im.DrawList_AddRectFilled(dl, p0, p1, im.GetColorU32ImVec4(bg_col), 4.0)
	im.DrawList_AddRect(dl, p0, p1, im.GetColorU32ImVec4(brd_col), 4.0)

	// Thumbnail box on the left of the swatch card
	pad := f32(2.0)
	t0 := im.Vec2{p0.x + pad, p0.y + pad}
	t1 := im.Vec2{p0.x + swatch_sz - pad, p0.y + swatch_sz - pad}
	_draw_swatch_checkerboard(dl, t0, t1, 5.0)
	tw, th: i32
	if has_value {
		if tid, w, h, tok := _resolve_asset_preview_tex(guid_ptr^, tex_path, load_tex_direct = true); tok && tid != 0 {
			tw, th = w, h
			im.DrawList_AddImage(dl, im.TextureRef{_TexID = tid}, t0, t1)
		} else {
			im.DrawList_AddRectFilled(dl, t0, t1, im.GetColorU32ImVec4(thm.with_alpha(p.accent, 0.35)), 2.0)
		}
	}
	im.DrawList_AddRect(dl, t0, t1, im.GetColorU32ImVec4(p.border_strong), 2.0)

	// Filename + optional resolution text
	txt_x := t1.x + 6.0
	txt_max_x := p1.x - 4.0
	if txt_max_x > txt_x + 8.0 {
		im.DrawList_PushClipRect(dl, {txt_x, p0.y}, {txt_max_x, p1.y}, true)
		line_h := im.GetTextLineHeight()
		if tw > 0 && th > 0 {
			im.DrawList_AddText(dl, {txt_x, p0.y + 1.0}, im.GetColorU32ImVec4(p.text_primary), widgets.temp_cstr(display))
			dim_str := fmt.ctprintf("%dx%d  %s", tw, th, _asset_path_is_engine(tex_path) ? "Engine" : "Project")
			im.DrawList_AddText(dl, {txt_x, p0.y + line_h}, im.GetColorU32ImVec4(p.text_muted), dim_str)
		} else {
			ty := p0.y + (swatch_sz - line_h) * 0.5
			col := has_value ? p.text_primary : p.text_muted
			im.DrawList_AddText(dl, {txt_x, ty}, im.GetColorU32ImVec4(col), widgets.temp_cstr(display))
		}
		im.DrawList_PopClipRect(dl)
	}

	if hov {
		if has_value && tex_path != "" {
			widgets.tooltip(fmt.ctprintf("%s\nClick to browse Texture Grid  •  Drop image file here", tex_path))
		} else {
			widgets.tooltip("Click to browse Texture Grid  •  Drop .png / .jpg / .dds here")
		}
	}

	// Accept drag-drop of image files from File Explorer
	if !readonly && im.BeginDragDropTarget() {
		if payload := im.AcceptDragDropPayload("ASSET_PATH"); payload != nil && payload.Data != nil && payload.DataSize > 0 {
			dropped := strings.trim_right_null(string((cast([^]u8)payload.Data)[:payload.DataSize]))
			if _ext_filter_matches(dropped) {
				if ng, gok := engine.asset_db_lookup_guid_any(dropped); gok {
					guid_ptr^ = ng
					mark_inspector_changed()
				}
			}
		}
		im.EndDragDropTarget()
	}

	// Compact trailing buttons: Locate (when set), Clear (when set), Grid Pick
	btn_y_off := max((swatch_sz - fh) * 0.5, 0.0)
	if has_value {
		im.SameLine(0, 2)
		im.SetCursorPosY(im.GetCursorPosY() + btn_y_off)
		if widgets.icon_button_centered(icons.ICON_MD_FOLDER_OPEN, fmt.ctprintf("##tloc_%s", label), {btn_w, fh}) {
			engine.inspector_request_ping_asset(guid_ptr^)
		}
		widgets.tooltip("Locate texture in File Explorer")

		im.SameLine(0, 2)
		im.SetCursorPosY(im.GetCursorPosY() + btn_y_off)
		if readonly do im.BeginDisabled()
		if widgets.icon_button_centered(ICON_MD_CLOSE, fmt.ctprintf("##tclr_%s", label), {btn_w, fh}) && !readonly {
			guid_ptr^ = {}
			mark_inspector_changed()
		}
		if readonly do im.EndDisabled()
		widgets.tooltip("Clear texture")
	}

	im.SameLine(0, 2)
	im.SetCursorPosY(im.GetCursorPosY() + btn_y_off)
	if readonly do im.BeginDisabled()
	if widgets.icon_button_centered(icons.ICON_MD_GRID_VIEW, fmt.ctprintf("##tpick_%s", label), {btn_w, fh}) && !readonly {
		open_picker = true
	}
	if readonly do im.EndDisabled()
	widgets.tooltip("Pick Texture (Visual Thumbnail Grid)")

	if open_picker {
		im.OpenPopup(popup_id)
	}

	// Visual Thumbnail Grid Picker Popup
	im.SetNextWindowSizeConstraints({356, 260}, {460, 460})
	if im.BeginPopup(popup_id) {
		search := _picker_search_bar()
		// Scope filter pills: [All] [Project] [Engine]
		_draw_picker_scope_tabs("##tex_scope", &_tex_picker_scope)
		im.SameLine(0, 8)
		if im.SmallButton("None (Clear)") {
			guid_ptr^ = {}
			mark_inspector_changed()
			im.CloseCurrentPopup()
		}
		if has_value {
			im.SameLine(0, 4)
			if im.SmallButton(fmt.ctprintf("%s Locate", icons.ICON_MD_FOLDER_OPEN)) {
				engine.inspector_request_ping_asset(guid_ptr^)
			}
		}
		im.Separator()

		Tex_Cand :: struct {
			path:      string,
			base:      string,
			guid:      engine.Asset_GUID,
			is_engine: bool,
		}
		cands := make([dynamic]Tex_Cand, 0, 64, context.temp_allocator)
		for path, raw_g in engine.asset_db.path_to_guid {
			if !_ext_filter_matches(path) do continue
			is_eng := _asset_path_is_engine(path)
			if _tex_picker_scope == .Project && is_eng do continue
			if _tex_picker_scope == .Engine && !is_eng do continue
			base := filepath_base(path)
			if len(search) > 0 && !widgets.search_match(path, search) && !widgets.search_match(base, search) {
				continue
			}
			append(&cands, Tex_Cand{path = path, base = base, guid = engine.Asset_GUID(raw_g), is_engine = is_eng})
		}
		slice.sort_by(cands[:], proc(a, b: Tex_Cand) -> bool {
			if a.is_engine != b.is_engine do return !a.is_engine // Project textures first!
			return a.path < b.path
		})

		if im.BeginChild("##tex_grid_scroll", {0, 290}, {}) {
			if len(cands) == 0 {
				im.TextDisabledUnformatted("(No matching textures found)")
			} else {
				cell_w := f32(78.0)
				cell_h := f32(86.0)
				thumb_d := f32(62.0)
				gap := f32(6.0)
				reg_w := max(im.GetContentRegionAvail().x, cell_w)
				cols := max(int((reg_w + gap) / (cell_w + gap)), 1)
				gdl := im.GetWindowDrawList()
				direct_loads := 0

				for cand, ci in cands {
					if (ci % cols) != 0 {
						im.SameLine(0, gap)
					}
					im.PushIDInt(i32(ci))
					cp0 := im.GetCursorScreenPos()
					cp1 := im.Vec2{cp0.x + cell_w, cp0.y + cell_h}
					is_sel := has_value && cand.guid == guid_ptr^

					if im.InvisibleButton("##tc", {cell_w, cell_h}) {
						guid_ptr^ = cand.guid
						mark_inspector_changed()
						im.CloseCurrentPopup()
					}
					chov := im.IsItemHovered()
					cbg := is_sel ? thm.with_alpha(p.accent, 0.22) : (chov ? p.bg_hover : p.bg_elevated)
					cbrd := is_sel ? p.accent : (chov ? p.border_strong : p.border_subtle)
					im.DrawList_AddRectFilled(gdl, cp0, cp1, im.GetColorU32ImVec4(cbg), 5.0)
					im.DrawList_AddRect(gdl, cp0, cp1, im.GetColorU32ImVec4(cbrd), 5.0, is_sel ? 1.8 : 1.0)

					// Thumbnail
					tp0 := im.Vec2{cp0.x + (cell_w - thumb_d) * 0.5, cp0.y + 4.0}
					tp1 := im.Vec2{tp0.x + thumb_d, tp0.y + thumb_d}
					_draw_swatch_checkerboard(gdl, tp0, tp1, 6.0)
					allow_direct := im.IsItemVisible() && direct_loads < 8
					if tid, _, _, tok := _resolve_asset_preview_tex(cand.guid, cand.path, load_tex_direct = allow_direct); tok && tid != 0 {
						im.DrawList_AddImage(gdl, im.TextureRef{_TexID = tid}, tp0, tp1)
						if allow_direct do direct_loads += 1
					}
					// Subtle E/P origin dot
					badge_col := cand.is_engine ? p.status_warning : p.status_info
					im.DrawList_AddCircleFilled(gdl, {tp1.x - 5.0, tp0.y + 5.0}, 3.5, im.GetColorU32ImVec4(badge_col))

					// Clipped basename below thumbnail
					im.DrawList_PushClipRect(gdl, {cp0.x + 3.0, tp1.y + 2.0}, {cp1.x - 3.0, cp1.y - 2.0}, true)
					im.DrawList_AddText(gdl, {cp0.x + 4.0, tp1.y + 3.0}, im.GetColorU32ImVec4(p.text_primary), widgets.temp_cstr(cand.base))
					im.DrawList_PopClipRect(gdl)

					if chov {
						widgets.tooltip(fmt.ctprintf("%s\n[%s]", cand.path, cand.is_engine ? "Engine Asset" : "Project Asset"))
					}
					im.PopID()
				}
			}
		}
		im.EndChild()
		im.EndPopup()
	}
}

@(private = "package")
_draw_picker_scope_tabs :: proc(id: cstring, scope: ^_Tex_Picker_Scope) {
	p := thm.palette()
	im.PushID(id)
	defer im.PopID()
	labels := [3]cstring{"All", "Project", "Engine"}
	for lbl, i in labels {
		if i > 0 do im.SameLine(0, 3)
		active := scope^ == _Tex_Picker_Scope(i)
		if active {
			im.PushStyleColorImVec4(.Button, p.accent_soft)
			im.PushStyleColorImVec4(.Text, p.accent)
		}
		if im.SmallButton(lbl) {
			scope^ = _Tex_Picker_Scope(i)
		}
		if active do im.PopStyleColor(2)
	}
}

// ─────────────────────────────────────────────────────────────
// GODOT-STYLE CLICKABLE MATERIAL RESOURCE CARD
// ─────────────────────────────────────────────────────────────

// Draws a Godot-inspired clickable Material Resource Card for any `.mat` Asset_GUID slot.
// - Click anywhere on the card body to toggle inline expand (or open picker if empty).
// - Quick actions: Pick, + New / Make Unique, Open in Shader Graph, Locate, Clear, optional Remove.
// - Accepts `.mat` drag-drop (assigns material) AND `.png`/image drag-drop (sets Albedo texture).
draw_material_card_slot :: proc(
	guid_ptr:     ^engine.Asset_GUID,
	slot_label:   string,
	allow_remove: bool = false,
) -> (expanded: bool, remove_clicked: bool) {
	p := thm.palette()
	readonly := engine.inspector_is_readonly()
	guid_val := guid_ptr^
	has_val := !engine.asset_guid_is_empty(guid_val) && !current_field_mixed

	mat_path := ""
	mat_name := "Empty Material  (Click to Assign or + New)"
	mat_sub  := "Drop .mat or texture here"
	mat_col  := [4]f32{0.65, 0.68, 0.74, 1.0}
	is_dirty := false
	user_count := 0

	if current_field_mixed {
		mat_name = MIXED_VALUE_TEXT
		mat_sub  = "Multiple different materials selected"
	} else if has_val {
		if mp, pok := engine.asset_db_get_path(uuid.Identifier(guid_val)); pok && mp != "" {
			mat_path = mp
			mat_name = filepath_base(mp)
			dir_part := filepath.dir(mp)
			origin := _asset_path_is_engine(mp) ? "Engine" : "Project"
			shader_tag := "Lit PBR"
			if doc, found := _docs[Doc_Key{guid_val, .File}]; found && doc != nil {
				is_dirty = doc.dirty
				if doc.data.id == typeid_of(engine.Material) && doc.data.data != nil {
					m := cast(^engine.Material)doc.data.data
					mat_col = m.color
					if !engine.asset_guid_is_empty(m.custom_shader) {
						shader_tag = "Custom GLSL"
					} else if m.shader == .Unlit {
						shader_tag = "Unlit"
					}
				}
			} else if m, mok := engine.material_load(guid_val); mok && m != nil {
				mat_col = m.color
				if !engine.asset_guid_is_empty(m.custom_shader) {
					shader_tag = "Custom GLSL"
				} else if m.shader == .Unlit {
					shader_tag = "Unlit"
				}
			}
			mat_sub = fmt.tprintf("%s  •  %s  •  %s", origin, shader_tag, dir_part)
		} else {
			mat_name = fmt.tprintf("%v", uuid.Identifier(guid_val))
			mat_sub  = "Unresolved material GUID"
		}
		user_count = _count_material_users_in_world(guid_val)
	}

	storage := im.GetStateStorage()
	exp_key := im.GetID("##mat_card_expand")
	is_open := im.Storage_GetBool(storage, exp_key) && has_val

	fh := im.GetFrameHeight()
	card_h := max(fh * 2.1, thm.px(44.0))
	avail_w := max(im.GetContentRegionAvail().x - current_field_trailing_w, 160.0)
	btn_sz := fh

	// Count compact action buttons on right side of the card
	num_btns := 2 // Pick + (New or Make Unique)
	if has_val do num_btns += 3 // Shader Graph + Locate + Clear
	if allow_remove do num_btns += 1
	btns_total_w := f32(num_btns) * (btn_sz + 2.0) + 6.0

	dl := im.GetWindowDrawList()
	cp0 := im.GetCursorScreenPos()
	cp1 := im.Vec2{cp0.x + avail_w, cp0.y + card_h}

	// Main clickable card body (left of the action strip)
	click_w := max(avail_w - btns_total_w, 60.0)
	popup_id := strings.clone_to_cstring(fmt.tprintf("mat_card_picker##%s", slot_label), context.temp_allocator)
	open_picker := false

	if im.InvisibleButton("##mat_card_hit", {click_w, card_h}) {
		if has_val {
			is_open = !is_open
			im.Storage_SetBool(storage, exp_key, is_open)
		} else if !readonly {
			open_picker = true
		}
	}
	card_hov := im.IsItemHovered()

	// Accept drag-drop of `.mat` OR image textures directly onto the card!
	if !readonly && im.BeginDragDropTarget() {
		if payload := im.AcceptDragDropPayload("ASSET_PATH"); payload != nil && payload.Data != nil && payload.DataSize > 0 {
			dropped := strings.trim_right_null(string((cast([^]u8)payload.Data)[:payload.DataSize]))
			dext := strings.to_lower(filepath.ext(dropped), context.temp_allocator)
			if dext == ".mat" {
				if ng, gok := engine.asset_db_lookup_guid_any(dropped); gok {
					guid_ptr^ = ng
					mark_inspector_changed()
				}
			} else if dext == ".png" || dext == ".jpg" || dext == ".jpeg" || dext == ".bmp" || dext == ".tga" || dext == ".dds" || dext == ".webp" {
				if tg, tok := engine.asset_db_lookup_guid_any(dropped); tok {
					if has_val && mat_path != "" && !_asset_path_is_engine(mat_path) {
						if doc := asset_doc_get(mat_path); doc != nil && doc.data.id == typeid_of(engine.Material) && doc.data.data != nil {
							es := undo.edit_session_begin({undo.edit_target_asset(doc.guid, typeid_of(engine.Material))}, "Assign Albedo Texture")
							m := cast(^engine.Material)doc.data.data
							m.texture = tg
							doc.dirty = true
							engine.material_preview(doc.guid, m^)
							undo.edit_session_end(&es)
						}
					} else {
						// Empty slot or protected Engine material: clone/create a project `.mat` safely!
						stem := strings.trim_suffix(filepath_base(dropped), filepath.ext(dropped))
						src_clone := (has_val && _asset_path_is_engine(mat_path)) ? guid_val : engine.Asset_GUID{}
						if ng, _, cok := create_material_asset_on_disk(src_clone, stem, tg); cok {
							guid_ptr^ = ng
							mark_inspector_changed()
							is_open = true
							im.Storage_SetBool(storage, exp_key, true)
						}
					}
				}
			}
		}
		im.EndDragDropTarget()
	}

	// Render card frame
	card_bg := is_open ? thm.with_alpha(p.accent, 0.11) : (card_hov ? p.bg_hover : p.bg_elevated)
	card_brd := is_open ? p.accent : (card_hov ? p.border_strong : p.border_subtle)
	im.DrawList_AddRectFilled(dl, cp0, cp1, im.GetColorU32ImVec4(card_bg), 6.0)
	im.DrawList_AddRect(dl, cp0, cp1, im.GetColorU32ImVec4(card_brd), 6.0, is_open ? 1.4 : 1.0)

	// Left: Expand chevron + 34x34 live material thumbnail swatch
	chev_x := cp0.x + 6.0
	chev_ic := (has_val && is_open) ? cstring(icons.ICON_MD_EXPAND_MORE) : cstring(icons.ICON_MD_CHEVRON_RIGHT)
	chev_col := has_val ? (is_open ? p.accent : p.text_secondary) : p.text_muted
	im.DrawList_AddText(dl, {chev_x, cp0.y + (card_h - im.GetTextLineHeight()) * 0.5}, im.GetColorU32ImVec4(chev_col), chev_ic)

	th_sz := f32(34.0)
	t0 := im.Vec2{cp0.x + 24.0, cp0.y + (card_h - th_sz) * 0.5}
	t1 := im.Vec2{t0.x + th_sz, t0.y + th_sz}
	_draw_swatch_checkerboard(dl, t0, t1, 5.0)
	if has_val {
		if tid, _, _, tok := _resolve_asset_preview_tex(guid_val, mat_path, load_tex_direct = false); tok && tid != 0 {
			im.DrawList_AddImage(dl, im.TextureRef{_TexID = tid}, t0, t1)
		} else {
			// Fallback colored sphere swatch using live material tint
			im.DrawList_AddRectFilled(dl, t0, t1, im.GetColorU32ImVec4({0.10, 0.11, 0.14, 1.0}), 3.0)
			center := (t0 + t1) * 0.5
			im.DrawList_AddCircleFilled(dl, center, th_sz * 0.38, im.GetColorU32ImVec4({mat_col.r, mat_col.g, mat_col.b, 1.0}), 20)
		}
	} else {
		im.DrawList_AddRectFilled(dl, t0, t1, im.GetColorU32ImVec4(thm.with_alpha(p.bg_canvas, 0.7)), 3.0)
		im.DrawList_AddText(dl, {t0.x + 9.0, t0.y + 8.0}, im.GetColorU32ImVec4(p.text_muted), icons.ICON_MD_PALETTE)
	}
	im.DrawList_AddRect(dl, t0, t1, im.GetColorU32ImVec4(p.border_strong), 3.0)

	// Middle text block (clipped cleanly left of action buttons)
	tx := t1.x + 8.0
	tx_max := cp1.x - btns_total_w - 4.0
	if tx_max > tx + 16.0 {
		im.DrawList_PushClipRect(dl, {tx, cp0.y + 2.0}, {tx_max, cp1.y - 2.0}, true)
		title_str := slot_label != "" && slot_label != "##val" ? fmt.tprintf("%s: %s%s", slot_label, mat_name, is_dirty ? " *" : "") : fmt.tprintf("%s%s", mat_name, is_dirty ? " *" : "")
		im.DrawList_AddText(dl, {tx, cp0.y + 6.0}, im.GetColorU32ImVec4(has_val ? p.text_primary : p.text_muted), widgets.temp_cstr(title_str))
		if user_count > 1 {
			tw := im.CalcTextSize(widgets.temp_cstr(title_str)).x
			badge_lbl := fmt.ctprintf("x%d", user_count)
			bw := im.CalcTextSize(badge_lbl).x + 8.0
			bx0 := tx + tw + 6.0
			if bx0 + bw < tx_max {
				im.DrawList_AddRectFilled(dl, {bx0, cp0.y + 5.0}, {bx0 + bw, cp0.y + 20.0}, im.GetColorU32ImVec4(thm.with_alpha(p.status_warning, 0.24)), 4.0)
				im.DrawList_AddText(dl, {bx0 + 4.0, cp0.y + 5.0}, im.GetColorU32ImVec4(p.status_warning), badge_lbl)
			}
		}
		im.DrawList_AddText(dl, {tx, cp0.y + 24.0}, im.GetColorU32ImVec4(p.text_muted), widgets.temp_cstr(mat_sub))
		im.DrawList_PopClipRect(dl)
	}

	if card_hov {
		if has_val {
			shared_note := user_count > 1 ? fmt.tprintf("\nShared by %d renderers — click Make Unique to clone before editing.", user_count) : ""
			widgets.tooltip(fmt.ctprintf("%s\nClick card to %s inline editor%s\nDrop .mat or image texture here", mat_path, is_open ? "collapse" : "expand", shared_note))
		} else {
			widgets.tooltip("Click to assign a Material, click + to create a new Material, or drop a .mat / texture here")
		}
	}

	// Right-side compact action buttons positioned neatly inside the right side of the card
	bx := cp1.x - btns_total_w + 4.0
	by := cp0.y + (card_h - fh) * 0.5
	im.PushStyleColorImVec4(.Button, {0, 0, 0, 0})
	im.PushStyleColorImVec4(.ButtonHovered, p.bg_hover)

	// 1. Pick Material
	im.SetCursorScreenPos({bx, by})
	if readonly do im.BeginDisabled()
	if widgets.icon_button_centered(icons.ICON_MD_SEARCH, "##mpick", {btn_sz, fh}) && !readonly {
		open_picker = true
	}
	if readonly do im.EndDisabled()
	widgets.tooltip("Pick Material")
	bx += btn_sz + 2.0

	// 2. + New Material (when empty) OR Make Unique (when assigned)
	im.SetCursorScreenPos({bx, by})
	if readonly do im.BeginDisabled()
	if has_val {
		if widgets.icon_button_centered(icons.ICON_MD_CONTENT_COPY, "##muniq", {btn_sz, fh}) && !readonly {
			base_s := strings.trim_suffix(filepath_base(mat_path), filepath.ext(mat_path))
			if base_s == "" do base_s = "Material"
			if ng, _, cok := create_material_asset_on_disk(guid_val, fmt.tprintf("%s_Unique", base_s)); cok {
				guid_ptr^ = ng
				mark_inspector_changed()
				is_open = true
				im.Storage_SetBool(storage, exp_key, true)
			}
		}
		if readonly do im.EndDisabled()
		widgets.tooltip("Make Unique (clone .mat to assets/materials/ so edits don't affect other objects)")
	} else {
		if widgets.icon_button_centered(icons.ICON_MD_ADD, "##mnew", {btn_sz, fh}) && !readonly {
			if ng, _, cok := create_material_asset_on_disk({}, "New_Material"); cok {
				guid_ptr^ = ng
				mark_inspector_changed()
				is_open = true
				im.Storage_SetBool(storage, exp_key, true)
			}
		}
		if readonly do im.EndDisabled()
		widgets.tooltip("Create New Material (.mat) and assign")
	}
	bx += btn_sz + 2.0

	if has_val {
		// 3. Open in Material Shader Graph V2
		im.SetCursorScreenPos({bx, by})
		if widgets.icon_button_centered(icons.ICON_MD_PALETTE, "##mgraph", {btn_sz, fh}) {
			if inspector_open_material_fn != nil && mat_path != "" {
				inspector_open_material_fn(mat_path)
			}
		}
		widgets.tooltip("Edit in Material Shader Graph")
		bx += btn_sz + 2.0

		// 4. Locate in File Explorer
		im.SetCursorScreenPos({bx, by})
		if widgets.icon_button_centered(icons.ICON_MD_FOLDER_OPEN, "##mloc", {btn_sz, fh}) {
			engine.inspector_request_ping_asset(guid_val)
		}
		widgets.tooltip("Locate Material in File Explorer")
		bx += btn_sz + 2.0

		// 5. Clear slot
		im.SetCursorScreenPos({bx, by})
		if readonly do im.BeginDisabled()
		if widgets.icon_button_centered(ICON_MD_CLOSE, "##mclr", {btn_sz, fh}) && !readonly {
			guid_ptr^ = {}
			mark_inspector_changed()
			is_open = false
			im.Storage_SetBool(storage, exp_key, false)
		}
		if readonly do im.EndDisabled()
		widgets.tooltip("Clear material slot")
		bx += btn_sz + 2.0
	}

	if allow_remove {
		im.SetCursorScreenPos({bx, by})
		if readonly do im.BeginDisabled()
		if widgets.icon_button_centered("x", "##mrem", {btn_sz, fh}) && !readonly {
			remove_clicked = true
		}
		if readonly do im.EndDisabled()
		widgets.tooltip("Remove material slot from array")
	}

	im.PopStyleColor(2)

	// Advance ImGui cursor cleanly below the full card rect
	im.SetCursorScreenPos({cp0.x, cp1.y + 3.0})
	im.Dummy({1.0, 1.0})

	if open_picker {
		im.OpenPopup(popup_id)
	}

	// Material Picker Popup (with live thumbnails, Project/Engine filter & + New Material)
	im.SetNextWindowSizeConstraints({320, 240}, {420, 420})
	if im.BeginPopup(popup_id) {
		search := _picker_search_bar()
		_draw_picker_scope_tabs("##mat_scope", &_mat_picker_scope)
		im.SameLine(0, 6)
		if im.SmallButton(fmt.ctprintf("%s New .mat", icons.ICON_MD_ADD)) {
			if ng, _, cok := create_material_asset_on_disk({}, "New_Material"); cok {
				guid_ptr^ = ng
				mark_inspector_changed()
				is_open = true
				im.Storage_SetBool(storage, exp_key, true)
				im.CloseCurrentPopup()
			}
		}
		if has_val {
			im.SameLine(0, 4)
			if im.SmallButton("Clear") {
				guid_ptr^ = {}
				mark_inspector_changed()
				im.CloseCurrentPopup()
			}
		}
		im.Separator()

		Mat_Cand :: struct {
			path:      string,
			base:      string,
			guid:      engine.Asset_GUID,
			is_engine: bool,
		}
		mcands := make([dynamic]Mat_Cand, 0, 48, context.temp_allocator)
		for path, raw_g in engine.asset_db.path_to_guid {
			ext := strings.to_lower(filepath.ext(path), context.temp_allocator)
			if ext != ".mat" && ext != ".material" do continue
			is_eng := _asset_path_is_engine(path)
			if _mat_picker_scope == .Project && is_eng do continue
			if _mat_picker_scope == .Engine && !is_eng do continue
			base := filepath_base(path)
			if len(search) > 0 && !widgets.search_match(path, search) && !widgets.search_match(base, search) {
				continue
			}
			append(&mcands, Mat_Cand{path = path, base = base, guid = engine.Asset_GUID(raw_g), is_engine = is_eng})
		}
		slice.sort_by(mcands[:], proc(a, b: Mat_Cand) -> bool {
			if a.is_engine != b.is_engine do return !a.is_engine
			return a.path < b.path
		})

		if im.BeginChild("##mat_pick_list", {0, 250}, {}) {
			if len(mcands) == 0 {
				im.TextDisabledUnformatted("(No .mat files found)")
			}
			pdl := im.GetWindowDrawList()
			for cand, mi in mcands {
				im.PushIDInt(i32(mi))
				row_h := f32(28.0)
				rp0 := im.GetCursorScreenPos()
				rw := max(im.GetContentRegionAvail().x, 120.0)
				sel := has_val && cand.guid == guid_val
				if im.Selectable("##msel", sel, {}, {rw, row_h}) {
					guid_ptr^ = cand.guid
					mark_inspector_changed()
					im.CloseCurrentPopup()
				}
				// Mini thumbnail + label overlay
				mt0 := im.Vec2{rp0.x + 2.0, rp0.y + 2.0}
				mt1 := im.Vec2{rp0.x + 26.0, rp0.y + 26.0}
				if tid, _, _, tok := _resolve_asset_preview_tex(cand.guid, cand.path, load_tex_direct = false); tok && tid != 0 {
					im.DrawList_AddImage(pdl, im.TextureRef{_TexID = tid}, mt0, mt1)
				} else {
					im.DrawList_AddRectFilled(pdl, mt0, mt1, im.GetColorU32ImVec4(p.bg_elevated), 3.0)
					im.DrawList_AddCircleFilled(pdl, (mt0 + mt1) * 0.5, 8.0, im.GetColorU32ImVec4(p.accent), 14)
				}
				im.DrawList_AddText(pdl, {rp0.x + 32.0, rp0.y + 6.0}, im.GetColorU32ImVec4(p.text_primary), widgets.temp_cstr(cand.base))
				tag_c := cand.is_engine ? p.status_warning : p.text_muted
				dir_lbl := fmt.ctprintf("%s  •  %s", cand.is_engine ? "Engine" : "Project", filepath.dir(cand.path))
				tw_b := im.CalcTextSize(widgets.temp_cstr(cand.base)).x
				im.DrawList_AddText(pdl, {rp0.x + 38.0 + tw_b, rp0.y + 6.0}, im.GetColorU32ImVec4(tag_c), dir_lbl)
				im.PopID()
			}
		}
		im.EndChild()
		im.EndPopup()
	}

	return is_open && !engine.asset_guid_is_empty(guid_ptr^), remove_clicked
}

// ─────────────────────────────────────────────────────────────
// GODOT-STYLE GROUPED INLINE MATERIAL INSPECTOR
// ─────────────────────────────────────────────────────────────

@(private = "file")
_mat_field_index :: proc(name: string) -> int {
	names := reflect.struct_field_names(typeid_of(engine.Material))
	for n, idx in names {
		if n == name do return idx
	}
	return -1
}

@(private = "file")
_draw_mat_field :: proc(mat: ^engine.Material, field_name: string, label_override := "") {
	idx := _mat_field_index(field_name)
	if idx < 0 do return
	draw_struct_field_at(mat, typeid_of(engine.Material), idx, "", label_override)
}

// Draws `engine.Material` in clean Godot-style collapsible sections instead of
// a flat 19-row wall of fields, while preserving 100% of undo, range sliders,
// color pickers, visual texture swatches, and live preview sync.
draw_material_inspector_grouped :: proc(doc: ^Asset_Doc) {
	if doc == nil || doc.data.data == nil || doc.data.id != typeid_of(engine.Material) do return
	mat := cast(^engine.Material)doc.data.data
	p := thm.palette()
	filt := filter_is_active()

	// Compact Material Action Strip (when opened standalone or inline)
	if inspector_open_material_fn != nil && doc.path != "" {
		im.PushStyleColorImVec4(.Button, p.accent_soft)
		im.PushStyleColorImVec4(.Text, p.accent)
		if im.SmallButton(fmt.ctprintf("%s  Open in Material Shader Graph", icons.ICON_MD_PALETTE)) {
			inspector_open_material_fn(doc.path)
		}
		im.PopStyleColor(2)
		if doc.dirty {
			im.SameLine(0, 8)
			if im.SmallButton(fmt.ctprintf("%s Save .mat", icons.ICON_MD_SAVE)) {
				_ = asset_doc_save(doc)
			}
		}
		im.Spacing()
	}

	hdr_flags := im.TreeNodeFlags{.Framed, .SpanAvailWidth, .AllowOverlap}

	// 1. Surface (PBR) — open by default
	if filt || im.CollapsingHeader("Surface (PBR)", hdr_flags | {.DefaultOpen}) {
		_draw_mat_field(mat, "texture", "Albedo Texture")
		_draw_mat_field(mat, "color", "Base Color")
		_draw_mat_field(mat, "metallic")
		_draw_mat_field(mat, "roughness")
		_draw_mat_field(mat, "shader")
		_draw_mat_field(mat, "blend_mode")
		if mat.blend_mode == .Alpha_Cutout || mat.alpha_cutoff > 0.001 {
			_draw_mat_field(mat, "alpha_cutoff")
		}
		_draw_mat_field(mat, "double_sided")
	}

	// 2. Maps (Normal / ORM / AO) — auto-expanded if any map is set
	has_maps := !engine.asset_guid_is_empty(mat.normal_map) || !engine.asset_guid_is_empty(mat.orm_map)
	maps_flags := has_maps ? (hdr_flags | {.DefaultOpen}) : hdr_flags
	if filt || im.CollapsingHeader("Maps (Normal / ORM / AO)", maps_flags) {
		_draw_mat_field(mat, "normal_map", "Normal Map")
		_draw_mat_field(mat, "normal_scale")
		_draw_mat_field(mat, "orm_map", "ORM Map (AO/Rough/Metal)")
		_draw_mat_field(mat, "ao_strength")
	}

	// 3. Emission — auto-expanded if active
	has_em := mat.emission_intensity > 0.001 || !engine.asset_guid_is_empty(mat.emissive_map)
	em_flags := has_em ? (hdr_flags | {.DefaultOpen}) : hdr_flags
	if filt || im.CollapsingHeader("Emission", em_flags) {
		_draw_mat_field(mat, "emissive_map", "Emissive Map")
		_draw_mat_field(mat, "emission_color")
		_draw_mat_field(mat, "emission_intensity")
	}

	// 4. Custom Shader & Surface Tag — auto-expanded when custom shader or tag is set
	has_adv := !engine.asset_guid_is_empty(mat.custom_shader) || mat.surface_tag != ""
	adv_flags := has_adv ? (hdr_flags | {.DefaultOpen}) : hdr_flags
	if filt || im.CollapsingHeader("Custom Shader & Surface", adv_flags) {
		_draw_mat_field(mat, "custom_shader", "Custom Shader (.glsl)")
		if len(mat.surface_tag) > 0 && (!mat._surface_tag_owned || (mat._surface_tag_alloc.procedure != nil && mat._surface_tag_alloc != context.allocator)) {
			old_tag   := mat.surface_tag
			old_owned := mat._surface_tag_owned
			old_alloc := mat._surface_tag_alloc
			mat.surface_tag        = strings.clone(old_tag)
			mat._surface_tag_owned = true
			mat._surface_tag_alloc = context.allocator
			if old_owned && old_alloc.procedure != nil {
				delete(old_tag, old_alloc)
			}
		}
		prev_st_ptr := raw_data(mat.surface_tag)
		_draw_mat_field(mat, "surface_tag")
		if raw_data(mat.surface_tag) != prev_st_ptr {
			mat._surface_tag_owned = len(mat.surface_tag) > 0
			mat._surface_tag_alloc = context.allocator
		}
		_draw_mat_field(mat, "properties")
		_draw_mat_field(mat, "textures")
	}
}
