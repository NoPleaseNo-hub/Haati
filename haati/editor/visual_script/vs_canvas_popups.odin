package visual_script

// Visual Script Studio: pin geometry, wire editing, param editor, :: scratchpad & pin-drop context popups.

import "base:runtime"
import "core:fmt"
import "core:strconv"
import "core:strings"
import cs "haati:editor/code_studio"
import "haati:editor/icons"
import nc "haati:editor/node_canvas"
import thm "haati:editor/theme"
import "haati:editor/widgets"
import "haati:engine"
import hot "haati:engine/hot_api"
import im "haati:external/odin-imgui"

@(private = "file")
_vs_build_promoted_var_decl :: proc(
	name:     string,
	pdef:     engine.VG_Pin_Def,
	raw_type: string,
	alloc:    runtime.Allocator,
) -> engine.VG_Var_Decl {
	ck := engine.vg_pin_container_kind(pdef)
	arr_cnt := 0
	clean_ct := strings.trim_space(raw_type)
	if ck == .Fixed_Array || ck == .Bounded_Array {
		if strings.has_prefix(clean_ct, "[<=") {
			if rb := strings.index_byte(clean_ct, ']'); rb > 3 {
				if n, ok := strconv.parse_int(strings.trim_space(clean_ct[3:rb])); ok && n > 0 {
					arr_cnt = n
				}
				clean_ct = strings.trim_space(clean_ct[rb + 1:])
			}
		} else if strings.has_prefix(clean_ct, "[") {
			if rb := strings.index_byte(clean_ct, ']'); rb > 1 {
				if n, ok := strconv.parse_int(strings.trim_space(clean_ct[1:rb])); ok && n > 0 {
					arr_cnt = n
				}
				clean_ct = strings.trim_space(clean_ct[rb + 1:])
			}
		}
		// Strip redundant builtin element type names so `vg_var_odin_type_ex` emits `[N]T` cleanly.
		if pdef.pin_type != .Struct_Val && pdef.pin_type != .Enum_U8 && pdef.pin_type != .BitSet_U8 &&
		   clean_ct != "int" && clean_ct != "string" && clean_ct != "[3]u8" {
			clean_ct = ""
		}
	} else if ck == .Slice && strings.has_prefix(clean_ct, "[]") {
		clean_ct = strings.trim_space(clean_ct[2:])
		if pdef.pin_type != .Struct_Val && pdef.pin_type != .Enum_U8 && pdef.pin_type != .BitSet_U8 &&
		   clean_ct != "int" && clean_ct != "string" && clean_ct != "[3]u8" {
			clean_ct = ""
		}
	} else if ck == .Dynamic_Array && strings.has_prefix(clean_ct, "[dynamic]") {
		clean_ct = strings.trim_space(clean_ct[len("[dynamic]"):])
		if pdef.pin_type != .Struct_Val && pdef.pin_type != .Enum_U8 && pdef.pin_type != .BitSet_U8 &&
		   clean_ct != "int" && clean_ct != "string" && clean_ct != "[3]u8" {
			clean_ct = ""
		}
	}
	return engine.VG_Var_Decl{
		name              = strings.clone(name, alloc),
		pin_type          = pdef.pin_type,
		container_kind    = ck,
		is_array          = ck != .Single,
		array_count       = arr_cnt,
		array_is_bounded  = ck == .Bounded_Array,
		custom_type_name  = clean_ct != "" ? strings.clone(clean_ct, alloc) : "",
		instance_editable = true,
		category          = strings.clone("Default", alloc),
		slider_max        = 10.0,
	}
}

@(private = "file")
_pin_row_key :: #force_inline proc(uid: int, pin_i: int, is_out: bool) -> u64 {
	return (u64(max(uid, 0)) << 17) | (is_out ? (u64(1) << 16) : 0) | u64(clamp(pin_i, 0, 65535))
}

@(private = "package")
_record_pin_row_y :: proc(uid: int, pin_i: int, is_out: bool, card_top_screen: f32, center_y_screen: f32, zm: f32) {
	if uid <= 0 || pin_i < 0 || zm <= 0.001 do return
	if _vs.pin_row_offsets == nil {
		_vs.pin_row_offsets = make(map[u64]f32, 128, runtime.default_allocator())
	}
	_vs.pin_row_offsets[_pin_row_key(uid, pin_i, is_out)] = (center_y_screen - card_top_screen) / zm
}

@(private)
_pin_pos_in :: proc(n: ^engine.VG_Node, pin_i: int) -> im.Vec2 {
	if _vs.pin_row_offsets != nil {
		if y_off, ok := _vs.pin_row_offsets[_pin_row_key(n.uid, pin_i, false)]; ok && y_off > 0.0 {
			return nc.canvas_to_screen(&_vs.canvas, {n.pos.x, n.pos.y + y_off})
		}
	}
	return nc.canvas_to_screen(&_vs.canvas, {n.pos.x, n.pos.y + nc.NODE_HEADER_H + 14.0 + f32(pin_i) * 22.0})
}

@(private)
_pin_pos_out :: proc(n: ^engine.VG_Node, node_idx: int, pin_i: int) -> im.Vec2 {
	w := nc.canvas_get_node_size(&_vs.canvas, node_idx, {290, 90}).x
	if _vs.pin_row_offsets != nil {
		if y_off, ok := _vs.pin_row_offsets[_pin_row_key(n.uid, pin_i, true)]; ok && y_off > 0.0 {
			return nc.canvas_to_screen(&_vs.canvas, {n.pos.x + w, n.pos.y + y_off})
		}
	}
	return nc.canvas_to_screen(&_vs.canvas, {n.pos.x + w, n.pos.y + nc.NODE_HEADER_H + 14.0 + f32(pin_i) * 22.0})
}

@(private)
_extract_param_array_len :: proc(p: engine.VG_Pin_Def) -> i32 {
	ct := p.custom_type_name
	if strings.has_prefix(ct, "[<=") {
		if rb := strings.index_byte(ct, ']'); rb > 3 {
			if n, ok := strconv.parse_int(strings.trim_space(ct[3:rb])); ok && n > 0 {
				return i32(clamp(n, 1, 4096))
			}
		}
	} else if strings.has_prefix(ct, "[") {
		if rb := strings.index_byte(ct, ']'); rb > 1 {
			if n, ok := strconv.parse_int(strings.trim_space(ct[1:rb])); ok && n > 0 {
				return i32(clamp(n, 1, 4096))
			}
		}
	}
	return 8
}

@(private)
_strip_param_array_prefix :: proc(ct: string) -> string {
	if strings.has_prefix(ct, "[") {
		if rb := strings.index_byte(ct, ']'); rb >= 0 && rb + 1 < len(ct) {
			return strings.trim_space(ct[rb + 1:])
		}
	}
	return ct
}

@(private)
_default_custom_type_for_param :: proc(
	pt:              hot.Hot_Pin_Type,
	ck:              engine.VG_Container_Kind,
	arr_len:         i32,
	existing_custom: string,
	allocator := context.temp_allocator,
) -> string {
	clean_ex := _strip_param_array_prefix(strings.trim_space(existing_custom))
	base_cust := ""
	if pt == .String {
		base_cust = clean_ex == "cstring" ? "" : "string"
	} else if pt == .Enum_U8 || pt == .BitSet_U8 {
		if clean_ex != "" && engine.vg_find_enum_decl(&_vs.graph, clean_ex) != nil {
			base_cust = clean_ex
		} else if len(_vs.graph.enums) > 0 {
			base_cust = _vs.graph.enums[0].name
		}
	} else if pt == .Struct_Val {
		if clean_ex != "" && !strings.has_prefix(clean_ex, "[") {
			base_cust = clean_ex
		} else if len(_vs.graph.structs) > 0 {
			base_cust = _vs.graph.structs[0].name
		}
	}
	if ck == .Fixed_Array || ck == .Bounded_Array {
		cnt := clamp(arr_len > 0 ? arr_len : 8, 1, 4096)
		base_t := base_cust != "" ? base_cust : engine.vg_pin_odin_type(pt, false)
		if ck == .Bounded_Array {
			return fmt.aprintf("[<=%d]%s", cnt, base_t, allocator = allocator)
		}
		return fmt.aprintf("[%d]%s", cnt, base_t, allocator = allocator)
	}
	return strings.clone(base_cust, allocator)
}

@(private)
_try_add_custom_event_param_with_fallback :: proc(
	proc_uid:         int,
	raw_input:        string,
	fallback_pt:      hot.Hot_Pin_Type,
	fallback_ck:      engine.VG_Container_Kind = .Single,
	fallback_arr_len: i32 = 8,
	fallback_is_ref:  bool = false,
	fallback_custom:  string = "",
) -> bool {
	trimmed := strings.trim_space(raw_input)
	if trimmed == "" do return false
	pnm: string
	pt: hot.Hot_Pin_Type
	ck: engine.VG_Container_Kind
	cust: string
	is_ref: bool
	ok: bool
	if strings.index_byte(trimmed, ':') >= 0 {
		pnm, pt, ck, cust, is_ref, ok = engine.vg_parse_param_decl(trimmed, &_vs.graph, context.temp_allocator)
	} else {
		pnm, _, _, _, _, ok = engine.vg_parse_param_decl(trimmed, &_vs.graph, context.temp_allocator)
		pt = fallback_pt
		if pt == .Exec || pt == .Delegate do pt = .Float
		ck = fallback_ck
		is_ref = fallback_is_ref
		cust = _default_custom_type_for_param(pt, ck, fallback_arr_len, fallback_custom, context.temp_allocator)
	}
	if !ok || pnm == "" do return false
	vs_push_undo()
	prev_a := context.allocator
	context.allocator = runtime.default_allocator()
	added := engine.vg_custom_proc_add_param_ex(&_vs.graph, proc_uid, pnm, pt, ck, cust, is_ref)
	context.allocator = prev_a
	if added {
		_vs.dirty_unbaked = true
		_sync_ide_blueprint_context()
	}
	return added
}

@(private)
_sync_edit_param_buffers_from_pin :: proc(op: engine.VG_Pin_Def) {
	widgets.buf_set(_vs.edit_param_spec_buf[:], engine.vg_format_param_decl(op, &_vs.graph, context.temp_allocator))
	widgets.buf_set(_vs.edit_param_name_buf[:], op.name)
	widgets.buf_set(_vs.edit_param_custom_buf[:], _strip_param_array_prefix(op.custom_type_name))
	_vs.edit_param_arr_len = _extract_param_array_len(op)
}

@(private)
_open_custom_event_param_editor :: proc(proc_uid: int, pin_idx: int) {
	nd := engine.vg_find_node(&_vs.graph, proc_uid)
	if nd == nil || nd.kind != .Custom_Proc_Entry || pin_idx < 2 || pin_idx >= len(nd.outputs) do return
	op := nd.outputs[pin_idx]
	if op.pin_type == .Exec || op.pin_type == .Delegate || op.split_parent_name != "" do return
	_vs.edit_param_uid      = proc_uid
	_vs.edit_param_pin_idx  = pin_idx
	_vs.edit_param_open_req = true
	_sync_edit_param_buffers_from_pin(op)
}

@(private = "file")
_custom_event_param_ordinal :: proc(nd: ^engine.VG_Node, pin_idx: int) -> (ord, total: int) {
	if nd == nil do return -1, 0
	ord = -1
	for pi in 2 ..< len(nd.outputs) {
		op := nd.outputs[pi]
		if op.pin_type == .Exec || op.pin_type == .Delegate || op.split_parent_name != "" do continue
		if pi == pin_idx do ord = total
		total += 1
	}
	return
}

