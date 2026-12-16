package bp_catalog_gen

// Generates `haati/engine/bp_catalog_generated.odin` from the 6 L0 gameplay API
// packages (`haati/engine/{hot_api,move,phys,csg,vfx,audio}`) inspected by `gen_db`.
// Gives Blueprint Studio & Code Studio an instant, zero-latency static baseline
// (with enum variants, defaults, and exact package-aware purity) before the
// background multi-core catalog finishes indexing stdlib, engine, plugins, and project code.

import "core:fmt"
import "core:odin/ast"
import "core:slice"
import "core:strconv"
import "core:strings"
import db "../gen_db"
import "../gen_facts"

@(init)
_register :: proc "contextless" () {
	db.generator("bp_catalog/generate", generate)
}

_Param_Row :: struct {
	name:          string,
	pin_type:      string, // e.g. "Float", "Vec3", "Enum_U8"
	odin_type:     string,
	custom_type:   string,
	enum_variants: string,
	by_ref:        bool,
	container:     string, // "Single", "Slice", "Dynamic_Array", "Fixed_Array"
	default_bool:  bool,
	default_int:   i32,
	default_u64:   u64,
	default_f32:   f32,
	default_vec3:  [3]f32,
	default_vec4:  [4]f32,
	default_str:   string,
}

_Domain_Pkg_Spec :: struct {
	pkg_path:     string,
	import_path:  string,
	import_alias: string,
	package_name: string,
	category:     string,
}

_STATIC_DOMAIN_PKGS := [?]_Domain_Pkg_Spec{
	{pkg_path = "haati/engine/hot_api", import_path = "haati:engine/hot_api", import_alias = "hot",   package_name = "hot_api", category = "Hot API"},
	{pkg_path = "haati/engine/move",    import_path = "haati:engine/move",    import_alias = "move",  package_name = "move",    category = "Movement"},
	{pkg_path = "haati/engine/phys",    import_path = "haati:engine/phys",    import_alias = "phys",  package_name = "phys",    category = "Physics"},
	{pkg_path = "haati/engine/csg",     import_path = "haati:engine/csg",     import_alias = "csg",   package_name = "csg",     category = "CSG & Destruction"},
	{pkg_path = "haati/engine/vfx",     import_path = "haati:engine/vfx",     import_alias = "vfx",   package_name = "vfx",     category = "GPU VFX"},
	{pkg_path = "haati/engine/audio",   import_path = "haati:engine/audio",   import_alias = "audio", package_name = "audio",   category = "Audio"},
	{pkg_path = "haati/engine/scene",   import_path = "haati:engine/scene",   import_alias = "scene", package_name = "scene",   category = "Scene & App"},
	{pkg_path = "haati/engine/save",    import_path = "haati:engine/save",    import_alias = "save",  package_name = "save",    category = "Save Game"},
	{pkg_path = "haati/engine/cam",     import_path = "haati:engine/cam",     import_alias = "cam",   package_name = "cam",     category = "Camera"},
	{pkg_path = "haati/engine/ui",      import_path = "haati:engine/ui",      import_alias = "ui",    package_name = "ui",      category = "UI & HUD"},
	{pkg_path = "haati/engine/anim",    import_path = "haati:engine/anim",    import_alias = "anim",  package_name = "anim",    category = "Animation"},
	{pkg_path = "haati/engine/ai",      import_path = "haati:engine/ai",      import_alias = "ai",    package_name = "ai",      category = "AI & Navigation"},
	{pkg_path = "haati/engine/dbg",     import_path = "haati:engine/dbg",     import_alias = "dbg",   package_name = "dbg",     category = "Debug Draw"},
}

_find_domain_pkg_spec :: proc(pkg_path: string) -> (_Domain_Pkg_Spec, bool) {
	for sp in _STATIC_DOMAIN_PKGS {
		if sp.pkg_path == pkg_path do return sp, true
	}
	return {}, false
}

_Entry_Row :: struct {
	name:         string,
	import_path:  string,
	import_alias: string,
	package_name: string,
	category:     string,
	rel_file:     string,
	line:         int,
	doc:          string,
	sig:          string,
	is_pure:      bool,
	params:       [dynamic]_Param_Row,
	results:      [dynamic]_Param_Row,
}

_ast_slice :: proc(src: string, n: ^ast.Node) -> string {
	if n == nil || src == "" do return ""
	s := n.pos.offset
	e := n.end.offset
	if s < 0 || e < s || e > len(src) do return ""
	return strings.trim_space(src[s:e])
}

