package code_studio

// Code Studio syntax-highlighted editor surface, wavy squiggles, call-tip pill, smart hover card & autocomplete popup.

import "base:runtime"
import "core:fmt"
import "core:path/filepath"
import "core:strings"
import cc "haati:editor/code_canvas"
import "haati:editor/icons"
import thm "haati:editor/theme"
import "haati:editor/widgets"
import "haati:engine"
import gfx "haati:engine/gfx"
import intel "haati:editor/odin_intel"
import im "haati:external/odin-imgui"

@(private = "package")
_draw_syntax_code_surface :: proc(
	child_id:       cstring,
	buf:            ^[]byte,
	size:           im.Vec2,
	diags:          []Studio_Diagnostic,
	ide:            ^_Surface_IDE_State,
	pins:           []Scoped_Pin_Badge = nil,
	is_scoped_body: bool               = false,
	scroll_to_line: ^int               = nil,
	dirty:          ^bool              = nil,
	pkg_dir:        string             = "",
	active_file:    string             = "",
	read_only:      bool               = false,
	tab_id:         u64                = 0,
) -> (edited: bool) {
	if buf == nil do return false
	min_cap := is_scoped_body ? SCOPED_MIN_BUF_CAP : STUDIO_MIN_BUF_CAP
	_ensure_buf_capacity(buf, 1, min_cap)
	_ensure_zoom_init()
	p  := thm.palette()
	st := thm.studio_tokens()
	io := im.GetIO()

	// Inline Find & Replace Bar (`Ctrl+F`), Go-to-Line Bar (`Ctrl+G`), Rename (`Shift+F6`), Extract Proc (`Ctrl+Alt+M`)
	discrete_replace := false
	if _draw_find_replace_bar(ide, buf, scroll_to_line, read_only) {
		edited           = true
		discrete_replace = true
	}
	_draw_goto_line_bar(ide, buf^, scroll_to_line)
	if !read_only {
		if _draw_semantic_rename_bar(ide, buf, active_file, is_scoped_body, dirty, pkg_dir) {
			edited           = true
			discrete_replace = true
		}
		if _draw_extract_proc_bar(ide, buf, active_file, is_scoped_body, dirty, pkg_dir) {
			edited           = true
			discrete_replace = true
		}
	}
	if discrete_replace {
		ide.doc_edit_rev += 1
	}

	child_size := size
	if ide.find_open && child_size.y > 40.0 {
		child_size.y -= 36.0
	}
	if ide.goto_open && child_size.y > 40.0 {
		child_size.y -= 36.0
	}
	if ide.rename_bar_open && child_size.y > 40.0 {
		child_size.y -= 36.0
	}
	if ide.extract_popup_open && child_size.y > 40.0 {
		child_size.y -= 36.0
	}

	// Push crisp vector-rasterized scaled font (`PushFontFloat` in ImGui 1.92) BEFORE `BeginChild`
	// so line heights, gutter numbers, caret, selection, and colored syntax tokens match 1:1!
	// Popped right after `im.EndChild()` so popups/tooltips stay cleanly readable even at 240% code zoom.
	scaled_font_px := max(im.GetStyle().FontSizeBase * _studio_zoom_val(), 10.5)
	im.PushFontFloat(widgets.mono_font, scaled_font_px)

	im.PushStyleColorImVec4(.ChildBg, st.code_child_bg)
	im.PushStyleVarImVec2(.WindowPadding, {0, 0})
	outer_open := im.BeginChild(child_id, child_size, {.Borders}, {.NoScrollbar, .NoScrollWithMouse})
	im.PopStyleVar()
	im.PopStyleColor()
	if !outer_open {
		im.EndChild()
		im.PopFont()
		return edited
	}

	outer_pos  := im.GetWindowPos()
	outer_size := im.GetWindowSize()
	outer_dl   := im.GetWindowDrawList()

	// Clear single-frame navigation requests before evaluating shortcuts, CodeLens clicks, Ctrl+Click, or context menu
	ide.req_jump_ident  = ""
	ide.req_jump_rec    = ""
	ide.req_jump_offset = -1
	ide.req_refs_ident  = ""
	ide.req_refs_rec    = ""
	ide.req_refs_line   = 0

	// Handle `Ctrl + MouseWheel` Zoom inside hovered code surface with zero 1-frame font lag
	// and exact cursor-anchored vertical (Drum-Roll aware) + horizontal scroll preservation!
	surface_hovered := im.IsWindowHovered(im.HoveredFlags_ChildWindows | im.HoveredFlags_AllowWhenBlockedByActiveItem)
	surface_focused := im.IsWindowFocused({.ChildWindows})
	if surface_hovered && io.KeyCtrl && io.MouseWheel != 0 {
		old_zoom   := _studio_zoom_val()
		old_line_h := max(im.GetTextLineHeight(), 8.0)
		set_studio_code_zoom(old_zoom + io.MouseWheel * CODE_ZOOM_STEP)
		new_zoom := _studio_zoom_val()
		io.MouseWheel = 0
		if abs(new_zoom - old_zoom) > 1e-5 {
			// Re-push font immediately so line heights and gutter match `new_zoom` THIS frame (zero lag).
			im.PopFont()
			scaled_font_px = max(im.GetStyle().FontSizeBase * new_zoom, 10.5)
			im.PushFontFloat(widgets.mono_font, scaled_font_px)
			new_line_h := max(im.GetTextLineHeight(), 8.0)

			// Anchor hovered visual row (including Drum-Roll magnification) under the mouse pointer.
			rel_y := clamp(io.MousePos.y - outer_pos.y, 0.0, max(outer_size.y, 1.0))
			old_cy := max(ide.last_scroll_y + rel_y - 6.0, 0.0)
			vc_now := max(cc.fold_map_visual_count(&ide.canvas.folds), 1)
			d_en    := _studio.drum_focus_enabled
			d_boost := clamp(_studio.drum_focus_boost, 1.00, 3.00)
			d_range := clamp(_studio.drum_focus_range, 2.0, 28.0)
			hov_vr  := clamp(hit_test_code_drum_vis_row(old_cy, vc_now, ide.drum_focus_vr, old_line_h, d_en, d_boost, d_range), 0, vc_now - 1)
			old_rg  := compute_code_drum_row(hov_vr, ide.drum_focus_vr, old_line_h, d_en, d_boost, d_range)
			frac_r  := clamp((old_cy - old_rg.y_offset) / max(old_rg.row_h, 1.0), 0.0, 1.0)
			new_rg  := compute_code_drum_row(hov_vr, ide.drum_focus_vr, new_line_h, d_en, d_boost, d_range)
			ide.pending_scroll_y     = max(new_rg.y_offset + frac_r * new_rg.row_h + 6.0 - rel_y, 0.0)
			ide.has_pending_scroll_y = true

			est_gutter := max(old_line_h * 5.05, 64.0)
			pane_w_est := max(outer_size.x - est_gutter, 32.0)
			rel_x := clamp(io.MousePos.x - (outer_pos.x + est_gutter), 0.0, pane_w_est)
			ide.pending_scroll_x     = widgets.compute_mouse_anchored_scroll(ide.last_scroll_x, rel_x, old_zoom, new_zoom, pane_w_est)
			ide.has_pending_scroll_x = true
		}
	}
	if surface_focused && io.KeyCtrl && !io.KeyShift && !io.KeyAlt && im.IsKeyPressed(.B, false) {
		s_cur := _c_buf_string(buf^)
		if sym, rec, _, ok_s := extract_symbol_at_offset(s_cur, ide.cursor_pos, context.temp_allocator); ok_s && sym != "" {
			ide.req_jump_ident  = sym
			ide.req_jump_rec    = rec
			ide.req_jump_offset = ide.cursor_pos
		}
	}
	if surface_focused && io.KeyShift && io.KeyAlt && !io.KeyCtrl && !read_only && im.IsKeyPressed(.F, false) {
		if ide.surface_id_seq == 0 {
			_studio.next_tab_uid += 1
			ide.surface_id_seq = _studio.next_tab_uid
		}
		format_document_async_request(ide.surface_id_seq, ide.doc_edit_rev, _c_buf_string(buf^), false)
	}
	if !read_only && !discrete_replace && ide.surface_id_seq != 0 {
		if fmt_ready, fmt_txt := format_document_async_poll(ide.surface_id_seq, ide.doc_edit_rev, context.temp_allocator); fmt_ready {
			if fmt_txt != _c_buf_string(buf^) {
				c_now := _clamp_utf8_boundary(fmt_txt, ide.cursor_pos)
				_copy_to_c_buf_grow(buf, fmt_txt, is_scoped_body ? SCOPED_MIN_BUF_CAP : STUDIO_MIN_BUF_CAP)
				_arm_ide_restore(ide, fmt_txt, c_now)
				if dirty != nil do dirty^ = true
				edited = true
			}
		}
	}
	if surface_focused && io.KeyShift && !io.KeyCtrl && !io.KeyAlt && im.IsKeyPressed(.F12, false) {
		s_cur := _c_buf_string(buf^)
		if sym, rec, _, ok_s := extract_symbol_at_offset(s_cur, ide.cursor_pos, context.temp_allocator); ok_s && sym != "" {
			ide.req_refs_ident = sym
			ide.req_refs_rec   = rec
		}
	}
	poll_search_everywhere_shortcut(surface_focused)
	if !read_only && surface_focused && io.KeyShift && !io.KeyCtrl && !io.KeyAlt && im.IsKeyPressed(.F6, false) {
		s_cur := _c_buf_string(buf^)
		is_loc, old_sym, _, _ := _find_enclosing_proc_bounds(s_cur, ide.cursor_pos)
		if old_sym == "" do old_sym = extract_ident_at(s_cur, ide.cursor_pos)
		if old_sym != "" {
			prev_a := context.allocator
			context.allocator = runtime.default_allocator()
			if ide.rename_old_sym != "" do delete(ide.rename_old_sym)
			ide.rename_old_sym = strings.clone(old_sym)
			context.allocator = prev_a
			ide.rename_is_local = is_loc
			widgets.buf_set(ide.rename_buf[:], old_sym)
			ide.rename_bar_open  = true
			ide.rename_bar_focus = true
		}
	}
	if !read_only && surface_focused && io.KeyCtrl && io.KeyAlt && !io.KeyShift && im.IsKeyPressed(.M, false) {
		if ide.sel_start != ide.sel_end {
			widgets.buf_set(ide.extract_proc_buf[:], "extracted_step")
			ide.extract_popup_open  = true
			ide.extract_popup_focus = true
		}
	}
	if surface_focused && io.KeyCtrl && !io.KeyAlt {
		if !io.KeyShift && im.IsKeyPressed(.W, false) {
			s_cur := _c_buf_string(buf^)
			chain := compute_ast_selection_chain(s_cur, ide.cursor_pos, context.temp_allocator)
			cur_lo := min(ide.sel_start, ide.sel_end)
			cur_hi := max(ide.sel_start, ide.sel_end)
			for r in chain {
				if (r[1] - r[0]) > (cur_hi - cur_lo) && r[0] <= cur_lo && r[1] >= cur_hi {
					prev_a := context.allocator
					context.allocator = runtime.default_allocator()
					append(&ide.expand_sel_stack, [2]int{cur_lo, cur_hi})
					context.allocator = prev_a
					ide.cmd_set_sel_active = true
					ide.cmd_set_sel_s      = r[0]
					ide.cmd_set_sel_e      = r[1]
					break
				}
			}
		} else if io.KeyShift && im.IsKeyPressed(.W, false) {
			if len(ide.expand_sel_stack) > 0 {
				prev_r := ide.expand_sel_stack[len(ide.expand_sel_stack) - 1]
				pop(&ide.expand_sel_stack)
				ide.cmd_set_sel_active = true
				ide.cmd_set_sel_s      = prev_r[0]
				ide.cmd_set_sel_e      = prev_r[1]
			}
		}
	}
	// Guard with `!io.KeyAlt` so Windows European AltGr (`Ctrl+Alt+...` for `{`, `}`, `[`, `]`, `@`, `~`, `\`)
	// NEVER misfires Find (`Ctrl+F`), Go-to-Line (`Ctrl+G`), Reset Zoom (`Ctrl+0`), or Duplicate (`Ctrl+D`)!
	// Note: editing shortcuts (`Ctrl+/`, `Ctrl+D`, `Ctrl+Z/Y`, `Ctrl+Shift+L`, `Ctrl+Alt+Up/Down`,
	// `Alt+Up/Down`, `Alt+J`, `Shift+Tab`) are owned exclusively by `studio_canvas_bridge` so they NEVER double-fire.
	if surface_focused && io.KeyCtrl && !io.KeyAlt {
		if im.IsKeyPressed(.Equal, false) || im.IsKeyPressed(.KeypadAdd, false) {
			set_studio_code_zoom(_studio.code_zoom + CODE_ZOOM_STEP)
		} else if im.IsKeyPressed(.Minus, false) || im.IsKeyPressed(.KeypadSubtract, false) {
			set_studio_code_zoom(_studio.code_zoom - CODE_ZOOM_STEP)
		} else if im.IsKeyPressed(._0, false) || im.IsKeyPressed(.Keypad0, false) {
			set_studio_code_zoom(1.0)
		} else if im.IsKeyPressed(.F, false) || im.IsKeyPressed(.H, false) {
			ide.find_open           = true
			ide.find_focus_next     = true
			ide.find_current_offset = ide.cursor_pos
		} else if im.IsKeyPressed(.G, false) {
			ide.goto_open       = !ide.goto_open
			ide.goto_focus_next = ide.goto_open
		} else if !read_only && im.IsKeyPressed(.Space, false) {
			ide.ac_force_open    = true
			ide.ac_dismissed_pos = -1
		}
	}
	ac_keys_focused := surface_focused || (ide.canvas_init && ide.canvas.focused)
	if !read_only && ac_keys_focused && ide.ac_open && !io.KeyAlt && !io.KeyCtrl {
		if im.IsKeyPressed(.UpArrow, true) {
			ide.ac_selected_idx -= 1
			ide.ac_nav_moved     = true
			ide.ac_user_selected = true
		} else if im.IsKeyPressed(.DownArrow, true) {
			ide.ac_selected_idx += 1
			ide.ac_nav_moved     = true
			ide.ac_user_selected = true
		} else if !io.KeyShift && ide.ac_accept_len > 0 && im.IsKeyPressed(.Tab, false) {
			ide.ac_pending_accept = true
		} else if im.IsKeyPressed(.Enter, false) || im.IsKeyPressed(.KeypadEnter, false) {
			if !io.KeyShift && ide.ac_accept_len > 0 && (ide.ac_user_selected || ide.ac_force_open) {
				ide.ac_pending_accept = true
			} else {
				// JetBrains soft-preselection (and Shift+Enter): dismiss auto-popup and insert a normal newline!
				ide.ac_open              = false
				ide.ac_force_open        = false
				ide.ac_user_selected     = false
				ide.ac_pending_accept    = false
				ide.ac_popup_interacting = false
				ide.ac_popup_dragging    = false
				ide.ac_popup_min         = {}
				ide.ac_popup_max         = {}
				ide.ac_dismissed_pos     = ide.cursor_pos
			}
		}
	}
	req_alt_enter_qf := false
	if !read_only && surface_focused && io.KeyAlt && !io.KeyCtrl {
		if im.IsKeyPressed(.Enter, false) || im.IsKeyPressed(.KeypadEnter, false) {
			req_alt_enter_qf = true
		}
	}
	if ac_keys_focused && im.IsKeyPressed(.Escape, false) {
		if ide.ac_open {
			ide.ac_open              = false
			ide.ac_force_open        = false
			ide.ac_user_selected     = false
			ide.ac_pending_accept    = false
			ide.ac_popup_interacting = false
			ide.ac_popup_dragging    = false
			ide.ac_popup_min         = {}
			ide.ac_popup_max         = {}
			ide.ac_dismissed_pos     = ide.cursor_pos
		} else if ide.goto_open {
			ide.goto_open = false
		} else if ide.find_open {
			ide.find_open = false
		}
	}

	// Ensure Piece-Table canvas is synced ONCE at the top of the frame (O(1) on idle frames!)
	_ensure_ide_canvas_ready(ide, buf, read_only, tab_id)
	src_before := cc.canvas_text(&ide.canvas)
	_ensure_ide_surface_cache(ide, src_before)
	line_starts  := ide.cached_line_starts[:]
	num_lines    := max(len(line_starts), 1)
	line_h       := im.GetTextLineHeight()
	lb_slot_w    := max(line_h * 1.50, 22.0)
	max_num_txt  := fmt.ctprintf("%d", max(num_lines, 9999))
	num_slot_w   := max(im.CalcTextSize(max_num_txt).x + 8.0, line_h * 2.4)
	fold_slot_w  := max(line_h * 1.15, 18.0)
	gutter_w     := lb_slot_w + num_slot_w + fold_slot_w
	pad_x        := f32(8.0)
	pad_y        := f32(6.0)

	// Compute 1-based `(caret_line, caret_col)` in O(log L) via Piece Table binary search
	cpos_clamped := clamp(ide.cursor_pos, 0, len(src_before))
	caret_ln, caret_col_0 := cc.pt_offset_to_line_col(&ide.canvas.pt, cpos_clamped)
	caret_col := caret_col_0 + 1
	ide.caret_line = caret_ln
	ide.caret_col  = caret_col

	diags_on_line := make(map[int][dynamic]Studio_Diagnostic, context.temp_allocator)
	diag_by_line  := make(map[int]Studio_Diagnostic, context.temp_allocator)
	for d in diags {
		if !diagnostic_matches_active_file(d.file, active_file) do continue
		arr, has_arr := diags_on_line[d.line]
		if !has_arr {
			arr = make([dynamic]Studio_Diagnostic, 0, 2, context.temp_allocator)
		}
		append(&arr, d)
		diags_on_line[d.line] = arr
		prev_d, existed := diag_by_line[d.line]
		if !existed || (prev_d.is_warning && !d.is_warning) || (prev_d.is_stale && !d.is_stale) {
			diag_by_line[d.line] = d
		}
	}

	mpos_chip        := io.MousePos
	allow_chip_hover := surface_hovered && !ide.ac_open
	if !io.KeyCtrl && io.MouseWheel != 0 &&
	   mpos_chip.x >= outer_pos.x && mpos_chip.x < outer_pos.x + gutter_w &&
	   mpos_chip.y >= outer_pos.y && mpos_chip.y < outer_pos.y + outer_size.y {
		ide.pending_scroll_y     = max(ide.last_scroll_y - io.MouseWheel * line_h * 3.0, 0.0)
		ide.has_pending_scroll_y = true
		io.MouseWheel            = 0
	}

	// Open independent scrollable code pane strictly to the right of the pinned gutter so
	// horizontal scrolling / zoom NEVER overlaps line numbers or clips left-edge code characters.
	im.SetCursorScreenPos({outer_pos.x + gutter_w, outer_pos.y})
	im.PushStyleColorImVec4(.ChildBg, st.code_child_bg)
	im.PushStyleVarImVec2(.WindowPadding, {0, 0})
	code_win_flags: im.WindowFlags = {.HorizontalScrollbar}
	if io.KeyCtrl {
		code_win_flags += {.NoScrollWithMouse}
	}
	code_pane_w := max(outer_size.x - gutter_w, 32.0)
	open_code := im.BeginChild("##code_text_pane", {code_pane_w, outer_size.y}, {}, code_win_flags)
	im.PopStyleVar()
	im.PopStyleColor()
	if !open_code {
		if ide.cmd_restore_applied {
			_clear_ide_pending_restore(ide)
			ide.cmd_restore_applied = false
		}
		im.EndChild()
		im.EndChild()
		im.PopFont()
		return edited
	}

	win_pos := im.GetWindowPos()
	win_h   := im.GetWindowHeight()
	win_w   := im.GetWindowWidth()

	// Sync `Fold_Map` BEFORE computing visual row heights/scrolling (`ide.canvas` already synced above!)
	_sync_ide_folds_to_canvas(ide)
	vis_count := cc.fold_map_visual_count(&ide.canvas.folds)
	sp_w_base := max(im.CalcTextSize(" ").x, 5.0)

	// Text IDE Drum-Roll Focus Mode (ON by default; strictly decoupled from Ctrl+MouseWheel zoom!)
	// NOTE: Uses unclamped `focus_list_step_focus_y` (NOT `[0..1]`-clamped `focus_list_step_factor`!) so the
	// magnified focal row tracks whichever line you are actually typing on (line 1, 19, 500, etc.)!
	drum_en    := _studio.drum_focus_enabled
	drum_boost := clamp(_studio.drum_focus_boost, 1.00, 3.00)
	drum_range := clamp(_studio.drum_focus_range, 2.0, 28.0)
	live_caret_ln := caret_ln
	if len(ide.canvas.cursors) > 0 {
		cln, _ := cc.pt_offset_to_line_col(&ide.canvas.pt, ide.canvas.cursors[0].pos)
		if cln >= 1 do live_caret_ln = cln
	}
	caret_vr_target := f32(cc.fold_map_logical_to_visual(&ide.canvas.folds, clamp(live_caret_ln, 1, num_lines)))
	if !drum_en {
		ide.drum_focus_vr   = caret_vr_target
		ide.drum_focus_init = false
	} else {
		if !ide.drum_focus_init {
			ide.drum_focus_vr   = caret_vr_target
			ide.drum_focus_init = true
		} else {
			dt_d := clamp(io.DeltaTime, 0.0, 0.05)
			next_vr, drum_anim := widgets.focus_list_step_focus_y(ide.drum_focus_vr, caret_vr_target, dt_d, 18.0, 0.01)
			ide.drum_focus_vr = next_vr
			if drum_anim do widgets.focus_list_note_active_anim()
		}
	}
	drum_vr := ide.drum_focus_vr

	if ide.cmd_jump_line > 0 && len(line_starts) > 0 {
		clamped_jmp := clamp(ide.cmd_jump_line, 1, len(line_starts))
		if cc.fold_map_expand_line(&ide.canvas.folds, clamped_jmp, num_lines) {
			_mirror_canvas_folds_to_ide(ide)
			vis_count = cc.fold_map_visual_count(&ide.canvas.folds)
		}
		if ide.cmd_jump_offset < 0 {
			col_off := max(ide.cmd_jump_col - 1, 0)
			ide.cmd_jump_offset = _clamp_utf8_boundary(src_before, line_starts[clamped_jmp - 1] + col_off)
		}
		ide.cmd_jump_line    = 0
		ide.cmd_jump_col     = 0
		ide.ac_refocus_input = true
		jmp_vr := cc.fold_map_logical_to_visual(&ide.canvas.folds, clamped_jmp)
		jmp_rg := compute_code_drum_row(jmp_vr, drum_vr, line_h, drum_en, drum_boost, drum_range)
		center_y := max(jmp_rg.y_offset + pad_y - max(win_h * 0.35, 48.0), 0.0)
		ide.forced_scroll_y     = center_y
		ide.force_scroll_frames = 2
		im.SetScrollY(center_y)
	}
	if scroll_to_line != nil && scroll_to_line^ > 0 {
		if cc.fold_map_expand_line(&ide.canvas.folds, clamp(scroll_to_line^, 1, num_lines), num_lines) {
			_mirror_canvas_folds_to_ide(ide)
			vis_count = cc.fold_map_visual_count(&ide.canvas.folds)
		}
		scr_vr := cc.fold_map_logical_to_visual(&ide.canvas.folds, clamp(scroll_to_line^, 1, num_lines))
		scr_rg := compute_code_drum_row(scr_vr, drum_vr, line_h, drum_en, drum_boost, drum_range)
		center_y := max(scr_rg.y_offset + pad_y - max(win_h * 0.35, 48.0), 0.0)
		ide.forced_scroll_y     = center_y
		ide.force_scroll_frames = 2
		im.SetScrollY(center_y)
		scroll_to_line^ = 0
		ide.has_pending_scroll_y = false
	} else if ide.force_scroll_frames > 0 {
		im.SetScrollY(ide.forced_scroll_y)
	} else if ide.has_pending_scroll_y {
		im.SetScrollY(max(ide.pending_scroll_y, 0.0))
		ide.has_pending_scroll_y = false
	}
	if ide.has_pending_scroll_x {
		im.SetScrollX(max(ide.pending_scroll_x, 0.0))
		ide.has_pending_scroll_x = false
	}

	flash_alpha := f32(0.0)
	if ide.flash_line > 0 && ide.flash_until_sec > 0 {
		rem_flash := ide.flash_until_sec - im.GetTime()
		if rem_flash > 0 {
			flash_alpha = clamp(f32(rem_flash / 1.25), 0.0, 1.0) * 0.36
		} else {
			ide.flash_line      = 0
			ide.flash_until_sec = 0
		}
	}

	origin  := im.GetCursorScreenPos()
	dl      := im.GetWindowDrawList()
	avail   := im.GetContentRegionAvail()
	total_h := max(compute_code_drum_total_h(vis_count + 5, drum_vr, line_h, drum_en, drum_boost, drum_range) + pad_y * 2.0, avail.y)

	char_adv_est := max(im.CalcTextSize("M").x, 7.0) * (drum_en ? drum_boost : 1.0)
	extra_lens_w := (_studio.show_error_lens && len(diags_on_line) > 0) ? f32(220.0) : f32(48.0)
	max_line_px  := max(avail.x, f32(ide.cache_max_cols) * char_adv_est + extra_lens_w)
	first_vis_r  := clamp(hit_test_code_drum_vis_row(win_pos.y - origin.y - pad_y, vis_count, drum_vr, line_h, drum_en, drum_boost, drum_range) - 2, 0, max(vis_count - 1, 0))
	last_vis_r   := clamp(hit_test_code_drum_vis_row(win_pos.y + win_h - origin.y - pad_y, vis_count, drum_vr, line_h, drum_en, drum_boost, drum_range) + 2, first_vis_r, max(vis_count - 1, 0))
	top_vis_row  := hit_test_code_drum_vis_row(win_pos.y - origin.y - pad_y, vis_count, drum_vr, line_h, drum_en, drum_boost, drum_range)
	top_vis_ln   := cc.fold_map_visual_to_logical(&ide.canvas.folds, top_vis_row)

	// 1. Active Caret Line Highlight, Flash Highlight & Error Line Tinting (strictly mapped via `Fold_Map` + Drum Focus!)
	code_x                := origin.x
	qf_clicked_line       := 0
	qf_clicked_anchor     := im.Vec2{}
	struct_clicked_line   := 0
	struct_clicked_anchor := im.Vec2{}
	struct_align_req_line := 0
	codelens_clicked      := false
	codelens_anchor       := im.Vec2{}
	gutter_tooltip_shown  := false
	for vis_r in first_vis_r ..= last_vis_r {
		ln := cc.fold_map_visual_to_logical(&ide.canvas.folds, vis_r)
		rg := compute_code_drum_row(vis_r, drum_vr, line_h, drum_en, drum_boost, drum_range)
		ly := origin.y + pad_y + rg.y_offset
		rh := rg.row_h
		if ln == caret_ln && (surface_focused || drum_en) {
			im.DrawList_AddRectFilled(dl, {code_x, ly}, {code_x + max_line_px, ly + rh}, im.GetColorU32ImVec4(st.active_line_tint))
			if drum_en {
				// Subtle gold/accent rim on the focal drum line (uniform full width!)
				im.DrawList_AddLine(dl, {code_x, ly}, {code_x + max_line_px, ly}, im.GetColorU32ImVec4(thm.with_alpha(p.accent, 0.35)), 1.0)
				im.DrawList_AddLine(dl, {code_x, ly + rh}, {code_x + max_line_px, ly + rh}, im.GetColorU32ImVec4(thm.with_alpha(p.accent, 0.35)), 1.0)
			}
		}
		if ln == ide.flash_line && flash_alpha > 0.001 {
			im.DrawList_AddRectFilled(dl, {code_x, ly}, {code_x + max_line_px, ly + rh}, im.GetColorU32ImVec4(thm.with_alpha(p.accent, flash_alpha)))
		}
		if d, has_d := diag_by_line[ln]; has_d {
			row_tint := d.is_warning ? st.diag_warn_row : st.diag_err_row
			if d.is_stale do row_tint = thm.with_alpha(row_tint, row_tint.w * 0.45)
			im.DrawList_AddRectFilled(dl, {code_x, ly}, {code_x + max_line_px, ly + rh}, im.GetColorU32ImVec4(row_tint))
		}
	}

	// 2. Matching Bracket Highlight (`{}` / `()` / `[]`) — O(1) cached & fold-aware!
	if surface_focused {
		_is_br :: #force_inline proc(b: byte) -> bool {
			return b == '{' || b == '}' || b == '(' || b == ')' || b == '[' || b == ']'
		}
		adj_br := (cpos_clamped < len(src_before) && _is_br(src_before[cpos_clamped])) ||
		          (cpos_clamped > 0 && cpos_clamped <= len(src_before) && _is_br(src_before[cpos_clamped - 1]))
		b1, b2 := -1, -1
		bok := false
		if adj_br {
			if ide.bracket_cache_valid && ide.bracket_cache_hash == ide.cache_hash && ide.bracket_cache_len == len(src_before) && ide.bracket_cache_cpos == cpos_clamped {
				b1, b2, bok = ide.bracket_cache_b1, ide.bracket_cache_b2, ide.bracket_cache_ok
			} else {
				b1, b2, bok = find_matching_bracket_tokenized(src_before, cpos_clamped)
				ide.bracket_cache_valid = true
				ide.bracket_cache_hash  = ide.cache_hash
				ide.bracket_cache_len   = len(src_before)
				ide.bracket_cache_cpos  = cpos_clamped
				ide.bracket_cache_b1    = b1
				ide.bracket_cache_b2    = b2
				ide.bracket_cache_ok    = bok
			}
		}
		if bok {
			for b_off in ([2]int{b1, b2}) {
				bln, _ := cc.pt_offset_to_line_col(&ide.canvas.pt, b_off)
				li := clamp(bln - 1, 0, max(len(line_starts) - 1, 0))
				if len(line_starts) > 0 && !cc.fold_map_is_line_hidden(&ide.canvas.folds, bln) {
					ble := li + 1 < len(line_starts) ? (line_starts[li + 1] - 1) : len(src_before)
					bline := ble > line_starts[li] ? src_before[line_starts[li]:ble] : ""
					bvr  := cc.fold_map_logical_to_visual(&ide.canvas.folds, bln)
					brg  := compute_code_drum_row(bvr, drum_vr, line_h, drum_en, drum_boost, drum_range)
					bch_buf := [2]u8{b_off < len(src_before) ? src_before[b_off] : '(', 0}
					bch_cs  := cstring(raw_data(bch_buf[:]))
					x_px: f32
					char_w: f32
					if drum_en {
						bf_px := max(widgets.focus_list_quantize_font_size(scaled_font_px, brg.font_scale), 9.0)
						im.PushFontFloat(widgets.mono_font, bf_px)
						bsp := max(im.CalcTextSize(" ").x, 4.0)
						char_w = max(im.CalcTextSize(bch_cs).x, 4.0)
						x_px = cc.measure_line_prefix_px(bline, b_off - line_starts[li], ide.canvas.tab_width, bsp)
						im.PopFont()
					} else {
						char_w = max(im.CalcTextSize(bch_cs).x, 5.0)
						x_px = cc.measure_line_prefix_px(bline, b_off - line_starts[li], ide.canvas.tab_width, sp_w_base)
					}
					by := origin.y + pad_y + brg.y_offset
					bx := code_x + pad_x + x_px
					// Calm bottom-underline bracket pairing (no glowing vertical box walls colliding with the caret!)
					im.DrawList_AddRectFilled(dl, {bx, by + 1.0}, {bx + char_w, by + brg.row_h - 1.0}, im.GetColorU32ImVec4({0.78, 0.84, 0.94, 0.09}), 2.0)
					im.DrawList_AddLine(dl, {bx, by + brg.row_h - 1.5}, {bx + char_w, by + brg.row_h - 1.5}, im.GetColorU32ImVec4(thm.with_alpha(p.accent, 0.72)), 1.8)
				}
			}
		}
	}

	// 3. Native L3 Piece-Table Code Canvas (`haati/editor/code_canvas`) — zero `InputTextMultiline`!
	if surface_hovered && im.IsMouseClicked(.Left) && !ide.ac_popup_interacting && ide.cmd_jump_line == 0 && !ide.cmd_restore_active {
		ide.cmd_jump_offset = -1
	}

	prev_cursor := ide.cursor_pos
	canvas_edited, input_active, canvas_undo_redo := _run_ide_canvas_input_surface(
		ide,
		buf,
		is_scoped_body ? SCOPED_MIN_BUF_CAP : STUDIO_MIN_BUF_CAP,
		{code_x, origin.y},
		{max_line_px, total_h},
		line_h,
		pad_x,
		pad_y,
		read_only,
		scaled_font_px,
		drum_en,
		drum_vr,
		drum_boost,
		drum_range,
		first_vis_r,
		last_vis_r,
		tab_id,
		outer_pos,
		{outer_pos.x + gutter_w, outer_pos.y + outer_size.y},
	)
	if canvas_edited {
		edited = true
	}
	if input_active {
		ide.input_active_frame = gfx.frame_index + 1
	}

	// Re-apply pending jump scroll cleanly after canvas input
	if ide.force_scroll_frames > 0 {
		im.SetScrollY(ide.forced_scroll_y)
		ide.force_scroll_frames -= 1
	}

	just_restored := ide.cmd_restore_applied
	if ide.cmd_restore_active {
		if !ide.cmd_restore_applied {
			_copy_to_c_buf_grow(buf, ide.cmd_restore_text, is_scoped_body ? SCOPED_MIN_BUF_CAP : STUDIO_MIN_BUF_CAP)
			ide.cursor_pos = _clamp_utf8_boundary(ide.cmd_restore_text, ide.cmd_restore_cursor)
			ide.sel_start  = ide.cursor_pos
			ide.sel_end    = ide.cursor_pos
			just_restored  = true
		}
		ide.cmd_jump_offset = -1
		_clear_ide_pending_restore(ide)
	}
	ide.cmd_restore_applied = false

	if edited {
		ide.doc_edit_rev += 1
		_ = just_restored
		_ = canvas_undo_redo
		_ = discrete_replace
		if !ide.ac_just_accepted {
			ide.ac_dismissed_pos = -1 // Re-enable autocomplete on fresh manual edits
			ide.ac_force_open    = false
		}
		ide.ac_just_accepted = false
	} else {
		ide.ac_just_accepted = false
		if ide.cursor_pos != prev_cursor {
			ide.ac_force_open = false
		}
		if ide.cursor_pos != prev_cursor && !ide.ac_open && !ide.ac_force_open {
			// Only suppress spontaneous popup on pure caret navigation when NOT right after `(`, `,`, `.`, or `` ` ``
			buf_s := cc.canvas_text(&ide.canvas)
			c_prev := ide.cursor_pos > 0 && ide.cursor_pos <= len(buf_s) ? buf_s[ide.cursor_pos - 1] : byte(0)
			if c_prev == '(' || c_prev == ',' || c_prev == '.' || c_prev == '`' {
				ide.ac_dismissed_pos = -1
			} else {
				ide.ac_dismissed_pos = ide.cursor_pos
			}
		}
	}

	// 4. Paint cached `core:odin/tokenizer` Syntax Spans, Find Highlights, Occurrences, Inlay Hints & Error Lens
	src_now := cc.canvas_text(&ide.canvas)
	_ensure_ide_surface_cache(ide, src_now)
	ls_now := ide.cached_line_starts[:]
	spans  := ide.cached_spans[:]

	// Cached EOL Inlay Hints, Symbol Occurrences, Folds, Dataflow Inspections & CodeLens Badges (offloaded to IronLane)
	if ide.surface_id_seq == 0 {
		_studio.next_tab_uid += 1
		ide.surface_id_seq = _studio.next_tab_uid
	}
	_poll_and_apply_intel_async(ide)
	if ide.intel_cache_hash != ide.cache_hash {
		_request_doc_intel_if_needed(ide.surface_id_seq, ide.cache_hash, ide.cursor_pos, src_now, is_scoped_body ? "" : active_file)
	} else if ide.intel_occ_hash != ide.cache_hash || ide.intel_occ_cpos != ide.cursor_pos {
		_request_occ_intel_if_needed(ide.surface_id_seq, ide.cache_hash, ide.cursor_pos, src_now)
	}

	mpos_chip        = io.MousePos
	allow_chip_hover = surface_hovered && !ide.ac_open
	find_q           := ide.find_open ? _c_buf_string(ide.find_buf[:]) : ""
	find_lines       := make([dynamic]int, 0, 8, context.temp_allocator)
	insp_lines       := make([dynamic]int, 0, len(ide.inspections), context.temp_allocator)
	unreach_lines    := make(map[int]bool, 8, context.temp_allocator)
	for insp in ide.inspections {
		append(&insp_lines, insp.line)
		if insp.kind == .Unreachable_Code do unreach_lines[insp.line] = true
	}
	// Dim compiler-verified untaken `when` branches (`-export-semantics:cbor`) using O(log N) binary search over `ls_now`!
	if !is_scoped_body && active_file != "" && len(src_now) > 0 && len(ls_now) > 0 {
		_line_for_off :: proc(ls: []int, off: int) -> int {
			lo := 0
			hi := len(ls) - 1
			for lo < hi {
				mid := (lo + hi + 1) / 2
				if ls[mid] <= off { lo = mid } else { hi = mid - 1 }
			}
			return lo + 1
		}
		if inactive_spans := intel.semantics_inactive_ranges(get_compiler_semantics_store(), active_file, context.temp_allocator); len(inactive_spans) > 0 {
			for sp in inactive_spans {
				if sp.end <= sp.start do continue
				l0 := _line_for_off(ls_now, clamp(sp.start, 0, len(src_now)))
				l1 := _line_for_off(ls_now, clamp(sp.end - 1, 0, len(src_now)))
				for dl_n := l0; dl_n <= l1; dl_n += 1 {
					unreach_lines[dl_n] = true
				}
			}
		}
	}

	_sync_ide_folds_to_canvas(ide)
	vis_count   = cc.fold_map_visual_count(&ide.canvas.folds)
	first_vis_r = clamp(hit_test_code_drum_vis_row(win_pos.y - origin.y - pad_y, vis_count, drum_vr, line_h, drum_en, drum_boost, drum_range) - 2, 0, max(vis_count - 1, 0))
	last_vis_r  = clamp(hit_test_code_drum_vis_row(win_pos.y + win_h - origin.y - pad_y, vis_count, drum_vr, line_h, drum_en, drum_boost, drum_range) + 2, first_vis_r, max(vis_count - 1, 0))
	fold_toggle_req_ln := 0
	fold_toggle_pin    := true

	// Build O(1) lookup from 1-based header line -> struct/bit_field layout report index
	struct_by_line := make(map[int]int, max(len(ide.struct_layouts), 1), context.temp_allocator)
	for sr, sri in ide.struct_layouts {
		struct_by_line[sr.line] = sri
	}

	// Precompute JetBrains-style inline ghost completion for the active caret line BEFORE the line loop
	// so it renders inside the focal row's Drum Focus font scope and pushes Error Lens / EOL pills right (zero overlap!).
	caret_ghost_str := ""
	if input_active && !read_only && ide.ac_open && ide.ac_cache_valid &&
	   ide.ac_cache_hash == ide.cache_hash && ide.ac_cache_cpos == ide.cursor_pos &&
	   len(ide.ac_cache_items) > 0 && ide.caret_line >= 1 && ide.caret_line <= len(ls_now) {
		ghost_idx := ide.ac_selected_idx
		if ghost_idx < 0 {
			ghost_idx = len(ide.ac_cache_items) - 1
		} else if ghost_idx >= len(ide.ac_cache_items) {
			ghost_idx = 0
		}
		sel_ins_g := ide.ac_cache_items[ghost_idx].insert_text
		if sel_ins_g != "" {
			ln_end_off := ide.caret_line < len(ls_now) ? (ls_now[ide.caret_line] - 1) : len(src_now)
			if ln_end_off > 0 && ln_end_off <= len(src_now) && src_now[ln_end_off - 1] == '\r' {
				ln_end_off -= 1
			}
			c_clamped := _clamp_utf8_boundary(src_now, ide.cursor_pos)
			tail_after := c_clamped < ln_end_off ? strings.trim_left_space(src_now[c_clamped:ln_end_off]) : ""
			allow_ghost := tail_after == ""
			if allow_ghost {
				// Strip snippet tabstop markers (`${1:u8}` -> `u8`, `$0` -> ``) for clean inline ghost preview
				clean_sb := strings.builder_make(0, len(sel_ins_g), context.temp_allocator)
				si := 0
				for si < len(sel_ins_g) {
					if sel_ins_g[si] == '$' && si + 1 < len(sel_ins_g) {
						if sel_ins_g[si + 1] == '{' {
							close_b := strings.index_byte(sel_ins_g[si + 2:], '}')
							if close_b >= 0 {
								inner := sel_ins_g[si + 2 : si + 2 + close_b]
								if col_i := strings.index_byte(inner, ':'); col_i >= 0 {
									strings.write_string(&clean_sb, inner[col_i + 1:])
								}
								si += 3 + close_b
								continue
							}
						} else if sel_ins_g[si + 1] >= '0' && sel_ins_g[si + 1] <= '9' {
							si += 2
							for si < len(sel_ins_g) && sel_ins_g[si] >= '0' && sel_ins_g[si] <= '9' do si += 1
							continue
						}
					}
					strings.write_byte(&clean_sb, sel_ins_g[si])
					si += 1
				}
				disp_ins := strings.to_string(clean_sb)
				if nl_i := strings.index_byte(disp_ins, '\n'); nl_i >= 0 {
					first_ln := strings.trim_right_space(disp_ins[:nl_i])
					disp_ins = strings.has_suffix(first_ln, "{") ? fmt.tprintf("%s ... }", first_ln) : fmt.tprintf("%s ...", first_ln)
				}
				r_clamped := _clamp_utf8_boundary(src_now, clamp(ide.ac_cache_rep_start, 0, c_clamped))
				typed_pref := src_now[r_clamped:c_clamped]
				if len(typed_pref) == 0 {
					caret_ghost_str = disp_ins
				} else if len(disp_ins) > len(typed_pref) && (disp_ins[len(typed_pref)] & 0xC0) != 0x80 && strings.equal_fold(disp_ins[:len(typed_pref)], typed_pref) {
					caret_ghost_str = disp_ins[len(typed_pref):]
				} else if !strings.equal_fold(disp_ins, typed_pref) {
					caret_ghost_str = fmt.tprintf(" -> %s", disp_ins)
				}
			}
		}
	}

	if len(ls_now) > 0 do for vis_r in first_vis_r ..= last_vis_r {
		ln := cc.fold_map_visual_to_logical(&ide.canvas.folds, vis_r)
		if ln < 1 || ln > len(ls_now) do continue
		ln_i := ln - 1
		ls := ls_now[ln_i]
		le := ln_i + 1 < len(ls_now) ? (ls_now[ln_i + 1] - 1) : len(src_now)
		if le > ls && src_now[le - 1] == '\r' do le -= 1
		line_str := le > ls ? src_now[ls:le] : ""
		rg := compute_code_drum_row(vis_r, drum_vr, line_h, drum_en, drum_boost, drum_range)
		ly := origin.y + pad_y + rg.y_offset
		rh := rg.row_h
		row_alpha := drum_en ? rg.alpha : f32(1.0)
		if drum_en {
			rf_px := max(widgets.focus_list_quantize_font_size(scaled_font_px, rg.font_scale), 9.0)
			im.PushFontFloat(widgets.mono_font, rf_px)
		}
		row_txt_h := im.GetTextLineHeight()
		text_y := ly + max((rh - row_txt_h) * 0.5, 0.0)
		base_x := code_x + pad_x
		span_idx := len(ide.cached_line_span_head) > ln_i ? ide.cached_line_span_head[ln_i] : 0
		sp_w := max(im.CalcTextSize(" ").x, 4.0)

		if len(find_q) > 0 && len(find_q) <= len(line_str) {
			f_off := 0
			for f_off <= len(line_str) - len(find_q) {
				if _matches_at(line_str, find_q, f_off, ide.find_case_sensitive) {
					append(&find_lines, ln)
					s0 := _clamp_utf8_boundary(line_str, f_off)
					s1 := _clamp_utf8_boundary(line_str, f_off + len(find_q))
					fx0 := cc.measure_line_prefix_px(line_str, s0, ide.canvas.tab_width, sp_w)
					fx1 := s1 > s0 ? cc.measure_line_prefix_px(line_str, s1, ide.canvas.tab_width, sp_w) : (fx0 + 12.0)
					is_cur_hit := (ls + f_off) == ide.find_current_offset
					hl_col := is_cur_hit ? thm.with_alpha(p.accent, 0.42) : thm.with_alpha(p.status_warning, 0.24)
					im.DrawList_AddRectFilled(dl, {base_x + fx0, ly}, {base_x + fx1, ly + rh}, im.GetColorU32ImVec4(hl_col), 2.0)
					if is_cur_hit {
						im.DrawList_AddRect(dl, {base_x + fx0, ly}, {base_x + fx1, ly + rh}, im.GetColorU32ImVec4(p.accent), 2.0, 1.0)
					}
					f_off += len(find_q)
				} else {
					f_off += 1
				}
			}
		}

		// Symbol Occurrence Highlighting (Soft blue reads / Amber writes)
		for occ in ide.intel_occs {
			if occ.line != ln do continue
			s0 := _clamp_utf8_boundary(line_str, occ.col_start)
			s1 := _clamp_utf8_boundary(line_str, occ.col_end)
			if s1 <= s0 do continue
			ox0 := cc.measure_line_prefix_px(line_str, s0, ide.canvas.tab_width, sp_w)
			ox1 := cc.measure_line_prefix_px(line_str, s1, ide.canvas.tab_width, sp_w)
			ocol := occ.is_write ? thm.with_alpha(p.status_warning, 0.20) : thm.with_alpha(p.status_info, 0.16)
			im.DrawList_AddRectFilled(dl, {base_x + ox0, ly}, {base_x + ox1, ly + rh}, im.GetColorU32ImVec4(ocol), 2.0)
		}

		is_unused_imp := !is_scoped_body && _is_unused_import_line(ide, ln)
		_, is_unreach := unreach_lines[ln]
		cur_x: f32 = 0.0
		vis_col := 0
		if len(line_str) > 0 {
			col_cursor := 0
			for span_idx < len(spans) && spans[span_idx].line < ln {
				span_idx += 1
			}
			for span_idx < len(spans) && spans[span_idx].line == ln {
				sp := spans[span_idx]
				span_idx += 1
				cs := _clamp_utf8_boundary(line_str, clamp(sp.col_start, col_cursor, len(line_str)))
				ce := _clamp_utf8_boundary(line_str, clamp(sp.col_end, cs, len(line_str)))
				if cs > col_cursor {
					plain_col := is_unused_imp ? p.text_muted : p.text_primary
					if is_unreach do plain_col = thm.with_alpha(plain_col, 0.48)
					if row_alpha < 0.99 do plain_col = thm.with_alpha(plain_col, plain_col.w * row_alpha)
					cc.draw_tab_expanded_text(dl, line_str[col_cursor:cs], base_x, text_y, &cur_x, &vis_col, ide.canvas.tab_width, sp_w, im.GetColorU32ImVec4(plain_col))
				}
				if ce > cs {
					col := is_unused_imp ? p.text_muted : role_color(sp.role, &p)
					if is_unreach do col = thm.with_alpha(col, 0.48)
					if row_alpha < 0.99 do col = thm.with_alpha(col, col.w * row_alpha)
					cc.draw_tab_expanded_text(dl, line_str[cs:ce], base_x, text_y, &cur_x, &vis_col, ide.canvas.tab_width, sp_w, im.GetColorU32ImVec4(col))
				}
				col_cursor = ce
			}
			if col_cursor < len(line_str) {
				tail_col := is_unused_imp ? p.text_muted : p.text_primary
				if is_unreach do tail_col = thm.with_alpha(tail_col, 0.48)
				if row_alpha < 0.99 do tail_col = thm.with_alpha(tail_col, tail_col.w * row_alpha)
				cc.draw_tab_expanded_text(dl, line_str[col_cursor:], base_x, text_y, &cur_x, &vis_col, ide.canvas.tab_width, sp_w, im.GetColorU32ImVec4(tail_col))
			}
		}

		// Primary & Secondary Carets drawn AFTER syntax text with crisp dark contrast halo + bright ivory core!
		caret_now := im.GetTime()
		caret_w   := clamp(row_txt_h * 0.10, 2.2, 3.6)
		caret_top := text_y - 1.0
		caret_bot := min(text_y + row_txt_h + 1.0, ly + rh)
		if ide.canvas.focused && len(ide.canvas.cursors) > 0 {
			prim_c := cc.canvas_primary_cursor(&ide.canvas)
			if prim_c.pos >= ls && prim_c.pos <= le {
				dt_blk := caret_now - ide.canvas.blink_reset_time
				blink_on := (dt_blk < 0.55) || (int(dt_blk * 2.0) % 2 == 0)
				if blink_on {
					pc_col := _clamp_utf8_boundary(line_str, prim_c.pos - ls)
					pcx := base_x + cc.measure_line_prefix_px(line_str, pc_col, ide.canvas.tab_width, sp_w)
					im.DrawList_AddRectFilled(dl, {pcx - 1.0, caret_top - 0.5}, {pcx + caret_w + 1.0, caret_bot + 0.5}, im.GetColorU32ImVec4({0.02, 0.03, 0.05, 0.82}), 1.0)
					im.DrawList_AddRectFilled(dl, {pcx, caret_top}, {pcx + caret_w, caret_bot}, im.GetColorU32ImVec4({0.97, 0.98, 1.0, 1.0}), 0.8)
				}
			}
		}

		// Secondary multi-cursor selection boxes & carets read directly from `ide.canvas.cursors` (tab-accurate!)
		prim_c_idx := len(ide.canvas.cursors) > 0 ? clamp(ide.canvas.primary_idx, 0, len(ide.canvas.cursors) - 1) : 0
		for ex, ci in ide.canvas.cursors {
			if ci == prim_c_idx do continue
			ex_lo, ex_hi := cc.cursor_sel_range(ex)
			if ex_hi > ex_lo && ex_lo < le && ex_hi > ls {
				sl := _clamp_utf8_boundary(line_str, max(ex_lo - ls, 0))
				sr := _clamp_utf8_boundary(line_str, min(ex_hi - ls, len(line_str)))
				if sr > sl {
					sx0 := cc.measure_line_prefix_px(line_str, sl, ide.canvas.tab_width, sp_w)
					sx1 := cc.measure_line_prefix_px(line_str, sr, ide.canvas.tab_width, sp_w)
					im.DrawList_AddRectFilled(dl, {base_x + sx0, ly}, {base_x + sx1, ly + rh}, im.GetColorU32ImVec4(thm.with_alpha(p.accent, 0.28)))
				}
			}
			if ex.pos >= ls && ex.pos <= le {
				cc_col := _clamp_utf8_boundary(line_str, ex.pos - ls)
				cx := base_x + cc.measure_line_prefix_px(line_str, cc_col, ide.canvas.tab_width, sp_w)
				dt_blk := caret_now - ide.canvas.blink_reset_time
				blink_on := (dt_blk < 0.55) || (int(dt_blk * 2.0) % 2 == 0)
				if blink_on {
					im.DrawList_AddRectFilled(dl, {cx - 0.8, caret_top - 0.5}, {cx + caret_w + 0.8, caret_bot + 0.5}, im.GetColorU32ImVec4({0.02, 0.03, 0.05, 0.78}), 1.0)
					im.DrawList_AddRectFilled(dl, {cx, caret_top}, {cx + caret_w, caret_bot}, im.GetColorU32ImVec4({0.95, 0.82, 0.42, 1.0}), 0.8)
				}
			}
		}

		// Dataflow Inspections squiggles
		for insp in ide.inspections {
			if insp.line != ln do continue
			c0 := _clamp_utf8_boundary(line_str, clamp(insp.col_start - 1, 0, len(line_str)))
			c1 := c0 < len(line_str) ? _clamp_utf8_boundary(line_str, clamp(insp.col_end - 1, c0 + 1, len(line_str))) : c0
			x0 := cc.measure_line_prefix_px(line_str, c0, ide.canvas.tab_width, sp_w)
			x1 := c1 > c0 ? cc.measure_line_prefix_px(line_str, c1, ide.canvas.tab_width, sp_w) : (x0 + max(char_adv_est, 10.0))
			_draw_wavy_squiggle(dl, base_x + x0, base_x + max(x1, x0 + 8.0), ly + rh - 1.5, im.GetColorU32ImVec4(thm.with_alpha(st.diag_warn_fg, 0.88)), _studio_zoom_val())
		}

		line_diags, has_line_diags := diags_on_line[ln]
		if has_line_diags {
			zoom := _studio_zoom_val()
			for ld in line_diags {
				c0 := _clamp_utf8_boundary(line_str, clamp(ld.column - 1, 0, len(line_str)))
				end_c := ld.end_column > ld.column ? ld.end_column - 1 : c0 + 1
				c1 := _clamp_utf8_boundary(line_str, clamp(end_c, c0, len(line_str)))
				x0 := cc.measure_line_prefix_px(line_str, c0, ide.canvas.tab_width, sp_w)
				x1 := c1 > c0 ? cc.measure_line_prefix_px(line_str, c1, ide.canvas.tab_width, sp_w) : (x0 + max(char_adv_est, 8.0))
				base_fg := ld.is_warning ? st.diag_warn_fg : st.diag_err_fg
				u_col := thm.with_alpha(base_fg, ld.is_stale ? 0.42 : 0.96)
				_draw_wavy_squiggle(dl, base_x + x0, base_x + max(x1, x0 + max(char_adv_est * 0.8, 6.0)), ly + rh - 1.5, im.GetColorU32ImVec4(u_col), zoom)
			}
		}

		// Rider call-site conflict highlight (`ide.conflict_line / conflict_col_start..end`)
		if ide.conflict_line == ln && len(line_str) > 0 {
			c0 := _clamp_utf8_boundary(line_str, clamp(ide.conflict_col_start - 1, 0, len(line_str)))
			end_c := ide.conflict_col_end > ide.conflict_col_start ? ide.conflict_col_end - 1 : c0 + 1
			c1 := _clamp_utf8_boundary(line_str, clamp(end_c, c0, len(line_str)))
			x0 := cc.measure_line_prefix_px(line_str, c0, ide.canvas.tab_width, sp_w)
			x1 := c1 > c0 ? cc.measure_line_prefix_px(line_str, c1, ide.canvas.tab_width, sp_w) : (x0 + max(char_adv_est, 12.0))
			red_col := thm.with_alpha(st.diag_err_fg, 0.98)
			im.DrawList_AddRectFilled(dl, {base_x + x0, ly}, {base_x + max(x1, x0 + 12.0), ly + rh}, im.GetColorU32ImVec4(thm.with_alpha(st.diag_err_fg, 0.14)), 2.0)
			_draw_wavy_squiggle(dl, base_x + x0, base_x + max(x1, x0 + 12.0), ly + rh - 1.5, im.GetColorU32ImVec4(red_col), _studio_zoom_val())
		}

		d, has_d := diag_by_line[ln]
		eol_extra_px := f32(12.0) * _studio_zoom_val()
		line_end_x := cur_x
		// Render inline ghost completion + subtle `[Tab]` keycap inside the focal row font scope
		// and advance `line_end_x` so Error Lens / Struct Layout pills NEVER overlap ghost text!
		if ln == ide.caret_line && caret_ghost_str != "" {
			g_col := _clamp_utf8_boundary(line_str, clamp(ide.cursor_pos - ls, 0, len(line_str)))
			g_rel_x := cc.measure_line_prefix_px(line_str, g_col, ide.canvas.tab_width, sp_w)
			g_txt := fmt.ctprintf("%s", caret_ghost_str)
			g_w   := im.CalcTextSize(g_txt).x
			ghost_col := thm.with_alpha(p.text_muted, 0.62 * row_alpha)
			im.DrawList_AddText(dl, {base_x + g_rel_x, text_y}, im.GetColorU32ImVec4(ghost_col), g_txt)

			// Crisp `[Tab]` hint badge showing the exact accept key right beside the ghost preview
			tab_lbl := cstring("Tab")
			tab_px  := max(row_txt_h * 0.68, 9.0)
			tab_font := widgets.base_font != nil ? widgets.base_font : im.GetFont()
			im.PushFontFloat(tab_font, tab_px)
			tab_sz := im.CalcTextSize(tab_lbl)
			tab_x  := base_x + g_rel_x + g_w + 6.0 * _studio_zoom_val()
			tab_pad_x := max(4.0 * _studio_zoom_val(), 3.0)
			tab_h  := min(tab_sz.y + 3.0, max(rh - 3.0, tab_sz.y))
			tab_y0 := ly + max((rh - tab_h) * 0.5, 1.0)
			tab_bg := thm.with_alpha(p.accent, 0.14 * row_alpha)
			tab_bd := thm.with_alpha(p.accent, 0.42 * row_alpha)
			tab_fg := thm.with_alpha(p.accent, 0.85 * row_alpha)
			im.DrawList_AddRectFilled(dl, {tab_x, tab_y0}, {tab_x + tab_sz.x + tab_pad_x * 2.0, tab_y0 + tab_h}, im.GetColorU32ImVec4(tab_bg), 3.0)
			im.DrawList_AddRect(dl, {tab_x, tab_y0}, {tab_x + tab_sz.x + tab_pad_x * 2.0, tab_y0 + tab_h}, im.GetColorU32ImVec4(tab_bd), 3.0, 1.0)
			im.DrawList_AddText(dl, {tab_x + tab_pad_x, tab_y0 + max((tab_h - tab_sz.y) * 0.5, 0.0)}, im.GetColorU32ImVec4(tab_fg), tab_lbl)
			im.PopFont()

			ghost_end_rel_x := (tab_x - base_x) + tab_sz.x + tab_pad_x * 2.0 + 4.0 * _studio_zoom_val()
			if ghost_end_rel_x > line_end_x {
				line_end_x = ghost_end_rel_x
			}
		}
		if c_fi, has_cf := ide.canvas.folds.fold_by_start[ln]; has_cf && c_fi >= 0 && c_fi < len(ide.canvas.folds.regions) && ide.canvas.folds.regions[c_fi].collapsed {
			fr_c := ide.canvas.folds.regions[c_fi]
			hidden_cnt := max(fr_c.end_line - fr_c.start_line, 1)
			pill_txt := fr_c.placeholder != "" \
				? fmt.ctprintf("{{ %s }}", fr_c.placeholder) \
				: fmt.ctprintf("{{ ... %d lines }}", hidden_cnt)
			pill_x := base_x + line_end_x + eol_extra_px
			pill_sz := im.CalcTextSize(pill_txt)
			pill_hov := allow_chip_hover && mpos_chip.x >= pill_x - 4.0 && mpos_chip.x <= pill_x + pill_sz.x + 4.0 && mpos_chip.y >= ly && mpos_chip.y <= ly + rh
			pill_bg := pill_hov ? thm.with_alpha(p.accent, 0.36) : thm.with_alpha(p.accent, 0.22)
			im.DrawList_AddRectFilled(dl, {pill_x - 4.0, ly + 1.0}, {pill_x + pill_sz.x + 4.0, ly + rh - 1.0}, im.GetColorU32ImVec4(pill_bg), 3.0)
			im.DrawList_AddText(dl, {pill_x, text_y}, im.GetColorU32ImVec4(p.accent), pill_txt)
			if pill_hov {
				gutter_tooltip_shown = true
				im.SetMouseCursor(.Hand)
				if ide.canvas.folds.smart_auto_collapse {
					widgets.tooltip(fmt.ctprintf("Click to peek %d collapsed line(s) (auto-collapses on leave — click gutter arrow to pin open)", hidden_cnt))
				} else {
					widgets.tooltip(fmt.ctprintf("Click to expand %d collapsed line(s)", hidden_cnt))
				}
				if im.IsMouseClicked(.Left) {
					fold_toggle_req_ln = ln
					fold_toggle_pin    = false
				}
			}
			eol_extra_px += pill_sz.x + 14.0 * _studio_zoom_val()
		}

		// Non-intrusive Struct / Bit-Field Size, Alignment & Padding EOL Pill + Hover Visual Memory Map
		// + Direct 1-Click `[Auto-Align]` action pill when reordering saves padding bytes!
		if sri, has_sr := struct_by_line[ln]; has_sr && sri >= 0 && sri < len(ide.struct_layouts) {
			sr := ide.struct_layouts[sri]
			pill_str := intel.format_struct_layout_pill(sr, context.temp_allocator)
			sr_txt := fmt.ctprintf("%s", pill_str)
			sr_x   := base_x + line_end_x + eol_extra_px
			sr_sz  := im.CalcTextSize(sr_txt)
			sr_hov := allow_chip_hover && mpos_chip.x >= sr_x - 5.0 && mpos_chip.x <= sr_x + sr_sz.x + 5.0 && mpos_chip.y >= ly && mpos_chip.y <= ly + rh
			can_pack := !sr.is_bit_field && !sr.is_packed && !sr.is_raw_union && !sr.has_unknown_movable_fields && sr.optimal_reordered_size > 0 && sr.optimal_reordered_size < sr.total_size
			sr_fg := can_pack ? (sr_hov ? p.status_warning : thm.with_alpha(p.status_warning, 0.86)) : (sr_hov ? p.accent : thm.with_alpha(p.text_muted, 0.72))
			sr_bg := can_pack ? thm.with_alpha(p.status_warning, sr_hov ? 0.24 : 0.11) : thm.with_alpha(p.text_muted, sr_hov ? 0.20 : 0.10)
			im.DrawList_AddRectFilled(dl, {sr_x - 5.0, ly + 1.0}, {sr_x + sr_sz.x + 5.0, ly + rh - 1.0}, im.GetColorU32ImVec4(sr_bg), 3.0)
			im.DrawList_AddText(dl, {sr_x, text_y}, im.GetColorU32ImVec4(sr_fg), sr_txt)
			if sr_hov {
				gutter_tooltip_shown = true
				im.SetMouseCursor(.Hand)
				if ide.struct_popup_line != ln {
					_draw_struct_layout_hover_tooltip(sr)
				}
				if im.IsMouseClicked(.Left) {
					struct_clicked_line   = ln
					struct_clicked_anchor = {sr_x, ly + rh + 2.0}
				}
			}
			eol_extra_px += sr_sz.x + 14.0 * _studio_zoom_val()

			if can_pack && !read_only {
				aa_txt := cstring("Auto-Align")
				aa_x   := base_x + line_end_x + eol_extra_px
				aa_sz  := im.CalcTextSize(aa_txt)
				aa_pad := f32(5.0)
				aa_hov := allow_chip_hover && mpos_chip.x >= aa_x - aa_pad && mpos_chip.x <= aa_x + aa_sz.x + aa_pad && mpos_chip.y >= ly && mpos_chip.y <= ly + rh
				aa_bg  := thm.with_alpha(p.status_warning, aa_hov ? 0.34 : 0.18)
				aa_bd  := thm.with_alpha(p.status_warning, aa_hov ? 0.90 : 0.52)
				im.DrawList_AddRectFilled(dl, {aa_x - aa_pad, ly + 1.0}, {aa_x + aa_sz.x + aa_pad, ly + rh - 1.0}, im.GetColorU32ImVec4(aa_bg), 3.0)
				im.DrawList_AddRect(dl, {aa_x - aa_pad, ly + 1.0}, {aa_x + aa_sz.x + aa_pad, ly + rh - 1.0}, im.GetColorU32ImVec4(aa_bd), 3.0, 1.0)
				im.DrawList_AddText(dl, {aa_x, text_y}, im.GetColorU32ImVec4(p.status_warning), aa_txt)
				if aa_hov {
					gutter_tooltip_shown = true
					im.SetMouseCursor(.Hand)
					widgets.tooltip(fmt.ctprintf("1-click Auto-Align '%s' fields by descending alignment & size (saves %d bytes, pins leading 'using')",
						sr.name, i32(sr.total_size - sr.optimal_reordered_size)))
					if im.IsMouseClicked(.Left) {
						struct_align_req_line = ln
					}
				}
				eol_extra_px += aa_sz.x + 16.0 * _studio_zoom_val()
			}
		}

		if !ide.hide_inlay_hints && !has_d && !is_unused_imp {
			if hint_str, has_hint := ide.intel_inlay_hints[ln]; has_hint && hint_str != "" {
				hc := fmt.ctprintf("%s", hint_str)
				im.DrawList_AddText(dl, {base_x + line_end_x + eol_extra_px, text_y}, im.GetColorU32ImVec4(thm.with_alpha(p.text_muted, 0.56 * row_alpha)), hc)
				eol_extra_px += im.CalcTextSize(hc).x + 12.0 * _studio_zoom_val()
			}
		}
		if !ide.hide_codelens && !has_d && !is_unused_imp {
			if cl_b, has_cl := ide.codelens[ln]; has_cl && cl_b.badge_txt != "" {
				cl_start_x := base_x + line_end_x + eol_extra_px
				cl_x       := cl_start_x
				cl_txt_c   := fmt.ctprintf("%s", cl_b.badge_txt)
				cl_txt_w   := im.CalcTextSize(cl_txt_c).x
				icon_w     := f32(0.0)
				icon_px    := max(row_txt_h * 0.85, 11.0)
				if cl_b.icon != nil {
					icon_w = icon_px + 3.0
				}
				cl_total_w := icon_w + cl_txt_w
				cl_hov := allow_chip_hover && mpos_chip.x >= cl_start_x - 2.0 && mpos_chip.x <= cl_start_x + cl_total_w + 4.0 && mpos_chip.y >= ly && mpos_chip.y <= ly + rh
				cl_col := cl_hov ? p.accent : (cl_b.is_bp ? thm.with_alpha(p.accent, 0.85) : thm.with_alpha(p.text_muted, 0.70))
				cl_u32 := im.GetColorU32ImVec4(cl_col)
				if cl_hov {
					im.DrawList_AddRectFilled(dl, {cl_start_x - 3.0, ly + 1.0}, {cl_start_x + cl_total_w + 3.0, ly + rh - 1.0}, im.GetColorU32ImVec4(thm.with_alpha(p.accent, 0.16)), 3.0)
				}
				if cl_b.icon != nil {
					icon_font := widgets.base_font != nil ? widgets.base_font : im.GetFont()
					im.DrawList_AddTextImFontPtr(dl, icon_font, icon_px, {cl_x, ly + (rh - icon_px) * 0.5}, cl_u32, cl_b.icon)
					cl_x += icon_w
				}
				im.DrawList_AddText(dl, {cl_x, text_y}, cl_u32, cl_txt_c)
				if cl_hov && cl_b.proc_name != "" {
					gutter_tooltip_shown = true
					im.SetMouseCursor(.Hand)
					widgets.tooltip(fmt.ctprintf("Left- or Right-Click to list & jump to all callers of `%s` (Shift+F12)", cl_b.proc_name))
					if im.IsMouseClicked(.Left) || im.IsMouseClicked(.Right) {
						ide.req_refs_ident = strings.clone(cl_b.proc_name, context.temp_allocator)
						ide.req_refs_rec   = ""
						ide.req_refs_line  = ln
						codelens_clicked   = true
						codelens_anchor    = {cl_start_x, ly + rh + 4.0}
					}
				}
			}
		}
		if _studio.show_error_lens && (has_d || (is_unused_imp && len(line_str) > 0)) {
			d_msg := has_d ? d.message : "Unused import (press Alt+Enter to remove)"
			base_col := !has_d ? p.text_muted : (d.is_warning ? st.diag_warn_fg : st.diag_err_fg)
			ghost_col := thm.with_alpha(base_col, (has_d && d.is_stale) ? 0.42 : 0.80)
			icon_glyph := !has_d ? icons.ICON_MD_LIGHTBULB : (d.is_warning ? icons.ICON_MD_WARNING : icons.ICON_MD_ERROR)
			icon_font  := widgets.base_font != nil ? widgets.base_font : im.GetFont()
			icon_px    := max(row_txt_h * 0.85, 11.0)

			lens_pref := widgets.utf8_safe_prefix(d_msg, 88)
			lens_msg  := len(lens_pref) < len(d_msg) ? fmt.tprintf("%s...", lens_pref) : d_msg
			pre_txt   := cstring("// ")
			msg_txt   := fmt.ctprintf(" %s", lens_msg)
			ghost_x   := base_x + line_end_x + max(eol_extra_px, 16.0 * _studio_zoom_val())
			pre_w     := im.CalcTextSize(pre_txt).x
			msg_w     := im.CalcTextSize(msg_txt).x
			col_u32   := im.GetColorU32ImVec4(ghost_col)
			im.DrawList_AddText(dl, {ghost_x, text_y}, col_u32, pre_txt)
			im.DrawList_AddTextImFontPtr(dl, icon_font, icon_px, {ghost_x + pre_w, ly + (rh - icon_px) * 0.5}, col_u32, fmt.ctprintf("%s", icon_glyph))
			im.DrawList_AddText(dl, {ghost_x + pre_w + icon_px + 2.0, text_y}, col_u32, msg_txt)

			ghost_sz  := im.Vec2{pre_w + icon_px + 2.0 + msg_w, rh}
			ghost_hov := allow_chip_hover && mpos_chip.x >= ghost_x && mpos_chip.x <= ghost_x + ghost_sz.x && mpos_chip.y >= ly && mpos_chip.y <= ly + rh
			if ghost_hov {
				gutter_tooltip_shown = true
				im.SetMouseCursor(.Hand)
				widgets.tooltip(fmt.ctprintf("Line %d:%d — %s\n(Click or press Alt+Enter for Quick Fixes)", ln, has_d ? max(d.column, 1) : 1, d_msg))
				if im.IsMouseClicked(.Left) {
					qf_clicked_line   = ln
					qf_clicked_anchor = {ghost_x, ly + rh + 2.0}
				}
			}
		}
		if drum_en {
			im.PopFont()
		}
	}

	// Compute screen coordinates of the live caret via `Fold_Map` + Drum Focus row geometry!
	caret_vr         := cc.fold_map_logical_to_visual(&ide.canvas.folds, clamp(ide.caret_line, 1, max(len(ls_now), 1)))
	caret_rg         := compute_code_drum_row(caret_vr, drum_vr, line_h, drum_en, drum_boost, drum_range)
	caret_top_y      := origin.y + pad_y + caret_rg.y_offset
	caret_bottom_y   := caret_top_y + caret_rg.row_h
	caret_screen_pos := im.Vec2{code_x + pad_x, caret_bottom_y + 2.0}
	if ide.caret_line >= 1 && ide.caret_line <= len(ls_now) {
		ls_c := ls_now[ide.caret_line - 1]
		le_c := ide.caret_line < len(ls_now) ? (ls_now[ide.caret_line] - 1) : len(src_now)
		c_line := le_c > ls_c ? src_now[ls_c:le_c] : ""
		c_end := clamp(ide.cursor_pos - ls_c, 0, len(c_line))
		if c_end > 0 {
			if drum_en {
				cf_px := max(widgets.focus_list_quantize_font_size(scaled_font_px, caret_rg.font_scale), 9.0)
				im.PushFontFloat(widgets.mono_font, cf_px)
				csp_w := max(im.CalcTextSize(" ").x, 4.0)
				caret_screen_pos.x += cc.measure_line_prefix_px(c_line, c_end, ide.canvas.tab_width, csp_w)
				im.PopFont()
			} else {
				caret_screen_pos.x += cc.measure_line_prefix_px(c_line, c_end, ide.canvas.tab_width, sp_w_base)
			}
		}
	}
	if req_alt_enter_qf && qf_clicked_line == 0 {
		qf_clicked_line   = clamp(ide.caret_line, 1, num_lines)
		qf_clicked_anchor = {caret_screen_pos.x, caret_bottom_y + 4.0}
	}

	// Stationary Idle-Delay Hover Symbol Type, Signature & `//` Doc-Comment Peek (`0 ms` main-thread hit-test!)
	// PLUS JetBrains `Ctrl + Left-Click` Go-To-Definition & Context-Aware Call-Argument Expected-vs-Actual Cards!
	hover_peek_str     := ""
	hover_unsafe_warn  := cstring(nil)
	hover_ident_hash   := u64(0)
	hovered_sym_ident  := ""
	hovered_sym_rec    := ""
	hover_card:          Hover_Card_Info
	has_hover_card     := false
	hover_live_val     := ""
	hover_cb_hint      := ""
	if im.IsWindowHovered(im.HoveredFlags_AllowWhenBlockedByPopup) && !gutter_tooltip_shown && !ide.ac_open && (!im.IsMouseDown(.Left) || im.IsMouseClicked(.Left)) {
		mpos := im.GetIO().MousePos
		if mpos.x >= code_x + pad_x {
			h_vr := hit_test_code_drum_vis_row(mpos.y - (origin.y + pad_y), vis_count, drum_vr, line_h, drum_en, drum_boost, drum_range)
			h_ln_i := (h_vr >= 0 && h_vr < vis_count) ? (cc.fold_map_visual_to_logical(&ide.canvas.folds, h_vr) - 1) : -1
			if h_ln_i >= 0 && h_ln_i < len(ls_now) {
				hls := ls_now[h_ln_i]
				hle := h_ln_i + 1 < len(ls_now) ? (ls_now[h_ln_i + 1] - 1) : len(src_now)
				if hle > hls && src_now[hle - 1] == '\r' do hle -= 1
				hline := hle > hls ? src_now[hls:hle] : ""
				rel_x := mpos.x - (code_x + pad_x)
				if len(hline) > 0 && rel_x >= 0 {
					hit_col: int
					if drum_en {
						hrg := compute_code_drum_row(h_vr, drum_vr, line_h, true, drum_boost, drum_range)
						hf_px := max(widgets.focus_list_quantize_font_size(scaled_font_px, hrg.font_scale), 9.0)
						im.PushFontFloat(widgets.mono_font, hf_px)
						hsp_w := max(im.CalcTextSize(" ").x, 4.0)
						line_px_w := cc.measure_line_prefix_px(hline, len(hline), ide.canvas.tab_width, hsp_w)
						hit_col = rel_x <= line_px_w + hsp_w ? cc.hit_test_line_byte_col(hline, rel_x, ide.canvas.tab_width, hsp_w) : -1
						im.PopFont()
					} else {
						line_px_w := cc.measure_line_prefix_px(hline, len(hline), ide.canvas.tab_width, sp_w_base)
						hit_col = rel_x <= line_px_w + sp_w_base ? cc.hit_test_line_byte_col(hline, rel_x, ide.canvas.tab_width, sp_w_base) : -1
					}
					if hit_col >= len(hline) && len(hline) > 0 do hit_col = len(hline) - 1
					if hit_col >= 0 {
						hit_off := hls + hit_col
						// 1. Callback string literal (`"On_Custom_Event"` inside `hot.bind_action(...)`) -> O(1) span pre-check before tokenizing!
						in_str_span := false
						if h_ln_i >= 0 && h_ln_i < len(ide.cached_line_span_head) {
							s_idx := ide.cached_line_span_head[h_ln_i]
							for s_idx >= 0 && s_idx < len(ide.cached_spans) {
								sp := ide.cached_spans[s_idx]
								if sp.line != h_ln_i + 1 || sp.col_start > hit_col do break
								if sp.col_end > hit_col {
									if sp.role == .String do in_str_span = true
									break
								}
								s_idx += 1
							}
						} else if strings.index_byte(hline, '"') >= 0 {
							in_str_span = true
						}
						if in_str_span {
							if cb_sym, cb_ok := extract_callback_string_at(src_now, hit_off, context.temp_allocator); cb_ok {
								hovered_sym_ident = cb_sym
								hovered_sym_rec   = ""
								if io.KeyCtrl && !io.KeyAlt && !ide.canvas.drag_move_armed && !ide.canvas.drag_move_active {
									im.SetMouseCursor(.Hand)
									if im.IsMouseClicked(.Left) {
										ide.req_jump_ident = cb_sym
										ide.req_jump_rec   = ""
									}
								}
								hover_cb_hint = fmt.tprintf("Blueprint Callback `%s`  (Ctrl+Click to jump)", cb_sym)
							}
						}
						// 2. Identifier under mouse -> Go-to-Def, right-click symbol context, unsafe check & live Play value
						if hovered_sym_ident == "" {
							if ident, rec, ok := odin_ident_at(hline, hit_col); ok {
								hovered_sym_ident = strings.clone(ident, context.temp_allocator)
								hovered_sym_rec   = rec != "" ? strings.clone(rec, context.temp_allocator) : ""
								if io.KeyCtrl && !io.KeyAlt && !ide.canvas.drag_move_armed && !ide.canvas.drag_move_active {
									im.SetMouseCursor(.Hand)
									if im.IsMouseClicked(.Left) {
										ide.req_jump_ident  = hovered_sym_ident
										ide.req_jump_rec    = hovered_sym_rec
										ide.req_jump_offset = hit_off
									}
								}
								hover_unsafe_warn = odin_ident_unsafe_warning(ident)
								if live_v, has_live := query_live_state_hover_value(ident, rec, context.temp_allocator); has_live {
									hover_live_val = live_v
								}
							}
						}
						// 3. Context-aware smart hover card — strictly gated behind stationary idle delay + cached by `(cache_hash, hit_off)`!
						// Moving the mouse rapidly across code performs ZERO AST parsing / package lookup work!
						if hovered_sym_ident != "" {
							hover_ident_hash = _fnv1a_src(hovered_sym_ident) ~ (u64(h_ln_i + 1) << 32)
						} else {
							// Stable token-start key for non-ident call arguments (numbers, string literals, etc.)
							tok_s := hit_col
							for tok_s > 0 && hline[tok_s - 1] != ' ' && hline[tok_s - 1] != '\t' && hline[tok_s - 1] != ',' && hline[tok_s - 1] != '(' && hline[tok_s - 1] != ')' {
								tok_s -= 1
							}
							hover_ident_hash = (u64(h_ln_i + 1) << 32) ~ (u64(tok_s) << 16) ~ 0x517cc1b727220a95
						}
						if !im.IsMouseDown(.Left) && widgets.tooltip_idle_hover_ready(hover_ident_hash) {
							hv_pub_rev := autocomplete_pub_revision()
							_, _, _, hv_cat_gen := engine.proc_catalog_stats()
							hv_file_hash := active_file != "" ? _fnv1a_src(active_file) : u64(0)
							hv_hit := ide.hover_cache_valid &&
							          ide.hover_cache_hash == ide.cache_hash &&
							          ide.hover_cache_off == hit_off &&
							          ide.hover_cache_pub_rev == hv_pub_rev &&
							          ide.hover_cache_cat_gen == hv_cat_gen &&
							          ide.hover_cache_pins_len == len(pins) &&
							          ide.hover_cache_file_hash == hv_file_hash
							if !hv_hit {
								_clear_ide_hover_cache(ide)
								if card, ok_card := resolve_hover_card_at_offset(src_now, hit_off, pins, context.temp_allocator, active_file); ok_card && !(card.kind == .Symbol_Or_Proc && card.summary_text == "keyword" && card.doc == "") {
									if card.kind == .Symbol_Or_Proc && card.doc == "" && hovered_sym_ident != "" {
										if he, hok := resolve_hot_proc_info(hovered_sym_ident); hok && he.source_file != "" {
											card.doc = resolve_hot_proc_doc_cached(he.source_file, hovered_sym_ident)
										}
									}
									prev_hc := context.allocator
									context.allocator = runtime.default_allocator()
									ide.hover_cache_card = Hover_Card_Info{
										kind          = card.kind,
										title         = card.title != ""         ? strings.clone(card.title)         : "",
										param_name    = card.param_name != ""    ? strings.clone(card.param_name)    : "",
										expected_type = card.expected_type != "" ? strings.clone(card.expected_type) : "",
										actual_expr   = card.actual_expr != ""   ? strings.clone(card.actual_expr)   : "",
										actual_type   = card.actual_type != ""   ? strings.clone(card.actual_type)   : "",
										type_matches  = card.type_matches,
										return_type   = card.return_type != ""   ? strings.clone(card.return_type)   : "",
										doc           = card.doc != ""           ? strings.clone(card.doc)           : "",
										summary_text  = card.summary_text != ""  ? strings.clone(card.summary_text)  : "",
									}
									context.allocator = prev_hc
									ide.hover_cache_has = true
								}
								ide.hover_cache_valid     = true
								ide.hover_cache_hash      = ide.cache_hash
								ide.hover_cache_off       = hit_off
								ide.hover_cache_pub_rev   = hv_pub_rev
								ide.hover_cache_cat_gen   = hv_cat_gen
								ide.hover_cache_pins_len  = len(pins)
								ide.hover_cache_file_hash = hv_file_hash
							}
							if ide.hover_cache_has {
								hover_card     = ide.hover_cache_card
								has_hover_card = true
							} else if hover_cb_hint != "" {
								hover_peek_str = hover_cb_hint
							} else if hover_unsafe_warn != nil && hovered_sym_ident != "" {
								hover_peek_str = fmt.tprintf("Odin Low-Level / Pointer Primitive: %s", hovered_sym_ident)
							} else if hover_live_val != "" && hovered_sym_ident != "" {
								hover_peek_str = fmt.tprintf("%s\n[LIVE PLAY] = %s", hovered_sym_ident, hover_live_val)
							}
						}
					}
				}
			}
		}
	}

	// Right-click editor context menu (Go to Definition, Find All References, Copy, Paste, Toggle Comment, Duplicate, Find/Go-to, Comment Unused Imports)
	if !codelens_clicked && im.IsWindowHovered(im.HoveredFlags_ChildWindows | im.HoveredFlags_AllowWhenBlockedByActiveItem) && im.IsMouseReleased(.Right) && !ide.ac_open {
		c_id  := hovered_sym_ident
		c_rec := hovered_sym_rec
		if c_id == "" {
			if sym, rec, _, ok_s := extract_symbol_at_offset(src_now, ide.cursor_pos, context.temp_allocator); ok_s {
				c_id  = sym
				c_rec = rec
			}
		}
		prev_a := context.allocator
		context.allocator = runtime.default_allocator()
		if ide.ctx_ident != "" do delete(ide.ctx_ident)
		if ide.ctx_rec != ""   do delete(ide.ctx_rec)
		ide.ctx_ident = c_id != "" ? strings.clone(c_id) : ""
		ide.ctx_rec   = c_rec != "" ? strings.clone(c_rec) : ""
		context.allocator = prev_a
		im.OpenPopup("##odin_code_ctx_popup")
	}
	if im.BeginPopup("##odin_code_ctx_popup") {
		defer im.EndPopup()
		im.PushFontFloat(nil, im.GetStyle().FontSizeBase)
		defer im.PopFont()
		widgets.popup_header(icons.ICON_MD_CODE, "Odin Editor")
		if ide.ctx_ident != "" {
			sym_disp := ide.ctx_rec != "" ? fmt.tprintf("%s.%s", ide.ctx_rec, ide.ctx_ident) : ide.ctx_ident
			if im.MenuItem(fmt.ctprintf("%s  Go to Definition (`%s`)", icons.ICON_MD_OPEN_IN_NEW, sym_disp), "Ctrl+Click / Ctrl+B") {
				ide.req_jump_ident = strings.clone(ide.ctx_ident, context.temp_allocator)
				ide.req_jump_rec   = ide.ctx_rec != "" ? strings.clone(ide.ctx_rec, context.temp_allocator) : ""
			}
			if im.MenuItem(fmt.ctprintf("%s  Find All References / Callers (`%s`)", icons.ICON_MD_LIST_ALT, ide.ctx_ident), "Shift+F12") {
				ide.req_refs_ident = strings.clone(ide.ctx_ident, context.temp_allocator)
				ide.req_refs_rec   = ide.ctx_rec != "" ? strings.clone(ide.ctx_rec, context.temp_allocator) : ""
				codelens_clicked   = true
				codelens_anchor    = {io.MousePos.x, io.MousePos.y + 4.0}
			}
			im.Separator()
		}
		s_min := clamp(min(ide.sel_start, ide.sel_end), 0, len(src_now))
		s_max := clamp(max(ide.sel_start, ide.sel_end), 0, len(src_now))
		if s_max > s_min {
			_ = widgets.menu_copy_item("Copy Selection", src_now[s_min:s_max], "code_ctx_sel", "Ctrl+C")
		} else {
			im.BeginDisabled()
			_ = im.MenuItem(fmt.ctprintf("%s  Copy Selection", icons.ICON_MD_CONTENT_COPY), "Ctrl+C")
			im.EndDisabled()
		}

		cur_line_txt := ""
		if ide.caret_line >= 1 && ide.caret_line <= len(ls_now) {
			cls := ls_now[ide.caret_line - 1]
			cle := ide.caret_line < len(ls_now) ? (ls_now[ide.caret_line] - 1) : len(src_now)
			if cle > cls && src_now[cle - 1] == '\r' do cle -= 1
			if cle > cls do cur_line_txt = src_now[cls:cle]
		}
		if cur_line_txt != "" {
			_ = widgets.menu_copy_item("Copy Current Line", cur_line_txt, "code_ctx_line")
		} else {
			im.BeginDisabled()
			_ = im.MenuItem(fmt.ctprintf("%s  Copy Current Line", icons.ICON_MD_CONTENT_COPY))
			im.EndDisabled()
		}

		if !read_only {
			if im.MenuItem(fmt.ctprintf("%s  Paste", icons.ICON_MD_CONTENT_PASTE), "Ctrl+V") {
				clip_c := im.GetClipboardText()
				if clip_c != nil {
					clip_s := string(clip_c)
					if clip_s != "" {
						prev_a := context.allocator
						context.allocator = runtime.default_allocator()
						_clear_ide_pending_paste(ide)
						ide.cmd_paste_text    = strings.clone(clip_s)
						ide.cmd_paste_pending = true
						ide.ac_refocus_input  = true
						context.allocator = prev_a
					}
				}
			}
			im.Separator()
			if im.MenuItem("Toggle Line Comment", "Ctrl+/") {
				ide.cmd_toggle_comment = true
				ide.ac_refocus_input   = true
			}
			if im.MenuItem("Duplicate Line", "Ctrl+D") {
				ide.cmd_dup_line     = true
				ide.ac_refocus_input = true
			}
		} else {
			im.Separator()
		}
		if im.MenuItem(fmt.ctprintf("%s  Find & Replace", icons.ICON_MD_SEARCH), "Ctrl+F") {
			ide.find_open       = true
			ide.find_focus_next = true
		}
		if im.MenuItem("Go to Line...", "Ctrl+G") {
			ide.goto_open       = true
			ide.goto_focus_next = true
		}
		if len(ide.canvas.folds.regions) > 0 {
			im.Separator()
			if im.MenuItem(fmt.ctprintf("%s  Collapse All (Smart Fold)", icons.ICON_MD_FOLDER), "Ctrl+Alt+[") {
				_ = _ide_collapse_all_smart(ide)
			}
			if im.MenuItem(fmt.ctprintf("%s  Expand All", icons.ICON_MD_FOLDER_OPEN), "Ctrl+Alt+]") {
				_ = _ide_set_all_folds(ide, false)
			}
			if im.MenuItem(fmt.ctprintf("%s  Smart Auto-Collapse on Leave", icons.ICON_MD_BOLT), nil, ide.canvas.folds.smart_auto_collapse) {
				_ = _ide_toggle_smart_fold(ide)
			}
		}
		if !read_only && !is_scoped_body && len(ide.cached_unused_import_lines) > 0 {
			im.Separator()
			if im.MenuItem(fmt.ctprintf("Comment Unused Imports (%d)", len(ide.cached_unused_import_lines))) {
				if updated, cnt := comment_out_unused_odin_imports(src_now, context.temp_allocator); cnt > 0 {
					c_jump := _clamp_utf8_boundary(updated, ide.cursor_pos)
					_copy_to_c_buf_grow(buf, updated, is_scoped_body ? SCOPED_MIN_BUF_CAP : STUDIO_MIN_BUF_CAP)
					_arm_ide_restore(ide, updated, c_jump)
					ide.ac_refocus_input = true
					_ = c_jump
					if dirty != nil do dirty^ = true
					_notify_buffer_edited(updated, false, pkg_dir, false, active_file)
					edited = true
				}
			}
		}
	}

	ide.last_scroll_y = im.GetScrollY()
	ide.last_scroll_x = im.GetScrollX()
	draw_scrollbar_ticks(dl, win_pos, {win_w, win_h}, num_lines, diags, active_file, find_lines[:], ide.intel_occs[:], insp_lines[:])
	im.EndChild() // end ##code_text_pane

	// 5. Independent Reserved Left Gutter (zero overlap/clipping, strictly synced with `Fold_Map`!)
	gutter_x   := outer_pos.x
	gutter_top := outer_pos.y
	gutter_h   := outer_size.y
	fold_toggle_all_req := 0
	im.DrawList_PushClipRect(outer_dl, {gutter_x, gutter_top}, {gutter_x + gutter_w + 1.0, gutter_top + gutter_h}, true)
	im.DrawList_AddRectFilled(outer_dl, {gutter_x, gutter_top}, {gutter_x + gutter_w, gutter_top + gutter_h}, im.GetColorU32ImVec4(st.gutter_bg))
	im.DrawList_AddLine(outer_dl, {gutter_x + gutter_w, gutter_top}, {gutter_x + gutter_w, gutter_top + gutter_h}, im.GetColorU32ImVec4(p.border_subtle), 1.0)
	for vis_r in first_vis_r ..= last_vis_r {
		ln := cc.fold_map_visual_to_logical(&ide.canvas.folds, vis_r)
		rg := compute_code_drum_row(vis_r, drum_vr, line_h, drum_en, drum_boost, drum_range)
		ly := origin.y + pad_y + rg.y_offset
		rh := rg.row_h
		if ly + rh < gutter_top || ly > gutter_top + gutter_h do continue
		d, has_d := diag_by_line[ln]
		is_unused_imp_gutter := !is_scoped_body && _is_unused_import_line(ide, ln)
		if has_d || is_unused_imp_gutter {
			lb_base   := has_d ? (d.is_warning ? st.diag_warn_fg : st.diag_err_fg) : p.text_muted
			lb_col    := thm.with_alpha(lb_base, (has_d && d.is_stale) ? 0.50 : 0.96)
			icon_font := widgets.base_font != nil ? widgets.base_font : im.GetFont()
			icon_px   := max(min(rh, line_h * 1.15) * 0.85, 10.0)
			icon_y    := ly + (rh - icon_px) * 0.5
			im.DrawList_AddTextImFontPtr(outer_dl, icon_font, icon_px, {gutter_x + 4.0, icon_y}, im.GetColorU32ImVec4(lb_col), icons.ICON_MD_LIGHTBULB)
			drop_x := gutter_x + 4.0 + max(line_h * 0.78, 10.0)
			im.DrawList_AddTextImFontPtr(outer_dl, icon_font, icon_px, {drop_x, icon_y}, im.GetColorU32ImVec4(thm.with_alpha(lb_col, 0.85)), icons.ICON_MD_ARROW_DROP_DOWN)

			lb_hov := allow_chip_hover && mpos_chip.x >= gutter_x && mpos_chip.x < gutter_x + lb_slot_w + num_slot_w && mpos_chip.y >= max(ly, gutter_top) && mpos_chip.y < min(ly + rh, gutter_top + gutter_h)
			if lb_hov {
				gutter_tooltip_shown = true
				im.SetMouseCursor(.Hand)
				if has_d {
					widgets.tooltip_unchecked(fmt.ctprintf("Line %d:%d — %s\n(Click lightbulb or press Alt+Enter for Quick Fixes)", d.line, d.column, d.message))
				} else {
					widgets.tooltip_unchecked(fmt.ctprintf("Line %d — Unused import\n(Click lightbulb or press Alt+Enter for Quick Fixes)", ln))
				}
				if !read_only && im.IsMouseClicked(.Left) {
					qf_clicked_line   = ln
					qf_clicked_anchor = {gutter_x + lb_slot_w + 4.0, ly + rh + 2.0}
				}
			}
		}
		num_col := ln == caret_ln ? p.accent : (drum_en ? thm.with_alpha(p.text_muted, rg.alpha) : p.text_muted)
		num_txt := fmt.ctprintf("%d", ln)
		num_sz  := im.CalcTextSize(num_txt)
		num_x   := gutter_x + lb_slot_w + max(num_slot_w - num_sz.x, 4.0)
		num_y   := ly + max((rh - num_sz.y) * 0.5, 0.0)
		im.DrawList_AddText(outer_dl, {num_x, num_y}, im.GetColorU32ImVec4(num_col), num_txt)

		if fi_g, has_fg := ide.canvas.folds.fold_by_start[ln]; has_fg && fi_g >= 0 && fi_g < len(ide.canvas.folds.regions) {
			fr_g := &ide.canvas.folds.regions[fi_g]
			chev: cstring = fr_g.collapsed ? icons.ICON_MD_CHEVRON_RIGHT : icons.ICON_MD_EXPAND_MORE
			fold_x0   := gutter_x + lb_slot_w + num_slot_w
			fold_x1   := gutter_x + gutter_w
			icon_font := widgets.base_font != nil ? widgets.base_font : im.GetFont()
			icon_px   := max(min(rh, line_h * 1.25) * 0.92, 12.0)
			chev_hov  := allow_chip_hover && mpos_chip.x >= fold_x0 && mpos_chip.x <= fold_x1 && mpos_chip.y >= max(ly, gutter_top) && mpos_chip.y < min(ly + rh, gutter_top + gutter_h)
			if chev_hov {
				im.DrawList_AddRectFilled(outer_dl, {fold_x0 + 1.0, ly + 1.0}, {fold_x1 - 1.0, ly + rh - 1.0}, im.GetColorU32ImVec4(thm.with_alpha(p.accent, 0.22)), 3.0)
			}
			chev_x   := fold_x0 + max((fold_slot_w - icon_px) * 0.5, 1.0)
			is_pinned_vis := ide.canvas.folds.smart_auto_collapse && !fr_g.collapsed && fr_g.pinned_open
			chev_col := chev_hov \
				? p.text_primary \
				: (fr_g.collapsed ? p.accent : (is_pinned_vis ? p.status_success : thm.with_alpha(p.text_primary, 0.78)))
			if is_pinned_vis && !chev_hov {
				im.DrawList_AddRectFilled(outer_dl, {fold_x0 + 1.0, ly + 2.0}, {fold_x1 - 1.0, ly + rh - 2.0}, im.GetColorU32ImVec4(thm.with_alpha(p.status_success, 0.14)), 3.0)
			}
			im.DrawList_AddTextImFontPtr(outer_dl, icon_font, icon_px, {chev_x, ly + (rh - icon_px) * 0.5}, im.GetColorU32ImVec4(chev_col), chev)
			if chev_hov {
				gutter_tooltip_shown = true
				im.SetMouseCursor(.Hand)
				if ide.canvas.folds.smart_auto_collapse {
					if fr_g.collapsed {
						widgets.tooltip_unchecked("Click arrow to expand & PIN open (stays open when you click elsewhere)")
					} else if fr_g.pinned_open {
						widgets.tooltip_unchecked("Pinned open — click arrow to collapse & unpin")
					} else {
						widgets.tooltip_unchecked("Auto-expanded while focused — click arrow to collapse")
					}
				} else {
					widgets.tooltip_unchecked(fr_g.collapsed ? "Expand block (Ctrl+Shift+])" : "Collapse block (Ctrl+Shift+[)")
				}
				if im.IsMouseClicked(.Left) {
					fold_toggle_req_ln = ln
					fold_toggle_pin    = true
				}
			}
		} else if ln == 1 && !is_scoped_body && len(ide.canvas.folds.regions) > 0 {
			// Line 1 (`package ...`) gutter slot: 1-click Recursive Collapse All / Expand All across
			// every top-level AND nested block in the file!
			any_expanded := false
			for fr_a in ide.canvas.folds.regions {
				if !fr_a.collapsed {
					any_expanded = true
					break
				}
			}
			all_ic: cstring = any_expanded ? icons.ICON_MD_FOLDER : icons.ICON_MD_FOLDER_OPEN
			fold_x0   := gutter_x + lb_slot_w + num_slot_w
			fold_x1   := gutter_x + gutter_w
			icon_font := widgets.base_font != nil ? widgets.base_font : im.GetFont()
			icon_px   := max(min(rh, line_h * 1.25) * 0.90, 12.0)
			all_hov   := allow_chip_hover && mpos_chip.x >= fold_x0 && mpos_chip.x <= fold_x1 && mpos_chip.y >= max(ly, gutter_top) && mpos_chip.y < min(ly + rh, gutter_top + gutter_h)
			if all_hov {
				im.DrawList_AddRectFilled(outer_dl, {fold_x0 + 1.0, ly + 1.0}, {fold_x1 - 1.0, ly + rh - 1.0}, im.GetColorU32ImVec4(thm.with_alpha(p.accent, 0.25)), 3.0)
			}
			ic_x := fold_x0 + max((fold_slot_w - icon_px) * 0.5, 1.0)
			ic_col := all_hov ? p.text_primary : (any_expanded ? thm.with_alpha(p.text_primary, 0.72) : p.accent)
			im.DrawList_AddTextImFontPtr(outer_dl, icon_font, icon_px, {ic_x, ly + (rh - icon_px) * 0.5}, im.GetColorU32ImVec4(ic_col), all_ic)
			if all_hov {
				gutter_tooltip_shown = true
				im.SetMouseCursor(.Hand)
				widgets.tooltip_unchecked(any_expanded ? "Collapse All Recursively (all procs, structs, imports & nested blocks)" : "Expand All Blocks Recursively")
				if im.IsMouseClicked(.Left) {
					fold_toggle_all_req = any_expanded ? 1 : 2
				}
			}
		}
	}
	if fold_toggle_all_req != 0 {
		_ = _ide_set_all_folds(ide, fold_toggle_all_req == 1)
	}
	if fold_toggle_req_ln > 0 {
		_ = _ide_toggle_fold_at_line(ide, fold_toggle_req_ln, fold_toggle_pin)
	}
	im.DrawList_PopClipRect(outer_dl)
	// Sticky Scroll enclosing `proc` / `struct` header spans both pinned gutter + code pane cleanly
	if sticky_jmp := draw_sticky_scroll_header(outer_dl, outer_pos, outer_size.x, gutter_w, line_h, top_vis_ln, ide.fold_regions[:], surface_hovered); sticky_jmp > 0 {
		_jump_ide_to_line(ide, sticky_jmp)
	}
	im.EndChild() // end outer child_id
	im.PopFont()

	if codelens_clicked {
		ide.refs_popup_open   = true
		ide.refs_popup_anchor = codelens_anchor
		im.OpenPopup("##ide_codelens_refs_popup")
	}
	if ide.refs_popup_open {
		widgets.pin_tooltip_to_current_viewport()
		im.SetNextWindowPos(ide.refs_popup_anchor, .Appearing)
		im.SetNextWindowSizeConstraints({360, 120}, {720, 360}, nil, nil)
		if im.BeginPopup("##ide_codelens_refs_popup") {
			ref_sym, ref_searching, _, ref_hits := refs_search_snapshot(context.temp_allocator)
			hdr_txt := ref_searching \
				? fmt.tprintf("%s Finding callers of `%s`...", icons.ICON_MD_SEARCH, ref_sym) \
				: fmt.tprintf("%s Callers & References of `%s` (%d)", icons.ICON_MD_LIST_ALT, ref_sym, len(ref_hits))
			widgets.text_coloredf(p.accent, "%s", hdr_txt)
			im.SameLine(0, 12)
			if im.SmallButton("Pin to Bottom Dock##cl_pin_refs") {
				ide.refs_popup_open = false
				im.CloseCurrentPopup()
			}
			im.Separator()
			if im.BeginChild("##cl_refs_pop_scroll", {0, min(max(f32(len(ref_hits) + 1) * im.GetTextLineHeightWithSpacing() + 8.0, 56.0), 280.0)}) {
				if len(ref_hits) == 0 && !ref_searching {
					im.TextDisabledUnformatted("No references found in package or workspace.")
				}
				for rh, rhi in ref_hits {
					tag := rh.is_write ? "[Def] " : "[Call]"
					tcol := rh.is_write ? p.status_warning : p.status_info
					widgets.text_coloredf(tcol, "%s", tag)
					im.SameLine(0, 6)
					rlbl := fmt.ctprintf("%s:%d  %s##cl_pop_hit_%d", filepath.base(rh.file_path), rh.line, rh.preview, rhi)
					if im.Selectable(rlbl) {
						refs_jump_to_hit(rh)
						ide.refs_popup_open = false
						im.CloseCurrentPopup()
					}
				}
			}
			im.EndChild()
			im.EndPopup()
		} else if !codelens_clicked {
			ide.refs_popup_open = false
		}
	}

	if struct_align_req_line > 0 && !read_only && ide.intel_cache_hash == ide.cache_hash {
		for sr in ide.struct_layouts {
			if sr.line != struct_align_req_line do continue
			if patched, pok := intel.build_pack_struct_fields_edit(src_now, sr, context.temp_allocator, force_sort = true); pok && patched != src_now {
				c_jump := _clamp_utf8_boundary(patched, sr.decl_start_off)
				_copy_to_c_buf_grow(buf, patched, is_scoped_body ? SCOPED_MIN_BUF_CAP : STUDIO_MIN_BUF_CAP)
				_arm_ide_restore(ide, patched, c_jump)
				if dirty != nil do dirty^ = true
				_notify_buffer_edited(patched, is_scoped_body, pkg_dir)
				edited = true
			}
			ide.ac_refocus_input = true
			break
		}
	}
	if struct_clicked_line > 0 {
		ide.struct_popup_line   = struct_clicked_line
		ide.struct_popup_anchor = struct_clicked_anchor
		im.OpenPopup("##ide_struct_layout_popup")
	}
	if ide.struct_popup_line > 0 && ide.intel_cache_hash == ide.cache_hash {
		im.SetNextWindowPos(ide.struct_popup_anchor, .Appearing)
		if im.BeginPopup("##ide_struct_layout_popup") {
			found_sr := false
			for sr in ide.struct_layouts {
				if sr.line != ide.struct_popup_line do continue
				found_sr = true
				if _draw_struct_layout_card_contents(sr, true, read_only) {
					if patched, pok := intel.build_pack_struct_fields_edit(src_now, sr, context.temp_allocator, force_sort = true); pok && patched != src_now {
						c_jump := _clamp_utf8_boundary(patched, sr.decl_start_off)
						_copy_to_c_buf_grow(buf, patched, is_scoped_body ? SCOPED_MIN_BUF_CAP : STUDIO_MIN_BUF_CAP)
						_arm_ide_restore(ide, patched, c_jump)
						if dirty != nil do dirty^ = true
						_notify_buffer_edited(patched, is_scoped_body, pkg_dir)
						edited = true
					}
					ide.ac_refocus_input  = true
					ide.struct_popup_line = 0
					im.CloseCurrentPopup()
				}
				break
			}
			if !found_sr {
				ide.struct_popup_line = 0
				im.CloseCurrentPopup()
			}
			im.EndPopup()
		} else if struct_clicked_line == 0 {
			ide.struct_popup_line = 0
		}
	}

	if !read_only && qf_clicked_line > 0 {
		ide.qf_line        = qf_clicked_line
		ide.qf_anchor      = qf_clicked_anchor
		ide.qf_just_opened = true
		im.OpenPopup("##ide_quickfix_popup")
	}
	if !read_only && ide.qf_line > 0 {
		qf_scale := clamp(_studio_zoom_val(), 1.0, 1.35)
		im.PushFontFloat(nil, im.GetStyle().FontSizeBase * qf_scale)
		im.SetNextWindowPos(ide.qf_anchor, .Appearing)
		if im.BeginPopup("##ide_quickfix_popup") {
			just_opened := ide.qf_just_opened
			ide.qf_just_opened = false
			widgets.popup_header(icons.ICON_MD_LIGHTBULB, fmt.tprintf("Quick Fixes — Line %d", ide.qf_line))
			if !ide.qf_cache_valid || ide.qf_cache_hash != ide.cache_hash || ide.qf_cache_line != ide.qf_line || ide.qf_cache_scoped != is_scoped_body || just_opened {
				_clear_ide_qf_cache(ide)
				d_qf, has_dqf := diag_by_line[ide.qf_line]
				un_qf := !is_scoped_body && _is_unused_import_line(ide, ide.qf_line)
				d_msg := has_dqf ? d_qf.message : (un_qf ? "Unused import" : "")
				qf_list := build_line_quick_fixes(src_now, ide.qf_line, d_msg, un_qf, context.temp_allocator, active_file, ide.cursor_pos)
				prev_qf := context.allocator
				context.allocator = runtime.default_allocator()
				for qf in qf_list {
					if (qf.kind == .Inject_Import || qf.kind == .Open_Imports_Popup) && is_scoped_body {
						continue
					}
					append(&ide.qf_cache_items, Quick_Fix_Action{
						kind        = qf.kind,
						label       = qf.label != ""       ? strings.clone(qf.label)       : "",
						old_ident   = qf.old_ident != ""   ? strings.clone(qf.old_ident)   : "",
						replacement = qf.replacement != "" ? strings.clone(qf.replacement) : "",
						spec_id     = qf.spec_id != ""     ? strings.clone(qf.spec_id)     : "",
						target_line = qf.target_line,
					})
				}
				context.allocator = prev_qf
				ide.qf_cache_valid  = true
				ide.qf_cache_hash   = ide.cache_hash
				ide.qf_cache_line   = ide.qf_line
				ide.qf_cache_scoped = is_scoped_body
			}
			valid_qfs := ide.qf_cache_items[:]
			chosen_qf: Quick_Fix_Action
			has_chosen := false
			if len(valid_qfs) == 0 {
				im.TextDisabled("No automatic Quick-Fix available for this diagnostic.")
			} else {
				for qf, q_idx in valid_qfs {
					if q_idx == 0 && just_opened {
						im.SetKeyboardFocusHere()
					}
					if im.MenuItem(fmt.ctprintf("%s  %s", icons.ICON_MD_LIGHTBULB, qf.label)) {
						chosen_qf  = qf
						has_chosen = true
					}
					if q_idx == 0 {
						im.SetItemDefaultFocus()
					}
				}
				if !has_chosen && !just_opened && im.IsWindowFocused({.RootWindow, .ChildWindows}) && (im.IsKeyPressed(.Enter, false) || im.IsKeyPressed(.KeypadEnter, false)) {
					chosen_qf  = valid_qfs[0]
					has_chosen = true
				}
				if has_chosen {
					updated, c_jump_raw, req_imp, aok := _apply_quick_fix(src_now, chosen_qf, active_file)
					if req_imp {
						ide.req_open_imports_popup = true
					} else if aok {
						c_jump := chosen_qf.kind == .Inject_Import \
							? _clamp_utf8_boundary(updated, ide.cursor_pos + (len(updated) - len(src_now))) \
							: _clamp_utf8_boundary(updated, c_jump_raw)
						_copy_to_c_buf_grow(buf, updated, is_scoped_body ? SCOPED_MIN_BUF_CAP : STUDIO_MIN_BUF_CAP)
						_arm_ide_restore(ide, updated, c_jump)
						_ = c_jump
						if dirty != nil do dirty^ = true
						_notify_buffer_edited(updated, is_scoped_body, pkg_dir)
						edited = true
					}
					ide.ac_refocus_input = true
					ide.qf_line          = 0
					im.CloseCurrentPopup()
				}
			}
			im.EndPopup()
		} else if qf_clicked_line == 0 {
			ide.qf_line = 0
		}
		im.PopFont()
	}

	if has_hover_card {
		_draw_smart_hover_card(hover_ident_hash, hover_card, hover_cb_hint, hover_live_val, hover_unsafe_warn)
	} else if hover_peek_str != "" || hover_unsafe_warn != nil {
		widgets.tooltip_unchecked_unsafe_delayed(hover_ident_hash, fmt.ctprintf("%s", hover_peek_str), hover_unsafe_warn)
	}

	// 5. Evaluate & Render Non-Blocking Floating Smart Autocomplete Popup + Inline Call-Tip Signature Pill!
	ac_active_drawn := false
	ac_placed_above := false
	keep_ac_for_popup := ide.ac_open && (ide.ac_popup_interacting || ide.ac_pending_accept)
	caret_in_view := caret_bottom_y >= win_pos.y - line_h && caret_top_y <= win_pos.y + win_h + line_h
	if !read_only && (input_active || keep_ac_for_popup) && caret_in_view && should_open_autocomplete_popup(ide.cursor_pos, ide.ac_dismissed_pos, ide.ac_force_open) {
		pub_rev := autocomplete_pub_revision()
		_, _, _, cat_gen := engine.proc_catalog_stats()
		cache_hit := ide.ac_cache_valid &&
		             ide.ac_cache_hash == ide.cache_hash &&
		             ide.ac_cache_cpos == ide.cursor_pos &&
		             ide.ac_cache_force == ide.ac_force_open &&
		             ide.ac_cache_scoped == is_scoped_body &&
		             ide.ac_cache_pins_len == len(pins) &&
		             ide.ac_cache_pub_rev == pub_rev &&
		             ide.ac_cache_cat_gen == cat_gen
		if !cache_hit {
			query_changed := !ide.ac_cache_valid || ide.ac_cache_cpos != ide.cursor_pos || ide.ac_cache_hash != ide.cache_hash
			fresh_items, fresh_rep_start := query_autocomplete_suggestions(src_now, ide.cursor_pos, pins, ide.ac_force_open, is_scoped_body, context.temp_allocator, is_scoped_body ? "" : active_file)
			_clear_ide_ac_cache(ide)
			prev_ac_a := context.allocator
			context.allocator = runtime.default_allocator()
			for fi in fresh_items {
				append(&ide.ac_cache_items, Autocomplete_Item{
					label           = fi.label != ""           ? strings.clone(fi.label)           : "",
					insert_text     = fi.insert_text != ""     ? strings.clone(fi.insert_text)     : "",
					detail          = fi.detail != ""          ? strings.clone(fi.detail)          : "",
					kind            = fi.kind,
					score           = fi.score,
					auto_import_pkg = fi.auto_import_pkg != "" ? strings.clone(fi.auto_import_pkg) : "",
					append_decl     = fi.append_decl != ""     ? strings.clone(fi.append_decl)     : "",
				})
			}
			context.allocator = prev_ac_a
			ide.ac_cache_valid     = true
			ide.ac_cache_hash      = ide.cache_hash
			ide.ac_cache_cpos      = ide.cursor_pos
			ide.ac_cache_force     = ide.ac_force_open
			ide.ac_cache_scoped    = is_scoped_body
			ide.ac_cache_pins_len  = len(pins)
			ide.ac_cache_pub_rev   = pub_rev
			ide.ac_cache_cat_gen   = cat_gen
			ide.ac_cache_rep_start = fresh_rep_start
			if query_changed {
				ide.ac_selected_idx  = 0
				ide.ac_user_selected = false
			}
		}
		ac_items  := ide.ac_cache_items[:]
		rep_start := ide.ac_cache_rep_start
		if len(ac_items) > 0 {
			ide.ac_open = true
			if !ide.ac_pending_accept {
				ide.ac_replace_start = rep_start
				ide.ac_replace_end   = ide.cursor_pos
			}
			if ide.ac_selected_idx < 0 {
				ide.ac_selected_idx = len(ac_items) - 1
			} else if ide.ac_selected_idx >= len(ac_items) {
				ide.ac_selected_idx = 0
			}
			sel_item := ac_items[ide.ac_selected_idx]
			sel_ins := widgets.utf8_safe_prefix(sel_item.insert_text, len(ide.ac_accept_text) - 1)
			n_ins := len(sel_ins)
			if n_ins > 0 do copy(ide.ac_accept_text[:n_ins], sel_ins)
			ide.ac_accept_text[n_ins] = 0
			ide.ac_accept_len = n_ins
			if sel_item.auto_import_pkg != "" {
				safe_a := widgets.utf8_safe_prefix(sel_item.auto_import_pkg, len(ide.ac_accept_auto_import) - 1)
				na := len(safe_a)
				if na > 0 do copy(ide.ac_accept_auto_import[:na], safe_a)
				ide.ac_accept_auto_import[na] = 0
			} else {
				ide.ac_accept_auto_import[0] = 0
			}
			if sel_item.append_decl != "" {
				safe_d := widgets.utf8_safe_prefix(sel_item.append_decl, len(ide.ac_accept_append_decl) - 1)
				nd := len(safe_d)
				if nd > 0 do copy(ide.ac_accept_append_decl[:nd], safe_d)
				ide.ac_accept_append_decl[nd] = 0
			} else {
				ide.ac_accept_append_decl[0] = 0
			}

			ac_placed_above = _draw_autocomplete_popup(caret_screen_pos.x, caret_top_y, caret_bottom_y, ac_items, ide)
			ac_active_drawn = true
		} else {
			ide.ac_open              = false
			ide.ac_force_open        = false
			ide.ac_user_selected     = false
			ide.ac_accept_len        = 0
			ide.ac_popup_interacting = false
			ide.ac_popup_dragging    = false
			ide.ac_popup_min         = {}
			ide.ac_popup_max         = {}
		}
	} else if !input_active && !keep_ac_for_popup {
		ide.ac_open              = false
		ide.ac_force_open        = false
		ide.ac_user_selected     = false
		ide.ac_accept_len        = 0
		ide.ac_popup_interacting = false
		ide.ac_popup_dragging    = false
		ide.ac_popup_min         = {}
		ide.ac_popup_max         = {}
	}

	if input_active {
		ct_pub_rev := autocomplete_pub_revision()
		_, _, _, ct_cat_gen := engine.proc_catalog_stats()
		ct_hit := ide.call_tip_cache_valid &&
		          ide.call_tip_cache_hash == ide.cache_hash &&
		          ide.call_tip_cache_cpos == ide.cursor_pos &&
		          ide.call_tip_cache_ov == ide.call_tip_overload_idx &&
		          ide.call_tip_cache_pub_rev == ct_pub_rev &&
		          ide.call_tip_cache_cat_gen == ct_cat_gen
		if !ct_hit {
			_clear_ide_call_tip_cache(ide)
			tip_tmp, has_tmp := extract_call_tip_info(src_now, ide.cursor_pos, context.temp_allocator, ide.call_tip_overload_idx, is_scoped_body ? "" : active_file)
			if has_tmp {
				prev_ct_a := context.allocator
				context.allocator = runtime.default_allocator()
				ct_p := make([]string, len(tip_tmp.params))
				for pr, pi in tip_tmp.params do ct_p[pi] = strings.clone(pr)
				ct_o := make([]string, len(tip_tmp.overloads))
				for ov, oi in tip_tmp.overloads do ct_o[oi] = strings.clone(ov)
				ide.call_tip_cache_tip = Call_Tip_Info{
					callee          = strings.clone(tip_tmp.callee),
					receiver        = strings.clone(tip_tmp.receiver),
					signature       = strings.clone(tip_tmp.signature),
					params          = ct_p,
					active_param    = tip_tmp.active_param,
					overloads       = ct_o,
					active_overload = tip_tmp.active_overload,
				}
				context.allocator = prev_ct_a
			}
			ide.call_tip_cache_valid   = true
			ide.call_tip_cache_hash    = ide.cache_hash
			ide.call_tip_cache_cpos    = ide.cursor_pos
			ide.call_tip_cache_ov      = ide.call_tip_overload_idx
			ide.call_tip_cache_pub_rev = ct_pub_rev
			ide.call_tip_cache_cat_gen = ct_cat_gen
			ide.call_tip_cache_has     = has_tmp
		}
		if ide.call_tip_cache_has {
			tip := ide.call_tip_cache_tip
			if len(tip.overloads) > 1 && io.KeyAlt && !io.KeyCtrl {
				if im.IsKeyPressed(.UpArrow, false) {
					ide.call_tip_overload_idx -= 1
					ide.call_tip_cache_valid = false
				} else if im.IsKeyPressed(.DownArrow, false) {
					ide.call_tip_overload_idx += 1
					ide.call_tip_cache_valid = false
				}
			}
			prefer_above := !ac_active_drawn || !ac_placed_above
			_draw_call_tip_pill(caret_screen_pos.x, caret_top_y, caret_bottom_y, prefer_above, tip)
		}
	}

	return edited
}

