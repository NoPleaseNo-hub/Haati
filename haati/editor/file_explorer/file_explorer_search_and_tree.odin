package file_explorer

// File Explorer: directory scan, search index, top toolbar, breadcrumbs & folder tree.

import "base:intrinsics"
import "base:runtime"
import "core:fmt"
import "core:math"
import "core:mem"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:sync"
import im "haati:external/odin-imgui"
import icons "haati:editor/icons"
import thm "haati:editor/theme"
import engine "haati:engine"
import editor_visuals "haati:editor/editor_visuals"
import mat_studio "haati:editor/material_studio"
import widgets "haati:editor/widgets"

@(private = "file") _search_buf:              [128]u8
// Default to Active Folder (Recursive) so typing searches the active folder first without crawling the whole repo!
@(private = "package") _search_scope:            Search_Scope = .Active_Folder_Recursive
@(private = "file") _sort_mode:               Sort_Mode = .Name_Asc

// Growable Dynamic Arena for the In-Memory Scope Index (heap-allocated so `allocator.data` remains stable across swaps)
@(private = "package") _index_arena:             ^mem.Dynamic_Arena
@(private = "package") _scope_index:             [dynamic]File_Item
@(private = "package") _scope_index_dirty:     bool = true
@(private = "file") _indexed_dir_buf:         [512]u8
@(private = "file") _indexed_dir_len:         int = -1
@(private = "file") _indexed_scope:           Search_Scope = .Active_Folder_Recursive

// Non-blocking double-buffered async scope indexer (eliminates main-thread stalls on All_Project / deep recursive searches)
@(private = "file") _scope_idx_mu:            sync.Mutex
@(private = "file") _scope_idx_fence:         engine.Job_Fence
@(private = "file") _scope_idx_gen:           u64 = 0
@(private = "file") _scope_idx_ready_flag:    bool = false
@(private = "file") _scope_idx_in_flight:     bool = false
@(private = "file") _scope_idx_shutting_down: bool = false
@(private = "file") _scope_idx_req_dir_buf:   [512]u8
@(private = "file") _scope_idx_req_dir_len:   int = -1
@(private = "file") _scope_idx_req_scope:     Search_Scope = .Active_Folder_Recursive
@(private = "file") _scope_idx_req_hidden:    bool = false
@(private = "file") _scope_idx_staged_arena:  ^mem.Dynamic_Arena
@(private = "file") _scope_idx_staged_items:  [dynamic]File_Item
@(private = "file") _scope_idx_staged_ready:  bool = false
@(private = "file") _scope_idx_staged_dir_buf:[512]u8
@(private = "file") _scope_idx_staged_dir_len:int = -1
@(private = "file") _scope_idx_staged_scope:  Search_Scope = .Active_Folder_Recursive

@(private = "package") _search_arena:            mem.Dynamic_Arena
@(private = "package") _search_arena_init_done:  bool = false
@(private = "package") _search_results:          [dynamic]File_Item
@(private = "file") _last_search_query_buf:   [128]u8
@(private = "file") _last_search_query_len:   int = -1
@(private = "file") _last_search_dir_buf:     [512]u8
@(private = "file") _last_search_dir_len:     int = -1
@(private = "file") _last_search_scope:       Search_Scope = .Active_Folder_Recursive
@(private = "file") _last_search_sort:        Sort_Mode = .Name_Asc
@(private = "package") _matched_ancestor_dirs:   map[string]bool

// Backspace / Widening Search Debounce (prevents micro-stutters when holding Backspace!)
SEARCH_WIDEN_DEBOUNCE_SEC :: 0.12
@(private = "file") _search_widen_deadline:   f64 = 0.0
@(private = "file") _pending_widen_query_buf: [128]u8
@(private = "file") _pending_widen_query_len: int = -1

// Frame-budgeted preview loading & Rubber-band Marquee multi-select state
@(private = "package")
_refresh_items :: proc() {
	if !_arena_init_done {
		mem.dynamic_arena_init(&_items_arena, runtime.default_allocator(), runtime.default_allocator(), 256 * 1024)
		_arena_init_done = true
	}
	mem.dynamic_arena_reset(&_items_arena)
	alloc := mem.dynamic_arena_allocator(&_items_arena)

	_items = read_dir_items(_get_current_dir(), settings.show_hidden, alloc, _sort_mode)
	clear(&_search_results)
	_clear_tree_subdirs_cache()
	_scope_index_dirty = true
	_last_search_query_len = -1
	_needs_refresh = false
}

// ─────────────────────────────────────────────────────────────
// MULTI-CORE ARRAY-SLICED SEARCH, INCREMENTAL NARROWING & CACHING
// ─────────────────────────────────────────────────────────────

@(private = "package")
_get_search_query :: proc() -> string {
	raw := strings.string_from_null_terminated_ptr(raw_data(_search_buf[:]), len(_search_buf))
	return strings.trim_space(raw)
}

@(private = "file")
_fe_matches_filter :: proc(name: string, query: string) -> bool {
	pq := prepare_search_query(query, context.temp_allocator)
	if len(pq.raw_lower) == 0 do return true
	name_lower, name_norm := normalize_search_key(name, context.temp_allocator)
	dummy := File_Item{
		name       = name,
		path       = name,
		name_lower = name_lower,
		name_norm  = name_norm,
		path_lower = name_lower,
	}
	return item_matches_prepared_query(dummy, &pq)
}

@(private = "file")
_Scope_Idx_Job :: struct {
	root_dir:       string,
	scope_root_dir: string,
	scope:          Search_Scope,
	show_hidden:    bool,
	gen:            u64,
}

@(private = "file")
_scope_index_worker :: proc(raw: rawptr) {
	job := cast(^_Scope_Idx_Job)raw
	defer {
		delete(job.root_dir, runtime.default_allocator())
		if job.scope_root_dir != "" do delete(job.scope_root_dir, runtime.default_allocator())
		free(job, runtime.default_allocator())
	}
	if intrinsics.atomic_load_explicit(&_scope_idx_gen, .Acquire) != job.gen do return

	staged_arena := new(mem.Dynamic_Arena, runtime.default_allocator())
	mem.dynamic_arena_init(staged_arena, runtime.default_allocator(), runtime.default_allocator(), 256 * 1024)
	alloc := mem.dynamic_arena_allocator(staged_arena)
	items := build_scope_index(job.root_dir, job.scope, job.show_hidden, alloc, cancel_gen = &_scope_idx_gen, expected_gen = job.gen, scope_root_dir = job.scope_root_dir)

	sync.mutex_lock(&_scope_idx_mu)
	defer sync.mutex_unlock(&_scope_idx_mu)
	cur_gen := intrinsics.atomic_load_explicit(&_scope_idx_gen, .Acquire)
	if _scope_idx_shutting_down || cur_gen != job.gen {
		mem.dynamic_arena_destroy(staged_arena)
		free(staged_arena, runtime.default_allocator())
		return
	}
	if _scope_idx_staged_arena != nil {
		mem.dynamic_arena_destroy(_scope_idx_staged_arena)
		free(_scope_idx_staged_arena, runtime.default_allocator())
		_scope_idx_staged_arena = nil
		_scope_idx_staged_items = nil
	}
	_scope_idx_staged_arena = staged_arena
	_scope_idx_staged_items = items
	_scope_idx_staged_dir_len = copy(_scope_idx_staged_dir_buf[:], job.root_dir)
	_scope_idx_staged_scope = job.scope
	_scope_idx_staged_ready = true
	_scope_idx_in_flight = false
	intrinsics.atomic_store_explicit(&_scope_idx_ready_flag, true, .Release)
}

@(private = "package")
_scope_idx_has_ready_result :: proc() -> bool {
	return intrinsics.atomic_load_explicit(&_scope_idx_ready_flag, .Acquire)
}

@(private = "package")
_drain_async_scope_index :: proc() {
	if _poll_async_scope_index() {
		_last_search_query_len = -1
	}
}

