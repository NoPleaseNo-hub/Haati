package file_explorer

// File Explorer: grid/list content views, drag-drop, marquee selection & asset creation modals.

import "core:fmt"
import "core:math"
import "core:os"
import "core:path/filepath"
import "core:strings"
import im "haati:external/odin-imgui"
import wnd "haati:editor/window"
import icons "haati:editor/icons"
import thm "haati:editor/theme"
import undo "haati:editor/undo"
import engine "haati:engine"
import editor_visuals "haati:editor/editor_visuals"
import hooks "haati:editor/plugin_hooks"
import cs "haati:editor/code_studio"
import mat_studio "haati:editor/material_studio"
import menu "haati:editor/menu"
import widgets "haati:editor/widgets"
import vs "haati:editor/visual_script"

@(private = "file") _marquee_active:             bool = false
@(private = "file") _marquee_start:              im.Vec2
@(private = "file") _marquee_additive:           bool = false
@(private = "file")
_item_matches_category_filter :: proc(item: File_Item, filter: Explorer_Category_Filter) -> bool {
	if filter == .All do return true
	ext := item.extension
	#partial switch filter {
	case .Folders:
		return item.is_dir
	case .Meshes:
		return !item.is_dir && (ext == ".glb" || ext == ".gltf" || ext == ".obj" || ext == ".fbx" || ext == ".fmesh")
	case .Textures:
		return !item.is_dir && (ext == ".png" || ext == ".jpg" || ext == ".jpeg" || ext == ".bmp" || ext == ".tga" || ext == ".hdr")
	case .Materials:
		return !item.is_dir && (ext == ".mat" || ext == ".glsl" || ext == ".vert" || ext == ".frag")
	case .Audio:
		return !item.is_dir && (ext == ".wav" || ext == ".ogg" || ext == ".mp3" || ext == ".flac")
	case .Scenes:
		return !item.is_dir && (ext == ".scene" || ext == ".prefab")
	case .Scripts:
		return !item.is_dir && (ext == ".odin" || ext == ".bodin" || ext == ".json" || ext == ".md" || ext == ".txt")
	}
	return true
}
@(private = "package")
_draw_modals :: proc() {
	center := widgets.active_monitor_center()

	// 1. New Folder Modal
	if _show_new_folder && !im.IsPopupOpen("Create New Folder", {}) {
		im.OpenPopup("Create New Folder", {})
	}
	im.SetNextWindowPos(center, .Appearing, im.Vec2{0.5, 0.5})
	if im.BeginPopupModal("Create New Folder", &_show_new_folder, {.AlwaysAutoResize}) {
		im.TextColoredUnformatted({0.3, 0.75, 1.0, 1.0}, fmt.ctprintf("%s  Create New Folder", icons.ICON_MD_FOLDER))
		im.Separator()
		im.Spacing()

		im.Text("Folder Name:")
		im.SetNextItemWidth(-1)
		enter_pressed := im.InputText("##NewFolderName", cstring(raw_data(_new_folder_buf[:])), len(_new_folder_buf), {.EnterReturnsTrue})

		im.Spacing()
		im.Separator()
		im.Spacing()

		if im.Button(fmt.ctprintf("%s  Create", icons.ICON_MD_CHECK), {110, 30}) || enter_pressed {
			name := strings.string_from_null_terminated_ptr(raw_data(_new_folder_buf[:]), len(_new_folder_buf))
			if len(strings.trim_space(name)) > 0 {
				created_p, ok := create_folder(_get_current_dir(), name)
				if ok {
					delete(created_p)
					_needs_refresh = true
				}
			}
			_show_new_folder = false
			im.CloseCurrentPopup()
		}
		im.SameLine(0, 15)
		if im.Button(fmt.ctprintf("%s  Cancel", icons.ICON_MD_CLOSE), {110, 30}) {
			_show_new_folder = false
			im.CloseCurrentPopup()
		}
		im.EndPopup()
	}

	// 2. New Scene / Level Modal
	if _show_new_scene && !im.IsPopupOpen("Create New Level / Scene", {}) {
		im.OpenPopup("Create New Level / Scene", {})
	}
	im.SetNextWindowPos(center, .Appearing, im.Vec2{0.5, 0.5})
	if im.BeginPopupModal("Create New Level / Scene", &_show_new_scene, {.AlwaysAutoResize}) {
		im.TextColoredUnformatted({0.8, 0.45, 1.0, 1.0}, fmt.ctprintf("%s  Create New Scene (.scene)", icons.ICON_MD_PLAY_CIRCLE))
		im.Separator()
		im.Spacing()

		im.Text("Scene Name:")
		if im.IsWindowAppearing() do im.SetKeyboardFocusHere()
		im.SetNextItemWidth(320)
		enter_pressed := im.InputText("##NewSceneName", cstring(raw_data(_new_scene_buf[:])), len(_new_scene_buf), {.EnterReturnsTrue})

		im.Spacing()
		im.Separator()
		im.Spacing()

		if im.Button(fmt.ctprintf("%s  Create Scene", icons.ICON_MD_CHECK), {140, 30}) || enter_pressed {
			name := strings.string_from_null_terminated_ptr(raw_data(_new_scene_buf[:]), len(_new_scene_buf))
			if len(strings.trim_space(name)) > 0 {
				new_path, ok := create_level_scene(_get_current_dir(), name)
				if ok {
					defer delete(new_path)
					_needs_refresh = true
					engine.asset_db_request_refresh()
					_open_scene_in_editor(new_path)
				}
			}
			_show_new_scene = false
			im.CloseCurrentPopup()
		}
		im.SameLine(0, 15)
		if im.Button(fmt.ctprintf("%s  Cancel", icons.ICON_MD_CLOSE), {110, 30}) {
			_show_new_scene = false
			im.CloseCurrentPopup()
		}
		im.EndPopup()
	}

	// 3. New Odin Script Modal
	if _show_new_script && !im.IsPopupOpen("Create New Odin Script", {}) {
		im.OpenPopup("Create New Odin Script", {})
	}
	im.SetNextWindowPos(center, .Appearing, im.Vec2{0.5, 0.5})
	if im.BeginPopupModal("Create New Odin Script", &_show_new_script, {.AlwaysAutoResize}) {
		im.TextColoredUnformatted({0.35, 0.7, 1.0, 1.0}, fmt.ctprintf("%s  Create New Odin Component (.odin)", icons.ICON_MD_CODE))
		im.Separator()
		im.Spacing()
		_draw_new_script_package_preview(_get_current_dir())
		im.Spacing()

		im.Text("Component / Script Name:")
		if im.IsWindowAppearing() do im.SetKeyboardFocusHere()
		im.SetNextItemWidth(340)
		enter_pressed := im.InputText("##NewScriptName", cstring(raw_data(_new_script_buf[:])), len(_new_script_buf), {.EnterReturnsTrue})

		im.Spacing()
		im.Separator()
		im.Spacing()

		if im.Button(fmt.ctprintf("%s  Create Script", icons.ICON_MD_CHECK), {140, 30}) || enter_pressed {
			name := strings.string_from_null_terminated_ptr(raw_data(_new_script_buf[:]), len(_new_script_buf))
			if len(strings.trim_space(name)) > 0 {
				new_path, ok := create_odin_script(_get_current_dir(), name)
				if ok {
					defer delete(new_path)
					_needs_refresh = true
					engine.asset_db_request_refresh()
					open_script_in_ide(new_path)
				}
			}
			_show_new_script = false
			im.CloseCurrentPopup()
		}
		im.SameLine(0, 15)
		if im.Button(fmt.ctprintf("%s  Cancel", icons.ICON_MD_CLOSE), {110, 30}) {
			_show_new_script = false
			im.CloseCurrentPopup()
		}
		im.EndPopup()
	}

	// 3b. New Blueprint Script Modal (.bodin)
	if _show_new_bodin && !im.IsPopupOpen("Create New Blueprint Script", {}) {
		im.OpenPopup("Create New Blueprint Script", {})
	}
	im.SetNextWindowPos(center, .Appearing, im.Vec2{0.5, 0.5})
	if im.BeginPopupModal("Create New Blueprint Script", &_show_new_bodin, {.AlwaysAutoResize}) {
		im.TextColoredUnformatted({0.35, 0.7, 1.0, 1.0}, fmt.ctprintf("%s  Create New Blueprint Script (.bodin + .odin)", icons.ICON_MD_ACCOUNT_TREE))
		im.Separator()
		im.Spacing()
		_draw_new_script_package_preview(_get_current_dir())
		im.Spacing()

		im.Text("Blueprint Script Name:")
		if im.IsWindowAppearing() do im.SetKeyboardFocusHere()
		im.SetNextItemWidth(340)
		enter_pressed := im.InputText("##NewBodinName", cstring(raw_data(_new_bodin_buf[:])), len(_new_bodin_buf), {.EnterReturnsTrue})

		im.Spacing()
		im.Separator()
		im.Spacing()

		if im.Button(fmt.ctprintf("%s  Create Blueprint", icons.ICON_MD_CHECK), {155, 30}) || enter_pressed {
			name := strings.string_from_null_terminated_ptr(raw_data(_new_bodin_buf[:]), len(_new_bodin_buf))
			if len(strings.trim_space(name)) > 0 {
				rel_bp, _, ok := vs.create_new_blueprint_asset(name, _get_current_dir(), switch_in_studio = false)
				if ok {
					_needs_refresh = true
					engine.asset_db_request_refresh()
					vs.open_blueprint_in_studio(rel_bp)
				}
			}
			_show_new_bodin = false
			im.CloseCurrentPopup()
		}
		im.SameLine(0, 15)
		if im.Button(fmt.ctprintf("%s  Cancel", icons.ICON_MD_CLOSE), {110, 30}) {
			_show_new_bodin = false
			im.CloseCurrentPopup()
		}
		im.EndPopup()
	}

	// 4. Rename Modal
	if _show_rename_modal && !im.IsPopupOpen("Rename Item", {}) {
		im.OpenPopup("Rename Item", {})
	}
	im.SetNextWindowPos(center, .Appearing, im.Vec2{0.5, 0.5})
	if im.BeginPopupModal("Rename Item", &_show_rename_modal, {.AlwaysAutoResize}) {
		im.TextColoredUnformatted({0.3, 0.75, 1.0, 1.0}, fmt.ctprintf("%s  Rename", icons.ICON_MD_EDIT))
		im.Separator()
		im.Spacing()

		im.Text("New Name:")
		im.SetNextItemWidth(-1)
		if im.IsWindowAppearing() {
			im.SetKeyboardFocusHere()
		}
		enter_pressed := im.InputText("##RenameInput", cstring(raw_data(_rename_buf[:])), len(_rename_buf), {.EnterReturnsTrue})

		im.Spacing()
		im.Separator()
		im.Spacing()

		if im.Button(fmt.ctprintf("%s  Rename", icons.ICON_MD_CHECK), {110, 30}) || enter_pressed {
			new_name := strings.string_from_null_terminated_ptr(raw_data(_rename_buf[:]), len(_rename_buf))
			if len(strings.trim_space(new_name)) > 0 {
				target_path := string(_rename_target_path_buf[:_rename_target_path_len])
				new_path, ok := rename_entry(target_path, new_name)
				if ok {
					defer delete(new_path)
					vs.invalidate_blueprint_assets_cache()
					_clear_selection()
					_needs_refresh = true
				}
			}
			_show_rename_modal = false
			im.CloseCurrentPopup()
		}
		im.SameLine(0, 15)
		if im.Button(fmt.ctprintf("%s  Cancel", icons.ICON_MD_CLOSE), {110, 30}) || im.IsKeyPressed(.Escape, false) {
			_show_rename_modal = false
			im.CloseCurrentPopup()
		}
		im.EndPopup()
	}

	// 5. Custom Folder Color Modal (Unreal Engine Style)
	if _show_color_picker && !im.IsPopupOpen("Set Folder Color", {}) {
		im.OpenPopup("Set Folder Color", {})
	}
	im.SetNextWindowPos(center, .Appearing, im.Vec2{0.5, 0.5})
	if im.BeginPopupModal("Set Folder Color", &_show_color_picker, {.AlwaysAutoResize}) {
		folder_name := string(_color_picker_folder_buf[:_color_picker_folder_len])
		im.TextColoredUnformatted({0.35, 0.75, 1.0, 1.0}, fmt.ctprintf("%s  Set Folder Color: \"%s\"", icons.ICON_MD_PALETTE, folder_name))
		im.Separator()
		im.Spacing()

		im.ColorPicker4("##FolderColorPicker", &_color_picker_current_col, {.NoAlpha, .NoSidePreview})

		im.Spacing()
		im.Separator()
		im.Spacing()

		if im.Button(fmt.ctprintf("%s  Apply Color", icons.ICON_MD_CHECK), {120, 30}) {
			editor_visuals.set_folder_color(folder_name, _color_picker_current_col)
			_show_color_picker = false
			im.CloseCurrentPopup()
		}
		im.SameLine(0, 12)
		if im.Button(fmt.ctprintf("%s  Reset Default", icons.ICON_MD_REFRESH), {120, 30}) {
			editor_visuals.clear_folder_color(folder_name)
			_show_color_picker = false
			im.CloseCurrentPopup()
		}
		im.SameLine(0, 12)
		if im.Button(fmt.ctprintf("%s  Cancel", icons.ICON_MD_CLOSE), {90, 30}) {
			_show_color_picker = false
			im.CloseCurrentPopup()
		}
		im.EndPopup()
	}

	// 6. Confirm Delete Modal (In-window popup modal — guaranteed to open from both context menu & Delete key!)
	if _show_delete_modal && !im.IsPopupOpen("Confirm Delete", {}) {
		im.OpenPopup("Confirm Delete", {})
	}
	im.SetNextWindowPos(center, .Appearing, im.Vec2{0.5, 0.5})
	if im.BeginPopupModal("Confirm Delete", &_show_delete_modal, {.AlwaysAutoResize}) {
		mp := thm.palette()
		sel_count := len(_selected_paths)
		target_path_single := _get_selected_path()
		single_is_link := sel_count <= 1 && engine.os_is_symlink_or_junction(target_path_single)
		header_txt := single_is_link \
			? fmt.ctprintf("%s  Confirm Unlink Junction", icons.ICON_MD_LINK_OFF) \
			: fmt.ctprintf("%s  Confirm Move to Trash", icons.ICON_MD_DELETE)
		im.TextColoredUnformatted(mp.status_error, header_txt)
		im.Separator()
		im.Spacing()

		if sel_count > 1 {
			n_links, n_dirs, n_files := 0, 0, 0
			for sp in _selected_paths {
				if engine.os_is_symlink_or_junction(sp) {
					n_links += 1
				} else if os.is_dir(sp) {
					n_dirs += 1
				} else {
					n_files += 1
				}
			}
			im.TextUnformatted(fmt.ctprintf("Remove %d selected items (%d files, %d folders, %d junctions)?", sel_count, n_files, n_dirs, n_links))
		} else {
			target_name := string(_delete_target_name_buf[:_delete_target_name_len])
			if single_is_link {
				im.TextUnformatted("Unlink this folder junction? (The linked target folder will NOT be deleted.)")
			} else {
				kind_str := "folder" if _delete_target_is_dir else "file"
				im.TextUnformatted(fmt.ctprintf("Move this %s to the OS Trash / Recycle Bin?", kind_str))
			}
			im.Spacing()
			im.TextColoredUnformatted(mp.status_warning, fmt.ctprintf("    \"%s\"", target_name))
		}
		im.Spacing()
		if single_is_link {
			im.TextDisabled("Only the junction link is removed; files inside the target directory stay untouched.")
		} else {
			im.TextDisabled("Normal files/folders are sent to the OS Recycle Bin / Trash; junctions are safely unlinked.")
		}
		im.Spacing()
		im.Separator()
		im.Spacing()

		im.PushStyleColorImVec4(.Button,        {0.78, 0.18, 0.18, 0.92})
		im.PushStyleColorImVec4(.ButtonHovered, {0.92, 0.24, 0.24, 1.00})
		im.PushStyleColorImVec4(.ButtonActive,  {1.00, 0.15, 0.15, 1.00})
		im.PushStyleColorImVec4(.Text,          {1.00, 1.00, 1.00, 1.00})
		btn_lbl := single_is_link \
			? fmt.ctprintf("%s  Unlink Junction (Enter)", icons.ICON_MD_LINK_OFF) \
			: fmt.ctprintf("%s  Move to Trash (Enter)", icons.ICON_MD_DELETE)
		confirm_hit := im.Button(btn_lbl, {210, 30}) || im.IsKeyPressed(.Enter, false)
		im.PopStyleColor(4)

		im.SameLine(0, 15)
		cancel_hit := im.Button(fmt.ctprintf("%s  Cancel (Esc)", icons.ICON_MD_CLOSE), {120, 30}) || im.IsKeyPressed(.Escape, false)

		if confirm_hit {
			if sel_count > 1 {
				for p in _selected_paths {
					if len(p) > 0 {
						delete_entry(p)
					}
				}
			} else {
				target_path := string(_delete_target_path_buf[:_delete_target_path_len])
				if len(target_path) > 0 {
					delete_entry(target_path)
				}
			}
			_clear_preview_cache()
			_clear_selection()
			vs.invalidate_blueprint_assets_cache()
			_needs_refresh     = true
			_show_delete_modal = false
			im.CloseCurrentPopup()
		} else if cancel_hit {
			_show_delete_modal = false
			im.CloseCurrentPopup()
		}
		im.EndPopup()
	}
}

