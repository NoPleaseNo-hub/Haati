package material_studio

// =============================================================================
// PURE-ODIN GLSL MATERIAL FUNCTION CATALOG SCANNER (`glsl_catalog.odin`)
// =============================================================================
// Auto-discovers typed Shader Studio V2 nodes directly from real GLSL libraries:
//   1. Built-in `haati/engine/gfx/shaders/mat_lib/*.glsl`
//   2. Project user functions `<Project>/assets/shaders/lib/*.glsl`
// Zero hardcoded node enums! Every GLSL function annotated with `/// @mat_node`
// (or any top-level non-entry function in a library header) becomes a typed,
// searchable visual graph node with colored pins, default values, and ranges.

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:slice"
import "core:strconv"
import "core:strings"
import thm "haati:editor/theme"
import engine "haati:engine"
import im "haati:external/odin-imgui"

GLSL_Type :: enum u8 {
	Unknown        = 0,
	Float          = 1,
	Vec2           = 2,
	Vec3           = 3,
	Vec4           = 4,
	Int            = 5,
	UInt           = 6,
	Bool           = 7,
	Sampler2D      = 8,
	Surface_Input  = 9,
	Surface_Output = 10,
}

GLSL_Pin_Dir :: enum u8 {
	In    = 0,
	Out   = 1,
	InOut = 2,
}

GLSL_Pin_Desc :: struct {
	name:        string,
	type:        GLSL_Type,
	dir:         GLSL_Pin_Dir,
	default_val: [4]f32,
	has_default: bool,
	range_min:   f32,
	range_max:   f32,
	has_range:   bool,
}

GLSL_Func_Template :: struct {
	name:         string,
	display_name: string,
	category:     string,
	desc:         string,
	include_file: string, // relative include path (e.g. "mat_lib/math_ops.glsl" or "my_fx.glsl")
	source_path:  string, // disk path for "View / Edit GLSL Source"
	line:         int,    // 1-based declaration line
	ret_type:     GLSL_Type,
	params:       []GLSL_Pin_Desc,
	is_user_lib:  bool,
}

GLSL_Node_Catalog :: struct {
	allocator: runtime.Allocator,
	funcs:     [dynamic]GLSL_Func_Template,
	by_name:   map[string]int,
}

glsl_type_from_name :: proc(s: string) -> GLSL_Type {
	switch s {
	case "float":          return .Float
	case "vec2":           return .Vec2
	case "vec3":           return .Vec3
	case "vec4":           return .Vec4
	case "int":            return .Int
	case "uint":           return .UInt
	case "bool":           return .Bool
	case "sampler2D":      return .Sampler2D
	case "Surface_Input":  return .Surface_Input
	case "Surface_Output": return .Surface_Output
	}
	return .Unknown
}

glsl_type_name :: proc(t: GLSL_Type) -> string {
	switch t {
	case .Float:          return "float"
	case .Vec2:           return "vec2"
	case .Vec3:           return "vec3"
	case .Vec4:           return "vec4"
	case .Int:            return "int"
	case .UInt:           return "uint"
	case .Bool:           return "bool"
	case .Sampler2D:      return "sampler2D"
	case .Surface_Input:  return "Surface_Input"
	case .Surface_Output: return "Surface_Output"
	case .Unknown:        return "float"
	}
	return "float"
}

glsl_type_component_count :: proc(t: GLSL_Type) -> int {
	switch t {
	case .Float, .Int, .UInt, .Bool: return 1
	case .Vec2:                      return 2
	case .Vec3:                      return 3
	case .Vec4:                      return 4
	case .Unknown, .Sampler2D, .Surface_Input, .Surface_Output:
		return 0
	}
	return 0
}

glsl_type_pin_color :: proc(t: GLSL_Type) -> im.Vec4 {
	switch t {
	case .Float:          return {0.42, 0.85, 0.52, 1.0} // Green scalar
	case .Vec2:           return {0.38, 0.82, 0.90, 1.0} // Cyan UV/vec2
	case .Vec3:           return {0.96, 0.78, 0.28, 1.0} // Gold RGB/normal
	case .Vec4:           return {0.95, 0.48, 0.72, 1.0} // Rose RGBA
	case .Int, .UInt:     return {0.36, 0.68, 0.96, 1.0} // Blue integer
	case .Bool:           return {0.92, 0.36, 0.36, 1.0} // Red boolean
	case .Sampler2D:      return {0.72, 0.48, 0.96, 1.0} // Purple sampler2D
	case .Surface_Input:  return thm.palette().status_info
	case .Surface_Output: return thm.palette().status_success
	case .Unknown:        return thm.palette().text_secondary
	}
	return thm.palette().text_secondary
}

