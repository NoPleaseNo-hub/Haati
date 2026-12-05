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

import "base:runtime"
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
import "haati:engine/core"
import hot "hot_api"

BODIN_V2_HEADER  :: "bodin 2"
BODIN_V3_MAGIC   :: "HTBDN003"
BODIN_V3_VERSION :: u16(3)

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

vg_is_bodin_v3_bytes :: proc(data: []u8) -> bool {
	return len(data) >= 24 && string(data[:8]) == BODIN_V3_MAGIC
}

vg_is_bodin_v2_bytes :: proc(data: []u8) -> bool {
	if len(data) < len(BODIN_V2_HEADER) do return false
	if vg_is_bodin_v3_bytes(data) do return false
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

vg_is_bodin_sidecar_bytes :: proc(data: []u8) -> bool {
	return vg_is_bodin_v3_bytes(data) || vg_is_bodin_v2_bytes(data)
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
			fmt.sbprintf(&b, " %.5f %d %d %d %v %d %d\n", f.default_f32, f.default_int, f.default_bool ? 1 : 0, f.is_hidden ? 1 : 0, f.container_kind, f.fixed_len, f.is_odin_string ? 1 : 0)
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
		if n.call_import_path != "" || n.call_import_alias != "" {
			fmt.sbprintf(&b, "call_imp %d ", n.uid)
			_b2_write_quoted(&b, n.call_import_alias)
			strings.write_byte(&b, ' ')
			_b2_write_quoted(&b, n.call_import_path)
			strings.write_byte(&b, '\n')
		}
		for ip, ipi in n.inputs {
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
			if ip.enum_variants != "" {
				fmt.sbprintf(&b, "pin_enum %d %d ", n.uid, ipi)
				_b2_write_quoted(&b, ip.enum_variants)
				strings.write_byte(&b, '\n')
			}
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
	if vg_is_bodin_v3_bytes(transmute([]u8)raw) {
		return vg_parse_bodin_v3(g, transmute([]u8)raw)
	}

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
					if len(toks) >= 10 {
						if ck, ok_c := reflect.enum_from_name(VG_Container_Kind, toks[9]); ok_c {
							f.container_kind = ck
						}
					}
					if len(toks) >= 11 {
						if flv, ok_f := strconv.parse_int(toks[10]); ok_f {
							f.fixed_len = i32(flv)
						}
					}
					if len(toks) >= 12 do f.is_odin_string = toks[11] == "1"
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

		case "call_imp":
			if len(toks) >= 4 {
				uid, _ := strconv.parse_int(toks[1])
				if nd := vg_find_node(g, uid); nd != nil {
					if nd.call_import_alias != "" do delete(nd.call_import_alias)
					if nd.call_import_path != ""  do delete(nd.call_import_path)
					nd.call_import_alias = _b2_clone_opt(toks[2])
					nd.call_import_path  = _b2_clone_opt(toks[3])
				}
			}

		case "pin_enum":
			if len(toks) >= 4 {
				uid, _ := strconv.parse_int(toks[1])
				pidx, _ := strconv.parse_int(toks[2])
				if nd := vg_find_node(g, uid); nd != nil && pidx >= 0 && pidx < len(nd.inputs) {
					if nd.inputs[pidx].enum_variants != "" do delete(nd.inputs[pidx].enum_variants)
					nd.inputs[pidx].enum_variants = _b2_clone_opt(toks[3])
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

// =============================================================================
// `.bodin` V3 Compact Bitmask Binary Codec (`HTBDN003`, FNV-1a64 Verified)
// =============================================================================
// Deduplicated UTF-8 string pool + unsigned LEB128 varints + per-record presence
// bitmasks so default/zero fields take 0 bytes (~3-5x smaller than V2 text,
// instant single-pass CPU decode, and bit-flip tampering detected via FNV-1a64).

@(private = "file")
_b3_fnv1a64 :: proc(data: []u8) -> u64 {
	h: u64 = 14695981039346656037
	for b in data {
		h ~= u64(b)
		h *= 1099511628211
	}
	return h
}

@(private = "file")
_b3_w_u8 :: #force_inline proc(buf: ^[dynamic]u8, v: u8) {
	append(buf, v)
}

@(private = "file")
_b3_w_u16 :: #force_inline proc(buf: ^[dynamic]u8, v: u16) {
	append(buf, u8(v), u8(v >> 8))
}

@(private = "file")
_b3_w_u32 :: #force_inline proc(buf: ^[dynamic]u8, v: u32) {
	append(buf, u8(v), u8(v >> 8), u8(v >> 16), u8(v >> 24))
}

@(private = "file")
_b3_w_u64 :: #force_inline proc(buf: ^[dynamic]u8, v: u64) {
	append(buf, u8(v), u8(v >> 8), u8(v >> 16), u8(v >> 24), u8(v >> 32), u8(v >> 40), u8(v >> 48), u8(v >> 56))
}

@(private = "file")
_b3_w_f32 :: #force_inline proc(buf: ^[dynamic]u8, v: f32) {
	_b3_w_u32(buf, transmute(u32)v)
}

@(private = "file")
_b3_w_f64 :: #force_inline proc(buf: ^[dynamic]u8, v: f64) {
	_b3_w_u64(buf, transmute(u64)v)
}

@(private = "file")
_b3_w_uvar :: proc(buf: ^[dynamic]u8, v_in: u64) {
	v := v_in
	for {
		b := u8(v & 0x7f)
		v >>= 7
		if v != 0 {
			append(buf, b | 0x80)
		} else {
			append(buf, b)
			break
		}
	}
}

@(private = "file")
_b3_w_svar :: #force_inline proc(buf: ^[dynamic]u8, v: i64) {
	u := transmute(u64)((v << 1) ~ (v >> 63))
	_b3_w_uvar(buf, u)
}

@(private = "file")
_b3_Str_Pool :: struct {
	strs: [dynamic]string,
	map_: map[string]u32,
}

@(private = "file")
_b3_intern :: proc(p: ^_b3_Str_Pool, s: string) -> u32 {
	if s == "" do return 0
	if idx, ok := p.map_[s]; ok do return idx
	append(&p.strs, s)
	idx := u32(len(p.strs))
	p.map_[s] = idx
	return idx
}

@(private = "file")
_B3_Reader :: struct {
	buf:  []u8,
	pos:  int,
	strs: []string,
}

@(private = "file")
_b3_r_u8 :: #force_inline proc(r: ^_B3_Reader) -> (u8, bool) {
	if r.pos >= len(r.buf) do return 0, false
	v := r.buf[r.pos]
	r.pos += 1
	return v, true
}

@(private = "file")
_b3_r_u16 :: #force_inline proc(r: ^_B3_Reader) -> (u16, bool) {
	if r.pos + 2 > len(r.buf) do return 0, false
	v := u16(r.buf[r.pos]) | (u16(r.buf[r.pos + 1]) << 8)
	r.pos += 2
	return v, true
}

@(private = "file")
_b3_r_u32 :: #force_inline proc(r: ^_B3_Reader) -> (u32, bool) {
	if r.pos + 4 > len(r.buf) do return 0, false
	p := r.pos
	v := u32(r.buf[p]) | (u32(r.buf[p + 1]) << 8) | (u32(r.buf[p + 2]) << 16) | (u32(r.buf[p + 3]) << 24)
	r.pos += 4
	return v, true
}

@(private = "file")
_b3_r_u64 :: #force_inline proc(r: ^_B3_Reader) -> (u64, bool) {
	if r.pos + 8 > len(r.buf) do return 0, false
	p := r.pos
	v := u64(r.buf[p]) | (u64(r.buf[p + 1]) << 8) | (u64(r.buf[p + 2]) << 16) | (u64(r.buf[p + 3]) << 24) |
	     (u64(r.buf[p + 4]) << 32) | (u64(r.buf[p + 5]) << 40) | (u64(r.buf[p + 6]) << 48) | (u64(r.buf[p + 7]) << 56)
	r.pos += 8
	return v, true
}

@(private = "file")
_b3_r_f32 :: #force_inline proc(r: ^_B3_Reader) -> (f32, bool) {
	v, ok := _b3_r_u32(r)
	return transmute(f32)v, ok
}

@(private = "file")
_b3_r_f64 :: #force_inline proc(r: ^_B3_Reader) -> (f64, bool) {
	v, ok := _b3_r_u64(r)
	return transmute(f64)v, ok
}

@(private = "file")
_b3_r_uvar :: proc(r: ^_B3_Reader) -> (u64, bool) {
	res: u64 = 0
	shift: u32 = 0
	for _ in 0 ..< 10 {
		b, ok := _b3_r_u8(r)
		if !ok do return 0, false
		res |= u64(b & 0x7f) << shift
		if (b & 0x80) == 0 do return res, true
		shift += 7
	}
	return 0, false
}

@(private = "file")
_b3_r_svar :: #force_inline proc(r: ^_B3_Reader) -> (i64, bool) {
	u, ok := _b3_r_uvar(r)
	if !ok do return 0, false
	return transmute(i64)((u >> 1) ~ -(u & 1)), true
}

@(private = "file")
_b3_r_str :: proc(r: ^_B3_Reader, alloc := context.allocator) -> (string, bool) {
	idx, ok := _b3_r_uvar(r)
	if !ok do return "", false
	if idx == 0 do return "", true
	if int(idx) > len(r.strs) do return "", false
	return strings.clone(r.strs[int(idx) - 1], alloc), true
}

