package code_studio

// Code Studio inline toolbars & chrome: Semantic Rename, Extract Proc, Go-to-Line, Find/Replace, Zoom/Drum pills, Snippets, Packages, Using-Spaces & Diagnostics panel.

import "base:runtime"
import "core:fmt"
import "core:math"
import "core:os"
import "core:path/filepath"
import "core:strconv"
import "core:strings"
import cc "haati:editor/code_canvas"
import "haati:editor/icons"
import thm "haati:editor/theme"
import "haati:editor/widgets"
import "haati:engine"
import intel "haati:editor/odin_intel"
import im "haati:external/odin-imgui"

@(private = "package")
_draw_core_script_warning_banner :: proc(dismissed: ^bool, compact: bool, id_suffix: string) {
	if dismissed == nil || dismissed^ do return
	p := thm.palette()
	im.PushStyleColorImVec4(.ChildBg, thm.with_alpha(p.status_warning, 0.14))
	im.PushStyleColorImVec4(.Border, thm.with_alpha(p.status_warning, 0.55))
	child_h: f32 = compact ? 30.0 : 34.0
	if im.BeginChild(fmt.ctprintf("##core_warn_%s", id_suffix), {0, child_h}, {.Borders}) {
		im.SetCursorPosY(im.GetCursorPosY() + 3.0)
		im.SetCursorPosX(im.GetCursorPosX() + 6.0)
		msg := compact \
			? "Core Engine Script — edits are unlocked and affect the shared Haati Engine across all projects." \
			: "Core Engine Script: You are editing a Haati Engine / Core Component file. Edits are unlocked at your discretion and affect all projects."
		widgets.text_coloredf(p.status_warning, "%s  %s", icons.ICON_MD_WARNING, msg)
		if avail_x := im.GetContentRegionAvail().x; avail_x > 80.0 {
			im.SameLine(im.GetCursorPosX() + avail_x - 74.0)
		} else {
			im.SameLine()
		}
		if im.SmallButton(fmt.ctprintf("Dismiss##%s", id_suffix)) {
			dismissed^ = true
		}
	}
	im.EndChild()
	im.PopStyleColor(2)
}

// Opens a built-in read-only Odin snippet preview ("you can look and copy, cannot edit in place")
// with an optional clone callback to convert it into an editable Odin BP_Node / .bodin proc.
// =============================================================================
// Inline Bars: Semantic Rename (`Shift+F6`), Extract Proc, Find/Replace & Focus Controls
// =============================================================================

@(private)
_line_bounds_at :: proc(s: string, offset: int) -> (ls, le: int) {
	pos := clamp(offset, 0, len(s))
	ls = pos
	for ls > 0 && s[ls - 1] != '\n' {
		ls -= 1
	}
	le = pos
	for le < len(s) && s[le] != '\n' {
		le += 1
	}
	return ls, le
}

// =============================================================================
// Inline Semantic Rename (`Shift+F6`) & Extract Procedure (`Ctrl+Alt+M`) Bars
// =============================================================================

@(private = "package")
_clear_pending_rename_confirm :: proc(ide: ^_Surface_IDE_State) {
	if ide == nil do return
	prev_a := context.allocator
	context.allocator = runtime.default_allocator()
	defer context.allocator = prev_a
	if ide.rename_confirm_new_sym != "" { delete(ide.rename_confirm_new_sym); ide.rename_confirm_new_sym = "" }
	if ide.rename_confirm_active_file != "" { delete(ide.rename_confirm_active_file); ide.rename_confirm_active_file = "" }
	for ed in ide.rename_confirm_edits {
		if ed.file_path != "" do delete(ed.file_path)
		if ed.new_text != "" do delete(ed.new_text)
	}
	clear(&ide.rename_confirm_edits)
	ide.rename_confirm_closed_cnt = 0
	ide.rename_confirm_open = false
}

@(private = "file")
_apply_rename_edits_batch :: proc(
	ide:            ^_Surface_IDE_State,
	buf:            ^[]byte,
	is_scoped_body: bool,
	dirty:          ^bool,
	pkg_dir:        string,
	active_file:    string,
	old_sym:        string,
	new_sym:        string,
	edits:          []Semantic_Rename_Edit,
	include_closed: bool,
) -> (edited: bool) {
	local_only := is_scoped_body || ide.is_full_decl_slice
	act_norm := _norm_slashes_alloc(active_file, context.temp_allocator)
	failed_writes := 0
	for ed in edits {
		if ed.file_path != "" && is_protected_readonly_script_path(ed.file_path) do continue
		ed_norm := _norm_slashes_alloc(ed.file_path, context.temp_allocator)
		if local_only || strings.equal_fold(ed_norm, act_norm) {
			if !local_only && active_file != "" && is_protected_readonly_script_path(active_file) do continue
			c_jump := _clamp_utf8_boundary(ed.new_text, ide.cursor_pos)
			_copy_to_c_buf_grow(buf, ed.new_text, local_only ? SCOPED_MIN_BUF_CAP : STUDIO_MIN_BUF_CAP)
			_arm_ide_restore(ide, ed.new_text, c_jump)
			if dirty != nil do dirty^ = true
			if !local_only && act_norm != "" {
				for &tb in _studio.tabs {
					if strings.equal_fold(_norm_slashes_alloc(tb.abs_path, context.temp_allocator), act_norm) {
						if &tb.buf == buf {
							_mark_tab_dirty(&tb)
						} else if !is_protected_readonly_script_path(tb.abs_path) {
							_copy_to_c_buf_grow(&tb.buf, ed.new_text, STUDIO_MIN_BUF_CAP)
							_mark_tab_dirty(&tb)
						}
						break
					}
				}
			}
			if buf == &_scoped.buf && old_sym != "" && new_sym != "" && (old_sym == _scoped.orig_proc_name || old_sym == _scoped.backing_proc_name) {
				if _scoped.orig_proc_name == old_sym {
					delete(_scoped.orig_proc_name, runtime.default_allocator())
					_scoped.orig_proc_name = strings.clone(new_sym, runtime.default_allocator())
				}
				if _scoped.backing_proc_name == old_sym {
					delete(_scoped.backing_proc_name, runtime.default_allocator())
					_scoped.backing_proc_name = strings.clone(new_sym, runtime.default_allocator())
				}
				if _scoped.signature_banner != "" && strings.contains(_scoped.signature_banner, old_sym) {
					if updated_banner, ok_b := strings.replace(_scoped.signature_banner, old_sym, new_sym, 1, runtime.default_allocator()); ok_b {
						delete(_scoped.signature_banner, runtime.default_allocator())
						_scoped.signature_banner = updated_banner
					}
				}
			}
			edited = true
		} else {
			applied_open := false
			for &tb in _studio.tabs {
				if strings.equal_fold(_norm_slashes_alloc(tb.abs_path, context.temp_allocator), ed_norm) {
					if is_protected_readonly_script_path(tb.abs_path) {
						applied_open = true
						break
					}
					_copy_to_c_buf_grow(&tb.buf, ed.new_text, STUDIO_MIN_BUF_CAP)
					_mark_tab_dirty(&tb)
					applied_open = true
					edited = true
					break
				}
			}
			if !applied_open && include_closed && ed.file_path != "" {
				if engine.os_write_file_atomic(ed.file_path, transmute([]u8)ed.new_text) {
					invalidate_intel_package_for_file(ed.file_path)
					edited = true
					if _studio.bodin_saved_cb != nil {
						low_p := strings.to_lower(ed.file_path, context.temp_allocator)
						is_bd := strings.has_suffix(low_p, ".bodin")
						has_bd := !is_bd && strings.has_suffix(low_p, ".odin") && len(ed.file_path) > 5 && os.exists(fmt.tprintf("%s.bodin", ed.file_path[:len(ed.file_path) - 5]))
						if is_bd || has_bd do _studio.bodin_saved_cb(ed.file_path, false)
					}
				} else {
					failed_writes += 1
				}
			}
		}
	}
	if edited {
		_notify_buffer_edited(_c_buf_string(buf^), local_only, pkg_dir, false, active_file)
	}
	if failed_writes > 0 {
		if _studio.refactor_notice != "" do delete(_studio.refactor_notice, runtime.default_allocator())
		_studio.refactor_notice        = fmt.aprintf("Rename warning: %d closed file(s) could not be written to disk.", failed_writes, allocator = runtime.default_allocator())
		_studio.refactor_notice_is_err = true
		_studio.refactor_notice_until  = im.GetTime() + 8.0
	}
	if edited && !ide.rename_is_local && old_sym != "" do notify_semantic_rename_applied(active_file, old_sym, new_sym)
	return edited
}

