package hierarchy

// Hierarchy Scene Navigator popup, Separate-to-New-Scene modal & Instantiate-Scene modal.

import "core:fmt"
import "core:os"
import "core:strings"
import "core:mem"
import "core:slice"
import "core:path/filepath"
import im "haati:external/odin-imgui"
import engine "haati:engine"
import wnd "haati:editor/window"
import icons "haati:editor/icons"
import undo "haati:editor/undo"
import widgets "haati:editor/widgets"
import mat_studio "haati:editor/material_studio"
import file_exp "haati:editor/file_explorer"

@(private = "file") _vh_show_instantiate_modal: bool = false
@(private = "file") _vh_instantiate_modal_open_pending: bool = false
@(private = "file") _vh_instantiate_force_root: bool = false
@(private = "file") _vh_instantiate_search_buf: [128]u8
@(private = "file") _vh_selected_scene_guid: engine.Asset_GUID
// Separate / Move Selected Objects to New Scene modal state
@(private = "file") _vh_show_separate_scene_modal:      bool = false
@(private = "file") _vh_separate_modal_open_pending:    bool = false
@(private = "file") _vh_separate_into_existing_mode:    bool = false
@(private = "file") _vh_separate_existing_target_buf:   [256]u8
@(private = "file") _vh_separate_existing_target_len:   int = 0
@(private = "file") _vh_separate_scene_filter_buf:      [128]u8
@(private = "file") _vh_separate_new_subfolder_buf:     [128]u8
@(private = "file") _vh_separate_show_new_subfolder:    bool = false
@(private = "file") _vh_separate_scene_name_buf:        [128]u8
@(private = "file") _vh_separate_scene_dir_buf:         [256]u8
@(private = "file") _vh_separate_remove_originals:      bool = true
@(private = "file") _vh_separate_replace_with_instance: bool = false
@(private = "file") _vh_separate_center_at_origin:      bool = false
@(private = "file") _vh_separate_save_current_scene:    bool = true

// Quick Scene Switcher & Session Scene Navigation History
@(private = "file") _vh_scene_nav_search_buf:           [128]u8
@(private = "file") _vh_scene_nav_new_name_buf:         [128]u8
@(private = "package") _vh_scene_nav_show_new_input:       bool = false
@(private = "file") _vh_scene_nav_rename_buf:           [128]u8
@(private = "file") _vh_scene_nav_show_rename_input:    bool = false
@(private = "file") _vh_auto_save_on_scene_switch:      bool = true
@(private = "package") _vh_prev_scene_path_buf:            [512]u8
@(private = "package") _vh_prev_scene_path_len:            int = 0
@(private = "file") _vh_recent_scenes_buf:              [12][512]u8
@(private = "file") _vh_recent_scenes_len:              [12]int
@(private = "file") _vh_recent_scenes_count:            int = 0
@(private = "file")
_vh_collect_top_level_selected_for_separate :: proc(alloc := context.temp_allocator) -> [dynamic]engine.Transform_Handle {
	out := make([dynamic]engine.Transform_Handle, 0, 8, alloc)
	w := engine.ctx_world()
	if w == nil do return out

	raw := make([dynamic]engine.Transform_Handle, 0, 8, context.temp_allocator)
	all_sel := engine.inspector_selection_all()
	if len(all_sel) > 0 {
		for h in all_sel {
			if h == {} || !engine.pool_valid(&w.transforms, engine.Handle(h)) do continue
			t := engine.pool_get(&w.transforms, engine.Handle(h))
			if t == nil || t.parent.handle == {} do continue // Skip scene root
			append(&raw, h)
		}
	} else if _vh_selected_tH != {} && engine.pool_valid(&w.transforms, engine.Handle(_vh_selected_tH)) {
		t := engine.pool_get(&w.transforms, engine.Handle(_vh_selected_tH))
		if t != nil && t.parent.handle != {} {
			append(&raw, _vh_selected_tH)
		}
	}

	// Filter out any selected node whose ancestor is also in `raw` so subtrees are never duplicated
	for h in raw {
		has_sel_ancestor := false
		for other in raw {
			if other != h && _vh_is_ancestor(other, h) {
				has_sel_ancestor = true
				break
			}
		}
		if !has_sel_ancestor {
			append(&out, h)
		}
	}
	return out
}

// ─────────────────────────────────────────────────────────────
// SCENE DISCOVERY, QUICK SCENE SWITCHER & NAVIGATION HELPERS
// ─────────────────────────────────────────────────────────────

VH_Project_Scene_Entry :: struct {
	guid:        engine.Asset_GUID,
	disk_path:   string,
	display_dir: string,
	name:        string,
}

@(private = "file")
_vh_fast_display_scene_path :: proc(path: string, alloc := context.temp_allocator) -> string {
	trimmed := strings.trim_space(path)
	if len(trimmed) == 0 do return ""
	norm, _ := strings.replace_all(trimmed, "\\", "/", context.temp_allocator)
	if strings.has_prefix(norm, "packages/") {
		after_pkg := strings.trim_prefix(norm, "packages/")
		return fmt.aprintf("../plugins/%s", after_pkg, allocator = alloc)
	}
	return strings.clone(norm, alloc)
}

@(private = "package")
_vh_normalize_scene_disk_path :: proc(path: string, alloc := context.temp_allocator) -> string {
	trimmed := strings.trim_space(path)
	if len(trimmed) == 0 do return ""
	resolved := mat_studio.resolve_disk_path(trimmed, context.temp_allocator)
	norm, _ := strings.replace_all(resolved, "\\", "/", context.temp_allocator)
	return strings.clone(norm, alloc)
}

@(private = "package")
_vh_record_recent_scene :: proc(path: string) {
	norm := _vh_fast_display_scene_path(path, context.temp_allocator)
	if len(norm) == 0 do return

	// Remove existing duplicate entry if already in recent list
	existing_idx := -1
	for i in 0 ..< _vh_recent_scenes_count {
		cur := string(_vh_recent_scenes_buf[i][:_vh_recent_scenes_len[i]])
		if strings.equal_fold(cur, norm) || strings.equal_fold(filepath.stem(cur), filepath.stem(norm)) {
			existing_idx = i
			break
		}
	}

	if existing_idx == 0 {
		return
	}

	limit := existing_idx if existing_idx > 0 else min(_vh_recent_scenes_count, len(_vh_recent_scenes_buf) - 1)
	for i := limit; i > 0; i -= 1 {
		_vh_recent_scenes_buf[i] = _vh_recent_scenes_buf[i - 1]
		_vh_recent_scenes_len[i] = _vh_recent_scenes_len[i - 1]
	}

	n := min(len(norm), len(_vh_recent_scenes_buf[0]) - 1)
	mem.zero(&_vh_recent_scenes_buf[0], len(_vh_recent_scenes_buf[0]))
	copy(_vh_recent_scenes_buf[0][:n], norm[:n])
	_vh_recent_scenes_len[0] = n
	if existing_idx < 0 && _vh_recent_scenes_count < len(_vh_recent_scenes_buf) {
		_vh_recent_scenes_count += 1
	}
}