glsl_types_compatible :: proc(src, dst: GLSL_Type) -> bool {
	if src == dst do return src != .Unknown
	if src == .Sampler2D || dst == .Sampler2D do return false
	if src == .Surface_Input || dst == .Surface_Input do return false
	if src == .Surface_Output || dst == .Surface_Output do return false
	return src != .Unknown && dst != .Unknown
}

glsl_catalog_destroy :: proc(cat: ^GLSL_Node_Catalog) {
	if cat == nil do return
	alloc := cat.allocator if cat.allocator.procedure != nil else runtime.default_allocator()
	for &f in cat.funcs {
		delete(f.name, alloc)
		delete(f.display_name, alloc)
		delete(f.category, alloc)
		delete(f.desc, alloc)
		delete(f.include_file, alloc)
		delete(f.source_path, alloc)
		for p in f.params {
			delete(p.name, alloc)
		}
		delete(f.params, alloc)
	}
	delete(cat.funcs)
	delete(cat.by_name)
	cat^ = {}
}

glsl_catalog_find :: proc(cat: ^GLSL_Node_Catalog, name: string) -> (^GLSL_Func_Template, bool) {
	if cat == nil || name == "" do return nil, false
	idx, ok := cat.by_name[name]
	if !ok || idx < 0 || idx >= len(cat.funcs) do return nil, false
	return &cat.funcs[idx], true
}

@(private = "file")
_glsl_is_ident_char :: #force_inline proc(c: byte) -> bool {
	return (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '_'
}

@(private = "file")
_glsl_make_display_name :: proc(fn_name: string, alloc: runtime.Allocator) -> string {
	s := strings.trim_prefix(fn_name, "mat_")
	if s == "" do s = fn_name
	sb := strings.builder_make(0, len(s) + 4, alloc)
	cap_next := true
	for i in 0 ..< len(s) {
		ch := s[i]
		if ch == '_' {
			strings.write_byte(&sb, ' ')
			cap_next = true
		} else {
			if cap_next && ch >= 'a' && ch <= 'z' {
				strings.write_byte(&sb, ch - 'a' + 'A')
			} else {
				strings.write_byte(&sb, ch)
			}
			cap_next = false
		}
	}
	return strings.to_string(sb)
}

@(private = "file")
_Parsed_Node_Meta :: struct {
	has_tag:  bool,
	category: string,
	desc:     string,
	defaults: map[string][4]f32,
	ranges:   map[string][2]f32,
}

@(private = "file")
_parse_quoted_attr :: proc(s: string, key: string) -> string {
	pat := fmt.tprintf("%s=\"", key)
	idx := strings.index(s, pat)
	if idx < 0 do return ""
	rest := s[idx + len(pat):]
	end_q := strings.index_byte(rest, '"')
	if end_q < 0 do return ""
	return rest[:end_q]
}