@(private = "package")
_draw_semantic_rename_bar :: proc(
	ide:            ^_Surface_IDE_State,
	buf:            ^[]byte,
	active_file:    string,
	is_scoped_body: bool,
	dirty:          ^bool,
	pkg_dir:        string,
) -> (edited: bool) {
	if buf == nil do return false
	if ide.rename_confirm_open && !im.IsPopupOpen("Confirm Cross-File Rename##ide_rename_confirm_modal") && !im.IsPopupOpen("", im.PopupFlags_AnyPopupId) {
		im.OpenPopup("Confirm Cross-File Rename##ide_rename_confirm_modal")
	}
	if im.BeginPopupModal("Confirm Cross-File Rename##ide_rename_confirm_modal", nil, {.AlwaysAutoResize}) {
		if !ide.rename_confirm_open || len(ide.rename_confirm_edits) == 0 ||
		   !strings.equal_fold(_norm_slashes_alloc(active_file, context.temp_allocator), _norm_slashes_alloc(ide.rename_confirm_active_file, context.temp_allocator)) {
			im.CloseCurrentPopup()
			im.EndPopup()
			return edited
		}
		p_m := thm.palette()
		widgets.text_coloredf(p_m.status_warning, "%s Cross-File Semantic Rename", icons.ICON_MD_WARNING)
		im.Text("%s", fmt.ctprintf("Rename \"%s\" -> \"%s\" will modify %d closed file(s) on disk:",
			ide.rename_old_sym, ide.rename_confirm_new_sym, ide.rename_confirm_closed_cnt))
		im.Spacing()
		act_norm_m := _norm_slashes_alloc(ide.rename_confirm_active_file, context.temp_allocator)
		if im.BeginChild("##rename_closed_list", {420, min(f32(max(ide.rename_confirm_closed_cnt, 1)) * 22.0 + 14.0, 160.0)}, {.Borders}) {
			for ed in ide.rename_confirm_edits {
				ed_norm_m := _norm_slashes_alloc(ed.file_path, context.temp_allocator)
				if strings.equal_fold(ed_norm_m, act_norm_m) do continue
				is_open_m := false
				for &tb in _studio.tabs {
					if strings.equal_fold(_norm_slashes_alloc(tb.abs_path, context.temp_allocator), ed_norm_m) {
						is_open_m = true; break
					}
				}
				if !is_open_m {
					im.BulletText("%s", fmt.ctprintf("%s", ed.file_path))
				}
			}
		}
		im.EndChild()
		im.Spacing()
		if im.Button(fmt.ctprintf("Apply to All (%d closed files)##ren_all", ide.rename_confirm_closed_cnt)) {
			if _apply_rename_edits_batch(ide, buf, is_scoped_body, dirty, pkg_dir, active_file, ide.rename_old_sym, ide.rename_confirm_new_sym, ide.rename_confirm_edits[:], true) {
				edited = true
			}
			_clear_pending_rename_confirm(ide)
			ide.rename_bar_open = false
			ide.ac_refocus_input = true
			im.CloseCurrentPopup()
		}
		im.SameLine()
		if im.Button("Open Tabs Only##ren_open") {
			if _apply_rename_edits_batch(ide, buf, is_scoped_body, dirty, pkg_dir, active_file, ide.rename_old_sym, ide.rename_confirm_new_sym, ide.rename_confirm_edits[:], false) {
				edited = true
			}
			_clear_pending_rename_confirm(ide)
			ide.rename_bar_open = false
			ide.ac_refocus_input = true
			im.CloseCurrentPopup()
		}
		im.SameLine()
		if im.Button("Cancel##ren_cancel") {
			_clear_pending_rename_confirm(ide)
			ide.ac_refocus_input = true
			im.CloseCurrentPopup()
		}
		im.EndPopup()
	}

	if !ide.rename_bar_open do return edited
	p := thm.palette()
	src := _c_buf_string(buf^)
	im.PushStyleColorImVec4(.ChildBg, p.is_light ? thm.lerp_col(p.bg_canvas, p.accent, 0.09) : thm.lerp_col(p.bg_canvas, p.accent, 0.16))
	if im.BeginChild("##ide_semantic_rename_bar", {0, 32}, {.Borders}) {
		widgets.text_coloredf(p.accent, "%s Rename `%s` (%s):", icons.ICON_MD_EDIT, ide.rename_old_sym, ide.rename_is_local ? "local" : "project")
		im.SameLine()
		if ide.rename_bar_focus {
			im.SetKeyboardFocusHere()
			ide.rename_bar_focus = false
		}
		im.SetNextItemWidth(190)
		enter_ok := im.InputTextWithHint("##ide_rename_new", "New symbol name...", cstring(raw_data(ide.rename_buf[:])), len(ide.rename_buf), {.EnterReturnsTrue})
		im.SameLine()
		if im.SmallButton("Apply Rename") || enter_ok {
			new_sym := strings.trim_space(_c_buf_string(ide.rename_buf[:]))
			if new_sym != "" && new_sym != ide.rename_old_sym {
				local_only := is_scoped_body || ide.is_full_decl_slice
				overlays := make([dynamic]Dirty_File_Overlay, 0, len(_studio.tabs), context.temp_allocator)
				if !local_only {
					for &tb in _studio.tabs {
						tb_bodin := strings.has_suffix(strings.to_lower(tb.abs_path, context.temp_allocator), ".bodin")
						append(&overlays, Dirty_File_Overlay{abs_path = tb.abs_path, code = _c_buf_string(tb.buf), is_bodin = tb_bodin})
					}
				}
				plan_file := local_only ? "" : active_file
				edits, _, old_sym, _ := compute_semantic_rename_plan(plan_file, src, ide.cursor_pos, new_sym, overlays[:], context.temp_allocator)
				act_norm := _norm_slashes_alloc(active_file, context.temp_allocator)
				closed_cnt := 0
				for ed in edits {
					ed_norm := _norm_slashes_alloc(ed.file_path, context.temp_allocator)
					if local_only || strings.equal_fold(ed_norm, act_norm) do continue
					is_open := false
					for &tb in _studio.tabs {
						if strings.equal_fold(_norm_slashes_alloc(tb.abs_path, context.temp_allocator), ed_norm) {
							is_open = true; break
						}
					}
					if !is_open && ed.file_path != "" do closed_cnt += 1
				}
				if closed_cnt > 0 {
					_clear_pending_rename_confirm(ide)
					prev_a := context.allocator
					context.allocator = runtime.default_allocator()
					ide.rename_confirm_new_sym     = strings.clone(new_sym)
					ide.rename_confirm_active_file = strings.clone(active_file)
					for ed in edits {
						append(&ide.rename_confirm_edits, Semantic_Rename_Edit{
							file_path = strings.clone(ed.file_path),
							new_text  = strings.clone(ed.new_text),
						})
					}
					context.allocator = prev_a
					ide.rename_confirm_closed_cnt = closed_cnt
					ide.rename_confirm_open       = true
				} else {
					if _apply_rename_edits_batch(ide, buf, is_scoped_body, dirty, pkg_dir, active_file, old_sym, new_sym, edits, false) {
						edited = true
					}
					ide.rename_bar_open = false
					ide.ac_refocus_input = true
				}
			} else {
				ide.rename_bar_open = false
				ide.ac_refocus_input = true
			}
		}
		im.SameLine()
		if im.SmallButton(fmt.ctprintf("%s##close_rename", icons.ICON_MD_CLOSE)) {
			ide.rename_bar_open = false
			ide.ac_refocus_input = true
		}
	}
	im.EndChild()
	im.PopStyleColor()
	return edited
}

@(private = "package")
_draw_extract_proc_bar :: proc(
	ide:            ^_Surface_IDE_State,
	buf:            ^[]byte,
	active_file:    string,
	is_scoped_body: bool,
	dirty:          ^bool,
	pkg_dir:        string,
) -> (edited: bool) {
	if !ide.extract_popup_open || buf == nil do return false
	p := thm.palette()
	src := _c_buf_string(buf^)
	im.PushStyleColorImVec4(.ChildBg, p.is_light ? thm.lerp_col(p.bg_canvas, p.accent, 0.09) : thm.lerp_col(p.bg_canvas, p.accent, 0.16))
	if im.BeginChild("##ide_extract_proc_bar", {0, 0}, {.Borders, .AutoResizeY}, {.NoScrollbar, .NoScrollWithMouse}) {
		im.AlignTextToFramePadding()
		widgets.text_coloredf(p.accent, "%s Extract Procedure:", icons.ICON_MD_FUNCTIONS)
		im.SameLine()
		if ide.extract_popup_focus {
			im.SetKeyboardFocusHere()
			ide.extract_popup_focus = false
		}
		im.SetNextItemWidth(thm.px(190))
		enter_ok := im.InputTextWithHint("##ide_extract_name", "extracted_step", cstring(raw_data(ide.extract_proc_buf[:])), len(ide.extract_proc_buf), {.EnterReturnsTrue})
		im.SameLine()
		if im.SmallButton("Extract") || enter_ok {
			pname := strings.trim_space(_c_buf_string(ide.extract_proc_buf[:]))
			if upd, new_c, ok_ext := compute_extract_procedure(src, ide.sel_start, ide.sel_end, pname, context.temp_allocator, active_file); ok_ext {
				_copy_to_c_buf_grow(buf, upd, is_scoped_body ? SCOPED_MIN_BUF_CAP : STUDIO_MIN_BUF_CAP)
				_arm_ide_restore(ide, upd, new_c)
				if dirty != nil do dirty^ = true
				_notify_buffer_edited(upd, is_scoped_body, pkg_dir, file_abs = active_file)
				edited = true
			}
			ide.extract_popup_open = false
			ide.ac_refocus_input = true
		}
		im.SameLine()
		if im.SmallButton(fmt.ctprintf("%s##close_extract", icons.ICON_MD_CLOSE)) {
			ide.extract_popup_open = false
			ide.ac_refocus_input = true
		}
	}
	im.EndChild()
	im.PopStyleColor()
	return edited
}

