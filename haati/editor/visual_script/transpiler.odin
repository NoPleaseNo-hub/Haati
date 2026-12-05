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
import "core:os"
import "core:path/filepath"
import "core:slice"
import "core:strings"
import cs "haati:editor/code_studio"
import "haati:engine"
import hot "haati:engine/hot_api"

sanitize_odin_ident :: cs.sanitize_odin_ident

@(private = "file")
_node_has_var_pin_collision :: proc(g: ^engine.Visual_Graph, n: ^engine.VG_Node) -> bool {
	if g == nil || n == nil do return false
	for v in g.variables {
		vid := sanitize_odin_ident(v.name, context.temp_allocator)
		if vid == "api" || vid == "self" || vid == "bp" || vid == "dt" do return true
		for p in n.inputs {
			if p.pin_type != .Exec && sanitize_odin_ident(p.name, context.temp_allocator) == vid {
				return true
			}
		}
		for p in n.outputs {
			if p.pin_type != .Exec && sanitize_odin_ident(p.name, context.temp_allocator) == vid {
				return true
			}
		}
	}
	return false
}

@(private)
_pin_odin_type_in_graph :: proc(g: ^engine.Visual_Graph, p: engine.VG_Pin_Def, allocator := context.temp_allocator) -> string {
	ck := engine.vg_pin_container_kind(p)
	v_tmp := engine.VG_Var_Decl{
		pin_type         = p.pin_type,
		is_array         = p.is_array || ck != .Single,
		container_kind   = ck,
		custom_type_name = p.custom_type_name,
	}
	return engine.vg_var_odin_type_ex(g, v_tmp, allocator)
}

@(private = "file")
_pin_def_from_var_decl :: #force_inline proc(v: engine.VG_Var_Decl) -> engine.VG_Pin_Def {
	return engine.VG_Pin_Def{
		pin_type         = v.pin_type,
		custom_type_name = v.custom_type_name,
		default_f32      = v.default_f32,
		default_int      = v.default_int,
		default_i64      = v.default_i64,
		default_u64      = v.default_u64,
		default_f64      = v.default_f64,
		default_bool     = v.default_bool,
		default_vec2     = v.default_vec2,
		default_vec3     = v.default_vec3,
		default_vec4     = v.default_vec4,
		default_str      = v.default_str,
	}
}

@(private = "file")
_emit_hot_call_frame_inputs :: proc(
	b:            ^strings.Builder,
	g:            ^engine.Visual_Graph,
	clean_graph:  string,
	n:            ^engine.VG_Node,
	indent:       string,
	frame_expr:   string,
	start_pin:    int,
	start_slot:   int,
	use_in_param: bool,
) -> int {
	arg_idx := start_slot
	for pi in start_pin ..< len(n.inputs) {
		if arg_idx >= hot.HOT_MAX_ARGS do break
		p := n.inputs[pi]
		if p.pin_type == .Exec || p.split_parent_name != "" do continue
		exp := use_in_param ? fmt.tprintf("in_%d", pi) : _transpile_input_expr(g, clean_graph, n, pi, 0)
		if p.pass_mode == .By_Reference {
			fmt.sbprintf(b, "%s%s.inputs[%d] = {{pin_type = .%v, pass_mode = .By_Reference, ref_ptr = %s}}\n", indent, frame_expr, arg_idx, p.pin_type, exp)
		} else if engine.vg_pin_container_kind(p) == .Slice {
			fmt.sbprintf(b, "%s%s.inputs[%d] = {{pin_type = .%v, pass_mode = .Copy_Value, ref_ptr = rawptr(raw_data(%s)), slice_len = i32(len(%s)), slice_cap = -1}}\n", indent, frame_expr, arg_idx, p.pin_type, exp, exp)
		} else if p.pin_type == .Enum_U8 || p.pin_type == .BitSet_U8 {
			fmt.sbprintf(b, "%s%s.inputs[%d] = {{pin_type = .%v, pass_mode = .Copy_Value, val_u8 = u8(%s)}}\n", indent, frame_expr, arg_idx, p.pin_type, exp)
		} else if p.pin_type == .Gameplay_Tag {
			fmt.sbprintf(b, "%s%s.inputs[%d] = {{pin_type = .Gameplay_Tag, pass_mode = .Copy_Value, val_u32 = u32(%s)}}\n", indent, frame_expr, arg_idx, exp)
		} else if p.pin_type == .Struct_Val {
			st_t := _pin_odin_type_in_graph(g, p, context.temp_allocator)
			fmt.sbprintf(b, "%s{{ _sv_%d := %s; hot.slot_write_struct(api, &%s.inputs[%d], &_sv_%d, %q) }}\n", indent, arg_idx, exp, frame_expr, arg_idx, arg_idx, st_t)
		} else if p.pin_type == .String && p.custom_type_name == "string" {
			fmt.sbprintf(b, "%shot.slot_write_string_alloc(api, &%s.inputs[%d], %s)\n", indent, frame_expr, arg_idx, exp)
		} else {
			fmt.sbprintf(b, "%s%s.inputs[%d] = {{pin_type = .%v, pass_mode = .Copy_Value, %s = %s}}\n", indent, frame_expr, arg_idx, p.pin_type, _slot_field_for_pin(p.pin_type), exp)
		}
		arg_idx += 1
	}
	return arg_idx
}

@(private = "file")
_emit_lifecycle_event_proc :: proc(
	b:          ^strings.Builder,
	g:          ^engine.Visual_Graph,
	clean_name: string,
	kind:       engine.VG_Node_Kind,
	proc_sym:   string,
	is_trigger: bool = false,
) {
	for n in g.nodes {
		if n.kind == kind && n.enabled {
			_emit_proc_entry_boilerplate(b, clean_name, proc_sym, false, is_trigger = is_trigger)
			entry_next := 0
			for w in g.wires do if w.from_uid == n.uid && w.from_pin == 0 { entry_next = w.to_uid; break }
			visited := make(map[int]bool, context.temp_allocator)
			_emit_exec_chain(b, g, clean_name, entry_next, "\t", &visited, 0)
			_emit_proc_exit_boilerplate(b, false)
			break
		}
	}
}