_extract_doc_comment :: proc(d: ^ast.Value_Decl) -> string {
	if d == nil || d.docs == nil do return ""
	sb := strings.builder_make(0, 128, context.temp_allocator)
	for c in d.docs.list {
		t := strings.trim_space(c.text)
		t = strings.trim_prefix(t, "//")
		t = strings.trim_space(t)
		if t == "" do continue
		if strings.builder_len(sb) > 0 do strings.write_byte(&sb, '\n')
		strings.write_string(&sb, t)
	}
	return strings.to_string(sb)
}

_decl_has_private :: proc(attrs: ^gen_facts.Attrs_GenComp, vd: ^ast.Value_Decl) -> bool {
	if attrs != nil {
		if _, ok := gen_facts.attr_find(attrs, "private"); ok do return true
	}
	if vd != nil && vd.attributes != nil {
		for a in vd.attributes {
			if a == nil do continue
			for el in a.elems {
				if el == nil do continue
				if id, ok := el.derived.(^ast.Ident); ok && id.name == "private" do return true
				if fv, ok2 := el.derived.(^ast.Field_Value); ok2 {
					if fid, ok3 := fv.field.derived.(^ast.Ident); ok3 && fid.name == "private" do return true
				}
			}
		}
	}
	return false
}

_should_skip_proc :: proc(name: string) -> bool {
	if name == "" || strings.has_prefix(name, "_") do return true
	if strings.has_suffix(name, "_api") || strings.has_suffix(name, "_ctx") do return true
	if strings.has_prefix(name, "slot_") do return true
	switch name {
	case "make_script_context", "current_api", "get_state_blob",
	     "build_state_schema", "cast_slot_ptr", "eqs_result_cast_slice",
	     "var_seq_ptr", "var_seq_sync", "var_f32_seq_ptr", "var_f32_seq_sync",
	     "validate_raw_ptr", "type_tag_hash", "to_cstr_temp", "copy_cstr_buf":
		return true
	}
	return false
}

_infer_is_pure :: proc(pkg_path: string, name: string, params: []_Param_Row, results: []_Param_Row) -> bool {
	if len(results) == 0 do return false
	for p in params {
		if p.by_ref do return false
	}
	ln := strings.to_lower(name, context.temp_allocator)

	// Domain-package-aware purity (avoids misclassifying `move.apply_friction` as impure or `csg.dent` / `vfx.water_add_ripple` as pure!)
	switch pkg_path {
	case "haati/engine/csg", "haati/engine/vfx", "haati/engine/dbg":
		return false
	case "haati/engine/audio":
		return ln == "is_voice_playing"
	case "haati/engine/scene":
		return ln == "active_name" || ln == "find_by_name"
	case "haati/engine/save":
		return strings.has_prefix(ln, "get_") || strings.has_prefix(ln, "has_")
	case "haati/engine/cam":
		if strings.has_prefix(ln, "set_") || strings.has_prefix(ln, "add_") do return false
		return true
	case "haati/engine/ui":
		return ln == "is_pointer_over_ui"
	case "haati/engine/anim":
		return ln == "is_playing" || ln == "get_time"
	case "haati/engine/ai":
		if ln == "find_path_move" || ln == "eqs_run_query" do return false
		return true
	case "haati/engine/move":
		if ln == "collide_and_slide" do return false
		return true
	case "haati/engine/phys":
		if strings.has_prefix(ln, "set_") || strings.has_prefix(ln, "add_") ||
		   strings.has_prefix(ln, "bind_") || strings.has_prefix(ln, "unbind_") {
			return false
		}
		return true
	}

	if strings.has_prefix(ln, "async_write") || strings.has_prefix(ln, "async_read") || strings.has_prefix(ln, "async_dispatch") || strings.has_prefix(ln, "async_for") || strings.has_prefix(ln, "rebind_") {
		return false
	}
	impure_prefixes := [?]string{
		"bind_", "unbind_", "swap_", "set_", "delay", "print", "log_", "spawn_", "destroy_",
		"play_", "apply_", "add_", "remove_", "clear_", "write_", "stamp_",
		"bend_", "slice_", "paint_", "eqs_",
		"register_", "emit_", "broadcast_", "ai_find_path",
		"destruct_", "csg_", "state",
	}
	for pref in impure_prefixes {
		if strings.has_prefix(ln, pref) do return false
	}
	return true
}