@(private)
_draw_custom_event_param_editor_popup :: proc() {
	if _vs.edit_param_open_req {
		_vs.edit_param_open_req = false
		im.OpenPopup("##vs_edit_param_popup")
	}
	if !im.BeginPopup("##vs_edit_param_popup") do return
	defer im.EndPopup()

	p := thm.palette()
	nd := engine.vg_find_node(&_vs.graph, _vs.edit_param_uid)
	if nd == nil || nd.kind != .Custom_Proc_Entry || _vs.edit_param_pin_idx < 2 || _vs.edit_param_pin_idx >= len(nd.outputs) {
		im.TextDisabled("Parameter no longer exists")
		return
	}
	pi := _vs.edit_param_pin_idx
	op := nd.outputs[pi]
	if op.pin_type == .Exec || op.pin_type == .Delegate || op.split_parent_name != "" {
		im.TextDisabled("Not an editable parameter")
		return
	}

	cur_ck  := engine.vg_pin_container_kind(op)
	is_ref  := op.pass_mode == .By_Reference
	type_s  := engine.vg_format_param_type(op, &_vs.graph, context.temp_allocator)
	im.TextColored(_pin_color(op), "%s", fmt.ctprintf("%s Edit Parameter: %s : %s", icons.ICON_MD_EDIT, op.name, type_s))
	im.Separator()

	// 1. Power-user Odin syntax quick edit (`dmg: ^i32`, `tags: []string`, `pos: [3]f32`)
	im.TextDisabled("Odin Declaration:")
	im.SetNextItemWidth(200)
	spec_sub := im.InputTextWithHint("##ep_spec", "name: type", cstring(raw_data(_vs.edit_param_spec_buf[:])), len(_vs.edit_param_spec_buf), {.EnterReturnsTrue})
	im.SameLine(0, 4)
	if im.SmallButton("Apply##ep_spec_go") || spec_sub {
		vs_push_undo()
		prev_a := context.allocator
		context.allocator = runtime.default_allocator()
		edited := engine.vg_custom_proc_edit_param_from_spec(&_vs.graph, nd.uid, pi, widgets.buf_str(_vs.edit_param_spec_buf[:]))
		context.allocator = prev_a
		if edited {
			_vs.dirty_unbaked = true
			_sync_ide_blueprint_context()
			if nd2 := engine.vg_find_node(&_vs.graph, _vs.edit_param_uid); nd2 != nil && pi < len(nd2.outputs) {
				op     = nd2.outputs[pi]
				cur_ck = engine.vg_pin_container_kind(op)
				is_ref = op.pass_mode == .By_Reference
				_sync_edit_param_buffers_from_pin(op)
			}
		}
	}
	im.Separator()

	// 2. Visual Blueprint Parameter Controls (Name, Type, Container, ^Ref)
	im.TextDisabled("Name:")
	im.SetNextItemWidth(174)
	nm_sub := im.InputText("##ep_name", cstring(raw_data(_vs.edit_param_name_buf[:])), len(_vs.edit_param_name_buf), {.EnterReturnsTrue})
	nm_blur := im.IsItemDeactivatedAfterEdit()
	im.SameLine(0, 4)
	nm_btn := im.SmallButton("Rename##ep_ren_go")
	if nm_sub || nm_blur || nm_btn {
		want_nm := strings.trim_space(widgets.buf_str(_vs.edit_param_name_buf[:]))
		if want_nm != "" && want_nm != op.name {
			vs_push_undo()
			prev_a := context.allocator
			context.allocator = runtime.default_allocator()
			edited := engine.vg_custom_proc_edit_param(&_vs.graph, nd.uid, pi, want_nm, op.pin_type, cur_ck, op.custom_type_name, is_ref)
			context.allocator = prev_a
			if edited {
				_vs.dirty_unbaked = true
				_sync_ide_blueprint_context()
				if nd2 := engine.vg_find_node(&_vs.graph, _vs.edit_param_uid); nd2 != nil && pi < len(nd2.outputs) {
					op = nd2.outputs[pi]
					_sync_edit_param_buffers_from_pin(op)
				}
			}
		}
	}

	im.TextDisabled("Type & Container:")
	pt_i32 := i32(op.pin_type)
	if _draw_pin_type_combo("##ep_type", &pt_i32, 126.0) {
		new_pt := hot.Hot_Pin_Type(clamp(pt_i32, 0, i32(len(hot.Hot_Pin_Type) - 1)))
		if new_pt != op.pin_type {
			new_cust := _default_custom_type_for_param(new_pt, cur_ck, _vs.edit_param_arr_len, op.custom_type_name, context.temp_allocator)
			vs_push_undo()
			prev_a := context.allocator
			context.allocator = runtime.default_allocator()
			edited := engine.vg_custom_proc_edit_param(&_vs.graph, nd.uid, pi, op.name, new_pt, cur_ck, new_cust, is_ref)
			context.allocator = prev_a
			if edited {
				_vs.dirty_unbaked = true
				_sync_ide_blueprint_context()
				if nd2 := engine.vg_find_node(&_vs.graph, _vs.edit_param_uid); nd2 != nil && pi < len(nd2.outputs) {
					op = nd2.outputs[pi]
					cur_ck = engine.vg_pin_container_kind(op)
					_sync_edit_param_buffers_from_pin(op)
				}
			}
		}
	}
	im.SameLine(0, 4)
	im.SetNextItemWidth(116.0)
	if im.BeginCombo("##ep_ck", _container_creator_label(cur_ck)) {
		if next_ck, ck_ch := _draw_container_kind_menu_items(cur_ck, op.pin_type); ck_ch {
			new_cust := _default_custom_type_for_param(op.pin_type, next_ck, _vs.edit_param_arr_len, op.custom_type_name, context.temp_allocator)
			vs_push_undo()
			prev_a := context.allocator
			context.allocator = runtime.default_allocator()
			edited := engine.vg_custom_proc_edit_param(&_vs.graph, nd.uid, pi, op.name, op.pin_type, next_ck, new_cust, is_ref)
			context.allocator = prev_a
			if edited {
				_vs.dirty_unbaked = true
				_sync_ide_blueprint_context()
				if nd2 := engine.vg_find_node(&_vs.graph, _vs.edit_param_uid); nd2 != nil && pi < len(nd2.outputs) {
					op = nd2.outputs[pi]
					cur_ck = engine.vg_pin_container_kind(op)
					_sync_edit_param_buffers_from_pin(op)
				}
			}
		}
		im.EndCombo()
	}

	if cur_ck == .Fixed_Array || cur_ck == .Bounded_Array {
		im.AlignTextToFramePadding()
		im.TextDisabled("Count:")
		im.SameLine(0, 6)
		im.SetNextItemWidth(110)
		if im.InputInt("##ep_arr_len", &_vs.edit_param_arr_len, 1, 4) {
			_vs.edit_param_arr_len = clamp(_vs.edit_param_arr_len, 1, 4096)
			new_cust := _default_custom_type_for_param(op.pin_type, cur_ck, _vs.edit_param_arr_len, op.custom_type_name, context.temp_allocator)
			vs_push_undo()
			prev_a := context.allocator
			context.allocator = runtime.default_allocator()
			if engine.vg_custom_proc_edit_param(&_vs.graph, nd.uid, pi, op.name, op.pin_type, cur_ck, new_cust, is_ref) {
				_vs.dirty_unbaked = true
				_sync_ide_blueprint_context()
				if nd2 := engine.vg_find_node(&_vs.graph, _vs.edit_param_uid); nd2 != nil && pi < len(nd2.outputs) {
					op = nd2.outputs[pi]
					_sync_edit_param_buffers_from_pin(op)
				}
			}
			context.allocator = prev_a
		}
	}

	if op.pin_type == .Enum_U8 || op.pin_type == .BitSet_U8 {
		cur_en := _strip_param_array_prefix(op.custom_type_name)
		im.SetNextItemWidth(246)
		if im.BeginCombo("##ep_enum", cur_en != "" ? fmt.ctprintf("%s", cur_en) : cstring("<Select Enum>")) {
			for ed in _vs.graph.enums {
				if im.Selectable(fmt.ctprintf("%s", ed.name), cur_en == ed.name) {
					new_cust := _default_custom_type_for_param(op.pin_type, cur_ck, _vs.edit_param_arr_len, ed.name, context.temp_allocator)
					vs_push_undo()
					prev_a := context.allocator
					context.allocator = runtime.default_allocator()
					if engine.vg_custom_proc_edit_param(&_vs.graph, nd.uid, pi, op.name, op.pin_type, cur_ck, new_cust, is_ref) {
						_vs.dirty_unbaked = true
						_sync_ide_blueprint_context()
						if nd2 := engine.vg_find_node(&_vs.graph, _vs.edit_param_uid); nd2 != nil && pi < len(nd2.outputs) {
							op = nd2.outputs[pi]
							cur_en = _strip_param_array_prefix(op.custom_type_name)
							_sync_edit_param_buffers_from_pin(op)
						}
					}
					context.allocator = prev_a
				}
			}
			im.EndCombo()
		}
	} else if op.pin_type == .Struct_Val {
		cur_st := _strip_param_array_prefix(op.custom_type_name)
		if len(_vs.graph.structs) > 0 {
			im.SetNextItemWidth(246)
			if im.BeginCombo("##ep_struct", cur_st != "" ? fmt.ctprintf("%s", cur_st) : cstring("<Select Struct>")) {
				for sd in _vs.graph.structs {
					if im.Selectable(fmt.ctprintf("%s", sd.name), cur_st == sd.name) {
						new_cust := _default_custom_type_for_param(op.pin_type, cur_ck, _vs.edit_param_arr_len, sd.name, context.temp_allocator)
						vs_push_undo()
						prev_a := context.allocator
						context.allocator = runtime.default_allocator()
						if engine.vg_custom_proc_edit_param(&_vs.graph, nd.uid, pi, op.name, op.pin_type, cur_ck, new_cust, is_ref) {
							_vs.dirty_unbaked = true
							_sync_ide_blueprint_context()
							if nd2 := engine.vg_find_node(&_vs.graph, _vs.edit_param_uid); nd2 != nil && pi < len(nd2.outputs) {
								op = nd2.outputs[pi]
								cur_st = _strip_param_array_prefix(op.custom_type_name)
								_sync_edit_param_buffers_from_pin(op)
							}
						}
						context.allocator = prev_a
					}
				}
				im.EndCombo()
			}
		}
		im.SetNextItemWidth(190)
		ct_sub := im.InputTextWithHint("##ep_cust_t", "Custom Odin type...", cstring(raw_data(_vs.edit_param_custom_buf[:])), len(_vs.edit_param_custom_buf), {.EnterReturnsTrue})
		im.SameLine(0, 4)
		if im.SmallButton("Set##ep_ct_go") || ct_sub {
			ct_s := strings.trim_space(widgets.buf_str(_vs.edit_param_custom_buf[:]))
			if ct_s != "" {
				new_cust := _default_custom_type_for_param(.Struct_Val, cur_ck, _vs.edit_param_arr_len, ct_s, context.temp_allocator)
				vs_push_undo()
				prev_a := context.allocator
				context.allocator = runtime.default_allocator()
				if engine.vg_custom_proc_edit_param(&_vs.graph, nd.uid, pi, op.name, .Struct_Val, cur_ck, new_cust, is_ref) {
					_vs.dirty_unbaked = true
					_sync_ide_blueprint_context()
					if nd2 := engine.vg_find_node(&_vs.graph, _vs.edit_param_uid); nd2 != nil && pi < len(nd2.outputs) {
						op = nd2.outputs[pi]
						_sync_edit_param_buffers_from_pin(op)
					}
				}
				context.allocator = prev_a
			}
		}
	}

	ref_tmp := is_ref
	if im.Checkbox("Pass by Reference (^T)##ep_ref", &ref_tmp) {
		vs_push_undo()
		prev_a := context.allocator
		context.allocator = runtime.default_allocator()
		if engine.vg_custom_proc_edit_param(&_vs.graph, nd.uid, pi, op.name, op.pin_type, cur_ck, op.custom_type_name, ref_tmp) {
			_vs.dirty_unbaked = true
			_sync_ide_blueprint_context()
			if nd2 := engine.vg_find_node(&_vs.graph, _vs.edit_param_uid); nd2 != nil && pi < len(nd2.outputs) {
				op = nd2.outputs[pi]
				_sync_edit_param_buffers_from_pin(op)
			}
		}
		context.allocator = prev_a
	}

	im.Separator()
	ord, tot := _custom_event_param_ordinal(nd, pi)
	can_up   := ord > 0
	can_down := ord >= 0 && ord + 1 < tot
	if !can_up do im.BeginDisabled()
	if im.SmallButton(fmt.ctprintf("%s Up##ep_up", icons.ICON_MD_ARROW_DROP_UP)) {
		saved_nm := strings.clone(op.name, context.temp_allocator)
		vs_push_undo()
		prev_a := context.allocator
		context.allocator = runtime.default_allocator()
		moved := engine.vg_custom_proc_move_param(&_vs.graph, nd.uid, pi, -1)
		context.allocator = prev_a
		if moved {
			_vs.dirty_unbaked = true
			_sync_ide_blueprint_context()
			if nd2 := engine.vg_find_node(&_vs.graph, _vs.edit_param_uid); nd2 != nil {
				for k in 2 ..< len(nd2.outputs) {
					if nd2.outputs[k].split_parent_name == "" && nd2.outputs[k].name == saved_nm {
						_vs.edit_param_pin_idx = k
						break
					}
				}
			}
		}
	}
	if !can_up do im.EndDisabled()
	im.SameLine(0, 4)
	if !can_down do im.BeginDisabled()
	if im.SmallButton(fmt.ctprintf("%s Down##ep_dn", icons.ICON_MD_ARROW_DROP_DOWN)) {
		saved_nm := strings.clone(op.name, context.temp_allocator)
		vs_push_undo()
		prev_a := context.allocator
		context.allocator = runtime.default_allocator()
		moved := engine.vg_custom_proc_move_param(&_vs.graph, nd.uid, pi, +1)
		context.allocator = prev_a
		if moved {
			_vs.dirty_unbaked = true
			_sync_ide_blueprint_context()
			if nd2 := engine.vg_find_node(&_vs.graph, _vs.edit_param_uid); nd2 != nil {
				for k in 2 ..< len(nd2.outputs) {
					if nd2.outputs[k].split_parent_name == "" && nd2.outputs[k].name == saved_nm {
						_vs.edit_param_pin_idx = k
						break
					}
				}
			}
		}
	}
	if !can_down do im.EndDisabled()
	im.SameLine(0, 8)
	im.PushStyleColorImVec4(.Text, p.status_error)
	if im.SmallButton(fmt.ctprintf("%s Remove##ep_rem", icons.ICON_MD_DELETE)) {
		vs_push_undo()
		prev_a := context.allocator
		context.allocator = runtime.default_allocator()
		if engine.vg_custom_proc_remove_param(&_vs.graph, nd.uid, op.name) {
			_vs.dirty_unbaked = true
			_sync_ide_blueprint_context()
		}
		context.allocator = prev_a
		_vs.edit_param_uid = 0
		im.PopStyleColor()
		im.CloseCurrentPopup()
		return
	}
	im.PopStyleColor()
	im.SameLine(0, 8)
	if im.SmallButton("Done##ep_done") {
		im.CloseCurrentPopup()
	}
}