@(private = "file")
_draw_wavy_squiggle :: proc(dl: ^im.DrawList, x0, x1, baseline_y: f32, col: u32, zoom: f32 = 1.0) {
	step    := max(f32(3.0) * zoom, 2.5)
	amp     := max(f32(1.8) * zoom, 1.4)
	span_x1 := max(x1, x0 + step * 2.0)
	x       := x0
	dir     := f32(1.0)
	im.DrawList_PathLineTo(dl, {x, baseline_y})
	for x < span_x1 {
		next_x := min(x + step, span_x1)
		frac   := (next_x - x) / step
		im.DrawList_PathLineTo(dl, {next_x, baseline_y + dir * amp * frac})
		x   = next_x
		dir = -dir
	}
	im.DrawList_PathStroke(dl, col, max(f32(1.25) * zoom, 1.1))
}

@(private = "file")
_studio_monitor_bounds :: proc(anchor: im.Vec2) -> (pos: im.Vec2, size: im.Vec2) {
	pio := im.GetPlatformIO()
	if pio != nil && pio.Monitors.Data != nil && pio.Monitors.Size > 0 {
		mons := (cast([^]im.PlatformMonitor)pio.Monitors.Data)[:pio.Monitors.Size]
		for m in mons {
			if anchor.x >= m.MainPos.x && anchor.x < m.MainPos.x + m.MainSize.x &&
			   anchor.y >= m.MainPos.y && anchor.y < m.MainPos.y + m.MainSize.y {
				if m.WorkSize.x > 0 && m.WorkSize.y > 0 do return m.WorkPos, m.WorkSize
				return m.MainPos, m.MainSize
			}
		}
	}
	vp := im.GetWindowViewport()
	if vp == nil do vp = im.GetMainViewport()
	if vp.WorkSize.x > 0 && vp.WorkSize.y > 0 do return vp.WorkPos, vp.WorkSize
	return vp.Pos, vp.Size
}

