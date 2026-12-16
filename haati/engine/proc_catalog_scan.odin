package engine

// Parallel Odin AST package scanner, tasks fingerprinting, `HTPCAT01` binary cache & split Engine/Project async refresh job.

import "base:intrinsics"
import "base:runtime"
import "core:fmt"
import "core:mem"
import "core:odin/ast"
import "core:odin/parser"
import "core:os"
import "core:path/filepath"
import "core:slice"
import "core:strconv"
import "core:strings"
import "core:sync"
import "haati:engine/core"
import hot "haati:engine/hot_api"

@(private = "file")
_Scan_Package_Task :: struct {
	dir_path:     string,
	import_alias: string,
	import_path:  string,
	category:     string,
	source:       Proc_Catalog_Source,
	file_rel_base: string,
}

@(private = "file")
_is_catalog_skipped_odin_file :: proc(name: string) -> bool {
	if !strings.has_suffix(name, ".odin") do return true
	lo := strings.to_lower(name, context.temp_allocator)
	if strings.has_suffix(lo, "_generated.odin") ||
	   strings.has_suffix(lo, "_abi_gen.odin") ||
	   strings.has_suffix(lo, "_test.odin") ||
	   strings.has_suffix(lo, "_tests.odin") {
		return true
	}
	non_win := [?]string{
		"_linux.odin", "_darwin.odin", "_freebsd.odin", "_openbsd.odin",
		"_netbsd.odin", "_unix.odin", "_posix.odin", "_js.odin",
		"_wasm.odin", "_haiku.odin", "_orca.odin", "_essence.odin",
		"_wasi.odin", "_sysv.odin", "_nolibc.odin", "_freestanding.odin",
		"_android.odin",
	}
	for suf in non_win {
		if strings.has_suffix(lo, suf) do return true
	}
	return false
}

@(private = "file")
_should_skip_dir_name :: proc(base: string, source: Proc_Catalog_Source = .Engine) -> bool {
	if base == "" do return true
	if base[0] == '.' do return true
	lo := strings.to_lower(base, context.temp_allocator)
	switch lo {
	case "builds", "library", "logs", "projectsettings", "usersettings", "cache", "samples",
	     "tests", "test", "examples", "example", "benchmarks", "benchmark",
	     "docs", "doc", "demos", "_internal", "obj", "tmp":
		return true
	}
	if source != .Stdlib {
		switch lo {
		case "registration", "hot_api", "tools", "external", "vendor":
			return true
		case "move", "phys", "csg", "vfx", "audio", "scene", "save", "cam", "ui", "anim", "ai", "dbg":
			// Only skip the 12 L0 domain leaf directories under `haati/engine/*` (scanned as `.Hot_API` explicitly),
			// never skipping `plugins/audio` or user project packages!
			if source == .Engine do return true
		}
	}
	return false
}

@(private = "file")
_collect_odin_packages_recursive :: proc(
	root_dir: string,
	imp_prefix: string,
	cat_prefix: string,
	rel_prefix: string,
	source: Proc_Catalog_Source,
	max_depth: int,
	out: ^[dynamic]_Scan_Package_Task,
	seen_dirs: ^map[string]bool,
	alloc: runtime.Allocator,
	skip_root_child: string = "",
) {
	if root_dir == "" || !os.exists(root_dir) do return

	_Walk_Item :: struct {
		dir:      string,
		rel_sub:  string,
		depth:    int,
	}
	stack := make([dynamic]_Walk_Item, 0, 32, context.temp_allocator)
	append(&stack, _Walk_Item{dir = root_dir, rel_sub = "", depth = 0})

	for len(stack) > 0 {
		cur := pop(&stack)
		dh, oerr := os.open(cur.dir)
		if oerr != nil do continue
		infos, rerr := os.read_dir(dh, -1, context.temp_allocator)
		os.close(dh)
		if rerr != nil {
			continue
		}
		defer os.file_info_slice_delete(infos, context.temp_allocator)

		has_odin := false
		for fi in infos {
			is_d := fi.type == .Directory || (fi.type == .Symlink && os.is_dir(fi.fullpath))
			if is_d {
				if cur.depth == 0 && skip_root_child != "" && strings.equal_fold(fi.name, skip_root_child) {
					continue
				}
				if cur.depth == 0 && source == .Plugin {
					proj_cfg, _ := filepath.join({fi.fullpath, PROJECT_MANIFEST_FILE}, context.temp_allocator)
					proj_cfg_legacy, _ := filepath.join({fi.fullpath, "haati.project.json"}, context.temp_allocator)
					proj_set, _ := filepath.join({fi.fullpath, PROJECT_SETTINGS_DIR}, context.temp_allocator)
					if os.exists(proj_cfg) || os.exists(proj_cfg_legacy) || os.is_dir(proj_set) {
						continue
					}
				}
				if cur.depth < max_depth && !_should_skip_dir_name(fi.name, source) {
					sub_rel := cur.rel_sub != "" ? fmt.tprintf("%s/%s", cur.rel_sub, fi.name) : fi.name
					append(&stack, _Walk_Item{dir = fi.fullpath, rel_sub = sub_rel, depth = cur.depth + 1})
				}
			} else if !_is_catalog_skipped_odin_file(fi.name) {
				has_odin = true
			}
		}

		if has_odin {
			norm_dir, _ := strings.replace_all(cur.dir, "\\", "/", context.temp_allocator)
			low_dir := strings.to_lower(norm_dir, context.temp_allocator)
			if seen_dirs[low_dir] do continue
			seen_dirs[strings.clone(low_dir, context.temp_allocator)] = true

			base := filepath.base(cur.dir)
			imp := ""
			alias := ""
			if imp_prefix != "" {
				if cur.rel_sub != "" {
					if strings.has_suffix(imp_prefix, ":") {
						imp = fmt.tprintf("%s%s", imp_prefix, cur.rel_sub)
					} else {
						imp = fmt.tprintf("%s/%s", imp_prefix, cur.rel_sub)
					}
				} else if strings.has_suffix(imp_prefix, ":") {
					// Package directly in collection root (e.g. `project:.`)
					imp = fmt.tprintf("%s.", imp_prefix)
				} else {
					imp = imp_prefix
				}
				alias = sanitize_odin_package_ident(base, context.temp_allocator, preserve_case = true)
			}
			cat := cur.rel_sub != "" ? fmt.tprintf("%s / %s", cat_prefix, cur.rel_sub) : cat_prefix
			rel_b := cur.rel_sub != "" ? (rel_prefix != "" ? fmt.tprintf("%s/%s", rel_prefix, cur.rel_sub) : cur.rel_sub) : rel_prefix
			append(out, _Scan_Package_Task{
				dir_path      = strings.clone(cur.dir, alloc),
				import_alias  = strings.clone(alias, alloc),
				import_path   = strings.clone(imp, alloc),
				category      = strings.clone(cat, alloc),
				source        = source,
				file_rel_base = strings.clone(rel_b, alloc),
			})
		}
	}
}

@(private = "file")
_cat_ast_slice :: proc(src: string, n: ^ast.Node) -> string {
	if n == nil || src == "" do return ""
	s := n.pos.offset
	e := n.end.offset
	if s < 0 || e < s || e > len(src) do return ""
	return strings.trim_space(src[s:e])
}

