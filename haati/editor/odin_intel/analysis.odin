package odin_intel

// =============================================================================
// RECURSIVE AST TYPE RESOLVER, OVERLOADS & GENERICS (`analysis.odin`)
// =============================================================================
// OLS-parity + beyond recursive AST type engine with cycle protection (`depth <= 24`):
//   - Chained expressions: `a.b[i].c().d`
//   - Automatic pointer dereference (`^T` -> `T`) & cross-package `using` flattening
//   - Procedure group overload expansion & argument-count/type matching
//   - Parametric polymorphism (`$T`) substitution (`make([]Foo, n)`, `new(Foo)`, `Pool(T)`, `slice.first(arr)`)
//   - Multi-return unpacking (`v, ok := fn()`), `for v, k in container`, `x.(T)`, `cast`/`transmute`
//   - Expected-type inference (`resolve_expected_type`) at call args, assignments, comp-lits, returns, switches!

import "base:runtime"
import "core:fmt"
import "core:odin/ast"
import "core:path/filepath"
import "core:strings"
import "core:sync"

MAX_RESOLVE_DEPTH :: 24

Analysis_Context :: struct {
	doc:           ^Document,
	index:         ^Package_Index,
	semantics:     ^Semantics_Store,
	pctx:             Position_Context,
	locals:           map[string]Local_Binding,
	using_exprs:      [dynamic]Using_Expr_Entry, // Non-local `using` targets (`using My_Enum`, `using a.sub`)
	doc_top_syms:     map[string]^Symbol,
	doc_pkg:          ^Indexed_Package,
	cur_pkg_dir:      string,
	poly_map:         map[string]^Symbol, // Active `$T` -> concrete resolved symbol bindings
	retained_pkgs:    [dynamic]^Indexed_Package, // Ref-counted packages held alive for this analysis pass
	depth:            int,
	_resolving_using: bool,
	allocator:        runtime.Allocator,
}

@(private = "package")
_actx_retain_pkg :: proc(actx: ^Analysis_Context, pkg: ^Indexed_Package) -> ^Indexed_Package {
	if actx == nil || pkg == nil do return pkg
	for existing in actx.retained_pkgs {
		if existing == pkg {
			index_release_package(pkg) // Drop duplicate retain; actx already holds a ref
			return existing
		}
	}
	append(&actx.retained_pkgs, pkg)
	return pkg
}

@(private = "package")
_actx_get_package :: proc(actx: ^Analysis_Context, dir_path: string) -> ^Indexed_Package {
	if actx == nil || actx.index == nil || dir_path == "" do return nil
	pkg := index_acquire_package(actx.index, dir_path)
	if pkg == nil do return nil
	return _actx_retain_pkg(actx, pkg)
}

destroy_analysis_context :: proc(actx: ^Analysis_Context) {
	if actx == nil do return
	for pkg in actx.retained_pkgs {
		index_release_package(pkg)
	}
	clear(&actx.retained_pkgs)
	actx.doc_pkg = nil
}

make_analysis_context :: proc(
	doc:       ^Document,
	index:     ^Package_Index,
	semantics: ^Semantics_Store,
	offset:    int,
	hint:      Position_Hint = .Completion,
	allocator := context.temp_allocator,
) -> (actx: Analysis_Context, ok: bool) {
	if doc == nil do return {}, false
	pctx, pok := get_position_context(doc, offset, hint, allocator)
	if !pok do return {}, false

	cur_dir := ""
	if doc.path != "" {
		d := filepath.dir(doc.path)
		cur_dir = _norm_slash_clone(d, allocator)
	}

	env := index != nil ? &index.when_env : nil
	doc_top := collect_document_top_symbols(doc, env, allocator)
	u_exprs := make([dynamic]Using_Expr_Entry, 0, 4, allocator)
	var_locals := collect_locals_at(doc, &pctx, allocator, &u_exprs)

	retained := make([dynamic]^Indexed_Package, 0, 8, allocator)
	var_doc_pkg: ^Indexed_Package = nil
	if index != nil && cur_dir != "" {
		if p := index_acquire_package(index, cur_dir); p != nil {
			var_doc_pkg = p
			append(&retained, p)
		}
	}

	return Analysis_Context{
		doc           = doc,
		index         = index,
		semantics     = semantics,
		pctx          = pctx,
		locals        = var_locals,
		using_exprs   = u_exprs,
		doc_top_syms  = doc_top,
		doc_pkg       = var_doc_pkg,
		cur_pkg_dir   = cur_dir,
		poly_map      = make(map[string]^Symbol, 8, allocator),
		retained_pkgs = retained,
		depth         = 0,
		allocator     = allocator,
	}, true
}

@(private = "file")
_make_prim_sym :: proc(name: string, alloc: runtime.Allocator) -> ^Symbol {
	s := new(Symbol, alloc)
	s.name     = strings.clone(name, alloc)
	s.type_str = s.name
	s.kind     = .Basic
	s.flags    = {.Builtin}
	return s
}

is_odin_primitive_type :: proc(name: string) -> bool {
	switch name {
	case "bool", "b8", "b16", "b32", "b64",
	     "byte", "u8", "u16", "u32", "u64", "u128", "uint", "uintptr",
	     "i8", "i16", "i32", "i64", "i128", "int",
	     "u16le", "u32le", "u64le", "u128le", "u16be", "u32be", "u64be", "u128be",
	     "i16le", "i32le", "i64le", "i128le", "i16be", "i32be", "i64be", "i128be",
	     "f16", "f32", "f64", "f16le", "f32le", "f64le", "f16be", "f32be", "f64be",
	     "complex32", "complex64", "complex128",
	     "quaternion64", "quaternion128", "quaternion256",
	     "rune", "string", "cstring", "rawptr", "typeid", "any":
		return true
	}
	return false
}

// Clones a `^Symbol` shallowly into `alloc` so callers can tweak `pointer_depth` or `poly` without mutating indexed packages.
clone_symbol_shallow :: proc(s: ^Symbol, alloc: runtime.Allocator) -> ^Symbol {
	if s == nil do return nil
	out := new(Symbol, alloc)
	out^ = s^
	return out
}

// Finds an import declaration in `actx.doc` matching `alias` and resolves its `Indexed_Package`.
resolve_import_alias_pkg :: proc(actx: ^Analysis_Context, alias: string) -> (pkg: ^Indexed_Package, imp_path: string, ok: bool) {
	if actx == nil || actx.doc == nil || actx.index == nil || alias == "" do return nil, "", false
	for imp in actx.doc.imports {
		if imp.alias == alias {
			if dir, dok := index_resolve_import_dir(actx.index, imp.full_path, actx.cur_pkg_dir, actx.allocator); dok {
				p := _actx_get_package(actx, dir)
				if p != nil do return p, imp.full_path, true
			}
		}
	}
	return nil, "", false
}

// Resolves a bare identifier brought into scope via a `using` parameter (`proc(using a: ^Actor)`),
// `using` local declaration (`using a: Actor`), or `using` statement (`using a`, `using My_Enum`).
// Returns `using_off` (byte offset where the innermost matching `using` took effect) so callers can
// compare shadowing order against outer/inner local declarations cleanly.
resolve_using_member :: proc(
	actx: ^Analysis_Context,
	name: string,
) -> (member: ^Symbol, owner_name: string, owner_pkg: string, owner_sym: ^Symbol, using_off: int, ok: bool) {
	if actx == nil || name == "" || actx._resolving_using || actx.depth >= MAX_RESOLVE_DEPTH {
		return nil, "", "", nil, 0, false
	}
	actx._resolving_using = true
	defer actx._resolving_using = false

	best_off := -1
	for _, loc in actx.locals {
		if !loc.is_using do continue
		recv, rok := _resolve_local_binding_type(actx, loc)
		if !rok || recv == nil do continue
		if m, own_n, own_p, mok := resolve_member_with_owner(actx, recv, name); mok && m != nil {
			uoff := loc.using_offset > 0 ? loc.using_offset : loc.offset
			if uoff >= best_off {
				member     = m
				owner_name = own_n
				owner_pkg  = own_p
				owner_sym  = unwrap_type_alias(actx, recv)
				using_off  = uoff
				best_off   = uoff
				ok         = true
			}
		}
	}
	for ue in actx.using_exprs {
		if ue.expr == nil do continue
		recv, rok := resolve_expr_type(actx, ue.expr)
		if !rok || recv == nil do continue
		if m, own_n, own_p, mok := resolve_member_with_owner(actx, recv, name); mok && m != nil {
			if ue.offset >= best_off {
				member     = m
				owner_name = own_n
				owner_pkg  = own_p
				owner_sym  = unwrap_type_alias(actx, recv)
				using_off  = ue.offset
				best_off   = ue.offset
				ok         = true
			}
		}
	}
	return member, owner_name, owner_pkg, owner_sym, using_off, ok
}