@(private)
_next_unique_custom_event_name :: proc(base_hint: string, allocator := context.temp_allocator) -> string {
	base := base_hint != "" ? base_hint : "On_Custom_Event"
	if engine.vg_find_custom_proc_node(&_vs.graph, base) == nil {
		return strings.clone(base, allocator)
	}
	suffix := 2
	for {
		cand := fmt.tprintf("%s_%d", base, suffix)
		if engine.vg_find_custom_proc_node(&_vs.graph, cand) == nil {
			return strings.clone(cand, allocator)
		}
		suffix += 1
	}
}

@(private)
_connect_vg_wire_checked :: proc(from_uid, from_pin, to_uid, to_pin: int, push_undo := true) -> bool {
	src_n := engine.vg_find_node(&_vs.graph, from_uid)
	dst_n := engine.vg_find_node(&_vs.graph, to_uid)
	if src_n == nil || dst_n == nil || from_uid == to_uid do return false
	if from_pin < 0 || from_pin >= len(src_n.outputs) do return false
	if to_pin < 0 || to_pin >= len(dst_n.inputs) do return false

	src_def := src_n.outputs[from_pin]
	dst_def := dst_n.inputs[to_pin]
	direct_ok, needs_cast := false, false
	if dst_n.kind == .Math_Expr {
		direct_ok, _ = engine.vg_can_connect_math_expr_wildcard(src_def)
	} else {
		direct_ok, needs_cast, _ = engine.vg_can_connect_or_autocast_pins(src_def, dst_def)
	}
	if !direct_ok && !needs_cast do return false

	if push_undo do vs_push_undo()
	prev_a := context.allocator
	context.allocator = _vs_alloc()
	defer context.allocator = prev_a
	for wi := len(_vs.graph.wires) - 1; wi >= 0; wi -= 1 {
		ew := _vs.graph.wires[wi]
		if (ew.to_uid == to_uid && ew.to_pin == to_pin && dst_def.pin_type != .Exec) ||
		   (src_def.pin_type == .Exec && ew.from_uid == from_uid && ew.from_pin == from_pin) {
			ordered_remove(&_vs.graph.wires, wi)
		}
	}

	if needs_cast && !direct_ok {
		src_pos   := src_n.pos
		dst_pos   := dst_n.pos
		cur_sub   := _active_subgraph_str()
		src_owner := (src_n.kind == .Custom_Proc_Entry && cur_sub == "") ? "" : src_n.owner_proc
		owner     := dst_n.owner_proc != "" ? dst_n.owner_proc : src_owner
		mid       := [2]f32{(src_pos.x + dst_pos.x) * 0.5, (src_pos.y + dst_pos.y) * 0.5}
		cast_uid  := engine.vg_add_node(&_vs.graph, .Auto_Cast, mid)
		if cn := engine.vg_find_node(&_vs.graph, cast_uid); cn != nil {
			if owner != "" {
				if cn.owner_proc != "" do delete(cn.owner_proc)
				cn.owner_proc = strings.clone(owner)
			}
			if len(cn.inputs) > 0 {
				cn.inputs[0].pin_type       = src_def.pin_type
				cn.inputs[0].is_array       = src_def.is_array
				cn.inputs[0].is_addressable = src_def.is_addressable
				if cn.inputs[0].custom_type_name != "" do delete(cn.inputs[0].custom_type_name)
				cn.inputs[0].custom_type_name = src_def.custom_type_name != "" ? strings.clone(src_def.custom_type_name) : ""
			}
			if len(cn.outputs) > 0 {
				cn.outputs[0].pin_type = dst_def.pin_type
				cn.outputs[0].is_array = dst_def.is_array
				if cn.outputs[0].custom_type_name != "" do delete(cn.outputs[0].custom_type_name)
				cn.outputs[0].custom_type_name = dst_def.custom_type_name != "" ? strings.clone(dst_def.custom_type_name) : ""
			}
			delete(cn.title)
			src_tl := src_def.custom_type_name != "" ? src_def.custom_type_name : engine.vg_pin_odin_type(src_def.pin_type, false)
			dst_tl := dst_def.custom_type_name != "" ? dst_def.custom_type_name : (dst_def.pin_type == .String ? "string" : engine.vg_pin_odin_type(dst_def.pin_type, false))
			if dst_def.pin_type == .String && dst_def.custom_type_name != "cstring" {
				cn.title = strings.clone(fmt.tprintf("ToString (%s)", src_tl))
			} else {
				cn.title = strings.clone(fmt.tprintf("%s -> %s", src_tl, dst_tl))
			}
		}
		append(&_vs.graph.wires, engine.VG_Wire{from_uid = from_uid, from_pin = from_pin, to_uid = cast_uid, to_pin = 0})
		append(&_vs.graph.wires, engine.VG_Wire{from_uid = cast_uid, from_pin = 0, to_uid = to_uid, to_pin = to_pin})
		// `vg_add_node` may reallocate `_vs.graph.nodes`; re-resolve `dst_n` before touching its inputs!
		dst_n = engine.vg_find_node(&_vs.graph, to_uid)
	} else {
		append(&_vs.graph.wires, engine.VG_Wire{
			from_uid = from_uid,
			from_pin = from_pin,
			to_uid   = to_uid,
			to_pin   = to_pin,
		})
		if dst_def.pin_type == .Delegate && src_n.kind == .Custom_Proc_Entry && src_n.hot_proc_target != "" {
			if dst_n.hot_proc_target != "" do delete(dst_n.hot_proc_target)
			dst_n.hot_proc_target = strings.clone(src_n.hot_proc_target)
		}
	}
	if dst_n != nil && dst_n.kind == .Math_Expr {
		engine.vg_sync_math_expr_pins(&_vs.graph, dst_n)
	}
	if dst_n != nil && to_pin >= 0 && to_pin < len(dst_n.inputs) && dst_n.inputs[to_pin].bound_expr != "" {
		engine.vg_pin_set_bound_expr(&dst_n.inputs[to_pin], "")
	}
	_vs.selected_node_uid = to_uid
	_vs.selected_var_idx  = -1
	_vs.dirty_unbaked     = true
	return true
}

@(private)
_is_exec_wire_hot :: proc(bb: ^engine.VG_Runtime_Blackboard, src_uid, dst_uid: int) -> bool {
	if bb == nil || len(bb.last_exec_path) < 2 do return false
	for k := 0; k < len(bb.last_exec_path) - 1; k += 1 {
		if bb.last_exec_path[k] == src_uid && bb.last_exec_path[k + 1] == dst_uid {
			return true
		}
	}
	return false
}

@(private)
_sever_wires_on_pin :: proc(node_uid, pin_idx: int, is_out: bool, push_undo := true) -> int {
	removed := 0
	dirty_expr_uids := make([dynamic]int, 0, 2, context.temp_allocator)
	for wi := len(_vs.graph.wires) - 1; wi >= 0; wi -= 1 {
		w := _vs.graph.wires[wi]
		match := (is_out && w.from_uid == node_uid && w.from_pin == pin_idx) ||
		         (!is_out && w.to_uid == node_uid && w.to_pin == pin_idx)
		if match {
			if push_undo && removed == 0 do vs_push_undo()
			if tn := engine.vg_find_node(&_vs.graph, w.to_uid); tn != nil && tn.kind == .Math_Expr {
				append(&dirty_expr_uids, w.to_uid)
			}
			ordered_remove(&_vs.graph.wires, wi)
			removed += 1
		}
	}
	if len(dirty_expr_uids) > 0 {
		prev_a := context.allocator
		context.allocator = _vs_alloc()
		for eu in dirty_expr_uids {
			if en := engine.vg_find_node(&_vs.graph, eu); en != nil && en.kind == .Math_Expr {
				engine.vg_sync_math_expr_pins(&_vs.graph, en)
			}
		}
		context.allocator = prev_a
	}
	if removed > 0 do _vs.dirty_unbaked = true
	return removed
}

@(private)
_insert_reroute_knot_on_wire :: proc(wire_idx: int, canvas_pos: [2]f32) {
	if wire_idx < 0 || wire_idx >= len(_vs.graph.wires) do return
	w := _vs.graph.wires[wire_idx]
	src_n := engine.vg_find_node(&_vs.graph, w.from_uid)
	if src_n == nil || w.from_pin < 0 || w.from_pin >= len(src_n.outputs) do return
	pdef := src_n.outputs[w.from_pin]
	cur_sub := _active_subgraph_str()
	src_owner := (src_n.kind == .Custom_Proc_Entry && cur_sub == "") ? "" : (src_n.owner_proc != "" ? strings.clone(src_n.owner_proc, context.temp_allocator) : cur_sub)

	vs_push_undo()
	prev_a := context.allocator
	context.allocator = _vs_alloc()
	defer context.allocator = prev_a
	knot_arg := pdef.pin_type == .Exec ? "Exec" : ""
	k_uid := engine.vg_add_node(&_vs.graph, .Reroute_Knot, canvas_pos, knot_arg)
	if kn := engine.vg_find_node(&_vs.graph, k_uid); kn != nil {
		if src_owner != "" {
			if kn.owner_proc != "" do delete(kn.owner_proc)
			kn.owner_proc = strings.clone(src_owner)
		}
		if len(kn.inputs) > 0 {
			kn.inputs[0].pin_type       = pdef.pin_type
			kn.inputs[0].is_array       = pdef.is_array
			kn.inputs[0].pass_mode      = pdef.pass_mode
			kn.inputs[0].container_kind = pdef.container_kind
			kn.inputs[0].is_addressable = pdef.is_addressable
			if kn.inputs[0].custom_type_name != "" do delete(kn.inputs[0].custom_type_name)
			kn.inputs[0].custom_type_name = pdef.custom_type_name != "" ? strings.clone(pdef.custom_type_name) : ""
			if kn.inputs[0].enum_variants != "" do delete(kn.inputs[0].enum_variants)
			kn.inputs[0].enum_variants = pdef.enum_variants != "" ? strings.clone(pdef.enum_variants) : ""
		}
		if len(kn.outputs) > 0 {
			kn.outputs[0].pin_type       = pdef.pin_type
			kn.outputs[0].is_array       = pdef.is_array
			kn.outputs[0].pass_mode      = pdef.pass_mode
			kn.outputs[0].container_kind = pdef.container_kind
			kn.outputs[0].is_addressable = pdef.is_addressable
			if kn.outputs[0].custom_type_name != "" do delete(kn.outputs[0].custom_type_name)
			kn.outputs[0].custom_type_name = pdef.custom_type_name != "" ? strings.clone(pdef.custom_type_name) : ""
			if kn.outputs[0].enum_variants != "" do delete(kn.outputs[0].enum_variants)
			kn.outputs[0].enum_variants = pdef.enum_variants != "" ? strings.clone(pdef.enum_variants) : ""
		}
	}
	ordered_remove(&_vs.graph.wires, wire_idx)
	append(&_vs.graph.wires, engine.VG_Wire{from_uid = w.from_uid, from_pin = w.from_pin, to_uid = k_uid, to_pin = 0})
	append(&_vs.graph.wires, engine.VG_Wire{from_uid = k_uid, from_pin = 0, to_uid = w.to_uid, to_pin = w.to_pin})
	_vs.selected_node_uid = k_uid
	_vs.selected_var_idx  = -1
	_vs.dirty_unbaked     = true
	_vs.last_edit_origin  = .Visual_Graph
}

