package code_studio

// =============================================================================
// MULTI-CURSOR, AST FOLDING, STICKY SCROLL, EXPAND SEL & SMART ENTER
// (`code_multicursor_fold.odin`)
// =============================================================================

import "base:runtime"
import "core:fmt"
import "core:mem"
import "core:odin/ast"
import "core:slice"
import "core:strings"
import "haati:editor/icons"
import thm "haati:editor/theme"
import widgets "haati:editor/widgets"
import im "haati:external/odin-imgui"

// =============================================================================
// 1. Multi-Cursor Editing (`Alt+Click`, `Ctrl+Alt+Up/Down`, `Ctrl+Shift+L`, `Alt+J`)
// =============================================================================

Multi_Cursor_Point :: struct {
	pos:       int,
	sel_start: int,
	sel_end:   int,
}

@(private = "file")
_Cursor_Work :: struct {
	pos:        int,
	sel_lo:     int,
	sel_hi:     int,
	is_primary: bool,
}

_collect_sorted_cursors_desc :: proc(
	src_len: int,
	primary: int,
	p_sels:  int,
	p_sele:  int,
	extras:  []Multi_Cursor_Point,
	allocator := context.temp_allocator,
) -> []_Cursor_Work {
	work := make([dynamic]_Cursor_Work, 0, len(extras) + 1, allocator)
	append(&work, _Cursor_Work{
		pos        = clamp(primary, 0, src_len),
		sel_lo     = clamp(min(p_sels, p_sele), 0, src_len),
		sel_hi     = clamp(max(p_sels, p_sele), 0, src_len),
		is_primary = true,
	})
	for ex in extras {
		ep := clamp(ex.pos, 0, src_len)
		dup := false
		for &w in work {
			if w.pos == ep && w.sel_lo == clamp(min(ex.sel_start, ex.sel_end), 0, src_len) {
				dup = true
				break
			}
		}
		if !dup {
			append(&work, _Cursor_Work{
				pos        = ep,
				sel_lo     = clamp(min(ex.sel_start, ex.sel_end), 0, src_len),
				sel_hi     = clamp(max(ex.sel_start, ex.sel_end), 0, src_len),
				is_primary = false,
			})
		}
	}
	slice.sort_by(work[:], proc(a, b: _Cursor_Work) -> bool {
		if a.pos != b.pos do return a.pos > b.pos
		return a.is_primary && !b.is_primary
	})
	return work[:]
}

// Applies a synchronized text insertion across primary + all secondary cursors safely from highest
// byte offset downward so earlier edits never shift later cursor coordinates!
apply_multicursor_insert :: proc(
	src:        string,
	primary:    int,
	p_sel_s:    int,
	p_sel_e:    int,
	extras:     []Multi_Cursor_Point,
	ins_text:   string,
	allocator   := context.temp_allocator,
) -> (
	updated:     string,
	new_primary: int,
	new_extras:  []Multi_Cursor_Point,
) {
	if len(extras) == 0 {
		lo := clamp(min(p_sel_s, p_sel_e), 0, len(src))
		hi := clamp(max(p_sel_s, p_sel_e), 0, len(src))
		if hi <= lo do lo = clamp(primary, 0, len(src)); hi = lo
		out := strings.concatenate({src[:lo], ins_text, src[hi:]}, allocator)
		return out, lo + len(ins_text), nil
	}

	work := _collect_sorted_cursors_desc(len(src), primary, p_sel_s, p_sel_e, extras, context.temp_allocator)
	cur := strings.clone(src, context.temp_allocator)
	// Apply edits descending; track net byte delta each cursor receives from edits BELOW it!
	for &w, wi in work {
		lo := w.sel_hi > w.sel_lo ? w.sel_lo : w.pos
		hi := w.sel_hi > w.sel_lo ? w.sel_hi : w.pos
		lo = clamp(lo, 0, len(cur))
		hi = clamp(hi, lo, len(cur))
		cur = strings.concatenate({cur[:lo], ins_text, cur[hi:]}, context.temp_allocator)
		delta := len(ins_text) - (hi - lo)
		w.pos = lo + len(ins_text)
		w.sel_lo = w.pos
		w.sel_hi = w.pos
		// All earlier entries `work[0 .. wi-1]` sit AT OR ABOVE `hi`, so shift them by `delta`!
		for prev_i in 0 ..< wi {
			work[prev_i].pos    += delta
			work[prev_i].sel_lo += delta
			work[prev_i].sel_hi += delta
		}
	}

	ex_out := make([dynamic]Multi_Cursor_Point, 0, len(work), allocator)
	new_primary = 0
	for w in work {
		if w.is_primary {
			new_primary = clamp(w.pos, 0, len(cur))
		} else {
			append(&ex_out, Multi_Cursor_Point{pos = clamp(w.pos, 0, len(cur)), sel_start = clamp(w.pos, 0, len(cur)), sel_end = clamp(w.pos, 0, len(cur))})
		}
	}
	return strings.clone(cur, allocator), new_primary, ex_out[:]
}