// Looks up an identifier in lexical scope:
//   poly_map ($T) -> locals -> `using` members -> current doc top decls -> sibling package decls ->
//   import aliases (as Sym_Package) -> `using import` packages -> builtins -> primitives.
resolve_ident_symbol :: proc(actx: ^Analysis_Context, name: string, pkg_dir_override: string = "") -> (^Symbol, bool) {
	if actx == nil || name == "" || actx.depth > MAX_RESOLVE_DEPTH do return nil, false
	actx.depth += 1
	defer actx.depth -= 1

	// 0. Active polymorphic type parameter (`$T`)
	if ps, has_p := actx.poly_map[name]; has_p && ps != nil {
		return ps, true
	}

	// If resolving inside an external package's AST (e.g. a field type from another package),
	// look inside that package first before falling back to builtins/primitives!
	if pkg_dir_override != "" && canonical_path_key(pkg_dir_override, context.temp_allocator) != canonical_path_key(actx.cur_pkg_dir, context.temp_allocator) {
		if actx.index != nil {
			if ext_pkg := _actx_get_package(actx, pkg_dir_override); ext_pkg != nil {
				if sym, ok := package_lookup_symbol(ext_pkg, name, true, ""); ok {
					return sym, true
				}
			}
			if actx.index.builtins_pkg != nil {
				if sym, ok := package_lookup_symbol(actx.index.builtins_pkg, name, true, ""); ok {
					return sym, true
				}
			}
		}
		if is_odin_primitive_type(name) {
			return _make_prim_sym(name, actx.allocator), true
		}
		return nil, false
	}

	// 1. Lexical local bindings & `using`-exposed members (innermost offset wins!)
	loc, has_l := actx.locals[name]
	if umem, _, _, _, u_off, uok := resolve_using_member(actx, name); uok && umem != nil {
		if !has_l || u_off > loc.offset {
			return umem, true
		}
	}
	if has_l {
		return _resolve_local_binding_type(actx, loc)
	}

	// 2. Live unsaved current document top-level symbols
	if sym, has_d := actx.doc_top_syms[name]; has_d && sym != nil {
		return sym, true
	}

	// 3. Same-directory sibling package symbols
	if actx.doc_pkg != nil {
		if sym, ok := package_lookup_symbol(actx.doc_pkg, name, true, actx.doc != nil ? actx.doc.path : ""); ok {
			return sym, true
		}
	}

	// 4. Import aliases (`hot`, `hapi`, `fmt`, `math`, ...)
	if actx.doc != nil {
		for imp in actx.doc.imports {
			if imp.alias == name {
				dir := ""
				if actx.index != nil {
					dir, _ = index_resolve_import_dir(actx.index, imp.full_path, actx.cur_pkg_dir, actx.allocator)
				}
				ps := new(Symbol, actx.allocator)
				ps.name     = imp.alias
				ps.kind     = .Package
				ps.pkg_dir  = dir
				ps.type_str = fmt.aprintf("package %s", imp.full_path, allocator = actx.allocator)
				ps.value    = Sym_Package{dir_path = dir, import_path = imp.full_path}
				return ps, true
			}
		}
		// 4b. `using import` packages
		if actx.index != nil {
			for imp in actx.doc.imports {
				if !imp.is_using do continue
				if dir, dok := index_resolve_import_dir(actx.index, imp.full_path, actx.cur_pkg_dir, context.temp_allocator); dok {
					if upkg := _actx_get_package(actx, dir); upkg != nil {
						if sym, ok := package_lookup_symbol(upkg, name, false, ""); ok {
							return sym, true
						}
					}
				}
			}
		}
	}

	// 5. Odin builtins (`len`, `cap`, `append`, `make`, `new`, `ODIN_OS`, ...)
	if actx.index != nil && actx.index.builtins_pkg != nil {
		if sym, ok := package_lookup_symbol(actx.index.builtins_pkg, name, true, ""); ok {
			return sym, true
		}
	}

	// 6. Odin primitives
	if is_odin_primitive_type(name) {
		return _make_prim_sym(name, actx.allocator), true
	}
	if name == "true" || name == "false" {
		return _make_prim_sym("bool", actx.allocator), true
	}
	if name == "context" {
		if actx.index != nil {
			if rt_dir, ok_rt := index_resolve_import_dir(actx.index, "base:runtime", actx.cur_pkg_dir, context.temp_allocator); ok_rt {
				if rt_pkg := _actx_get_package(actx, rt_dir); rt_pkg != nil {
					if cs, ok_c := package_lookup_symbol(rt_pkg, "Context", false, ""); ok_c {
						return cs, true
					}
				}
			}
		}
		return _make_prim_sym("runtime.Context", actx.allocator), true
	}
	return nil, false
}

@(private = "file")
_apply_by_ptr :: proc(actx: ^Analysis_Context, sym: ^Symbol, ok: bool, by_ptr: bool) -> (^Symbol, bool) {
	if !ok || sym == nil || !by_ptr do return sym, ok
	out := clone_symbol_shallow(sym, actx.allocator)
	out.pointer_depth += 1
	return out, true
}

@(private = "file")
_resolve_local_binding_type :: proc(actx: ^Analysis_Context, loc: Local_Binding) -> (^Symbol, bool) {
	if loc.type_expr != nil {
		sym, ok := resolve_type_expr(actx, loc.type_expr)
		return _apply_by_ptr(actx, sym, ok, loc.is_by_ptr)
	}
	if loc.is_range_val && loc.value_expr != nil {
		// Handle numeric range expressions: `for i in 0..<n` and `for i in 0..=n`
		if be, is_be := loc.value_expr.derived_expr.(^ast.Binary_Expr); is_be && (be.op.kind == .Range_Half || be.op.kind == .Range_Full) {
			if lt, lok := resolve_expr_type(actx, be.left); lok && lt != nil {
				return _apply_by_ptr(actx, lt, true, loc.is_by_ptr)
			}
			return _apply_by_ptr(actx, _make_prim_sym("int", actx.allocator), true, loc.is_by_ptr)
		}
		if cont, ok := resolve_expr_type(actx, loc.value_expr); ok && cont != nil {
			base_c := unwrap_type_alias(actx, cont)
			if base_c != nil && base_c.type_str == "string" {
				// In Odin, `for ch in str` iterates UTF-8 `rune`s (whereas `str[i]` is `u8`).
				return _apply_by_ptr(actx, _make_prim_sym("rune", actx.allocator), true, loc.is_by_ptr)
			}
			if base_c != nil && base_c.kind == .Map {
				if cv, is_c := base_c.value.(Sym_Container); is_c && cv.key_expr != nil {
					sym, sok := resolve_type_expr(actx, cv.key_expr, base_c.pkg_dir)
					return _apply_by_ptr(actx, sym, sok, loc.is_by_ptr)
				}
			}
			es, eok := _container_element_type(actx, cont)
			return _apply_by_ptr(actx, es, eok, loc.is_by_ptr)
		}
	}
	if loc.is_range_key && loc.value_expr != nil {
		if cont, ok := resolve_expr_type(actx, loc.value_expr); ok && cont != nil {
			base_c := unwrap_type_alias(actx, cont)
			if base_c != nil && base_c.kind == .Map {
				es, eok := _container_element_type(actx, base_c)
				return _apply_by_ptr(actx, es, eok, loc.is_by_ptr)
			}
			return _apply_by_ptr(actx, _make_prim_sym("int", actx.allocator), true, loc.is_by_ptr)
		}
	}
	if loc.value_expr != nil {
		sym, ok := resolve_expr_type(actx, loc.value_expr, loc.rhs_index)
		return _apply_by_ptr(actx, sym, ok, loc.is_by_ptr)
	}
	return nil, false
}