@(private = "file")
_b3_w_pin :: proc(buf: ^[dynamic]u8, pool: ^_b3_Str_Pool, p: VG_Pin_Def) {
	_b3_w_uvar(buf, u64(_b3_intern(pool, p.name)))
	_b3_w_u8(buf, u8(p.pin_type))
	pck := vg_pin_container_kind(p)
	packed: u8 = (u8(p.pass_mode) & 0x3) | ((u8(pck) & 0x7) << 2)
	if p.is_addressable do packed |= 1 << 5
	if p.split_expanded do packed |= 1 << 6
	if p.default_bool   do packed |= 1 << 7
	_b3_w_u8(buf, packed)

	pm: u16 = 0
	if p.custom_type_name  != ""           do pm |= 1 << 0
	if p.enum_variants     != ""           do pm |= 1 << 1
	if p.default_f32       != 0            do pm |= 1 << 2
	if p.default_int       != 0            do pm |= 1 << 3
	if p.default_i64       != 0            do pm |= 1 << 4
	if p.default_u64       != 0            do pm |= 1 << 5
	if p.default_f64       != 0            do pm |= 1 << 6
	if p.default_vec2      != ([2]f32{})   do pm |= 1 << 7
	if p.default_vec3      != ([3]f32{})   do pm |= 1 << 8
	if p.default_vec4      != ([4]f32{})   do pm |= 1 << 9
	if p.default_str       != ""           do pm |= 1 << 10
	if p.split_parent_name != ""           do pm |= 1 << 11
	if p.split_field_name  != ""           do pm |= 1 << 12
	_b3_w_u16(buf, pm)

	if (pm & (1 << 0))  != 0 do _b3_w_uvar(buf, u64(_b3_intern(pool, p.custom_type_name)))
	if (pm & (1 << 1))  != 0 do _b3_w_uvar(buf, u64(_b3_intern(pool, p.enum_variants)))
	if (pm & (1 << 2))  != 0 do _b3_w_f32(buf, p.default_f32)
	if (pm & (1 << 3))  != 0 do _b3_w_svar(buf, i64(p.default_int))
	if (pm & (1 << 4))  != 0 do _b3_w_svar(buf, p.default_i64)
	if (pm & (1 << 5))  != 0 do _b3_w_uvar(buf, p.default_u64)
	if (pm & (1 << 6))  != 0 do _b3_w_f64(buf, p.default_f64)
	if (pm & (1 << 7))  != 0 { _b3_w_f32(buf, p.default_vec2.x); _b3_w_f32(buf, p.default_vec2.y) }
	if (pm & (1 << 8))  != 0 { _b3_w_f32(buf, p.default_vec3.x); _b3_w_f32(buf, p.default_vec3.y); _b3_w_f32(buf, p.default_vec3.z) }
	if (pm & (1 << 9))  != 0 { _b3_w_f32(buf, p.default_vec4.x); _b3_w_f32(buf, p.default_vec4.y); _b3_w_f32(buf, p.default_vec4.z); _b3_w_f32(buf, p.default_vec4.w) }
	if (pm & (1 << 10)) != 0 do _b3_w_uvar(buf, u64(_b3_intern(pool, p.default_str)))
	if (pm & (1 << 11)) != 0 do _b3_w_uvar(buf, u64(_b3_intern(pool, p.split_parent_name)))
	if (pm & (1 << 12)) != 0 do _b3_w_uvar(buf, u64(_b3_intern(pool, p.split_field_name)))
}

@(private = "file")
_b3_r_pin :: proc(r: ^_B3_Reader) -> (p: VG_Pin_Def, ok: bool) {
	if p.name, ok = _b3_r_str(r); !ok do return {}, false
	pt_u8, ok_pt := _b3_r_u8(r)
	packed, ok_pk := _b3_r_u8(r)
	pm, ok_pm := _b3_r_u16(r)
	if !ok_pt || !ok_pk || !ok_pm do return {}, false

	p.pin_type       = hot.Hot_Pin_Type(pt_u8)
	p.pass_mode      = hot.Hot_Pass_Mode(packed & 0x3)
	p.container_kind = VG_Container_Kind((packed >> 2) & 0x7)
	p.is_array       = p.container_kind != .Single
	p.is_addressable = (packed & (1 << 5)) != 0
	p.split_expanded = (packed & (1 << 6)) != 0
	p.default_bool   = (packed & (1 << 7)) != 0

	if (pm & (1 << 0))  != 0 { if p.custom_type_name, ok = _b3_r_str(r); !ok do return {}, false }
	if (pm & (1 << 1))  != 0 { if p.enum_variants, ok = _b3_r_str(r); !ok do return {}, false }
	if (pm & (1 << 2))  != 0 { if p.default_f32, ok = _b3_r_f32(r); !ok do return {}, false }
	if (pm & (1 << 3))  != 0 { iv: i64; if iv, ok = _b3_r_svar(r); !ok do return {}, false; p.default_int = i32(iv) }
	if (pm & (1 << 4))  != 0 { if p.default_i64, ok = _b3_r_svar(r); !ok do return {}, false }
	if (pm & (1 << 5))  != 0 { if p.default_u64, ok = _b3_r_uvar(r); !ok do return {}, false }
	if (pm & (1 << 6))  != 0 { if p.default_f64, ok = _b3_r_f64(r); !ok do return {}, false }
	if (pm & (1 << 7))  != 0 {
		for c in 0 ..< 2 { if p.default_vec2[c], ok = _b3_r_f32(r); !ok do return {}, false }
	}
	if (pm & (1 << 8))  != 0 {
		for c in 0 ..< 3 { if p.default_vec3[c], ok = _b3_r_f32(r); !ok do return {}, false }
	}
	if (pm & (1 << 9))  != 0 {
		for c in 0 ..< 4 { if p.default_vec4[c], ok = _b3_r_f32(r); !ok do return {}, false }
	}
	if (pm & (1 << 10)) != 0 { if p.default_str, ok = _b3_r_str(r); !ok do return {}, false }
	if (pm & (1 << 11)) != 0 { if p.split_parent_name, ok = _b3_r_str(r); !ok do return {}, false }
	if (pm & (1 << 12)) != 0 { if p.split_field_name, ok = _b3_r_str(r); !ok do return {}, false }
	return p, true
}

