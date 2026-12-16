package visual_script

// Visual Script Studio: .bodin asset discovery, live bidirectional sync & sandbox hot-swap.

import "base:runtime"
import "core:fmt"
import "core:mem"
import "core:odin/ast"
import "core:os"
import "core:path/filepath"
import "core:slice"
import "core:strconv"
import "core:strings"
import "core:time"
import cs "haati:editor/code_studio"
import nc "haati:editor/node_canvas"
import "haati:editor/widgets"
import wnd "haati:editor/window"
import "haati:engine"
import hot "haati:engine/hot_api"
import im "haati:external/odin-imgui"

@(private)
_vs_resolve_graph_path :: proc(graph_rel_path: string, allocator := context.temp_allocator) -> string {
	if graph_rel_path == "" do return ""
	if filepath.is_abs(graph_rel_path) {
		out, _ := strings.clone(graph_rel_path, allocator)
		return out
	}
	if proj_root := engine.active_project_root(); proj_root != "" {
		norm_g, _ := strings.replace_all(graph_rel_path, "\\", "/", context.temp_allocator)
		is_engine_prefixed := strings.has_prefix(norm_g, "haati/") ||
			strings.has_prefix(norm_g, "packages/") ||
			strings.has_prefix(norm_g, "plugins/") ||
			strings.has_prefix(norm_g, "core_components/")
		proj_cand, _ := filepath.join({proj_root, norm_g}, context.temp_allocator)
		if !is_engine_prefixed || os.exists(proj_cand) {
			out, _ := strings.clone(proj_cand, allocator)
			return out
		}
	}
	repo_root := engine.resolve_repo_root(context.temp_allocator)
	repo_cand, _ := filepath.join({repo_root, graph_rel_path}, context.temp_allocator)
	if os.exists(repo_cand) {
		out, _ := strings.clone(repo_cand, allocator)
		return out
	}
	haati_cand, _ := filepath.join({repo_root, "haati", graph_rel_path}, context.temp_allocator)
	if os.exists(haati_cand) {
		out, _ := strings.clone(haati_cand, allocator)
		return out
	}
	if proj_root := engine.active_project_root(); proj_root != "" {
		proj_cand, _ := filepath.join({proj_root, graph_rel_path}, allocator)
		return proj_cand
	}
	out, _ := strings.clone(repo_cand, allocator)
	return out
}

@(private = "file")
_strip_bodin_marker_lines :: proc(src: string, allocator := context.temp_allocator) -> string {
	sb := strings.builder_make(0, len(src), allocator)
	for raw_ln in strings.split_lines(src, context.temp_allocator) {
		ln := strings.trim_suffix(raw_ln, "\r")
		trimmed := strings.trim_space(ln)
		if trimmed == engine.BODIN_GENERATED_BEGIN || trimmed == engine.BODIN_GENERATED_END {
			continue
		}
		strings.write_string(&sb, ln)
		strings.write_byte(&sb, '\n')
	}
	return strings.trim_right_space(strings.to_string(sb))
}

@(private = "file")
_ast_node_slice :: #force_inline proc(src: string, node: ^ast.Node) -> string {
	if node == nil do return ""
	s := node.pos.offset
	e := node.end.offset
	if s < 0 || e < s || e > len(src) do return ""
	return strings.trim_space(src[s:e])
}

@(private = "package")
_map_odin_type_str_to_pin :: proc(raw_t: string, g: ^engine.Visual_Graph) -> (pt: hot.Hot_Pin_Type, custom: string, ok: bool) {
	t := strings.trim_space(raw_t)
	if t == "" do return .Float, "", false
	if idx := strings.last_index_byte(t, '.'); idx >= 0 && strings.has_prefix(t, "hot.") {
		if t == "hot.Hot_Entity" do return .Entity, "", true
	}
	switch t {
	case "f32":                     return .Float, "", true
	case "f16", "f16le", "f16be", "f32le", "f32be":
		return .Float, t, true
	case "f64", "f64le", "f64be":   return .F64, (t == "f64" ? "" : t), true
	case "i32":                     return .Int, "", true
	case "int":                     return .Int64, "int", true
	case "i64":                     return .Int64, "", true
	case "i128", "rune":            return .Int64, t, true
	case "u8", "byte":              return .U8, (t == "byte" ? "byte" : ""), true
	case "i8":                      return .I8, "", true
	case "u16":                     return .U16, "", true
	case "i16":                     return .I16, "", true
	case "u32":                     return .U32, "", true
	case "u64":                     return .U64, "", true
	case "uint", "uintptr", "u128": return .U64, t, true
	case "bool":                    return .Bool, "", true
	case "b8", "b16", "b32", "b64": return .Bool, t, true
	case "string", "cstring":       return .String, (t == "string" ? "string" : ""), true
	case "rawptr":                  return .Raw_Ptr, "", true
	case "Gameplay_Tag", "Hot_Gameplay_Tag", "hot.Hot_Gameplay_Tag", "engine.Gameplay_Tag":
		return .Gameplay_Tag, "", true
	case "[2]f32":                  return .Vec2, "", true
	case "[3]f32":                  return .Vec3, "", true
	case "[3]u8":                   return .Vec3, "[3]u8", true
	case "[4]f32":                  return .Vec4, "", true
	case "Hot_Entity", "Transform_Handle", "engine.Transform_Handle":
		return .Entity, (t == "engine.Transform_Handle" ? t : ""), true
	}
	if strings.has_prefix(t, "bit_set[") {
		return .BitSet_U8, t, true
	}
	if strings.has_prefix(t, "^") || strings.has_prefix(t, "[^]") {
		return .Raw_Ptr, t, true
	}
	if g != nil {
		for ed in g.enums {
			if ed.name == t do return .Enum_U8, ed.name, true
			if ed.has_bitset && ed.bitset_name == t do return .BitSet_U8, ed.name, true
		}
		for sd in g.structs {
			if sd.name == t do return .Struct_Val, sd.name, true
		}
		for bf in g.bit_fields {
			if bf.name == t do return .Struct_Val, bf.name, true
		}
	}
	// Accept ANY valid Odin type expression verbatim (`quaternion128`, `matrix[4, 4]f32`,
	// `[4][4]f32`, `engine.Color`, `map[string]f32`, user-defined or catalog types)!
	return .Struct_Val, t, true
}

// Returns an explicit red `UNSAFE:` warning for low-level Odin features (rawptr, slices, by-ref pointers)
// explaining exactly how improper usage can corrupt heap memory or crash the engine.
bp_unsafe_tooltip_warning :: proc(
	pt:        hot.Hot_Pin_Type,
	ck:        engine.VG_Container_Kind,
	by_ref:    bool,
	node_kind: engine.VG_Node_Kind = .Event_Init,
	sub_op:    int = 0,
) -> cstring {
	if pt == .Raw_Ptr {
		return "Untyped 64-bit memory address (`rawptr`). Dereferencing nil (< 0x10000) or unmapped addresses faults immediately; casting to a larger struct or writing after pool/array relocation overwrites adjacent heap headers (0xC0000374) and can bypass sandbox checks to crash Haati."
	}
	if ck == .Slice {
		return "Non-owning `{data, len}` slice view (`[]T`). Holding a slice across `append()` reallocation, saving a sub-slice into a stack local `[N]T`, or indexing past `len` after freeing backing storage yields a dangling pointer to reused RAM."
	}
	if by_ref || (node_kind == .Array_Op && engine.VG_Array_Op_Mode(sub_op) == .Get_Ref) {
		return "Direct mutable address (`^T`) into caller/blackboard memory. Storing this pointer past entity destruction or dynamic-array reallocation dereferences invalidated memory."
	}
	if node_kind == .Array_Op && engine.VG_Array_Op_Mode(sub_op) == .Sub_Slice {
		return "Returns a non-owning sub-slice into the backing array. Reallocating or clearing that array before reading the slice leaves a dangling view."
	}
	return nil
}

