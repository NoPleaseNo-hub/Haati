package odin_intel

// =============================================================================
// L0 ODIN STRUCT & BIT_FIELD MEMORY LAYOUT / PADDING ANALYZER (`struct_layout.odin`)
// =============================================================================
// Pure-Odin x86_64/Win64 ABI layout calculator over `ast.File` (zero JSON, zero ImGui).
// Computes exact byte size, alignment, per-field offsets, internal & tail padding,
// optimal alignment-packed size, bit_field bit utilization, and lossless field-pack
// source edits for `Alt+Enter` Quick Actions!

import "base:runtime"
import "core:fmt"
import "core:odin/ast"
import "core:path/filepath"
import "core:slice"
import "core:strconv"
import "core:strings"
import "core:sync"

Struct_Field_Layout :: struct {
	name:         string,
	type_str:     string,
	offset:       int,
	size:         int,
	align:        int,
	pad_before:   int,
	bit_width:    int, // > 0 for bit_field members
	bit_offset:   int,
	line:         int,
	unknown_size: bool,
	is_using:     bool,
}

Struct_Layout_Report :: struct {
	name:                   string,
	line:                   int, // 1-based declaration line
	end_line:               int,
	decl_start_off:         int,
	decl_end_off:           int,
	body_open_off:          int,
	body_close_off:         int,
	is_bit_field:           bool,
	is_packed:              bool,
	is_raw_union:           bool,
	explicit_align:         int,
	backing_type:           string,
	total_size:             int,
	alignment:              int,
	data_bytes:             int,
	internal_pad_bytes:     int,
	tail_pad_bytes:         int,
	total_pad_bytes:        int,
	optimal_reordered_size: int,
	used_bits:                  int,
	capacity_bits:              int,
	has_unknown_fields:         bool,
	has_unknown_movable_fields: bool, // true only if a non-pinned-leading-`using` field (or struct align directive) failed to resolve
	fields:                     []Struct_Field_Layout,
}

@(private = "file")
_Layout_Ctx :: struct {
	src:             string,
	local_types:     map[string]^ast.Expr,
	local_ints:      map[string]int,
	import_dirs:     map[string]string, // import alias -> canonical package dir key
	import_raw_dirs: map[string]string, // import alias -> actual directory path for lazy `index_acquire_package`
	cache:           map[string][2]int, // type name -> {size, align}
	in_progress:     map[string]bool,
	idx:             ^Package_Index,
	pkg_dir_key:     string,
	cur_dir:         string,
	in_foreign_pkg:  bool,
}

@(private = "file")
_align_up :: #force_inline proc(v, a: int) -> int {
	if a <= 1 do return v
	rem := v % a
	return rem == 0 ? v : (v + (a - rem))
}

@(private = "file")
_parse_int_const_expr :: proc(ctx: ^_Layout_Ctx, e: ^ast.Expr) -> (val: int, ok: bool) {
	if e == nil do return 0, false
	#partial switch n in e.derived_expr {
	case ^ast.Basic_Lit:
		raw := strings.trim_space(n.tok.text)
		clean, _ := strings.replace_all(raw, "_", "", context.temp_allocator)
		if v, pok := strconv.parse_int(clean); pok {
			return v, true
		}
	case ^ast.Ident:
		if v, exists := ctx.local_ints[n.name]; exists {
			return v, true
		}
	case ^ast.Paren_Expr:
		return _parse_int_const_expr(ctx, n.expr)
	case ^ast.Unary_Expr:
		v, vok := _parse_int_const_expr(ctx, n.expr)
		if !vok do return 0, false
		if n.op.kind == .Sub do return -v, true
		if n.op.kind == .Add do return v, true
	case ^ast.Binary_Expr:
		lv, lok := _parse_int_const_expr(ctx, n.left)
		rv, rok := _parse_int_const_expr(ctx, n.right)
		if !lok || !rok do return 0, false
		#partial switch n.op.kind {
		case .Add: return lv + rv, true
		case .Sub: return lv - rv, true
		case .Mul: return lv * rv, true
		case .Quo: if rv != 0 && !(lv == min(int) && rv == -1) do return lv / rv, true
		case .Shl: if rv >= 0 && rv < 30 do return lv << uint(rv), true
		}
	}
	return 0, false
}

@(private = "file")
_builtin_type_size_align :: proc(name: string) -> (size, align: int, ok: bool) {
	switch name {
	case "bool", "b8", "u8", "i8", "byte":
		return 1, 1, true
	case "b16", "u16", "i16", "u16le", "u16be", "i16le", "i16be", "f16", "f16le", "f16be":
		return 2, 2, true
	case "b32", "u32", "i32", "u32le", "u32be", "i32le", "i32be", "f32", "f32le", "f32be", "rune":
		return 4, 4, true
	case "b64", "u64", "i64", "u64le", "u64be", "i64le", "i64be", "f64", "f64le", "f64be",
	     "int", "uint", "uintptr", "rawptr", "typeid", "cstring":
		return 8, 8, true
	case "complex32":
		return 4, 2, true
	case "complex64":
		return 8, 4, true
	case "complex128":
		return 16, 8, true
	case "quaternion64":
		return 8, 2, true
	case "quaternion128":
		return 16, 4, true
	case "quaternion256":
		return 32, 8, true
	case "u128", "i128", "u128le", "u128be", "i128le", "i128be":
		return 16, 16, true
	case "string", "any":
		return 16, 8, true
	case "Allocator":
		return 16, 8, true
	}
	return 0, 0, false
}

@(private = "file")
_tag_directive_name :: proc(tag: ^ast.Expr) -> string {
	if tag == nil do return ""
	if bd, ok := tag.derived_expr.(^ast.Basic_Directive); ok {
		return bd.name
	}
	return ""
}

@(private = "file")
_parse_align_directive_str :: proc(ctx: ^_Layout_Ctx, raw: string) -> (val: int, ok: bool) {
	s := strings.trim_space(raw)
	for len(s) >= 2 && s[0] == '(' && s[len(s) - 1] == ')' {
		s = strings.trim_space(s[1 : len(s) - 1])
	}
	if s == "" do return 0, false
	clean, _ := strings.replace_all(s, "_", "", context.temp_allocator)
	if iv, iok := strconv.parse_int(clean); iok && iv > 0 {
		return iv, true
	}
	if ctx != nil {
		if lv, lok := ctx.local_ints[s]; lok && lv > 0 {
			return lv, true
		}
	}
	return 0, false
}

@(private = "file")
_find_visible_symbol_in_pkg :: proc(pkg: ^Indexed_Package, name: string, allow_pkg_private: bool) -> ^Symbol {
	if pkg == nil || name == "" do return nil
	if s, ok_s := pkg.symbols[name]; ok_s && s != nil {
		if .Private_File in s.flags do return nil
		if !allow_pkg_private && (.Private_Package in s.flags) do return nil
		return s
	}
	return nil
}

@(private = "file")
_acquire_pkg_and_symbol :: proc(idx: ^Package_Index, dir_path: string, name: string, allow_pkg_private: bool) -> (^Indexed_Package, ^Symbol) {
	if idx == nil || dir_path == "" || name == "" do return nil, nil
	pkg := index_acquire_package(idx, dir_path)
	if pkg == nil do return nil, nil
	if sym := _find_visible_symbol_in_pkg(pkg, name, allow_pkg_private); sym != nil {
		return pkg, sym
	}
	index_release_package(pkg)
	return nil, nil
}

