package code_studio

// Scoped Node/Proc popup micro-IDE, Call-Site Impact Refactor Queue, embedded scoped editor & Scratchpad surface.

import "base:runtime"
import "core:fmt"
import "core:hash"
import "core:os"
import "core:path/filepath"
import "core:strings"
import cc "haati:editor/code_canvas"
import "haati:editor/icons"
import intel "haati:editor/odin_intel"
import thm "haati:editor/theme"
import "haati:editor/widgets"
import wnd "haati:editor/window"
import "haati:engine"
import gfx "haati:engine/gfx"
import im "haati:external/odin-imgui"

@(private = "file")
_clear_scoped_strings :: #force_inline proc() {
	_clear_scoped_state(&_scoped)
}

@(private = "file")
_clear_scoped_refactor :: proc(s: ^_Scoped_Popup_State) {
	if s == nil do return
	prev_alloc := context.allocator
	context.allocator = runtime.default_allocator()
	defer context.allocator = prev_alloc
	for &rf in s.refactor_files {
		if rf.file_abs   != "" do delete(rf.file_abs)
		if rf.file_title != "" do delete(rf.file_title)
		if rf.pkg_dir    != "" do delete(rf.pkg_dir)
		if len(rf.buf) > 0 do delete(rf.buf)
		_clear_ide_pending_restore(&rf.ide)
		_free_ide_surface_cache(&rf.ide)
	}
	delete(s.refactor_files)
	for rs in s.refactor_sites {
		if rs.before_line != "" do delete(rs.before_line)
	}
	delete(s.refactor_sites)
	if s.pending_default_arg != "" do delete(s.pending_default_arg)
	s.refactor_files      = nil
	s.refactor_sites      = nil
	s.refactor_active     = false
	s.refactor_active_idx = -1
	s.pending_default_arg = ""
}

@(private = "package")
_clear_scoped_state :: proc(s: ^_Scoped_Popup_State) {
	prev_alloc := context.allocator
	context.allocator = runtime.default_allocator()
	defer context.allocator = prev_alloc
	_clear_scoped_refactor(s)
	if s.title             != "" do delete(s.title)
	if s.signature_banner  != "" do delete(s.signature_banner)
	if s.backing_file_abs  != "" do delete(s.backing_file_abs)
	if s.backing_pkg_dir   != "" do delete(s.backing_pkg_dir)
	if s.backing_proc_name != "" do delete(s.backing_proc_name)
	if s.full_file_cache   != "" do delete(s.full_file_cache)
	if s.orig_proc_name    != "" do delete(s.orig_proc_name)
	if s.orig_sig_key      != "" do delete(s.orig_sig_key)
	if s.status_note       != "" do delete(s.status_note)
	if s.scoped_pkg_name   != "" do delete(s.scoped_pkg_name)
	for p in s.pins {
		delete(p.name)
		delete(p.odin_type)
	}
	clear(&s.pins)
	_clear_ide_pending_restore(&s.ide)
	_free_ide_surface_cache(&s.ide)
	s.title              = ""
	s.signature_banner   = ""
	s.backing_file_abs   = ""
	s.backing_pkg_dir    = ""
	s.backing_proc_name  = ""
	s.full_file_cache    = ""
	s.orig_proc_name     = ""
	s.orig_sig_key       = ""
	s.status_note        = ""
	s.status_is_err       = false
	s.read_only           = false
	s.is_core_script      = false
	s.core_warn_dismissed = false
	s.is_snippet_preview  = false
	s.is_full_decl       = false
	s.full_commit_cb     = nil
	s.clone_cb           = nil
	s.clone_user_ptr     = nil
	s.dock_split_cb      = nil
	s.dock_user_ptr      = nil
	s.is_graph_node      = false
	s.node_uid           = 0
	s.commit_cb          = nil
	s.commit_user_ptr    = nil
	s.using_toggle_cb    = nil
	s.using_query_cb     = nil
	s.using_search_buf   = {}
	s.orig_decl_s_line     = 0
	s.scoped_viewport_mode = false
	s.scoped_min_line      = 0
	s.scoped_max_line      = 0
	s.scoped_total_lines   = 0
	s.scoped_pkg_name      = ""
	s.scoped_import_count  = 0
	s.focused              = false
	s.ide                  = {ac_dismissed_pos = -1, cmd_jump_offset = -1}
}

@(private = "file")
_scan_pkg_and_imports :: proc(src: string, alloc := context.temp_allocator) -> (pkg_name: string, import_count: int) {
	in_block_comment := false
	line_idx := 0
	for raw_ln in strings.split_lines(src, context.temp_allocator) {
		line_idx += 1
		if line_idx > 240 do break
		ln := strings.trim_space(strings.trim_suffix(raw_ln, "\r"))
		if in_block_comment {
			if strings.contains(ln, "*/") do in_block_comment = false
			continue
		}
		if strings.has_prefix(ln, "/*") {
			if !strings.contains(ln, "*/") do in_block_comment = true
			continue
		}
		if ln == "" || strings.has_prefix(ln, "//") || strings.has_prefix(ln, "#+") do continue
		if pkg_name == "" && strings.has_prefix(ln, "package ") {
			rest := strings.trim_space(ln[len("package "):])
			end := 0
			for end < len(rest) && rest[end] != ' ' && rest[end] != '\t' && rest[end] != '/' {
				end += 1
			}
			if end > 0 do pkg_name = strings.clone(rest[:end], alloc)
			continue
		}
		if strings.has_prefix(ln, "import ") || strings.has_prefix(ln, "import\"") {
			import_count += 1
		}
	}
	return
}

@(private = "file")
_scoped_slice_current_decl :: proc(s: ^_Scoped_Popup_State, alloc := context.temp_allocator) -> string {
	full := _c_buf_string(s.buf)
	if !s.scoped_viewport_mode do return full
	if s.ide.canvas_init && s.ide.canvas.folds.scoped_active {
		n_ln := max(cc.pt_line_count(&s.ide.canvas.pt), 1)
		lo_ln := clamp(s.ide.canvas.folds.scoped_min_line, 1, n_ln)
		hi_ln := clamp(s.ide.canvas.folds.scoped_max_line, lo_ln, n_ln)
		b0, _ := cc.pt_line_bounds(&s.ide.canvas.pt, lo_ln)
		_, b1 := cc.pt_line_bounds(&s.ide.canvas.pt, hi_ln)
		b0 = clamp(b0, 0, len(full))
		b1 = clamp(b1, b0, len(full))
		return strings.clone(full[b0:b1], alloc)
	}
	if s.orig_proc_name != "" {
		if sl, ok := extract_full_odin_procedure_decl(full, s.orig_proc_name, alloc); ok {
			txt := sl.full_decl_text
			sl.full_decl_text = ""
			destroy_proc_full_decl_slice(&sl, alloc)
			return txt
		}
	}
	return full
}

@(private = "file")
_activate_scoped_viewport :: proc(s: ^_Scoped_Popup_State, full_src: string, start_line, end_line, start_off: int) {
	if s == nil do return
	_copy_to_c_buf_grow(&s.buf, full_src, STUDIO_MIN_BUF_CAP)
	_ensure_ide_canvas_ready(&s.ide, &s.buf, s.read_only, 0)
	tot := max(cc.pt_line_count(&s.ide.canvas.pt), 1)
	s_ln := clamp(start_line, 1, tot)
	e_ln := clamp(end_line, s_ln, tot)
	cc.fold_map_set_scope(&s.ide.canvas.folds, true, s_ln, e_ln, tot)
	s_off := clamp(start_off, 0, cc.pt_len(&s.ide.canvas.pt))
	cc.canvas_set_cursor(&s.ide.canvas, s_off)
	s.ide.cursor_pos = s_off

	pkg_nm, imp_cnt := _scan_pkg_and_imports(full_src, runtime.default_allocator())
	prev_a := context.allocator
	context.allocator = runtime.default_allocator()
	if s.scoped_pkg_name != "" do delete(s.scoped_pkg_name)
	s.scoped_pkg_name      = pkg_nm
	s.scoped_import_count  = imp_cnt
	s.scoped_viewport_mode = true
	s.scoped_min_line      = s_ln
	s.scoped_max_line      = e_ln
	s.scoped_total_lines   = tot
	context.allocator = prev_a
}
@(private = "file")
_proc_sig_fingerprint :: proc(
	name:      string,
	params:    []Parsed_Proc_Param,
	results:   []Parsed_Proc_Param,
	allocator := context.temp_allocator,
) -> string {
	sb := strings.builder_make(0, 128, allocator)
	strings.write_string(&sb, name)
	strings.write_byte(&sb, '(')
	for pr, pi in params {
		if pi > 0 do strings.write_byte(&sb, ',')
		if pr.is_ref do strings.write_byte(&sb, '^')
		strings.write_string(&sb, pr.name)
		strings.write_byte(&sb, ':')
		strings.write_string(&sb, pr.type_expr)
	}
	strings.write_string(&sb, ")->(")
	for rs, ri in results {
		if ri > 0 do strings.write_byte(&sb, ',')
		if rs.is_ref do strings.write_byte(&sb, '^')
		strings.write_string(&sb, rs.name)
		strings.write_byte(&sb, ':')
		strings.write_string(&sb, rs.type_expr)
	}
	strings.write_byte(&sb, ')')
	return strings.to_string(sb)
}

@(private = "file")
_push_scoped_checker_overlays :: proc(spliced_backing: string = "") {
	list := make([dynamic]Dirty_File_Overlay, 0, len(_studio.tabs) + len(_scoped.refactor_files) + 1, context.temp_allocator)
	seen := make(map[string]bool, 16, context.temp_allocator)

	if spliced_backing != "" && _scoped.backing_file_abs != "" {
		norm_b := resolve_workspace_path(_scoped.backing_file_abs, context.temp_allocator)
		append(&list, Dirty_File_Overlay{
			abs_path = norm_b,
			code     = spliced_backing,
			is_bodin = strings.has_suffix(strings.to_lower(norm_b, context.temp_allocator), ".bodin"),
		})
		seen[strings.to_lower(norm_b, context.temp_allocator)] = true
	}
	if _scoped.refactor_active {
		for &rf in _scoped.refactor_files {
			if rf.file_abs == "" do continue
			norm_r := resolve_workspace_path(rf.file_abs, context.temp_allocator)
			r_key := strings.to_lower(norm_r, context.temp_allocator)
			if seen[r_key] do continue
			append(&list, Dirty_File_Overlay{
				abs_path = norm_r,
				code     = _c_buf_string(rf.buf),
				is_bodin = rf.is_bodin,
			})
			seen[r_key] = true
		}
	}
	for &t in _studio.tabs {
		if !t.dirty || t.abs_path == "" do continue
		t_key := strings.to_lower(t.abs_path, context.temp_allocator)
		if seen[t_key] do continue
		append(&list, Dirty_File_Overlay{
			abs_path = t.abs_path,
			code     = _c_buf_string(t.buf),
			is_bodin = strings.has_suffix(strings.to_lower(t.abs_path, context.temp_allocator), ".bodin"),
		})
		seen[t_key] = true
	}
	set_checker_dirty_overlays(list[:])
}