// Follows type aliases (`Hot_Entity :: engine.Entity`, `Vec3 :: [3]f32`) to the underlying concrete Symbol
// while preserving pointer_depth and respecting cycle guards.
unwrap_type_alias :: proc(actx: ^Analysis_Context, sym: ^Symbol) -> ^Symbol {
	if sym == nil || actx == nil do return sym
	cur := sym
	extra_ptr := 0
	for step := 0; step < 10; step += 1 {
		if cur == nil do break
		if cur.kind == .Type_Alias {
			if sb, is_b := cur.value.(Sym_Basic); is_b && sb.target_expr != nil {
				extra_ptr += cur.pointer_depth
				if next, ok := resolve_type_expr(actx, sb.target_expr, cur.pkg_dir); ok && next != nil && next != cur {
					cur = next
					continue
				}
			}
		}
		if cur.kind == .Variable || cur.kind == .Constant {
			if sv, is_v := cur.value.(Sym_Variable); is_v {
				if sv.type_expr != nil {
					if next, ok := resolve_type_expr(actx, sv.type_expr, cur.pkg_dir); ok && next != nil && next != cur {
						cur = next
						continue
					}
				}
				if sv.value_expr != nil {
					if next, ok := resolve_expr_type(actx, sv.value_expr, sv.rhs_index, cur.pkg_dir); ok && next != nil && next != cur {
						cur = next
						continue
					}
				}
			}
		}
		break
	}
	if cur != nil && extra_ptr > 0 {
		out := clone_symbol_shallow(cur, actx.allocator)
		out.pointer_depth += extra_ptr
		return out
	}
	return cur
}

// Resolves a type expression AST node (`^State`, `hot.Hot_Entity`, `[]Foo`, `map[string]^Node`, `Pool(f32)`, `proc(x: int) -> bool`).
resolve_type_expr :: proc(actx: ^Analysis_Context, expr: ^ast.Expr, pkg_dir_override: string = "") -> (^Symbol, bool) {
	if actx == nil || expr == nil || actx.depth > MAX_RESOLVE_DEPTH do return nil, false
	actx.depth += 1
	defer actx.depth -= 1

	#partial switch e in expr.derived_expr {
	case ^ast.Paren_Expr:
		return resolve_type_expr(actx, e.expr, pkg_dir_override)

	case ^ast.Pointer_Type:
		if inner, ok := resolve_type_expr(actx, e.elem, pkg_dir_override); ok && inner != nil {
			out := clone_symbol_shallow(inner, actx.allocator)
			out.pointer_depth += 1
			return out, true
		}

	case ^ast.Unary_Expr:
		if e.op.kind == .Pointer && e.expr != nil {
			if inner, ok := resolve_type_expr(actx, e.expr, pkg_dir_override); ok && inner != nil {
				out := clone_symbol_shallow(inner, actx.allocator)
				out.pointer_depth += 1
				return out, true
			}
		}

	case ^ast.Ident:
		if sym, ok := resolve_ident_symbol(actx, e.name, pkg_dir_override); ok {
			return unwrap_type_alias(actx, sym), true
		}

	case ^ast.Poly_Type:
		if e.type != nil {
			if ps, has := actx.poly_map[e.type.name]; has && ps != nil {
				return ps, true
			}
			if e.specialization != nil {
				return resolve_type_expr(actx, e.specialization, pkg_dir_override)
			}
			s := new(Symbol, actx.allocator)
			s.name     = e.type.name
			s.type_str = fmt.aprintf("$%s", e.type.name, allocator = actx.allocator)
			s.kind     = .Generic_Param
			return s, true
		}

	case ^ast.Selector_Expr:
		// e.g. `hot.Hot_Entity`, `engine.Transform`
		if e.expr != nil && e.field != nil {
			if x_id, is_id := e.expr.derived_expr.(^ast.Ident); is_id {
			// Try import alias in active doc first
			if pkg, _, pok := resolve_import_alias_pkg(actx, x_id.name); pok {
				if sym, sok := package_lookup_symbol(pkg, e.field.name, false, ""); sok {
					return unwrap_type_alias(actx, sym), true
				}
			}
			// Fallback: if resolving inside an external package, match collection subpackage or same name
			if actx.index != nil {
				// Search loaded packages whose pkg_name == x_id.name
				sync_pkg := _find_loaded_pkg_by_name(actx, x_id.name)
				if sync_pkg != nil {
					if sym, sok := package_lookup_symbol(sync_pkg, e.field.name, false, ""); sok {
						return unwrap_type_alias(actx, sym), true
					}
				}
			}
		}
		}

	case ^ast.Array_Type:
		src := _src_for_node(actx, e, pkg_dir_override)
		s := new(Symbol, actx.allocator)
		s.kind     = e.len == nil ? .Slice : .Fixed_Array
		s.pkg_dir  = pkg_dir_override != "" ? pkg_dir_override : actx.cur_pkg_dir
		s.type_str = compact_ast_expr_text(src, e, actx.allocator)
		s.value    = Sym_Container{
			elem_str  = compact_ast_expr_text(src, e.elem, actx.allocator),
			elem_expr = e.elem,
			len_str   = e.len != nil ? compact_ast_expr_text(src, e.len, actx.allocator) : "",
		}
		return s, true

	case ^ast.Dynamic_Array_Type:
		src := _src_for_node(actx, e, pkg_dir_override)
		s := new(Symbol, actx.allocator)
		s.kind     = .Dynamic_Array
		s.pkg_dir  = pkg_dir_override != "" ? pkg_dir_override : actx.cur_pkg_dir
		s.type_str = compact_ast_expr_text(src, e, actx.allocator)
		s.value    = Sym_Container{
			elem_str  = compact_ast_expr_text(src, e.elem, actx.allocator),
			elem_expr = e.elem,
		}
		return s, true

	case ^ast.Multi_Pointer_Type:
		src := _src_for_node(actx, e, pkg_dir_override)
		s := new(Symbol, actx.allocator)
		s.kind     = .Multi_Pointer
		s.pkg_dir  = pkg_dir_override != "" ? pkg_dir_override : actx.cur_pkg_dir
		s.type_str = compact_ast_expr_text(src, e, actx.allocator)
		s.value    = Sym_Container{
			elem_str  = compact_ast_expr_text(src, e.elem, actx.allocator),
			elem_expr = e.elem,
		}
		return s, true

	case ^ast.Map_Type:
		src := _src_for_node(actx, e, pkg_dir_override)
		s := new(Symbol, actx.allocator)
		s.kind     = .Map
		s.pkg_dir  = pkg_dir_override != "" ? pkg_dir_override : actx.cur_pkg_dir
		s.type_str = compact_ast_expr_text(src, e, actx.allocator)
		s.value    = Sym_Container{
			key_str   = compact_ast_expr_text(src, e.key, actx.allocator),
			key_expr  = e.key,
			elem_str  = compact_ast_expr_text(src, e.value, actx.allocator),
			elem_expr = e.value,
		}
		return s, true

	case ^ast.Matrix_Type:
		src := _src_for_node(actx, e, pkg_dir_override)
		s := new(Symbol, actx.allocator)
		s.kind     = .Matrix
		s.pkg_dir  = pkg_dir_override != "" ? pkg_dir_override : actx.cur_pkg_dir
		s.type_str = compact_ast_expr_text(src, e, actx.allocator)
		s.value    = Sym_Container{
			rows_str  = compact_ast_expr_text(src, e.row_count, actx.allocator),
			cols_str  = compact_ast_expr_text(src, e.column_count, actx.allocator),
			elem_str  = compact_ast_expr_text(src, e.elem, actx.allocator),
			elem_expr = e.elem,
		}
		return s, true

	case ^ast.Bit_Set_Type:
		src := _src_for_node(actx, e, pkg_dir_override)
		s := new(Symbol, actx.allocator)
		s.kind     = .Bit_Set
		s.pkg_dir  = pkg_dir_override != "" ? pkg_dir_override : actx.cur_pkg_dir
		s.type_str = compact_ast_expr_text(src, e, actx.allocator)
		s.value    = Sym_Bit_Set{
			elem_str       = compact_ast_expr_text(src, e.elem, actx.allocator),
			elem_expr      = e.elem,
			underlying_str = e.underlying != nil ? compact_ast_expr_text(src, e.underlying, actx.allocator) : "",
		}
		return s, true

	case ^ast.Proc_Type:
		src := _src_for_node(actx, e, pkg_dir_override)
		sp := _build_sym_proc_inline(e, src, actx.allocator)
		s := new(Symbol, actx.allocator)
		s.kind     = .Procedure
		s.sig_str  = format_proc_sig(sp, actx.allocator)
		s.type_str = s.sig_str
		s.value    = sp
		return s, true

	case ^ast.Call_Expr:
		// Polymorphic struct / union instantiation: `Pool(Enemy)` or `Maybe(^Node)`
		// Attach `$T` bindings directly to the returned shallow-cloned Symbol so they never leak globally!
		if base_sym, bok := resolve_type_expr(actx, e.expr, pkg_dir_override); bok && base_sym != nil {
			if ss, is_st := base_sym.value.(Sym_Struct); is_st && len(ss.poly_names) > 0 {
				out := clone_symbol_shallow(base_sym, actx.allocator)
				pm := make(map[string]^Symbol, len(ss.poly_names), actx.allocator)
				for pn, pi in ss.poly_names {
					if pi < len(e.args) {
						if arg_t, aok := resolve_type_expr(actx, e.args[pi], pkg_dir_override); aok {
							pm[pn] = arg_t
						}
					}
				}
				out.poly_bindings = pm
				return out, true
			}
			if su, is_un := base_sym.value.(Sym_Union); is_un && len(su.poly_names) > 0 {
				out := clone_symbol_shallow(base_sym, actx.allocator)
				pm := make(map[string]^Symbol, len(su.poly_names), actx.allocator)
				for pn, pi in su.poly_names {
					if pi < len(e.args) {
						if arg_t, aok := resolve_type_expr(actx, e.args[pi], pkg_dir_override); aok {
							pm[pn] = arg_t
						}
					}
				}
				out.poly_bindings = pm
				return out, true
			}
			return base_sym, true
		}

	case ^ast.Ellipsis:
		if e.expr != nil {
			if elem, ok := resolve_type_expr(actx, e.expr, pkg_dir_override); ok {
				s := new(Symbol, actx.allocator)
				s.kind     = .Slice
				s.type_str = fmt.aprintf("[]%s", format_symbol_type(elem^, context.temp_allocator), allocator = actx.allocator)
				s.value    = Sym_Container{elem_str = elem.type_str, elem_expr = e.expr}
				return s, true
			}
		}

	case ^ast.Distinct_Type:
		if inner, ok := resolve_type_expr(actx, e.type, pkg_dir_override); ok {
			out := clone_symbol_shallow(inner, actx.allocator)
			out.flags += {.Distinct}
			return out, true
		}

	case ^ast.Struct_Type:
		src := _src_for_node(actx, e, pkg_dir_override)
		s := new(Symbol, actx.allocator)
		s.kind     = .Struct
		s.pkg_dir  = pkg_dir_override != "" ? pkg_dir_override : actx.cur_pkg_dir
		s.type_str = "struct"
		s.value    = _build_sym_struct_inline(e, src, actx.allocator)
		return s, true

	case ^ast.Enum_Type:
		src := _src_for_node(actx, e, pkg_dir_override)
		s := new(Symbol, actx.allocator)
		s.kind     = .Enum
		s.pkg_dir  = pkg_dir_override != "" ? pkg_dir_override : actx.cur_pkg_dir
		s.type_str = "enum"
		s.value    = _build_sym_enum_inline(e, src, actx.allocator)
		return s, true
	}
	return nil, false
}