@(private = "file")
_lookup_indexed_symbol :: proc(ctx: ^_Layout_Ctx, name: string, skip_local: bool = false, pkg_qualifier: string = "") -> (pkg_out: ^Indexed_Package, sym_out: ^Symbol) {
	if ctx == nil || ctx.idx == nil || !ctx.idx.initialized || name == "" do return nil, nil
	if !skip_local && pkg_qualifier == "" {
		if ctx.pkg_dir_key != "" {
			sync.rw_mutex_shared_lock(&ctx.idx.mu)
			if pkg, ok_p := ctx.idx.packages[ctx.pkg_dir_key]; ok_p && pkg != nil {
				if s := _find_visible_symbol_in_pkg(pkg, name, true); s != nil {
					ret := index_retain_package(pkg)
					sync.rw_mutex_shared_unlock(&ctx.idx.mu)
					return ret, s
				}
				sync.rw_mutex_shared_unlock(&ctx.idx.mu)
				return nil, nil
			}
			sync.rw_mutex_shared_unlock(&ctx.idx.mu)
		}
		if ctx.cur_dir != "" {
			return _acquire_pkg_and_symbol(ctx.idx, ctx.cur_dir, name, true)
		}
		return nil, nil
	}
	if pkg_qualifier != "" {
		if !ctx.in_foreign_pkg {
			if target_dir, has_imp := ctx.import_dirs[pkg_qualifier]; has_imp {
				sync.rw_mutex_shared_lock(&ctx.idx.mu)
				if pkg, ok_p := ctx.idx.packages[target_dir]; ok_p && pkg != nil {
					if s := _find_visible_symbol_in_pkg(pkg, name, false); s != nil {
						ret := index_retain_package(pkg)
						sync.rw_mutex_shared_unlock(&ctx.idx.mu)
						return ret, s
					}
					sync.rw_mutex_shared_unlock(&ctx.idx.mu)
					return nil, nil
				}
				sync.rw_mutex_shared_unlock(&ctx.idx.mu)
				if raw_dir, has_raw := ctx.import_raw_dirs[pkg_qualifier]; has_raw && raw_dir != "" {
					return _acquire_pkg_and_symbol(ctx.idx, raw_dir, name, false)
				}
				return nil, nil
			}
		} else if ctx.cur_dir != "" {
			// Inside a foreign package (e.g., `haati:engine` re-exporting `core.CompData`):
			// lazily resolve relative subpackages (`core`, `../core`) and standard collections (`haati:*`, `core:*`).
			cand_imports := [4]string{
				pkg_qualifier,
				fmt.tprintf("../%s", pkg_qualifier),
				fmt.tprintf("haati:%s", pkg_qualifier),
				fmt.tprintf("core:%s", pkg_qualifier),
			}
			for ci in cand_imports {
				if rdir, ok_r := index_resolve_import_dir(ctx.idx, ci, ctx.cur_dir, context.temp_allocator); ok_r && rdir != "" {
					if pkg, sym := _acquire_pkg_and_symbol(ctx.idx, rdir, name, false); pkg != nil {
						return pkg, sym
					}
				}
			}
		}
		// Match already-loaded packages strictly by exact package name / dir base (deterministic).
		sync.rw_mutex_shared_lock(&ctx.idx.mu)
		defer sync.rw_mutex_shared_unlock(&ctx.idx.mu)
		for _, pkg in ctx.idx.packages {
			if pkg == nil do continue
			if pkg.pkg_name != pkg_qualifier && filepath.base(pkg.dir_path) != pkg_qualifier do continue
			if s := _find_visible_symbol_in_pkg(pkg, name, false); s != nil {
				return index_retain_package(pkg), s
			}
		}
		return nil, nil
	}
	return nil, nil
}

@(private = "file")
_sym_is_nil_opt_ptr :: proc(ctx: ^_Layout_Ctx, sym: ^Symbol, depth: int) -> bool {
	if sym == nil || depth > 8 do return false
	if sym.pointer_depth > 0 do return true
	#partial switch v in sym.value {
	case Sym_Procedure:
		return true
	case Sym_Container:
		return sym.kind == .Multi_Pointer
	case Sym_Basic:
		return v.target_str != "" && _type_str_is_nil_opt_ptr(ctx, v.target_str, depth + 1)
	}
	return false
}

@(private = "file")
_expr_is_nil_opt_ptr :: proc(ctx: ^_Layout_Ctx, expr: ^ast.Expr, depth: int = 0) -> bool {
	if expr == nil || depth > 8 do return false
	#partial switch vv in expr.derived_expr {
	case ^ast.Paren_Expr:
		return _expr_is_nil_opt_ptr(ctx, vv.expr, depth + 1)
	case ^ast.Distinct_Type:
		return _expr_is_nil_opt_ptr(ctx, vv.type, depth + 1)
	case ^ast.Pointer_Type:
		return _tag_directive_name(vv.tag) != "soa"
	case ^ast.Multi_Pointer_Type, ^ast.Proc_Type, ^ast.Typeid_Type:
		return true
	case ^ast.Ident:
		if vv.name == "rawptr" || vv.name == "cstring" || vv.name == "typeid" do return true
		if ctx != nil {
			if te, has_l := ctx.local_types[vv.name]; has_l && te != nil && te != expr {
				return _expr_is_nil_opt_ptr(ctx, te, depth + 1)
			}
			if pkg, sym := _lookup_indexed_symbol(ctx, vv.name); pkg != nil {
				defer index_release_package(pkg)
				return _sym_is_nil_opt_ptr(ctx, sym, depth + 1)
			}
		}
	case ^ast.Selector_Expr:
		if vv.field != nil {
			pkg_q := ""
			if vv.expr != nil {
				if pid, is_pid := vv.expr.derived_expr.(^ast.Ident); is_pid do pkg_q = pid.name
			}
			if (pkg_q == "" || pkg_q == "builtin") && (vv.field.name == "rawptr" || vv.field.name == "cstring" || vv.field.name == "typeid") do return true
			if pkg, sym := _lookup_indexed_symbol(ctx, vv.field.name, skip_local = true, pkg_qualifier = pkg_q); pkg != nil {
				defer index_release_package(pkg)
				return _sym_is_nil_opt_ptr(ctx, sym, depth + 1)
			}
		}
	}
	return false
}

@(private = "file")
_is_proc_type_str :: #force_inline proc(s: string) -> bool {
	if s == "proc" do return true
	if !strings.has_prefix(s, "proc") || len(s) <= 4 do return false
	c := s[4]
	return c == '(' || c == ' ' || c == '\t' || c == '"'
}

@(private = "file")
_type_str_is_nil_opt_ptr :: proc(ctx: ^_Layout_Ctx, raw: string, depth: int = 0) -> bool {
	if depth > 8 do return false
	s := strings.trim_space(raw)
	for len(s) >= 2 && s[0] == '(' && s[len(s) - 1] == ')' {
		s = strings.trim_space(s[1 : len(s) - 1])
	}
	for strings.has_prefix(s, "distinct ") {
		s = strings.trim_space(s[len("distinct "):])
		for len(s) >= 2 && s[0] == '(' && s[len(s) - 1] == ')' {
			s = strings.trim_space(s[1 : len(s) - 1])
		}
	}
	if s == "" || strings.has_prefix(s, "#soa") do return false
	if strings.has_prefix(s, "^") || strings.has_prefix(s, "[^]") || _is_proc_type_str(s) || s == "rawptr" || s == "cstring" || s == "typeid" {
		return true
	}
	if ctx == nil do return false
	if dot := strings.last_index_byte(s, '.'); dot >= 0 && dot + 1 < len(s) {
		if pkg, sym := _lookup_indexed_symbol(ctx, s[dot + 1:], skip_local = true, pkg_qualifier = strings.trim_space(s[:dot])); pkg != nil {
			defer index_release_package(pkg)
			return _sym_is_nil_opt_ptr(ctx, sym, depth + 1)
		}
		return false
	}
	if te, has_l := ctx.local_types[s]; has_l && te != nil {
		return _expr_is_nil_opt_ptr(ctx, te, depth + 1)
	}
	if pkg, sym := _lookup_indexed_symbol(ctx, s); pkg != nil {
		defer index_release_package(pkg)
		return _sym_is_nil_opt_ptr(ctx, sym, depth + 1)
	}
	return false
}

@(private = "file")
_eval_matrix_size_align :: proc(r, c, es, ea: int, is_row_major := false) -> (size, align: int, ok: bool) {
	// Odin enforces a maximum of 64 elements per matrix and aligns column (or row for #row_major)
	// vectors to the largest power-of-two dividing the major-axis byte stride, capped at 16B SIMD align.
	if r <= 0 || c <= 0 || es <= 0 || r > 64 || c > 64 do return 0, 1, false
	elems := r * c
	if elems > 64 || elems > max(int) / es do return 0, 1, false
	major_len := c if is_row_major else r
	major_bytes := major_len * es
	pow2_div := major_bytes & -major_bytes
	al := max(max(ea, 1), min(pow2_div, 16))
	return elems * es, al, true
}

@(private = "file")
_eval_union_layout :: proc(variant_count, max_sz, max_al: int, kind: ast.Union_Type_Kind, explicit_al: int, single_is_nil_ptr: bool) -> (size, align: int, ok: bool) {
	if variant_count == 0 {
		return 0, max(explicit_al, 1), true
	}
	tag_sz := variant_count <= 255 ? 1 : 2
	if variant_count == 1 {
		if kind == .no_nil || ((kind == .Normal || kind == .maybe) && single_is_nil_ptr) {
			tag_sz = 0
		}
	}
	tag_al := max(tag_sz, 1)
	final_al := max(max_al, max(explicit_al, tag_al))
	off := tag_sz > 0 ? (_align_up(max_sz, tag_al) + tag_sz) : max_sz
	return _align_up(off, final_al), final_al, true
}