// Formats the clean user-facing Odin signature for Scoped Node Popup Micro-IDE / Inline preview.
// Internal plumbing (`api`, `self`, `bp`, `dt`) remains in scope automatically without cluttering the header.
build_scoped_node_signature :: proc(n: ^engine.VG_Node, g: ^engine.Visual_Graph = nil, allocator := context.temp_allocator) -> string {
	sb := strings.builder_make(allocator)
	fn_name := sanitize_odin_ident(n.title, context.temp_allocator)

	fmt.sbprintf(&sb, "%s :: proc(", fn_name)
	first_in := true
	for p in n.inputs {
		if p.pin_type == .Exec || p.split_parent_name != "" do continue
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
	for p in n.outputs {
		if p.pin_type != .Exec && p.split_parent_name == "" {
			append(&ret_pins, p)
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
	if p.is_array {
		return fmt.tprintf("%s{{}}", _pin_odin_type_in_graph(g, p, context.temp_allocator))
	}
	#partial switch p.pin_type {
	case .Raw_Ptr:        return "nil"
	case .Bool:           return p.default_bool ? "true" : "false"
	case .Int:            return fmt.tprintf("i32(%d)", p.default_int)
	case .Int64:          return fmt.tprintf("i64(%d)", p.default_i64)
	case .U8:             return fmt.tprintf("u8(%d)", u8(p.default_u64 != 0 ? p.default_u64 : u64(max(p.default_int, 0))))
	case .I8:             return fmt.tprintf("i8(%d)", i8(p.default_int))
	case .U16:            return fmt.tprintf("u16(%d)", u16(p.default_u64 != 0 ? p.default_u64 : u64(max(p.default_int, 0))))
	case .I16:            return fmt.tprintf("i16(%d)", i16(p.default_int))
	case .U32:            return fmt.tprintf("u32(%d)", u32(p.default_u64 != 0 ? p.default_u64 : u64(max(p.default_int, 0))))
	case .U64:            return fmt.tprintf("u64(%d)", p.default_u64)
	case .Float:          return fmt.tprintf("f32(%.5f)", p.default_f32)
	case .F64:            return fmt.tprintf("f64(%.8f)", p.default_f64 != 0 ? p.default_f64 : f64(p.default_f32))
	case .Vec2:           return fmt.tprintf("[2]f32{{%.4f, %.4f}}", p.default_vec2.x, p.default_vec2.y)
	case .Vec3:           return fmt.tprintf("[3]f32{{%.4f, %.4f, %.4f}}", p.default_vec3.x, p.default_vec3.y, p.default_vec3.z)
	case .Vec4:           return fmt.tprintf("[4]f32{{%.4f, %.4f, %.4f, %.4f}}", p.default_vec4.x, p.default_vec4.y, p.default_vec4.z, p.default_vec4.w)
	case .Quat:
		q := p.default_vec4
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
				vi := clamp(int(p.default_u64), 0, len(ed.variants) - 1)
				return fmt.tprintf("%s.%s", ename, sanitize_odin_ident(ed.variants[vi], context.temp_allocator))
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
			first := true
			for v, vi in ed.variants {
				if vi >= 8 do break
				if (p.default_u64 & (u64(1) << u64(vi))) != 0 {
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
		st_name := p.custom_type_name != "" ? sanitize_odin_ident(p.custom_type_name, context.temp_allocator) : ""
		// Unassigned `.Struct_Val` falls back to `rawptr` in `vg_var_odin_type_ex`, so its zero default is `nil`.
		return st_name != "" ? fmt.tprintf("%s{{}}", st_name) : "nil"
	}
	return "f32(0)"
}

@(private = "file")
_emit_var_default_expr :: proc(v: engine.VG_Var_Decl, g: ^engine.Visual_Graph) -> string {
	ck := engine.vg_resolve_container_kind(v)
	if ck == .Slice || ck == .Dynamic_Array {
		return "nil"
	}
	if ck != .Single {
		v_type := engine.vg_var_odin_type_ex(g, v, context.temp_allocator)
		if ck == .Fixed_Array && v.pin_type == .Float && len(v.default_f32_list) > 0 {
			max_n := v.array_count > 0 ? v.array_count : 8
			n := min(len(v.default_f32_list), max_n)
			sb := strings.builder_make(context.temp_allocator)
			fmt.sbprintf(&sb, "%s{{", v_type)
			for i in 0 ..< n {
				if i > 0 do strings.write_string(&sb, ", ")
				fmt.sbprintf(&sb, "f32(%.5f)", v.default_f32_list[i])
			}
			strings.write_byte(&sb, '}')
			return strings.to_string(sb)
		}
		if ck == .Bounded_Array && v.pin_type == .Float && len(v.default_f32_list) > 0 {
			max_n := v.array_count > 0 ? v.array_count : 8
			n := min(len(v.default_f32_list), max_n)
			sb := strings.builder_make(context.temp_allocator)
			fmt.sbprintf(&sb, "%s{{data = {{", v_type)
			for i in 0 ..< n {
				if i > 0 do strings.write_string(&sb, ", ")
				fmt.sbprintf(&sb, "f32(%.5f)", v.default_f32_list[i])
			}
			fmt.sbprintf(&sb, "}}, count = %d}}", n)
			return strings.to_string(sb)
		}
		return fmt.tprintf("%s{{}}", v_type)
	}
	return _emit_pin_default_expr(_pin_def_from_var_decl(v), g)
}

@(private = "file")
_slot_field_for_pin :: proc(pt: hot.Hot_Pin_Type) -> string {
	#partial switch pt {
	case .Bool:                   return "val_bool"
	case .Int:                    return "val_int"
	case .Int64:                  return "val_i64"
	case .U8, .Enum_U8, .BitSet_U8: return "val_u8"
	case .I8:                     return "val_i8"
	case .U16:                    return "val_u16"
	case .I16:                    return "val_i16"
	case .U32:                    return "val_u32"
	case .U64:                    return "val_u64"
	case .Float:                  return "val_f32"
	case .F64:                    return "val_f64"
	case .Vec2:                   return "val_vec2"
	case .Vec3:                   return "val_vec3"
	case .Vec4:                   return "val_vec4"
	case .Quat:                   return "val_quat"
	case .String, .Asset:         return "val_cstr"
	case .Entity:                 return "val_ent"
	case .Delegate:               return "val_delegate"
	case .Raw_Ptr:                return "val_ptr"
	case .Gameplay_Tag:           return "val_u32"
	}
	return "val_f32"
}

@(private = "file")
_slot_read_call_for_pin :: proc(p: engine.VG_Pin_Def, slot_expr: string, is_ref: bool = false, g: ^engine.Visual_Graph = nil) -> string {
	if engine.vg_pin_container_kind(p) == .Slice {
		elem_t := _pin_odin_type_in_graph(g, engine.VG_Pin_Def{pin_type = p.pin_type, custom_type_name = p.custom_type_name}, context.temp_allocator)
		return fmt.tprintf("(proc(s: ^hot.Hot_Slot) -> []%s {{ d, l := hot.slot_read_slice_raw(s); return (d != nil && l > 0) ? ([^]%s)(d)[:l] : nil }})(%s)", elem_t, elem_t, slot_expr)
	}
	#partial switch p.pin_type {
	case .Raw_Ptr:        return is_ref ? fmt.tprintf("hot.slot_ref_rawptr(%s)", slot_expr) : fmt.tprintf("hot.slot_read_rawptr(%s)", slot_expr)
	case .Gameplay_Tag:   return is_ref ? fmt.tprintf("hot.slot_ref_tag(%s)", slot_expr)    : fmt.tprintf("hot.slot_read_tag(%s)", slot_expr)
	case .Float:          return is_ref ? fmt.tprintf("hot.slot_ref_f32(%s)", slot_expr)    : fmt.tprintf("hot.slot_read_f32(%s)", slot_expr)
	case .F64:            return is_ref ? fmt.tprintf("hot.slot_ref_f64(%s)", slot_expr)    : fmt.tprintf("hot.slot_read_f64(%s)", slot_expr)
	case .Vec2:           return is_ref ? fmt.tprintf("hot.slot_ref_vec2(%s)", slot_expr)   : fmt.tprintf("hot.slot_read_vec2(%s)", slot_expr)
	case .Vec3:           return is_ref ? fmt.tprintf("hot.slot_ref_vec3(%s)", slot_expr)   : fmt.tprintf("hot.slot_read_vec3(%s)", slot_expr)
	case .Vec4:           return is_ref ? fmt.tprintf("hot.slot_ref_vec4(%s)", slot_expr)   : fmt.tprintf("hot.slot_read_vec4(%s)", slot_expr)
	case .Quat:           return is_ref ? fmt.tprintf("hot.slot_ref_quat(%s)", slot_expr)   : fmt.tprintf("hot.slot_read_quat(%s)", slot_expr)
	case .Int:            return is_ref ? fmt.tprintf("hot.slot_ref_int(%s)", slot_expr)    : fmt.tprintf("hot.slot_read_int(%s)", slot_expr)
	case .Int64:          return is_ref ? fmt.tprintf("hot.slot_ref_i64(%s)", slot_expr)    : fmt.tprintf("hot.slot_read_i64(%s)", slot_expr)
	case .U8:             return is_ref ? fmt.tprintf("hot.slot_ref_u8(%s)", slot_expr)     : fmt.tprintf("hot.slot_read_u8(%s)", slot_expr)
	case .I8:             return is_ref ? fmt.tprintf("hot.slot_ref_i8(%s)", slot_expr)     : fmt.tprintf("hot.slot_read_i8(%s)", slot_expr)
	case .U16:            return is_ref ? fmt.tprintf("hot.slot_ref_u16(%s)", slot_expr)    : fmt.tprintf("hot.slot_read_u16(%s)", slot_expr)
	case .I16:            return is_ref ? fmt.tprintf("hot.slot_ref_i16(%s)", slot_expr)    : fmt.tprintf("hot.slot_read_i16(%s)", slot_expr)
	case .U32:            return is_ref ? fmt.tprintf("hot.slot_ref_u32(%s)", slot_expr)    : fmt.tprintf("hot.slot_read_u32(%s)", slot_expr)
	case .U64:            return is_ref ? fmt.tprintf("hot.slot_ref_u64(%s)", slot_expr)    : fmt.tprintf("hot.slot_read_u64(%s)", slot_expr)
	case .Bool:           return is_ref ? fmt.tprintf("hot.slot_ref_bool(%s)", slot_expr)   : fmt.tprintf("hot.slot_read_bool(%s)", slot_expr)
	case .Entity:         return is_ref ? fmt.tprintf("hot.slot_ref_entity(%s)", slot_expr) : fmt.tprintf("hot.slot_read_entity(%s)", slot_expr)
	case .String, .Asset:
		if p.pin_type == .String && p.custom_type_name == "string" {
			return fmt.tprintf("hot.slot_read_string(%s)", slot_expr)
		}
		return fmt.tprintf("hot.slot_read_cstr(%s)", slot_expr)
	case .Enum_U8, .BitSet_U8:
		tname := _pin_odin_type_in_graph(g, p, context.temp_allocator)
		if is_ref {
			return fmt.tprintf("(cast(^%s)hot.slot_ref_u8(%s))", tname, slot_expr)
		}
		return fmt.tprintf("%s(hot.slot_read_u8(%s))", tname, slot_expr)
	case .Struct_Val:
		tname := _pin_odin_type_in_graph(g, p, context.temp_allocator)
		if is_ref {
			return fmt.tprintf("(cast(^%s)hot.slot_ref_struct_bytes(%s))", tname, slot_expr)
		}
		return fmt.tprintf("(proc(s: ^hot.Hot_Slot) -> %s {{ v, _ := hot.slot_read_struct(s, %s, %q); return v }})(%s)", tname, tname, tname, slot_expr)
	}
	return "f32(0)"
}

@(private = "file")
_emit_autocast_expr :: proc(g: ^engine.Visual_Graph, src_expr: string, src_p, dst_p: engine.VG_Pin_Def) -> string {
	sp := src_p.pin_type
	dp := dst_p.pin_type
	if sp == dp do return src_expr

	// Zero-cost `^T` / addressable -> `rawptr` or guarded `rawptr` -> value cast
	if dp == .Raw_Ptr {
		if sp == .Entity do return fmt.tprintf("rawptr(uintptr((%s).index))", src_expr)
		if sp == .U64 || sp == .Int64 do return fmt.tprintf("rawptr(uintptr(%s))", src_expr)
		return fmt.tprintf("rawptr(%s)", src_expr)
	}
	if sp == .Raw_Ptr {
		dt_t := _pin_odin_type_in_graph(g, dst_p, context.temp_allocator)
		return fmt.tprintf(
			"(proc(p: rawptr, api: ^hot.Engine_Hot_API) -> %s {{ if pok, preason := hot.validate_raw_ptr(p, align_of(%s)); !pok {{ if api != nil && api.report_sandbox_fault != nil {{ api.report_sandbox_fault(preason, #file, #procedure, #line) }}; _z: %s; return _z }}; return (cast(^%s)p)^ }})(%s, api)",
			dt_t, dt_t, dt_t, dt_t, src_expr,
		)
	}

	if dp == .String {
		if sp == .Bool {
			return fmt.tprintf("((%s) ? cstring(\"true\") : cstring(\"false\"))", src_expr)
		}
		if sp == .Asset || sp == .String {
			return src_expr
		}
		src_t := _pin_odin_type_in_graph(g, src_p, context.temp_allocator)
		fmt_str := "%v"
		if sp == .Float || sp == .F64 do fmt_str = "%.2f"
		return fmt.tprintf(
			"(proc(v: %s) -> cstring {{ b := make([]byte, 96, context.temp_allocator); _ = fmt.bprintf(b[:95], %q, v); return cstring(raw_data(b)) }})(%s)",
			src_t, fmt_str, src_expr,
		)
	}

	// Scalar splat -> vector
	if (sp == .Float || sp == .F64) && (dp == .Vec2 || dp == .Vec3 || dp == .Vec4) {
		ncomp := dp == .Vec2 ? 2 : (dp == .Vec3 ? 3 : 4)
		if ncomp == 2 do return fmt.tprintf("(proc(s: f32) -> [2]f32 {{ return {{s, s}} }})(f32(%s))", src_expr)
		if ncomp == 3 do return fmt.tprintf("(proc(s: f32) -> [3]f32 {{ return {{s, s, s}} }})(f32(%s))", src_expr)
		return fmt.tprintf("(proc(s: f32) -> [4]f32 {{ return {{s, s, s, s}} }})(f32(%s))", src_expr)
	}

	// Vector narrowing -> smaller vector / scalar
	if (sp == .Vec4 || sp == .Vec3 || sp == .Vec2) {
		st_t := engine.vg_pin_odin_type(sp, false)
		dt_t := _pin_odin_type_in_graph(g, dst_p, context.temp_allocator)
		if dp == .Vec3   do return fmt.tprintf("(proc(v: %s) -> %s {{ return {{v.x, v.y, v.z}} }})(%s)", st_t, dt_t, src_expr)
		if dp == .Vec2   do return fmt.tprintf("(proc(v: %s) -> %s {{ return {{v.x, v.y}} }})(%s)", st_t, dt_t, src_expr)
		if dp == .Float  do return fmt.tprintf("(proc(v: %s) -> f32 {{ return v.x }})(%s)", st_t, src_expr)
		if dp == .F64    do return fmt.tprintf("f64((proc(v: %s) -> f32 {{ return v.x }})(%s))", st_t, src_expr)
	}

	// Bool <-> Numeric / Enum
	dt_t := _pin_odin_type_in_graph(g, dst_p, context.temp_allocator)
	if sp == .Bool {
		return fmt.tprintf("((%s) ? %s(1) : %s(0))", src_expr, dt_t, dt_t)
	}
	if dp == .Bool {
		if sp == .Enum_U8 {
			return fmt.tprintf("(u8(%s) != 0)", src_expr)
		}
		return fmt.tprintf("((%s) != 0)", src_expr)
	}
	if sp == .Enum_U8 {
		return fmt.tprintf("%s(u8(%s))", dt_t, src_expr)
	}
	if dp == .Enum_U8 {
		return fmt.tprintf("%s(u8(%s))", dt_t, src_expr)
	}
	return fmt.tprintf("%s(%s)", dt_t, src_expr)
}

@(private = "file")
_resolve_transpiled_delegate_sym :: proc(g: ^engine.Visual_Graph, clean_graph: string, dst_node: ^engine.VG_Node, del_pin_idx: int) -> string {
	for w in g.wires {
		if w.to_uid == dst_node.uid && w.to_pin == del_pin_idx {
			if src_n := engine.vg_find_node(g, w.from_uid); src_n != nil && src_n.kind == .Custom_Proc_Entry {
				p_clean := sanitize_odin_ident(src_n.hot_proc_target != "" ? src_n.hot_proc_target : src_n.title, context.temp_allocator)
				return fmt.tprintf("mhgraph_%s__proc_%s", clean_graph, p_clean)
			}
		}
	}
	if dst_node.hot_proc_target != "" {
		if pn := engine.vg_find_custom_proc_node(g, dst_node.hot_proc_target); pn != nil {
			p_clean := sanitize_odin_ident(pn.hot_proc_target != "" ? pn.hot_proc_target : pn.title, context.temp_allocator)
			return fmt.tprintf("mhgraph_%s__proc_%s", clean_graph, p_clean)
		}
		return sanitize_odin_ident(dst_node.hot_proc_target, context.temp_allocator)
	}
	return ""
}

@(private = "file")
_resolve_array_access :: proc(g: ^engine.Visual_Graph, var_name: string) -> (v_decl: engine.VG_Var_Decl, slice_expr: string, elem_default: string, ck: engine.VG_Container_Kind, ok: bool) {
	vi := engine.vg_find_var_index(g, var_name)
	if vi < 0 do return {}, "", "f32(0)", .Single, false
	v := g.variables[vi]
	v_id := sanitize_odin_ident(v.name, context.temp_allocator)
	ed := _emit_pin_default_expr(_pin_def_from_var_decl(v), g)
	res_ck := engine.vg_resolve_container_kind(v)
	if res_ck == .Bounded_Array {
		return v, fmt.tprintf("_bp.%s.data[:clamp(int(_bp.%s.count), 0, len(_bp.%s.data))]", v_id, v_id, v_id), ed, res_ck, true
	}
	return v, fmt.tprintf("_bp.%s[:]", v_id), ed, res_ck, true
}

@(private = "file")
_transpile_pure_expr :: proc(g: ^engine.Visual_Graph, clean_graph: string, node_uid: int, out_pin: int, want_ref: bool, depth: int) -> string {
	if depth > 24 do return "f32(0)"
	n := engine.vg_find_node(g, node_uid)
	if n == nil || !n.enabled do return "f32(0)"

	// Handle split output sub-pins cleanly (e.g. `HitLoc.x` or `DamageInfo.amount`)
	if out_pin >= 0 && out_pin < len(n.outputs) {
		op := n.outputs[out_pin]
		if op.split_parent_name != "" {
			for po, poi in n.outputs {
				if po.name == op.split_parent_name && po.split_expanded {
					p_expr := _transpile_pure_expr(g, clean_graph, node_uid, poi, false, depth + 1)
					p_type := _pin_odin_type_in_graph(g, po, context.temp_allocator)
					c_type := _pin_odin_type_in_graph(g, op, context.temp_allocator)
					field  := sanitize_odin_ident(op.split_field_name, context.temp_allocator)
					return fmt.tprintf("(proc(v: %s) -> %s {{ return v.%s }})(%s)", p_type, c_type, field, p_expr)
				}
			}
		}
	}

	#partial switch n.kind {
	case .Reroute_Knot:
		if len(n.inputs) > 0 && n.inputs[0].pin_type != .Exec {
			return _transpile_input_expr_ex(g, clean_graph, n, 0, want_ref, depth + 1)
		}
		return "f32(0)"

	case .Auto_Cast:
		src_p := len(n.inputs) > 0 ? n.inputs[0] : engine.VG_Pin_Def{pin_type = .Float}
		dst_p := len(n.outputs) > 0 ? n.outputs[0] : engine.VG_Pin_Def{pin_type = .Int}
		want_addr := (dst_p.pin_type == .Raw_Ptr && src_p.is_addressable)
		src_e := _transpile_input_expr_ex(g, clean_graph, n, 0, want_addr, depth + 1)
		return _emit_autocast_expr(g, src_e, src_p, dst_p)

	case .Event_Tick:
		if out_pin == 1 do return "raw_dt"
		if out_pin == 2 do return "dt"
		return "dt"

	case .Event_On_Trigger:
		if out_pin == 1 do return "_trigger_other"
		return "self"

	case .Custom_Proc_Entry:
		if out_pin == 2 do return "_payload_f32"
		if out_pin == 3 do return "_payload_v2"
		if out_pin == 4 do return "_pressed"
		if out_pin >= 5 && out_pin < len(n.outputs) {
			return fmt.tprintf("_proc_param_%d", out_pin)
		}
		return "f32(0)"

	case .For_Loop:
		if out_pin == 1 do return fmt.tprintf("_loop_i_%d", n.uid)
		if out_pin == 3 && (n.for_mode == .For_In_Value || n.for_mode == .For_In_Ref) {
			if n.for_mode == .For_In_Ref && want_ref {
				return fmt.tprintf("&_loop_elem_%d", n.uid)
			}
			return fmt.tprintf("_loop_elem_%d", n.uid)
		}
		return "i32(0)"

	case .Get_Variable:
		if vi := engine.vg_find_var_index(g, n.var_name); vi >= 0 {
			v_field := fmt.tprintf("_bp.%s", sanitize_odin_ident(n.var_name))
			if want_ref do return fmt.tprintf("&%s", v_field)
			return v_field
		}
		return want_ref ? "&_dummy_f32 /* MISSING VARIABLE */" : fmt.tprintf("f32(0) /* MISSING VARIABLE: %s */", n.var_name)

	case .Get_Transform_Pos:
		if want_ref do return "_pos_ptr"
		return "(_pos_ptr != nil ? _pos_ptr^ : [3]f32{})"

	case .Get_Transform_Axes:
		tgt_e := _transpile_target_entity_expr(g, clean_graph, n, 0, depth + 1)
		if out_pin == 0      do return fmt.tprintf("hot.get_forward(api, %s)", tgt_e)
		else if out_pin == 1 do return fmt.tprintf("hot.get_right(api, %s)", tgt_e)
		else if out_pin == 2 do return fmt.tprintf("hot.get_up(api, %s)", tgt_e)
		return fmt.tprintf("hot.get_local_euler(api, %s)", tgt_e)

	case .Character_Get_State:
		tgt_e := _transpile_target_entity_expr(g, clean_graph, n, 0, depth + 1)
		if out_pin == 0 {
			return fmt.tprintf("hot.character_get_state(api, %s, nil, nil)", tgt_e)
		} else if out_pin == 1 {
			return fmt.tprintf("(proc(a: ^hot.Engine_Hot_API, e: hot.Hot_Entity) -> [3]f32 {{ v, gn: [3]f32; _ = hot.character_get_state(a, e, &v, &gn); return v }})(api, %s)", tgt_e)
		}
		return fmt.tprintf("(proc(a: ^hot.Engine_Hot_API, e: hot.Hot_Entity) -> [3]f32 {{ v, gn: [3]f32; _ = hot.character_get_state(a, e, &v, &gn); return gn }})(api, %s)", tgt_e)

	case .Make_Struct:
		st_name := n.target_var_or_type
		if st_name == "" && len(n.outputs) > 0 do st_name = n.outputs[0].custom_type_name
		fl, _, _ := engine.vg_struct_layout(g, st_name, context.temp_allocator)
		sb := strings.builder_make(context.temp_allocator)
		fmt.sbprintf(&sb, "_bp_make_%s_%s(", clean_graph, sanitize_odin_ident(st_name, context.temp_allocator))
		for _, fi in fl {
			if fi > 0 do strings.write_string(&sb, ", ")
			arg := fi < len(n.inputs) ? _transpile_input_expr(g, clean_graph, n, fi, depth + 1) : "0"
			strings.write_string(&sb, arg)
		}
		strings.write_byte(&sb, ')')
		return strings.to_string(sb)

	case .Break_Struct:
		st_expr := _transpile_input_expr(g, clean_graph, n, 0, depth + 1)
		if out_pin >= 0 && out_pin < len(n.outputs) {
			st_p := len(n.inputs) > 0 ? n.inputs[0] : engine.VG_Pin_Def{pin_type = .Struct_Val, custom_type_name = n.target_var_or_type}
			op := n.outputs[out_pin]
			st_t := _pin_odin_type_in_graph(g, st_p, context.temp_allocator)
			out_t := _pin_odin_type_in_graph(g, op, context.temp_allocator)
			fld := sanitize_odin_ident(op.name, context.temp_allocator)
			return fmt.tprintf("(proc(s: %s) -> %s {{ return s.%s }})(%s)", st_t, out_t, fld, st_expr)
		}
		return "f32(0)"

	case .BitSet_Op:
		mode := engine.VG_BitSet_Op_Mode(n.sub_op)
		if mode == .Has_Flag {
			set_e  := _transpile_input_expr(g, clean_graph, n, 0, depth + 1)
			flag_e := _transpile_input_expr(g, clean_graph, n, 1, depth + 1)
			return fmt.tprintf("((%s) in (%s))", flag_e, set_e)
		} else if mode == .Is_Empty {
			set_e := _transpile_input_expr(g, clean_graph, n, 0, depth + 1)
			return fmt.tprintf("((%s) == {{}})", set_e)
		}
		return fmt.tprintf("_out_%d_%d", n.uid, out_pin)

	case .Array_Op:
		mode := engine.VG_Array_Op_Mode(n.sub_op)
		v, arr_slice_e, ed, ck, ok := _resolve_array_access(g, n.target_var_or_type)
		if !ok {
			return (mode == .Len) ? "i32(0)" : "f32(0)"
		}
		v_id := sanitize_odin_ident(v.name, context.temp_allocator)
		elem_t := _pin_odin_type_in_graph(g, engine.VG_Pin_Def{pin_type = v.pin_type, custom_type_name = v.custom_type_name}, context.temp_allocator)
		#partial switch mode {
		case .Len:
			return ck == .Bounded_Array ? fmt.tprintf("_bp.%s.count", v_id) : fmt.tprintf("i32(len(_bp.%s))", v_id)
		case .Sub_Slice:
			lo_e := _transpile_input_expr(g, clean_graph, n, 0, depth + 1)
			hi_e := _transpile_input_expr(g, clean_graph, n, 1, depth + 1)
			return fmt.tprintf("(proc(s: []%s, a, b: i32) -> []%s {{ lo := clamp(int(a), 0, len(s)); hi := clamp(int(b), lo, len(s)); return s[lo:hi] }})(%s, %s, %s)", elem_t, elem_t, arr_slice_e, lo_e, hi_e)
		case .Get_Copy:
			idx_e := _transpile_input_expr(g, clean_graph, n, 0, depth + 1)
			if ck == .Bounded_Array {
				return fmt.tprintf("(_bp.%s.count > 0 ? _bp.%s.data[clamp(int(%s), 0, int(_bp.%s.count) - 1)] : %s)", v_id, v_id, idx_e, v_id, ed)
			}
			return fmt.tprintf("(len(_bp.%s) > 0 ? _bp.%s[clamp(int(%s), 0, len(_bp.%s) - 1)] : %s)", v_id, v_id, idx_e, v_id, ed)
		case .Get_Ref:
			idx_e := _transpile_input_expr(g, clean_graph, n, 0, depth + 1)
			if ck == .Bounded_Array {
				if want_ref do return fmt.tprintf("&_bp.%s.data[clamp(int(%s), 0, max(len(_bp.%s.data) - 1, 0))]", v_id, idx_e, v_id)
				return fmt.tprintf("(_bp.%s.count > 0 ? _bp.%s.data[clamp(int(%s), 0, int(_bp.%s.count) - 1)] : %s)", v_id, v_id, idx_e, v_id, ed)
			}
			if want_ref {
				if (ck == .Slice || ck == .Dynamic_Array) {
					if v.pin_type == .Float {
						return fmt.tprintf("(len(_bp.%s) > 0 ? &_bp.%s[clamp(int(%s), 0, len(_bp.%s) - 1)] : &_dummy_f32)", v_id, v_id, idx_e, v_id)
					}
					return fmt.tprintf("(len(_bp.%s) > 0 ? &_bp.%s[clamp(int(%s), 0, len(_bp.%s) - 1)] : new(%s, context.temp_allocator))", v_id, v_id, idx_e, v_id, elem_t)
				}
				return fmt.tprintf("&_bp.%s[clamp(int(%s), 0, max(len(_bp.%s) - 1, 0))]", v_id, idx_e, v_id)
			}
			return fmt.tprintf("(len(_bp.%s) > 0 ? _bp.%s[clamp(int(%s), 0, len(_bp.%s) - 1)] : %s)", v_id, v_id, idx_e, v_id, ed)
		case .Pop, .Append:
			return fmt.tprintf("_out_%d_%d", n.uid, out_pin)
		}
		return "f32(0)"

	case .Call_Hot_Proc:
		is_exec_node := len(n.inputs) > 0 && n.inputs[0].pin_type == .Exec
		if !is_exec_node {
			// Pure `@(bp_node)` function call! Invoke `_bp_pure_call_<clean>_<uid>_out<out_pin>`
			sb := strings.builder_make(context.temp_allocator)
			fmt.sbprintf(&sb, "_bp_pure_%s_%d_out%d(api, self, dt", clean_graph, n.uid, out_pin)
			for _, pi in n.inputs {
				if n.inputs[pi].pin_type == .Exec || n.inputs[pi].split_parent_name != "" do continue
				fmt.sbprintf(&sb, ", %s", _transpile_input_expr(g, clean_graph, n, pi, depth + 1))
			}
			strings.write_byte(&sb, ')')
			return strings.to_string(sb)
		}
		return fmt.tprintf("_out_%d_%d", n.uid, out_pin)

	case .Math_Float:
		a := _transpile_input_expr(g, clean_graph, n, 0, depth + 1)
		b := _transpile_input_expr(g, clean_graph, n, 1, depth + 1)
		switch n.math_op {
		case .Add:      return fmt.tprintf("(%s + %s)", a, b)
		case .Sub:      return fmt.tprintf("(%s - %s)", a, b)
		case .Mul:      return fmt.tprintf("(%s * %s)", a, b)
		case .Div:      return fmt.tprintf("(abs(%s) > 1e-6 ? (%s / %s) : f32(0))", b, a, b)
		case .Sin_Wave: return fmt.tprintf("(math.sin((%s) * math.TAU) * (%s))", a, b)
		case .Damp:     return fmt.tprintf("hot.damp_f32(%s, %s, 8.0, dt)", a, b)
		}

	case .Vec3_Scale_Add:
		base  := _transpile_input_expr(g, clean_graph, n, 0, depth + 1)
		axis  := _transpile_input_expr(g, clean_graph, n, 1, depth + 1)
		scale := _transpile_input_expr(g, clean_graph, n, 2, depth + 1)
		return fmt.tprintf("(%s + (%s) * (%s))", base, axis, scale)

	case .Make_Vec2:
		vx := _transpile_input_expr(g, clean_graph, n, 0, depth + 1)
		vy := _transpile_input_expr(g, clean_graph, n, 1, depth + 1)
		return fmt.tprintf("[2]f32{{f32(%s), f32(%s)}}", vx, vy)

	case .Make_Vec3:
		vx := _transpile_input_expr(g, clean_graph, n, 0, depth + 1)
		vy := _transpile_input_expr(g, clean_graph, n, 1, depth + 1)
		vz := _transpile_input_expr(g, clean_graph, n, 2, depth + 1)
		return fmt.tprintf("[3]f32{{f32(%s), f32(%s), f32(%s)}}", vx, vy, vz)

	case .Make_Vec4:
		vx := _transpile_input_expr(g, clean_graph, n, 0, depth + 1)
		vy := _transpile_input_expr(g, clean_graph, n, 1, depth + 1)
		vz := _transpile_input_expr(g, clean_graph, n, 2, depth + 1)
		vw := _transpile_input_expr(g, clean_graph, n, 3, depth + 1)
		return fmt.tprintf("[4]f32{{f32(%s), f32(%s), f32(%s), f32(%s)}}", vx, vy, vz, vw)

	case .Make_Color, .Make_Literal:
		if len(n.inputs) > 0 {
			return _transpile_input_expr(g, clean_graph, n, 0, depth + 1)
		}
		return "f32(0)"

	case .Anim_Clip_Eval:
		spd  := _transpile_input_expr(g, clean_graph, n, 0, depth + 1)
		norm := _transpile_input_expr(g, clean_graph, n, 1, depth + 1)
		if out_pin == 1 do return fmt.tprintf("math.mod((%s) + dt * (%s), 1.0)", norm, spd)
		return "f32(1.0)"

	case .Anim_Blend_Layered:
		b0 := _transpile_input_expr(g, clean_graph, n, 0, depth + 1)
		b1 := _transpile_input_expr(g, clean_graph, n, 1, depth + 1)
		al := _transpile_input_expr(g, clean_graph, n, 2, depth + 1)
		return fmt.tprintf("math.lerp(%s, %s, clamp(%s, f32(0), f32(1)))", b0, b1, al)

	case .Anim_Spring_Damper:
		cur := _transpile_input_expr(g, clean_graph, n, 0, depth + 1)
		tgt := _transpile_input_expr(g, clean_graph, n, 1, depth + 1)
		spd := _transpile_input_expr(g, clean_graph, n, 2, depth + 1)
		return fmt.tprintf("hot.damp_f32(%s, %s, max(%s, f32(0.01)), dt)", cur, tgt, spd)

	case .VFX_GPU_Curl_Force:
		vel  := _transpile_input_expr(g, clean_graph, n, 0, depth + 1)
		curl := _transpile_input_expr(g, clean_graph, n, 1, depth + 1)
		drag := _transpile_input_expr(g, clean_graph, n, 2, depth + 1)
		return fmt.tprintf("((%s + [3]f32{{math.sin((%s).y * 1.7), math.cos((%s).x * 1.3), math.sin((%s).z * 1.5)}} * ((%s) * dt)) * math.exp(-max(f32(%s), f32(0.0)) * max(dt, f32(0.0))))", vel, vel, vel, vel, curl, drag)

	case .VFX_Color_Size_Life:
		age := _transpile_input_expr(g, clean_graph, n, 0, depth + 1)
		s0  := _transpile_input_expr(g, clean_graph, n, 1, depth + 1)
		s1  := _transpile_input_expr(g, clean_graph, n, 2, depth + 1)
		return fmt.tprintf("math.lerp(%s, %s, clamp(%s, f32(0), f32(1)))", s0, s1, age)

	case .Audio_Random_Container:
		seed := _transpile_input_expr(g, clean_graph, n, 0, depth + 1)
		cnt  := _transpile_input_expr(g, clean_graph, n, 1, depth + 1)
		return fmt.tprintf("i32(clamp(int(math.mod(abs(f32(%s)), f32(1.0)) * f32(max(int(%s), 1))), 0, max(int(%s), 1) - 1))", seed, cnt, cnt)

	case .Audio_Modulate_Pitch_Vol:
		base := _transpile_input_expr(g, clean_graph, n, 0, depth + 1)
		rng  := _transpile_input_expr(g, clean_graph, n, 1, depth + 1)
		seed := _transpile_input_expr(g, clean_graph, n, 2, depth + 1)
		return fmt.tprintf("(f32(%s) + (math.mod(abs(f32(%s)), f32(1.0)) * 2.0 - 1.0) * f32(%s))", base, seed, rng)

	case .AI_Check_Arrival:
		tol := _transpile_input_expr(g, clean_graph, n, 0, depth + 1)
		return fmt.tprintf("hot.ai_check_arrival(api, self, hot.get_pos(api, self), f32(%s))", tol)

	case .Math_Expr:
		expr_txt := strings.trim_space(n.math_expr)
		if expr_txt == "" do return "f32(0)"
		// Qualify standard math functions with `math.` so no `#+feature using-stmt` is required
		qual := expr_txt
		math_fns := [?]string{"sin(", "cos(", "tan(", "sqrt(", "floor(", "ceil(", "round(", "exp(", "pow(", "atan2(", "lerp("}
		for mf in math_fns {
			pref := fmt.tprintf("math.%s", mf)
			if strings.contains(qual, mf) && !strings.contains(qual, pref) {
				qual, _ = strings.replace_all(qual, mf, pref, context.temp_allocator)
			}
		}
		if strings.contains(qual, "TAU") && !strings.contains(qual, "math.TAU") {
			qual, _ = strings.replace_all(qual, "TAU", "f32(math.TAU)", context.temp_allocator)
		}
		if strings.contains(qual, "PI") && !strings.contains(qual, "math.PI") {
			qual, _ = strings.replace_all(qual, "PI", "f32(math.PI)", context.temp_allocator)
		}
		sb := strings.builder_make(context.temp_allocator)
		strings.write_string(&sb, "(proc(")
		for ip, ipi in n.inputs {
			if ipi > 0 do strings.write_string(&sb, ", ")
			fmt.sbprintf(&sb, "%s: f32", sanitize_odin_ident(ip.name, context.temp_allocator))
		}
		if len(n.inputs) > 0 do strings.write_string(&sb, ", ")
		strings.write_string(&sb, "dt: f32) -> f32 { _ = dt; return f32(")
		strings.write_string(&sb, qual)
		strings.write_string(&sb, ") })(")
		for _, ipi in n.inputs {
			if ipi > 0 do strings.write_string(&sb, ", ")
			fmt.sbprintf(&sb, "f32(%s)", _transpile_input_expr(g, clean_graph, n, ipi, depth + 1))
		}
		if len(n.inputs) > 0 do strings.write_string(&sb, ", ")
		strings.write_string(&sb, "dt)")
		return strings.to_string(sb)

	case .Odin_Function_Node:
		if n.is_pure {
			sb := strings.builder_make(context.temp_allocator)
			fmt.sbprintf(&sb, "_node_%s_%d_body(api, self, &_bp, dt", clean_graph, n.uid)
			for ip, ipi in n.inputs {
				if ip.pin_type == .Exec || ip.split_parent_name != "" do continue
				fmt.sbprintf(&sb, ", %s", _transpile_input_expr(g, clean_graph, n, ipi, depth + 1))
			}
			strings.write_byte(&sb, ')')
			return strings.to_string(sb)
		}
		return fmt.tprintf("_out_%d_%d", n.uid, out_pin)

	case .Call_Proc:
		if n.is_pure {
			sb := strings.builder_make(context.temp_allocator)
			if n.call_import_alias != "" {
				fmt.sbprintf(&sb, "%s.%s(", n.call_import_alias, sanitize_odin_ident(n.hot_proc_target, context.temp_allocator))
			} else {
				fmt.sbprintf(&sb, "%s(", sanitize_odin_ident(n.hot_proc_target, context.temp_allocator))
			}
			first := true
			for ip, ipi in n.inputs {
				if ip.pin_type == .Exec || ip.split_parent_name != "" do continue
				if !first do strings.write_string(&sb, ", ")
				first = false
				strings.write_string(&sb, _transpile_input_expr(g, clean_graph, n, ipi, depth + 1))
			}
			strings.write_byte(&sb, ')')
			return strings.to_string(sb)
		}
		return fmt.tprintf("_out_%d_%d", n.uid, out_pin)

	case .Set_Variable, .Set_Transform_Pos, .Branch_If, .Set_Time_Scale,
	     .Or_Branch, .Delay_Timer, .Cooldown_Gate, .Spawn_Prefab,
	     .Physics_Raycast, .Physics_Overlap_Sphere, .Character_Jump, .CSG_Brush_Stamp,
	     .CSG_Bend_Beam, .CSG_Dent_Stamp, .CSG_Slice_Plane, .CSG_Paint_Damage_Mat,
	     .Get_Component, .EQS_Run_Query:
		return fmt.tprintf("_out_%d_%d", n.uid, out_pin)
	}
	return "f32(0)"
}

