package inspector

// Generic Non-Blocking Side-Preview Asset Picker shared across ALL inspector
// dropdowns (`Asset_GUID`, `MeshFilter`, `SpriteRenderer`, `engine.Ref`).
//
// Design:
//   - Zero hardcoding: driven strictly by AssetDB + caller-provided `[]Asset_Picker_Item`.
//   - Strict visibility culling via `im.ListClipper`: off-screen rows/tiles never
//     request GPU thumbnails.
//   - Async lazy loading: requests micro-thumbnails at normal priority and the
//     currently hovered / keyboard-focused side-pane preview at high priority.
//   - Fixed 2-column split (scrollable List/Grid on left, fixed 196px Preview
//     Inspector Pane on right) so previews NEVER cover or block other items.

import "base:runtime"
import "core:fmt"
import "core:slice"
import "core:strings"
import icons "haati:editor/icons"
import thm "haati:editor/theme"
import widgets "haati:editor/widgets"
import engine "../../engine"
import im "haati:external/odin-imgui"

// Extended lazy thumbnail hook wired by L5 `editor/project_selection_state.odin`.
inspector_thumbnail_get_ex: proc(path: string, sub: engine.Local_ID = 0, priority: bool = false) -> (id: rawptr, ok: bool, pending: bool)

Asset_Picker_View_Mode :: enum u8 {
	List = 0,
	Grid = 1,
}

Asset_Picker_Item :: struct {
	path:       string,       // AssetDB path (e.g. "assets/meshes/crate.glb")
	label:      string,       // Display name (e.g. "crate" or "crate / Lid")
	sub_label:  string,       // Optional secondary descriptor (e.g. "2 parts" / dir)
	ext:        string,       // Lowercase extension or sub-asset kind (without dot)
	entry:      engine.PPtr,  // Asset guid + optional sub-asset local_id
	uv0:        [2]f32,
	uv1:        [2]f32,
	has_uv:     bool,         // True when sprite slice supplies uv0..uv1 crop
	direct_tex: im.TextureID, // Non-zero ONLY if texture is already resident in cache
}

Asset_Picker_Opts :: struct {
	show_none:    bool,
	show_locate:  bool,
	current:      engine.PPtr,
	default_grid: bool,
	popup_w:      f32,
	popup_h:      f32,
}

Asset_Picker_Result :: struct {
	picked:         engine.PPtr,
	has_picked:     bool,
	cleared:        bool,
	locate_clicked: bool,
}

// Clamps keyboard Up/Down arrow stepping across filtered picker items.
asset_picker_step_focus :: proc(cur_idx, count, delta: int) -> int {
	if count <= 0 do return -1
	if cur_idx < 0 || cur_idx >= count {
		return 0 if delta >= 0 else count - 1
	}
	return clamp(cur_idx + delta, 0, count - 1)
}

// Maps a lowercase file extension (with or without leading dot) to a clean human badge & icon.
asset_picker_classify_badge :: proc(ext: string) -> (kind_label: string, icon: string) {
	e := strings.to_lower(strings.trim_prefix(strings.trim_space(ext), "."), context.temp_allocator)
	switch e {
	case "glb", "gltf", "obj", "fbx", "dae", "fmesh":
		return "3D Mesh", icons.ICON_MD_VIEW_IN_AR
	case "png", "jpg", "jpeg", "bmp", "tga", "dds", "webp", "gif", "sprite":
		return "Texture", icons.ICON_MD_IMAGE
	case "mat", "material":
		return "Material", icons.ICON_MD_PALETTE
	case "scene", "level":
		return "Scene / Prefab", icons.ICON_MD_FOLDER_OPEN
	case "wav", "ogg", "mp3", "flac":
		return "Audio", icons.ICON_MD_MUSIC_NOTE
	case "glsl", "shader":
		return "Shader", icons.ICON_MD_CODE
	case "odin", "bodin", "mhgraph":
		return "Script", icons.ICON_MD_CODE
	}
	return "Asset", icons.ICON_MD_DESCRIPTION
}

