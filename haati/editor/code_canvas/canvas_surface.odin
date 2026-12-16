package code_canvas

// =============================================================================
// REUSABLE STANDALONE CODE CANVAS WIDGET (`canvas_surface.odin`)
// =============================================================================
// Self-contained ImGui DrawList code editor widget built on the Piece Table
// `Canvas`, `Fold_Map`, and pluggable `Language_Profile` (GLSL, Odin, Plain).
// Powers Shader Studio V2 (`.shader.glsl`) and any other embedded code pane
// without duplicating input handling, selection rendering, gutter folding,
// diagnostic squiggles, or IME plumbing!

import "core:fmt"
import "core:math"
import "core:strings"
import "haati:editor/icons"
import thm "haati:editor/theme"
import "haati:editor/widgets"
import im "haati:external/odin-imgui"

Canvas_Diag_Severity :: enum u8 {
	Error   = 0,
	Warning = 1,
	Info    = 2,
}

Canvas_Diagnostic :: struct {
	line:     int, // 1-based line
	col:      int, // 1-based column (0 = whole line)
	length:   int, // highlight length in bytes (0 = to EOL)
	severity: Canvas_Diag_Severity,
	message:  string,
}

Canvas_View_Config :: struct {
	profile:           Language_Profile,
	read_only:         bool,
	font_size:         f32,  // 0 = default mono font size
	show_line_numbers: bool, // default true via `canvas_view_config_default`
	show_fold_gutter:  bool, // default true
	pad_x:             f32,
	pad_y:             f32,
}

Canvas_Overlays :: struct {
	diagnostics: []Canvas_Diagnostic,
	flash_line:  int, // 1-based line to subtly highlight (0 = none)
}

Canvas_Draw_Result :: struct {
	edited:        bool,
	focused:       bool,
	was_undo_redo: bool,
	save_pressed:  bool, // Ctrl+S while focused
	caret_line:    int,
	caret_col:     int,
}

canvas_view_config_default :: proc(profile: Language_Profile) -> Canvas_View_Config {
	return Canvas_View_Config{
		profile           = profile,
		read_only         = false,
		font_size         = 14.0,
		show_line_numbers = true,
		show_fold_gutter  = true,
		pad_x             = 8.0,
		pad_y             = 6.0,
	}
}

@(private = "file")
_surface_word_bounds :: proc(src: string, off: int) -> (int, int) {
	is_w :: #force_inline proc(b: byte) -> bool {
		return (b >= 'a' && b <= 'z') || (b >= 'A' && b <= 'Z') || (b >= '0' && b <= '9') || b == '_' || b >= 0x80
	}
	p := clamp(off, 0, len(src))
	if p >= len(src) || !is_w(src[p]) {
		if p > 0 && is_w(src[p - 1]) do p -= 1
		else do return p, p
	}
	s := p
	for s > 0 && is_w(src[s - 1]) do s -= 1
	e := p + 1
	for e < len(src) && is_w(src[e]) do e += 1
	return s, e
}

@(private = "file")
_draw_squiggle :: proc(dl: ^im.DrawList, x0, x1, y: f32, col_u32: u32) {
	step :: f32(4.0)
	amp  :: f32(1.5)
	x := x0
	up := true
	for x < x1 {
		nx := min(x + step, x1)
		y0 := y + (up ? -amp : amp)
		y1 := y + (up ? amp : -amp)
		im.DrawList_AddLine(dl, {x, y0}, {nx, y1}, col_u32, 1.3)
		x = nx
		up = !up
	}
}