// ─────────────────────────────────────────────────────────────
// TOP TOOLBAR & BREADCRUMBS
// ─────────────────────────────────────────────────────────────
@(private = "package")
_draw_create_asset_menu_items :: proc(target_dir: string, navigate_before := false, include_more := true) {
	if im.MenuItem(fmt.ctprintf("%s  New Folder...", icons.ICON_MD_FOLDER)) {
		if navigate_before do _navigate_to(target_dir)
		widgets.buf_set(_new_folder_buf[:], "New_Folder")
		_show_new_folder = true
	}
	if !navigate_before do im.Separator()
	if im.MenuItem(fmt.ctprintf("%s  New Level / Scene (.scene)...", icons.ICON_MD_PLAY_CIRCLE)) {
		if navigate_before do _navigate_to(target_dir)
		widgets.buf_set(_new_scene_buf[:], "New_Level.scene")
		_show_new_scene = true
	}
	if im.MenuItem(fmt.ctprintf("%s  New Odin Script (.odin)...", icons.ICON_MD_CODE)) {
		if navigate_before do _navigate_to(target_dir)
		_seed_new_script_name_buf(_new_script_buf[:], target_dir, ".odin")
		_show_new_script = true
	}
	if im.MenuItem(fmt.ctprintf("%s  New Blueprint Script (.bodin)...", icons.ICON_MD_ACCOUNT_TREE)) {
		if navigate_before do _navigate_to(target_dir)
		_seed_new_script_name_buf(_new_bodin_buf[:], target_dir, ".bodin")
		_show_new_bodin = true
	}
	if im.MenuItem(fmt.ctprintf("%s  New Material (.mat)", icons.ICON_MD_PALETTE)) {
		if navigate_before do _navigate_to(target_dir)
		_create_new_material_in_dir(target_dir)
	}
	if include_more {
		if im.BeginMenu(fmt.ctprintf("%s  More Asset Types", icons.ICON_MD_ADD_CIRCLE_OUTLINE)) {
			menu.draw_menu_sections({menu.section("Assets/Create", -14, menu.ORDER_DEFAULT)})
			im.EndMenu()
		}
	}
}

