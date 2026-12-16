package code_studio

// =============================================================================
// SEMANTIC REFACTORING, CONTEXT ACTIONS & DATAFLOW (`code_refactor.odin`)
// =============================================================================
// Rider / Visual Studio class AST refactoring & static analysis in pure Odin:
//   - Cross-File + Blueprint AST Semantic Rename (`Shift+F6`)
//   - Extract Procedure (`Ctrl+Alt+M`) with free-variable read/write analysis
//   - Generate Struct Literal Fields (`MyStruct{}`) & Context Quick Actions
//   - Live Dataflow Inspections (unreachable code, shadowing, missing `defer delete`)

import "core:fmt"
import "core:mem"
import "core:odin/ast"
import "core:os"
import "core:path/filepath"
import "core:slice"
import "core:strings"
import "haati:engine"
import intel "haati:editor/odin_intel"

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
// When `include_callback_strings == true`, ALSO renames Blueprint/delegate string-literal callback
// references (`"On_Custom_Event"` inside `hot.bind_action`/`bind_vector`/`bind_debug_key`/`bind_delegate`/
// `on_complete_proc`) while leaving unrelated strings (`hot.print("...")`) and comments untouched!
replace_ident_tokens_in_range :: proc(
	src:                      string,
	old_name:                 string,
	new_name:                 string,
	scope_s:                  int,
	scope_e:                  int,
	skip_dot_member:          bool,
	allocator                 := context.temp_allocator,
	include_callback_strings: bool = false,
) -> (
	updated: string,
	count:   int,
) {
	if old_name == "" || new_name == "" || old_name == new_name || len(src) == 0 {
		return strings.clone(src, allocator), 0
	}
	tokens := _tokenize_code_tokens(src, "rename.odin", context.temp_allocator)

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
	if include_callback_strings {
		cbs := _collect_callback_string_tokens(tokens, context.temp_allocator)
		for cb in cbs {
			if !_callback_sym_matches(cb.proc_sym, old_name) do continue
			tok := tokens[cb.tok_idx]
			inner_start := tok.pos.offset + 1 // skip opening `"` or `` ` ``
			if sep := strings.index(cb.proc_sym, "__proc_"); sep >= 0 {
				inner_start += sep + len("__proc_")
			}
			inner_end := inner_start + len(old_name)
			if inner_start < scope_s || inner_end > scope_e || inner_end > len(src) do continue
			append(&replaces, _Span_Replace{s = inner_start, e = inner_end})
		}
		if len(replaces) > 1 {
			slice.sort_by(replaces[:], proc(a, b: _Span_Replace) -> bool {
				return a.s < b.s
			})
		}
	}
	if len(replaces) == 0 {
		return strings.clone(src, allocator), 0
	}

	sb := strings.builder_make(0, len(src) + len(replaces) * max(len(new_name) - len(old_name), 0) + 16, allocator)
	prev := 0
	for r in replaces {
		if r.s < prev do continue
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

@(private = "package")
_find_enclosing_proc_bounds :: proc(src: string, caret_pos: int) -> (is_local: bool, sym: string, proc_s, proc_e: int) {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)

	if cb_sym, cb_ok := extract_callback_string_at(src, caret_pos, context.temp_allocator); cb_ok && cb_sym != "" {
		return false, cb_sym, 0, len(src)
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

@(private = "file")
_rename_callback_strings_only :: proc(src, old_name, new_name: string, allocator := context.temp_allocator) -> (updated: string, count: int) {
	if old_name == "" || new_name == "" || old_name == new_name || len(src) == 0 do return strings.clone(src, allocator), 0
	tokens := _tokenize_code_tokens(src, "rename_cb.odin", context.temp_allocator)
	cbs := _collect_callback_string_tokens(tokens, context.temp_allocator)
	replaces := make([dynamic]_Span_Replace, 0, len(cbs), context.temp_allocator)
	for cb in cbs {
		if !_callback_sym_matches(cb.proc_sym, old_name) do continue
		tok := tokens[cb.tok_idx]
		inner_start := tok.pos.offset + 1
		if sep := strings.index(cb.proc_sym, "__proc_"); sep >= 0 {
			inner_start += sep + len("__proc_")
		}
		inner_end := inner_start + len(old_name)
		if inner_start < 0 || inner_end > len(src) do continue
		append(&replaces, _Span_Replace{s = inner_start, e = inner_end})
	}
	if len(replaces) == 0 do return strings.clone(src, allocator), 0
	slice.sort_by(replaces[:], proc(a, b: _Span_Replace) -> bool { return a.s < b.s })
	sb := strings.builder_make(0, len(src) + len(replaces) * max(len(new_name) - len(old_name), 0) + 16, allocator)
	prev := 0
	for r in replaces {
		if r.s < prev do continue
		if r.s > prev do strings.write_string(&sb, src[prev:r.s])
		strings.write_string(&sb, new_name)
		prev = r.e
	}
	if prev < len(src) do strings.write_string(&sb, src[prev:])
	return strings.to_string(sb), len(replaces)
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
	if old_sym == "" || clean_new == "" || old_sym == clean_new || !intel.is_valid_rename_ident(clean_new) {
		return nil, 0, old_sym, loc
	}

	// Prefer AST + type-scoped workspace rename (`odin_intel.plan_workspace_rename`) for complete Odin files
	// so struct/enum field renames NEVER corrupt unrelated `.field` members and cover sibling files cleanly!
	if odin_source_has_package_decl(active_src) {
		doc := _prepare_intel_doc(active_src, active_file)
		if doc != nil {
			open_docs := make([dynamic]^intel.Document, 0, len(open_tabs), context.temp_allocator)
			open_map  := make(map[string]string, len(open_tabs) + 1, context.temp_allocator)
			active_key := intel.canonical_path_key(active_file, context.temp_allocator)
			open_map[active_key] = active_src
			for ov in open_tabs {
				if ov.abs_path == "" || ov.is_bodin do continue
				ov_key := intel.canonical_path_key(ov.abs_path, context.temp_allocator)
				if ov_key == active_key do continue // Avoid re-upserting `doc` and wiping its live `ast_arena`!
				open_map[ov_key] = ov.code
				if od := _prepare_intel_doc(ov.code, ov.abs_path); od != nil && od != doc {
					append(&open_docs, od)
				}
			}
			// Gather workspace roots so cross-package closed `.odin` files are updated by rename!
			// Never scan engine `haati/hot_scripts` / `haati/assets/scripts` when an external user project is open.
			ws_dirs := make([dynamic]string, 0, 4, context.temp_allocator)
			if engine.has_active_project() {
				if pr := engine.active_project_root(); pr != "" && os.is_dir(pr) {
					append(&ws_dirs, pr)
				}
			} else if eng := engine.engine_root(context.temp_allocator); eng != "" {
				if hs, herr := filepath.join({eng, "haati", "hot_scripts"}, context.temp_allocator); herr == nil && os.is_dir(hs) {
					append(&ws_dirs, hs)
				}
				if as, aerr := filepath.join({eng, "haati", "assets", "scripts"}, context.temp_allocator); aerr == nil && os.is_dir(as) {
					append(&ws_dirs, as)
				}
			}
			if plan, pok := intel.plan_workspace_rename(doc, get_studio_intel_index(), get_compiler_semantics_store(), caret_pos, clean_new, open_docs[:], ws_dirs[:], context.temp_allocator); pok && plan.total_edits > 0 {
				out := make([dynamic]Semantic_Rename_Edit, 0, len(plan.edits_by_file) + len(open_tabs), allocator)
				handled_keys := make(map[string]bool, len(plan.edits_by_file) + 4, context.temp_allocator)
				for fp, fp_edits in plan.edits_by_file {
					if is_protected_readonly_script_path(fp) do continue
					fk := intel.canonical_path_key(fp, context.temp_allocator)
					handled_keys[fk] = true
					base_src, has_s := open_map[fk]
					if !has_s {
						if raw, rerr := os.read_entire_file(fp, context.temp_allocator); rerr == nil {
							base_src = string(raw)
							has_s = true
						}
					}
					if !has_s do continue
					updated := intel.apply_text_edits(base_src, fp_edits, context.temp_allocator)
					cnt := len(fp_edits)
					// Also update Blueprint callback string literals (`"On_Jump"`) ONLY for top-level package symbols (never struct/enum members!)
					if !plan.is_local_scope && !plan.is_member_rename {
						if upd_cb, cb_cnt := _rename_callback_strings_only(updated, plan.old_name, clean_new, context.temp_allocator); cb_cnt > 0 {
							updated = upd_cb
							cnt += cb_cnt
						}
					}
					append(&out, Semantic_Rename_Edit{
						file_path    = strings.clone(fp, allocator),
						new_text     = strings.clone(updated, allocator),
						replacements = cnt,
					})
					total_rep += cnt
				}
				// Also update open tabs that ONLY reference the renamed proc via Blueprint/input callback string literals!
				if !plan.is_local_scope && !plan.is_member_rename {
					for ov in open_tabs {
						if ov.abs_path == "" || is_protected_readonly_script_path(ov.abs_path) do continue
						ok_k := intel.canonical_path_key(ov.abs_path, context.temp_allocator)
						if handled_keys[ok_k] do continue
						handled_keys[ok_k] = true
						if upd_cb, cb_cnt := _rename_callback_strings_only(ov.code, plan.old_name, clean_new, context.temp_allocator); cb_cnt > 0 {
							append(&out, Semantic_Rename_Edit{
								file_path    = strings.clone(ov.abs_path, allocator),
								new_text     = strings.clone(upd_cb, allocator),
								replacements = cb_cnt,
							})
							total_rep += cb_cnt
						}
					}
				}
				if total_rep > 0 {
					return out[:], total_rep, strings.clone(plan.old_name, allocator), plan.is_local_scope
				}
			}
		}
		// Never fall through to unvalidated lexical replacement across open tabs for any packaged
		// Odin file (even if `_prepare_intel_doc` returned nil or semantic rename produced 0 edits).
		return nil, 0, strings.clone(old_sym, allocator), loc
	}

	out := make([dynamic]Semantic_Rename_Edit, 0, 8, allocator)
	if !is_protected_readonly_script_path(active_file) {
		upd0, cnt0 := replace_ident_tokens_in_range(active_src, old_sym, clean_new, loc ? sc_s : 0, loc ? sc_e : len(active_src), loc, allocator, !loc)
		if cnt0 > 0 {
			append(&out, Semantic_Rename_Edit{
				file_path    = strings.clone(active_file, allocator),
				new_text     = upd0,
				replacements = cnt0,
			})
			total_rep += cnt0
		}
	}

	if !loc {
		act_norm := _norm_slashes_alloc(active_file, context.temp_allocator)
		for ov in open_tabs {
			if is_protected_readonly_script_path(ov.abs_path) do continue
			if strings.equal_fold(_norm_slashes_alloc(ov.abs_path, context.temp_allocator), act_norm) do continue
			upd, cnt := replace_ident_tokens_in_range(ov.code, old_sym, clean_new, 0, len(ov.code), false, allocator, true)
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
	active_file:   string = "",
) -> (
	updated:    string,
	new_cursor: int,
	ok:         bool,
) {
	lo := clamp(min(sel_start, sel_end), 0, len(src))
	hi := clamp(max(sel_start, sel_end), 0, len(src))
	pname := strings.trim_space(new_proc_name)
	if hi <= lo || !intel.is_valid_rename_ident(pname) do return "", 0, false

	// Route 100% through AST-typed `odin_intel.plan_extract_procedure` (real inferred param & return types).
	FRAG_HDR :: "package _frag\n"
	has_pkg := odin_source_has_package_decl(src)
	work_src := has_pkg ? src : strings.concatenate({FRAG_HDR, src}, context.temp_allocator)
	delta := has_pkg ? 0 : len(FRAG_HDR)
	doc := _prepare_intel_doc(work_src, active_file)
	if doc != nil {
		if act, aok := intel.plan_extract_procedure(doc, get_studio_intel_index(), get_compiler_semantics_store(), lo + delta, hi + delta, pname, context.temp_allocator); aok && len(act.edits) > 0 {
			res_txt := intel.apply_text_edits(work_src, act.edits, context.temp_allocator)
			if !has_pkg && strings.has_prefix(res_txt, FRAG_HDR) {
				res_txt = res_txt[len(FRAG_HDR):]
			}
			return strings.clone(res_txt, allocator), lo, true
		}
	}
	return "", 0, false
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
	if if_idx < 0 do return "", 0, false

	// Route through AST-aware `odin_intel` (handles De Morgan `&&`/`||`, `<`/`>=`, `==`/`!=`, `!x`).
	FRAG_HDR :: "package _frag\n"
	has_pkg := odin_source_has_package_decl(src)
	work_src := has_pkg ? src : strings.concatenate({FRAG_HDR, src}, context.temp_allocator)
	delta := has_pkg ? 0 : len(FRAG_HDR)
	if doc := _prepare_intel_doc(work_src, ""); doc != nil {
		acts := intel.get_code_actions(doc, get_studio_intel_index(), get_compiler_semantics_store(), ls + if_idx + delta, -1, -1, context.temp_allocator)
		for act in acts {
			if act.kind == .Invert_If_Statement && len(act.edits) > 0 {
				res := intel.apply_text_edits(work_src, act.edits, context.temp_allocator)
				if !has_pkg && strings.has_prefix(res, FRAG_HDR) {
					res = res[len(FRAG_HDR):]
				}
				return strings.clone(res, allocator), ls + if_idx + 3, true
			}
		}
	}

	// Minimal safe fallback for syntactically incomplete fragments: reject init `;`, embedded `{`, or unbalanced parens.
	brace_i := strings.index_byte(line_txt, '{')
	if brace_i <= if_idx + 3 do return "", 0, false
	cond := strings.trim_space(line_txt[if_idx + 3 : brace_i])
	if cond == "" || strings.contains_any(cond, ";{}") do return "", 0, false
	// Only unwrap outer `!(...)` when the opening `(` actually matches the final `)` (never corrupt `!(a) && !(b)`!).
	can_unwrap := strings.has_prefix(cond, "!(") && strings.has_suffix(cond, ")")
	if can_unwrap {
		depth := 0
		for ci := 1; ci < len(cond); ci += 1 {
			if cond[ci] == '(' do depth += 1
			else if cond[ci] == ')' {
				depth -= 1
				if depth == 0 && ci < len(cond) - 1 {
					can_unwrap = false
					break
				}
			}
		}
		if depth != 0 do can_unwrap = false
	}
	new_cond := can_unwrap ? cond[2 : len(cond) - 1] : fmt.tprintf("!(%s)", cond)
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
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)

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
				if s.body != nil {
					if blk, ok_b := s.body.derived_stmt.(^ast.Block_Stmt); ok_b {
						_inspect_block(used, blk.stmts, outer_vars, allocs, proc_txt, out, alloc)
					}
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
				if s.body != nil {
					if blk, ok_b := s.body.derived_stmt.(^ast.Block_Stmt); ok_b {
						_inspect_block(used, blk.stmts, outer_vars, allocs, proc_txt, out, alloc)
					}
				}
			case ^ast.Range_Stmt:
				if s.body != nil {
					if blk, ok_b := s.body.derived_stmt.(^ast.Block_Stmt); ok_b {
						_inspect_block(used, blk.stmts, outer_vars, allocs, proc_txt, out, alloc)
					}
				}
			case ^ast.Switch_Stmt:
				if s.body != nil {
					if blk, ok_b := s.body.derived_stmt.(^ast.Block_Stmt); ok_b {
						for cs_st in blk.stmts {
							if cc, ok_c := cs_st.derived_stmt.(^ast.Case_Clause); ok_c {
								_inspect_block(used, cc.body, outer_vars, allocs, proc_txt, out, alloc)
							}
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
