package gen_core

import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:odin/parser"
import "core:odin/ast"
import "core:slice"
import "core:strconv"
import "core:strings"

// ParsePackage parses a package from path. Returns (nil, false) on failure.
ParsePackage :: proc(pkg_path: string) -> (^ast.Package, bool) {
	pkg, ok := parser.parse_package_from_path(pkg_path)
	if !ok {
		fmt.eprintf("gen_core: failed to parse package '%s'\n", pkg_path)
		return nil, false
	}
	return pkg, true
}

_unquote_odin_string :: proc(raw: string) -> string {
	if len(raw) < 2 do return raw
	if raw[0] == '"' || raw[0] == '`' {
		if unquoted, _, err := strconv.unquote_string(raw, context.allocator); err == nil {
			return unquoted
		}
		if raw[0] == raw[len(raw) - 1] {
			return raw[1 : len(raw) - 1]
		}
	}
	return raw
}

// ExtractString returns a string from a Basic_Lit (strips quotes and unescapes Odin string literals).
ExtractString :: proc(expr: ^ast.Expr) -> string {
	if expr == nil do return ""
	if bl, ok := expr.derived.(^ast.Basic_Lit); ok {
		return _unquote_odin_string(bl.tok.text)
	}
	return ""
}

// BuildConstants builds a map of same-package string constant name -> value from the package AST.
BuildConstants :: proc(pkg: ^ast.Package) -> map[string]string {
	m: map[string]string
	file_keys := make([dynamic]string, 0, len(pkg.files), context.temp_allocator)
	for k in pkg.files do append(&file_keys, k)
	slice.sort(file_keys[:])
	for fk in file_keys {
		file := pkg.files[fk]
		for decl in file.decls {
			v_decl, is_value := decl.derived.(^ast.Value_Decl)
			if !is_value do continue
			if len(v_decl.names) != 1 || len(v_decl.values) != 1 do continue
			if _, is_struct := v_decl.values[0].derived.(^ast.Struct_Type); is_struct do continue
			bl, ok := v_decl.values[0].derived.(^ast.Basic_Lit)
			if !ok || len(bl.tok.text) < 2 || (bl.tok.text[0] != '"' && bl.tok.text[0] != '`') do continue
			name := ""
			if id, ok_id := v_decl.names[0].derived.(^ast.Ident); ok_id do name = id.name
			if name != "" do m[name] = ExtractString(v_decl.values[0])
		}
	}
	return m
}

// AttrElemKeyValue returns the key and value for an attribute element (Field_Value or Field).
AttrElemKeyValue :: proc(elem: ^ast.Expr) -> (key: string, value: ^ast.Expr, found: bool) {
	if elem == nil do return "", nil, false
	#partial switch ex in elem.derived {
	case ^ast.Field_Value:
		if ex.field != nil {
			if id, ok := ex.field.derived.(^ast.Ident); ok {
				return id.name, ex.value, true
			}
		}
		return "", nil, false
	case ^ast.Field:
		if len(ex.names) > 0 {
			if id, ok := ex.names[0].derived.(^ast.Ident); ok {
				return id.name, ex.default_value, true
			}
		}
		return "", nil, false
	case:
		return "", nil, false
	}
}

// StructFieldTag returns the unquoted tag string from an ast.Field (parser already filled field.tag).
// Raw backtick tags preserve their content verbatim; double-quoted tags are unescaped once via strconv.unquote_string.
StructFieldTag :: proc(field: ^ast.Field) -> string {
	if field == nil do return ""
	if field.tag.kind == .Invalid do return ""
	return _unquote_odin_string(field.tag.text)
}

// FileHasProc returns true if the file contains a proc declaration with the given name.
FileHasProc :: proc(file: ^ast.File, name: string) -> bool {
	if file == nil do return false
	for decl in file.decls {
		v_decl, is_value := decl.derived.(^ast.Value_Decl)
		if !is_value do continue
		if len(v_decl.names) == 0 do continue
		id, ok := v_decl.names[0].derived.(^ast.Ident)
		if !ok || id.name != name do continue
		if len(v_decl.values) > 0 {
			if _, ok2 := v_decl.values[0].derived.(^ast.Proc_Lit); ok2 {
				return true
			}
		}
	}
	return false
}

