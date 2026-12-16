package odin_intel

// =============================================================================
// CONTEXT-AWARE AST COMPLETION ENGINE (`completion.odin`)
// =============================================================================
// Full OLS-parity + beyond completion engine:
//   - Arbitrary chained selector completion (`a.b[i].c().|`) with pointer auto-deref
//     and cross-package `using` field flattening
//   - Implicit `.Enum` and `bit_set[Enum]` completion from expected type
//   - Composite literal field completion (`MyStruct{ | }`, skipping assigned fields)
//   - First-class inline `proc(...)` delegate stub generation + matching proc boost
//   - Automatic type-adaptation suggestions (`&x` -> `^T`, `x^` -> `T`, `x[:]` -> `[]T`)
//   - Import path & collection directory completion (`import "core:|"`)
//   - Block-scoped locals + package + builtin + keyword completion with fuzzy ranking!

import "base:runtime"
import "core:fmt"
import "core:odin/ast"
import "core:os"
import "core:slice"
import "core:strings"
import "core:sync"
import core "haati:engine/core"

Completion_Item_Kind :: enum u8 {
	Local_Var = 0,
	Parameter,
	Field,
	Procedure,
	Proc_Group,
	Type,
	Enum_Member,
	Constant,
	Package,
	Snippet,
	Delegate_Stub,
	Keyword,
}

Completion_Item_Intel :: struct {
	label:             string,
	insert_text:       string, // May include `$0` / `${1:...}` tabstops
	detail:            string,
	doc:               string,
	kind:              Completion_Item_Kind,
	score:             int,
	is_snippet:        bool,
	triggers_sig_help: bool,
	is_deprecated:     bool,
	auto_import_path:  string, // Optional import path to add if accepted
	auto_import_alias: string,
}

Completion_Result :: struct {
	items:         []Completion_Item_Intel,
	prefix:        string,
	replace_start: int,
	replace_end:   int,
	is_member:     bool,
	is_implicit:   bool,
}

@(private = "file")
_is_ident_ch :: #force_inline proc(c: byte) -> bool {
	return (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '_' || c >= 0x80
}