apply_multicursor_backspace :: proc(
	src:      string,
	primary:  int,
	p_sel_s:  int,
	p_sel_e:  int,
	extras:   []Multi_Cursor_Point,
	allocator := context.temp_allocator,
) -> (
	updated:     string,
	new_primary: int,
	new_extras:  []Multi_Cursor_Point,
) {
	work := _collect_sorted_cursors_desc(len(src), primary, p_sel_s, p_sel_e, extras, context.temp_allocator)
	cur := strings.clone(src, context.temp_allocator)
	for &w, wi in work {
		lo := w.sel_hi > w.sel_lo ? w.sel_lo : max(w.pos - 1, 0)
		hi := w.sel_hi > w.sel_lo ? w.sel_hi : w.pos
		lo = _clamp_utf8_boundary(cur, clamp(lo, 0, len(cur)))
		hi = clamp(hi, lo, len(cur))
		if hi <= lo do continue
		cur = strings.concatenate({cur[:lo], cur[hi:]}, context.temp_allocator)
		delta := -(hi - lo)
		w.pos = lo
		w.sel_lo = lo
		w.sel_hi = lo
		for prev_i in 0 ..< wi {
			work[prev_i].pos    += delta
			work[prev_i].sel_lo += delta
			work[prev_i].sel_hi += delta
		}
	}

	ex_out := make([dynamic]Multi_Cursor_Point, 0, len(work), allocator)
	new_primary = 0
	for w in work {
		if w.is_primary {
			new_primary = clamp(w.pos, 0, len(cur))
		} else {
			append(&ex_out, Multi_Cursor_Point{pos = clamp(w.pos, 0, len(cur)), sel_start = clamp(w.pos, 0, len(cur)), sel_end = clamp(w.pos, 0, len(cur))})
		}
	}
	return strings.clone(cur, allocator), new_primary, ex_out[:]
}

// Adds a secondary cursor vertically (`dir = -1` above, `+1` below) preserving visual column.
add_vertical_cursor_point :: proc(src: string, extras: ^[dynamic]Multi_Cursor_Point, primary_pos, caret_line, caret_col, dir: int) {
	if extras == nil || len(src) == 0 do return
	ls_starts := compute_line_starts(src, context.temp_allocator)
	if len(ls_starts) == 0 do return
	base_ln := caret_line
	if len(extras^) > 0 {
		last := extras^[len(extras^) - 1]
		base_ln = _line_num_at_offset(src, last.pos)
	}
	target_ln := clamp(base_ln + dir, 1, len(ls_starts))
	if target_ln == base_ln do return
	ls := ls_starts[target_ln - 1]
	le := target_ln < len(ls_starts) ? (ls_starts[target_ln] - 1) : len(src)
	if le > ls && src[le - 1] == '\r' do le -= 1
	off := _clamp_utf8_boundary(src, clamp(ls + max(caret_col - 1, 0), ls, le))
	if off == primary_pos do return
	for e in extras^ do if e.pos == off do return
	append(extras, Multi_Cursor_Point{pos = off, sel_start = off, sel_end = off})
}