@(private = "package")
_notify_scoped_popup_edited :: proc(force_compiler_now: bool = false) {
	if _scoped.is_snippet_preview do return
	buf_str := _c_buf_string(_scoped.buf)
	if _scoped.scoped_viewport_mode {
		if _scoped.ide.canvas_init && _scoped.ide.canvas.folds.scoped_active {
			_scoped.scoped_min_line    = _scoped.ide.canvas.folds.scoped_min_line
			_scoped.scoped_max_line    = _scoped.ide.canvas.folds.scoped_max_line
			_scoped.scoped_total_lines = max(cc.pt_line_count(&_scoped.ide.canvas.pt), 1)
		}
		eff_pkg := _scoped.backing_pkg_dir != "" ? _scoped.backing_pkg_dir : "haati/hot_scripts"
		_push_scoped_checker_overlays(buf_str)
		submit_async_check(buf_str, false, eff_pkg, force_compiler_now, _scoped.backing_file_abs)
		submit_async_autocomplete_index(buf_str, false, eff_pkg)
		return
	}
	if _scoped.is_graph_node {
		vfile := _scoped.backing_file_abs != "" ? _scoped.backing_file_abs : (_scoped.is_full_decl ? SCOPED_NODE_DECL_VIRTUAL_FILE : "")
		eff_pkg := _scoped.backing_pkg_dir != "" ? _scoped.backing_pkg_dir : "haati/hot_scripts"
		_notify_buffer_edited(buf_str, !_scoped.is_full_decl, eff_pkg, force_compiler_now, vfile)
		return
	}
	if _scoped.is_full_decl && _scoped.full_file_cache != "" && _scoped.orig_proc_name != "" {
		if spliced, ok := splice_full_odin_procedure_decl(_scoped.full_file_cache, _scoped.orig_proc_name, buf_str, context.temp_allocator); ok {
			_push_scoped_checker_overlays(spliced)
			submit_async_check(spliced, false, _scoped.backing_pkg_dir, force_compiler_now, _scoped.backing_file_abs)
			submit_async_autocomplete_index(spliced, false, _scoped.backing_pkg_dir != "" ? _scoped.backing_pkg_dir : "haati/hot_scripts")
			return
		}
		_push_scoped_checker_overlays("")
		submit_async_check(buf_str, false, _scoped.backing_pkg_dir, force_compiler_now, _scoped.backing_file_abs)
		submit_async_autocomplete_index(buf_str, false, _scoped.backing_pkg_dir != "" ? _scoped.backing_pkg_dir : "haati/hot_scripts")
		return
	}
	_notify_buffer_edited(buf_str, true, _scoped.backing_pkg_dir, force_compiler_now, _scoped.backing_file_abs)
}
// =============================================================================
// Public Openers: Scoped Node Popup, Scoped `.odin` Procedure Popup, & Full File
// =============================================================================

// Returns true iff the open Scoped Popup backs a real saveable target (graph node or `.odin` file),
// distinguishing saveable popups from detached "Unlock Scratch Edit" sandboxes.
@(private = "package")
_scoped_is_saveable :: #force_inline proc() -> bool {
	return _scoped.is_graph_node || _scoped.backing_file_abs != ""
}

// Flushes any unsaved edits in the currently open Scoped Popup before opening a different target.
// Returns false if the user has pending syntax errors or an active refactor queue that blocked commit.
@(private = "file")
_flush_dirty_scoped_before_reopen :: proc() -> bool {
	if _scoped.open && _scoped.refactor_active do return false
	if !_scoped.open || !_scoped.dirty || _scoped.read_only || _scoped.is_snippet_preview do return true
	if !_scoped_is_saveable() {
		// Detached scratch edit has no backing file/node to commit to; allow clean reopen.
		_scoped.dirty = false
		return true
	}
	_commit_scoped_popup(false)
	return !_scoped.dirty && !_scoped.refactor_active
}

open_scoped_node_popup :: proc(
	node_uid:         int,
	node_title:       string,
	signature_banner: string,
	pins:             []Scoped_Pin_Badge,
	initial_body:     string,
	commit_cb:        Scoped_Node_Commit_Fn,
	user_ptr:         rawptr = nil,
	is_full_decl:     bool = false,
	full_commit_cb:   Scoped_Full_Node_Commit_Fn = nil,
	dock_split_cb:    Scoped_Dock_Split_Fn = nil,
	dock_user_ptr:    rawptr = nil,
	backing_file_abs: string = "",
	proc_name:        string = "",
) {
	if !_flush_dirty_scoped_before_reopen() do return
	prev_alloc := context.allocator
	context.allocator = runtime.default_allocator()
	defer context.allocator = prev_alloc
	_clear_scoped_strings()

	_scoped.open             = true
	_scoped.just_opened      = true
	_scoped.is_graph_node    = true
	_scoped.is_full_decl     = is_full_decl
	_scoped.node_uid         = node_uid
	_scoped.title            = strings.clone(node_title)
	_scoped.signature_banner = strings.clone(signature_banner)
	_scoped.commit_cb        = commit_cb
	_scoped.commit_user_ptr  = user_ptr
	_scoped.full_commit_cb   = full_commit_cb
	_scoped.dock_split_cb    = dock_split_cb
	_scoped.dock_user_ptr    = dock_user_ptr
	_scoped.dirty            = false

	for pin in pins {
		append(&_scoped.pins, Scoped_Pin_Badge{
			name      = strings.clone(pin.name),
			odin_type = strings.clone(pin.odin_type),
			pass_mode = pin.pass_mode,
			is_output = pin.is_output,
		})
	}

	// If a real backing `.odin` file exists containing `proc_name`, open in Native
	// `code_canvas.Fold_Map` Scoped Full-File Viewport Mode (real package, imports & CBOR offsets)!
	if backing_file_abs != "" {
		resolved := resolve_workspace_path(backing_file_abs, context.temp_allocator)
		pkg_dir := _infer_pkg_dir(resolved, context.temp_allocator)
		_scoped.backing_file_abs = strings.clone(resolved)
		_scoped.backing_pkg_dir  = strings.clone(pkg_dir)
		is_core := is_engine_script_path(resolved)
		is_ro   := is_protected_readonly_script_path(resolved)
		_scoped.is_core_script = is_core
		_scoped.read_only      = is_ro

		if is_full_decl && strings.has_suffix(strings.to_lower(resolved, context.temp_allocator), ".odin") && proc_name != "" {
			src_str, has_open := get_open_tab_text(resolved, context.temp_allocator)
			if !has_open {
				if raw, rerr := os.read_entire_file(resolved, context.temp_allocator); rerr == nil {
					src_str = string(raw)
					has_open = true
				}
			}
			if has_open && src_str != "" {
				if sliced, ok := extract_full_odin_procedure_decl(src_str, proc_name, context.temp_allocator); ok {
					defer destroy_proc_full_decl_slice(&sliced, context.temp_allocator)
					_scoped.backing_proc_name = strings.clone(proc_name)
					_scoped.orig_proc_name    = strings.clone(sliced.proc_name)
					_scoped.orig_sig_key      = strings.clone(_proc_sig_fingerprint(sliced.proc_name, sliced.params[:], sliced.results[:], context.temp_allocator))
					_scoped.orig_decl_s_line  = sliced.decl_start_line
					_scoped.full_file_cache   = strings.clone(src_str)
					_scoped.read_only         = is_ro
					end_ln := sliced.decl_start_line + strings.count(sliced.full_decl_text, "\n")
					_activate_scoped_viewport(&_scoped, src_str, sliced.decl_start_line, end_ln, sliced.decl_start_off)
					_notify_scoped_popup_edited(false)
					return
				}
			}
		}
	}

	_copy_to_c_buf_grow(&_scoped.buf, initial_body, SCOPED_MIN_BUF_CAP)
	_notify_scoped_popup_edited(false)
}

open_scoped_proc_popup :: proc(
	title:           string,
	abs_or_rel_file: string,
	proc_name:       string,
	clone_cb:        Scoped_Clone_To_Bodin_Fn = nil,
	clone_user_ptr:  rawptr = nil,
) -> bool {
	if !_flush_dirty_scoped_before_reopen() do return false
	resolved := resolve_workspace_path(abs_or_rel_file, context.temp_allocator)
	src_str, has_open := get_open_tab_text(resolved, context.temp_allocator)
	if !has_open {
		raw, rerr := os.read_entire_file(resolved, context.temp_allocator)
		if rerr != nil do return false
		src_str = string(raw)
	}

	sliced, ok := extract_full_odin_procedure_decl(src_str, proc_name, context.temp_allocator)
	if !ok {
		open_file_in_studio(resolved)
		wnd.open("odin_micro_studio")
		return true
	}
	defer destroy_proc_full_decl_slice(&sliced, context.temp_allocator)

	pkg_dir := _infer_pkg_dir(resolved, context.temp_allocator)
	is_core := is_engine_script_path(resolved)
	is_ro   := is_protected_readonly_script_path(resolved)
	end_ln  := sliced.decl_start_line + strings.count(sliced.full_decl_text, "\n")
	{
		prev_a := context.allocator
		context.allocator = runtime.default_allocator()
		_clear_scoped_strings()
		_scoped.open                = true
		_scoped.just_opened         = true
		_scoped.is_graph_node       = false
		_scoped.is_full_decl        = true
		_scoped.read_only           = is_ro
		_scoped.is_core_script      = is_core
		_scoped.core_warn_dismissed = false
		_scoped.clone_cb            = clone_cb
		_scoped.clone_user_ptr      = clone_user_ptr
		_scoped.title               = strings.clone(title)
		_scoped.signature_banner    = strings.clone(sliced.proc_name)
		_scoped.backing_file_abs    = strings.clone(resolved)
		_scoped.backing_pkg_dir     = strings.clone(pkg_dir)
		_scoped.backing_proc_name   = strings.clone(proc_name)
		_scoped.orig_proc_name      = strings.clone(sliced.proc_name)
		_scoped.orig_sig_key        = strings.clone(_proc_sig_fingerprint(sliced.proc_name, sliced.params[:], sliced.results[:], context.temp_allocator))
		_scoped.orig_decl_s_line    = sliced.decl_start_line
		_scoped.full_file_cache     = strings.clone(src_str)
		_scoped.dirty               = false
		context.allocator = prev_a
	}

	_activate_scoped_viewport(&_scoped, src_str, sliced.decl_start_line, end_ln, sliced.decl_start_off)
	_notify_scoped_popup_edited(false)
	return true
}
open_readonly_snippet_popup :: proc(
	title:          string,
	snippet_code:   string,
	clone_cb:       Scoped_Clone_To_Bodin_Fn = nil,
	clone_user_ptr: rawptr = nil,
) {
	if !_flush_dirty_scoped_before_reopen() do return
	prev_alloc := context.allocator
	context.allocator = runtime.default_allocator()
	defer context.allocator = prev_alloc
	_clear_scoped_strings()

	_scoped.open               = true
	_scoped.just_opened        = true
	_scoped.read_only          = true
	_scoped.is_snippet_preview = true
	_scoped.is_full_decl       = true
	_scoped.clone_cb           = clone_cb
	_scoped.clone_user_ptr     = clone_user_ptr
	_scoped.title              = strings.clone(title)
	_scoped.signature_banner   = strings.clone(title)
	_scoped.dirty              = false

	_copy_to_c_buf_grow(&_scoped.buf, snippet_code, SCOPED_MIN_BUF_CAP)
}
// =============================================================================
// 1. Scoped Function-Node Popup Micro-IDE (Call once per frame from Editor Root / Graph)
// =============================================================================

@(private = "file")
_toggle_scoped_enlarge :: proc() {
	_scoped.enlarged          = !_scoped.enlarged
	_scoped.apply_enlarge_pos = true
}
@(private = "file")
_scoped_set_status_note :: proc(msg: string, is_err: bool) {
	prev_alloc := context.allocator
	context.allocator = runtime.default_allocator()
	defer context.allocator = prev_alloc
	if _scoped.status_note != "" do delete(_scoped.status_note)
	_scoped.status_note   = msg != "" ? strings.clone(msg) : ""
	_scoped.status_is_err = is_err
}

