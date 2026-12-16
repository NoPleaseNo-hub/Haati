package engine

// Visual Graph custom proc/variable refactoring, sequence pins, default demo graph & `.bodin` sidecar load entrypoints.

import "core:fmt"
import "core:path/filepath"
import "core:strconv"
import "core:strings"
import hot "hot_api"

vg_sequence_add_pin :: proc(n: ^VG_Node) {
	if n == nil || n.kind != .Sequence do return
	idx := len(n.outputs)
	append(&n.outputs, VG_Pin_Def{name = strings.clone(fmt.tprintf("Then %d", idx)), pin_type = .Exec})
}

@(private = "file")
_vg_sanitize_param_ident :: proc(raw_nm: string, allocator := context.temp_allocator) -> (clean_nm: string, ok: bool) {
	nb := strings.builder_make(0, len(raw_nm), allocator)
	for i := 0; i < len(raw_nm); i += 1 {
		ch := raw_nm[i]
		is_alpha := (ch >= 'a' && ch <= 'z') || (ch >= 'A' && ch <= 'Z') || ch == '_'
		is_digit := ch >= '0' && ch <= '9'
		if strings.builder_len(nb) == 0 {
			if is_alpha do strings.write_byte(&nb, ch)
		} else if is_alpha || is_digit {
			strings.write_byte(&nb, ch)
		}
	}
	clean_nm = strings.to_string(nb)
	if clean_nm == "" || clean_nm == "_" || clean_nm == "st" || clean_nm == "self" {
		return "", false
	}
	switch clean_nm {
	case "proc", "struct", "enum", "union", "if", "else", "for", "switch", "case", "return", "defer", "package", "import", "using", "nil", "true", "false":
		return "", false
	}
	return clean_nm, true
}

// Formats a parameter pin's canonical Odin type (e.g. `f32`, `^i32`, `[]string`, `[dynamic]f32`, `[4]i32`, `BP_Bounded_f32_8`, `MyStruct`).
vg_format_param_type :: proc(p: VG_Pin_Def, g: ^Visual_Graph = nil, allocator := context.temp_allocator) -> string {
	ck := vg_pin_container_kind(p)
	core_t := ""
	if (ck == .Fixed_Array || ck == .Bounded_Array) && strings.has_prefix(p.custom_type_name, "[") {
		core_t = p.custom_type_name
	} else if ck == .Bounded_Array {
		v_base := VG_Var_Decl{
			pin_type         = p.pin_type,
			container_kind   = .Single,
			custom_type_name = p.custom_type_name,
		}
		base := vg_var_odin_type_ex(g, v_base, context.temp_allocator)
		core_t = fmt.tprintf("[<=8]%s", base)
	} else {
		v_tmp := VG_Var_Decl{
			pin_type         = p.pin_type,
			is_array         = p.is_array || ck != .Single,
			container_kind   = ck,
			custom_type_name = p.custom_type_name,
		}
		core_t = vg_var_odin_type_ex(g, v_tmp, context.temp_allocator)
	}
	if p.pass_mode == .By_Reference {
		return fmt.aprintf("^%s", core_t, allocator = allocator)
	}
	return strings.clone(core_t, allocator)
}

// Formats a parameter pin back into canonical Odin declaration syntax (e.g. `b: f32`, `dmg: ^i32`, `tags: []string`).
vg_format_param_decl :: proc(p: VG_Pin_Def, g: ^Visual_Graph = nil, allocator := context.temp_allocator) -> string {
	ty := vg_format_param_type(p, g, context.temp_allocator)
	return fmt.aprintf("%s: %s", p.name, ty, allocator = allocator)
}

// Parses a natural Odin parameter declaration such as `b: f32`, `pos: [3]f32`, `dmg: ^i32`,
// `tags: []string`, `items: [dynamic]f32`, `col: [4]f32`, or bare `b` (defaults to `f32`).
vg_parse_param_decl :: proc(
	spec:      string,
	g:         ^Visual_Graph = nil,
	allocator  := context.temp_allocator,
) -> (
	name:        string,
	pt:          hot.Hot_Pin_Type,
	ck:          VG_Container_Kind,
	custom_type: string,
	is_ref:      bool,
	ok:          bool,
) {
	trimmed := strings.trim_space(spec)
	if trimmed == "" do return "", .Float, .Single, "", false, false

	raw_nm := trimmed
	raw_ty := "f32"
	if col_i := strings.index_byte(trimmed, ':'); col_i >= 0 {
		raw_nm = strings.trim_space(trimmed[:col_i])
		raw_ty = strings.trim_space(trimmed[col_i + 1:])
		if raw_ty == "" do raw_ty = "f32"
	}

	clean_nm, nm_ok := _vg_sanitize_param_ident(raw_nm, allocator)
	if !nm_ok {
		return "", .Float, .Single, "", false, false
	}

	ty := strings.trim_space(raw_ty)
	if strings.has_prefix(ty, "^") {
		is_ref = true
		ty = strings.trim_space(ty[1:])
	}

	ck = .Single
	bounded_hdr := ""
	if strings.has_prefix(ty, "[dynamic]") {
		ck = .Dynamic_Array
		ty = strings.trim_space(ty[len("[dynamic]"):])
	} else if strings.has_prefix(ty, "[]") {
		ck = .Slice
		ty = strings.trim_space(ty[2:])
	} else if strings.has_prefix(ty, "[<=") {
		if rb := strings.index_byte(ty, ']'); rb > 3 {
			cap_s := strings.trim_space(ty[3:rb])
			if cap_n, ok_cap := strconv.parse_int(cap_s); ok_cap && cap_n > 0 {
				ck = .Bounded_Array
				bounded_hdr = fmt.tprintf("[<=%d]", cap_n)
				ty = strings.trim_space(ty[rb + 1:])
			} else {
				return "", .Float, .Single, "", false, false
			}
		} else {
			return "", .Float, .Single, "", false, false
		}
	}

	// Reject malformed trailing-empty type specs (`x: ^`, `x: []`, `x: [dynamic]`, `x: [<=4]`)
	if ty == "" do return "", .Float, .Single, "", false, false

	switch ty {
	case "f32", "float":             pt = .Float
	case "f64", "double":            pt = .F64
	case "i32":                      pt = .Int
	case "int":                      pt = .Int64; custom_type = strings.clone("int", allocator)
	case "i64":                      pt = .Int64
	case "i8":                       pt = .I8
	case "i16":                      pt = .I16
	case "u8", "byte":               pt = .U8
	case "u16":                      pt = .U16
	case "u32":                      pt = .U32
	case "u64":                      pt = .U64
	case "bool":                     pt = .Bool
	case "string":                   pt = .String; custom_type = strings.clone("string", allocator)
	case "cstring":                  pt = .String
	case "[2]f32", "vec2", "Vec2":   pt = .Vec2
	case "[3]f32", "vec3", "Vec3":   pt = .Vec3
	case "[4]f32", "vec4", "Vec4":   pt = .Vec4
	case "quaternion128", "quat", "Quat": pt = .Quat
	case "hot.Hot_Entity", "Hot_Entity", "Entity": pt = .Entity
	case "hot.Hot_Gameplay_Tag", "Hot_Gameplay_Tag", "Gameplay_Tag": pt = .Gameplay_Tag
	case "rawptr":                   pt = .Raw_Ptr
	case:
		// Check fixed-size arrays like `[4]i32` / `[8]f32` — require valid positive length AND non-empty element type!
		if strings.has_prefix(ty, "[") {
			rb := strings.index_byte(ty, ']')
			if rb <= 1 || rb + 1 >= len(ty) {
				return "", .Float, .Single, "", false, false
			}
			len_s  := strings.trim_space(ty[1:rb])
			elem_s := strings.trim_space(ty[rb + 1:])
			arr_n, ok_len := strconv.parse_int(len_s)
			if !ok_len || arr_n <= 0 || elem_s == "" {
				return "", .Float, .Single, "", false, false
			}
			ck = .Fixed_Array
			switch elem_s {
			case "f32":             pt = .Float
			case "f64":             pt = .F64
			case "i32":             pt = .Int
			case "i64", "int":      pt = .Int64
			case "i8":              pt = .I8
			case "i16":             pt = .I16
			case "u8", "byte":      pt = .U8
			case "u16":             pt = .U16
			case "u32":             pt = .U32
			case "u64":             pt = .U64
			case "bool":            pt = .Bool
			case "string", "cstring": pt = .String
			case "hot.Hot_Gameplay_Tag", "Hot_Gameplay_Tag", "Gameplay_Tag": pt = .Gameplay_Tag
			case:
				pt = .Struct_Val
			}
			// Preserve exact Odin fixed-array type (including `[N]` length) for 1:1 transpilation!
			custom_type = fmt.aprintf("[%d]%s", arr_n, elem_s, allocator = allocator)
			return clean_nm, pt, ck, custom_type, is_ref, true
		}
		// Reject malformed type names starting with punctuation or digits
		c0 := ty[0]
		if !((c0 >= 'a' && c0 <= 'z') || (c0 >= 'A' && c0 <= 'Z') || c0 == '_') {
			return "", .Float, .Single, "", false, false
		}
		// Match graph-local enums/structs or arbitrary custom Odin struct types
		matched_enum := false
		if g != nil {
			for ed in g.enums {
				if ed.name == ty {
					pt = .Enum_U8
					custom_type = strings.clone(ed.name, allocator)
					matched_enum = true
					break
				}
				if ed.has_bitset && ed.bitset_name == ty {
					pt = .BitSet_U8
					custom_type = strings.clone(ed.name, allocator)
					matched_enum = true
					break
				}
			}
		}
		if !matched_enum {
			pt = .Struct_Val
			custom_type = strings.clone(ty, allocator)
		}
	}
	if ck == .Bounded_Array && bounded_hdr != "" {
		base_t := custom_type != "" ? custom_type : ty
		custom_type = fmt.aprintf("%s%s", bounded_hdr, base_t, allocator = allocator)
	}
	return clean_nm, pt, ck, custom_type, is_ref, true
}