_map_ast_type :: proc(
	src: string,
	texpr: ^ast.Expr,
	enum_map: ^map[string]string,
) -> (pin_type, odin_type, custom_type, enum_vars, container: string, by_ref: bool) {
	container = "Single"
	if texpr == nil do return "Raw_Ptr", "rawptr", "", "", container, false
	cur := texpr

	if ptr, ok := cur.derived.(^ast.Pointer_Type); ok {
		by_ref = true
		cur = ptr.elem
	}
	if cur != nil {
		#partial switch at in cur.derived {
		case ^ast.Dynamic_Array_Type:
			container = "Dynamic_Array"
			cur = at.elem
		case ^ast.Array_Type:
			if at.len == nil {
				container = "Slice"
				cur = at.elem
			} else {
				len_s := _ast_slice(src, at.len)
				elem_s := _ast_slice(src, at.elem)
				if elem_s == "u8" && len_s == "3" {
					return "Vec3", "[3]u8", "[3]u8", "", "Single", by_ref
				}
				if elem_s == "f32" {
					switch len_s {
					case "2": return "Vec2", _ast_slice(src, texpr), "", "", "Single", by_ref
					case "3": return "Vec3", _ast_slice(src, texpr), "", "", "Single", by_ref
					case "4": return "Vec4", _ast_slice(src, texpr), "", "", "Single", by_ref
					}
				}
				container = "Fixed_Array"
				cur = at.elem
			}
		}
	}

	if cur != nil {
		if tid_t, is_tid := cur.derived.(^ast.Typeid_Type); is_tid {
			spec := tid_t.specialization != nil ? fmt.tprintf("typeid/%s", _ast_slice(src, tid_t.specialization)) : "typeid"
			if by_ref do spec = fmt.tprintf("^%s", spec)
			return "Raw_Ptr", spec, "", "", container, by_ref
		}
	}

	raw_full := _ast_slice(src, texpr)
	leaf := cur != nil ? _ast_slice(src, cur) : raw_full
	base := leaf
	if dot := strings.last_index_byte(leaf, '.'); dot >= 0 && dot + 1 < len(leaf) {
		base = leaf[dot + 1:]
	}

	if ev, has_ev := enum_map[base]; has_ev {
		return "Enum_U8", raw_full, base, ev, container, by_ref
	}

	switch base {
	case "bool", "b8", "b16", "b32", "b64":
		return "Bool", raw_full, "", "", container, by_ref
	case "u8", "byte":
		return "U8", raw_full, "", "", container, by_ref
	case "i8":
		return "I8", raw_full, "", "", container, by_ref
	case "u16":
		return "U16", raw_full, "", "", container, by_ref
	case "i16":
		return "I16", raw_full, "", "", container, by_ref
	case "u32":
		return "U32", raw_full, "", "", container, by_ref
	case "u64", "uint", "uintptr":
		return "U64", raw_full, "", "", container, by_ref
	case "i64":
		return "Int64", raw_full, "", "", container, by_ref
	case "int", "i32", "rune":
		return "Int", raw_full, "", "", container, by_ref
	case "f32", "f16":
		return "Float", raw_full, "", "", container, by_ref
	case "f64":
		return "F64", raw_full, "", "", container, by_ref
	case "string", "cstring":
		return "String", raw_full, "", "", container, by_ref
	case "rawptr":
		return "Raw_Ptr", raw_full, "", "", container, false
	case "Hot_Entity", "Entity", "Transform_Handle":
		return "Entity", raw_full, base, "", container, by_ref
	case "Hot_Delegate":
		return "Delegate", raw_full, base, "", container, by_ref
	case "Hot_Gameplay_Tag", "Gameplay_Tag":
		return "Gameplay_Tag", raw_full, base, "", container, by_ref
	case "Quaternionf32", "quaternion128", "Quat":
		return "Quat", raw_full, base, "", container, by_ref
	case "Vec2":
		return "Vec2", raw_full, "", "", container, by_ref
	case "Vec3":
		return "Vec3", raw_full, "", "", container, by_ref
	case "Vec4", "Color":
		return "Vec4", raw_full, "", "", container, by_ref
	}

	return "Struct_Val", raw_full, base, "", container, by_ref
}

_parse_enum_default_idx :: proc(val_txt, variants: string) -> u64 {
	if variants == "" || val_txt == "" do return 0
	clean := strings.trim_prefix(strings.trim_space(val_txt), ".")
	if dot := strings.last_index_byte(clean, '.'); dot >= 0 && dot + 1 < len(clean) {
		clean = clean[dot + 1:]
	}
	idx := 0
	rem := variants
	for len(rem) > 0 {
		sep := strings.index_byte(rem, ',')
		item := sep >= 0 ? rem[:sep] : rem
		if item == clean do return u64(idx)
		idx += 1
		if sep < 0 do break
		rem = rem[sep + 1:]
	}
	return 0
}

