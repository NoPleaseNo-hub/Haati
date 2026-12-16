package file_explorer

import "base:runtime"
import "core:encoding/uuid"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:sync"
import im "haati:external/odin-imgui"
import gfx "haati:engine/gfx"
import clip "haati:editor/clipboard"
import engine "haati:engine"
import mat_studio "haati:editor/material_studio"
import widgets "haati:editor/widgets"

// ─────────────────────────────────────────────────────────────
// STATE & STATIC BUFFERS (100% HEAP-CORRUPTION PROOF)
// ─────────────────────────────────────────────────────────────

@(private = "file") _initialized:             bool = false

// Fixed-buffer Path tracking & Two-Root State (Zero dynamic heap allocations)
@(private = "file") _current_dir_buf:         [512]u8
@(private = "file") _current_dir_len:         int = 0
@(private = "package") _active_root:          Explorer_Root_Kind = .Project
@(private = "file") _project_dir_buf:         [512]u8
@(private = "file") _project_dir_len:         int = 0
@(private = "file") _engine_dir_buf:          [512]u8
@(private = "file") _engine_dir_len:          int = 0

@(private = "package")
_get_active_root_dir :: proc(alloc := context.temp_allocator) -> string {
	if _active_root == .Project {
		if pr, ok := fe_project_root_dir(alloc); ok do return pr
	}
	if er, ok := fe_engine_root_dir(alloc); ok do return er
	return strings.clone(get_workspace_root(), alloc)
}

@(private = "package")
_get_active_root_label :: proc(alloc := context.temp_allocator) -> string {
	if _active_root == .Project && engine.has_active_project() {
		name := engine.active_project_name()
		if name != "" do return fmt.aprintf("PROJECT: %s", name, allocator = alloc)
		return strings.clone("PROJECT", alloc)
	}
	return strings.clone("ENGINE", alloc)
}

@(private = "package")
_is_at_active_root :: proc() -> bool {
	curr := _get_current_dir()
	root := _get_active_root_dir(context.temp_allocator)
	return fe_lexical_canon_path(curr, context.temp_allocator) == fe_lexical_canon_path(root, context.temp_allocator)
}

@(private = "package")
_remember_dir_for_root :: proc(root: Explorer_Root_Kind, norm_dir: string) {
	if root == .Project {
		_project_dir_len = copy(_project_dir_buf[:], norm_dir)
	} else {
		_engine_dir_len = copy(_engine_dir_buf[:], norm_dir)
	}
}

@(private = "package")
_switch_root :: proc(target: Explorer_Root_Kind) {
	if target == .Project && !engine.has_active_project() do return
	if target == _active_root do return
	_remember_dir_for_root(_active_root, _get_current_dir())
	_active_root = target

	dest := ""
	if target == .Project && _project_dir_len > 0 {
		cand := string(_project_dir_buf[:_project_dir_len])
		if pr, ok := fe_project_root_dir(context.temp_allocator); ok && os.is_dir(cand) && fe_path_is_within_root(cand, pr) {
			dest = cand
		}
	} else if target == .Engine && _engine_dir_len > 0 {
		cand := string(_engine_dir_buf[:_engine_dir_len])
		if er, ok := fe_engine_root_dir(context.temp_allocator); ok && os.is_dir(cand) && fe_path_is_within_root(cand, er) {
			dest = cand
		}
	}
	if dest == "" {
		dest = _get_active_root_dir(context.temp_allocator)
	}
	_navigate_to(dest, push_history = true, scroll_tree = true, reveal_tree = true)
}

_get_current_dir :: proc() -> string {
	if _current_dir_len == 0 do return _get_active_root_dir(context.temp_allocator)
	return string(_current_dir_buf[:_current_dir_len])
}

@(private = "package") _tree_reveal_frames:      int = 0
@(private = "package") _tree_scroll_frames:      int = 0

_trigger_tree_reveal :: proc(scroll: bool = true) {
	_tree_reveal_frames = 2
	if scroll {
		_tree_scroll_frames = 2
	} else {
		_tree_scroll_frames = 0
	}
}

FE_STATE_FILE :: "UserSettings/file_explorer_state.txt"

fe_save_last_dir_to :: proc(state_path: string, dir: string) -> bool {
	if len(state_path) == 0 || len(dir) == 0 do return false
	parent := filepath.dir(state_path)
	if len(parent) > 0 && parent != "." && !os.exists(parent) {
		_ = os.make_directory(parent)
	}
	clean, _ := filepath.clean(dir, context.temp_allocator)
	norm, _ := strings.replace_all(clean, "\\", "/", context.temp_allocator)
	return engine.os_write_file_atomic(state_path, transmute([]u8)norm)
}

fe_load_last_dir_from :: proc(state_path: string, fallback: string, alloc := context.temp_allocator) -> string {
	if len(state_path) == 0 || !os.exists(state_path) {
		return strings.clone(fallback, alloc)
	}
	raw, rerr := os.read_entire_file(state_path, context.temp_allocator)
	if rerr != nil || len(raw) == 0 {
		return strings.clone(fallback, alloc)
	}
	trimmed := strings.trim_space(string(raw))
	if len(trimmed) == 0 {
		return strings.clone(fallback, alloc)
	}
	clean, _ := filepath.clean(trimmed, context.temp_allocator)
	norm, _ := strings.replace_all(clean, "\\", "/", context.temp_allocator)
	if os.exists(norm) && os.is_dir(norm) {
		return strings.clone(norm, alloc)
	}
	return strings.clone(fallback, alloc)
}

@(private = "file") _last_saved_dir_buf:      [512]u8
@(private = "file") _last_saved_dir_len:      int = 0

_set_current_dir :: proc(new_dir: string, trigger_reveal: bool = true) {
	clean, _ := filepath.clean(new_dir, context.temp_allocator)
	norm, _ := strings.replace_all(clean, "\\", "/", context.temp_allocator)
	_current_dir_len = copy(_current_dir_buf[:], norm)
	if _initialized && norm != string(_last_saved_dir_buf[:_last_saved_dir_len]) {
		_last_saved_dir_len = copy(_last_saved_dir_buf[:], norm)
		_ = fe_save_last_dir_to(FE_STATE_FILE, norm)
	}
	if trigger_reveal {
		_trigger_tree_reveal(scroll = true)
	}
}

// History stack (Zero dynamic heap allocations)
History_Entry :: struct {
	buf: [512]u8,
	len: int,
}
@(private = "file") _history:                 [64]History_Entry
@(private = "package") _history_count:           int = 0
@(private = "package") _history_idx:             int = -1

// Directory items and dedicated growable arena (zero fixed-BSS OOM cap)
@(private = "package") _items_arena:             mem.Dynamic_Arena
@(private = "package") _arena_init_done:         bool = false
@(private = "package") _items:                   [dynamic]File_Item
_needs_refresh:                               bool = true

// Optional GPU thumbnail lookup installed by top-level `editor` (`thumbnails.odin`).
fe_thumbnail_get: proc(path: string) -> (id: rawptr, ok: bool)

fe_mark_dirty :: proc() {
	_clear_preview_cache()
	_clear_tree_subdirs_cache()
	_needs_refresh = true
}

fe_begin_rename_selected :: proc() {
	_open_rename_modal_for_selected()
}