@(private = "file")
_draw_item_interactions :: proc(
	item:            File_Item,
	items:           []File_Item,
	badge_color:     im.Vec4,
	is_sel:          bool,
	clicked:         bool,
	double_clicked:  bool,
	ctx_popup_id:    cstring,
) {
	widgets.pin_active_drag_drop_tooltip()
	if im.BeginDragDropSource({}) {
		im.SetDragDropPayload("ASSET_PATH", raw_data(item.path), len(item.path))
		im.TextColoredUnformatted(badge_color, fmt.ctprintf("%s  %s", item.icon_code, item.name))
		if strings.has_suffix(item.name, ".bodin") {
			im.TextDisabled("-> Drop into Scene, Hierarchy, Inspector, or Folder")
		} else if strings.has_suffix(item.name, ".odin") {
			im.TextDisabled("-> Drop into Scene, Inspector, or Folder to Move")
		} else if strings.has_suffix(item.name, ".scene") || strings.has_suffix(item.name, ".glb") || strings.has_suffix(item.name, ".gltf") || strings.has_suffix(item.name, ".obj") {
			im.TextDisabled("-> Drop into Scene, Hierarchy, Faker CSG Slot, or Folder")
		} else {
			im.TextDisabled("-> Drop onto any Folder, Breadcrumb, or Tree Node to Move")
		}
		im.EndDragDropSource()
	}

	if item.is_dir {
		_accept_folder_drop_target(item.path)
	}

	if clicked {
		io := im.GetIO()
		if io.KeyCtrl {
			_toggle_selection(item)
		} else if io.KeyShift {
			_range_selection(item, items)
		} else {
			_set_selection(item)
		}
	}

	if _scroll_to_selected && is_sel {
		im.SetScrollHereY()
		_scroll_to_selected = false
	}

	if double_clicked {
		if item.is_dir {
			_navigate_to(item.path)
		} else {
			_open_file_item(item.path)
		}
	}

	if im.BeginPopupContextItem(ctx_popup_id) {
		if !_is_item_selected(item.path) {
			_set_selection(item)
		}
		_draw_item_context_menu(item)
		im.EndPopup()
	}
}