// Parses all Zone-1 Odin enums, bit_sets, and ALL structs from `user_zone` into `g` as
// non-serialized `code_authored` metadata so multiple Zone-1 structs work seamlessly in graphs!
sync_bodin_user_ast_into_graph :: proc(g: ^engine.Visual_Graph, user_zone: string) {
	if g == nil do return
	prev_alloc := context.allocator
	if g == &_vs.graph {
		context.allocator = runtime.default_allocator()
	}
	defer context.allocator = prev_alloc

	// Remove previous `code_authored` entries cleanly
	for ei := len(g.enums) - 1; ei >= 0; ei -= 1 {
		if !g.enums[ei].code_authored do continue
		engine.vg_destroy_enum_decl(&g.enums[ei])
		ordered_remove(&g.enums, ei)
	}
	for si := len(g.structs) - 1; si >= 0; si -= 1 {
		if !g.structs[si].code_authored do continue
		sd := g.structs[si]
		if sd.name != "" do delete(sd.name)
		if sd.using_parent_name != "" do delete(sd.using_parent_name)
		if sd.using_field_name != "" do delete(sd.using_field_name)
		for f in sd.fields {
			if f.name != "" do delete(f.name)
			if f.custom_type != "" do delete(f.custom_type)
		}
		delete(sd.fields)
		ordered_remove(&g.structs, si)
	}

	if strings.trim_space(user_zone) == "" do return

	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)

	f, _, _ := cs.parse_odin_in_arena(user_zone, "bodin_zone1.odin", false, &arena)
	if len(f.decls) == 0 do return

	// Pass 1: Enums & Struct name stubs (so sibling/self field types resolve regardless of order)
	_Parsed_Zone1_Struct :: struct {
		name: string,
		line: int,
		st:   ^ast.Struct_Type,
	}
	struct_decls := make([dynamic]_Parsed_Zone1_Struct, 0, 8, context.temp_allocator)

	for decl in f.decls {
		vd, is_vd := decl.derived.(^ast.Value_Decl)
		if !is_vd || vd.is_mutable || len(vd.names) == 0 || len(vd.values) == 0 do continue
		id, is_id := vd.names[0].derived_expr.(^ast.Ident)
		if !is_id || id.name == "" do continue

		#partial switch v in vd.values[0].derived_expr {
		case ^ast.Enum_Type:
			already := false
			for &ex in g.enums do if ex.name == id.name { already = true; break }
			if already do continue
			bt_s := v.base_type != nil ? strings.trim_space(_ast_node_slice(user_zone, v.base_type)) : ""
			ed := engine.VG_Enum_Decl{
				name          = strings.clone(id.name),
				backing_type  = bt_s != "" ? strings.clone(bt_s) : "",
				code_authored = true,
				source_line   = vd.pos.line,
			}
			for ev in v.fields {
				ev_raw := _ast_node_slice(user_zone, ev)
				ev_nm := ev_raw
				ev_val := ""
				if eq := strings.index_byte(ev_raw, '='); eq > 0 {
					ev_nm = strings.trim_space(ev_raw[:eq])
					ev_val = strings.trim_space(ev_raw[eq + 1:])
				}
				if ev_nm != "" {
					append(&ed.variants, strings.clone(ev_nm))
					append(&ed.variant_values, strings.clone(ev_val))
				}
			}
			append(&g.enums, ed)

		case ^ast.Bit_Set_Type:
			elem_nm := strings.trim_space(_ast_node_slice(user_zone, v.elem))
			bs_bt := v.underlying != nil ? strings.trim_space(_ast_node_slice(user_zone, v.underlying)) : ""
			for &ed in g.enums {
				if ed.name == elem_nm && !ed.has_bitset {
					ed.has_bitset = true
					if ed.bitset_name != "" do delete(ed.bitset_name)
					ed.bitset_name = strings.clone(id.name)
					if bs_bt != "" {
						if ed.bitset_backing_type != "" do delete(ed.bitset_backing_type)
						ed.bitset_backing_type = strings.clone(bs_bt)
					}
				}
			}

		case ^ast.Struct_Type:
			already := false
			for &sx in g.structs do if sx.name == id.name { already = true; break }
			if !already {
				append(&g.structs, engine.VG_Struct_Decl{
					name          = strings.clone(id.name),
					code_authored = true,
					source_line   = vd.pos.line,
				})
				append(&struct_decls, _Parsed_Zone1_Struct{name = id.name, line = vd.pos.line, st = v})
			}
		}
	}

	// Pass 2: Populate fields onto each newly discovered Zone-1 struct!
	for entry in struct_decls {
		if entry.st == nil || entry.st.fields == nil do continue
		target_sd: ^engine.VG_Struct_Decl = nil
		for &sd in g.structs {
			if sd.code_authored && sd.name == entry.name {
				target_sd = &sd
				break
			}
		}
		if target_sd == nil do continue

		for fld in entry.st.fields.list {
			if fld.type == nil do continue
			ft_txt := _ast_node_slice(user_zone, fld.type)
			if .Using in fld.flags {
				if target_sd.using_parent_name == "" && ft_txt != "" && ft_txt != entry.name {
					target_sd.using_parent_name = strings.clone(ft_txt)
					if len(fld.names) > 0 {
						if nid, ok_un := fld.names[0].derived_expr.(^ast.Ident); ok_un && nid.name != "" && nid.name != "_" {
							target_sd.using_field_name = strings.clone(nid.name)
						}
					}
				}
				continue
			}
			ft_trimmed := strings.trim_space(ft_txt)
			is_odin_str := ft_trimmed == "string"
			tag_txt := fld.tag.kind != .Invalid ? fld.tag.text : ""
			has_hide_tag := tag_txt != "" && (strings.contains(tag_txt, "hide") || strings.contains(tag_txt, `inspect:"-"`))
			f_ck := engine.VG_Container_Kind.Single
			f_flen: i32 = 0
			pt, custom, mapped := _map_odin_type_str_to_pin(ft_trimmed, g)
			if !mapped {
				if strings.has_prefix(ft_trimmed, "[]") {
					f_ck = .Slice
					pt, custom, mapped = _map_odin_type_str_to_pin(strings.trim_space(ft_trimmed[2:]), g)
				} else if strings.has_prefix(ft_trimmed, "[dynamic]") {
					f_ck = .Dynamic_Array
					pt, custom, mapped = _map_odin_type_str_to_pin(strings.trim_space(ft_trimmed[9:]), g)
				} else if strings.has_prefix(ft_trimmed, "[") {
					if rb := strings.index_byte(ft_trimmed, ']'); rb > 0 && rb + 1 < len(ft_trimmed) {
						f_ck = .Fixed_Array
						if n_val, n_ok := strconv.parse_int(strings.trim_space(ft_trimmed[1:rb])); n_ok {
							f_flen = i32(n_val)
						}
						pt, custom, mapped = _map_odin_type_str_to_pin(strings.trim_space(ft_trimmed[rb + 1:]), g)
					}
				}
			}
			if !mapped do continue
			for fn in fld.names {
				fid, fok := fn.derived_expr.(^ast.Ident)
				if !fok || fid.name == "" || fid.name == "_" do continue
				append(&target_sd.fields, engine.VG_Struct_Field{
					name           = strings.clone(fid.name),
					pin_type       = pt,
					container_kind = f_ck,
					fixed_len      = f_flen,
					custom_type    = (custom != "" && custom != "string") ? strings.clone(custom) : "",
					is_hidden      = strings.has_prefix(fid.name, "_") || has_hide_tag,
					is_odin_string = is_odin_str || (pt == .String && custom == "string"),
				})
			}
		}
	}

	// Keep Make_Struct / Break_Struct pins synchronized whenever Zone-1 structs change (remapping & pruning stale wires).
	for &gn in g.nodes {
		if gn.kind != .Make_Struct && gn.kind != .Break_Struct do continue
		for &sd in g.structs {
			if sd.name == gn.target_var_or_type {
				old_in, old_out := _vs_snapshot_node_pins(&gn)
				engine.vg_sync_struct_node_pins(g, &gn, sd.name)
				_vs_remap_and_prune_wires_after_reconfig_in_graph(g, gn.uid, old_in, old_out)
				break
			}
		}
	}
}

@(private = "package")
_free_vg_var_decl :: proc(v: ^engine.VG_Var_Decl) {
	if v == nil do return
	if v.name != "" do delete(v.name)
	if v.custom_type_name != "" do delete(v.custom_type_name)
	if v.default_str != "" do delete(v.default_str)
	if v.category != "" do delete(v.category)
	if v.tooltip_text != "" do delete(v.tooltip_text)
	delete(v.default_f32_list)
}

@(private)
_sync_var_nodes_pins :: proc(g: ^engine.Visual_Graph, var_name: string, pt: hot.Hot_Pin_Type, ck: engine.VG_Container_Kind, custom_type: string) {
	if g == nil || var_name == "" do return
	is_arr := ck != .Single
	touched := make(map[int]bool, 4, context.temp_allocator)
	for &nd in g.nodes {
		if nd.var_name != var_name do continue
		if nd.kind == .Get_Variable {
			for pi := len(nd.outputs) - 1; pi >= 0; pi -= 1 {
				if nd.outputs[pi].split_expanded {
					engine.vg_recombine_split_pin(g, nd.uid, true, pi)
				}
			}
			for &op in nd.outputs {
				op.pin_type       = pt
				op.is_array       = is_arr
				op.container_kind = ck
				if op.custom_type_name != custom_type {
					if op.custom_type_name != "" do delete(op.custom_type_name)
					op.custom_type_name = custom_type != "" ? strings.clone(custom_type) : ""
				}
			}
			touched[nd.uid] = true
		} else if nd.kind == .Set_Variable {
			if len(nd.inputs) > 1 && nd.inputs[1].split_expanded {
				engine.vg_recombine_split_pin(g, nd.uid, false, 1)
			}
			if len(nd.outputs) > 1 && nd.outputs[1].split_expanded {
				engine.vg_recombine_split_pin(g, nd.uid, true, 1)
			}
			if len(nd.inputs) > 1 {
				nd.inputs[1].pin_type       = pt
				nd.inputs[1].is_array       = is_arr
				nd.inputs[1].container_kind = ck
				if nd.inputs[1].custom_type_name != custom_type {
					if nd.inputs[1].custom_type_name != "" do delete(nd.inputs[1].custom_type_name)
					nd.inputs[1].custom_type_name = custom_type != "" ? strings.clone(custom_type) : ""
				}
			}
			if len(nd.outputs) > 1 {
				nd.outputs[1].pin_type       = pt
				nd.outputs[1].is_array       = is_arr
				nd.outputs[1].container_kind = ck
				if nd.outputs[1].custom_type_name != custom_type {
					if nd.outputs[1].custom_type_name != "" do delete(nd.outputs[1].custom_type_name)
					nd.outputs[1].custom_type_name = custom_type != "" ? strings.clone(custom_type) : ""
				}
			}
			touched[nd.uid] = true
		}
	}
	if len(touched) > 0 {
		for wi := len(g.wires) - 1; wi >= 0; wi -= 1 {
			w := g.wires[wi]
			if !touched[w.from_uid] && !touched[w.to_uid] do continue
			sn := engine.vg_find_node(g, w.from_uid)
			dn := engine.vg_find_node(g, w.to_uid)
			if sn == nil || dn == nil || w.from_pin < 0 || w.from_pin >= len(sn.outputs) || w.to_pin < 0 || w.to_pin >= len(dn.inputs) {
				ordered_remove(&g.wires, wi)
				continue
			}
			if ok_c, _ := engine.vg_can_connect_pins(sn.outputs[w.from_pin], dn.inputs[w.to_pin]); !ok_c {
				ordered_remove(&g.wires, wi)
			}
		}
	}
}