vg_custom_proc_add_param_ex :: proc(
	g:           ^Visual_Graph,
	proc_uid:    int,
	param_name:  string,
	pt:          hot.Hot_Pin_Type,
	ck:          VG_Container_Kind = .Single,
	custom_type: string = "",
	is_ref:      bool = false,
) -> bool {
	if g == nil || param_name == "" do return false
	entry := vg_find_node(g, proc_uid)
	if entry == nil || entry.kind != .Custom_Proc_Entry do return false
	for p in entry.outputs {
		if p.name == param_name do return false
	}
	pm: hot.Hot_Pass_Mode = is_ref ? .By_Reference : .Copy_Value
	append(&entry.outputs, VG_Pin_Def{
		name             = strings.clone(param_name),
		pin_type         = pt,
		pass_mode        = pm,
		container_kind   = ck,
		is_array         = ck != .Single,
		is_addressable   = is_ref,
		custom_type_name = custom_type != "" ? strings.clone(custom_type) : "",
	})
	target := entry.hot_proc_target
	for &nd in g.nodes {
		if nd.kind == .Call_Blueprint_Proc && nd.hot_proc_target == target {
			append(&nd.inputs, VG_Pin_Def{
				name             = strings.clone(param_name),
				pin_type         = pt,
				pass_mode        = pm,
				container_kind   = ck,
				is_array         = ck != .Single,
				custom_type_name = custom_type != "" ? strings.clone(custom_type) : "",
			})
		}
	}
	return true
}

vg_custom_proc_add_param :: proc(g: ^Visual_Graph, proc_uid: int, param_name: string, pt: hot.Hot_Pin_Type) -> bool {
	return vg_custom_proc_add_param_ex(g, proc_uid, param_name, pt)
}

// Removes a user parameter output pin (`pin_idx >= 2`, preserving Delegate & Exec!) from a
// `Custom_Proc_Entry` node and mirrors the removal + wire index remap on all `Call_Blueprint_Proc` callers.
vg_custom_proc_remove_param :: proc(g: ^Visual_Graph, proc_uid: int, param_name: string) -> bool {
	if g == nil || param_name == "" do return false
	entry := vg_find_node(g, proc_uid)
	if entry == nil || entry.kind != .Custom_Proc_Entry do return false

	target_nm := strings.clone(param_name, context.temp_allocator)
	rem_idx := -1
	for pi in 2 ..< len(entry.outputs) {
		if entry.outputs[pi].split_parent_name == "" && entry.outputs[pi].name == target_nm {
			rem_idx = pi
			break
		}
	}
	if rem_idx < 2 do return false

	if entry.outputs[rem_idx].split_expanded {
		vg_recombine_split_pin(g, entry.uid, true, rem_idx)
		rem_idx = -1
		for pi in 2 ..< len(entry.outputs) {
			if entry.outputs[pi].split_parent_name == "" && entry.outputs[pi].name == target_nm {
				rem_idx = pi
				break
			}
		}
		if rem_idx < 2 do return false
	}

	// Sever wires leaving the removed output pin and shift higher output pin indices down by 1
	_remove_wires_on_pin_and_shift(g, entry.uid, true, rem_idx)
	_vg_destroy_pin_strings(&entry.outputs[rem_idx])
	ordered_remove(&entry.outputs, rem_idx)

	target := strings.clone(entry.hot_proc_target, context.temp_allocator)
	for &nd in g.nodes {
		if nd.kind != .Call_Blueprint_Proc || nd.hot_proc_target != target do continue
		start_i := (len(nd.inputs) > 0 && nd.inputs[0].pin_type == .Exec) ? 1 : 0
		c_rem := -1
		for ci in start_i ..< len(nd.inputs) {
			if nd.inputs[ci].split_parent_name == "" && nd.inputs[ci].name == target_nm {
				c_rem = ci
				break
			}
		}
		if c_rem < start_i do continue
		if nd.inputs[c_rem].split_expanded {
			vg_recombine_split_pin(g, nd.uid, false, c_rem)
			c_rem = -1
			for ci in start_i ..< len(nd.inputs) {
				if nd.inputs[ci].split_parent_name == "" && nd.inputs[ci].name == target_nm {
					c_rem = ci
					break
				}
			}
			if c_rem < start_i do continue
		}
		_remove_wires_on_pin_and_shift(g, nd.uid, false, c_rem)
		_vg_destroy_pin_strings(&nd.inputs[c_rem])
		ordered_remove(&nd.inputs, c_rem)
	}
	return true
}