// =============================================================================
// Inline Go-to-Line Bar (`Ctrl+G`)
// =============================================================================

@(private = "package")
_draw_goto_line_bar :: proc(ide: ^_Surface_IDE_State, buf: []byte, scroll_to_line: ^int = nil) {
	if !ide.goto_open do return

	p          := thm.palette()
	src        := _c_buf_string(buf)
	ls_starts  := (ide.cache_valid && len(ide.cached_line_starts) > 0) ? ide.cached_line_starts[:] : compute_line_starts(src, context.temp_allocator)
	max_lines  := max(len(ls_starts), 1)

	min_ln := 1
	max_ln := max_lines
	if ide.canvas_init && ide.canvas.folds.scoped_active {
		min_ln = clamp(ide.canvas.folds.scoped_min_line, 1, max_lines)
		max_ln = clamp(ide.canvas.folds.scoped_max_line, min_ln, max_lines)
	}

	im.PushStyleColorImVec4(.ChildBg, p.is_light ? thm.lerp_col(p.bg_canvas, p.accent, 0.08) : thm.lerp_col(p.bg_canvas, p.accent, 0.14))
	if im.BeginChild("##ide_goto_bar", {0, 0}, {.Borders, .AutoResizeY}, {.NoScrollbar, .NoScrollWithMouse}) {
		im.AlignTextToFramePadding()
		widgets.text_coloredf(p.accent, "%s Go to Line (%d..%d):", icons.ICON_MD_ARROW_RIGHT, min_ln, max_ln)
		im.SameLine()
		if ide.goto_focus_next {
			im.SetKeyboardFocusHere()
			ide.goto_focus_next = false
		}
		im.SetNextItemWidth(thm.px(110))
		enter_pressed := im.InputTextWithHint(
			"##ide_goto_num",
			"Line #...",
			cstring(raw_data(ide.goto_buf[:])),
			len(ide.goto_buf),
			{.CharsDecimal, .EnterReturnsTrue},
		)
		im.SameLine()
		if im.SmallButton("Jump") || enter_pressed {
			raw_num := strings.trim_space(_c_buf_string(ide.goto_buf[:]))
			if target_ln, ok := strconv.parse_int(raw_num); ok {
				clamped_ln := clamp(target_ln, min_ln, max_ln)
				ide.cmd_jump_offset = ls_starts[clamped_ln - 1]
				if scroll_to_line != nil {
					scroll_to_line^ = clamped_ln
				}
				ide.goto_open = false
			}
		}
		im.SameLine()
		if im.SmallButton(fmt.ctprintf("%s##close_goto", icons.ICON_MD_CLOSE)) {
			ide.goto_open = false
		}
		widgets.tooltip("Close Go to Line (Esc)")
	}
	im.EndChild()
	im.PopStyleColor()
}

// =============================================================================
// Inline Find & Replace Bar (`Ctrl+F`)
// =============================================================================

@(private = "file")
_ascii_eq_fold :: #force_inline proc(a, b: byte) -> bool {
	if a == b do return true
	la := (a >= 'A' && a <= 'Z') ? (a + 32) : a
	lb := (b >= 'A' && b <= 'Z') ? (b + 32) : b
	return la == lb
}

@(private = "package")
_matches_at :: #force_inline proc(src, q: string, off: int, case_sensitive: bool) -> bool {
	if len(q) == 0 || off < 0 || off + len(q) > len(src) do return false
	if case_sensitive {
		return src[off : off + len(q)] == q
	}
	for i in 0 ..< len(q) {
		if !_ascii_eq_fold(src[off + i], q[i]) do return false
	}
	return true
}

@(private = "file")
_find_next_match :: proc(src, q: string, from_off: int, case_sensitive: bool) -> (abs_idx: int, found: bool) {
	if len(q) == 0 || len(q) > len(src) do return -1, false
	if case_sensitive {
		sf := clamp(from_off, 0, len(src))
		if i := strings.index(src[sf:], q); i >= 0 do return sf + i, true
		if i := strings.index(src, q); i >= 0 do return i, true
		return -1, false
	}
	sf := clamp(from_off, 0, len(src))
	limit := len(src) - len(q)
	for i := sf; i <= limit; i += 1 {
		if _matches_at(src, q, i, false) do return i, true
	}
	for i := 0; i < min(sf, limit + 1); i += 1 {
		if _matches_at(src, q, i, false) do return i, true
	}
	return -1, false
}

@(private = "file")
_find_prev_match :: proc(src, q: string, before_off: int, case_sensitive: bool) -> (abs_idx: int, found: bool) {
	if len(q) == 0 || len(q) > len(src) do return -1, false
	limit := len(src) - len(q)
	sb := clamp(before_off - 1, -1, limit)
	for i := sb; i >= 0; i -= 1 {
		if _matches_at(src, q, i, case_sensitive) do return i, true
	}
	for i := limit; i > max(sb, -1); i -= 1 {
		if _matches_at(src, q, i, case_sensitive) do return i, true
	}
	return -1, false
}

@(private = "file")
_replace_all_matches :: proc(src, q, rep: string, case_sensitive: bool, allocator := context.temp_allocator) -> (out: string, count: int) {
	if len(q) == 0 do return src, 0
	if case_sensitive {
		n_hits := strings.count(src, q)
		if n_hits == 0 do return src, 0
		res, was_alloc := strings.replace_all(src, q, rep, allocator)
		if !was_alloc do res = strings.clone(res, allocator)
		return res, n_hits
	}
	sb := strings.builder_make(0, len(src) + 32, allocator)
	i := 0
	for i <= len(src) - len(q) {
		if _matches_at(src, q, i, false) {
			strings.write_string(&sb, rep)
			i += len(q)
			count += 1
		} else {
			strings.write_byte(&sb, src[i])
			i += 1
		}
	}
	if i < len(src) do strings.write_string(&sb, src[i:])
	return strings.to_string(sb), count
}

@(private)
_line_num_at_offset :: proc(src: string, off: int) -> int {
	lim := clamp(off, 0, len(src))
	ln := 1
	for i in 0 ..< lim {
		if src[i] == '\n' do ln += 1
	}
	return ln
}