@(private = "file")
_picker_state: struct {
	scope:      _Tex_Picker_Scope,
	grid_mode:  bool,
	grid_init:  bool,
	last_id:    cstring,
	hover_idx:  int,
	focus_idx:  int,
} = {
	hover_idx = -1,
	focus_idx = -1,
}

// Non-blocking async text snippet reader for scripts/shaders in the side preview pane.
@(private = "file")
_snippet_cache: struct {
	req_path:   string,
	ready_path: string,
	req:        ^engine.Async_Read_Result,
	lines:      string,
}

@(phase={key=engine.Phase.EditorShutdown, mode=Editor})
_asset_picker_shutdown :: proc() {
	alloc := runtime.default_allocator()
	if _snippet_cache.req != nil {
		engine.async_io_read_free(_snippet_cache.req)
		_snippet_cache.req = nil
	}
	if _snippet_cache.req_path != "" {
		delete(_snippet_cache.req_path, alloc)
		_snippet_cache.req_path = ""
	}
	if _snippet_cache.ready_path != "" {
		delete(_snippet_cache.ready_path, alloc)
		_snippet_cache.ready_path = ""
	}
	if _snippet_cache.lines != "" {
		delete(_snippet_cache.lines, alloc)
		_snippet_cache.lines = ""
	}
}

@(private = "file")
_picker_poll_text_snippet :: proc(path: string) -> (snippet: string, loading: bool) {
	alloc := runtime.default_allocator()
	if _snippet_cache.req != nil {
		st := engine.async_io_read_state(_snippet_cache.req)
		if st != .Pending {
			if _snippet_cache.lines != "" {
				delete(_snippet_cache.lines, alloc)
				_snippet_cache.lines = ""
			}
			if _snippet_cache.ready_path != "" {
				delete(_snippet_cache.ready_path, alloc)
				_snippet_cache.ready_path = ""
			}
			if st == .Ready && _snippet_cache.req.data != nil {
				raw := string(_snippet_cache.req.data)
				// Extract up to first 6 non-empty lines, max ~280 bytes
				b := strings.builder_make(context.temp_allocator)
				line_n := 0
				it := raw
				for ln in strings.split_lines_iterator(&it) {
					tr := strings.trim_right_space(ln)
					if len(tr) == 0 && line_n == 0 do continue
					if len(tr) > 48 do tr = tr[:48]
					if line_n > 0 do strings.write_byte(&b, '\n')
					strings.write_string(&b, tr)
					line_n += 1
					if line_n >= 6 || strings.builder_len(b) >= 260 do break
				}
				_snippet_cache.lines = strings.clone(strings.to_string(b), alloc)
			}
			_snippet_cache.ready_path = _snippet_cache.req_path
			_snippet_cache.req_path = ""
			engine.async_io_read_free(_snippet_cache.req)
			_snippet_cache.req = nil
		}
	}

	if path == "" do return "", false
	if path == _snippet_cache.ready_path {
		return _snippet_cache.lines, false
	}
	if path == _snippet_cache.req_path && _snippet_cache.req != nil {
		return "", true
	}

	// Start a single background read for the currently hovered script/shader
	if _snippet_cache.req != nil {
		engine.async_io_read_free(_snippet_cache.req)
		_snippet_cache.req = nil
	}
	if _snippet_cache.req_path != "" {
		delete(_snippet_cache.req_path, alloc)
		_snippet_cache.req_path = ""
	}
	_snippet_cache.req_path = strings.clone(path, alloc)
	_snippet_cache.req = engine.async_io_read_file(path, use_vfs = true)
	return "", true
}