@(private = "file")
_copy_pin_type_meta :: proc(dst_name: string, src: engine.VG_Pin_Def, alloc: runtime.Allocator) -> engine.VG_Pin_Def {
	ck := engine.vg_pin_container_kind(src)
	return engine.VG_Pin_Def{
		name             = strings.clone(dst_name, alloc),
		pin_type         = src.pin_type,
		pass_mode        = src.pass_mode,
		is_addressable   = src.is_addressable,
		container_kind   = ck,
		is_array         = ck != .Single,
		custom_type_name = src.custom_type_name != "" ? strings.clone(src.custom_type_name, alloc) : "",
		enum_variants    = src.enum_variants != "" ? strings.clone(src.enum_variants, alloc) : "",
	}
}

@(private)
_collapse_selected_to_odin_node :: proc() -> bool {
	sel_uids := make([dynamic]int, 0, 8, context.temp_allocator)
	sum_pos  := [2]f32{0, 0}
	for &n, ni in _vs.graph.nodes {
		if !_is_node_visible_in_subgraph(&n) do continue
		if n.kind == .Event_Init || n.kind == .Event_Tick || n.kind == .Event_Destroy || n.kind == .Event_On_Trigger ||
		   n.kind == .Event_On_Hit || n.kind == .Event_On_Overlap_Enter || n.kind == .Event_On_Overlap_Exit || n.kind == .Event_On_Gameplay_Event || n.kind == .Event_Rig_Eval || n.kind == .Custom_Proc_Entry {
			continue
		}
		if nc.canvas_is_selected(&_vs.canvas, ni) || n.uid == _vs.selected_node_uid {
			dup := false
			for u in sel_uids do if u == n.uid { dup = true; break }
			if !dup {
				append(&sel_uids, n.uid)
				sum_pos += n.pos
			}
		}
	}
	if len(sel_uids) == 0 do return false

	in_sel :: proc(uids: []int, uid: int) -> bool {
		for u in uids do if u == uid do return true
		return false
	}

	_Pin_Key :: struct {
		uid:  int,
		pin:  int,
		pdef: engine.VG_Pin_Def,
	}
	ext_in  := make([dynamic]_Pin_Key, 0, 8, context.temp_allocator)
	ext_out := make([dynamic]_Pin_Key, 0, 8, context.temp_allocator)

	for w in _vs.graph.wires {
		from_in := in_sel(sel_uids[:], w.from_uid)
		to_in   := in_sel(sel_uids[:], w.to_uid)
		if !from_in && to_in {
			if dn := engine.vg_find_node(&_vs.graph, w.to_uid); dn != nil && w.to_pin >= 0 && w.to_pin < len(dn.inputs) {
				dp := dn.inputs[w.to_pin]
				if dp.pin_type != .Exec {
					found := false
					for ek in ext_in do if ek.uid == w.from_uid && ek.pin == w.from_pin { found = true; break }
					if !found do append(&ext_in, _Pin_Key{uid = w.from_uid, pin = w.from_pin, pdef = dp})
				}
			}
		} else if from_in && !to_in {
			if sn := engine.vg_find_node(&_vs.graph, w.from_uid); sn != nil && w.from_pin >= 0 && w.from_pin < len(sn.outputs) {
				sp := sn.outputs[w.from_pin]
				if sp.pin_type != .Exec {
					found := false
					for ek in ext_out do if ek.uid == w.from_uid && ek.pin == w.from_pin { found = true; break }
					if !found do append(&ext_out, _Pin_Key{uid = w.from_uid, pin = w.from_pin, pdef = sp})
				}
			}
		}
	}

	vs_push_undo()
	prev_a := context.allocator
	context.allocator = _vs_alloc()
	defer context.allocator = prev_a
	centroid := [2]f32{sum_pos.x / f32(len(sel_uids)), sum_pos.y / f32(len(sel_uids))}
	new_uid := engine.vg_add_node(&_vs.graph, .Odin_Function_Node, centroid, "Collapsed_Odin_Block")
	if nn := engine.vg_find_node(&_vs.graph, new_uid); nn != nil {
		sub := _active_subgraph_str()
		if sub != "" {
			if nn.owner_proc != "" do delete(nn.owner_proc)
			nn.owner_proc = strings.clone(sub)
		}
		for len(nn.inputs) > 1 {
			p := pop(&nn.inputs)
			_vs_destroy_pin_strings(&p)
		}
		for len(nn.outputs) > 1 {
			p := pop(&nn.outputs)
			_vs_destroy_pin_strings(&p)
		}
		for ek, idx in ext_in {
			base := sanitize_odin_ident(ek.pdef.name, context.temp_allocator)
			if base == "" do base = "in"
			pnm := fmt.tprintf("%s_%d", base, idx)
			append(&nn.inputs, _copy_pin_type_meta(pnm, ek.pdef, _vs_alloc()))
		}
		for ek, idx in ext_out {
			base := sanitize_odin_ident(ek.pdef.name, context.temp_allocator)
			if base == "" do base = "out"
			pnm := fmt.tprintf("%s_%d", base, idx)
			append(&nn.outputs, _copy_pin_type_meta(pnm, ek.pdef, _vs_alloc()))
		}
		sb := strings.builder_make(context.temp_allocator)
		fmt.sbprintf(&sb, "// Collapsed %d BP_Nodes into native Odin scope:\n", len(sel_uids))
		for uid in sel_uids {
			if sn := engine.vg_find_node(&_vs.graph, uid); sn != nil {
				fmt.sbprintf(&sb, "//   - #%d %s\n", sn.uid, sn.title)
			}
		}
		for opi := 1; opi < len(nn.outputs); opi += 1 {
			if opi - 1 < len(nn.inputs) - 1 && nn.inputs[opi].pin_type == nn.outputs[opi].pin_type {
				fmt.sbprintf(&sb, "%s = %s\n", nn.outputs[opi].name, nn.inputs[opi].name)
			}
		}
		if nn.odin_body != "" do delete(nn.odin_body)
		nn.odin_body = strings.clone(strings.to_string(sb))
	}

	for wi := len(_vs.graph.wires) - 1; wi >= 0; wi -= 1 {
		w := &_vs.graph.wires[wi]
		from_in := in_sel(sel_uids[:], w.from_uid)
		to_in   := in_sel(sel_uids[:], w.to_uid)
		if from_in && to_in {
			ordered_remove(&_vs.graph.wires, wi)
		} else if !from_in && to_in {
			dn := engine.vg_find_node(&_vs.graph, w.to_uid)
			if dn != nil && w.to_pin >= 0 && w.to_pin < len(dn.inputs) && dn.inputs[w.to_pin].pin_type == .Exec {
				w.to_uid = new_uid
				w.to_pin = 0
			} else {
				mapped := 1
				for ek, idx in ext_in {
					if ek.uid == w.from_uid && ek.pin == w.from_pin { mapped = 1 + idx; break }
				}
				w.to_uid = new_uid
				w.to_pin = mapped
			}
		} else if from_in && !to_in {
			sn := engine.vg_find_node(&_vs.graph, w.from_uid)
			if sn != nil && w.from_pin >= 0 && w.from_pin < len(sn.outputs) && sn.outputs[w.from_pin].pin_type == .Exec {
				w.from_uid = new_uid
				w.from_pin = 0
			} else {
				mapped := 1
				for ek, idx in ext_out {
					if ek.uid == w.from_uid && ek.pin == w.from_pin { mapped = 1 + idx; break }
				}
				w.from_uid = new_uid
				w.from_pin = mapped
			}
		}
	}

	for uid in sel_uids {
		_delete_node_by_uid(uid, false)
	}
	nc.canvas_clear_selection(&_vs.canvas)
	for n, ni in _vs.graph.nodes {
		if n.uid == new_uid { nc.canvas_set_selected(&_vs.canvas, ni, true); break }
	}
	_vs.selected_node_uid = new_uid
	_vs.selected_var_idx  = -1
	_vs.dirty_unbaked     = true
	_sync_ide_blueprint_context()
	return true
}