@(private = "package")
_draw_right_pane :: proc() {
	if _needs_refresh {
		_refresh_items()
		if _pending_select_len > 0 {
			sel_p := string(_pending_select_buf[:_pending_select_len])
			_pending_select_len = 0
			_set_selection_by_path(sel_p)
		}
	}

	query := _get_search_query()
	has_query := len(query) > 0

	raw_items: []File_Item
	if has_query {
		raw_items = _search_results[:]
	} else {
		raw_items = _items[:]
	}

	// Apply Category Filter Chip
	visible_items: []File_Item
	if _category_filter == .All {
		visible_items = raw_items
	} else {
		filtered := make([dynamic]File_Item, 0, len(raw_items), context.temp_allocator)
		for it in raw_items {
			if _item_matches_category_filter(it, _category_filter) {
				append(&filtered, it)
			}
		}
		visible_items = filtered[:]
	}

	if len(visible_items) == 0 {
		im.Spacing()
		if has_query {
			scope_str := "Active Folder (+Subfolders)"
			if _search_scope == .Active_Folder_Flat {
				scope_str = "Active Folder (Flat)"
			} else if _search_scope == .All_Project {
				scope_str = "Entire Project"
			}
			im.TextDisabledUnformatted(fmt.ctprintf("No items match your search filter \"%s\" in %s.", query, scope_str))
			im.TextDisabled("Try searching without special characters, or click the scope button above to switch to Project.")
		} else if _category_filter != .All {
			im.TextDisabled("No items in this folder match the active Category Filter.")
			if im.SmallButton("Reset Filter to [All]") {
				_category_filter = .All
			}
		} else {
			im.TextDisabled("This folder is empty.")
			im.TextDisabled("Right-click here or click [+ Add / Create] above to add a new level, script, or folder.")
		}
	} else if _is_grid_mode() {
		_draw_grid_view(visible_items)
	} else {
		_draw_list_view(visible_items)
	}

	// Context menu for empty space in content view
	if im.BeginPopupContextWindow("##ExplorerEmptyCtx", im.PopupFlags_NoOpenOverItems) {
		os_exp_name := get_os_explorer_name()
		if _has_selection {
			if im.MenuItem(fmt.ctprintf("%s  Show Selected \"%s\" in %s", icons.ICON_MD_FOLDER_OPEN, _get_selected_name(), os_exp_name)) {
				reveal_in_os(_get_selected_path())
			}
		}
		if im.MenuItem(fmt.ctprintf("%s  Show Current Folder in %s", icons.ICON_MD_FOLDER_OPEN, os_exp_name)) {
			reveal_in_os(_get_current_dir())
		}
		im.Separator()
		has_clip := _has_file_clipboard()
		if im.MenuItem(fmt.ctprintf("%s  Paste", icons.ICON_MD_CONTENT_PASTE), "Ctrl+V", false, has_clip) {
			_paste_from_clipboard()
		}
		im.Separator()
		_draw_create_asset_menu_items(_get_current_dir(), navigate_before = false, include_more = true)
		im.Separator()
		if im.MenuItem(fmt.ctprintf("%s  Refresh", icons.ICON_MD_REFRESH)) {
			_clear_preview_cache()
			_needs_refresh = true
		}
		im.EndPopup()
	}
}

