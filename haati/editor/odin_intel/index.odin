package odin_intel

// =============================================================================
// AST SYMBOL COLLECTOR, PACKAGE INDEX & BUILTINS (`index.odin`)
// =============================================================================
// Parses packages on-demand into per-package `virtual.Arena`s, preserving ALL
// `ast.Proc_Group` overloads, `@(private)` visibility, `when` active branches,
// relative imports (`"../lib"`), collection imports (`core:`, `base:`, `vendor:`,
// `haati:`, `project:`), and embedded MIT OLS `builtin.odin` / `intrinsics.odin`.
// ZERO JSON anywhere! Includes zero-JSON binary summary cache `HTOIN001`.

import "base:runtime"
import "core:mem/virtual"
import "core:odin/ast"
import "core:odin/parser"
import "core:odin/tokenizer"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:sync"
import "core:time"

@(private = "file")
_BUILTIN_ODIN_SRC :: #load("builtins_data/builtin.odin.txt", string)
@(private = "file")
_INTRINSICS_ODIN_SRC :: #load("builtins_data/intrinsics.odin.txt", string)

Indexed_Package :: struct {
	arena:        virtual.Arena,
	ref_count:    i32,
	owner_alloc:  runtime.Allocator,
	dir_path:     string, // Normalized directory path
	dir_key:      string, // Canonical lowercase key on Windows
	pkg_name:     string,
	symbols:      map[string]^Symbol, // Top-level visible declarations
	files:        [dynamic]string,    // Parsed file paths
	file_sources: map[string]string,  // canonical_path_key(file) -> arena-owned source string
	loaded_tick:  time.Tick,
	file_count:   int,
}

Package_Index :: struct {
	mu:             sync.RW_Mutex,
	allocator:      runtime.Allocator,
	collections:    map[string]string,          // e.g. "core" -> "C:/.../tools/odin/core"
	packages:       map[string]^Indexed_Package,// keyed by `canonical_path_key(dir)`
	builtins_pkg:   ^Indexed_Package,
	intrinsics_pkg: ^Indexed_Package,
	when_env:       When_Env,
	initialized:    bool,
}

index_init :: proc(idx: ^Package_Index, allocator := context.allocator) {
	if idx == nil do return
	idx.allocator   = allocator
	idx.collections = make(map[string]string, 16, allocator)
	idx.packages    = make(map[string]^Indexed_Package, 64, allocator)
	idx.when_env    = make_default_when_env(allocator)
	idx.initialized = true

	// Parse embedded builtins and intrinsics once into dedicated arenas
	idx.builtins_pkg   = _build_virtual_package(idx, "<builtin>", "builtin", _BUILTIN_ODIN_SRC, true)
	idx.intrinsics_pkg = _build_virtual_package(idx, "<base:intrinsics>", "intrinsics", _INTRINSICS_ODIN_SRC, true)
}

index_destroy :: proc(idx: ^Package_Index) {
	if idx == nil || !idx.initialized do return
	sync.rw_mutex_lock(&idx.mu)
	defer sync.rw_mutex_unlock(&idx.mu)

	for k, v in idx.collections {
		delete(k, idx.allocator)
		delete(v, idx.allocator)
	}
	delete(idx.collections)
	idx.collections = nil

	for k, pkg in idx.packages {
		index_release_package(pkg)
		delete(k, idx.allocator)
	}
	delete(idx.packages)
	idx.packages = nil

	if idx.builtins_pkg != nil {
		index_release_package(idx.builtins_pkg)
		idx.builtins_pkg = nil
	}
	if idx.intrinsics_pkg != nil {
		index_release_package(idx.intrinsics_pkg)
		idx.intrinsics_pkg = nil
	}
	delete(idx.when_env.consts)
	idx.when_env.consts = nil
	idx.initialized = false
}

index_retain_package :: proc(pkg: ^Indexed_Package) -> ^Indexed_Package {
	if pkg == nil do return nil
	sync.atomic_add(&pkg.ref_count, 1)
	return pkg
}

index_release_package :: proc(pkg: ^Indexed_Package) {
	if pkg == nil do return
	if sync.atomic_sub(&pkg.ref_count, 1) == 1 {
		_destroy_indexed_package(pkg, pkg.owner_alloc)
	}
}

@(private = "file")
_destroy_indexed_package :: proc(pkg: ^Indexed_Package, alloc: runtime.Allocator) {
	if pkg == nil do return
	virtual.arena_destroy(&pkg.arena)
	free(pkg, alloc)
}

index_set_collection :: proc(idx: ^Package_Index, name: string, dir_path: string) {
	if idx == nil || name == "" || dir_path == "" do return
	norm, _ := strings.replace_all(dir_path, "\\", "/", context.temp_allocator)
	norm = strings.trim_right(norm, "/")
	sync.rw_mutex_lock(&idx.mu)
	defer sync.rw_mutex_unlock(&idx.mu)
	if old_v, has := idx.collections[name]; has {
		delete(old_v, idx.allocator)
		idx.collections[name] = strings.clone(norm, idx.allocator)
	} else {
		idx.collections[strings.clone(name, idx.allocator)] = strings.clone(norm, idx.allocator)
	}
}