@(private = "file")
_decl_is_private_file :: proc(v_decl: ^ast.Value_Decl) -> bool {
	for attr in v_decl.attributes {
		if attr.elems == nil do continue
		for elem in attr.elems {
			k, v, ok := AttrElemKeyValue(elem)
			if !ok || k != "private" || v == nil do continue
			if ExtractString(v) == "file" do return true
		}
	}
	return false
}

// PkgHasProc returns true if `name` is declared as a proc in `decl_file` OR as a
// package-visible (not `@(private="file")`) proc in any other file of `pkg`.
PkgHasProc :: proc(pkg: ^ast.Package, decl_file: ^ast.File, name: string) -> bool {
	if FileHasProc(decl_file, name) do return true
	if pkg == nil do return false
	for _, f in pkg.files {
		if f == nil || f == decl_file do continue
		for decl in f.decls {
			v_decl, is_value := decl.derived.(^ast.Value_Decl)
			if !is_value || len(v_decl.names) == 0 || len(v_decl.values) == 0 do continue
			id, ok := v_decl.names[0].derived.(^ast.Ident)
			if !ok || id.name != name do continue
			if _, ok2 := v_decl.values[0].derived.(^ast.Proc_Lit); !ok2 do continue
			if _decl_is_private_file(v_decl) do continue
			return true
		}
	}
	return false
}

// ── Typed facade: AST → plain data ───────────────────────────────────────────
// gen_core is the ONLY place (besides type_guid_gen, which needs constant
// resolution + nested literals) that speaks core:odin/ast. The procs below turn
// raw declarations into plain Odin structs so the *_gen modules never unwrap
// `^ast.*` themselves. A "value" is rendered to a canonical string by
// RenderValue, which is a superset of ExtractString / ExtractStringExtended /
// ExtractKeyName / _type_expr_string / ExtractInt-as-digits — so a single rule
// reproduces every module's previous extraction byte-for-byte.

// Struct_Field is one field of a struct/union declaration, names echoing
// core:reflect.Struct_Field (name/type/tag) — but `type` is a written NAME,
// not a resolved typeid: at prebuild there is only syntax.
Struct_Field :: struct {
	name: string,
	type: string, // rendered type expression: "Transform", "engine.Tween", "^Foo", "[4]int"
	tag:  string, // raw struct tag (see StructFieldTag)
	line: int,    // the field's own line, for origin strings (see TagOrigin)
}

// Attr_Args is one @(...) attribute element, flattened to plain data. `key` is
// the attribute name ("component", "menu_item", …); `fields` holds its compound-
// literal members rendered via RenderValue; `nested` holds members that are
// themselves compound literals (e.g. typ_guid's menu_assets_create={...}), one
// level deep. A bare attribute like @(poolable) yields {key="poolable"} — present,
// empty. If a same-package string-constant map is supplied to DeclAttrs, a field
// whose value is a bare identifier matching a constant is resolved to that
// constant's value (reproducing the old ResolveString).
Attr_Args :: struct {
	key:    string,
	fields: map[string]string,
	nested: map[string]Attr_Args,
}

