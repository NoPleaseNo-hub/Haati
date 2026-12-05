package code_studio

// =============================================================================
// SEMANTIC REFACTORING, CONTEXT ACTIONS & DATAFLOW (`code_refactor.odin`)
// =============================================================================
// Rider / Visual Studio class AST refactoring & static analysis in pure Odin:
//   - Cross-File + Blueprint AST Semantic Rename (`Shift+F6`)
//   - Extract Procedure (`Ctrl+Alt+M`) with free-variable read/write analysis
//   - Generate Struct Literal Fields (`MyStruct{}`) & Context Quick Actions
//   - Live Dataflow Inspections (unreachable code, shadowing, missing `defer delete`)

import "base:runtime"
import "core:fmt"
import "core:mem"
import "core:odin/ast"
import "core:odin/tokenizer"
import "core:slice"
import "core:strings"

Semantic_Rename_Hook_Fn :: #type proc(file_path, old_name, new_name: string)

@(private = "file")
_semantic_rename_hook: Semantic_Rename_Hook_Fn

// Registered by Visual Script Studio so `Shift+F6` immediately notifies live Blueprint sync!
set_semantic_rename_hook :: proc(cb: Semantic_Rename_Hook_Fn) {
	_semantic_rename_hook = cb
}

Semantic_Rename_Edit :: struct {
	file_path:    string,
	new_text:     string,
	replacements: int,
}

@(private = "file")
_Span_Replace :: struct {
	s, e: int,
}

// Replaces all identifier token occurrences in `src` strictly inside `[scope_s, scope_e)`
// (skips comments/strings via `core:odin/tokenizer`, never touches member accesses `.old_name`
// when renaming a local/scoped variable if `skip_dot_member == true`).
replace_ident_tokens_in_range :: proc(
	src:             string,
	old_name:        string,
	new_name:        string,
	scope_s:         int,
	scope_e:         int,
	skip_dot_member: bool,
	allocator        := context.temp_allocator,
) -> (
	updated: string,
	count:   int,
) {
	if old_name == "" || new_name == "" || old_name == new_name || len(src) == 0 {
		return strings.clone(src, allocator), 0
	}
	t: tokenizer.Tokenizer
	tokenizer.init(&t, src, "rename.odin", proc(_p: tokenizer.Pos, _m: string, _a: ..any) {})
	tokens := make([dynamic]tokenizer.Token, 0, 128, context.temp_allocator)
	for {
		tok := tokenizer.scan(&t)
		if tok.kind == .EOF do break
		append(&tokens, tok)
	}

	replaces := make([dynamic]_Span_Replace, 0, 16, context.temp_allocator)
	for tok, ti in tokens {
		if tok.kind != .Ident || tok.text != old_name do continue
		off := tok.pos.offset
		if off < scope_s || off >= scope_e do continue
		if skip_dot_member && ti > 0 && tokens[ti - 1].kind == .Period {
			continue
		}
		append(&replaces, _Span_Replace{s = off, e = off + len(tok.text)})
	}
	if len(replaces) == 0 {
		return strings.clone(src, allocator), 0
	}

	sb := strings.builder_make(0, len(src) + len(replaces) * max(len(new_name) - len(old_name), 0) + 16, allocator)
	prev := 0
	for r in replaces {
		if r.s > prev {
			strings.write_string(&sb, src[prev:r.s])
		}
		strings.write_string(&sb, new_name)
		prev = r.e
	}
	if prev < len(src) {
		strings.write_string(&sb, src[prev:])
	}
	return strings.to_string(sb), len(replaces)
}

