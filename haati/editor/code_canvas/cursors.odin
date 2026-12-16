package code_canvas

// =============================================================================
// FIRST-CLASS MULTI-CURSOR & ELECTRIC ODIN EDITING ENGINE (`cursors.odin`)
// =============================================================================
// Every single text operation (typing, auto-pairs, Backspace, Delete, Enter,
// Tab/Shift+Tab multi-line indent/dedent, `Ctrl+/` comment toggle, `Ctrl+D`
// duplicate lines, `Alt+Up/Down` move lines, `Alt+J` add next occurrence with
// offset-0 wrap-around, arrow/word/Home/End/PageUp/Down navigation, Copy/Cut/Paste,
// Undo/Redo) works uniformly across 1..N cursors with live-shifting tabstops!

import "base:runtime"
import "core:slice"
import "core:strings"

Move_Dir :: enum u8 {
	Left = 0,
	Right,
	Up,
	Down,
	Line_Home,
	Line_End,
	Page_Up,
	Page_Down,
	Doc_Start,
	Doc_End,
}

Canvas :: struct {
	allocator:        runtime.Allocator,
	pt:               Piece_Table,
	cursors:          [dynamic]Cursor,
	primary_idx:      int,
	folds:            Fold_Map,
	tabstops:         Tabstop_Session,
	fold_rev:         u64,
	fold_profile_fn:  rawptr,

	// Editor preferences
	read_only:        bool,
	use_tabs:         bool,
	tab_width:        int,
	auto_close_pairs: bool,

	// Scroll & interaction state
	scroll_y:         f32,
	scroll_x:         f32,
	last_line_h:      f32,
	last_char_w:      f32,
	last_visible_rows: int,
	focused:             bool,
	ensure_caret_vis:    bool,
	drag_selecting:      bool,
	drag_move_armed:     bool,
	drag_move_active:    bool,
	drag_move_sel_lo:    int,
	drag_move_sel_hi:    int,
	drag_move_drop_off:  int,
	drag_move_origin_xy: [2]f32,
	last_click_time:     f64,
	last_click_off:      int,
	click_streak:        int,
	blink_reset_time:    f64,
	last_undo_redo_frame: i32,
}

canvas_init :: proc(c: ^Canvas, initial_text: string = "", allocator := context.allocator) {
	if c == nil do return
	c.allocator        = allocator
	c.use_tabs         = true
	c.tab_width        = 4
	c.auto_close_pairs = true
	c.last_line_h      = 18.0
	c.last_char_w      = 8.0
	c.last_visible_rows    = 24
	c.last_undo_redo_frame = -1
	pt_init(&c.pt, initial_text, allocator)
	c.cursors = make([dynamic]Cursor, 0, 8, allocator)
	append(&c.cursors, Cursor{pos = 0, anchor = 0})
	fold_map_init(&c.folds, allocator)
	tabstop_clear(&c.tabstops)
	_canvas_sync_folds(c)
}

canvas_destroy :: proc(c: ^Canvas) {
	if c == nil do return
	pt_destroy(&c.pt)
	delete(c.cursors)
	fold_map_destroy(&c.folds)
	c^ = {}
}

canvas_reset_text :: proc(c: ^Canvas, src: string, keep_cursor: bool = false) {
	if c == nil do return
	old_pos := len(c.cursors) > 0 ? c.cursors[0].pos : 0
	pt_reset(&c.pt, src)
	tabstop_clear(&c.tabstops)
	clear(&c.cursors)
	np := keep_cursor ? pt_clamp_utf8(&c.pt, old_pos) : 0
	append(&c.cursors, Cursor{pos = np, anchor = np})
	c.primary_idx = 0
	c.fold_rev = 0
	_canvas_sync_folds(c)
}

canvas_text :: #force_inline proc(c: ^Canvas) -> string {
	return c != nil ? pt_text(&c.pt) : ""
}

canvas_primary_cursor :: #force_inline proc(c: ^Canvas) -> Cursor {
	if c == nil || len(c.cursors) == 0 do return {}
	idx := clamp(c.primary_idx, 0, len(c.cursors) - 1)
	return c.cursors[idx]
}

canvas_set_cursor :: proc(c: ^Canvas, pos: int, anchor: int = -1) {
	if c == nil do return
	p := pt_clamp_utf8(&c.pt, pos)
	a := anchor >= 0 ? pt_clamp_utf8(&c.pt, anchor) : p
	clear(&c.cursors)
	vcol := pt_offset_to_visual_col(&c.pt, p, c.tab_width)
	append(&c.cursors, Cursor{pos = p, anchor = a, desired_col = vcol})
	c.primary_idx = 0
	c.ensure_caret_vis = true
}

// Replaces document contents as ONE discrete undoable Piece-Table transaction (preserves `pt.undo_stack`!).
canvas_replace_all_text :: proc(c: ^Canvas, new_text: string, new_cursor: int = -1, now_sec: f64 = 0) -> bool {
	if c == nil || c.read_only do return false
	norm_new := new_text
	if strings.index_byte(norm_new, '\r') >= 0 {
		s1, _ := strings.replace_all(norm_new, "\r\n", "\n", context.temp_allocator)
		norm_new, _ = strings.replace_all(s1, "\r", "\n", context.temp_allocator)
	}
	old_text := pt_text(&c.pt)
	if old_text == norm_new {
		if new_cursor >= 0 {
			canvas_set_cursor(c, new_cursor)
		}
		return false
	}
	cursors_normalize(c)
	pt_push_undo(&c.pt, c.cursors[:], now_sec, true)

	// Narrow edit to minimal differing byte span so `add_buf` stays lean and UTF-8 safe.
	old_len := len(old_text)
	new_len := len(norm_new)
	pref := 0
	min_len := min(old_len, new_len)
	for pref < min_len && old_text[pref] == norm_new[pref] {
		pref += 1
	}
	for pref > 0 && pref < old_len && (old_text[pref] & 0xC0) == 0x80 {
		pref -= 1
	}
	old_end := old_len
	new_end := new_len
	for old_end > pref && new_end > pref && old_text[old_end - 1] == norm_new[new_end - 1] {
		old_end -= 1
		new_end -= 1
	}
	for old_end < old_len && (old_text[old_end] & 0xC0) == 0x80 {
		old_end += 1
		new_end += 1
	}

	_, _ = pt_replace(&c.pt, pref, old_end, norm_new[pref:new_end])
	tabstop_clear(&c.tabstops)
	if new_cursor >= 0 {
		canvas_set_cursor(c, new_cursor)
	} else {
		old_pos := len(c.cursors) > 0 ? canvas_primary_cursor(c).pos : 0
		canvas_set_cursor(c, pt_clamp_utf8(&c.pt, old_pos))
	}
	c.fold_rev = 0
	_canvas_sync_folds(c)
	c.ensure_caret_vis = true
	return true
}