// Synchronizes Zone-1 enums/structs, `<CleanName>_Blueprint_State` variables, `Make_Struct`/`Break_Struct`
// pins, and Zone-2 `_node_<Name>_<uid>_body` bodies from full `.bodin` source (RAM tab or disk) into `g`.
sync_bodin_source_into_graph :: proc(g: ^engine.Visual_Graph, raw_bodin_src: string) -> (changed: bool) {
	if g == nil || strings.trim_space(raw_bodin_src) == "" do return false
	prev_alloc := context.allocator
	if g == &_vs.graph {
		context.allocator = runtime.default_allocator()
	}
	defer context.allocator = prev_alloc

	// V3 clean `.odin` script path (no legacy `@BODIN_GRAPH_V1` / `_Blueprint_State` wrapper):
	// Lift into a staging graph first (Syntax-Error Hold!) and preserve existing node layout overlay!
	is_legacy_v1 := strings.contains(raw_bodin_src, engine.BODIN_GRAPH_BEGIN) ||
		strings.contains(raw_bodin_src, "/* @BODIN_GRAPH_V1") ||
		strings.contains(raw_bodin_src, "_Blueprint_State")
	if !is_legacy_v1 {
		is_active := (g == &_vs.graph)
		pan_v  := is_active ? [2]f32{_vs.canvas.pan.x, _vs.canvas.pan.y} : [2]f32{}
		zoom_v := is_active ? _vs.canvas.zoom : f32(1.0)
		ws_v   := is_active ? int(_vs.canvas.wire_style) : 0
		saved_b3 := engine.vg_serialize_bodin_v3(g, pan_v, zoom_v, ws_v, context.temp_allocator)
		g_name := g.name != "" ? strings.clone(g.name, context.temp_allocator) : "custom_graph"
		staged_g: engine.Visual_Graph
		diags, lift_ok := engine.vg_lift_odin_source_to_graph(&staged_g, raw_bodin_src, g_name, context.temp_allocator)
		if !lift_ok || len(diags) > 0 {
			engine.vg_destroy_graph(&staged_g)
			return false
		}
		if len(saved_b3) > 0 {
			_, _, _, _ = engine.vg_apply_bodin_v2_layout_overlay(&staged_g, string(saved_b3))
		}
		if is_active {
			_vs_cancel_wire_and_pin_drop()
		}
		engine.vg_destroy_graph(g)
		g^ = staged_g
		if is_active {
			_sync_graph_to_canvas_comments()
			_vs.preview_bb.initialized = false
			_vs.last_synced_graph_hash = _compute_visual_graph_code_hash(g)
		}
		return true
	}

	// 1. Sync Zone-1 enums, bitsets, structs, and Make_Struct/Break_Struct pins
	if z1, has_z1 := engine.vg_extract_bodin_user_zone(raw_bodin_src, context.temp_allocator); has_z1 {
		sync_bodin_user_ast_into_graph(g, z1)
	}

	// Trim trailing `@BODIN_GRAPH_V1` JSON comment section before AST parse
	parse_src := raw_bodin_src
	if g_idx := strings.index(parse_src, engine.BODIN_GRAPH_BEGIN); g_idx >= 0 {
		parse_src = parse_src[:g_idx]
	} else if c_idx := strings.index(parse_src, "/* @BODIN_GRAPH_V1"); c_idx >= 0 {
		parse_src = parse_src[:c_idx]
	}

	clean_name := sanitize_odin_ident(g.name != "" ? g.name : "custom_graph", context.temp_allocator)
	state_struct_name := fmt.tprintf("%s_Blueprint_State", clean_name)

	// 2. Sync `<CleanName>_Blueprint_State :: struct { ... }` fields <-> `g.variables`
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	pf, _, _ := cs.parse_odin_in_arena(parse_src, "bodin_full_sync.odin", false, &arena)

	state_ast: ^ast.Struct_Type = nil
	for decl in pf.decls {
		vd, is_vd := decl.derived.(^ast.Value_Decl)
		if !is_vd || vd.is_mutable || len(vd.names) == 0 || len(vd.values) == 0 do continue
		if id, is_id := vd.names[0].derived_expr.(^ast.Ident); is_id && id.name == state_struct_name {
			if st_v, is_st := vd.values[0].derived_expr.(^ast.Struct_Type); is_st {
				state_ast = st_v
				break
			}
		}
	}

	if state_ast != nil && state_ast.fields != nil {
		_Parsed_Var :: struct {
			name:        string,
			pt:          hot.Hot_Pin_Type,
			ck:          engine.VG_Container_Kind,
			array_count: int,
			custom_type: string,
			editable:    bool,
		}
		specs := make([dynamic]_Parsed_Var, 0, len(state_ast.fields.list), context.temp_allocator)
		for fld in state_ast.fields.list {
			if fld.type == nil do continue
			if .Using in fld.flags do continue
			ft_txt := strings.trim_space(_ast_node_slice(parse_src, fld.type))
			if ft_txt == "" do continue

			ck := engine.VG_Container_Kind.Single
			arr_cnt := 0
			pt, custom, mapped := _map_odin_type_str_to_pin(ft_txt, g)
			if !mapped {
				if strings.has_prefix(ft_txt, "[]") {
					ck = .Slice
					pt, custom, mapped = _map_odin_type_str_to_pin(strings.trim_space(ft_txt[2:]), g)
				} else if strings.has_prefix(ft_txt, "[dynamic]") {
					ck = .Dynamic_Array
					pt, custom, mapped = _map_odin_type_str_to_pin(strings.trim_space(ft_txt[9:]), g)
				} else if strings.has_prefix(ft_txt, "[") {
					if rb := strings.index_byte(ft_txt, ']'); rb > 0 && rb + 1 < len(ft_txt) {
						ck = .Fixed_Array
						if n_val, nok := strconv.parse_int(strings.trim_space(ft_txt[1:rb])); nok && n_val > 0 {
							arr_cnt = n_val
						}
						pt, custom, mapped = _map_odin_type_str_to_pin(strings.trim_space(ft_txt[rb + 1:]), g)
					}
				}
			}
			if !mapped do continue

			tag_txt := fld.tag.kind != .Invalid ? fld.tag.text : ""
			has_hide := tag_txt != "" && (strings.contains(tag_txt, "hide") || strings.contains(tag_txt, `inspect:"-"`))
			for fn in fld.names {
				fid, fok := fn.derived_expr.(^ast.Ident)
				if !fok || fid.name == "" || fid.name == "_" || fid.name == "_reserved" do continue
				append(&specs, _Parsed_Var{
					name        = fid.name,
					pt          = pt,
					ck          = ck,
					array_count = arr_cnt,
					custom_type = custom,
					editable    = !strings.has_prefix(fid.name, "_") && !has_hide,
				})
			}
		}

		spec_names := make(map[string]bool, len(specs) + 4, context.temp_allocator)
		for sp in specs {
			spec_names[sp.name] = true
		}

		// Remove deleted variables
		removed_vars := false
		for vi := len(g.variables) - 1; vi >= 0; vi -= 1 {
			clean_vn := sanitize_odin_ident(g.variables[vi].name, context.temp_allocator)
			if !(clean_vn in spec_names) && !(g.variables[vi].name in spec_names) {
				_free_vg_var_decl(&g.variables[vi])
				ordered_remove(&g.variables, vi)
				changed = true
				removed_vars = true
			}
		}
		if removed_vars && g == &_vs.graph {
			if _vs.selected_var_idx >= len(g.variables) do _vs.selected_var_idx = -1
			_vs.rename_target_var      = -1
			_vs.preview_bb.initialized = false
		}

		// Update existing & append newly added variables
		for sp in specs {
			found_idx := -1
			for &ev, ei in g.variables {
				if ev.name == sp.name || sanitize_odin_ident(ev.name, context.temp_allocator) == sp.name {
					found_idx = ei
					break
				}
			}
			if found_idx >= 0 {
				v := &g.variables[found_idx]
				var_changed := false
				if v.pin_type != sp.pt {
					v.pin_type = sp.pt
					var_changed = true
				}
				if engine.vg_resolve_container_kind(v^) != sp.ck {
					v.container_kind   = sp.ck
					v.is_array         = sp.ck != .Single
					v.array_is_bounded = sp.ck == .Bounded_Array
					var_changed = true
				}
				if (sp.ck == .Fixed_Array || sp.ck == .Bounded_Array) && sp.array_count > 0 && v.array_count != sp.array_count {
					v.array_count = sp.array_count
					var_changed = true
				}
				if v.custom_type_name != sp.custom_type {
					if v.custom_type_name != "" do delete(v.custom_type_name)
					v.custom_type_name = sp.custom_type != "" ? strings.clone(sp.custom_type) : ""
					var_changed = true
				}
				if v.instance_editable != sp.editable {
					v.instance_editable = sp.editable
					changed = true
				}
				if var_changed {
					changed = true
					_sync_var_nodes_pins(g, v.name, v.pin_type, sp.ck, v.custom_type_name)
				}
			} else {
				append(&g.variables, engine.VG_Var_Decl{
					name              = strings.clone(sp.name),
					pin_type          = sp.pt,
					is_array          = sp.ck != .Single,
					container_kind    = sp.ck,
					array_count       = sp.array_count,
					array_is_bounded  = sp.ck == .Bounded_Array,
					custom_type_name  = sp.custom_type != "" ? strings.clone(sp.custom_type) : "",
					instance_editable = sp.editable,
					category          = strings.clone("Default"),
					slider_min        = 0.0,
					slider_max        = 10.0,
				})
				changed = true
			}
		}
	}

	// 3. Sync Zone-2 `_node_<CleanName>_<uid>_body` edits into Odin_Function_Node bodies
	for &nd in g.nodes {
		if nd.kind != .Odin_Function_Node do continue
		proc_nm := fmt.tprintf("_node_%s_%d_body", clean_name, nd.uid)
		if sliced, sok := cs.slice_odin_procedure(parse_src, proc_nm, context.temp_allocator); sok {
			stripped := _strip_node_body_boilerplate(sliced.body_text, &nd, g, context.temp_allocator)
			if stripped != strings.trim_right_space(nd.odin_body) {
				if nd.odin_body != "" do delete(nd.odin_body)
				nd.odin_body = strings.clone(stripped)
				changed = true
			}
		}
	}
	return changed
}

@(private = "file")
_strip_node_body_boilerplate :: proc(sliced_body: string, n: ^engine.VG_Node, g: ^engine.Visual_Graph, allocator := context.temp_allocator) -> string {
	lines := strings.split_lines(sliced_body, context.temp_allocator)
	out := make([dynamic]string, 0, len(lines), context.temp_allocator)

	for ln, li in lines {
		cr := strings.trim_suffix(ln, "\r")
		tr := strings.trim_space(cr)
		if li < 8 {
			if tr == "using math" || tr == "using linalg" || tr == "_ = api; _ = self; _ = bp; _ = dt" {
				continue
			}
			is_pin_supp := false
			if strings.has_prefix(tr, "_ = ") {
				pname_sup := strings.trim_space(tr[4:])
				for p in n.inputs {
					if p.pin_type != .Exec && sanitize_odin_ident(p.name, context.temp_allocator) == pname_sup {
						is_pin_supp = true
						break
					}
				}
			}
			if is_pin_supp do continue
		}
		append(&out, cr)
	}
	// Trim single synthetic trailing `return` inserted by transpiler if original node body didn't end with one
	if len(out) > 0 && strings.trim_space(out[len(out) - 1]) == "return" && !strings.has_suffix(strings.trim_right_space(n.odin_body), "return") {
		pop(&out)
	}
	_ = g
	return strings.trim_right_space(strings.join(out[:], "\n", allocator))
}

@(private)
_sync_bodin_file_edits_and_hot_swap :: proc(abs_path: string, trigger_hotswap: bool) {
	if abs_path == "" do return
	norm_in, _ := strings.replace_all(abs_path, "\\", "/", context.temp_allocator)
	lower_in := strings.to_lower(norm_in, context.temp_allocator)

	// Resolve clean V3 `.odin` + sibling `.bodin` pair (retired legacy V1 `_mhgraph_generated.odin` hook!)
	odin_path  := norm_in
	bodin_path := norm_in
	if strings.has_suffix(lower_in, ".bodin") {
		odin_path = fmt.tprintf("%s.odin", norm_in[:len(norm_in) - 6])
	} else if strings.has_suffix(lower_in, ".odin") {
		bodin_path = fmt.tprintf("%s.bodin", norm_in[:len(norm_in) - 5])
	} else {
		return
	}

	raw_txt := ""
	if open_s, is_open := cs.get_open_tab_text(odin_path, context.temp_allocator); is_open {
		raw_txt = open_s
	} else if data, err := os.read_entire_file(odin_path, context.temp_allocator); err == nil {
		raw_txt = string(data)
	}
	if strings.trim_space(raw_txt) == "" do return

	cur_abs, _ := strings.replace_all(_vs_resolve_graph_path(_vs.graph_rel_path, context.temp_allocator), "\\", "/", context.temp_allocator)
	cur_odin := strings.has_suffix(strings.to_lower(cur_abs, context.temp_allocator), ".bodin") ? fmt.tprintf("%s.odin", cur_abs[:len(cur_abs) - 6]) : cur_abs
	is_active_graph := strings.equal_fold(norm_in, cur_abs) || strings.equal_fold(odin_path, cur_odin)

	prev_a := context.allocator
	context.allocator = runtime.default_allocator()
	defer context.allocator = prev_a

	tg: ^engine.Visual_Graph
	tmp_g: engine.Visual_Graph
	use_tmp := false
	if is_active_graph {
		bodin_async_sync_cancel()
		tg = &_vs.graph
	} else {
		if os.exists(bodin_path) {
			_ = engine.vg_load_from_file(&tmp_g, bodin_path)
		}
		tg = &tmp_g
		use_tmp = true
	}
	defer if use_tmp do engine.vg_destroy_graph(&tmp_g)

	// Lift clean `.odin` edits into a staging graph first so syntax errors NEVER overwrite `_vs.graph`
	// or corrupt the `.bodin` binary sidecar on disk (enforces Syntax-Error Hold!).
	saved_b3 := engine.vg_serialize_bodin_v3(tg, is_active_graph ? [2]f32{_vs.canvas.pan.x, _vs.canvas.pan.y} : [2]f32{}, is_active_graph ? _vs.canvas.zoom : f32(1.0), is_active_graph ? int(_vs.canvas.wire_style) : 0, context.temp_allocator)
	g_name := tg.name != "" ? strings.clone(tg.name, context.temp_allocator) : strings.trim_suffix(filepath.base(odin_path), ".odin")
	staged_g: engine.Visual_Graph
	diags, lift_ok := engine.vg_lift_odin_source_to_graph(&staged_g, raw_txt, g_name, context.temp_allocator)
	if !lift_ok || len(diags) > 0 {
		engine.vg_destroy_graph(&staged_g)
		return
	}
	if len(saved_b3) > 0 {
		_, _, _, _ = engine.vg_apply_bodin_v2_layout_overlay(&staged_g, string(saved_b3))
	}
	if is_active_graph {
		_vs_cancel_wire_and_pin_drop()
	}
	engine.vg_destroy_graph(tg)
	tg^ = staged_g

	// Persist updated V3 binary `.bodin` sidecar atomically (jailed to active project when open!)
	if engine.path_is_writable_in_active_project(bodin_path) {
		pan_v := is_active_graph ? [2]f32{_vs.canvas.pan.x, _vs.canvas.pan.y} : [2]f32{}
		zoom_v := is_active_graph ? _vs.canvas.zoom : f32(1.0)
		ws_v := is_active_graph ? int(_vs.canvas.wire_style) : 0
		b3_bytes := engine.vg_serialize_bodin_v3(tg, pan_v, zoom_v, ws_v, context.temp_allocator)
		if len(b3_bytes) > 0 {
			_ = engine.os_write_file_atomic(bodin_path, b3_bytes)
		}
	}
	engine.vg_mark_graph_live_override(bodin_path)
	engine.visual_script_invalidate_cached_graph(bodin_path)
	if is_active_graph {
		_vs.last_edit_origin = .Text_Tab
		raw_h := vg_hash_normalized_odin_src(raw_txt)
		_vs.last_g2c_written_hash  = raw_h
		_vs.last_seen_sib_tab_hash = raw_h
		_vs.last_synced_graph_hash = _compute_visual_graph_code_hash(&_vs.graph)
		_sync_graph_to_canvas_comments()
		_vs.preview_bb.initialized = false
		_vs.dirty_unbaked = false
		engine.vg_mark_graph_live_override(_vs.graph_rel_path)
		engine.visual_script_invalidate_cached_graph(_vs.graph_rel_path)
		_sync_ide_blueprint_context()
		if trigger_hotswap {
			_ = compile_in_ram_only()
		}
	}
}