// Edits a user parameter (`param_pin_idx >= 2`, preserving Delegate & Exec) on a `Custom_Proc_Entry`
// node — renaming, changing type/container/`^Ref` pass mode — preserving compatible wires & split
// children while mirroring the edit cleanly onto all `Call_Blueprint_Proc` callers.
vg_custom_proc_edit_param :: proc(
	g:               ^Visual_Graph,
	proc_uid:        int,
	param_pin_idx:   int,
	new_name:        string,
	new_pt:          hot.Hot_Pin_Type,
	new_ck:          VG_Container_Kind = .Single,
	new_custom_type: string = "",
	new_is_ref:      bool = false,
) -> bool {
	if g == nil || new_pt == .Exec || new_pt == .Delegate do return false
	entry := vg_find_node(g, proc_uid)
	if entry == nil || entry.kind != .Custom_Proc_Entry do return false
	if param_pin_idx < 2 || param_pin_idx >= len(entry.outputs) do return false

	// Clone inputs before any mutation (guards against caller aliasing `entry.outputs[i].name` / `.custom_type_name`)
	raw_nm_copy   := strings.clone(new_name, context.temp_allocator)
	cust_tmp      := strings.clone(strings.trim_space(new_custom_type), context.temp_allocator)
	clean_nm, ok_nm := _vg_sanitize_param_ident(raw_nm_copy, context.temp_allocator)
	if !ok_nm || clean_nm == "" do return false

	op0 := entry.outputs[param_pin_idx]
	if op0.pin_type == .Exec || op0.pin_type == .Delegate || op0.split_parent_name != "" do return false
	for pi in 0 ..< len(entry.outputs) {
		if pi == param_pin_idx do continue
		if entry.outputs[pi].split_parent_name == "" && entry.outputs[pi].name == clean_nm {
			return false
		}
	}

	old_name := strings.clone(op0.name, context.temp_allocator)
	new_pm: hot.Hot_Pass_Mode = new_is_ref ? .By_Reference : .Copy_Value
	old_ck := vg_pin_container_kind(op0)
	type_changed := (op0.pin_type != new_pt) || (old_ck != new_ck) || (op0.custom_type_name != cust_tmp) || (op0.pass_mode != new_pm)

	pin_i := param_pin_idx
	if op0.split_expanded {
		if type_changed {
			vg_recombine_split_pin(g, entry.uid, true, pin_i)
			pin_i = -1
			for pi in 2 ..< len(entry.outputs) {
				if entry.outputs[pi].split_parent_name == "" && entry.outputs[pi].name == old_name {
					pin_i = pi
					break
				}
			}
			if pin_i < 2 do return false
		} else if clean_nm != old_name {
			for &ch in entry.outputs {
				if ch.split_parent_name == old_name {
					delete(ch.split_parent_name)
					ch.split_parent_name = strings.clone(clean_nm)
					delete(ch.name)
					ch.name = strings.clone(fmt.tprintf("%s.%s", clean_nm, ch.split_field_name))
				}
			}
		}
	}

	op := &entry.outputs[pin_i]
	if op.name != "" do delete(op.name)
	op.name = strings.clone(clean_nm)
	op.pin_type = new_pt
	op.pass_mode = new_pm
	op.container_kind = new_ck
	op.is_array = new_ck != .Single
	op.is_addressable = new_is_ref
	if op.custom_type_name != "" do delete(op.custom_type_name)
	op.custom_type_name = cust_tmp != "" ? strings.clone(cust_tmp) : ""

	if type_changed {
		for wi := len(g.wires) - 1; wi >= 0; wi -= 1 {
			w := g.wires[wi]
			if w.from_uid != entry.uid || w.from_pin != pin_i do continue
			dst_n := vg_find_node(g, w.to_uid)
			if dst_n == nil || w.to_pin < 0 || w.to_pin >= len(dst_n.inputs) {
				ordered_remove(&g.wires, wi)
				continue
			}
			if ok_c, _ := vg_can_connect_pins(op^, dst_n.inputs[w.to_pin]); !ok_c {
				ordered_remove(&g.wires, wi)
			}
		}
	}

	// Mirror parameter edit onto every `Call_Blueprint_Proc` node targeting this Custom Event
	target := strings.clone(entry.hot_proc_target, context.temp_allocator)
	for &nd in g.nodes {
		if nd.kind != .Call_Blueprint_Proc || nd.hot_proc_target != target do continue
		start_i := (len(nd.inputs) > 0 && nd.inputs[0].pin_type == .Exec) ? 1 : 0
		ci := -1
		for k in start_i ..< len(nd.inputs) {
			if nd.inputs[k].split_parent_name == "" && nd.inputs[k].name == old_name {
				ci = k
				break
			}
		}
		if ci < start_i do continue
		if nd.inputs[ci].split_expanded {
			if type_changed {
				vg_recombine_split_pin(g, nd.uid, false, ci)
				ci = -1
				for k in start_i ..< len(nd.inputs) {
					if nd.inputs[k].split_parent_name == "" && nd.inputs[k].name == old_name {
						ci = k
						break
					}
				}
				if ci < start_i do continue
			} else if clean_nm != old_name {
				for &ch in nd.inputs {
					if ch.split_parent_name == old_name {
						delete(ch.split_parent_name)
						ch.split_parent_name = strings.clone(clean_nm)
						delete(ch.name)
						ch.name = strings.clone(fmt.tprintf("%s.%s", clean_nm, ch.split_field_name))
					}
				}
			}
		}
		ip := &nd.inputs[ci]
		if ip.name != "" do delete(ip.name)
		ip.name = strings.clone(clean_nm)
		ip.pin_type = new_pt
		ip.pass_mode = new_pm
		ip.container_kind = new_ck
		ip.is_array = new_ck != .Single
		if ip.custom_type_name != "" do delete(ip.custom_type_name)
		ip.custom_type_name = cust_tmp != "" ? strings.clone(cust_tmp) : ""

		if type_changed {
			for wi := len(g.wires) - 1; wi >= 0; wi -= 1 {
				w := g.wires[wi]
				if w.to_uid != nd.uid || w.to_pin != ci do continue
				src_n := vg_find_node(g, w.from_uid)
				if src_n == nil || w.from_pin < 0 || w.from_pin >= len(src_n.outputs) {
					ordered_remove(&g.wires, wi)
					continue
				}
				if ok_c, _ := vg_can_connect_pins(src_n.outputs[w.from_pin], ip^); !ok_c {
					ordered_remove(&g.wires, wi)
				}
			}
			if ip.bound_expr != "" {
				keep_bind := false
				if ip.bound_expr == "self" || ip.bound_expr == "hot.self()" {
					keep_bind = (ip.pin_type == .Entity && new_ck == .Single && !new_is_ref)
				} else if vi_b, fi_b, _, fpin, ok_bt := vg_resolve_bound_expr_target(g, ip.bound_expr); ok_bt {
					if fi_b < 0 {
						keep_bind = vg_pin_can_bind_var(ip^, g.variables[vi_b])
					} else {
						keep_bind = vg_pin_can_bind_pin(ip^, fpin)
					}
				}
				if !keep_bind {
					vg_pin_set_bound_expr(ip, "")
				}
			}
		}
	}
	// Propagate parameter rename / type change into Quick-Bind (`bound_expr`) inside `owner_proc`.
	if clean_nm != old_name || type_changed {
		new_param_pin := entry.outputs[pin_i]
		owner_nm := entry.hot_proc_target
		for &gn in g.nodes {
			if gn.owner_proc != owner_nm do continue
			for &ip in gn.inputs {
				if ip.bound_expr != old_name do continue
				if type_changed {
					if ok_c, _ := vg_can_connect_pins(new_param_pin, ip); !ok_c {
						vg_pin_set_bound_expr(&ip, "")
						continue
					}
				}
				if clean_nm != old_name {
					vg_pin_set_bound_expr(&ip, clean_nm)
				}
			}
		}
	}
	return true
}