@(private = "package")
_vh_switch_to_scene_path :: proc(raw_path: string) -> bool {
	if engine.application_is_playing() {
		fmt.println("[Hierarchy] Stop Play Mode before switching scenes.")
		return false
	}
	disk_path := _vh_normalize_scene_disk_path(raw_path, context.temp_allocator)
	if len(disk_path) == 0 || !os.exists(disk_path) {
		fmt.printfln("[Hierarchy] Cannot switch to scene (file not found): '%s'", raw_path)
		return false
	}

	need_prompt := false
	cur_sc := engine.sm_scene_get_active()
	if cur_sc != nil && len(cur_sc.path) > 0 {
		cur_norm := _vh_normalize_scene_disk_path(cur_sc.path, context.temp_allocator)
		if !strings.equal_fold(cur_norm, disk_path) {
			mem.zero(&_vh_prev_scene_path_buf, len(_vh_prev_scene_path_buf))
			pn := min(len(cur_norm), len(_vh_prev_scene_path_buf) - 1)
			copy(_vh_prev_scene_path_buf[:pn], cur_norm[:pn])
			_vh_prev_scene_path_len = pn
		}
		_vh_record_recent_scene(cur_norm)
	}
	if sm := engine.ctx_scene_manager(); sm != nil {
		for i in 0 ..< sm.count {
			sc := sm.loaded[i]
			if sc == nil || !sc.dirty do continue
			if _vh_auto_save_on_scene_switch && len(sc.path) > 0 {
				if engine.path_is_readonly_engine_asset(sc.path) {
					fmt.printfln("[Hierarchy] Auto-save blocked for read-only engine scene '%s' — Save As into your project first.", sc.path)
					return false
				}
				if !engine.scene_save(sc, sc.path) {
					fmt.printfln("[Hierarchy] Auto-save failed for '%s' — aborting scene switch.", sc.path)
					return false
				}
			} else {
				need_prompt = true
			}
		}
	}

	_vh_record_recent_scene(disk_path)

	load_path := disk_path
	if db_p := _vh_to_asset_db_path(disk_path, context.temp_allocator); len(db_p) > 0 && os.exists(db_p) {
		load_path = db_p
	}
	if !wnd.request_open_scene(load_path, prompt_save = need_prompt) {
		if need_prompt do return false
		undo.purge_scenes(undo.get())
		loaded_sc := engine.scene_load_single_path(load_path)
		if loaded_sc == nil {
			fmt.printfln("[Hierarchy] Failed to load scene: '%s'", disk_path)
			return false
		}
		engine.sm_scene_set_active(loaded_sc)
	} else if engine.sm_scene_get_active() == nil {
		fmt.printfln("[Hierarchy] Failed to load scene: '%s'", disk_path)
		return false
	}

	_vh_selected_tH = {}
	_vh_anchor_tH = {}

	// Sync File Explorer to the switched scene's folder so the user can see it immediately
	// NOTE: filepath.dir returns a slice into disk_path — never delete it!
	sc_dir := filepath.dir(disk_path)
	norm_dir, _ := strings.replace_all(sc_dir, "\\", "/", context.temp_allocator)
	if len(norm_dir) > 0 && os.is_dir(norm_dir) {
		file_exp.navigate_to(norm_dir)
		file_exp.set_selection_by_path(disk_path)
	}

	return true
}

@(private = "file")
_vh_collect_all_project_scenes :: proc(alloc := context.temp_allocator) -> [dynamic]VH_Project_Scene_Entry {
	out := make([dynamic]VH_Project_Scene_Entry, 0, 32, alloc)
	seen := make(map[string]bool, 64, alloc)

	// 1. Pure in-memory collection from engine.asset_db (zero disk I/O per frame!)
	for id, path in engine.asset_db.guid_to_path {
		if !strings.has_suffix(strings.to_lower(path, alloc), ".scene") do continue
		disk_p := _vh_fast_display_scene_path(path, alloc)
		if len(disk_p) == 0 do continue
		stem := filepath.stem(disk_p)
		key := strings.to_lower(disk_p, alloc)
		if key in seen do continue
		seen[key] = true

		dir_raw := filepath.dir(disk_p) // slice into disk_p — do NOT delete!
		norm_dir, _ := strings.replace_all(dir_raw, "\\", "/", alloc)

		append(&out, VH_Project_Scene_Entry{
			guid        = engine.Asset_GUID(id),
			disk_path   = disk_p,
			display_dir = norm_dir,
			name        = stem,
		})
	}

	// 2. Also include any scenes in session recent history (e.g. newly separated scenes before asset_db refresh)
	for i in 0 ..< _vh_recent_scenes_count {
		r_path := string(_vh_recent_scenes_buf[i][:_vh_recent_scenes_len[i]])
		if len(r_path) == 0 do continue
		stem := filepath.stem(r_path)
		key := strings.to_lower(r_path, alloc)
		if key in seen do continue
		seen[key] = true

		dir_raw := filepath.dir(r_path) // slice into r_path — do NOT delete!
		norm_dir, _ := strings.replace_all(dir_raw, "\\", "/", alloc)
		resolved_guid, _ := engine.asset_db_get_guid(_vh_to_asset_db_path(r_path, alloc))

		append(&out, VH_Project_Scene_Entry{
			guid        = engine.Asset_GUID(resolved_guid),
			disk_path   = r_path,
			display_dir = norm_dir,
			name        = stem,
		})
	}

	slice.sort_by(out[:], proc(a, b: VH_Project_Scene_Entry) -> bool {
		if a.name != b.name do return a.name < b.name
		return a.disk_path < b.disk_path
	})
	return out
}

@(private = "file")
_vh_collect_all_project_folders :: proc(alloc := context.temp_allocator) -> [dynamic]string {
	out := make([dynamic]string, 0, 16, alloc)
	seen := make(map[string]bool, 32, alloc)

	add_folder :: proc(raw: string, seen: ^map[string]bool, out: ^[dynamic]string, alloc: mem.Allocator) {
		trimmed := strings.trim_space(raw)
		if len(trimmed) == 0 || trimmed == "." || trimmed == ".." do return
		norm, _ := strings.replace_all(trimmed, "\\", "/", alloc)
		norm = strings.trim_right(norm, "/")
		if len(norm) == 0 || norm == "." || norm == ".." do return
		if engine.has_active_project() && engine.path_is_readonly_engine_asset(norm) do return
		key := strings.to_lower(norm, alloc)
		if key in seen^ do return
		seen^[key] = true
		append(out, norm)
	}

	// Priority 1: Active scene directory (filepath.dir is a slice — do NOT delete!)
	if sc := engine.sm_scene_get_active(); sc != nil && len(sc.path) > 0 {
		d := filepath.dir(sc.path)
		add_folder(d, &seen, &out, alloc)
	}

	// Priority 2: Current File Explorer directory (if inside a specific subfolder)
	if exp_dir := file_exp.get_current_dir(); len(exp_dir) > 0 && exp_dir != "." && exp_dir != ".." {
		add_folder(exp_dir, &seen, &out, alloc)
	}

	// Priority 3: Any directory containing a .scene file in asset_db
	all_scenes := _vh_collect_all_project_scenes(alloc)
	for s in all_scenes {
		add_folder(s.display_dir, &seen, &out, alloc)
	}

	// Priority 4: Standard project scene/level directories (pure in-memory strings)
	if engine.has_active_project() {
		add_folder("Scenes", &seen, &out, alloc)
		add_folder("Levels", &seen, &out, alloc)
		add_folder("assets", &seen, &out, alloc)
		add_folder("assets/scenes", &seen, &out, alloc)
	} else {
		add_folder("assets", &seen, &out, alloc)
		add_folder("assets/scenes", &seen, &out, alloc)
	}

	return out
}