// Atomically moves (or copies when `copy_only == true`) the byte span `[sel_lo, sel_hi)` to `dst_off`
// as ONE discrete undoable Piece-Table transaction, leaving the landed text selected.
canvas_move_or_copy_range :: proc(
	c:         ^Canvas,
	sel_lo:    int,
	sel_hi:    int,
	dst_off:   int,
	copy_only: bool,
	now_sec:   f64 = 0,
) -> bool {
	if c == nil || c.read_only do return false
	total := pt_len(&c.pt)
	lo := pt_clamp_utf8(&c.pt, clamp(min(sel_lo, sel_hi), 0, total))
	hi := pt_clamp_utf8(&c.pt, clamp(max(sel_lo, sel_hi), lo, total))
	dst := pt_clamp_utf8(&c.pt, clamp(dst_off, 0, total))
	if hi <= lo do return false
	if !copy_only && dst >= lo && dst <= hi {
		// Dropping inside own span is a clean no-op (keep existing selection intact).
		return false
	}

	cur_text := pt_text(&c.pt)
	grabbed := strings.clone(cur_text[lo:hi], context.temp_allocator)
	n_grab  := len(grabbed)
	if n_grab == 0 do return false

	cursors_normalize(c)
	pt_push_undo(&c.pt, c.cursors[:], now_sec, true)

	new_lo, new_hi: int
	if copy_only {
		_, added := pt_replace(&c.pt, dst, dst, grabbed)
		new_lo = dst
		new_hi = dst + added
	} else if dst > hi {
		// Insert at `dst` first so `[lo, hi)` offsets stay valid, then remove `[lo, hi)`.
		_, added := pt_replace(&c.pt, dst, dst, grabbed)
		_, _ = pt_replace(&c.pt, lo, hi, "")
		removed := hi - lo
		new_lo = max(dst - removed, 0)
		new_hi = new_lo + added
	} else {
		// `dst < lo`: remove `[lo, hi)` first so `dst` stays valid, then insert at `dst`.
		_, _ = pt_replace(&c.pt, lo, hi, "")
		_, added := pt_replace(&c.pt, dst, dst, grabbed)
		new_lo = dst
		new_hi = dst + added
	}

	tabstop_clear(&c.tabstops)
	canvas_set_cursor(c, new_hi, new_lo)
	c.fold_rev = 0
	_canvas_sync_folds(c)
	c.ensure_caret_vis = true
	return true
}

canvas_can_undo :: #force_inline proc(c: ^Canvas) -> bool {
	return c != nil && len(c.pt.undo_stack) > 0
}

canvas_can_redo :: #force_inline proc(c: ^Canvas) -> bool {
	return c != nil && len(c.pt.redo_stack) > 0
}

cursor_sel_range :: #force_inline proc(cur: Cursor) -> (lo, hi: int) {
	return min(cur.pos, cur.anchor), max(cur.pos, cur.anchor)
}

cursor_has_sel :: #force_inline proc(cur: Cursor) -> bool {
	return cur.pos != cur.anchor
}

@(private = "package")
_canvas_sync_folds :: proc(c: ^Canvas) {
	if c == nil do return
	if c.fold_rev == c.pt.revision && c.folds.cached_lines == pt_line_count(&c.pt) && c.fold_profile_fn != nil do return
	regs := detect_odin_fold_regions(pt_text(&c.pt), context.temp_allocator)
	fold_map_set_regions(&c.folds, regs, pt_line_count(&c.pt))
	c.fold_rev = c.pt.revision
	c.fold_profile_fn = rawptr(detect_odin_fold_regions)
}

// Sorts cursors ascending and merges overlapping/duplicate selections cleanly.
cursors_normalize :: proc(c: ^Canvas) {
	if c == nil do return
	n_bytes := pt_len(&c.pt)
	if len(c.cursors) == 0 {
		append(&c.cursors, Cursor{pos = 0, anchor = 0})
		c.primary_idx = 0
		return
	}
	for &cur in c.cursors {
		cur.pos    = pt_clamp_utf8(&c.pt, clamp(cur.pos, 0, n_bytes))
		cur.anchor = pt_clamp_utf8(&c.pt, clamp(cur.anchor, 0, n_bytes))
	}
	if len(c.cursors) == 1 {
		c.primary_idx = 0
		return
	}

	_Tagged_Cursor :: struct {
		cur:        Cursor,
		is_primary: bool,
	}
	orig_prim := clamp(c.primary_idx, 0, len(c.cursors) - 1)
	tagged := make([]_Tagged_Cursor, len(c.cursors), context.temp_allocator)
	for cur, i in c.cursors {
		tagged[i] = _Tagged_Cursor{cur = cur, is_primary = (i == orig_prim)}
	}
	slice.sort_by(tagged, proc(a, b: _Tagged_Cursor) -> bool {
		alo, ahi := cursor_sel_range(a.cur)
		blo, bhi := cursor_sel_range(b.cur)
		if alo != blo do return alo < blo
		return ahi < bhi
	})

	merged := make([dynamic]_Tagged_Cursor, 0, len(tagged), context.temp_allocator)
	append(&merged, tagged[0])
	for i in 1 ..< len(tagged) {
		prev := &merged[len(merged) - 1]
		cur  := tagged[i]
		plo, phi := cursor_sel_range(prev.cur)
		clo, chi := cursor_sel_range(cur.cur)
		if clo <= phi {
			// Overlap / identical offset: merge ranges preserving direction of `prev` and primary identity
			nlo := min(plo, clo)
			nhi := max(phi, chi)
			if prev.cur.pos >= prev.cur.anchor {
				prev.cur.anchor = nlo
				prev.cur.pos    = nhi
			} else {
				prev.cur.anchor = nhi
				prev.cur.pos    = nlo
			}
			prev.is_primary = prev.is_primary || cur.is_primary
		} else {
			append(&merged, cur)
		}
	}
	clear(&c.cursors)
	new_prim := 0
	for m, i in merged {
		append(&c.cursors, m.cur)
		if m.is_primary do new_prim = i
	}
	c.primary_idx = new_prim
}

@(private = "file")
_canvas_scope_bounds :: proc(c: ^Canvas) -> (min_ln, max_ln, min_off, max_off: int, scoped: bool) {
	total_ln := max(pt_line_count(&c.pt), 1)
	total_b  := pt_len(&c.pt)
	if !c.folds.scoped_active {
		return 1, total_ln, 0, total_b, false
	}
	min_ln = clamp(c.folds.scoped_min_line, 1, total_ln)
	max_ln = clamp(c.folds.scoped_max_line, min_ln, total_ln)
	min_off, _ = pt_line_bounds(&c.pt, min_ln)
	_, max_off = pt_line_bounds(&c.pt, max_ln)
	return min_ln, max_ln, min_off, max_off, true
}

// Adds a new cursor vertically `dir` lines (`-1` up, `+1` down) from the outermost edge cursor.
canvas_add_vertical_cursor :: proc(c: ^Canvas, dir: int) -> bool {
	if c == nil || len(c.cursors) == 0 || dir == 0 do return false
	cursors_normalize(c)
	min_ln, max_ln, _, _, _ := _canvas_scope_bounds(c)
	ref := dir < 0 ? c.cursors[0] : c.cursors[len(c.cursors) - 1]
	ln, _ := pt_offset_to_line_col(&c.pt, ref.pos)
	target_ln := clamp(ln + dir, min_ln, max_ln)
	if target_ln == ln do return false
	ref_vcol := pt_offset_to_visual_col(&c.pt, ref.pos, c.tab_width)
	target_vcol := ref.desired_col > 0 ? ref.desired_col : ref_vcol
	new_off := pt_line_visual_col_to_offset(&c.pt, target_ln, target_vcol, c.tab_width)
	for ex in c.cursors {
		if ex.pos == new_off && ex.anchor == new_off do return false
	}
	append(&c.cursors, Cursor{pos = new_off, anchor = new_off, desired_col = target_vcol})
	cursors_normalize(c)
	c.ensure_caret_vis = true
	return true
}