@(private = "package")
_poll_async_scope_index :: proc() -> bool {
	if !intrinsics.atomic_load_explicit(&_scope_idx_ready_flag, .Acquire) do return false
	sync.mutex_lock(&_scope_idx_mu)
	defer sync.mutex_unlock(&_scope_idx_mu)
	if !_scope_idx_staged_ready {
		intrinsics.atomic_store_explicit(&_scope_idx_ready_flag, false, .Release)
		return false
	}
	clear(&_search_results)
	if _index_arena != nil {
		mem.dynamic_arena_destroy(_index_arena)
		free(_index_arena, runtime.default_allocator())
	}
	_index_arena = _scope_idx_staged_arena
	_scope_index = _scope_idx_staged_items
	_indexed_dir_len = copy(_indexed_dir_buf[:], string(_scope_idx_staged_dir_buf[:max(0, _scope_idx_staged_dir_len)]))
	_indexed_scope = _scope_idx_staged_scope
	_scope_index_dirty = false

	_scope_idx_staged_arena = nil
	_scope_idx_staged_items = nil
	_scope_idx_staged_ready = false
	intrinsics.atomic_store_explicit(&_scope_idx_ready_flag, false, .Release)
	return true
}

@(private = "package")
_shutdown_async_scope_index :: proc() {
	sync.mutex_lock(&_scope_idx_mu)
	_scope_idx_shutting_down = true
	_ = intrinsics.atomic_add_explicit(&_scope_idx_gen, 1, .Acq_Rel)
	sync.mutex_unlock(&_scope_idx_mu)

	engine.job_wait(&_scope_idx_fence, assist_bg = true)

	sync.mutex_lock(&_scope_idx_mu)
	defer sync.mutex_unlock(&_scope_idx_mu)
	if _scope_idx_staged_arena != nil {
		mem.dynamic_arena_destroy(_scope_idx_staged_arena)
		free(_scope_idx_staged_arena, runtime.default_allocator())
		_scope_idx_staged_arena = nil
		_scope_idx_staged_items = nil
	}
	_scope_idx_staged_ready = false
	_scope_idx_in_flight = false
	intrinsics.atomic_store_explicit(&_scope_idx_ready_flag, false, .Release)
}

@(private = "package")
fe_scope_index_wait_idle :: proc() {
	engine.job_wait(&_scope_idx_fence, assist_bg = true)
	_ = _poll_async_scope_index()
}

@(private = "package")
fe_scope_index_is_building :: proc() -> bool {
	sync.mutex_lock(&_scope_idx_mu)
	defer sync.mutex_unlock(&_scope_idx_mu)
	return _scope_idx_in_flight
}

@(private = "file")
_ensure_scope_index :: proc() {
	curr_dir := _get_current_dir()
	indexed_dir := string(_indexed_dir_buf[:max(0, _indexed_dir_len)])
	if !_scope_index_dirty && _indexed_dir_len >= 0 && indexed_dir == curr_dir && _indexed_scope == _search_scope {
		return
	}

	// Fast path: flat active folder is already in RAM in `_items` — zero disk I/O!
	// Cancel any in-flight recursive worker so a stale completion can NEVER overwrite flat results.
	if _search_scope == .Active_Folder_Flat {
		_ = intrinsics.atomic_add_explicit(&_scope_idx_gen, 1, .Acq_Rel)
		sync.mutex_lock(&_scope_idx_mu)
		_scope_idx_ready_flag = false
		_scope_idx_in_flight  = false
		sync.mutex_unlock(&_scope_idx_mu)
		if _index_arena == nil {
			_index_arena = new(mem.Dynamic_Arena, runtime.default_allocator())
			mem.dynamic_arena_init(_index_arena, runtime.default_allocator(), runtime.default_allocator(), 256 * 1024)
		}
		clear(&_search_results)
		mem.dynamic_arena_reset(_index_arena)
		idx_alloc := mem.dynamic_arena_allocator(_index_arena)
		_scope_index = make([dynamic]File_Item, 0, len(_items), idx_alloc)
		for it in _items {
			append(&_scope_index, make_file_item(it.name, it.path, it.is_dir, it.size_bytes, it.mod_time, idx_alloc, it.is_link))
		}
		_indexed_dir_len = copy(_indexed_dir_buf[:], curr_dir)
		_indexed_scope = _search_scope
		_scope_index_dirty = false
		return
	}

	// Async background walk for recursive / All_Project scopes — never blocks main UI thread!
	// Release `_scope_idx_mu` BEFORE `job_dispatch` so synchronous inline fallback when the
	// background queue is full or shutting down cannot self-deadlock on `_scope_idx_mu`.
	sync.mutex_lock(&_scope_idx_mu)
	if _scope_idx_shutting_down {
		sync.mutex_unlock(&_scope_idx_mu)
		return
	}

	req_dir := string(_scope_idx_req_dir_buf[:max(0, _scope_idx_req_dir_len)])
	if _scope_idx_in_flight && !_scope_index_dirty && _scope_idx_req_dir_len >= 0 && req_dir == curr_dir && _scope_idx_req_scope == _search_scope && _scope_idx_req_hidden == settings.show_hidden {
		sync.mutex_unlock(&_scope_idx_mu)
		return
	}

	new_gen := intrinsics.atomic_add_explicit(&_scope_idx_gen, 1, .Acq_Rel) + 1
	_scope_idx_req_dir_len = copy(_scope_idx_req_dir_buf[:], curr_dir)
	_scope_idx_req_scope = _search_scope
	_scope_idx_req_hidden = settings.show_hidden
	_scope_idx_in_flight = true
	_scope_index_dirty = false

	active_root_dir := _get_active_root_dir(context.temp_allocator)
	job := new(_Scope_Idx_Job, runtime.default_allocator())
	job^ = _Scope_Idx_Job{
		root_dir       = strings.clone(curr_dir, runtime.default_allocator()),
		scope_root_dir = strings.clone(active_root_dir, runtime.default_allocator()),
		scope          = _search_scope,
		show_hidden    = settings.show_hidden,
		gen            = new_gen,
	}
	sync.mutex_unlock(&_scope_idx_mu)
	engine.job_dispatch(_scope_index_worker, job, &_scope_idx_fence, lane = .Background)
}

@(private = "package")
_clear_matched_ancestor_dirs :: proc() {
	prev_alloc := context.allocator
	context.allocator = runtime.default_allocator()
	defer context.allocator = prev_alloc
	for k in _matched_ancestor_dirs {
		delete(k)
	}
	clear(&_matched_ancestor_dirs)
}

@(private = "file")
_rebuild_matched_ancestor_dirs :: proc() {
	_clear_matched_ancestor_dirs()
	prev_alloc := context.allocator
	context.allocator = runtime.default_allocator()
	defer context.allocator = prev_alloc

	// Fast slice-based parent path walk: `item.path` is already normalized with `'/'`
	// at index-build time, so we simply slice at each `'/'` without calling `filepath.clean`
	// or `strings.replace_all` on every ancestor!
	for item in _search_results {
		p := item.path
		last_slash := strings.last_index_byte(p, '/')
		safety := 0
		for last_slash > 0 && safety < 16 {
			safety += 1
			curr := p[:last_slash]
			if curr == "." || curr == ".." || curr == "/" do break
			if !(curr in _matched_ancestor_dirs) {
				_matched_ancestor_dirs[strings.clone(curr)] = true
			}
			last_slash = strings.last_index_byte(curr, '/')
		}
	}
}

