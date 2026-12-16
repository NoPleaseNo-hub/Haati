package odin_intel

// =============================================================================
// AST CODE ACTIONS & REFACTORING ENGINE (`actions.odin`)
// =============================================================================
// OLS-parity + beyond AST-driven code actions:
//   1. Populate Exhaustive `switch` Cases (Enums, `bit_set`s, AND tagged `union`s!)
//   2. Invert `if` Statement (operators `==`/`!=`, `<`/`>=`, `>`/`<=`, `!x`/`x`, De Morgan `&&`/`||`)
//   3. Extract Procedure with real inferred parameter types, pointer-mutated params, & return types!
//   4. Compiler-Verified Organize Imports (uses CBOR `semantics_unused_imports` when available,
//      groups & sorts `base:` -> `core:` -> `vendor:` -> `haati:` -> `project:` -> relative!)

import "core:fmt"
import "core:odin/ast"
import "core:slice"
import "core:strings"

Code_Action_Kind :: enum u8 {
	Populate_Switch_Cases = 0,
	Invert_If_Statement,
	Extract_Procedure,
	Organize_Imports,
}

Code_Action :: struct {
	title: string,
	kind:  Code_Action_Kind,
	edits: []Text_Edit,
}

// Computes available AST code actions at byte `offset` (or selection `[sel_start, sel_end)`).
get_code_actions :: proc(
	doc:       ^Document,
	index:     ^Package_Index,
	semantics: ^Semantics_Store,
	offset:    int,
	sel_start: int = -1,
	sel_end:   int = -1,
	allocator := context.temp_allocator,
) -> []Code_Action {
	if doc == nil || len(doc.src) == 0 do return nil
	out := make([dynamic]Code_Action, 0, 8, allocator)

	actx, ok := make_analysis_context(doc, index, semantics, offset, .Hover, context.temp_allocator)
	defer if ok do destroy_analysis_context(&actx)
	if ok {
		// 1. Populate switch / type-switch cases
		if act, aok := _action_populate_switch(&actx, allocator); aok {
			append(&out, act)
		}
		// 2. Invert enclosing `if` statement
		if act, aok := _action_invert_if(doc, offset, allocator); aok {
			append(&out, act)
		}
	}

	// 3. Extract Procedure when a non-empty statement selection is provided
	if sel_start >= 0 && sel_end > sel_start {
		if act, aok := plan_extract_procedure(doc, index, semantics, sel_start, sel_end, "extracted_helper", allocator); aok {
			append(&out, act)
		}
	}

	// 4. Organize Imports
	if act, aok := plan_organize_imports(doc, semantics, allocator); aok {
		append(&out, act)
	}

	return out[:]
}

@(private = "file")
_qualify_type_str_for_pkg :: proc(alias: string, t_str: string, alloc := context.temp_allocator, depth := 0) -> string {
	s := strings.trim_space(t_str)
	if s == "" || alias == "" || depth > 8 do return strings.clone(s, alloc)
	// Pointer & multi-pointer prefixes
	if strings.has_prefix(s, "[^]") {
		return fmt.aprintf("[^]%s", _qualify_type_str_for_pkg(alias, s[3:], context.temp_allocator, depth + 1), allocator = alloc)
	}
	if strings.has_prefix(s, "^") {
		return fmt.aprintf("^%s", _qualify_type_str_for_pkg(alias, s[1:], context.temp_allocator, depth + 1), allocator = alloc)
	}
	// Slice / dynamic array / fixed array prefixes: `[...]Elem`
	if strings.has_prefix(s, "[") {
		bd := 0
		close_i := -1
		for bi := 0; bi < len(s); bi += 1 {
			if s[bi] == '[' do bd += 1
			else if s[bi] == ']' {
				bd -= 1
				if bd == 0 { close_i = bi; break }
			}
		}
		if close_i > 0 && close_i + 1 < len(s) {
			pref := s[:close_i + 1]
			elem := _qualify_type_str_for_pkg(alias, s[close_i + 1:], context.temp_allocator, depth + 1)
			return fmt.aprintf("%s%s", pref, elem, allocator = alloc)
		}
		return strings.clone(s, alloc)
	}
	// `map[K]V`
	if strings.has_prefix(s, "map[") {
		bd := 0
		close_i := -1
		for bi := 3; bi < len(s); bi += 1 {
			if s[bi] == '[' do bd += 1
			else if s[bi] == ']' {
				bd -= 1
				if bd == 0 { close_i = bi; break }
			}
		}
		if close_i > 4 && close_i + 1 < len(s) {
			k_s := _qualify_type_str_for_pkg(alias, s[4:close_i], context.temp_allocator, depth + 1)
			v_s := _qualify_type_str_for_pkg(alias, s[close_i + 1:], context.temp_allocator, depth + 1)
			return fmt.aprintf("map[%s]%s", k_s, v_s, allocator = alloc)
		}
		return strings.clone(s, alloc)
	}
	// `bit_set[E]` or `bit_set[E; Backing]`
	if strings.has_prefix(s, "bit_set[") && strings.has_suffix(s, "]") {
		inner := s[len("bit_set[") : len(s) - 1]
		if sc_i := strings.index_byte(inner, ';'); sc_i >= 0 {
			e_s := _qualify_type_str_for_pkg(alias, inner[:sc_i], context.temp_allocator, depth + 1)
			b_s := _qualify_type_str_for_pkg(alias, inner[sc_i + 1:], context.temp_allocator, depth + 1)
			return fmt.aprintf("bit_set[%s; %s]", e_s, b_s, allocator = alloc)
		}
		e_s := _qualify_type_str_for_pkg(alias, inner, context.temp_allocator, depth + 1)
		return fmt.aprintf("bit_set[%s]", e_s, allocator = alloc)
	}
	// Never qualify primitives, builtin types, already-qualified names, or compound syntax (`proc(...)`, `struct{...}`, `matrix[...]`)
	if strings.contains_any(s, ". \t({[") || !is_ident_start(s[0]) || is_odin_primitive_type(s) ||
	   s == "any" || s == "rawptr" || s == "typeid" || s == "string" || s == "cstring" || s == "rune" || s == "byte" {
		return strings.clone(s, alloc)
	}
	return fmt.aprintf("%s.%s", alias, s, allocator = alloc)
}

@(private = "file")
_find_import_alias_for_pkg_dir :: proc(doc: ^Document, actx: ^Analysis_Context, pkg_dir: string) -> string {
	if doc == nil || actx == nil || actx.index == nil || pkg_dir == "" do return ""
	sym_key := canonical_path_key(pkg_dir, context.temp_allocator)
	cur_key := canonical_path_key(actx.cur_pkg_dir, context.temp_allocator)
	if sym_key == "" || sym_key == cur_key do return ""
	for imp in doc.imports {
		if imp.alias == "" do continue
		if idir, ok_id := index_resolve_import_dir(actx.index, imp.full_path, actx.cur_pkg_dir, context.temp_allocator); ok_id &&
		   canonical_path_key(idir, context.temp_allocator) == sym_key {
			return imp.alias
		}
	}
	return ""
}