vg_serialize_bodin_v3 :: proc(
	g:          ^Visual_Graph,
	pan:        [2]f32 = {},
	zoom:       f32 = 1.0,
	wire_style: int = 0,
	allocator := context.allocator,
) -> []u8 {
	pool := _b3_Str_Pool{
		strs = make([dynamic]string, 0, 64, context.temp_allocator),
		map_ = make(map[string]u32, 64, context.temp_allocator),
	}
	body := make([dynamic]u8, 0, 1024, context.temp_allocator)

	sec_mask: u16 = 1 << 0 // view always present
	if g != nil {
		if len(g.using_spaces) > 0 do sec_mask |= 1 << 1
		if len(g.delegates)    > 0 do sec_mask |= 1 << 2
		if len(g.enums)        > 0 do sec_mask |= 1 << 3
		if len(g.structs)      > 0 do sec_mask |= 1 << 4
		if len(g.variables)    > 0 do sec_mask |= 1 << 5
		if len(g.nodes)        > 0 do sec_mask |= 1 << 6
		if len(g.wires)        > 0 do sec_mask |= 1 << 7
		if len(g.comments)     > 0 do sec_mask |= 1 << 8

		_b3_w_uvar(&body, u64(_b3_intern(&pool, g.name)))
		_b3_w_u8(&body, u8(g.domain))
		_b3_w_uvar(&body, u64(max(g.next_uid, 0)))
		_b3_w_uvar(&body, u64(_b3_intern(&pool, g.package_target)))
	} else {
		_b3_w_uvar(&body, 0)
		_b3_w_u8(&body, 0)
		_b3_w_uvar(&body, 0)
		_b3_w_uvar(&body, 0)
	}

	// Section 0: View
	_b3_w_f32(&body, pan.x)
	_b3_w_f32(&body, pan.y)
	_b3_w_f32(&body, zoom > 0.05 ? zoom : 1.0)
	_b3_w_u8(&body, u8(clamp(wire_style, 0, 255)))

	if g != nil {
		if (sec_mask & (1 << 1)) != 0 {
			_b3_w_uvar(&body, u64(len(g.using_spaces)))
			for sp in g.using_spaces do _b3_w_uvar(&body, u64(_b3_intern(&pool, sp)))
		}
		if (sec_mask & (1 << 2)) != 0 {
			_b3_w_uvar(&body, u64(len(g.delegates)))
			for dl in g.delegates do _b3_w_uvar(&body, u64(_b3_intern(&pool, dl)))
		}
		if (sec_mask & (1 << 3)) != 0 {
			_b3_w_uvar(&body, u64(len(g.enums)))
			for ed in g.enums {
				_b3_w_uvar(&body, u64(_b3_intern(&pool, ed.name)))
				_b3_w_u8(&body, ed.has_bitset ? 1 : 0)
				_b3_w_uvar(&body, u64(_b3_intern(&pool, ed.bitset_name)))
				_b3_w_uvar(&body, u64(len(ed.variants)))
				for vr in ed.variants do _b3_w_uvar(&body, u64(_b3_intern(&pool, vr)))
			}
		}
		if (sec_mask & (1 << 4)) != 0 {
			_b3_w_uvar(&body, u64(len(g.structs)))
			for sd in g.structs {
				_b3_w_uvar(&body, u64(_b3_intern(&pool, sd.name)))
				_b3_w_uvar(&body, u64(_b3_intern(&pool, sd.using_parent_name)))
				_b3_w_uvar(&body, u64(len(sd.fields)))
				for f in sd.fields {
					_b3_w_uvar(&body, u64(_b3_intern(&pool, f.name)))
					_b3_w_u8(&body, u8(f.pin_type))
					_b3_w_u8(&body, u8(f.container_kind))
					fm: u16 = 0
					if f.is_hidden                     do fm |= 1 << 0
					if f.is_odin_string                do fm |= 1 << 1
					if f.default_bool                  do fm |= 1 << 2
					if f.custom_type != ""             do fm |= 1 << 3
					if f.fixed_len != 0                do fm |= 1 << 4
					if f.default_f32 != 0              do fm |= 1 << 5
					if f.default_int != 0              do fm |= 1 << 6
					if f.default_u64 != 0              do fm |= 1 << 7
					if f.default_f64 != 0              do fm |= 1 << 8
					if f.default_vec2 != ([2]f32{})    do fm |= 1 << 9
					if f.default_vec3 != ([3]f32{})    do fm |= 1 << 10
					if f.default_vec4 != ([4]f32{})    do fm |= 1 << 11
					_b3_w_u16(&body, fm)
					if (fm & (1 << 3))  != 0 do _b3_w_uvar(&body, u64(_b3_intern(&pool, f.custom_type)))
					if (fm & (1 << 4))  != 0 do _b3_w_svar(&body, i64(f.fixed_len))
					if (fm & (1 << 5))  != 0 do _b3_w_f32(&body, f.default_f32)
					if (fm & (1 << 6))  != 0 do _b3_w_svar(&body, i64(f.default_int))
					if (fm & (1 << 7))  != 0 do _b3_w_uvar(&body, f.default_u64)
					if (fm & (1 << 8))  != 0 do _b3_w_f64(&body, f.default_f64)
					if (fm & (1 << 9))  != 0 { _b3_w_f32(&body, f.default_vec2.x); _b3_w_f32(&body, f.default_vec2.y) }
					if (fm & (1 << 10)) != 0 { _b3_w_f32(&body, f.default_vec3.x); _b3_w_f32(&body, f.default_vec3.y); _b3_w_f32(&body, f.default_vec3.z) }
					if (fm & (1 << 11)) != 0 { _b3_w_f32(&body, f.default_vec4.x); _b3_w_f32(&body, f.default_vec4.y); _b3_w_f32(&body, f.default_vec4.z); _b3_w_f32(&body, f.default_vec4.w) }
				}
			}
		}
		if (sec_mask & (1 << 5)) != 0 {
			_b3_w_uvar(&body, u64(len(g.variables)))
			for v in g.variables {
				ck := vg_resolve_container_kind(v)
				_b3_w_uvar(&body, u64(_b3_intern(&pool, v.name)))
				_b3_w_u8(&body, u8(v.pin_type))
				_b3_w_u8(&body, u8(ck))
				vm: u32 = 0
				if v.instance_editable             do vm |= 1 << 0
				if v.default_bool                  do vm |= 1 << 1
				if v.array_count != 0              do vm |= 1 << 2
				if v.custom_type_name != ""        do vm |= 1 << 3
				if v.default_f32 != 0              do vm |= 1 << 4
				if v.default_int != 0              do vm |= 1 << 5
				if v.default_i64 != 0              do vm |= 1 << 6
				if v.default_u64 != 0              do vm |= 1 << 7
				if v.default_f64 != 0              do vm |= 1 << 8
				if v.default_vec2 != ([2]f32{})    do vm |= 1 << 9
				if v.default_vec3 != ([3]f32{})    do vm |= 1 << 10
				if v.default_vec4 != ([4]f32{})    do vm |= 1 << 11
				if v.default_str != ""             do vm |= 1 << 12
				if v.category != ""                do vm |= 1 << 13
				if v.tooltip_text != ""            do vm |= 1 << 14
				if v.slider_min != 0               do vm |= 1 << 15
				if v.slider_max != 0               do vm |= 1 << 16
				if len(v.default_f32_list) > 0     do vm |= 1 << 17
				_b3_w_u32(&body, vm)
				if (vm & (1 << 2))  != 0 do _b3_w_svar(&body, i64(v.array_count))
				if (vm & (1 << 3))  != 0 do _b3_w_uvar(&body, u64(_b3_intern(&pool, v.custom_type_name)))
				if (vm & (1 << 4))  != 0 do _b3_w_f32(&body, v.default_f32)
				if (vm & (1 << 5))  != 0 do _b3_w_svar(&body, i64(v.default_int))
				if (vm & (1 << 6))  != 0 do _b3_w_svar(&body, v.default_i64)
				if (vm & (1 << 7))  != 0 do _b3_w_uvar(&body, v.default_u64)
				if (vm & (1 << 8))  != 0 do _b3_w_f64(&body, v.default_f64)
				if (vm & (1 << 9))  != 0 { _b3_w_f32(&body, v.default_vec2.x); _b3_w_f32(&body, v.default_vec2.y) }
				if (vm & (1 << 10)) != 0 { _b3_w_f32(&body, v.default_vec3.x); _b3_w_f32(&body, v.default_vec3.y); _b3_w_f32(&body, v.default_vec3.z) }
				if (vm & (1 << 11)) != 0 { _b3_w_f32(&body, v.default_vec4.x); _b3_w_f32(&body, v.default_vec4.y); _b3_w_f32(&body, v.default_vec4.z); _b3_w_f32(&body, v.default_vec4.w) }
				if (vm & (1 << 12)) != 0 do _b3_w_uvar(&body, u64(_b3_intern(&pool, v.default_str)))
				if (vm & (1 << 13)) != 0 do _b3_w_uvar(&body, u64(_b3_intern(&pool, v.category)))
				if (vm & (1 << 14)) != 0 do _b3_w_uvar(&body, u64(_b3_intern(&pool, v.tooltip_text)))
				if (vm & (1 << 15)) != 0 do _b3_w_f32(&body, v.slider_min)
				if (vm & (1 << 16)) != 0 do _b3_w_f32(&body, v.slider_max)
				if (vm & (1 << 17)) != 0 {
					_b3_w_uvar(&body, u64(len(v.default_f32_list)))
					for fv in v.default_f32_list do _b3_w_f32(&body, fv)
				}
			}
		}
		if (sec_mask & (1 << 6)) != 0 {
			_b3_w_uvar(&body, u64(len(g.nodes)))
			for n in g.nodes {
				_b3_w_uvar(&body, u64(max(n.uid, 0)))
				_b3_w_uvar(&body, u64(n.kind))
				_b3_w_f32(&body, n.pos.x)
				_b3_w_f32(&body, n.pos.y)
				flags: u8 = 0
				if n.enabled            do flags |= 1 << 0
				if n.is_pure            do flags |= 1 << 1
				if n.proc_use_odin_body do flags |= 1 << 2
				if n.var_as_ref         do flags |= 1 << 3
				if n.per_object_ts      do flags |= 1 << 4
				if n.loop_reverse       do flags |= 1 << 5
				if n.consume_input      do flags |= 1 << 6
				if n.is_look_vector     do flags |= 1 << 7
				_b3_w_u8(&body, flags)

				nm: u32 = 0
				if n.owner_proc         != ""    do nm |= 1 << 0
				if n.title              != ""    do nm |= 1 << 1
				if n.var_name           != ""    do nm |= 1 << 2
				if n.hot_proc_target    != ""    do nm |= 1 << 3
				if n.target_var_or_type != ""    do nm |= 1 << 4
				if n.math_op            != .Add  do nm |= 1 << 5
				if n.for_mode           != .Range_Inclusive do nm |= 1 << 6
				if n.sub_op             != 0     do nm |= 1 << 7
				if u8(n.trigger_edge)   != 0     do nm |= 1 << 8
				if n.input_priority     != 0     do nm |= 1 << 9
				if n.debug_key_code     != 0     do nm |= 1 << 10
				if n.action_name        != ""    do nm |= 1 << 11
				if n.delegate_name      != ""    do nm |= 1 << 12
				if n.math_expr          != ""    do nm |= 1 << 13
				if n.odin_body          != ""    do nm |= 1 << 14
				if n.call_import_alias  != ""    do nm |= 1 << 15
				if n.call_import_path   != ""    do nm |= 1 << 16
				if len(n.inputs)        > 0      do nm |= 1 << 17
				if len(n.outputs)       > 0      do nm |= 1 << 18
				_b3_w_u32(&body, nm)

				if (nm & (1 << 0))  != 0 do _b3_w_uvar(&body, u64(_b3_intern(&pool, n.owner_proc)))
				if (nm & (1 << 1))  != 0 do _b3_w_uvar(&body, u64(_b3_intern(&pool, n.title)))
				if (nm & (1 << 2))  != 0 do _b3_w_uvar(&body, u64(_b3_intern(&pool, n.var_name)))
				if (nm & (1 << 3))  != 0 do _b3_w_uvar(&body, u64(_b3_intern(&pool, n.hot_proc_target)))
				if (nm & (1 << 4))  != 0 do _b3_w_uvar(&body, u64(_b3_intern(&pool, n.target_var_or_type)))
				if (nm & (1 << 5))  != 0 do _b3_w_u8(&body, u8(n.math_op))
				if (nm & (1 << 6))  != 0 do _b3_w_u8(&body, u8(n.for_mode))
				if (nm & (1 << 7))  != 0 do _b3_w_svar(&body, i64(n.sub_op))
				if (nm & (1 << 8))  != 0 do _b3_w_u8(&body, u8(n.trigger_edge))
				if (nm & (1 << 9))  != 0 do _b3_w_svar(&body, i64(n.input_priority))
				if (nm & (1 << 10)) != 0 do _b3_w_svar(&body, i64(n.debug_key_code))
				if (nm & (1 << 11)) != 0 do _b3_w_uvar(&body, u64(_b3_intern(&pool, n.action_name)))
				if (nm & (1 << 12)) != 0 do _b3_w_uvar(&body, u64(_b3_intern(&pool, n.delegate_name)))
				if (nm & (1 << 13)) != 0 do _b3_w_uvar(&body, u64(_b3_intern(&pool, n.math_expr)))
				if (nm & (1 << 14)) != 0 do _b3_w_uvar(&body, u64(_b3_intern(&pool, n.odin_body)))
				if (nm & (1 << 15)) != 0 do _b3_w_uvar(&body, u64(_b3_intern(&pool, n.call_import_alias)))
				if (nm & (1 << 16)) != 0 do _b3_w_uvar(&body, u64(_b3_intern(&pool, n.call_import_path)))
				if (nm & (1 << 17)) != 0 {
					_b3_w_uvar(&body, u64(len(n.inputs)))
					for ip in n.inputs do _b3_w_pin(&body, &pool, ip)
				}
				if (nm & (1 << 18)) != 0 {
					_b3_w_uvar(&body, u64(len(n.outputs)))
					for op in n.outputs do _b3_w_pin(&body, &pool, op)
				}
			}
		}
		if (sec_mask & (1 << 7)) != 0 {
			_b3_w_uvar(&body, u64(len(g.wires)))
			for w in g.wires {
				_b3_w_uvar(&body, u64(max(w.from_uid, 0)))
				_b3_w_uvar(&body, u64(max(w.from_pin, 0)))
				_b3_w_uvar(&body, u64(max(w.to_uid, 0)))
				_b3_w_uvar(&body, u64(max(w.to_pin, 0)))
			}
		}
		if (sec_mask & (1 << 8)) != 0 {
			_b3_w_uvar(&body, u64(len(g.comments)))
			for cm in g.comments {
				_b3_w_f32(&body, cm.pos.x); _b3_w_f32(&body, cm.pos.y)
				_b3_w_f32(&body, cm.size.x); _b3_w_f32(&body, cm.size.y)
				_b3_w_f32(&body, cm.color.r); _b3_w_f32(&body, cm.color.g); _b3_w_f32(&body, cm.color.b); _b3_w_f32(&body, cm.color.a)
				_b3_w_uvar(&body, u64(_b3_intern(&pool, cm.title)))
			}
		}
	}

	// Build final payload: string table + body
	str_tbl := make([dynamic]u8, 0, max(64, len(pool.strs) * 16), context.temp_allocator)
	_b3_w_uvar(&str_tbl, u64(len(pool.strs)))
	for s in pool.strs {
		_b3_w_uvar(&str_tbl, u64(len(s)))
		append(&str_tbl, ..transmute([]u8)s)
	}

	payload_len := len(str_tbl) + len(body)
	out := make([dynamic]u8, 0, 24 + payload_len, allocator)
	append(&out, ..transmute([]u8)string(BODIN_V3_MAGIC))
	_b3_w_u16(&out, BODIN_V3_VERSION)
	_b3_w_u16(&out, sec_mask)
	_b3_w_u32(&out, u32(payload_len))
	// Compute checksum over `[str_tbl | body]`
	chk: u64 = 14695981039346656037
	for b in str_tbl do chk = (chk ~ u64(b)) * 1099511628211
	for b in body    do chk = (chk ~ u64(b)) * 1099511628211
	_b3_w_u64(&out, chk)
	append(&out, ..str_tbl[:])
	append(&out, ..body[:])
	return out[:]
}