// Adds cursors at EVERY occurrence of the current selection (or word under primary cursor).
canvas_add_all_occurrences :: proc(c: ^Canvas) -> int {
	if c == nil || len(c.cursors) == 0 do return 0
	src := pt_text(&c.pt)
	if len(src) == 0 do return 0
	_, _, sc_lo, sc_hi, _ := _canvas_scope_bounds(c)
	prim := canvas_primary_cursor(c)
	lo, hi := cursor_sel_range(prim)
	if hi == lo {
		p := clamp(prim.pos, sc_lo, sc_hi)
		s := p
		for s > sc_lo && _is_word_byte(src[s - 1]) do s -= 1
		e := p
		for e < sc_hi && _is_word_byte(src[e]) do e += 1
		if e <= s do return 0
		lo, hi = s, e
		prim_idx := clamp(c.primary_idx, 0, len(c.cursors) - 1)
		c.cursors[prim_idx].anchor = lo
		c.cursors[prim_idx].pos    = hi
	}
	needle := src[lo:hi]
	if len(needle) == 0 do return 0
	whole_word := true
	for i in 0 ..< len(needle) {
		if !_is_word_byte(needle[i]) { whole_word = false; break }
	}
	added := 0
	scan := sc_lo
	for scan <= sc_hi - len(needle) {
		rel := strings.index(src[scan:sc_hi], needle)
		if rel < 0 do break
		hit := scan + rel
		hit_end := hit + len(needle)
		scan = hit_end
		if whole_word {
			if hit > 0 && _is_word_byte(src[hit - 1]) do continue
			if hit_end < len(src) && _is_word_byte(src[hit_end]) do continue
		}
		dup := false
		for ex in c.cursors {
			elo, ehi := cursor_sel_range(ex)
			if elo == hit && ehi == hit_end { dup = true; break }
		}
		if !dup {
			append(&c.cursors, Cursor{anchor = hit, pos = hit_end})
			added += 1
		}
	}
	if added > 0 {
		cursors_normalize(c)
		c.ensure_caret_vis = true
	}
	return added
}

// Applies a single byte-range edit `[start, end) -> new_text`, shifting ALL cursors
// above `start` and shifting active snippet tabstop markers!
@(private = "file")
_apply_edit_and_shift :: proc(c: ^Canvas, start, end: int, text: string, exclude_cursor_idx: int = -1) -> (del_len, ins_len: int) {
	del_len, ins_len = pt_replace(&c.pt, start, end, text)
	delta := ins_len - del_len
	tabstop_shift_on_edit(&c.tabstops, start, del_len, ins_len)
	for &cur, ci in c.cursors {
		if ci == exclude_cursor_idx do continue
		if cur.pos >= end { cur.pos += delta } else if cur.pos > start { cur.pos = start + ins_len }
		if cur.anchor >= end { cur.anchor += delta } else if cur.anchor > start { cur.anchor = start + ins_len }
	}
	return del_len, ins_len
}

@(private = "file")
_is_word_byte :: #force_inline proc(b: byte) -> bool {
	return (b >= 'a' && b <= 'z') || (b >= 'A' && b <= 'Z') || (b >= '0' && b <= '9') || b == '_' || b >= 0x80
}

@(private = "file")
_matching_close_char :: proc(ch: byte) -> (byte, bool) {
	switch ch {
	case '(': return ')', true
	case '[': return ']', true
	case '{': return '}', true
	case '"': return '"', true
	case '\'': return '\'', true
	case '`': return '`', true
	}
	return 0, false
}

@(private = "file")
_is_closing_pair_char :: proc(ch: byte) -> bool {
	return ch == ')' || ch == ']' || ch == '}' || ch == '"' || ch == '\'' || ch == '`'
}

@(private = "file")
_pt_is_escaped :: proc(pt: ^Piece_Table, off: int) -> bool {
	bs := 0
	for k := off - 1; k >= 0; k -= 1 {
		b, ok := pt_byte_at(pt, k)
		if !ok || b != '\\' do break
		bs += 1
	}
	return (bs & 1) == 1
}

// Inserts `text` at ALL cursors (handling auto-closing pairs & closing-char overtype when typing 1 char).
canvas_insert_text :: proc(c: ^Canvas, text: string, now_sec: f64 = 0, discrete: bool = false) -> bool {
	if c == nil || c.read_only || len(text) == 0 do return false
	cursors_normalize(c)

	single_ch := len(text) == 1 ? text[0] : byte(0)
	mutated := false
	_ensure_undo := proc(c: ^Canvas, mutated: ^bool, now_sec: f64, is_disc: bool) {
		if !mutated^ {
			pt_push_undo(&c.pt, c.cursors[:], now_sec, is_disc)
			mutated^ = true
		}
	}
	is_disc := discrete || len(text) > 1

	// Iterate in reverse offset order so earlier cursors never shift before we edit them!
	// Read bytes directly from `Piece_Table` (`pt_byte_at` / `pt_slice_range`) so multi-cursor
	// typing stays O(K + N) instead of re-flattening the whole file K times.
	for i := len(c.cursors) - 1; i >= 0; i -= 1 {
		lo, hi := cursor_sel_range(c.cursors[i])

		// Auto-close / wrap / overtype for single typed ASCII character
		if c.auto_close_pairs && single_ch != 0 {
			// 1. Overtype skip when typing `)` / `]` / `}` / `"` directly before the same char with no selection.
			//    Never skip escaped quotes (`\"` / `\'`) so users can type escaped quotes inside string/rune literals.
			nxt_b, has_nxt := pt_byte_at(&c.pt, lo)
			escaped_quote := (single_ch == '"' || single_ch == '\'') && _pt_is_escaped(&c.pt, lo)
			if lo == hi && !escaped_quote && _is_closing_pair_char(single_ch) && has_nxt && nxt_b == single_ch {
				c.cursors[i].pos    = lo + 1
				c.cursors[i].anchor = lo + 1
				continue
			}
			// 2. Wrap selection with matching pair (`(sel)`, `"sel"`, `{sel}`)
			if close_ch, has_pair := _matching_close_char(single_ch); has_pair {
				if hi > lo {
					_ensure_undo(c, &mutated, now_sec, is_disc)
					sel_txt := pt_slice_range(&c.pt, lo, hi, context.temp_allocator)
					wrapped := strings.concatenate({string([]byte{single_ch}), sel_txt, string([]byte{close_ch})}, context.temp_allocator)
					_, _ = _apply_edit_and_shift(c, lo, hi, wrapped, i)
					c.cursors[i].anchor = lo + 1
					c.cursors[i].pos    = lo + 1 + len(sel_txt)
					continue
				}
				// Insert auto-pair ONLY when next byte is whitespace/closing/EOF (not mid-identifier!)
				nxt := has_nxt ? nxt_b : byte(0)
				allow_auto := nxt == 0 || nxt == ' ' || nxt == '\t' || nxt == '\n' || nxt == ')' || nxt == ']' || nxt == '}' || nxt == ',' || nxt == ';'
				if single_ch == '\'' || single_ch == '"' || single_ch == '`' {
					prev, has_prev := pt_byte_at(&c.pt, lo - 1)
					if (has_prev && _is_word_byte(prev)) || (single_ch != '`' && _pt_is_escaped(&c.pt, lo)) do allow_auto = false
				}
				if allow_auto {
					_ensure_undo(c, &mutated, now_sec, is_disc)
					pair_s := string([]byte{single_ch, close_ch})
					_, _ = _apply_edit_and_shift(c, lo, hi, pair_s, i)
					c.cursors[i].pos    = lo + 1
					c.cursors[i].anchor = lo + 1
					continue
				}
			}
		}

		_ensure_undo(c, &mutated, now_sec, is_disc)
		_, ins := _apply_edit_and_shift(c, lo, hi, text, i)
		c.cursors[i].pos    = lo + ins
		c.cursors[i].anchor = lo + ins
	}

	// Single post-loop pass to refresh visual `desired_col` (flattens Piece Table at most ONCE).
	for &cur in c.cursors {
		cur.desired_col = pt_offset_to_visual_col(&c.pt, cur.pos, c.tab_width)
	}

	cursors_normalize(c)
	c.ensure_caret_vis = true
	c.blink_reset_time = now_sec
	return mutated
}