// RenderValue renders an expression to the canonical string the old extractors
// produced: Basic_Lit string → unquoted; number → digits; Ident/Selector →
// name; nameof(x) → x; unary minus → "-N"; pointer/array types → "^T"/"[N]T".
RenderValue :: proc(expr: ^ast.Expr) -> string {
	if expr == nil do return ""
	#partial switch ex in expr.derived {
	case ^ast.Basic_Lit:
		return _unquote_odin_string(ex.tok.text)
	case ^ast.Ident:
		return ex.name
	case ^ast.Implicit_Selector_Expr:
		if ex.field != nil {
			if id, ok := ex.field.derived.(^ast.Ident); ok do return id.name
		}
		return ""
	case ^ast.Selector_Expr:
		base := RenderValue(ex.expr)
		if ex.field != nil {
			if id, ok := ex.field.derived.(^ast.Ident); ok {
				if base != "" do return fmt.tprintf("%s.%s", base, id.name)
				return id.name
			}
		}
		return base
	case ^ast.Pointer_Type:
		elem := RenderValue(ex.elem)
		if elem != "" do return fmt.tprintf("^%s", elem)
		return ""
	case ^ast.Multi_Pointer_Type:
		elem := RenderValue(ex.elem)
		if elem != "" do return fmt.tprintf("[^]%s", elem)
		return ""
	case ^ast.Array_Type:
		elem := RenderValue(ex.elem)
		len_str := RenderValue(ex.len)
		return fmt.tprintf("[%s]%s", len_str, elem)
	case ^ast.Dynamic_Array_Type:
		return fmt.tprintf("[dynamic]%s", RenderValue(ex.elem))
	case ^ast.Map_Type:
		return fmt.tprintf("map[%s]%s", RenderValue(ex.key), RenderValue(ex.value))
	case ^ast.Bit_Set_Type:
		elem := RenderValue(ex.elem)
		if ex.underlying != nil {
			return fmt.tprintf("bit_set[%s;%s]", elem, RenderValue(ex.underlying))
		}
		return fmt.tprintf("bit_set[%s]", elem)
	case ^ast.Matrix_Type:
		return fmt.tprintf("matrix[%s,%s]%s", RenderValue(ex.row_count), RenderValue(ex.column_count), RenderValue(ex.elem))
	case ^ast.Bit_Field_Type:
		sb := strings.builder_make(context.temp_allocator)
		fmt.sbprintf(&sb, "bit_field %s {{", RenderValue(ex.backing_type))
		for fld, fi in ex.fields {
			if fi > 0 do strings.write_string(&sb, ",")
			fmt.sbprintf(&sb, "%s:%s|%s", RenderValue(fld.name), RenderValue(fld.type), RenderValue(fld.bit_size))
		}
		strings.write_byte(&sb, '}')
		return strings.to_string(sb)
	case ^ast.Proc_Type:
		sb := strings.builder_make(context.temp_allocator)
		strings.write_string(&sb, "proc(")
		if ex.params != nil {
			for pf, pi in ex.params.list {
				if pi > 0 do strings.write_string(&sb, ",")
				strings.write_string(&sb, RenderValue(pf.type))
			}
		}
		strings.write_byte(&sb, ')')
		if ex.results != nil && len(ex.results.list) > 0 {
			strings.write_string(&sb, "->(")
			for rf, ri in ex.results.list {
				if ri > 0 do strings.write_string(&sb, ",")
				strings.write_string(&sb, RenderValue(rf.type))
			}
			strings.write_byte(&sb, ')')
		}
		return strings.to_string(sb)
	case ^ast.Poly_Type:
		if ex.specialization != nil {
			return fmt.tprintf("$%s/%s", RenderValue(ex.type), RenderValue(ex.specialization))
		}
		return fmt.tprintf("$%s", RenderValue(ex.type))
	case ^ast.Ellipsis:
		return fmt.tprintf("..%s", RenderValue(ex.expr))
	case ^ast.Unary_Expr:
		if ex.op.text == "-" do return fmt.tprintf("-%s", RenderValue(ex.expr))
		return ""
	case ^ast.Field_Value:
		lhs := RenderValue(ex.field)
		rhs := RenderValue(ex.value)
		if lhs != "" do return fmt.tprintf("%s = %s", lhs, rhs)
		return rhs
	case ^ast.Comp_Lit:
		sb := strings.builder_make(context.temp_allocator)
		strings.write_byte(&sb, '{')
		for el, ei in ex.elems {
			if ei > 0 do strings.write_string(&sb, ", ")
			strings.write_string(&sb, RenderValue(el))
		}
		strings.write_byte(&sb, '}')
		return strings.to_string(sb)
	case ^ast.Call_Expr:
		if ex.expr != nil && len(ex.args) == 1 {
			if id, ok := ex.expr.derived.(^ast.Ident); ok && id.name == "nameof" {
				if arg_id, ok_arg := ex.args[0].derived.(^ast.Ident); ok_arg do return arg_id.name
			}
		}
		callee := RenderValue(ex.expr)
		if callee == "" do return ""
		sb := strings.builder_make(context.temp_allocator)
		fmt.sbprintf(&sb, "%s(", callee)
		for a, ai in ex.args {
			if ai > 0 do strings.write_string(&sb, ", ")
			strings.write_string(&sb, RenderValue(a))
		}
		strings.write_byte(&sb, ')')
		return strings.to_string(sb)
	case:
		return ""
	}
}