vg_parse_bodin_v3 :: proc(g: ^Visual_Graph, data: []u8) -> (pan: [2]f32, zoom: f32, wire_style: int, ok: bool) {
	zoom = 1.0
	if g == nil || len(data) < 24 || string(data[:8]) != BODIN_V3_MAGIC do return {}, 1.0, 0, false

	hdr := _B3_Reader{buf = data, pos = 8}
	ver, _      := _b3_r_u16(&hdr)
	sec_mask, _ := _b3_r_u16(&hdr)
	plen, _     := _b3_r_u32(&hdr)
	chk, _      := _b3_r_u64(&hdr)
	if ver != BODIN_V3_VERSION || int(plen) != len(data) - 24 do return {}, 1.0, 0, false
	payload := data[24:]
	if _b3_fnv1a64(payload) != chk do return {}, 1.0, 0, false

	r := _B3_Reader{buf = payload, pos = 0}
	str_cnt_u, ok_sc := _b3_r_uvar(&r)
	if !ok_sc || int(str_cnt_u) > len(payload) - r.pos do return {}, 1.0, 0, false
	strs := make([]string, int(str_cnt_u), context.temp_allocator)
	for si in 0 ..< int(str_cnt_u) {
		slen_u, ok_sl := _b3_r_uvar(&r)
		if !ok_sl || int(slen_u) > len(payload) - r.pos do return {}, 1.0, 0, false
		strs[si] = string(payload[r.pos : r.pos + int(slen_u)])
		r.pos += int(slen_u)
	}
	r.strs = strs

	tmp: Visual_Graph
	parse_ok := true
	defer if !parse_ok do vg_destroy_graph(&tmp)

	ok_r: bool
	if tmp.name, ok_r = _b3_r_str(&r); !ok_r do return {}, 1.0, 0, false
	dom_u8: u8
	if dom_u8, ok_r = _b3_r_u8(&r); !ok_r do return {}, 1.0, 0, false
	tmp.domain = VG_Graph_Domain(dom_u8)
	nuid_u: u64
	if nuid_u, ok_r = _b3_r_uvar(&r); !ok_r do return {}, 1.0, 0, false
	tmp.next_uid = int(nuid_u)
	if tmp.package_target, ok_r = _b3_r_str(&r); !ok_r do return {}, 1.0, 0, false

	if (sec_mask & (1 << 0)) != 0 {
		if pan.x, ok_r = _b3_r_f32(&r); !ok_r do return {}, 1.0, 0, false
		if pan.y, ok_r = _b3_r_f32(&r); !ok_r do return {}, 1.0, 0, false
		if zoom,  ok_r = _b3_r_f32(&r); !ok_r do return {}, 1.0, 0, false
		if zoom <= 0.05 do zoom = 1.0
		ws_u8: u8
		if ws_u8, ok_r = _b3_r_u8(&r); !ok_r do return {}, 1.0, 0, false
		wire_style = int(ws_u8)
	}

	if (sec_mask & (1 << 1)) != 0 {
		cnt, ok_c := _b3_r_uvar(&r)
		if !ok_c || int(cnt) > len(payload) - r.pos do return {}, 1.0, 0, false
		for _ in 0 ..< int(cnt) {
			sp, ok_sp := _b3_r_str(&r)
			if !ok_sp do return {}, 1.0, 0, false
			append(&tmp.using_spaces, sp)
		}
	}
	if (sec_mask & (1 << 2)) != 0 {
		cnt, ok_c := _b3_r_uvar(&r)
		if !ok_c || int(cnt) > len(payload) - r.pos do return {}, 1.0, 0, false
		for _ in 0 ..< int(cnt) {
			dl, ok_dl := _b3_r_str(&r)
			if !ok_dl do return {}, 1.0, 0, false
			append(&tmp.delegates, dl)
		}
	}
	if (sec_mask & (1 << 3)) != 0 {
		cnt, ok_c := _b3_r_uvar(&r)
		if !ok_c || int(cnt) > len(payload) - r.pos do return {}, 1.0, 0, false
		for _ in 0 ..< int(cnt) {
			ed: VG_Enum_Decl
			if ed.name, ok_r = _b3_r_str(&r); !ok_r do return {}, 1.0, 0, false
			hb: u8
			if hb, ok_r = _b3_r_u8(&r); !ok_r do return {}, 1.0, 0, false
			ed.has_bitset = hb != 0
			if ed.bitset_name, ok_r = _b3_r_str(&r); !ok_r do return {}, 1.0, 0, false
			vc, ok_vc := _b3_r_uvar(&r)
			if !ok_vc || int(vc) > len(payload) - r.pos {
				if ed.name != "" do delete(ed.name)
				if ed.bitset_name != "" do delete(ed.bitset_name)
				return {}, 1.0, 0, false
			}
			for _ in 0 ..< int(vc) {
				vr, ok_vr := _b3_r_str(&r)
				if !ok_vr {
					delete(ed.name); delete(ed.bitset_name)
					for ev in ed.variants do delete(ev)
					delete(ed.variants)
					return {}, 1.0, 0, false
				}
				append(&ed.variants, vr)
			}
			append(&tmp.enums, ed)
		}
	}
	if (sec_mask & (1 << 4)) != 0 {
		scnt, ok_sc2 := _b3_r_uvar(&r)
		if !ok_sc2 || int(scnt) > len(payload) - r.pos do return {}, 1.0, 0, false
		for _ in 0 ..< int(scnt) {
			sd: VG_Struct_Decl
			ok_f: bool
			if sd.name, ok_f = _b3_r_str(&r); !ok_f do return {}, 1.0, 0, false
			if sd.using_parent_name, ok_f = _b3_r_str(&r); !ok_f { delete(sd.name); return {}, 1.0, 0, false }
			fc, ok_fc := _b3_r_uvar(&r)
			if !ok_fc || int(fc) > len(payload) - r.pos { delete(sd.name); delete(sd.using_parent_name); return {}, 1.0, 0, false }
			for _ in 0 ..< int(fc) {
				f: VG_Struct_Field
				if f.name, ok_f = _b3_r_str(&r); !ok_f do break
				pt_u8, ck_u8: u8
				fm: u16
				if pt_u8, ok_f = _b3_r_u8(&r); !ok_f do break
				if ck_u8, ok_f = _b3_r_u8(&r); !ok_f do break
				if fm, ok_f = _b3_r_u16(&r); !ok_f do break
				f.pin_type       = hot.Hot_Pin_Type(pt_u8)
				f.container_kind = VG_Container_Kind(ck_u8)
				f.is_hidden      = (fm & (1 << 0)) != 0
				f.is_odin_string = (fm & (1 << 1)) != 0
				f.default_bool   = (fm & (1 << 2)) != 0
				if (fm & (1 << 3))  != 0 { if f.custom_type, ok_f = _b3_r_str(&r); !ok_f do break }
				if (fm & (1 << 4))  != 0 { fl: i64; if fl, ok_f = _b3_r_svar(&r); !ok_f do break; f.fixed_len = i32(fl) }
				if (fm & (1 << 5))  != 0 { if f.default_f32, ok_f = _b3_r_f32(&r); !ok_f do break }
				if (fm & (1 << 6))  != 0 { di: i64; if di, ok_f = _b3_r_svar(&r); !ok_f do break; f.default_int = i32(di) }
				if (fm & (1 << 7))  != 0 { if f.default_u64, ok_f = _b3_r_uvar(&r); !ok_f do break }
				if (fm & (1 << 8))  != 0 { if f.default_f64, ok_f = _b3_r_f64(&r); !ok_f do break }
				if (fm & (1 << 9))  != 0 { for c in 0 ..< 2 { if f.default_vec2[c], ok_f = _b3_r_f32(&r); !ok_f do break } }
				if (fm & (1 << 10)) != 0 { for c in 0 ..< 3 { if f.default_vec3[c], ok_f = _b3_r_f32(&r); !ok_f do break } }
				if (fm & (1 << 11)) != 0 { for c in 0 ..< 4 { if f.default_vec4[c], ok_f = _b3_r_f32(&r); !ok_f do break } }
				if !ok_f do break
				append(&sd.fields, f)
			}
			append(&tmp.structs, sd)
			if !ok_f do return {}, 1.0, 0, false
		}
	}
	if (sec_mask & (1 << 5)) != 0 {
		vcnt, ok_vc := _b3_r_uvar(&r)
		if !ok_vc || int(vcnt) > len(payload) - r.pos do return {}, 1.0, 0, false
		for _ in 0 ..< int(vcnt) {
			v: VG_Var_Decl
			ok_v: bool
			if v.name, ok_v = _b3_r_str(&r); !ok_v do return {}, 1.0, 0, false
			pt_u8, ck_u8: u8
			vm: u32
			if pt_u8, ok_v = _b3_r_u8(&r); !ok_v { delete(v.name); return {}, 1.0, 0, false }
			if ck_u8, ok_v = _b3_r_u8(&r); !ok_v { delete(v.name); return {}, 1.0, 0, false }
			if vm,    ok_v = _b3_r_u32(&r); !ok_v { delete(v.name); return {}, 1.0, 0, false }
			v.pin_type          = hot.Hot_Pin_Type(pt_u8)
			v.container_kind    = VG_Container_Kind(ck_u8)
			v.is_array          = v.container_kind != .Single
			v.array_is_bounded  = v.container_kind == .Bounded_Array
			v.instance_editable = (vm & (1 << 0)) != 0
			v.default_bool      = (vm & (1 << 1)) != 0
			if (vm & (1 << 2))  != 0 { ac: i64; if ac, ok_v = _b3_r_svar(&r); ok_v do v.array_count = int(ac) } else { ok_v = true }
			if ok_v && (vm & (1 << 3))  != 0 { v.custom_type_name, ok_v = _b3_r_str(&r) }
			if ok_v && (vm & (1 << 4))  != 0 { v.default_f32, ok_v = _b3_r_f32(&r) }
			if ok_v && (vm & (1 << 5))  != 0 { di: i64; di, ok_v = _b3_r_svar(&r); v.default_int = i32(di) }
			if ok_v && (vm & (1 << 6))  != 0 { v.default_i64, ok_v = _b3_r_svar(&r) }
			if ok_v && (vm & (1 << 7))  != 0 { v.default_u64, ok_v = _b3_r_uvar(&r) }
			if ok_v && (vm & (1 << 8))  != 0 { v.default_f64, ok_v = _b3_r_f64(&r) }
			if ok_v && (vm & (1 << 9))  != 0 { for c in 0 ..< 2 { if v.default_vec2[c], ok_v = _b3_r_f32(&r); !ok_v do break } }
			if ok_v && (vm & (1 << 10)) != 0 { for c in 0 ..< 3 { if v.default_vec3[c], ok_v = _b3_r_f32(&r); !ok_v do break } }
			if ok_v && (vm & (1 << 11)) != 0 { for c in 0 ..< 4 { if v.default_vec4[c], ok_v = _b3_r_f32(&r); !ok_v do break } }
			if ok_v && (vm & (1 << 12)) != 0 { v.default_str, ok_v = _b3_r_str(&r) }
			if ok_v && (vm & (1 << 13)) != 0 { v.category, ok_v = _b3_r_str(&r) }
			if ok_v && (vm & (1 << 14)) != 0 { v.tooltip_text, ok_v = _b3_r_str(&r) }
			if ok_v && (vm & (1 << 15)) != 0 { v.slider_min, ok_v = _b3_r_f32(&r) }
			if ok_v && (vm & (1 << 16)) != 0 { v.slider_max, ok_v = _b3_r_f32(&r) }
			if ok_v && (vm & (1 << 17)) != 0 {
				lcnt: u64
				lcnt, ok_v = _b3_r_uvar(&r)
				if ok_v && int(lcnt) * 4 <= len(payload) - r.pos {
					for _ in 0 ..< int(lcnt) {
						fv: f32
						fv, ok_v = _b3_r_f32(&r)
						if !ok_v do break
						append(&v.default_f32_list, fv)
					}
				} else {
					ok_v = false
				}
			}
			append(&tmp.variables, v)
			if !ok_v do return {}, 1.0, 0, false
		}
	}
	if (sec_mask & (1 << 6)) != 0 {
		ncnt, ok_nc := _b3_r_uvar(&r)
		if !ok_nc || int(ncnt) > len(payload) - r.pos do return {}, 1.0, 0, false
		for _ in 0 ..< int(ncnt) {
			nd: VG_Node
			uid_u, kind_u: u64
			flags: u8
			nm: u32
			ok_n := true
			if uid_u,  ok_n = _b3_r_uvar(&r); !ok_n do return {}, 1.0, 0, false
			if kind_u, ok_n = _b3_r_uvar(&r); !ok_n do return {}, 1.0, 0, false
			if nd.pos.x, ok_n = _b3_r_f32(&r); !ok_n do return {}, 1.0, 0, false
			if nd.pos.y, ok_n = _b3_r_f32(&r); !ok_n do return {}, 1.0, 0, false
			if flags, ok_n = _b3_r_u8(&r); !ok_n do return {}, 1.0, 0, false
			if nm, ok_n = _b3_r_u32(&r); !ok_n do return {}, 1.0, 0, false

			nd.uid                = int(uid_u)
			nd.kind               = VG_Node_Kind(kind_u)
			nd.enabled            = (flags & (1 << 0)) != 0
			nd.is_pure            = (flags & (1 << 1)) != 0
			nd.proc_use_odin_body = (flags & (1 << 2)) != 0
			nd.var_as_ref         = (flags & (1 << 3)) != 0
			nd.per_object_ts      = (flags & (1 << 4)) != 0
			nd.loop_reverse       = (flags & (1 << 5)) != 0
			nd.consume_input      = (flags & (1 << 6)) != 0
			nd.is_look_vector     = (flags & (1 << 7)) != 0

			if ok_n && (nm & (1 << 0))  != 0 { nd.owner_proc, ok_n = _b3_r_str(&r) }
			if ok_n && (nm & (1 << 1))  != 0 { nd.title, ok_n = _b3_r_str(&r) }
			if ok_n && (nm & (1 << 2))  != 0 { nd.var_name, ok_n = _b3_r_str(&r) }
			if ok_n && (nm & (1 << 3))  != 0 { nd.hot_proc_target, ok_n = _b3_r_str(&r) }
			if ok_n && (nm & (1 << 4))  != 0 { nd.target_var_or_type, ok_n = _b3_r_str(&r) }
			if ok_n && (nm & (1 << 5))  != 0 { mv: u8; mv, ok_n = _b3_r_u8(&r); nd.math_op = VG_Math_Op(mv) }
			if ok_n && (nm & (1 << 6))  != 0 { fm: u8; fm, ok_n = _b3_r_u8(&r); nd.for_mode = VG_For_Mode(fm) }
			if ok_n && (nm & (1 << 7))  != 0 { sv: i64; sv, ok_n = _b3_r_svar(&r); nd.sub_op = int(sv) }
			if ok_n && (nm & (1 << 8))  != 0 { tev: u8; tev, ok_n = _b3_r_u8(&r); nd.trigger_edge = hot.Hot_Trigger_Edge(tev) }
			if ok_n && (nm & (1 << 9))  != 0 { ipr: i64; ipr, ok_n = _b3_r_svar(&r); nd.input_priority = i32(ipr) }
			if ok_n && (nm & (1 << 10)) != 0 { dk: i64; dk, ok_n = _b3_r_svar(&r); nd.debug_key_code = i32(dk) }
			if ok_n && (nm & (1 << 11)) != 0 { nd.action_name, ok_n = _b3_r_str(&r) }
			if ok_n && (nm & (1 << 12)) != 0 { nd.delegate_name, ok_n = _b3_r_str(&r) }
			if ok_n && (nm & (1 << 13)) != 0 { nd.math_expr, ok_n = _b3_r_str(&r) }
			if ok_n && (nm & (1 << 14)) != 0 { nd.odin_body, ok_n = _b3_r_str(&r) }
			if ok_n && (nm & (1 << 15)) != 0 { nd.call_import_alias, ok_n = _b3_r_str(&r) }
			if ok_n && (nm & (1 << 16)) != 0 { nd.call_import_path, ok_n = _b3_r_str(&r) }
			if ok_n && (nm & (1 << 17)) != 0 {
				ic: u64
				ic, ok_n = _b3_r_uvar(&r)
				if ok_n && int(ic) <= len(payload) - r.pos {
					for _ in 0 ..< int(ic) {
						pn, ok_p := _b3_r_pin(&r)
						if !ok_p { ok_n = false; break }
						append(&nd.inputs, pn)
					}
				} else {
					ok_n = false
				}
			}
			if ok_n && (nm & (1 << 18)) != 0 {
				oc: u64
				oc, ok_n = _b3_r_uvar(&r)
				if ok_n && int(oc) <= len(payload) - r.pos {
					for _ in 0 ..< int(oc) {
						pn, ok_p := _b3_r_pin(&r)
						if !ok_p { ok_n = false; break }
						append(&nd.outputs, pn)
					}
				} else {
					ok_n = false
				}
			}
			append(&tmp.nodes, nd)
			if !ok_n do return {}, 1.0, 0, false
			if nd.uid > tmp.next_uid do tmp.next_uid = nd.uid
		}
	}
	if (sec_mask & (1 << 7)) != 0 {
		wcnt, ok_wc := _b3_r_uvar(&r)
		if !ok_wc || int(wcnt) * 4 > len(payload) - r.pos do return {}, 1.0, 0, false
		for _ in 0 ..< int(wcnt) {
			fu, ok1 := _b3_r_uvar(&r)
			fp, ok2 := _b3_r_uvar(&r)
			tu, ok3 := _b3_r_uvar(&r)
			tp, ok4 := _b3_r_uvar(&r)
			if !ok1 || !ok2 || !ok3 || !ok4 do return {}, 1.0, 0, false
			append(&tmp.wires, VG_Wire{from_uid = int(fu), from_pin = int(fp), to_uid = int(tu), to_pin = int(tp)})
		}
	}
	if (sec_mask & (1 << 8)) != 0 {
		ccnt, ok_cc := _b3_r_uvar(&r)
		if !ok_cc || int(ccnt) > len(payload) - r.pos do return {}, 1.0, 0, false
		for _ in 0 ..< int(ccnt) {
			cm: VG_Comment_Box
			ok_c := true
			if cm.pos.x, ok_c = _b3_r_f32(&r); !ok_c do break
			if cm.pos.y, ok_c = _b3_r_f32(&r); !ok_c do break
			if cm.size.x, ok_c = _b3_r_f32(&r); !ok_c do break
			if cm.size.y, ok_c = _b3_r_f32(&r); !ok_c do break
			if cm.color.r, ok_c = _b3_r_f32(&r); !ok_c do break
			if cm.color.g, ok_c = _b3_r_f32(&r); !ok_c do break
			if cm.color.b, ok_c = _b3_r_f32(&r); !ok_c do break
			if cm.color.a, ok_c = _b3_r_f32(&r); !ok_c do break
			if cm.title, ok_c = _b3_r_str(&r); !ok_c do break
			append(&tmp.comments, cm)
		}
		if len(tmp.comments) != int(ccnt) do return {}, 1.0, 0, false
	}

	parse_ok = true
	vg_ensure_default_spaces(&tmp)
	vg_infer_missing_owner_procs(&tmp)
	vg_destroy_graph(g)
	g^ = tmp
	return pan, zoom, wire_style, true
}

