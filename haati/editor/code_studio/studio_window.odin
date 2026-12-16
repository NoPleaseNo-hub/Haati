package code_studio

// Dockable Code Studio window, workspace explorer, tab bar, navigation history, Go-to-Def/Find-Refs & embedded script panel.

import "base:runtime"
import "core:c"
import "core:fmt"
import "core:math"
import "core:os"
import "core:path/filepath"
import "core:slice"
import "core:strings"
import "core:sync"
import cc "haati:editor/code_canvas"
import "haati:editor/icons"
import thm "haati:editor/theme"
import "haati:editor/widgets"
import wnd "haati:editor/window"
import "haati:engine"
import gfx "haati:engine/gfx"
import intel "haati:editor/odin_intel"
import im "haati:external/odin-imgui"

@(private = "package")
_close_studio_tab_immediate :: proc(remove_idx: int) {
	if remove_idx < 0 || remove_idx >= len(_studio.tabs) do return
	was_active := remove_idx == _studio.active_tab
	prev_alloc := context.allocator
	context.allocator = runtime.default_allocator()
	old := _studio.tabs[remove_idx]
	old_abs := strings.clone(old.abs_path, context.temp_allocator)
	if old.abs_path != "" {
		intel.document_store_close(get_studio_doc_store(), old.abs_path)
	}
	if _studio.last_emb_norm != "" && strings.equal_fold(old.abs_path, _studio.last_emb_norm) {
		_studio.emb_user_closed = true
	}
	delete(old.title)
	delete(old.abs_path)
	delete(old.pkg_dir)
	if old.paired_bodin != "" do delete(old.paired_bodin)
	delete(old.buf)
	if old.has_saved_canvas {
		cc.canvas_destroy(&old.saved_canvas)
	}
	if was_active {
		im.ClearActiveID()
		_reset_ide_transient_state_on_tab_switch(&_studio.ide)
		_free_ide_surface_cache(&_studio.ide)
	}
	ordered_remove(&_studio.tabs, remove_idx)
	context.allocator = prev_alloc
	if old_abs != "" {
		invalidate_intel_package_for_file(old_abs)
	}
	if remove_idx < _studio.active_tab {
		_studio.active_tab -= 1
	} else if _studio.active_tab >= len(_studio.tabs) {
		_studio.active_tab = max(len(_studio.tabs) - 1, 0)
	}
	_studio.dirty_tabs_rev += 1
	// Immediately flush any closed tab's RAM overlay out of the background checker!
	_sync_dirty_checker_overlays()
	if was_active {
		_studio.request_tab_select = _studio.active_tab
		if _studio.active_tab >= 0 && _studio.active_tab < len(_studio.tabs) {
			had_saved := _studio_restore_tab_canvas(_studio.active_tab)
			nt := &_studio.tabs[_studio.active_tab]
			if !had_saved {
				_studio.ide.cmd_jump_offset = _clamp_utf8_boundary(_c_buf_string(nt.buf), nt.cursor_pos)
			}
			_studio.ide.pending_scroll_y     = nt.scroll_y
			_studio.ide.has_pending_scroll_y = true
			_notify_buffer_edited(_c_buf_string(nt.buf), false, nt.pkg_dir, false, nt.abs_path)
		} else {
			set_checker_dirty_overlays(nil)
		}
	} else if len(_studio.tabs) == 0 {
		set_checker_dirty_overlays(nil)
	}
}

// =============================================================================
// 2. Dockable Full-File Odin Micro-Studio Window (`odin_micro_studio`)
// =============================================================================

@(private = "file")
_Workspace_Scan_Job_Args :: struct {
	proj_root: string,
	repo_root: string,
}

@(private = "file")
_workspace_scan_async: struct {
	mu:               sync.Mutex,
	fence:            engine.Job_Fence,
	shutting_down:    bool,
	in_flight:        bool,
	rescan_requested: bool,
	pending_ready:    bool,
	pending_files:    [dynamic]string,
	pending_is_eng:   [dynamic]bool,
}

@(private = "file")
_workspace_scan_worker :: proc(ud: rawptr) {
	args := (^_Workspace_Scan_Job_Args)(ud)
	if args == nil do return
	def_alloc := runtime.default_allocator()
	defer {
		if args.proj_root != "" do delete(args.proj_root, def_alloc)
		if args.repo_root != "" do delete(args.repo_root, def_alloc)
		free(args, def_alloc)
		free_all(context.temp_allocator)
	}

	prev_alloc := context.allocator
	context.allocator = def_alloc
	defer context.allocator = prev_alloc

	files := make([dynamic]string, 0, 128, def_alloc)
	if args.proj_root != "" {
		_walk_odin_dir_into(args.proj_root, 0, &files)
	}
	if args.repo_root != "" {
		roots := [5]string{"assets/scripts", "haati/hot_scripts", "core_components", "plugins", "haati/engine"}
		for r in roots {
			abs_r, _ := filepath.join({args.repo_root, r}, context.temp_allocator)
			_walk_odin_dir_into(abs_r, 0, &files)
		}
	}
	slice.sort(files[:])
	is_eng := make([dynamic]bool, 0, len(files), def_alloc)
	for f in files {
		append(&is_eng, is_engine_script_path(f))
	}

	sync.mutex_lock(&_workspace_scan_async.mu)
	if _workspace_scan_async.shutting_down {
		sync.atomic_store(&_workspace_scan_async.in_flight, false)
		sync.mutex_unlock(&_workspace_scan_async.mu)
		for f in files do delete(f, def_alloc)
		delete(files)
		delete(is_eng)
		return
	}
	for old_f in _workspace_scan_async.pending_files do delete(old_f, def_alloc)
	delete(_workspace_scan_async.pending_files)
	delete(_workspace_scan_async.pending_is_eng)
	_workspace_scan_async.pending_files  = files
	_workspace_scan_async.pending_is_eng = is_eng
	sync.atomic_store(&_workspace_scan_async.pending_ready, true)
	sync.atomic_store(&_workspace_scan_async.in_flight, false)
	sync.mutex_unlock(&_workspace_scan_async.mu)
}

@(private = "package")
_poll_workspace_odin_files :: proc() {
	if !sync.atomic_load(&_workspace_scan_async.pending_ready) do return
	def_alloc := runtime.default_allocator()
	prev_alloc := context.allocator
	context.allocator = def_alloc
	defer context.allocator = prev_alloc

	want_rescan := false
	sync.mutex_lock(&_workspace_scan_async.mu)
	if !sync.atomic_load(&_workspace_scan_async.pending_ready) {
		sync.mutex_unlock(&_workspace_scan_async.mu)
		return
	}
	new_files  := _workspace_scan_async.pending_files
	new_is_eng := _workspace_scan_async.pending_is_eng
	_workspace_scan_async.pending_files  = nil
	_workspace_scan_async.pending_is_eng = nil
	sync.atomic_store(&_workspace_scan_async.pending_ready, false)
	if _workspace_scan_async.rescan_requested && !_workspace_scan_async.shutting_down {
		_workspace_scan_async.rescan_requested = false
		want_rescan = true
	}
	sync.mutex_unlock(&_workspace_scan_async.mu)

	for old_f in _studio.discovered_files do delete(old_f, def_alloc)
	delete(_studio.discovered_files)
	delete(_studio.discovered_is_engine)
	_studio.discovered_files     = new_files
	_studio.discovered_is_engine = new_is_eng
	_studio.files_scanned        = true
	if want_rescan {
		_refresh_workspace_odin_files()
	}
}

@(private = "package")
_shutdown_workspace_scan_async :: proc() {
	sync.mutex_lock(&_workspace_scan_async.mu)
	_workspace_scan_async.shutting_down    = true
	_workspace_scan_async.rescan_requested = false
	sync.mutex_unlock(&_workspace_scan_async.mu)

	engine.job_wait(&_workspace_scan_async.fence, assist_bg = true)

	def_alloc := runtime.default_allocator()
	sync.mutex_lock(&_workspace_scan_async.mu)
	for f in _workspace_scan_async.pending_files do delete(f, def_alloc)
	delete(_workspace_scan_async.pending_files)
	delete(_workspace_scan_async.pending_is_eng)
	_workspace_scan_async.pending_files  = nil
	_workspace_scan_async.pending_is_eng = nil
	sync.atomic_store(&_workspace_scan_async.pending_ready, false)
	sync.atomic_store(&_workspace_scan_async.in_flight, false)
	_workspace_scan_async.rescan_requested = false
	_workspace_scan_async.shutting_down    = false
	sync.mutex_unlock(&_workspace_scan_async.mu)
}

@(private = "package")
_refresh_workspace_odin_files :: proc() {
	if engine.job_system_worker_count() == 0 {
		engine.job_system_init()
	}
	sync.mutex_lock(&_workspace_scan_async.mu)
	if _workspace_scan_async.shutting_down {
		sync.mutex_unlock(&_workspace_scan_async.mu)
		return
	}
	if sync.atomic_load(&_workspace_scan_async.in_flight) {
		_workspace_scan_async.rescan_requested = true
		sync.mutex_unlock(&_workspace_scan_async.mu)
		return
	}
	sync.atomic_store(&_workspace_scan_async.in_flight, true)
	sync.mutex_unlock(&_workspace_scan_async.mu)

	// Mark scanned so the UI frame loop doesn't queue duplicate jobs while the worker runs.
	_studio.files_scanned = true

	def_alloc := runtime.default_allocator()
	args := new(_Workspace_Scan_Job_Args, def_alloc)
	if pr := engine.active_project_root(); pr != "" {
		args.proj_root = strings.clone(pr, def_alloc)
	}
	if rr := engine.resolve_repo_root(context.temp_allocator); rr != "" {
		args.repo_root = strings.clone(rr, def_alloc)
	}
	engine.job_dispatch(_workspace_scan_worker, args, &_workspace_scan_async.fence, .Background)
}

@(private = "file")
_walk_odin_dir_into :: proc(dir: string, depth: int, out_files: ^[dynamic]string) {
	if depth > 4 do return
	h, err := os.open(dir)
	if err != nil do return
	entries, rerr := os.read_dir(h, -1, context.temp_allocator)
	os.close(h)
	if rerr != nil do return

	def_alloc := runtime.default_allocator()
	for e in entries {
		if strings.has_prefix(e.name, ".") || e.name == "external" || e.name == "library" || e.name == "builds" do continue
		full, _ := filepath.join({dir, e.name}, context.temp_allocator)
		norm_full, _ := strings.replace_all(full, "\\", "/", context.temp_allocator)
		if e.type == .Directory || (e.type == .Symlink && os.is_dir(full)) {
			_walk_odin_dir_into(full, depth + 1, out_files)
		} else if strings.has_suffix(e.name, ".odin") {
			if strings.has_suffix(e.name, "_mhgraph_generated.odin") ||
			   e.name == "bp_nodes_wrappers_generated.odin" ||
			   e.name == "components_ext_generated.odin" ||
			   e.name == "unions_generated.odin" {
				continue
			}
			append(out_files, strings.clone(norm_full, def_alloc))
		} else if strings.has_suffix(e.name, ".bodin") {
			// Skip binary/layout .bodin sidecar duplicate when sibling .odin exists cleanly.
			sib_odin := engine.vg_bodin_sibling_odin_path(norm_full, context.temp_allocator)
			if sib_odin != "" && os.exists(sib_odin) do continue
			append(out_files, strings.clone(norm_full, def_alloc))
		}
	}
}

@(private = "file")
_toolbar_sameline_if_fits :: #force_inline proc(next_item_est_w: f32) {
	im.SameLine()
	ui_scale := max(im.GetFontSize() / 15.0, 0.75)
	if im.GetContentRegionAvail().x < next_item_est_w * ui_scale {
		im.NewLine()
	}
}

@(private = "file")
_outline_symbol_visual :: proc(k: Outline_Symbol_Kind) -> (icon: cstring, col: im.Vec4) {
	sk: thm.Studio_Symbol_Kind = .Procedure
	switch k {
	case .Hot_Proc: sk = .Hot_Proc
	case .Proc:     sk = .Procedure
	case .Struct:   sk = .Struct
	case .Enum:     sk = .Enum
	case .Union:    sk = .Union
	case .Constant: sk = .Constant
	}
	ic, _, scol := thm.studio_symbol_visual(sk)
	return ic, scol
}