// Recursively resolves the value type of ANY Odin expression (`a.b[i].c().d`, `make([]Foo, n)`, `cast(^Bar) p`, etc.).
resolve_expr_type :: proc(
	actx:             ^Analysis_Context,
	expr:             ^ast.Expr,
	rhs_index:        int = 0,
	pkg_dir_override: string = "",
) -> (^Symbol, bool) {
	if actx == nil || expr == nil || actx.depth > MAX_RESOLVE_DEPTH do return nil, false
	actx.depth += 1
	defer actx.depth -= 1

	#partial switch e in expr.derived_expr {
	case ^ast.Paren_Expr:
		return resolve_expr_type(actx, e.expr, rhs_index, pkg_dir_override)

	case ^ast.Ident:
		sym, ok := resolve_ident_symbol(actx, e.name, pkg_dir_override)
		if !ok || sym == nil do return nil, false
		return unwrap_type_alias(actx, sym), true

	case ^ast.Basic_Lit:
		#partial switch e.tok.kind {
		case .Integer: return _make_prim_sym("int", actx.allocator), true
		case .Float:   return _make_prim_sym("f64", actx.allocator), true
		case .String:  return _make_prim_sym("string", actx.allocator), true
		case .Rune:    return _make_prim_sym("rune", actx.allocator), true
		case .Imag:    return _make_prim_sym("complex128", actx.allocator), true
		}

	case ^ast.Unary_Expr:
		#partial switch e.op.kind {
		case .And:
			if inner, ok := resolve_expr_type(actx, e.expr, 0, pkg_dir_override); ok && inner != nil {
				out := clone_symbol_shallow(inner, actx.allocator)
				out.pointer_depth += 1
				return out, true
			}
		case .Not:
			return _make_prim_sym("bool", actx.allocator), true
		case .Pointer:
			return resolve_type_expr(actx, e, pkg_dir_override)
		case:
			return resolve_expr_type(actx, e.expr, 0, pkg_dir_override)
		}

	case ^ast.Deref_Expr:
		if inner, ok := resolve_expr_type(actx, e.expr, 0, pkg_dir_override); ok && inner != nil {
			out := clone_symbol_shallow(inner, actx.allocator)
			if out.pointer_depth > 0 do out.pointer_depth -= 1
			return out, true
		}

	case ^ast.Binary_Expr:
		#partial switch e.op.kind {
		case .Cmp_Eq, .Not_Eq, .Lt, .Lt_Eq, .Gt, .Gt_Eq, .Cmp_And, .Cmp_Or, .In, .Not_In:
			return _make_prim_sym("bool", actx.allocator), true
		case:
			if lt, ok := resolve_expr_type(actx, e.left, 0, pkg_dir_override); ok do return lt, true
			return resolve_expr_type(actx, e.right, 0, pkg_dir_override)
		}

	case ^ast.Selector_Expr:
		if e.field == nil do return nil, false
		recv, rok := resolve_expr_type(actx, e.expr, 0, pkg_dir_override)
		if !rok || recv == nil do return nil, false
		return resolve_member_on_symbol(actx, recv, e.field.name)

	case ^ast.Selector_Call_Expr:
		if e.call != nil {
			return resolve_expr_type(actx, e.call, rhs_index, pkg_dir_override)
		}

	case ^ast.Index_Expr:
		cont, cok := resolve_expr_type(actx, e.expr, 0, pkg_dir_override)
		if !cok || cont == nil do return nil, false
		if cont.kind == .Map && rhs_index == 1 {
			return _make_prim_sym("bool", actx.allocator), true
		}
		return _container_element_type(actx, cont)

	case ^ast.Slice_Expr:
		cont, cok := resolve_expr_type(actx, e.expr, 0, pkg_dir_override)
		if !cok || cont == nil do return nil, false
		if cont.type_str == "string" do return _make_prim_sym("string", actx.allocator), true
		if elem, eok := _container_element_type(actx, cont); eok && elem != nil {
			s := new(Symbol, actx.allocator)
			s.kind     = .Slice
			s.pkg_dir  = elem.pkg_dir
			s.type_str = fmt.aprintf("[]%s", format_symbol_type(elem^, context.temp_allocator), allocator = actx.allocator)
			if cv, is_c := cont.value.(Sym_Container); is_c {
				s.value = Sym_Container{elem_str = cv.elem_str, elem_expr = cv.elem_expr}
			}
			return s, true
		}

	case ^ast.Type_Cast:
		return resolve_type_expr(actx, e.type, pkg_dir_override)

	case ^ast.Auto_Cast:
		return resolve_expected_type(actx)

	case ^ast.Type_Assertion:
		if rhs_index == 1 {
			return _make_prim_sym("bool", actx.allocator), true
		}
		return resolve_type_expr(actx, e.type, pkg_dir_override)

	case ^ast.Comp_Lit:
		if e.type != nil {
			return resolve_type_expr(actx, e.type, pkg_dir_override)
		}

	case ^ast.Ternary_If_Expr:
		if lt, ok := resolve_expr_type(actx, e.x, rhs_index, pkg_dir_override); ok do return lt, true
		return resolve_expr_type(actx, e.y, rhs_index, pkg_dir_override)

	case ^ast.Or_Else_Expr:
		if lt, ok := resolve_expr_type(actx, e.x, 0, pkg_dir_override); ok do return lt, true
		return resolve_expr_type(actx, e.y, 0, pkg_dir_override)

	case ^ast.Or_Return_Expr:
		return resolve_expr_type(actx, e.expr, rhs_index, pkg_dir_override)

	case ^ast.Proc_Lit:
		src := _src_for_node(actx, e, pkg_dir_override)
		sp := _build_sym_proc_inline(e.type, src, actx.allocator)
		s := new(Symbol, actx.allocator)
		s.kind     = .Procedure
		s.sig_str  = format_proc_sig(sp, actx.allocator)
		s.type_str = s.sig_str
		s.value    = sp
		return s, true

	case ^ast.Call_Expr:
		return _resolve_call_return_type(actx, e, rhs_index, pkg_dir_override)
	}
	return nil, false
}