@(private = "file")
_cat_extract_doc :: proc(d: ^ast.Value_Decl) -> string {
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

@(private = "file")
_cat_has_private_attr :: proc(d: ^ast.Value_Decl) -> bool {
	if d == nil || d.attributes == nil do return false
	for a in d.attributes {
		if a == nil do continue
		for el in a.elems {
			if el == nil do continue
			if id, ok := el.derived.(^ast.Ident); ok && id.name == "private" do return true
			if fv, ok2 := el.derived.(^ast.Field_Value); ok2 {
				if fid, ok3 := fv.field.derived.(^ast.Ident); ok3 && fid.name == "private" do return true
			}
		}
	}
	return false
}

@(private = "file")
_cat_map_ast_type :: proc(
	src: string,
	texpr: ^ast.Expr,
	enum_map: ^map[string]string,
) -> (pin_type: hot.Hot_Pin_Type, odin_type, custom_type, enum_vars: string, container: VG_Container_Kind, pass_mode: hot.Hot_Pass_Mode, has_unbounded_poly: bool) {
	container = .Single
	pass_mode = .Copy_Value
	if texpr == nil do return .Raw_Ptr, "rawptr", "", "", .Single, .Copy_Value, false

	cur := texpr
	if ptr, ok := cur.derived.(^ast.Pointer_Type); ok {
		pass_mode = .By_Reference
		cur = ptr.elem
	}
	if cur != nil {
		#partial switch at in cur.derived {
		case ^ast.Dynamic_Array_Type:
			container = .Dynamic_Array
			cur = at.elem
		case ^ast.Array_Type:
			if at.len == nil {
				container = .Slice
				cur = at.elem
			} else {
				len_s := _cat_ast_slice(src, at.len)
				elem_s := _cat_ast_slice(src, at.elem)
				if elem_s == "u8" && len_s == "3" {
					return .Vec3, "[3]u8", "[3]u8", "", .Single, pass_mode, false
				}
				if elem_s == "f32" || elem_s == "f64" || strings.has_prefix(elem_s, "$") {
					ct := elem_s == "f64" ? fmt.tprintf("[%s]f64", len_s) : ""
					switch len_s {
					case "2": return .Vec2, _cat_ast_slice(src, texpr), ct, "", .Single, pass_mode, false
					case "3": return .Vec3, _cat_ast_slice(src, texpr), ct, "", .Single, pass_mode, false
					case "4": return .Vec4, _cat_ast_slice(src, texpr), ct, "", .Single, pass_mode, false
					}
				}
				container = .Fixed_Array
				cur = at.elem
			}
		}
	}

	raw_full := _cat_ast_slice(src, texpr)
	if cur != nil {
		if _, is_poly := cur.derived.(^ast.Poly_Type); is_poly {
			poly_raw := _cat_ast_slice(src, cur)
			if strings.contains(poly_raw, "[3]") do return .Vec3, raw_full, "", "", container, pass_mode, false
			if strings.contains(poly_raw, "[2]") do return .Vec2, raw_full, "", "", container, pass_mode, false
			if strings.contains(poly_raw, "[4]") do return .Vec4, raw_full, "", "", container, pass_mode, false
			if strings.contains(poly_raw, "Quaternion") do return .Quat, raw_full, "", "", container, pass_mode, false
			return .Float, raw_full, "", "", container, pass_mode, false
		}
	}

	leaf := cur != nil ? _cat_ast_slice(src, cur) : raw_full
	if strings.contains(leaf, "[3]") do return .Vec3, raw_full, "", "", container, pass_mode, false
	if strings.contains(leaf, "[2]") do return .Vec2, raw_full, "", "", container, pass_mode, false
	if strings.contains(leaf, "[4]") do return .Vec4, raw_full, "", "", container, pass_mode, false
	base := leaf
	if dot := strings.last_index_byte(leaf, '.'); dot >= 0 && dot + 1 < len(leaf) {
		base = leaf[dot + 1:]
	}
	// Instantiated matrix/vector aliases like `[3]$T` or `linalg.Vector3f32`
	if strings.has_prefix(base, "$") {
		return .Float, raw_full, "", "", container, pass_mode, false
	}
	if strings.contains(base, "Vector3") do return .Vec3, raw_full, "", "", container, pass_mode, false
	if strings.contains(base, "Vector2") do return .Vec2, raw_full, "", "", container, pass_mode, false
	if strings.contains(base, "Vector4") do return .Vec4, raw_full, "", "", container, pass_mode, false
	if strings.contains(base, "Quaternion") do return .Quat, raw_full, base, "", container, pass_mode, false

	if ev, has_ev := enum_map[base]; has_ev {
		return .Enum_U8, raw_full, base, ev, container, pass_mode, false
	}

	switch base {
	case "bool", "b8":
		return .Bool, raw_full, "", "", container, pass_mode, false
	case "b16", "b32", "b64":
		return .Bool, raw_full, base, "", container, pass_mode, false
	case "u8", "byte":
		return .U8, raw_full, "", "", container, pass_mode, false
	case "i8":
		return .I8, raw_full, "", "", container, pass_mode, false
	case "u16":
		return .U16, raw_full, "", "", container, pass_mode, false
	case "i16":
		return .I16, raw_full, "", "", container, pass_mode, false
	case "u32":
		return .U32, raw_full, "", "", container, pass_mode, false
	case "u64":
		return .U64, raw_full, "", "", container, pass_mode, false
	case "uint", "uintptr":
		return .U64, raw_full, base, "", container, pass_mode, false
	case "i64":
		return .Int64, raw_full, "", "", container, pass_mode, false
	case "int":
		return .Int64, raw_full, "int", "", container, pass_mode, false
	case "i32":
		return .Int, raw_full, "", "", container, pass_mode, false
	case "rune":
		return .Int, raw_full, "rune", "", container, pass_mode, false
	case "f32", "f16":
		return .Float, raw_full, "", "", container, pass_mode, false
	case "f64":
		return .F64, raw_full, "", "", container, pass_mode, false
	case "string":
		return .String, raw_full, "string", "", container, pass_mode, false
	case "cstring":
		return .String, raw_full, "cstring", "", container, pass_mode, false
	case "rawptr":
		return .Raw_Ptr, raw_full, "", "", container, .Copy_Value, false
	case "Hot_Entity", "Entity", "Transform_Handle", "Handle":
		return .Entity, raw_full, base, "", container, pass_mode, false
	case "Hot_Delegate":
		return .Delegate, raw_full, base, "", container, pass_mode, false
	case "Hot_Gameplay_Tag", "Gameplay_Tag":
		return .Gameplay_Tag, raw_full, base, "", container, pass_mode, false
	case "quaternion128", "Quat":
		return .Quat, raw_full, base, "", container, pass_mode, false
	case "Vec2":
		return .Vec2, raw_full, "", "", container, pass_mode, false
	case "Vec3":
		return .Vec3, raw_full, "", "", container, pass_mode, false
	case "Vec4", "Color":
		return .Vec4, raw_full, "", "", container, pass_mode, false
	}

	return .Struct_Val, raw_full, base, "", container, pass_mode, false
}

@(private = "file")
_cat_populate_default :: proc(pr: ^Proc_Catalog_Param, def_txt: string, alloc: runtime.Allocator) {
	if def_txt == "" do return
	t := strings.trim_space(def_txt)
	#partial switch pr.pin_type {
	case .Bool:
		pr.default_bool = (t == "true")
	case .Int, .I8, .I16:
		if iv, ok := strconv.parse_int(t); ok do pr.default_int = i32(iv)
	case .U8, .U16, .U32, .U64:
		if uv, ok := strconv.parse_u64(t); ok {
			pr.default_u64 = uv
			pr.default_int = i32(min(uv, u64(max(i32))))
		}
	case .Enum_U8:
		if pr.enum_variants != "" {
			clean := strings.trim_prefix(t, ".")
			if dot := strings.last_index_byte(clean, '.'); dot >= 0 && dot + 1 < len(clean) {
				clean = clean[dot + 1:]
			}
			idx := 0
			rem := pr.enum_variants
			for len(rem) > 0 {
				sep := strings.index_byte(rem, ',')
				it := sep >= 0 ? rem[:sep] : rem
				if it == clean {
					pr.default_u64 = u64(idx)
					pr.default_int = i32(idx)
					break
				}
				idx += 1
				if sep < 0 do break
				rem = rem[sep + 1:]
			}
		}
	case .Float, .F64:
		if fv, ok := strconv.parse_f32(t); ok do pr.default_f32 = fv
	case .String, .Asset:
		if len(t) >= 2 && ((t[0] == '"' && t[len(t)-1] == '"') || (t[0] == '`' && t[len(t)-1] == '`')) {
			pr.default_str = strings.clone(t[1 : len(t)-1], alloc)
		}
	}
}

@(private = "file")
_cat_infer_is_pure :: proc(source: Proc_Catalog_Source, import_path: string, name: string, params: []Proc_Catalog_Param, results: []Proc_Catalog_Param) -> bool {
	if len(results) == 0 do return false
	for p in params {
		if p.pass_mode == .By_Reference do return false
	}
	if source == .Stdlib {
		// Most pure stdlib functions in math/strings/slice have no pointer inputs, except writers/printers/rand-seed.
		ln := strings.to_lower(name, context.temp_allocator)
		if strings.has_prefix(ln, "print") || strings.has_prefix(ln, "write_") || strings.has_prefix(ln, "reset") ||
		   strings.has_prefix(ln, "free") || strings.has_prefix(ln, "delete") || strings.has_prefix(ln, "init") ||
		   strings.has_prefix(ln, "destroy") || strings.has_prefix(ln, "set_") || strings.has_prefix(ln, "sleep") {
			return false
		}
		return true
	}
	ln := strings.to_lower(name, context.temp_allocator)
	switch import_path {
	case "haati:engine/csg", "haati:engine/vfx", "haati:engine/dbg":
		return false
	case "haati:engine/audio":
		return ln == "is_voice_playing"
	case "haati:engine/scene":
		return ln == "active_name" || ln == "find_by_name"
	case "haati:engine/save":
		return strings.has_prefix(ln, "get_") || strings.has_prefix(ln, "has_")
	case "haati:engine/cam":
		if strings.has_prefix(ln, "set_") || strings.has_prefix(ln, "add_") do return false
		return true
	case "haati:engine/ui":
		return ln == "is_pointer_over_ui"
	case "haati:engine/anim":
		return ln == "is_playing" || ln == "get_time"
	case "haati:engine/ai":
		if ln == "find_path_move" || ln == "eqs_run_query" do return false
		return true
	case "haati:engine/move":
		if ln == "collide_and_slide" do return false
		return true
	case "haati:engine/phys":
		if strings.has_prefix(ln, "set_") || strings.has_prefix(ln, "add_") ||
		   strings.has_prefix(ln, "bind_") || strings.has_prefix(ln, "unbind_") {
			return false
		}
		return true
	}
	impure := [?]string{
		"bind_", "unbind_", "swap_", "set_", "delay", "print", "log_", "spawn_", "destroy_",
		"play_", "apply_", "add_", "remove_", "clear_", "write_", "stamp_",
		"bend_", "slice_", "paint_", "collide_and_slide", "mesh_stamp", "dent", "eqs_",
		"register_", "emit_", "broadcast_", "ai_find_path", "async_write", "async_read", "water_add_ripple",
		"init", "shutdown", "update", "draw", "render", "save", "load", "delete",
	}
	for pref in impure {
		if strings.has_prefix(ln, pref) do return false
	}
	return true
}