index_invalidate_package :: proc(idx: ^Package_Index, dir_path: string) {
	if idx == nil || dir_path == "" do return
	key := canonical_path_key(dir_path, context.temp_allocator)
	removed_pkg: ^Indexed_Package = nil
	sync.rw_mutex_lock(&idx.mu)
	if pkg, has := idx.packages[key]; has {
		removed_pkg = pkg
		orig_k := ""
		for mk in idx.packages {
			if mk == key { orig_k = mk; break }
		}
		delete_key(&idx.packages, key)
		if orig_k != "" do delete(orig_k, idx.allocator)
	}
	sync.rw_mutex_unlock(&idx.mu)
	if removed_pkg != nil {
		index_release_package(removed_pkg)
	}
}

@(private = "package")
_norm_slash_clone :: proc(s: string, alloc: runtime.Allocator) -> string {
	res, was_alloc := strings.replace_all(s, "\\", "/", alloc)
	if !was_alloc {
		res = strings.clone(res, alloc)
	}
	return strings.trim_right(res, "/")
}

// Resolves an Odin import path (`"core:fmt"`, `"haati:engine/hot_api"`, `"../widgets"`, `"sub"`)
// relative to `from_dir` into an absolute normalized directory path.
index_resolve_import_dir :: proc(
	idx:         ^Package_Index,
	import_path: string,
	from_dir:    string,
	allocator   := context.temp_allocator,
) -> (dir_path: string, ok: bool) {
	if idx == nil || import_path == "" do return "", false
	if import_path == "base:intrinsics" {
		return strings.clone("<base:intrinsics>", allocator), true
	}
	col, sub := split_import_collection(import_path)
	if col != "" {
		sync.rw_mutex_shared_lock(&idx.mu)
		base_dir, has_col := idx.collections[col]
		base_copy := has_col ? strings.clone(base_dir, context.temp_allocator) : ""
		sync.rw_mutex_shared_unlock(&idx.mu)
		if !has_col || base_copy == "" do return "", false

		joined := base_copy
		if sub != "" && sub != "." {
			joined, _ = filepath.join({base_copy, sub}, context.temp_allocator)
		}
		norm := _norm_slash_clone(joined, allocator)
		if os.is_dir(norm) do return norm, true
		return norm, false
	}

	// Relative import (e.g. `"../core"`, `"./sub"`, `"utils"`)
	if from_dir == "" do return "", false
	joined, _ := filepath.join({from_dir, import_path}, context.temp_allocator)
	cleaned, _ := filepath.clean(joined, context.temp_allocator)
	norm := _norm_slash_clone(cleaned, allocator)
	if os.is_dir(norm) do return norm, true
	return norm, false
}

// Lazily loads & caches all non-test `.odin` files in `dir_path` into an `Indexed_Package`
// and atomically increments its ref-count while holding `idx.mu`. Caller MUST call `index_release_package`.
index_acquire_package :: proc(idx: ^Package_Index, dir_path: string) -> ^Indexed_Package {
	if idx == nil || dir_path == "" do return nil
	sync.rw_mutex_shared_lock(&idx.mu)
	if !idx.initialized {
		sync.rw_mutex_shared_unlock(&idx.mu)
		return nil
	}
	if dir_path == "<builtin>" {
		p := index_retain_package(idx.builtins_pkg)
		sync.rw_mutex_shared_unlock(&idx.mu)
		return p
	}
	if dir_path == "<base:intrinsics>" {
		p := index_retain_package(idx.intrinsics_pkg)
		sync.rw_mutex_shared_unlock(&idx.mu)
		return p
	}
	sync.rw_mutex_shared_unlock(&idx.mu)

	key := canonical_path_key(dir_path, context.temp_allocator)
	sync.rw_mutex_shared_lock(&idx.mu)
	if !idx.initialized {
		sync.rw_mutex_shared_unlock(&idx.mu)
		return nil
	}
	if existing, has := idx.packages[key]; has {
		index_retain_package(existing)
		sync.rw_mutex_shared_unlock(&idx.mu)
		return existing
	}
	sync.rw_mutex_shared_unlock(&idx.mu)

	if !os.is_dir(dir_path) do return nil

	pkg := _load_package_from_disk(idx, dir_path)
	if pkg == nil do return nil

	sync.rw_mutex_lock(&idx.mu)
	if !idx.initialized {
		sync.rw_mutex_unlock(&idx.mu)
		index_release_package(pkg)
		return nil
	}
	if existing, has := idx.packages[key]; has {
		index_retain_package(existing)
		sync.rw_mutex_unlock(&idx.mu)
		index_release_package(pkg)
		return existing
	}
	idx.packages[strings.clone(key, idx.allocator)] = pkg
	index_retain_package(pkg) // Caller ref (map holds initial ref = 1)
	sync.rw_mutex_unlock(&idx.mu)
	return pkg
}