@(private = "file")
_eval_type_size_align :: proc(ctx: ^_Layout_Ctx, expr: ^ast.Expr, depth: int) -> (size, align: int, ok: bool) {
	if expr == nil || depth > 32 do return 0, 1, false
	#partial switch t in expr.derived_expr {
	case ^ast.Paren_Expr:
		return _eval_type_size_align(ctx, t.expr, depth + 1)

	case ^ast.Distinct_Type:
		return _eval_type_size_align(ctx, t.type, depth + 1)

	case ^ast.Pointer_Type:
		if _tag_directive_name(t.tag) == "soa" {
			// `#soa^T` is `{data: rawptr, index: int}` = 16 B, align 8
			return 16, 8, true
		}
		return 8, 8, true

	case ^ast.Multi_Pointer_Type, ^ast.Proc_Type, ^ast.Typeid_Type:
		return 8, 8, true

	case ^ast.Dynamic_Array_Type:
		if t.tag != nil {
			// `#soa[dynamic]T` header size depends on N struct fields — don't lie with fixed 40 B.
			return 0, 1, false
		}
		// Odin `[dynamic]T` = data(8) + len(8) + cap(8) + Allocator(16) = 40 B, align 8
		return 40, 8, true

	case ^ast.Fixed_Capacity_Dynamic_Array_Type:
		if t.tag != nil do return 0, 1, false
		cnt, cok := _parse_int_const_expr(ctx, t.capacity)
		if !cok || cnt < 0 do return 0, 1, false
		es, ea, eok := _eval_type_size_align(ctx, t.elem, depth + 1)
		if !eok do return 0, 1, false
		stride := _align_up(es, max(ea, 1))
		if stride > 0 && cnt > max(int) / stride do return 0, 1, false
		al := max(max(ea, 1), 8)
		return _align_up(_align_up(cnt * stride, 8) + 8, al), al, true

	case ^ast.Map_Type:
		// Odin `map[K]V` = data(8) + len(8) + Allocator(16) = 32 B, align 8
		return 32, 8, true

	case ^ast.Array_Type:
		tag_name := _tag_directive_name(t.tag)
		if tag_name == "soa" || tag_name == "sparse" {
			return 0, 1, false
		}
		if t.len == nil {
			// Slice `[]T` = data(8) + len(8) = 16 B, align 8
			return 16, 8, true
		}
		cnt, cok := _parse_int_const_expr(ctx, t.len)
		if !cok || cnt < 0 do return 0, 1, false
		es, ea, eok := _eval_type_size_align(ctx, t.elem, depth + 1)
		if !eok do return 0, 1, false
		stride := _align_up(es, max(ea, 1))
		if stride > 0 && cnt > max(int) / stride do return 0, 1, false
		tot := cnt * stride
		if tag_name == "simd" {
			// `#simd[N]T` is aligned to its total vector byte size (power-of-2 N, >= elem align).
			return tot, max(tot, max(ea, 1)), true
		}
		return tot, max(ea, 1), true

	case ^ast.Call_Expr:
		// Handle builtin `Maybe(T)` -> `union #maybe { T }` (nil-optimized for pointer-like T).
		if id, is_id := t.expr.derived_expr.(^ast.Ident); is_id && id.name == "Maybe" && len(t.args) == 1 {
			vs, va, vok := _eval_type_size_align(ctx, t.args[0], depth + 1)
			if !vok do return 0, 1, false
			return _eval_union_layout(1, vs, va, .maybe, 0, _expr_is_nil_opt_ptr(ctx, t.args[0]))
		}

	case ^ast.Tag_Expr:
		if mt, is_mt := t.expr.derived_expr.(^ast.Matrix_Type); is_mt {
			r, rok := _parse_int_const_expr(ctx, mt.row_count)
			c, cok := _parse_int_const_expr(ctx, mt.column_count)
			es, ea, eok := _eval_type_size_align(ctx, mt.elem, depth + 1)
			if !rok || !cok || !eok do return 0, 1, false
			return _eval_matrix_size_align(r, c, es, ea, is_row_major = (t.name == "row_major"))
		}
		return _eval_type_size_align(ctx, t.expr, depth + 1)

	case ^ast.Matrix_Type:
		r, rok := _parse_int_const_expr(ctx, t.row_count)
		c, cok := _parse_int_const_expr(ctx, t.column_count)
		es, ea, eok := _eval_type_size_align(ctx, t.elem, depth + 1)
		if !rok || !cok || !eok do return 0, 1, false
		return _eval_matrix_size_align(r, c, es, ea, is_row_major = false)

	case ^ast.Bit_Set_Type:
		if t.underlying != nil {
			return _eval_type_size_align(ctx, t.underlying, depth + 1)
		}
		return _eval_bitset_default_size_align(ctx, t.elem)

	case ^ast.Enum_Type:
		if t.base_type != nil {
			return _eval_type_size_align(ctx, t.base_type, depth + 1)
		}
		return 8, 8, true

	case ^ast.Bit_Field_Type:
		if t.backing_type != nil {
			return _eval_type_size_align(ctx, t.backing_type, depth + 1)
		}
		return 0, 1, false

	case ^ast.Struct_Type:
		return _eval_struct_type_size_align(ctx, t, depth + 1)

	case ^ast.Union_Type:
		explicit_al := 0
		if t.align != nil {
			av, aok := _parse_int_const_expr(ctx, t.align)
			if !aok || av <= 0 do return 0, 1, false
			explicit_al = av
		}
		max_sz := 0
		max_al := 1
		for v in t.variants {
			vs, va, vok := _eval_type_size_align(ctx, v, depth + 1)
			if !vok do return 0, 1, false
			max_sz = max(max_sz, vs)
			max_al = max(max_al, va)
		}
		single_nil_ptr := len(t.variants) == 1 && _expr_is_nil_opt_ptr(ctx, t.variants[0])
		return _eval_union_layout(len(t.variants), max_sz, max_al, t.kind, explicit_al, single_nil_ptr)

	case ^ast.Ident:
		return _eval_named_type(ctx, t.name, depth + 1)

	case ^ast.Selector_Expr:
		if t.field != nil {
			pkg_q := ""
			if t.expr != nil {
				if pid, is_pid := t.expr.derived_expr.(^ast.Ident); is_pid {
					pkg_q = pid.name
				}
			}
			if pkg_q == "" || pkg_q == "builtin" {
				if bs, ba, bok := _builtin_type_size_align(t.field.name); bok {
					return bs, ba, true
				}
			}
			return _eval_named_type(ctx, t.field.name, depth + 1, skip_local = true, pkg_qualifier = pkg_q)
		}
	}
	return 0, 1, false
}

@(private = "file")
_eval_type_str_size_align :: proc(ctx: ^_Layout_Ctx, raw_str: string, depth: int) -> (size, align: int, ok: bool) {
	if depth > 32 do return 0, 1, false
	s := strings.trim_space(raw_str)
	if s == "" do return 0, 1, false
	if strings.has_prefix(s, "distinct ") {
		return _eval_type_str_size_align(ctx, s[len("distinct "):], depth + 1)
	}
	if strings.has_prefix(s, "#soa") {
		rest := strings.trim_space(s[len("#soa"):])
		if strings.has_prefix(rest, "^") do return 16, 8, true
		return 0, 1, false
	}
	if strings.has_prefix(s, "#sparse") {
		return 0, 1, false
	}
	if strings.has_prefix(s, "#simd") {
		rest := strings.trim_space(s[len("#simd"):])
		if strings.has_prefix(rest, "[") {
			if sz, al, ok := _eval_type_str_size_align(ctx, rest, depth + 1); ok {
				return sz, max(sz, al), true
			}
		}
		return 0, 1, false
	}
	if strings.has_prefix(s, "Maybe(") && strings.has_suffix(s, ")") {
		inner := strings.trim_space(s[len("Maybe(") : len(s) - 1])
		vs, va, vok := _eval_type_str_size_align(ctx, inner, depth + 1)
		if !vok do return 0, 1, false
		return _eval_union_layout(1, vs, va, .maybe, 0, _type_str_is_nil_opt_ptr(ctx, inner))
	}
	if strings.has_prefix(s, "^") || strings.has_prefix(s, "[^]") || _is_proc_type_str(s) {
		return 8, 8, true
	}
	if strings.has_prefix(s, "[dynamic;") {
		if rb := strings.index_byte(s, ']'); rb > len("[dynamic;") {
			cap_s := strings.trim_space(s[len("[dynamic;"):rb])
			elem_s := strings.trim_space(s[rb + 1:])
			cnt := 0
			cok := false
			if iv, iok := strconv.parse_int(cap_s); iok && iv >= 0 {
				cnt = iv
				cok = true
			} else if !ctx.in_foreign_pkg {
				if lv, lok := ctx.local_ints[cap_s]; lok && lv >= 0 {
					cnt = lv
					cok = true
				}
			}
			if cok {
				es, ea, eok := _eval_type_str_size_align(ctx, elem_s, depth + 1)
				if eok {
					stride := _align_up(es, max(ea, 1))
					if stride == 0 || cnt <= max(int) / stride {
						al := max(max(ea, 1), 8)
						return _align_up(_align_up(cnt * stride, 8) + 8, al), al, true
					}
				}
			}
		}
		return 0, 1, false
	}
	if strings.has_prefix(s, "[dynamic]") {
		return 40, 8, true
	}
	if strings.has_prefix(s, "map[") {
		return 32, 8, true
	}
	if strings.has_prefix(s, "[]") {
		return 16, 8, true
	}
	if strings.has_prefix(s, "[") {
		if rb := strings.index_byte(s, ']'); rb > 1 {
			len_s := strings.trim_space(s[1:rb])
			elem_s := strings.trim_space(s[rb + 1:])
			cnt := 0
			cok := false
			if iv, iok := strconv.parse_int(len_s); iok && iv >= 0 {
				cnt = iv
				cok = true
			} else if !ctx.in_foreign_pkg {
				if lv, lok := ctx.local_ints[len_s]; lok && lv >= 0 {
					cnt = lv
					cok = true
				}
			}
			if cok {
				es, ea, eok := _eval_type_str_size_align(ctx, elem_s, depth + 1)
				if eok {
					stride := _align_up(es, max(ea, 1))
					if stride == 0 || cnt <= max(int) / stride {
						return cnt * stride, max(ea, 1), true
					}
				}
			}
		}
		return 0, 1, false
	}
	if strings.has_prefix(s, "#row_major ") || strings.has_prefix(s, "#column_major ") || strings.has_prefix(s, "matrix[") {
		is_rm := false
		ms := s
		if strings.has_prefix(ms, "#row_major ") {
			is_rm = true
			ms = strings.trim_space(ms[len("#row_major "):])
		} else if strings.has_prefix(ms, "#column_major ") {
			ms = strings.trim_space(ms[len("#column_major "):])
		}
		if strings.has_prefix(ms, "matrix[") {
			if rb := strings.index_byte(ms, ']'); rb > 7 {
				dims := strings.trim_space(ms[7:rb])
				elem_s := strings.trim_space(ms[rb + 1:])
				if cm := strings.index_byte(dims, ','); cm > 0 {
					r, rok := strconv.parse_int(strings.trim_space(dims[:cm]))
					c, cok := strconv.parse_int(strings.trim_space(dims[cm + 1:]))
					es, ea, eok := _eval_type_str_size_align(ctx, elem_s, depth + 1)
					if rok && cok && eok {
						return _eval_matrix_size_align(r, c, es, ea, is_row_major = is_rm)
					}
				}
			}
		}
		return 0, 1, false
	}
	if dot := strings.last_index_byte(s, '.'); dot >= 0 && dot + 1 < len(s) {
		return _eval_named_type(ctx, s[dot + 1:], depth + 1, skip_local = true, pkg_qualifier = strings.trim_space(s[:dot]))
	}
	return _eval_named_type(ctx, s, depth + 1)
}

