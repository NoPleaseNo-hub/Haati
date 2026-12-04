package engine

// =============================================================================
// `.bodin` V2 COMPACT LAYOUT CODEC, PLAIN `.odin` AST LIFTER & AUTO-LAYOUT
// =============================================================================
// Architecture (`Agent_Docs/06_BODIN_V2_AND_V3_SPEC.md`):
//   - Two clean files:
//       1. `<name>.odin`  — 100% pure, idiomatic Odin logic & data (zero ABI glue,
//                           zero embedded JSON; survives V2 -> V3 -> V4 upgrades).
//       2. `<name>.bodin` — Compact 1-line-per-record visual layout & graph metadata
//                           (~5-8x smaller than V1 JSON, < 20 us zero-JSON parse,
//                           human & agent readable for instant wire diagnostics,
//                           forward-compatible by skipping unknown record tags).
//   - Fault-tolerant recursive AST lifter (`vg_lift_odin_source_to_graph`):
//       Opens ANY plain `.odin` script (even with syntax errors!) into visual nodes
//       without touching disk; preserves complex or broken Odin cleanly inside
//       editable `Odin_Function_Node` cards.
//   - Deterministic Sugiyama Layered DAG Auto-Layout (`vg_auto_layout_graph`):
//       Computes X columns via topological exec depth + pure feeder alignment,
//       barycenter Y lanes, and measured AABB collision spacing (zero overlaps).
//   - Non-destructive AST byte-span patcher (`vg_patch_odin_decl_non_destructive`):
//       Updates only touched top-level declarations in `<name>.odin` while leaving
//       user comments, formatting, imports, and untouched procs byte-for-byte intact.

import "core:fmt"
import "core:math"
import "core:mem"
import "core:odin/ast"
import "core:odin/parser"
import "core:odin/tokenizer"
import "core:os"
import "core:path/filepath"
import "core:reflect"
import "core:slice"
import "core:strconv"
import "core:strings"
import hot "hot_api"

BODIN_V2_HEADER :: "bodin 2"

// =============================================================================
// Sibling Path Resolution (`foo.odin` <-> `foo.bodin`)
// =============================================================================

vg_bodin_sibling_odin_path :: proc(path: string, allocator := context.temp_allocator) -> string {
	if path == "" do return ""
	low := strings.to_lower(path, context.temp_allocator)
	if strings.has_suffix(low, ".odin") {
		return strings.clone(path, allocator)
	}
	if strings.has_suffix(low, ".bodin") {
		return strings.concatenate({path[:len(path) - 6], ".odin"}, allocator)
	}
	if strings.has_suffix(low, ".mhgraph") {
		return strings.concatenate({path[:len(path) - 8], ".odin"}, allocator)
	}
	return strings.concatenate({path, ".odin"}, allocator)
}

vg_odin_sibling_bodin_path :: proc(path: string, allocator := context.temp_allocator) -> string {
	if path == "" do return ""
	low := strings.to_lower(path, context.temp_allocator)
	if strings.has_suffix(low, ".bodin") {
		return strings.clone(path, allocator)
	}
	if strings.has_suffix(low, ".odin") {
		return strings.concatenate({path[:len(path) - 5], ".bodin"}, allocator)
	}
	if strings.has_suffix(low, ".mhgraph") {
		return strings.concatenate({path[:len(path) - 8], ".bodin"}, allocator)
	}
	return strings.concatenate({path, ".bodin"}, allocator)
}

vg_is_bodin_v2_bytes :: proc(data: []u8) -> bool {
	if len(data) < len(BODIN_V2_HEADER) do return false
	s := string(data)
	pos := 0
	for pos < len(s) {
		nl := strings.index_byte(s[pos:], '\n')
		end := nl >= 0 ? pos + nl : len(s)
		ln := strings.trim_space(strings.trim_suffix(s[pos:end], "\r"))
		if ln != "" && !strings.has_prefix(ln, "#") {
			return ln == BODIN_V2_HEADER || strings.has_prefix(ln, "bodin 2 ")
		}
		if nl < 0 do break
		pos = end + 1
	}
	return false
}

// =============================================================================
// Quoted Single-Line Token Encoding / Decoding (Zero-JSON, Lossless Escaping)
// =============================================================================

@(private = "file")
_b2_write_quoted :: proc(b: ^strings.Builder, s: string) {
	strings.write_byte(b, '"')
	for i := 0; i < len(s); i += 1 {
		ch := s[i]
		switch ch {
		case '\\': strings.write_string(b, "\\\\")
		case '"':  strings.write_string(b, "\\\"")
		case '\n': strings.write_string(b, "\\n")
		case '\r': strings.write_string(b, "\\r")
		case '\t': strings.write_string(b, "\\t")
		case:      strings.write_byte(b, ch)
		}
	}
	strings.write_byte(b, '"')
}

@(private = "file")
_b2_tokenize_line :: proc(line: string, allocator := context.temp_allocator) -> []string {
	out := make([dynamic]string, 0, 16, allocator)
	i := 0
	n := len(line)
	for i < n {
		for i < n && (line[i] == ' ' || line[i] == '\t') {
			i += 1
		}
		if i >= n do break
		if line[i] == '"' {
			i += 1
			sb := strings.builder_make(0, 32, allocator)
			for i < n {
				ch := line[i]
				if ch == '\\' && i + 1 < n {
					nxt := line[i + 1]
					switch nxt {
					case '\\': strings.write_byte(&sb, '\\')
					case '"':  strings.write_byte(&sb, '"')
					case 'n':  strings.write_byte(&sb, '\n')
					case 'r':  strings.write_byte(&sb, '\r')
					case 't':  strings.write_byte(&sb, '\t')
					case:      strings.write_byte(&sb, nxt)
					}
					i += 2
				} else if ch == '"' {
					i += 1
					break
				} else {
					strings.write_byte(&sb, ch)
					i += 1
				}
			}
			append(&out, strings.to_string(sb))
		} else {
			start := i
			for i < n && line[i] != ' ' && line[i] != '\t' {
				i += 1
			}
			append(&out, line[start:i])
		}
	}
	return out[:]
}

@(private = "file")
_b2_parse_vec2 :: proc(tok: string) -> [2]f32 {
	c := strings.index_byte(tok, ',')
	if c < 0 do return {}
	x, _ := strconv.parse_f32(tok[:c])
	y, _ := strconv.parse_f32(tok[c + 1:])
	return {x, y}
}

@(private = "file")
_b2_parse_vec3 :: proc(tok: string) -> [3]f32 {
	parts := strings.split(tok, ",", context.temp_allocator)
	if len(parts) < 3 do return {}
	x, _ := strconv.parse_f32(parts[0])
	y, _ := strconv.parse_f32(parts[1])
	z, _ := strconv.parse_f32(parts[2])
	return {x, y, z}
}

@(private = "file")
_b2_parse_vec4 :: proc(tok: string) -> [4]f32 {
	parts := strings.split(tok, ",", context.temp_allocator)
	if len(parts) < 4 do return {}
	x, _ := strconv.parse_f32(parts[0])
	y, _ := strconv.parse_f32(parts[1])
	z, _ := strconv.parse_f32(parts[2])
	w, _ := strconv.parse_f32(parts[3])
	return {x, y, z, w}
}

@(private = "file")
_b2_clone_opt :: #force_inline proc(s: string) -> string {
	return s != "" ? strings.clone(s) : ""
}

// =============================================================================
// `.bodin` V2 Serializer & Parser (Compact 1-Line-Per-Record Text)
// =============================================================================