// Looks up a symbol inside an `Indexed_Package` respecting Odin visibility rules:
//   - `same_package`: allows `@(private="package")` (and `@(private)`)
//   - `same_file_path`: allows `@(private="file")` when matching the declaring file
package_lookup_symbol :: proc(
	pkg:            ^Indexed_Package,
	name:           string,
	same_package:   bool = false,
	same_file_path: string = "",
) -> (^Symbol, bool) {
	if pkg == nil || name == "" do return nil, false
	sym, has := pkg.symbols[name]
	if !has || sym == nil do return nil, false
	if .Private_File in sym.flags {
		if same_file_path == "" do return nil, false
		if canonical_path_key(sym.file_path, context.temp_allocator) != canonical_path_key(same_file_path, context.temp_allocator) {
			return nil, false
		}
	} else if .Private_Package in sym.flags && !same_package {
		return nil, false
	}
	return sym, true
}

// Collects all live top-level symbols from an in-memory unsaved `Document` into `out_map`
// allocated using `allocator` (typically `context.temp_allocator`).
collect_document_top_symbols :: proc(
	doc:       ^Document,
	env:       ^When_Env,
	allocator := context.temp_allocator,
) -> map[string]^Symbol {
	out := make(map[string]^Symbol, 64, allocator)
	if doc == nil do return out
	dir := filepath.dir(doc.path)
	dir_norm, _ := strings.replace_all(dir, "\\", "/", allocator)
	_collect_file_decls(&doc.ast_file, doc.src, doc.path, dir_norm, false, env, &out, allocator)
	return out
}

@(private = "file")
_build_virtual_package :: proc(
	idx:        ^Package_Index,
	virtual_id: string,
	pkg_name:   string,
	src:        string,
	is_builtin: bool,
) -> ^Indexed_Package {
	pkg := new(Indexed_Package, idx.allocator)
	if virtual.arena_init_growing(&pkg.arena) != nil {
		free(pkg, idx.allocator)
		return nil
	}
	alloc := virtual.arena_allocator(&pkg.arena)
	pkg.ref_count    = 1
	pkg.owner_alloc  = idx.allocator
	pkg.dir_path     = strings.clone(virtual_id, alloc)
	pkg.dir_key      = canonical_path_key(virtual_id, alloc)
	pkg.pkg_name     = strings.clone(pkg_name, alloc)
	pkg.symbols      = make(map[string]^Symbol, 256, alloc)
	pkg.files        = make([dynamic]string, 0, 1, alloc)
	pkg.file_sources = make(map[string]string, 1, alloc)
	pkg.file_sources[pkg.dir_key] = src
	pkg.loaded_tick  = time.tick_now()

	if exceeds_parse_nesting_depth(src) do return pkg
	p := parser.default_parser()
	p.err  = proc(pos: tokenizer.Pos, msg: string, args: ..any) {}
	p.warn = proc(pos: tokenizer.Pos, msg: string, args: ..any) {}
	p.flags = {.Optional_Semicolons}
	f := ast.File{
		src      = src,
		fullpath = pkg.dir_path,
	}
	prev_a := context.allocator
	context.allocator = alloc
	_ = parser.parse_file(&p, &f)
	context.allocator = prev_a

	append(&pkg.files, pkg.dir_path)
	pkg.file_count = 1
	_collect_file_decls(&f, src, pkg.dir_path, pkg.dir_path, is_builtin, &idx.when_env, &pkg.symbols, alloc)
	return pkg
}