@(private)
_on_bodin_sandbox_hotswap :: proc(abs_path: string, ram_src: string) -> bool {
	if ram_src == "" || _vs.graph_rel_path == "" do return false
	norm_in, _ := strings.replace_all(abs_path, "\\", "/", context.temp_allocator)
	cur_raw := _vs_resolve_graph_path(_vs.graph_rel_path, context.temp_allocator)
	cur_abs, _ := strings.replace_all(cur_raw, "\\", "/", context.temp_allocator)
	sib_raw := engine.vg_bodin_sibling_odin_path(cur_raw, context.temp_allocator)
	sib_abs, _ := strings.replace_all(sib_raw, "\\", "/", context.temp_allocator)

	if strings.equal_fold(norm_in, cur_abs) {
		bodin_async_sync_cancel()
		if !sync_bodin_source_into_graph(&_vs.graph, ram_src) {
			return false
		}
		return compile_in_ram_only()
	}
	if sib_abs != "" && strings.equal_fold(norm_in, sib_abs) {
		bodin_async_sync_cancel()
		if !sync_bodin_source_into_graph(&_vs.graph, ram_src) {
			return false
		}
		return compile_in_ram_only()
	}
	return false
}

@(private)
_ensure_bodin_backed_without_clobbering :: proc() -> string {
	if _vs.graph_rel_path == "" {
		prev_alloc := context.allocator
		context.allocator = runtime.default_allocator()
		if _vs.graph.name == "" do _vs.graph.name = strings.clone("new_blueprint")
		clean := sanitize_odin_ident(_vs.graph.name, context.temp_allocator)
		_vs.graph_rel_path = strings.clone(fmt.tprintf("assets/scripts/%s.bodin", clean != "" ? clean : "new_blueprint"))
		_vs.dirty_unbaked  = true
		context.allocator  = prev_alloc
	}
	abs_p := _vs_resolve_graph_path(_vs.graph_rel_path, context.temp_allocator)
	sib_odin := engine.vg_bodin_sibling_odin_path(abs_p, context.temp_allocator)
	// Never auto-write files outside the active project folder (e.g. engine demo scripts opened read-only).
	if !engine.path_is_writable_in_active_project(abs_p) {
		return os.exists(sib_odin) ? sib_odin : abs_p
	}

	is_v2 := os.exists(sib_odin)
	if !is_v2 && os.exists(abs_p) {
		if raw, err := os.read_entire_file(abs_p, context.temp_allocator); err == nil && engine.vg_is_bodin_sidecar_bytes(raw) {
			is_v2 = true
		}
	}

	// Pure `.odin` / V2 (`.odin` + `.bodin` layout) path: NEVER write legacy V1 JSON!
	if _vs.pure_odin_mode {
		if !os.exists(sib_odin) {
			if _, ok_po := save_pure_odin_only(&_vs.graph, _vs.graph_rel_path, "", {_vs.canvas.pan.x, _vs.canvas.pan.y}, _vs.canvas.zoom, int(_vs.canvas.wire_style)); ok_po {
				prev_alloc := context.allocator
				context.allocator = runtime.default_allocator()
				if _vs.last_baked_odin != "" do delete(_vs.last_baked_odin)
				_vs.last_baked_odin = strings.clone(sib_odin)
				_vs.dirty_unbaked   = false
				context.allocator   = prev_alloc
				_rescan_blueprint_assets()
				_sync_ide_blueprint_context()
			}
		}
		return os.exists(sib_odin) ? sib_odin : abs_p
	}

	if !is_v2 || !os.exists(sib_odin) {
		if _, _, ok_v2 := save_bodin_v2_clean_pair(&_vs.graph, _vs.graph_rel_path, "", {_vs.canvas.pan.x, _vs.canvas.pan.y}, _vs.canvas.zoom, int(_vs.canvas.wire_style)); ok_v2 {
			prev_alloc := context.allocator
			context.allocator = runtime.default_allocator()
			if _vs.last_baked_odin != "" do delete(_vs.last_baked_odin)
			_vs.last_baked_odin = strings.clone(sib_odin)
			_vs.dirty_unbaked   = false
			context.allocator   = prev_alloc
			_rescan_blueprint_assets()
			_sync_ide_blueprint_context()
		}
	}
	return os.exists(sib_odin) ? sib_odin : abs_p
}

// Ensures the active Blueprint is backed cleanly on disk (never overwriting V2 `.bodin` with V1 Chimera)
// and returns the canonical script path (`.odin` for V2, `.bodin` for legacy V1).
ensure_active_blueprint_script_path :: proc() -> string {
	if !_vs.initialized do return ""
	return _ensure_bodin_backed_without_clobbering()
}

@(private)
_jump_to_bodin_line :: proc(line: int) {
	_enter_full_odin_script_mode()
	abs_p := _vs_resolve_graph_path(_vs.graph_rel_path, context.temp_allocator)
	sib_o := engine.vg_bodin_sibling_odin_path(abs_p, context.temp_allocator)
	target_p := (sib_o != "" && os.exists(sib_o)) ? sib_o : abs_p
	if target_p != "" {
		cs.open_file_in_studio(target_p, max(line, 1))
	}
}

@(private)
_find_bodin_proc_line :: proc(proc_name: string) -> int {
	if proc_name == "" do return 0
	abs_p := _vs_resolve_graph_path(_vs.graph_rel_path, context.temp_allocator)
	sib_o := engine.vg_bodin_sibling_odin_path(abs_p, context.temp_allocator)
	target_p := (sib_o != "" && os.exists(sib_o)) ? sib_o : abs_p
	if target_p == "" do return 0
	src := ""
	if open_s, is_open := cs.get_open_tab_text(target_p, context.temp_allocator); is_open {
		src = open_s
	} else if data, err := os.read_entire_file(target_p, context.temp_allocator); err == nil {
		src = string(data)
	}
	if src == "" do return 0
	for sym in cs.extract_odin_outline_symbols(src, context.temp_allocator) {
		if sym.name == proc_name do return sym.line
	}
	return 0
}

// Syncs Blueprint Variables, Custom Procedures, and `using` namespaces into `code_studio` Autocomplete!
@(private)
_sync_ide_blueprint_context :: proc() {
	vars  := make([dynamic]cs.Scoped_Pin_Badge, 0, len(_vs.graph.variables), context.temp_allocator)
	procs := make([dynamic]string, 0, 8, context.temp_allocator)
	for v in _vs.graph.variables {
		append(&vars, cs.Scoped_Pin_Badge{
			name      = v.name,
			odin_type = engine.vg_var_odin_type_ex(&_vs.graph, v, context.temp_allocator),
			pass_mode = .By_Reference,
			is_output = false,
		})
	}
	for n in _vs.graph.nodes {
		if n.kind == .Custom_Proc_Entry && n.hot_proc_target != "" {
			append(&procs, n.hot_proc_target)
		}
	}
	cs.set_blueprint_autocomplete_context(vars[:], procs[:], _vs.graph.using_spaces[:])
}

@(private)
_on_scoped_using_toggle :: proc(space_id: string, user_ptr: rawptr) -> string {
	_ = user_ptr
	vs_push_undo()
	engine.vg_toggle_using_space(&_vs.graph, space_id)
	_vs.dirty_unbaked = true
	_sync_ide_blueprint_context()
	if _vs.selected_node_uid > 0 {
		if n := engine.vg_find_node(&_vs.graph, _vs.selected_node_uid); n != nil && n.kind == .Odin_Function_Node {
			return build_scoped_node_signature(n, &_vs.graph, context.temp_allocator)
		}
	}
	return ""
}

@(private)
_on_scoped_using_query :: proc(space_id: string, _user_ptr: rawptr) -> bool {
	return engine.vg_has_using_space(&_vs.graph, space_id)
}

@(private = "file")
_scan_blueprint_dir_recursive :: proc(
	base_abs:  string,
	rel_root:  string,
	res:       ^[dynamic]string,
	seen:      ^map[string]bool,
	allocator: runtime.Allocator,
) {
	h, err := os.open(base_abs)
	if err != nil do return
	defer os.close(h)
	entries, rerr := os.read_dir(h, -1, context.temp_allocator)
	if rerr != nil do return
	for e in entries {
		if e.name == "" || e.name[0] == '.' do continue
		child_abs, _ := filepath.join({base_abs, e.name}, context.temp_allocator)
		child_rel := rel_root != "" ? fmt.tprintf("%s/%s", rel_root, e.name) : e.name
		if e.type == .Directory {
			_scan_blueprint_dir_recursive(child_abs, child_rel, res, seen, allocator)
		} else if strings.has_suffix(e.name, ".bodin") || strings.has_suffix(e.name, ".odin") {
			// Skip `.odin` sibling when a `.bodin` pair already exists in the same folder so dropdown stays clean
			if strings.has_suffix(e.name, ".odin") {
				sib_bodin := engine.vg_odin_sibling_bodin_path(child_abs, context.temp_allocator)
				if os.exists(sib_bodin) do continue
			}
			if !seen^[child_rel] {
				seen^[strings.clone(child_rel, context.temp_allocator)] = true
				append(res, strings.clone(child_rel, allocator))
			}
		}
	}
}

// Returns the live in-RAM graph currently open in Blueprint Studio when `graph_path` matches it.
get_live_graph_if_open :: proc(graph_path: string) -> ^engine.Visual_Graph {
	if _vs.graph_rel_path == "" || graph_path == "" do return nil
	norm_in, _ := strings.replace_all(strings.trim_space(graph_path), "\\", "/", context.temp_allocator)
	norm_cur, _ := strings.replace_all(strings.trim_space(_vs.graph_rel_path), "\\", "/", context.temp_allocator)
	if strings.equal_fold(norm_in, norm_cur) do return &_vs.graph
	abs_in := _vs_resolve_graph_path(norm_in, context.temp_allocator)
	abs_cur := _vs_resolve_graph_path(norm_cur, context.temp_allocator)
	abs_in, _ = strings.replace_all(abs_in, "\\", "/", context.temp_allocator)
	abs_cur, _ = strings.replace_all(abs_cur, "\\", "/", context.temp_allocator)
	if abs_in != "" && strings.equal_fold(abs_in, abs_cur) do return &_vs.graph
	return nil
}