@(private)
_draw_pin_right_click_popup :: proc() {
	if !im.BeginPopup("##vs_pin_context_popup") do return
	defer im.EndPopup()

	nd := engine.vg_find_node(&_vs.graph, _vs.pin_ctx_uid)
	if nd == nil {
		im.TextDisabled("Pin no longer exists")
		return
	}
	pins := _vs.pin_ctx_is_out ? nd.outputs[:] : nd.inputs[:]
	if _vs.pin_ctx_idx < 0 || _vs.pin_ctx_idx >= len(pins) {
		im.TextDisabled("Invalid pin index")
		return
	}
	pdef := pins[_vs.pin_ctx_idx]
	im.TextColored(_pin_color(pdef), "%s", fmt.ctprintf("%s (%s)", pdef.name, pdef.custom_type_name != "" ? pdef.custom_type_name : engine.vg_pin_odin_type(pdef.pin_type, pdef.is_array)))
	im.Separator()

	if nd.kind == .Custom_Proc_Entry && _vs.pin_ctx_is_out && _vs.pin_ctx_idx >= 2 && pdef.pin_type != .Exec && pdef.pin_type != .Delegate && pdef.split_parent_name == "" {
		if im.MenuItem(fmt.ctprintf("%s Edit Parameter '%s'...", icons.ICON_MD_EDIT, pdef.name)) {
			_open_custom_event_param_editor(nd.uid, _vs.pin_ctx_idx)
			im.CloseCurrentPopup()
			return
		}
		ord, tot := _custom_event_param_ordinal(nd, _vs.pin_ctx_idx)
		if ord > 0 {
			if im.MenuItem(fmt.ctprintf("%s Move Parameter Up", icons.ICON_MD_ARROW_DROP_UP)) {
				vs_push_undo()
				prev_a := context.allocator
				context.allocator = runtime.default_allocator()
				if engine.vg_custom_proc_move_param(&_vs.graph, nd.uid, _vs.pin_ctx_idx, -1) {
					_vs.dirty_unbaked = true
					_sync_ide_blueprint_context()
				}
				context.allocator = prev_a
				return
			}
		}
		if ord >= 0 && ord + 1 < tot {
			if im.MenuItem(fmt.ctprintf("%s Move Parameter Down", icons.ICON_MD_ARROW_DROP_DOWN)) {
				vs_push_undo()
				prev_a := context.allocator
				context.allocator = runtime.default_allocator()
				if engine.vg_custom_proc_move_param(&_vs.graph, nd.uid, _vs.pin_ctx_idx, +1) {
					_vs.dirty_unbaked = true
					_sync_ide_blueprint_context()
				}
				context.allocator = prev_a
				return
			}
		}
		if im.MenuItem(fmt.ctprintf("%s Remove Parameter '%s'", icons.ICON_MD_DELETE, pdef.name)) {
			vs_push_undo()
			prev_a := context.allocator
			context.allocator = runtime.default_allocator()
			if engine.vg_custom_proc_remove_param(&_vs.graph, nd.uid, pdef.name) {
				_vs.dirty_unbaked = true
				_sync_ide_blueprint_context()
			}
			context.allocator = prev_a
			return
		}
		im.Separator()
	}

	if engine.vg_can_split_pin(&_vs.graph, pdef, _vs.pin_ctx_is_out) {
		if im.MenuItem("Split Pin Inline (Components / Fields)") {
			vs_push_undo()
			prev_a := context.allocator
			context.allocator = _vs_alloc()
			if engine.vg_split_pin_inline(&_vs.graph, _vs.pin_ctx_uid, _vs.pin_ctx_is_out, _vs.pin_ctx_idx) {
				_vs.dirty_unbaked = true
			}
			context.allocator = prev_a
		}
	}
	if pdef.split_expanded || pdef.split_parent_name != "" {
		if im.MenuItem("Recombine Split Pin") {
			vs_push_undo()
			prev_a := context.allocator
			context.allocator = _vs_alloc()
			if engine.vg_recombine_split_pin(&_vs.graph, _vs.pin_ctx_uid, _vs.pin_ctx_is_out, _vs.pin_ctx_idx) {
				_prune_oob_wires_for_node(_vs.pin_ctx_uid)
				_vs.dirty_unbaked = true
			}
			context.allocator = prev_a
		}
	}
	if pdef.pin_type != .Exec && pdef.pin_type != .Delegate {
		if im.MenuItem("Promote to Variable") {
			vs_push_undo()
			prev_alloc := context.allocator
			context.allocator = runtime.default_allocator()
			defer context.allocator = prev_alloc
			nd_uid   := nd.uid
			nd_pos   := nd.pos
			nd_owner := nd.owner_proc != "" ? strings.clone(nd.owner_proc, context.temp_allocator) : ""
			base := sanitize_odin_ident(pdef.name, context.temp_allocator)
			if base == "" do base = "promoted_var"
			vnm := base
			suf := 2
			for engine.vg_find_var_index(&_vs.graph, vnm) >= 0 {
				vnm = fmt.tprintf("%s_%d", base, suf)
				suf += 1
			}
			append(&_vs.graph.variables, _vs_build_promoted_var_decl(vnm, pdef, pdef.custom_type_name, _vs_alloc()))
			vpos := nd_pos + (_vs.pin_ctx_is_out ? [2]f32{300, 0} : [2]f32{-290, 0})
			vkind: engine.VG_Node_Kind = _vs.pin_ctx_is_out ? .Set_Variable : .Get_Variable
			v_uid := engine.vg_add_node(&_vs.graph, vkind, vpos, vnm)
			if vn := engine.vg_find_node(&_vs.graph, v_uid); vn != nil {
				if nd_owner != "" {
					if vn.owner_proc != "" do delete(vn.owner_proc)
					vn.owner_proc = strings.clone(nd_owner)
				}
				compat := engine.vg_find_compatible_pin_on_node(_vs.pin_ctx_is_out, pdef, vn)
				if compat >= 0 {
					if _vs.pin_ctx_is_out {
						_connect_vg_wire_checked(nd_uid, _vs.pin_ctx_idx, v_uid, compat, push_undo = false)
					} else {
						_connect_vg_wire_checked(v_uid, compat, _vs.pin_ctx_uid, _vs.pin_ctx_idx, push_undo = false)
					}
				}
			}
			_vs.dirty_unbaked = true
			_sync_ide_blueprint_context()
		}
	}
	if im.MenuItem("Disconnect All Wires [Alt+Click]") {
		_sever_wires_on_pin(_vs.pin_ctx_uid, _vs.pin_ctx_idx, _vs.pin_ctx_is_out, push_undo = true)
	}
}

@(private)
_create_and_wire_custom_event_for_node :: proc(dst_uid, dst_pin: int, spawn_pos: [2]f32) -> int {
	dst_n := engine.vg_find_node(&_vs.graph, dst_uid)
	if dst_n == nil do return 0
	hint := "Bound_Event"
	if dst_n.action_name != "" {
		hint = dst_n.action_name
	} else if dst_n.delegate_name != "" {
		hint = dst_n.delegate_name
	}
	base := fmt.tprintf("On_%s", sanitize_odin_ident(hint, context.temp_allocator))
	cand := _next_unique_custom_event_name(base, context.temp_allocator)

	vs_push_undo()
	prev_a := context.allocator
	context.allocator = _vs_alloc()
	p_uid := engine.vg_add_node(&_vs.graph, .Custom_Proc_Entry, spawn_pos, cand)
	if dst_after := engine.vg_find_node(&_vs.graph, dst_uid); dst_after != nil && dst_after.kind == .Call_Blueprint_Proc {
		old_in, old_out := _vs_snapshot_node_pins(dst_after)
		engine.vg_configure_call_blueprint_proc(&_vs.graph, dst_after, cand)
		_vs_remap_and_prune_wires_after_reconfig(dst_uid, old_in, old_out)
	}
	context.allocator = prev_a
	_connect_vg_wire_checked(p_uid, 0, dst_uid, dst_pin, push_undo = false)
	_vs.selected_node_uid = p_uid
	_vs.selected_var_idx  = -1
	_vs.dirty_unbaked     = true
	_sync_ide_blueprint_context()
	return p_uid
}

@(private)
_draw_inline_target_proc_combo :: proc(b: ^nc.BP_Node_Ctx, n: ^engine.VG_Node, out_create_evt_uid: ^int = nil) {
	nc.canvas_bp_node_param(b, "Target Proc")
	cur_lbl := n.hot_proc_target != "" ? n.hot_proc_target : "<Select Custom Event>"
	if im.BeginCombo(fmt.ctprintf("##inl_tproc_%d", n.uid), fmt.ctprintf("%s %s", icons.ICON_MD_DIAMOND, cur_lbl)) {
		for &cn in _vs.graph.nodes {
			if cn.kind != .Custom_Proc_Entry || cn.hot_proc_target == "" do continue
			pnm := cn.hot_proc_target
			if im.Selectable(fmt.ctprintf("%s %s", icons.ICON_MD_DIAMOND, pnm), n.hot_proc_target == pnm) {
				vs_push_undo()
				if n.kind == .Call_Blueprint_Proc {
					old_in, old_out := _vs_snapshot_node_pins(n)
					prev_a := context.allocator
					context.allocator = _vs_alloc()
					engine.vg_configure_call_blueprint_proc(&_vs.graph, n, pnm)
					context.allocator = prev_a
					_vs_remap_and_prune_wires_after_reconfig(n.uid, old_in, old_out)
				} else {
					_vs_replace_str(&n.hot_proc_target, pnm)
					if len(n.inputs) > 1 && n.inputs[1].pin_type == .Delegate {
						_connect_vg_wire_checked(cn.uid, 0, n.uid, 1, push_undo = false)
					}
				}
				_vs.dirty_unbaked = true
			}
		}
		im.Separator()
		if im.Selectable("+ Create & Wire Custom Event...") {
			if out_create_evt_uid != nil {
				out_create_evt_uid^ = n.uid
			}
		}
		im.EndCombo()
	}

	if len(n.inputs) > 1 && n.inputs[1].pin_type == .Delegate {
		new_evt_lbl := fmt.ctprintf("%s + New Custom Event##inl_newevt_%d", icons.ICON_MD_DIAMOND, n.uid)
		nc.canvas_bp_node_note_body_width(b, im.CalcTextSize(new_evt_lbl).x + 24.0 * _vs.canvas.zoom)
		if im.SmallButton(new_evt_lbl) && out_create_evt_uid != nil {
			out_create_evt_uid^ = n.uid
		}
		widgets.tooltip("Create a new Custom Event (`Custom_Proc_Entry`) BP_Node on this graph and wire its cyan Delegate pin into `Target Proc`.")
	}
}

Delegate_Bind_Target_Kind :: enum u8 {
	Custom_Event,
	Hot_Proc,
}

Delegate_Bind_Target :: struct {
	kind:        Delegate_Bind_Target_Kind,
	name:        string,
	source_file: string,
	node_uid:    int,
}

// Collects all bindable targets for a `.Delegate` pin (`Custom_Proc_Entry` nodes on the
// active Blueprint graph plus `@(hot_proc)` targets), filtered by `query`.
collect_delegate_pin_bind_targets :: proc(
	g:               ^engine.Visual_Graph,
	query:           string = "",
	extra_hot_procs: []string = nil,
	allocator := context.temp_allocator,
) -> [dynamic]Delegate_Bind_Target {
	out   := make([dynamic]Delegate_Bind_Target, 0, 16, allocator)
	seen  := make(map[string]bool, 32, context.temp_allocator)
	terms := widgets.search_terms(query)

	if g != nil {
		for n in g.nodes {
			if n.kind != .Custom_Proc_Entry do continue
			name := n.hot_proc_target != "" ? n.hot_proc_target : n.title
			if name == "" || seen[name] do continue
			if !widgets.search_match(name, terms) do continue
			seen[name] = true
			append(&out, Delegate_Bind_Target{
				kind     = .Custom_Event,
				name     = name,
				node_uid = n.uid,
			})
		}
	}

	for he in engine.hot_proc_entries() {
		if he.name == "" || strings.has_prefix(he.name, "mhgraph_") || seen[he.name] do continue
		if !widgets.search_match(fmt.tprintf("%s %s", he.name, he.source_file), terms) do continue
		seen[he.name] = true
		append(&out, Delegate_Bind_Target{
			kind        = .Hot_Proc,
			name        = he.name,
			source_file = he.source_file,
		})
	}

	for name in extra_hot_procs {
		if name == "" || strings.has_prefix(name, "mhgraph_") || seen[name] do continue
		if !widgets.search_match(name, terms) do continue
		seen[name] = true
		append(&out, Delegate_Bind_Target{
			kind = .Hot_Proc,
			name = name,
		})
	}

	return out
}