// -----------------------------------------------------------------------------
// 1. Populate Exhaustive `switch` (Enum / Bit_Set / Tagged Union!)
// -----------------------------------------------------------------------------
@(private = "file")
_action_populate_switch :: proc(actx: ^Analysis_Context, alloc: type_of(context.temp_allocator)) -> (Code_Action, bool) {
	// 1a. Tagged Union `switch v in my_union { ... }`
	if actx.pctx.type_switch_stmt != nil {
		ts := actx.pctx.type_switch_stmt
		if ts.tag == nil || ts.body == nil do return {}, false
		rhs_expr: ^ast.Expr = nil
		if ass, is_a := ts.tag.derived_stmt.(^ast.Assign_Stmt); is_a && len(ass.rhs) > 0 {
			rhs_expr = ass.rhs[0]
		}
		if rhs_expr == nil do return {}, false
		u_sym, uok := resolve_expr_type(actx, rhs_expr)
		if !uok || u_sym == nil do return {}, false
		u_base := unwrap_type_alias(actx, u_sym)
		su, is_u := u_base.value.(Sym_Union)
		if !is_u || len(su.variant_strs) == 0 do return {}, false

		foreign_alias := _find_import_alias_for_pkg_dir(actx.doc, actx, u_base.pkg_dir)

		existing := make(map[string]bool, 8, context.temp_allocator)
		if blk, is_b := ts.body.derived_stmt.(^ast.Block_Stmt); is_b {
			for st in blk.stmts {
				if cc, is_cc := st.derived_stmt.(^ast.Case_Clause); is_cc {
					for item in cc.list {
						existing[compact_ast_expr_text(actx.doc.src, item, context.temp_allocator)] = true
					}
				}
			}
			indent := _line_indent_at(actx.doc.src, ts.pos.offset)
			sb := strings.builder_make(0, 128, context.temp_allocator)
			added := 0
			for raw_vstr in su.variant_strs {
				vstr := foreign_alias != "" ? _qualify_type_str_for_pkg(foreign_alias, raw_vstr, context.temp_allocator) : raw_vstr
				if existing[vstr] do continue
				fmt.sbprintf(&sb, "%scase %s:\n", indent, vstr)
				added += 1
			}
			if added == 0 do return {}, false
			edits := make([]Text_Edit, 1, alloc)
			edits[0] = _make_switch_case_insert_edit(actx.doc.src, blk, strings.to_string(sb), indent, alloc)
			return Code_Action{
				title = fmt.aprintf("Populate %d missing union switch cases", added, allocator = alloc),
				kind  = .Populate_Switch_Cases,
				edits = edits,
			}, true
		}
	}

	// 1b. Value `switch expr { ... }` on Enum or Bit_Set[Enum]
	if actx.pctx.switch_stmt != nil {
		sw := actx.pctx.switch_stmt
		if sw.cond == nil || sw.body == nil do return {}, false
		c_sym, cok := resolve_expr_type(actx, sw.cond)
		if !cok || c_sym == nil do return {}, false
		base_sym := unwrap_type_alias(actx, c_sym)
		is_bitset := base_sym != nil && base_sym.kind == .Bit_Set
		enum_sym := _resolve_enum_for_expected(actx, c_sym)
		if enum_sym == nil do return {}, false
		en, is_en := enum_sym.value.(Sym_Enum)
		if !is_en || len(en.members) == 0 do return {}, false

		existing := make(map[string]bool, 16, context.temp_allocator)
		if blk, is_b := sw.body.derived_stmt.(^ast.Block_Stmt); is_b {
			for st in blk.stmts {
				if cc, is_cc := st.derived_stmt.(^ast.Case_Clause); is_cc {
					for item in cc.list {
						if is_bitset {
							if cl, is_cl := item.derived_expr.(^ast.Comp_Lit); is_cl && len(cl.elems) == 1 && cl.elems[0] != nil {
								if imp, is_imp := cl.elems[0].derived_expr.(^ast.Implicit_Selector_Expr); is_imp && imp.field != nil {
									existing[imp.field.name] = true
								} else if se, is_se := cl.elems[0].derived_expr.(^ast.Selector_Expr); is_se && se.field != nil {
									existing[se.field.name] = true
								}
							}
						} else if imp, is_imp := item.derived_expr.(^ast.Implicit_Selector_Expr); is_imp && imp.field != nil {
							existing[imp.field.name] = true
						} else if se, is_se := item.derived_expr.(^ast.Selector_Expr); is_se && se.field != nil {
							existing[se.field.name] = true
						}
					}
				}
			}
			indent := _line_indent_at(actx.doc.src, sw.pos.offset)
			sb := strings.builder_make(0, 128, context.temp_allocator)
			added := 0
			for m in en.members {
				if existing[m.name] do continue
				if is_bitset {
					fmt.sbprintf(&sb, "%scase {{.%s}}:\n", indent, m.name)
				} else {
					fmt.sbprintf(&sb, "%scase .%s:\n", indent, m.name)
				}
				added += 1
			}
			if added == 0 do return {}, false
			edits := make([]Text_Edit, 1, alloc)
			edits[0] = _make_switch_case_insert_edit(actx.doc.src, blk, strings.to_string(sb), indent, alloc)
			return Code_Action{
				title = fmt.aprintf("Populate %d missing switch cases for %s", added, enum_sym.name, allocator = alloc),
				kind  = .Populate_Switch_Cases,
				edits = edits,
			}, true
		}
	}
	return {}, false
}

@(private = "file")
_make_switch_case_insert_edit :: proc(src: string, blk: ^ast.Block_Stmt, cases_text, indent: string, alloc: type_of(context.temp_allocator)) -> Text_Edit {
	coff := 0
	if blk != nil && len(src) > 0 {
		if blk.close.offset > blk.open.offset && blk.close.offset < len(src) && src[blk.close.offset] == '}' {
			coff = blk.close.offset
		} else {
			c := clamp(blk.end.offset - 1, clamp(blk.open.offset, 0, len(src) - 1), len(src) - 1)
			for c > blk.open.offset && src[c] != '}' {
				c -= 1
			}
			coff = c
		}
	}
	line_s := coff
	for line_s > 0 && src[line_s - 1] != '\n' {
		line_s -= 1
	}
	only_ws := true
	for i := line_s; i < coff; i += 1 {
		if src[i] != ' ' && src[i] != '\t' && src[i] != '\r' {
			only_ws = false
			break
		}
	}
	if only_ws {
		return Text_Edit{start_off = line_s, end_off = line_s, new_text = strings.clone(cases_text, alloc)}
	}
	trim_s := coff
	for trim_s > line_s && (src[trim_s - 1] == ' ' || src[trim_s - 1] == '\t') {
		trim_s -= 1
	}
	return Text_Edit{
		start_off = trim_s,
		end_off   = coff,
		new_text  = strings.concatenate({"\n", cases_text, indent}, alloc),
	}
}