// Computes ranked completion items at byte `offset` in `doc`.
get_completions :: proc(
	doc:       ^Document,
	index:     ^Package_Index,
	semantics: ^Semantics_Store,
	offset:    int,
	max_items: int = 40,
	allocator := context.temp_allocator,
) -> Completion_Result {
	if doc == nil do return {}
	p := clamp(offset, 0, len(doc.src))
	actx, aok := make_analysis_context(doc, index, semantics, p, .Completion, allocator)
	if !aok || actx.pctx.in_comment {
		if aok do destroy_analysis_context(&actx)
		return {}
	}
	defer destroy_analysis_context(&actx)

	// Compute identifier prefix immediately before `p`
	rep_start := p
	for rep_start > 0 && _is_ident_ch(doc.src[rep_start - 1]) {
		rep_start -= 1
	}
	prefix := doc.src[rep_start:p]

	items := make([dynamic]Completion_Item_Intel, 0, 48, allocator)

	// 1. Import path completion: `import "core:..."` / `import "haati:..."`
	if actx.pctx.import_decl != nil && actx.pctx.in_string_lit {
		// Replace only the current path segment after `/`, `:`, or `"` so nested paths like
		// `import "core:math/lin|"` replace `"lin"` with `"linalg"` (never duplicating `"math/"`).
		imp_rep_start := p
		for imp_rep_start > 0 {
			ch := doc.src[imp_rep_start - 1]
			if ch == '"' || ch == '/' || ch == ':' || ch == '\n' || ch == '\r' do break
			imp_rep_start -= 1
		}
		_collect_import_completions(&actx, p, &items, allocator)
		_sort_and_trim_completions(&items, max_items)
		return Completion_Result{
			items         = items[:],
			prefix        = strings.clone(doc.src[imp_rep_start:p], allocator),
			replace_start = imp_rep_start,
			replace_end   = p,
		}
	}

	if actx.pctx.in_string_lit {
		return Completion_Result{prefix = strings.clone(prefix, allocator), replace_start = rep_start, replace_end = p}
	}

	// 2. Implicit `.Enum` / `bit_set[Enum]` completion (`.|` or `.Ju|`)
	is_implicit_dot := actx.pctx.implicit_dot || (rep_start > 0 && doc.src[rep_start - 1] == '.' && actx.pctx.selector == nil && (rep_start < 2 || (!_is_ident_ch(doc.src[rep_start - 2]) && doc.src[rep_start - 2] != ')' && doc.src[rep_start - 2] != ']')))
	if is_implicit_dot {
		if exp_sym, eok := resolve_expected_type(&actx); eok && exp_sym != nil {
			_collect_implicit_enum_completions(&actx, exp_sym, prefix, &items, allocator)
			_sort_and_trim_completions(&items, max_items)
			return Completion_Result{
				items         = items[:],
				prefix        = strings.clone(prefix, allocator),
				replace_start = rep_start,
				replace_end   = p,
				is_member     = true,
				is_implicit   = true,
			}
		}
	}

	// 3. Explicit selector completion (`a.b[i].c().|`, `hot.|`, `st.|`, `vec.|`)
	if actx.pctx.selector != nil {
		if recv_sym, rok := resolve_expr_type(&actx, actx.pctx.selector); rok && recv_sym != nil {
			_collect_selector_completions(&actx, recv_sym, prefix, &items, allocator)
			_sort_and_trim_completions(&items, max_items)
			return Completion_Result{
				items         = items[:],
				prefix        = strings.clone(prefix, allocator),
				replace_start = rep_start,
				replace_end   = p,
				is_member     = true,
			}
		}
		return Completion_Result{prefix = strings.clone(prefix, allocator), replace_start = rep_start, replace_end = p, is_member = true}
	}

	// 4. Composite literal field completion (`MyStruct{ | }` when NOT on RHS of `field = |`)
	if actx.pctx.comp_lit != nil && actx.pctx.comp_lit.type != nil && actx.pctx.field_value == nil {
		if st_sym, sok := resolve_type_expr(&actx, actx.pctx.comp_lit.type); sok && st_sym != nil {
			_collect_comp_lit_field_completions(&actx, st_sym, actx.pctx.comp_lit, prefix, &items, allocator)
		}
	}

	// 5. Expected-type intelligent suggestions:
	//    - Inline `proc(...)` delegate stub + matching procs
	//    - Implicit `.EnumVariant` suggestions even before typing `.`
	//    - Type-adaptation (`&x`, `x^`, `x[:]`)
	exp_sym, has_exp := resolve_expected_type(&actx)
	if has_exp && exp_sym != nil {
		if sp, is_proc := exp_sym.value.(Sym_Procedure); is_proc {
			stub := _build_inline_delegate_snippet(sp, allocator)
			sig  := format_proc_sig(sp, allocator)
			append(&items, Completion_Item_Intel{
				label       = fmt.aprintf("proc(...) {{ ... }}  [delegate]", allocator = allocator),
				insert_text = stub,
				detail      = sig,
				doc         = strings.clone("Generate inline Odin delegate matching expected procedure signature", allocator),
				kind        = .Delegate_Stub,
				score       = 1400,
				is_snippet  = true,
			})
		}
		// Suggest `.Variant` directly when expected type is Enum / Bit_Set
		if enum_target := _resolve_enum_for_expected(&actx, exp_sym); enum_target != nil {
			if en, is_en := enum_target.value.(Sym_Enum); is_en {
				for m in en.members {
					lbl := fmt.aprintf(".%s", m.name, allocator = allocator)
					if sc, matched := _fuzzy_score(m.name, prefix); matched {
						append(&items, Completion_Item_Intel{
							label       = lbl,
							insert_text = lbl,
							detail      = strings.clone(enum_target.name, allocator),
							kind        = .Enum_Member,
							score       = 920 + sc,
						})
					}
				}
			}
		}
	}

	// 6. General scoped symbols: locals, params, doc top decls, sibling pkg decls, imports, builtins, keywords
	seen := make(map[string]bool, 64, context.temp_allocator)
	_collect_scope_completions(&actx, prefix, has_exp ? exp_sym : nil, &seen, &items, allocator)
	_sort_and_trim_completions(&items, max_items)

	return Completion_Result{
		items         = items[:],
		prefix        = strings.clone(prefix, allocator),
		replace_start = rep_start,
		replace_end   = p,
	}
}