_parse_vec_default :: proc(txt: string, n_elems: int) -> (out: [4]f32, ok: bool) {
	open := strings.index_byte(txt, '{')
	close := strings.last_index_byte(txt, '}')
	if open < 0 || close <= open do return {}, false
	inner := txt[open + 1 : close]
	parts := strings.split(inner, ",", context.temp_allocator)
	if len(parts) < n_elems do return {}, false
	for i in 0 ..< min(n_elems, 4) {
		fv, fok := strconv.parse_f32(strings.trim_space(parts[i]))
		if !fok do return {}, false
		out[i] = fv
	}
	return out, true
}

_populate_default_value :: proc(pr: ^_Param_Row, def_txt: string) {
	if def_txt == "" do return
	t := strings.trim_space(def_txt)
	switch pr.pin_type {
	case "Bool":
		pr.default_bool = (t == "true")
	case "Int", "I8", "I16":
		if iv, ok := strconv.parse_int(t); ok do pr.default_int = i32(iv)
	case "Int64":
		if iv, ok := strconv.parse_i64(t); ok {
			pr.default_u64 = transmute(u64)iv
			pr.default_int = i32(clamp(iv, i64(min(i32)), i64(max(i32))))
		}
	case "U8", "U16", "U32", "U64":
		if uv, ok := strconv.parse_u64(t); ok {
			pr.default_u64 = uv
			pr.default_int = i32(min(uv, u64(max(i32))))
		}
	case "Enum_U8":
		idx := _parse_enum_default_idx(t, pr.enum_variants)
		pr.default_u64 = idx
		pr.default_int = i32(idx)
	case "Float", "F64":
		if fv, ok := strconv.parse_f32(t); ok do pr.default_f32 = fv
	case "Vec3":
		if v, ok := _parse_vec_default(t, 3); ok {
			if pr.custom_type == "[3]u8" && (v[0] > 1.001 || v[1] > 1.001 || v[2] > 1.001) {
				pr.default_vec3 = {v[0] / 255.0, v[1] / 255.0, v[2] / 255.0}
			} else {
				pr.default_vec3 = {v[0], v[1], v[2]}
			}
		}
	case "Vec4":
		if v, ok := _parse_vec_default(t, 4); ok do pr.default_vec4 = v
	case "String", "Asset":
		if len(t) >= 2 && ((t[0] == '"' && t[len(t)-1] == '"') || (t[0] == '`' && t[len(t)-1] == '`')) {
			if unq, _, uerr := strconv.unquote_string(t, context.temp_allocator); uerr == nil {
				pr.default_str = unq
			} else {
				pr.default_str = t[1 : len(t)-1]
			}
		}
	}
}

_extract_params_from_field_list :: proc(
	src: string,
	fl: ^ast.Field_List,
	enum_map: ^map[string]string,
	is_results: bool,
	out: ^[dynamic]_Param_Row,
) {
	if fl == nil do return
	for f, fi in fl.list {
		if f == nil do continue
		if f.type != nil {
			if _, is_ell := f.type.derived.(^ast.Ellipsis); is_ell do continue
		}
		// Skip internal compiler / allocator plumbing defaults and variadic untyped any params.
		type_str := f.type != nil ? _ast_slice(src, f.type) : ""
		def_str := f.default_value != nil ? _ast_slice(src, f.default_value) : ""
		if strings.has_prefix(type_str, "..") do continue
		if strings.contains(def_str, "#caller_location") || strings.contains(type_str, "Source_Code_Location") do continue

		skip_param := false
		if !is_results && f.default_value != nil {
			for nm in f.names {
				ns := _ast_slice(src, nm)
				if ns == "allocator" || ns == "loc" {
					skip_param = true
					break
				}
			}
		}
		if skip_param do continue

		pt, ot, ct, ev, ck, by_ref := _map_ast_type(src, f.type, enum_map)
		if f.type == nil && f.default_value != nil {
			// Inferred default type (e.g. x := 0)
			if def_str == "true" || def_str == "false" {
				pt = "Bool"; ot = "bool"
			} else if strings.has_prefix(def_str, "\"") {
				pt = "String"; ot = "string"
			} else if strings.contains_rune(def_str, '.') {
				pt = "Float"; ot = "f32"
			} else {
				pt = "Int"; ot = "int"
			}
		}

		if len(f.names) == 0 {
			pname := is_results ? (fi == 0 ? "Result" : fmt.tprintf("Result_%d", fi)) : fmt.tprintf("arg_%d", fi)
			pr := _Param_Row{
				name          = pname,
				pin_type      = pt,
				odin_type     = ot,
				custom_type   = ct,
				enum_variants = ev,
				by_ref        = by_ref,
				container     = ck,
			}
			_populate_default_value(&pr, def_str)
			append(out, pr)
			continue
		}

		for nm in f.names {
			pname := ""
			if id, is_id := nm.derived.(^ast.Ident); is_id {
				pname = id.name
			} else {
				pname = _ast_slice(src, nm)
			}
			if pname == "" || pname == "_" {
				pname = is_results ? (len(out) == 0 ? "Result" : fmt.tprintf("Result_%d", len(out))) : fmt.tprintf("arg_%d", len(out))
			}
			pr := _Param_Row{
				name          = pname,
				pin_type      = pt,
				odin_type     = ot,
				custom_type   = ct,
				enum_variants = ev,
				by_ref        = by_ref,
				container     = ck,
			}
			_populate_default_value(&pr, def_str)
			append(out, pr)
		}
	}
}