list_blueprint_assets_for_roots :: proc(proj_root: string, repo_root: string, allocator := context.allocator) -> []string {
	res := make([dynamic]string, allocator)
	seen := make(map[string]bool, 16, context.temp_allocator)
	Scan_Root :: struct { abs, rel: string }
	roots := make([dynamic]Scan_Root, context.temp_allocator)
	if proj_root != "" {
		for sub in ([3]string{"assets", "Scripts", "scripts"}) {
			if d, err := filepath.join({proj_root, sub}, context.temp_allocator); err == nil && os.exists(d) {
				// Avoid duplicate root walks on case-insensitive filesystems (e.g. Windows Scripts vs scripts)
				norm_d, _ := strings.replace_all(d, "\\", "/", context.temp_allocator)
				low_d := strings.to_lower(norm_d, context.temp_allocator)
				dup := false
				for ex in roots {
					ex_n, _ := strings.replace_all(ex.abs, "\\", "/", context.temp_allocator)
					if strings.to_lower(ex_n, context.temp_allocator) == low_d {
						dup = true
						break
					}
				}
				if !dup {
					append(&roots, Scan_Root{d, sub})
				}
			}
		}
	} else {
		for sd in ([?]string{"assets/scripts", "haati/assets/scripts"}) {
			if d, err := filepath.join({repo_root, sd}, context.temp_allocator); err == nil {
				append(&roots, Scan_Root{d, "assets/scripts"})
			}
		}
	}
	for rt in roots {
		_scan_blueprint_dir_recursive(rt.abs, rt.rel, &res, &seen, allocator)
	}
	slice.sort(res[:])
	return res[:]
}

@(private = "file")
_bp_assets_cache:       [dynamic]string
@(private = "file")
_bp_assets_cache_root:  string
@(private = "file")
_bp_assets_cache_tick:  time.Tick
@(private = "file")
_bp_assets_cache_valid: bool

list_blueprint_assets :: proc(allocator := context.allocator) -> []string {
	return list_blueprint_assets_for_roots(engine.active_project_root(), engine.resolve_repo_root(context.temp_allocator), allocator)
}

invalidate_blueprint_assets_cache :: proc() {
	_bp_assets_cache_valid = false
}

clear_blueprint_assets_cache :: proc() {
	prev_alloc := context.allocator
	context.allocator = runtime.default_allocator()
	defer context.allocator = prev_alloc
	for s in _bp_assets_cache do delete(s)
	delete(_bp_assets_cache)
	if _bp_assets_cache_root != "" do delete(_bp_assets_cache_root)
	_bp_assets_cache       = nil
	_bp_assets_cache_root  = ""
	_bp_assets_cache_tick  = {}
	_bp_assets_cache_valid = false
}

list_blueprint_assets_cached :: proc(allocator := context.temp_allocator, force_refresh := false, ttl_sec: f64 = 2.0) -> []string {
	proj_root := engine.active_project_root()
	cache_hit := !force_refresh &&
		_bp_assets_cache_valid &&
		_bp_assets_cache_root == proj_root &&
		time.duration_seconds(time.tick_since(_bp_assets_cache_tick)) < ttl_sec

	if !cache_hit {
		listed := list_blueprint_assets_for_roots(proj_root, engine.resolve_repo_root(context.temp_allocator), context.temp_allocator)
		{
			prev_alloc := context.allocator
			context.allocator = runtime.default_allocator()
			defer context.allocator = prev_alloc
			for s in _bp_assets_cache do delete(s)
			clear(&_bp_assets_cache)
			for s in listed {
				append(&_bp_assets_cache, strings.clone(s))
			}
			if _bp_assets_cache_root != "" {
				delete(_bp_assets_cache_root)
				_bp_assets_cache_root = ""
			}
			if proj_root != "" {
				_bp_assets_cache_root = strings.clone(proj_root)
			}
		}
		_bp_assets_cache_tick  = time.tick_now()
		_bp_assets_cache_valid = true
	}

	if len(_bp_assets_cache) == 0 do return nil
	out := make([]string, len(_bp_assets_cache), allocator)
	for s, i in _bp_assets_cache {
		out[i] = strings.clone(s, allocator)
	}
	return out
}
@(private = "file")
_init_empty_scratch_graph :: proc(g: ^engine.Visual_Graph) {
	if g == nil do return
	engine.vg_destroy_graph(g)
	g^ = {
		name     = strings.clone("new_blueprint"),
		domain   = .Gameplay_Ability,
		next_uid = 1,
	}
	for sp in ([3]string{"self", "hot", "math"}) {
		append(&g.using_spaces, strings.clone(sp))
	}
	_ = engine.vg_add_node(g, .Event_Init, {60, 80})
	_ = engine.vg_add_node(g, .Event_Tick, {60, 240})
	engine.vg_infer_missing_owner_procs(g)
}

@(private = "file")
_pick_most_recent_blueprint :: proc(paths: []string) -> string {
	if len(paths) == 0 do return ""
	best := paths[0]
	best_ns: i64 = -1
	for rel in paths {
		abs_p := _vs_resolve_graph_path(rel, context.temp_allocator)
		if abs_p == "" || !os.exists(abs_p) do continue
		if info, sterr := os.stat(abs_p, context.temp_allocator); sterr == nil {
			if info.modification_time._nsec > best_ns {
				best_ns = info.modification_time._nsec
				best = rel
			}
		}
	}
	return best
}

@(private = "file")
_on_cs_semantic_rename :: proc(file_path, _old_name, _new_name: string) {
	if !_vs.initialized || _vs.graph_rel_path == "" do return
	abs_p := _vs_resolve_graph_path(_vs.graph_rel_path, context.temp_allocator)
	sib_odin := engine.vg_bodin_sibling_odin_path(abs_p, context.temp_allocator)
	if sib_odin == "" do return
	if open_ram, sib_is_open := cs.get_open_tab_text(sib_odin, context.temp_allocator); sib_is_open {
		if !strings.contains(open_ram, engine.BODIN_GENERATED_BEGIN) {
			g_name := _vs.graph.name != "" ? _vs.graph.name : "blueprint"
			bodin_async_sync_notify_edit(sib_odin, g_name, open_ram, &_vs.graph, immediate = true)
			_vs.async_sync_dirty_rev = cs.dirty_tabs_revision()
			_ = file_path
		}
	}
}

@(private = "file")
_on_cs_live_state_hover :: proc(ident, receiver: string, allocator: mem.Allocator) -> (string, bool) {
	if !_vs.initialized || ident == "" do return "", false
	if receiver != "" && receiver != "st" && receiver != "bp" && receiver != "self" {
		return "", false
	}
	bb, _ := _active_debug_bb()
	if bb == nil do return "", false
	for v, vi in _vs.graph.variables {
		if v.name == ident && vi < len(bb.slots) {
			return strings.clone(_format_live_slot(bb.slots[vi]), allocator), true
		}
	}
	return "", false
}

@(private = "file")
_list_blueprints_for_se :: proc(allocator: mem.Allocator) -> []string {
	return list_blueprint_assets_cached(allocator)
}

@(private)
_rescan_blueprint_assets :: proc() {
	invalidate_blueprint_assets_cache()
	prev_alloc := context.allocator
	context.allocator = runtime.default_allocator()
	defer context.allocator = prev_alloc
	for s in _vs.discovered_graphs do delete(s)
	clear(&_vs.discovered_graphs)
	listed := list_blueprint_assets_cached(context.temp_allocator, force_refresh = true)
	for s in listed {
		append(&_vs.discovered_graphs, strings.clone(s))
	}
}

@(private = "file")
_vs_startup_restore_path: string

// Sets the Blueprint/Odin script path persisted from `editor_settings.json` to restore
// automatically when Blueprint Studio initializes on startup.
set_startup_blueprint_path :: proc(rel_path: string) {
	prev_alloc := context.allocator
	context.allocator = runtime.default_allocator()
	defer context.allocator = prev_alloc
	if _vs_startup_restore_path != "" {
		delete(_vs_startup_restore_path)
		_vs_startup_restore_path = ""
	}
	trimmed := strings.trim_space(rel_path)
	if trimmed != "" {
		_vs_startup_restore_path = strings.clone(trimmed)
	}
}

// Returns the currently open Blueprint/Odin script path for session persistence.
active_blueprint_path :: proc() -> string {
	if !_vs.initialized do return _vs_startup_restore_path
	return _vs.graph_rel_path
}

@(private = "file")
_on_input_actions_mutated :: proc(old_name, new_name, odin_path: string) {
	if _vs.initialized && old_name != "" && new_name != "" && old_name != new_name {
		prev_a := context.allocator
		context.allocator = runtime.default_allocator()
		dirty := false
		for &n in _vs.graph.nodes {
			if (n.kind == .Bind_Input_Action || n.kind == .Unbind_Input_Action) && strings.equal_fold(n.action_name, old_name) {
				if n.action_name != "" do delete(n.action_name)
				n.action_name = strings.clone(new_name)
				if n.title != "" do delete(n.title)
				n.title = strings.clone(fmt.tprintf("%s Input Action (%s)", n.kind == .Bind_Input_Action ? "Bind" : "Unbind", new_name))
				dirty = true
			} else if n.kind == .Make_Array && (n.target_var_or_type == "hot.Hot_Input_Desc" || n.target_var_or_type == "Hot_Input_Desc") {
				for &inp in n.inputs {
					act_s, tp_s, ed_v, pri_v, msk_v, pt_v := engine.vg_parse_input_desc_row(inp.default_str)
					if strings.equal_fold(act_s, old_name) {
						msk_expr := engine.vg_parse_input_desc_row_mask_expr(inp.default_str)
						new_row := engine.vg_format_input_desc_row(new_name, tp_s, ed_v, pri_v, msk_v, pt_v, runtime.default_allocator(), mask_expr = msk_expr)
						if inp.default_str != "" do delete(inp.default_str)
						inp.default_str = new_row
						dirty = true
					}
				}
			}
		}
		context.allocator = prev_a
		if dirty {
			_vs.dirty_unbaked = true
			_sync_ide_blueprint_context()
		}
	}
	if odin_path != "" {
		if raw, err := os.read_entire_file(odin_path, context.temp_allocator); err == nil && len(raw) > 0 {
			cs.upsert_open_tab_ram_text(odin_path, string(raw), mark_dirty = false)
		}
	}
	engine.proc_catalog_refresh_async()
}

ensure_visual_script_init :: proc(auto_open_project_bp := true) {
	if _vs.initialized do return
	prev_alloc := context.allocator
	context.allocator = runtime.default_allocator()
	defer context.allocator = prev_alloc
	_vs.initialized             = true
	_vs.auto_bake_on_save       = true
	_vs.show_all_subgraph_nodes = true
	_vs.selected_var_idx          = -1
	_vs.selected_struct_idx       = -1
	_vs.selected_struct_field_idx = -1
	_vs.sf_edit_target_st         = -1
	_vs.sf_edit_target_fi         = -1
	_vs.rename_target_var         = -1
	nc.canvas_init(&_vs.canvas)
	_vs.canvas.wire_style = nc.global_wire_style
	_vs.new_var_type        = i32(hot.Hot_Pin_Type.Float)
	_vs.new_pin_type        = i32(hot.Hot_Pin_Type.Float)
	_vs.new_proc_param_type = i32(hot.Hot_Pin_Type.Float)
	_vs.show_my_bp_panel    = true
	_vs.show_details_panel  = true
	_vs.show_code_panel     = true
	_vs.last_compile_ok     = true

	engine.visual_script_live_editor_hook         = _live_editor_hook
	engine.visual_script_live_event_hook          = _live_editor_event_hook
	engine.visual_script_live_callback_hook       = _live_callback_hook
	engine.visual_script_live_gameplay_event_hook = _live_gameplay_event_hook
	cs.set_scoped_using_hooks(_on_scoped_using_toggle, _on_scoped_using_query)
	cs.register_bodin_save_hook(_sync_bodin_file_edits_and_hot_swap)
	cs.register_bodin_sandbox_hook(_on_bodin_sandbox_hotswap)
	cs.set_semantic_rename_hook(_on_cs_semantic_rename)
	cs.set_live_state_hover_provider(_on_cs_live_state_hover)
	cs.set_blueprint_search_hooks(_list_blueprints_for_se, open_blueprint_in_studio)
	engine.input_actions_set_editor_sync_hook(_on_input_actions_mutated)
	bodin_async_sync_init()
	_rescan_blueprint_assets()

	opened_existing := false
	if auto_open_project_bp {
		// 1. Prefer the exact Blueprint/Odin script open before the last shutdown
		if _vs_startup_restore_path != "" {
			if _load_blueprint_into_studio_internal(_vs_startup_restore_path) {
				opened_existing = true
			}
		}
		// 2. Otherwise step through the full opener on the most recently modified discovered script
		if !opened_existing && len(_vs.discovered_graphs) > 0 {
			best_rel := _pick_most_recent_blueprint(_vs.discovered_graphs[:])
			if best_rel != "" && _load_blueprint_into_studio_internal(best_rel) {
				opened_existing = true
			}
		}
	}
	if !opened_existing {
		_init_empty_scratch_graph(&_vs.graph)
		_vs.graph_rel_path = ""
		_sync_graph_to_canvas_comments()
		if len(_vs.graph.nodes) > 0 {
			_vs.selected_node_uid = _vs.graph.nodes[0].uid
			nc.canvas_set_selected(&_vs.canvas, 0, true)
		}
		_sync_ide_blueprint_context()
	}
}