@(private = "package")
_draw_find_replace_bar :: proc(
	ide:            ^_Surface_IDE_State,
	buf:            ^[]byte,
	scroll_to_line: ^int             = nil,
	read_only:      bool             = false,
) -> (modified: bool) {
	if !ide.find_open || buf == nil do return false

	p := thm.palette()
	im.PushStyleColorImVec4(.ChildBg, p.is_light ? thm.lerp_col(p.bg_canvas, p.accent, 0.08) : thm.lerp_col(p.bg_canvas, p.accent, 0.14))
	if im.BeginChild("##ide_find_bar", {0, 0}, {.Borders, .AutoResizeY}, {.NoScrollbar, .NoScrollWithMouse}) {
		im.AlignTextToFramePadding()
		im.TextColored(p.accent, icons.ICON_MD_SEARCH + " Find:")
		im.SameLine()
		if ide.find_focus_next {
			im.SetKeyboardFocusHere()
			ide.find_focus_next = false
			if ide.find_current_offset < 0 {
				ide.find_current_offset = ide.cursor_pos
			}
		}
		im.SetNextItemWidth(thm.px(156))
		find_enter := im.InputTextWithHint("##ide_find_q", "Search text...", cstring(raw_data(ide.find_buf[:])), len(ide.find_buf), {.EnterReturnsTrue})

		src := _c_buf_string(buf^)
		q   := _c_buf_string(ide.find_buf[:])
		rep := _c_buf_string(ide.replace_buf[:])

		// Clamp Find & Replace strictly to `[scoped_min_line ..= scoped_max_line]` in Scoped Viewport mode!
		sc_lo := 0
		sc_hi := len(src)
		if ide.canvas_init && ide.canvas.folds.scoped_active {
			if blo, bhi, bok := _scoped_byte_bounds(&ide.canvas); bok {
				sc_lo = clamp(blo, 0, len(src))
				sc_hi = clamp(bhi, sc_lo, len(src))
			}
		}
		search_slice := src[sc_lo:sc_hi]

		q_hash := len(q) > 0 ? _fnv1a_src(q) : u64(0)
		scope_hash := (u64(sc_lo) * 1099511628211) ~ u64(sc_hi)
		comb_hash := ide.cache_hash ~ scope_hash
		if !ide.find_count_valid ||
		   ide.find_count_hash != comb_hash ||
		   ide.find_count_q_hash != q_hash ||
		   ide.find_count_q_len != len(q) ||
		   ide.find_count_case != ide.find_case_sensitive {
			cnt := 0
			if len(q) > 0 && len(q) <= len(search_slice) {
				scan_off := 0
				for scan_off <= len(search_slice) - len(q) {
					if _matches_at(search_slice, q, scan_off, ide.find_case_sensitive) {
						cnt += 1
						scan_off += len(q)
					} else {
						scan_off += 1
					}
				}
			}
			ide.find_count_valid  = true
			ide.find_count_hash   = comb_hash
			ide.find_count_q_hash = q_hash
			ide.find_count_q_len  = len(q)
			ide.find_count_case   = ide.find_case_sensitive
			ide.find_count_val    = cnt
		}
		match_count := ide.find_count_val

		im.SameLine()
		im.PushStyleColorImVec4(.Button, ide.find_case_sensitive ? thm.with_alpha(p.accent, 0.30) : thm.with_alpha(p.text_muted, 0.12))
		if im.SmallButton("Aa##find_case") {
			ide.find_case_sensitive = !ide.find_case_sensitive
		}
		im.PopStyleColor()
		widgets.tooltip("Toggle Case-Sensitive Search")

		_select_find_hit :: proc(ide: ^_Surface_IDE_State, src: string, hit, qlen: int, scroll_to_line: ^int, keep_input_focus: bool) {
			ide.find_current_offset = hit
			ide.find_match_len      = qlen
			ide.cmd_jump_offset     = hit
			ln := _line_num_at_offset(src, hit)
			ide.cmd_jump_line = ln
			if scroll_to_line != nil {
				scroll_to_line^ = ln
			}
			_trigger_line_flash(ide, ln)
			if !keep_input_focus {
				ide.ac_refocus_input = true
			}
		}

		im.SameLine()
		if im.SmallButton("Prev##find_prev") && len(q) > 0 {
			before_abs := ide.find_current_offset >= 0 ? ide.find_current_offset : ide.cursor_pos
			before_rel := clamp(before_abs - sc_lo, 0, len(search_slice))
			if rel_hit, ok := _find_prev_match(search_slice, q, before_rel, ide.find_case_sensitive); ok {
				_select_find_hit(ide, src, sc_lo + rel_hit, len(q), scroll_to_line, false)
			}
		}
		widgets.tooltip("Previous match")

		im.SameLine()
		click_next := im.SmallButton("Next##find_next")
		if (click_next || find_enter) && len(q) > 0 {
			from_abs := ide.find_current_offset >= 0 ? (ide.find_current_offset + 1) : max(ide.cursor_pos, sc_lo)
			from_rel := clamp(from_abs - sc_lo, 0, len(search_slice))
			if rel_hit, ok := _find_next_match(search_slice, q, from_rel, ide.find_case_sensitive); ok {
				_select_find_hit(ide, src, sc_lo + rel_hit, len(q), scroll_to_line, find_enter && !click_next)
			}
		}
		widgets.tooltip("Next match (Enter)")

		im.SameLine()
		widgets.text_coloredf(p.text_muted, "(%d)", match_count)

		if !read_only {
			im.SameLine()
			im.TextDisabled("Replace:")
			im.SameLine()
			im.SetNextItemWidth(136)
			im.InputTextWithHint("##ide_rep_q", "With...", cstring(raw_data(ide.replace_buf[:])), len(ide.replace_buf))

			im.SameLine()
			if im.SmallButton("Replace##find_rep1") && len(q) > 0 && match_count > 0 {
				rep_pos := ide.find_current_offset
				if rep_pos < sc_lo || rep_pos + len(q) > sc_hi || !_matches_at(src, q, rep_pos, ide.find_case_sensitive) {
					from_rel := clamp(max(ide.cursor_pos, sc_lo) - sc_lo, 0, len(search_slice))
					if rel_hit, ok := _find_next_match(search_slice, q, from_rel, ide.find_case_sensitive); ok {
						rep_pos = sc_lo + rel_hit
					} else {
						rep_pos = -1
					}
				}
				if rep_pos >= sc_lo && rep_pos + len(q) <= sc_hi {
					updated := strings.concatenate({src[:rep_pos], rep, src[rep_pos + len(q):]}, context.temp_allocator)
					after_pos := rep_pos + len(rep)
					new_sc_hi := sc_hi + (len(rep) - len(q))
					_arm_ide_restore(ide, updated, after_pos)
					upd_slice := updated[sc_lo:clamp(new_sc_hi, sc_lo, len(updated))]
					if rel_nh, nok := _find_next_match(upd_slice, q, clamp(after_pos - sc_lo, 0, len(upd_slice)), ide.find_case_sensitive); nok {
						next_hit := sc_lo + rel_nh
						ide.find_current_offset = next_hit
						ide.find_match_len      = len(q)
						ln := _line_num_at_offset(updated, next_hit)
						ide.cmd_jump_line = ln
						if scroll_to_line != nil do scroll_to_line^ = ln
					} else {
						ide.find_current_offset = after_pos
						ide.find_match_len      = 0
					}
					ide.ac_refocus_input = true
					modified = true
				}
			}
			widgets.tooltip("Replace current match and advance to next")

			im.SameLine()
			if im.SmallButton("Replace All##find_rep_all") && len(q) > 0 && match_count > 0 {
				replaced_scope, _ := _replace_all_matches(search_slice, q, rep, ide.find_case_sensitive, context.temp_allocator)
				replaced := strings.concatenate({src[:sc_lo], replaced_scope, src[sc_hi:]}, context.temp_allocator)
				cpos := clamp(ide.cursor_pos, sc_lo, sc_lo + len(replaced_scope))
				_arm_ide_restore(ide, replaced, cpos)
				ide.find_current_offset = cpos
				ide.ac_refocus_input    = true
				modified = true
			}
			widgets.tooltip("Replace all occurrences in this scope")
		}

		im.SameLine()
		if im.SmallButton(fmt.ctprintf("%s##close_find", icons.ICON_MD_CLOSE)) {
			ide.find_open = false
		}
		widgets.tooltip("Close Find & Replace (Esc)")
	}
	im.EndChild()
	im.PopStyleColor()
	return modified
}

// =============================================================================
// Compact Zoom Controls Pill (`Ctrl + MouseWheel` / `[-]` `100%` `[+]`)
// =============================================================================

@(private = "package")
_draw_zoom_pill_controls :: proc(id_suffix: string) {
	_ensure_zoom_init()
	im.TextDisabled("Zoom:")
	im.SameLine(0, 3)
	if im.SmallButton(fmt.ctprintf("-##zm_dn_%s", id_suffix)) {
		set_studio_code_zoom(_studio.code_zoom - CODE_ZOOM_STEP)
	}
	widgets.tooltip("Zoom Out (`Ctrl + MouseWheel Down` or `Ctrl + -`)")
	im.SameLine(0, 2)
	pct := int(math.round(_studio.code_zoom * 100.0))
	if im.SmallButton(fmt.ctprintf("%d%%##zm_rst_%s", pct, id_suffix)) {
		set_studio_code_zoom(1.0)
	}
	widgets.tooltip("Reset Code Zoom to 100% (`Ctrl + 0`)")
	im.SameLine(0, 2)
	if im.SmallButton(fmt.ctprintf("+##zm_up_%s", id_suffix)) {
		set_studio_code_zoom(_studio.code_zoom + CODE_ZOOM_STEP)
	}
	widgets.tooltip("Zoom In (`Ctrl + MouseWheel Up` or `Ctrl + =`)")
	im.SameLine(0, 10)
	_draw_drum_focus_controls(id_suffix)
}

@(private = "package")
_draw_drum_focus_controls :: proc(id_suffix: string, vertical := false) {
	_ensure_zoom_init()
	commit_save := false
	if widgets.flip_flop_switch(
		fmt.ctprintf("##drum_ff_%s", id_suffix),
		&_studio.drum_focus_enabled,
		"Drum Focus",
		"Toggle Text IDE Drum-Roll Focus Mode (ON by default).\nMagnifies active caret line smoothly while shrinking surrounding lines vertically — never fights Ctrl+MouseWheel base zoom!",
	) {
		commit_save = true
	}
	if _studio.drum_focus_enabled {
		slider_w := vertical ? f32(180.0) : f32(112.0)
		range_w  := vertical ? f32(180.0) : f32(108.0)
		if !vertical do im.SameLine(0, 6)
		if widgets.slider_float(fmt.ctprintf("##drum_boost_%s", id_suffix), &_studio.drum_focus_boost, 1.00, 3.00, vertical ? "Boost %.2fx" : "%.2fx", slider_w) {
			_studio.drum_focus_boost = clamp(_studio.drum_focus_boost, 1.00, 3.00)
		}
		if im.IsItemDeactivatedAfterEdit() {
			commit_save = true
		}
		widgets.tooltip("Drum-Roll active-line focus magnification (`1.00x..3.00x`). Independent of Ctrl+MouseWheel zoom!")
		if !vertical do im.SameLine(0, 6)
		if widgets.slider_float(fmt.ctprintf("##drum_range_%s", id_suffix), &_studio.drum_focus_range, 2.0, 28.0, vertical ? "Range %.0f lines" : "Range %.0f", range_w) {
			_studio.drum_focus_range = clamp(_studio.drum_focus_range, 2.0, 28.0)
		}
		if im.IsItemDeactivatedAfterEdit() {
			commit_save = true
		}
		widgets.tooltip("Drum-Roll wave spread radius (`2..28` lines above & below the active caret line).")
	}
	if commit_save && _studio.drum_focus_changed_cb != nil {
		_studio.drum_focus_changed_cb(_studio.drum_focus_enabled, _studio.drum_focus_boost, _studio.drum_focus_range)
	}
}

