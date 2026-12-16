package engine

// Fault-tolerant recursive plain `.odin` AST lifter -> `Visual_Graph`.

import "core:fmt"
import "core:mem"
import "core:odin/ast"
import "core:odin/parser"
import "core:odin/tokenizer"
import "core:strconv"
import "core:strings"
import "haati:engine/core"
import hot "hot_api"

// =============================================================================
// Fault-Tolerant Recursive Plain `.odin` AST Lifter -> `Visual_Graph`
// =============================================================================

VG_Lift_Diagnostic :: struct {
	line:    int,
	col:     int,
	message: string,
}

@(private = "package")
_silent_b2_parse_err :: proc(_pos: tokenizer.Pos, _fmt: string, _args: ..any) {}

@(private = "file")
_Lifted_Bounded_Helper :: struct {
	elem_pt:   hot.Hot_Pin_Type,
	elem_cust: string,
	cap:       i32,
}

@(private = "file")
_is_primary_state_type :: #force_inline proc(g: ^Visual_Graph, cust: string) -> bool {
	if cust == "" do return false
	if g != nil && g.primary_state_name != "" do return cust == g.primary_state_name
	return cust == "State" || strings.has_suffix(cust, "_Blueprint_State")
}

@(private = "file")
_unquote_odin_string_lit :: proc(raw: string, allocator := context.temp_allocator) -> (val: string, ok: bool) {
	if len(raw) < 2 do return "", false
	if raw[0] == '`' && raw[len(raw) - 1] == '`' {
		return strings.clone(raw[1 : len(raw) - 1], allocator), true
	}
	if raw[0] == '"' && raw[len(raw) - 1] == '"' {
		u, allocated, err_u := strconv.unquote_string(raw, allocator)
		if err_u == nil {
			return allocated ? u : strings.clone(u, allocator), true
		}
		return strings.clone(raw[1 : len(raw) - 1], allocator), true
	}
	return "", false
}

@(private = "package")
_odin_type_expr_to_pin :: proc(expr: ^ast.Expr, src: string, g: ^Visual_Graph, bounded_helpers: map[string]_Lifted_Bounded_Helper = nil) -> (pt: hot.Hot_Pin_Type, ck: VG_Container_Kind, custom: string, is_ref: bool, fixed_len: i32) {
	if expr == nil do return .Float, .Single, "", false, 0
	#partial switch e in expr.derived_expr {
	case ^ast.Pointer_Type:
		p2, c2, cu2, ref2, fl2 := _odin_type_expr_to_pin(e.elem, src, g, bounded_helpers)
		if !ref2 {
			return p2, c2, cu2, true, fl2
		}
		// Multi-level pointer (`^^T`): preserve exact raw source type below.
	case ^ast.Array_Type:
		p2, ck2, cu2, ref2, _ := _odin_type_expr_to_pin(e.elem, src, g, bounded_helpers)
		if !ref2 {
			if e.len == nil {
				if ck2 == .Single {
					return p2, .Slice, cu2, false, 0
				}
				// Multi-dimensional slices like `[][]f32`: preserve exact raw Odin type below!
			} else if bl, ok_l := e.len.derived_expr.(^ast.Basic_Lit); ok_l && bl.tok.kind == .Integer {
				if p2 == .U8 && ck2 == .Single && bl.tok.text == "3" {
					return .Vec3, .Single, "[3]u8", false, 0
				}
				if p2 == .Float && ck2 == .Single {
					if bl.tok.text == "2" do return .Vec2, .Single, "", false, 0
					if bl.tok.text == "3" do return .Vec3, .Single, "", false, 0
					if bl.tok.text == "4" do return .Vec4, .Single, "", false, 0
				}
				if ck2 == .Single {
					if flen, ok_len := strconv.parse_int(bl.tok.text); ok_len && flen > 0 {
						return p2, .Fixed_Array, cu2, false, i32(flen)
					}
				}
			}
			// Symbolic fixed array lengths (`[MAX_SLOTS]f32`) or nested arrays (`[2][3]i32`): preserve exact raw Odin type below!
		}
	case ^ast.Dynamic_Array_Type:
		p2, ck2, cu2, ref2, _ := _odin_type_expr_to_pin(e.elem, src, g, bounded_helpers)
		if ck2 == .Single && !ref2 {
			return p2, .Dynamic_Array, cu2, false, 0
		}
		// Nested dynamic arrays (`[dynamic][3]i32`, `[dynamic]^T`): preserve exact raw Odin type below!
	case ^ast.Bit_Set_Type:
		elem_nm := e.elem != nil ? strings.trim_space(_slice_ast_text(src, e.elem.pos.offset, e.elem.end.offset)) : ""
		backing_s := e.underlying != nil ? strings.trim_space(_slice_ast_text(src, e.underlying.pos.offset, e.underlying.end.offset)) : ""
		if g != nil && elem_nm != "" {
			for ed in g.enums {
				if ed.name == elem_nm && ed.has_bitset && ed.bitset_name != "" {
					ed_bak := ed.bitset_backing_type != "" ? ed.bitset_backing_type : "u8"
					if backing_s == "" || backing_s == ed_bak {
						return .BitSet_U8, .Single, ed.bitset_name, false, 0
					}
				}
			}
		}
		s_off := clamp(expr.pos.offset, 0, len(src))
		e_off := clamp(expr.end.offset, s_off, len(src))
		raw_bs := strings.trim_space(src[s_off:e_off])
		return .BitSet_U8, .Single, raw_bs != "" ? raw_bs : elem_nm, false, 0
	case ^ast.Ident:
		switch e.name {
		case "f32":     return .Float, .Single, "", false, 0
		case "f64":     return .F64, .Single, "", false, 0
		case "i32":     return .Int, .Single, "", false, 0
		case "int":     return .Int64, .Single, "int", false, 0
		case "i64":     return .Int64, .Single, "", false, 0
		case "u8":      return .U8, .Single, "", false, 0
		case "i8":      return .I8, .Single, "", false, 0
		case "u16":     return .U16, .Single, "", false, 0
		case "i16":     return .I16, .Single, "", false, 0
		case "u32":     return .U32, .Single, "", false, 0
		case "u64":     return .U64, .Single, "", false, 0
		case "bool":    return .Bool, .Single, "", false, 0
		case "string":  return .String, .Single, "string", false, 0
		case "cstring": return .String, .Single, "", false, 0
		case "rawptr":  return .Raw_Ptr, .Single, "", false, 0
		}
		if g != nil {
			for ed in g.enums {
				if ed.has_bitset && ed.bitset_name == e.name {
					return .BitSet_U8, .Single, e.name, false, 0
				}
			}
			if vg_find_enum_decl(g, e.name) != nil {
				return .Enum_U8, .Single, e.name, false, 0
			}
		}
		if bounded_helpers != nil {
			if bh, has_bh := bounded_helpers[e.name]; has_bh {
				return bh.elem_pt, .Bounded_Array, bh.elem_cust, false, bh.cap
			}
		}
		return .Struct_Val, .Single, e.name, false, 0
	case ^ast.Selector_Expr:
		if e.field != nil {
			switch e.field.name {
			case "Hot_Entity":       return .Entity, .Single, "", false, 0
			case "Hot_Gameplay_Tag": return .Gameplay_Tag, .Single, "", false, 0
			case "Hot_Delegate":     return .Delegate, .Single, "", false, 0
			}
		}
	}
	// Fallback to exact raw source slice
	s_off := clamp(expr.pos.offset, 0, len(src))
	e_off := clamp(expr.end.offset, s_off, len(src))
	raw_t := strings.trim_space(src[s_off:e_off])
	return .Struct_Val, .Single, raw_t, false, 0
}

// Encodes fixed/bounded container capacities onto `VG_Pin_Def.custom_type_name` (`[N]T` / `[<=N]T`)
// so transpilation preserves exact proc parameter & return capacities instead of defaulting to 8.
@(private = "file")
_b2_encode_pin_container_custom :: proc(
	g:    ^Visual_Graph,
	pt:   hot.Hot_Pin_Type,
	ck:   VG_Container_Kind,
	cust: string,
	flen: i32,
) -> string {
	if ck == .Bounded_Array && flen > 0 {
		return fmt.tprintf("[<=%d]%s", flen, cust)
	}
	if ck == .Fixed_Array && flen > 0 {
		elem_t := vg_var_odin_type_ex(g, VG_Var_Decl{
			pin_type         = pt,
			container_kind   = .Single,
			custom_type_name = cust,
		}, context.temp_allocator)
		return fmt.tprintf("[%d]%s", flen, elem_t)
	}
	return cust
}

@(private = "package")
_extract_decl_attr :: proc(attrs: []^ast.Attribute, src: string) -> (is_node, is_pure: bool, event_kind: string) {
	for a in attrs {
		if a == nil do continue
		for el in a.elems {
			if el == nil do continue
			if id, ok_id := el.derived_expr.(^ast.Ident); ok_id {
				if id.name == "node" || id.name == "bp_node" do is_node = true
				if id.name == "pure" do is_pure = true
				if id.name == "bp_tunnel" do event_kind = "tunnel"
				if id.name == "rig_eval" do event_kind = "rig_eval"
			} else if fv, ok_fv := el.derived_expr.(^ast.Field_Value); ok_fv {
				if kid, ok_k := fv.field.derived_expr.(^ast.Ident); ok_k && kid.name == "event" {
					if bl, ok_b := fv.value.derived_expr.(^ast.Basic_Lit); ok_b {
						event_kind = strings.trim(bl.tok.text, "\"")
					}
				} else if kid, ok_kr := fv.field.derived_expr.(^ast.Ident); ok_kr && kid.name == "rig_eval" {
					if bl, ok_b := fv.value.derived_expr.(^ast.Basic_Lit); ok_b {
						event_kind = strings.concatenate({"rig_eval:", strings.trim(bl.tok.text, "\"")}, context.temp_allocator)
					}
				}
			} else {
				s_off := clamp(el.pos.offset, 0, len(src))
				e_off := clamp(el.end.offset, s_off, len(src))
				txt := strings.trim_space(src[s_off:e_off])
				if txt == "pure" do is_pure = true
				if txt == "node" do is_node = true
			}
		}
	}
	return
}

@(private = "file")
_extract_struct_tag_value :: proc(tag_text: string, key: string) -> (val: string, ok: bool) {
	if tag_text == "" do return "", false
	clean := tag_text
	if len(clean) >= 2 && clean[0] == '`' && clean[len(clean) - 1] == '`' {
		clean = clean[1 : len(clean) - 1]
	} else if len(clean) >= 2 && clean[0] == '"' && clean[len(clean) - 1] == '"' {
		// Double-quoted Odin struct tag (`"default:\"foo\""`): unescape `\"` and `\\` first.
		inner := clean[1 : len(clean) - 1]
		sb := strings.builder_make(0, len(inner), context.temp_allocator)
		for i := 0; i < len(inner); i += 1 {
			if inner[i] == '\\' && i + 1 < len(inner) {
				i += 1
				switch inner[i] {
				case 'n':  strings.write_byte(&sb, '\n')
				case 't':  strings.write_byte(&sb, '\t')
				case '"':  strings.write_byte(&sb, '"')
				case '\\': strings.write_byte(&sb, '\\')
				case:      strings.write_byte(&sb, inner[i])
				}
			} else {
				strings.write_byte(&sb, inner[i])
			}
		}
		clean = strings.to_string(sb)
	}
	needle := strings.concatenate({key, ":\""}, context.temp_allocator)
	idx := strings.index(clean, needle)
	if idx < 0 do return "", false
	rest := clean[idx + len(needle):]
	sb2 := strings.builder_make(0, len(rest), context.temp_allocator)
	for i := 0; i < len(rest); i += 1 {
		if rest[i] == '\\' && i + 1 < len(rest) {
			i += 1
			strings.write_byte(&sb2, rest[i])
			continue
		}
		if rest[i] == '"' {
			return strings.to_string(sb2), true
		}
		strings.write_byte(&sb2, rest[i])
	}
	return "", false
}

@(private = "file")
_slice_ast_text :: #force_inline proc(src: string, start_off, end_off: int) -> string {
	s := clamp(start_off, 0, len(src))
	e := clamp(end_off, s, len(src))
	return strings.trim_space(src[s:e])
}

// True when `n` represents an inline raw Odin statement block lifted from inside an `@(event = ...)`
// body (emitted inline in V2 `.odin` rather than extracted into a separate top-level `@(node)` proc).
vg_is_inline_odin_stmt_node :: proc(n: ^VG_Node) -> bool {
	if n == nil || n.kind != .Odin_Function_Node do return false
	if !strings.has_prefix(n.title, "Odin_Stmt_") do return false
	if len(n.inputs) != 1 || n.inputs[0].pin_type != .Exec do return false
	if len(n.outputs) != 1 || n.outputs[0].pin_type != .Exec do return false
	return true
}

@(private = "file")
_extract_rig_target_name_file :: proc(e: ^ast.Expr, src: string) -> string {
	if e == nil do return "Pelvis"
	val := e
	if fv, is_fv := e.derived_expr.(^ast.Field_Value); is_fv && fv.value != nil {
		val = fv.value
	}
	#partial switch v in val.derived_expr {
	case ^ast.Implicit_Selector_Expr:
		if v.field != nil && v.field.name != "" do return v.field.name
	case ^ast.Selector_Expr:
		if v.field != nil && v.field.name != "" do return v.field.name
	}
	raw := strings.trim_space(_slice_ast_text(src, val.pos.offset, val.end.offset))
	if len(raw) >= 2 && raw[0] == '"' && raw[len(raw) - 1] == '"' {
		return raw[1 : len(raw) - 1]
	}
	return "Pelvis"
}

@(private = "file")
_try_lift_pure_motion_call :: proc(
	g:          ^Visual_Graph,
	expr:       ^ast.Expr,
	src:        string,
	owner_proc: string,
) -> (uid: int, out_pin: int, fallback_expr: ^ast.Expr, ok: bool) {
	if g == nil || expr == nil do return 0, 0, nil, false
	call_e, ok_mc := expr.derived_expr.(^ast.Call_Expr)
	if !ok_mc || call_e.expr == nil do return 0, 0, nil, false
	sel_m, ok_sm := call_e.expr.derived_expr.(^ast.Selector_Expr)
	if !ok_sm || sel_m.field == nil do return 0, 0, nil, false
	pkg_id, ok_pk := sel_m.expr.derived_expr.(^ast.Ident)
	if !ok_pk || pkg_id.name != "motion" do return 0, 0, nil, false

	fn_m := sel_m.field.name
	switch fn_m {
	case "rig_get_control_pos", "rig_get_control_rot", "rig_get_control_scalar":
		tgt_str := len(call_e.args) >= 2 ? _extract_rig_target_name_file(call_e.args[1], src) : "Pelvis"
		rg_uid := vg_add_node(g, .Rig_Get_Control, {}, tgt_str)
		if rgn := vg_find_node(g, rg_uid); rgn != nil && owner_proc != "" {
			rgn.owner_proc = strings.clone(owner_proc)
		}
		out_p := 0
		if fn_m == "rig_get_control_rot" do out_p = 1
		else if fn_m == "rig_get_control_scalar" do out_p = 2
		return rg_uid, out_p, nil, true
	case "rig_eval_get_param":
		// Require a literal string param name (unwrapping named `param = "..."` args);
		// dynamic param variables must stay verbatim Odin instead of silently becoming `"move_speed"`.
		if len(call_e.args) < 2 || call_e.args[1] == nil do return 0, 0, nil, false
		p_arg := call_e.args[1]
		if fv_p, is_fv := p_arg.derived_expr.(^ast.Field_Value); is_fv && fv_p.value != nil {
			p_arg = fv_p.value
		}
		raw_p := strings.trim_space(_slice_ast_text(src, p_arg.pos.offset, p_arg.end.offset))
		if len(raw_p) < 2 || raw_p[0] != '"' || raw_p[len(raw_p) - 1] != '"' {
			return 0, 0, nil, false
		}
		pnm := raw_p[1 : len(raw_p) - 1]
		gp_uid := vg_add_node(g, .Rig_Get_Blend_Param, {}, pnm)
		if gpn := vg_find_node(g, gp_uid); gpn != nil {
			if owner_proc != "" do gpn.owner_proc = strings.clone(owner_proc)
			if len(call_e.args) >= 3 && call_e.args[2] != nil && len(gpn.inputs) > 1 {
				fb_arg := call_e.args[2]
				if fv_a, is_fv := fb_arg.derived_expr.(^ast.Field_Value); is_fv && fv_a.value != nil {
					fb_arg = fv_a.value
				}
				// Unwrap scalar type casts (`f32(2.5)`, `f32(st.Base)`) emitted by the transpiler.
				if fc, is_fc := fb_arg.derived_expr.(^ast.Call_Expr); is_fc && len(fc.args) == 1 {
					if fi, is_fi := fc.expr.derived_expr.(^ast.Ident); is_fi && (fi.name == "f32" || fi.name == "f64") {
						fb_arg = fc.args[0]
					}
				}
				raw_fb := strings.trim_space(_slice_ast_text(src, fb_arg.pos.offset, fb_arg.end.offset))
				if fv, fok := strconv.parse_f32(raw_fb); fok {
					gpn.inputs[1].default_f32 = fv
				} else {
					return gp_uid, 0, fb_arg, true
				}
			}
		}
		return gp_uid, 0, nil, true
	}
	return 0, 0, nil, false
}