@(private = "package")
_update_search_results :: proc() {
	if _needs_refresh {
		_refresh_items()
	}

	index_updated := _poll_async_scope_index()
	if index_updated {
		_last_search_query_len = -1
	}

	query := _get_search_query()
	if len(query) == 0 {
		clear(&_search_results)
		_search_widen_deadline   = 0.0
		_pending_widen_query_len = -1
		if _last_search_query_len != 0 {
			_clear_matched_ancestor_dirs()
			_last_search_query_len = 0
		}
		return
	}

	curr_dir := _get_current_dir()
	last_query := string(_last_search_query_buf[:max(0, _last_search_query_len)])
	last_dir := string(_last_search_dir_buf[:max(0, _last_search_dir_len)])

	query_changed := _last_search_query_len < 0 || last_query != query
	dir_changed := _search_scope != .All_Project && (_last_search_dir_len < 0 || last_dir != curr_dir)
	scope_changed := _last_search_scope != _search_scope
	sort_changed := _last_search_sort != _sort_mode

	if !index_updated && !query_changed && !dir_changed && !scope_changed && !sort_changed && !_needs_refresh && !_scope_index_dirty {
		return
	}

	// Ensure our in-memory scope index is up to date (async background walk — zero main-thread disk I/O!)
	_ensure_scope_index()

	// Fast path: if only sort order changed, sort existing results in-place
	if !index_updated && !query_changed && !dir_changed && !scope_changed && !_scope_index_dirty && sort_changed {
		sort_file_items(_search_results[:], _sort_mode)
		_last_search_sort = _sort_mode
		return
	}

	// While an async index walk is still populating the first snapshot, fall back cleanly to `_items`
	// so typing shows immediate active-folder matches instead of an empty screen or UI stall.
	active_pool := _scope_index[:] if len(_scope_index) > 0 else _items[:]

	// Incremental Narrowing vs Widening (Backspace):
	// - Added letters (`can_narrow_search_query` == true) and previous result set wasn't capped:
	//   narrow down immediately from surviving `_search_results[:]` (zero delay!)
	// - Removed letters (Backspace / widening): debounce for 120ms (`SEARCH_WIDEN_DEBOUNCE_SEC`)
	//   when the scope index is large (`len(active_pool) >= 128`) so rapid Backspace keystrokes
	//   never stutter the main thread or overwhelm worker threads!
	can_narrow := !index_updated && !dir_changed && !scope_changed && _last_search_query_len > 0 && len(_search_results) < 2000 && can_narrow_search_query(last_query, query)
	if query_changed && !can_narrow && !dir_changed && !scope_changed && _last_search_query_len > len(query) && len(active_pool) >= 128 {
		now_sec := im.GetTime()
		pending_q := string(_pending_widen_query_buf[:max(0, _pending_widen_query_len)])
		if _pending_widen_query_len < 0 || pending_q != query {
			_pending_widen_query_len = copy(_pending_widen_query_buf[:], query)
			_search_widen_deadline   = now_sec + SEARCH_WIDEN_DEBOUNCE_SEC
			return
		}
		if now_sec < _search_widen_deadline {
			return
		}
	}
	_search_widen_deadline   = 0.0
	_pending_widen_query_len = -1

	var_candidates: []File_Item
	if can_narrow {
		// Snapshot surviving items in temp_allocator before resetting _search_arena
		snap := make([]File_Item, len(_search_results), context.temp_allocator)
		copy(snap, _search_results[:])
		var_candidates = snap
	} else {
		var_candidates = active_pool
	}

	if !_search_arena_init_done {
		mem.dynamic_arena_init(&_search_arena, runtime.default_allocator(), runtime.default_allocator(), 256 * 1024)
		_search_arena_init_done = true
	}
	mem.dynamic_arena_reset(&_search_arena)
	alloc := mem.dynamic_arena_allocator(&_search_arena)

	_search_results = make([dynamic]File_Item, 0, min(len(var_candidates), 2000), alloc)

	// Slice `var_candidates` across worker cores via `engine.job_parallel_for` (or tight single-core loop when < 256)!
	filter_items_parallel(var_candidates, query, &_search_results, _sort_mode)

	_rebuild_matched_ancestor_dirs()

	_last_search_query_len = copy(_last_search_query_buf[:], query)
	_last_search_dir_len = copy(_last_search_dir_buf[:], curr_dir)
	_last_search_scope = _search_scope
	_last_search_sort = _sort_mode
}

@(private = "file")
_folder_has_search_match :: proc(folder_path: string) -> (matches_self: bool, has_matching_child: bool) {
	q := _get_search_query()
	if len(q) == 0 do return false, false

	clean_folder, _ := filepath.clean(folder_path, context.temp_allocator)
	norm_folder, _ := strings.replace_all(clean_folder, "\\", "/", context.temp_allocator)

	base_name := filepath.base(norm_folder)
	if base_name == "." || base_name == ".." || base_name == "" do base_name = "Root"
	matches_self = _fe_matches_filter(base_name, q)

	if norm_folder == "." || norm_folder == ".." || norm_folder == get_workspace_root() {
		has_matching_child = len(_search_results) > 0
		return
	}

	has_matching_child = norm_folder in _matched_ancestor_dirs
	return
}

// Drag-and-Drop Folder Target: allows dropping ASSET_PATH payloads onto any folder
// (Grid cards, List rows, Breadcrumbs, Bookmarks, and Folder Tree nodes) to move files/folders!
@(private = "package")
_accept_folder_drop_target :: proc(target_dir: string) {
	if len(target_dir) == 0 do return
	if _, allowed := fe_detect_root_for_path(target_dir); !allowed do return
	if im.BeginDragDropTarget() {
		if payload := im.AcceptDragDropPayload("ASSET_PATH"); payload != nil && payload.Data != nil && payload.DataSize > 0 {
			dropped_p := strings.trim_right_null(string(([^]u8)(payload.Data)[:payload.DataSize]))
			if len(dropped_p) > 0 {
				moved_any := false
				last_moved := ""
				// If the dropped item is part of a multi-selection, move all selected items together
				if _is_item_selected(dropped_p) && len(_selected_paths) > 1 {
					paths_to_move := make([dynamic]string, 0, len(_selected_paths), context.temp_allocator)
					for sp in _selected_paths {
						append(&paths_to_move, strings.clone(sp, context.temp_allocator))
					}
					for sp in paths_to_move {
						if new_p, ok := move_entry(sp, target_dir); ok {
							moved_any = true
							last_moved = strings.clone(new_p, context.temp_allocator)
							delete(new_p)
						}
					}
				} else {
					if new_p, ok := move_entry(dropped_p, target_dir); ok {
						moved_any = true
						last_moved = strings.clone(new_p, context.temp_allocator)
						delete(new_p)
					}
				}
				if moved_any {
					engine.asset_db_request_refresh()
					_clear_preview_cache()
					_clear_selection()
					_scope_index_dirty = true
					_needs_refresh = true
					if len(last_moved) > 0 {
						fmt.printfln("[File Explorer] Moved -> %s", last_moved)
						if engine.overwatch_hooks_extended() {
							engine.overwatch_record_event(.User_Action, "FileExplorer", fmt.tprintf("Moved item into '%s' (-> %s)", filepath.base(target_dir), filepath.base(last_moved)))
						}
					}
				}
			}
		}
		im.EndDragDropTarget()
	}
}

@(private = "file")
_open_color_picker_for_folder :: proc(folder_key: string) {
	_color_picker_folder_len = copy(_color_picker_folder_buf[:], folder_key)
	existing_col, has_col := editor_visuals.get_folder_color(folder_key)
	if has_col {
		_color_picker_current_col = existing_col
	} else {
		_color_picker_current_col = {0.25, 0.65, 1.0, 1.0}
	}
	_show_color_picker = true
}

// ─────────────────────────────────────────────────────────────
// UNREAL ENGINE STYLE FOLDER COLOR PALETTE SUBMENU
// ─────────────────────────────────────────────────────────────

@(private = "package")
_draw_color_palette_menu :: proc(dir_path: string) {
	folder_key := filepath.base(dir_path)
	if folder_key == "." || folder_key == ".." || folder_key == "" do folder_key = "Root"

	Palette_Color :: struct {
		name: string,
		col:  [4]f32,
	}
	presets := []Palette_Color{
		{"Red",          {0.92, 0.25, 0.25, 1.0}},
		{"Orange",       {0.95, 0.55, 0.15, 1.0}},
		{"Amber / Gold", {0.95, 0.78, 0.12, 1.0}},
		{"Green",        {0.18, 0.80, 0.44, 1.0}},
		{"Emerald",      {0.10, 0.65, 0.45, 1.0}},
		{"Teal",         {0.12, 0.75, 0.82, 1.0}},
		{"Cyan",         {0.20, 0.85, 0.95, 1.0}},
		{"Blue",         {0.25, 0.55, 0.95, 1.0}},
		{"Indigo",       {0.45, 0.45, 0.95, 1.0}},
		{"Purple",       {0.72, 0.40, 0.95, 1.0}},
		{"Pink / Rose",  {0.95, 0.35, 0.65, 1.0}},
		{"Slate / Gray", {0.55, 0.65, 0.75, 1.0}},
	}

	for p in presets {
		im.PushStyleColorImVec4(.Text, p.col)
		// Use ICON_MD_RECORD (solid circle glyph) to eliminate any unicode missing character diamond!
		label := fmt.ctprintf("%s  %s", icons.ICON_MD_RECORD, p.name)
		if im.MenuItem(label) {
			editor_visuals.set_folder_color(folder_key, p.col)
		}
		im.PopStyleColor()
	}

	im.Separator()

	if im.MenuItem(fmt.ctprintf("%s  Custom Color...", icons.ICON_MD_PALETTE)) {
		_open_color_picker_for_folder(folder_key)
	}

	if im.MenuItem(fmt.ctprintf("%s  Reset to Default Color", icons.ICON_MD_REFRESH)) {
		editor_visuals.clear_folder_color(folder_key)
	}
}