vg_serialize_bodin_v2 :: proc(
	g:          ^Visual_Graph,
	pan:        [2]f32 = {},
	zoom:       f32 = 1.0,
	wire_style: int = 0,
	allocator := context.temp_allocator,
) -> string {
	if g == nil do return strings.clone("bodin 2\n", allocator)
	b := strings.builder_make(0, 2048, allocator)

	strings.write_string(&b, BODIN_V2_HEADER)
	strings.write_byte(&b, '\n')

	// Graph header
	strings.write_string(&b, "graph ")
	_b2_write_quoted(&b, g.name)
	fmt.sbprintf(&b, " %v %d ", g.domain, g.next_uid)
	_b2_write_quoted(&b, g.package_target)
	strings.write_byte(&b, '\n')

	// Canvas camera & wire style
	fmt.sbprintf(&b, "view %.2f,%.2f %.3f %d\n", pan.x, pan.y, zoom > 0.05 ? zoom : 1.0, wire_style)

	// Using spaces & delegates
	if len(g.using_spaces) > 0 {
		strings.write_string(&b, "spaces")
		for sp in g.using_spaces {
			strings.write_byte(&b, ' ')
			_b2_write_quoted(&b, sp)
		}
		strings.write_byte(&b, '\n')
	}
	for d in g.delegates {
		strings.write_string(&b, "delegate ")
		_b2_write_quoted(&b, d)
		strings.write_byte(&b, '\n')
	}

	// Enums
	for ed in g.enums {
		strings.write_string(&b, "enum ")
		_b2_write_quoted(&b, ed.name)
		fmt.sbprintf(&b, " %d ", ed.has_bitset ? 1 : 0)
		_b2_write_quoted(&b, ed.bitset_name)
		for v in ed.variants {
			strings.write_byte(&b, ' ')
			_b2_write_quoted(&b, v)
		}
		strings.write_byte(&b, '\n')
	}

	// Structs
	for sd in g.structs {
		strings.write_string(&b, "struct ")
		_b2_write_quoted(&b, sd.name)
		strings.write_byte(&b, ' ')
		_b2_write_quoted(&b, sd.using_parent_name)
		strings.write_byte(&b, '\n')
		for f in sd.fields {
			strings.write_string(&b, "sfield ")
			_b2_write_quoted(&b, sd.name)
			strings.write_byte(&b, ' ')
			_b2_write_quoted(&b, f.name)
			fmt.sbprintf(&b, " %v ", f.pin_type)
			_b2_write_quoted(&b, f.custom_type)
			fmt.sbprintf(&b, " %.5f %d %d %d\n", f.default_f32, f.default_int, f.default_bool ? 1 : 0, f.is_hidden ? 1 : 0)
		}
	}

	// Blueprint variables (State fields)
	for v in g.variables {
		ck := vg_resolve_container_kind(v)
		strings.write_string(&b, "var ")
		_b2_write_quoted(&b, v.name)
		fmt.sbprintf(&b, " %v %v %d %d ", v.pin_type, ck, v.array_count, v.instance_editable ? 1 : 0)
		_b2_write_quoted(&b, v.custom_type_name)
		fmt.sbprintf(&b, " %.5f %d %d %d %.4f,%.4f,%.4f ", v.default_f32, v.default_int, v.default_i64, v.default_bool ? 1 : 0, v.default_vec3.x, v.default_vec3.y, v.default_vec3.z)
		_b2_write_quoted(&b, v.default_str)
		strings.write_byte(&b, ' ')
		_b2_write_quoted(&b, v.category)
		if len(v.default_f32_list) > 0 {
			strings.write_string(&b, " list=")
			for fv, fi in v.default_f32_list {
				if fi > 0 do strings.write_byte(&b, ',')
				fmt.sbprintf(&b, "%.5f", fv)
			}
		}
		strings.write_byte(&b, '\n')
	}

	// Nodes + pins + bodies
	for n in g.nodes {
		flags: u32 = 0
		if n.enabled            do flags |= 1 << 0
		if n.is_pure            do flags |= 1 << 1
		if n.proc_use_odin_body do flags |= 1 << 2
		if n.var_as_ref         do flags |= 1 << 3
		if n.per_object_ts      do flags |= 1 << 4
		if n.loop_reverse       do flags |= 1 << 5
		if n.consume_input      do flags |= 1 << 6
		if n.is_look_vector     do flags |= 1 << 7

		fmt.sbprintf(&b, "node %d %v %.1f,%.1f %d ", n.uid, n.kind, n.pos.x, n.pos.y, flags)
		_b2_write_quoted(&b, n.owner_proc)
		strings.write_byte(&b, ' ')
		_b2_write_quoted(&b, n.title)
		strings.write_byte(&b, ' ')
		_b2_write_quoted(&b, n.var_name)
		strings.write_byte(&b, ' ')
		_b2_write_quoted(&b, n.hot_proc_target)
		strings.write_byte(&b, ' ')
		_b2_write_quoted(&b, n.target_var_or_type)
		fmt.sbprintf(&b, " %v %v %d %v %d %d ", n.math_op, n.for_mode, n.sub_op, n.trigger_edge, n.input_priority, n.debug_key_code)
		_b2_write_quoted(&b, n.action_name)
		strings.write_byte(&b, ' ')
		_b2_write_quoted(&b, n.delegate_name)
		strings.write_byte(&b, '\n')

		if n.math_expr != "" {
			fmt.sbprintf(&b, "expr %d ", n.uid)
			_b2_write_quoted(&b, n.math_expr)
			strings.write_byte(&b, '\n')
		}
		if n.odin_body != "" {
			fmt.sbprintf(&b, "body %d ", n.uid)
			_b2_write_quoted(&b, n.odin_body)
			strings.write_byte(&b, '\n')
		}
		for ip in n.inputs {
			pck := vg_pin_container_kind(ip)
			fmt.sbprintf(&b, "pin_in %d ", n.uid)
			_b2_write_quoted(&b, ip.name)
			fmt.sbprintf(&b, " %v %v %v ", ip.pin_type, ip.pass_mode, pck)
			_b2_write_quoted(&b, ip.custom_type_name)
			fmt.sbprintf(&b, " %.5f %d %d %d %.4f,%.4f,%.4f %.4f,%.4f,%.4f,%.4f ",
				ip.default_f32, ip.default_int, ip.default_i64, ip.default_bool ? 1 : 0,
				ip.default_vec3.x, ip.default_vec3.y, ip.default_vec3.z,
				ip.default_vec4.x, ip.default_vec4.y, ip.default_vec4.z, ip.default_vec4.w)
			_b2_write_quoted(&b, ip.default_str)
			if ip.split_expanded || ip.split_parent_name != "" {
				fmt.sbprintf(&b, " %d ", ip.split_expanded ? 1 : 0)
				_b2_write_quoted(&b, ip.split_parent_name)
				strings.write_byte(&b, ' ')
				_b2_write_quoted(&b, ip.split_field_name)
			}
			strings.write_byte(&b, '\n')
		}
		for op in n.outputs {
			pck := vg_pin_container_kind(op)
			fmt.sbprintf(&b, "pin_out %d ", n.uid)
			_b2_write_quoted(&b, op.name)
			fmt.sbprintf(&b, " %v %v %v %d ", op.pin_type, op.pass_mode, pck, op.is_addressable ? 1 : 0)
			_b2_write_quoted(&b, op.custom_type_name)
			if op.split_expanded || op.split_parent_name != "" {
				fmt.sbprintf(&b, " %d ", op.split_expanded ? 1 : 0)
				_b2_write_quoted(&b, op.split_parent_name)
				strings.write_byte(&b, ' ')
				_b2_write_quoted(&b, op.split_field_name)
			}
			strings.write_byte(&b, '\n')
		}
	}

	// Wires (ultra-readable `wire 4:0 -> 7:1`!)
	for w in g.wires {
		fmt.sbprintf(&b, "wire %d:%d -> %d:%d\n", w.from_uid, w.from_pin, w.to_uid, w.to_pin)
	}

	// Comment boxes
	for cm in g.comments {
		fmt.sbprintf(&b, "comment %.1f,%.1f %.1f,%.1f %.3f,%.3f,%.3f,%.3f ", cm.pos.x, cm.pos.y, cm.size.x, cm.size.y, cm.color.r, cm.color.g, cm.color.b, cm.color.a)
		_b2_write_quoted(&b, cm.title)
		strings.write_byte(&b, '\n')
	}

	return strings.to_string(b)
}