vg_parse_bodin_sidecar :: proc(g: ^Visual_Graph, data: []u8) -> (pan: [2]f32, zoom: f32, wire_style: int, ok: bool) {
	if vg_is_bodin_v3_bytes(data) {
		return vg_parse_bodin_v3(g, data)
	}
	if vg_is_bodin_v2_bytes(data) {
		return vg_parse_bodin_v2(g, string(data))
	}
	return {}, 1.0, 0, false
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
	b3_bytes := vg_serialize_bodin_v3(g, pan, zoom, wire_style, context.temp_allocator)
	if os.write_entire_file(bodin_path, b3_bytes) != nil {
		return "", "", false
	}
	return odin_path, bodin_path, true
}

// Transfers saved node positions & comments from `prev` onto `dst`, using a 3-pass
// structural matcher so renaming a custom procedure or event NEVER teleports it or loses child positions!
vg_transfer_graph_layout_preserving_renames :: proc(dst, prev: ^Visual_Graph) -> (matched_count, renamed_count: int) {
	if dst == nil || prev == nil do return 0, 0
	used := make([]bool, len(prev.nodes), context.temp_allocator)
	dst_matched := make([]bool, len(dst.nodes), context.temp_allocator)
	renamed_procs := make(map[string]string, 8, context.temp_allocator)

	// Pass 1: Exact `(kind, title, owner_proc)` match
	for &gn, gi in dst.nodes {
		for &pn, pi in prev.nodes {
			if used[pi] do continue
			if pn.kind == gn.kind && pn.title == gn.title && pn.owner_proc == gn.owner_proc {
				gn.pos = pn.pos
				used[pi] = true
				dst_matched[gi] = true
				matched_count += 1
				break
			}
		}
	}

	// Pass 2: Structural Rename Recovery for entry/top-level procedure nodes (e.g. `On_Jump -> On_Dash`)
	_is_proc_header_kind :: #force_inline proc(k: VG_Node_Kind) -> bool {
		return k == .Custom_Proc_Entry || k == .Odin_Function_Node || k == .Event_Init || k == .Event_Tick || k == .Event_Destroy || k == .Event_On_Trigger
	}
	for &gn, gi in dst.nodes {
		if dst_matched[gi] || !_is_proc_header_kind(gn.kind) do continue
		best_pi := -1
		best_score := -1
		for &pn, pi in prev.nodes {
			if used[pi] || pn.kind != gn.kind do continue
			score := 10
			if len(pn.inputs) == len(gn.inputs) && len(pn.outputs) == len(gn.outputs) {
				score += 50
				pin_ok := true
				for k in 0 ..< len(gn.inputs) {
					if pn.inputs[k].pin_type != gn.inputs[k].pin_type { pin_ok = false; break }
				}
				if pin_ok do score += 30
			}
			// Compare body overlap when both carry Odin bodies
			if gn.odin_body != "" && pn.odin_body != "" {
				if gn.odin_body == pn.odin_body {
					score += 120
				} else {
					a_lo := strings.to_lower(gn.odin_body, context.temp_allocator)
					b_lo := strings.to_lower(pn.odin_body, context.temp_allocator)
					for tok in strings.fields(a_lo, context.temp_allocator) {
						if len(tok) >= 3 && strings.contains(b_lo, tok) do score += 8
					}
				}
			}
			// Prefer same ordinal proximity
			score -= min(abs(gi - pi), 20)
			if score > best_score {
				best_score = score
				best_pi = pi
			}
		}
		if best_pi >= 0 {
			pn := &prev.nodes[best_pi]
			gn.pos = pn.pos
			used[best_pi] = true
			dst_matched[gi] = true
			matched_count += 1
			renamed_count += 1
			old_owner := pn.owner_proc != "" ? pn.owner_proc : (pn.hot_proc_target != "" ? pn.hot_proc_target : pn.title)
			new_owner := gn.owner_proc != "" ? gn.owner_proc : (gn.hot_proc_target != "" ? gn.hot_proc_target : gn.title)
			if old_owner != "" && new_owner != "" && old_owner != new_owner {
				renamed_procs[old_owner] = new_owner
			}
		}
	}

	// Pass 3: Child nodes belonging to renamed procedures (e.g. bodies wired under renamed `On_Dash`)
	if len(renamed_procs) > 0 {
		for &gn, gi in dst.nodes {
			if dst_matched[gi] || gn.owner_proc == "" do continue
			for &pn, pi in prev.nodes {
				if used[pi] || pn.kind != gn.kind || pn.title != gn.title do continue
				mapped_owner, has_map := renamed_procs[pn.owner_proc]
				if has_map && mapped_owner == gn.owner_proc {
					gn.pos = pn.pos
					used[pi] = true
					dst_matched[gi] = true
					matched_count += 1
					renamed_count += 1
					break
				}
			}
		}
	}

	// Pass 4: Fallback same `(kind, title)` regardless of `owner_proc` shift
	for &gn, gi in dst.nodes {
		if dst_matched[gi] do continue
		for &pn, pi in prev.nodes {
			if used[pi] do continue
			if pn.kind == gn.kind && pn.title == gn.title {
				gn.pos = pn.pos
				used[pi] = true
				dst_matched[gi] = true
				matched_count += 1
				break
			}
		}
	}

	// Preserve unmatched loose WIP nodes (not event/proc headers and not wired to any entry chain)
	reachable := make([]bool, len(prev.nodes), context.temp_allocator)
	queue := make([dynamic]int, 0, 16, context.temp_allocator)
	for &pn, pi in prev.nodes {
		#partial switch pn.kind {
		case .Event_Init, .Event_Tick, .Event_Destroy, .Event_On_Trigger, .Custom_Proc_Entry:
			reachable[pi] = true
			append(&queue, pn.uid)
		}
	}
	for qi := 0; qi < len(queue); qi += 1 {
		u := queue[qi]
		for pw in prev.wires {
			other_uid := 0
			if pw.from_uid == u {
				other_uid = pw.to_uid
			} else if pw.to_uid == u {
				other_uid = pw.from_uid
			}
			if other_uid == 0 do continue
			for &pn, pi in prev.nodes {
				if pn.uid == other_uid && !reachable[pi] {
					reachable[pi] = true
					append(&queue, pn.uid)
					break
				}
			}
		}
	}

	loose_uid_map := make(map[int]int, 8, context.temp_allocator)
	for &pn, pi in prev.nodes {
		if used[pi] || reachable[pi] || _is_proc_header_kind(pn.kind) do continue
		dst.next_uid += 1
		new_uid := dst.next_uid
		cn := pn
		cn.uid                = new_uid
		cn.title              = _b2_clone_opt(pn.title)
		cn.owner_proc         = _b2_clone_opt(pn.owner_proc)
		cn.var_name           = _b2_clone_opt(pn.var_name)
		cn.hot_proc_target    = _b2_clone_opt(pn.hot_proc_target)
		cn.call_import_path   = _b2_clone_opt(pn.call_import_path)
		cn.call_import_alias  = _b2_clone_opt(pn.call_import_alias)
		cn.odin_body          = _b2_clone_opt(pn.odin_body)
		cn.math_expr          = _b2_clone_opt(pn.math_expr)
		cn.action_name        = _b2_clone_opt(pn.action_name)
		cn.delegate_name      = _b2_clone_opt(pn.delegate_name)
		cn.target_var_or_type = _b2_clone_opt(pn.target_var_or_type)
		cn.doc_comment        = _b2_clone_opt(pn.doc_comment)
		cn.inputs             = make([dynamic]VG_Pin_Def, len(pn.inputs))
		cn.outputs            = make([dynamic]VG_Pin_Def, len(pn.outputs))
		for &ip, ii in pn.inputs  do cn.inputs[ii] = _vg_clone_pin(&ip, context.allocator)
		for &op, oi in pn.outputs do cn.outputs[oi] = _vg_clone_pin(&op, context.allocator)
		append(&dst.nodes, cn)
		loose_uid_map[pn.uid] = new_uid
	}
	for pw in prev.wires {
		nf, ok_f := loose_uid_map[pw.from_uid]
		nt, ok_t := loose_uid_map[pw.to_uid]
		if ok_f && ok_t {
			append(&dst.wires, VG_Wire{
				from_uid = nf,
				from_pin = pw.from_pin,
				to_uid   = nt,
				to_pin   = pw.to_pin,
			})
		}
	}

	// Preserve existing comments if destination has none
	if len(dst.comments) == 0 && len(prev.comments) > 0 {
		for cm in prev.comments {
			append(&dst.comments, VG_Comment_Box{
				title = _b2_clone_opt(cm.title),
				pos   = cm.pos,
				size  = cm.size,
				color = cm.color,
			})
		}
	}
	return matched_count, renamed_count
}