@(private = "file")
_draw_folder_dropdown_menu :: proc(dir_path: string, label: string) {
	im.PushFontFloat(nil, im.GetStyle().FontSizeBase)
	defer im.PopFont()
	im.TextColoredUnformatted({0.3, 0.75, 1.0, 1.0}, fmt.ctprintf("%s  %s", icons.ICON_MD_FOLDER, label))
	im.Separator()

	if im.MenuItem(fmt.ctprintf("%s  Open Folder", icons.ICON_MD_FOLDER_OPEN)) {
		_navigate_to(dir_path)
	}
	if im.MenuItem(fmt.ctprintf("%s  Show in %s", icons.ICON_MD_FOLDER_OPEN, get_os_explorer_name())) {
		reveal_in_os(dir_path)
	}

	im.Separator()

	// Unreal style Set Color submenu
	if im.BeginMenu(fmt.ctprintf("%s  Set Color", icons.ICON_MD_PALETTE)) {
		_draw_color_palette_menu(dir_path)
		im.EndMenu()
	}

	// Pin or Unpin from Quick Access
	is_pinned := is_bookmark(dir_path)
	if is_pinned {
		if im.MenuItem(fmt.ctprintf("%s  Unpin from Quick Access", icons.ICON_MD_CLOSE)) {
			remove_bookmark(dir_path)
		}
	} else {
		if im.MenuItem(fmt.ctprintf("%s  Pin to Quick Access", icons.ICON_MD_ADD)) {
			add_bookmark(label, dir_path)
		}
	}

	im.Separator()

	_draw_create_asset_menu_items(dir_path, navigate_before = true, include_more = false)

	ws_root := get_workspace_root()
	if dir_path != ws_root && dir_path != "." && dir_path != ".." {
		im.Separator()
		if im.MenuItem(fmt.ctprintf("%s  Delete Folder... (Del)", icons.ICON_MD_DELETE)) {
			_open_delete_modal_for_path(dir_path, label)
		}
	}
}

@(private = "package")
_create_new_material_in_dir :: proc(dir_path: string) {
	clean_d, _ := filepath.clean(dir_path, context.temp_allocator)
	norm_d, _ := strings.replace_all(clean_d, "\\", "/", context.temp_allocator)
	if len(norm_d) == 0 || norm_d == "." {
		_ = os.make_directory("assets")
		_ = os.make_directory("assets/materials")
		norm_d = "assets/materials"
	}
	if !engine.path_is_writable_in_active_project(norm_d) {
		return
	}
	mat_path := fmt.tprintf("%s/New_Material.mat", norm_d)
	suffix := 1
	for os.exists(mat_path) && suffix < 1000 {
		mat_path = fmt.tprintf("%s/New_Material_%d.mat", norm_d, suffix)
		suffix += 1
	}
	if os.exists(mat_path) || !engine.path_is_writable_in_active_project(mat_path) do return
	new_mat: engine.Material
	engine.reset_Material(&new_mat)
	if engine.material_save_to_file(mat_path, new_mat) {
		engine.asset_db_request_refresh()
		_defer_refresh_and_select(mat_path)
		_show_inspector_pane = true
		mat_studio.connect_material_editor_to_path(mat_path)
	}
}

// ─────────────────────────────────────────────────────────────
// DIALOGS & MODALS
// ─────────────────────────────────────────────────────────────
@(private = "file")
_draw_view_and_zoom_controls :: proc(btn_sz: f32) {
	p := thm.palette()
	io := im.GetIO()
	grid_active := _is_grid_mode()

	// 1. Segmented [Grid | List] Toggle
	if widgets.icon_button(icons.ICON_MD_GRID_VIEW, "##ViewModeGrid", "Grid / Tile View", active = grid_active, size = btn_sz) {
		_set_grid_mode(true)
	}
	im.SameLine(0, 2)
	if widgets.icon_button(icons.ICON_MD_LIST_ALT, "##ViewModeList", "Details / List View", active = !grid_active, size = btn_sz) {
		_set_grid_mode(false)
	}

	// Subtle vertical hairline divider
	im.SameLine(0, 7)
	div_pos := im.GetCursorScreenPos()
	im.DrawList_AddLine(
		im.GetWindowDrawList(),
		{div_pos.x, div_pos.y + 3.0},
		{div_pos.x, div_pos.y + btn_sz - 3.0},
		im.GetColorU32ImVec4(p.border_subtle),
		1.0,
	)
	im.Dummy({1.0, btn_sz})

	// 2. Zoom Out [-]
	im.SameLine(0, 7)
	out_tip: cstring = "Reduce Tile Size (Ctrl + MouseWheel Down / Ctrl + -)" if grid_active else "Reduce Row Density (Ctrl + MouseWheel Down / Ctrl + -)"
	if widgets.ghost_icon_button(icons.ICON_MD_REMOVE, "##ZoomStepOut", out_tip, size = btn_sz) {
		_explorer_step_zoom(-1.0)
	}

	// 3. Clean Wide Smooth Slider (empty track format -> zero grab/text overlap)
	im.SameLine(0, 4)
	slider_w: f32 = 132.0
	im.SetNextItemWidth(slider_w)
	im.PushStyleColorImVec4(.FrameBg, p.bg_recessed)
	im.PushStyleColorImVec4(.FrameBgHovered, p.bg_hover)
	im.PushStyleColorImVec4(.FrameBgActive, p.bg_active)
	im.PushStyleColorImVec4(.SliderGrab, p.accent)
	im.PushStyleColorImVec4(.SliderGrabActive, p.accent_hover)
	im.PushStyleVar(.FrameRounding, 4.0)
	im.PushStyleVar(.GrabRounding, 4.0)
	im.PushStyleVar(.GrabMinSize, 10.0)

	def_t: f32
	if grid_active {
		sz := _current_card_size()
		if im.SliderFloat("##ExplorerCardSizeSlider", &sz, CARD_SIZE_MIN, CARD_SIZE_MAX, "") {
			_set_card_size(sz)
		}
		def_t = (CARD_SIZE_DEFAULT - CARD_SIZE_MIN) / (CARD_SIZE_MAX - CARD_SIZE_MIN)
	} else {
		pct := _current_list_scale() * 100.0
		if im.SliderFloat("##ExplorerListZoomSlider", &pct, LIST_SCALE_MIN * 100.0, LIST_SCALE_MAX * 100.0, "") {
			_set_list_scale(pct / 100.0)
		}
		def_t = (LIST_SCALE_DEFAULT - LIST_SCALE_MIN) / (LIST_SCALE_MAX - LIST_SCALE_MIN)
	}

	s_min := im.GetItemRectMin()
	s_max := im.GetItemRectMax()
	if im.IsItemHovered() && io.MouseWheel != 0 && !io.KeyCtrl {
		_explorer_step_zoom(io.MouseWheel)
		io.MouseWheel = 0
	}
	if grid_active {
		widgets.tooltip(fmt.ctprintf("Tile Size: %.0f px  (Range: %.0fpx - %.0fpx)\nCtrl + MouseWheel anywhere in Explorer to zoom\nCtrl + = / - / 0 shortcuts", _current_card_size(), CARD_SIZE_MIN, CARD_SIZE_MAX))
	} else {
		widgets.tooltip(fmt.ctprintf("List Density: %.0f%%  (Range: %.0f%% - %.0f%%)\nCtrl + MouseWheel anywhere in Explorer to zoom\nCtrl + = / - / 0 shortcuts", math.round(_current_list_scale() * 100.0), LIST_SCALE_MIN * 100.0, LIST_SCALE_MAX * 100.0))
	}

	im.PopStyleVar(3)
	im.PopStyleColor(5)

	// Subtle default-snap tick mark above/below track center
	tick_x := s_min.x + 5.0 + def_t * max(1.0, (s_max.x - s_min.x) - 10.0)
	im.DrawList_AddLine(
		im.GetWindowDrawList(),
		{tick_x, s_max.y - 3.0},
		{tick_x, s_max.y},
		im.GetColorU32ImVec4(p.text_muted),
		1.0,
	)

	// 4. Zoom In [+]
	im.SameLine(0, 4)
	in_tip: cstring = "Enlarge Tile Size (Ctrl + MouseWheel Up / Ctrl + +)" if grid_active else "Increase Row Density (Ctrl + MouseWheel Up / Ctrl + +)"
	if widgets.ghost_icon_button(icons.ICON_MD_ADD, "##ZoomStepIn", in_tip, size = btn_sz) {
		_explorer_step_zoom(1.0)
	}

	// 5. Fixed-Width Clickable Readout & View/Size Presets Pill (Left-click: Presets, Right/Middle-click: Reset)
	im.SameLine(0, 4)
	readout_lbl: cstring
	if grid_active {
		readout_lbl = fmt.ctprintf("%.0fpx##ZoomReadoutBtn", _current_card_size())
	} else {
		readout_lbl = fmt.ctprintf("%.0f%%##ZoomReadoutBtn", math.round(_current_list_scale() * 100.0))
	}
	im.PushStyleColorImVec4(.Button, p.bg_elevated)
	im.PushStyleColorImVec4(.ButtonHovered, p.bg_hover)
	im.PushStyleColorImVec4(.Border, p.border_subtle)
	im.PushStyleVar(.FrameBorderSize, 1.0)
	if im.Button(readout_lbl, {58.0, btn_sz}) {
		im.OpenPopup("##ExplorerZoomPresetsPopup", {})
	}
	if im.IsItemHovered() && (im.IsMouseClicked(.Right) || im.IsMouseClicked(.Middle)) {
		_explorer_reset_zoom()
	}
	widgets.tooltip("Click: Size & View Presets\nRight-Click: Reset to Default (Ctrl+0)\nCtrl + MouseWheel: Smooth Zoom")
	im.PopStyleVar()
	im.PopStyleColor(3)

	if im.BeginPopup("##ExplorerZoomPresetsPopup") {
		widgets.popup_header(icons.ICON_MD_ZOOM_IN, "View & Size Presets", p.accent)
		curr_px := _current_card_size()
		Grid_Preset :: struct {
			label: cstring,
			px:    f32,
		}
		grid_presets := [6]Grid_Preset{
			{"Compact Icons (48px)",           48.0},
			{"Small Tiles (68px)",             68.0},
			{"Medium Cards - Default (104px)", CARD_SIZE_DEFAULT},
			{"Large Cards (152px)",            152.0},
			{"Extra Large Previews (208px)",   208.0},
			{"Jumbo Showcase (256px)",         256.0},
		}
		for gp in grid_presets {
			is_curr := grid_active && abs(curr_px - gp.px) < 1.0
			if im.MenuItem(gp.label, nil, is_curr) {
				_set_grid_mode(true)
				_set_card_size(gp.px)
			}
		}

		im.Separator()
		curr_sc := _current_list_scale()
		List_Preset :: struct {
			label: cstring,
			scale: f32,
		}
		list_presets := [4]List_Preset{
			{"Details List - Compact (85%)",      0.85},
			{"Details List - Standard (100%)",    LIST_SCALE_DEFAULT},
			{"Details List - Comfortable (125%)", 1.25},
			{"Details List - Large (150%)",       1.50},
		}
		for lp in list_presets {
			is_curr := !grid_active && abs(curr_sc - lp.scale) < 0.03
			if im.MenuItem(lp.label, nil, is_curr) {
				_set_grid_mode(false)
				_set_list_scale(lp.scale)
			}
		}

		im.Separator()
		if im.MenuItem("Reset Current View Zoom", "Ctrl+0") {
			_explorer_reset_zoom()
		}
		im.EndPopup()
	}
}