@(private = "package")
_draw_colon_colon_ram_scratchpad :: proc(
	raw_query:   string,
	spawn_pos:   [2]f32,
	search_buf:  []byte,
	is_pin_drop: bool,
) -> (handled: bool) {
	trimmed_q := strings.trim_left_space(raw_query)
	if !strings.has_prefix(trimmed_q, "::") {
		if _vs.scratchpad_seeded_for != "" {
			prev_alloc := context.allocator
			context.allocator = runtime.default_allocator()
			delete(_vs.scratchpad_seeded_for)
			_vs.scratchpad_seeded_for = ""
			context.allocator = prev_alloc
		}
		return false
	}

	p := thm.palette()
	if _vs.scratchpad_seeded_for == "" {
		after_trigger := strings.trim_left_space(trimmed_q[2:])
		seed_src := "my_proc :: proc(x: f32) -> f32 {\n\treturn x\n}"
		lo_a := strings.to_lower(after_trigger, context.temp_allocator)
		if lo_a != "" && lo_a != "proc" {
			if strings.contains(after_trigger, ":=") || strings.contains(after_trigger, ":") || strings.contains(after_trigger, "::") {
				seed_src = after_trigger
			} else {
				seed_src = fmt.tprintf("%s :: proc(x: f32) -> f32 {\n\treturn x\n}", sanitize_odin_ident(after_trigger, context.temp_allocator))
			}
		}
		cs.scratchpad_init_or_seed(&_vs.scratchpad, seed_src)
		prev_alloc := context.allocator
		context.allocator = runtime.default_allocator()
		_vs.scratchpad_seeded_for = strings.clone(after_trigger != "" ? after_trigger : "::empty")
		context.allocator = prev_alloc
	}

	active_struct_lbl := _vs.active_struct_target != "" \
		? fmt.tprintf("This.%s", _vs.active_struct_target) \
		: fmt.tprintf("This.%s", engine.vg_primary_state_name(&_vs.graph))
	im.TextColored(p.accent, "%s", fmt.ctprintf("%s RAM Odin Scratchpad", icons.ICON_MD_CODE))
	im.SameLine(0, 10)
	im.TextDisabled("%s", fmt.ctprintf("Active Struct: %s  |  Ctrl+Wheel: Zoom", active_struct_lbl))

	code_now, err_cnt, ctrl_enter := cs.scratchpad_draw_editor(&_vs.scratchpad, "##bp_ram_scratch", im.GetMainViewport().WorkSize)
	sk, ident_nm, inf_type, inf_expr := cs.analyze_odin_scratch_snippet(code_now, context.temp_allocator)

	can_stage := sk != .Unknown && (err_cnt == 0 || sk == .Field_Decl || sk == .Var_Decl)
	switch sk {
	case .Proc_Decl:
		im.TextColored(p.accent, "%s", fmt.ctprintf("Detected: Odin Procedure '%s' -> Spawn Editable BP_Node", ident_nm))
	case .Struct_Decl, .Enum_Decl, .Const_Decl:
		im.TextColored(p.status_info, "%s", fmt.ctprintf("Detected: Zone 1 Declaration '%s' -> Stage in RAM", ident_nm))
	case .Field_Decl:
		im.TextColored(p.status_success, "%s", fmt.ctprintf("Detected: Field '%s: %s' -> Add to %s", ident_nm, inf_type, active_struct_lbl))
	case .Var_Decl:
		im.TextColored(p.status_warning, "%s", fmt.ctprintf("Shorthand '%s := %s' -> Converts to Field '%s: %s' in %s", ident_nm, inf_expr, ident_nm, inf_type, active_struct_lbl))
	case .Unknown:
		im.TextColored(p.status_error, "Enter `name :: proc(...) { ... }`, `S :: struct { ... }`, `hp: f32`, or `hp := 100`")
	}

	_stage_now := proc(
		sk_in:       cs.Scratch_Decl_Kind,
		code_in:     string,
		ident_in:    string,
		type_in:     string,
		expr_in:     string,
		s_pos:       [2]f32,
		s_buf:       []byte,
		pin_drop:    bool,
	) {
		switch sk_in {
		case .Proc_Decl:
			adj := s_pos
			if pin_drop && !_vs.pin_drop_from_out {
				adj.x = max(s_pos.x - 280.0, 20.0)
			}
			uid := _spawn_graph_node(.Odin_Function_Node, adj, ident_in != "" ? ident_in : "Custom_Proc")
			if nn := engine.vg_find_node(&_vs.graph, uid); nn != nil {
				_, _ = apply_full_odin_proc_to_node(&_vs.graph, nn, code_in)
				if pin_drop {
					if dp_cur, dp_ok := _vs_live_pin_def(_vs.pin_drop_from_uid, _vs.pin_drop_from_pin, _vs.pin_drop_from_out); dp_ok {
						compat := engine.vg_find_compatible_pin_on_node(_vs.pin_drop_from_out, dp_cur, nn)
						if compat >= 0 {
							from_uid := _vs.pin_drop_from_out ? _vs.pin_drop_from_uid : uid
							from_pin := _vs.pin_drop_from_out ? _vs.pin_drop_from_pin : compat
							to_uid   := _vs.pin_drop_from_out ? uid                   : _vs.pin_drop_from_uid
							to_pin   := _vs.pin_drop_from_out ? compat                : _vs.pin_drop_from_pin
							_connect_vg_wire_checked(from_uid, from_pin, to_uid, to_pin, push_undo = false)
						}
					}
				}
				_vs.dirty_unbaked = true
				_sync_ide_blueprint_context()
			}
		case .Struct_Decl, .Enum_Decl, .Const_Decl:
			_stage_snippet_to_zone1_ram(code_in)
		case .Field_Decl, .Var_Decl:
			_ = _add_field_to_active_struct_in_ram(ident_in, type_in, expr_in)
		case .Unknown:
			return
		}
		if len(s_buf) > 0 do s_buf[0] = 0
		if _vs.scratchpad_seeded_for != "" {
			prev_alloc := context.allocator
			context.allocator = runtime.default_allocator()
			delete(_vs.scratchpad_seeded_for)
			_vs.scratchpad_seeded_for = ""
			context.allocator = prev_alloc
		}
		_vs.pin_drop_pending = false
		im.CloseCurrentPopup()
	}

	if !can_stage do im.BeginDisabled()
	im.PushStyleColorImVec4(.Button, thm.with_alpha(p.accent, 0.30))
	if im.Button(fmt.ctprintf("%s Stage in RAM (Ctrl+Enter)##sc_stage", icons.ICON_MD_MEMORY)) || (ctrl_enter && can_stage) {
		_stage_now(sk, code_now, ident_nm, inf_type, inf_expr, spawn_pos, search_buf, is_pin_drop)
	}
	im.PopStyleColor()
	if !can_stage do im.EndDisabled()

	if sk == .Proc_Decl && err_cnt == 0 {
		im.SameLine()
		if im.Button("Stage as @(bp_node) in Zone 1##sc_z1_bp") {
			z1_code := strings.contains(code_now, "@(bp_node)") ? code_now : strings.concatenate({"@(bp_node)\n", code_now}, context.temp_allocator)
			_stage_snippet_to_zone1_ram(z1_code)
			if len(search_buf) > 0 do search_buf[0] = 0
			if _vs.scratchpad_seeded_for != "" {
				prev_alloc := context.allocator
				context.allocator = runtime.default_allocator()
				delete(_vs.scratchpad_seeded_for)
				_vs.scratchpad_seeded_for = ""
				context.allocator = prev_alloc
			}
			_vs.pin_drop_pending = false
			im.CloseCurrentPopup()
		}
		widgets.tooltip("Add directly to Zone 1 Odin source in RAM as a reusable `@(bp_node)` instead of spawning a single graph node")
	}

	im.SameLine()
	if im.Button("Cancel##sc_cancel") {
		if len(search_buf) > 0 do search_buf[0] = 0
		if _vs.scratchpad_seeded_for != "" {
			prev_alloc := context.allocator
			context.allocator = runtime.default_allocator()
			delete(_vs.scratchpad_seeded_for)
			_vs.scratchpad_seeded_for = ""
			context.allocator = prev_alloc
		}
		_vs.pin_drop_pending = false
		im.CloseCurrentPopup()
	}
	return true
}

@(private = "file")
_next_unique_state_var_name :: proc(base_raw: string, allocator := context.temp_allocator) -> string {
	base := sanitize_odin_ident(base_raw, context.temp_allocator)
	if base == "" || base == "value" || base == "Value" {
		base = "new_var"
	}
	exists :: proc(name: string) -> bool {
		for v in _vs.graph.variables {
			if v.name == name do return true
		}
		return false
	}
	if !exists(base) {
		return strings.clone(base, allocator)
	}
	for idx in 2 ..= 999 {
		cand := fmt.tprintf("%s_%d", base, idx)
		if !exists(cand) {
			return strings.clone(cand, allocator)
		}
	}
	return strings.clone(base, allocator)
}