@(private = "file")
_parse_mat_node_doc :: proc(doc_line: string, meta: ^_Parsed_Node_Meta, temp_alloc: runtime.Allocator) {
	trimmed := strings.trim_space(doc_line)
	if !strings.has_prefix(trimmed, "///") do return
	body := strings.trim_space(trimmed[3:])
	if !strings.has_prefix(body, "@mat_node") do return
	meta.has_tag = true

	if cat := _parse_quoted_attr(body, "category"); cat != "" {
		meta.category = cat
	}
	if desc := _parse_quoted_attr(body, "desc"); desc != "" {
		meta.desc = desc
	}

	// Strip quoted `"..."` spans before scanning `default(...)` and `range(...)` so
	// descriptions containing `default(...)` or `range(...)` are never misparsed!
	unquoted_sb := strings.builder_make(0, len(body), temp_alloc)
	in_q := false
	for bi in 0 ..< len(body) {
		ch := body[bi]
		if ch == '"' {
			in_q = !in_q
			strings.write_byte(&unquoted_sb, ' ')
		} else if !in_q {
			strings.write_byte(&unquoted_sb, ch)
		} else {
			strings.write_byte(&unquoted_sb, ' ')
		}
	}
	clean_body := strings.to_string(unquoted_sb)

	// Parse repeated `default(param=x[,y[,z[,w]]])`
	scan := clean_body
	for {
		di := strings.index(scan, "default(")
		if di < 0 do break
		after := scan[di + len("default("):]
		close_p := strings.index_byte(after, ')')
		if close_p < 0 do break
		inner := strings.trim_space(after[:close_p])
		if eq := strings.index_byte(inner, '='); eq > 0 {
			pname := strings.trim_space(inner[:eq])
			vstr  := strings.trim_space(inner[eq + 1:])
			parts := strings.split(vstr, ",", temp_alloc)
			val: [4]f32
			parsed_any := false
			for p, pi in parts {
				if pi >= 4 do break
				if fv, fok := strconv.parse_f32(strings.trim_space(p)); fok {
					val[pi] = fv
					parsed_any = true
				}
			}
			if parsed_any && pname != "" {
				meta.defaults[pname] = val
			}
		}
		scan = after[close_p + 1:]
	}

	// Parse repeated `range(param=lo..hi)`
	scan = clean_body
	for {
		ri := strings.index(scan, "range(")
		if ri < 0 do break
		after := scan[ri + len("range("):]
		close_p := strings.index_byte(after, ')')
		if close_p < 0 do break
		inner := strings.trim_space(after[:close_p])
		if eq := strings.index_byte(inner, '='); eq > 0 {
			pname := strings.trim_space(inner[:eq])
			rstr  := strings.trim_space(inner[eq + 1:])
			if dots := strings.index(rstr, ".."); dots > 0 {
				lo, lo_ok := strconv.parse_f32(strings.trim_space(rstr[:dots]))
				hi, hi_ok := strconv.parse_f32(strings.trim_space(rstr[dots + 2:]))
				if lo_ok && hi_ok && pname != "" {
					meta.ranges[pname] = {lo, hi}
				}
			}
		}
		scan = after[close_p + 1:]
	}
}

@(private = "file")
_is_skipped_catalog_fn :: proc(name: string) -> bool {
	switch name {
	case "main", "surface_eval", "surface_output_default", "surface_input_from_frag", "haati_shade_surface",
	     "eval_pbr_surface", "apply_world_micro_detail":
		return true
	}
	return false
}