@(private = "file")
_studio_pinned_viewport_bounds :: proc(anchor: im.Vec2) -> (pos: im.Vec2, size: im.Vec2) {
	mon_pos, mon_size := _studio_monitor_bounds(anchor)
	vp := im.GetWindowViewport()
	if vp == nil do vp = im.GetMainViewport()
	if vp != nil && vp.Size.x > 64.0 && vp.Size.y > 64.0 {
		// Popup is pinned to `vp` via `pin_tooltip_to_current_viewport()`, so intersect `vp` with monitor
		// work area to guarantee bottom-docked panels & secondary windows ALWAYS flip above caret!
		x0 := max(mon_pos.x, vp.Pos.x)
		y0 := max(mon_pos.y, vp.Pos.y)
		x1 := min(mon_pos.x + mon_size.x, vp.Pos.x + vp.Size.x)
		y1 := min(mon_pos.y + mon_size.y, vp.Pos.y + vp.Size.y)
		if x1 - x0 > 64.0 && y1 - y0 > 64.0 {
			return {x0, y0}, {x1 - x0, y1 - y0}
		}
		return vp.Pos, vp.Size
	}
	return mon_pos, mon_size
}

// Pure geometry helper for autocomplete popup placement + height clamping inside host viewport bounds:
// guarantees ZERO overlap with `[line_top_y, line_bottom_y]` AND ZERO overflow outside `[bounds_pos, bounds_pos + bounds_size]`!
compute_autocomplete_popup_layout :: proc(
	caret_x, line_top_y, line_bottom_y: f32,
	pop_w, pop_h:                       f32,
	bounds_pos, bounds_size:            im.Vec2,
) -> (pos: im.Vec2, clamped_h: f32, placed_above: bool) {
	pad :: f32(8.0)
	gap :: f32(4.0)
	max_x := bounds_pos.x + bounds_size.x - pop_w - pad
	pos.x = clamp(caret_x, bounds_pos.x + pad, max(bounds_pos.x + pad, max_x))

	top_lim   := bounds_pos.y + pad
	bot_lim   := bounds_pos.y + bounds_size.y - pad
	avail_bel := max(bot_lim - (line_bottom_y + gap), 0.0)
	avail_abv := max((line_top_y - gap) - top_lim, 0.0)

	if pop_h <= avail_bel {
		clamped_h    = pop_h
		pos.y        = line_bottom_y + gap
		placed_above = false
	} else if pop_h <= avail_abv {
		clamped_h    = pop_h
		pos.y        = line_top_y - gap - clamped_h
		placed_above = true
	} else if avail_abv >= avail_bel {
		clamped_h    = min(pop_h, avail_abv)
		pos.y        = max(top_lim, line_top_y - gap - clamped_h)
		placed_above = true
	} else {
		clamped_h    = min(pop_h, avail_bel)
		pos.y        = line_bottom_y + gap
		placed_above = false
	}
	return pos, clamped_h, placed_above
}

