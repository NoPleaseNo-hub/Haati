package code_studio

// =============================================================================
// THROTTLED ASYNC SMART AUTOCOMPLETE ENGINE (`code_autocomplete.odin`)
// =============================================================================
// Zero-stutter, context-aware Odin autocomplete built on `core:odin/parser`:
//   - 1 persistent sleeping worker thread (`sync.Cond`, `0.0%` CPU when idle,
//     `120 ms` debounce so typing never floods cores or blocks the main thread).
//   - Understands:
//       1. Scoped Node Pins (`● Copy` vs `◆ ^Ref` with dereference hints & types)
//       2. Local variables, loop iterators, constants, procs & structs in the live buffer
//       3. Sibling `.odin` package procs, structs (with fields!), and enums
//       4. Dot-Member Completion (`hot.`, `api.`, `math.`, `linalg.`, vector `.x/.y/.z/.w`,
//          and AST-indexed struct fields!)
//       5. Fuzzy prefix + camelCase/snake_case subsequence ranking.

import "base:runtime"
import "core:fmt"
import "core:mem"
import "core:odin/ast"
import "core:os"
import "core:path/filepath"
import "core:slice"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"
import "haati:engine"
import crash_journal "haati:engine/crash_journal"

AUTOCOMPLETE_DEBOUNCE_MS :: 120
AUTOCOMPLETE_MAX_RESULTS :: 12

Completion_Kind :: enum u8 {
	Pin_Ref   = 0, // `◆ ^Ref` mutable pointer pin
	Pin_Copy  = 1, // `● Copy` value pin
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
}

@(private = "file")
_AC_Worker_State :: struct {
	started:        bool,
	stop_requested: bool,
	worker_thread:  ^thread.Thread,
	mu:             sync.Mutex,
	cv:             sync.Cond,

	// Latest indexing request from UI thread
	req_revision:   u64,
	req_code:       string,
	req_is_scoped:  bool,
	req_pkg_dir:    string,
	req_edit_tick:  time.Tick,

	// Cached package-level symbols (re-indexed only when `pkg_dir` or `extra_dirs_key` changes)
	req_extra_dirs:    string, // `;`-joined repo-relative package dirs (`alias=dir;alias2=dir2`)
	cached_pkg_dir:    string,
	cached_extra_dirs: string,
	pkg_symbols:       [dynamic]Indexed_Symbol,

	// Published buffer-local symbols + local variable type map (`var_name -> type_name`)
	pub_revision:   u64,
	buf_symbols:    [dynamic]Indexed_Symbol,
	local_types:    map[string]string,

	// Active Blueprint `using self` variables, custom procedures & `using` spaces
	bp_vars:        [dynamic]Scoped_Pin_Badge,
	bp_procs:       [dynamic]string,
	bp_spaces:      [dynamic]string,

	// Background-refreshed dynamic import package catalog (10s TTL, zero UI-thread disk walks)
	cached_import_pkgs:    [dynamic][2]string,
	cached_import_pkgs_at: time.Tick,
	cached_import_pkgs_ok: bool,
}

@(private)
_ac: _AC_Worker_State

@(private = "file")
_free_indexed_symbol :: proc(s: Indexed_Symbol) {
	prev_alloc := context.allocator
	context.allocator = runtime.default_allocator()
	defer context.allocator = prev_alloc
	if s.name        != "" do delete(s.name)
	if s.insert_text != "" do delete(s.insert_text)
	if s.detail      != "" do delete(s.detail)
	if s.receiver    != "" do delete(s.receiver)
}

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
	prev_arena_alloc := context.allocator
	context.allocator = runtime.default_allocator()
	mem.dynamic_arena_init(&arena)
	context.allocator = prev_arena_alloc
	defer {
		pa := context.allocator
		context.allocator = runtime.default_allocator()
		mem.dynamic_arena_destroy(&arena)
		context.allocator = pa
	}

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

// Indexes top-level procs, types, and struct/enum fields across all non-test `.odin`
// files in `pkg_dir` using isolated heap-backed Dynamic_Arenas so indexing large engine
// packages (90+ files) never overflows or corrupts the 4 MB `context.temp_allocator` ring buffer.
index_package_dir_symbols :: proc(pkg_dir: string, allocator := context.temp_allocator) -> []Indexed_Symbol {
	out := make([dynamic]Indexed_Symbol, 0, 64, allocator)
	if pkg_dir == "" do return out[:]

	dir_arena: mem.Dynamic_Arena
	file_arena: mem.Dynamic_Arena
	prev_arena_alloc := context.allocator
	context.allocator = runtime.default_allocator()
	mem.dynamic_arena_init(&dir_arena)
	mem.dynamic_arena_init(&file_arena)
	context.allocator = prev_arena_alloc
	defer {
		pa := context.allocator
		context.allocator = runtime.default_allocator()
		mem.dynamic_arena_destroy(&file_arena)
		mem.dynamic_arena_destroy(&dir_arena)
		context.allocator = pa
	}

	dir_alloc  := mem.dynamic_arena_allocator(&dir_arena)
	file_alloc := mem.dynamic_arena_allocator(&file_arena)

	abs_dir := pkg_dir
	if !filepath.is_abs(pkg_dir) {
		repo_root := engine.engine_root(dir_alloc)
		if repo_root == "" {
			repo_root = engine.resolve_repo_root(dir_alloc)
		}
		abs_dir, _ = filepath.join({repo_root, pkg_dir}, dir_alloc)
	}
	if !os.is_dir(abs_dir) do return out[:]
	entries, err := os.read_all_directory_by_path(abs_dir, dir_alloc)
	if err != nil do return out[:]

	seen := make(map[string]bool, 256, dir_alloc)
	for fi in entries {
		if !strings.has_suffix(fi.name, ".odin") || strings.has_suffix(fi.name, "_test.odin") do continue
		mem.dynamic_arena_reset(&file_arena)
		raw, rerr := os.read_entire_file(fi.fullpath, file_alloc)
		if rerr != nil do continue
		file_syms, _ := parse_buffer_symbols_in_ram(string(raw), false, file_alloc, false)
		for s in file_syms {
			// Only keep top-level procs, types, and struct/enum fields from sibling files (not private locals)
			if s.kind == .Local_Var do continue
			key := s.receiver != "" ? fmt.aprintf("%s.%s", s.receiver, s.name, allocator = file_alloc) : s.name
			if key in seen do continue
			seen[strings.clone(key, dir_alloc)] = true
			append(&out, _clone_indexed_symbol(s, allocator))
		}
	}
	return out[:]
}