@(private = "file")
_vh_set_dir_buf :: proc(dir_str: string) {
	mem.zero(&_vh_separate_scene_dir_buf, len(_vh_separate_scene_dir_buf))
	norm, _ := strings.replace_all(dir_str, "\\", "/", context.temp_allocator)
	norm = strings.trim_right(norm, "/")
	n := min(len(norm), len(_vh_separate_scene_dir_buf) - 1)
	copy(_vh_separate_scene_dir_buf[:n], norm[:n])
}

@(private = "file")
_vh_set_name_buf :: proc(name_str: string) {
	mem.zero(&_vh_separate_scene_name_buf, len(_vh_separate_scene_name_buf))
	n := min(len(name_str), len(_vh_separate_scene_name_buf) - 1)
	copy(_vh_separate_scene_name_buf[:n], name_str[:n])
}

@(private = "package")
_vh_draw_scene_navigator_popup :: proc(cur_sc: ^engine.Scene) {
	im.SetNextWindowSize({520, 470}, .Always)
	if !im.BeginPopup("##VHSceneNavigatorPopup") do return
	defer im.EndPopup()

	cur_norm := cur_sc != nil ? _vh_fast_display_scene_path(cur_sc.path, context.temp_allocator) : ""

	im.TextColoredUnformatted({0.38, 0.86, 1.0, 1.0}, fmt.ctprintf("%s  Quick Scene Navigator", icons.ICON_MD_LAYERS))
	im.SameLine(300.0)
	im.Checkbox("Auto-Save on Switch", &_vh_auto_save_on_scene_switch)
	widgets.tooltip("Automatically saves the current scene if it has unsaved changes before switching to another scene")

	im.Separator()
	im.Spacing()

	// Top quick action row: [+ New Empty Scene], [Rename Scene], [Reveal in Explorer], [Separate Selected...]
	im.PushStyleColorImVec4(.Button, {0.16, 0.44, 0.30, 0.92})
	im.PushStyleColorImVec4(.ButtonHovered, {0.22, 0.58, 0.40, 1.0})
	if im.Button(fmt.ctprintf("%s New Empty Scene", icons.ICON_MD_ADD)) {
		_vh_scene_nav_show_new_input = !_vh_scene_nav_show_new_input
		_vh_scene_nav_show_rename_input = false
		if _vh_scene_nav_show_new_input {
			default_new := "New_Scene"
			mem.zero(&_vh_scene_nav_new_name_buf, len(_vh_scene_nav_new_name_buf))
			copy(_vh_scene_nav_new_name_buf[:len(default_new)], default_new)
		}
	}
	im.PopStyleColor(2)
	widgets.tooltip("Create a brand-new empty .scene in the current scene's folder and switch to it immediately")

	if len(cur_norm) > 0 {
		im.SameLine(0, 6)
		if im.Button(fmt.ctprintf("%s Rename Scene", icons.ICON_MD_EDIT)) {
			_vh_scene_nav_show_rename_input = !_vh_scene_nav_show_rename_input
			_vh_scene_nav_show_new_input = false
			if _vh_scene_nav_show_rename_input {
				cur_stem := filepath.stem(cur_norm)
				mem.zero(&_vh_scene_nav_rename_buf, len(_vh_scene_nav_rename_buf))
				n := min(len(cur_stem), len(_vh_scene_nav_rename_buf) - 1)
				copy(_vh_scene_nav_rename_buf[:n], cur_stem[:n])
			}
		}
		widgets.tooltip(fmt.ctprintf("Rename the current scene file ('%s') on disk", filepath.base(cur_norm)))

		im.SameLine(0, 6)
		if im.Button(fmt.ctprintf("%s Reveal in Explorer", icons.ICON_MD_FOLDER)) {
			disk_cur := _vh_normalize_scene_disk_path(cur_norm, context.temp_allocator)
			d := filepath.dir(disk_cur) // slice into disk_cur — do NOT delete!
			norm_d, _ := strings.replace_all(d, "\\", "/", context.temp_allocator)
			if os.is_dir(norm_d) {
				file_exp.navigate_to(norm_d)
				file_exp.set_selection_by_path(disk_cur)
			}
			im.CloseCurrentPopup()
		}
		widgets.tooltip(fmt.ctprintf("Highlight '%s' in File Explorer", cur_norm))
	}

	sep_targets := _vh_collect_top_level_selected_for_separate(context.temp_allocator)
	if len(sep_targets) > 0 {
		im.SameLine(0, 6)
		im.PushStyleColorImVec4(.Button, {0.18, 0.38, 0.68, 0.92})
		if im.Button(fmt.ctprintf("%s Move (%d)...", icons.ICON_MD_OPEN_IN_NEW, len(sep_targets))) {
			im.CloseCurrentPopup()
			_vh_open_separate_to_new_scene_modal()
		}
		im.PopStyleColor(1)
		widgets.tooltip("Separate or move the currently selected hierarchy objects into another scene")
	}

	// Inline [Rename Scene] bar
	if _vh_scene_nav_show_rename_input && cur_sc != nil && len(cur_norm) > 0 {
		im.Spacing()
		im.PushStyleColorImVec4(.ChildBg, {0.18, 0.16, 0.24, 0.95})
		if im.BeginChild("##VHRenameSceneBox", {500, 38}, {.Borders}) {
			im.SetNextItemWidth(260)
			ren_enter := im.InputTextWithHint("##VHRenameSceneInput", "New scene name...", cstring(raw_data(_vh_scene_nav_rename_buf[:])), len(_vh_scene_nav_rename_buf), {.EnterReturnsTrue})
			im.SameLine(0, 6)
			if im.Button(fmt.ctprintf("%s Apply Rename", icons.ICON_MD_CHECK)) || ren_enter {
				if engine.application_is_playing() {
					fmt.printf("[Hierarchy] Stop Play Mode before renaming scenes.\n")
				} else {
					raw_ren := strings.trim_space(string(cstring(raw_data(_vh_scene_nav_rename_buf[:]))))
					if len(raw_ren) > 0 {
						if !strings.has_suffix(strings.to_lower(raw_ren, context.temp_allocator), ".scene") {
							raw_ren = fmt.tprintf("%s.scene", raw_ren)
						}
						disk_cur := _vh_normalize_scene_disk_path(cur_sc.path, context.temp_allocator)
						if engine.has_active_project() && engine.path_is_readonly_engine_asset(disk_cur) {
							fmt.printf("[Hierarchy] Read-only engine scene cannot be renamed: %s\n", disk_cur)
						} else if os.exists(disk_cur) {
							if new_p, ok := file_exp.rename_entry(disk_cur, raw_ren); ok {
								defer delete(new_p)
								delete(cur_sc.path)
								cur_sc.path = strings.clone(new_p)
								_vh_record_recent_scene(new_p)
								engine.asset_db_request_refresh()
								file_exp.request_refresh()
								_vh_scene_nav_show_rename_input = false
							}
						} else if engine.is_safe_filename_segment(raw_ren) {
							// File was already renamed on disk in same folder; point cur_sc.path to it if strictly writable inside project.
							d := filepath.dir(disk_cur) // slice — do NOT delete!
							cand, _ := filepath.join({d, raw_ren}, context.temp_allocator)
							norm_cand, _ := strings.replace_all(cand, "\\", "/", context.temp_allocator)
							if os.exists(norm_cand) && engine.path_is_writable_in_active_project(norm_cand) {
								delete(cur_sc.path)
								cur_sc.path = strings.clone(norm_cand)
								_vh_scene_nav_show_rename_input = false
							}
						}
					}
				}
			}
			im.SameLine(0, 4)
			if im.Button("Cancel##VHRenameSceneCancel") {
				_vh_scene_nav_show_rename_input = false
			}
		}
		im.EndChild()
		im.PopStyleColor(1)
	}

	// Inline [+ New Empty Scene] creator bar
	if _vh_scene_nav_show_new_input {
		im.Spacing()
		im.PushStyleColorImVec4(.ChildBg, {0.12, 0.17, 0.24, 0.95})
		if im.BeginChild("##VHNewEmptySceneBox", {500, 38}, {.Borders}) {
			im.SetNextItemWidth(250)
			enter_pressed := im.InputTextWithHint("##VHNewSceneInput", "Scene name...", cstring(raw_data(_vh_scene_nav_new_name_buf[:])), len(_vh_scene_nav_new_name_buf), {.EnterReturnsTrue})
			im.SameLine(0, 6)
			if im.Button(fmt.ctprintf("%s Create & Open", icons.ICON_MD_CHECK)) || enter_pressed {
				if engine.application_is_playing() {
					fmt.printf("[Hierarchy] Stop Play Mode before creating a new scene.\n")
				} else {
					raw_new := strings.trim_space(string(cstring(raw_data(_vh_scene_nav_new_name_buf[:]))))
					if strings.has_suffix(strings.to_lower(raw_new, context.temp_allocator), ".scene") {
						raw_new = raw_new[:len(raw_new) - 6]
					}
					raw_new = engine.sanitize_filename_segment(raw_new, "New_Scene", context.temp_allocator)
					target_dir := "assets/scenes"
					if len(cur_norm) > 0 {
						d := filepath.dir(cur_norm) // slice into cur_norm — do NOT delete!
						nd, _ := strings.replace_all(d, "\\", "/", context.temp_allocator)
						if len(nd) > 0 && nd != "." && engine.path_is_writable_in_active_project(nd) {
							target_dir = nd
						}
					} else if exp_d := file_exp.get_current_dir(); len(exp_d) > 0 && exp_d != "." && exp_d != ".." {
						nd, _ := strings.replace_all(exp_d, "\\", "/", context.temp_allocator)
						if engine.path_is_writable_in_active_project(nd) {
							target_dir = nd
						}
					}
					if !engine.path_is_writable_in_active_project(target_dir) {
						target_dir = "assets/scenes"
					}
					if engine.path_is_writable_in_active_project(target_dir) {
						_ = os.make_directory_all(target_dir)
					}
					dir_clean := strings.trim_right(target_dir, "/")
					new_scene_path := fmt.tprintf("%s/%s.scene", dir_clean, raw_new)
					for n := 2; os.exists(new_scene_path) && n < 1000; n += 1 {
						new_scene_path = fmt.tprintf("%s/%s_%d.scene", dir_clean, raw_new, n)
					}
					if !os.exists(new_scene_path) && engine.scene_save_empty_to_file(raw_new, new_scene_path) {
						engine.asset_db_request_refresh()
						file_exp.request_refresh()
						_vh_scene_nav_show_new_input = false
						_vh_switch_to_scene_path(new_scene_path)
						im.CloseCurrentPopup()
					}
				}
			}
			im.SameLine(0, 4)
			if im.Button("Cancel##VHNewSceneCancel") {
				_vh_scene_nav_show_new_input = false
			}
		}
		im.EndChild()
		im.PopStyleColor(1)
	}

	im.Spacing()

	// Search filter input
	sr_nav := widgets.search_bar(_vh_scene_nav_search_buf[:], widgets.Search_Bar_Opts{
		id    = "##VHSceneNavSearch",
		hint  = "Filter scenes by name or folder...",
		mode  = .Toolbar,
		width = 500,
	})
	filter_str := sr_nav.query
	filter_lower := strings.to_lower(filter_str, context.temp_allocator)

	// Recent / Session Scenes Quick Chips (when not filtering — pure in-memory check!)
	if len(filter_lower) == 0 && _vh_recent_scenes_count > 1 {
		im.Spacing()
		im.TextColoredUnformatted({0.95, 0.80, 0.35, 0.95}, fmt.ctprintf("%s  Recent in Session:", icons.ICON_MD_HISTORY))
		shown_recent := 0
		for i in 0 ..< _vh_recent_scenes_count {
			r_path := string(_vh_recent_scenes_buf[i][:_vh_recent_scenes_len[i]])
			if len(r_path) == 0 || strings.equal_fold(filepath.stem(r_path), filepath.stem(cur_norm)) do continue
			r_stem := filepath.stem(r_path)
			if shown_recent > 0 do im.SameLine(0, 5)
			im.PushStyleColorImVec4(.Button, {0.16, 0.25, 0.38, 0.92})
			im.PushStyleColorImVec4(.ButtonHovered, {0.24, 0.38, 0.58, 1.0})
			if im.SmallButton(fmt.ctprintf("%s %s##VHRecent_%d", icons.ICON_MD_OPEN_IN_NEW, r_stem, i)) {
				if _vh_switch_to_scene_path(r_path) {
					im.CloseCurrentPopup()
				}
			}
			im.PopStyleColor(2)
			widgets.tooltip(fmt.ctprintf("Switch to '%s'", r_path))
			shown_recent += 1
			if shown_recent >= 4 do break
		}
	}

	im.Spacing()
	all_scenes := _vh_collect_all_project_scenes(context.temp_allocator)
	im.TextColoredUnformatted({0.65, 0.78, 0.95, 1.0}, fmt.ctprintf("All Project Scenes (%d):", len(all_scenes)))

	list_h: f32 = (_vh_scene_nav_show_new_input || _vh_scene_nav_show_rename_input) ? 195.0 : 240.0
	if im.BeginChild("##VHSceneNavList", {500, list_h}, {.Borders}) {
		shown_count := 0
		for sc_entry, idx in all_scenes {
			if len(filter_lower) > 0 {
				if !strings.contains(strings.to_lower(sc_entry.name, context.temp_allocator), filter_lower) &&
				   !strings.contains(strings.to_lower(sc_entry.display_dir, context.temp_allocator), filter_lower) {
					continue
				}
			}
			shown_count += 1
			is_active := strings.equal_fold(sc_entry.disk_path, cur_norm)

			im.PushIDInt(i32(idx))
			avail_w: f32 = 478.0
			action_reserve: f32 = 86.0

			if is_active {
				im.PushStyleColorImVec4(.Text, {0.30, 0.95, 0.58, 1.0})
			}
			row_label := fmt.ctprintf(
				"%s  %s%s   [%s]##SceneRow",
				is_active ? icons.ICON_MD_CHECK : icons.ICON_MD_LAYERS,
				sc_entry.name,
				is_active ? " (ACTIVE)" : "",
				sc_entry.display_dir,
			)
			if im.Selectable(row_label, is_active, {}, {avail_w - action_reserve, 22}) {
				if !is_active {
					if _vh_switch_to_scene_path(sc_entry.disk_path) {
						im.CloseCurrentPopup()
					}
				}
			}
			if is_active {
				im.PopStyleColor(1)
			}
			widgets.tooltip(fmt.ctprintf("Click to open '%s'", sc_entry.disk_path))

			// Right-side quick buttons: [Folder] and [+ Child]
			im.SameLine(avail_w - action_reserve + 8.0)
			if im.SmallButton(fmt.ctprintf("%s##Rev", icons.ICON_MD_FOLDER)) {
				if os.is_dir(sc_entry.display_dir) {
					file_exp.navigate_to(sc_entry.display_dir)
					file_exp.set_selection_by_path(sc_entry.disk_path)
				}
			}
			widgets.tooltip(fmt.ctprintf("Reveal '%s' in File Explorer", sc_entry.disk_path))

			im.SameLine(0, 4)
			can_nest := !is_active && sc_entry.guid != {} && cur_sc != nil
			if !can_nest do im.BeginDisabled()
			if im.SmallButton("+Child##Nest") {
				parent_tH := engine.Transform_Handle(cur_sc.root.handle)
				if _vh_selected_tH != {} do parent_tH = _vh_selected_tH
				g := undo.group_begin("Instantiate Nested Scene")
				defer undo.group_end(&g)
				undo.record_selection_snapshot()
				inst_h := engine.scene_instantiate_guid_nested(sc_entry.guid, parent_tH)
				if inst_h != {} {
					engine.transform_ensure_unique_name(inst_h)
					undo.record_create(inst_h, parent_tH)
					cur_sc.dirty = true
					undo.group_commit(&g)
					_vh_select_node(inst_h, ping = true)
					im.CloseCurrentPopup()
				}
			}
			if !can_nest do im.EndDisabled()
			widgets.tooltip("Instantiate this scene as a Nested Child Node in the current scene")

			im.PopID()
		}

		if shown_count == 0 {
			im.TextDisabled("No matching .scene files found.")
		}
	}
	im.EndChild()
}