@(private = "file")
_try_lift_hot_call_expr :: proc(
	g:                  ^Visual_Graph,
	call:               ^ast.Call_Expr,
	src:                string,
	hot_alias:          string,
	import_aliases:     map[string]string,
	custom_event_names: map[string]^ast.Proc_Lit,
	owner_proc:         string,
	state_param:        string,
	cur_uid:            int,
	cur_pin:            int,
	local_vars:         ^map[string]bool = nil,
	bounded_helpers:    map[string]_Lifted_Bounded_Helper = nil,
) -> (next_uid: int, next_pin: int, lifted: bool) {
	if call == nil || call.expr == nil do return cur_uid, cur_pin, false

	cal_pkg := ""
	cal_fn  := ""
	if sel, ok_s := call.expr.derived_expr.(^ast.Selector_Expr); ok_s && sel.field != nil {
		cal_fn = sel.field.name
		if pid, ok_p := sel.expr.derived_expr.(^ast.Ident); ok_p {
			cal_pkg = pid.name
		}
	} else if id, ok_i := call.expr.derived_expr.(^ast.Ident); ok_i {
		cal_fn = id.name
	}

	_unwrap_arg :: proc(e: ^ast.Expr, src: string) -> (name: string, val: ^ast.Expr) {
		if e == nil do return "", nil
		if fv, ok_fv := e.derived_expr.(^ast.Field_Value); ok_fv {
			nm := fv.field != nil ? _slice_ast_text(src, fv.field.pos.offset, fv.field.end.offset) : ""
			return nm, fv.value
		}
		return "", e
	}
	_find_call_arg :: proc(args: []^ast.Expr, pos_idx: int, named: string, src: string) -> ^ast.Expr {
		if named != "" {
			for a in args {
				nm, val := _unwrap_arg(a, src)
				if nm == named do return val
			}
		}
		if pos_idx >= 0 && pos_idx < len(args) {
			nm, val := _unwrap_arg(args[pos_idx], src)
			if nm == "" || nm == named do return val
		}
		return nil
	}
	_arg_text :: proc(e: ^ast.Expr, src: string) -> string {
		if e == nil do return ""
		_, val := _unwrap_arg(e, src)
		if val == nil do return ""
		return _slice_ast_text(src, val.pos.offset, val.end.offset)
	}
	_unquote_lit :: proc(e: ^ast.Expr, src: string) -> (val: string, ok: bool) {
		if e == nil do return "", false
		_, inner := _unwrap_arg(e, src)
		if inner == nil do return "", false
		raw := _slice_ast_text(src, inner.pos.offset, inner.end.offset)
		return _unquote_odin_string_lit(raw, context.temp_allocator)
	}
	_parse_trigger_edge :: proc(e: ^ast.Expr, src: string) -> hot.Hot_Trigger_Edge {
		if e == nil do return .Pressed
		raw := strings.to_lower(_arg_text(e, src), context.temp_allocator)
		if strings.contains(raw, "released") do return .Released
		if strings.contains(raw, "both")     do return .Both
		if strings.contains(raw, "held")     do return .Held
		return .Pressed
	}
	_parse_vec2_lit :: proc(e: ^ast.Expr, src: string) -> (out: [2]f32, ok: bool) {
		raw := _arg_text(e, src)
		lb := strings.index_byte(raw, '{')
		rb := strings.last_index_byte(raw, '}')
		if lb < 0 || rb <= lb do return {}, false
		parts := strings.split(raw[lb + 1 : rb], ",", context.temp_allocator)
		if len(parts) < 2 do return {}, false
		x, okx := strconv.parse_f32(strings.trim_space(parts[0]))
		y, oky := strconv.parse_f32(strings.trim_space(parts[1]))
		if !okx || !oky do return {}, false
		return {x, y}, true
	}
	_parse_vec3_lit :: proc(e: ^ast.Expr, src: string) -> (out: [3]f32, ok: bool) {
		raw := _arg_text(e, src)
		lb := strings.index_byte(raw, '{')
		rb := strings.last_index_byte(raw, '}')
		if lb < 0 || rb <= lb do return {}, false
		parts := strings.split(raw[lb + 1 : rb], ",", context.temp_allocator)
		if len(parts) < 3 do return {}, false
		x, okx := strconv.parse_f32(strings.trim_space(parts[0]))
		y, oky := strconv.parse_f32(strings.trim_space(parts[1]))
		z, okz := strconv.parse_f32(strings.trim_space(parts[2]))
		if !okx || !oky || !okz do return {}, false
		return {x, y, z}, true
	}
	_extract_rig_target_name :: proc(e: ^ast.Expr, src: string) -> string {
		if e == nil do return "Pelvis"
		_, val := _unwrap_arg(e, src)
		if val == nil do return "Pelvis"
		#partial switch v in val.derived_expr {
		case ^ast.Implicit_Selector_Expr:
			if v.field != nil && v.field.name != "" do return v.field.name
		case ^ast.Selector_Expr:
			if v.field != nil && v.field.name != "" do return v.field.name
		}
		if sv, ok_s := _unquote_lit(val, src); ok_s && sv != "" do return sv
		return "Pelvis"
	}

	_parse_vec4_lit :: proc(e: ^ast.Expr, src: string) -> (out: [4]f32, ok: bool) {
		raw := _arg_text(e, src)
		lb := strings.index_byte(raw, '{')
		rb := strings.last_index_byte(raw, '}')
		if lb < 0 || rb <= lb do return {}, false
		parts := strings.split(raw[lb + 1 : rb], ",", context.temp_allocator)
		if len(parts) < 4 do return {}, false
		r, okr := strconv.parse_f32(strings.trim_space(parts[0]))
		g2, okg := strconv.parse_f32(strings.trim_space(parts[1]))
		b2, okb := strconv.parse_f32(strings.trim_space(parts[2]))
		a2, oka := strconv.parse_f32(strings.trim_space(parts[3]))
		if !okr || !okg || !okb || !oka do return {}, false
		return {r, g2, b2, a2}, true
	}

	// Unified argument lifter: populates literal defaults when constant, OR preserves
	// state refs (`st.Color`, `st.Speed`), `self`, and arbitrary Odin expressions as
	// AnimGraph-style inline `bound_expr` bindings so ZERO argument links are ever lost on compile!
	_lift_expr_to_pin :: proc(
		g: ^Visual_Graph,
		dst_uid: int,
		pin_idx: int,
		arg_expr: ^ast.Expr,
		src: string,
		state_param: string,
		local_vars: ^map[string]bool = nil,
		adopt_state_type := false,
	) {
		dst_node := vg_find_node(g, dst_uid)
		if dst_node == nil || arg_expr == nil || pin_idx < 0 || pin_idx >= len(dst_node.inputs) do return
		_, val := _unwrap_arg(arg_expr, src)
		if val == nil do return
		// Unwrap outer parens and trivial numeric/string casts (`f32(x)`, `i32(x)`, `f64(x)`, `cstring(x)`)
		unwrapped := val
		for unwrapped != nil {
			if pe, ok_p := unwrapped.derived_expr.(^ast.Paren_Expr); ok_p {
				unwrapped = pe.expr
				continue
			}
			if ce, ok_c := unwrapped.derived_expr.(^ast.Call_Expr); ok_c && len(ce.args) == 1 && ce.expr != nil {
				cname := _slice_ast_text(src, ce.expr.pos.offset, ce.expr.end.offset)
				if cname == "f32" || cname == "f64" || cname == "i32" || cname == "i64" || cname == "u32" || cname == "u64" || cname == "cstring" {
					unwrapped = ce.args[0]
					continue
				}
			}
			break
		}
		if unwrapped == nil do return
		raw_txt := strings.trim_space(_slice_ast_text(src, unwrapped.pos.offset, unwrapped.end.offset))
		if raw_txt == "" do return

		// 0. Lift pure `motion.rig_get_control_*` / `motion.rig_eval_get_param` expressions directly into `.Rig_Get_*` nodes!
		// Re-resolve `dst_node` by UID afterwards because `vg_add_node` inside `_try_lift_pure_motion_call` can reallocate `g.nodes`!
		owner_p_copy := strings.clone(dst_node.owner_proc, context.temp_allocator)
		if m_uid, m_out, fb_e, ok_m := _try_lift_pure_motion_call(g, unwrapped, src, owner_p_copy); ok_m {
			if fb_e != nil {
				if gpn := vg_find_node(g, m_uid); gpn != nil && len(gpn.inputs) > 1 {
					_lift_expr_to_pin(g, m_uid, 1, fb_e, src, state_param, local_vars)
				}
			}
			if dst_ref := vg_find_node(g, dst_uid); dst_ref != nil && pin_idx < len(dst_ref.inputs) {
				vg_pin_set_bound_expr(&dst_ref.inputs[pin_idx], "")
			}
			append(&g.wires, VG_Wire{from_uid = m_uid, from_pin = m_out, to_uid = dst_uid, to_pin = pin_idx})
			return
		}
		dst_node = vg_find_node(g, dst_uid)
		if dst_node == nil || pin_idx >= len(dst_node.inputs) do return
		p := &dst_node.inputs[pin_idx]
		// 1. State field selector (`st.Color`, `state.Speed`) -> canonical inline binding `"st.<Field>"`
		if sel, ok_s := unwrapped.derived_expr.(^ast.Selector_Expr); ok_s && sel.expr != nil && sel.field != nil {
			if bid, ok_id := sel.expr.derived_expr.(^ast.Ident); ok_id {
				is_st := (state_param != "" && bid.name == state_param) || bid.name == "st" || bid.name == "state"
				if vi_st := is_st ? vg_find_var_index(g, sel.field.name) : -1; vi_st >= 0 {
					if adopt_state_type {
						sv := g.variables[vi_st]
						p.pin_type = sv.pin_type
						p.container_kind = vg_resolve_container_kind(sv)
						p.is_array = p.container_kind != .Single
						if sv.custom_type_name != "" {
							if p.custom_type_name != "" do delete(p.custom_type_name)
							p.custom_type_name = strings.clone(sv.custom_type_name)
						}
					}
					vg_pin_set_bound_expr(p, fmt.tprintf("st.%s", sel.field.name))
					return
				}
			}
		}
		// 1b. Enclosing Custom_Proc_Entry parameter identifier (`dmg`, `tag`, `hit_pos`) -> wire directly from entry output pin `2+`!
		// Never wire when shadowed by a local variable declaration in the enclosing block.
		if dst_node.owner_proc != "" {
			if pid, ok_pid := unwrapped.derived_expr.(^ast.Ident); ok_pid && !(local_vars != nil && local_vars^[pid.name]) {
				if entry := vg_find_custom_proc_node(g, dst_node.owner_proc); entry != nil {
					for oi in 2 ..< len(entry.outputs) {
						if entry.outputs[oi].name == pid.name {
							vg_pin_set_bound_expr(p, "")
							append(&g.wires, VG_Wire{from_uid = entry.uid, from_pin = oi, to_uid = dst_node.uid, to_pin = pin_idx})
							return
						}
					}
				}
			}
		}
		// 2. Direct entity self reference
		if p.pin_type == .Entity {
			if raw_txt == "self" || raw_txt == "hot.self()" {
				vg_pin_set_bound_expr(p, "")
				return
			}
			vg_pin_set_bound_expr(p, raw_txt)
			return
		}
		// 3. Literals matching pin type
		#partial switch p.pin_type {
		case .String, .Asset:
			if s_val, ok_str := _unquote_lit(unwrapped, src); ok_str {
				vg_pin_set_bound_expr(p, "")
				if p.default_str != "" do delete(p.default_str)
				p.default_str = strings.clone(s_val)
				return
			}
		case .Bool:
			if raw_txt == "true" || raw_txt == "false" {
				vg_pin_set_bound_expr(p, "")
				p.default_bool = (raw_txt == "true")
				return
			}
		case .Float:
			if fv, ok_f := strconv.parse_f32(raw_txt); ok_f {
				vg_pin_set_bound_expr(p, "")
				p.default_f32 = fv
				return
			}
		case .F64:
			if dv, ok_d := strconv.parse_f64(raw_txt); ok_d {
				vg_pin_set_bound_expr(p, "")
				p.default_f64 = dv
				return
			}
		case .Int:
			if iv, ok_i := strconv.parse_int(raw_txt); ok_i {
				vg_pin_set_bound_expr(p, "")
				p.default_int = i32(iv)
				return
			}
		case .Int64:
			if iv, ok_i := strconv.parse_i64(raw_txt); ok_i {
				vg_pin_set_bound_expr(p, "")
				p.default_i64 = iv
				return
			}
		case .U8, .U16, .U32, .U64:
			if uv, ok_u := strconv.parse_u64(raw_txt); ok_u {
				vg_pin_set_bound_expr(p, "")
				p.default_u64 = uv
				p.default_int = i32(uv)
				return
			}
		case .Vec2:
			if v2, ok_v2 := _parse_vec2_lit(unwrapped, src); ok_v2 {
				vg_pin_set_bound_expr(p, "")
				p.default_vec2 = v2
				return
			}
		case .Vec3:
			if v3, ok_v3 := _parse_vec3_lit(unwrapped, src); ok_v3 {
				vg_pin_set_bound_expr(p, "")
				if p.custom_type_name == "[3]u8" && (v3.x > 1.001 || v3.y > 1.001 || v3.z > 1.001) {
					p.default_vec3 = vg_rgb_u8_to_vec3(vg_vec3_to_rgb_u8(v3))
				} else {
					p.default_vec3 = v3
				}
				return
			}
		case .Vec4, .Quat:
			if v4, ok_v4 := _parse_vec4_lit(unwrapped, src); ok_v4 {
				vg_pin_set_bound_expr(p, "")
				p.default_vec4 = v4
				return
			}
		case .Enum_U8:
			ev_name := ""
			#partial switch ue in unwrapped.derived_expr {
			case ^ast.Implicit_Selector_Expr:
				if ue.field != nil do ev_name = ue.field.name
			case ^ast.Selector_Expr:
				if ue.field != nil do ev_name = ue.field.name
			}
			if ev_name != "" {
				if p.custom_type_name != "" {
					if ed := vg_find_enum_decl(g, p.custom_type_name); ed != nil {
						for vr, vi in ed.variants {
							if strings.equal_fold(vr, ev_name) {
								vg_pin_set_bound_expr(p, "")
								ev := vg_enum_variant_value(ed^, vi)
								p.default_u64 = transmute(u64)ev
								p.default_int = i32(ev)
								return
							}
						}
					}
				}
				if p.enum_variants != "" {
					vars := strings.split(p.enum_variants, ",", context.temp_allocator)
					for vr, vi in vars {
						if strings.equal_fold(strings.trim_space(vr), ev_name) {
							vg_pin_set_bound_expr(p, "")
							p.default_u64 = u64(vi)
							p.default_int = i32(vi)
							return
						}
					}
				}
			}
		}
		// 4. Any non-literal Odin expression (local var, expression, call) -> preserve verbatim in `bound_expr`!
		orig_txt := strings.trim_space(_slice_ast_text(src, val.pos.offset, val.end.offset))
		if orig_txt != "" {
			vg_pin_set_bound_expr(p, orig_txt)
		}
	}

	// Unqualified call to a Blueprint `@(event = "custom")` procedure (`On_Custom_Event(st)` / `On_Custom_Event(st, 42)`)
	if cal_pkg == "" && cal_fn != "" && (cal_fn in custom_event_names) {
		c_uid := vg_add_node(g, .Call_Blueprint_Proc, {}, cal_fn)
		if cn := vg_find_node(g, c_uid); cn != nil {
			if owner_proc != "" do cn.owner_proc = strings.clone(owner_proc)
			// Skip leading implicit `st` / `self` args and lift actual user parameter args into input pins 1+
			arg_off := 0
			for arg_off < len(call.args) {
				at := _arg_text(call.args[arg_off], src)
				if (state_param != "" && at == state_param) || at == "st" || at == "state" || at == "self" {
					arg_off += 1
					continue
				}
				break
			}
			// Forward-referenced custom event: synthesize typed input pins from its pre-scanned AST signature
			// BEFORE lifting call arguments so `on_init` calling `On_Damage(st, 25.0, pos)` preserves every arg!
			if len(cn.inputs) <= 1 {
				if pl_sig := custom_event_names[cal_fn]; pl_sig != nil && pl_sig.type != nil && pl_sig.type.params != nil {
					for pf in pl_sig.type.params.list {
						if pf == nil do continue
						pt, ck, cust, is_ref, _ := _odin_type_expr_to_pin(pf.type, src, g, bounded_helpers)
						if is_ref && _is_primary_state_type(g, cust) do continue
						for nm in pf.names {
							pid, ok_p := nm.derived_expr.(^ast.Ident)
							if !ok_p do continue
							if pid.name == "api" || pid.name == "self" || pid.name == "bp" || pid.name == "st" || pid.name == "state" do continue
							append(&cn.inputs, VG_Pin_Def{
								name             = strings.clone(pid.name),
								pin_type         = pt,
								pass_mode        = is_ref ? .By_Reference : .Copy_Value,
								container_kind   = ck,
								is_array         = ck != .Single,
								custom_type_name = _b2_clone_opt(cust),
							})
						}
					}
				}
			}
			pos_pi := 1
			for ai := arg_off; ai < len(call.args); ai += 1 {
				cn_cur := vg_find_node(g, c_uid)
				if cn_cur == nil do break
				anm, aexpr := _unwrap_arg(call.args[ai], src)
				if anm != "" {
					match_pi := -1
					for pi := 1; pi < len(cn_cur.inputs); pi += 1 {
						if cn_cur.inputs[pi].name == anm {
							match_pi = pi
							break
						}
					}
					if match_pi >= 0 {
						_lift_expr_to_pin(g, c_uid, match_pi, aexpr, src, state_param, local_vars)
					}
				} else {
					if pos_pi < len(cn_cur.inputs) {
						_lift_expr_to_pin(g, c_uid, pos_pi, call.args[ai], src, state_param, local_vars)
						pos_pi += 1
					}
				}
			}
		}
		append(&g.wires, VG_Wire{from_uid = cur_uid, from_pin = cur_pin, to_uid = c_uid, to_pin = 0})
		return c_uid, 0, true
	}

	// Unqualified call to a local top-level `Odin_Function_Node` in the same file (e.g. `cleanup_BoxCollider(comp)`):
	// lift as a first-class expandable local `.Call_Proc` node so recursive inline bubble expansion works seamlessly!
	if cal_pkg == "" && cal_fn != "" {
		if loc_fn := vg_find_local_proc_node(g, cal_fn); loc_fn != nil && loc_fn.kind == .Odin_Function_Node {
			loc_in_snap  := make([]VG_Pin_Def, len(loc_fn.inputs), context.temp_allocator)
			loc_out_snap := make([]VG_Pin_Def, len(loc_fn.outputs), context.temp_allocator)
			copy(loc_in_snap, loc_fn.inputs[:])
			copy(loc_out_snap, loc_fn.outputs[:])
			g.next_uid += 1
			c_uid := g.next_uid
			cn := VG_Node{
				uid               = c_uid,
				kind              = .Call_Proc,
				enabled           = true,
				is_pure           = false,
				title             = strings.clone(cal_fn),
				owner_proc        = owner_proc != "" ? strings.clone(owner_proc) : "",
				hot_proc_target   = strings.clone(cal_fn),
				call_import_alias = "",
				call_import_path  = "",
				input_priority    = 10,
				debug_key_code    = i32(10),
			}
			append(&cn.inputs,  VG_Pin_Def{name = strings.clone("Exec"), pin_type = .Exec})
			append(&cn.outputs, VG_Pin_Def{name = strings.clone("Exec"), pin_type = .Exec})
			for &p in loc_in_snap {
				if p.pin_type == .Exec || p.pin_type == .Delegate || p.split_parent_name != "" do continue
				append(&cn.inputs, _vg_clone_pin(&p, context.allocator))
			}
			for &p in loc_out_snap {
				if p.pin_type == .Exec || p.pin_type == .Delegate || p.split_parent_name != "" do continue
				append(&cn.outputs, _vg_clone_pin(&p, context.allocator))
			}
			append(&g.nodes, cn)
			pos_pi := 1
			for arg_e in call.args {
				cn_cur := vg_find_node(g, c_uid)
				if cn_cur == nil do break
				anm, aexpr := _unwrap_arg(arg_e, src)
				if anm != "" {
					for pi := 1; pi < len(cn_cur.inputs); pi += 1 {
						if cn_cur.inputs[pi].name == anm {
							_lift_expr_to_pin(g, c_uid, pi, aexpr, src, state_param, local_vars)
							break
						}
					}
				} else if pos_pi < len(cn_cur.inputs) {
					_lift_expr_to_pin(g, c_uid, pos_pi, arg_e, src, state_param, local_vars)
					pos_pi += 1
				}
			}
			append(&g.wires, VG_Wire{from_uid = cur_uid, from_pin = cur_pin, to_uid = c_uid, to_pin = 0})
			return c_uid, 0, true
		}
	}

	if cal_pkg == "motion" && (cal_fn == "rig_set_control" || cal_fn == "rig_add_control_offset" || cal_fn == "rig_set_control_scalar") {
		e_tgt := _find_call_arg(call.args, 1, "target", src)
		tgt_str := _extract_rig_target_name(e_tgt, src)
		pref_tgt := tgt_str
		if cal_fn == "rig_add_control_offset" {
			pref_tgt = fmt.tprintf("add:%s", tgt_str)
		} else if cal_fn == "rig_set_control_scalar" {
			pref_tgt = fmt.tprintf("scalar:%s", tgt_str)
		}
		r_uid := vg_add_node(g, .Rig_Set_Control, {}, pref_tgt)
		if rn := vg_find_node(g, r_uid); rn != nil {
			if owner_proc != "" do rn.owner_proc = strings.clone(owner_proc)
			n_in := len(rn.inputs)
			if cal_fn == "rig_set_control_scalar" {
				if e_val := _find_call_arg(call.args, 2, "val", src); e_val != nil && n_in > 4 {
					_lift_expr_to_pin(g, r_uid, 4, e_val, src, state_param, local_vars)
				}
			} else {
				if e_pos := _find_call_arg(call.args, 2, "pos", src); e_pos != nil && n_in > 2 {
					_lift_expr_to_pin(g, r_uid, 2, e_pos, src, state_param, local_vars)
				}
				if e_rot := _find_call_arg(call.args, 3, "rot", src); e_rot != nil && n_in > 3 {
					_lift_expr_to_pin(g, r_uid, 3, e_rot, src, state_param, local_vars)
				}
				if e_wt := _find_call_arg(call.args, 4, "weight", src); e_wt != nil && n_in > 4 {
					_lift_expr_to_pin(g, r_uid, 4, e_wt, src, state_param, local_vars)
				}
			}
		}
		append(&g.wires, VG_Wire{from_uid = cur_uid, from_pin = cur_pin, to_uid = r_uid, to_pin = 0})
		return r_uid, 0, true
	}

	is_hot_pkg := (cal_pkg == "hot") || (hot_alias != "" && cal_pkg == hot_alias)

	if is_hot_pkg do switch cal_fn {
	case "print", "print_ctx", "print_api":
		// Supports `hot.print(msg, to_screen, to_log, duration, color, key_id)` and `hot.print(api, msg, ...)` (literals OR state bindings/expressions!)
		arg_off := 0
		if len(call.args) >= 2 && _arg_text(call.args[0], src) == "api" {
			arg_off = 1
		}
		msg_e := _find_call_arg(call.args, arg_off, "msg", src)
		if msg_e != nil {
			init_msg := ""
			if msg_s, ok_m := _unquote_lit(msg_e, src); ok_m {
				init_msg = msg_s
			}
			p_uid := vg_add_node(g, .Print_String, {}, init_msg)
			if pn := vg_find_node(g, p_uid); pn != nil {
				if owner_proc != "" do pn.owner_proc = strings.clone(owner_proc)
				_lift_expr_to_pin(g, p_uid, 1, msg_e, src, state_param, local_vars)
				if e_scr := _find_call_arg(call.args, arg_off + 1, "to_screen", src); e_scr != nil do _lift_expr_to_pin(g, p_uid, 2, e_scr, src, state_param, local_vars)
				if e_log := _find_call_arg(call.args, arg_off + 2, "to_log", src); e_log != nil    do _lift_expr_to_pin(g, p_uid, 3, e_log, src, state_param, local_vars)
				if e_dur := _find_call_arg(call.args, arg_off + 3, "duration", src); e_dur != nil  do _lift_expr_to_pin(g, p_uid, 4, e_dur, src, state_param, local_vars)
				if e_col := _find_call_arg(call.args, arg_off + 4, "color", src); e_col != nil     do _lift_expr_to_pin(g, p_uid, 5, e_col, src, state_param, local_vars)
			}
			append(&g.wires, VG_Wire{from_uid = cur_uid, from_pin = cur_pin, to_uid = p_uid, to_pin = 0})
			return p_uid, 0, true
		}

	case "print_3d", "print_3d_ctx", "print_3d_api":
		arg_off := 0
		if len(call.args) >= 2 && _arg_text(call.args[0], src) == "api" {
			arg_off = 1
		}
		msg_e := _find_call_arg(call.args, arg_off, "msg", src)
		if msg_e != nil {
			init_msg := ""
			if msg_s, ok_m := _unquote_lit(msg_e, src); ok_m {
				init_msg = msg_s
			}
			p_uid := vg_add_node(g, .Print_String_3D, {}, init_msg)
			if pn := vg_find_node(g, p_uid); pn != nil {
				if owner_proc != "" do pn.owner_proc = strings.clone(owner_proc)
				_lift_expr_to_pin(g, p_uid, 1, msg_e, src, state_param, local_vars)
				if e_pos := _find_call_arg(call.args, arg_off + 1, "world_pos", src); e_pos != nil  do _lift_expr_to_pin(g, p_uid, 2, e_pos, src, state_param, local_vars)
				if e_scr := _find_call_arg(call.args, arg_off + 2, "to_screen", src); e_scr != nil  do _lift_expr_to_pin(g, p_uid, 3, e_scr, src, state_param, local_vars)
				if e_log := _find_call_arg(call.args, arg_off + 3, "to_log", src); e_log != nil     do _lift_expr_to_pin(g, p_uid, 4, e_log, src, state_param, local_vars)
				if e_dur := _find_call_arg(call.args, arg_off + 4, "duration", src); e_dur != nil   do _lift_expr_to_pin(g, p_uid, 5, e_dur, src, state_param, local_vars)
				if e_col := _find_call_arg(call.args, arg_off + 5, "color", src); e_col != nil      do _lift_expr_to_pin(g, p_uid, 6, e_col, src, state_param, local_vars)
				if e_sc  := _find_call_arg(call.args, arg_off + 6, "font_scale", src); e_sc != nil  do _lift_expr_to_pin(g, p_uid, 7, e_sc, src, state_param, local_vars)
			}
			append(&g.wires, VG_Wire{from_uid = cur_uid, from_pin = cur_pin, to_uid = p_uid, to_pin = 0})
			return p_uid, 0, true
		}

	// PURGED hardcoded `.Bind_Input_Action` / `.Bind_Input_Vector` / `.Unbind_Input_*` / `.Bind_Debug_Key`
	// replacement cases: `hot.bind_input`, `hot.bind_move`, `hot.bind_look`, `hot.unbind_input`, etc.
	// now lift cleanly via the universal `.Call_Proc` lifter below so good-looking `hot.*` Call_Proc nodes
	// NEVER get replaced by legacy hardcoded orange input cards!

	case "bind_delegate", "bind_delegate_ctx", "bind_delegate_self", "bind_delegate_api":
		a_idx := 1
		if cal_fn == "bind_delegate_self" {
			a_idx = 0
		} else if cal_fn == "bind_delegate_api" {
			a_idx = 2
		} else if len(call.args) >= 2 {
			nm0, _ := _unwrap_arg(call.args[0], src)
			if nm0 == "delegate_name" {
				a_idx = 0
			} else if _, first_is_str := _unquote_lit(call.args[0], src); nm0 == "" && first_is_str {
				a_idx = 0
			} else if len(call.args) >= 4 && _arg_text(call.args[0], src) == "api" {
				a_idx = 2
			}
		}
		del_s, ok_d := _unquote_lit(_find_call_arg(call.args, a_idx, "delegate_name", src), src)
		tgt_s, ok_t := _unquote_lit(_find_call_arg(call.args, a_idx + 1, "target_proc", src), src)
		if ok_d && ok_t && del_s != "" {
			b_uid := vg_add_node(g, .Delegate_Bind, {}, del_s)
			if bn := vg_find_node(g, b_uid); bn != nil {
				if owner_proc != "" do bn.owner_proc = strings.clone(owner_proc)
				if bn.hot_proc_target != "" do delete(bn.hot_proc_target)
				bn.hot_proc_target = strings.clone(tgt_s)
			}
			append(&g.wires, VG_Wire{from_uid = cur_uid, from_pin = cur_pin, to_uid = b_uid, to_pin = 0})
			return b_uid, 0, true
		}

	case "unbind_delegate", "unbind_delegate_ctx", "unbind_delegate_self", "unbind_delegate_api":
		a_idx := 1
		if cal_fn == "unbind_delegate_self" {
			a_idx = 0
		} else if cal_fn == "unbind_delegate_api" {
			a_idx = 2
		} else if len(call.args) >= 1 {
			nm0, _ := _unwrap_arg(call.args[0], src)
			if nm0 == "delegate_name" {
				a_idx = 0
			} else if _, first_is_str := _unquote_lit(call.args[0], src); nm0 == "" && first_is_str {
				a_idx = 0
			} else if len(call.args) >= 3 && _arg_text(call.args[0], src) == "api" {
				a_idx = 2
			}
		}
		if del_s, ok_d := _unquote_lit(_find_call_arg(call.args, a_idx, "delegate_name", src), src); ok_d && del_s != "" {
			u_uid := vg_add_node(g, .Delegate_Unbind, {}, del_s)
			if un := vg_find_node(g, u_uid); un != nil && owner_proc != "" {
				un.owner_proc = strings.clone(owner_proc)
			}
			append(&g.wires, VG_Wire{from_uid = cur_uid, from_pin = cur_pin, to_uid = u_uid, to_pin = 0})
			return u_uid, 0, true
		}

	case "broadcast_delegate", "broadcast_delegate_ctx", "broadcast_delegate_self", "broadcast_delegate_api":
		a_idx := 1
		if cal_fn == "broadcast_delegate_self" {
			a_idx = 0
		} else if cal_fn == "broadcast_delegate_api" {
			a_idx = 2
		} else if len(call.args) >= 1 {
			nm0, _ := _unwrap_arg(call.args[0], src)
			if nm0 == "delegate_name" {
				a_idx = 0
			} else if _, first_is_str := _unquote_lit(call.args[0], src); nm0 == "" && first_is_str {
				a_idx = 0
			} else if len(call.args) >= 3 && _arg_text(call.args[0], src) == "api" {
				a_idx = 2
			}
		}
		if del_s, ok_d := _unquote_lit(_find_call_arg(call.args, a_idx, "delegate_name", src), src); ok_d && del_s != "" {
			b_uid := vg_add_node(g, .Delegate_Broadcast, {}, del_s)
			if bn := vg_find_node(g, b_uid); bn != nil {
				if owner_proc != "" do bn.owner_proc = strings.clone(owner_proc)
				if e_pay := _find_call_arg(call.args, a_idx + 1, "payload_f32", src); e_pay != nil && len(bn.inputs) > 1 {
					_lift_expr_to_pin(g, b_uid, 1, e_pay, src, state_param, local_vars)
				}
			}
			append(&g.wires, VG_Wire{from_uid = cur_uid, from_pin = cur_pin, to_uid = b_uid, to_pin = 0})
			return b_uid, 0, true
		}

	case "set_pos":
		if e_pos := _find_call_arg(call.args, len(call.args) >= 2 ? 1 : 0, "pos", src); e_pos != nil {
			s_uid := vg_add_node(g, .Set_Transform_Pos, {})
			if sn := vg_find_node(g, s_uid); sn != nil {
				if owner_proc != "" do sn.owner_proc = strings.clone(owner_proc)
				_lift_expr_to_pin(g, s_uid, 1, e_pos, src, state_param, local_vars)
			}
			append(&g.wires, VG_Wire{from_uid = cur_uid, from_pin = cur_pin, to_uid = s_uid, to_pin = 0})
			return s_uid, 0, true
		}

	case "spawn_prefab":
		if e_pref := _find_call_arg(call.args, 0, "prefab_path", src); e_pref != nil {
			sp_uid := vg_add_node(g, .Spawn_Prefab, {})
			if sn := vg_find_node(g, sp_uid); sn != nil {
				if owner_proc != "" do sn.owner_proc = strings.clone(owner_proc)
				_lift_expr_to_pin(g, sp_uid, 1, e_pref, src, state_param, local_vars)
				if e_pos := _find_call_arg(call.args, 1, "pos", src); e_pos != nil do _lift_expr_to_pin(g, sp_uid, 2, e_pos, src, state_param, local_vars)
				if e_rot := _find_call_arg(call.args, 2, "rot", src); e_rot != nil do _lift_expr_to_pin(g, sp_uid, 3, e_rot, src, state_param, local_vars)
			}
			append(&g.wires, VG_Wire{from_uid = cur_uid, from_pin = cur_pin, to_uid = sp_uid, to_pin = 0})
			return sp_uid, 0, true
		}

	case "destroy_entity":
		if e_tgt := _find_call_arg(call.args, 0, "target", src); e_tgt != nil {
			d_uid := vg_add_node(g, .Destroy_Entity, {})
			if dn := vg_find_node(g, d_uid); dn != nil {
				if owner_proc != "" do dn.owner_proc = strings.clone(owner_proc)
				_lift_expr_to_pin(g, d_uid, 1, e_tgt, src, state_param, local_vars)
			}
			append(&g.wires, VG_Wire{from_uid = cur_uid, from_pin = cur_pin, to_uid = d_uid, to_pin = 0})
			return d_uid, 0, true
		}

	case "delay", "delay_self", "delay_ctx", "delay_api":
		a_idx := 1
		if cal_fn == "delay_self" {
			a_idx = 0
		} else if cal_fn == "delay_api" {
			a_idx = 2
		} else if len(call.args) >= 2 {
			nm0, _ := _unwrap_arg(call.args[0], src)
			if nm0 == "seconds" {
				a_idx = 0
			} else if _, is_str1 := _unquote_lit(call.args[1], src); nm0 == "" && is_str1 && len(call.args) == 2 {
				a_idx = 0
			} else if len(call.args) >= 4 && _arg_text(call.args[0], src) == "api" {
				a_idx = 2
			}
		}
		e_sec := _find_call_arg(call.args, a_idx, "seconds", src)
		e_tgt := _find_call_arg(call.args, a_idx + 1, "target_proc", src)
		tgt_s, ok_t := _unquote_lit(e_tgt, src)
		if e_sec != nil && ok_t && tgt_s != "" {
			d_uid := vg_add_node(g, .Delay_Timer, {})
			if dn := vg_find_node(g, d_uid); dn != nil {
				if owner_proc != "" do dn.owner_proc = strings.clone(owner_proc)
				if dn.hot_proc_target != "" do delete(dn.hot_proc_target)
				dn.hot_proc_target = strings.clone(tgt_s)
				_lift_expr_to_pin(g, d_uid, 1, e_sec, src, state_param, local_vars)
			}
			append(&g.wires, VG_Wire{from_uid = cur_uid, from_pin = cur_pin, to_uid = d_uid, to_pin = 0})
			return d_uid, 0, true
		}

	case "bind_inputs", "bind_inputs_ctx", "bind_inputs_self":
		// Lifts `hot.bind_inputs(self, []hot.Hot_Input_Desc{ {action = "Jump", ...}, ... })`
		// directly into reusable `.Make_Array("hot.Hot_Input_Desc")` wired into `.Bind_Input_Batch`!
		e_arr := _find_call_arg(call.args, len(call.args) >= 2 ? 1 : 0, "descs", src)
		if e_arr != nil {
			_, val_a := _unwrap_arg(e_arr, src)
			if cl, is_cl := val_a.derived_expr.(^ast.Comp_Lit); is_cl {
				arr_uid := vg_add_node(g, .Make_Array, {}, "hot.Hot_Input_Desc")
				if an := vg_find_node(g, arr_uid); an != nil {
					if owner_proc != "" do an.owner_proc = strings.clone(owner_proc)
					vg_configure_make_array(g, an, "hot.Hot_Input_Desc", len(cl.elems))
					for el, ei in cl.elems {
						if ei >= len(an.inputs) do break
						ecl, ok_ec := el.derived_expr.(^ast.Comp_Lit)
						if !ok_ec do continue
						act_s       := ""
						tp_s        := ""
						ed_v        := hot.Hot_Trigger_Edge.Pressed
						pri_v       := u8(0) // Matches Odin struct zero-initialization when `priority` is omitted!
						msk_v       := u32(0)
						mask_expr_s := ""
						pt_v        := false
						pos_i       := 0
						for fe in ecl.elems {
							fnm, fval := _unwrap_arg(fe, src)
							if fnm != "" {
								switch fnm {
								case "action":
									if sv, ok_s := _unquote_lit(fval, src); ok_s do act_s = sv
								case "target_proc":
									if sv, ok_s := _unquote_lit(fval, src); ok_s do tp_s = sv
								case "edge":
									ed_v = _parse_trigger_edge(fval, src)
								case "priority":
									if pv, ok_p := strconv.parse_int(_arg_text(fval, src)); ok_p do pri_v = u8(clamp(pv, 0, HOT_INPUT_MAX_PRIORITY))
								case "state_mask":
									raw_m := strings.trim_space(_arg_text(fval, src))
									if mv, ok_m := strconv.parse_u64(raw_m); ok_m {
										msk_v = u32(mv)
									} else if raw_m != "" {
										if ev_m, ok_ev := _eval_input_state_mask_expr(g, fval, src); ok_ev {
											msk_v = ev_m
										}
										mask_expr_s = raw_m
									}
								case "passthrough":
									pt_v = _arg_text(fval, src) == "true"
								}
							} else {
								switch pos_i {
								case 0: if sv, ok_s := _unquote_lit(fval, src); ok_s do act_s = sv
								case 1: if sv, ok_s := _unquote_lit(fval, src); ok_s do tp_s = sv
								case 2:
									raw_m := strings.trim_space(_arg_text(fval, src))
									if mv, ok_m := strconv.parse_u64(raw_m); ok_m {
										msk_v = u32(mv)
									} else if raw_m != "" {
										if ev_m, ok_ev := _eval_input_state_mask_expr(g, fval, src); ok_ev {
											msk_v = ev_m
										}
										mask_expr_s = raw_m
									}
								case 3: ed_v = _parse_trigger_edge(fval, src)
								case 4: if pv, ok_p := strconv.parse_int(_arg_text(fval, src)); ok_p do pri_v = u8(clamp(pv, 0, HOT_INPUT_MAX_PRIORITY))
								case 5: pt_v = _arg_text(fval, src) == "true"
								}
								pos_i += 1
							}
						}
						if an.inputs[ei].default_str != "" do delete(an.inputs[ei].default_str)
						an.inputs[ei].default_str = vg_format_input_desc_row(act_s, tp_s, ed_v, pri_v, msk_v, pt_v, context.allocator, mask_expr = mask_expr_s)
					}
				}
				b_uid := vg_add_node(g, .Bind_Input_Batch, {})
				if bn := vg_find_node(g, b_uid); bn != nil && owner_proc != "" {
					bn.owner_proc = strings.clone(owner_proc)
				}
				append(&g.wires, VG_Wire{from_uid = arr_uid, from_pin = 0, to_uid = b_uid, to_pin = 1})
				append(&g.wires, VG_Wire{from_uid = cur_uid, from_pin = cur_pin, to_uid = b_uid, to_pin = 0})
				return b_uid, 0, true
			}
		}
	}
	// Universal `Proc_Catalog`-backed `.Call_Proc` AST Lifter:
	// Lifts `hot.bind_input`, `hot.bind_move`, `hot.bind_look`, `hot.unbind_input`, `hot.set_mask`,
	// `hot.vfx_*`, `math.*`, `engine.*`, `project:*`, and ANY imported `pkg.fn(...)` cleanly into
	// first-class `.Call_Proc` nodes — NEVER collapsing them into `Odin_Stmt_N` hot soup and NEVER
	// replacing them with legacy hardcoded input cards!
	if cal_pkg != "" && cal_fn != "" {
		imp_path := ""
		if mapped_p, ok_imp := import_aliases[cal_pkg]; ok_imp {
			imp_path = mapped_p
		} else if is_hot_pkg {
			imp_path = "haati:engine/hot_api"
		}
		is_val_receiver := (state_param != "" && cal_pkg == state_param) ||
			(local_vars != nil && local_vars^[cal_pkg]) ||
			vg_find_var_index(g, cal_pkg) >= 0
		if !is_val_receiver {
			if _, _, is_pp := _owner_proc_param_pin(g, owner_proc, cal_pkg); is_pp {
				is_val_receiver = true
			}
		}
		if imp_path != "" || (!is_val_receiver && len(import_aliases) == 0) {
			lookup_fn := cal_fn
			if is_hot_pkg {
				switch cal_fn {
				case "bind_input_bitset", "bind_input_enum", "bind_move_bitset", "bind_look_bitset":
					// Polymorphic enum/bitset overloads have a distinct parameter order (`mask`/`flag`
					// before `edge`/`priority`); fall back to lossless `Odin_Stmt_N` verbatim!
					return 0, 0, false
				case "bind_action_ctx", "bind_action_self", "bind_action_api":
					lookup_fn = "bind_action"
				case "bind_input_u32", "bind_input_self_u32":
					lookup_fn = "bind_input"
				case "bind_move_u32", "bind_move_self_u32":
					lookup_fn = "bind_move"
				case "bind_look_u32", "bind_look_self_u32":
					lookup_fn = "bind_look"
				case "unbind_action_ctx", "unbind_action_self", "unbind_action_api":
					lookup_fn = "unbind_action"
				case "bind_vector_ctx", "bind_vector_self", "bind_vector_api":
					lookup_fn = "bind_vector"
				case "unbind_vector_ctx", "unbind_vector_self", "unbind_vector_api":
					lookup_fn = "unbind_vector"
				case "bind_debug_key_ctx", "bind_debug_key_self", "bind_debug_key_api":
					lookup_fn = "bind_debug_key"
				case "unbind_debug_key_ctx", "unbind_debug_key_self", "unbind_debug_key_api":
					lookup_fn = "unbind_debug_key"
				case "bind_inputs_ctx", "bind_inputs_self", "bind_inputs_api":
					lookup_fn = "bind_inputs"
				}
			}

			found_ce := false
			ce: Proc_Catalog_Entry
			if imp_path != "" {
				ce, found_ce = proc_catalog_find_entry_readonly(imp_path, lookup_fn, context.temp_allocator)
			}
			if found_ce {
				if ce.graph_compat != .Text_Inline_Only {
					// Preserve pure calls only if lifted as statement -> force Exec pins so chain stays connected
					c_uid := vg_add_call_proc_node(g, ce, {})
					if cn := vg_find_node(g, c_uid); cn != nil && cn.kind == .Call_Proc {
						if owner_proc != "" do cn.owner_proc = strings.clone(owner_proc)
						if cn.is_pure {
							cn.is_pure = false
							inject_at(&cn.inputs,  0, VG_Pin_Def{name = strings.clone("Exec"), pin_type = .Exec})
							inject_at(&cn.outputs, 0, VG_Pin_Def{name = strings.clone("Exec"), pin_type = .Exec})
						}
						// Detect omitted implicit leading `self: Hot_Entity` parameter on `*_self` overloads
						// (handles non-string literals like `KEY_F1`, `true`, `descs`, `st.act`, etc., not just `"..."`).
						data_pin_off := 1
						if len(cn.inputs) > 1 && cn.inputs[1].pin_type == .Entity && len(call.args) > 0 {
							nm0, v0 := _unwrap_arg(call.args[0], src)
							_, a0_is_str := _unquote_lit(v0, src)
							if nm0 != "" && nm0 != "self" && nm0 != "entity" && nm0 != "target" {
								data_pin_off = 2
							} else if nm0 == "" {
								omitted_self := a0_is_str
								if !omitted_self && is_hot_pkg {
									if strings.has_suffix(cal_fn, "_self") || strings.has_suffix(cal_fn, "_self_u32") {
										omitted_self = true
									} else {
										a0_txt := strings.trim_space(_arg_text(v0, src))
										is_explicit_self := a0_txt == "self" || a0_txt == "hot.self()" || a0_txt == "other" || a0_txt == "entity" || a0_txt == "target"
										if !is_explicit_self {
											// 1. 1-arg `*_self` overloads (with `self` they always take 2 args)
											if len(call.args) == 1 && (lookup_fn == "unbind_action" || lookup_fn == "unbind_vector" || lookup_fn == "unbind_debug_key" || lookup_fn == "unbind_delegate" || lookup_fn == "bind_inputs") {
												omitted_self = true
											}
											// 2. 2+-arg `*_self` overloads whose 2nd arg is `target_proc: string`
											if !omitted_self && len(call.args) >= 2 && (lookup_fn == "bind_action" || lookup_fn == "bind_input" || lookup_fn == "bind_vector" || lookup_fn == "bind_debug_key" || lookup_fn == "bind_delegate" || lookup_fn == "delay") {
												nm1, v1 := _unwrap_arg(call.args[1], src)
												if _, a1_is_str := _unquote_lit(v1, src); nm1 == "" && a1_is_str {
													omitted_self = true
												}
											}
											// 3. Literal / non-Entity state-field / key-constant arg 0
											if !omitted_self && v0 != nil {
												#partial switch e0 in v0.derived_expr {
												case ^ast.Basic_Lit, ^ast.Implicit_Selector_Expr:
													omitted_self = true
												case ^ast.Ident:
													if e0.name == "true" || e0.name == "false" || strings.has_prefix(e0.name, "KEY_") {
														omitted_self = true
													}
												case ^ast.Selector_Expr:
													if state_param != "" && e0.expr != nil && e0.field != nil {
														if sid, ok_sid := e0.expr.derived_expr.(^ast.Ident); ok_sid && sid.name == state_param {
															if vi := vg_find_var_index(g, e0.field.name); vi >= 0 && g.variables[vi].pin_type != .Entity {
																omitted_self = true
															}
														}
													}
												case ^ast.Comp_Lit:
													if !strings.contains(a0_txt, "Hot_Entity") {
														omitted_self = true
													}
												}
											}
										}
									}
								}
								if omitted_self {
									data_pin_off = 2
								}
							}
						}
						pos_pin := data_pin_off
						unmatched_arg := false
						// Detect polymorphic enum/bitset overloads on `hot.bind_input` / `hot.bind_move` / `hot.bind_look`
						// (their 4th/3rd positional arg is an enum or bit_set instead of `Hot_Trigger_Edge` / `u8` priority)
						// and roll back cleanly to lossless `Odin_Stmt_N` instead of corrupting pin slots!
						if is_hot_pkg && lookup_fn == "bind_input" {
							edge_arg_i := data_pin_off == 1 ? 3 : 2
							if len(call.args) > edge_arg_i {
								nm_e, val_e := _unwrap_arg(call.args[edge_arg_i], src)
								if nm_e == "" && val_e != nil {
									is_edge_expr := false
									#partial switch ve in val_e.derived_expr {
									case ^ast.Implicit_Selector_Expr:
										if ve.field != nil {
											switch ve.field.name {
											case "Pressed", "Released", "Held", "Canceled":
												is_edge_expr = true
											}
										}
									case ^ast.Selector_Expr:
										if strings.contains(_arg_text(val_e, src), "Hot_Trigger_Edge") {
											is_edge_expr = true
										}
									}
									if !is_edge_expr {
										unmatched_arg = true
									}
								}
							}
						} else if is_hot_pkg && (lookup_fn == "bind_move" || lookup_fn == "bind_look") {
							pri_arg_i := data_pin_off == 1 ? 2 : 1
							if len(call.args) > pri_arg_i {
								nm_p, val_p := _unwrap_arg(call.args[pri_arg_i], src)
								if nm_p == "" && val_p != nil {
									#partial switch _ in val_p.derived_expr {
									case ^ast.Comp_Lit, ^ast.Implicit_Selector_Expr:
										unmatched_arg = true
									}
								}
							}
						}
						saved_node_cnt := len(g.nodes)
						saved_wire_cnt := len(g.wires)
						for arg_e in call.args {
							if unmatched_arg do break
							cn_cur := vg_find_node(g, c_uid)
							if cn_cur == nil {
								unmatched_arg = true
								break
							}
							anm, _ := _unwrap_arg(arg_e, src)
							if anm != "" {
								// Match named argument (also accept legacy `trigger` -> `edge`!)
								match_pi := -1
								for ip, ipi in cn_cur.inputs {
									if ip.pin_type == .Exec do continue
									if ip.name == anm || (anm == "trigger" && ip.name == "edge") {
										match_pi = ipi
										break
									}
								}
								if match_pi >= 0 {
									_lift_expr_to_pin(g, c_uid, match_pi, arg_e, src, state_param, local_vars)
								} else {
									unmatched_arg = true
									break
								}
							} else {
								for pos_pin < len(cn_cur.inputs) && cn_cur.inputs[pos_pin].pin_type == .Exec {
									pos_pin += 1
								}
								if pos_pin < len(cn_cur.inputs) {
									_lift_expr_to_pin(g, c_uid, pos_pin, arg_e, src, state_param, local_vars)
									pos_pin += 1
								} else {
									unmatched_arg = true
									break
								}
							}
						}
						if unmatched_arg {
							// Roll back partial `.Call_Proc` and any pure helper nodes/wires spawned during arg lifting
							// so variadic / overloaded calls fall back cleanly to lossless `Odin_Stmt_N`!
							resize(&g.wires, saved_wire_cnt)
							for ni := len(g.nodes) - 1; ni >= saved_node_cnt - 1; ni -= 1 {
								vg_destroy_node(&g.nodes[ni])
								ordered_remove(&g.nodes, ni)
							}
							return 0, 0, false
						}
						append(&g.wires, VG_Wire{from_uid = cur_uid, from_pin = cur_pin, to_uid = c_uid, to_pin = 0})
						return c_uid, 0, true
					}
				}
			} else if cal_pkg != "" {
				// Synthesize a clean `.Call_Proc` node directly from the call AST when the imported
				// package isn't indexed in `Proc_Catalog` yet (prevents collapsing into `Odin_Stmt_N` hot soup!).
				g.next_uid += 1
				c_uid := g.next_uid
				cn := VG_Node{
					uid               = c_uid,
					kind              = .Call_Proc,
					enabled           = true,
					is_pure           = false,
					title             = strings.clone(fmt.tprintf("%s.%s", cal_pkg, cal_fn)),
					owner_proc        = owner_proc != "" ? strings.clone(owner_proc) : "",
					hot_proc_target   = strings.clone(cal_fn),
					call_import_alias = strings.clone(cal_pkg),
					call_import_path  = strings.clone(imp_path),
					input_priority    = 10,
					debug_key_code    = i32(10),
				}
				append(&cn.inputs,  VG_Pin_Def{name = strings.clone("Exec"), pin_type = .Exec})
				append(&cn.outputs, VG_Pin_Def{name = strings.clone("Exec"), pin_type = .Exec})
				for arg_e, ai in call.args {
					anm, aval := _unwrap_arg(arg_e, src)
					p_nm := anm != "" ? anm : fmt.tprintf("arg_%d", ai)
					pt := hot.Hot_Pin_Type.Float
					raw_a := _arg_text(arg_e, src)
					if _, is_s := _unquote_lit(arg_e, src); is_s {
						pt = .String
					} else if raw_a == "true" || raw_a == "false" {
						pt = .Bool
					} else if raw_a == "self" {
						pt = .Entity
					} else if _, is_i := strconv.parse_int(raw_a); is_i {
						pt = .Int
					} else if _, is_f := strconv.parse_f32(raw_a); is_f {
						pt = .Float
					} else if aval != nil {
						if _, ok_v3 := _parse_vec3_lit(aval, src); ok_v3 {
							pt = .Vec3
						} else if _, ok_v2 := _parse_vec2_lit(aval, src); ok_v2 {
							pt = .Vec2
						}
					}
					append(&cn.inputs, VG_Pin_Def{name = strings.clone(p_nm), pin_type = pt})
				}
				append(&g.nodes, cn)
				for arg_e, ai in call.args {
					_lift_expr_to_pin(g, c_uid, ai + 1, arg_e, src, state_param, local_vars, adopt_state_type = true)
				}
				append(&g.wires, VG_Wire{from_uid = cur_uid, from_pin = cur_pin, to_uid = c_uid, to_pin = 0})
				return c_uid, 0, true
			}
		}
	}
	return cur_uid, cur_pin, false
}