@(private = "package")
_draw_toolbar :: proc() {
	bp := thm.palette()
	eng_col := bp.status_warning
	proj_col := bp.accent

	// 0. Explicit Two-Root Switcher: [ Project | Engine ]
	if engine.has_active_project() {
		proj_active := _active_root == .Project
		eng_active  := _active_root == .Engine

		im.PushStyleColorImVec4(.Button, proj_active ? thm.with_alpha(proj_col, 0.24) : bp.bg_elevated)
		im.PushStyleColorImVec4(.ButtonHovered, thm.with_alpha(proj_col, 0.32))
		im.PushStyleColorImVec4(.Border, proj_active ? proj_col : bp.border_subtle)
		im.PushStyleColorImVec4(.Text, proj_active ? proj_col : bp.text_secondary)
		im.PushStyleVar(.FrameBorderSize, 1.0)
		if im.Button(fmt.ctprintf("%s Project##RootSwProj", icons.ICON_MD_FOLDER)) {
			_switch_root(.Project)
		}
		im.PopStyleVar()
		im.PopStyleColor(4)
		widgets.tooltip(fmt.ctprintf("Project Files (%s)\nSwitch to your game project folder", engine.active_project_name()))

		im.SameLine(0, 2)
		im.PushStyleColorImVec4(.Button, eng_active ? thm.with_alpha(eng_col, 0.24) : bp.bg_elevated)
		im.PushStyleColorImVec4(.ButtonHovered, thm.with_alpha(eng_col, 0.32))
		im.PushStyleColorImVec4(.Border, eng_active ? eng_col : bp.border_subtle)
		im.PushStyleColorImVec4(.Text, eng_active ? eng_col : bp.text_secondary)
		im.PushStyleVar(.FrameBorderSize, 1.0)
		if im.Button(fmt.ctprintf("%s Engine##RootSwEng", icons.ICON_MD_BUILD)) {
			_switch_root(.Engine)
		}
		im.PopStyleVar()
		im.PopStyleColor(4)
		widgets.tooltip("Engine Files (Haati_Engine)\nBrowse & edit Haati engine core, shaders, and built-in plugins")

		im.SameLine(0, 10)
	} else {
		im.PushStyleColorImVec4(.Button, thm.with_alpha(eng_col, 0.20))
		im.PushStyleColorImVec4(.Border, eng_col)
		im.PushStyleColorImVec4(.Text, eng_col)
		im.PushStyleVar(.FrameBorderSize, 1.0)
		_ = im.Button(fmt.ctprintf("%s Engine##RootOnlyEng", icons.ICON_MD_BUILD))
		im.PopStyleVar()
		im.PopStyleColor(3)
		widgets.tooltip("Engine Files (Haati_Engine)")
		im.SameLine(0, 10)
	}

	// 1. Navigation Buttons (Back, Forward, Up, Refresh)
	back_disabled := _history_idx <= 0
	if back_disabled {
		im.BeginDisabled()
	}
	if im.Button(icons.ICON_MD_CHEVRON_LEFT) {
		_nav_back()
	}
	if back_disabled {
		im.EndDisabled()
	}
	widgets.tooltip("Back")

	im.SameLine(0, 4)
	fwd_disabled := _history_idx < 0 || _history_idx >= _history_count - 1
	if fwd_disabled {
		im.BeginDisabled()
	}
	if im.Button(icons.ICON_MD_CHEVRON_RIGHT) {
		_nav_forward()
	}
	if fwd_disabled {
		im.EndDisabled()
	}
	widgets.tooltip("Forward")

	im.SameLine(0, 4)
	up_disabled := _is_at_active_root()
	if up_disabled {
		im.BeginDisabled()
	}
	if im.Button(icons.ICON_MD_EXPAND_LESS) {
		_nav_up()
	}
	if up_disabled {
		im.EndDisabled()
	}
	widgets.tooltip(up_disabled ? "At Root Boundary (cannot climb above root)" : "Up to Parent Folder", im.HoveredFlags_AllowWhenDisabled)

	im.SameLine(0, 4)
	if im.Button(icons.ICON_MD_REFRESH) {
		_needs_refresh = true
	}
	widgets.tooltip("Refresh Folder")

	// 2. Virtual Sandboxed Breadcrumbs Bar (Never leaks C:/Users/.../Desktop!)
	im.SameLine(0, 10)
	root_dir := _get_active_root_dir(context.temp_allocator)
	root_lbl := _get_active_root_label(context.temp_allocator)
	crumbs := fe_virtual_breadcrumbs(_get_current_dir(), root_dir, root_lbl, context.temp_allocator)
	root_accent := _active_root == .Engine ? eng_col : proj_col

	for crumb, idx in crumbs {
		if idx > 0 {
			im.SameLine(0, 2)
			im.TextDisabled("/")
			im.SameLine(0, 2)
		}
		is_root_crumb := idx == 0
		if is_root_crumb {
			im.PushStyleColorImVec4(.Button, thm.with_alpha(root_accent, 0.20))
			im.PushStyleColorImVec4(.ButtonHovered, thm.with_alpha(root_accent, 0.34))
			im.PushStyleColorImVec4(.Text, root_accent)
		} else {
			im.PushStyleColorImVec4(.Button, thm.with_alpha(bp.bg_elevated, 0.80))
			im.PushStyleColorImVec4(.ButtonHovered, bp.bg_hover)
			im.PushStyleColorImVec4(.Text, bp.text_primary)
		}

		btn_id := fmt.ctprintf("%s##Crumb_%d", crumb.label, idx)
		if im.Button(btn_id) {
			_navigate_to(crumb.disk_path)
		}
		im.PopStyleColor(3)
		if im.BeginPopupContextItem(fmt.ctprintf("##CrumbCtx_%d", idx)) {
			if im.MenuItem(fmt.ctprintf("%s  Open Folder", icons.ICON_MD_FOLDER_OPEN)) {
				_navigate_to(crumb.disk_path)
			}
			if im.MenuItem(fmt.ctprintf("%s  Show in %s", icons.ICON_MD_FOLDER_OPEN, get_os_explorer_name())) {
				reveal_in_os(crumb.disk_path)
			}
			if im.MenuItem(fmt.ctprintf("%s  Copy Path", icons.ICON_MD_LINK)) {
				im.SetClipboardText(strings.clone_to_cstring(crumb.disk_path, context.temp_allocator))
			}
			im.EndPopup()
		}
		_accept_folder_drop_target(crumb.disk_path)
	}

	// 3. Right-Aligned Workspace Actions: [+ Add / Create], [Preview], [Open in OS]
	p := thm.palette()
	st := im.GetStyle()
	btn_sz := im.GetFrameHeight()
	add_btn_lbl := fmt.ctprintf("%s  Add / Create  %s", icons.ICON_MD_ADD, icons.ICON_MD_EXPAND_MORE)
	prev_btn_lbl := fmt.ctprintf("%s Preview", icons.ICON_MD_VISIBILITY)
	add_btn_w := im.CalcTextSize(add_btn_lbl).x + st.FramePadding.x * 2.0
	prev_btn_w := im.CalcTextSize(prev_btn_lbl).x + st.FramePadding.x * 2.0
	right_row1_w := add_btn_w + 6.0 + prev_btn_w + 6.0 + btn_sz

	im.SameLine(0, 12)
	avail_x := im.GetContentRegionAvail().x
	if avail_x > right_row1_w + 4.0 {
		im.SetCursorPosX(im.GetCursorPosX() + avail_x - right_row1_w)
	}

	// [+ Add / Create] Menu Button (clean Antigravity primary tonal pill)
	im.PushStyleColorImVec4(.Button, p.accent_soft)
	im.PushStyleColorImVec4(.ButtonHovered, thm.with_alpha(p.accent, 0.26))
	im.PushStyleColorImVec4(.Border, thm.with_alpha(p.accent, 0.55))
	im.PushStyleVar(.FrameBorderSize, 1.0)
	if im.Button(add_btn_lbl) {
		im.OpenPopup("##ToolbarAddMenu", {})
	}
	im.PopStyleVar()
	im.PopStyleColor(3)

	if im.BeginPopup("##ToolbarAddMenu") {
		_draw_create_asset_menu_items(_get_current_dir(), navigate_before = false, include_more = true)
		im.Separator()
		if im.MenuItem(fmt.ctprintf("%s  Open in %s", icons.ICON_MD_FOLDER_OPEN, get_os_explorer_name())) {
			reveal_in_os(_get_current_dir())
		}
		im.EndPopup()
	}

	// Toggle Right-Side Live Asset Preview Inspector Pane
	im.SameLine(0, 6)
	if _show_inspector_pane {
		im.PushStyleColorImVec4(.Button, p.accent_soft)
		im.PushStyleColorImVec4(.Text, p.is_light ? p.accent : p.text_primary)
	} else {
		im.PushStyleColorImVec4(.Button, p.bg_elevated)
		im.PushStyleColorImVec4(.Text, p.text_secondary)
	}
	if im.Button(prev_btn_lbl) {
		_show_inspector_pane = !_show_inspector_pane
	}
	im.PopStyleColor(2)
	widgets.tooltip("Toggle Live Asset Preview & Metadata Inspector Pane")

	// Reveal in OS button
	im.SameLine(0, 6)
	if widgets.icon_button(icons.ICON_MD_FOLDER_OPEN, "##ExplorerOpenOS", fmt.ctprintf("Show Current Folder in %s", get_os_explorer_name()), size = btn_sz) {
		reveal_in_os(_get_current_dir())
	}

	// Row 2: Search + Scope + Sort (Left)  |  View Mode + Zoom Bar (Right)
	im.Spacing()
	zoom_strip_w := btn_sz * 4.0 + 132.0 + 58.0 + 31.0
	avail_row2 := im.GetContentRegionAvail().x
	search_w := clamp(avail_row2 - zoom_strip_w - 190.0, 140.0, 260.0)
	_ = widgets.search_bar(_search_buf[:], widgets.Search_Bar_Opts{
		id            = "##ExplorerSearch",
		hint          = "Search files & folders...",
		mode          = .Toolbar,
		width         = search_w,
		clear_tooltip = "Clear Search",
	})

	// Search Scope Toggle (Folder+ | Here | Active Root | Both Roots)
	im.SameLine(0, 6)
	active_root_scope_lbl := _active_root == .Engine ? "Engine" : "Project"
	switch _search_scope {
	case .Active_Folder_Recursive:
		im.PushStyleColorImVec4(.Text, p.status_warning)
		if im.SmallButton(fmt.ctprintf("%s Folder+", icons.ICON_MD_FOLDER)) {
			_search_scope = .Active_Folder_Flat
		}
		im.PopStyleColor()
		widgets.tooltip("Search Scope: Active Folder + Subfolders (Fast, Multi-Core)\nLeft-Click to cycle: Folder+ -> Here -> Active Root -> Both\nRight-Click to select scope")
	case .Active_Folder_Flat:
		im.PushStyleColorImVec4(.Text, p.status_success)
		if im.SmallButton(fmt.ctprintf("%s Here", icons.ICON_MD_FOLDER_OPEN)) {
			_search_scope = .All_Project
		}
		im.PopStyleColor()
		widgets.tooltip("Search Scope: Active Folder Only (No Subfolders)\nLeft-Click to cycle: Folder+ -> Here -> Active Root -> Both\nRight-Click to select scope")
	case .All_Project:
		im.PushStyleColorImVec4(.Text, _active_root == .Engine ? p.status_warning : p.accent)
		if im.SmallButton(fmt.ctprintf("%s %s", icons.ICON_MD_SEARCH, active_root_scope_lbl)) {
			_search_scope = .All_Both_Roots if engine.has_active_project() else .Active_Folder_Recursive
		}
		im.PopStyleColor()
		widgets.tooltip(fmt.ctprintf("Search Scope: Entire %s Root (Excludes library/builds)\nLeft-Click to cycle  •  Right-Click to select scope", active_root_scope_lbl))
	case .All_Both_Roots:
		im.PushStyleColorImVec4(.Text, p.status_info)
		if im.SmallButton(fmt.ctprintf("%s Both", icons.ICON_MD_SEARCH)) {
			_search_scope = .Active_Folder_Recursive
		}
		im.PopStyleColor()
		widgets.tooltip("Search Scope: BOTH Project & Engine Roots\nLeft-Click to cycle  •  Right-Click to select scope")
	}
	if im.BeginPopupContextItem("##SearchScopePopup") {
		if im.MenuItem("Active Folder + Subfolders (Default)", nil, _search_scope == .Active_Folder_Recursive) {
			_search_scope = .Active_Folder_Recursive
		}
		if im.MenuItem("Active Folder Only (Flat)", nil, _search_scope == .Active_Folder_Flat) {
			_search_scope = .Active_Folder_Flat
		}
		if im.MenuItem(fmt.ctprintf("Entire %s Root", active_root_scope_lbl), nil, _search_scope == .All_Project) {
			_search_scope = .All_Project
		}
		if engine.has_active_project() {
			if im.MenuItem("Both Roots (Project + Engine)", nil, _search_scope == .All_Both_Roots) {
				_search_scope = .All_Both_Roots
			}
		}
		im.EndPopup()
	}

	// Sort Mode Selector Button & Popup
	im.SameLine(0, 6)
	sort_label: cstring = "A-Z"
	switch _sort_mode {
	case .Name_Asc:      sort_label = "Name A-Z"
	case .Name_Desc:     sort_label = "Name Z-A"
	case .Date_Newest:   sort_label = "Newest"
	case .Date_Oldest:   sort_label = "Oldest"
	case .Size_Largest:  sort_label = "Largest"
	case .Size_Smallest: sort_label = "Smallest"
	case .Type_Asc:      sort_label = "Type"
	}
	if im.SmallButton(fmt.ctprintf("Sort: %s %s##SortBtn", sort_label, icons.ICON_MD_EXPAND_MORE)) {
		im.OpenPopup("##ExplorerSortMenu", {})
	}
	widgets.tooltip("Sort Files & Folders (Folders always stay grouped at top)")
	if im.BeginPopup("##ExplorerSortMenu") {
		Sort_Option :: struct {
			mode:  Sort_Mode,
			label: cstring,
		}
		sort_opts := [7]Sort_Option{
			{.Name_Asc,      "Name (A -> Z)"},
			{.Name_Desc,     "Name (Z -> A)"},
			{.Date_Newest,   "Date Modified (Newest First)"},
			{.Date_Oldest,   "Date Modified (Oldest First)"},
			{.Size_Largest,  "File Size (Largest First)"},
			{.Size_Smallest, "File Size (Smallest First)"},
			{.Type_Asc,      "Asset Type / Extension"},
		}
		for opt in sort_opts {
			if im.MenuItem(opt.label, nil, _sort_mode == opt.mode) {
				_sort_mode = opt.mode
				sort_file_items(_items[:], _sort_mode)
			}
		}
		im.EndPopup()
	}

	// Studio View Mode & Zoom Control Bar (right-aligned when space permits; wraps cleanly otherwise)
	if im.GetContentRegionAvail().x >= zoom_strip_w + 16.0 {
		im.SameLine(0, 12)
		im.SetCursorPosX(im.GetCursorPosX() + im.GetContentRegionAvail().x - zoom_strip_w)
	} else {
		im.Spacing()
	}
	_draw_view_and_zoom_controls(btn_sz)

	// Category Filter Chips Bar (Clean Antigravity Tonal Pills)
	im.Spacing()
	Category_Chip :: struct {
		filter: Explorer_Category_Filter,
		label:  cstring,
		col:    [4]f32,
	}
	chips := [8]Category_Chip{
		{.All,       "All",       {0.48, 0.66, 0.97, 1.0}},
		{.Folders,   "Folders",   {0.94, 0.74, 0.28, 1.0}},
		{.Meshes,    "3D Meshes", {0.30, 0.78, 0.56, 1.0}},
		{.Textures,  "Textures",  {0.92, 0.48, 0.66, 1.0}},
		{.Materials, "Materials", {0.94, 0.60, 0.26, 1.0}},
		{.Audio,     "Audio",     {0.28, 0.80, 0.74, 1.0}},
		{.Scenes,    "Levels",    {0.72, 0.52, 0.98, 1.0}},
		{.Scripts,   "Scripts",   {0.42, 0.70, 0.98, 1.0}},
	}
	for chip, ci in chips {
		if ci > 0 do im.SameLine(0, 5)
		is_active := _category_filter == chip.filter
		chip_fg := thm.adapt_badge_color(chip.col)
		if is_active {
			im.PushStyleColorImVec4(.Button, thm.with_alpha(chip_fg, p.is_light ? 0.14 : 0.20))
			im.PushStyleColorImVec4(.ButtonHovered, thm.with_alpha(chip_fg, p.is_light ? 0.22 : 0.28))
			im.PushStyleColorImVec4(.Border, thm.with_alpha(chip_fg, 0.65))
			im.PushStyleColorImVec4(.Text, chip_fg)
			im.PushStyleVar(.FrameBorderSize, 1.0)
		} else {
			im.PushStyleColorImVec4(.Button, p.bg_elevated)
			im.PushStyleColorImVec4(.ButtonHovered, p.bg_hover)
			im.PushStyleColorImVec4(.Border, p.border_subtle)
			im.PushStyleColorImVec4(.Text, p.text_secondary)
			im.PushStyleVar(.FrameBorderSize, 1.0)
		}
		if im.SmallButton(chip.label) {
			if _category_filter == chip.filter && chip.filter != .All {
				_category_filter = .All
			} else {
				_category_filter = chip.filter
			}
		}
		im.PopStyleVar()
		im.PopStyleColor(4)
	}

	im.Separator()
}