@(private = "file")
_default_literal_for_odin_type :: proc(t_expr: string, def_expr: string, allocator := context.temp_allocator) -> string {
	if strings.trim_space(def_expr) != "" do return strings.clone(strings.trim_space(def_expr), allocator)
	t := strings.trim_space(t_expr)
	if strings.has_prefix(t, "^") || strings.has_prefix(t, "[]") || t == "rawptr" || t == "cstring" {
		return strings.clone("nil", allocator)
	}
	switch t {
	case "bool":
		return strings.clone("false", allocator)
	case "f32", "f64":
		return strings.clone("0.0", allocator)
	case "i8", "u8", "i16", "u16", "i32", "u32", "i64", "u64", "int", "uint", "byte":
		return strings.clone("0", allocator)
	case "string":
		return strings.clone("\"\"", allocator)
	case "[2]f32":
		return strings.clone("{0, 0}", allocator)
	case "[3]f32":
		return strings.clone("{0, 0, 0}", allocator)
	case "[4]f32":
		return strings.clone("{0, 0, 0, 0}", allocator)
	}
	return strings.clone("{}", allocator)
}

@(private = "file")
_scoped_walk_writable_scripts :: proc(dir: string, out: ^[dynamic]string, seen: ^map[string]bool, depth: int) {
	if depth > 4 || dir == "" || !os.is_dir(dir) do return
	h, err := os.open(dir)
	if err != nil do return
	entries, rerr := os.read_dir(h, -1, context.temp_allocator)
	os.close(h)
	if rerr != nil do return

	for e in entries {
		lo_nm := strings.to_lower(e.name, context.temp_allocator)
		if strings.has_prefix(e.name, ".") || lo_nm == "external" || lo_nm == "library" || lo_nm == "builds" {
			continue
		}
		full, _ := filepath.join({dir, e.name}, context.temp_allocator)
		norm := resolve_workspace_path(full, context.temp_allocator)
		if engine.os_entry_is_dir(e.type, full) {
			_scoped_walk_writable_scripts(full, out, seen, depth + 1)
			continue
		}
		if !(strings.has_suffix(lo_nm, ".odin") || strings.has_suffix(lo_nm, ".bodin")) do continue
		if is_protected_readonly_script_path(norm) do continue
		k := strings.to_lower(norm, context.temp_allocator)
		if !seen[k] {
			seen[k] = true
			append(out, norm)
		}
	}
}

@(private = "file")
_scoped_focus_refactor_site :: proc(site_idx: int) {
	if site_idx < 0 || site_idx >= len(_scoped.refactor_sites) do return
	_scoped.refactor_active_idx = site_idx
	for &rf in _scoped.refactor_files {
		rf.ide.conflict_line      = 0
		rf.ide.conflict_col_start = 0
		rf.ide.conflict_col_end   = 0
	}
	site := _scoped.refactor_sites[site_idx]
	if site.file_idx >= 0 && site.file_idx < len(_scoped.refactor_files) {
		rf := &_scoped.refactor_files[site.file_idx]
		rf.scroll_line            = site.line
		rf.ide.cmd_jump_line      = site.line
		rf.ide.cmd_jump_col       = max(site.col, 1)
		rf.ide.conflict_line      = site.line
		rf.ide.conflict_col_start = max(site.col, 1)
		rf.ide.conflict_col_end   = max(site.end_col, site.col + 4)
	}
}

@(private = "file")
_scoped_scan_refactor_impact :: proc(new_decl: string) -> (sig_valid: bool, site_count: int) {
	new_name, new_params, new_results, _, parsed_ok := parse_odin_proc_decl_header(new_decl, context.temp_allocator)
	if !parsed_ok {
		_scoped_set_status_note("Invalid Odin procedure declaration syntax.", true)
		return false, 0
	}
	_scoped_set_status_note("", false)
	new_key := _proc_sig_fingerprint(new_name, new_params, new_results, context.temp_allocator)
	if new_key == _scoped.orig_sig_key {
		return true, 0
	}

	_clear_scoped_refactor(&_scoped)
	orig_param_count := 0
	if orig_s, o_ok := extract_full_odin_procedure_decl(_scoped.full_file_cache, _scoped.orig_proc_name, context.temp_allocator); o_ok {
		orig_param_count = len(orig_s.params)
		destroy_proc_full_decl_slice(&orig_s, context.temp_allocator)
	}
	if len(new_params) > orig_param_count && len(new_params) > 0 {
		last_p := new_params[len(new_params) - 1]
		def_s := _default_literal_for_odin_type(last_p.type_expr, last_p.default_expr, context.temp_allocator)
		prev_alloc := context.allocator
		context.allocator = runtime.default_allocator()
		_scoped.pending_default_arg = strings.clone(def_s)
		context.allocator = prev_alloc
	}

	spliced_backing, sp_ok := splice_full_odin_procedure_decl(_scoped.full_file_cache, _scoped.orig_proc_name, new_decl, context.temp_allocator)
	if !sp_ok do spliced_backing = _scoped.full_file_cache

	cand_paths := make([dynamic]string, 0, 24, context.temp_allocator)
	seen_paths := make(map[string]bool, 32, context.temp_allocator)
	if _scoped.backing_file_abs != "" {
		norm_b := resolve_workspace_path(_scoped.backing_file_abs, context.temp_allocator)
		seen_paths[strings.to_lower(norm_b, context.temp_allocator)] = true
		append(&cand_paths, norm_b)
	}
	for &t in _studio.tabs {
		if t.abs_path == "" do continue
		norm_t := resolve_workspace_path(t.abs_path, context.temp_allocator)
		if is_protected_readonly_script_path(norm_t) do continue
		kt := strings.to_lower(norm_t, context.temp_allocator)
		if !seen_paths[kt] {
			seen_paths[kt] = true
			append(&cand_paths, norm_t)
		}
	}
	if proj_root := engine.active_project_root(); proj_root != "" {
		_scoped_walk_writable_scripts(proj_root, &cand_paths, &seen_paths, 0)
	} else {
		repo_root := engine.resolve_repo_root(context.temp_allocator)
		for rel_r in ([2]string{"assets/scripts", "haati/hot_scripts"}) {
			abs_r, _ := filepath.join({repo_root, rel_r}, context.temp_allocator)
			_scoped_walk_writable_scripts(abs_r, &cand_paths, &seen_paths, 0)
		}
	}

	backing_norm := resolve_workspace_path(_scoped.backing_file_abs, context.temp_allocator)
	prev_alloc := context.allocator
	context.allocator = runtime.default_allocator()
	defer context.allocator = prev_alloc

	for fp in cand_paths {
		src_raw := ""
		if engine.paths_equal(fp, backing_norm) {
			src_raw = spliced_backing
		} else if tab_src, is_open := get_open_tab_text(fp, context.temp_allocator); is_open {
			src_raw = tab_src
		} else if raw, rerr := os.read_entire_file(fp, context.temp_allocator); rerr == nil {
			src_raw = string(raw)
		}
		if src_raw == "" || !strings.contains(src_raw, _scoped.orig_proc_name) do continue

		orig_uses_tabs := detect_odin_hard_tabs(src_raw)
		clean_src, _ := strings.replace_all(src_raw, "\r\n", "\n", context.temp_allocator)
		sites := find_odin_proc_call_sites(clean_src, fp, _scoped.orig_proc_name, context.temp_allocator)
		if len(sites) == 0 do continue

		rf := _Refactor_File_Buf{
			file_abs   = strings.clone(fp),
			file_title = strings.clone(filepath.base(fp)),
			pkg_dir    = strings.clone(_infer_pkg_dir(fp, context.temp_allocator)),
			ide        = {ac_dismissed_pos = -1, cmd_jump_offset = -1},
			is_bodin   = strings.has_suffix(strings.to_lower(fp, context.temp_allocator), ".bodin"),
			uses_tabs  = orig_uses_tabs,
		}
		_copy_to_c_buf_grow(&rf.buf, clean_src, STUDIO_MIN_BUF_CAP)
		f_idx := len(_scoped.refactor_files)
		append(&_scoped.refactor_files, rf)

		for cs in sites {
			append(&_scoped.refactor_sites, _Refactor_Site_Ref{
				file_idx    = f_idx,
				line        = cs.line,
				col         = cs.col,
				end_col     = cs.end_col,
				before_line = strings.clone(cs.line_text),
				reviewed    = false,
			})
		}
	}

	if len(_scoped.refactor_sites) > 0 {
		_scoped.refactor_active = true
		_scoped_focus_refactor_site(0)
		_push_scoped_checker_overlays(spliced_backing)
		submit_async_check(spliced_backing, false, _scoped.backing_pkg_dir, true, _scoped.backing_file_abs)
		return true, len(_scoped.refactor_sites)
	}
	return true, 0
}

@(private = "file")
_scoped_autofill_default_args :: proc() {
	decl_now := _scoped_slice_current_decl(&_scoped, context.temp_allocator)
	new_name, new_params, _, _, parsed_ok := parse_odin_proc_decl_header(decl_now, context.temp_allocator)
	if !parsed_ok do return

	orig_param_count := 0
	if orig_s, o_ok := extract_full_odin_procedure_decl(_scoped.full_file_cache, _scoped.orig_proc_name, context.temp_allocator); o_ok {
		orig_param_count = len(orig_s.params)
		destroy_proc_full_decl_slice(&orig_s, context.temp_allocator)
	}
	has_new_param := _scoped.pending_default_arg != "" && len(new_params) > orig_param_count
	has_rename    := new_name != "" && new_name != _scoped.orig_proc_name
	if !has_new_param && !has_rename do return

	for &rf in _scoped.refactor_files {
		cur := _c_buf_string(rf.buf)
		sites := find_odin_proc_call_sites(cur, rf.file_abs, _scoped.orig_proc_name, context.temp_allocator)
		if len(sites) == 0 do continue

		// Build atomic non-overlapping Text_Edits (callee ident rename + arg insertion) so nested calls
		// like `bar(foobar(foobar(1)))` and multiline trailing `//` comments never shift or corrupt spans!
		edits := make([dynamic]intel.Text_Edit, 0, len(sites) * 2, context.temp_allocator)
		for cs in sites {
			if cs.close_off < cs.open_off || cs.close_off >= len(cur) || cur[cs.close_off] != ')' do continue
			if has_rename && cs.callee_end_off > cs.callee_start_off && cs.callee_end_off <= len(cur) &&
			   cur[cs.callee_start_off:cs.callee_end_off] == _scoped.orig_proc_name {
				append(&edits, intel.Text_Edit{
					start_off = cs.callee_start_off,
					end_off   = cs.callee_end_off,
					new_text  = new_name,
				})
			}
			if has_new_param && cs.arg_count == orig_param_count {
				if cs.arg_count == 0 {
					append(&edits, intel.Text_Edit{
						start_off = cs.close_off,
						end_off   = cs.close_off,
						new_text  = _scoped.pending_default_arg,
					})
				} else if cs.last_arg_end_off >= cs.open_off + 1 && cs.last_arg_end_off <= cs.close_off {
					tail := cur[cs.last_arg_end_off:cs.close_off]
					// Check whether `tail` already has a trailing comma outside comments.
					has_comma := false
					in_lc := false
					bc_d := 0
					for ti := 0; ti < len(tail); ti += 1 {
						c := tail[ti]
						if in_lc {
							if c == '\n' do in_lc = false
							continue
						}
						if bc_d > 0 {
							if c == '/' && ti + 1 < len(tail) && tail[ti + 1] == '*' { bc_d += 1; ti += 1; continue }
							if c == '*' && ti + 1 < len(tail) && tail[ti + 1] == '/' { bc_d -= 1; ti += 1; continue }
							continue
						}
						if c == '/' && ti + 1 < len(tail) {
							if tail[ti + 1] == '/' { in_lc = true; ti += 1; continue }
							if tail[ti + 1] == '*' { bc_d = 1; ti += 1; continue }
						}
						if c == ',' { has_comma = true; break }
					}
					if has_comma {
						// Multiline call with trailing comma (possibly followed by `// note\n`):
						// insert before `)` after any newline so we NEVER glue onto a `//` comment!
						ins_txt := strings.index_byte(tail, '\n') >= 0 \
							? fmt.tprintf("\t%s,\n", _scoped.pending_default_arg) \
							: fmt.tprintf(" %s", _scoped.pending_default_arg)
						append(&edits, intel.Text_Edit{
							start_off = cs.close_off,
							end_off   = cs.close_off,
							new_text  = ins_txt,
						})
					} else {
						// Insert `, <default>` immediately after the last argument expression (before any trailing `//` comment).
						append(&edits, intel.Text_Edit{
							start_off = cs.last_arg_end_off,
							end_off   = cs.last_arg_end_off,
							new_text  = fmt.tprintf(", %s", _scoped.pending_default_arg),
						})
					}
				}
			}
		}
		if len(edits) > 0 {
			patched := intel.apply_text_edits(cur, edits[:], context.temp_allocator)
			_copy_to_c_buf_grow(&rf.buf, patched, STUDIO_MIN_BUF_CAP)
			rf.dirty                  = true
			rf.ide.conflict_line      = 0
			rf.ide.conflict_col_start = 0
			rf.ide.conflict_col_end   = 0
			s_rf := _c_buf_string(rf.buf)
			_arm_ide_restore(&rf.ide, s_rf, 0)
		}
	}
	for &rs in _scoped.refactor_sites {
		rs.reviewed = true
	}
	_notify_scoped_popup_edited(true)
}