// Expands and inserts a snippet (`${1:item}`, `${2:list}`, `$0`) at the primary cursor, activating live tabstops!
canvas_insert_snippet :: proc(c: ^Canvas, replace_start, replace_end: int, snippet: string, now_sec: f64 = 0) -> bool {
	if c == nil || c.read_only do return false
	s := pt_clamp_utf8(&c.pt, clamp(min(replace_start, replace_end), 0, pt_len(&c.pt)))
	e := pt_clamp_utf8(&c.pt, clamp(max(replace_start, replace_end), 0, pt_len(&c.pt)))
	pt_push_undo(&c.pt, c.cursors[:], now_sec, true)

	// Normalize `\r\n` -> `\n` BEFORE computing tabstop offsets so they match `pt_replace`'s stored text 1:1!
	clean_snip := snippet
	if strings.index_byte(snippet, '\r') >= 0 {
		clean_snip, _ = strings.remove_all(snippet, "\r", context.temp_allocator)
	}
	expanded, session := expand_snippet_into_tabstops(clean_snip, s, context.temp_allocator)
	_, ins := pt_replace(&c.pt, s, e, expanded)
	c.tabstops = session

	clear(&c.cursors)
	if c.tabstops.active && c.tabstops.count > 0 {
		m := c.tabstops.stops[0]
		append(&c.cursors, Cursor{anchor = m.start, pos = m.end})
	} else if c.tabstops.final_at >= 0 {
		append(&c.cursors, Cursor{anchor = c.tabstops.final_at, pos = c.tabstops.final_at})
	} else {
		append(&c.cursors, Cursor{anchor = s + ins, pos = s + ins})
	}
	cursors_normalize(c)
	for &cur in c.cursors {
		cur.desired_col = pt_offset_to_visual_col(&c.pt, cur.pos, c.tab_width)
	}
	c.ensure_caret_vis = true
	c.blink_reset_time = now_sec
	return true
}

// Backspace across ALL cursors (deletes selection, or whole word, or empty auto-pair `()`/`{}`, or 1 UTF-8 rune).
canvas_backspace :: proc(c: ^Canvas, word_mode: bool = false, now_sec: f64 = 0) -> bool {
	if c == nil || c.read_only do return false
	cursors_normalize(c)
	// Skip no-op undo push (and preserve redo stack!) when every cursor is empty at offset 0.
	can_delete := false
	for cur in c.cursors {
		lo, hi := cursor_sel_range(cur)
		if hi > lo || lo > 0 { can_delete = true; break }
	}
	if !can_delete do return false

	// Precompute and union all deletion ranges against the original snapshot so overlapping
	// word/pair deletes across adjacent cursors NEVER double-delete, and no-op clamped scopes NEVER push undo!
	_Del_Span :: struct { lo, hi: int }
	spans := make([dynamic]_Del_Span, 0, len(c.cursors), context.temp_allocator)
	src := pt_text(&c.pt)
	for cur in c.cursors {
		lo, hi := cursor_sel_range(cur)
		if hi > lo {
			append(&spans, _Del_Span{lo, hi})
			continue
		}
		if lo == 0 do continue
		_, _, sc_lo, sc_hi, scoped := _canvas_scope_bounds(c)
		del_s := pt_prev_rune_offset(&c.pt, lo)
		del_e := lo
		if word_mode {
			del_s = _scan_word_left(src, lo)
		} else if c.auto_close_pairs && lo < len(src) {
			if close_ch, has_p := _matching_close_char(src[lo - 1]); has_p && src[lo] == close_ch {
				del_e = lo + 1 // Auto-delete empty matching pair `(|)` -> ``
			}
		}
		if scoped {
			del_s = max(del_s, sc_lo)
			del_e = min(del_e, sc_hi)
		}
		if del_e > del_s {
			append(&spans, _Del_Span{del_s, del_e})
		}
	}
	if len(spans) == 0 do return false
	pt_push_undo(&c.pt, c.cursors[:], now_sec, word_mode)
	slice.sort_by(spans[:], proc(a, b: _Del_Span) -> bool {
		if a.lo != b.lo do return a.lo < b.lo
		return a.hi < b.hi
	})
	merged := make([dynamic]_Del_Span, 0, len(spans), context.temp_allocator)
	append(&merged, spans[0])
	for si in 1 ..< len(spans) {
		prev := &merged[len(merged) - 1]
		if spans[si].lo <= prev.hi {
			prev.hi = max(prev.hi, spans[si].hi)
		} else {
			append(&merged, spans[si])
		}
	}

	changed := false
	for mi := len(merged) - 1; mi >= 0; mi -= 1 {
		sp := merged[mi]
		_, _ = _apply_edit_and_shift(c, sp.lo, sp.hi, "", -1)
		changed = true
	}
	for &cur in c.cursors {
		cur.anchor      = cur.pos
		cur.desired_col = pt_offset_to_visual_col(&c.pt, cur.pos, c.tab_width)
	}

	cursors_normalize(c)
	c.ensure_caret_vis = true
	c.blink_reset_time = now_sec
	return changed
}