@(private = "file")
_collect_selector_completions :: proc(
	actx:   ^Analysis_Context,
	recv:   ^Symbol,
	prefix: string,
	items:  ^[dynamic]Completion_Item_Intel,
	alloc:  runtime.Allocator,
) {
	base := unwrap_type_alias(actx, recv)
	if base == nil do return

	// 1. Package members (`hot.`, `fmt.`, `math.`)
	if sp, is_pkg := base.value.(Sym_Package); is_pkg {
		if actx.index == nil || sp.dir_path == "" do return
		pkg := _actx_get_package(actx, sp.dir_path)
		if pkg == nil do return
		same_p := canonical_path_key(sp.dir_path, context.temp_allocator) == canonical_path_key(actx.cur_pkg_dir, context.temp_allocator)
		for nm, sym in pkg.symbols {
			if sym == nil do continue
			if .Private_File in sym.flags do continue
			if .Private_Package in sym.flags && !same_p do continue
			if sc, matched := _fuzzy_score(nm, prefix); matched {
				append(items, _symbol_to_completion_item(sym, sc + 400, alloc))
			}
		}
		return
	}

	// 2. Struct / Bit_Field fields (auto-deref + cross-package `using` flattened!)
	if _, is_st := base.value.(Sym_Struct); is_st {
		flds := collect_struct_fields_flattened(actx, base)
		for fl in flds {
			if sc, matched := _fuzzy_score(fl.field.name, prefix); matched {
				det := fl.from_using ? fmt.aprintf("%s (via using)", fl.field.type_str, allocator = alloc) : strings.clone(fl.field.type_str, alloc)
				append(items, Completion_Item_Intel{
					label       = strings.clone(fl.field.name, alloc),
					insert_text = strings.clone(fl.field.name, alloc),
					detail      = det,
					doc         = strings.clone(fl.field.doc, alloc),
					kind        = .Field,
					score       = (fl.from_using ? 480 : 620) + sc,
				})
			}
		}
		return
	}
	if bf, is_bf := base.value.(Sym_Bit_Field); is_bf {
		for f in bf.fields {
			if sc, matched := _fuzzy_score(f.name, prefix); matched {
				append(items, Completion_Item_Intel{
					label       = strings.clone(f.name, alloc),
					insert_text = strings.clone(f.name, alloc),
					detail      = fmt.aprintf("%s | %s bits", f.type_str, f.bit_size, allocator = alloc),
					doc         = strings.clone(f.doc, alloc),
					kind        = .Field,
					score       = 620 + sc,
				})
			}
		}
		return
	}

	// 3. Enum members (`MyEnum.`)
	if en, is_en := base.value.(Sym_Enum); is_en {
		for m in en.members {
			if sc, matched := _fuzzy_score(m.name, prefix); matched {
				det := m.value_str != "" ? fmt.aprintf("%s = %s", base.name, m.value_str, allocator = alloc) : strings.clone(base.name, alloc)
				append(items, Completion_Item_Intel{
					label       = strings.clone(m.name, alloc),
					insert_text = strings.clone(m.name, alloc),
					detail      = det,
					kind        = .Enum_Member,
					score       = 640 + sc,
				})
			}
		}
		return
	}

	// 4. Fixed-size vector/array swizzles (`[3]f32` -> `.x`, `.y`, `.z`, `.xy`, `.rgb`, ...)
	if base.kind == .Fixed_Array {
		if cv, is_c := base.value.(Sym_Container); is_c {
			swizzles: []string = nil
			switch cv.len_str {
			case "2": swizzles = {"x", "y", "xy", "yx", "r", "g"}
			case "3": swizzles = {"x", "y", "z", "xy", "xz", "yz", "xyz", "r", "g", "b", "rgb"}
			case "4": swizzles = {"x", "y", "z", "w", "xy", "xyz", "xyzw", "r", "g", "b", "a", "rgb", "rgba"}
			}
			for sw in swizzles {
				if sc, matched := _fuzzy_score(sw, prefix); matched {
					det := len(sw) == 1 ? strings.clone(cv.elem_str, alloc) : fmt.aprintf("[%d]%s", len(sw), cv.elem_str, allocator = alloc)
					append(items, Completion_Item_Intel{
						label       = strings.clone(sw, alloc),
						insert_text = strings.clone(sw, alloc),
						detail      = det,
						kind        = .Field,
						score       = (len(sw) == 1 ? 650 : 520) + sc,
					})
				}
			}
		}
	}
}