@(private)
_jump_to_tab_line :: proc(tab: ^_Tab_Doc, target_ln: int, target_col: int = 1) {
	if tab == nil do return
	src := _c_buf_string(tab.buf)
	ls  := compute_line_starts(src, context.temp_allocator)
	if len(ls) > 0 {
		clamped := clamp(target_ln, 1, len(ls))
		col_off := max(target_col - 1, 0)
		byte_off := _clamp_utf8_boundary(src, ls[clamped - 1] + col_off)
		_studio.ide.cmd_jump_offset  = byte_off
		_studio.ide.cmd_jump_line    = clamped
		_studio.ide.cmd_jump_col     = max(target_col, 1)
		_studio.ide.ac_refocus_input = true
		_studio.embedded_ide.cmd_jump_offset  = byte_off
		_studio.embedded_ide.cmd_jump_line    = clamped
		_studio.embedded_ide.cmd_jump_col     = max(target_col, 1)
		_studio.embedded_ide.ac_refocus_input = true
		tab.scroll_line              = clamped
		tab.cursor_pos               = byte_off
		_trigger_line_flash(&_studio.ide, clamped)
		_trigger_line_flash(&_studio.embedded_ide, clamped)
	}
}

@(private = "file")
_nav_push_current :: proc() {
	if _studio.active_tab < 0 || _studio.active_tab >= len(_studio.tabs) do return
	act := _studio.tabs[_studio.active_tab]
	cur_ln := max(_studio.ide.caret_line, 1)
	prev_alloc := context.allocator
	context.allocator = runtime.default_allocator()
	defer context.allocator = prev_alloc

	// Avoid pushing exact duplicate adjacent entry
	if _studio.nav_cursor > 0 && _studio.nav_cursor <= _studio.nav_len {
		prev := _studio.nav_stack[_studio.nav_cursor - 1]
		if engine.paths_equal(prev.abs_path, act.abs_path) && abs(prev.line - cur_ln) <= 1 do return
	}

	// Trim forward tail when navigating from mid-history
	for i := _studio.nav_cursor; i < _studio.nav_len; i += 1 {
		if _studio.nav_stack[i].abs_path != "" {
			delete(_studio.nav_stack[i].abs_path)
			_studio.nav_stack[i].abs_path = ""
		}
	}
	_studio.nav_len = _studio.nav_cursor

	if _studio.nav_len >= len(_studio.nav_stack) {
		if _studio.nav_stack[0].abs_path != "" do delete(_studio.nav_stack[0].abs_path)
		for i in 1 ..< len(_studio.nav_stack) {
			_studio.nav_stack[i - 1] = _studio.nav_stack[i]
		}
		_studio.nav_len = len(_studio.nav_stack) - 1
	}
	_studio.nav_stack[_studio.nav_len] = _Code_Nav_Entry{
		abs_path = strings.clone(act.abs_path),
		line     = cur_ln,
	}
	_studio.nav_len   += 1
	_studio.nav_cursor = _studio.nav_len
}

@(private = "file")
_nav_can_back :: proc() -> bool {
	return _studio.nav_cursor > 0 && _studio.nav_len > 0
}

@(private = "file")
_nav_can_forward :: proc() -> bool {
	return _studio.nav_cursor < _studio.nav_len
}

@(private = "file")
_nav_step :: proc(delta: int) {
	if delta < 0 {
		if !_nav_can_back() do return
		// Record current location once if sitting at tip so Forward returns here!
		if _studio.nav_cursor == _studio.nav_len {
			_nav_push_current()
			_studio.nav_cursor = max(_studio.nav_len - 2, 0)
		} else {
			_studio.nav_cursor = max(_studio.nav_cursor - 1, 0)
		}
		target := _studio.nav_stack[_studio.nav_cursor]
		if open_file_in_studio(target.abs_path, target.line) && _studio.active_tab >= 0 && _studio.active_tab < len(_studio.tabs) {
			_jump_to_tab_line(&_studio.tabs[_studio.active_tab], target.line)
		}
	} else if delta > 0 {
		if _studio.nav_cursor + 1 >= _studio.nav_len do return
		_studio.nav_cursor += 1
		target := _studio.nav_stack[_studio.nav_cursor]
		if open_file_in_studio(target.abs_path, target.line) && _studio.active_tab >= 0 && _studio.active_tab < len(_studio.tabs) {
			_jump_to_tab_line(&_studio.tabs[_studio.active_tab], target.line)
		}
	}
}

@(private = "file")
_request_refs_for_symbol :: proc(act: ^_Tab_Doc, ident: string, receiver: string = "", anchor_line: int = 0) {
	if ident == "" do return
	extra_arr: [1]string
	extra_slice: []string = nil
	if act != nil {
		if loc, ok := resolve_symbol_definition(_c_buf_string(act.buf), ident, receiver, act.abs_path, act.pkg_dir, context.temp_allocator); ok && loc.abs_path != "" && os.exists(loc.abs_path) {
			extra_arr[0] = loc.abs_path
			extra_slice  = extra_arr[:]
		}
	}
	refs_search_request(ident, nil, open_tray = true, extra_files = extra_slice, anchor_line = anchor_line)
}

@(private = "file")
_jump_to_definition_by_ident :: proc(
	act:           ^_Tab_Doc,
	ident:         string,
	receiver:      string,
	outline_syms:  []Outline_Symbol,
	from_embedded: bool = false,
	cursor_line:   int  = 0,
	cursor_offset: int  = -1,
) -> bool {
	if ident == "" do return false
	src_txt := act != nil ? _c_buf_string(act.buf) : ""
	act_fp  := act != nil ? act.abs_path : ""
	pkg_dir := act != nil ? act.pkg_dir : ""

	if loc, ok := resolve_symbol_definition(src_txt, ident, receiver, act_fp, pkg_dir, context.temp_allocator, cursor_line, cursor_offset); ok {
		same_file := (loc.kind == .Current_Buffer) || (act_fp != "" && loc.abs_path != "" && engine.paths_equal(loc.abs_path, act_fp))
		if same_file && act != nil {
			_nav_push_current()
			_jump_to_tab_line(act, max(loc.line, 1), max(loc.col, 1))
			return true
		}
		if loc.abs_path != "" && os.exists(loc.abs_path) {
			_nav_push_current()
			if open_file_in_studio(loc.abs_path, max(loc.line, 1)) && _studio.active_tab >= 0 && _studio.active_tab < len(_studio.tabs) {
				_jump_to_tab_line(&_studio.tabs[_studio.active_tab], max(loc.line, 1), max(loc.col, 1))
			}
			if from_embedded {
				wnd.open("odin_micro_studio")
			}
			return true
		}
	}

	// Fallback: search symbols in active outline when buffer had partial syntax
	if receiver == "" {
		for sym in outline_syms {
			if sym.name == ident && act != nil {
				_nav_push_current()
				_jump_to_tab_line(act, sym.line)
				return true
			}
		}
	}
	return false
}

// Formats a path relative to the active project root or engine repo root for compact display.
@(private = "file")
_format_studio_display_path :: proc(abs_path: string, allocator := context.temp_allocator) -> string {
	norm_p, _ := strings.replace_all(abs_path, "\\", "/", context.temp_allocator)
	if engine.has_active_project() {
		proj_r, _ := strings.replace_all(engine.active_project_root(), "\\", "/", context.temp_allocator)
		proj_r = strings.trim_right(proj_r, "/")
		if len(norm_p) > len(proj_r) + 1 && strings.equal_fold(norm_p[:len(proj_r)], proj_r) && norm_p[len(proj_r)] == '/' {
			return strings.clone(norm_p[len(proj_r) + 1:], allocator)
		}
	}
	repo_r, _ := strings.replace_all(engine.resolve_repo_root(context.temp_allocator), "\\", "/", context.temp_allocator)
	repo_r = strings.trim_right(repo_r, "/")
	if repo_r != "" && len(norm_p) > len(repo_r) + 1 && strings.equal_fold(norm_p[:len(repo_r)], repo_r) && norm_p[len(repo_r)] == '/' {
		return strings.clone(norm_p[len(repo_r) + 1:], allocator)
	}
	return strings.clone(norm_p, allocator)
}

// Draws a workspace file tree entry with a left accent stripe when currently active.
@(private = "file")
_draw_workspace_file_row :: proc(
	f:        string,
	id_tag:   string,
	row_idx:  int,
	is_cur:   bool,
	is_core:  bool,
	p:        thm.Theme_Palette,
) {
	base := filepath.base(f)
	file_ic := strings.has_suffix(strings.to_lower(base, context.temp_allocator), ".bodin") ? icons.ICON_MD_ACCOUNT_TREE : icons.ICON_MD_DESCRIPTION
	accent_col := is_core ? p.status_warning : p.accent
	if is_cur {
		im.PushStyleColorImVec4(.Header, thm.with_alpha(accent_col, 0.20))
		im.PushStyleColorImVec4(.Text, accent_col)
	}
	clicked := im.Selectable(fmt.ctprintf(" %s %s##%s_%d", file_ic, base, id_tag, row_idx), is_cur)
	if is_cur {
		im.PopStyleColor(2)
		if im.IsItemVisible() {
			rmin := im.GetItemRectMin()
			rmax := im.GetItemRectMax()
			dl := im.GetWindowDrawList()
			im.DrawList_AddRectFilled(dl, {rmin.x, rmin.y + 1.0}, {rmin.x + 3.0, rmax.y - 1.0}, im.GetColorU32ImVec4(accent_col), 1.5)
		}
	}
	if clicked {
		open_file_in_studio(f)
	}
	if is_core {
		widgets.tooltip_delayed(fmt.ctprintf("[Core Engine Script — Unlocked; edits affect all projects]\n%s", f))
	} else {
		widgets.tooltip_delayed(fmt.ctprintf("%s", f))
	}
}
@(private = "package")
_save_studio_tab_to_disk :: proc(t: ^_Tab_Doc, trigger_check: bool) -> bool {
	if t == nil || t.abs_path == "" do return false
	if is_protected_readonly_script_path(t.abs_path) || !engine.path_is_writable_in_active_project(t.abs_path) do return false
	low_p := strings.to_lower(t.abs_path, context.temp_allocator)
	is_bodin_tab := strings.has_suffix(low_p, ".bodin")
	has_paired_bodin := t.paired_bodin != ""
	if !has_paired_bodin && !is_bodin_tab && strings.has_suffix(low_p, ".odin") {
		cand_b := fmt.tprintf("%s.bodin", t.abs_path[:len(t.abs_path) - 5])
		if os.exists(cand_b) do has_paired_bodin = true
	}
	disk_src := format_studio_buffer_for_disk(_c_buf_string(t.buf), t.uses_tabs, context.temp_allocator)
	if !engine.os_write_file_atomic(t.abs_path, transmute([]u8)disk_src) do return false
	_mark_tab_clean(t)
	if (is_bodin_tab || has_paired_bodin) && _studio.bodin_saved_cb != nil {
		_studio.bodin_saved_cb(t.abs_path, false)
	} else {
		_studio.native_rebuild_needed = true
	}
	if trigger_check {
		_notify_buffer_edited(_c_buf_string(t.buf), false, t.pkg_dir, true, t.abs_path)
	}
	return true
}