@(private = "file")
_cat_extract_fields :: proc(
	src: string,
	fl: ^ast.Field_List,
	enum_map: ^map[string]string,
	is_results: bool,
	out: ^[dynamic]Proc_Catalog_Param,
	alloc: runtime.Allocator,
) -> (valid: bool, compat: Proc_Catalog_Graph_Compat) {
	if fl == nil do return true, .Full_Node
	compat = .Full_Node
	for f, fi in fl.list {
		if f == nil do continue
		if f.type != nil {
			if _, is_ell := f.type.derived.(^ast.Ellipsis); is_ell {
				compat = .Text_Inline_Only
				continue
			}
			if _, is_proc_t := f.type.derived.(^ast.Proc_Type); is_proc_t {
				compat = .Text_Inline_Only
			}
		}
		type_str := f.type != nil ? _cat_ast_slice(src, f.type) : ""
		def_str  := f.default_value != nil ? _cat_ast_slice(src, f.default_value) : ""
		if strings.contains(type_str, "proc(") || strings.contains(type_str, "proc ") {
			compat = .Text_Inline_Only
		} else if strings.contains_rune(type_str, '$') {
			// Fixed-width vector & quaternion poly specializations (`$T/[2|3|4]$E`, `[3]$T`,
			// `$T/Quaternion`) map to concrete typed Blueprint pins (`.Vec2`/`.Vec3`/`.Vec4`/`.Quat`)
			// and stay `.Full_Node`; unconstrained `$T`, `^$T`, and generic slices `$T/[]$E`
			// classify as `.Text_Inline_Only` (pre-wired inline Odin node in graphs).
			is_concrete_vec_poly := strings.contains(type_str, "[2]") ||
				strings.contains(type_str, "[3]") ||
				strings.contains(type_str, "[4]") ||
				strings.contains(type_str, "Quaternion")
			if !is_concrete_vec_poly {
				compat = .Text_Inline_Only
			}
		}
		if strings.contains(def_str, "#caller_location") || strings.contains(type_str, "Source_Code_Location") {
			if compat == .Full_Node do compat = .Default_Args_Folded
			continue
		}

		skip := false
		if !is_results {
			for nm in f.names {
				ns := _cat_ast_slice(src, nm)
				if strings.has_prefix(ns, "$") {
					compat = .Text_Inline_Only
				}
				if f.default_value != nil && (ns == "allocator" || ns == "loc") {
					if compat == .Full_Node do compat = .Default_Args_Folded
					skip = true
					break
				}
			}
		}
		if skip do continue

		pt, ot, ct, ev, ck, pm, _ := _cat_map_ast_type(src, f.type, enum_map)
		if f.type == nil && f.default_value != nil {
			if def_str == "true" || def_str == "false" {
				pt = .Bool; ot = "bool"
			} else if strings.has_prefix(def_str, "\"") {
				pt = .String; ot = "string"
			} else if strings.contains_rune(def_str, '.') {
				pt = .Float; ot = "f32"
			} else {
				pt = .Int; ot = "int"
			}
		}

		if len(f.names) == 0 {
			pname := is_results ? (fi == 0 ? "Result" : fmt.tprintf("Result_%d", fi)) : fmt.tprintf("arg_%d", fi)
			pr := Proc_Catalog_Param{
				name          = strings.clone(pname, alloc),
				pin_type      = pt,
				odin_type     = strings.clone(ot, alloc),
				custom_type   = _clone_cat_str(ct, alloc),
				enum_variants = _clone_cat_str(ev, alloc),
				pass_mode     = pm,
				container     = ck,
			}
			_cat_populate_default(&pr, def_str, alloc)
			append(out, pr)
			continue
		}

		for nm in f.names {
			pname := _cat_ast_slice(src, nm)
			if strings.has_prefix(pname, "$") {
				compat = .Text_Inline_Only
				pname = pname[1:]
			}
			if pname == "" || pname == "_" {
				pname = is_results ? fmt.tprintf("Result_%d", len(out)) : fmt.tprintf("arg_%d", len(out))
			}
			pr := Proc_Catalog_Param{
				name          = strings.clone(pname, alloc),
				pin_type      = pt,
				odin_type     = strings.clone(ot, alloc),
				custom_type   = _clone_cat_str(ct, alloc),
				enum_variants = _clone_cat_str(ev, alloc),
				pass_mode     = pm,
				container     = ck,
			}
			_cat_populate_default(&pr, def_str, alloc)
			append(out, pr)
		}
	}
	return true, compat
}