// Convenience wrapper parsing an Odin parameter declaration (`name: type`, `dmg: ^i32`, `tags: []string`)
// and applying it via `vg_custom_proc_edit_param`.
vg_custom_proc_edit_param_from_spec :: proc(g: ^Visual_Graph, proc_uid: int, param_pin_idx: int, spec: string) -> bool {
	pnm, pt, ck, cust, is_ref, ok := vg_parse_param_decl(spec, g, context.temp_allocator)
	if !ok || pnm == "" do return false
	return vg_custom_proc_edit_param(g, proc_uid, param_pin_idx, pnm, pt, ck, cust, is_ref)
}

// Reorders a top-level user parameter on a `Custom_Proc_Entry` (`delta = -1` up, `+1` down),
// swapping wire pin indices cleanly on both the entry node and every `Call_Blueprint_Proc` caller.
vg_custom_proc_move_param :: proc(g: ^Visual_Graph, proc_uid: int, param_pin_idx: int, delta: int) -> bool {
	if g == nil || (delta != -1 && delta != 1) do return false
	entry := vg_find_node(g, proc_uid)
	if entry == nil || entry.kind != .Custom_Proc_Entry do return false
	if param_pin_idx < 2 || param_pin_idx >= len(entry.outputs) do return false

	top_idxs := make([dynamic]int, 0, len(entry.outputs), context.temp_allocator)
	pos := -1
	for pi in 2 ..< len(entry.outputs) {
		op := entry.outputs[pi]
		if op.pin_type == .Exec || op.pin_type == .Delegate || op.split_parent_name != "" do continue
		if pi == param_pin_idx do pos = len(top_idxs)
		append(&top_idxs, pi)
	}
	if pos < 0 do return false
	pos2 := pos + delta
	if pos2 < 0 || pos2 >= len(top_idxs) do return false

	idx_a := top_idxs[pos]
	idx_b := top_idxs[pos2]
	name_a := strings.clone(entry.outputs[idx_a].name, context.temp_allocator)
	name_b := strings.clone(entry.outputs[idx_b].name, context.temp_allocator)

	entry.outputs[idx_a], entry.outputs[idx_b] = entry.outputs[idx_b], entry.outputs[idx_a]
	for &w in g.wires {
		if w.from_uid == entry.uid {
			if w.from_pin == idx_a {
				w.from_pin = idx_b
			} else if w.from_pin == idx_b {
				w.from_pin = idx_a
			}
		}
	}

	target := strings.clone(entry.hot_proc_target, context.temp_allocator)
	for &nd in g.nodes {
		if nd.kind != .Call_Blueprint_Proc || nd.hot_proc_target != target do continue
		start_i := (len(nd.inputs) > 0 && nd.inputs[0].pin_type == .Exec) ? 1 : 0
		ci_a, ci_b := -1, -1
		for ci in start_i ..< len(nd.inputs) {
			if nd.inputs[ci].split_parent_name != "" do continue
			if nd.inputs[ci].name == name_a do ci_a = ci
			else if nd.inputs[ci].name == name_b do ci_b = ci
		}
		if ci_a >= start_i && ci_b >= start_i && ci_a != ci_b {
			nd.inputs[ci_a], nd.inputs[ci_b] = nd.inputs[ci_b], nd.inputs[ci_a]
			for &w in g.wires {
				if w.to_uid == nd.uid {
					if w.to_pin == ci_a {
						w.to_pin = ci_b
					} else if w.to_pin == ci_b {
						w.to_pin = ci_a
					}
				}
			}
		}
	}
	return true
}

// Renames a Blueprint `State` variable across the entire graph: updates `v.name`, all `Get`/`Set`
// node `var_name` + `title`, `For_Loop`/`Array_Op` `target_var_or_type`, and inline `st.<name>` pin bindings!
vg_rename_variable :: proc(g: ^Visual_Graph, var_idx: int, new_name: string) -> bool {
	if g == nil || var_idx < 0 || var_idx >= len(g.variables) do return false
	raw_copy := strings.clone(new_name, context.temp_allocator)
	clean_nm, ok_nm := _vg_sanitize_param_ident(raw_copy, context.temp_allocator)
	if !ok_nm || clean_nm == "" do return false
	v := &g.variables[var_idx]
	if v.name == clean_nm do return false
	if vg_find_var_index(g, clean_nm) >= 0 do return false

	old_nm    := strings.clone(v.name, context.temp_allocator)
	old_bound := fmt.tprintf("st.%s", old_nm)
	new_bound := fmt.tprintf("st.%s", clean_nm)

	for &nd in g.nodes {
		if (nd.kind == .Get_Variable || nd.kind == .Set_Variable) && nd.var_name == old_nm {
			delete(nd.var_name)
			nd.var_name = strings.clone(clean_nm)
			if nd.title != "" do delete(nd.title)
			nd.title = strings.clone(fmt.tprintf("%s %s", nd.kind == .Get_Variable ? "Get" : "Set", clean_nm))
		}
		if (nd.kind == .For_Loop || nd.kind == .Array_Op) && nd.target_var_or_type == old_nm {
			delete(nd.target_var_or_type)
			nd.target_var_or_type = strings.clone(clean_nm)
		}
		old_sub_pfx := fmt.tprintf("st.%s.", old_nm)
		new_sub_pfx := fmt.tprintf("st.%s.", clean_nm)
		for &ip in nd.inputs {
			be := strings.trim_space(ip.bound_expr)
			has_amp := strings.has_prefix(be, "&")
			core_be := be[1:] if has_amp else be
			if core_be == old_bound {
				vg_pin_set_bound_expr(&ip, has_amp ? fmt.tprintf("&%s", new_bound) : new_bound)
			} else if strings.has_prefix(core_be, old_sub_pfx) {
				rest := core_be[len(old_sub_pfx):]
				vg_pin_set_bound_expr(&ip, has_amp ? fmt.tprintf("&%s%s", new_sub_pfx, rest) : fmt.tprintf("%s%s", new_sub_pfx, rest))
			}
		}
	}
	delete(v.name)
	v.name = strings.clone(clean_nm)
	return true
}