@(private = "file")
_open_scene_in_editor :: proc(path: string) {
	if engine.application_is_playing() {
		fmt.println("[Explorer] Stop Play Mode before opening another scene.")
		return
	}
	clean_p, _ := filepath.clean(path, context.temp_allocator)
	norm_p, _ := strings.replace_all(clean_p, "\\", "/", context.temp_allocator)
	if _, ok := fe_detect_root_for_path(norm_p); !ok do return

	if !wnd.request_open_scene(norm_p) {
		engine.asset_db_request_refresh()
		undo.purge_scenes(undo.get())
		if scene := engine.scene_load_single_path(norm_p); scene != nil {
			engine.sm_scene_set_active(scene)
		}
	}
}

@(private = "package")
_open_file_item :: proc(path: string) {
	clean_p, _ := filepath.clean(path, context.temp_allocator)
	norm_p, _ := strings.replace_all(clean_p, "\\", "/", context.temp_allocator)
	if _, ok := fe_detect_root_for_path(norm_p); !ok do return

	// Defensive directory/junction guard: never fall through to OS shell open (Windows Explorer) for directories or NTFS junctions.
	if os.is_dir(norm_p) {
		_navigate_to(norm_p)
		return
	}

	ext := strings.to_lower(filepath.ext(norm_p), context.temp_allocator)

	// 1. Scene files (.scene) -> Open in Haati Editor
	if ext == ".scene" {
		_open_scene_in_editor(norm_p)
		return
	}

	// 2. Odin source scripts (.odin) -> Open in IDE; Unified Blueprint scripts (.bodin / .mhgraph) -> Unified Graph Studio
	if ext == ".bodin" {
		vs.open_blueprint_in_studio(norm_p)
		return
	}
	if ext == ".odin" {
		open_script_in_ide(norm_p)
		return
	}

	// 3. Material files (.mat) -> Open directly in standalone Material Shader Graph (`void_material_editor`)
	if ext == ".mat" {
		_show_inspector_pane = true
		mat_studio.connect_material_editor_to_path(norm_p)
		wnd.open("material_editor")
		return
	}

	// 4. Faker CSG Prefab (.fmesh) -> Open Inspector Preview & Spawn in Scene3D!
	if ext == ".fmesh" {
		_show_inspector_pane = true
		if hooks.cad.spawn_faker_mesh_from_binary != nil {
			if new_h := hooks.cad.spawn_faker_mesh_from_binary({0, 1.5, 0}, norm_p); new_h != {} {
				engine.inspector_request_select(new_h)
			}
		}
		return
	}

	// 5. Motion clips (.motion) -> Open in Motion & Curve Studio!
	if ext == ".motion" {
		if hooks.motion_open_clip_path(norm_p) do return
	}

	// 6. Audio clips (.wav / .ogg / .mp3 / .flac) -> Audition in Preview Pane!
	if ext == ".wav" || ext == ".ogg" || ext == ".mp3" || ext == ".flac" {
		_show_inspector_pane = true
		engine.asset_db_request_refresh()
		if guid, ok := _lookup_asset_guid_any_path(norm_p); ok {
			ag := engine.Asset_GUID(guid)
			if hooks.audio.preview_playing != nil && hooks.audio.preview_playing(ag) {
				if hooks.audio.preview_stop != nil do hooks.audio.preview_stop()
			} else if hooks.audio.preview_play != nil {
				_ = hooks.audio.preview_play(ag)
			}
		}
		return
	}

	// 6. Fallback: System OS default handler
	open_in_os(norm_p)
}

// ─────────────────────────────────────────────────────────────
// LIVE ASSET PREVIEW BUILDER & RENDERER (GPU THUMBNAILS + ZERO UI-THREAD STALLS)
// ─────────────────────────────────────────────────────────────
// Shared grid geometry helper so `_draw_grid_view` and cursor-anchored Ctrl+Wheel reflow
// stay 100% locked to the exact same column count and cell pitches.
@(private = "package")
_fe_grid_metrics :: proc(avail_w, base_sz, line_h, ui_s: f32) -> (cols: int, col_pitch: f32, row_pitch: f32) {
	card_w     := math.round(base_sz * ui_s)
	is_compact := base_sz < 76.0
	thumb_h    := math.round(card_w * (is_compact ? 0.84 : 0.80))
	footer_h   := is_compact ? math.round(line_h + 10.0 * ui_s) : max(44.0 * ui_s, line_h * 2.25 + 12.0 * ui_s)
	card_h     := thumb_h + footer_h
	spacing    := clamp(math.round(base_sz * 0.095 * ui_s), math.round(6.0 * ui_s), math.round(13.0 * ui_s))
	cols        = max(1, int((avail_w + spacing) / (card_w + spacing)))
	col_pitch   = card_w + spacing
	row_pitch   = card_h + spacing
	return
}