shutdown_visual_script_studio :: proc() {
	widgets.package_catalog_tree_destroy(&_vs.pkg_tree)
	engine.vg_local_layout_cache_wait_idle()
	clear_blueprint_assets_cache()
	bodin_async_sync_shutdown()
	if _vs_startup_restore_path != "" {
		delete(_vs_startup_restore_path, runtime.default_allocator())
		_vs_startup_restore_path = ""
	}
	if !_vs.initialized do return
	engine.visual_script_live_editor_hook         = nil
	engine.visual_script_live_event_hook          = nil
	engine.visual_script_live_callback_hook       = nil
	engine.visual_script_live_gameplay_event_hook = nil
	prev_alloc := context.allocator
	context.allocator = runtime.default_allocator()
	defer context.allocator = prev_alloc
	vs_clear_undo()
	delete(_vs.undo_stack)
	delete(_vs.redo_stack)
	engine.vg_destroy_clipboard(&_vs.clipboard)
	_vs_cancel_wire_and_pin_drop()
	engine.vg_destroy_graph(&_vs.graph)
	nc.canvas_destroy(&_vs.canvas)
	delete(_vs.node_err_cache)
	vs_bubble_shift_map_destroy(&_vs.bubble_shifts)
	delete(_vs.pending_relayout_bubbles)
	_vs.pending_relayout_bubbles = nil
	delete(_vs.pin_row_offsets)
	if _vs.compile_block_err     != "" do delete(_vs.compile_block_err)
	if _vs.lift_diag_summary     != "" do delete(_vs.lift_diag_summary)
	engine.vg_destroy_blackboard(&_vs.preview_bb)
	if _vs.graph_rel_path        != "" do delete(_vs.graph_rel_path)
	if _vs.last_baked_odin       != "" do delete(_vs.last_baked_odin)
	if _vs.active_struct_target  != "" do delete(_vs.active_struct_target)
	if _vs.ram_zone1_override    != "" do delete(_vs.ram_zone1_override)
	if _vs.scratchpad_seeded_for    != "" do delete(_vs.scratchpad_seeded_for)
	if _vs.clean_preview_cached_dir != "" do delete(_vs.clean_preview_cached_dir)
	if _vs.clean_preview_cached_pkg != "" do delete(_vs.clean_preview_cached_pkg)
	if _vs.async_sync_last_path     != "" do delete(_vs.async_sync_last_path)
	if _vs.pending_switch_path      != "" do delete(_vs.pending_switch_path)
	if _vs.pending_new_name         != "" do delete(_vs.pending_new_name)
	if _vs.pending_new_dir          != "" do delete(_vs.pending_new_dir)
	if _vs.picker_preview_has_node {
		engine.vg_destroy_node(&_vs.picker_preview_node)
		_vs.picker_preview_has_node = false
	}
	if _vs.picker_preview_pkg != "" do delete(_vs.picker_preview_pkg)
	if _vs.picker_preview_sig != "" do delete(_vs.picker_preview_sig)
	if _vs.picker_preview_doc != "" do delete(_vs.picker_preview_doc)
	cs.scratchpad_destroy(&_vs.scratchpad)
	cs.scratchpad_destroy(&_vs.clean_preview_sp)
	for s in _vs.discovered_graphs do delete(s)
	delete(_vs.discovered_graphs)
	_vs = {}
}

// Core step-by-step loader shared by BOTH startup restoration and manual `open_blueprint_in_studio`:
// lifts `.odin` / V3 `.bodin` / V2 `.bodin` / V1 `.bodin`, restores pan/zoom/wire_style, and
// immediately opens the sibling `.odin` file in Code Studio so syntax highlighting & editing are live.
@(private = "file")
_load_blueprint_into_studio_internal :: proc(graph_rel_path: string) -> bool {
	if graph_rel_path == "" do return false
	abs_p := _vs_resolve_graph_path(graph_rel_path, context.temp_allocator)
	open_ram, has_open_tab := cs.get_open_tab_text(abs_p, context.temp_allocator)
	if !os.exists(abs_p) && !(has_open_tab && strings.trim_space(open_ram) != "") {
		return false
	}
	prev_alloc := context.allocator
	context.allocator = runtime.default_allocator()
	defer context.allocator = prev_alloc
	loaded := false
	applied_saved_view := false
	lifted_diags: []engine.VG_Lift_Diagnostic
	low_abs := strings.to_lower(abs_p, context.temp_allocator)
	canon_rel := graph_rel_path
	if strings.has_suffix(low_abs, ".odin") {
		sib_b2 := engine.vg_odin_sibling_bodin_path(abs_p, context.temp_allocator)
		has_sib_b2 := sib_b2 != "" && os.exists(sib_b2)
		_vs.pure_odin_mode = !has_sib_b2
		canon_rel = has_sib_b2 ? engine.vg_odin_sibling_bodin_path(graph_rel_path, context.temp_allocator) : graph_rel_path

		// Fault-tolerant recursive read of ANY plain `.odin` script (never writes to disk on open!)
		src_odin := (has_open_tab && strings.trim_space(open_ram) != "") ? open_ram : ""
		if src_odin == "" && os.exists(abs_p) {
			if raw_o, oerr := os.read_entire_file(abs_p, context.temp_allocator); oerr == nil {
				src_odin = string(raw_o)
			}
		}
		base_nm := strings.trim_suffix(filepath.base(abs_p), ".odin")
		if strings.trim_space(src_odin) != "" {
			if len(src_odin) > 24576 {
				// Keep huge engine/plugin `.odin` files non-blocking via background AST worker
				_vs_cancel_wire_and_pin_drop()
				engine.vg_destroy_graph(&_vs.graph)
				_vs.graph.name = strings.clone(base_nm)
				engine.vg_ensure_default_spaces(&_vs.graph)
				bodin_async_sync_notify_edit(abs_p, base_nm, src_odin, nil, immediate = true)
				_vs.async_sync_dirty_rev = cs.dirty_tabs_revision()
				loaded = true
			} else {
				lifted_diags, loaded = engine.vg_lift_odin_source_to_graph(&_vs.graph, src_odin, base_nm, context.temp_allocator)
				if has_sib_b2 {
					if bdata, berr := os.read_entire_file(sib_b2, context.temp_allocator); berr == nil && engine.vg_is_bodin_sidecar_bytes(bdata) {
						if loaded {
							pan_v2, zoom_v2, ws_v2, applied := engine.vg_apply_bodin_v2_layout_overlay(&_vs.graph, string(bdata))
							if applied {
								_vs.canvas.pan = {pan_v2.x, pan_v2.y}
								if zoom_v2 > 0.1 do _vs.canvas.zoom = zoom_v2
								if ws_v2 >= 0 && ws_v2 <= 4 do _vs.canvas.wire_style = nc.Canvas_Wire_Style(ws_v2)
								applied_saved_view = true
							}
						} else {
							pan_v2, zoom_v2, ws_v2, ok_v2 := engine.vg_parse_bodin_sidecar(&_vs.graph, bdata)
							loaded = ok_v2
							if ok_v2 {
								_vs.canvas.pan = {pan_v2.x, pan_v2.y}
								if zoom_v2 > 0.1 do _vs.canvas.zoom = zoom_v2
								if ws_v2 >= 0 && ws_v2 <= 4 do _vs.canvas.wire_style = nc.Canvas_Wire_Style(ws_v2)
								applied_saved_view = true
							}
						}
					}
				} else if loaded {
					pan_c, zoom_c, ws_c, applied_c := engine.vg_load_local_layout_cache(abs_p, &_vs.graph)
					if applied_c {
						_vs.canvas.pan = {pan_c.x, pan_c.y}
						if zoom_c > 0.1 do _vs.canvas.zoom = zoom_c
						if ws_c >= 0 && ws_c <= 4 do _vs.canvas.wire_style = nc.Canvas_Wire_Style(ws_c)
						applied_saved_view = true
					}
				}
			}
		} else if has_open_tab || os.exists(abs_p) {
			// Newly created or empty `.odin` file -> open clean empty Visual Graph instead of staying stuck on old graph!
			_vs_cancel_wire_and_pin_drop()
			engine.vg_destroy_graph(&_vs.graph)
			_vs.graph.name = strings.clone(base_nm)
			engine.vg_ensure_default_spaces(&_vs.graph)
			loaded = true
		}
	} else {
		_vs.pure_odin_mode = false
		sib_o := engine.vg_bodin_sibling_odin_path(abs_p, context.temp_allocator)
		sib_ram, has_sib_tab := cs.get_open_tab_text(sib_o, context.temp_allocator)
		sib_disk := ""
		if os.exists(sib_o) {
			if raw_so, so_err := os.read_entire_file(sib_o, context.temp_allocator); so_err == nil {
				sib_disk = string(raw_so)
			}
		}
		sib_newer := false
		if has_sib_tab && strings.trim_space(sib_ram) != "" && vg_hash_normalized_odin_src(sib_ram) != vg_hash_normalized_odin_src(sib_disk) {
			sib_newer = true
		} else if os.exists(sib_o) && os.exists(abs_p) {
			t_o, err_o := os.last_write_time_by_name(sib_o)
			t_b, err_b := os.last_write_time_by_name(abs_p)
			if err_o == nil && err_b == nil && time.diff(t_b, t_o) > 0 {
				sib_newer = true
			}
		}
		sib_src := (has_sib_tab && strings.trim_space(sib_ram) != "") ? sib_ram : sib_disk
		if sib_newer && strings.trim_space(sib_src) != "" && !strings.contains(sib_src, engine.BODIN_GENERATED_BEGIN) {
			base_nm := strings.trim_suffix(filepath.base(sib_o), ".odin")
			lifted_diags, loaded = engine.vg_lift_odin_source_to_graph(&_vs.graph, sib_src, base_nm, context.temp_allocator)
			if loaded && os.exists(abs_p) {
				if bdata, berr := os.read_entire_file(abs_p, context.temp_allocator); berr == nil && engine.vg_is_bodin_sidecar_bytes(bdata) {
					pan_v2, zoom_v2, ws_v2, applied := engine.vg_apply_bodin_v2_layout_overlay(&_vs.graph, string(bdata))
					if applied {
						_vs.canvas.pan = {pan_v2.x, pan_v2.y}
						if zoom_v2 > 0.1 do _vs.canvas.zoom = zoom_v2
						if ws_v2 >= 0 && ws_v2 <= 4 do _vs.canvas.wire_style = nc.Canvas_Wire_Style(ws_v2)
						applied_saved_view = true
					}
				}
			}
		}
		if !loaded && has_open_tab && engine.vg_is_bodin_sidecar_bytes(transmute([]u8)open_ram) {
			loaded = engine.vg_load_from_bytes(&_vs.graph, transmute([]u8)open_ram)
		}
		if !loaded && os.exists(abs_p) {
			if raw_b2, b2_err := os.read_entire_file(abs_p, context.temp_allocator); b2_err == nil && engine.vg_is_bodin_sidecar_bytes(raw_b2) {
				pan_v2, zoom_v2, ws_v2, ok_v2 := engine.vg_parse_bodin_sidecar(&_vs.graph, raw_b2)
				loaded = ok_v2
				if ok_v2 {
					_vs.canvas.pan = {pan_v2.x, pan_v2.y}
					if zoom_v2 > 0.1 do _vs.canvas.zoom = zoom_v2
					if ws_v2 >= 0 && ws_v2 <= 4 do _vs.canvas.wire_style = nc.Canvas_Wire_Style(ws_v2)
					applied_saved_view = true
				}
			} else {
				loaded = engine.vg_load_from_file(&_vs.graph, abs_p)
			}
		}
	}
	if !loaded {
		reason := fmt.tprintf("Visual Graph: could not lift '%s' (fix Odin syntax errors in Code Studio first).", filepath.base(abs_p))
		if len(lifted_diags) > 0 {
			reason = fmt.tprintf("Visual Graph: '%s' has syntax error at Ln %d: %s", filepath.base(abs_p), lifted_diags[0].line, lifted_diags[0].message)
		}
		if _vs.compile_block_err != "" do delete(_vs.compile_block_err)
		_vs.compile_block_err = strings.clone(reason)
		engine.print_screen(reason, 5.0, {255, 110, 90}, 0x5653_4C49_4654, true)
		return false
	}

	if !applied_saved_view {
		_vs.canvas.pan  = {0, 0}
		_vs.canvas.zoom = 1.0
	}
	no_saved_pan := !applied_saved_view || (_vs.canvas.pan.x == 0 && _vs.canvas.pan.y == 0)
	_vs.canvas_needs_auto_frame = no_saved_pan
	if _vs.compile_block_err     != "" { delete(_vs.compile_block_err); _vs.compile_block_err = "" }
	if _vs.lift_diag_summary     != "" { delete(_vs.lift_diag_summary); _vs.lift_diag_summary = "" }
	if len(lifted_diags) > 0 {
		_vs.lift_diag_summary = strings.clone(fmt.tprintf("Opened with %d Odin syntax hint(s) — first at Ln %d: %s (disk untouched)", len(lifted_diags), lifted_diags[0].line, lifted_diags[0].message))
	}
	if _vs.graph_rel_path        != "" do delete(_vs.graph_rel_path)
	if _vs.ram_zone1_override    != "" { delete(_vs.ram_zone1_override); _vs.ram_zone1_override = "" }
	if _vs.active_struct_target  != "" { delete(_vs.active_struct_target); _vs.active_struct_target = "" }
	if _vs.scratchpad_seeded_for != "" { delete(_vs.scratchpad_seeded_for); _vs.scratchpad_seeded_for = "" }
	_vs.clean_preview_gen_hash   = 0
	_vs.clean_preview_user_dirty = false
	_vs.last_edit_origin         = .None
	_vs.graph_rel_path           = strings.clone(canon_rel)
	_vs.preview_bb.initialized   = false
	_vs.dirty_unbaked            = false
	_vs.selected_var_idx          = -1
	_vs.selected_struct_idx       = -1
	_vs.selected_struct_field_idx = -1
	_vs.sf_edit_target_st         = -1
	_vs.sf_edit_target_fi         = -1
	_vs.selected_node_uid         = len(_vs.graph.nodes) > 0 ? _vs.graph.nodes[0].uid : 0
	_vs.active_domain            = _vs.graph.domain == .Material_Shader ? .Gameplay_Ability : _vs.graph.domain
	_vs.active_subgraph[0]       = 0
	_vs.show_all_subgraph_nodes  = true
	_vs.nav_hist_len             = 0
	_vs.nav_hist_cursor          = 0
	_vs.proc_rename_uid          = 0
	nc.canvas_clear_selection(&_vs.canvas)
	if len(_vs.graph.nodes) > 0 do nc.canvas_set_selected(&_vs.canvas, 0, true)
	clear(&_vs.node_err_cache)
	clear(&_vs.canvas.node_sizes)
	clear(&_vs.pending_relayout_bubbles)
	vs_bubble_shift_map_clear(&_vs.bubble_shifts)
	_sync_graph_to_canvas_comments()
	vs_clear_undo()

	disk_str := ""
	if os.exists(abs_p) {
		if raw_b, rerr := os.read_entire_file(abs_p, context.temp_allocator); rerr == nil {
			disk_str = string(raw_b)
		}
	}
	sync_src := (has_open_tab && strings.trim_space(open_ram) != "") ? open_ram : disk_str
	if sync_src != "" {
		ram_synced := sync_bodin_source_into_graph(&_vs.graph, sync_src)
		if has_open_tab && open_ram != disk_str {
			if z1_ram, has_z1 := engine.vg_extract_bodin_user_zone(open_ram, context.temp_allocator); has_z1 && strings.trim_space(z1_ram) != "" {
				_vs.ram_zone1_override = strings.clone(z1_ram)
			}
			if ram_synced || open_ram != disk_str {
				_vs.dirty_unbaked = true
				_vs.last_edit_origin = .Text_Tab
			}
		}
	}

	// Step-by-step Code Studio IDE initialization: immediately open the backing `.odin` buffer
	// so syntax highlighting, autocomplete, outline symbols, and typing work on Frame 1.
	sib_odin_abs := strings.has_suffix(low_abs, ".odin") ? abs_p : engine.vg_bodin_sibling_odin_path(abs_p, context.temp_allocator)
	_vs.last_g2c_written_hash  = 0
	_vs.last_seen_sib_tab_hash = 0
	if sib_odin_abs != "" && os.exists(sib_odin_abs) {
		_ = cs.open_file_in_studio(sib_odin_abs, 0)
		if open_init, has_init := cs.get_open_tab_text(sib_odin_abs, context.temp_allocator); has_init && strings.trim_space(open_init) != "" {
			init_h := vg_hash_normalized_odin_src(open_init)
			_vs.last_seen_sib_tab_hash = init_h
			if raw_d, derr := os.read_entire_file(sib_odin_abs, context.temp_allocator); derr == nil {
				d_hash := vg_hash_normalized_odin_src(string(raw_d))
				if init_h == d_hash {
					_vs.last_g2c_written_hash = d_hash
				}
			}
		}
	}
	_vs.last_synced_graph_hash = _compute_visual_graph_code_hash(&_vs.graph)
	_sync_ide_blueprint_context()
	return true
}

