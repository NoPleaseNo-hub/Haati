package code_studio

// =============================================================================
// THROTTLED ASYNC SMART AUTOCOMPLETE ENGINE (`code_autocomplete.odin`)
// =============================================================================
// Zero-stutter, context-aware Odin autocomplete built on `odin_intel` + `core:odin/parser`:
//   - Unified with `odin_intel.Package_Index`, live `Proc_Catalog`, and Stage-B CBOR semantics
//     (zero per-keystroke disk I/O on the UI thread).
//   - Understands:
//       1. Scoped Node Pins (`â— Copy` vs `â—† ^Ref` with dereference hints & types)
//       2. Local variables, loop iterators, constants, procs & structs in the live buffer
//       3. Sibling `.odin` package procs, structs (with fields!), and enums
//       4. Dot-Member Completion (`hot.`, `api.`, `math.`, `linalg.`, vector `.x/.y/.z/.w`,
//          and AST-indexed struct fields!)
//       5. Fuzzy prefix + camelCase/snake_case subsequence ranking.

import "base:runtime"
import "core:fmt"
import "core:mem"
import "core:odin/ast"
import "core:slice"
import "core:strings"
import "core:sync"
import "haati:engine"

AUTOCOMPLETE_MAX_RESULTS :: 12

// Gate for floating autocomplete popup visibility: pressing `Esc` stores `dismissed_pos`
// to suppress re-opening at the exact same caret offset until the caret moves or `Ctrl+Space` (`force_open`) overrides it.
should_open_autocomplete_popup :: proc(cursor_pos, dismissed_pos: int, force_open: bool) -> bool {
	return cursor_pos != dismissed_pos || force_open
}

Completion_Kind :: enum u8 {
	Pin_Ref   = 0, // `â—† ^Ref` mutable pointer pin
	Pin_Copy  = 1, // `â— Copy` value pin
	Pin_Out   = 2, // `-> Out` output pin
	Local_Var = 3, // Local variable or parameter
	Field     = 4, // Struct / vector member field
	Hot_API   = 5, // `hot.*` or `api.*` hot-cartridge helper
	Procedure = 6, // Odin `proc`
	Type_Sym  = 7, // Struct / Enum / Built-in type
	Keyword   = 8, // Odin keyword / built-in
}

Indexed_Symbol :: struct {
	name:        string,
	insert_text: string,
	detail:      string, // Type or signature badge shown on right of popup
	kind:        Completion_Kind,
	receiver:    string, // Empty for free identifiers; `"hot"`, `"math"`, or struct name for `.member`
}

Autocomplete_Item :: struct {
	label:           string,
	insert_text:     string,
	detail:          string,
	kind:            Completion_Kind,
	score:           int,
	auto_import_pkg: string,
	append_decl:     string, // Optional Odin declaration appended at end of file (e.g. callback proc stub)
}

@(private = "file")
_AC_Worker_State :: struct {
	started:        bool,
	mu:             sync.Mutex,

	// Active package directory context (package indexing is unified in `odin_intel.Package_Index`)
	req_pkg_dir:    string,

	// Active Blueprint `using self` variables, custom procedures & `using` spaces
	bp_vars:        [dynamic]Scoped_Pin_Badge,
	bp_procs:       [dynamic]string,
	bp_spaces:      [dynamic]string,
	bp_ctx_rev:     u64,

	// Dynamic import package catalog cache (invalidates immediately on Proc_Catalog generation change)
	cached_import_pkgs:     [dynamic][2]string,
	cached_import_pkgs_gen: u64,
	cached_import_pkgs_ok:  bool,
}

@(private)
_ac: _AC_Worker_State

@(private)
_clone_indexed_symbol :: proc(s: Indexed_Symbol, allocator := context.allocator) -> Indexed_Symbol {
	return Indexed_Symbol{
		name        = s.name        != "" ? strings.clone(s.name, allocator)        : "",
		insert_text = s.insert_text != "" ? strings.clone(s.insert_text, allocator) : "",
		detail      = s.detail      != "" ? strings.clone(s.detail, allocator)      : "",
		kind        = s.kind,
		receiver    = s.receiver    != "" ? strings.clone(s.receiver, allocator)    : "",
	}
}

@(private)
_node_slice :: proc(src: string, n: ^ast.Node) -> string {
	if n == nil do return ""
	s := clamp(n.pos.offset, 0, len(src))
	e := clamp(n.end.offset, s, len(src))
	return strings.trim_space(src[s:e])
}

@(private)
_clean_type_name :: proc(raw_type: string) -> string {
	t := strings.trim_space(raw_type)
	for strings.has_prefix(t, "^") {
		t = strings.trim_space(t[1:])
	}
	if dot := strings.last_index_byte(t, '.'); dot >= 0 && dot + 1 < len(t) {
		t = t[dot + 1:]
	}
	return t
}

@(private)
_extract_proc_return_type :: proc(sig: string) -> string {
	arrow := strings.index(sig, "->")
	if arrow < 0 do return ""
	ret := strings.trim_space(sig[arrow + 2:])
	if ret == "" do return ""
	// Unwrap single named return `(res: MyType)` -> `MyType`
	if strings.has_prefix(ret, "(") && strings.has_suffix(ret, ")") {
		inner := strings.trim_space(ret[1 : len(ret) - 1])
		// Take first return if multiple `(val: Bob, ok: bool)`
		if comma := strings.index_byte(inner, ','); comma > 0 {
			inner = strings.trim_space(inner[:comma])
		}
		if colon := strings.index_byte(inner, ':'); colon >= 0 {
			return strings.trim_space(inner[colon + 1:])
		}
		return inner
	}
	return ret
}

@(private = "file")
_infer_rhs_type :: proc(src: string, expr: ^ast.Expr, proc_rets: map[string]string = nil) -> string {
	if expr == nil do return ""
	#partial switch d in expr.derived_expr {
	case ^ast.Comp_Lit:
		if d.type != nil do return _node_slice(src, d.type)
	case ^ast.Call_Expr:
		if d.expr != nil {
			fn_txt := _node_slice(src, d.expr)
			if proc_rets != nil {
				if rt, ok_r := proc_rets[fn_txt]; ok_r && rt != "" {
					return rt
				}
			}
			// Query live dynamically-indexed procedure catalog (`core:*`, `base:*`, `vendor:*`, `haati:*`, `project`)
			rec := ""
			fnm := fn_txt
			if dot := strings.last_index_byte(fn_txt, '.'); dot > 0 {
				rec = fn_txt[:dot]
				fnm = fn_txt[dot + 1:]
			}
			if e, ok_cat := engine.proc_catalog_find_entry(rec, fnm, context.temp_allocator); ok_cat {
				if rt := _extract_proc_return_type(e.sig); rt != "" do return rt
			}
			if len(fn_txt) > 0 && fn_txt[0] >= 'A' && fn_txt[0] <= 'Z' {
				return fn_txt
			}
		}
	case ^ast.Basic_Lit:
		#partial switch d.tok.kind {
		case .Float:   return "f32"
		case .Integer: return "int"
		case .String:  return "string"
		}
	case ^ast.Ident:
		if d.name == "true" || d.name == "false" do return "bool"
	}
	return ""
}

// Walks statement blocks recursively to extract local variable declarations, parameters, & inferred types.
@(private = "file")
_walk_stmt_locals :: proc(
	src:       string,
	stmt:      ^ast.Stmt,
	seen:      ^map[string]bool,
	out_syms:  ^[dynamic]Indexed_Symbol,
	out_types: ^map[string]string,
	proc_rets: map[string]string,
	allocator: runtime.Allocator,
) {
	if stmt == nil do return
	#partial switch s in stmt.derived_stmt {
	case ^ast.Block_Stmt:
		for sub in s.stmts {
			_walk_stmt_locals(src, sub, seen, out_syms, out_types, proc_rets, allocator)
		}
	case ^ast.If_Stmt:
		_walk_stmt_locals(src, s.init, seen, out_syms, out_types, proc_rets, allocator)
		_walk_stmt_locals(src, s.body, seen, out_syms, out_types, proc_rets, allocator)
		_walk_stmt_locals(src, s.else_stmt, seen, out_syms, out_types, proc_rets, allocator)
	case ^ast.For_Stmt:
		_walk_stmt_locals(src, s.init, seen, out_syms, out_types, proc_rets, allocator)
		_walk_stmt_locals(src, s.body, seen, out_syms, out_types, proc_rets, allocator)
	case ^ast.Range_Stmt:
		for val_expr in s.vals {
			if val_expr == nil do continue
			if id, ok := val_expr.derived_expr.(^ast.Ident); ok && id.name != "_" && !(id.name in seen^) {
				seen^[id.name] = true
				append(out_syms, Indexed_Symbol{
					name        = strings.clone(id.name, allocator),
					insert_text = strings.clone(id.name, allocator),
					detail      = strings.clone("iter", allocator),
					kind        = .Local_Var,
				})
			}
		}
		_walk_stmt_locals(src, s.body, seen, out_syms, out_types, proc_rets, allocator)
	case ^ast.Switch_Stmt:
		_walk_stmt_locals(src, s.init, seen, out_syms, out_types, proc_rets, allocator)
		_walk_stmt_locals(src, s.body, seen, out_syms, out_types, proc_rets, allocator)
	case ^ast.Case_Clause:
		for sub in s.body {
			_walk_stmt_locals(src, sub, seen, out_syms, out_types, proc_rets, allocator)
		}
	case ^ast.Value_Decl:
		explicit_t := s.type != nil ? _node_slice(src, s.type) : ""
		for name_expr, ni in s.names {
			if name_expr == nil do continue
			id, is_id := name_expr.derived_expr.(^ast.Ident)
			if !is_id || id.name == "_" || id.name == "_mh_body" do continue
			inferred_t := explicit_t
			if inferred_t == "" && ni < len(s.values) {
				inferred_t = _infer_rhs_type(src, s.values[ni], proc_rets)
			}
			if inferred_t != "" && out_types != nil && !(id.name in out_types^) {
				out_types^[strings.clone(id.name, allocator)] = strings.clone(inferred_t, allocator)
			}
			if !(id.name in seen^) {
				seen^[id.name] = true
				append(out_syms, Indexed_Symbol{
					name        = strings.clone(id.name, allocator),
					insert_text = strings.clone(id.name, allocator),
					detail      = strings.clone(inferred_t != "" ? inferred_t : (s.is_mutable ? "var" : "const"), allocator),
					kind        = .Local_Var,
				})
			}
		}
	}
}

// Pure in-RAM AST symbol & struct-field extractor (`< 0.25 ms`, zero disk IO).
// Callable synchronously in unit tests and asynchronously on the autocomplete worker thread!
parse_buffer_symbols_in_ram :: proc(
	code:                string,
	is_scoped_body:      bool,
	allocator            := context.temp_allocator,
	include_body_locals: bool = true,
) -> (
	symbols:     []Indexed_Symbol,
	local_types: map[string]string,
) {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)

	f, _, wrapped := parse_odin_in_arena(code, "ac_buffer.odin", is_scoped_body, &arena)

	out := make([dynamic]Indexed_Symbol, 0, 32, allocator)
	ltypes := make(map[string]string, 16, allocator)
	seen := make(map[string]bool, 64, mem.dynamic_arena_allocator(&arena))

	// Pre-collect procedure return types so `x := make_bob()` infers `Bob` regardless of declaration order!
	proc_rets := make(map[string]string, 16, mem.dynamic_arena_allocator(&arena))
	for decl in f.decls {
		if decl == nil do continue
		vd, is_vd := decl.derived.(^ast.Value_Decl)
		if !is_vd do continue
		for name_expr, ni in vd.names {
			if name_expr == nil || ni >= len(vd.values) do continue
			id, is_id := name_expr.derived_expr.(^ast.Ident)
			if !is_id || id.name == "_" || id.name == "_mh_body" do continue
			if pl, is_pl := vd.values[ni].derived_expr.(^ast.Proc_Lit); is_pl && pl.type != nil {
				sig := _node_slice(wrapped, pl.type)
				if rt := _extract_proc_return_type(sig); rt != "" {
					proc_rets[id.name] = rt
				}
			}
		}
	}

	for decl in f.decls {
		if decl == nil do continue
		vd, is_vd := decl.derived.(^ast.Value_Decl)
		if !is_vd do continue

		for name_expr, ni in vd.names {
			if name_expr == nil do continue
			id, is_id := name_expr.derived_expr.(^ast.Ident)
			if !is_id || id.name == "_" do continue

			val: ^ast.Expr = ni < len(vd.values) ? vd.values[ni] : nil
			if val != nil {
				#partial switch v in val.derived_expr {
				case ^ast.Proc_Group:
					if id.name != "_mh_body" && !(id.name in seen) {
						seen[id.name] = true
						append(&out, Indexed_Symbol{
							name        = strings.clone(id.name, allocator),
							insert_text = strings.concatenate({id.name, "("}, allocator),
							detail      = strings.clone("proc group", allocator),
							kind        = .Procedure,
						})
					}
					continue

				case ^ast.Proc_Lit:
					if id.name != "_mh_body" && !(id.name in seen) {
						seen[id.name] = true
						sig := v.type != nil ? _node_slice(wrapped, v.type) : "proc()"
						append(&out, Indexed_Symbol{
							name        = strings.clone(id.name, allocator),
							insert_text = strings.concatenate({id.name, "("}, allocator),
							detail      = strings.clone(sig, allocator),
							kind        = .Procedure,
						})
					}
					if include_body_locals {
						// Extract parameters & body locals
						if v.type != nil && v.type.params != nil {
							for field in v.type.params.list {
								if field == nil do continue
								ft := field.type != nil ? _node_slice(wrapped, field.type) : "param"
								for pn in field.names {
									if pn == nil do continue
									if pid, pok := pn.derived_expr.(^ast.Ident); pok && pid.name != "_" {
										if !(pid.name in ltypes) {
											ltypes[strings.clone(pid.name, allocator)] = strings.clone(ft, allocator)
										}
										if !(pid.name in seen) {
											seen[pid.name] = true
											append(&out, Indexed_Symbol{
												name        = strings.clone(pid.name, allocator),
												insert_text = strings.clone(pid.name, allocator),
												detail      = strings.clone(ft, allocator),
												kind        = .Local_Var,
											})
										}
									}
								}
							}
						}
						_walk_stmt_locals(wrapped, v.body, &seen, &out, &ltypes, proc_rets, allocator)
					}
					continue

				case ^ast.Struct_Type:
					if !(id.name in seen) {
						seen[id.name] = true
						append(&out, Indexed_Symbol{
							name        = strings.clone(id.name, allocator),
							insert_text = strings.clone(id.name, allocator),
							detail      = strings.clone("struct", allocator),
							kind        = .Type_Sym,
						})
					}
					if v.fields != nil {
						for fld in v.fields.list {
							if fld == nil do continue
							ft := fld.type != nil ? _node_slice(wrapped, fld.type) : "field"
							for fn in fld.names {
								if fn == nil do continue
								if fid, fok := fn.derived_expr.(^ast.Ident); fok && fid.name != "_" {
									append(&out, Indexed_Symbol{
										name        = strings.clone(fid.name, allocator),
										insert_text = strings.clone(fid.name, allocator),
										detail      = strings.clone(ft, allocator),
										kind        = .Field,
										receiver    = strings.clone(id.name, allocator),
									})
								}
							}
						}
					}
					continue

				case ^ast.Enum_Type:
					if !(id.name in seen) {
						seen[id.name] = true
						append(&out, Indexed_Symbol{
							name        = strings.clone(id.name, allocator),
							insert_text = strings.clone(id.name, allocator),
							detail      = strings.clone("enum", allocator),
							kind        = .Type_Sym,
						})
					}
					for ev in v.fields {
						if ev == nil do continue
						ev_txt := _node_slice(wrapped, ev)
						if eq := strings.index_byte(ev_txt, '='); eq > 0 {
							ev_txt = strings.trim_space(ev_txt[:eq])
						}
						if ev_txt != "" {
							append(&out, Indexed_Symbol{
								name        = strings.clone(ev_txt, allocator),
								insert_text = strings.clone(ev_txt, allocator),
								detail      = strings.clone(id.name, allocator),
								kind        = .Field,
								receiver    = strings.clone(id.name, allocator),
							})
						}
					}
					continue
				}
			}

			if id.name != "_mh_body" && !(id.name in seen) {
				seen[id.name] = true
				t_str := vd.type != nil ? _node_slice(wrapped, vd.type) : (val != nil ? _infer_rhs_type(wrapped, val) : "")
				if t_str != "" && !(id.name in ltypes) {
					ltypes[strings.clone(id.name, allocator)] = strings.clone(t_str, allocator)
				}
				append(&out, Indexed_Symbol{
					name        = strings.clone(id.name, allocator),
					insert_text = strings.clone(id.name, allocator),
					detail      = strings.clone(t_str != "" ? t_str : (vd.is_mutable ? "var" : "const"), allocator),
					kind        = .Local_Var,
				})
			}
		}
	}

	return out[:], ltypes
}