// _render_resolved renders a value, then resolves a bare-identifier result
// against the same-package string-constant map (nil = no resolution), matching
// the old ResolveString. Type names and dotted paths are unaffected.
_render_resolved :: proc(expr: ^ast.Expr, constants: ^map[string]string) -> string {
	s := RenderValue(expr)
	if constants != nil {
		if v, ok := constants[s]; ok do return v
	}
	return s
}

// DeclAttrs flattens every @(...) attribute element on a declaration into
// Attr_Args (compound-literal members in `fields`, nested literals in `nested`,
// one level deep). `constants` (optional) resolves identifier-valued fields to
// same-package string constants. Returns a fresh slice; caller owns it.
DeclAttrs :: proc(v_decl: ^ast.Value_Decl, constants: ^map[string]string = nil) -> []Attr_Args {
	out: [dynamic]Attr_Args
	if v_decl == nil do return out[:]
	for attr in v_decl.attributes {
		if attr.elems == nil do continue
		for elem in attr.elems {
			// bare ident: @(poolable), @(component), @(update)
			if id, ok := elem.derived.(^ast.Ident); ok {
				append(&out, Attr_Args{key = id.name})
				continue
			}
			key, val, ok := AttrElemKeyValue(elem)
			if !ok do continue
			args := Attr_Args{key = key}
			if val == nil {
				append(&out, args)
				continue
			}
			if comp, comp_ok := val.derived.(^ast.Comp_Lit); comp_ok {
				for sub in comp.elems {
					k, v, kv_ok := AttrElemKeyValue(sub)
					if !kv_ok || v == nil do continue
					if subcomp, sub_ok := v.derived.(^ast.Comp_Lit); sub_ok {
						// one-level-deep nested literal (e.g. menu_assets_create={...})
						nested := Attr_Args{key = k}
						for n in subcomp.elems {
							nk, nv, nok := AttrElemKeyValue(n)
							if nok do nested.fields[nk] = _render_resolved(nv, constants)
						}
						args.nested[k] = nested
					} else {
						args.fields[k] = _render_resolved(v, constants)
					}
				}
			} else {
				// scalar value form: @(key=value) — store under "".
				args.fields[""] = _render_resolved(val, constants)
			}
			append(&out, args)
		}
	}
	return out[:]
}

// AttrFind returns the first Attr_Args with the given key.
AttrFind :: proc(attrs: []Attr_Args, key: string) -> (Attr_Args, bool) {
	for a in attrs {
		if a.key == key do return a, true
	}
	return {}, false
}

// AttrInt parses an int field the same way ExtractInt did (handles "-N").
AttrInt :: proc(args: Attr_Args, field: string) -> int {
	s, ok := args.fields[field]
	if !ok do return 0
	n, _ := strconv.parse_int(s)
	return n
}

// EnumFieldNames returns the variant names of an enum declaration, in order.
// Empty slice if the decl is not an enum. Caller owns the slice.
EnumFieldNames :: proc(v_decl: ^ast.Value_Decl) -> []string {
	out: [dynamic]string
	if v_decl == nil || len(v_decl.values) == 0 do return out[:]
	enum_type, is_enum := v_decl.values[0].derived.(^ast.Enum_Type)
	if !is_enum || enum_type.fields == nil do return out[:]
	for field in enum_type.fields {
		if id, ok := field.derived.(^ast.Ident); ok {
			append(&out, id.name)
		} else if f, ok := field.derived.(^ast.Field); ok && len(f.names) > 0 {
			if id, ok := f.names[0].derived.(^ast.Ident); ok do append(&out, id.name)
		}
	}
	return out[:]
}