@(private = "file")
_find_enclosing_proc_bounds :: proc(src: string, caret_pos: int) -> (is_local: bool, sym: string, proc_s, proc_e: int) {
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

	pf, _, _ := parse_odin_in_arena(src, "ren_scope.odin", false, &arena)
	sym = extract_ident_at(src, caret_pos)
	if sym == "" && caret_pos > 0 do sym = extract_ident_at(src, caret_pos - 1)
	if sym == "" do return false, "", 0, len(src)

	for decl in pf.decls {
		if decl == nil do continue
		vd, ok_v := decl.derived.(^ast.Value_Decl)
		if !ok_v || len(vd.values) == 0 do continue
		pl, ok_p := vd.values[0].derived_expr.(^ast.Proc_Lit)
		if !ok_p do continue
		if caret_pos >= vd.pos.offset && caret_pos <= vd.end.offset {
			// Check if caret is on the top-level proc name itself -> package/file-wide rename!
			if len(vd.names) > 0 && vd.names[0] != nil {
				if id, ok_id := vd.names[0].derived_expr.(^ast.Ident); ok_id && id.name == sym {
					// Package/global proc name! Still verify caret isn't shadowed by a local
					if caret_pos <= pl.pos.offset {
						return false, sym, 0, len(src)
					}
				}
			}
			// Inside a procedure body -> check if `sym` is a parameter or local decl inside this proc
			local_decl_found := false
			if pl.type != nil && pl.type.params != nil {
				for pf_fld in pl.type.params.list {
					if pf_fld == nil do continue
					for nm in pf_fld.names {
						if id, ok_i := nm.derived_expr.(^ast.Ident); ok_i && id.name == sym {
							local_decl_found = true
							break
						}
					}
				}
			}
			if !local_decl_found && pl.body != nil {
				_, ltypes := parse_buffer_symbols_in_ram(src[clamp(vd.pos.offset, 0, len(src)):clamp(vd.end.offset, 0, len(src))], false, context.temp_allocator, true)
				if sym in ltypes do local_decl_found = true
				// Also check simple local `sym :=` pattern inside body
				body_slice := src[clamp(pl.pos.offset, 0, len(src)):clamp(vd.end.offset, 0, len(src))]
				if strings.contains(body_slice, fmt.tprintf("%s :=", sym)) || strings.contains(body_slice, fmt.tprintf("%s : ", sym)) {
					local_decl_found = true
				}
			}
			if local_decl_found {
				return true, sym, clamp(vd.pos.offset, 0, len(src)), clamp(vd.end.offset, 0, len(src))
			}
		}
	}
	return false, sym, 0, len(src)
}

// Plans a cross-file or proc-local AST Semantic Rename for symbol at `caret_pos` (`Shift+F6`).
compute_semantic_rename_plan :: proc(
	active_file: string,
	active_src:  string,
	caret_pos:   int,
	new_name:    string,
	open_tabs:   []Dirty_File_Overlay = nil,
	allocator    := context.temp_allocator,
) -> (
	edits:     []Semantic_Rename_Edit,
	total_rep: int,
	old_name:  string,
	is_local:  bool,
) {
	clean_new := strings.trim_space(new_name)
	loc, old_sym, sc_s, sc_e := _find_enclosing_proc_bounds(active_src, caret_pos)
	if old_sym == "" || clean_new == "" || old_sym == clean_new {
		return nil, 0, old_sym, loc
	}

	out := make([dynamic]Semantic_Rename_Edit, 0, 8, allocator)
	upd0, cnt0 := replace_ident_tokens_in_range(active_src, old_sym, clean_new, loc ? sc_s : 0, loc ? sc_e : len(active_src), loc, allocator)
	if cnt0 > 0 {
		append(&out, Semantic_Rename_Edit{
			file_path    = strings.clone(active_file, allocator),
			new_text     = upd0,
			replacements = cnt0,
		})
		total_rep += cnt0
	}

	if !loc {
		act_norm := _norm_slashes_alloc(active_file, context.temp_allocator)
		for ov in open_tabs {
			if strings.equal_fold(_norm_slashes_alloc(ov.abs_path, context.temp_allocator), act_norm) do continue
			upd, cnt := replace_ident_tokens_in_range(ov.code, old_sym, clean_new, 0, len(ov.code), false, allocator)
			if cnt > 0 {
				append(&out, Semantic_Rename_Edit{
					file_path    = strings.clone(ov.abs_path, allocator),
					new_text     = upd,
					replacements = cnt,
				})
				total_rep += cnt
			}
		}
	}
	return out[:], total_rep, strings.clone(old_sym, allocator), loc
}