// ─────────────────────────────────────────────────────────────
// SEPARATE / MOVE SELECTED OBJECTS TO NEW OR EXISTING SCENE
// ─────────────────────────────────────────────────────────────

@(private = "package")
_vh_open_separate_to_new_scene_modal :: proc() {
	targets := _vh_collect_top_level_selected_for_separate(context.temp_allocator)
	if len(targets) == 0 do return

	w := engine.ctx_world()
	default_name := "Separated_Scene"
	if w != nil && engine.pool_valid(&w.transforms, engine.Handle(targets[0])) {
		if t0 := engine.pool_get(&w.transforms, engine.Handle(targets[0])); t0 != nil && len(t0.name) > 0 {
			default_name = fmt.tprintf("%s_Scene", t0.name)
		}
	}
	_vh_set_name_buf(default_name)

	default_dir := "assets/scenes"
	if sc := engine.sm_scene_get_active(); sc != nil && len(sc.path) > 0 {
		dir_p := filepath.dir(sc.path) // slice into sc.path — do NOT delete!
		norm_dir, _ := strings.replace_all(dir_p, "\\", "/", context.temp_allocator)
		if len(norm_dir) > 0 && norm_dir != "." && !(engine.has_active_project() && engine.path_is_readonly_engine_asset(norm_dir)) {
			default_dir = norm_dir
		}
	} else if exp_dir := file_exp.get_current_dir(); len(exp_dir) > 0 && exp_dir != "." && exp_dir != ".." {
		norm_dir, _ := strings.replace_all(exp_dir, "\\", "/", context.temp_allocator)
		if len(norm_dir) > 0 && norm_dir != "." && !(engine.has_active_project() && engine.path_is_readonly_engine_asset(norm_dir)) {
			default_dir = norm_dir
		}
	}
	_vh_set_dir_buf(default_dir)

	_vh_separate_show_new_subfolder = false
	mem.zero(&_vh_separate_new_subfolder_buf, len(_vh_separate_new_subfolder_buf))
	mem.zero(&_vh_separate_scene_filter_buf, len(_vh_separate_scene_filter_buf))

	_vh_show_separate_scene_modal = true
	_vh_separate_modal_open_pending = true
}