// =============================================================================
// Async Local Graph Layout Cache (`library/graph_layout/<fnv1a64>.bodin`)
// =============================================================================

@(private = "file")
_local_cache_fence: core.Job_Fence

@(private = "file")
_Local_Cache_Write_Args :: struct {
	cache_path: string,
	data:       []u8,
}

@(private = "file")
_run_local_cache_write_job :: proc(user_data: rawptr) {
	args := (^_Local_Cache_Write_Args)(user_data)
	def_alloc := runtime.default_allocator()
	defer if args != nil {
		if args.cache_path != "" do delete(args.cache_path, def_alloc)
		if args.data != nil      do delete(args.data, def_alloc)
		free(args, def_alloc)
	}
	if args == nil || args.cache_path == "" || len(args.data) == 0 do return
	if dir := filepath.dir(args.cache_path); dir != "" && dir != "." {
		_ = os.make_directory_all(dir)
	}
	_ = os.write_entire_file(args.cache_path, args.data)
}

vg_local_layout_cache_path :: proc(odin_abs_path: string, allocator := context.temp_allocator) -> string {
	if strings.trim_space(odin_abs_path) == "" do return ""
	norm, _ := strings.replace_all(odin_abs_path, "\\", "/", context.temp_allocator)
	norm = strings.trim_right(strings.trim_space(norm), "/")
	when ODIN_OS == .Windows {
		norm = strings.to_lower(norm, context.temp_allocator)
	}
	h := _b3_fnv1a64(transmute([]u8)norm)
	root := active_project_root()
	if root == "" {
		root = resolve_repo_root(context.temp_allocator)
	}
	if root == "" do return ""
	fname := fmt.tprintf("%016x.bodin", h)
	p, err := filepath.join({root, "library", "graph_layout", fname}, allocator)
	return err == nil ? p : ""
}

vg_save_local_layout_cache_async :: proc(odin_abs_path: string, g: ^Visual_Graph, pan: [2]f32 = {}, zoom: f32 = 1.0, wire_style: int = 0) {
	if g == nil || strings.trim_space(odin_abs_path) == "" do return
	def_alloc := runtime.default_allocator()
	cache_path := vg_local_layout_cache_path(odin_abs_path, def_alloc)
	if cache_path == "" do return
	bin := vg_serialize_bodin_v3(g, pan, zoom, wire_style, def_alloc)
	if len(bin) == 0 {
		delete(cache_path, def_alloc)
		return
	}
	args := new(_Local_Cache_Write_Args, def_alloc)
	args.cache_path = cache_path
	args.data       = bin
	core.job_dispatch(_run_local_cache_write_job, args, &_local_cache_fence, lane = .Background)
}

vg_local_layout_cache_wait_idle :: proc() {
	core.job_wait(&_local_cache_fence)
}

vg_load_local_layout_cache :: proc(odin_abs_path: string, g: ^Visual_Graph) -> (pan: [2]f32, zoom: f32, wire_style: int, applied: bool) {
	zoom = 1.0
	if g == nil || strings.trim_space(odin_abs_path) == "" do return {}, 1.0, 0, false
	cp := vg_local_layout_cache_path(odin_abs_path, context.temp_allocator)
	if cp == "" || !os.exists(cp) do return {}, 1.0, 0, false
	bdata, berr := os.read_entire_file(cp, context.temp_allocator)
	if berr != nil || !vg_is_bodin_sidecar_bytes(bdata) do return {}, 1.0, 0, false
	return vg_apply_bodin_v2_layout_overlay(g, string(bdata))
}

// Overlays saved node positions & comments from a `.bodin` sidecar (V3 binary or V2 text)
// onto an AST-lifted graph, preserving node placement even across renamed custom procedures!
vg_apply_bodin_v2_layout_overlay :: proc(g: ^Visual_Graph, raw_b2: string) -> (pan: [2]f32, zoom: f32, wire_style: int, applied: bool) {
	zoom = 1.0
	raw_bytes := transmute([]u8)raw_b2
	if g == nil || !vg_is_bodin_sidecar_bytes(raw_bytes) do return {}, 1.0, 0, false

	tmp: Visual_Graph
	defer vg_destroy_graph(&tmp)
	ok: bool
	pan, zoom, wire_style, ok = vg_parse_bodin_sidecar(&tmp, raw_bytes)
	if !ok do return {}, 1.0, 0, false

	mc, _ := vg_transfer_graph_layout_preserving_renames(g, &tmp)
	return pan, zoom, wire_style, mc > 0 || len(tmp.comments) > 0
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
// Deterministic Structural Hashers & AST Doc-Comment Extractors
// =============================================================================

@(private = "file")
_vg_hash_str :: #force_inline proc(h: u64, s: string) -> u64 {
	res := (h ~ u64(len(s))) * 1099511628211
	for b in transmute([]u8)s {
		res = (res ~ u64(b)) * 1099511628211
	}
	return res
}

