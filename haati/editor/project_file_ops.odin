package editor

// Project-view file operations. The Assets/... menu (appearing in BOTH the
// top Assets menu and the project view's right-click menu) carries Unity's
// top section: Create | Reveal in File Manager, Open, Delete, Rename, Copy Path |
// Open Scene Additive. Cut/Copy/Paste/Duplicate are shortcut-only, like
// Finder: cmd+C/X/V/D and cmd+Backspace in _project_handle_list_keys.
//
// Guid rules (the part that keeps references alive):
// - Cut/Paste MOVES the .meta with the asset — same asset, new path, guid
//   preserved, references survive (mirrors rename).
// - Copy/Paste and Duplicate never copy .meta — the copy is a NEW asset and
//   mints a fresh guid on refresh.
// - Delete asks for confirmation, then trashes the .meta with the asset
//   (recoverable together).
//
// Deletes go to the OS Trash (project_os_darwin.odin), never permanent.
// File operations are NOT undoable (see docs/Undo.md non-goals).

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:slice"
import strings "core:strings"
import "core:encoding/uuid"
import im "haati:external/odin-imgui"
import engine "../engine"
import "haati:engine_editor/asset_pipeline"
import "haati:editor/icons"
import "haati:editor/widgets"
import file_exp "haati:editor/file_explorer"
import clip "clipboard"

// --- File clipboard -----------------------------------------------------------

project_file_ops_shutdown :: proc() {
	clip.shutdown()
	_project_delete_pending_clear()
}

@(private = "file")
_file_clip_set :: proc(cut: bool) {
	paths := make([dynamic]string, context.temp_allocator)
	for p in sel_proj_items() {
		// Roots (Assets, Packages, package roots) are structural, not files.
		if project_path_is_protected(p) do continue
		append(&paths, p)
	}
	clip.copy_files(paths[:], cut)
}

// --- Op helpers ---------------------------------------------------------------

// dir/name, or dir/"name N" when taken (extension preserved for files only; dotted folders keep their name intact).
// Returns ("", false) instead of silently overwriting `dst` if all 999 slots are occupied.
@(private = "package")
_project_unique_dest :: proc(dir, name: string, is_dir := false) -> (string, bool) {
	_pair_free :: proc(cand: string, is_folder: bool) -> bool {
		if os.exists(cand) do return false
		if is_folder do return true
		low := strings.to_lower(cand, context.temp_allocator)
		if strings.has_suffix(low, ".bodin") {
			sib := engine.vg_bodin_sibling_odin_path(cand, context.temp_allocator)
			if sib != "" && os.exists(sib) do return false
		} else if strings.has_suffix(low, ".odin") {
			sib := engine.vg_odin_sibling_bodin_path(cand, context.temp_allocator)
			if sib != "" && os.exists(sib) do return false
		}
		return true
	}
	dst, _ := filepath.join({dir, name}, context.temp_allocator)
	folder := is_dir || os.is_dir(dst)
	if _pair_free(dst, folder) do return dst, true
	stem := folder ? name : filepath.stem(name)
	ext  := folder ? ""   : filepath.ext(name)
	for i in 1 ..< 1000 {
		cand, _ := filepath.join({dir, fmt.tprintf("%s %d%s", stem, i, ext)}, context.temp_allocator)
		if _pair_free(cand, folder) do return cand, true
	}
	return "", false
}

// Move with `.meta`, Chimera `.bodin`/`.odin` pairing, scene path remap, and rollback on failure.
@(private = "file")
_project_move :: proc(src, dst: string) -> bool {
	if project_path_is_protected(src) {
		fmt.printf("[Editor] Move blocked on protected path: %s -> %s\n", src, dst)
		return false
	}
	moved, ok := file_exp.move_entry_to_path(src, dst)
	if !ok {
		fmt.printf("[Editor] Move %s -> %s failed\n", src, dst)
		return false
	}
	delete(moved)
	return true
}

@(private = "file")
_project_select_paths :: proc(paths: []string) {
	if len(paths) == 0 do return
	_project_set_selected(paths[0])
	for p in paths[1:] {
		sel_proj_add(p)
	}
	_project_set_active(paths[len(paths) - 1])
}

// --- Operations (menu items + shortcuts call these) ----------------------------

project_ops_new_folder :: proc() {
	dir := projectViewData.currentPath
	if dir == "" do return
	if file_exp.fe_canonical_path(dir) == file_exp.fe_canonical_path(project_packages_path()) || !engine.path_is_writable_in_active_project(dir) {
		fmt.println("[Editor] New Folder: read-only, symlink, out-of-project, or packages directory")
		return
	}
	dst, dst_ok := _project_unique_dest(dir, "New Folder", is_dir = true)
	if !dst_ok || !engine.path_is_writable_in_active_project(dst) || os.make_directory(dst) != nil {
		fmt.printf("[Editor] New Folder: failed to create in %s\n", dir)
		return
	}
	asset_pipeline.asset_db_refresh_async()
	project_dir_cache_invalidate()
	_project_set_selected(dst)
	_project_begin_rename(dst, false)
}