@(private = "file")
_scoped_commit_all_files_to_disk :: proc(updated_backing: string, new_proc_name: string, new_sig_key: string, trigger_hot_swap: bool) {
	body_now := _scoped_slice_current_decl(&_scoped, context.temp_allocator)
	backing_norm := resolve_workspace_path(_scoped.backing_file_abs, context.temp_allocator)
	backing_written_from_rf := false
	final_backing := updated_backing

	for &rf in _scoped.refactor_files {
		is_backing_rf := engine.paths_equal(resolve_workspace_path(rf.file_abs, context.temp_allocator), backing_norm)
		if !rf.dirty && !is_backing_rf {
			continue
		}
		rf_src := _c_buf_string(rf.buf)
		if is_backing_rf {
			// When renamed, `_scoped_scan_refactor_impact` already placed `new_proc_name` in `rf.buf`.
			// Try splicing `new_proc_name` first, then fall back to `_scoped.orig_proc_name`.
			if new_proc_name != "" {
				if spliced_new, sok_n := splice_full_odin_procedure_decl(rf_src, new_proc_name, body_now, context.temp_allocator); sok_n {
					rf_src = spliced_new
				} else if spliced_rf, sok := splice_full_odin_procedure_decl(rf_src, _scoped.orig_proc_name, body_now, context.temp_allocator); sok {
					rf_src = spliced_rf
				} else if !rf.dirty {
					rf_src = updated_backing
				}
			} else if spliced_rf, sok := splice_full_odin_procedure_decl(rf_src, _scoped.orig_proc_name, body_now, context.temp_allocator); sok {
				rf_src = spliced_rf
			} else if !rf.dirty {
				rf_src = updated_backing
			}
			backing_written_from_rf = true
		}
		if is_protected_readonly_script_path(rf.file_abs) {
			_scoped_set_status_note(fmt.tprintf("Refused to overwrite protected script '%s'.", filepath.base(rf.file_abs)), true)
			return
		}
		disk_src := format_studio_buffer_for_disk(rf_src, rf.uses_tabs, context.temp_allocator)
		if !engine.os_write_file_atomic(rf.file_abs, transmute([]u8)disk_src) {
			_scoped_set_status_note(fmt.tprintf("Failed to write caller file '%s' to disk.", filepath.base(rf.file_abs)), true)
			return
		}
		reload_file_tab_from_disk(rf.file_abs)
		if is_backing_rf {
			final_backing = disk_src
		}
		if _studio.bodin_saved_cb != nil {
			low_rf := strings.to_lower(rf.file_abs, context.temp_allocator)
			is_bd  := strings.has_suffix(low_rf, ".bodin")
			has_bd := strings.has_suffix(low_rf, ".odin") && os.exists(fmt.tprintf("%s.bodin", rf.file_abs[:len(rf.file_abs) - 5]))
			if is_bd || has_bd do _studio.bodin_saved_cb(rf.file_abs, false)
		}
	}

	if !backing_written_from_rf {
		if is_protected_readonly_script_path(_scoped.backing_file_abs) {
			_scoped_set_status_note("Refused to overwrite protected script file.", true)
			return
		}
		disk_backing := format_studio_buffer_for_disk(updated_backing, detect_odin_hard_tabs(_scoped.full_file_cache), context.temp_allocator)
		if !engine.os_write_file_atomic(_scoped.backing_file_abs, transmute([]u8)disk_backing) {
			_scoped_set_status_note("Failed to write procedure changes to disk.", true)
			return
		}
		reload_file_tab_from_disk(_scoped.backing_file_abs)
		final_backing = disk_backing
		if _studio.bodin_saved_cb != nil {
			low_bk := strings.to_lower(_scoped.backing_file_abs, context.temp_allocator)
			is_bd  := strings.has_suffix(low_bk, ".bodin")
			has_bd := strings.has_suffix(low_bk, ".odin") && os.exists(fmt.tprintf("%s.bodin", _scoped.backing_file_abs[:len(_scoped.backing_file_abs) - 5]))
			if is_bd || has_bd do _studio.bodin_saved_cb(_scoped.backing_file_abs, false)
		}
	} else if _scoped.scoped_viewport_mode {
		// Sync the live viewport buffer with the disk-written refactored backing file so subsequent
		// saves in the still-open popup never overwrite patched call sites with stale `_scoped.buf`.
		disp_src, new_c := normalize_tabs_preserving_cursor(final_backing, _scoped.ide.cursor_pos, context.temp_allocator)
		_copy_to_c_buf_grow(&_scoped.buf, disp_src, STUDIO_MIN_BUF_CAP)
		_arm_ide_restore(&_scoped.ide, disp_src, min(new_c, len(disp_src)))
	}

	prev_alloc := context.allocator
	context.allocator = runtime.default_allocator()
	delete(_scoped.full_file_cache)
	_scoped.full_file_cache = strings.clone(final_backing)
	if new_proc_name != "" {
		delete(_scoped.backing_proc_name)
		delete(_scoped.orig_proc_name)
		delete(_scoped.signature_banner)
		_scoped.backing_proc_name = strings.clone(new_proc_name)
		_scoped.orig_proc_name    = strings.clone(new_proc_name)
		_scoped.signature_banner  = strings.clone(new_proc_name)
	}
	if new_sig_key != "" {
		delete(_scoped.orig_sig_key)
		_scoped.orig_sig_key = strings.clone(new_sig_key)
	}
	context.allocator = prev_alloc

	_clear_scoped_refactor(&_scoped)
	_scoped.dirty = false
	_scoped_set_status_note("", false)
	_sync_dirty_checker_overlays()
	_notify_scoped_popup_edited(true)
	if trigger_hot_swap {
		if _studio.relaunch_cb != nil {
			_studio.relaunch_cb()
		}
	}
}

@(private = "package")
_commit_scoped_popup :: proc(trigger_hot_swap: bool) {
	if _scoped.read_only || !_scoped_is_saveable() do return
	if _scoped.backing_file_abs != "" && is_protected_readonly_script_path(_scoped.backing_file_abs) {
		_scoped_set_status_note("Protected engine/plugin script is read-only.", true)
		return
	}
	// Per-frame dedupe prevents `main.odin` menu shortcut + local Ctrl+S button poll from
	// firing `_commit_scoped_popup` twice on the same frame and bypassing Refactor Review.
	@(static) _last_scoped_commit_frame: i32
	if im.GetCurrentContext() != nil {
		cur_f := im.GetFrameCount()
		if cur_f != 0 && cur_f == _last_scoped_commit_frame do return
		_last_scoped_commit_frame = cur_f
	}
	body_now := _scoped_slice_current_decl(&_scoped, context.temp_allocator)
	full_now := _c_buf_string(_scoped.buf)
	if _scoped.is_graph_node {
		if _scoped.is_full_decl && _scoped.full_commit_cb != nil {
			ok, err_msg := _scoped.full_commit_cb(_scoped.node_uid, body_now, trigger_hot_swap, _scoped.commit_user_ptr)
			if !ok {
				_scoped_set_status_note(err_msg != "" ? err_msg : "Failed to parse procedure declaration.", true)
				return
			}
			if _scoped.scoped_viewport_mode && _scoped.backing_file_abs != "" && !_scoped.is_core_script {
				prev_a := context.allocator
				context.allocator = runtime.default_allocator()
				if _scoped.full_file_cache != "" do delete(_scoped.full_file_cache)
				_scoped.full_file_cache = strings.clone(full_now)
				context.allocator = prev_a
			}
			_scoped_set_status_note("", false)
			_scoped.dirty = false
			return
		}
		if _scoped.commit_cb != nil {
			_scoped.commit_cb(_scoped.node_uid, body_now, trigger_hot_swap, _scoped.commit_user_ptr)
		}
		_scoped.dirty = false
		return
	}

	if _scoped.backing_file_abs != "" && _scoped.backing_proc_name != "" {
		if _scoped.is_full_decl {
			new_name, new_params, new_results, _, parsed_ok := parse_odin_proc_decl_header(body_now, context.temp_allocator)
			if !parsed_ok {
				_scoped_set_status_note("Fix procedure declaration syntax before committing.", true)
				return
			}
			new_key := _proc_sig_fingerprint(new_name, new_params, new_results, context.temp_allocator)
			updated_full := full_now
			if !_scoped.scoped_viewport_mode {
				spliced, sp_ok := splice_full_odin_procedure_decl(_scoped.full_file_cache, _scoped.orig_proc_name, body_now, context.temp_allocator)
				if !sp_ok {
					_scoped_set_status_note("Could not match procedure declaration in backing file.", true)
					return
				}
				updated_full = spliced
			}
			if !_scoped.refactor_active {
				_, hit_cnt := _scoped_scan_refactor_impact(body_now)
				if hit_cnt > 0 {
					return // Rider-style Call-Site Impact Review Queue opened in RAM; await Commit All
				}
			}
			_scoped_commit_all_files_to_disk(updated_full, new_name, new_key, trigger_hot_swap)
			return
		}

		if updated_full, ok := splice_odin_procedure_body(_scoped.full_file_cache, _scoped.backing_proc_name, body_now, context.temp_allocator); ok {
			if engine.os_write_file_atomic(_scoped.backing_file_abs, transmute([]u8)updated_full) {
				prev_alloc := context.allocator
				context.allocator = runtime.default_allocator()
				delete(_scoped.full_file_cache)
				_scoped.full_file_cache = strings.clone(updated_full)
				context.allocator = prev_alloc
				_scoped.dirty = false
				_scoped_set_status_note("", false)
				reload_file_tab_from_disk(_scoped.backing_file_abs)
				if _studio.bodin_saved_cb != nil {
					low_bk := strings.to_lower(_scoped.backing_file_abs, context.temp_allocator)
					is_bd  := strings.has_suffix(low_bk, ".bodin")
					has_bd := strings.has_suffix(low_bk, ".odin") && os.exists(fmt.tprintf("%s.bodin", _scoped.backing_file_abs[:len(_scoped.backing_file_abs) - 5]))
					if is_bd || has_bd do _studio.bodin_saved_cb(_scoped.backing_file_abs, false)
				}
				_notify_buffer_edited(body_now, true, _scoped.backing_pkg_dir, true)
				if trigger_hot_swap {
					if _studio.relaunch_cb != nil {
						_studio.relaunch_cb()
					}
				}
			} else {
				_scoped_set_status_note("Failed to write procedure body to disk.", true)
			}
		} else {
			_scoped_set_status_note("Could not splice procedure body into backing file.", true)
		}
	}
}