@(private = "package")
_vs_clear_pending_switch :: proc() {
	prev_alloc := context.allocator
	context.allocator = runtime.default_allocator()
	defer context.allocator = prev_alloc
	if _vs.pending_switch_path != "" { delete(_vs.pending_switch_path); _vs.pending_switch_path = "" }
	if _vs.pending_new_name    != "" { delete(_vs.pending_new_name);    _vs.pending_new_name    = "" }
	if _vs.pending_new_dir     != "" { delete(_vs.pending_new_dir);     _vs.pending_new_dir     = "" }
	_vs.pending_switch_kind = .None
	_vs.pending_new_tick    = false
	_vs.pending_new_anim    = false
}

@(private = "package")
_vs_execute_pending_switch :: proc() {
	kind := _vs.pending_switch_kind
	path := strings.clone(_vs.pending_switch_path, context.temp_allocator)
	nm   := strings.clone(_vs.pending_new_name,    context.temp_allocator)
	dir  := strings.clone(_vs.pending_new_dir,     context.temp_allocator)
	tick := _vs.pending_new_tick
	anim := _vs.pending_new_anim
	_vs_clear_pending_switch()
	#partial switch kind {
	case .Open_Path:
		if path != "" do _ = _open_blueprint_in_studio_impl(path, force = true)
	case .New_Asset:
		if nm != "" do _, _, _ = create_new_blueprint_asset(nm, dir, tick, anim)
	}
}

@(private = "package")
_open_blueprint_in_studio_impl :: proc(graph_rel_path: string, force: bool) -> bool {
	ensure_visual_script_init(auto_open_project_bp = false)
	if graph_rel_path != "" {
		if !force && has_unsaved_changes() && !engine.paths_equal(graph_rel_path, _vs.graph_rel_path) && im.GetCurrentContext() != nil {
			_vs_clear_pending_switch()
			prev_a := context.allocator
			context.allocator = runtime.default_allocator()
			_vs.pending_switch_kind = .Open_Path
			_vs.pending_switch_path = strings.clone(graph_rel_path)
			_vs.open_unsaved_modal  = true
			context.allocator = prev_a
			wnd.open("haati_visual_script")
			return true
		}
		bodin_async_sync_cancel()
		if !_load_blueprint_into_studio_internal(graph_rel_path) {
			return false
		}
	}
	wnd.open("haati_visual_script")
	return true
}

// Opens an existing `.bodin` / `.mhgraph` / `.odin` asset inside the Unified Graph Studio.
// Prompts before discarding unsaved `_vs.dirty_unbaked` graph changes when switching graphs interactively.
open_blueprint_in_studio :: proc(graph_rel_path: string) -> bool {
	return _open_blueprint_in_studio_impl(graph_rel_path, force = false)
}

// Resolves the parent scripts directory for `+ New`, stepping up 1 level if the
// currently open script already lives in its own subpackage folder `<parent>/<name>/<name>.bodin`.
@(private = "package")
_vs_new_script_parent_dir :: proc(allocator := context.temp_allocator) -> string {
	proj_root := engine.active_project_root()
	proj_scripts := ""
	if proj_root != "" {
		proj_scripts, _ = filepath.join({proj_root, "assets", "scripts"}, context.temp_allocator)
	}
	if _vs.graph_rel_path == "" {
		if proj_scripts != "" do return strings.clone(proj_scripts, allocator)
		return _vs_resolve_graph_path("assets/scripts", allocator)
	}
	abs_cur := _vs_resolve_graph_path(_vs.graph_rel_path, context.temp_allocator)
	cur_dir := filepath.dir(abs_cur)
	stem := filepath.base(abs_cur)
	for ext in ([2]string{".bodin", ".odin"}) {
		if strings.has_suffix(strings.to_lower(stem, context.temp_allocator), ext) {
			stem = stem[:len(stem) - len(ext)]
			break
		}
	}
	cand := cur_dir
	if stem != "" && strings.equal_fold(filepath.base(cur_dir), stem) {
		cand = filepath.dir(cur_dir)
	}
	// Jail new scripts strictly inside the active project when a project is open.
	if proj_root != "" && !engine.path_is_writable_in_active_project(cand) {
		return strings.clone(proj_scripts, allocator)
	}
	return strings.clone(cand, allocator)
}