@(private = "file")
_vh_execute_separate_to_new_scene :: proc(open_new_scene_after: bool) -> bool {
	w := engine.ctx_world()
	cur_sc := engine.sm_scene_get_active()
	if w == nil || cur_sc == nil do return false

	targets := _vh_collect_top_level_selected_for_separate(context.temp_allocator)
	if len(targets) == 0 do return false

	out_path: string
	raw_name: string
	append_mode := _vh_separate_into_existing_mode

	if append_mode {
		if _vh_separate_existing_target_len <= 0 do return false
		target_existing := string(_vh_separate_existing_target_buf[:_vh_separate_existing_target_len])
		out_path = _vh_normalize_scene_disk_path(target_existing, context.temp_allocator)
		if len(out_path) == 0 do return false
		if !engine.path_is_writable_in_active_project(out_path) do return false
		raw_name = filepath.stem(out_path)
	} else {
		raw_name = strings.trim_space(string(cstring(raw_data(_vh_separate_scene_name_buf[:]))))
		if len(raw_name) == 0 do raw_name = "Separated_Scene"
		if strings.has_suffix(strings.to_lower(raw_name, context.temp_allocator), ".scene") {
			raw_name = raw_name[:len(raw_name) - 6]
		}
		if !engine.is_safe_filename_segment(raw_name) do return false

		raw_dir := strings.trim_space(string(cstring(raw_data(_vh_separate_scene_dir_buf[:]))))
		if len(raw_dir) == 0 do raw_dir = "assets/scenes"
		norm_dir, _ := strings.replace_all(raw_dir, "\\", "/", context.temp_allocator)
		norm_dir = strings.trim_right(norm_dir, "/")

		out_path = fmt.tprintf("%s/%s.scene", norm_dir, raw_name)
		if !engine.path_is_writable_in_active_project(norm_dir) || !engine.path_is_writable_in_active_project(out_path) {
			return false
		}

		// Ensure output directory exists
		_ = os.make_directory("assets")
		if norm_dir != "assets" {
			_ = os.make_directory_all(norm_dir)
		}
	}

	valid_targets := make([dynamic]engine.Transform_Handle, 0, len(targets), context.temp_allocator)
	parent_handles := make([dynamic]engine.Transform_Handle, 0, len(targets), context.temp_allocator)
	world_positions := make([dynamic][3]f32, 0, len(targets), context.temp_allocator)
	world_rotations := make([dynamic][4]f32, 0, len(targets), context.temp_allocator)
	world_scales    := make([dynamic][3]f32, 0, len(targets), context.temp_allocator)

	avg_pos := [3]f32{0, 0, 0}
	for h in targets {
		if h == {} || !engine.pool_valid(&w.transforms, engine.Handle(h)) do continue
		t := engine.pool_get(&w.transforms, engine.Handle(h))
		if t == nil do continue
		tw := engine.transform_world(h)
		append(&valid_targets, h)
		append(&parent_handles, engine.Transform_Handle(t.parent.handle))
		append(&world_positions, tw.position)
		append(&world_rotations, tw.rotation)
		append(&world_scales, tw.scale)
		avg_pos += tw.position
	}
	if len(valid_targets) == 0 do return false
	avg_pos /= f32(len(valid_targets))

	if _vh_separate_center_at_origin {
		for &wp in world_positions {
			wp -= avg_pos
		}
	}

	// Save separated subtrees directly into the target `.scene` file (creating or appending)
	if engine.application_is_playing() {
		fmt.println("[Hierarchy] Stop Play Mode before separating objects into a scene file.")
		return false
	}
	if engine.path_is_readonly_engine_asset(out_path) {
		fmt.printfln("[Hierarchy] Refusing to write separated scene into read-only engine asset path '%s'.", out_path)
		return false
	}
	saved_ok := engine.scene_save_subtrees_to_file(
		cur_sc,
		valid_targets[:],
		world_positions[:],
		world_rotations[:],
		world_scales[:],
		raw_name,
		out_path,
		append_mode,
	)
	if !saved_ok {
		fmt.printfln("[Hierarchy] Failed to save separated scene to '%s'", out_path)
		return false
	}
	// scene_save_subtrees_to_file already requested a refresh if needed; avoid redundant duplicate refresh here.
	file_exp.request_refresh()
	_vh_record_recent_scene(out_path)

	// Optionally remove original selected objects from current scene (with Undo support!)
	if _vh_separate_remove_originals {
		g := undo.group_begin("Separate Objects to Scene")
		defer undo.group_end(&g)
		undo.record_selection_snapshot()

		first_parent := parent_handles[0]
		for orig_h in valid_targets {
			if engine.pool_valid(&w.transforms, engine.Handle(orig_h)) {
				undo.record_delete(orig_h)
			}
		}

		// Optionally instantiate the newly created scene in place of the removed objects
		var_inst_h: engine.Transform_Handle = {}
		if !append_mode && _vh_separate_replace_with_instance {
			db_p := _vh_to_asset_db_path(out_path, context.temp_allocator)
			guid_id, gok := engine.asset_db_get_guid(db_p)
			if !gok do guid_id, gok = engine.asset_db_get_guid(out_path)
			if gok {
				inst_parent := first_parent
				if inst_parent == {} || !engine.pool_valid(&w.transforms, engine.Handle(inst_parent)) {
					inst_parent = engine.Transform_Handle(cur_sc.root.handle)
				}
				var_inst_h = engine.scene_instantiate_guid_nested(engine.Asset_GUID(guid_id), inst_parent)
				if var_inst_h != {} {
					if _vh_separate_center_at_origin {
						if it_tr := engine.pool_get(&w.transforms, engine.Handle(var_inst_h)); it_tr != nil {
							it_tr.position = avg_pos
						}
					}
					engine.transform_ensure_unique_name(var_inst_h)
					undo.record_create(var_inst_h, inst_parent)
				}
			}
		}

		cur_sc.dirty = true
		undo.group_commit(&g)

		if var_inst_h != {} {
			_vh_select_node(var_inst_h, ping = true)
		} else {
			_vh_selected_tH = {}
			_vh_anchor_tH = {}
			engine.inspector_request_selection_op({}, .Clear)
			engine.inspector_set_active_selection({})
			engine.inspector_set_inspected_selection({})
		}

		if _vh_separate_save_current_scene && len(cur_sc.path) > 0 && !engine.application_is_playing() {
			engine.scene_save(cur_sc, cur_sc.path)
		}
	}

	if open_new_scene_after {
		_vh_switch_to_scene_path(out_path)
	} else {
		// Even when staying in current scene, reveal the target folder in File Explorer so it's 1 click away
		out_dir := filepath.dir(out_path) // slice into out_path — do NOT delete!
		norm_out_dir, _ := strings.replace_all(out_dir, "\\", "/", context.temp_allocator)
		if os.is_dir(norm_out_dir) {
			file_exp.navigate_to(norm_out_dir)
			file_exp.set_selection_by_path(out_path)
		}
	}

	fmt.printfln("[Hierarchy] Separated %d object(s) into scene '%s' (append=%v)", len(valid_targets), out_path, append_mode)
	return true
}