// -----------------------------------------------------------------------------
// 2. Invert `if` Statement
// -----------------------------------------------------------------------------
@(private = "file")
_action_invert_if :: proc(doc: ^Document, offset: int, alloc: type_of(context.temp_allocator)) -> (Code_Action, bool) {
	_If_Finder :: struct {
		off:   int,
		found: ^ast.If_Stmt,
	}
	fnd := _If_Finder{off = offset}
	v := ast.Visitor{
		data = &fnd,
		visit = proc(vis: ^ast.Visitor, n: ^ast.Node) -> ^ast.Visitor {
			if n == nil || !node_contains_offset(n, (^_If_Finder)(vis.data).off) do return nil
			if ifs, is_if := n.derived.(^ast.If_Stmt); is_if {
				(^_If_Finder)(vis.data).found = ifs
			}
			return vis
		},
	}
	for d in doc.ast_file.decls {
		if d != nil do ast.walk(&v, d)
	}
	ifs := fnd.found
	if ifs == nil || ifs.cond == nil || ifs.body == nil do return {}, false
	// Skip `else if` chains for safety
	if ifs.else_stmt != nil {
		if _, is_elif := ifs.else_stmt.derived_stmt.(^ast.If_Stmt); is_elif do return {}, false
	}

	inv_cond := _invert_bool_expr(doc.src, ifs.cond, context.temp_allocator)
	_has_do_kw :: #force_inline proc(s: string) -> bool {
		return len(s) >= 2 && s[:2] == "do" && (len(s) == 2 || s[2] == ' ' || s[2] == '\t' || s[2] == '\r' || s[2] == '\n')
	}
	_fmt_if_branch :: proc(src: string, stmt: ^ast.Stmt) -> (txt: string, is_do: bool) {
		if stmt == nil do return "", false
		raw := strings.trim_space(ast_slice(src, stmt))
		if raw == "" do return "", false
		if blk, is_blk := stmt.derived_stmt.(^ast.Block_Stmt); is_blk && blk.uses_do {
			if !_has_do_kw(raw) {
				return fmt.tprintf("do %s", raw), true
			}
			return raw, true
		}
		return raw, _has_do_kw(raw)
	}
	body_a, _ := _fmt_if_branch(doc.src, ifs.body)
	if inv_cond == "" || body_a == "" do return {}, false

	// Note: Odin's parser sets `ifs.pos.offset` at the `if` keyword (AFTER any `lbl:`),
	// so leaving `doc.src[:ifs.pos.offset]` untouched preserves `lbl:` without duplicating it!
	init_prefix := ""
	if ifs.init != nil {
		init_prefix = fmt.tprintf("%s; ", ast_slice(doc.src, ifs.init))
	}
	new_if := ""
	if ifs.else_stmt == nil {
		new_if = fmt.aprintf("if %s%s %s", init_prefix, inv_cond, body_a, allocator = alloc)
	} else {
		body_b, b_is_do := _fmt_if_branch(doc.src, ifs.else_stmt)
		if body_b == "" do return {}, false
		if b_is_do {
			// In Odin, `else` cannot follow `do <stmt>` on the same line.
			line_s := clamp(ifs.pos.offset, 0, len(doc.src))
			for line_s > 0 && doc.src[line_s - 1] != '\n' do line_s -= 1
			ind_e := line_s
			for ind_e < len(doc.src) && (doc.src[ind_e] == ' ' || doc.src[ind_e] == '\t') do ind_e += 1
			ind := doc.src[line_s:ind_e]
			new_if = fmt.aprintf("if %s%s %s\n%selse %s", init_prefix, inv_cond, body_b, ind, body_a, allocator = alloc)
		} else {
			new_if = fmt.aprintf("if %s%s %s else %s", init_prefix, inv_cond, body_b, body_a, allocator = alloc)
		}
	}
	edits := make([]Text_Edit, 1, alloc)
	edits[0] = Text_Edit{
		start_off = ifs.pos.offset,
		end_off   = ifs.end.offset,
		new_text  = new_if,
	}
	return Code_Action{
		title = strings.clone("Invert `if` statement", alloc),
		kind  = .Invert_If_Statement,
		edits = edits,
	}, true
}

@(private = "file")
_invert_bool_expr :: proc(src: string, expr: ^ast.Expr, alloc: type_of(context.temp_allocator), wrap_or: bool = false) -> string {
	if expr == nil do return ""
	#partial switch e in expr.derived_expr {
	case ^ast.Paren_Expr:
		return _invert_bool_expr(src, e.expr, alloc, wrap_or)
	case ^ast.Unary_Expr:
		if e.op.kind == .Not && e.expr != nil {
			inner := strings.trim_space(ast_slice(src, e.expr))
			if wrap_or {
				if bin, is_bin := e.expr.derived_expr.(^ast.Binary_Expr); is_bin && bin.op.kind == .Cmp_Or {
					return fmt.aprintf("(%s)", inner, allocator = alloc)
				}
			}
			return strings.clone(inner, alloc)
		}
	case ^ast.Binary_Expr:
		l := ast_slice(src, e.left)
		r := ast_slice(src, e.right)
		#partial switch e.op.kind {
		case .Cmp_Eq: return fmt.aprintf("%s != %s", l, r, allocator = alloc)
		case .Not_Eq: return fmt.aprintf("%s == %s", l, r, allocator = alloc)
		case .Lt:     return fmt.aprintf("%s >= %s", l, r, allocator = alloc)
		case .Lt_Eq:  return fmt.aprintf("%s > %s", l, r, allocator = alloc)
		case .Gt:     return fmt.aprintf("%s <= %s", l, r, allocator = alloc)
		case .Gt_Eq:  return fmt.aprintf("%s < %s", l, r, allocator = alloc)
		case .In:     return fmt.aprintf("%s not_in %s", l, r, allocator = alloc)
		case .Not_In: return fmt.aprintf("%s in %s", l, r, allocator = alloc)
		case .Cmp_And:
			l_inv := _invert_bool_expr(src, e.left, context.temp_allocator, false)
			r_inv := _invert_bool_expr(src, e.right, context.temp_allocator, false)
			if wrap_or {
				return fmt.aprintf("(%s || %s)", l_inv, r_inv, allocator = alloc)
			}
			return fmt.aprintf("%s || %s", l_inv, r_inv, allocator = alloc)
		case .Cmp_Or:
			l_inv := _invert_bool_expr(src, e.left, context.temp_allocator, true)
			r_inv := _invert_bool_expr(src, e.right, context.temp_allocator, true)
			return fmt.aprintf("%s && %s", l_inv, r_inv, allocator = alloc)
		}
	}
	raw := strings.trim_space(ast_slice(src, expr))
	return fmt.aprintf("!(%s)", raw, allocator = alloc)
}