Tree_Subdir :: struct {
	name:      string,
	norm_path: string,
}
@(private = "file") _tree_subdirs_cache: map[string][dynamic]Tree_Subdir

@(private = "file")
_Tree_Subdir_Result :: struct {
	dir:  string,
	gen:  u64,
	list: [dynamic]Tree_Subdir,
}

@(private = "file")
_Tree_Subdir_Job :: struct {
	dir: string,
	gen: u64,
}

@(private = "file") _tree_subdir_mu: sync.Mutex
@(private = "file") _tree_subdir_done: [dynamic]_Tree_Subdir_Result
@(private = "file") _tree_subdir_inflight: i32
@(private = "file") _tree_subdir_gen: u64 = 1

@(private = "file")
_tree_subdir_worker :: proc(data: rawptr) {
	job := cast(^_Tree_Subdir_Job)data
	if job == nil do return
	def := runtime.default_allocator()
	defer {
		delete(job.dir, def)
		free(job, def)
		sync.atomic_sub(&_tree_subdir_inflight, 1)
		free_all(context.temp_allocator)
	}
	list := make([dynamic]Tree_Subdir, 0, 8, def)
	handle, err := os.open(job.dir)
	if err == nil {
		defer os.close(handle)
		sub_entries, read_err := os.read_dir(handle, -1, context.temp_allocator)
		if read_err == nil {
			defer os.file_info_slice_delete(sub_entries, context.temp_allocator)
			for entry in sub_entries {
				sub_path, _ := filepath.join({job.dir, entry.name}, context.temp_allocator)
				is_dir := engine.os_entry_is_dir(entry.type, sub_path)
				if is_dir && !strings.has_prefix(entry.name, ".") && entry.name != "builds" && entry.name != "bin" && entry.name != ".gemini" {
					sub_clean, _ := filepath.clean(sub_path, context.temp_allocator)
					sub_norm, _ := strings.replace_all(sub_clean, "\\", "/", context.temp_allocator)
					if _, ok := fe_detect_root_for_path(sub_norm); !ok do continue
					append(&list, Tree_Subdir{
						name      = strings.clone(entry.name, def),
						norm_path = strings.clone(sub_norm, def),
					})
				}
			}
		}
	}
	sync.mutex_lock(&_tree_subdir_mu)
	defer sync.mutex_unlock(&_tree_subdir_mu)
	prev_a := context.allocator
	context.allocator = def
	defer context.allocator = prev_a
	append(&_tree_subdir_done, _Tree_Subdir_Result{
		dir  = strings.clone(job.dir, def),
		gen  = job.gen,
		list = list,
	})
}

@(private = "package")
_drain_tree_subdir_results :: proc() {
	sync.mutex_lock(&_tree_subdir_mu)
	defer sync.mutex_unlock(&_tree_subdir_mu)
	if len(_tree_subdir_done) == 0 do return
	def := runtime.default_allocator()
	cur_gen := _tree_subdir_gen
	for res in _tree_subdir_done {
		if res.gen == cur_gen {
			if res.dir in _tree_subdirs_cache {
				old_k, old_l := delete_key(&_tree_subdirs_cache, res.dir)
				for item in old_l {
					delete(item.name, def)
					delete(item.norm_path, def)
				}
				delete(old_l)
				delete(old_k, def)
			}
			_tree_subdirs_cache[res.dir] = res.list
		} else {
			for item in res.list {
				delete(item.name, def)
				delete(item.norm_path, def)
			}
			delete(res.list)
			delete(res.dir, def)
		}
	}
	clear(&_tree_subdir_done)
}

// Drains completed background subdir, preview-probe, and scope-index jobs even when
// the File Explorer window is closed or tabbed behind another panel so idle mode settles cleanly.
tick_background :: proc() {
	_drain_tree_subdir_results()
	_drain_preview_probe_results()
	_drain_async_scope_index()
}

fe_has_pending_async_work :: proc() -> bool {
	if _preview_probes_have_work() do return true
	if fe_scope_index_is_building() || _scope_idx_has_ready_result() do return true
	if sync.atomic_load(&_tree_subdir_inflight) > 0 do return true
	sync.mutex_lock(&_tree_subdir_mu)
	n := len(_tree_subdir_done)
	sync.mutex_unlock(&_tree_subdir_mu)
	return n > 0
}

@(private = "package")
_clear_tree_subdirs_cache :: proc() {
	prev_alloc := context.allocator
	context.allocator = runtime.default_allocator()
	defer context.allocator = prev_alloc
	_tree_subdir_gen += 1
	for k, list in _tree_subdirs_cache {
		for item in list {
			delete(item.name)
			delete(item.norm_path)
		}
		delete(list)
		delete(k)
	}
	clear(&_tree_subdirs_cache)
	sync.mutex_lock(&_tree_subdir_mu)
	for res in _tree_subdir_done {
		for item in res.list {
			delete(item.name)
			delete(item.norm_path)
		}
		delete(res.list)
		delete(res.dir)
	}
	clear(&_tree_subdir_done)
	sync.mutex_unlock(&_tree_subdir_mu)
}

@(private = "package")
_get_tree_subdirs :: proc(norm_dir: string) -> []Tree_Subdir {
	if cached, found := _tree_subdirs_cache[norm_dir]; found {
		return cached[:]
	}
	// Insert an empty placeholder immediately and scan subdirectories asynchronously so
	// expanding folders in the tree never stalls the main UI thread on `os.read_dir`.
	def := runtime.default_allocator()
	if _tree_subdirs_cache == nil {
		_tree_subdirs_cache = make(map[string][dynamic]Tree_Subdir, 32, def)
	}
	_tree_subdirs_cache[strings.clone(norm_dir, def)] = nil
	job := new(_Tree_Subdir_Job, def)
	job.dir = strings.clone(norm_dir, def)
	job.gen = _tree_subdir_gen
	sync.atomic_add(&_tree_subdir_inflight, 1)
	engine.job_dispatch(_tree_subdir_worker, job)
	return nil
}

// Selection Tracking (Multi-Selection & Active Item)
@(private = "file") _selected_path_buf:       [512]u8
@(private = "file") _selected_path_len:       int = 0
@(private = "file") _selected_name_buf:       [256]u8
@(private = "file") _selected_name_len:       int = 0
@(private = "file") _selected_type_buf:       [64]u8
@(private = "file") _selected_type_len:       int = 0
@(private = "package") _has_selection:           bool = false
@(private = "package") _selected_paths:          [dynamic]string
@(private = "package") _fe_selection_epoch:      u64 = 0

fe_selection_epoch :: proc() -> u64 {
	return _fe_selection_epoch
}

_get_selected_path :: proc() -> string {
	if !_has_selection do return ""
	return string(_selected_path_buf[:_selected_path_len])
}

_get_selected_name :: proc() -> string {
	if !_has_selection do return ""
	return string(_selected_name_buf[:_selected_name_len])
}

_get_selected_type :: proc() -> string {
	if !_has_selection do return ""
	return string(_selected_type_buf[:_selected_type_len])
}

_is_item_selected :: proc(path: string) -> bool {
	if !_has_selection do return false
	for p in _selected_paths {
		if p == path do return true
	}
	return false
}