@(private = "file")
_transpile_input_expr_ex :: proc(g: ^engine.Visual_Graph, clean_graph: string, dst_node: ^engine.VG_Node, in_pin: int, want_ref_override: bool, depth: int) -> string {
	if in_pin < 0 || in_pin >= len(dst_node.inputs) do return "f32(0)"
	pdef := dst_node.inputs[in_pin]
	want_ref := want_ref_override || (pdef.pass_mode == .By_Reference)

	// Reassemble expanded split child pins when no wire targets the collapsed parent
	if pdef.split_expanded && !want_ref {
		child_exprs := make([dynamic]string, 0, 8, context.temp_allocator)
		for cp, cpi in dst_node.inputs {
			if cp.split_parent_name == pdef.name {
				append(&child_exprs, _transpile_input_expr(g, clean_graph, dst_node, cpi, depth + 1))
			}
		}
		if pdef.pin_type == .Vec2 && len(child_exprs) >= 2 {
			return fmt.tprintf("[2]f32{{%s, %s}}", child_exprs[0], child_exprs[1])
		} else if pdef.pin_type == .Vec3 && len(child_exprs) >= 3 {
			return fmt.tprintf("[3]f32{{%s, %s, %s}}", child_exprs[0], child_exprs[1], child_exprs[2])
		} else if (pdef.pin_type == .Vec4 || pdef.pin_type == .Quat) && len(child_exprs) >= 4 {
			return fmt.tprintf("[4]f32{{%s, %s, %s, %s}}", child_exprs[0], child_exprs[1], child_exprs[2], child_exprs[3])
		} else if pdef.pin_type == .Struct_Val && pdef.custom_type_name != "" {
			sb := strings.builder_make(context.temp_allocator)
			fmt.sbprintf(&sb, "_bp_make_%s_%s(", clean_graph, sanitize_odin_ident(pdef.custom_type_name, context.temp_allocator))
			for ce, ci in child_exprs {
				if ci > 0 do strings.write_string(&sb, ", ")
				strings.write_string(&sb, ce)
			}
			strings.write_byte(&sb, ')')
			return strings.to_string(sb)
		}
	}

	for w in g.wires {
		if w.to_uid == dst_node.uid && w.to_pin == in_pin {
			return _transpile_pure_expr(g, clean_graph, w.from_uid, w.from_pin, want_ref, depth)
		}
	}

	if want_ref {
		return fmt.tprintf("&_scratch_%d_%d", dst_node.uid, in_pin)
	}
	return _emit_pin_default_expr(pdef, g)
}

@(private = "file")
_transpile_input_expr :: proc(g: ^engine.Visual_Graph, clean_graph: string, dst_node: ^engine.VG_Node, in_pin: int, depth: int) -> string {
	return _transpile_input_expr_ex(g, clean_graph, dst_node, in_pin, false, depth)
}

@(private = "file")
_transpile_target_entity_expr :: proc(g: ^engine.Visual_Graph, clean_graph: string, dst_node: ^engine.VG_Node, in_pin: int, depth: int) -> string {
	for w in g.wires {
		if w.to_uid == dst_node.uid && w.to_pin == in_pin {
			return _transpile_input_expr(g, clean_graph, dst_node, in_pin, depth)
		}
	}
	return "self"
}

_Delay_Capture_Var :: struct {
	src_uid:   int,
	src_pin:   int,
	odin_type: string,
}

@(private = "file")
_node_emits_out_var :: proc(n: ^engine.VG_Node, out_pin: int) -> bool {
	if n == nil || out_pin < 0 || out_pin >= len(n.outputs) do return false
	#partial switch n.kind {
	case .Set_Variable, .Odin_Function_Node, .Or_Branch, .Delay_Timer, .Cooldown_Gate,
	     .Spawn_Prefab, .Physics_Raycast, .Physics_Overlap_Sphere, .Character_Jump, .CSG_Brush_Stamp,
	     .CSG_Bend_Beam, .CSG_Dent_Stamp, .CSG_Slice_Plane, .CSG_Paint_Damage_Mat,
	     .Get_Component, .EQS_Run_Query:
		return true
	case .Call_Hot_Proc:
		return len(n.inputs) > 0 && n.inputs[0].pin_type == .Exec
	case .Call_Proc:
		return !n.is_pure
	case .BitSet_Op:
		m := engine.VG_BitSet_Op_Mode(n.sub_op)
		return m != .Has_Flag && m != .Is_Empty
	case .Array_Op:
		m := engine.VG_Array_Op_Mode(n.sub_op)
		return m == .Pop || m == .Append
	}
	return false
}

@(private = "file")
_delay_capture_layout_hash :: proc(struct_name: string, caps: []_Delay_Capture_Var) -> u64 {
	_mix :: proc(h_in: u64, s: string) -> u64 {
		h := h_in
		for i := 0; i < len(s); i += 1 {
			h ~= u64(s[i])
			h *= 0x100000001b3
		}
		h ~= 0xff
		h *= 0x100000001b3
		return h
	}
	h: u64 = 0xcbf29ce484222325
	h = _mix(h, struct_name)
	for c in caps {
		h = _mix(h, fmt.tprintf("_out_%d_%d:%s", c.src_uid, c.src_pin, c.odin_type))
	}
	if h == 0 do h = 1
	return h
}

@(private = "file")
_collect_delay_captures :: proc(
	g:          ^engine.Visual_Graph,
	delay_node: ^engine.VG_Node,
	done_uid:   int,
	allocator := context.temp_allocator,
) -> []_Delay_Capture_Var {
	if g == nil || delay_node == nil || done_uid <= 0 do return nil

	// 1. Collect all exec-reachable nodes from `done_uid` (Nodes executed AFTER delay finishes).
	done_exec := make(map[int]bool, 16, context.temp_allocator)
	exec_q    := make([dynamic]int, 0, 16, context.temp_allocator)
	done_exec[done_uid] = true
	append(&exec_q, done_uid)
	for qi := 0; qi < len(exec_q); qi += 1 {
		cur_uid := exec_q[qi]
		cur_n := engine.vg_find_node(g, cur_uid)
		if cur_n == nil || !cur_n.enabled do continue
		for w in g.wires {
			if w.from_uid != cur_uid do continue
			if w.from_pin < 0 || w.from_pin >= len(cur_n.outputs) do continue
			if cur_n.outputs[w.from_pin].pin_type != .Exec do continue
			if !(w.to_uid in done_exec) {
				done_exec[w.to_uid] = true
				append(&exec_q, w.to_uid)
			}
		}
	}

	// 2. Collect all exec-ancestors that run BEFORE `delay_node` so we only capture variables actually in scope at `delay_node`.
	anc_exec := make(map[int]bool, 16, context.temp_allocator)
	anc_q    := make([dynamic]int, 0, 16, context.temp_allocator)
	append(&anc_q, delay_node.uid)
	for qi := 0; qi < len(anc_q); qi += 1 {
		cur_uid := anc_q[qi]
		cur_n := engine.vg_find_node(g, cur_uid)
		if cur_n == nil do continue
		for w in g.wires {
			if w.to_uid != cur_uid do continue
			if w.to_pin < 0 || w.to_pin >= len(cur_n.inputs) do continue
			if cur_n.inputs[w.to_pin].pin_type != .Exec do continue
			if !(w.from_uid in anc_exec) && w.from_uid != delay_node.uid {
				anc_exec[w.from_uid] = true
				append(&anc_q, w.from_uid)
			}
		}
	}

	// 3. Walk pure data dependencies of every node in `done_exec` to find cross-delay `_out_<suid>_<spin>` references.
	caps     := make([dynamic]_Delay_Capture_Var, 0, 4, allocator)
	seen_cap := make(map[u64]bool, 8, context.temp_allocator)
	vis_data := make(map[int]bool, 16, context.temp_allocator)

	_walk_data_source :: proc(
		g:          ^engine.Visual_Graph,
		delay_uid:  int,
		src_uid:    int,
		src_pin:    int,
		done_exec:  map[int]bool,
		anc_exec:   map[int]bool,
		seen_cap:   ^map[u64]bool,
		vis_data:   ^map[int]bool,
		out_caps:   ^[dynamic]_Delay_Capture_Var,
	) {
		sn := engine.vg_find_node(g, src_uid)
		if sn == nil || !sn.enabled do return
		pin_idx := src_pin
		if pin_idx >= 0 && pin_idx < len(sn.outputs) && sn.outputs[pin_idx].split_parent_name != "" {
			for po, poi in sn.outputs {
				if po.name == sn.outputs[pin_idx].split_parent_name && po.split_expanded {
					pin_idx = poi
					break
				}
			}
		}
		if _node_emits_out_var(sn, pin_idx) {
			if src_uid != delay_uid && !(src_uid in done_exec) && (src_uid in anc_exec) {
				k := (u64(u32(src_uid)) << 32) | u64(u32(pin_idx))
				if !(k in seen_cap^) {
					seen_cap^[k] = true
					otype := _pin_odin_type_in_graph(g, sn.outputs[pin_idx], context.temp_allocator)
					if sn.kind == .Set_Variable {
						if vi := engine.vg_find_var_index(g, sn.var_name); vi >= 0 {
							otype = engine.vg_var_odin_type_ex(g, g.variables[vi], context.temp_allocator)
						}
					}
					append(out_caps, _Delay_Capture_Var{
						src_uid   = src_uid,
						src_pin   = pin_idx,
						odin_type = otype,
					})
				}
			}
			return
		}
		if src_uid in vis_data^ do return
		vis_data^[src_uid] = true
		for w in g.wires {
			if w.to_uid != src_uid do continue
			if w.to_pin < 0 || w.to_pin >= len(sn.inputs) do continue
			if sn.inputs[w.to_pin].pin_type == .Exec do continue
			_walk_data_source(g, delay_uid, w.from_uid, w.from_pin, done_exec, anc_exec, seen_cap, vis_data, out_caps)
		}
	}

	for exec_uid in exec_q {
		en := engine.vg_find_node(g, exec_uid)
		if en == nil || !en.enabled do continue
		for w in g.wires {
			if w.to_uid != exec_uid do continue
			if w.to_pin < 0 || w.to_pin >= len(en.inputs) do continue
			if en.inputs[w.to_pin].pin_type == .Exec do continue
			_walk_data_source(g, delay_node.uid, w.from_uid, w.from_pin, done_exec, anc_exec, &seen_cap, &vis_data, &caps)
		}
	}

	slice.sort_by(caps[:], proc(a, b: _Delay_Capture_Var) -> bool {
		if a.src_uid != b.src_uid do return a.src_uid < b.src_uid
		return a.src_pin < b.src_pin
	})
	return caps[:]
}

@(private = "file")
_delay_done_target_uid :: proc(g: ^engine.Visual_Graph, delay_node: ^engine.VG_Node) -> int {
	if g == nil || delay_node == nil do return 0
	for w in g.wires {
		if w.from_uid == delay_node.uid && w.from_pin == 1 {
			return w.to_uid
		}
	}
	return 0
}

@(private = "file")
_emit_delay_capture_structs :: proc(b: ^strings.Builder, g: ^engine.Visual_Graph, clean_name: string) {
	emitted := make(map[int]bool, 8, context.temp_allocator)
	for &n in g.nodes {
		if n.kind != .Delay_Timer || !n.enabled || (n.uid in emitted) do continue
		done_uid := _delay_done_target_uid(g, &n)
		if done_uid <= 0 do continue
		caps := _collect_delay_captures(g, &n, done_uid, context.temp_allocator)
		if len(caps) == 0 do continue
		emitted[n.uid] = true

		sname := fmt.tprintf("_Delay_Capture_%s_%d", clean_name, n.uid)
		fmt.sbprintf(b, "%s :: struct {{\n", sname)
		for c in caps {
			fmt.sbprintf(b, "\t_out_%d_%d: %s,\n", c.src_uid, c.src_pin, c.odin_type)
		}
		strings.write_string(b, "}\n\n")
	}
}

@(private = "file")
_emit_unwired_ref_scratches :: proc(b: ^strings.Builder, g: ^engine.Visual_Graph, n: ^engine.VG_Node, indent: string) {
	for pi in 0 ..< len(n.inputs) {
		p := n.inputs[pi]
		if p.pin_type == .Exec || p.pass_mode != .By_Reference do continue
		wired := false
		for w in g.wires do if w.to_uid == n.uid && w.to_pin == pi { wired = true; break }
		if !wired {
			fmt.sbprintf(b, "%s_scratch_%d_%d := %s\n", indent, n.uid, pi, _emit_pin_default_expr(p, g))
		}
	}
}