// Backwards-compatible wrapper returning `(pos, placed_above)` for callers with a pre-sized popup.
compute_autocomplete_popup_rect :: proc(
	caret_x, line_top_y, line_bottom_y: f32,
	pop_w, pop_h:                       f32,
	bounds_pos, bounds_size:            im.Vec2,
) -> (pos: im.Vec2, placed_above: bool) {
	p, _, abv := compute_autocomplete_popup_layout(caret_x, line_top_y, line_bottom_y, pop_w, pop_h, bounds_pos, bounds_size)
	return p, abv
}

@(private = "file")
_draw_call_tip_pill :: proc(caret_x, line_top_y, line_bottom_y: f32, prefer_above: bool, tip: Call_Tip_Info) {
	pop_scale := clamp(_studio_zoom_val(), 1.0, 1.35)
	im.PushFontFloat(nil, im.GetStyle().FontSizeBase * pop_scale)
	defer im.PopFont()

	p  := thm.palette()
	st := thm.studio_tokens()
	mon_pos, mon_size := _studio_pinned_viewport_bounds({caret_x, line_top_y})
	tip_h := im.GetTextLineHeight() + 10.0
	max_x := max(mon_pos.x + 12.0, mon_pos.x + mon_size.x - 380.0 * pop_scale)
	pos_y := prefer_above ? (line_top_y - tip_h - 4.0) : (line_bottom_y + 4.0)
	if prefer_above && pos_y < mon_pos.y + 12.0 {
		pos_y = min(line_bottom_y + 4.0, mon_pos.y + mon_size.y - tip_h - 12.0)
	} else if !prefer_above && pos_y + tip_h > mon_pos.y + mon_size.y - 12.0 {
		pos_y = max(mon_pos.y + 12.0, line_top_y - tip_h - 4.0)
	}
	pos := im.Vec2{
		clamp(caret_x, mon_pos.x + 12.0, max_x),
		pos_y,
	}

	im.SetNextWindowPos(pos, .Always)
	im.PushStyleColorImVec4(.WindowBg, p.bg_popup)
	im.PushStyleColorImVec4(.Border, thm.with_alpha(p.accent, 0.72))
	im.PushStyleVar(.WindowBorderSize, 1.1)
	im.PushStyleVar(.WindowRounding, 5.0)
	im.PushStyleVarImVec2(.WindowPadding, {8, 4})

	// NOTE: Never pass internal `WindowFlag.Tooltip` (bit 25) to `im.Begin()` — Dear ImGui asserts `IM_ASSERT` (`SIGABRT`)!
	widgets.pin_tooltip_to_current_viewport()
	im.SetNextWindowBgAlpha(0.96)
	flags: im.WindowFlags = {.NoTitleBar, .NoResize, .NoMove, .NoSavedSettings, .NoFocusOnAppearing, .NoMouseInputs, .NoNavInputs, .NoNavFocus, .NoDocking, .AlwaysAutoResize}
	if im.Begin("##mh_odin_call_tip", nil, flags) {
		if tip.receiver != "" {
			im.TextColored(st.sig_call_fg, "%s", fmt.ctprintf("%s.%s(", tip.receiver, tip.callee))
		} else {
			im.TextColored(st.sig_call_fg, "%s", fmt.ctprintf("%s(", tip.callee))
		}
		for param, pi in tip.params {
			if pi > 0 {
				im.SameLine(0, 0)
				im.TextDisabled(", ")
			}
			im.SameLine(0, 0)
			if pi == tip.active_param {
				im.TextColored(st.sig_active_param_fg, "%s", fmt.ctprintf("[%s]", param))
			} else {
				im.TextColored(p.text_primary, "%s", fmt.ctprintf("%s", param))
			}
		}
		im.SameLine(0, 0)
		im.TextColored(st.sig_call_fg, ")")
		if ret_idx := strings.index(tip.signature, "->"); ret_idx >= 0 {
			im.SameLine(0, 6)
			im.TextColored(thm.with_alpha(st.sig_return_fg, 0.72), "%s", fmt.ctprintf("%s", tip.signature[ret_idx:]))
		}
		if len(tip.overloads) > 1 {
			im.SameLine(0, 8)
			widgets.text_disabledf("(%d/%d Alt+Up/Dn)", tip.active_overload + 1, len(tip.overloads))
		}
	}
	im.End()
	im.PopStyleVar(3)
	im.PopStyleColor(2)
}