@(private = "file")
_draw_pin_drop_dynamic_type_actions :: proc(spawn_pos: [2]f32, q_raw: string) -> (spawned: bool) {
	dp, dp_ok := _vs_live_pin_def(_vs.pin_drop_from_uid, _vs.pin_drop_from_pin, _vs.pin_drop_from_out)
	if !dp_ok || dp.pin_type == .Exec || dp.pin_type == .Delegate do return false

	pq := engine.prepare_search_query(q_raw, context.temp_allocator)
	matches_q :: proc(pq: ^engine.Prepared_Search_Query, f0, f1, f2: string) -> bool {
		if pq.term_count == 0 do return true
		return engine.search_rank_fields(pq, false, f0, f1, f2) > 0
	}

	// Discover package context from the node we dragged the pin off (e.g. `input_manager.bind_action`)
	src_pkg_alias := ""
	src_pkg_path  := ""
	if src_n := engine.vg_find_node(&_vs.graph, _vs.pin_drop_from_uid); src_n != nil {
		src_pkg_alias = src_n.call_import_alias
		src_pkg_path  = src_n.call_import_path
	}

	// Resolve local OR live Proc_Catalog Struct / Enum metadata for `dp.custom_type_name`
	is_struct := false
	is_enum   := dp.pin_type == .Enum_U8 || dp.enum_variants != ""
	resolved_type := dp.custom_type_name
	resolved_imp_path  := ""
	resolved_imp_alias := ""
	resolved_variants  := dp.enum_variants

	if dp.custom_type_name != "" {
		if sd := engine.vg_find_struct_decl(&_vs.graph, dp.custom_type_name); sd != nil {
			is_struct = true
			resolved_type = sd.name
		} else if ed := engine.vg_find_enum_decl(&_vs.graph, dp.custom_type_name); ed != nil {
			is_enum = true
			resolved_type = ed.name
			if resolved_variants == "" && len(ed.variants) > 0 {
				resolved_variants = strings.join(ed.variants[:], ",", context.temp_allocator)
			}
		} else if ent, ok := engine.proc_catalog_find_type_info(dp.custom_type_name, src_pkg_alias, context.temp_allocator); ok {
			resolved_imp_path  = ent.import_path
			resolved_imp_alias = ent.import_alias
			resolved_type = ent.import_alias != "" ? fmt.tprintf("%s.%s", ent.import_alias, ent.name) : ent.name
			if ent.kind == .Struct {
				is_struct = true
			} else if ent.kind == .Enum {
				is_enum = true
				if resolved_variants == "" && len(ent.params) > 0 {
					vb := strings.builder_make(0, 128, context.temp_allocator)
					for vp, vi in ent.params {
						if vi > 0 do strings.write_byte(&vb, ',')
						strings.write_string(&vb, vp.name)
					}
					resolved_variants = strings.to_string(vb)
				}
			}
		} else if dp.pin_type == .Enum_U8 && src_pkg_alias != "" && src_pkg_path != "" {
			resolved_imp_path  = src_pkg_path
			resolved_imp_alias = src_pkg_alias
			if !strings.contains_rune(resolved_type, '.') {
				resolved_type = fmt.tprintf("%s.%s", src_pkg_alias, resolved_type)
			}
		}
	}
	if dp.pin_type == .Struct_Val && resolved_type != "" {
		is_struct = true
	}

	pin_col := thm.studio_pin_color(dp.pin_type)
	adj := spawn_pos
	if !_vs.pin_drop_from_out do adj.x = max(spawn_pos.x - 280.0, 20.0)
	any_shown := false

	// 1. Dynamic Make / Break / Switch actions tailored to pin direction and type
	if !_vs.pin_drop_from_out {
		if dp.is_array && dp.pass_mode != .By_Reference {
			// Universal `+ Make Array (<ElemType>)` for ANY slice/array input pin (incl. `[]hot.Hot_Input_Desc`, `[]f32`, `[]Waypoint`)!
			elem_t := resolved_type != "" ? resolved_type : engine.vg_pin_odin_type(dp.pin_type, false)
			if elem_t == "" do elem_t = "f32"
			act_txt := fmt.tprintf("Make Array (%s)", elem_t)
			if matches_q(&pq, act_txt, "make array slice list", elem_t) {
				any_shown = true
				if widgets.menu_item_colored(fmt.ctprintf("%s + %s##pd_mk_arr", icons.ICON_MD_DATA_ARRAY, act_txt), pin_col) {
					uid := _spawn_graph_node(.Make_Array, adj, elem_t)
					if nn := engine.vg_find_node(&_vs.graph, uid); nn != nil {
						if resolved_imp_path != "" && nn.call_import_path == "" {
							_vs_replace_str(&nn.call_import_path, resolved_imp_path)
							_vs_replace_str(&nn.call_import_alias, resolved_imp_alias)
						}
						_connect_vg_wire_checked(uid, 0, _vs.pin_drop_from_uid, _vs.pin_drop_from_pin, push_undo = false)
					}
					im.CloseCurrentPopup()
					_vs.pin_drop_pending = false
					return true
				}
			}
		} else if !dp.is_array && dp.pass_mode != .By_Reference {
			// A) Make ANY Struct (local OR Proc_Catalog Engine/Plugin/Stdlib/Project)
			if is_struct && resolved_type != "" {
				act_txt := fmt.tprintf("Make %s", resolved_type)
				if matches_q(&pq, act_txt, "make struct", resolved_type) {
					any_shown = true
					if widgets.menu_item_colored(fmt.ctprintf("%s + %s (Struct)##pd_mk_st", icons.ICON_MD_ADD_CIRCLE_OUTLINE, act_txt), pin_col) {
						uid := _spawn_graph_node(.Make_Struct, adj, resolved_type)
						if nn := engine.vg_find_node(&_vs.graph, uid); nn != nil {
							if resolved_imp_path != "" && nn.call_import_path == "" {
								_vs_replace_str(&nn.call_import_path, resolved_imp_path)
								_vs_replace_str(&nn.call_import_alias, resolved_imp_alias)
							}
							_connect_vg_wire_checked(uid, 0, _vs.pin_drop_from_uid, _vs.pin_drop_from_pin, push_undo = false)
						}
						im.CloseCurrentPopup()
						_vs.pin_drop_pending = false
						return true
					}
				}
			}
			// B) Make ANY Enum Literal (live dropdown with catalog or local variants)
			if is_enum && (resolved_type != "" || resolved_variants != "") {
				enum_lbl := resolved_type != "" ? resolved_type : "Enum"
				act_txt := fmt.tprintf("Make %s", enum_lbl)
				if matches_q(&pq, act_txt, "make enum literal", enum_lbl) {
					any_shown = true
					if widgets.menu_item_colored(fmt.ctprintf("%s + %s (Enum Value)##pd_mk_en", icons.ICON_MD_LIST_ALT, act_txt), pin_col) {
						vs_push_undo()
						prev_a := context.allocator
						context.allocator = _vs_alloc()
						uid := engine.vg_add_enum_literal_node(&_vs.graph, adj, enum_lbl, resolved_variants, resolved_imp_path, resolved_imp_alias)
						context.allocator = prev_a
						sub := _active_subgraph_str()
						if sub != "" {
							if nn := engine.vg_find_node(&_vs.graph, uid); nn != nil {
								_vs_replace_str(&nn.owner_proc, sub)
							}
						}
						_vs.selected_node_uid = uid
						_vs.selected_var_idx  = -1
						_vs.dirty_unbaked     = true
						_connect_vg_wire_checked(uid, 0, _vs.pin_drop_from_uid, _vs.pin_drop_from_pin, push_undo = false)
						_sync_ide_blueprint_context()
						im.CloseCurrentPopup()
						_vs.pin_drop_pending = false
						return true
					}
				}
			}
			// C) Make Primitive / Vector Literal matching exact pin type
			lit_arg := ""
			lit_kind := engine.VG_Node_Kind.Make_Literal
			lit_label := ""
			#partial switch dp.pin_type {
			case .Float:  lit_arg = "f32";    lit_label = "Make Float (f32)"
			case .F64:    lit_arg = "f64";    lit_label = "Make Float (f64)"
			case .Int:    lit_arg = "i32";    lit_label = "Make Int (i32)"
			case .Int64:  lit_arg = "i64";    lit_label = "Make Int (i64)"
			case .U8:     lit_arg = "u8";     lit_label = "Make Byte (u8)"
			case .U16:    lit_arg = "u16";    lit_label = "Make UInt (u16)"
			case .U32:    lit_arg = "u32";    lit_label = "Make UInt (u32)"
			case .U64:    lit_arg = "u64";    lit_label = "Make UInt (u64)"
			case .Bool:   lit_arg = "bool";   lit_label = "Make Bool"
			case .String: lit_arg = "string"; lit_label = "Make String"
			case .Vec2:   lit_kind = .Make_Vec2; lit_label = "Make Vec2"
			case .Vec3:   lit_kind = .Make_Vec3; lit_label = "Make Vec3"
			case .Vec4:   lit_kind = .Make_Vec4; lit_label = "Make Vec4"
			}
			if lit_label != "" && matches_q(&pq, lit_label, "make literal value", lit_arg) {
				any_shown = true
				if widgets.menu_item_colored(fmt.ctprintf("%s + %s##pd_mk_lit", icons.ICON_MD_ADD_CIRCLE_OUTLINE, lit_label), pin_col) {
					uid := _spawn_graph_node(lit_kind, adj, lit_arg)
					_connect_vg_wire_checked(uid, 0, _vs.pin_drop_from_uid, _vs.pin_drop_from_pin, push_undo = false)
					im.CloseCurrentPopup()
					_vs.pin_drop_pending = false
					return true
				}
			}
		}
	} else {
		if !dp.is_array {
			// A) Break ANY Struct (local OR Proc_Catalog Engine/Plugin/Stdlib/Project)
			if is_struct && resolved_type != "" {
				act_txt := fmt.tprintf("Break %s", resolved_type)
				if matches_q(&pq, act_txt, "break struct split fields", resolved_type) {
					any_shown = true
					if widgets.menu_item_colored(fmt.ctprintf("%s + %s (Struct)##pd_brk_st", icons.ICON_MD_CALL_SPLIT, act_txt), pin_col) {
						uid := _spawn_graph_node(.Break_Struct, adj, resolved_type)
						if nn := engine.vg_find_node(&_vs.graph, uid); nn != nil {
							if resolved_imp_path != "" && nn.call_import_path == "" {
								_vs_replace_str(&nn.call_import_path, resolved_imp_path)
								_vs_replace_str(&nn.call_import_alias, resolved_imp_alias)
							}
							_connect_vg_wire_checked(_vs.pin_drop_from_uid, _vs.pin_drop_from_pin, uid, 0, push_undo = false)
						}
						im.CloseCurrentPopup()
						_vs.pin_drop_pending = false
						return true
					}
				}
			}
			// B) Switch on ANY Enum (local OR Proc_Catalog)
			if is_enum && resolved_type != "" {
				act_txt := fmt.tprintf("Switch on %s", resolved_type)
				if matches_q(&pq, act_txt, "switch enum branch", resolved_type) {
					any_shown = true
					if widgets.menu_item_colored(fmt.ctprintf("%s + %s##pd_sw_en", icons.ICON_MD_CALL_SPLIT, act_txt), pin_col) {
						uid := _spawn_graph_node(.Switch_Value, adj, resolved_type)
						_connect_vg_wire_checked(_vs.pin_drop_from_uid, _vs.pin_drop_from_pin, uid, 1, push_undo = false)
						im.CloseCurrentPopup()
						_vs.pin_drop_pending = false
						return true
					}
				}
			}
		}
	}

	// 2. Universal "Promote to State Variable" (works for EVERY type including ^Ref, slices, structs, enums)
	var_base := _next_unique_state_var_name(dp.name, context.temp_allocator)
	type_disp := resolved_type != "" ? resolved_type : engine.vg_pin_odin_type(dp.pin_type, dp.is_array)
	promo_txt := fmt.tprintf("Promote to Variable (%s: %s)", var_base, type_disp)
	if matches_q(&pq, promo_txt, "promote variable state make ref", var_base) {
		any_shown = true
		p_badge := dp.pass_mode == .By_Reference && !_vs.pin_drop_from_out ? " (^Ref)" : ""
		if widgets.menu_item_colored(fmt.ctprintf("%s + %s%s##pd_promo_var", icons.ICON_MD_DATA_OBJECT, promo_txt, p_badge), thm.studio_pin_color(.Struct_Val)) {
			vs_push_undo()
			alloc := _vs_alloc()
			vd := _vs_build_promoted_var_decl(var_base, dp, resolved_type != "" ? resolved_type : dp.custom_type_name, alloc)
			prev_a := context.allocator
			context.allocator = alloc
			append(&_vs.graph.variables, vd)
			node_kind := _vs.pin_drop_from_out ? engine.VG_Node_Kind.Set_Variable : engine.VG_Node_Kind.Get_Variable
			uid := engine.vg_add_node(&_vs.graph, node_kind, adj, var_base)
			context.allocator = prev_a
			sub := _active_subgraph_str()
			if nn := engine.vg_find_node(&_vs.graph, uid); nn != nil {
				if sub != "" do _vs_replace_str(&nn.owner_proc, sub)
				if resolved_imp_path != "" {
					_vs_replace_str(&nn.call_import_path, resolved_imp_path)
					_vs_replace_str(&nn.call_import_alias, resolved_imp_alias)
				}
				if _vs.pin_drop_from_out {
					_connect_vg_wire_checked(_vs.pin_drop_from_uid, _vs.pin_drop_from_pin, uid, 1, push_undo = false)
				} else {
					get_pin := (dp.pass_mode == .By_Reference && len(nn.outputs) > 1) ? 1 : 0
					_connect_vg_wire_checked(uid, get_pin, _vs.pin_drop_from_uid, _vs.pin_drop_from_pin, push_undo = false)
				}
			}
			_vs.selected_node_uid = uid
			_vs.selected_var_idx  = -1
			_vs.dirty_unbaked     = true
			_sync_ide_blueprint_context()
			im.CloseCurrentPopup()
			_vs.pin_drop_pending = false
			return true
		}
	}

	if any_shown {
		im.Separator()
	}
	return false
}

