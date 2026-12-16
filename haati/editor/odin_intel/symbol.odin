package odin_intel

// =============================================================================
// RICH ODIN SYMBOL MODEL (`symbol.odin`)
// =============================================================================
// Full typed symbol representation for AST indexing, overload resolution,
// polymorphic substitution, cross-package `using` flattening, and rich hover.
// All slices/strings inside indexed symbols live in their owning `Indexed_Package`
// `virtual.Arena` (or caller's `temp_allocator` for ephemeral resolved types).

import "base:runtime"
import "core:fmt"
import "core:odin/ast"
import "core:strings"

Symbol_Kind :: enum u8 {
	Unknown = 0,
	Package,
	Procedure,
	Procedure_Group,
	Struct,
	Bit_Field,
	Union,
	Enum,
	Enum_Member,
	Bit_Set,
	Slice,
	Dynamic_Array,
	Fixed_Array,
	Multi_Pointer,
	Map,
	Matrix,
	Type_Alias,
	Basic,
	Variable,
	Constant,
	Parameter,
	Field,
	Generic_Param,
	Untyped,
}

Symbol_Flag :: enum u8 {
	Distinct,
	Private_File,
	Private_Package,
	Using,
	Mutable,
	Builtin,
	Poly,
	Deprecated,
	Variadic,
}
Symbol_Flags :: bit_set[Symbol_Flag]

Struct_Field_Sym :: struct {
	name:      string,
	type_str:  string,
	type_expr: ^ast.Expr,
	default_s: string,
	doc:       string,
	is_using:  bool,
	line:      int,
	col:       int,
	offset:    int,
	bit_size:  string, // Non-empty for `bit_field` members
}

Proc_Param_Sym :: struct {
	name:        string,
	type_str:    string,
	type_expr:   ^ast.Expr,
	default_str: string,
	is_variadic: bool,
	is_poly:     bool,
	is_using:    bool,
}

Sym_Struct :: struct {
	fields:              []Struct_Field_Sym,
	poly_names:          []string,
	poly_exprs:          []^ast.Expr,
	align_str:           string,
	min_field_align_str: string,
	max_field_align_str: string,
	is_raw_union:        bool,
	is_packed:           bool,
}

Sym_Bit_Field :: struct {
	backing_str:  string,
	backing_expr: ^ast.Expr,
	fields:       []Struct_Field_Sym,
}

Sym_Union :: struct {
	variants:     []^ast.Expr,
	variant_strs: []string,
	poly_names:   []string,
	kind:         ast.Union_Type_Kind,
	align_str:    string,
}

Sym_Enum :: struct {
	base_type: string,
	members:   []Enum_Member_Sym,
}

Enum_Member_Sym :: struct {
	name:      string,
	value_str: string,
	doc:       string,
	line:      int,
	col:       int,
	offset:    int,
}

Sym_Bit_Set :: struct {
	elem_str:       string,
	elem_expr:      ^ast.Expr,
	underlying_str: string,
}

Sym_Procedure :: struct {
	params:       []Proc_Param_Sym,
	results:      []Proc_Param_Sym,
	attributes:   []string,
	is_generic:   bool,
	is_diverging: bool,
	proc_type:    ^ast.Proc_Type,
}

Sym_Procedure_Group :: struct {
	member_names: []string,
	member_exprs: []^ast.Expr,
}

Sym_Container :: struct {
	elem_str:  string,
	elem_expr: ^ast.Expr,
	key_str:   string, // For `map[K]V`
	key_expr:  ^ast.Expr,
	len_str:   string, // For `[N]T` or `[dynamic; N]T`
	rows_str:  string, // For `matrix[R, C]T`
	cols_str:  string,
}

Sym_Basic :: struct {
	target_str:  string,
	target_expr: ^ast.Expr,
}

Sym_Variable :: struct {
	type_expr:   ^ast.Expr,
	value_expr:  ^ast.Expr,
	const_value: string,
	rhs_index:   int,
}

Sym_Package :: struct {
	dir_path:    string,
	import_path: string,
}

Symbol_Value :: union {
	Sym_Struct,
	Sym_Bit_Field,
	Sym_Union,
	Sym_Enum,
	Sym_Bit_Set,
	Sym_Procedure,
	Sym_Procedure_Group,
	Sym_Container,
	Sym_Basic,
	Sym_Variable,
	Sym_Package,
}

Symbol :: struct {
	name:          string,
	pkg_dir:       string, // Canonical dir path of owning package (empty for builtins/locals)
	pkg_name:      string, // Odin package identifier (e.g. "hot_api", "fmt")
	file_path:     string,
	line:          int,
	col:           int,
	offset:        int,
	doc:           string,
	type_str:      string,
	sig_str:       string,
	flags:         Symbol_Flags,
	kind:          Symbol_Kind,
	pointer_depth: int, // 0 = value, 1 = `^T`, 2 = `^^T`, ...
	value:         Symbol_Value,
	ast_node:      ^ast.Node,
	poly_bindings: map[string]^Symbol, // Scoped `$T` instantiations attached to this resolved symbol
}