@(private = "file")
_emit_exec_chain :: proc(b: ^strings.Builder, g: ^engine.Visual_Graph, clean_graph: string, start_uid: int, indent: string, visited: ^map[int]bool, depth: int) {
	if start_uid == 0 || depth > 48 || visited^[start_uid] do return
	visited^[start_uid] = true
	defer delete_key(visited, start_uid)

	n := engine.vg_find_node(g, start_uid)
	if n == nil do return

	next_pin := 0
	if n.enabled {
		#partial switch n.kind {
		case .Reroute_Knot:
			next_pin = 0

		case .Set_Variable:
			val_exp := _transpile_input_expr(g, clean_graph, n, 1, 0)
			if engine.vg_find_var_index(g, n.var_name) >= 0 {
				v_field := fmt.tprintf("_bp.%s", sanitize_odin_ident(n.var_name))
				fmt.sbprintf(b, "%s%s = %s\n", indent, v_field, val_exp)
				fmt.sbprintf(b, "%s_out_%d_1 := %s; _ = _out_%d_1\n", indent, n.uid, v_field, n.uid)
			} else {
				fmt.sbprintf(b, "%s// MISSING VARIABLE: %s\n", indent, n.var_name)
			}

		case .Set_Transform_Pos:
			val_exp := _transpile_input_expr(g, clean_graph, n, 1, 0)
			fmt.sbprintf(b, "%shot.set_pos(api, self, %s)\n", indent, val_exp)

		case .Set_Time_Scale:
			sc_exp := _transpile_input_expr(g, clean_graph, n, 1, 0)
			if n.per_object_ts {
				fmt.sbprintf(b, "%shot.set_object_timescale(api, self, %s)\n", indent, sc_exp)
			} else {
				fmt.sbprintf(b, "%sif api != nil && api.set_time_scale != nil {{ api.set_time_scale(%s) }}\n", indent, sc_exp)
			}

		case .Bind_Input_Action:
			tsym := _resolve_transpiled_delegate_sym(g, clean_graph, n, 1)
			if tsym != "" && n.action_name != "" {
				fmt.sbprintf(b, "%s_ = hot.bind_action_api(api, self, %q, %q, .%v, %d, %v)\n", indent, n.action_name, tsym, n.trigger_edge, n.input_priority, n.consume_input)
			}

		case .Unbind_Input_Action:
			if n.action_name != "" {
				fmt.sbprintf(b, "%shot.unbind_action(api, self, %q)\n", indent, n.action_name)
			}

		case .Bind_Input_Vector:
			tsym := _resolve_transpiled_delegate_sym(g, clean_graph, n, 1)
			if tsym != "" {
				fmt.sbprintf(b, "%shot.bind_vector(api, self, %v, %q, %d, %v)\n", indent, n.is_look_vector, tsym, n.input_priority, n.consume_input)
			}

		case .Unbind_Input_Vector:
			fmt.sbprintf(b, "%shot.unbind_vector(api, self, %v)\n", indent, n.is_look_vector)

		case .Bind_Debug_Key:
			tsym := _resolve_transpiled_delegate_sym(g, clean_graph, n, 1)
			if tsym != "" && n.debug_key_code > 0 {
				fmt.sbprintf(b, "%s_ = hot.bind_debug_key_api(api, self, %d, %q, .%v)\n", indent, n.debug_key_code, tsym, n.trigger_edge)
			}

		case .Unbind_Debug_Key:
			fmt.sbprintf(b, "%shot.unbind_debug_key(api, self, %d)\n", indent, n.debug_key_code)

		case .Unbind_All_Inputs:
			fmt.sbprintf(b, "%shot.unbind_all(api, self)\n", indent)

		case .Delegate_Bind:
			tsym := _resolve_transpiled_delegate_sym(g, clean_graph, n, 1)
			if tsym != "" && n.delegate_name != "" {
				fmt.sbprintf(b, "%shot.bind_delegate(api, self, %q, %q)\n", indent, n.delegate_name, tsym)
			}

		case .Delegate_Unbind:
			if n.delegate_name != "" {
				fmt.sbprintf(b, "%shot.unbind_delegate(api, self, %q)\n", indent, n.delegate_name)
			}

		case .Delegate_Broadcast:
			if n.delegate_name != "" {
				pay_exp := _transpile_input_expr(g, clean_graph, n, 1, 0)
				fmt.sbprintf(b, "%s_save_%s_state(api, self, frame, &_bp)\n", indent, clean_graph)
				fmt.sbprintf(b, "%shot.broadcast_delegate(api, self, %q, %s)\n", indent, n.delegate_name, pay_exp)
				fmt.sbprintf(b, "%s_bp = _load_%s_state(api, self, frame)\n", indent, clean_graph)
			}

		case .Call_Blueprint_Proc:
			if pn := engine.vg_find_custom_proc_node(g, n.hot_proc_target); pn != nil {
				pay_exp := _transpile_input_expr(g, clean_graph, n, 1, 0)
				p_clean := sanitize_odin_ident(pn.hot_proc_target != "" ? pn.hot_proc_target : pn.title, context.temp_allocator)
				fmt.sbprintf(b, "%s{{\n", indent)
				fmt.sbprintf(b, "%s\t_save_%s_state(api, self, frame, &_bp)\n", indent, clean_graph)
				fmt.sbprintf(b, "%s\t_call_f: hot.Hot_Call_Frame\n", indent)
				fmt.sbprintf(b, "%s\t_call_f.inputs[0] = {{pin_type = .Float, val_f32 = %s}}\n", indent, pay_exp)
				fmt.sbprintf(b, "%s\t_call_f.inputs[1] = {{pin_type = .Vec2}}\n", indent)
				fmt.sbprintf(b, "%s\t_call_f.inputs[2] = {{pin_type = .Bool, val_bool = true}}\n", indent)
				call_in_cnt := len(n.inputs) > 2 \
					? _emit_hot_call_frame_inputs(b, g, clean_graph, n, fmt.tprintf("%s\t", indent), "_call_f", 2, 3, false) \
					: 1
				fmt.sbprintf(b, "%s\t_call_f.input_count = %d\n", indent, call_in_cnt)
				fmt.sbprintf(b, "%s\tmhgraph_%s__proc_%s(api, self, dt, &_call_f)\n", indent, clean_graph, p_clean)
				fmt.sbprintf(b, "%s\t_bp = _load_%s_state(api, self, frame)\n", indent, clean_graph)
				fmt.sbprintf(b, "%s}}\n", indent)
			}

		case .Anim_IK_Target:
			eff_exp := _transpile_input_expr(g, clean_graph, n, 1, 0)
			wt_exp  := _transpile_input_expr(g, clean_graph, n, 2, 0)
			fmt.sbprintf(b, "%shot.anim_set_ik_target(api, self, cstring(%q), %s, %s)\n", indent, n.action_name, eff_exp, wt_exp)

		case .VFX_Emitter_Spawn:
			rate_exp  := _transpile_input_expr(g, clean_graph, n, 1, 0)
			burst_exp := _transpile_input_expr(g, clean_graph, n, 2, 0)
			fmt.sbprintf(b, "%shot.vfx_emitter_spawn(api, self, cstring(%q), %s, i32(%s))\n", indent, n.action_name, rate_exp, burst_exp)

		case .Audio_Bus_Send:
			vol_exp := _transpile_input_expr(g, clean_graph, n, 1, 0)
			cut_exp := _transpile_input_expr(g, clean_graph, n, 2, 0)
			fmt.sbprintf(b, "%shot.audio_set_bus_send(api, cstring(%q), %s, %s)\n", indent, n.action_name != "" ? n.action_name : "SFX", vol_exp, cut_exp)

		case .Audio_Play_Spatial_3D:
			pos_exp := _transpile_input_expr(g, clean_graph, n, 1, 0)
			vol_exp := _transpile_input_expr(g, clean_graph, n, 2, 0)
			pit_exp := _transpile_input_expr(g, clean_graph, n, 3, 0)
			fmt.sbprintf(b, "%shot.audio_play_spatial_3d(api, self, cstring(%q), %s, %s, %s)\n", indent, n.action_name, pos_exp, vol_exp, pit_exp)

		case .AI_Find_Path_Move:
			pos_exp := _transpile_input_expr(g, clean_graph, n, 1, 0)
			spd_exp := _transpile_input_expr(g, clean_graph, n, 2, 0)
			fmt.sbprintf(b, "%s{{ _ai_s := %s; _ = _ai_s; _ = hot.ai_find_path_move(api, self, %s) }}\n", indent, spd_exp, pos_exp)

		case .EQS_Run_Query:
			org_exp := _transpile_input_expr(g, clean_graph, n, 1, 0)
			tgt_exp := _transpile_input_expr(g, clean_graph, n, 2, 0)
			rad_exp := _transpile_input_expr(g, clean_graph, n, 3, 0)
			stp_exp := _transpile_input_expr(g, clean_graph, n, 4, 0)
			tsym    := _resolve_transpiled_delegate_sym(g, clean_graph, n, 5)
			gen, mode, dbg, los_flt, los_inv := engine.vg_eqs_unpack_sub_op(n.sub_op)
			fmt.sbprintf(b, "%s_eqs_desc_%d := hot.Hot_EQS_Query_Desc{{\n", indent, n.uid)
			fmt.sbprintf(b, "%s\towner            = self,\n", indent)
			fmt.sbprintf(b, "%s\tgenerator        = .%v,\n", indent, gen)
			fmt.sbprintf(b, "%s\trun_mode         = .%v,\n", indent, mode)
			fmt.sbprintf(b, "%s\tdebug_draw       = %v,\n", indent, dbg)
			fmt.sbprintf(b, "%s\torigin           = %s,\n", indent, org_exp)
			fmt.sbprintf(b, "%s\ttarget_pos       = %s,\n", indent, tgt_exp)
			fmt.sbprintf(b, "%s\tradius           = f32(%s),\n", indent, rad_exp)
			fmt.sbprintf(b, "%s\tstep_size        = f32(%s),\n", indent, stp_exp)
			fmt.sbprintf(b, "%s\tvertical_span    = 4.0,\n", indent)
			fmt.sbprintf(b, "%s\tvertical_step    = f32(%s),\n", indent, stp_exp)
			if tsym != "" {
				fmt.sbprintf(b, "%s\ton_complete_proc = cstring(%q),\n", indent, tsym)
			}
			fmt.sbprintf(b, "%s}}\n", indent)
			sc_i := 0
			fmt.sbprintf(b, "%s_eqs_desc_%d.scorers[%d] = {{kind = .Distance_To_Target, weight = 1.0}}\n", indent, n.uid, sc_i)
			sc_i += 1
			if gen == .Air3D_Grid || gen == .Air3D_Donut {
				fmt.sbprintf(b, "%s_eqs_desc_%d.scorers[%d] = {{kind = .Wall_Clearance_3D, weight = 0.6}}\n", indent, n.uid, sc_i)
				sc_i += 1
			}
			if los_flt {
				fmt.sbprintf(b, "%s_eqs_desc_%d.scorers[%d] = {{kind = .Physics_Line_Of_Sight, filter_only = true, invert = %v, weight = 1.0}}\n", indent, n.uid, sc_i, los_inv)
				sc_i += 1
			}
			fmt.sbprintf(b, "%s_eqs_desc_%d.scorer_count = %d\n", indent, n.uid, sc_i)
			fmt.sbprintf(b, "%s_out_%d_1 := i64(hot.eqs_run_query(api, &_eqs_desc_%d)); _ = _out_%d_1\n", indent, n.uid, n.uid, n.uid)

		case .Branch_If:
			cond_exp := _transpile_input_expr(g, clean_graph, n, 1, 0)
			t_uid := 0
			f_uid := 0
			for w in g.wires {
				if w.from_uid == n.uid && w.from_pin == 0 do t_uid = w.to_uid
				if w.from_uid == n.uid && w.from_pin == 1 do f_uid = w.to_uid
			}
			fmt.sbprintf(b, "%sif %s {{\n", indent, cond_exp)
			sub_indent := strings.concatenate({indent, "\t"}, context.temp_allocator)
			_emit_exec_chain(b, g, clean_graph, t_uid, sub_indent, visited, depth + 1)
			fmt.sbprintf(b, "%s}} else {{\n", indent)
			_emit_exec_chain(b, g, clean_graph, f_uid, sub_indent, visited, depth + 1)
			fmt.sbprintf(b, "%s}}\n", indent)
			return

		case .Sequence:
			for oi in 0 ..< len(n.outputs) {
				then_uid := 0
				for w in g.wires {
					if w.from_uid == n.uid && w.from_pin == oi {
						then_uid = w.to_uid
						break
					}
				}
				if then_uid > 0 {
					fmt.sbprintf(b, "%s// Sequence Then %d\n", indent, oi)
					fmt.sbprintf(b, "%s{{\n", indent)
					sub_indent := strings.concatenate({indent, "\t"}, context.temp_allocator)
					_emit_exec_chain(b, g, clean_graph, then_uid, sub_indent, visited, depth + 1)
					fmt.sbprintf(b, "%s}}\n", indent)
				}
			}
			return

		case .Defer_Exec:
			then_uid  := 0
			defer_uid := 0
			for w in g.wires {
				if w.from_uid == n.uid && w.from_pin == 0 do then_uid = w.to_uid
				if w.from_uid == n.uid && w.from_pin == 1 do defer_uid = w.to_uid
			}
			if defer_uid > 0 {
				fmt.sbprintf(b, "%sdefer {{\n", indent)
				sub_indent := strings.concatenate({indent, "\t"}, context.temp_allocator)
				_emit_exec_chain(b, g, clean_graph, defer_uid, sub_indent, visited, depth + 1)
				fmt.sbprintf(b, "%s}}\n", indent)
			}
			_emit_exec_chain(b, g, clean_graph, then_uid, indent, visited, depth + 1)
			return

		case .Or_Branch:
			val_e := _transpile_input_expr(g, clean_graph, n, 1, 0)
			ok_e  := _transpile_input_expr(g, clean_graph, n, 2, 0)
			valid_uid  := 0
			failed_uid := 0
			for w in g.wires {
				if w.from_uid == n.uid && w.from_pin == 0 do valid_uid = w.to_uid
				if w.from_uid == n.uid && w.from_pin == 1 do failed_uid = w.to_uid
			}
			fmt.sbprintf(b, "%s_out_%d_2 := %s; _ = _out_%d_2\n", indent, n.uid, val_e, n.uid)
			fmt.sbprintf(b, "%sif %s {{\n", indent, ok_e)
			sub_indent := strings.concatenate({indent, "\t"}, context.temp_allocator)
			_emit_exec_chain(b, g, clean_graph, valid_uid, sub_indent, visited, depth + 1)
			fmt.sbprintf(b, "%s}} else {{\n", indent)
			_emit_exec_chain(b, g, clean_graph, failed_uid, sub_indent, visited, depth + 1)
			fmt.sbprintf(b, "%s}}\n", indent)
			return

		case .For_Loop:
			body_uid := 0
			done_uid := 0
			for w in g.wires {
				if w.from_uid == n.uid && w.from_pin == 0 do body_uid = w.to_uid
				if w.from_uid == n.uid && w.from_pin == 2 do done_uid = w.to_uid
			}
			sub_indent := strings.concatenate({indent, "\t"}, context.temp_allocator)
			fmt.sbprintf(b, "%s_guard_%d := 0\n", indent, n.uid)
			switch n.for_mode {
			case .Range_Inclusive:
				first_exp := _transpile_input_expr(g, clean_graph, n, 1, 0)
				last_exp  := _transpile_input_expr(g, clean_graph, n, 2, 0)
				if !n.loop_reverse {
					fmt.sbprintf(b, "%sfor _loop_i_%d := i32(%s); _loop_i_%d <= i32(%s); _loop_i_%d += 1 {{\n", indent, n.uid, first_exp, n.uid, last_exp, n.uid)
				} else {
					fmt.sbprintf(b, "%sfor _loop_i_%d := i32(%s); _loop_i_%d >= i32(%s); _loop_i_%d -= 1 {{\n", indent, n.uid, last_exp, n.uid, first_exp, n.uid)
				}
				fmt.sbprintf(b, "%s\tif _guard_%d >= %d {{ hot.report_loop_fuse(api, self, %d); break }}\n", indent, n.uid, engine.VG_MAX_LOOP_ITERATIONS, n.uid)
				fmt.sbprintf(b, "%s\t_guard_%d += 1; _ = _loop_i_%d\n", indent, n.uid, n.uid)
				_emit_exec_chain(b, g, clean_graph, body_uid, sub_indent, visited, depth + 1)
				fmt.sbprintf(b, "%s}}\n", indent)

			case .Range_Half_Open:
				first_exp := _transpile_input_expr(g, clean_graph, n, 1, 0)
				end_exp   := _transpile_input_expr(g, clean_graph, n, 2, 0)
				if !n.loop_reverse {
					fmt.sbprintf(b, "%sfor _loop_i_%d := i32(%s); _loop_i_%d < i32(%s); _loop_i_%d += 1 {{\n", indent, n.uid, first_exp, n.uid, end_exp, n.uid)
				} else {
					fmt.sbprintf(b, "%sfor _loop_i_%d := i32(%s) - 1; _loop_i_%d >= i32(%s); _loop_i_%d -= 1 {{\n", indent, n.uid, end_exp, n.uid, first_exp, n.uid)
				}
				fmt.sbprintf(b, "%s\tif _guard_%d >= %d {{ hot.report_loop_fuse(api, self, %d); break }}\n", indent, n.uid, engine.VG_MAX_LOOP_ITERATIONS, n.uid)
				fmt.sbprintf(b, "%s\t_guard_%d += 1; _ = _loop_i_%d\n", indent, n.uid, n.uid)
				_emit_exec_chain(b, g, clean_graph, body_uid, sub_indent, visited, depth + 1)
				fmt.sbprintf(b, "%s}}\n", indent)

			case .For_In_Value, .For_In_Ref:
				_, slice_e, _, _, has_arr := _resolve_array_access(g, n.target_var_or_type)
				if has_arr {
					rev_kw := n.loop_reverse ? "#reverse " : ""
					ref_sigil := (n.for_mode == .For_In_Ref) ? "&" : ""
					fmt.sbprintf(b, "%s%sfor %s_loop_elem_%d, _loop_idx_%d in %s {{\n", indent, rev_kw, ref_sigil, n.uid, n.uid, slice_e)
					fmt.sbprintf(b, "%s\tif _guard_%d >= %d {{ hot.report_loop_fuse(api, self, %d); break }}\n", indent, n.uid, engine.VG_MAX_LOOP_ITERATIONS, n.uid)
					fmt.sbprintf(b, "%s\t_guard_%d += 1\n", indent, n.uid)
					fmt.sbprintf(b, "%s\t_loop_i_%d := i32(_loop_idx_%d); _ = _loop_i_%d; _ = _loop_elem_%d\n", indent, n.uid, n.uid, n.uid, n.uid)
					_emit_exec_chain(b, g, clean_graph, body_uid, sub_indent, visited, depth + 1)
					fmt.sbprintf(b, "%s}}\n", indent)
				} else {
					fmt.sbprintf(b, "%s_ = _guard_%d\n", indent, n.uid)
				}

			case .Condition:
				fmt.sbprintf(b, "%s_loop_i_%d := i32(0)\n", indent, n.uid)
				cond_exp := _transpile_input_expr(g, clean_graph, n, 1, 0)
				fmt.sbprintf(b, "%sfor %s {{\n", indent, cond_exp)
				fmt.sbprintf(b, "%s\tif _guard_%d >= %d {{ hot.report_loop_fuse(api, self, %d); break }}\n", indent, n.uid, engine.VG_MAX_LOOP_ITERATIONS, n.uid)
				fmt.sbprintf(b, "%s\t_guard_%d += 1; _ = _loop_i_%d\n", indent, n.uid, n.uid)
				_emit_exec_chain(b, g, clean_graph, body_uid, sub_indent, visited, depth + 1)
				fmt.sbprintf(b, "%s\t_loop_i_%d += 1\n", indent, n.uid)
				fmt.sbprintf(b, "%s}}\n", indent)
			}
			_emit_exec_chain(b, g, clean_graph, done_uid, indent, visited, depth + 1)
			return

		case .Break_Loop:
			fmt.sbprintf(b, "%sbreak\n", indent)
			return

		case .Continue_Loop:
			fmt.sbprintf(b, "%scontinue\n", indent)
			return

		case .Switch_Value:
			sel_exp := _transpile_input_expr(g, clean_graph, n, 1, 0)
			sub_indent := strings.concatenate({indent, "\t"}, context.temp_allocator)
			ed := engine.vg_find_enum_decl(g, n.target_var_or_type)
			if ed != nil && len(ed.variants) > 0 {
				fmt.sbprintf(b, "%sswitch %s {{\n", indent, sel_exp)
				for v, vi in ed.variants {
					fmt.sbprintf(b, "%scase .%s:\n", indent, sanitize_odin_ident(v, context.temp_allocator))
					case_uid := 0
					for w in g.wires do if w.from_uid == n.uid && w.from_pin == vi { case_uid = w.to_uid; break }
					_emit_exec_chain(b, g, clean_graph, case_uid, sub_indent, visited, depth + 1)
				}
				fmt.sbprintf(b, "%scase:\n", indent)
				def_uid := 0
				def_pin := len(ed.variants)
				for w in g.wires do if w.from_uid == n.uid && w.from_pin == def_pin { def_uid = w.to_uid; break }
				_emit_exec_chain(b, g, clean_graph, def_uid, sub_indent, visited, depth + 1)
				fmt.sbprintf(b, "%s}}\n", indent)
			} else {
				cnt := max(len(n.outputs) - 1, 1)
				fmt.sbprintf(b, "%sswitch i32(%s) {{\n", indent, sel_exp)
				for ci in 0 ..< cnt {
					fmt.sbprintf(b, "%scase %d:\n", indent, ci)
					case_uid := 0
					for w in g.wires do if w.from_uid == n.uid && w.from_pin == ci { case_uid = w.to_uid; break }
					_emit_exec_chain(b, g, clean_graph, case_uid, sub_indent, visited, depth + 1)
				}
				fmt.sbprintf(b, "%scase:\n", indent)
				def_uid := 0
				for w in g.wires do if w.from_uid == n.uid && w.from_pin == cnt { def_uid = w.to_uid; break }
				_emit_exec_chain(b, g, clean_graph, def_uid, sub_indent, visited, depth + 1)
				fmt.sbprintf(b, "%s}}\n", indent)
			}
			return

		case .BitSet_Op:
			mode := engine.VG_BitSet_Op_Mode(n.sub_op)
			set_e  := _transpile_input_expr(g, clean_graph, n, 1, 0)
			flag_e := _transpile_input_expr(g, clean_graph, n, 2, 0)
			op_sym := "+"
			if mode == .Clear_Flag do op_sym = "-"
			else if mode == .Toggle_Flag do op_sym = "~"
			fmt.sbprintf(b, "%s_out_%d_1 := (%s %s {{%s}}); _ = _out_%d_1\n", indent, n.uid, set_e, op_sym, flag_e, n.uid)

		case .Array_Op:
			mode := engine.VG_Array_Op_Mode(n.sub_op)
			v, _, ed, ck, ok := _resolve_array_access(g, n.target_var_or_type)
			if ok {
				v_id := sanitize_odin_ident(v.name, context.temp_allocator)
				switch mode {
				case .Set_Elem:
					idx_e := _transpile_input_expr(g, clean_graph, n, 1, 0)
					val_e := _transpile_input_expr(g, clean_graph, n, 2, 0)
					if ck == .Bounded_Array {
						fmt.sbprintf(b, "%sif _bp.%s.count > 0 {{ _bp.%s.data[clamp(int(%s), 0, int(_bp.%s.count) - 1)] = %s }}\n", indent, v_id, v_id, idx_e, v_id, val_e)
					} else {
						fmt.sbprintf(b, "%sif len(_bp.%s) > 0 {{ _bp.%s[clamp(int(%s), 0, len(_bp.%s) - 1)] = %s }}\n", indent, v_id, v_id, idx_e, v_id, val_e)
					}
				case .Append:
					val_e := _transpile_input_expr(g, clean_graph, n, 1, 0)
					fmt.sbprintf(b, "%s_out_%d_1 := false\n", indent, n.uid)
					if ck == .Bounded_Array {
						fmt.sbprintf(b, "%sif int(_bp.%s.count) < len(_bp.%s.data) {{ _bp.%s.data[_bp.%s.count] = %s; _bp.%s.count += 1; _out_%d_1 = true }}\n", indent, v_id, v_id, v_id, v_id, val_e, v_id, n.uid)
					} else if ck == .Dynamic_Array {
						fmt.sbprintf(b, "%sappend(&_bp.%s, %s); _out_%d_1 = true\n", indent, v_id, val_e, n.uid)
					} else {
						fmt.sbprintf(b, "%s_ = %s\n", indent, val_e)
					}
					fmt.sbprintf(b, "%s_ = _out_%d_1\n", indent, n.uid)
				case .Pop:
					fmt.sbprintf(b, "%s_out_%d_1 := %s\n", indent, n.uid, ed)
					fmt.sbprintf(b, "%s_out_%d_2 := false\n", indent, n.uid)
					if ck == .Bounded_Array {
						fmt.sbprintf(b, "%sif _bp.%s.count > 0 {{ _bp.%s.count -= 1; _out_%d_1 = _bp.%s.data[_bp.%s.count]; _out_%d_2 = true }}\n", indent, v_id, v_id, n.uid, v_id, v_id, n.uid)
					} else if ck == .Dynamic_Array {
						fmt.sbprintf(b, "%sif len(_bp.%s) > 0 {{ _out_%d_1 = pop(&_bp.%s); _out_%d_2 = true }}\n", indent, v_id, n.uid, v_id, n.uid)
					}
					fmt.sbprintf(b, "%s_ = _out_%d_1; _ = _out_%d_2\n", indent, n.uid, n.uid)
				case .Clear:
					if ck == .Bounded_Array {
						fmt.sbprintf(b, "%s_bp.%s.count = 0\n", indent, v_id)
					} else if ck == .Dynamic_Array {
						fmt.sbprintf(b, "%sclear(&_bp.%s)\n", indent, v_id)
					} else if ck == .Slice {
						fmt.sbprintf(b, "%s_bp.%s = nil\n", indent, v_id)
					} else {
						fmt.sbprintf(b, "%s_bp.%s = {{}}\n", indent, v_id)
					}
				case .Swap_Remove:
					idx_e := _transpile_input_expr(g, clean_graph, n, 1, 0)
					if ck == .Bounded_Array {
						fmt.sbprintf(b, "%s{{ _sr_i := int(%s); if _sr_i >= 0 && _sr_i < int(_bp.%s.count) {{ _bp.%s.data[_sr_i] = _bp.%s.data[_bp.%s.count - 1]; _bp.%s.count -= 1 }} }}\n", indent, idx_e, v_id, v_id, v_id, v_id, v_id)
					} else if ck == .Dynamic_Array {
						fmt.sbprintf(b, "%s{{ _sr_i := int(%s); if _sr_i >= 0 && _sr_i < len(_bp.%s) {{ unordered_remove(&_bp.%s, _sr_i) }} }}\n", indent, idx_e, v_id, v_id)
					} else {
						fmt.sbprintf(b, "%s_ = %s\n", indent, idx_e)
					}
				case .Get_Copy, .Get_Ref, .Len, .Sub_Slice:
					// pure modes
				}
			}

		case .Delay_Timer, .Cooldown_Gate:
			dur_e   := _transpile_input_expr(g, clean_graph, n, 1, 0)
			reset_e := _transpile_input_expr(g, clean_graph, n, 2, 0)
			is_cd   := (n.kind == .Cooldown_Gate)
			fmt.sbprintf(b, "%s_out_%d_2 := f32(0)\n", indent, n.uid)
			fmt.sbprintf(b, "%s_trig_%d := hot.timer_step(api, self, u32(%d), f32(%s), dt, %s, %v, &_out_%d_2)\n", indent, n.uid, n.uid, dur_e, reset_e, is_cd, n.uid)
			fmt.sbprintf(b, "%s_ = _out_%d_2\n", indent, n.uid)
			if n.kind == .Delay_Timer {
				active_uid := 0
				done_uid   := 0
				for w in g.wires {
					if w.from_uid == n.uid && w.from_pin == 0 do active_uid = w.to_uid
					if w.from_uid == n.uid && w.from_pin == 1 do done_uid = w.to_uid
				}
				sub_indent := strings.concatenate({indent, "\t"}, context.temp_allocator)
				delay_sym  := fmt.tprintf("mhgraph_%s__delay_%d", clean_graph, n.uid)
				if done_uid > 0 {
					caps := _collect_delay_captures(g, n, done_uid, context.temp_allocator)
					if len(caps) > 0 {
						cap_struct := fmt.tprintf("_Delay_Capture_%s_%d", clean_graph, n.uid)
						cap_hash   := _delay_capture_layout_hash(cap_struct, caps)
						cap_key    := fmt.tprintf("__delay_cap_%d", n.uid)
						fmt.sbprintf(
							b,
							"%sif _cap_%d := (^%s)(hot.get_state_blob(api, self, %q, i32(size_of(%s)), 0x%016x)); _cap_%d != nil {{\n",
							indent, n.uid, cap_struct, cap_key, cap_struct, cap_hash, n.uid,
						)
						for c in caps {
							fmt.sbprintf(b, "%s_cap_%d._out_%d_%d = _out_%d_%d\n", sub_indent, n.uid, c.src_uid, c.src_pin, c.src_uid, c.src_pin)
						}
						fmt.sbprintf(b, "%s}}\n", indent)
					}
				}
				fmt.sbprintf(b, "%sif _trig_%d {{\n", indent, n.uid)
				if done_uid > 0 {
					fmt.sbprintf(b, "%s_save_%s_state(api, self, frame, &_bp)\n", sub_indent, clean_graph)
					fmt.sbprintf(b, "%s_delay_frame_%d := hot.Hot_Call_Frame{{input_count = 1}}\n", sub_indent, n.uid)
					fmt.sbprintf(b, "%s_delay_frame_%d.inputs[0] = {{pin_type = .Float, val_f32 = f32(%s)}}\n", sub_indent, n.uid, dur_e)
					fmt.sbprintf(b, "%s%s(api, self, raw_dt, &_delay_frame_%d)\n", sub_indent, delay_sym, n.uid)
					fmt.sbprintf(b, "%s_bp = _load_%s_state(api, self, frame)\n", sub_indent, clean_graph)
				}
				fmt.sbprintf(b, "%s}} else {{\n", indent)
				if done_uid > 0 {
					fmt.sbprintf(b, "%shot.timer_arm_async(api, self, u32(%d), %q)\n", sub_indent, n.uid, delay_sym)
				}
				_emit_exec_chain(b, g, clean_graph, active_uid, sub_indent, visited, depth + 1)
				fmt.sbprintf(b, "%s}}\n", indent)
			} else {
				ready_uid   := 0
				blocked_uid := 0
				for w in g.wires {
					if w.from_uid == n.uid && w.from_pin == 0 do ready_uid = w.to_uid
					if w.from_uid == n.uid && w.from_pin == 1 do blocked_uid = w.to_uid
				}
				sub_indent := strings.concatenate({indent, "\t"}, context.temp_allocator)
				fmt.sbprintf(b, "%sif _trig_%d {{\n", indent, n.uid)
				_emit_exec_chain(b, g, clean_graph, ready_uid, sub_indent, visited, depth + 1)
				fmt.sbprintf(b, "%s}} else {{\n", indent)
				_emit_exec_chain(b, g, clean_graph, blocked_uid, sub_indent, visited, depth + 1)
				fmt.sbprintf(b, "%s}}\n", indent)
			}
			return

		case .Spawn_Prefab:
			pref_e := _transpile_input_expr(g, clean_graph, n, 1, 0)
			pos_e  := _transpile_input_expr(g, clean_graph, n, 2, 0)
			rot_e  := _transpile_input_expr(g, clean_graph, n, 3, 0)
			fmt.sbprintf(b, "%s_out_%d_1 := hot.spawn_prefab(api, %s, %s, %s)\n", indent, n.uid, pref_e, pos_e, rot_e)
			fmt.sbprintf(b, "%s_out_%d_2 := (_out_%d_1.index != 0 || _out_%d_1.generation != 0)\n", indent, n.uid, n.uid, n.uid)
			fmt.sbprintf(b, "%s_ = _out_%d_1; _ = _out_%d_2\n", indent, n.uid, n.uid)

		case .Destroy_Entity:
			tgt_e := _transpile_input_expr(g, clean_graph, n, 1, 0)
			fmt.sbprintf(b, "%shot.destroy_entity(api, %s)\n", indent, tgt_e)

		case .Physics_Raycast:
			orig_e := _transpile_input_expr(g, clean_graph, n, 1, 0)
			dir_e  := _transpile_input_expr(g, clean_graph, n, 2, 0)
			dist_e := _transpile_input_expr(g, clean_graph, n, 3, 0)
			mask_e := _transpile_input_expr(g, clean_graph, n, 4, 0)
			fmt.sbprintf(b, "%s_rh_%d: hot.Hot_Raycast_Hit\n", indent, n.uid)
			fmt.sbprintf(b, "%s_out_%d_1 := hot.physics_raycast(api, self, %s, %s, f32(%s), u32(%s), &_rh_%d)\n", indent, n.uid, orig_e, dir_e, dist_e, mask_e, n.uid)
			fmt.sbprintf(b, "%s_out_%d_2 := _rh_%d.position\n", indent, n.uid, n.uid)
			fmt.sbprintf(b, "%s_out_%d_3 := _rh_%d.normal\n", indent, n.uid, n.uid)
			fmt.sbprintf(b, "%s_out_%d_4 := _rh_%d.distance\n", indent, n.uid, n.uid)
			fmt.sbprintf(b, "%s_out_%d_5 := _rh_%d.entity\n", indent, n.uid, n.uid)
			fmt.sbprintf(b, "%s_ = _out_%d_1; _ = _out_%d_2; _ = _out_%d_3; _ = _out_%d_4; _ = _out_%d_5\n", indent, n.uid, n.uid, n.uid, n.uid, n.uid)

		case .Physics_Overlap_Sphere:
			ctr_e  := _transpile_input_expr(g, clean_graph, n, 1, 0)
			rad_e  := _transpile_input_expr(g, clean_graph, n, 2, 0)
			mask_e := _transpile_input_expr(g, clean_graph, n, 3, 0)
			fmt.sbprintf(b, "%s_out_%d_2: hot.Hot_Entity\n", indent, n.uid)
			fmt.sbprintf(b, "%s_out_%d_1 := hot.physics_overlap_sphere(api, self, %s, f32(%s), u32(%s), &_out_%d_2)\n", indent, n.uid, ctr_e, rad_e, mask_e, n.uid)
			fmt.sbprintf(b, "%s_ = _out_%d_1; _ = _out_%d_2\n", indent, n.uid, n.uid)

		case .Physics_Add_Impulse:
			tgt_e := _transpile_input_expr(g, clean_graph, n, 1, 0)
			imp_e := _transpile_input_expr(g, clean_graph, n, 2, 0)
			vc_e  := _transpile_input_expr(g, clean_graph, n, 3, 0)
			fmt.sbprintf(b, "%shot.physics_add_impulse(api, %s, %s, %s)\n", indent, tgt_e, imp_e, vc_e)

		case .Set_Transform_Euler:
			tgt_e   := _transpile_target_entity_expr(g, clean_graph, n, 1, 0)
			pitch_e := _transpile_input_expr(g, clean_graph, n, 2, 0)
			yaw_e   := _transpile_input_expr(g, clean_graph, n, 3, 0)
			roll_e  := _transpile_input_expr(g, clean_graph, n, 4, 0)
			fmt.sbprintf(b, "%shot.set_local_euler(api, %s, [3]f32{{f32(%s), f32(%s), f32(%s)}})\n", indent, tgt_e, pitch_e, yaw_e, roll_e)

		case .Character_Move:
			tgt_e := _transpile_target_entity_expr(g, clean_graph, n, 1, 0)
			vel_e := _transpile_input_expr(g, clean_graph, n, 2, 0)
			fmt.sbprintf(b, "%shot.character_move(api, %s, %s)\n", indent, tgt_e, vel_e)

		case .Character_Jump:
			tgt_e := _transpile_target_entity_expr(g, clean_graph, n, 1, 0)
			spd_e := _transpile_input_expr(g, clean_graph, n, 2, 0)
			fmt.sbprintf(b, "%s_out_%d_1 := hot.character_jump(api, %s, f32(%s))\n", indent, n.uid, tgt_e, spd_e)
			fmt.sbprintf(b, "%s_ = _out_%d_1\n", indent, n.uid)

		case .CSG_Brush_Stamp:
			pos_e := _transpile_input_expr(g, clean_graph, n, 1, 0)
			rad_e := _transpile_input_expr(g, clean_graph, n, 2, 0)
			imp_e := _transpile_input_expr(g, clean_graph, n, 3, 0)
			fmt.sbprintf(b, "%s_out_%d_1 := hot.csg_stamp_brush(api, %s, f32(%s), f32(%s), cstring(\"\"))\n", indent, n.uid, pos_e, rad_e, imp_e)
			fmt.sbprintf(b, "%s_ = _out_%d_1\n", indent, n.uid)

		case .CSG_Bend_Beam:
			pos_e := _transpile_input_expr(g, clean_graph, n, 1, 0)
			dir_e := _transpile_input_expr(g, clean_graph, n, 2, 0)
			ax_e  := _transpile_input_expr(g, clean_graph, n, 3, 0)
			rad_e := _transpile_input_expr(g, clean_graph, n, 4, 0)
			ang_e := _transpile_input_expr(g, clean_graph, n, 5, 0)
			frc_e := _transpile_input_expr(g, clean_graph, n, 6, 0)
			fmt.sbprintf(b, "%s_out_%d_2 := false\n", indent, n.uid)
			fmt.sbprintf(b, "%s_out_%d_1 := hot.destruct_bend(api, %s, %s, %s, f32(%s), f32(%s), f32(%s), &_out_%d_2)\n", indent, n.uid, pos_e, dir_e, ax_e, rad_e, ang_e, frc_e, n.uid)
			fmt.sbprintf(b, "%s_ = _out_%d_1; _ = _out_%d_2\n", indent, n.uid, n.uid)

		case .CSG_Dent_Stamp:
			pos_e := _transpile_input_expr(g, clean_graph, n, 1, 0)
			nrm_e := _transpile_input_expr(g, clean_graph, n, 2, 0)
			rad_e := _transpile_input_expr(g, clean_graph, n, 3, 0)
			dep_e := _transpile_input_expr(g, clean_graph, n, 4, 0)
			fmt.sbprintf(b, "%s_out_%d_1 := hot.destruct_dent(api, %s, %s, f32(%s), f32(%s))\n", indent, n.uid, pos_e, nrm_e, rad_e, dep_e)
			fmt.sbprintf(b, "%s_ = _out_%d_1\n", indent, n.uid)

		case .CSG_Slice_Plane:
			pos_e := _transpile_input_expr(g, clean_graph, n, 1, 0)
			nrm_e := _transpile_input_expr(g, clean_graph, n, 2, 0)
			gap_e := _transpile_input_expr(g, clean_graph, n, 3, 0)
			fmt.sbprintf(b, "%s_out_%d_1 := hot.destruct_slice(api, %s, %s, f32(%s), cstring(\"\"))\n", indent, n.uid, pos_e, nrm_e, gap_e)
			fmt.sbprintf(b, "%s_ = _out_%d_1\n", indent, n.uid)

		case .CSG_Paint_Damage_Mat:
			tgt_e := _transpile_input_expr(g, clean_graph, n, 1, 0)
			mat_e := _transpile_input_expr(g, clean_graph, n, 2, 0)
			thr_e := _transpile_input_expr(g, clean_graph, n, 3, 0)
			fmt.sbprintf(b, "%s_out_%d_1 := hot.destruct_paint_damage_material(%s, %s, f32(%s))\n", indent, n.uid, tgt_e, mat_e, thr_e)
			fmt.sbprintf(b, "%s_ = _out_%d_1\n", indent, n.uid)

		case .Get_Component:
			cname := n.target_var_or_type != "" ? n.target_var_or_type : "Light"
			tgt_e := _transpile_input_expr(g, clean_graph, n, 1, 0)
			fmt.sbprintf(b, "%s_gc_sz_%d: u32 = 0\n", indent, n.uid)
			fmt.sbprintf(b, "%s_out_%d_1 := (api != nil && api.get_component_by_name != nil) ? api.get_component_by_name(%s, cstring(%q), &_gc_sz_%d) : nil\n", indent, n.uid, tgt_e, cname, n.uid)
			fmt.sbprintf(b, "%s_out_%d_2 := _out_%d_1 != nil\n", indent, n.uid, n.uid)
			fmt.sbprintf(b, "%s_ = _out_%d_1; _ = _out_%d_2; _ = _gc_sz_%d\n", indent, n.uid, n.uid, n.uid)

		case .Print_String:
			txt_e := _transpile_input_expr(g, clean_graph, n, 1, 0)
			scr_e := _transpile_input_expr(g, clean_graph, n, 2, 0)
			log_e := _transpile_input_expr(g, clean_graph, n, 3, 0)
			dur_e := _transpile_input_expr(g, clean_graph, n, 4, 0)
			col_e := _transpile_input_expr(g, clean_graph, n, 5, 0)
			fmt.sbprintf(b, "%shot.print(api, %s, %s, %s, f32(%s), %s, 0)\n", indent, txt_e, scr_e, log_e, dur_e, col_e)

		case .Print_String_3D:
			txt_e := _transpile_input_expr(g, clean_graph, n, 1, 0)
			pos_e := _transpile_input_expr(g, clean_graph, n, 2, 0)
			scr_e := _transpile_input_expr(g, clean_graph, n, 3, 0)
			log_e := _transpile_input_expr(g, clean_graph, n, 4, 0)
			dur_e := _transpile_input_expr(g, clean_graph, n, 5, 0)
			col_e := _transpile_input_expr(g, clean_graph, n, 6, 0)
			fsc_e := _transpile_input_expr(g, clean_graph, n, 7, 0)
			fmt.sbprintf(b, "%shot.print_3d(api, %s, %s, %s, %s, f32(%s), %s, f32(%s), 0)\n", indent, txt_e, pos_e, scr_e, log_e, dur_e, col_e, fsc_e)

		case .Call_Hot_Proc:
			_emit_unwired_ref_scratches(b, g, n, indent)
			fmt.sbprintf(b, "%s_sub_f_%d: hot.Hot_Call_Frame\n", indent, n.uid)
			arg_idx := _emit_hot_call_frame_inputs(b, g, clean_graph, n, indent, fmt.tprintf("_sub_f_%d", n.uid), 0, 0, false)
			fmt.sbprintf(b, "%s_sub_f_%d.input_count = %d\n", indent, n.uid, arg_idx)
			target_fn := n.hot_proc_target != "" ? sanitize_odin_ident(n.hot_proc_target) : "hot_harmonic_hover"
			fmt.sbprintf(b, "%s%s(api, self, dt, &_sub_f_%d)\n", indent, target_fn, n.uid)
			out_slot := 0
			for po, oi in n.outputs {
				if po.pin_type == .Exec || po.split_parent_name != "" do continue
				read_e := _slot_read_call_for_pin(po, fmt.tprintf("&_sub_f_%d.outputs[%d]", n.uid, out_slot), false, g)
				fmt.sbprintf(b, "%s_out_%d_%d := %s; _ = _out_%d_%d\n", indent, n.uid, oi, read_e, n.uid, oi)
				out_slot += 1
			}

		case .Odin_Function_Node:
			_emit_unwired_ref_scratches(b, g, n, indent)

			out_names := make([dynamic]string, context.temp_allocator)
			for po, oi in n.outputs {
				if po.pin_type == .Exec || po.split_parent_name != "" do continue
				append(&out_names, fmt.tprintf("_out_%d_%d", n.uid, oi))
			}

			fmt.sbprintf(b, "%s", indent)
			if len(out_names) > 0 {
				for on, idx in out_names {
					if idx > 0 do strings.write_string(b, ", ")
					strings.write_string(b, on)
				}
				strings.write_string(b, " := ")
			}
			fmt.sbprintf(b, "_node_%s_%d_body(api, self, &_bp, dt", clean_graph, n.uid)
			for pi in 0 ..< len(n.inputs) {
				if n.inputs[pi].pin_type == .Exec || n.inputs[pi].split_parent_name != "" do continue
				fmt.sbprintf(b, ", %s", _transpile_input_expr(g, clean_graph, n, pi, 0))
			}
			strings.write_string(b, ")\n")
			for on in out_names {
				fmt.sbprintf(b, "%s_ = %s\n", indent, on)
			}

		case .Call_Proc:
			_emit_unwired_ref_scratches(b, g, n, indent)
			out_names := make([dynamic]string, context.temp_allocator)
			for po, oi in n.outputs {
				if po.pin_type == .Exec || po.split_parent_name != "" do continue
				append(&out_names, fmt.tprintf("_out_%d_%d", n.uid, oi))
			}
			fmt.sbprintf(b, "%s", indent)
			if len(out_names) > 0 {
				for on, idx in out_names {
					if idx > 0 do strings.write_string(b, ", ")
					strings.write_string(b, on)
				}
				strings.write_string(b, " := ")
			}
			if n.call_import_alias != "" {
				fmt.sbprintf(b, "%s.%s(", n.call_import_alias, sanitize_odin_ident(n.hot_proc_target, context.temp_allocator))
			} else {
				fmt.sbprintf(b, "%s(", sanitize_odin_ident(n.hot_proc_target, context.temp_allocator))
			}
			first_arg := true
			for ip, ipi in n.inputs {
				if ip.pin_type == .Exec || ip.split_parent_name != "" do continue
				if !first_arg do strings.write_string(b, ", ")
				first_arg = false
				strings.write_string(b, _transpile_input_expr(g, clean_graph, n, ipi, 0))
			}
			strings.write_string(b, ")\n")
			for on in out_names {
				fmt.sbprintf(b, "%s_ = %s\n", indent, on)
			}
		}
	}

	next_uid := 0
	for w in g.wires {
		if w.from_uid == n.uid && w.from_pin == next_pin {
			next_uid = w.to_uid
			break
		}
	}
	_emit_exec_chain(b, g, clean_graph, next_uid, indent, visited, depth + 1)
}