project_ops_show_in_finder :: proc() {
	target := projectViewData.selectedFile
	if target == "" do target = projectViewData.currentPath
	if target == "" do return
	engine.os_reveal_in_os(target)
}

project_ops_cut :: proc() {
	if sel_proj_count() == 0 {
		fmt.println("[Editor] Cut: select files first")
		return
	}
	_file_clip_set(cut = true)
}

project_ops_copy :: proc() {
	if sel_proj_count() == 0 {
		fmt.println("[Editor] Copy: select files first")
		return
	}
	_file_clip_set(cut = false)
}

// Whether a paste would do anything: a Cut or Copy left files to paste.
project_ops_can_paste :: proc() -> bool {
	return len(clip.files()) > 0
}

project_ops_paste :: proc() {
	if len(clip.files()) == 0 {
		fmt.println("[Editor] Paste: clipboard is empty (Cut or Copy files first)")
		return
	}
	dst_dir := projectViewData.currentPath
	if dst_dir == "" do return
	if file_exp.fe_canonical_path(dst_dir) == file_exp.fe_canonical_path(project_packages_path()) || !engine.path_is_writable_in_active_project(dst_dir) {
		fmt.println("[Editor] Paste: cannot paste into read-only engine, symlink, out-of-project, or Packages root")
		return
	}

	pasted := make([dynamic]string, context.temp_allocator)
	cut := clip.files_cut()
	canon_dst := file_exp.fe_canonical_path(dst_dir, context.temp_allocator)
	for src in clip.files() {
		if !os.exists(src) do continue
		if cut {
			// Moving a folder into itself/its subtree would orphan it (canonical abs + case-folded on Windows).
			canon_src := file_exp.fe_canonical_path(src, context.temp_allocator)
			same_or_inside := canon_dst == canon_src || (len(canon_dst) > len(canon_src) && canon_dst[len(canon_src)] == '/' && strings.has_prefix(canon_dst, canon_src))
			if same_or_inside {
				fmt.printf("[Editor] Paste: can't move %s into itself\n", src)
				continue
			}
			canon_parent := file_exp.fe_canonical_path(filepath.dir(src), context.temp_allocator)
			if canon_parent == canon_dst do continue // no-op move
			dst, dst_ok := _project_unique_dest(dst_dir, filepath.base(src), is_dir = os.is_dir(src))
			if !dst_ok {
				fmt.printf("[Editor] Paste: could not find unique destination for %s\n", src)
				continue
			}
			if _project_move(src, dst) do append(&pasted, dst)
		} else {
			if engine.os_is_symlink_or_junction(src) do continue
			dst, dst_ok := _project_unique_dest(dst_dir, filepath.base(src), is_dir = os.is_dir(src))
			if !dst_ok {
				fmt.printf("[Editor] Paste: could not find unique writable destination for %s\n", src)
				continue
			}
			if copied, cok := file_exp.copy_entry_to_path(src, dst); cok {
				delete(copied)
				append(&pasted, dst)
			}
		}
	}
	// A cut clipboard is one-shot (Finder/Explorer semantics).
	if cut do clip.clear_files()
	asset_pipeline.asset_db_refresh_async()
	project_dir_cache_invalidate()
	_project_select_paths(pasted[:])
}

project_ops_duplicate :: proc() {
	srcs := slice.clone(sel_proj_items(), context.temp_allocator)
	if len(srcs) == 0 {
		fmt.println("[Editor] Duplicate: select files first")
		return
	}
	dups := make([dynamic]string, context.temp_allocator)
	for src in srcs {
		if !os.exists(src) do continue
		if project_path_is_protected(src) || engine.os_is_symlink_or_junction(src) do continue
		parent_dir := filepath.dir(src)
		dst, dst_ok := _project_unique_dest(parent_dir, filepath.base(src), is_dir = os.is_dir(src))
		if !dst_ok do continue
		if copied, cok := file_exp.copy_entry_to_path(src, dst); cok {
			delete(copied)
			append(&dups, dst)
		}
	}
	asset_pipeline.asset_db_refresh_async()
	project_dir_cache_invalidate()
	file_exp.fe_mark_dirty()
	_project_select_paths(dups[:])
}