vg_parse_bodin_v2 :: proc(g: ^Visual_Graph, raw: string) -> (pan: [2]f32, zoom: f32, wire_style: int, ok: bool) {
	zoom = 1.0
	if g == nil || len(raw) == 0 do return {}, 1.0, 0, false

	vg_destroy_graph(g)
	seen_header := false

	pos := 0
	for pos < len(raw) {
		nl := strings.index_byte(raw[pos:], '\n')
		end := nl >= 0 ? pos + nl : len(raw)
		line := strings.trim_space(strings.trim_suffix(raw[pos:end], "\r"))
		if nl < 0 {
			pos = len(raw)
		} else {
			pos = end + 1
		}
		if line == "" || strings.has_prefix(line, "#") || strings.has_prefix(line, "//") do continue

		toks := _b2_tokenize_line(line, context.temp_allocator)
		if len(toks) == 0 do continue

		tag := toks[0]
		if !seen_header {
			if tag == "bodin" && len(toks) >= 2 && toks[1] == "2" {
				seen_header = true
				continue
			}
			return {}, 1.0, 0, false
		}

		switch tag {
		case "graph":
			if len(toks) >= 4 {
				g.name = _b2_clone_opt(toks[1])
				if dom, ok_d := reflect.enum_from_name(VG_Graph_Domain, toks[2]); ok_d {
					g.domain = dom
				}
				g.next_uid, _ = strconv.parse_int(toks[3])
				if len(toks) >= 5 {
					g.package_target = _b2_clone_opt(toks[4])
				}
			}

		case "view":
			if len(toks) >= 3 {
				pan = _b2_parse_vec2(toks[1])
				if z, ok_z := strconv.parse_f32(toks[2]); ok_z && z > 0.05 {
					zoom = z
				}
				if len(toks) >= 4 {
					wire_style, _ = strconv.parse_int(toks[3])
				}
			}

		case "spaces":
			for ti in 1 ..< len(toks) {
				append(&g.using_spaces, strings.clone(toks[ti]))
			}

		case "delegate":
			if len(toks) >= 2 {
				append(&g.delegates, strings.clone(toks[1]))
			}

		case "enum":
			if len(toks) >= 4 {
				ed := VG_Enum_Decl{
					name        = strings.clone(toks[1]),
					has_bitset  = toks[2] == "1",
					bitset_name = _b2_clone_opt(toks[3]),
				}
				for ti in 4 ..< len(toks) {
					append(&ed.variants, strings.clone(toks[ti]))
				}
				append(&g.enums, ed)
			}

		case "struct":
			if len(toks) >= 2 {
				sd := VG_Struct_Decl{
					name              = strings.clone(toks[1]),
					using_parent_name = len(toks) >= 3 ? _b2_clone_opt(toks[2]) : "",
				}
				append(&g.structs, sd)
			}

		case "sfield":
			if len(toks) >= 5 {
				if sd := vg_find_struct_decl(g, toks[1]); sd != nil {
					pt := hot.Hot_Pin_Type.Float
					if p, ok_p := reflect.enum_from_name(hot.Hot_Pin_Type, toks[3]); ok_p do pt = p
					f := VG_Struct_Field{
						name        = strings.clone(toks[2]),
						pin_type    = pt,
						custom_type = _b2_clone_opt(toks[4]),
					}
					if len(toks) >= 6 do f.default_f32, _ = strconv.parse_f32(toks[5])
					if len(toks) >= 7 { iv, _ := strconv.parse_int(toks[6]); f.default_int = i32(iv) }
					if len(toks) >= 8 do f.default_bool = toks[7] == "1"
					if len(toks) >= 9 do f.is_hidden = toks[8] == "1"
					append(&sd.fields, f)
				}
			}

		case "var":
			if len(toks) >= 7 {
				pt := hot.Hot_Pin_Type.Float
				if p, ok_p := reflect.enum_from_name(hot.Hot_Pin_Type, toks[2]); ok_p do pt = p
				ck := VG_Container_Kind.Single
				if c, ok_c := reflect.enum_from_name(VG_Container_Kind, toks[3]); ok_c do ck = c
				acnt, _ := strconv.parse_int(toks[4])
				v := VG_Var_Decl{
					name              = strings.clone(toks[1]),
					pin_type          = pt,
					container_kind    = ck,
					is_array          = ck != .Single,
					array_count       = acnt,
					array_is_bounded  = ck == .Bounded_Array,
					instance_editable = toks[5] == "1",
					custom_type_name  = _b2_clone_opt(toks[6]),
				}
				if len(toks) >= 8  do v.default_f32, _ = strconv.parse_f32(toks[7])
				if len(toks) >= 9  { iv, _ := strconv.parse_int(toks[8]); v.default_int = i32(iv) }
				if len(toks) >= 10 do v.default_i64, _ = strconv.parse_i64(toks[9])
				if len(toks) >= 11 do v.default_bool = toks[10] == "1"
				if len(toks) >= 12 do v.default_vec3 = _b2_parse_vec3(toks[11])
				if len(toks) >= 13 do v.default_str = _b2_clone_opt(toks[12])
				if len(toks) >= 14 do v.category = _b2_clone_opt(toks[13])
				for ti in 14 ..< len(toks) {
					if strings.has_prefix(toks[ti], "list=") {
						vals := strings.split(toks[ti][5:], ",", context.temp_allocator)
						for vs in vals {
							if fv, ok_f := strconv.parse_f32(vs); ok_f {
								append(&v.default_f32_list, fv)
							}
						}
					}
				}
				append(&g.variables, v)
			}

		case "node":
			if len(toks) >= 11 {
				uid, _ := strconv.parse_int(toks[1])
				kind := VG_Node_Kind.Event_Init
				if k, ok_k := reflect.enum_from_name(VG_Node_Kind, toks[2]); ok_k do kind = k
				npos := _b2_parse_vec2(toks[3])
				flags_i, _ := strconv.parse_u64(toks[4])
				flags := u32(flags_i)
				nd := VG_Node{
					uid                = uid,
					kind               = kind,
					pos                = npos,
					enabled            = (flags & (1 << 0)) != 0,
					is_pure            = (flags & (1 << 1)) != 0,
					proc_use_odin_body = (flags & (1 << 2)) != 0,
					var_as_ref         = (flags & (1 << 3)) != 0,
					per_object_ts      = (flags & (1 << 4)) != 0,
					loop_reverse       = (flags & (1 << 5)) != 0,
					consume_input      = (flags & (1 << 6)) != 0,
					is_look_vector     = (flags & (1 << 7)) != 0,
					owner_proc         = _b2_clone_opt(toks[5]),
					title              = _b2_clone_opt(toks[6]),
					var_name           = _b2_clone_opt(toks[7]),
					hot_proc_target    = _b2_clone_opt(toks[8]),
					target_var_or_type = _b2_clone_opt(toks[9]),
				}
				if len(toks) >= 11 {
					if mo, ok_m := reflect.enum_from_name(VG_Math_Op, toks[10]); ok_m do nd.math_op = mo
				}
				if len(toks) >= 12 {
					if fm, ok_f := reflect.enum_from_name(VG_For_Mode, toks[11]); ok_f do nd.for_mode = fm
				}
				if len(toks) >= 13 do nd.sub_op, _ = strconv.parse_int(toks[12])
				if len(toks) >= 14 {
					if te, ok_t := reflect.enum_from_name(hot.Hot_Trigger_Edge, toks[13]); ok_t do nd.trigger_edge = te
				}
				if len(toks) >= 15 { pv, _ := strconv.parse_int(toks[14]); nd.input_priority = i32(pv) }
				if len(toks) >= 16 { dk, _ := strconv.parse_int(toks[15]); nd.debug_key_code = i32(dk) }
				if len(toks) >= 17 do nd.action_name = _b2_clone_opt(toks[16])
				if len(toks) >= 18 do nd.delegate_name = _b2_clone_opt(toks[17])
				if uid > g.next_uid do g.next_uid = uid
				append(&g.nodes, nd)
			}

		case "expr":
			if len(toks) >= 3 {
				uid, _ := strconv.parse_int(toks[1])
				if nd := vg_find_node(g, uid); nd != nil {
					if nd.math_expr != "" do delete(nd.math_expr)
					nd.math_expr = strings.clone(toks[2])
				}
			}

		case "body":
			if len(toks) >= 3 {
				uid, _ := strconv.parse_int(toks[1])
				if nd := vg_find_node(g, uid); nd != nil {
					if nd.odin_body != "" do delete(nd.odin_body)
					nd.odin_body = strings.clone(toks[2])
				}
			}

		case "pin_in":
			if len(toks) >= 7 {
				uid, _ := strconv.parse_int(toks[1])
				if nd := vg_find_node(g, uid); nd != nil {
					pt := hot.Hot_Pin_Type.Float
					if p, ok_p := reflect.enum_from_name(hot.Hot_Pin_Type, toks[3]); ok_p do pt = p
					pm := hot.Hot_Pass_Mode.Copy_Value
					if m, ok_m := reflect.enum_from_name(hot.Hot_Pass_Mode, toks[4]); ok_m do pm = m
					ck := VG_Container_Kind.Single
					if c, ok_c := reflect.enum_from_name(VG_Container_Kind, toks[5]); ok_c do ck = c
					pdef := VG_Pin_Def{
						name             = strings.clone(toks[2]),
						pin_type         = pt,
						pass_mode        = pm,
						container_kind   = ck,
						is_array         = ck != .Single,
						custom_type_name = _b2_clone_opt(toks[6]),
					}
					if len(toks) >= 8  do pdef.default_f32, _ = strconv.parse_f32(toks[7])
					if len(toks) >= 9  { iv, _ := strconv.parse_int(toks[8]); pdef.default_int = i32(iv) }
					if len(toks) >= 10 do pdef.default_i64, _ = strconv.parse_i64(toks[9])
					if len(toks) >= 11 do pdef.default_bool = toks[10] == "1"
					if len(toks) >= 12 do pdef.default_vec3 = _b2_parse_vec3(toks[11])
					if len(toks) >= 13 do pdef.default_vec4 = _b2_parse_vec4(toks[12])
					if len(toks) >= 14 do pdef.default_str = _b2_clone_opt(toks[13])
					if len(toks) >= 15 do pdef.split_expanded = toks[14] == "1"
					if len(toks) >= 16 do pdef.split_parent_name = _b2_clone_opt(toks[15])
					if len(toks) >= 17 do pdef.split_field_name = _b2_clone_opt(toks[16])
					append(&nd.inputs, pdef)
				}
			}

		case "pin_out":
			if len(toks) >= 8 {
				uid, _ := strconv.parse_int(toks[1])
				if nd := vg_find_node(g, uid); nd != nil {
					pt := hot.Hot_Pin_Type.Float
					if p, ok_p := reflect.enum_from_name(hot.Hot_Pin_Type, toks[3]); ok_p do pt = p
					pm := hot.Hot_Pass_Mode.Copy_Value
					if m, ok_m := reflect.enum_from_name(hot.Hot_Pass_Mode, toks[4]); ok_m do pm = m
					ck := VG_Container_Kind.Single
					if c, ok_c := reflect.enum_from_name(VG_Container_Kind, toks[5]); ok_c do ck = c
					pdef := VG_Pin_Def{
						name             = strings.clone(toks[2]),
						pin_type         = pt,
						pass_mode        = pm,
						container_kind   = ck,
						is_array         = ck != .Single,
						is_addressable   = toks[6] == "1",
						custom_type_name = _b2_clone_opt(toks[7]),
					}
					if len(toks) >= 9  do pdef.split_expanded = toks[8] == "1"
					if len(toks) >= 10 do pdef.split_parent_name = _b2_clone_opt(toks[9])
					if len(toks) >= 11 do pdef.split_field_name = _b2_clone_opt(toks[10])
					append(&nd.outputs, pdef)
				}
			}

		case "wire":
			// Format: `wire <from_uid>:<from_pin> -> <to_uid>:<to_pin>`
			if len(toks) >= 4 && toks[2] == "->" {
				c1 := strings.index_byte(toks[1], ':')
				c2 := strings.index_byte(toks[3], ':')
				if c1 > 0 && c2 > 0 {
					fu, ok1 := strconv.parse_int(toks[1][:c1])
					fp, ok2 := strconv.parse_int(toks[1][c1 + 1:])
					tu, ok3 := strconv.parse_int(toks[3][:c2])
					tp, ok4 := strconv.parse_int(toks[3][c2 + 1:])
					if ok1 && ok2 && ok3 && ok4 {
						append(&g.wires, VG_Wire{from_uid = fu, from_pin = fp, to_uid = tu, to_pin = tp})
					}
				}
			}

		case "comment":
			if len(toks) >= 5 {
				append(&g.comments, VG_Comment_Box{
					pos   = _b2_parse_vec2(toks[1]),
					size  = _b2_parse_vec2(toks[2]),
					color = _b2_parse_vec4(toks[3]),
					title = _b2_clone_opt(toks[4]),
				})
			}

		case:
			// Forward-compatible: silently skip unknown future V2.x/V3 record tags!
		}
	}

	if seen_header {
		vg_ensure_default_spaces(g)
		vg_infer_missing_owner_procs(g)
	}
	return pan, zoom, wire_style, seen_header
}