// ─────────────────────────────────────────────────────────────
// LEFT PANE: QUICK ACCESS BOOKMARKS & DIRECTORY TREE
// ─────────────────────────────────────────────────────────────

@(private = "file")
_qa_standalone_engine_collapsed: bool = false

@(private = "package")
_draw_left_pane :: proc() {
	p := thm.palette()
	base_font_px := im.GetStyle().FontSizeBase
	tree_sc := _current_tree_scale()
	im.PushFontFloat(nil, base_font_px * tree_sc)
	defer im.PopFont()
	im.PushStyleVar(.IndentSpacing, 18.0 * tree_sc)
	defer im.PopStyleVar()

	// ── 1. QUICK ACCESS HEADER & ROOT-GROUPED ITEMS ──
	im.TextColored(p.text_muted, "Quick Access")
	im.Separator()

	current_dir := _get_current_dir()
	curr_canon := fe_lexical_canon_path(current_dir, context.temp_allocator)
	bookmarks := get_bookmarks()
	avail_w := im.GetContentRegionAvail().x
	btn_w: f32 = 22.0 * tree_sc

	draw_bm_group := proc(bms: []Bookmark, want_root: Explorer_Root_Kind, hdr: cstring, hdr_col: im.Vec4, collapsed: ^bool, curr_canon: string, avail_w, btn_w: f32, p: thm.Theme_Palette) {
		count := 0
		for bm in bms {
			if bm.root == want_root do count += 1
		}
		if count == 0 do return

		// Collapsible section header (`▾ PROJECT` / `▸ ENGINE (6)`) with subtle hover tint
		is_open := collapsed == nil || !collapsed^
		chev := is_open ? icons.ICON_MD_EXPAND_MORE : icons.ICON_MD_CHEVRON_RIGHT
		hdr_lbl := is_open \
			? fmt.ctprintf("%s %s##qa_grp_%d", chev, hdr, int(want_root)) \
			: fmt.ctprintf("%s %s (%d)##qa_grp_%d", chev, hdr, count, int(want_root))
		im.PushStyleColorImVec4(.Header, {0, 0, 0, 0})
		im.PushStyleColorImVec4(.HeaderHovered, p.bg_hover)
		im.PushStyleColorImVec4(.HeaderActive, thm.with_alpha(hdr_col, 0.18))
		im.PushStyleColorImVec4(.Text, hdr_col)
		if im.Selectable(hdr_lbl, false, {}, im.Vec2{avail_w, 0}) && collapsed != nil {
			collapsed^ = !collapsed^
			_ = engine.project_settings_save("File Explorer", &settings, typeid_of(File_Explorer_Settings))
		}
		im.PopStyleColor(4)
		widgets.tooltip(is_open ? "Click to collapse section" : "Click to expand section")

		if !is_open {
			im.Spacing()
			return
		}

		for bm, idx in bms {
			if bm.root != want_root do continue
			im.PushIDInt(i32(idx))
			bm_clean, _ := filepath.clean(bm.path, context.temp_allocator)
			bm_norm, _ := strings.replace_all(bm_clean, "\\", "/", context.temp_allocator)
			is_active := curr_canon == fe_lexical_canon_path(bm_norm, context.temp_allocator)

			folder_key := filepath.base(bm_norm)
			if folder_key == "." || folder_key == ".." || folder_key == "" do folder_key = "Root"
			fcol, has_fcol := editor_visuals.get_folder_color(folder_key)
			row_col := has_fcol ? thm.adapt_badge_color(fcol) : (is_active ? hdr_col : p.text_secondary)

			label_w := max(40.0, avail_w - btn_w - 6.0)
			im.PushStyleColorImVec4(.Text, row_col)
			selected := im.Selectable(fmt.ctprintf("%s  %s##BmSelect", bm.icon, bm.label), is_active, {}, im.Vec2{label_w, 0})
			im.PopStyleColor()

			_accept_folder_drop_target(bm_norm)
			if selected || im.IsItemClicked(.Left) {
				_navigate_to(bm.path)
			}
			if im.BeginPopupContextItem("##BmFolderCtx") {
				_draw_folder_dropdown_menu(bm.path, bm.label)
				im.EndPopup()
			}
			im.SameLine(0, 4)
			im.PushStyleColorImVec4(.Button, {0, 0, 0, 0})
			im.PushStyleColorImVec4(.ButtonHovered, p.bg_hover)
			im.PushStyleColorImVec4(.Text, p.text_muted)
			if im.SmallButton(fmt.ctprintf("%s##BmMenuBtn", icons.ICON_MD_MORE_HORIZ)) {
				im.OpenPopup("##BmFolderMenu")
			}
			im.PopStyleColor(3)
			widgets.tooltip("Folder Options & Colors (Left-Click)")
			if im.BeginPopup("##BmFolderMenu") {
				_draw_folder_dropdown_menu(bm.path, bm.label)
				im.EndPopup()
			}
			im.PopID()
		}
		im.Spacing()
	}

	if engine.has_active_project() {
		draw_bm_group(bookmarks, .Project, "PROJECT", p.accent, &settings.qa_project_collapsed, curr_canon, avail_w, btn_w, p)
		draw_bm_group(bookmarks, .Engine, "ENGINE", p.status_warning, &settings.qa_engine_collapsed, curr_canon, avail_w, btn_w, p)
	} else {
		// In standalone engine-only mode (no external game project), keep Engine Quick Access expanded by default
		draw_bm_group(bookmarks, .Engine, "ENGINE", p.status_warning, &_qa_standalone_engine_collapsed, curr_canon, avail_w, btn_w, p)
	}

	im.Spacing()

	// ── 2. ACTIVE-ROOT FOLDER DIRECTORY TREE ──
	tree_hdr_col := _active_root == .Engine ? p.status_warning : p.accent
	tree_hdr_lbl := _active_root == .Engine ? cstring("Engine Directory") : cstring("Project Directory")
	im.TextColoredUnformatted(tree_hdr_col, tree_hdr_lbl)
	if tree_sc != TREE_SCALE_DEFAULT {
		im.SameLine()
		im.PushFontFloat(nil, base_font_px)
		if im.SmallButton(fmt.ctprintf("%.0f%%##TreeZoomReset", math.round(tree_sc * 100.0))) {
			_set_tree_scale(TREE_SCALE_DEFAULT)
		}
		widgets.tooltip("Folder Tree Zoom (Ctrl + MouseWheel over left pane)\nClick to reset to 100%%")
		im.PopFont()
	}
	im.Separator()

	active_tree_root := _get_active_root_dir(context.temp_allocator)
	active_tree_lbl := _get_active_root_label(context.temp_allocator)
	_draw_folder_tree_node(active_tree_root, active_tree_lbl, depth = 0)
	if _tree_reveal_frames > 0 do _tree_reveal_frames -= 1
	if _tree_scroll_frames > 0 do _tree_scroll_frames -= 1
}