@(private = "file")
_cat_scan_package_task :: proc(task: _Scan_Package_Task, out_entries: ^[dynamic]Proc_Catalog_Entry, alloc: runtime.Allocator) -> (parsed_pkg_name: string) {
	dh, oerr := os.open(task.dir_path)
	if oerr != nil do return
	infos, rerr := os.read_dir(dh, -1, context.temp_allocator)
	os.close(dh)
	if rerr != nil do return
	defer os.file_info_slice_delete(infos, context.temp_allocator)

	_Raw_Decl :: struct {
		name:     string,
		src:      string,
		rel_file: string,
		line:     int,
		doc:      string,
		expr:     ^ast.Expr,
	}

	pkg_arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&pkg_arena, runtime.default_allocator(), runtime.default_allocator())
	defer mem.dynamic_arena_destroy(&pkg_arena)
	palloc := mem.dynamic_arena_allocator(&pkg_arena)

	raw_decls   := make([dynamic]_Raw_Decl, 0, 64, palloc)
	enum_map    := make(map[string]string, 16, palloc)
	proc_lits   := make(map[string]_Raw_Decl, 64, palloc)
	ident_alias := make(map[string]_Raw_Decl, 32, palloc)
	pkg_name    := ""

	for fi in infos {
		if fi.type == .Directory || _is_catalog_skipped_odin_file(fi.name) do continue
		if task.source == .Stdlib && fi.size > 1024 * 1024 do continue
		raw_bytes, rd_err := os.read_entire_file(fi.fullpath, palloc)
		if rd_err != nil do continue

		raw_src := string(raw_bytes)
		safe_src := raw_src
		if task.source == .Project {
			s2, depth_ok := odin_prepare_src_for_safe_parse(raw_src, fi.fullpath, palloc, _silent_b2_parse_err)
			if !depth_ok do continue
			safe_src = s2
		} else if too_deep, _, _ := odin_exceeds_parse_nesting_depth(raw_src, MAX_ODIN_PARSE_NESTING_DEPTH); too_deep {
			continue
		}

		f := ast.File{src = safe_src, fullpath = fi.fullpath}
		p := parser.Parser{err = _silent_b2_parse_err, warn = _silent_b2_parse_err, flags = {.Optional_Semicolons}}
		prev_a := context.allocator
		context.allocator = palloc
		_ = parser.parse_file(&p, &f)
		context.allocator = prev_a

		if pkg_name == "" && f.pkg_name != "" {
			pkg_name = strings.clone(f.pkg_name, alloc)
		}
		if f.pkg_name == "main" && task.source != .Project do continue

		rel_file := fmt.aprintf("%s/%s", task.file_rel_base, fi.name, allocator = palloc)

		for decl_s in f.decls {
			vd, is_vd := decl_s.derived_stmt.(^ast.Value_Decl)
			if !is_vd || vd.is_mutable || len(vd.names) == 0 || len(vd.values) == 0 do continue
			if _cat_has_private_attr(vd) do continue

			dname := _cat_ast_slice(safe_src, vd.names[0])
			if dname == "" || strings.has_prefix(dname, "_") do continue
			if len(vd.attributes) > 0 {
				// Quick check for @(test) / @(fini) / @(init) lifecycle hooks
				skip_hook := false
				for a in vd.attributes {
					if a == nil do continue
					for el in a.elems {
						anm := _cat_ast_slice(safe_src, el)
						if anm == "test" || anm == "init" || anm == "fini" {
							skip_hook = true
							break
						}
					}
				}
				if skip_hook do continue
			}

			val := vd.values[0]
			rec := _Raw_Decl{
				name     = strings.clone(dname, palloc),
				src      = safe_src,
				rel_file = rel_file,
				line     = vd.pos.line,
				doc      = strings.clone(_cat_extract_doc(vd), palloc),
				expr     = val,
			}
			append(&raw_decls, rec)

			#partial switch v in val.derived {
			case ^ast.Enum_Type:
				// Only inline compact enums (<= 512 bytes) onto struct/proc param pins so huge
				// C-binding enums (e.g. Vulkan StructureType = 1500 variants) don't clone 50KB x 1500x.
				// Full variant lists still live once on the `.Enum` catalog entry via `proc_catalog_find_type_fields`.
				vb := strings.builder_make(0, 64, palloc)
				too_big := false
				for ef in v.fields {
					f_id := _cat_ast_slice(safe_src, ef)
					if eq := strings.index_byte(f_id, '='); eq >= 0 {
						f_id = strings.trim_space(f_id[:eq])
					}
					if f_id == "" do continue
					if strings.builder_len(vb) + len(f_id) + 1 > 512 {
						too_big = true
						break
					}
					if strings.builder_len(vb) > 0 do strings.write_byte(&vb, ',')
					strings.write_string(&vb, f_id)
				}
				if !too_big {
					enum_map[rec.name] = strings.to_string(vb)
				}
			case ^ast.Proc_Lit:
				proc_lits[rec.name] = rec
			case ^ast.Ident:
				ident_alias[rec.name] = rec
			}
		}
	}

	eff_alias := task.import_alias
	if task.source != .Hot_API && pkg_name != "" && pkg_name != "main" {
		eff_alias = pkg_name
	}
	parsed_pkg_name = pkg_name

	seen_names := make(map[string]bool, 64, context.temp_allocator)
	for rec in raw_decls {
		if seen_names[rec.name] do continue

		target := _Raw_Decl{}
		lit: ^ast.Proc_Lit = nil
		entry_kind := Proc_Catalog_Entry_Kind.Procedure
		doc := rec.doc

		_cat_format_ast_proc_sig :: proc(src, alias, name: string, pt: ^ast.Proc_Type, out_alloc: runtime.Allocator) -> string {
			if pt == nil do return ""
			sb := strings.builder_make(0, 128, context.temp_allocator)
			if alias != "" {
				fmt.sbprintf(&sb, "%s.%s(", alias, name)
			} else {
				fmt.sbprintf(&sb, "%s(", name)
			}
			if pt.params != nil {
				p_idx := 0
				for fld in pt.params.list {
					if fld == nil do continue
					t_str := fld.type != nil ? _cat_ast_slice(src, fld.type) : ""
					d_str := fld.default_value != nil ? _cat_ast_slice(src, fld.default_value) : ""
					if len(fld.names) == 0 {
						if p_idx > 0 do strings.write_string(&sb, ", ")
						if t_str != "" do strings.write_string(&sb, t_str)
						if d_str != "" {
							strings.write_string(&sb, " = ")
							strings.write_string(&sb, d_str)
						}
						p_idx += 1
					} else {
						for nm in fld.names {
							if p_idx > 0 do strings.write_string(&sb, ", ")
							n_str := _cat_ast_slice(src, nm)
							strings.write_string(&sb, n_str)
							if t_str != "" {
								strings.write_string(&sb, ": ")
								strings.write_string(&sb, t_str)
								if d_str != "" {
									strings.write_string(&sb, " = ")
									strings.write_string(&sb, d_str)
								}
							} else if d_str != "" {
								strings.write_string(&sb, " := ")
								strings.write_string(&sb, d_str)
							}
							p_idx += 1
						}
					}
				}
			}
			strings.write_byte(&sb, ')')
			if pt.results != nil && len(pt.results.list) > 0 {
				res_parts := make([dynamic]string, 0, len(pt.results.list), context.temp_allocator)
				has_named := false
				for rf in pt.results.list {
					if rf == nil do continue
					rt := rf.type != nil ? _cat_ast_slice(src, rf.type) : ""
					if len(rf.names) > 0 {
						has_named = true
						for rn in rf.names {
							append(&res_parts, fmt.tprintf("%s: %s", _cat_ast_slice(src, rn), rt))
						}
					} else if rt != "" {
						append(&res_parts, rt)
					}
				}
				if len(res_parts) == 1 && !has_named {
					fmt.sbprintf(&sb, " -> %s", res_parts[0])
				} else if len(res_parts) > 0 {
					strings.write_string(&sb, " -> (")
					for rp, ri in res_parts {
						if ri > 0 do strings.write_string(&sb, ", ")
						strings.write_string(&sb, rp)
					}
					strings.write_byte(&sb, ')')
				}
			}
			return strings.clone(strings.to_string(sb), out_alloc)
		}

		overload_sigs_buf := make([dynamic]string, 0, 4, alloc)

		#partial switch v in rec.expr.derived {
		case ^ast.Struct_Type:
			st_fields := make([dynamic]Proc_Catalog_Param, 0, 8, alloc)
			if v.fields != nil {
				for fl in v.fields.list {
					if fl == nil do continue
					f_pt, f_ot, f_ct, f_ev, f_ck, f_pm, _ := _cat_map_ast_type(rec.src, fl.type, &enum_map)
					if len(fl.names) == 0 && fl.type != nil {
						append(&st_fields, Proc_Catalog_Param{
							name          = strings.clone("using", alloc),
							pin_type      = f_pt,
							odin_type     = strings.clone(f_ot, alloc),
							custom_type   = _clone_cat_str(f_ct, alloc),
							enum_variants = _clone_cat_str(f_ev, alloc),
							pass_mode     = f_pm,
							container     = f_ck,
						})
					} else {
						for nm in fl.names {
							fnm := _cat_ast_slice(rec.src, nm)
							if fnm == "" || strings.has_prefix(fnm, "_") do continue
							append(&st_fields, Proc_Catalog_Param{
								name          = strings.clone(fnm, alloc),
								pin_type      = f_pt,
								odin_type     = strings.clone(f_ot, alloc),
								custom_type   = _clone_cat_str(f_ct, alloc),
								enum_variants = _clone_cat_str(f_ev, alloc),
								pass_mode     = f_pm,
								container     = f_ck,
							})
						}
					}
				}
			}
			sig_s := fmt.aprintf("struct (%d field(s))", len(st_fields), allocator = alloc)
			seen_names[rec.name] = true
			append(out_entries, Proc_Catalog_Entry{
				name         = strings.clone(rec.name, alloc),
				import_alias = _clone_cat_str(eff_alias, alloc),
				import_path  = _clone_cat_str(task.import_path, alloc),
				package_name = pkg_name,
				category     = _clone_cat_str(task.category, alloc),
				kind         = .Struct,
				source       = task.source,
				rel_file     = strings.clone(rec.rel_file, alloc),
				line         = rec.line,
				doc          = _clone_cat_str(doc, alloc),
				sig          = sig_s,
				params       = st_fields[:],
			})
			continue

		case ^ast.Enum_Type:
			ev_fields := make([dynamic]Proc_Catalog_Param, 0, len(v.fields), alloc)
			for ef in v.fields {
				f_id := _cat_ast_slice(rec.src, ef)
				if eq := strings.index_byte(f_id, '='); eq >= 0 {
					f_id = strings.trim_space(f_id[:eq])
				}
				if f_id == "" do continue
				append(&ev_fields, Proc_Catalog_Param{
					name      = strings.clone(f_id, alloc),
					pin_type  = .Enum_U8,
					odin_type = strings.clone(rec.name, alloc),
				})
			}
			sig_s := fmt.aprintf("enum (%d variants)", len(ev_fields), allocator = alloc)
			seen_names[rec.name] = true
			append(out_entries, Proc_Catalog_Entry{
				name         = strings.clone(rec.name, alloc),
				import_alias = _clone_cat_str(eff_alias, alloc),
				import_path  = _clone_cat_str(task.import_path, alloc),
				package_name = pkg_name,
				category     = _clone_cat_str(task.category, alloc),
				kind         = .Enum,
				source       = task.source,
				rel_file     = strings.clone(rec.rel_file, alloc),
				line         = rec.line,
				doc          = _clone_cat_str(doc, alloc),
				sig          = sig_s,
				params       = ev_fields[:],
			})
			continue

		case ^ast.Basic_Lit:
			val_s := _cat_ast_slice(rec.src, rec.expr)
			if len(val_s) > 48 do val_s = fmt.tprintf("%s...", val_s[:48])
			sig_s := fmt.aprintf("const = %s", val_s, allocator = alloc)
			seen_names[rec.name] = true
			append(out_entries, Proc_Catalog_Entry{
				name         = strings.clone(rec.name, alloc),
				import_alias = _clone_cat_str(eff_alias, alloc),
				import_path  = _clone_cat_str(task.import_path, alloc),
				package_name = pkg_name,
				category     = _clone_cat_str(task.category, alloc),
				kind         = .Const,
				source       = task.source,
				rel_file     = strings.clone(rec.rel_file, alloc),
				line         = rec.line,
				doc          = _clone_cat_str(doc, alloc),
				sig          = sig_s,
			})
			continue

		case ^ast.Distinct_Type:
			rhs_s := _cat_ast_slice(rec.src, v.type)
			if len(rhs_s) > 64 do rhs_s = fmt.tprintf("%s...", rhs_s[:64])
			sig_s := fmt.aprintf("distinct %s", rhs_s, allocator = alloc)
			seen_names[rec.name] = true
			append(out_entries, Proc_Catalog_Entry{
				name         = strings.clone(rec.name, alloc),
				import_alias = _clone_cat_str(eff_alias, alloc),
				import_path  = _clone_cat_str(task.import_path, alloc),
				package_name = pkg_name,
				category     = _clone_cat_str(task.category, alloc),
				kind         = .Type_Alias,
				source       = task.source,
				rel_file     = strings.clone(rec.rel_file, alloc),
				line         = rec.line,
				doc          = _clone_cat_str(doc, alloc),
				sig          = sig_s,
			})
			continue

		case ^ast.Proc_Lit:
			target = rec
			lit = v
			entry_kind = .Procedure
		case ^ast.Proc_Group:
			entry_kind = .Proc_Group
			// Pick the best primary overload for Blueprint pins, AND keep ALL member overloads in `overload_sigs_buf`!
			best_score := -1
			_Ov_Cand :: struct { sig: string, score: int }
			ov_cands := make([dynamic]_Ov_Cand, 0, len(v.args), context.temp_allocator)
			ov_seen := make(map[string]bool, max(len(v.args), 4), context.temp_allocator)
			for arg in v.args {
				aname := _cat_ast_slice(rec.src, arg)
				if m, ok := proc_lits[aname]; ok {
					sc := 10
					la := strings.to_lower(aname, context.temp_allocator)
					if strings.has_suffix(la, "_ctx") do sc = 100
					else if strings.has_suffix(la, "_u32") && !strings.contains(la, "_id_") do sc = 95
					else if strings.has_suffix(la, "_self") || strings.has_suffix(la, "_self_u32") do sc = 92
					else if strings.has_suffix(la, "_f32") || strings.contains(la, "vector3f32") || strings.contains(la, "cross3") do sc = 90
					else if mlit, ok_ml := m.expr.derived.(^ast.Proc_Lit); ok_ml && mlit.type != nil {
						pt_raw := _cat_ast_slice(m.src, mlit.type)
						if strings.contains(pt_raw, "[3]") do sc = 80
						else if strings.contains(pt_raw, "f32") do sc = 70
					}
					if sc == 10 {
						if strings.contains(la, "string") do sc = 50
						else if strings.contains(la, "scalar_") || strings.has_suffix(la, "_f16") || strings.has_suffix(la, "_f64") do sc = 2
					}
					if mlit, ok_ml := m.expr.derived.(^ast.Proc_Lit); ok_ml && mlit.type != nil {
						if mpt, ok_mpt := mlit.type.derived.(^ast.Proc_Type); ok_mpt {
							msig := _cat_format_ast_proc_sig(m.src, eff_alias, rec.name, mpt, context.temp_allocator)
							if msig != "" && !(msig in ov_seen) {
								ov_seen[msig] = true
								append(&ov_cands, _Ov_Cand{sig = msig, score = sc})
							}
						}
					}
					if sc > best_score {
						best_score = sc
						target = m
						lit, _ = m.expr.derived.(^ast.Proc_Lit)
					}
				}
			}
			if len(ov_cands) > 1 {
				slice.sort_by(ov_cands[:], proc(a, b: _Ov_Cand) -> bool { return a.score > b.score })
			}
			for oc in ov_cands {
				append(&overload_sigs_buf, strings.clone(oc.sig, alloc))
			}
			if lit == nil do continue
			if doc == "" do doc = target.doc
		case ^ast.Ident:
			cur := v.name
			for _ in 0 ..< 4 {
				if m, ok := proc_lits[cur]; ok {
					target = m
					lit, _ = m.expr.derived.(^ast.Proc_Lit)
					break
				}
				if nxt, ok2 := ident_alias[cur]; ok2 {
					if ni, ok3 := nxt.expr.derived.(^ast.Ident); ok3 {
						cur = ni.name
						continue
					}
				}
				break
			}
			if lit == nil do continue
			if doc == "" do doc = target.doc
		case:
			continue
		}

		if lit == nil || lit.type == nil do continue
		pt, ok_pt := lit.type.derived.(^ast.Proc_Type)
		if !ok_pt do continue

		// Skip host runtime / compiler intrinsics unless project/hot_api
		if task.source != .Project && strings.contains(target.src[max(lit.type.pos.offset, 0):min(lit.type.end.offset, len(target.src))], "#type") {
			continue
		}

		params_buf  := make([dynamic]Proc_Catalog_Param, 0, 6, alloc)
		results_buf := make([dynamic]Proc_Catalog_Param, 0, 2, alloc)
		ok_p, p_compat := _cat_extract_fields(target.src, pt.params, &enum_map, false, &params_buf, alloc)
		if !ok_p do continue
		ok_r, r_compat := _cat_extract_fields(target.src, pt.results, &enum_map, true, &results_buf, alloc)
		if !ok_r do continue
		eff_compat := p_compat
		if u8(r_compat) > u8(eff_compat) do eff_compat = r_compat
		// Inherit resolved type for polymorphic back-reference results like `-> (c: T)` when first param is `$T/...`
		if len(params_buf) > 0 {
			for &rr in results_buf {
				if rr.pin_type == .Struct_Val && (rr.custom_type == "T" || rr.custom_type == "V" || rr.custom_type == "E" || rr.custom_type == "Q") {
					rr.pin_type = params_buf[0].pin_type
					rr.custom_type = _clone_cat_str(params_buf[0].custom_type, alloc)
				}
			}
		}

		sig_str := _cat_format_ast_proc_sig(target.src, eff_alias, rec.name, pt, alloc)
		if sig_str == "" {
			sb_sig := strings.builder_make(0, 96, context.temp_allocator)
			if eff_alias != "" {
				fmt.sbprintf(&sb_sig, "%s.%s(", eff_alias, rec.name)
			} else {
				fmt.sbprintf(&sb_sig, "%s(", rec.name)
			}
			for pr, pi in params_buf {
				if pi > 0 do strings.write_string(&sb_sig, ", ")
				fmt.sbprintf(&sb_sig, "%s: %s", pr.name, pr.odin_type)
			}
			strings.write_byte(&sb_sig, ')')
			if len(results_buf) == 1 {
				fmt.sbprintf(&sb_sig, " -> %s", results_buf[0].odin_type)
			} else if len(results_buf) > 1 {
				strings.write_string(&sb_sig, " -> (")
				for rr, ri in results_buf {
					if ri > 0 do strings.write_string(&sb_sig, ", ")
					fmt.sbprintf(&sb_sig, "%s: %s", rr.name, rr.odin_type)
				}
				strings.write_byte(&sb_sig, ')')
			}
			sig_str = strings.clone(strings.to_string(sb_sig), alloc)
		}

		seen_names[rec.name] = true
		append(out_entries, Proc_Catalog_Entry{
			name          = strings.clone(rec.name, alloc),
			import_alias  = _clone_cat_str(eff_alias, alloc),
			import_path   = _clone_cat_str(task.import_path, alloc),
			package_name  = pkg_name,
			category      = _clone_cat_str(task.category, alloc),
			kind          = entry_kind,
			source        = task.source,
			rel_file      = strings.clone(rec.rel_file, alloc),
			line          = rec.line,
			doc           = _clone_cat_str(doc, alloc),
			sig           = sig_str,
			overload_sigs = len(overload_sigs_buf) > 0 ? overload_sigs_buf[:] : nil,
			is_pure       = _cat_infer_is_pure(task.source, task.import_path, rec.name, params_buf[:], results_buf[:]),
			graph_compat  = eff_compat,
			params        = params_buf[:],
			results       = results_buf[:],
		})
	}
	return
}