@(private = "package")
_draw_struct_layout_card_contents :: proc(
	r:           intel.Struct_Layout_Report,
	interactive: bool,
	read_only:   bool = false,
) -> (sort_clicked: bool) {
	p := thm.palette()
	ui_font := widgets.base_font != nil ? widgets.base_font : im.GetFont()
	im.PushFontFloat(ui_font, im.GetStyle().FontSizeBase)
	defer im.PopFont()

	_bu :: #force_inline proc(n: int) -> string { return n == 1 ? "byte" : "bytes" }

	if r.is_bit_field {
		widgets.text_coloredf(p.accent, "%s %s :: bit_field %s", icons.ICON_MD_GRID_3X3, r.name, r.backing_type)
		widgets.textf("Size: %d %s  |  Align: %d %s  |  Bits used: %d / %d bits",
			r.total_size, _bu(r.total_size), r.alignment, _bu(r.alignment), r.used_bits, r.capacity_bits)
	} else {
		tag := r.is_packed ? " (#packed)" : (r.is_raw_union ? " (#raw_union)" : "")
		widgets.text_coloredf(p.accent, "%s %s :: struct%s", icons.ICON_MD_DATA_OBJECT, r.name, tag)
		widgets.textf("Size: %d %s  |  Align: %d %s  |  Data: %d %s  |  Padding: %d %s (internal %d, tail %d)",
			r.total_size, _bu(r.total_size), r.alignment, _bu(r.alignment),
			r.data_bytes, _bu(r.data_bytes), r.total_pad_bytes, _bu(r.total_pad_bytes),
			r.internal_pad_bytes, r.tail_pad_bytes)
	}

	// Visual proportional byte bar (Data = accent blue, Internal Pad = warm amber, Tail Pad = dim coral)
	if r.total_size > 0 && !r.is_bit_field {
		bar_w := f32(310.0)
		bar_h := f32(10.0)
		bpos  := im.GetCursorScreenPos()
		im.Dummy({bar_w, bar_h + 4.0})
		tdl   := im.GetWindowDrawList()
		im.DrawList_AddRectFilled(tdl, bpos, {bpos.x + bar_w, bpos.y + bar_h}, im.GetColorU32ImVec4(p.bg_elevated), 3.0)
		tot_f := f32(max(r.total_size, 1))
		for f in r.fields {
			if f.pad_before > 0 {
				px0 := bpos.x + (f32(f.offset - f.pad_before) / tot_f) * bar_w
				px1 := bpos.x + (f32(f.offset) / tot_f) * bar_w
				im.DrawList_AddRectFilled(tdl, {px0, bpos.y}, {max(px1, px0 + 1.5), bpos.y + bar_h}, im.GetColorU32ImVec4(p.status_warning), 1.0)
			}
			if f.size > 0 {
				fx0 := bpos.x + (f32(f.offset) / tot_f) * bar_w
				fx1 := bpos.x + (f32(f.offset + f.size) / tot_f) * bar_w
				im.DrawList_AddRectFilled(tdl, {fx0, bpos.y}, {max(fx1, fx0 + 1.5), bpos.y + bar_h}, im.GetColorU32ImVec4(p.accent), 1.0)
			}
		}
		if r.tail_pad_bytes > 0 {
			tx0 := bpos.x + (f32(r.total_size - r.tail_pad_bytes) / tot_f) * bar_w
			im.DrawList_AddRectFilled(tdl, {tx0, bpos.y}, {bpos.x + bar_w, bpos.y + bar_h}, im.GetColorU32ImVec4(thm.with_alpha(p.status_error, 0.78)), 1.0)
		}
		im.DrawList_AddRect(tdl, bpos, {bpos.x + bar_w, bpos.y + bar_h}, im.GetColorU32ImVec4(p.border_subtle), 3.0, 1.0)
	}

	im.Separator()
	shown := min(len(r.fields), interactive ? 24 : 16)
	for fi in 0 ..< shown {
		f := r.fields[fi]
		if r.is_bit_field {
			widgets.text_disabledf("  bit %2d..%-2d  %s : %s | %d %s",
				f.bit_offset, f.bit_offset + f.bit_width - 1,
				f.name, f.type_str,
				f.bit_width, f.bit_width == 1 ? "bit" : "bits")
		} else {
			if f.pad_before > 0 {
				widgets.text_coloredf(p.status_warning, "  +%03d        [%d %s padding]", f.offset - f.pad_before, f.pad_before, _bu(f.pad_before))
			}
			u_tag := f.is_using ? "using " : ""
			if f.unknown_size {
				widgets.text_disabledf("  +%03d  %s%s : %s  (external type)", f.offset, u_tag, f.name, f.type_str)
			} else {
				widgets.textf("  +%03d  %s%s : %s  (%d %s, align %d)",
					f.offset, u_tag, f.name, f.type_str,
					f.size, _bu(f.size), f.align)
			}
		}
	}
	if len(r.fields) > shown {
		widgets.text_disabledf("  ... +%d more field(s)", len(r.fields) - shown)
	}
	if r.tail_pad_bytes > 0 && !r.is_bit_field {
		widgets.text_coloredf(thm.with_alpha(p.status_error, 0.90), "  +%03d        [%d %s tail padding]", r.total_size - r.tail_pad_bytes, r.tail_pad_bytes, _bu(r.tail_pad_bytes))
	}

	sortable_shape := !read_only && !r.is_bit_field && !r.is_packed && !r.is_raw_union && len(r.fields) >= 2
	can_sort       := sortable_shape && !r.has_unknown_movable_fields
	saves_bytes    := can_sort && r.optimal_reordered_size > 0 && r.optimal_reordered_size < r.total_size
	if interactive {
		if can_sort {
			im.Separator()
			btn_lbl := saves_bytes \
				? fmt.ctprintf("%s  Auto-Align & Pack Fields (saves %d bytes: %d -> %d bytes)##btn_sort_struct", icons.ICON_MD_BOLT, i32(r.total_size - r.optimal_reordered_size), i32(r.total_size), i32(r.optimal_reordered_size)) \
				: fmt.ctprintf("%s  Auto-Align Fields by Size & Alignment (pins leading 'using')##btn_sort_struct", icons.ICON_MD_BOLT)
			if saves_bytes {
				im.PushStyleColorImVec4(.Button, thm.with_alpha(p.status_warning, 0.24))
				im.PushStyleColorImVec4(.ButtonHovered, thm.with_alpha(p.status_warning, 0.38))
				im.PushStyleColorImVec4(.Text, p.status_warning)
			} else {
				im.PushStyleColorImVec4(.Button, thm.with_alpha(p.accent, 0.18))
				im.PushStyleColorImVec4(.ButtonHovered, thm.with_alpha(p.accent, 0.32))
				im.PushStyleColorImVec4(.Text, p.accent)
			}
			if im.Button(btn_lbl) {
				sort_clicked = true
			}
			im.PopStyleColor(3)
		} else if sortable_shape && r.has_unknown_movable_fields {
			im.Separator()
			im.TextDisabled("Auto-Align disabled: unresolved external field type(s)")
		}
	} else {
		if saves_bytes {
			im.Separator()
			im.TextColored(p.status_warning, "Optimal order: %d bytes (saves %d bytes) — Click [Auto-Align] pill, click here, or press Alt+Enter!",
				i32(r.optimal_reordered_size), i32(r.total_size - r.optimal_reordered_size))
		} else if can_sort {
			im.Separator()
			im.TextDisabled("Click pill to open layout card & 1-click Auto-Align / Sort Fields by Size")
		} else if sortable_shape && r.has_unknown_movable_fields {
			im.Separator()
			im.TextDisabled("Auto-Align unavailable until non-`using` external field types resolve")
		}
	}
	return sort_clicked
}