// Every asset delete (Edit/Delete, Assets/Delete, the Delete key) asks first:
// the files go to the OS Trash and undo does not bring them back. The dialog
// lists what it deletes, _project_delete_confirmed does the work.
project_ops_delete :: proc() {
	srcs := sel_proj_items()
	if len(srcs) == 0 {
		fmt.println("[Editor] Delete: select files first")
		return
	}
	_project_delete_pending_clear()
	prev := context.allocator
	context.allocator = runtime.default_allocator()
	defer context.allocator = prev
	for src in srcs {
		if project_path_is_protected(src) {
			fmt.printf("[Editor] Delete: %s is a package root — remove the package folder on disk to uninstall\n", src)
			continue
		}
		append(&_delete_pending, strings.clone(src, runtime.default_allocator()))
	}
	if len(_delete_pending) == 0 do return

	DELETE_LIST_MAX :: 10
	b := strings.builder_make(context.temp_allocator)
	for p, i in _delete_pending {
		if i == DELETE_LIST_MAX {
			fmt.sbprintf(&b, "... and %d more\n", len(_delete_pending) - DELETE_LIST_MAX)
			break
		}
		fmt.sbprintf(&b, "%s\n", p)
	}
	strings.write_string(&b, "\nThe files move to the Trash. Undo does not restore them.")
	title := "Delete selected asset?" if len(_delete_pending) == 1 else fmt.tprintf("Delete %d selected assets?", len(_delete_pending))
	widgets.dialog_open({
		title       = title,
		description = strings.to_string(b),
		icon        = icons.ICON_MD_WARNING,
		buttons     = {
			{label = "Delete", action = _project_delete_confirmed, is_default = true},
			{label = "Cancel", action = _project_delete_pending_clear, is_cancel = true},
		},
	})
}

// Paths the open delete confirmation asks about (default allocator: the list
// lives across frames).
@(private = "file")
_delete_pending: [dynamic]string

@(private = "file")
_project_delete_pending_clear :: proc() {
	for p in _delete_pending do delete(p, runtime.default_allocator())
	delete(_delete_pending)
	_delete_pending = nil
}

// The paths an open delete confirmation would trash (tests).
project_ops_delete_pending :: proc() -> []string {
	return _delete_pending[:]
}

@(private = "file")
_project_delete_confirmed :: proc() {
	defer _project_delete_pending_clear()
	for src in _delete_pending {
		if !os.exists(src) && !engine.os_is_symlink_or_junction(src) do continue // a trashed parent folder took it along
		if project_path_is_protected(src) {
			fmt.printf("[Editor] Delete blocked on protected/out-of-project path: %s\n", src)
			continue
		}
		if !file_exp.delete_entry(src) {
			fmt.printf("[Editor] Delete: failed to trash %s\n", src)
		}
	}
	sel_proj_clear()
	_project_set_active("")
	asset_pipeline.asset_db_refresh_async()
	project_dir_cache_invalidate()
	file_exp.fe_mark_dirty()
}

// --- Menu registration ----------------------------------------------------------
// Assets/... items appear in the top menu AND the project right-click menu.

@(menu_item = {path = "Assets/Create/Folder", order = -20, shortcut = ""})
project_menu_new_folder :: proc() {
	project_ops_new_folder()
}

@(menu_separator = {path = "Assets/Create", order = -15})
project_menu_folder_separator :: proc() {}

@(menu_separator = {path = "Assets", order = -90})
project_menu_ops_separator :: proc() {}

@(private)
_project_has_selection :: proc() -> bool {
	return projectViewData.selectedFile != ""
}

@(private)
_project_selection_renameable :: proc() -> bool {
	sel := projectViewData.selectedFile
	return sel != "" && !project_path_is_protected(sel)
}

@(private)
_project_selection_is_scene :: proc() -> bool {
	return strings.has_suffix(strings.to_lower(projectViewData.selectedFile, context.temp_allocator), ".scene")
}

@(menu_item = {path = "Assets/Reveal in File Manager", order = -69, shortcut = ""})
project_menu_show_in_finder :: proc() {
	project_ops_show_in_finder()
}

@(menu_item = {path = "Assets/Open", order = -68, enabled = _project_has_selection})
project_menu_open :: proc() {
	sel := projectViewData.selectedFile
	if sel == "" do return
	engine.os_open_in_os(sel)
}

@(menu_item = {path = "Assets/Delete", order = -67, enabled = _project_has_selection})
project_menu_delete :: proc() {
	project_ops_delete()
}

@(menu_item = {path = "Assets/Rename", order = -66, enabled = _project_selection_renameable})
project_menu_rename :: proc() {
	_project_begin_rename_selected()
}

@(menu_item = {path = "Assets/Copy Path", order = -65, enabled = _project_has_selection})
project_menu_copy_path :: proc() {
	sel := projectViewData.selectedFile
	if sel == "" do return
	im.SetClipboardText(strings.clone_to_cstring(sel, context.temp_allocator))
}

@(private)
_project_selection_has_guid :: proc() -> bool {
	sel := projectViewData.selectedFile
	if sel == "" do return false
	_, ok := engine.asset_db_get_guid(sel)
	return ok
}

@(menu_item = {path = "Assets/Copy GUID", order = -64, enabled = _project_selection_has_guid})
project_menu_copy_uuid :: proc() {
	guid, ok := engine.asset_db_get_guid(projectViewData.selectedFile)
	if !ok do return
	im.SetClipboardText(strings.clone_to_cstring(uuid.to_string(guid, context.temp_allocator), context.temp_allocator))
}

@(menu_separator = {path = "Assets", order = -60})
@(menu_item = {path = "Assets/Open Scene Additive", order = -55, enabled = _project_selection_is_scene})
project_menu_open_scene_additive :: proc() {
	if !_project_selection_is_scene() do return
	engine.scene_load_additive_path(projectViewData.selectedFile)
}