// Evaluates constant `state_mask` expressions inside `hot.Hot_Input_Desc` literals
// (e.g. `hot.bit_of(Move_Mode.Air)`, `hot.mask_of(Move_Mask{.Ground, .Air})`, `1 << 2`, `a | b`)
// so Tier-1 live execution honors local-enum masks while the symbolic expression round-trips verbatim.
@(private = "file")
_eval_input_state_mask_expr :: proc(g: ^Visual_Graph, expr: ^ast.Expr, src: string) -> (mask: u32, ok: bool) {
	if expr == nil do return 0, false
	_unwrap_v :: proc(e: ^ast.Expr) -> ^ast.Expr {
		if e == nil do return nil
		if fv, is_fv := e.derived_expr.(^ast.Field_Value); is_fv {
			return fv.value
		}
		return e
	}
	s_off := expr.pos.offset
	e_off := expr.end.offset
	if s_off >= 0 && e_off >= s_off && e_off <= len(src) {
		raw := strings.trim_space(src[s_off:e_off])
		if mv, ok_m := strconv.parse_u64(raw); ok_m {
			return u32(mv), true
		}
	}
	_resolve_enum_bit :: proc(g: ^Visual_Graph, enum_name, var_name: string) -> (bit: u32, ok: bool) {
		if g == nil || var_name == "" do return 0, false
		for ed in g.enums {
			if enum_name != "" && ed.name != enum_name do continue
			for v, vi in ed.variants {
				if v == var_name {
					ev := vg_enum_variant_value(ed, vi)
					// `hot.bit_of(E.V)` and `hot.mask_of(bit_set[E; u32]{.V})` both shift by raw enum ordinal (`lower = 0`).
					if ev >= 0 && ev < 32 {
						return u32(1) << u32(ev), true
					}
					return 0, true
				}
			}
		}
		return 0, false
	}

	#partial switch e in expr.derived_expr {
	case ^ast.Paren_Expr:
		return _eval_input_state_mask_expr(g, e.expr, src)
	case ^ast.Binary_Expr:
		lv, ok_l := _eval_input_state_mask_expr(g, e.left, src)
		rv, ok_r := _eval_input_state_mask_expr(g, e.right, src)
		if !ok_l || !ok_r do return 0, false
		#partial switch e.op.kind {
		case .Or:      return lv | rv, true
		case .And:     return lv & rv, true
		case .Xor:     return lv ~ rv, true
		case .And_Not: return lv &~ rv, true
		case .Shl:     return rv < 32 ? (lv << rv) : 0, true
		case .Shr:     return rv < 32 ? (lv >> rv) : 0, true
		case .Add:     return lv + rv, true
		case .Sub:     return lv - rv, true
		}
	case ^ast.Call_Expr:
		fn_nm := ""
		#partial switch fn in e.expr.derived_expr {
		case ^ast.Selector_Expr: fn_nm = fn.field.name
		case ^ast.Ident:         fn_nm = fn.name
		}
		if (fn_nm == "bit_of" || fn_nm == "mask_of") && len(e.args) >= 1 {
			a0 := _unwrap_v(e.args[0])
			if a0 == nil do return 0, false
			#partial switch ae in a0.derived_expr {
			case ^ast.Selector_Expr:
				enm := ""
				if xid, ok_x := ae.expr.derived_expr.(^ast.Ident); ok_x do enm = xid.name
				return _resolve_enum_bit(g, enm, ae.field.name)
			case ^ast.Implicit_Selector_Expr:
				return _resolve_enum_bit(g, "", ae.field.name)
			case ^ast.Comp_Lit:
				acc := u32(0)
				any_ok := len(ae.elems) == 0
				for ce in ae.elems {
					#partial switch cee in ce.derived_expr {
					case ^ast.Implicit_Selector_Expr:
						if b, ok_b := _resolve_enum_bit(g, "", cee.field.name); ok_b { acc |= b; any_ok = true }
					case ^ast.Selector_Expr:
						enm := ""
						if xid, ok_x := cee.expr.derived_expr.(^ast.Ident); ok_x do enm = xid.name
						if b, ok_b := _resolve_enum_bit(g, enm, cee.field.name); ok_b { acc |= b; any_ok = true }
					}
				}
				return acc, any_ok
			case:
				return _eval_input_state_mask_expr(g, a0, src)
			}
		} else if fn_nm == "u32" && len(e.args) == 1 {
			a0 := _unwrap_v(e.args[0])
			return _eval_input_state_mask_expr(g, a0, src)
		}
	}
	return 0, false
}

// Strips `<state_param>.` ONLY at genuine identifier token boundaries outside string/rune
// literals so `st.x` -> `x` while `first.x`, `cost.y`, `a.st.x`, and `"st.x"` stay intact.
@(private = "file")
_strip_state_param_prefix :: proc(expr, state_param: string, allocator := context.temp_allocator) -> string {
	if state_param == "" || len(expr) <= len(state_param) do return expr
	is_id :: #force_inline proc(b: byte) -> bool {
		return (b >= 'a' && b <= 'z') || (b >= 'A' && b <= 'Z') || (b >= '0' && b <= '9') || b == '_'
	}
	sb := strings.builder_make(0, len(expr), allocator)
	plen := len(state_param)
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

		if i + plen < n && expr[i : i + plen] == state_param && expr[i + plen] == '.' {
			prev_ok := i == 0 || (!is_id(expr[i - 1]) && expr[i - 1] != '.')
			next_ok := i + plen + 1 < n && is_id(expr[i + plen + 1])
			if prev_ok && next_ok {
				i += plen + 1
				continue
			}
		}
		strings.write_byte(&sb, c)
		i += 1
	}
	return strings.to_string(sb)
}

@(private = "file")
_owner_proc_param_pin :: proc(g: ^Visual_Graph, owner_proc, name: string) -> (entry_uid: int, out_pin: int, found: bool) {
	if owner_proc == "" || name == "" do return 0, -1, false
	if entry := vg_find_custom_proc_node(g, owner_proc); entry != nil {
		for oi in 2 ..< len(entry.outputs) {
			if entry.outputs[oi].name == name {
				return entry.uid, oi, true
			}
		}
	}
	// Also resolve parameters on transient inline-expanded Entry nodes matching `owner_proc`
	for ni := len(g.nodes) - 1; ni >= 0; ni -= 1 {
		en := &g.nodes[ni]
		if en.kind != .Custom_Proc_Entry || en.inline_parent_uid == 0 do continue
		if en.owner_proc == owner_proc || en.hot_proc_target == owner_proc {
			for oi in 2 ..< len(en.outputs) {
				if en.outputs[oi].name == name {
					return en.uid, oi, true
				}
			}
		}
	}
	return 0, -1, false
}

// Classifies every identifier occurrence inside `raw_expr` as state-prefixed (`st.x`) vs bare (`x`).
@(private = "file")
_scan_expr_ident_qualification :: proc(raw_expr, state_param: string, alloc := context.temp_allocator) -> (prefixed: map[string]bool, bare: map[string]bool) {
	prefixed = make(map[string]bool, 8, alloc)
	bare     = make(map[string]bool, 8, alloc)
	if len(raw_expr) == 0 do return
	is_id0 :: #force_inline proc(c: byte) -> bool { return (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || c == '_' }
	is_id  :: #force_inline proc(c: byte) -> bool { return is_id0(c) || (c >= '0' && c <= '9') }
	n := len(raw_expr)
	i := 0
	for i < n {
		c := raw_expr[i]
		if c == '"' || c == '\'' || c == '`' {
			q := c; i += 1
			for i < n && raw_expr[i] != q {
				if q != '`' && raw_expr[i] == '\\' && i + 1 < n {
					i += 2
				} else {
					i += 1
				}
			}
			if i < n do i += 1
			continue
		}
		if is_id0(c) {
			s := i
			for i < n && is_id(raw_expr[i]) do i += 1
			tok := raw_expr[s:i]
			pre_dot := s > 0 && raw_expr[s - 1] == '.'
			if !pre_dot && state_param != "" && tok == state_param && i < n && raw_expr[i] == '.' {
				i += 1
				if i < n && is_id0(raw_expr[i]) {
					fs := i
					for i < n && is_id(raw_expr[i]) do i += 1
					prefixed[raw_expr[fs:i]] = true
				}
				continue
			}
			if !pre_dot {
				bare[tok] = true
			}
			continue
		}
		i += 1
	}
	return
}