// Forward Delete across ALL cursors.
canvas_delete_forward :: proc(c: ^Canvas, word_mode: bool = false, now_sec: f64 = 0) -> bool {
	if c == nil || c.read_only do return false
	cursors_normalize(c)
	// Skip no-op undo push (and preserve redo stack!) when every cursor is empty at EOF.
	total_n := pt_len(&c.pt)
	can_delete := false
	for cur in c.cursors {
		lo, hi := cursor_sel_range(cur)
		if hi > lo || lo < total_n { can_delete = true; break }
	}
	if !can_delete do return false

	_Del_Span :: struct { lo, hi: int }
	spans := make([dynamic]_Del_Span, 0, len(c.cursors), context.temp_allocator)
	src := pt_text(&c.pt)
	n := len(src)
	_, _, sc_lo_df, sc_hi_df, scoped_df := _canvas_scope_bounds(c)
	for cur in c.cursors {
		lo, hi := cursor_sel_range(cur)
		if hi > lo {
			append(&spans, _Del_Span{lo, hi})
			continue
		}
		if lo >= n || (scoped_df && lo >= sc_hi_df) do continue
		del_e := word_mode ? _scan_word_right(src, lo) : pt_next_rune_offset(&c.pt, lo)
		if scoped_df {
			del_e = min(del_e, sc_hi_df)
			lo = max(lo, sc_lo_df)
		}
		if del_e > lo {
			append(&spans, _Del_Span{lo, del_e})
		}
	}
	if len(spans) == 0 do return false
	pt_push_undo(&c.pt, c.cursors[:], now_sec, word_mode)
	slice.sort_by(spans[:], proc(a, b: _Del_Span) -> bool {
		if a.lo != b.lo do return a.lo < b.lo
		return a.hi < b.hi
	})
	merged := make([dynamic]_Del_Span, 0, len(spans), context.temp_allocator)
	append(&merged, spans[0])
	for si in 1 ..< len(spans) {
		prev := &merged[len(merged) - 1]
		if spans[si].lo <= prev.hi {
			prev.hi = max(prev.hi, spans[si].hi)
		} else {
			append(&merged, spans[si])
		}
	}

	changed := false
	for mi := len(merged) - 1; mi >= 0; mi -= 1 {
		sp := merged[mi]
		_, _ = _apply_edit_and_shift(c, sp.lo, sp.hi, "", -1)
		changed = true
	}
	for &cur in c.cursors {
		cur.anchor      = cur.pos
		cur.desired_col = pt_offset_to_visual_col(&c.pt, cur.pos, c.tab_width)
	}
	cursors_normalize(c)
	c.ensure_caret_vis = true
	c.blink_reset_time = now_sec
	return changed
}

// Electric Odin Enter across ALL cursors: preserves line indent, increases indent after `{`,
// and splits `{|}` into `{\n\t|\n}` cleanly!
canvas_enter :: proc(c: ^Canvas, now_sec: f64 = 0) -> bool {
	if c == nil || c.read_only do return false
	cursors_normalize(c)
	pt_push_undo(&c.pt, c.cursors[:], now_sec, true)

	indent_unit := c.use_tabs ? "\t" : strings.repeat(" ", max(c.tab_width, 1), context.temp_allocator)

	for i := len(c.cursors) - 1; i >= 0; i -= 1 {
		lo, hi := cursor_sel_range(c.cursors[i])
		src := pt_text(&c.pt)
		ln, _ := pt_offset_to_line_col(&c.pt, lo)
		ls, _ := pt_line_bounds(&c.pt, ln)
		// Capture leading indentation of current line up to `lo`
		ind_e := ls
		for ind_e < lo && (src[ind_e] == '\t' || src[ind_e] == ' ') do ind_e += 1
		base_ind := src[ls:ind_e]

		// Check previous non-space char before `lo` and next non-space char at `hi`
		prev_ns := byte(0)
		for k := lo - 1; k >= ls; k -= 1 {
			if src[k] != ' ' && src[k] != '\t' { prev_ns = src[k]; break }
		}
		next_ch := hi < len(src) ? src[hi] : byte(0)

		ins_txt := ""
		caret_delta := 0
		if prev_ns == '{' && next_ch == '}' {
			// Split `{|}` cleanly!
			ins_txt = strings.concatenate({"\n", base_ind, indent_unit, "\n", base_ind}, context.temp_allocator)
			caret_delta = 1 + len(base_ind) + len(indent_unit)
		} else if prev_ns == '{' || prev_ns == '(' || prev_ns == '[' {
			ins_txt = strings.concatenate({"\n", base_ind, indent_unit}, context.temp_allocator)
			caret_delta = len(ins_txt)
		} else {
			ins_txt = strings.concatenate({"\n", base_ind}, context.temp_allocator)
			caret_delta = len(ins_txt)
		}

		_, _ = _apply_edit_and_shift(c, lo, hi, ins_txt, i)
		c.cursors[i].pos    = lo + caret_delta
		c.cursors[i].anchor = lo + caret_delta
		c.cursors[i].desired_col = pt_offset_to_visual_col(&c.pt, c.cursors[i].pos, c.tab_width)
	}
	cursors_normalize(c)
	c.ensure_caret_vis = true
	c.blink_reset_time = now_sec
	return true
}

// Handles Tab / Shift+Tab:
//   1. If a live snippet `Tabstop_Session` is active -> jumps to next/prev tabstop!
//   2. If Shift+Tab OR selection spans multiple lines -> indents / dedents every touched line!
//   3. Otherwise -> inserts `\t` (or `tab_width` spaces) at every cursor!
canvas_tab :: proc(c: ^Canvas, shift_held: bool, now_sec: f64 = 0) -> bool {
	if c == nil || c.read_only do return false

	// 1. Live tabstop jump
	if c.tabstops.active {
		if s, e, jumped := tabstop_advance(&c.tabstops, shift_held); jumped {
			canvas_set_cursor(c, e, s)
			return true
		}
	}

	cursors_normalize(c)
	// Check if any cursor has a multi-line selection (or `shift_held` -> always dedent line!)
	multi_line := shift_held
	if !multi_line {
		for cur in c.cursors {
			lo, hi := cursor_sel_range(cur)
			if hi > lo {
				l1, _ := pt_offset_to_line_col(&c.pt, lo)
				l2, _ := pt_offset_to_line_col(&c.pt, hi)
				if l2 > l1 { multi_line = true; break }
			}
		}
	}

	indent_unit := c.use_tabs ? "\t" : strings.repeat(" ", max(c.tab_width, 1), context.temp_allocator)
	if !multi_line {
		return canvas_insert_text(c, indent_unit, now_sec, false)
	}

	// Collect unique 1-based lines covered by all cursors (sorted descending)
	lines_set := _collect_touched_lines_desc(c, context.temp_allocator)
	if len(lines_set) == 0 do return false
	mutated := false

	for ln in lines_set {
		ls, le := pt_line_bounds(&c.pt, ln)
		if !shift_held {
			if !mutated {
				pt_push_undo(&c.pt, c.cursors[:], now_sec, true)
				mutated = true
			}
			_, _ = _apply_edit_and_shift(c, ls, ls, indent_unit, -1)
		} else {
			src := pt_text(&c.pt)
			if ls < le {
				rem := 0
				if src[ls] == '\t' {
					rem = 1
				} else {
					for rem < max(c.tab_width, 1) && ls + rem < le && src[ls + rem] == ' ' {
						rem += 1
					}
				}
				if rem > 0 {
					if !mutated {
						pt_push_undo(&c.pt, c.cursors[:], now_sec, true)
						mutated = true
					}
					_, _ = _apply_edit_and_shift(c, ls, ls + rem, "", -1)
				}
			}
		}
	}
	if !mutated do return false
	cursors_normalize(c)
	c.ensure_caret_vis = true
	return true
}