@(private = "file")
_eval_symbol_size_align :: proc(ctx: ^_Layout_Ctx, sym: ^Symbol, depth: int) -> (size, align: int, ok: bool) {
	if sym == nil || depth > 32 do return 0, 1, false
	if sym.pointer_depth > 0 do return 8, 8, true
	#partial switch v in sym.value {
	case Sym_Struct:
		explicit_al := 0
		if v.align_str != "" {
			av, aok := _parse_align_directive_str(ctx, v.align_str)
			if !aok do return 0, 1, false
			explicit_al = av
		}
		min_fa := 1
		if v.min_field_align_str != "" {
			mv, mok := _parse_align_directive_str(ctx, v.min_field_align_str)
			if !mok do return 0, 1, false
			min_fa = mv
		}
		max_fa := max(int)
		if v.max_field_align_str != "" {
			mv, mok := _parse_align_directive_str(ctx, v.max_field_align_str)
			if !mok do return 0, 1, false
			max_fa = mv
		}
		off := 0
		max_al := 1
		max_union_sz := 0
		for fld in v.fields {
			fs, fa, fok := _eval_type_str_size_align(ctx, fld.type_str, depth + 1)
			if !fok do return 0, 1, false
			eff_al := v.is_packed ? 1 : clamp(max(fa, 1), min_fa, max_fa)
			if v.is_raw_union {
				max_union_sz = max(max_union_sz, fs)
				max_al = max(max_al, eff_al)
			} else {
				off = _align_up(off, eff_al)
				off += fs
				max_al = max(max_al, eff_al)
			}
		}
		final_al := v.is_packed ? max(1, explicit_al) : max(max_al, explicit_al)
		raw_sz := v.is_raw_union ? max_union_sz : off
		return _align_up(raw_sz, final_al), final_al, true

	case Sym_Enum:
		if v.base_type != "" {
			return _eval_type_str_size_align(ctx, v.base_type, depth + 1)
		}
		return 8, 8, true

	case Sym_Bit_Field:
		if v.backing_str != "" {
			return _eval_type_str_size_align(ctx, v.backing_str, depth + 1)
		}
		return 0, 1, false

	case Sym_Bit_Set:
		if v.underlying_str != "" {
			return _eval_type_str_size_align(ctx, v.underlying_str, depth + 1)
		}
		if v.elem_expr != nil {
			if sz, al, ok := _eval_bitset_default_size_align(ctx, v.elem_expr); ok {
				return sz, al, true
			}
		}
		return _eval_bitset_elem_str_size_align(ctx, v.elem_str)

	case Sym_Basic:
		if v.target_str != "" {
			return _eval_type_str_size_align(ctx, v.target_str, depth + 1)
		}

	case Sym_Container:
		ts := strings.trim_space(sym.type_str)
		if strings.has_prefix(ts, "#soa") || strings.has_prefix(ts, "#sparse") {
			return 0, 1, false
		}
		#partial switch sym.kind {
		case .Slice:         return 16, 8, true
		case .Dynamic_Array: return 40, 8, true
		case .Map:           return 32, 8, true
		case .Multi_Pointer: return 8, 8, true
		case .Fixed_Array:
			if cnt, cok := strconv.parse_int(strings.trim_space(v.len_str)); cok && cnt >= 0 {
				es, ea, eok := _eval_type_str_size_align(ctx, v.elem_str, depth + 1)
				if eok {
					stride := _align_up(es, max(ea, 1))
					if stride == 0 || cnt <= max(int) / stride {
						tot := cnt * stride
						if strings.has_prefix(ts, "#simd") {
							return tot, max(tot, max(ea, 1)), true
						}
						return tot, max(ea, 1), true
					}
				}
			}
		case .Matrix:
			r, rok := strconv.parse_int(strings.trim_space(v.rows_str))
			c, cok := strconv.parse_int(strings.trim_space(v.cols_str))
			es, ea, eok := _eval_type_str_size_align(ctx, v.elem_str, depth + 1)
			if rok && cok && eok {
				return _eval_matrix_size_align(r, c, es, ea, is_row_major = strings.has_prefix(ts, "#row_major"))
			}
		}

	case Sym_Procedure, Sym_Procedure_Group:
		return 8, 8, true

	case Sym_Union:
		explicit_al := 0
		if v.align_str != "" {
			av, aok := _parse_align_directive_str(ctx, v.align_str)
			if !aok do return 0, 1, false
			explicit_al = av
		}
		max_sz := 0
		max_al := 1
		for vs_str in v.variant_strs {
			vs, va, vok := _eval_type_str_size_align(ctx, vs_str, depth + 1)
			if !vok do return 0, 1, false
			max_sz = max(max_sz, vs)
			max_al = max(max_al, va)
		}
		single_nil_ptr := len(v.variant_strs) == 1 && _type_str_is_nil_opt_ptr(ctx, v.variant_strs[0])
		return _eval_union_layout(len(v.variant_strs), max_sz, max_al, v.kind, explicit_al, single_nil_ptr)
	}
	return 0, 1, false
}

@(private = "file")
_c_pkg_type_size_align :: proc(name: string) -> (size, align: int, ok: bool) {
	switch name {
	case "char", "schar", "uchar", "bool", "int8_t", "uint8_t":
		return 1, 1, true
	case "short", "ushort", "int16_t", "uint16_t":
		return 2, 2, true
	case "int", "uint", "long", "ulong", "float", "int32_t", "uint32_t":
		return 4, 4, true
	case "longlong", "ulonglong", "double", "size_t", "ssize_t", "ptrdiff_t", "intptr_t", "uintptr_t", "int64_t", "uint64_t":
		return 8, 8, true
	}
	return 0, 1, false
}

@(private = "file")
_eval_named_type :: proc(ctx: ^_Layout_Ctx, name: string, depth: int, skip_local: bool = false, pkg_qualifier: string = "") -> (size, align: int, ok: bool) {
	if pkg_qualifier == "" || pkg_qualifier == "builtin" {
		if bs, ba, bok := _builtin_type_size_align(name); bok {
			return bs, ba, true
		}
	}
	cache_key := pkg_qualifier != "" ? fmt.tprintf("%s.%s", pkg_qualifier, name) : (ctx.in_foreign_pkg ? fmt.tprintf("%s::%s", ctx.pkg_dir_key, name) : name)
	if cached, has_c := ctx.cache[cache_key]; has_c {
		return cached[0], cached[1], cached[1] > 0
	}
	if ctx.in_progress[cache_key] || depth > 32 do return 0, 1, false
	if !skip_local && !ctx.in_foreign_pkg {
		if te, has_l := ctx.local_types[name]; has_l {
			ctx.in_progress[cache_key] = true
			sz, al, tok := _eval_type_size_align(ctx, te, depth + 1)
			delete_key(&ctx.in_progress, cache_key)
			if tok {
				ctx.cache[cache_key] = {sz, al}
				return sz, al, true
			}
		}
	}
	// Resolve cross-file / cross-package types (`CompData`, `Asset_GUID`, enums, etc.) via RAM `Package_Index`!
	if found_pkg, found_sym := _lookup_indexed_symbol(ctx, name, skip_local, pkg_qualifier); found_pkg != nil {
		defer index_release_package(found_pkg)
		ctx.in_progress[cache_key] = true
		prev_pkg_key := ctx.pkg_dir_key
		prev_cur_dir := ctx.cur_dir
		prev_foreign := ctx.in_foreign_pkg
		if found_pkg.dir_path != "" {
			fk := canonical_path_key(found_pkg.dir_path, context.temp_allocator)
			if fk != "" && fk != ctx.pkg_dir_key {
				ctx.pkg_dir_key = fk
				ctx.cur_dir     = found_pkg.dir_path
				ctx.in_foreign_pkg = true
			}
		}
		sz, al, sok := _eval_symbol_size_align(ctx, found_sym, depth + 1)
		ctx.pkg_dir_key = prev_pkg_key
		ctx.cur_dir     = prev_cur_dir
		ctx.in_foreign_pkg = prev_foreign
		delete_key(&ctx.in_progress, cache_key)
		if sok {
			ctx.cache[cache_key] = {sz, al}
			return sz, al, true
		}
	}
	// Resolve standard `core:c` FFI types (`c.int`, `c.size_t`, etc.) cleanly even when `core:c` isn't indexed on disk.
	is_c_pkg := pkg_qualifier == "c"
	if !is_c_pkg && pkg_qualifier != "" {
		if dir, has_dir := ctx.import_dirs[pkg_qualifier]; has_dir && strings.has_suffix(dir, "/core/c") {
			is_c_pkg = true
		}
	}
	if is_c_pkg {
		if cs, ca, cok := _c_pkg_type_size_align(name); cok {
			ctx.cache[cache_key] = {cs, ca}
			return cs, ca, true
		}
	}
	return 0, 1, false
}