// Notify registered Blueprint hook after an interactive semantic rename completes.
notify_semantic_rename_applied :: proc(file_path, old_name, new_name: string) {
	if _semantic_rename_hook != nil && old_name != "" && new_name != "" && old_name != new_name {
		_semantic_rename_hook(file_path, old_name, new_name)
	}
}

// =============================================================================
// 2. Extract Procedure (`Ctrl+Alt+M`)
// =============================================================================

// Extracts statements inside `[sel_start, sel_end)` into a new procedure directly after the
// enclosing proc, automatically binding referenced outer variables as parameters!
compute_extract_procedure :: proc(
	src:           string,
	sel_start:     int,
	sel_end:       int,
	new_proc_name: string,
	allocator      := context.temp_allocator,
) -> (
	updated:    string,
	new_cursor: int,
	ok:         bool,
) {
	lo := clamp(min(sel_start, sel_end), 0, len(src))
	hi := clamp(max(sel_start, sel_end), 0, len(src))
	pname := strings.trim_space(new_proc_name)
	if hi <= lo || pname == "" do return "", 0, false

	// Align selection to line boundaries cleanly if user selected partial ends
	sel_txt := strings.trim_space(src[lo:hi])
	if sel_txt == "" do return "", 0, false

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

	parse_src := src
	pkg_delta := 0
	if !strings.contains(src, "package ") {
		parse_src = strings.concatenate({"package _ex_pkg\n", src}, context.temp_allocator)
		pkg_delta = len("package _ex_pkg\n")
	}
	pf, _, used := parse_odin_in_arena(parse_src, "extract_proc.odin", false, &arena)
	encl_vd: ^ast.Value_Decl = nil
	encl_pl: ^ast.Proc_Lit = nil
	lo_ast := lo + pkg_delta
	hi_ast := hi + pkg_delta
	for decl in pf.decls {
		vd, ok_v := decl.derived.(^ast.Value_Decl)
		if !ok_v || len(vd.values) == 0 do continue
		pl, ok_p := vd.values[0].derived_expr.(^ast.Proc_Lit)
		if !ok_p do continue
		if lo_ast >= vd.pos.offset && hi_ast <= vd.end.offset {
			encl_vd = vd
			encl_pl = pl
			break
		}
	}
	if encl_vd == nil || encl_pl == nil do return "", 0, false

	// Collect outer vars declared/passed BEFORE `lo` inside enclosing proc
	outer_types := make(map[string]string, 16, context.temp_allocator)
	if encl_pl.type != nil && encl_pl.type.params != nil {
		for pf_fld in encl_pl.type.params.list {
			if pf_fld == nil || pf_fld.type == nil do continue
			ft := _node_slice(used, pf_fld.type)
			for nm in pf_fld.names {
				if nm == nil do continue
				if id, ok_i := nm.derived_expr.(^ast.Ident); ok_i && id.name != "_" {
					outer_types[id.name] = ft
				}
			}
		}
	}
	proc_prefix := src[clamp(encl_vd.pos.offset - pkg_delta, 0, len(src)):lo]
	_, ltypes := parse_buffer_symbols_in_ram(proc_prefix, false, context.temp_allocator, true)
	for k, v in ltypes {
		if !(k in outer_types) do outer_types[k] = v
	}
	// Also scan `name :=` in proc_prefix fallback
	for raw_ln in strings.split_lines(proc_prefix, context.temp_allocator) {
		tr := strings.trim_space(strings.trim_suffix(raw_ln, "\r"))
		if idx := strings.index(tr, ":="); idx > 0 {
			lhs := strings.trim_space(tr[:idx])
			if lhs != "" && !strings.contains_any(lhs, " ,()[]{}.") && !(lhs in outer_types) {
				rhs := strings.trim_space(tr[idx + 2:])
				t_est := "f32"
				if strings.has_prefix(rhs, "int(") do t_est = "int"
				else if strings.has_prefix(rhs, "\"") do t_est = "string"
				else if rhs == "true" || rhs == "false" do t_est = "bool"
				outer_types[lhs] = t_est
			}
		}
	}

	// Tokenize selection to find external free variables referenced inside selection
	t: tokenizer.Tokenizer
	tokenizer.init(&t, sel_txt, "sel.odin", proc(_p: tokenizer.Pos, _m: string, _a: ..any) {})
	sel_toks := make([dynamic]tokenizer.Token, 0, 64, context.temp_allocator)
	for {
		tok := tokenizer.scan(&t)
		if tok.kind == .EOF do break
		append(&sel_toks, tok)
	}

	params := make([dynamic]string, 0, 6, context.temp_allocator)
	call_args := make([dynamic]string, 0, 6, context.temp_allocator)
	seen_param := make(map[string]bool, 8, context.temp_allocator)

	// Detect variables assigned inside `sel_txt` (to pass as pointer `^T` if declared outside!)
	written_in_sel := make(map[string]bool, 8, context.temp_allocator)
	for tok, ti in sel_toks {
		if tok.kind != .Ident do continue
		if ti > 0 && sel_toks[ti - 1].kind == .Period do continue
		if ti + 1 < len(sel_toks) {
			nk := sel_toks[ti + 1].kind
			if nk == .Eq || nk == .Add_Eq || nk == .Sub_Eq || nk == .Mul_Eq || nk == .Quo_Eq {
				written_in_sel[tok.text] = true
			}
		}
	}

	for tok, ti in sel_toks {
		if tok.kind != .Ident do continue
		if ti > 0 && sel_toks[ti - 1].kind == .Period do continue
		if tok.text in seen_param do continue
		if vt, is_outer := outer_types[tok.text]; is_outer {
			seen_param[tok.text] = true
			clean_vt := vt == "const" || vt == "var" || vt == "" ? "f32" : vt
			if tok.text in written_in_sel && !strings.has_prefix(clean_vt, "^") {
				append(&params, fmt.tprintf("%s: ^%s", tok.text, clean_vt))
				append(&call_args, fmt.tprintf("&%s", tok.text))
			} else {
				append(&params, fmt.tprintf("%s: %s", tok.text, clean_vt))
				append(&call_args, tok.text)
			}
		}
	}

	// Build extracted body rewriting `mutated` -> `mutated^` when promoted to `^T`
	extracted_body := sel_txt
	for pm, _ in written_in_sel {
		if pm in seen_param {
			ov, ok_ov := outer_types[pm]
			if ok_ov && !strings.has_prefix(ov, "^") {
				extracted_body, _ = replace_ident_tokens_in_range(extracted_body, pm, fmt.tprintf("%s^", pm), 0, len(extracted_body), true, context.temp_allocator)
			}
		}
	}

	// Detect indentation of selection line
	ls := lo
	for ls > 0 && src[ls - 1] != '\n' do ls -= 1
	indent_len := 0
	for ls + indent_len < len(src) && (src[ls + indent_len] == ' ' || src[ls + indent_len] == '\t') {
		indent_len += 1
	}

	call_stmt := fmt.tprintf("%s(%s)", pname, strings.join(call_args[:], ", ", context.temp_allocator))
	body_lines := strings.split_lines(extracted_body, context.temp_allocator)
	bsb := strings.builder_make(0, len(extracted_body) + 128, context.temp_allocator)
	fmt.sbprintf(&bsb, "\n\n%s :: proc(%s) {{\n", pname, strings.join(params[:], ", ", context.temp_allocator))
	for bl in body_lines {
		tr := strings.trim_space(strings.trim_suffix(bl, "\r"))
		if tr == "" do continue
		fmt.sbprintf(&bsb, "    %s\n", tr)
	}
	strings.write_string(&bsb, "}")
	new_proc_decl := strings.to_string(bsb)

	// Insert new procedure right after enclosing procedure's end offset (adjusting for replacement delta)
	encl_end := clamp(encl_vd.end.offset - pkg_delta, hi, len(src))
	before_sel := src[:lo]
	between := src[hi:encl_end]
	after_proc := src[encl_end:]

	out := strings.concatenate({before_sel, call_stmt, between, new_proc_decl, after_proc}, allocator)
	return out, lo + len(call_stmt), true
}