@(private = "package")
_draw_separate_to_new_scene_modal :: proc() {
	if !_vh_show_separate_scene_modal do return
	if _vh_separate_modal_open_pending {
		im.OpenPopup("Separate / Move Selected to New Scene", {})
		_vh_separate_modal_open_pending = false
	}

	widgets.center_next_window_on_active_monitor(.Appearing)
	im.SetNextWindowSize({600, 560}, .Appearing)

	if im.BeginPopupModal("Separate / Move Selected to New Scene", &_vh_show_separate_scene_modal, {}) {
		im.TextColoredUnformatted({0.35, 0.88, 1.0, 1.0}, fmt.ctprintf("%s  Separate / Move Selected Objects to Scene", icons.ICON_MD_OPEN_IN_NEW))
		im.TextDisabled("Create a new .scene or move/append directly into any existing .scene with 1 click:")
		im.Separator()
		im.Spacing()

		targets := _vh_collect_top_level_selected_for_separate(context.temp_allocator)
		w := engine.ctx_world()
		cur_sc := engine.sm_scene_get_active()
		cur_norm := cur_sc != nil ? _vh_fast_display_scene_path(cur_sc.path, context.temp_allocator) : ""

		im.TextColoredUnformatted({0.95, 0.82, 0.35, 1.0}, fmt.ctprintf("Selected Top-Level Objects (%d):", len(targets)))
		if im.BeginChild("##SepTargetList", {-1, 56}, {.Borders}) {
			for h in targets {
				if w != nil && engine.pool_valid(&w.transforms, engine.Handle(h)) {
					if t := engine.pool_get(&w.transforms, engine.Handle(h)); t != nil {
						badge := _vh_get_badge(t, h)
						im.TextColoredUnformatted(badge.color, fmt.ctprintf(" • %s  %s  [%s]", badge.icon, t.name, badge.type_name))
					}
				}
			}
		}
		im.EndChild()

		im.Spacing()

		// ── MODE TOGGLE TABS: [Create New .scene] vs [Move / Append into Existing .scene] ──
		tab_w := (im.GetContentRegionAvail().x - 8.0) * 0.5
		new_mode_active := !_vh_separate_into_existing_mode
		if new_mode_active {
			im.PushStyleColorImVec4(.Button, {0.16, 0.46, 0.76, 0.96})
			im.PushStyleColorImVec4(.ButtonHovered, {0.22, 0.54, 0.86, 1.0})
		} else {
			im.PushStyleColorImVec4(.Button, {0.16, 0.20, 0.28, 0.85})
			im.PushStyleColorImVec4(.ButtonHovered, {0.22, 0.28, 0.38, 0.95})
		}
		if im.Button(fmt.ctprintf("%s  Create New .scene File", icons.ICON_MD_ADD), {tab_w, 28}) {
			_vh_separate_into_existing_mode = false
		}
		im.PopStyleColor(2)

		im.SameLine(0, 8)
		if _vh_separate_into_existing_mode {
			im.PushStyleColorImVec4(.Button, {0.16, 0.54, 0.38, 0.96})
			im.PushStyleColorImVec4(.ButtonHovered, {0.22, 0.64, 0.46, 1.0})
		} else {
			im.PushStyleColorImVec4(.Button, {0.16, 0.20, 0.28, 0.85})
			im.PushStyleColorImVec4(.ButtonHovered, {0.22, 0.28, 0.38, 0.95})
		}
		if im.Button(fmt.ctprintf("%s  Move / Append into Existing .scene", icons.ICON_MD_LAYERS), {tab_w, 28}) {
			_vh_separate_into_existing_mode = true
		}
		im.PopStyleColor(2)

		im.Spacing()

		all_scenes := _vh_collect_all_project_scenes(context.temp_allocator)
		all_folders := _vh_collect_all_project_folders(context.temp_allocator)

		if !_vh_separate_into_existing_mode {
			// ── MODE A: CREATE NEW .SCENE FILE ──
			im.Text("New Scene Name:")
			im.SetNextItemWidth(-1)
			im.InputTextWithHint("##SepSceneName", "Enter scene name...", cstring(raw_data(_vh_separate_scene_name_buf[:])), len(_vh_separate_scene_name_buf), {})

			im.Spacing()
			im.Text("Target Folder (Click a preset or browse — no typing needed):")

			// Quick 1-click folder buttons
			cur_dir_str := strings.trim_space(string(cstring(raw_data(_vh_separate_scene_dir_buf[:]))))
			for folder_p, f_idx in all_folders {
				if f_idx >= 4 do break
				if f_idx > 0 do im.SameLine(0, 5)
				is_cur_f := strings.equal_fold(cur_dir_str, folder_p)
				if is_cur_f {
					im.PushStyleColorImVec4(.Button, {0.18, 0.48, 0.78, 0.95})
				} else {
					im.PushStyleColorImVec4(.Button, {0.18, 0.24, 0.34, 0.88})
				}
				short_lbl := filepath.base(folder_p)
				if short_lbl == "." || len(short_lbl) == 0 do short_lbl = folder_p
				if im.SmallButton(fmt.ctprintf("%s %s##QF_%d", icons.ICON_MD_FOLDER, short_lbl, f_idx)) {
					_vh_set_dir_buf(folder_p)
					cur_dir_str = folder_p
				}
				im.PopStyleColor(1)
				widgets.tooltip(fmt.ctprintf("Use folder: %s", folder_p))
			}

			// Dropdown Folder Picker + [+ Subfolder] button
			im.SetNextItemWidth(-125)
			if im.BeginCombo("##SepFolderCombo", fmt.ctprintf("%s  %s", icons.ICON_MD_FOLDER_OPEN, len(cur_dir_str) > 0 ? cur_dir_str : "Select folder...")) {
				for folder_p, fi in all_folders {
					is_sel := strings.equal_fold(cur_dir_str, folder_p)
					if im.Selectable(fmt.ctprintf("%s  %s##SepFolder_%d", icons.ICON_MD_FOLDER, folder_p, fi), is_sel) {
						_vh_set_dir_buf(folder_p)
						cur_dir_str = folder_p
					}
				}
				im.EndCombo()
			}
			im.SameLine(0, 6)
			if im.Button(fmt.ctprintf("%s Subfolder", icons.ICON_MD_ADD), {118, 0}) {
				_vh_separate_show_new_subfolder = !_vh_separate_show_new_subfolder
			}

			if _vh_separate_show_new_subfolder {
				im.SetNextItemWidth(-150)
				sub_enter := im.InputTextWithHint("##SepNewSubfolder", "New subfolder name...", cstring(raw_data(_vh_separate_new_subfolder_buf[:])), len(_vh_separate_new_subfolder_buf), {.EnterReturnsTrue})
				im.SameLine(0, 6)
				if im.Button("Use Subfolder", {142, 0}) || sub_enter {
					sub_str := strings.trim_space(string(cstring(raw_data(_vh_separate_new_subfolder_buf[:]))))
					if len(sub_str) > 0 && engine.is_safe_filename_segment(sub_str) {
						base_d := len(cur_dir_str) > 0 ? strings.trim_right(cur_dir_str, "/") : "assets/scenes"
						if !engine.path_is_writable_in_active_project(base_d) {
							base_d = "assets/scenes"
						}
						combined := fmt.tprintf("%s/%s", base_d, sub_str)
						if engine.path_is_writable_in_active_project(combined) {
							_ = os.make_directory(combined)
							_vh_set_dir_buf(combined)
							_vh_separate_show_new_subfolder = false
							mem.zero(&_vh_separate_new_subfolder_buf, len(_vh_separate_new_subfolder_buf))
						}
					}
				}
			}

			// Show existing .scene files in the selected folder so user can see what's inside or click one
			im.Spacing()
			im.TextDisabled("Existing .scene files in selected folder (click to reuse name, double-click to append):")
			if im.BeginChild("##SepFolderScenesPreview", {-1, 78}, {.Borders}) {
				in_folder_count := 0
				for sc_e, si in all_scenes {
					if strings.equal_fold(sc_e.display_dir, cur_dir_str) {
						in_folder_count += 1
						is_cur_active := strings.equal_fold(sc_e.disk_path, cur_norm)
						lbl := fmt.ctprintf("%s  %s.scene%s##SepPrev_%d", icons.ICON_MD_LAYERS, sc_e.name, is_cur_active ? "  [Current Active Scene]" : "", si)
						if im.Selectable(lbl, false, {.AllowDoubleClick}) {
							_vh_set_name_buf(sc_e.name)
							if im.IsMouseDoubleClicked(.Left) && !is_cur_active {
								_vh_separate_into_existing_mode = true
								mem.zero(&_vh_separate_existing_target_buf, len(_vh_separate_existing_target_buf))
								tn := min(len(sc_e.disk_path), len(_vh_separate_existing_target_buf) - 1)
								copy(_vh_separate_existing_target_buf[:tn], sc_e.disk_path[:tn])
								_vh_separate_existing_target_len = tn
							}
						}
					}
				}
				if in_folder_count == 0 {
					im.TextDisabled(" (No existing .scene files in this folder yet)")
				}
			}
			im.EndChild()
		} else {
			// ── MODE B: MOVE / APPEND INTO EXISTING .SCENE ──
			im.TextColored({0.40, 0.92, 0.65, 1.0}, "Click a target .scene below to append the selected object(s) into it:")

			sr_sep := widgets.search_bar(_vh_separate_scene_filter_buf[:], widgets.Search_Bar_Opts{
				id    = "##SepExistingFilter",
				hint  = "Search existing project scenes...",
				mode  = .Toolbar,
				width = max(120.0, im.GetContentRegionAvail().x),
			})
			filter_lower := strings.to_lower(sr_sep.query, context.temp_allocator)

			sel_existing := _vh_separate_existing_target_len > 0 ? string(_vh_separate_existing_target_buf[:_vh_separate_existing_target_len]) : ""

			if im.BeginChild("##SepExistingSceneList", {-1, 155}, {.Borders}) {
				shown := 0
				for sc_e, si in all_scenes {
					// Skip current active scene (moving into the same scene is a no-op)
					if strings.equal_fold(sc_e.disk_path, cur_norm) do continue
					if len(filter_lower) > 0 {
						if !strings.contains(strings.to_lower(sc_e.name, context.temp_allocator), filter_lower) &&
						   !strings.contains(strings.to_lower(sc_e.display_dir, context.temp_allocator), filter_lower) {
							continue
						}
					}
					shown += 1
					is_sel := strings.equal_fold(sel_existing, sc_e.disk_path)
					row_lbl := fmt.ctprintf("%s  %s   ( %s )##SepExist_%d", icons.ICON_MD_LAYERS, sc_e.name, sc_e.display_dir, si)
					if im.Selectable(row_lbl, is_sel, {.AllowDoubleClick}) {
						mem.zero(&_vh_separate_existing_target_buf, len(_vh_separate_existing_target_buf))
						tn := min(len(sc_e.disk_path), len(_vh_separate_existing_target_buf) - 1)
						copy(_vh_separate_existing_target_buf[:tn], sc_e.disk_path[:tn])
						_vh_separate_existing_target_len = tn
						sel_existing = sc_e.disk_path
					}
				}
				if shown == 0 {
					im.TextDisabled("No other .scene files found in project. Switch to 'Create New .scene File' above!")
				}
			}
			im.EndChild()
		}

		im.Spacing()
		im.Checkbox("Remove Selected Objects from Current Scene (Move instead of Copy)", &_vh_separate_remove_originals)
		widgets.tooltip("Deletes the selected objects from the current scene after saving them to the target scene (Undoable with Ctrl+Z!)")

		if _vh_separate_remove_originals {
			im.Indent(18.0)
			if !_vh_separate_into_existing_mode {
				im.Checkbox("Replace Removed Objects with Nested Instance of New Scene", &_vh_separate_replace_with_instance)
				widgets.tooltip("Spawns the new .scene as a Nested Child Scene right where the separated objects were!")
			}
			im.Checkbox("Auto-Save Current Scene After Moving", &_vh_separate_save_current_scene)
			im.Unindent(18.0)
		}

		im.Checkbox("Center Separated Objects at World Origin (0, 0, 0) in Target Scene", &_vh_separate_center_at_origin)
		widgets.tooltip("When enabled, shifts the separated objects so their average position is at (0, 0, 0) in the target scene. When unchecked, preserves their exact World coordinates.")

		im.Spacing()
		im.Separator()
		im.Spacing()

		can_exec := len(targets) > 0 && (!_vh_separate_into_existing_mode || _vh_separate_existing_target_len > 0)
		if !can_exec do im.BeginDisabled()
		im.PushStyleColorImVec4(.Button, {0.16, 0.56, 0.38, 0.95})
		stay_lbl := _vh_separate_into_existing_mode ? fmt.ctprintf("%s  Move into Selected Scene (Stay Here)", icons.ICON_MD_CHECK) : fmt.ctprintf("%s  Separate (Stay in Current Scene)", icons.ICON_MD_CHECK)
		if im.Button(stay_lbl, {245, 30}) {
			if _vh_execute_separate_to_new_scene(open_new_scene_after = false) {
				_vh_show_separate_scene_modal = false
				im.CloseCurrentPopup()
			}
		}
		im.PopStyleColor(1)

		im.SameLine(0, 8)
		im.PushStyleColorImVec4(.Button, {0.18, 0.45, 0.78, 0.95})
		open_lbl := _vh_separate_into_existing_mode ? fmt.ctprintf("%s  Move & Open Target Scene", icons.ICON_MD_OPEN_IN_NEW) : fmt.ctprintf("%s  Separate & Open New Scene", icons.ICON_MD_OPEN_IN_NEW)
		if im.Button(open_lbl, {220, 30}) {
			if _vh_execute_separate_to_new_scene(open_new_scene_after = true) {
				_vh_show_separate_scene_modal = false
				im.CloseCurrentPopup()
			}
		}
		im.PopStyleColor(1)
		if !can_exec do im.EndDisabled()

		im.SameLine(0, 8)
		if im.Button("Cancel", {72, 30}) {
			_vh_show_separate_scene_modal = false
			im.CloseCurrentPopup()
		}

		im.EndPopup()
	}
}