// Writes the 2-file `.bodin` V2 pair:
//   1. `<name>.odin`  — clean pure Odin source (zero ABI glue, zero layout JSON)
//   2. `<name>.bodin` — compact 1-line-per-record visual graph & layout sidecar
vg_save_bodin_v2_pair :: proc(
	g:                 ^Visual_Graph,
	base_path:         string,
	clean_odin_source: string,
	pan:               [2]f32 = {},
	zoom:              f32 = 1.0,
	wire_style:        int = 0,
) -> (odin_path: string, bodin_path: string, ok: bool) {
	if g == nil || base_path == "" do return "", "", false
	odin_path  = vg_bodin_sibling_odin_path(base_path, context.temp_allocator)
	bodin_path = vg_odin_sibling_bodin_path(base_path, context.temp_allocator)

	{
		context.allocator = context.temp_allocator
		dir := filepath.dir(bodin_path)
		if dir != "" && dir != "." {
			_ = os.make_directory_all(dir)
		}
	}

	if clean_odin_source != "" {
		if os.write_entire_file(odin_path, transmute([]u8)clean_odin_source) != nil {
			return "", "", false
		}
	}
	b2_txt := vg_serialize_bodin_v2(g, pan, zoom, wire_style, context.temp_allocator)
	if os.write_entire_file(bodin_path, transmute([]u8)b2_txt) != nil {
		return "", "", false
	}
	return odin_path, bodin_path, true
}

// Overlays saved node positions & comments from a `.bodin` V2 file onto an AST-lifted graph
// matched by `(kind, title, owner_proc)` so plain `.odin` edits preserve user node placement!
vg_apply_bodin_v2_layout_overlay :: proc(g: ^Visual_Graph, raw_b2: string) -> (pan: [2]f32, zoom: f32, wire_style: int, applied: bool) {
	zoom = 1.0
	if g == nil || !vg_is_bodin_v2_bytes(transmute([]u8)raw_b2) do return {}, 1.0, 0, false

	tmp: Visual_Graph
	defer vg_destroy_graph(&tmp)
	ok: bool
	pan, zoom, wire_style, ok = vg_parse_bodin_v2(&tmp, raw_b2)
	if !ok do return {}, 1.0, 0, false

	used := make([]bool, len(tmp.nodes), context.temp_allocator)
	matched_any := false
	for &gn in g.nodes {
		for tn, ti in tmp.nodes {
			if used[ti] do continue
			if tn.kind == gn.kind && tn.title == gn.title && tn.owner_proc == gn.owner_proc {
				gn.pos = tn.pos
				used[ti] = true
				matched_any = true
				break
			}
		}
	}
	for cm in tmp.comments {
		append(&g.comments, VG_Comment_Box{
			title = _b2_clone_opt(cm.title),
			pos   = cm.pos,
			size  = cm.size,
			color = cm.color,
		})
	}
	return pan, zoom, wire_style, matched_any || len(tmp.comments) > 0
}

// =============================================================================
// Deterministic Sugiyama Layered DAG Auto-Layout (`vg_auto_layout_graph`)
// =============================================================================

@(private = "file")
_vg_estimate_node_size :: proc(n: ^VG_Node) -> [2]f32 {
	if n == nil do return {220, 88}
	if n.kind == .Reroute_Knot do return {42, 34}
	w := max(f32(230.0), f32(len(n.title)) * 8.2 + 96.0)
	if n.kind == .Math_Expr {
		w = max(w, f32(len(n.math_expr)) * 7.8 + 76.0)
	} else if n.kind == .Odin_Function_Node {
		w = max(w, 290.0)
	}
	w = clamp(w, 180.0, 460.0)
	rows := max(len(n.inputs), len(n.outputs))
	h := f32(44.0) + f32(max(rows, 1)) * 24.0
	if n.kind == .Math_Expr {
		h += 38.0
	} else if n.kind == .Odin_Function_Node {
		h += 108.0
	} else if n.kind == .For_Loop || n.kind == .Bind_Input_Action {
		h += 68.0
	}
	return {w, max(h, 84.0)}
}