// Resolves member `.field_name` on ANY resolved symbol (package, struct with auto-deref + recursive `using`,
// bit_field, enum, vector/fixed-array swizzles `.x/.xy/.rgb/.rgba`, etc.).
resolve_member_on_symbol :: proc(actx: ^Analysis_Context, recv: ^Symbol, field_name: string) -> (^Symbol, bool) {
	if actx == nil || recv == nil || field_name == "" || actx.depth > MAX_RESOLVE_DEPTH do return nil, false
	actx.depth += 1
	defer actx.depth -= 1

	base := unwrap_type_alias(actx, recv)
	if base == nil do return nil, false

	// 1. Package selector (`hot.bind_input`, `fmt.println`, `math.sin`)
	if sp, is_pkg := base.value.(Sym_Package); is_pkg {
		if actx.index != nil && sp.dir_path != "" {
			if pkg := _actx_get_package(actx, sp.dir_path); pkg != nil {
				same_p := canonical_path_key(sp.dir_path, context.temp_allocator) == canonical_path_key(actx.cur_pkg_dir, context.temp_allocator)
				if sym, ok := package_lookup_symbol(pkg, field_name, same_p, ""); ok {
					return sym, true
				}
			}
		}
		return nil, false
	}

	// 2. Struct selector (automatic pointer deref + recursive cross-package `using` flattening!)
	if _, is_st := base.value.(Sym_Struct); is_st {
		// Push scoped `$T` bindings from instantiated poly structs (`Pool(Enemy).items`) and restore on exit!
		saved_poly := actx.poly_map
		if len(base.poly_bindings) > 0 {
			scoped := make(map[string]^Symbol, len(saved_poly) + len(base.poly_bindings), context.temp_allocator)
			for k, v in saved_poly do scoped[k] = v
			for k, v in base.poly_bindings do scoped[k] = v
			actx.poly_map = scoped
		}
		defer actx.poly_map = saved_poly

		flds := collect_struct_fields_flattened(actx, base)
		for f in flds {
			if f.field.name == field_name {
				if f.field.type_expr != nil {
					if t, tok := resolve_type_expr(actx, f.field.type_expr, f.owner_pkg_dir); tok {
						return t, true
					}
				}
				return _make_prim_sym(f.field.type_str, actx.allocator), true
			}
		}
		return nil, false
	}

	// 3. Bit_Field selector
	if bf, is_bf := base.value.(Sym_Bit_Field); is_bf {
		for f in bf.fields {
			if f.name == field_name {
				if f.type_expr != nil {
					if t, tok := resolve_type_expr(actx, f.type_expr, base.pkg_dir); tok do return t, true
				}
				return _make_prim_sym(f.type_str, actx.allocator), true
			}
		}
		return nil, false
	}

	// 4. Enum member selector (`MyEnum.Variant`)
	if en, is_en := base.value.(Sym_Enum); is_en {
		for m in en.members {
			if m.name == field_name {
				return base, true
			}
		}
		return nil, false
	}

	// 5. Fixed-size array / vector swizzle (`.x`, `.xy`, `.rgb`, `.rgba`)
	if base.kind == .Fixed_Array {
		if cv, is_c := base.value.(Sym_Container); is_c {
			if _is_valid_vec_swizzle(field_name) {
				elem_sym, eok := _container_element_type(actx, base)
				if len(field_name) == 1 {
					if eok && elem_sym != nil do return elem_sym, true
					return _make_prim_sym(cv.elem_str, actx.allocator), true
				}
				sw := new(Symbol, actx.allocator)
				sw.kind     = .Fixed_Array
				sw.type_str = fmt.aprintf("[%d]%s", len(field_name), cv.elem_str, allocator = actx.allocator)
				sw.value    = Sym_Container{
					elem_str  = cv.elem_str,
					elem_expr = cv.elem_expr,
					len_str   = fmt.aprintf("%d", len(field_name), allocator = actx.allocator),
				}
				return sw, true
			}
		}
	}
	return nil, false
}

Flattened_Field :: struct {
	field:           Struct_Field_Sym,
	owner_type_name: string,
	owner_pkg_dir:   string,
	from_using:      bool,
}

// Recursively collects all fields of a struct including cross-package `using` embedded fields (cycle-safe!).
collect_struct_fields_flattened :: proc(actx: ^Analysis_Context, sym: ^Symbol) -> []Flattened_Field {
	out := make([dynamic]Flattened_Field, 0, 16, actx.allocator)
	seen_types := make(map[string]bool, 8, context.temp_allocator)
	seen_names := make(map[string]bool, 16, context.temp_allocator)
	_flatten_struct_rec(actx, sym, false, &out, &seen_types, &seen_names, 0)
	return out[:]
}