@(private = "file")
_wire_math_expr_inputs :: proc(g: ^Visual_Graph, m_uid: int, owner_proc: string, state_param: string = "", raw_expr: string = "") {
	mn := vg_find_node(g, m_uid)
	if mn == nil do return
	if owner_proc != "" do mn.owner_proc = strings.clone(owner_proc)
	prefixed, bare := _scan_expr_ident_qualification(raw_expr, state_param, context.temp_allocator)
	in_names := make([]string, len(mn.inputs), context.temp_allocator)
	for ip, ipi in mn.inputs do in_names[ipi] = strings.clone(ip.name, context.temp_allocator)
	for in_nm, ipi in in_names {
		is_pref := prefixed[in_nm]
		is_bare := bare[in_nm]
		// Bare identifiers resolve owner_proc parameters BEFORE State fields (matching Odin lexical scoping);
		// explicit `st.<field>` always resolves to State!
		if !is_pref || (is_bare && !is_pref) {
			if e_uid, e_pin, ok_p := _owner_proc_param_pin(g, owner_proc, in_nm); ok_p {
				append(&g.wires, VG_Wire{from_uid = e_uid, from_pin = e_pin, to_uid = m_uid, to_pin = ipi})
				continue
			}
		}
		if vg_find_var_index(g, in_nm) >= 0 {
			g_uid := vg_add_node(g, .Get_Variable, {}, in_nm)
			if gn := vg_find_node(g, g_uid); gn != nil && owner_proc != "" {
				gn.owner_proc = strings.clone(owner_proc)
			}
			append(&g.wires, VG_Wire{from_uid = g_uid, from_pin = 0, to_uid = m_uid, to_pin = ipi})
		} else if e_uid, e_pin, ok_p := _owner_proc_param_pin(g, owner_proc, in_nm); ok_p {
			append(&g.wires, VG_Wire{from_uid = e_uid, from_pin = e_pin, to_uid = m_uid, to_pin = ipi})
		}
	}
}

@(private = "package")
_parse_odin_num_lit :: proc(raw: string) -> (fv: f32, f64v: f64, iv: i64, uv: u64, ok: bool) {
	t := strings.trim_space(raw)
	if t == "" do return 0, 0, 0, 0, false
	clean, _ := strings.remove_all(t, "_", context.temp_allocator)
	if len(clean) == 0 do return 0, 0, 0, 0, false
	if u_val, ok_u := strconv.parse_u64(clean); ok_u {
		return f32(u_val), f64(u_val), i64(u_val), u_val, true
	}
	if i_val, ok_i := strconv.parse_i64(clean); ok_i {
		return f32(i_val), f64(i_val), i_val, i_val > 0 ? u64(i_val) : 0, true
	}
	if f_val, ok_f := strconv.parse_f64(clean); ok_f {
		return f32(f_val), f_val, i64(f_val), f_val > 0 ? u64(f_val) : 0, true
	}
	return 0, 0, 0, 0, false
}

// Returns true if `raw_expr` mixes BOTH `st.<k>` and bare parameter `<k>` of the same name
// (a single `Math_Expr` pin `<k>` would alias them — caller must fall back to lossless Odin).
@(private = "file")
_expr_has_state_param_alias :: proc(
	g:            ^Visual_Graph,
	owner_proc:   string,
	raw_expr:     string,
	state_param:  string,
	compound_var: string = "",
) -> bool {
	if raw_expr == "" || state_param == "" do return false
	pref_r, bare_r := _scan_expr_ident_qualification(raw_expr, state_param, context.temp_allocator)
	for k in pref_r {
		if bare_r[k] {
			if _, _, is_p := _owner_proc_param_pin(g, owner_proc, k); is_p {
				return true
			}
		}
	}
	if compound_var != "" && bare_r[compound_var] {
		if _, _, is_p := _owner_proc_param_pin(g, owner_proc, compound_var); is_p {
			return true
		}
	}
	return false
}

