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
// 1. AST Code Folding & Sticky Scroll Header
// =============================================================================

Code_Fold_Region :: struct {
	start_line:    int,
	end_line:      int,
	kind:          string,
	header_text:   string,
	collapsed:     bool,
	pinned_open:   bool,
	temp_expanded: bool,
}

compute_ast_fold_regions :: proc(src: string, allocator := context.temp_allocator) -> []Code_Fold_Region {
	out := make([dynamic]Code_Fold_Region, 0, 16, allocator)
	if len(src) == 0 do return out[:]

	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)

	pf, _, used := parse_odin_in_arena(src, "folds.odin", false, &arena)
	seen_start := make(map[int]bool, 32, context.temp_allocator)

	_add_fold :: proc(out: ^[dynamic]Code_Fold_Region, seen: ^map[int]bool, used: string, s_ln, e_ln: int, kind: string, alloc: runtime.Allocator) {
		if e_ln <= s_ln || s_ln < 1 || seen^[s_ln] do return
		seen^[s_ln] = true
		_, _, h_txt := _line_slice_1based(used, s_ln)
		append(out, Code_Fold_Region{
			start_line  = s_ln,
			end_line    = e_ln,
			kind        = strings.clone(kind, alloc),
			header_text = strings.clone(strings.trim_space(h_txt), alloc),
		})
	}

	_collect_stmt_folds :: proc(stmt: ^ast.Stmt, out: ^[dynamic]Code_Fold_Region, seen: ^map[int]bool, used: string, alloc: runtime.Allocator, depth: int) {
		if stmt == nil || depth > 12 do return
		#partial switch s in stmt.derived_stmt {
		case ^ast.Block_Stmt:
			for sub in s.stmts do _collect_stmt_folds(sub, out, seen, used, alloc, depth + 1)
		case ^ast.If_Stmt:
			_add_fold(out, seen, used, max(s.pos.line, 1), max(s.end.line, 1), "if", alloc)
			_collect_stmt_folds(s.body, out, seen, used, alloc, depth + 1)
			_collect_stmt_folds(s.else_stmt, out, seen, used, alloc, depth + 1)
		case ^ast.When_Stmt:
			_add_fold(out, seen, used, max(s.pos.line, 1), max(s.end.line, 1), "when", alloc)
			_collect_stmt_folds(s.body, out, seen, used, alloc, depth + 1)
			_collect_stmt_folds(s.else_stmt, out, seen, used, alloc, depth + 1)
		case ^ast.For_Stmt:
			_add_fold(out, seen, used, max(s.pos.line, 1), max(s.end.line, 1), "for", alloc)
			_collect_stmt_folds(s.body, out, seen, used, alloc, depth + 1)
		case ^ast.Range_Stmt:
			_add_fold(out, seen, used, max(s.pos.line, 1), max(s.end.line, 1), "for", alloc)
			_collect_stmt_folds(s.body, out, seen, used, alloc, depth + 1)
		case ^ast.Switch_Stmt:
			_add_fold(out, seen, used, max(s.pos.line, 1), max(s.end.line, 1), "switch", alloc)
			_collect_stmt_folds(s.body, out, seen, used, alloc, depth + 1)
		case ^ast.Type_Switch_Stmt:
			_add_fold(out, seen, used, max(s.pos.line, 1), max(s.end.line, 1), "switch", alloc)
			_collect_stmt_folds(s.body, out, seen, used, alloc, depth + 1)
		case ^ast.Case_Clause:
			if len(s.body) > 0 {
				for sub in s.body do _collect_stmt_folds(sub, out, seen, used, alloc, depth + 1)
			}
		case ^ast.Value_Decl:
			if len(s.values) > 0 && s.values[0] != nil {
				v0 := s.values[0]
				for v0 != nil {
					if dt, is_dt := v0.derived_expr.(^ast.Distinct_Type); is_dt {
						v0 = dt.type
					} else if pe, is_pe := v0.derived_expr.(^ast.Paren_Expr); is_pe {
						v0 = pe.expr
					} else {
						break
					}
				}
				if v0 != nil {
					#partial switch vv in v0.derived_expr {
					case ^ast.Proc_Lit:
						_add_fold(out, seen, used, max(s.pos.line, 1), max(s.end.line, 1), "proc", alloc)
						_collect_stmt_folds(vv.body, out, seen, used, alloc, depth + 1)
					case ^ast.Struct_Type:
						_add_fold(out, seen, used, max(s.pos.line, 1), max(s.end.line, 1), "struct", alloc)
					case ^ast.Bit_Field_Type:
						_add_fold(out, seen, used, max(s.pos.line, 1), max(s.end.line, 1), "bit_field", alloc)
					case ^ast.Enum_Type:
						_add_fold(out, seen, used, max(s.pos.line, 1), max(s.end.line, 1), "enum", alloc)
					case ^ast.Union_Type:
						_add_fold(out, seen, used, max(s.pos.line, 1), max(s.end.line, 1), "union", alloc)
					}
				}
			}
		}
	}

	// Group consecutive top-level `import` declarations into a single foldable `import` block!
	imp_start := 0
	imp_end   := 0
	_flush_imp_block :: proc(out: ^[dynamic]Code_Fold_Region, seen: ^map[int]bool, used: string, s_ln, e_ln: ^int, alloc: runtime.Allocator) {
		if s_ln^ > 0 && e_ln^ > s_ln^ {
			_add_fold(out, seen, used, s_ln^, e_ln^, "import", alloc)
		}
		s_ln^ = 0
		e_ln^ = 0
	}

	for decl in pf.decls {
		if decl == nil do continue
		if imp, is_imp := decl.derived.(^ast.Import_Decl); is_imp {
			is_l := max(imp.pos.line, 1)
			ie_l := max(imp.end.line, is_l)
			if imp_start == 0 {
				imp_start = is_l
			}
			if ie_l > imp_end {
				imp_end = ie_l
			}
			continue
		}
		_flush_imp_block(&out, &seen_start, used, &imp_start, &imp_end, allocator)

		if fb, is_fb := decl.derived.(^ast.Foreign_Block_Decl); is_fb {
			_add_fold(&out, &seen_start, used, max(fb.pos.line, 1), max(fb.end.line, 1), "foreign", allocator)
			continue
		}
		if ws, is_ws := decl.derived.(^ast.When_Stmt); is_ws {
			_add_fold(&out, &seen_start, used, max(ws.pos.line, 1), max(ws.end.line, 1), "when", allocator)
			_collect_stmt_folds(ws.body, &out, &seen_start, used, allocator, 0)
			_collect_stmt_folds(ws.else_stmt, &out, &seen_start, used, allocator, 0)
			continue
		}

		vd, ok_v := decl.derived.(^ast.Value_Decl)
		if !ok_v || len(vd.names) == 0 || len(vd.values) == 0 do continue
		s_ln := max(vd.pos.line, 1)
		e_ln := max(vd.end.line, s_ln)
		if e_ln <= s_ln do continue

		val0 := vd.values[0]
		for val0 != nil {
			if dt, is_dt := val0.derived_expr.(^ast.Distinct_Type); is_dt {
				val0 = dt.type
			} else if pe, is_pe := val0.derived_expr.(^ast.Paren_Expr); is_pe {
				val0 = pe.expr
			} else {
				break
			}
		}
		if val0 == nil do continue

		kind := ""
		#partial switch v0 in val0.derived_expr {
		case ^ast.Proc_Lit:
			kind = "proc"
			_add_fold(&out, &seen_start, used, s_ln, e_ln, kind, allocator)
			_collect_stmt_folds(v0.body, &out, &seen_start, used, allocator, 0)
			continue
		case ^ast.Proc_Group:     kind = "proc_group"
		case ^ast.Struct_Type:    kind = "struct"
		case ^ast.Enum_Type:      kind = "enum"
		case ^ast.Union_Type:     kind = "union"
		case ^ast.Bit_Field_Type: kind = "bit_field"
		case ^ast.Comp_Lit:       kind = "const"
		}
		if kind == "" do continue
		_add_fold(&out, &seen_start, used, s_ln, e_ln, kind, allocator)
	}
	_flush_imp_block(&out, &seen_start, used, &imp_start, &imp_end, allocator)

	// Unclosed-`}` resilience: if the user temporarily deletes a closing `}` while editing inside
	// a proc/struct, Odin's parser can stretch that declaration's `end_line` to EOF and drop all
	// subsequent declarations. Clamp runaway AST regions before the next column-0 top-level decl
	// and supplement any top-level blocks after the syntax error using a fast lexical brace scan.
	_is_col0_top_decl_line :: proc(line: string) -> (kind: string, ok: bool) {
		if len(line) == 0 do return "", false
		// Must start at column 0 with an identifier char (not whitespace/comment/closing brace)
		c0 := line[0]
		if !((c0 >= 'a' && c0 <= 'z') || (c0 >= 'A' && c0 <= 'Z') || c0 == '_') do return "", false
		if strings.contains(line, ":: proc")       do return "proc", true
		if strings.contains(line, ":: struct")     do return "struct", true
		if strings.contains(line, ":: enum")       do return "enum", true
		if strings.contains(line, ":: union")      do return "union", true
		if strings.contains(line, ":: bit_field")  do return "bit_field", true
		return "", false
	}

	// Collect all column-0 top-level decl line numbers in a single linear pass over `used`.
	top_decl_lines := make([dynamic]int, 0, 32, context.temp_allocator)
	top_decl_kinds := make([dynamic]string, 0, 32, context.temp_allocator)
	{
		ln_no := 1
		rest  := used
		for len(rest) > 0 {
			nl := strings.index_byte(rest, '\n')
			ln_s := nl >= 0 ? rest[:nl] : rest
			rest = nl >= 0 ? rest[nl + 1:] : ""
			ln_s = strings.trim_right(ln_s, "\r")
			if dk, is_d := _is_col0_top_decl_line(ln_s); is_d {
				append(&top_decl_lines, ln_no)
				append(&top_decl_kinds, dk)
			}
			ln_no += 1
		}
	}

	// 1. Clamp any runaway region whose `end_line` swallows a later column-0 top-level declaration.
	for &fr in out {
		for dl in top_decl_lines {
			if dl > fr.start_line && dl <= fr.end_line {
				fr.end_line = max(dl - 1, fr.start_line)
				break
			}
		}
	}
	// Remove any degenerate regions collapsed to a single line by clamping.
	for i := len(out) - 1; i >= 0; i -= 1 {
		if out[i].end_line <= out[i].start_line {
			delete(out[i].kind, allocator)
			delete(out[i].header_text, allocator)
			delete_key(&seen_start, out[i].start_line)
			ordered_remove(&out, i)
		}
	}

	// 2. Supplement any column-0 top-level declarations missed due to an upstream unclosed `}`.
	if len(top_decl_lines) > 0 {
		total_ln := 1
		for bi := 0; bi < len(used); bi += 1 {
			if used[bi] == '\n' do total_ln += 1
		}
		for dl, di in top_decl_lines {
			if seen_start[dl] do continue
			next_dl := di + 1 < len(top_decl_lines) ? top_decl_lines[di + 1] : (total_ln + 1)
			// Find balanced `{ ... }` span within `[dl, next_dl - 1]`
			depth := 0
			saw_open := false
			end_ln := dl
			in_str := false
			in_raw := false
			for scan_ln := dl; scan_ln < next_dl; scan_ln += 1 {
				_, _, ltxt := _line_slice_1based(used, scan_ln)
				for ci := 0; ci < len(ltxt); ci += 1 {
					ch := ltxt[ci]
					if !in_str && !in_raw && ch == '/' && ci + 1 < len(ltxt) && ltxt[ci + 1] == '/' do break
					if !in_raw && ch == '"' && (ci == 0 || ltxt[ci - 1] != '\\') {
						in_str = !in_str
						continue
					}
					if !in_str && ch == '`' {
						in_raw = !in_raw
						continue
					}
					if in_str || in_raw do continue
					if ch == '{' {
						depth += 1
						saw_open = true
					} else if ch == '}' && depth > 0 {
						depth -= 1
						if saw_open && depth == 0 {
							end_ln = scan_ln
							break
						}
					}
				}
				if saw_open && depth == 0 do break
			}
			if saw_open && depth == 0 && end_ln > dl {
				_add_fold(&out, &seen_start, used, dl, end_ln, top_decl_kinds[di], allocator)
			}
		}
	}

	slice.sort_by(out[:], proc(a, b: Code_Fold_Region) -> bool {
		if a.start_line != b.start_line do return a.start_line < b.start_line
		return a.end_line > b.end_line
	})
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
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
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

	// Balance `(`, `[`, `"`, and `` ` `` on current line, respecting `\\` escapes and `//` comments.
	p_bal := 0
	b_bal := 0
	in_q := false
	in_raw := false
	code_end := len(line_txt)
	for i := 0; i < len(line_txt); i += 1 {
		c := line_txt[i]
		if in_raw {
			if c == '`' do in_raw = false
			continue
		}
		if in_q {
			if c == '\\' && i + 1 < len(line_txt) {
				i += 1
				continue
			}
			if c == '"' do in_q = false
			continue
		}
		if c == '/' && i + 1 < len(line_txt) && line_txt[i + 1] == '/' {
			code_end = i
			break
		}
		if c == '"' { in_q = true; continue }
		if c == '`' { in_raw = true; continue }
		if c == '(' do p_bal += 1
		else if c == ')' && p_bal > 0 do p_bal -= 1
		else if c == '[' do b_bal += 1
		else if c == ']' && b_bal > 0 do b_bal -= 1
	}

	sb := strings.builder_make(0, 64, context.temp_allocator)
	if in_q do strings.write_byte(&sb, '"')
	if in_raw do strings.write_byte(&sb, '`')
	for _ in 0 ..< b_bal do strings.write_byte(&sb, ']')
	for _ in 0 ..< p_bal do strings.write_byte(&sb, ')')
	close_tail := strings.to_string(sb)

	code_tr := strings.trim_space(line_txt[:code_end])
	needs_block := !strings.has_suffix(code_tr, "{") && (
		strings.has_prefix(code_tr, "if ") ||
		strings.has_prefix(code_tr, "for ") ||
		code_tr == "for" ||
		strings.has_prefix(code_tr, "switch ") ||
		strings.contains(code_tr, ":: proc") ||
		strings.contains(code_tr, ":: struct") ||
		strings.contains(code_tr, ":: enum") ||
		strings.contains(code_tr, ":: union"))

	if needs_block {
		indent_step := strings.index_byte(indent, '\t') >= 0 ? "\t" : "    "
		ins := fmt.tprintf("%s {{\n%s%s\n%s}}", close_tail, indent, indent_step, indent)
		out := strings.concatenate({src[:le], ins, src[le:]}, allocator)
		caret := le + len(close_tail) + 3 + len(indent) + len(indent_step)
		return out, caret, true
	}

	ins := fmt.tprintf("%s\n%s", close_tail, indent)
	out := strings.concatenate({src[:le], ins, src[le:]}, allocator)
	return out, le + len(ins), true
}