@(private = "file")
_emit_proc_entry_boilerplate :: proc(b: ^strings.Builder, clean_name: string, proc_sym: string, is_custom_proc: bool, is_trigger: bool = false) {
	fmt.sbprintf(b, "@(hot_proc)\n%s :: proc \"c\" (api: ^hot.Engine_Hot_API, self: hot.Hot_Entity, raw_dt: f32, frame: ^hot.Hot_Call_Frame) {{\n", proc_sym)
	strings.write_string(b, "\tcontext = hot.make_script_context(api)\n")
	strings.write_string(b, "\tdt := api != nil && api.get_object_dt != nil ? api.get_object_dt(self, raw_dt) : raw_dt\n")
	strings.write_string(b, "\t_dummy_pos := [3]f32{}\n")
	strings.write_string(b, "\t_dummy_f32 := f32(0)\n")
	strings.write_string(b, "\t_pos_ptr := hot.pos_ref(api, self)\n")
	strings.write_string(b, "\tif _pos_ptr == nil do _pos_ptr = &_dummy_pos\n")
	if is_custom_proc {
		strings.write_string(b, "\t_payload_f32 := frame != nil && frame.input_count > 0 ? hot.slot_read_f32(&frame.inputs[0]) : f32(0)\n")
		strings.write_string(b, "\t_payload_v2  := frame != nil && frame.input_count > 1 ? hot.slot_read_vec2(&frame.inputs[1]) : [2]f32{}\n")
		strings.write_string(b, "\t_pressed     := frame != nil && frame.input_count > 2 ? hot.slot_read_bool(&frame.inputs[2]) : true\n")
	}
	if is_trigger {
		strings.write_string(b, "\t_trigger_other := frame != nil && frame.input_count > 0 ? hot.slot_read_entity(&frame.inputs[0]) : hot.Hot_Entity{}\n")
		strings.write_string(b, "\t_ = _trigger_other\n")
	}
	fmt.sbprintf(b, "\t_bp := _load_%s_state(api, self, frame)\n", clean_name)
	fmt.sbprintf(b, "\tdefer _save_%s_state(api, self, frame, &_bp)\n\n", clean_name)
}

@(private = "file")
_emit_proc_exit_boilerplate :: proc(b: ^strings.Builder, is_custom_proc: bool) {
	if is_custom_proc {
		strings.write_string(b, "\t_ = _payload_f32; _ = _payload_v2; _ = _pressed\n")
	}
	strings.write_string(b, "\t_ = raw_dt; _ = dt; _ = _pos_ptr; _ = _dummy_f32; _ = frame; _ = _bp\n")
	strings.write_string(b, "}\n\n")
}

@(private = "file")
_struct_needs_constructor :: proc(g: ^engine.Visual_Graph, struct_name: string) -> bool {
	if g == nil || struct_name == "" do return false
	for &n in g.nodes {
		if !n.enabled do continue
		if n.kind == .Make_Struct && n.target_var_or_type == struct_name do return true
		for ip in n.inputs {
			if ip.split_expanded && ip.pin_type == .Struct_Val && ip.custom_type_name == struct_name {
				return true
			}
		}
	}
	return false
}

@(private = "file")
_emit_user_types_and_helpers :: proc(b: ^strings.Builder, g: ^engine.Visual_Graph, clean_name: string) {
	// User Enum u8 + optional bit_set[Enum; u8] (skip declarations already authored in Zone 1!)
	for ed in g.enums {
		if ed.name == "" || ed.code_authored do continue
		ename := sanitize_odin_ident(ed.name, context.temp_allocator)
		fmt.sbprintf(b, "%s :: enum u8 {{\n", ename)
		if len(ed.variants) == 0 {
			strings.write_string(b, "\t_None = 0,\n")
		} else {
			for v, vi in ed.variants {
				fmt.sbprintf(b, "\t%s = %d,\n", sanitize_odin_ident(v, context.temp_allocator), vi)
			}
		}
		strings.write_string(b, "}\n")

		need_bs := ed.has_bitset
		if !need_bs {
			for v in g.variables {
				if v.pin_type == .BitSet_U8 && v.custom_type_name == ed.name { need_bs = true; break }
			}
		}
		if need_bs {
			bs_name := ed.bitset_name != "" ? sanitize_odin_ident(ed.bitset_name, context.temp_allocator) : fmt.tprintf("%s_Set", ename)
			fmt.sbprintf(b, "%s :: bit_set[%s; u8]\n", bs_name, ename)
		}
		strings.write_byte(b, '\n')
	}

	// User POD Structs (supporting `using _base`; skip declarations already authored in Zone 1!)
	for sd in g.structs {
		if sd.name == "" do continue
		sname := sanitize_odin_ident(sd.name, context.temp_allocator)
		if !sd.code_authored {
			fmt.sbprintf(b, "%s :: struct {{\n", sname)
			has_member := false
			if sd.using_parent_name != "" && sd.using_parent_name != sd.name {
				fmt.sbprintf(b, "\tusing _base: %s,\n", sanitize_odin_ident(sd.using_parent_name, context.temp_allocator))
				has_member = true
			}
			for f in sd.fields {
				fmt.sbprintf(b, "\t%s: %s,\n", sanitize_odin_ident(f.name, context.temp_allocator), engine.vg_struct_field_odin_type(g, f, context.temp_allocator))
				has_member = true
			}
			if !has_member {
				strings.write_string(b, "\t_reserved: u8,\n")
			}
			strings.write_string(b, "}\n")
		}

		if _struct_needs_constructor(g, sd.name) {
			fl, _, _ := engine.vg_struct_layout(g, sd.name, context.temp_allocator)
			fmt.sbprintf(b, "_bp_make_%s_%s :: #force_inline proc(", clean_name, sname)
			for f, fi in fl {
				if fi > 0 do strings.write_string(b, ", ")
				sf_t := engine.vg_struct_field_odin_type(g, engine.VG_Struct_Field{
					name           = f.name,
					pin_type       = f.pin_type,
					container_kind = f.container_kind,
					fixed_len      = f.fixed_len,
					custom_type    = f.custom_type,
				}, context.temp_allocator)
				fmt.sbprintf(b, "f_%s: %s", sanitize_odin_ident(f.name, context.temp_allocator), sf_t)
			}
			fmt.sbprintf(b, ") -> (res: %s) {{\n", sname)
			for f in fl {
				fn := sanitize_odin_ident(f.name, context.temp_allocator)
				fmt.sbprintf(b, "\tres.%s = f_%s\n", fn, fn)
			}
			strings.write_string(b, "\treturn res\n}\n")
		}
		if !sd.code_authored || _struct_needs_constructor(g, sd.name) {
			strings.write_byte(b, '\n')
		}
	}

	// Zero-heap C-ABI `BP_Bounded_<T>_<Cap>` structs
	emitted_bounded := make(map[string]bool, 8, context.temp_allocator)
	for v in g.variables {
		if engine.vg_resolve_container_kind(v) != .Bounded_Array do continue
		btype := engine.vg_var_odin_type_ex(g, v, context.temp_allocator)
		if btype in emitted_bounded do continue
		emitted_bounded[btype] = true
		elem_p := engine.VG_Pin_Def{pin_type = v.pin_type, custom_type_name = v.custom_type_name}
		elem_t := _pin_odin_type_in_graph(g, elem_p, context.temp_allocator)
		cap_n := v.array_count > 0 ? v.array_count : 8
		fmt.sbprintf(b, "%s :: struct {{\n\tdata:  [%d]%s,\n\tcount: i32,\n}}\n\n", btype, cap_n, elem_t)
	}

	// Pure `@(bp_node)` / `Call_Hot_Proc` wrappers (no Exec pins)
	for &n in g.nodes {
		if n.kind != .Call_Hot_Proc || !n.enabled do continue
		if len(n.inputs) > 0 && n.inputs[0].pin_type == .Exec do continue
		target_fn := n.hot_proc_target != "" ? sanitize_odin_ident(n.hot_proc_target, context.temp_allocator) : "hot_harmonic_hover"
		out_slot := 0
		for po, oi in n.outputs {
			if po.pin_type == .Exec || po.split_parent_name != "" do continue
			out_t := _pin_odin_type_in_graph(g, po, context.temp_allocator)
			fmt.sbprintf(b, "_bp_pure_%s_%d_out%d :: #force_inline proc(api: ^hot.Engine_Hot_API, self: hot.Hot_Entity, dt: f32", clean_name, n.uid, oi)
			for p, pi in n.inputs {
				if p.pin_type == .Exec || p.split_parent_name != "" do continue
				pt := _pin_odin_type_in_graph(g, p, context.temp_allocator)
				if p.pass_mode == .By_Reference {
					fmt.sbprintf(b, ", in_%d: ^%s", pi, pt)
				} else {
					fmt.sbprintf(b, ", in_%d: %s", pi, pt)
				}
			}
			fmt.sbprintf(b, ") -> %s {{\n", out_t)
			strings.write_string(b, "\t_sub_f: hot.Hot_Call_Frame\n")
			arg_idx := _emit_hot_call_frame_inputs(b, g, clean_name, &n, "\t", "_sub_f", 0, 0, true)
			fmt.sbprintf(b, "\t_sub_f.input_count = %d\n", arg_idx)
			fmt.sbprintf(b, "\t%s(api, self, dt, &_sub_f)\n", target_fn)
			fmt.sbprintf(b, "\treturn %s\n}}\n\n", _slot_read_call_for_pin(po, fmt.tprintf("&_sub_f.outputs[%d]", out_slot), false, g))
			out_slot += 1
		}
	}
}

// Returns the default Zone 1 header for a new or migrated `.bodin` file.
// Everything above `// @BODIN_GENERATED_BEGIN` is user-owned raw Odin (multiple structs, enums,
// helper procs, `defer`, `context.temp_allocator`, `mem.Arena`, `[]f32`, `[dynamic]f32`).
default_bodin_zone1_header :: proc(clean_name: string, allocator := context.temp_allocator) -> string {
	sb := strings.builder_make(allocator)
	strings.write_string(&sb, "#+feature using-stmt\n")
	strings.write_string(&sb, "package hot_scripts\n\n")
	fmt.sbprintf(&sb, "// =============================================================================\n")
	fmt.sbprintf(&sb, "// CHIMERA `.bodin` USER ODIN ZONE (%s.bodin)\n", clean_name)
	fmt.sbprintf(&sb, "// =============================================================================\n")
	strings.write_string(&sb, "// Everything ABOVE `// @BODIN_GENERATED_BEGIN` is 100%% user-owned raw Odin:\n")
	strings.write_string(&sb, "//   - Multiple `struct` & `enum` declarations auto-sync to Blueprint Graph!\n")
	strings.write_string(&sb, "//   - Full `defer`, `context.temp_allocator`, `mem.Arena`, `[]f32`, `[dynamic]f32`, `@(bp_node)`!\n\n")
	strings.write_string(&sb, "@(require) import hot \"haati:engine/hot_api\"\n")
	return strings.to_string(sb)
}

@(private = "file")
_odin_body_ends_with_top_return :: proc(body: string) -> bool {
	trimmed := strings.trim_right_space(body)
	if trimmed == "" do return false
	lines := strings.split_lines(trimmed, context.temp_allocator)
	if len(lines) == 0 do return false
	last := strings.trim_suffix(lines[len(lines) - 1], "\r")
	// Only skip trailing `return` if the final line is an unindented top-level `return`.
	clean := strings.trim_left_space(last)
	if len(last) != len(clean) do return false
	return clean == "return" || strings.has_prefix(clean, "return ")
}