// Arranges every subgraph in `g` cleanly left-to-right by topological Exec rank,
// aligns pure/data feeder nodes next to their consumers, separates branches/loops
// into clean Y lanes, and guarantees ZERO AABB overlaps between sibling cards.
vg_auto_layout_graph :: proc(g: ^Visual_Graph) {
	if g == nil || len(g.nodes) == 0 do return

	COL_GAP_X :: f32(84.0)
	ROW_GAP_Y :: f32(42.0)

	// Group nodes by `owner_proc` subgraph so each subgraph lays out cleanly independently.
	subgraphs := make([dynamic]string, 0, 4, context.temp_allocator)
	seen_sg := make(map[string]bool, 8, context.temp_allocator)
	for n in g.nodes {
		if !(n.owner_proc in seen_sg) {
			seen_sg[n.owner_proc] = true
			append(&subgraphs, n.owner_proc)
		}
	}

	for sg in subgraphs {
		// Collect indices of nodes in this subgraph
		idx_list := make([dynamic]int, 0, len(g.nodes), context.temp_allocator)
		uid_to_local := make(map[int]int, len(g.nodes), context.temp_allocator)
		for n, ni in g.nodes {
			if n.owner_proc != sg do continue
			uid_to_local[n.uid] = len(idx_list)
			append(&idx_list, ni)
		}
		cnt := len(idx_list)
		if cnt == 0 do continue

		ranks := make([]int, cnt, context.temp_allocator)
		lane_bias := make([]f32, cnt, context.temp_allocator)
		has_rank := make([]bool, cnt, context.temp_allocator)
		sizes := make([][2]f32, cnt, context.temp_allocator)
		for li in 0 ..< cnt {
			sizes[li] = _vg_estimate_node_size(&g.nodes[idx_list[li]])
		}

		// 1. Seed event/entry roots at rank 0
		for li in 0 ..< cnt {
			nd := &g.nodes[idx_list[li]]
			#partial switch nd.kind {
			case .Event_Init, .Event_Tick, .Event_Destroy, .Event_On_Trigger, .Custom_Proc_Entry:
				ranks[li] = 0
				has_rank[li] = true
				lane_bias[li] = f32(li) * 10.0
			}
		}

		// 2. Longest-path relaxation along Exec wires (bounded to avoid cycles)
		for _ in 0 ..< min(cnt + 2, 32) {
			changed := false
			for w in g.wires {
				sl, ok_s := uid_to_local[w.from_uid]
				dl, ok_d := uid_to_local[w.to_uid]
				if !ok_s || !ok_d || sl == dl do continue
				sn := &g.nodes[idx_list[sl]]
				if w.from_pin < 0 || w.from_pin >= len(sn.outputs) do continue
				if sn.outputs[w.from_pin].pin_type != .Exec do continue
				if !has_rank[sl] {
					has_rank[sl] = true
					ranks[sl] = 0
				}
				cand := ranks[sl] + 1
				if !has_rank[dl] || cand > ranks[dl] {
					ranks[dl] = cand
					has_rank[dl] = true
					changed = true
				}
				// Separate branch/loop lanes nicely
				bias_delta := f32(0.0)
				if sn.kind == .Branch_If {
					bias_delta = w.from_pin == 0 ? -1.5 : 1.5
				} else if sn.kind == .For_Loop {
					bias_delta = w.from_pin == 0 ? 1.8 : -0.4
				} else if sn.kind == .Sequence {
					bias_delta = f32(w.from_pin) * 1.4
				}
				lane_bias[dl] = lane_bias[sl] + bias_delta
			}
			if !changed do break
		}

		// 3. Place pure/data feeder nodes to the left of their consumers
		for _ in 0 ..< min(cnt + 2, 16) {
			changed := false
			for w in g.wires {
				sl, ok_s := uid_to_local[w.from_uid]
				dl, ok_d := uid_to_local[w.to_uid]
				if !ok_s || !ok_d || sl == dl do continue
				sn := &g.nodes[idx_list[sl]]
				if w.from_pin < 0 || w.from_pin >= len(sn.outputs) do continue
				if sn.outputs[w.from_pin].pin_type == .Exec do continue
				if has_rank[dl] && !has_rank[sl] {
					ranks[sl] = ranks[dl] - 1
					has_rank[sl] = true
					lane_bias[sl] = lane_bias[dl] + 0.65 + f32(w.to_pin) * 0.25
					changed = true
				} else if has_rank[dl] && has_rank[sl] && ranks[sl] >= ranks[dl] {
					// Keep pure feeders strictly left of consumers when they aren't exec-ranked
					has_exec_in := false
					for ip in sn.inputs do if ip.pin_type == .Exec { has_exec_in = true; break }
					if !has_exec_in {
						ranks[sl] = ranks[dl] - 1
						changed = true
					}
				}
			}
			if !changed do break
		}

		// Normalize minimum rank to 0; unranked standalone helper nodes go cleanly into an extra lower band
		min_rank := 0
		for li in 0 ..< cnt {
			if has_rank[li] && ranks[li] < min_rank do min_rank = ranks[li]
		}
		max_rank := 0
		standalone := make([dynamic]int, 0, 8, context.temp_allocator)
		for li in 0 ..< cnt {
			if has_rank[li] {
				ranks[li] -= min_rank
				if ranks[li] > max_rank do max_rank = ranks[li]
			} else {
				append(&standalone, li)
			}
		}

		// 4. Bucket ranked nodes by column & compute column widths
		col_widths := make([]f32, max_rank + 1, context.temp_allocator)
		for li in 0 ..< cnt {
			if !has_rank[li] do continue
			r := ranks[li]
			if sizes[li].x > col_widths[r] do col_widths[r] = sizes[li].x
		}
		col_x := make([]f32, max_rank + 1, context.temp_allocator)
		cur_x := f32(60.0)
		for r in 0 ..< len(col_widths) {
			col_x[r] = cur_x
			if col_widths[r] > 0 {
				cur_x += col_widths[r] + COL_GAP_X
			}
		}

		// 5. Sort nodes in each column by barycenter `lane_bias` and stack without overlaps
		_Col_Item :: struct { li: int, bias: f32, uid: int }
		max_y_bottom := f32(60.0)
		for r in 0 ..< len(col_widths) {
			col_items := make([dynamic]_Col_Item, 0, 8, context.temp_allocator)
			for li in 0 ..< cnt {
				if has_rank[li] && ranks[li] == r {
					append(&col_items, _Col_Item{li = li, bias = lane_bias[li], uid = g.nodes[idx_list[li]].uid})
				}
			}
			if len(col_items) == 0 do continue
			slice.sort_by(col_items[:], proc(a, b: _Col_Item) -> bool {
				if abs(a.bias - b.bias) > 0.001 do return a.bias < b.bias
				return a.uid < b.uid
			})
			cur_y := f32(60.0)
			for it in col_items {
				nd := &g.nodes[idx_list[it.li]]
				nd.pos = {math.round(col_x[r]), math.round(cur_y)}
				cur_y += sizes[it.li].y + ROW_GAP_Y
				if cur_y > max_y_bottom do max_y_bottom = cur_y
			}
		}

		// 6. Place standalone nodes (e.g. `@(pure)` / `@(node)` library procs) neatly in a row underneath
		if len(standalone) > 0 {
			sx := f32(60.0)
			sy := math.round(max_y_bottom + 48.0)
			row_h := f32(0.0)
			for li, si in standalone {
				nd := &g.nodes[idx_list[li]]
				nd.pos = {math.round(sx), math.round(sy)}
				sx += sizes[li].x + COL_GAP_X
				if sizes[li].y > row_h do row_h = sizes[li].y
				if (si + 1) % 4 == 0 {
					sx = 60.0
					sy += row_h + ROW_GAP_Y
					row_h = 0.0
				}
			}
		}
	}
}

// =============================================================================
// Fault-Tolerant Recursive Plain `.odin` AST Lifter -> `Visual_Graph`
// =============================================================================

VG_Lift_Diagnostic :: struct {
	line:    int,
	col:     int,
	message: string,
}

@(private = "file")
_silent_b2_parse_err :: proc(_pos: tokenizer.Pos, _fmt: string, _args: ..any) {}