draw_scoped_node_popup :: proc() {
	draw_custom_snippet_creator_modal()
	if !_scoped.open do return

	p  := thm.palette()
	vp := im.GetMainViewport()
	max_w := max(vp.WorkSize.x * 0.85, 560.0)
	max_h := max(vp.WorkSize.y * 0.85, 380.0)

	if _scoped.just_opened {
		im.SetNextWindowSize({min(880.0, max_w), min(580.0, max_h)}, .FirstUseEver)
		im.SetNextWindowPos({vp.Pos.x + vp.Size.x * 0.5, vp.Pos.y + vp.Size.y * 0.5}, .Appearing, {0.5, 0.5})
		_scoped.just_opened = false
	}

	// Apply Smart Enlarge (`92%`), Restore, OR Coupled `Ctrl+Wheel` Resize (`<= 85%` work rect)!
	if _scoped.apply_enlarge_pos {
		_scoped.apply_enlarge_pos = false
		if _scoped.enlarged {
			im.SetNextWindowPos({vp.Pos.x + vp.Size.x * 0.04, vp.Pos.y + vp.Size.y * 0.04}, .Always)
			im.SetNextWindowSize({vp.Size.x * 0.92, vp.Size.y * 0.92}, .Always)
		} else if _scoped.has_saved_rect {
			im.SetNextWindowPos(_scoped.saved_pos, .Always)
			im.SetNextWindowSize(_scoped.saved_size, .Always)
		} else {
			im.SetNextWindowPos({vp.Pos.x + vp.Size.x * 0.5, vp.Pos.y + vp.Size.y * 0.5}, .Always, {0.5, 0.5})
			im.SetNextWindowSize({min(880.0, max_w), min(580.0, max_h)}, .Always)
		}
	} else if _scoped.apply_wheel_resize {
		_scoped.apply_wheel_resize = false
		if !_scoped.enlarged && _scoped.has_saved_rect {
			im.SetNextWindowSize({clamp(_scoped.saved_size.x, 560.0, max_w), clamp(_scoped.saved_size.y, 380.0, max_h)}, .Always)
		}
	}

	ro_tag := _scoped.read_only ? " [Read-Only]" : (_scoped.is_core_script ? " [Core Engine Script]" : "")
	win_title := fmt.ctprintf("%s Scoped Odin Micro-IDE — %s%s%s###mh_scoped_node_ide", icons.ICON_MD_CODE, _scoped.title, ro_tag, (_scoped.dirty && !_scoped.read_only) ? " *" : "")
	open_flag := _scoped.open
	_scoped.focused = false
	im.PushStyleColorImVec4(.Border, p.border_strong)
	im.PushStyleVar(.WindowBorderSize, 1.0)
	if im.Begin(win_title, &open_flag, {.NoCollapse}) {
		_scoped.focused     = im.IsWindowFocused({.RootWindow, .ChildWindows})
		_scoped.focus_frame = gfx.frame_index + 1
		w_pos := im.GetWindowPos()
		w_sz  := im.GetWindowSize()
		if !_scoped.enlarged {
			_scoped.saved_pos      = w_pos
			_scoped.saved_size     = w_sz
			_scoped.has_saved_rect = true
		}

		// Floating Elevation: 2-pass soft drop shadow + crisp 2px accent left focus rail
		if bg_dl := im.GetBackgroundDrawList(); bg_dl != nil {
			im.DrawList_AddRectFilled(bg_dl, {w_pos.x - 4, w_pos.y + 4}, {w_pos.x + w_sz.x + 4, w_pos.y + w_sz.y + 10}, im.GetColorU32ImVec4({0, 0, 0, 0.14}), 10.0)
			im.DrawList_AddRectFilled(bg_dl, {w_pos.x - 1, w_pos.y + 2}, {w_pos.x + w_sz.x + 1, w_pos.y + w_sz.y + 5}, im.GetColorU32ImVec4({0, 0, 0, 0.24}), 7.0)
		}
		if fg_dl := im.GetWindowDrawList(); fg_dl != nil {
			rail_col := _scoped.read_only ? thm.with_alpha(p.status_warning, 0.72) : thm.with_alpha(p.accent, _scoped.focused ? 0.90 : 0.45)
			im.DrawList_AddRectFilled(fg_dl, {w_pos.x, w_pos.y + 1}, {w_pos.x + 2.5, w_pos.y + w_sz.y - 1}, im.GetColorU32ImVec4(rail_col))
		}

		if _scoped.focused && im.IsKeyPressed(.F11, false) {
			_toggle_scoped_enlarge()
		}

		snap := read_checker_snapshot(context.temp_allocator)
		zoom_before := _studio_zoom_val()

		// Tier 1 — Context Breadcrumb Bar (`[Scoped • package X]` + clickable `file › proc` + `Lines A–B of N`)
		{
			im.PushStyleVar(.FrameBorderSize, 0.0)
			im.PushStyleVarImVec2(.FramePadding, {6, 2})
			if _scoped.read_only {
				im.PushStyleColorImVec4(.Button, thm.with_alpha(p.status_warning, 0.20))
				im.PushStyleColorImVec4(.Text, p.status_warning)
				pill_txt := _scoped.scoped_pkg_name != "" \
					? fmt.ctprintf("%s Read-Only • package %s##sc_pill", icons.ICON_MD_LOCK, _scoped.scoped_pkg_name) \
					: fmt.ctprintf("%s Read-Only Preview##sc_pill", icons.ICON_MD_LOCK)
				im.SmallButton(pill_txt)
				im.PopStyleColor(2)
			} else if _scoped.scoped_viewport_mode {
				im.PushStyleColorImVec4(.Button, thm.with_alpha(p.accent, 0.20))
				im.PushStyleColorImVec4(.Text, p.accent)
				pkg_lbl := _scoped.scoped_pkg_name != "" ? _scoped.scoped_pkg_name : (_scoped.backing_pkg_dir != "" ? filepath.base(_scoped.backing_pkg_dir) : "odin")
				im.SmallButton(fmt.ctprintf("%s Scoped • package %s##sc_pill", icons.ICON_MD_CODE, pkg_lbl))
				im.PopStyleColor(2)
			} else {
				im.PushStyleColorImVec4(.Button, thm.with_alpha(p.status_warning, 0.16))
				im.PushStyleColorImVec4(.Text, p.text_secondary)
				im.SmallButton(fmt.ctprintf("%s Sandbox Buffer##sc_pill", icons.ICON_MD_BOLT))
				im.PopStyleColor(2)
			}

			if _scoped.backing_file_abs != "" {
				im.SameLine(0, 8)
				file_base := filepath.base(_scoped.backing_file_abs)
				proc_disp := _scoped.backing_proc_name != "" ? _scoped.backing_proc_name : _scoped.title
				im.PushStyleColorImVec4(.Button, {0, 0, 0, 0})
				im.PushStyleColorImVec4(.ButtonHovered, thm.with_alpha(p.bg_elevated, 0.85))
				im.PushStyleColorImVec4(.Text, p.text_primary)
				if im.SmallButton(fmt.ctprintf("%s  ›  %s##sc_crumb_open", file_base, proc_disp)) {
					open_file_in_studio(_scoped.backing_file_abs, max(_scoped.scoped_min_line, max(_scoped.orig_decl_s_line, 1)))
					wnd.open("odin_micro_studio")
				}
				im.PopStyleColor(3)
				widgets.tooltip("Click to open the full backing `.odin` file in Odin Micro-Studio")
			}

			if _scoped.scoped_viewport_mode && _scoped.scoped_total_lines > 0 {
				rng_txt := fmt.ctprintf("Lines %d–%d of %d", _scoped.scoped_min_line, _scoped.scoped_max_line, _scoped.scoped_total_lines)
				rng_w := im.CalcTextSize(rng_txt).x
				if av_x := im.GetContentRegionAvail().x; av_x > rng_w + 16.0 {
					im.SameLine(im.GetCursorPosX() + av_x - rng_w - 4.0)
				} else {
					im.SameLine()
				}
				widgets.text_coloredf(p.text_muted, "Lines %d–%d of %d", _scoped.scoped_min_line, _scoped.scoped_max_line, _scoped.scoped_total_lines)
			}
			im.PopStyleVar(2)
		}

		// Tier 2 — Compact Grouped Borderless Toolbar
		im.PushStyleVar(.FrameBorderSize, 0.0)
		if _scoped.read_only {
			if im.Button(fmt.ctprintf("%s Copy", icons.ICON_MD_CONTENT_COPY)) {
				im.SetClipboardText(fmt.ctprintf("%s", _scoped_slice_current_decl(&_scoped, context.temp_allocator)))
				_scoped_set_status_note("Copied Odin code to clipboard.", false)
			}

			if _scoped.clone_cb != nil {
				im.SameLine()
				im.PushStyleColorImVec4(.Button, thm.with_alpha(p.accent, 0.34))
				if im.Button(fmt.ctprintf("%s Fork & Edit as Custom Odin", icons.ICON_MD_EDIT)) {
					src_txt := _scoped_slice_current_decl(&_scoped, context.temp_allocator)
					cb := _scoped.clone_cb
					uptr := _scoped.clone_user_ptr
					open_flag = false
					cb(src_txt, uptr)
				}
				im.PopStyleColor()
				widgets.tooltip("1-click fork into your writable Blueprint script as an editable `@(node)` / Odin_Function_Node")
			}

			im.SameLine()
			if im.Button(fmt.ctprintf("%s Unlock Scratch Edit", icons.ICON_MD_CODE)) {
				// Detach strictly into an isolated in-RAM scratch buffer so unlocking a protected
				// engine/plugin file can NEVER overwrite the real backing `.odin` file on disk!
				scratch_src := strings.clone(_scoped_slice_current_decl(&_scoped, context.temp_allocator), context.temp_allocator)
				_scoped.read_only            = false
				_scoped.is_core_script       = false
				_scoped.is_graph_node        = false
				_scoped.commit_cb            = nil
				_scoped.full_commit_cb       = nil
				_scoped.is_snippet_preview   = false
				_scoped.scoped_viewport_mode = false
				_scoped.scoped_min_line      = 0
				_scoped.scoped_max_line      = 0
				_scoped.scoped_total_lines   = 0
				prev_a := context.allocator
				context.allocator = runtime.default_allocator()
				if _scoped.backing_file_abs  != "" do delete(_scoped.backing_file_abs)
				if _scoped.backing_pkg_dir   != "" do delete(_scoped.backing_pkg_dir)
				if _scoped.backing_proc_name != "" do delete(_scoped.backing_proc_name)
				if _scoped.full_file_cache   != "" do delete(_scoped.full_file_cache)
				_scoped.backing_file_abs  = ""
				_scoped.backing_pkg_dir   = ""
				_scoped.backing_proc_name = ""
				_scoped.full_file_cache   = ""
				context.allocator = prev_a
				_copy_to_c_buf_grow(&_scoped.buf, scratch_src, SCOPED_MIN_BUF_CAP)
				if _scoped.ide.canvas_init {
					cc.fold_map_set_scope(&_scoped.ide.canvas.folds, false, 1, 1, 1)
					cc.canvas_reset_text(&_scoped.ide.canvas, scratch_src, false)
					_scoped.ide.canvas.read_only = false
				}
				_scoped.ide.cache_valid = false
				_scoped.dirty = false
				_scoped_set_status_note("Detached into RAM scratch buffer (protected file untouched — use Save as Snippet or Fork).", false)
			}
			widgets.tooltip("Copy into a detached in-RAM scratch buffer to experiment freely without modifying the engine file")

			im.SameLine()
			if im.Button(fmt.ctprintf("%s Save as Snippet", icons.ICON_MD_ADD)) {
				open_custom_snippet_creator(_scoped.title, _scoped_slice_current_decl(&_scoped, context.temp_allocator))
			}
			widgets.tooltip("Save this code into your persistent User Snippet Library & Autocomplete")

			im.SameLine()
			_draw_zoom_pill_controls("scoped")
		} else {
			saveable_now := _scoped_is_saveable()
			can_apply := saveable_now && snap.stage != .Syntax_Error
			if !can_apply do im.BeginDisabled()
			im.PushStyleColorImVec4(.Button, thm.with_alpha(p.accent, 0.32))
			if im.Button(fmt.ctprintf("%s Apply & Hot-Swap (F7)", icons.ICON_MD_PLAY_ARROW)) {
				_commit_scoped_popup(true)
			}
			im.PopStyleColor()
			if !can_apply do im.EndDisabled()
			widgets.tooltip(saveable_now ? "Validate changes, review any affected call sites, bake, and hot-swap!" : "Detached scratch buffer has no backing file — use Save as Snippet")

			im.SameLine()
			if !saveable_now do im.BeginDisabled()
			if im.Button(fmt.ctprintf("%s Save (Ctrl+S)", icons.ICON_MD_SAVE)) || (saveable_now && _scoped.focused && im.GetIO().KeyCtrl && im.IsKeyPressed(.S, false)) {
				_commit_scoped_popup(false)
			}
			if !saveable_now do im.EndDisabled()
			widgets.tooltip(saveable_now ? "Apply changes without triggering a full rebuild yet" : "Detached scratch buffer has no backing file — use Save as Snippet")

			im.SameLine()
			_draw_undo_redo_buttons(&_scoped.buf, &_scoped.ide, &_scoped.dirty, _scoped.backing_pkg_dir, !_scoped.scoped_viewport_mode && !_scoped.is_full_decl, "scoped")

			im.SameLine()
			if im.Button(fmt.ctprintf("%s Find", icons.ICON_MD_SEARCH)) {
				_scoped.ide.find_open       = !_scoped.ide.find_open
				_scoped.ide.find_focus_next = _scoped.ide.find_open
			}
			widgets.tooltip("Toggle inline Find & Replace bar (`Ctrl+F`)")

			im.SameLine()
			if _draw_snippets_toolbar_button("##scoped_snippets_pop", &_scoped.buf, &_scoped.ide, &_scoped.dirty, _scoped.title, _scoped.scoped_viewport_mode ? STUDIO_MIN_BUF_CAP : SCOPED_MIN_BUF_CAP) {
				_notify_scoped_popup_edited(false)
			}

			im.SameLine()
			_draw_zoom_pill_controls("scoped")
		}

		// Right-aligned Smart Enlarge, Dock to Split Pane, & Full Studio controls
		btn_right_w: f32 = 114.0
		if _scoped.dock_split_cb != nil do btn_right_w += 118.0
		if _scoped.backing_file_abs != "" do btn_right_w += 114.0
		if avail_x := im.GetContentRegionAvail().x; avail_x > btn_right_w + 12.0 {
			im.SameLine(im.GetCursorPosX() + avail_x - btn_right_w)
		} else {
			im.SameLine()
		}

		if _scoped.dock_split_cb != nil {
			if im.Button(fmt.ctprintf("%s Dock Split", icons.ICON_MD_DOCK)) {
				dcb := _scoped.dock_split_cb
				duptr := _scoped.dock_user_ptr
				_commit_scoped_popup(false)
				if !_scoped.dirty && !_scoped.refactor_active {
					open_flag = false
					dcb(duptr)
				}
			}
			widgets.tooltip("Switch Blueprint Studio to Split: Graph + Fn and dock this procedure cleanly into the bottom pane")
			im.SameLine()
		}

		enlarge_lbl := _scoped.enlarged \
			? fmt.ctprintf("%s Restore", icons.ICON_MD_DOCK) \
			: fmt.ctprintf("%s Enlarge", icons.ICON_MD_OPEN_IN_FULL)
		im.PushStyleColorImVec4(.Button, _scoped.enlarged ? thm.with_alpha(p.accent, 0.34) : thm.with_alpha(p.accent, 0.16))
		if im.Button(enlarge_lbl) {
			_toggle_scoped_enlarge()
		}
		im.PopStyleColor()
		widgets.tooltip("Smart Enlarge (`F11`): Expand popup to 92% of screen or restore compact size")

		if _scoped.backing_file_abs != "" {
			im.SameLine()
			if im.Button(fmt.ctprintf("%s Full File", icons.ICON_MD_OPEN_IN_NEW)) {
				open_file_in_studio(_scoped.backing_file_abs, max(_scoped.scoped_min_line, max(_scoped.orig_decl_s_line, 1)))
				wnd.open("odin_micro_studio")
			}
			widgets.tooltip("Open the full file in Odin Micro-Studio")
		}
		im.PopStyleVar() // FrameBorderSize

		if !_scoped.is_snippet_preview {
			// Compute filtered diagnostics up-front so header checker pill reflects only active-scope diagnostics!
			pill_snap := snap
			if _scoped.scoped_viewport_mode && len(snap.diagnostics) > 0 {
				lo_p := max(_scoped.scoped_min_line, 1)
				hi_p := max(_scoped.scoped_max_line, lo_p)
				pm := make([dynamic]Studio_Diagnostic, 0, len(snap.diagnostics), context.temp_allocator)
				for d in snap.diagnostics {
					if !diagnostic_matches_active_file(d.file, _scoped.backing_file_abs) do continue
					if d.line < lo_p || d.line > hi_p do continue
					append(&pm, d)
				}
				pill_snap.diagnostics = pm[:]
			}
			_draw_checker_and_hot_pills(pill_snap)
		}
		im.Separator()

		if _scoped.is_core_script && !_scoped.read_only {
			_draw_core_script_warning_banner(&_scoped.core_warn_dismissed, false, "scoped_core")
		}

		// Optional Blueprint Using Bar & Inline Pin Scope Chips (never a locked banner!)
		if !_scoped.read_only && !_scoped.scoped_viewport_mode {
			_draw_scoped_using_chip_bar(&_scoped, "##scoped_using_spaces_popup", "##sc_using_q")
		}
		if len(_scoped.pins) > 0 {
			im.TextDisabled("Pins:")
			for pin in _scoped.pins {
				im.SameLine()
				_draw_scoped_pin_badge(pin, true)
			}
		}

		if _scoped.status_note != "" {
			ncol := _scoped.status_is_err ? p.status_error : p.status_success
			im.TextColored(ncol, "%s", fmt.ctprintf("%s", _scoped.status_note))
		}

		// Main Editable / Read-Only Declaration Surface + Optional Rider Call-Site Review Split
		surf_diags := snap.diagnostics
		if _scoped.scoped_viewport_mode && len(snap.diagnostics) > 0 {
			// Native full-file viewport mode: filter to `[scoped_min_line ..= scoped_max_line]` WITHOUT shifting line numbers!
			lo_line := max(_scoped.scoped_min_line, 1)
			hi_line := max(_scoped.scoped_max_line, lo_line)
			mapped := make([dynamic]Studio_Diagnostic, 0, len(snap.diagnostics), context.temp_allocator)
			for d in snap.diagnostics {
				if !diagnostic_matches_active_file(d.file, _scoped.backing_file_abs) do continue
				if d.line < lo_line || d.line > hi_line do continue
				append(&mapped, d)
			}
			surf_diags = mapped[:]
		} else if _scoped.is_full_decl && !_scoped.is_graph_node && _scoped.orig_decl_s_line > 1 && _scoped.full_file_cache != "" && len(snap.diagnostics) > 0 {
			body_txt := _c_buf_string(_scoped.buf)
			scoped_lines := 1
			for bi := 0; bi < len(body_txt); bi += 1 {
				if body_txt[bi] == '\n' do scoped_lines += 1
			}
			lo_line := _scoped.orig_decl_s_line
			hi_line := lo_line + scoped_lines + 1
			mapped := make([dynamic]Studio_Diagnostic, 0, len(snap.diagnostics), context.temp_allocator)
			for d in snap.diagnostics {
				if !diagnostic_matches_active_file(d.file, _scoped.backing_file_abs) do continue
				if d.line < lo_line || d.line > hi_line do continue
				md := d
				md.line = max(d.line - (lo_line - 1), 1)
				append(&mapped, md)
			}
			surf_diags = mapped[:]
		}

		// Adaptive diagnostic tray height (`0px` when clean -> zero wasted vertical space!)
		err_panel_h: f32 = (len(surf_diags) > 0 && !_scoped.is_snippet_preview) \
			? clamp(f32(len(surf_diags)) * 24.0 + 18.0, 44.0, 140.0) \
			: 0.0
		show_top_rail := _scoped.scoped_viewport_mode && _scoped.scoped_min_line > 1
		show_bot_rail := _scoped.scoped_viewport_mode && _scoped.scoped_max_line < _scoped.scoped_total_lines
		rails_h: f32 = (show_top_rail ? 22.0 : 0.0) + (show_bot_rail ? 22.0 : 0.0)
		avail_body := im.GetContentRegionAvail()
		ref_panel_h: f32 = _scoped.refactor_active ? clamp(avail_body.y * 0.44, 180.0, 320.0) : 0.0
		code_h := max(avail_body.y - err_panel_h - ref_panel_h - rails_h - 24.0, 120.0)

		// Top Ghost Scope Aperture Rail
		if show_top_rail {
			im.PushStyleColorImVec4(.Button, thm.with_alpha(p.bg_recessed, 0.92))
			im.PushStyleColorImVec4(.ButtonHovered, thm.with_alpha(p.bg_elevated, 0.92))
			im.PushStyleColorImVec4(.Text, p.text_muted)
			im.PushStyleVar(.FrameBorderSize, 0.0)
			pkg_s := _scoped.scoped_pkg_name != "" ? _scoped.scoped_pkg_name : "odin"
			top_lbl := fmt.ctprintf("···  package %s  •  %d import(s)  •  lines 1–%d collapsed  (click for full file)  ···##sc_top_rail", pkg_s, _scoped.scoped_import_count, _scoped.scoped_min_line - 1)
			if im.Button(top_lbl, {-1, 20}) && _scoped.backing_file_abs != "" {
				open_file_in_studio(_scoped.backing_file_abs, 1)
				wnd.open("odin_micro_studio")
			}
			im.PopStyleVar()
			im.PopStyleColor(3)
		}

		_scoped.ide.is_full_decl_slice = _scoped.is_full_decl && !_scoped.scoped_viewport_mode
		surf_is_scoped := !_scoped.scoped_viewport_mode && !_scoped.is_full_decl
		if _draw_syntax_code_surface("##scoped_node_code", &_scoped.buf, {0, code_h}, surf_diags, &_scoped.ide, _scoped.pins[:], surf_is_scoped, nil, &_scoped.dirty, _scoped.backing_pkg_dir, _scoped.backing_file_abs, _scoped.read_only) {
			_scoped.dirty = true
			_notify_scoped_popup_edited(false)
		}

		// Bottom Ghost Scope Aperture Rail
		if show_bot_rail {
			im.PushStyleColorImVec4(.Button, thm.with_alpha(p.bg_recessed, 0.92))
			im.PushStyleColorImVec4(.ButtonHovered, thm.with_alpha(p.bg_elevated, 0.92))
			im.PushStyleColorImVec4(.Text, p.text_muted)
			im.PushStyleVar(.FrameBorderSize, 0.0)
			bot_lbl := fmt.ctprintf("···  lines %d–%d collapsed  (click for full file)  ···##sc_bot_rail", _scoped.scoped_max_line + 1, _scoped.scoped_total_lines)
			if im.Button(bot_lbl, {-1, 20}) && _scoped.backing_file_abs != "" {
				open_file_in_studio(_scoped.backing_file_abs, _scoped.scoped_max_line + 1)
				wnd.open("odin_micro_studio")
			}
			im.PopStyleVar()
			im.PopStyleColor(3)
		}

		if !_scoped.is_full_decl {
			im.TextColored(p.accent, "} // end node body")
			im.SameLine(0, 16)
		}
		_draw_ide_footer_telemetry(&_scoped.ide)

		// Coupled `Ctrl+Wheel` zoom + popup OS/ImGui window scaling (clamped <= 85% work rect)
		zoom_after := _studio_zoom_val()
		if abs(zoom_after - zoom_before) > 0.001 && !_scoped.enlarged && zoom_before > 0.1 {
			ratio := zoom_after / zoom_before
			cur_sz := im.GetWindowSize()
			_scoped.saved_size = {clamp(cur_sz.x * ratio, 560.0, max_w), clamp(cur_sz.y * ratio, 380.0, max_h)}
			_scoped.has_saved_rect     = true
			_scoped.apply_wheel_resize = true
		}

		// Rider-Style Signature Impact & Call-Site Review Queue
		if _scoped.refactor_active {
			im.Separator()
			im.PushStyleColorImVec4(.ChildBg, thm.with_alpha(p.status_warning, 0.07))
			if im.BeginChild("##scoped_refactor_queue", {0, ref_panel_h}, {.Borders}) {
				im.TextColored(p.status_warning, "%s", fmt.ctprintf("%s Signature Impact & Call-Site Review (%d site(s) across %d file(s))", icons.ICON_MD_WARNING, len(_scoped.refactor_sites), len(_scoped.refactor_files)))
				if _scoped.pending_default_arg != "" || _c_buf_string(_scoped.buf) != "" {
					im.SameLine()
					if im.SmallButton("Auto-Fill Default Args##rf_auto") {
						_scoped_autofill_default_args()
					}
					widgets.tooltip("Automatically insert default parameter values and/or rename call sites across reviewed buffers")
				}
				im.SameLine()
				if im.SmallButton("Cancel Review##rf_cancel") {
					_clear_scoped_refactor(&_scoped)
					_notify_scoped_popup_edited(false)
				}
				im.SameLine()
				can_commit_all := snap.stage != .Syntax_Error
				if !can_commit_all do im.BeginDisabled()
				im.PushStyleColorImVec4(.Button, thm.with_alpha(p.status_success, 0.28))
				if im.SmallButton("Commit All & Hot-Swap##rf_commit") {
					decl_now := _scoped_slice_current_decl(&_scoped, context.temp_allocator)
					new_nm, new_prms, new_rets, _, pok := parse_odin_proc_decl_header(decl_now, context.temp_allocator)
					if pok {
						new_k := _proc_sig_fingerprint(new_nm, new_prms, new_rets, context.temp_allocator)
						if _scoped.scoped_viewport_mode {
							_scoped_commit_all_files_to_disk(_c_buf_string(_scoped.buf), new_nm, new_k, true)
						} else if upd_b, sp_ok := splice_full_odin_procedure_decl(_scoped.full_file_cache, _scoped.orig_proc_name, decl_now, context.temp_allocator); sp_ok {
							_scoped_commit_all_files_to_disk(upd_b, new_nm, new_k, true)
						}
					}
				}
				im.PopStyleColor()
				if !can_commit_all do im.EndDisabled()

				if _scoped.refactor_active && len(_scoped.refactor_sites) > 0 {
					rem_ref := im.GetContentRegionAvail()
					list_w := clamp(rem_ref.x * 0.30, 190.0, 260.0)
					if im.BeginChild("##rf_site_list", {list_w, 0}, {.Borders}) {
						for rs, rsi in _scoped.refactor_sites {
							rf_title := (rs.file_idx >= 0 && rs.file_idx < len(_scoped.refactor_files)) ? _scoped.refactor_files[rs.file_idx].file_title : "file.odin"
							mark := rs.reviewed ? icons.ICON_MD_CHECK : icons.ICON_MD_EDIT
							is_sel := _scoped.refactor_active_idx == rsi
							if im.Selectable(fmt.ctprintf("%s %s:%d##rfs_%d", mark, rf_title, rs.line, rsi), is_sel) {
								_scoped_focus_refactor_site(rsi)
							}
						}
					}
					im.EndChild()
					im.SameLine()
					if im.BeginChild("##rf_site_ed", {0, 0}, {.Borders}) {
						cur_si := clamp(_scoped.refactor_active_idx, 0, len(_scoped.refactor_sites) - 1)
						cur_site := &_scoped.refactor_sites[cur_si]
						if cur_site.file_idx >= 0 && cur_site.file_idx < len(_scoped.refactor_files) {
							rf := &_scoped.refactor_files[cur_site.file_idx]
							im.TextDisabled("Before:")
							im.SameLine()
							im.TextColored(p.status_warning, "%s", fmt.ctprintf("%s", strings.trim_space(cur_site.before_line)))
							im.SameLine()
							if im.SmallButton(cur_site.reviewed ? "Reviewed##rfs_ok" : "Mark Reviewed##rfs_ok") {
								cur_site.reviewed = !cur_site.reviewed
								if cur_site.reviewed && cur_si + 1 < len(_scoped.refactor_sites) {
									_scoped_focus_refactor_site(cur_si + 1)
								}
							}
							rf_h := max(im.GetContentRegionAvail().y - 4.0, 90.0)
							if _draw_syntax_code_surface("##rf_caller_surf", &rf.buf, {0, rf_h}, snap.diagnostics, &rf.ide, nil, false, &rf.scroll_line, &rf.dirty, rf.pkg_dir, rf.file_abs, false) {
								rf.dirty = true
								cur_site.reviewed = true
								_notify_scoped_popup_edited(false)
							}
						}
					}
					im.EndChild()
				}
			}
			im.EndChild()
			im.PopStyleColor()
		}

		if len(surf_diags) > 0 && !_scoped.is_snippet_preview {
			if im.BeginChild("##scoped_node_diags", {0, 0}, {.Borders}) {
				_draw_surface_diagnostics_panel("scoped_diag", surf_diags, &_scoped.ide)
			}
			im.EndChild()
		}

		if !open_flag && _scoped.dirty && !_scoped.read_only && !_scoped.is_snippet_preview {
			open_flag = true
			_scoped.pending_close_confirm = true
		}
		if _scoped.pending_close_confirm && !im.IsPopupOpen("Unsaved Node Changes##scoped_dirty_close_modal") && !im.IsPopupOpen("", im.PopupFlags_AnyPopupId) {
			im.OpenPopup("Unsaved Node Changes##scoped_dirty_close_modal")
		}
		if im.BeginPopupModal("Unsaved Node Changes##scoped_dirty_close_modal", nil, {.AlwaysAutoResize}) {
			saveable := _scoped_is_saveable()
			if saveable {
				im.Text("This node has unsaved Odin changes. Apply before closing?")
			} else {
				im.Text("This detached scratchpad has unsaved edits (no backing file). Discard and close?")
			}
			im.Spacing()
			if saveable {
				if im.Button("Apply & Close##sc_mod_apply") {
					_scoped.pending_close_confirm = false
					_commit_scoped_popup(false)
					if !_scoped.dirty && !_scoped.refactor_active {
						open_flag = false
					}
					im.CloseCurrentPopup()
				}
				im.SameLine()
			}
			if im.Button("Discard Changes##sc_mod_disc") {
				_scoped.pending_close_confirm = false
				_scoped.dirty = false
				open_flag = false
				im.CloseCurrentPopup()
			}
			im.SameLine()
			if im.Button("Cancel##sc_mod_can") {
				_scoped.pending_close_confirm = false
				im.CloseCurrentPopup()
			}
			im.EndPopup()
		}
	}
	im.End()
	im.PopStyleVar()
	im.PopStyleColor()
	if !_scoped.just_opened {
		was_open := _scoped.open
		_scoped.open = open_flag
		if was_open && !_scoped.open {
			_clear_scoped_refactor(&_scoped)
			_sync_dirty_checker_overlays()
		}
	}
}
// =============================================================================
// Embedded Scoped Procedure / Node Editor & Embedded Full `.bodin` Script Panel
// (Hosted directly inside `Unified Graph Studio` for Split View & Script Mode!)
// =============================================================================