@(private = "file")
_collect_implicit_enum_completions :: proc(
	actx:    ^Analysis_Context,
	exp_sym: ^Symbol,
	prefix:  string,
	items:   ^[dynamic]Completion_Item_Intel,
	alloc:   runtime.Allocator,
) {
	enum_sym := _resolve_enum_for_expected(actx, exp_sym)
	if enum_sym == nil do return
	if en, is_en := enum_sym.value.(Sym_Enum); is_en {
		for m in en.members {
			if sc, matched := _fuzzy_score(m.name, prefix); matched {
				append(items, Completion_Item_Intel{
					label       = strings.clone(m.name, alloc),
					insert_text = strings.clone(m.name, alloc),
					detail      = strings.clone(enum_sym.name, alloc),
					kind        = .Enum_Member,
					score       = 800 + sc,
				})
			}
		}
	}
}

@(private = "package")
_resolve_enum_for_expected :: proc(actx: ^Analysis_Context, exp_sym: ^Symbol) -> ^Symbol {
	if exp_sym == nil do return nil
	base := unwrap_type_alias(actx, exp_sym)
	if base == nil do return nil
	if base.kind == .Enum do return base
	if base.kind == .Bit_Set {
		if bs, is_bs := base.value.(Sym_Bit_Set); is_bs && bs.elem_expr != nil {
			if es, ok := resolve_type_expr(actx, bs.elem_expr, base.pkg_dir); ok && es != nil && es.kind == .Enum {
				return es
			}
		}
	}
	return nil
}

@(private = "file")
_collect_comp_lit_field_completions :: proc(
	actx:   ^Analysis_Context,
	st_sym: ^Symbol,
	cl:     ^ast.Comp_Lit,
	prefix: string,
	items:  ^[dynamic]Completion_Item_Intel,
	alloc:  runtime.Allocator,
) {
	used := make(map[string]bool, len(cl.elems), context.temp_allocator)
	for el in cl.elems {
		if el == nil do continue
		if fv, is_fv := el.derived_expr.(^ast.Field_Value); is_fv && fv.field != nil {
			if fid, is_id := fv.field.derived_expr.(^ast.Ident); is_id {
				used[fid.name] = true
			}
		}
	}
	flds := collect_struct_fields_flattened(actx, st_sym)
	for fl in flds {
		if used[fl.field.name] do continue
		if sc, matched := _fuzzy_score(fl.field.name, prefix); matched {
			append(items, Completion_Item_Intel{
				label       = fmt.aprintf("%s = ...", fl.field.name, allocator = alloc),
				insert_text = fmt.aprintf("%s = $0", fl.field.name, allocator = alloc),
				detail      = strings.clone(fl.field.type_str, alloc),
				doc         = strings.clone(fl.field.doc, alloc),
				kind        = .Field,
				score       = 880 + sc,
				is_snippet  = true,
			})
		}
	}
}