@(private = "file")
_flatten_struct_rec :: proc(
	actx:       ^Analysis_Context,
	sym:        ^Symbol,
	from_using: bool,
	out:        ^[dynamic]Flattened_Field,
	seen_types: ^map[string]bool,
	seen_names: ^map[string]bool,
	depth:      int,
) {
	if sym == nil || depth > 8 do return
	base := unwrap_type_alias(actx, sym)
	if base == nil do return
	tkey := fmt.tprintf("%s::%s", base.pkg_dir, base.name)
	if base.name != "" {
		if seen_types^[tkey] do return
		seen_types^[tkey] = true
	}

	if ss, is_st := base.value.(Sym_Struct); is_st {
		for fld in ss.fields {
			if !seen_names^[fld.name] {
				seen_names^[fld.name] = true
				append(out, Flattened_Field{field = fld, owner_type_name = base.name, owner_pkg_dir = base.pkg_dir, from_using = from_using})
			}
			if fld.is_using && fld.type_expr != nil {
				if sub_sym, ok := resolve_type_expr(actx, fld.type_expr, base.pkg_dir); ok && sub_sym != nil {
					_flatten_struct_rec(actx, sub_sym, true, out, seen_types, seen_names, depth + 1)
				}
			}
		}
	} else if bf, is_bf := base.value.(Sym_Bit_Field); is_bf {
		for fld in bf.fields {
			if !seen_names^[fld.name] {
				seen_names^[fld.name] = true
				append(out, Flattened_Field{field = fld, owner_type_name = base.name, owner_pkg_dir = base.pkg_dir, from_using = from_using})
			}
		}
	}
}

// Resolves a member on `recv` AND returns its true declaring owner type/package (following `using` embedded structs).
resolve_member_with_owner :: proc(actx: ^Analysis_Context, recv: ^Symbol, field_name: string) -> (mem: ^Symbol, owner_name: string, owner_pkg_dir: string, ok: bool) {
	if actx == nil || recv == nil || field_name == "" do return nil, "", "", false
	base := unwrap_type_alias(actx, recv)
	if base == nil do return nil, "", "", false
	if _, is_st := base.value.(Sym_Struct); is_st {
		flds := collect_struct_fields_flattened(actx, base)
		for f in flds {
			if f.field.name == field_name {
				t_sym, _ := resolve_member_on_symbol(actx, base, field_name)
				return t_sym, f.owner_type_name, f.owner_pkg_dir, true
			}
		}
		return nil, "", "", false
	}
	if m, mok := resolve_member_on_symbol(actx, base, field_name); mok {
		return m, base.name, base.pkg_dir, true
	}
	return nil, "", "", false
}

// Expands a `Sym_Procedure_Group` into ALL its resolved concrete `^Symbol` procedure members!
expand_proc_group_overloads :: proc(actx: ^Analysis_Context, sym: ^Symbol) -> []^Symbol {
	out := make([dynamic]^Symbol, 0, 8, actx.allocator)
	if actx == nil || sym == nil do return out[:]
	seen := make(map[string]bool, 8, context.temp_allocator)
	_expand_proc_group_rec(actx, sym, &out, &seen, 0)
	return out[:]
}

@(private = "file")
_expand_proc_group_rec :: proc(
	actx:  ^Analysis_Context,
	sym:   ^Symbol,
	out:   ^[dynamic]^Symbol,
	seen:  ^map[string]bool,
	depth: int,
) {
	if sym == nil || depth > 6 do return
	if sym.kind == .Procedure {
		k := fmt.tprintf("%s::%s::%s", sym.pkg_dir, sym.name, sym.sig_str)
		if !seen^[k] {
			seen^[k] = true
			append(out, sym)
		}
		return
	}
	pg, is_pg := sym.value.(Sym_Procedure_Group)
	if !is_pg do return
	for me in pg.member_exprs {
		if me == nil do continue
		member_sym: ^Symbol = nil
		if id, is_id := me.derived_expr.(^ast.Ident); is_id {
			member_sym, _ = resolve_ident_symbol(actx, id.name, sym.pkg_dir)
		} else {
			member_sym, _ = resolve_expr_type(actx, me, 0, sym.pkg_dir)
		}
		if member_sym != nil {
			_expand_proc_group_rec(actx, member_sym, out, seen, depth + 1)
		}
	}
}

@(private = "file")
_resolve_call_return_type :: proc(
	actx:             ^Analysis_Context,
	call:             ^ast.Call_Expr,
	rhs_index:        int,
	pkg_dir_override: string,
) -> (^Symbol, bool) {
	if call == nil || call.expr == nil do return nil, false

	// 1. Special Odin compiler builtins with type-level arguments (`make`, `new`, `len`, `cap`, `raw_data`, `min`, `max`, `clamp`, `abs`)
	if id, is_id := call.expr.derived_expr.(^ast.Ident); is_id {
		switch id.name {
		case "make":
			if len(call.args) >= 1 {
				if rhs_index == 1 do return _make_prim_sym("runtime.Allocator_Error", actx.allocator), true
				return resolve_type_expr(actx, call.args[0], pkg_dir_override)
			}
		case "new", "new_clone":
			if len(call.args) >= 1 {
				if rhs_index == 1 do return _make_prim_sym("runtime.Allocator_Error", actx.allocator), true
				inner: ^Symbol
				ok: bool
				if id.name == "new" {
					inner, ok = resolve_type_expr(actx, call.args[0], pkg_dir_override)
				} else {
					inner, ok = resolve_expr_type(actx, call.args[0], 0, pkg_dir_override)
				}
				if ok && inner != nil {
					out := clone_symbol_shallow(inner, actx.allocator)
					out.pointer_depth += 1
					return out, true
				}
			}
		case "len", "cap", "size_of", "align_of":
			return _make_prim_sym("int", actx.allocator), true
		case "typeid_of":
			return _make_prim_sym("typeid", actx.allocator), true
		case "offset_of", "offset_of_by_string":
			return _make_prim_sym("uintptr", actx.allocator), true
		case "min", "max", "clamp", "abs":
			if len(call.args) >= 1 {
				return resolve_expr_type(actx, call.args[0], 0, pkg_dir_override)
			}
		case "raw_data":
			if len(call.args) >= 1 {
				if cont, ok := resolve_expr_type(actx, call.args[0], 0, pkg_dir_override); ok && cont != nil {
					if elem, eok := _container_element_type(actx, cont); eok && elem != nil {
						mp := new(Symbol, actx.allocator)
						mp.kind     = .Multi_Pointer
						mp.type_str = fmt.aprintf("[^]%s", format_symbol_type(elem^, context.temp_allocator), allocator = actx.allocator)
						mp.value    = Sym_Container{elem_str = elem.type_str}
						return mp, true
					}
				}
			}
		}
		// Primitive type conversion: `f32(x)`, `int(x)`, `u32(x)`
		if is_odin_primitive_type(id.name) {
			return _make_prim_sym(id.name, actx.allocator), true
		}
	}

	callee, cok := resolve_expr_type(actx, call.expr, 0, pkg_dir_override)
	if !cok || callee == nil do return nil, false

	// 2. Type conversion `MyType(val)` or polymorphic struct instantiation `Pool(Foo)`
	if callee.kind == .Struct || callee.kind == .Enum || callee.kind == .Union || callee.kind == .Bit_Set || callee.kind == .Bit_Field || callee.kind == .Basic {
		return resolve_type_expr(actx, call, pkg_dir_override)
	}

	// 3. Pick best overload when calling a `Sym_Procedure_Group`
	chosen := callee
	if callee.kind == .Procedure_Group {
		ovs := expand_proc_group_overloads(actx, callee)
		if len(ovs) > 0 {
			chosen = _pick_best_overload(actx, ovs, call.args[:])
		}
	}
	if chosen == nil do return nil, false

	sp, is_proc := chosen.value.(Sym_Procedure)
	if !is_proc || len(sp.results) == 0 do return nil, false

	// 4. Bind `$T` parapoly params from call args in a scoped poly_map so sibling resolutions stay isolated!
	saved_poly := actx.poly_map
	if sp.is_generic && len(call.args) > 0 {
		scoped := make(map[string]^Symbol, len(saved_poly) + 4, context.temp_allocator)
		for k, v in saved_poly do scoped[k] = v
		actx.poly_map = scoped
		_bind_poly_params_from_call(actx, sp, call.args[:], pkg_dir_override)
	}
	defer actx.poly_map = saved_poly

	ridx := clamp(rhs_index, 0, len(sp.results) - 1)
	ret := sp.results[ridx]
	if ret.type_expr != nil {
		if rsym, rok := resolve_type_expr(actx, ret.type_expr, chosen.pkg_dir); rok {
			return rsym, true
		}
	}
	if ret.type_str != "" {
		return _make_prim_sym(ret.type_str, actx.allocator), true
	}
	return nil, false
}