@(private = "package")
_draw_struct_layout_hover_tooltip :: proc(r: intel.Struct_Layout_Report) {
	widgets.pin_tooltip_to_current_viewport()
	if !im.BeginTooltip() do return
	defer im.EndTooltip()
	_ = _draw_struct_layout_card_contents(r, false)
}
@(private = "package")
_draw_snippets_toolbar_button :: proc(
	popup_id:       cstring,
	buf:            ^[]byte,
	ide:            ^_Surface_IDE_State,
	dirty:          ^bool,
	title_hint:     string,
	min_cap:        int,
) -> (inserted: bool) {
	if buf == nil || ide == nil do return false
	p := thm.palette()
	if im.Button(fmt.ctprintf("%s Snippets v##btn_%s", icons.ICON_MD_CODE, popup_id)) {
		im.OpenPopup(popup_id)
	}
	widgets.tooltip("Insert built-in or your own persistent custom Odin snippets at cursor (triggers also appear in autocomplete!)")
	if im.BeginPopup(popup_id) {
		im.PushStyleColorImVec4(.Text, p.accent)
		if im.MenuItem(fmt.ctprintf("%s Create / Save Custom Snippet...", icons.ICON_MD_ADD)) {
			cur_txt := _c_buf_string(buf^)
			seed_txt := cur_txt
			s0 := min(ide.sel_start, ide.sel_end)
			s1 := max(ide.sel_start, ide.sel_end)
			if s1 > s0 && s1 <= len(cur_txt) {
				seed_txt = cur_txt[s0:s1]
			}
			open_custom_snippet_creator(title_hint, seed_txt)
		}
		im.PopStyleColor()
		im.Separator()
		all_snips := user_snippets_snapshot(context.temp_allocator)
		del_name := ""
		for sn, si in all_snips {
			lbl := sn.trigger != "" \
				? fmt.ctprintf("[%s] %s##%s_m_%d", sn.trigger, sn.name, popup_id, si) \
				: fmt.ctprintf("%s##%s_m_%d", sn.name, popup_id, si)
			if im.MenuItem(lbl) {
				if ide.canvas_init {
					prim := cc.canvas_primary_cursor(&ide.canvas)
					lo, hi := cc.cursor_sel_range(prim)
					if cc.canvas_insert_snippet(&ide.canvas, lo, hi, sn.body, im.GetTime()) {
						_sync_canvas_back_to_ide_and_buf(ide, buf, min_cap, true)
						if dirty != nil do dirty^ = true
						inserted = true
					}
				} else {
					cur := _c_buf_string(buf^)
					ins := _clamp_utf8_boundary(cur, ide.cursor_pos)
					exp_body, ts_spans, ts_cnt := expand_snippet_tabstops(sn.body, "", 0, context.temp_allocator)
					s_after := strings.concatenate({cur[:ins], exp_body, cur[ins:]}, context.temp_allocator)
					_copy_to_c_buf_grow(buf, s_after, min_cap)
					new_c := _clamp_utf8_boundary(s_after, ts_cnt > 0 ? (ins + ts_spans[0][1]) : (ins + len(exp_body)))
					_arm_ide_restore(ide, s_after, new_c)
					if dirty != nil do dirty^ = true
					inserted = true
				}
			}
			if !sn.is_builtin {
				im.SameLine(0, 6)
				if im.SmallButton(fmt.ctprintf("%s##%s_del_%d", icons.ICON_MD_CLOSE, popup_id, si)) {
					del_name = sn.name
				}
			}
		}
		if del_name != "" {
			_ = user_snippets_delete(del_name, persist = true)
		}
		im.EndPopup()
	}
	return inserted
}

@(private = "file")
_is_same_package_as_tab :: proc(tab: ^_Tab_Doc, import_path, pkg_name: string) -> bool {
	if tab == nil || import_path == "" do return false
	if tab.pkg_dir != "" {
		pkgs := engine.proc_catalog_list_packages(context.temp_allocator)
		for pk in pkgs {
			if pk.import_path == import_path {
				if pk.dir_path != "" && engine.paths_equal(pk.dir_path, tab.pkg_dir) {
					return true
				}
				break
			}
		}
	}
	return false
}

@(private = "package")
_apply_pkg_tree_action_to_tab :: proc(
	act:     widgets.Package_Catalog_Tree_Action,
	tab:     ^_Tab_Doc,
	ide:     ^_Surface_IDE_State,
	min_cap: int = STUDIO_MIN_BUF_CAP,
) -> (edited: bool) {
	switch act.kind {
	case .None:
		return false
	case .Toggled_Pin:
		invalidate_dynamic_package_cache()
		return false
	case .Created_Library:
		_refresh_workspace_odin_files()
		invalidate_dynamic_package_cache()
		if act.created_file_path != "" {
			_ = open_file_in_studio(act.created_file_path)
		}
		return false
	case .Insert_Import:
		if tab == nil || ide == nil || act.import_path == "" do return false
		if is_protected_readonly_script_path(tab.abs_path) do return false
		if _is_same_package_as_tab(tab, act.import_path, act.import_alias) do return false
		cur := _c_buf_string(tab.buf)
		cpos := _clamp_utf8_boundary(cur, ide.cursor_pos)
		upd, _, new_c, did_ins := apply_catalog_import_insertion(cur, cpos, act.import_path, act.import_alias, "", context.temp_allocator)
		if did_ins {
			_copy_to_c_buf_grow(&tab.buf, upd, min_cap)
			_arm_ide_restore(ide, upd, new_c)
			tab.dirty = true
			_notify_buffer_edited(upd, false, tab.pkg_dir, false, tab.abs_path)
			return true
		}
		return false
	case .Select_Proc:
		if tab == nil || ide == nil || act.entry.name == "" do return false
		if is_protected_readonly_script_path(tab.abs_path) do return false
		cur := _c_buf_string(tab.buf)
		cpos := _clamp_utf8_boundary(cur, ide.cursor_pos)
		same_pkg := _is_same_package_as_tab(tab, act.entry.import_path, act.entry.package_name)
		upd, new_c := apply_catalog_proc_insertion(cur, cpos, act.entry, same_pkg, context.temp_allocator)
		_copy_to_c_buf_grow(&tab.buf, upd, min_cap)
		_arm_ide_restore(ide, upd, new_c)
		tab.dirty = true
		_notify_buffer_edited(upd, false, tab.pkg_dir, false, tab.abs_path)
		engine.proc_catalog_record_mru(act.entry.import_alias, act.entry.name)
		return true
	}
	return false
}

// Compact `Packages v` toolbar button & popup backed by the shared `Package_Catalog_Tree` widget.
@(private = "package")
_draw_packages_toolbar_popup :: proc(
	popup_id: cstring,
	tree_st:  ^widgets.Package_Catalog_Tree_State,
	q_buf:    []byte,
	tab:      ^_Tab_Doc,
	ide:      ^_Surface_IDE_State,
) -> (edited: bool) {
	if tree_st == nil do return false
	if im.Button(fmt.ctprintf("%s Packages v##btn_%s", icons.ICON_MD_FOLDER, popup_id)) {
		im.OpenPopup(popup_id)
	}
	widgets.tooltip("Browse Project Libraries, Haati Engine, & Odin Stdlib by package; 1-click Pin, +imp, Insert Call, or + New Library")
	im.SetNextWindowSizeConstraints({360, 260}, {560, 520})
	if im.BeginPopup(popup_id) {
		sr := widgets.search_bar(q_buf, widgets.Search_Bar_Opts{
			id         = "##emb_pkg_q",
			hint       = "Search packages, concepts ('int to string'), or 'mem.'...",
			mode       = .Popup,
			width      = 340,
			auto_focus = im.IsWindowAppearing(),
		})
		if sr.escape_close {
			im.CloseCurrentPopup()
			im.EndPopup()
			return false
		}
		if im.BeginChild("##emb_pkg_scroll", {0, 340}) {
			act := widgets.package_catalog_tree_draw(tree_st, widgets.Package_Catalog_Tree_Opts{
				id                  = "emb_pkg",
				mode                = .Code_Drawer,
				query               = sr.query,
				max_hits_per_pkg    = 20,
				show_filter_chips   = true,
				show_new_lib_button = true,
			})
			if act.kind != .None {
				edited = _apply_pkg_tree_action_to_tab(act, tab, ide)
				if act.kind == .Select_Proc || act.kind == .Created_Library {
					im.CloseCurrentPopup()
				}
			}
		}
		im.EndChild()
		im.EndPopup()
	}
	return edited
}
// =============================================================================
// Status Pill Helper (Shows Live Async Checker, Caret Ln/Col & Hot-Reload State)
// =============================================================================