ensure_autocomplete_started :: proc() {
	sync.mutex_lock(&_ac.mu)
	defer sync.mutex_unlock(&_ac.mu)
	_ac.started = true
}

shutdown_autocomplete :: proc() {
	sync.mutex_lock(&_ac.mu)
	prev_alloc := context.allocator
	context.allocator = runtime.default_allocator()
	defer context.allocator = prev_alloc

	if _ac.req_pkg_dir != "" do delete(_ac.req_pkg_dir)
	for v in _ac.bp_vars {
		delete(v.name)
		delete(v.odin_type)
	}
	if _ac.bp_vars != nil do delete(_ac.bp_vars)
	for p in _ac.bp_procs do delete(p)
	if _ac.bp_procs != nil do delete(_ac.bp_procs)
	for s in _ac.bp_spaces do delete(s)
	if _ac.bp_spaces != nil do delete(_ac.bp_spaces)
	for entry in _ac.cached_import_pkgs {
		delete(entry[0])
		delete(entry[1])
	}
	if _ac.cached_import_pkgs != nil do delete(_ac.cached_import_pkgs)
	_ac.started                = false
	_ac.req_pkg_dir            = ""
	_ac.bp_vars                = nil
	_ac.bp_procs               = nil
	_ac.bp_spaces              = nil
	_ac.cached_import_pkgs     = nil
	_ac.cached_import_pkgs_gen = 0
	_ac.cached_import_pkgs_ok  = false
	sync.mutex_unlock(&_ac.mu)
}
// Updates the Blueprint `using self` variables, custom procedures, and active `using_spaces` for zero-guess autocomplete!
set_blueprint_autocomplete_context :: proc(vars: []Scoped_Pin_Badge, procs: []string, active_spaces: []string) {
	sync.mutex_lock(&_ac.mu)
	defer sync.mutex_unlock(&_ac.mu)
	prev_alloc := context.allocator
	context.allocator = runtime.default_allocator()
	defer context.allocator = prev_alloc

	for v in _ac.bp_vars {
		delete(v.name)
		delete(v.odin_type)
	}
	clear(&_ac.bp_vars)
	for v in vars {
		append(&_ac.bp_vars, Scoped_Pin_Badge{
			name      = strings.clone(v.name),
			odin_type = strings.clone(v.odin_type),
			pass_mode = v.pass_mode,
			is_output = v.is_output,
		})
	}

	for p in _ac.bp_procs do delete(p)
	clear(&_ac.bp_procs)
	for p in procs {
		if p != "" do append(&_ac.bp_procs, strings.clone(p))
	}

	for s in _ac.bp_spaces do delete(s)
	clear(&_ac.bp_spaces)
	for s in active_spaces {
		if s != "" do append(&_ac.bp_spaces, strings.clone(s))
	}
	_ac.bp_ctx_rev += 1
}

@(private)
_snapshot_bp_vars_for_checker :: proc(allocator := context.temp_allocator) -> []Scoped_Pin_Badge {
	sync.mutex_lock(&_ac.mu)
	defer sync.mutex_unlock(&_ac.mu)
	if len(_ac.bp_vars) == 0 do return nil
	out := make([]Scoped_Pin_Badge, len(_ac.bp_vars), allocator)
	for v, i in _ac.bp_vars {
		out[i] = Scoped_Pin_Badge{
			name      = strings.clone(v.name, allocator),
			odin_type = strings.clone(v.odin_type, allocator),
			pass_mode = v.pass_mode,
			is_output = v.is_output,
		}
	}
	return out
}

// Non-blocking submission (zero filesystem I/O on UI thread). Updates the active package directory context;
// full AST & package indexing is handled asynchronously by `odin_intel.Package_Index`.
submit_async_autocomplete_index :: proc(code: string, is_scoped_body: bool, pkg_dir: string) {
	_ = code
	_ = is_scoped_body
	ensure_autocomplete_started()
	sync.mutex_lock(&_ac.mu)
	defer sync.mutex_unlock(&_ac.mu)
	if _ac.req_pkg_dir == pkg_dir do return
	prev_alloc := context.allocator
	context.allocator = runtime.default_allocator()
	defer context.allocator = prev_alloc
	if _ac.req_pkg_dir != "" do delete(_ac.req_pkg_dir)
	_ac.req_pkg_dir = pkg_dir != "" ? strings.clone(pkg_dir) : ""
}

// =============================================================================
// Caret Prefix & Dot-Receiver Extractor + Fuzzy Matcher
// =============================================================================

// Extracts `receiver` (if right after `ident.`) and `prefix` before `cursor_pos`.
extract_completion_context :: proc(src: string, cursor_pos: int) -> (receiver: string, prefix: string, replace_start: int) {
	pos := clamp(cursor_pos, 0, len(src))
	start := pos
	for start > 0 && is_odin_ident_char(src[start - 1]) {
		start -= 1
	}
	return extract_dot_receiver_before(src, start), src[start:pos], start
}

// Fuzzy matcher returning `> 0` when `pattern` is a prefix or camel/snake subsequence of `candidate`.
fuzzy_match_score :: proc(pattern: string, candidate: string) -> int {
	if len(candidate) == 0 do return 0
	if len(pattern) == 0 do return 100 // Empty prefix valid after `.` or `Ctrl+Space`

	if candidate == pattern do return 1200
	if strings.has_prefix(candidate, pattern) {
		return 950 - min(len(candidate) - len(pattern), 40)
	}

	// Case-insensitive prefix
	if len(candidate) >= len(pattern) {
		ci_prefix := true
		for i in 0 ..< len(pattern) {
			pa := pattern[i] >= 'A' && pattern[i] <= 'Z' ? pattern[i] + 32 : pattern[i]
			ca := candidate[i] >= 'A' && candidate[i] <= 'Z' ? candidate[i] + 32 : candidate[i]
			if pa != ca {
				ci_prefix = false
				break
			}
		}
		if ci_prefix {
			return 820 - min(len(candidate) - len(pattern), 40)
		}
	}

	// Subsequence match with word-boundary bonus (`_`, camelCase)
	pi := 0
	score := 400
	last_match := -2
	for ci in 0 ..< len(candidate) {
		pa := pattern[pi] >= 'A' && pattern[pi] <= 'Z' ? pattern[pi] + 32 : pattern[pi]
		ca := candidate[ci] >= 'A' && candidate[ci] <= 'Z' ? candidate[ci] + 32 : candidate[ci]
		if pa == ca {
			if ci == 0 || candidate[ci - 1] == '_' || (candidate[ci] >= 'A' && candidate[ci] <= 'Z') {
				score += 35
			} else if ci == last_match + 1 {
				score += 20
			}
			last_match = ci
			pi += 1
			if pi == len(pattern) {
				return max(score - min(len(candidate), 30), 50)
			}
		}
	}
	return 0
}

@(private = "file")
_Builtin_Entry :: struct {
	receiver: string,
	name:     string,
	insert:   string,
	detail:   string,
	kind:     Completion_Kind,
}

// Language-only Odin keywords, built-in operators, and primitive types (ZERO hardcoded library procedures!).
@(private)
_BUILTIN_ENTRIES := [?]_Builtin_Entry{
	{"", "bp",            "bp.",           "^State (self fields)",         .Pin_Ref},
	{"", "self",          "self",          "Hot_Entity",                   .Hot_API},
	{"", "clamp",         "clamp(",        "builtin(v, lo, hi)",           .Procedure},
	{"", "min",           "min(",          "builtin(a, b)",                .Procedure},
	{"", "max",           "max(",          "builtin(a, b)",                .Procedure},
	{"", "abs",           "abs(",          "builtin(x)",                   .Procedure},
	{"", "len",           "len(",          "builtin(x) -> int",            .Procedure},
	{"", "cap",           "cap(",          "builtin(x) -> int",            .Procedure},
	{"", "append",        "append(&",      "builtin(&dyn, elem)",          .Procedure},
	{"", "clear",         "clear(&",       "builtin(&container)",          .Procedure},
	{"", "delete",        "delete(",       "builtin(val)",                 .Procedure},
	{"", "make",          "make(",         "builtin($T, len)",             .Procedure},
	{"", "new",           "new(",          "builtin($T)",                  .Procedure},
	{"", "free",          "free(",         "builtin(ptr)",                 .Procedure},
	{"", "copy",          "copy(",         "builtin(dst, src) -> int",     .Procedure},
	{"", "size_of",       "size_of(",      "builtin($T) -> int",           .Procedure},
	{"", "align_of",      "align_of(",     "builtin($T) -> int",           .Procedure},
	{"", "offset_of",     "offset_of(",    "builtin($T, field) -> uintptr",.Procedure},
	{"", "type_of",       "type_of(",      "builtin(x)",                   .Procedure},
	{"", "import",        "import ",       "keyword (import package)",     .Keyword},
	{"", "defer",         "defer ",        "keyword",                      .Keyword},
	{"", "return",        "return",        "keyword",                      .Keyword},
	{"", "switch",        "switch ",       "keyword",                      .Keyword},
	{"", "for",           "for ",          "keyword",                      .Keyword},
	{"", "proc",          "proc(",         "keyword",                      .Keyword},
	{"", "struct",        "struct {",      "keyword",                      .Keyword},
	{"", "enum",          "enum {",        "keyword",                      .Keyword},
	{"", "union",         "union {",       "keyword",                      .Keyword},
	{"", "bit_field",     "bit_field u8 {\n\tfield: bool | 1,\n}", "bit_field BackingInt { field: Type | bits }", .Keyword},
	{"", "bit_set",       "bit_set[",      "bit_set[Enum; BackingInt]",    .Keyword},
	{"", "distinct",      "distinct ",     "keyword",                      .Keyword},
	{"", "using",         "using ",        "keyword",                      .Keyword},
	{"", "when",          "when ",         "keyword",                      .Keyword},
	{"", "context",       "context",       "implicit runtime context",     .Keyword},
	{"", "nil",           "nil",           "zero/null literal",            .Keyword},
	{"", "true",          "true",          "bool literal",                 .Keyword},
	{"", "false",         "false",         "bool literal",                 .Keyword},
	{"", "f32",           "f32",           "32-bit float",                 .Type_Sym},
	{"", "f64",           "f64",           "64-bit float",                 .Type_Sym},
	{"", "int",           "int",           "pointer-sized signed int",     .Type_Sym},
	{"", "uint",          "uint",          "pointer-sized unsigned int",   .Type_Sym},
	{"", "uintptr",       "uintptr",       "pointer-sized integer",        .Type_Sym},
	{"", "i8",            "i8",            "8-bit signed int",             .Type_Sym},
	{"", "i16",           "i16",           "16-bit signed int",            .Type_Sym},
	{"", "i32",           "i32",           "32-bit int",                   .Type_Sym},
	{"", "i64",           "i64",           "64-bit signed int",            .Type_Sym},
	{"", "u8",            "u8",            "8-bit unsigned int",           .Type_Sym},
	{"", "u16",           "u16",           "16-bit unsigned int",          .Type_Sym},
	{"", "u32",           "u32",           "32-bit unsigned int",          .Type_Sym},
	{"", "u64",           "u64",           "64-bit unsigned int",          .Type_Sym},
	{"", "byte",          "byte",          "alias for u8",                 .Type_Sym},
	{"", "bool",          "bool",          "boolean",                      .Type_Sym},
	{"", "string",        "string",        "UTF-8 slice",                  .Type_Sym},
	{"", "cstring",       "cstring",       "NUL-terminated C string",      .Type_Sym},
	{"", "rawptr",        "rawptr",        "untyped raw pointer",          .Type_Sym},
	{"", "any",           "any",           "type-erased value",            .Type_Sym},
	{"", "typeid",        "typeid",        "runtime type identifier",      .Type_Sym},
	{"", "quaternion128", "quaternion128", "128-bit quaternion",           .Type_Sym},
}

@(private = "package")
_is_vec_like_type :: proc(t: string) -> (dim: int) {
	clean := strings.trim_space(t)
	for strings.has_prefix(clean, "^") {
		clean = strings.trim_space(clean[1:])
	}
	if strings.has_prefix(clean, "[2]") || clean == "Vec2" do return 2
	if strings.has_prefix(clean, "[3]") || clean == "Vec3" do return 3
	if strings.has_prefix(clean, "[4]") || clean == "Vec4" || clean == "Quat" || clean == "quaternion128" do return 4
	return 0
}
// Detects when the cursor sits directly after `for ` (with optional short query) inside a procedure
// so beginners typing `for ` immediately see runnable Odin loop templates!
@(private = "file")
_line_for_statement_context :: proc(src: string, cursor_pos: int) -> (is_for_line: bool, query: string, replace_start: int) {
	pos := clamp(cursor_pos, 0, len(src))
	ls := pos
	for ls > 0 && src[ls - 1] != '\n' do ls -= 1
	line_pre := src[ls:pos]
	work := strings.trim_left_space(line_pre)
	if !strings.has_prefix(work, "for ") && !strings.has_prefix(work, "for\t") {
		return false, "", pos
	}
	// Bail once the user has already started a clause containing `;`, `{`, `..`, or ` in `
	after_for := strings.trim_left_space(work[len("for"):])
	if strings.contains_any(after_for, "{;(") || strings.contains(after_for, "..") || strings.contains(after_for, " in ") {
		return false, "", pos
	}
	if len(after_for) > 12 do return false, "", pos
	for ci in 0 ..< len(after_for) {
		if !is_odin_ident_char(after_for[ci]) do return false, "", pos
	}
	rep_start := pos - len(after_for)
	return true, after_for, rep_start
}

@(private = "file")
_is_internal_codegen_hot_proc :: #force_inline proc(name: string) -> bool {
	return strings.has_prefix(name, "__bpwrap_") ||
	       strings.has_prefix(name, "_mhnode_") ||
	       strings.has_prefix(name, "mhgraph_") ||
	       strings.has_prefix(name, "__")
}