@(private = "file")
_vg_hash_u64 :: #force_inline proc(h, v: u64) -> u64 {
	return (h ~ v) * 1099511628211
}

@(private = "file")
_vg_hash_f32 :: #force_inline proc(h: u64, f: f32) -> u64 {
	return _vg_hash_u64(h, u64(transmute(u32)f))
}

@(private = "file")
_vg_hash_pin :: proc(h_in: u64, p: VG_Pin_Def) -> u64 {
	h := _vg_hash_str(h_in, p.name)
	h = _vg_hash_u64(h, u64(p.pin_type))
	h = _vg_hash_u64(h, u64(p.pass_mode))
	h = _vg_hash_u64(h, p.is_addressable ? 1 : 0)
	h = _vg_hash_u64(h, p.is_array ? 1 : 0)
	h = _vg_hash_u64(h, u64(p.container_kind))
	h = _vg_hash_str(h, p.custom_type_name)
	h = _vg_hash_f32(h, p.default_f32)
	h = _vg_hash_u64(h, u64(p.default_int))
	h = _vg_hash_u64(h, u64(p.default_i64))
	h = _vg_hash_u64(h, p.default_u64)
	h = _vg_hash_u64(h, transmute(u64)p.default_f64)
	h = _vg_hash_u64(h, p.default_bool ? 1 : 0)
	h = _vg_hash_f32(h, p.default_vec2.x); h = _vg_hash_f32(h, p.default_vec2.y)
	h = _vg_hash_f32(h, p.default_vec3.x); h = _vg_hash_f32(h, p.default_vec3.y); h = _vg_hash_f32(h, p.default_vec3.z)
	h = _vg_hash_f32(h, p.default_vec4.x); h = _vg_hash_f32(h, p.default_vec4.y); h = _vg_hash_f32(h, p.default_vec4.z); h = _vg_hash_f32(h, p.default_vec4.w)
	h = _vg_hash_str(h, p.default_str)
	h = _vg_hash_u64(h, p.split_expanded ? 1 : 0)
	h = _vg_hash_str(h, p.split_parent_name)
	h = _vg_hash_str(h, p.split_field_name)
	return h
}

vg_hash_enum_decl :: proc(ed: VG_Enum_Decl) -> u64 {
	h := u64(14695981039346656037)
	h = _vg_hash_str(h, ed.name)
	h = _vg_hash_u64(h, ed.has_bitset ? 1 : 0)
	h = _vg_hash_str(h, ed.bitset_name)
	h = _vg_hash_u64(h, u64(len(ed.variants)))
	for v in ed.variants {
		h = _vg_hash_str(h, v)
	}
	return h
}

vg_hash_struct_decl :: proc(sd: VG_Struct_Decl) -> u64 {
	h := u64(14695981039346656037)
	h = _vg_hash_str(h, sd.name)
	h = _vg_hash_str(h, sd.using_parent_name)
	h = _vg_hash_u64(h, u64(len(sd.fields)))
	for f in sd.fields {
		h = _vg_hash_str(h, f.name)
		h = _vg_hash_u64(h, u64(f.pin_type))
		h = _vg_hash_u64(h, u64(f.container_kind))
		h = _vg_hash_u64(h, u64(f.fixed_len))
		h = _vg_hash_str(h, f.custom_type)
		h = _vg_hash_u64(h, f.is_hidden ? 1 : 0)
		h = _vg_hash_u64(h, f.is_odin_string ? 1 : 0)
		h = _vg_hash_f32(h, f.default_f32)
		h = _vg_hash_u64(h, u64(f.default_int))
		h = _vg_hash_u64(h, f.default_bool ? 1 : 0)
	}
	return h
}

vg_hash_variables :: proc(vars: []VG_Var_Decl) -> u64 {
	h := u64(14695981039346656037)
	h = _vg_hash_u64(h, u64(len(vars)))
	for v in vars {
		h = _vg_hash_str(h, v.name)
		h = _vg_hash_u64(h, u64(v.pin_type))
		h = _vg_hash_u64(h, v.is_array ? 1 : 0)
		h = _vg_hash_u64(h, u64(v.container_kind))
		h = _vg_hash_u64(h, u64(v.array_count))
		h = _vg_hash_u64(h, v.array_is_bounded ? 1 : 0)
		h = _vg_hash_str(h, v.custom_type_name)
		h = _vg_hash_f32(h, v.default_f32)
		h = _vg_hash_u64(h, u64(v.default_int))
		h = _vg_hash_u64(h, u64(v.default_i64))
		h = _vg_hash_u64(h, v.default_u64)
		h = _vg_hash_u64(h, transmute(u64)v.default_f64)
		h = _vg_hash_u64(h, v.default_bool ? 1 : 0)
		h = _vg_hash_str(h, v.default_str)
		h = _vg_hash_u64(h, v.instance_editable ? 1 : 0)
		h = _vg_hash_str(h, v.category)
		h = _vg_hash_str(h, v.tooltip_text)
		h = _vg_hash_f32(h, v.slider_min)
		h = _vg_hash_f32(h, v.slider_max)
		h = _vg_hash_u64(h, u64(len(v.default_f32_list)))
		for fv in v.default_f32_list {
			h = _vg_hash_f32(h, fv)
		}
	}
	return h
}

@(private = "file")
_vg_hash_node_content :: proc(h_in: u64, n: ^VG_Node) -> u64 {
	if n == nil do return h_in
	h := _vg_hash_u64(h_in, u64(n.kind))
	h = _vg_hash_str(h, n.title)
	h = _vg_hash_u64(h, n.enabled ? 1 : 0)
	h = _vg_hash_str(h, n.owner_proc)
	h = _vg_hash_u64(h, n.proc_use_odin_body ? 1 : 0)
	h = _vg_hash_str(h, n.var_name)
	h = _vg_hash_u64(h, n.var_as_ref ? 1 : 0)
	h = _vg_hash_u64(h, u64(n.math_op))
	h = _vg_hash_u64(h, n.per_object_ts ? 1 : 0)
	h = _vg_hash_str(h, n.hot_proc_target)
	h = _vg_hash_str(h, n.call_import_path)
	h = _vg_hash_str(h, n.call_import_alias)
	h = _vg_hash_str(h, n.odin_body)
	h = _vg_hash_u64(h, n.is_pure ? 1 : 0)
	h = _vg_hash_str(h, n.math_expr)
	h = _vg_hash_u64(h, u64(n.for_mode))
	h = _vg_hash_u64(h, n.loop_reverse ? 1 : 0)
	h = _vg_hash_u64(h, u64(n.sub_op))
	h = _vg_hash_str(h, n.target_var_or_type)
	h = _vg_hash_str(h, n.action_name)
	h = _vg_hash_u64(h, u64(n.trigger_edge))
	h = _vg_hash_u64(h, u64(n.input_priority))
	h = _vg_hash_u64(h, n.consume_input ? 1 : 0)
	h = _vg_hash_u64(h, n.is_look_vector ? 1 : 0)
	h = _vg_hash_u64(h, u64(n.debug_key_code))
	h = _vg_hash_str(h, n.delegate_name)
	h = _vg_hash_u64(h, u64(len(n.inputs)))
	for p in n.inputs do h = _vg_hash_pin(h, p)
	h = _vg_hash_u64(h, u64(len(n.outputs)))
	for p in n.outputs do h = _vg_hash_pin(h, p)
	return h
}

vg_hash_odin_fn_node :: proc(n: ^VG_Node) -> u64 {
	return _vg_hash_node_content(u64(14695981039346656037), n)
}

vg_hash_event_chain :: proc(g: ^Visual_Graph, root_uid: int) -> u64 {
	if g == nil || root_uid <= 0 do return 0
	uid_to_local := make(map[int]int, 16, context.temp_allocator)
	visit_uids := make([dynamic]int, 0, 16, context.temp_allocator)
	uid_to_local[root_uid] = 0
	append(&visit_uids, root_uid)

	_is_root_kind :: #force_inline proc(k: VG_Node_Kind) -> bool {
		return k == .Event_Init || k == .Event_Tick || k == .Event_Destroy || k == .Event_On_Trigger || k == .Custom_Proc_Entry
	}

	for vi := 0; vi < len(visit_uids); vi += 1 {
		u := visit_uids[vi]
		for w in g.wires {
			if w.from_uid == u && !(w.to_uid in uid_to_local) {
				if tn := vg_find_node(g, w.to_uid); tn != nil && !_is_root_kind(tn.kind) {
					uid_to_local[w.to_uid] = len(visit_uids)
					append(&visit_uids, w.to_uid)
				}
			}
			if w.to_uid == u && !(w.from_uid in uid_to_local) {
				if fn := vg_find_node(g, w.from_uid); fn != nil && !_is_root_kind(fn.kind) {
					is_exec_in := w.from_pin >= 0 && w.from_pin < len(fn.outputs) && fn.outputs[w.from_pin].pin_type == .Exec
					if !is_exec_in {
						uid_to_local[w.from_uid] = len(visit_uids)
						append(&visit_uids, w.from_uid)
					}
				}
			}
		}
	}

	h := u64(14695981039346656037)
	h = _vg_hash_u64(h, u64(len(visit_uids)))
	for u in visit_uids {
		h = _vg_hash_node_content(h, vg_find_node(g, u))
	}
	for w in g.wires {
		lf, ok_f := uid_to_local[w.from_uid]
		lt, ok_t := uid_to_local[w.to_uid]
		if ok_f && ok_t {
			h = _vg_hash_u64(h, u64(lf))
			h = _vg_hash_u64(h, u64(w.from_pin))
			h = _vg_hash_u64(h, u64(lt))
			h = _vg_hash_u64(h, u64(w.to_pin))
		}
	}
	return h
}