// Changes a Blueprint `State` variable's type/container/custom type, updates all `Get`/`Set`
// variable nodes, severs now-incompatible wires, and clears now-incompatible inline `st.<name>` bindings.
vg_set_variable_type :: proc(
	g:               ^Visual_Graph,
	var_idx:         int,
	new_pt:          hot.Hot_Pin_Type,
	new_ck:          VG_Container_Kind,
	new_custom_type: string = "",
) -> bool {
	if g == nil || var_idx < 0 || var_idx >= len(g.variables) do return false
	if new_pt == .Exec || new_pt == .Delegate do return false
	v := &g.variables[var_idx]
	cust_tmp := strings.clone(strings.trim_space(new_custom_type), context.temp_allocator)
	old_ck := vg_resolve_container_kind(v^)
	if v.pin_type == new_pt && old_ck == new_ck && v.custom_type_name == cust_tmp do return false

	v.pin_type         = new_pt
	v.container_kind   = new_ck
	v.is_array         = new_ck != .Single
	v.array_is_bounded = new_ck == .Bounded_Array
	if v.custom_type_name != "" do delete(v.custom_type_name)
	v.custom_type_name = cust_tmp != "" ? strings.clone(cust_tmp) : ""

	vname := strings.clone(v.name, context.temp_allocator)
	v_bound := fmt.tprintf("st.%s", vname)

	// Recombine any split pins on Get/Set nodes for this variable and update their pin types
	for &nd in g.nodes {
		if nd.var_name != vname do continue
		if nd.kind == .Get_Variable {
			for pi := len(nd.outputs) - 1; pi >= 0; pi -= 1 {
				if nd.outputs[pi].split_expanded {
					vg_recombine_split_pin(g, nd.uid, true, pi)
				}
			}
			for &op in nd.outputs {
				op.pin_type       = new_pt
				op.is_array       = new_ck != .Single
				op.container_kind = new_ck
				if op.custom_type_name != "" do delete(op.custom_type_name)
				op.custom_type_name = cust_tmp != "" ? strings.clone(cust_tmp) : ""
			}
		} else if nd.kind == .Set_Variable {
			if len(nd.inputs) > 1 && nd.inputs[1].split_expanded {
				vg_recombine_split_pin(g, nd.uid, false, 1)
			}
			if len(nd.outputs) > 1 && nd.outputs[1].split_expanded {
				vg_recombine_split_pin(g, nd.uid, true, 1)
			}
			if len(nd.inputs) > 1 {
				nd.inputs[1].pin_type       = new_pt
				nd.inputs[1].is_array       = new_ck != .Single
				nd.inputs[1].container_kind = new_ck
				if nd.inputs[1].custom_type_name != "" do delete(nd.inputs[1].custom_type_name)
				nd.inputs[1].custom_type_name = cust_tmp != "" ? strings.clone(cust_tmp) : ""
			}
			if len(nd.outputs) > 1 {
				nd.outputs[1].pin_type       = new_pt
				nd.outputs[1].is_array       = new_ck != .Single
				nd.outputs[1].container_kind = new_ck
				if nd.outputs[1].custom_type_name != "" do delete(nd.outputs[1].custom_type_name)
				nd.outputs[1].custom_type_name = cust_tmp != "" ? strings.clone(cust_tmp) : ""
			}
		}
	}

	// Reconfigure any `Array_Op` or `For_Loop` (.For_In_Value / .For_In_Ref) targeting this variable.
	for &nd in g.nodes {
		if nd.target_var_or_type != vname do continue
		if nd.kind == .Array_Op {
			vg_configure_array_op(g, &nd, VG_Array_Op_Mode(nd.sub_op), vname)
		} else if nd.kind == .For_Loop && (nd.for_mode == .For_In_Value || nd.for_mode == .For_In_Ref) {
			vg_configure_for_loop(g, &nd, nd.for_mode, vname)
		}
	}

	// Prune any wires connected to updated Get/Set/Array_Op/For_Loop nodes that are no longer compatible
	for wi := len(g.wires) - 1; wi >= 0; wi -= 1 {
		w := g.wires[wi]
		src_n := vg_find_node(g, w.from_uid)
		dst_n := vg_find_node(g, w.to_uid)
		if src_n == nil || dst_n == nil {
			ordered_remove(&g.wires, wi)
			continue
		}
		involves_v := ((src_n.kind == .Get_Variable || src_n.kind == .Set_Variable) && src_n.var_name == vname) ||
		              ((dst_n.kind == .Get_Variable || dst_n.kind == .Set_Variable) && dst_n.var_name == vname) ||
		              ((src_n.kind == .Array_Op || src_n.kind == .For_Loop) && src_n.target_var_or_type == vname) ||
		              ((dst_n.kind == .Array_Op || dst_n.kind == .For_Loop) && dst_n.target_var_or_type == vname)
		if !involves_v do continue
		if w.from_pin < 0 || w.from_pin >= len(src_n.outputs) || w.to_pin < 0 || w.to_pin >= len(dst_n.inputs) {
			ordered_remove(&g.wires, wi)
			continue
		}
		if ok_c, _ := vg_can_connect_pins(src_n.outputs[w.from_pin], dst_n.inputs[w.to_pin]); !ok_c {
			ordered_remove(&g.wires, wi)
		}
	}

	// Clear inline `st.<name>`, `&st.<name>`, `st.<name>.<field>`, and `&st.<name>.<field>` bindings that are no longer compatible
	v_bound_dot := fmt.tprintf("st.%s.", vname)
	for &gn in g.nodes {
		for &ip in gn.inputs {
			be := strings.trim_space(ip.bound_expr)
			core_be := be[1:] if strings.has_prefix(be, "&") else be
			if core_be == v_bound {
				if !vg_pin_can_bind_var(ip, v^) {
					vg_pin_set_bound_expr(&ip, "")
				}
			} else if strings.has_prefix(core_be, v_bound_dot) {
				_, _, _, fpin, ok_f := vg_resolve_bound_expr_target(g, ip.bound_expr)
				if !ok_f || !vg_pin_can_bind_pin(ip, fpin) {
					vg_pin_set_bound_expr(&ip, "")
				}
			}
		}
	}
	return true
}