// -----------------------------------------------------------------------------
// 3. Extract Procedure (with real inferred param types, `^T` mutation detection, & returns!)
// -----------------------------------------------------------------------------
plan_extract_procedure :: proc(
	doc:       ^Document,
	index:     ^Package_Index,
	semantics: ^Semantics_Store,
	sel_start: int,
	sel_end:   int,
	proc_name: string = "extracted_helper",
	allocator := context.temp_allocator,
) -> (Code_Action, bool) {
	if doc == nil || sel_start < 0 || sel_end <= sel_start || sel_end > len(doc.src) do return {}, false
	selected_txt := strings.trim_space(doc.src[sel_start:sel_end])
	if len(selected_txt) == 0 do return {}, false

	actx, ok := make_analysis_context(doc, index, semantics, sel_start, .Hover, context.temp_allocator)
	if !ok || actx.pctx.enclosing_proc == nil {
		if ok do destroy_analysis_context(&actx)
		return {}, false
	}
	defer destroy_analysis_context(&actx)
	encl := actx.pctx.enclosing_proc

	// Find enclosing top-level declaration end so we insert the new proc right after it
	insert_after_off := len(doc.src)
	for decl in doc.ast_file.decls {
		if decl != nil && node_contains_offset(decl, sel_start) {
			insert_after_off = clamp(decl.end.offset, 0, len(doc.src))
			break
		}
	}

	// Find the innermost enclosing Block_Stmt / Case_Clause containing `[sel_start, sel_end]`
	// so only top-level declarations of that block can escape as return values.
	_Find_Sel_Scope :: struct {
		sel_s, sel_e: int,
		best_block:   ^ast.Node,
		best_span:    int,
	}
	fscope := _Find_Sel_Scope{sel_s = sel_start, sel_e = sel_end, best_span = max(int)}
	fvis := ast.Visitor{
		data = &fscope,
		visit = proc(vis: ^ast.Visitor, n: ^ast.Node) -> ^ast.Visitor {
			if n == nil do return nil
			fs := (^_Find_Sel_Scope)(vis.data)
			if n.pos.offset <= fs.sel_s && n.end.offset >= fs.sel_e {
				#partial switch _ in n.derived {
				case ^ast.Block_Stmt, ^ast.Case_Clause:
					span := n.end.offset - n.pos.offset
					if span < fs.best_span {
						fs.best_span  = span
						fs.best_block = n
					}
				}
			}
			return vis
		},
	}
	ast.walk(&fvis, encl.body)
	if fscope.best_block == nil do return {}, false

	// Validate that `[sel_start, sel_end]` covers one or more COMPLETE AST statements inside `best_block`
	// (rejecting expression slices like `a + b` inside `x := a + b` or partial blocks like `if c { x = 1`).
	trim_s := sel_start
	trim_e := sel_end
	for trim_s < trim_e && (doc.src[trim_s] == ' ' || doc.src[trim_s] == '\t' || doc.src[trim_s] == '\r' || doc.src[trim_s] == '\n' || doc.src[trim_s] == ';') {
		trim_s += 1
	}
	for trim_e > trim_s && (doc.src[trim_e - 1] == ' ' || doc.src[trim_e - 1] == '\t' || doc.src[trim_e - 1] == '\r' || doc.src[trim_e - 1] == '\n' || doc.src[trim_e - 1] == ';') {
		trim_e -= 1
	}
	if trim_s >= trim_e do return {}, false

	_is_ws_semi_or_comments :: proc(s: string) -> bool {
		i := 0
		n := len(s)
		for i < n {
			c := s[i]
			if c == ' ' || c == '\t' || c == '\r' || c == '\n' || c == ';' {
				i += 1
				continue
			}
			if c == '/' && i + 1 < n && s[i + 1] == '/' {
				i += 2
				for i < n && s[i] != '\n' do i += 1
				continue
			}
			if c == '/' && i + 1 < n && s[i + 1] == '*' {
				i += 2
				d := 1
				for i < n && d > 0 {
					if s[i] == '/' && i + 1 < n && s[i + 1] == '*' { d += 1; i += 2 }
					else if s[i] == '*' && i + 1 < n && s[i + 1] == '/' { d -= 1; i += 2 }
					else { i += 1 }
				}
				if d > 0 do return false
				continue
			}
			return false
		}
		return true
	}

	top_sel_decls := make(map[^ast.Value_Decl]bool, 8, context.temp_allocator)
	block_stmts: []^ast.Stmt
	#partial switch blk in fscope.best_block.derived {
	case ^ast.Block_Stmt:
		block_stmts = blk.stmts
	case ^ast.Case_Clause:
		block_stmts = blk.body
	}
	first_st_off := max(int)
	last_st_end  := -1
	matched_stmts := 0
	for st in block_stmts {
		if st == nil do continue
		if st.end.offset <= trim_s || st.pos.offset >= trim_e do continue
		// Any overlapping statement MUST lie completely within `[trim_s, trim_e]`.
		if st.pos.offset < trim_s || st.end.offset > trim_e {
			return {}, false
		}
		matched_stmts += 1
		if st.pos.offset < first_st_off do first_st_off = st.pos.offset
		if st.end.offset > last_st_end  do last_st_end  = st.end.offset
		if vd, ok_v := st.derived_stmt.(^ast.Value_Decl); ok_v {
			top_sel_decls[vd] = true
		}
	}
	if matched_stmts == 0 || first_st_off < trim_s || last_st_end > trim_e {
		return {}, false
	}
	if !_is_ws_semi_or_comments(doc.src[trim_s:first_st_off]) || !_is_ws_semi_or_comments(doc.src[last_st_end:trim_e]) {
		return {}, false
	}

	// Collect identifiers referenced inside selection, mutated inside selection, declared inside selection, and used after selection
	// with lexical block scoping so inner shadowed `x := ...` never hides outer captures or corrupts post-selection liveness.
	_Ext_Scan :: struct {
		sel_s, sel_e:         int,
		after_end:            int,
		top_sel_decls:        map[^ast.Value_Decl]bool,
		used_in_sel:          map[string]bool,
		direct_mut_in_sel:    map[string]bool, // bare `x = ...` or `&x` (can promote `^T` -> `^^T`)
		field_mut_in_sel:     map[string]bool, // `x.f = ...` (needs `^T` unless already `^`)
		index_mutated_in_sel: map[string]bool, // `x[i] = ...` (needs `^T` unless ref-like `^`/`[]`/`[^]`/`[dynamic]`)
		decl_in_sel:          map[string]^ast.Expr,
		sel_scopes:           [dynamic]map[string]bool,
		after_scopes:         [dynamic]map[string]bool,
		used_after_sel:       map[string]bool,
		order_in:             [dynamic]string,
		order_out:            [dynamic]string,
		sel_idents:           [dynamic]^ast.Ident,
		first_after_off:      int,
		sel_loop_depth:       int,
		sel_switch_depth:     int,
		has_forbidden_cf:     bool,
	}
	after_end_off := encl.end.offset
	if fscope.best_block != nil && fscope.best_block.end.offset > sel_end {
		after_end_off = fscope.best_block.end.offset
	}
	scan := _Ext_Scan{
		sel_s                = sel_start,
		sel_e                = sel_end,
		after_end            = after_end_off,
		top_sel_decls        = top_sel_decls,
		used_in_sel          = make(map[string]bool, 16, context.temp_allocator),
		direct_mut_in_sel    = make(map[string]bool, 8, context.temp_allocator),
		field_mut_in_sel     = make(map[string]bool, 8, context.temp_allocator),
		index_mutated_in_sel = make(map[string]bool, 8, context.temp_allocator),
		decl_in_sel          = make(map[string]^ast.Expr, 8, context.temp_allocator),
		sel_scopes           = make([dynamic]map[string]bool, 0, 8, context.temp_allocator),
		after_scopes         = make([dynamic]map[string]bool, 0, 8, context.temp_allocator),
		used_after_sel       = make(map[string]bool, 16, context.temp_allocator),
		order_in             = make([dynamic]string, 0, 8, context.temp_allocator),
		order_out            = make([dynamic]string, 0, 4, context.temp_allocator),
		sel_idents           = make([dynamic]^ast.Ident, 0, 32, context.temp_allocator),
	}
	append(&scan.sel_scopes, make(map[string]bool, 8, context.temp_allocator))
	append(&scan.after_scopes, make(map[string]bool, 8, context.temp_allocator))

	v := ast.Visitor{
		data = &scan,
		visit = proc(vis: ^ast.Visitor, n: ^ast.Node) -> ^ast.Visitor {
			if n == nil do return nil
			sc := (^_Ext_Scan)(vis.data)
			in_sel := n.pos.offset >= sc.sel_s && n.end.offset <= sc.sel_e
			after_sel := n.pos.offset >= sc.sel_e && n.end.offset <= sc.after_end

			is_in_scopes :: proc(scopes: []map[string]bool, name: string) -> bool {
				for si := len(scopes) - 1; si >= 0; si -= 1 {
					if scopes[si][name] do return true
				}
				return false
			}
			mark_in_scopes :: proc(scopes: ^[dynamic]map[string]bool, name: string) {
				if len(scopes^) > 0 && name != "" && name != "_" {
					scopes^[len(scopes^) - 1][name] = true
				}
			}
			push_scope :: proc(scopes: ^[dynamic]map[string]bool) {
				append(scopes, make(map[string]bool, 8, context.temp_allocator))
			}
			pop_scope :: proc(scopes: ^[dynamic]map[string]bool) {
				if len(scopes^) > 1 do pop(scopes)
			}

			_LHS_Kind :: enum u8 { Direct, Field, Index_Or_Deref }
			_unwrap_lhs_base :: proc(e: ^ast.Expr) -> (id: ^ast.Ident, kind: _LHS_Kind) {
				cur := e
				kind = .Direct
				for cur != nil {
					#partial switch x in cur.derived_expr {
					case ^ast.Ident:         return x, kind
					case ^ast.Selector_Expr: if kind == .Direct do kind = .Field; cur = x.expr
					case ^ast.Index_Expr:    kind = .Index_Or_Deref; cur = x.expr
					case ^ast.Slice_Expr:    kind = .Index_Or_Deref; cur = x.expr
					case ^ast.Deref_Expr:    kind = .Index_Or_Deref; cur = x.expr
					case ^ast.Paren_Expr:    cur = x.expr
					case:                    return nil, .Direct
					}
				}
				return nil, .Direct
			}

			#partial switch d in n.derived {
			case ^ast.Proc_Lit:
				// Nested non-capturing Odin proc literals own their own return/defer/branch/locals.
				if in_sel do return nil
			case ^ast.Return_Stmt, ^ast.Or_Return_Expr, ^ast.Defer_Stmt:
				if in_sel {
					sc.has_forbidden_cf = true
					return nil
				}
			case ^ast.Branch_Stmt:
				if in_sel {
					is_cont := d.tok.kind == .Continue
					ok_depth := sc.sel_loop_depth > 0 if is_cont else (sc.sel_loop_depth > 0 || sc.sel_switch_depth > 0)
					if !ok_depth || d.label != nil {
						sc.has_forbidden_cf = true
					}
				}
				return nil
			case ^ast.Or_Branch_Expr:
				if in_sel {
					is_cont := d.token.kind == .Or_Continue
					ok_depth := sc.sel_loop_depth > 0 if is_cont else (sc.sel_loop_depth > 0 || sc.sel_switch_depth > 0)
					if !ok_depth || d.label != nil {
						sc.has_forbidden_cf = true
						return nil
					}
				}
				if d.expr != nil do ast.walk(vis, d.expr)
				return nil
			case ^ast.Selector_Call_Expr:
				// Walk `d.call` only so `x->foo()` doesn't double-visit `d.expr` (`x^^->foo()`).
				ast.walk(vis, d.call)
				return nil
			case ^ast.Selector_Expr:
				ast.walk(vis, d.expr)
				return nil
			case ^ast.Implicit_Selector_Expr:
				return nil
			case ^ast.Field_Value:
				ast.walk(vis, d.value)
				return nil
			case ^ast.Field:
				// Skip declaration-name identifiers in local structs/proc types (`Tmp :: struct { x: int }`).
				if d.type != nil do ast.walk(vis, d.type)
				if d.default_value != nil do ast.walk(vis, d.default_value)
				return nil
			case ^ast.Enum_Type:
				if d.base_type != nil do ast.walk(vis, d.base_type)
				for ef in d.fields {
					if fv, is_fv := ef.derived_expr.(^ast.Field_Value); is_fv && fv.value != nil {
						ast.walk(vis, fv.value)
					}
				}
				return nil
			case ^ast.Bit_Field_Field:
				if d.type != nil do ast.walk(vis, d.type)
				if d.bit_size != nil do ast.walk(vis, d.bit_size)
				return nil
			case ^ast.Block_Stmt:
				if in_sel || after_sel {
					sp := &sc.sel_scopes if in_sel else &sc.after_scopes
					push_scope(sp)
					defer pop_scope(sp)
					for st in d.stmts do ast.walk(vis, st)
					return nil
				}
			case ^ast.If_Stmt:
				if in_sel || after_sel {
					sp := &sc.sel_scopes if in_sel else &sc.after_scopes
					push_scope(sp)
					defer pop_scope(sp)
					if d.init != nil do ast.walk(vis, d.init)
					if d.cond != nil do ast.walk(vis, d.cond)
					if d.body != nil do ast.walk(vis, d.body)
					if d.else_stmt != nil do ast.walk(vis, d.else_stmt)
					return nil
				}
			case ^ast.For_Stmt:
				if in_sel || after_sel {
					sp := &sc.sel_scopes if in_sel else &sc.after_scopes
					push_scope(sp)
					defer pop_scope(sp)
					if d.init != nil do ast.walk(vis, d.init)
					if d.cond != nil do ast.walk(vis, d.cond)
					if d.post != nil do ast.walk(vis, d.post)
					if in_sel do sc.sel_loop_depth += 1
					if d.body != nil do ast.walk(vis, d.body)
					if in_sel do sc.sel_loop_depth -= 1
					return nil
				}
			case ^ast.Range_Stmt:
				if in_sel || after_sel {
					sp := &sc.sel_scopes if in_sel else &sc.after_scopes
					push_scope(sp)
					defer pop_scope(sp)
					if d.init != nil do ast.walk(vis, d.init)
					if d.expr != nil do ast.walk(vis, d.expr)
					for val in d.vals {
						if val == nil do continue
						cur := val
						if u, is_u := cur.derived_expr.(^ast.Unary_Expr); is_u && u.expr != nil do cur = u.expr
						if id, is_id := cur.derived_expr.(^ast.Ident); is_id do mark_in_scopes(sp, id.name)
					}
					if in_sel do sc.sel_loop_depth += 1
					if d.body != nil do ast.walk(vis, d.body)
					if in_sel do sc.sel_loop_depth -= 1
					return nil
				}
			case ^ast.Unroll_Range_Stmt:
				if in_sel || after_sel {
					sp := &sc.sel_scopes if in_sel else &sc.after_scopes
					push_scope(sp)
					defer pop_scope(sp)
					if d.expr != nil do ast.walk(vis, d.expr)
					for val in ([2]^ast.Expr{d.val0, d.val1}) {
						if val == nil do continue
						cur := val
						if u, is_u := cur.derived_expr.(^ast.Unary_Expr); is_u && u.expr != nil do cur = u.expr
						if id, is_id := cur.derived_expr.(^ast.Ident); is_id do mark_in_scopes(sp, id.name)
					}
					if in_sel do sc.sel_loop_depth += 1
					if d.body != nil do ast.walk(vis, d.body)
					if in_sel do sc.sel_loop_depth -= 1
					return nil
				}
			case ^ast.Switch_Stmt:
				if in_sel || after_sel {
					sp := &sc.sel_scopes if in_sel else &sc.after_scopes
					push_scope(sp)
					defer pop_scope(sp)
					if d.init != nil do ast.walk(vis, d.init)
					if d.cond != nil do ast.walk(vis, d.cond)
					if in_sel do sc.sel_switch_depth += 1
					if d.body != nil do ast.walk(vis, d.body)
					if in_sel do sc.sel_switch_depth -= 1
					return nil
				}
			case ^ast.Type_Switch_Stmt:
				if in_sel || after_sel {
					sp := &sc.sel_scopes if in_sel else &sc.after_scopes
					push_scope(sp)
					defer pop_scope(sp)
					if d.tag != nil {
						if asg, is_a := d.tag.derived_stmt.(^ast.Assign_Stmt); is_a {
							for r in asg.rhs do ast.walk(vis, r)
							for l in asg.lhs {
								if l == nil do continue
								cur := l
								if u, is_u := cur.derived_expr.(^ast.Unary_Expr); is_u do cur = u.expr
								if id, is_id := cur.derived_expr.(^ast.Ident); is_id do mark_in_scopes(sp, id.name)
							}
						} else {
							ast.walk(vis, d.tag)
						}
					}
					if in_sel do sc.sel_switch_depth += 1
					if d.body != nil do ast.walk(vis, d.body)
					if in_sel do sc.sel_switch_depth -= 1
					return nil
				}
			case ^ast.Value_Decl:
				if in_sel {
					// Walk type & RHS BEFORE marking LHS declared so `x := x + 1` still captures outer `x`!
					if d.type != nil do ast.walk(vis, d.type)
					for val in d.values do ast.walk(vis, val)
					is_top := d in sc.top_sel_decls
					for nm, i in d.names {
						if id, is_id := nm.derived_expr.(^ast.Ident); is_id && id.name != "_" {
							mark_in_scopes(&sc.sel_scopes, id.name)
							if is_top && (id.name not_in sc.decl_in_sel) {
								sc.decl_in_sel[id.name] = d.type != nil ? d.type : (i < len(d.values) ? d.values[i] : nil)
								append(&sc.order_out, id.name)
							}
						}
					}
					return nil
				} else if after_sel {
					// Walk RHS values BEFORE marking LHS names as redeclared in the current lexical block scope.
					if d.type != nil do ast.walk(vis, d.type)
					for val in d.values do ast.walk(vis, val)
					for nm in d.names {
						if id, is_id := nm.derived_expr.(^ast.Ident); is_id && id.name != "_" {
							mark_in_scopes(&sc.after_scopes, id.name)
						}
					}
					return nil
				}
			case ^ast.Unary_Expr:
				if in_sel && d.op.kind == .And {
					if id, kind := _unwrap_lhs_base(d.expr); id != nil && id.name != "_" && !is_in_scopes(sc.sel_scopes[:], id.name) {
						switch kind {
						case .Direct:         sc.direct_mut_in_sel[id.name] = true
						case .Field:          sc.field_mut_in_sel[id.name] = true
						case .Index_Or_Deref: sc.index_mutated_in_sel[id.name] = true
						}
					}
				}
			case ^ast.Assign_Stmt:
				if in_sel {
					for lhs in d.lhs {
						if id, kind := _unwrap_lhs_base(lhs); id != nil && id.name != "_" && !is_in_scopes(sc.sel_scopes[:], id.name) {
							switch kind {
							case .Direct:         sc.direct_mut_in_sel[id.name] = true
							case .Field:          sc.field_mut_in_sel[id.name] = true
							case .Index_Or_Deref: sc.index_mutated_in_sel[id.name] = true
							}
						}
					}
				}
			case ^ast.Ident:
				if in_sel && d.name != "_" {
					if !is_in_scopes(sc.sel_scopes[:], d.name) {
						append(&sc.sel_idents, d)
						if !sc.used_in_sel[d.name] {
							sc.used_in_sel[d.name] = true
							append(&sc.order_in, d.name)
						}
					}
				} else if after_sel && d.name != "_" && !is_in_scopes(sc.after_scopes[:], d.name) {
					sc.used_after_sel[d.name] = true
					if sc.first_after_off == 0 || d.pos.offset < sc.first_after_off {
						sc.first_after_off = d.pos.offset
					}
				}
			}
			return vis
		},
	}
	ast.walk(&v, encl.body)
	if scan.has_forbidden_cf do return {}, false

	_qualify_inferred_type :: proc(doc: ^Document, actx: ^Analysis_Context, sym: ^Symbol, alloc := context.temp_allocator) -> string {
		if sym == nil do return "any"
		t_str := format_symbol_type(sym^, alloc)
		if sym.kind != .Basic && sym.kind != .Untyped {
			if alias := _find_import_alias_for_pkg_dir(doc, actx, sym.pkg_dir); alias != "" {
				return _qualify_type_str_for_pkg(alias, t_str, alloc)
			}
		}
		return t_str
	}

	// Build parameter list from outer locals captured inside selection.
	// Only mutable non-parameter outer locals mutated directly (or value fixed arrays mutated by index)
	// are passed as `^T` and dereferenced in the extracted body; procedure params & reference containers
	// (`[]T`, `[^]T`, `map[K]V`, `^T`) are never passed via `&nm`.
	params_sig := strings.builder_make(0, 64, context.temp_allocator)
	call_args  := strings.builder_make(0, 64, context.temp_allocator)
	ptr_rewritten := make(map[string]bool, 8, context.temp_allocator)
	p_cnt := 0
	for nm in scan.order_in {
		loc, is_outer := actx.locals[nm]
		if !is_outer do continue
		// Local constants (`MAX :: 10`), local types (`Tmp :: struct{}`), and nested procs (`helper :: proc(){}`)
		// cannot be passed as runtime parameters and are out of scope in a top-level extracted procedure.
		if !loc.is_mutable && !loc.is_param {
			return {}, false
		}
		t_str := "any"
		if loc.type_expr != nil {
			t_str = compact_ast_expr_text(doc.src, loc.type_expr, context.temp_allocator)
		} else if sym, sok := resolve_ident_symbol(&actx, nm); sok && sym != nil {
			t_str = _qualify_inferred_type(doc, &actx, sym, context.temp_allocator)
		}
		if loc.is_by_ptr && !strings.has_prefix(t_str, "^") {
			t_str = fmt.tprintf("^%s", t_str)
		}
		is_ptr_t    := strings.has_prefix(t_str, "^")
		is_ref_like := is_ptr_t || strings.has_prefix(t_str, "[]") || strings.has_prefix(t_str, "[^]") || strings.has_prefix(t_str, "[dynamic")
		needs_ptr   := !loc.is_param && (
			scan.direct_mut_in_sel[nm] ||
			(scan.field_mut_in_sel[nm] && !is_ptr_t) ||
			(scan.index_mutated_in_sel[nm] && !is_ref_like))
		if needs_ptr {
			ptr_rewritten[nm] = true
		}
		if p_cnt > 0 {
			strings.write_string(&params_sig, ", ")
			strings.write_string(&call_args, ", ")
		}
		if needs_ptr {
			fmt.sbprintf(&params_sig, "%s: ^%s", nm, t_str)
			fmt.sbprintf(&call_args, "&%s", nm)
		} else if loc.is_param_by_ptr {
			fmt.sbprintf(&params_sig, "#by_ptr %s: %s", nm, t_str)
			strings.write_string(&call_args, nm)
		} else {
			fmt.sbprintf(&params_sig, "%s: %s", nm, t_str)
			strings.write_string(&call_args, nm)
		}
		p_cnt += 1
	}

	// Rewrite mutated value-param identifier occurrences inside the extracted body to `nm^`
	body_txt := selected_txt
	if len(ptr_rewritten) > 0 {
		raw_sel := doc.src[sel_start:sel_end]
		deref_edits := make([dynamic]Text_Edit, 0, len(scan.sel_idents), context.temp_allocator)
		seen_offs := make(map[int]bool, len(scan.sel_idents), context.temp_allocator)
		for id in scan.sel_idents {
			if !ptr_rewritten[id.name] do continue
			rel_s := id.pos.offset - sel_start
			rel_e := id.end.offset - sel_start
			if rel_s >= 0 && rel_e >= rel_s && rel_e <= len(raw_sel) && !seen_offs[rel_s] {
				seen_offs[rel_s] = true
				append(&deref_edits, Text_Edit{
					start_off = rel_s,
					end_off   = rel_e,
					new_text  = fmt.tprintf("%s^", id.name),
				})
			}
		}
		if len(deref_edits) > 0 {
			body_txt = strings.trim_space(apply_text_edits(raw_sel, deref_edits[:], context.temp_allocator))
		}
	}

	// Build return list from variables declared inside selection and referenced after selection!
	ret_types := strings.builder_make(0, 64, context.temp_allocator)
	ret_names := strings.builder_make(0, 64, context.temp_allocator)
	r_cnt := 0
	// Also grab post-selection analysis context (strictly after the last selected initializer) so we infer exact types of vars declared inside selection!
	post_sel_off := scan.first_after_off if scan.first_after_off > 0 else min(sel_end + 1, max(encl.end.offset - 1, sel_start))
	actx_end, ok_end := make_analysis_context(doc, index, semantics, post_sel_off, .Hover, context.temp_allocator)
	defer if ok_end do destroy_analysis_context(&actx_end)
	for nm in scan.order_out {
		if !scan.used_after_sel[nm] do continue
		t_str := "any"
		if ok_end {
			if sym, sok := resolve_ident_symbol(&actx_end, nm); sok && sym != nil {
				t_str = _qualify_inferred_type(doc, &actx_end, sym, context.temp_allocator)
			}
		}
		if r_cnt > 0 {
			strings.write_string(&ret_types, ", ")
			strings.write_string(&ret_names, ", ")
		}
		strings.write_string(&ret_types, t_str)
		strings.write_string(&ret_names, nm)
		r_cnt += 1
	}

	call_stmt := ""
	ret_sig   := ""
	ret_tail  := ""
	if r_cnt == 0 {
		call_stmt = fmt.tprintf("%s(%s)", proc_name, strings.to_string(call_args))
	} else if r_cnt == 1 {
		call_stmt = fmt.tprintf("%s := %s(%s)", strings.to_string(ret_names), proc_name, strings.to_string(call_args))
		ret_sig   = fmt.tprintf(" -> %s", strings.to_string(ret_types))
		ret_tail  = fmt.tprintf("\n\treturn %s", strings.to_string(ret_names))
	} else {
		call_stmt = fmt.tprintf("%s := %s(%s)", strings.to_string(ret_names), proc_name, strings.to_string(call_args))
		ret_sig   = fmt.tprintf(" -> (%s)", strings.to_string(ret_types))
		ret_tail  = fmt.tprintf("\n\treturn %s", strings.to_string(ret_names))
	}

	new_proc := fmt.tprintf("\n\n%s :: proc(%s)%s {{\n\t%s%s\n}}\n", proc_name, strings.to_string(params_sig), ret_sig, body_txt, ret_tail)

	edits := make([]Text_Edit, 2, allocator)
	edits[0] = Text_Edit{start_off = insert_after_off, end_off = insert_after_off, new_text = strings.clone(new_proc, allocator)}
	edits[1] = Text_Edit{start_off = sel_start, end_off = sel_end, new_text = strings.clone(call_stmt, allocator)}

	return Code_Action{
		title = fmt.aprintf("Extract procedure `%s`", proc_name, allocator = allocator),
		kind  = .Extract_Procedure,
		edits = edits,
	}, true
}