// StructFields extracts a struct/union declaration's fields as plain data.
// Returns an empty slice if the decl is not a struct or union. Caller owns it.
StructFields :: proc(v_decl: ^ast.Value_Decl) -> []Struct_Field {
	out: [dynamic]Struct_Field
	if v_decl == nil || len(v_decl.values) == 0 do return out[:]
	st_fields: ^ast.Field_List
	#partial switch t in v_decl.values[0].derived {
	case ^ast.Struct_Type: st_fields = t.fields
	case ^ast.Union_Type:  return out[:] // unions have variants, not named fields
	case: return out[:]
	}
	if st_fields == nil do return out[:]
	for field_expr in st_fields.list {
		f, ok := field_expr.derived.(^ast.Field)
		if !ok || len(f.names) == 0 do continue
		type_str := RenderValue(f.type)
		tag_str  := StructFieldTag(f)
		for name_expr in f.names {
			id, ok_id := name_expr.derived.(^ast.Ident)
			if !ok_id || id.name == "" do continue
			append(&out, Struct_Field{
				name = id.name,
				type = type_str,
				tag  = tag_str,
				line = name_expr.pos.line,
			})
		}
	}
	return out[:]
}

Proc_Param :: struct {
	name:        string,
	type_str:    string,
	is_by_ref:   bool,
	default_val: string,
}

Proc_Sig :: struct {
	params:      []Proc_Param,
	results:     []Proc_Param,
	doc_comment: string,
}

_extract_field_list_params :: proc(fl: ^ast.Field_List, unnamed_prefix: string) -> []Proc_Param {
	out: [dynamic]Proc_Param
	if fl == nil do return out[:]
	idx := 0
	for field_expr in fl.list {
		f, ok := field_expr.derived.(^ast.Field)
		if !ok do continue
		type_expr := f.type
		named_list := f.names
		if type_expr == nil && f.default_value == nil && len(f.names) == 1 {
			// Unnamed parameter/return in Odin parser: e.g. `-> f32` stores type in `names[0]` with `type == nil`
			type_expr = f.names[0]
			named_list = nil
		}
		is_ptr := false
		if type_expr != nil {
			_, is_ptr = type_expr.derived.(^ast.Pointer_Type)
		}
		type_str := RenderValue(type_expr)
		def_str := RenderValue(f.default_value)
		if len(named_list) == 0 {
			append(&out, Proc_Param{
				name        = fmt.tprintf("%s_%d", unnamed_prefix, idx),
				type_str    = type_str,
				is_by_ref   = is_ptr,
				default_val = def_str,
			})
			idx += 1
		} else {
			for nexpr in named_list {
				pname := RenderValue(nexpr)
				if pname == "" {
					pname = fmt.tprintf("%s_%d", unnamed_prefix, idx)
				}
				append(&out, Proc_Param{
					name        = pname,
					type_str    = type_str,
					is_by_ref   = is_ptr,
					default_val = def_str,
				})
				idx += 1
			}
		}
	}
	return out[:]
}

// ExtractProcSignature extracts parameter/result metadata and leading `//` docs
// from a top-level proc literal declaration.
ExtractProcSignature :: proc(v_decl: ^ast.Value_Decl) -> Proc_Sig {
	sig: Proc_Sig
	if v_decl == nil || len(v_decl.values) == 0 do return sig
	pv, is_proc := v_decl.values[0].derived.(^ast.Proc_Lit)
	if !is_proc || pv.type == nil do return sig
	pt, is_ptype := pv.type.derived.(^ast.Proc_Type)
	if !is_ptype do return sig

	sig.params  = _extract_field_list_params(pt.params, "param")
	sig.results = _extract_field_list_params(pt.results, "out")

	if v_decl.docs != nil && len(v_decl.docs.list) > 0 {
		sb := strings.builder_make()
		for tok, ti in v_decl.docs.list {
			txt := tok.text
			if strings.has_prefix(txt, "///") {
				txt = txt[3:]
			} else if strings.has_prefix(txt, "//") {
				txt = txt[2:]
			} else if strings.has_prefix(txt, "/*") && strings.has_suffix(txt, "*/") && len(txt) >= 4 {
				txt = txt[2 : len(txt)-2]
			}
			txt = strings.trim_space(txt)
			if ti > 0 do strings.write_byte(&sb, '\n')
			strings.write_string(&sb, txt)
		}
		sig.doc_comment = strings.to_string(sb)
	}
	return sig
}