@(private = "file")
_draw_smart_hover_card :: proc(
	hover_key:   u64,
	card:        Hover_Card_Info,
	cb_hint:     string,
	live_val:    string,
	unsafe_warn: cstring,
) {
	if im.IsMouseDown(.Left) do return
	if !widgets.tooltip_idle_hover_ready(hover_key) do return

	p  := thm.palette()
	st := thm.studio_tokens()
	widgets.pin_tooltip_to_current_viewport()
	if !im.BeginTooltip() do return
	defer im.EndTooltip()
	im.PushTextWrapPos(im.GetFontSize() * 34.0)
	defer im.PopTextWrapPos()

	if card.kind == .Call_Argument {
		// Compact, calm JetBrains Expected-vs-Actual line:
		//   `param: ExpectedType`   <-   `actual_expr (ActualType)`
		im.TextColored(st.sig_active_param_fg, "%s", fmt.ctprintf("%s", card.param_name))
		if card.expected_type != "" {
			im.SameLine(0, 0)
			im.TextColored(thm.with_alpha(p.text_muted, 0.80), ": ")
			im.SameLine(0, 0)
			im.TextColored(st.sig_call_fg, "%s", fmt.ctprintf("%s", card.expected_type))
		}
		im.SameLine(0, 6)
		im.TextColored(thm.with_alpha(p.text_muted, 0.65), "<-")
		im.SameLine(0, 6)
		val_col := card.type_matches ? thm.with_alpha(p.text_primary, 0.92) : p.status_warning
		im.TextColored(val_col, "%s", fmt.ctprintf("%s", card.actual_expr))
		if card.actual_type != "" && card.actual_type != "unknown" {
			im.SameLine(0, 4)
			ty_col := card.type_matches ? thm.with_alpha(p.status_success, 0.80) : p.status_warning
			im.TextColored(ty_col, "%s", fmt.ctprintf("(%s)", card.actual_type))
		}

		// Subtle 2nd caption line: enclosing call + quiet muted return type ONLY when non-void!
		im.TextColored(thm.with_alpha(p.text_muted, 0.68), "%s", fmt.ctprintf("in %s(...)", card.title))
		if card.return_type != "" {
			im.SameLine(0, 8)
			im.TextColored(thm.with_alpha(st.sig_return_fg, 0.70), "%s", fmt.ctprintf("returns %s", card.return_type))
		}
	} else {
		// Procedure or Symbol card: crisp signature, optional quiet muted return line (omitted for void!), concise doc
		im.TextColored(p.text_primary, "%s", fmt.ctprintf("%s", card.title))
		if card.return_type != "" {
			im.TextColored(thm.with_alpha(st.sig_return_fg, 0.72), "%s", fmt.ctprintf("returns %s", card.return_type))
		}
		if card.doc != "" {
			im.Spacing()
			im.TextColored(thm.with_alpha(p.text_muted, 0.88), "%s", fmt.ctprintf("%s", card.doc))
		}
	}

	if cb_hint != "" {
		im.TextColored(thm.with_alpha(p.accent, 0.85), "%s", fmt.ctprintf("%s", cb_hint))
	}
	if live_val != "" {
		im.TextColored(p.status_success, "%s", fmt.ctprintf("[LIVE PLAY] = %s", live_val))
	}
	if unsafe_warn != nil && unsafe_warn != "" {
		im.Separator()
		widgets.text_coloredf(im.Vec4{1.0, 0.34, 0.34, 1.0}, "%s UNSAFE: %s", icons.ICON_MD_WARNING, unsafe_warn)
	}
}
@(private = "file")
_completion_kind_badge :: proc(k: Completion_Kind) -> (icon: cstring, badge: cstring, col: im.Vec4) {
	sk: thm.Studio_Symbol_Kind = .Local_Var
	switch k {
	case .Pin_Ref:   sk = .Pin_Ref
	case .Pin_Copy:  sk = .Pin_Copy
	case .Pin_Out:   sk = .Pin_Out
	case .Field:     sk = .Field
	case .Local_Var: sk = .Local_Var
	case .Hot_API:   sk = .Hot_API
	case .Procedure: sk = .Procedure
	case .Type_Sym:  sk = .Type_Sym
	case .Keyword:   sk = .Keyword
	}
	return thm.studio_symbol_visual(sk)
}