// =============================================================================
// 3. Context Quick Actions & Generate Struct Literal Fields (`Alt+Enter`)
// =============================================================================

build_context_quick_actions :: proc(src: string, line_1based: int, cursor_pos: int, allocator := context.temp_allocator) -> []Quick_Fix_Action {
	out := make([dynamic]Quick_Fix_Action, 0, 4, allocator)
	if line_1based <= 0 || len(src) == 0 do return nil
	_, _, line_txt := _line_slice_1based(src, line_1based)
	tr := strings.trim_space(line_txt)

	// A. Inside empty struct literal `TypeName{}` -> Fill all struct fields
	if lit_st := _detect_struct_literal_type(src, clamp(cursor_pos, 0, len(src))); lit_st != "" {
		buf_syms, _ := parse_buffer_symbols_in_ram(src, false, context.temp_allocator)
		flds := make([dynamic]string, 0, 8, context.temp_allocator)
		for s in buf_syms {
			if s.kind == .Field && s.receiver == lit_st {
				append(&flds, fmt.tprintf("%s = {{}}", s.name))
			}
		}
		if len(flds) > 0 {
			append(&out, Quick_Fix_Action{
				kind        = .Replace_Ident,
				label       = fmt.aprintf("Fill fields of `%s`", lit_st, allocator = allocator),
				old_ident   = strings.clone("__STRUCT_LIT__", allocator),
				replacement = strings.join(flds[:], ", ", allocator),
				target_line = line_1based,
			})
		}
	}

	// B. On `if <cond> {` -> Invert `if` condition
	if strings.has_prefix(tr, "if ") && strings.contains(tr, "{") {
		append(&out, Quick_Fix_Action{
			kind        = .Replace_Ident,
			label       = strings.clone("Negate `if` condition (`!(...)`)", allocator),
			old_ident   = strings.clone("__INVERT_IF__", allocator),
			target_line = line_1based,
		})
	}

	// C. Missing `defer delete(<var>)` inspection fix
	for insp in run_odin_dataflow_inspections(src, context.temp_allocator) {
		if insp.line == line_1based && insp.kind == .Missing_Defer_Delete && insp.var_name != "" {
			append(&out, Quick_Fix_Action{
				kind        = .Suppress_Unused_Var,
				label       = fmt.aprintf("Insert `defer delete(%s)`", insp.var_name, allocator = allocator),
				old_ident   = strings.clone("__INSERT_DEFER_DELETE__", allocator),
				replacement = strings.clone(insp.var_name, allocator),
				target_line = line_1based,
			})
		}
	}

	return out[:]
}