// Emits Zone 2 (Blueprint-managed Odin state, loaders, node bodies, and `@(hot_proc)` entry points)
// with import paths deduplicated against `zone1_src` for `-vet-unused` safety.
transpile_graph_zone2 :: proc(
	g:         ^engine.Visual_Graph,
	zone1_src: string,
	allocator := context.allocator,
) -> (zone2_source: string, main_proc_name: string) {
	clean_name := sanitize_odin_ident(g.name != "" ? g.name : "custom_graph", context.temp_allocator)
	main_proc_name = strings.clone(fmt.tprintf("mhgraph_%s", clean_name), allocator)
	state_struct := fmt.tprintf("%s_Blueprint_State", clean_name)

	need_runtime := false
	for v in g.variables {
		if engine.vg_resolve_container_kind(v) == .Dynamic_Array {
			need_runtime = true
			break
		}
	}

	b := strings.builder_make(allocator)
	fmt.sbprintf(&b, "// Auto-generated by Haati Blueprint Studio (`%s.bodin`) — edits to _node_*_body sync back on save.\n", clean_name)

	if need_runtime && !strings.contains(zone1_src, "\"base:runtime\"") {
		strings.write_string(&b, "@(require) import \"base:runtime\"\n")
	}
	if !strings.contains(zone1_src, "\"core:math\"") {
		strings.write_string(&b, "@(require) import \"core:math\"\n")
	}
	if !strings.contains(zone1_src, "\"core:math/linalg\"") {
		strings.write_string(&b, "@(require) import \"core:math/linalg\"\n")
	}
	if engine.vg_has_using_space(g, "ease") && !strings.contains(zone1_src, "\"core:math/ease\"") {
		strings.write_string(&b, "@(require) import \"core:math/ease\"\n")
	}
	if engine.vg_has_using_space(g, "rand") && !strings.contains(zone1_src, "\"core:math/rand\"") {
		strings.write_string(&b, "@(require) import \"core:math/rand\"\n")
	}
	need_fmt := false
	for n in g.nodes {
		if n.kind == .Auto_Cast && len(n.outputs) > 0 && n.outputs[0].pin_type == .String {
			if len(n.inputs) > 0 && n.inputs[0].pin_type not_in (bit_set[hot.Hot_Pin_Type]{.Bool, .String, .Asset}) {
				need_fmt = true
				break
			}
		}
	}
	if need_fmt && !strings.contains(zone1_src, "\"core:fmt\"") {
		strings.write_string(&b, "@(require) import \"core:fmt\"\n")
	}
	if !strings.contains(zone1_src, "hot \"haati:engine/hot_api\"") {
		strings.write_string(&b, "@(require) import hot \"haati:engine/hot_api\"\n")
	}
	extra_z2_imps := make(map[string]bool, 8, context.temp_allocator)
	extra_z2_imps["core:math"]            = true
	extra_z2_imps["core:math/linalg"]     = true
	extra_z2_imps["core:math/ease"]       = true
	extra_z2_imps["core:math/rand"]       = true
	extra_z2_imps["core:fmt"]             = true
	extra_z2_imps["base:runtime"]         = true
	extra_z2_imps["haati:engine/hot_api"] = true
	for n in g.nodes {
		if !n.enabled || n.kind != .Call_Proc || n.call_import_path == "" do continue
		if extra_z2_imps[n.call_import_path] do continue
		if strings.contains(zone1_src, fmt.tprintf("%q", n.call_import_path)) do continue
		extra_z2_imps[n.call_import_path] = true
		if n.call_import_alias != "" {
			fmt.sbprintf(&b, "@(require) import %s %q\n", n.call_import_alias, n.call_import_path)
		} else {
			fmt.sbprintf(&b, "@(require) import %q\n", n.call_import_path)
		}
	}
	strings.write_byte(&b, '\n')

	// 0. User Enums, BitSets, POD Structs, Bounded Array Structs, & Pure Call Helpers
	_emit_user_types_and_helpers(&b, g, clean_name)
	_emit_delay_capture_structs(&b, g, clean_name)

	// 1. Flat Data-Oriented Blueprint State Struct (`Pseudo-OOP` `using bp` backing!)
	fmt.sbprintf(&b, "%s :: struct {{\n", state_struct)
	if len(g.variables) == 0 {
		strings.write_string(&b, "\t_reserved: u8,\n")
	} else {
		for v in g.variables {
			vtype := engine.vg_var_odin_type_ex(g, v, context.temp_allocator)
			vname := sanitize_odin_ident(v.name, context.temp_allocator)
			if !v.instance_editable && !strings.has_prefix(v.name, "_") {
				fmt.sbprintf(&b, "\t%s: %s `hide`,\n", vname, vtype)
			} else {
				fmt.sbprintf(&b, "\t%s: %s,\n", vname, vtype)
			}
		}
	}
	strings.write_string(&b, "}\n\n")

	// State loader & writer bridging persistent per-entity `var_f32_seq_ptr`/`var_blob_ptr`/`var_ptr` AND `Hot_Call_Frame` slots!
	fmt.sbprintf(&b, "_load_%s_state :: #force_inline proc(api: ^hot.Engine_Hot_API, self: hot.Hot_Entity, frame: ^hot.Hot_Call_Frame) -> (st: %s) {{\n", clean_name, state_struct)
	for v, vi in g.variables {
		v_id := sanitize_odin_ident(v.name, context.temp_allocator)
		v_type := engine.vg_var_odin_type_ex(g, v, context.temp_allocator)
		def_expr := _emit_var_default_expr(v, g)
		ck := engine.vg_resolve_container_kind(v)
		if ck == .Slice && v.pin_type == .Float {
			fmt.sbprintf(&b, "\t{{\n\t\t_l, _c: i32\n\t\t_p := hot.var_f32_seq_ptr(api, self, %q, &_l, &_c)\n\t\tst.%s = (_p != nil && _l > 0) ? ([^]f32)(_p)[:_l] : nil\n\t}}\n", v.name, v_id)
		} else if ck == .Dynamic_Array && v.pin_type == .Float {
			fmt.sbprintf(&b, "\t{{\n\t\t_l, _c: i32\n\t\t_p := hot.var_f32_seq_ptr(api, self, %q, &_l, &_c)\n\t\t_al := (api != nil && api.host_allocator.procedure != nil) ? api.host_allocator : context.allocator\n\t\tst.%s = transmute([dynamic]f32)runtime.Raw_Dynamic_Array{{data = _p, len = int(max(_l, 0)), cap = int(max(_c, 0)), allocator = _al}}\n\t}}\n", v.name, v_id)
		} else if ck == .Slice {
			elem_t := _pin_odin_type_in_graph(g, engine.VG_Pin_Def{pin_type = v.pin_type, custom_type_name = v.custom_type_name}, context.temp_allocator)
			fmt.sbprintf(&b, "\t{{\n\t\t_l, _c: i32\n\t\t_p := hot.var_seq_ptr(api, self, %q, i32(size_of(%s)), i32(align_of(%s)), &_l, &_c)\n\t\tst.%s = (_p != nil && _l > 0) ? ([^]%s)(_p)[:_l] : nil\n\t}}\n", v.name, elem_t, elem_t, v_id, elem_t)
		} else if ck == .Dynamic_Array {
			elem_t := _pin_odin_type_in_graph(g, engine.VG_Pin_Def{pin_type = v.pin_type, custom_type_name = v.custom_type_name}, context.temp_allocator)
			fmt.sbprintf(&b, "\t{{\n\t\t_l, _c: i32\n\t\t_p := hot.var_seq_ptr(api, self, %q, i32(size_of(%s)), i32(align_of(%s)), &_l, &_c)\n\t\t_al := (api != nil && api.host_allocator.procedure != nil) ? api.host_allocator : context.allocator\n\t\tst.%s = transmute([dynamic]%s)runtime.Raw_Dynamic_Array{{data = _p, len = int(max(_l, 0)), cap = int(max(_c, 0)), allocator = _al}}\n\t}}\n", v.name, elem_t, elem_t, v_id, elem_t)
		} else if ck != .Single {
			fmt.sbprintf(&b, "\tst.%s = %s\n", v_id, def_expr)
			if ck == .Bounded_Array || v.pin_type == .Struct_Val {
				fmt.sbprintf(&b, "\tif bp_blob := hot.var_blob_ptr(api, self, %q, size_of(%s)); bp_blob != nil {{\n", v.name, v_type)
				fmt.sbprintf(&b, "\t\tst.%s = (cast(^%s)bp_blob)^\n\t}}\n", v_id, v_type)
			} else {
				scalar_type := _pin_odin_type_in_graph(g, engine.VG_Pin_Def{pin_type = v.pin_type, custom_type_name = v.custom_type_name}, context.temp_allocator)
				fmt.sbprintf(&b, "\tif bp_blob := hot.var_blob_ptr(api, self, %q, size_of(%s)); bp_blob != nil {{\n", v.name, v_type)
				fmt.sbprintf(&b, "\t\tst.%s = (cast(^%s)bp_blob)^\n", v_id, v_type)
				fmt.sbprintf(&b, "\t}} else if vp := hot.var_ptr(api, self, %d); vp != nil {{\n", vi)
				fmt.sbprintf(&b, "\t\tst.%s[0] = (cast(^%s)vp)^\n\t}}\n", v_id, scalar_type)
			}
		} else if v.pin_type == .Struct_Val {
			fmt.sbprintf(&b, "\tif bp_blob := hot.var_blob_ptr(api, self, %q, size_of(%s)); bp_blob != nil {{\n", v.name, v_type)
			fmt.sbprintf(&b, "\t\tst.%s = (cast(^%s)bp_blob)^\n\t}} else {{\n\t\tst.%s = %s\n\t}}\n", v_id, v_type, v_id, def_expr)
		} else {
			fmt.sbprintf(&b, "\tif vp := hot.var_ptr(api, self, %d); vp != nil {{\n", vi)
			fmt.sbprintf(&b, "\t\tst.%s = (cast(^%s)vp)^\n", v_id, v_type)
			if vi == 0 && v.pin_type == .Float {
				fmt.sbprintf(&b, "\t}} else if frame != nil && frame.input_count > 0 {{\n\t\tst.%s = hot.slot_read_f32(&frame.inputs[0])\n", v_id)
			} else if vi == 1 && v.pin_type == .Float {
				fmt.sbprintf(&b, "\t}} else if frame != nil && frame.input_count > 1 {{\n\t\tst.%s = hot.slot_read_f32(&frame.inputs[1])\n", v_id)
			} else if vi == 2 && v.pin_type == .Float {
				fmt.sbprintf(&b, "\t}} else if frame != nil && frame.input_count > 2 {{\n\t\tst.%s = hot.slot_read_f32(&frame.inputs[2])\n", v_id)
			}
			fmt.sbprintf(&b, "\t}} else {{\n\t\tst.%s = %s\n\t}}\n", v_id, def_expr)
		}
	}
	strings.write_string(&b, "\t_ = api; _ = self; _ = frame\n\treturn\n}\n\n")

	fmt.sbprintf(&b, "_save_%s_state :: #force_inline proc(api: ^hot.Engine_Hot_API, self: hot.Hot_Entity, frame: ^hot.Hot_Call_Frame, st: ^%s) {{\n", clean_name, state_struct)
	for v, vi in g.variables {
		v_id := sanitize_odin_ident(v.name, context.temp_allocator)
		v_type := engine.vg_var_odin_type_ex(g, v, context.temp_allocator)
		ck := engine.vg_resolve_container_kind(v)
		if ck == .Slice && v.pin_type == .Float {
			fmt.sbprintf(&b, "\thot.var_f32_seq_sync(api, self, %q, raw_data(st.%s), i32(len(st.%s)), -1)\n", v.name, v_id, v_id)
		} else if ck == .Dynamic_Array && v.pin_type == .Float {
			fmt.sbprintf(&b, "\thot.var_f32_seq_sync(api, self, %q, raw_data(st.%s), i32(len(st.%s)), i32(cap(st.%s)))\n", v.name, v_id, v_id, v_id)
		} else if ck == .Slice {
			elem_t := _pin_odin_type_in_graph(g, engine.VG_Pin_Def{pin_type = v.pin_type, custom_type_name = v.custom_type_name}, context.temp_allocator)
			fmt.sbprintf(&b, "\thot.var_seq_sync(api, self, %q, rawptr(raw_data(st.%s)), i32(size_of(%s)), i32(align_of(%s)), i32(len(st.%s)), -1)\n", v.name, v_id, elem_t, elem_t, v_id)
		} else if ck == .Dynamic_Array {
			elem_t := _pin_odin_type_in_graph(g, engine.VG_Pin_Def{pin_type = v.pin_type, custom_type_name = v.custom_type_name}, context.temp_allocator)
			fmt.sbprintf(&b, "\thot.var_seq_sync(api, self, %q, rawptr(raw_data(st.%s)), i32(size_of(%s)), i32(align_of(%s)), i32(len(st.%s)), i32(cap(st.%s)))\n", v.name, v_id, elem_t, elem_t, v_id, v_id)
		} else if ck != .Single {
			fmt.sbprintf(&b, "\tif bp_blob := hot.var_blob_ptr(api, self, %q, size_of(%s)); bp_blob != nil {{ (cast(^%s)bp_blob)^ = st.%s }}\n", v.name, v_type, v_type, v_id)
			if ck != .Bounded_Array && v.pin_type != .Struct_Val {
				scalar_type := _pin_odin_type_in_graph(g, engine.VG_Pin_Def{pin_type = v.pin_type, custom_type_name = v.custom_type_name}, context.temp_allocator)
				fmt.sbprintf(&b, "\tif vp := hot.var_ptr(api, self, %d); vp != nil {{ (cast(^%s)vp)^ = st.%s[0] }}\n", vi, scalar_type, v_id)
			}
		} else if v.pin_type == .Struct_Val {
			fmt.sbprintf(&b, "\tif bp_blob := hot.var_blob_ptr(api, self, %q, size_of(%s)); bp_blob != nil {{ (cast(^%s)bp_blob)^ = st.%s }}\n", v.name, v_type, v_type, v_id)
		} else {
			fmt.sbprintf(&b, "\tif vp := hot.var_ptr(api, self, %d); vp != nil {{ (cast(^%s)vp)^ = st.%s }}\n", vi, v_type, v_id)
			if vi == 2 && v.pin_type == .Float {
				fmt.sbprintf(&b, "\tif frame != nil && frame.input_count > 2 {{ if ap := hot.slot_ref_f32(&frame.inputs[2]); ap != nil {{ ap^ = st.%s }} }}\n", v_id)
			}
		}
	}
	strings.write_string(&b, "\t_ = api; _ = self; _ = frame; _ = st\n}\n\n")

	// 2. Emit each `Odin_Function_Node` as a standard Odin proc (full `defer`/allocators/slices) AND a `@(hot_proc)` wrapper!
	use_self_global := len(g.variables) > 0 && engine.vg_has_using_space(g, "self")
	use_math_ns     := engine.vg_has_using_space(g, "using_math")
	use_linalg_ns   := engine.vg_has_using_space(g, "using_linalg")

	for &n in g.nodes {
		if n.kind != .Odin_Function_Node do continue

		use_self_here := use_self_global && !_node_has_var_pin_collision(g, &n)
		fmt.sbprintf(&b, "// Scoped Odin Node #%d: %s\n", n.uid, n.title)
		fmt.sbprintf(
			&b,
			"_node_%s_%d_body :: #force_inline proc(\n\tapi: ^hot.Engine_Hot_API,\n\tself: hot.Hot_Entity,\n\t%sbp: ^%s,\n\tdt: f32",
			clean_name,
			n.uid,
			use_self_here ? "using " : "",
			state_struct,
		)
		for p in n.inputs {
			if p.pin_type == .Exec || p.split_parent_name != "" do continue
			pname := sanitize_odin_ident(p.name, context.temp_allocator)
			ptype := _pin_odin_type_in_graph(g, p, context.temp_allocator)
			if p.pass_mode == .By_Reference {
				fmt.sbprintf(&b, ",\n\t%s: ^%s", pname, ptype)
			} else {
				fmt.sbprintf(&b, ",\n\t%s: %s", pname, ptype)
			}
		}
		strings.write_string(&b, ",\n)")

		ret_pins := make([dynamic]engine.VG_Pin_Def, context.temp_allocator)
		for p in n.outputs {
			if p.pin_type != .Exec && p.split_parent_name == "" do append(&ret_pins, p)
		}
		if len(ret_pins) > 0 {
			strings.write_string(&b, " -> (")
			for rp, ri in ret_pins {
				if ri > 0 do strings.write_string(&b, ", ")
				fmt.sbprintf(&b, "%s: %s", sanitize_odin_ident(rp.name, context.temp_allocator), _pin_odin_type_in_graph(g, rp, context.temp_allocator))
			}
			strings.write_byte(&b, ')')
		}
		strings.write_string(&b, " {\n")
		if use_math_ns   do strings.write_string(&b, "\tusing math\n")
		if use_linalg_ns do strings.write_string(&b, "\tusing linalg\n")
		strings.write_string(&b, "\t_ = api; _ = self; _ = bp; _ = dt\n")
		has_st_pin := false
		for p in n.inputs {
			if p.pin_type == .Exec || p.split_parent_name != "" do continue
			pname := sanitize_odin_ident(p.name, context.temp_allocator)
			if pname == "st" do has_st_pin = true
			fmt.sbprintf(&b, "\t_ = %s\n", pname)
		}
		for p in n.outputs {
			if sanitize_odin_ident(p.name, context.temp_allocator) == "st" do has_st_pin = true
		}
		if !has_st_pin && strings.contains(n.odin_body, "st.") && !strings.contains(n.odin_body, "st :=") && !strings.contains(n.odin_body, "st:") {
			strings.write_string(&b, "\tst := bp; _ = st\n")
		}

		for ln in strings.split_lines(n.odin_body, context.temp_allocator) {
			trimmed_cr := strings.trim_suffix(ln, "\r")
			if len(strings.trim_space(trimmed_cr)) > 0 {
				fmt.sbprintf(&b, "\t%s\n", trimmed_cr)
			}
		}

		if !_odin_body_ends_with_top_return(n.odin_body) {
			strings.write_string(&b, "\treturn\n")
		}
		strings.write_string(&b, "}\n\n")

		node_sym := fmt.tprintf("_mhnode_%s_%d", clean_name, n.uid)
		if n.hot_proc_target != "" && !strings.has_prefix(n.hot_proc_target, "_mhnode_") {
			node_sym = sanitize_odin_ident(n.hot_proc_target, context.temp_allocator)
		}
		fmt.sbprintf(&b, "@(hot_proc)\n%s :: proc \"c\" (api: ^hot.Engine_Hot_API, self: hot.Hot_Entity, dt: f32, frame: ^hot.Hot_Call_Frame) {{\n", node_sym)
		strings.write_string(&b, "\tcontext = hot.make_script_context(api)\n")
		strings.write_string(&b, "\tif frame == nil do return\n")
		fmt.sbprintf(&b, "\t_bp := _load_%s_state(api, self, frame)\n", clean_name)
		fmt.sbprintf(&b, "\tdefer _save_%s_state(api, self, frame, &_bp)\n", clean_name)
		arg_i := 0
		call_args := make([dynamic]string, context.temp_allocator)
		for p in n.inputs {
			if p.pin_type == .Exec || p.split_parent_name != "" do continue
			is_ref := p.pass_mode == .By_Reference
			expr := _slot_read_call_for_pin(p, fmt.tprintf("&frame.inputs[%d]", arg_i), is_ref, g)
			append(&call_args, expr)
			arg_i += 1
		}
		strings.write_string(&b, "\t")
		if len(ret_pins) > 0 {
			for _, ri in ret_pins {
				if ri > 0 do strings.write_string(&b, ", ")
				fmt.sbprintf(&b, "_r%d", ri)
			}
			strings.write_string(&b, " := ")
		}
		fmt.sbprintf(&b, "_node_%s_%d_body(api, self, &_bp, dt", clean_name, n.uid)
		for ca in call_args do fmt.sbprintf(&b, ", %s", ca)
		strings.write_string(&b, ")\n")
		for rp, ri in ret_pins {
			if engine.vg_pin_container_kind(rp) == .Slice {
				fmt.sbprintf(&b, "\tframe.outputs[%d] = {{pin_type = .%v, ref_ptr = rawptr(raw_data(_r%d)), slice_len = i32(len(_r%d)), slice_cap = -1}}\n", ri, rp.pin_type, ri, ri)
			} else if rp.pin_type == .Enum_U8 || rp.pin_type == .BitSet_U8 {
				fmt.sbprintf(&b, "\tframe.outputs[%d] = {{pin_type = .%v, val_u8 = u8(_r%d)}}\n", ri, rp.pin_type, ri)
			} else if rp.pin_type == .Gameplay_Tag {
				fmt.sbprintf(&b, "\tframe.outputs[%d] = {{pin_type = .Gameplay_Tag, val_u32 = u32(_r%d)}}\n", ri, ri)
			} else if rp.pin_type == .Struct_Val {
				st_t := _pin_odin_type_in_graph(g, rp, context.temp_allocator)
				fmt.sbprintf(&b, "\tframe.outputs[%d] = {{}}; hot.slot_write_struct(api, &frame.outputs[%d], &_r%d, %q)\n", ri, ri, ri, st_t)
			} else if rp.pin_type == .String && rp.custom_type_name == "string" {
				fmt.sbprintf(&b, "\tframe.outputs[%d] = {{}}; hot.slot_write_string_alloc(api, &frame.outputs[%d], _r%d)\n", ri, ri, ri)
			} else {
				field := _slot_field_for_pin(rp.pin_type)
				fmt.sbprintf(&b, "\tframe.outputs[%d] = {{pin_type = .%v, %s = _r%d}}\n", ri, rp.pin_type, field, ri)
			}
		}
		fmt.sbprintf(&b, "\tframe.output_count = %d\n}}\n\n", len(ret_pins))
	}

	// 3. Emit every `Custom_Proc_Entry` as its own hot-swappable `@(hot_proc)` Delegate target!
	emitted_procs := make(map[string]bool, 16, context.temp_allocator)
	for &n in g.nodes {
		if n.kind != .Custom_Proc_Entry || !n.enabled do continue
		p_clean := sanitize_odin_ident(n.hot_proc_target != "" ? n.hot_proc_target : n.title, context.temp_allocator)
		proc_sym := fmt.tprintf("mhgraph_%s__proc_%s", clean_name, p_clean)
		if proc_sym in emitted_procs do continue
		emitted_procs[proc_sym] = true

		_emit_proc_entry_boilerplate(&b, clean_name, proc_sym, true)
		for oi in 5 ..< len(n.outputs) {
			slot_i := 3 + (oi - 5)
			if slot_i >= hot.HOT_MAX_ARGS do break
			op := n.outputs[oi]
			if op.split_parent_name != "" do continue
			read_e := _slot_read_call_for_pin(op, fmt.tprintf("&frame.inputs[%d]", slot_i), false, g)
			def_e  := _emit_pin_default_expr(op, g)
			fmt.sbprintf(&b, "\t_proc_param_%d := frame != nil && frame.input_count > %d ? %s : %s\n", oi, slot_i, read_e, def_e)
			fmt.sbprintf(&b, "\t_ = _proc_param_%d\n", oi)
		}
		if n.proc_use_odin_body {
			strings.write_string(&b, "\t{\n")
			if use_self_global && !_node_has_var_pin_collision(g, &n) {
				strings.write_string(&b, "\t\tusing &_bp\n")
			}
			if use_math_ns   do strings.write_string(&b, "\t\tusing math\n")
			if use_linalg_ns do strings.write_string(&b, "\t\tusing linalg\n")
			strings.write_string(&b, "\t\tpayload := _payload_f32; _ = payload\n")
			strings.write_string(&b, "\t\tinput_vec2 := _payload_v2; _ = input_vec2\n")
			strings.write_string(&b, "\t\tpressed := _pressed; _ = pressed\n")
			for oi in 5 ..< len(n.outputs) {
				if n.outputs[oi].split_parent_name != "" do continue
				p_ident := sanitize_odin_ident(n.outputs[oi].name, context.temp_allocator)
				fmt.sbprintf(&b, "\t\t%s := _proc_param_%d; _ = %s\n", p_ident, oi, p_ident)
			}
			for ln in strings.split_lines(n.odin_body, context.temp_allocator) {
				trimmed_cr := strings.trim_suffix(ln, "\r")
				if len(strings.trim_space(trimmed_cr)) > 0 {
					fmt.sbprintf(&b, "\t\t%s\n", trimmed_cr)
				}
			}
			strings.write_string(&b, "\t}\n")
		} else {
			entry_next := 0
			for w in g.wires {
				if w.from_uid == n.uid && w.from_pin == 1 {
					entry_next = w.to_uid
					break
				}
			}
			visited := make(map[int]bool, context.temp_allocator)
			_emit_exec_chain(&b, g, clean_name, entry_next, "\t", &visited, 0)
		}
		_emit_proc_exit_boilerplate(&b, true)
	}

	// 3b. Emit `@(hot_proc)` async continuations for `Delay_Timer` `Completed` outputs!
	emitted_delays := make(map[int]bool, 8, context.temp_allocator)
	for &n in g.nodes {
		if n.kind != .Delay_Timer || !n.enabled || (n.uid in emitted_delays) do continue
		done_uid := 0
		for w in g.wires {
			if w.from_uid == n.uid && w.from_pin == 1 {
				done_uid = w.to_uid
				break
			}
		}
		if done_uid <= 0 do continue
		emitted_delays[n.uid] = true

		delay_sym := fmt.tprintf("mhgraph_%s__delay_%d", clean_name, n.uid)
		_emit_proc_entry_boilerplate(&b, clean_name, delay_sym, true)
		fmt.sbprintf(&b, "\t_out_%d_2 := _payload_f32\n", n.uid)
		fmt.sbprintf(&b, "\t_ = _out_%d_2\n", n.uid)
		caps := _collect_delay_captures(g, &n, done_uid, context.temp_allocator)
		if len(caps) > 0 {
			cap_struct := fmt.tprintf("_Delay_Capture_%s_%d", clean_name, n.uid)
			cap_hash   := _delay_capture_layout_hash(cap_struct, caps)
			cap_key    := fmt.tprintf("__delay_cap_%d", n.uid)
			fmt.sbprintf(
				&b,
				"\t_cap_%d := (^%s)(hot.get_state_blob(api, self, %q, i32(size_of(%s)), 0x%016x))\n",
				n.uid, cap_struct, cap_key, cap_struct, cap_hash,
			)
			for c in caps {
				fmt.sbprintf(
					&b,
					"\t_out_%d_%d := _cap_%d != nil ? _cap_%d._out_%d_%d : %s{{}}\n",
					c.src_uid, c.src_pin, n.uid, n.uid, c.src_uid, c.src_pin, c.odin_type,
				)
				fmt.sbprintf(&b, "\t_ = _out_%d_%d\n", c.src_uid, c.src_pin)
			}
		}
		visited := make(map[int]bool, context.temp_allocator)
		_emit_exec_chain(&b, g, clean_name, done_uid, "\t", &visited, 0)
		_emit_proc_exit_boilerplate(&b, true)
	}

	// 4-7. Lifecycle Entry Procedures (`__on_init`, `__on_destroy`, `__on_trigger`, and Opt-In `Event_Tick`)
	_emit_lifecycle_event_proc(&b, g, clean_name, .Event_Init,       fmt.tprintf("%s__on_init", main_proc_name))
	_emit_lifecycle_event_proc(&b, g, clean_name, .Event_Destroy,    fmt.tprintf("%s__on_destroy", main_proc_name))
	_emit_lifecycle_event_proc(&b, g, clean_name, .Event_On_Trigger, fmt.tprintf("%s__on_trigger", main_proc_name), is_trigger = true)
	_emit_lifecycle_event_proc(&b, g, clean_name, .Event_Tick,       main_proc_name)

	return strings.to_string(b), main_proc_name
}