@(private = "file")
_load_package_from_disk :: proc(idx: ^Package_Index, dir_path: string) -> ^Indexed_Package {
	dh, derr := os.open(dir_path)
	if derr != nil do return nil
	defer os.close(dh)

	entries, rerr := os.read_dir(dh, -1, context.temp_allocator)
	if rerr != nil do return nil

	pkg := new(Indexed_Package, idx.allocator)
	if virtual.arena_init_growing(&pkg.arena) != nil {
		free(pkg, idx.allocator)
		return nil
	}
	alloc := virtual.arena_allocator(&pkg.arena)
	norm_dir := _norm_slash_clone(dir_path, alloc)
	pkg.ref_count    = 1
	pkg.owner_alloc  = idx.allocator
	pkg.dir_path     = norm_dir
	pkg.dir_key      = canonical_path_key(norm_dir, alloc)
	pkg.symbols      = make(map[string]^Symbol, 128, alloc)
	pkg.files        = make([dynamic]string, 0, 16, alloc)
	pkg.file_sources = make(map[string]string, 16, alloc)
	pkg.loaded_tick  = time.tick_now()

	p := parser.default_parser()
	p.err  = proc(pos: tokenizer.Pos, msg: string, args: ..any) {}
	p.warn = proc(pos: tokenizer.Pos, msg: string, args: ..any) {}
	p.flags = {.Optional_Semicolons}

	for e in entries {
		if e.type != .Regular do continue
		if !strings.has_suffix(e.name, ".odin") do continue
		if strings.has_suffix(e.name, "_test.odin") do continue
		if !file_matches_target_os(e.name, &idx.when_env) do continue

		full_p, _ := filepath.join({norm_dir, e.name}, context.temp_allocator)
		full_norm := _norm_slash_clone(full_p, alloc)
		raw, ferr := os.read_entire_file(full_norm, alloc)
		if ferr != nil do continue
		src := string(raw)
		if exceeds_parse_nesting_depth(src) do continue

		f := ast.File{
			src      = src,
			fullpath = full_norm,
		}
		prev_a := context.allocator
		context.allocator = alloc
		_ = parser.parse_file(&p, &f)
		context.allocator = prev_a

		if pkg.pkg_name == "" && f.pkg_name != "" {
			pkg.pkg_name = strings.clone(f.pkg_name, alloc)
		}
		append(&pkg.files, full_norm)
		pkg.file_sources[canonical_path_key(full_norm, alloc)] = src
		pkg.file_count += 1
		_collect_file_decls(&f, src, full_norm, norm_dir, false, &idx.when_env, &pkg.symbols, alloc)
	}

	if pkg.file_count == 0 {
		_destroy_indexed_package(pkg, idx.allocator)
		return nil
	}
	return pkg
}

// Walks top-level statements (recursing into active `when` blocks & `foreign` blocks)
// to populate `out` with rich typed `^Symbol` entries.
@(private = "file")
_collect_file_decls :: proc(
	f:          ^ast.File,
	src:        string,
	file_path:  string,
	pkg_dir:    string,
	is_builtin: bool,
	env:        ^When_Env,
	out:        ^map[string]^Symbol,
	alloc:      runtime.Allocator,
) {
	if f == nil do return
	for decl in f.decls {
		_collect_top_stmt(decl, f.pkg_name, src, file_path, pkg_dir, is_builtin, env, out, alloc)
	}
}

@(private = "file")
_collect_top_stmt :: proc(
	stmt:       ^ast.Stmt,
	pkg_name:   string,
	src:        string,
	file_path:  string,
	pkg_dir:    string,
	is_builtin: bool,
	env:        ^When_Env,
	out:        ^map[string]^Symbol,
	alloc:      runtime.Allocator,
) {
	if stmt == nil do return
	#partial switch s in stmt.derived_stmt {
	case ^ast.Value_Decl:
		_collect_value_decl(s, pkg_name, src, file_path, pkg_dir, is_builtin, out, alloc)

	case ^ast.When_Stmt:
		if eval_when_cond(env, s.cond) {
			if s.body != nil {
				if blk, is_b := s.body.derived_stmt.(^ast.Block_Stmt); is_b {
					for sub in blk.stmts {
						_collect_top_stmt(sub, pkg_name, src, file_path, pkg_dir, is_builtin, env, out, alloc)
					}
				}
			}
		} else if s.else_stmt != nil {
			if blk, is_b := s.else_stmt.derived_stmt.(^ast.Block_Stmt); is_b {
				for sub in blk.stmts {
					_collect_top_stmt(sub, pkg_name, src, file_path, pkg_dir, is_builtin, env, out, alloc)
				}
			} else {
				_collect_top_stmt(s.else_stmt, pkg_name, src, file_path, pkg_dir, is_builtin, env, out, alloc)
			}
		}

	case ^ast.Foreign_Block_Decl:
		if s.body != nil {
			if blk, is_b := s.body.derived_stmt.(^ast.Block_Stmt); is_b {
				for sub in blk.stmts {
					_collect_top_stmt(sub, pkg_name, src, file_path, pkg_dir, is_builtin, env, out, alloc)
				}
			}
		}
	}
}

@(private = "file")
_parse_decl_attributes :: proc(
	attrs: []^ast.Attribute,
	src:   string,
	alloc: runtime.Allocator,
) -> (flags: Symbol_Flags, attr_strs: []string) {
	if len(attrs) == 0 do return {}, nil
	list := make([dynamic]string, 0, len(attrs), alloc)
	for a in attrs {
		if a == nil do continue
		for el in a.elems {
			if el == nil do continue
			el_txt := compact_ast_expr_text(src, el, alloc)
			if el_txt != "" do append(&list, el_txt)
			#partial switch ev in el.derived_expr {
			case ^ast.Ident:
				switch ev.name {
				case "private":    flags += {.Private_Package}
				case "builtin":    flags += {.Builtin}
				case "deprecated": flags += {.Deprecated}
				}
			case ^ast.Field_Value:
				if ev.field != nil {
					if fk, is_id := ev.field.derived_expr.(^ast.Ident); is_id {
						switch fk.name {
						case "private":
							val_s := strings.trim(ast_slice(src, ev.value), "\"` ")
							if val_s == "file" {
								flags += {.Private_File}
							} else {
								flags += {.Private_Package}
							}
						case "deprecated":
							flags += {.Deprecated}
						}
					}
				}
			}
		}
	}
	return flags, list[:]
}