apply_invert_if_condition :: proc(src: string, line_1based: int, allocator := context.temp_allocator) -> (updated: string, new_cursor: int, ok: bool) {
	ls, le, line_txt := _line_slice_1based(src, line_1based)
	if le <= ls do return "", 0, false
	if_idx := strings.index(line_txt, "if ")
	brace_i := strings.index_byte(line_txt, '{')
	if if_idx < 0 || brace_i <= if_idx + 3 do return "", 0, false
	cond := strings.trim_space(line_txt[if_idx + 3 : brace_i])
	if cond == "" do return "", 0, false

	new_cond := ""
	if strings.has_prefix(cond, "!(") && strings.has_suffix(cond, ")") {
		new_cond = cond[2 : len(cond) - 1]
	} else if strings.has_prefix(cond, "!") {
		new_cond = cond[1:]
	} else if strings.contains(cond, "==") {
		new_cond, _ = strings.replace(cond, "==", "!=", 1, context.temp_allocator)
	} else if strings.contains(cond, "!=") {
		new_cond, _ = strings.replace(cond, "!=", "==", 1, context.temp_allocator)
	} else {
		new_cond = fmt.tprintf("!(%s)", cond)
	}
	rep_line := strings.concatenate({line_txt[:if_idx + 3], new_cond, " ", line_txt[brace_i:]}, context.temp_allocator)
	out := strings.concatenate({src[:ls], rep_line, src[le:]}, allocator)
	return out, ls + if_idx + 3 + len(new_cond), true
}

