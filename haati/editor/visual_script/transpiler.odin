package visual_script

// =============================================================================
// DETERMINISTIC BLUEPRINT & NIAGARA `.bodin` -> NATIVE `.odin` TRANSPILER V6
// =============================================================================
// Compiles a `Visual_Graph` Blueprint into clean, human-readable, `-vet-unused`
// safe Data-Oriented Odin machine code (`haati/hot_scripts/<name>_mhgraph_generated.odin`):
//   - User-declared Odin `enum u8`, `bit_set[Enum; u8]`, POD `struct` (`using`),
//     exact bit-widths (`u8`, `i8`, `u16`, `i16`, `u32`, `u64`, `f64`),
//     Fixed `[N]T` (preserving `[8]f32`), & C-ABI `BP_Bounded_<T>_<Cap>`
//   - Universal 4-mode `For_Loop` (`0..=N`, `0..<N`, `For_In_Value`, `For_In_Ref`,
//     `Condition`) + `#reverse`, `Break_Loop`, `Continue_Loop`, & `10_000` fuse
//   - Exhaustive `Switch_Value`, `BitSet_Op`, `Make_Struct`/`Break_Struct`,
//     `Array_Op`, `Defer_Exec` (`defer { ... }`), `Or_Branch`, `Auto_Cast`,
//     `Reroute_Knot`, Split/Recombine inline sub-pins, real V3 `hot.*` bridges,
//     & zero-boilerplate `@(bp_node)` `Call_Hot_Proc` exports.

import "base:runtime"
import "core:fmt"
import "core:math"
import "core:odin/ast"
import "core:odin/parser"
import "core:odin/tokenizer"
import "core:os"
import "core:path/filepath"
import "core:strconv"
import "core:strings"
import cs "haati:editor/code_studio"
import "haati:engine"
import core "haati:engine/core"
import hot "haati:engine/hot_api"

sanitize_odin_ident :: cs.sanitize_odin_ident

@(private = "file")
_finite_f32 :: #force_inline proc(v: f32) -> f32 {
	return (math.is_nan(v) || math.is_inf(v)) ? 0.0 : v
}

@(private = "file")
_finite_f64 :: #force_inline proc(v: f64) -> f64 {
	return (math.is_nan(v) || math.is_inf(v)) ? 0.0 : v
}

@(private = "file")
_sanitize_comment_line :: proc(s: string, allocator := context.temp_allocator) -> string {
	if !strings.contains_any(s, "\r\n\x00") do return s
	sb := strings.builder_make(0, len(s), allocator)
	for i in 0 ..< len(s) {
		c := s[i]
		if c == '\r' || c == '\n' || c == 0 {
			strings.write_byte(&sb, ' ')
		} else {
			strings.write_byte(&sb, c)
		}
	}
	return strings.to_string(sb)
}

@(private = "file")
_sanitize_unique_ident :: proc(raw: string, used: ^map[string]bool, allocator := context.temp_allocator) -> string {
	base := sanitize_odin_ident(raw, context.temp_allocator)
	if !(base in used^) {
		used^[strings.clone(base, context.temp_allocator)] = true
		return strings.clone(base, allocator)
	}
	for suffix := 1; ; suffix += 1 {
		cand := fmt.tprintf("%s_%d", base, suffix)
		if !(cand in used^) {
			used^[cand] = true
			return strings.clone(cand, allocator)
		}
	}
}

@(private = "file")
_is_safe_odin_array_type :: proc(s: string) -> bool {
	if len(s) < 3 || s[0] != '[' do return false
	close_i := strings.index_byte(s, ']')
	if close_i <= 0 || close_i + 1 >= len(s) do return false
	// Validate `[...]`: empty, `dynamic`, digits, or single identifier
	inner := s[1:close_i]
	if inner != "" && inner != "dynamic" {
		for i in 0 ..< len(inner) {
			c := inner[i]
			if !((c >= '0' && c <= '9') || (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || c == '_') {
				return false
			}
		}
	}
	// Validate element type suffix: only `^`, `[`, `]`, `.`, and ident chars (no whitespace/newlines/braces/quotes)
	elem := s[close_i + 1:]
	if len(elem) == 0 do return false
	for i in 0 ..< len(elem) {
		c := elem[i]
		ok_ch := (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') ||
		         c == '_' || c == '.' || c == '^' || c == '[' || c == ']'
		if !ok_ch do return false
	}
	return true
}

@(private = "file")
_is_scalar_bit_field_backing :: proc(s: string) -> bool {
	switch s {
	case "u8", "u16", "u32", "u64", "u128", "uint", "uintptr",
	     "i8", "i16", "i32", "i64", "i128", "int",
	     "u16le", "u32le", "u64le", "u16be", "u32be", "u64be",
	     "i16le", "i32le", "i64le", "i16be", "i32be", "i64be":
		return true
	}
	return false
}

@(private = "file")
_sanitize_bit_field_backing_type :: proc(raw: string) -> string {
	tr := strings.trim_space(raw)
	if _is_scalar_bit_field_backing(tr) do return tr
	// Preserve fixed-array integer backing types (e.g. `[3]u8`, `[5]u8`, `[2]u16le`).
	if strings.has_prefix(tr, "[") {
		if close_i := strings.index_byte(tr, ']'); close_i > 1 && close_i + 1 < len(tr) {
			n_str := strings.trim_space(tr[1:close_i])
			elem := strings.trim_space(tr[close_i + 1:])
			if n_val, nok := strconv.parse_int(n_str); nok && n_val > 0 && _is_scalar_bit_field_backing(elem) {
				return tr
			}
		}
	}
	return "u32"
}

@(private = "file")
_sanitize_bit_field_member_type :: proc(raw: string, allocator := context.temp_allocator) -> string {
	tr := strings.trim_space(raw)
	if tr == "" do return "bool"
	switch tr {
	case "bool", "b8", "b16", "b32", "b64",
	     "u8", "u16", "u32", "u64", "uint", "uintptr",
	     "i8", "i16", "i32", "i64", "int":
		return tr
	}
	san := _sanitize_odin_type_path(tr, allocator)
	return san != "" ? san : "bool"
}

@(private = "file")
_is_distinct_bf_scalar_type :: proc(raw_type: string) -> bool {
	switch strings.trim_space(raw_type) {
	case "b8", "b16", "b32", "b64",
	     "u16le", "u16be", "i16le", "i16be",
	     "u32le", "u32be", "i32le", "i32be",
	     "u64le", "u64be", "i64le", "i64be", "uintptr":
		return true
	}
	return false
}

@(private)
_pin_odin_type_in_graph :: proc(g: ^engine.Visual_Graph, p: engine.VG_Pin_Def, allocator := context.temp_allocator) -> string {
	ck := engine.vg_pin_container_kind(p)
	if ck == .Bounded_Array {
		cap_n := 8
		bc := p.custom_type_name
		if strings.has_prefix(bc, "[<=") {
			if rb := strings.index_byte(bc, ']'); rb > 3 {
				if pc, ok_c := strconv.parse_int(strings.trim_space(bc[3:rb])); ok_c && pc > 0 do cap_n = pc
				bc = strings.trim_space(bc[rb + 1:])
			}
		}
		if strings.has_prefix(bc, "BP_Bounded_") {
			return strings.clone(bc, allocator)
		}
		v_base := engine.VG_Var_Decl{
			pin_type         = p.pin_type,
			container_kind   = .Single,
			custom_type_name = bc,
		}
		elem_t := engine.vg_var_odin_type_ex(g, v_base, context.temp_allocator)
		return fmt.aprintf("BP_Bounded_%s_%d", engine.vg_sanitize_bp_token(elem_t, context.temp_allocator), cap_n, allocator = allocator)
	}
	if ck == .Fixed_Array && _is_safe_odin_array_type(p.custom_type_name) {
		return strings.clone(p.custom_type_name, allocator)
	}
	if ck == .Single && _is_distinct_bf_scalar_type(p.custom_type_name) {
		return strings.clone(p.custom_type_name, allocator)
	}
	v_tmp := engine.VG_Var_Decl{
		pin_type         = p.pin_type,
		is_array         = p.is_array || ck != .Single,
		container_kind   = ck,
		custom_type_name = p.custom_type_name,
	}
	return engine.vg_var_odin_type_ex(g, v_tmp, allocator)
}

// Formats the clean user-facing Odin signature for Scoped Node Popup Micro-IDE / Inline preview.
// Internal plumbing (`api`, `self`, `bp`, `dt`) remains in scope automatically without cluttering the header.
build_scoped_node_signature :: proc(n: ^engine.VG_Node, g: ^engine.Visual_Graph = nil, allocator := context.temp_allocator) -> string {
	sb := strings.builder_make(allocator)
	fn_name := sanitize_odin_ident(n.kind == .Custom_Proc_Entry && n.hot_proc_target != "" ? n.hot_proc_target : n.title, context.temp_allocator)

	fmt.sbprintf(&sb, "%s :: proc(", fn_name)
	first_in := true
	param_src := n.kind == .Custom_Proc_Entry ? n.outputs[:] : n.inputs[:]
	for p in param_src {
		if p.pin_type == .Exec || p.pin_type == .Delegate || p.split_parent_name != "" do continue
		if !first_in do strings.write_string(&sb, ", ")
		first_in = false
		pname := sanitize_odin_ident(p.name, context.temp_allocator)
		ptype := _pin_odin_type_in_graph(g, p, context.temp_allocator)
		if p.pass_mode == .By_Reference {
			fmt.sbprintf(&sb, "%s: ^%s", pname, ptype)
		} else {
			fmt.sbprintf(&sb, "%s: %s", pname, ptype)
		}
	}
	strings.write_byte(&sb, ')')

	ret_pins := make([dynamic]engine.VG_Pin_Def, 0, len(n.outputs), context.temp_allocator)
	if n.kind == .Custom_Proc_Entry {
		if g != nil {
			if rn := engine.vg_find_proc_return_node(g, n.hot_proc_target != "" ? n.hot_proc_target : fn_name); rn != nil {
				for p in rn.inputs {
					if p.pin_type != .Exec && p.pin_type != .Delegate && p.split_parent_name == "" {
						append(&ret_pins, p)
					}
				}
			}
		}
	} else {
		for p in n.outputs {
			if p.pin_type != .Exec && p.pin_type != .Delegate && p.split_parent_name == "" {
				append(&ret_pins, p)
			}
		}
	}
	if len(ret_pins) == 1 {
		rp := ret_pins[0]
		rname := sanitize_odin_ident(rp.name, context.temp_allocator)
		rtype := _pin_odin_type_in_graph(g, rp, context.temp_allocator)
		if rname == "result" || rname == "unnamed" {
			fmt.sbprintf(&sb, " -> %s", rtype)
		} else {
			fmt.sbprintf(&sb, " -> (%s: %s)", rname, rtype)
		}
	} else if len(ret_pins) > 1 {
		strings.write_string(&sb, " -> (")
		for rp, ri in ret_pins {
			if ri > 0 do strings.write_string(&sb, ", ")
			fmt.sbprintf(&sb, "%s: %s", sanitize_odin_ident(rp.name, context.temp_allocator), _pin_odin_type_in_graph(g, rp, context.temp_allocator))
		}
		strings.write_byte(&sb, ')')
	}
	return strings.to_string(sb)
}

@(private = "file")
_emit_pin_default_expr :: proc(p: engine.VG_Pin_Def, g: ^engine.Visual_Graph = nil) -> string {
	pck := engine.vg_pin_container_kind(p)
	if pck == .Slice || pck == .Dynamic_Array {
		return "nil"
	}
	if pck != .Single || p.is_array {
		return fmt.tprintf("%s{{}}", _pin_odin_type_in_graph(g, p, context.temp_allocator))
	}
	#partial switch p.pin_type {
	case .Raw_Ptr:        return "nil"
	case .Bool:
		b_lit := p.default_bool ? "true" : "false"
		if p.custom_type_name == "b16" || p.custom_type_name == "b32" || p.custom_type_name == "b64" {
			return fmt.tprintf("%s(%s)", p.custom_type_name, b_lit)
		}
		return b_lit
	case .Int:
		if p.custom_type_name == "int"  do return fmt.tprintf("int(%d)", p.default_int)
		if p.custom_type_name == "rune" do return fmt.tprintf("rune(%d)", p.default_int)
		return fmt.tprintf("i32(%d)", p.default_int)
	case .Int64:
		if p.custom_type_name == "int" do return fmt.tprintf("int(%d)", p.default_i64)
		return fmt.tprintf("i64(%d)", p.default_i64)
	case .U8:             return fmt.tprintf("u8(%d)", u8(p.default_u64 != 0 ? p.default_u64 : u64(max(p.default_int, 0))))
	case .I8:             return fmt.tprintf("i8(%d)", i8(p.default_int))
	case .U16:            return fmt.tprintf("u16(%d)", u16(p.default_u64 != 0 ? p.default_u64 : u64(max(p.default_int, 0))))
	case .I16:            return fmt.tprintf("i16(%d)", i16(p.default_int))
	case .U32:            return fmt.tprintf("u32(%d)", u32(p.default_u64 != 0 ? p.default_u64 : u64(max(p.default_int, 0))))
	case .U64:
		if p.custom_type_name == "uint" || p.custom_type_name == "uintptr" {
			return fmt.tprintf("%s(%d)", p.custom_type_name, p.default_u64)
		}
		return fmt.tprintf("u64(%d)", p.default_u64)
	case .Float:          return fmt.tprintf("f32(%.5f)", _finite_f32(p.default_f32))
	case .F64:            return fmt.tprintf("f64(%.8f)", _finite_f64(p.default_f64 != 0 ? p.default_f64 : f64(p.default_f32)))
	case .Vec2:
		if p.custom_type_name == "[2]f64" {
			return fmt.tprintf("[2]f64{{%.4f, %.4f}}", _finite_f32(p.default_vec2.x), _finite_f32(p.default_vec2.y))
		}
		return fmt.tprintf("[2]f32{{%.4f, %.4f}}", _finite_f32(p.default_vec2.x), _finite_f32(p.default_vec2.y))
	case .Vec3:
		if p.custom_type_name == "[3]u8" {
			rgb := engine.vg_vec3_to_rgb_u8(p.default_vec3)
			return fmt.tprintf("[3]u8{{%d, %d, %d}}", rgb[0], rgb[1], rgb[2])
		}
		if p.custom_type_name == "[3]f64" {
			return fmt.tprintf("[3]f64{{%.4f, %.4f, %.4f}}", _finite_f32(p.default_vec3.x), _finite_f32(p.default_vec3.y), _finite_f32(p.default_vec3.z))
		}
		return fmt.tprintf("[3]f32{{%.4f, %.4f, %.4f}}", _finite_f32(p.default_vec3.x), _finite_f32(p.default_vec3.y), _finite_f32(p.default_vec3.z))
	case .Vec4:
		if p.custom_type_name == "[4]f64" {
			return fmt.tprintf("[4]f64{{%.4f, %.4f, %.4f, %.4f}}", _finite_f32(p.default_vec4.x), _finite_f32(p.default_vec4.y), _finite_f32(p.default_vec4.z), _finite_f32(p.default_vec4.w))
		}
		return fmt.tprintf("[4]f32{{%.4f, %.4f, %.4f, %.4f}}", _finite_f32(p.default_vec4.x), _finite_f32(p.default_vec4.y), _finite_f32(p.default_vec4.z), _finite_f32(p.default_vec4.w))
	case .Quat:
		q := [4]f32{_finite_f32(p.default_vec4.x), _finite_f32(p.default_vec4.y), _finite_f32(p.default_vec4.z), _finite_f32(p.default_vec4.w)}
		if q == ([4]f32{}) do q = {0, 0, 0, 1}
		return fmt.tprintf("[4]f32{{%.4f, %.4f, %.4f, %.4f}}", q.x, q.y, q.z, q.w)
	case .String, .Asset:
		if p.pin_type == .String && p.custom_type_name == "string" {
			return fmt.tprintf("string(%q)", p.default_str)
		}
		return fmt.tprintf("cstring(%q)", p.default_str)
	case .Entity:         return "self"
	case .Delegate:       return "hot.Hot_Delegate{}"
	case .Gameplay_Tag:
		if p.default_str != "" {
			return fmt.tprintf("hot.Hot_Gameplay_Tag(%d)", engine.gameplay_tag_make(p.default_str))
		}
		return fmt.tprintf("hot.Hot_Gameplay_Tag(%d)", u32(p.default_u64))
	case .Enum_U8:
		if ed := engine.vg_find_enum_decl(g, p.custom_type_name); ed != nil {
			ename := sanitize_odin_ident(ed.name, context.temp_allocator)
			if len(ed.variants) > 0 {
				ev := engine.vg_enum_resolve_value(g, p.custom_type_name, p.default_str, p.default_u64, p.default_int)
				if vi := engine.vg_enum_find_variant_index_by_value(ed^, transmute(i64)ev); vi >= 0 {
					return fmt.tprintf("%s.%s", ename, sanitize_odin_ident(ed.variants[vi], context.temp_allocator))
				}
				return fmt.tprintf("%s(%d)", ename, transmute(i64)ev)
			}
			return fmt.tprintf("%s(0)", ename)
		}
		if p.enum_variants != "" {
			vars := strings.split(p.enum_variants, ",", context.temp_allocator)
			if len(vars) > 0 {
				idx_raw := p.default_u64 != 0 ? int(p.default_u64) : max(int(p.default_int), 0)
				vi := clamp(idx_raw, 0, len(vars) - 1)
				return fmt.tprintf(".%s", sanitize_odin_ident(strings.trim_space(vars[vi]), context.temp_allocator))
			}
		}
		return p.custom_type_name != "" ? fmt.tprintf("%s(0)", sanitize_odin_ident(p.custom_type_name, context.temp_allocator)) : "u8(0)"
	case .BitSet_U8:
		bs_type := _pin_odin_type_in_graph(g, p, context.temp_allocator)
		if bs_type == "" || bs_type == "u8" do return "u8(0)"
		if ed := engine.vg_find_enum_decl(g, p.custom_type_name); ed != nil && p.default_u64 != 0 {
			sb := strings.builder_make(context.temp_allocator)
			fmt.sbprintf(&sb, "%s{{", bs_type)
			bs_key := strings.has_prefix(bs_type, "bit_set[") ? bs_type : p.custom_type_name
			first := true
			for v, vi in ed.variants {
				ev := engine.vg_enum_variant_value(ed^, vi)
				bit_idx, ok_b := engine.vg_bitset_enum_bit_index(g, bs_key, ev)
				if !ok_b do continue
				if (p.default_u64 & (u64(1) << bit_idx)) != 0 {
					if !first do strings.write_string(&sb, ", ")
					first = false
					fmt.sbprintf(&sb, ".%s", sanitize_odin_ident(v, context.temp_allocator))
				}
			}
			strings.write_byte(&sb, '}')
			return strings.to_string(sb)
		}
		return fmt.tprintf("%s{{}}", bs_type)
	case .Struct_Val:
		st_name := p.custom_type_name != "" ? _sanitize_odin_type_path(p.custom_type_name, context.temp_allocator) : ""
		// Unassigned `.Struct_Val` falls back to `rawptr` in `vg_var_odin_type_ex`, so its zero default is `nil`.
		return st_name != "" ? fmt.tprintf("%s{{}}", st_name) : "nil"
	}
	return "f32(0)"
}

@(private = "file")
_sanitize_odin_type_path :: proc(raw: string, allocator := context.temp_allocator) -> string {
	tr := strings.trim_space(raw)
	if tr == "" do return ""
	if strings.index_byte(tr, '.') < 0 {
		return sanitize_odin_ident(tr, allocator)
	}
	parts := strings.split(tr, ".", context.temp_allocator)
	sb := strings.builder_make(0, len(tr) + 4, allocator)
	for part, i in parts {
		if i > 0 do strings.write_byte(&sb, '.')
		strings.write_string(&sb, sanitize_odin_ident(part, context.temp_allocator))
	}
	return strings.to_string(sb)
}

@(private = "file")
_has_input_wire :: proc(g: ^engine.Visual_Graph, uid, in_pin: int) -> bool {
	if g == nil do return false
	for w in g.wires {
		if w.to_uid == uid && w.to_pin == in_pin do return true
	}
	return false
}


default_bodin_zone1_header :: proc(clean_name: string, allocator := context.temp_allocator) -> string {
	sb := strings.builder_make(allocator)
	strings.write_string(&sb, "package hot_scripts\n\n")
	fmt.sbprintf(&sb, "// %s.odin\n\n", clean_name)
	strings.write_string(&sb, "import hot \"haati:engine/hot_api\"\n")
	return strings.to_string(sb)
}

assemble_bodin_odin_sections :: proc(
	g:             ^engine.Visual_Graph,
	zone1_src:     string,
	with_markers:  bool,
	allocator := context.allocator,
) -> (combined_odin: string, main_proc_name: string) {
	_ = with_markers
	clean_name := sanitize_odin_ident(g != nil && g.name != "" ? g.name : "custom_graph", context.temp_allocator)
	src := transpile_graph_to_clean_v2_odin(g, zone1_src, allocator, "hot_scripts")
	return src, fmt.aprintf("mhgraph_%s", clean_name, allocator = allocator)
}

// Generates clean, `-vet-unused` safe `.odin` source for `g` via the Clean V2 transpiler.
transpile_graph_to_odin :: proc(g: ^engine.Visual_Graph, allocator := context.allocator) -> (odin_source: string, main_proc_name: string) {
	return assemble_bodin_odin_sections(g, "", false, allocator)
}

// =============================================================================
// `.bodin` V2 CLEAN PURE-ODIN EMITTER & HIDDEN C-ABI TRAMPOLINE
// =============================================================================
// Emits 100% idiomatic, human-readable Odin with ZERO `Hot_Call_Frame`, ZERO
// `var_blob_ptr`, ZERO `_ = api; _ = self; _ = frame`, and ZERO embedded JSON.
// All C-ABI cartridge trampolines live exclusively in hidden ephemeral build files
// (`builds/hot_cartridge_src/<name>_abi_gen.odin`) when native compilation is needed.

@(private = "file")
_v2_rig_target_enum_lit :: proc(g: ^engine.Visual_Graph, n: ^engine.VG_Node, pin_idx: int) -> string {
	if n != nil && pin_idx >= 0 && pin_idx < len(n.inputs) {
		ip := n.inputs[pin_idx]
		if _v2_input_is_wired_or_bound(g, n, pin_idx) {
			return _v2_clean_input_expr(g, n, pin_idx, 0)
		}
		vars := strings.split(engine.RIG_CONTROL_TARGET_ENUM_VARIANTS, ",", context.temp_allocator)
		if len(vars) > 0 {
			idx := clamp(int(ip.default_int), 0, len(vars) - 1)
			vnm := strings.trim_space(vars[idx])
			if vnm != "" do return fmt.tprintf(".%s", vnm)
		}
	}
	fallback := (n != nil && n.action_name != "") ? n.action_name : "Pelvis"
	return fmt.tprintf(".%s", fallback)
}

@(private = "file")
_V2_Implicit_Params :: struct {
	needs_st:   map[string]bool,
	needs_self: map[string]bool,
	needs_dt:   map[string]bool,
}

@(private = "file")
_v2_active_implicit: ^_V2_Implicit_Params

@(private = "file")
_v2_clean_pure_expr :: proc(g: ^engine.Visual_Graph, n: ^engine.VG_Node, out_pin: int, depth: int) -> string {
	if n == nil || depth > 20 do return "0"
	if out_pin >= 0 && out_pin < len(n.outputs) {
		op := n.outputs[out_pin]
		if op.split_parent_name != "" {
			for po, poi in n.outputs {
				if po.name == op.split_parent_name && po.split_expanded {
					p_expr := _v2_clean_pure_expr(g, n, poi, depth + 1)
					fld := sanitize_odin_ident(op.split_field_name, context.temp_allocator)
					return fmt.tprintf("(%s).%s", p_expr, fld)
				}
			}
		}
	}
	#partial switch n.kind {
	case .Reroute_Knot:
		if len(n.inputs) > 0 && n.inputs[0].pin_type != .Exec {
			return _v2_clean_input_expr(g, n, 0, depth + 1)
		}
		return "0"
	case .Auto_Cast:
		src_p := len(n.inputs) > 0  ? n.inputs[0]  : engine.VG_Pin_Def{pin_type = .Float}
		dst_p := len(n.outputs) > 0 ? n.outputs[0] : engine.VG_Pin_Def{pin_type = .Int}
		src_e := _v2_clean_input_expr(g, n, 0, depth + 1)
		return _v2_emit_autocast_expr(g, src_e, src_p, dst_p)
	case .Get_Variable:
		if dot := strings.index_byte(n.var_name, '.'); dot > 0 && dot + 1 < len(n.var_name) {
			lhs := sanitize_odin_ident(n.var_name[:dot], context.temp_allocator)
			rhs := sanitize_odin_ident(n.var_name[dot + 1:], context.temp_allocator)
			if out_pin == 1 || n.var_as_ref do return fmt.tprintf("&%s.%s", lhs, rhs)
			return fmt.tprintf("%s.%s", lhs, rhs)
		}
		vn := sanitize_odin_ident(n.var_name, context.temp_allocator)
		if out_pin == 1 || n.var_as_ref do return fmt.tprintf("&st.%s", vn)
		return fmt.tprintf("st.%s", vn)
	case .Event_Tick:
		return "dt"
	case .Event_On_Trigger, .Event_On_Overlap_Enter, .Event_On_Overlap_Exit:
		if out_pin == 1 do return "other"
		return "{}"
	case .Event_On_Hit:
		switch out_pin {
		case 1: return "other"
		case 2: return "point"
		case 3: return "normal"
		case 4: return "impulse"
		}
		return "{}"
	case .Event_On_Gameplay_Event:
		switch out_pin {
		case 1: return "sender"
		case 2: return "tag"
		case 3: return "vec"
		case 4: return "flags"
		}
		return "{}"
	case .Event_Rig_Eval:
		switch out_pin {
		case 1: return "entity"
		case 2: return "dt"
		case 3: return "time"
		}
		return "{}"
	case .Rig_Get_Control:
		tgt := _v2_rig_target_enum_lit(g, n, 0)
		switch out_pin {
		case 0: return fmt.tprintf("motion.rig_get_control_pos(frame, %s)", tgt)
		case 1: return fmt.tprintf("motion.rig_get_control_rot(frame, %s)", tgt)
		case 2: return fmt.tprintf("motion.rig_get_control_scalar(frame, %s)", tgt)
		}
		return "{}"
	case .Rig_Get_Blend_Param:
		pnm_e := len(n.inputs) > 0 ? _v2_clean_input_expr(g, n, 0, depth + 1) : fmt.tprintf("%q", n.action_name)
		fb_e  := len(n.inputs) > 1 ? _v2_clean_input_expr(g, n, 1, depth + 1) : "0.0"
		return fmt.tprintf("motion.rig_eval_get_param(user_data, %s, f32(%s))", pnm_e, fb_e)
	case .Custom_Proc_Entry:
		if out_pin >= 2 && out_pin < len(n.outputs) {
			return _v2_custom_proc_param_name(g, n, out_pin, context.temp_allocator)
		}
		return "0"
	case .Get_Transform_Pos:
		if out_pin == 1 {
			return "hot.pos_ref(self)"
		}
		return "hot.get_pos(self)"
	case .Get_Transform_Axes:
		tgt_e := _v2_clean_input_expr(g, n, 0, depth + 1)
		if out_pin == 0      do return fmt.tprintf("hot.get_forward(%s)", tgt_e)
		else if out_pin == 1 do return fmt.tprintf("hot.get_right(%s)", tgt_e)
		else if out_pin == 2 do return fmt.tprintf("hot.get_up(%s)", tgt_e)
		return fmt.tprintf("hot.get_local_euler(%s)", tgt_e)
	case .Vec3_Scale_Add:
		base  := _v2_clean_input_expr(g, n, 0, depth + 1)
		axis  := _v2_clean_input_expr(g, n, 1, depth + 1)
		scale := _v2_clean_input_expr(g, n, 2, depth + 1)
		return fmt.tprintf("(%s + (%s) * (%s))", base, axis, scale)
	case .For_Loop:
		if (n.for_mode == .For_In_Value || n.for_mode == .For_In_Ref) && out_pin == 3 {
			if n.for_mode == .For_In_Ref {
				return _v2_for_loop_elem_is_hoisted_ptr(g, n) ? fmt.tprintf("elem_%d", n.uid) : fmt.tprintf("&elem_%d", n.uid)
			}
			return fmt.tprintf("elem_%d", n.uid)
		}
		return fmt.tprintf("i32(i_%d)", n.uid)
	case .Math_Expr:
		expr := strings.trim_space(n.math_expr)
		if expr == "" do return "0"
		_is_atomic_odin_expr :: proc(s: string) -> bool {
			t := strings.trim_space(s)
			if len(t) == 0 do return true
			if t[0] == '"' && len(t) >= 2 && t[len(t) - 1] == '"' {
				esc := false
				for bi in 1 ..< len(t) - 1 {
					c := t[bi]
					if esc { esc = false } else if c == '\\' { esc = true } else if c == '"' do return false
				}
				return !esc
			}
			if t[0] == '(' && t[len(t) - 1] == ')' {
				d := 0
				for bi in 0 ..< len(t) {
					if t[bi] == '(' do d += 1
					else if t[bi] == ')' {
						d -= 1
						if d == 0 && bi < len(t) - 1 do return false
					}
				}
				return d == 0
			}
			// Function call / conversion like `string(st.hero_name)` or `math.sin(x)` has highest precedence
			open_p := strings.index_byte(t, '(')
			if open_p > 0 && t[len(t) - 1] == ')' {
				prefix_ok := true
				for bi in 0 ..< open_p {
					c := t[bi]
					if !((c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '_' || c == '.') {
						prefix_ok = false
						break
					}
				}
				if prefix_ok {
					d := 0
					for bi in open_p ..< len(t) {
						if t[bi] == '(' do d += 1
						else if t[bi] == ')' {
							d -= 1
							if d == 0 && bi < len(t) - 1 do return false
						}
					}
					return d == 0
				}
			}
			for bi in 0 ..< len(t) {
				c := t[bi]
				ok_c := (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '_' || c == '.'
				if !ok_c do return false
			}
			return true
		}
		// Single-pass simultaneous identifier substitution covering BOTH wired and unwired input pins
		// (so default pin literals and bound expressions are substituted, and compound subexpressions
		// are parenthesized to preserve operator precedence!).
		pin_repl := make(map[string]string, len(n.inputs) + 2, context.temp_allocator)
		for ip, ipi in n.inputs {
			src_e := _v2_clean_input_expr(g, n, ipi, depth + 1)
			if ip.pin_type == .Float && engine.vg_pin_container_kind(ip) == .Single && _v2_is_untyped_numeric_lit(src_e) {
				src_e = _v2_as_f32(src_e)
			}
			if src_e != ip.name {
				pin_repl[ip.name] = src_e
			}
		}
		out := expr
		if len(pin_repl) > 0 {
			sb := strings.builder_make(0, len(expr) + 32, context.temp_allocator)
			i := 0
			for i < len(expr) {
				ch := expr[i]
				if ch == '"' {
					strings.write_byte(&sb, ch)
					i += 1
					for i < len(expr) {
						c2 := expr[i]
						strings.write_byte(&sb, c2)
						i += 1
						if c2 == '\\' && i < len(expr) {
							strings.write_byte(&sb, expr[i])
							i += 1
							continue
						}
						if c2 == '"' do break
					}
					continue
				}
				if ch >= '0' && ch <= '9' {
					ne := _scan_odin_number_lit(expr, i)
					strings.write_string(&sb, expr[i:ne])
					i = ne
				} else if (ch >= 'a' && ch <= 'z') || (ch >= 'A' && ch <= 'Z') || ch == '_' {
					j := i + 1
					for j < len(expr) {
						c2 := expr[j]
						if (c2 >= 'a' && c2 <= 'z') || (c2 >= 'A' && c2 <= 'Z') || (c2 >= '0' && c2 <= '9') || c2 == '_' {
							j += 1
						} else {
							break
						}
					}
					prev_dot := (i > 0 && expr[i - 1] == '.')
					tok := expr[i:j]
					if !prev_dot {
						if rep, has := pin_repl[tok]; has {
							if _is_atomic_odin_expr(rep) {
								strings.write_string(&sb, rep)
							} else {
								fmt.sbprintf(&sb, "(%s)", rep)
							}
							i = j
							continue
						}
					}
					strings.write_string(&sb, tok)
					i = j
				} else {
					strings.write_byte(&sb, ch)
					i += 1
				}
			}
			out = strings.to_string(sb)
		}
		q := _qualify_odin_math_expr(out, context.temp_allocator)
		return _is_atomic_odin_expr(q) ? q : fmt.tprintf("(%s)", q)
	case .Math_Float:
		a := _v2_clean_input_expr(g, n, 0, depth + 1)
		b := _v2_clean_input_expr(g, n, 1, depth + 1)
		if _v2_is_untyped_numeric_lit(a) do a = _v2_as_f32(a)
		if _v2_is_untyped_numeric_lit(b) do b = _v2_as_f32(b)
		switch n.math_op {
		case .Add:      return fmt.tprintf("(%s + %s)", a, b)
		case .Sub:      return fmt.tprintf("(%s - %s)", a, b)
		case .Mul:      return fmt.tprintf("(%s * %s)", a, b)
		case .Div:      return fmt.tprintf("(%s / %s)", a, b)
		case .Sin_Wave: return fmt.tprintf("(math.sin(%s * math.TAU) * %s)", a, b)
		case .Damp:     return fmt.tprintf("hot.damp_f32(%s, %s, 8.0, dt)", a, b)
		}
	case .Odin_Function_Node:
		val_outs := _v2_count_value_outputs(n)
		if n.is_pure && val_outs <= 1 {
			return _v2_format_odin_fn_call_expr(g, n, depth)
		}
		if val_outs >= 2 {
			return fmt.tprintf("res_%d_%d", n.uid, out_pin)
		}
		return fmt.tprintf("res_%d", n.uid)
	case .Make_Literal, .Make_Color:
		if len(n.inputs) > 0 {
			p0 := n.inputs[0]
			if p0.pin_type == .Enum_U8 && n.target_var_or_type != "" {
				has_wire := false
				for w in g.wires do if w.to_uid == n.uid && w.to_pin == 0 { has_wire = true; break }
				if !has_wire {
					enum_ty := p0.custom_type_name != "" ? p0.custom_type_name : n.target_var_or_type
					if v_raw, _, ok_ev := engine.vg_enum_variant_name_for_value(g, enum_ty, p0.enum_variants, p0.default_u64, p0.default_int); ok_ev && v_raw != "" {
						vnm := sanitize_odin_ident(v_raw, context.temp_allocator)
						tname := n.target_var_or_type
						if n.call_import_alias != "" && !strings.contains_rune(tname, '.') {
							tname = fmt.tprintf("%s.%s", n.call_import_alias, tname)
						}
						return fmt.tprintf("%s.%s", tname, vnm)
					}
				}
			}
			return _v2_clean_input_expr(g, n, 0, depth + 1)
		}
	case .Make_Struct:
		tname := n.target_var_or_type
		if n.call_import_alias != "" && tname != "" && !strings.contains_rune(tname, '.') {
			tname = fmt.tprintf("%s.%s", n.call_import_alias, tname)
		}
		if tname == "" do tname = "Struct"
		active_vals := make(map[string]string, len(n.inputs) + 1, context.temp_allocator)
		active_order := make([dynamic]string, 0, len(n.inputs), context.temp_allocator)
		for ip, ipi in n.inputs {
			if ip.pin_type == .Exec || ip.split_parent_name != "" do continue
			wired := false
			for w in g.wires do if w.to_uid == n.uid && w.to_pin == ipi { wired = true; break }
			active_in := wired || ip.bound_expr != "" || ip.split_expanded
			non_zero := false
			if !active_in {
				#partial switch ip.pin_type {
				case .Float:  non_zero = ip.default_f32 != 0
				case .F64:    non_zero = ip.default_f64 != 0 || ip.default_f32 != 0
				case .Int:    non_zero = ip.default_int != 0
				case .Int64:  non_zero = ip.default_i64 != 0
				case .I8, .I16: non_zero = ip.default_i64 != 0 || ip.default_int != 0
				case .U8, .U16, .U32, .U64: non_zero = ip.default_u64 != 0 || ip.default_int != 0
				case .Bool:   non_zero = ip.default_bool
				case .String, .Asset: non_zero = ip.default_str != ""
				case .Gameplay_Tag: non_zero = ip.default_str != "" || ip.default_u64 != 0
				case .Vec2:   non_zero = ip.default_vec2 != ({0, 0})
				case .Vec3:   non_zero = ip.default_vec3 != ({0, 0, 0})
				case .Vec4, .Quat: non_zero = ip.default_vec4 != ({0, 0, 0, 0})
				case .Enum_U8, .BitSet_U8: non_zero = ip.default_str != "" || ip.default_u64 != 0 || ip.default_int != 0
				}
			}
			if !active_in && !non_zero do continue
			fnm := sanitize_odin_ident(ip.name, context.temp_allocator)
			val_e := _v2_clean_input_expr(g, n, ipi, depth + 1)
			if bf := engine.vg_find_bit_field_decl(g, n.target_var_or_type); bf != nil {
				for bm in bf.fields {
					if sanitize_odin_ident(bm.name, context.temp_allocator) == fnm {
						val_e = _v2_wrap_bitfield_member_in(val_e, bm.type_name)
						break
					}
				}
			}
			active_vals[fnm] = val_e
			append(&active_order, fnm)
		}
		if sd := engine.vg_find_struct_decl(g, n.target_var_or_type); _v2_struct_has_using(sd) {
			return _v2_format_using_struct_lit(g, sd, tname, &active_vals, 0)
		}
		sb := strings.builder_make(0, 96, context.temp_allocator)
		fmt.sbprintf(&sb, "%s{{", tname)
		for fnm, fi in active_order {
			if fi > 0 do strings.write_string(&sb, ", ")
			fmt.sbprintf(&sb, "%s = %s", fnm, active_vals[fnm])
		}
		strings.write_byte(&sb, '}')
		return strings.to_string(sb)
	case .Break_Struct:
		st_expr := _v2_clean_input_expr(g, n, 0, depth + 1)
		if out_pin >= 0 && out_pin < len(n.outputs) {
			fnm := sanitize_odin_ident(n.outputs[out_pin].name, context.temp_allocator)
			raw_sel := fmt.tprintf("(%s).%s", st_expr, fnm)
			if bm_ty, ok_bm := _v2_find_bitfield_member_type(g, n.target_var_or_type, fnm); ok_bm {
				return _v2_wrap_bitfield_member_out(raw_sel, bm_ty)
			}
			return raw_sel
		}
		return st_expr
	case .Make_Vec2:
		return fmt.tprintf("[2]f32{{%s, %s}}", _v2_clean_input_expr(g, n, 0, depth + 1), _v2_clean_input_expr(g, n, 1, depth + 1))
	case .Make_Vec3:
		return fmt.tprintf("[3]f32{{%s, %s, %s}}", _v2_clean_input_expr(g, n, 0, depth + 1), _v2_clean_input_expr(g, n, 1, depth + 1), _v2_clean_input_expr(g, n, 2, depth + 1))
	case .Make_Vec4:
		return fmt.tprintf("[4]f32{{%s, %s, %s, %s}}", _v2_clean_input_expr(g, n, 0, depth + 1), _v2_clean_input_expr(g, n, 1, depth + 1), _v2_clean_input_expr(g, n, 2, depth + 1), _v2_clean_input_expr(g, n, 3, depth + 1))
	case .Make_Array:
		et := n.target_var_or_type != "" ? n.target_var_or_type : "f32"
		sb := strings.builder_make(0, 128, context.temp_allocator)
		fmt.sbprintf(&sb, "[]%s{{", et)
		is_in_desc := et == "hot.Hot_Input_Desc" || et == "Hot_Input_Desc"
		for ip, ipi in n.inputs {
			if ipi > 0 do strings.write_string(&sb, ", ")
			if is_in_desc && ip.bound_expr == "" && !_has_input_wire(g, n.uid, ipi) {
				act, tp, ed, prio, smask, pt_flag := engine.vg_parse_input_desc_row(ip.default_str)
				mask_expr := engine.vg_parse_input_desc_row_mask_expr(ip.default_str)
				strings.write_byte(&sb, '{')
				fmt.sbprintf(&sb, "action = %q, target_proc = %q", act, tp)
				if mask_expr != "" {
					fmt.sbprintf(&sb, ", state_mask = %s", mask_expr)
				} else if smask != 0 {
					fmt.sbprintf(&sb, ", state_mask = %d", smask)
				}
				if ed != .Pressed do fmt.sbprintf(&sb, ", edge = .%v", ed)
				if prio != 0 do fmt.sbprintf(&sb, ", priority = %d", prio)
				if pt_flag do strings.write_string(&sb, ", passthrough = true")
				strings.write_byte(&sb, '}')
			} else {
				strings.write_string(&sb, _v2_clean_input_expr(g, n, ipi, depth + 1))
			}
		}
		strings.write_byte(&sb, '}')
		return strings.to_string(sb)
	case .Bind_Input_Batch:
		return fmt.tprintf("bound_%d", n.uid)
	case .Call_Blueprint_Proc:
		if n.is_pure && _v2_count_value_outputs(n) <= 1 {
			return _v2_format_bp_proc_call_expr(g, n, depth)
		}
		return fmt.tprintf("res_%d_%d", n.uid, out_pin)
	case .Emit_Gameplay_Event, .Call_Hot_Proc, .Or_Branch, .Cooldown_Gate, .Delay_Timer,
	     .Spawn_Prefab, .Physics_Raycast, .Physics_Overlap_Sphere, .Get_Component,
	     .CSG_Brush_Stamp, .CSG_Bend_Beam, .CSG_Dent_Stamp, .CSG_Slice_Plane, .CSG_Paint_Damage_Mat,
	     .EQS_Run_Query, .AI_Find_Path_Move:
		return fmt.tprintf("res_%d_%d", n.uid, out_pin)
	case .Anim_Clip_Eval:
		if out_pin == 1 {
			spd_e  := _v2_clean_input_expr(g, n, 0, depth + 1)
			norm_e := _v2_clean_input_expr(g, n, 1, depth + 1)
			return fmt.tprintf("math.mod(f32(%s) + dt * f32(%s), f32(1.0))", norm_e, spd_e)
		}
		return "f32(1.0)"
	case .Anim_Blend_Layered:
		a_e := _v2_clean_input_expr(g, n, 0, depth + 1)
		b_e := _v2_clean_input_expr(g, n, 1, depth + 1)
		t_e := _v2_clean_input_expr(g, n, 2, depth + 1)
		return fmt.tprintf("math.lerp(f32(%s), f32(%s), clamp(f32(%s), f32(0.0), f32(1.0)))", a_e, b_e, t_e)
	case .Anim_Spring_Damper:
		cur_e := _v2_clean_input_expr(g, n, 0, depth + 1)
		tgt_e := _v2_clean_input_expr(g, n, 1, depth + 1)
		spd_e := _v2_clean_input_expr(g, n, 2, depth + 1)
		return fmt.tprintf("hot.damp_f32(f32(%s), f32(%s), max(f32(%s), f32(0.01)), dt)", cur_e, tgt_e, spd_e)
	case .VFX_GPU_Curl_Force:
		v_e := _v2_clean_input_expr(g, n, 0, depth + 1)
		c_e := _v2_clean_input_expr(g, n, 1, depth + 1)
		d_e := _v2_clean_input_expr(g, n, 2, depth + 1)
		return fmt.tprintf("(((%s) + [3]f32{{math.sin((%s).y * 1.7), math.cos((%s).x * 1.3), math.sin((%s).z * 1.5)}} * (f32(%s) * dt)) * math.exp(-max(f32(%s), f32(0.0)) * max(dt, f32(0.0))))", v_e, v_e, v_e, v_e, c_e, d_e)
	case .VFX_Color_Size_Life:
		age_e := _v2_clean_input_expr(g, n, 0, depth + 1)
		s0_e  := _v2_clean_input_expr(g, n, 1, depth + 1)
		s1_e  := _v2_clean_input_expr(g, n, 2, depth + 1)
		return fmt.tprintf("math.lerp(f32(%s), f32(%s), clamp(f32(%s), f32(0.0), f32(1.0)))", s0_e, s1_e, age_e)
	case .Audio_Random_Container:
		seed_e := _v2_clean_input_expr(g, n, 0, depth + 1)
		cnt_e  := _v2_clean_input_expr(g, n, 1, depth + 1)
		return fmt.tprintf("i32(clamp(int(math.mod(abs(f32(%s)), f32(1.0)) * f32(max(int(%s), 1))), 0, max(int(%s), 1) - 1))", seed_e, cnt_e, cnt_e)
	case .Audio_Modulate_Pitch_Vol:
		base_e := _v2_clean_input_expr(g, n, 0, depth + 1)
		rng_e  := _v2_clean_input_expr(g, n, 1, depth + 1)
		seed_e := _v2_clean_input_expr(g, n, 2, depth + 1)
		return fmt.tprintf("(f32(%s) + (math.mod(abs(f32(%s)), f32(1.0)) * 2.0 - 1.0) * f32(%s))", base_e, seed_e, rng_e)
	case .AI_Check_Arrival:
		tol_e := _v2_clean_input_expr(g, n, 0, depth + 1)
		return fmt.tprintf("(hot.current_api() != nil && hot.current_api().ai_check_arrival != nil ? hot.current_api().ai_check_arrival(self, [3]f32{{}}, f32(%s)) : false)", tol_e)
	case .BitSet_Op:
		mode := engine.VG_BitSet_Op_Mode(clamp(n.sub_op, 0, int(engine.VG_BitSet_Op_Mode.Is_Empty)))
		switch mode {
		case .Has_Flag:
			set_e := _v2_clean_input_expr(g, n, 0, depth + 1)
			flg_e := _v2_clean_input_expr(g, n, 1, depth + 1)
			return fmt.tprintf("((%s) in (%s))", flg_e, set_e)
		case .Is_Empty:
			set_e := _v2_clean_input_expr(g, n, 0, depth + 1)
			return fmt.tprintf("((%s) == {{}})", set_e)
		case .Set_Flag, .Clear_Flag, .Toggle_Flag:
			return fmt.tprintf("res_%d_%d", n.uid, out_pin)
		}
	case .Array_Op:
		mode := engine.VG_Array_Op_Mode(clamp(n.sub_op, 0, int(engine.VG_Array_Op_Mode.Sub_Slice)))
		vn := sanitize_odin_ident(n.target_var_or_type, context.temp_allocator)
		vi := engine.vg_find_var_index(g, n.target_var_or_type)
		ck := vi >= 0 ? engine.vg_resolve_container_kind(g.variables[vi]) : engine.VG_Container_Kind.Dynamic_Array
		switch mode {
		case .Get_Copy:
			idx_e := _v2_clean_input_expr(g, n, 0, depth + 1)
			if ck == .Bounded_Array do return fmt.tprintf("st.%s.data[int(%s)]", vn, idx_e)
			return fmt.tprintf("st.%s[int(%s)]", vn, idx_e)
		case .Get_Ref:
			idx_e := _v2_clean_input_expr(g, n, 0, depth + 1)
			if ck == .Bounded_Array do return fmt.tprintf("&st.%s.data[int(%s)]", vn, idx_e)
			return fmt.tprintf("&st.%s[int(%s)]", vn, idx_e)
		case .Len:
			if ck == .Bounded_Array do return fmt.tprintf("st.%s.count", vn)
			return fmt.tprintf("i32(len(st.%s))", vn)
		case .Sub_Slice:
			s_e := _v2_clean_input_expr(g, n, 0, depth + 1)
			e_e := _v2_clean_input_expr(g, n, 1, depth + 1)
			if ck == .Bounded_Array do return fmt.tprintf("st.%s.data[int(%s):min(int(%s), int(st.%s.count))]", vn, s_e, e_e, vn)
			return fmt.tprintf("st.%s[int(%s):int(%s)]", vn, s_e, e_e)
		case .Set_Elem, .Append, .Pop, .Clear, .Swap_Remove:
			return fmt.tprintf("res_%d_%d", n.uid, out_pin)
		}
	case .Set_Variable:
		return fmt.tprintf("res_%d_1", n.uid)
	case .Call_Proc:
		if _v2_call_proc_is_pure(n) && _v2_count_value_outputs(n) <= 1 {
			return _v2_format_call_proc_expr(g, n, depth + 1)
		}
		return fmt.tprintf("res_%d_%d", n.uid, out_pin)
	}
	return fmt.tprintf("val_%d", n.uid)
}

@(private = "file")
_v2_bitset_backing_type :: proc(g: ^engine.Visual_Graph, name: string) -> string {
	_, sz, _ := engine.vg_resolve_bitset_backing(g, name)
	switch sz {
	case 2:  return "u16"
	case 4:  return "u32"
	case 8:  return "u64"
	case 16: return "u128"
	}
	return "u8"
}

@(private = "file")
_v2_out_key :: #force_inline proc(uid, pin_idx: int) -> u64 {
	return (u64(u32(uid)) << 16) | u64(u16(pin_idx))
}

@(private = "file")
_v2_out_is_predeclared :: #force_inline proc(pre: ^map[u64]bool, uid, pin_idx: int) -> bool {
	return pre != nil && pre^[_v2_out_key(uid, pin_idx)]
}

@(private = "file")
_v2_out_op :: #force_inline proc(pre: ^map[u64]bool, uid, pin_idx: int) -> string {
	return _v2_out_is_predeclared(pre, uid, pin_idx) ? "=" : ":="
}

@(private = "file")
_v2_wrap_bitfield_member_in :: proc(expr: string, raw_type: string) -> string {
	tn := strings.trim_space(raw_type)
	if _is_distinct_bf_scalar_type(tn) {
		return fmt.tprintf("%s(%s)", tn, expr)
	}
	return expr
}

@(private = "file")
_v2_wrap_bitfield_member_out :: proc(expr: string, raw_type: string) -> string {
	tn := strings.trim_space(raw_type)
	switch tn {
	case "b8", "b16", "b32", "b64":     return fmt.tprintf("bool(%s)", expr)
	case "u16le", "u16be":              return fmt.tprintf("u16(%s)", expr)
	case "i16le", "i16be":              return fmt.tprintf("i16(%s)", expr)
	case "u32le", "u32be":              return fmt.tprintf("u32(%s)", expr)
	case "i32le", "i32be":              return fmt.tprintf("i32(%s)", expr)
	case "u64le", "u64be", "uintptr":   return fmt.tprintf("u64(%s)", expr)
	case "i64le", "i64be":              return fmt.tprintf("i64(%s)", expr)
	}
	return expr
}

@(private = "file")
_v2_struct_has_using :: proc(sd: ^engine.VG_Struct_Decl) -> bool {
	if sd == nil do return false
	if sd.using_parent_name != "" do return true
	for f in sd.fields {
		if f.is_using && f.custom_type != "" do return true
	}
	return false
}

@(private = "file")
_v2_find_bitfield_member_type :: proc(g: ^engine.Visual_Graph, type_name, sanitized_fnm: string, depth: int = 0) -> (string, bool) {
	if g == nil || type_name == "" || depth >= 8 do return "", false
	if bf := engine.vg_find_bit_field_decl(g, type_name); bf != nil {
		for bm in bf.fields {
			if sanitize_odin_ident(bm.name, context.temp_allocator) == sanitized_fnm {
				return bm.type_name, true
			}
		}
	}
	if sd := engine.vg_find_struct_decl(g, type_name); sd != nil {
		if sd.using_parent_name != "" && sd.using_parent_name != type_name {
			if ty, ok := _v2_find_bitfield_member_type(g, sd.using_parent_name, sanitized_fnm, depth + 1); ok {
				return ty, true
			}
		}
		for f in sd.fields {
			if f.is_using && f.custom_type != "" && f.custom_type != type_name {
				if ty, ok := _v2_find_bitfield_member_type(g, f.custom_type, sanitized_fnm, depth + 1); ok {
					return ty, true
				}
			}
		}
	}
	return "", false
}

// Recursively groups inherited `using_parent_name` and `is_using` fields (including `using hdr: BitField`)
// into nested `<field> = Parent{...}` compound literals (Odin forbids initializing promoted `using` fields directly in an outer literal).
@(private = "file")
_v2_format_using_struct_lit :: proc(
	g:           ^engine.Visual_Graph,
	sd:          ^engine.VG_Struct_Decl,
	tname:       string,
	active_vals: ^map[string]string,
	depth:       int,
) -> string {
	emit_using_member :: proc(
		sb:          ^strings.Builder,
		first:       ^bool,
		g:           ^engine.Visual_Graph,
		uf_raw:      string,
		parent_type: string,
		active_vals: ^map[string]string,
		depth:       int,
	) {
		if parent_type == "" || depth >= 8 do return
		uf := uf_raw != "" ? sanitize_odin_ident(uf_raw, context.temp_allocator) : "_base"
		if psd := engine.vg_find_struct_decl(g, parent_type); psd != nil {
			pnm := sanitize_odin_ident(psd.name, context.temp_allocator)
			base_lit := _v2_format_using_struct_lit(g, psd, pnm, active_vals, depth + 1)
			empty_base := fmt.tprintf("%s{{}}", pnm)
			if base_lit != empty_base {
				if !first^ do strings.write_string(sb, ", ")
				first^ = false
				fmt.sbprintf(sb, "%s = %s", uf, base_lit)
			}
		} else if pbf := engine.vg_find_bit_field_decl(g, parent_type); pbf != nil {
			pnm := sanitize_odin_ident(pbf.name, context.temp_allocator)
			bf_sb := strings.builder_make(0, 64, context.temp_allocator)
			fmt.sbprintf(&bf_sb, "%s{{", pnm)
			bf_cnt := 0
			for bm in pbf.fields {
				bnm := sanitize_odin_ident(bm.name, context.temp_allocator)
				if val_e, ok_v := active_vals^[bnm]; ok_v {
					if bf_cnt > 0 do strings.write_string(&bf_sb, ", ")
					fmt.sbprintf(&bf_sb, "%s = %s", bnm, _v2_wrap_bitfield_member_in(val_e, bm.type_name))
					bf_cnt += 1
				}
			}
			strings.write_byte(&bf_sb, '}')
			if bf_cnt > 0 {
				if !first^ do strings.write_string(sb, ", ")
				first^ = false
				fmt.sbprintf(sb, "%s = %s", uf, strings.to_string(bf_sb))
			}
		}
	}

	sb := strings.builder_make(0, 96, context.temp_allocator)
	fmt.sbprintf(&sb, "%s{{", tname)
	first := true
	if sd != nil && sd.using_parent_name != "" && depth < 8 {
		emit_using_member(&sb, &first, g, sd.using_field_name, sd.using_parent_name, active_vals, depth)
	}
	if sd != nil {
		for f in sd.fields {
			if f.is_using && f.custom_type != "" {
				emit_using_member(&sb, &first, g, f.name, f.custom_type, active_vals, depth)
				continue
			}
			fnm := sanitize_odin_ident(f.name, context.temp_allocator)
			if val_e, ok_v := active_vals^[fnm]; ok_v {
				if !first do strings.write_string(&sb, ", ")
				first = false
				fmt.sbprintf(&sb, "%s = %s", fnm, val_e)
			}
		}
	}
	strings.write_byte(&sb, '}')
	return strings.to_string(sb)
}

@(private = "file")
_v2_active_hoisted_ref_loops: ^map[int]bool

@(private = "file")
_v2_for_loop_elem_is_hoisted_ptr :: proc(g: ^engine.Visual_Graph, n: ^engine.VG_Node) -> bool {
	if g == nil || n == nil || n.kind != .For_Loop || n.for_mode != .For_In_Ref do return false
	if _v2_active_hoisted_ref_loops != nil && _v2_active_hoisted_ref_loops^[n.uid] do return true
	done_uid := 0
	for w in g.wires {
		if w.from_uid == n.uid && w.from_pin == 2 {
			done_uid = w.to_uid
			break
		}
	}
	if done_uid <= 0 do return false
	done_reach := _v2_collect_reachable_uids(g, done_uid, "", context.temp_allocator)
	for w in g.wires {
		if w.from_uid != n.uid do continue
		pin_match := w.from_pin == 3
		if !pin_match && w.from_pin >= 0 && w.from_pin < len(n.outputs) && len(n.outputs) > 3 {
			pin_match = n.outputs[w.from_pin].split_parent_name != "" && n.outputs[w.from_pin].split_parent_name == n.outputs[3].name
		}
		if !pin_match do continue
		dst_n := engine.vg_find_node(g, w.to_uid)
		if dst_n == nil || !dst_n.enabled do continue
		if w.to_uid in done_reach do return true
	}
	return false
}

@(private = "file")
_v2_for_loop_elem_odin_type :: proc(g: ^engine.Visual_Graph, n: ^engine.VG_Node, allocator := context.temp_allocator) -> string {
	if n != nil && n.target_var_or_type != "" {
		if vi := engine.vg_find_var_index(g, n.target_var_or_type); vi >= 0 {
			sv := g.variables[vi]
			sv.is_array = false
			sv.container_kind = .Single
			return engine.vg_var_odin_type_ex(g, sv, allocator)
		}
	}
	if n != nil && len(n.outputs) > 3 {
		return _pin_odin_type_in_graph(g, n.outputs[3], allocator)
	}
	return "f32"
}

@(private = "file")
_v2_exec_out_var_and_type :: proc(
	g:                    ^engine.Visual_Graph,
	n:                    ^engine.VG_Node,
	out_pin:              int,
	alloc              := context.temp_allocator,
	include_entry_params := false,
) -> (var_name: string, odin_type: string, ok: bool) {
	if n == nil || out_pin < 0 || out_pin >= len(n.outputs) do return "", "", false
	op := n.outputs[out_pin]
	if op.pin_type == .Exec || op.pin_type == .Delegate || op.split_parent_name != "" do return "", "", false
	#partial switch n.kind {
	case .Custom_Proc_Entry:
		if !include_entry_params || out_pin < 2 do return "", "", false
		pnm := _v2_custom_proc_param_name(g, n, out_pin, alloc)
		ty := _pin_odin_type_in_graph(g, op, alloc)
		if op.pass_mode == .By_Reference do ty = fmt.aprintf("^%s", ty, allocator = alloc)
		return pnm, ty, true
	case .Event_On_Trigger, .Event_On_Overlap_Enter, .Event_On_Overlap_Exit:
		if !include_entry_params || out_pin != 1 do return "", "", false
		return strings.clone("other", alloc), strings.clone("hot.Hot_Entity", alloc), true
	case .Event_On_Hit:
		if !include_entry_params do return "", "", false
		switch out_pin {
		case 1: return strings.clone("other", alloc), strings.clone("hot.Hot_Entity", alloc), true
		case 2: return strings.clone("point", alloc), strings.clone("[3]f32", alloc), true
		case 3: return strings.clone("normal", alloc), strings.clone("[3]f32", alloc), true
		case 4: return strings.clone("impulse", alloc), strings.clone("f32", alloc), true
		}
		return "", "", false
	case .Event_On_Gameplay_Event:
		if !include_entry_params do return "", "", false
		switch out_pin {
		case 1: return strings.clone("sender", alloc), strings.clone("hot.Hot_Entity", alloc), true
		case 2: return strings.clone("tag", alloc), strings.clone("hot.Hot_Gameplay_Tag", alloc), true
		case 3: return strings.clone("vec", alloc), strings.clone("[4]f32", alloc), true
		case 4: return strings.clone("flags", alloc), strings.clone("u32", alloc), true
		}
		return "", "", false
	case .Event_Rig_Eval:
		if !include_entry_params do return "", "", false
		switch out_pin {
		case 1: return strings.clone("entity", alloc), strings.clone("hot.Hot_Entity", alloc), true
		case 2: return strings.clone("dt", alloc), strings.clone("f32", alloc), true
		case 3: return strings.clone("time", alloc), strings.clone("f32", alloc), true
		}
		return "", "", false
	case .Set_Variable:
		if out_pin != 1 do return "", "", false
		if vi := engine.vg_find_var_index(g, n.var_name); vi >= 0 {
			return fmt.aprintf("res_%d_1", n.uid, allocator = alloc), engine.vg_var_odin_type_ex(g, g.variables[vi], alloc), true
		}
		return fmt.aprintf("res_%d_1", n.uid, allocator = alloc), _pin_odin_type_in_graph(g, op, alloc), true
	case .For_Loop:
		if out_pin == 1 do return fmt.aprintf("i_%d", n.uid, allocator = alloc), "int", true
		if out_pin == 3 && (n.for_mode == .For_In_Value || n.for_mode == .For_In_Ref) {
			et := _v2_for_loop_elem_odin_type(g, n, alloc)
			if n.for_mode == .For_In_Ref {
				return fmt.aprintf("elem_%d", n.uid, allocator = alloc), fmt.aprintf("^%s", et, allocator = alloc), true
			}
			return fmt.aprintf("elem_%d", n.uid, allocator = alloc), et, true
		}
		return "", "", false
	case .Bind_Input_Batch:
		if out_pin == 1 do return fmt.aprintf("bound_%d", n.uid, allocator = alloc), "i32", true
		return "", "", false
	case .Odin_Function_Node:
		if engine.vg_is_inline_odin_stmt_node(n) do return "", "", false
		if n.is_pure && _v2_count_value_outputs(n) <= 1 do return "", "", false
		vnm := (_v2_count_value_outputs(n) == 1 && !n.is_pure) ? fmt.aprintf("res_%d", n.uid, allocator = alloc) : fmt.aprintf("res_%d_%d", n.uid, out_pin, allocator = alloc)
		ty := _pin_odin_type_in_graph(g, op, alloc)
		if op.pass_mode == .By_Reference do ty = fmt.aprintf("^%s", ty, allocator = alloc)
		return vnm, ty, true
	case .Call_Blueprint_Proc:
		if n.is_pure && _v2_count_value_outputs(n) <= 1 do return "", "", false
		ty := _pin_odin_type_in_graph(g, op, alloc)
		if op.pass_mode == .By_Reference do ty = fmt.aprintf("^%s", ty, allocator = alloc)
		return fmt.aprintf("res_%d_%d", n.uid, out_pin, allocator = alloc), ty, true
	case .Call_Proc:
		if _v2_call_proc_is_pure(n) && _v2_count_value_outputs(n) <= 1 do return "", "", false
		ty := _pin_odin_type_in_graph(g, op, alloc)
		if op.pass_mode == .By_Reference do ty = fmt.aprintf("^%s", ty, allocator = alloc)
		return fmt.aprintf("res_%d_%d", n.uid, out_pin, allocator = alloc), ty, true
	case .Call_Hot_Proc:
		ty := _pin_odin_type_in_graph(g, op, alloc)
		if (op.pin_type == .String || op.pin_type == .Asset) && op.custom_type_name != "cstring" do ty = "string"
		if op.pass_mode == .By_Reference do ty = fmt.aprintf("^%s", ty, allocator = alloc)
		return fmt.aprintf("res_%d_%d", n.uid, out_pin, allocator = alloc), ty, true
	case .Get_Component:
		if out_pin == 1 do return fmt.aprintf("res_%d_1", n.uid, allocator = alloc), "rawptr", true
		if out_pin == 2 do return fmt.aprintf("res_%d_2", n.uid, allocator = alloc), "bool", true
		return "", "", false
	case .Emit_Gameplay_Event:
		if out_pin == 1 do return fmt.aprintf("res_%d_1", n.uid, allocator = alloc), "hot.Hot_Gameplay_Tag", true
		return "", "", false
	case .Delay_Timer, .Cooldown_Gate:
		if out_pin == 2 do return fmt.aprintf("res_%d_2", n.uid, allocator = alloc), "f32", true
		return "", "", false
	case .EQS_Run_Query:
		if out_pin == 1 do return fmt.aprintf("res_%d_1", n.uid, allocator = alloc), "i64", true
		return "", "", false
	case .Spawn_Prefab, .Or_Branch, .BitSet_Op, .Array_Op, .Physics_Raycast, .Physics_Overlap_Sphere,
	     .AI_Find_Path_Move, .CSG_Brush_Stamp, .CSG_Bend_Beam, .CSG_Dent_Stamp, .CSG_Slice_Plane, .CSG_Paint_Damage_Mat:
		if n.kind == .BitSet_Op {
			mode := engine.VG_BitSet_Op_Mode(clamp(n.sub_op, 0, int(engine.VG_BitSet_Op_Mode.Is_Empty)))
			if mode == .Has_Flag || mode == .Is_Empty do return "", "", false
		}
		if n.kind == .Array_Op {
			mode := engine.VG_Array_Op_Mode(clamp(n.sub_op, 0, int(engine.VG_Array_Op_Mode.Sub_Slice)))
			if mode != .Append && mode != .Pop do return "", "", false
		}
		ty := _pin_odin_type_in_graph(g, op, alloc)
		if op.pass_mode == .By_Reference do ty = fmt.aprintf("^%s", ty, allocator = alloc)
		return fmt.aprintf("res_%d_%d", n.uid, out_pin, allocator = alloc), ty, true
	}
	return "", "", false
}

@(private = "file")
_v2_emit_multi_call_bind :: proc(
	b:                    ^strings.Builder,
	g:                    ^engine.Visual_Graph,
	n:                    ^engine.VG_Node,
	call_s:               string,
	indent:               string,
	scope_reach:          ^map[int]bool,
	predeclared:          ^map[u64]bool,
	single_short_res:     bool = false,
) {
	out_idxs := make([dynamic]int, 0, len(n.outputs), context.temp_allocator)
	wired_n := 0
	pre_n   := 0
	for op, oi in n.outputs {
		if op.pin_type == .Exec || op.pin_type == .Delegate || op.split_parent_name != "" do continue
		append(&out_idxs, oi)
		if _v2_output_is_wired(g, n.uid, oi, scope_reach) {
			wired_n += 1
			if _v2_out_is_predeclared(predeclared, n.uid, oi) do pre_n += 1
		}
	}
	if len(out_idxs) == 0 {
		fmt.sbprintf(b, "%s%s\n", indent, call_s)
		return
	}
	if wired_n == 0 {
		strings.write_string(b, indent)
		for _, ri in out_idxs {
			if ri > 0 do strings.write_string(b, ", ")
			strings.write_byte(b, '_')
		}
		fmt.sbprintf(b, " = %s\n", call_s)
		return
	}
	if len(out_idxs) == 1 && single_short_res {
		fmt.sbprintf(b, "%sres_%d %s %s\n", indent, n.uid, _v2_out_op(predeclared, n.uid, out_idxs[0]), call_s)
		return
	}
	if pre_n == 0 || pre_n == wired_n {
		strings.write_string(b, indent)
		for oi, ri in out_idxs {
			if ri > 0 do strings.write_string(b, ", ")
			if _v2_output_is_wired(g, n.uid, oi, scope_reach) {
				fmt.sbprintf(b, "res_%d_%d", n.uid, oi)
			} else {
				strings.write_byte(b, '_')
			}
		}
		fmt.sbprintf(b, " %s %s\n", pre_n == wired_n ? "=" : ":=", call_s)
		return
	}
	// Mixed predeclared + local outputs: bind to temp vars first so outer predeclared vars are assigned (not shadowed!).
	strings.write_string(b, indent)
	for oi, ri in out_idxs {
		if ri > 0 do strings.write_string(b, ", ")
		if _v2_output_is_wired(g, n.uid, oi, scope_reach) {
			fmt.sbprintf(b, "_tmp_%d_%d", n.uid, oi)
		} else {
			strings.write_byte(b, '_')
		}
	}
	fmt.sbprintf(b, " := %s\n", call_s)
	for oi in out_idxs {
		if !_v2_output_is_wired(g, n.uid, oi, scope_reach) do continue
		fmt.sbprintf(b, "%sres_%d_%d %s _tmp_%d_%d\n", indent, n.uid, oi, _v2_out_op(predeclared, n.uid, oi), n.uid, oi)
	}
}

@(private = "file")
_v2_var_is_cstring :: proc(g: ^engine.Visual_Graph, var_name: string) -> bool {
	if g == nil || var_name == "" do return false
	vi := engine.vg_find_var_index(g, var_name)
	if vi < 0 do return false
	vd := g.variables[vi]
	return (vd.pin_type == .String || vd.pin_type == .Asset) && engine.vg_resolve_container_kind(vd) == .Single && vd.custom_type_name != "string"
}

@(private = "file")
_v2_source_pin_is_cstring :: proc(g: ^engine.Visual_Graph, sn: ^engine.VG_Node, src_pin: int) -> bool {
	if sn == nil do return false
	if sn.kind == .Get_Variable {
		return _v2_var_is_cstring(g, sn.var_name)
	}
	if src_pin >= 0 && src_pin < len(sn.outputs) {
		sp := sn.outputs[src_pin]
		if (sp.pin_type == .String || sp.pin_type == .Asset) && engine.vg_pin_container_kind(sp) == .Single {
			if sp.custom_type_name == "cstring" do return true
			if sn.kind == .Custom_Proc_Entry || sn.kind == .Odin_Function_Node || sn.kind == .Call_Blueprint_Proc || sn.kind == .Call_Proc {
				return sp.custom_type_name != "string" && sp.custom_type_name == ""
			}
		}
	}
	return false
}

// Clean pure-Odin expression emitter for `.Auto_Cast` nodes in V2 transpilation (zero `val_<uid>` fallthrough!).
@(private = "file")
_v2_emit_autocast_expr :: proc(g: ^engine.Visual_Graph, src_expr: string, src_p, dst_p: engine.VG_Pin_Def) -> string {
	sp := src_p.pin_type
	dp := dst_p.pin_type
	if sp == dp && src_p.custom_type_name == dst_p.custom_type_name do return src_expr

	if dp == .String || dp == .Asset {
		want_cstr := dst_p.custom_type_name == "cstring"
		if sp == .Bool {
			if want_cstr do return fmt.tprintf("((%s) ? cstring(\"true\") : cstring(\"false\"))", src_expr)
			return fmt.tprintf("((%s) ? \"true\" : \"false\")", src_expr)
		}
		if sp == .Asset || sp == .String {
			if want_cstr && src_p.custom_type_name == "string" {
				return fmt.tprintf("fmt.ctprintf(\"%%s\", %s)", src_expr)
			}
			if !want_cstr && src_p.custom_type_name == "cstring" {
				return fmt.tprintf("string(%s)", src_expr)
			}
			return src_expr
		}
		fmt_str := "%v"
		if sp == .Float || sp == .F64 do fmt_str = "%.2f"
		if sp == .Raw_Ptr             do fmt_str = "%p"
		if want_cstr {
			return fmt.tprintf("fmt.ctprintf(%q, %s)", fmt_str, src_expr)
		}
		return fmt.tprintf("fmt.tprintf(%q, %s)", fmt_str, src_expr)
	}
	if (sp == .Float || sp == .F64) && (dp == .Vec2 || dp == .Vec3 || dp == .Vec4) {
		if dp == .Vec2 do return fmt.tprintf("[2]f32{{f32(%s), f32(%s)}}", src_expr, src_expr)
		if dp == .Vec3 do return fmt.tprintf("[3]f32{{f32(%s), f32(%s), f32(%s)}}", src_expr, src_expr, src_expr)
		return fmt.tprintf("[4]f32{{f32(%s), f32(%s), f32(%s), f32(%s)}}", src_expr, src_expr, src_expr, src_expr)
	}
	if sp == .Vec4 || sp == .Vec3 || sp == .Vec2 {
		if sp == .Vec2 && dp == .Vec3 do return fmt.tprintf("[3]f32{{(%s).x, (%s).y, 0}}", src_expr, src_expr)
		if sp == .Vec2 && dp == .Vec4 do return fmt.tprintf("[4]f32{{(%s).x, (%s).y, 0, 1}}", src_expr, src_expr)
		if sp == .Vec3 && dp == .Vec4 do return fmt.tprintf("[4]f32{{(%s).x, (%s).y, (%s).z, 1}}", src_expr, src_expr, src_expr)
		if dp == .Vec3  do return fmt.tprintf("(%s).xyz", src_expr)
		if dp == .Vec2  do return fmt.tprintf("(%s).xy", src_expr)
		if dp == .Float do return fmt.tprintf("(%s).x", src_expr)
		if dp == .F64   do return fmt.tprintf("f64((%s).x)", src_expr)
	}
	dt_t := _pin_odin_type_in_graph(g, dst_p, context.temp_allocator)
	if dp == .String && dst_p.custom_type_name == "" do dt_t = "string"
	if dp == .BitSet_U8 && sp != .BitSet_U8 {
		bt := _v2_bitset_backing_type(g, dst_p.custom_type_name)
		return fmt.tprintf("transmute(%s)%s(%s)", dt_t, bt, src_expr)
	}
	if sp == .BitSet_U8 && dp != .BitSet_U8 {
		bt := _v2_bitset_backing_type(g, src_p.custom_type_name)
		return fmt.tprintf("%s(transmute(%s)(%s))", dt_t, bt, src_expr)
	}
	if sp == .Enum_U8 || dp == .Enum_U8 {
		ebak := "u64"
		if ed := engine.vg_find_enum_decl(g, sp == .Enum_U8 ? src_p.custom_type_name : dst_p.custom_type_name); ed != nil {
			if strings.trim_space(ed.backing_type) != "" {
				ebak = strings.trim_space(ed.backing_type)
			} else if ed.code_authored {
				ebak = "int"
			} else {
				ebak = "u8"
			}
		}
		return fmt.tprintf("%s(%s(%s))", dt_t, ebak, src_expr)
	}
	return fmt.tprintf("%s(%s)", dt_t, src_expr)
}

@(private = "file")
_v2_output_is_wired :: proc(g: ^engine.Visual_Graph, uid, out_pin: int, scope_reach: ^map[int]bool = nil) -> bool {
	if g == nil do return false
	_wire_matches :: #force_inline proc(g: ^engine.Visual_Graph, w: engine.VG_Wire, uid, pin: int, scope_reach: ^map[int]bool) -> bool {
		if w.from_uid != uid || w.from_pin != pin do return false
		if scope_reach != nil && !(w.to_uid in scope_reach^) do return false
		dst_n := engine.vg_find_node(g, w.to_uid)
		if dst_n == nil || !dst_n.enabled do return false
		return true
	}
	if _v2_active_delay_caps != nil && scope_reach != nil {
		if d_uids, has_dc := _v2_active_delay_caps.cap_needed_in_delay[_v2_out_key(uid, out_pin)]; has_dc {
			for d_uid in d_uids {
				if d_uid in scope_reach^ do return true
			}
		}
	}
	for w in g.wires {
		if _wire_matches(g, w, uid, out_pin, scope_reach) do return true
	}
	// If `out_pin` was split inline (`split_expanded`), treat any wired child output pin as using the parent result!
	if n := engine.vg_find_node(g, uid); n != nil && out_pin >= 0 && out_pin < len(n.outputs) && n.outputs[out_pin].split_expanded {
		pname := n.outputs[out_pin].name
		for op, oi in n.outputs {
			if op.split_parent_name == pname {
				for w in g.wires {
					if _wire_matches(g, w, uid, oi, scope_reach) do return true
				}
			}
		}
	}
	return false
}

@(private = "file")
_v2_count_value_outputs :: proc(n: ^engine.VG_Node) -> int {
	if n == nil do return 0
	cnt := 0
	for op in n.outputs {
		if op.pin_type == .Exec || op.pin_type == .Delegate || op.split_parent_name != "" do continue
		cnt += 1
	}
	return cnt
}

@(private = "file")
_v2_input_is_wired_or_bound :: proc(g: ^engine.Visual_Graph, n: ^engine.VG_Node, pin_i: int) -> bool {
	if g == nil || n == nil || pin_i < 0 || pin_i >= len(n.inputs) do return false
	if strings.trim_space(n.inputs[pin_i].bound_expr) != "" do return true
	for w in g.wires {
		if w.to_uid == n.uid && w.to_pin == pin_i do return true
	}
	return false
}

@(private = "file")
_v2_call_proc_is_pure :: proc(n: ^engine.VG_Node) -> bool {
	if n == nil do return false
	if n.is_pure do return true
	if n.kind != .Call_Proc do return false
	for ip in n.inputs {
		if ip.pin_type == .Exec do return false
	}
	return true
}

@(private = "file")
_v2_call_hot_proc_is_pure :: proc(n: ^engine.VG_Node) -> bool {
	if n == nil || n.kind != .Call_Hot_Proc do return false
	for ip in n.inputs {
		if ip.pin_type == .Exec do return false
	}
	return true
}

@(private = "file")
_v2_format_odin_fn_call_expr :: proc(g: ^engine.Visual_Graph, n: ^engine.VG_Node, depth: int) -> string {
	fn_nm := sanitize_odin_ident(n.title, context.temp_allocator)
	sb := strings.builder_make(0, 64, context.temp_allocator)
	fmt.sbprintf(&sb, "%s(", fn_nm)
	first := true
	need_st, need_self, need_dt := _v2_odin_fn_implicit_args(g, n)
	if need_st   { strings.write_string(&sb, "st");   first = false }
	if need_self { if !first do strings.write_string(&sb, ", "); strings.write_string(&sb, "self"); first = false }
	if need_dt   { if !first do strings.write_string(&sb, ", "); strings.write_string(&sb, "dt");   first = false }
	for ip, ipi in n.inputs {
		if ip.pin_type == .Exec || ip.split_parent_name != "" do continue
		if !first do strings.write_string(&sb, ", ")
		first = false
		strings.write_string(&sb, _v2_clean_input_expr(g, n, ipi, depth + 1))
	}
	strings.write_byte(&sb, ')')
	return strings.to_string(sb)
}

@(private = "file")
_v2_format_bp_proc_call_expr :: proc(g: ^engine.Visual_Graph, n: ^engine.VG_Node, depth: int) -> string {
	pnm := sanitize_odin_ident(n.hot_proc_target != "" ? n.hot_proc_target : "On_Action", context.temp_allocator)
	sb := strings.builder_make(0, 64, context.temp_allocator)
	fmt.sbprintf(&sb, "%s(", pnm)
	an := 0
	if _v2_custom_proc_takes_state(g, pnm) {
		strings.write_string(&sb, "st")
		an += 1
	}
	if _v2_custom_proc_needs_self(g, pnm) {
		if an > 0 do strings.write_string(&sb, ", ")
		strings.write_string(&sb, "self")
		an += 1
	}
	if _v2_custom_proc_needs_dt(g, pnm) {
		if an > 0 do strings.write_string(&sb, ", ")
		strings.write_string(&sb, "dt")
		an += 1
	}
	for pi in 0 ..< len(n.inputs) {
		if n.inputs[pi].pin_type == .Exec || n.inputs[pi].split_parent_name != "" do continue
		if an > 0 do strings.write_string(&sb, ", ")
		strings.write_string(&sb, _v2_clean_input_expr(g, n, pi, depth + 1))
		an += 1
	}
	strings.write_byte(&sb, ')')
	return strings.to_string(sb)
}

@(private = "file")
_v2_hot_slot_ctor_expr :: proc(g: ^engine.Visual_Graph, p: engine.VG_Pin_Def, expr: string) -> string {
	if p.pass_mode == .By_Reference {
		if strings.trim_space(expr) == "nil" {
			return fmt.tprintf("hot.Hot_Slot{{pin_type = .%v, pass_mode = .By_Reference}}", p.pin_type)
		}
		if p.pin_type == .Enum_U8 && engine.vg_enum_is_signed(g, p.custom_type_name) {
			return fmt.tprintf("hot.Hot_Slot{{pin_type = .%v, pass_mode = .By_Reference, ref_ptr = rawptr(%s), byte_size = u32(size_of((%s)^)), flags = hot.HOT_SLOT_FLAG_SIGNED}}", p.pin_type, expr, expr)
		}
		return fmt.tprintf("hot.Hot_Slot{{pin_type = .%v, pass_mode = .By_Reference, ref_ptr = rawptr(%s), byte_size = u32(size_of((%s)^))}}", p.pin_type, expr, expr)
	}
	#partial switch p.pin_type {
	case .Float:  return fmt.tprintf("hot.Hot_Slot{{pin_type = .Float, val_f32 = f32(%s)}}", expr)
	case .F64:    return fmt.tprintf("hot.Hot_Slot{{pin_type = .F64, val_f64 = f64(%s)}}", expr)
	case .Int:    return fmt.tprintf("hot.Hot_Slot{{pin_type = .Int, val_int = i32(%s)}}", expr)
	case .Int64:  return fmt.tprintf("hot.Hot_Slot{{pin_type = .Int64, val_i64 = i64(%s)}}", expr)
	case .U8:
		return fmt.tprintf("hot.Hot_Slot{{pin_type = .U8, val_u8 = u8(%s)}}", expr)
	case .Enum_U8:
		esz, _ := engine.vg_scalar_type_size(g, .Enum_U8, p.custom_type_name)
		if engine.vg_enum_is_signed(g, p.custom_type_name) {
			return fmt.tprintf("hot.Hot_Slot{{pin_type = .Enum_U8, val_u64 = transmute(u64)i64(%s), byte_size = %d, flags = hot.HOT_SLOT_FLAG_SIGNED}}", expr, max(esz, 1))
		}
		return fmt.tprintf("hot.Hot_Slot{{pin_type = .Enum_U8, val_u64 = u64(%s), byte_size = %d}}", expr, max(esz, 1))
	case .BitSet_U8:
		bt := _v2_bitset_backing_type(g, p.custom_type_name)
		return fmt.tprintf("hot.Hot_Slot{{pin_type = .BitSet_U8, val_u64 = u64(transmute(%s)(%s))}}", bt, expr)
	case .U16:    return fmt.tprintf("hot.Hot_Slot{{pin_type = .U16, val_u16 = u16(%s)}}", expr)
	case .U32, .Gameplay_Tag:
		return fmt.tprintf("hot.Hot_Slot{{pin_type = .%v, val_u32 = u32(%s)}}", p.pin_type, expr)
	case .U64:    return fmt.tprintf("hot.Hot_Slot{{pin_type = .U64, val_u64 = u64(%s)}}", expr)
	case .I8:     return fmt.tprintf("hot.Hot_Slot{{pin_type = .I8, val_i8 = i8(%s)}}", expr)
	case .I16:    return fmt.tprintf("hot.Hot_Slot{{pin_type = .I16, val_i16 = i16(%s)}}", expr)
	case .Bool:   return fmt.tprintf("hot.Hot_Slot{{pin_type = .Bool, val_bool = bool(%s)}}", expr)
	case .Vec2:   return fmt.tprintf("hot.Hot_Slot{{pin_type = .Vec2, val_vec2 = %s}}", expr)
	case .Vec3:   return fmt.tprintf("hot.Hot_Slot{{pin_type = .Vec3, val_vec3 = %s}}", expr)
	case .Vec4, .Quat:
		return fmt.tprintf("hot.Hot_Slot{{pin_type = .%v, val_vec4 = %s}}", p.pin_type, expr)
	case .Entity:   return fmt.tprintf("hot.Hot_Slot{{pin_type = .Entity, val_ent = %s}}", expr)
	case .Raw_Ptr:  return fmt.tprintf("hot.Hot_Slot{{pin_type = .Raw_Ptr, val_ptr = rawptr(%s)}}", expr)
	case .Delegate: return fmt.tprintf("hot.Hot_Slot{{pin_type = .Delegate, val_delegate = %s}}", expr)
	case .String, .Asset:
		if p.custom_type_name == "cstring" {
			return fmt.tprintf("hot.Hot_Slot{{pin_type = .%v, val_cstr = %s}}", p.pin_type, expr)
		}
		return fmt.tprintf("hot.Hot_Slot{{pin_type = .%v, str_ptr = raw_data(%s), str_len = i32(len(%s))}}", p.pin_type, expr, expr)
	}
	return fmt.tprintf("hot.Hot_Slot{{pin_type = .Float, val_f32 = f32(%s)}}", expr)
}

@(private = "file")
_v2_hot_slot_read_expr :: proc(g: ^engine.Visual_Graph, p: engine.VG_Pin_Def, slot_ref: string) -> string {
	#partial switch p.pin_type {
	case .Float:  return fmt.tprintf("hot.slot_read_f32(%s)", slot_ref)
	case .F64:    return fmt.tprintf("hot.slot_read_f64(%s)", slot_ref)
	case .Int:    return fmt.tprintf("hot.slot_read_int(%s)", slot_ref)
	case .Int64:  return fmt.tprintf("hot.slot_read_i64(%s)", slot_ref)
	case .U8:     return fmt.tprintf("hot.slot_read_u8(%s)", slot_ref)
	case .Enum_U8:
		if p.custom_type_name != "" {
			use_signed := false
			if ed := engine.vg_find_enum_decl(g, p.custom_type_name); ed != nil {
				bt := strings.trim_space(ed.backing_type)
				if bt == "i8" || bt == "i16" || bt == "i32" || bt == "i64" || bt == "int" || (bt == "" && ed.code_authored) {
					use_signed = true
				}
			}
			return fmt.tprintf("%s(hot.%s(%s))", p.custom_type_name, use_signed ? "slot_read_i64" : "slot_read_u64", slot_ref)
		}
		return fmt.tprintf("hot.slot_read_u64(%s)", slot_ref)
	case .BitSet_U8:
		if p.custom_type_name != "" {
			bs_type := _pin_odin_type_in_graph(g, p, context.temp_allocator)
			bt := _v2_bitset_backing_type(g, p.custom_type_name)
			switch bt {
			case "u16":  return fmt.tprintf("transmute(%s)hot.slot_read_u16(%s)", bs_type, slot_ref)
			case "u32":  return fmt.tprintf("transmute(%s)hot.slot_read_u32(%s)", bs_type, slot_ref)
			case "u64":  return fmt.tprintf("transmute(%s)hot.slot_read_u64(%s)", bs_type, slot_ref)
			case "u128": return fmt.tprintf("transmute(%s)u128(hot.slot_read_u64(%s))", bs_type, slot_ref)
			case:        return fmt.tprintf("transmute(%s)hot.slot_read_u8(%s)", bs_type, slot_ref)
			}
		}
		return fmt.tprintf("hot.slot_read_u64(%s)", slot_ref)
	case .U16:    return fmt.tprintf("hot.slot_read_u16(%s)", slot_ref)
	case .U32:    return fmt.tprintf("hot.slot_read_u32(%s)", slot_ref)
	case .Gameplay_Tag:
		return fmt.tprintf("hot.Hot_Gameplay_Tag(hot.slot_read_u32(%s))", slot_ref)
	case .U64:    return fmt.tprintf("hot.slot_read_u64(%s)", slot_ref)
	case .I8:     return fmt.tprintf("hot.slot_read_i8(%s)", slot_ref)
	case .I16:    return fmt.tprintf("hot.slot_read_i16(%s)", slot_ref)
	case .Bool:   return fmt.tprintf("hot.slot_read_bool(%s)", slot_ref)
	case .Vec2:   return fmt.tprintf("hot.slot_read_vec2(%s)", slot_ref)
	case .Vec3:   return fmt.tprintf("hot.slot_read_vec3(%s)", slot_ref)
	case .Vec4, .Quat:
		return fmt.tprintf("hot.slot_read_vec4(%s)", slot_ref)
	case .Entity:   return fmt.tprintf("hot.slot_read_entity(%s)", slot_ref)
	case .Raw_Ptr:  return fmt.tprintf("(%s).val_ptr", slot_ref)
	case .Delegate: return fmt.tprintf("(%s).val_delegate", slot_ref)
	case .Struct_Val:
		if p.custom_type_name != "" {
			return fmt.tprintf("hot.slot_read_struct_val(%s, %s)", slot_ref, p.custom_type_name)
		}
		return fmt.tprintf("hot.slot_ref_struct_bytes(%s)", slot_ref)
	case .String, .Asset:
		if p.custom_type_name == "cstring" {
			return fmt.tprintf("fmt.ctprintf(\"%%s\", hot.slot_read_string_temp(hot.current_api(), %s))", slot_ref)
		}
		return fmt.tprintf("hot.slot_read_string_temp(hot.current_api(), %s)", slot_ref)
	}
	return fmt.tprintf("hot.slot_read_f32(%s)", slot_ref)
}

@(private = "file")
_v2_emit_call_hot_proc_stmt :: proc(b: ^strings.Builder, g: ^engine.Visual_Graph, n: ^engine.VG_Node, indent: string, scope_reach: ^map[int]bool = nil, predeclared: ^map[u64]bool = nil) {
	if n == nil do return
	fmt.sbprintf(b, "%sframe_%d: hot.Hot_Call_Frame\n", indent, n.uid)
	arg_i := 0
	for ip, ipi in n.inputs {
		if ip.pin_type == .Exec || ip.pin_type == .Delegate || ip.split_parent_name != "" do continue
		if arg_i >= 16 do break
		arg_e := _v2_clean_input_expr(g, n, ipi, 0)
		if ip.pass_mode != .By_Reference && ip.pin_type == .Struct_Val {
			fmt.sbprintf(b, "%sarg_%d_%d := %s\n", indent, n.uid, arg_i, arg_e)
			fmt.sbprintf(b, "%sframe_%d.inputs[%d] = hot.Hot_Slot{{pin_type = .Struct_Val, ref_ptr = rawptr(&arg_%d_%d), byte_size = u32(size_of(arg_%d_%d))}}\n",
				indent, n.uid, arg_i, n.uid, arg_i, n.uid, arg_i)
		} else if ip.pass_mode != .By_Reference && (ip.pin_type == .String || ip.pin_type == .Asset) && ip.custom_type_name != "cstring" {
			fmt.sbprintf(b, "%sarg_%d_%d := string(%s)\n", indent, n.uid, arg_i, arg_e)
			fmt.sbprintf(b, "%sframe_%d.inputs[%d] = hot.Hot_Slot{{pin_type = .%v, str_ptr = raw_data(arg_%d_%d), str_len = i32(len(arg_%d_%d))}}\n",
				indent, n.uid, arg_i, ip.pin_type, n.uid, arg_i, n.uid, arg_i)
		} else {
			fmt.sbprintf(b, "%sframe_%d.inputs[%d] = %s\n", indent, n.uid, arg_i, _v2_hot_slot_ctor_expr(g, ip, arg_e))
		}
		arg_i += 1
	}
	fmt.sbprintf(b, "%sframe_%d.input_count = %d\n", indent, n.uid, arg_i)
	fmt.sbprintf(b, "%s_ = hot.call_hot_proc(self, dt, %q, &frame_%d)\n", indent, n.hot_proc_target, n.uid)
	out_i := 0
	for op, opi in n.outputs {
		if op.pin_type == .Exec || op.pin_type == .Delegate || op.split_parent_name != "" do continue
		if out_i >= 16 do break
		if _v2_output_is_wired(g, n.uid, opi, scope_reach) {
			sref := fmt.tprintf("&frame_%d.outputs[%d]", n.uid, out_i)
			fmt.sbprintf(b, "%sres_%d_%d %s %s\n", indent, n.uid, opi, _v2_out_op(predeclared, n.uid, opi), _v2_hot_slot_read_expr(g, op, sref))
		}
		out_i += 1
	}
}

// Hoists multi-return pure `.Call_Proc`, `.Odin_Function_Node`, `.Call_Blueprint_Proc`
// and pure `.Call_Hot_Proc` nodes into statements before the consuming exec/return node.
@(private = "file")
_v2_hoist_multi_ret_pure_deps :: proc(
	b:           ^strings.Builder,
	g:           ^engine.Visual_Graph,
	dst:         ^engine.VG_Node,
	indent:      string,
	hoisted:     ^map[int]bool,
	depth:       int,
	scope_reach: ^map[int]bool = nil,
	predeclared: ^map[u64]bool = nil,
) {
	if g == nil || dst == nil || depth > 12 do return
	for w in g.wires {
		if w.to_uid != dst.uid do continue
		if w.to_pin < 0 || w.to_pin >= len(dst.inputs) do continue
		if dst.inputs[w.to_pin].pin_type == .Exec do continue
		sn := engine.vg_find_node(g, w.from_uid)
		if sn == nil || !sn.enabled do continue
		// Recurse into pure upstream dependencies first (topological order!)
		is_pure_fn := sn.kind == .Odin_Function_Node && sn.is_pure
		is_pure_bp := sn.kind == .Call_Blueprint_Proc && sn.is_pure
		if _v2_call_proc_is_pure(sn) || _v2_call_hot_proc_is_pure(sn) || is_pure_fn || is_pure_bp ||
		   sn.kind == .Reroute_Knot || sn.kind == .Auto_Cast || sn.kind == .Break_Struct || sn.kind == .Make_Struct ||
		   sn.kind == .Make_Vec2 || sn.kind == .Make_Vec3 || sn.kind == .Make_Vec4 || sn.kind == .Make_Color ||
		   sn.kind == .Make_Literal || sn.kind == .Make_Array || sn.kind == .Math_Float || sn.kind == .Vec3_Scale_Add ||
		   sn.kind == .Math_Expr || sn.kind == .Array_Op || sn.kind == .BitSet_Op || sn.kind == .Get_Transform_Axes ||
		   sn.kind == .Rig_Get_Control || sn.kind == .Rig_Get_Blend_Param ||
		   sn.kind == .Anim_Clip_Eval || sn.kind == .Anim_Blend_Layered || sn.kind == .Anim_Spring_Damper ||
		   sn.kind == .VFX_GPU_Curl_Force || sn.kind == .VFX_Color_Size_Life || sn.kind == .Audio_Random_Container ||
		   sn.kind == .Audio_Modulate_Pitch_Vol || sn.kind == .AI_Check_Arrival {
			_v2_hoist_multi_ret_pure_deps(b, g, sn, indent, hoisted, depth + 1, scope_reach, predeclared)
		}
		if _v2_call_hot_proc_is_pure(sn) && !(sn.uid in hoisted^) {
			hoisted^[sn.uid] = true
			_v2_emit_call_hot_proc_stmt(b, g, sn, indent, scope_reach, predeclared)
		} else if !(sn.uid in hoisted^) && _v2_count_value_outputs(sn) >= 2 &&
		          ((sn.kind == .Call_Proc && _v2_call_proc_is_pure(sn)) || is_pure_fn || is_pure_bp) {
			hoisted^[sn.uid] = true
			call_e := ""
			if sn.kind == .Call_Proc {
				call_e = _v2_format_call_proc_expr(g, sn, 0)
			} else if is_pure_fn {
				call_e = _v2_format_odin_fn_call_expr(g, sn, 0)
			} else {
				call_e = _v2_format_bp_proc_call_expr(g, sn, 0)
			}
			_v2_emit_multi_call_bind(b, g, sn, call_e, indent, scope_reach, predeclared, false)
		}
	}
}

@(private = "file")
_v2_format_call_proc_expr :: proc(g: ^engine.Visual_Graph, n: ^engine.VG_Node, depth: int) -> string {
	sb := strings.builder_make(0, 96, context.temp_allocator)
	pname := sanitize_odin_ident(n.hot_proc_target, context.temp_allocator)
	if n.call_import_alias != "" {
		fmt.sbprintf(&sb, "%s.%s(", n.call_import_alias, pname)
	} else {
		fmt.sbprintf(&sb, "%s(", pname)
	}
	first := true
	for ip, ipi in n.inputs {
		if ip.pin_type == .Exec || ip.split_parent_name != "" do continue
		if !first do strings.write_string(&sb, ", ")
		first = false
		// Unwired `target` entity on `hot.emit_event` means broadcast (`{}`), NEVER self!
		if pname == "emit_event" && ip.pin_type == .Entity && strings.equal_fold(ip.name, "target") && !_v2_input_is_wired_or_bound(g, n, ipi) {
			strings.write_string(&sb, "hot.Hot_Entity{}")
		} else {
			arg_e := _v2_clean_input_expr(g, n, ipi, depth)
			if engine.vg_pin_container_kind(ip) == .Single && ip.pass_mode == .Copy_Value {
				if ip.custom_type_name == "int" && !strings.has_prefix(arg_e, "int(") {
					arg_e = fmt.tprintf("int(%s)", arg_e)
				} else if ip.custom_type_name == "uint" && !strings.has_prefix(arg_e, "uint(") {
					arg_e = fmt.tprintf("uint(%s)", arg_e)
				} else if ip.custom_type_name == "uintptr" && !strings.has_prefix(arg_e, "uintptr(") {
					arg_e = fmt.tprintf("uintptr(%s)", arg_e)
				} else if ip.custom_type_name == "rune" && !strings.has_prefix(arg_e, "rune(") {
					arg_e = fmt.tprintf("rune(%s)", arg_e)
				} else if _v2_is_untyped_numeric_lit(arg_e) {
					#partial switch ip.pin_type {
					case .Float: arg_e = _v2_as_f32(arg_e)
					case .Int:   arg_e = fmt.tprintf("i32(%s)", arg_e)
					case .U8:    arg_e = fmt.tprintf("u8(%s)", arg_e)
					case .I8:    arg_e = fmt.tprintf("i8(%s)", arg_e)
					case .U16:   arg_e = fmt.tprintf("u16(%s)", arg_e)
					case .I16:   arg_e = fmt.tprintf("i16(%s)", arg_e)
					case .U32:   arg_e = fmt.tprintf("u32(%s)", arg_e)
					case .Int64: arg_e = fmt.tprintf("i64(%s)", arg_e)
					case .U64:   arg_e = fmt.tprintf("u64(%s)", arg_e)
					}
				}
			}
			strings.write_string(&sb, arg_e)
		}
	}
	strings.write_byte(&sb, ')')
	return strings.to_string(sb)
}

@(private = "file")
_v2_unwrap_reroute_wire :: proc(g: ^engine.Visual_Graph, dst_uid, dst_pin: int) -> (src_node: ^engine.VG_Node, src_pin: int) {
	cur_uid := dst_uid
	cur_pin := dst_pin
	for _ in 0 ..< 32 {
		found := false
		for w in g.wires {
			if w.to_uid == cur_uid && w.to_pin == cur_pin {
				sn := engine.vg_find_node(g, w.from_uid)
				if sn == nil do return nil, 0
				if sn.kind == .Reroute_Knot {
					cur_uid = sn.uid
					cur_pin = 0
					found = true
					break
				}
				return sn, w.from_pin
			}
		}
		if !found do return nil, 0
	}
	return nil, 0
}

@(private = "file")
_v2_resolve_clean_delegate_name :: proc(g: ^engine.Visual_Graph, dst: ^engine.VG_Node, del_pin_i: int) -> string {
	if sn, _ := _v2_unwrap_reroute_wire(g, dst.uid, del_pin_i); sn != nil && sn.kind == .Custom_Proc_Entry {
		return sanitize_odin_ident(sn.hot_proc_target != "" ? sn.hot_proc_target : sn.title, context.temp_allocator)
	}
	if dst.hot_proc_target != "" {
		return sanitize_odin_ident(dst.hot_proc_target, context.temp_allocator)
	}
	return ""
}

@(private = "file")
_replace_ident_whole_word :: proc(src, ident, repl: string, allocator := context.temp_allocator) -> string {
	if ident == "" || src == "" do return src
	is_id :: #force_inline proc(c: byte) -> bool {
		return (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '_'
	}
	b := strings.builder_make(0, len(src) + 16, allocator)
	i := 0
	for i < len(src) {
		if i + len(ident) <= len(src) && src[i:i + len(ident)] == ident {
			prev_ok := i == 0 || (!is_id(src[i - 1]) && src[i - 1] != '.')
			next_ok := (i + len(ident) == len(src)) || !is_id(src[i + len(ident)])
			if prev_ok && next_ok {
				strings.write_string(&b, repl)
				i += len(ident)
				continue
			}
		}
		strings.write_byte(&b, src[i])
		i += 1
	}
	return strings.to_string(b)
}

@(private = "file")
_v2_is_untyped_numeric_lit :: proc(expr: string) -> bool {
	t := strings.trim_space(expr)
	if len(t) == 0 do return false
	i := 0
	if t[0] == '-' || t[0] == '+' do i = 1
	if i >= len(t) do return false
	has_digit := false
	for ; i < len(t); i += 1 {
		c := t[i]
		if c >= '0' && c <= '9' {
			has_digit = true
		} else if c == '.' || c == 'e' || c == 'E' || c == '+' || c == '-' {
			continue
		} else {
			return false
		}
	}
	return has_digit
}

@(private = "file")
_v2_as_f32 :: proc(expr: string, allocator := context.temp_allocator) -> string {
	t := strings.trim_space(expr)
	if strings.has_prefix(t, "f32(") && strings.has_suffix(t, ")") {
		depth := 0
		balanced := true
		for i := 3; i < len(t); i += 1 {
			if t[i] == '(' do depth += 1
			else if t[i] == ')' {
				depth -= 1
				if depth == 0 && i < len(t) - 1 { balanced = false; break }
			}
		}
		if balanced && depth == 0 do return t
	}
	return fmt.aprintf("f32(%s)", t, allocator = allocator)
}

@(private = "file")
_v2_clean_input_expr :: proc(g: ^engine.Visual_Graph, dst: ^engine.VG_Node, pin_i: int, depth: int) -> string {
	if dst == nil || pin_i < 0 || pin_i >= len(dst.inputs) do return "0"
	p := dst.inputs[pin_i]
	if sn, src_pin := _v2_unwrap_reroute_wire(g, dst.uid, pin_i); sn != nil && sn.enabled {
		if p.pin_type == .String && sn.kind == .Custom_Proc_Entry && src_pin == 0 {
			nm := sanitize_odin_ident(sn.hot_proc_target != "" ? sn.hot_proc_target : sn.title, context.temp_allocator)
			return fmt.tprintf("%q", nm)
		}
		src_p: engine.VG_Pin_Def
		has_src_p := src_pin >= 0 && src_pin < len(sn.outputs)
		if has_src_p do src_p = sn.outputs[src_pin]
		src_is_split := has_src_p && src_p.split_parent_name != ""
		if p.pass_mode == .By_Reference && sn.kind == .Get_Variable && !src_is_split {
			return fmt.tprintf("&st.%s", sanitize_odin_ident(sn.var_name, context.temp_allocator))
		}
		expr := _v2_clean_pure_expr(g, sn, src_pin, depth)
		dst_ck := engine.vg_pin_container_kind(p)
		src_is_ref := !src_is_split && (
		              (has_src_p && src_p.pass_mode == .By_Reference) ||
		              (sn.kind == .For_Loop && src_pin == 3 && sn.for_mode == .For_In_Ref) ||
		              (sn.kind == .Get_Transform_Pos && src_pin == 1) ||
		              (sn.kind == .Get_Variable && src_pin == 1))
		if src_is_ref && p.pass_mode == .Copy_Value {
			expr = fmt.tprintf("(%s)^", expr)
		} else if !src_is_ref && p.pass_mode == .By_Reference && (src_is_split || (has_src_p && src_p.is_addressable)) {
			expr = fmt.tprintf("&(%s)", expr)
		}
		src_ck := has_src_p ? engine.vg_pin_container_kind(src_p) : engine.VG_Container_Kind.Single
		if sn.kind == .Get_Variable && !src_is_split {
			if vi_s := engine.vg_find_var_index(g, sn.var_name); vi_s >= 0 {
				src_ck = engine.vg_resolve_container_kind(g.variables[vi_s])
			}
		}
		if dst_ck == .Slice && src_ck != .Slice {
			if src_ck == .Fixed_Array || src_ck == .Dynamic_Array {
				expr = fmt.tprintf("(%s)[:]", expr)
			} else if src_ck == .Bounded_Array {
				expr = fmt.tprintf("(%s).data[:(%s).count]", expr, expr)
			}
		}
		if dst_ck == .Single && p.pass_mode == .Copy_Value && (p.pin_type == .String || p.pin_type == .Asset) {
			is_persistent_cstr := (dst.kind == .Set_Variable && _v2_var_is_cstring(g, dst.var_name))
			dst_wants_cstr := (p.custom_type_name == "cstring") || is_persistent_cstr
			src_is_cstr := _v2_source_pin_is_cstring(g, sn, src_pin)
			if src_is_cstr && !dst_wants_cstr {
				expr = fmt.tprintf("string(%s)", expr)
			} else if !src_is_cstr && dst_wants_cstr && !strings.has_prefix(expr, "\"") && !strings.has_prefix(expr, "cstring(") && !strings.has_prefix(expr, "hot.intern_cstr(") {
				if is_persistent_cstr {
					expr = fmt.tprintf("hot.intern_cstr(%s)", expr)
				} else {
					expr = fmt.tprintf("fmt.ctprintf(\"%%s\", %s)", expr)
				}
			}
		}
		if dst_ck == .Single && p.pass_mode == .Copy_Value && p.pin_type == .Vec3 && p.custom_type_name == "[3]u8" {
			src_is_u8 := has_src_p && src_p.custom_type_name == "[3]u8"
			src_is_vec4 := (has_src_p && (src_p.pin_type == .Vec4 || src_p.custom_type_name == "[4]f32")) || sn.kind == .Make_Color
			if sn.kind == .Get_Variable && !src_is_split {
				if vi_u8 := engine.vg_find_var_index(g, sn.var_name); vi_u8 >= 0 {
					if g.variables[vi_u8].custom_type_name == "[3]u8" do src_is_u8 = true
					if g.variables[vi_u8].pin_type == .Vec4 do src_is_vec4 = true
				}
			}
			if !src_is_u8 {
				if src_is_vec4 {
					expr = fmt.tprintf("hot.vec3_to_rgb_u8((%s).rgb)", expr)
				} else {
					expr = fmt.tprintf("hot.vec3_to_rgb_u8(%s)", expr)
				}
			}
		}
		return expr
	}
	if p.split_expanded {
		child_idxs := make([dynamic]int, 0, 8, context.temp_allocator)
		for cp, ci in dst.inputs {
			if cp.split_parent_name == p.name {
				append(&child_idxs, ci)
			}
		}
		if len(child_idxs) > 0 {
			#partial switch p.pin_type {
			case .Vec2:
				if len(child_idxs) >= 2 {
					e0 := _v2_as_f32(_v2_clean_input_expr(g, dst, child_idxs[0], depth + 1))
					e1 := _v2_as_f32(_v2_clean_input_expr(g, dst, child_idxs[1], depth + 1))
					return fmt.tprintf("[2]f32{{%s, %s}}", e0, e1)
				}
			case .Vec3:
				if len(child_idxs) >= 3 {
					e0 := _v2_clean_input_expr(g, dst, child_idxs[0], depth + 1)
					e1 := _v2_clean_input_expr(g, dst, child_idxs[1], depth + 1)
					e2 := _v2_clean_input_expr(g, dst, child_idxs[2], depth + 1)
					if p.custom_type_name == "[3]u8" {
						return fmt.tprintf("[3]u8{{u8(%s), u8(%s), u8(%s)}}", e0, e1, e2)
					}
					return fmt.tprintf("[3]f32{{%s, %s, %s}}", _v2_as_f32(e0), _v2_as_f32(e1), _v2_as_f32(e2))
				}
			case .Vec4, .Quat:
				if len(child_idxs) >= 4 {
					e0 := _v2_as_f32(_v2_clean_input_expr(g, dst, child_idxs[0], depth + 1))
					e1 := _v2_as_f32(_v2_clean_input_expr(g, dst, child_idxs[1], depth + 1))
					e2 := _v2_as_f32(_v2_clean_input_expr(g, dst, child_idxs[2], depth + 1))
					e3 := _v2_as_f32(_v2_clean_input_expr(g, dst, child_idxs[3], depth + 1))
					return fmt.tprintf("[4]f32{{%s, %s, %s, %s}}", e0, e1, e2, e3)
				}
			case .Struct_Val:
				if p.custom_type_name != "" {
					if sd := engine.vg_find_struct_decl(g, p.custom_type_name); _v2_struct_has_using(sd) {
						active_vals := make(map[string]string, len(child_idxs) + 1, context.temp_allocator)
						for ci in child_idxs {
							fnm := sanitize_odin_ident(dst.inputs[ci].split_field_name, context.temp_allocator)
							active_vals[fnm] = _v2_clean_input_expr(g, dst, ci, depth + 1)
						}
						return _v2_format_using_struct_lit(g, sd, p.custom_type_name, &active_vals, 0)
					}
					bf := engine.vg_find_bit_field_decl(g, p.custom_type_name)
					sb := strings.builder_make(0, 96, context.temp_allocator)
					fmt.sbprintf(&sb, "%s{{", p.custom_type_name)
					for ci, k in child_idxs {
						if k > 0 do strings.write_string(&sb, ", ")
						fnm := sanitize_odin_ident(dst.inputs[ci].split_field_name, context.temp_allocator)
						ce  := _v2_clean_input_expr(g, dst, ci, depth + 1)
						if bf != nil {
							for bm in bf.fields {
								if sanitize_odin_ident(bm.name, context.temp_allocator) == fnm {
									ce = _v2_wrap_bitfield_member_in(ce, bm.type_name)
									break
								}
							}
						}
						fmt.sbprintf(&sb, "%s = %s", fnm, ce)
					}
					strings.write_byte(&sb, '}')
					return strings.to_string(sb)
				}
			}
		}
	}
	if p.bound_expr != "" {
		be := strings.trim_space(p.bound_expr)
		if dst.owner_proc != "" && !strings.has_prefix(be, "st.") && !strings.has_prefix(be, "&") {
			if entry := engine.vg_find_custom_proc_node(g, dst.owner_proc); entry != nil {
				for oi in 2 ..< len(entry.outputs) {
					ep := entry.outputs[oi]
					p_ident := _v2_custom_proc_param_name(g, entry, oi, context.temp_allocator)
					if ep.name != be && p_ident != be do continue
					if p.pass_mode == .By_Reference {
						if ep.pass_mode == .By_Reference do return p_ident
						return "nil"
					}
					eff_e := ep.pass_mode == .By_Reference ? fmt.tprintf("(%s)^", p_ident) : p_ident
					if engine.vg_pin_container_kind(p) == .Single && engine.vg_pin_container_kind(ep) == .Single && ep.pin_type != p.pin_type {
						return _v2_emit_autocast_expr(g, eff_e, ep, p)
					}
					return eff_e
				}
			}
		}
		if p.pass_mode == .By_Reference {
			if strings.has_prefix(be, "&") do return be
			if strings.has_prefix(be, "st.") do return fmt.tprintf("&%s", be)
		}
		if engine.vg_pin_container_kind(p) == .Single && (p.pin_type == .String || p.pin_type == .Asset) && strings.has_prefix(be, "st.") {
			is_persistent_cstr := (dst.kind == .Set_Variable && _v2_var_is_cstring(g, dst.var_name))
			dst_wants_cstr := (p.custom_type_name == "cstring") || is_persistent_cstr
			src_is_cstr := _v2_var_is_cstring(g, be[3:])
			if _, _, _, src_sp, ok_st := engine.vg_resolve_bound_expr_target(g, be); ok_st && (src_sp.pin_type == .String || src_sp.pin_type == .Asset) {
				src_is_cstr = src_sp.custom_type_name != "string"
			}
			if src_is_cstr && !dst_wants_cstr {
				return fmt.tprintf("string(%s)", be)
			}
			if !src_is_cstr && dst_wants_cstr {
				if is_persistent_cstr {
					return fmt.tprintf("hot.intern_cstr(%s)", be)
				}
				return fmt.tprintf("fmt.ctprintf(\"%%s\", %s)", be)
			}
		}
		if engine.vg_pin_container_kind(p) == .Single && p.pin_type == .Vec3 && p.custom_type_name == "[3]u8" && strings.has_prefix(be, "st.") {
			if vi_c := engine.vg_find_var_index(g, be[3:]); vi_c >= 0 {
				vc := g.variables[vi_c]
				if vc.pin_type == .Vec4 {
					return fmt.tprintf("hot.vec3_to_rgb_u8((%s).rgb)", be)
				} else if vc.pin_type == .Vec3 && vc.custom_type_name != "[3]u8" {
					return fmt.tprintf("hot.vec3_to_rgb_u8(%s)", be)
				}
			}
		}
		// Cross-width numeric/scalar & distinct bit_field Quick-Bind cast (`st.count: i32`, `st.bf.flag: b8`, `st.bf.n: u16le`).
		if p.pass_mode != .By_Reference && engine.vg_pin_container_kind(p) == .Single {
			if _, _, _, src_p, ok_bt := engine.vg_resolve_bound_expr_target(g, be); ok_bt {
				need_bf_cast := (_is_distinct_bf_scalar_type(src_p.custom_type_name) || _is_distinct_bf_scalar_type(p.custom_type_name)) &&
				                src_p.custom_type_name != p.custom_type_name
				if engine.vg_pin_container_kind(src_p) == .Single && (src_p.pin_type != p.pin_type || need_bf_cast) {
					return _v2_emit_autocast_expr(g, be, src_p, p)
				}
			} else if dst.owner_proc != "" {
				if entry := engine.vg_find_custom_proc_node(g, dst.owner_proc); entry != nil {
					for oi in 2 ..< len(entry.outputs) {
						ep := entry.outputs[oi]
						need_bf_cast := (_is_distinct_bf_scalar_type(ep.custom_type_name) || _is_distinct_bf_scalar_type(p.custom_type_name)) &&
						                ep.custom_type_name != p.custom_type_name
						if ep.name == be && engine.vg_pin_container_kind(ep) == .Single && (ep.pin_type != p.pin_type || need_bf_cast) {
							return _v2_emit_autocast_expr(g, be, ep, p)
						}
					}
				}
			}
		}
		return be
	}
	if p.pass_mode == .By_Reference {
		return "nil"
	}
	if engine.vg_pin_container_kind(p) != .Single {
		if dst.kind == .Set_Variable {
			if vi_d := engine.vg_find_var_index(g, dst.var_name); vi_d >= 0 {
				vck_d := engine.vg_resolve_container_kind(g.variables[vi_d])
				if vck_d == .Slice || vck_d == .Dynamic_Array do return "nil"
				return fmt.tprintf("%s{{}}", engine.vg_var_odin_type_ex(g, g.variables[vi_d], context.temp_allocator))
			}
		}
		return _emit_pin_default_expr(p, g)
	}
	#partial switch p.pin_type {
	case .Float:  return fmt.tprintf("%g", _finite_f32(p.default_f32))
	case .F64:    return fmt.tprintf("f64(%g)", _finite_f64(p.default_f64 != 0 ? p.default_f64 : f64(p.default_f32)))
	case .Int:    return fmt.tprintf("%d", p.default_int)
	case .Int64:  return fmt.tprintf("%d", p.default_i64)
	case .U8, .U16, .U32, .U64:
		uv := p.default_u64 != 0 ? p.default_u64 : u64(max(p.default_int, 0))
		return fmt.tprintf("%d", uv)
	case .Bool:   return p.default_bool ? "true" : "false"
	case .String, .Asset:
		if p.custom_type_name == "cstring" || (dst.kind == .Set_Variable && _v2_var_is_cstring(g, dst.var_name)) {
			return fmt.tprintf("cstring(%q)", p.default_str)
		}
		return fmt.tprintf("%q", p.default_str)
	case .Entity: return "self"
	case .Vec2:   return fmt.tprintf("[2]f32{{%g, %g}}", _finite_f32(p.default_vec2.x), _finite_f32(p.default_vec2.y))
	case .Vec3:
		if p.custom_type_name == "[3]u8" {
			rgb := engine.vg_vec3_to_rgb_u8(p.default_vec3)
			return fmt.tprintf("[3]u8{{%d, %d, %d}}", rgb[0], rgb[1], rgb[2])
		}
		return fmt.tprintf("[3]f32{{%g, %g, %g}}", _finite_f32(p.default_vec3.x), _finite_f32(p.default_vec3.y), _finite_f32(p.default_vec3.z))
	case .Vec4:   return fmt.tprintf("[4]f32{{%g, %g, %g, %g}}", _finite_f32(p.default_vec4.x), _finite_f32(p.default_vec4.y), _finite_f32(p.default_vec4.z), _finite_f32(p.default_vec4.w))
	case .Enum_U8:
		if v_raw, _, ok_ev := engine.vg_enum_variant_name_for_value(g, p.custom_type_name, p.enum_variants, p.default_u64, p.default_int); ok_ev && v_raw != "" {
			if p.custom_type_name != "" && engine.vg_find_enum_decl(g, p.custom_type_name) != nil {
				return fmt.tprintf("%s.%s", sanitize_odin_ident(p.custom_type_name, context.temp_allocator), sanitize_odin_ident(v_raw, context.temp_allocator))
			}
			return fmt.tprintf(".%s", sanitize_odin_ident(v_raw, context.temp_allocator))
		}
	}
	return _emit_pin_default_expr(p, g)
}

@(private = "file")
_v2_delay_cont_name :: proc(n: ^engine.VG_Node, sym_prefix: string, allocator := context.temp_allocator) -> string {
	if n == nil do return ""
	if n.hot_proc_target != "" {
		return sanitize_odin_ident(n.hot_proc_target, allocator)
	}
	if n.lifted_delay_proc != "" {
		return sanitize_odin_ident(n.lifted_delay_proc, allocator)
	}
	if sym_prefix != "" {
		return fmt.aprintf("%s_after_delay_%d", sym_prefix, n.uid, allocator = allocator)
	}
	return fmt.aprintf("after_delay_%d", n.uid, allocator = allocator)
}

// Returns true iff `body_uid` reaches an enabled `.Break_Loop` nested inside a `.Switch_Value`
// belonging to THIS loop (stopping at nested `.For_Loop` bodies so inner loops get their own labels).
@(private = "file")
_v2_loop_needs_break_label :: proc(g: ^engine.Visual_Graph, body_uid: int) -> bool {
	if g == nil || body_uid <= 0 do return false
	_Node_State :: struct { uid: int, in_sw: bool }
	seen := make(map[u64]bool, 16, context.temp_allocator)
	q := make([dynamic]_Node_State, 0, 16, context.temp_allocator)
	append(&q, _Node_State{uid = body_uid, in_sw = false})
	for qi := 0; qi < len(q); qi += 1 {
		cur := q[qi]
		k := (u64(u32(cur.uid)) << 1) | (cur.in_sw ? 1 : 0)
		if seen[k] do continue
		seen[k] = true
		n := engine.vg_find_node(g, cur.uid)
		if n == nil do continue
		if !n.enabled {
			pass_pin := engine.vg_muted_passthrough_exec_pin(n.kind)
			if pass_pin >= 0 {
				for w in g.wires do if w.from_uid == n.uid && w.from_pin == pass_pin {
					append(&q, _Node_State{uid = w.to_uid, in_sw = cur.in_sw})
				}
			}
			continue
		}
		if n.kind == .Break_Loop && cur.in_sw do return true
		next_sw := cur.in_sw || (n.kind == .Switch_Value)
		for w in g.wires {
			if w.from_uid != n.uid do continue
			if w.from_pin < 0 || w.from_pin >= len(n.outputs) do continue
			if n.outputs[w.from_pin].pin_type != .Exec do continue
			// Do not enter a nested `For_Loop`'s body (pin 0); DO follow its `Completed` continuation (pin 2)!
			if n.kind == .For_Loop && w.from_pin == 0 do continue
			append(&q, _Node_State{uid = w.to_uid, in_sw = next_sw})
		}
	}
	return false
}

// Predeclares exec-node outputs produced inside `src_reach` and consumed by `dst_reach` (or `outer_reach`)
// so both `.Sequence` arms and `.For_Loop` bodies share one hoisted declaration path.
@(private = "file")
_v2_predeclare_cross_scope_outs :: proc(
	b:        ^strings.Builder,
	g:        ^engine.Visual_Graph,
	src_reach: ^map[int]bool,
	dst_reach: ^map[int]bool,
	indent:   string,
	pre_map:  ^map[u64]bool,
) {
	if g == nil || src_reach == nil || dst_reach == nil || pre_map == nil do return
	for w in g.wires {
		if !(w.from_uid in src_reach^) do continue
		if !dst_reach^[w.to_uid] do continue
		dst_n := engine.vg_find_node(g, w.to_uid)
		if dst_n == nil || !dst_n.enabled do continue
		src_n := engine.vg_find_node(g, w.from_uid)
		if src_n == nil || !src_n.enabled || w.from_pin < 0 || w.from_pin >= len(src_n.outputs) do continue
		out_p := w.from_pin
		if src_n.outputs[out_p].split_parent_name != "" {
			pn := src_n.outputs[out_p].split_parent_name
			for cand_p, ci in src_n.outputs {
				if cand_p.name == pn { out_p = ci; break }
			}
		}
		okey := _v2_out_key(src_n.uid, out_p)
		if pre_map^[okey] do continue
		vnm, vty, vok := _v2_exec_out_var_and_type(g, src_n, out_p, context.temp_allocator)
		if !vok || vnm == "" || vty == "" do continue
		pre_map^[okey] = true
		if src_n.kind == .For_Loop && src_n.for_mode == .For_In_Ref && out_p == 3 && _v2_active_hoisted_ref_loops != nil {
			_v2_active_hoisted_ref_loops^[src_n.uid] = true
		}
		fmt.sbprintf(b, "%s%s: %s\n", indent, vnm, vty)
	}
}

@(private = "file")
_v2_emit_clean_exec_chain :: proc(
	b:                    ^strings.Builder,
	g:                    ^engine.Visual_Graph,
	start_uid:            int,
	indent:               string,
	visited:              ^map[int]bool,
	depth:                int,
	proc_needs_self:      map[string]bool = nil,
	parent_hoisted:       ^map[int]bool = nil,
	outer_reach:          ^map[int]bool = nil,
	predeclared_outs:     ^map[u64]bool = nil,
	loop_label:           string = "",
	in_switch:            bool = false,
	sym_prefix:           string = "",
	has_dt:               bool = false,
	emitted_async_delays: ^map[int]bool = nil,
) {
	if start_uid <= 0 || depth > 24 do return
	// Track nodes pushed in THIS chain invocation and unmark on unwind so cycles still break
	// safely while sibling branches in `Branch_If` / `Switch_Int` / `Sequence` can converge
	// onto a shared tail node (diamond CFG) without dropping the second path!
	chain_stack := make([dynamic]int, 0, 16, context.temp_allocator)
	hoisted_pure := make(map[int]bool, (parent_hoisted != nil ? len(parent_hoisted^) : 0) + 8, context.temp_allocator)
	if parent_hoisted != nil {
		for k, v in parent_hoisted^ do hoisted_pure[k] = v
	}
	scope_reach := _v2_collect_reachable_uids(g, start_uid, "", context.temp_allocator, stop_at_async_delay = !has_dt)
	if outer_reach != nil {
		for k, v in outer_reach^ {
			if v do scope_reach[k] = true
		}
	}
	defer {
		for pushed_uid in chain_stack {
			delete_key(visited, pushed_uid)
		}
	}
	cur_uid := start_uid
	for cur_uid > 0 {
		if cur_uid in visited^ do break
		visited^[cur_uid] = true
		append(&chain_stack, cur_uid)
		n := engine.vg_find_node(g, cur_uid)
		if n == nil do break

		next_uid := 0
		for w in g.wires do if w.from_uid == n.uid && w.from_pin == 0 { next_uid = w.to_uid; break }
		if !n.enabled {
			// Muted / bypassed mid-chain node using the single engine passthrough rule
			// (For_Loop -> pin 2 Completed, Delay_Timer -> pin 1 Completed, Branch_If/Switch_Value -> stop).
			pass_pin := engine.vg_muted_passthrough_exec_pin(n.kind)
			if pass_pin < 0 {
				return
			}
			pass_uid := 0
			for w in g.wires do if w.from_uid == n.uid && w.from_pin == pass_pin { pass_uid = w.to_uid; break }
			cur_uid = pass_uid
			continue
		}

		is_cond_loop := n.kind == .For_Loop && n.for_mode == .Condition
		if !is_cond_loop {
			_v2_hoist_multi_ret_pure_deps(b, g, n, indent, &hoisted_pure, 0, &scope_reach, predeclared_outs)
		}

		#partial switch n.kind {
		case .Reroute_Knot:
			// Transparent exec wire pass-through (`cur_uid = next_uid` below).
		case .Set_Variable:
			rhs := _v2_clean_input_expr(g, n, 1, 0)
			if dot := strings.index_byte(n.var_name, '.'); dot > 0 && dot + 1 < len(n.var_name) {
				lhs_p := sanitize_odin_ident(n.var_name[:dot], context.temp_allocator)
				fld_p := sanitize_odin_ident(n.var_name[dot + 1:], context.temp_allocator)
				fmt.sbprintf(b, "%s%s.%s = %s\n", indent, lhs_p, fld_p, rhs)
				if _v2_output_is_wired(g, n.uid, 1, &scope_reach) {
					fmt.sbprintf(b, "%sres_%d_1 %s %s.%s\n", indent, n.uid, _v2_out_op(predeclared_outs, n.uid, 1), lhs_p, fld_p)
				}
				break
			}
			vn := sanitize_odin_ident(n.var_name, context.temp_allocator)
			if vi := engine.vg_find_var_index(g, n.var_name); vi >= 0 && engine.vg_resolve_container_kind(g.variables[vi]) == .Slice {
				src_is_make_arr := strings.has_prefix(strings.trim_space(rhs), "[]")
				if !src_is_make_arr {
					for w in g.wires {
						if w.to_uid == n.uid && w.to_pin == 1 {
							if sn := engine.vg_find_node(g, w.from_uid); sn != nil && sn.kind == .Make_Array {
								src_is_make_arr = true
							}
							break
						}
					}
				}
				if src_is_make_arr {
					rhs = fmt.tprintf("hot.persist_slice(\"__slice_%s\", %s)", vn, rhs)
				}
			}
			fmt.sbprintf(b, "%sst.%s = %s\n", indent, vn, rhs)
			if _v2_output_is_wired(g, n.uid, 1, &scope_reach) {
				fmt.sbprintf(b, "%sres_%d_1 %s st.%s\n", indent, n.uid, _v2_out_op(predeclared_outs, n.uid, 1), vn)
			}

		case .Branch_If:
			cond := _v2_clean_input_expr(g, n, 1, 0)
			t_uid, f_uid := 0, 0
			for w in g.wires {
				if w.from_uid == n.uid && w.from_pin == 0 do t_uid = w.to_uid
				if w.from_uid == n.uid && w.from_pin == 1 do f_uid = w.to_uid
			}
			sub_ind := strings.concatenate({indent, "\t"}, context.temp_allocator)
			fmt.sbprintf(b, "%sif %s {{\n", indent, cond)
			_v2_emit_clean_exec_chain(b, g, t_uid, sub_ind, visited, depth + 1, proc_needs_self, &hoisted_pure, outer_reach, predeclared_outs, loop_label, in_switch, sym_prefix, has_dt, emitted_async_delays)
			if f_uid > 0 {
				fmt.sbprintf(b, "%s}} else {{\n", indent)
				_v2_emit_clean_exec_chain(b, g, f_uid, sub_ind, visited, depth + 1, proc_needs_self, &hoisted_pure, outer_reach, predeclared_outs, loop_label, in_switch, sym_prefix, has_dt, emitted_async_delays)
			}
			fmt.sbprintf(b, "%s}}\n", indent)
			return

		case .For_Loop:
			body_uid, done_uid := 0, 0
			for w in g.wires {
				if w.from_uid != n.uid do continue
				switch w.from_pin {
				case 0: body_uid = w.to_uid
				case 2: done_uid = w.to_uid
				}
			}
			body_reach := _v2_collect_reachable_uids(g, body_uid, "", context.temp_allocator)
			done_reach := _v2_collect_reachable_uids(g, done_uid, "", context.temp_allocator)
			if outer_reach != nil {
				for k, v in outer_reach^ {
					if v do done_reach[k] = true
				}
			}
			loop_pre := make(map[u64]bool, (predeclared_outs != nil ? len(predeclared_outs^) : 0) + 4, context.temp_allocator)
			if predeclared_outs != nil {
				for k, v in predeclared_outs^ do if v do loop_pre[k] = true
			}
			_v2_predeclare_cross_scope_outs(b, g, &body_reach, &done_reach, indent, &loop_pre)

			idx_pre      := _v2_out_is_predeclared(&loop_pre, n.uid, 1)
			elem_pre     := _v2_out_is_predeclared(&loop_pre, n.uid, 3)
			idx_in_body  := body_uid > 0 && _v2_output_is_wired(g, n.uid, 1, &body_reach)
			idx_in_done  := idx_pre || _v2_output_is_wired(g, n.uid, 1, &done_reach)
			elem_in_body := body_uid > 0 && _v2_output_is_wired(g, n.uid, 3, &body_reach)
			elem_in_done := elem_pre || _v2_output_is_wired(g, n.uid, 3, &done_reach)
			elem_in_delay := false
			if _v2_active_delay_caps != nil {
				for cap_e in _v2_active_delay_caps.all_caps {
					if cap_e.uid == n.uid && cap_e.pin == 3 {
						elem_in_delay = true
						break
					}
				}
			}
			elem_hoist   := elem_in_done || elem_in_delay
			idx_used     := idx_in_body || idx_in_done
			elem_used    := elem_in_body || elem_hoist
			sub_ind := strings.concatenate({indent, "\t"}, context.temp_allocator)
			rev_p := n.loop_reverse ? "#reverse " : ""
			inner_loop_lbl := _v2_loop_needs_break_label(g, body_uid) ? fmt.tprintf("loop_%d", n.uid) : ""
			lbl_p := inner_loop_lbl != "" ? fmt.tprintf("%s: ", inner_loop_lbl) : ""
			body_hoisted := &hoisted_pure
			cond_hoisted: map[int]bool
			if idx_in_done && !idx_pre {
				fmt.sbprintf(b, "%si_%d: int\n", indent, n.uid)
			}
			if elem_hoist && (n.for_mode == .For_In_Value || n.for_mode == .For_In_Ref) {
				if n.for_mode == .For_In_Ref && _v2_active_hoisted_ref_loops != nil {
					_v2_active_hoisted_ref_loops^[n.uid] = true
				}
				if !elem_pre {
					et := _v2_for_loop_elem_odin_type(g, n, context.temp_allocator)
					if n.for_mode == .For_In_Ref {
						fmt.sbprintf(b, "%selem_%d: ^%s\n", indent, n.uid, et)
					} else {
						fmt.sbprintf(b, "%selem_%d: %s\n", indent, n.uid, et)
					}
				}
			}
			skip_empty_for_in := false
			switch n.for_mode {
			case .Condition:
				cond_hoisted = make(map[int]bool, len(hoisted_pure) + 4, context.temp_allocator)
				for k, v in hoisted_pure do cond_hoisted[k] = v
				cond_b := strings.builder_make(0, 64, context.temp_allocator)
				_v2_hoist_multi_ret_pure_deps(&cond_b, g, n, sub_ind, &cond_hoisted, 0, &scope_reach, &loop_pre)
				cond := _v2_clean_input_expr(g, n, 1, 0)
				if strings.builder_len(cond_b) > 0 {
					if idx_in_done {
						fmt.sbprintf(b, "%si_%d = 0\n%s%sfor ; ; i_%d += 1 {{\n", indent, n.uid, indent, lbl_p, n.uid)
					} else if idx_used {
						fmt.sbprintf(b, "%s%sfor i_%d := 0; ; i_%d += 1 {{\n", indent, lbl_p, n.uid, n.uid)
					} else {
						fmt.sbprintf(b, "%s%sfor {{\n", indent, lbl_p)
					}
					strings.write_string(b, strings.to_string(cond_b))
					fmt.sbprintf(b, "%sif !(%s) {{ break }}\n", sub_ind, cond)
					body_hoisted = &cond_hoisted
				} else if idx_in_done {
					fmt.sbprintf(b, "%si_%d = 0\n%s%sfor ; %s; i_%d += 1 {{\n", indent, n.uid, indent, lbl_p, cond, n.uid)
				} else if idx_used {
					fmt.sbprintf(b, "%s%sfor i_%d := 0; %s; i_%d += 1 {{\n", indent, lbl_p, n.uid, cond, n.uid)
				} else {
					fmt.sbprintf(b, "%s%sfor %s {{\n", indent, lbl_p, cond)
				}
			case .For_In_Value, .For_In_Ref:
				col := ""
				if n.target_var_or_type != "" {
					svn := sanitize_odin_ident(n.target_var_or_type, context.temp_allocator)
					vi := engine.vg_find_var_index(g, n.target_var_or_type)
					if vi >= 0 && engine.vg_resolve_container_kind(g.variables[vi]) == .Bounded_Array {
						col = fmt.tprintf("st.%s.data[:st.%s.count]", svn, svn)
					} else {
						col = fmt.tprintf("st.%s", svn)
					}
				} else if _v2_input_is_wired_or_bound(g, n, 1) {
					col = _v2_clean_input_expr(g, n, 1, 0)
				} else {
					fmt.sbprintf(b, "%s// For_Loop #%d: no collection bound\n", indent, n.uid)
					skip_empty_for_in = true
				}
				if !skip_empty_for_in {
					ref_p := n.for_mode == .For_In_Ref ? "&" : ""
					el_v := "_"
					if elem_hoist {
						el_v = fmt.tprintf("%s_le_%d", ref_p, n.uid)
					} else if elem_used {
						el_v = fmt.tprintf("%selem_%d", ref_p, n.uid)
					}
					if idx_in_done {
						fmt.sbprintf(b, "%s%s%sfor %s, _li_%d in %s {{\n", indent, lbl_p, rev_p, el_v, n.uid, col)
						fmt.sbprintf(b, "%si_%d = _li_%d\n", sub_ind, n.uid, n.uid)
					} else if idx_used {
						fmt.sbprintf(b, "%s%s%sfor %s, i_%d in %s {{\n", indent, lbl_p, rev_p, el_v, n.uid, col)
					} else {
						fmt.sbprintf(b, "%s%s%sfor %s in %s {{\n", indent, lbl_p, rev_p, el_v, col)
					}
					if elem_hoist {
						if n.for_mode == .For_In_Ref {
							fmt.sbprintf(b, "%selem_%d = &_le_%d\n", sub_ind, n.uid, n.uid)
						} else {
							fmt.sbprintf(b, "%selem_%d = _le_%d\n", sub_ind, n.uid, n.uid)
						}
					}
				}
			case .Range_Inclusive, .Range_Half_Open:
				lo := _v2_clean_input_expr(g, n, 1, 0)
				hi := _v2_clean_input_expr(g, n, 2, 0)
				op := n.for_mode == .Range_Half_Open ? "..<" : "..="
				if idx_in_done {
					fmt.sbprintf(b, "%s%s%sfor _li_%d in %s %s %s {{\n", indent, lbl_p, rev_p, n.uid, lo, op, hi)
					fmt.sbprintf(b, "%si_%d = int(_li_%d)\n", sub_ind, n.uid, n.uid)
				} else if idx_used {
					fmt.sbprintf(b, "%s%s%sfor i_%d in %s %s %s {{\n", indent, lbl_p, rev_p, n.uid, lo, op, hi)
				} else {
					fmt.sbprintf(b, "%s%s%sfor _ in %s %s %s {{\n", indent, lbl_p, rev_p, lo, op, hi)
				}
			}
			if !skip_empty_for_in {
				_v2_emit_clean_exec_chain(b, g, body_uid, sub_ind, visited, depth + 1, proc_needs_self, body_hoisted, &done_reach, &loop_pre, inner_loop_lbl, false, sym_prefix, has_dt, emitted_async_delays)
				fmt.sbprintf(b, "%s}}\n", indent)
			}
			cur_uid = done_uid
			continue

		case .Break_Loop:
			if in_switch && loop_label != "" {
				fmt.sbprintf(b, "%sbreak %s\n", indent, loop_label)
			} else {
				fmt.sbprintf(b, "%sbreak\n", indent)
			}
			return

		case .Continue_Loop:
			fmt.sbprintf(b, "%scontinue\n", indent)
			return

		case .Switch_Value:
			sel_expr := _v2_clean_input_expr(g, n, 1, 0)
			is_enum := len(n.inputs) > 1 && n.inputs[1].pin_type == .Enum_U8
			sub_ind := strings.concatenate({indent, "\t"}, context.temp_allocator)
			fmt.sbprintf(b, "%s%sswitch %s {{\n", indent, is_enum ? "#partial " : "", sel_expr)
			for op, oi in n.outputs {
				tgt_u := 0
				for w in g.wires do if w.from_uid == n.uid && w.from_pin == oi { tgt_u = w.to_uid; break }
				if tgt_u <= 0 do continue
				if op.name == "Default" || oi == len(n.outputs) - 1 {
					fmt.sbprintf(b, "%scase:\n", indent)
				} else if is_enum {
					fmt.sbprintf(b, "%scase .%s:\n", indent, sanitize_odin_ident(op.name, context.temp_allocator))
				} else {
					fmt.sbprintf(b, "%scase %d:\n", indent, oi)
				}
				_v2_emit_clean_exec_chain(b, g, tgt_u, sub_ind, visited, depth + 1, proc_needs_self, &hoisted_pure, outer_reach, predeclared_outs, loop_label, true, sym_prefix, has_dt, emitted_async_delays)
			}
			fmt.sbprintf(b, "%s}}\n", indent)
			return

		case .Sequence:
			// Scope each arm in its own lexical block when >= 2 arms are wired so shared pure hoists
			// or converging diamond exec nodes NEVER redeclare `res_<uid>_<pin>` / `frame_<uid>` in one scope!
			// Any output produced in arm `k` and consumed by a later arm `j > k` (or outer continuation)
			// is hoisted BEFORE the arm blocks and assigned (`=`) inside arm `k`.
			wired_arms := make([dynamic]int, 0, len(n.outputs), context.temp_allocator)
			for oi in 0 ..< len(n.outputs) {
				for w in g.wires do if w.from_uid == n.uid && w.from_pin == oi { append(&wired_arms, w.to_uid); break }
			}
			if len(wired_arms) == 1 {
				_v2_emit_clean_exec_chain(b, g, wired_arms[0], indent, visited, depth + 1, proc_needs_self, &hoisted_pure, outer_reach, predeclared_outs, loop_label, in_switch, sym_prefix, has_dt, emitted_async_delays)
			} else if len(wired_arms) >= 2 {
				arm_reaches := make([]map[int]bool, len(wired_arms), context.temp_allocator)
				for sub_u, ai in wired_arms {
					arm_reaches[ai] = _v2_collect_reachable_uids(g, sub_u, "", context.temp_allocator)
				}
				seq_pre := make(map[u64]bool, (predeclared_outs != nil ? len(predeclared_outs^) : 0) + 4, context.temp_allocator)
				if predeclared_outs != nil {
					for k, v in predeclared_outs^ do if v do seq_pre[k] = true
				}
				later_reaches := make([]map[int]bool, len(wired_arms), context.temp_allocator)
				for ai in 0 ..< len(wired_arms) {
					lr := make(map[int]bool, 8, context.temp_allocator)
					if outer_reach != nil {
						for k, v in outer_reach^ do if v do lr[k] = true
					}
					for aj in ai + 1 ..< len(wired_arms) {
						for k, v in arm_reaches[aj] do if v do lr[k] = true
					}
					later_reaches[ai] = lr
					_v2_predeclare_cross_scope_outs(b, g, &arm_reaches[ai], &later_reaches[ai], indent, &seq_pre)
				}
				sub_ind := strings.concatenate({indent, "\t"}, context.temp_allocator)
				for sub_u, ai in wired_arms {
					fmt.sbprintf(b, "%s{{\n", indent)
					_v2_emit_clean_exec_chain(b, g, sub_u, sub_ind, visited, depth + 1, proc_needs_self, &hoisted_pure, &later_reaches[ai], &seq_pre, loop_label, in_switch, sym_prefix, has_dt, emitted_async_delays)
					fmt.sbprintf(b, "%s}}\n", indent)
				}
			}
			return

		case .Odin_Function_Node:
			if engine.vg_is_inline_odin_stmt_node(n) {
				for ln in strings.split_lines(n.odin_body, context.temp_allocator) {
					tr := strings.trim_suffix(ln, "\r")
					if len(strings.trim_space(tr)) > 0 {
						fmt.sbprintf(b, "%s%s\n", indent, tr)
					}
				}
			} else {
				call_s := _v2_format_odin_fn_call_expr(g, n, 0)
				_v2_emit_multi_call_bind(b, g, n, call_s, indent, &scope_reach, predeclared_outs, true)
			}

		case .Print_String:
			msg := _v2_clean_input_expr(g, n, 1, 0)
			def_col := [3]u8{51, 219, 255}
			has_non_default := false
			for w in g.wires {
				if w.to_uid == n.uid && w.to_pin >= 2 && w.to_pin <= 5 {
					has_non_default = true
					break
				}
			}
			if !has_non_default {
				for pi in 2 ..= 5 {
					if pi < len(n.inputs) && n.inputs[pi].bound_expr != "" {
						has_non_default = true
						break
					}
				}
			}
			if !has_non_default {
				if len(n.inputs) > 2 && !n.inputs[2].default_bool do has_non_default = true
				if len(n.inputs) > 3 && !n.inputs[3].default_bool do has_non_default = true
				if len(n.inputs) > 4 && abs(n.inputs[4].default_f32 - 3.0) > 1e-4 do has_non_default = true
				if len(n.inputs) > 5 {
					c_u8 := engine.vg_vec3_to_rgb_u8(n.inputs[5].default_vec3)
					if c_u8 != def_col {
						has_non_default = true
					}
				}
			}
			if has_non_default {
				scr_e := _v2_clean_input_expr(g, n, 2, 0)
				log_e := _v2_clean_input_expr(g, n, 3, 0)
				dur_e := _v2_clean_input_expr(g, n, 4, 0)
				col_e := _v2_clean_input_expr(g, n, 5, 0)
				fmt.sbprintf(b, "%shot.print(%s, %s, %s, f32(%s), %s)\n", indent, msg, scr_e, log_e, dur_e, col_e)
			} else {
				fmt.sbprintf(b, "%shot.print(%s)\n", indent, msg)
			}

		case .Print_String_3D:
			txt_e := _v2_clean_input_expr(g, n, 1, 0)
			pos_e := _v2_clean_input_expr(g, n, 2, 0)
			scr_e := _v2_clean_input_expr(g, n, 3, 0)
			log_e := _v2_clean_input_expr(g, n, 4, 0)
			dur_e := _v2_clean_input_expr(g, n, 5, 0)
			col_e := _v2_clean_input_expr(g, n, 6, 0)
			fsc_e := _v2_clean_input_expr(g, n, 7, 0)
			fmt.sbprintf(b, "%shot.print_3d(%s, %s, %s, %s, f32(%s), %s, f32(%s))\n", indent, txt_e, pos_e, scr_e, log_e, dur_e, col_e, fsc_e)

		case .Set_Transform_Pos:
			pos_e := _v2_clean_input_expr(g, n, 1, 0)
			fmt.sbprintf(b, "%shot.set_pos(self, %s)\n", indent, pos_e)

		case .Set_Transform_Euler:
			tgt_e   := _v2_clean_input_expr(g, n, 1, 0)
			pitch_e := _v2_clean_input_expr(g, n, 2, 0)
			yaw_e   := _v2_clean_input_expr(g, n, 3, 0)
			roll_e  := _v2_clean_input_expr(g, n, 4, 0)
			fmt.sbprintf(b, "%shot.set_local_euler(%s, [3]f32{{%s, %s, %s}})\n", indent, tgt_e, pitch_e, yaw_e, roll_e)

		case .Physics_Add_Impulse:
			tgt_e := _v2_clean_input_expr(g, n, 1, 0)
			imp_e := _v2_clean_input_expr(g, n, 2, 0)
			vc_e  := _v2_clean_input_expr(g, n, 3, 0)
			fmt.sbprintf(b, "%sphys.add_impulse(%s, %s, %s)\n", indent, tgt_e, imp_e, vc_e)

		case .Bind_Input_Action:
			tsym := _v2_resolve_clean_delegate_name(g, n, 1)
			if tsym != "" && n.action_name != "" {
				fmt.sbprintf(b, "%s_ = hot.bind_action(self, %q, %q, .%v, %d, %v)\n", indent, n.action_name, tsym, n.trigger_edge, n.input_priority, n.consume_input)
			}

		case .Bind_Input_Batch:
			arr_e := _v2_clean_input_expr(g, n, 1, 0)
			if _v2_output_is_wired(g, n.uid, 1, &scope_reach) {
				fmt.sbprintf(b, "%sbound_%d %s i32(hot.bind_inputs(self, %s))\n", indent, n.uid, _v2_out_op(predeclared_outs, n.uid, 1), arr_e)
			} else {
				fmt.sbprintf(b, "%s_ = hot.bind_inputs(self, %s)\n", indent, arr_e)
			}

		case .Unbind_Input_Action:
			if n.action_name != "" {
				fmt.sbprintf(b, "%shot.unbind_action(self, %q)\n", indent, n.action_name)
			}

		case .Bind_Input_Vector:
			tsym := _v2_resolve_clean_delegate_name(g, n, 1)
			if tsym != "" {
				prio := u8(clamp(n.input_priority, 0, engine.HOT_INPUT_MAX_PRIORITY))
				passthrough := !n.consume_input
				fn_nm := n.is_look_vector ? "bind_look" : "bind_move"
				if passthrough {
					fmt.sbprintf(b, "%s_ = hot.%s(self, %q, %d, 0, true)\n", indent, fn_nm, tsym, prio)
				} else {
					fmt.sbprintf(b, "%s_ = hot.%s(self, %q, %d)\n", indent, fn_nm, tsym, prio)
				}
			}

		case .Unbind_Input_Vector:
			fmt.sbprintf(b, "%shot.unbind_vector(self, %v)\n", indent, n.is_look_vector)

		case .Bind_Debug_Key:
			tsym := _v2_resolve_clean_delegate_name(g, n, 1)
			if tsym != "" {
				fmt.sbprintf(b, "%s_ = hot.bind_debug_key(self, %d, %q, .%v)\n", indent, n.debug_key_code, tsym, n.trigger_edge)
			}

		case .Unbind_Debug_Key:
			fmt.sbprintf(b, "%shot.unbind_debug_key(self, %d)\n", indent, n.debug_key_code)

		case .Unbind_All_Inputs:
			fmt.sbprintf(b, "%shot.unbind_all(self)\n", indent)

		case .Delegate_Bind:
			tsym := _v2_resolve_clean_delegate_name(g, n, 1)
			if tsym != "" && n.delegate_name != "" {
				fmt.sbprintf(b, "%shot.bind_delegate(self, %q, %q)\n", indent, n.delegate_name, tsym)
			}

		case .Delegate_Unbind:
			if n.delegate_name != "" {
				fmt.sbprintf(b, "%shot.unbind_delegate(self, %q)\n", indent, n.delegate_name)
			}

		case .Delegate_Broadcast:
			if n.delegate_name != "" {
				pay_e := _v2_clean_input_expr(g, n, 1, 0)
				fmt.sbprintf(b, "%shot.broadcast_delegate(self, %q, f32(%s))\n", indent, n.delegate_name, pay_e)
			}

		case .Emit_Gameplay_Event:
			tag_e := len(n.inputs) > 1 ? _v2_clean_input_expr(g, n, 1, 0) : fmt.tprintf("%q", n.action_name)
			// Unwired Target pin broadcasts to all matching listeners (`hot.Hot_Entity{}`), never self!
			tgt_e := (len(n.inputs) > 2 && _v2_input_is_wired_or_bound(g, n, 2)) ? _v2_clean_input_expr(g, n, 2, 0) : "hot.Hot_Entity{}"
			vec_e := len(n.inputs) > 3 ? _v2_clean_input_expr(g, n, 3, 0) : "{}"
			flg_e := len(n.inputs) > 4 ? _v2_clean_input_expr(g, n, 4, 0) : "0"
			if _v2_output_is_wired(g, n.uid, 1, &scope_reach) {
				fmt.sbprintf(b, "%sres_%d_1 %s hot.emit_event(%s, self, %s, %s, u32(%s))\n", indent, n.uid, _v2_out_op(predeclared_outs, n.uid, 1), tag_e, tgt_e, vec_e, flg_e)
			} else {
				fmt.sbprintf(b, "%s_ = hot.emit_event(%s, self, %s, %s, u32(%s))\n", indent, tag_e, tgt_e, vec_e, flg_e)
			}

		case .Rig_Set_Control:
			tgt_e := _v2_rig_target_enum_lit(g, n, 1)
			pos_e := len(n.inputs) > 2 ? _v2_clean_input_expr(g, n, 2, 0) : "[3]f32{}"
			rot_e := len(n.inputs) > 3 ? _v2_clean_input_expr(g, n, 3, 0) : "[4]f32{0, 0, 0, 1}"
			wt_e  := len(n.inputs) > 4 ? _v2_clean_input_expr(g, n, 4, 0) : (int(n.math_op) == 2 ? "0.0" : "1.0")
			switch int(n.math_op) {
			case 1:
				fmt.sbprintf(b, "%smotion.rig_add_control_offset(frame, %s, %s, %s, f32(%s))\n", indent, tgt_e, pos_e, rot_e, wt_e)
			case 2:
				fmt.sbprintf(b, "%smotion.rig_set_control_scalar(frame, %s, f32(%s))\n", indent, tgt_e, wt_e)
			case:
				fmt.sbprintf(b, "%smotion.rig_set_control(frame, %s, %s, %s, f32(%s))\n", indent, tgt_e, pos_e, rot_e, wt_e)
			}

		case .Proc_Return:
			ret_b := strings.builder_make(0, 64, context.temp_allocator)
			r_cnt := 0
			for pi in 0 ..< len(n.inputs) {
				if n.inputs[pi].pin_type == .Exec || n.inputs[pi].split_parent_name != "" do continue
				if r_cnt > 0 do strings.write_string(&ret_b, ", ")
				strings.write_string(&ret_b, _v2_clean_input_expr(g, n, pi, 0))
				r_cnt += 1
			}
			if r_cnt > 0 {
				fmt.sbprintf(b, "%sreturn %s\n", indent, strings.to_string(ret_b))
			} else {
				fmt.sbprintf(b, "%sreturn\n", indent)
			}
			break

		case .Call_Blueprint_Proc:
			pnm := sanitize_odin_ident(n.hot_proc_target != "" ? n.hot_proc_target : "On_Action", context.temp_allocator)
			if pnm != "" {
				call_s := _v2_format_bp_proc_call_expr(g, n, 0)
				_v2_emit_multi_call_bind(b, g, n, call_s, indent, &scope_reach, predeclared_outs, false)
			}

		case .Delay_Timer:
			dur_e := _v2_as_f32(_v2_clean_input_expr(g, n, 1, 0))
			cont_name := _v2_delay_cont_name(n, sym_prefix, context.temp_allocator)
			if has_dt {
				// Tick/polling path: step per-entity timer with `dt`, honoring `Reset`, live `Elapsed`,
				// `Waiting` (pin 0), and inline `Completed` (pin 1) — 1:1 parity with Tier-1 VM!
				rst_e := len(n.inputs) > 2 ? _v2_clean_input_expr(g, n, 2, 0) : "false"
				wait_uid, done_uid := 0, 0
				for w in g.wires {
					if w.from_uid == n.uid && w.from_pin == 0 do wait_uid = w.to_uid
					if w.from_uid == n.uid && w.from_pin == 1 do done_uid = w.to_uid
				}
				rem_w := _v2_output_is_wired(g, n.uid, 2, &scope_reach)
				sub_ind := strings.concatenate({indent, "\t"}, context.temp_allocator)
				if rem_w {
					fmt.sbprintf(b, "%sdur_%d := %s\n", indent, n.uid, dur_e)
					fmt.sbprintf(b, "%srem_%d: f32\n", indent, n.uid)
					fmt.sbprintf(b, "%sready_%d := hot.timer_step(hot.current_api(), self, u32(%d), dur_%d, dt, %s, false, &rem_%d)\n", indent, n.uid, n.uid, n.uid, rst_e, n.uid)
					fmt.sbprintf(b, "%sres_%d_2 %s max(dur_%d - rem_%d, f32(0.0))\n", indent, n.uid, _v2_out_op(predeclared_outs, n.uid, 2), n.uid, n.uid)
				} else {
					fmt.sbprintf(b, "%sready_%d := hot.timer_step(hot.current_api(), self, u32(%d), %s, dt, %s, false, nil)\n", indent, n.uid, n.uid, dur_e, rst_e)
				}
				if done_uid > 0 || wait_uid > 0 || n.hot_proc_target != "" {
					fmt.sbprintf(b, "%sif ready_%d {{\n", indent, n.uid)
					if done_uid > 0 {
						_v2_emit_clean_exec_chain(b, g, done_uid, sub_ind, visited, depth + 1, proc_needs_self, &hoisted_pure, outer_reach, predeclared_outs, loop_label, in_switch, sym_prefix, has_dt, emitted_async_delays)
					} else if n.hot_proc_target != "" {
						fmt.sbprintf(b, "%shot.delay(self, f32(0), %q)\n", sub_ind, cont_name)
					}
					if wait_uid > 0 || n.hot_proc_target != "" {
						fmt.sbprintf(b, "%s}} else {{\n", indent)
						if n.hot_proc_target != "" {
							fmt.sbprintf(b, "%shot.timer_arm_async(hot.current_api(), self, u32(%d), %q)\n", sub_ind, n.uid, cont_name)
						}
						if wait_uid > 0 {
							_v2_emit_clean_exec_chain(b, g, wait_uid, sub_ind, visited, depth + 1, proc_needs_self, &hoisted_pure, outer_reach, predeclared_outs, loop_label, in_switch, sym_prefix, has_dt, emitted_async_delays)
						}
					}
					fmt.sbprintf(b, "%s}}\n", indent)
				} else {
					fmt.sbprintf(b, "%s_ = ready_%d\n", indent, n.uid)
				}
				next_uid = 0
			} else {
				if _v2_active_delay_caps != nil {
					if caps, has_c := _v2_active_delay_caps.by_delay[n.uid]; has_c {
						for cap_e in caps {
							if cap_e.pin == 1 {
								if cn := engine.vg_find_node(g, cap_e.uid); cn != nil && cn.kind == .For_Loop {
									fmt.sbprintf(b, "%sst.%s = int(%s)\n", indent, cap_e.field_name, cap_e.var_name)
									continue
								}
							}
							fmt.sbprintf(b, "%sst.%s = %s\n", indent, cap_e.field_name, cap_e.var_name)
						}
					}
					if _v2_active_delay_caps.dur_cap_delay[n.uid] {
						fmt.sbprintf(b, "%sdur_%d := %s\n", indent, n.uid, dur_e)
						fmt.sbprintf(b, "%sst._delay_dur_%d = dur_%d\n", indent, n.uid, n.uid)
						dur_e = fmt.tprintf("dur_%d", n.uid)
					}
				}
				fmt.sbprintf(b, "%shot.delay(self, %s, %q)\n", indent, dur_e, cont_name)
				if emitted_async_delays != nil do emitted_async_delays^[n.uid] = true
				if _v2_output_is_wired(g, n.uid, 2, &scope_reach) {
					fmt.sbprintf(b, "%sres_%d_2 %s f32(0)\n", indent, n.uid, _v2_out_op(predeclared_outs, n.uid, 2))
				}
			}

		case .Call_Proc:
			call_e := _v2_format_call_proc_expr(g, n, 0)
			_v2_emit_multi_call_bind(b, g, n, call_e, indent, &scope_reach, predeclared_outs, false)

		case .Spawn_Prefab:
			pref_e := _v2_clean_input_expr(g, n, 1, 0)
			pos_e  := _v2_clean_input_expr(g, n, 2, 0)
			rot_e  := _v2_clean_input_expr(g, n, 3, 0)
			w1 := _v2_output_is_wired(g, n.uid, 1, &scope_reach)
			w2 := _v2_output_is_wired(g, n.uid, 2, &scope_reach)
			if w1 || w2 {
				fmt.sbprintf(b, "%sres_%d_1 %s hot.spawn_prefab(%s, %s, %s)\n", indent, n.uid, _v2_out_op(predeclared_outs, n.uid, 1), pref_e, pos_e, rot_e)
				if w2 {
					fmt.sbprintf(b, "%sres_%d_2 %s res_%d_1.generation != 0\n", indent, n.uid, _v2_out_op(predeclared_outs, n.uid, 2), n.uid)
				}
				if !w1 {
					fmt.sbprintf(b, "%s_ = res_%d_1\n", indent, n.uid)
				}
			} else {
				fmt.sbprintf(b, "%s_ = hot.spawn_prefab(%s, %s, %s)\n", indent, pref_e, pos_e, rot_e)
			}

		case .Destroy_Entity:
			tgt_e := _v2_clean_input_expr(g, n, 1, 0)
			fmt.sbprintf(b, "%shot.destroy_entity(%s)\n", indent, tgt_e)

		case .Call_Hot_Proc:
			_v2_emit_call_hot_proc_stmt(b, g, n, indent, &scope_reach, predeclared_outs)

		case .Defer_Exec:
			def_uid := 0
			for w in g.wires do if w.from_uid == n.uid && w.from_pin == 1 { def_uid = w.to_uid; break }
			if def_uid > 0 {
				sub_ind := strings.concatenate({indent, "\t"}, context.temp_allocator)
				fmt.sbprintf(b, "%sdefer {{\n", indent)
				_v2_emit_clean_exec_chain(b, g, def_uid, sub_ind, visited, depth + 1, proc_needs_self, &hoisted_pure, outer_reach, predeclared_outs, "", false, sym_prefix, has_dt, emitted_async_delays)
				fmt.sbprintf(b, "%s}}\n", indent)
			}

		case .Or_Branch:
			val_e := _v2_clean_input_expr(g, n, 1, 0)
			if _v2_is_untyped_numeric_lit(val_e) do val_e = _v2_as_f32(val_e)
			ok_e  := _v2_clean_input_expr(g, n, 2, 0)
			if _v2_output_is_wired(g, n.uid, 2, &scope_reach) {
				fmt.sbprintf(b, "%sres_%d_2 %s %s\n", indent, n.uid, _v2_out_op(predeclared_outs, n.uid, 2), val_e)
			}
			v_uid, f_uid := 0, 0
			for w in g.wires {
				if w.from_uid == n.uid && w.from_pin == 0 do v_uid = w.to_uid
				if w.from_uid == n.uid && w.from_pin == 1 do f_uid = w.to_uid
			}
			sub_ind := strings.concatenate({indent, "\t"}, context.temp_allocator)
			fmt.sbprintf(b, "%sif %s {{\n", indent, ok_e)
			if v_uid > 0 do _v2_emit_clean_exec_chain(b, g, v_uid, sub_ind, visited, depth + 1, proc_needs_self, &hoisted_pure, outer_reach, predeclared_outs, loop_label, in_switch, sym_prefix, has_dt, emitted_async_delays)
			if f_uid > 0 {
				fmt.sbprintf(b, "%s}} else {{\n", indent)
				_v2_emit_clean_exec_chain(b, g, f_uid, sub_ind, visited, depth + 1, proc_needs_self, &hoisted_pure, outer_reach, predeclared_outs, loop_label, in_switch, sym_prefix, has_dt, emitted_async_delays)
			}
			fmt.sbprintf(b, "%s}}\n", indent)
			next_uid = 0

		case .Cooldown_Gate:
			dur_e := _v2_clean_input_expr(g, n, 1, 0)
			rst_e := _v2_clean_input_expr(g, n, 2, 0)
			rem_w := _v2_output_is_wired(g, n.uid, 2, &scope_reach)
			r_uid, b_uid := 0, 0
			for w in g.wires {
				if w.from_uid == n.uid && w.from_pin == 0 do r_uid = w.to_uid
				if w.from_uid == n.uid && w.from_pin == 1 do b_uid = w.to_uid
			}
			sub_ind := strings.concatenate({indent, "\t"}, context.temp_allocator)
			if rem_w {
				if !_v2_out_is_predeclared(predeclared_outs, n.uid, 2) {
					fmt.sbprintf(b, "%sres_%d_2: f32\n", indent, n.uid)
				}
				fmt.sbprintf(b, "%sif hot.timer_step(hot.current_api(), self, u32(%d), f32(%s), dt, %s, true, &res_%d_2) {{\n", indent, n.uid, dur_e, rst_e, n.uid)
			} else {
				fmt.sbprintf(b, "%sif hot.timer_step(hot.current_api(), self, u32(%d), f32(%s), dt, %s, true, nil) {{\n", indent, n.uid, dur_e, rst_e)
			}
			if r_uid > 0 do _v2_emit_clean_exec_chain(b, g, r_uid, sub_ind, visited, depth + 1, proc_needs_self, &hoisted_pure, outer_reach, predeclared_outs, loop_label, in_switch, sym_prefix, has_dt, emitted_async_delays)
			if b_uid > 0 {
				fmt.sbprintf(b, "%s}} else {{\n", indent)
				_v2_emit_clean_exec_chain(b, g, b_uid, sub_ind, visited, depth + 1, proc_needs_self, &hoisted_pure, outer_reach, predeclared_outs, loop_label, in_switch, sym_prefix, has_dt, emitted_async_delays)
			}
			fmt.sbprintf(b, "%s}}\n", indent)
			next_uid = 0

		case .BitSet_Op:
			mode := engine.VG_BitSet_Op_Mode(clamp(n.sub_op, 0, int(engine.VG_BitSet_Op_Mode.Is_Empty)))
			if mode != .Has_Flag && mode != .Is_Empty {
				set_e := _v2_clean_input_expr(g, n, 1, 0)
				flg_e := _v2_clean_input_expr(g, n, 2, 0)
				op_s := "+"
				if mode == .Clear_Flag do op_s = "-"
				else if mode == .Toggle_Flag do op_s = "~"
				if _v2_output_is_wired(g, n.uid, 1, &scope_reach) {
					fmt.sbprintf(b, "%sres_%d_1 %s (%s) %s {{%s}}\n", indent, n.uid, _v2_out_op(predeclared_outs, n.uid, 1), set_e, op_s, flg_e)
				} else {
					fmt.sbprintf(b, "%s_ = (%s) %s {{%s}}\n", indent, set_e, op_s, flg_e)
				}
			}

		case .Array_Op:
			mode := engine.VG_Array_Op_Mode(clamp(n.sub_op, 0, int(engine.VG_Array_Op_Mode.Sub_Slice)))
			vn := sanitize_odin_ident(n.target_var_or_type, context.temp_allocator)
			vi := engine.vg_find_var_index(g, n.target_var_or_type)
			ck := vi >= 0 ? engine.vg_resolve_container_kind(g.variables[vi]) : engine.VG_Container_Kind.Dynamic_Array
			switch mode {
			case .Set_Elem:
				idx_e := _v2_clean_input_expr(g, n, 1, 0)
				val_e := _v2_clean_input_expr(g, n, 2, 0)
				if ck == .Bounded_Array {
					fmt.sbprintf(b, "%sif idx_%d := int(%s); idx_%d >= 0 && idx_%d < int(st.%s.count) {{\n%s\tst.%s.data[idx_%d] = %s\n%s}}\n",
						indent, n.uid, idx_e, n.uid, n.uid, vn, indent, vn, n.uid, val_e, indent)
				} else {
					fmt.sbprintf(b, "%sif idx_%d := int(%s); idx_%d >= 0 && idx_%d < len(st.%s) {{\n%s\tst.%s[idx_%d] = %s\n%s}}\n",
						indent, n.uid, idx_e, n.uid, n.uid, vn, indent, vn, n.uid, val_e, indent)
				}
			case .Append:
				val_e := _v2_clean_input_expr(g, n, 1, 0)
				op1 := _v2_out_op(predeclared_outs, n.uid, 1)
				if ck == .Bounded_Array {
					if _v2_output_is_wired(g, n.uid, 1, &scope_reach) {
						fmt.sbprintf(b, "%sres_%d_1 %s false\n", indent, n.uid, op1)
					}
					fmt.sbprintf(b, "%sif int(st.%s.count) < len(st.%s.data) {{\n%s\tst.%s.data[st.%s.count] = %s\n%s\tst.%s.count += 1\n",
						indent, vn, vn, indent, vn, vn, val_e, indent, vn)
					if _v2_output_is_wired(g, n.uid, 1, &scope_reach) {
						fmt.sbprintf(b, "%s\tres_%d_1 = true\n", indent, n.uid)
					}
					fmt.sbprintf(b, "%s}}\n", indent)
				} else if ck == .Dynamic_Array {
					fmt.sbprintf(b, "%sappend(&st.%s, %s)\n", indent, vn, val_e)
					if _v2_output_is_wired(g, n.uid, 1, &scope_reach) {
						fmt.sbprintf(b, "%sres_%d_1 %s true\n", indent, n.uid, op1)
					}
				} else {
					fmt.sbprintf(b, "%s_ = (%s)\n", indent, val_e)
					if _v2_output_is_wired(g, n.uid, 1, &scope_reach) {
						fmt.sbprintf(b, "%sres_%d_1 %s false\n", indent, n.uid, op1)
					}
				}
			case .Pop:
				w_val := _v2_output_is_wired(g, n.uid, 1, &scope_reach)
				w_ok  := _v2_output_is_wired(g, n.uid, 2, &scope_reach)
				op2 := _v2_out_op(predeclared_outs, n.uid, 2)
				if w_val && !_v2_out_is_predeclared(predeclared_outs, n.uid, 1) {
					ety := len(n.outputs) > 1 ? _pin_odin_type_in_graph(g, n.outputs[1], context.temp_allocator) : "f32"
					fmt.sbprintf(b, "%sres_%d_1: %s\n", indent, n.uid, ety)
				}
				if ck == .Bounded_Array {
					if w_ok {
						fmt.sbprintf(b, "%sres_%d_2 %s st.%s.count > 0\n%sif res_%d_2 {{\n", indent, n.uid, op2, vn, indent, n.uid)
					} else {
						fmt.sbprintf(b, "%sif st.%s.count > 0 {{\n", indent, vn)
					}
					fmt.sbprintf(b, "%s\tst.%s.count -= 1\n", indent, vn)
					if w_val {
						fmt.sbprintf(b, "%s\tres_%d_1 = st.%s.data[st.%s.count]\n", indent, n.uid, vn, vn)
					}
					fmt.sbprintf(b, "%s}}\n", indent)
				} else if ck == .Dynamic_Array {
					if w_ok {
						fmt.sbprintf(b, "%sres_%d_2 %s len(st.%s) > 0\n%sif res_%d_2 {{\n", indent, n.uid, op2, vn, indent, n.uid)
					} else {
						fmt.sbprintf(b, "%sif len(st.%s) > 0 {{\n", indent, vn)
					}
					if w_val {
						fmt.sbprintf(b, "%s\tres_%d_1 = pop(&st.%s)\n%s}}\n", indent, n.uid, vn, indent)
					} else {
						fmt.sbprintf(b, "%s\t_ = pop(&st.%s)\n%s}}\n", indent, vn, indent)
					}
				} else if w_ok {
					fmt.sbprintf(b, "%sres_%d_2 %s false\n", indent, n.uid, op2)
				}
			case .Clear:
				if ck == .Bounded_Array {
					fmt.sbprintf(b, "%sst.%s.count = 0\n", indent, vn)
				} else if ck == .Dynamic_Array {
					fmt.sbprintf(b, "%sclear(&st.%s)\n", indent, vn)
				} else if ck == .Fixed_Array {
					fmt.sbprintf(b, "%sst.%s = {{}}\n", indent, vn)
				}
			case .Swap_Remove:
				idx_e := _v2_clean_input_expr(g, n, 1, 0)
				if ck == .Bounded_Array {
					fmt.sbprintf(b, "%sif idx_%d := int(%s); idx_%d >= 0 && idx_%d < int(st.%s.count) {{\n%s\tst.%s.count -= 1\n%s\tst.%s.data[idx_%d] = st.%s.data[st.%s.count]\n%s}}\n",
						indent, n.uid, idx_e, n.uid, n.uid, vn, indent, vn, indent, vn, n.uid, vn, vn, indent)
				} else if ck == .Dynamic_Array {
					fmt.sbprintf(b, "%sif idx_%d := int(%s); idx_%d >= 0 && idx_%d < len(st.%s) {{\n%s\tunordered_remove(&st.%s, idx_%d)\n%s}}\n",
						indent, n.uid, idx_e, n.uid, n.uid, vn, indent, vn, n.uid, indent)
				}
			case .Get_Copy, .Get_Ref, .Len, .Sub_Slice:
			}

		case .Set_Time_Scale:
			sc_e := _v2_clean_input_expr(g, n, 1, 0)
			if n.per_object_ts {
				fmt.sbprintf(b, "%shot.set_object_timescale(self, f32(%s))\n", indent, sc_e)
			} else {
				fmt.sbprintf(b, "%shot.set_time_scale(f32(%s))\n", indent, sc_e)
			}

		case .Physics_Raycast:
			org_e := _v2_clean_input_expr(g, n, 1, 0)
			dir_e := _v2_clean_input_expr(g, n, 2, 0)
			dst_e := _v2_clean_input_expr(g, n, 3, 0)
			msk_e := _v2_clean_input_expr(g, n, 4, 0)
			fmt.sbprintf(b, "%srh_%d: hot.Hot_Raycast_Hit\n", indent, n.uid)
			hit_call := fmt.tprintf("(hot.current_api() != nil && hot.current_api().physics_raycast != nil ? hot.current_api().physics_raycast(self, %s, %s, f32(%s), u32(%s), &rh_%d) : false)", org_e, dir_e, dst_e, msk_e, n.uid)
			if _v2_output_is_wired(g, n.uid, 1, &scope_reach) {
				fmt.sbprintf(b, "%sres_%d_1 %s %s\n", indent, n.uid, _v2_out_op(predeclared_outs, n.uid, 1), hit_call)
			} else {
				fmt.sbprintf(b, "%s_ = %s\n", indent, hit_call)
			}
			if _v2_output_is_wired(g, n.uid, 2, &scope_reach) do fmt.sbprintf(b, "%sres_%d_2 %s rh_%d.position\n", indent, n.uid, _v2_out_op(predeclared_outs, n.uid, 2), n.uid)
			if _v2_output_is_wired(g, n.uid, 3, &scope_reach) do fmt.sbprintf(b, "%sres_%d_3 %s rh_%d.normal\n", indent, n.uid, _v2_out_op(predeclared_outs, n.uid, 3), n.uid)
			if _v2_output_is_wired(g, n.uid, 4, &scope_reach) do fmt.sbprintf(b, "%sres_%d_4 %s rh_%d.distance\n", indent, n.uid, _v2_out_op(predeclared_outs, n.uid, 4), n.uid)
			if _v2_output_is_wired(g, n.uid, 5, &scope_reach) do fmt.sbprintf(b, "%sres_%d_5 %s rh_%d.entity\n", indent, n.uid, _v2_out_op(predeclared_outs, n.uid, 5), n.uid)

		case .Physics_Overlap_Sphere:
			ctr_e := _v2_clean_input_expr(g, n, 1, 0)
			rad_e := _v2_clean_input_expr(g, n, 2, 0)
			msk_e := _v2_clean_input_expr(g, n, 3, 0)
			fmt.sbprintf(b, "%sov_%d: hot.Hot_Entity\n", indent, n.uid)
			ov_call := fmt.tprintf("(hot.current_api() != nil && hot.current_api().physics_overlap_sphere != nil ? hot.current_api().physics_overlap_sphere(self, %s, f32(%s), u32(%s), &ov_%d) : i32(0))", ctr_e, rad_e, msk_e, n.uid)
			if _v2_output_is_wired(g, n.uid, 1, &scope_reach) {
				fmt.sbprintf(b, "%sres_%d_1 %s %s\n", indent, n.uid, _v2_out_op(predeclared_outs, n.uid, 1), ov_call)
			} else {
				fmt.sbprintf(b, "%s_ = %s\n", indent, ov_call)
			}
			if _v2_output_is_wired(g, n.uid, 2, &scope_reach) {
				fmt.sbprintf(b, "%sres_%d_2 %s ov_%d\n", indent, n.uid, _v2_out_op(predeclared_outs, n.uid, 2), n.uid)
			} else {
				fmt.sbprintf(b, "%s_ = ov_%d\n", indent, n.uid)
			}

		case .Audio_Play_Spatial_3D:
			cue_s := n.action_name != "" ? n.action_name : "Cue_Impact"
			pos_e := _v2_clean_input_expr(g, n, 1, 0)
			vol_e := _v2_clean_input_expr(g, n, 2, 0)
			pit_e := _v2_clean_input_expr(g, n, 3, 0)
			fmt.sbprintf(b, "%shot.audio_play_spatial_3d(self, %q, %s, f32(%s), f32(%s))\n", indent, cue_s, pos_e, vol_e, pit_e)

		case .Audio_Bus_Send:
			bus_s := n.action_name != "" ? n.action_name : "Music"
			lvl_e := _v2_clean_input_expr(g, n, 1, 0)
			lpf_e := _v2_clean_input_expr(g, n, 2, 0)
			fmt.sbprintf(b, "%shot.audio_set_bus_send(%q, f32(%s), f32(%s))\n", indent, bus_s, lvl_e, lpf_e)

		case .VFX_Emitter_Spawn:
			vfx_s := n.action_name != "" ? n.action_name : "Sparks_Main"
			rat_e := _v2_clean_input_expr(g, n, 1, 0)
			bst_e := _v2_clean_input_expr(g, n, 2, 0)
			fmt.sbprintf(b, "%shot.vfx_emitter_spawn(self, %q, f32(%s), i32(%s))\n", indent, vfx_s, rat_e, bst_e)

		case .Anim_IK_Target:
			eff_s := n.action_name != "" ? n.action_name : "Foot_L"
			pos_e := _v2_clean_input_expr(g, n, 1, 0)
			wgt_e := _v2_clean_input_expr(g, n, 2, 0)
			fmt.sbprintf(b, "%shot.anim_set_ik_target(self, %q, %s, f32(%s))\n", indent, eff_s, pos_e, wgt_e)

		case .AI_Find_Path_Move:
			goal_e := _v2_clean_input_expr(g, n, 1, 0)
			spd_e  := _v2_as_f32(len(n.inputs) > 2 ? _v2_clean_input_expr(g, n, 2, 0) : "f32(-1.0)")
			call_s := fmt.tprintf("(hot.current_api() != nil && hot.current_api().ai_find_path_move != nil ? hot.current_api().ai_find_path_move(self, %s, %s) : false)", goal_e, spd_e)
			if _v2_output_is_wired(g, n.uid, 1, &scope_reach) {
				fmt.sbprintf(b, "%sres_%d_1 %s %s\n", indent, n.uid, _v2_out_op(predeclared_outs, n.uid, 1), call_s)
			} else {
				fmt.sbprintf(b, "%s_ = %s\n", indent, call_s)
			}

		case .Get_Component:
			tgt_e := _v2_clean_input_expr(g, n, 1, 0)
			cname := n.target_var_or_type != "" ? n.target_var_or_type : "Light"
			fmt.sbprintf(b, "%scsz_%d: u32\n", indent, n.uid)
			fmt.sbprintf(b, "%scptr_%d := (hot.current_api() != nil && hot.current_api().get_component_by_name != nil ? hot.current_api().get_component_by_name(%s, %q, &csz_%d) : nil)\n", indent, n.uid, tgt_e, cname, n.uid)
			c1 := _v2_output_is_wired(g, n.uid, 1, &scope_reach)
			c2 := _v2_output_is_wired(g, n.uid, 2, &scope_reach)
			if c1 do fmt.sbprintf(b, "%sres_%d_1 %s cptr_%d\n", indent, n.uid, _v2_out_op(predeclared_outs, n.uid, 1), n.uid)
			if c2 do fmt.sbprintf(b, "%sres_%d_2 %s (cptr_%d != nil)\n", indent, n.uid, _v2_out_op(predeclared_outs, n.uid, 2), n.uid)
			if !c1 && !c2 do fmt.sbprintf(b, "%s_ = cptr_%d\n", indent, n.uid)

		case .CSG_Brush_Stamp:
			pos_e := _v2_clean_input_expr(g, n, 1, 0)
			rad_e := _v2_as_f32(_v2_clean_input_expr(g, n, 2, 0))
			imp_e := _v2_as_f32(_v2_clean_input_expr(g, n, 3, 0))
			mat_e := len(n.inputs) > 4 ? _v2_clean_input_expr(g, n, 4, 0) : `""`
			call_s := fmt.tprintf("hot.csg_stamp_brush(%s, %s, %s, %s)", pos_e, rad_e, imp_e, mat_e)
			if _v2_output_is_wired(g, n.uid, 1, &scope_reach) {
				fmt.sbprintf(b, "%sres_%d_1 %s %s\n", indent, n.uid, _v2_out_op(predeclared_outs, n.uid, 1), call_s)
			} else {
				fmt.sbprintf(b, "%s_ = %s\n", indent, call_s)
			}

		case .CSG_Bend_Beam:
			pos_e := _v2_clean_input_expr(g, n, 1, 0)
			dir_e := _v2_clean_input_expr(g, n, 2, 0)
			ax_e  := _v2_clean_input_expr(g, n, 3, 0)
			rad_e := _v2_clean_input_expr(g, n, 4, 0)
			ang_e := _v2_clean_input_expr(g, n, 5, 0)
			frc_e := _v2_clean_input_expr(g, n, 6, 0)
			fmt.sbprintf(b, "%sfr_%d: bool\n", indent, n.uid)
			call_s := fmt.tprintf("(hot.current_api() != nil && hot.current_api().destruct_bend != nil ? hot.current_api().destruct_bend(%s, %s, %s, f32(%s), f32(%s), f32(%s), &fr_%d) : i32(0))", pos_e, dir_e, ax_e, rad_e, ang_e, frc_e, n.uid)
			if _v2_output_is_wired(g, n.uid, 1, &scope_reach) do fmt.sbprintf(b, "%sres_%d_1 %s %s\n", indent, n.uid, _v2_out_op(predeclared_outs, n.uid, 1), call_s)
			else do fmt.sbprintf(b, "%s_ = %s\n", indent, call_s)
			if _v2_output_is_wired(g, n.uid, 2, &scope_reach) do fmt.sbprintf(b, "%sres_%d_2 %s fr_%d\n", indent, n.uid, _v2_out_op(predeclared_outs, n.uid, 2), n.uid)
			else do fmt.sbprintf(b, "%s_ = fr_%d\n", indent, n.uid)

		case .CSG_Dent_Stamp:
			pos_e := _v2_clean_input_expr(g, n, 1, 0)
			nrm_e := _v2_clean_input_expr(g, n, 2, 0)
			rad_e := _v2_clean_input_expr(g, n, 3, 0)
			dep_e := _v2_clean_input_expr(g, n, 4, 0)
			call_s := fmt.tprintf("(hot.current_api() != nil && hot.current_api().destruct_dent != nil ? hot.current_api().destruct_dent(%s, %s, f32(%s), f32(%s)) : i32(0))", pos_e, nrm_e, rad_e, dep_e)
			if _v2_output_is_wired(g, n.uid, 1, &scope_reach) do fmt.sbprintf(b, "%sres_%d_1 %s %s\n", indent, n.uid, _v2_out_op(predeclared_outs, n.uid, 1), call_s)
			else do fmt.sbprintf(b, "%s_ = %s\n", indent, call_s)

		case .CSG_Slice_Plane:
			pos_e := _v2_clean_input_expr(g, n, 1, 0)
			nrm_e := _v2_clean_input_expr(g, n, 2, 0)
			gap_e := _v2_clean_input_expr(g, n, 3, 0)
			mat_e := len(n.inputs) > 4 ? _v2_clean_input_expr(g, n, 4, 0) : `""`
			call_s := fmt.tprintf("hot.destruct_slice(%s, %s, f32(%s), %s)", pos_e, nrm_e, gap_e, mat_e)
			if _v2_output_is_wired(g, n.uid, 1, &scope_reach) do fmt.sbprintf(b, "%sres_%d_1 %s %s\n", indent, n.uid, _v2_out_op(predeclared_outs, n.uid, 1), call_s)
			else do fmt.sbprintf(b, "%s_ = %s\n", indent, call_s)

		case .CSG_Paint_Damage_Mat:
			tgt_e := _v2_clean_input_expr(g, n, 1, 0)
			mat_e := _v2_clean_input_expr(g, n, 2, 0)
			thr_e := _v2_clean_input_expr(g, n, 3, 0)
			call_s := fmt.tprintf("hot.destruct_paint_damage_material(%s, %s, f32(%s))", tgt_e, mat_e, thr_e)
			if _v2_output_is_wired(g, n.uid, 1, &scope_reach) do fmt.sbprintf(b, "%sres_%d_1 %s %s\n", indent, n.uid, _v2_out_op(predeclared_outs, n.uid, 1), call_s)
			else do fmt.sbprintf(b, "%s_ = %s\n", indent, call_s)

		case .EQS_Run_Query:
			org_e := _v2_clean_input_expr(g, n, 1, 0)
			tgt_e := _v2_clean_input_expr(g, n, 2, 0)
			rad_e := _v2_as_f32(_v2_clean_input_expr(g, n, 3, 0))
			stp_e := _v2_as_f32(_v2_clean_input_expr(g, n, 4, 0))
			cb_s  := _v2_resolve_clean_delegate_name(g, n, 5)
			gen, mode, dbg, los_flt, los_inv := engine.vg_eqs_unpack_sub_op(n.sub_op)
			fmt.sbprintf(b, "%seq_step_%d := max(%s, f32(0.5))\n", indent, n.uid, stp_e)
			if cb_s != "" {
				fmt.sbprintf(
					b,
					"%seq_%d := hot.Hot_EQS_Query_Desc{{owner = self, generator = .%v, run_mode = .%v, debug_draw = %s, origin = %s, target_pos = %s, radius = max(%s, f32(1.0)), step_size = eq_step_%d, vertical_span = 4.0, vertical_step = eq_step_%d, on_complete_proc = %q}}\n",
					indent, n.uid, gen, mode, dbg ? "true" : "false", org_e, tgt_e, rad_e, n.uid, n.uid, cb_s,
				)
			} else {
				fmt.sbprintf(
					b,
					"%seq_%d := hot.Hot_EQS_Query_Desc{{owner = self, generator = .%v, run_mode = .%v, debug_draw = %s, origin = %s, target_pos = %s, radius = max(%s, f32(1.0)), step_size = eq_step_%d, vertical_span = 4.0, vertical_step = eq_step_%d}}\n",
					indent, n.uid, gen, mode, dbg ? "true" : "false", org_e, tgt_e, rad_e, n.uid, n.uid,
				)
			}
			sc_i := 0
			fmt.sbprintf(b, "%seq_%d.scorers[%d] = {{kind = .Distance_To_Target, weight = 1.0}}\n", indent, n.uid, sc_i)
			sc_i += 1
			if gen == .Air3D_Grid || gen == .Air3D_Donut {
				fmt.sbprintf(b, "%seq_%d.scorers[%d] = {{kind = .Wall_Clearance_3D, weight = 0.6}}\n", indent, n.uid, sc_i)
				sc_i += 1
			}
			if los_flt {
				fmt.sbprintf(b, "%seq_%d.scorers[%d] = {{kind = .Physics_Line_Of_Sight, filter_only = true, invert = %s, weight = 1.0}}\n", indent, n.uid, sc_i, los_inv ? "true" : "false")
				sc_i += 1
			}
			fmt.sbprintf(b, "%seq_%d.scorer_count = %d\n", indent, n.uid, sc_i)
			call_s := fmt.tprintf("i64(hot.current_api() != nil && hot.current_api().eqs_run_query != nil ? hot.current_api().eqs_run_query(&eq_%d) : u64(0))", n.uid)
			if _v2_output_is_wired(g, n.uid, 1, &scope_reach) do fmt.sbprintf(b, "%sres_%d_1 %s %s\n", indent, n.uid, _v2_out_op(predeclared_outs, n.uid, 1), call_s)
			else do fmt.sbprintf(b, "%s_ = %s\n", indent, call_s)

		case:
			fmt.sbprintf(b, "%s#panic(%q)\n", indent, fmt.tprintf("Unsupported Blueprint node kind %v (%s #%d) in V2 transpiler", n.kind, _sanitize_comment_line(n.title, context.temp_allocator), n.uid))
		}

		cur_uid = next_uid
	}
}

@(private = "file")
_v2_graph_has_rig_eval_node :: proc(g: ^engine.Visual_Graph) -> bool {
	if g == nil do return false
	for n in g.nodes {
		if n.kind == .Event_Rig_Eval do return true
	}
	return false
}

@(private = "file")
_v2_graph_has_nonzero_state_defaults :: proc(g: ^engine.Visual_Graph) -> bool {
	if g == nil do return false
	for v in g.variables {
		if engine.vg_resolve_container_kind(v) != .Single {
			if v.pin_type == .Float && len(v.default_f32_list) > 0 do return true
			continue
		}
		if (v.pin_type == .Float && _finite_f32(v.default_f32) != 0) ||
		   (v.pin_type == .F64 && _finite_f64(v.default_f64) != 0) ||
		   (v.pin_type == .Int && v.default_int != 0) ||
		   (v.pin_type == .Int64 && v.default_i64 != 0) ||
		   ((v.pin_type == .U8 || v.pin_type == .I8 || v.pin_type == .U16 || v.pin_type == .I16 || v.pin_type == .U32 || v.pin_type == .U64) && (v.default_u64 != 0 || v.default_i64 != 0 || v.default_int != 0)) ||
		   (v.pin_type == .Bool && v.default_bool) ||
		   ((v.pin_type == .String || v.pin_type == .Asset || v.pin_type == .Gameplay_Tag) && (v.default_str != "" || v.default_u64 != 0)) ||
		   ((v.pin_type == .Enum_U8 || v.pin_type == .BitSet_U8) && (v.default_str != "" || v.default_u64 != 0 || v.default_int != 0)) ||
		   (v.pin_type == .Vec2 && v.default_vec2 != {}) ||
		   (v.pin_type == .Vec3 && v.default_vec3 != {}) ||
		   ((v.pin_type == .Vec4 || v.pin_type == .Quat) && v.default_vec4 != {}) {
			return true
		}
	}
	return false
}

@(private = "file")
_v2_collect_reachable_uids :: proc(g: ^engine.Visual_Graph, root_uid: int, proc_name: string = "", allocator := context.temp_allocator, stop_at_async_delay := false) -> map[int]bool {
	reach := make(map[int]bool, 16, allocator)
	if g == nil do return reach
	seen_q := make(map[int]bool, 16, context.temp_allocator)
	queue := make([dynamic]int, 0, 16, context.temp_allocator)
	enqueue :: proc(seen_q: ^map[int]bool, queue: ^[dynamic]int, uid: int) {
		if uid <= 0 || seen_q^[uid] do return
		seen_q^[uid] = true
		append(queue, uid)
	}
	enqueue(&seen_q, &queue, root_uid)
	if proc_name != "" {
		if rn := engine.vg_find_proc_return_node(g, proc_name); rn != nil && rn.enabled {
			enqueue(&seen_q, &queue, rn.uid)
		}
	}
	for qi := 0; qi < len(queue); qi += 1 {
		u := queue[qi]
		un := engine.vg_find_node(g, u)
		if un == nil do continue
		if !un.enabled {
			// Mirror `_v2_emit_clean_exec_chain` muted bypass semantics via the single engine helper.
			pass_pin := engine.vg_muted_passthrough_exec_pin(un.kind)
			if pass_pin >= 0 && pass_pin < len(un.outputs) && un.outputs[pass_pin].pin_type == .Exec {
				for w in g.wires {
					if w.from_uid == u && w.from_pin == pass_pin {
						enqueue(&seen_q, &queue, w.to_uid)
					}
				}
			}
			continue
		}
		reach[u] = true
		for w in g.wires {
			// Follow outgoing Exec wires downstream (stopping before async `Delay_Timer.Completed`
			// when collecting a non-`dt` proc's local scope so continuation uses don't trigger `-vet-unused`).
			if w.from_uid == u && w.from_pin >= 0 && w.from_pin < len(un.outputs) {
				if un.outputs[w.from_pin].pin_type == .Exec {
					if stop_at_async_delay && un.kind == .Delay_Timer && w.from_pin == 1 {
						continue
					}
					enqueue(&seen_q, &queue, w.to_uid)
				}
			}
			// Follow incoming Data wires upstream
			if w.to_uid == u && w.to_pin >= 0 && w.to_pin < len(un.inputs) {
				if un.inputs[w.to_pin].pin_type != .Exec {
					enqueue(&seen_q, &queue, w.from_uid)
				}
			}
		}
	}
	return reach
}

@(private = "file")
_scan_odin_number_lit :: proc(s: string, start: int) -> int {
	n := len(s)
	i := start
	if i >= n do return i
	// Prefixed base literals (`0x...`, `0b...`, `0o...`, `0d...`, `0z...`)
	if s[i] == '0' && i + 1 < n {
		p := s[i + 1]
		if p == 'x' || p == 'X' || p == 'b' || p == 'B' || p == 'o' || p == 'O' || p == 'd' || p == 'D' || p == 'z' || p == 'Z' {
			i += 2
			for i < n {
				c := s[i]
				if (c >= '0' && c <= '9') || (c >= 'a' && c <= 'f') || (c >= 'A' && c <= 'F') || c == '_' {
					i += 1
				} else {
					break
				}
			}
			return i
		}
	}
	for i < n && ((s[i] >= '0' && s[i] <= '9') || s[i] == '_') do i += 1
	if i < n && s[i] == '.' && !(i + 1 < n && s[i + 1] == '.') {
		i += 1
		for i < n && ((s[i] >= '0' && s[i] <= '9') || s[i] == '_') do i += 1
	}
	if i < n && (s[i] == 'e' || s[i] == 'E') {
		j := i + 1
		if j < n && (s[j] == '+' || s[j] == '-') do j += 1
		if j < n && s[j] >= '0' && s[j] <= '9' {
			i = j
			for i < n && ((s[i] >= '0' && s[i] <= '9') || s[i] == '_') do i += 1
		}
	}
	return i
}

@(private = "file")
_V2_Delay_Cap :: struct {
	uid:        int,
	pin:        int,
	var_name:   string,
	field_name: string,
	odin_type:  string,
}

@(private = "file")
_V2_Delay_Cap_Table :: struct {
	all_caps:                  [dynamic]_V2_Delay_Cap,
	by_delay:                  map[int][dynamic]_V2_Delay_Cap,
	cap_needed_in_delay:       map[u64][dynamic]int,
	dur_cap_delay:             map[int]bool,
	elapsed_captured_by_child: map[int]bool,
}

@(private = "file")
_v2_active_delay_caps: ^_V2_Delay_Cap_Table

@(private = "file")
_v2_collect_async_delay_caps :: proc(g: ^engine.Visual_Graph, alloc := context.temp_allocator) -> _V2_Delay_Cap_Table {
	tbl := _V2_Delay_Cap_Table{
		all_caps                  = make([dynamic]_V2_Delay_Cap, 0, 4, alloc),
		by_delay                  = make(map[int][dynamic]_V2_Delay_Cap, 4, alloc),
		cap_needed_in_delay       = make(map[u64][dynamic]int, 4, alloc),
		dur_cap_delay             = make(map[int]bool, 4, alloc),
		elapsed_captured_by_child = make(map[int]bool, 4, alloc),
	}
	if g == nil do return tbl

	// 1. Collect all `Delay_Timer` nodes reachable from non-tick roots (matching `_v2_build_event_decls`,
	//    which passes `has_dt = (kind == .Event_Tick)` so all `Custom_Proc_Entry` procs also use `hot.delay`).
	async_delays := make(map[int]bool, 4, context.temp_allocator)
	queue := make([dynamic]int, 0, 16, context.temp_allocator)
	seen := make(map[int]bool, 16, context.temp_allocator)
	for &n in g.nodes {
		if !n.enabled do continue
		#partial switch n.kind {
		case .Event_Init, .Event_Destroy, .Event_On_Trigger, .Event_On_Hit,
		     .Event_On_Overlap_Enter, .Event_On_Overlap_Exit, .Event_On_Gameplay_Event, .Event_Rig_Eval,
		     .Custom_Proc_Entry:
			if !seen[n.uid] { seen[n.uid] = true; append(&queue, n.uid) }
		}
	}
	for qi := 0; qi < len(queue); qi += 1 {
		u := queue[qi]
		un := engine.vg_find_node(g, u)
		if un == nil do continue
		if un.kind == .Delay_Timer && un.enabled && un.hot_proc_target == "" {
			async_delays[u] = true
		}
		for w in g.wires {
			if w.from_uid == u && w.from_pin >= 0 && w.from_pin < len(un.outputs) && un.outputs[w.from_pin].pin_type == .Exec {
				if !seen[w.to_uid] { seen[w.to_uid] = true; append(&queue, w.to_uid) }
			}
		}
	}
	if len(async_delays) == 0 do return tbl

	_add_delay_cap :: proc(
		tbl:      ^_V2_Delay_Cap_Table,
		seen_all: ^map[u64]bool,
		d_uid:    int,
		cap_e:    _V2_Delay_Cap,
		alloc:    runtime.Allocator,
	) -> bool {
		lst := tbl.by_delay[d_uid]
		if lst == nil do lst = make([dynamic]_V2_Delay_Cap, 0, 2, alloc)
		for ex in lst {
			if ex.uid == cap_e.uid && ex.pin == cap_e.pin do return false
		}
		append(&lst, cap_e)
		tbl.by_delay[d_uid] = lst
		key := _v2_out_key(cap_e.uid, cap_e.pin)
		dlst := tbl.cap_needed_in_delay[key]
		if dlst == nil do dlst = make([dynamic]int, 0, 2, alloc)
		has_d := false
		for du in dlst do if du == d_uid { has_d = true; break }
		if !has_d {
			append(&dlst, d_uid)
			tbl.cap_needed_in_delay[key] = dlst
		}
		if !seen_all^[key] {
			seen_all^[key] = true
			append(&tbl.all_caps, cap_e)
		}
		return true
	}

	seen_all := make(map[u64]bool, 4, context.temp_allocator)
	done_own_by_delay := make(map[int]map[int]bool, len(async_delays), context.temp_allocator)
	delay_uids := make([dynamic]int, 0, len(async_delays), context.temp_allocator)
	for &dn in g.nodes {
		if dn.kind != .Delay_Timer || !async_delays[dn.uid] do continue
		done_uid := 0
		for w in g.wires do if w.from_uid == dn.uid && w.from_pin == 1 { done_uid = w.to_uid; break }
		if done_uid <= 0 do continue
		append(&delay_uids, dn.uid)

		// Walk the continuation's own exec chain + pure upstream deps (stopping at nested Delay_Timer Completed pins).
		done_own := make(map[int]bool, 16, context.temp_allocator)
		dq := make([dynamic]int, 0, 16, context.temp_allocator)
		done_own[done_uid] = true
		append(&dq, done_uid)
		for di := 0; di < len(dq); di += 1 {
			du := dq[di]
			dun := engine.vg_find_node(g, du)
			if dun == nil || !dun.enabled do continue
			for w in g.wires {
				if w.from_uid == du && w.from_pin >= 0 && w.from_pin < len(dun.outputs) && dun.outputs[w.from_pin].pin_type == .Exec {
					if dun.kind == .Delay_Timer && w.from_pin == 1 do continue
					if !done_own[w.to_uid] { done_own[w.to_uid] = true; append(&dq, w.to_uid) }
				}
				if w.to_uid == du && w.to_pin >= 0 && w.to_pin < len(dun.inputs) && dun.inputs[w.to_pin].pin_type != .Exec {
					if sn := engine.vg_find_node(g, w.from_uid); sn != nil && sn.enabled {
						is_exec_node := len(sn.inputs) > 0 && sn.inputs[0].pin_type == .Exec
						is_entry_node := sn.kind == .Custom_Proc_Entry || sn.kind == .Event_On_Hit ||
						                 sn.kind == .Event_On_Trigger || sn.kind == .Event_On_Overlap_Enter ||
						                 sn.kind == .Event_On_Overlap_Exit || sn.kind == .Event_On_Gameplay_Event ||
						                 sn.kind == .Event_Rig_Eval
						if !is_exec_node && !is_entry_node && !done_own[w.from_uid] {
							done_own[w.from_uid] = true
							append(&dq, w.from_uid)
						}
					}
				}
			}
		}
		done_own_by_delay[dn.uid] = done_own

		// If `Elapsed` (pin 2) is read in `done_own` and `Duration` (pin 1) is wired or bound, capture duration on `State`.
		if _v2_output_is_wired(g, dn.uid, 2, &done_own) && _v2_input_is_wired_or_bound(g, &dn, 1) {
			tbl.dur_cap_delay[dn.uid] = true
			append(&tbl.all_caps, _V2_Delay_Cap{
				uid        = dn.uid,
				pin        = -1,
				var_name   = fmt.aprintf("dur_%d", dn.uid, allocator = alloc),
				field_name = fmt.aprintf("_delay_dur_%d", dn.uid, allocator = alloc),
				odin_type  = strings.clone("f32", alloc),
			})
		}

		// Any data wire entering `done_own` from an exec/entry producer OUTSIDE `done_own` (and != `dn.uid`) must be captured on `State`.
		for w in g.wires {
			if !(w.to_uid in done_own) || (w.from_uid in done_own) || w.from_uid == dn.uid do continue
			dst_n := engine.vg_find_node(g, w.to_uid)
			src_n := engine.vg_find_node(g, w.from_uid)
			if dst_n == nil || src_n == nil || !dst_n.enabled || !src_n.enabled do continue
			if w.to_pin < 0 || w.to_pin >= len(dst_n.inputs) || dst_n.inputs[w.to_pin].pin_type == .Exec do continue
			from_pin := w.from_pin
			if from_pin >= 0 && from_pin < len(src_n.outputs) && src_n.outputs[from_pin].split_parent_name != "" {
				pn := src_n.outputs[from_pin].split_parent_name
				for cand_p, ci in src_n.outputs {
					if cand_p.name == pn { from_pin = ci; break }
				}
			}
			vnm, ty, ok_v := _v2_exec_out_var_and_type(g, src_n, from_pin, alloc, include_entry_params = true)
			if !ok_v || vnm == "" || ty == "" do continue
			cap_e := _V2_Delay_Cap{
				uid        = w.from_uid,
				pin        = from_pin,
				var_name   = vnm,
				field_name = fmt.aprintf("_delay_cap_%d_%d", w.from_uid, from_pin, allocator = alloc),
				odin_type  = ty,
			}
			_ = _add_delay_cap(&tbl, &seen_all, dn.uid, cap_e, alloc)
		}

		// Also capture Quick-Bound (`bound_expr`) Custom_Proc_Entry AND built-in event parameters referenced inside `done_own`.
		for dst_uid in done_own {
			dst_n := engine.vg_find_node(g, dst_uid)
			if dst_n == nil || !dst_n.enabled do continue
			if dst_n.owner_proc != "" {
				entry := engine.vg_find_custom_proc_node(g, dst_n.owner_proc)
				if entry != nil && entry.enabled && !(entry.uid in done_own) {
					for ip, ipi in dst_n.inputs {
						if _has_input_wire(g, dst_n.uid, ipi) do continue
						be := strings.trim_space(ip.bound_expr)
						if be == "" || strings.has_prefix(be, "st.") || strings.has_prefix(be, "&") do continue
						for oi in 2 ..< len(entry.outputs) {
							pnm := _v2_custom_proc_param_name(g, entry, oi, context.temp_allocator)
							if entry.outputs[oi].name != be && pnm != be do continue
							vnm, ty, ok_v := _v2_exec_out_var_and_type(g, entry, oi, alloc, include_entry_params = true)
							if !ok_v || vnm == "" || ty == "" do break
							cap_e := _V2_Delay_Cap{
								uid        = entry.uid,
								pin        = oi,
								var_name   = vnm,
								field_name = fmt.aprintf("_delay_cap_%d_%d", entry.uid, oi, allocator = alloc),
								odin_type  = ty,
							}
							_ = _add_delay_cap(&tbl, &seen_all, dn.uid, cap_e, alloc)
							break
						}
					}
				}
				continue
			}
			for ip, ipi in dst_n.inputs {
				if _has_input_wire(g, dst_n.uid, ipi) do continue
				be := strings.trim_space(ip.bound_expr)
				if be == "" || be == "self" || be == "hot.self()" || strings.has_prefix(be, "st.") || strings.has_prefix(be, "&") do continue
				for &ev_n in g.nodes {
					if !ev_n.enabled || (ev_n.uid in done_own) do continue
					#partial switch ev_n.kind {
					case .Event_On_Trigger, .Event_On_Overlap_Enter, .Event_On_Overlap_Exit,
					     .Event_On_Hit, .Event_On_Gameplay_Event, .Event_Rig_Eval:
					case:
						continue
					}
					ev_reach := _v2_collect_reachable_uids(g, ev_n.uid, "", context.temp_allocator)
					if !(dn.uid in ev_reach) do continue
					for oi in 1 ..< len(ev_n.outputs) {
						vnm, ty, ok_v := _v2_exec_out_var_and_type(g, &ev_n, oi, alloc, include_entry_params = true)
						if !ok_v || vnm != be do continue
						cap_e := _V2_Delay_Cap{
							uid        = ev_n.uid,
							pin        = oi,
							var_name   = vnm,
							field_name = fmt.aprintf("_delay_cap_%d_%d", ev_n.uid, oi, allocator = alloc),
							odin_type  = ty,
						}
						_ = _add_delay_cap(&tbl, &seen_all, dn.uid, cap_e, alloc)
						break
					}
				}
			}
		}
	}

	// Transitive propagation across chained/nested Delay_Timers (`Delay1 -> Delay2`):
	// if `Delay2` is inside `Delay1`'s continuation and captures a producer outside `Delay1`,
	// `Delay1` must also capture and restore it so `Delay2` sees a declared variable in `after_delay_1`.
	for changed := true; changed; {
		changed = false
		for d1 in delay_uids {
			own1 := done_own_by_delay[d1]
			for d2 in delay_uids {
				if d2 == d1 || !(d2 in own1) do continue
				if caps2, has2 := tbl.by_delay[d2]; has2 {
					for cap_e in caps2 {
						if cap_e.uid == d1 && cap_e.pin == 2 {
							tbl.elapsed_captured_by_child[d1] = true
							if !tbl.dur_cap_delay[d1] {
								if dn1 := engine.vg_find_node(g, d1); dn1 != nil && _v2_input_is_wired_or_bound(g, dn1, 1) {
									tbl.dur_cap_delay[d1] = true
									append(&tbl.all_caps, _V2_Delay_Cap{
										uid        = d1,
										pin        = -1,
										var_name   = fmt.aprintf("dur_%d", d1, allocator = alloc),
										field_name = fmt.aprintf("_delay_dur_%d", d1, allocator = alloc),
										odin_type  = strings.clone("f32", alloc),
									})
								}
							}
							continue
						}
						if (cap_e.uid in own1) || cap_e.uid == d1 do continue
						if _add_delay_cap(&tbl, &seen_all, d1, cap_e, alloc) {
							changed = true
						}
					}
				}
			}
		}
	}
	return tbl
}

@(private = "file")
_v2_custom_proc_takes_state :: proc(g: ^engine.Visual_Graph, proc_name: string) -> bool {
	if g == nil do return false
	has_delay_st := _v2_active_delay_caps != nil && len(_v2_active_delay_caps.all_caps) > 0
	if len(g.variables) == 0 && !has_delay_st do return false
	norm_nm := sanitize_odin_ident(proc_name, context.temp_allocator)
	if norm_nm == "" do return false
	if _v2_active_implicit != nil {
		return _v2_active_implicit.needs_st[norm_nm]
	}
	imp := _v2_compute_custom_proc_implicit_params(g, context.temp_allocator)
	return imp.needs_st[norm_nm]
}

@(private = "file")
_v2_custom_proc_needs_self :: proc(g: ^engine.Visual_Graph, proc_name: string) -> bool {
	if g == nil do return false
	norm_nm := sanitize_odin_ident(proc_name, context.temp_allocator)
	if norm_nm == "" do return false
	if _v2_active_implicit != nil {
		return _v2_active_implicit.needs_self[norm_nm]
	}
	imp := _v2_compute_custom_proc_implicit_params(g, context.temp_allocator)
	return imp.needs_self[norm_nm]
}

@(private = "file")
_v2_custom_proc_needs_dt :: proc(g: ^engine.Visual_Graph, proc_name: string) -> bool {
	if g == nil do return false
	norm_nm := sanitize_odin_ident(proc_name, context.temp_allocator)
	if norm_nm == "" do return false
	if _v2_active_implicit != nil {
		return _v2_active_implicit.needs_dt[norm_nm]
	}
	imp := _v2_compute_custom_proc_implicit_params(g, context.temp_allocator)
	return imp.needs_dt[norm_nm]
}

@(private = "file")
_V2_Bounded_Type_Decl :: struct {
	name:      string,
	elem_type: string,
	cap:       int,
}

@(private = "file")
_v2_collect_bounded_array_decls :: proc(g: ^engine.Visual_Graph, allocator := context.temp_allocator) -> []_V2_Bounded_Type_Decl {
	out := make([dynamic]_V2_Bounded_Type_Decl, 0, 4, allocator)
	seen := make(map[string]bool, 8, context.temp_allocator)
	add_b :: proc(g: ^engine.Visual_Graph, pt: hot.Hot_Pin_Type, cust: string, cap_n: int, seen: ^map[string]bool, out: ^[dynamic]_V2_Bounded_Type_Decl) {
		c := cap_n > 0 ? cap_n : 8
		base_v := engine.VG_Var_Decl{pin_type = pt, container_kind = .Single, custom_type_name = cust}
		elem_t := engine.vg_var_odin_type_ex(g, base_v, context.temp_allocator)
		st_nm := fmt.tprintf("BP_Bounded_%s_%d", engine.vg_sanitize_bp_token(elem_t, context.temp_allocator), c)
		if !(st_nm in seen^) {
			seen^[st_nm] = true
			append(out, _V2_Bounded_Type_Decl{name = st_nm, elem_type = elem_t, cap = c})
		}
	}
	for v in g.variables {
		if engine.vg_resolve_container_kind(v) == .Bounded_Array {
			add_b(g, v.pin_type, v.custom_type_name, v.array_count, &seen, &out)
		}
	}
	for sd in g.structs {
		for f in sd.fields {
			if f.container_kind == .Bounded_Array {
				add_b(g, f.pin_type, f.custom_type, int(f.fixed_len), &seen, &out)
			}
		}
	}
	collect_pin_bounded :: proc(g: ^engine.Visual_Graph, p: engine.VG_Pin_Def, seen: ^map[string]bool, out: ^[dynamic]_V2_Bounded_Type_Decl, add_b: proc(^engine.Visual_Graph, hot.Hot_Pin_Type, string, int, ^map[string]bool, ^[dynamic]_V2_Bounded_Type_Decl)) {
		if engine.vg_pin_container_kind(p) != .Bounded_Array do return
		cap_n := 8
		bc := p.custom_type_name
		if strings.has_prefix(bc, "[<=") {
			if rb := strings.index_byte(bc, ']'); rb > 3 {
				if pc, ok_c := strconv.parse_int(strings.trim_space(bc[3:rb])); ok_c && pc > 0 do cap_n = pc
				bc = strings.trim_space(bc[rb + 1:])
			}
		}
		add_b(g, p.pin_type, bc, cap_n, seen, out)
	}
	for &n in g.nodes {
		#partial switch n.kind {
		case .Custom_Proc_Entry:
			for p in n.outputs do collect_pin_bounded(g, p, &seen, &out, add_b)
		case .Proc_Return:
			for p in n.inputs  do collect_pin_bounded(g, p, &seen, &out, add_b)
		case .Odin_Function_Node:
			for p in n.inputs  do collect_pin_bounded(g, p, &seen, &out, add_b)
			for p in n.outputs do collect_pin_bounded(g, p, &seen, &out, add_b)
		}
	}
	return out[:]
}

@(private = "file")
_v2_emit_state_struct_decl :: proc(g: ^engine.Visual_Graph, state_name: string = "State", allocator := context.temp_allocator) -> string {
	b := strings.builder_make(0, 256, allocator)
	sn := state_name != "" ? state_name : "State"
	fmt.sbprintf(&b, "%s :: struct {{\n", sn)
	if len(g.variables) == 0 {
		strings.write_string(&b, "\t// Add persistent fields via My Blueprint -> Structs & Fields or right here.\n")
	}
	used_fields := make(map[string]bool, len(g.variables) + 8, context.temp_allocator)
	if (g.domain == .Anim_Motion || _v2_graph_has_rig_eval_node(g)) && _v2_graph_has_nonzero_state_defaults(g) {
		strings.write_string(&b, "\t_inited: bool `hide`,\n")
		used_fields["_inited"] = true
	}
	if _v2_active_delay_caps != nil {
		for cap_e in _v2_active_delay_caps.all_caps {
			if used_fields[cap_e.field_name] do continue
			used_fields[cap_e.field_name] = true
			fmt.sbprintf(&b, "\t%s: %s `hide`,\n", cap_e.field_name, cap_e.odin_type)
		}
	}
	for v in g.variables {
		vname := v.is_using && v.name == "_" ? "_" : _sanitize_unique_ident(v.name, &used_fields, context.temp_allocator)
		using_pref := v.is_using ? "using " : ""
		vtype := engine.vg_var_odin_type_ex(g, v, context.temp_allocator)
		tags := strings.builder_make(context.temp_allocator)
		if !v.instance_editable && !strings.has_prefix(v.name, "_") {
			strings.write_string(&tags, "hide")
		}
		if engine.vg_resolve_container_kind(v) == .Single {
			if v.pin_type == .Float && _finite_f32(v.default_f32) != 0 {
				if strings.builder_len(tags) > 0 do strings.write_byte(&tags, ' ')
				fmt.sbprintf(&tags, "default:\"%g\"", _finite_f32(v.default_f32))
			} else if v.pin_type == .F64 && !math.is_nan(v.default_f64) && !math.is_inf(v.default_f64, 0) && v.default_f64 != 0 {
				if strings.builder_len(tags) > 0 do strings.write_byte(&tags, ' ')
				fmt.sbprintf(&tags, "default:\"%g\"", v.default_f64)
			} else if (v.pin_type == .Int || v.pin_type == .I8 || v.pin_type == .I16) && v.default_int != 0 {
				if strings.builder_len(tags) > 0 do strings.write_byte(&tags, ' ')
				fmt.sbprintf(&tags, "default:\"%d\"", v.default_int)
			} else if v.pin_type == .Int64 && v.default_i64 != 0 {
				if strings.builder_len(tags) > 0 do strings.write_byte(&tags, ' ')
				fmt.sbprintf(&tags, "default:\"%d\"", v.default_i64)
			} else if (v.pin_type == .U8 || v.pin_type == .U16 || v.pin_type == .U32 || v.pin_type == .U64) && v.default_u64 != 0 {
				if strings.builder_len(tags) > 0 do strings.write_byte(&tags, ' ')
				fmt.sbprintf(&tags, "default:\"%d\"", v.default_u64)
			} else if v.pin_type == .Bool && v.default_bool {
				if strings.builder_len(tags) > 0 do strings.write_byte(&tags, ' ')
				strings.write_string(&tags, "default:\"true\"")
			} else if v.pin_type == .Vec2 && v.default_vec2 != {} {
				if strings.builder_len(tags) > 0 do strings.write_byte(&tags, ' ')
				fmt.sbprintf(&tags, "default:\"%g,%g\"", _finite_f32(v.default_vec2.x), _finite_f32(v.default_vec2.y))
			} else if v.pin_type == .Vec3 && v.default_vec3 != {} {
				if strings.builder_len(tags) > 0 do strings.write_byte(&tags, ' ')
				fmt.sbprintf(&tags, "default:\"%g,%g,%g\"", _finite_f32(v.default_vec3.x), _finite_f32(v.default_vec3.y), _finite_f32(v.default_vec3.z))
			} else if (v.pin_type == .Vec4 || v.pin_type == .Quat) && v.default_vec4 != {} {
				if strings.builder_len(tags) > 0 do strings.write_byte(&tags, ' ')
				fmt.sbprintf(&tags, "default:\"%g,%g,%g,%g\"", _finite_f32(v.default_vec4.x), _finite_f32(v.default_vec4.y), _finite_f32(v.default_vec4.z), _finite_f32(v.default_vec4.w))
			} else if (v.pin_type == .String || v.pin_type == .Asset) && v.default_str != "" {
				if strings.builder_len(tags) > 0 do strings.write_byte(&tags, ' ')
				fmt.sbprintf(&tags, "default:%q", v.default_str)
			} else if v.pin_type == .Gameplay_Tag && (v.default_str != "" || v.default_u64 != 0) {
				if strings.builder_len(tags) > 0 do strings.write_byte(&tags, ' ')
				if v.default_str != "" {
					fmt.sbprintf(&tags, "default:%q", v.default_str)
				} else {
					fmt.sbprintf(&tags, "default:\"%d\"", v.default_u64)
				}
			} else if (v.pin_type == .Enum_U8 || v.pin_type == .BitSet_U8) && (v.default_str != "" || v.default_u64 != 0 || v.default_int != 0) {
				if strings.builder_len(tags) > 0 do strings.write_byte(&tags, ' ')
				if v.default_str != "" {
					fmt.sbprintf(&tags, "default:%q", v.default_str)
				} else if v.default_u64 != 0 {
					if v.pin_type == .Enum_U8 && engine.vg_enum_is_signed(g, v.custom_type_name) {
						fmt.sbprintf(&tags, "default:\"%d\"", transmute(i64)v.default_u64)
					} else {
						fmt.sbprintf(&tags, "default:\"%d\"", v.default_u64)
					}
				} else {
					fmt.sbprintf(&tags, "default:\"%d\"", v.default_int)
				}
			}
		} else if v.pin_type == .Float && len(v.default_f32_list) > 0 {
			if strings.builder_len(tags) > 0 do strings.write_byte(&tags, ' ')
			strings.write_string(&tags, "default:\"")
			for fv, fi in v.default_f32_list {
				if fi > 0 do strings.write_byte(&tags, ',')
				fmt.sbprintf(&tags, "%g", _finite_f32(fv))
			}
			strings.write_byte(&tags, '"')
		}
		if strings.builder_len(tags) > 0 {
			tag_str := strings.to_string(tags)
			if strings.index_byte(tag_str, '`') >= 0 {
				fmt.sbprintf(&b, "\t%s%s: %s %q,\n", using_pref, vname, vtype, tag_str)
			} else {
				fmt.sbprintf(&b, "\t%s%s: %s `%s`,\n", using_pref, vname, vtype, tag_str)
			}
		} else {
			fmt.sbprintf(&b, "\t%s%s: %s,\n", using_pref, vname, vtype)
		}
	}
	strings.write_string(&b, "}")
	return strings.to_string(b)
}

@(private = "file")
_v2_ident_used_in_src :: proc(src, ident: string, require_pkg_member: bool = false) -> bool {
	if ident == "" || src == "" do return false
	is_id :: #force_inline proc(c: byte) -> bool {
		return (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '_'
	}
	n := len(src)
	i := 0
	for i < n {
		ch := src[i]
		// Skip `//` line comments
		if ch == '/' && i + 1 < n && src[i + 1] == '/' {
			i += 2
			for i < n && src[i] != '\n' do i += 1
			continue
		}
		// Skip nested Odin `/* ... */` block comments
		if ch == '/' && i + 1 < n && src[i + 1] == '*' {
			depth := 1
			i += 2
			for i < n && depth > 0 {
				if src[i] == '/' && i + 1 < n && src[i + 1] == '*' {
					depth += 1
					i += 2
				} else if src[i] == '*' && i + 1 < n && src[i + 1] == '/' {
					depth -= 1
					i += 2
				} else {
					i += 1
				}
			}
			continue
		}
		// Skip raw backtick strings `` `...` ``
		if ch == '`' {
			i += 1
			for i < n && src[i] != '`' do i += 1
			if i < n do i += 1
			continue
		}
		// Skip quoted string / rune literals (`"..."` / `'...'`)
		if ch == '"' || ch == '\'' {
			q := ch
			i += 1
			for i < n && src[i] != q {
				if src[i] == '\\' && i + 1 < n {
					i += 2
				} else {
					i += 1
				}
			}
			if i < n do i += 1
			continue
		}
		if i + len(ident) <= n && src[i:i + len(ident)] == ident {
			prev_ok := i == 0 || (!is_id(src[i - 1]) && src[i - 1] != '.')
			end_i := i + len(ident)
			next_ok := end_i == n || !is_id(src[end_i])
			if prev_ok && next_ok {
				if !require_pkg_member do return true
				if end_i + 1 < n && src[end_i] == '.' && is_id(src[end_i + 1]) {
					m_s := end_i + 1
					m_e := m_s
					for m_e < n && is_id(src[m_e]) do m_e += 1
					// Exclude 1-letter vector swizzles (`.x`/`.y`/`.z`/`.w`/`.r`/`.g`/`.b`/`.a`) so `move: [2]f32; move.x` never imports `haati:engine/move`!
					if m_e - m_s > 1 {
						return true
					}
					mc := src[m_s]
					if mc != 'x' && mc != 'y' && mc != 'z' && mc != 'w' && mc != 'r' && mc != 'g' && mc != 'b' && mc != 'a' {
						return true
					}
				}
			}
		}
		i += 1
	}
	return false
}

@(private = "file")
_v2_odin_fn_has_input_named :: proc(n: ^engine.VG_Node, ident: string) -> bool {
	if n == nil do return false
	for p in n.inputs {
		if p.pin_type == .Exec || p.split_parent_name != "" do continue
		if sanitize_odin_ident(p.name, context.temp_allocator) == ident do return true
	}
	return false
}

@(private = "file")
_v2_odin_fn_implicit_args :: proc(g: ^engine.Visual_Graph, n: ^engine.VG_Node) -> (need_st, need_self, need_dt: bool) {
	if n == nil || engine.vg_is_inline_odin_stmt_node(n) do return false, false, false
	if g != nil && len(g.variables) > 0 && !_v2_odin_fn_has_input_named(n, "st") && _v2_ident_used_in_src(n.odin_body, "st") {
		need_st = true
	}
	if !_v2_odin_fn_has_input_named(n, "self") && _v2_ident_used_in_src(n.odin_body, "self") {
		need_self = true
	}
	if !_v2_odin_fn_has_input_named(n, "dt") && _v2_ident_used_in_src(n.odin_body, "dt") {
		need_dt = true
	}
	return
}

@(private = "file")
_v2_emit_odin_fn_node_decl :: proc(g: ^engine.Visual_Graph, n: ^engine.VG_Node, state_sym: string = "State", allocator := context.temp_allocator) -> string {
	b := strings.builder_make(0, 256, allocator)
	if n.is_pure {
		strings.write_string(&b, "@(pure)\n")
	} else {
		strings.write_string(&b, "@(node)\n")
	}
	fn_name := sanitize_odin_ident(n.title, context.temp_allocator)
	fmt.sbprintf(&b, "%s :: proc(", fn_name)
	first_in := true
	need_st, need_self, need_dt := _v2_odin_fn_implicit_args(g, n)
	if need_st   { fmt.sbprintf(&b, "st: ^%s", state_sym != "" ? state_sym : "State"); first_in = false }
	if need_self { if !first_in do strings.write_string(&b, ", "); strings.write_string(&b, "self: hot.Hot_Entity"); first_in = false }
	if need_dt   { if !first_in do strings.write_string(&b, ", "); strings.write_string(&b, "dt: f32"); first_in = false }
	for p in n.inputs {
		if p.pin_type == .Exec || p.split_parent_name != "" do continue
		if !first_in do strings.write_string(&b, ", ")
		first_in = false
		pname := sanitize_odin_ident(p.name, context.temp_allocator)
		ptype := _pin_odin_type_in_graph(g, p, context.temp_allocator)
		if p.pass_mode == .By_Reference {
			fmt.sbprintf(&b, "%s: ^%s", pname, ptype)
		} else {
			fmt.sbprintf(&b, "%s: %s", pname, ptype)
		}
	}
	strings.write_byte(&b, ')')

	ret_pins := make([dynamic]engine.VG_Pin_Def, 0, len(n.outputs), context.temp_allocator)
	for p in n.outputs {
		if p.pin_type != .Exec && p.split_parent_name == "" {
			append(&ret_pins, p)
		}
	}
	if len(ret_pins) == 1 {
		rp := ret_pins[0]
		rname := sanitize_odin_ident(rp.name, context.temp_allocator)
		rtype := _pin_odin_type_in_graph(g, rp, context.temp_allocator)
		if rp.pass_mode == .By_Reference do rtype = fmt.tprintf("^%s", rtype)
		if rname == "" || rname == "unnamed" {
			fmt.sbprintf(&b, " -> %s", rtype)
		} else {
			fmt.sbprintf(&b, " -> (%s: %s)", rname, rtype)
		}
	} else if len(ret_pins) > 1 {
		strings.write_string(&b, " -> (")
		for rp, ri in ret_pins {
			if ri > 0 do strings.write_string(&b, ", ")
			rtype := _pin_odin_type_in_graph(g, rp, context.temp_allocator)
			if rp.pass_mode == .By_Reference do rtype = fmt.tprintf("^%s", rtype)
			fmt.sbprintf(&b, "%s: %s", sanitize_odin_ident(rp.name, context.temp_allocator), rtype)
		}
		strings.write_byte(&b, ')')
	}

	strings.write_string(&b, " {\n")
	in_raw_str := false
	in_block_comment := 0
	for ln in strings.split_lines(n.odin_body, context.temp_allocator) {
		tr := strings.trim_suffix(ln, "\r")
		if in_raw_str {
			// Inside a multiline raw backtick literal: NEVER inject leading `\t` or drop blank lines!
			strings.write_string(&b, tr)
			strings.write_byte(&b, '\n')
		} else if len(strings.trim_space(tr)) > 0 {
			fmt.sbprintf(&b, "\t%s\n", tr)
		}
		// Advance raw-string / block-comment state across `tr`
		i := 0
		for i < len(tr) {
			ch := tr[i]
			if in_raw_str {
				if ch == '`' do in_raw_str = false
				i += 1
				continue
			}
			if in_block_comment > 0 {
				if ch == '/' && i + 1 < len(tr) && tr[i + 1] == '*' {
					in_block_comment += 1; i += 2
				} else if ch == '*' && i + 1 < len(tr) && tr[i + 1] == '/' {
					in_block_comment -= 1; i += 2
				} else {
					i += 1
				}
				continue
			}
			if ch == '/' && i + 1 < len(tr) && tr[i + 1] == '/' {
				break
			}
			if ch == '/' && i + 1 < len(tr) && tr[i + 1] == '*' {
				in_block_comment += 1; i += 2; continue
			}
			if ch == '"' || ch == '\'' {
				q := ch
				i += 1
				for i < len(tr) && tr[i] != q {
					if tr[i] == '\\' && i + 1 < len(tr) do i += 2
					else do i += 1
				}
				if i < len(tr) do i += 1
				continue
			}
			if ch == '`' {
				in_raw_str = true
			}
			i += 1
		}
	}
	strings.write_string(&b, "}")
	return strings.to_string(b)
}

@(private = "file")
_V2_Named_Decl :: struct {
	root_uid: int,
	name:     string,
	code:     string,
}

@(private = "file")
_v2_is_tunnel_owned_body_card :: proc(g: ^engine.Visual_Graph, n: ^engine.VG_Node) -> bool {
	if g == nil || n == nil || n.kind != .Odin_Function_Node || n.owner_proc == "" do return false
	entry := engine.vg_find_custom_proc_node(g, n.owner_proc)
	return entry != nil && entry.proc_use_odin_body
}

// Unified, cycle-safe fixed-point pass computing `(needs_st, needs_self, needs_dt)` for EVERY
// enabled `Custom_Proc_Entry` (covering tunnel subgraphs, standalone EventGraph entries, pure
// tunnels, Odin-body tunnels, and recursive/mutually-recursive `Call_Blueprint_Proc` graphs!).
@(private = "file")
_v2_compute_custom_proc_implicit_params :: proc(g: ^engine.Visual_Graph, allocator := context.temp_allocator) -> _V2_Implicit_Params {
	res := _V2_Implicit_Params{
		needs_st   = make(map[string]bool, 8, allocator),
		needs_self = make(map[string]bool, 8, allocator),
		needs_dt   = make(map[string]bool, 8, allocator),
	}
	if g == nil do return res

	// Set active table BEFORE scanning bodies so `.Call_Blueprint_Proc` reads O(1) from `res`
	// and can NEVER trigger infinite mutual recursion on cyclic pure/exec Blueprint procs!
	prev_imp := _v2_active_implicit
	_v2_active_implicit = &res
	defer _v2_active_implicit = prev_imp

	all_custom_pnms := make([dynamic]string, 0, 8, context.temp_allocator)
	for &n in g.nodes {
		if n.kind != .Custom_Proc_Entry || !n.enabled || n.inline_parent_uid != 0 do continue
		pnm := sanitize_odin_ident(n.hot_proc_target != "" ? n.hot_proc_target : n.title, context.temp_allocator)
		if pnm != "" do append(&all_custom_pnms, pnm)
	}

	callees := make(map[string][dynamic]string, len(all_custom_pnms) + 1, context.temp_allocator)

	// Pass 1: Direct reachability + single-pass direct body scan per Custom_Proc_Entry
	for &n in g.nodes {
		if n.kind != .Custom_Proc_Entry || !n.enabled || n.inline_parent_uid != 0 do continue
		raw_nm := n.hot_proc_target != "" ? n.hot_proc_target : n.title
		pnm := sanitize_odin_ident(raw_nm, context.temp_allocator)
		if pnm == "" do continue
		key := strings.clone(pnm, allocator)

		reach := _v2_collect_reachable_uids(g, n.uid, raw_nm, context.temp_allocator)
		c_list := make([dynamic]string, 0, 4, context.temp_allocator)
		direct_st := len(g.variables) > 0 && (!n.code_authored || !n.lifted_no_state_param)

		entry_has_st_param := false
		for oi in 2 ..< len(n.outputs) {
			if n.outputs[oi].split_parent_name != "" do continue
			if sanitize_odin_ident(n.outputs[oi].name, context.temp_allocator) == "st" {
				entry_has_st_param = true
				break
			}
		}

		has_state_struct := len(g.variables) > 0 || (_v2_active_delay_caps != nil && len(_v2_active_delay_caps.all_caps) > 0)
		for uid in reach {
			nd := engine.vg_find_node(g, uid)
			if nd == nil || !nd.enabled do continue
			if has_state_struct && !entry_has_st_param && !direct_st {
				#partial switch nd.kind {
				case .Get_Variable, .Set_Variable, .Array_Op:
					if engine.vg_find_var_index(g, nd.var_name != "" ? nd.var_name : nd.target_var_or_type) >= 0 {
						direct_st = true
					}
				case .For_Loop:
					if (nd.for_mode == .For_In_Value || nd.for_mode == .For_In_Ref) && engine.vg_find_var_index(g, nd.target_var_or_type) >= 0 {
						direct_st = true
					}
				case .Odin_Function_Node:
					if _v2_ident_used_in_src(nd.odin_body, "st") do direct_st = true
				case .Math_Expr:
					if _v2_ident_used_in_src(nd.math_expr, "st") do direct_st = true
				case .Delay_Timer:
					if _v2_active_delay_caps != nil && (len(_v2_active_delay_caps.by_delay[nd.uid]) > 0 || _v2_active_delay_caps.dur_cap_delay[nd.uid]) {
						direct_st = true
					}
				}
				if !direct_st {
					for p in nd.inputs {
						be := strings.trim_space(p.bound_expr)
						if be != "" && _v2_ident_used_in_src(be, "st") {
							direct_st = true
							break
						}
					}
				}
			}
			if nd.kind == .Call_Blueprint_Proc {
				cnm := sanitize_odin_ident(nd.hot_proc_target != "" ? nd.hot_proc_target : "On_Action", context.temp_allocator)
				if cnm != "" && cnm != pnm do append(&c_list, cnm)
			}
		}

		body_src := ""
		if n.proc_use_odin_body {
			raw_body := n.odin_body
			for &sub_n in g.nodes {
				if sub_n.kind == .Odin_Function_Node && sub_n.owner_proc == raw_nm && strings.trim_space(sub_n.odin_body) != "" {
					raw_body = sub_n.odin_body
					break
				}
			}
			body_src = raw_body
			if has_state_struct && !entry_has_st_param && _v2_ident_used_in_src(raw_body, "st") do direct_st = true
			for other_pnm in all_custom_pnms {
				if other_pnm != pnm && _v2_ident_used_in_src(raw_body, other_pnm) {
					append(&c_list, other_pnm)
				}
			}
		} else if rn := engine.vg_find_proc_return_node(g, raw_nm); rn != nil && n.is_pure {
			rb := strings.builder_make(0, 64, context.temp_allocator)
			hoisted := make(map[int]bool, 4, context.temp_allocator)
			_v2_hoist_multi_ret_pure_deps(&rb, g, rn, "\t", &hoisted, 0, &reach)
			for pi in 0 ..< len(rn.inputs) {
				if rn.inputs[pi].pin_type == .Exec || rn.inputs[pi].split_parent_name != "" do continue
				strings.write_string(&rb, _v2_clean_input_expr(g, rn, pi, 0))
				strings.write_byte(&rb, ' ')
			}
			body_src = strings.to_string(rb)
		} else {
			first_uid := 0
			for w in g.wires do if w.from_uid == n.uid && w.from_pin == 1 { first_uid = w.to_uid; break }
			if first_uid > 0 {
				body_b := strings.builder_make(0, 128, context.temp_allocator)
				vis := make(map[int]bool, 16, context.temp_allocator)
				_v2_emit_clean_exec_chain(&body_b, g, first_uid, "\t", &vis, 0)
				body_src = strings.to_string(body_b)
			}
		}

		// Mirror `Custom_Proc_Entry` emission verbatim so callsite & definition ALWAYS agree on `st`!
		if !direct_st && has_state_struct && !entry_has_st_param && _v2_ident_used_in_src(body_src, "st") {
			direct_st = true
		}
		if direct_st do res.needs_st[key] = true
		if !_v2_custom_proc_has_user_param(g, pnm, "self") && _v2_ident_used_in_src(body_src, "self") {
			res.needs_self[key] = true
		}
		if !_v2_custom_proc_has_user_param(g, pnm, "dt") && _v2_ident_used_in_src(body_src, "dt") {
			res.needs_dt[key] = true
		}
		callees[key] = c_list
	}

	// Pass 2: Bounded fixed-point closure across all `.Call_Blueprint_Proc` edges (O(V*E), cycle-safe).
	has_state_struct_global := len(g.variables) > 0 || (_v2_active_delay_caps != nil && len(_v2_active_delay_caps.all_caps) > 0)
	max_iters := max(len(all_custom_pnms), 1)
	for _ in 0 ..< max_iters {
		changed := false
		for pnm, c_list in callees {
			for cnm in c_list {
				if has_state_struct_global && res.needs_st[cnm] && !res.needs_st[pnm] && !_v2_custom_proc_has_user_param(g, pnm, "st") {
					res.needs_st[pnm] = true
					changed = true
				}
				if res.needs_self[cnm] && !res.needs_self[pnm] && !_v2_custom_proc_has_user_param(g, pnm, "self") {
					res.needs_self[pnm] = true
					changed = true
				}
				if res.needs_dt[cnm] && !res.needs_dt[pnm] && !_v2_custom_proc_has_user_param(g, pnm, "dt") {
					res.needs_dt[pnm] = true
					changed = true
				}
			}
		}
		if !changed do break
	}

	return res
}

@(private = "file")
_v2_custom_proc_has_user_param :: proc(g: ^engine.Visual_Graph, proc_name, param_name: string) -> bool {
	if g == nil || proc_name == "" || param_name == "" do return false
	for &en in g.nodes {
		if en.kind != .Custom_Proc_Entry || en.inline_parent_uid != 0 do continue
		en_nm := sanitize_odin_ident(en.hot_proc_target != "" ? en.hot_proc_target : en.title, context.temp_allocator)
		if en_nm != proc_name do continue
		for oi in 2 ..< len(en.outputs) {
			if en.outputs[oi].split_parent_name == "" && sanitize_odin_ident(en.outputs[oi].name, context.temp_allocator) == param_name {
				return true
			}
		}
	}
	return false
}

// Single source of truth for deduplicated `Custom_Proc_Entry` parameter names shared by both
// procedure signatures (`_v2_build_event_decls`) and parameter reads (`_v2_clean_pure_expr`),
// guaranteeing body references never drift from disambiguated parameter names (`val`, `val_2`, `st_2`).
@(private = "file")
_v2_custom_proc_param_name :: proc(g: ^engine.Visual_Graph, n: ^engine.VG_Node, out_pin: int, allocator := context.temp_allocator) -> string {
	if n == nil || out_pin < 2 || out_pin >= len(n.outputs) do return "0"
	used := make(map[string]bool, len(n.outputs) + 4, context.temp_allocator)
	pnm := sanitize_odin_ident(n.hot_proc_target != "" ? n.hot_proc_target : n.title, context.temp_allocator)
	takes_st := false
	needs_self := false
	needs_dt := false
	if _v2_active_implicit != nil {
		takes_st   = _v2_active_implicit.needs_st[pnm]
		needs_self = _v2_active_implicit.needs_self[pnm]
		needs_dt   = _v2_active_implicit.needs_dt[pnm]
	} else if g != nil {
		takes_st = len(g.variables) > 0 && (!n.code_authored || !n.lifted_no_state_param)
	}
	if takes_st   do used["st"]   = true
	custom_has_self := false
	custom_has_dt := false
	for oi in 2 ..< len(n.outputs) {
		if n.outputs[oi].split_parent_name != "" do continue
		snm := sanitize_odin_ident(n.outputs[oi].name, context.temp_allocator)
		if snm == "self" do custom_has_self = true
		if snm == "dt"   do custom_has_dt = true
	}
	if !custom_has_self && needs_self do used["self"] = true
	if !custom_has_dt && needs_dt do used["dt"] = true
	for oi in 2 ..< len(n.outputs) {
		op := n.outputs[oi]
		if op.pin_type == .Exec || op.pin_type == .Delegate || op.split_parent_name != "" do continue
		p_ident := _sanitize_unique_ident(op.name, &used, oi == out_pin ? allocator : context.temp_allocator)
		if oi == out_pin do return p_ident
	}
	return sanitize_odin_ident(n.outputs[out_pin].name, allocator)
}

@(private = "file")
_v2_build_event_decls :: proc(
	g:                    ^engine.Visual_Graph,
	kind:                 engine.VG_Node_Kind,
	ev_tag, proc_nm, state_sym: string,
	start_pin:            int,
	pref:                 string,
	out:                  ^[dynamic]_V2_Named_Decl,
	used_names:           ^map[string]bool,
	preserved_disabled:   ^map[string]bool,
	proc_needs_self:      map[string]bool = nil,
	emitted_async_delays: ^map[int]bool = nil,
) {
	for &n in g.nodes {
		if n.kind != kind || n.inline_parent_uid != 0 do continue
		base_pnm := proc_nm != "" ? proc_nm : sanitize_odin_ident(n.hot_proc_target != "" ? n.hot_proc_target : n.title, context.temp_allocator)
		pnm := (pref != "" && proc_nm != "") ? fmt.tprintf("%s_%s", pref, base_pnm) : base_pnm
		if n.code_authored && n.hot_proc_target != "" {
			pnm = n.hot_proc_target
		}
		if used_names != nil {
			if used_names^[pnm] {
				pnm = fmt.tprintf("%s_%d", pnm, n.uid)
			}
			used_names^[pnm] = true
		}
		if !n.enabled {
			if preserved_disabled != nil do preserved_disabled^[pnm] = true
			continue
		}

		body_b := strings.builder_make(0, 256, context.temp_allocator)
		ret_node := kind == .Custom_Proc_Entry ? engine.vg_find_proc_return_node(g, base_pnm) : nil
		if kind == .Custom_Proc_Entry && n.proc_use_odin_body {
			// Lossless Odin-Body Tunnel preservation: emit the verbatim Odin body (preferring any
			// live interior Scoped Odin Body Card if present, otherwise `n.odin_body`) so arbitrary
			// Odin logic (nil/pointer checks, multi-returns, defers, loops) is NEVER wiped to `return false`!
			raw_body := n.odin_body
			for &sub_n in g.nodes {
				if sub_n.kind == .Odin_Function_Node && sub_n.owner_proc == base_pnm && strings.trim_space(sub_n.odin_body) != "" {
					raw_body = sub_n.odin_body
					break
				}
			}
			in_raw_backtick := false
			for raw_ln in strings.split_lines(raw_body, context.temp_allocator) {
				ln := strings.trim_suffix(raw_ln, "\r")
				if in_raw_backtick {
					strings.write_string(&body_b, ln)
					strings.write_byte(&body_b, '\n')
				} else if strings.trim_space(ln) == "" {
					strings.write_byte(&body_b, '\n')
				} else {
					fmt.sbprintf(&body_b, "\t%s\n", ln)
				}
				in_raw_backtick = core.odin_advance_backtick_state(ln, in_raw_backtick)
			}
		} else if ret_node != nil && n.is_pure {
			// Pure returning Procedure Tunnel: hoist any multi-return pure deps, then emit `return <expr0>, <expr1>`!
			hoisted := make(map[int]bool, 4, context.temp_allocator)
			scope_reach := _v2_collect_reachable_uids(g, n.uid, base_pnm, context.temp_allocator)
			_v2_hoist_multi_ret_pure_deps(&body_b, g, ret_node, "\t", &hoisted, 0, &scope_reach)
			rb := strings.builder_make(0, 64, context.temp_allocator)
			rc := 0
			for pi in 0 ..< len(ret_node.inputs) {
				if ret_node.inputs[pi].pin_type == .Exec || ret_node.inputs[pi].split_parent_name != "" do continue
				if rc > 0 do strings.write_string(&rb, ", ")
				strings.write_string(&rb, _v2_clean_input_expr(g, ret_node, pi, 0))
				rc += 1
			}
			if rc > 0 {
				fmt.sbprintf(&body_b, "\treturn %s\n", strings.to_string(rb))
			}
		} else {
			first_uid := 0
			for w in g.wires do if w.from_uid == n.uid && w.from_pin == start_pin { first_uid = w.to_uid; break }
			vis := make(map[int]bool, 16, context.temp_allocator)
			hoisted_refs := make(map[int]bool, 4, context.temp_allocator)
			prev_hr := _v2_active_hoisted_ref_loops
			_v2_active_hoisted_ref_loops = &hoisted_refs
			_v2_emit_clean_exec_chain(&body_b, g, first_uid, "\t", &vis, 0, proc_needs_self, nil, nil, nil, "", false, pref, kind == .Event_Tick, emitted_async_delays)
			_v2_active_hoisted_ref_loops = prev_hr
		}
		body_str := strings.to_string(body_b)

		sig_b := strings.builder_make(0, 96, context.temp_allocator)
		add_arg :: proc(sb: ^strings.Builder, arg: string) {
			if strings.builder_len(sb^) > 0 do strings.write_string(sb, ", ")
			strings.write_string(sb, arg)
		}
		used_params := make(map[string]bool, 8, context.temp_allocator)
		custom_has_st   := false
		custom_has_self := false
		custom_has_dt   := false
		if kind == .Custom_Proc_Entry {
			for oi in 2 ..< len(n.outputs) {
				if n.outputs[oi].split_parent_name != "" do continue
				snm := sanitize_odin_ident(n.outputs[oi].name, context.temp_allocator)
				if snm == "st"   do custom_has_st   = true
				if snm == "self" do custom_has_self = true
				if snm == "dt"   do custom_has_dt   = true
			}
		}
		takes_st := len(g.variables) > 0 || _v2_ident_used_in_src(body_str, "st")
		if kind == .Custom_Proc_Entry {
			cp_name := n.hot_proc_target != "" ? n.hot_proc_target : n.title
			takes_st = _v2_custom_proc_takes_state(g, cp_name) || (!custom_has_st && _v2_ident_used_in_src(body_str, "st"))
		}
		if takes_st {
			add_arg(&sig_b, fmt.tprintf("st: ^%s", state_sym))
			used_params["st"] = true
		}
		if !custom_has_self && (_v2_ident_used_in_src(body_str, "self") || (kind == .Custom_Proc_Entry && proc_needs_self != nil && (proc_needs_self[base_pnm] || proc_needs_self[pnm]))) {
			add_arg(&sig_b, "self: hot.Hot_Entity")
			used_params["self"] = true
		}
		if kind == .Event_Tick || (!custom_has_dt && (_v2_ident_used_in_src(body_str, "dt") || (kind == .Custom_Proc_Entry && _v2_custom_proc_needs_dt(g, pnm)))) {
			add_arg(&sig_b, "dt: f32")
			used_params["dt"] = true
		}
		if kind == .Event_On_Trigger || kind == .Event_On_Overlap_Enter || kind == .Event_On_Overlap_Exit {
			add_arg(&sig_b, "other: hot.Hot_Entity")
			used_params["other"] = true
		}
		if kind == .Event_On_Hit {
			add_arg(&sig_b, "other: hot.Hot_Entity")
			add_arg(&sig_b, "point: [3]f32")
			add_arg(&sig_b, "normal: [3]f32")
			add_arg(&sig_b, "impulse: f32")
			used_params["other"] = true
			used_params["point"] = true
			used_params["normal"] = true
			used_params["impulse"] = true
		}
		if kind == .Custom_Proc_Entry {
			for oi in 2 ..< len(n.outputs) {
				op := n.outputs[oi]
				if op.pin_type == .Exec || op.pin_type == .Delegate || op.split_parent_name != "" do continue
				p_ident := _sanitize_unique_ident(op.name, &used_params, context.temp_allocator)
				p_type  := _pin_odin_type_in_graph(g, op, context.temp_allocator)
				if op.pass_mode == .By_Reference {
					add_arg(&sig_b, fmt.tprintf("%s: ^%s", p_ident, p_type))
				} else {
					add_arg(&sig_b, fmt.tprintf("%s: %s", p_ident, p_type))
				}
			}
		}

		// Build optional Odin return tuple `-> (r0: T0, ...)` if this procedure has a `.Proc_Return` tunnel exit!
		ret_sig := ""
		if ret_node != nil {
			rsb := strings.builder_make(0, 64, context.temp_allocator)
			rc := 0
			for rp in ret_node.inputs {
				if rp.pin_type == .Exec || rp.pin_type == .Delegate || rp.split_parent_name != "" do continue
				if rc > 0 do strings.write_string(&rsb, ", ")
				base_r := rp.name != "" ? rp.name : "result"
				r_id := _sanitize_unique_ident(base_r, &used_params, context.temp_allocator)
				r_ty := _pin_odin_type_in_graph(g, rp, context.temp_allocator)
				if rp.pass_mode == .By_Reference do r_ty = fmt.tprintf("^%s", r_ty)
				fmt.sbprintf(&rsb, "%s: %s", r_id, r_ty)
				rc += 1
			}
			if rc > 0 {
				ret_sig = fmt.tprintf(" -> (%s)", strings.to_string(rsb))
			}
		}

		attr_line := (ret_node != nil && (len(ret_sig) > 0 || n.is_pure)) \
			? (n.is_pure ? "@(bp_tunnel, pure)" : "@(bp_tunnel)") \
			: fmt.tprintf("@(event = %q)", ev_tag)
		decl_s := fmt.tprintf("%s\n%s :: proc(%s)%s {{\n%s}}", attr_line, pnm, strings.to_string(sig_b), ret_sig, body_str)
		append(out, _V2_Named_Decl{root_uid = n.uid, name = pnm, code = decl_s})
	}
}

@(private = "file")
_struct_field_odin_type :: #force_inline proc(g: ^engine.Visual_Graph, f: engine.VG_Struct_Field, allocator := context.temp_allocator) -> string {
	return engine.vg_struct_field_odin_type(g, f, allocator)
}

// Emits clean, 100% pure idiomatic `.odin` V2 source (zero ABI glue, zero JSON).
// When `existing_odin` is non-empty, non-destructively patches only modified `State`
// and graph procs so user comments, imports, and hand-written helpers stay intact!
// `package_name` overrides the `package <name>` header (normally resolved from the
// target folder / sibling `.odin` files via `engine.expected_odin_package_for_dir`).
// `sym_prefix` qualifies `State`/`on_init`/`on_tick` when sibling `.odin` files in the
// same folder already declare those names, preventing duplicate-symbol compile errors.
transpile_graph_to_clean_v2_odin :: proc(
	g:             ^engine.Visual_Graph,
	existing_odin: string = "",
	allocator := context.allocator,
	package_name:  string = "",
	sym_prefix:    string = "",
) -> string {
	resolved_pkg := engine.sanitize_odin_package_ident(package_name, context.temp_allocator, preserve_case = true)
	if resolved_pkg == "" && g != nil && g.package_target != "" {
		resolved_pkg = engine.sanitize_odin_package_ident(g.package_target, context.temp_allocator, preserve_case = true)
	}
	if resolved_pkg == "" do resolved_pkg = "blueprint"
	if g == nil do return fmt.aprintf("package %s\n", resolved_pkg, allocator = allocator)

	clean_pref := sym_prefix != "" ? sanitize_odin_ident(sym_prefix, context.temp_allocator) : ""
	state_sym  := sanitize_odin_ident(engine.vg_primary_state_name(g), context.temp_allocator)
	if state_sym == "" do state_sym = "State"
	if clean_pref != "" && g.primary_state_name == "" {
		state_sym = fmt.tprintf("%s_State", clean_pref)
	}
	if strings.trim_space(existing_odin) != "" && !engine.vg_has_odin_struct_decl(existing_odin, state_sym) && engine.vg_has_odin_struct_decl(existing_odin, "State") {
		state_sym = "State"
	}

	delay_caps := _v2_collect_async_delay_caps(g, context.temp_allocator)
	prev_dc := _v2_active_delay_caps
	_v2_active_delay_caps = &delay_caps
	defer _v2_active_delay_caps = prev_dc
	imp_params := _v2_compute_custom_proc_implicit_params(g, context.temp_allocator)
	prev_imp := _v2_active_implicit
	_v2_active_implicit = &imp_params
	defer _v2_active_implicit = prev_imp
	// Ensure custom procs (and their custom-proc callers) that save async Delay_Timer captures onto `State`
	// receive `st: ^State` even on 0-variable graphs so call sites and definitions match in arity!
	if len(delay_caps.all_caps) > 0 {
		for &cn in g.nodes {
			if cn.kind != .Custom_Proc_Entry || !cn.enabled || cn.inline_parent_uid != 0 do continue
			raw_nm := cn.hot_proc_target != "" ? cn.hot_proc_target : cn.title
			pnm := sanitize_odin_ident(raw_nm, context.temp_allocator)
			if pnm == "" || imp_params.needs_st[pnm] do continue
			reach := _v2_collect_reachable_uids(g, cn.uid, raw_nm, context.temp_allocator)
			for uid in reach {
				if len(delay_caps.by_delay[uid]) > 0 || delay_caps.dur_cap_delay[uid] {
					imp_params.needs_st[pnm] = true
					break
				}
			}
		}
		for changed := true; changed; {
			changed = false
			for &cn in g.nodes {
				if cn.kind != .Custom_Proc_Entry || !cn.enabled || cn.inline_parent_uid != 0 do continue
				raw_nm := cn.hot_proc_target != "" ? cn.hot_proc_target : cn.title
				pnm := sanitize_odin_ident(raw_nm, context.temp_allocator)
				if pnm == "" || imp_params.needs_st[pnm] do continue
				reach := _v2_collect_reachable_uids(g, cn.uid, raw_nm, context.temp_allocator)
				for uid in reach {
					if nd := engine.vg_find_node(g, uid); nd != nil && nd.enabled && nd.kind == .Call_Blueprint_Proc {
						cal := sanitize_odin_ident(nd.hot_proc_target != "" ? nd.hot_proc_target : "On_Action", context.temp_allocator)
						if imp_params.needs_st[cal] {
							imp_params.needs_st[pnm] = true
							changed = true
							break
						}
					}
				}
			}
		}
		// Refresh Custom_Proc_Entry captured param names now that final `imp_params.needs_st` is settled
		// (e.g. a 0-variable proc with param named `st` becomes `st_1` once `st: ^State` is added).
		for _, &caps in delay_caps.by_delay {
			for &cap_e in caps {
				if cn := engine.vg_find_node(g, cap_e.uid); cn != nil && cn.kind == .Custom_Proc_Entry && cap_e.pin >= 2 {
					cap_e.var_name = _v2_custom_proc_param_name(g, cn, cap_e.pin, context.temp_allocator)
				}
			}
		}
		for &cap_e in delay_caps.all_caps {
			if cn := engine.vg_find_node(g, cap_e.uid); cn != nil && cn.kind == .Custom_Proc_Entry && cap_e.pin >= 2 {
				cap_e.var_name = _v2_custom_proc_param_name(g, cn, cap_e.pin, context.temp_allocator)
			}
		}
	}
	proc_needs_self := imp_params.needs_self
	ev_decls := make([dynamic]_V2_Named_Decl, 0, 8, context.temp_allocator)
	used_ev_names := make(map[string]bool, 16, context.temp_allocator)
	preserved_disabled_ev := make(map[string]bool, 8, context.temp_allocator)
	emitted_async_delays := make(map[int]bool, 8, context.temp_allocator)
	_v2_build_event_decls(g, .Event_Init,             "init",          "on_init",          state_sym, 0, clean_pref, &ev_decls, &used_ev_names, &preserved_disabled_ev, proc_needs_self, &emitted_async_delays)
	_v2_build_event_decls(g, .Event_Tick,             "tick",          "on_tick",          state_sym, 0, clean_pref, &ev_decls, &used_ev_names, &preserved_disabled_ev, proc_needs_self, &emitted_async_delays)
	_v2_build_event_decls(g, .Event_Destroy,          "destroy",       "on_destroy",       state_sym, 0, clean_pref, &ev_decls, &used_ev_names, &preserved_disabled_ev, proc_needs_self, &emitted_async_delays)
	_v2_build_event_decls(g, .Event_On_Trigger,       "trigger",       "on_trigger",       state_sym, 0, clean_pref, &ev_decls, &used_ev_names, &preserved_disabled_ev, proc_needs_self, &emitted_async_delays)
	_v2_build_event_decls(g, .Event_On_Hit,           "hit",           "on_hit",           state_sym, 0, clean_pref, &ev_decls, &used_ev_names, &preserved_disabled_ev, proc_needs_self, &emitted_async_delays)
	_v2_build_event_decls(g, .Event_On_Overlap_Enter, "overlap_enter", "on_overlap_enter", state_sym, 0, clean_pref, &ev_decls, &used_ev_names, &preserved_disabled_ev, proc_needs_self, &emitted_async_delays)
	_v2_build_event_decls(g, .Event_On_Overlap_Exit,  "overlap_exit",  "on_overlap_exit",  state_sym, 0, clean_pref, &ev_decls, &used_ev_names, &preserved_disabled_ev, proc_needs_self, &emitted_async_delays)
	for &gn in g.nodes {
		if gn.kind != .Event_On_Gameplay_Event do continue
		ev_tag := gn.action_name != "" ? gn.action_name : "Gameplay.Custom"
		san_t := sanitize_odin_ident(ev_tag, context.temp_allocator)
		base_nm := san_t != "" ? fmt.tprintf("on_event_%s", san_t) : fmt.tprintf("on_event_%d", gn.uid)
		p_nm := clean_pref != "" ? fmt.tprintf("%s_%s", clean_pref, base_nm) : base_nm
		if gn.code_authored && gn.hot_proc_target != "" {
			p_nm = gn.hot_proc_target
		}
		if used_ev_names[p_nm] {
			p_nm = fmt.tprintf("%s_%d", p_nm, gn.uid)
		}
		used_ev_names[p_nm] = true
		if !gn.enabled {
			preserved_disabled_ev[p_nm] = true
			continue
		}
		body_b := strings.builder_make(0, 256, context.temp_allocator)
		vis := make(map[int]bool, 16, context.temp_allocator)
		first_u := 0
		for w in g.wires do if w.from_uid == gn.uid && w.from_pin == 0 { first_u = w.to_uid; break }
		hoisted_refs := make(map[int]bool, 4, context.temp_allocator)
		prev_hr := _v2_active_hoisted_ref_loops
		_v2_active_hoisted_ref_loops = &hoisted_refs
		if first_u > 0 do _v2_emit_clean_exec_chain(&body_b, g, first_u, "\t", &vis, 0, proc_needs_self, nil, nil, nil, "", false, clean_pref, false, &emitted_async_delays)
		_v2_active_hoisted_ref_loops = prev_hr
		body_str := strings.to_string(body_b)
		sig_b := strings.builder_make(0, 128, context.temp_allocator)
		if len(g.variables) > 0 || _v2_ident_used_in_src(body_str, "st") do fmt.sbprintf(&sig_b, "st: ^%s, ", state_sym)
		if _v2_ident_used_in_src(body_str, "self") do strings.write_string(&sig_b, "self: hot.Hot_Entity, ")
		if _v2_ident_used_in_src(body_str, "dt")   do strings.write_string(&sig_b, "dt: f32, ")
		strings.write_string(&sig_b, "sender: hot.Hot_Entity, tag: hot.Hot_Gameplay_Tag, vec: [4]f32, flags: u32")
		decl_s := fmt.tprintf("@(event = \"gameplay:%s\")\n%s :: proc(%s) {{\n%s}}", ev_tag, p_nm, strings.to_string(sig_b), body_str)
		append(&ev_decls, _V2_Named_Decl{root_uid = gn.uid, name = p_nm, code = decl_s})
	}
	for &rn in g.nodes {
		if rn.kind != .Event_Rig_Eval do continue
		rig_nm := rn.action_name != "" ? rn.action_name : (g.name != "" ? g.name : "Body_Harmonics_Eval")
		san_r := sanitize_odin_ident(rig_nm, context.temp_allocator)
		base_nm := san_r != "" ? (strings.has_prefix(san_r, "rig_eval_") ? san_r : fmt.tprintf("rig_eval_%s", san_r)) : fmt.tprintf("rig_eval_%d", rn.uid)
		p_nm := clean_pref != "" ? fmt.tprintf("%s_%s", clean_pref, base_nm) : base_nm
		if rn.code_authored && rn.hot_proc_target != "" {
			p_nm = rn.hot_proc_target
		}
		if used_ev_names[p_nm] {
			p_nm = fmt.tprintf("%s_%d", p_nm, rn.uid)
		}
		used_ev_names[p_nm] = true
		if !rn.enabled {
			preserved_disabled_ev[p_nm] = true
			continue
		}
		body_b := strings.builder_make(0, 256, context.temp_allocator)
		vis := make(map[int]bool, 16, context.temp_allocator)
		first_u := 0
		for w in g.wires do if w.from_uid == rn.uid && w.from_pin == 0 { first_u = w.to_uid; break }
		hoisted_refs := make(map[int]bool, 4, context.temp_allocator)
		prev_hr := _v2_active_hoisted_ref_loops
		_v2_active_hoisted_ref_loops = &hoisted_refs
		if first_u > 0 do _v2_emit_clean_exec_chain(&body_b, g, first_u, "\t", &vis, 0, proc_needs_self, nil, nil, nil, "", false, clean_pref, false, &emitted_async_delays)
		_v2_active_hoisted_ref_loops = prev_hr
		body_str := strings.to_string(body_b)

		pre_b := strings.builder_make(0, 160, context.temp_allocator)
		has_st_type := len(g.variables) > 0 || (_v2_active_delay_caps != nil && len(_v2_active_delay_caps.all_caps) > 0)
		uses_st := has_st_type && _v2_ident_used_in_src(body_str, "st")
		if uses_st {
			fmt.sbprintf(&pre_b, "\t#assert(size_of(%s) <= motion.MOTION_RIG_STATE_BYTES)\n", state_sym)
			fmt.sbprintf(&pre_b, "\tst := motion.rig_eval_state_ptr(%s, user_data)\n\tif st == nil do return\n", state_sym)
			if _v2_graph_has_nonzero_state_defaults(g) {
				strings.write_string(&pre_b, "\tif !st._inited {\n\t\tst._inited = true\n")
				used_def := make(map[string]bool, len(g.variables) + 2, context.temp_allocator)
				for v in g.variables {
					vn := _sanitize_unique_ident(v.name, &used_def, context.temp_allocator)
					ck := engine.vg_resolve_container_kind(v)
					if ck != .Single {
						if v.pin_type == .Float && len(v.default_f32_list) > 0 && (ck == .Fixed_Array || ck == .Bounded_Array) {
							cap_n := v.array_count > 0 ? v.array_count : 8
							n_init := min(len(v.default_f32_list), cap_n)
							if ck == .Fixed_Array {
								fmt.sbprintf(&pre_b, "\t\tst.%s = {{", vn)
							} else {
								fmt.sbprintf(&pre_b, "\t\tst.%s.data = {{", vn)
							}
							for fi in 0 ..< n_init {
								if fi > 0 do strings.write_string(&pre_b, ", ")
								fmt.sbprintf(&pre_b, "%g", _finite_f32(v.default_f32_list[fi]))
							}
							strings.write_string(&pre_b, "}\n")
							if ck == .Bounded_Array {
								fmt.sbprintf(&pre_b, "\t\tst.%s.count = %d\n", vn, n_init)
							}
						}
						continue
					}
					if v.pin_type == .Float && _finite_f32(v.default_f32) != 0 {
						fmt.sbprintf(&pre_b, "\t\tst.%s = %g\n", vn, _finite_f32(v.default_f32))
					} else if v.pin_type == .F64 && _finite_f64(v.default_f64) != 0 {
						fmt.sbprintf(&pre_b, "\t\tst.%s = %g\n", vn, _finite_f64(v.default_f64))
					} else if v.pin_type == .Int && v.default_int != 0 {
						fmt.sbprintf(&pre_b, "\t\tst.%s = %d\n", vn, v.default_int)
					} else if v.pin_type == .Int64 && v.default_i64 != 0 {
						fmt.sbprintf(&pre_b, "\t\tst.%s = %d\n", vn, v.default_i64)
					} else if v.pin_type == .U8 || v.pin_type == .U16 || v.pin_type == .U32 || v.pin_type == .U64 {
						uv := v.default_u64 != 0 ? v.default_u64 : (v.default_int > 0 ? u64(v.default_int) : 0)
						if uv != 0 do fmt.sbprintf(&pre_b, "\t\tst.%s = %d\n", vn, uv)
					} else if v.pin_type == .I8 || v.pin_type == .I16 {
						iv := v.default_i64 != 0 ? v.default_i64 : i64(v.default_int)
						if iv != 0 do fmt.sbprintf(&pre_b, "\t\tst.%s = %d\n", vn, iv)
					} else if v.pin_type == .Bool && v.default_bool {
						fmt.sbprintf(&pre_b, "\t\tst.%s = true\n", vn)
					} else if (v.pin_type == .String || v.pin_type == .Asset) && v.default_str != "" {
						if v.custom_type_name == "string" {
							fmt.sbprintf(&pre_b, "\t\tst.%s = %q\n", vn, v.default_str)
						} else {
							fmt.sbprintf(&pre_b, "\t\tst.%s = cstring(%q)\n", vn, v.default_str)
						}
					} else if v.pin_type == .Gameplay_Tag && (v.default_str != "" || v.default_u64 != 0) {
						if v.default_str != "" {
							fmt.sbprintf(&pre_b, "\t\tst.%s = hot.Hot_Gameplay_Tag(%d)\n", vn, engine.gameplay_tag_make(v.default_str))
						} else {
							fmt.sbprintf(&pre_b, "\t\tst.%s = hot.Hot_Gameplay_Tag(%d)\n", vn, u32(v.default_u64))
						}
					} else if v.pin_type == .Enum_U8 && (v.default_str != "" || v.default_u64 != 0 || v.default_int != 0) {
						et := engine.vg_var_odin_type_ex(g, v, context.temp_allocator)
						if v.default_str != "" {
							fmt.sbprintf(&pre_b, "\t\tst.%s = .%s\n", vn, sanitize_odin_ident(strings.trim_prefix(v.default_str, "."), context.temp_allocator))
						} else {
							ev := engine.vg_enum_resolve_value(g, v.custom_type_name, "", v.default_u64, v.default_int)
							if ed := engine.vg_find_enum_decl(g, v.custom_type_name); ed != nil {
								if vi_e := engine.vg_enum_find_variant_index_by_value(ed^, transmute(i64)ev); vi_e >= 0 {
									fmt.sbprintf(&pre_b, "\t\tst.%s = .%s\n", vn, sanitize_odin_ident(ed.variants[vi_e], context.temp_allocator))
								} else {
									fmt.sbprintf(&pre_b, "\t\tst.%s = %s(%d)\n", vn, et, transmute(i64)ev)
								}
							} else {
								fmt.sbprintf(&pre_b, "\t\tst.%s = %s(%d)\n", vn, et, transmute(i64)ev)
							}
						}
					} else if v.pin_type == .BitSet_U8 && (v.default_u64 != 0 || v.default_int != 0) {
						bt_t := engine.vg_var_odin_type_ex(g, v, context.temp_allocator)
						bk_t := _v2_bitset_backing_type(g, v.custom_type_name)
						bv := v.default_u64 != 0 ? v.default_u64 : u64(max(v.default_int, 0))
						fmt.sbprintf(&pre_b, "\t\tst.%s = transmute(%s)%s(%d)\n", vn, bt_t, bk_t, bv)
					} else if v.pin_type == .Vec2 && v.default_vec2 != {} {
						fmt.sbprintf(&pre_b, "\t\tst.%s = {{%g, %g}}\n", vn, _finite_f32(v.default_vec2.x), _finite_f32(v.default_vec2.y))
					} else if v.pin_type == .Vec3 && v.default_vec3 != {} {
						if v.custom_type_name == "[3]u8" {
							rgb := engine.vg_vec3_to_rgb_u8(v.default_vec3)
							fmt.sbprintf(&pre_b, "\t\tst.%s = {{%d, %d, %d}}\n", vn, rgb[0], rgb[1], rgb[2])
						} else {
							fmt.sbprintf(&pre_b, "\t\tst.%s = {{%g, %g, %g}}\n", vn, _finite_f32(v.default_vec3.x), _finite_f32(v.default_vec3.y), _finite_f32(v.default_vec3.z))
						}
					} else if (v.pin_type == .Vec4 || v.pin_type == .Quat) && v.default_vec4 != {} {
						fmt.sbprintf(&pre_b, "\t\tst.%s = {{%g, %g, %g, %g}}\n", vn, _finite_f32(v.default_vec4.x), _finite_f32(v.default_vec4.y), _finite_f32(v.default_vec4.z), _finite_f32(v.default_vec4.w))
					}
				}
				strings.write_string(&pre_b, "\t}\n")
			}
		}
		uses_self := _v2_ident_used_in_src(body_str, "self")
		if uses_self {
			strings.write_string(&pre_b, "\tself := entity\n")
		} else if !_v2_ident_used_in_src(body_str, "entity") {
			strings.write_string(&pre_b, "\t_ = entity\n")
		}
		if !_v2_ident_used_in_src(body_str, "dt")     do strings.write_string(&pre_b, "\t_ = dt\n")
		if !_v2_ident_used_in_src(body_str, "time")   do strings.write_string(&pre_b, "\t_ = time\n")
		if !_v2_ident_used_in_src(body_str, "frame")  do strings.write_string(&pre_b, "\t_ = frame\n")
		if !_v2_ident_used_in_src(body_str, "pose")   do strings.write_string(&pre_b, "\t_ = pose\n")
		if !uses_st && !_v2_ident_used_in_src(body_str, "user_data") do strings.write_string(&pre_b, "\t_ = user_data\n")

		decl_s := fmt.tprintf(
			"@(event = \"rig_eval:%s\")\n%s :: proc(entity: hot.Hot_Entity, dt: f32, time: f32, frame: ^motion.Control_Frame, pose: ^motion.Pose_SOA, user_data: rawptr) {{\n%s%s}}",
			rig_nm,
			p_nm,
			strings.to_string(pre_b),
			body_str,
		)
		append(&ev_decls, _V2_Named_Decl{root_uid = rn.uid, name = p_nm, code = decl_s})
	}
	_v2_build_event_decls(g, .Custom_Proc_Entry,   "custom",        "",                 state_sym, 1, clean_pref, &ev_decls, &used_ev_names, &preserved_disabled_ev, proc_needs_self, &emitted_async_delays)

	// Emit clean `@(event = "custom")` continuation procs ONLY for `Delay_Timer` nodes scheduled via
	// one-shot `hot.delay(...)` (loop until fixpoint so chained `Delay_Timer -> Delay_Timer` emit too!).
	emitted_delay_procs := make(map[int]bool, 8, context.temp_allocator)
	for {
		added_any := false
		for &dn in g.nodes {
			if dn.kind != .Delay_Timer || dn.hot_proc_target != "" || dn.inline_parent_uid != 0 do continue
			cont_nm := _v2_delay_cont_name(&dn, clean_pref, context.temp_allocator)
			if !dn.enabled {
				preserved_disabled_ev[cont_nm] = true
				continue
			}
			if !emitted_async_delays[dn.uid] || emitted_delay_procs[dn.uid] do continue
			emitted_delay_procs[dn.uid] = true
			done_uid := 0
			for w in g.wires do if w.from_uid == dn.uid && w.from_pin == 1 { done_uid = w.to_uid; break }
			if done_uid <= 0 do continue
			added_any = true
			body_b := strings.builder_make(0, 256, context.temp_allocator)
			done_reach := _v2_collect_reachable_uids(g, done_uid, "", context.temp_allocator, stop_at_async_delay = true)
			cap_var_names := make(map[string]bool, 4, context.temp_allocator)
			if _v2_active_delay_caps != nil {
				if caps, has_c := _v2_active_delay_caps.by_delay[dn.uid]; has_c {
					for cap_e in caps {
						fmt.sbprintf(&body_b, "\t%s := st.%s\n", cap_e.var_name, cap_e.field_name)
						cap_var_names[cap_e.var_name] = true
					}
				}
			}
			if _v2_output_is_wired(g, dn.uid, 2, &done_reach) || (_v2_active_delay_caps != nil && _v2_active_delay_caps.elapsed_captured_by_child[dn.uid]) {
				if _v2_active_delay_caps != nil && _v2_active_delay_caps.dur_cap_delay[dn.uid] {
					fmt.sbprintf(&body_b, "\tres_%d_2 := st._delay_dur_%d\n", dn.uid, dn.uid)
				} else {
					def_dur := len(dn.inputs) > 1 ? _finite_f32(dn.inputs[1].default_f32) : f32(0)
					fmt.sbprintf(&body_b, "\tres_%d_2 := f32(%g)\n", dn.uid, def_dur)
				}
			}
			vis := make(map[int]bool, 16, context.temp_allocator)
			hoisted_refs := make(map[int]bool, 4, context.temp_allocator)
			if _v2_active_delay_caps != nil {
				if caps, has_c := _v2_active_delay_caps.by_delay[dn.uid]; has_c {
					for cap_e in caps {
						if cap_e.pin == 3 {
							if cn := engine.vg_find_node(g, cap_e.uid); cn != nil && cn.kind == .For_Loop && cn.for_mode == .For_In_Ref {
								hoisted_refs[cap_e.uid] = true
							}
						}
					}
				}
			}
			prev_hr := _v2_active_hoisted_ref_loops
			_v2_active_hoisted_ref_loops = &hoisted_refs
			_v2_emit_clean_exec_chain(&body_b, g, done_uid, "\t", &vis, 0, proc_needs_self, nil, nil, nil, "", false, clean_pref, false, &emitted_async_delays)
			_v2_active_hoisted_ref_loops = prev_hr
			body_str := strings.to_string(body_b)
			sig_b := strings.builder_make(0, 64, context.temp_allocator)
			if len(g.variables) > 0 || _v2_ident_used_in_src(body_str, "st") {
				fmt.sbprintf(&sig_b, "st: ^%s", state_sym)
			}
			if !cap_var_names["self"] && _v2_ident_used_in_src(body_str, "self") {
				if strings.builder_len(sig_b) > 0 do strings.write_string(&sig_b, ", ")
				strings.write_string(&sig_b, "self: hot.Hot_Entity")
			}
			if !cap_var_names["dt"] && _v2_ident_used_in_src(body_str, "dt") {
				if strings.builder_len(sig_b) > 0 do strings.write_string(&sig_b, ", ")
				strings.write_string(&sig_b, "dt: f32")
			}
			decl_s := fmt.tprintf("@(event = \"custom\")\n%s :: proc(%s) {{\n%s}}", cont_nm, strings.to_string(sig_b), body_str)
			append(&ev_decls, _V2_Named_Decl{root_uid = dn.uid, name = cont_nm, code = decl_s})
		}
		if !added_any do break
	}

	_V2_Import_Spec :: struct {
		alias: string,
		path:  string,
	}
	// Parses Odin source with `core:odin/parser` to find:
	//  - `pkg_refs`: identifiers referenced as `<id>.<member>` that are NOT shadowed by a local/param/return/top-level decl
	//  - `existing_aliases`: already-imported package aliases (`alias -> path`) so patch-mode never assumes
	//    `import m "core:math"` satisfies `math.sin` or emits spurious imports for local struct params named `move`/`cam`/`ui`.
	collect_ast_pkg_refs_and_imports :: proc(
		src:             string,
		has_package_hdr: bool,
		alloc            := context.temp_allocator,
	) -> (pkg_refs: map[string]bool, existing_aliases: map[string]string, parsed_ok: bool) {
		pkg_refs         = make(map[string]bool, 16, alloc)
		existing_aliases = make(map[string]string, 16, alloc)
		raw_parse_src := has_package_hdr ? src : strings.concatenate({"package _bp_imp_scan\n", src}, context.temp_allocator)
		parse_src, depth_ok := engine.odin_prepare_src_for_safe_parse(raw_parse_src, "bp_imp_scan.odin", context.temp_allocator)
		if !depth_ok {
			return pkg_refs, existing_aliases, false
		}
		f := ast.File{fullpath = "bp_imp_scan.odin", src = parse_src}
		p := parser.default_parser()
		p.err = proc(pos: tokenizer.Pos, format: string, args: ..any) {}
		p.warn = proc(pos: tokenizer.Pos, format: string, args: ..any) {}
		prev_alloc := context.allocator
		context.allocator = context.temp_allocator
		defer context.allocator = prev_alloc
		if !parser.parse_file(&p, &f) || len(f.decls) == 0 {
			return pkg_refs, existing_aliases, false
		}

		top_shadow := make(map[string]bool, len(f.decls) + 4, context.temp_allocator)
		for d in f.decls {
			if d == nil do continue
			if imp, is_imp := d.derived_stmt.(^ast.Import_Decl); is_imp {
				raw_p := strings.trim(strings.trim_space(imp.fullpath), "\"`")
				alias := strings.trim_space(imp.name.text)
				if alias == "" {
					cp := raw_p
					if col := strings.index_byte(cp, ':'); col >= 0 && col + 1 < len(cp) {
						cp = cp[col + 1:]
					}
					alias = filepath.base(cp)
				}
				if alias != "" && raw_p != "" {
					existing_aliases[strings.clone(alias, alloc)] = strings.clone(raw_p, alloc)
				}
			} else if vd, is_vd := d.derived_stmt.(^ast.Value_Decl); is_vd {
				for nm in vd.names {
					if id, ok_i := nm.derived_expr.(^ast.Ident); ok_i && id.name != "" && id.name != "_" {
						top_shadow[id.name] = true
					}
				}
			}
		}

		_Scan_Ctx :: struct {
			top_shadow: ^map[string]bool,
			scopes:     [dynamic]map[string]bool,
			pkg_refs:   ^map[string]bool,
			alloc:      runtime.Allocator,
		}
		is_shadowed :: proc(sc: ^_Scan_Ctx, name: string) -> bool {
			if sc.top_shadow^[name] do return true
			for i := len(sc.scopes) - 1; i >= 0; i -= 1 {
				if sc.scopes[i][name] do return true
			}
			return false
		}
		add_shadow_expr :: proc(scope: ^map[string]bool, expr: ^ast.Expr) {
			if expr == nil do return
			#partial switch e in expr.derived_expr {
			case ^ast.Ident:
				if e.name != "" && e.name != "_" {
					scope^[e.name] = true
				}
			case ^ast.Unary_Expr:
				add_shadow_expr(scope, e.expr)
			case ^ast.Paren_Expr:
				add_shadow_expr(scope, e.expr)
			}
		}
		push_scope :: proc(sc: ^_Scan_Ctx) -> ^map[string]bool {
			append(&sc.scopes, make(map[string]bool, 8, context.temp_allocator))
			return &sc.scopes[len(sc.scopes) - 1]
		}
		pop_scope :: proc(sc: ^_Scan_Ctx) {
			if len(sc.scopes) > 0 do pop(&sc.scopes)
		}
		walk_stmts_scoped :: proc(v: ^ast.Visitor, sc: ^_Scan_Ctx, stmts: []^ast.Stmt) {
			cur := &sc.scopes[len(sc.scopes) - 1]
			for st in stmts {
				if st == nil do continue
				if vd, is_vd := st.derived_stmt.(^ast.Value_Decl); is_vd {
					if vd.type != nil do ast.walk(v, vd.type)
					for val in vd.values do ast.walk(v, val)
					for nm in vd.names do add_shadow_expr(cur, nm)
				} else {
					ast.walk(v, st)
				}
			}
		}

		scan_visit :: proc(v: ^ast.Visitor, node: ^ast.Node) -> ^ast.Visitor {
			if node == nil do return nil
			sc := cast(^_Scan_Ctx)v.data
			#partial switch n in node.derived {
			case ^ast.Import_Decl:
				return nil
			case ^ast.Selector_Expr:
				if id, ok_i := n.expr.derived_expr.(^ast.Ident); ok_i && id.name != "" && !is_shadowed(sc, id.name) {
					sc.pkg_refs^[strings.clone(id.name, sc.alloc)] = true
				}
				return v
			case ^ast.Proc_Lit:
				scope := push_scope(sc)
				defer pop_scope(sc)
				if n.type != nil {
					if n.type.params != nil {
						for pf in n.type.params.list {
							if pf == nil do continue
							if pf.type != nil do ast.walk(v, pf.type)
							if pf.default_value != nil do ast.walk(v, pf.default_value)
							for nm in pf.names do add_shadow_expr(scope, nm)
						}
					}
					if n.type.results != nil {
						for rf in n.type.results.list {
							if rf == nil do continue
							if rf.type != nil do ast.walk(v, rf.type)
							for nm in rf.names do add_shadow_expr(scope, nm)
						}
					}
				}
				if n.body != nil {
					if blk, is_b := n.body.derived_stmt.(^ast.Block_Stmt); is_b {
						walk_stmts_scoped(v, sc, blk.stmts)
					} else {
						ast.walk(v, n.body)
					}
				}
				return nil
			case ^ast.Block_Stmt:
				_ = push_scope(sc)
				defer pop_scope(sc)
				walk_stmts_scoped(v, sc, n.stmts)
				return nil
			case ^ast.For_Stmt:
				scope := push_scope(sc)
				defer pop_scope(sc)
				if n.init != nil {
					if vd, is_vd := n.init.derived_stmt.(^ast.Value_Decl); is_vd {
						if vd.type != nil do ast.walk(v, vd.type)
						for val in vd.values do ast.walk(v, val)
						for nm in vd.names do add_shadow_expr(scope, nm)
					} else {
						ast.walk(v, n.init)
					}
				}
				if n.cond != nil do ast.walk(v, n.cond)
				if n.post != nil do ast.walk(v, n.post)
				if n.body != nil do ast.walk(v, n.body)
				return nil
			case ^ast.Range_Stmt:
				scope := push_scope(sc)
				defer pop_scope(sc)
				if n.init != nil {
					if vd, is_vd := n.init.derived_stmt.(^ast.Value_Decl); is_vd {
						if vd.type != nil do ast.walk(v, vd.type)
						for val in vd.values do ast.walk(v, val)
						for nm in vd.names do add_shadow_expr(scope, nm)
					} else {
						ast.walk(v, n.init)
					}
				}
				if n.expr != nil do ast.walk(v, n.expr)
				for val in n.vals do add_shadow_expr(scope, val)
				if n.body != nil do ast.walk(v, n.body)
				return nil
			case ^ast.Unroll_Range_Stmt:
				scope := push_scope(sc)
				defer pop_scope(sc)
				if n.expr != nil do ast.walk(v, n.expr)
				add_shadow_expr(scope, n.val0)
				add_shadow_expr(scope, n.val1)
				if n.body != nil do ast.walk(v, n.body)
				return nil
			case ^ast.If_Stmt:
				scope := push_scope(sc)
				defer pop_scope(sc)
				if n.init != nil {
					if vd, is_vd := n.init.derived_stmt.(^ast.Value_Decl); is_vd {
						if vd.type != nil do ast.walk(v, vd.type)
						for val in vd.values do ast.walk(v, val)
						for nm in vd.names do add_shadow_expr(scope, nm)
					} else {
						ast.walk(v, n.init)
					}
				}
				if n.cond != nil do ast.walk(v, n.cond)
				if n.body != nil do ast.walk(v, n.body)
				if n.else_stmt != nil do ast.walk(v, n.else_stmt)
				return nil
			case ^ast.Switch_Stmt:
				scope := push_scope(sc)
				defer pop_scope(sc)
				if n.init != nil {
					if vd, is_vd := n.init.derived_stmt.(^ast.Value_Decl); is_vd {
						if vd.type != nil do ast.walk(v, vd.type)
						for val in vd.values do ast.walk(v, val)
						for nm in vd.names do add_shadow_expr(scope, nm)
					} else {
						ast.walk(v, n.init)
					}
				}
				if n.cond != nil do ast.walk(v, n.cond)
				if n.body != nil do ast.walk(v, n.body)
				return nil
			case ^ast.Type_Switch_Stmt:
				scope := push_scope(sc)
				defer pop_scope(sc)
				if n.tag != nil {
					if as, is_as := n.tag.derived_stmt.(^ast.Assign_Stmt); is_as {
						for r in as.rhs do ast.walk(v, r)
						for l in as.lhs do add_shadow_expr(scope, l)
					} else {
						ast.walk(v, n.tag)
					}
				}
				if n.body != nil do ast.walk(v, n.body)
				return nil
			case ^ast.Case_Clause:
				_ = push_scope(sc)
				defer pop_scope(sc)
				for e in n.list do ast.walk(v, e)
				walk_stmts_scoped(v, sc, n.body)
				return nil
			}
			return v
		}

		sctx := _Scan_Ctx{
			top_shadow = &top_shadow,
			scopes     = make([dynamic]map[string]bool, 0, 8, context.temp_allocator),
			pkg_refs   = &pkg_refs,
			alloc      = alloc,
		}
		vis := ast.Visitor{visit = scan_visit, data = &sctx}
		for d in f.decls {
			if d != nil do ast.walk(&vis, d)
		}
		return pkg_refs, existing_aliases, true
	}

	collect_needed_imports :: proc(
		g:               ^engine.Visual_Graph,
		body_src:        string,
		has_package_hdr: bool = false,
		alloc            := context.temp_allocator,
	) -> (specs: []_V2_Import_Spec, existing_aliases: map[string]string) {
		out := make([dynamic]_V2_Import_Spec, 0, 8, alloc)
		seen_paths := make(map[string]bool, 8, context.temp_allocator)
		pkg_refs, ex_aliases, ast_ok := collect_ast_pkg_refs_and_imports(body_src, has_package_hdr, alloc)
		existing_aliases = ex_aliases
		pkg_used :: proc(ast_ok: bool, pkg_refs: map[string]bool, body_src, alias: string) -> bool {
			if ast_ok do return pkg_refs[alias]
			return _v2_ident_used_in_src(body_src, alias, true)
		}
		add_imp :: proc(out: ^[dynamic]_V2_Import_Spec, seen: ^map[string]bool, alias, path: string) {
			if path == "" || seen[path] do return
			seen[path] = true
			append(out, _V2_Import_Spec{alias = alias, path = path})
		}
		known_pkgs := [17]_V2_Import_Spec{
			{"fmt",    "core:fmt"},
			{"math",   "core:math"},
			{"linalg", "core:math/linalg"},
			{"hot",    "haati:engine/hot_api"},
			{"move",   "haati:engine/move"},
			{"phys",   "haati:engine/phys"},
			{"csg",    "haati:engine/csg"},
			{"vfx",    "haati:engine/vfx"},
			{"audio",  "haati:engine/audio"},
			{"scene",  "haati:engine/scene"},
			{"save",   "haati:engine/save"},
			{"cam",    "haati:engine/cam"},
			{"ui",     "haati:engine/ui"},
			{"anim",   "haati:engine/anim"},
			{"motion", "haati:packages/motion"},
			{"ai",     "haati:engine/ai"},
			{"dbg",    "haati:engine/dbg"},
		}
		for kp in known_pkgs {
			if pkg_used(ast_ok, pkg_refs, body_src, kp.alias) {
				add_imp(&out, &seen_paths, kp.alias, kp.path)
			}
		}
		for n in g.nodes {
			if !n.enabled || n.inline_parent_uid != 0 || n.call_import_path == "" do continue
			if n.call_import_alias == "" || pkg_used(ast_ok, pkg_refs, body_src, n.call_import_alias) {
				add_imp(&out, &seen_paths, n.call_import_alias, n.call_import_path)
			}
		}
		return out[:], existing_aliases
	}
	emit_enum_decl_into :: proc(eb: ^strings.Builder, ed: engine.VG_Enum_Decl, trailing_newlines: bool) {
		enm := sanitize_odin_ident(ed.name, context.temp_allocator)
		ebak := strings.trim_space(ed.backing_type)
		if ebak == "" && ed.code_authored {
			fmt.sbprintf(eb, "%s :: enum {{\n", enm)
		} else {
			if ebak == "" do ebak = "u8"
			fmt.sbprintf(eb, "%s :: enum %s {{\n", enm, ebak)
		}
		if len(ed.variant_values) > 0 {
			for v, vi in ed.variants {
				vn := sanitize_odin_ident(v, context.temp_allocator)
				vv := vi < len(ed.variant_values) ? strings.trim_space(ed.variant_values[vi]) : ""
				if vv != "" {
					fmt.sbprintf(eb, "\t%s = %s,\n", vn, vv)
				} else {
					fmt.sbprintf(eb, "\t%s,\n", vn)
				}
			}
		} else {
			for v, vi in ed.variants {
				fmt.sbprintf(eb, "\t%s = %d,\n", sanitize_odin_ident(v, context.temp_allocator), vi)
			}
		}
		strings.write_string(eb, trailing_newlines ? "}\n\n" : "}")
	}
	format_import_line :: proc(spec: _V2_Import_Spec, alloc := context.temp_allocator) -> string {
		clean_p := spec.path
		if col := strings.index_byte(clean_p, ':'); col >= 0 && col + 1 < len(clean_p) {
			clean_p = clean_p[col + 1:]
		}
		pkg_base := filepath.base(clean_p)
		safe_alias := strings.trim_space(spec.alias) != "" ? sanitize_odin_ident(spec.alias, context.temp_allocator) : ""
		if safe_alias == "" || safe_alias == pkg_base {
			return fmt.aprintf("import %q\n", spec.path, allocator = alloc)
		}
		return fmt.aprintf("import %s %q\n", safe_alias, spec.path, allocator = alloc)
	}

	// Non-destructive span patching when updating an existing `.odin` file:
	// preserves user imports (`core:mem`, etc.), comments, and untouched decls byte-for-byte!
	if strings.trim_space(existing_odin) != "" && !strings.contains(existing_odin, engine.BODIN_GENERATED_BEGIN) {
		cur := strings.clone(existing_odin, context.temp_allocator)
		any_decl_patched := false
		for ed in g.enums {
			if ed.name == "" do continue
			if ed.code_authored && engine.vg_hash_enum_decl(ed) == ed.lifted_hash do continue
			enm := sanitize_odin_ident(ed.name, context.temp_allocator)
			eb := strings.builder_make(0, 128, context.temp_allocator)
			emit_enum_decl_into(&eb, ed, false)
			cur, _ = engine.vg_patch_odin_decl_non_destructive(cur, enm, strings.to_string(eb), context.temp_allocator)
			if ed.has_bitset {
				bs_nm := sanitize_odin_ident(ed.bitset_name != "" ? ed.bitset_name : fmt.tprintf("%s_Set", enm), context.temp_allocator)
				bs_decl := ""
				if explicit_b, bs_bak, _, _ := engine.vg_bitset_uses_explicit_backing(g, ed.name); explicit_b {
					bs_decl = fmt.tprintf("%s :: bit_set[%s; %s]", bs_nm, enm, bs_bak)
				} else {
					bs_decl = fmt.tprintf("%s :: bit_set[%s]", bs_nm, enm)
				}
				cur, _ = engine.vg_patch_odin_decl_non_destructive(cur, bs_nm, bs_decl, context.temp_allocator)
			}
			any_decl_patched = true
		}
		for bd in _v2_collect_bounded_array_decls(g, context.temp_allocator) {
			if !engine.vg_has_odin_struct_decl(cur, bd.name) {
				bdecl := fmt.tprintf("%s :: struct {{\n\tdata:  [%d]%s,\n\tcount: i32,\n}}", bd.name, bd.cap, bd.elem_type)
				cur, _ = engine.vg_patch_odin_decl_non_destructive(cur, bd.name, bdecl, context.temp_allocator)
				any_decl_patched = true
			}
		}
		for sd in g.structs {
			if sd.name == "" do continue
			if sd.code_authored && engine.vg_hash_struct_decl(sd) == sd.lifted_hash do continue
			if sd.has_rich_odin_syntax do continue
			snm := sanitize_odin_ident(sd.name, context.temp_allocator)
			sb := strings.builder_make(0, 160, context.temp_allocator)
			fmt.sbprintf(&sb, "%s :: struct {{\n", snm)
			if sd.using_parent_name != "" {
				uf := sd.using_field_name != "" ? sanitize_odin_ident(sd.using_field_name, context.temp_allocator) : "_base"
				fmt.sbprintf(&sb, "\tusing %s: %s,\n", uf, sanitize_odin_ident(sd.using_parent_name, context.temp_allocator))
			}
			for f in sd.fields {
				ft := _struct_field_odin_type(g, f, context.temp_allocator)
				tag_s := " `hide`" if (f.is_hidden && !strings.has_prefix(f.name, "_")) else ""
				if f.is_using {
					fmt.sbprintf(&sb, "\tusing %s: %s%s,\n", sanitize_odin_ident(f.name, context.temp_allocator), ft, tag_s)
				} else {
					fmt.sbprintf(&sb, "\t%s: %s%s,\n", sanitize_odin_ident(f.name, context.temp_allocator), ft, tag_s)
				}
			}
			strings.write_string(&sb, "}")
			cur, _ = engine.vg_patch_odin_decl_non_destructive(cur, snm, strings.to_string(sb), context.temp_allocator)
			any_decl_patched = true
		}
		for bf in g.bit_fields {
			if bf.name == "" do continue
			if bf.code_authored && engine.vg_hash_bit_field_decl(bf) == bf.lifted_hash do continue
			bnm := sanitize_odin_ident(bf.name, context.temp_allocator)
			bty := _sanitize_bit_field_backing_type(bf.backing_type)
			bfb := strings.builder_make(0, 128, context.temp_allocator)
			fmt.sbprintf(&bfb, "%s :: bit_field %s {{\n", bnm, bty)
			used_bf := make(map[string]bool, len(bf.fields) + 2, context.temp_allocator)
			for m in bf.fields {
				if m.name == "" do continue
				mty := _sanitize_bit_field_member_type(m.type_name, context.temp_allocator)
				fmt.sbprintf(&bfb, "\t%s: %s | %d,\n", _sanitize_unique_ident(m.name, &used_bf, context.temp_allocator), mty, max(m.bit_width, 1))
			}
			strings.write_string(&bfb, "}")
			cur, _ = engine.vg_patch_odin_decl_non_destructive(cur, bnm, strings.to_string(bfb), context.temp_allocator)
			any_decl_patched = true
		}
		needs_rig_inited := (g.domain == .Anim_Motion || _v2_graph_has_rig_eval_node(g)) && _v2_graph_has_nonzero_state_defaults(g)
		missing_rig_inited := needs_rig_inited && !strings.contains(cur, "_inited:")
		has_delay_caps := len(delay_caps.all_caps) > 0
		state_dirty := !(g.code_authored_source && engine.vg_hash_variables(g.variables[:]) == g.lifted_state_hash) || missing_rig_inited || has_delay_caps
		if state_dirty && (len(g.variables) > 0 || has_delay_caps || engine.vg_has_odin_struct_decl(cur, state_sym)) {
			st_decl := _v2_emit_state_struct_decl(g, state_sym, context.temp_allocator)
			cur, _ = engine.vg_patch_odin_decl_non_destructive(cur, state_sym, st_decl, context.temp_allocator)
			any_decl_patched = true
		}
		for &n in g.nodes {
			if n.kind != .Odin_Function_Node || !n.enabled || n.inline_parent_uid != 0 || engine.vg_is_inline_odin_stmt_node(&n) || _v2_is_tunnel_owned_body_card(g, &n) do continue
			if n.code_authored && engine.vg_hash_odin_fn_node(&n) == n.lifted_hash do continue
			fn_nm := sanitize_odin_ident(n.title, context.temp_allocator)
			if n.has_rich_odin_syntax {
				if patched_b, ok_pb := engine.vg_patch_odin_proc_body_only(cur, fn_nm, n.odin_body, context.temp_allocator); ok_pb {
					cur = patched_b
					any_decl_patched = true
				}
			} else {
				decl_s := _v2_emit_odin_fn_node_decl(g, &n, state_sym, context.temp_allocator)
				cur, _ = engine.vg_patch_odin_decl_non_destructive(cur, fn_nm, decl_s, context.temp_allocator)
				any_decl_patched = true
			}
		}
		live_ev_names := make(map[string]bool, max(len(ev_decls) + len(preserved_disabled_ev), 1), context.temp_allocator)
		for dn_nm in preserved_disabled_ev {
			live_ev_names[dn_nm] = true
		}
		dirty_ev := make(map[string]bool, max(len(ev_decls), 1), context.temp_allocator)
		ev_callees := make(map[string][dynamic]string, max(len(ev_decls), 1), context.temp_allocator)
		for ev in ev_decls {
			live_ev_names[ev.name] = true
			ev_root := engine.vg_find_node(g, ev.root_uid)
			if ev_root == nil || !ev_root.code_authored || engine.vg_hash_event_chain(g, ev_root.uid) != ev_root.lifted_hash {
				dirty_ev[ev.name] = true
			}
			// Collect Blueprint proc callees of `ev` so if a callee's implicit params (`st`/`self`/`dt`)
			// changed, untouched callers are also re-patched with updated call arguments!
			if ev_root != nil {
				raw_nm := ev_root.kind == .Custom_Proc_Entry ? (ev_root.hot_proc_target != "" ? ev_root.hot_proc_target : ev_root.title) : ""
				reach := _v2_collect_reachable_uids(g, ev_root.uid, raw_nm, context.temp_allocator)
				cl := make([dynamic]string, 0, 4, context.temp_allocator)
				for uid in reach {
					nd := engine.vg_find_node(g, uid)
					if nd != nil && nd.enabled && nd.kind == .Call_Blueprint_Proc {
						cnm := sanitize_odin_ident(nd.hot_proc_target != "" ? nd.hot_proc_target : "On_Action", context.temp_allocator)
						if cnm != "" do append(&cl, cnm)
					}
				}
				ev_callees[ev.name] = cl
			}
		}
		for _ in 0 ..< max(len(ev_decls), 1) {
			prop_changed := false
			for caller, cl in ev_callees {
				if dirty_ev[caller] do continue
				for callee in cl {
					if dirty_ev[callee] {
						dirty_ev[caller] = true
						prop_changed = true
						break
					}
				}
			}
			if !prop_changed do break
		}
		for ev in ev_decls {
			if !dirty_ev[ev.name] do continue
			cur, _ = engine.vg_patch_odin_decl_non_destructive(cur, ev.name, ev.code, context.temp_allocator)
			any_decl_patched = true
		}
		// Remove ONLY event procedures that were deleted from the visual graph (never touching package/imports/State/helpers!)
		for old_ev in engine.vg_list_odin_event_decl_names(cur, context.temp_allocator) {
			if !live_ev_names[old_ev] {
				if next_cur, rem_ok := engine.vg_remove_odin_decl_non_destructive(cur, old_ev, context.temp_allocator); rem_ok {
					cur = next_cur
					any_decl_patched = true
				}
			}
		}
		if !any_decl_patched {
			return strings.clone(existing_odin, allocator)
		}
		// Inject any missing imports introduced by patched declarations without disturbing user imports.
		req_imps, existing_aliases := collect_needed_imports(g, cur, true, context.temp_allocator)
		missing_imp_b := strings.builder_make(0, 128, context.temp_allocator)
		for imp in req_imps {
			want_alias := strings.trim_space(imp.alias)
			if want_alias == "" {
				cp := imp.path
				if col := strings.index_byte(cp, ':'); col >= 0 && col + 1 < len(cp) do cp = cp[col + 1:]
				want_alias = filepath.base(cp)
			}
			already_bound := false
			if len(existing_aliases) > 0 {
				_, already_bound = existing_aliases[want_alias]
			} else {
				already_bound = strings.contains(cur, fmt.tprintf("%q", imp.path))
			}
			if !already_bound {
				strings.write_string(&missing_imp_b, format_import_line(imp, context.temp_allocator))
			}
		}
		if strings.builder_len(missing_imp_b) > 0 {
			// Insert strictly AFTER the actual `package <name>` line (even when leading header comments precede `package`!)
			ins_off := -1
			if _, pkg_ln, has_pkg := engine.extract_odin_package_name(cur, context.temp_allocator); has_pkg && pkg_ln >= 1 {
				cur_ln := 1
				i := 0
				for i < len(cur) && cur_ln < pkg_ln {
					if cur[i] == '\n' do cur_ln += 1
					i += 1
				}
				for i < len(cur) && cur[i] != '\n' do i += 1
				if i < len(cur) && cur[i] == '\n' {
					ins_off = i + 1
				} else {
					ins_off = len(cur)
				}
			} else if pkg_nl := strings.index_byte(cur, '\n'); pkg_nl >= 0 {
				ins_off = pkg_nl + 1
			}
			if ins_off >= 0 && ins_off <= len(cur) {
				lead_nl := (ins_off == len(cur) && len(cur) > 0 && cur[len(cur) - 1] != '\n') ? "\n\n" : "\n"
				cur = strings.concatenate({cur[:ins_off], lead_nl, strings.to_string(missing_imp_b), cur[ins_off:]}, context.temp_allocator)
			}
		}
		return strings.clone(cur, allocator)
	}

	// Build body declarations first so only genuinely referenced packages are imported!
	body_b := strings.builder_make(0, 1024, context.temp_allocator)

	// 1. User Enums, BitSets, Bounded Arrays & Structs
	for ed in g.enums {
		if ed.name == "" do continue
		enm := sanitize_odin_ident(ed.name, context.temp_allocator)
		emit_enum_decl_into(&body_b, ed, true)
		if ed.has_bitset {
			bs_nm := sanitize_odin_ident(ed.bitset_name != "" ? ed.bitset_name : fmt.tprintf("%s_Set", enm), context.temp_allocator)
			if explicit_b, bs_bak, _, _ := engine.vg_bitset_uses_explicit_backing(g, ed.name); explicit_b {
				fmt.sbprintf(&body_b, "%s :: bit_set[%s; %s]\n\n", bs_nm, enm, bs_bak)
			} else {
				fmt.sbprintf(&body_b, "%s :: bit_set[%s]\n\n", bs_nm, enm)
			}
		}
	}
	bounded_names := make(map[string]bool, 4, context.temp_allocator)
	for bd in _v2_collect_bounded_array_decls(g, context.temp_allocator) {
		bounded_names[bd.name] = true
		fmt.sbprintf(&body_b, "%s :: struct {{\n\tdata:  [%d]%s,\n\tcount: i32,\n}}\n\n", bd.name, bd.cap, bd.elem_type)
	}
	for sd in g.structs {
		if sd.name == "" do continue
		snm := sanitize_odin_ident(sd.name, context.temp_allocator)
		if bounded_names[snm] do continue
		fmt.sbprintf(&body_b, "%s :: struct {{\n", snm)
		if sd.using_parent_name != "" {
			uf := sd.using_field_name != "" ? sanitize_odin_ident(sd.using_field_name, context.temp_allocator) : "_base"
			fmt.sbprintf(&body_b, "\tusing %s: %s,\n", uf, sanitize_odin_ident(sd.using_parent_name, context.temp_allocator))
		}
		for f in sd.fields {
			ft := _struct_field_odin_type(g, f, context.temp_allocator)
			if f.is_using {
				fmt.sbprintf(&body_b, "\tusing %s: %s,\n", sanitize_odin_ident(f.name, context.temp_allocator), ft)
			} else {
				fmt.sbprintf(&body_b, "\t%s: %s,\n", sanitize_odin_ident(f.name, context.temp_allocator), ft)
			}
		}
		strings.write_string(&body_b, "}\n\n")
	}
	for bf in g.bit_fields {
		if bf.name == "" do continue
		bty := _sanitize_bit_field_backing_type(bf.backing_type)
		fmt.sbprintf(&body_b, "%s :: bit_field %s {{\n", sanitize_odin_ident(bf.name, context.temp_allocator), bty)
		used_bf := make(map[string]bool, len(bf.fields) + 2, context.temp_allocator)
		for m in bf.fields {
			if m.name == "" do continue
			mty := _sanitize_bit_field_member_type(m.type_name, context.temp_allocator)
			fmt.sbprintf(&body_b, "\t%s: %s | %d,\n", _sanitize_unique_ident(m.name, &used_bf, context.temp_allocator), mty, max(m.bit_width, 1))
		}
		strings.write_string(&body_b, "}\n\n")
	}

	// 2. Clean `State` struct (always emitted so IDE users can edit fields immediately)
	strings.write_string(&body_b, _v2_emit_state_struct_decl(g, state_sym, context.temp_allocator))
	strings.write_string(&body_b, "\n\n")

	// 3. Clean `@(pure)` / `@(node)` Odin procs
	for &n in g.nodes {
		if n.kind != .Odin_Function_Node || !n.enabled || n.inline_parent_uid != 0 || engine.vg_is_inline_odin_stmt_node(&n) || _v2_is_tunnel_owned_body_card(g, &n) do continue
		strings.write_string(&body_b, _v2_emit_odin_fn_node_decl(g, &n, state_sym, context.temp_allocator))
		strings.write_string(&body_b, "\n\n")
	}

	// 4. Clean `@(event = "...")` procs synced with visual node chains
	for ev in ev_decls {
		strings.write_string(&body_b, ev.code)
		strings.write_string(&body_b, "\n\n")
	}

	body_str := strings.to_string(body_b)
	req_imps, _ := collect_needed_imports(g, body_str, false, context.temp_allocator)

	b := strings.builder_make(0, len(body_str) + 256, allocator)
	fmt.sbprintf(&b, "package %s\n\n", resolved_pkg)
	for imp in req_imps {
		strings.write_string(&b, format_import_line(imp, context.temp_allocator))
	}
	if len(req_imps) > 0 do strings.write_byte(&b, '\n')
	strings.write_string(&b, body_str)
	return strings.to_string(b)
}

// Writes the `.bodin` V2 2-file pair (`<name>.odin` clean pure Odin + `<name>.bodin` compact V2 layout)
// WITHOUT polluting `<name>.odin` with C-ABI glue or JSON.
save_bodin_v2_clean_pair :: proc(
	g:                    ^engine.Visual_Graph,
	base_rel_or_abs_path: string,
	custom_odin_override: string = "",
	pan:                  [2]f32 = {},
	zoom:                 f32 = 1.0,
	wire_style:           int = 0,
) -> (odin_abs: string, bodin_abs: string, ok: bool) {
	if g == nil || base_rel_or_abs_path == "" do return "", "", false
	abs_base := _vs_resolve_graph_path(base_rel_or_abs_path, context.temp_allocator)
	sib_odin := engine.vg_bodin_sibling_odin_path(abs_base, context.temp_allocator)
	if cs.is_protected_readonly_script_path(sib_odin) || (engine.has_active_project() && engine.path_is_readonly_engine_asset(sib_odin)) {
		return "", "", false
	}

	clean_odin := custom_odin_override
	if strings.trim_space(clean_odin) == "" {
		existing_odin := ""
		if open_txt, is_open := cs.get_open_tab_text(sib_odin, context.temp_allocator); is_open {
			existing_odin = open_txt
		} else if os.exists(sib_odin) {
			if raw, rerr := os.read_entire_file(sib_odin, context.temp_allocator); rerr == nil {
				existing_odin = string(raw)
			}
		}
		target_dir := filepath.dir(sib_odin)
		dir_pkg, _ := engine.expected_odin_package_for_dir(target_dir, sib_odin, context.temp_allocator)
		sym_pref := ""
		if strings.trim_space(existing_odin) == "" && engine.dir_has_sibling_odin_decl(target_dir, sib_odin, {"State", "on_init", "on_tick"}) {
			sym_pref = sanitize_odin_ident(g.name != "" ? g.name : strings.trim_suffix(filepath.base(sib_odin), ".odin"), context.temp_allocator)
		}
		clean_odin = transpile_graph_to_clean_v2_odin(g, existing_odin, context.temp_allocator, dir_pkg, sym_pref)
	}

	o_p, b_p, saved := engine.vg_save_bodin_v2_pair(g, abs_base, clean_odin, pan, zoom, wire_style)
	if !saved do return "", "", false
	cs.reload_file_tab_from_disk(o_p)
	engine.visual_script_invalidate_cached_graph(base_rel_or_abs_path)
	return strings.clone(o_p, context.temp_allocator), strings.clone(b_p, context.temp_allocator), true
}

// Saves a plain `.odin` script visually WITHOUT creating any `.bodin` sidecar next to it.
// Only modifies `.odin` when declarations actually changed, and persists pan/zoom, comments,
// and loose unwired WIP `BP_NODES` asynchronously under `library/graph_layout/`.
save_pure_odin_only :: proc(
	g:                    ^engine.Visual_Graph,
	odin_rel_or_abs_path: string,
	custom_odin_override: string = "",
	pan:                  [2]f32 = {},
	zoom:                 f32 = 1.0,
	wire_style:           int = 0,
) -> (odin_abs: string, ok: bool) {
	if g == nil || odin_rel_or_abs_path == "" do return "", false
	abs_base := _vs_resolve_graph_path(odin_rel_or_abs_path, context.temp_allocator)
	sib_odin := engine.vg_bodin_sibling_odin_path(abs_base, context.temp_allocator)
	if sib_odin == "" do return "", false
	if cs.is_protected_readonly_script_path(sib_odin) || (engine.has_active_project() && engine.path_is_readonly_engine_asset(sib_odin)) {
		return "", false
	}

	existing_odin := ""
	if open_txt, is_open := cs.get_open_tab_text(sib_odin, context.temp_allocator); is_open {
		existing_odin = open_txt
	} else if os.exists(sib_odin) {
		if raw, rerr := os.read_entire_file(sib_odin, context.temp_allocator); rerr == nil {
			existing_odin = string(raw)
		}
	}

	target_odin := custom_odin_override
	if strings.trim_space(target_odin) == "" {
		target_dir := filepath.dir(sib_odin)
		dir_pkg, _ := engine.expected_odin_package_for_dir(target_dir, sib_odin, context.temp_allocator)
		sym_pref := ""
		if strings.trim_space(existing_odin) == "" && engine.dir_has_sibling_odin_decl(target_dir, sib_odin, {"State", "on_init", "on_tick"}) {
			sym_pref = sanitize_odin_ident(g.name != "" ? g.name : strings.trim_suffix(filepath.base(sib_odin), ".odin"), context.temp_allocator)
		}
		target_odin = transpile_graph_to_clean_v2_odin(g, existing_odin, context.temp_allocator, dir_pkg, sym_pref)
	}

	disk_existing := ""
	if os.exists(sib_odin) {
		if raw_d, derr := os.read_entire_file(sib_odin, context.temp_allocator); derr == nil {
			disk_existing = string(raw_d)
		}
	}

	if !os.exists(sib_odin) || target_odin != disk_existing {
		if dir := filepath.dir(sib_odin); dir != "" && dir != "." {
			_ = os.make_directory_all(dir)
		}
		if !engine.os_write_file_atomic(sib_odin, transmute([]u8)target_odin, context.temp_allocator) {
			return "", false
		}
		cs.reload_file_tab_from_disk(sib_odin)
	}

	engine.vg_save_local_layout_cache_async(sib_odin, g, pan, zoom, wire_style)
	engine.visual_script_invalidate_cached_graph(odin_rel_or_abs_path)
	return strings.clone(sib_odin, context.temp_allocator), true
}

// Qualifies bare standard Odin math function calls (`sin(...)`, `atan2(...)`, ...) and
// constants (`PI`, `TAU`) strictly on identifier token boundaries, skipping strings/runes
// and already-qualified `pkg.ident` selectors.
@(private = "package")
_qualify_odin_math_expr :: proc(expr: string, allocator := context.temp_allocator) -> string {
	if len(expr) == 0 do return ""
	is_id_start :: #force_inline proc(b: byte) -> bool {
		return (b >= 'a' && b <= 'z') || (b >= 'A' && b <= 'Z') || b == '_'
	}
	is_id_byte :: #force_inline proc(b: byte) -> bool {
		return is_id_start(b) || (b >= '0' && b <= '9')
	}
	sb := strings.builder_make(0, len(expr) + 32, allocator)
	i := 0
	n := len(expr)
	in_dq, in_sq, in_bt, esc := false, false, false, false
	for i < n {
		c := expr[i]
		if in_bt {
			strings.write_byte(&sb, c)
			if c == '`' do in_bt = false
			i += 1
			continue
		}
		if in_dq {
			strings.write_byte(&sb, c)
			if esc { esc = false } else if c == '\\' { esc = true } else if c == '"' { in_dq = false }
			i += 1
			continue
		}
		if in_sq {
			strings.write_byte(&sb, c)
			if esc { esc = false } else if c == '\\' { esc = true } else if c == '\'' { in_sq = false }
			i += 1
			continue
		}
		if c == '"' { in_dq = true; strings.write_byte(&sb, c); i += 1; continue }
		if c == '\'' { in_sq = true; strings.write_byte(&sb, c); i += 1; continue }
		if c == '`' { in_bt = true; strings.write_byte(&sb, c); i += 1; continue }
		if c >= '0' && c <= '9' {
			ne := _scan_odin_number_lit(expr, i)
			strings.write_string(&sb, expr[i:ne])
			i = ne
			continue
		}

		if is_id_start(c) {
			s := i
			for i < n && is_id_byte(expr[i]) do i += 1
			tok := expr[s:i]
			// Never re-qualify if preceded by `.` (e.g. `math.sin`, `st.PI`)
			prev_is_dot := s > 0 && expr[s - 1] == '.'
			// Peek past spaces to see if this token is invoked as a call `fn(`
			k := i
			for k < n && (expr[k] == ' ' || expr[k] == '\t') do k += 1
			is_call := k < n && expr[k] == '('
			if !prev_is_dot {
				if is_call {
					switch tok {
					case "sin", "cos", "tan", "asin", "acos", "atan", "atan2",
					     "sqrt", "floor", "ceil", "round", "exp", "ln", "pow", "lerp":
						strings.write_string(&sb, "math.")
						strings.write_string(&sb, tok)
						continue
					case "length", "normalize", "normalize0", "dot", "cross", "distance":
						strings.write_string(&sb, "linalg.")
						strings.write_string(&sb, tok)
						continue
					case "log":
						// 1-arg `log(x)` -> `math.ln(x)`, 2-arg `log(x, base)` -> `math.log(x, base)`
						top_commas := 0
						par_d := 0
						for scan := k; scan < n; scan += 1 {
							sc := expr[scan]
							if sc == '(' do par_d += 1
							else if sc == ')' {
								par_d -= 1
								if par_d == 0 do break
							} else if sc == ',' && par_d == 1 {
								top_commas += 1
							}
						}
						strings.write_string(&sb, top_commas >= 1 ? "math.log" : "math.ln")
						continue
					}
				} else if tok == "TAU" {
					strings.write_string(&sb, "f32(math.TAU)")
					continue
				} else if tok == "PI" {
					strings.write_string(&sb, "f32(math.PI)")
					continue
				} else if tok == "E" {
					strings.write_string(&sb, "f32(math.E)")
					continue
				}
			}
			strings.write_string(&sb, tok)
			continue
		}
		strings.write_byte(&sb, c)
		i += 1
	}
	qual := strings.to_string(sb)
	if strings.index_byte(qual, '%') >= 0 {
		res := _rewrite_odin_float_mod(qual, allocator)
		strings.builder_destroy(&sb)
		return res
	}
	return qual
}

// Rewrites Odin-illegal float `%` modulo operators inside `Math_Expr` into `math.mod(f32(lhs), f32(rhs))`
// preserving parenthesized sub-expressions and left-to-right multiplicative precedence (`a * b % c` -> `math.mod(f32(a * b), f32(c))`,
// `x + a % b * c` -> `x + math.mod(f32(a), f32(b)) * c`, `a % b % c` -> `math.mod(f32(math.mod(f32(a), f32(b))), f32(c))`).
@(private = "file")
_rewrite_odin_float_mod :: proc(expr: string, allocator := context.temp_allocator, depth := 0) -> string {
	if depth > 16 || strings.index_byte(expr, '%') < 0 do return strings.clone(expr, allocator)

	// 1. Recursively rewrite inside top-level `(...)` groups first so nested `sin(t % 1.0)` works cleanly.
	sb := strings.builder_make(0, len(expr) + 16, context.temp_allocator)
	i := 0
	for i < len(expr) {
		c := expr[i]
		if c == '"' || c == '\'' || c == '`' {
			q := c
			strings.write_byte(&sb, c)
			i += 1
			for i < len(expr) {
				cc := expr[i]
				strings.write_byte(&sb, cc)
				i += 1
				if q != '`' && cc == '\\' && i < len(expr) {
					strings.write_byte(&sb, expr[i])
					i += 1
					continue
				}
				if cc == q do break
			}
			continue
		}
		if c == '(' {
			d := 1
			j := i + 1
			in_sq: byte = 0
			for j < len(expr) && d > 0 {
				ch := expr[j]
				if in_sq != 0 {
					if in_sq != '`' && ch == '\\' && j + 1 < len(expr) { j += 2; continue }
					if ch == in_sq do in_sq = 0
					j += 1
					continue
				}
				if ch == '"' || ch == '\'' || ch == '`' { in_sq = ch; j += 1; continue }
				if ch == '(' do d += 1
				else if ch == ')' do d -= 1
				if d > 0 do j += 1
			}
			if d == 0 {
				inner := _rewrite_odin_float_mod(expr[i + 1 : j], context.temp_allocator, depth + 1)
				strings.write_byte(&sb, '(')
				strings.write_string(&sb, inner)
				strings.write_byte(&sb, ')')
				i = j + 1
				continue
			}
		}
		strings.write_byte(&sb, c)
		i += 1
	}
	cur := strings.to_string(sb)

	// 2. Iteratively rewrite each top-level `%` left-to-right.
	for _ in 0 ..< 32 {
		mod_pos := -1
		pd, bd, cd := 0, 0, 0
		in_q: byte = 0
		for k := 0; k < len(cur); k += 1 {
			ch := cur[k]
			if in_q != 0 {
				if in_q != '`' && ch == '\\' { k += 1; continue }
				if ch == in_q do in_q = 0
				continue
			}
			if ch == '"' || ch == '\'' || ch == '`' { in_q = ch; continue }
			if ch == '(' do pd += 1
			else if ch == ')' && pd > 0 do pd -= 1
			else if ch == '[' do bd += 1
			else if ch == ']' && bd > 0 do bd -= 1
			else if ch == '{' do cd += 1
			else if ch == '}' && cd > 0 do cd -= 1
			else if ch == '%' && pd == 0 && bd == 0 && cd == 0 {
				if k + 1 < len(cur) && (cur[k + 1] == '%' || cur[k + 1] == '=') {
					k += 1
					continue
				}
				mod_pos = k
				break
			}
		}
		if mod_pos < 0 do break

		// Find LHS start (multiplicative precedence: includes `*`/`/`, stops at binary `+`/`-`, comparisons, `,`, `?`, `:`).
		ls := mod_pos - 1
		for ls >= 0 && (cur[ls] == ' ' || cur[ls] == '\t') do ls -= 1
		p_d, b_d, c_d := 0, 0, 0
		for ls >= 0 {
			ch := cur[ls]
			if ch == ')' do p_d += 1
			else if ch == '(' { if p_d == 0 { ls += 1; break }; p_d -= 1 }
			else if ch == ']' do b_d += 1
			else if ch == '[' { if b_d == 0 { ls += 1; break }; b_d -= 1 }
			else if ch == '}' do c_d += 1
			else if ch == '{' { if c_d == 0 { ls += 1; break }; c_d -= 1 }
			else if p_d == 0 && b_d == 0 && c_d == 0 {
				if ch == ',' || ch == '?' || ch == ':' || ch == '=' || ch == '<' || ch == '>' || ch == '&' || ch == '|' || ch == ';' {
					ls += 1
					break
				}
				if ch == '+' || ch == '-' {
					if ls > 0 && _is_sci_exp_e(cur, ls - 1) {
						ls -= 1
						continue
					}
					pk := ls - 1
					for pk >= 0 && (cur[pk] == ' ' || cur[pk] == '\t') do pk -= 1
					is_unary := pk < 0 || cur[pk] == '(' || cur[pk] == '[' || cur[pk] == ',' || cur[pk] == '?' || cur[pk] == ':' ||
					            cur[pk] == '=' || cur[pk] == '<' || cur[pk] == '>' || cur[pk] == '&' || cur[pk] == '|' ||
					            cur[pk] == '*' || cur[pk] == '/' || cur[pk] == '+' || cur[pk] == '-'
					if !is_unary {
						ls += 1
						break
					}
				}
			}
			ls -= 1
		}
		if ls < 0 do ls = 0

		// Find RHS end (unary/primary operand: stops at binary `*`/`/`/`%`/`+`/`-`, comparisons, `,`, `?`, `:`).
		re := mod_pos + 1
		for re < len(cur) && (cur[re] == ' ' || cur[re] == '\t') do re += 1
		for re < len(cur) && (cur[re] == '+' || cur[re] == '-' || cur[re] == '!') {
			re += 1
			for re < len(cur) && (cur[re] == ' ' || cur[re] == '\t') do re += 1
		}
		p_d, b_d, c_d = 0, 0, 0
		for re < len(cur) {
			ch := cur[re]
			if ch == '(' do p_d += 1
			else if ch == ')' { if p_d == 0 do break; p_d -= 1 }
			else if ch == '[' do b_d += 1
			else if ch == ']' { if b_d == 0 do break; b_d -= 1 }
			else if ch == '{' do c_d += 1
			else if ch == '}' { if c_d == 0 do break; c_d -= 1 }
			else if p_d == 0 && b_d == 0 && c_d == 0 {
				if (ch == '+' || ch == '-') && re > 0 && _is_sci_exp_e(cur, re - 1) {
					re += 1
					continue
				}
				if ch == '*' || ch == '/' || ch == '%' || ch == '+' || ch == '-' ||
				   ch == ',' || ch == '?' || ch == ':' || ch == '=' || ch == '<' || ch == '>' || ch == '&' || ch == '|' || ch == ';' {
					break
				}
			}
			re += 1
		}
		lhs := strings.trim_space(cur[ls:mod_pos])
		rhs := strings.trim_space(cur[mod_pos + 1 : re])
		if lhs == "" || rhs == "" do break
		cur = fmt.tprintf("%smath.mod(f32(%s), f32(%s))%s", cur[:ls], lhs, rhs, cur[re:])
	}
	return strings.clone(cur, allocator)
}

// Returns true ONLY when `s[e_idx]` is the exponent `'e'`/`'E'` of a numeric literal (`1e-5`, `2.5E+3`),
// never when it is the final character of an identifier like `time-1` or `scale-1`.
@(private = "file")
_is_sci_exp_e :: proc(s: string, e_idx: int) -> bool {
	if e_idx <= 0 || e_idx >= len(s) do return false
	if s[e_idx] != 'e' && s[e_idx] != 'E' do return false
	k := e_idx - 1
	has_digit := false
	seen_dot := false
	for k >= 0 {
		c := s[k]
		if c >= '0' && c <= '9' {
			has_digit = true
			k -= 1
		} else if c == '_' {
			k -= 1
		} else if c == '.' && !seen_dot {
			seen_dot = true
			k -= 1
		} else {
			break
		}
	}
	if !has_digit do return false
	if k >= 0 {
		prev := s[k]
		if (prev >= 'a' && prev <= 'z') || (prev >= 'A' && prev <= 'Z') || prev == '_' {
			return false
		}
	}
	return true
}