@(private = "file")
_bitset_span_size_align :: proc(span: int) -> (size, align: int, ok: bool) {
	if span <= 0   do return 0, 1, true
	if span <= 8   do return 1, 1, true
	if span <= 16  do return 2, 2, true
	if span <= 32  do return 4, 4, true
	if span <= 64  do return 8, 8, true
	if span <= 128 do return 16, 16, true
	return 0, 1, false
}

@(private = "file")
_eval_enum_symbol_span :: proc(se: Sym_Enum) -> (span: int, ok: bool) {
	if len(se.members) == 0 do return 0, true
	min_v, max_v, next_v := max(int), min(int), 0
	for m in se.members {
		cur_v := next_v
		if m.value_str != "" {
			clean, _ := strings.replace_all(strings.trim_space(m.value_str), "_", "", context.temp_allocator)
			pv, pok := strconv.parse_int(clean)
			if !pok do return 0, false
			cur_v = pv
		}
		if cur_v < min_v do min_v = cur_v
		if cur_v > max_v do max_v = cur_v
		next_v = cur_v + 1
	}
	return max_v - min_v + 1, true
}

@(private = "file")
_eval_bitset_named_enum :: proc(ctx: ^_Layout_Ctx, name: string, skip_local: bool = false, pkg_qualifier: string = "") -> (size, align: int, ok: bool) {
	if !skip_local {
		if te, exists := ctx.local_types[name]; exists && te != nil {
			if et, is_et := te.derived_expr.(^ast.Enum_Type); is_et {
				if len(et.fields) == 0 do return 0, 1, true
				min_v, max_v, next_v := max(int), min(int), 0
				for ef in et.fields {
					if ef == nil do continue
					cur_v := next_v
					if fv, is_fv := ef.derived_expr.(^ast.Field_Value); is_fv {
						pv, pok := _parse_int_const_expr(ctx, fv.value)
						if !pok do return 0, 1, false
						cur_v = pv
					}
					if cur_v < min_v do min_v = cur_v
					if cur_v > max_v do max_v = cur_v
					next_v = cur_v + 1
				}
				return _bitset_span_size_align(max_v - min_v + 1)
			}
		}
	}
	if found_pkg, found_sym := _lookup_indexed_symbol(ctx, name, skip_local, pkg_qualifier); found_pkg != nil {
		defer index_release_package(found_pkg)
		if se, is_se := found_sym.value.(Sym_Enum); is_se {
			if span, sok := _eval_enum_symbol_span(se); sok {
				return _bitset_span_size_align(span)
			}
		}
	}
	return 0, 1, false
}

@(private = "file")
_eval_bitset_elem_str_size_align :: proc(ctx: ^_Layout_Ctx, raw: string) -> (size, align: int, ok: bool) {
	s := strings.trim_space(raw)
	if s == "" do return 0, 1, false
	if idx := strings.index(s, "..="); idx >= 0 {
		lo, lok := strconv.parse_int(strings.trim_space(s[:idx]))
		hi, hok := strconv.parse_int(strings.trim_space(s[idx + 3:]))
		if lok && hok do return _bitset_span_size_align(hi - lo + 1)
		return 0, 1, false
	}
	if idx := strings.index(s, "..<"); idx >= 0 {
		lo, lok := strconv.parse_int(strings.trim_space(s[:idx]))
		hi, hok := strconv.parse_int(strings.trim_space(s[idx + 3:]))
		if lok && hok do return _bitset_span_size_align(hi - lo)
		return 0, 1, false
	}
	if dot := strings.last_index_byte(s, '.'); dot >= 0 && dot + 1 < len(s) {
		return _eval_bitset_named_enum(ctx, s[dot + 1:], skip_local = true, pkg_qualifier = strings.trim_space(s[:dot]))
	}
	return _eval_bitset_named_enum(ctx, s)
}

@(private = "file")
_eval_bitset_default_size_align :: proc(ctx: ^_Layout_Ctx, elem: ^ast.Expr) -> (size, align: int, ok: bool) {
	if elem == nil do return 0, 1, false
	#partial switch e in elem.derived_expr {
	case ^ast.Binary_Expr:
		if e.op.kind == .Range_Full || e.op.kind == .Range_Half {
			lo, lok := _parse_int_const_expr(ctx, e.left)
			hi, hok := _parse_int_const_expr(ctx, e.right)
			if !lok || !hok do return 0, 1, false
			span := (hi - lo + 1) if e.op.kind == .Range_Full else (hi - lo)
			return _bitset_span_size_align(span)
		}
	case ^ast.Ident:
		return _eval_bitset_named_enum(ctx, e.name)
	case ^ast.Selector_Expr:
		if e.field != nil {
			pkg_q := ""
			if e.expr != nil {
				if pid, is_pid := e.expr.derived_expr.(^ast.Ident); is_pid do pkg_q = pid.name
			}
			return _eval_bitset_named_enum(ctx, e.field.name, skip_local = true, pkg_qualifier = pkg_q)
		}
	}
	return 0, 1, false
}

@(private = "file")
_eval_struct_field_align_bounds :: proc(ctx: ^_Layout_Ctx, st: ^ast.Struct_Type) -> (min_fa, max_fa: int, ok: bool) {
	min_fa = 1
	max_fa = max(int)
	if st == nil do return min_fa, max_fa, true
	if st.min_field_align != nil {
		v, vok := _parse_int_const_expr(ctx, st.min_field_align)
		if !vok || v <= 0 do return 1, max(int), false
		min_fa = v
	}
	if st.max_field_align != nil {
		v, vok := _parse_int_const_expr(ctx, st.max_field_align)
		if !vok || v <= 0 do return 1, max(int), false
		max_fa = v
	}
	return min_fa, max_fa, true
}

@(private = "file")
_eval_struct_type_size_align :: proc(ctx: ^_Layout_Ctx, st: ^ast.Struct_Type, depth: int) -> (size, align: int, ok: bool) {
	if st == nil do return 0, 1, false
	explicit_al := 0
	if st.align != nil {
		av, aok := _parse_int_const_expr(ctx, st.align)
		if !aok || av <= 0 do return 0, 1, false
		explicit_al = av
	}
	min_fa, max_fa, bok := _eval_struct_field_align_bounds(ctx, st)
	if !bok do return 0, 1, false
	off := 0
	max_al := 1
	max_union_sz := 0
	if st.fields != nil {
		for fld in st.fields.list {
			if fld == nil || fld.type == nil do continue
			fs, fa, fok := _eval_type_size_align(ctx, fld.type, depth + 1)
			if !fok do return 0, 1, false
			cnt := max(len(fld.names), 1)
			eff_al := st.is_packed ? 1 : clamp(max(fa, 1), min_fa, max_fa)
			for _ in 0 ..< cnt {
				if st.is_raw_union {
					max_union_sz = max(max_union_sz, fs)
					max_al = max(max_al, eff_al)
				} else {
					off = _align_up(off, eff_al)
					off += fs
					max_al = max(max_al, eff_al)
				}
			}
		}
	}
	final_al := st.is_packed ? max(1, explicit_al) : max(max_al, explicit_al)
	raw_sz := st.is_raw_union ? max_union_sz : off
	return _align_up(raw_sz, final_al), final_al, true
}

@(private = "file")
_compute_optimal_packed_size :: proc(fields: []Struct_Field_Layout, explicit_align: int) -> int {
	if len(fields) == 0 do return 0
	Item :: struct { size, align: int, pinned: bool, orig: int }
	items := make([]Item, len(fields), context.temp_allocator)
	max_al := max(explicit_align, 1)
	leading_using := true
	for f, i in fields {
		if !f.is_using do leading_using = false
		is_pinned := leading_using && f.is_using
		if f.unknown_size && !is_pinned do return 0
		items[i] = {size = f.size, align = max(f.align, 1), pinned = is_pinned, orig = i}
		max_al = max(max_al, items[i].align)
	}
	slice.sort_by(items, proc(a, b: Item) -> bool {
		if a.pinned != b.pinned do return a.pinned
		if a.pinned && b.pinned do return a.orig < b.orig
		if a.align != b.align   do return a.align > b.align
		if a.size != b.size     do return a.size > b.size
		return a.orig < b.orig
	})
	off := 0
	for it in items {
		off = _align_up(off, it.align)
		off += it.size
	}
	return _align_up(off, max_al)
}