@(private = "file")
_collect_value_decl :: proc(
	vd:         ^ast.Value_Decl,
	pkg_name:   string,
	src:        string,
	file_path:  string,
	pkg_dir:    string,
	is_builtin: bool,
	out:        ^map[string]^Symbol,
	alloc:      runtime.Allocator,
) {
	if vd == nil || len(vd.names) == 0 do return
	flags, attr_strs := _parse_decl_attributes(vd.attributes[:], src, alloc)
	if is_builtin do flags += {.Builtin}
	if vd.is_mutable do flags += {.Mutable}
	if vd.is_using do flags += {.Using}

	doc := extract_comment_group_doc(vd.docs, alloc)
	if doc == "" && vd.comment != nil {
		doc = extract_comment_group_doc(vd.comment, alloc)
	}

	for name_expr, i in vd.names {
		id, is_id := name_expr.derived_expr.(^ast.Ident)
		if !is_id || id.name == "" || id.name == "_" do continue

		sym := new(Symbol, alloc)
		sym.name      = strings.clone(id.name, alloc)
		sym.pkg_dir   = pkg_dir
		sym.pkg_name  = strings.clone(pkg_name, alloc)
		sym.file_path = file_path
		sym.line      = max(id.pos.line, 1)
		sym.col       = max(id.pos.column, 1)
		sym.offset    = id.pos.offset
		sym.doc       = doc
		sym.flags     = flags
		sym.ast_node  = vd

		val_expr: ^ast.Expr = i < len(vd.values) ? vd.values[i] : nil
		if vd.is_mutable {
			sym.kind     = .Variable
			sym.type_str = vd.type != nil ? compact_ast_expr_text(src, vd.type, alloc) : ""
			sym.value    = Sym_Variable{
				type_expr  = vd.type,
				value_expr = val_expr,
				rhs_index  = i,
			}
			out^[sym.name] = sym
			continue
		}

		// Constant / Type / Procedure / Proc_Group declaration (`Name :: ...`)
		if val_expr == nil {
			sym.kind     = .Constant
			sym.type_str = vd.type != nil ? compact_ast_expr_text(src, vd.type, alloc) : ""
			sym.value    = Sym_Variable{type_expr = vd.type}
			out^[sym.name] = sym
			continue
		}

		// Unwrap `distinct T`
		eff_val := val_expr
		if dt, is_dt := val_expr.derived_expr.(^ast.Distinct_Type); is_dt && dt.type != nil {
			sym.flags += {.Distinct}
			eff_val = dt.type
		}

		_populate_symbol_from_const_expr(sym, eff_val, vd.type, src, attr_strs, alloc)
		out^[sym.name] = sym
	}
}