sync_and_draw_embedded_scoped_editor :: proc(
	target_key:       int,
	title:            string,
	signature_banner: string,
	pins:             []Scoped_Pin_Badge,
	current_body:     string,
	size:             im.Vec2 = {0, 0},
	full_decl_mode:   bool    = false,
	backing_file_abs: string  = "",
) -> (
	updated_body:     string,
	body_edited:      bool,
	trigger_hotswap:  bool,
) {
	_ensure_zoom_init()
	p := thm.palette()

	resolved_emb := backing_file_abs != "" ? resolve_workspace_path(backing_file_abs, context.temp_allocator) : ""
	emb_pkg := resolved_emb != "" ? _infer_pkg_dir(resolved_emb, context.temp_allocator) : "haati/hot_scripts"
	if emb_pkg == "" do emb_pkg = "haati/hot_scripts"
	emb_ro := resolved_emb != "" && is_protected_readonly_script_path(resolved_emb)
	cur_body_hash := hash.fnv64a(transmute([]u8)current_body)

	need_reload := _emb_scoped.node_uid != target_key || !_emb_scoped.open || _emb_scoped.is_full_decl != full_decl_mode
	if need_reload {
		prev_a := context.allocator
		context.allocator = runtime.default_allocator()
		_clear_scoped_state(&_emb_scoped)
		_emb_scoped.open                 = true
		_emb_scoped.is_graph_node        = true
		_emb_scoped.is_full_decl         = full_decl_mode
		_emb_scoped.read_only            = emb_ro
		_emb_scoped.is_core_script       = emb_ro
		_emb_scoped.node_uid             = target_key
		_emb_scoped.title                = strings.clone(title)
		_emb_scoped.signature_banner     = strings.clone(signature_banner)
		_emb_scoped.backing_file_abs     = resolved_emb != "" ? strings.clone(resolved_emb) : ""
		_emb_scoped.backing_pkg_dir      = strings.clone(emb_pkg)
		_emb_scoped.last_seen_input_hash = cur_body_hash
		_emb_scoped.just_emitted_edit    = false
		_emb_scoped.dirty                = false
		for pin in pins {
			append(&_emb_scoped.pins, Scoped_Pin_Badge{
				name      = strings.clone(pin.name),
				odin_type = strings.clone(pin.odin_type),
				pass_mode = pin.pass_mode,
				is_output = pin.is_output,
			})
		}
		_copy_to_c_buf_grow(&_emb_scoped.buf, current_body, SCOPED_MIN_BUF_CAP)
		s_now := _c_buf_string(_emb_scoped.buf)
		_notify_buffer_edited(s_now, !full_decl_mode, _emb_scoped.backing_pkg_dir, false, full_decl_mode ? SCOPED_NODE_DECL_VIRTUAL_FILE : _emb_scoped.backing_file_abs)
		context.allocator = prev_a
	} else {
		_emb_scoped.read_only      = emb_ro
		_emb_scoped.is_core_script = emb_ro
		if _emb_scoped.signature_banner != signature_banner {
			prev_a := context.allocator
			context.allocator = runtime.default_allocator()
			if _emb_scoped.signature_banner != "" do delete(_emb_scoped.signature_banner)
			_emb_scoped.signature_banner = strings.clone(signature_banner)
			context.allocator = prev_a
		}
		if _emb_scoped.just_emitted_edit {
			// Accept any caller-side normalization from our own edit on the previous frame
			// without clobbering the user's live buffer/caret.
			_emb_scoped.last_seen_input_hash = cur_body_hash
			_emb_scoped.just_emitted_edit    = false
		} else if cur_body_hash != _emb_scoped.last_seen_input_hash {
			// External mutation (Blueprint Undo/Redo/Revert/AST sync) changed the node body:
			// reload the embedded buffer so stale bytes cannot self-revert the Undo!
			_copy_to_c_buf_grow(&_emb_scoped.buf, current_body, SCOPED_MIN_BUF_CAP)
			_arm_ide_restore(&_emb_scoped.ide, current_body, _clamp_utf8_boundary(current_body, _emb_scoped.ide.cursor_pos))
			_emb_scoped.dirty                = false
			_emb_scoped.last_seen_input_hash = cur_body_hash
			_notify_buffer_edited(current_body, !full_decl_mode, _emb_scoped.backing_pkg_dir, false, full_decl_mode ? SCOPED_NODE_DECL_VIRTUAL_FILE : _emb_scoped.backing_file_abs)
		}
	}

	eff_emb_pkg := _emb_scoped.backing_pkg_dir != "" ? _emb_scoped.backing_pkg_dir : emb_pkg
	snap := read_checker_snapshot(context.temp_allocator)
	_emb_scoped.focused = false
	if im.BeginChild("##emb_scoped_host", size, {.Borders}) {
		_emb_scoped.focused     = im.IsWindowFocused({.ChildWindows})
		_emb_scoped.focus_frame = gfx.frame_index + 1
		im.PushStyleVar(.FrameBorderSize, 0.0)
		if _emb_scoped.read_only do im.BeginDisabled()
		im.PushStyleColorImVec4(.Button, thm.with_alpha(p.accent, 0.28))
		if im.Button(fmt.ctprintf("%s Bake & Hot-Swap (F7)", icons.ICON_MD_BOLT)) && !_emb_scoped.read_only {
			trigger_hotswap = true
		}
		im.PopStyleColor()
		widgets.tooltip("Save Odin code, sync `.bodin`, and compile via instant VM or native SHM Rebuild (F7)!")

		im.SameLine()
		_draw_undo_redo_buttons(&_emb_scoped.buf, &_emb_scoped.ide, &_emb_scoped.dirty, eff_emb_pkg, !full_decl_mode, "emb_sc")
		if _emb_scoped.read_only do im.EndDisabled()

		im.SameLine()
		if im.Button(fmt.ctprintf("%s Find (Ctrl+F)", icons.ICON_MD_SEARCH)) {
			_emb_scoped.ide.find_open       = !_emb_scoped.ide.find_open
			_emb_scoped.ide.find_focus_next = _emb_scoped.ide.find_open
		}
		im.SameLine()
		if _emb_scoped.read_only do im.BeginDisabled()
		if _draw_snippets_toolbar_button("##emb_scoped_snippets_pop", &_emb_scoped.buf, &_emb_scoped.ide, &_emb_scoped.dirty, _emb_scoped.title, SCOPED_MIN_BUF_CAP) && !_emb_scoped.read_only {
			body_edited = true
			_notify_buffer_edited(_c_buf_string(_emb_scoped.buf), !full_decl_mode, eff_emb_pkg, false, full_decl_mode ? SCOPED_NODE_DECL_VIRTUAL_FILE : _emb_scoped.backing_file_abs)
		}
		if _emb_scoped.read_only do im.EndDisabled()
		im.SameLine()
		_draw_zoom_pill_controls("emb_sc")
		im.SameLine()
		_draw_checker_and_hot_pills(snap)
		im.PopStyleVar()
		im.Separator()

		if _emb_scoped.read_only {
			_draw_core_script_warning_banner(&_emb_scoped.core_warn_dismissed, false, "emb_sc_core")
		}
		if _emb_scoped.read_only do im.BeginDisabled()
		_draw_scoped_using_chip_bar(&_emb_scoped, "##emb_using_spaces_popup", "##emb_using_q")
		if _emb_scoped.read_only do im.EndDisabled()

		if len(_emb_scoped.pins) > 0 {
			im.TextDisabled("Pins:")
			for pin in _emb_scoped.pins {
				im.SameLine()
				_draw_scoped_pin_badge(pin, false)
			}
		}

		emb_diags := snap.diagnostics
		if _emb_scoped.backing_file_abs != "" && len(snap.diagnostics) > 0 {
			em := make([dynamic]Studio_Diagnostic, 0, len(snap.diagnostics), context.temp_allocator)
			for d in snap.diagnostics {
				if !diagnostic_matches_active_file(d.file, _emb_scoped.backing_file_abs) do continue
				append(&em, d)
			}
			emb_diags = em[:]
		}
		err_h: f32 = len(emb_diags) > 0 ? clamp(f32(len(emb_diags)) * 24.0 + 18.0, 44.0, 120.0) : 0.0
		code_h := max(im.GetContentRegionAvail().y - err_h - 24.0, 96.0)
		_emb_scoped.ide.is_full_decl_slice = full_decl_mode
		if _draw_syntax_code_surface(
			"##emb_scoped_code_surf",
			&_emb_scoped.buf,
			{0, code_h},
			emb_diags,
			&_emb_scoped.ide,
			pins           = _emb_scoped.pins[:],
			is_scoped_body = !full_decl_mode,
			dirty          = &_emb_scoped.dirty,
			pkg_dir        = eff_emb_pkg,
			active_file    = _emb_scoped.backing_file_abs,
			read_only      = _emb_scoped.read_only,
		) && !_emb_scoped.read_only {
			body_edited = true
			_notify_buffer_edited(_c_buf_string(_emb_scoped.buf), !full_decl_mode, eff_emb_pkg, false, full_decl_mode ? SCOPED_NODE_DECL_VIRTUAL_FILE : _emb_scoped.backing_file_abs)
		}
		if !full_decl_mode {
			im.TextColored(p.accent, "}")
			im.SameLine(0, 12)
		}
		_draw_ide_footer_telemetry(&_emb_scoped.ide)
		if len(emb_diags) > 0 {
			if im.BeginChild("##emb_scoped_diags", {0, 0}, {.Borders}) {
				_draw_surface_diagnostics_panel("emb_sc_diag", emb_diags, &_emb_scoped.ide)
			}
			im.EndChild()
		}
	}
	im.EndChild()

	updated_body = _c_buf_string(_emb_scoped.buf[:])
	if _emb_scoped.read_only {
		body_edited       = false
		_emb_scoped.dirty = false
	} else if body_edited || (_emb_scoped.dirty && updated_body != current_body) {
		body_edited                      = true
		_emb_scoped.dirty                = false
		_emb_scoped.just_emitted_edit    = true
	} else {
		_emb_scoped.dirty = false
	}
	return updated_body, body_edited, trigger_hotswap
}