@(private = "file")
_fe_strip_dir_prefix :: proc(norm_path, raw_dir: string) -> (string, bool) {
	if norm_path == "" || raw_dir == "" do return "", false
	clean_d, _ := filepath.clean(raw_dir, context.temp_allocator)
	norm_d, _  := strings.replace_all(clean_d, "\\", "/", context.temp_allocator)
	for len(norm_d) > 1 && strings.has_suffix(norm_d, "/") {
		when ODIN_OS == .Windows {
			if len(norm_d) == 3 && norm_d[1] == ':' do break
		}
		norm_d = norm_d[:len(norm_d) - 1]
	}
	if len(norm_path) < len(norm_d) do return "", false
	when ODIN_OS == .Windows || ODIN_OS == .Darwin {
		if !strings.equal_fold(norm_path[:len(norm_d)], norm_d) do return "", false
	} else {
		if !strings.has_prefix(norm_path, norm_d) do return "", false
	}
	if len(norm_path) == len(norm_d) do return "", true
	if strings.has_suffix(norm_d, "/") do return norm_path[len(norm_d):], true
	if norm_path[len(norm_d)] == '/' do return norm_path[len(norm_d) + 1:], true
	return "", false
}

@(private)
_to_asset_db_path :: proc(path: string, alloc := context.temp_allocator) -> string {
	clean_p, _ := filepath.clean(path, context.temp_allocator)
	norm_p, _  := strings.replace_all(clean_p, "\\", "/", context.temp_allocator)
	rel_p      := norm_p
	if filepath.is_abs(norm_p) {
		cand_paths := [2]string{norm_p, engine.os_resolve_real_path(norm_p, context.temp_allocator)}
		for cand in cand_paths {
			if cand == "" do continue
			if rest, ok := _fe_strip_dir_prefix(cand, engine.engine_core_components_dir(context.temp_allocator)); ok && rest != "" {
				rel_p = fmt.tprintf("packages/%s", rest)
				break
			}
			if rest, ok := _fe_strip_dir_prefix(cand, engine.engine_plugins_dir(context.temp_allocator)); ok && rest != "" {
				rel_p = fmt.tprintf("packages/%s", rest)
				break
			}
			if rest, ok := _fe_strip_dir_prefix(cand, engine.engine_packages_dir(context.temp_allocator)); ok && rest != "" {
				rel_p = fmt.tprintf("packages/%s", rest)
				break
			}
			if rest, ok := _fe_strip_dir_prefix(cand, engine.engine_haati_dir(context.temp_allocator)); ok && rest != "" {
				rel_p = rest
				break
			}
			if rest, ok := _fe_strip_dir_prefix(cand, engine.engine_root(context.temp_allocator)); ok && rest != "" {
				rel_p = rest
				break
			}
			if rest, ok := _fe_strip_dir_prefix(cand, engine.active_project_root(context.temp_allocator)); ok && rest != "" {
				rel_p = rest
				break
			}
		}
	}
	rel_p = strings.trim_prefix(rel_p, "../")
	rel_p = strings.trim_prefix(rel_p, "./")
	if strings.has_prefix(rel_p, "core_components/") {
		rel_p = fmt.tprintf("packages/%s", strings.trim_prefix(rel_p, "core_components/"))
	} else if strings.has_prefix(rel_p, "plugins/") {
		rel_p = fmt.tprintf("packages/%s", strings.trim_prefix(rel_p, "plugins/"))
	} else if strings.has_prefix(rel_p, "haati/") {
		rel_p = strings.trim_prefix(rel_p, "haati/")
	}
	// Sample packages inside `plugins/<pkg>/samples/<sample_pkg>/...` are mounted at `packages/<sample_pkg>/...`
	if strings.has_prefix(rel_p, "packages/") {
		if samples_idx := strings.index(rel_p, "/samples/"); samples_idx > 0 {
			after_samples := rel_p[samples_idx + len("/samples/"):]
			rel_p = fmt.tprintf("packages/%s", after_samples)
		}
	}
	return strings.clone(rel_p, alloc)
}

@(private = "file") _last_inspector_db_refresh_buf: [512]u8
@(private = "file") _last_inspector_db_refresh_len: int

// Looks up an asset GUID without re-scanning disk every frame; performs at most one
// asset_db refresh per newly inspected path if its GUID is not yet indexed.
@(private)
_lookup_asset_guid_with_once_refresh :: proc(path: string) -> (uuid.Identifier, bool) {
	if guid, ok := _lookup_asset_guid_any_path(path); ok {
		return guid, true
	}
	if path == "" do return {}, false
	prev_path := string(_last_inspector_db_refresh_buf[:_last_inspector_db_refresh_len])
	if path != prev_path {
		_last_inspector_db_refresh_len = copy(_last_inspector_db_refresh_buf[:], path)
		engine.asset_db_request_refresh()
		return _lookup_asset_guid_any_path(path)
	}
	return {}, false
}

@(private)
_lookup_asset_guid_any_path :: proc(path: string) -> (uuid.Identifier, bool) {
	if id, ok := engine.asset_db_lookup_guid_any(path); ok {
		return uuid.Identifier(id), true
	}
	db_p := _to_asset_db_path(path, context.temp_allocator)
	if id, ok := engine.asset_db_lookup_guid_any(db_p); ok {
		return uuid.Identifier(id), true
	}
	return {}, false
}

@(private = "file")
_selected_paths_clear :: proc() {
	prev_alloc := context.allocator
	context.allocator = runtime.default_allocator()
	defer context.allocator = prev_alloc
	for p in _selected_paths do delete(p)
	clear(&_selected_paths)
}

@(private = "package")
_selected_paths_append :: proc(path: string) {
	prev_alloc := context.allocator
	context.allocator = runtime.default_allocator()
	defer context.allocator = prev_alloc
	append(&_selected_paths, strings.clone(path))
}

@(private = "file")
_selected_paths_remove_at :: proc(idx: int) {
	prev_alloc := context.allocator
	context.allocator = runtime.default_allocator()
	defer context.allocator = prev_alloc
	delete(_selected_paths[idx])
	ordered_remove(&_selected_paths, idx)
}

_set_selection :: proc(item: File_Item) {
	_selected_paths_clear()
	_selected_paths_append(item.path)
	_selected_path_len = copy(_selected_path_buf[:], item.path)
	_selected_name_len = copy(_selected_name_buf[:], item.name)
	_selected_type_len = copy(_selected_type_buf[:], item.type_name)
	_has_selection = true
	_fe_selection_epoch += 1

	if !item.is_dir && item.extension == ".mat" {
		mat_studio.connect_material_editor_to_path(item.path)
	}
}

_toggle_selection :: proc(item: File_Item) {
	found_idx := -1
	for p, i in _selected_paths {
		if p == item.path {
			found_idx = i
			break
		}
	}
	if found_idx != -1 {
		_selected_paths_remove_at(found_idx)
		if len(_selected_paths) == 0 {
			_clear_selection()
		} else {
			last := _selected_paths[len(_selected_paths) - 1]
			_selected_path_len = copy(_selected_path_buf[:], last)
			_fe_selection_epoch += 1
		}
	} else {
		_selected_paths_append(item.path)
		_selected_path_len = copy(_selected_path_buf[:], item.path)
		_selected_name_len = copy(_selected_name_buf[:], item.name)
		_selected_type_len = copy(_selected_type_buf[:], item.type_name)
		_has_selection = true
		_fe_selection_epoch += 1
	}
}