// Assembles Zone 1 + Zone 2 Chimera `.bodin` Odin source cleanly from `zone1_src` (or default Zone 1).
assemble_bodin_odin_sections :: proc(
	g:             ^engine.Visual_Graph,
	zone1_src:     string,
	with_markers:  bool,
	allocator := context.allocator,
) -> (combined_odin: string, main_proc_name: string) {
	clean_name := sanitize_odin_ident(g.name != "" ? g.name : "custom_graph", context.temp_allocator)
	z1 := strings.trim_right_space(zone1_src)
	if z1 == "" {
		z1 = strings.trim_right_space(default_bodin_zone1_header(clean_name, context.temp_allocator))
	}
	z2, main_p := transpile_graph_zone2(g, z1, context.temp_allocator)
	z2_trim := strings.trim_space(z2)

	sb := strings.builder_make(0, len(z1) + len(z2_trim) + 96, allocator)
	strings.write_string(&sb, z1)
	strings.write_string(&sb, "\n\n")
	if with_markers {
		strings.write_string(&sb, engine.BODIN_GENERATED_BEGIN)
		strings.write_byte(&sb, '\n')
	}
	strings.write_string(&sb, z2_trim)
	if with_markers {
		strings.write_byte(&sb, '\n')
		strings.write_string(&sb, engine.BODIN_GENERATED_END)
	}
	strings.write_byte(&sb, '\n')
	return strings.to_string(sb), strings.clone(main_p, allocator)
}

// Generates the complete, `-vet-unused` clean `.odin` source string for `g`!
transpile_graph_to_odin :: proc(g: ^engine.Visual_Graph, allocator := context.allocator) -> (odin_source: string, main_proc_name: string) {
	return assemble_bodin_odin_sections(g, "", false, allocator)
}

@(private = "file")
_read_existing_bodin_source :: proc(abs_g: string, allocator := context.temp_allocator) -> string {
	if open_txt, is_open := cs.get_open_tab_text(abs_g, allocator); is_open {
		return open_txt
	}
	if abs_g != "" && os.exists(abs_g) {
		if raw, err := os.read_entire_file(abs_g, context.temp_allocator); err == nil {
			return strings.clone(string(raw), allocator)
		}
	}
	return ""
}

// Writes unified `<graph>.bodin` (preserving Zone 1 raw Odin above `// @BODIN_GENERATED_BEGIN`)
// AND syncs `haati/hot_scripts/<name>_mhgraph_generated.odin` for instant `hot_cartridge.dll` hot-swap!
bake_graph_to_odin_file :: proc(g: ^engine.Visual_Graph, mhgraph_save_path: string = "") -> (gen_odin_abs: string, proc_name: string, ok: bool) {
	repo_root := engine.resolve_repo_root(context.temp_allocator)
	abs_g := ""
	if mhgraph_save_path != "" {
		abs_g = _vs_resolve_graph_path(mhgraph_save_path, context.temp_allocator)
	}

	clean_name := sanitize_odin_ident(g.name != "" ? g.name : "custom_graph", context.temp_allocator)
	zone1 := ""
	has_z1 := false
	if g == &_vs.graph && _vs.ram_zone1_override != "" {
		zone1 = strings.clone(_vs.ram_zone1_override, context.temp_allocator)
		has_z1 = true
	} else {
		existing_src := _read_existing_bodin_source(abs_g, context.temp_allocator)
		zone1, has_z1 = engine.vg_extract_bodin_user_zone(existing_src, context.temp_allocator)
	}
	if !has_z1 || strings.trim_space(zone1) == "" {
		zone1 = default_bodin_zone1_header(clean_name, context.temp_allocator)
	}

	sync_bodin_user_ast_into_graph(g, zone1)

	bodin_odin, main_proc := assemble_bodin_odin_sections(g, zone1, true, context.temp_allocator)
	flat_odin, _          := assemble_bodin_odin_sections(g, zone1, false, context.temp_allocator)

	if abs_g != "" {
		dir_g: string
		{
			context.allocator = context.temp_allocator
			dir_g = filepath.dir(abs_g)
		}
		_ = os.make_directory_all(dir_g)
		if g == &_vs.graph {
			_sync_canvas_to_graph_comments(g)
		}
		if strings.has_suffix(strings.to_lower(abs_g, context.temp_allocator), ".bodin") {
			_ = engine.vg_save_bodin_file(g, abs_g, bodin_odin)
		} else {
			_ = engine.vg_save_to_file(g, abs_g)
		}
		engine.visual_script_invalidate_cached_graph(mhgraph_save_path)
		if g == &_vs.graph && _vs.ram_zone1_override != "" {
			prev_alloc := context.allocator
			context.allocator = runtime.default_allocator()
			delete(_vs.ram_zone1_override)
			_vs.ram_zone1_override = ""
			context.allocator = prev_alloc
		}
		cs.reload_file_tab_from_disk(abs_g)
	}

	rel_odin := fmt.tprintf("haati/hot_scripts/%s_mhgraph_generated.odin", clean_name)
	abs_odin, _ := filepath.join({repo_root, rel_odin}, context.temp_allocator)
	dir_odin: string
	{
		context.allocator = context.temp_allocator
		dir_odin = filepath.dir(abs_odin)
	}
	_ = os.make_directory_all(dir_odin)

	if os.write_entire_file(abs_odin, transmute([]u8)flat_odin) != nil {
		return "", "", false
	}
	norm_abs, _ := strings.replace_all(abs_odin, "\\", "/", context.temp_allocator)
	return norm_abs, main_proc, true
}

// =============================================================================
// `.bodin` V2 CLEAN PURE-ODIN EMITTER & HIDDEN C-ABI TRAMPOLINE
// =============================================================================
// Emits 100% idiomatic, human-readable Odin with ZERO `Hot_Call_Frame`, ZERO
// `var_blob_ptr`, ZERO `_ = api; _ = self; _ = frame`, and ZERO embedded JSON.
// All C-ABI cartridge trampolines live exclusively in hidden ephemeral build files
// (`builds/hot_cartridge_src/<name>_abi_gen.odin`) when native compilation is needed.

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
	case .Get_Variable:
		vn := sanitize_odin_ident(n.var_name, context.temp_allocator)
		if out_pin == 1 || n.var_as_ref do return fmt.tprintf("&st.%s", vn)
		return fmt.tprintf("st.%s", vn)
	case .Event_Tick:
		return "dt"
	case .Custom_Proc_Entry:
		if out_pin == 2 do return "payload"
		if out_pin == 3 do return "input_vec2"
		if out_pin == 4 do return "pressed"
		return "0"
	case .Get_Transform_Pos:
		return "hot.get_pos(self)"
	case .Get_Transform_Axes:
		tgt_e := _v2_clean_target_entity_expr(g, n, 0, depth + 1)
		if out_pin == 0      do return fmt.tprintf("hot.get_forward(%s)", tgt_e)
		else if out_pin == 1 do return fmt.tprintf("hot.get_right(%s)", tgt_e)
		else if out_pin == 2 do return fmt.tprintf("hot.get_up(%s)", tgt_e)
		return fmt.tprintf("hot.get_local_euler(%s)", tgt_e)
	case .Character_Get_State:
		tgt_e := _v2_clean_target_entity_expr(g, n, 0, depth + 1)
		if out_pin == 0      do return fmt.tprintf("(proc(e: hot.Hot_Entity) -> bool {{ g, _, _ := hot.character_get_state(e); return g }})(%s)", tgt_e)
		else if out_pin == 1 do return fmt.tprintf("(proc(e: hot.Hot_Entity) -> [3]f32 {{ _, v, _ := hot.character_get_state(e); return v }})(%s)", tgt_e)
		return fmt.tprintf("(proc(e: hot.Hot_Entity) -> [3]f32 {{ _, _, gn := hot.character_get_state(e); return gn }})(%s)", tgt_e)
	case .Vec3_Scale_Add:
		base  := _v2_clean_input_expr(g, n, 0, depth + 1)
		axis  := _v2_clean_input_expr(g, n, 1, depth + 1)
		scale := _v2_clean_input_expr(g, n, 2, depth + 1)
		return fmt.tprintf("(%s + (%s) * (%s))", base, axis, scale)
	case .For_Loop:
		return fmt.tprintf("i_%d", n.uid)
	case .Math_Expr:
		expr := strings.trim_space(n.math_expr)
		if expr == "" do return "0"
		// Substitute any wired input pin names cleanly
		out := expr
		for ip, ipi in n.inputs {
			for w in g.wires {
				if w.to_uid == n.uid && w.to_pin == ipi {
					if sn := engine.vg_find_node(g, w.from_uid); sn != nil {
						src_e := _v2_clean_pure_expr(g, sn, w.from_pin, depth + 1)
						if src_e != ip.name {
							out = _replace_ident_whole_word(out, ip.name, src_e, context.temp_allocator)
						}
					}
					break
				}
			}
		}
		return out
	case .Math_Float:
		a := _v2_clean_input_expr(g, n, 0, depth + 1)
		b := _v2_clean_input_expr(g, n, 1, depth + 1)
		switch n.math_op {
		case .Add:      return fmt.tprintf("(%s + %s)", a, b)
		case .Sub:      return fmt.tprintf("(%s - %s)", a, b)
		case .Mul:      return fmt.tprintf("(%s * %s)", a, b)
		case .Div:      return fmt.tprintf("(%s / %s)", a, b)
		case .Sin_Wave: return fmt.tprintf("(math.sin(%s * math.TAU) * %s)", a, b)
		case .Damp:     return fmt.tprintf("hot.damp_f32(%s, %s, 8.0, dt)", a, b)
		}
	case .Odin_Function_Node:
		fn_nm := sanitize_odin_ident(n.title, context.temp_allocator)
		if n.is_pure {
			sb := strings.builder_make(context.temp_allocator)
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
		return fmt.tprintf("res_%d", n.uid)
	case .Make_Literal, .Make_Color:
		if len(n.inputs) > 0 do return _v2_clean_input_expr(g, n, 0, depth + 1)
	case .Make_Vec2:
		return fmt.tprintf("[2]f32{{%s, %s}}", _v2_clean_input_expr(g, n, 0, depth + 1), _v2_clean_input_expr(g, n, 1, depth + 1))
	case .Make_Vec3:
		return fmt.tprintf("[3]f32{{%s, %s, %s}}", _v2_clean_input_expr(g, n, 0, depth + 1), _v2_clean_input_expr(g, n, 1, depth + 1), _v2_clean_input_expr(g, n, 2, depth + 1))
	case .Make_Vec4:
		return fmt.tprintf("[4]f32{{%s, %s, %s, %s}}", _v2_clean_input_expr(g, n, 0, depth + 1), _v2_clean_input_expr(g, n, 1, depth + 1), _v2_clean_input_expr(g, n, 2, depth + 1), _v2_clean_input_expr(g, n, 3, depth + 1))
	case .Call_Proc:
		if n.is_pure {
			return _v2_format_call_proc_expr(g, n, depth + 1)
		}
		return fmt.tprintf("res_%d_%d", n.uid, out_pin)
	}
	return fmt.tprintf("val_%d", n.uid)
}

@(private = "file")
_v2_output_is_wired :: proc(g: ^engine.Visual_Graph, uid, out_pin: int) -> bool {
	if g == nil do return false
	for w in g.wires {
		if w.from_uid == uid && w.from_pin == out_pin do return true
	}
	return false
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
		strings.write_string(&sb, _v2_clean_input_expr(g, n, ipi, depth))
	}
	strings.write_byte(&sb, ')')
	return strings.to_string(sb)
}

@(private = "file")
_v2_clean_target_entity_expr :: proc(g: ^engine.Visual_Graph, dst: ^engine.VG_Node, pin_i: int, depth: int) -> string {
	for w in g.wires {
		if w.to_uid == dst.uid && w.to_pin == pin_i {
			if sn := engine.vg_find_node(g, w.from_uid); sn != nil {
				return _v2_clean_pure_expr(g, sn, w.from_pin, depth)
			}
		}
	}
	return "self"
}