// Queries lazy thumbnail for an item without blocking UI.
@(private = "file")
_picker_query_thumb :: proc(it: Asset_Picker_Item, priority: bool) -> (tex_id: im.TextureID, uv0, uv1: [2]f32, ok: bool, pending: bool) {
	if it.direct_tex != 0 {
		uv_a := it.has_uv ? it.uv0 : [2]f32{0, 0}
		uv_b := it.has_uv ? it.uv1 : [2]f32{1, 1}
		return it.direct_tex, uv_a, uv_b, true, false
	}
	if it.path != "" && inspector_thumbnail_get_ex != nil {
		if tid, tok, tpend := inspector_thumbnail_get_ex(it.path, it.entry.local_id, priority); tok && tid != nil {
			uv_a := it.has_uv ? it.uv0 : [2]f32{0, 0}
			uv_b := it.has_uv ? it.uv1 : [2]f32{1, 1}
			return im.TextureID(uintptr(tid)), uv_a, uv_b, true, tpend
		} else {
			return 0, {0, 0}, {1, 1}, false, tpend
		}
	}
	if it.path != "" && inspector_thumbnail_get != nil {
		if tid, tok := inspector_thumbnail_get(it.path); tok && tid != nil {
			return im.TextureID(uintptr(tid)), {0, 0}, {1, 1}, true, false
		}
	}
	return 0, {0, 0}, {1, 1}, false, false
}