_range_selection :: proc(item: File_Item, items: []File_Item) {
	anchor_path := _get_selected_path()
	anchor_idx := -1
	target_idx := -1
	for it, i in items {
		if it.path == anchor_path do anchor_idx = i
		if it.path == item.path do target_idx = i
	}
	if anchor_idx != -1 && target_idx != -1 {
		start := min(anchor_idx, target_idx)
		end := max(anchor_idx, target_idx)
		_selected_paths_clear()
		for i in start..=end {
			_selected_paths_append(items[i].path)
		}
		_selected_path_len = copy(_selected_path_buf[:], item.path)
		_selected_name_len = copy(_selected_name_buf[:], item.name)
		_selected_type_len = copy(_selected_type_buf[:], item.type_name)
		_has_selection = true
		_fe_selection_epoch += 1
	} else {
		_set_selection(item)
	}
}

_select_all :: proc(items: []File_Item) {
	if len(items) == 0 do return
	_selected_paths_clear()
	for it in items {
		_selected_paths_append(it.path)
	}
	last := items[len(items) - 1]
	_selected_path_len = copy(_selected_path_buf[:], last.path)
	_selected_name_len = copy(_selected_name_buf[:], last.name)
	_selected_type_len = copy(_selected_type_buf[:], last.type_name)
	_has_selection = true
	_fe_selection_epoch += 1
}

_clear_selection :: proc() {
	_selected_paths_clear()
	_selected_path_len = 0
	_selected_name_len = 0
	_selected_type_len = 0
	_has_selection = false
	_fe_selection_epoch += 1
}

// UI state, Search Index & Resizable Splitter
@(private = "file") _left_pane_width:         f32 = 230.0 // Draggable divider width
@(private = "package") _show_inspector_pane:     bool = true
@(private = "file") _inspector_pane_width:    f32 = 248.0

@(private = "package")
_is_grid_mode :: proc() -> bool {
	return settings.is_grid_view
}

@(private = "package")
_set_grid_mode :: proc(grid: bool) {
	settings.is_grid_view = grid
}

@(private = "package")
_current_card_size :: proc() -> f32 {
	sz := clamp_card_size(settings.grid_card_size)
	settings.grid_card_size = sz
	return sz
}

@(private = "package")
_set_card_size :: proc(px: f32) {
	settings.grid_card_size = clamp_card_size(px)
}

@(private = "package")
_current_list_scale :: proc() -> f32 {
	sc := clamp_list_scale(settings.list_row_scale)
	settings.list_row_scale = sc
	return sc
}

@(private = "package")
_set_list_scale :: proc(scale: f32) {
	settings.list_row_scale = clamp_list_scale(scale)
}

@(private = "package")
_current_tree_scale :: proc() -> f32 {
	sc := clamp_tree_scale(settings.tree_scale)
	settings.tree_scale = sc
	return sc
}

@(private = "package")
_set_tree_scale :: proc(scale: f32) {
	settings.tree_scale = clamp_tree_scale(scale)
}

@(private = "file")
_step_tree_zoom :: proc(wheel_delta: f32) {
	if wheel_delta == 0 do return
	_set_tree_scale(step_tree_scale(_current_tree_scale(), wheel_delta))
}

@(private = "package")
_explorer_step_zoom :: proc(notches: f32) {
	if notches == 0 do return
	if _is_grid_mode() {
		_set_card_size(step_card_size(_current_card_size(), notches))
	} else {
		_set_list_scale(step_list_scale(_current_list_scale(), notches))
	}
}

@(private = "package")
_explorer_reset_zoom :: proc() {
	if _is_grid_mode() {
		_set_card_size(CARD_SIZE_DEFAULT)
	} else {
		_set_list_scale(LIST_SCALE_DEFAULT)
	}
}

// Category Filter Chips (Unreal Engine Content Browser Style)
Explorer_Category_Filter :: enum {
	All = 0,
	Folders,
	Meshes,
	Textures,
	Materials,
	Audio,
	Scenes,
	Scripts,
}
@(private = "package") _category_filter: Explorer_Category_Filter = .All

// ─────────────────────────────────────────────────────────────
// LIVE ASSET PREVIEW CACHE (GPU THUMBNAILS + LIGHTWEIGHT METADATA)
// ─────────────────────────────────────────────────────────────
// Modal states (Fixed Buffers)
@(private = "package") _show_new_folder:         bool = false
@(private = "package") _new_folder_buf:          [128]u8

@(private = "package") _show_new_scene:          bool = false
@(private = "package") _new_scene_buf:           [128]u8

@(private = "package") _show_new_script:         bool = false
@(private = "package") _new_script_buf:          [128]u8

@(private = "package") _show_new_bodin:          bool = false
@(private = "package") _new_bodin_buf:           [128]u8

@(private = "package") _show_delete_modal:       bool = false
@(private = "package") _delete_target_path_buf:  [512]u8
@(private = "package") _delete_target_path_len:  int = 0
@(private = "package") _delete_target_name_buf:  [256]u8
@(private = "package") _delete_target_name_len:  int = 0
@(private = "package") _delete_target_is_dir:    bool = false
@(private = "file") _explorer_window_hovered:   bool = false
@(private = "file") _explorer_window_focused:   bool = false
@(private = "file") _explorer_shortcuts_active: bool = false
@(private = "file") _explorer_focus_frame:      u64  = 0

_explorer_is_live_this_frame :: proc() -> bool {
	return _explorer_focus_frame > 0 && _explorer_focus_frame >= gfx.frame_index
}

@(private = "package")
_fe_get_selected_file_path :: proc(alloc := context.temp_allocator) -> (string, bool) {
	item, ok := _find_selected_file_item()
	if !ok || item.is_dir do return "", false
	res, _ := strings.clone(item.path, alloc)
	return res, true
}

_explorer_has_modal_open :: proc() -> bool {
	return _show_delete_modal || _show_rename_modal || _show_new_folder ||
	       _show_new_scene    || _show_new_script   || _show_new_bodin  || _show_color_picker
}

explorer_is_hovered_now :: proc() -> bool {
	return _explorer_is_live_this_frame() && _explorer_window_hovered
}

explorer_is_active_for_shortcuts :: proc() -> bool {
	return _explorer_is_live_this_frame() && _explorer_shortcuts_active
}

explorer_can_duplicate :: proc() -> bool {
	if !explorer_is_active_for_shortcuts() do return false
	if _explorer_has_modal_open() do return false
	if im.GetCurrentContext() != nil && im.GetIO().WantTextInput do return false
	return _has_selection
}

explorer_duplicate_selected :: proc() -> bool {
	if !explorer_can_duplicate() do return false
	_copy_or_cut_selected_to_clipboard(false)
	_paste_from_clipboard()
	return true
}

// Returns true whenever Void File Explorer or Void Material Editor owns keyboard shortcuts
// (hovered, focused, or displaying a modal dialog), preventing Scene3D / Hierarchy from
// hijacking Delete, F2, Ctrl+C, Ctrl+V, or Ctrl+D and deleting scene entities!
owns_keyboard_shortcuts :: proc() -> bool {
	explorer_active := explorer_is_active_for_shortcuts()
	return explorer_active || mat_studio.mat_editor_is_active_this_frame() || _explorer_has_modal_open()
}