_lift_stmt_list_to_exec_chain :: proc(
	g:                  ^Visual_Graph,
	stmts:              []^ast.Stmt,
	src:                string,
	hot_alias:          string,
	import_aliases:     map[string]string,
	custom_event_names: map[string]^ast.Proc_Lit,
	owner_proc:         string,
	state_param:        string,
	prev_uid:           int,
	prev_out_pin:       int,
	depth:              int,
	parent_locals:      ^map[string]bool = nil,
	in_loop:            bool             = false,
	bounded_helpers:    map[string]_Lifted_Bounded_Helper = nil,
	elif_depth:         int              = 0,
	is_inline_preview:  bool             = false,
) -> (last_uid: int, last_pin: int) {
	cur_uid := prev_uid
	cur_pin := prev_out_pin
	if depth > 12 || elif_depth > 64 {
		// Never silently drop deeply nested statements: preserve the exact verbatim Odin slice
		// in a lossless inline `Odin_Stmt_N` node wired to `(cur_uid, cur_pin)`!
		first_off := -1
		last_off  := -1
		for st in stmts {
			if st == nil do continue
			if _, is_empty := st.derived_stmt.(^ast.Empty_Stmt); is_empty do continue
			if first_off < 0 || st.pos.offset < first_off do first_off = st.pos.offset
			if st.end.offset > last_off do last_off = st.end.offset
		}
		if first_off >= 0 && last_off > first_off {
			raw_deep := _slice_ast_text(src, first_off, last_off)
			if raw_deep != "" {
				fn_uid := vg_add_node(g, .Odin_Function_Node, {}, fmt.tprintf("Odin_Stmt_%d", g.next_uid + 1))
				if fn := vg_find_node(g, fn_uid); fn != nil {
					if owner_proc != "" do fn.owner_proc = strings.clone(owner_proc)
					if fn.odin_body != "" do delete(fn.odin_body)
					fn.odin_body = strings.clone(raw_deep)
					for &p in fn.inputs  do _vg_destroy_pin_strings(&p)
					for &p in fn.outputs do _vg_destroy_pin_strings(&p)
					clear(&fn.inputs)
					clear(&fn.outputs)
					append(&fn.inputs,  VG_Pin_Def{name = strings.clone("Exec"), pin_type = .Exec})
					append(&fn.outputs, VG_Pin_Def{name = strings.clone("Exec"), pin_type = .Exec})
				}
				append(&g.wires, VG_Wire{from_uid = cur_uid, from_pin = cur_pin, to_uid = fn_uid, to_pin = 0})
				return fn_uid, 0
			}
		}
		return cur_uid, cur_pin
	}

	block_locals := make(map[string]bool, parent_locals != nil ? len(parent_locals^) + 4 : 4, context.temp_allocator)
	if parent_locals != nil {
		for k, v in parent_locals^ do block_locals[k] = v
	}

	for st, st_idx in stmts {
		if st == nil do continue
		#partial switch s in st.derived_stmt {
		case ^ast.Empty_Stmt:
			continue

		case ^ast.Branch_Stmt:
			if in_loop && s.label == nil && (s.tok.kind == .Break || s.tok.kind == .Continue) {
				kind: VG_Node_Kind = .Break_Loop if s.tok.kind == .Break else .Continue_Loop
				b_uid := vg_add_node(g, kind, {})
				if bn := vg_find_node(g, b_uid); bn != nil && owner_proc != "" {
					bn.owner_proc = strings.clone(owner_proc)
				}
				append(&g.wires, VG_Wire{from_uid = cur_uid, from_pin = cur_pin, to_uid = b_uid, to_pin = 0})
				return b_uid, 0
			}

		case ^ast.Assign_Stmt:
			// 1. Discard assignment `_ = hot.bind_action(...)` / `_ = hot.bind_vector(...)` / `_ = hot.bind_debug_key(...)`!
			//    Matches exact syntax emitted by `transpiler.odin` AND idiomatic user Odin code.
			if len(s.lhs) == 1 && len(s.rhs) == 1 && s.op.kind == .Eq {
				if lid, is_lid := s.lhs[0].derived_expr.(^ast.Ident); is_lid && lid.name == "_" {
					if _, is_rid := s.rhs[0].derived_expr.(^ast.Ident); is_rid {
						continue
					}
					if call, is_call := s.rhs[0].derived_expr.(^ast.Call_Expr); is_call {
						if nuid, npin, ok_l := _try_lift_hot_call_expr(g, call, src, hot_alias, import_aliases, custom_event_names, owner_proc, state_param, cur_uid, cur_pin, &block_locals, bounded_helpers); ok_l {
							cur_uid = nuid
							cur_pin = npin
							continue
						}
					}
				}
			}
			// 2. Detect `st.<var> = <expr>` AND compound assignments (`+=`, `-=`, `*=`, `/=`) where `<var>` is a Blueprint State variable!
			is_state_assign_op := s.op.kind == .Eq || s.op.kind == .Add_Eq || s.op.kind == .Sub_Eq || s.op.kind == .Mul_Eq || s.op.kind == .Quo_Eq
			if len(s.lhs) == 1 && len(s.rhs) == 1 && is_state_assign_op {
				var_nm := ""
				if sel, is_sel := s.lhs[0].derived_expr.(^ast.Selector_Expr); is_sel && sel.field != nil {
					if base_id, is_bid := sel.expr.derived_expr.(^ast.Ident); is_bid && (base_id.name == state_param || base_id.name == "st" || base_id.name == "bp" || base_id.name == "_bp") {
						var_nm = sel.field.name
					}
				} else if id, is_id := s.lhs[0].derived_expr.(^ast.Ident); is_id {
					_, _, is_param_lhs := _owner_proc_param_pin(g, owner_proc, id.name)
					if !block_locals[id.name] && !is_param_lhs && vg_find_var_index(g, id.name) >= 0 {
						var_nm = id.name
					}
				}
				var_idx := var_nm != "" ? vg_find_var_index(g, var_nm) : -1
				if var_idx >= 0 {
					// Container/array variables (e.g. fixed-array scalar broadcasts `st.arr = 5.0`
					// or `st.arr += 1.0`, slices, dynamic/bounded arrays) must NEVER be mis-lifted
					// into scalar `Set_Variable` / `Math_Expr` nodes — fall through to lossless Odin!
					if g.variables[var_idx].is_array || vg_resolve_container_kind(g.variables[var_idx]) != .Single {
						break
					}
					// Guard against stuffing non-scalar or 64-bit expressions into scalar-f32 `.Math_Expr`!
					v_pt := g.variables[var_idx].pin_type
					is_64bit_var := v_pt == .Int64 || v_pt == .U64 || v_pt == .F64
					allow_bool := s.op.kind == .Eq && v_pt == .Bool
					rhs_is_motion := false
					rhs_motion_expr := s.rhs[0]
					if s.op.kind == .Eq && s.rhs[0] != nil {
						rhs_chk := s.rhs[0]
						if pe, is_p := rhs_chk.derived_expr.(^ast.Paren_Expr); is_p && pe.expr != nil {
							rhs_chk = pe.expr
						}
						if ce, is_c := rhs_chk.derived_expr.(^ast.Call_Expr); is_c && len(ce.args) == 1 {
							if tid, is_tid := ce.expr.derived_expr.(^ast.Ident); is_tid && (tid.name == "f32" || tid.name == "f64") {
								rhs_chk = ce.args[0]
							}
						}
						if ce, is_c := rhs_chk.derived_expr.(^ast.Call_Expr); is_c {
							if sel, is_sel := ce.expr.derived_expr.(^ast.Selector_Expr); is_sel && sel.field != nil {
								if pid, is_pid := sel.expr.derived_expr.(^ast.Ident); is_pid && pid.name == "motion" {
									if sel.field.name == "rig_eval_get_param" || sel.field.name == "rig_get_control_scalar" {
										fb_ok := true
										if sel.field.name == "rig_eval_get_param" {
											if len(ce.args) < 2 || ce.args[1] == nil {
												fb_ok = false
											} else {
												pa := ce.args[1]
												if fv_p, is_fv := pa.derived_expr.(^ast.Field_Value); is_fv && fv_p.value != nil do pa = fv_p.value
												raw_pa := strings.trim_space(_slice_ast_text(src, pa.pos.offset, pa.end.offset))
												if len(raw_pa) < 2 || raw_pa[0] != '"' || raw_pa[len(raw_pa) - 1] != '"' do fb_ok = false
											}
										}
										if fb_ok && sel.field.name == "rig_eval_get_param" && len(ce.args) >= 3 && ce.args[2] != nil {
											fb_arg := ce.args[2]
											if fv_a, is_fv := fb_arg.derived_expr.(^ast.Field_Value); is_fv && fv_a.value != nil {
												fb_arg = fv_a.value
											}
											if fc, is_fc := fb_arg.derived_expr.(^ast.Call_Expr); is_fc && len(fc.args) == 1 {
												if fi, is_fi := fc.expr.derived_expr.(^ast.Ident); is_fi && (fi.name == "f32" || fi.name == "f64") {
													fb_arg = fc.args[0]
												}
											}
											fb_ok = _is_liftable_scalar_expr(fb_arg, g, state_param, owner_proc, false, &block_locals)
										}
										if fb_ok {
											rhs_is_motion = true
											rhs_motion_expr = rhs_chk
										}
									}
								}
							}
						}
					}
					rhs_is_literal := false
					rhs_is_str_lit := false
					rhs_is_state_var := false
					if s.op.kind == .Eq && s.rhs[0] != nil {
						raw_check := strings.trim_space(_slice_ast_text(src, s.rhs[0].pos.offset, s.rhs[0].end.offset))
						if _, _, _, _, ok_num := _parse_odin_num_lit(raw_check); ok_num {
							rhs_is_literal = true
						} else if bl, is_bl := s.rhs[0].derived_expr.(^ast.Basic_Lit); is_bl && bl.tok.kind == .String && len(bl.tok.text) >= 2 {
							rhs_is_literal = true
							rhs_is_str_lit = true
						} else if v_pt == .String || v_pt == .Asset {
							if sel_r, is_sr := s.rhs[0].derived_expr.(^ast.Selector_Expr); is_sr && sel_r.field != nil {
								if bid_r, ok_br := sel_r.expr.derived_expr.(^ast.Ident); ok_br && state_param != "" && bid_r.name == state_param {
									if src_vi := vg_find_var_index(g, sel_r.field.name); src_vi >= 0 && g.variables[src_vi].pin_type == v_pt {
										rhs_is_state_var = true
									}
								}
							} else if id_r, is_ir := s.rhs[0].derived_expr.(^ast.Ident); is_ir {
								_, _, is_p_str := _owner_proc_param_pin(g, owner_proc, id_r.name)
								if !block_locals[id_r.name] && !is_p_str {
									if src_vi := vg_find_var_index(g, id_r.name); src_vi >= 0 && g.variables[src_vi].pin_type == v_pt {
										rhs_is_state_var = true
									}
								}
							}
						}
					}
					is_int_var := v_pt == .Int || v_pt == .Int64 || v_pt == .I8 || v_pt == .I16 || v_pt == .U8 || v_pt == .U16 || v_pt == .U32 || v_pt == .U64
					// Integer `/=` must preserve integer truncating division semantics rather than lifting to f32 Math_Expr!
					if is_int_var && s.op.kind == .Quo_Eq do break
					is_str_assign := (v_pt == .String || v_pt == .Asset) && (rhs_is_str_lit || rhs_is_state_var)
					is_scalar_var := v_pt == .Float || v_pt == .Int || v_pt == .Bool || v_pt == .U32 || v_pt == .U8 || (is_64bit_var && rhs_is_literal) || is_str_assign
					rhs_is_simple := rhs_is_literal || rhs_is_motion || is_str_assign || (!is_64bit_var && _is_liftable_scalar_expr(s.rhs[0], g, state_param, owner_proc, allow_bool, &block_locals))
					if !is_scalar_var || !rhs_is_simple {
						// Fall through to lossless inline `Odin_Function_Node`!
						break
					}
					raw_rhs_expr := strings.trim_space(_slice_ast_text(src, s.rhs[0].pos.offset, s.rhs[0].end.offset))
					rhs_had_state_prefix := false
					if sel_r, is_sr := s.rhs[0].derived_expr.(^ast.Selector_Expr); is_sr && sel_r.field != nil {
						if bid_r, ok_br := sel_r.expr.derived_expr.(^ast.Ident); ok_br && state_param != "" && bid_r.name == state_param {
							rhs_had_state_prefix = true
						}
					}
					// If an expression mixes BOTH `st.x` and bare parameter `x` of the same name,
					// a single `Math_Expr` pin `x` would alias them — fall back to lossless inline Odin!
					if !rhs_is_literal && !rhs_is_motion && !is_str_assign {
						if _expr_has_state_param_alias(g, owner_proc, raw_rhs_expr, state_param, s.op.kind != .Eq ? var_nm : "") {
							break
						}
					}
					set_uid := vg_add_node(g, .Set_Variable, {}, var_nm)
					if sn := vg_find_node(g, set_uid); sn != nil && owner_proc != "" {
						sn.owner_proc = strings.clone(owner_proc)
					}
					append(&g.wires, VG_Wire{from_uid = cur_uid, from_pin = cur_pin, to_uid = set_uid, to_pin = 0})

					rhs_txt := raw_rhs_expr
					raw_expr_for_wire := raw_rhs_expr
					// Strip `st.` prefix at token boundaries only so `first.x` / `"st.x"` stay intact!
					if state_param != "" {
						rhs_txt = _strip_state_param_prefix(rhs_txt, state_param, context.temp_allocator)
					}
					if s.op.kind != .Eq {
						bin_op := "+"
						#partial switch s.op.kind {
						case .Sub_Eq: bin_op = "-"
						case .Mul_Eq: bin_op = "*"
						case .Quo_Eq: bin_op = "/"
						}
						rhs_txt = fmt.tprintf("(%s) %s (%s)", var_nm, bin_op, rhs_txt)
						if state_param != "" {
							raw_expr_for_wire = fmt.tprintf("(%s.%s) %s (%s)", state_param, var_nm, bin_op, raw_rhs_expr)
						}
					}
					if s.op.kind == .Eq && (rhs_txt == "true" || rhs_txt == "false") {
						if sn := vg_find_node(g, set_uid); sn != nil && len(sn.inputs) > 1 {
							sn.inputs[1].default_bool = rhs_txt == "true"
						}
					} else if bl, is_str_lit := s.rhs[0].derived_expr.(^ast.Basic_Lit); s.op.kind == .Eq && is_str_lit && bl.tok.kind == .String && len(bl.tok.text) >= 2 {
						if sn := vg_find_node(g, set_uid); sn != nil && len(sn.inputs) > 1 {
							if sn.inputs[1].default_str != "" do delete(sn.inputs[1].default_str)
							if uq, ok_uq := _unquote_odin_string_lit(bl.tok.text, context.allocator); ok_uq {
								sn.inputs[1].default_str = uq
							} else {
								sn.inputs[1].default_str = strings.clone(bl.tok.text[1 : len(bl.tok.text) - 1])
							}
						}
					} else if fv, f64v, iv, uv, ok_num := _parse_odin_num_lit(rhs_txt); s.op.kind == .Eq && ok_num {
						if sn := vg_find_node(g, set_uid); sn != nil && len(sn.inputs) > 1 {
							sn.inputs[1].default_f32 = fv
							sn.inputs[1].default_f64 = f64v
							sn.inputs[1].default_u64 = uv
							sn.inputs[1].default_int = i32(iv)
							sn.inputs[1].default_i64 = iv
						}
					} else {
						direct_wired := false
						// Bare identifier RHS checks `owner_proc` params BEFORE State fields; explicit `st.<var>` binds State!
						if s.op.kind == .Eq && !rhs_had_state_prefix {
							if e_uid, e_pin, ok_p := _owner_proc_param_pin(g, owner_proc, rhs_txt); ok_p {
								append(&g.wires, VG_Wire{from_uid = e_uid, from_pin = e_pin, to_uid = set_uid, to_pin = 1})
								direct_wired = true
							}
						}
						if !direct_wired && s.op.kind == .Eq && vg_find_var_index(g, rhs_txt) >= 0 {
							gv_uid := vg_add_node(g, .Get_Variable, {}, rhs_txt)
							if gvn := vg_find_node(g, gv_uid); gvn != nil && owner_proc != "" do gvn.owner_proc = strings.clone(owner_proc)
							append(&g.wires, VG_Wire{from_uid = gv_uid, from_pin = 0, to_uid = set_uid, to_pin = 1})
							direct_wired = true
						}
						if !direct_wired && s.op.kind == .Eq {
							if m_uid, m_out, fb_e, ok_m := _try_lift_pure_motion_call(g, rhs_motion_expr, src, owner_proc); ok_m {
								if fb_e != nil {
									fb_raw := strings.trim_space(_slice_ast_text(src, fb_e.pos.offset, fb_e.end.offset))
									fb_had_st := false
									if sel_fb, is_sf := fb_e.derived_expr.(^ast.Selector_Expr); is_sf && sel_fb.field != nil {
										if bid_fb, ok_bf := sel_fb.expr.derived_expr.(^ast.Ident); ok_bf && state_param != "" && bid_fb.name == state_param {
											fb_had_st = true
										}
									}
									fb_txt := state_param != "" ? _strip_state_param_prefix(fb_raw, state_param, context.temp_allocator) : fb_raw
									if !fb_had_st {
										if e_uid, e_pin, ok_p := _owner_proc_param_pin(g, owner_proc, fb_txt); ok_p {
											append(&g.wires, VG_Wire{from_uid = e_uid, from_pin = e_pin, to_uid = m_uid, to_pin = 1})
										} else if vg_find_var_index(g, fb_txt) >= 0 {
											gv_uid := vg_add_node(g, .Get_Variable, {}, fb_txt)
											if gvn := vg_find_node(g, gv_uid); gvn != nil && owner_proc != "" do gvn.owner_proc = strings.clone(owner_proc)
											append(&g.wires, VG_Wire{from_uid = gv_uid, from_pin = 0, to_uid = m_uid, to_pin = 1})
										} else if _is_liftable_scalar_expr(fb_e, g, state_param, owner_proc, false, &block_locals) {
											me_uid := vg_add_node(g, .Math_Expr, {}, fb_txt)
											_wire_math_expr_inputs(g, me_uid, owner_proc, state_param, fb_raw)
											append(&g.wires, VG_Wire{from_uid = me_uid, from_pin = 0, to_uid = m_uid, to_pin = 1})
										}
									} else if vg_find_var_index(g, fb_txt) >= 0 {
										gv_uid := vg_add_node(g, .Get_Variable, {}, fb_txt)
										if gvn := vg_find_node(g, gv_uid); gvn != nil && owner_proc != "" do gvn.owner_proc = strings.clone(owner_proc)
										append(&g.wires, VG_Wire{from_uid = gv_uid, from_pin = 0, to_uid = m_uid, to_pin = 1})
									}
								}
								append(&g.wires, VG_Wire{from_uid = m_uid, from_pin = m_out, to_uid = set_uid, to_pin = 1})
								direct_wired = true
							}
						}
						if !direct_wired {
							// Create inline `Math_Expr` feeding `Set_Variable` pin 1 and auto-wire State vars & Custom Event params!
							m_uid := vg_add_node(g, .Math_Expr, {}, rhs_txt)
							_wire_math_expr_inputs(g, m_uid, owner_proc, state_param, raw_expr_for_wire)
							append(&g.wires, VG_Wire{from_uid = m_uid, from_pin = 0, to_uid = set_uid, to_pin = 1})
						}
					}
					cur_uid = set_uid
					cur_pin = 0
					continue
				} else if is_inline_preview && s.op.kind == .Eq && s.rhs[0] != nil {
					// In inline-expanded preview bubbles, also lift `<param>.<field> = <expr>`
					// (e.g. `c.speed = 1.0` on `proc(c: ^TestMarker)`) into a clean `Set c.speed` node!
					if sel_p, is_sp := s.lhs[0].derived_expr.(^ast.Selector_Expr); is_sp && sel_p.field != nil {
						if bid_p, is_bp := sel_p.expr.derived_expr.(^ast.Ident); is_bp {
							if _, _, ok_pp := _owner_proc_param_pin(g, owner_proc, bid_p.name); ok_pp {
								rhs_raw := strings.trim_space(_slice_ast_text(src, s.rhs[0].pos.offset, s.rhs[0].end.offset))
								can_lift_rhs := rhs_raw == "true" || rhs_raw == "false"
								if !can_lift_rhs {
									if _, _, _, _, ok_n := _parse_odin_num_lit(rhs_raw); ok_n {
										can_lift_rhs = true
									} else if bl, is_bl := s.rhs[0].derived_expr.(^ast.Basic_Lit); is_bl && bl.tok.kind == .String && len(bl.tok.text) >= 2 {
										can_lift_rhs = true
									} else if _, _, ok_rp := _owner_proc_param_pin(g, owner_proc, rhs_raw); ok_rp {
										can_lift_rhs = true
									} else if _is_liftable_scalar_expr(s.rhs[0], g, state_param, owner_proc, false, &block_locals) {
										can_lift_rhs = true
									}
								}
								if can_lift_rhs {
									dotted := fmt.tprintf("%s.%s", bid_p.name, sel_p.field.name)
									set_uid := vg_add_node(g, .Set_Variable, {}, dotted)
									if sn := vg_find_node(g, set_uid); sn != nil && owner_proc != "" {
										sn.owner_proc = strings.clone(owner_proc)
									}
									append(&g.wires, VG_Wire{from_uid = cur_uid, from_pin = cur_pin, to_uid = set_uid, to_pin = 0})
									if rhs_raw == "true" || rhs_raw == "false" {
										if sn := vg_find_node(g, set_uid); sn != nil && len(sn.inputs) > 1 {
											sn.inputs[1].default_bool = rhs_raw == "true"
										}
									} else if bl, is_bl := s.rhs[0].derived_expr.(^ast.Basic_Lit); is_bl && bl.tok.kind == .String && len(bl.tok.text) >= 2 {
										if sn := vg_find_node(g, set_uid); sn != nil && len(sn.inputs) > 1 {
											if sn.inputs[1].default_str != "" do delete(sn.inputs[1].default_str)
											if uq, ok_uq := _unquote_odin_string_lit(bl.tok.text, context.allocator); ok_uq {
												sn.inputs[1].default_str = uq
											} else {
												sn.inputs[1].default_str = strings.clone(bl.tok.text[1 : len(bl.tok.text) - 1])
											}
										}
									} else if fv, f64v, iv, uv, ok_n := _parse_odin_num_lit(rhs_raw); ok_n {
										if sn := vg_find_node(g, set_uid); sn != nil && len(sn.inputs) > 1 {
											sn.inputs[1].default_f32 = fv
											sn.inputs[1].default_f64 = f64v
											sn.inputs[1].default_u64 = uv
											sn.inputs[1].default_int = i32(iv)
											sn.inputs[1].default_i64 = iv
										}
									} else if pe_uid, pe_pin, ok_rp := _owner_proc_param_pin(g, owner_proc, rhs_raw); ok_rp {
										append(&g.wires, VG_Wire{from_uid = pe_uid, from_pin = pe_pin, to_uid = set_uid, to_pin = 1})
									} else {
										m_uid := vg_add_node(g, .Math_Expr, {}, rhs_raw)
										_wire_math_expr_inputs(g, m_uid, owner_proc, state_param, rhs_raw)
										append(&g.wires, VG_Wire{from_uid = m_uid, from_pin = 0, to_uid = set_uid, to_pin = 1})
									}
									cur_uid = set_uid
									cur_pin = 0
									continue
								}
							}
						}
					}
				}
			}

		case ^ast.If_Stmt:
			if s.init == nil && s.else_stmt == nil && s.cond != nil && s.body != nil {
				cond_raw := strings.trim_space(_slice_ast_text(src, s.cond.pos.offset, s.cond.end.offset))
				if cond_raw == "!st._inited" {
					continue
				}
				if cond_raw == "st == nil" {
					is_ret := false
					if _, ok_r := s.body.derived_stmt.(^ast.Return_Stmt); ok_r {
						is_ret = true
					} else if blk, ok_b := s.body.derived_stmt.(^ast.Block_Stmt); ok_b && len(blk.stmts) == 1 && blk.stmts[0] != nil {
						if _, ok_br := blk.stmts[0].derived_stmt.(^ast.Return_Stmt); ok_br {
							is_ret = true
						}
					}
					if is_ret do continue
				}
			}
			// In transient inline-expanded preview bubbles, also lift pointer-param nil-guards
			// (e.g. `if c == nil do return` / `if c != nil { ... }`) into a real visual Branch_If -> Proc_Return
			// flow instead of collapsing the whole procedure body into one opaque Odin_Stmt blob!
			is_ptr_nil_guard := false
			nil_guard_param  := ""
			if is_inline_preview && s.init == nil && s.cond != nil && s.body != nil {
				if be, ok_be := s.cond.derived_expr.(^ast.Binary_Expr); ok_be && (be.op.kind == .Cmp_Eq || be.op.kind == .Not_Eq) {
					lid, l_ok := be.left.derived_expr.(^ast.Ident)
					rid, r_ok := be.right.derived_expr.(^ast.Ident)
					cand_p := ""
					if l_ok && r_ok && rid.name == "nil" && lid.name != "nil" {
						cand_p = lid.name
					} else if l_ok && r_ok && lid.name == "nil" && rid.name != "nil" {
						cand_p = rid.name
					}
					if cand_p != "" {
						if _, _, has_p := _owner_proc_param_pin(g, owner_proc, cand_p); has_p {
							is_ptr_nil_guard = true
							nil_guard_param  = cand_p
						}
					}
				}
			}
			if is_ptr_nil_guard {
				is_early_ret := false
				if s.else_stmt == nil {
					if _, ok_r := s.body.derived_stmt.(^ast.Return_Stmt); ok_r {
						is_early_ret = true
					} else if blk, ok_b := s.body.derived_stmt.(^ast.Block_Stmt); ok_b && len(blk.stmts) == 1 && blk.stmts[0] != nil {
						if _, ok_br := blk.stmts[0].derived_stmt.(^ast.Return_Stmt); ok_br {
							is_early_ret = true
						}
					}
				}
				br_uid := vg_add_node(g, .Branch_If, {})
				if bn := vg_find_node(g, br_uid); bn != nil && owner_proc != "" {
					bn.owner_proc = strings.clone(owner_proc)
				}
				append(&g.wires, VG_Wire{from_uid = cur_uid, from_pin = cur_pin, to_uid = br_uid, to_pin = 0})

				raw_cond := strings.trim_space(_slice_ast_text(src, s.cond.pos.offset, s.cond.end.offset))
				m_uid := vg_add_node(g, .Math_Expr, {}, raw_cond)
				if mn := vg_find_node(g, m_uid); mn != nil {
					if owner_proc != "" do mn.owner_proc = strings.clone(owner_proc)
					if e_uid, e_pin, ok_ep := _owner_proc_param_pin(g, owner_proc, nil_guard_param); ok_ep {
						for ip, ipi in mn.inputs {
							if ip.name == nil_guard_param {
								append(&g.wires, VG_Wire{from_uid = e_uid, from_pin = e_pin, to_uid = m_uid, to_pin = ipi})
								break
							}
						}
					}
				}
				append(&g.wires, VG_Wire{from_uid = m_uid, from_pin = 0, to_uid = br_uid, to_pin = 1})

				if blk, ok_b := s.body.derived_stmt.(^ast.Block_Stmt); ok_b {
					_, _ = _lift_stmt_list_to_exec_chain(g, blk.stmts, src, hot_alias, import_aliases, custom_event_names, owner_proc, state_param, br_uid, 0, depth + 1, &block_locals, in_loop, bounded_helpers, 0, true)
				} else {
					body_single := [1]^ast.Stmt{s.body}
					_, _ = _lift_stmt_list_to_exec_chain(g, body_single[:], src, hot_alias, import_aliases, custom_event_names, owner_proc, state_param, br_uid, 0, depth + 1, &block_locals, in_loop, bounded_helpers, 0, true)
				}
				if s.else_stmt != nil {
					if eblk, ok_eb := s.else_stmt.derived_stmt.(^ast.Block_Stmt); ok_eb {
						_, _ = _lift_stmt_list_to_exec_chain(g, eblk.stmts, src, hot_alias, import_aliases, custom_event_names, owner_proc, state_param, br_uid, 1, depth + 1, &block_locals, in_loop, bounded_helpers, 0, true)
					} else {
						else_single := [1]^ast.Stmt{s.else_stmt}
						_, _ = _lift_stmt_list_to_exec_chain(g, else_single[:], src, hot_alias, import_aliases, custom_event_names, owner_proc, state_param, br_uid, 1, depth + 1, &block_locals, in_loop, bounded_helpers, 0, true)
					}
					cur_uid = br_uid
					cur_pin = 1
				} else if is_early_ret {
					// Early-return nil guard (`if c == nil do return`): continue straight from False pin!
					cur_uid = br_uid
					cur_pin = 1
				} else {
					cur_uid = br_uid
					cur_pin = 0
				}
				continue
			}

			if s.init == nil && s.body != nil && (s.cond == nil || (_is_liftable_scalar_expr(s.cond, g, state_param, owner_proc, false, &block_locals) && !_expr_has_state_param_alias(g, owner_proc, _slice_ast_text(src, s.cond.pos.offset, s.cond.end.offset), state_param))) {
				has_after := false
				for nxt_i in st_idx + 1 ..< len(stmts) {
					if stmts[nxt_i] == nil do continue
					if _, is_emp := stmts[nxt_i].derived_stmt.(^ast.Empty_Stmt); is_emp do continue
					has_after = true
					break
				}
				seq_uid := 0
				if has_after {
					seq_uid = vg_add_node(g, .Sequence, {})
					if sqn := vg_find_node(g, seq_uid); sqn != nil && owner_proc != "" {
						sqn.owner_proc = strings.clone(owner_proc)
					}
					append(&g.wires, VG_Wire{from_uid = cur_uid, from_pin = cur_pin, to_uid = seq_uid, to_pin = 0})
				}

				br_uid := vg_add_node(g, .Branch_If, {})
				if bn := vg_find_node(g, br_uid); bn != nil && owner_proc != "" {
					bn.owner_proc = strings.clone(owner_proc)
				}
				if seq_uid != 0 {
					append(&g.wires, VG_Wire{from_uid = seq_uid, from_pin = 0, to_uid = br_uid, to_pin = 0})
				} else {
					append(&g.wires, VG_Wire{from_uid = cur_uid, from_pin = cur_pin, to_uid = br_uid, to_pin = 0})
				}
				if s.cond != nil {
					raw_cond := _slice_ast_text(src, s.cond.pos.offset, s.cond.end.offset)
					cond_txt := state_param != "" ? _strip_state_param_prefix(raw_cond, state_param, context.temp_allocator) : raw_cond
					m_uid := vg_add_node(g, .Math_Expr, {}, cond_txt)
					_wire_math_expr_inputs(g, m_uid, owner_proc, state_param, raw_cond)
					append(&g.wires, VG_Wire{from_uid = m_uid, from_pin = 0, to_uid = br_uid, to_pin = 1})
				}
				if s.body != nil {
					if blk, ok_b := s.body.derived_stmt.(^ast.Block_Stmt); ok_b {
						_, _ = _lift_stmt_list_to_exec_chain(g, blk.stmts, src, hot_alias, import_aliases, custom_event_names, owner_proc, state_param, br_uid, 0, depth + 1, &block_locals, in_loop, bounded_helpers)
					} else {
						// Preserve single-statement `if cond do stmt` bodies losslessly!
						body_single := [1]^ast.Stmt{s.body}
						_, _ = _lift_stmt_list_to_exec_chain(g, body_single[:], src, hot_alias, import_aliases, custom_event_names, owner_proc, state_param, br_uid, 0, depth + 1, &block_locals, in_loop, bounded_helpers)
					}
				}
				if s.else_stmt != nil {
					if eblk, ok_eb := s.else_stmt.derived_stmt.(^ast.Block_Stmt); ok_eb {
						_, _ = _lift_stmt_list_to_exec_chain(g, eblk.stmts, src, hot_alias, import_aliases, custom_event_names, owner_proc, state_param, br_uid, 1, depth + 1, &block_locals, in_loop, bounded_helpers)
					} else {
						// Flat `else if` chains advance `elif_depth` without consuming structural nesting `depth`
						// (and still fall back losslessly to inline Odin if `elif_depth > 64`).
						_, is_elif := s.else_stmt.derived_stmt.(^ast.If_Stmt)
						next_d  := depth if is_elif else (depth + 1)
						next_ed := (elif_depth + 1) if is_elif else 0
						else_single := [1]^ast.Stmt{s.else_stmt}
						_, _ = _lift_stmt_list_to_exec_chain(g, else_single[:], src, hot_alias, import_aliases, custom_event_names, owner_proc, state_param, br_uid, 1, next_d, &block_locals, in_loop, bounded_helpers, next_ed)
					}
				}
				if seq_uid != 0 {
					// Statements following `if/else` continue from Sequence `Then 1`, never inside the True branch!
					cur_uid = seq_uid
					cur_pin = 1
				} else {
					cur_uid = br_uid
					cur_pin = 0
				}
				continue
			}

		case ^ast.Value_Decl:
			// Skip generated `st := motion.rig_eval_state_ptr(State, user_data)` prologue on roundtrip
			if len(s.names) == 1 && len(s.values) == 1 {
				if nid, is_nid := s.names[0].derived_expr.(^ast.Ident); is_nid && nid.name == "st" {
					if call, is_call := s.values[0].derived_expr.(^ast.Call_Expr); is_call && call.expr != nil {
						if sel, is_sel := call.expr.derived_expr.(^ast.Selector_Expr); is_sel && sel.field != nil && sel.field.name == "rig_eval_state_ptr" {
							continue
						}
					}
				}
			}
			// Lift `_ := hot.bind_action(...)` when LHS is discard `_`
			if len(s.names) == 1 && len(s.values) == 1 {
				if nid, is_nid := s.names[0].derived_expr.(^ast.Ident); is_nid && nid.name == "_" {
					if call, is_call := s.values[0].derived_expr.(^ast.Call_Expr); is_call {
						if nuid, npin, ok_l := _try_lift_hot_call_expr(g, call, src, hot_alias, import_aliases, custom_event_names, owner_proc, state_param, cur_uid, cur_pin, &block_locals, bounded_helpers); ok_l {
							cur_uid = nuid
							cur_pin = npin
							continue
						}
					}
				}
			}
			// Track local variable declarations so bare locals shadowing a State field name
			// (`speed := 10.0; st.speed = speed * dt`) are never mis-lifted as State variables!
			for nm in s.names {
				if id, is_id := nm.derived_expr.(^ast.Ident); is_id && id.name != "" && id.name != "_" {
					block_locals[id.name] = true
				}
			}

		case ^ast.Expr_Stmt:
			// Skip ONLY generated compile-time `#assert(size_of(...) <= motion.MOTION_RIG_STATE_BYTES)` guards
			// (preserve all user-authored `#assert(...)` statements via lossless `Odin_Stmt_N`).
			if call_a, ok_ca := s.expr.derived_expr.(^ast.Call_Expr); ok_ca && call_a.expr != nil {
				if bd, ok_bd := call_a.expr.derived_expr.(^ast.Basic_Directive); ok_bd && bd.name == "assert" {
					if s.pos.offset >= 0 && s.end.offset > s.pos.offset && s.end.offset <= len(src) && strings.contains(src[s.pos.offset:s.end.offset], "MOTION_RIG_STATE_BYTES") {
						continue
					}
				}
			}
			// Lift direct core `hot.*` and imported `pkg.*` calls into first-class Blueprint `.Call_Proc` nodes!
			if call, ok_c := s.expr.derived_expr.(^ast.Call_Expr); ok_c {
				if nuid, npin, ok_l := _try_lift_hot_call_expr(g, call, src, hot_alias, import_aliases, custom_event_names, owner_proc, state_param, cur_uid, cur_pin, &block_locals, bounded_helpers); ok_l {
					cur_uid = nuid
					cur_pin = npin
					continue
				}
			}

		case ^ast.Return_Stmt:
			// Lift `return a, b` directly into a `.Proc_Return` Tunnel Exit node!
			if owner_proc != "" {
				r_uid := vg_add_node(g, .Proc_Return, {}, owner_proc)
				if rn0 := vg_find_node(g, r_uid); rn0 != nil {
					for &ip in rn0.inputs do _vg_destroy_pin_strings(&ip)
					clear(&rn0.inputs)
					entry0 := _vg_find_proc_entry_any(g, owner_proc)
					rn0.is_pure = entry0 != nil && entry0.is_pure
					r_is_pure := rn0.is_pure
					if !r_is_pure {
						append(&rn0.inputs, VG_Pin_Def{name = strings.clone("Exec"), pin_type = .Exec})
					}
					for re, ri in s.results {
						// Re-resolve `rn` and `entry` on every iteration because `vg_add_node` below can reallocate `g.nodes`!
						rn := vg_find_node(g, r_uid)
						if rn == nil do break
						rnm := ri == 0 ? "result" : fmt.tprintf("out_%d", ri)
						raw_r := strings.trim_space(_slice_ast_text(src, re.pos.offset, re.end.offset))
						pt := hot.Hot_Pin_Type.Float
						if raw_r == "true" || raw_r == "false" {
							pt = .Bool
						} else if len(raw_r) >= 2 && raw_r[0] == '"' {
							pt = .String
						}
						append(&rn.inputs, VG_Pin_Def{name = strings.clone(rnm), pin_type = pt})
						pin_i := len(rn.inputs) - 1
						// Wire simple math/state/param expressions cleanly or store all typed numeric defaults
						if fv, f64v, iv, uv, ok_num := _parse_odin_num_lit(raw_r); ok_num {
							rn.inputs[pin_i].default_f32 = fv
							rn.inputs[pin_i].default_f64 = f64v
							rn.inputs[pin_i].default_int = i32(iv)
							rn.inputs[pin_i].default_i64 = iv
							rn.inputs[pin_i].default_u64 = uv
						} else if raw_r == "true" || raw_r == "false" {
							rn.inputs[pin_i].default_bool = (raw_r == "true")
						} else if uq_r, ok_uqr := _unquote_odin_string_lit(raw_r, context.allocator); ok_uqr {
							rn.inputs[pin_i].default_str = uq_r
						} else if raw_r != "" {
							clean_r := raw_r
							had_state_prefix := false
							if state_param != "" {
								stripped := _strip_state_param_prefix(clean_r, state_param, context.temp_allocator)
								had_state_prefix = (stripped != clean_r)
								clean_r = stripped
							}
							is_shadowed_local := !had_state_prefix && block_locals[clean_r]
							direct_w := false
							if !is_shadowed_local && !had_state_prefix {
								if entry := vg_find_custom_proc_node(g, owner_proc); entry != nil {
									for oi in 2 ..< len(entry.outputs) {
										if entry.outputs[oi].name == clean_r {
											rn.inputs[pin_i].pin_type = entry.outputs[oi].pin_type
											append(&g.wires, VG_Wire{from_uid = entry.uid, from_pin = oi, to_uid = r_uid, to_pin = pin_i})
											direct_w = true
											break
										}
									}
								}
							}
							if !direct_w && !is_shadowed_local && vg_find_var_index(g, clean_r) >= 0 {
								vi := vg_find_var_index(g, clean_r)
								rn.inputs[pin_i].pin_type = g.variables[vi].pin_type
								g_uid := vg_add_node(g, .Get_Variable, {}, clean_r)
								if gn := vg_find_node(g, g_uid); gn != nil do gn.owner_proc = strings.clone(owner_proc)
								append(&g.wires, VG_Wire{from_uid = g_uid, from_pin = 0, to_uid = r_uid, to_pin = pin_i})
								direct_w = true
							}
							if !direct_w {
								if _is_liftable_scalar_expr(re, g, state_param, owner_proc, false, &block_locals) && !_expr_has_state_param_alias(g, owner_proc, raw_r, state_param) {
									m_uid := vg_add_node(g, .Math_Expr, {}, clean_r)
									_wire_math_expr_inputs(g, m_uid, owner_proc, state_param, raw_r)
									append(&g.wires, VG_Wire{from_uid = m_uid, from_pin = 0, to_uid = r_uid, to_pin = pin_i})
								} else if rn2 := vg_find_node(g, r_uid); rn2 != nil && pin_i < len(rn2.inputs) {
									// Non-scalar return expression (struct/vec/call/local): preserve verbatim as bound_expr instead of broken Math_Expr!
									vg_pin_set_bound_expr(&rn2.inputs[pin_i], raw_r)
								}
							}
						}
					}
					if !r_is_pure {
						append(&g.wires, VG_Wire{from_uid = cur_uid, from_pin = cur_pin, to_uid = r_uid, to_pin = 0})
					}
				}
				return r_uid, 0
			}

		case ^ast.For_Stmt:
			// Lift `for {}` (infinite loop) and `for cond {}` (condition loop) into a real `.For_Loop` (`.Condition`) node
			// so both visual graph AND Tier-1 VM (with WolfGuard `VG_MAX_LOOP_ITERATIONS` loop fuse) execute it immediately!
			if s.init == nil && s.post == nil && s.body != nil && (s.cond == nil || (_is_liftable_scalar_expr(s.cond, g, state_param, owner_proc, true, &block_locals) && !_expr_has_state_param_alias(g, owner_proc, _slice_ast_text(src, s.cond.pos.offset, s.cond.end.offset), state_param))) {
				l_uid := vg_add_node(g, .For_Loop, {})
				if ln := vg_find_node(g, l_uid); ln != nil {
					if owner_proc != "" do ln.owner_proc = strings.clone(owner_proc)
					vg_configure_for_loop(g, ln, .Condition, "")
					if len(ln.inputs) > 1 {
						ln.inputs[1].default_bool = true
					}
					if s.cond != nil {
						raw_cond := _slice_ast_text(src, s.cond.pos.offset, s.cond.end.offset)
						cond_txt := state_param != "" ? _strip_state_param_prefix(raw_cond, state_param, context.temp_allocator) : raw_cond
						if cond_txt == "true" || cond_txt == "false" {
							if len(ln.inputs) > 1 do ln.inputs[1].default_bool = (cond_txt == "true")
						} else if cond_txt != "" {
							m_uid := vg_add_node(g, .Math_Expr, {}, cond_txt)
							_wire_math_expr_inputs(g, m_uid, owner_proc, state_param, raw_cond)
							append(&g.wires, VG_Wire{from_uid = m_uid, from_pin = 0, to_uid = l_uid, to_pin = 1})
						}
					}
				}
				append(&g.wires, VG_Wire{from_uid = cur_uid, from_pin = cur_pin, to_uid = l_uid, to_pin = 0})
				if s.body != nil {
					if blk, ok_blk := s.body.derived_stmt.(^ast.Block_Stmt); ok_blk {
						_, _ = _lift_stmt_list_to_exec_chain(g, blk.stmts, src, hot_alias, import_aliases, custom_event_names, owner_proc, state_param, l_uid, 0, depth + 1, &block_locals, true, bounded_helpers)
					} else {
						body_single := [1]^ast.Stmt{s.body}
						_, _ = _lift_stmt_list_to_exec_chain(g, body_single[:], src, hot_alias, import_aliases, custom_event_names, owner_proc, state_param, l_uid, 0, depth + 1, &block_locals, true, bounded_helpers)
					}
				}
				cur_uid = l_uid
				cur_pin = 2 // Continue after loop via `Completed` pin
				continue
			}

		case ^ast.Range_Stmt:
			// Preserve named loop variable (`for i in 0..<n { use(i) }`) by keeping it as lossless inline Odin
			// whenever a non-`_` loop variable is bound; otherwise lift literal-bound range loops to `.For_Loop`!
			has_named_loop_var := false
			for ve in s.vals {
				if ve == nil do continue
				if vid, ok_v := ve.derived_expr.(^ast.Ident); ok_v && vid.name != "_" {
					has_named_loop_var = true
					break
				}
			}
			if !has_named_loop_var && s.init == nil && s.label == nil && s.expr != nil && s.body != nil {
				if bin, ok_b := s.expr.derived_expr.(^ast.Binary_Expr); ok_b && (bin.op.kind == .Range_Full || bin.op.kind == .Range_Half) {
					lo_s := strings.trim_space(_slice_ast_text(src, bin.left.pos.offset, bin.left.end.offset))
					hi_s := strings.trim_space(_slice_ast_text(src, bin.right.pos.offset, bin.right.end.offset))
					lo_v, ok_lo := strconv.parse_int(lo_s)
					hi_v, ok_hi := strconv.parse_int(hi_s)
					if ok_lo && ok_hi {
						l_uid := vg_add_node(g, .For_Loop, {})
						if ln := vg_find_node(g, l_uid); ln != nil {
							if owner_proc != "" do ln.owner_proc = strings.clone(owner_proc)
							ln.for_mode = bin.op.kind == .Range_Half ? .Range_Half_Open : .Range_Inclusive
							ln.loop_reverse = s.reverse
							if len(ln.inputs) > 1 do ln.inputs[1].default_int = i32(lo_v)
							if len(ln.inputs) > 2 do ln.inputs[2].default_int = i32(hi_v)
						}
						append(&g.wires, VG_Wire{from_uid = cur_uid, from_pin = cur_pin, to_uid = l_uid, to_pin = 0})
						if blk, ok_blk := s.body.derived_stmt.(^ast.Block_Stmt); ok_blk {
							_, _ = _lift_stmt_list_to_exec_chain(g, blk.stmts, src, hot_alias, import_aliases, custom_event_names, owner_proc, state_param, l_uid, 0, depth + 1, &block_locals, true, bounded_helpers)
						} else {
							body_single := [1]^ast.Stmt{s.body}
							_, _ = _lift_stmt_list_to_exec_chain(g, body_single[:], src, hot_alias, import_aliases, custom_event_names, owner_proc, state_param, l_uid, 0, depth + 1, &block_locals, true, bounded_helpers)
						}
						cur_uid = l_uid
						cur_pin = 2 // Continue after loop via `Completed` pin
						continue
					}
				}
			}
		}

		// Any complex or unrecognized Odin statement stays 100% lossless in an inline `Odin_Function_Node`!
		// Coalesce consecutive raw statements in the same block so multi-line local scopes (`pos := ...; pos.y += ...`) stay intact!
		raw_stmt := _slice_ast_text(src, st.pos.offset, st.end.offset)
		if raw_stmt == "" do continue
		if prev_n := vg_find_node(g, cur_uid); prev_n != nil && cur_pin == 0 && vg_is_inline_odin_stmt_node(prev_n) {
			joined := prev_n.odin_body != "" ? strings.concatenate({prev_n.odin_body, "\n", raw_stmt}) : strings.clone(raw_stmt)
			if prev_n.odin_body != "" do delete(prev_n.odin_body)
			prev_n.odin_body = joined
			continue
		}
		fn_uid := vg_add_node(g, .Odin_Function_Node, {}, fmt.tprintf("Odin_Stmt_%d", g.next_uid + 1))
		if fn := vg_find_node(g, fn_uid); fn != nil {
			if owner_proc != "" do fn.owner_proc = strings.clone(owner_proc)
			if fn.odin_body != "" do delete(fn.odin_body)
			fn.odin_body = strings.clone(raw_stmt)
			// Strip dummy default float pins on auto-lifted inline statement blocks
			for &p in fn.inputs  do _vg_destroy_pin_strings(&p)
			for &p in fn.outputs do _vg_destroy_pin_strings(&p)
			clear(&fn.inputs)
			clear(&fn.outputs)
			append(&fn.inputs,  VG_Pin_Def{name = strings.clone("Exec"), pin_type = .Exec})
			append(&fn.outputs, VG_Pin_Def{name = strings.clone("Exec"), pin_type = .Exec})
		}
		append(&g.wires, VG_Wire{from_uid = cur_uid, from_pin = cur_pin, to_uid = fn_uid, to_pin = 0})
		cur_uid = fn_uid
		cur_pin = 0
	}
	return cur_uid, cur_pin
}