@(private = "file")
_ac_worker_proc :: proc(_t: ^thread.Thread) {
	context = runtime.default_context()
	context.assertion_failure_proc = crash_journal.assertion_failure
	last_rev: u64 = 0

	for {
		sync.mutex_lock(&_ac.mu)
		for !_ac.stop_requested && _ac.req_revision <= last_rev {
			sync.cond_wait(&_ac.cv, &_ac.mu)
		}
		if _ac.stop_requested {
			sync.mutex_unlock(&_ac.mu)
			break
		}

		cur_rev := _ac.req_revision
		elapsed := time.duration_milliseconds(time.tick_since(_ac.req_edit_tick))
		if elapsed < AUTOCOMPLETE_DEBOUNCE_MS {
			wait_d := time.Duration(AUTOCOMPLETE_DEBOUNCE_MS - elapsed + 5) * time.Millisecond
			_ = sync.cond_wait_with_timeout(&_ac.cv, &_ac.mu, wait_d)
			sync.mutex_unlock(&_ac.mu)
			continue
		}

		pass_arena: mem.Dynamic_Arena
		mem.dynamic_arena_init(&pass_arena)
		pass_alloc := mem.dynamic_arena_allocator(&pass_arena)

		code_copy  := strings.clone(_ac.req_code, pass_alloc)
		is_scoped  := _ac.req_is_scoped
		pkg_dir    := strings.clone(_ac.req_pkg_dir, pass_alloc)
		extra_dirs := strings.clone(_ac.req_extra_dirs, pass_alloc)
		need_pkg   := (pkg_dir != "" && pkg_dir != _ac.cached_pkg_dir) || (extra_dirs != _ac.cached_extra_dirs)
		need_imp_pkgs := !_ac.cached_import_pkgs_ok || time.duration_seconds(time.tick_since(_ac.cached_import_pkgs_at)) >= 10.0
		sync.mutex_unlock(&_ac.mu)

		buf_syms, ltypes := parse_buffer_symbols_in_ram(code_copy, is_scoped, pass_alloc)
		dyn_imp_pkgs: [][2]string = nil
		if need_imp_pkgs {
			dyn_imp_pkgs = _collect_dynamic_import_packages(pass_alloc)
		}
		var_pkg_syms := make([dynamic]Indexed_Symbol, 0, 64, pass_alloc)
		if need_pkg {
			if pkg_dir != "" {
				for s in index_package_dir_symbols(pkg_dir, pass_alloc) {
					append(&var_pkg_syms, s)
				}
			}
			if extra_dirs != "" {
				for entry in strings.split(extra_dirs, ";", pass_alloc) {
					eq := strings.index_byte(entry, '=')
					if eq <= 0 do continue
					alias := strings.trim_space(entry[:eq])
					edir  := strings.trim_space(entry[eq + 1:])
					for s in index_package_dir_symbols(edir, pass_alloc) {
						if s.receiver == "" {
							cs := _clone_indexed_symbol(s, pass_alloc)
							cs.receiver = strings.clone(alias, pass_alloc)
							append(&var_pkg_syms, cs)
						} else {
							append(&var_pkg_syms, s)
						}
					}
				}
			}
		}
		last_rev = cur_rev

		sync.mutex_lock(&_ac.mu)
		if need_imp_pkgs {
			prev_a := context.allocator
			context.allocator = runtime.default_allocator()
			for entry in _ac.cached_import_pkgs {
				delete(entry[0])
				delete(entry[1])
			}
			clear(&_ac.cached_import_pkgs)
			for entry in dyn_imp_pkgs {
				append(&_ac.cached_import_pkgs, [2]string{strings.clone(entry[0]), strings.clone(entry[1])})
			}
			_ac.cached_import_pkgs_at = time.tick_now()
			_ac.cached_import_pkgs_ok = true
			context.allocator = prev_a
		}
		if _ac.req_revision == cur_rev {
			prev_alloc := context.allocator
			context.allocator = runtime.default_allocator()
			for s in _ac.buf_symbols do _free_indexed_symbol(s)
			clear(&_ac.buf_symbols)
			for s in buf_syms {
				append(&_ac.buf_symbols, _clone_indexed_symbol(s))
			}

			for k, v in _ac.local_types {
				delete(k)
				delete(v)
			}
			clear(&_ac.local_types)
			for k, v in ltypes {
				_ac.local_types[strings.clone(k)] = strings.clone(v)
			}

			if need_pkg {
				for s in _ac.pkg_symbols do _free_indexed_symbol(s)
				clear(&_ac.pkg_symbols)
				for s in var_pkg_syms {
					append(&_ac.pkg_symbols, _clone_indexed_symbol(s))
				}
				if _ac.cached_pkg_dir != "" do delete(_ac.cached_pkg_dir)
				if _ac.cached_extra_dirs != "" do delete(_ac.cached_extra_dirs)
				_ac.cached_pkg_dir    = strings.clone(pkg_dir)
				_ac.cached_extra_dirs = strings.clone(extra_dirs)
			}
			_ac.pub_revision = cur_rev
			context.allocator = prev_alloc
		}
		sync.mutex_unlock(&_ac.mu)
		mem.dynamic_arena_destroy(&pass_arena)
		free_all(context.temp_allocator)
	}
}

ensure_autocomplete_started :: proc() {
	sync.mutex_lock(&_ac.mu)
	defer sync.mutex_unlock(&_ac.mu)
	if _ac.started do return
	prev_alloc := context.allocator
	context.allocator = runtime.default_allocator()
	defer context.allocator = prev_alloc
	_ac.started        = true
	_ac.stop_requested = false
	_ac.local_types    = make(map[string]string, 32)
	t := thread.create(_ac_worker_proc)
	if t != nil {
		thread.start(t)
		_ac.worker_thread = t
	}
}

shutdown_autocomplete :: proc() {
	sync.mutex_lock(&_ac.mu)
	if !_ac.started {
		sync.mutex_unlock(&_ac.mu)
		return
	}
	_ac.stop_requested = true
	th := _ac.worker_thread
	sync.cond_broadcast(&_ac.cv)
	sync.mutex_unlock(&_ac.mu)

	if th != nil {
		thread.join(th)
		thread.destroy(th)
	}

	sync.mutex_lock(&_ac.mu)
	prev_alloc := context.allocator
	context.allocator = runtime.default_allocator()
	defer context.allocator = prev_alloc
	for s in _ac.buf_symbols do _free_indexed_symbol(s)
	delete(_ac.buf_symbols)
	for s in _ac.pkg_symbols do _free_indexed_symbol(s)
	delete(_ac.pkg_symbols)
	for k, v in _ac.local_types {
		delete(k)
		delete(v)
	}
	delete(_ac.local_types)
	if _ac.req_code          != "" do delete(_ac.req_code)
	if _ac.req_pkg_dir       != "" do delete(_ac.req_pkg_dir)
	if _ac.req_extra_dirs    != "" do delete(_ac.req_extra_dirs)
	if _ac.cached_pkg_dir    != "" do delete(_ac.cached_pkg_dir)
	if _ac.cached_extra_dirs != "" do delete(_ac.cached_extra_dirs)
	for v in _ac.bp_vars {
		delete(v.name)
		delete(v.odin_type)
	}
	delete(_ac.bp_vars)
	for p in _ac.bp_procs do delete(p)
	delete(_ac.bp_procs)
	for s in _ac.bp_spaces do delete(s)
	delete(_ac.bp_spaces)
	for entry in _ac.cached_import_pkgs {
		delete(entry[0])
		delete(entry[1])
	}
	delete(_ac.cached_import_pkgs)
	_ac.started           = false
	_ac.stop_requested    = false
	_ac.worker_thread     = nil
	_ac.req_revision      = 0
	_ac.req_code          = ""
	_ac.req_is_scoped     = false
	_ac.req_pkg_dir       = ""
	_ac.req_edit_tick     = {}
	_ac.req_extra_dirs    = ""
	_ac.cached_pkg_dir    = ""
	_ac.cached_extra_dirs = ""
	_ac.pkg_symbols       = nil
	_ac.pub_revision      = 0
	_ac.buf_symbols       = nil
	_ac.local_types       = nil
	_ac.bp_vars           = nil
	_ac.bp_procs          = nil
	_ac.bp_spaces         = nil
	_ac.cached_import_pkgs    = nil
	_ac.cached_import_pkgs_at = {}
	_ac.cached_import_pkgs_ok = false
	sync.mutex_unlock(&_ac.mu)
}

// Catalog entry for the interactive `[ + Using / Spaces ▾ ]` selector in Blueprint Studio & Code Studio!
Using_Space_Spec :: struct {
	id:          string,
	label:       string,
	import_line: string,
	pkg_alias:   string,
	repo_dir:    string, // Empty for `core:*` or `"self"`
	hot_safe:    bool,   // `true` = safe inside 240 ms `hot_cartridge.dll` Blueprints; `false` = full-file packages
	description: string,
}