// Adds the next matching identifier (`Alt+J`) or all occurrences (`Ctrl+Shift+L`).
add_occurrence_cursors :: proc(src: string, extras: ^[dynamic]Multi_Cursor_Point, primary_pos, sel_s, sel_e: int, select_all: bool) {
	if extras == nil || len(src) == 0 do return
	word := ""
	lo := clamp(min(sel_s, sel_e), 0, len(src))
	hi := clamp(max(sel_s, sel_e), 0, len(src))
	if hi > lo {
		word = src[lo:hi]
	} else {
		word = extract_ident_at(src, primary_pos)
	}
	if word == "" do return

	occs, _ := collect_symbol_occurrences(src, lo > 0 ? lo : primary_pos, context.temp_allocator)
	ls_starts := compute_line_starts(src, context.temp_allocator)
	last_pos := primary_pos
	if len(extras^) > 0 do last_pos = extras^[len(extras^) - 1].pos

	for occ in occs {
		if occ.line <= 0 || occ.line > len(ls_starts) do continue
		off := _clamp_utf8_boundary(src, ls_starts[occ.line - 1] + occ.col_end)
		s0  := _clamp_utf8_boundary(src, ls_starts[occ.line - 1] + occ.col_start)
		if off == primary_pos do continue
		already := false
		for e in extras^ do if e.pos == off { already = true; break }
		if already do continue
		if select_all || off > last_pos {
			append(extras, Multi_Cursor_Point{pos = off, sel_start = s0, sel_end = off})
			if !select_all do return
		}
	}
}

// =============================================================================
// 2. AST Code Folding & Sticky Scroll Header
// =============================================================================

Code_Fold_Region :: struct {
	start_line:  int,
	end_line:    int,
	kind:        string,
	header_text: string,
	collapsed:   bool,
}

compute_ast_fold_regions :: proc(src: string, allocator := context.temp_allocator) -> []Code_Fold_Region {
	out := make([dynamic]Code_Fold_Region, 0, 16, allocator)
	if len(src) == 0 do return out[:]

	arena: mem.Dynamic_Arena
	prev_a := context.allocator
	context.allocator = runtime.default_allocator()
	mem.dynamic_arena_init(&arena)
	context.allocator = prev_a
	defer {
		pa := context.allocator
		context.allocator = runtime.default_allocator()
		mem.dynamic_arena_destroy(&arena)
		context.allocator = pa
	}

	pf, _, used := parse_odin_in_arena(src, "folds.odin", false, &arena)
	for decl in pf.decls {
		if decl == nil do continue
		vd, ok_v := decl.derived.(^ast.Value_Decl)
		if !ok_v || len(vd.names) == 0 || len(vd.values) == 0 do continue
		s_ln := max(vd.pos.line, 1)
		e_ln := max(vd.end.line, s_ln)
		if e_ln <= s_ln + 1 do continue

		kind := ""
		#partial switch _ in vd.values[0].derived_expr {
		case ^ast.Proc_Lit:    kind = "proc"
		case ^ast.Struct_Type: kind = "struct"
		case ^ast.Enum_Type:   kind = "enum"
		case ^ast.Union_Type:  kind = "union"
		}
		if kind == "" do continue
		_, _, h_txt := _line_slice_1based(used, s_ln)
		append(&out, Code_Fold_Region{
			start_line  = s_ln,
			end_line    = e_ln,
			kind        = strings.clone(kind, allocator),
			header_text = strings.clone(strings.trim_space(h_txt), allocator),
		})
	}
	return out[:]
}