@(private = "file")
_populate_symbol_from_const_expr :: proc(
	sym:       ^Symbol,
	expr:      ^ast.Expr,
	decl_type: ^ast.Expr,
	src:       string,
	attr_strs: []string,
	alloc:     runtime.Allocator,
) {
	if expr == nil do return
	#partial switch e in expr.derived_expr {
	case ^ast.Proc_Lit:
		sp := _build_sym_proc(e.type, src, attr_strs, alloc)
		sym.kind    = .Procedure
		sym.sig_str = format_proc_sig(sp, alloc)
		sym.type_str = sym.sig_str
		if sp.is_generic do sym.flags += {.Poly}
		sym.value   = sp

	case ^ast.Proc_Type:
		sp := _build_sym_proc(e, src, attr_strs, alloc)
		sym.kind     = .Type_Alias
		sym.sig_str  = format_proc_sig(sp, alloc)
		sym.type_str = sym.sig_str
		sym.value    = sp

	case ^ast.Proc_Group:
		names := make([dynamic]string, 0, len(e.args), alloc)
		exprs := make([dynamic]^ast.Expr, 0, len(e.args), alloc)
		for arg in e.args {
			if arg == nil do continue
			append(&exprs, arg)
			append(&names, compact_ast_expr_text(src, arg, alloc))
		}
		sym.kind     = .Procedure_Group
		sym.type_str = compact_ast_expr_text(src, expr, alloc)
		sym.sig_str  = sym.type_str
		sym.value    = Sym_Procedure_Group{
			member_names = names[:],
			member_exprs = exprs[:],
		}

	case ^ast.Struct_Type:
		ss := _build_sym_struct(e, src, alloc)
		sym.kind     = .Struct
		sym.type_str = sym.name
		if len(ss.poly_names) > 0 do sym.flags += {.Poly}
		sym.value    = ss

	case ^ast.Bit_Field_Type:
		sbf := _build_sym_bit_field(e, src, alloc)
		sym.kind     = .Bit_Field
		sym.type_str = sym.name
		sym.value    = sbf

	case ^ast.Enum_Type:
		se := _build_sym_enum(e, src, alloc)
		sym.kind     = .Enum
		sym.type_str = sym.name
		sym.value    = se

	case ^ast.Union_Type:
		su := _build_sym_union(e, src, alloc)
		sym.kind     = .Union
		sym.type_str = sym.name
		if len(su.poly_names) > 0 do sym.flags += {.Poly}
		sym.value    = su

	case ^ast.Bit_Set_Type:
		sym.kind     = .Bit_Set
		sym.type_str = compact_ast_expr_text(src, expr, alloc)
		sym.value    = Sym_Bit_Set{
			elem_str       = compact_ast_expr_text(src, e.elem, alloc),
			elem_expr      = e.elem,
			underlying_str = e.underlying != nil ? compact_ast_expr_text(src, e.underlying, alloc) : "",
		}

	case ^ast.Array_Type:
		sym.kind     = e.len == nil ? .Slice : .Fixed_Array
		sym.type_str = compact_ast_expr_text(src, expr, alloc)
		sym.value    = Sym_Container{
			elem_str  = compact_ast_expr_text(src, e.elem, alloc),
			elem_expr = e.elem,
			len_str   = e.len != nil ? compact_ast_expr_text(src, e.len, alloc) : "",
		}

	case ^ast.Dynamic_Array_Type:
		sym.kind     = .Dynamic_Array
		sym.type_str = compact_ast_expr_text(src, expr, alloc)
		sym.value    = Sym_Container{
			elem_str  = compact_ast_expr_text(src, e.elem, alloc),
			elem_expr = e.elem,
		}

	case ^ast.Fixed_Capacity_Dynamic_Array_Type:
		txt := compact_ast_expr_text(src, expr, alloc)
		sym.kind     = .Type_Alias
		sym.type_str = decl_type != nil ? compact_ast_expr_text(src, decl_type, alloc) : txt
		sym.value    = Sym_Basic{
			target_str  = txt,
			target_expr = expr,
		}

	case ^ast.Multi_Pointer_Type:
		sym.kind     = .Multi_Pointer
		sym.type_str = compact_ast_expr_text(src, expr, alloc)
		sym.value    = Sym_Container{
			elem_str  = compact_ast_expr_text(src, e.elem, alloc),
			elem_expr = e.elem,
		}

	case ^ast.Map_Type:
		sym.kind     = .Map
		sym.type_str = compact_ast_expr_text(src, expr, alloc)
		sym.value    = Sym_Container{
			key_str   = compact_ast_expr_text(src, e.key, alloc),
			key_expr  = e.key,
			elem_str  = compact_ast_expr_text(src, e.value, alloc),
			elem_expr = e.value,
		}

	case ^ast.Matrix_Type:
		sym.kind     = .Matrix
		sym.type_str = compact_ast_expr_text(src, expr, alloc)
		sym.value    = Sym_Container{
			rows_str  = compact_ast_expr_text(src, e.row_count, alloc),
			cols_str  = compact_ast_expr_text(src, e.column_count, alloc),
			elem_str  = compact_ast_expr_text(src, e.elem, alloc),
			elem_expr = e.elem,
		}

	case ^ast.Pointer_Type:
		// `#soa^T` is a 16-byte `{data, index}` fat pointer, not a bare 8-byte `^T` — keep as full type text.
		if e.tag != nil {
			txt := compact_ast_expr_text(src, expr, alloc)
			sym.kind     = .Type_Alias
			sym.type_str = decl_type != nil ? compact_ast_expr_text(src, decl_type, alloc) : txt
			sym.value    = Sym_Basic{
				target_str  = txt,
				target_expr = expr,
			}
			return
		}
		// Type alias to pointer: `Foo_Ptr :: ^Foo`
		// Keep `sym.type_str` as the bare pointed-to type so `format_symbol_type` prepends exact `pointer_depth` carets without `^^Foo` duplication!
		sym.pointer_depth += 1
		_populate_symbol_from_const_expr(sym, e.elem, decl_type, src, attr_strs, alloc)

	case ^ast.Tag_Expr:
		// Tagged type aliases such as `#row_major matrix[2, 3]f32`
		txt := compact_ast_expr_text(src, expr, alloc)
		sym.kind     = .Type_Alias
		sym.type_str = decl_type != nil ? compact_ast_expr_text(src, decl_type, alloc) : txt
		sym.value    = Sym_Basic{
			target_str  = txt,
			target_expr = expr,
		}

	case ^ast.Ident, ^ast.Selector_Expr, ^ast.Call_Expr:
		// Could be a type alias (`Vec3 :: [3]f32`, `Hot_Entity :: engine.Entity`),
		// a poly type instantiation (`Pool_F32 :: Pool(f32)`), or a constant!
		txt := compact_ast_expr_text(src, expr, alloc)
		sym.kind     = .Type_Alias
		sym.type_str = decl_type != nil ? compact_ast_expr_text(src, decl_type, alloc) : txt
		sym.value    = Sym_Basic{
			target_str  = txt,
			target_expr = expr,
		}

	case:
		// Literal / expression constant (`MAX_HP :: 250`, `PI :: 3.14`)
		sym.kind     = .Constant
		sym.type_str = decl_type != nil ? compact_ast_expr_text(src, decl_type, alloc) : ""
		sym.value    = Sym_Variable{
			type_expr   = decl_type,
			value_expr  = expr,
			const_value = compact_ast_expr_text(src, expr, alloc),
		}
	}
}