@(private = "package") _show_rename_modal:       bool = false
@(private = "package") _rename_target_path_buf:  [512]u8
@(private = "package") _rename_target_path_len:  int = 0
@(private = "package") _rename_buf:              [128]u8

// Unreal Engine style Folder Color Picker Modal state
@(private = "package") _show_color_picker:          bool = false
@(private = "package") _color_picker_folder_buf:    [128]u8
@(private = "package") _color_picker_folder_len:    int = 0
@(private = "package") _color_picker_current_col:   [4]f32 = {0.25, 0.65, 1.0, 1.0}

// Clipboard scroll-to helper state & deferred post-refresh selection (avoids resetting `_items_arena` mid-iteration!)
@(private = "package") _scroll_to_selected:     bool = false
@(private = "package") _pending_select_buf:     [512]u8
@(private = "package") _pending_select_len:     int = 0

@(private = "package")
_defer_refresh_and_select :: proc(path: string) {
	_needs_refresh = true
	if len(path) > 0 {
		_pending_select_len = copy(_pending_select_buf[:], path)
	}
}

// Cross-panel File Explorer helpers used by sibling L4 panels (e.g., `hierarchy`).
request_refresh :: proc() {
	_needs_refresh = true
}

get_current_dir :: proc() -> string {
	return _get_current_dir()
}

navigate_to :: proc(dir: string) {
	_navigate_to(dir)
}

set_selection_by_path :: proc(path: string) {
	_set_selection_by_path(path)
}

_set_selection_by_path :: proc(path: string) {
	for item in _items {
		if item.path == path {
			_set_selection(item)
			_scroll_to_selected = true
			return
		}
	}
}

_open_delete_modal_for_selected :: proc() {
	if !_has_selection do return
	target_path := _get_selected_path()
	target_name := _get_selected_name()
	_delete_target_path_len = copy(_delete_target_path_buf[:], target_path)
	_delete_target_name_len = copy(_delete_target_name_buf[:], target_name)
	_delete_target_is_dir   = os.is_dir(target_path)
	_show_delete_modal      = true
}

_open_delete_modal_for_path :: proc(path: string, label: string) {
	if len(path) == 0 do return
	_selected_path_len = copy(_selected_path_buf[:], path)
	_selected_name_len = copy(_selected_name_buf[:], label)
	_selected_type_len = copy(_selected_type_buf[:], "Folder" if os.is_dir(path) else "File")
	_selected_paths_clear()
	_selected_paths_append(path)
	_has_selection = true
	_fe_selection_epoch += 1
	_open_delete_modal_for_selected()
}

_open_rename_modal_for_selected :: proc() {
	if !_has_selection do return
	target_path := _get_selected_path()
	target_name := _get_selected_name()
	_rename_target_path_len = copy(_rename_target_path_buf[:], target_path)
	mem.zero(&_rename_buf, len(_rename_buf))
	copy(_rename_buf[:], target_name)
	_show_rename_modal = true
}

_copy_or_cut_selected_to_clipboard :: proc(cut: bool) {
	if !_has_selection do return
	paths := make([dynamic]string, context.temp_allocator)
	if len(_selected_paths) > 0 {
		for p in _selected_paths {
			if p != "" do append(&paths, p)
		}
	} else if sel := _get_selected_path(); sel != "" {
		append(&paths, sel)
	}
	if len(paths) == 0 do return

	clip.copy_files(paths[:], cut)
	if len(paths) > 1 {
		b := strings.builder_make(context.temp_allocator)
		for p, i in paths {
			if i > 0 do strings.write_string(&b, "\n")
			strings.write_string(&b, p)
		}
		im.SetClipboardText(strings.clone_to_cstring(strings.to_string(b), context.temp_allocator))
		fmt.printfln("[File Explorer] %s %d items to clipboard", cut ? "Cut" : "Copied", len(paths))
	} else {
		im.SetClipboardText(strings.clone_to_cstring(paths[0], context.temp_allocator))
		fmt.printfln("[File Explorer] %s: %s", cut ? "Cut" : "Copied", paths[0])
	}
}

_has_file_clipboard :: proc() -> bool {
	if len(clip.files()) > 0 do return true
	clip_txt := im.GetClipboardText()
	if clip_txt != nil {
		s := strings.trim_space(string(clip_txt))
		if s != "" && os.exists(s) do return true
	}
	return false
}

_paste_from_clipboard :: proc() {
	dest_dir := _get_current_dir()
	last_new_path := ""
	pasted_count := 0

	clip_files := clip.files()
	is_cut := clip.files_cut()
	if len(clip_files) > 0 {
		for src_path in clip_files {
			if src_path == "" || !os.exists(src_path) do continue
			new_path: string
			ok: bool
			if is_cut {
				new_path, ok = move_entry(src_path, dest_dir)
			} else {
				new_path, ok = copy_entry(src_path, dest_dir)
			}
			if ok {
				last_new_path = strings.clone(new_path, context.temp_allocator)
				delete(new_path)
				pasted_count += 1
			}
		}
		if is_cut && pasted_count > 0 {
			clip.clear_files()
		}
	} else {
		clip_txt := im.GetClipboardText()
		if clip_txt != nil {
			raw := string(clip_txt)
			lines := strings.split_lines(raw, context.temp_allocator)
			for line in lines {
				src_path := strings.trim_space(line)
				if src_path == "" || !os.exists(src_path) do continue
				if new_path, ok := copy_entry(src_path, dest_dir); ok {
					last_new_path = strings.clone(new_path, context.temp_allocator)
					delete(new_path)
					pasted_count += 1
				}
			}
		}
	}

	if pasted_count > 0 {
		_defer_refresh_and_select(last_new_path)
		fmt.printfln("[File Explorer] %s %d item(s) -> %s", is_cut ? "Moved" : "Pasted", pasted_count, last_new_path)
	}
}

_jump_to_item_by_char :: proc(ch: rune) {
	q := _get_search_query()
	items := _search_results[:] if len(q) > 0 else _items[:]
	if len(items) == 0 do return

	prefix := fmt.tprintf("%c", ch)
	prefix_lower := strings.to_lower(prefix, context.temp_allocator)

	curr_idx := -1
	if _has_selection {
		sel_path := _get_selected_path()
		for item, i in items {
			if item.path == sel_path {
				curr_idx = i
				break
			}
		}
	}

	start := (curr_idx + 1) % len(items)
	for count := 0; count < len(items); count += 1 {
		idx := (start + count) % len(items)
		item_name_lower := strings.to_lower(items[idx].name, context.temp_allocator)
		if strings.has_prefix(item_name_lower, prefix_lower) {
			_set_selection(items[idx])
			_scroll_to_selected = true
			return
		}
	}
}