// Infers missing `owner_proc` tags on nodes in legacy `.bodin` / `.mhgraph` graphs so each
// `Custom_Proc_Entry` + its downstream Exec chain + private pure feeders appear cleanly in its Procedure tab.
vg_infer_missing_owner_procs :: proc(g: ^Visual_Graph) {
	if g == nil do return

	for &n in g.nodes {
		if n.kind == .Custom_Proc_Entry && n.owner_proc == "" && n.hot_proc_target != "" {
			n.owner_proc = strings.clone(n.hot_proc_target)
		}
	}

	queue := make([dynamic]int, 0, 16, context.temp_allocator)
	for &entry in g.nodes {
		if entry.kind != .Custom_Proc_Entry || entry.hot_proc_target == "" do continue
		p_name := entry.hot_proc_target
		clear(&queue)
		// Follow outgoing Exec wires from Custom_Proc_Entry (pin index >= 1; skip pin 0 Delegate wire!)
		for w in g.wires {
			if w.from_uid == entry.uid && w.from_pin >= 1 {
				if to_n := vg_find_node(g, w.to_uid); to_n != nil {
					if to_n.kind != .Event_Init && to_n.kind != .Event_Tick && to_n.kind != .Event_Destroy && to_n.kind != .Event_On_Hit && to_n.kind != .Event_On_Overlap_Enter && to_n.kind != .Event_On_Overlap_Exit && to_n.kind != .Event_On_Gameplay_Event && to_n.kind != .Event_Rig_Eval && to_n.kind != .Custom_Proc_Entry {
						if to_n.owner_proc == "" {
							to_n.owner_proc = strings.clone(p_name)
							append(&queue, to_n.uid)
						}
					}
				}
			}
		}
		for qi := 0; qi < len(queue); qi += 1 {
			cur_uid := queue[qi]
			cur_n := vg_find_node(g, cur_uid)
			if cur_n == nil do continue
			// Walk downstream Exec wires
			for w in g.wires {
				if w.from_uid == cur_uid {
					if w.from_pin >= 0 && w.from_pin < len(cur_n.outputs) && cur_n.outputs[w.from_pin].pin_type == .Exec {
						if to_n := vg_find_node(g, w.to_uid); to_n != nil {
							if to_n.kind != .Event_Init && to_n.kind != .Event_Tick && to_n.kind != .Event_Destroy && to_n.kind != .Event_On_Hit && to_n.kind != .Event_On_Overlap_Enter && to_n.kind != .Event_On_Overlap_Exit && to_n.kind != .Event_On_Gameplay_Event && to_n.kind != .Event_Rig_Eval && to_n.kind != .Custom_Proc_Entry && to_n.owner_proc == "" {
								to_n.owner_proc = strings.clone(p_name)
								append(&queue, to_n.uid)
							}
						}
					}
				}
			}
			// Walk upstream pure data feeders exclusively feeding this procedure
			for w in g.wires {
				if w.to_uid == cur_uid {
					if fn := vg_find_node(g, w.from_uid); fn != nil && fn.owner_proc == "" {
						has_exec := false
						for ip in fn.inputs do if ip.pin_type == .Exec { has_exec = true; break }
						for op in fn.outputs do if op.pin_type == .Exec { has_exec = true; break }
						if !has_exec && fn.kind != .Custom_Proc_Entry {
							only_this_proc := true
							for ow in g.wires {
								if ow.from_uid == fn.uid {
									if dn := vg_find_node(g, ow.to_uid); dn != nil && dn.owner_proc != p_name {
										only_this_proc = false
										break
									}
								}
							}
							if only_this_proc {
								fn.owner_proc = strings.clone(p_name)
								append(&queue, fn.uid)
							}
						}
					}
				}
			}
		}
	}
}

vg_find_proc_return_node :: proc(g: ^Visual_Graph, proc_name: string) -> ^VG_Node {
	if g == nil || proc_name == "" do return nil
	for &n in g.nodes {
		if n.kind == .Proc_Return && n.owner_proc == proc_name {
			return &n
		}
	}
	return nil
}

// Creates a complete Expandable Procedure Tunnel (`Custom_Proc_Entry` + `Proc_Return` pre-wired)
// ready for visual wiring with typed return outputs (supports both pure & exec-flow procs!).
vg_create_returning_proc_tunnel :: proc(
	g:         ^Visual_Graph,
	proc_name: string,
	ret_name:  string = "result",
	ret_type:  hot.Hot_Pin_Type = .Float,
	is_pure:   bool = true,
	pos:       [2]f32 = {120, 140},
) -> (entry_uid: int, ret_uid: int) {
	if g == nil do return 0, 0
	uniq := _vg_unique_custom_proc_name(g, proc_name != "" ? proc_name : "Calc_Value", context.temp_allocator)
	entry_uid = vg_add_node(g, .Custom_Proc_Entry, pos, uniq)
	if en := vg_find_node(g, entry_uid); en != nil {
		en.is_pure = is_pure
	}
	ret_uid = vg_add_node(g, .Proc_Return, {pos.x + 420.0, pos.y}, uniq)
	if rn := vg_find_node(g, ret_uid); rn != nil {
		rn.is_pure = is_pure
		for &ip in rn.inputs do _vg_destroy_pin_strings(&ip)
		clear(&rn.inputs)
		if !is_pure {
			append(&rn.inputs, VG_Pin_Def{name = strings.clone("Exec"), pin_type = .Exec})
			append(&g.wires, VG_Wire{from_uid = entry_uid, from_pin = 1, to_uid = ret_uid, to_pin = 0})
		}
		append(&rn.inputs, VG_Pin_Def{
			name     = strings.clone(ret_name != "" ? ret_name : "result"),
			pin_type = ret_type,
		})
	}
	return entry_uid, ret_uid
}

// Appends a typed return pin to a Procedure Tunnel (spawning a `.Proc_Return` exit node if absent)
// and propagates the matching return output pin to every `Call_Blueprint_Proc` calling it!
vg_proc_add_return_pin :: proc(
	g:           ^Visual_Graph,
	proc_uid:    int,
	ret_name:    string,
	pt:          hot.Hot_Pin_Type,
	ck:          VG_Container_Kind = .Single,
	custom_type: string = "",
) -> bool {
	if g == nil || proc_uid <= 0 do return false
	entry := vg_find_node(g, proc_uid)
	if entry == nil || entry.kind != .Custom_Proc_Entry do return false
	pname := strings.clone(entry.hot_proc_target != "" ? entry.hot_proc_target : entry.title, context.temp_allocator)
	if pname == "" do return false
	rname := ret_name != "" ? ret_name : "result"
	entry_is_pure := entry.is_pure
	entry_pos     := entry.pos

	// Ensure at least one `Proc_Return` node exists inside this procedure's tunnel
	if vg_find_proc_return_node(g, pname) == nil {
		ruid := vg_add_node(g, .Proc_Return, {entry_pos.x + 420.0, entry_pos.y}, pname)
		if rn := vg_find_node(g, ruid); rn != nil {
			rn.is_pure = entry_is_pure
			for &ip in rn.inputs do _vg_destroy_pin_strings(&ip)
			clear(&rn.inputs)
			if !entry_is_pure {
				append(&rn.inputs, VG_Pin_Def{name = strings.clone("Exec"), pin_type = .Exec})
			}
		}
	}

	new_pin := VG_Pin_Def{
		name             = strings.clone(rname),
		pin_type         = pt,
		container_kind   = ck,
		is_array         = ck != .Single,
		custom_type_name = custom_type != "" ? strings.clone(custom_type) : "",
	}
	for &n in g.nodes {
		if n.kind == .Proc_Return && n.owner_proc == pname {
			append(&n.inputs, _vg_clone_pin(&new_pin, context.allocator))
		} else if n.kind == .Call_Blueprint_Proc && n.hot_proc_target == pname {
			append(&n.outputs, _vg_clone_pin(&new_pin, context.allocator))
		}
	}
	_vg_destroy_pin_strings(&new_pin)
	return true
}