// Draws the non-blocking 2-column asset picker (Left: Clipped List/Grid, Right: Side Preview Pane).
draw_asset_picker_panel :: proc(
	id:           cstring,
	items:        []Asset_Picker_Item,
	search_terms: []string,
	opts:         Asset_Picker_Opts = {},
) -> Asset_Picker_Result {
	res: Asset_Picker_Result
	p := thm.palette()
	dl := im.GetWindowDrawList()

	if im.IsWindowAppearing() || _picker_state.last_id != id {
		_picker_state.last_id = id
		_picker_state.hover_idx = -1
		_picker_state.focus_idx = -1
		if !_picker_state.grid_init || opts.default_grid {
			_picker_state.grid_mode = opts.default_grid
			_picker_state.grid_init = true
		}
	}

	im.PushID(id)
	defer im.PopID()

	// Filter + sort (Project assets first, then alphabetical by path/label)
	filtered := make([dynamic]Asset_Picker_Item, 0, len(items), context.temp_allocator)
	for it in items {
		is_eng := _asset_path_is_engine(it.path)
		if _picker_state.scope == .Project && is_eng do continue
		if _picker_state.scope == .Engine && !is_eng do continue
		if len(search_terms) > 0 && !widgets.search_match(it.label, search_terms) && !widgets.search_match(it.path, search_terms) {
			continue
		}
		append(&filtered, it)
	}
	slice.sort_by(filtered[:], proc(a, b: Asset_Picker_Item) -> bool {
		ae := _asset_path_is_engine(a.path)
		be := _asset_path_is_engine(b.path)
		if ae != be do return !ae
		if a.path != b.path do return a.path < b.path
		return a.label < b.label
	})

	// Toolbar row: Scope filter | View mode toggle | None / Locate quick actions
	_draw_picker_scope_tabs("##ap_scope", &_picker_state.scope)
	im.SameLine(0, 8)
	grid_lbl := _picker_state.grid_mode ? cstring(icons.ICON_MD_LIST_ALT) : cstring(icons.ICON_MD_GRID_VIEW)
	if im.SmallButton(grid_lbl) {
		_picker_state.grid_mode = !_picker_state.grid_mode
	}
	widgets.tooltip(_picker_state.grid_mode ? "Switch to Compact List View" : "Switch to Thumbnail Grid View")

	if opts.show_none {
		im.SameLine(0, 8)
		if im.SmallButton("None (Clear)") {
			res.cleared = true
			im.CloseCurrentPopup()
		}
	}
	has_curr := !engine.asset_guid_is_empty(opts.current.guid)
	if opts.show_locate && has_curr {
		im.SameLine(0, 4)
		if im.SmallButton(fmt.ctprintf("%s Locate", icons.ICON_MD_FOLDER_OPEN)) {
			res.locate_clicked = true
		}
	}
	im.Separator()

	// Keyboard Up/Down navigation & Enter selection (when not typing or navigating inside list)
	if len(filtered) > 0 && im.IsWindowFocused(im.FocusedFlags_RootAndChildWindows) {
		if im.IsKeyPressed(.DownArrow, true) {
			_picker_state.focus_idx = asset_picker_step_focus(_picker_state.focus_idx, len(filtered), 1)
			_picker_state.hover_idx = -1
		} else if im.IsKeyPressed(.UpArrow, true) {
			_picker_state.focus_idx = asset_picker_step_focus(_picker_state.focus_idx, len(filtered), -1)
			_picker_state.hover_idx = -1
		} else if !im.GetIO().WantTextInput && (im.IsKeyPressed(.Enter, false) || im.IsKeyPressed(.KeypadEnter, false)) {
			pick_i := _picker_state.focus_idx if (_picker_state.focus_idx >= 0 && _picker_state.focus_idx < len(filtered)) else 0
			res.picked = filtered[pick_i].entry
			res.has_picked = true
			im.CloseCurrentPopup()
		}
	}
	if _picker_state.focus_idx >= len(filtered) do _picker_state.focus_idx = len(filtered) - 1
	if _picker_state.hover_idx >= len(filtered) do _picker_state.hover_idx = -1

	total_h := opts.popup_h > 0 ? opts.popup_h : f32(310.0)
	preview_w := f32(196.0)
	avail_w := max(im.GetContentRegionAvail().x, 340.0)
	list_w := max(avail_w - preview_w - 8.0, 180.0)

	// ── LEFT COLUMN: CLIPPED SCROLLABLE LIST OR THUMBNAIL GRID ──
	if im.BeginChild("##ap_left", {list_w, total_h}, {.Borders}) {
		if len(filtered) == 0 {
			im.TextDisabledUnformatted("(no matching assets)")
		} else if _picker_state.grid_mode {
			cell_w := f32(74.0)
			cell_h := f32(84.0)
			thumb_d := f32(54.0)
			gap := f32(6.0)
			reg_w := max(im.GetContentRegionAvail().x, cell_w)
			cols := max(int((reg_w + gap) / (cell_w + gap)), 1)
			num_rows := (len(filtered) + cols - 1) / cols
			gdl := im.GetWindowDrawList()

			clipper := im.ListClipper{ItemsCount = -1}
			im.ListClipper_Begin(&clipper, i32(num_rows), cell_h + gap)
			for im.ListClipper_Step(&clipper) {
				for row_i := clipper.DisplayStart; row_i < clipper.DisplayEnd; row_i += 1 {
					start_idx := int(row_i) * cols
					end_idx := min(start_idx + cols, len(filtered))
					for idx := start_idx; idx < end_idx; idx += 1 {
						if idx > start_idx do im.SameLine(0, gap)
						it := filtered[idx]
						im.PushIDInt(i32(idx))
						cp0 := im.GetCursorScreenPos()
						cp1 := im.Vec2{cp0.x + cell_w, cp0.y + cell_h}
						is_sel := (has_curr && it.entry == opts.current) || idx == _picker_state.focus_idx
						if im.InvisibleButton("##gcell", {cell_w, cell_h}) {
							res.picked = it.entry
							res.has_picked = true
							im.CloseCurrentPopup()
						}
						chov := im.IsItemHovered()
						if chov do _picker_state.hover_idx = idx
						cbg := is_sel ? thm.with_alpha(p.accent, 0.22) : (chov ? p.bg_hover : p.bg_elevated)
						cbrd := is_sel ? p.accent : (chov ? p.border_strong : p.border_subtle)
						im.DrawList_AddRectFilled(gdl, cp0, cp1, im.GetColorU32ImVec4(cbg), 5.0)
						im.DrawList_AddRect(gdl, cp0, cp1, im.GetColorU32ImVec4(cbrd), 5.0, is_sel ? 1.8 : 1.0)

						tp0 := im.Vec2{cp0.x + (cell_w - thumb_d) * 0.5, cp0.y + 4.0}
						tp1 := im.Vec2{tp0.x + thumb_d, tp0.y + thumb_d}
						_draw_swatch_checkerboard(gdl, tp0, tp1, 6.0)
						tid, uv0, uv1, tok, _ := _picker_query_thumb(it, priority = chov)
						if tok && tid != 0 {
							im.DrawList_AddImage(gdl, im.TextureRef{_TexID = tid}, tp0, tp1, uv0, uv1)
						} else {
							_, ic := asset_picker_classify_badge(it.ext)
							isz := im.CalcTextSize(widgets.temp_cstr(ic))
							im.DrawList_AddText(gdl, {tp0.x + (thumb_d - isz.x) * 0.5, tp0.y + (thumb_d - isz.y) * 0.5}, im.GetColorU32ImVec4(p.text_muted), widgets.temp_cstr(ic))
						}
						// Origin dot (Engine = amber, Project = cyan/blue)
						dot_c := _asset_path_is_engine(it.path) ? p.status_warning : p.status_info
						im.DrawList_AddCircleFilled(gdl, {tp1.x - 5.0, tp0.y + 5.0}, 3.5, im.GetColorU32ImVec4(dot_c))

						im.DrawList_PushClipRect(gdl, {cp0.x + 3.0, tp1.y + 2.0}, {cp1.x - 3.0, cp1.y - 2.0}, true)
						im.DrawList_AddText(gdl, {cp0.x + 4.0, tp1.y + 3.0}, im.GetColorU32ImVec4(p.text_primary), widgets.temp_cstr(it.label))
						im.DrawList_PopClipRect(gdl)
						im.PopID()
					}
				}
			}
			im.ListClipper_End(&clipper)
		} else {
			row_h := f32(28.0)
			ldl := im.GetWindowDrawList()
			rw := max(im.GetContentRegionAvail().x, 120.0)

			clipper := im.ListClipper{ItemsCount = -1}
			im.ListClipper_Begin(&clipper, i32(len(filtered)), row_h)
			if _picker_state.focus_idx >= 0 && _picker_state.focus_idx < len(filtered) {
				im.ListClipper_IncludeItemByIndex(&clipper, i32(_picker_state.focus_idx))
			}
			for im.ListClipper_Step(&clipper) {
				for idx := int(clipper.DisplayStart); idx < int(clipper.DisplayEnd); idx += 1 {
					it := filtered[idx]
					im.PushIDInt(i32(idx))
					rp0 := im.GetCursorScreenPos()
					is_sel := (has_curr && it.entry == opts.current) || idx == _picker_state.focus_idx
					if im.Selectable("##lrow", is_sel, {}, {rw, row_h}) {
						res.picked = it.entry
						res.has_picked = true
						im.CloseCurrentPopup()
					}
					rhov := im.IsItemHovered()
					if rhov do _picker_state.hover_idx = idx

					// 22x22 lazy micro-thumbnail (only requested for visible clipped rows!)
					mt0 := im.Vec2{rp0.x + 3.0, rp0.y + 3.0}
					mt1 := im.Vec2{rp0.x + 25.0, rp0.y + 25.0}
					im.DrawList_AddRectFilled(ldl, mt0, mt1, im.GetColorU32ImVec4(p.bg_elevated), 3.0)
					tid, uv0, uv1, tok, _ := _picker_query_thumb(it, priority = rhov)
					if tok && tid != 0 {
						im.DrawList_AddImage(ldl, im.TextureRef{_TexID = tid}, mt0, mt1, uv0, uv1)
					} else {
						_, ic := asset_picker_classify_badge(it.ext)
						isz := im.CalcTextSize(widgets.temp_cstr(ic))
						im.DrawList_AddText(ldl, {mt0.x + (22.0 - isz.x) * 0.5, mt0.y + (22.0 - isz.y) * 0.5}, im.GetColorU32ImVec4(p.text_muted), widgets.temp_cstr(ic))
					}

					// Origin pill ("E" / "P") right-aligned inside row
					is_eng := _asset_path_is_engine(it.path)
					tag_txt := is_eng ? cstring("Engine") : cstring("Project")
					tag_col := is_eng ? p.status_warning : p.status_info
					tag_sz := im.CalcTextSize(tag_txt)
					tag_x := rp0.x + rw - tag_sz.x - 8.0
					im.DrawList_AddText(ldl, {tag_x, rp0.y + 6.0}, im.GetColorU32ImVec4(tag_col), tag_txt)

					txt_x := rp0.x + 31.0
					if tag_x - 6.0 > txt_x {
						im.DrawList_PushClipRect(ldl, {txt_x, rp0.y}, {tag_x - 6.0, rp0.y + row_h}, true)
						im.DrawList_AddText(ldl, {txt_x, rp0.y + 6.0}, im.GetColorU32ImVec4(p.text_primary), widgets.temp_cstr(it.label))
						im.DrawList_PopClipRect(ldl)
					}
					im.PopID()
				}
			}
			im.ListClipper_End(&clipper)
		}
	}
	im.EndChild()

	// ── RIGHT COLUMN: NON-BLOCKING LAZY SIDE PREVIEW INSPECTOR ──
	im.SameLine(0, 6)
	if im.BeginChild("##ap_preview", {preview_w, total_h}, {.Borders}, {.NoScrollbar}) {
		preview_idx := -1
		if _picker_state.hover_idx >= 0 && _picker_state.hover_idx < len(filtered) {
			preview_idx = _picker_state.hover_idx
		} else if _picker_state.focus_idx >= 0 && _picker_state.focus_idx < len(filtered) {
			preview_idx = _picker_state.focus_idx
		} else if has_curr {
			for it, idx in filtered {
				if it.entry == opts.current {
					preview_idx = idx
					break
				}
			}
		}
		if preview_idx < 0 && len(filtered) > 0 {
			preview_idx = 0
		}

		if preview_idx < 0 || preview_idx >= len(filtered) {
			im.TextDisabledUnformatted("Hover any asset\nto preview")
		} else {
			pit := filtered[preview_idx]
			kind_lbl, kind_ic := asset_picker_classify_badge(pit.ext)
			is_eng := _asset_path_is_engine(pit.path)

			pv_sz := f32(156.0)
			pv_x := im.GetCursorScreenPos().x + max((im.GetContentRegionAvail().x - pv_sz) * 0.5, 0.0)
			pv_y := im.GetCursorScreenPos().y + 4.0
			pdl := im.GetWindowDrawList()
			pv0 := im.Vec2{pv_x, pv_y}
			pv1 := im.Vec2{pv_x + pv_sz, pv_y + pv_sz}

			im.SetCursorScreenPos(pv0)
			im.Dummy({pv_sz, pv_sz})

			tid, uv0, uv1, tok, tpend := _picker_query_thumb(pit, priority = true)
			if kind_lbl == "Texture" {
				_draw_swatch_checkerboard(pdl, pv0, pv1, 8.0)
			} else {
				im.DrawList_AddRectFilled(pdl, pv0, pv1, im.GetColorU32ImVec4({0.10, 0.11, 0.14, 1.0}), 6.0)
			}

			if tok && tid != 0 {
				im.DrawList_AddImage(pdl, im.TextureRef{_TexID = tid}, pv0, pv1, uv0, uv1)
			} else {
				// Crisp placeholder icon (never freezes while async load/render runs)
				ic_c := widgets.temp_cstr(kind_ic)
				isz := im.CalcTextSize(ic_c)
				im.DrawList_AddText(pdl, {pv0.x + (pv_sz - isz.x) * 0.5, pv0.y + (pv_sz - isz.y) * 0.5 - 6.0}, im.GetColorU32ImVec4(p.text_muted), ic_c)
				status_c := tpend ? cstring("Loading preview...") : widgets.temp_cstr(kind_lbl)
				ssz := im.CalcTextSize(status_c)
				im.DrawList_AddText(pdl, {pv0.x + (pv_sz - ssz.x) * 0.5, pv0.y + pv_sz * 0.5 + 10.0}, im.GetColorU32ImVec4(tpend ? p.accent : p.text_muted), status_c)
			}
			im.DrawList_AddRect(pdl, pv0, pv1, im.GetColorU32ImVec4(p.border_strong), 6.0)

			// Text snippet overlay for Scripts / Shaders (non-blocking async file read)
			if (kind_lbl == "Script" || kind_lbl == "Shader") && pit.path != "" {
				snip, snip_loading := _picker_poll_text_snippet(pit.path)
				if snip != "" {
					im.DrawList_PushClipRect(pdl, {pv0.x + 6.0, pv0.y + 6.0}, {pv1.x - 6.0, pv1.y - 6.0}, true)
					im.DrawList_AddRectFilled(pdl, pv0, pv1, im.GetColorU32ImVec4({0.09, 0.10, 0.13, 0.92}), 6.0)
					im.DrawList_AddText(pdl, {pv0.x + 8.0, pv0.y + 8.0}, im.GetColorU32ImVec4({0.78, 0.86, 0.96, 0.95}), widgets.temp_cstr(snip))
					im.DrawList_PopClipRect(pdl)
				} else if snip_loading {
					st_c := cstring("Reading header...")
					ssz := im.CalcTextSize(st_c)
					im.DrawList_AddText(pdl, {pv0.x + (pv_sz - ssz.x) * 0.5, pv1.y - 22.0}, im.GetColorU32ImVec4(p.accent), st_c)
				}
			}

			im.Spacing()
			widgets.text_wrapped(pit.label)

			orig_col := is_eng ? p.status_warning : p.status_info
			orig_lbl := is_eng ? cstring("Engine") : cstring("Project")
			im.TextColoredUnformatted(orig_col, orig_lbl)
			im.SameLine(0, 6)
			im.TextDisabledUnformatted(widgets.temp_cstr(fmt.tprintf("•  %s", kind_lbl)))

			// Lightweight non-blocking metadata (reads cached bounds/headers only!)
			if kind_lbl == "3D Mesh" && !engine.asset_guid_is_empty(pit.entry.guid) {
				part_idx := i32(0)
				if pit.entry.local_id != 0 {
					if idx_p, ok_p := engine.mesh_part_index(pit.entry.guid, pit.entry.local_id); ok_p {
						part_idx = idx_p + 1
					}
				}
				if bmin, bmax, bok := engine.mesh_cached_bounds(pit.entry.guid, part_idx); bok {
					sz := bmax - bmin
					im.TextDisabledUnformatted(fmt.ctprintf("%.2f x %.2f x %.2f m", sz.x, sz.y, sz.z))
				}
				parts := engine.mesh_parts(pit.entry.guid)
				if pit.entry.local_id == 0 && len(parts) > 0 {
					im.TextDisabledUnformatted(fmt.ctprintf("%d mesh parts", len(parts)))
				}
			} else if kind_lbl == "Material" && !engine.asset_guid_is_empty(pit.entry.guid) {
				if doc, found := _docs[Doc_Key{pit.entry.guid, .File}]; found && doc != nil && doc.data.data != nil {
					m := cast(^engine.Material)doc.data.data
					sh_s := !engine.asset_guid_is_empty(m.custom_shader) ? "Custom GLSL" : (m.shader == .Unlit ? "Unlit" : "Lit PBR")
					im.TextDisabledUnformatted(fmt.ctprintf("%s  •  Rough %.2f", sh_s, m.roughness))
				} else if m, mok := engine.material_load(pit.entry.guid); mok && m != nil {
					sh_s := !engine.asset_guid_is_empty(m.custom_shader) ? "Custom GLSL" : (m.shader == .Unlit ? "Unlit" : "Lit PBR")
					im.TextDisabledUnformatted(fmt.ctprintf("%s  •  Rough %.2f", sh_s, m.roughness))
				}
			} else if kind_lbl == "Texture" && !engine.asset_guid_is_empty(pit.entry.guid) {
				if tc, has_tc := &engine.texture_cache[pit.entry.guid]; has_tc && tc.gfx != nil {
					im.TextDisabledUnformatted(fmt.ctprintf("%dx%d px", tc.width, tc.height))
				}
			} else if kind_lbl == "Scene / Prefab" && !engine.asset_guid_is_empty(pit.entry.guid) {
				if rinfo, rok := engine.asset_db_get_root_info(pit.entry.guid); rok && rinfo.root_name != "" {
					im.TextDisabledUnformatted(fmt.ctprintf("Root: %s", rinfo.root_name))
				}
			}

			if pit.sub_label != "" {
				im.TextDisabledUnformatted(widgets.temp_cstr(pit.sub_label))
			} else if pit.path != "" {
				im.PushTextWrapPos(im.GetWindowPos().x + im.GetWindowWidth() - 6.0)
				im.TextDisabledUnformatted(widgets.temp_cstr(pit.path))
				im.PopTextWrapPos()
			}
		}
	}
	im.EndChild()
	_ = dl
	return res
}