// =============================================================================
// Reusable `::` Blueprint Omnibar Scratchpad Surface (100% RAM Until Stage)
// =============================================================================

scratchpad_init_or_seed :: proc(sp: ^Scratchpad_Surface, seed_text: string) {
	if sp == nil do return
	prev_alloc := context.allocator
	context.allocator = runtime.default_allocator()
	defer context.allocator = prev_alloc

	_copy_to_c_buf_grow(&sp.buf, seed_text, SCOPED_MIN_BUF_CAP)
	s_now := _c_buf_string(sp.buf)
	if !sp.initialized {
		sp.ide = {ac_dismissed_pos = -1, cmd_jump_offset = -1}
		sp.initialized = true
	}
	_arm_ide_restore(&sp.ide, s_now, len(s_now))
	if sp.last_src != "" do delete(sp.last_src)
	sp.last_src = strings.clone(s_now)
	submit_async_autocomplete_index(s_now, false, "haati/hot_scripts")
}

scratchpad_destroy :: proc(sp: ^Scratchpad_Surface) {
	if sp == nil do return
	if _studio.active_scratch == sp {
		_studio.active_scratch = nil
		_studio.scratch_focused = false
	}
	prev_alloc := context.allocator
	context.allocator = runtime.default_allocator()
	defer context.allocator = prev_alloc

	if len(sp.buf) > 0 do delete(sp.buf)
	if sp.last_src != "" do delete(sp.last_src)
	for d in sp.cached_diags {
		delete(d.file)
		delete(d.message)
	}
	delete(sp.cached_diags)
	sp.initialized = false
	_clear_ide_pending_restore(&sp.ide)
	_free_ide_surface_cache(&sp.ide)
	sp^ = {}
}