@(private = "package")
_draw_scoped_pin_badge :: proc(pin: Scoped_Pin_Badge, show_mode_tag: bool) {
	col: im.Vec4
	lbl: cstring
	shape: widgets.BP_Pin_Socket_Shape = .Scalar_Copy
	clean_t := strings.trim_prefix(pin.odin_type, "^")

	if pin.is_output {
		_, _, col = thm.studio_symbol_visual(.Pin_Out)
		lbl = fmt.ctprintf("%s: %s", pin.name, pin.odin_type)
		shape = strings.has_prefix(clean_t, "[]") ? .Slice_View : (strings.has_prefix(clean_t, "[dynamic]") ? .Dynamic_Array : (strings.has_prefix(clean_t, "[") ? .Fixed_Array : .Scalar_Copy))
	} else if pin.pass_mode == .By_Reference {
		_, _, col = thm.studio_symbol_visual(.Pin_Ref)
		tag := show_mode_tag ? " (Ref)" : ""
		lbl = fmt.ctprintf("%s: ^%s%s", pin.name, clean_t, tag)
		shape = .By_Ref_Ptr
	} else {
		_, _, col = thm.studio_symbol_visual(.Pin_Copy)
		tag := show_mode_tag ? " (Copy)" : ""
		lbl = fmt.ctprintf("%s: %s%s", pin.name, pin.odin_type, tag)
		shape = strings.has_prefix(clean_t, "[]") ? .Slice_View : (strings.has_prefix(clean_t, "[dynamic]") ? .Dynamic_Array : (strings.has_prefix(clean_t, "[") ? .Fixed_Array : .Scalar_Copy))
	}

	dl   := im.GetWindowDrawList()
	pos  := im.GetCursorScreenPos()
	tsz  := im.CalcTextSize(lbl, nil, false, -1)
	pad  := im.Vec2{6.0, 2.0}
	sock_w := f32(14.0)
	pill_sz := im.Vec2{sock_w + tsz.x + pad.x * 2.0, max(tsz.y + pad.y * 2.0, 18.0)}
	rmax := pos + pill_sz

	im.DrawList_AddRectFilled(dl, pos, rmax, im.GetColorU32ImVec4(thm.with_alpha(col, 0.14)), 4.0)
	im.DrawList_AddRect(dl, pos, rmax, im.GetColorU32ImVec4(thm.with_alpha(col, 0.48)), 4.0, 1.0)
	widgets.draw_bp_pin_socket(dl, {pos.x + pad.x + 5.0, (pos.y + rmax.y) * 0.5}, col, shape, true, false, 0.82)
	im.DrawList_AddText(dl, {math.round(pos.x + pad.x + sock_w), math.round(pos.y + (pill_sz.y - tsz.y) * 0.5)}, im.GetColorU32ImVec4(col), lbl)
	im.Dummy(pill_sz)
}

@(private = "package")
_jump_studio_to_diagnostic :: proc(d: Studio_Diagnostic) {
	if _scoped.open && _scoped.focused {
		_jump_ide_to_line(&_scoped.ide, d.line, d.column)
		return
	}
	if _emb_scoped.open && _emb_scoped.focused {
		_jump_ide_to_line(&_emb_scoped.ide, d.line, d.column)
		return
	}
	if d.file != "" && os.exists(d.file) {
		has_act := _studio.active_tab >= 0 && _studio.active_tab < len(_studio.tabs)
		if !has_act || !diagnostic_matches_active_file(d.file, _studio.tabs[_studio.active_tab].abs_path) {
			if open_file_in_studio(d.file, d.line) && _studio.active_tab >= 0 && _studio.active_tab < len(_studio.tabs) {
				_jump_to_tab_line(&_studio.tabs[_studio.active_tab], d.line, d.column)
				return
			}
		}
	}
	if _studio.active_tab >= 0 && _studio.active_tab < len(_studio.tabs) {
		_jump_to_tab_line(&_studio.tabs[_studio.active_tab], d.line, d.column)
	} else {
		_jump_ide_to_line(&_studio.ide, d.line, d.column)
	}
}

@(private = "package")
_cycle_next_diagnostic :: proc(snap: Checker_Snapshot, dir: int = 1) {
	if len(snap.diagnostics) == 0 do return
	ordered := make([dynamic]Studio_Diagnostic, 0, len(snap.diagnostics), context.temp_allocator)
	for d in snap.diagnostics do if !d.is_warning do append(&ordered, d)
	for d in snap.diagnostics do if  d.is_warning do append(&ordered, d)
	if len(ordered) == 0 do return
	n := len(ordered)
	idx := ((_studio.diag_cycle_idx % n) + n) % n
	_jump_studio_to_diagnostic(ordered[idx])
	_studio.diag_cycle_idx = ((idx + (dir >= 0 ? 1 : -1)) % n + n) % n
}

@(private = "package")
_draw_checker_and_hot_pills :: proc(snap: Checker_Snapshot) {
	p := thm.palette()
	has_hard_err := snap.stage == .Syntax_Error || snap.stage == .Compiler_Error
	has_warn := false
	for d in snap.diagnostics {
		if !d.is_warning do has_hard_err = true
		else do has_warn = true
	}

	chk_col := p.text_muted
	pill_ic := icons.ICON_MD_CHECK
	switch snap.stage {
	case .Idle, .Pending_Syntax:
		chk_col = has_warn ? p.status_warning : p.text_muted
		pill_ic = has_warn ? icons.ICON_MD_WARNING : icons.ICON_MD_SYNC
	case .Syntax_OK, .Compiler_OK:
		chk_col = (has_hard_err ? p.status_error : (has_warn ? p.status_warning : p.status_success))
		pill_ic = (has_hard_err ? icons.ICON_MD_ERROR : (has_warn ? icons.ICON_MD_WARNING : icons.ICON_MD_CHECK))
	case .Running_Compiler:
		chk_col = p.status_info
		pill_ic = icons.ICON_MD_SYNC
	case .Syntax_Error, .Compiler_Error:
		chk_col = p.status_error
		pill_ic = icons.ICON_MD_ERROR
	}
	lbl_txt := snap.summary_label != "" ? snap.summary_label : "Idle (Typecheck ready)"
	if len(snap.diagnostics) > 0 {
		im.PushStyleColorImVec4(.Button, thm.with_alpha(chk_col, 0.22))
		im.PushStyleColorImVec4(.Text, chk_col)
		if im.SmallButton(fmt.ctprintf("%s %s##chk_pill_btn", pill_ic, lbl_txt)) {
			_cycle_next_diagnostic(snap, 1)
		}
		im.PopStyleColor(2)
		first_d := snap.diagnostics[0]
		for d in snap.diagnostics {
			if !d.is_warning {
				first_d = d
				break
			}
		}
		widgets.tooltip(fmt.ctprintf("Click or press F2 to jump to next diagnostic (%d total):\n%s:%d:%d — %s\n\nRead-only background typecheck (`odin check`). Does not trigger a build.", len(snap.diagnostics), filepath.base(first_d.file), first_d.line, first_d.column, first_d.message))
	} else {
		im.TextColored(chk_col, "%s", fmt.ctprintf("%s %s", pill_ic, lbl_txt))
		widgets.tooltip("Read-only background syntax/typecheck (`odin check`).\nVisual Scripts execute live in the Register VM; native script changes rebuild on Save+Rebuild / Relaunch.")
	}

	hot_st, hot_gen, hot_ms, hot_msg, _ := engine.hot_cartridge_status()
	if hot_st != .Idle && hot_msg != "" {
		im.SameLine()
		im.TextDisabled("|")
		im.SameLine()
		hcol := p.status_info
		if hot_st == .Swapped_OK do hcol = p.status_success
		else if hot_st == .Compile_Failed do hcol = p.status_error
		else if hot_st == .Schema_Changed || hot_st == .Rolled_Back do hcol = p.status_warning
		_ = hot_gen
		_ = hot_ms
		im.TextColored(hcol, "%s", fmt.ctprintf("%s %s", icons.ICON_MD_PLAY_ARROW, hot_msg))
	}
}