// Creates a fresh Event-Driven Blueprint V2/V3 pair inside its own Odin subpackage folder
// (`<parent>/<name>/<name>.odin` + `<parent>/<name>/<name>.bodin`), initializes starter
// `Event_Init` (or `Event_Rig_Eval` when `anim_motion` is true), compiles VM in RAM,
// and returns `(rel_path, compiled_proc_name, ok)`.
create_new_blueprint_asset :: proc(blueprint_name: string, target_dir: string = "", include_tick: bool = false, anim_motion: bool = false, switch_in_studio: bool = true) -> (rel_path: string, proc_name: string, ok: bool) {
	ensure_visual_script_init(auto_open_project_bp = false)
	raw_name := strings.trim_space(blueprint_name)
	if strings.has_suffix(strings.to_lower(raw_name, context.temp_allocator), ".bodin") {
		raw_name = raw_name[:len(raw_name) - 6]
	}
	clean := sanitize_odin_ident(raw_name, context.temp_allocator)
	if clean == "" do return "", "", false

	target_dom := anim_motion ? engine.VG_Graph_Domain.Anim_Motion : (_vs.active_domain == .Material_Shader ? engine.VG_Graph_Domain.Gameplay_Ability : _vs.active_domain)
	parent_dir := "assets/scripts"
	if dir_t := strings.trim_space(target_dir); dir_t != "" {
		clean_dir, _ := filepath.clean(dir_t, context.temp_allocator)
		norm_dir, _ := strings.replace_all(clean_dir, "\\", "/", context.temp_allocator)
		norm_dir = strings.trim_right(norm_dir, "/")
		if norm_dir != "" && norm_dir != "." {
			parent_dir = norm_dir
		}
	}
	parent_base := filepath.base(parent_dir)
	sub_dir := strings.equal_fold(parent_base, clean) ? parent_dir : fmt.tprintf("%s/%s", parent_dir, clean)
	joined := fmt.tprintf("%s/%s.bodin", sub_dir, clean)

	rel := joined
	for root_cand in ([2]string{engine.active_project_root(), engine.resolve_repo_root(context.temp_allocator)}) {
		if root_cand == "" do continue
		r_norm, _ := strings.replace_all(root_cand, "\\", "/", context.temp_allocator)
		r_norm = strings.trim_right(r_norm, "/")
		if len(joined) > len(r_norm) + 1 && strings.equal_fold(joined[:len(r_norm)], r_norm) && joined[len(r_norm)] == '/' {
			rel = joined[len(r_norm) + 1:]
			break
		}
	}
	// Project save jail: never create a new blueprint outside the active project folder (real-path symlink/junction aware).
	if engine.has_active_project() {
		dst_abs := _vs_resolve_graph_path(rel, context.temp_allocator)
		if !engine.path_is_writable_in_active_project(dst_abs) {
			return "", "", false
		}
	}
	// When caller asks NOT to switch `_vs.graph` (e.g. File Explorer creating a new Blueprint
	// while Blueprint Studio has unsaved edits), write the starter pair from a temporary graph
	// so `open_blueprint_in_studio` can guard unsaved work cleanly without data loss.
	if !switch_in_studio {
		prev_alloc := context.allocator
		context.allocator = runtime.default_allocator()
		defer context.allocator = prev_alloc
		tmp_g := engine.Visual_Graph{
			name     = strings.clone(clean),
			domain   = target_dom,
			next_uid = 1,
		}
		defer engine.vg_destroy_graph(&tmp_g)
		for sp in ([3]string{"self", "hot", "math"}) {
			append(&tmp_g.using_spaces, strings.clone(sp))
		}
		if target_dom == .Anim_Motion {
			append(&tmp_g.using_spaces, strings.clone("motion"))
			_ = engine.vg_add_node(&tmp_g, .Event_Rig_Eval, {60, 80}, clean)
			_ = engine.vg_add_node(&tmp_g, .Rig_Get_Blend_Param, {60, 260}, "move_speed")
		} else {
			_ = engine.vg_add_node(&tmp_g, .Event_Init, {60, 80})
			if include_tick {
				_ = engine.vg_add_node(&tmp_g, .Event_Tick, {60, 240})
			}
		}
		engine.vg_infer_missing_owner_procs(&tmp_g)

		_, _, saved_v2 := save_bodin_v2_clean_pair(&tmp_g, rel, "", {0, 0}, 1.0, 0)
		if !saved_v2 do return "", "", false
		invalidate_blueprint_assets_cache()
		_rescan_blueprint_assets()
		return rel, fmt.tprintf("mhgraph_%s", clean), true
	}
	bodin_async_sync_cancel()
	{
		prev_alloc := context.allocator
		context.allocator = runtime.default_allocator()
		defer context.allocator = prev_alloc
		if _vs.ram_zone1_override != "" {
			delete(_vs.ram_zone1_override)
			_vs.ram_zone1_override = ""
		}
		_vs_cancel_wire_and_pin_drop()
		engine.vg_destroy_graph(&_vs.graph)
		_vs.graph = {
			name     = strings.clone(clean),
			domain   = target_dom,
			next_uid = 1,
		}
		for sp in ([3]string{"self", "hot", "math"}) {
			append(&_vs.graph.using_spaces, strings.clone(sp))
		}

		// Clean starter graph: Body Harmonics (.Anim_Motion) or Event-Driven Blueprint (.Gameplay_Ability).
		u_init: int
		if target_dom == .Anim_Motion {
			append(&_vs.graph.using_spaces, strings.clone("motion"))
			u_init = engine.vg_add_node(&_vs.graph, .Event_Rig_Eval, {60, 80}, clean)
			_ = engine.vg_add_node(&_vs.graph, .Rig_Get_Blend_Param, {60, 260}, "move_speed")
			_vs.active_domain = .Anim_Motion
		} else {
			u_init = engine.vg_add_node(&_vs.graph, .Event_Init, {60, 80})
			if include_tick {
				_ = engine.vg_add_node(&_vs.graph, .Event_Tick, {60, 240})
			}
		}
		engine.vg_infer_missing_owner_procs(&_vs.graph)

		if _vs.compile_block_err != "" {
			delete(_vs.compile_block_err)
			_vs.compile_block_err = ""
		}
		if _vs.graph_rel_path != "" do delete(_vs.graph_rel_path)
		_vs.pure_odin_mode          = false
		_vs.layout_cache_dirty      = false
		_vs.graph_rel_path          = strings.clone(rel)
		_vs.selected_node_uid       = u_init
		_vs.selected_var_idx          = -1
		_vs.selected_struct_idx       = -1
		_vs.selected_struct_field_idx = -1
		_vs.preview_bb.initialized    = false
		_vs.active_subgraph[0]       = 0
		_vs.show_all_subgraph_nodes = true
		_vs.nav_hist_len            = 0
		_vs.nav_hist_cursor         = 0
		_vs.proc_rename_uid         = 0
		_vs.canvas_needs_auto_frame = true
		nc.canvas_clear_selection(&_vs.canvas)
		nc.canvas_set_selected(&_vs.canvas, 0, true)
		clear(&_vs.node_err_cache)
	clear(&_vs.canvas.node_sizes)
	clear(&_vs.pending_relayout_bubbles)
	vs_bubble_shift_map_clear(&_vs.bubble_shifts)
		_sync_graph_to_canvas_comments()
		vs_clear_undo()
	}

	saved_odin_p, _, saved_v2 := save_bodin_v2_clean_pair(&_vs.graph, _vs.graph_rel_path, "", {_vs.canvas.pan.x, _vs.canvas.pan.y}, _vs.canvas.zoom, int(_vs.canvas.wire_style))
	if !saved_v2 do return "", "", false
	main_proc := fmt.tprintf("mhgraph_%s", clean)
	{
		prev_alloc := context.allocator
		context.allocator = runtime.default_allocator()
		_vs.dirty_unbaked            = false
		_vs.clean_preview_user_dirty = false
		_vs.clean_preview_gen_hash   = 0
		_vs.last_compile_ok          = true
		_vs.last_edit_origin         = .None
		context.allocator = prev_alloc
	}
	invalidate_blueprint_assets_cache()
	_rescan_blueprint_assets()
	_vs.last_synced_graph_hash = _compute_visual_graph_code_hash(&_vs.graph)
	seeded_h: u64 = 0
	if saved_odin_p != "" && os.exists(saved_odin_p) {
		if raw_o, oerr := os.read_entire_file(saved_odin_p, context.temp_allocator); oerr == nil {
			seeded_h = vg_hash_normalized_odin_src(string(raw_o))
		}
	}
	_vs.last_g2c_written_hash  = seeded_h
	_vs.last_seen_sib_tab_hash = seeded_h
	_sync_ide_blueprint_context()
	_, _ = engine.vg_vm_ensure_compiled(&_vs.graph)
	return rel, main_proc, true
}

// Exports a `.bodin` Blueprint script into a standalone `.odin` source file next to it.
// For V2/V3 sidecars (including binary `HBDN3` payloads), preserves the real sibling `.odin`
// (or transpiles the loaded graph cleanly) and NEVER copies raw binary `.bodin` bytes onto `.odin`!
export_bodin_to_standalone_odin :: proc(bodin_path: string, allocator := context.temp_allocator) -> (out_odin_path: string, ok: bool) {
	trimmed := strings.trim_space(bodin_path)
	if trimmed == "" do return "", false

	resolved := _vs_resolve_graph_path(trimmed, context.temp_allocator)
	if !os.exists(resolved) && os.exists(trimmed) {
		resolved = trimmed
	}
	raw_bytes, rerr := os.read_entire_file(resolved, context.temp_allocator)
	if rerr != nil do return "", false

	norm_res, _ := strings.replace_all(resolved, "\\", "/", context.temp_allocator)
	out_p := norm_res
	if strings.has_suffix(strings.to_lower(norm_res, context.temp_allocator), ".bodin") {
		out_p = fmt.tprintf("%s.odin", norm_res[:len(norm_res) - 6])
	} else {
		out_p = fmt.tprintf("%s.odin", norm_res)
	}
	// Project save jail: never export standalone `.odin` files outside the writable project/engine tree (real-path symlink/junction aware).
	if !engine.path_is_writable_in_active_project(out_p) {
		return "", false
	}

	// V2 / V3 binary sidecar guard: NEVER write raw binary `HBDN3` or `@BODIN_V2` bytes to `.odin`!
	if engine.vg_is_bodin_sidecar_bytes(raw_bytes) {
		if os.exists(out_p) {
			if existing, eerr := os.read_entire_file(out_p, context.temp_allocator); eerr == nil && len(existing) > 0 && !engine.vg_is_bodin_sidecar_bytes(existing) {
				// Sibling `.odin` is already clean standalone Odin source!
				return strings.clone(out_p, allocator), true
			}
		}
		// No clean sibling `.odin` yet: load sidecar graph and transpile clean Odin source!
		tmp_g: engine.Visual_Graph
		if !engine.vg_load_from_file(&tmp_g, resolved) do return "", false
		defer engine.vg_destroy_graph(&tmp_g)
		pkg_name, _ := engine.expected_odin_package_for_dir(filepath.dir(out_p), out_p, context.temp_allocator)
		gen_code := transpile_graph_to_clean_v2_odin(&tmp_g, "", context.temp_allocator, pkg_name)
		if strings.trim_space(gen_code) == "" do return "", false
		if out_dir := filepath.dir(out_p); out_dir != "" && out_dir != "." {
			_ = os.make_directory_all(out_dir)
		}
		final_src := fmt.tprintf("%s\n", strings.trim_right_space(gen_code))
		if !engine.os_write_file_atomic(out_p, transmute([]u8)final_src) do return "", false
		return strings.clone(out_p, allocator), true
	}

	// Text fallback (plain `.odin` or legacy text `.bodin`)
	raw := string(raw_bytes)
	odin_src := _strip_bodin_marker_lines(raw, context.temp_allocator)
	if strings.trim_space(odin_src) == "" do return "", false

	if out_dir := filepath.dir(out_p); out_dir != "" && out_dir != "." {
		_ = os.make_directory_all(out_dir)
	}
	final_src := fmt.tprintf("%s\n", odin_src)
	if !engine.os_write_file_atomic(out_p, transmute([]u8)final_src) {
		return "", false
	}
	return strings.clone(out_p, allocator), true
}