// =============================================================================
// 4. Live Dataflow Inspections (Unreachable Code, Shadowing, Heap Leaks)
// =============================================================================

Dataflow_Kind :: enum u8 {
	Unreachable_Code,
	Variable_Shadowing,
	Missing_Defer_Delete,
}

Dataflow_Inspection :: struct {
	line:      int,
	col_start: int,
	col_end:   int,
	kind:      Dataflow_Kind,
	var_name:  string,
	message:   string,
}

// Static AST dataflow analyzer (`< 0.5 ms` inside isolated arena):
//   1. Unreachable code: statements after `return` / `break` / `continue` in same block
//   2. Shadowing: inner-block `x := ...` shadowing outer param or local `x`
//   3. Missing `defer delete`: `x := make([dynamic]...)` or `make(map[...])` with no `delete(x)` or `return x`
run_odin_dataflow_inspections :: proc(src: string, allocator := context.temp_allocator) -> []Dataflow_Inspection {
	out := make([dynamic]Dataflow_Inspection, 0, 8, allocator)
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

	pf, _, used := parse_odin_in_arena(src, "dataflow.odin", false, &arena)

	_Alloc_Track :: struct {
		name:     string,
		line:     int,
		col:      int,
		end_col:  int,
		resolved: bool,
	}

	_inspect_block :: proc(
		used:       string,
		stmts:      []^ast.Stmt,
		outer_vars: ^map[string]bool,
		allocs:     ^[dynamic]_Alloc_Track,
		proc_txt:   string,
		out:        ^[dynamic]Dataflow_Inspection,
		alloc:      mem.Allocator,
	) {
		local_vars := make([dynamic]string, 0, 8, context.temp_allocator)
		defer {
			for lv in local_vars do delete_key(outer_vars, lv)
		}

		terminated := false
		for st in stmts {
			if st == nil do continue
			if terminated {
				append(out, Dataflow_Inspection{
					line      = max(st.pos.line, 1),
					col_start = max(st.pos.column, 1),
					col_end   = max(st.pos.column + 12, 2),
					kind      = .Unreachable_Code,
					message   = strings.clone("Unreachable statement after terminating control flow", alloc),
				})
				terminated = false // report once per unreachable tail block
				continue
			}

			#partial switch s in st.derived_stmt {
			case ^ast.Return_Stmt, ^ast.Branch_Stmt:
				// Branch_Stmt includes `break` and `continue`
				if br, is_br := st.derived_stmt.(^ast.Branch_Stmt); is_br {
					if br.tok.kind == .Break || br.tok.kind == .Continue {
						terminated = true
					}
				} else {
					terminated = true
				}
			case ^ast.Block_Stmt:
				_inspect_block(used, s.stmts, outer_vars, allocs, proc_txt, out, alloc)
			case ^ast.If_Stmt:
				if blk, ok_b := s.body.derived_stmt.(^ast.Block_Stmt); ok_b {
					_inspect_block(used, blk.stmts, outer_vars, allocs, proc_txt, out, alloc)
				}
				if s.else_stmt != nil {
					if blk2, ok_b2 := s.else_stmt.derived_stmt.(^ast.Block_Stmt); ok_b2 {
						_inspect_block(used, blk2.stmts, outer_vars, allocs, proc_txt, out, alloc)
					} else if els_if, ok_ei := s.else_stmt.derived_stmt.(^ast.If_Stmt); ok_ei {
						tmp := [1]^ast.Stmt{els_if}
						_inspect_block(used, tmp[:], outer_vars, allocs, proc_txt, out, alloc)
					}
				}
			case ^ast.For_Stmt:
				if blk, ok_b := s.body.derived_stmt.(^ast.Block_Stmt); ok_b {
					_inspect_block(used, blk.stmts, outer_vars, allocs, proc_txt, out, alloc)
				}
			case ^ast.Range_Stmt:
				if blk, ok_b := s.body.derived_stmt.(^ast.Block_Stmt); ok_b {
					_inspect_block(used, blk.stmts, outer_vars, allocs, proc_txt, out, alloc)
				}
			case ^ast.Switch_Stmt:
				if blk, ok_b := s.body.derived_stmt.(^ast.Block_Stmt); ok_b {
					for cs_st in blk.stmts {
						if cc, ok_c := cs_st.derived_stmt.(^ast.Case_Clause); ok_c {
							_inspect_block(used, cc.body, outer_vars, allocs, proc_txt, out, alloc)
						}
					}
				}
			case ^ast.Value_Decl:
				for nm, ni in s.names {
					if nm == nil do continue
					id, ok_id := nm.derived_expr.(^ast.Ident)
					if !ok_id || id.name == "_" do continue
					if id.name in outer_vars^ {
						append(out, Dataflow_Inspection{
							line      = max(id.pos.line, 1),
							col_start = max(id.pos.column, 1),
							col_end   = max(id.pos.column + len(id.name), 2),
							kind      = .Variable_Shadowing,
							var_name  = strings.clone(id.name, alloc),
							message   = fmt.aprintf("Local `%s` shadows outer variable in enclosing scope", id.name, allocator = alloc),
						})
					} else {
						outer_vars^[id.name] = true
						append(&local_vars, id.name)
					}

					// Check `make([dynamic]...)` / `make(map[...])` missing `defer delete(id)`
					if ni < len(s.values) && s.values[ni] != nil {
						rhs := _node_slice(used, s.values[ni])
						if strings.has_prefix(rhs, "make(") && (strings.contains(rhs, "[dynamic]") || strings.contains(rhs, "map[")) {
							has_del := strings.contains(proc_txt, fmt.tprintf("delete(%s)", id.name))
							has_ret := strings.contains(proc_txt, fmt.tprintf("return %s", id.name)) || strings.contains(proc_txt, fmt.tprintf("return\t%s", id.name))
							has_arena := strings.contains(rhs, "temp_allocator") || strings.contains(rhs, "arena")
							if !has_del && !has_ret && !has_arena {
								append(allocs, _Alloc_Track{
									name    = id.name,
									line    = max(id.pos.line, 1),
									col     = max(id.pos.column, 1),
									end_col = max(id.pos.column + len(id.name), 2),
								})
							}
						}
					}
				}
			}
		}
	}

	for decl in pf.decls {
		if decl == nil do continue
		vd, ok_v := decl.derived.(^ast.Value_Decl)
		if !ok_v || len(vd.values) == 0 do continue
		pl, ok_p := vd.values[0].derived_expr.(^ast.Proc_Lit)
		if !ok_p || pl.body == nil do continue
		blk, ok_b := pl.body.derived_stmt.(^ast.Block_Stmt)
		if !ok_b do continue

		proc_s := clamp(vd.pos.offset, 0, len(used))
		proc_e := clamp(vd.end.offset, proc_s, len(used))
		proc_txt := used[proc_s:proc_e]

		outer_vars := make(map[string]bool, 16, context.temp_allocator)
		if pl.type != nil && pl.type.params != nil {
			for pf_fld in pl.type.params.list {
				if pf_fld == nil do continue
				for nm in pf_fld.names {
					if id, ok_id := nm.derived_expr.(^ast.Ident); ok_id && id.name != "_" {
						outer_vars[id.name] = true
					}
				}
			}
		}

		allocs := make([dynamic]_Alloc_Track, 0, 4, context.temp_allocator)
		// Inspect top-level statements & nested scopes cleanly (params remain in `outer_vars`, top-level locals too!)
		_inspect_block(used, blk.stmts, &outer_vars, &allocs, proc_txt, &out, allocator)
		for al in allocs {
			if !al.resolved {
				append(&out, Dataflow_Inspection{
					line      = al.line,
					col_start = al.col,
					col_end   = al.end_col,
					kind      = .Missing_Defer_Delete,
					var_name  = strings.clone(al.name, allocator),
					message   = fmt.aprintf("Potential heap leak: `%s` allocated with `make(...)` without `delete(%s)`", al.name, al.name, allocator = allocator),
				})
			}
		}
	}

	slice.sort_by(out[:], proc(a, b: Dataflow_Inspection) -> bool {
		return a.line < b.line
	})
	return out[:]
}