@(private = "package")
_Refresh_Job_Args :: struct {
	seq:          u64,
	project_root: string,
}

@(private = "file")
_Index_Chunk_Ctx :: struct {
	tasks:       []_Scan_Package_Task,
	buckets:     [][dynamic]Proc_Catalog_Entry,
	pkg_names:   []string,
	arenas:      []mem.Dynamic_Arena,
}

@(private = "file")
_index_worker_range :: proc(start_idx, end_idx: int, user_data: rawptr) {
	ctx := (^_Index_Chunk_Ctx)(user_data)
	if ctx == nil || intrinsics.atomic_load_explicit(&_cat.shutting_down, .Acquire) do return
	for i in start_idx ..< end_idx {
		if intrinsics.atomic_load_explicit(&_cat.shutting_down, .Acquire) do break
		a := mem.dynamic_arena_allocator(&ctx.arenas[i])
		ctx.pkg_names[i] = _cat_scan_package_task(ctx.tasks[i], &ctx.buckets[i], a)
	}
}

@(private = "file")
_PROC_CATALOG_BIN_MAGIC :: "HTPCAT01"
_PROC_CATALOG_BIN_VER   :: u32(9)

@(private = "file")
_fnv1a_mix_u64 :: #force_inline proc(h, v: u64) -> u64 {
	return (h ~ v) * 1099511628211
}

@(private = "file")
_fnv1a_mix_str :: proc(h: u64, s: string) -> u64 {
	cur := h
	for i in 0 ..< len(s) {
		cur = (cur ~ u64(s[i])) * 1099511628211
	}
	return (cur ~ u64(len(s))) * 1099511628211
}

proc_catalog_compute_tasks_fingerprint :: proc(tasks: []_Scan_Package_Task, eng_r, proj_r: string, odin_root := "") -> u64 {
	per_task := make([]u64, len(tasks), context.temp_allocator)
	if len(tasks) > 0 {
		_FP_Ctx :: struct {
			tasks:  []_Scan_Package_Task,
			hashes: []u64,
		}
		ctx := _FP_Ctx{tasks = tasks, hashes = per_task}
		core.job_parallel_for(len(tasks), 2, proc(start_idx, end_idx: int, ud: rawptr) {
			c := (^_FP_Ctx)(ud)
			def_alloc := runtime.default_allocator()
			for i in start_idx ..< end_idx {
				t := c.tasks[i]
				h: u64 = 14695981039346656037
				h = _fnv1a_mix_str(h, t.dir_path)
				h = _fnv1a_mix_str(h, t.import_path)
				if hd, herr := os.open(t.dir_path); herr == nil {
					if infos, rerr := os.read_dir(hd, -1, def_alloc); rerr == nil {
						for fi in infos {
							if fi.type == .Directory || _is_catalog_skipped_odin_file(fi.name) do continue
							h = _fnv1a_mix_str(h, fi.name)
							h = _fnv1a_mix_u64(h, u64(fi.modification_time._nsec))
							h = _fnv1a_mix_u64(h, u64(fi.size))
						}
						os.file_info_slice_delete(infos, def_alloc)
					}
					os.close(hd)
				}
				c.hashes[i] = h
			}
		}, &ctx, lane = .Background)
	}
	total: u64 = 14695981039346656037
	total = _fnv1a_mix_str(total, eng_r)
	total = _fnv1a_mix_str(total, proj_r)
	total = _fnv1a_mix_str(total, odin_root)
	total = _fnv1a_mix_u64(total, u64(len(BP_STATIC_HOT_API_CATALOG)))
	for hv in per_task {
		total = _fnv1a_mix_u64(total, hv)
	}
	return total
}

@(private = "file")
_cat_bw_param :: proc(w: ^_Bin_Writer, p: Proc_Catalog_Param) {
	_bw_str(w, p.name)
	_bw_u8(w, u8(p.pin_type))
	_bw_str(w, p.odin_type)
	_bw_str(w, p.custom_type)
	_bw_str(w, p.enum_variants)
	_bw_u8(w, u8(p.pass_mode))
	_bw_u8(w, u8(p.container))
	_bw_u8(w, p.default_bool ? 1 : 0)
	_bw_u32(w, transmute(u32)p.default_int)
	_bw_u64(w, p.default_u64)
	_bw_u32(w, transmute(u32)p.default_f32)
	for c in 0 ..< 3 do _bw_u32(w, transmute(u32)p.default_vec3[c])
	for c in 0 ..< 4 do _bw_u32(w, transmute(u32)p.default_vec4[c])
	_bw_str(w, p.default_str)
}