@(private = "file")
_draw_grid_view :: proc(items: []File_Item) {
	avail_w := im.GetContentRegionAvail().x
	line_h := im.GetTextLineHeight()
	ui_s := max(im.GetFontSize() / 14.0, 0.6)

	base_sz := _current_card_size()
	card_w := math.round(base_sz * ui_s)
	is_compact := base_sz < 76.0
	thumb_h := math.round(card_w * (is_compact ? 0.84 : 0.80))
	footer_h := is_compact ? math.round(line_h + 10.0 * ui_s) : max(44.0 * ui_s, line_h * 2.25 + 12.0 * ui_s)
	card_h := thumb_h + footer_h
	spacing_x := clamp(math.round(base_sz * 0.095 * ui_s), math.round(6.0 * ui_s), math.round(13.0 * ui_s))
	spacing_y := spacing_x

	cols := max(1, int((avail_w + spacing_x) / (card_w + spacing_x)))
	dl := im.GetWindowDrawList()
	io := im.GetIO()

	any_card_hovered := false
	any_card_active  := false
	marquee_dragging := _marquee_active && im.IsMouseDown(.Left) && im.IsMouseDragging(.Left, 4.0)
	m_min := im.Vec2{min(_marquee_start.x, io.MousePos.x), min(_marquee_start.y, io.MousePos.y)}
	m_max := im.Vec2{max(_marquee_start.x, io.MousePos.x), max(_marquee_start.y, io.MousePos.y)}
	marquee_hits := make([dynamic]File_Item, 0, 16, context.temp_allocator)

	im.PushStyleVarImVec2(.ItemSpacing, {spacing_x, spacing_y})
	defer im.PopStyleVar()

	for item, idx in items {
		im.PushIDInt(i32(idx))

		col_idx := idx % cols
		if col_idx > 0 {
			im.SameLine(0, spacing_x)
		}

		cursor_pos := im.GetCursorScreenPos()
		card_rect_max := im.Vec2{cursor_pos.x + card_w, cursor_pos.y + card_h}

		is_sel := _is_item_selected(item.path)
		btn_id := fmt.ctprintf("##CardBtn_%d", idx)

		// Invisible button covers card for interaction
		im.InvisibleButton(btn_id, {card_w, card_h})
		is_hovered := im.IsItemHovered()
		is_active  := im.IsItemActive()
		is_clicked := im.IsItemClicked(.Left)
		is_double_clicked := im.IsMouseDoubleClicked(.Left) && is_hovered

		if is_hovered do any_card_hovered = true
		if is_active  do any_card_active  = true

		if marquee_dragging {
			overlaps := card_rect_max.x >= m_min.x && cursor_pos.x <= m_max.x &&
			            card_rect_max.y >= m_min.y && cursor_pos.y <= m_max.y
			if overlaps {
				append(&marquee_hits, item)
			}
		}

		_draw_item_interactions(
			item,
			items,
			item.badge_color,
			is_sel,
			is_clicked && !_marquee_active,
			is_double_clicked,
			fmt.ctprintf("##CardCtx_%d", idx),
		)

		// Viewport Culling: skip all DrawList commands & uncached disk preview loads for off-screen cards!
		if !im.IsRectVisible(cursor_pos, card_rect_max) {
			im.PopID()
			continue
		}

		p := thm.palette()
		raw_icon_color := item.badge_color
		if item.is_dir {
			folder_key := filepath.base(item.path)
			fcol, has_fcol := editor_visuals.get_folder_color(folder_key)
			if has_fcol do raw_icon_color = fcol
		}
		icon_color := thm.adapt_badge_color(raw_icon_color)

		// 1. Soft Subtle Outer Drop Shadow
		im.DrawList_AddRectFilled(
			dl,
			{cursor_pos.x + 1.0, cursor_pos.y + 2.0},
			{card_rect_max.x + 1.5, card_rect_max.y + 2.5},
			im.GetColorU32ImVec4({0.0, 0.0, 0.0, p.is_light ? 0.08 : 0.26}),
			6.0,
		)

		// 2. Clean Antigravity Card Surface
		card_surf := p.is_light ? p.bg_recessed : p.bg_elevated
		if is_sel {
			card_surf = thm.lerp_col(card_surf, p.accent, p.is_light ? 0.10 : 0.15)
		} else if is_hovered {
			card_surf = p.bg_hover
		}
		im.DrawList_AddRectFilled(dl, cursor_pos, card_rect_max, im.GetColorU32ImVec4(card_surf), 6.0)

		// 3. Top Live Preview Viewport Box
		thumb_min := im.Vec2{cursor_pos.x + 2.0, cursor_pos.y + 2.0}
		thumb_max := im.Vec2{card_rect_max.x - 2.0, cursor_pos.y + thumb_h}
		_draw_card_live_preview(dl, item, thumb_min, thumb_max, icon_color, is_hovered, is_sel)

		// 4. Crisp 2px Category Accent Line separating Thumbnail and Footer
		accent_y := cursor_pos.y + thumb_h
		im.DrawList_AddRectFilled(
			dl,
			{cursor_pos.x + 1.0, accent_y},
			{card_rect_max.x - 1.0, accent_y + 2.0},
			im.GetColorU32ImVec4(thm.with_alpha(icon_color, (is_sel || is_hovered) ? 0.92 : 0.65)),
		)

		// 5. Clipped Footer Text + Type Pill Badge (Guaranteed Zero Overlap!)
		footer_clip_min := im.Vec2{cursor_pos.x + 4.0, accent_y + 4.0}
		footer_clip_max := im.Vec2{card_rect_max.x - 4.0, card_rect_max.y - 2.0}
		im.PushClipRect(footer_clip_min, footer_clip_max, true)

		// Row 1: Item Name (Pixel-accurate smart middle-ellipsis preserves extensions down to 48px tiles)
		pad_x: f32 = 4.0 if is_compact else 6.0
		max_text_w := max(16.0, card_w - pad_x * 2.0)
		name_cstr := _fit_card_name_to_px(item.name, item.extension, item.is_dir, max_text_w)
		name_y := accent_y + (4.5 if is_compact else 5.0)
		name_x := cursor_pos.x + pad_x
		if is_compact {
			name_w := im.CalcTextSize(name_cstr).x
			if name_w < max_text_w {
				name_x = cursor_pos.x + (card_w - name_w) * 0.5
			}
		}
		im.DrawList_AddText(dl, {name_x, name_y}, im.GetColorU32ImVec4(p.text_primary), name_cstr)

		if !is_compact {
			// Row 2: Clean Tonal Type Pill on Left + File Size on Right
			row2_y := name_y + line_h + 3.0
			tag_str := strings.to_upper(strings.trim_prefix(item.extension, "."), context.temp_allocator)
			if item.is_dir {
				tag_str = "LINK" if item.is_link else "FOLDER"
			} else if item.kind == .Model3D && len(tag_str) > 0 && len(tag_str) <= 4 {
				tag_str = fmt.tprintf("%s 3D", tag_str)
			} else if len(tag_str) == 0 {
				tag_str = "FILE"
			}
			tag_cstr := strings.clone_to_cstring(tag_str, context.temp_allocator)
			tag_sz := im.CalcTextSize(tag_cstr)
			pill_min := im.Vec2{cursor_pos.x + 5.0, row2_y}
			pill_max := im.Vec2{pill_min.x + tag_sz.x + 8.0, row2_y + line_h + 1.0}
			im.DrawList_AddRectFilled(
				dl,
				pill_min,
				pill_max,
				im.GetColorU32ImVec4(thm.with_alpha(icon_color, p.is_light ? 0.14 : 0.18)),
				3.5,
			)
			im.DrawList_AddText(
				dl,
				{pill_min.x + 4.0, row2_y + 0.5},
				im.GetColorU32ImVec4(icon_color),
				tag_cstr,
			)

			if !item.is_dir && card_w >= 88.0 * ui_s {
				sz_str := format_file_size(item.size_bytes)
				sz_cstr := strings.clone_to_cstring(sz_str, context.temp_allocator)
				sz_w := im.CalcTextSize(sz_cstr).x
				sz_x := card_rect_max.x - sz_w - 6.0
				if sz_x > pill_max.x + 4.0 {
					im.DrawList_AddText(dl, {sz_x, row2_y + 0.5}, im.GetColorU32ImVec4(p.text_muted), sz_cstr)
				}
			}
		}

		im.PopClipRect()

		// 6. Clean Hairline Outer Border (crisp accent ring when selected)
		border_col := im.GetColorU32ImVec4(p.border_subtle)
		border_thick: f32 = 1.0
		if is_sel {
			border_col = im.GetColorU32ImVec4(p.accent)
			border_thick = 1.8
		} else if is_hovered {
			border_col = im.GetColorU32ImVec4(p.border_strong)
			border_thick = 1.2
		}
		im.DrawList_AddRect(dl, cursor_pos, card_rect_max, border_col, 6.0, border_thick)

		// Tooltip on Hover
		if is_hovered {
			size_str := format_file_size(item.size_bytes)
			widgets.tooltip_unchecked(fmt.ctprintf("%s\nType: %s\nSize: %s\nPath: %s\nDouble-Click: Open\nRight-Click: Options", item.name, item.type_name, size_str, item.path))
		}

		im.PopID()
	}

	// Rubber-Band (Box / Marquee) Multi-Selection in Empty Grid Space
	if !any_card_hovered && !any_card_active && im.IsWindowHovered() && im.IsMouseClicked(.Left) {
		_marquee_active   = true
		_marquee_start    = io.MousePos
		_marquee_additive = io.KeyCtrl || io.KeyShift
		if !_marquee_additive {
			_clear_selection()
		}
	}
	if _marquee_active {
		if im.IsMouseDown(.Left) {
			if marquee_dragging {
				if !_marquee_additive {
					_clear_selection()
				}
				for hit, hi in marquee_hits {
					if hi == 0 && !_has_selection {
						_set_selection(hit)
					} else if !_is_item_selected(hit.path) {
						_selected_paths_append(hit.path)
						_has_selection = true
						_fe_selection_epoch += 1
					}
				}
				mp := thm.palette()
				im.DrawList_AddRectFilled(dl, m_min, m_max, im.GetColorU32ImVec4(thm.with_alpha(mp.accent, 0.14)), 4.0)
				im.DrawList_AddRect(dl, m_min, m_max, im.GetColorU32ImVec4(thm.with_alpha(mp.accent, 0.85)), 4.0, 1.2)
			}
		} else {
			_marquee_active = false
		}
	}
}