// Draws a complete, virtualized, multi-cursor Piece-Table code editor widget with syntax highlighting,
// folding gutter, diagnostic squiggles, clipboard, undo/redo, and OS IME anchoring.
canvas_draw_surface :: proc(
	c:        ^Canvas,
	id:       cstring,
	size:     im.Vec2,
	cfg:      Canvas_View_Config,
	overlays: Canvas_Overlays = {},
) -> (res: Canvas_Draw_Result) {
	if c == nil do return
	c.read_only = cfg.read_only

	// Keep Fold_Map aligned with the active language profile whenever revision OR profile changes
	total_log := pt_line_count(&c.pt)
	prof_fn := rawptr(cfg.profile.detect_folds)
	if c.fold_rev != c.pt.revision || c.folds.cached_lines != total_log || c.fold_profile_fn != prof_fn {
		c.fold_rev = c.pt.revision
		c.fold_profile_fn = prof_fn
		if cfg.profile.detect_folds != nil {
			regs := cfg.profile.detect_folds(canvas_text(c), context.temp_allocator)
			fold_map_set_regions(&c.folds, regs, total_log)
		} else {
			fold_map_set_regions(&c.folds, nil, total_log)
		}
	}

	p := thm.palette()
	font_px := cfg.font_size > 6.0 ? cfg.font_size : 14.0
	if widgets.mono_font != nil {
		im.PushFontFloat(widgets.mono_font, font_px)
	}
	defer if widgets.mono_font != nil do im.PopFont()

	line_h  := max(im.GetTextLineHeight() + 3.0, 14.0)
	space_w := max(im.CalcTextSize(" ").x, 5.0)
	c.last_line_h = line_h
	c.last_char_w = space_w

	gutter_w: f32 = 0.0
	if cfg.show_line_numbers do gutter_w += max(f32(44.0), space_w * 5.0)
	if cfg.show_fold_gutter  do gutter_w += 18.0
	pad_x := cfg.pad_x > 0 ? cfg.pad_x : 8.0
	pad_y := cfg.pad_y > 0 ? cfg.pad_y : 6.0

	total_vis := max(fold_map_visual_count(&c.folds), 1)

	im.PushStyleColorImVec4(.ChildBg, p.bg_canvas)
	im.PushStyleVarImVec2(.WindowPadding, im.Vec2{0, 0})
	child_open := im.BeginChild(id, size, {.Borders}, {.HorizontalScrollbar})
	im.PopStyleVar()
	im.PopStyleColor()
	defer im.EndChild()
	if !child_open do return

	io := im.GetIO()
	dl := im.GetWindowDrawList()
	now_sec := im.GetTime()

	win_pos  := im.GetWindowPos()
	win_sz   := im.GetWindowSize()
	scroll_y := im.GetScrollY()
	scroll_x := im.GetScrollX()
	c.scroll_y = scroll_y
	c.scroll_x = scroll_x
	c.last_visible_rows = max(int(win_sz.y / line_h), 1)
	content_h := max(f32(total_vis) * line_h + pad_y * 2.0 + line_h * 2.0, win_sz.y)

	// Content-space origin (moves with scroll)
	origin := im.GetCursorScreenPos()
	code_x := origin.x + gutter_w + pad_x

	// Measure max visible line width for horizontal scrollbar
	first_vis := clamp(int(math.floor(max(scroll_y - pad_y, 0.0) / line_h)), 0, total_vis - 1)
	last_vis  := clamp(int(math.ceil((scroll_y + win_sz.y) / line_h)) + 1, first_vis, total_vis - 1)
	max_line_w := max(win_sz.x - gutter_w - pad_x * 2.0, 200.0)
	for vr in first_vis ..= last_vis {
		ln := fold_map_visual_to_logical(&c.folds, vr)
		lt := pt_line_text(&c.pt, ln)
		lw := measure_line_prefix_px(lt, len(lt), c.tab_width, space_w) + 64.0
		if lw > max_line_w do max_line_w = lw
	}
	content_w := gutter_w + pad_x * 2.0 + max_line_w

	// Invisible hit button covering the code surface, clipped right of the pinned gutter when horizontally scrolled
	hit_x0 := max(origin.x + gutter_w, win_pos.x + gutter_w)
	hit_w  := max((origin.x + content_w) - hit_x0, 1.0)
	im.SetCursorScreenPos({hit_x0, origin.y})
	im.InvisibleButton("##cc_surface_hit", {hit_w, content_h})
	btn_hov := im.IsItemHovered() && io.MousePos.x >= win_pos.x + gutter_w
	btn_act := im.IsItemActive()

	win_hov := im.IsWindowHovered()
	in_win  := io.MousePos.x >= win_pos.x && io.MousePos.x <= win_pos.x + win_sz.x &&
	           io.MousePos.y >= win_pos.y && io.MousePos.y <= win_pos.y + win_sz.y
	if btn_hov && im.IsMouseClicked(.Left) {
		c.focused = true
		c.blink_reset_time = now_sec
	} else if im.IsMouseClicked(.Left) && !in_win {
		c.focused = false
	}
	if !im.IsWindowFocused(im.FocusedFlags_RootAndChildWindows) && !in_win && im.IsMouseClicked(.Left) {
		c.focused = false
	}

	prev_prim_pos := len(c.cursors) > 0 ? canvas_primary_cursor(c).pos : -1

	// Mouse hit-testing & drag selection
	drag_cont := c.drag_selecting && (btn_act || im.IsMouseDown(.Left)) && im.IsMouseDragging(.Left, 1.0) && len(c.cursors) > 0
	if btn_hov || drag_cont {
		if btn_hov do im.SetMouseCursor(.TextInput)
		mpos := io.MousePos
		vr := clamp(int(math.floor((mpos.y - origin.y - pad_y) / line_h)), 0, total_vis - 1)
		ln := fold_map_visual_to_logical(&c.folds, vr)
		lt := pt_line_text(&c.pt, ln)
		ls, le := pt_line_bounds(&c.pt, ln)
		bcol := hit_test_line_byte_col(lt, mpos.x - code_x, c.tab_width, space_w)
		hit_off := ls + bcol
		vcol := pt_offset_to_visual_col(&c.pt, hit_off, c.tab_width)

		if btn_hov && im.IsMouseClicked(.Left) {
			if io.KeyAlt {
				append(&c.cursors, Cursor{pos = hit_off, anchor = hit_off, desired_col = vcol})
				cursors_normalize(c)
			} else {
				if (now_sec - c.last_click_time) < 0.35 && abs(hit_off - c.last_click_off) <= 2 {
					c.click_streak += 1
				} else {
					c.click_streak = 1
				}
				c.last_click_time = now_sec
				c.last_click_off  = hit_off
				if c.click_streak == 2 {
					ws, we := _surface_word_bounds(canvas_text(c), hit_off)
					canvas_set_cursor(c, we, ws)
				} else if c.click_streak >= 3 {
					canvas_set_cursor(c, min(le + 1, pt_len(&c.pt)), ls)
				} else if io.KeyShift && len(c.cursors) > 0 {
					pidx := clamp(c.primary_idx, 0, len(c.cursors) - 1)
					c.cursors[pidx].pos = hit_off
					c.cursors[pidx].desired_col = vcol
					cursors_normalize(c)
				} else {
					canvas_set_cursor(c, hit_off)
				}
				c.drag_selecting = true
			}
		} else if drag_cont {
			pidx := clamp(c.primary_idx, 0, len(c.cursors) - 1)
			c.cursors[pidx].pos = hit_off
			c.cursors[pidx].desired_col = vcol
			cursors_normalize(c)
		}
	}
	if !im.IsMouseDown(.Left) do c.drag_selecting = false

	// Keyboard editing ONLY when focused AND this child window owns ImGui focus (never hijack popups!)
	can_capture_keys := c.focused && im.IsWindowFocused(im.FocusedFlags_RootAndChildWindows) && !im.IsPopupOpen("", im.PopupFlags_AnyPopupId | im.PopupFlags_AnyPopupLevel)
	if can_capture_keys {
		ime_pos := im.Vec2{code_x, origin.y + pad_y}
		if len(c.cursors) > 0 {
			prim_i := canvas_primary_cursor(c)
			pln, _ := pt_offset_to_line_col(&c.pt, prim_i.pos)
			pvr := fold_map_logical_to_visual(&c.folds, pln)
			ls_i, _ := pt_line_bounds(&c.pt, pln)
			cx_i := measure_line_prefix_px(pt_line_text(&c.pt, pln), prim_i.pos - ls_i, c.tab_width, space_w)
			ime_pos = {code_x + cx_i, origin.y + pad_y + f32(pvr) * line_h}
		}
		canvas_activate_text_input(ime_pos, line_h)

		ctrl  := io.KeyCtrl
		shift := io.KeyShift
		alt   := io.KeyAlt

		if ctrl && !alt {
			cur_frame := im.GetFrameCount()
			if im.IsKeyPressed(.S, false) do res.save_pressed = true
			if shift && im.IsKeyPressed(.L, false) && !c.read_only do _ = canvas_add_all_occurrences(c)
			if cur_frame != c.last_undo_redo_frame && im.IsKeyPressed(.Z, true) {
				if (shift ? canvas_redo(c) : canvas_undo(c)) {
					c.last_undo_redo_frame = cur_frame
					res.edited = true
					res.was_undo_redo = true
				}
			}
			if cur_frame != c.last_undo_redo_frame && im.IsKeyPressed(.Y, true) {
				if canvas_redo(c) {
					c.last_undo_redo_frame = cur_frame
					res.edited = true
					res.was_undo_redo = true
				}
			}
			if im.IsKeyPressed(.A, false) do canvas_select_all(c)
			if im.IsKeyPressed(.C, false) {
				if txt := canvas_copy(c, context.temp_allocator); txt != "" {
					im.SetClipboardText(fmt.ctprintf("%s", txt))
				}
			}
			if im.IsKeyPressed(.X, false) && !c.read_only {
				if txt := canvas_cut(c, now_sec, context.temp_allocator); txt != "" {
					im.SetClipboardText(fmt.ctprintf("%s", txt))
					res.edited = true
				}
			}
			if im.IsKeyPressed(.V, false) && !c.read_only {
				if raw := im.GetClipboardText(); raw != nil {
					if canvas_paste(c, string(raw), now_sec) do res.edited = true
				}
			}
			if im.IsKeyPressed(.Slash, false) && !c.read_only {
				if canvas_toggle_line_comment(c, now_sec) do res.edited = true
			}
			if im.IsKeyPressed(.D, false) && !c.read_only {
				if canvas_duplicate_lines(c, now_sec) do res.edited = true
			}
			if im.IsKeyPressed(.Home, false) do canvas_move_cursors(c, .Doc_Start, false, shift)
			if im.IsKeyPressed(.End, false)  do canvas_move_cursors(c, .Doc_End, false, shift)
		}
		if alt && !ctrl {
			if im.IsKeyPressed(.UpArrow, true) && !c.read_only   { if canvas_move_lines(c, -1, now_sec) do res.edited = true }
			if im.IsKeyPressed(.DownArrow, true) && !c.read_only { if canvas_move_lines(c, +1, now_sec) do res.edited = true }
			if im.IsKeyPressed(.J, false)                        { _ = canvas_add_next_occurrence(c) }
		}
		if im.IsKeyPressed(.Escape, false) && len(c.cursors) > 1 {
			prim_esc := canvas_primary_cursor(c)
			clear(&c.cursors)
			append(&c.cursors, prim_esc)
			c.primary_idx = 0
		}
		if !alt {
			if im.IsKeyPressed(.LeftArrow, true)  do canvas_move_cursors(c, .Left, ctrl, shift)
			if im.IsKeyPressed(.RightArrow, true) do canvas_move_cursors(c, .Right, ctrl, shift)
			if !ctrl {
				if im.IsKeyPressed(.UpArrow, true)   do canvas_move_cursors(c, .Up, false, shift)
				if im.IsKeyPressed(.DownArrow, true) do canvas_move_cursors(c, .Down, false, shift)
				if im.IsKeyPressed(.Home, true)      do canvas_move_cursors(c, .Line_Home, false, shift)
				if im.IsKeyPressed(.End, true)       do canvas_move_cursors(c, .Line_End, false, shift)
				if im.IsKeyPressed(.PageUp, true)    do canvas_move_cursors(c, .Page_Up, false, shift)
				if im.IsKeyPressed(.PageDown, true)  do canvas_move_cursors(c, .Page_Down, false, shift)
			}
		}
		if !c.read_only {
			if im.IsKeyPressed(.Backspace, true) { if canvas_backspace(c, ctrl, now_sec) do res.edited = true }
			if im.IsKeyPressed(.Delete, true)    { if canvas_delete_forward(c, ctrl, now_sec) do res.edited = true }
			if im.IsKeyPressed(.Enter, true) || im.IsKeyPressed(.KeypadEnter, true) {
				if canvas_enter(c, now_sec) do res.edited = true
			}
			if im.IsKeyPressed(.Tab, true) { if canvas_tab(c, shift, now_sec) do res.edited = true }
			allow_chars := (!ctrl && !alt) || (ctrl && alt)
			if allow_chars && io.InputQueueCharacters.Size > 0 && io.InputQueueCharacters.Data != nil {
				sb := strings.builder_make(0, 16, context.temp_allocator)
				q_data := ([^]u16)(io.InputQueueCharacters.Data)
				q_len  := int(io.InputQueueCharacters.Size)
				for qi := 0; qi < q_len; qi += 1 {
					cu := q_data[qi]
					r: rune
					if cu >= 0xD800 && cu <= 0xDBFF && qi + 1 < q_len {
						lo := q_data[qi + 1]
						if lo >= 0xDC00 && lo <= 0xDFFF {
							r = rune(0x10000 + ((u32(cu - 0xD800) << 10) | u32(lo - 0xDC00)))
							qi += 1
						} else do continue
					} else if cu >= 0xDC00 && cu <= 0xDFFF {
						continue
					} else {
						r = rune(cu)
					}
					if r >= 0x20 && r != 0x7F do strings.write_rune(&sb, r)
				}
				if typed := strings.to_string(sb); len(typed) > 0 {
					if canvas_insert_text(c, typed, now_sec, false) do res.edited = true
				}
			}
		}
	}

	if res.edited {
		total_log = pt_line_count(&c.pt)
		if cfg.profile.detect_folds != nil {
			regs := cfg.profile.detect_folds(canvas_text(c), context.temp_allocator)
			fold_map_set_regions(&c.folds, regs, total_log)
		} else {
			fold_map_rebuild(&c.folds, total_log)
		}
		c.fold_rev = c.pt.revision
		total_vis = max(fold_map_visual_count(&c.folds), 1)
		first_vis = clamp(first_vis, 0, total_vis - 1)
		last_vis  = clamp(last_vis, first_vis, total_vis - 1)
	}

	prim := canvas_primary_cursor(c)
	if len(c.cursors) > 0 && (res.edited || prim.pos != prev_prim_pos) {
		c.blink_reset_time = now_sec
		// Auto-expand any collapsed fold region hiding a cursor after move/edit
		for cur in c.cursors {
			cln, _ := pt_offset_to_line_col(&c.pt, cur.pos)
			if fold_map_expand_line(&c.folds, cln, total_log) {
				total_vis = max(fold_map_visual_count(&c.folds), 1)
				first_vis = clamp(first_vis, 0, total_vis - 1)
				last_vis  = clamp(last_vis, first_vis, total_vis - 1)
			}
		}
	}
	prim_ln, prim_col := pt_offset_to_line_col(&c.pt, prim.pos)
	res.caret_line = prim_ln
	res.caret_col  = prim_col + 1
	res.focused    = can_capture_keys

	// Scroll to keep caret visible (vertical + horizontal) when requested
	if c.ensure_caret_vis {
		c.ensure_caret_vis = false
		pvr := fold_map_logical_to_visual(&c.folds, prim_ln)
		ty := pad_y + f32(pvr) * line_h
		if ty < scroll_y + line_h {
			im.SetScrollY(max(ty - line_h * 2.0, 0.0))
		} else if ty + line_h > scroll_y + win_sz.y - line_h {
			im.SetScrollY(max(ty - win_sz.y + line_h * 3.0, 0.0))
		}
		ls_c, _ := pt_line_bounds(&c.pt, prim_ln)
		tx := pad_x + measure_line_prefix_px(pt_line_text(&c.pt, prim_ln), prim.pos - ls_c, c.tab_width, space_w)
		view_code_w := max(win_sz.x - gutter_w, 40.0)
		if tx < scroll_x + space_w * 2.0 {
			im.SetScrollX(max(tx - space_w * 4.0, 0.0))
		} else if tx > scroll_x + view_code_w - space_w * 4.0 {
			im.SetScrollX(max(tx - view_code_w + space_w * 8.0, 0.0))
		}
	}

	// Active line highlight & flash line highlight
	if c.focused {
		pvr := fold_map_logical_to_visual(&c.folds, prim_ln)
		if pvr >= first_vis && pvr <= last_vis {
			ly := origin.y + pad_y + f32(pvr) * line_h
			im.DrawList_AddRectFilled(dl, {win_pos.x + gutter_w, ly}, {win_pos.x + win_sz.x, ly + line_h}, im.GetColorU32ImVec4(thm.with_alpha(p.text_primary, 0.05)))
		}
	}
	if overlays.flash_line > 0 {
		fvr := fold_map_logical_to_visual(&c.folds, overlays.flash_line)
		if fvr >= first_vis && fvr <= last_vis {
			ly := origin.y + pad_y + f32(fvr) * line_h
			im.DrawList_AddRectFilled(dl, {win_pos.x + gutter_w, ly}, {win_pos.x + win_sz.x, ly + line_h}, im.GetColorU32ImVec4(thm.with_alpha(p.accent, 0.16)))
		}
	}

	// Selection highlights across all cursors
	sel_u32 := im.GetColorU32ImVec4(thm.with_alpha(p.accent, 0.28))
	for cur in c.cursors {
		slo, shi := cursor_sel_range(cur)
		if shi <= slo do continue
		l1, _ := pt_offset_to_line_col(&c.pt, slo)
		l2, _ := pt_offset_to_line_col(&c.pt, shi)
		v1 := max(fold_map_logical_to_visual(&c.folds, l1), first_vis)
		v2 := min(fold_map_logical_to_visual(&c.folds, l2), last_vis)
		if v1 <= v2 do for vr in v1 ..= v2 {
			ln := fold_map_visual_to_logical(&c.folds, vr)
			if ln < l1 || ln > l2 do continue
			ls, le := pt_line_bounds(&c.pt, ln)
			lt := pt_line_text(&c.pt, ln)
			sx0 := measure_line_prefix_px(lt, max(slo - ls, 0), c.tab_width, space_w)
			sx1 := measure_line_prefix_px(lt, min(shi - ls, len(lt)), c.tab_width, space_w)
			if shi > le do sx1 += space_w * 0.65
			ly := origin.y + pad_y + f32(vr) * line_h
			im.DrawList_AddRectFilled(dl, {code_x + sx0, ly}, {code_x + sx1, ly + line_h}, sel_u32, 2.0)
		}
	}

	// Tokenize visible line span using the Language_Profile
	lo_log := fold_map_visual_to_logical(&c.folds, first_vis)
	hi_log := fold_map_visual_to_logical(&c.folds, last_vis)
	spans := make([dynamic]Syntax_Span, 0, 128, context.temp_allocator)
	if cfg.profile.tokenize_lines != nil {
		cfg.profile.tokenize_lines(canvas_text(c), lo_log, hi_log, &spans)
	}

	// Render visible lines with syntax colors + fold badges + diagnostic squiggles
	plain_u32 := im.GetColorU32ImVec4(thm.studio_syntax_color(.Plain, &p))
	sp_idx := 0
	for vr in first_vis ..= last_vis {
		ln := fold_map_visual_to_logical(&c.folds, vr)
		lt := pt_line_text(&c.pt, ln)
		ly := origin.y + pad_y + f32(vr) * line_h

		for sp_idx < len(spans) && spans[sp_idx].line < ln {
			sp_idx += 1
		}
		cur_x: f32 = 0.0
		vis_col := 0
		byte_pos := 0
		for sp_idx < len(spans) && spans[sp_idx].line == ln {
			sp := spans[sp_idx]
			sp_idx += 1
			cs := clamp(sp.col_start, byte_pos, len(lt))
			ce := clamp(sp.col_end, cs, len(lt))
			if cs > byte_pos {
				draw_tab_expanded_text(dl, lt[byte_pos:cs], code_x, ly + 1.0, &cur_x, &vis_col, c.tab_width, space_w, plain_u32)
			}
			if ce > cs {
				col_u32 := im.GetColorU32ImVec4(thm.studio_syntax_color(sp.role, &p))
				draw_tab_expanded_text(dl, lt[cs:ce], code_x, ly + 1.0, &cur_x, &vis_col, c.tab_width, space_w, col_u32)
			}
			byte_pos = ce
		}
		if byte_pos < len(lt) {
			draw_tab_expanded_text(dl, lt[byte_pos:], code_x, ly + 1.0, &cur_x, &vis_col, c.tab_width, space_w, plain_u32)
		}

		// Fold collapsed badge
		if fidx, has_f := c.folds.fold_by_start[ln]; has_f && fidx >= 0 && fidx < len(c.folds.regions) {
			fr := c.folds.regions[fidx]
			if fr.collapsed {
				bx := code_x + cur_x + 8.0
				badge := fmt.ctprintf(" %s ", fr.placeholder != "" ? fr.placeholder : "...")
				bsz := im.CalcTextSize(badge)
				im.DrawList_AddRectFilled(dl, {bx, ly + 1.0}, {bx + bsz.x + 4.0, ly + line_h - 1.0}, im.GetColorU32ImVec4(thm.with_alpha(p.accent, 0.20)), 3.0)
				im.DrawList_AddText(dl, {bx + 2.0, ly + 1.0}, im.GetColorU32ImVec4(p.accent), badge)
			}
		}

		// Diagnostic squiggles on this line
		for d in overlays.diagnostics {
			if d.line != ln do continue
			dc := p.status_error if d.severity == .Error else (p.status_warning if d.severity == .Warning else p.accent)
			s0 := d.col > 0 ? clamp(d.col - 1, 0, len(lt)) : 0
			s1 := d.length > 0 ? clamp(s0 + d.length, s0 + 1, len(lt)) : len(lt)
			if s1 <= s0 do s1 = len(lt)
			sx0 := code_x + measure_line_prefix_px(lt, s0, c.tab_width, space_w)
			sx1 := max(code_x + measure_line_prefix_px(lt, s1, c.tab_width, space_w), sx0 + space_w * 2.0)
			_draw_squiggle(dl, sx0, sx1, ly + line_h - 2.0, im.GetColorU32ImVec4(dc))
		}
	}

	// Carets (blinking when idle, solid right after cursor movement/edit)
	if c.focused {
		blink_t := now_sec - c.blink_reset_time
		show_caret := blink_t < 0.5 || (int(blink_t * 2.0) % 2 == 0)
		if show_caret {
			caret_u32 := im.GetColorU32ImVec4(p.accent)
			for cur in c.cursors {
				cln, _ := pt_offset_to_line_col(&c.pt, cur.pos)
				cvr := fold_map_logical_to_visual(&c.folds, cln)
				if cvr < first_vis || cvr > last_vis do continue
				ls, _ := pt_line_bounds(&c.pt, cln)
				cx := code_x + measure_line_prefix_px(pt_line_text(&c.pt, cln), cur.pos - ls, c.tab_width, space_w)
				cy := origin.y + pad_y + f32(cvr) * line_h
				im.DrawList_AddRectFilled(dl, {cx, cy}, {cx + 1.8, cy + line_h}, caret_u32)
			}
		}
	}

	// Pinned left gutter (always stays fixed on left edge during horizontal scroll)
	if gutter_w > 0.0 {
		gx0 := win_pos.x
		gx1 := win_pos.x + gutter_w
		im.DrawList_AddRectFilled(dl, {gx0, win_pos.y}, {gx1, win_pos.y + win_sz.y}, im.GetColorU32ImVec4(p.bg_panel))
		im.DrawList_AddLine(dl, {gx1, win_pos.y}, {gx1, win_pos.y + win_sz.y}, im.GetColorU32ImVec4(p.border_subtle), 1.0)

		for vr in first_vis ..= last_vis {
			ln := fold_map_visual_to_logical(&c.folds, vr)
			ly := origin.y + pad_y + f32(vr) * line_h

			// Diagnostic dot in gutter
			has_err, has_warn := false, false
			err_msg: string
			for d in overlays.diagnostics {
				if d.line != ln do continue
				if d.severity == .Error { has_err = true; err_msg = d.message }
				else if d.severity == .Warning && !has_err { has_warn = true; err_msg = d.message }
			}
			if has_err || has_warn {
				dc := has_err ? p.status_error : p.status_warning
				im.DrawList_AddCircleFilled(dl, {gx0 + 6.0, ly + line_h * 0.5}, 3.2, im.GetColorU32ImVec4(dc))
				if win_hov && io.MousePos.x >= gx0 && io.MousePos.x <= gx1 && io.MousePos.y >= ly && io.MousePos.y < ly + line_h && err_msg != "" {
					if im.BeginTooltip() {
						im.TextUnformatted(fmt.ctprintf("%s", err_msg))
						im.EndTooltip()
					}
				}
			}

			if cfg.show_line_numbers {
				l_col := (c.focused && ln == prim_ln) ? p.text_primary : p.text_muted
				l_txt := fmt.ctprintf("%d", ln)
				l_sz  := im.CalcTextSize(l_txt)
				num_right := gx1 - (cfg.show_fold_gutter ? 20.0 : 6.0)
				im.DrawList_AddText(dl, {num_right - l_sz.x, ly + 1.0}, im.GetColorU32ImVec4(l_col), l_txt)
			}

			if cfg.show_fold_gutter {
				if fidx, has_f := c.folds.fold_by_start[ln]; has_f && fidx >= 0 && fidx < len(c.folds.regions) {
					fr := c.folds.regions[fidx]
					fx := gx1 - 17.0
					ic := fr.collapsed ? cstring(icons.ICON_MD_CHEVRON_RIGHT) : cstring(icons.ICON_MD_EXPAND_MORE)
					hov_f := win_hov && io.MousePos.x >= fx - 2.0 && io.MousePos.x <= gx1 && io.MousePos.y >= ly && io.MousePos.y < ly + line_h
					if hov_f {
						im.DrawList_AddRectFilled(dl, {fx - 2.0, ly + 1.0}, {gx1 - 1.0, ly + line_h - 1.0}, im.GetColorU32ImVec4(thm.with_alpha(p.accent, 0.22)), 3.0)
					}
					icon_font := widgets.base_font != nil ? widgets.base_font : im.GetFont()
					icon_px   := max(line_h * 0.88, 12.0)
					im.DrawList_AddTextImFontPtr(dl, icon_font, icon_px, {fx, ly + (line_h - icon_px) * 0.5}, im.GetColorU32ImVec4(hov_f ? p.text_primary : (fr.collapsed ? p.accent : p.text_muted)), ic)
					if hov_f && im.IsMouseClicked(.Left) {
						_ = fold_map_toggle(&c.folds, ln, total_log)
					}
				}
			}
		}
	}

	return res
}