@(private = "file")
_v2_resolve_clean_delegate_name :: proc(g: ^engine.Visual_Graph, dst: ^engine.VG_Node, del_pin_i: int) -> string {
	for w in g.wires {
		if w.to_uid == dst.uid && w.to_pin == del_pin_i {
			if sn := engine.vg_find_node(g, w.from_uid); sn != nil && sn.kind == .Custom_Proc_Entry {
				return sanitize_odin_ident(sn.hot_proc_target != "" ? sn.hot_proc_target : sn.title, context.temp_allocator)
			}
		}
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
_v2_clean_input_expr :: proc(g: ^engine.Visual_Graph, dst: ^engine.VG_Node, pin_i: int, depth: int) -> string {
	if dst == nil || pin_i < 0 || pin_i >= len(dst.inputs) do return "0"
	p := dst.inputs[pin_i]
	for w in g.wires {
		if w.to_uid == dst.uid && w.to_pin == pin_i {
			if sn := engine.vg_find_node(g, w.from_uid); sn != nil {
				if p.pass_mode == .By_Reference && sn.kind == .Get_Variable {
					return fmt.tprintf("&st.%s", sanitize_odin_ident(sn.var_name, context.temp_allocator))
				}
				return _v2_clean_pure_expr(g, sn, w.from_pin, depth)
			}
		}
	}
	if p.pass_mode == .By_Reference {
		return "nil"
	}
	#partial switch p.pin_type {
	case .Float:  return fmt.tprintf("%g", p.default_f32)
	case .F64:    return fmt.tprintf("f64(%g)", p.default_f64 != 0 ? p.default_f64 : f64(p.default_f32))
	case .Int:    return fmt.tprintf("%d", p.default_int)
	case .Int64:  return fmt.tprintf("%d", p.default_i64)
	case .U8, .U16, .U32, .U64:
		uv := p.default_u64 != 0 ? p.default_u64 : u64(max(p.default_int, 0))
		return fmt.tprintf("%d", uv)
	case .Bool:   return p.default_bool ? "true" : "false"
	case .String: return fmt.tprintf("%q", p.default_str)
	case .Entity: return "self"
	case .Vec2:   return fmt.tprintf("[2]f32{{%g, %g}}", p.default_vec2.x, p.default_vec2.y)
	case .Vec3:   return fmt.tprintf("[3]f32{{%g, %g, %g}}", p.default_vec3.x, p.default_vec3.y, p.default_vec3.z)
	case .Vec4:   return fmt.tprintf("[4]f32{{%g, %g, %g, %g}}", p.default_vec4.x, p.default_vec4.y, p.default_vec4.z, p.default_vec4.w)
	case .Enum_U8:
		if p.enum_variants != "" {
			vars := strings.split(p.enum_variants, ",", context.temp_allocator)
			if len(vars) > 0 {
				idx_raw := p.default_u64 != 0 ? int(p.default_u64) : max(int(p.default_int), 0)
				vi := clamp(idx_raw, 0, len(vars) - 1)
				return fmt.tprintf(".%s", sanitize_odin_ident(strings.trim_space(vars[vi]), context.temp_allocator))
			}
		}
	}
	return _emit_pin_default_expr(p, g)
}

@(private = "file")
_v2_emit_clean_exec_chain :: proc(b: ^strings.Builder, g: ^engine.Visual_Graph, start_uid: int, indent: string, visited: ^map[int]bool, depth: int) {
	if start_uid <= 0 || depth > 24 do return
	cur_uid := start_uid
	for cur_uid > 0 {
		if cur_uid in visited^ do break
		visited^[cur_uid] = true
		n := engine.vg_find_node(g, cur_uid)
		if n == nil || !n.enabled do break

		next_uid := 0
		for w in g.wires do if w.from_uid == n.uid && w.from_pin == 0 { next_uid = w.to_uid; break }

		#partial switch n.kind {
		case .Set_Variable:
			vn := sanitize_odin_ident(n.var_name, context.temp_allocator)
			rhs := _v2_clean_input_expr(g, n, 1, 0)
			fmt.sbprintf(b, "%sst.%s = %s\n", indent, vn, rhs)

		case .Branch_If:
			cond := _v2_clean_input_expr(g, n, 1, 0)
			t_uid, f_uid := 0, 0
			for w in g.wires {
				if w.from_uid == n.uid && w.from_pin == 0 do t_uid = w.to_uid
				if w.from_uid == n.uid && w.from_pin == 1 do f_uid = w.to_uid
			}
			sub_ind := strings.concatenate({indent, "\t"}, context.temp_allocator)
			fmt.sbprintf(b, "%sif %s {{\n", indent, cond)
			_v2_emit_clean_exec_chain(b, g, t_uid, sub_ind, visited, depth + 1)
			if f_uid > 0 {
				fmt.sbprintf(b, "%s}} else {{\n", indent)
				_v2_emit_clean_exec_chain(b, g, f_uid, sub_ind, visited, depth + 1)
			}
			fmt.sbprintf(b, "%s}}\n", indent)
			return

		case .For_Loop:
			body_uid, done_uid := 0, 0
			for w in g.wires {
				if w.from_uid == n.uid && w.from_pin == 0 do body_uid = w.to_uid
				if w.from_uid == n.uid && w.from_pin == 2 do done_uid = w.to_uid
			}
			lo := _v2_clean_input_expr(g, n, 1, 0)
			hi := _v2_clean_input_expr(g, n, 2, 0)
			op := n.for_mode == .Range_Half_Open ? "..<" : "..="
			sub_ind := strings.concatenate({indent, "\t"}, context.temp_allocator)
			fmt.sbprintf(b, "%sfor i_%d in %s %s %s {{\n", indent, n.uid, lo, op, hi)
			_v2_emit_clean_exec_chain(b, g, body_uid, sub_ind, visited, depth + 1)
			fmt.sbprintf(b, "%s}}\n", indent)
			cur_uid = done_uid
			continue

		case .Sequence:
			for oi in 0 ..< len(n.outputs) {
				sub_u := 0
				for w in g.wires do if w.from_uid == n.uid && w.from_pin == oi { sub_u = w.to_uid; break }
				if sub_u > 0 do _v2_emit_clean_exec_chain(b, g, sub_u, indent, visited, depth + 1)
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
				fn_nm := sanitize_odin_ident(n.title, context.temp_allocator)
				has_ret := false
				for op in n.outputs do if op.pin_type != .Exec && op.split_parent_name == "" { has_ret = true; break }
				has_wired_ret := false
				if has_ret {
					for w in g.wires {
						if w.from_uid == n.uid && w.from_pin >= 0 && w.from_pin < len(n.outputs) && n.outputs[w.from_pin].pin_type != .Exec {
							has_wired_ret = true
							break
						}
					}
				}
				if has_wired_ret {
					fmt.sbprintf(b, "%sres_%d := %s(", indent, n.uid, fn_nm)
				} else if has_ret {
					fmt.sbprintf(b, "%s_ = %s(", indent, fn_nm)
				} else {
					fmt.sbprintf(b, "%s%s(", indent, fn_nm)
				}
				first := true
				need_st, need_self, need_dt := _v2_odin_fn_implicit_args(g, n)
				if need_st   { strings.write_string(b, "st");   first = false }
				if need_self { if !first do strings.write_string(b, ", "); strings.write_string(b, "self"); first = false }
				if need_dt   { if !first do strings.write_string(b, ", "); strings.write_string(b, "dt");   first = false }
				for ip, ipi in n.inputs {
					if ip.pin_type == .Exec || ip.split_parent_name != "" do continue
					if !first do strings.write_string(b, ", ")
					first = false
					strings.write_string(b, _v2_clean_input_expr(g, n, ipi, 0))
				}
				strings.write_string(b, ")\n")
			}

		case .Print_String:
			msg := _v2_clean_input_expr(g, n, 1, 0)
			fmt.sbprintf(b, "%shot.print(%s)\n", indent, msg)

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
			tgt_e   := _v2_clean_target_entity_expr(g, n, 1, 0)
			pitch_e := _v2_clean_input_expr(g, n, 2, 0)
			yaw_e   := _v2_clean_input_expr(g, n, 3, 0)
			roll_e  := _v2_clean_input_expr(g, n, 4, 0)
			fmt.sbprintf(b, "%shot.set_local_euler(%s, [3]f32{{%s, %s, %s}})\n", indent, tgt_e, pitch_e, yaw_e, roll_e)

		case .Character_Move:
			tgt_e := _v2_clean_target_entity_expr(g, n, 1, 0)
			vel_e := _v2_clean_input_expr(g, n, 2, 0)
			fmt.sbprintf(b, "%shot.character_move(%s, %s)\n", indent, tgt_e, vel_e)

		case .Character_Jump:
			tgt_e := _v2_clean_target_entity_expr(g, n, 1, 0)
			spd_e := _v2_clean_input_expr(g, n, 2, 0)
			fmt.sbprintf(b, "%s_ = hot.character_jump(%s, %s)\n", indent, tgt_e, spd_e)

		case .Bind_Input_Action:
			tsym := _v2_resolve_clean_delegate_name(g, n, 1)
			if tsym != "" && n.action_name != "" {
				fmt.sbprintf(b, "%s_ = hot.bind_action(self, %q, %q, .%v, %d, %v)\n", indent, n.action_name, tsym, n.trigger_edge, n.input_priority, n.consume_input)
			}

		case .Unbind_Input_Action:
			if n.action_name != "" {
				fmt.sbprintf(b, "%shot.unbind_action(self, %q)\n", indent, n.action_name)
			}

		case .Bind_Input_Vector:
			tsym := _v2_resolve_clean_delegate_name(g, n, 1)
			if tsym != "" {
				fmt.sbprintf(b, "%s_ = hot.bind_vector(self, %v, %q, %d, %v)\n", indent, n.is_look_vector, tsym, n.input_priority, n.consume_input)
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

		case .Call_Blueprint_Proc:
			pnm := sanitize_odin_ident(n.hot_proc_target != "" ? n.hot_proc_target : "On_Action", context.temp_allocator)
			if pnm != "" {
				fmt.sbprintf(b, "%s%s(", indent, pnm)
				if len(g.variables) > 0 do strings.write_string(b, "st")
				strings.write_string(b, ")\n")
			}

		case .Call_Proc:
			call_e := _v2_format_call_proc_expr(g, n, 0)
			out_idxs := make([dynamic]int, 0, len(n.outputs), context.temp_allocator)
			any_wired := false
			for op, oi in n.outputs {
				if op.pin_type == .Exec || op.split_parent_name != "" do continue
				append(&out_idxs, oi)
				if _v2_output_is_wired(g, n.uid, oi) do any_wired = true
			}
			if len(out_idxs) == 0 {
				fmt.sbprintf(b, "%s%s\n", indent, call_e)
			} else if !any_wired {
				strings.write_string(b, indent)
				for _, ri in out_idxs {
					if ri > 0 do strings.write_string(b, ", ")
					strings.write_byte(b, '_')
				}
				fmt.sbprintf(b, " = %s\n", call_e)
			} else {
				strings.write_string(b, indent)
				for oi, ri in out_idxs {
					if ri > 0 do strings.write_string(b, ", ")
					if _v2_output_is_wired(g, n.uid, oi) {
						fmt.sbprintf(b, "res_%d_%d", n.uid, oi)
					} else {
						strings.write_byte(b, '_')
					}
				}
				fmt.sbprintf(b, " := %s\n", call_e)
			}

		case .Spawn_Prefab:
			pref_e := _v2_clean_input_expr(g, n, 1, 0)
			pos_e  := _v2_clean_input_expr(g, n, 2, 0)
			rot_e  := _v2_clean_input_expr(g, n, 3, 0)
			fmt.sbprintf(b, "%s_ = hot.spawn_prefab(%s, %s, %s)\n", indent, pref_e, pos_e, rot_e)

		case .Destroy_Entity:
			tgt_e := _v2_clean_input_expr(g, n, 1, 0)
			fmt.sbprintf(b, "%shot.destroy_entity(%s)\n", indent, tgt_e)

		case:
			fmt.sbprintf(b, "%s// %s (#%d)\n", indent, n.title, n.uid)
		}

		cur_uid = next_uid
	}
}

@(private = "file")
_v2_emit_state_struct_decl :: proc(g: ^engine.Visual_Graph, state_name: string = "State", allocator := context.temp_allocator) -> string {
	b := strings.builder_make(0, 256, allocator)
	sn := state_name != "" ? state_name : "State"
	fmt.sbprintf(&b, "%s :: struct {{\n", sn)
	if len(g.variables) == 0 {
		strings.write_string(&b, "\t// Add persistent fields via My Blueprint -> Structs & Fields or right here.\n")
	}
	for v in g.variables {
		vname := sanitize_odin_ident(v.name, context.temp_allocator)
		vtype := engine.vg_var_odin_type_ex(g, v, context.temp_allocator)
		tags := strings.builder_make(context.temp_allocator)
		if !v.instance_editable {
			strings.write_string(&tags, "hide")
		}
		if v.pin_type == .Float && v.default_f32 != 0 {
			if strings.builder_len(tags) > 0 do strings.write_byte(&tags, ' ')
			fmt.sbprintf(&tags, "default:\"%g\"", v.default_f32)
		} else if v.pin_type == .Int && v.default_int != 0 {
			if strings.builder_len(tags) > 0 do strings.write_byte(&tags, ' ')
			fmt.sbprintf(&tags, "default:\"%d\"", v.default_int)
		} else if v.pin_type == .Bool && v.default_bool {
			if strings.builder_len(tags) > 0 do strings.write_byte(&tags, ' ')
			strings.write_string(&tags, "default:\"true\"")
		}
		if strings.builder_len(tags) > 0 {
			fmt.sbprintf(&b, "\t%s: %s `%s`,\n", vname, vtype, strings.to_string(tags))
		} else {
			fmt.sbprintf(&b, "\t%s: %s,\n", vname, vtype)
		}
	}
	strings.write_string(&b, "}")
	return strings.to_string(b)
}

@(private = "file")
_v2_ident_used_in_src :: proc(src, ident: string) -> bool {
	if ident == "" || src == "" do return false
	is_id :: #force_inline proc(c: byte) -> bool {
		return (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '_'
	}
	i := 0
	for i + len(ident) <= len(src) {
		if src[i:i + len(ident)] == ident {
			prev_ok := i == 0 || (!is_id(src[i - 1]) && src[i - 1] != '.')
			next_ok := (i + len(ident) == len(src)) || !is_id(src[i + len(ident)])
			if prev_ok && next_ok do return true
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
		if rname == "" || rname == "unnamed" {
			fmt.sbprintf(&b, " -> %s", rtype)
		} else {
			fmt.sbprintf(&b, " -> (%s: %s)", rname, rtype)
		}
	} else if len(ret_pins) > 1 {
		strings.write_string(&b, " -> (")
		for rp, ri in ret_pins {
			if ri > 0 do strings.write_string(&b, ", ")
			fmt.sbprintf(&b, "%s: %s", sanitize_odin_ident(rp.name, context.temp_allocator), _pin_odin_type_in_graph(g, rp, context.temp_allocator))
		}
		strings.write_byte(&b, ')')
	}

	strings.write_string(&b, " {\n")
	for ln in strings.split_lines(n.odin_body, context.temp_allocator) {
		tr := strings.trim_suffix(ln, "\r")
		if len(strings.trim_space(tr)) > 0 {
			fmt.sbprintf(&b, "\t%s\n", tr)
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
_v2_build_event_decls :: proc(g: ^engine.Visual_Graph, kind: engine.VG_Node_Kind, ev_tag, proc_nm, state_sym: string, start_pin: int, pref: string, out: ^[dynamic]_V2_Named_Decl) {
	for &n in g.nodes {
		if n.kind != kind || !n.enabled do continue
		base_pnm := proc_nm != "" ? proc_nm : sanitize_odin_ident(n.hot_proc_target != "" ? n.hot_proc_target : n.title, context.temp_allocator)
		pnm := (pref != "" && proc_nm != "") ? fmt.tprintf("%s_%s", pref, base_pnm) : base_pnm

		body_b := strings.builder_make(0, 256, context.temp_allocator)
		first_uid := 0
		for w in g.wires do if w.from_uid == n.uid && w.from_pin == start_pin { first_uid = w.to_uid; break }
		vis := make(map[int]bool, 16, context.temp_allocator)
		_v2_emit_clean_exec_chain(&body_b, g, first_uid, "\t", &vis, 0)
		body_str := strings.to_string(body_b)

		sig_b := strings.builder_make(0, 96, context.temp_allocator)
		add_arg :: proc(sb: ^strings.Builder, arg: string) {
			if strings.builder_len(sb^) > 0 do strings.write_string(sb, ", ")
			strings.write_string(sb, arg)
		}
		if len(g.variables) > 0 {
			add_arg(&sig_b, fmt.tprintf("st: ^%s", state_sym))
		}
		if _v2_ident_used_in_src(body_str, "self") {
			add_arg(&sig_b, "self: hot.Hot_Entity")
		}
		if kind == .Event_Tick || _v2_ident_used_in_src(body_str, "dt") {
			add_arg(&sig_b, "dt: f32")
		}
		if kind == .Custom_Proc_Entry {
			if _v2_ident_used_in_src(body_str, "payload")    do add_arg(&sig_b, "payload: f32")
			if _v2_ident_used_in_src(body_str, "input_vec2") do add_arg(&sig_b, "input_vec2: [2]f32")
			if _v2_ident_used_in_src(body_str, "pressed")    do add_arg(&sig_b, "pressed: bool")
		}

		decl_s := fmt.tprintf("@(event = %q)\n%s :: proc(%s) {{\n%s}}", ev_tag, pnm, strings.to_string(sig_b), body_str)
		append(out, _V2_Named_Decl{root_uid = n.uid, name = pnm, code = decl_s})
		if kind != .Custom_Proc_Entry do break
	}
}

@(private = "file")
_struct_field_odin_type :: proc(g: ^engine.Visual_Graph, f: engine.VG_Struct_Field, allocator := context.temp_allocator) -> string {
	v := engine.VG_Var_Decl{
		pin_type         = f.pin_type,
		custom_type_name = f.custom_type,
		is_array         = f.container_kind != .Single,
		container_kind   = f.container_kind,
		array_count      = int(f.fixed_len),
	}
	return engine.vg_var_odin_type_ex(g, v, allocator)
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
	state_sym  := clean_pref != "" ? fmt.tprintf("%s_State", clean_pref) : "State"
	if strings.trim_space(existing_odin) != "" && strings.contains(existing_odin, "State :: struct") {
		state_sym = "State"
	}

	ev_decls := make([dynamic]_V2_Named_Decl, 0, 8, context.temp_allocator)
	_v2_build_event_decls(g, .Event_Init,        "init",    "on_init",    state_sym, 0, clean_pref, &ev_decls)
	_v2_build_event_decls(g, .Event_Tick,        "tick",    "on_tick",    state_sym, 0, clean_pref, &ev_decls)
	_v2_build_event_decls(g, .Event_Destroy,     "destroy", "on_destroy", state_sym, 0, clean_pref, &ev_decls)
	_v2_build_event_decls(g, .Event_On_Trigger,  "trigger", "on_trigger", state_sym, 0, clean_pref, &ev_decls)
	_v2_build_event_decls(g, .Custom_Proc_Entry, "custom",  "",           state_sym, 1, clean_pref, &ev_decls)

	_V2_Import_Spec :: struct {
		alias: string,
		path:  string,
	}
	collect_needed_imports :: proc(g: ^engine.Visual_Graph, body_src: string, alloc := context.temp_allocator) -> []_V2_Import_Spec {
		out := make([dynamic]_V2_Import_Spec, 0, 8, alloc)
		seen_paths := make(map[string]bool, 8, context.temp_allocator)
		add_imp :: proc(out: ^[dynamic]_V2_Import_Spec, seen: ^map[string]bool, alias, path: string) {
			if path == "" || seen[path] do return
			seen[path] = true
			append(out, _V2_Import_Spec{alias = alias, path = path})
		}
		if _v2_ident_used_in_src(body_src, "math") {
			add_imp(&out, &seen_paths, "math", "core:math")
		}
		if _v2_ident_used_in_src(body_src, "linalg") {
			add_imp(&out, &seen_paths, "linalg", "core:math/linalg")
		}
		if _v2_ident_used_in_src(body_src, "hot") {
			add_imp(&out, &seen_paths, "hot", "haati:engine/hot_api")
		}
		for n in g.nodes {
			if !n.enabled || n.kind != .Call_Proc || n.call_import_path == "" do continue
			if n.call_import_alias == "" || _v2_ident_used_in_src(body_src, n.call_import_alias) {
				add_imp(&out, &seen_paths, n.call_import_alias, n.call_import_path)
			}
		}
		return out[:]
	}
	format_import_line :: proc(spec: _V2_Import_Spec, alloc := context.temp_allocator) -> string {
		clean_p := spec.path
		if col := strings.index_byte(clean_p, ':'); col >= 0 && col + 1 < len(clean_p) {
			clean_p = clean_p[col + 1:]
		}
		pkg_base := filepath.base(clean_p)
		if spec.alias == "" || spec.alias == pkg_base {
			return fmt.aprintf("import %q\n", spec.path, allocator = alloc)
		}
		return fmt.aprintf("import %s %q\n", spec.alias, spec.path, allocator = alloc)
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
			fmt.sbprintf(&eb, "%s :: enum u8 {{\n", enm)
			for v, vi in ed.variants do fmt.sbprintf(&eb, "\t%s = %d,\n", sanitize_odin_ident(v, context.temp_allocator), vi)
			strings.write_string(&eb, "}")
			cur, _ = engine.vg_patch_odin_decl_non_destructive(cur, enm, strings.to_string(eb), context.temp_allocator)
			any_decl_patched = true
		}
		for sd in g.structs {
			if sd.name == "" do continue
			if sd.code_authored && engine.vg_hash_struct_decl(sd) == sd.lifted_hash do continue
			if sd.has_rich_odin_syntax do continue
			snm := sanitize_odin_ident(sd.name, context.temp_allocator)
			sb := strings.builder_make(0, 160, context.temp_allocator)
			fmt.sbprintf(&sb, "%s :: struct {{\n", snm)
			if sd.using_parent_name != "" {
				fmt.sbprintf(&sb, "\tusing _base: %s,\n", sanitize_odin_ident(sd.using_parent_name, context.temp_allocator))
			}
			for f in sd.fields {
				ft := _struct_field_odin_type(g, f, context.temp_allocator)
				fmt.sbprintf(&sb, "\t%s: %s,\n", sanitize_odin_ident(f.name, context.temp_allocator), ft)
			}
			strings.write_string(&sb, "}")
			cur, _ = engine.vg_patch_odin_decl_non_destructive(cur, snm, strings.to_string(sb), context.temp_allocator)
			any_decl_patched = true
		}
		state_dirty := !(g.code_authored_source && engine.vg_hash_variables(g.variables[:]) == g.lifted_state_hash)
		if state_dirty && (len(g.variables) > 0 || strings.contains(cur, fmt.tprintf("%s :: struct", state_sym))) {
			st_decl := _v2_emit_state_struct_decl(g, state_sym, context.temp_allocator)
			cur, _ = engine.vg_patch_odin_decl_non_destructive(cur, state_sym, st_decl, context.temp_allocator)
			any_decl_patched = true
		}
		for &n in g.nodes {
			if n.kind != .Odin_Function_Node || !n.enabled || engine.vg_is_inline_odin_stmt_node(&n) do continue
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
		for ev in ev_decls {
			if ev_root := engine.vg_find_node(g, ev.root_uid); ev_root != nil && ev_root.code_authored && engine.vg_hash_event_chain(g, ev_root.uid) == ev_root.lifted_hash {
				continue
			}
			cur, _ = engine.vg_patch_odin_decl_non_destructive(cur, ev.name, ev.code, context.temp_allocator)
			any_decl_patched = true
		}
		if !any_decl_patched {
			return strings.clone(existing_odin, allocator)
		}
		// Inject any missing imports introduced by patched declarations without disturbing user imports.
		req_imps := collect_needed_imports(g, cur, context.temp_allocator)
		missing_imp_b := strings.builder_make(0, 128, context.temp_allocator)
		for imp in req_imps {
			if !strings.contains(cur, fmt.tprintf("%q", imp.path)) {
				strings.write_string(&missing_imp_b, format_import_line(imp, context.temp_allocator))
			}
		}
		if strings.builder_len(missing_imp_b) > 0 {
			if pkg_nl := strings.index_byte(cur, '\n'); pkg_nl >= 0 {
				cur = strings.concatenate({cur[:pkg_nl + 1], "\n", strings.to_string(missing_imp_b), cur[pkg_nl + 1:]}, context.temp_allocator)
			}
		}
		return strings.clone(cur, allocator)
	}

	// Build body declarations first so only genuinely referenced packages are imported!
	body_b := strings.builder_make(0, 1024, context.temp_allocator)

	// 1. User Enums & Structs
	for ed in g.enums {
		if ed.name == "" do continue
		fmt.sbprintf(&body_b, "%s :: enum u8 {{\n", sanitize_odin_ident(ed.name, context.temp_allocator))
		for v, vi in ed.variants do fmt.sbprintf(&body_b, "\t%s = %d,\n", sanitize_odin_ident(v, context.temp_allocator), vi)
		strings.write_string(&body_b, "}\n\n")
	}
	for sd in g.structs {
		if sd.name == "" do continue
		fmt.sbprintf(&body_b, "%s :: struct {{\n", sanitize_odin_ident(sd.name, context.temp_allocator))
		if sd.using_parent_name != "" {
			fmt.sbprintf(&body_b, "\tusing _base: %s,\n", sanitize_odin_ident(sd.using_parent_name, context.temp_allocator))
		}
		for f in sd.fields {
			ft := _struct_field_odin_type(g, f, context.temp_allocator)
			fmt.sbprintf(&body_b, "\t%s: %s,\n", sanitize_odin_ident(f.name, context.temp_allocator), ft)
		}
		strings.write_string(&body_b, "}\n\n")
	}

	// 2. Clean `State` struct (always emitted so IDE users can edit fields immediately)
	strings.write_string(&body_b, _v2_emit_state_struct_decl(g, state_sym, context.temp_allocator))
	strings.write_string(&body_b, "\n\n")

	// 3. Clean `@(pure)` / `@(node)` Odin procs
	for &n in g.nodes {
		if n.kind != .Odin_Function_Node || !n.enabled || engine.vg_is_inline_odin_stmt_node(&n) do continue
		strings.write_string(&body_b, _v2_emit_odin_fn_node_decl(g, &n, state_sym, context.temp_allocator))
		strings.write_string(&body_b, "\n\n")
	}

	// 4. Clean `@(event = "...")` procs synced with visual node chains
	for ev in ev_decls {
		strings.write_string(&body_b, ev.code)
		strings.write_string(&body_b, "\n\n")
	}

	body_str := strings.to_string(body_b)
	req_imps := collect_needed_imports(g, body_str, context.temp_allocator)

	b := strings.builder_make(0, len(body_str) + 256, allocator)
	fmt.sbprintf(&b, "package %s\n\n", resolved_pkg)
	for imp in req_imps {
		strings.write_string(&b, format_import_line(imp, context.temp_allocator))
	}
	if len(req_imps) > 0 do strings.write_byte(&b, '\n')
	strings.write_string(&b, body_str)
	return strings.to_string(b)
}

// Synthesizes the hidden C-ABI cartridge shim (`builds/hot_cartridge_src/<name>_abi_gen.odin`)
// backed by a single contiguous per-entity `^State` blob (`hot.get_state_blob`), kept strictly
// outside the user's clean `.odin` source file.
transpile_graph_to_hidden_abi :: proc(
	g: ^engine.Visual_Graph,
	allocator := context.allocator,
) -> (abi_source: string, main_proc_name: string) {
	if g == nil do return "", ""
	clean_name := sanitize_odin_ident(g.name != "" ? g.name : "custom_graph", context.temp_allocator)
	z2, main_p := transpile_graph_zone2(g, "", context.temp_allocator)

	// Prepend contiguous single-blob `^State` helper comment/accessor for V2 native ABI
	state_struct := fmt.tprintf("%s_Blueprint_State", clean_name)
	layout_h := engine.vg_compute_graph_vm_hash(g)
	sb := strings.builder_make(0, len(z2) + 512, allocator)
	strings.write_string(&sb, "#+feature using-stmt\npackage hot_scripts\n\n")
	fmt.sbprintf(&sb, "// HIDDEN GENERATED C-ABI CARTRIDGE SHIM (%s) — DO NOT EDIT BY HAND\n", clean_name)
	fmt.sbprintf(&sb, "// User code lives cleanly in `%s.odin`; layout lives in `%s.bodin`.\n\n", clean_name, clean_name)
	strings.write_string(&sb, z2)
	fmt.sbprintf(&sb,
		"\n// V2 Single-Blob Direct State Accessor (zero per-field var_blob_ptr overhead):\n_acquire_%s_state_blob :: #force_inline proc(api: ^hot.Engine_Hot_API, self: hot.Hot_Entity) -> ^%s {{\n\treturn (^%s)(hot.get_state_blob(api, self, \"__bp_state_v2\", i32(size_of(%s)), 0x%016x))\n}}\n",
		clean_name, state_struct, state_struct, state_struct, layout_h,
	)
	return strings.to_string(sb), strings.clone(main_p, allocator)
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
		if werr := os.write_entire_file(sib_odin, transmute([]u8)target_odin); werr != nil {
			return "", false
		}
		cs.reload_file_tab_from_disk(sib_odin)

		prev_snap := engine.vg_clone_graph(g)
		defer engine.vg_destroy_graph(&prev_snap)
		if _, lift_ok := engine.vg_lift_odin_source_to_graph(g, target_odin, g.name, context.temp_allocator); lift_ok {
			_, _ = engine.vg_transfer_graph_layout_preserving_renames(g, &prev_snap)
		}
	}

	engine.vg_save_local_layout_cache_async(sib_odin, g, pan, zoom, wire_style)
	engine.visual_script_invalidate_cached_graph(odin_rel_or_abs_path)
	return strings.clone(sib_odin, context.temp_allocator), true
}