// Toggles Pure vs Exec-Flow mode on a Procedure Tunnel (`Custom_Proc_Entry`, its `Proc_Return` nodes,
// and every `Call_Blueprint_Proc` caller, remapping wire indices cleanly!).
vg_proc_set_pure :: proc(g: ^Visual_Graph, proc_uid: int, is_pure: bool) -> bool {
	if g == nil || proc_uid <= 0 do return false
	entry := vg_find_node(g, proc_uid)
	if entry == nil || entry.kind != .Custom_Proc_Entry do return false
	if entry.is_pure == is_pure do return true
	pname := strings.clone(entry.hot_proc_target != "" ? entry.hot_proc_target : entry.title, context.temp_allocator)
	entry.is_pure = is_pure

	for &n in g.nodes {
		if n.kind == .Proc_Return && n.owner_proc == pname {
			n.is_pure = is_pure
			has_exec := len(n.inputs) > 0 && n.inputs[0].pin_type == .Exec
			if is_pure && has_exec {
				_vg_destroy_pin_strings(&n.inputs[0])
				ordered_remove(&n.inputs, 0)
				for wi := len(g.wires) - 1; wi >= 0; wi -= 1 {
					if g.wires[wi].to_uid == n.uid {
						if g.wires[wi].to_pin == 0 do ordered_remove(&g.wires, wi)
						else do g.wires[wi].to_pin -= 1
					}
				}
			} else if !is_pure && !has_exec {
				inject_at(&n.inputs, 0, VG_Pin_Def{name = strings.clone("Exec"), pin_type = .Exec})
				for &w in g.wires {
					if w.to_uid == n.uid do w.to_pin += 1
				}
			}
		} else if n.kind == .Call_Blueprint_Proc && n.hot_proc_target == pname {
			n.is_pure = is_pure
			has_in_ex  := len(n.inputs) > 0 && n.inputs[0].pin_type == .Exec
			has_out_ex := len(n.outputs) > 0 && n.outputs[0].pin_type == .Exec
			if is_pure {
				if has_in_ex {
					_vg_destroy_pin_strings(&n.inputs[0])
					ordered_remove(&n.inputs, 0)
					for wi := len(g.wires) - 1; wi >= 0; wi -= 1 {
						if g.wires[wi].to_uid == n.uid {
							if g.wires[wi].to_pin == 0 do ordered_remove(&g.wires, wi)
							else do g.wires[wi].to_pin -= 1
						}
					}
				}
				if has_out_ex {
					_vg_destroy_pin_strings(&n.outputs[0])
					ordered_remove(&n.outputs, 0)
					for wi := len(g.wires) - 1; wi >= 0; wi -= 1 {
						if g.wires[wi].from_uid == n.uid {
							if g.wires[wi].from_pin == 0 do ordered_remove(&g.wires, wi)
							else do g.wires[wi].from_pin -= 1
						}
					}
				}
			} else {
				if !has_in_ex {
					inject_at(&n.inputs, 0, VG_Pin_Def{name = strings.clone("Exec"), pin_type = .Exec})
					for &w in g.wires do if w.to_uid == n.uid do w.to_pin += 1
				}
				if !has_out_ex {
					inject_at(&n.outputs, 0, VG_Pin_Def{name = strings.clone("Exec"), pin_type = .Exec})
					for &w in g.wires do if w.from_uid == n.uid do w.from_pin += 1
				}
			}
		}
	}
	return true
}

vg_rename_custom_proc :: proc(g: ^Visual_Graph, proc_uid: int, new_name: string) -> bool {
	if g == nil || proc_uid <= 0 || new_name == "" do return false
	entry := vg_find_node(g, proc_uid)
	if entry == nil || entry.kind != .Custom_Proc_Entry do return false
	old_name := entry.hot_proc_target
	if old_name == new_name do return true
	if vg_find_custom_proc_node(g, new_name) != nil do return false

	old_copy := strings.clone(old_name, context.temp_allocator)
	for &n in g.nodes {
		if n.uid == proc_uid do continue
		if n.owner_proc == old_copy {
			delete(n.owner_proc)
			n.owner_proc = strings.clone(new_name)
		}
		if n.hot_proc_target == old_copy {
			delete(n.hot_proc_target)
			n.hot_proc_target = strings.clone(new_name)
			if n.kind == .Call_Blueprint_Proc {
				delete(n.title)
				n.title = strings.clone(fmt.tprintf("Call %s()", new_name))
			}
		}
		// Propagate Custom Event / Procedure rename into `.Call_Proc` delegate string pins & `Hot_Input_Desc` rows!
		is_input_desc_arr := n.kind == .Make_Array && (n.target_var_or_type == "hot.Hot_Input_Desc" || n.target_var_or_type == "Hot_Input_Desc")
		for &ip in n.inputs {
			if is_input_desc_arr && ip.default_str != "" {
				parts := strings.split(ip.default_str, "|", context.temp_allocator)
				if len(parts) >= 2 && strings.trim_space(parts[1]) == old_copy {
					parts[1] = new_name
					rebuilt := strings.join(parts, "|", context.temp_allocator)
					delete(ip.default_str)
					ip.default_str = strings.clone(rebuilt)
				}
				continue
			}
			if ip.pin_type == .String && ip.default_str == old_copy &&
			   (ip.name == "target_proc" || ip.name == "callback" || ip.name == "handler" || ip.name == "event_proc" ||
			    ip.name == "proc_name" || ip.name == "callback_proc" || vg_pin_accepts_delegate(ip)) {
				delete(ip.default_str)
				ip.default_str = strings.clone(new_name)
			}
		}
	}
	delete(entry.hot_proc_target)
	entry.hot_proc_target = strings.clone(new_name)
	delete(entry.owner_proc)
	entry.owner_proc = strings.clone(new_name)
	delete(entry.title)
	entry.title = strings.clone(new_name)
	return true
}

vg_delete_custom_proc :: proc(g: ^Visual_Graph, proc_uid: int) -> bool {
	if g == nil || proc_uid <= 0 do return false
	entry := vg_find_node(g, proc_uid)
	if entry == nil || entry.kind != .Custom_Proc_Entry do return false
	proc_name := strings.clone(entry.hot_proc_target, context.temp_allocator)

	del_uids := make([dynamic]int, 0, 8, context.temp_allocator)
	for &n in g.nodes {
		if n.uid == proc_uid || (proc_name != "" && n.owner_proc == proc_name) {
			append(&del_uids, n.uid)
		} else if n.hot_proc_target == proc_name && proc_name != "" {
			delete(n.hot_proc_target)
			n.hot_proc_target = ""
		}
	}

	for wi := len(g.wires) - 1; wi >= 0; wi -= 1 {
		w := g.wires[wi]
		hit := false
		for du in del_uids {
			if w.from_uid == du || w.to_uid == du { hit = true; break }
		}
		if hit do ordered_remove(&g.wires, wi)
	}
	for ni := len(g.nodes) - 1; ni >= 0; ni -= 1 {
		hit := false
		for du in del_uids {
			if g.nodes[ni].uid == du { hit = true; break }
		}
		if hit {
			vg_destroy_node(&g.nodes[ni])
			ordered_remove(&g.nodes, ni)
		}
	}
	return len(del_uids) > 0
}