draw_micro_studio_window :: proc() {
	_ensure_zoom_init()
	p  := thm.palette()
	st := thm.studio_tokens()
	io := im.GetIO()

	_studio.window_hovered = im.IsWindowHovered(im.HoveredFlags_RootAndChildWindows)
	_studio.window_focused = im.IsWindowFocused({.RootWindow, .ChildWindows})
	_studio.focus_frame    = gfx.frame_index + 1

	if !_studio.files_scanned {
		_refresh_workspace_odin_files()
	}
	_poll_workspace_odin_files()

	open_sym_jump := false
	if _studio.window_focused && io.KeyCtrl && io.KeyShift && im.IsKeyPressed(.O, false) {
		open_sym_jump = true
	}
	if _studio.window_focused && io.KeyAlt && !io.KeyCtrl {
		if im.IsKeyPressed(.LeftArrow, false)  do _nav_step(-1)
		if im.IsKeyPressed(.RightArrow, false) do _nav_step(+1)
	}
	if _studio.window_focused && io.KeyCtrl && io.KeyAlt && im.IsKeyPressed(.O, false) {
		if _studio.active_tab >= 0 && _studio.active_tab < len(_studio.tabs) {
			ot := &_studio.tabs[_studio.active_tab]
			if !is_protected_readonly_script_path(ot.abs_path) {
				if upd_o, _, ch_o := organize_odin_imports(_c_buf_string(ot.buf), remove_unused = true, allocator = context.temp_allocator); ch_o {
					_copy_to_c_buf_grow(&ot.buf, upd_o, STUDIO_MIN_BUF_CAP)
					_arm_ide_restore(&_studio.ide, upd_o, min(_studio.ide.cursor_pos, len(upd_o)))
					ot.dirty = true
					_notify_buffer_edited(upd_o, false, ot.pkg_dir, false, ot.abs_path)
				}
			}
		}
	}

	snap := read_checker_snapshot(context.temp_allocator)
	if _studio.window_focused && im.IsKeyPressed(.F2, false) {
		_cycle_next_diagnostic(snap, io.KeyShift ? -1 : 1)
	}

	// -------------------------------------------------------------------------
	// Row 1: Crisp, Playful Action Bar (font-scaled wrapping, zero clipping!)
	// -------------------------------------------------------------------------
	nav_fh := im.GetFrameHeight()
	can_back := _nav_can_back()
	if !can_back do im.BeginDisabled()
	if widgets.icon_button_centered(icons.ICON_MD_ARROW_LEFT, "##ide_nav_back", {nav_fh, nav_fh}) {
		_nav_step(-1)
	}
	if !can_back do im.EndDisabled()
	widgets.tooltip("Navigate Back (Alt+Left)")

	im.SameLine(0, 2)
	can_fwd := _nav_can_forward()
	if !can_fwd do im.BeginDisabled()
	if widgets.icon_button_centered(icons.ICON_MD_ARROW_RIGHT, "##ide_nav_fwd", {nav_fh, nav_fh}) {
		_nav_step(+1)
	}
	if !can_fwd do im.EndDisabled()
	widgets.tooltip("Navigate Forward (Alt+Right)")

	_toolbar_sameline_if_fits(66.0)
	if _studio.active_tab >= 0 && _studio.active_tab < len(_studio.tabs) {
		act_tb := &_studio.tabs[_studio.active_tab]
		_draw_undo_redo_buttons(&act_tb.buf, &_studio.ide, &act_tb.dirty, act_tb.pkg_dir, false, "main")
	} else {
		im.BeginDisabled()
		_ = widgets.icon_button_centered(icons.ICON_MD_UNDO, "##cs_undo_none", {nav_fh, nav_fh})
		im.SameLine(0, 2)
		_ = widgets.icon_button_centered(icons.ICON_MD_REDO, "##cs_redo_none", {nav_fh, nav_fh})
		im.EndDisabled()
	}

	act_is_bp_vm := false
	has_act_for_bp := _studio.active_tab >= 0 && _studio.active_tab < len(_studio.tabs)
	act_path_bp    := has_act_for_bp ? _studio.tabs[_studio.active_tab].abs_path : ""
	act_path_low   := strings.to_lower(act_path_bp, context.temp_allocator)
	is_bp_script   := strings.has_suffix(act_path_low, ".bodin") || strings.has_suffix(act_path_low, "_mhgraph_generated.odin")
	paired_bodin   := ""
	if has_act_for_bp && !is_bp_script {
		act_bp_tab := &_studio.tabs[_studio.active_tab]
		if !act_bp_tab.paired_checked {
			act_bp_tab.paired_checked = true
			if strings.has_suffix(act_path_low, ".odin") {
				cand := fmt.tprintf("%s.bodin", act_path_bp[:len(act_path_bp) - 5])
				if os.exists(cand) {
					prev_a := context.allocator
					context.allocator = runtime.default_allocator()
					act_bp_tab.paired_bodin = strings.clone(cand)
					context.allocator = prev_a
				}
			}
		}
		paired_bodin = act_bp_tab.paired_bodin
	}
	act_is_bp_vm = is_bp_script || paired_bodin != ""
	use_vm_label := _studio.sandbox_mode && act_is_bp_vm
	f7_btn_col := (!use_vm_label && _studio.native_rebuild_needed) ? thm.with_alpha(p.status_warning, 0.34) : thm.with_alpha(p.accent, 0.26)
	_toolbar_sameline_if_fits(166.0)
	im.PushStyleColorImVec4(.Button, f7_btn_col)
	f7_lbl := use_vm_label \
		? fmt.ctprintf("%s VM Test (F7)", icons.ICON_MD_BOLT) \
		: (_studio.native_rebuild_needed ? fmt.ctprintf("%s Rebuild Engine (F7)", icons.ICON_MD_BOLT) : fmt.ctprintf("%s Save & Rebuild (F7)", icons.ICON_MD_BOLT))
	if im.Button(f7_lbl) {
		if !flush_and_trigger_hot_swap() && _studio.relaunch_cb != nil {
			_studio.relaunch_cb()
		}
	}
	im.PopStyleColor()
	widgets.tooltip(use_vm_label \
		? "Test unsaved Blueprint edits in RAM via the instant Register VM without modifying files on disk! (`Ctrl+S` commits to disk.)" \
		: "Save active native `.odin` file, compile with Odin, and apply via Seamless Doppelganger / SHM Relaunch (zero DLLs)!")

	_toolbar_sameline_if_fits(92.0)
	act_is_stdlib := has_act_for_bp && is_odin_stdlib_path(act_path_bp)
	act_is_ro     := has_act_for_bp && is_protected_readonly_script_path(act_path_bp)
	im.BeginDisabled(act_is_ro)
	if im.Button(fmt.ctprintf("%s Save", icons.ICON_MD_SAVE)) {
		if has_act_for_bp {
			st_t := &_studio.tabs[_studio.active_tab]
			if !_save_studio_tab_to_disk(st_t, trigger_check = true) {
				if _studio.refactor_notice != "" do delete(_studio.refactor_notice, runtime.default_allocator())
				_studio.refactor_notice        = fmt.aprintf("Could not save '%s' (read-only or write failed).", st_t.title, allocator = runtime.default_allocator())
				_studio.refactor_notice_is_err = true
				_studio.refactor_notice_until  = im.GetTime() + 6.0
			}
		}
	}
	im.EndDisabled()
	if act_is_ro && im.IsItemHovered(im.HoveredFlags_AllowWhenDisabled) {
		widgets.tooltip_unchecked(act_is_stdlib ? "Odin standard library files are read-only reference files." : "Files outside the active Project and Haati Engine folders cannot be overwritten here.")
	} else {
		widgets.tooltip("Save active `.odin` file (`Ctrl+S`) and run background `odin check`")
	}

	_toolbar_sameline_if_fits(102.0)
	if im.Button(fmt.ctprintf("%s Relaunch", icons.ICON_MD_REFRESH)) {
		if _studio.relaunch_cb != nil do _studio.relaunch_cb()
	}
	widgets.tooltip("Rebuild `Haati.exe` in the background and seamlessly hand off your live scene & tabs via OS Shared Memory")

	bp_btn_w: f32 = is_bp_script ? 180.0 : 156.0
	_toolbar_sameline_if_fits(bp_btn_w)
	if is_bp_script {
		im.PushStyleColorImVec4(.Button, st.compile_btn_bg)
		im.PushStyleColorImVec4(.Text, st.compile_btn_fg)
		io_tb := im.GetIO()
		f12_plain := _studio.window_focused && !io_tb.KeyShift && !io_tb.KeyCtrl && !io_tb.KeyAlt && im.IsKeyPressed(.F12, false)
		if im.Button(fmt.ctprintf("%s Blueprint Graph (F12)", icons.ICON_MD_ACCOUNT_TREE)) || f12_plain {
			if _studio.switch_to_bp_cb != nil {
				_studio.switch_to_bp_cb(act_path_bp)
			} else {
				wnd.open("haati_visual_script")
			}
		}
		im.PopStyleColor(2)
		widgets.tooltip("Switch back to visual node graph view for this `.bodin` Blueprint (`F12`)")
	} else if has_act_for_bp {
		view_tgt := paired_bodin != "" ? paired_bodin : act_path_bp
		view_lbl := paired_bodin != "" ? fmt.ctprintf("%s %s (F12)", icons.ICON_MD_ACCOUNT_TREE, filepath.base(paired_bodin)) : fmt.ctprintf("%s Visual Graph (F12)", icons.ICON_MD_ACCOUNT_TREE)
		im.PushStyleColorImVec4(.Button, thm.with_alpha(p.accent, 0.24))
		io_tb := im.GetIO()
		f12_plain := _studio.window_focused && !io_tb.KeyShift && !io_tb.KeyCtrl && !io_tb.KeyAlt && im.IsKeyPressed(.F12, false)
		if im.Button(view_lbl) || f12_plain {
			if _studio.switch_to_bp_cb != nil {
				_studio.switch_to_bp_cb(view_tgt)
			} else {
				wnd.open("haati_visual_script")
			}
		}
		im.PopStyleColor()
		widgets.tooltip(paired_bodin != "" ? "Open paired visual `.bodin` Blueprint graph (`F12`)" : "Open this `.odin` script visually as node cards & event flows (`F12`)")
	} else {
		im.BeginDisabled()
		im.Button(fmt.ctprintf("%s Visual Graph", icons.ICON_MD_ACCOUNT_TREE))
		im.EndDisabled()
		widgets.tooltip("Open any `.odin` or `.bodin` script to edit it visually as nodes")
	}

	if has_act_for_bp {
		act_t_sn  := &_studio.tabs[_studio.active_tab]
		act_sn_ro := act_is_ro

		_toolbar_sameline_if_fits(124.0)
		im.BeginDisabled(act_sn_ro)
		if im.Button(fmt.ctprintf("%s Import / Using", icons.ICON_MD_ADD)) && !act_sn_ro {
			im.OpenPopup("##studio_using_spaces_popup")
		}
		im.EndDisabled()
		widgets.tooltip("Zero-Guess Odin `import` & `using` Namespace Selector — injects imports cleanly and indexes all symbols into Autocomplete")

		_toolbar_sameline_if_fits(96.0)
		if im.Button(fmt.ctprintf("%s Symbols", icons.ICON_MD_FUNCTIONS)) {
			open_sym_jump = true
		}
		widgets.tooltip("Fuzzy Jump to Procedure / `@(hot_proc)` / Struct / Enum (`Ctrl+Shift+O`)")

		_toolbar_sameline_if_fits(104.0)
		im.BeginDisabled(act_sn_ro)
		if _draw_snippets_toolbar_button("##main_studio_snippets_pop", &act_t_sn.buf, &_studio.ide, &act_t_sn.dirty, act_t_sn.title, STUDIO_MIN_BUF_CAP) && !act_sn_ro {
			_notify_buffer_edited(_c_buf_string(act_t_sn.buf), false, act_t_sn.pkg_dir, false, act_t_sn.abs_path)
		}
		_toolbar_sameline_if_fits(102.0)
		if im.Button(fmt.ctprintf("%s Org Imports##cs_org_imp", icons.ICON_MD_CHECKLIST)) && !act_sn_ro {
			if upd_o, _, ch_o := organize_odin_imports(_c_buf_string(act_t_sn.buf), remove_unused = true, allocator = context.temp_allocator); ch_o {
				_copy_to_c_buf_grow(&act_t_sn.buf, upd_o, STUDIO_MIN_BUF_CAP)
				_arm_ide_restore(&_studio.ide, upd_o, min(_studio.ide.cursor_pos, len(upd_o)))
				act_t_sn.dirty = true
				_notify_buffer_edited(upd_o, false, act_t_sn.pkg_dir, false, act_t_sn.abs_path)
			}
		}
		im.EndDisabled()
		widgets.tooltip("Organize Imports & remove unused imports (`Ctrl+Alt+O`) — keeps code `-vet-unused` clean")

		if _studio.ide.req_open_imports_popup {
			_studio.ide.req_open_imports_popup = false
			im.OpenPopup("##studio_using_spaces_popup")
		}
		_draw_using_spaces_popup("##studio_using_spaces_popup", "##st_using_q", _studio.using_search_buf[:], tab = &_studio.tabs[_studio.active_tab], ide = &_studio.ide)
	}

	_toolbar_sameline_if_fits(102.0)
	sb_col := _studio.sandbox_mode ? p.status_success : p.text_muted
	im.PushStyleColorImVec4(.Button, thm.with_alpha(sb_col, _studio.sandbox_mode ? 0.22 : 0.12))
	im.PushStyleColorImVec4(.Text, sb_col)
	if im.Button(fmt.ctprintf("%s Sandbox: %s##cs_sb_tog", icons.ICON_MD_LOCK, _studio.sandbox_mode ? "ON" : "OFF")) {
		_studio.sandbox_mode = !_studio.sandbox_mode
		if _studio.sandbox_toggle_cb != nil {
			_studio.sandbox_toggle_cb(_studio.sandbox_mode)
		}
	}
	im.PopStyleColor(2)
	widgets.tooltip("Sandbox Mode: keeps unsaved Blueprint edits in RAM (VM preview) without writing project files on disk. Use Ctrl+S when ready to commit.")

	// Playful 1-click Drum Focus toggle pill on Row 1 (Boost & Range sliders live cleanly inside `View v` popover!)
	_ensure_zoom_init()
	_toolbar_sameline_if_fits(82.0)
	drum_col := _studio.drum_focus_enabled ? p.accent : p.text_muted
	im.PushStyleColorImVec4(.Button, thm.with_alpha(drum_col, _studio.drum_focus_enabled ? 0.26 : 0.10))
	im.PushStyleColorImVec4(.Text, drum_col)
	if im.Button(fmt.ctprintf("%s Drum##cs_drum_pill", icons.ICON_MD_TUNE)) {
		_studio.drum_focus_enabled = !_studio.drum_focus_enabled
		if _studio.drum_focus_changed_cb != nil {
			_studio.drum_focus_changed_cb(_studio.drum_focus_enabled, _studio.drum_focus_boost, _studio.drum_focus_range)
		}
	}
	im.PopStyleColor(2)
	widgets.tooltip(fmt.ctprintf("Drum-Roll Focus: %s (%.2fx boost, %.0f-line wave)\nClick to toggle; tune Boost & Range in `View` popover.", _studio.drum_focus_enabled ? "ON" : "OFF", _studio.drum_focus_boost, _studio.drum_focus_range))

	// Compact `View v` Popover (Drum Boost/Range sliders, Folding, Zoom resets, Error Lens, External IDE & Settings)
	_toolbar_sameline_if_fits(76.0)
	if im.Button(fmt.ctprintf("%s View##cs_view_pop_btn", icons.ICON_MD_EXPAND_MORE)) {
		im.OpenPopup("##cs_view_popover")
	}
	widgets.tooltip("View & Focus options: Drum Boost/Range, Folding (Collapse/Expand/Smart Fold), Zoom Resets, Error Lens, External IDE & Settings")
	if im.BeginPopup("##cs_view_popover") {
		im.TextColored(p.accent, icons.ICON_MD_TUNE + "  Drum-Roll Focus")
		_draw_drum_focus_controls("studio_main", vertical = true)

		if has_act_for_bp {
			im.Separator()
			im.TextColored(p.accent, icons.ICON_MD_FOLDER + "  Code Folding")
			smart_on := _studio.ide.canvas_init && _studio.ide.canvas.folds.smart_auto_collapse
			if im.MenuItem(fmt.ctprintf("%s Collapse All (Smart Fold)", icons.ICON_MD_FOLDER), "Ctrl+Alt+[") {
				_ = _ide_collapse_all_smart(&_studio.ide)
			}
			if im.MenuItem(fmt.ctprintf("%s Expand All Blocks", icons.ICON_MD_FOLDER_OPEN), "Ctrl+Alt+]") {
				_ = _ide_set_all_folds(&_studio.ide, false)
			}
			if im.MenuItem("Smart Auto-Collapse on Leave", nil, smart_on) {
				_ = _ide_toggle_smart_fold(&_studio.ide)
			}
		}

		im.Separator()
		im.TextColored(p.accent, icons.ICON_MD_SEARCH + "  Pane Zoom (Ctrl+Wheel)")
		if im.SmallButton(fmt.ctprintf("Nav %d%%##pop_rst_nav", int(math.round(_studio.explorer_zoom * 100.0)))) do set_studio_explorer_zoom(1.0)
		im.SameLine(0, 4)
		if im.SmallButton(fmt.ctprintf("Code %d%%##pop_rst_code", int(math.round(_studio.code_zoom * 100.0)))) do set_studio_code_zoom(1.0)
		im.SameLine(0, 4)
		if im.SmallButton(fmt.ctprintf("Out %d%%##pop_rst_out", int(math.round(_studio.problems_zoom * 100.0)))) do set_studio_problems_zoom(1.0)

		im.Separator()
		if im.MenuItem("Inline Diagnostic Error Lens", nil, _studio.show_error_lens) {
			_studio.show_error_lens = !_studio.show_error_lens
		}
		if _studio.open_ide_cb != nil && has_act_for_bp {
			if im.MenuItem(fmt.ctprintf("%s Open in External IDE", icons.ICON_MD_OPEN_IN_NEW)) {
				t_ext := &_studio.tabs[_studio.active_tab]
				_studio.open_ide_cb(t_ext.abs_path, max(_studio.ide.caret_line, 1))
			}
		}
		if im.MenuItem(fmt.ctprintf("%s Code & Script IDE Settings...", icons.ICON_MD_SETTINGS)) {
			wnd.open_settings_tab("Code & Script IDE")
		}
		im.EndPopup()
	}

	_toolbar_sameline_if_fits(190.0)
	_draw_checker_and_hot_pills(snap)
	im.Separator()
	draw_sandbox_fault_banner()
	if _studio.refactor_notice != "" && im.GetTime() <= _studio.refactor_notice_until {
		ncol := _studio.refactor_notice_is_err ? p.status_warning : p.status_success
		im.PushStyleColorImVec4(.Text, ncol)
		im.TextWrapped("%s", fmt.ctprintf("%s %s", _studio.refactor_notice_is_err ? icons.ICON_MD_WARNING : icons.ICON_MD_CHECK, _studio.refactor_notice))
		im.PopStyleColor()
		im.SameLine(0, 10)
		if im.SmallButton("Dismiss##ref_notice_x") {
			delete(_studio.refactor_notice, runtime.default_allocator())
			_studio.refactor_notice = ""
		}
	}

	// Precompute active tab symbols for Left Structure Outline, Breadcrumbs, and `Ctrl+Shift+O` popup
	has_active_tab := _studio.active_tab >= 0 && _studio.active_tab < len(_studio.tabs)
	active_src     := has_active_tab ? _ide_synced_src(&_studio.ide, _studio.tabs[_studio.active_tab].buf) : ""
	outline_syms   := has_active_tab ? _get_cached_outline_symbols_for_buf(_studio.tabs[_studio.active_tab].buf, &_studio.ide) : nil
	encl_name, encl_kind, has_encl := enclosing_odin_symbol_at_line(outline_syms, max(_studio.ide.caret_line, 1))

	if open_sym_jump {
		im.OpenPopup("##studio_symbol_jump_popup")
	}
	if im.BeginPopup("##studio_symbol_jump_popup") {
		im.TextColored(p.accent, icons.ICON_MD_FUNCTIONS + " Jump to Symbol in File (Ctrl+Shift+O)")
		sr := widgets.search_bar(_studio.sym_jump_buf[:], widgets.Search_Bar_Opts{
			id            = "##sym_jump_q",
			hint          = "Filter procedures, @(hot_proc), structs...",
			mode          = .Popup,
			width         = 320,
			enter_returns = true,
		})
		if sr.escape_close {
			im.CloseCurrentPopup()
			im.EndPopup()
			return
		}
		terms := widgets.search_terms(sr.query)
		enter_sym := sr.submitted || (sr.active && (im.IsKeyPressed(.Enter) || im.IsKeyPressed(.KeypadEnter)))
		im.Separator()
		first_match_ln := 0
		if im.BeginChild("##sym_jump_list", {340, 240}) {
			for sym, si in outline_syms {
				if len(terms) > 0 && !widgets.search_match(sym.name, terms) do continue
				if first_match_ln == 0 do first_match_ln = sym.line
				ic, scol := _outline_symbol_visual(sym.kind)
				im.PushStyleColorImVec4(.Text, scol)
				clicked := im.Selectable(fmt.ctprintf("%s %s  (Ln %d)##sj_%d", ic, sym.name, sym.line, si), sym.name == encl_name)
				im.PopStyleColor()
				if sym.doc_comment != "" {
					widgets.tooltip_delayed(fmt.ctprintf("%s\n\n%s", sym.signature, sym.doc_comment))
				}
				if clicked && has_active_tab {
					_jump_to_tab_line(&_studio.tabs[_studio.active_tab], sym.line)
					im.CloseCurrentPopup()
				}
			}
		}
		im.EndChild()
		if enter_sym && first_match_ln > 0 && has_active_tab {
			_jump_to_tab_line(&_studio.tabs[_studio.active_tab], first_match_ln)
			im.CloseCurrentPopup()
		}
		im.EndPopup()
	}

	// -------------------------------------------------------------------------
	// 3-Segment Independent-Zoom IDE Layout:
	//   [1. Left Structure & Explorer] |splitter| [2. Breadcrumbs + Code] /splitter/ [3. Problems]
	// -------------------------------------------------------------------------
	avail  := im.GetContentRegionAvail()
	left_w := clamp(_studio.left_width, 175.0, max(avail.x * 0.46, 185.0))

	// SEGMENT 1: Left Structure Outline + Hot Procs + Workspace Explorer (`_studio.explorer_zoom`)
	{
		im.PushFontFloat(nil, im.GetStyle().FontSizeBase * _studio.explorer_zoom)
		defer im.PopFont()

		left_flags: im.WindowFlags = io.KeyCtrl ? {.NoScrollWithMouse} : {}
		if im.BeginChild("##studio_left_nav", {left_w, avail.y}, {.Borders}, left_flags) {
			nav_z_old := _studio.explorer_zoom
			nav_z_new := nav_z_old
			if im.IsWindowHovered(im.HoveredFlags_ChildWindows | im.HoveredFlags_AllowWhenBlockedByActiveItem) && io.KeyCtrl && io.MouseWheel != 0 {
				set_studio_explorer_zoom(_studio.explorer_zoom + io.MouseWheel * CODE_ZOOM_STEP)
				nav_z_new = _studio.explorer_zoom
				io.MouseWheel = 0
				widgets.apply_mouse_anchored_scroll_zoom(nav_z_old, nav_z_new)
			}
			nav_zoom_scope := widgets.scroll_zoom_push_step(nav_z_old, nav_z_new)
			defer widgets.scroll_zoom_pop_step(nav_zoom_scope)

			// 1A. JetBrains / VS Structure Outline of Active File
			if im.CollapsingHeaderBoolPtr(fmt.ctprintf("%s Structure (%d)###hdr_structure", icons.ICON_MD_FUNCTIONS, len(outline_syms)), nil, {.DefaultOpen}) {
				if len(outline_syms) == 0 {
					im.TextDisabled("  No top-level symbols")
				} else {
					outline_h := min(f32(len(outline_syms)) * im.GetTextLineHeightWithSpacing() + 8.0, max(avail.y * 0.28, 96.0))
					if im.BeginChild("##outline_scroll", {0, outline_h}, {}, left_flags) {
						widgets.apply_pending_scroll_zoom_if_hovered()
						for sym, si in outline_syms {
							ic, scol := _outline_symbol_visual(sym.kind)
							is_cur_sym := has_encl && sym.name == encl_name
							im.PushStyleColorImVec4(.Text, scol)
							sel_clicked := im.Selectable(fmt.ctprintf(" %s %s  (L%d)##out_s_%d", ic, sym.name, sym.line, si), is_cur_sym, {.AllowDoubleClick})
							im.PopStyleColor()
							dbl_clicked := im.IsItemHovered() && im.IsMouseDoubleClicked(.Left)
							if (sel_clicked || dbl_clicked) && has_active_tab {
								_nav_push_current()
								_jump_to_tab_line(&_studio.tabs[_studio.active_tab], sym.line)
							}
							// Right-click any top-level procedure in Structure Outline to promote it into a reusable Project Library!
							if has_active_tab && sym.kind == .Proc && sym.name != "main" && !is_protected_readonly_script_path(_studio.tabs[_studio.active_tab].abs_path) {
								if im.BeginPopupContextItem(fmt.ctprintf("##out_ctx_%d", si)) {
									if im.BeginMenu(fmt.ctprintf("%s Move '%s' to Project Library...", icons.ICON_MD_FOLDER_LINK, sym.name)) {
										act_t_p := &_studio.tabs[_studio.active_tab]
										any_lib := false
										for pk in engine.proc_catalog_list_packages(context.temp_allocator) {
											if !pk.is_library || pk.dir_path == "" do continue
											if act_t_p.pkg_dir != "" && engine.paths_equal(pk.dir_path, act_t_p.pkg_dir) do continue
											any_lib = true
											if im.MenuItem(fmt.ctprintf("%s (%s)##mv_lib_%s_%d", pk.alias, pk.import_path, pk.import_path, si)) {
												set_ref_notice :: proc(msg: string, is_err: bool) {
													if _studio.refactor_notice != "" {
														delete(_studio.refactor_notice, runtime.default_allocator())
													}
													_studio.refactor_notice        = strings.clone(msg, runtime.default_allocator())
													_studio.refactor_notice_is_err = is_err
													_studio.refactor_notice_until  = im.GetTime() + 8.0
													fmt.printfln("[CodeStudio] %s: %s", is_err ? "WARN" : "INFO", msg)
												}
												lib_file, _ := filepath.join({pk.dir_path, fmt.tprintf("%s.odin", pk.package_name)}, context.temp_allocator)
												if !os.exists(lib_file) {
													if dh_l, lerr := os.open(pk.dir_path); lerr == nil {
														if inf_l, rerr := os.read_dir(dh_l, -1, context.temp_allocator); rerr == nil {
															for fi_l in inf_l {
																if fi_l.type != .Directory && strings.has_suffix(strings.to_lower(fi_l.name, context.temp_allocator), ".odin") {
																	lib_file = fi_l.fullpath
																	break
																}
															}
															os.file_info_slice_delete(inf_l, context.temp_allocator)
														}
														os.close(dh_l)
													}
												}
												// Check ALL sibling files in `pk.dir_path` (via catalog + dir scan) to prevent duplicate package symbols
												pkg_clash := false
												if _, hit_c := engine.proc_catalog_find_entry(pk.import_path, sym.name, context.temp_allocator); hit_c {
													pkg_clash = true
												}
												if pkg_clash {
													set_ref_notice(fmt.tprintf("Cannot move '%s': package %q already defines '%s'.", sym.name, pk.import_path, sym.name), true)
												} else {
													// Preserve unsaved edits if the target library file is already open in a Studio tab!
													open_lib_idx := -1
													lib_src_str := ""
													lib_read_ok := false
													for &otab, oi in _studio.tabs {
														if engine.paths_equal(otab.abs_path, lib_file) {
															open_lib_idx = oi
															lib_src_str = _c_buf_string(otab.buf)
															lib_read_ok = true
															break
														}
													}
													if !lib_read_ok {
														if raw_lib, rerr := os.read_entire_file(lib_file, context.temp_allocator); rerr == nil {
															lib_src_str = string(raw_lib)
															lib_read_ok = true
														} else {
															set_ref_notice(fmt.tprintf("Could not read library file '%s'.", lib_file), true)
														}
													}
													if lib_read_ok {
														pr_res := compute_promote_proc_to_library(_c_buf_string(act_t_p.buf), sym.name, pk.import_path, lib_src_str, pk.package_name, context.temp_allocator)
														if !pr_res.ok {
															set_ref_notice(pr_res.err_msg != "" ? pr_res.err_msg : fmt.tprintf("Could not move '%s' to %q.", sym.name, pk.import_path), true)
														} else if is_protected_readonly_script_path(lib_file) {
															set_ref_notice(fmt.tprintf("Refused to write protected library file '%s'.", lib_file), true)
														} else if !engine.os_write_file_atomic(lib_file, transmute([]u8)pr_res.updated_lib) {
															set_ref_notice(fmt.tprintf("Failed to write library file '%s'.", lib_file), true)
														} else {
															// Live-sync open target library tab with full undo history (zero lost edits!)
															if open_lib_idx >= 0 && open_lib_idx < len(_studio.tabs) {
																otab := &_studio.tabs[open_lib_idx]
																_copy_to_c_buf_grow(&otab.buf, pr_res.updated_lib, STUDIO_MIN_BUF_CAP)
																_mark_tab_clean(otab)
															}
															_copy_to_c_buf_grow(&act_t_p.buf, pr_res.updated_source, STUDIO_MIN_BUF_CAP)
															_arm_ide_restore(&_studio.ide, pr_res.updated_source, min(_studio.ide.cursor_pos, len(pr_res.updated_source)))
															_mark_tab_dirty(act_t_p)
															_notify_buffer_edited(pr_res.updated_source, false, act_t_p.pkg_dir, false, act_t_p.abs_path)
															invalidate_dynamic_package_cache()
															engine.proc_catalog_refresh_async()
															set_ref_notice(fmt.tprintf("Moved '%s' -> %s (rewrote %d call(s)).", sym.name, pk.import_path, pr_res.rewritten_calls), false)
														}
													}
												}
											}
										}
										if !any_lib {
											im.TextDisabled("(No project libraries yet — click '+ Lib' in Packages)")
										}
										im.EndMenu()
									}
									im.EndPopup()
								}
							}
							if sym.doc_comment != "" {
								widgets.tooltip_delayed(fmt.ctprintf("%s\n\n%s\n(Click or Double-Click to jump to line %d)", sym.signature, sym.doc_comment, sym.line))
							} else {
								widgets.tooltip_delayed(fmt.ctprintf("%s  (Click or Double-Click to jump to line %d)", sym.signature, sym.line))
							}
						}
					}
					im.EndChild()
				}
			}

			// 1B. Live `@(hot_proc)` Cartridge Registry
			hot_entries := engine.hot_proc_entries()
			if im.CollapsingHeaderBoolPtr(fmt.ctprintf("%s Hot Procs (%d)###hdr_hotprocs", icons.ICON_MD_BOLT, len(hot_entries)), nil, {.DefaultOpen}) {
				if len(hot_entries) == 0 {
					im.TextDisabled("  No @(hot_proc) registered")
				} else {
					hp_h := min(f32(len(hot_entries)) * im.GetTextLineHeightWithSpacing() + 8.0, max(avail.y * 0.22, 78.0))
					if im.BeginChild("##hot_proc_scroll", {0, hp_h}, {}, left_flags) {
						widgets.apply_pending_scroll_zoom_if_hovered()
						for he in hot_entries {
							gen_tag := he.hot_gen > 0 ? fmt.ctprintf("[#%d]", he.hot_gen) : cstring("[Static]")
							if im.Selectable(fmt.ctprintf(" %s %s %s##hp_%s", icons.ICON_MD_BOLT, he.name, gen_tag, he.name), false) {
								if he.source_file != "" {
									open_scoped_proc_popup(he.name, he.source_file, he.name)
								}
							}
							if im.IsItemHovered() {
								doc := he.source_file != "" ? resolve_hot_proc_doc_cached(he.source_file, he.name) : ""
								if doc != "" {
									widgets.tooltip_delayed(fmt.ctprintf("@(hot_proc) %s\n\n%s\n\n(Click to edit in Scoped Micro-IDE)", he.name, doc))
								} else {
									widgets.tooltip_delayed(fmt.ctprintf("@(hot_proc) %s — Click to edit in Scoped Micro-IDE", he.name))
								}
							}
						}
					}
					im.EndChild()
				}
			}

			// 1B-2. Packages & Imports Drawer (Shared Package Tree: Project Libraries -> Haati -> Odin)
			if im.CollapsingHeaderBoolPtr(fmt.ctprintf("%s Packages & Imports###hdr_pkg_drawer", icons.ICON_MD_FOLDER_LINK), nil, {}) {
				_ = widgets.search_input("##pkg_drawer_q", _studio.pkg_drawer_search[:], "Search pkg, 'mem.', or 'int to string'...", max(im.GetContentRegionAvail().x - 4.0, 96.0))
				pkg_h := clamp(avail.y * 0.34, 150.0, 320.0)
				if im.BeginChild("##pkg_drawer_scroll", {0, pkg_h}, {.Borders}, left_flags) {
					widgets.apply_pending_scroll_zoom_if_hovered()
					act_t := has_active_tab ? &_studio.tabs[_studio.active_tab] : nil
					pkg_act := widgets.package_catalog_tree_draw(&_studio.pkg_tree, widgets.Package_Catalog_Tree_Opts{
						id                  = "cs_drawer",
						mode                = .Code_Drawer,
						query               = _c_buf_string(_studio.pkg_drawer_search[:]),
						max_hits_per_pkg    = 20,
						show_filter_chips   = true,
						show_new_lib_button = true,
					})
					if pkg_act.kind != .None {
						_ = _apply_pkg_tree_action_to_tab(pkg_act, act_t, &_studio.ide)
					}
				}
				im.EndChild()
			}

			// 1C. Workspace Odin / Bodin Explorer
			im.Separator()
			im.TextColored(p.accent, icons.ICON_MD_FOLDER + " Workspace Odin Files")
			_ = widgets.search_input("##file_filter", _studio.search_buf[:], "Filter files...", max(im.GetContentRegionAvail().x - 34.0, 96.0))
			im.SameLine()
			if im.Button(fmt.ctprintf("%s##rescan", icons.ICON_MD_REFRESH)) {
				_refresh_workspace_odin_files()
			}
			widgets.tooltip("Rescan workspace `.odin` and `.bodin` files")

			file_terms := widgets.search_terms(_c_buf_string(_studio.search_buf[:]))
			if im.BeginChild("##file_list_scroll", {0, 0}, {}, left_flags) {
				widgets.apply_pending_scroll_zoom_if_hovered()
				user_shown := 0
				eng_matched := make([dynamic]string, 0, 64, context.temp_allocator)
				for f, fi in _studio.discovered_files {
					if len(file_terms) > 0 && !widgets.search_match(f, file_terms) do continue
					f_is_eng := fi < len(_studio.discovered_is_engine) ? _studio.discovered_is_engine[fi] : is_engine_script_path(f)
					if f_is_eng {
						append(&eng_matched, f)
						continue
					}
					if user_shown < 120 {
						is_cur := has_active_tab && engine.paths_equal(_studio.tabs[_studio.active_tab].abs_path, f)
						_draw_workspace_file_row(f, "wf_u", user_shown, is_cur, false, p)
						user_shown += 1
					}
				}
				if user_shown == 0 && len(file_terms) == 0 {
					if sync.atomic_load(&_workspace_scan_async.in_flight) && len(_studio.discovered_files) == 0 {
						im.TextDisabled("  (Scanning workspace...)")
					} else {
						im.TextDisabled("  (No project scripts yet)")
					}
				}
				if len(eng_matched) > 0 {
					im.Spacing()
					eng_flags := (!engine.has_active_project() || len(file_terms) > 0) ? im.TreeNodeFlags{.DefaultOpen} : im.TreeNodeFlags{}
					if im.CollapsingHeaderBoolPtr(fmt.ctprintf("%s Core Engine Scripts (%d)###hdr_engine_ref", icons.ICON_MD_CODE, len(eng_matched)), nil, eng_flags) {
						eng_shown := 0
						for f in eng_matched {
							is_cur := has_active_tab && engine.paths_equal(_studio.tabs[_studio.active_tab].abs_path, f)
							_draw_workspace_file_row(f, "wf_e", eng_shown, is_cur, true, p)
							eng_shown += 1
							if eng_shown >= 140 do break
						}
					}
				}
			}
			im.EndChild()
		}
		im.EndChild()
	}

	// Vertical Splitter between Left Explorer & Right Editor
	im.SameLine(0, 0)
	right_w := max(avail.x - left_w - widgets.SPLITTER_SIZE, 240.0)
	if widgets.splitter("##studio_vsplit", true, &left_w, &right_w, 175.0, 240.0) {
		_studio.left_width = clamp(left_w, 175.0, 560.0)
	}
	im.SameLine(0, 0)
	if im.BeginChild("##studio_right_main", {0, avail.y}) {
		if len(_studio.tabs) > 0 {
			im.PushStyleColorImVec4(.Tab, p.bg_recessed)
			im.PushStyleColorImVec4(.TabHovered, p.bg_hover)
			im.PushStyleColorImVec4(.TabSelected, p.bg_elevated)
			im.PushStyleColorImVec4(.TabSelectedOverline, p.accent)
			if im.BeginTabBar("##studio_tabs", {.FittingPolicyScroll}) {
				remove_idx := -1
				close_others_uid := 0
				for &tab, ti in _studio.tabs {
					tab_open := true
					is_active_tab := (_studio.active_tab == ti)
					tab_is_core   := is_engine_script_path(tab.abs_path)
					tab_accent    := tab_is_core ? p.status_warning : p.accent
					tab_ic        := strings.has_suffix(strings.to_lower(tab.abs_path, context.temp_allocator), ".bodin") ? icons.ICON_MD_ACCOUNT_TREE : icons.ICON_MD_DESCRIPTION
					// Use stable `tab.uid` (NOT array index `ti`) so closing Tab 0 never collides with Tab 1's ImGui tab state!
					lbl := fmt.ctprintf("%s %s%s###st_tab_%d", tab_ic, tab.title, tab.dirty ? " *" : "", tab.uid)
					t_flags: im.TabItemFlags
					if tab.dirty do t_flags |= {.UnsavedDocument}
					if _studio.request_tab_select == ti do t_flags |= {.SetSelected}

					col_pushes: i32 = 1
					im.PushStyleColorImVec4(.Text, is_active_tab ? (tab_is_core ? p.status_warning : p.text_primary) : p.text_secondary)
					if is_active_tab {
						im.PushStyleColorImVec4(.TabSelected, thm.lerp_col(p.bg_elevated, tab_accent, p.is_light ? 0.14 : 0.18))
						im.PushStyleColorImVec4(.TabSelectedOverline, tab_accent)
						col_pushes += 2
					}
					tab_shown := im.BeginTabItem(lbl, &tab_open, t_flags)
					im.PopStyleColor(col_pushes)
					if im.BeginPopupContextItem(fmt.ctprintf("##st_tab_ctx_%d", tab.uid)) {
						_ = widgets.menu_copy_item("Copy Filename", tab.title, fmt.tprintf("tab_cp_nm_%d", tab.uid))
						rel_p := _format_studio_display_path(tab.abs_path, context.temp_allocator)
						if rel_p != "" && rel_p != tab.title {
							_ = widgets.menu_copy_item("Copy Relative Path", rel_p, fmt.tprintf("tab_cp_rel_%d", tab.uid))
						}
						if tab.abs_path != "" {
							_ = widgets.menu_copy_item("Copy Full Path", tab.abs_path, fmt.tprintf("tab_cp_abs_%d", tab.uid))
						}
						im.Separator()
						if im.MenuItem("Close Tab") {
							remove_idx = ti
						}
						if len(_studio.tabs) > 1 && im.MenuItem("Close Other Clean Tabs") {
							close_others_uid = tab.uid
						}
						im.EndPopup()
					}
					if is_active_tab && im.IsItemVisible() {
						tmin := im.GetItemRectMin()
						tmax := im.GetItemRectMax()
						im.DrawList_AddRectFilled(im.GetWindowDrawList(), {tmin.x + 2.0, tmin.y}, {tmax.x - 2.0, tmin.y + 2.5}, im.GetColorU32ImVec4(tab_accent))
					}
					if tab_shown {
						// Guard against ImGui's Frame-0 tab-0 auto-select stealing a programmatically
						// requested active tab (`_studio.request_tab_select`) on startup/relaunch!
						pending_sel_other := _studio.request_tab_select >= 0 && _studio.request_tab_select < len(_studio.tabs) && _studio.request_tab_select != ti
						if _studio.request_tab_select == ti do _studio.request_tab_select = -1
						if !pending_sel_other && _studio.active_tab != ti {
							if _studio.active_tab >= 0 && _studio.active_tab < len(_studio.tabs) {
								prev_t := &_studio.tabs[_studio.active_tab]
								prev_t.cursor_pos = _studio.ide.cursor_pos
								prev_t.scroll_y   = _studio.ide.last_scroll_y
								_studio_stash_active_tab_canvas(_studio.active_tab)
							}
							_studio.active_tab = ti
							_reset_ide_transient_state_on_tab_switch(&_studio.ide)
							had_saved := _studio_restore_tab_canvas(ti)
							im.ClearActiveID()
							if !had_saved {
								_studio.ide.cmd_jump_offset = _clamp_utf8_boundary(_c_buf_string(tab.buf), tab.cursor_pos)
							}
							_studio.ide.pending_scroll_y     = tab.scroll_y
							_studio.ide.has_pending_scroll_y = true
							_notify_buffer_edited(_c_buf_string(tab.buf), false, tab.pkg_dir, false, tab.abs_path)
						}
						im.EndTabItem()
					}
					if !tab_open do remove_idx = ti
				}
				im.EndTabBar()

				if close_others_uid != 0 {
					for ci := len(_studio.tabs) - 1; ci >= 0; ci -= 1 {
						if _studio.tabs[ci].uid != close_others_uid && !_studio.tabs[ci].dirty {
							_close_studio_tab_immediate(ci)
						}
					}
				}
				if remove_idx >= 0 && remove_idx < len(_studio.tabs) {
					if _studio.tabs[remove_idx].dirty {
						_studio.pending_close_tab_uid = _studio.tabs[remove_idx].uid
						im.OpenPopup("Unsaved Script Changes##dirty_tab_close_modal")
					} else {
						_close_studio_tab_immediate(remove_idx)
					}
				}
			}
			im.PopStyleColor(4)

			if vp_m := im.GetWindowViewport(); vp_m != nil {
				im.SetNextWindowViewport(vp_m.ID_)
				im.SetNextWindowPos({vp_m.WorkPos.x + vp_m.WorkSize.x * 0.5, vp_m.WorkPos.y + vp_m.WorkSize.y * 0.5}, .Appearing, {0.5, 0.5})
			}
			if im.BeginPopupModal("Unsaved Script Changes##dirty_tab_close_modal", nil, {.AlwaysAutoResize}) {
				close_idx := -1
				for tb, bi in _studio.tabs {
					if tb.uid == _studio.pending_close_tab_uid {
						close_idx = bi
						break
					}
				}
				if close_idx < 0 {
					_studio.pending_close_tab_uid = 0
					im.CloseCurrentPopup()
				} else {
					ct := &_studio.tabs[close_idx]
					im.Text("%s", fmt.ctprintf("Save changes to \"%s\" before closing?", ct.title))
					im.Spacing()
					if im.Button("Save & Close##tab_mod_save") {
						if _save_studio_tab_to_disk(ct, trigger_check = false) {
							_studio.pending_close_tab_uid = 0
							_close_studio_tab_immediate(close_idx)
						} else {
							_studio.pending_close_tab_uid = 0
							if _studio.refactor_notice != "" do delete(_studio.refactor_notice, runtime.default_allocator())
							_studio.refactor_notice        = fmt.aprintf("Could not save '%s' before closing (read-only or write failed).", ct.title, allocator = runtime.default_allocator())
							_studio.refactor_notice_is_err = true
							_studio.refactor_notice_until  = im.GetTime() + 6.0
						}
						im.CloseCurrentPopup()
					}
					im.SameLine()
					if im.Button("Discard Changes##tab_mod_disc") {
						_studio.pending_close_tab_uid = 0
						_close_studio_tab_immediate(close_idx)
						im.CloseCurrentPopup()
					}
					im.SameLine()
					if im.Button("Cancel##tab_mod_can") {
						_studio.pending_close_tab_uid = 0
						im.CloseCurrentPopup()
					}
				}
				im.EndPopup()
			}
		}

		if _studio.active_tab >= 0 && _studio.active_tab < len(_studio.tabs) {
			act := &_studio.tabs[_studio.active_tab]
			is_stdlib := is_odin_stdlib_path(act.abs_path)
			is_core   := !is_stdlib && is_engine_script_path(act.abs_path)
			is_ro     := is_protected_readonly_script_path(act.abs_path)
			active_src = _ide_synced_src(&_studio.ide, act.buf)
			outline_syms = _get_cached_outline_symbols_for_buf(act.buf, &_studio.ide)
			encl_name, encl_kind, has_encl = enclosing_odin_symbol_at_line(outline_syms, max(_studio.ide.caret_line, 1))

			// Row 2: Slim Single-Line Breadcrumb & Identity Bar (replaces the old 3 redundant banners!)
			if _studio.show_breadcrumbs {
				pkg_name     := extract_odin_package_name(active_src)
				act_rel_path := _format_studio_display_path(act.abs_path, context.temp_allocator)
				im.TextColored(p.text_muted, "%s", fmt.ctprintf("%s %s", icons.ICON_MD_FOLDER, pkg_name))
				im.SameLine(0, 5)
				im.TextDisabled(icons.ICON_MD_CHEVRON_RIGHT)
				im.SameLine(0, 5)
				im.PushStyleColorImVec4(.Button, {0, 0, 0, 0})
				im.PushStyleColorImVec4(.ButtonHovered, thm.with_alpha(p.accent, 0.16))
				im.PushStyleColorImVec4(.Text, p.text_primary)
				if im.SmallButton(fmt.ctprintf("%s %s##bc_copy_name", icons.ICON_MD_CODE, act.title)) {
					im.SetClipboardText(fmt.ctprintf("%s", act.title))
				}
				im.PopStyleColor(3)
				widgets.tooltip(fmt.ctprintf("%s\nClick to copy filename • Right-click for relative/full path", act_rel_path != "" ? act_rel_path : act.title))
				if im.BeginPopupContextItem("##bc_copy_ctx") {
					_ = widgets.menu_copy_item("Copy Filename", act.title, "ban_cp_fn")
					if act_rel_path != "" && act_rel_path != act.title {
						_ = widgets.menu_copy_item("Copy Relative Path", act_rel_path, "ban_cp_rel")
					}
					if act.abs_path != "" {
						_ = widgets.menu_copy_item("Copy Full Path", act.abs_path, "ban_cp_abs")
					}
					im.EndPopup()
				}

				if has_encl {
					ic, scol := _outline_symbol_visual(encl_kind)
					im.SameLine(0, 5)
					im.TextDisabled(icons.ICON_MD_CHEVRON_RIGHT)
					im.SameLine(0, 5)
					im.PushStyleColorImVec4(.Text, scol)
					if im.SmallButton(fmt.ctprintf("%s %s()##bc_sym", ic, encl_name)) {
						im.OpenPopup("##studio_symbol_jump_popup")
					}
					im.PopStyleColor()
					widgets.tooltip("Click to jump to another symbol in this file (`Ctrl+Shift+O`)")
				}

				// Compact save state + single origin badge (Odin Stdlib / Core Engine)
				im.SameLine(0, 10)
				if is_stdlib {
					im.PushStyleColorImVec4(.Button, thm.with_alpha(p.status_info, 0.16))
					im.PushStyleColorImVec4(.Text, p.status_info)
					_ = im.SmallButton(fmt.ctprintf("%s Odin Stdlib · Read-Only##bc_stdlib", icons.ICON_MD_LOCK))
					im.PopStyleColor(2)
					widgets.tooltip("Bundled Odin standard library reference file (read-only; stage A/B checks skipped for compiler-intrinsic stubs).")
				} else {
					if act.dirty {
						im.TextColoredUnformatted(p.status_warning, "* Unsaved")
					} else {
						widgets.text_coloredf(p.status_success, "%s Saved", icons.ICON_MD_CHECK)
						if _studio.native_rebuild_needed && !is_bp_script && paired_bodin == "" {
							im.SameLine(0, 6)
							widgets.text_coloredf(p.status_warning, "%s Rebuild (F7)", icons.ICON_MD_BOLT)
						}
					}
					if is_core && !act.core_warn_dismissed {
						im.SameLine(0, 8)
						im.PushStyleColorImVec4(.Button, thm.with_alpha(p.status_warning, 0.18))
						im.PushStyleColorImVec4(.Text, p.status_warning)
						if im.SmallButton(fmt.ctprintf("%s Core Engine %s##bc_core_dismiss", icons.ICON_MD_WARNING, icons.ICON_MD_CLOSE)) {
							act.core_warn_dismissed = true
						}
						im.PopStyleColor(2)
						widgets.tooltip("Core Engine Script — edits are unlocked at your discretion and affect all projects. Click to dismiss badge.")
					}
				}

				im.SameLine(0, 10)
				if im.SmallButton(fmt.ctprintf("Ln %d, Col %d##bc_goto", max(_studio.ide.caret_line, 1), max(_studio.ide.caret_col, 1))) {
					_studio.ide.goto_open       = !_studio.ide.goto_open
					_studio.ide.goto_focus_next = _studio.ide.goto_open
				}
				widgets.tooltip("Go to Line (`Ctrl+G`)  |  Move Line (`Alt+Up/Down`)  |  Find (`Ctrl+F`)  |  Autocomplete (`Ctrl+Space`)")

				if !is_ro && len(_studio.ide.cached_unused_import_lines) > 0 {
					im.SameLine(0, 6)
					im.PushStyleColorImVec4(.Button, thm.with_alpha(p.status_warning, 0.24))
					if im.SmallButton(fmt.ctprintf("Comment Unused Imports (%d)##bc_comment_imp", len(_studio.ide.cached_unused_import_lines))) {
						if updated, cnt := comment_out_unused_odin_imports(active_src, context.temp_allocator); cnt > 0 {
							im.ClearActiveID()
							cpos := _clamp_utf8_boundary(updated, _studio.ide.cursor_pos)
							_copy_to_c_buf_grow(&act.buf, updated, STUDIO_MIN_BUF_CAP)
							_arm_ide_restore(&_studio.ide, updated, cpos)
							_studio.ide.ac_refocus_input = true
							act.dirty = true
							_studio.dirty_tabs_rev += 1
							_notify_buffer_edited(updated, false, act.pkg_dir, true)
						}
					}
					im.PopStyleColor()
					widgets.tooltip("One-click comment out unused Odin imports in this file")
				}

				if !is_ro && strings.contains(active_src, "moonhug:") {
					im.SameLine(0, 6)
					im.PushStyleColorImVec4(.Button, thm.with_alpha(p.status_warning, 0.24))
					if im.SmallButton("Migrate moonhug: -> haati:##bc_mig_mh") {
						if updated, cnt := migrate_all_legacy_moonhug_imports(active_src, "", context.temp_allocator); cnt > 0 {
							im.ClearActiveID()
							cpos := _clamp_utf8_boundary(updated, _studio.ide.cursor_pos)
							_copy_to_c_buf_grow(&act.buf, updated, STUDIO_MIN_BUF_CAP)
							_arm_ide_restore(&_studio.ide, updated, cpos)
							_studio.ide.ac_refocus_input = true
							act.dirty = true
							_studio.dirty_tabs_rev += 1
							_notify_buffer_edited(updated, false, act.pkg_dir, true)
						}
					}
					im.PopStyleColor()
					widgets.tooltip("One-click migrate legacy `moonhug:` imports in this file to `haati:` / `project:`")
				}
			} else {
				_draw_ide_footer_telemetry(&_studio.ide)
			}

			main_diags := (snap.checked_file == "" || engine.paths_equal(snap.checked_file, act.abs_path)) ? snap.diagnostics : nil
			_ = _draw_sibling_diag_banner(main_diags, act.abs_path)
			// _draw_sibling_diag_banner can jump to another file and reallocate _studio.tabs.
			act = (_studio.active_tab >= 0 && _studio.active_tab < len(_studio.tabs)) ? &_studio.tabs[_studio.active_tab] : nil
			if act != nil {
				// SEGMENT 2: Center Code Surface (`_studio.code_zoom`)
				refs_h := refs_tray_is_open() ? f32(128.0) : f32(0.0)
				prob_h := clamp(_studio.problems_height, 44.0, max(im.GetContentRegionAvail().y * 0.45, 56.0))
				ed_h   := max(im.GetContentRegionAvail().y - prob_h - refs_h - widgets.SPLITTER_SIZE - 4.0, 120.0)
				im.PushIDInt(i32(act.uid))
				main_surf_edited := _draw_syntax_code_surface(
					"##main_studio_code",
					&act.buf,
					{0, ed_h},
					main_diags,
					&_studio.ide,
					pins           = nil,
					is_scoped_body = false,
					scroll_to_line = &act.scroll_line,
					dirty          = &act.dirty,
					pkg_dir        = act.pkg_dir,
					active_file    = act.abs_path,
					read_only      = is_ro,
					tab_id         = u64(act.uid),
				)
				im.PopID()
				act.cursor_pos = _studio.ide.cursor_pos
				act.scroll_y   = _studio.ide.last_scroll_y
				if main_surf_edited {
					act.dirty = true
					_notify_buffer_edited(_c_buf_string(act.buf), false, act.pkg_dir)
				}
				if refs_h > 0 {
					draw_references_tray(refs_h)
					// draw_references_tray can open a new tab and reallocate _studio.tabs.
					act = (_studio.active_tab >= 0 && _studio.active_tab < len(_studio.tabs)) ? &_studio.tabs[_studio.active_tab] : nil
				}
				if act != nil && _studio.ide.req_refs_ident != "" {
					_request_refs_for_symbol(act, _studio.ide.req_refs_ident, _studio.ide.req_refs_rec, _studio.ide.req_refs_line)
					act = (_studio.active_tab >= 0 && _studio.active_tab < len(_studio.tabs)) ? &_studio.tabs[_studio.active_tab] : nil
				}
				if act != nil && _studio.ide.req_jump_ident != "" {
					_jump_to_definition_by_ident(act, _studio.ide.req_jump_ident, _studio.ide.req_jump_rec, outline_syms, false, _studio.ide.caret_line, _studio.ide.req_jump_offset)
					// _jump_to_definition_by_ident may open a new tab and reallocate _studio.tabs.
					act = (_studio.active_tab >= 0 && _studio.active_tab < len(_studio.tabs)) ? &_studio.tabs[_studio.active_tab] : nil
				}

				// Horizontal Splitter between Code Surface & Problems Dock
				if widgets.splitter("##studio_hsplit", false, &ed_h, &prob_h, 120.0, 44.0) {
					_studio.problems_height = clamp(prob_h, 44.0, 360.0)
				}
			}

			// SEGMENT 3: Bottom Compiler Problems & Cartridge Output Dock (`_studio.problems_zoom`)
			{
				im.PushFontFloat(nil, im.GetStyle().FontSizeBase * _studio.problems_zoom)
				defer im.PopFont()

				prob_flags: im.WindowFlags = io.KeyCtrl ? {.NoScrollWithMouse} : {}
				if im.BeginChild("##studio_problems_dock", {0, 0}, {.Borders}, prob_flags) {
					if im.IsWindowHovered(im.HoveredFlags_ChildWindows | im.HoveredFlags_AllowWhenBlockedByActiveItem) && io.KeyCtrl && io.MouseWheel != 0 {
						prob_z_old := _studio.problems_zoom
						set_studio_problems_zoom(_studio.problems_zoom + io.MouseWheel * CODE_ZOOM_STEP)
						io.MouseWheel = 0
						widgets.apply_mouse_anchored_scroll_zoom(prob_z_old, _studio.problems_zoom)
					}

					_, _, _, _, hot_stderr := engine.hot_cartridge_status()
					if snap.stage == .Pending_Syntax && hot_stderr == "" {
						widgets.text_disabledf("Typing... waiting %.2fs idle before checking problems", get_problem_check_delay_sec())
					} else if len(main_diags) == 0 && hot_stderr == "" && snap.stage != .Compiler_Error && snap.stage != .Syntax_Error {
						im.TextColored(p.status_success, icons.ICON_MD_CHECK + " 0 Compiler Problems — Syntax & Types Clean")
					} else if len(main_diags) == 0 && hot_stderr == "" {
						im.TextColored(p.status_error, "%s", fmt.ctprintf("%s Typecheck Error — click status pill or Save & Check", icons.ICON_MD_ERROR))
					} else if act != nil {
						_draw_surface_diagnostics_panel("studio_diag", main_diags, &_studio.ide, act, hot_stderr, 84.0, true, true)
					}
				}
				im.EndChild()
			}
		} else {
			im.Spacing()
			widgets.text_coloredf(p.text_secondary, "%s No Script Open", icons.ICON_MD_CODE)
			im.TextDisabled("Select a `.odin` or `.bodin` file on the left explorer or open one from File Explorer.")
			im.Spacing()
			if im.Button(fmt.ctprintf("%s Open Built-in Hot Scripts", icons.ICON_MD_BOLT)) {
				_ = open_file_in_studio("haati/hot_scripts/builtin_hot_scripts.odin")
			}
		}
	}
	im.EndChild()
	draw_search_everywhere_modal()
	if se_cmd := consume_search_everywhere_command(context.temp_allocator); se_cmd != "" {
		has_act_cmd := _studio.active_tab >= 0 && _studio.active_tab < len(_studio.tabs)
		switch se_cmd {
		case "cmd:format":
			if has_act_cmd {
				act_t := &_studio.tabs[_studio.active_tab]
				if !is_protected_readonly_script_path(act_t.abs_path) {
					if _studio.ide.surface_id_seq == 0 {
						_studio.next_tab_uid += 1
						_studio.ide.surface_id_seq = _studio.next_tab_uid
					}
					format_document_async_request(_studio.ide.surface_id_seq, _studio.ide.doc_edit_rev, _c_buf_string(act_t.buf), false)
				}
			}
		case "cmd:rename":
			if has_act_cmd {
				act_t := &_studio.tabs[_studio.active_tab]
				if !is_protected_readonly_script_path(act_t.abs_path) {
					s_cur := _c_buf_string(act_t.buf)
					if sym := extract_ident_at(s_cur, _studio.ide.cursor_pos); sym != "" {
						_, _, _, is_loc := compute_semantic_rename_plan(act_t.abs_path, s_cur, _studio.ide.cursor_pos, "__TMP__", nil, context.temp_allocator)
						prev_a := context.allocator
						context.allocator = runtime.default_allocator()
						if _studio.ide.rename_old_sym != "" do delete(_studio.ide.rename_old_sym)
						_studio.ide.rename_old_sym = strings.clone(sym)
						context.allocator = prev_a
						_studio.ide.rename_is_local = is_loc
						widgets.buf_set(_studio.ide.rename_buf[:], sym)
						_studio.ide.rename_bar_open  = true
						_studio.ide.rename_bar_focus = true
					}
				}
			}
		case "cmd:goto_def":
			if has_act_cmd {
				act_t := &_studio.tabs[_studio.active_tab]
				if sym, rec, _, ok_s := extract_symbol_at_offset(_ide_synced_src(&_studio.ide, act_t.buf), _studio.ide.cursor_pos, context.temp_allocator); ok_s && sym != "" {
					osym := _get_cached_outline_symbols_for_buf(act_t.buf, &_studio.ide)
					_jump_to_definition_by_ident(act_t, sym, rec, osym, false, _studio.ide.caret_line, _studio.ide.cursor_pos)
				}
			}
		case "cmd:find_refs":
			if has_act_cmd {
				act_t := &_studio.tabs[_studio.active_tab]
				if sym, rec, _, ok_s := extract_symbol_at_offset(_c_buf_string(act_t.buf), _studio.ide.cursor_pos, context.temp_allocator); ok_s && sym != "" {
					_request_refs_for_symbol(act_t, sym, rec)
				}
			}
		case "cmd:extract_proc":
			if has_act_cmd && !is_protected_readonly_script_path(_studio.tabs[_studio.active_tab].abs_path) && _studio.ide.sel_start != _studio.ide.sel_end {
				widgets.buf_set(_studio.ide.extract_proc_buf[:], "extracted_step")
				_studio.ide.extract_popup_open  = true
				_studio.ide.extract_popup_focus = true
			}
		case "cmd:toggle_inlay":
			_studio.ide.hide_inlay_hints = !_studio.ide.hide_inlay_hints
		case "cmd:toggle_lens":
			_studio.show_error_lens = !_studio.show_error_lens
			_studio.ide.hide_codelens = !_studio.ide.hide_codelens
		case "cmd:hotswap":
			if !flush_and_trigger_hot_swap() && _studio.relaunch_cb != nil {
				_studio.relaunch_cb()
			}
		}
	}
	_ = c.int(0)
}