_handle_keyboard_shortcuts :: proc() {
	io := im.GetIO()
	if io.WantTextInput do return
	if _explorer_has_modal_open() {
		return
	}

	ctrl_down := io.KeyCtrl

	// Content Zoom shortcuts (Ctrl + = / - / 0)
	if ctrl_down {
		if im.IsKeyPressed(.Equal, false) || im.IsKeyPressed(.KeypadAdd, false) {
			_explorer_step_zoom(1.0)
			return
		}
		if im.IsKeyPressed(.Minus, false) || im.IsKeyPressed(.KeypadSubtract, false) {
			_explorer_step_zoom(-1.0)
			return
		}
		if im.IsKeyPressed(._0, false) || im.IsKeyPressed(.Keypad0, false) {
			_explorer_reset_zoom()
			return
		}
	}

	// 1. Delete key -> Delete selected item
	if im.IsKeyPressed(.Delete, false) {
		if _has_selection {
			_open_delete_modal_for_selected()
			return
		}
	}

	// 2. F2 key -> Rename selected item
	if im.IsKeyPressed(.F2, false) {
		if _has_selection {
			_open_rename_modal_for_selected()
			return
		}
	}

	// 3. Ctrl+C -> Copy selected item
	if ctrl_down && im.IsKeyPressed(.C, false) {
		if _has_selection {
			_copy_or_cut_selected_to_clipboard(false)
			return
		}
	}

	// 3b. Ctrl+X -> Cut selected item
	if ctrl_down && im.IsKeyPressed(.X, false) {
		if _has_selection {
			_copy_or_cut_selected_to_clipboard(true)
			return
		}
	}

	// 4. Ctrl+V -> Paste item into current directory
	if ctrl_down && im.IsKeyPressed(.V, false) {
		_paste_from_clipboard()
		return
	}
	// Ctrl+D duplication is dispatched globally via hierarchy_menu / main shortcut router.

	// 6. Ctrl+A -> Select all items
	if ctrl_down && im.IsKeyPressed(.A, false) {
		q := _get_search_query()
		items := _search_results[:] if len(q) > 0 else _items[:]
		_select_all(items)
		return
	}

	// 6. Letter jump (A-Z and 0-9) - only without Ctrl/Alt
	if !ctrl_down && !io.KeyAlt {
		for k in im.Key.A ..= im.Key.Z {
			if im.IsKeyPressed(k, false) {
				ch := rune('a' + (int(k) - int(im.Key.A)))
				_jump_to_item_by_char(ch)
				return
			}
		}
		for k in im.Key._0 ..= im.Key._9 {
			if im.IsKeyPressed(k, false) {
				ch := rune('0' + (int(k) - int(im.Key._0)))
				_jump_to_item_by_char(ch)
				return
			}
		}
	}
}

// ─────────────────────────────────────────────────────────────
// LIFECYCLE & NAVIGATION (NO DELETES, ZERO CRASH RISK)
// ─────────────────────────────────────────────────────────────

@(private)
_ensure_init :: proc() {
	if _initialized do return
	_initialized = true

	if !_arena_init_done {
		mem.dynamic_arena_init(&_items_arena, runtime.default_allocator(), runtime.default_allocator(), 256 * 1024)
		_arena_init_done = true
	}

	_active_root = .Project if engine.has_active_project() else .Engine
	start_dir := "."
	if !engine.has_active_project() {
		start_dir = resolve_workspace_path("assets", context.temp_allocator)
		if !os.exists(start_dir) {
			start_dir = resolve_workspace_path("haati/assets", context.temp_allocator)
		}
		if !os.exists(start_dir) {
			start_dir = _get_active_root_dir(context.temp_allocator)
		}
	}
	loaded_dir := fe_load_last_dir_from(FE_STATE_FILE, start_dir, context.temp_allocator)
	clamped_dir, resolved_root, _ := fe_clamp_path_to_allowed_roots(loaded_dir, _active_root, context.temp_allocator)
	_active_root = resolved_root
	_remember_dir_for_root(_active_root, clamped_dir)
	_set_current_dir(clamped_dir)

	_history_count = 1
	_history_idx = 0
	_history[0].len = copy(_history[0].buf[:], _get_current_dir())
	mat_studio.on_material_saved      = _clear_preview_cache
	mat_studio.get_selected_file_path = _fe_get_selected_file_path
	_needs_refresh = true
}

_navigate_to :: proc(target_path: string, push_history: bool = true, scroll_tree: bool = true, reveal_tree: bool = true) {
	clean, _ := filepath.clean(target_path, context.temp_allocator)
	norm, _ := strings.replace_all(clean, "\\", "/", context.temp_allocator)

	if !os.exists(norm) || !os.is_dir(norm) do return

	// Hard Canonical Root Jail: strictly refuse navigation outside Project and Engine roots!
	detected_root, allowed := fe_detect_root_for_path(norm)
	if !allowed {
		fmt.printfln("[File Explorer] Blocked navigation outside Project/Engine roots: %s", norm)
		return
	}
	if detected_root != _active_root {
		_remember_dir_for_root(_active_root, _get_current_dir())
		_active_root = detected_root
		_scope_index_dirty = true
	}
	_remember_dir_for_root(_active_root, norm)

	if push_history {
		if _history_idx >= 0 && _history_idx < _history_count - 1 {
			_history_count = _history_idx + 1
		}
		if _history_count < len(_history) {
			_history[_history_count].len = copy(_history[_history_count].buf[:], norm)
			_history_idx = _history_count
			_history_count += 1
		}
	}

	_set_current_dir(norm, trigger_reveal = false)
	_clear_selection()
	_needs_refresh = true
	if reveal_tree {
		_trigger_tree_reveal(scroll = scroll_tree)
	}
	if engine.overwatch_hooks_extended() {
		engine.overwatch_record_event(.User_Action, "FileExplorer", fmt.tprintf("Navigated to folder '%s'", filepath.base(norm)))
	}
}

@(private = "package")
_nav_back :: proc() {
	if _history_idx > 0 {
		_history_idx -= 1
		entry := &_history[_history_idx]
		dest := string(entry.buf[:entry.len])
		if det_root, ok := fe_detect_root_for_path(dest); ok {
			_active_root = det_root
			_remember_dir_for_root(_active_root, dest)
			_set_current_dir(dest, trigger_reveal = true)
			_clear_selection()
			_needs_refresh = true
		}
	}
}

@(private = "package")
_nav_forward :: proc() {
	if _history_idx >= 0 && _history_idx < _history_count - 1 {
		_history_idx += 1
		entry := &_history[_history_idx]
		dest := string(entry.buf[:entry.len])
		if det_root, ok := fe_detect_root_for_path(dest); ok {
			_active_root = det_root
			_remember_dir_for_root(_active_root, dest)
			_set_current_dir(dest, trigger_reveal = true)
			_clear_selection()
			_needs_refresh = true
		}
	}
}