@(private = "package")
_vh_open_instantiate_modal :: proc(force_root: bool = false) {
	_vh_show_instantiate_modal = true
	_vh_instantiate_modal_open_pending = true
	_vh_instantiate_force_root = force_root
	_vh_instantiate_search_buf = {}
	_vh_selected_scene_guid = {}
}

@(private = "file")
_vh_instantiate_selected_scene :: proc() {
	if _vh_selected_scene_guid == {} do return
	s := engine.sm_scene_get_active()
	if s == nil do return

	parent_tH := engine.Transform_Handle(s.root.handle)
	if !_vh_instantiate_force_root && _vh_selected_tH != {} {
		parent_tH = _vh_selected_tH
	}

	g := undo.group_begin("Instantiate Nested Scene")
	defer undo.group_end(&g)
	undo.record_selection_snapshot()
	inst_h := engine.scene_instantiate_guid_nested(_vh_selected_scene_guid, parent_tH)
	if inst_h != {} {
		engine.transform_ensure_unique_name(inst_h)
		undo.record_create(inst_h, parent_tH)
		s.dirty = true
		undo.group_commit(&g)
		_vh_select_node(inst_h, ping = true)
	}
}

@(private = "package")
_draw_instantiate_scene_modal :: proc() {
	if !_vh_show_instantiate_modal do return
	if _vh_instantiate_modal_open_pending {
		im.OpenPopup("Instantiate Child Scene", {})
		_vh_instantiate_modal_open_pending = false
	}

	widgets.center_next_window_on_active_monitor(.Appearing)
	im.SetNextWindowSize({520, 420}, .Appearing)

	if im.BeginPopupModal("Instantiate Child Scene", &_vh_show_instantiate_modal, {}) {
		im.TextColoredUnformatted({0.82, 0.45, 1.0, 1.0}, fmt.ctprintf("%s  Instantiate Scene as Nested Child Node", icons.ICON_MD_PLAY_CIRCLE))
		im.TextDisabled("Select an authored .scene from your project to instance into the hierarchy:")
		im.Separator()
		im.Spacing()

		sr_inst := widgets.search_bar(_vh_instantiate_search_buf[:], widgets.Search_Bar_Opts{
			id    = "##SceneFilter",
			hint  = "Search scenes...",
			mode  = .Toolbar,
			width = max(120.0, im.GetContentRegionAvail().x),
		})
		filter_lower := strings.to_lower(sr_inst.query, context.temp_allocator)

		im.Spacing()

		all_scenes := _vh_collect_all_project_scenes(context.temp_allocator)

		if im.BeginChild("##SceneList", {-1, -45}, {.Borders}) {
			shown := 0
			for sc_entry, si in all_scenes {
				if sc_entry.guid == {} do continue
				if len(filter_lower) > 0 &&
				   !strings.contains(strings.to_lower(sc_entry.name, context.temp_allocator), filter_lower) &&
				   !strings.contains(strings.to_lower(sc_entry.display_dir, context.temp_allocator), filter_lower) {
					continue
				}
				shown += 1
				is_sel := _vh_selected_scene_guid == sc_entry.guid
				line_lbl := fmt.ctprintf("%s  %s  ( %s )##InstSc_%d", icons.ICON_MD_PLAY_CIRCLE, sc_entry.name, sc_entry.display_dir, si)
				if im.Selectable(line_lbl, is_sel, {.AllowDoubleClick}) {
					_vh_selected_scene_guid = sc_entry.guid
					if im.IsMouseDoubleClicked(.Left) {
						_vh_instantiate_selected_scene()
						_vh_show_instantiate_modal = false
						im.CloseCurrentPopup()
					}
				}
			}

			if shown == 0 {
				im.TextDisabled("No matching .scene files found in the project.")
			}
		}
		im.EndChild()

		im.Spacing()
		can_instantiate := _vh_selected_scene_guid != {}
		if !can_instantiate do im.BeginDisabled()
		if im.Button(fmt.ctprintf("%s  Instantiate", icons.ICON_MD_CHECK), {130, 30}) {
			_vh_instantiate_selected_scene()
			_vh_show_instantiate_modal = false
			im.CloseCurrentPopup()
		}
		if !can_instantiate do im.EndDisabled()

		im.SameLine(0, 15)
		if im.Button(fmt.ctprintf("%s  Cancel", icons.ICON_MD_CLOSE), {100, 30}) {
			_vh_show_instantiate_modal = false
			im.CloseCurrentPopup()
		}

		im.EndPopup()
	}
}