@(private = "file")
_cat_br_param :: proc(r: ^_Bin_Reader, a: runtime.Allocator) -> (Proc_Catalog_Param, bool) {
	p: Proc_Catalog_Param
	ok: bool
	if p.name, ok = _br_str(r, a); !ok do return {}, false
	pt_u8, ok_pt := _br_u8(r)
	if !ok_pt do return {}, false
	p.pin_type = hot.Hot_Pin_Type(pt_u8)
	if p.odin_type, ok = _br_str(r, a); !ok do return {}, false
	if p.custom_type, ok = _br_str(r, a); !ok do return {}, false
	if p.enum_variants, ok = _br_str(r, a); !ok do return {}, false
	pm_u8, ok_pm := _br_u8(r)
	ck_u8, ok_ck := _br_u8(r)
	db_u8, ok_db := _br_u8(r)
	di_u32, ok_di := _br_u32(r)
	du_u64, ok_du := _br_u64(r)
	df_u32, ok_df := _br_u32(r)
	if !ok_pm || !ok_ck || !ok_db || !ok_di || !ok_du || !ok_df do return {}, false
	p.pass_mode = hot.Hot_Pass_Mode(pm_u8)
	p.container = VG_Container_Kind(ck_u8)
	p.default_bool = db_u8 != 0
	p.default_int = transmute(i32)di_u32
	p.default_u64 = du_u64
	p.default_f32 = transmute(f32)df_u32
	for c in 0 ..< 3 {
		v, ok_v := _br_u32(r)
		if !ok_v do return {}, false
		p.default_vec3[c] = transmute(f32)v
	}
	for c in 0 ..< 4 {
		v, ok_v := _br_u32(r)
		if !ok_v do return {}, false
		p.default_vec4[c] = transmute(f32)v
	}
	if p.default_str, ok = _br_str(r, a); !ok do return {}, false
	return p, true
}

proc_catalog_save_binary_cache :: proc(
	cache_path:  string,
	fingerprint: u64,
	entries:     []Proc_Catalog_Entry,
	packages:    []Proc_Catalog_Package_Info = nil,
) -> bool {
	if cache_path == "" do return false
	if dir := filepath.dir(cache_path); dir != "" && dir != "." {
		_ = os.make_directory_all(dir)
	}
	w := _Bin_Writer{buf = make([dynamic]u8, 0, max(4096, len(entries) * 160), context.temp_allocator)}
	append(&w.buf, ..transmute([]u8)string(_PROC_CATALOG_BIN_MAGIC))
	_bw_u32(&w, _PROC_CATALOG_BIN_VER)
	_bw_u64(&w, fingerprint)
	_bw_u32(&w, u32(len(packages)))
	for pk in packages {
		_bw_str(&w, pk.import_path)
		_bw_str(&w, pk.package_name)
		_bw_str(&w, pk.alias)
		_bw_str(&w, pk.dir_path)
		_bw_str(&w, pk.concept_tags)
		_bw_u8(&w, u8(pk.source))
	}
	_bw_u32(&w, u32(len(entries)))
	for e in entries {
		_bw_str(&w, e.name)
		_bw_str(&w, e.import_alias)
		_bw_str(&w, e.import_path)
		_bw_str(&w, e.package_name)
		_bw_str(&w, e.category)
		_bw_u8(&w, u8(e.kind))
		_bw_u8(&w, u8(e.source))
		_bw_str(&w, e.rel_file)
		_bw_u32(&w, transmute(u32)i32(e.line))
		_bw_str(&w, e.doc)
		_bw_str(&w, e.sig)
		_bw_u32(&w, u32(len(e.overload_sigs)))
		for osig in e.overload_sigs do _bw_str(&w, osig)
		_bw_u8(&w, e.is_pure ? 1 : 0)
		_bw_u8(&w, u8(e.graph_compat))
		_bw_u32(&w, u32(len(e.params)))
		for p in e.params do _cat_bw_param(&w, p)
		_bw_u32(&w, u32(len(e.results)))
		for rs in e.results do _cat_bw_param(&w, rs)
	}
	return os_write_file_atomic(cache_path, w.buf[:])
}