@(private = "package")
_nav_up :: proc() {
	if _is_at_active_root() do return
	curr := _get_current_dir()
	root := _get_active_root_dir(context.temp_allocator)
	parent := filepath.dir(curr)
	if parent != "" && parent != curr && fe_path_is_within_root(parent, root) {
		_navigate_to(parent, push_history = true)
	}
}
@(editor_window={id="file_explorer", title="File Explorer", icon="FOLDER", width=980, height=640})
file_explorer_window_draw :: proc() {
	_ensure_init()
	_drain_tree_subdir_results()
	_drain_preview_probe_results()
	_previews_loaded_this_frame = 0

	_explorer_window_hovered = im.IsWindowHovered(im.HoveredFlags_RootAndChildWindows)
	_explorer_window_focused = im.IsWindowFocused(im.FocusedFlags_RootAndChildWindows)
	_explorer_focus_frame    = gfx.frame_index + 1

	// Independent Ctrl + MouseWheel zoom: lock child scrolling while Ctrl is held,
	// and route wheel notches exclusively to the hovered pane (`##ExplorerLeftPane`
	// scales Folder Tree typography; `##ExplorerRightPane` scales Folder Content).
	io := im.GetIO()
	ctrl_zoom_lock := io.KeyCtrl && !_explorer_has_modal_open()

	// Keyboard shortcuts & Type-ahead jump (Del, F2, Ctrl+C, Ctrl+V, Ctrl+D, Ctrl+=/−/0, A-Z)
	// Never fire when another viewport/pane (e.g. Scene 3D) is hovered so Delete/W/E/R/Q/F never double-fire!
	ctx_fe := im.GetCurrentContext()
	cur_fe := im.GetCurrentWindow()
	other_window_hovered := ctx_fe != nil && ctx_fe.HoveredWindow != nil && cur_fe != nil && ctx_fe.HoveredWindow.RootWindow != cur_fe.RootWindow
	_explorer_shortcuts_active = _explorer_window_hovered || (_explorer_window_focused && !other_window_hovered)
	if _explorer_shortcuts_active && !im.IsMouseDown(.Right) {
		_handle_keyboard_shortcuts()
	}

	_draw_modals()
	_draw_toolbar()
	_update_search_results()

	// Split view: Left pane (Bookmarks & Tree) | Resizable Divider | Right pane (Content Browser)
	avail_size := im.GetContentRegionAvail()
	bottom_bar_height: f32 = 26.0
	main_content_height := max(60.0, avail_size.y - bottom_bar_height)

	min_left_w: f32 = 140.0
	max_left_w := max(min_left_w, avail_size.x - 200.0)
	_left_pane_width = clamp(_left_pane_width, min_left_w, max_left_w)

	total_right_w := avail_size.x - _left_pane_width - widgets.SPLITTER_SIZE - 4.0
	show_insp := _show_inspector_pane && total_right_w > 460.0
	insp_w: f32 = 0.0
	insp_gap: f32 = 0.0
	if show_insp {
		_inspector_pane_width = clamp(_inspector_pane_width, 190.0, max(200.0, total_right_w * 0.45))
		insp_w = _inspector_pane_width
		insp_gap = widgets.SPLITTER_SIZE
	}
	browser_w := max(60.0, avail_size.x - _left_pane_width - widgets.SPLITTER_SIZE - insp_w - insp_gap - 2.0)

	pane_scroll_flags := ctrl_zoom_lock ? im.WindowFlags{.NoScrollWithMouse} : im.WindowFlags{}
	if im.BeginChild("##ExplorerMainRow", {0, main_content_height}, {}, {.NoScrollbar, .NoScrollWithMouse}) {
		row_h := im.GetContentRegionAvail().y
		// Left Pane: Bookmarks & Tree
		im.BeginChild("##ExplorerLeftPane", {_left_pane_width, row_h}, {.Borders}, pane_scroll_flags)
		if im.IsWindowHovered(im.HoveredFlags_RootAndChildWindows) && ctrl_zoom_lock && io.MouseWheel != 0 {
			old_tree_sc := _current_tree_scale()
			_step_tree_zoom(io.MouseWheel)
			io.MouseWheel = 0
			widgets.apply_mouse_anchored_scroll_zoom(old_tree_sc, _current_tree_scale())
		}
		_draw_left_pane()
		im.EndChild()

		im.SameLine(0, 0)
		widgets.splitter("##fe_left_split", true, &_left_pane_width, &browser_w, min_left_w, 60.0)
		im.SameLine(0, 0)

		// Center/Right Pane: Content Browser + Optional Live Asset Preview Inspector
		if browser_w >= 60.0 {
			im.BeginChild("##ExplorerRightPane", {browser_w, row_h}, {.Borders}, pane_scroll_flags)
			list_z_old := _current_list_scale()
			list_z_new := list_z_old
			if im.IsWindowHovered(im.HoveredFlags_RootAndChildWindows) && ctrl_zoom_lock && io.MouseWheel != 0 {
				if _is_grid_mode() {
					old_sz := _current_card_size()
					_explorer_step_zoom(io.MouseWheel)
					new_sz := _current_card_size()
					io.MouseWheel = 0
					if abs(new_sz - old_sz) > 1e-4 {
						fe_avail_w := max(im.GetContentRegionAvail().x, 60.0)
						fe_line_h  := im.GetTextLineHeight()
						fe_ui_s    := max(im.GetFontSize() / 14.0, 0.6)
						old_cols, old_cp, old_rp := _fe_grid_metrics(fe_avail_w, old_sz, fe_line_h, fe_ui_s)
						new_cols, _, new_rp      := _fe_grid_metrics(fe_avail_w, new_sz, fe_line_h, fe_ui_s)
						wpos := im.GetWindowPos()
						rel_x := clamp(io.MousePos.x - wpos.x, 0.0, max(browser_w, 1.0))
						rel_y := clamp(io.MousePos.y - wpos.y, 0.0, max(row_h, 1.0))
						anchored_y := widgets.compute_grid_reflow_anchored_scroll(
							im.GetScrollY(), rel_x, rel_y,
							old_cols, old_cp, old_rp,
							new_cols, new_rp,
							len(_items),
						)
						im.SetScrollY(anchored_y)
					}
				} else {
					_explorer_step_zoom(io.MouseWheel)
					list_z_new = _current_list_scale()
					io.MouseWheel = 0
					widgets.apply_mouse_anchored_scroll_zoom(list_z_old, list_z_new)
				}
			}
			fe_zoom_scope := widgets.scroll_zoom_push_step(list_z_old, list_z_new)
			_draw_right_pane()
			widgets.scroll_zoom_pop_step(fe_zoom_scope)
			im.EndChild()
		}

		if show_insp {
			im.SameLine(0, 0)
			widgets.splitter("##fe_insp_split", true, &browser_w, &_inspector_pane_width, 60.0, 190.0)
			im.SameLine(0, 0)
			im.BeginChild("##ExplorerInspectorPane", {_inspector_pane_width, row_h}, {.Borders}, pane_scroll_flags)
			_draw_asset_inspector_pane()
			im.EndChild()
		}
	}
	im.EndChild()

	// Bottom Status Bar (with clear PROJECT vs ENGINE badge + clean virtual path)
	im.Separator()
	root_col := _active_root == .Engine ? im.Vec4{0.96, 0.68, 0.24, 1.0} : im.Vec4{0.34, 0.76, 1.0, 1.0}
	root_tag := _active_root == .Engine ? cstring("[ENGINE]") : cstring("[PROJECT]")
	im.TextColoredUnformatted(root_col, root_tag)
	im.SameLine(0, 8)
	q := _get_search_query()
	if len(q) > 0 {
		scope_str := "Folder+"
		if _search_scope == .Active_Folder_Flat {
			scope_str = "Here"
		} else if _search_scope == .All_Project {
			scope_str = _active_root == .Engine ? "All Engine" : "All Project"
		} else if _search_scope == .All_Both_Roots {
			scope_str = "Both Roots"
		}
		folder_count := 0
		file_count := 0
		for item in _search_results {
			if item.is_dir do folder_count += 1
			else do file_count += 1
		}
		im.TextColoredUnformatted({0.3, 0.75, 1.0, 1.0}, fmt.ctprintf("Search [%s]: %d matches (%d folders, %d files) for \"%s\"", scope_str, len(_search_results), folder_count, file_count, q))
	} else {
		folder_count := 0
		file_count := 0
		for item in _items {
			if item.is_dir do folder_count += 1
			else do file_count += 1
		}
		vpath := fe_virtual_display_path(_get_current_dir(), _active_root, _get_active_root_dir(context.temp_allocator), context.temp_allocator)
		im.TextDisabledUnformatted(fmt.ctprintf("%d items (%d folders, %d files)  |  %s", len(_items), folder_count, file_count, vpath))
	}

	if _has_selection {
		im.SameLine(0, 20)
		if len(_selected_paths) > 1 {
			im.TextColoredUnformatted({0.2, 0.9, 0.5, 1.0}, fmt.ctprintf("Selected: %d items", len(_selected_paths)))
		} else {
			im.TextColoredUnformatted({0.2, 0.9, 0.5, 1.0}, fmt.ctprintf("Selected: %s (%s)", _get_selected_name(), _get_selected_type()))
		}
	}

	clip_files := clip.files()
	if len(clip_files) > 0 {
		clip_name := filepath.base(clip_files[0])
		clip_mode := clip.files_cut() ? "Cut" : "Clipboard"
		im.SameLine(0, 20)
		if len(clip_files) > 1 {
			im.TextColoredUnformatted({0.95, 0.75, 0.3, 1.0}, fmt.ctprintf("%s: %d items (Ctrl+V to Paste)", clip_mode, len(clip_files)))
		} else {
			im.TextColoredUnformatted({0.95, 0.75, 0.3, 1.0}, fmt.ctprintf("%s: %s (Ctrl+V to Paste)", clip_mode, clip_name))
		}
	}
}