@(private = "file")
_collect_scope_completions :: proc(
	actx:    ^Analysis_Context,
	prefix:  string,
	exp_sym: ^Symbol,
	seen:    ^map[string]bool,
	items:   ^[dynamic]Completion_Item_Intel,
	alloc:   runtime.Allocator,
) {
	exp_type_s := exp_sym != nil ? format_symbol_type(exp_sym^, context.temp_allocator) : ""

	// 1. Block-scoped locals & parameters (highest priority!)
	for nm, loc in actx.locals {
		if seen^[nm] do continue
		sc, matched := _fuzzy_score(nm, prefix)
		if !matched do continue
		seen^[nm] = true

		t_str := ""
		var_sym: ^Symbol = nil
		if loc.type_expr != nil {
			var_sym, _ = resolve_type_expr(actx, loc.type_expr)
		} else if loc.value_expr != nil {
			var_sym, _ = resolve_expr_type(actx, loc.value_expr, loc.rhs_index)
		}
		if var_sym != nil {
			t_str = format_symbol_type(var_sym^, alloc)
		} else if loc.type_expr != nil {
			t_str = compact_ast_expr_text(actx.doc.src, loc.type_expr, alloc)
		}

		bonus := loc.is_param ? 720 : 680
		if exp_sym != nil && var_sym != nil {
			bonus += _score_type_match_and_emit_adapt(nm, var_sym, exp_sym, exp_type_s, sc, items, alloc)
		}
		append(items, Completion_Item_Intel{
			label       = strings.clone(nm, alloc),
			insert_text = strings.clone(nm, alloc),
			detail      = t_str,
			kind        = loc.is_param ? .Parameter : .Local_Var,
			score       = bonus + sc,
		})
	}

	// 2. Import aliases (`hot`, `hapi`, `fmt`, ...)
	if actx.doc != nil {
		for imp in actx.doc.imports {
			if imp.alias == "" || imp.alias == "_" || seen^[imp.alias] do continue
			if sc, matched := _fuzzy_score(imp.alias, prefix); matched {
				seen^[imp.alias] = true
				append(items, Completion_Item_Intel{
					label       = strings.clone(imp.alias, alloc),
					insert_text = strings.clone(imp.alias, alloc),
					detail      = fmt.aprintf("import \"%s\"", imp.full_path, allocator = alloc),
					kind        = .Package,
					score       = 560 + sc,
				})
			}
		}
	}

	// 3. Current live document top-level symbols
	for nm, sym in actx.doc_top_syms {
		if sym == nil || seen^[nm] do continue
		sc, matched := _fuzzy_score(nm, prefix)
		if !matched do continue
		seen^[nm] = true
		item := _symbol_to_completion_item(sym, 540 + sc, alloc)
		if exp_sym != nil && _proc_matches_expected_delegate(sym, exp_sym) {
			item.score += 650
			item.insert_text = strings.clone(nm, alloc) // Pass proc value as delegate, NOT `fn()`!
			item.is_snippet = false
			item.triggers_sig_help = false
		}
		append(items, item)
	}

	// 4. Same-directory sibling package symbols
	if actx.doc_pkg != nil {
		for nm, sym in actx.doc_pkg.symbols {
			if sym == nil || seen^[nm] do continue
			if .Private_File in sym.flags && canonical_path_key(sym.file_path, context.temp_allocator) != canonical_path_key(actx.doc.path, context.temp_allocator) {
				continue
			}
			sc, matched := _fuzzy_score(nm, prefix)
			if !matched do continue
			seen^[nm] = true
			item := _symbol_to_completion_item(sym, 470 + sc, alloc)
			if exp_sym != nil && _proc_matches_expected_delegate(sym, exp_sym) {
				item.score += 620
				item.insert_text = strings.clone(nm, alloc)
				item.is_snippet = false
				item.triggers_sig_help = false
			}
			append(items, item)
		}
	}

	// 5. Odin builtins (`len`, `cap`, `append`, `make`, `new`, `delete`, ...)
	if actx.index != nil && actx.index.builtins_pkg != nil && len(prefix) > 0 {
		for nm, sym in actx.index.builtins_pkg.symbols {
			if sym == nil || seen^[nm] || .Private_File in sym.flags do continue
			if sc, matched := _fuzzy_score(nm, prefix); matched {
				seen^[nm] = true
				append(items, _symbol_to_completion_item(sym, 310 + sc, alloc))
			}
		}
	}

	// 6. Odin keywords
	if len(prefix) > 0 {
		ODIN_KWS :: [?]string{
			"proc", "struct", "enum", "union", "bit_set", "bit_field", "distinct", "using",
			"if", "else", "for", "switch", "case", "when", "defer", "return", "break", "continue",
			"in", "not_in", "cast", "transmute", "auto_cast", "or_else", "or_return", "or_continue",
			"import", "package", "context", "nil", "true", "false", "map", "dynamic", "matrix",
		}
		for kw in ODIN_KWS {
			if seen^[kw] do continue
			if sc, matched := _fuzzy_score(kw, prefix); matched {
				seen^[kw] = true
				append(items, Completion_Item_Intel{
					label       = strings.clone(kw, alloc),
					insert_text = strings.clone(kw, alloc),
					detail      = "keyword",
					kind        = .Keyword,
					score       = 220 + sc,
				})
			}
		}
	}
}