// -----------------------------------------------------------------------------
// 4. Compiler-Verified Organize Imports
// -----------------------------------------------------------------------------
plan_organize_imports :: proc(
	doc:       ^Document,
	semantics: ^Semantics_Store,
	allocator := context.temp_allocator,
) -> (Code_Action, bool) {
	if doc == nil || len(doc.imports) == 0 || len(doc.ast_file.decls) == 0 do return {}, false

	unused_set := make(map[string]bool, len(doc.imports), context.temp_allocator)
	if semantics != nil {
		if unused_list, avail := semantics_unused_imports(semantics, doc, context.temp_allocator); avail {
			for u in unused_list {
				unused_set[u.alias] = true
			}
		}
	}

	// Map `^ast.Import_Decl` -> `Import_Decl_Info` so we ONLY organize the contiguous
	// top-level header import block (never crossing `when` blocks, structs, or procs!).
	info_by_node := make(map[^ast.Import_Decl]Import_Decl_Info, len(doc.imports), context.temp_allocator)
	for imp in doc.imports {
		if imp.node != nil {
			info_by_node[imp.node] = imp
		}
	}

	_import_has_require_attr :: proc(imp: ^ast.Import_Decl) -> bool {
		if imp == nil do return false
		for attr in imp.attributes {
			if attr == nil do continue
			for el in attr.elems {
				if el == nil do continue
				if id, ok := el.derived_expr.(^ast.Ident); ok && id.name == "require" do return true
				if fv, ok := el.derived_expr.(^ast.Field_Value); ok && fv.field != nil {
					if id, ok2 := fv.field.derived_expr.(^ast.Ident); ok2 && id.name == "require" do return true
				}
			}
		}
		return false
	}

	_Header_Imp :: struct {
		info:             Import_Decl_Info,
		start_off:        int,
		end_off:          int,
		raw_text:         string,
		leading_comments: string,
		has_require:      bool,
	}

	header := make([dynamic]_Header_Imp, 0, len(doc.imports), context.temp_allocator)
	for decl in doc.ast_file.decls {
		if decl == nil do continue
		imp_node, is_imp := decl.derived_stmt.(^ast.Import_Decl)
		if !is_imp {
			// Stop at the first non-import top-level declaration so we NEVER swallow code between imports!
			break
		}
		info, has_info := info_by_node[imp_node]
		if !has_info do continue

		s_off := clamp(imp_node.pos.offset, 0, len(doc.src))
		e_off := clamp(imp_node.end.offset, s_off, len(doc.src))
		// Odin's parser sets `imp_node.pos` at the `import` token, AFTER a leading `using` keyword.
		// Pull `s_off` back over `using` so `using import` stays a single atomic line (never split or swapped).
		if imp_node.is_using {
			back := s_off
			for back > 0 && (doc.src[back - 1] == ' ' || doc.src[back - 1] == '\t') {
				back -= 1
			}
			if back >= 5 && doc.src[back - 5 : back] == "using" {
				u_start := back - 5
				prev_is_id := false
				if u_start > 0 {
					pb := doc.src[u_start - 1]
					prev_is_id = (pb >= 'a' && pb <= 'z') || (pb >= 'A' && pb <= 'Z') || (pb >= '0' && pb <= '9') || pb == '_'
				}
				if !prev_is_id {
					s_off = u_start
				}
			}
		}
		// Preserve any leading attributes (`@(require)`) attached directly to this import decl!
		for attr in imp_node.attributes {
			if attr != nil && attr.pos.offset >= 0 && attr.pos.offset < s_off {
				s_off = attr.pos.offset
			}
		}
		// Include inline trailing comment on the same line ONLY if no other code follows on that line!
		// Refuses lines like `import "core:fmt"; X :: 123` or `import "core:fmt"; import "core:os"`.
		eol := e_off
		for eol < len(doc.src) && doc.src[eol] != '\n' && doc.src[eol] != '\r' {
			eol += 1
		}
		tail_tr := strings.trim_space(doc.src[e_off:eol])
		if tail_tr != "" {
			if strings.has_prefix(tail_tr, "//") {
				e_off = eol
			} else if strings.has_prefix(tail_tr, "/*") && strings.has_suffix(tail_tr, "*/") && strings.index(tail_tr, "*/") == len(tail_tr) - 2 {
				e_off = eol
			} else {
				return {}, false
			}
		} else {
			e_off = eol
		}
		lead_cmt := ""
		if len(header) > 0 {
			prev_end := header[len(header) - 1].end_off
			if prev_end < s_off {
				gap := strings.trim_space(doc.src[prev_end:s_off])
				if gap != "" {
					lead_cmt = gap
				}
			}
		}
		append(&header, _Header_Imp{
			info             = info,
			start_off        = s_off,
			end_off          = e_off,
			raw_text         = strings.trim_space(doc.src[s_off:e_off]),
			leading_comments = lead_cmt,
			has_require      = _import_has_require_attr(imp_node),
		})
	}
	if len(header) == 0 do return {}, false

	first_off := header[0].start_off
	last_off  := header[len(header) - 1].end_off
	if last_off <= first_off do return {}, false

	kept := make([dynamic]_Header_Imp, 0, len(header), context.temp_allocator)
	orphan_comments := make([dynamic]string, 0, 4, context.temp_allocator)
	for h in header {
		// Never strip imports marked `@(require)` even if semantics reports them unused
		if !h.has_require && unused_set[h.info.alias] {
			if h.leading_comments != "" {
				append(&orphan_comments, h.leading_comments)
			}
			continue
		}
		append(&kept, h)
	}

	// Group priority: base(0) -> core(1) -> vendor(2) -> haati(3) -> project(4) -> relative(5)
	_imp_group :: proc(col: string) -> int {
		switch col {
		case "base":    return 0
		case "core":    return 1
		case "vendor":  return 2
		case "haati":   return 3
		case "project": return 4
		}
		return col == "" ? 5 : 4
	}
	slice.sort_by(kept[:], proc(a, b: _Header_Imp) -> bool {
		ga, gb := _imp_group(a.info.collection), _imp_group(b.info.collection)
		if ga != gb do return ga < gb
		return a.info.full_path < b.info.full_path
	})

	sb := strings.builder_make(0, 256, context.temp_allocator)
	wrote := false
	for oc in orphan_comments {
		if wrote do strings.write_byte(&sb, '\n')
		strings.write_string(&sb, oc)
		wrote = true
	}
	for h in kept {
		if h.leading_comments != "" {
			if wrote do strings.write_byte(&sb, '\n')
			strings.write_string(&sb, h.leading_comments)
			wrote = true
		}
		if wrote do strings.write_byte(&sb, '\n')
		if h.raw_text != "" {
			strings.write_string(&sb, h.raw_text)
		} else {
			fmt.sbprintf(&sb, "import %q", h.info.full_path)
		}
		wrote = true
	}

	new_block := strings.to_string(sb)
	orig_block := doc.src[first_off:last_off]
	if new_block == orig_block do return {}, false

	edits := make([]Text_Edit, 1, allocator)
	edits[0] = Text_Edit{
		start_off = first_off,
		end_off   = last_off,
		new_text  = strings.clone(new_block, allocator),
	}
	return Code_Action{
		title = strings.clone("Organize & sort imports", allocator),
		kind  = .Organize_Imports,
		edits = edits,
	}, true
}

@(private = "file")
_line_indent_at :: proc(src: string, off: int) -> string {
	ls := clamp(off, 0, len(src))
	for ls > 0 && src[ls - 1] != '\n' do ls -= 1
	le := ls
	for le < len(src) && (src[le] == ' ' || src[le] == '\t') do le += 1
	return src[ls:le]
}