// `Ctrl+/`: Toggles `// ` line comments on every line touched by any cursor!
canvas_toggle_line_comment :: proc(c: ^Canvas, now_sec: f64 = 0) -> bool {
	if c == nil || c.read_only do return false
	cursors_normalize(c)
	lines_desc := _collect_touched_lines_desc(c, context.temp_allocator)
	if len(lines_desc) == 0 do return false

	// Decide comment vs uncomment: if ALL non-empty lines start with `//`, uncomment; else comment!
	all_commented := true
	has_non_empty := false
	for ln in lines_desc {
		txt := strings.trim_left(pt_line_text(&c.pt, ln), " \t")
		if len(txt) == 0 do continue
		has_non_empty = true
		if !strings.has_prefix(txt, "//") {
			all_commented = false
			break
		}
	}
	if !has_non_empty do all_commented = false

	pt_push_undo(&c.pt, c.cursors[:], now_sec, true)
	for ln in lines_desc {
		ls, le := pt_line_bounds(&c.pt, ln)
		src := pt_text(&c.pt)
		ws := ls
		for ws < le && (src[ws] == ' ' || src[ws] == '\t') do ws += 1
		if all_commented {
			if ws + 2 <= le && src[ws : ws + 2] == "//" {
				rem := (ws + 3 <= le && src[ws + 2] == ' ') ? 3 : 2
				_, _ = _apply_edit_and_shift(c, ws, ws + rem, "", -1)
			}
		} else {
			_, _ = _apply_edit_and_shift(c, ws, ws, "// ", -1)
		}
	}
	cursors_normalize(c)
	c.ensure_caret_vis = true
	return true
}

// `Ctrl+D`: Duplicates the selected lines (or current line) right below!
canvas_duplicate_lines :: proc(c: ^Canvas, now_sec: f64 = 0) -> bool {
	if c == nil || c.read_only || len(c.cursors) == 0 do return false
	cursors_normalize(c)
	pt_push_undo(&c.pt, c.cursors[:], now_sec, true)

	_Line_Range :: struct { l1, l2: int }
	ranges := make([dynamic]_Line_Range, 0, len(c.cursors), context.temp_allocator)
	for cur in c.cursors {
		lo, hi := cursor_sel_range(cur)
		l1, _ := pt_offset_to_line_col(&c.pt, lo)
		l2, _ := pt_offset_to_line_col(&c.pt, hi > lo ? hi - 1 : lo)
		append(&ranges, _Line_Range{l1, l2})
	}
	slice.sort_by(ranges[:], proc(a, b: _Line_Range) -> bool {
		if a.l1 != b.l1 do return a.l1 < b.l1
		return a.l2 < b.l2
	})
	merged := make([dynamic]_Line_Range, 0, len(ranges), context.temp_allocator)
	append(&merged, ranges[0])
	for ri in 1 ..< len(ranges) {
		prev := &merged[len(merged) - 1]
		if ranges[ri].l1 <= prev.l2 {
			prev.l2 = max(prev.l2, ranges[ri].l2)
		} else {
			append(&merged, ranges[ri])
		}
	}

	for mi := len(merged) - 1; mi >= 0; mi -= 1 {
		iv := merged[mi]
		s1, _ := pt_line_bounds(&c.pt, iv.l1)
		_, e2 := pt_line_bounds(&c.pt, iv.l2)
		block := strings.clone(pt_text(&c.pt)[s1:e2], context.temp_allocator)
		ins := strings.concatenate({"\n", block}, context.temp_allocator)
		_, ins_len := pt_replace(&c.pt, e2, e2, ins)
		tabstop_shift_on_edit(&c.tabstops, e2, 0, ins_len)
		for &cur in c.cursors {
			if cur.pos >= s1    do cur.pos    += ins_len
			if cur.anchor >= s1 do cur.anchor += ins_len
		}
	}
	for &cur in c.cursors {
		cur.desired_col = pt_offset_to_visual_col(&c.pt, cur.pos, c.tab_width)
	}
	cursors_normalize(c)
	c.ensure_caret_vis = true
	return true
}

// `Alt+Up` (`delta = -1`) / `Alt+Down` (`delta = +1`): Moves primary line block cleanly!
canvas_move_lines :: proc(c: ^Canvas, delta: int, now_sec: f64 = 0) -> bool {
	if c == nil || c.read_only || len(c.cursors) == 0 || delta == 0 do return false
	cursors_normalize(c)
	pidx := clamp(c.primary_idx, 0, len(c.cursors) - 1)
	lo, hi := cursor_sel_range(c.cursors[pidx])
	l1, _ := pt_offset_to_line_col(&c.pt, lo)
	l2, _ := pt_offset_to_line_col(&c.pt, hi > lo ? hi - 1 : lo)
	min_ln, max_ln, _, _, _ := _canvas_scope_bounds(c)

	if delta < 0 {
		if l1 <= min_ln do return false
		pt_push_undo(&c.pt, c.cursors[:], now_sec, true)
		prev_s, prev_e := pt_line_bounds(&c.pt, l1 - 1)
		blk_s, _       := pt_line_bounds(&c.pt, l1)
		_, blk_e       := pt_line_bounds(&c.pt, l2)
		src := pt_text(&c.pt)
		prev_txt := strings.clone(src[prev_s:prev_e], context.temp_allocator)
		blk_txt  := strings.clone(src[blk_s:blk_e], context.temp_allocator)
		swapped  := strings.concatenate({blk_txt, "\n", prev_txt}, context.temp_allocator)
		_, _ = pt_replace(&c.pt, prev_s, blk_e, swapped)
		tabstop_clear(&c.tabstops)
		shift_blk  := -(len(prev_txt) + 1)
		shift_prev := len(blk_txt) + 1
		for &cur in c.cursors {
			cur_lo, cur_hi := cursor_sel_range(cur)
			has_blk_trail := cur_lo >= blk_s && cur_lo <= blk_e && cur_hi == blk_e + 1
			remap_off :: proc(off, prev_s, blk_s, blk_e, shift_blk, shift_prev: int, is_trail_end: bool) -> int {
				if off >= blk_s && off <= blk_e do return off + shift_blk
				if is_trail_end && off == blk_e + 1 do return blk_e + 1 + shift_blk
				if off >= prev_s && off < blk_s do return off + shift_prev
				return off
			}
			cur.pos    = pt_clamp_utf8(&c.pt, remap_off(cur.pos, prev_s, blk_s, blk_e, shift_blk, shift_prev, has_blk_trail && cur.pos == cur_hi))
			cur.anchor = pt_clamp_utf8(&c.pt, remap_off(cur.anchor, prev_s, blk_s, blk_e, shift_blk, shift_prev, has_blk_trail && cur.anchor == cur_hi))
			cur.desired_col = pt_offset_to_visual_col(&c.pt, cur.pos, c.tab_width)
		}
		cursors_normalize(c)
		c.ensure_caret_vis = true
		return true
	} else {
		if l2 >= max_ln do return false
		pt_push_undo(&c.pt, c.cursors[:], now_sec, true)
		blk_s, _       := pt_line_bounds(&c.pt, l1)
		_, blk_e       := pt_line_bounds(&c.pt, l2)
		nxt_s, nxt_e   := pt_line_bounds(&c.pt, l2 + 1)
		src := pt_text(&c.pt)
		blk_txt := strings.clone(src[blk_s:blk_e], context.temp_allocator)
		nxt_txt := strings.clone(src[nxt_s:nxt_e], context.temp_allocator)
		swapped := strings.concatenate({nxt_txt, "\n", blk_txt}, context.temp_allocator)
		_, _ = pt_replace(&c.pt, blk_s, nxt_e, swapped)
		tabstop_clear(&c.tabstops)
		shift_blk := len(nxt_txt) + 1
		shift_nxt := -(len(blk_txt) + 1)
		for &cur in c.cursors {
			cur_lo, cur_hi := cursor_sel_range(cur)
			has_blk_trail := cur_lo >= blk_s && cur_lo <= blk_e && cur_hi == nxt_s && blk_e < nxt_s
			remap_off :: proc(off, blk_s, blk_e, nxt_s, nxt_e, shift_blk, shift_nxt: int, is_trail_end: bool) -> int {
				if off >= blk_s && off <= blk_e do return off + shift_blk
				if is_trail_end && off == nxt_s {
					// Selection ended right at start of `nxt_s` (trailing newline of moved block): clamp to new block end!
					return blk_e + shift_blk
				}
				if off >= nxt_s && off <= nxt_e do return off + shift_nxt
				return off
			}
			cur.pos    = pt_clamp_utf8(&c.pt, remap_off(cur.pos, blk_s, blk_e, nxt_s, nxt_e, shift_blk, shift_nxt, has_blk_trail && cur.pos == cur_hi))
			cur.anchor = pt_clamp_utf8(&c.pt, remap_off(cur.anchor, blk_s, blk_e, nxt_s, nxt_e, shift_blk, shift_nxt, has_blk_trail && cur.anchor == cur_hi))
			cur.desired_col = pt_offset_to_visual_col(&c.pt, cur.pos, c.tab_width)
		}
		cursors_normalize(c)
		c.ensure_caret_vis = true
		return true
	}
}