// Checks whether a local variable matches the expected type directly OR via `&x` / `x^` / `x[:]` adaptation!
@(private = "file")
_score_type_match_and_emit_adapt :: proc(
	name:       string,
	var_sym:    ^Symbol,
	exp_sym:    ^Symbol,
	exp_type_s: string,
	fuzzy_sc:   int,
	items:      ^[dynamic]Completion_Item_Intel,
	alloc:      runtime.Allocator,
) -> int {
	if var_sym == nil || exp_sym == nil do return 0
	var_s := format_symbol_type(var_sym^, context.temp_allocator)
	if var_s != "" && var_s == exp_type_s {
		return 340
	}
	// Expected `^T`, have `T` -> emit `&name`
	if exp_sym.pointer_depth == var_sym.pointer_depth + 1 && exp_sym.name != "" && exp_sym.name == var_sym.name {
		append(items, Completion_Item_Intel{
			label       = fmt.aprintf("&%s", name, allocator = alloc),
			insert_text = fmt.aprintf("&%s", name, allocator = alloc),
			detail      = fmt.aprintf("take address -> %s", exp_type_s, allocator = alloc),
			kind        = .Local_Var,
			score       = 980 + fuzzy_sc,
		})
		return 60
	}
	// Expected `T`, have `^T` -> emit `name^`
	if var_sym.pointer_depth == exp_sym.pointer_depth + 1 && exp_sym.name != "" && exp_sym.name == var_sym.name {
		append(items, Completion_Item_Intel{
			label       = fmt.aprintf("%s^", name, allocator = alloc),
			insert_text = fmt.aprintf("%s^", name, allocator = alloc),
			detail      = fmt.aprintf("dereference -> %s", exp_type_s, allocator = alloc),
			kind        = .Local_Var,
			score       = 970 + fuzzy_sc,
		})
		return 60
	}
	// Expected `[]T`, have `[dynamic]T` or `[N]T` -> emit `name[:]`
	if exp_sym.kind == .Slice && (var_sym.kind == .Dynamic_Array || var_sym.kind == .Fixed_Array) {
		ev, ok_e := exp_sym.value.(Sym_Container)
		vv, ok_v := var_sym.value.(Sym_Container)
		if ok_e && ok_v && ev.elem_str == vv.elem_str {
			append(items, Completion_Item_Intel{
				label       = fmt.aprintf("%s[:]", name, allocator = alloc),
				insert_text = fmt.aprintf("%s[:]", name, allocator = alloc),
				detail      = fmt.aprintf("slice -> %s", exp_type_s, allocator = alloc),
				kind        = .Local_Var,
				score       = 960 + fuzzy_sc,
			})
			return 60
		}
	}
	return 0
}