// Returns the active Void File Explorer directory mapped into asset-DB space
// (e.g. "assets/..." or "packages/<pkg>/assets/..."), defaulting to "assets".
fe_active_asset_dir :: proc() -> string {
	rel := _to_asset_db_path(_get_current_dir(), context.temp_allocator)
	if strings.has_prefix(rel, "assets") || strings.has_prefix(rel, "packages/") {
		return rel
	}
	return "assets"
}

// Returns the currently selected item in Void File Explorer mapped into asset-DB space.
fe_selected_asset_path :: proc() -> string {
	if !_has_selection do return ""
	rel := _to_asset_db_path(_get_selected_path(), context.temp_allocator)
	if strings.has_prefix(rel, "assets") || strings.has_prefix(rel, "packages/") {
		return rel
	}
	return ""
}

// Navigates Void File Explorer to the folder containing `asset_db_path` and optionally selects it.
fe_reveal_asset_path :: proc(asset_db_path: string, select_item: bool) {
	if asset_db_path == "" do return
	disk_path := ""
	if os.exists(asset_db_path) {
		disk_path = asset_db_path
	} else if strings.has_prefix(asset_db_path, "packages/") {
		rel_pkg := strings.trim_prefix(asset_db_path, "packages/")
		cands := [?]string{
			filepath.join({engine.engine_core_components_dir(context.temp_allocator), rel_pkg}, context.temp_allocator) or_else "",
			filepath.join({engine.engine_plugins_dir(context.temp_allocator), rel_pkg}, context.temp_allocator) or_else "",
			filepath.join({engine.engine_packages_dir(context.temp_allocator), rel_pkg}, context.temp_allocator) or_else "",
			resolve_workspace_path(fmt.tprintf("core_components/%s", rel_pkg), context.temp_allocator),
			resolve_workspace_path(fmt.tprintf("plugins/%s", rel_pkg), context.temp_allocator),
			resolve_workspace_path(fmt.tprintf("haati/%s", asset_db_path), context.temp_allocator),
		}
		for cand in cands {
			if cand != "" && os.exists(cand) {
				disk_path = cand
				break
			}
		}
	} else if strings.has_prefix(asset_db_path, "assets") {
		cand := resolve_workspace_path(fmt.tprintf("haati/%s", asset_db_path), context.temp_allocator)
		if os.exists(cand) {
			disk_path = cand
		} else {
			eng_cand := engine.engine_file_path(fmt.tprintf("haati/%s", asset_db_path), context.temp_allocator)
			if os.exists(eng_cand) do disk_path = eng_cand
		}
	} else {
		cand := resolve_workspace_path(asset_db_path, context.temp_allocator)
		if os.exists(cand) do disk_path = cand
	}
	if disk_path == "" do return
	parent := disk_path if os.is_dir(disk_path) else filepath.dir(disk_path)
	if parent != "" {
		if det_root, allowed := fe_detect_root_for_path(parent); allowed {
			_active_root = det_root
			_remember_dir_for_root(_active_root, parent)
			_set_current_dir(parent, true)
			_needs_refresh = true
		}
	}
	if select_item {
		_selected_paths_clear()
		_selected_paths_append(disk_path)
		_selected_path_len = copy(_selected_path_buf[:], disk_path)
		_selected_name_len = copy(_selected_name_buf[:], filepath.base(disk_path))
		_selected_type_len = copy(_selected_type_buf[:], "Asset")
		_has_selection = true
		_fe_selection_epoch += 1
	}
}

@(private = "package")
_seed_new_script_name_buf :: proc(buf: []byte, dir: string, ext: string) {
	if len(buf) == 0 do return
	mem.zero(raw_data(buf), len(buf))
	sug := engine.suggest_new_script_filename(dir, ext, context.temp_allocator)
	n := min(len(sug), len(buf) - 1)
	if n > 0 do mem.copy(raw_data(buf), raw_data(sug), n)
}
@(phase={key=engine.Phase.EditorShutdown, mode=Editor})
_file_explorer_window_shutdown :: proc() {
	prev_alloc := context.allocator
	context.allocator = runtime.default_allocator()
	defer context.allocator = prev_alloc

	_clear_preview_cache()
	delete(_preview_cache)
	_preview_cache = nil
	_clear_tree_subdirs_cache()
	delete(_tree_subdirs_cache)
	_tree_subdirs_cache = nil
	_clear_matched_ancestor_dirs()
	delete(_matched_ancestor_dirs)
	_matched_ancestor_dirs = nil
	_selected_paths_clear()
	delete(_selected_paths)
	_selected_paths = nil
	if _arena_init_done {
		mem.dynamic_arena_destroy(&_items_arena)
		_arena_init_done = false
		_items = nil
	}
	if _search_arena_init_done {
		mem.dynamic_arena_destroy(&_search_arena)
		_search_arena_init_done = false
		_search_results = nil
	}
	_shutdown_async_scope_index()
	if _index_arena != nil {
		mem.dynamic_arena_destroy(_index_arena)
		free(_index_arena, runtime.default_allocator())
		_index_arena = nil
		_scope_index = nil
	}
	file_explorer_shutdown()
}