@(private = "file")
_ac_item_tooltip_doc :: proc(item: Autocomplete_Item) -> string {
	pkg_a := ""
	sym_n := item.label
	if dot := strings.index_byte(sym_n, '.'); dot > 0 && dot + 1 < len(sym_n) {
		pkg_a = sym_n[:dot]
		sym_n = sym_n[dot + 1:]
	}
	sym_n = strings.trim_suffix(sym_n, "()")
	sym_n = strings.trim_suffix(sym_n, "(")
	if item.kind == .Hot_API && pkg_a == "" {
		pkg_a = "hot"
	}
	if item.kind == .Hot_API || item.kind == .Procedure {
		if ent, ok := engine.proc_catalog_find_entry(pkg_a, sym_n, context.temp_allocator); ok {
			if ent.doc != "" {
				return fmt.tprintf("%s\n[%s:%d]\n\n%s", ent.sig, ent.rel_file, ent.line, ent.doc)
			}
			return fmt.tprintf("%s\n[%s:%d]", ent.sig, ent.rel_file, ent.line)
		}
	} else if item.kind == .Type_Sym {
		if tdoc := engine.proc_catalog_format_type_doc(sym_n, context.temp_allocator); tdoc != "" {
			return tdoc
		}
	}
	if item.detail != "" {
		return fmt.tprintf("%s — %s", item.label, item.detail)
	}
	return ""
}