draw_sticky_scroll_header :: proc(
	dl:        ^im.DrawList,
	win_pos:   im.Vec2,
	win_w:     f32,
	gutter_w:  f32,
	line_h:    f32,
	first_ln:  int,
	folds:     []Code_Fold_Region,
	surface_hovered: bool,
) -> (jump_line: int) {
	if dl == nil || len(folds) == 0 do return 0
	best: ^Code_Fold_Region = nil
	for &fr in folds {
		if fr.start_line < first_ln && first_ln <= fr.end_line {
			if best == nil || fr.start_line > best.start_line {
				best = &fr
			}
		}
	}
	if best == nil do return 0

	p := thm.palette()
	st := thm.studio_tokens()
	bar_h := line_h + 4.0
	bmin := im.Vec2{win_pos.x, win_pos.y}
	bmax := im.Vec2{win_pos.x + win_w - 14.0, win_pos.y + bar_h}
	im.DrawList_AddRectFilled(dl, bmin, bmax, im.GetColorU32ImVec4(thm.with_alpha(st.gutter_bg, 0.96)))
	im.DrawList_AddLine(dl, {bmin.x, bmax.y}, {bmax.x, bmax.y}, im.GetColorU32ImVec4(p.border_subtle), 1.0)
	if gutter_w > 0.0 {
		im.DrawList_AddLine(dl, {bmin.x + gutter_w, bmin.y}, {bmin.x + gutter_w, bmax.y}, im.GetColorU32ImVec4(p.border_subtle), 1.0)
	}
	num_txt := fmt.ctprintf("%d", best.start_line)
	num_sz := im.CalcTextSize(num_txt)
	num_x := gutter_w > 0.0 ? (bmin.x + max(gutter_w - num_sz.x - 10.0, 6.0)) : (bmin.x + 8.0)
	im.DrawList_AddText(dl, {num_x, bmin.y + 2.0}, im.GetColorU32ImVec4(p.text_muted), num_txt)

	content_x := gutter_w > 0.0 ? (bmin.x + gutter_w + 1.0) : (num_x + num_sz.x + 8.0)
	im.DrawList_PushClipRect(dl, {content_x, bmin.y}, bmax, true)
	icon_font := widgets.base_font != nil ? widgets.base_font : im.GetFont()
	icon_px := max(line_h * 0.82, 12.0)
	icon_x := content_x + 6.0
	im.DrawList_AddTextImFontPtr(dl, icon_font, icon_px, {icon_x, bmin.y + (bar_h - icon_px) * 0.5}, im.GetColorU32ImVec4(p.accent), icons.ICON_MD_EXPAND_MORE)
	im.DrawList_AddText(dl, {icon_x + icon_px + 4.0, bmin.y + 2.0}, im.GetColorU32ImVec4(p.accent), fmt.ctprintf("%s", best.header_text))
	im.DrawList_PopClipRect(dl)

	mpos := im.GetIO().MousePos
	if surface_hovered && mpos.x >= bmin.x && mpos.x <= bmax.x && mpos.y >= bmin.y && mpos.y <= bmax.y {
		im.SetMouseCursor(.Hand)
		if im.IsMouseClicked(.Left) {
			return best.start_line
		}
	}
	return 0
}

// =============================================================================
// 3. AST Expand/Shrink Selection (`Ctrl+W` / `Ctrl+Shift+W`) & Smart Enter
// =============================================================================

// Computes strictly nested byte ranges `[start, end]` containing `cursor_pos` from innermost token out to full file.
compute_ast_selection_chain :: proc(src: string, cursor_pos: int, allocator := context.temp_allocator) -> [][2]int {
	out := make([dynamic][2]int, 0, 8, allocator)
	if len(src) == 0 do return out[:]
	pos := clamp(cursor_pos, 0, len(src))

	// 1. Word/ident token under caret
	if id := extract_ident_at(src, pos); id != "" {
		s := pos
		if s == len(src) || !is_odin_ident_char(src[s]) do s = max(s - 1, 0)
		for s > 0 && is_odin_ident_char(src[s - 1]) do s -= 1
		e := s
		for e < len(src) && is_odin_ident_char(src[e]) do e += 1
		if e > s do append(&out, [2]int{s, e})
	}

	// 2. Enclosing parentheses / brackets / quotes
	for pairs in ([3][2]byte{{'(', ')'}, {'[', ']'}, {'{', '}'}}) {
		d := 0
		open_i := -1
		for i := pos - 1; i >= 0; i -= 1 {
			if src[i] == pairs[1] do d += 1
			else if src[i] == pairs[0] {
				if d == 0 { open_i = i; break }
				d -= 1
			}
		}
		if open_i >= 0 {
			d2 := 0
			close_i := -1
			for j := pos; j < len(src); j += 1 {
				if src[j] == pairs[0] do d2 += 1
				else if src[j] == pairs[1] {
					if d2 == 0 { close_i = j + 1; break }
					d2 -= 1
				}
			}
			if close_i > open_i + 1 {
				if open_i + 1 < close_i - 1 do append(&out, [2]int{open_i + 1, close_i - 1})
				append(&out, [2]int{open_i, close_i})
			}
		}
	}

	// 3. Current line trimmed
	ls, le := _line_bounds_at(src, pos)
	if le > ls do append(&out, [2]int{ls, le})

	// 4. Enclosing top-level AST declarations & full file
	arena: mem.Dynamic_Arena
	prev_a := context.allocator
	context.allocator = runtime.default_allocator()
	mem.dynamic_arena_init(&arena)
	context.allocator = prev_a
	defer {
		pa := context.allocator
		context.allocator = runtime.default_allocator()
		mem.dynamic_arena_destroy(&arena)
		context.allocator = pa
	}
	pf, _, _ := parse_odin_in_arena(src, "expand_sel.odin", false, &arena)
	for decl in pf.decls {
		if decl == nil do continue
		ds := clamp(decl.pos.offset, 0, len(src))
		de := clamp(decl.end.offset, ds, len(src))
		if pos >= ds && pos <= de {
			append(&out, [2]int{ds, de})
		}
	}
	append(&out, [2]int{0, len(src)})

	// Sort ascending by span width and deduplicate
	slice.sort_by(out[:], proc(a, b: [2]int) -> bool {
		wa := a[1] - a[0]
		wb := b[1] - b[0]
		if wa != wb do return wa < wb
		return a[0] > b[0]
	})
	dedup := make([dynamic][2]int, 0, len(out), allocator)
	for r in out {
		if r[1] <= r[0] do continue
		if len(dedup) > 0 && dedup[len(dedup) - 1] == r do continue
		append(&dedup, r)
	}
	return dedup[:]
}