// `Alt+J`: Selects word under primary cursor (if no selection), OR adds next matching
// occurrence in document with clean wrap-around from offset 0!
canvas_add_next_occurrence :: proc(c: ^Canvas) -> bool {
	if c == nil || len(c.cursors) == 0 do return false
	src := pt_text(&c.pt)
	if len(src) == 0 do return false

	// If primary cursor has no selection, select the word under it first!
	pidx := clamp(c.primary_idx, 0, len(c.cursors) - 1)
	lo0, hi0 := cursor_sel_range(c.cursors[pidx])
	if hi0 == lo0 {
		ws, we := _word_bounds_at(src, lo0)
		if we > ws {
			c.cursors[pidx].anchor = ws
			c.cursors[pidx].pos    = we
			c.cursors[pidx].desired_col = pt_offset_to_visual_col(&c.pt, we, c.tab_width)
			return true
		}
		return false
	}

	needle := src[lo0:hi0]
	if len(needle) == 0 do return false

	_, _, sc_lo_an, sc_hi_an, _ := _canvas_scope_bounds(c)
	// Search after the last cursor first, then wrap around from `sc_lo_an` strictly inside scope!
	last_end := sc_lo_an
	for cur in c.cursors {
		_, chi := cursor_sel_range(cur)
		if chi > last_end do last_end = min(chi, sc_hi_an)
	}

	find_next :: proc(src, needle: string, from, limit: int, existing: []Cursor) -> (int, bool) {
		pos := from
		for pos + len(needle) <= limit {
			idx := strings.index(src[pos:limit], needle)
			if idx < 0 do return -1, false
			cand := pos + idx
			dup := false
			for cur in existing {
				clo, chi := cursor_sel_range(cur)
				if clo == cand && chi == cand + len(needle) { dup = true; break }
			}
			if !dup do return cand, true
			pos = cand + 1
		}
		return -1, false
	}

	if hit, ok := find_next(src, needle, last_end, sc_hi_an, c.cursors[:]); ok {
		append(&c.cursors, Cursor{anchor = hit, pos = hit + len(needle)})
		cursors_normalize(c)
		c.ensure_caret_vis = true
		return true
	}
	// Clean wrap-around from `sc_lo_an`!
	if hit, ok := find_next(src, needle, sc_lo_an, sc_hi_an, c.cursors[:]); ok {
		append(&c.cursors, Cursor{anchor = hit, pos = hit + len(needle)})
		cursors_normalize(c)
		c.ensure_caret_vis = true
		return true
	}
	return false
}

// Moves ALL cursors cleanly (respecting folded visual rows on Up/Down/PageUp/PageDown and smart Home!).
canvas_move_cursors :: proc(c: ^Canvas, dir: Move_Dir, word_mode: bool, keep_sel: bool) {
	if c == nil || len(c.cursors) == 0 do return
	_canvas_sync_folds(c)
	src := pt_text(&c.pt)
	page_step := max(c.last_visible_rows - 2, 8)

	for &cur in c.cursors {
		// Collapse selection on plain Left/Right without Shift
		if !keep_sel && cursor_has_sel(cur) && (dir == .Left || dir == .Right) && !word_mode {
			lo, hi := cursor_sel_range(cur)
			cur.pos    = dir == .Left ? lo : hi
			cur.anchor = cur.pos
			cur.desired_col = pt_offset_to_visual_col(&c.pt, cur.pos, c.tab_width)
			continue
		}

		switch dir {
		case .Left:
			cur.pos = word_mode ? _scan_word_left(src, cur.pos) : pt_prev_rune_offset(&c.pt, cur.pos)
			cur.desired_col = pt_offset_to_visual_col(&c.pt, cur.pos, c.tab_width)

		case .Right:
			cur.pos = word_mode ? _scan_word_right(src, cur.pos) : pt_next_rune_offset(&c.pt, cur.pos)
			cur.desired_col = pt_offset_to_visual_col(&c.pt, cur.pos, c.tab_width)

		case .Up, .Down, .Page_Up, .Page_Down:
			ln, _ := pt_offset_to_line_col(&c.pt, cur.pos)
			vis_r := fold_map_logical_to_visual(&c.folds, ln)
			step  := 1
			if dir == .Page_Up || dir == .Page_Down do step = page_step
			if dir == .Up || dir == .Page_Up do vis_r = max(vis_r - step, 0)
			else do vis_r = min(vis_r + step, fold_map_visual_count(&c.folds) - 1)
			new_ln := fold_map_visual_to_logical(&c.folds, vis_r)
			cur.pos = pt_line_visual_col_to_offset(&c.pt, new_ln, cur.desired_col, c.tab_width)

		case .Line_Home:
			ln, _ := pt_offset_to_line_col(&c.pt, cur.pos)
			ls, le := pt_line_bounds(&c.pt, ln)
			first_ns := ls
			for first_ns < le && (src[first_ns] == ' ' || src[first_ns] == '\t') do first_ns += 1
			// Smart Home toggles between first non-whitespace and column 0!
			cur.pos = (cur.pos != first_ns) ? first_ns : ls
			cur.desired_col = pt_offset_to_visual_col(&c.pt, cur.pos, c.tab_width)

		case .Line_End:
			ln, _ := pt_offset_to_line_col(&c.pt, cur.pos)
			_, le := pt_line_bounds(&c.pt, ln)
			cur.pos = le
			cur.desired_col = pt_offset_to_visual_col(&c.pt, cur.pos, c.tab_width)

		case .Doc_Start:
			cur.pos = 0
			cur.desired_col = 0

		case .Doc_End:
			cur.pos = len(src)
			cur.desired_col = pt_offset_to_visual_col(&c.pt, cur.pos, c.tab_width)
		}

		if !keep_sel {
			cur.anchor = cur.pos
		}
	}
	cursors_normalize(c)
	c.ensure_caret_vis = true
}

canvas_select_all :: proc(c: ^Canvas) {
	if c == nil do return
	clear(&c.cursors)
	append(&c.cursors, Cursor{anchor = 0, pos = pt_len(&c.pt)})
	c.primary_idx = 0
}