// Scans a GLSL source buffer and registers all valid material function signatures into `cat`.
glsl_catalog_scan_source :: proc(
	cat:          ^GLSL_Node_Catalog,
	src:          string,
	include_file: string,
	source_path:  string,
	is_user_lib:  bool = false,
	require_tag:  bool = false,
) -> int {
	if cat == nil || len(src) == 0 do return 0
	alloc := cat.allocator if cat.allocator.procedure != nil else runtime.default_allocator()
	cat.allocator = alloc
	if cat.by_name == nil {
		cat.by_name = make(map[string]int, 32, alloc)
	}
	if cat.funcs == nil {
		cat.funcs = make([dynamic]GLSL_Func_Template, 0, 32, alloc)
	}

	lines := strings.split_lines(src, context.temp_allocator)
	brace_depth := 0
	in_block_comment := false
	added := 0

	meta := _Parsed_Node_Meta{
		defaults = make(map[string][4]f32, 8, context.temp_allocator),
		ranges   = make(map[string][2]f32, 8, context.temp_allocator),
	}

	reset_meta :: proc(m: ^_Parsed_Node_Meta) {
		m.has_tag  = false
		m.category = ""
		m.desc     = ""
		clear(&m.defaults)
		clear(&m.ranges)
	}

	sig_buf := strings.builder_make(0, 256, context.temp_allocator)
	sig_start_line := 0

	for raw_ln, li in lines {
		ln := strings.trim_space(raw_ln)

		// Collect `/// @mat_node ...` annotations immediately preceding a top-level function.
		if !in_block_comment && brace_depth == 0 && strings.builder_len(sig_buf) == 0 && strings.has_prefix(ln, "///") {
			_parse_mat_node_doc(ln, &meta, context.temp_allocator)
			continue
		}

		// Strip `/* ... */` block comments and `//` line comments cleanly before brace counting / signature assembly.
		code_sb := strings.builder_make(0, len(ln), context.temp_allocator)
		ci := 0
		for ci < len(ln) {
			if in_block_comment {
				if ln[ci] == '*' && ci + 1 < len(ln) && ln[ci + 1] == '/' {
					in_block_comment = false
					ci += 2
				} else {
					ci += 1
				}
				continue
			}
			if ln[ci] == '/' && ci + 1 < len(ln) && ln[ci + 1] == '/' {
				break
			}
			if ln[ci] == '/' && ci + 1 < len(ln) && ln[ci + 1] == '*' {
				in_block_comment = true
				ci += 2
				continue
			}
			strings.write_byte(&code_sb, ln[ci])
			ci += 1
		}
		code := strings.trim_space(strings.to_string(code_sb))

		if brace_depth == 0 {
			if len(code) == 0 {
				// Preserve `meta` across plain `//` or `/* */` comment lines; only reset on real blank lines when not mid-signature.
				if ln == "" && strings.builder_len(sig_buf) == 0 {
					reset_meta(&meta)
				}
			} else if strings.has_prefix(code, "#") {
				if strings.builder_len(sig_buf) == 0 do reset_meta(&meta)
			} else if strings.has_prefix(code, "struct ") || strings.has_prefix(code, "layout") || strings.has_prefix(code, "uniform ") || strings.has_prefix(code, "const ") {
				strings.builder_reset(&sig_buf)
				reset_meta(&meta)
			} else {
				if strings.builder_len(sig_buf) == 0 {
					sig_start_line = li + 1
				} else {
					strings.write_byte(&sig_buf, ' ')
				}
				strings.write_string(&sig_buf, code)

				has_open_brace := strings.index_byte(code, '{') >= 0
				has_semi       := strings.index_byte(code, ';') >= 0
				if has_open_brace || has_semi {
					full_sig := strings.trim_space(strings.to_string(sig_buf))
					strings.builder_reset(&sig_buf)
					open_b     := strings.index_byte(full_sig, '{')
					first_semi := strings.index_byte(full_sig, ';')
					is_fn_def  := open_b >= 0 && (first_semi < 0 || open_b < first_semi)
					if is_fn_def && (!require_tag || meta.has_tag) {
						sig_head := strings.trim_space(full_sig[:open_b])
						open_p  := strings.index_byte(sig_head, '(')
						close_p := strings.last_index_byte(sig_head, ')')
						if open_p > 0 && close_p > open_p {
							head := strings.trim_space(sig_head[:open_p])
							sp := strings.last_index_any(head, " \t")
							if sp > 0 {
								ret_str := strings.trim_space(head[:sp])
								fn_name := strings.trim_space(head[sp + 1:])
								ret_t := glsl_type_from_name(ret_str)
								valid_name := len(fn_name) > 0 && !_is_skipped_catalog_fn(fn_name)
								for bi in 0 ..< len(fn_name) {
									if !_glsl_is_ident_char(fn_name[bi]) {
										valid_name = false
										break
									}
								}
								if valid_name && ret_t != .Unknown && !(fn_name in cat.by_name) {
									param_str := strings.trim_space(sig_head[open_p + 1 : close_p])
									p_tmp := make([dynamic]GLSL_Pin_Desc, 0, 6, context.temp_allocator)
									params_ok := true
									if len(param_str) > 0 && param_str != "void" {
										raw_params := strings.split(param_str, ",", context.temp_allocator)
										for rp in raw_params {
											toks := strings.fields(strings.trim_space(rp), context.temp_allocator)
											if len(toks) < 2 {
												params_ok = false
												break
											}
											dir := GLSL_Pin_Dir.In
											ti := 0
											if toks[0] == "in" {
												dir = .In; ti = 1
											} else if toks[0] == "out" || toks[0] == "inout" {
												// Skip functions with `out`/`inout` parameters: graph calls pass rvalues!
												params_ok = false
												break
											} else if toks[0] == "const" {
												ti = 1
											}
											if ti + 1 >= len(toks) {
												params_ok = false
												break
											}
											pt := glsl_type_from_name(toks[ti])
											pname := toks[ti + 1]
											if pt == .Unknown || pname == "" {
												params_ok = false
												break
											}
											pd := GLSL_Pin_Desc{
												name = pname,
												type = pt,
												dir  = dir,
											}
											if dv, has_d := meta.defaults[pname]; has_d {
												pd.default_val = dv
												pd.has_default = true
											}
											if rv, has_r := meta.ranges[pname]; has_r {
												pd.range_min = rv[0]
												pd.range_max = rv[1]
												pd.has_range = true
											}
											append(&p_tmp, pd)
										}
									}
									if params_ok {
										exact_params: []GLSL_Pin_Desc
										if len(p_tmp) > 0 {
											exact_params = make([]GLSL_Pin_Desc, len(p_tmp), alloc)
											for pt_item, pi in p_tmp {
												exact_params[pi] = pt_item
												exact_params[pi].name = strings.clone(pt_item.name, alloc)
											}
										}
										cat_name := meta.category != "" ? meta.category : (is_user_lib ? "User Library" : "Material")
										tmpl := GLSL_Func_Template{
											name         = strings.clone(fn_name, alloc),
											display_name = _glsl_make_display_name(fn_name, alloc),
											category     = strings.clone(cat_name, alloc),
											desc         = meta.desc != "" ? strings.clone(meta.desc, alloc) : "",
											include_file = include_file != "" ? strings.clone(include_file, alloc) : "",
											source_path  = source_path != "" ? strings.clone(source_path, alloc) : "",
											line         = sig_start_line > 0 ? sig_start_line : (li + 1),
											ret_type     = ret_t,
											params       = exact_params,
											is_user_lib  = is_user_lib,
										}
										idx := len(cat.funcs)
										append(&cat.funcs, tmpl)
										cat.by_name[tmpl.name] = idx
										added += 1
									}
								}
							}
						}
					}
					reset_meta(&meta)
				}
			}
		}

		for bi in 0 ..< len(code) {
			if code[bi] == '{' do brace_depth += 1
			else if code[bi] == '}' && brace_depth > 0 do brace_depth -= 1
		}
	}
	return added
}