// Matches a `Sym_Procedure_Group`'s overloads by argument count and concrete argument types.
@(private = "file")
_pick_best_overload :: proc(actx: ^Analysis_Context, ovs: []^Symbol, args: []^ast.Expr) -> ^Symbol {
	if len(ovs) == 0 do return nil
	best := ovs[0]
	best_score := -100000
	n_args := len(args)

	arg_types := make([]string, n_args, context.temp_allocator)
	for a, i in args {
		if a == nil do continue
		ae := a
		if fv, is_fv := a.derived_expr.(^ast.Field_Value); is_fv do ae = fv.value
		if asym, aok := resolve_expr_type(actx, ae); aok && asym != nil {
			arg_types[i] = format_symbol_type(asym^, context.temp_allocator)
		}
	}

	for ov in ovs {
		sp, is_p := ov.value.(Sym_Procedure)
		if !is_p do continue
		req_count := 0
		has_var := false
		for p in sp.params {
			if p.is_variadic {
				has_var = true
			} else if p.default_str == "" {
				req_count += 1
			}
		}
		score := 0
		if n_args >= req_count && (has_var || n_args <= len(sp.params)) {
			score += 100
			if n_args == len(sp.params) do score += 30
		} else {
			score -= abs(n_args - len(sp.params)) * 20
		}
		// Score matching argument types
		for i := 0; i < min(n_args, len(sp.params)); i += 1 {
			if arg_types[i] == "" do continue
			pt := sp.params[i].type_str
			if pt == arg_types[i] {
				score += 40
			} else if strings.contains(pt, arg_types[i]) || strings.contains(arg_types[i], pt) {
				score += 15
			}
		}
		if score > best_score {
			best_score = score
			best = ov
		}
	}
	return best
}

// Binds simple parametric polymorphism `$T` / `[]$T` / `^$T` / `[dynamic]$T` from call args into `actx.poly_map`.
@(private = "file")
_bind_poly_params_from_call :: proc(actx: ^Analysis_Context, sp: Sym_Procedure, args: []^ast.Expr, pkg_dir_override: string) {
	for p, i in sp.params {
		if i >= len(args) || args[i] == nil do break
		ae := args[i]
		if fv, is_fv := ae.derived_expr.(^ast.Field_Value); is_fv do ae = fv.value
		if strings.has_prefix(p.name, "$") && p.type_str == "typeid" {
			if tsym, tok := resolve_type_expr(actx, ae, pkg_dir_override); tok {
				actx.poly_map[p.name[1:]] = tsym
			}
			continue
		}
		if p.type_expr == nil do continue
		arg_sym, aok := resolve_expr_type(actx, ae, 0, pkg_dir_override)
		if !aok || arg_sym == nil do continue
		_match_poly_type_pattern(actx, p.type_expr, arg_sym)
	}
}

@(private = "file")
_match_poly_type_pattern :: proc(actx: ^Analysis_Context, pat: ^ast.Expr, concrete: ^Symbol) {
	if pat == nil || concrete == nil do return
	#partial switch e in pat.derived_expr {
	case ^ast.Poly_Type:
		if e.type != nil {
			actx.poly_map[e.type.name] = concrete
		}
	case ^ast.Pointer_Type:
		if concrete.pointer_depth > 0 {
			inner := clone_symbol_shallow(concrete, actx.allocator)
			inner.pointer_depth -= 1
			_match_poly_type_pattern(actx, e.elem, inner)
		}
	case ^ast.Array_Type, ^ast.Dynamic_Array_Type, ^ast.Multi_Pointer_Type:
		if elem, eok := _container_element_type(actx, concrete); eok && elem != nil {
			elem_pat: ^ast.Expr = nil
			#partial switch ce in pat.derived_expr {
			case ^ast.Array_Type:         elem_pat = ce.elem
			case ^ast.Dynamic_Array_Type: elem_pat = ce.elem
			case ^ast.Multi_Pointer_Type: elem_pat = ce.elem
			}
			_match_poly_type_pattern(actx, elem_pat, elem)
		}
	case ^ast.Map_Type:
		if cv, is_c := concrete.value.(Sym_Container); is_c && concrete.kind == .Map {
			if cv.key_expr != nil {
				if ks, kok := resolve_type_expr(actx, cv.key_expr, concrete.pkg_dir); kok {
					_match_poly_type_pattern(actx, e.key, ks)
				}
			}
			if cv.elem_expr != nil {
				if vs, vok := resolve_type_expr(actx, cv.elem_expr, concrete.pkg_dir); vok {
					_match_poly_type_pattern(actx, e.value, vs)
				}
			}
		}
	}
}

// Resolves the expected target type at `actx.pctx.offset` (OLS `get_target_symbol` equivalent):
//   - Call argument (`fn(a, |)` or `fn(param = |)`)
//   - Composite literal field value (`MyStruct{ field = | }`)
//   - Value declaration (`x: Foo = |`)
//   - Assignment (`x = |`)
//   - Return statement (`return |`)
//   - Switch case (`switch x { case | }`)
//   - Binary comparison (`x == |`)
resolve_expected_type :: proc(actx: ^Analysis_Context) -> (^Symbol, bool) {
	if actx == nil do return nil, false
	pctx := &actx.pctx

	// 1. Inside a call argument
	if pctx.active_call != nil && pctx.active_call_arg_idx >= 0 {
		if callee, cok := resolve_expr_type(actx, pctx.active_call.expr); cok && callee != nil {
			chosen := callee
			if callee.kind == .Procedure_Group {
				ovs := expand_proc_group_overloads(actx, callee)
				if len(ovs) > 0 {
					chosen = _pick_best_overload(actx, ovs, pctx.active_call.args[:])
				}
			}
			if sp, is_p := chosen.value.(Sym_Procedure); is_p && len(sp.params) > 0 {
				p_idx := pctx.active_call_arg_idx
				if pctx.active_call_named_arg != "" {
					for p, pi in sp.params {
						if p.name == pctx.active_call_named_arg {
							p_idx = pi
							break
						}
					}
				}
				if p_idx >= len(sp.params) && sp.params[len(sp.params) - 1].is_variadic {
					p_idx = len(sp.params) - 1
				}
				if p_idx >= 0 && p_idx < len(sp.params) {
					param := sp.params[p_idx]
					if param.type_expr != nil {
						// Unwrap variadic `..T` (`^ast.Ellipsis`) so `fn(.Variant)` resolves expected type `T` instead of `[]T`!
						eff_expr := param.type_expr
						if param.is_variadic {
							if ell, is_ell := eff_expr.derived_expr.(^ast.Ellipsis); is_ell && ell.expr != nil {
								eff_expr = ell.expr
							}
						}
						if ts, tok := resolve_type_expr(actx, eff_expr, chosen.pkg_dir); tok {
							return ts, true
						}
					}
				}
			}
		}
	}

	// 2. Inside composite literal field value (`MyStruct{ hp = | }`)
	if pctx.comp_lit != nil && pctx.field_value != nil && pctx.field_value.field != nil && pctx.comp_lit.type != nil {
		if st_sym, stok := resolve_type_expr(actx, pctx.comp_lit.type); stok && st_sym != nil {
			if fid, is_id := pctx.field_value.field.derived_expr.(^ast.Ident); is_id {
				if ft, ftok := resolve_member_on_symbol(actx, st_sym, fid.name); ftok {
					return ft, true
				}
			}
		}
	}

	// 3. Explicit type declaration `x: MyEnum = |`
	if pctx.value_decl != nil && pctx.value_decl.type != nil {
		if ts, tok := resolve_type_expr(actx, pctx.value_decl.type); tok {
			return ts, true
		}
	}

	// 4. Assignment statement `x = |`
	if pctx.assign_stmt != nil && len(pctx.assign_stmt.lhs) > 0 {
		if ts, tok := resolve_expr_type(actx, pctx.assign_stmt.lhs[0]); tok {
			return ts, true
		}
	}

	// 5. Binary comparison `state == |`
	if pctx.binary_expr != nil && pctx.binary_expr.left != nil {
		if pctx.offset > pctx.binary_expr.op.pos.offset {
			if lt, lok := resolve_expr_type(actx, pctx.binary_expr.left); lok {
				return lt, true
			}
		}
	}

	// 6. Switch case `switch mode { case | }`
	if pctx.switch_stmt != nil && pctx.switch_stmt.cond != nil && pctx.case_clause != nil {
		if st, sok := resolve_expr_type(actx, pctx.switch_stmt.cond); sok {
			return st, true
		}
	}

	// 7. Return statement `return |`
	if pctx.return_stmt != nil && pctx.enclosing_proc != nil && pctx.enclosing_proc.type != nil {
		if res := pctx.enclosing_proc.type.results; res != nil && len(res.list) > 0 {
			if res.list[0].type != nil {
				return resolve_type_expr(actx, res.list[0].type)
			}
		}
	}
	return nil, false
}

