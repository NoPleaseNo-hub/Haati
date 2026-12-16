package inspector

import "core:c"
import "core:fmt"
import "base:runtime"
import strings "core:strings"
import im "haati:external/odin-imgui"

is_enum_type :: proc(tid: typeid) -> bool {
	ti := runtime.type_info_base(type_info_of(tid))
	_, is_enum := ti.variant.(^runtime.Type_Info_Enum)
	return is_enum
}

is_bit_set_type :: proc(tid: typeid) -> bool {
	if tid == nil do return false
	raw_ti := type_info_of(tid)
	if raw_ti == nil do return false
	ti := runtime.type_info_base(raw_ti)
	bs, is_bs := ti.variant.(^runtime.Type_Info_Bit_Set)
	if !is_bs || bs.elem == nil do return false
	elem_base := runtime.type_info_base(bs.elem)
	_, is_enum := elem_base.variant.(^runtime.Type_Info_Enum)
	return is_enum && (ti.size == 1 || ti.size == 2 || ti.size == 4 || ti.size == 8)
}

@(private)
_read_bitset_bits :: proc(ptr: rawptr, size: int) -> u64 {
	switch size {
	case 1: return u64((cast(^u8)ptr)^)
	case 2: return u64((cast(^u16)ptr)^)
	case 4: return u64((cast(^u32)ptr)^)
	case 8: return (cast(^u64)ptr)^
	}
	return 0
}

@(private)
_write_bitset_bits :: proc(ptr: rawptr, size: int, bits: u64) {
	switch size {
	case 1: (cast(^u8)ptr)^ = u8(bits)
	case 2: (cast(^u16)ptr)^ = u16(bits)
	case 4: (cast(^u32)ptr)^ = u32(bits)
	case 8: (cast(^u64)ptr)^ = bits
	}
}

draw_inspector_bit_set :: proc(field_ptr: rawptr, field_tid: typeid, label: cstring) {
	ti := runtime.type_info_base(type_info_of(field_tid))
	bs, ok := ti.variant.(^runtime.Type_Info_Bit_Set)
	if !ok || bs.elem == nil {
		im.TextColoredUnformatted(im.Vec4{1, 0, 0, 1}, "Not a bit_set type")
		return
	}
	elem_base := runtime.type_info_base(bs.elem)
	einfo, eok := elem_base.variant.(^runtime.Type_Info_Enum)
	if !eok {
		im.TextColoredUnformatted(im.Vec4{1, 0, 0, 1}, "Unsupported bit_set element")
		return
	}

	bits := _read_bitset_bits(field_ptr, ti.size)
	max_bits := i64(ti.size * 8)
	sb := strings.builder_make(0, 64, context.temp_allocator)
	active_cnt := 0
	for name, i in einfo.names {
		shift := i64(einfo.values[i]) - bs.lower
		if shift < 0 || shift >= max_bits do continue
		if (bits & (u64(1) << u64(shift))) != 0 {
			if active_cnt > 0 && active_cnt < 3 do strings.write_string(&sb, ", ")
			if active_cnt < 3 do strings.write_string(&sb, name)
			active_cnt += 1
		}
	}
	preview_cstr: cstring = "None"
	if active_cnt > 3 {
		preview_cstr = fmt.ctprintf("%d flags", active_cnt)
	} else if active_cnt > 0 {
		preview_cstr = strings.clone_to_cstring(strings.to_string(sb), context.temp_allocator)
	}

	uid := field_row(label)
	if im.BeginCombo(uid, preview_cstr, {}) {
		for name, i in einfo.names {
			shift := i64(einfo.values[i]) - bs.lower
			if shift < 0 || shift >= max_bits do continue
			mask := u64(1) << u64(shift)
			checked := (bits & mask) != 0
			item_cstr := strings.clone_to_cstring(name, context.temp_allocator)
			if im.Checkbox(item_cstr, &checked) {
				if checked {
					bits |= mask
				} else {
					bits &= ~mask
				}
				_write_bitset_bits(field_ptr, ti.size, bits)
				mark_inspector_changed()
			}
		}
		im.EndCombo()
	}
}

draw_inspector_enum :: proc(field_ptr: rawptr, field_tid: typeid, label: cstring) {
	ti := runtime.type_info_base(type_info_of(field_tid))

	info, ok := ti.variant.(^runtime.Type_Info_Enum)
	if !ok {
		im.TextColored(im.Vec4{1, 0, 0, 1}, "Not an enum type")
		return
	}

	names := make([dynamic]cstring, context.temp_allocator)
	for name in info.names {
		append(&names, strings.clone_to_cstring(name, context.temp_allocator))
	}

	current_index: c.int = 0
	current_val := _read_enum_value(field_ptr, info.base)
	for val, i in info.values {
		if val == current_val {
			current_index = c.int(i)
			break
		}
	}

	uid := field_row(label)
	if im.ComboChar(uid, &current_index, ([^]cstring)(raw_data(names[:])), c.int(len(names))) {
		_write_enum_value(field_ptr, info.base, info.values[current_index])
		mark_inspector_changed()
	}
	draw_field_context_menu(field_ptr, field_tid)
}

@(private)
_read_enum_value :: proc(ptr: rawptr, base: ^runtime.Type_Info) -> runtime.Type_Info_Enum_Value {
	switch base.size {
	case 1: return runtime.Type_Info_Enum_Value((cast(^i8)ptr)^)
	case 2: return runtime.Type_Info_Enum_Value((cast(^i16)ptr)^)
	case 4: return runtime.Type_Info_Enum_Value((cast(^i32)ptr)^)
	case 8: return runtime.Type_Info_Enum_Value((cast(^i64)ptr)^)
	}
	return 0
}

@(private)
_write_enum_value :: proc(ptr: rawptr, base: ^runtime.Type_Info, val: runtime.Type_Info_Enum_Value) {
	switch base.size {
	case 1: (cast(^i8)ptr)^ = i8(val)
	case 2: (cast(^i16)ptr)^ = i16(val)
	case 4: (cast(^i32)ptr)^ = i32(val)
	case 8: (cast(^i64)ptr)^ = i64(val)
	}
}