@(private = "file")
_is_path_ancestor :: proc(ancestor: string, descendant: string) -> bool {
	if len(ancestor) == 0 || len(descendant) == 0 do return false
	anc := fe_lexical_canon_path(ancestor, context.temp_allocator)
	desc := fe_lexical_canon_path(descendant, context.temp_allocator)
	if anc == "" || desc == "" || anc == desc do return false
	if strings.has_suffix(anc, "/") {
		return strings.has_prefix(desc, anc)
	}
	return len(desc) > len(anc) && strings.has_prefix(desc, anc) && desc[len(anc)] == '/'
}

@(private = "file")
_draw_folder_tree_node :: proc(dir_path: string, label: string, depth: int, ancestors: ^map[string]bool = nil) {
	if depth > 12 do return // Safety recursion limit

	clean_dir, _ := filepath.clean(dir_path, context.temp_allocator)
	norm_dir, _ := strings.replace_all(clean_dir, "\\", "/", context.temp_allocator)

	// In-memory lexical cycle guard (subdirs are already root-validated on async scan;
	// zero per-frame NTFS CreateFileW/GetFinalPathNameByHandleW syscalls!).
	local_anc: map[string]bool
	anc_map := ancestors
	if anc_map == nil {
		local_anc = make(map[string]bool, 16, context.temp_allocator)
		anc_map = &local_anc
	}
	canon_k := fe_lexical_canon_path(norm_dir, context.temp_allocator)
	if canon_k != "" && anc_map^[canon_k] do return
	if canon_k != "" do anc_map^[canon_k] = true
	defer if canon_k != "" do delete_key(anc_map, canon_k)
	curr_dir := _get_current_dir()
	is_selected := fe_lexical_canon_path(curr_dir, context.temp_allocator) == canon_k
	is_ancestor := _is_path_ancestor(norm_dir, curr_dir)

	q := _get_search_query()
	has_query := len(q) > 0

	matches_self := false
	has_child_match := false
	if has_query {
		matches_self, has_child_match = _folder_has_search_match(norm_dir)
		// Only prune/auto-open the full workspace tree when searching Entire Root or Both Roots;
		// when searching the Active Folder, keep the tree stable and only auto-open within the active folder!
		if _search_scope == .All_Project || _search_scope == .All_Both_Roots {
			if depth > 0 && !matches_self && !has_child_match {
				return
			}
			if has_child_match {
				im.SetNextItemOpen(true, .Always)
			}
		} else if (is_selected || _is_path_ancestor(curr_dir, norm_dir)) && has_child_match {
			im.SetNextItemOpen(true, .Always)
		}
	} else if _tree_reveal_frames > 0 {
		if is_ancestor {
			im.SetNextItemOpen(true)
		}
	}

	flags := im.TreeNodeFlags{.OpenOnArrow, .OpenOnDoubleClick, .SpanAvailWidth}
	if depth == 0 {
		flags += {.DefaultOpen}
	}
	if is_selected {
		flags += {.Selected}
	}

	// Folder color styling: custom folder colors stay distinct; untagged folders use clean theme typography
	p := thm.palette()
	folder_key := filepath.base(norm_dir)
	if folder_key == "." || folder_key == ".." || folder_key == "" do folder_key = "Root"
	fcol, has_fcol := editor_visuals.get_folder_color(folder_key)
	tree_col := has_fcol ? thm.adapt_badge_color(fcol) : (is_selected ? p.text_primary : p.text_secondary)

	im.PushID(strings.clone_to_cstring(norm_dir, context.temp_allocator))

	node_label := fmt.ctprintf("%s  %s##Node", icons.ICON_MD_FOLDER, label)
	if has_query && matches_self {
		im.PushStyleColorImVec4(.Text, p.status_warning)
	} else {
		im.PushStyleColorImVec4(.Text, tree_col)
	}
	node_open := im.TreeNodeEx(node_label, flags)
	im.PopStyleColor()

	// Accept drag-and-drop onto any Folder Tree node to move files/folders
	_accept_folder_drop_target(norm_dir)

	if is_selected && _tree_scroll_frames > 0 {
		im.SetScrollHereY(0.5)
	}

	if im.IsItemClicked(.Left) && !im.IsItemToggledOpen() {
		_navigate_to(norm_dir, push_history = true, scroll_tree = false, reveal_tree = false)
	}

	// Right-click context menu on tree item
	if im.BeginPopupContextItem("##TreeNodeCtx") {
		_draw_folder_dropdown_menu(norm_dir, label)
		im.EndPopup()
	}

	// Quiet Ghost Menu Button ("...")
	im.SameLine(0, 0)
	tree_btn_w := f32(22.0) * _current_tree_scale()
	avail_tree_x := im.GetContentRegionAvail().x
	if avail_tree_x > tree_btn_w + 4.0 {
		im.SetCursorPosX(im.GetCursorPosX() + avail_tree_x - tree_btn_w)
	}
	im.PushStyleColorImVec4(.Button, {0, 0, 0, 0})
	im.PushStyleColorImVec4(.ButtonHovered, p.bg_hover)
	im.PushStyleColorImVec4(.Text, p.text_muted)
	if im.SmallButton(fmt.ctprintf("%s##TreeMenuBtn", icons.ICON_MD_MORE_HORIZ)) {
		im.OpenPopup("##TreeFolderMenu")
	}
	im.PopStyleColor(3)
	widgets.tooltip("Folder Options & Colors (Left-Click)")

	if im.BeginPopup("##TreeFolderMenu") {
		_draw_folder_dropdown_menu(norm_dir, label)
		im.EndPopup()
	}

	if node_open {
		for sub in _get_tree_subdirs(norm_dir) {
			_draw_folder_tree_node(sub.norm_path, sub.name, depth + 1, anc_map)
		}
		im.TreePop()
	}

	im.PopID()
}

// ─────────────────────────────────────────────────────────────
// RIGHT PANE: CONTENT BROWSER (GRID & LIST MODES)
// ─────────────────────────────────────────────────────────────