@(private = "file")
_scan_glsl_lib_dir :: proc(cat: ^GLSL_Node_Catalog, dir_path: string, include_prefix: string, is_user_lib: bool) {
	if dir_path == "" || !os.is_dir(dir_path) do return
	fd, err := os.open(dir_path)
	if err != nil do return
	defer os.close(fd)
	fis, rerr := os.read_dir(fd, -1, context.temp_allocator)
	if rerr != nil do return

	names := make([dynamic]string, 0, len(fis), context.temp_allocator)
	for fi in fis {
		if fi.type == .Directory || strings.has_prefix(fi.name, ".") do continue
		lo := strings.to_lower(fi.name, context.temp_allocator)
		if !strings.has_suffix(lo, ".glsl") do continue
		if fi.name == "haati_surface.glsl" do continue
		append(&names, fi.name)
	}
	slice.sort(names[:])

	for fname in names {
		full_p, jerr := filepath.join({dir_path, fname}, context.temp_allocator)
		if jerr != nil do continue
		norm_p, _ := strings.replace_all(full_p, "\\", "/", context.temp_allocator)
		raw, oerr := os.read_entire_file(norm_p, context.temp_allocator)
		if oerr != nil || len(raw) == 0 do continue
		inc := include_prefix != "" ? fmt.tprintf("%s/%s", include_prefix, fname) : fname
		_ = glsl_catalog_scan_source(cat, string(raw), inc, norm_p, is_user_lib, require_tag = false)
	}
}

// Rebuilds `cat` from built-in `haati/engine/gfx/shaders/mat_lib/*.glsl` AND user `assets/shaders/lib/*.glsl`.
glsl_catalog_refresh :: proc(
	cat:          ^GLSL_Node_Catalog,
	user_lib_dir: string = "assets/shaders/lib",
	alloc         := context.allocator,
) {
	if cat == nil do return
	a := alloc if alloc.procedure != nil else runtime.default_allocator()
	glsl_catalog_destroy(cat)
	cat.allocator = a
	cat.funcs     = make([dynamic]GLSL_Func_Template, 0, 48, a)
	cat.by_name   = make(map[string]int, 48, a)

	builtin_dir := engine.engine_file_path("haati/engine/gfx/shaders/mat_lib", context.temp_allocator)
	_scan_glsl_lib_dir(cat, builtin_dir, "mat_lib", is_user_lib = false)
	if user_lib_dir != "" && os.is_dir(user_lib_dir) {
		_scan_glsl_lib_dir(cat, user_lib_dir, "", is_user_lib = true)
	}
}