proc_catalog_load_binary_cache :: proc(
	cache_path:           string,
	expected_fingerprint: u64,
	ba:                   runtime.Allocator,
) -> (entries: []Proc_Catalog_Entry, packages: []Proc_Catalog_Package_Info, ok: bool) {
	if cache_path == "" do return nil, nil, false
	data, rerr := os.read_entire_file(cache_path, context.temp_allocator)
	if rerr != nil || len(data) < 28 || string(data[:8]) != _PROC_CATALOG_BIN_MAGIC do return nil, nil, false

	r := _Bin_Reader{buf = data, pos = 8}
	ver, ok_v := _br_u32(&r)
	fp, ok_fp := _br_u64(&r)
	pk_cnt, ok_pk := _br_u32(&r)
	_CAT_MAX_PKGS    :: u32(100_000)
	_CAT_MAX_ENTRIES :: u32(1_000_000)
	_CAT_MAX_PARAMS  :: u32(4096)
	if !ok_v || !ok_fp || !ok_pk || ver != _PROC_CATALOG_BIN_VER || fp != expected_fingerprint ||
	   pk_cnt > _CAT_MAX_PKGS || int(pk_cnt) > (len(data) - r.pos) / 21 {
		return nil, nil, false
	}

	pkgs := make([]Proc_Catalog_Package_Info, int(pk_cnt), ba)
	for pi in 0 ..< int(pk_cnt) {
		ok_s: bool
		if pkgs[pi].import_path, ok_s = _br_str(&r, ba); !ok_s do return nil, nil, false
		if pkgs[pi].package_name, ok_s = _br_str(&r, ba); !ok_s do return nil, nil, false
		if pkgs[pi].alias, ok_s = _br_str(&r, ba); !ok_s do return nil, nil, false
		if pkgs[pi].dir_path, ok_s = _br_str(&r, ba); !ok_s do return nil, nil, false
		if pkgs[pi].concept_tags, ok_s = _br_str(&r, ba); !ok_s do return nil, nil, false
		ps_u8, ok_ps := _br_u8(&r)
		if !ok_ps do return nil, nil, false
		pkgs[pi].source = Proc_Catalog_Source(ps_u8)
	}

	cnt, ok_c := _br_u32(&r)
	if !ok_c || cnt > _CAT_MAX_ENTRIES || int(cnt) > (len(data) - r.pos) / 48 {
		return nil, nil, false
	}

	out := make([dynamic]Proc_Catalog_Entry, 0, int(cnt), ba)
	for _ in 0 ..< cnt {
		e: Proc_Catalog_Entry
		ok_s: bool
		if e.name, ok_s = _br_str(&r, ba); !ok_s do return nil, nil, false
		if e.import_alias, ok_s = _br_str(&r, ba); !ok_s do return nil, nil, false
		if e.import_path, ok_s = _br_str(&r, ba); !ok_s do return nil, nil, false
		if e.package_name, ok_s = _br_str(&r, ba); !ok_s do return nil, nil, false
		if e.category, ok_s = _br_str(&r, ba); !ok_s do return nil, nil, false
		k_u8, ok_k := _br_u8(&r)
		if !ok_k do return nil, nil, false
		e.kind = Proc_Catalog_Entry_Kind(k_u8)
		src_u8, ok_src := _br_u8(&r)
		if !ok_src do return nil, nil, false
		e.source = Proc_Catalog_Source(src_u8)
		if e.rel_file, ok_s = _br_str(&r, ba); !ok_s do return nil, nil, false
		line_u32, ok_ln := _br_u32(&r)
		if !ok_ln do return nil, nil, false
		e.line = int(transmute(i32)line_u32)
		if e.doc, ok_s = _br_str(&r, ba); !ok_s do return nil, nil, false
		if e.sig, ok_s = _br_str(&r, ba); !ok_s do return nil, nil, false
		no, ok_no := _br_u32(&r)
		if !ok_no || no > _CAT_MAX_PARAMS || int(no) > (len(data) - r.pos) / 4 do return nil, nil, false
		if no > 0 {
			e.overload_sigs = make([]string, int(no), ba)
			for oi in 0 ..< int(no) {
				if e.overload_sigs[oi], ok_s = _br_str(&r, ba); !ok_s do return nil, nil, false
			}
		}
		pure_u8, ok_p := _br_u8(&r)
		if !ok_p do return nil, nil, false
		e.is_pure = pure_u8 != 0
		gc_u8, ok_gc := _br_u8(&r)
		if !ok_gc do return nil, nil, false
		e.graph_compat = Proc_Catalog_Graph_Compat(gc_u8)

		np, ok_np := _br_u32(&r)
		if !ok_np || np > _CAT_MAX_PARAMS || int(np) > (len(data) - r.pos) / 8 do return nil, nil, false
		e.params = make([]Proc_Catalog_Param, int(np), ba)
		for pi in 0 ..< int(np) {
			pv, ok_pv := _cat_br_param(&r, ba)
			if !ok_pv do return nil, nil, false
			e.params[pi] = pv
		}

		nr, ok_nr := _br_u32(&r)
		if !ok_nr || nr > _CAT_MAX_PARAMS || int(nr) > (len(data) - r.pos) / 8 do return nil, nil, false
		e.results = make([]Proc_Catalog_Param, int(nr), ba)
		for ri in 0 ..< int(nr) {
			rv, ok_rv := _cat_br_param(&r, ba)
			if !ok_rv do return nil, nil, false
			e.results[ri] = rv
		}
		append(&out, e)
	}
	return out[:], pkgs, true
}
@(private = "file")
_scan_or_load_task_group :: proc(
	tasks:              []_Scan_Package_Task,
	include_static_hot: bool,
	cache_path:         string,
	fp:                 u64,
	ba:                 runtime.Allocator,
) -> (entries: []Proc_Catalog_Entry, packages: []Proc_Catalog_Package_Info, ok: bool) {
	if cache_path != "" {
		if cached_entries, cached_pkgs, hit := proc_catalog_load_binary_cache(cache_path, fp, ba); hit {
			return cached_entries, cached_pkgs, true
		}
	}

	def_alloc := runtime.default_allocator()
	arenas    := make([]mem.Dynamic_Arena, len(tasks), def_alloc)
	buckets   := make([][dynamic]Proc_Catalog_Entry, len(tasks), def_alloc)
	pkg_names := make([]string, len(tasks), def_alloc)
	for i in 0 ..< len(tasks) {
		mem.dynamic_arena_init(&arenas[i], def_alloc, def_alloc)
		buckets[i] = make([dynamic]Proc_Catalog_Entry, 0, 16, mem.dynamic_arena_allocator(&arenas[i]))
	}
	defer {
		for i in 0 ..< len(tasks) {
			mem.dynamic_arena_destroy(&arenas[i])
		}
		delete(arenas, def_alloc)
		delete(buckets, def_alloc)
		delete(pkg_names, def_alloc)
	}

	if len(tasks) > 0 && !intrinsics.atomic_load_explicit(&_cat.shutting_down, .Acquire) {
		ctx := _Index_Chunk_Ctx{
			tasks     = tasks,
			buckets   = buckets,
			pkg_names = pkg_names,
			arenas    = arenas,
		}
		core.job_parallel_for(len(tasks), 1, _index_worker_range, &ctx, lane = .Background)
	}
	if intrinsics.atomic_load_explicit(&_cat.shutting_down, .Acquire) {
		return nil, nil, false
	}

	total_cap := include_static_hot ? len(BP_STATIC_HOT_API_CATALOG) : 0
	for b in buckets do total_cap += len(b)

	merged := make([dynamic]Proc_Catalog_Entry, 0, total_cap, ba)
	seen_idx := make(map[string]int, max(total_cap, 16), context.temp_allocator)

	if include_static_hot {
		// Static `hot_api` first (authoritative Blueprint pin metadata + enum defaults),
		// enriched below with full AST-scanned overloads, defaults, and variadics!
		static_tmp := _make_bank_from_static(0)
		defer _destroy_bank(static_tmp)
		for st_e in static_tmp.entries {
			if st_e.source != .Hot_API do continue // core:fmt seeds are superseded by full stdlib AST scan below
			key := fmt.tprintf("%s.%s", st_e.import_path, st_e.name)
			seen_idx[key] = len(merged)
			append(&merged, _clone_cat_entry(st_e, ba))
		}
	}

	for b in buckets {
		for e in b {
			key := fmt.tprintf("%s.%s", e.import_path, e.name)
			if existing_i, has_ex := seen_idx[key]; has_ex {
				// Enrich static `hot_api` entry with AST-parsed multi-overloads, defaults, and `..any`!
				if include_static_hot && e.source == .Hot_API && (e.kind == .Procedure || e.kind == .Proc_Group) {
					dst := &merged[existing_i]
					if e.kind == .Proc_Group do dst.kind = .Proc_Group
					if len(e.overload_sigs) > len(dst.overload_sigs) {
						ovs := make([]string, len(e.overload_sigs), ba)
						for osig, oi in e.overload_sigs do ovs[oi] = _clone_cat_str(osig, ba)
						dst.overload_sigs = ovs
					}
					if e.sig != "" && (strings.contains(e.sig, "..") || strings.contains(e.sig, " = ")) &&
					   (!strings.contains(dst.sig, "..") && !strings.contains(dst.sig, " = ")) {
						dst.sig = _clone_cat_str(e.sig, ba)
					}
					if dst.doc == "" && e.doc != "" {
						dst.doc = _clone_cat_str(e.doc, ba)
					}
				}
				continue
			}
			// Never leak ungrouped internal `hot_api` proc_group overload implementations (`bind_input_u32`, `delay_self`, etc.)
			// when the curated static `hot_api` catalog is active; struct/enum/const type entries still merge cleanly.
			if include_static_hot && e.source == .Hot_API && (e.kind == .Procedure || e.kind == .Proc_Group) {
				continue
			}
			seen_idx[key] = len(merged)
			append(&merged, _clone_cat_entry(e, ba))
		}
	}

	// Build deduplicated package registry using true AST-parsed `package_name`
	pkgs := make([dynamic]Proc_Catalog_Package_Info, 0, len(tasks) + 2, ba)
	seen_pkgs := make(map[string]bool, max(len(tasks) + 2, 16), context.temp_allocator)
	if include_static_hot {
		_Static_Pkg_Row :: struct { imp, pkg, alias: string }
		s_pkgs := [?]_Static_Pkg_Row{
			{"haati:engine/hot_api", "hot_api", "hot"},
			{"haati:engine/move",    "move",    "move"},
			{"haati:engine/phys",    "phys",    "phys"},
			{"haati:engine/csg",     "csg",     "csg"},
			{"haati:engine/vfx",     "vfx",     "vfx"},
			{"haati:engine/audio",   "audio",   "audio"},
			{"haati:engine/scene",   "scene",   "scene"},
			{"haati:engine/save",    "save",    "save"},
			{"haati:engine/cam",     "cam",     "cam"},
			{"haati:engine/ui",      "ui",      "ui"},
			{"haati:engine/anim",    "anim",    "anim"},
			{"haati:engine/ai",      "ai",      "ai"},
			{"haati:engine/dbg",     "dbg",     "dbg"},
		}
		for sp in s_pkgs {
			append(&pkgs, Proc_Catalog_Package_Info{
				import_path  = _clone_cat_str(sp.imp, ba),
				package_name = _clone_cat_str(sp.pkg, ba),
				alias        = _clone_cat_str(sp.alias, ba),
				concept_tags = _clone_cat_str(proc_catalog_package_concept_tags(sp.imp), ba),
				source       = .Hot_API,
			})
			seen_pkgs[sp.imp] = true
		}
	}
	for t, ti in tasks {
		if t.import_path == "" || seen_pkgs[t.import_path] do continue
		seen_pkgs[t.import_path] = true
		real_pkg := pkg_names[ti]
		eff_alias := t.import_alias
		if t.source != .Hot_API && real_pkg != "" && real_pkg != "main" {
			eff_alias = real_pkg
		}
		if eff_alias == "" {
			eff_alias = real_pkg
		}
		eff_pkg := real_pkg != "" ? real_pkg : eff_alias
		concepts := proc_catalog_package_concept_tags(t.import_path)
		append(&pkgs, Proc_Catalog_Package_Info{
			import_path  = _clone_cat_str(t.import_path, ba),
			package_name = _clone_cat_str(eff_pkg, ba),
			alias        = _clone_cat_str(eff_alias, ba),
			dir_path     = _clone_cat_str(t.dir_path, ba),
			concept_tags = _clone_cat_str(concepts, ba),
			source       = t.source,
		})
	}
	slice.sort_by(pkgs[:], proc(a, b: Proc_Catalog_Package_Info) -> bool {
		return a.import_path < b.import_path
	})
	slice.sort_by(merged[:], proc(a, b: Proc_Catalog_Entry) -> bool {
		if a.source != b.source do return u8(a.source) < u8(b.source)
		if a.import_alias != b.import_alias do return a.import_alias < b.import_alias
		return a.name < b.name
	})

	if cache_path != "" {
		_ = proc_catalog_save_binary_cache(cache_path, fp, merged[:], pkgs[:])
	}
	return merged[:], pkgs[:], true
}