// =============================================================================
// Shared Safe-Odin Parse Guards (Engine + Studio + Blueprint V2)
// =============================================================================

MAX_ODIN_PARSE_NESTING_DEPTH :: core.MAX_ODIN_PARSE_NESTING_DEPTH

// Replaces NUL bytes (`0`) with spaces so partial/corrupted buffers tokenize cleanly.
odin_strip_null_bytes :: proc(src: string, alloc: mem.Allocator) -> string {
	if len(src) == 0 || strings.index_byte(src, 0) < 0 do return src
	clean_buf := make([]byte, len(src), alloc)
	for i in 0 ..< len(src) {
		clean_buf[i] = src[i] == 0 ? ' ' : src[i]
	}
	return string(clean_buf)
}

// Neutralizes incomplete C-style `for` condition clauses (`for ...; a, b = ...`) that
// otherwise trigger `assert(as.op.kind == .In)` inside `core:odin/parser/parser.odin:938`.
odin_sanitize_partial_for_headers :: proc(src: string, alloc: mem.Allocator, err_cb: parser.Error_Handler = nil) -> string {
	if len(src) == 0 || !strings.contains(src, "for") do return src

	tok: tokenizer.Tokenizer
	tokenizer.init(&tok, src, "buffer.odin", _silent_b2_parse_err)
	tok.flags = {.Insert_Semicolon}

	buf: []byte = nil
	in_for       := false
	semi_count   := 0
	clause_start := false
	paren_d      := 0
	brack_d      := 0

	t := tokenizer.scan(&tok)
	for t.kind != .EOF {
		if t.kind == .Comment {
			t = tokenizer.scan(&tok)
			continue
		}
		if !in_for {
			if t.kind == .For {
				in_for       = true
				semi_count   = 0
				clause_start = false
				paren_d      = 0
				brack_d      = 0
			}
			t = tokenizer.scan(&tok)
			continue
		}

		#partial switch t.kind {
		case .Open_Paren:
			paren_d += 1
			clause_start = false
		case .Close_Paren:
			if paren_d > 0 do paren_d -= 1
			clause_start = false
		case .Open_Bracket:
			brack_d += 1
			clause_start = false
		case .Close_Bracket:
			if brack_d > 0 do brack_d -= 1
			clause_start = false
		case .Open_Brace, .Do, .Close_Brace:
			if paren_d == 0 && brack_d == 0 {
				in_for = false
			}
		case .Semicolon:
			if paren_d == 0 && brack_d == 0 {
				semi_count  += 1
				clause_start = true
				if semi_count > 2 {
					in_for = false
				}
			}
		case .Ident:
			if clause_start && semi_count == 1 && paren_d == 0 && brack_d == 0 {
				t_next := tokenizer.scan(&tok)
				if t_next.kind == .Comma {
					comma_pos := t_next.pos
					scan_t := tokenizer.scan(&tok)
					pd := 0
					bd := 0
					saw_in := false
					for scan_t.kind != .EOF {
						if pd == 0 && bd == 0 {
							if scan_t.kind == .In {
								saw_in = true
								break
							}
							if scan_t.kind == .Open_Brace || scan_t.kind == .Do || scan_t.kind == .Semicolon {
								break
							}
						}
						if scan_t.kind == .Open_Paren do pd += 1
						else if scan_t.kind == .Close_Paren && pd > 0 do pd -= 1
						else if scan_t.kind == .Open_Bracket do bd += 1
						else if scan_t.kind == .Close_Bracket && bd > 0 do bd -= 1
						else if scan_t.kind == .Open_Brace && pd == 0 && bd == 0 do break
						scan_t = tokenizer.scan(&tok)
					}
					if !saw_in && comma_pos.offset >= 0 && comma_pos.offset < len(src) {
						if buf == nil {
							buf = make([]byte, len(src), alloc)
							copy(buf, src)
						}
						buf[comma_pos.offset] = ' '
						if err_cb != nil {
							err_cb(comma_pos, "expected 'in' after comma in 'for' condition header")
						}
					}
					if scan_t.kind == .Open_Brace || scan_t.kind == .Do {
						in_for = false
					}
					t = scan_t
					clause_start = (t.kind == .Semicolon)
					continue
				}
				clause_start = false
				t = t_next
				continue
			}
			clause_start = false
		case:
			clause_start = false
		}
		t = tokenizer.scan(&tok)
	}
	return buf != nil ? string(buf) : src
}

// Guards recursive-descent `core:odin/parser` against stack exhaustion on maliciously nested brackets/parens.
odin_exceeds_parse_nesting_depth :: core.odin_exceeds_parse_nesting_depth

// Applies NUL sanitization, `for`-header guard, and nesting-depth check prior to `parser.parse_file`.
odin_prepare_src_for_safe_parse :: proc(
	src:      string,
	fullpath: string,
	alloc:    mem.Allocator,
	err_cb:   parser.Error_Handler = nil,
) -> (safe_src: string, depth_ok: bool) {
	safe_src = odin_strip_null_bytes(src, alloc)
	safe_src = odin_sanitize_partial_for_headers(safe_src, alloc, err_cb)
	if too_deep, d_line, d_col := odin_exceeds_parse_nesting_depth(safe_src, MAX_ODIN_PARSE_NESTING_DEPTH); too_deep {
		if err_cb != nil {
			err_cb(tokenizer.Pos{file = fullpath, line = d_line, column = d_col}, "nesting depth exceeds parser safety limit (%d)", MAX_ODIN_PARSE_NESTING_DEPTH)
		}
		return safe_src, false
	}
	return safe_src, true
}