// Computes exact memory layout, alignment, padding, and optimal field-order size for every
// top-level `struct` and `bit_field` declaration in `doc`.
// Finds the exact `{` and `}` offsets of a `^ast.Struct_Type` body, preferring AST offsets
// when populated and falling back to a comment-/string-aware scan from `st.pos.offset`.
@(private = "file")
_find_struct_body_braces :: proc(src: string, st: ^ast.Struct_Type) -> (open_off, close_off: int) {
	n := len(src)
	if n == 0 || st == nil do return 0, 0
	if st.fields != nil && st.fields.open.offset > 0 && st.fields.open.offset < n && src[st.fields.open.offset] == '{' {
		open_off = st.fields.open.offset
	} else {
		i := clamp(st.pos.offset, 0, n)
		in_line_c, in_blk_c, in_dq, in_sq, in_bt, esc := false, false, false, false, false, false
		for i < n {
			ch := src[i]
			if in_line_c { if ch == '\n' { in_line_c = false }; i += 1; continue }
			if in_blk_c  { if ch == '*' && i + 1 < n && src[i + 1] == '/' { in_blk_c = false; i += 2 } else { i += 1 }; continue }
			if esc       { esc = false; i += 1; continue }
			if in_bt     { if ch == '`' { in_bt = false }; i += 1; continue }
			if in_dq     { if ch == '\\' { esc = true } else if ch == '"' { in_dq = false }; i += 1; continue }
			if in_sq     { if ch == '\\' { esc = true } else if ch == '\'' { in_sq = false }; i += 1; continue }
			if ch == '/' && i + 1 < n && src[i + 1] == '/' { in_line_c = true; i += 2; continue }
			if ch == '/' && i + 1 < n && src[i + 1] == '*' { in_blk_c = true; i += 2; continue }
			if ch == '`' { in_bt = true; i += 1; continue }
			if ch == '"' { in_dq = true; i += 1; continue }
			if ch == '\'' { in_sq = true; i += 1; continue }
			if ch == '{' do break
			i += 1
		}
		open_off = i
	}
	if st.fields != nil && st.fields.close.offset >= open_off && st.fields.close.offset < n && src[st.fields.close.offset] == '}' {
		close_off = st.fields.close.offset
	} else {
		c := clamp(st.end.offset - 1, open_off, max(n - 1, 0))
		for c > open_off && src[c] != '}' {
			c -= 1
		}
		close_off = c
	}
	return open_off, close_off
}

compute_struct_layouts :: proc(
	doc:       ^Document,
	idx:       ^Package_Index = nil,
	allocator: runtime.Allocator = context.temp_allocator,
	file_path: string = "",
) -> []Struct_Layout_Report {
	if doc == nil || len(doc.ast_file.decls) == 0 do return nil

	cur_dir := ""
	if file_path != "" {
		cur_dir = filepath.dir(file_path)
	} else if doc.path != "" {
		cur_dir = filepath.dir(doc.path)
	}
	pkg_key := cur_dir != "" ? canonical_path_key(cur_dir, context.temp_allocator) : ""
	import_dirs     := make(map[string]string, len(doc.imports), context.temp_allocator)
	import_raw_dirs := make(map[string]string, len(doc.imports), context.temp_allocator)
	if idx != nil && idx.initialized {
		for imp in doc.imports {
			if imp.alias == "" do continue
			if idir, ok_id := index_resolve_import_dir(idx, imp.full_path, cur_dir, context.temp_allocator); ok_id && idir != "" {
				import_dirs[imp.alias]     = canonical_path_key(idir, context.temp_allocator)
				import_raw_dirs[imp.alias] = idir
			}
		}
	}
	ctx := _Layout_Ctx{
		src             = doc.src,
		local_types     = make(map[string]^ast.Expr, 16, context.temp_allocator),
		local_ints      = make(map[string]int, 16, context.temp_allocator),
		import_dirs     = import_dirs,
		import_raw_dirs = import_raw_dirs,
		cache           = make(map[string][2]int, 16, context.temp_allocator),
		in_progress     = make(map[string]bool, 8, context.temp_allocator),
		idx             = idx,
		pkg_dir_key     = pkg_key,
		cur_dir         = cur_dir,
	}

	// Pass 1: register all local type aliases, structs, bit_fields, enums, and int constants
	for decl in doc.ast_file.decls {
		if decl == nil do continue
		vd, is_vd := decl.derived_stmt.(^ast.Value_Decl)
		if !is_vd || vd.is_mutable || len(vd.names) == 0 || len(vd.values) == 0 do continue
		id, is_id := vd.names[0].derived_expr.(^ast.Ident)
		if !is_id || id.name == "" do continue
		val := vd.values[0]
		if val == nil do continue
		if iv, iok := _parse_int_const_expr(&ctx, val); iok {
			ctx.local_ints[id.name] = iv
		} else {
			ctx.local_types[id.name] = val
		}
	}

	out := make([dynamic]Struct_Layout_Report, 0, 8, allocator)

	// Pass 2: build detailed field-by-field layout reports for every `struct` and `bit_field`
	for decl in doc.ast_file.decls {
		if decl == nil do continue
		vd, is_vd := decl.derived_stmt.(^ast.Value_Decl)
		if !is_vd || vd.is_mutable || len(vd.names) == 0 || len(vd.values) == 0 do continue
		id, is_id := vd.names[0].derived_expr.(^ast.Ident)
		if !is_id || id.name == "" do continue
		val := vd.values[0]
		if val == nil do continue

		if st, is_st := val.derived_expr.(^ast.Struct_Type); is_st {
			open_brace_off, close_brace_off := _find_struct_body_braces(doc.src, st)
			rep := Struct_Layout_Report{
				name           = strings.clone(id.name, allocator),
				line           = max(vd.pos.line, 1),
				end_line       = max(vd.end.line, max(vd.pos.line, 1)),
				decl_start_off = vd.pos.offset,
				decl_end_off   = vd.end.offset,
				body_open_off  = open_brace_off,
				body_close_off = close_brace_off,
				is_packed      = st.is_packed,
				is_raw_union   = st.is_raw_union,
			}
			has_unknown := false
			has_unknown_movable := false
			if st.align != nil {
				if av, aok := _parse_int_const_expr(&ctx, st.align); aok && av > 0 {
					rep.explicit_align = av
				} else {
					has_unknown = true
					has_unknown_movable = true
				}
			}
			min_fa, max_fa, bounds_ok := _eval_struct_field_align_bounds(&ctx, st)
			if !bounds_ok {
				has_unknown = true
				has_unknown_movable = true
			}

			flist := make([dynamic]Struct_Field_Layout, 0, st.fields != nil ? len(st.fields.list) : 0, allocator)
			off := 0
			max_al := 1
			data_sum := 0
			int_pad := 0
			max_union_sz := 0
			leading_using_chain := true

			if st.fields != nil {
				for fld in st.fields.list {
					if fld == nil || fld.type == nil do continue
					tstr := strings.trim_space(ast_slice(doc.src, fld.type))
					is_u := (.Using in fld.flags) || (.Subtype in fld.flags)
					if !is_u do leading_using_chain = false
					is_pinned_using := leading_using_chain && is_u
					fs, fa, fok := _eval_type_size_align(&ctx, fld.type, 0)
					if !fok {
						has_unknown = true
						if !is_pinned_using {
							has_unknown_movable = true
						}
						fs = 0
						fa = 1
					}
					eff_al := st.is_packed ? 1 : clamp(max(fa, 1), min_fa, max_fa)
					fline := max(fld.pos.line, rep.line)
					if len(fld.names) == 0 {
						pad_b := 0
						foff := 0
						if st.is_raw_union {
							max_union_sz = max(max_union_sz, fs)
						} else {
							aligned := _align_up(off, eff_al)
							pad_b = aligned - off
							int_pad += pad_b
							foff = aligned
							off = aligned + fs
							data_sum += fs
						}
						max_al = max(max_al, eff_al)
						append(&flist, Struct_Field_Layout{
							name         = strings.clone("_", allocator),
							type_str     = strings.clone(tstr, allocator),
							offset       = foff,
							size         = fs,
							align        = eff_al,
							pad_before   = pad_b,
							line         = fline,
							unknown_size = !fok,
							is_using     = is_u,
						})
					} else {
						for nm_e in fld.names {
							fname := strings.trim_space(ast_slice(doc.src, nm_e))
							if fname == "" do fname = "_"
							pad_b := 0
							foff := 0
							if st.is_raw_union {
								max_union_sz = max(max_union_sz, fs)
							} else {
								aligned := _align_up(off, eff_al)
								pad_b = aligned - off
								int_pad += pad_b
								foff = aligned
								off = aligned + fs
								data_sum += fs
							}
							max_al = max(max_al, eff_al)
							append(&flist, Struct_Field_Layout{
								name         = strings.clone(fname, allocator),
								type_str     = strings.clone(tstr, allocator),
								offset       = foff,
								size         = fs,
								align        = eff_al,
								pad_before   = pad_b,
								line         = max(nm_e.pos.line, fline),
								unknown_size = !fok,
								is_using     = is_u,
							})
						}
					}
				}
			}

			final_al := st.is_packed ? max(1, rep.explicit_align) : max(max_al, rep.explicit_align)
			raw_sz := st.is_raw_union ? max_union_sz : off
			tot_sz := _align_up(raw_sz, final_al)
			tail_pad := st.is_raw_union ? 0 : max(tot_sz - raw_sz, 0)

			rep.alignment                  = final_al
			rep.total_size                 = tot_sz
			rep.data_bytes                 = st.is_raw_union ? max_union_sz : data_sum
			rep.internal_pad_bytes         = st.is_raw_union ? 0 : int_pad
			rep.tail_pad_bytes             = tail_pad
			rep.total_pad_bytes            = rep.internal_pad_bytes + rep.tail_pad_bytes
			rep.has_unknown_fields         = has_unknown
			rep.has_unknown_movable_fields = has_unknown_movable
			if len(flist) == 0 {
				delete(flist)
				rep.fields = nil
			} else {
				rep.fields = flist[:]
			}
			if !st.is_packed && !st.is_raw_union && !has_unknown_movable && len(rep.fields) >= 2 {
				rep.optimal_reordered_size = _compute_optimal_packed_size(rep.fields, rep.explicit_align)
			} else {
				rep.optimal_reordered_size = tot_sz
			}
			append(&out, rep)

		} else if bf, is_bf := val.derived_expr.(^ast.Bit_Field_Type); is_bf {
			// Skip syntactically invalid `bit_field { ... }` missing a backing integer type (avoids bogus 8-byte pill!)
			if bf.backing_type == nil do continue
			bstr := strings.trim_space(ast_slice(doc.src, bf.backing_type))
			bsz, bal, bok := _eval_type_size_align(&ctx, bf.backing_type, 0)
			if !bok do continue
			flist := make([dynamic]Struct_Field_Layout, 0, len(bf.fields), allocator)
			bit_cur := 0
			for bff in bf.fields {
				if bff == nil do continue
				fname := strings.trim_space(ast_slice(doc.src, bff.name))
				tstr  := strings.trim_space(ast_slice(doc.src, bff.type))
				bw, bw_ok := _parse_int_const_expr(&ctx, bff.bit_size)
				if !bw_ok || bw <= 0 do bw = 1
				append(&flist, Struct_Field_Layout{
					name       = strings.clone(fname, allocator),
					type_str   = strings.clone(tstr, allocator),
					offset     = bit_cur / 8,
					bit_offset = bit_cur,
					bit_width  = bw,
					size       = (bw + 7) / 8,
					align      = 1,
					line       = max(bff.pos.line, max(vd.pos.line, 1)),
				})
				bit_cur += bw
			}
			bf_fields: []Struct_Field_Layout = nil
			if len(flist) == 0 {
				delete(flist)
			} else {
				bf_fields = flist[:]
			}
			cap_bits := bsz * 8
			append(&out, Struct_Layout_Report{
				name                   = strings.clone(id.name, allocator),
				line                   = max(vd.pos.line, 1),
				end_line               = max(vd.end.line, max(vd.pos.line, 1)),
				decl_start_off         = vd.pos.offset,
				decl_end_off           = vd.end.offset,
				body_open_off          = bf.open.offset,
				body_close_off         = bf.close.offset,
				is_bit_field           = true,
				backing_type           = strings.clone(bstr, allocator),
				total_size             = bsz,
				alignment              = bal,
				data_bytes             = (bit_cur + 7) / 8,
				total_pad_bytes        = max(bsz - (bit_cur + 7) / 8, 0),
				optimal_reordered_size = bsz,
				used_bits              = bit_cur,
				capacity_bits          = cap_bits,
				fields                 = bf_fields,
			})
		}
	}

	if len(out) == 0 {
		delete(out)
		return nil
	}
	return out[:]
}