@(private = "package")
_run_refresh_job :: proc(user_data: rawptr) {
	args := (^_Refresh_Job_Args)(user_data)
	def_alloc := runtime.default_allocator()
	defer {
		if args != nil {
			if args.project_root != "" do delete(args.project_root, def_alloc)
			free(args, def_alloc)
		}
		if intrinsics.atomic_add_explicit(&_cat.active_refreshes, -1, .Acq_Rel) <= 1 {
			sync.rw_mutex_lock(&_cat.mu)
			if intrinsics.atomic_load_explicit(&_cat.active_refreshes, .Acquire) <= 0 {
				_cat.indexing = false
			}
			sync.rw_mutex_unlock(&_cat.mu)
		}
	}
	if args == nil || intrinsics.atomic_load_explicit(&_cat.shutting_down, .Acquire) do return
	if intrinsics.atomic_load_explicit(&_cat.refresh_seq, .Acquire) != args.seq do return

	start_mrev := intrinsics.atomic_load_explicit(&_cat.manifest_rev, .Acquire)
	eng_r := engine_root(context.temp_allocator)
	proj_r := args.project_root != "" ? args.project_root : active_project_root()
	odin_r, has_odin_r := resolve_odin_root(context.temp_allocator)

	// Lazy-load persisted Blueprint MRU history off the main thread
	_mru_ensure_loaded_bg()

	// === GROUP A: Engine + Plugins + Odin Stdlib (cached once in `builds/proc_catalog_engine.bin`) ===
	eng_tasks := make([dynamic]_Scan_Package_Task, 0, 256, context.temp_allocator)
	eng_seen  := make(map[string]bool, 256, context.temp_allocator)

	// 1. Dynamic Full Odin Stdlib & Vendor scan ({odin_root}/{base,core,vendor}) — ZERO hardcoded whitelist!
	if has_odin_r && odin_r != "" {
		base_dir, _ := filepath.join({odin_r, "base"}, context.temp_allocator)
		_collect_odin_packages_recursive(base_dir, "base:", "Base Runtime", "base", .Stdlib, 4, &eng_tasks, &eng_seen, context.temp_allocator)

		core_dir, _ := filepath.join({odin_r, "core"}, context.temp_allocator)
		_collect_odin_packages_recursive(core_dir, "core:", "Core Stdlib", "core", .Stdlib, 5, &eng_tasks, &eng_seen, context.temp_allocator)

		vendor_dir, _ := filepath.join({odin_r, "vendor"}, context.temp_allocator)
		_collect_odin_packages_recursive(vendor_dir, "vendor:", "Vendor", "vendor", .Stdlib, 4, &eng_tasks, &eng_seen, context.temp_allocator)
	}

	// 2. Engine (`haati/engine/*`, plus the 6 L0 Gameplay API packages for Struct/Enum/Overload AST enrichment)
	eng_dir, _ := filepath.join({eng_r, "haati", "engine"}, context.temp_allocator)
	_collect_odin_packages_recursive(eng_dir, "haati:engine", "Engine", "haati/engine", .Engine, 3, &eng_tasks, &eng_seen, context.temp_allocator)
	_Domain_Scan_Spec :: struct { sub, alias, imp, cat: string }
	domain_scans := [?]_Domain_Scan_Spec{
		{"hot_api", "hot",   "haati:engine/hot_api", "Hot API"},
		{"move",    "move",  "haati:engine/move",    "Movement"},
		{"phys",    "phys",  "haati:engine/phys",    "Physics"},
		{"csg",     "csg",   "haati:engine/csg",     "CSG & Destruction"},
		{"vfx",     "vfx",   "haati:engine/vfx",     "GPU VFX"},
		{"audio",   "audio", "haati:engine/audio",   "Audio"},
		{"scene",   "scene", "haati:engine/scene",   "Scene & App"},
		{"save",    "save",  "haati:engine/save",    "Save Game"},
		{"cam",     "cam",   "haati:engine/cam",     "Camera"},
		{"ui",      "ui",    "haati:engine/ui",      "UI & HUD"},
		{"anim",    "anim",  "haati:engine/anim",    "Animation"},
		{"ai",      "ai",    "haati:engine/ai",      "AI & Navigation"},
		{"dbg",     "dbg",   "haati:engine/dbg",     "Debug Draw"},
	}
	for ds in domain_scans {
		d_dir, _ := filepath.join({eng_r, "haati", "engine", ds.sub}, context.temp_allocator)
		if os.exists(d_dir) {
			append(&eng_tasks, _Scan_Package_Task{
				dir_path      = d_dir,
				import_alias  = ds.alias,
				import_path   = ds.imp,
				category      = ds.cat,
				source        = .Hot_API,
				file_rel_base = fmt.tprintf("haati/engine/%s", ds.sub),
			})
		}
	}

	// 3. Canonical Plugins (`haati/packages/*` only — skip active project junction to avoid double-indexing!)
	pkgs_dir, _ := filepath.join({eng_r, "haati", "packages"}, context.temp_allocator)
	skip_proj_slug := has_active_project() ? active_project_slug(context.temp_allocator) : ""
	_collect_odin_packages_recursive(pkgs_dir, "haati:packages", "Plugins", "haati/packages", .Plugin, 3, &eng_tasks, &eng_seen, context.temp_allocator, skip_proj_slug)

	eng_fp := proc_catalog_compute_tasks_fingerprint(eng_tasks[:], eng_r, "", odin_r)
	eng_cache_path, _ := filepath.join({eng_r, "builds", "proc_catalog_engine.bin"}, context.temp_allocator)

	// === GROUP B: Active User Project (cached per-project in `<Project>/library/proc_catalog_project.bin`) ===
	proj_tasks := make([dynamic]_Scan_Package_Task, 0, 64, context.temp_allocator)
	proj_seen  := make(map[string]bool, 64, context.temp_allocator)
	if proj_r != "" && os.exists(proj_r) {
		_collect_odin_packages_recursive(proj_r, "project:", "Project", "", .Project, 5, &proj_tasks, &proj_seen, context.temp_allocator)
	}

	new_bank := new(_Catalog_Bank, def_alloc)
	mem.dynamic_arena_init(&new_bank.arena, def_alloc, def_alloc)
	ba := mem.dynamic_arena_allocator(&new_bank.arena)
	new_bank.odin_root_used = _clone_cat_str(odin_r, ba)
	new_bank.project_root   = _clone_cat_str(proj_r, ba)

	eng_entries, eng_pkgs, ok_eng := _scan_or_load_task_group(eng_tasks[:], true, eng_cache_path, eng_fp, ba)
	if !ok_eng {
		_destroy_bank(new_bank)
		return
	}

	proj_entries: []Proc_Catalog_Entry
	proj_pkgs:    []Proc_Catalog_Package_Info
	if proj_r != "" && len(proj_tasks) > 0 {
		proj_fp := proc_catalog_compute_tasks_fingerprint(proj_tasks[:], "", proj_r, "")
		proj_cache_path, _ := filepath.join({proj_r, "library", "proc_catalog_project.bin"}, context.temp_allocator)
		pe, pp, ok_proj := _scan_or_load_task_group(proj_tasks[:], false, proj_cache_path, proj_fp, ba)
		if !ok_proj {
			_destroy_bank(new_bank)
			return
		}
		proj_entries = pe
		proj_pkgs    = pp
	}

	new_bank.eng_entry_count = len(eng_entries)
	if len(proj_entries) == 0 {
		new_bank.entries = eng_entries
	} else {
		all_entries := make([]Proc_Catalog_Entry, len(eng_entries) + len(proj_entries), ba)
		copy(all_entries[:len(eng_entries)], eng_entries)
		copy(all_entries[len(eng_entries):], proj_entries)
		new_bank.entries = all_entries
	}

	if len(proj_pkgs) == 0 {
		new_bank.packages = eng_pkgs
	} else {
		all_pkgs := make([]Proc_Catalog_Package_Info, len(eng_pkgs) + len(proj_pkgs), ba)
		copy(all_pkgs[:len(eng_pkgs)], eng_pkgs)
		copy(all_pkgs[len(eng_pkgs):], proj_pkgs)
		slice.sort_by(all_pkgs, proc(a, b: Proc_Catalog_Package_Info) -> bool {
			return a.import_path < b.import_path
		})
		new_bank.packages = all_pkgs
	}

	// Ensure any queued async manifest writes for this project reached disk before reading on background worker.
	async_io_flush()
	manifest := proc_catalog_load_project_manifest(proj_r, def_alloc)
	_apply_manifest_to_packages(new_bank.packages, &manifest)
	_build_bank_bucket_indices(new_bank)

	if intrinsics.atomic_load_explicit(&_cat.shutting_down, .Acquire) ||
	   intrinsics.atomic_load_explicit(&_cat.refresh_seq, .Acquire) != args.seq {
		proc_catalog_destroy_manifest(&manifest, def_alloc)
		_destroy_bank(new_bank)
		return
	}

	sync.rw_mutex_lock(&_cat.mu)
	if intrinsics.atomic_load_explicit(&_cat.refresh_seq, .Acquire) != args.seq {
		sync.rw_mutex_unlock(&_cat.mu)
		proc_catalog_destroy_manifest(&manifest, def_alloc)
		_destroy_bank(new_bank)
		return
	}
	old_bank := _cat.bank
	_cat.gen_counter += 1
	new_bank.gen = _cat.gen_counter
	// If a live pin/manifest save occurred while this background refresh was in flight,
	// keep the newer in-memory manifest instead of clobbering it with the older disk read!
	live_manifest_won := _cat.manifest_loaded &&
		paths_equal(_cat.manifest_proj, proj_r) &&
		intrinsics.atomic_load_explicit(&_cat.manifest_rev, .Acquire) != start_mrev
	if live_manifest_won {
		_apply_manifest_to_packages(new_bank.packages, &_cat.manifest)
		proc_catalog_destroy_manifest(&manifest, def_alloc)
	} else {
		proc_catalog_destroy_manifest(&_cat.manifest, def_alloc)
		if _cat.manifest_proj != "" do delete(_cat.manifest_proj, def_alloc)
		_cat.manifest        = manifest
		_cat.manifest_proj   = _clone_cat_str(proj_r, def_alloc)
		_cat.manifest_loaded = true
	}
	_cat.bank = new_bank
	sync.rw_mutex_unlock(&_cat.mu)

	if old_bank != nil do _destroy_bank(old_bank)

	// Re-evaluate open flat search if one was published
	sync.mutex_lock(&_cat.search_mu)
	last_q := strings.clone(_cat.published.query, context.temp_allocator)
	last_f := _cat.published.filter
	last_f.custom_type = strings.clone(_cat.published.filter_ct, context.temp_allocator)
	last_max := _cat.published.max_results
	sync.mutex_unlock(&_cat.search_mu)
	if last_q != "" || last_f.has_pin_filter || last_f.source_mask != {} {
		_ = proc_catalog_search_request(last_q, last_f, last_max > 0 ? last_max : 64)
	}

	// Re-evaluate open async grouped package-tree view if one was published
	// (Per-widget grouped channels detect catalog_gen changes via proc_catalog_grouped_channel_revision.)
}

proc_catalog_refresh_async :: proc(project_root_override: string = "") {
	if intrinsics.atomic_load_explicit(&_cat.shutting_down, .Acquire) do return
	sync.rw_mutex_lock(&_cat.mu)
	if !_cat.initialized {
		_cat.initialized = true
		_cat.gen_counter += 1
		_cat.bank = _make_bank_from_static(_cat.gen_counter)
	}
	if project_root_override != "" {
		if _cat.project_override != "" do delete(_cat.project_override, runtime.default_allocator())
		_cat.project_override = strings.clone(project_root_override, runtime.default_allocator())
	}
	// Clone while holding `_cat.mu` so concurrent refresh/shutdown cannot free `_cat.project_override` mid-clone.
	eff_proj_clone := _cat.project_override != "" ? strings.clone(_cat.project_override, runtime.default_allocator()) : ""
	_cat.indexing = true
	sync.rw_mutex_unlock(&_cat.mu)

	seq := intrinsics.atomic_add_explicit(&_cat.refresh_seq, 1, .Acq_Rel) + 1
	intrinsics.atomic_add_explicit(&_cat.active_refreshes, 1, .Acq_Rel)
	args := new(_Refresh_Job_Args, runtime.default_allocator())
	args.seq          = seq
	args.project_root = eff_proj_clone
	core.job_dispatch(_run_refresh_job, args, &_cat.index_fence, lane = .Background)
}