// ─────────────────────────────────────────────────────────────
// RIGHT-SIDE LIVE ASSET PREVIEW & METADATA INSPECTOR PANE
// ─────────────────────────────────────────────────────────────
@(private = "file")
_draw_list_view :: proc(items: []File_Item) {
	list_scale := _current_list_scale()
	st := im.GetStyle()
	im.PushFontFloat(nil, st.FontSizeBase * list_scale)
	im.PushStyleVarImVec2(.CellPadding, {st.CellPadding.x * list_scale, max(2.0, st.CellPadding.y * list_scale)})

	ui_s := max(im.GetFontSize() / 14.0, 0.6)
	flags := im.TableFlags_Borders | im.TableFlags_RowBg | im.TableFlags_Resizable | im.TableFlags_ScrollY
	if im.BeginTable("##FilesListTable", 4, flags) {
		widgets.apply_pending_scroll_zoom_if_hovered()
		im.TableSetupColumn("Name", {.WidthStretch}, 0.45)
		im.TableSetupColumn("Type", {.WidthFixed}, 140.0 * ui_s)
		im.TableSetupColumn("Size", {.WidthFixed}, 90.0 * ui_s)
		im.TableSetupColumn("Path", {.WidthStretch}, 0.35)
		im.TableHeadersRow()

		for item, idx in items {
			im.PushIDInt(i32(idx))
			im.TableNextRow()

			is_sel := _is_item_selected(item.path)

			// Col 0: Icon + Name
			im.TableNextColumn()
			icon_col := item.badge_color
			if item.is_dir {
				folder_key := filepath.base(item.path)
				fcol, has_fcol := editor_visuals.get_folder_color(folder_key)
				if has_fcol do icon_col = fcol
			}

			label := fmt.ctprintf("%s  %s##Row_%d", item.icon_code, item.name, idx)
			im.PushStyleColorImVec4(.Text, icon_col)
			selected := im.Selectable(label, is_sel, {.SpanAllColumns})
			im.PopStyleColor()

			_draw_item_interactions(
				item,
				items,
				icon_col,
				is_sel,
				selected,
				im.IsItemHovered() && im.IsMouseDoubleClicked(.Left),
				fmt.ctprintf("##ListRowCtx_%d", idx),
			)

			// Col 1: Type
			im.TableNextColumn()
			im.TextUnformatted(fmt.ctprintf("%s", item.type_name))

			// Col 2: Size
			im.TableNextColumn()
			if item.is_dir {
				im.TextDisabled("-")
			} else {
				im.TextUnformatted(fmt.ctprintf("%s", format_file_size(item.size_bytes)))
			}

			// Col 3: Path
			im.TableNextColumn()
			im.TextDisabledUnformatted(fmt.ctprintf("%s", item.path))

			im.PopID()
		}
		im.EndTable()
	}

	im.PopStyleVar()
	im.PopFont()
}