// Returns true when `diag_file` belongs to engine-internal source (`haati/engine/` or `haati/editor/`)
// while the user is editing a gameplay/project script outside the engine internals.
@(private = "file")
_draw_sibling_diag_banner :: proc(diags: []Studio_Diagnostic, active_abs: string) -> bool {
	if len(diags) == 0 do return false
	sib: Studio_Diagnostic
	sib_cnt := 0
	for d in diags {
		if diagnostic_matches_active_file(d.file, active_abs) do continue
		if d.is_warning && diagnostic_is_engine_internal(d.file, active_abs) do continue
		if sib_cnt == 0 || (sib.is_warning && !d.is_warning) {
			sib = d
		}
		sib_cnt += 1
	}
	if sib_cnt == 0 do return false

	st := thm.studio_tokens()
	col := sib.is_warning ? st.diag_warn_fg : st.diag_err_fg
	ic  := sib.is_warning ? icons.ICON_MD_WARNING : icons.ICON_MD_ERROR
	im.PushStyleColorImVec4(.ChildBg, thm.with_alpha(col, 0.14))
	if im.BeginChild("##studio_sibling_diag_banner", {0, 0}, {.Borders, .AutoResizeY}, {.NoScrollbar, .NoScrollWithMouse}) {
		im.AlignTextToFramePadding()
		short_msg := widgets.utf8_safe_prefix(sib.message, 90)
		widgets.text_coloredf(col, "%s %d problem(s) in %s:%d:%d — %s", ic, sib_cnt, filepath.base(sib.file), sib.line, sib.column, short_msg)
		im.SameLine(0, 10)
		if im.SmallButton("Jump to File & Line##sib_jmp_btn") {
			_jump_studio_to_diagnostic(sib)
		}
	}
	im.EndChild()
	im.PopStyleColor()
	return true
}
draw_embedded_script_panel :: proc(abs_or_rel_path: string, size: im.Vec2 = {0, 0}, embedded_in_blueprint: bool = false) -> (req_save: bool, req_hotswap: bool) {
	_ensure_zoom_init()
	p  := thm.palette()
	io := im.GetIO()

	target_norm := _studio.last_emb_norm
	if abs_or_rel_path != "" {
		if abs_or_rel_path != _studio.last_emb_arg || target_norm == "" {
			norm_abs := resolve_workspace_path(abs_or_rel_path, context.temp_allocator)
			prev_a := context.allocator
			context.allocator = runtime.default_allocator()
			if _studio.last_emb_arg  != "" do delete(_studio.last_emb_arg)
			if _studio.last_emb_norm != "" do delete(_studio.last_emb_norm)
			_studio.last_emb_arg    = strings.clone(abs_or_rel_path)
			_studio.last_emb_norm   = strings.clone(norm_abs)
			_studio.emb_user_closed = false
			context.allocator = prev_a
			target_norm = _studio.last_emb_norm
			// Load into tabs quietly WITHOUT hijacking `_studio.active_tab` if Code Studio
			// already has a restored/active script tab open!
			if len(_studio.tabs) == 0 {
				_ = open_file_in_studio(norm_abs)
			} else {
				_ = _ensure_tab_loaded_background(norm_abs)
			}
		}
	}

	emb_tab_idx := -1
	if target_norm != "" {
		for &tb, ti in _studio.tabs {
			if engine.paths_equal(tb.abs_path, target_norm) {
				emb_tab_idx = ti
				break
			}
		}
		if emb_tab_idx < 0 && !_studio.emb_user_closed && os.exists(target_norm) {
			if len(_studio.tabs) == 0 {
				if open_file_in_studio(target_norm) {
					for &tb, ti in _studio.tabs {
						if engine.paths_equal(tb.abs_path, target_norm) {
							emb_tab_idx = ti
							break
						}
					}
				}
			} else {
				emb_tab_idx = _ensure_tab_loaded_background(target_norm)
			}
		}
	} else if _studio.active_tab >= 0 && _studio.active_tab < len(_studio.tabs) {
		emb_tab_idx = _studio.active_tab
	}

	snap := read_checker_snapshot(context.temp_allocator)
	_studio.emb_full_focused = false
	if im.BeginChild("##emb_full_script_host", size, {.Borders}) {
		_studio.emb_full_focused     = im.IsWindowFocused({.ChildWindows})
		_studio.emb_full_focus_frame = gfx.frame_index + 1
		if _studio.emb_full_focused && im.IsKeyPressed(.F2, false) {
			_cycle_next_diagnostic(snap, io.KeyShift ? -1 : 1)
		}
		has_emb := emb_tab_idx >= 0 && emb_tab_idx < len(_studio.tabs)
		emb_is_core := has_emb && is_protected_readonly_script_path(_studio.tabs[emb_tab_idx].abs_path)
		if embedded_in_blueprint {
			if has_emb && !emb_is_core && _studio.emb_full_focused && io.KeyCtrl && !io.KeyAlt && im.IsKeyPressed(.S, false) && !save_handled_this_frame() {
				mark_save_handled_this_frame()
				req_save = true
			}
			if !has_emb || emb_is_core do im.BeginDisabled()
			if has_emb {
				emb_t := &_studio.tabs[emb_tab_idx]
				if _draw_snippets_toolbar_button("##emb_full_snippets_pop", &emb_t.buf, &_studio.embedded_ide, &emb_t.dirty, emb_t.title, STUDIO_MIN_BUF_CAP) && !emb_is_core {
					_notify_buffer_edited(_c_buf_string(emb_t.buf), false, emb_t.pkg_dir, false, emb_t.abs_path)
				}
				im.SameLine()
				_ = _draw_packages_toolbar_popup("##emb_full_packages_pop", &_studio.emb_pkg_tree, _studio.emb_pkg_search[:], emb_t, &_studio.embedded_ide)
				im.SameLine()
			}
			if !has_emb || emb_is_core do im.EndDisabled()
		} else {
			if !has_emb || emb_is_core do im.BeginDisabled()
			if im.Button(fmt.ctprintf("%s Save File (Ctrl+S)", icons.ICON_MD_SAVE)) {
				if has_emb && !emb_is_core {
					st_t := &_studio.tabs[emb_tab_idx]
					if _save_studio_tab_to_disk(st_t, true) {
						req_save = true
					} else {
						if _studio.refactor_notice != "" do delete(_studio.refactor_notice, runtime.default_allocator())
						_studio.refactor_notice        = fmt.aprintf("Could not save '%s' (read-only or write failed).", st_t.title, allocator = runtime.default_allocator())
						_studio.refactor_notice_is_err = true
						_studio.refactor_notice_until  = im.GetTime() + 6.0
					}
				}
			}
			im.SameLine()
			im.PushStyleColorImVec4(.Button, thm.with_alpha(p.accent, 0.28))
			if im.Button(fmt.ctprintf("%s Save & Hot-Swap (F7)", icons.ICON_MD_BOLT)) {
				if has_emb && !emb_is_core {
					st_t := &_studio.tabs[emb_tab_idx]
					if _save_studio_tab_to_disk(st_t, true) {
						req_save = true
						req_hotswap = true
					} else {
						if _studio.refactor_notice != "" do delete(_studio.refactor_notice, runtime.default_allocator())
						_studio.refactor_notice        = fmt.aprintf("Could not save '%s' (read-only or write failed).", st_t.title, allocator = runtime.default_allocator())
						_studio.refactor_notice_is_err = true
						_studio.refactor_notice_until  = im.GetTime() + 6.0
					}
				}
			}
			im.PopStyleColor()
			if has_emb {
				im.SameLine()
				emb_t := &_studio.tabs[emb_tab_idx]
				if _draw_snippets_toolbar_button("##emb_full_snippets_pop", &emb_t.buf, &_studio.embedded_ide, &emb_t.dirty, emb_t.title, STUDIO_MIN_BUF_CAP) && !emb_is_core {
					_notify_buffer_edited(_c_buf_string(emb_t.buf), false, emb_t.pkg_dir, false, emb_t.abs_path)
				}
				im.SameLine()
				_ = _draw_packages_toolbar_popup("##emb_full_packages_pop", &_studio.emb_pkg_tree, _studio.emb_pkg_search[:], emb_t, &_studio.embedded_ide)
			}
			if !has_emb || emb_is_core do im.EndDisabled()
		}

		if has_emb {
			act_emb := &_studio.tabs[emb_tab_idx]
			if act_emb.uid != _studio.pending_emb_tab_uid {
				_clear_ide_pending_restore(&_studio.embedded_ide)
				_free_ide_surface_cache(&_studio.embedded_ide)
				_studio.embedded_ide = {
					ac_dismissed_pos     = -1,
					cmd_jump_offset      = _clamp_utf8_boundary(_c_buf_string(act_emb.buf), act_emb.cursor_pos),
					pending_scroll_y     = act_emb.scroll_y,
					has_pending_scroll_y = true,
				}
				_studio.pending_emb_tab_uid = act_emb.uid
				_notify_buffer_edited(_c_buf_string(act_emb.buf), false, act_emb.pkg_dir, false, act_emb.abs_path)
			} else if _studio.emb_full_focused && snap.checked_file != "" && !engine.paths_equal(snap.checked_file, act_emb.abs_path) {
				_notify_buffer_edited(_c_buf_string(act_emb.buf), false, act_emb.pkg_dir, false, act_emb.abs_path)
			}
			if !embedded_in_blueprint {
				im.SameLine()
				if emb_is_core do im.BeginDisabled()
				_draw_undo_redo_buttons(&act_emb.buf, &_studio.embedded_ide, &act_emb.dirty, act_emb.pkg_dir, false, "emb_full")
				if emb_is_core do im.EndDisabled()
			}
		} else {
			_studio.pending_emb_tab_uid = 0
		}

		if !embedded_in_blueprint { im.SameLine() }
		if im.Button(fmt.ctprintf("%s Find (Ctrl+F)", icons.ICON_MD_SEARCH)) {
			_studio.embedded_ide.find_open       = !_studio.embedded_ide.find_open
			_studio.embedded_ide.find_focus_next = _studio.embedded_ide.find_open
		}
		im.SameLine()
		_draw_zoom_pill_controls("emb_full")
		im.SameLine()
		_draw_checker_and_hot_pills(snap)
		im.Separator()

		if has_emb {
			act := &_studio.tabs[emb_tab_idx]
			outline_syms := _get_cached_outline_symbols_for_buf(act.buf, &_studio.embedded_ide)
			// Compact Symbol Jump strip
			im.TextColored(p.text_muted, "%s", fmt.ctprintf("%s%s:", act.title, act.dirty ? " *" : ""))
			im.SameLine()
			widgets.text_disabledf("Ln %d, Col %d", max(_studio.embedded_ide.caret_line, 1), max(_studio.embedded_ide.caret_col, 1))
			if len(outline_syms) > 0 {
				im.SameLine()
				im.TextDisabled("| Procs:")
				max_pills := min(len(outline_syms), 6)
				for si in 0 ..< max_pills {
					sym := outline_syms[si]
					im.SameLine()
					if im.SmallButton(fmt.ctprintf("%s##emb_sym_%d", sym.name, si)) {
						_jump_to_tab_line(act, sym.line)
					}
				}
			}

			_resolve_emb_tab :: proc(target_norm: string) -> ^_Tab_Doc {
				if target_norm != "" {
					for &tb in _studio.tabs {
						if engine.paths_equal(tb.abs_path, target_norm) do return &tb
					}
					return nil
				}
				return (_studio.active_tab >= 0 && _studio.active_tab < len(_studio.tabs)) ? &_studio.tabs[_studio.active_tab] : nil
			}
			emb_diags := (snap.checked_file == "" || engine.paths_equal(snap.checked_file, act.abs_path)) ? snap.diagnostics : nil
			_ = _draw_sibling_diag_banner(emb_diags, act.abs_path)
			// _draw_sibling_diag_banner can open a new tab and reallocate _studio.tabs.
			act = _resolve_emb_tab(target_norm)
			if act != nil && emb_is_core {
				_draw_core_script_warning_banner(&act.core_warn_dismissed, false, "emb_core")
			}

			_, _, _, _, hot_stderr := engine.hot_cartridge_status()
			has_err_area := len(emb_diags) > 0 || hot_stderr != ""
			err_h: f32 = has_err_area ? 116.0 : 28.0
			emb_refs_h: f32 = refs_tray_is_open() ? 120.0 : 0.0
			ed_h := max(im.GetContentRegionAvail().y - err_h - emb_refs_h - 6.0, 110.0)
			if act != nil {
				im.PushIDInt(i32(act.uid + 100000))
				emb_surf_edited := _draw_syntax_code_surface(
					"##emb_full_code_surf",
					&act.buf,
					{0, ed_h},
					emb_diags,
					&_studio.embedded_ide,
					pins           = nil,
					is_scoped_body = false,
					scroll_to_line = &act.scroll_line,
					dirty          = &act.dirty,
					pkg_dir        = act.pkg_dir,
					active_file    = act.abs_path,
					read_only      = emb_is_core,
					tab_id         = u64(act.uid),
				)
				im.PopID()
				act.cursor_pos = _studio.embedded_ide.cursor_pos
				act.scroll_y   = _studio.embedded_ide.last_scroll_y
				if emb_surf_edited {
					act.dirty = true
					_notify_buffer_edited(_c_buf_string(act.buf), false, act.pkg_dir, false, act.abs_path)
				}
				if _studio.embedded_ide.req_refs_ident != "" {
					_request_refs_for_symbol(act, _studio.embedded_ide.req_refs_ident, _studio.embedded_ide.req_refs_rec)
					act = _resolve_emb_tab(target_norm)
				}
				if act != nil && _studio.embedded_ide.req_jump_ident != "" {
					_jump_to_definition_by_ident(act, _studio.embedded_ide.req_jump_ident, _studio.embedded_ide.req_jump_rec, outline_syms, true, _studio.embedded_ide.caret_line, _studio.embedded_ide.req_jump_offset)
					// _jump_to_definition_by_ident may open a new tab and reallocate _studio.tabs.
					act = _resolve_emb_tab(target_norm)
				}
			}
			if emb_refs_h > 0 {
				draw_references_tray(emb_refs_h, true, act != nil ? act.abs_path : target_norm)
				// draw_references_tray may open a new tab and reallocate _studio.tabs.
				act = _resolve_emb_tab(target_norm)
			}
			if snap.stage == .Pending_Syntax && hot_stderr == "" {
				widgets.text_disabledf("Typing... waiting %.2fs idle before checking problems", get_problem_check_delay_sec())
			} else if !has_err_area && snap.stage != .Compiler_Error && snap.stage != .Syntax_Error {
				im.TextColored(p.status_success, icons.ICON_MD_CHECK + " 0 Compiler Problems")
			} else if !has_err_area {
				im.TextColored(p.status_error, "%s", fmt.ctprintf("%s Typecheck Error — click status pill or Save", icons.ICON_MD_ERROR))
			} else {
				if im.BeginChild("##emb_full_diags", {0, 0}, {.Borders}) {
					if act != nil {
						_draw_surface_diagnostics_panel("emb_full_diag", emb_diags, &_studio.embedded_ide, act, hot_stderr, 68.0, true, true)
					}
				}
				im.EndChild()
			}
		} else if _studio.emb_user_closed && target_norm != "" {
			im.Spacing()
			im.TextDisabled("Script tab was closed in Odin Micro-Studio.")
			if im.Button(fmt.ctprintf("%s Reopen Script Buffer", icons.ICON_MD_REFRESH)) {
				_studio.emb_user_closed = false
				_ = open_file_in_studio(target_norm)
			}
		} else {
			im.TextDisabled("Bake or save this `.bodin` script to open its full Odin source here.")
		}
	}
	im.EndChild()
	return req_save, req_hotswap
}