@(private = "file")
_odin_type_expr_to_pin :: proc(expr: ^ast.Expr, src: string, g: ^Visual_Graph) -> (pt: hot.Hot_Pin_Type, ck: VG_Container_Kind, custom: string, is_ref: bool) {
	if expr == nil do return .Float, .Single, "", false
	#partial switch e in expr.derived_expr {
	case ^ast.Pointer_Type:
		p2, c2, cu2, _ := _odin_type_expr_to_pin(e.elem, src, g)
		return p2, c2, cu2, true
	case ^ast.Array_Type:
		p2, _, cu2, _ := _odin_type_expr_to_pin(e.elem, src, g)
		if e.len == nil {
			return p2, .Slice, cu2, false
		}
		// Check fixed vector `[2]f32`, `[3]f32`, `[4]f32`
		if bl, ok_l := e.len.derived_expr.(^ast.Basic_Lit); ok_l && p2 == .Float {
			if bl.tok.text == "2" do return .Vec2, .Single, "", false
			if bl.tok.text == "3" do return .Vec3, .Single, "", false
			if bl.tok.text == "4" do return .Vec4, .Single, "", false
		}
		return p2, .Fixed_Array, cu2, false
	case ^ast.Dynamic_Array_Type:
		p2, _, cu2, _ := _odin_type_expr_to_pin(e.elem, src, g)
		return p2, .Dynamic_Array, cu2, false
	case ^ast.Ident:
		switch e.name {
		case "f32":     return .Float, .Single, "", false
		case "f64":     return .F64, .Single, "", false
		case "i32", "int": return .Int, .Single, "", false
		case "i64":     return .Int64, .Single, "", false
		case "u8":      return .U8, .Single, "", false
		case "i8":      return .I8, .Single, "", false
		case "u16":     return .U16, .Single, "", false
		case "i16":     return .I16, .Single, "", false
		case "u32":     return .U32, .Single, "", false
		case "u64":     return .U64, .Single, "", false
		case "bool":    return .Bool, .Single, "", false
		case "string":  return .String, .Single, "string", false
		case "cstring": return .String, .Single, "", false
		case "rawptr":  return .Raw_Ptr, .Single, "", false
		}
		if g != nil && vg_find_enum_decl(g, e.name) != nil {
			return .Enum_U8, .Single, e.name, false
		}
		return .Struct_Val, .Single, e.name, false
	case ^ast.Selector_Expr:
		if e.field != nil {
			switch e.field.name {
			case "Hot_Entity":       return .Entity, .Single, "", false
			case "Hot_Gameplay_Tag": return .Gameplay_Tag, .Single, "", false
			case "Hot_Delegate":     return .Delegate, .Single, "", false
			}
		}
	}
	// Fallback to exact raw source slice
	s_off := clamp(expr.pos.offset, 0, len(src))
	e_off := clamp(expr.end.offset, s_off, len(src))
	raw_t := strings.trim_space(src[s_off:e_off])
	return .Struct_Val, .Single, raw_t, false
}