scratchpad_draw_editor :: proc(
	sp:             ^Scratchpad_Surface,
	id:             cstring,
	max_work_size:  im.Vec2,
	fill_available: bool = false,
) -> (
	code_now:           string,
	diags_err_count:    int,
	ctrl_enter_pressed: bool,
) {
	if sp == nil do return "", 0, false
	_ensure_zoom_init()
	if !sp.initialized || len(sp.buf) == 0 {
		scratchpad_init_or_seed(sp, "my_proc :: proc(x: f32) -> f32 {\n    return x\n}")
	}

	sp_buf_ptr := raw_data(sp.buf)
	if !sp.cached_valid || sp_buf_ptr != sp.cached_buf_ptr || _g_studio_buf_write_gen != sp.cached_write_gen {
		src_before := _ide_synced_src(&sp.ide, sp.buf)
		src_h := _fnv1a_src(src_before)
		if !sp.cached_valid || sp.cached_hash != src_h || sp.cached_len != len(src_before) {
			sk, _, _, _ := analyze_odin_scratch_snippet(src_before, context.temp_allocator)
			ram_diags, _ := check_odin_syntax_in_ram(src_before, false, context.temp_allocator)
			prev_a := context.allocator
			context.allocator = runtime.default_allocator()
			for d in sp.cached_diags {
				delete(d.file)
				delete(d.message)
			}
			clear(&sp.cached_diags)
			// Struct field (`hp: f32`) & shorthand var (`hp := 1`) snippets target the Active Struct, not file-scope proc syntax.
			if sk != .Field_Decl && sk != .Var_Decl {
				for d in ram_diags {
					append(&sp.cached_diags, Studio_Diagnostic{
						file       = strings.clone(d.file),
						line       = d.line,
						column     = d.column,
						end_column = d.end_column,
						is_warning = d.is_warning,
						is_stale   = d.is_stale,
						message    = strings.clone(d.message),
					})
				}
			}
			sp.cached_hash       = src_h
			sp.cached_len        = len(src_before)
			sp.cached_line_count = 1 + strings.count(src_before, "\n")
			sp.cached_valid      = true
			context.allocator = prev_a
		}
		sp.cached_buf_ptr   = sp_buf_ptr
		sp.cached_write_gen = _g_studio_buf_write_gen
	}
	active_diags: []Studio_Diagnostic = sp.cached_diags[:]
	for d in active_diags {
		if !d.is_warning do diags_err_count += 1
	}

	ed_w, ed_h: f32
	if fill_available {
		ed_w = max(max_work_size.x, 120.0)
		ed_h = max(max_work_size.y, 120.0)
	} else {
		line_count := max(sp.cached_line_count, 1)
		zm := _studio_zoom_val()
		line_h := max(im.GetStyle().FontSizeBase * zm + 5.0, 18.0)
		max_w := max(max_work_size.x * 0.85, 420.0)
		max_h := max(max_work_size.y * 0.55, 180.0)
		ed_w = clamp(480.0 * zm, 380.0, max_w)
		ed_h = clamp(f32(clamp(line_count + 2, 4, 18)) * line_h + 18.0, 128.0, max_h)
	}

	_ = _draw_syntax_code_surface(id, &sp.buf, {ed_w, ed_h}, active_diags, &sp.ide, nil, false, nil, nil, "haati/hot_scripts")
	if sp.ide.canvas.focused || _cs_frame_live(sp.ide.input_active_frame) || im.IsWindowFocused({.ChildWindows}) {
		_studio.active_scratch      = sp
		_studio.scratch_focused     = true
		_studio.scratch_focus_frame = gfx.frame_index + 1
	} else if _studio.active_scratch == sp {
		_studio.scratch_focused = false
	}
	code_now = _ide_synced_src(&sp.ide, sp.buf)
	if code_now != sp.last_src {
		prev_alloc := context.allocator
		context.allocator = runtime.default_allocator()
		if sp.last_src != "" do delete(sp.last_src)
		sp.last_src = strings.clone(code_now)
		context.allocator = prev_alloc
		submit_async_autocomplete_index(code_now, false, "haati/hot_scripts")
	}

	if im.IsWindowFocused({.RootWindow, .ChildWindows}) && im.GetIO().KeyCtrl && !im.GetIO().KeyAlt && (im.IsKeyPressed(.Enter, false) || im.IsKeyPressed(.KeypadEnter, false)) {
		ctrl_enter_pressed = true
	}
	return code_now, diags_err_count, ctrl_enter_pressed
}