@(private = "file")
_proc_matches_expected_delegate :: proc(cand: ^Symbol, exp: ^Symbol) -> bool {
	if cand == nil || exp == nil do return false
	ep, is_ep := exp.value.(Sym_Procedure)
	cp, is_cp := cand.value.(Sym_Procedure)
	if !is_ep || !is_cp do return false
	if len(ep.params) != len(cp.params) || len(ep.results) != len(cp.results) do return false
	for p, i in ep.params {
		if p.type_str != "" && cp.params[i].type_str != "" && p.type_str != cp.params[i].type_str {
			return false
		}
	}
	return true
}

// Builds a clean inline Odin delegate snippet: `proc(p1: T1, p2: T2) -> R {\n\t$0\n}`
@(private = "file")
_build_inline_delegate_snippet :: proc(sp: Sym_Procedure, alloc: runtime.Allocator) -> string {
	sb := strings.builder_make(0, 96, alloc)
	strings.write_string(&sb, "proc(")
	for p, i in sp.params {
		if i > 0 do strings.write_string(&sb, ", ")
		pname := p.name != "" ? p.name : fmt.tprintf("arg%d", i)
		fmt.sbprintf(&sb, "%s: %s", pname, p.type_str != "" ? p.type_str : "any")
	}
	strings.write_byte(&sb, ')')
	if len(sp.results) == 1 {
		fmt.sbprintf(&sb, " -> %s", sp.results[0].type_str)
	} else if len(sp.results) > 1 {
		strings.write_string(&sb, " -> (")
		for r, i in sp.results {
			if i > 0 do strings.write_string(&sb, ", ")
			strings.write_string(&sb, r.type_str)
		}
		strings.write_byte(&sb, ')')
	}
	strings.write_string(&sb, " {\n\t$0\n}")
	return strings.to_string(sb)
}

@(private = "file")
_collect_import_completions :: proc(
	actx:  ^Analysis_Context,
	p:     int,
	items: ^[dynamic]Completion_Item_Intel,
	alloc: runtime.Allocator,
) {
	if actx.index == nil || actx.pctx.import_decl == nil do return
	raw := strings.trim(actx.pctx.import_decl.fullpath, "\"`")
	col, sub := split_import_collection(raw)
	if col == "" {
		// Suggest collection prefixes (`core:`, `base:`, `vendor:`, `haati:`, `project:`) under shared lock
		col_names := make([dynamic]string, 0, 8, context.temp_allocator)
		sync.rw_mutex_shared_lock(&actx.index.mu)
		for cname in actx.index.collections {
			append(&col_names, strings.clone(cname, context.temp_allocator))
		}
		sync.rw_mutex_shared_unlock(&actx.index.mu)
		for cname in col_names {
			if sc, matched := _fuzzy_score(cname, raw); matched {
				lbl := fmt.aprintf("%s:", cname, allocator = alloc)
				append(items, Completion_Item_Intel{
					label       = lbl,
					insert_text = lbl,
					detail      = "collection",
					kind        = .Package,
					score       = 700 + sc,
				})
			}
		}
		return
	}
	sync.rw_mutex_shared_lock(&actx.index.mu)
	raw_base, has_col := actx.index.collections[col]
	base_dir := has_col ? strings.clone(raw_base, context.temp_allocator) : ""
	sync.rw_mutex_shared_unlock(&actx.index.mu)
	if !has_col || base_dir == "" do return
	sub_dir := ""
	sub_pref := sub
	if slash := strings.last_index_byte(sub, '/'); slash >= 0 {
		sub_dir  = sub[:slash]
		sub_pref = sub[slash + 1:]
	}
	scan_dir := sub_dir != "" ? fmt.tprintf("%s/%s", base_dir, sub_dir) : base_dir
	if dh, err := os.open(scan_dir); err == nil {
		defer os.close(dh)
		if entries, rerr := os.read_dir(dh, -1, context.temp_allocator); rerr == nil {
			for e in entries {
				if e.type != .Directory && e.type != .Symlink do continue
				if strings.has_prefix(e.name, ".") do continue
				if sc, matched := _fuzzy_score(e.name, sub_pref); matched {
					full_disp := sub_dir != "" ? fmt.tprintf("%s/%s", sub_dir, e.name) : e.name
					_ = p
					append(items, Completion_Item_Intel{
						label       = strings.clone(e.name, alloc),
						insert_text = strings.clone(e.name, alloc),
						detail      = fmt.aprintf("%s:%s", col, full_disp, allocator = alloc),
						kind        = .Package,
						score       = 650 + sc,
					})
				}
			}
		}
	}
}