// Dynamic Using & Package catalog built live from `engine.proc_catalog_list_packages()` (zero hardcoded stdlib/engine proc tables).
get_using_space_catalog :: proc(allocator := context.temp_allocator) -> []Using_Space_Spec {
	out := make([dynamic]Using_Space_Spec, 0, 32, allocator)
	append(&out, Using_Space_Spec{
		id          = strings.clone("self", allocator),
		label       = strings.clone("using self (Blueprint)", allocator),
		import_line = "",
		pkg_alias   = strings.clone("bp", allocator),
		repo_dir    = "",
		hot_safe    = true,
		description = strings.clone("Injects Blueprint State fields directly into unqualified scope", allocator),
	})

	pkgs := engine.proc_catalog_list_packages(context.temp_allocator)
	for pk in pkgs {
		if pk.import_path == "" do continue
		if pk.import_path == "haati:engine/hot_api" {
			append(&out, Using_Space_Spec{
				id          = strings.clone("hot", allocator),
				label       = strings.clone("hot (Hot API)", allocator),
				import_line = strings.clone("import hot \"haati:engine/hot_api\"", allocator),
				pkg_alias   = strings.clone("hot", allocator),
				repo_dir    = strings.clone("haati/engine/hot_api", allocator),
				hot_safe    = true,
				description = strings.clone("Package haati:engine/hot_api", allocator),
			})
			continue
		}
		is_core := strings.has_prefix(pk.import_path, "core:")
		is_base := strings.has_prefix(pk.import_path, "base:")
		is_std  := pk.source == .Stdlib
		id_str  := pk.import_path
		if is_core && (pk.alias == "math" || pk.alias == "linalg" || pk.alias == "ease" || pk.alias == "rand") {
			id_str = pk.alias
		} else if pk.import_path == "haati:engine" {
			id_str = "engine"
		} else if strings.has_prefix(pk.import_path, "haati:engine/") || strings.has_prefix(pk.import_path, "haati:packages/") {
			id_str = pk.alias
		}
		append(&out, Using_Space_Spec{
			id          = strings.clone(id_str, allocator),
			label       = is_std ? strings.clone(pk.import_path, allocator) : strings.clone(pk.alias != "" ? pk.alias : pk.import_path, allocator),
			import_line = fmt.aprintf("@(require) import %q", pk.import_path, allocator = allocator),
			pkg_alias   = strings.clone(pk.alias, allocator),
			repo_dir    = strings.clone(pk.dir_path, allocator),
			hot_safe    = is_core || is_base,
			description = fmt.aprintf("Package %s", pk.import_path, allocator = allocator),
		})
		if is_core && (pk.alias == "math" || pk.alias == "linalg") {
			append(&out, Using_Space_Spec{
				id          = fmt.aprintf("using_%s", pk.alias, allocator = allocator),
				label       = fmt.aprintf("using %s", pk.alias, allocator = allocator),
				import_line = fmt.aprintf("@(require) import %q", pk.import_path, allocator = allocator),
				pkg_alias   = strings.clone(pk.alias, allocator),
				repo_dir    = strings.clone(pk.dir_path, allocator),
				hot_safe    = true,
				description = fmt.aprintf("Brings `%s` exports directly into unqualified scope", pk.import_path, allocator = allocator),
			})
		}
	}
	return out[:]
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

@(private = "file")
_resolve_import_spec_to_dir :: proc(imp_spec: string, allocator := context.temp_allocator) -> (dir: string, default_alias: string) {
	spec := strings.trim_space(imp_spec)
	if spec == "" do return "", ""

	colon := strings.index_byte(spec, ':')
	if colon < 0 do return "", ""
	col_name := spec[:colon]
	sub_raw, _ := strings.replace_all(spec[colon + 1:], "\\", "/", context.temp_allocator)
	sub := strings.trim_prefix(strings.trim_space(sub_raw), "/")

	has_proj := engine.has_active_project()
	proj_root := has_proj ? engine.active_project_root() : ""
	proj_slug := (has_proj && proj_root != "") ? engine.active_project_slug(context.temp_allocator) : ""

	_map_packages_sub :: proc(p_sub, p_root, p_slug: string, alloc: mem.Allocator) -> string {
		rest := strings.trim_prefix(p_sub, "packages/")
		if p_slug != "" && p_root != "" {
			if rest == p_slug {
				return strings.clone(p_root, alloc)
			}
			pref := fmt.tprintf("%s/", p_slug)
			if strings.has_prefix(rest, pref) {
				joined, _ := filepath.join({p_root, rest[len(pref):]}, alloc)
				return joined
			}
		}
		return fmt.aprintf("haati/packages/%s", rest, allocator = alloc)
	}

	switch col_name {
	case "core", "base", "vendor":
		odin_root, has_odin := engine.resolve_odin_root(context.temp_allocator)
		if has_odin && odin_root != "" {
			if sub != "" && sub != "." {
				if joined, jerr := filepath.join({odin_root, col_name, sub}, context.temp_allocator); jerr == nil && os.is_dir(joined) {
					dir = strings.clone(joined, allocator)
				}
			} else {
				if joined, jerr := filepath.join({odin_root, col_name}, context.temp_allocator); jerr == nil && os.is_dir(joined) {
					dir = strings.clone(joined, allocator)
				}
			}
		}
	case "haati":
		if sub == "" || sub == "." {
			dir = strings.clone("haati", allocator)
		} else if strings.has_prefix(sub, "packages/") {
			dir = _map_packages_sub(sub, proj_root, proj_slug, allocator)
		} else {
			dir = fmt.aprintf("haati/%s", sub, allocator = allocator)
		}
	case "moonhug":
		if sub == "" || sub == "." {
			dir = strings.clone("haati", allocator)
		} else if strings.has_prefix(sub, "packages/") {
			dir = _map_packages_sub(sub, proj_root, proj_slug, allocator)
		} else if strings.has_prefix(sub, "app") {
			dir = fmt.aprintf("haati/packages/%s", sub, allocator = allocator)
		} else {
			dir = fmt.aprintf("haati/%s", sub, allocator = allocator)
		}
	case "project":
		if proj_root != "" && proj_slug != "" {
			if sub == "" || sub == "." {
				dir = strings.clone(proj_root, allocator)
			} else {
				dir, _ = filepath.join({proj_root, sub}, allocator)
			}
		}
	case:
		if proj_root != "" && proj_slug != "" && col_name == proj_slug {
			if sub == "" || sub == "." {
				dir = strings.clone(proj_root, allocator)
			} else {
				dir, _ = filepath.join({proj_root, sub}, allocator)
			}
		}
	}

	if dir == "" {
		return "", ""
	}
	if sub != "" && sub != "." {
		trimmed := strings.trim_suffix(sub, "/")
		if sl := strings.last_index_byte(trimmed, '/'); sl >= 0 {
			default_alias = strings.clone(trimmed[sl + 1:], allocator)
		} else {
			default_alias = strings.clone(trimmed, allocator)
		}
	} else {
		norm_dir, _ := strings.replace_all(dir, "\\", "/", context.temp_allocator)
		norm_dir = strings.trim_suffix(norm_dir, "/")
		if sl := strings.last_index_byte(norm_dir, '/'); sl >= 0 {
			default_alias = strings.clone(norm_dir[sl + 1:], allocator)
		} else {
			default_alias = strings.clone(norm_dir, allocator)
		}
	}
	return dir, default_alias
}

@(private = "file")
_extract_imported_package_dirs :: proc(code: string, allocator := context.temp_allocator) -> string {
	pairs := make([dynamic]string, 0, 8, allocator)
	seen := make(map[string]bool, 16, context.temp_allocator)

	_push_pair :: proc(pairs: ^[dynamic]string, seen: ^map[string]bool, alias, dir: string, alloc: mem.Allocator) {
		if alias == "" || alias == "_" || dir == "" do return
		entry := fmt.aprintf("%s=%s", alias, dir, allocator = alloc)
		if !(entry in seen^) {
			seen^[entry] = true
			append(pairs, entry)
		}
	}

	for raw_ln in strings.split_lines(code, context.temp_allocator) {
		tl := strings.trim_space(strings.trim_suffix(raw_ln, "\r"))
		if tl == "" || strings.has_prefix(tl, "//") || strings.has_prefix(tl, "package ") do continue

		// Strip leading `@(...)` attributes (e.g. `@(require) import ...`)
		work := tl
		for strings.has_prefix(work, "@(") {
			rp := strings.index_byte(work, ')')
			if rp < 0 do break
			work = strings.trim_left_space(work[rp + 1:])
		}
		if strings.has_prefix(work, "import ") {
			work = strings.trim_left_space(work[len("import "):])
		} else if strings.has_prefix(work, "import\t") {
			work = strings.trim_left_space(work[len("import\t"):])
		} else {
			continue
		}

		q1 := strings.index_byte(work, '"')
		if q1 < 0 do continue
		q2_rel := strings.index_byte(work[q1 + 1:], '"')
		if q2_rel <= 0 do continue

		explicit_alias := strings.trim_space(work[:q1])
		imp_spec := work[q1 + 1 : q1 + 1 + q2_rel]
		dir, def_alias := _resolve_import_spec_to_dir(imp_spec, context.temp_allocator)
		if dir != "" {
			alias := explicit_alias != "" ? explicit_alias : def_alias
			_push_pair(&pairs, &seen, alias, dir, allocator)
		}
	}
	return strings.join(pairs[:], ";", allocator)
}

// Non-blocking submission (`< 0.01 ms`) from UI thread on edit/open.
submit_async_autocomplete_index :: proc(code: string, is_scoped_body: bool, pkg_dir: string) {
	ensure_autocomplete_started()
	extra := !is_scoped_body ? _extract_imported_package_dirs(code, context.temp_allocator) : ""

	sync.mutex_lock(&_ac.mu)
	defer sync.mutex_unlock(&_ac.mu)

	prev_alloc := context.allocator
	context.allocator = runtime.default_allocator()
	defer context.allocator = prev_alloc
	if _ac.req_code       != "" do delete(_ac.req_code)
	if _ac.req_pkg_dir    != "" do delete(_ac.req_pkg_dir)
	if _ac.req_extra_dirs != "" do delete(_ac.req_extra_dirs)
	_ac.req_code       = strings.clone(code)
	_ac.req_is_scoped  = is_scoped_body
	_ac.req_pkg_dir    = pkg_dir != "" ? strings.clone(pkg_dir) : ""
	_ac.req_extra_dirs = extra != "" ? strings.clone(extra) : ""
	_ac.req_revision  += 1
	_ac.req_edit_tick  = time.tick_now()
	sync.cond_signal(&_ac.cv)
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
	{"", "bit_set",       "bit_set[",      "keyword",                      .Keyword},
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

@(private = "file")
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

// Extracts `import [alias] "<spec>"` mappings from an Odin source buffer.
@(private)
_extract_buffer_import_alias_map :: proc(src: string, allocator := context.temp_allocator) -> map[string]string {
	out := make(map[string]string, 16, allocator)
	for raw_ln in strings.split_lines(src, context.temp_allocator) {
		tl := strings.trim_space(strings.trim_suffix(raw_ln, "\r"))
		if tl == "" || strings.has_prefix(tl, "//") do continue
		work := tl
		for strings.has_prefix(work, "@(") {
			rp := strings.index_byte(work, ')')
			if rp < 0 do break
			work = strings.trim_left_space(work[rp + 1:])
		}
		if strings.has_prefix(work, "import ") {
			work = strings.trim_left_space(work[len("import "):])
		} else if strings.has_prefix(work, "import\t") {
			work = strings.trim_left_space(work[len("import\t"):])
		} else {
			continue
		}
		q1 := strings.index_byte(work, '"')
		if q1 < 0 do continue
		q2_rel := strings.index_byte(work[q1 + 1:], '"')
		if q2_rel <= 0 do continue
		explicit_alias := strings.trim_space(work[:q1])
		imp_spec := work[q1 + 1 : q1 + 1 + q2_rel]
		alias := explicit_alias
		if alias == "" {
			leaf := imp_spec
			if sl := strings.last_index_byte(leaf, '/'); sl >= 0 do leaf = leaf[sl + 1:]
			else if col := strings.index_byte(leaf, ':'); col >= 0 do leaf = leaf[col + 1:]
			alias = leaf
		}
		if alias != "" && alias != "_" {
			out[strings.clone(alias, allocator)] = strings.clone(imp_spec, allocator)
		}
	}
	return out
}

@(private = "file")
_is_import_query_char :: #force_inline proc(c: byte) -> bool {
	return (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') ||
	       c == '_' || c == ':' || c == '/' || c == '.' || c == '-'
}

@(private = "file")
_line_import_context :: proc(src: string, cursor_pos: int) -> (is_import_line: bool, pkg_query: string, replace_start: int, inside_quotes: bool, has_close_quote: bool, has_alias: bool) {
	pos := clamp(cursor_pos, 0, len(src))
	ls := pos
	for ls > 0 && src[ls - 1] != '\n' {
		ls -= 1
	}
	le := pos
	for le < len(src) && src[le] != '\n' && src[le] != '\r' {
		le += 1
	}
	line_prefix := src[ls:pos]
	line_rest := src[pos:le]

	work := strings.trim_left_space(line_prefix)
	for strings.has_prefix(work, "@(") {
		rp := strings.index_byte(work, ')')
		if rp < 0 do break
		work = strings.trim_left_space(work[rp + 1:])
	}
	if strings.has_prefix(work, "import ") || strings.has_prefix(work, "import\t") || work == "import" {
		if work == "import" {
			return false, "", pos, false, false, false
		}
		after_imp := strings.trim_left_space(work[len("import"):])
		after_imp_abs := ls + len(line_prefix) - len(after_imp)

		if q1 := strings.index_byte(line_prefix, '"'); q1 >= 0 {
			if strings.index_byte(line_prefix[q1 + 1:], '"') >= 0 {
				return false, "", pos, false, false, false
			}
			q_abs := ls + q1
			has_al := q_abs > after_imp_abs && strings.trim_space(src[after_imp_abs:q_abs]) != ""
			has_close := strings.index_byte(line_rest, '"') >= 0
			return true, line_prefix[q1 + 1:], q_abs, true, has_close, has_al
		}

		// User typed `import ` or `import foo` without quotes yet
		sp := pos
		for sp > after_imp_abs && _is_import_query_char(src[sp - 1]) {
			sp -= 1
		}
		has_al := sp > after_imp_abs && strings.trim_space(src[after_imp_abs:sp]) != ""
		return true, src[sp:pos], sp, false, false, has_al
	}
	return false, "", pos, false, false, false
}

@(private = "file")
_dir_has_odin_files :: proc(abs_dir: string) -> bool {
	if abs_dir == "" || !os.is_dir(abs_dir) do return false
	dh, derr := os.open(abs_dir)
	if derr != nil do return false
	defer os.close(dh)
	entries, rerr := os.read_dir(dh, -1, context.temp_allocator)
	if rerr != nil do return false
	for fi in entries {
		if fi.type == .Regular && strings.has_suffix(fi.name, ".odin") && !strings.has_suffix(fi.name, "_test.odin") {
			return true
		}
	}
	return false
}

@(private = "file")
_collect_dynamic_import_packages :: proc(allocator := context.temp_allocator) -> [][2]string {
	out := make([dynamic][2]string, 0, 24, allocator)
	eng_root := engine.engine_root(context.temp_allocator)
	if eng_root == "" {
		eng_root = engine.resolve_repo_root(context.temp_allocator)
	}

	_scan_subdirs :: proc(base_abs, imp_prefix, desc: string, skip_names: []string, out: ^[dynamic][2]string, alloc: mem.Allocator) {
		if base_abs == "" || !os.is_dir(base_abs) do return
		dh, derr := os.open(base_abs)
		if derr != nil do return
		defer os.close(dh)
		entries, rerr := os.read_dir(dh, -1, context.temp_allocator)
		if rerr != nil do return
		for fi in entries {
			if fi.type != .Directory do continue
			if strings.has_prefix(fi.name, ".") do continue
			skip := false
			for s in skip_names do if fi.name == s { skip = true; break }
			if skip do continue
			sub_abs, _ := filepath.join({base_abs, fi.name}, context.temp_allocator)
			if _dir_has_odin_files(sub_abs) {
				append(out, [2]string{
					fmt.aprintf("%s%s", imp_prefix, fi.name, allocator = alloc),
					strings.clone(desc, alloc),
				})
			}
		}
	}

	_scan_collection_tree :: proc(base_abs, prefix, desc: string, depth, max_depth: int, out: ^[dynamic][2]string, alloc: mem.Allocator) {
		if depth > max_depth || base_abs == "" || !os.is_dir(base_abs) do return
		dh, derr := os.open(base_abs)
		if derr != nil do return
		defer os.close(dh)
		entries, rerr := os.read_dir(dh, -1, context.temp_allocator)
		if rerr != nil do return
		for fi in entries {
			if fi.type != .Directory do continue
			if strings.has_prefix(fi.name, ".") || strings.has_prefix(fi.name, "_") do continue
			sub_abs, _ := filepath.join({base_abs, fi.name}, context.temp_allocator)
			sub_pkg := fmt.tprintf("%s%s", prefix, fi.name)
			if _dir_has_odin_files(sub_abs) {
				append(out, [2]string{
					strings.clone(sub_pkg, alloc),
					strings.clone(desc, alloc),
				})
			}
			if depth < max_depth {
				_scan_collection_tree(sub_abs, fmt.tprintf("%s/", sub_pkg), desc, depth + 1, max_depth, out, alloc)
			}
		}
	}

	// Prefer the already-indexed live Proc_Catalog package table when available
	cat_pkgs := engine.proc_catalog_list_packages(context.temp_allocator)
	if len(cat_pkgs) > 1 {
		for pk in cat_pkgs {
			if pk.import_path == "" do continue
			desc := "Package"
			switch pk.source {
			case .Hot_API: desc = "Haati Hot API"
			case .Stdlib:  desc = strings.has_prefix(pk.import_path, "base:") ? "Odin base runtime" : (strings.has_prefix(pk.import_path, "vendor:") ? "Odin vendor binding" : "Odin core stdlib")
			case .Engine:  desc = "Haati engine package"
			case .Plugin:  desc = "Haati plugin package"
			case .Project: desc = "Active project package"
			}
			append(&out, [2]string{strings.clone(pk.import_path, allocator), strings.clone(desc, allocator)})
		}
		return out[:]
	}

	if eng_root != "" {
		h_dir, _ := filepath.join({eng_root, "haati"}, context.temp_allocator)
		_scan_subdirs(h_dir, "haati:", "Haati engine package", []string{"packages", "external", "builds"}, &out, allocator)

		e_dir, _ := filepath.join({h_dir, "engine"}, context.temp_allocator)
		_scan_subdirs(e_dir, "haati:engine/", "Haati engine subpackage", nil, &out, allocator)

		p_dir, _ := filepath.join({h_dir, "packages"}, context.temp_allocator)
		_scan_subdirs(p_dir, "haati:packages/", "Haati package", nil, &out, allocator)
	}

	if odin_root, has_odin := engine.resolve_odin_root(context.temp_allocator); has_odin && odin_root != "" {
		for col in ([3]string{"core", "base", "vendor"}) {
			col_dir, _ := filepath.join({odin_root, col}, context.temp_allocator)
			col_desc := col == "core" ? "Odin core stdlib" : (col == "base" ? "Odin base runtime" : "Odin vendor binding")
			_scan_collection_tree(col_dir, fmt.tprintf("%s:", col), col_desc, 0, 4, &out, allocator)
		}
	}

	if engine.has_active_project() {
		proj_root := engine.active_project_root()
		slug := engine.active_project_slug(context.temp_allocator)
		if proj_root != "" && slug != "" && os.is_dir(proj_root) {
			if _dir_has_odin_files(proj_root) {
				append(&out, [2]string{strings.clone("project:.", allocator), strings.clone("Active project root package", allocator)})
			}
			proj_skip := []string{"builds", "cache"}
			if dh1, d1err := os.open(proj_root); d1err == nil {
				if e1, r1err := os.read_dir(dh1, -1, context.temp_allocator); r1err == nil {
					for fi1 in e1 {
						if fi1.type != .Directory || strings.has_prefix(fi1.name, ".") do continue
						skip1 := false
						for s in proj_skip do if fi1.name == s { skip1 = true; break }
						if skip1 do continue
						abs1, _ := filepath.join({proj_root, fi1.name}, context.temp_allocator)
						if _dir_has_odin_files(abs1) {
							append(&out, [2]string{fmt.aprintf("project:%s", fi1.name, allocator = allocator), strings.clone("Active project package", allocator)})
						}
						if dh2, d2err := os.open(abs1); d2err == nil {
							if e2, r2err := os.read_dir(dh2, -1, context.temp_allocator); r2err == nil {
								for fi2 in e2 {
									if fi2.type != .Directory || strings.has_prefix(fi2.name, ".") do continue
									skip2 := false
									for s in proj_skip do if fi2.name == s { skip2 = true; break }
									if skip2 do continue
									abs2, _ := filepath.join({abs1, fi2.name}, context.temp_allocator)
									if _dir_has_odin_files(abs2) {
										append(&out, [2]string{fmt.aprintf("project:%s/%s", fi1.name, fi2.name, allocator = allocator), strings.clone("Active project subpackage", allocator)})
									}
								}
							}
							os.close(dh2)
						}
					}
				}
				os.close(dh1)
			}
		}
	}
	return out[:]
}

// Returns the cached dynamic import package list populated on the background worker thread
// (0 filesystem I/O on the UI thread once warmed up; falls back once with 10s TTL if worker not started).
@(private = "file")
_get_cached_dynamic_import_packages :: proc(allocator := context.temp_allocator) -> [][2]string {
	sync.mutex_lock(&_ac.mu)
	if _ac.cached_import_pkgs_ok {
		out := make([][2]string, len(_ac.cached_import_pkgs), allocator)
		for entry, i in _ac.cached_import_pkgs {
			out[i] = {strings.clone(entry[0], allocator), strings.clone(entry[1], allocator)}
		}
		sync.mutex_unlock(&_ac.mu)
		return out
	}
	worker_running := _ac.started
	sync.mutex_unlock(&_ac.mu)

	if worker_running {
		cat_pkgs := engine.proc_catalog_list_packages(context.temp_allocator)
		if len(cat_pkgs) == 0 do return nil
		out := make([dynamic][2]string, 0, len(cat_pkgs), allocator)
		for pk in cat_pkgs {
			if pk.import_path == "" do continue
			desc := "Package"
			switch pk.source {
			case .Hot_API: desc = "Haati Hot API"
			case .Stdlib:  desc = strings.has_prefix(pk.import_path, "base:") ? "Odin base runtime" : (strings.has_prefix(pk.import_path, "vendor:") ? "Odin vendor binding" : "Odin core stdlib")
			case .Engine:  desc = "Haati engine package"
			case .Plugin:  desc = "Haati plugin package"
			case .Project: desc = "Active project package"
			}
			append(&out, [2]string{strings.clone(pk.import_path, allocator), strings.clone(desc, allocator)})
		}
		return out[:]
	}
	fresh := _collect_dynamic_import_packages(context.temp_allocator)
	sync.mutex_lock(&_ac.mu)
	prev_a := context.allocator
	context.allocator = runtime.default_allocator()
	for entry in _ac.cached_import_pkgs {
		delete(entry[0])
		delete(entry[1])
	}
	clear(&_ac.cached_import_pkgs)
	for entry in fresh {
		append(&_ac.cached_import_pkgs, [2]string{strings.clone(entry[0]), strings.clone(entry[1])})
	}
	_ac.cached_import_pkgs_at = time.tick_now()
	_ac.cached_import_pkgs_ok = true
	context.allocator = prev_a
	sync.mutex_unlock(&_ac.mu)

	out := make([][2]string, len(fresh), allocator)
	for entry, i in fresh {
		out[i] = {strings.clone(entry[0], allocator), strings.clone(entry[1], allocator)}
	}
	return out
}

// Thread-safe snapshot of worker `pub_revision` for UI-thread autocomplete result caching.
autocomplete_pub_revision :: proc() -> u64 {
	if !_ac.started do return 0
	sync.mutex_lock(&_ac.mu)
	defer sync.mutex_unlock(&_ac.mu)
	return _ac.pub_revision
}

// Thread-safe snapshot of worker `local_types` for UI-thread EOL inlay hints & quick-fixes.
autocomplete_snapshot_local_types :: proc(allocator := context.temp_allocator) -> map[string]string {
	out := make(map[string]string, 16, allocator)
	if !_ac.started do return out
	sync.mutex_lock(&_ac.mu)
	defer sync.mutex_unlock(&_ac.mu)
	for k, v in _ac.local_types {
		out[strings.clone(k, allocator)] = strings.clone(v, allocator)
	}
	return out
}

invalidate_dynamic_package_cache :: proc() {
	sync.mutex_lock(&_ac.mu)
	_ac.cached_import_pkgs_ok = false
	sync.mutex_unlock(&_ac.mu)
}

// Public read of the async-indexed import package catalog (dynamic `core:*`, `base:*`, `vendor:*`, `haati:*`, `project:*`).
autocomplete_cached_import_packages :: proc(allocator := context.temp_allocator) -> [][2]string {
	return _get_cached_dynamic_import_packages(allocator)
}

// Resolves a missing package alias or catalog procedure name to its canonical import specification.
lookup_import_for_symbol :: proc(sym_or_alias: string, allocator := context.temp_allocator) -> (pkg_spec: string, import_line: string, ok: bool) {
	id := strings.trim_space(sym_or_alias)
	if id == "" do return "", "", false

	for dyn in _get_cached_dynamic_import_packages(context.temp_allocator) {
		p := dyn[0]
		leaf := p
		if sl := strings.last_index_byte(p, '/'); sl >= 0 do leaf = p[sl + 1:]
		else if co := strings.index_byte(p, ':'); co >= 0 do leaf = p[co + 1:]
		if leaf == id || (id == "hot" && p == "haati:engine/hot_api") || (id == "input_mgr" && p == "haati:packages/input_manager") {
			imp_ln := p == "haati:engine/hot_api" \
				? strings.clone("import hot \"haati:engine/hot_api\"", allocator) \
				: fmt.aprintf("import \"%s\"", p, allocator = allocator)
			return strings.clone(p, allocator), imp_ln, true
		}
	}
	if entry, found := engine.proc_catalog_find_entry(id, "", context.temp_allocator); !found {
		if entry2, found2 := engine.proc_catalog_find_entry("", id, context.temp_allocator); found2 && entry2.import_path != "" {
			imp_ln := entry2.import_alias != "" && !strings.has_suffix(entry2.import_path, entry2.import_alias) \
				? fmt.aprintf("import %s \"%s\"", entry2.import_alias, entry2.import_path, allocator = allocator) \
				: fmt.aprintf("import \"%s\"", entry2.import_path, allocator = allocator)
			return strings.clone(entry2.import_path, allocator), imp_ln, true
		}
	} else if entry.import_path != "" {
		imp_ln := entry.import_alias != "" && !strings.has_suffix(entry.import_path, entry.import_alias) \
			? fmt.aprintf("import %s \"%s\"", entry.import_alias, entry.import_path, allocator = allocator) \
			: fmt.aprintf("import \"%s\"", entry.import_path, allocator = allocator)
		return strings.clone(entry.import_path, allocator), imp_ln, true
	}
	return "", "", false
}

@(private = "file")
_format_import_insert_text :: proc(pkg: string, inside_quotes, has_close_quote, has_alias: bool, allocator: mem.Allocator) -> string {
	if inside_quotes {
		return has_close_quote ? fmt.aprintf("\"%s", pkg, allocator = allocator) : fmt.aprintf("\"%s\"", pkg, allocator = allocator)
	}
	if !has_alias && pkg == "haati:engine/hot_api" {
		return strings.clone("hot \"haati:engine/hot_api\"", allocator)
	}
	return fmt.aprintf("\"%s\"", pkg, allocator = allocator)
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
	{"event = \"trigger\"", "event = \"trigger\"", "Blueprint On Trigger overlap event proc"},
	{"event = \"custom\"",  "event = \"custom\"",  "Blueprint Custom Event / Delegate proc"},
	{"component",         "component",         "Register struct as Haati ECS Component"},
	{"hot_proc",          "hot_proc",          "Export proc to Haati hot-reload cartridge"},
	{"bp_node",           "bp_node={title=\"My_Node\", namespace=\"Custom\"}", "Expose proc in Blueprint palette"},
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

// Extracts multi-hop dot receiver chain before `replace_start` (e.g. `st.bob.pos.` -> `["st", "bob", "pos"]`).
@(private = "file")
_extract_receiver_chain :: proc(src: string, replace_start: int, allocator := context.temp_allocator) -> []string {
	out := make([dynamic]string, 0, 4, allocator)
	p := clamp(replace_start, 0, len(src))
	for len(out) < 8 {
		for p > 0 && (src[p - 1] == ' ' || src[p - 1] == '\t') do p -= 1
		if p <= 0 || src[p - 1] != '.' do break
		p -= 1 // consume '.'
		for p > 0 && (src[p - 1] == ' ' || src[p - 1] == '\t' || src[p - 1] == '^') do p -= 1
		end := p
		for p > 0 && is_odin_ident_char(src[p - 1]) do p -= 1
		if end <= p do break
		append(&out, src[p:end])
	}
	// Reverse so root comes first: ["st", "bob", "pos"]
	for i := 0; i < len(out) / 2; i += 1 {
		j := len(out) - 1 - i
		out[i], out[j] = out[j], out[i]
	}
	return out[:]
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
	case "if", "else", "for", "switch", "proc", "struct", "enum", "union", "defer", "case", "when", "or_else":
		return ""
	}
	return cand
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

	if dir_items, dir_rep, is_dir_or_tag := query_directive_or_tag_completions(src, cursor_pos, allocator); is_dir_or_tag {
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
				append(cands, Autocomplete_Item{
					label       = strings.clone(pkg, alloc),
					insert_text = _format_import_insert_text(pkg, in_quotes, has_close, has_al, alloc),
					detail      = strings.clone(det, alloc),
					kind        = kind,
					score       = sc,
				})
			}
		}

		for dyn in _get_cached_dynamic_import_packages(context.temp_allocator) {
			prio := dyn[0] == "haati:engine/hot_api" ? 900 : (strings.has_prefix(dyn[0], "core:") ? 840 : 800)
			k_imp: Completion_Kind = dyn[0] == "haati:engine/hot_api" ? .Hot_API : .Type_Sym
			_push_imp_cand(&cands, dyn[0], dyn[1], imp_q, prio, k_imp, in_quotes, has_close, has_al, allocator)
		}
		slice.sort_by(cands[:], proc(a, b: Autocomplete_Item) -> bool {
			if a.score != b.score do return a.score > b.score
			return a.label < b.label
		})
		lim := min(len(cands), AUTOCOMPLETE_MAX_RESULTS)
		return cands[:lim], imp_rep
	}

	receiver, prefix, rep_start := extract_completion_context(src, cursor_pos)
	replace_start = rep_start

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
	lit_struct := receiver == "" && !is_imp_dot ? _detect_struct_literal_type(src, replace_start) : ""
	scope := receiver == "" ? _analyze_cursor_scope(src, replace_start) : _Cursor_Scope_Info{}
	top_level_decl_trigger := !is_scoped && scope.brace_depth == 0 && (scope.after_double_colon || scope.immediate_single_colon)

	// Open automatically after `.`, implicit enum `.`, struct literal `{`, at top-level `:` / `::`
	// declaration sites, or once >= 1 identifier character is typed (or on `Ctrl+Space` `force_open`).
	if !force_open && receiver == "" && !after_chain_dot && !is_imp_dot && lit_struct == "" && len(prefix) == 0 && !top_level_decl_trigger {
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
	) {
		if lbl == "" || (lbl in seen^) do return
		sc := max(fuzzy_match_score(prefix, lbl), _decl_keyword_typo_score(prefix, lbl))
		if sc <= 0 do return
		seen^[lbl] = true
		append(cands, Autocomplete_Item{
			label           = strings.clone(lbl, alloc),
			insert_text     = strings.clone(ins, alloc),
			detail          = strings.clone(det, alloc),
			kind            = k,
			score           = sc + kind_boost(k) + extra_boost,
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

	sync.mutex_lock(&_ac.mu)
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
	if _ac.started && _ac.pub_revision > 0 {
		tmp_b := make([dynamic]Indexed_Symbol, 0, len(_ac.buf_symbols), context.temp_allocator)
		for s in _ac.buf_symbols do append(&tmp_b, _clone_indexed_symbol(s, context.temp_allocator))
		buf_syms = tmp_b[:]

		tmp_p := make([dynamic]Indexed_Symbol, 0, len(_ac.pkg_symbols), context.temp_allocator)
		for s in _ac.pkg_symbols do append(&tmp_p, _clone_indexed_symbol(s, context.temp_allocator))
		pkg_syms = tmp_p[:]

		if rec_type == "" && receiver != "" {
			if lt, ok := _ac.local_types[receiver]; ok {
				rec_type = strings.clone(lt, context.temp_allocator)
			}
		}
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

	// Helper: resolve identifier type from pins, local_types, bp_vars, or sync_ltypes
	resolve_ident_type :: proc(name: string, pins: []Scoped_Pin_Badge, bp_vars: []Scoped_Pin_Badge, sync_lt: map[string]string) -> string {
		if name == "" do return ""
		for p in pins do if p.name == name do return p.odin_type
		for bv in bp_vars do if bv.name == name do return bv.odin_type
		if sync_lt != nil {
			if lt, ok := sync_lt[name]; ok do return lt
		}
		if _ac.started {
			sync.mutex_lock(&_ac.mu)
			defer sync.mutex_unlock(&_ac.mu)
			if lt, ok := _ac.local_types[name]; ok do return strings.clone(lt, context.temp_allocator)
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

	// --- CASE A0: Odin Implicit-Dot Enum Shorthand (`mode == .|`, `case .|`, `bind_action(..., .|)`) ---
	if is_imp_dot {
		enum_type := _clean_type_name(resolve_ident_type(imp_dot_lhs, pins, bp_vars, sync_ltypes_map))
		if enum_type == "" {
			if _, inf_et := infer_implicit_enum_context(src, replace_start, buf_syms, pkg_syms, pins, bp_vars, sync_ltypes_map); inf_et != "" {
				enum_type = inf_et
			}
		}
		// Collect enum type names declared in buffer/package so we only suggest real enum variants
		enum_names := make(map[string]bool, 8, context.temp_allocator)
		for s in buf_syms do if s.kind == .Type_Sym && s.detail == "enum" do enum_names[s.name] = true
		for s in pkg_syms do if s.kind == .Type_Sym && s.detail == "enum" do enum_names[s.name] = true

		for s in buf_syms {
			if s.kind == .Field && s.receiver != "" && (s.receiver in enum_names) {
				if enum_type == "" || s.receiver == enum_type {
					boost := s.receiver == enum_type ? 620 : 220
					push_candidate(&candidates, &seen, prefix, s.name, s.name, fmt.tprintf(".%s (%s)", s.name, s.receiver), .Field, allocator, extra_boost = boost)
				}
			}
		}
		for s in pkg_syms {
			if s.kind == .Field && s.receiver != "" && (s.receiver in enum_names) {
				if enum_type == "" || s.receiver == enum_type {
					boost := s.receiver == enum_type ? 620 : 220
					push_candidate(&candidates, &seen, prefix, s.name, s.name, fmt.tprintf(".%s (%s)", s.name, s.receiver), .Field, allocator, extra_boost = boost)
				}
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
			if !is_imported && ce.import_path != "" && !strings.contains(src, fmt.tprintf("%q", ce.import_path)) {
				auto_imp = ce.import_path == "haati:engine/hot_api" \
					? "hot \"haati:engine/hot_api\"" \
					: fmt.tprintf("%q", ce.import_path)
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
		for s in pkg_syms {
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
			for s in pkg_syms {
				if s.kind == .Field && s.receiver == lit_struct {
					ins_fld := fmt.tprintf("%s = ", s.name)
					push_candidate(&candidates, &seen, prefix, s.name, ins_fld, fmt.tprintf("[field] %s", s.detail), .Field, allocator, extra_boost = 620)
				}
			}
		}

		if is_top_decl_double {
			// File-scope `Name :: |` -> prioritize valid Odin declaration keywords & snippets!
			push_candidate(&candidates, &seen, prefix, "struct",   "struct {\n\t\n}",        "struct { field: Type } — Odin data type",    .Keyword, allocator, 540)
			push_candidate(&candidates, &seen, prefix, "proc",     "proc() {\n\t\n}",        "proc(args) -> Ret { ... } — Odin procedure", .Keyword, allocator, 535)
			push_candidate(&candidates, &seen, prefix, "enum",     "enum u8 {\n\t\n}",       "enum u8 { A, B } — Odin enumeration",        .Keyword, allocator, 530)
			push_candidate(&candidates, &seen, prefix, "union",    "union {\n\t\n}",         "union { TypeA, TypeB } — tagged union",      .Keyword, allocator, 525)
			push_candidate(&candidates, &seen, prefix, "bit_set",  "bit_set[]",              "bit_set[My_Enum] — compact bitflags",        .Keyword, allocator, 520)
			push_candidate(&candidates, &seen, prefix, "distinct", "distinct ",              "distinct Base_Type — strong typedef",        .Keyword, allocator, 515)
		} else if is_top_decl_single {
			// File-scope `Name:|` -> offer `::` constant declaration upgrades right alongside field/var types!
			push_candidate(&candidates, &seen, "", ":: struct", ": struct {\n\t\n}",  "Constant struct declaration (adds 2nd ':')", .Keyword, allocator, 540)
			push_candidate(&candidates, &seen, "", ":: proc",   ": proc() {\n\t\n}",  "Constant proc declaration (adds 2nd ':')",   .Keyword, allocator, 535)
			push_candidate(&candidates, &seen, "", ":: enum",   ": enum u8 {\n\t\n}", "Constant enum declaration (adds 2nd ':')",   .Keyword, allocator, 530)
			push_candidate(&candidates, &seen, "", ":: union",  ": union {\n\t\n}",   "Constant union declaration (adds 2nd ':')",  .Keyword, allocator, 525)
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

		// Package aliases from imported buffer statements & discovered packages
		if !is_top_decl_double {
			imp_map := _extract_buffer_import_alias_map(src, context.temp_allocator)
			for alias, spec_path in imp_map {
				push_candidate(&candidates, &seen, prefix, alias, fmt.tprintf("%s.", alias), spec_path, .Type_Sym, allocator)
			}
			for pk in engine.proc_catalog_list_packages(context.temp_allocator) {
				if pk.alias != "" {
					k_pk: Completion_Kind = pk.source == .Hot_API ? .Hot_API : .Type_Sym
					push_candidate(&candidates, &seen, prefix, pk.alias, fmt.tprintf("%s.", pk.alias), pk.import_path, k_pk, allocator)
				}
			}
		}

		for s in buf_syms {
			if s.receiver == "" && s.name != prefix && ((!is_type_pos && !is_top_decl_double) || s.kind == .Type_Sym) {
				push_candidate(&candidates, &seen, prefix, s.name, s.insert_text, s.detail, s.kind, allocator)
			}
		}

		for s in pkg_syms {
			if s.receiver == "" && s.name != prefix && ((!is_type_pos && !is_top_decl_double) || s.kind == .Type_Sym) {
				push_candidate(&candidates, &seen, prefix, s.name, s.insert_text, s.detail, s.kind, allocator)
			}
		}
		if !is_type_pos && !is_top_decl_double {
			for he in engine.hot_proc_entries() {
				push_candidate(&candidates, &seen, prefix, he.name, fmt.tprintf("%s(", he.name), "@(hot_proc)", .Hot_API, allocator)
			}
		}

		// Persistent Custom & Built-in User Snippets (trigger prefix -> Tab-jumpable Odin template!)
		if !is_type_pos && len(prefix) >= 2 {
			for sn in user_snippets_snapshot(context.temp_allocator) {
				if sn.trigger == "" do continue
				if is_top_decl_double && sn.trigger != "struct" && sn.trigger != "enum" && sn.trigger != "union" && sn.trigger != "proc" {
					continue
				}
				det := sn.is_builtin ? fmt.tprintf("Template: %s", sn.name) : fmt.tprintf("Custom Snippet: %s", sn.name)
				boost := sn.is_builtin ? 140 : 210
				push_candidate(&candidates, &seen, prefix, sn.trigger, sn.body, det, .Keyword, allocator, extra_boost = boost)
			}
		}

		for b in _BUILTIN_ENTRIES {
			if b.receiver == "" {
				if is_top_decl_double {
					if b.kind == .Type_Sym || b.name == "proc" || b.name == "struct" || b.name == "enum" {
						push_candidate(&candidates, &seen, prefix, b.name, b.insert, b.detail, b.kind, allocator)
					}
				} else if !is_type_pos || b.kind == .Type_Sym || strings.has_suffix(b.insert, ".") || b.name == "proc" || b.name == "struct" || b.name == "enum" {
					push_candidate(&candidates, &seen, prefix, b.name, b.insert, b.detail, b.kind, allocator)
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

// =============================================================================
// V3: Zero-Cost Inline Signature Call-Tip Hints & Hover Symbol Type Peek
// =============================================================================

Call_Tip_Info :: struct {
	callee:          string,
	receiver:        string,
	signature:       string,
	params:          []string,
	active_param:    int,
	overloads:       []string,
	active_overload: int,
}

// Scans backward on the current expression from `cursor_pos` to detect an enclosing `callee(arg0, |)` call!
extract_call_tip_info :: proc(src: string, cursor_pos: int, allocator := context.temp_allocator, overload_idx: int = 0) -> (tip: Call_Tip_Info, ok: bool) {
	pos := clamp(cursor_pos, 0, len(src))
	if pos == 0 do return {}, false

	depth_paren   := 0
	depth_bracket := 0
	depth_brace   := 0
	commas        := 0
	in_str        := false
	open_paren_at := -1

	// Bounded backward scan (`<= 320` chars keeps worst-case cost `< 0.002 ms`!)
	min_scan := max(pos - 320, 0)
	for i := pos - 1; i >= min_scan; i -= 1 {
		c := src[i]
		if c == '"' && (i == 0 || src[i - 1] != '\\') {
			in_str = !in_str
			continue
		}
		if in_str do continue

		switch c {
		case ')': depth_paren   += 1
		case ']': depth_bracket += 1
		case '}': depth_brace   += 1
		case '[':
			if depth_bracket > 0 do depth_bracket -= 1
		case '{':
			if depth_brace > 0 do depth_brace -= 1
			else do return {}, false // Hit enclosing statement block `{` before any call `(`
		case ';':
			if depth_paren == 0 && depth_bracket == 0 && depth_brace == 0 do return {}, false
		case ',':
			if depth_paren == 0 && depth_bracket == 0 && depth_brace == 0 {
				commas += 1
			}
		case '(':
			if depth_paren > 0 {
				depth_paren -= 1
			} else {
				open_paren_at = i
				break
			}
		}
		if open_paren_at >= 0 do break
	}

	if open_paren_at <= 0 do return {}, false

	// Extract `callee` and optional `receiver.` before `(`
	fn_end := open_paren_at
	for fn_end > 0 && (src[fn_end - 1] == ' ' || src[fn_end - 1] == '\t') {
		fn_end -= 1
	}
	fn_start := fn_end
	for fn_start > 0 && is_odin_ident_char(src[fn_start - 1]) {
		fn_start -= 1
	}
	if fn_end <= fn_start do return {}, false
	callee := src[fn_start:fn_end]
	if callee == "if" || callee == "for" || callee == "switch" || callee == "proc" do return {}, false

	rec := extract_dot_receiver_before(src, fn_start)

	buf_snap: []Indexed_Symbol = nil
	pkg_snap: []Indexed_Symbol = nil
	if _ac.started {
		sync.mutex_lock(&_ac.mu)
		bs := make([dynamic]Indexed_Symbol, 0, len(_ac.buf_symbols), context.temp_allocator)
		for s in _ac.buf_symbols do append(&bs, _clone_indexed_symbol(s, context.temp_allocator))
		ps := make([dynamic]Indexed_Symbol, 0, len(_ac.pkg_symbols), context.temp_allocator)
		for s in _ac.pkg_symbols do append(&ps, _clone_indexed_symbol(s, context.temp_allocator))
		buf_snap = bs[:]
		pkg_snap = ps[:]
		sync.mutex_unlock(&_ac.mu)
	}
	overloads := collect_call_overloads(callee, rec, buf_snap, pkg_snap, allocator)
	if len(overloads) == 0 do return {}, false

	act_ov := ((overload_idx % len(overloads)) + len(overloads)) % len(overloads)
	sig := overloads[act_ov]

	p_open  := strings.index_byte(sig, '(')
	p_close := strings.index_byte(sig, ')')
	params := make([dynamic]string, 0, 6, allocator)
	if p_open >= 0 && p_close > p_open {
		inner := strings.trim_space(sig[p_open + 1:p_close])
		if inner != "" {
			for part in strings.split(inner, ",", allocator) {
				append(&params, strings.trim_space(part))
			}
		}
	}

	return Call_Tip_Info{
		callee          = callee,
		receiver        = rec,
		signature       = sig,
		params          = params[:],
		active_param    = commas,
		overloads       = overloads,
		active_overload = act_ov,
	}, true
}

// Resolves a type / signature summary for an identifier hovered in the code surface (`0 ms`).
resolve_symbol_hover_info :: proc(ident: string, receiver: string, pins: []Scoped_Pin_Badge = nil, allocator := context.temp_allocator) -> string {
	if ident == "" do return ""
	for p in pins {
		if p.name == ident {
			mode_s := p.is_output ? "-> Output Pin" : (p.pass_mode == .By_Reference ? "[Ref Pin ^Ptr]" : "[Value Copy Pin]")
			return fmt.tprintf("%s `%s`: %s", mode_s, p.name, p.odin_type)
		}
	}
	for b in _BUILTIN_ENTRIES {
		if b.name == ident && (b.receiver == receiver || receiver == "") {
			if b.receiver != "" {
				return fmt.tprintf("%s.%s — %s", b.receiver, b.name, b.detail)
			}
			return fmt.tprintf("%s — %s", b.name, b.detail)
		}
	}
	if ce, ok_cat := engine.proc_catalog_find_entry(receiver, ident, context.temp_allocator); ok_cat {
		if ce.doc != "" {
			return fmt.tprintf("%s — %s", ce.sig, ce.doc)
		}
		return strings.clone(ce.sig, allocator)
	}
	sync.mutex_lock(&_ac.mu)
	defer sync.mutex_unlock(&_ac.mu)
	for bv in _ac.bp_vars {
		if bv.name == ident {
			return fmt.tprintf("[Blueprint `using self`] %s: %s", bv.name, bv.odin_type)
		}
	}
	if _ac.started {
		if lt, has_lt := _ac.local_types[ident]; has_lt {
			return fmt.tprintf("local `%s`: %s", ident, lt)
		}
		for s in _ac.buf_symbols {
			if s.name == ident && (s.receiver == receiver || receiver == "") {
				return fmt.tprintf("%s — %s", s.name, s.detail)
			}
		}
		for s in _ac.pkg_symbols {
			if s.name == ident && (s.receiver == receiver || receiver == "") {
				return fmt.tprintf("%s — %s", s.name, s.detail)
			}
		}
	}
	return ""
}