@(private = "file")
_container_element_type :: proc(actx: ^Analysis_Context, cont: ^Symbol) -> (^Symbol, bool) {
	if cont == nil do return nil, false
	base := unwrap_type_alias(actx, cont)
	if base == nil do return nil, false
	if base.type_str == "string" {
		return _make_prim_sym("u8", actx.allocator), true
	}
	if cv, is_c := base.value.(Sym_Container); is_c {
		if cv.elem_expr != nil {
			if es, ok := resolve_type_expr(actx, cv.elem_expr, base.pkg_dir); ok {
				return es, true
			}
		}
		if cv.elem_str != "" {
			return _make_prim_sym(cv.elem_str, actx.allocator), true
		}
	}
	return nil, false
}

@(private = "file")
_is_valid_vec_swizzle :: proc(s: string) -> bool {
	if len(s) == 0 || len(s) > 4 do return false
	xyzw := true
	rgba := true
	for i in 0 ..< len(s) {
		switch s[i] {
		case 'x', 'y', 'z', 'w': rgba = false
		case 'r', 'g', 'b', 'a': xyzw = false
		case: return false
		}
	}
	return xyzw || rgba
}

@(private = "file")
_find_loaded_pkg_by_name :: proc(actx: ^Analysis_Context, pkg_name: string) -> ^Indexed_Package {
	if actx == nil || actx.index == nil || pkg_name == "" do return nil
	idx := actx.index
	found: ^Indexed_Package = nil
	sync.rw_mutex_shared_lock(&idx.mu)
	for _, pkg in idx.packages {
		if pkg != nil && pkg.pkg_name == pkg_name {
			found = index_retain_package(pkg)
			break
		}
	}
	sync.rw_mutex_shared_unlock(&idx.mu)
	if found == nil do return nil
	return _actx_retain_pkg(actx, found)
}

@(private = "file")
_src_for_node :: proc(actx: ^Analysis_Context, node: ^ast.Node, pkg_dir_override: string) -> string {
	if actx == nil do return ""
	if node != nil && node.pos.file != "" {
		fkey := canonical_path_key(node.pos.file, context.temp_allocator)
		if actx.doc != nil && actx.doc.path_key != "" && fkey == actx.doc.path_key {
			return actx.doc.src
		}
		if pkg_dir_override != "" {
			if ext_pkg := _actx_get_package(actx, pkg_dir_override); ext_pkg != nil {
				if s, ok := ext_pkg.file_sources[fkey]; ok do return s
			}
		}
		if actx.doc_pkg != nil {
			if s, ok := actx.doc_pkg.file_sources[fkey]; ok do return s
		}
		if actx.index != nil {
			if actx.index.builtins_pkg != nil {
				if s, ok := actx.index.builtins_pkg.file_sources[fkey]; ok do return s
			}
			if actx.index.intrinsics_pkg != nil {
				if s, ok := actx.index.intrinsics_pkg.file_sources[fkey]; ok do return s
			}
		}
		// Never slice `actx.doc.src` with foreign file byte offsets!
		return ""
	}
	if actx.doc != nil && (pkg_dir_override == "" || canonical_path_key(pkg_dir_override, context.temp_allocator) == canonical_path_key(actx.cur_pkg_dir, context.temp_allocator)) {
		return actx.doc.src
	}
	return ""
}

// Inline lightweight builders for anonymous type expressions (`proc(...)`, `struct { ... }`, `enum { ... }`)
@(private = "file")
_build_sym_proc_inline :: proc(pt: ^ast.Proc_Type, src: string, alloc: runtime.Allocator) -> Sym_Procedure {
	return _build_sym_proc_from_type(pt, src, alloc)
}

@(private = "file")
_build_sym_proc_from_type :: proc(pt: ^ast.Proc_Type, src: string, alloc: runtime.Allocator) -> Sym_Procedure {
	sp := Sym_Procedure{proc_type = pt}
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
			if fld.type != nil do _, is_var = fld.type.derived_expr.(^ast.Ellipsis)
			is_u := .Using in fld.flags
			if len(fld.names) == 0 {
				append(&params, Proc_Param_Sym{type_str = t_str, type_expr = fld.type, default_str = d_str, is_variadic = is_var, is_using = is_u})
			} else {
				for nm in fld.names {
					append(&params, Proc_Param_Sym{
						name = compact_ast_expr_text(src, nm, alloc), type_str = t_str, type_expr = fld.type,
						default_str = d_str, is_variadic = is_var, is_using = is_u,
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
					append(&res, Proc_Param_Sym{name = compact_ast_expr_text(src, nm, alloc), type_str = t_str, type_expr = fld.type})
				}
			}
		}
		sp.results = res[:]
	}
	return sp
}

@(private = "file")
_build_sym_struct_inline :: proc(st: ^ast.Struct_Type, src: string, alloc: runtime.Allocator) -> Sym_Struct {
	ss := Sym_Struct{is_raw_union = st.is_raw_union, is_packed = st.is_packed}
	if st.fields != nil {
		flds := make([dynamic]Struct_Field_Sym, 0, len(st.fields.list), alloc)
		for fld in st.fields.list {
			if fld == nil do continue
			t_str := fld.type != nil ? compact_ast_expr_text(src, fld.type, alloc) : ""
			is_u := .Using in fld.flags
			for nm in fld.names {
				n_txt := compact_ast_expr_text(src, nm, alloc)
				if n_txt == "" || n_txt == "_" do continue
				append(&flds, Struct_Field_Sym{name = n_txt, type_str = t_str, type_expr = fld.type, is_using = is_u})
			}
		}
		ss.fields = flds[:]
	}
	return ss
}

@(private = "file")
_build_sym_enum_inline :: proc(en: ^ast.Enum_Type, src: string, alloc: runtime.Allocator) -> Sym_Enum {
	se := Sym_Enum{}
	mems := make([dynamic]Enum_Member_Sym, 0, len(en.fields), alloc)
	for fld in en.fields {
		if fld == nil do continue
		#partial switch v in fld.derived_expr {
		case ^ast.Ident:
			append(&mems, Enum_Member_Sym{name = strings.clone(v.name, alloc)})
		case ^ast.Field_Value:
			append(&mems, Enum_Member_Sym{name = compact_ast_expr_text(src, v.field, alloc)})
		}
	}
	se.members = mems[:]
	return se
}