@(private = "file")
_symbol_to_completion_item :: proc(sym: ^Symbol, score: int, alloc: runtime.Allocator) -> Completion_Item_Intel {
	kind := Completion_Item_Kind.Type
	ins  := strings.clone(sym.name, alloc)
	is_snip := false
	trig_sig := false
	det := sym.sig_str != "" ? strings.clone(sym.sig_str, alloc) : format_symbol_type(sym^, alloc)

	#partial switch sym.kind {
	case .Procedure:
		kind = .Procedure
		ins  = fmt.aprintf("%s($0)", sym.name, allocator = alloc)
		is_snip  = true
		trig_sig = true
	case .Procedure_Group:
		kind = .Proc_Group
		ins  = fmt.aprintf("%s($0)", sym.name, allocator = alloc)
		is_snip  = true
		trig_sig = true
	case .Variable:
		kind = .Local_Var
	case .Constant:
		kind = .Constant
	case .Package:
		kind = .Package
	case .Enum_Member:
		kind = .Enum_Member
	case .Field:
		kind = .Field
	}

	return Completion_Item_Intel{
		label             = strings.clone(sym.name, alloc),
		insert_text       = ins,
		detail            = det,
		doc               = strings.clone(sym.doc, alloc),
		kind              = kind,
		score             = score,
		is_snippet        = is_snip,
		triggers_sig_help = trig_sig,
		is_deprecated     = .Deprecated in sym.flags,
	}
}

@(private = "file")
_fuzzy_score :: proc(candidate, query: string) -> (score: int, ok: bool) {
	if len(query) == 0 do return 50, true
	if len(candidate) == 0 do return 0, false
	cand_lo := core.ascii_to_lower(candidate, context.temp_allocator)
	q_lo    := core.ascii_to_lower(query, context.temp_allocator)
	if cand_lo == q_lo do return 320, true
	if strings.has_prefix(cand_lo, q_lo) {
		return 240 - min(len(cand_lo) - len(q_lo), 80), true
	}
	if idx := strings.index(cand_lo, q_lo); idx >= 0 {
		word_bonus := (idx > 0 && candidate[idx - 1] == '_') ? 60 : 0
		return 150 + word_bonus - min(idx * 2, 60), true
	}
	// Subsequence match (camelCase / snake_case initials)
	qi := 0
	sc := 80
	for ci := 0; ci < len(cand_lo) && qi < len(q_lo); ci += 1 {
		if cand_lo[ci] == q_lo[qi] {
			if ci == 0 || candidate[ci - 1] == '_' || (candidate[ci] >= 'A' && candidate[ci] <= 'Z') {
				sc += 18
			}
			qi += 1
		}
	}
	if qi == len(q_lo) do return sc, true
	return 0, false
}

@(private = "file")
_sort_and_trim_completions :: proc(items: ^[dynamic]Completion_Item_Intel, max_items: int) {
	slice.sort_by(items[:], proc(a, b: Completion_Item_Intel) -> bool {
		if a.score != b.score do return a.score > b.score
		return a.label < b.label
	})
	if max_items > 0 && len(items) > max_items {
		resize(items, max_items)
	}
}