// Fault-tolerant recursive AST lifter: reads ANY plain `.odin` source file (even with syntax errors)
// into a live `Visual_Graph` in RAM + runs `vg_auto_layout_graph` so zero cards ever overlap.
// NEVER touches disk, and preserves existing `g` untouched if a fatal parse error yields 0 decls.
vg_lift_odin_source_to_graph :: proc(
	g:              ^Visual_Graph,
	odin_src:       string,
	graph_name:     string = "",
	diag_allocator := context.temp_allocator,
) -> (diags: []VG_Lift_Diagnostic, lifted_ok: bool) {
	if g == nil do return nil, false

	if strings.trim_space(odin_src) == "" {
		vg_destroy_graph(g)
		g.name = strings.clone(graph_name != "" ? graph_name : "odin_script")
		vg_ensure_default_spaces(g)
		return nil, true
	}

	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	a_alloc := mem.dynamic_arena_allocator(&arena)

	diag_list := make([dynamic]VG_Lift_Diagnostic, 0, 8, diag_allocator)

	// If file lacks a `package` header (e.g. a snippet), wrap transiently for parsing
	parse_src := odin_src
	has_pkg := false
	for ln in strings.split_lines(odin_src, context.temp_allocator) {
		tl := strings.trim_space(ln)
		if tl == "" || strings.has_prefix(tl, "//") || strings.has_prefix(tl, "#+") do continue
		has_pkg = strings.has_prefix(tl, "package ")
		break
	}
	line_off := 0
	if !has_pkg {
		parse_src = strings.concatenate({"package blueprint\n", odin_src}, a_alloc)
		line_off = 1
	}

	// Capture parser diagnostics without failing hard on partial/broken Odin scripts
	@(thread_local)
	_tl_lift_diags: ^[dynamic]VG_Lift_Diagnostic
	@(thread_local)
	_tl_lift_alloc: mem.Allocator
	@(thread_local)
	_tl_lift_line_off: int
	_tl_lift_diags    = &diag_list
	_tl_lift_alloc    = diag_allocator
	_tl_lift_line_off = line_off
	defer {
		_tl_lift_diags    = nil
		_tl_lift_line_off = 0
	}

	_collect_err :: proc(pos: tokenizer.Pos, msg_fmt: string, args: ..any) {
		if _tl_lift_diags == nil do return
		msg := fmt.aprintf(msg_fmt, ..args, allocator = _tl_lift_alloc)
		adj_line := max(pos.line - _tl_lift_line_off, 1)
		append(_tl_lift_diags, VG_Lift_Diagnostic{line = adj_line, col = pos.column, message = msg})
	}

	safe_src, depth_ok := odin_prepare_src_for_safe_parse(parse_src, "lifted.odin", a_alloc, _collect_err)
	if !depth_ok {
		return diag_list[:], false
	}

	f := ast.File{src = safe_src, fullpath = "lifted.odin"}
	p := parser.Parser{err = _collect_err, warn = _silent_b2_parse_err, flags = {.Optional_Semicolons}}

	prev_a := context.allocator
	context.allocator = a_alloc
	_ = parser.parse_file(&p, &f)
	context.allocator = prev_a

	if len(f.decls) == 0 && len(diag_list) > 0 {
		// Fatal parse error yielded no decls — keep caller's existing Visual_Graph intact!
		return diag_list[:], false
	}

	tmp_g: Visual_Graph
	tmp_g.name = strings.clone(graph_name != "" ? graph_name : "odin_script")
	vg_ensure_default_spaces(&tmp_g)
	parse_src = safe_src

	// Pre-scan ALL import aliases (`alias -> import_path`) & `@(event = "custom")` procedure AST signatures
	// so every imported `pkg.fn(...)` lifts cleanly into a `.Call_Proc` node!
	hot_alias := "hot"
	import_aliases := make(map[string]string, 16, context.temp_allocator)
	import_aliases["hot"] = "haati:engine/hot_api"
	custom_event_names := make(map[string]^ast.Proc_Lit, 8, context.temp_allocator)
	for decl in f.decls {
		if decl == nil do continue
		if imp, is_imp := decl.derived_stmt.(^ast.Import_Decl); is_imp {
			imp_p := strings.trim(imp.fullpath, "\"`")
			if imp_p != "" {
				al := imp.name.text
				if al == "" {
					if slash := strings.last_index_byte(imp_p, '/'); slash >= 0 && slash + 1 < len(imp_p) {
						al = imp_p[slash + 1:]
					} else if col := strings.last_index_byte(imp_p, ':'); col >= 0 && col + 1 < len(imp_p) {
						al = imp_p[col + 1:]
					} else {
						al = imp_p
					}
				}
				if al != "" {
					import_aliases[al] = imp_p
				}
				if imp_p == "haati:engine/hot_api" {
					hot_alias = al != "" ? al : "hot_api"
				}
			}
			continue
		}
		if vd, is_vd := decl.derived_stmt.(^ast.Value_Decl); is_vd && len(vd.names) > 0 && len(vd.values) > 0 {
			if id, is_id := vd.names[0].derived_expr.(^ast.Ident); is_id {
				if pl, is_pl := vd.values[0].derived_expr.(^ast.Proc_Lit); is_pl {
					_, _, ev_k := _extract_decl_attr(vd.attributes[:], parse_src)
					if ev_k != "" && ev_k != "init" && ev_k != "tick" && ev_k != "destroy" &&
					   ev_k != "trigger" && ev_k != "hit" && ev_k != "overlap_enter" && ev_k != "overlap_exit" {
						custom_event_names[id.name] = pl
					}
				}
			}
		}
	}

	// Pass 1a: Lift all `enum`, `bit_set`, and `bit_field` declarations first so struct/State
	// fields in Pass 1b always see every enum and `bit_set` alias regardless of declaration order!
	_Pending_BitSet :: struct { name, elem, backing: string }
	pending_bitsets := make([dynamic]_Pending_BitSet, 0, 4, context.temp_allocator)
	for decl in f.decls {
		if decl == nil do continue
		vd, is_vd := decl.derived_stmt.(^ast.Value_Decl)
		if !is_vd || len(vd.names) == 0 || len(vd.values) == 0 do continue
		id, is_id := vd.names[0].derived_expr.(^ast.Ident)
		if !is_id do continue

		if et, is_enum := vd.values[0].derived_expr.(^ast.Enum_Type); is_enum {
			ebak := et.base_type != nil ? strings.trim_space(_slice_ast_text(parse_src, et.base_type.pos.offset, et.base_type.end.offset)) : ""
			ed := VG_Enum_Decl{
				name          = strings.clone(id.name),
				backing_type  = ebak != "" ? strings.clone(ebak) : "",
				code_authored = true,
				source_line   = max(id.pos.line - line_off, 1),
			}
			has_explicit_vals := false
			raw_vals := make([dynamic]string, 0, len(et.fields), context.temp_allocator)
			for f_expr in et.fields {
				if fid, ok_f := f_expr.derived_expr.(^ast.Ident); ok_f {
					append(&ed.variants, strings.clone(fid.name))
					append(&raw_vals, "")
				} else if fv, ok_fv := f_expr.derived_expr.(^ast.Field_Value); ok_fv {
					if fid2, ok_f2 := fv.field.derived_expr.(^ast.Ident); ok_f2 {
						append(&ed.variants, strings.clone(fid2.name))
						vtxt := fv.value != nil ? strings.trim_space(_slice_ast_text(parse_src, fv.value.pos.offset, fv.value.end.offset)) : ""
						if vtxt != "" do has_explicit_vals = true
						append(&raw_vals, vtxt)
					}
				}
			}
			if has_explicit_vals {
				for rv in raw_vals {
					append(&ed.variant_values, rv != "" ? strings.clone(rv) : "")
				}
			}
			ed.lifted_hash = vg_hash_enum_decl(ed)
			append(&tmp_g.enums, ed)
		} else if bs, is_bs := vd.values[0].derived_expr.(^ast.Bit_Set_Type); is_bs {
			if bs.elem != nil {
				elem_nm := strings.trim_space(_slice_ast_text(parse_src, bs.elem.pos.offset, bs.elem.end.offset))
				backing_s := bs.underlying != nil ? strings.trim_space(_slice_ast_text(parse_src, bs.underlying.pos.offset, bs.underlying.end.offset)) : ""
				if elem_nm != "" {
					append(&pending_bitsets, _Pending_BitSet{name = id.name, elem = elem_nm, backing = backing_s})
				}
			}
		} else if bf, is_bf := vd.values[0].derived_expr.(^ast.Bit_Field_Type); is_bf {
			backing_s := bf.backing_type != nil ? strings.trim_space(_slice_ast_text(parse_src, bf.backing_type.pos.offset, bf.backing_type.end.offset)) : "u32"
			bfd := VG_Bit_Field_Decl{
				name          = strings.clone(id.name),
				backing_type  = strings.clone(backing_s != "" ? backing_s : "u32"),
				code_authored = true,
				source_line   = max(id.pos.line - line_off, 1),
			}
			for bff in bf.fields {
				if bff == nil do continue
				mnm := bff.name != nil ? strings.trim_space(_slice_ast_text(parse_src, bff.name.pos.offset, bff.name.end.offset)) : ""
				mty := bff.type != nil ? strings.trim_space(_slice_ast_text(parse_src, bff.type.pos.offset, bff.type.end.offset)) : "bool"
				mbw := 1
				if bff.bit_size != nil {
					if bw_v, ok_bw := strconv.parse_int(strings.trim_space(_slice_ast_text(parse_src, bff.bit_size.pos.offset, bff.bit_size.end.offset))); ok_bw && bw_v > 0 {
						mbw = bw_v
					}
				}
				if mnm != "" {
					append(&bfd.fields, VG_Bit_Field_Member{
						name      = strings.clone(mnm),
						type_name = strings.clone(mty != "" ? mty : "bool"),
						bit_width = mbw,
					})
				}
			}
			bfd.lifted_hash = vg_hash_bit_field_decl(bfd)
			append(&tmp_g.bit_fields, bfd)
		}
	}

	// Attach lifted `bit_set[Enum; ...]` aliases to their target enums BEFORE lifting struct/State fields!
	// Preserve the first alias per enum and its exact backing type (extra/external aliases stay untouched in code).
	for pb in pending_bitsets {
		for &ed in tmp_g.enums {
			if ed.name == pb.elem {
				if !ed.has_bitset {
					ed.has_bitset = true
					if ed.bitset_name != "" do delete(ed.bitset_name)
					ed.bitset_name = strings.clone(pb.name)
					if ed.bitset_backing_type != "" do delete(ed.bitset_backing_type)
					ed.bitset_backing_type = pb.backing != "" ? strings.clone(pb.backing) : ""
					ed.lifted_hash = vg_hash_enum_decl(ed)
				}
				break
			}
		}
	}

	// Recognize generated `BP_Bounded_<elem>_<cap>` helper structs (`data: [N]T`, `count: i32`)
	// by inspecting `f0.type` AST directly so `[2/3/4]f32` is NOT hijacked into `.Vec2/.Vec3/.Vec4`!
	bounded_helpers := make(map[string]_Lifted_Bounded_Helper, 4, context.temp_allocator)
	for decl in f.decls {
		if decl == nil do continue
		vd, is_vd := decl.derived_stmt.(^ast.Value_Decl)
		if !is_vd || len(vd.names) == 0 || len(vd.values) == 0 do continue
		id, is_id := vd.names[0].derived_expr.(^ast.Ident)
		if !is_id || !strings.has_prefix(id.name, "BP_Bounded_") do continue
		st, is_st := vd.values[0].derived_expr.(^ast.Struct_Type)
		if !is_st || st.fields == nil || len(st.fields.list) != 2 do continue
		f0, f1 := st.fields.list[0], st.fields.list[1]
		if f0 == nil || f1 == nil || len(f0.names) != 1 || len(f1.names) != 1 do continue
		n0, ok0 := f0.names[0].derived_expr.(^ast.Ident)
		n1, ok1 := f1.names[0].derived_expr.(^ast.Ident)
		if !ok0 || !ok1 || n0.name != "data" || n1.name != "count" do continue
		if f0.type == nil do continue
		if at, is_at := f0.type.derived_expr.(^ast.Array_Type); is_at && at.len != nil && at.elem != nil {
			if bl, is_bl := at.len.derived_expr.(^ast.Basic_Lit); is_bl && bl.tok.kind == .Integer {
				if fl0, ok_fl := strconv.parse_int(bl.tok.text); ok_fl && fl0 > 0 {
					pt0, ck0, cu0, _, _ := _odin_type_expr_to_pin(at.elem, parse_src, &tmp_g)
					pt1, ck1, _, _, _ := _odin_type_expr_to_pin(f1.type, parse_src, &tmp_g)
					if ck0 == .Single && pt1 == .Int && ck1 == .Single {
						bounded_helpers[id.name] = _Lifted_Bounded_Helper{elem_pt = pt0, elem_cust = cu0, cap = i32(fl0)}
					}
				}
			}
		}
	}

	// Pre-scan for an explicit `State` or `*_Blueprint_State` struct so an earlier helper struct
	// like `Door_State` never steals `primary_state_name` when `State` is declared later in the file!
	has_explicit_state := false
	for decl in f.decls {
		if decl == nil do continue
		vd, is_vd := decl.derived_stmt.(^ast.Value_Decl)
		if !is_vd || len(vd.names) == 0 || len(vd.values) == 0 do continue
		id, is_id := vd.names[0].derived_expr.(^ast.Ident)
		if !is_id do continue
		if _, is_st := vd.values[0].derived_expr.(^ast.Struct_Type); is_st {
			if id.name == "State" || strings.has_suffix(id.name, "_Blueprint_State") {
				has_explicit_state = true
				break
			}
		}
	}

	// Pass 1b: Lift `State` (Blueprint Variables) and regular user `struct` declarations.
	for decl in f.decls {
		if decl == nil do continue
		vd, is_vd := decl.derived_stmt.(^ast.Value_Decl)
		if !is_vd || len(vd.names) == 0 || len(vd.values) == 0 do continue
		id, is_id := vd.names[0].derived_expr.(^ast.Ident)
		if !is_id do continue
		if id.name in bounded_helpers do continue

		if st, is_st := vd.values[0].derived_expr.(^ast.Struct_Type); is_st {
			// Match `State` or `*_Blueprint_State` unconditionally; only treat generic `*_State` as the primary
			// State struct when no explicit `State`/`*_Blueprint_State` exists anywhere in the file!
			is_state_struct := id.name == "State" || strings.has_suffix(id.name, "_Blueprint_State") || (!has_explicit_state && tmp_g.primary_state_name == "" && strings.has_suffix(id.name, "_State"))
			if is_state_struct {
				if tmp_g.primary_state_name != "" do delete(tmp_g.primary_state_name)
				tmp_g.primary_state_name = strings.clone(id.name)
				if st.fields != nil {
					for fld in st.fields.list {
						if fld == nil do continue
						pt, ck, cust, is_ref, flen := _odin_type_expr_to_pin(fld.type, parse_src, &tmp_g, bounded_helpers)
						if is_ref && fld.type != nil {
							raw_ft := strings.trim_space(_slice_ast_text(parse_src, fld.type.pos.offset, fld.type.end.offset))
							if raw_ft != "" {
								pt   = .Struct_Val
								ck   = .Single
								cust = raw_ft
								flen = 0
							}
						}
						is_using_fld := .Using in fld.flags
						tag_str := fld.tag.text
						tag_hidden := strings.contains(tag_str, "hide") || strings.contains(tag_str, `inspect:"-"`)
						def_s, has_def := _extract_struct_tag_value(tag_str, "default")
						if len(fld.names) == 0 && is_using_fld && cust != "" {
							append(&tmp_g.variables, VG_Var_Decl{
								name              = strings.clone("_"),
								pin_type          = pt,
								container_kind    = ck,
								is_array          = ck != .Single,
								array_count       = int(flen),
								array_is_bounded  = ck == .Bounded_Array,
								custom_type_name  = _b2_clone_opt(cust),
								instance_editable = false,
								is_using          = true,
							})
							continue
						}
						for nm in fld.names {
							nid, ok_n := nm.derived_expr.(^ast.Ident)
							if !ok_n || nid.name == "_reserved" || nid.name == "_inited" ||
							   strings.has_prefix(nid.name, "_delay_cap_") || strings.has_prefix(nid.name, "_delay_dur_") {
								continue
							}
							is_hidden := tag_hidden || strings.has_prefix(nid.name, "_")
							v := VG_Var_Decl{
								name              = strings.clone(nid.name),
								pin_type          = pt,
								container_kind    = ck,
								is_array          = ck != .Single,
								array_count       = int(flen),
								array_is_bounded  = ck == .Bounded_Array,
								custom_type_name  = _b2_clone_opt(cust),
								instance_editable = !is_hidden,
								is_using          = is_using_fld,
							}
							if has_def {
								if ck != .Single && pt == .Float {
									rest_f := def_s
									for tok in strings.split_iterator(&rest_f, ",") {
										tr_f, _ := strings.remove_all(strings.trim_space(tok), "_", context.temp_allocator)
										if tr_f == "" do continue
										if fv, ok_fv := strconv.parse_f32(tr_f); ok_fv {
											append(&v.default_f32_list, fv)
										}
									}
								} else {
									clean_num, _ := strings.remove_all(strings.trim_space(def_s), "_", context.temp_allocator)
									#partial switch pt {
									case .Float:                v.default_f32, _ = strconv.parse_f32(clean_num)
									case .F64:                  v.default_f64, _ = strconv.parse_f64(clean_num)
									case .Int, .I8, .I16:       iv, _ := strconv.parse_i64(clean_num); v.default_int = i32(iv); v.default_i64 = iv
									case .Int64:                iv, _ := strconv.parse_i64(clean_num); v.default_i64 = iv; v.default_int = i32(iv)
									case .U8, .U16, .U32, .U64: uv, _ := strconv.parse_u64(clean_num); v.default_u64 = uv; v.default_int = i32(uv)
									case .Bool:                 v.default_bool = def_s == "true"
									case .String, .Asset, .Gameplay_Tag:
										v.default_str = strings.clone(def_s)
									case .Enum_U8, .BitSet_U8:
										if iv, ok_i := strconv.parse_i64(clean_num); ok_i {
											v.default_u64 = transmute(u64)iv
											v.default_int = i32(iv)
										} else if uv, ok_u := strconv.parse_u64(clean_num); ok_u {
											v.default_u64 = uv
											v.default_int = i32(uv)
										} else {
											v.default_str = strings.clone(def_s)
											if pt == .Enum_U8 {
												ev := vg_enum_resolve_value(&tmp_g, cust, def_s, 0, 0)
												v.default_u64 = ev
												v.default_int = i32(transmute(i64)ev)
											}
										}
									case .Vec2:                 v.default_vec2 = _b2_parse_vec2(def_s)
									case .Vec3:                 v.default_vec3 = _b2_parse_vec3(def_s)
									case .Vec4, .Quat:          v.default_vec4 = _b2_parse_vec4(def_s)
									}
								}
							}
							append(&tmp_g.variables, v)
						}
					}
				}
			} else {
				has_rich := len(vd.attributes) > 0 || st.poly_params != nil || st.is_packed || st.is_raw_union || len(vd.names) > 1
				sd := VG_Struct_Decl{
					name          = strings.clone(id.name),
					code_authored = true,
					source_line   = max(id.pos.line - line_off, 1),
				}
				if st.fields != nil {
					for fld in st.fields.list {
						if fld == nil do continue
						if (.Using in fld.flags) || fld.tag.text != "" || fld.default_value != nil || len(fld.names) > 1 {
							has_rich = true
						}
						pt, ck, cust, is_ref, flen := _odin_type_expr_to_pin(fld.type, parse_src, &tmp_g, bounded_helpers)
						if is_ref && fld.type != nil {
							has_rich = true
							raw_ft := strings.trim_space(_slice_ast_text(parse_src, fld.type.pos.offset, fld.type.end.offset))
							if raw_ft != "" {
								pt   = .Struct_Val
								ck   = .Single
								cust = raw_ft
								flen = 0
							}
						}
						if (.Using in fld.flags) && cust != "" {
							if len(sd.fields) == 0 && sd.using_parent_name == "" && len(fld.names) <= 1 {
								sd.using_parent_name = strings.clone(cust)
								if len(fld.names) > 0 {
									if nid, ok_un := fld.names[0].derived_expr.(^ast.Ident); ok_un && nid.name != "" && nid.name != "_" {
										sd.using_field_name = strings.clone(nid.name)
									}
								}
								continue
							}
							if len(fld.names) == 0 {
								append(&sd.fields, VG_Struct_Field{
									name           = strings.clone("_base"),
									pin_type       = pt,
									container_kind = ck,
									fixed_len      = flen,
									custom_type    = _b2_clone_opt(cust),
									is_odin_string = pt == .String && cust == "string",
									is_using       = true,
								})
								continue
							}
							for nm in fld.names {
								nid, ok_n := nm.derived_expr.(^ast.Ident)
								if !ok_n do continue
								unm := nid.name != "" && nid.name != "_" ? nid.name : "_base"
								append(&sd.fields, VG_Struct_Field{
									name           = strings.clone(unm),
									pin_type       = pt,
									container_kind = ck,
									fixed_len      = flen,
									custom_type    = _b2_clone_opt(cust),
									is_odin_string = pt == .String && cust == "string",
									is_using       = true,
								})
							}
							continue
						}
						fld_hidden := false
						if fld.tag.text != "" {
							raw_t := strings.trim(fld.tag.text, "`\"'")
							if strings.contains(raw_t, `inspect:"-"`) || strings.contains(raw_t, "decor:hide") {
								fld_hidden = true
							} else {
								for tok in strings.fields(raw_t, context.temp_allocator) {
									if tok == "hide" || tok == "transient" {
										fld_hidden = true
										break
									}
								}
							}
						}
						for nm in fld.names {
							nid, ok_n := nm.derived_expr.(^ast.Ident)
							if !ok_n do continue
							append(&sd.fields, VG_Struct_Field{
								name           = strings.clone(nid.name),
								pin_type       = pt,
								container_kind = ck,
								fixed_len      = flen,
								custom_type    = _b2_clone_opt(cust),
								is_hidden      = fld_hidden || strings.has_prefix(nid.name, "_"),
								is_odin_string = pt == .String && cust == "string",
							})
						}
					}
				}
				sd.has_rich_odin_syntax = has_rich
				sd.lifted_hash = vg_hash_struct_decl(sd)
				append(&tmp_g.structs, sd)
			}
		}
	}

	// Pass 2: Lift all `proc` declarations (events -> exec chains; helpers -> `@(node)` / `@(pure)` cards)
	event_roots := make([dynamic]int, 0, 8, context.temp_allocator)
	for decl in f.decls {
		if decl == nil do continue
		vd, is_vd := decl.derived_stmt.(^ast.Value_Decl)
		if !is_vd || len(vd.names) == 0 || len(vd.values) == 0 do continue
		id, is_id := vd.names[0].derived_expr.(^ast.Ident)
		if !is_id do continue
		pl, is_pl := vd.values[0].derived_expr.(^ast.Proc_Lit)
		if !is_pl || pl.type == nil do continue

		_, is_pure_attr, event_kind := _extract_decl_attr(vd.attributes[:], parse_src)

		// Detect lifecycle events by attribute or conventional name
		if event_kind == "" {
			switch id.name {
			case "on_init":          event_kind = "init"
			case "on_tick":          event_kind = "tick"
			case "on_destroy":       event_kind = "destroy"
			case "on_trigger":       event_kind = "trigger"
			case "on_hit":           event_kind = "hit"
			case "on_overlap_enter": event_kind = "overlap_enter"
			case "on_overlap_exit":  event_kind = "overlap_exit"
			}
		}

		// Find state parameter name (e.g. `st: ^State`)
		state_param := ""
		if pl.type.params != nil {
			for pf in pl.type.params.list {
				if pf == nil do continue
				_, _, cust, is_ref, _ := _odin_type_expr_to_pin(pf.type, parse_src, &tmp_g)
				if is_ref && _is_primary_state_type(&tmp_g, cust) && len(pf.names) > 0 {
					if pid, ok_pid := pf.names[0].derived_expr.(^ast.Ident); ok_pid {
						state_param = pid.name
					}
				}
			}
		}

		if event_kind != "" {
			ev_kind := VG_Node_Kind.Custom_Proc_Entry
			ev_out_pin := 0
			owner_sg := ""
			ev_tag_arg := ""
			if strings.has_prefix(event_kind, "gameplay:") {
				ev_kind = .Event_On_Gameplay_Event
				ev_tag_arg = strings.trim_prefix(event_kind, "gameplay:")
			} else if event_kind == "rig_eval" || strings.has_prefix(event_kind, "rig_eval:") {
				ev_kind = .Event_Rig_Eval
				ev_tag_arg = strings.has_prefix(event_kind, "rig_eval:") ? strings.trim_space(strings.trim_prefix(event_kind, "rig_eval:")) : id.name
				tmp_g.domain = .Anim_Motion
				if state_param == "" && len(tmp_g.variables) > 0 {
					state_param = "st"
				}
			} else {
				switch event_kind {
				case "init":          ev_kind = .Event_Init
				case "tick":          ev_kind = .Event_Tick
				case "destroy":       ev_kind = .Event_Destroy
				case "trigger":       ev_kind = .Event_On_Trigger
				case "hit":           ev_kind = .Event_On_Hit
				case "overlap_enter": ev_kind = .Event_On_Overlap_Enter
				case "overlap_exit":  ev_kind = .Event_On_Overlap_Exit
				case "gameplay":      ev_kind = .Event_On_Gameplay_Event
				case:
					ev_kind = .Custom_Proc_Entry
					ev_out_pin = 1
					owner_sg = id.name
				}
			}
			node_arg := ev_kind == .Custom_Proc_Entry ? id.name : ev_tag_arg
			ev_uid := vg_add_node(&tmp_g, ev_kind, {}, node_arg)
			if ev_n := vg_find_node(&tmp_g, ev_uid); ev_n != nil {
				ev_n.code_authored = true
				// Preserve exact lifted Odin procedure name so non-destructive transpilation never deletes custom-named event procs!
				if ev_n.hot_proc_target == "" && id.name != "" {
					ev_n.hot_proc_target = strings.clone(id.name)
				}
				ev_n.is_pure = (event_kind == "tunnel") && is_pure_attr
				ev_n.doc_comment = _vg_extract_decl_doc_comment(&f, vd, context.allocator)
				// Derive Custom_Proc_Entry output pins 1:1 from actual non-implicit Odin procedure parameters!
				if ev_kind == .Custom_Proc_Entry {
					has_st_param := false
					if pl.type != nil && pl.type.params != nil {
						for pf in pl.type.params.list {
							if pf == nil || pf.type == nil do continue
							pt, pck, cust, is_ref, flen := _odin_type_expr_to_pin(pf.type, parse_src, &tmp_g, bounded_helpers)
							if is_ref && _is_primary_state_type(&tmp_g, cust) {
								has_st_param = true
								continue
							}
							enc_cust := _b2_encode_pin_container_custom(&tmp_g, pt, pck, cust, flen)
							for pne in pf.names {
								if pid, ok_pid := pne.derived_expr.(^ast.Ident); ok_pid && pid.name != "" && pid.name != "_" {
									if pt == .Entity && pid.name == "self" do continue
									append(&ev_n.outputs, VG_Pin_Def{
										name             = strings.clone(pid.name),
										pin_type         = pt,
										pass_mode        = is_ref ? .By_Reference : .Copy_Value,
										is_array         = pck != .Single,
										container_kind   = pck,
										custom_type_name = _b2_clone_opt(enc_cust),
									})
								}
							}
						}
					}
					ev_n.lifted_no_state_param = !has_st_param
				}
			}
			append(&event_roots, ev_uid)
			expected_res_cnt := 0
			if pl.type != nil && pl.type.results != nil {
				for rf in pl.type.results.list {
					if rf == nil || rf.type == nil do continue
					expected_res_cnt += max(len(rf.names), 1)
				}
			}
			// Check whether a `@(bp_tunnel)` procedure requires lossless raw Odin body preservation
			// (e.g., bare named returns, multi-statement pure tunnels, or non-liftable return expressions).
			use_verbatim_tunnel_body := false
			if ev_kind == .Custom_Proc_Entry && event_kind == "tunnel" && pl.body != nil {
				if blk, ok_b := pl.body.derived_stmt.(^ast.Block_Stmt); ok_b {
					non_empty_stmts := 0
					for st in blk.stmts {
						if st == nil do continue
						if _, is_emp := st.derived_stmt.(^ast.Empty_Stmt); is_emp do continue
						non_empty_stmts += 1
					}
					if is_pure_attr && non_empty_stmts > 1 {
						use_verbatim_tunnel_body = true
					}
					if !use_verbatim_tunnel_body && expected_res_cnt > 0 {
						_scan_tunnel_returns :: proc(
							stmts:         []^ast.Stmt,
							g:             ^Visual_Graph,
							src:           string,
							state_param:   string,
							owner_proc:    string,
							exp_res:       int,
							parent_locals: ^map[string]bool = nil,
						) -> bool {
							locals := make(map[string]bool, parent_locals != nil ? len(parent_locals^) + 4 : 4, context.temp_allocator)
							if parent_locals != nil {
								for k, v in parent_locals^ do locals[k] = v
							}
							for st in stmts {
								if st == nil do continue
								#partial switch s in st.derived_stmt {
								case ^ast.Value_Decl:
									for nm in s.names {
										if id, ok_id := nm.derived_expr.(^ast.Ident); ok_id && id.name != "" && id.name != "_" {
											locals[id.name] = true
										}
									}
								case ^ast.Return_Stmt:
									if len(s.results) != exp_res do return true
									for re in s.results {
										raw_r := strings.trim_space(_slice_ast_text(src, re.pos.offset, re.end.offset))
										if raw_r == "" do return true
										if _, ok_f := strconv.parse_f32(raw_r); ok_f do continue
										if raw_r == "true" || raw_r == "false" do continue
										if len(raw_r) >= 2 && raw_r[0] == '"' && raw_r[len(raw_r) - 1] == '"' do continue
										clean_r := state_param != "" ? _strip_state_param_prefix(raw_r, state_param, context.temp_allocator) : raw_r
										had_state_prefix := (clean_r != raw_r)
										if !had_state_prefix && locals[clean_r] do return true
										if vg_find_var_index(g, clean_r) >= 0 do continue
										is_param := false
										if !had_state_prefix {
											if entry := vg_find_custom_proc_node(g, owner_proc); entry != nil {
												for oi in 2 ..< len(entry.outputs) {
													if entry.outputs[oi].name == clean_r {
														is_param = true
														break
													}
												}
											}
										}
										if is_param do continue
										if !_is_liftable_scalar_expr(re, g, state_param, owner_proc, false, &locals) do return true
									}
								case ^ast.If_Stmt:
									if s.body != nil {
										if b2, ok2 := s.body.derived_stmt.(^ast.Block_Stmt); ok2 {
											if _scan_tunnel_returns(b2.stmts, g, src, state_param, owner_proc, exp_res, &locals) do return true
										} else {
											one := [1]^ast.Stmt{s.body}
											if _scan_tunnel_returns(one[:], g, src, state_param, owner_proc, exp_res, &locals) do return true
										}
									}
									if s.else_stmt != nil {
										if b3, ok3 := s.else_stmt.derived_stmt.(^ast.Block_Stmt); ok3 {
											if _scan_tunnel_returns(b3.stmts, g, src, state_param, owner_proc, exp_res, &locals) do return true
										} else {
											one := [1]^ast.Stmt{s.else_stmt}
											if _scan_tunnel_returns(one[:], g, src, state_param, owner_proc, exp_res, &locals) do return true
										}
									}
								case ^ast.For_Stmt:
									if s.body != nil {
										if b2, ok2 := s.body.derived_stmt.(^ast.Block_Stmt); ok2 {
											if _scan_tunnel_returns(b2.stmts, g, src, state_param, owner_proc, exp_res, &locals) do return true
										} else {
											one := [1]^ast.Stmt{s.body}
											if _scan_tunnel_returns(one[:], g, src, state_param, owner_proc, exp_res, &locals) do return true
										}
									}
								case ^ast.Range_Stmt:
									if s.body != nil {
										if b2, ok2 := s.body.derived_stmt.(^ast.Block_Stmt); ok2 {
											if _scan_tunnel_returns(b2.stmts, g, src, state_param, owner_proc, exp_res, &locals) do return true
										} else {
											one := [1]^ast.Stmt{s.body}
											if _scan_tunnel_returns(one[:], g, src, state_param, owner_proc, exp_res, &locals) do return true
										}
									}
								case ^ast.Switch_Stmt:
									if s.body != nil {
										if b2, ok2 := s.body.derived_stmt.(^ast.Block_Stmt); ok2 {
											if _scan_tunnel_returns(b2.stmts, g, src, state_param, owner_proc, exp_res, &locals) do return true
										}
									}
								case ^ast.Type_Switch_Stmt:
									if s.body != nil {
										if b2, ok2 := s.body.derived_stmt.(^ast.Block_Stmt); ok2 {
											if _scan_tunnel_returns(b2.stmts, g, src, state_param, owner_proc, exp_res, &locals) do return true
										}
									}
								case ^ast.Case_Clause:
									if _scan_tunnel_returns(s.body, g, src, state_param, owner_proc, exp_res, &locals) do return true
								case ^ast.Block_Stmt:
									if _scan_tunnel_returns(s.stmts, g, src, state_param, owner_proc, exp_res, &locals) do return true
								}
							}
							return false
						}
						use_verbatim_tunnel_body = _scan_tunnel_returns(blk.stmts, &tmp_g, parse_src, state_param, owner_sg, expected_res_cnt)
					}
					if use_verbatim_tunnel_body {
						inner_s := clamp(blk.open.offset + 1, 0, len(parse_src))
						inner_e := clamp(blk.close.offset, inner_s, len(parse_src))
						raw_body := _vg_dedent_proc_body_safe(parse_src[inner_s:inner_e], context.temp_allocator)
						if ev_n := vg_find_node(&tmp_g, ev_uid); ev_n != nil {
							ev_n.proc_use_odin_body = true
							if ev_n.odin_body != "" do delete(ev_n.odin_body)
							ev_n.odin_body = strings.clone(raw_body)
						}
						// Synthesize a clean `.Proc_Return` shell so return signature & Call_Blueprint_Proc pins stay 100% typed!
						if expected_res_cnt > 0 {
							r_uid := vg_add_node(&tmp_g, .Proc_Return, {}, owner_sg)
							if rn := vg_find_node(&tmp_g, r_uid); rn != nil {
								for &ip in rn.inputs do _vg_destroy_pin_strings(&ip)
								clear(&rn.inputs)
								rn.is_pure = is_pure_attr
								if !rn.is_pure {
									append(&rn.inputs, VG_Pin_Def{name = strings.clone("Exec"), pin_type = .Exec})
								}
								for _ in 0 ..< expected_res_cnt {
									append(&rn.inputs, VG_Pin_Def{name = strings.clone("result"), pin_type = .Float})
								}
							}
						}
					} else {
						_, _ = _lift_stmt_list_to_exec_chain(&tmp_g, blk.stmts, parse_src, hot_alias, import_aliases, custom_event_names, owner_sg, state_param, ev_uid, ev_out_pin, 0, nil, false, bounded_helpers)
					}
				}
			} else if pl.body != nil {
				if blk, ok_b := pl.body.derived_stmt.(^ast.Block_Stmt); ok_b {
					_, _ = _lift_stmt_list_to_exec_chain(&tmp_g, blk.stmts, parse_src, hot_alias, import_aliases, custom_event_names, owner_sg, state_param, ev_uid, ev_out_pin, 0, nil, false, bounded_helpers)
				}
			}
			// Sync exact Odin return pin names & types onto ALL lifted `.Proc_Return` nodes for `@(bp_tunnel)` procs!
			if ev_kind == .Custom_Proc_Entry && pl.type != nil && pl.type.results != nil && len(pl.type.results.list) > 0 {
				for &rn in tmp_g.nodes {
					if rn.kind != .Proc_Return || rn.owner_proc != owner_sg do continue
					base_ri := (!rn.is_pure && len(rn.inputs) > 0 && rn.inputs[0].pin_type == .Exec) ? 1 : 0
					res_i := 0
					for rf in pl.type.results.list {
						if rf == nil || rf.type == nil do continue
						pt, ck, cust, is_ref_ret, flen := _odin_type_expr_to_pin(rf.type, parse_src, &tmp_g, bounded_helpers)
						enc_cust := _b2_encode_pin_container_custom(&tmp_g, pt, ck, cust, flen)
						n_names := max(len(rf.names), 1)
						for ni_r in 0 ..< n_names {
							rnm := res_i == 0 ? "result" : fmt.tprintf("out_%d", res_i)
							if ni_r < len(rf.names) {
								if rid, ok_r := rf.names[ni_r].derived_expr.(^ast.Ident); ok_r && rid.name != "" {
									rnm = rid.name
								}
							}
							pin_i := base_ri + res_i
							if pin_i < len(rn.inputs) {
								if rn.inputs[pin_i].name != "" do delete(rn.inputs[pin_i].name)
								rn.inputs[pin_i].name             = strings.clone(rnm)
								rn.inputs[pin_i].pin_type         = pt
								rn.inputs[pin_i].pass_mode        = is_ref_ret ? .By_Reference : .Copy_Value
								rn.inputs[pin_i].container_kind   = ck
								rn.inputs[pin_i].is_array         = ck != .Single
								if rn.inputs[pin_i].custom_type_name != "" do delete(rn.inputs[pin_i].custom_type_name)
								rn.inputs[pin_i].custom_type_name = _b2_clone_opt(enc_cust)
							}
							res_i += 1
						}
					}
				}
			}
			continue
		}

		// Regular proc / `@(node)` / `@(pure)` -> lift as editable `Odin_Function_Node`!
		fn_uid := vg_add_node(&tmp_g, .Odin_Function_Node, {}, id.name)
		if fn := vg_find_node(&tmp_g, fn_uid); fn != nil {
			if fn.hot_proc_target != "" do delete(fn.hot_proc_target)
			fn.hot_proc_target = strings.clone(id.name)
			for &p_in  in fn.inputs  do _vg_destroy_pin_strings(&p_in)
			for &p_out in fn.outputs do _vg_destroy_pin_strings(&p_out)
			clear(&fn.inputs)
			clear(&fn.outputs)

			if !is_pure_attr {
				append(&fn.inputs,  VG_Pin_Def{name = strings.clone("Exec"), pin_type = .Exec})
				append(&fn.outputs, VG_Pin_Def{name = strings.clone("Exec"), pin_type = .Exec})
			}

			stripped_plumbing_param := false
			has_rich_params := len(pl.where_clauses) > 0
			if pl.type.params != nil {
				for pf in pl.type.params.list {
					if pf == nil do continue
					if .Using in pf.flags || pf.default_value != nil {
						has_rich_params = true
					}
					if pf.type != nil {
						if _, is_var := pf.type.derived_expr.(^ast.Ellipsis); is_var {
							has_rich_params = true
						}
					}
					pt, ck, cust, is_ref, flen := _odin_type_expr_to_pin(pf.type, parse_src, &tmp_g, bounded_helpers)
					// Skip implicit `st: ^<PrimaryState>` / `api` / `self` plumbing params (never strip unrelated `^*_State` user params!)
					if is_ref && _is_primary_state_type(&tmp_g, cust) {
						stripped_plumbing_param = true
						continue
					}
					enc_cust := _b2_encode_pin_container_custom(&tmp_g, pt, ck, cust, flen)
					for nm in pf.names {
						pid, ok_p := nm.derived_expr.(^ast.Ident)
						if !ok_p do continue
						if pid.name == "api" || pid.name == "self" || pid.name == "bp" {
							stripped_plumbing_param = true
							continue
						}
						append(&fn.inputs, VG_Pin_Def{
							name             = strings.clone(pid.name),
							pin_type         = pt,
							pass_mode        = is_ref ? .By_Reference : .Copy_Value,
							container_kind   = ck,
							is_array         = ck != .Single,
							custom_type_name = _b2_clone_opt(enc_cust),
						})
					}
				}
			}
			if pl.type.results != nil {
				res_idx := 0
				for rf in pl.type.results.list {
					if rf == nil do continue
					pt, ck, cust, is_ref_ret, flen := _odin_type_expr_to_pin(rf.type, parse_src, &tmp_g, bounded_helpers)
					if is_ref_ret do has_rich_params = true
					enc_cust := _b2_encode_pin_container_custom(&tmp_g, pt, ck, cust, flen)
					if len(rf.names) > 0 {
						for nm in rf.names {
							rid, ok_r := nm.derived_expr.(^ast.Ident)
							rname := ok_r ? rid.name : fmt.tprintf("out_%d", res_idx)
							append(&fn.outputs, VG_Pin_Def{
								name             = strings.clone(rname),
								pin_type         = pt,
								pass_mode        = is_ref_ret ? .By_Reference : .Copy_Value,
								container_kind   = ck,
								is_array         = ck != .Single,
								custom_type_name = _b2_clone_opt(enc_cust),
							})
							res_idx += 1
						}
					} else {
						rname := res_idx == 0 ? "result" : fmt.tprintf("out_%d", res_idx)
						append(&fn.outputs, VG_Pin_Def{
							name             = strings.clone(rname),
							pin_type         = pt,
							pass_mode        = is_ref_ret ? .By_Reference : .Copy_Value,
							container_kind   = ck,
							is_array         = ck != .Single,
							custom_type_name = _b2_clone_opt(enc_cust),
						})
						res_idx += 1
					}
				}
			}

			body_txt := ""
			if pl.body != nil {
				if blk, ok_b := pl.body.derived_stmt.(^ast.Block_Stmt); ok_b {
					inner_s := clamp(blk.open.offset + 1, 0, len(parse_src))
					inner_e := clamp(blk.close.offset, inner_s, len(parse_src))
					// Uniformly dedent 1 tab outside multiline raw backtick strings so save cycles never drift tabs!
					body_txt = _vg_dedent_proc_body_safe(parse_src[inner_s:inner_e], context.temp_allocator)
				}
			}
			if fn.odin_body != "" do delete(fn.odin_body)
			fn.odin_body            = strings.clone(body_txt)
			fn.is_pure              = is_pure_attr
			fn.code_authored        = true
			fn.has_rich_odin_syntax = pl.type.calling_convention != nil || pl.type.generic || has_rich_params || stripped_plumbing_param || len(vd.names) > 1 || _vg_has_non_bp_attr(vd.attributes[:])
			fn.doc_comment          = _vg_extract_decl_doc_comment(&f, vd, context.allocator)
			fn.lifted_hash          = vg_hash_odin_fn_node(fn)
		}
	}

	// Pass 3: Auto-wire `Custom_Proc_Entry` (`◇ Delegate` pin 0) -> matching Input/Delegate Bind nodes (pin 1)
	// so `.odin` <-> Blueprint sync preserves visual Delegate wires cleanly without dropping bindings!
	for &bn in tmp_g.nodes {
		if bn.hot_proc_target == "" do continue
		if bn.kind != .Bind_Input_Action && bn.kind != .Bind_Input_Vector && bn.kind != .Bind_Debug_Key && bn.kind != .Delegate_Bind {
			continue
		}
		if pn := vg_find_custom_proc_node(&tmp_g, bn.hot_proc_target); pn != nil {
			already_wired := false
			for w in tmp_g.wires {
				if w.to_uid == bn.uid && w.to_pin == 1 {
					already_wired = true
					break
				}
			}
			if !already_wired {
				append(&tmp_g.wires, VG_Wire{from_uid = pn.uid, from_pin = 0, to_uid = bn.uid, to_pin = 1})
			}
		}
	}

	// Pass 3b: Splice auto-generated `after_delay_*` continuation procs directly onto
	// their `Delay_Timer.Completed` (pin 1) so `Event -> Delay -> Print` round-trips 1:1!
	synthetic_delay_entries := make([dynamic]int, 0, 4, context.temp_allocator)
	for &dn in tmp_g.nodes {
		if dn.kind != .Delay_Timer || !strings.has_prefix(dn.hot_proc_target, "after_delay_") do continue
		tgt_nm := dn.hot_proc_target
		pn := vg_find_custom_proc_node(&tmp_g, tgt_nm)
		if pn == nil do continue
		// Only inline if no other bind/call/delay targets this continuation proc
		shared_ref := false
		for &other in tmp_g.nodes {
			if other.uid == dn.uid || other.uid == pn.uid do continue
			if other.hot_proc_target == tgt_nm {
				shared_ref = true
				break
			}
		}
		if shared_ref do continue
		// Re-point outgoing Completed wire from `pn` pin 1 -> `dn` pin 1
		for &w in tmp_g.wires {
			if w.from_uid == pn.uid && w.from_pin == 1 {
				w.from_uid = dn.uid
				w.from_pin = 1
			}
		}
		// Reparent continuation's owned nodes into the delay node's subgraph
		for &on in tmp_g.nodes {
			if on.uid != pn.uid && on.owner_proc == tgt_nm {
				delete(on.owner_proc)
				on.owner_proc = dn.owner_proc != "" ? strings.clone(dn.owner_proc) : ""
			}
		}
		// Preserve the synthetic `"after_delay_N"` proc name in `lifted_delay_proc` (so non-destructive
		// reopen+save never deletes the original continuation proc) while clearing `hot_proc_target`!
		if dn.lifted_delay_proc != "" do delete(dn.lifted_delay_proc)
		dn.lifted_delay_proc = strings.clone(tgt_nm)
		dn.code_authored = true
		delete(dn.hot_proc_target)
		dn.hot_proc_target = ""
		append(&event_roots, dn.uid)
		append(&synthetic_delay_entries, pn.uid)
	}
	for rem_uid in synthetic_delay_entries {
		for wi := len(tmp_g.wires) - 1; wi >= 0; wi -= 1 {
			if tmp_g.wires[wi].from_uid == rem_uid || tmp_g.wires[wi].to_uid == rem_uid {
				ordered_remove(&tmp_g.wires, wi)
			}
		}
		for ni := len(tmp_g.nodes) - 1; ni >= 0; ni -= 1 {
			if tmp_g.nodes[ni].uid == rem_uid {
				vg_destroy_node(&tmp_g.nodes[ni])
				ordered_remove(&tmp_g.nodes, ni)
				break
			}
		}
	}

	// Pass 3c: Sync forward-referenced `Call_Blueprint_Proc` input & return pins + purity against lifted `Custom_Proc_Entry` + `Proc_Return`
	for &cn in tmp_g.nodes {
		if cn.kind != .Call_Blueprint_Proc || cn.hot_proc_target == "" do continue
		if entry := vg_find_custom_proc_node(&tmp_g, cn.hot_proc_target); entry != nil {
			cn.is_pure = entry.is_pure
			if cn.is_pure {
				// Before stripping Exec pins from a pure `Call_Blueprint_Proc`, capture incoming/outgoing
				// Exec wires so we bridge `in_src -> out_dst` and NEVER sever the enclosing proc's exec chain!
				in_exec_srcs  := make([dynamic]VG_Wire, 0, 2, context.temp_allocator)
				out_exec_dsts := make([dynamic]VG_Wire, 0, 2, context.temp_allocator)
				if len(cn.inputs) > 0 && cn.inputs[0].pin_type == .Exec {
					_vg_destroy_pin_strings(&cn.inputs[0])
					ordered_remove(&cn.inputs, 0)
					for wi := len(tmp_g.wires) - 1; wi >= 0; wi -= 1 {
						if tmp_g.wires[wi].to_uid == cn.uid {
							if tmp_g.wires[wi].to_pin == 0 {
								append(&in_exec_srcs, tmp_g.wires[wi])
								ordered_remove(&tmp_g.wires, wi)
							} else {
								tmp_g.wires[wi].to_pin -= 1
							}
						}
					}
				}
				if len(cn.outputs) > 0 && cn.outputs[0].pin_type == .Exec {
					_vg_destroy_pin_strings(&cn.outputs[0])
					ordered_remove(&cn.outputs, 0)
					for wi := len(tmp_g.wires) - 1; wi >= 0; wi -= 1 {
						if tmp_g.wires[wi].from_uid == cn.uid {
							if tmp_g.wires[wi].from_pin == 0 {
								append(&out_exec_dsts, tmp_g.wires[wi])
								ordered_remove(&tmp_g.wires, wi)
							} else {
								tmp_g.wires[wi].from_pin -= 1
							}
						}
					}
				}
				for src_w in in_exec_srcs {
					for dst_w in out_exec_dsts {
						if src_w.from_uid != 0 && dst_w.to_uid != 0 && src_w.from_uid != dst_w.to_uid {
							append(&tmp_g.wires, VG_Wire{
								from_uid = src_w.from_uid,
								from_pin = src_w.from_pin,
								to_uid   = dst_w.to_uid,
								to_pin   = dst_w.to_pin,
							})
						}
					}
				}
			}
			in_base := (len(cn.inputs) > 0 && cn.inputs[0].pin_type == .Exec) ? 1 : 0
			expected_user_cnt := max(len(entry.outputs) - 2, 0)
			if len(cn.inputs) - in_base < expected_user_cnt {
				for pi in (2 + (len(cn.inputs) - in_base)) ..< len(entry.outputs) {
					ep := entry.outputs[pi]
					if ep.pin_type == .Exec || ep.pin_type == .Delegate || ep.split_parent_name != "" do continue
					append(&cn.inputs, _vg_clone_pin(&ep, context.allocator))
				}
			}
			if rn := vg_find_proc_return_node(&tmp_g, cn.hot_proc_target); rn != nil {
				out_base := (len(cn.outputs) > 0 && cn.outputs[0].pin_type == .Exec) ? 1 : 0
				rn_start := (len(rn.inputs) > 0 && rn.inputs[0].pin_type == .Exec) ? 1 : 0
				expected_ret_cnt := max(len(rn.inputs) - rn_start, 0)
				if len(cn.outputs) - out_base < expected_ret_cnt {
					for ri in (rn_start + (len(cn.outputs) - out_base)) ..< len(rn.inputs) {
						rp := rn.inputs[ri]
						if rp.pin_type == .Exec || rp.pin_type == .Delegate || rp.split_parent_name != "" do continue
						append(&cn.outputs, _vg_clone_pin(&rp, context.allocator))
					}
				}
			}
		}
	}

	// Pass 3d: Auto-expand modest void top-level Odin procedures (0 return values, <= 24 body lines)
	// in-place as Comment-Bubble Compound Frames so opening `.odin` files immediately reveals logic!
	top_n_cnt := len(tmp_g.nodes)
	for ni in 0 ..< top_n_cnt {
		if vg_is_void_auto_expand_candidate(&tmp_g.nodes[ni]) {
			fn_u := tmp_g.nodes[ni].uid
			_, _, _ = vg_expand_odin_fn_inline(&tmp_g, fn_u, fn_u, import_aliases)
		}
	}

	lifted_anything := len(tmp_g.structs) > 0 || len(tmp_g.enums) > 0 || len(tmp_g.bit_fields) > 0 || len(tmp_g.variables) > 0 || len(tmp_g.nodes) > 0
	if len(diag_list) > 0 && !lifted_anything {
		// Unliftable broken source (e.g. partial `Value_Decl` with parse errors): preserve caller's graph!
		vg_destroy_graph(&tmp_g)
		return diag_list[:], false
	}

	tmp_g.code_authored_source = true
	tmp_g.lifted_state_hash    = vg_hash_variables(tmp_g.variables[:])
	for ev_uid in event_roots {
		if ev_n := vg_find_node(&tmp_g, ev_uid); ev_n != nil {
			ev_n.lifted_hash = vg_hash_event_chain(&tmp_g, ev_uid)
		}
	}

	vg_destroy_graph(g)
	g^ = tmp_g
	// Always run Sugiyama Auto-Layout so lifted plain `.odin` nodes and auto-expanded bubbles never overlap!
	vg_auto_layout_graph(g)
	return diag_list[:], true
}