@(private = "file")
_extract_decl_attr :: proc(attrs: []^ast.Attribute, src: string) -> (is_node, is_pure: bool, event_kind: string) {
	for a in attrs {
		if a == nil do continue
		for el in a.elems {
			if el == nil do continue
			if id, ok_id := el.derived_expr.(^ast.Ident); ok_id {
				if id.name == "node" || id.name == "bp_node" do is_node = true
				if id.name == "pure" do is_pure = true
			} else if fv, ok_fv := el.derived_expr.(^ast.Field_Value); ok_fv {
				if kid, ok_k := fv.field.derived_expr.(^ast.Ident); ok_k && kid.name == "event" {
					if bl, ok_b := fv.value.derived_expr.(^ast.Basic_Lit); ok_b {
						event_kind = strings.trim(bl.tok.text, "\"")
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
	clean := strings.trim(tag_text, "`")
	needle := strings.concatenate({key, ":\""}, context.temp_allocator)
	idx := strings.index(clean, needle)
	if idx < 0 do return "", false
	rest := clean[idx + len(needle):]
	end := strings.index_byte(rest, '"')
	if end < 0 do return "", false
	return rest[:end], true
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
_lift_stmt_list_to_exec_chain :: proc(
	g:             ^Visual_Graph,
	stmts:         []^ast.Stmt,
	src:           string,
	owner_proc:    string,
	state_param:   string,
	prev_uid:      int,
	prev_out_pin:  int,
	depth:         int,
) -> (last_uid: int, last_pin: int) {
	cur_uid := prev_uid
	cur_pin := prev_out_pin
	if depth > 12 do return cur_uid, cur_pin

	for st in stmts {
		if st == nil do continue
		#partial switch s in st.derived_stmt {
		case ^ast.Empty_Stmt:
			continue

		case ^ast.Assign_Stmt:
			// Detect `st.<var> = <expr>` where `<var>` is a Blueprint State variable!
			if len(s.lhs) == 1 && len(s.rhs) == 1 && s.op.kind == .Eq {
				var_nm := ""
				if sel, is_sel := s.lhs[0].derived_expr.(^ast.Selector_Expr); is_sel && sel.field != nil {
					if base_id, is_bid := sel.expr.derived_expr.(^ast.Ident); is_bid && (base_id.name == state_param || base_id.name == "st" || base_id.name == "bp" || base_id.name == "_bp") {
						var_nm = sel.field.name
					}
				} else if id, is_id := s.lhs[0].derived_expr.(^ast.Ident); is_id {
					if vg_find_var_index(g, id.name) >= 0 {
						var_nm = id.name
					}
				}
				if var_nm != "" && vg_find_var_index(g, var_nm) >= 0 {
					set_uid := vg_add_node(g, .Set_Variable, {}, var_nm)
					if sn := vg_find_node(g, set_uid); sn != nil && owner_proc != "" {
						sn.owner_proc = strings.clone(owner_proc)
					}
					append(&g.wires, VG_Wire{from_uid = cur_uid, from_pin = cur_pin, to_uid = set_uid, to_pin = 0})

					rhs_txt := _slice_ast_text(src, s.rhs[0].pos.offset, s.rhs[0].end.offset)
					// Strip `st.` prefix inside math expressions so free vars bind cleanly!
					if state_param != "" {
						pref := strings.concatenate({state_param, "."}, context.temp_allocator)
						rhs_txt, _ = strings.replace_all(rhs_txt, pref, "", context.temp_allocator)
					}
					if fv, ok_f := strconv.parse_f32(rhs_txt); ok_f {
						if sn := vg_find_node(g, set_uid); sn != nil && len(sn.inputs) > 1 {
							sn.inputs[1].default_f32 = fv
						}
					} else if rhs_txt == "true" || rhs_txt == "false" {
						if sn := vg_find_node(g, set_uid); sn != nil && len(sn.inputs) > 1 {
							sn.inputs[1].default_bool = rhs_txt == "true"
						}
					} else {
						// Create inline `Math_Expr` feeding `Set_Variable` pin 1 and auto-wire any matching State vars!
						m_uid := vg_add_node(g, .Math_Expr, {}, rhs_txt)
						if mn := vg_find_node(g, m_uid); mn != nil {
							if owner_proc != "" do mn.owner_proc = strings.clone(owner_proc)
							// Wire any free identifier matching a State variable from `Get_Variable`
							in_names := make([]string, len(mn.inputs), context.temp_allocator)
							for ip, ipi in mn.inputs do in_names[ipi] = strings.clone(ip.name, context.temp_allocator)
							for in_nm, ipi in in_names {
								if vg_find_var_index(g, in_nm) >= 0 {
									g_uid := vg_add_node(g, .Get_Variable, {}, in_nm)
									if gn := vg_find_node(g, g_uid); gn != nil && owner_proc != "" {
										gn.owner_proc = strings.clone(owner_proc)
									}
									append(&g.wires, VG_Wire{from_uid = g_uid, from_pin = 0, to_uid = m_uid, to_pin = ipi})
								}
							}
						}
						append(&g.wires, VG_Wire{from_uid = m_uid, from_pin = 0, to_uid = set_uid, to_pin = 1})
					}
					cur_uid = set_uid
					cur_pin = 0
					continue
				}
			}

		case ^ast.If_Stmt:
			if s.init == nil {
				br_uid := vg_add_node(g, .Branch_If, {})
				if bn := vg_find_node(g, br_uid); bn != nil && owner_proc != "" {
					bn.owner_proc = strings.clone(owner_proc)
				}
				append(&g.wires, VG_Wire{from_uid = cur_uid, from_pin = cur_pin, to_uid = br_uid, to_pin = 0})
				if s.cond != nil {
					cond_txt := _slice_ast_text(src, s.cond.pos.offset, s.cond.end.offset)
					if state_param != "" {
						pref := strings.concatenate({state_param, "."}, context.temp_allocator)
						cond_txt, _ = strings.replace_all(cond_txt, pref, "", context.temp_allocator)
					}
					m_uid := vg_add_node(g, .Math_Expr, {}, cond_txt)
					if mn := vg_find_node(g, m_uid); mn != nil {
						if owner_proc != "" do mn.owner_proc = strings.clone(owner_proc)
						in_names := make([]string, len(mn.inputs), context.temp_allocator)
						for ip, ipi in mn.inputs do in_names[ipi] = strings.clone(ip.name, context.temp_allocator)
						for in_nm, ipi in in_names {
							if vg_find_var_index(g, in_nm) >= 0 {
								g_uid := vg_add_node(g, .Get_Variable, {}, in_nm)
								if gn := vg_find_node(g, g_uid); gn != nil && owner_proc != "" {
									gn.owner_proc = strings.clone(owner_proc)
								}
								append(&g.wires, VG_Wire{from_uid = g_uid, from_pin = 0, to_uid = m_uid, to_pin = ipi})
							}
						}
					}
					append(&g.wires, VG_Wire{from_uid = m_uid, from_pin = 0, to_uid = br_uid, to_pin = 1})
				}
				if blk, ok_b := s.body.derived_stmt.(^ast.Block_Stmt); ok_b {
					_, _ = _lift_stmt_list_to_exec_chain(g, blk.stmts, src, owner_proc, state_param, br_uid, 0, depth + 1)
				}
				if s.else_stmt != nil {
					if eblk, ok_eb := s.else_stmt.derived_stmt.(^ast.Block_Stmt); ok_eb {
						_, _ = _lift_stmt_list_to_exec_chain(g, eblk.stmts, src, owner_proc, state_param, br_uid, 1, depth + 1)
					}
				}
				cur_uid = br_uid
				cur_pin = 0
				continue
			}

		case ^ast.Range_Stmt:
			if bin, ok_b := s.expr.derived_expr.(^ast.Binary_Expr); ok_b && (bin.op.kind == .Range_Full || bin.op.kind == .Range_Half) {
				l_uid := vg_add_node(g, .For_Loop, {})
				if ln := vg_find_node(g, l_uid); ln != nil {
					if owner_proc != "" do ln.owner_proc = strings.clone(owner_proc)
					ln.for_mode = bin.op.kind == .Range_Half ? .Range_Half_Open : .Range_Inclusive
					lo_s := _slice_ast_text(src, bin.left.pos.offset, bin.left.end.offset)
					hi_s := _slice_ast_text(src, bin.right.pos.offset, bin.right.end.offset)
					if lo_v, ok_lo := strconv.parse_int(lo_s); ok_lo && len(ln.inputs) > 1 do ln.inputs[1].default_int = i32(lo_v)
					if hi_v, ok_hi := strconv.parse_int(hi_s); ok_hi && len(ln.inputs) > 2 do ln.inputs[2].default_int = i32(hi_v)
				}
				append(&g.wires, VG_Wire{from_uid = cur_uid, from_pin = cur_pin, to_uid = l_uid, to_pin = 0})
				if blk, ok_blk := s.body.derived_stmt.(^ast.Block_Stmt); ok_blk {
					_, _ = _lift_stmt_list_to_exec_chain(g, blk.stmts, src, owner_proc, state_param, l_uid, 0, depth + 1)
				}
				cur_uid = l_uid
				cur_pin = 2 // Continue after loop via `Completed` pin
				continue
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

MAX_ODIN_PARSE_NESTING_DEPTH :: 128

@(private = "file")
_silent_b2_tok_err :: proc(_pos: tokenizer.Pos, _fmt: string, _args: ..any) {}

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
	tokenizer.init(&tok, src, "buffer.odin", _silent_b2_tok_err)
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
odin_exceeds_parse_nesting_depth :: proc(src: string, max_depth := MAX_ODIN_PARSE_NESTING_DEPTH) -> (exceeded: bool, line: int, col: int) {
	depth := 0
	cur_line := 1
	line_start := 0
	i := 0
	n := len(src)
	in_line_comment := false
	block_comment_depth := 0
	in_str: u8 = 0

	for i < n {
		b := src[i]
		if b == '\n' {
			cur_line += 1
			line_start = i + 1
			in_line_comment = false
			i += 1
			continue
		}
		if in_line_comment {
			i += 1
			continue
		}
		if block_comment_depth > 0 {
			if b == '/' && i + 1 < n && src[i + 1] == '*' {
				block_comment_depth += 1
				i += 2
				continue
			}
			if b == '*' && i + 1 < n && src[i + 1] == '/' {
				block_comment_depth -= 1
				i += 2
				continue
			}
			i += 1
			continue
		}
		if in_str != 0 {
			if in_str == '`' {
				if b == '`' do in_str = 0
			} else {
				if b == '\\' {
					i += 2
					continue
				}
				if b == in_str do in_str = 0
			}
			i += 1
			continue
		}

		if b == '/' && i + 1 < n {
			if src[i + 1] == '/' {
				in_line_comment = true
				i += 2
				continue
			}
			if src[i + 1] == '*' {
				block_comment_depth = 1
				i += 2
				continue
			}
		}
		if b == '"' || b == '\'' || b == '`' {
			in_str = b
			i += 1
			continue
		}

		switch b {
		case '(', '[', '{':
			depth += 1
			if depth > max_depth {
				return true, cur_line, i - line_start + 1
			}
		case ')', ']', '}':
			if depth > 0 do depth -= 1
		}
		i += 1
	}
	return false, 0, 0
}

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

	// Pass 1: Lift all `enum` and `struct` declarations (`State` -> Blueprint Variables, others -> Structs)
	for decl in f.decls {
		if decl == nil do continue
		vd, is_vd := decl.derived_stmt.(^ast.Value_Decl)
		if !is_vd || len(vd.names) == 0 || len(vd.values) == 0 do continue
		id, is_id := vd.names[0].derived_expr.(^ast.Ident)
		if !is_id do continue

		if et, is_enum := vd.values[0].derived_expr.(^ast.Enum_Type); is_enum {
			ed := VG_Enum_Decl{
				name          = strings.clone(id.name),
				code_authored = true,
				source_line   = max(id.pos.line - line_off, 1),
			}
			for f_expr in et.fields {
				if fid, ok_f := f_expr.derived_expr.(^ast.Ident); ok_f {
					append(&ed.variants, strings.clone(fid.name))
				} else if fv, ok_fv := f_expr.derived_expr.(^ast.Field_Value); ok_fv {
					if fid2, ok_f2 := fv.field.derived_expr.(^ast.Ident); ok_f2 {
						append(&ed.variants, strings.clone(fid2.name))
					}
				}
			}
			append(&tmp_g.enums, ed)
		} else if st, is_st := vd.values[0].derived_expr.(^ast.Struct_Type); is_st {
			is_state_struct := id.name == "State" || strings.has_suffix(id.name, "_Blueprint_State") || strings.has_suffix(id.name, "_State")
			if is_state_struct {
				if st.fields != nil {
					for fld in st.fields.list {
						if fld == nil do continue
						pt, ck, cust, _ := _odin_type_expr_to_pin(fld.type, parse_src, &tmp_g)
						tag_str := fld.tag.text
						is_hidden := strings.contains(tag_str, "hide")
						def_s, has_def := _extract_struct_tag_value(tag_str, "default")
						for nm in fld.names {
							nid, ok_n := nm.derived_expr.(^ast.Ident)
							if !ok_n || nid.name == "_reserved" do continue
							v := VG_Var_Decl{
								name              = strings.clone(nid.name),
								pin_type          = pt,
								container_kind    = ck,
								is_array          = ck != .Single,
								custom_type_name  = _b2_clone_opt(cust),
								instance_editable = !is_hidden,
							}
							if has_def {
								#partial switch pt {
								case .Float:  v.default_f32, _ = strconv.parse_f32(def_s)
								case .Int:    iv, _ := strconv.parse_int(def_s); v.default_int = i32(iv)
								case .Bool:   v.default_bool = def_s == "true"
								case .String: v.default_str = strings.clone(def_s)
								case .Vec3:   v.default_vec3 = _b2_parse_vec3(def_s)
								}
							}
							append(&tmp_g.variables, v)
						}
					}
				}
			} else {
				sd := VG_Struct_Decl{
					name          = strings.clone(id.name),
					code_authored = true,
					source_line   = max(id.pos.line - line_off, 1),
				}
				if st.fields != nil {
					for fld in st.fields.list {
						if fld == nil do continue
						pt, _, cust, _ := _odin_type_expr_to_pin(fld.type, parse_src, &tmp_g)
						for nm in fld.names {
							nid, ok_n := nm.derived_expr.(^ast.Ident)
							if !ok_n do continue
							append(&sd.fields, VG_Struct_Field{
								name        = strings.clone(nid.name),
								pin_type    = pt,
								custom_type = _b2_clone_opt(cust),
							})
						}
					}
				}
				append(&tmp_g.structs, sd)
			}
		}
	}

	// Pass 2: Lift all `proc` declarations (events -> exec chains; helpers -> `@(node)` / `@(pure)` cards)
	for decl in f.decls {
		if decl == nil do continue
		vd, is_vd := decl.derived_stmt.(^ast.Value_Decl)
		if !is_vd || len(vd.names) == 0 || len(vd.values) == 0 do continue
		id, is_id := vd.names[0].derived_expr.(^ast.Ident)
		if !is_id do continue
		pl, is_pl := vd.values[0].derived_expr.(^ast.Proc_Lit)
		if !is_pl || pl.type == nil do continue

		_, is_pure_attr, event_kind := _extract_decl_attr(vd.attributes[:], parse_src)

		// Detect lifecycle events by attribute or conventional name (`on_init`, `on_tick`, `on_destroy`, `on_trigger`)
		if event_kind == "" {
			switch id.name {
			case "on_init":    event_kind = "init"
			case "on_tick":    event_kind = "tick"
			case "on_destroy": event_kind = "destroy"
			case "on_trigger": event_kind = "trigger"
			}
		}

		// Find state parameter name (e.g. `st: ^State`)
		state_param := ""
		if pl.type.params != nil {
			for pf in pl.type.params.list {
				if pf == nil do continue
				_, _, cust, is_ref := _odin_type_expr_to_pin(pf.type, parse_src, &tmp_g)
				if is_ref && (cust == "State" || strings.has_suffix(cust, "_Blueprint_State") || strings.has_suffix(cust, "_State")) && len(pf.names) > 0 {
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
			switch event_kind {
			case "init":    ev_kind = .Event_Init
			case "tick":    ev_kind = .Event_Tick
			case "destroy": ev_kind = .Event_Destroy
			case "trigger": ev_kind = .Event_On_Trigger
			case:
				ev_kind = .Custom_Proc_Entry
				ev_out_pin = 1
				owner_sg = id.name
			}
			ev_uid := vg_add_node(&tmp_g, ev_kind, {}, ev_kind == .Custom_Proc_Entry ? id.name : "")
			if pl.body != nil {
				if blk, ok_b := pl.body.derived_stmt.(^ast.Block_Stmt); ok_b {
					_, _ = _lift_stmt_list_to_exec_chain(&tmp_g, blk.stmts, parse_src, owner_sg, state_param, ev_uid, ev_out_pin, 0)
				}
			}
			continue
		}

		// Regular proc / `@(node)` / `@(pure)` -> lift as editable `Odin_Function_Node`!
		fn_uid := vg_add_node(&tmp_g, .Odin_Function_Node, {}, id.name)
		if fn := vg_find_node(&tmp_g, fn_uid); fn != nil {
			for &p_in  in fn.inputs  do _vg_destroy_pin_strings(&p_in)
			for &p_out in fn.outputs do _vg_destroy_pin_strings(&p_out)
			clear(&fn.inputs)
			clear(&fn.outputs)

			if !is_pure_attr {
				append(&fn.inputs,  VG_Pin_Def{name = strings.clone("Exec"), pin_type = .Exec})
				append(&fn.outputs, VG_Pin_Def{name = strings.clone("Exec"), pin_type = .Exec})
			}

			if pl.type.params != nil {
				for pf in pl.type.params.list {
					if pf == nil do continue
					pt, ck, cust, is_ref := _odin_type_expr_to_pin(pf.type, parse_src, &tmp_g)
					// Skip implicit `st: ^State` / `api` / `self` plumbing params
					if is_ref && (cust == "State" || strings.has_suffix(cust, "_Blueprint_State") || strings.has_suffix(cust, "_State")) do continue
					for nm in pf.names {
						pid, ok_p := nm.derived_expr.(^ast.Ident)
						if !ok_p do continue
						if pid.name == "api" || pid.name == "self" || pid.name == "bp" do continue
						append(&fn.inputs, VG_Pin_Def{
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
			if pl.type.results != nil {
				res_idx := 0
				for rf in pl.type.results.list {
					if rf == nil do continue
					pt, ck, cust, _ := _odin_type_expr_to_pin(rf.type, parse_src, &tmp_g)
					if len(rf.names) > 0 {
						for nm in rf.names {
							rid, ok_r := nm.derived_expr.(^ast.Ident)
							rname := ok_r ? rid.name : fmt.tprintf("out_%d", res_idx)
							append(&fn.outputs, VG_Pin_Def{
								name             = strings.clone(rname),
								pin_type         = pt,
								container_kind   = ck,
								is_array         = ck != .Single,
								custom_type_name = _b2_clone_opt(cust),
							})
							res_idx += 1
						}
					} else {
						rname := res_idx == 0 ? "result" : fmt.tprintf("out_%d", res_idx)
						append(&fn.outputs, VG_Pin_Def{
							name             = strings.clone(rname),
							pin_type         = pt,
							container_kind   = ck,
							is_array         = ck != .Single,
							custom_type_name = _b2_clone_opt(cust),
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
					body_txt = strings.trim_space(parse_src[inner_s:inner_e])
				}
			}
			if fn.odin_body != "" do delete(fn.odin_body)
			fn.odin_body = strings.clone(body_txt)
			fn.is_pure = is_pure_attr
		}
	}

	lifted_anything := len(tmp_g.structs) > 0 || len(tmp_g.enums) > 0 || len(tmp_g.variables) > 0 || len(tmp_g.nodes) > 0
	if len(diag_list) > 0 && !lifted_anything {
		// Unliftable broken source (e.g. partial `Value_Decl` with parse errors): preserve caller's graph!
		vg_destroy_graph(&tmp_g)
		return diag_list[:], false
	}

	vg_destroy_graph(g)
	g^ = tmp_g
	// Always run Sugiyama Auto-Layout so lifted plain `.odin` nodes never overlap!
	vg_auto_layout_graph(g)
	return diag_list[:], true
}

// =============================================================================
// Non-Destructive AST Byte-Span Patcher (Preserves Comments & Untouched Code!)
// =============================================================================

// Replaces ONLY the named top-level `struct` / `enum` / `proc` declaration (including any
// leading `@(...)` attributes) inside `existing_odin`, leaving all comments, imports, and
// untouched procs byte-for-byte intact. Appends cleanly at the bottom if not found.
vg_patch_odin_decl_non_destructive :: proc(
	existing_odin:    string,
	decl_name:        string,
	replacement_decl: string,
	allocator := context.temp_allocator,
) -> (patched: string, found_and_replaced: bool) {
	if strings.trim_space(existing_odin) == "" {
		return strings.clone(replacement_decl, allocator), false
	}

	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	a_alloc := mem.dynamic_arena_allocator(&arena)

	safe_src, depth_ok := odin_prepare_src_for_safe_parse(existing_odin, "patch.odin", a_alloc, _silent_b2_parse_err)
	if !depth_ok {
		base := strings.trim_right_space(existing_odin)
		rep  := strings.trim_space(replacement_decl)
		return strings.concatenate({base, "\n\n", rep, "\n"}, allocator), false
	}

	f := ast.File{src = safe_src, fullpath = "patch.odin"}
	p := parser.Parser{err = _silent_b2_parse_err, warn = _silent_b2_parse_err, flags = {.Optional_Semicolons}}

	prev_a := context.allocator
	context.allocator = a_alloc
	_ = parser.parse_file(&p, &f)
	context.allocator = prev_a

	for decl in f.decls {
		if decl == nil do continue
		vd, is_vd := decl.derived_stmt.(^ast.Value_Decl)
		if !is_vd || len(vd.names) == 0 do continue
		id, is_id := vd.names[0].derived_expr.(^ast.Ident)
		if !is_id || id.name != decl_name do continue

		start_off := vd.pos.offset
		for a in vd.attributes {
			if a != nil && a.pos.offset < start_off {
				start_off = a.pos.offset
			}
		}
		end_off := vd.end.offset
		start_off = clamp(start_off, 0, len(existing_odin))
		end_off   = clamp(end_off, start_off, len(existing_odin))

		rep := strings.trim_space(replacement_decl)
		return strings.concatenate({existing_odin[:start_off], rep, existing_odin[end_off:]}, allocator), true
	}

	// Not found -> append cleanly at the bottom without disturbing anything above
	base := strings.trim_right_space(existing_odin)
	rep  := strings.trim_space(replacement_decl)
	return strings.concatenate({base, "\n\n", rep, "\n"}, allocator), false
}