// Queries ranked smart completions for `(src, cursor_pos)` without blocking the main thread!
// Returns true when `replace_start` sits in an Odin type-annotation slot
// (`<ident> : <type>`, `-> <type>`, optionally prefixed by `^` or `[...]`),
// while rejecting `::` declarations and `case ...:` switch arms.
@(private = "file")
_is_type_annotation_context :: proc(src: string, replace_start: int) -> bool {
	if replace_start <= 0 || len(src) == 0 do return false
	i := min(replace_start, len(src)) - 1
	for i >= 0 {
		ch := src[i]
		if ch == ' ' || ch == '\t' || ch == '^' {
			i -= 1
			continue
		}
		if ch == ']' {
			depth := 1
			i -= 1
			for i >= 0 && depth > 0 {
				if src[i] == ']' {
					depth += 1
				} else if src[i] == '[' {
					depth -= 1
				} else if src[i] == '\n' || src[i] == '\r' || src[i] == ';' {
					return false
				}
				i -= 1
			}
			continue
		}
		break
	}
	if i < 0 do return false

	if i >= 1 && src[i] == '>' && src[i - 1] == '-' {
		return true
	}
	if src[i] != ':' do return false
	if i >= 1 && src[i - 1] == ':' do return false

	clause_start := i - 1
	for clause_start >= 0 {
		ch := src[clause_start]
		if ch == '\n' || ch == '\r' || ch == ';' || ch == '{' || ch == '}' {
			clause_start += 1
			break
		}
		clause_start -= 1
	}
	if clause_start < 0 do clause_start = 0
	for clause_start < i && (src[clause_start] == ' ' || src[clause_start] == '\t') {
		clause_start += 1
	}
	if clause_start + 4 <= i && src[clause_start:clause_start + 4] == "case" {
		if clause_start + 4 == i || !is_odin_ident_char(src[clause_start + 4]) {
			return false
		}
	}

	ident_end := i - 1
	for ident_end >= 0 && (src[ident_end] == ' ' || src[ident_end] == '\t') {
		ident_end -= 1
	}
	if ident_end < 0 || !is_odin_ident_char(src[ident_end]) do return false
	ident_start := ident_end
	for ident_start > 0 && is_odin_ident_char(src[ident_start - 1]) {
		ident_start -= 1
	}
	first_ch := src[ident_start]
	if first_ch >= '0' && first_ch <= '9' do return false
	return true
}

@(private = "file")
_Cursor_Scope_Info :: struct {
	brace_depth:            int,
	after_double_colon:     bool,
	after_single_colon:     bool,
	immediate_single_colon: bool,
}

@(private = "file")
_analyze_cursor_scope :: proc(src: string, replace_start: int) -> _Cursor_Scope_Info {
	info: _Cursor_Scope_Info
	lim := clamp(replace_start, 0, len(src))
	if lim == 0 do return info

	// Compute brace depth up to `lim` while ignoring strings, runes, and comments.
	in_line_comment  := false
	block_comment    := 0
	in_str           := false
	in_raw_str       := false
	in_rune          := false
	escaped          := false
	for i := 0; i < lim; i += 1 {
		ch := src[i]
		nxt: byte = i + 1 < lim ? src[i + 1] : 0
		if in_line_comment {
			if ch == '\n' do in_line_comment = false
			continue
		}
		if block_comment > 0 {
			if ch == '/' && nxt == '*' {
				block_comment += 1
				i += 1
			} else if ch == '*' && nxt == '/' {
				block_comment -= 1
				i += 1
			}
			continue
		}
		if in_str {
			if escaped {
				escaped = false
			} else if ch == '\\' {
				escaped = true
			} else if ch == '"' || ch == '\n' {
				in_str = false
			}
			continue
		}
		if in_raw_str {
			if ch == '`' do in_raw_str = false
			continue
		}
		if in_rune {
			if escaped {
				escaped = false
			} else if ch == '\\' {
				escaped = true
			} else if ch == '\'' || ch == '\n' {
				in_rune = false
			}
			continue
		}
		if ch == '/' && nxt == '/' {
			in_line_comment = true
			i += 1
			continue
		}
		if ch == '/' && nxt == '*' {
			block_comment = 1
			i += 1
			continue
		}
		if ch == '"' {
			in_str = true
			continue
		}
		if ch == '`' {
			in_raw_str = true
			continue
		}
		if ch == '\'' {
			in_rune = true
			continue
		}
		if ch == '{' {
			info.brace_depth += 1
		} else if ch == '}' && info.brace_depth > 0 {
			info.brace_depth -= 1
		}
	}

	// Inspect non-whitespace immediately preceding `replace_start` on the same line.
	j := lim - 1
	had_ws := false
	for j >= 0 && (src[j] == ' ' || src[j] == '\t') {
		had_ws = true
		j -= 1
	}
	if j >= 0 && src[j] == ':' {
		if j >= 1 && src[j - 1] == ':' {
			info.after_double_colon = true
		} else {
			// Verify an identifier precedes the single `:` on the same line (not `case ...:`).
			k := j - 1
			for k >= 0 && (src[k] == ' ' || src[k] == '\t') {
				k -= 1
			}
			if k >= 0 && is_odin_ident_char(src[k]) {
				info.after_single_colon = true
				if !had_ws {
					info.immediate_single_colon = true
				}
			}
		}
	}
	return info
}

@(private = "file")
_decl_keyword_typo_score :: proc(prefix: string, kw: string) -> int {
	if len(prefix) < 2 do return 0
	lo := strings.to_lower(prefix, context.temp_allocator)
	switch kw {
	case "struct":
		switch lo {
		case "struck", "struc", "sturct", "strcut", "strct", "stuct", "structt", "srtruct",
		     "strcutu", "strctu", "sruct", "srtuct", "strutc", "strcu", "class":
			return 960
		}
	case "proc":
		switch lo {
		case "func", "fn", "function", "def", "void", "porc", "prco", "procc",
		     "pro", "proced", "fucn", "functin", "funtion", "meth", "method", "sub":
			return 960
		}
	case "enum":
		switch lo {
		case "enm", "enmu", "emun", "eunm", "enu", "enumm", "eumn":
			return 960
		}
	case "union":
		switch lo {
		case "unoin", "unio", "unino", "unnion", "unon":
			return 960
		}
	case "bit_field":
		switch lo {
		case "bitfield", "bit_feild", "bitfeild", "bt_field", "bit_fild", "bit_fld", "bit_feeld":
			return 960
		}
	case "bit_set":
		switch lo {
		case "bit_ste", "bitset", "bit_sett", "bt_set", "bitste":
			return 960
		}
	}
	return 0
}

@(private = "file")
_ODIN_ATTR_SUGGESTIONS := [?][3]string{
	{"pure",              "pure",              "Blueprint Pure Function (exec-less, VM-compiled)"},
	{"node",              "node",              "Expose Odin proc as visual Blueprint node"},
	{"event = \"init\"",    "event = \"init\"",    "Blueprint On Init (BeginPlay) event proc"},
	{"event = \"tick\"",    "event = \"tick\"",    "Blueprint On Tick per-frame event proc"},
	{"event = \"destroy\"", "event = \"destroy\"", "Blueprint On Destroy cleanup event proc"},
	{"event = \"trigger\"",       "event = \"trigger\"",       "Blueprint On Trigger overlap event proc"},
	{"event = \"hit\"",           "event = \"hit\"",           "Blueprint On Hit solid physics collision proc"},
	{"event = \"overlap_enter\"", "event = \"overlap_enter\"", "Blueprint On Overlap Enter trigger volume proc"},
	{"event = \"overlap_exit\"",  "event = \"overlap_exit\"",  "Blueprint On Overlap Exit trigger volume proc"},
	{"event = \"gameplay:Tag\"",  "event = \"gameplay:Gameplay.Custom\"", "Blueprint On Gameplay Event tag-filtered proc"},
	{"event = \"custom\"",        "event = \"custom\"",        "Blueprint Custom Event / Delegate proc"},
	{"component",                 "component",                 "Register struct as Haati ECS Component"},
	{"hot_proc",                  "hot_proc",                  "Export C-ABI proc to Haati hot-reload table"},
	{"hot_script",                "hot_script",                "Idiomatic stateful native hot-script proc (auto state migration)"},
	{"hot_event",                 "hot_event = \"Gameplay.Custom\"", "Idiomatic native Gameplay Event handler (auto-unpacked Hot_Gameplay_Event)"},
	{"bp_node",                   "bp_node={title=\"My_Node\", namespace=\"Custom\"}", "Expose proc in Blueprint palette"},
	{"private = \"file\"",  "private = \"file\"",  "Restrict symbol visibility to current file"},
	{"private",           "private",           "Restrict symbol visibility to current package"},
	{"require",           "require",           "Keep import/decl even if unused (-vet-unused)"},
	{"test",              "test",              "Mark procedure as Odin unit test"},
	{"deprecated",        "deprecated=\"\"",   "Mark symbol deprecated with message"},
	{"init",              "init",              "Run procedure at startup before main"},
	{"fini",              "fini",              "Run procedure at shutdown after main"},
}

// Detects when cursor sits inside an Odin `@(...` attribute block on the current line.
@(private = "file")
_detect_odin_attr_context :: proc(src: string, cursor_pos: int) -> (is_attr: bool, query: string, rep_start: int) {
	pos := clamp(cursor_pos, 0, len(src))
	ls := pos
	for ls > 0 && src[ls - 1] != '\n' do ls -= 1
	line_pre := src[ls:pos]
	at_idx := strings.last_index(line_pre, "@(")
	if at_idx < 0 do return false, "", pos
	after_at := line_pre[at_idx + 2:]
	if strings.index_byte(after_at, ')') >= 0 do return false, "", pos
	// Find last comma inside `@(a, |`
	seg_start := at_idx + 2
	if cm := strings.last_index_byte(after_at, ','); cm >= 0 {
		seg_start = at_idx + 2 + cm + 1
	}
	for ls + seg_start < pos && (src[ls + seg_start] == ' ' || src[ls + seg_start] == '\t') {
		seg_start += 1
	}
	return true, src[ls + seg_start : pos], ls + seg_start
}

// Detects Odin implicit-dot enum shorthand (`mode == .|`, `edge = .|`, `case .|`).
@(private)
_detect_implicit_dot_enum_context :: proc(src: string, replace_start: int) -> (is_implicit_dot: bool, lhs_var: string) {
	p := clamp(replace_start, 0, len(src))
	if p <= 0 || src[p - 1] != '.' do return false, ""
	// Must NOT be preceded by an identifier, `^`, `)`, or `]` (those are member accesses, not implicit enum dots!)
	if p >= 2 {
		prev := src[p - 2]
		if is_odin_ident_char(prev) || prev == '^' || prev == ')' || prev == ']' || prev == '.' {
			return false, ""
		}
	}
	// Scan backward on current line for `<var> == .` / `<var> != .` / `<var> = .`
	ls := p - 1
	for ls > 0 && src[ls - 1] != '\n' do ls -= 1
	pre := strings.trim_right_space(src[ls : p - 1])
	for op in ([4]string{"==", "!=", ":=", "="}) {
		if strings.has_suffix(pre, op) {
			before_op := strings.trim_right_space(pre[:len(pre) - len(op)])
			end := len(before_op)
			st := end
			for st > 0 && is_odin_ident_char(before_op[st - 1]) do st -= 1
			if end > st do return true, before_op[st:end]
		}
	}
	// Check enclosing `switch <var> { ... case .`
	if strings.has_prefix(strings.trim_left_space(pre), "case") {
		scan_start := max(0, ls - 512)
		window := src[scan_start:ls]
		if sw := strings.last_index(window, "switch "); sw >= 0 {
			after_sw := strings.trim_left_space(window[sw + 7:])
			end := 0
			for end < len(after_sw) && is_odin_ident_char(after_sw[end]) do end += 1
			if end > 0 do return true, after_sw[:end]
		}
	}
	return true, ""
}

// Detects when cursor is inside a struct composite literal field-name slot (`Bob{ | }` or `State{ hp = 1, | }`).
@(private)
_detect_struct_literal_type :: proc(src: string, replace_start: int) -> string {
	p := clamp(replace_start, 0, len(src))
	if p <= 1 do return ""
	// Must be at field-name slot (preceded by `{` or `,` ignoring whitespace, NOT `=`)
	j := p - 1
	for j >= 0 && (src[j] == ' ' || src[j] == '\t' || src[j] == '\n' || src[j] == '\r') do j -= 1
	if j < 0 || (src[j] != '{' && src[j] != ',') do return ""

	// Walk back to the enclosing unmatched `{`
	depth := 0
	open_b := -1
	for k := j; k >= 0; k -= 1 {
		ch := src[k]
		if ch == '}' {
			depth += 1
		} else if ch == '{' {
			if depth == 0 {
				open_b = k
				break
			}
			depth -= 1
		} else if ch == ';' && depth == 0 {
			return ""
		}
	}
	if open_b <= 0 do return ""

	t_end := open_b
	for t_end > 0 && (src[t_end - 1] == ' ' || src[t_end - 1] == '\t') do t_end -= 1
	t_start := t_end
	for t_start > 0 && is_odin_ident_char(src[t_start - 1]) do t_start -= 1
	if t_end <= t_start do return ""
	cand := src[t_start:t_end]
	switch cand {
	case "if", "else", "for", "switch", "proc", "struct", "enum", "union", "bit_field",
	     "defer", "case", "when", "or_else",
	     "u8", "u16", "u32", "u64", "u128", "i8", "i16", "i32", "i64", "i128",
	     "uint", "int", "uintptr", "byte",
	     "u16le", "u32le", "u64le", "u128le", "u16be", "u32be", "u64be", "u128be",
	     "i16le", "i32le", "i64le", "i128le", "i16be", "i32be", "i64be", "i128be":
		return ""
	}
	// Guard against control-flow headers (`if ok {`, `for x in items {`, `switch mode {`),
	// proc return headers (`make_bob :: proc() -> Bob {`), and type declarations (`Foo :: struct #packed {`).
	stmt_start := t_start
	for stmt_start > 0 && src[stmt_start - 1] != '\n' && src[stmt_start - 1] != ';' && src[stmt_start - 1] != '{' && src[stmt_start - 1] != '}' {
		stmt_start -= 1
	}
	header_before := strings.trim_space(src[stmt_start:t_start])
	if header_before != "" {
		// Reject type declarations & procedure headers before `cand {`
		if strings.contains(header_before, "::") || strings.contains(header_before, "->") ||
		   strings.contains(header_before, "#packed") || strings.contains(header_before, "#raw_union") {
			// Exception: `FOO :: Bob{` or `f := proc() -> Bob { return Bob{` — allow if `=` or `(` or `,` or `[` or `return` directly precedes `cand`!
			if !strings.has_suffix(header_before, "::") {
				return ""
			}
		}
		// Extract first identifier on the statement to reject `if ... cand {`, `for ... cand {`, `switch ... cand {`, `when ... cand {`
		fw_end := 0
		for fw_end < len(header_before) && is_odin_ident_char(header_before[fw_end]) do fw_end += 1
		if fw_end > 0 {
			switch header_before[:fw_end] {
			case "if", "else", "for", "switch", "when", "case", "defer":
				// Only allow if directly inside an expression delimiter like `if foo(Bob{` or `if x == Bob{`
				if !(strings.has_suffix(header_before, "=") || strings.has_suffix(header_before, "(") ||
				     strings.has_suffix(header_before, ",") || strings.has_suffix(header_before, "[") ||
				     strings.has_suffix(header_before, "{")) {
					return ""
				}
			}
		}
		// Walk back past optional `pkg.` qualifier before `cand` to inspect immediate preceding token
		pre_expr := header_before
		if strings.has_suffix(pre_expr, ".") {
			dot_pos := len(pre_expr) - 1
			for dot_pos > 0 && (pre_expr[dot_pos - 1] == ' ' || pre_expr[dot_pos - 1] == '\t') do dot_pos -= 1
			for dot_pos > 0 && is_odin_ident_char(pre_expr[dot_pos - 1]) do dot_pos -= 1
			pre_expr = strings.trim_right_space(pre_expr[:dot_pos])
		}
		if pre_expr != "" {
			last_c := pre_expr[len(pre_expr) - 1]
			is_expr_delim := last_c == '=' || last_c == '(' || last_c == ',' || last_c == '[' || last_c == '{' || last_c == ':'
			if !is_expr_delim {
				pw_start := len(pre_expr)
				for pw_start > 0 && is_odin_ident_char(pre_expr[pw_start - 1]) do pw_start -= 1
				prev_word := pre_expr[pw_start:]
				switch prev_word {
				case "return", "or_else":
					// Valid value expression: `return Bob{` or `x or_else Bob{`
				case:
					return ""
				}
			}
		}
	}
	return cand
}