@(private = "file")
_draw_autocomplete_popup :: proc(caret_x, line_top_y, line_bottom_y: f32, items: []Autocomplete_Item, ide: ^_Surface_IDE_State) -> (placed_above: bool) {
	pop_scale := clamp(_studio_zoom_val(), 1.0, 1.35)
	im.PushFontFloat(nil, im.GetStyle().FontSizeBase * pop_scale)
	defer im.PopFont()

	p  := thm.palette()
	mon_pos, mon_size := _studio_pinned_viewport_bounds({caret_x, line_bottom_y})

	pop_w := min(f32(460.0) * pop_scale, max(mon_size.x - 16.0, f32(220.0)))
	row_h := im.GetTextLineHeightWithSpacing() + 4.0 * pop_scale
	desired_h := min(f32(len(items)) * row_h + row_h + 18.0, 310.0 * pop_scale)

	pos, pop_h, flipped_above := compute_autocomplete_popup_layout(caret_x, line_top_y, line_bottom_y, pop_w, desired_h, mon_pos, mon_size)
	pop_h = max(pop_h, row_h * 1.5)
	placed_above = flipped_above
	ide.ac_popup_min = {pos.x, pos.y}
	ide.ac_popup_max = {pos.x + pop_w, pos.y + pop_h}

	im.SetNextWindowPos(pos, .Always)
	im.SetNextWindowSize({pop_w, pop_h}, .Always)
	im.PushStyleColorImVec4(.WindowBg, p.bg_popup)
	im.PushStyleColorImVec4(.Border, thm.with_alpha(p.accent, 0.65))
	im.PushStyleVar(.WindowBorderSize, 1.2)
	im.PushStyleVar(.WindowRounding, 6.0)

	// NOTE: Never pass internal `WindowFlag.Tooltip` (bit 25) to `im.Begin()` — Dear ImGui asserts `IM_ASSERT` (`SIGABRT`)!
	widgets.pin_tooltip_to_current_viewport()
	im.SetNextWindowBgAlpha(0.98)
	flags: im.WindowFlags = {.NoTitleBar, .NoResize, .NoMove, .NoSavedSettings, .NoFocusOnAppearing, .NoNavInputs, .NoNavFocus, .NoDocking}
	if im.Begin("##mh_odin_ac_popup", nil, flags) {
		hov := im.IsWindowHovered(im.HoveredFlags_RootAndChildWindows | im.HoveredFlags_AllowWhenBlockedByActiveItem)
		if im.IsMouseClicked(.Left) && hov {
			ide.ac_popup_dragging = true
		}
		if !im.IsMouseDown(.Left) {
			ide.ac_popup_dragging = false
		}
		ide.ac_popup_interacting = hov || ide.ac_popup_dragging || im.IsWindowFocused(im.FocusedFlags_RootAndChildWindows)

		nav_scroll := ide.ac_nav_moved
		ide.ac_nav_moved = false
		widgets.focus_list_begin()
		next_ac_hov := -1
		for item, idx in items {
			is_sel := idx == ide.ac_selected_idx
			ic, badge, bcol := _completion_kind_badge(item.kind)

			row_res := widgets.focus_list_row(widgets.Focus_List_Row_Opts{
				id           = fmt.ctprintf("##ac_it_%d", idx),
				label        = item.label,
				icon         = ic,
				badge_text   = string(badge),
				badge_color  = bcol,
				subtitle     = item.detail,
				accent_color = bcol,
				selected     = is_sel,
				row_height   = row_h,
				scroll_into  = nav_scroll,
				compact      = true,
				tooltip_doc  = (idx == ide.ac_hovered_idx) ? _ac_item_tooltip_doc(item) : "",
			})
			if row_res.hovered {
				next_ac_hov = idx
			}
			if row_res.clicked {
				ide.ac_selected_idx     = idx
				if ide.ac_replace_end < ide.ac_replace_start {
					ide.ac_replace_end = ide.ac_cache_valid ? ide.ac_cache_cpos : ide.cursor_pos
				}
				safe_ins := widgets.utf8_safe_prefix(item.insert_text, len(ide.ac_accept_text) - 1)
				n_ins := len(safe_ins)
				if n_ins > 0 do copy(ide.ac_accept_text[:n_ins], safe_ins)
				ide.ac_accept_text[n_ins] = 0
				ide.ac_accept_len       = n_ins
				if item.auto_import_pkg != "" {
					safe_a := widgets.utf8_safe_prefix(item.auto_import_pkg, len(ide.ac_accept_auto_import) - 1)
					na := len(safe_a)
					if na > 0 do copy(ide.ac_accept_auto_import[:na], safe_a)
					ide.ac_accept_auto_import[na] = 0
				} else {
					ide.ac_accept_auto_import[0] = 0
				}
				if item.append_decl != "" {
					safe_d := widgets.utf8_safe_prefix(item.append_decl, len(ide.ac_accept_append_decl) - 1)
					nd := len(safe_d)
					if nd > 0 do copy(ide.ac_accept_append_decl[:nd], safe_d)
					ide.ac_accept_append_decl[nd] = 0
				} else {
					ide.ac_accept_append_decl[0] = 0
				}
				ide.ac_pending_accept = true
				ide.ac_refocus_input  = true
			}
		}
		ide.ac_hovered_idx = next_ac_hov
		widgets.focus_list_end()
		im.Separator()
		im.TextDisabled("Tab: Accept   Up/Down + Enter: Select   Esc: Dismiss")
	}
	im.End()
	im.PopStyleVar(2)
	im.PopStyleColor(2)
	return placed_above
}