@(private = "file")
_build_sym_proc :: proc(
	pt:        ^ast.Proc_Type,
	src:       string,
	attr_strs: []string,
	alloc:     runtime.Allocator,
) -> Sym_Procedure {
	sp := Sym_Procedure{
		attributes = attr_strs,
		proc_type  = pt,
	}
	if pt == nil do return sp
	sp.is_generic   = pt.generic
	sp.is_diverging = pt.diverging

	if pt.params != nil {
		params := make([dynamic]Proc_Param_Sym, 0, len(pt.params.list), alloc)
		for fld in pt.params.list {
			if fld == nil do continue
			t_str := fld.type != nil ? compact_ast_expr_text(src, fld.type, alloc) : ""
			d_str := fld.default_value != nil ? compact_ast_expr_text(src, fld.default_value, alloc) : ""
			is_var := false
			if fld.type != nil {
				_, is_var = fld.type.derived_expr.(^ast.Ellipsis)
			}
			is_u := .Using in fld.flags
			if len(fld.names) == 0 {
				is_poly := strings.contains_rune(t_str, '$')
				if is_poly do sp.is_generic = true
				append(&params, Proc_Param_Sym{
					type_str    = t_str,
					type_expr   = fld.type,
					default_str = d_str,
					is_variadic = is_var,
					is_poly     = is_poly,
					is_using    = is_u,
				})
			} else {
				for nm in fld.names {
					n_txt := compact_ast_expr_text(src, nm, alloc)
					is_poly := strings.has_prefix(n_txt, "$") || strings.contains_rune(t_str, '$')
					if is_poly do sp.is_generic = true
					append(&params, Proc_Param_Sym{
						name        = n_txt,
						type_str    = t_str,
						type_expr   = fld.type,
						default_str = d_str,
						is_variadic = is_var,
						is_poly     = is_poly,
						is_using    = is_u,
					})
				}
			}
		}
		sp.params = params[:]
	}

	if pt.results != nil {
		res := make([dynamic]Proc_Param_Sym, 0, len(pt.results.list), alloc)
		for fld in pt.results.list {
			if fld == nil do continue
			t_str := fld.type != nil ? compact_ast_expr_text(src, fld.type, alloc) : ""
			if len(fld.names) == 0 {
				append(&res, Proc_Param_Sym{type_str = t_str, type_expr = fld.type})
			} else {
				for nm in fld.names {
					append(&res, Proc_Param_Sym{
						name      = compact_ast_expr_text(src, nm, alloc),
						type_str  = t_str,
						type_expr = fld.type,
					})
				}
			}
		}
		sp.results = res[:]
	}
	return sp
}

@(private = "file")
_build_sym_struct :: proc(st: ^ast.Struct_Type, src: string, alloc: runtime.Allocator) -> Sym_Struct {
	ss := Sym_Struct{
		align_str           = st.align != nil ? compact_ast_expr_text(src, st.align, alloc) : "",
		min_field_align_str = st.min_field_align != nil ? compact_ast_expr_text(src, st.min_field_align, alloc) : "",
		max_field_align_str = st.max_field_align != nil ? compact_ast_expr_text(src, st.max_field_align, alloc) : "",
		is_raw_union        = st.is_raw_union,
		is_packed           = st.is_packed,
	}
	if st.poly_params != nil {
		pnames := make([dynamic]string, 0, len(st.poly_params.list), alloc)
		pexprs := make([dynamic]^ast.Expr, 0, len(st.poly_params.list), alloc)
		for fld in st.poly_params.list {
			if fld == nil do continue
			for nm in fld.names {
				n_txt := strings.trim_prefix(compact_ast_expr_text(src, nm, alloc), "$")
				append(&pnames, n_txt)
				append(&pexprs, fld.type)
			}
		}
		ss.poly_names = pnames[:]
		ss.poly_exprs = pexprs[:]
	}
	if st.fields != nil {
		flds := make([dynamic]Struct_Field_Sym, 0, len(st.fields.list), alloc)
		for fld in st.fields.list {
			if fld == nil do continue
			t_str := fld.type != nil ? compact_ast_expr_text(src, fld.type, alloc) : ""
			d_str := fld.default_value != nil ? compact_ast_expr_text(src, fld.default_value, alloc) : ""
			doc := extract_comment_group_doc(fld.docs, alloc)
			if doc == "" && fld.comment != nil {
				doc = extract_comment_group_doc(fld.comment, alloc)
			}
			is_u := .Using in fld.flags
			for nm in fld.names {
				if nm == nil do continue
				n_txt := compact_ast_expr_text(src, nm, alloc)
				if n_txt == "" || n_txt == "_" do continue
				append(&flds, Struct_Field_Sym{
					name      = n_txt,
					type_str  = t_str,
					type_expr = fld.type,
					default_s = d_str,
					doc       = doc,
					is_using  = is_u,
					line      = max(nm.pos.line, 1),
					col       = max(nm.pos.column, 1),
					offset    = nm.pos.offset,
				})
			}
		}
		ss.fields = flds[:]
	}
	return ss
}