// ─────────────────────────────────────────────────────────────
// ITEM CONTEXT MENU
// ─────────────────────────────────────────────────────────────

@(private = "file")
_draw_item_context_menu :: proc(item: File_Item) {
	widgets.popup_header(strings.clone_to_cstring(item.icon_code, context.temp_allocator), item.name, {0.3, 0.75, 1.0, 1.0})

	if item.is_dir {
		if im.MenuItem(fmt.ctprintf("%s  Open Folder", icons.ICON_MD_FOLDER_OPEN)) {
			_navigate_to(item.path)
		}
	} else {
		if im.MenuItem(fmt.ctprintf("%s  Open / Launch", icons.ICON_MD_PLAY_ARROW)) {
			_open_file_item(item.path)
		}
		item_ext_lo := strings.to_lower(filepath.ext(item.path), context.temp_allocator)
		if item_ext_lo == ".bodin" {
			if im.MenuItem(fmt.ctprintf("%s  Open Source in Odin Micro-Studio", icons.ICON_MD_CODE)) {
				cs.open_file_in_studio(item.path)
				wnd.open("odin_micro_studio")
			}
			if im.MenuItem(fmt.ctprintf("%s  Export as Pure Odin Script (.odin)", icons.ICON_MD_DESCRIPTION)) {
				if out_odin, exp_ok := vs.export_bodin_to_standalone_odin(item.path); exp_ok {
					_needs_refresh = true
					engine.asset_db_request_refresh()
					cs.open_file_in_studio(out_odin)
					wnd.open("odin_micro_studio")
				}
			}
		}
	}

	if im.MenuItem(fmt.ctprintf("%s  Show in %s", icons.ICON_MD_FOLDER_OPEN, get_os_explorer_name())) {
		reveal_in_os(item.path)
	}

	if !item.is_dir {
		parent_folder := filepath.dir(item.path)
		clean_parent, _ := filepath.clean(parent_folder, context.temp_allocator)
		norm_parent, _ := strings.replace_all(clean_parent, "\\", "/", context.temp_allocator)
		if norm_parent != _get_current_dir() {
			if im.MenuItem(fmt.ctprintf("%s  Go to Containing Folder", icons.ICON_MD_FOLDER)) {
				_navigate_to(norm_parent)
				_set_selection(item)
			}
		}
	}

	// If folder, allow setting Unreal Engine color and Pin/Unpin
	if item.is_dir {
		im.Separator()
		if im.BeginMenu(fmt.ctprintf("%s  Set Color", icons.ICON_MD_PALETTE)) {
			_draw_color_palette_menu(item.path)
			im.EndMenu()
		}

		is_pinned := is_bookmark(item.path)
		if is_pinned {
			if im.MenuItem(fmt.ctprintf("%s  Unpin from Quick Access", icons.ICON_MD_CLOSE)) {
				remove_bookmark(item.path)
			}
		} else {
			if im.MenuItem(fmt.ctprintf("%s  Pin to Quick Access", icons.ICON_MD_ADD)) {
				add_bookmark(item.name, item.path)
			}
		}
	}

	im.Separator()
	is_protected := fe_is_protected_project_path(item.path)
	if im.MenuItem(fmt.ctprintf("%s  Copy (Ctrl+C)", icons.ICON_MD_CONTENT_COPY)) {
		_copy_or_cut_selected_to_clipboard(false)
	}
	if im.MenuItem(fmt.ctprintf("%s  Cut (Ctrl+X)", icons.ICON_MD_CONTENT_CUT), "", false, !is_protected) {
		_copy_or_cut_selected_to_clipboard(true)
	}
	if im.MenuItem(fmt.ctprintf("%s  Paste (Ctrl+V)", icons.ICON_MD_CONTENT_PASTE), "", false, _has_file_clipboard()) {
		_paste_from_clipboard()
	}
	if im.MenuItem(fmt.ctprintf("%s  Duplicate (Ctrl+D)", icons.ICON_MD_CONTENT_COPY), "", false, !is_protected) {
		_copy_or_cut_selected_to_clipboard(false)
		_paste_from_clipboard()
	}

	im.Separator()
	abs_p, _ := filepath.abs(item.path, context.temp_allocator)
	widgets.menu_copy_item("Copy Absolute Path", abs_p, "fe_copy_abs")
	widgets.menu_copy_item("Copy Relative Path", item.path, "fe_copy_rel")

	im.Separator()
	if im.MenuItem(fmt.ctprintf("%s  Rename... (F2)", icons.ICON_MD_EDIT), "", false, !is_protected) {
		_open_rename_modal_for_selected()
	}

	del_label := fmt.ctprintf("%s  Unlink Junction... (Del)", icons.ICON_MD_LINK_OFF) if item.is_link else fmt.ctprintf("%s  Delete... (Del)", icons.ICON_MD_DELETE)
	if im.MenuItem(del_label, "", false, !is_protected) {
		_open_delete_modal_for_selected()
	}
}

// ─────────────────────────────────────────────────────────────
// MAIN WINDOW ENTRY POINT
// ─────────────────────────────────────────────────────────────
@(private = "file")
_draw_new_script_package_preview :: proc(dir: string) {
	p := thm.palette()
	pkg_name, from_sib := engine.expected_odin_package_for_dir(dir, "", context.temp_allocator)
	folder_base := filepath.base(dir)
	if folder_base == "" || folder_base == "." do folder_base = "assets"
	im.TextDisabled("%s", fmt.ctprintf("Folder: %s", folder_base))
	im.SameLine(0, 12)
	im.TextColored(p.accent, "%s", fmt.ctprintf("package %s", pkg_name))
	if from_sib {
		im.SameLine(0, 6)
		im.TextDisabled("(required package for folder)")
	} else {
		im.SameLine(0, 6)
		im.TextDisabled("(from folder name)")
	}
}