@(private = "package")
_draw_ide_footer_telemetry :: proc(ide: ^_Surface_IDE_State) {
	sel_len := abs(ide.sel_end - ide.sel_start)
	if sel_len > 0 {
		im.TextDisabled("%s", fmt.ctprintf("Ln %d, Col %d (%d selected)  |  Ctrl+Space: Autocomplete  |  Ctrl+F: Find  |  Ctrl+/: Comment  |  Ctrl+Wheel: Zoom (%d%%)", max(ide.caret_line, 1), max(ide.caret_col, 1), sel_len, int(math.round(_studio_zoom_val() * 100.0))))
	} else {
		im.TextDisabled("%s", fmt.ctprintf("Ln %d, Col %d  |  Ctrl+Space: Autocomplete  |  Ctrl+F: Find  |  Ctrl+/: Comment  |  Ctrl+Wheel: Zoom (%d%%)", max(ide.caret_line, 1), max(ide.caret_col, 1), int(math.round(_studio_zoom_val() * 100.0))))
	}
}
@(private = "package")
_draw_using_spaces_popup :: proc(
	popup_id:   cstring,
	search_id:  cstring,
	search_buf: []byte,
	sc:         ^_Scoped_Popup_State = nil,
	tab:        ^_Tab_Doc            = nil,
	ide:        ^_Surface_IDE_State  = nil,
) {
	if !im.BeginPopup(popup_id) do return
	defer im.EndPopup()

	p := thm.palette()
	is_scoped := sc != nil
	if is_scoped {
		im.TextColored(p.accent, icons.ICON_MD_CODE + " Blueprint Using & Spaces")
		sr := widgets.search_bar(search_buf, widgets.Search_Bar_Opts{
			id    = search_id,
			hint  = "Search math, linalg, self, ease...",
			mode  = .Popup,
			width = 260,
		})
		if sr.escape_close {
			im.CloseCurrentPopup()
			return
		}
		terms := widgets.search_terms(sr.query)
		im.Separator()
		for spec in get_using_space_catalog(context.temp_allocator) {
			if !spec.hot_safe do continue
			if len(terms) > 0 && !widgets.search_match(fmt.tprintf("%s %s %s", spec.label, spec.description, spec.pkg_alias), terms) {
				continue
			}
			active := sc.using_query_cb != nil && sc.using_query_cb(spec.id, sc.commit_user_ptr)
			if im.MenuItem(fmt.ctprintf("%s %s", active ? icons.ICON_MD_CHECK : " ", spec.label)) && sc.using_toggle_cb != nil {
				new_sig := sc.using_toggle_cb(spec.id, sc.commit_user_ptr)
				if new_sig != "" {
					prev_a := context.allocator
					context.allocator = runtime.default_allocator()
					delete(sc.signature_banner)
					sc.signature_banner = strings.clone(new_sig)
					context.allocator = prev_a
				}
				if sc == &_scoped {
					_notify_scoped_popup_edited(false)
				} else {
					vfile := sc.backing_file_abs != "" ? sc.backing_file_abs : ((sc.is_graph_node && sc.is_full_decl) ? SCOPED_NODE_DECL_VIRTUAL_FILE : "")
					pkg   := sc.backing_pkg_dir != "" ? sc.backing_pkg_dir : "haati/hot_scripts"
					_notify_buffer_edited(_c_buf_string(sc.buf[:]), !sc.is_full_decl, pkg, false, vfile)
				}
			}
			widgets.tooltip(fmt.ctprintf("%s", spec.description))
		}
		return
	}

	if tab == nil do return
	is_hot_script := strings.contains(tab.pkg_dir, "hot_scripts")
	src_cur := _c_buf_string(tab.buf)

	im.TextColored(p.accent, icons.ICON_MD_CODE + " Import & Using Spaces")
	sr := widgets.search_bar(search_buf, widgets.Search_Bar_Opts{
		id    = search_id,
		hint  = "Search engine, input_manager, math, physics3d...",
		mode  = .Popup,
		width = 300,
	})
	if sr.escape_close {
		im.CloseCurrentPopup()
		return
	}
	terms := widgets.search_terms(sr.query)
	if is_protected_readonly_script_path(tab.abs_path) {
		im.TextDisabled("Read-only core/engine script — cannot edit imports here.")
		return
	}
	unused_now := detect_unused_odin_imports(src_cur, context.temp_allocator)
	if len(unused_now) > 0 {
		if im.SmallButton(fmt.ctprintf("Comment Unused Imports (%d)", len(unused_now))) {
			if updated, cnt := comment_out_unused_odin_imports(src_cur, context.temp_allocator); cnt > 0 {
				im.ClearActiveID()
				_copy_to_c_buf_grow(&tab.buf, updated, STUDIO_MIN_BUF_CAP)
				tab.dirty = true
				s_after := _c_buf_string(tab.buf)
				_notify_buffer_edited(s_after, false, tab.pkg_dir)
			}
		}
		widgets.tooltip("Comment out unused import lines (shown grayed out) so Odin check compiles cleanly")
	}
	im.Separator()

	for spec in get_using_space_catalog(context.temp_allocator) {
		if spec.id == "self" do continue
		if len(terms) > 0 && !widgets.search_match(fmt.tprintf("%s %s %s", spec.label, spec.description, spec.pkg_alias), terms) {
			continue
		}
		using_line := strings.has_prefix(spec.id, "using_") ? fmt.tprintf("using %s", spec.pkg_alias) : ""
		already_in := (spec.import_line != "" && strings.contains(src_cur, spec.import_line)) && (using_line == "" || strings.contains(src_cur, using_line))
		blocked_in_hot := is_hot_script && !spec.hot_safe
		if blocked_in_hot do im.BeginDisabled()
		lbl := blocked_in_hot \
			? fmt.ctprintf("  %s (Plugin/Engine files only)", spec.label) \
			: fmt.ctprintf("%s %s", already_in ? icons.ICON_MD_CHECK : "+", spec.label)
		if im.MenuItem(lbl) && !already_in {
			if new_src, changed := inject_using_space_into_source(src_cur, spec, context.temp_allocator); changed {
				im.ClearActiveID()
				_copy_to_c_buf_grow(&tab.buf, new_src, STUDIO_MIN_BUF_CAP)
				tab.dirty = true
				s_after := _c_buf_string(tab.buf)
				_notify_buffer_edited(s_after, false, tab.pkg_dir)
			}
		}
		if blocked_in_hot do im.EndDisabled()
		widgets.tooltip(fmt.ctprintf("%s", spec.description))
	}
}

@(private = "package")
_draw_scoped_using_chip_bar :: proc(sc: ^_Scoped_Popup_State, popup_id: cstring, search_id: cstring) {
	if sc == nil || !sc.is_graph_node || sc.using_toggle_cb == nil || sc.using_query_cb == nil do return
	p := thm.palette()
	if im.SmallButton(fmt.ctprintf("%s Using / Spaces##btn_%s", icons.ICON_MD_ADD, popup_id)) {
		im.OpenPopup(popup_id)
	}
	widgets.tooltip("Select Odin `using` scopes and packages (`using self` Blueprint vars, `using math`, `using linalg`, `ease`, `rand`) without guessing imports!")

	for spec in get_using_space_catalog(context.temp_allocator) {
		if !spec.hot_safe do continue
		if sc.using_query_cb(spec.id, sc.commit_user_ptr) {
			im.SameLine()
			im.PushStyleColorImVec4(.Button, thm.with_alpha(p.accent, 0.24))
			if im.SmallButton(fmt.ctprintf("%s %s##uchip_%s_%s", icons.ICON_MD_CHECK, spec.label, spec.id, popup_id)) {
				new_sig := sc.using_toggle_cb(spec.id, sc.commit_user_ptr)
				if new_sig != "" {
					prev_a := context.allocator
					context.allocator = runtime.default_allocator()
					delete(sc.signature_banner)
					sc.signature_banner = strings.clone(new_sig)
					context.allocator = prev_a
				}
				if sc == &_scoped {
					_notify_scoped_popup_edited(false)
				} else {
					vfile := sc.backing_file_abs != "" ? sc.backing_file_abs : ((sc.is_graph_node && sc.is_full_decl) ? SCOPED_NODE_DECL_VIRTUAL_FILE : "")
					pkg   := sc.backing_pkg_dir != "" ? sc.backing_pkg_dir : "haati/hot_scripts"
					_notify_buffer_edited(_c_buf_string(sc.buf[:]), !sc.is_full_decl, pkg, false, vfile)
				}
			}
			im.PopStyleColor()
			widgets.tooltip(fmt.ctprintf("%s (Click chip to toggle)", spec.description))
		}
	}

	_draw_using_spaces_popup(popup_id, search_id, sc.using_search_buf[:], sc = sc)
}

@(private = "package")
_draw_surface_diagnostics_panel :: proc(
	id_prefix:        string,
	diags:            []Studio_Diagnostic,
	ide:              ^_Surface_IDE_State,
	tab:              ^_Tab_Doc = nil,
	hot_stderr:       string    = "",
	stderr_height:    f32       = 68.0,
	show_file_in_loc: bool      = false,
	allow_open_file:  bool      = false,
) {
	st := thm.studio_tokens()
	// Snapshot tab identity up front: `open_file_in_studio` inside the loop can grow
	// `_studio.tabs` and invalidate the incoming `tab` pointer on subsequent iterations.
	tab_uid  := tab != nil ? tab.uid : 0
	tab_path := tab != nil ? strings.clone(tab.abs_path, context.temp_allocator) : ""
	for d, di in diags {
		col := d.is_warning ? st.diag_warn_fg : st.diag_err_fg
		sev_ic := cstring(d.is_warning ? icons.ICON_MD_WARNING : icons.ICON_MD_ERROR)
		sev_lb := d.is_warning ? "Warn" : "Error"
		loc_str := show_file_in_loc \
			? fmt.tprintf("%s:%d:%d", filepath.base(d.file), d.line, d.column) \
			: fmt.tprintf("Line %d:%d", d.line, d.column)
		if jumped, _ := widgets.diagnostic_row(fmt.tprintf("%s_%d", id_prefix, di), col, sev_ic, sev_lb, loc_str, d.message); jumped {
			if allow_open_file && d.file != "" && os.exists(d.file) && (tab_uid == 0 || !diagnostic_matches_active_file(d.file, tab_path)) {
				if open_file_in_studio(d.file, d.line) && _studio.active_tab >= 0 && _studio.active_tab < len(_studio.tabs) {
					_jump_to_tab_line(&_studio.tabs[_studio.active_tab], d.line, d.column)
				}
			} else if tab_uid != 0 {
				for &tb in _studio.tabs {
					if tb.uid == tab_uid {
						_jump_to_tab_line(&tb, d.line, d.column)
						break
					}
				}
			} else if ide != nil {
				_jump_ide_to_line(ide, d.line, d.column)
			}
		}
	}
	if hot_stderr != "" {
		_ = widgets.copyable_code_block(fmt.tprintf("##%s_stderr", id_prefix), hot_stderr, "Hot Cartridge Build Output", stderr_height)
	}
}