destroy_struct_layout_reports :: proc(reports: []Struct_Layout_Report, allocator: runtime.Allocator = context.allocator) {
	for r in reports {
		if r.name != ""         do delete(r.name, allocator)
		if r.backing_type != "" do delete(r.backing_type, allocator)
		for f in r.fields {
			if f.name != ""     do delete(f.name, allocator)
			if f.type_str != "" do delete(f.type_str, allocator)
		}
		if raw_data(r.fields) != nil do delete(r.fields, allocator)
	}
	if raw_data(reports) != nil do delete(reports, allocator)
}

// Convenience helper: parses `src` in a temporary arena and computes all `Struct_Layout_Report`s.
compute_struct_layouts_from_source :: proc(
	src:       string,
	idx:       ^Package_Index = nil,
	allocator: runtime.Allocator = context.temp_allocator,
	file_path: string = "",
) -> []Struct_Layout_Report {
	if strings.trim_space(src) == "" do return nil
	doc: Document
	if !document_init(&doc, file_path != "" ? file_path : "layout.odin", context.temp_allocator) do return nil
	defer document_destroy(&doc, context.temp_allocator)
	_ = document_update(&doc, src, 1)
	return compute_struct_layouts(&doc, idx, allocator, file_path)
}

// Reorders fields inside a normal `struct { ... }` by descending alignment & size
// using AST field byte spans so multi-line fields, tags, doc comments, and inline `//`
// comments stay 100% intact with zero syntax errors! Leading `using` base fields remain
// pinned at offset 0 for ECS/subtype layout safety.
build_pack_struct_fields_edit :: proc(
	src:        string,
	report:     Struct_Layout_Report,
	allocator:  runtime.Allocator = context.temp_allocator,
	force_sort: bool = false,
) -> (patched: string, ok: bool) {
	if report.is_bit_field || report.is_packed || report.is_raw_union || report.has_unknown_movable_fields {
		return "", false
	}
	if !force_sort && report.optimal_reordered_size >= report.total_size {
		return "", false
	}
	if len(report.fields) < 2 {
		return "", false
	}
	open_o  := clamp(report.body_open_off, 0, len(src))
	close_o := clamp(report.body_close_off, open_o, len(src))
	if open_o >= close_o || src[open_o] != '{' || close_o >= len(src) || src[close_o] != '}' {
		return "", false
	}

	// Parse `src` AST to locate the exact `^ast.Struct_Type` matching `open_o`
	doc: Document
	if !document_init(&doc, "pack.odin", context.temp_allocator) do return "", false
	defer document_destroy(&doc, context.temp_allocator)
	_ = document_update(&doc, src, 1)

	_Find_St :: struct {
		src:       string,
		want_open: int,
		found:     ^ast.Struct_Type,
	}
	fst := _Find_St{src = src, want_open = open_o}
	fv := ast.Visitor{
		data = &fst,
		visit = proc(vis: ^ast.Visitor, n: ^ast.Node) -> ^ast.Visitor {
			if n == nil do return nil
			c := (^_Find_St)(vis.data)
			if c.found != nil do return nil
			if st, is_st := n.derived.(^ast.Struct_Type); is_st && st.fields != nil {
				bo, _ := _find_struct_body_braces(c.src, st)
				if bo == c.want_open {
					c.found = st
					return nil
				}
			}
			return vis
		},
	}
	for decl in doc.ast_file.decls {
		if decl != nil do ast.walk(&fv, decl)
	}
	if fst.found == nil || fst.found.fields == nil || len(fst.found.fields.list) < 2 {
		return "", false
	}

	// Helper: guarantee a trailing `,` on a field declaration right BEFORE any trailing `//` or `/*` comment!
	_ensure_field_comma :: proc(text: string, alloc: runtime.Allocator) -> string {
		code_end := len(text)
		for code_end > 0 && (text[code_end - 1] == ' ' || text[code_end - 1] == '\t' || text[code_end - 1] == '\r' || text[code_end - 1] == '\n') {
			code_end -= 1
		}
		// Scan full `text[:code_end]` from index 0 tracking strings, `//` comments, and nested
		// multi-line `/* ... */` block comments so we always find the true end of code tokens.
		last_code_end := 0
		in_dq, in_sq, in_bt, esc, in_line_c := false, false, false, false, false
		block_depth := 0
		for i := 0; i < code_end; i += 1 {
			ch := text[i]
			if in_line_c {
				if ch == '\n' { in_line_c = false }
				continue
			}
			if block_depth > 0 {
				if ch == '/' && i + 1 < code_end && text[i + 1] == '*' {
					block_depth += 1
					i += 1
				} else if ch == '*' && i + 1 < code_end && text[i + 1] == '/' {
					block_depth -= 1
					i += 1
				}
				continue
			}
			if esc { esc = false; last_code_end = i + 1; continue }
			if in_bt { if ch == '`' { in_bt = false }; last_code_end = i + 1; continue }
			if in_dq { if ch == '\\' { esc = true } else if ch == '"' { in_dq = false }; last_code_end = i + 1; continue }
			if in_sq { if ch == '\\' { esc = true } else if ch == '\'' { in_sq = false }; last_code_end = i + 1; continue }
			if ch == '`' { in_bt = true; last_code_end = i + 1; continue }
			if ch == '"' { in_dq = true; last_code_end = i + 1; continue }
			if ch == '\'' { in_sq = true; last_code_end = i + 1; continue }
			if ch == '/' && i + 1 < code_end {
				if text[i + 1] == '/' {
					in_line_c = true
					i += 1
					continue
				}
				if text[i + 1] == '*' {
					block_depth = 1
					i += 1
					continue
				}
			}
			if ch != ' ' && ch != '\t' && ch != '\r' && ch != '\n' {
				last_code_end = i + 1
			}
		}
		ins_at := last_code_end
		if ins_at > 0 && text[ins_at - 1] == ',' {
			return text
		}
		return strings.concatenate({text[:ins_at], ",", text[ins_at:]}, alloc)
	}

	Field_Span :: struct {
		text:            string,
		align:           int,
		size:            int,
		orig:            int,
		is_pinned_using: bool,
	}

	// Computes a field's true source start offset INCLUDING any leading field-prefix tokens
	// (`using`, `#subtype`, `#soa_split`, etc.) that Odin's parser places before `fld.pos.offset`.
	_field_true_start_off :: proc(src: string, fld: ^ast.Field, min_off, max_off: int) -> int {
		s := clamp(fld.pos.offset, min_off, max_off)
		if fld.docs != nil && fld.docs.pos.offset >= min_off && fld.docs.pos.offset < s {
			s = fld.docs.pos.offset
		}
		if fld.flags != {} {
			cur := s
			for {
				ws := cur
				for ws > min_off && (src[ws - 1] == ' ' || src[ws - 1] == '\t') {
					ws -= 1
				}
				tok_end := ws
				for ws > min_off {
					ch := src[ws - 1]
					if (ch >= 'a' && ch <= 'z') || (ch >= 'A' && ch <= 'Z') || (ch >= '0' && ch <= '9') || ch == '_' || ch == '#' {
						ws -= 1
					} else {
						break
					}
				}
				if ws >= tok_end do break
				tok := src[ws:tok_end]
				if tok == "using" || tok == "#subtype" || tok == "#soa_split" || tok == "#any_int" ||
				   tok == "#no_alias" || tok == "#c_vararg" || tok == "#const" || tok == "#by_ptr" {
					cur = ws
				} else {
					break
				}
			}
			if cur < s do s = cur
		}
		return s
	}

	flist := fst.found.fields.list
	spans := make([dynamic]Field_Span, 0, len(flist), context.temp_allocator)
	first_fld_start := close_o
	for f0 in flist {
		if f0 == nil || f0.type == nil do continue
		first_fld_start = _field_true_start_off(src, f0, open_o + 1, close_o)
		break
	}
	// Preserve any inline comment on the `{` opening line without swallowing single-line fields!
	open_line_end := open_o + 1
	for open_line_end < first_fld_start && src[open_line_end] != '\n' && src[open_line_end] != '\r' {
		open_line_end += 1
	}
	open_tail := strings.trim_right(src[open_o + 1 : open_line_end], " \t")
	prev_end := open_line_end
	if prev_end < close_o && src[prev_end] == '\r' do prev_end += 1
	if prev_end < close_o && src[prev_end] == '\n' do prev_end += 1
	is_single_line_body := strings.index_byte(src[open_o:close_o], '\n') < 0

	leading_using_chain := true
	rep_cursor := 0
	for fld, fi in flist {
		if fld == nil || fld.type == nil do continue
		s_off := _field_true_start_off(src, fld, open_o + 1, close_o)
		// Extend backward to start of line (indentation) without crossing `prev_end`
		for s_off > prev_end && src[s_off - 1] != '\n' {
			s_off -= 1
		}
		// Refuse lossless-risk rewrites if standalone detached comments exist between fields!
		if s_off > prev_end && strings.trim_space(src[prev_end:s_off]) != "" {
			return "", false
		}
		e_off := clamp(fld.end.offset, s_off, close_o)
		if fld.comment != nil && fld.comment.end.offset > e_off && fld.comment.end.offset <= close_o {
			e_off = fld.comment.end.offset
		}
		// Consume optional trailing `,` and same-line comment/whitespace up to `\n` (not crossing next field)
		next_limit := close_o
		for nfi := fi + 1; nfi < len(flist); nfi += 1 {
			nf := flist[nfi]
			if nf == nil || nf.type == nil do continue
			next_limit = _field_true_start_off(src, nf, e_off, close_o)
			break
		}
		for e_off < next_limit && src[e_off] != '\n' && src[e_off] != '\r' {
			e_off += 1
		}
		raw_txt := strings.trim_right(src[s_off:e_off], "\r\n")
		if is_single_line_body || (s_off > open_o + 1 && src[s_off - 1] != '\n') {
			raw_txt = fmt.tprintf("\t%s", strings.trim_space(raw_txt))
		}
		prev_end = e_off
		if prev_end < close_o && src[prev_end] == '\r' do prev_end += 1
		if prev_end < close_o && src[prev_end] == '\n' do prev_end += 1

		// Exact lockstep AST field -> report.fields alignment/size lookup (handles single-line & grouped fields!)
		n_entries := max(len(fld.names), 1)
		align_v := 1
		size_v  := 0
		for k in 0 ..< n_entries {
			if rep_cursor + k < len(report.fields) {
				rf := report.fields[rep_cursor + k]
				align_v = max(align_v, rf.align)
				size_v  = max(size_v, rf.size)
			}
		}
		rep_cursor += n_entries

		fld_is_pinned := (.Using in fld.flags) || (.Subtype in fld.flags)
		if !fld_is_pinned do leading_using_chain = false
		append(&spans, Field_Span{
			text            = _ensure_field_comma(raw_txt, context.temp_allocator),
			align           = align_v,
			size            = size_v,
			orig            = fi,
			is_pinned_using = leading_using_chain && fld_is_pinned,
		})
	}
	if len(spans) < 2 do return "", false

	// Preserve any trailing non-field comments between the last field and `}`
	trailing_comments := ""
	if prev_end < close_o {
		rem := src[prev_end:close_o]
		if strings.trim_space(rem) != "" {
			trailing_comments = strings.trim_right(rem, " \t\r\n")
		}
	}

	slice.sort_by(spans[:], proc(a, b: Field_Span) -> bool {
		if a.is_pinned_using != b.is_pinned_using do return a.is_pinned_using
		if a.is_pinned_using && b.is_pinned_using do return a.orig < b.orig
		if a.align != b.align do return a.align > b.align
		if a.size != b.size   do return a.size > b.size
		return a.orig < b.orig
	})

	sb := strings.builder_make(0, len(src) + 32, allocator)
	strings.write_string(&sb, src[:open_o + 1])
	if open_tail != "" {
		strings.write_string(&sb, open_tail)
	}
	strings.write_byte(&sb, '\n')
	for sp in spans {
		strings.write_string(&sb, sp.text)
		strings.write_byte(&sb, '\n')
	}
	if trailing_comments != "" {
		strings.write_string(&sb, trailing_comments)
		strings.write_byte(&sb, '\n')
	}
	// Preserve closing brace indentation if any existed before `}`
	inner := src[open_o + 1 : close_o]
	last_nl := strings.last_index_byte(inner, '\n')
	if last_nl >= 0 && last_nl + 1 < len(inner) {
		ws := inner[last_nl + 1:]
		all_ws := true
		for i in 0 ..< len(ws) {
			if ws[i] != ' ' && ws[i] != '\t' { all_ws = false; break }
		}
		if all_ws do strings.write_string(&sb, ws)
	}
	strings.write_string(&sb, src[close_o:])
	return strings.to_string(sb), true
}