canvas_copy :: proc(c: ^Canvas, allocator := context.temp_allocator) -> string {
	if c == nil || len(c.cursors) == 0 do return ""
	cursors_normalize(c)
	src := pt_text(&c.pt)
	sb := strings.builder_make(0, 128, allocator)
	prev_ended_nl := false
	for cur, i in c.cursors {
		if i > 0 && !prev_ended_nl do strings.write_byte(&sb, '\n')
		lo, hi := cursor_sel_range(cur)
		if hi > lo {
			chunk := src[lo:hi]
			strings.write_string(&sb, chunk)
			prev_ended_nl = len(chunk) > 0 && chunk[len(chunk) - 1] == '\n'
		} else {
			// VS Code / Rider convention: Copy with no selection copies the whole line + `\n`!
			ln, _ := pt_offset_to_line_col(&c.pt, lo)
			ls, le := pt_line_bounds(&c.pt, ln)
			strings.write_string(&sb, src[ls:le])
			strings.write_byte(&sb, '\n')
			prev_ended_nl = true
		}
	}
	return strings.to_string(sb)
}

canvas_cut :: proc(c: ^Canvas, now_sec: f64 = 0, allocator := context.temp_allocator) -> string {
	copied := canvas_copy(c, allocator)
	if c == nil || c.read_only || len(c.cursors) == 0 do return copied
	cursors_normalize(c)

	// Precompute and merge cut spans against the original buffer snapshot BEFORE deleting
	// in reverse order so two selectionless cursors on the last line never cut the line above EOF!
	Cut_Span :: struct { lo, hi: int }
	spans := make([dynamic]Cut_Span, 0, len(c.cursors), context.temp_allocator)
	total_bytes := pt_len(&c.pt)
	_, _, sc_lo_c, sc_hi_c, scoped_c := _canvas_scope_bounds(c)
	for cur in c.cursors {
		lo, hi := cursor_sel_range(cur)
		if hi > lo {
			if scoped_c {
				lo = max(lo, sc_lo_c)
				hi = min(hi, sc_hi_c)
			}
			if hi > lo do append(&spans, Cut_Span{lo, hi})
		} else {
			ln, _ := pt_offset_to_line_col(&c.pt, lo)
			ls, le := pt_line_bounds(&c.pt, ln)
			end_del := le < (scoped_c ? sc_hi_c : total_bytes) ? le + 1 : le
			start_del := (end_del == le && ls > (scoped_c ? sc_lo_c : 0)) ? ls - 1 : ls
			if scoped_c {
				start_del = max(start_del, sc_lo_c)
				end_del   = min(end_del, sc_hi_c)
			}
			if end_del > start_del {
				append(&spans, Cut_Span{start_del, end_del})
			}
		}
	}
	if len(spans) == 0 do return copied
	pt_push_undo(&c.pt, c.cursors[:], now_sec, true)
	slice.sort_by(spans[:], proc(a, b: Cut_Span) -> bool {
		if a.lo != b.lo do return a.lo < b.lo
		return a.hi < b.hi
	})
	merged := make([dynamic]Cut_Span, 0, len(spans), context.temp_allocator)
	for sp in spans {
		if len(merged) > 0 && sp.lo <= merged[len(merged) - 1].hi {
			if sp.hi > merged[len(merged) - 1].hi {
				merged[len(merged) - 1].hi = sp.hi
			}
		} else {
			append(&merged, sp)
		}
	}
	for i := len(merged) - 1; i >= 0; i -= 1 {
		_, _ = _apply_edit_and_shift(c, merged[i].lo, merged[i].hi, "", -1)
	}
	for &cur in c.cursors {
		cur.anchor = cur.pos
	}
	cursors_normalize(c)
	c.ensure_caret_vis = true
	return copied
}

// Multi-cursor aware Paste: if clipboard has exactly `len(c.cursors)` lines, pastes 1 line per cursor!
canvas_paste :: proc(c: ^Canvas, text: string, now_sec: f64 = 0) -> bool {
	if c == nil || c.read_only || len(text) == 0 do return false
	cursors_normalize(c)
	if len(c.cursors) > 1 {
		lns := strings.split_lines(text, context.temp_allocator)
		if len(lns) == len(c.cursors) {
			pt_push_undo(&c.pt, c.cursors[:], now_sec, true)
			for i := len(c.cursors) - 1; i >= 0; i -= 1 {
				lo, hi := cursor_sel_range(c.cursors[i])
				_, ins := _apply_edit_and_shift(c, lo, hi, lns[i], i)
				c.cursors[i].pos    = lo + ins
				c.cursors[i].anchor = lo + ins
			}
			cursors_normalize(c)
			c.ensure_caret_vis = true
			return true
		}
	}
	return canvas_insert_text(c, text, now_sec, true)
}

canvas_undo :: proc(c: ^Canvas) -> bool {
	if c == nil || c.read_only do return false
	tabstop_clear(&c.tabstops)
	ok := pt_undo(&c.pt, &c.cursors)
	if ok {
		cursors_normalize(c)
		c.ensure_caret_vis = true
	}
	return ok
}

canvas_redo :: proc(c: ^Canvas) -> bool {
	if c == nil || c.read_only do return false
	tabstop_clear(&c.tabstops)
	ok := pt_redo(&c.pt, &c.cursors)
	if ok {
		cursors_normalize(c)
		c.ensure_caret_vis = true
	}
	return ok
}

@(private = "file")
_collect_touched_lines_desc :: proc(c: ^Canvas, alloc: runtime.Allocator) -> []int {
	seen := make(map[int]bool, 16, context.temp_allocator)
	out  := make([dynamic]int, 0, 16, alloc)
	for cur in c.cursors {
		lo, hi := cursor_sel_range(cur)
		l1, _ := pt_offset_to_line_col(&c.pt, lo)
		l2, _ := pt_offset_to_line_col(&c.pt, hi > lo ? hi - 1 : lo)
		for ln in l1 ..= l2 {
			if !seen[ln] {
				seen[ln] = true
				append(&out, ln)
			}
		}
	}
	slice.sort_by(out[:], proc(a, b: int) -> bool { return a > b })
	return out[:]
}

@(private = "package")
_word_bounds_at :: proc(src: string, off: int) -> (int, int) {
	p := clamp(off, 0, len(src))
	if p >= len(src) || !_is_word_byte(src[p]) {
		if p > 0 && _is_word_byte(src[p - 1]) {
			p -= 1
		} else {
			return p, p
		}
	}
	s := p
	for s > 0 && _is_word_byte(src[s - 1]) do s -= 1
	e := p + 1
	for e < len(src) && _is_word_byte(src[e]) do e += 1
	return s, e
}

@(private = "file")
_scan_word_left :: proc(src: string, off: int) -> int {
	p := clamp(off, 0, len(src))
	if p == 0 do return 0
	for p > 0 && (src[p - 1] == ' ' || src[p - 1] == '\t') do p -= 1
	if p == 0 do return 0
	if _is_word_byte(src[p - 1]) {
		for p > 0 && _is_word_byte(src[p - 1]) do p -= 1
	} else {
		p -= 1
	}
	return p
}

@(private = "file")
_scan_word_right :: proc(src: string, off: int) -> int {
	p := clamp(off, 0, len(src))
	n := len(src)
	if p >= n do return n
	if _is_word_byte(src[p]) {
		for p < n && _is_word_byte(src[p]) do p += 1
	} else {
		p += 1
	}
	for p < n && (src[p] == ' ' || src[p] == '\t') do p += 1
	return p
}