@(private = "file")
_Call_Arg_Context :: struct {
	kind:            enum { None, Callback_Proc, Action_Name, Delegate_Name, Tag_Name, Entity_Arg, Proc_Delegate },
	callee:          string,
	prefix:          string,
	rep_start:       int,
	in_quotes:       bool,
	has_close_quote: bool,
	prev_str_arg:    string, // e.g. `"Jump"` when completing arg 2 of `hot.bind_input(hot.self(), "Jump", |)`
	expected_type:   string, // e.g. `proc(a: int, b: f32) -> bool` for `.Proc_Delegate`
}

// Detects when cursor sits inside a string/delegate/action/entity parameter slot of a call like
// `hot.bind_action(|)`, `hot.bind_action(hot.self(), "Jump", "|")`, or `hot.bind_action(hot.self(), "Jump", |)`.
@(private = "file")
_detect_call_arg_completion_context :: proc(src: string, cursor_pos: int, allocator := context.temp_allocator) -> (ctx: _Call_Arg_Context, ok: bool) {
	pos := clamp(cursor_pos, 0, len(src))
	tip, has_tip := extract_call_tip_info(src, pos, context.temp_allocator)
	if !has_tip || tip.callee == "" || tip.active_param < 0 || tip.active_param >= len(tip.params) {
		return {}, false
	}

	raw_param := strings.trim_space(tip.params[tip.active_param])
	param_name := raw_param
	param_type := ""
	if col := strings.index_byte(raw_param, ':'); col >= 0 {
		param_name = strings.trim_space(raw_param[:col])
		param_type = strings.trim_space(raw_param[col + 1:])
	}
	kind := _Call_Arg_Context{}.kind
	switch param_name {
	case "target_proc", "proc_name", "callback_proc", "on_complete_proc":
		kind = .Callback_Proc
	case "action_name":
		kind = .Action_Name
	case "delegate_name":
		kind = .Delegate_Name
	case "tag_name", "tag_prefix":
		kind = .Tag_Name
	case:
		if strings.contains(param_type, "Hot_Entity") {
			kind = .Entity_Arg
		} else if strings.has_prefix(param_type, "proc(") || strings.has_prefix(param_type, "proc ") {
			kind = .Proc_Delegate
		} else {
			return {}, false
		}
	}

	// Scan current line up to `pos` to see whether caret sits inside `"..."` quotes
	ls := pos
	for ls > 0 && src[ls - 1] != '\n' do ls -= 1
	in_q := false
	open_q_at := -1
	for i := ls; i < pos; i += 1 {
		if src[i] == '"' && (i == ls || src[i - 1] != '\\') {
			in_q = !in_q
			if in_q do open_q_at = i
		}
	}

	if (kind == .Entity_Arg || kind == .Proc_Delegate) && in_q {
		return {}, false
	}

	prefix := ""
	rep_start := pos
	has_close := false
	if in_q && open_q_at >= ls {
		rep_start = open_q_at + 1
		prefix = src[rep_start:pos]
		// Check if there is an immediate closing `"` before end-of-line
		for j := pos; j < len(src) && src[j] != '\n' && src[j] != '\r'; j += 1 {
			if src[j] == '"' && (j == pos || src[j - 1] != '\\') {
				has_close = true
				break
			}
		}
	} else {
		// Unquoted argument slot: accept empty right after `,`/`(` or identifier prefix (never after a completed string or `.`)
		s := pos
		for s > ls && is_odin_ident_char(src[s - 1]) do s -= 1
		chk := s
		for chk > ls && (src[chk - 1] == ' ' || src[chk - 1] == '\t') do chk -= 1
		if chk <= ls || (src[chk - 1] != ',' && src[chk - 1] != '(') {
			return {}, false
		}
		rep_start = s
		prefix = src[s:pos]
	}

	// Extract preceding string literal argument on this line (e.g. `"Jump"` -> suggest `on_jump`)
	prev_str := ""
	if kind == .Callback_Proc {
		scan_end := in_q && open_q_at >= ls ? open_q_at : rep_start
		// Walk backward from `scan_end` to find the last `"..."` literal inside this call
		end_q := -1
		for k := scan_end - 1; k >= ls; k -= 1 {
			if src[k] == '"' && (k == ls || src[k - 1] != '\\') {
				if end_q < 0 {
					end_q = k
				} else {
					prev_str = src[k + 1 : end_q]
					break
				}
			} else if src[k] == '(' {
				break
			}
		}
	}

	return _Call_Arg_Context{
		kind            = kind,
		callee          = strings.clone(tip.callee, allocator),
		prefix          = prefix,
		rep_start       = rep_start,
		in_quotes       = in_q,
		has_close_quote = has_close,
		prev_str_arg    = prev_str,
		expected_type   = strings.clone(param_type, allocator),
	}, true
}

@(private = "file")
_sanitize_callback_ident :: proc(raw: string, allocator := context.temp_allocator) -> string {
	b := strings.builder_make(0, len(raw) + 4, allocator)
	for i in 0 ..< len(raw) {
		ch := raw[i]
		if ch >= 'A' && ch <= 'Z' {
			strings.write_byte(&b, ch + 32)
		} else if (ch >= 'a' && ch <= 'z') || (ch >= '0' && ch <= '9') || ch == '_' {
			strings.write_byte(&b, ch)
		} else {
			strings.write_byte(&b, '_')
		}
	}
	res := strings.trim(strings.to_string(b), "_")
	if len(res) == 0 do return ""
	if res[0] >= '0' && res[0] <= '9' {
		return fmt.aprintf("on_%s", res, allocator = allocator)
	}
	return res
}

@(private = "file")
_hot_api_intent_boost :: proc(norm_pref, pkg_alias, proc_name: string) -> int {
	switch norm_pref {
	case "print", "print_string", "print_str", "printstr", "printf", "println":
		if pkg_alias == "hot" {
			switch proc_name {
			case "print":    return 440
			case "print_3d": return 400
			case "log_info": return 220
			}
		}
	case "print3d", "print_3d", "print_world", "world_print":
		if pkg_alias == "hot" {
			if proc_name == "print_3d" do return 460
			if proc_name == "print"    do return 300
		}
	case "bind_input", "bind_input_action":
		if pkg_alias == "hot" {
			switch proc_name {
			case "bind_input":     return 680
			case "bind_inputs":    return 380
			case "bind_move":      return 350
			case "bind_look":      return 345
			case "bind_action":    return 320
			case "bind_delegate":  return 300
			case "bind_debug_key": return 280
			}
		}
	case "bind_action":
		if pkg_alias == "hot" {
			switch proc_name {
			case "bind_action":    return 680
			case "bind_input":     return 380
			case "bind_inputs":    return 340
			case "bind_delegate":  return 310
			}
		}
	case "bind", "input", "action":
		if pkg_alias == "hot" {
			switch proc_name {
			case "bind_input":     return 660
			case "bind_action":    return 620
			case "bind_inputs":    return 360
			case "bind_move":      return 340
			case "bind_look":      return 335
			case "bind_vector":    return 330
			case "bind_delegate":  return 320
			case "bind_debug_key": return 300
			}
		} else if pkg_alias == "phys" {
			if proc_name == "bind_on_hit" || proc_name == "bind_on_overlap" do return 290
		}
	case "key", "keyboard", "rebind":
		if pkg_alias == "hot" {
			switch proc_name {
			case "bind_debug_key":    return 440
			case "rebind_action_key": return 410
			case "bind_input":        return 360
			case "is_action_pressed": return 340
			case "is_action_down":    return 330
			}
		}
	case "save", "checkpoint":
		if pkg_alias == "save" {
			switch proc_name {
			case "begin_slot":  return 440
			case "commit_slot": return 420
			case "set_int":     return 360
			case "get_int":     return 350
			}
		}
	case "camera", "shake", "fov":
		if pkg_alias == "cam" {
			switch proc_name {
			case "add_shake":         return 440
			case "set_fov":           return 420
			case "active":            return 400
			case "set_cursor_locked": return 380
			}
		}
	case "component", "field":
		if pkg_alias == "hot" {
			switch proc_name {
			case "has_component": return 440
			case "get_comp_f32":  return 410
			case "set_comp_f32":  return 405
			case "get_comp_vec3": return 400
			case "set_comp_vec3": return 395
			}
		}
	case "delegate", "bind_delegate", "bind_custom_delegate", "callback":
		if pkg_alias == "hot" {
			switch proc_name {
			case "bind_delegate":      return 450
			case "broadcast_delegate": return 390
			case "bind_action":        return 360
			}
		}
	case "spawn", "instantiate":
		if pkg_alias == "hot" && proc_name == "spawn_prefab"  do return 420
		if pkg_alias == "vfx" && proc_name == "emitter_spawn" do return 340
	case "raycast", "ray", "trace":
		if pkg_alias == "phys" {
			switch proc_name {
			case "raycast":       return 520
			case "line_of_sight": return 440
			case "sphere_cast":   return 420
			case "capsule_cast":  return 400
			case "raycast_all":   return 380
			}
		}
	case "impulse", "force", "velocity", "torque":
		if pkg_alias == "phys" {
			switch proc_name {
			case "add_impulse":        return 520
			case "add_force_at_point": return 450
			case "set_velocity":       return 430
			case "add_torque":         return 410
			}
		}
	case "sound", "audio", "sfx":
		if pkg_alias == "audio" {
			if proc_name == "play_spatial_3d" do return 520
			if proc_name == "set_bus_send"    do return 380
		}
	case "particle", "particles", "vfx", "burst":
		if pkg_alias == "vfx" {
			switch proc_name {
			case "emitter_spawn":           return 500
			case "emit_burst":              return 480
			case "spawn_on_entity_surface": return 430
			case "set_rate":                return 380
			case "set_color":               return 360
			}
		}
	case "async", "job", "jobs", "thread", "parallel", "worker", "io":
		if pkg_alias == "hot" {
			switch proc_name {
			case "async_for":        return 520
			case "async_dispatch":   return 500
			case "async_read_file":  return 440
			case "async_write_file": return 420
			case "async_poll_read":  return 380
			case "async_free_read":  return 350
			}
		}
	case "stamp", "carve", "csg", "destruct", "impact", "slice":
		if pkg_alias == "csg" {
			switch proc_name {
			case "mesh_stamp":        return 520
			case "mesh_stamp_impact": return 490
			case "stamp_entity":      return 440
			case "slice_entity":      return 420
			case "bend":              return 380
			case "dent":              return 360
			case "slice":             return 350
			}
		}
	case "event", "emit", "tag", "surface":
		if pkg_alias == "hot" {
			switch proc_name {
			case "emit_event":         return 480
			case "emit_event_delayed": return 460
			case "bind_on_event":      return 440
			case "get_surface_tag":    return 420
			case "tag_matches":        return 400
			}
		} else if pkg_alias == "vfx" && proc_name == "spawn_on_entity_surface" {
			return 360
		}
	case "water", "ripple":
		if pkg_alias == "vfx" && proc_name == "water_add_ripple" do return 500
	case "move", "slide", "walk", "character", "controller":
		if pkg_alias == "move" {
			switch proc_name {
			case "collide_and_slide": return 540
			case "probe_surface":     return 480
			case "apply_wish_accel":  return 450
			case "apply_friction":    return 430
			case "try_step_up":       return 410
			case "stick_to_surface":  return 390
			case "depenetrate":       return 370
			}
		}
	case "jump", "coyote":
		if pkg_alias == "move" && proc_name == "step_jump_timers" do return 520
	}
	return 0
}