_expr_has_poly :: proc(expr: ^ast.Expr) -> bool {
	if expr == nil do return false
	#partial switch e in expr.derived {
	case ^ast.Poly_Type:
		return true
	case ^ast.Pointer_Type:
		return _expr_has_poly(e.elem)
	case ^ast.Multi_Pointer_Type:
		return _expr_has_poly(e.elem)
	case ^ast.Array_Type:
		return _expr_has_poly(e.len) || _expr_has_poly(e.elem)
	case ^ast.Dynamic_Array_Type:
		return _expr_has_poly(e.elem)
	case ^ast.Map_Type:
		return _expr_has_poly(e.key) || _expr_has_poly(e.value)
	case ^ast.Call_Expr:
		if _expr_has_poly(e.expr) do return true
		for a in e.args do if _expr_has_poly(a) do return true
	case ^ast.Field_Value:
		return _expr_has_poly(e.field) || _expr_has_poly(e.value)
	case ^ast.Paren_Expr:
		return _expr_has_poly(e.expr)
	}
	return false
}

_proc_is_polymorphic :: proc(pt: ^ast.Proc_Type) -> bool {
	if pt == nil do return false
	check_list :: proc(fl: ^ast.Field_List) -> bool {
		if fl == nil do return false
		for f in fl.list {
			if f == nil do continue
			for nm in f.names {
				if _expr_has_poly(nm) do return true
			}
			if _expr_has_poly(f.type) do return true
		}
		return false
	}
	return check_list(pt.params) || check_list(pt.results)
}

_first_param_uses_hot_api :: proc(src: string, pl: ^ast.Proc_Lit) -> bool {
	if pl == nil || pl.type == nil do return false
	pt, ok := pl.type.derived.(^ast.Proc_Type)
	if !ok || pt.params == nil || len(pt.params.list) == 0 do return false
	f0 := pt.params.list[0]
	if f0 == nil || f0.type == nil do return false
	return strings.contains(_ast_slice(src, f0.type), "Engine_Hot_API")
}

_format_sig :: proc(alias: string, name: string, params, results: []_Param_Row) -> string {
	sb := strings.builder_make(0, 128, context.temp_allocator)
	fmt.sbprintf(&sb, "%s.%s(", alias, name)
	for p, pi in params {
		if pi > 0 do strings.write_string(&sb, ", ")
		fmt.sbprintf(&sb, "%s: %s", p.name, p.odin_type)
	}
	strings.write_byte(&sb, ')')
	if len(results) == 1 {
		fmt.sbprintf(&sb, " -> %s", results[0].odin_type)
	} else if len(results) > 1 {
		strings.write_string(&sb, " -> (")
		for r, ri in results {
			if ri > 0 do strings.write_string(&sb, ", ")
			fmt.sbprintf(&sb, "%s: %s", r.name, r.odin_type)
		}
		strings.write_byte(&sb, ')')
	}
	return strings.to_string(sb)
}