@(private)
_draw_pin_drop_context_popup :: proc() {
	im.SetNextWindowPos(_vs.pin_drop_screen, .Appearing)
	if !im.BeginPopup("##vs_pin_drop_popup") {
		_vs.pin_drop_pending = false
		return
	}
	defer im.EndPopup()

	dp, dp_ok := _vs_live_pin_def(_vs.pin_drop_from_uid, _vs.pin_drop_from_pin, _vs.pin_drop_from_out)
	if !_vs.pin_drop_pending || !dp_ok {
		_vs.pin_drop_pending = false
		im.CloseCurrentPopup()
		return
	}

	p := thm.palette()
	dir_txt := _vs.pin_drop_from_out ? "Output" : "Input"
	t_txt := dp.custom_type_name != "" \
		? dp.custom_type_name \
		: engine.vg_pin_odin_type(dp.pin_type, dp.is_array)
	widgets.text_coloredf(
		_pin_color(dp),
		"%s %s Pin: %s (%s)",
		icons.ICON_MD_BOLT,
		dir_txt,
		dp.name,
		t_txt,
	)

	auto_focus := _vs.pin_drop_focus_search || im.IsWindowAppearing()
	_vs.pin_drop_focus_search = false
	sr := widgets.search_bar(_vs.pin_drop_search_buf[:], widgets.Search_Bar_Opts{
		id         = "##vs_pin_drop_q",
		hint       = "Filter compatible BP_Nodes, :: to write Odin in RAM...",
		mode       = .Popup,
		width      = 360,
		auto_focus = auto_focus,
	})
	if sr.escape_close {
		_vs.pin_drop_pending = false
		im.CloseCurrentPopup()
		return
	}
	im.Separator()

	spawn_pos := [2]f32{_vs.pin_drop_canvas.x, _vs.pin_drop_canvas.y - 36.0}
	if _draw_colon_colon_ram_scratchpad(sr.query, spawn_pos, _vs.pin_drop_search_buf[:], true) {
		return
	}
	q_raw := strings.trim_space(sr.query)

	// Quick Custom Event & Delegate Binding actions for `.Delegate` pins (`Input` and `Output`)
	is_delegate_pin := dp.pin_type == .Delegate
	is_delegate_in  := !_vs.pin_drop_from_out && is_delegate_pin
	is_delegate_out := _vs.pin_drop_from_out  && is_delegate_pin
	del_targets: [dynamic]Delegate_Bind_Target
	if is_delegate_in {
		if widgets.menu_item_colored(
			fmt.ctprintf("%s + Create & Wire New Custom Event", icons.ICON_MD_DIAMOND),
			thm.studio_pin_color(.Delegate),
		) {
			_create_and_wire_custom_event_for_node(_vs.pin_drop_from_uid, _vs.pin_drop_from_pin, {max(spawn_pos.x - 280.0, 20.0), spawn_pos.y})
			im.CloseCurrentPopup()
			_vs.pin_drop_pending = false
			return
		}
		del_targets = collect_delegate_pin_bind_targets(&_vs.graph, q_raw, nil, context.temp_allocator)
		im.Separator()
	} else if is_delegate_out {
		if widgets.menu_item_colored(
			fmt.ctprintf("%s + Bind Input (hot.bind_input)", icons.ICON_MD_BOLT),
			thm.studio_pin_color(.Delegate),
		) {
			src_proc := ""
			if sn := engine.vg_find_node(&_vs.graph, _vs.pin_drop_from_uid); sn != nil {
				src_proc = sn.hot_proc_target != "" ? sn.hot_proc_target : sn.title
			}
			_ = _spawn_hot_bind_input_node(spawn_pos, "Jump", src_proc)
			im.CloseCurrentPopup()
			_vs.pin_drop_pending = false
			return
		}
		if widgets.menu_item_colored(
			fmt.ctprintf("%s + Bind Custom Odin Delegate", icons.ICON_MD_DIAMOND),
			thm.studio_pin_color(.Delegate),
		) {
			d_uid := _spawn_graph_node(.Delegate_Bind, spawn_pos, "On_Event")
			_connect_vg_wire_checked(_vs.pin_drop_from_uid, _vs.pin_drop_from_pin, d_uid, 1, push_undo = false)
			im.CloseCurrentPopup()
			_vs.pin_drop_pending = false
			return
		}
		im.Separator()
	}

	// Quick auto-wired Scoped Odin BP_Node for any data pin (including Bool / Int / Vec2 / String)
	if dp.pin_type != .Exec && !is_delegate_pin {
		odin_lbl := fmt.ctprintf("%s + Scoped Odin BP_Node (%s %s)", icons.ICON_MD_CODE, t_txt, _vs.pin_drop_from_out ? "In" : "Out")
		if widgets.menu_item_colored(odin_lbl, p.accent) {
			adj := spawn_pos
			if !_vs.pin_drop_from_out do adj.x = max(spawn_pos.x - 280.0, 20.0)
			uid := _spawn_graph_node(.Odin_Function_Node, adj)
			if nn := engine.vg_find_node(&_vs.graph, uid); nn != nil {
				dp2, _ := _vs_live_pin_def(_vs.pin_drop_from_uid, _vs.pin_drop_from_pin, _vs.pin_drop_from_out)
				compat := engine.vg_find_compatible_pin_on_node(_vs.pin_drop_from_out, dp2, nn)
				if compat < 0 {
					alloc := _vs_alloc()
					p_name := sanitize_odin_ident(dp2.name, context.temp_allocator)
					if p_name == "" do p_name = "value"
					new_pin := _copy_pin_type_meta(p_name, dp2, alloc)
					if _vs.pin_drop_from_out {
						if nn.inputs == nil do nn.inputs = make([dynamic]engine.VG_Pin_Def, 0, 4, alloc)
						append(&nn.inputs, new_pin)
						compat = len(nn.inputs) - 1
					} else {
						if nn.outputs == nil do nn.outputs = make([dynamic]engine.VG_Pin_Def, 0, 4, alloc)
						append(&nn.outputs, new_pin)
						compat = len(nn.outputs) - 1
					}
				}
				from_uid := _vs.pin_drop_from_out ? _vs.pin_drop_from_uid : uid
				from_pin := _vs.pin_drop_from_out ? _vs.pin_drop_from_pin : compat
				to_uid   := _vs.pin_drop_from_out ? uid                   : _vs.pin_drop_from_uid
				to_pin   := _vs.pin_drop_from_out ? compat                : _vs.pin_drop_from_pin
				_connect_vg_wire_checked(from_uid, from_pin, to_uid, to_pin, push_undo = false)
				if nn2 := engine.vg_find_node(&_vs.graph, uid); nn2 != nil {
					_open_odin_node_in_popup_ide(nn2)
				}
			}
			im.CloseCurrentPopup()
			_vs.pin_drop_pending = false
			return
		}
		im.Separator()
		if _draw_pin_drop_dynamic_type_actions(spawn_pos, q_raw) {
			return
		}
	}

	items := _collect_palette_items(context.temp_allocator)
	compat_count := 0
	for &item in items {
		if is_delegate_in && item.kind == .Custom_Proc_Entry do continue
		item.compat_pin = engine.vg_probe_compatible_pin(&_vs.graph, item.kind, item.arg, _vs.pin_drop_from_out, dp)
		if item.compat_pin >= 0 do compat_count += 1
	}

	if im.BeginChild("##vs_pin_drop_scroll", {380, 290}) {
		if is_delegate_in && len(del_targets) > 0 {
			ce_count := 0
			hp_count := 0
			for dt in del_targets {
				if dt.kind == .Custom_Event {
					ce_count += 1
				} else {
					hp_count += 1
				}
			}
			if ce_count > 0 {
				widgets.popup_header(icons.ICON_MD_DIAMOND, "Custom Events in Graph", thm.studio_pin_color(.Delegate))
				for dt in del_targets {
					if dt.kind != .Custom_Event do continue
					if im.MenuItem(fmt.ctprintf("Bind Event: %s %s##bind_ex_%d", icons.ICON_MD_DIAMOND, dt.name, dt.node_uid)) {
						_connect_vg_wire_checked(dt.node_uid, 0, _vs.pin_drop_from_uid, _vs.pin_drop_from_pin, push_undo = true)
						im.CloseCurrentPopup()
						_vs.pin_drop_pending = false
						break
					}
				}
			}
			if hp_count > 0 && _vs.pin_drop_pending {
				widgets.popup_header(icons.ICON_MD_BOLT, "@(hot_proc) Targets", p.accent)
				for dt, hpi in del_targets {
					if dt.kind != .Hot_Proc do continue
					if im.MenuItem(fmt.ctprintf("Bind @(hot_proc): %s %s##bind_hp_%d", icons.ICON_MD_BOLT, dt.name, hpi)) {
						vs_push_undo()
						_sever_wires_on_pin(_vs.pin_drop_from_uid, _vs.pin_drop_from_pin, false, push_undo = false)
						if dst_n := engine.vg_find_node(&_vs.graph, _vs.pin_drop_from_uid); dst_n != nil {
							_vs_replace_str(&dst_n.hot_proc_target, dt.name)
							_vs.dirty_unbaked = true
						}
						im.CloseCurrentPopup()
						_vs.pin_drop_pending = false
						break
					}
				}
			}
			if compat_count > 0 {
				im.Separator()
			}
		}

		if compat_count > 0 {
			if _draw_namespace_palette_filtered(
				items[:],
				spawn_pos,
				q_raw,
				only_compat = true,
				auto_expand_max = 14,
				tree_prefix = "pdrop_ns",
				auto_wire_pin_drop = true,
				empty_search_msg = "",
			) {
				_vs.pin_drop_pending = false
			}
			im.Separator()
		}
		pin_filter := engine.Proc_Catalog_Search_Filter{
			has_pin_filter = true,
			drag_from_out  = _vs.pin_drop_from_out,
			pin_type       = dp.pin_type,
			is_array       = dp.is_array,
			custom_type    = dp.custom_type_name,
		}
		if _draw_proc_catalog_palette_section(
			spawn_pos,
			q_raw,
			pin_filter,
			auto_wire_pin_drop = true,
			id_tag = "pdrop",
			expanded_by_default = true,
		) {
			_vs.pin_drop_pending = false
		}
	}
	im.EndChild()
	_draw_picker_side_node_preview(im.GetWindowPos(), im.GetWindowSize())
}

@(private = "package")
_draw_inline_priority_param :: proc(b: ^nc.Node_Block_Ctx, n: ^engine.VG_Node, widget_id: cstring) {
	nc.canvas_bp_node_param(b, "Priority")
	pri_i := clamp(n.input_priority, 0, engine.HOT_INPUT_MAX_PRIORITY)
	pri_ch := widgets.drag_int_ue(widget_id, &pri_i, 0.25, true, 0, engine.HOT_INPUT_MAX_PRIORITY, "Pri: %d")
	widgets.tooltip_delayed("Input Priority (0..63, 6 bits in 16B Hot_Input_Slot):\nHigher wins. Tiers: 1 = Locomotion, 5 = Ability/Channel, 15 = UI, 63 = Hard Modal.\nExclusive listeners stop lower priorities and deliver a clean cancel to any stolen held slot.", 0.35)
	_record_undo_on_widget_activate()
	if pri_ch {
		n.input_priority  = clamp(pri_i, 0, engine.HOT_INPUT_MAX_PRIORITY)
		_vs.dirty_unbaked = true
	}
}

@(private = "package")
_draw_inline_bool_field :: proc(label: cstring, val: ^bool) {
	v := val^
	if im.Checkbox(label, &v) {
		vs_push_undo()
		val^ = v
		_vs.dirty_unbaked = true
	}
}

@(private = "package")
_draw_inline_pin_f32_param :: proc(
	b: ^nc.Node_Block_Ctx,
	n: ^engine.VG_Node,
	pin_idx: int,
	label: cstring,
	widget_id: cstring,
	speed: f32,
	min_v: f32,
	max_v: f32,
	fmt_str: cstring,
	is_drag := false,
) {
	if len(n.inputs) <= pin_idx do return
	nc.canvas_bp_node_param(b, label)
	val := n.inputs[pin_idx].default_f32
	has_range := max_v > min_v
	ch := widgets.drag_float_ue(widget_id, &val, min(speed, f32(0.02)), !is_drag && has_range, min_v, max_v, fmt_str)
	_record_undo_on_widget_activate()
	if ch {
		n.inputs[pin_idx].default_f32 = val
		_vs.dirty_unbaked = true
	}
}

@(private)
_draw_embedded_scoped_node_or_proc :: proc(n: ^engine.VG_Node, avail_sz: im.Vec2) {
	if n == nil {
		im.TextDisabled("Select an Odin Function Node or Custom Procedure to edit its Odin code.")
		return
	}
	_sync_ide_blueprint_context()
	badges := collect_node_scoped_pin_badges(&_vs.graph, n, context.temp_allocator)
	backing_abs := _vs.graph_rel_path != "" ? _vs_resolve_graph_path(_vs.graph_rel_path, context.temp_allocator) : ""

	if n.kind == .Odin_Function_Node {
		full_decl := format_node_as_full_odin_proc(n, &_vs.graph, context.temp_allocator)
		upd, edited, trig_hs := cs.sync_and_draw_embedded_scoped_editor(n.uid, n.title, "", badges, full_decl, avail_sz, full_decl_mode = true, backing_file_abs = backing_abs)
		if edited {
			now_t := im.GetTime()
			if _vs.emb_edit_undo_uid != n.uid || (now_t - _vs.emb_edit_undo_time) > 1.0 {
				vs_push_undo()
			}
			_vs.emb_edit_undo_uid  = n.uid
			_vs.emb_edit_undo_time = now_t
			_, _ = apply_full_odin_proc_to_node(&_vs.graph, n, upd)
			_vs.dirty_unbaked = true
			_sync_ide_blueprint_context()
		}
		if trig_hs {
			_ = compile_in_ram_only()
		}
		return
	}

	pname := sanitize_odin_ident(n.hot_proc_target != "" ? n.hot_proc_target : n.title, context.temp_allocator)
	sb := strings.builder_make(context.temp_allocator)
	fmt.sbprintf(&sb, "%s :: proc(", pname)
	p_cnt := 0
	for oi in 2 ..< len(n.outputs) {
		op := n.outputs[oi]
		if op.pin_type == .Exec || op.pin_type == .Delegate || op.split_parent_name != "" do continue
		if p_cnt > 0 do strings.write_string(&sb, ", ")
		fmt.sbprintf(&sb, "%s: %s", sanitize_odin_ident(op.name, context.temp_allocator), engine.vg_pin_odin_type(op.pin_type, op.is_array))
		p_cnt += 1
	}
	strings.write_byte(&sb, ')')
	sig := strings.to_string(sb)

	upd, edited, trig_hs := cs.sync_and_draw_embedded_scoped_editor(n.uid, n.title, sig, badges, n.odin_body, avail_sz, full_decl_mode = false, backing_file_abs = backing_abs)
	if edited {
		now_t := im.GetTime()
		if _vs.emb_edit_undo_uid != n.uid || (now_t - _vs.emb_edit_undo_time) > 1.0 {
			vs_push_undo()
		}
		_vs.emb_edit_undo_uid  = n.uid
		_vs.emb_edit_undo_time = now_t
		_vs_replace_str(&n.odin_body, upd)
		_vs.dirty_unbaked = true
	}
	if trig_hs {
		_ = compile_in_ram_only()
	}
}