// AttrOrigin renders where one registration came from, in the form
//
//   @(view_tab_bar view="Inspector" order=0)  moonhug/editor/inspector_lock.odin:31  _inspector_lock_button
//
// A generator emits this into the registration call as `origin = "..."`, the
// registry stores it, and debug tooltips append it to the element's tooltip — so
// the attribute behind any piece of editor UI is one hover away.
//
// Fields are sorted by key: a map iterates in an unspecified order, and an
// unsorted rendering would make the generated file churn between builds. A
// value that parses as an integer prints bare, anything else is quoted, which
// reproduces how the attribute is written in source.
AttrOrigin :: proc(args: Attr_Args, file_path: string, line: int, decl_name: string) -> string {
	keys: [dynamic]string
	defer delete(keys)
	for k in args.fields do append(&keys, k)
	slice.sort(keys[:])

	b := strings.builder_make()
	strings.write_string(&b, "@(")
	strings.write_string(&b, args.key)
	for k in keys {
		v := args.fields[k]
		// The scalar form @(key=value) stores its value under the empty key.
		if k == "" {
			strings.write_string(&b, "=")
		} else {
			strings.write_string(&b, " ")
			strings.write_string(&b, k)
			strings.write_string(&b, "=")
		}
		if _, is_int := strconv.parse_int(v); is_int && v != "" {
			strings.write_string(&b, v)
		} else {
			fmt.sbprintf(&b, "%q", v)
		}
	}
	fmt.sbprintf(&b, ")  %s:%d  %s", file_path, line, decl_name)
	return strings.to_string(b)
}

// TagOrigin is AttrOrigin for a registration written as a struct TAG rather
// than an @(...) attribute, in the form
//
//   `decor:range(min=0, max=1)`  moonhug/packages/app/tank.odin:12  Tank.blend
//
// `tag_text` is the tag as written, `decl_name` the owner and field joined
// ("Tank.blend"). The layout matches AttrOrigin so debug tooltips read the same
// either way.
TagOrigin :: proc(tag_text: string, file_path: string, line: int, decl_name: string) -> string {
	return fmt.aprintf("`%s`  %s:%d  %s", tag_text, file_path, line, decl_name)
}

// WriteGeneratedFile writes content to path (creating the parent directory —
// e.g. moonhug/engine/registration exists only as generated output) and reports
// errors. A file that already holds exactly `content` is left untouched, so
// only files that change are written and reported, and file watchers see no
// change. Returns false on failure.
WriteGeneratedFile :: proc(path: string, content: string) -> bool {
	if current, err := os.read_entire_file(path, context.temp_allocator); err == nil && string(current) == content do return true
	if dir := filepath.dir(path); dir != "" && dir != "." {
		_ = os.make_directory_all(dir)
	}
	if err := os.write_entire_file(path, transmute([]u8)(content)); err != nil {
		fmt.eprintf("gen_core: failed to write %s\n", path)
		return false
	}
	fmt.println("gen_core: wrote", path)
	return true
}

// RemoveStaleFile deletes a generated file a checkout can still hold at a path
// no generator writes any more (generated files are not committed), then its
// directory ONLY when that directory is a real (non-symlink, non-junction)
// empty directory. Never calls os.remove on a symlink/NTFS junction because
// Win32 RemoveDirectoryW unlinks non-empty junctions unconditionally.
RemoveStaleFile :: proc(path: string) {
	if !os.exists(path) do return
	if err := os.remove(path); err != nil {
		fmt.eprintf("gen_core: failed to remove stale %s: %v\n", path, err)
		return
	}
	fmt.println("gen_core: removed stale", path)
	if dir := filepath.dir(path); dir != "" && dir != "." {
		fi, serr := os.lstat(dir, context.temp_allocator)
		if serr != nil || fi.type != .Directory do return
		if h, oerr := os.open(dir); oerr == nil {
			entries, rerr := os.read_dir(h, 1, context.temp_allocator)
			os.close(h)
			if rerr == nil {
				empty := len(entries) == 0
				os.file_info_slice_delete(entries, context.temp_allocator)
				if empty {
					_ = os.remove(dir)
				}
			}
		}
	}
}