generate :: proc(w: ^db.World) -> bool {
	decls := db.get_comps_DeclInfo()
	attrs_store := db.get_comps(w, gen_facts.Attrs_GenComp)

	_Decl_Rec :: struct {
		name:     string,
		spec:     _Domain_Pkg_Spec,
		src:      string,
		rel_file: string,
		line:     int,
		doc:      string,
		private:  bool,
		expr:     ^ast.Expr,
	}

	_pkg_key :: #force_inline proc(pkg_path, sym: string) -> string {
		return fmt.tprintf("%s::%s", pkg_path, sym)
	}

	records := make([dynamic]_Decl_Rec, 0, 256, context.temp_allocator)
	enum_map := make(map[string]string, 32, context.temp_allocator)
	enum_aliases := make([dynamic][2]string, 0, 16, context.temp_allocator)
	proc_lits := make(map[string]_Decl_Rec, 256, context.temp_allocator)
	ident_aliases := make(map[string]_Decl_Rec, 96, context.temp_allocator)

	for &d, i in decls.rows[:db.comps_len(decls)] {
		spec, is_domain := _find_domain_pkg_spec(d.pkg_path)
		if !is_domain do continue
		if d.decl == nil || d.file == nil || d.name == "" do continue
		if len(d.decl.values) == 0 do continue

		e := db.get_entity(decls, i)
		attrs := attrs_store != nil ? db.get(attrs_store, e) : nil
		src := d.file.src
		val := d.decl.values[0]
		rec := _Decl_Rec{
			name     = d.name,
			spec     = spec,
			src      = src,
			rel_file = gen_facts.decl_rel_path(&d),
			line     = d.decl.pos.line,
			doc      = _extract_doc_comment(d.decl),
			private  = _decl_has_private(attrs, d.decl),
			expr     = val,
		}
		append(&records, rec)
		k := _pkg_key(spec.pkg_path, d.name)

		#partial switch v in val.derived {
		case ^ast.Enum_Type:
			vb := strings.builder_make(0, 64, context.temp_allocator)
			for f in v.fields {
				f_id := _ast_slice(src, f)
				// Enum fields can look like `Pressed = 0`; strip initializer.
				if eq := strings.index_byte(f_id, '='); eq >= 0 {
					f_id = strings.trim_space(f_id[:eq])
				}
				if f_id == "" do continue
				if strings.builder_len(vb) > 0 do strings.write_byte(&vb, ',')
				strings.write_string(&vb, f_id)
			}
			enum_map[d.name] = strings.to_string(vb)
		case ^ast.Selector_Expr:
			// Propagate enum type aliases across domain packages (e.g. `Stamp_Shape :: hot.Hot_CSG_Stamp_Shape`)
			if v.field != nil && v.field.name != "" {
				append(&enum_aliases, [2]string{d.name, v.field.name})
			}
		case ^ast.Proc_Lit:
			proc_lits[k] = rec
		case ^ast.Ident:
			ident_aliases[k] = rec
			append(&enum_aliases, [2]string{d.name, v.name})
		}
	}
	for al in enum_aliases {
		if ev, ok := enum_map[al[1]]; ok && !(al[0] in enum_map) {
			enum_map[al[0]] = ev
		}
	}

	// Collect all overload member names belonging to public `proc { ... }` groups
	// so the catalog exposes ONE clean group entry per package instead of spamming internal `*_self`/`*_u32`/`*_bitset` helpers!
	group_members := make(map[string]bool, 128, context.temp_allocator)
	for rec in records {
		if rec.private || _should_skip_proc(rec.name) do continue
		if pg, is_pg := rec.expr.derived.(^ast.Proc_Group); is_pg {
			for arg in pg.args {
				aname := _ast_slice(rec.src, arg)
				if aname != "" && aname != rec.name {
					group_members[_pkg_key(rec.spec.pkg_path, aname)] = true
				}
			}
		}
	}

	entries := make([dynamic]_Entry_Row, 0, 160, context.temp_allocator)
	seen := make(map[string]bool, 160, context.temp_allocator)

	for rec in records {
		if rec.private || _should_skip_proc(rec.name) do continue
		rk := _pkg_key(rec.spec.pkg_path, rec.name)
		if seen[rk] do continue
		if _, is_lit := rec.expr.derived.(^ast.Proc_Lit); is_lit && group_members[rk] {
			continue
		}

		target_rec := _Decl_Rec{}
		target_lit: ^ast.Proc_Lit = nil
		doc := rec.doc

		#partial switch v in rec.expr.derived {
		case ^ast.Proc_Lit:
			target_rec = rec
			target_lit = v
			if _first_param_uses_hot_api(target_rec.src, target_lit) do continue

		case ^ast.Proc_Group:
			// Prefer non-polymorphic `*_ctx` member, else any non-polymorphic member not taking `Engine_Hot_API`,
			// else any `*_ctx` / non-API member.
			chosen_name := ""
			for arg in v.args {
				aname := _ast_slice(rec.src, arg)
				if strings.has_suffix(aname, "_ctx") {
					if m, ok := proc_lits[_pkg_key(rec.spec.pkg_path, aname)]; ok {
						if mlit, ok_p := m.expr.derived.(^ast.Proc_Lit); ok_p {
							if mpt, ok_mpt := mlit.type.derived.(^ast.Proc_Type); ok_mpt && !_proc_is_polymorphic(mpt) {
								chosen_name = aname
								target_rec = m
								target_lit = mlit
								break
							}
						}
					}
				}
			}
			if target_lit == nil {
				for arg in v.args {
					aname := _ast_slice(rec.src, arg)
					if m, ok := proc_lits[_pkg_key(rec.spec.pkg_path, aname)]; ok {
						if mlit, ok_p := m.expr.derived.(^ast.Proc_Lit); ok_p && !_first_param_uses_hot_api(m.src, mlit) {
							if mpt, ok_mpt := mlit.type.derived.(^ast.Proc_Type); ok_mpt && !_proc_is_polymorphic(mpt) {
								chosen_name = aname
								target_rec = m
								target_lit = mlit
								break
							}
						}
					}
				}
			}
			if target_lit == nil {
				for arg in v.args {
					aname := _ast_slice(rec.src, arg)
					if strings.has_suffix(aname, "_ctx") {
						if m, ok := proc_lits[_pkg_key(rec.spec.pkg_path, aname)]; ok {
							chosen_name = aname
							target_rec = m
							target_lit, _ = m.expr.derived.(^ast.Proc_Lit)
							break
						}
					}
				}
			}
			if target_lit == nil {
				for arg in v.args {
					aname := _ast_slice(rec.src, arg)
					if m, ok := proc_lits[_pkg_key(rec.spec.pkg_path, aname)]; ok {
						if mlit, ok_p := m.expr.derived.(^ast.Proc_Lit); ok_p && !_first_param_uses_hot_api(m.src, mlit) {
							chosen_name = aname
							target_rec = m
							target_lit = mlit
							break
						}
					}
				}
			}
			if chosen_name == "" || target_lit == nil do continue
			if doc == "" do doc = target_rec.doc

		case ^ast.Ident:
			cur_name := v.name
			for _ in 0 ..< 4 {
				ck := _pkg_key(rec.spec.pkg_path, cur_name)
				if m, ok := proc_lits[ck]; ok {
					if mlit, ok_p := m.expr.derived.(^ast.Proc_Lit); ok_p {
						target_rec = m
						target_lit = mlit
					}
					break
				}
				if nxt, ok_a := ident_aliases[ck]; ok_a {
					if nxt_id, ok_i := nxt.expr.derived.(^ast.Ident); ok_i {
						cur_name = nxt_id.name
						continue
					}
				}
				break
			}
			if target_lit == nil || _first_param_uses_hot_api(target_rec.src, target_lit) do continue
			if doc == "" do doc = target_rec.doc

		case:
			continue
		}

		pt, ok_pt := target_lit.type.derived.(^ast.Proc_Type)
		if !ok_pt do continue

		params := make([dynamic]_Param_Row, 0, 8, context.temp_allocator)
		results := make([dynamic]_Param_Row, 0, 4, context.temp_allocator)
		_extract_params_from_field_list(target_rec.src, pt.params, &enum_map, false, &params)
		_extract_params_from_field_list(target_rec.src, pt.results, &enum_map, true, &results)

		seen[rk] = true
		append(&entries, _Entry_Row{
			name         = rec.name,
			import_path  = rec.spec.import_path,
			import_alias = rec.spec.import_alias,
			package_name = rec.spec.package_name,
			category     = rec.spec.category,
			rel_file     = rec.rel_file,
			line         = rec.line,
			doc          = doc,
			sig          = _format_sig(rec.spec.import_alias, rec.name, params[:], results[:]),
			is_pure      = _infer_is_pure(rec.spec.pkg_path, rec.name, params[:], results[:]),
			params       = params,
			results      = results,
		})
	}

	slice.sort_by(entries[:], proc(a, b: _Entry_Row) -> bool {
		if a.import_path != b.import_path do return a.import_path < b.import_path
		return a.name < b.name
	})

	b := strings.builder_make(0, 24 * 1024, context.temp_allocator)
	strings.write_string(&b, "// GENERATED FILE - DO NOT EDIT.\n")
	strings.write_string(&b, "// Built by `prebuild/bp_catalog_gen` from `haati/engine/{hot_api,move,phys,csg,vfx,audio}`.\n\n")
	strings.write_string(&b, "package engine\n\n")
	strings.write_string(&b, "import hot \"haati:engine/hot_api\"\n\n")
	strings.write_string(&b, `BP_Catalog_Static_Param :: struct {
	name:          string,
	pin_type:      hot.Hot_Pin_Type,
	odin_type:     string,
	custom_type:   string,
	enum_variants: string,
	pass_mode:     hot.Hot_Pass_Mode,
	container:     VG_Container_Kind,
	default_bool:  bool,
	default_int:   i32,
	default_u64:   u64,
	default_f32:   f32,
	default_vec3:  [3]f32,
	default_vec4:  [4]f32,
	default_str:   string,
}

BP_Catalog_Static_Entry :: struct {
	name:         string,
	import_path:  string,
	import_alias: string,
	package_name: string,
	category:     string,
	rel_file:     string,
	line:         int,
	doc:          string,
	sig:          string,
	is_pure:      bool,
	param_start:  u16,
	param_count:  u16,
	result_start: u16,
	result_count: u16,
}

`)

	write_param_row :: proc(b: ^strings.Builder, p: _Param_Row) {
		fmt.sbprintf(
			b,
			"\t{{name = %q, pin_type = .%s, odin_type = %q, custom_type = %q, enum_variants = %q, pass_mode = .%s, container = .%s, default_bool = %v, default_int = %d, default_u64 = %d, default_f32 = %g, default_vec3 = {{%g, %g, %g}}, default_vec4 = {{%g, %g, %g, %g}}, default_str = %q}},\n",
			p.name, p.pin_type, p.odin_type, p.custom_type, p.enum_variants,
			p.by_ref ? "By_Reference" : "Copy_Value", p.container,
			p.default_bool, p.default_int, p.default_u64, p.default_f32,
			p.default_vec3.x, p.default_vec3.y, p.default_vec3.z,
			p.default_vec4.x, p.default_vec4.y, p.default_vec4.z, p.default_vec4.w,
			p.default_str,
		)
	}

	_Span :: struct { p_start, p_count, r_start, r_count: int }
	spans := make([]_Span, len(entries), context.temp_allocator)
	flat_idx := 0
	for ent, ei in entries {
		spans[ei].p_start = flat_idx
		spans[ei].p_count = len(ent.params)
		flat_idx += len(ent.params)
		spans[ei].r_start = flat_idx
		spans[ei].r_count = len(ent.results)
		flat_idx += len(ent.results)
	}

	if flat_idx == 0 {
		strings.write_string(&b, "@(rodata)\nBP_STATIC_HOT_API_PARAMS := [0]BP_Catalog_Static_Param{}\n")
	} else {
		strings.write_string(&b, "@(rodata)\nBP_STATIC_HOT_API_PARAMS := [?]BP_Catalog_Static_Param{\n")
		for ent in entries {
			for p in ent.params do write_param_row(&b, p)
			for r in ent.results do write_param_row(&b, r)
		}
		strings.write_string(&b, "}\n")
	}

	if len(entries) == 0 {
		strings.write_string(&b, "\n@(rodata)\nBP_STATIC_HOT_API_CATALOG := [0]BP_Catalog_Static_Entry{}\n")
	} else {
		strings.write_string(&b, "\n@(rodata)\nBP_STATIC_HOT_API_CATALOG := [?]BP_Catalog_Static_Entry{\n")
		for ent, ei in entries {
			sp := spans[ei]
			fmt.sbprintf(
				&b,
				"\t{{name = %q, import_path = %q, import_alias = %q, package_name = %q, category = %q, rel_file = %q, line = %d, doc = %q, sig = %q, is_pure = %v, param_start = %d, param_count = %d, result_start = %d, result_count = %d}},\n",
				ent.name, ent.import_path, ent.import_alias, ent.package_name, ent.category,
				ent.rel_file, ent.line, ent.doc, ent.sig, ent.is_pure,
				sp.p_start, sp.p_count, sp.r_start, sp.r_count,
			)
		}
		strings.write_string(&b, "}\n")
	}

	db.emit(w, "haati/engine/bp_catalog_generated.odin", strings.to_string(b))
	return true
}