// =============================================================================
// Option C Hybrid In-Place Comment-Bubble Compound Expansion & AST Body Lifting
// =============================================================================

// Returns true for modest void top-level Odin procedures (0 non-Exec return outputs, non-empty
// body with <= 24 non-empty lines) that auto-expand by default into Comment Bubbles on open.
vg_is_void_auto_expand_candidate :: proc(fn: ^VG_Node) -> bool {
	if fn == nil || fn.kind != .Odin_Function_Node || fn.inline_parent_uid != 0 do return false
	if fn.is_pure || vg_is_inline_odin_stmt_node(fn) do return false
	body := strings.trim_space(fn.odin_body)
	if body == "" do return false
	for op in fn.outputs {
		if op.pin_type != .Exec && op.pin_type != .Delegate && op.split_parent_name == "" {
			return false
		}
	}
	non_empty_lines := 0
	for ln in strings.split_lines(body, context.temp_allocator) {
		t := strings.trim_space(ln)
		if t == "" || strings.has_prefix(t, "//") do continue
		non_empty_lines += 1
		if non_empty_lines > 24 do return false
	}
	return non_empty_lines > 0
}

// Returns true if `proc_name` is already open in the enclosing ancestor bubble chain ABOVE `node_uid`
// (guards recursive self/mutual calls `A -> B -> A` from infinite compound expansion).
vg_inline_bubble_has_ancestor_proc :: proc(g: ^Visual_Graph, node_uid: int, proc_name: string) -> bool {
	if g == nil || node_uid <= 0 || proc_name == "" do return false
	start_n := vg_find_node(g, node_uid)
	if start_n == nil do return false
	// Start strictly at the enclosing parent bubble (never match `node_uid`'s own call target!)
	cur_uid := start_n.inline_parent_uid
	if cur_uid <= 0 && start_n.owner_proc != "" {
		base_op := start_n.owner_proc
		if hi := strings.index_byte(base_op, '#'); hi >= 0 do base_op = base_op[:hi]
		if base_op == proc_name do return true
		if en := vg_find_custom_proc_node(g, base_op); en != nil {
			cur_uid = en.inline_parent_uid
		}
	}
	for _ in 0 ..< 32 {
		if cur_uid <= 0 do break
		n := vg_find_node(g, cur_uid)
		if n == nil do break
		if n.hot_proc_target == proc_name || n.title == proc_name {
			return true
		}
		if n.owner_proc != "" {
			base_op := n.owner_proc
			if hi := strings.index_byte(base_op, '#'); hi >= 0 do base_op = base_op[:hi]
			if base_op == proc_name do return true
		}
		cur_uid = n.inline_parent_uid
	}
	return false
}

// Recursively collapses and destroys all transient lifted child nodes (`inline_parent_uid`)
// owned by `host_uid` (and any nested sub-bubbles inside them), restoring `host_uid` to compact form.
vg_collapse_inline_bubble_nodes :: proc(g: ^Visual_Graph, host_uid: int) -> (removed_count: int) {
	if g == nil || host_uid <= 0 do return 0
	rem_uids := make(map[int]bool, 16, context.temp_allocator)
	for {
		added := false
		for &n in g.nodes {
			if n.inline_parent_uid == 0 || rem_uids[n.uid] do continue
			if n.inline_parent_uid == host_uid || rem_uids[n.inline_parent_uid] {
				rem_uids[n.uid] = true
				added = true
			}
		}
		if !added do break
	}
	if len(rem_uids) > 0 {
		for wi := len(g.wires) - 1; wi >= 0; wi -= 1 {
			w := g.wires[wi]
			if rem_uids[w.from_uid] || rem_uids[w.to_uid] {
				ordered_remove(&g.wires, wi)
			}
		}
		for ni := len(g.nodes) - 1; ni >= 0; ni -= 1 {
			if rem_uids[g.nodes[ni].uid] {
				vg_destroy_node(&g.nodes[ni])
				ordered_remove(&g.nodes, ni)
				removed_count += 1
			}
		}
	}
	if host := vg_find_node(g, host_uid); host != nil {
		host.inline_expanded          = false
		host.inline_tether_origin_uid = 0
	}
	return removed_count
}

// Parses a scoped Odin procedure body `odin_body` and lifts its statements directly into real
// visual nodes attached to `entry_uid` (Exec pin 1) with `inline_parent_uid = parent_uid`.
vg_lift_odin_body_into_proc :: proc(
	g:              ^Visual_Graph,
	parent_uid:     int,
	entry_uid:      int,
	owner_proc:     string,
	odin_body:      string,
	state_param:    string = "",
	import_aliases: map[string]string = nil,
	is_pure:        bool = false,
	out_pins:       []VG_Pin_Def = nil,
) -> (lifted_count: int) {
	if g == nil || entry_uid <= 0 do return 0
	trimmed := strings.trim_space(odin_body)
	start_cnt := len(g.nodes)

	if trimmed != "" {
		wrap_src := fmt.tprintf("package _haati_body_lift\n_haati_body :: proc() {{\n%s\n}}\n", trimmed)
		p := parser.default_parser()
		p.err  = proc(pos: tokenizer.Pos, format: string, args: ..any) {}
		p.warn = proc(pos: tokenizer.Pos, format: string, args: ..any) {}
		f := ast.File{
			fullpath = "_haati_body_lift.odin",
			src      = wrap_src,
		}
		parse_prev_alloc := context.allocator
		context.allocator = context.temp_allocator
		_ = parser.parse_file(&p, &f)
		context.allocator = parse_prev_alloc

		blk: ^ast.Block_Stmt
		for decl in f.decls {
			if decl == nil do continue
			vd, ok_v := decl.derived_stmt.(^ast.Value_Decl)
			if !ok_v || len(vd.values) == 0 || vd.values[0] == nil do continue
			if pl, ok_p := vd.values[0].derived_expr.(^ast.Proc_Lit); ok_p && pl.body != nil {
				if b, ok_b := pl.body.derived_stmt.(^ast.Block_Stmt); ok_b {
					blk = b
					break
				}
			}
		}

		// Seed import alias table from caller or standard Haati package aliases
		eff_imports := make(map[string]string, 24, context.temp_allocator)
		if import_aliases != nil {
			for k, v in import_aliases do eff_imports[k] = v
		} else {
			eff_imports["hot"]       = "haati:engine/hot_api"
			eff_imports["engine"]    = "haati:engine"
			eff_imports["csg"]       = "haati:engine/csg"
			eff_imports["vfx"]       = "haati:engine/vfx"
			eff_imports["audio"]     = "haati:engine/audio"
			eff_imports["phys"]      = "haati:engine/phys"
			eff_imports["physics3d"] = "haati:core_components/physics3d"
			eff_imports["scene"]     = "haati:engine/scene"
			eff_imports["save"]      = "haati:engine/save"
			eff_imports["cam"]       = "haati:engine/cam"
			eff_imports["ui"]        = "haati:engine/ui"
			eff_imports["anim"]      = "haati:engine/anim"
			eff_imports["motion"]    = "haati:packages/motion"
			eff_imports["ai"]        = "haati:engine/ai"
			eff_imports["dbg"]       = "haati:engine/dbg"
			eff_imports["math"]      = "core:math"
			eff_imports["linalg"]    = "core:math/linalg"
			eff_imports["fmt"]       = "core:fmt"
			eff_imports["strings"]   = "core:strings"
			eff_imports["slice"]     = "core:slice"
		}
		hot_alias := "hot"
		for k, v in eff_imports {
			if strings.has_suffix(v, "hot_api") {
				hot_alias = k
				break
			}
		}

		// Collect top-level Blueprint Custom_Proc_Entry targets so calls to them lift as `.Call_Blueprint_Proc`
		custom_ev_map := make(map[string]^ast.Proc_Lit, 8, context.temp_allocator)
		for &en in g.nodes {
			if en.kind == .Custom_Proc_Entry && en.inline_parent_uid == 0 {
				nm := en.hot_proc_target != "" ? en.hot_proc_target : en.title
				if nm != "" do custom_ev_map[nm] = nil
			}
		}

		eff_state := state_param
		if eff_state == "" && len(g.variables) > 0 {
			eff_state = "st"
		}

		last_uid := entry_uid
		last_pin := 1
		if blk != nil && len(blk.stmts) > 0 {
			last_uid, last_pin = _lift_stmt_list_to_exec_chain(
				g,
				blk.stmts,
				wrap_src,
				hot_alias,
				eff_imports,
				custom_ev_map,
				owner_proc,
				eff_state,
				entry_uid,
				1,
				0,
				nil,
				false,
				nil,
				0,
				true,
			)
		}

		// Fallback single compact Odin_Stmt card if AST parse failed (e.g. half-typed code)
		if len(g.nodes) == start_cnt {
			fb_uid := vg_add_node(g, .Odin_Function_Node, {}, fmt.tprintf("Odin_Stmt_%d", g.next_uid + 1))
			if fb := vg_find_node(g, fb_uid); fb != nil {
				if owner_proc != "" do fb.owner_proc = strings.clone(owner_proc)
				if fb.odin_body != "" do delete(fb.odin_body)
				fb.odin_body = strings.clone(trimmed)
				for &p in fb.inputs  do _vg_destroy_pin_strings(&p)
				for &p in fb.outputs do _vg_destroy_pin_strings(&p)
				clear(&fb.inputs)
				clear(&fb.outputs)
				append(&fb.inputs,  VG_Pin_Def{name = strings.clone("Exec"), pin_type = .Exec})
				append(&fb.outputs, VG_Pin_Def{name = strings.clone("Exec"), pin_type = .Exec})
			}
			append(&g.wires, VG_Wire{from_uid = entry_uid, from_pin = 1, to_uid = fb_uid, to_pin = 0})
			last_uid = fb_uid
			last_pin = 0
		}

		// Synthesize a clean docked `.Proc_Return` exit card for returning procs if no explicit `return` lifted one
		if len(out_pins) > 0 {
			has_ret := false
			for ni := start_cnt; ni < len(g.nodes); ni += 1 {
				if g.nodes[ni].kind == .Proc_Return {
					has_ret = true
					break
				}
			}
			if !has_ret {
				r_uid := vg_add_node(g, .Proc_Return, {}, owner_proc)
				if rn := vg_find_node(g, r_uid); rn != nil {
					for &ip in rn.inputs do _vg_destroy_pin_strings(&ip)
					clear(&rn.inputs)
					rn.is_pure = is_pure
					if !is_pure {
						append(&rn.inputs, VG_Pin_Def{name = strings.clone("Exec"), pin_type = .Exec})
					}
					for &op in out_pins {
						append(&rn.inputs, _vg_clone_pin(&op, context.allocator))
					}
				}
				if !is_pure {
					append(&g.wires, VG_Wire{from_uid = last_uid, from_pin = last_pin, to_uid = r_uid, to_pin = 0})
				}
			} else {
				// Sync return pin names & types onto lifted `.Proc_Return` nodes
				for ni := start_cnt; ni < len(g.nodes); ni += 1 {
					rn := &g.nodes[ni]
					if rn.kind != .Proc_Return do continue
					base_ri := (!rn.is_pure && len(rn.inputs) > 0 && rn.inputs[0].pin_type == .Exec) ? 1 : 0
					for op, ri in out_pins {
						pi := base_ri + ri
						if pi < len(rn.inputs) {
							if rn.inputs[pi].name != "" do delete(rn.inputs[pi].name)
							rn.inputs[pi].name             = strings.clone(op.name)
							rn.inputs[pi].pin_type         = op.pin_type
							rn.inputs[pi].pass_mode        = op.pass_mode
							rn.inputs[pi].container_kind   = op.container_kind
							rn.inputs[pi].is_array         = op.is_array
							if rn.inputs[pi].custom_type_name != "" do delete(rn.inputs[pi].custom_type_name)
							rn.inputs[pi].custom_type_name = _b2_clone_opt(op.custom_type_name)
						}
					}
				}
			}
		}
	}

	// Tag all newly lifted nodes as transient children of `parent_uid`
	for ni := start_cnt; ni < len(g.nodes); ni += 1 {
		g.nodes[ni].inline_parent_uid = parent_uid
		if owner_proc != "" && g.nodes[ni].owner_proc != owner_proc {
			if g.nodes[ni].owner_proc != "" do delete(g.nodes[ni].owner_proc)
			g.nodes[ni].owner_proc = strings.clone(owner_proc)
		}
	}
	return len(g.nodes) - start_cnt
}

// Non-destructively expands an `Odin_Function_Node`, `Custom_Proc_Entry`, `Call_Blueprint_Proc`,
// or local `Call_Proc` in-place into a Comment-Bubble Compound Frame of real visual nodes.
// Supports recursive nested sub-bubbles with ancestor cycle protection (never infinite Matryoshka!).
vg_expand_odin_fn_inline :: proc(
	g:               ^Visual_Graph,
	host_uid:        int,
	target_proc_uid: int = 0,
	import_aliases:  map[string]string = nil,
) -> (entry_uid: int, lifted_count: int, ok: bool) {
	if g == nil || host_uid <= 0 do return 0, 0, false
	host := vg_find_node(g, host_uid)
	if host == nil || vg_is_inline_odin_stmt_node(host) do return 0, 0, false

	target: ^VG_Node
	if target_proc_uid > 0 {
		target = vg_find_node(g, target_proc_uid)
	} else if host.kind == .Odin_Function_Node || host.kind == .Custom_Proc_Entry {
		target = host
	} else if host.kind == .Call_Blueprint_Proc || (host.kind == .Call_Proc && host.call_import_alias == "") {
		target = vg_find_local_proc_node(g, host.hot_proc_target != "" ? host.hot_proc_target : host.title)
	}
	if target == nil do return 0, 0, false
	if target.kind != .Odin_Function_Node && target.kind != .Custom_Proc_Entry do return 0, 0, false

	target_uid  := target.uid
	target_kind := target.kind
	target_nm   := strings.clone(target.hot_proc_target != "" ? target.hot_proc_target : target.title, context.temp_allocator)
	if target_nm == "" do target_nm = "Proc"

	// Cycle guard: prevent recursive self/mutual expansion (`foo -> foo` or `A -> B -> A`)
	if host_uid != target_uid && vg_inline_bubble_has_ancestor_proc(g, host_uid, target_nm) {
		return 0, 0, false
	}

	// Idempotent refresh: clear any prior transient children of `host_uid`
	_ = vg_collapse_inline_bubble_nodes(g, host_uid)
	host   = vg_find_node(g, host_uid)
	target = vg_find_node(g, target_uid)
	if host == nil || target == nil do return 0, 0, false

	scope_key := host_uid == target_uid ? target_nm : fmt.tprintf("%s#%d", target_nm, host_uid)

	if target_kind == .Odin_Function_Node {
		target_pure := target.is_pure
		target_body := strings.clone(target.odin_body, context.temp_allocator)
		in_pins  := make([dynamic]VG_Pin_Def, 0, len(target.inputs), context.temp_allocator)
		out_pins := make([dynamic]VG_Pin_Def, 0, len(target.outputs), context.temp_allocator)
		for ip in target.inputs {
			if ip.pin_type == .Exec || ip.pin_type == .Delegate || ip.split_parent_name != "" do continue
			append(&in_pins, ip)
		}
		for op in target.outputs {
			if op.pin_type == .Exec || op.pin_type == .Delegate || op.split_parent_name != "" do continue
			append(&out_pins, op)
		}

		// Create transient docked Entry rail node inside the bubble with exact procedure parameters
		entry_uid = vg_add_node(g, .Custom_Proc_Entry, host.pos, target_nm)
		if en := vg_find_node(g, entry_uid); en != nil {
			en.inline_parent_uid = host_uid
			en.is_pure           = target_pure
			if en.owner_proc != "" do delete(en.owner_proc)
			en.owner_proc = strings.clone(scope_key)
			if en.hot_proc_target != "" do delete(en.hot_proc_target)
			en.hot_proc_target = strings.clone(target_nm)
			for &p in in_pins {
				append(&en.outputs, _vg_clone_pin(&p, context.allocator))
			}
		}

		lifted_count = vg_lift_odin_body_into_proc(
			g,
			host_uid,
			entry_uid,
			scope_key,
			target_body,
			"",
			import_aliases,
			target_pure,
			out_pins[:],
		)
		if h2 := vg_find_node(g, host_uid); h2 != nil {
			h2.inline_expanded = true
		}
		return entry_uid, lifted_count, true
	}

	// `target_kind == .Custom_Proc_Entry`
	if host_uid == target_uid {
		// Direct in-place display of a Blueprint Custom_Proc_Entry's own subgraph!
		// If it's a verbatim Odin-body tunnel with no visual body nodes yet, lift a transient visual preview.
		has_body_nodes := false
		for &n in g.nodes {
			if n.uid != target_uid && n.inline_parent_uid == 0 && n.owner_proc == target_nm {
				has_body_nodes = true
				break
			}
		}
		if !has_body_nodes && target.proc_use_odin_body && strings.trim_space(target.odin_body) != "" {
			t_body := strings.clone(target.odin_body, context.temp_allocator)
			t_pure := target.is_pure
			lifted_count = vg_lift_odin_body_into_proc(g, host_uid, target_uid, target_nm, t_body, "", import_aliases, t_pure, nil)
		}
		if h2 := vg_find_node(g, host_uid); h2 != nil {
			h2.inline_expanded = true
		}
		return target_uid, lifted_count, true
	}

	// Recursive expansion of a `Call_Blueprint_Proc` / local call targeting a `Custom_Proc_Entry`:
	// clone its visual subgraph as transient `inline_parent_uid = host_uid` nodes with remapped UIDs!
	src_indices := make([dynamic]int, 0, 16, context.temp_allocator)
	for &n, ni in g.nodes {
		if n.inline_parent_uid != 0 do continue
		if n.uid == target_uid || n.owner_proc == target_nm {
			append(&src_indices, ni)
		}
	}
	if len(src_indices) == 0 do return 0, 0, false

	// Snapshot clones first because appending to `g.nodes` can reallocate `g.nodes`
	uid_remap := make(map[int]int, len(src_indices) * 2, context.temp_allocator)
	clones    := make([dynamic]VG_Node, 0, len(src_indices), context.temp_allocator)
	for si in src_indices {
		sn := &g.nodes[si]
		g.next_uid += 1
		nuid := g.next_uid
		uid_remap[sn.uid] = nuid
		cn := vg_clone_node(sn, context.allocator)
		cn.uid               = nuid
		cn.inline_parent_uid = host_uid
		cn.inline_expanded   = false
		cn.code_authored     = false
		cn.lifted_hash       = 0
		if cn.owner_proc != "" do delete(cn.owner_proc)
		cn.owner_proc = strings.clone(scope_key)
		if sn.uid == target_uid {
			entry_uid = nuid
		}
		append(&clones, cn)
	}
	for cn in clones {
		append(&g.nodes, cn)
	}
	orig_w_cnt := len(g.wires)
	for wi in 0 ..< orig_w_cnt {
		w := g.wires[wi]
		nf, ok_f := uid_remap[w.from_uid]
		nt, ok_t := uid_remap[w.to_uid]
		if ok_f && ok_t {
			append(&g.wires, VG_Wire{from_uid = nf, from_pin = w.from_pin, to_uid = nt, to_pin = w.to_pin})
		}
	}
	lifted_count = max(len(clones) - 1, 0)
	if lifted_count == 0 && entry_uid > 0 {
		if en := vg_find_node(g, entry_uid); en != nil && en.proc_use_odin_body && strings.trim_space(en.odin_body) != "" {
			eb := strings.clone(en.odin_body, context.temp_allocator)
			ep := en.is_pure
			lifted_count = vg_lift_odin_body_into_proc(g, host_uid, entry_uid, scope_key, eb, "", import_aliases, ep, nil)
		}
	}
	if h2 := vg_find_node(g, host_uid); h2 != nil {
		h2.inline_expanded = true
	}
	return entry_uid, lifted_count, true
}