// If the background worker hasn't indexed yet (e.g., in headless unit tests), falls back cleanly
// to an instant in-RAM parse for small buffers (`< 16 KB`).
query_autocomplete_suggestions :: proc(
	src:          string,
	cursor_pos:   int,
	pins:         []Scoped_Pin_Badge = nil,
	force_open:   bool               = false,
	is_scoped:    bool               = true,
	allocator     := context.temp_allocator,
	active_file:  string             = "",
) -> (
	items:         []Autocomplete_Item,
	replace_start: int,
) {
	if is_attr, attr_q, attr_rep := _detect_odin_attr_context(src, cursor_pos); is_attr {
		cands := make([dynamic]Autocomplete_Item, 0, len(_ODIN_ATTR_SUGGESTIONS), allocator)
		for a in _ODIN_ATTR_SUGGESTIONS {
			sc := len(attr_q) == 0 ? 900 : fuzzy_match_score(attr_q, a[0])
			if sc <= 0 do continue
			append(&cands, Autocomplete_Item{
				label       = strings.clone(a[0], allocator),
				insert_text = strings.clone(a[1], allocator),
				detail      = strings.clone(a[2], allocator),
				kind        = .Keyword,
				score       = sc + 500,
			})
		}
		slice.sort_by(cands[:], proc(a, b: Autocomplete_Item) -> bool {
			if a.score != b.score do return a.score > b.score
			return a.label < b.label
		})
		lim := min(len(cands), AUTOCOMPLETE_MAX_RESULTS)
		return cands[:lim], attr_rep
	}

	if dir_items, dir_rep, is_dir_or_tag := query_directive_or_tag_completions(src, cursor_pos, allocator, force_open); is_dir_or_tag {
		return dir_items, dir_rep
	}

	if is_imp, imp_q, imp_rep, in_quotes, has_close, has_al := _line_import_context(src, cursor_pos); is_imp {
		cands := make([dynamic]Autocomplete_Item, 0, 24, allocator)
		_push_imp_cand :: proc(
			cands: ^[dynamic]Autocomplete_Item,
			pkg, det, imp_q: string,
			base_score: int,
			kind: Completion_Kind,
			in_quotes, has_close, has_al: bool,
			alloc: mem.Allocator,
		) {
			if pkg == "" do return
			for ex in cands^ {
				if ex.label == pkg do return
			}
			sc := len(imp_q) == 0 ? base_score : fuzzy_match_score(imp_q, pkg)
			if sc > 0 {
				if len(imp_q) > 0 && base_score > 900 {
					sc += (base_score - 840) / 2
				}
				append(cands, Autocomplete_Item{
					label       = strings.clone(pkg, alloc),
					insert_text = _format_import_insert_text(pkg, in_quotes, has_close, has_al, alloc),
					detail      = strings.clone(det, alloc),
					kind        = kind,
					score       = sc,
				})
			}
		}

		// Always seed curated beginner-essential imports immediately (0ms even before async worker warms up!)
		for cur in _CURATED_IMPORT_PRIORITY {
			prio, cur_det := _import_starter_priority(cur[0])
			k_cur: Completion_Kind = cur[0] == "haati:engine/hot_api" ? .Hot_API : .Type_Sym
			_push_imp_cand(&cands, cur[0], cur_det != "" ? cur_det : cur[1], imp_q, prio, k_cur, in_quotes, has_close, has_al, allocator)
		}
		for dyn in _get_cached_dynamic_import_packages(context.temp_allocator) {
			prio, cur_det := _import_starter_priority(dyn[0])
			k_imp: Completion_Kind = dyn[0] == "haati:engine/hot_api" ? .Hot_API : .Type_Sym
			_push_imp_cand(&cands, dyn[0], cur_det != "" ? cur_det : dyn[1], imp_q, prio, k_imp, in_quotes, has_close, has_al, allocator)
		}
		slice.sort_by(cands[:], proc(a, b: Autocomplete_Item) -> bool {
			if a.score != b.score do return a.score > b.score
			return a.label < b.label
		})
		lim := min(len(cands), AUTOCOMPLETE_MAX_RESULTS)
		return cands[:lim], imp_rep
	}

	arg_ctx, is_arg_ctx := _detect_call_arg_completion_context(src, cursor_pos, context.temp_allocator)

	receiver, prefix, rep_start := extract_completion_context(src, cursor_pos)
	replace_start = is_arg_ctx ? arg_ctx.rep_start : rep_start

	// Support call/indexed dot expressions like `get_outer().|` or `arr[0].|`
	after_chain_dot := false
	{
		tp := clamp(rep_start, 0, len(src))
		for tp > 0 && (src[tp - 1] == ' ' || src[tp - 1] == '\t') do tp -= 1
		if tp > 0 && src[tp - 1] == '.' {
			after_chain_dot = true
		}
	}

	is_imp_dot, imp_dot_lhs := _detect_implicit_dot_enum_context(src, replace_start)
	if after_chain_dot && is_imp_dot {
		// Disambiguate `get_outer().|` vs real implicit enum `.|`
		p_chk := clamp(replace_start, 0, len(src))
		for p_chk > 0 && (src[p_chk - 1] == ' ' || src[p_chk - 1] == '\t') do p_chk -= 1
		if p_chk >= 2 && src[p_chk - 1] == '.' && (src[p_chk - 2] == ')' || src[p_chk - 2] == ']') {
			is_imp_dot = false
		}
	}
	lit_struct := receiver == "" && !is_imp_dot && !is_arg_ctx ? _detect_struct_literal_type(src, replace_start) : ""
	scope := receiver == "" ? _analyze_cursor_scope(src, replace_start) : _Cursor_Scope_Info{}
	top_level_decl_trigger := !is_scoped && scope.brace_depth == 0 && (scope.after_double_colon || scope.immediate_single_colon)

	// Inside a proc body, typing `for ` immediately suggests runnable Odin loop idioms!
	if (is_scoped || scope.brace_depth > 0) && receiver == "" && !is_arg_ctx && !is_imp_dot {
		if is_for_ln, for_q, for_rep := _line_for_statement_context(src, cursor_pos); is_for_ln {
			Loop_Tmpl :: struct { lbl, ins, det: string, prio: int }
			loop_tmpls := [?]Loop_Tmpl{
				{"for i in 0 ..< 10",           "i in 0 ..< 10 {\n\t\n}",           "Range loop (0 to 9)",                1100},
				{"for i in 0 ..= 10",           "i in 0 ..= 10 {\n\t\n}",           "Inclusive range loop (0 to 10)",     1060},
				{"for elem in items",           "elem in items {\n\t\n}",           "For-each over slice/array",          1020},
				{"for elem, idx in items",      "elem, idx in items {\n\t\n}",      "For-each with index",                990},
				{"for i := 0; i < 10; i += 1",  "i := 0; i < 10; i += 1 {\n\t\n}",  "C-style counter loop",               960},
				{"for cond { ... }",            "cond {\n\t\n}",                    "While-style condition loop",         930},
				{"for { ... } (infinite)",      "{\n\tbreak\n}",                    "Infinite loop (WolfGuard protected)", 900},
			}
			lcands := make([dynamic]Autocomplete_Item, 0, len(loop_tmpls), allocator)
			for lt in loop_tmpls {
				sc := len(for_q) == 0 ? lt.prio : fuzzy_match_score(for_q, lt.lbl)
				if sc <= 0 do continue
				append(&lcands, Autocomplete_Item{
					label       = strings.clone(lt.lbl, allocator),
					insert_text = strings.clone(lt.ins, allocator),
					detail      = strings.clone(lt.det, allocator),
					kind        = .Keyword,
					score       = sc,
				})
			}
			if len(lcands) > 0 {
				slice.sort_by(lcands[:], proc(a, b: Autocomplete_Item) -> bool {
					if a.score != b.score do return a.score > b.score
					return a.label < b.label
				})
				return lcands[:], for_rep
			}
		}
	}

	// At file scope, typing `Name :: bit_field |` (before `{`) suggests valid integer backing types!
	if !is_scoped && scope.brace_depth == 0 && receiver == "" && !is_arg_ctx && !is_imp_dot {
		ln_start := replace_start
		for ln_start > 0 && src[ln_start - 1] != '\n' do ln_start -= 1
		before_tok := strings.trim_right_space(src[ln_start:replace_start])
		if strings.has_suffix(before_tok, "bit_field") && (len(before_tok) == len("bit_field") || !is_odin_ident_char(before_tok[len(before_tok) - len("bit_field") - 1])) {
			Bf_Back :: struct { lbl, ins, det: string, prio: int }
			bf_backs := [?]Bf_Back{
				{"u8  { ... }",  "u8 {\n\t${1:flag}: ${2:bool} | ${3:1},\n}",  "8-bit unsigned bit_field backing type (1 byte)",  1200},
				{"u16 { ... }",  "u16 {\n\t${1:flag}: ${2:bool} | ${3:1},\n}", "16-bit unsigned bit_field backing type (2 bytes)", 1160},
				{"u32 { ... }",  "u32 {\n\t${1:flag}: ${2:bool} | ${3:1},\n}", "32-bit unsigned bit_field backing type (4 bytes)", 1140},
				{"u64 { ... }",  "u64 {\n\t${1:flag}: ${2:bool} | ${3:1},\n}", "64-bit unsigned bit_field backing type (8 bytes)", 1100},
				{"uint { ... }", "uint {\n\t${1:flag}: ${2:bool} | ${3:1},\n}","Pointer-sized unsigned bit_field backing type",    1060},
				{"u8",           "u8 ",                                        "8-bit unsigned backing integer",                   1040},
				{"u16",          "u16 ",                                       "16-bit unsigned backing integer",                  1020},
				{"u32",          "u32 ",                                       "32-bit unsigned backing integer",                  1000},
				{"u64",          "u64 ",                                       "64-bit unsigned backing integer",                  980},
			}
			bfc := make([dynamic]Autocomplete_Item, 0, len(bf_backs), allocator)
			for b in bf_backs {
				sc := len(prefix) == 0 ? b.prio : fuzzy_match_score(prefix, b.lbl)
				if sc <= 0 do continue
				append(&bfc, Autocomplete_Item{
					label       = strings.clone(b.lbl, allocator),
					insert_text = strings.clone(b.ins, allocator),
					detail      = strings.clone(b.det, allocator),
					kind        = .Type_Sym,
					score       = sc,
				})
			}
			if len(bfc) > 0 {
				slice.sort_by(bfc[:], proc(a, b: Autocomplete_Item) -> bool {
					if a.score != b.score do return a.score > b.score
					return a.label < b.label
				})
				return bfc[:], replace_start
			}
		}
	}

	// Open automatically inside delegate/action call args, after `.`, implicit enum `.`, struct literal `{`,
	// at top-level `:` / `::` declaration sites, or once >= 1 identifier character is typed (or `Ctrl+Space`).
	if !force_open && !is_arg_ctx && receiver == "" && !after_chain_dot && !is_imp_dot && lit_struct == "" && len(prefix) == 0 && !top_level_decl_trigger {
		return nil, replace_start
	}

	candidates := make([dynamic]Autocomplete_Item, 0, 32, allocator)
	seen := make(map[string]bool, 64, context.temp_allocator)

	kind_boost :: proc(k: Completion_Kind) -> int {
		switch k {
		case .Pin_Ref, .Pin_Copy, .Pin_Out: return 320
		case .Field:                        return 280
		case .Local_Var:                    return 240
		case .Hot_API:                      return 200
		case .Procedure:                    return 150
		case .Type_Sym:                     return 110
		case .Keyword:                      return 60
		}
		return 0
	}

	push_candidate :: proc(
		cands: ^[dynamic]Autocomplete_Item,
		seen:  ^map[string]bool,
		prefix: string,
		lbl, ins, det: string,
		k: Completion_Kind,
		alloc: runtime.Allocator,
		extra_boost: int = 0,
		auto_import_pkg: string = "",
		replace_bare_keyword: bool = false,
	) {
		if lbl == "" do return
		sc := max(fuzzy_match_score(prefix, lbl), _decl_keyword_typo_score(prefix, lbl))
		if sc <= 0 do return
		total_sc := sc + kind_boost(k) + extra_boost
		if lbl in seen^ {
			if replace_bare_keyword {
				// Upgrade bare keyword entries (e.g. `bit_field` -> `bit_field ${1:u8} { ... }`) seeded by `odin_intel`
				for &existing in cands^ {
					if existing.label == lbl && existing.kind == .Keyword && existing.insert_text == existing.label {
						existing.insert_text     = strings.clone(ins, alloc)
						existing.detail          = strings.clone(det, alloc)
						existing.score           = max(existing.score, total_sc)
						if auto_import_pkg != "" {
							existing.auto_import_pkg = strings.clone(auto_import_pkg, alloc)
						}
						return
					}
				}
			}
			return
		}
		seen^[lbl] = true
		append(cands, Autocomplete_Item{
			label           = strings.clone(lbl, alloc),
			insert_text     = strings.clone(ins, alloc),
			detail          = strings.clone(det, alloc),
			kind            = k,
			score           = total_sc,
			auto_import_pkg = auto_import_pkg != "" ? strings.clone(auto_import_pkg, alloc) : "",
		})
	}

	buf_syms:  []Indexed_Symbol   = nil
	pkg_syms:  []Indexed_Symbol   = nil
	bp_vars:   []Scoped_Pin_Badge = nil
	bp_procs:  []string           = nil
	bp_spaces: []string           = nil
	rec_type := ""

	for pin in pins {
		if pin.name == receiver {
			rec_type = pin.odin_type
			break
		}
	}

	cur_pkg_dir := ""
	sync.mutex_lock(&_ac.mu)
	if _ac.req_pkg_dir != "" {
		cur_pkg_dir = strings.clone(_ac.req_pkg_dir, context.temp_allocator)
	}
	if len(_ac.bp_vars) > 0 {
		tv := make([dynamic]Scoped_Pin_Badge, 0, len(_ac.bp_vars), context.temp_allocator)
		for v in _ac.bp_vars {
			append(&tv, Scoped_Pin_Badge{
				name      = strings.clone(v.name, context.temp_allocator),
				odin_type = strings.clone(v.odin_type, context.temp_allocator),
				pass_mode = v.pass_mode,
				is_output = v.is_output,
			})
			if rec_type == "" && v.name == receiver {
				rec_type = strings.clone(v.odin_type, context.temp_allocator)
			}
		}
		bp_vars = tv[:]
	}
	if len(_ac.bp_procs) > 0 {
		tp := make([dynamic]string, 0, len(_ac.bp_procs), context.temp_allocator)
		for p in _ac.bp_procs do append(&tp, strings.clone(p, context.temp_allocator))
		bp_procs = tp[:]
	}
	if len(_ac.bp_spaces) > 0 {
		ts := make([dynamic]string, 0, len(_ac.bp_spaces), context.temp_allocator)
		for s in _ac.bp_spaces do append(&ts, strings.clone(s, context.temp_allocator))
		bp_spaces = ts[:]
	}
	sync.mutex_unlock(&_ac.mu)

	has_space :: proc(spaces: []string, want: string) -> bool {
		for s in spaces do if s == want do return true
		return false
	}

	sync_ltypes_map: map[string]string
	if buf_syms == nil && len(src) <= 16384 {
		sync_syms, sync_ltypes := parse_buffer_symbols_in_ram(src, is_scoped, context.temp_allocator)
		buf_syms = sync_syms
		sync_ltypes_map = sync_ltypes
		if rec_type == "" && receiver != "" {
			if lt, ok := sync_ltypes[receiver]; ok {
				rec_type = lt
			}
		}
	}

	// Always merge syntax-error-resilient top-level declarations (`On_jumpPressed :: proc(...)`, `State :: struct`, etc.)
	// so half-typed statements on earlier lines NEVER blind autocomplete to custom events or structs below!
	if !is_scoped && len(src) > 0 {
		fast_syms := scan_buffer_top_decls_fast(src, context.temp_allocator)
		if len(fast_syms) > 0 {
			merged := make([dynamic]Indexed_Symbol, 0, len(buf_syms) + len(fast_syms), context.temp_allocator)
			have := make(map[string]bool, len(buf_syms) + len(fast_syms), context.temp_allocator)
			for s in buf_syms {
				append(&merged, s)
				k := s.receiver != "" ? fmt.tprintf("%s.%s", s.receiver, s.name) : s.name
				have[k] = true
			}
			for fs in fast_syms {
				k := fs.receiver != "" ? fmt.tprintf("%s.%s", fs.receiver, fs.name) : fs.name
				if !(k in have) {
					have[k] = true
					append(&merged, fs)
				}
			}
			buf_syms = merged[:]
		}
	}

	// Helper: resolve identifier type from pins, local_types, bp_vars, or sync_ltypes
	resolve_ident_type :: proc(name: string, pins: []Scoped_Pin_Badge, bp_vars: []Scoped_Pin_Badge, sync_lt: map[string]string) -> string {
		if name == "" do return ""
		for p in pins do if p.name == name do return p.odin_type
		for bv in bp_vars do if bv.name == name do return bv.odin_type
		if sync_lt != nil {
			if lt, ok := sync_lt[name]; ok do return lt
		}
		return ""
	}

	// Full multi-hop chained & proc-return receiver resolution (`st.bob.|`, `get_outer().inner.|`, `arr[0].|`)
	if receiver != "" || after_chain_dot {
		if chained_t := resolve_chained_member_type(src, replace_start, buf_syms, pkg_syms, pins, bp_vars, sync_ltypes_map, context.temp_allocator); chained_t != "" {
			rec_type = chained_t
			if receiver == "" do receiver = _clean_type_name(chained_t)
		}
	}

	// --- CASE A_ARG: Context-Aware Delegate Callback & Action-Name Call-Argument Completion ---
	if is_arg_ctx {
		format_str_ins :: proc(val: string, in_q, has_close: bool, alloc: mem.Allocator) -> string {
			if in_q {
				return has_close ? strings.clone(val, alloc) : fmt.aprintf("%s\"", val, allocator = alloc)
			}
			return fmt.aprintf("%q", val, allocator = alloc)
		}
		arg_p := arg_ctx.prefix
		switch arg_ctx.kind {
		case .Callback_Proc:
			existing_procs := make(map[string]bool, 16, context.temp_allocator)
			push_cb_proc :: proc(
				cands: ^[dynamic]Autocomplete_Item, seen: ^map[string]bool, existing: ^map[string]bool,
				pname, detail, arg_p: string, in_q, has_close: bool, boost: int, alloc: mem.Allocator,
			) {
				if pname == "" || (pname in seen^) do return
				existing^[pname] = true
				sc := len(arg_p) == 0 ? 900 : fuzzy_match_score(arg_p, pname)
				if sc <= 0 do return
				seen^[pname] = true
				append(cands, Autocomplete_Item{
					label       = fmt.aprintf("\"%s\"", pname, allocator = alloc),
					insert_text = format_str_ins(pname, in_q, has_close, alloc),
					detail      = strings.clone(detail, alloc),
					kind        = .Hot_API,
					score       = sc + boost,
				})
			}
			for bproc in bp_procs {
				push_cb_proc(&candidates, &seen, &existing_procs, bproc, "[Blueprint Callback Proc]", arg_p, arg_ctx.in_quotes, arg_ctx.has_close_quote, 760, allocator)
			}
			for s in buf_syms {
				if s.kind == .Procedure && s.receiver == "" {
					is_life := s.name == "on_init" || s.name == "on_tick" || s.name == "on_destroy"
					if is_life && len(arg_p) == 0 do continue
					b_val := is_life ? 420 : 740
					det := s.detail != "" ? fmt.tprintf("[Callback] %s", s.detail) : "[File Callback Proc]"
					push_cb_proc(&candidates, &seen, &existing_procs, s.name, det, arg_p, arg_ctx.in_quotes, arg_ctx.has_close_quote, b_val, allocator)
				}
			}
			// Always offer 1-click `+ Create callback proc` scaffolding a ready-to-run custom event stub!
			new_name := ""
			if len(arg_p) > 0 {
				new_name = _sanitize_callback_ident(arg_p, context.temp_allocator)
			} else if arg_ctx.prev_str_arg != "" {
				san_act := _sanitize_callback_ident(arg_ctx.prev_str_arg, context.temp_allocator)
				if san_act != "" {
					new_name = strings.has_prefix(san_act, "on_") ? san_act : fmt.tprintf("on_%s", san_act)
				}
			}
			if new_name == "" {
				switch arg_ctx.callee {
				case "bind_move":                             new_name = "on_move"
				case "bind_look":                             new_name = "on_look"
				case "bind_vector", "bind_input_vector":      new_name = "on_move_vector"
				case "bind_debug_key":                        new_name = "on_debug_key"
				case "bind_delegate", "bind_custom_delegate", "subscribe_delegate": new_name = "on_delegate"
				case "bind_on_event", "bind_on_gameplay_event":                     new_name = "on_gameplay_event"
				case "bind_on_hit":                                                 new_name = "on_hit_event"
				case "bind_on_overlap":                                             new_name = "on_overlap_event"
				case "bind_contact", "vfx_bind_contact":                            new_name = "on_vfx_contact"
				case:                                                               new_name = "on_action"
				}
			}
			if new_name != "" && !(new_name in existing_procs) {
				stub_params := ""
				switch arg_ctx.callee {
				case "bind_move", "bind_look", "bind_vector", "bind_input_vector":
					stub_params = "vec: [2]f32"
				case "bind_delegate", "bind_custom_delegate", "subscribe_delegate":
					stub_params = "payload: f32"
				case "bind_on_event", "bind_on_gameplay_event":
					stub_params = "sender: hot.Hot_Entity, target: hot.Hot_Entity, tag: hot.Hot_Gameplay_Tag, vec: [4]f32, flags: u32"
				case "bind_on_hit":
					stub_params = "other: hot.Hot_Entity, point: [3]f32, normal: [3]f32, impulse: f32"
				case "bind_on_overlap":
					stub_params = "other: hot.Hot_Entity, entered: bool"
				}
				stub_comment := arg_ctx.prev_str_arg != "" \
					? fmt.tprintf("// Event callback for %q", arg_ctx.prev_str_arg) \
					: fmt.tprintf("// Callback for %s", arg_ctx.callee)
				stub_decl := fmt.aprintf("@(event = \"custom\")\n%s :: proc(%s) {{\n\t%s\n}}", new_name, stub_params, stub_comment, allocator = allocator)
				append(&candidates, Autocomplete_Item{
					label       = fmt.aprintf("+ Create callback proc '%s'", new_name, allocator = allocator),
					insert_text = format_str_ins(new_name, arg_ctx.in_quotes, arg_ctx.has_close_quote, allocator),
					detail      = fmt.aprintf("Appends @(event = \"custom\") %s :: proc(%s)", new_name, stub_params, allocator = allocator),
					kind        = .Hot_API,
					score       = len(arg_p) > 0 ? 1580 : 1480,
					append_decl = stub_decl,
				})
			}

		case .Tag_Name:
			seen_tags := make(map[string]bool, 16, context.temp_allocator)
			for gt in engine.gameplay_tag_list_all(context.temp_allocator) {
				tnm := engine.gameplay_tag_name(gt)
				if tnm == "" || (tnm in seen_tags) do continue
				seen_tags[tnm] = true
				sc := len(arg_p) == 0 ? 920 : fuzzy_match_score(arg_p, tnm)
				if sc <= 0 do continue
				append(&candidates, Autocomplete_Item{
					label       = fmt.aprintf("\"%s\"", tnm, allocator = allocator),
					insert_text = format_str_ins(tnm, arg_ctx.in_quotes, arg_ctx.has_close_quote, allocator),
					detail      = strings.clone("Registered Gameplay Tag", allocator),
					kind        = .Hot_API,
					score       = sc + 640,
				})
			}
			std_tags := [?]string{"Combat.Damage", "Combat.Kill", "Interact.Use", "Door.Unlock", "Game.WaveCleared", "Enemy.Alert"}
			for tn in std_tags {
				if tn in seen_tags do continue
				seen_tags[tn] = true
				sc := len(arg_p) == 0 ? 820 : fuzzy_match_score(arg_p, tn)
				if sc <= 0 do continue
				append(&candidates, Autocomplete_Item{
					label       = fmt.aprintf("\"%s\"", tn, allocator = allocator),
					insert_text = format_str_ins(tn, arg_ctx.in_quotes, arg_ctx.has_close_quote, allocator),
					detail      = strings.clone("Gameplay Tag Starter", allocator),
					kind        = .Hot_API,
					score       = sc + 500,
				})
			}

		case .Action_Name:
			seen_act := make(map[string]bool, 16, context.temp_allocator)
			// Live registered project Input Manager actions first
			for act in engine.visual_script_list_input_actions(context.temp_allocator) {
				if act == "" || (act in seen_act) do continue
				seen_act[act] = true
				sc := len(arg_p) == 0 ? 920 : fuzzy_match_score(arg_p, act)
				if sc <= 0 do continue
				append(&candidates, Autocomplete_Item{
					label       = fmt.aprintf("\"%s\"", act, allocator = allocator),
					insert_text = format_str_ins(act, arg_ctx.in_quotes, arg_ctx.has_close_quote, allocator),
					detail      = strings.clone("Project Input Action", allocator),
					kind        = .Hot_API,
					score       = sc + 620,
				})
			}
			std_actions := [?]string{"Jump", "Fire", "Interact", "Sprint", "Crouch", "Dash", "Attack", "Pause", "Reload"}
			for act in std_actions {
				if act in seen_act do continue
				seen_act[act] = true
				sc := len(arg_p) == 0 ? 850 : fuzzy_match_score(arg_p, act)
				if sc <= 0 do continue
				append(&candidates, Autocomplete_Item{
					label       = fmt.aprintf("\"%s\"", act, allocator = allocator),
					insert_text = format_str_ins(act, arg_ctx.in_quotes, arg_ctx.has_close_quote, allocator),
					detail      = strings.clone("Input Action Name", allocator),
					kind        = .Hot_API,
					score       = sc + 500,
				})
			}

		case .Delegate_Name:
			std_dels := [?]string{"On_Triggered", "On_Interact", "On_Damage", "On_Death", "On_Complete"}
			for dn in std_dels {
				sc := len(arg_p) == 0 ? 850 : fuzzy_match_score(arg_p, dn)
				if sc <= 0 do continue
				append(&candidates, Autocomplete_Item{
					label       = fmt.aprintf("\"%s\"", dn, allocator = allocator),
					insert_text = format_str_ins(dn, arg_ctx.in_quotes, arg_ctx.has_close_quote, allocator),
					detail      = strings.clone("Custom Delegate Event", allocator),
					kind        = .Hot_API,
					score       = sc + 500,
				})
			}

		case .Entity_Arg:
			// Suggest valid in-scope `Hot_Entity` expressions so beginners inside 0-arg `on_init :: proc()`
			// are guided straight to `hot.self()` (never stranded with undeclared `self`!).
			has_hot_imp := strings.contains(src, "\"haati:engine/hot_api\"")
			hot_imp_line := has_hot_imp ? "" : "hot \"haati:engine/hot_api\""
			seen_ent := make(map[string]bool, 8, context.temp_allocator)

			// 1. In-scope Scoped Node pins of type `Hot_Entity` (e.g. `self` in Scoped Node mode)
			for p in pins {
				if !strings.contains(p.odin_type, "Hot_Entity") || (p.name in seen_ent) do continue
				sc := len(arg_p) == 0 ? 960 : fuzzy_match_score(arg_p, p.name)
				if sc <= 0 do continue
				seen_ent[p.name] = true
				append(&candidates, Autocomplete_Item{
					label       = strings.clone(p.name, allocator),
					insert_text = strings.clone(p.name, allocator),
					detail      = fmt.aprintf("[Pin] %s", p.odin_type, allocator = allocator),
					kind        = .Pin_Copy,
					score       = sc + 660,
				})
			}

			// 2. Enclosing proc's own `Hot_Entity` parameters (e.g. `self: hot.Hot_Entity` in native `@(hot_proc)` procs)
			{
				prefix_src := src[:clamp(arg_ctx.rep_start, 0, len(src))]
				if proc_pos := strings.last_index(prefix_src, ":: proc"); proc_pos >= 0 {
					rem_hdr := prefix_src[proc_pos:]
					if op := strings.index_byte(rem_hdr, '('); op >= 0 {
						if cp := strings.index_byte(rem_hdr[op + 1:], ')'); cp >= 0 {
							param_list := rem_hdr[op + 1 : op + 1 + cp]
							for part in strings.split(param_list, ",", context.temp_allocator) {
								if !strings.contains(part, "Hot_Entity") do continue
								if col := strings.index_byte(part, ':'); col > 0 {
									for pn_raw in strings.split(part[:col], ",", context.temp_allocator) {
										pn := strings.trim_space(pn_raw)
										if pn == "" || (pn in seen_ent) do continue
										sc := len(arg_p) == 0 ? 950 : fuzzy_match_score(arg_p, pn)
										if sc <= 0 do continue
										seen_ent[pn] = true
										append(&candidates, Autocomplete_Item{
											label       = strings.clone(pn, allocator),
											insert_text = strings.clone(pn, allocator),
											detail      = strings.clone("Parameter (Hot_Entity)", allocator),
											kind        = .Local_Var,
											score       = sc + 640,
										})
									}
								}
							}
						}
					}
				}
			}

			// 3. `hot.self()` — always valid inside Clean `.odin` V2 events (`on_init`, `on_tick`, custom events)!
			{
				sc_self := len(arg_p) == 0 ? 940 : max(fuzzy_match_score(arg_p, "hot.self"), fuzzy_match_score(arg_p, "self"))
				if sc_self > 0 {
					append(&candidates, Autocomplete_Item{
						label           = strings.clone("hot.self()", allocator),
						insert_text     = strings.clone("hot.self()", allocator),
						detail          = strings.clone("Current script entity -> Hot_Entity", allocator),
						kind            = .Hot_API,
						score           = sc_self + 620,
						auto_import_pkg = hot_imp_line != "" ? strings.clone(hot_imp_line, allocator) : "",
					})
				}
			}

			// 4. Local `Hot_Entity` variables declared in buffer
			for s in buf_syms {
				if s.kind == .Local_Var && strings.contains(s.detail, "Hot_Entity") && !(s.name in seen_ent) {
					sc := len(arg_p) == 0 ? 860 : fuzzy_match_score(arg_p, s.name)
					if sc <= 0 do continue
					seen_ent[s.name] = true
					append(&candidates, Autocomplete_Item{
						label       = strings.clone(s.name, allocator),
						insert_text = strings.clone(s.name, allocator),
						detail      = strings.clone(s.detail, allocator),
						kind        = .Local_Var,
						score       = sc + 540,
					})
				}
			}

			// 5. Fallback empty entity literal
			{
				sc_nil := len(arg_p) == 0 ? 600 : fuzzy_match_score(arg_p, "hot.Hot_Entity")
				if sc_nil > 0 {
					append(&candidates, Autocomplete_Item{
						label           = strings.clone("hot.Hot_Entity{}", allocator),
						insert_text     = strings.clone("hot.Hot_Entity{}", allocator),
						detail          = strings.clone("Empty / null Hot_Entity", allocator),
						kind            = .Type_Sym,
						score           = sc_nil + 260,
						auto_import_pkg = hot_imp_line != "" ? strings.clone(hot_imp_line, allocator) : "",
					})
				}
			}

		case .Proc_Delegate:
			// First-class Odin `proc(...)` delegate argument: suggest matching inline `proc(...) { ... }` stub + file procs!
			exp_sig := arg_ctx.expected_type != "" ? arg_ctx.expected_type : "proc()"
			if len(arg_p) == 0 || fuzzy_match_score(arg_p, "proc") > 0 {
				inline_stub := fmt.aprintf("%s {{\n\t$0\n}}", exp_sig, allocator = allocator)
				append(&candidates, Autocomplete_Item{
					label       = fmt.aprintf("+ Inline %s {{ ... }}", exp_sig, allocator = allocator),
					insert_text = inline_stub,
					detail      = fmt.aprintf("Generate inline delegate matching %s", exp_sig, allocator = allocator),
					kind        = .Hot_API,
					score       = 1600,
				})
			}
			for s in buf_syms {
				if s.kind == .Procedure && s.receiver == "" {
					sc := len(arg_p) == 0 ? 900 : fuzzy_match_score(arg_p, s.name)
					if sc <= 0 do continue
					append(&candidates, Autocomplete_Item{
						label       = strings.clone(s.name, allocator),
						insert_text = strings.clone(s.name, allocator),
						detail      = s.detail != "" ? strings.clone(s.detail, allocator) : strings.clone("Procedure delegate", allocator),
						kind        = .Procedure,
						score       = sc + 560,
					})
				}
			}

		case .None:
		}
		if len(candidates) > 0 {
			slice.sort_by(candidates[:], proc(a, b: Autocomplete_Item) -> bool {
				if a.score != b.score do return a.score > b.score
				return a.label < b.label
			})
			lim := min(len(candidates), AUTOCOMPLETE_MAX_RESULTS)
			return candidates[:lim], arg_ctx.rep_start
		}
	}

	// --- PRIMARY ENGINE: AST + Package_Index `odin_intel` FIRST for complete Odin files ---
	// Runs BEFORE legacy token scanners so block-scoped locals, chained selectors (`a.b[i].c().|`),
	// pointer auto-deref, cross-package `using`, implicit `.Enum`/`.BitSet`, composite literal fields,
	// and first-class inline `proc(...)` delegates NEVER get shadowed or get corrupted `replace_start`!
	if !is_scoped && odin_source_has_package_decl(src) {
		intel_items, intel_rep, intel_is_member, intel_is_implicit := query_odin_intel_completions(src, cursor_pos, active_file, context.temp_allocator)
		if len(intel_items) > 0 {
			replace_start = intel_rep
			for it in intel_items {
				if it.label in seen do continue
				seen[it.label] = true
				append(&candidates, Autocomplete_Item{
					label           = strings.clone(it.label, allocator),
					insert_text     = strings.clone(it.insert_text, allocator),
					detail          = strings.clone(it.detail, allocator),
					kind            = it.kind,
					score           = it.score,
					auto_import_pkg = it.auto_import_pkg != "" ? strings.clone(it.auto_import_pkg, allocator) : "",
				})
			}
			// For AST-resolved member (`a.b.|`) and implicit `.Enum` completions, return authoritative results directly
			// (avoids legacy flat-`local_types` collisions or wrong `replace_start`)!
			if intel_is_member || intel_is_implicit {
				slice.sort_by(candidates[:], proc(a, b: Autocomplete_Item) -> bool {
					if a.score != b.score do return a.score > b.score
					return a.label < b.label
				})
				lim := min(len(candidates), AUTOCOMPLETE_MAX_RESULTS)
				return candidates[:lim], replace_start
			}
		}
	}

	// --- CASE A0: Odin Implicit-Dot Enum Shorthand (`mode == .|`, `case .|`, `bind_action(..., .|)`) ---
	if is_imp_dot {
		enum_type := _clean_type_name(resolve_ident_type(imp_dot_lhs, pins, bp_vars, sync_ltypes_map))
		if enum_type == "" {
			if _, inf_et := infer_implicit_enum_context(src, replace_start, buf_syms, pkg_syms, pins, bp_vars, sync_ltypes_map); inf_et != "" {
				enum_type = inf_et
			}
		}
		// Collect enum type names declared in buffer so we only suggest real enum variants
		enum_names := make(map[string]bool, 8, context.temp_allocator)
		for s in buf_syms do if s.kind == .Type_Sym && s.detail == "enum" do enum_names[s.name] = true

		for s in buf_syms {
			if s.kind == .Field && s.receiver != "" && (s.receiver in enum_names) {
				if enum_type == "" || s.receiver == enum_type {
					boost := s.receiver == enum_type ? 620 : 220
					push_candidate(&candidates, &seen, prefix, s.name, s.name, fmt.tprintf(".%s (%s)", s.name, s.receiver), .Field, allocator, extra_boost = boost)
				}
			}
		}
		// Dynamic engine / hot_api / stdlib enum variants from `Proc_Catalog` (e.g. `Hot_Trigger_Edge` -> `.Pressed`, `.Released`, `.Held`, `.Both`)!
		if enum_type != "" {
			for cf in engine.proc_catalog_find_type_fields(enum_type, "", context.temp_allocator) {
				push_candidate(&candidates, &seen, prefix, cf.name, cf.name, fmt.tprintf(".%s (%s)", cf.name, enum_type), .Field, allocator, extra_boost = 640)
			}
		}
		slice.sort_by(candidates[:], proc(a, b: Autocomplete_Item) -> bool {
			if a.score != b.score do return a.score > b.score
			return a.label < b.label
		})
		lim := min(len(candidates), AUTOCOMPLETE_MAX_RESULTS)
		return candidates[:lim], replace_start
	}

	// --- CASE A: Dot-Member Completion (`receiver.<prefix>`) ---
	if receiver != "" {
		if receiver == "bp" || receiver == "self" {
			for bv in bp_vars {
				push_candidate(&candidates, &seen, prefix, bv.name, bv.name, fmt.tprintf("[self] %s", bv.odin_type), .Field, allocator)
			}
		}

		// Dynamic Package-Scoped Lookup from live Proc_Catalog (`hot.`, `os.`, `sdl3.`, `runtime.`, `math.`, `engine.`, etc.)
		imp_map := _extract_buffer_import_alias_map(src, context.temp_allocator)
		pkg_query, is_imported := imp_map[receiver]
		if !is_imported {
			pkg_query = receiver
		}
		cat_entries := engine.proc_catalog_entries_for_package(pkg_query, context.temp_allocator)
		for ce in cat_entries {
			ins_s := ce.name
			ckind := Completion_Kind.Procedure
			switch ce.kind {
			case .Procedure, .Proc_Group:
				ins_s = fmt.tprintf("%s(", ce.name)
				ckind = ce.source == .Hot_API ? .Hot_API : .Procedure
			case .Struct, .Enum, .Type_Alias:
				ckind = .Type_Sym
			case .Const:
				ckind = .Local_Var
			}
			auto_imp := ""
			if !is_imported && ce.import_path != "" {
				if _, already_imp := resolve_existing_import_alias(src, ce.import_path, "", context.temp_allocator); !already_imp {
					path_leaf := _default_alias_for_import_path(ce.import_path)
					if ce.import_path == "haati:engine/hot_api" {
						auto_imp = "hot \"haati:engine/hot_api\""
					} else if ce.import_alias != "" && ce.import_alias != path_leaf {
						auto_imp = fmt.tprintf("%s %q", ce.import_alias, ce.import_path)
					} else {
						auto_imp = fmt.tprintf("%q", ce.import_path)
					}
				}
			}
			push_candidate(&candidates, &seen, prefix, ce.name, ins_s, ce.sig, ckind, allocator, auto_import_pkg = auto_imp)
		}

		if vdim := _is_vec_like_type(rec_type); vdim >= 2 {
			push_candidate(&candidates, &seen, prefix, "x", "x", "f32", .Field, allocator)
			push_candidate(&candidates, &seen, prefix, "y", "y", "f32", .Field, allocator)
			if vdim >= 3 {
				push_candidate(&candidates, &seen, prefix, "z", "z", "f32", .Field, allocator)
				push_candidate(&candidates, &seen, prefix, "xyz", "xyz", "[3]f32", .Field, allocator)
			}
			if vdim >= 4 {
				push_candidate(&candidates, &seen, prefix, "w", "w", "f32", .Field, allocator)
			}
			push_candidate(&candidates, &seen, prefix, "xy", "xy", "[2]f32", .Field, allocator)
		}

		struct_key := rec_type != "" ? _clean_type_name(rec_type) : receiver
		for s in buf_syms {
			if s.receiver != "" && (s.receiver == receiver || s.receiver == struct_key) {
				push_candidate(&candidates, &seen, prefix, s.name, s.insert_text, s.detail, s.kind, allocator)
			}
		}
		// Include `using` embedded parent struct fields recursively!
		if struct_key != "" {
			usings := extract_struct_using_map(src, context.temp_allocator)
			for uf in collect_using_inherited_fields(struct_key, buf_syms, pkg_syms, usings, context.temp_allocator) {
				push_candidate(&candidates, &seen, prefix, uf.name, uf.insert_text, uf.detail, uf.kind, allocator)
			}
			// Dynamic stdlib / engine struct & enum fields from `Proc_Catalog`!
			for cf in engine.proc_catalog_find_type_fields(struct_key, "", context.temp_allocator) {
				push_candidate(&candidates, &seen, prefix, cf.name, cf.name, cf.odin_type, .Field, allocator)
			}
		}
	} else {
		// --- CASE B: Free Identifier Completion (`<prefix>`) ---
		is_top_decl_double := !is_scoped && scope.brace_depth == 0 && scope.after_double_colon
		is_top_decl_single := !is_scoped && scope.brace_depth == 0 && scope.immediate_single_colon && len(prefix) == 0
		is_type_pos := _is_type_annotation_context(src, replace_start)

		if lit_struct != "" {
			// Struct Composite Literal (`Bob{ | }` / `State{ hp = 100, | }`) -> suggest fields first!
			for s in buf_syms {
				if s.kind == .Field && s.receiver == lit_struct {
					ins_fld := fmt.tprintf("%s = ", s.name)
					push_candidate(&candidates, &seen, prefix, s.name, ins_fld, fmt.tprintf("[field] %s", s.detail), .Field, allocator, extra_boost = 620)
				}
			}
		}

		if is_top_decl_double {
			// File-scope `Name :: |` -> prioritize valid Odin declaration keywords & tabstop templates!
			push_candidate(&candidates, &seen, prefix, "struct",    "struct {\n\t$0\n}",                                "struct { field: Type } — Odin data type",               .Keyword, allocator, 540, replace_bare_keyword = true)
			push_candidate(&candidates, &seen, prefix, "proc",      "proc($1) {\n\t$0\n}",                              "proc(args) -> Ret { ... } — Odin procedure",            .Keyword, allocator, 535, replace_bare_keyword = true)
			push_candidate(&candidates, &seen, prefix, "enum",      "enum ${1:u8} {\n\t$0\n}",                          "enum u8 { A, B } — Odin enumeration",                   .Keyword, allocator, 530, replace_bare_keyword = true)
			push_candidate(&candidates, &seen, prefix, "union",     "union {\n\t$0\n}",                                 "union { TypeA, TypeB } — tagged union",                 .Keyword, allocator, 525, replace_bare_keyword = true)
			push_candidate(&candidates, &seen, prefix, "bit_field", "bit_field ${1:u8} {\n\t${2:flag}: ${3:bool} | ${4:1},\n}", "bit_field u8 { flag: bool | 1 } — packed bit fields", .Keyword, allocator, 522, replace_bare_keyword = true)
			push_candidate(&candidates, &seen, prefix, "bit_set",   "bit_set[${1:My_Enum}; ${2:u8}]",                   "bit_set[Enum; u8] — compact enum bitflags",             .Keyword, allocator, 520, replace_bare_keyword = true)
			push_candidate(&candidates, &seen, prefix, "distinct",  "distinct ",                                        "distinct Base_Type — strong typedef",                   .Keyword, allocator, 515, replace_bare_keyword = true)
		} else if is_top_decl_single {
			// File-scope `Name:|` -> offer `::` constant declaration upgrades right alongside field/var types!
			push_candidate(&candidates, &seen, "", ":: struct",    ": struct {\n\t$0\n}",                                "Constant struct declaration (adds 2nd ':')",    .Keyword, allocator, 540)
			push_candidate(&candidates, &seen, "", ":: proc",      ": proc($1) {\n\t$0\n}",                              "Constant proc declaration (adds 2nd ':')",      .Keyword, allocator, 535)
			push_candidate(&candidates, &seen, "", ":: enum",      ": enum ${1:u8} {\n\t$0\n}",                          "Constant enum declaration (adds 2nd ':')",      .Keyword, allocator, 530)
			push_candidate(&candidates, &seen, "", ":: union",     ": union {\n\t$0\n}",                                 "Constant union declaration (adds 2nd ':')",     .Keyword, allocator, 525)
			push_candidate(&candidates, &seen, "", ":: bit_field", ": bit_field ${1:u8} {\n\t${2:flag}: ${3:bool} | ${4:1},\n}", "Constant bit_field declaration (adds 2nd ':')", .Keyword, allocator, 522)
			push_candidate(&candidates, &seen, "", ":: bit_set",   ": bit_set[${1:My_Enum}; ${2:u8}]",                   "Constant bit_set declaration (adds 2nd ':')",   .Keyword, allocator, 520)
		}

		if !is_type_pos && !is_top_decl_double {
			for pin in pins {
				if pin.is_output {
					push_candidate(&candidates, &seen, prefix, pin.name, pin.name, fmt.tprintf("-> Out %s", pin.odin_type), .Pin_Out, allocator)
				} else if pin.pass_mode == .By_Reference {
					push_candidate(&candidates, &seen, prefix, pin.name, pin.name, fmt.tprintf("[Ref] ^%s", pin.odin_type), .Pin_Ref, allocator)
					deref_lbl := fmt.tprintf("%s^", pin.name)
					push_candidate(&candidates, &seen, prefix, deref_lbl, deref_lbl, fmt.tprintf("[Deref] %s", pin.odin_type), .Pin_Ref, allocator)
				} else {
					push_candidate(&candidates, &seen, prefix, pin.name, pin.name, fmt.tprintf("[Copy] %s", pin.odin_type), .Pin_Copy, allocator)
				}
			}

			// Blueprint `using self` variables & custom procedures!
			if is_scoped && (len(bp_spaces) == 0 || has_space(bp_spaces, "self")) {
				for bv in bp_vars {
					push_candidate(&candidates, &seen, prefix, bv.name, bv.name, fmt.tprintf("[using self] %s", bv.odin_type), .Pin_Ref, allocator)
				}
				for bproc in bp_procs {
					push_candidate(&candidates, &seen, prefix, bproc, fmt.tprintf("\"%s\"", bproc), "[Blueprint Proc]", .Hot_API, allocator)
				}
			} else if !is_scoped && scope.brace_depth > 0 && len(bp_procs) > 0 {
				for bproc in bp_procs {
					det := "[Blueprint Event]"
					for s in buf_syms {
						if s.receiver == "" && s.name == bproc && s.detail != "" {
							det = fmt.tprintf("[Blueprint Event] %s", s.detail)
							break
						}
					}
					push_candidate(&candidates, &seen, prefix, bproc, fmt.tprintf("%s(", bproc), det, .Hot_API, allocator, extra_boost = 160)
				}
			}

			// Active `using math` / `using linalg` unqualified symbol injection from live Proc_Catalog!
			if has_space(bp_spaces, "using_math") {
				for ce in engine.proc_catalog_entries_for_package("core:math", context.temp_allocator) {
					ins_s := (ce.kind == .Procedure || ce.kind == .Proc_Group) ? fmt.tprintf("%s(", ce.name) : ce.name
					push_candidate(&candidates, &seen, prefix, ce.name, ins_s, fmt.tprintf("[using math] %s", ce.sig), .Procedure, allocator)
				}
			}
			if has_space(bp_spaces, "using_linalg") {
				for ce in engine.proc_catalog_entries_for_package("core:math/linalg", context.temp_allocator) {
					ins_s := (ce.kind == .Procedure || ce.kind == .Proc_Group) ? fmt.tprintf("%s(", ce.name) : ce.name
					push_candidate(&candidates, &seen, prefix, ce.name, ins_s, fmt.tprintf("[using linalg] %s", ce.sig), .Procedure, allocator)
				}
			}
		}

		is_file_top_stmt := !is_scoped && scope.brace_depth == 0 && !is_top_decl_double && !is_top_decl_single && !is_type_pos

		// File top-level (`brace_depth == 0`) zero-knowledge scaffolds:
		// Suggest valid Odin & Haati Blueprint declarations (`import hot`, `@(event = "init") on_init`,
		// `@(event = "tick") on_tick`, `State :: struct`, custom procs) — NEVER illegal top-level function calls!
		if is_file_top_stmt {
			Top_Scaffold :: struct {
				label:   string,
				insert:  string,
				detail:  string,
				aliases: []string,
				kind:    Completion_Kind,
				boost:   int,
			}
			has_hot_imp_top := strings.contains(src, "\"haati:engine/hot_api\"")
			scaffolds := [?]Top_Scaffold{
				{
					label   = "import hot \"haati:engine/hot_api\"",
					insert  = "import hot \"haati:engine/hot_api\"",
					detail  = "Import Haati Hot API (print, input, physics, spawn)",
					aliases = {"import", "imp", "hot", "api"},
					kind    = .Hot_API,
					boost   = has_hot_imp_top ? 220 : 680,
				},
				{
					label   = "on_init :: proc()  [BeginPlay]",
					insert  = "@(event = \"init\")\non_init :: proc() {\n\t\n}",
					detail  = "Runs once when entity spawns (BeginPlay)",
					aliases = {"on_init", "on", "init", "begin", "beginplay", "start", "event"},
					kind    = .Hot_API,
					boost   = 660,
				},
				{
					label   = "on_tick :: proc(dt: f32)  [Update]",
					insert  = "@(event = \"tick\")\non_tick :: proc(dt: f32) {\n\t\n}",
					detail  = "Runs every frame with delta time `dt`",
					aliases = {"on_tick", "on", "tick", "update", "frame", "event"},
					kind    = .Hot_API,
					boost   = 640,
				},
				{
					label   = "on_destroy :: proc()  [Cleanup]",
					insert  = "@(event = \"destroy\")\non_destroy :: proc() {\n\t\n}",
					detail  = "Runs when entity is destroyed",
					aliases = {"on_destroy", "on", "destroy", "cleanup", "event"},
					kind    = .Hot_API,
					boost   = 600,
				},
				{
					label   = "on_custom :: proc()  [Callback / Delegate]",
					insert  = "@(event = \"custom\")\non_custom :: proc() {\n\t\n}",
					detail  = "Custom input/delegate callback procedure",
					aliases = {"on_custom", "on", "custom", "callback", "delegate", "event"},
					kind    = .Hot_API,
					boost   = 590,
				},
				{
					label   = "State :: struct { ... }",
					insert  = "State :: struct {\n\t\n}",
					detail  = "Persistent component fields for this script",
					aliases = {"State", "state", "struct", "fields", "vars", "data"},
					kind    = .Type_Sym,
					boost   = 620,
				},
				{
					label   = "my_proc :: proc() { ... }",
					insert  = "my_proc :: proc() {\n\t\n}",
					detail  = "Declare a helper Odin procedure",
					aliases = {"proc", "func", "fn", "function", "def", "my_proc"},
					kind    = .Procedure,
					boost   = 560,
				},
			}
			lo_pref := strings.to_lower(prefix, context.temp_allocator)
			for sc in scaffolds {
				best_s := len(prefix) == 0 ? 900 : fuzzy_match_score(prefix, sc.label)
				if len(prefix) > 0 {
					for al in sc.aliases {
						best_s = max(best_s, fuzzy_match_score(lo_pref, al))
					}
				}
				if best_s <= 0 || (sc.label in seen) do continue
				seen[sc.label] = true
				append(&candidates, Autocomplete_Item{
					label       = strings.clone(sc.label, allocator),
					insert_text = strings.clone(sc.insert, allocator),
					detail      = strings.clone(sc.detail, allocator),
					kind        = sc.kind,
					score       = best_s + kind_boost(sc.kind) + sc.boost,
				})
			}
		}

		// Package aliases from imported buffer statements & discovered packages (inside procs/types, not blank file top!)
		if !is_top_decl_double && !is_file_top_stmt {
			imp_map := _extract_buffer_import_alias_map(src, context.temp_allocator)
			for alias, spec_path in imp_map {
				push_candidate(&candidates, &seen, prefix, alias, fmt.tprintf("%s.", alias), spec_path, .Type_Sym, allocator)
			}
			for pk in engine.proc_catalog_match_package_aliases(prefix, context.temp_allocator) {
				if pk.alias != "" {
					k_pk: Completion_Kind = pk.source == .Hot_API ? .Hot_API : .Type_Sym
					push_candidate(&candidates, &seen, prefix, pk.alias, fmt.tprintf("%s.", pk.alias), pk.import_path, k_pk, allocator)
				}
			}
		}

		for s in buf_syms {
			if s.receiver == "" && (s.name != prefix || s.kind == .Procedure || s.kind == .Hot_API) && ((!is_type_pos && !is_top_decl_double) || s.kind == .Type_Sym) {
				push_candidate(&candidates, &seen, prefix, s.name, s.insert_text, s.detail, s.kind, allocator)
			}
		}
		if !is_type_pos && !is_top_decl_double && !is_file_top_stmt {
			for he in engine.hot_proc_entries() {
				if _is_internal_codegen_hot_proc(he.name) do continue
				push_candidate(&candidates, &seen, prefix, he.name, fmt.tprintf("%s(", he.name), "@(hot_proc)", .Hot_API, allocator)
			}
			// Bare-word `hot.*` completion (`print`, `bind_input`, `bind_action`, `spawn`, `custom_hot_print`, etc.)
			// PLUS instant top gameplay calls on empty-line `Ctrl+Space` inside a proc body,
			// with automatic `hot "haati:engine/hot_api"` import injection (honoring existing custom alias
			// AND disambiguating collisions like `import hot "project:lib/heat"` -> `hot_2`!)
			hot_al, has_hot_imp := resolve_existing_import_alias(src, "haati:engine/hot_api", "", context.temp_allocator)
			eff_hot_al := ""
			hot_auto_imp := ""
			if has_hot_imp {
				eff_hot_al = hot_al != "" ? hot_al : "hot"
			} else {
				eff_hot_al = "hot"
				if is_import_alias_taken_by_other(src, eff_hot_al, "haati:engine/hot_api") {
					for sfx in 2 ..< 32 {
						cand_al := fmt.tprintf("hot_%d", sfx)
						if !is_import_alias_taken_by_other(src, cand_al, "haati:engine/hot_api") {
							eff_hot_al = cand_al
							break
						}
					}
				}
				hot_auto_imp = fmt.tprintf("%s \"haati:engine/hot_api\"", eff_hot_al)
			}
			if len(prefix) == 0 && force_open {
				Starter_Call :: struct { pkg, alias, name: string, boost: int }
				starters := [?]Starter_Call{
					{"haati:engine/hot_api", "hot",   "print",             520},
					{"haati:engine/hot_api", "hot",   "bind_input",        515},
					{"haati:engine/hot_api", "hot",   "bind_action",       500},
					{"haati:engine/hot_api", "hot",   "bind_move",         480},
					{"haati:engine/hot_api", "hot",   "print_3d",          470},
					{"haati:engine/hot_api", "hot",   "bind_debug_key",    450},
					{"haati:engine/hot_api", "hot",   "bind_delegate",     440},
					{"haati:engine/hot_api", "hot",   "emit_event",        435},
					{"haati:engine/hot_api", "hot",   "bind_on_event",     430},
					{"haati:engine/hot_api", "hot",   "poll_events",       425},
					{"haati:engine/hot_api", "hot",   "spawn_prefab",      420},
					{"haati:engine/move",    "move",  "collide_and_slide", 410},
					{"haati:engine/phys",    "phys",  "raycast",           400},
					{"haati:engine/phys",    "phys",  "line_of_sight",     395},
					{"haati:engine/phys",    "phys",  "sphere_cast",       390},
					{"haati:engine/hot_api", "hot",   "debug_draw_line",   385},
					{"haati:engine/hot_api", "hot",   "debug_draw_sphere", 382},
					{"haati:engine/hot_api", "hot",   "log_info",          380},
				}
				for stc in starters {
					eff_al := stc.alias
					auto_imp := ""
					if stc.pkg == "haati:engine/hot_api" {
						eff_al = eff_hot_al
						auto_imp = hot_auto_imp
					} else if ex_al, has_im := resolve_existing_import_alias(src, stc.pkg, "", context.temp_allocator); has_im {
						eff_al = ex_al != "" ? ex_al : stc.alias
					} else {
						auto_imp = fmt.tprintf("%q", stc.pkg)
					}
					lbl := fmt.tprintf("%s.%s", eff_al, stc.name)
					if lbl in seen do continue
					det := "Haati Gameplay API"
					if ce, ok_ce := engine.proc_catalog_find_entry(stc.pkg, stc.name, context.temp_allocator); ok_ce && ce.sig != "" {
						det = ce.sig
					}
					seen[lbl] = true
					append(&candidates, Autocomplete_Item{
						label           = strings.clone(lbl, allocator),
						insert_text     = fmt.aprintf("%s.%s(", eff_al, stc.name, allocator = allocator),
						detail          = strings.clone(det, allocator),
						kind            = .Hot_API,
						score           = 900 + kind_boost(.Hot_API) + stc.boost,
						auto_import_pkg = auto_imp != "" ? strings.clone(auto_imp, allocator) : "",
					})
				}
			} else if len(prefix) >= 2 {
				norm_pref := strings.to_lower(prefix, context.temp_allocator)
				if strings.has_prefix(norm_pref, "custom_hot_") {
					norm_pref = norm_pref[len("custom_hot_"):]
				} else if strings.has_prefix(norm_pref, "hot_") {
					norm_pref = norm_pref[len("hot_"):]
				}

				// Single O(1)-indexed catalog query across all 6 L0 Gameplay API packages (`hot_api`,
				// `move`, `phys`, `csg`, `vfx`, `audio`), Project Libraries (`project:lib/*`),
				// and per-project Pinned Packages (zero deep-cloning, zero non-pinned scan!).
				cur_file_pkg, _, _ := engine.extract_odin_package_name(src, context.temp_allocator)
				lo_pref_xp := strings.to_lower(prefix, context.temp_allocator)
				_XP_Alias_Cache :: struct {
					eff_al:   string,
					auto_imp: string,
					skip:     bool,
				}
				xp_alias_cache := make(map[string]_XP_Alias_Cache, 16, context.temp_allocator)

				for ce in engine.proc_catalog_query_ac_procs(prefix, context.temp_allocator) {
					if ce.source == .Hot_API {
						eff_al := eff_hot_al
						auto_imp := hot_auto_imp
						if ce.import_path != "haati:engine/hot_api" {
							ac_inf, cached := xp_alias_cache[ce.import_path]
							if !cached {
								ex_al, already_imp := resolve_existing_import_alias(src, ce.import_path, "", context.temp_allocator)
								path_leaf := _default_alias_for_import_path(ce.import_path)
								if already_imp {
									ac_inf = _XP_Alias_Cache{eff_al = ex_al != "" ? ex_al : path_leaf}
								} else {
									want_al := ce.alias != "" ? ce.alias : (ce.package_name != "" ? ce.package_name : path_leaf)
									c_al := want_al
									need_ex := c_al != "" && c_al != path_leaf
									if is_import_alias_taken_by_other(src, c_al, ce.import_path) {
										need_ex = true
										for sfx in 2 ..< 32 {
											cand_al := fmt.tprintf("%s_%d", want_al, sfx)
											if !is_import_alias_taken_by_other(src, cand_al, ce.import_path) {
												c_al = cand_al
												break
											}
										}
									}
									a_imp := need_ex && c_al != "" \
										? fmt.tprintf("%s %q", c_al, ce.import_path) \
										: fmt.tprintf("%q", ce.import_path)
									ac_inf = _XP_Alias_Cache{eff_al = c_al, auto_imp = a_imp}
								}
								xp_alias_cache[ce.import_path] = ac_inf
							}
							eff_al   = ac_inf.eff_al
							auto_imp = ac_inf.auto_imp
						}

						lbl := fmt.tprintf("%s.%s", eff_al, ce.name)
						if lbl in seen do continue
						sc := max(fuzzy_match_score(prefix, ce.name), fuzzy_match_score(norm_pref, ce.name))
						sc = max(sc, fuzzy_match_score(prefix, lbl))
						intent_b := _hot_api_intent_boost(norm_pref, ce.alias != "" ? ce.alias : eff_al, ce.name)
						if sc <= 0 && intent_b > 0 {
							sc = 620
						}
						if sc <= 0 && ce.doc != "" && strings.contains(strings.to_lower(ce.doc, context.temp_allocator), norm_pref) {
							sc = 260
						}
						if sc <= 0 do continue
						seen[lbl] = true
						append(&candidates, Autocomplete_Item{
							label           = strings.clone(lbl, allocator),
							insert_text     = fmt.aprintf("%s.%s(", eff_al, ce.name, allocator = allocator),
							detail          = strings.clone(ce.sig, allocator),
							kind            = .Hot_API,
							score           = sc + kind_boost(.Hot_API) + intent_b + 120,
							auto_import_pkg = auto_imp != "" ? strings.clone(auto_imp, allocator) : "",
						})
						continue
					}

					ac_inf, cached := xp_alias_cache[ce.import_path]
					if !cached {
						// Never suggest cyclic self-imports for the file's own project directory;
						// distinct folders sharing the same `package` name MUST remain importable!
						is_self_pkg := false
						if ce.source == .Project {
							if cur_pkg_dir != "" && ce.dir_path != "" {
								is_self_pkg = engine.paths_equal(cur_pkg_dir, ce.dir_path)
							} else if cur_file_pkg != "" && cur_file_pkg == ce.package_name {
								is_self_pkg = true
							}
						}
						if is_self_pkg {
							ac_inf = _XP_Alias_Cache{skip = true}
						} else {
							ex_al, already_imp := resolve_existing_import_alias(src, ce.import_path, "", context.temp_allocator)
							path_leaf := _default_alias_for_import_path(ce.import_path)
							eff_al := ""
							auto_imp := ""
							if already_imp {
								eff_al = ex_al != "" ? ex_al : path_leaf
							} else {
								want_al := ce.alias != "" ? ce.alias : (ce.package_name != "" ? ce.package_name : path_leaf)
								eff_al = want_al
								need_ex := eff_al != "" && eff_al != path_leaf
								if is_import_alias_taken_by_other(src, eff_al, ce.import_path) {
									need_ex = true
									for sfx in 2 ..< 32 {
										cand_al := fmt.tprintf("%s_%d", want_al, sfx)
										if !is_import_alias_taken_by_other(src, cand_al, ce.import_path) {
											eff_al = cand_al
											break
										}
									}
								}
								auto_imp = need_ex && eff_al != "" \
									? fmt.tprintf("%s %q", eff_al, ce.import_path) \
									: fmt.tprintf("%q", ce.import_path)
							}
							ac_inf = _XP_Alias_Cache{eff_al = eff_al, auto_imp = auto_imp}
						}
						xp_alias_cache[ce.import_path] = ac_inf
					}
					if ac_inf.skip do continue

					lbl := ac_inf.eff_al != "" ? fmt.tprintf("%s.%s", ac_inf.eff_al, ce.name) : ce.name
					if lbl in seen do continue
					sc := max(fuzzy_match_score(prefix, ce.name), fuzzy_match_score(prefix, lbl))
					if sc <= 0 && len(lo_pref_xp) >= 3 && ce.doc != "" && strings.contains(strings.to_lower(ce.doc, context.temp_allocator), lo_pref_xp) {
						sc = 460
					}
					if sc <= 0 do continue
					seen[lbl] = true
					pkg_boost := ce.is_library ? 155 : 55
					det := ce.is_library \
						? fmt.tprintf("[lib] %s", ce.sig != "" ? ce.sig : ce.import_path) \
						: (ce.sig != "" ? ce.sig : ce.import_path)
					append(&candidates, Autocomplete_Item{
						label           = strings.clone(lbl, allocator),
						insert_text     = fmt.aprintf("%s(", lbl, allocator = allocator),
						detail          = strings.clone(det, allocator),
						kind            = .Procedure,
						score           = sc + kind_boost(.Procedure) + pkg_boost,
						auto_import_pkg = ac_inf.auto_imp != "" ? strings.clone(ac_inf.auto_imp, allocator) : "",
					})
				}
			}
		}

		// Persistent Custom & Built-in User Snippets (trigger prefix -> Tab-jumpable Odin template!)
		if !is_type_pos && len(prefix) >= 2 {
			for sn in user_snippets_snapshot(context.temp_allocator) {
				if sn.trigger == "" do continue
				if is_top_decl_double && sn.trigger != "struct" && sn.trigger != "enum" && sn.trigger != "union" && sn.trigger != "proc" && sn.trigger != "bit_field" && sn.trigger != "bit_set" {
					continue
				}
				det := sn.is_builtin ? fmt.tprintf("Template: %s", sn.name) : fmt.tprintf("Custom Snippet: %s", sn.name)
				boost := sn.is_builtin ? 140 : 210
				push_candidate(&candidates, &seen, prefix, sn.trigger, sn.body, det, .Keyword, allocator, extra_boost = boost, replace_bare_keyword = true)
			}
		}

		for b in _BUILTIN_ENTRIES {
			if b.receiver == "" {
				if is_file_top_stmt && (b.name == "bp" || b.name == "self") do continue
				if is_top_decl_double {
					if b.kind == .Type_Sym || b.name == "proc" || b.name == "struct" || b.name == "enum" || b.name == "union" || b.name == "bit_field" || b.name == "bit_set" {
						push_candidate(&candidates, &seen, prefix, b.name, b.insert, b.detail, b.kind, allocator, replace_bare_keyword = true)
					}
				} else if !is_type_pos || b.kind == .Type_Sym || strings.has_suffix(b.insert, ".") || b.name == "proc" || b.name == "struct" || b.name == "enum" || b.name == "union" || b.name == "bit_field" || b.name == "bit_set" {
					push_candidate(&candidates, &seen, prefix, b.name, b.insert, b.detail, b.kind, allocator, replace_bare_keyword = true)
				}
			}
		}
	}

	slice.sort_by(candidates[:], proc(a, b: Autocomplete_Item) -> bool {
		if a.score != b.score do return a.score > b.score
		return a.label < b.label
	})

	limit := min(len(candidates), AUTOCOMPLETE_MAX_RESULTS)
	return candidates[:limit], replace_start
}