// Formats a `Sym_Procedure` into a clean Odin signature string (`proc(a: int, b: f32 = 1.0) -> bool`).
format_proc_sig :: proc(sp: Sym_Procedure, allocator := context.temp_allocator) -> string {
	sb := strings.builder_make(0, 96, allocator)
	strings.write_string(&sb, "proc(")
	for p, i in sp.params {
		if i > 0 do strings.write_string(&sb, ", ")
		if p.is_using do strings.write_string(&sb, "using ")
		if p.name != "" {
			strings.write_string(&sb, p.name)
			if p.type_str != "" {
				strings.write_string(&sb, ": ")
				if p.is_variadic && !strings.has_prefix(p.type_str, "..") {
					strings.write_string(&sb, "..")
				}
				strings.write_string(&sb, p.type_str)
			}
		} else if p.type_str != "" {
			if p.is_variadic && !strings.has_prefix(p.type_str, "..") {
				strings.write_string(&sb, "..")
			}
			strings.write_string(&sb, p.type_str)
		}
		if p.default_str != "" {
			strings.write_string(&sb, " = ")
			strings.write_string(&sb, p.default_str)
		}
	}
	strings.write_byte(&sb, ')')
	if sp.is_diverging {
		strings.write_string(&sb, " -> !")
	} else if len(sp.results) == 1 {
		r := sp.results[0]
		strings.write_string(&sb, " -> ")
		if r.name != "" {
			strings.write_byte(&sb, '(')
			strings.write_string(&sb, r.name)
			if r.type_str != "" {
				strings.write_string(&sb, ": ")
				strings.write_string(&sb, r.type_str)
			}
			strings.write_byte(&sb, ')')
		} else {
			strings.write_string(&sb, r.type_str)
		}
	} else if len(sp.results) > 1 {
		strings.write_string(&sb, " -> (")
		for r, i in sp.results {
			if i > 0 do strings.write_string(&sb, ", ")
			if r.name != "" {
				strings.write_string(&sb, r.name)
				if r.type_str != "" {
					strings.write_string(&sb, ": ")
					strings.write_string(&sb, r.type_str)
				}
			} else {
				strings.write_string(&sb, r.type_str)
			}
		}
		strings.write_byte(&sb, ')')
	}
	return strings.to_string(sb)
}

// Formats a displayable type string respecting `pointer_depth` (`^State`, `^^Node`, etc.).
format_symbol_type :: proc(sym: Symbol, allocator := context.temp_allocator) -> string {
	base := sym.type_str
	if base == "" {
		#partial switch v in sym.value {
		case Sym_Procedure:
			base = format_proc_sig(v, context.temp_allocator)
		case Sym_Container:
			#partial switch sym.kind {
			case .Slice:         base = fmt.tprintf("[]%s", v.elem_str)
			case .Dynamic_Array: base = v.len_str != "" ? fmt.tprintf("[dynamic; %s]%s", v.len_str, v.elem_str) : fmt.tprintf("[dynamic]%s", v.elem_str)
			case .Fixed_Array:   base = fmt.tprintf("[%s]%s", v.len_str, v.elem_str)
			case .Multi_Pointer: base = fmt.tprintf("[^]%s", v.elem_str)
			case .Map:           base = fmt.tprintf("map[%s]%s", v.key_str, v.elem_str)
			case .Matrix:        base = fmt.tprintf("matrix[%s, %s]%s", v.rows_str, v.cols_str, v.elem_str)
			case:                base = sym.name
			}
		case:
			base = sym.name
		}
	}
	if sym.pointer_depth <= 0 {
		return strings.clone(base, allocator)
	}
	// Strip any redundant leading `^` already baked into `base` so pointer_depth is the single source of truth
	existing_carets := 0
	for existing_carets < len(base) && base[existing_carets] == '^' {
		existing_carets += 1
	}
	need_carets := max(sym.pointer_depth - existing_carets, 0)
	sb := strings.builder_make(0, len(base) + need_carets, allocator)
	for _ in 0 ..< need_carets {
		strings.write_byte(&sb, '^')
	}
	strings.write_string(&sb, base)
	return strings.to_string(sb)
}

// Extracts clean doc text from an Odin `^ast.Comment_Group`.
extract_comment_group_doc :: proc(cg: ^ast.Comment_Group, allocator: runtime.Allocator) -> string {
	if cg == nil || len(cg.list) == 0 do return ""
	sb := strings.builder_make(0, 128, allocator)
	for c, i in cg.list {
		txt := strings.trim_space(c.text)
		if strings.has_prefix(txt, "///") {
			txt = strings.trim_space(txt[3:])
		} else if strings.has_prefix(txt, "//") {
			txt = strings.trim_space(txt[2:])
		} else if strings.has_prefix(txt, "/*") && strings.has_suffix(txt, "*/") && len(txt) >= 4 {
			txt = strings.trim_space(txt[2 : len(txt) - 2])
		}
		if i > 0 do strings.write_byte(&sb, '\n')
		strings.write_string(&sb, txt)
	}
	return strings.trim_space(strings.to_string(sb))
}

// Normalizes whitespace inside an AST expression slice so multi-line types read cleanly.
compact_ast_expr_text :: proc(src: string, expr: ^ast.Node, allocator: runtime.Allocator) -> string {
	raw := strings.trim_space(ast_slice(src, expr))
	if len(raw) == 0 do return ""
	sb := strings.builder_make(0, len(raw), allocator)
	in_ws := false
	in_str := false
	for i in 0 ..< len(raw) {
		c := raw[i]
		if c == '"' && (i == 0 || raw[i - 1] != '\\') {
			in_str = !in_str
			strings.write_byte(&sb, c)
			in_ws = false
			continue
		}
		if !in_str && (c == ' ' || c == '\t' || c == '\r' || c == '\n') {
			if !in_ws {
				strings.write_byte(&sb, ' ')
				in_ws = true
			}
			continue
		}
		in_ws = false
		strings.write_byte(&sb, c)
	}
	return strings.to_string(sb)
}