@(private = "file")
_build_sym_bit_field :: proc(bf: ^ast.Bit_Field_Type, src: string, alloc: runtime.Allocator) -> Sym_Bit_Field {
	sbf := Sym_Bit_Field{
		backing_str  = compact_ast_expr_text(src, bf.backing_type, alloc),
		backing_expr = bf.backing_type,
	}
	flds := make([dynamic]Struct_Field_Sym, 0, len(bf.fields), alloc)
	for fld in bf.fields {
		if fld == nil || fld.name == nil do continue
		n_txt := compact_ast_expr_text(src, fld.name, alloc)
		if n_txt == "" || n_txt == "_" do continue
		doc := extract_comment_group_doc(fld.docs, alloc)
		if doc == "" && fld.comments != nil {
			doc = extract_comment_group_doc(fld.comments, alloc)
		}
		append(&flds, Struct_Field_Sym{
			name      = n_txt,
			type_str  = compact_ast_expr_text(src, fld.type, alloc),
			type_expr = fld.type,
			bit_size  = compact_ast_expr_text(src, fld.bit_size, alloc),
			doc       = doc,
			line      = max(fld.name.pos.line, 1),
			col       = max(fld.name.pos.column, 1),
			offset    = fld.name.pos.offset,
		})
	}
	sbf.fields = flds[:]
	return sbf
}

@(private = "file")
_build_sym_enum :: proc(en: ^ast.Enum_Type, src: string, alloc: runtime.Allocator) -> Sym_Enum {
	se := Sym_Enum{
		base_type = en.base_type != nil ? compact_ast_expr_text(src, en.base_type, alloc) : "",
	}
	mems := make([dynamic]Enum_Member_Sym, 0, len(en.fields), alloc)
	for fld in en.fields {
		if fld == nil do continue
		#partial switch v in fld.derived_expr {
		case ^ast.Ident:
			append(&mems, Enum_Member_Sym{
				name   = strings.clone(v.name, alloc),
				line   = max(v.pos.line, 1),
				col    = max(v.pos.column, 1),
				offset = v.pos.offset,
			})
		case ^ast.Field_Value:
			if v.field == nil do continue
			n_txt := compact_ast_expr_text(src, v.field, alloc)
			v_txt := compact_ast_expr_text(src, v.value, alloc)
			append(&mems, Enum_Member_Sym{
				name      = n_txt,
				value_str = v_txt,
				line      = max(v.field.pos.line, 1),
				col       = max(v.field.pos.column, 1),
				offset    = v.field.pos.offset,
			})
		}
	}
	se.members = mems[:]
	return se
}

@(private = "file")
_build_sym_union :: proc(un: ^ast.Union_Type, src: string, alloc: runtime.Allocator) -> Sym_Union {
	su := Sym_Union{
		kind      = un.kind,
		align_str = un.align != nil ? compact_ast_expr_text(src, un.align, alloc) : "",
	}
	if un.poly_params != nil {
		pnames := make([dynamic]string, 0, len(un.poly_params.list), alloc)
		for fld in un.poly_params.list {
			if fld == nil do continue
			for nm in fld.names {
				append(&pnames, strings.trim_prefix(compact_ast_expr_text(src, nm, alloc), "$"))
			}
		}
		su.poly_names = pnames[:]
	}
	vars := make([dynamic]^ast.Expr, 0, len(un.variants), alloc)
	vstrs := make([dynamic]string, 0, len(un.variants), alloc)
	for v in un.variants {
		if v == nil do continue
		append(&vars, v)
		append(&vstrs, compact_ast_expr_text(src, v, alloc))
	}
	su.variants     = vars[:]
	su.variant_strs = vstrs[:]
	return su
}