// Smart Enter (`Ctrl+Shift+Enter`): closes dangling `(`, `[`, `"` on the current line, opens `{ }`
// block scaffolds for header lines (`if`, `for`, `switch`, `proc`, `struct`, `enum`, `union`),
// or drops cleanly to an indented line below!
compute_smart_enter :: proc(src: string, cursor_pos: int, allocator := context.temp_allocator) -> (updated: string, new_cursor: int, ok: bool) {
	pos := clamp(cursor_pos, 0, len(src))
	ls, le := _line_bounds_at(src, pos)
	line_txt := src[ls:le]

	lead_len := 0
	for lead_len < len(line_txt) && (line_txt[lead_len] == ' ' || line_txt[lead_len] == '\t') {
		lead_len += 1
	}
	indent := line_txt[:lead_len]
	tr := strings.trim_space(line_txt)

	// Balance `(` and `[` and `"` on current line
	p_bal := 0
	b_bal := 0
	in_q := false
	for i := 0; i < len(line_txt); i += 1 {
		c := line_txt[i]
		if c == '"' && (i == 0 || line_txt[i - 1] != '\\') { in_q = !in_q; continue }
		if in_q do continue
		if c == '(' do p_bal += 1
		else if c == ')' && p_bal > 0 do p_bal -= 1
		else if c == '[' do b_bal += 1
		else if c == ']' && b_bal > 0 do b_bal -= 1
	}

	sb := strings.builder_make(0, 64, context.temp_allocator)
	if in_q do strings.write_byte(&sb, '"')
	for _ in 0 ..< b_bal do strings.write_byte(&sb, ']')
	for _ in 0 ..< p_bal do strings.write_byte(&sb, ')')
	close_tail := strings.to_string(sb)

	needs_block := !strings.has_suffix(tr, "{") && (
		strings.has_prefix(tr, "if ") ||
		strings.has_prefix(tr, "for ") ||
		tr == "for" ||
		strings.has_prefix(tr, "switch ") ||
		strings.contains(tr, ":: proc") ||
		strings.contains(tr, ":: struct") ||
		strings.contains(tr, ":: enum") ||
		strings.contains(tr, ":: union"))

	if needs_block {
		ins := fmt.tprintf("%s {{\n%s    \n%s}}", close_tail, indent, indent)
		out := strings.concatenate({src[:le], ins, src[le:]}, allocator)
		caret := le + len(close_tail) + 3 + len(indent) + 4
		return out, caret, true
	}

	ins := fmt.tprintf("%s\n%s", close_tail, indent)
	out := strings.concatenate({src[:le], ins, src[le:]}, allocator)
	return out, le + len(ins), true
}