// Formats a concise non-intrusive EOL summary pill for a struct/bit_field header line.
format_struct_layout_pill :: proc(r: Struct_Layout_Report, allocator := context.temp_allocator) -> string {
	_bu :: #force_inline proc(n: int) -> string { return n == 1 ? "byte" : "bytes" }
	if r.is_bit_field {
		return fmt.aprintf("%d %s · %d/%d bits", r.total_size, _bu(r.total_size), r.used_bits, r.capacity_bits, allocator = allocator)
	}
	q := r.has_unknown_fields ? "+" : ""
	sz_u := r.has_unknown_fields ? "bytes" : _bu(r.total_size)
	if r.total_pad_bytes > 0 {
		if r.optimal_reordered_size > 0 && r.optimal_reordered_size < r.total_size {
			return fmt.aprintf("%d%s %s · align %d · %d %s pad (-> %d %s)",
				r.total_size, q, sz_u, r.alignment, r.total_pad_bytes, _bu(r.total_pad_bytes), r.optimal_reordered_size, _bu(r.optimal_reordered_size), allocator = allocator)
		}
		return fmt.aprintf("%d%s %s · align %d · %d %s pad",
			r.total_size, q, sz_u, r.alignment, r.total_pad_bytes, _bu(r.total_pad_bytes), allocator = allocator)
	}
	return fmt.aprintf("%d%s %s · align %d", r.total_size, q, sz_u, r.alignment, allocator = allocator)
}