// Builds a rich Default Demo Blueprint showcasing `Event_Init` -> `Bind_Input_Action` (`◇ Delegate`),
// `● Copy` + `◆ ^Ref` variables, `👁 Instance Editable` inspector parameters, and `Odin_Function_Node`!
vg_init_default_demo_graph :: proc(g: ^Visual_Graph, graph_name: string = "hover_oscillator") {
	vg_destroy_graph(g)
	g.name           = strings.clone(graph_name)
	g.package_target = strings.clone("haati/hot_scripts")
	vg_ensure_default_spaces(g)
	append(&g.delegates, strings.clone("On_Boost_Pulse"))

	append(&g.variables, VG_Var_Decl{name = strings.clone("amplitude"), pin_type = .Float, default_f32 = 0.40, instance_editable = true, category = strings.clone("Motion"), tooltip_text = strings.clone("Oscillation vertical amplitude in meters"), slider_min = 0.0, slider_max = 5.0})
	append(&g.variables, VG_Var_Decl{name = strings.clone("frequency"), pin_type = .Float, default_f32 = 2.20, instance_editable = true, category = strings.clone("Motion"), tooltip_text = strings.clone("Oscillation frequency in Hz"), slider_min = 0.1, slider_max = 12.0})
	append(&g.variables, VG_Var_Decl{name = strings.clone("phase"),     pin_type = .Float, default_f32 = 0.00, instance_editable = false, category = strings.clone("Runtime")})

	// 1. Event_Init -> Bind Input Action ("Jump") -> `On_Jump_Boost` Odin Procedure!
	u_init  := vg_add_node(g, .Event_Init,        {40,  -150})
	u_proc  := vg_add_node(g, .Custom_Proc_Entry, {40,  -30}, "On_Jump_Boost")
	u_bind  := vg_add_node(g, .Bind_Input_Action, {420, -150}, "Jump")
	u_boost := vg_add_node(g, .Set_Transform_Pos, {780, -30})
	if bnode := vg_find_node(g, u_bind); bnode != nil {
		if bnode.hot_proc_target != "" do delete(bnode.hot_proc_target)
		bnode.hot_proc_target = strings.clone("On_Jump_Boost")
	}
	if nb := vg_find_node(g, u_boost); nb != nil && len(nb.inputs) > 1 {
		nb.inputs[1].default_vec3 = {0, 2.0, 0}
	}
	append(&g.wires, VG_Wire{from_uid = u_init, from_pin = 0, to_uid = u_bind,  to_pin = 0})
	append(&g.wires, VG_Wire{from_uid = u_proc, from_pin = 0, to_uid = u_bind,  to_pin = 1}) // `◇ Delegate` wire!
	append(&g.wires, VG_Wire{from_uid = u_proc, from_pin = 1, to_uid = u_boost, to_pin = 0})

	// 2. Event_Tick -> Harmonic Buoyancy (`● Copy` + `◆ ^Ref` + Scoped Odin Code!)
	u_tick  := vg_add_node(g, .Event_Tick,         {40,  160})
	u_amp   := vg_add_node(g, .Get_Variable,       {40,  310}, "amplitude")
	u_freq  := vg_add_node(g, .Get_Variable,       {40,  430}, "frequency")
	u_phase := vg_add_node(g, .Get_Variable,       {40,  550}, "phase")
	u_tpos  := vg_add_node(g, .Get_Transform_Pos,  {40,  680})
	u_odin  := vg_add_node(g, .Odin_Function_Node, {420, 220}, "Harmonic Buoyancy (Odin)")

	append(&g.wires, VG_Wire{from_uid = u_tick,  from_pin = 0, to_uid = u_odin, to_pin = 0})
	append(&g.wires, VG_Wire{from_uid = u_amp,   from_pin = 0, to_uid = u_odin, to_pin = 1})
	append(&g.wires, VG_Wire{from_uid = u_freq,  from_pin = 0, to_uid = u_odin, to_pin = 2})
	append(&g.wires, VG_Wire{from_uid = u_phase, from_pin = 1, to_uid = u_odin, to_pin = 3})
	append(&g.wires, VG_Wire{from_uid = u_tpos,  from_pin = 1, to_uid = u_odin, to_pin = 4})

	vg_infer_missing_owner_procs(g)
}

// =============================================================================
// Zero-JSON `.bodin` V2/V3 Sidecar Load / Save (Legacy V1 JSON / `.mhgraph` Purged)
// =============================================================================

BODIN_GENERATED_BEGIN :: "// @BODIN_GENERATED_BEGIN"
BODIN_GENERATED_END   :: "// @BODIN_GENERATED_END"
BODIN_GRAPH_BEGIN     :: "// @BODIN_GRAPH_V1"

// Extracts the user-owned Zone 1 Odin source above a standalone `// @BODIN_GENERATED_BEGIN` line.
vg_extract_bodin_user_zone :: proc(raw_bodin: string, allocator := context.temp_allocator) -> (user_zone: string, has_zone: bool) {
	pos := 0
	for pos < len(raw_bodin) {
		nl_rel := strings.index_byte(raw_bodin[pos:], '\n')
		line_end := nl_rel >= 0 ? pos + nl_rel : len(raw_bodin)
		line := strings.trim_suffix(raw_bodin[pos:line_end], "\r")
		if strings.trim_space(line) == BODIN_GENERATED_BEGIN {
			return strings.clone(strings.trim_right_space(raw_bodin[:pos]), allocator), true
		}
		if nl_rel < 0 do break
		pos = line_end + 1
	}
	return "", false
}

// Loads `g` exclusively from `.bodin` V2/V3 zero-JSON sidecar bytes.
vg_load_from_bytes :: proc(g: ^Visual_Graph, data: []u8) -> bool {
	if g == nil || len(data) == 0 do return false
	if !vg_is_bodin_sidecar_bytes(data) do return false
	_, _, _, ok_sc := vg_parse_bodin_sidecar(g, data)
	return ok_sc
}

vg_load_from_file :: proc(g: ^Visual_Graph, path: string) -> bool {
	data, rerr := vfs_read_entire_file(path, context.temp_allocator)
	if rerr != nil do return false
	low := strings.to_lower(path, context.temp_allocator)
	if strings.has_suffix(low, ".odin") {
		_, ok := vg_lift_odin_source_to_graph(g, string(data), filepath.stem(filepath.base(path)))
		if ok {
			sib_b2 := vg_odin_sibling_bodin_path(path, context.temp_allocator)
			if bdata, berr := vfs_read_entire_file(sib_b2, context.temp_allocator); berr == nil && vg_is_bodin_sidecar_bytes(bdata) {
				_, _, _, _ = vg_apply_bodin_v2_layout_overlay(g, string(bdata))
			}
		}
		return ok
	}
	// V2 / V3 `.bodin` layout sidecar: ALWAYS lift the authoritative sibling `<name>.odin` source first,
	// then apply this `.bodin` sidecar's layout/pins/comments overlay so `.odin` edits actually run!
	if strings.has_suffix(low, ".bodin") && vg_is_bodin_sidecar_bytes(data) {
		sib_odin := vg_bodin_sibling_odin_path(path, context.temp_allocator)
		if odata, oerr := vfs_read_entire_file(sib_odin, context.temp_allocator); oerr == nil && len(odata) > 0 {
			_, ok := vg_lift_odin_source_to_graph(g, string(odata), filepath.stem(filepath.base(path)))
			if ok {
				_, _, _, _ = vg_apply_bodin_v2_layout_overlay(g, string(data))
				return true
			}
		}
	}
	return vg_load_from_bytes(g, data)
}