@(private = "file")
_vg_clean_comment_group :: proc(cg: ^ast.Comment_Group, allocator := context.temp_allocator) -> string {
	if cg == nil || len(cg.list) == 0 do return ""
	b := strings.builder_make(0, 128, context.temp_allocator)
	for tk in cg.list {
		raw := strings.trim_space(strings.trim_suffix(tk.text, "\r"))
		if raw == "" do continue
		if strings.has_prefix(raw, "/*") && strings.has_suffix(raw, "*/") && len(raw) >= 4 {
			inner := raw[2:len(raw) - 2]
			lines := strings.split_lines(inner, context.temp_allocator)
			// Skip decorative border lines and trim leading `*`
			first_non_empty := -1
			last_non_empty := -1
			cleaned_lines := make([dynamic]string, 0, len(lines), context.temp_allocator)
			for ln in lines {
				t := strings.trim_space(strings.trim_suffix(ln, "\r"))
				if strings.has_prefix(t, "*") {
					t = strings.trim_space(strings.trim_prefix(t, "*"))
				}
				append(&cleaned_lines, t)
			}
			for cl, li in cleaned_lines {
				if cl != "" {
					if first_non_empty < 0 do first_non_empty = li
					last_non_empty = li
				}
			}
			if first_non_empty >= 0 {
				for li in first_non_empty ..= last_non_empty {
					if strings.builder_len(b) > 0 do strings.write_byte(&b, '\n')
					strings.write_string(&b, cleaned_lines[li])
				}
			}
		} else if strings.has_prefix(raw, "//") {
			ln_s := strings.trim_space(strings.trim_prefix(raw, "//"))
			if strings.builder_len(b) > 0 do strings.write_byte(&b, '\n')
			strings.write_string(&b, ln_s)
		}
	}
	res := strings.trim_space(strings.to_string(b))
	return res != "" ? strings.clone(res, allocator) : ""
}

@(private = "file")
_vg_extract_decl_doc_comment :: proc(f: ^ast.File, vd: ^ast.Value_Decl, allocator := context.temp_allocator) -> string {
	if vd == nil do return ""
	if vd.docs != nil && len(vd.docs.list) > 0 {
		if s := _vg_clean_comment_group(vd.docs, allocator); s != "" do return s
	}
	if f == nil || len(f.comments) == 0 do return ""
	decl_top_line := vd.pos.line
	for a in vd.attributes {
		if a != nil && a.pos.line > 0 && a.pos.line < decl_top_line {
			decl_top_line = a.pos.line
		}
	}
	for ci := len(f.comments) - 1; ci >= 0; ci -= 1 {
		cg := f.comments[ci]
		if cg == nil || len(cg.list) == 0 do continue
		last_tok := cg.list[len(cg.list) - 1]
		cg_end_line := last_tok.pos.line
		if strings.has_prefix(last_tok.text, "/*") {
			cg_end_line += strings.count(last_tok.text, "\n")
		}
		if cg_end_line >= decl_top_line - 2 && cg_end_line < decl_top_line {
			return _vg_clean_comment_group(cg, allocator)
		}
		if cg_end_line < decl_top_line - 2 do break
	}
	return ""
}

@(private = "file")
_vg_has_non_bp_attr :: proc(attrs: []^ast.Attribute) -> bool {
	for a in attrs {
		if a == nil do continue
		for el in a.elems {
			if el == nil do continue
			name := ""
			if id, ok_id := el.derived_expr.(^ast.Ident); ok_id {
				name = id.name
			} else if fv, ok_fv := el.derived_expr.(^ast.Field_Value); ok_fv {
				if fid, ok_f := fv.field.derived_expr.(^ast.Ident); ok_f {
					name = fid.name
				}
			}
			if name != "node" && name != "bp_node" && name != "pure" && name != "event" {
				return true
			}
		}
	}
	return false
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
_odin_type_expr_to_pin :: proc(expr: ^ast.Expr, src: string, g: ^Visual_Graph) -> (pt: hot.Hot_Pin_Type, ck: VG_Container_Kind, custom: string, is_ref: bool, fixed_len: i32) {
	if expr == nil do return .Float, .Single, "", false, 0
	#partial switch e in expr.derived_expr {
	case ^ast.Pointer_Type:
		p2, c2, cu2, _, fl2 := _odin_type_expr_to_pin(e.elem, src, g)
		return p2, c2, cu2, true, fl2
	case ^ast.Array_Type:
		p2, ck2, cu2, _, _ := _odin_type_expr_to_pin(e.elem, src, g)
		if e.len == nil {
			if ck2 == .Single {
				return p2, .Slice, cu2, false, 0
			}
			// Multi-dimensional slices like `[][]f32`: preserve exact raw Odin type below!
		} else if bl, ok_l := e.len.derived_expr.(^ast.Basic_Lit); ok_l {
			if p2 == .Float && ck2 == .Single {
				if bl.tok.text == "2" do return .Vec2, .Single, "", false, 0
				if bl.tok.text == "3" do return .Vec3, .Single, "", false, 0
				if bl.tok.text == "4" do return .Vec4, .Single, "", false, 0
			}
			if ck2 == .Single {
				flen, ok_len := strconv.parse_int(bl.tok.text)
				return p2, .Fixed_Array, cu2, false, ok_len ? i32(flen) : 0
			}
		} else if ck2 == .Single {
			return p2, .Fixed_Array, cu2, false, 0
		}
	case ^ast.Dynamic_Array_Type:
		p2, _, cu2, _, _ := _odin_type_expr_to_pin(e.elem, src, g)
		return p2, .Dynamic_Array, cu2, false, 0
	case ^ast.Ident:
		switch e.name {
		case "f32":     return .Float, .Single, "", false, 0
		case "f64":     return .F64, .Single, "", false, 0
		case "i32", "int": return .Int, .Single, "", false, 0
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
		if g != nil && vg_find_enum_decl(g, e.name) != nil {
			return .Enum_U8, .Single, e.name, false, 0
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
			ed.lifted_hash = vg_hash_enum_decl(ed)
			append(&tmp_g.enums, ed)
		} else if st, is_st := vd.values[0].derived_expr.(^ast.Struct_Type); is_st {
			is_state_struct := id.name == "State" || strings.has_suffix(id.name, "_Blueprint_State") || strings.has_suffix(id.name, "_State")
			if is_state_struct {
				if st.fields != nil {
					for fld in st.fields.list {
						if fld == nil do continue
						pt, ck, cust, _, flen := _odin_type_expr_to_pin(fld.type, parse_src, &tmp_g)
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
								array_count       = int(flen),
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
						pt, ck, cust, _, flen := _odin_type_expr_to_pin(fld.type, parse_src, &tmp_g)
						for nm in fld.names {
							nid, ok_n := nm.derived_expr.(^ast.Ident)
							if !ok_n do continue
							append(&sd.fields, VG_Struct_Field{
								name           = strings.clone(nid.name),
								pin_type       = pt,
								container_kind = ck,
								fixed_len      = flen,
								custom_type    = _b2_clone_opt(cust),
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
				_, _, cust, is_ref, _ := _odin_type_expr_to_pin(pf.type, parse_src, &tmp_g)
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
			if ev_n := vg_find_node(&tmp_g, ev_uid); ev_n != nil {
				ev_n.code_authored = true
				ev_n.doc_comment = _vg_extract_decl_doc_comment(&f, vd, context.allocator)
			}
			append(&event_roots, ev_uid)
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
					pt, ck, cust, is_ref, _ := _odin_type_expr_to_pin(pf.type, parse_src, &tmp_g)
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
					pt, ck, cust, _, _ := _odin_type_expr_to_pin(rf.type, parse_src, &tmp_g)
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
			fn.odin_body            = strings.clone(body_txt)
			fn.is_pure              = is_pure_attr
			fn.code_authored        = true
			fn.has_rich_odin_syntax = pl.type.calling_convention != nil || pl.type.generic || len(vd.names) > 1 || _vg_has_non_bp_attr(vd.attributes[:])
			fn.doc_comment          = _vg_extract_decl_doc_comment(&f, vd, context.allocator)
			fn.lifted_hash          = vg_hash_odin_fn_node(fn)
		}
	}

	lifted_anything := len(tmp_g.structs) > 0 || len(tmp_g.enums) > 0 || len(tmp_g.variables) > 0 || len(tmp_g.nodes) > 0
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

// Replaces ONLY the `{ ... }` block interior of the named top-level `proc` declaration
// inside `existing_odin`, preserving leading doc comments (`/* ... */` / `//`),
// `@(...)` attributes, calling conventions (`proc "c"`), `$T` generic parameters, and signature byte-for-byte.
vg_patch_odin_proc_body_only :: proc(
	existing_odin: string,
	decl_name:     string,
	new_body:      string,
	allocator := context.temp_allocator,
) -> (patched: string, ok: bool) {
	if strings.trim_space(existing_odin) == "" || decl_name == "" {
		return strings.clone(existing_odin, allocator), false
	}

	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	a_alloc := mem.dynamic_arena_allocator(&arena)

	safe_src, depth_ok := odin_prepare_src_for_safe_parse(existing_odin, "patch_body.odin", a_alloc, _silent_b2_parse_err)
	if !depth_ok do return strings.clone(existing_odin, allocator), false

	f := ast.File{src = safe_src, fullpath = "patch_body.odin"}
	p := parser.Parser{err = _silent_b2_parse_err, warn = _silent_b2_parse_err, flags = {.Optional_Semicolons}}

	prev_a := context.allocator
	context.allocator = a_alloc
	_ = parser.parse_file(&p, &f)
	context.allocator = prev_a

	for decl in f.decls {
		if decl == nil do continue
		vd, is_vd := decl.derived_stmt.(^ast.Value_Decl)
		if !is_vd || len(vd.names) == 0 || len(vd.values) == 0 do continue
		id, is_id := vd.names[0].derived_expr.(^ast.Ident)
		if !is_id || id.name != decl_name do continue
		pl, is_pl := vd.values[0].derived_expr.(^ast.Proc_Lit)
		if !is_pl || pl.body == nil do continue
		blk, ok_b := pl.body.derived_stmt.(^ast.Block_Stmt)
		if !ok_b do continue

		b_start := clamp(blk.open.offset + 1, 0, len(existing_odin))
		b_end   := clamp(blk.close.offset, b_start, len(existing_odin))

		body_b := strings.builder_make(0, len(new_body) + 32, context.temp_allocator)
		trimmed := strings.trim_space(new_body)
		if trimmed == "" {
			strings.write_byte(&body_b, '\n')
		} else {
			strings.write_byte(&body_b, '\n')
			for raw_ln in strings.split_lines(trimmed, context.temp_allocator) {
				ln := strings.trim_right(strings.trim_suffix(raw_ln, "\r"), " \t")
				if ln == "" {
					strings.write_byte(&body_b, '\n')
				} else {
					strings.write_byte(&body_b, '\t')
					strings.write_string(&body_b, ln)
					strings.write_byte(&body_b, '\n')
				}
			}
		}
		return strings.concatenate({existing_odin[:b_start], strings.to_string(body_b), existing_odin[b_end:]}, allocator), true
	}
	return strings.clone(existing_odin, allocator), false
}
