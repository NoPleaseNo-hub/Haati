package engine

// Tier-1 crash-proof live Visual Graph evaluator (`vg_sync_blackboard`, `_eval_pure_pin`, `_eval_exec_chain_from_uid`, `vg_eval_*_live`).

import "base:runtime"
import "core:fmt"
import "core:math"
import "core:math/linalg"
import "core:mem"
import "core:strings"
import "crash_journal"
import gfx "gfx"
import hot "hot_api"
import input "input"
import move_pkg "move"

_slot_write_to_ptr :: proc(dst: rawptr, pt: hot.Hot_Pin_Type, val: ^hot.Hot_Slot, copy_bytes: int = 0, bb: ^VG_Runtime_Blackboard = nil) {
	if dst == nil || val == nil do return
	#partial switch pt {
	case .Bool:       (cast(^bool)dst)^           = hot.slot_read_bool(val)
	case .Int:        (cast(^i32)dst)^            = hot.slot_read_int(val)
	case .Int64:      (cast(^i64)dst)^            = hot.slot_read_i64(val)
	case .Float:      (cast(^f32)dst)^            = hot.slot_read_f32(val)
	case .F64:        (cast(^f64)dst)^            = hot.slot_read_f64(val)
	case .U8:         (cast(^u8)dst)^             = hot.slot_read_u8(val)
	case .Enum_U8, .BitSet_U8:
		uv := pt == .Enum_U8 ? transmute(u64)hot.slot_read_i64(val) : hot.slot_read_u64(val)
		switch copy_bytes {
		case 2: (cast(^u16)dst)^ = u16(uv)
		case 4: (cast(^u32)dst)^ = u32(uv)
		case 8: (cast(^u64)dst)^ = uv
		case:   (cast(^u8)dst)^  = u8(uv)
		}
	case .I8:         (cast(^i8)dst)^             = hot.slot_read_i8(val)
	case .U16:        (cast(^u16)dst)^            = hot.slot_read_u16(val)
	case .I16:        (cast(^i16)dst)^            = hot.slot_read_i16(val)
	case .U32, .Gameplay_Tag: (cast(^u32)dst)^ = hot.slot_read_u32(val)
	case .U64:        (cast(^u64)dst)^            = hot.slot_read_u64(val)
	case .Vec2:       (cast(^[2]f32)dst)^         = hot.slot_read_vec2(val)
	case .Vec3:
		v := hot.slot_read_vec3(val)
		if copy_bytes == 3 {
			(cast(^[3]u8)dst)^ = {
				u8(clamp(math.round(v.x), f32(0), f32(255))),
				u8(clamp(math.round(v.y), f32(0), f32(255))),
				u8(clamp(math.round(v.z), f32(0), f32(255))),
			}
		} else {
			(cast(^[3]f32)dst)^ = v
		}
	case .Vec4:       (cast(^[4]f32)dst)^         = hot.slot_read_vec4(val)
	case .Quat:       (cast(^[4]f32)dst)^         = hot.slot_read_quat(val)
	case .Entity:     (cast(^hot.Hot_Entity)dst)^ = hot.slot_read_entity(val)
	case .Delegate:   (cast(^hot.Hot_Delegate)dst)^ = hot.slot_read_delegate(val)
	case .String, .Asset:
		s := hot.slot_read_string(val)
		if copy_bytes == size_of(string) {
			if bb != nil {
				(cast(^string)dst)^ = string(_bb_intern_cstring(bb, s))
			} else {
				(cast(^string)dst)^ = s != "" ? strings.clone(s, context.temp_allocator) : ""
			}
		} else if bb != nil {
			base := uintptr(&bb.slots[0])
			end  := base + uintptr(VG_MAX_VARS * size_of(hot.Hot_Slot))
			du   := uintptr(dst)
			if du >= base && du < end {
				vi := int((du - base) / uintptr(size_of(hot.Hot_Slot)))
				if rawptr(&bb.slots[vi].val_cstr) == dst {
					_bb_write_string_slot(bb, vi, s)
					return
				}
			}
			(cast(^cstring)dst)^ = _bb_intern_cstring(bb, s)
		} else if val.str_inline {
			(cast(^cstring)dst)^ = s != "" ? strings.clone_to_cstring(s, context.temp_allocator) : cstring("")
		} else {
			(cast(^cstring)dst)^ = val.pass_mode == .By_Reference && val.ref_ptr != nil ? (cast(^cstring)val.ref_ptr)^ : (val.val_cstr != nil ? val.val_cstr : cstring(""))
		}
	case .Raw_Ptr:    (cast(^rawptr)dst)^         = hot.slot_read_rawptr(val)
	case .Struct_Val:
		src_avail := val.ref_ptr != nil ? int(val.byte_size != 0 ? val.byte_size : u32(max(copy_bytes, 0))) : int(val.val_byte_len)
		nbytes := copy_bytes > 0 ? min(copy_bytes, src_avail) : src_avail
		if src := hot.slot_ref_struct_bytes(val); src != nil && nbytes > 0 {
			runtime.mem_copy(dst, src, nbytes)
		}
		if copy_bytes > nbytes {
			mem.zero(rawptr(uintptr(dst) + uintptr(max(nbytes, 0))), copy_bytes - max(nbytes, 0))
		}
	}
}

@(private = "package")
_vm_decouple_string_slot :: proc(bb: ^VG_Runtime_Blackboard, s: ^hot.Hot_Slot) {
	if s == nil || (s.pin_type != .String && s.pin_type != .Asset) || s.str_inline do return
	sv := hot.slot_read_string(s)
	if len(sv) < hot.HOT_MAX_STRUCT_BYTES {
		s.str_inline   = true
		s.str_ptr      = nil
		s.val_cstr     = nil
		s.str_len      = i32(len(sv))
		s.val_byte_len = u8(len(sv))
		if len(sv) > 0 {
			copy(s.val_bytes[:len(sv)], transmute([]u8)sv)
		}
		s.val_bytes[len(sv)] = 0
	} else if bb != nil {
		cs := _bb_intern_cstring(bb, sv)
		s.str_inline   = false
		s.val_byte_len = 0
		s.val_cstr     = cs
		s.str_ptr      = ([^]u8)(rawptr(cs))
		s.str_len      = i32(len(sv))
	}
}

_slot_read_from_ptr :: proc(src: rawptr, pt: hot.Hot_Pin_Type, by_ref: bool = false, copy_bytes: int = 0, bb: ^VG_Runtime_Blackboard = nil, is_signed: bool = false) -> hot.Hot_Slot {
	out := hot.Hot_Slot{
		pin_type  = pt,
		pass_mode = by_ref ? .By_Reference : .Copy_Value,
		ref_ptr   = by_ref ? src : nil,
		flags     = (pt == .Enum_U8 && is_signed) ? hot.HOT_SLOT_FLAG_SIGNED : 0,
	}
	if src == nil do return out
	#partial switch pt {
	case .Bool:       out.val_bool     = (cast(^bool)src)^
	case .Int:        out.val_int      = (cast(^i32)src)^
	case .Int64:      out.val_i64      = (cast(^i64)src)^
	case .Float:      out.val_f32      = (cast(^f32)src)^
	case .F64:        out.val_f64      = (cast(^f64)src)^
	case .U8:         out.val_u8       = (cast(^u8)src)^; if by_ref do out.byte_size = 1
	case .Enum_U8, .BitSet_U8:
		if by_ref do out.byte_size = u32(copy_bytes > 0 ? copy_bytes : 1)
		signed_enum := pt == .Enum_U8 && is_signed
		switch copy_bytes {
		case 2: out.val_u64 = signed_enum ? transmute(u64)i64((cast(^i16)src)^) : u64((cast(^u16)src)^)
		case 4: out.val_u64 = signed_enum ? transmute(u64)i64((cast(^i32)src)^) : u64((cast(^u32)src)^)
		case 8: out.val_u64 = (cast(^u64)src)^
		case:   out.val_u64 = signed_enum ? transmute(u64)i64((cast(^i8)src)^)  : u64((cast(^u8)src)^)
		}
	case .I8:         out.val_i8       = (cast(^i8)src)^
	case .U16:        out.val_u16      = (cast(^u16)src)^
	case .I16:        out.val_i16      = (cast(^i16)src)^
	case .U32, .Gameplay_Tag: out.val_u32 = (cast(^u32)src)^
	case .U64:        out.val_u64      = (cast(^u64)src)^
	case .Vec2:       out.val_vec2     = (cast(^[2]f32)src)^
	case .Vec3:
		if copy_bytes == 3 {
			b3 := (cast(^[3]u8)src)^
			out.val_vec3 = {f32(b3.x), f32(b3.y), f32(b3.z)}
			if by_ref {
				out.pass_mode = .Copy_Value
				out.ref_ptr   = nil
			}
		} else {
			out.val_vec3 = (cast(^[3]f32)src)^
		}
	case .Vec4:       out.val_vec4     = (cast(^[4]f32)src)^
	case .Quat:       out.val_quat     = (cast(^[4]f32)src)^
	case .Entity:     out.val_ent      = (cast(^hot.Hot_Entity)src)^
	case .Delegate:   out.val_delegate = (cast(^hot.Hot_Delegate)src)^
	case .String, .Asset:
		if copy_bytes == size_of(string) {
			hot.slot_write_string(&out, (cast(^string)src)^)
			out.pin_type  = pt
			out.pass_mode = .Copy_Value
			out.ref_ptr   = nil
		} else {
			hot.slot_write_cstring(&out, (cast(^cstring)src)^)
			out.pin_type = pt
		}
		if bb != nil do _vm_decouple_string_slot(bb, &out)
	case .Raw_Ptr:    out.val_ptr      = (cast(^rawptr)src)^
	case .Struct_Val:
		nbytes := copy_bytes > 0 ? copy_bytes : hot.HOT_MAX_STRUCT_BYTES
		out.byte_size = u32(nbytes)
		if by_ref && nbytes > hot.HOT_MAX_STRUCT_BYTES {
			out.ref_ptr = src
		} else if nbytes <= hot.HOT_MAX_STRUCT_BYTES {
			out.val_byte_len = u8(nbytes)
			runtime.mem_copy(&out.val_bytes[0], src, nbytes)
		} else {
			buf := make([]u8, nbytes, context.temp_allocator)
			runtime.mem_copy(raw_data(buf), src, nbytes)
			out.ref_ptr = raw_data(buf)
		}
	}
	return out
}

_cast_hot_slot :: proc(in_s: hot.Hot_Slot, target_pt: hot.Hot_Pin_Type) -> hot.Hot_Slot {
	s := in_s
	if target_pt == .String {
		s_fmt := ""
		#partial switch s.pin_type {
		case .String, .Asset:
			s_fmt = hot.slot_read_string(&s)
		case .Bool:
			s_fmt = hot.slot_read_bool(&s) ? "true" : "false"
		case .Float, .F64:
			fv := s.pin_type == .F64 ? hot.slot_read_f64(&s) : f64(hot.slot_read_f32(&s))
			s_fmt = fmt.tprintf("%.3f", fv)
		case .Int, .I8, .I16:
			s_fmt = fmt.tprintf("%d", hot.slot_read_int(&s))
		case .Int64:
			s_fmt = fmt.tprintf("%d", hot.slot_read_i64(&s))
		case .Enum_U8:
			iv := hot.slot_read_i64(&s)
			if (s.flags & hot.HOT_SLOT_FLAG_SIGNED) != 0 || iv < 0 {
				s_fmt = fmt.tprintf("%d", iv)
			} else {
				s_fmt = fmt.tprintf("%u", u64(iv))
			}
		case .BitSet_U8:
			s_fmt = fmt.tprintf("0x%x", hot.slot_read_u64(&s))
		case .U8, .U16, .U32:
			s_fmt = fmt.tprintf("%u", hot.slot_read_u32(&s))
		case .U64:
			s_fmt = fmt.tprintf("%u", hot.slot_read_u64(&s))
		case .Gameplay_Tag:
			tn := gameplay_tag_name(hot.slot_read_tag(&s))
			s_fmt = tn != "" ? tn : "None"
		case .Vec2:
			v := hot.slot_read_vec2(&s)
			s_fmt = fmt.tprintf("(%.2f, %.2f)", v.x, v.y)
		case .Vec3:
			v := hot.slot_read_vec3(&s)
			s_fmt = fmt.tprintf("(%.2f, %.2f, %.2f)", v.x, v.y, v.z)
		case .Vec4, .Quat:
			v := s.pin_type == .Quat ? hot.slot_read_quat(&s) : hot.slot_read_vec4(&s)
			s_fmt = fmt.tprintf("(%.2f, %.2f, %.2f, %.2f)", v.x, v.y, v.z, v.w)
		case .Entity:
			e := hot.slot_read_entity(&s)
			s_fmt = fmt.tprintf("Entity(%u:%u)", e.index, e.generation)
		case .Raw_Ptr:
			s_fmt = fmt.tprintf("%p", hot.slot_read_rawptr(&s))
		}
		out := hot.Hot_Slot{pin_type = .String, pass_mode = .Copy_Value}
		if len(s_fmt) < hot.HOT_MAX_STRUCT_BYTES {
			hot.slot_write_string(&out, s_fmt)
		} else {
			hot.slot_write_string_alloc(nil, &out, s_fmt)
		}
		return out
	}
	if target_pt == .Raw_Ptr {
		ptr := s.pass_mode == .By_Reference && s.ref_ptr != nil && s.pin_type != .Raw_Ptr ? s.ref_ptr : hot.slot_read_rawptr(&s)
		return {pin_type = .Raw_Ptr, pass_mode = .Copy_Value, val_ptr = ptr}
	}
	if s.pin_type == .Raw_Ptr && target_pt != .Raw_Ptr {
		p := hot.slot_read_rawptr(&s)
		if pok, _ := hot.validate_raw_ptr(p, 1); pok {
			return _slot_read_from_ptr(p, target_pt, false, hot.HOT_MAX_STRUCT_BYTES)
		}
		return {pin_type = target_pt, pass_mode = .Copy_Value}
	}
	if s.pin_type == target_pt && s.pass_mode == .Copy_Value do return s
	out := hot.Hot_Slot{pin_type = target_pt, pass_mode = .Copy_Value}
	#partial switch target_pt {
	case .Bool:  out.val_bool = hot.slot_read_bool(&s)
	case .Int:   out.val_int  = hot.slot_read_int(&s)
	case .Int64: out.val_i64  = hot.slot_read_i64(&s)
	case .Float: out.val_f32  = hot.slot_read_f32(&s)
	case .F64:   out.val_f64  = hot.slot_read_f64(&s)
	case .U8:                 out.val_u8  = hot.slot_read_u8(&s)
	case .Enum_U8:
		out.val_u64 = transmute(u64)hot.slot_read_i64(&s)
		if (s.flags & hot.HOT_SLOT_FLAG_SIGNED) != 0 || s.pin_type == .Int || s.pin_type == .Int64 || s.pin_type == .I8 || s.pin_type == .I16 {
			out.flags |= hot.HOT_SLOT_FLAG_SIGNED
		}
	case .BitSet_U8:          out.val_u64 = hot.slot_read_u64(&s)
	case .I8:    out.val_i8   = hot.slot_read_i8(&s)
	case .U16:   out.val_u16  = hot.slot_read_u16(&s)
	case .I16:   out.val_i16  = hot.slot_read_i16(&s)
	case .U32, .Gameplay_Tag: out.val_u32 = hot.slot_read_u32(&s)
	case .U64:   out.val_u64  = hot.slot_read_u64(&s)
	case .Vec2:
		if s.pin_type == .Vec2 || s.pin_type == .Vec3 || s.pin_type == .Vec4 || s.pin_type == .Quat {
			out.val_vec2 = hot.slot_read_vec2(&s)
		} else {
			fv := hot.slot_read_f32(&s)
			out.val_vec2 = {fv, fv}
		}
	case .Vec3:
		if s.pin_type == .Vec2 || s.pin_type == .Vec3 || s.pin_type == .Vec4 || s.pin_type == .Quat {
			out.val_vec3 = hot.slot_read_vec3(&s)
		} else {
			fv := hot.slot_read_f32(&s)
			out.val_vec3 = {fv, fv, fv}
		}
	case .Vec4:
		if s.pin_type == .Vec2 || s.pin_type == .Vec3 || s.pin_type == .Vec4 || s.pin_type == .Quat {
			out.val_vec4 = hot.slot_read_vec4(&s)
		} else {
			fv := hot.slot_read_f32(&s)
			out.val_vec4 = {fv, fv, fv, fv}
		}
	case .Quat:
		out.val_quat = (s.pin_type == .Quat || s.pin_type == .Vec4) ? hot.slot_read_quat(&s) : [4]f32{0, 0, 0, 1}
	case .Entity:
		out.val_ent = hot.slot_read_entity(&s)
	case .Delegate:
		out.val_delegate = hot.slot_read_delegate(&s)
	case .Struct_Val:
		if s.pass_mode == .By_Reference && s.ref_ptr != nil {
			sz := min(int(s.byte_size), hot.HOT_MAX_STRUCT_BYTES)
			if sz > 0 {
				copy(out.val_bytes[:sz], ([^]u8)(s.ref_ptr)[:sz])
				out.byte_size = u32(sz)
			}
			out.type_tag = s.type_tag
		} else if s.pin_type == .Struct_Val {
			out = s
		}
	}
	return out
}

_vg_get_var_blob :: proc(g: ^Visual_Graph, bb: ^VG_Runtime_Blackboard, var_name: string) -> (v: VG_Var_Decl, blob: []u8, ok: bool) {
	vi := vg_find_var_index(g, var_name)
	if vi < 0 || vi >= len(g.variables) do return {}, nil, false
	v = g.variables[vi]
	needed := vg_var_byte_size(g, v)
	payload := _vg_ensure_canary_blob_bb(bb, v.name, needed)
	if len(payload) == 0 do return {}, nil, false
	return v, payload, true
}

@(private)
_slot_init_from_defaults :: proc(
	pin_type:     hot.Hot_Pin_Type,
	default_f32:  f32,
	default_f64:  f64,
	default_int:  i32,
	default_i64:  i64,
	default_u64:  u64,
	default_bool: bool,
	default_vec2: [2]f32,
	default_vec3: [3]f32,
	default_vec4: [4]f32,
	default_str:  string,
	alloc_cstr:   bool,
) -> (slot: hot.Hot_Slot) {
	slot = hot.Hot_Slot{
		pin_type  = pin_type,
		pass_mode = .Copy_Value,
	}
	#partial switch pin_type {
	case .Float:                    slot.val_f32  = default_f32
	case .F64:                      slot.val_f64  = default_f64 != 0 ? default_f64 : f64(default_f32)
	case .Int:                      slot.val_int  = default_int
	case .Int64:                    slot.val_i64  = default_i64 != 0 ? default_i64 : i64(default_int)
	case .U8:
		uv := default_u64 != 0 ? default_u64 : (default_int > 0 ? u64(default_int) : 0)
		slot.val_u8 = u8(clamp(uv, 0, 255))
	case .Enum_U8, .BitSet_U8:
		slot.val_u64 = default_u64 != 0 ? default_u64 : (default_int != 0 ? transmute(u64)i64(default_int) : 0)
	case .I8:                       slot.val_i8   = i8(clamp(default_int, -128, 127))
	case .U16:
		uv := default_u64 != 0 ? default_u64 : (default_int > 0 ? u64(default_int) : 0)
		slot.val_u16 = u16(clamp(uv, 0, 65535))
	case .I16:                      slot.val_i16  = i16(clamp(default_int, -32768, 32767))
	case .U32:
		uv := default_u64 != 0 ? default_u64 : (default_int > 0 ? u64(default_int) : 0)
		slot.val_u32 = u32(uv)
	case .U64:
		slot.val_u64 = default_u64 != 0 ? default_u64 : (default_int > 0 ? u64(default_int) : 0)
	case .Bool:                     slot.val_bool = default_bool
	case .Vec2:                     slot.val_vec2 = default_vec2
	case .Vec3:                     slot.val_vec3 = default_vec3
	case .Vec4:                     slot.val_vec4 = default_vec4
	case .Quat:                     slot.val_quat = default_vec4 == ({0, 0, 0, 0}) ? {0, 0, 0, 1} : default_vec4
	case .Gameplay_Tag:
		slot.val_u32 = default_str != "" ? u32(gameplay_tag_make(default_str)) : u32(default_u64)
	}
	if alloc_cstr {
		slot.val_cstr = default_str != "" ? strings.clone_to_cstring(default_str, context.temp_allocator) : cstring("")
	}
	return slot
}

vg_sync_blackboard :: proc(g: ^Visual_Graph, bb: ^VG_Runtime_Blackboard) {
	if bb.initialized do return
	bb.initialized = true
	for v, i in g.variables {
		if i >= VG_MAX_VARS do break
		bb.slots[i] = _slot_init_from_defaults(
			v.pin_type,
			v.default_f32, v.default_f64,
			v.default_int, v.default_i64, v.default_u64,
			v.default_bool, v.default_vec2, v.default_vec3, v.default_vec4,
			v.default_str, alloc_cstr = false,
		)
		if v.pin_type == .Enum_U8 {
			bb.slots[i].val_u64 = vg_enum_resolve_value(g, v.custom_type_name, v.default_str, v.default_u64, v.default_int)
			if vg_enum_is_signed(g, v.custom_type_name) do bb.slots[i].flags |= hot.HOT_SLOT_FLAG_SIGNED
		}
		if v.pin_type == .String || v.pin_type == .Asset || v.default_str != "" {
			_bb_write_string_slot(bb, i, v.default_str)
		}
		ck := vg_resolve_container_kind(v)
		if ck == .Slice || ck == .Dynamic_Array {
			if v.pin_type == .Float {
				_ = _vg_ensure_f32_seq_bb(g, bb, v.name)
			} else {
				esz, eal := vg_scalar_type_size(g, v.pin_type, v.custom_type_name)
				_ = _vg_ensure_seq_bb(g, bb, v.name, esz, eal)
			}
		} else if ck != .Single || v.pin_type == .Struct_Val {
			if _, blob, bok := _vg_get_var_blob(g, bb, v.name); bok && len(blob) > 0 {
				bb.slots[i].ref_ptr   = &blob[0]
				bb.slots[i].byte_size = u32(len(blob))
			}
		}
	}
}

@(private = "file")
_vg_unpack_bitfield_slot :: proc(g: ^Visual_Graph, src_base: rawptr, avail_sz: int, f: VG_Struct_Field_Layout) -> hot.Hot_Slot {
	if src_base == nil || avail_sz <= 0 || f.bit_width <= 0 || f.bit_offset < 0 || f.bit_offset + f.bit_width > avail_sz * 8 {
		return {}
	}
	src_b := ([^]u8)(src_base)[:avail_sz]
	bw := min(f.bit_width, 64)
	val_u: u64 = 0
	for bi in 0 ..< bw {
		abs_bit := f.bit_offset + bi
		if ((src_b[abs_bit / 8] >> u32(abs_bit % 8)) & 1) != 0 {
			val_u |= (u64(1) << u32(bi))
		}
	}
	val_i := transmute(i64)val_u
	if bw < 64 && ((val_u >> u32(bw - 1)) & 1) != 0 {
		val_i = transmute(i64)(val_u | (~u64(0) << u32(bw)))
	}
	out := hot.Hot_Slot{pin_type = f.pin_type}
	#partial switch f.pin_type {
	case .Bool:                  out.val_bool = val_u != 0
	case .U8:                    out.val_u8   = u8(val_u)
	case .Enum_U8:
		if vg_enum_is_signed(g, f.custom_type) {
			out.val_u64 = transmute(u64)val_i
			out.flags |= hot.HOT_SLOT_FLAG_SIGNED
		} else {
			out.val_u64 = val_u
		}
	case .BitSet_U8:             out.val_u64  = val_u
	case .U16:                   out.val_u16  = u16(val_u)
	case .U32, .Gameplay_Tag:    out.val_u32  = u32(val_u)
	case .U64:                   out.val_u64  = val_u
	case .I8:                    out.val_i8   = i8(val_i)
	case .I16:                   out.val_i16  = i16(val_i)
	case .Int:                   out.val_int  = i32(val_i)
	case .Int64:                 out.val_i64  = val_i
	}
	return out
}

@(private = "file")
_vg_pack_bitfield_slot :: proc(dst_base: rawptr, total_sz: int, f: VG_Struct_Field_Layout, in_s: ^hot.Hot_Slot) {
	if dst_base == nil || total_sz <= 0 || in_s == nil || f.bit_width <= 0 || f.bit_offset < 0 || f.bit_offset + f.bit_width > total_sz * 8 {
		return
	}
	raw_bits: u64
	#partial switch f.pin_type {
	case .Bool:                   raw_bits = hot.slot_read_bool(in_s) ? 1 : 0
	case .I8, .I16, .Int, .Int64: raw_bits = transmute(u64)hot.slot_read_i64(in_s)
	case:                         raw_bits = hot.slot_read_u64(in_s)
	}
	dst_b := ([^]u8)(dst_base)[:total_sz]
	for bi in 0 ..< min(f.bit_width, 64) {
		abs_bit := f.bit_offset + bi
		b_idx := abs_bit / 8
		b_sh  := u32(abs_bit % 8)
		if ((raw_bits >> u32(bi)) & 1) != 0 {
			dst_b[b_idx] |= (u8(1) << b_sh)
		} else {
			dst_b[b_idx] &~= (u8(1) << b_sh)
		}
	}
}

@(private = "file")
_vg_extract_split_child :: proc(
	g:             ^Visual_Graph,
	parent_val:    hot.Hot_Slot,
	parent_pt:     hot.Hot_Pin_Type,
	parent_ct:     string,
	child_pt:      hot.Hot_Pin_Type,
	field_name:    string,
	want_by_ref:   bool,
) -> hot.Hot_Slot {
	comp_idx := -1
	if field_name == "x" do comp_idx = 0
	else if field_name == "y" do comp_idx = 1
	else if field_name == "z" do comp_idx = 2
	else if field_name == "w" do comp_idx = 3

	if comp_idx >= 0 && parent_pt in (bit_set[hot.Hot_Pin_Type]{.Vec2, .Vec3, .Vec4, .Quat}) {
		pv := parent_val
		val := f32(0)
		if parent_pt == .Vec2 && comp_idx < 2      do val = hot.slot_read_vec2(&pv)[comp_idx]
		else if parent_pt == .Vec3 && comp_idx < 3 do val = hot.slot_read_vec3(&pv)[comp_idx]
		else if parent_pt == .Vec4 && comp_idx < 4 do val = hot.slot_read_vec4(&pv)[comp_idx]
		else if parent_pt == .Quat && comp_idx < 4 do val = hot.slot_read_quat(&pv)[comp_idx]

		rptr: rawptr = nil
		if want_by_ref && pv.ref_ptr != nil {
			rptr = rawptr(&(cast([^]f32)pv.ref_ptr)[comp_idx])
		}
		return {
			pin_type  = .Float,
			pass_mode = rptr != nil ? .By_Reference : .Copy_Value,
			val_f32   = val,
			ref_ptr   = rptr,
		}
	}

	if parent_pt == .Struct_Val {
		pv := parent_val
		fl, total_sz, _ := vg_struct_layout(g, parent_ct, context.temp_allocator)
		for f in fl {
			if f.name == field_name {
				src_base := pv.ref_ptr != nil ? pv.ref_ptr : rawptr(&pv.val_bytes[0])
				avail_sz := pv.ref_ptr != nil ? int(pv.byte_size) : hot.HOT_MAX_STRUCT_BYTES
				if avail_sz <= 0 do avail_sz = total_sz
				if f.bit_width > 0 {
					return _vg_unpack_bitfield_slot(g, src_base, min(total_sz, avail_sz), f)
				}
				in_bounds := f.offset >= 0 && (pv.ref_ptr != nil ? (avail_sz == 0 || f.offset + f.size <= avail_sz) : (f.offset + f.size <= avail_sz))
				if in_bounds {
					f_ptr := rawptr(uintptr(src_base) + uintptr(f.offset))
					return _slot_read_from_ptr(f_ptr, child_pt, want_by_ref && pv.ref_ptr != nil, f.size, nil, child_pt == .Enum_U8 && vg_enum_is_signed(g, f.custom_type))
				}
			}
		}
	}
	return {pin_type = child_pt}
}

@(private = "file")
_eval_var_slot_from_bb :: proc(g: ^Visual_Graph, bb: ^VG_Runtime_Blackboard, var_name: string, as_ref: bool) -> hot.Hot_Slot {
	vi := vg_find_var_index(g, var_name)
	if vi < 0 || vi >= VG_MAX_VARS do return {}
	vdecl := g.variables[vi]
	s := bb.slots[vi]
	var_ptr := _bb_slot_value_ptr(bb, vi, vdecl.pin_type)
	ck := vg_resolve_container_kind(vdecl)
	if ck == .Slice || ck == .Dynamic_Array {
		if vdecl.pin_type == .Float {
			seq := _vg_ensure_f32_seq_bb(g, bb, vdecl.name)
			if seq != nil {
				s.ref_ptr   = rawptr(raw_data(seq^))
				s.slice_len = i32(len(seq^))
				s.slice_cap = i32(cap(seq^))
				var_ptr     = s.ref_ptr
			}
		} else {
			esz, eal := vg_scalar_type_size(g, vdecl.pin_type, vdecl.custom_type_name)
			seq_e := _vg_ensure_seq_bb(g, bb, vdecl.name, esz, eal)
			if seq_e != nil {
				s.ref_ptr   = seq_e.data
				s.slice_len = i32(seq_e.length)
				s.slice_cap = i32(seq_e.capacity)
				var_ptr     = s.ref_ptr
			}
		}
		s.pass_mode = as_ref ? .By_Reference : .Copy_Value
	} else {
		if vdecl.is_array || vdecl.pin_type == .Struct_Val {
			_, blob, bok := _vg_get_var_blob(g, bb, vdecl.name)
			if bok && len(blob) > 0 {
				var_ptr = rawptr(&blob[0])
				bb.slots[vi].ref_ptr   = var_ptr
				bb.slots[vi].byte_size = u32(len(blob))
				if vdecl.is_array {
					cnt := vdecl.array_count > 0 ? vdecl.array_count : 8
					if vg_resolve_container_kind(vdecl) == .Bounded_Array {
						coff := vg_bounded_array_count_offset(g, vdecl)
						if coff + 4 <= len(blob) do cnt = clamp(int((cast(^i32)&blob[coff])^), 0, cnt)
					}
					s.slice_len = i32(cnt)
				}
				s.byte_size = u32(len(blob))
				if vdecl.pin_type == .Struct_Val {
					if len(blob) <= hot.HOT_MAX_STRUCT_BYTES {
						s.val_byte_len = u8(len(blob))
						runtime.mem_copy(&s.val_bytes[0], &blob[0], len(blob))
					} else if !as_ref {
						buf := make([]u8, len(blob), context.temp_allocator)
						runtime.mem_copy(raw_data(buf), &blob[0], len(blob))
						s.ref_ptr = raw_data(buf)
					}
				}
			}
		}
		if as_ref {
			s.pass_mode = .By_Reference
			s.ref_ptr   = var_ptr
			if !vdecl.is_array && vdecl.pin_type != .Struct_Val {
				#partial switch vdecl.pin_type {
				case .Enum_U8, .BitSet_U8:
					s.byte_size = 8
				case .U8, .I8, .Bool:
					s.byte_size = 1
				case .U16, .I16:
					s.byte_size = 2
				case .Int, .U32, .Float, .Gameplay_Tag:
					s.byte_size = 4
				case .Int64, .U64, .F64, .Vec2:
					s.byte_size = 8
				case .Vec3:
					s.byte_size = 12
				case .Vec4, .Quat:
					s.byte_size = 16
				case .String, .Asset:
					s.byte_size = size_of(cstring)
				}
			}
		} else {
			s.pass_mode = .Copy_Value
			if ck == .Fixed_Array || ck == .Bounded_Array {
				s.ref_ptr = var_ptr
			} else if vdecl.pin_type != .Struct_Val || s.byte_size <= hot.HOT_MAX_STRUCT_BYTES {
				s.ref_ptr = nil
			}
			if vdecl.pin_type == .String || vdecl.pin_type == .Asset {
				_vm_decouple_string_slot(bb, &s)
			}
		}
	}
	return s
}

@(private)
_eval_pure_pin :: proc(
	g: ^Visual_Graph,
	bb: ^VG_Runtime_Blackboard,
	tH: Transform_Handle,
	raw_dt: f32,
	node_uid: int,
	out_pin_idx: int,
	depth: int,
) -> hot.Hot_Slot {
	if depth > 24 do return {}
	n := vg_find_node(g, node_uid)
	if n == nil || !n.enabled do return {}
	if out_pin_idx < 0 || out_pin_idx >= len(n.outputs) do return {}

	// 1. Handle Split Child Output Pin transparently from parent output pin
	op_def := n.outputs[out_pin_idx]
	if op_def.split_parent_name != "" {
		for pi in 0 ..< len(n.outputs) {
			if n.outputs[pi].name == op_def.split_parent_name {
				pv := _eval_pure_pin(g, bb, tH, raw_dt, node_uid, pi, depth + 1)
				res := _vg_extract_split_child(g, pv, n.outputs[pi].pin_type, n.outputs[pi].custom_type_name, op_def.pin_type, op_def.split_field_name, op_def.pass_mode == .By_Reference || op_def.is_addressable)
				_bb_set_live_pin(bb, n.uid, out_pin_idx, res)
				return res
			}
		}
	}

	w := ctx_world()
	entry_was_valid := w != nil && pool_valid(&w.transforms, Handle(tH))
	obj_dt := entry_was_valid ? transform_dt(tH, raw_dt) : raw_dt

	res: hot.Hot_Slot
	handled := true

	#partial switch n.kind {
	case .Math_Expr:
		if vm_res, ok_vm := vg_vm_eval_standalone_pure_node(g, bb, tH, raw_dt, n, out_pin_idx, depth); ok_vm {
			res = vm_res
		} else {
			res = {pin_type = .Float}
		}

	case .Odin_Function_Node:
		if n.is_pure {
			if vm_res, ok_vm := vg_vm_eval_standalone_pure_node(g, bb, tH, raw_dt, n, out_pin_idx, depth); ok_vm {
				res = vm_res
			} else if n.hot_proc_target != "" && hot_proc_exists(n.hot_proc_target) {
				frame: hot.Hot_Call_Frame
				arg_i := 0
				for pin_i in 0 ..< len(n.inputs) {
					if n.inputs[pin_i].pin_type == .Exec || n.inputs[pin_i].pin_type == .Delegate || n.inputs[pin_i].split_parent_name != "" do continue
					if arg_i >= hot.HOT_MAX_ARGS do break
					frame.inputs[arg_i] = _eval_node_input(g, bb, tH, raw_dt, n, pin_i, depth + 1)
					arg_i += 1
				}
				frame.input_count = i32(arg_i)
				hot_proc_invoke(n.hot_proc_target, tH, obj_dt, &frame)
				_bb_sync_ref_string_slots_after_call(bb, &frame)
				out_ord := 0
				for op, opi in n.outputs {
					if op.pin_type == .Exec || op.pin_type == .Delegate || op.split_parent_name != "" do continue
					if out_ord >= int(frame.output_count) do break
					_bb_set_live_pin(bb, n.uid, opi, frame.outputs[out_ord])
					if opi == out_pin_idx do res = frame.outputs[out_ord]
					out_ord += 1
				}
			} else {
				handled = false
			}
		} else {
			handled = false
		}

	case .Event_Tick:
		if out_pin_idx == 1      do res = {pin_type = .Float, val_f32 = raw_dt}
		else if out_pin_idx == 2 do res = {pin_type = .Float, val_f32 = obj_dt}

	case .Event_On_Trigger, .Event_On_Overlap_Enter, .Event_On_Overlap_Exit:
		if out_pin_idx == 1 do res = {pin_type = .Entity, val_ent = transform_to_hot_entity(bb.trigger_other_entity)}

	case .Event_On_Hit:
		switch out_pin_idx {
		case 1: res = {pin_type = .Entity, val_ent  = transform_to_hot_entity(bb.trigger_other_entity)}
		case 2: res = {pin_type = .Vec3,   val_vec3 = bb.hit_point}
		case 3: res = {pin_type = .Vec3,   val_vec3 = bb.hit_normal}
		case 4: res = {pin_type = .Float,  val_f32  = bb.hit_impulse}
		}

	case .Event_On_Gameplay_Event:
		switch out_pin_idx {
		case 1: res = {pin_type = .Entity,       val_ent  = transform_to_hot_entity(bb.last_event_sender)}
		case 2: res = {pin_type = .Gameplay_Tag, val_u32  = u32(bb.last_event_tag)}
		case 3: res = {pin_type = .Vec4,         val_vec4 = bb.last_event_vec}
		case 4: res = {pin_type = .U32,          val_u32  = bb.last_event_flags}
		}

	case .Event_Rig_Eval:
		switch out_pin_idx {
		case 1: res = {pin_type = .Entity, val_ent = transform_to_hot_entity(tH)}
		case 2: res = {pin_type = .Float,  val_f32 = raw_dt}
		case 3: res = {pin_type = .Float,  val_f32 = (bb != nil && bb.last_rig_time != 0) ? bb.last_rig_time : gfx.elapsed_time()}
		}

	case .Rig_Get_Control:
		switch out_pin_idx {
		case 0: res = {pin_type = .Vec3,  val_vec3 = {}}
		case 1: res = {pin_type = .Quat,  val_quat = QUAT_IDENTITY}
		case 2: res = {pin_type = .Float, val_f32  = 1.0}
		}

	case .Rig_Get_Blend_Param:
		fb: f32 = 0.0
		if len(n.inputs) > 1 {
			fbs := _eval_node_input(g, bb, tH, raw_dt, n, 1, depth + 1)
			fb = hot.slot_read_f32(&fbs)
		}
		res = {pin_type = .Float, val_f32 = fb}

	case .Call_Blueprint_Proc:
		if n.is_pure && depth < 12 {
			if rn := vg_find_proc_return_node(g, n.hot_proc_target); rn != nil {
				// Stage all call arguments locally BEFORE mutating `bb.custom_call_args`
				// so nested pure calls or reads of caller parameters are never clobbered!
				staged_args: [hot.HOT_MAX_ARGS]hot.Hot_Slot
				arg_n := 0
				for pi in 0 ..< len(n.inputs) {
					if n.inputs[pi].pin_type == .Exec || n.inputs[pi].split_parent_name != "" do continue
					if arg_n >= hot.HOT_MAX_ARGS do break
					staged_args[arg_n] = _eval_node_input(g, bb, tH, raw_dt, n, pi, depth + 1)
					arg_n += 1
				}
				prev_args := bb.custom_call_args
				prev_cnt  := bb.custom_call_arg_count
				bb.custom_call_args      = staged_args
				bb.custom_call_arg_count = arg_n
				// Locate corresponding return data pin index on `Proc_Return` (skipping split child pins!)
				want_ord := 0
				for op, opi in n.outputs {
					if opi == out_pin_idx do break
					if op.pin_type == .Exec || op.pin_type == .Delegate || op.split_parent_name != "" do continue
					want_ord += 1
				}
				ret_in_idx := -1
				cur_ord := 0
				for rp, rpi in rn.inputs {
					if rp.pin_type == .Exec || rp.pin_type == .Delegate || rp.split_parent_name != "" do continue
					if cur_ord == want_ord {
						ret_in_idx = rpi
						break
					}
					cur_ord += 1
				}
				if ret_in_idx >= 0 && ret_in_idx < len(rn.inputs) {
					res = _eval_node_input(g, bb, tH, raw_dt, rn, ret_in_idx, depth + 1)
				}
				bb.custom_call_args      = prev_args
				bb.custom_call_arg_count = prev_cnt
			} else {
				handled = false
			}
		} else {
			handled = false
		}

	case .Custom_Proc_Entry:
		if out_pin_idx == 0 {
			clean_g := g.name != "" ? g.name : "custom_graph"
			proc_sym := fmt.tprintf("mhgraph_%s__proc_%s", clean_g, n.hot_proc_target)
			slot_i := hot_proc_slot_index(proc_sym, false)
			res = {
				pin_type = .Delegate,
				val_delegate = hot.Hot_Delegate{
					entity    = transform_to_hot_entity(tH),
					proc_slot = slot_i,
					node_uid  = i32(n.uid),
				},
			}
		} else if out_pin_idx >= 2 && out_pin_idx < len(n.outputs) {
			arg_i := 0
			for oi in 2 ..< out_pin_idx {
				if n.outputs[oi].split_parent_name == "" do arg_i += 1
			}
			if arg_i < bb.custom_call_arg_count && arg_i < hot.HOT_MAX_ARGS {
				res = bb.custom_call_args[arg_i]
			} else {
				op := n.outputs[out_pin_idx]
				if op.pin_type == .Vec2 {
					res = {pin_type = .Vec2, val_vec2 = bb.last_payload_v2}
				} else if op.pin_type == .Bool {
					res = {pin_type = .Bool, val_bool = bb.last_pressed}
				} else if op.pin_type == .Float {
					res = {pin_type = .Float, val_f32 = bb.last_payload_f32}
				} else {
					res = _slot_init_from_defaults(
						op.pin_type,
						op.default_f32, op.default_f64,
						op.default_int, op.default_i64, op.default_u64,
						op.default_bool, op.default_vec2, op.default_vec3, op.default_vec4,
						op.default_str, alloc_cstr = true,
					)
				}
			}
		}

	case .Get_Variable:
		res = _eval_var_slot_from_bb(g, bb, n.var_name, out_pin_idx == 1)

	case .For_Loop:
		for li in bb.loop_indices {
			if li.active && li.node_uid == n.uid {
				if out_pin_idx == 1 {
					res = {pin_type = .Int, val_int = li.cur_idx}
				} else if out_pin_idx == 3 {
					// Re-resolve live element pointer from container storage on every read so
					// `Array_Append` / `Array_Clear` inside the loop body never leaves a dangling `elem_ptr`.
					live_ptr := li.elem_ptr
					if n.target_var_or_type != "" {
						vi_f := vg_find_var_index(g, n.target_var_or_type)
						idx_i := int(li.cur_idx)
						if vi_f >= 0 && idx_i >= 0 {
							vd_f := g.variables[vi_f]
							ck_f := vg_resolve_container_kind(vd_f)
							if vd_f.pin_type == .Float && (ck_f == .Slice || ck_f == .Dynamic_Array) {
								if seq_f := _vg_ensure_f32_seq_bb(g, bb, n.target_var_or_type); seq_f != nil && idx_i < len(seq_f^) {
									live_ptr = rawptr(&seq_f^[idx_i])
								} else {
									live_ptr = nil
								}
							} else if ck_f == .Slice || ck_f == .Dynamic_Array {
								esz_f, eal_f := vg_scalar_type_size(g, vd_f.pin_type, vd_f.custom_type_name)
								if seq_g := _vg_ensure_seq_bb(g, bb, n.target_var_or_type, esz_f, eal_f); seq_g != nil && idx_i < seq_g.length {
									live_ptr = _vg_raw_seq_elem_ptr(seq_g, idx_i)
								} else {
									live_ptr = nil
								}
							}
						}
					}
					if live_ptr != nil {
						sz, _ := vg_scalar_type_size(g, li.elem_pin_type, op_def.custom_type_name)
						is_es := li.elem_pin_type == .Enum_U8 && vg_enum_is_signed(g, op_def.custom_type_name)
						res = _slot_read_from_ptr(live_ptr, li.elem_pin_type, n.for_mode == .For_In_Ref, sz, bb, is_es)
					}
				}
				break
			}
		}
		if res.pin_type == .Exec {
			res = {pin_type = op_def.pin_type}
		}

	case .Get_Transform_Pos:
		if w != nil {
			if t := pool_get(&w.transforms, Handle(tH)); t != nil {
				if out_pin_idx == 1 {
					res = {pin_type = .Vec3, pass_mode = .By_Reference, val_vec3 = t.position, ref_ptr = &t.position, byte_size = u32(size_of([3]f32))}
				} else {
					res = {pin_type = .Vec3, pass_mode = .Copy_Value, val_vec3 = t.position}
				}
			}
		}
		if res.pin_type == .Exec do res = {pin_type = .Vec3}

	case .Get_Transform_Axes:
		tgt_s := _eval_node_input(g, bb, tH, raw_dt, n, 0, depth + 1)
		te := hot.slot_read_entity(&tgt_s)
		tgt_h := te.generation != 0 ? hot_entity_to_transform(te) : tH
		if w != nil && pool_valid(&w.transforms, Handle(tgt_h)) {
			q := quat_to_native(transform_world(tgt_h).rotation)
			if out_pin_idx == 0 {
				res = {pin_type = .Vec3, val_vec3 = linalg.quaternion128_mul_vector3(q, [3]f32{0, 0, -1})}
			} else if out_pin_idx == 1 {
				res = {pin_type = .Vec3, val_vec3 = linalg.quaternion128_mul_vector3(q, [3]f32{1, 0, 0})}
			} else if out_pin_idx == 2 {
				res = {pin_type = .Vec3, val_vec3 = linalg.quaternion128_mul_vector3(q, [3]f32{0, 1, 0})}
			} else {
				t := pool_get(&w.transforms, Handle(tgt_h))
				eul := t != nil ? quat_to_euler_xyz(t.rotation) : [3]f32{}
				res = {pin_type = .Vec3, val_vec3 = eul}
			}
		} else {
			if out_pin_idx == 0      do res = {pin_type = .Vec3, val_vec3 = {0, 0, -1}}
			else if out_pin_idx == 1 do res = {pin_type = .Vec3, val_vec3 = {1, 0, 0}}
			else if out_pin_idx == 2 do res = {pin_type = .Vec3, val_vec3 = {0, 1, 0}}
			else                     do res = {pin_type = .Vec3}
		}

	case .Math_Float:
		a_slot := _eval_node_input(g, bb, tH, raw_dt, n, 0, depth + 1)
		b_slot := _eval_node_input(g, bb, tH, raw_dt, n, 1, depth + 1)
		a := hot.slot_read_f32(&a_slot)
		b := hot.slot_read_f32(&b_slot)
		val: f32 = 0
		switch n.math_op {
		case .Add:      val = a + b
		case .Sub:      val = a - b
		case .Mul:      val = a * b
		case .Div:      val = abs(b) > 1e-6 ? (a / b) : 0
		case .Sin_Wave: val = math.sin(a * math.TAU) * b
		case .Damp:     val = hot.damp_f32(a, b, 8.0, obj_dt)
		}
		res = {pin_type = .Float, val_f32 = val}

	case .Vec3_Scale_Add:
		base_s  := _eval_node_input(g, bb, tH, raw_dt, n, 0, depth + 1)
		axis_s  := _eval_node_input(g, bb, tH, raw_dt, n, 1, depth + 1)
		scale_s := _eval_node_input(g, bb, tH, raw_dt, n, 2, depth + 1)
		res = {pin_type = .Vec3, val_vec3 = hot.slot_read_vec3(&base_s) + hot.slot_read_vec3(&axis_s) * hot.slot_read_f32(&scale_s)}

	case .Auto_Cast:
		in_s := _eval_node_input(g, bb, tH, raw_dt, n, 0, depth + 1)
		res = _cast_hot_slot(in_s, op_def.pin_type)

	case .Reroute_Knot:
		res = _eval_node_input(g, bb, tH, raw_dt, n, 0, depth + 1)

	case .Make_Vec2:
		sx := _eval_node_input(g, bb, tH, raw_dt, n, 0, depth + 1)
		sy := _eval_node_input(g, bb, tH, raw_dt, n, 1, depth + 1)
		res = {pin_type = .Vec2, val_vec2 = {hot.slot_read_f32(&sx), hot.slot_read_f32(&sy)}}

	case .Make_Vec3:
		sx := _eval_node_input(g, bb, tH, raw_dt, n, 0, depth + 1)
		sy := _eval_node_input(g, bb, tH, raw_dt, n, 1, depth + 1)
		sz := _eval_node_input(g, bb, tH, raw_dt, n, 2, depth + 1)
		res = {pin_type = .Vec3, val_vec3 = {hot.slot_read_f32(&sx), hot.slot_read_f32(&sy), hot.slot_read_f32(&sz)}}

	case .Make_Vec4:
		sx := _eval_node_input(g, bb, tH, raw_dt, n, 0, depth + 1)
		sy := _eval_node_input(g, bb, tH, raw_dt, n, 1, depth + 1)
		sz := _eval_node_input(g, bb, tH, raw_dt, n, 2, depth + 1)
		sw := _eval_node_input(g, bb, tH, raw_dt, n, 3, depth + 1)
		res = {pin_type = .Vec4, val_vec4 = {hot.slot_read_f32(&sx), hot.slot_read_f32(&sy), hot.slot_read_f32(&sz), hot.slot_read_f32(&sw)}}

	case .Make_Color:
		sc := _eval_node_input(g, bb, tH, raw_dt, n, 0, depth + 1)
		res = {pin_type = .Vec4, val_vec4 = hot.slot_read_vec4(&sc)}

	case .Make_Literal:
		res = _eval_node_input(g, bb, tH, raw_dt, n, 0, depth + 1)

	case .Make_Struct:
		fl, total_sz, _ := vg_struct_layout(g, n.target_var_or_type, context.temp_allocator)
		res = {pin_type = .Struct_Val, byte_size = u32(max(total_sz, 0))}
		dst_base: rawptr = &res.val_bytes[0]
		if total_sz <= hot.HOT_MAX_STRUCT_BYTES {
			res.val_byte_len = u8(max(total_sz, 0))
		} else {
			buf := make([]u8, total_sz, context.temp_allocator)
			dst_base = raw_data(buf)
			res.ref_ptr = dst_base
		}
		for f, fi in fl {
			if fi >= len(n.inputs) do break
			in_s := _eval_node_input(g, bb, tH, raw_dt, n, fi, depth + 1)
			if f.bit_width > 0 {
				_vg_pack_bitfield_slot(dst_base, total_sz, f, &in_s)
			} else if f.offset >= 0 && f.offset + f.size <= total_sz {
				_slot_write_to_ptr(rawptr(uintptr(dst_base) + uintptr(f.offset)), f.pin_type, &in_s, f.size, bb)
			}
		}

	case .Break_Struct:
		in_s := _eval_node_input(g, bb, tH, raw_dt, n, 0, depth + 1)
		res = _eval_read_struct_or_bf_field(g, bb, &in_s, n.target_var_or_type, out_pin_idx)

	case .Array_Op:
		mode := VG_Array_Op_Mode(clamp(n.sub_op, 0, int(VG_Array_Op_Mode.Sub_Slice)))
		if mode == .Get_Copy || mode == .Get_Ref || mode == .Len || mode == .Sub_Slice {
			vi := vg_find_var_index(g, n.target_var_or_type)
			if vi >= 0 {
				vd := g.variables[vi]
				v_ck := vg_resolve_container_kind(vd)
				// Evaluate all input pins BEFORE acquiring map-bucket pointers (`_vg_ensure_*_seq_bb`)
				// so evaluating an input that lazily inserts into `bb.var_*_seqs` can never rehash and dangle `seq`!
				s0, s1: hot.Hot_Slot
				if mode == .Sub_Slice {
					s0 = _eval_node_input(g, bb, tH, raw_dt, n, 0, depth + 1)
					s1 = _eval_node_input(g, bb, tH, raw_dt, n, 1, depth + 1)
				} else if mode == .Get_Copy || mode == .Get_Ref {
					s0 = _eval_node_input(g, bb, tH, raw_dt, n, 0, depth + 1)
				}
				if vd.pin_type == .Float && (v_ck == .Slice || v_ck == .Dynamic_Array) {
					seq := _vg_ensure_f32_seq_bb(g, bb, n.target_var_or_type)
					if seq != nil {
						if mode == .Len {
							res = {pin_type = .Int, val_int = i32(len(seq^))}
						} else if mode == .Sub_Slice {
							lo := clamp(int(hot.slot_read_int(&s0)), 0, len(seq^))
							hi := clamp(int(hot.slot_read_int(&s1)), lo, len(seq^))
							res = {pin_type = .Float, ref_ptr = (hi > lo) ? rawptr(&seq^[lo]) : nil, slice_len = i32(hi - lo), slice_cap = -1}
						} else if len(seq^) > 0 {
							idx := clamp(int(hot.slot_read_int(&s0)), 0, len(seq^) - 1)
							if mode == .Get_Ref {
								res = {pin_type = .Float, pass_mode = .By_Reference, ref_ptr = rawptr(&seq^[idx]), byte_size = u32(size_of(f32))}
							} else {
								res = {pin_type = .Float, val_f32 = seq^[idx]}
							}
						}
					}
				} else if v_ck == .Slice || v_ck == .Dynamic_Array {
					esz, eal := vg_scalar_type_size(g, vd.pin_type, vd.custom_type_name)
					seq_e := _vg_ensure_seq_bb(g, bb, n.target_var_or_type, esz, eal)
					if seq_e != nil {
						if mode == .Len {
							res = {pin_type = .Int, val_int = i32(seq_e.length)}
						} else if mode == .Sub_Slice {
							lo := clamp(int(hot.slot_read_int(&s0)), 0, seq_e.length)
							hi := clamp(int(hot.slot_read_int(&s1)), lo, seq_e.length)
							res = {pin_type = vd.pin_type, ref_ptr = (hi > lo) ? _vg_raw_seq_elem_ptr(seq_e, lo) : nil, slice_len = i32(hi - lo), slice_cap = -1}
						} else if seq_e.length > 0 {
							idx := clamp(int(hot.slot_read_int(&s0)), 0, seq_e.length - 1)
							eptr := _vg_raw_seq_elem_ptr(seq_e, idx)
							is_es := vd.pin_type == .Enum_U8 && vg_enum_is_signed(g, vd.custom_type_name)
							res = _slot_read_from_ptr(eptr, vd.pin_type, mode == .Get_Ref, seq_e.elem_size, bb, is_es)
						}
					}
				} else if v, blob, bok := _vg_get_var_blob(g, bb, n.target_var_or_type); bok && len(blob) > 0 {
					cnt := v.array_count > 0 ? v.array_count : 8
					cur_len := cnt
					if vg_resolve_container_kind(v) == .Bounded_Array {
						coff := vg_bounded_array_count_offset(g, v)
						if coff + 4 <= len(blob) {
							cur_len = clamp(int((cast(^i32)&blob[coff])^), 0, cnt)
						}
					}
					elem_sz, _ := vg_scalar_type_size(g, v.pin_type, v.custom_type_name)
					elem_sz = max(elem_sz, 1)
					if mode == .Len {
						res = {pin_type = .Int, val_int = i32(cur_len)}
					} else if mode == .Sub_Slice {
						lo := clamp(int(hot.slot_read_int(&s0)), 0, cur_len)
						hi := clamp(int(hot.slot_read_int(&s1)), lo, cur_len)
						res = {pin_type = v.pin_type, ref_ptr = (hi > lo) ? rawptr(&blob[lo * elem_sz]) : nil, slice_len = i32(hi - lo), slice_cap = -1}
					} else if cur_len > 0 {
						idx := clamp(int(hot.slot_read_int(&s0)), 0, cur_len - 1)
						eptr := rawptr(&blob[idx * elem_sz])
						is_es := v.pin_type == .Enum_U8 && vg_enum_is_signed(g, v.custom_type_name)
						res = _slot_read_from_ptr(eptr, v.pin_type, mode == .Get_Ref, elem_sz, bb, is_es)
					}
				}
			}
		} else {
			handled = false
		}

	case .BitSet_Op:
		mode := VG_BitSet_Op_Mode(clamp(n.sub_op, 0, int(VG_BitSet_Op_Mode.Is_Empty)))
		if mode == .Has_Flag || mode == .Is_Empty {
			s0 := _eval_node_input(g, bb, tH, raw_dt, n, 0, depth + 1)
			mask := hot.slot_read_u64(&s0)
			if mode == .Is_Empty {
				res = {pin_type = .Bool, val_bool = (mask == 0)}
			} else {
				s1 := _eval_node_input(g, bb, tH, raw_dt, n, 1, depth + 1)
				bs_en := len(n.inputs) > 0 ? n.inputs[0].custom_type_name : ""
				if bs_en == "" do bs_en = n.target_var_or_type
				if bs_en == "" && len(n.inputs) > 1 do bs_en = n.inputs[1].custom_type_name
				bit_idx, ok_b := vg_bitset_enum_bit_index(g, bs_en, hot.slot_read_i64(&s1))
				res = {pin_type = .Bool, val_bool = ok_b && (mask & (u64(1) << bit_idx)) != 0}
			}
		} else {
			handled = false
		}

	case .Anim_Clip_Eval:
		spd_s  := _eval_node_input(g, bb, tH, raw_dt, n, 0, depth + 1)
		norm_s := _eval_node_input(g, bb, tH, raw_dt, n, 1, depth + 1)
		ph := math.mod(hot.slot_read_f32(&norm_s) + obj_dt * hot.slot_read_f32(&spd_s), 1.0)
		res = {pin_type = .Float, val_f32 = out_pin_idx == 1 ? ph : 1.0}

	case .Anim_Blend_Layered:
		s0 := _eval_node_input(g, bb, tH, raw_dt, n, 0, depth + 1)
		s1 := _eval_node_input(g, bb, tH, raw_dt, n, 1, depth + 1)
		s2 := _eval_node_input(g, bb, tH, raw_dt, n, 2, depth + 1)
		res = {pin_type = .Float, val_f32 = math.lerp(hot.slot_read_f32(&s0), hot.slot_read_f32(&s1), clamp(hot.slot_read_f32(&s2), 0.0, 1.0))}

	case .Anim_Spring_Damper:
		s0 := _eval_node_input(g, bb, tH, raw_dt, n, 0, depth + 1)
		s1 := _eval_node_input(g, bb, tH, raw_dt, n, 1, depth + 1)
		s2 := _eval_node_input(g, bb, tH, raw_dt, n, 2, depth + 1)
		res = {pin_type = .Float, val_f32 = hot.damp_f32(hot.slot_read_f32(&s0), hot.slot_read_f32(&s1), max(hot.slot_read_f32(&s2), 0.01), obj_dt)}

	case .VFX_GPU_Curl_Force:
		s0 := _eval_node_input(g, bb, tH, raw_dt, n, 0, depth + 1)
		s1 := _eval_node_input(g, bb, tH, raw_dt, n, 1, depth + 1)
		s2 := _eval_node_input(g, bb, tH, raw_dt, n, 2, depth + 1)
		vel := hot.slot_read_vec3(&s0)
		swirl := [3]f32{math.sin(vel.y * 1.7), math.cos(vel.x * 1.3), math.sin(vel.z * 1.5)} * (hot.slot_read_f32(&s1) * obj_dt)
		res = {pin_type = .Vec3, val_vec3 = (vel + swirl) * math.exp(-max(hot.slot_read_f32(&s2), f32(0.0)) * max(obj_dt, f32(0.0)))}

	case .VFX_Color_Size_Life:
		s_age := _eval_node_input(g, bb, tH, raw_dt, n, 0, depth + 1)
		s_min := _eval_node_input(g, bb, tH, raw_dt, n, 1, depth + 1)
		s_max := _eval_node_input(g, bb, tH, raw_dt, n, 2, depth + 1)
		res = {pin_type = .Float, val_f32 = math.lerp(hot.slot_read_f32(&s_min), hot.slot_read_f32(&s_max), clamp(hot.slot_read_f32(&s_age), 0.0, 1.0))}

	case .Audio_Random_Container:
		s_seed  := _eval_node_input(g, bb, tH, raw_dt, n, 0, depth + 1)
		s_count := _eval_node_input(g, bb, tH, raw_dt, n, 1, depth + 1)
		cnt     := max(int(hot.slot_read_int(&s_count)), 1)
		frac    := math.mod(abs(hot.slot_read_f32(&s_seed)), f32(1.0))
		res = {pin_type = .Int, val_int = i32(clamp(int(frac * f32(cnt)), 0, cnt - 1))}

	case .Audio_Modulate_Pitch_Vol:
		s_base := _eval_node_input(g, bb, tH, raw_dt, n, 0, depth + 1)
		s_rng  := _eval_node_input(g, bb, tH, raw_dt, n, 1, depth + 1)
		s_seed := _eval_node_input(g, bb, tH, raw_dt, n, 2, depth + 1)
		frac   := math.mod(abs(hot.slot_read_f32(&s_seed)), f32(1.0))
		res = {pin_type = .Float, val_f32 = hot.slot_read_f32(&s_base) + (frac * 2.0 - 1.0) * hot.slot_read_f32(&s_rng)}

	case .AI_Check_Arrival:
		s_tol := _eval_node_input(g, bb, tH, raw_dt, n, 0, depth + 1)
		res = {pin_type = .Bool, val_bool = visual_script_ai_arrived_runtime(tH, hot.slot_read_f32(&s_tol))}

	case .Make_Array:
		cnt := len(n.inputs)
		et := n.target_var_or_type != "" ? n.target_var_or_type : "f32"
		pt, _ := _vg_make_array_elem_pin_type(et)
		res = {pin_type = pt, slice_len = i32(cnt), slice_cap = -1}
		if cnt > 0 {
			esz, _ := vg_scalar_type_size(g, pt, et)
			if esz <= 0 do esz = size_of(f32)
			raw_buf := make([]u8, cnt * esz, context.temp_allocator)
			for i in 0 ..< cnt {
				s := _eval_node_input(g, bb, tH, raw_dt, n, i, depth + 1)
				dst_p := rawptr(&raw_buf[i * esz])
				_slot_write_to_ptr(dst_p, pt, &s, esz, bb)
			}
			res.ref_ptr   = raw_data(raw_buf)
			res.byte_size = u32(len(raw_buf))
		}

	case .Call_Proc:
		// Pure L0 Gameplay API (`hot`, `move`, `phys`) catalog procedure evaluation in Blueprint Live Play!
		if (len(n.inputs) == 0 || n.inputs[0].pin_type != .Exec) && _cp_domain_pkg(n) != "" {
			if out_val, ok_cp := _eval_hot_call_proc_pure(g, bb, tH, raw_dt, n, out_pin_idx, depth); ok_cp {
				res = out_val
			} else {
				handled = false
			}
		} else {
			handled = false
		}

	case .Call_Hot_Proc:
		if len(n.inputs) == 0 || n.inputs[0].pin_type != .Exec {
			if n.hot_proc_target != "" && hot_proc_exists(n.hot_proc_target) {
				frame: hot.Hot_Call_Frame
				arg_i := 0
				for pin_i in 0 ..< len(n.inputs) {
					if n.inputs[pin_i].split_parent_name != "" do continue
					if arg_i >= hot.HOT_MAX_ARGS do break
					frame.inputs[arg_i] = _eval_node_input(g, bb, tH, raw_dt, n, pin_i, depth + 1)
					arg_i += 1
				}
				frame.input_count = i32(arg_i)
				hot_proc_invoke(n.hot_proc_target, tH, obj_dt, &frame)
				_bb_sync_ref_string_slots_after_call(bb, &frame)
				out_ord := 0
				for op, opi in n.outputs {
					if op.pin_type == .Exec || op.pin_type == .Delegate || op.split_parent_name != "" do continue
					if out_ord >= int(frame.output_count) do break
					_bb_set_live_pin(bb, n.uid, opi, frame.outputs[out_ord])
					if opi == out_pin_idx do res = frame.outputs[out_ord]
					out_ord += 1
				}
			}
		} else {
			handled = false
		}

	case:
		handled = false
	}

	if !handled {
		if cached, ok := _bb_get_live_pin(bb, n.uid, out_pin_idx); ok {
			return cached
		}
		return {pin_type = op_def.pin_type}
	}

	_bb_set_live_pin(bb, n.uid, out_pin_idx, res)
	return res
}

@(private)
_eval_node_input :: proc(
	g: ^Visual_Graph,
	bb: ^VG_Runtime_Blackboard,
	tH: Transform_Handle,
	raw_dt: f32,
	dst_node: ^VG_Node,
	in_pin_idx: int,
	depth: int,
) -> hot.Hot_Slot {
	if in_pin_idx < 0 || in_pin_idx >= len(dst_node.inputs) do return {}
	pdef := dst_node.inputs[in_pin_idx]

	// Assemble split parent input value dynamically from its expanded child pins
	if pdef.split_expanded {
		assembled := hot.Hot_Slot{pin_type = pdef.pin_type, pass_mode = .Copy_Value}
		if pdef.pin_type == .Vec2 do assembled.val_vec2 = pdef.default_vec2
		else if pdef.pin_type == .Vec3 do assembled.val_vec3 = pdef.default_vec3
		else if pdef.pin_type == .Vec4 do assembled.val_vec4 = pdef.default_vec4
		else if pdef.pin_type == .Quat do assembled.val_quat = {0, 0, 0, 1}
		fl: []VG_Struct_Field_Layout
		assembled_tot := 0
		assembled_base: rawptr = &assembled.val_bytes[0]
		if pdef.pin_type == .Struct_Val {
			fl, assembled_tot, _ = vg_struct_layout(g, pdef.custom_type_name, context.temp_allocator)
			assembled.byte_size = u32(max(assembled_tot, 0))
			if assembled_tot <= hot.HOT_MAX_STRUCT_BYTES {
				assembled.val_byte_len = u8(max(assembled_tot, 0))
			} else {
				buf := make([]u8, assembled_tot, context.temp_allocator)
				assembled_base = raw_data(buf)
				assembled.ref_ptr = assembled_base
			}
		}
		for ci in 0 ..< len(dst_node.inputs) {
			cp := dst_node.inputs[ci]
			if cp.split_parent_name != pdef.name do continue
			cs := _eval_node_input(g, bb, tH, raw_dt, dst_node, ci, depth + 1)
			if pdef.pin_type in (bit_set[hot.Hot_Pin_Type]{.Vec2, .Vec3, .Vec4, .Quat}) {
				fv := hot.slot_read_f32(&cs)
				cidx := -1
				if cp.split_field_name == "x" do cidx = 0
				else if cp.split_field_name == "y" do cidx = 1
				else if cp.split_field_name == "z" do cidx = 2
				else if cp.split_field_name == "w" do cidx = 3
				if cidx >= 0 {
					if pdef.pin_type == .Vec2 && cidx < 2      do assembled.val_vec2[cidx] = fv
					else if pdef.pin_type == .Vec3 && cidx < 3 do assembled.val_vec3[cidx] = fv
					else if pdef.pin_type == .Vec4 && cidx < 4 do assembled.val_vec4[cidx] = fv
					else if pdef.pin_type == .Quat && cidx < 4 do assembled.val_quat[cidx] = fv
				}
			} else if pdef.pin_type == .Struct_Val {
				for f in fl {
					if f.name != cp.split_field_name do continue
					if f.bit_width > 0 {
						_vg_pack_bitfield_slot(assembled_base, assembled_tot, f, &cs)
					} else if f.offset >= 0 && f.offset + f.size <= assembled_tot {
						_slot_write_to_ptr(rawptr(uintptr(assembled_base) + uintptr(f.offset)), f.pin_type, &cs, f.size, bb)
					}
					break
				}
			}
		}
		return assembled
	}

	for wire in g.wires {
		if wire.to_uid == dst_node.uid && wire.to_pin == in_pin_idx {
			if pdef.pin_type == .String {
				// Unwrap any intermediate `.Reroute_Knot` hops so Delegate -> Reroute -> String resolves cleanly.
				src_uid := wire.from_uid
				src_pin := wire.from_pin
				for _ in 0 ..< 16 {
					sn := vg_find_node(g, src_uid)
					if sn == nil do break
					if sn.kind == .Reroute_Knot {
						found_hop := false
						for rw in g.wires {
							if rw.to_uid == sn.uid && rw.to_pin == 0 {
								src_uid = rw.from_uid
								src_pin = rw.from_pin
								found_hop = true
								break
							}
						}
						if found_hop do continue
					}
					if sn.kind == .Custom_Proc_Entry && src_pin == 0 {
						pname := sn.hot_proc_target != "" ? sn.hot_proc_target : sn.title
						return _slot_init_from_defaults(.String, 0, 0, 0, 0, 0, false, {}, {}, {}, pname, alloc_cstr = true)
					}
					break
				}
			}
			val := _eval_pure_pin(g, bb, tH, raw_dt, wire.from_uid, wire.from_pin, depth)
			if vg_pin_container_kind(pdef) == .Single && pdef.pass_mode == .Copy_Value && val.pass_mode == .By_Reference && val.ref_ptr != nil {
				cb := val.byte_size > 0 ? int(val.byte_size) : int(val.val_byte_len)
				val = _slot_read_from_ptr(val.ref_ptr, val.pin_type, false, cb, bb, (val.flags & hot.HOT_SLOT_FLAG_SIGNED) != 0)
			}
			return val
		}
	}

	// AnimGraph-style inline pin binding (`st.Color`, `self`, `hot.self()`, or enclosing Custom Event param) when unwired
	if pdef.bound_expr != "" {
		be := strings.trim_space(pdef.bound_expr)
		if be == "self" || be == "hot.self()" {
			return hot.Hot_Slot{pin_type = .Entity, val_ent = transform_to_hot_entity(tH)}
		}
		if dst_node.owner_proc != "" && !strings.has_prefix(be, "st.") && !strings.has_prefix(be, "state.") && !strings.has_prefix(be, "bp.") && !strings.has_prefix(be, "_bp.") && !strings.has_prefix(be, "&") {
			if entry := vg_find_custom_proc_node(g, dst_node.owner_proc); entry != nil {
				for oi in 2 ..< len(entry.outputs) {
					if entry.outputs[oi].name == be {
						slot := _eval_pure_pin(g, bb, tH, raw_dt, entry.uid, oi, depth + 1)
						if pdef.pass_mode != .By_Reference && slot.pin_type != pdef.pin_type && slot.pin_type != .Exec {
							slot = _cast_hot_slot(slot, pdef.pin_type)
						}
						return slot
					}
				}
			}
		}
		if vi_b, fi_b, _, _, ok_bt := vg_resolve_bound_expr_target(g, be); ok_bt {
			vdecl_b := g.variables[vi_b]
			want_ref := pdef.pass_mode == .By_Reference
			slot := _eval_var_slot_from_bb(g, bb, vdecl_b.name, want_ref)
			if fi_b >= 0 {
				slot = _eval_read_struct_or_bf_field(g, bb, &slot, vdecl_b.custom_type_name, fi_b, want_ref)
			}
			if !want_ref && slot.pin_type != pdef.pin_type && slot.pin_type != .Exec {
				slot = _cast_hot_slot(slot, pdef.pin_type)
			}
			return slot
		}
	}

	def_slot := _slot_init_from_defaults(
		pdef.pin_type,
		pdef.default_f32, pdef.default_f64,
		pdef.default_int, pdef.default_i64, pdef.default_u64,
		pdef.default_bool, pdef.default_vec2, pdef.default_vec3, pdef.default_vec4,
		pdef.default_str, alloc_cstr = true,
	)
	if pdef.pin_type == .Enum_U8 {
		def_slot.val_u64 = vg_enum_resolve_value(g, pdef.custom_type_name, pdef.default_str, pdef.default_u64, pdef.default_int)
		if vg_enum_is_signed(g, pdef.custom_type_name) do def_slot.flags |= hot.HOT_SLOT_FLAG_SIGNED
	}
	return def_slot
}

@(private = "file")
_eval_read_struct_or_bf_field :: proc(g: ^Visual_Graph, bb: ^VG_Runtime_Blackboard, in_s: ^hot.Hot_Slot, type_name: string, field_idx: int, by_ref := false) -> hot.Hot_Slot {
	if g == nil || in_s == nil || field_idx < 0 do return {}
	fl, total_sz, _ := vg_struct_layout(g, type_name, context.temp_allocator)
	if field_idx >= len(fl) do return {}
	f := fl[field_idx]
	src_base := in_s.ref_ptr != nil ? in_s.ref_ptr : rawptr(&in_s.val_bytes[0])
	avail_sz := in_s.ref_ptr != nil ? int(in_s.byte_size) : hot.HOT_MAX_STRUCT_BYTES
	if avail_sz <= 0 do avail_sz = total_sz
	if f.bit_width > 0 {
		return _vg_unpack_bitfield_slot(g, src_base, min(total_sz, avail_sz), f)
	}
	if f.offset >= 0 && f.offset + f.size <= avail_sz {
		f_ptr := rawptr(uintptr(src_base) + uintptr(f.offset))
		is_s := f.pin_type == .Enum_U8 && vg_enum_is_signed(g, f.custom_type)
		return _slot_read_from_ptr(f_ptr, f.pin_type, by_ref && in_s.ref_ptr != nil, f.size, bb, is_s)
	}
	return {}
}

@(private = "file")
_find_exec_target :: proc(g: ^Visual_Graph, from_uid: int, from_exec_pin: int) -> int {
	for wire in g.wires {
		if wire.from_uid == from_uid && wire.from_pin == from_exec_pin {
			return wire.to_uid
		}
	}
	return 0
}

// Resolves `(target_proc_name, target_node_uid)` from either a `◇ Delegate` input wire OR `n.hot_proc_target` dropdown!
@(private = "file")
_resolve_delegate_target_on_node :: proc(g: ^Visual_Graph, bb: ^VG_Runtime_Blackboard, tH: Transform_Handle, raw_dt: f32, n: ^VG_Node, del_pin_idx: int) -> (target_proc: string, target_uid: int) {
	del_slot := _eval_node_input(g, bb, tH, raw_dt, n, del_pin_idx, 0)
	del := hot.slot_read_delegate(&del_slot)
	if del.node_uid > 0 {
		if pn := vg_find_node(g, int(del.node_uid)); pn != nil {
			clean_g := g.name != "" ? g.name : "custom_graph"
			return fmt.tprintf("mhgraph_%s__proc_%s", clean_g, pn.hot_proc_target), int(del.node_uid)
		}
	}
	if n.hot_proc_target != "" {
		if pn := vg_find_custom_proc_node(g, n.hot_proc_target); pn != nil {
			clean_g := g.name != "" ? g.name : "custom_graph"
			return fmt.tprintf("mhgraph_%s__proc_%s", clean_g, pn.hot_proc_target), pn.uid
		}
		return n.hot_proc_target, 0
	}
	return "", 0
}

// Evaluates an execution chain starting from `entry_node_uid` (`Event_Init`, `Event_Tick`, `Custom_Proc_Entry`, etc.).
vg_eval_from_entry_uid :: proc(g: ^Visual_Graph, bb: ^VG_Runtime_Blackboard, tH: Transform_Handle, raw_dt: f32, entry_node_uid: int, call_depth: int = 0) {
	if g == nil || bb == nil || entry_node_uid <= 0 do return
	prev_ent := hot.set_current_entity(hot.Hot_Entity{index = u32(tH.index), generation = u16(tH.generation)})
	defer _ = hot.set_current_entity(prev_ent)
	if call_depth >= VG_VM_MAX_CALL_DEPTH {
		visual_script_report_loop_fuse(tH, u32(entry_node_uid > 0 ? entry_node_uid : 1))
		return
	}
	vg_sync_blackboard(g, bb)
	if call_depth == 0 {
		clear(&bb.last_exec_path)
		bb.loop_break_requested    = false
		bb.loop_continue_requested = false
		bb.custom_returned         = false
	}

	entry_node := vg_find_node(g, entry_node_uid)
	if entry_node == nil || !entry_node.enabled do return
	_bb_record_exec_uid(bb, entry_node_uid)

	// Option B Unified Register Bytecode VM (< 1 ms compile, zero external compiler / DLL!)
	if vg_vm_run_entry(g, bb, tH, raw_dt, entry_node_uid, call_depth) {
		return
	}

	// `Custom_Proc_Entry` (`◇ Delegate` = 0, `▷ Exec` = 1) and `Delay_Timer` (`Active` = 0, `Completed` = 1) start at output 1!
	start_exec_pin := (entry_node.kind == .Custom_Proc_Entry || entry_node.kind == .Delay_Timer) ? 1 : 0
	cur_uid := _find_exec_target(g, entry_node_uid, start_exec_pin)
	_eval_exec_chain_from_uid(g, bb, tH, raw_dt, cur_uid, call_depth)
}

@(private)
_eval_exec_chain_from_uid :: proc(g: ^Visual_Graph, bb: ^VG_Runtime_Blackboard, tH: Transform_Handle, raw_dt: f32, start_uid: int, call_depth: int) {
	if start_uid <= 0 || call_depth >= VG_VM_MAX_CALL_DEPTH do return
	cur_uid := start_uid

	w := ctx_world()
	entry_was_valid := w != nil && pool_valid(&w.transforms, Handle(tH))
	obj_dt := entry_was_valid ? transform_dt(tH, raw_dt) : raw_dt

	deferred_uids := make([dynamic]int, 0, 4, context.temp_allocator)
	defer {
		for di := len(deferred_uids) - 1; di >= 0; di -= 1 {
			saved_brk := bb.loop_break_requested
			saved_cnt := bb.loop_continue_requested
			saved_ret := bb.custom_returned
			bb.loop_break_requested    = false
			bb.loop_continue_requested = false
			bb.custom_returned         = false
			_eval_exec_chain_from_uid(g, bb, tH, raw_dt, deferred_uids[di], call_depth + 1)
			bb.loop_break_requested    = saved_brk
			bb.loop_continue_requested = saved_cnt
			bb.custom_returned         = saved_ret
		}
	}

	hops := 0
	for cur_uid != 0 && hops < 128 {
		if bb.loop_break_requested || bb.loop_continue_requested || bb.custom_returned do break
		hops += 1
		n := vg_find_node(g, cur_uid)
		if n == nil do break
		_bb_record_exec_uid(bb, cur_uid)

		next_exec_pin := 0
		if !n.enabled {
			next_exec_pin = vg_muted_passthrough_exec_pin(n.kind)
			if next_exec_pin < 0 do break
		} else {
			#partial switch n.kind {
			case .Set_Variable:
				vi := vg_find_var_index(g, n.var_name)
				if vi >= 0 && vi < VG_MAX_VARS {
					in_val := _eval_node_input(g, bb, tH, raw_dt, n, 1, 0)
					vdecl := g.variables[vi]
					v_ck := vg_resolve_container_kind(vdecl)
					if v_ck == .Slice || v_ck == .Dynamic_Array {
						if vdecl.pin_type == .Float {
							seq := _vg_ensure_f32_seq_bb(g, bb, vdecl.name)
							if seq != nil && in_val.slice_len >= 0 {
								_vg_sync_f32_seq_bb(bb, vdecl.name, (^f32)(in_val.ref_ptr), in_val.slice_len)
								if ent_bb := visual_script_get_entity_bb(tH); ent_bb != nil && ent_bb != bb {
									_vg_sync_f32_seq_bb(ent_bb, vdecl.name, (^f32)(in_val.ref_ptr), in_val.slice_len)
								}
							}
						} else {
							esz, eal := vg_scalar_type_size(g, vdecl.pin_type, vdecl.custom_type_name)
							_ = _vg_ensure_seq_bb(g, bb, vdecl.name, esz, eal)
							if in_val.slice_len >= 0 {
								_vg_sync_raw_seq_bb(bb, vdecl.name, in_val.ref_ptr, i32(esz), i32(eal), in_val.slice_len)
								if ent_bb := visual_script_get_entity_bb(tH); ent_bb != nil && ent_bb != bb {
									_vg_sync_raw_seq_bb(ent_bb, vdecl.name, in_val.ref_ptr, i32(esz), i32(eal), in_val.slice_len)
								}
							}
						}
					} else if vdecl.is_array || vdecl.pin_type == .Struct_Val {
						_, blob, bok := _vg_get_var_blob(g, bb, vdecl.name)
						if bok && len(blob) > 0 {
							if vdecl.is_array {
								if in_val.ref_ptr != nil || in_val.slice_len == 0 {
									elem_sz, _ := vg_scalar_type_size(g, vdecl.pin_type, vdecl.custom_type_name)
									elem_sz = max(elem_sz, 1)
									cap_n := vdecl.array_count > 0 ? vdecl.array_count : 8
									data_bytes := v_ck == .Bounded_Array ? min(cap_n * elem_sz, len(blob)) : len(blob)
									in_sz := in_val.byte_size > 0 ? int(in_val.byte_size) : int(max(in_val.slice_len, 0)) * elem_sz
									nc := in_val.ref_ptr != nil ? min(data_bytes, max(in_sz, 0)) : 0
									if nc > 0 && in_val.ref_ptr != rawptr(&blob[0]) {
										runtime.mem_copy(&blob[0], in_val.ref_ptr, nc)
									}
									if nc < data_bytes {
										mem.zero(&blob[nc], data_bytes - nc)
									}
									if v_ck == .Bounded_Array {
										coff := vg_bounded_array_count_offset(g, vdecl)
										clamped_cnt := i32(clamp(int(in_val.slice_len), 0, cap_n))
										if in_val.slice_len <= 0 && in_val.byte_size > 0 {
											clamped_cnt = i32(clamp(nc / elem_sz, 0, cap_n))
										}
										if coff >= 0 && coff + 4 <= len(blob) {
											(cast(^i32)&blob[coff])^ = clamped_cnt
										}
										bb.slots[vi].slice_len = clamped_cnt
									} else {
										bb.slots[vi].slice_len = in_val.slice_len
									}
									bb.slots[vi].ref_ptr   = &blob[0]
									bb.slots[vi].byte_size = u32(len(blob))
								}
							} else if vdecl.pin_type == .Struct_Val {
								in_sz := in_val.ref_ptr != nil ? (in_val.byte_size > 0 ? int(in_val.byte_size) : len(blob)) : int(in_val.val_byte_len)
								nc := min(len(blob), in_sz)
								src := hot.slot_ref_struct_bytes(&in_val)
								if src != nil && nc > 0 {
									runtime.mem_copy(&blob[0], src, nc)
								}
								if nc < len(blob) {
									mem.zero(&blob[nc], len(blob) - nc)
								}
								if len(blob) <= hot.HOT_MAX_STRUCT_BYTES {
									runtime.mem_copy(&bb.slots[vi].val_bytes[0], &blob[0], len(blob))
									bb.slots[vi].val_byte_len = u8(len(blob))
								}
								// Always keep `ref_ptr` anchored to the canonical `var_blobs` backing buffer!
								bb.slots[vi].ref_ptr   = &blob[0]
								bb.slots[vi].byte_size = u32(len(blob))
							}
							if ent_bb := visual_script_get_entity_bb(tH); ent_bb != nil && ent_bb != bb {
								if _, eblob, ebok := _vg_get_var_blob(g, ent_bb, vdecl.name); ebok && len(eblob) == len(blob) {
									runtime.mem_copy(&eblob[0], &blob[0], len(blob))
									ent_bb.slots[vi].ref_ptr   = &eblob[0]
									ent_bb.slots[vi].byte_size = u32(len(eblob))
									ent_bb.slots[vi].slice_len = bb.slots[vi].slice_len
									if !vdecl.is_array && len(eblob) <= hot.HOT_MAX_STRUCT_BYTES {
										runtime.mem_copy(&ent_bb.slots[vi].val_bytes[0], &eblob[0], len(eblob))
										ent_bb.slots[vi].val_byte_len = u8(len(eblob))
									}
								}
							}
						}
					} else if vdecl.pin_type == .String || vdecl.pin_type == .Asset {
						bb.slots[vi].pin_type = vdecl.pin_type
						s_in := hot.slot_read_string(&in_val)
						_bb_write_string_slot(bb, vi, s_in)
						if ent_bb := visual_script_get_entity_bb(tH); ent_bb != nil && ent_bb != bb {
							ent_bb.slots[vi].pin_type = vdecl.pin_type
							_bb_write_string_slot(ent_bb, vi, s_in)
						}
					} else {
						bb.slots[vi].pin_type = vdecl.pin_type
						w_bytes := (vdecl.pin_type == .Enum_U8 || vdecl.pin_type == .BitSet_U8) ? 8 : 0
						_slot_write_to_ptr(_bb_slot_value_ptr(bb, vi, vdecl.pin_type), vdecl.pin_type, &in_val, w_bytes, bb)
						if ent_bb := visual_script_get_entity_bb(tH); ent_bb != nil && ent_bb != bb {
							ent_bb.slots[vi].pin_type = vdecl.pin_type
							_slot_write_to_ptr(_bb_slot_value_ptr(ent_bb, vi, vdecl.pin_type), vdecl.pin_type, &in_val, w_bytes, ent_bb)
						}
					}
					_bb_set_live_pin(bb, cur_uid, 1, bb.slots[vi])
				}

			case .Set_Transform_Pos:
				if w != nil {
					if t := pool_get(&w.transforms, Handle(tH)); t != nil {
						in_pos := _eval_node_input(g, bb, tH, raw_dt, n, 1, 0)
						t.position = hot.slot_read_vec3(&in_pos)
					}
				}

			case .Branch_If:
				cond_s := _eval_node_input(g, bb, tH, raw_dt, n, 1, 0)
				next_exec_pin = hot.slot_read_bool(&cond_s) ? 0 : 1

			case .Sequence:
				for out_pi in 0 ..< len(n.outputs) {
					if branch_uid := _find_exec_target(g, cur_uid, out_pi); branch_uid != 0 {
						_eval_exec_chain_from_uid(g, bb, tH, raw_dt, branch_uid, call_depth + 1)
						if bb.loop_break_requested || bb.loop_continue_requested || bb.custom_returned do break
					}
				}
				cur_uid = 0
				continue

			case .Break_Loop:
				bb.loop_break_requested = true
				cur_uid = 0
				continue

			case .Continue_Loop:
				bb.loop_continue_requested = true
				cur_uid = 0
				continue

			case .Defer_Exec:
				if du := _find_exec_target(g, cur_uid, 1); du != 0 {
					append(&deferred_uids, du)
				}
				next_exec_pin = 0

			case .Switch_Value:
				sel_s := _eval_node_input(g, bb, tH, raw_dt, n, 1, 0)
				def_pin := max(len(n.outputs) - 1, 0)
				if ed := vg_find_enum_decl(g, n.target_var_or_type); ed != nil {
					ev_i64 := hot.slot_read_i64(&sel_s)
					matched := def_pin
					if len(ed.variant_values) > 0 {
						for vi in 0 ..< len(ed.variants) {
							if vg_enum_variant_value(ed^, vi) == ev_i64 {
								matched = vi
								break
							}
						}
					} else if ev_i64 >= 0 && ev_i64 < i64(len(ed.variants)) {
						matched = int(ev_i64)
					}
					next_exec_pin = matched
				} else {
					iv := int(hot.slot_read_int(&sel_s))
					next_exec_pin = (iv >= 0 && iv < def_pin) ? iv : def_pin
				}

			case .BitSet_Op:
				mode := VG_BitSet_Op_Mode(clamp(n.sub_op, 0, int(VG_BitSet_Op_Mode.Is_Empty)))
				if mode != .Has_Flag && mode != .Is_Empty {
					s_in := _eval_node_input(g, bb, tH, raw_dt, n, 1, 0)
					s_fl := _eval_node_input(g, bb, tH, raw_dt, n, 2, 0)
					mask := hot.slot_read_u64(&s_in)
					bs_en := len(n.inputs) > 1 ? n.inputs[1].custom_type_name : ""
					if bs_en == "" do bs_en = n.target_var_or_type
					if bs_en == "" && len(n.inputs) > 2 do bs_en = n.inputs[2].custom_type_name
					if bit_idx, ok_b := vg_bitset_enum_bit_index(g, bs_en, hot.slot_read_i64(&s_fl)); ok_b {
						bit := u64(1) << bit_idx
						switch mode {
						case .Set_Flag:    mask |= bit
						case .Clear_Flag:  mask &~= bit
						case .Toggle_Flag: mask ~= bit
						case .Has_Flag, .Is_Empty:
						}
					}
					_bb_set_live_pin(bb, cur_uid, 1, {pin_type = .BitSet_U8, val_u64 = mask})
				}

			case .Array_Op:
				mode := VG_Array_Op_Mode(clamp(n.sub_op, 0, int(VG_Array_Op_Mode.Sub_Slice)))
				vi := vg_find_var_index(g, n.target_var_or_type)
				v_ck := (vi >= 0) ? vg_resolve_container_kind(g.variables[vi]) : .Single
				// Evaluate all input pins BEFORE acquiring map-bucket pointers (`_vg_ensure_*_seq_bb`)
				// so evaluating an input that lazily inserts into `bb.var_*_seqs` can never rehash and dangle `seq`!
				in1_s, in2_s: hot.Hot_Slot
				switch mode {
				case .Set_Elem:
					in1_s = _eval_node_input(g, bb, tH, raw_dt, n, 1, 0)
					in2_s = _eval_node_input(g, bb, tH, raw_dt, n, 2, 0)
				case .Append, .Swap_Remove:
					in1_s = _eval_node_input(g, bb, tH, raw_dt, n, 1, 0)
				case .Pop, .Clear, .Get_Copy, .Get_Ref, .Len, .Sub_Slice:
				}
				if vi >= 0 && g.variables[vi].pin_type == .Float && (v_ck == .Slice || v_ck == .Dynamic_Array) {
					seq := _vg_ensure_f32_seq_bb(g, bb, n.target_var_or_type)
					if seq != nil {
						switch mode {
						case .Set_Elem:
							idx := int(hot.slot_read_int(&in1_s))
							if idx >= 0 && idx < len(seq^) {
								seq^[idx] = hot.slot_read_f32(&in2_s)
							}
						case .Append:
							append(seq, hot.slot_read_f32(&in1_s))
							_bb_set_live_pin(bb, cur_uid, 1, {pin_type = .Bool, val_bool = true})
						case .Pop:
							if len(seq^) > 0 {
								val := seq^[len(seq^) - 1]
								resize(seq, len(seq^) - 1)
								_bb_set_live_pin(bb, cur_uid, 1, {pin_type = .Float, val_f32 = val})
								_bb_set_live_pin(bb, cur_uid, 2, {pin_type = .Bool, val_bool = true})
							} else {
								_bb_set_live_pin(bb, cur_uid, 1, {pin_type = .Float})
								_bb_set_live_pin(bb, cur_uid, 2, {pin_type = .Bool, val_bool = false})
							}
						case .Clear:
							clear(seq)
						case .Swap_Remove:
							idx := int(hot.slot_read_int(&in1_s))
							if idx >= 0 && idx < len(seq^) {
								unordered_remove(seq, idx)
							}
						case .Get_Copy, .Get_Ref, .Len, .Sub_Slice:
						}
					}
				} else if vi >= 0 && (v_ck == .Slice || v_ck == .Dynamic_Array) {
					vd := g.variables[vi]
					esz, eal := vg_scalar_type_size(g, vd.pin_type, vd.custom_type_name)
					seq_e := _vg_ensure_seq_bb(g, bb, n.target_var_or_type, esz, eal)
					if seq_e != nil {
						switch mode {
						case .Set_Elem:
							idx := int(hot.slot_read_int(&in1_s))
							if eptr := _vg_raw_seq_elem_ptr(seq_e, idx); eptr != nil {
								_slot_write_to_ptr(eptr, vd.pin_type, &in2_s, seq_e.elem_size, bb)
							}
						case .Append:
							esz_a := max(seq_e.elem_size, 1)
							tmp_el: [hot.HOT_MAX_STRUCT_BYTES]u8
							tmp_ptr: rawptr = &tmp_el[0]
							if esz_a > hot.HOT_MAX_STRUCT_BYTES {
								tmp_buf := make([]u8, esz_a, context.temp_allocator)
								tmp_ptr = raw_data(tmp_buf)
							}
							_slot_write_to_ptr(tmp_ptr, vd.pin_type, &in1_s, esz_a, bb)
							ok_app := _vg_raw_seq_append(seq_e, tmp_ptr)
							_bb_set_live_pin(bb, cur_uid, 1, {pin_type = .Bool, val_bool = ok_app})
						case .Pop:
							if seq_e.length > 0 {
								seq_e.length -= 1
								eptr := rawptr(uintptr(seq_e.data) + uintptr(seq_e.length * max(seq_e.elem_size, 1)))
								is_es := vd.pin_type == .Enum_U8 && vg_enum_is_signed(g, vd.custom_type_name)
								out_v := _slot_read_from_ptr(eptr, vd.pin_type, false, seq_e.elem_size, bb, is_es)
								_bb_set_live_pin(bb, cur_uid, 1, out_v)
								_bb_set_live_pin(bb, cur_uid, 2, {pin_type = .Bool, val_bool = true})
							} else {
								_bb_set_live_pin(bb, cur_uid, 1, {pin_type = vd.pin_type})
								_bb_set_live_pin(bb, cur_uid, 2, {pin_type = .Bool, val_bool = false})
							}
						case .Clear:
							seq_e.length = 0
						case .Swap_Remove:
							idx := int(hot.slot_read_int(&in1_s))
							if idx >= 0 && idx < seq_e.length {
								last := seq_e.length - 1
								if idx != last {
									dst_p := _vg_raw_seq_elem_ptr(seq_e, idx)
									src_p := _vg_raw_seq_elem_ptr(seq_e, last)
									if dst_p != nil && src_p != nil {
										mem.copy(dst_p, src_p, max(seq_e.elem_size, 1))
									}
								}
								seq_e.length -= 1
							}
						case .Get_Copy, .Get_Ref, .Len, .Sub_Slice:
						}
					}
				} else if v, blob, bok := _vg_get_var_blob(g, bb, n.target_var_or_type); bok && len(blob) > 0 {
					cap_len := v.array_count > 0 ? v.array_count : 8
					elem_sz, _ := vg_scalar_type_size(g, v.pin_type, v.custom_type_name)
					elem_sz = max(elem_sz, 1)
					is_bounded := vg_resolve_container_kind(v) == .Bounded_Array
					coff := is_bounded ? vg_bounded_array_count_offset(g, v) : 0
					cur_len := cap_len
					if is_bounded && coff + 4 <= len(blob) {
						cur_len = clamp(int((cast(^i32)&blob[coff])^), 0, cap_len)
					}
					switch mode {
					case .Set_Elem:
						idx := int(hot.slot_read_int(&in1_s))
						if idx >= 0 && idx < cur_len {
							_slot_write_to_ptr(&blob[idx * elem_sz], v.pin_type, &in2_s, elem_sz, bb)
						}
					case .Append:
						ok := false
						if is_bounded && coff + 4 <= len(blob) && cur_len < cap_len {
							_slot_write_to_ptr(&blob[cur_len * elem_sz], v.pin_type, &in1_s, elem_sz, bb)
							(cast(^i32)&blob[coff])^ = i32(cur_len + 1)
							ok = true
						}
						_bb_set_live_pin(bb, cur_uid, 1, {pin_type = .Bool, val_bool = ok})
					case .Pop:
						out_v := hot.Hot_Slot{pin_type = v.pin_type}
						ok := false
						if is_bounded && coff + 4 <= len(blob) && cur_len > 0 {
							new_len := cur_len - 1
							is_es := v.pin_type == .Enum_U8 && vg_enum_is_signed(g, v.custom_type_name)
							out_v = _slot_read_from_ptr(&blob[new_len * elem_sz], v.pin_type, false, elem_sz, bb, is_es)
							(cast(^i32)&blob[coff])^ = i32(new_len)
							ok = true
						}
						_bb_set_live_pin(bb, cur_uid, 1, out_v)
						_bb_set_live_pin(bb, cur_uid, 2, {pin_type = .Bool, val_bool = ok})
					case .Clear:
						if is_bounded && coff + 4 <= len(blob) {
							(cast(^i32)&blob[coff])^ = 0
						} else {
							runtime.mem_zero(&blob[0], len(blob))
						}
					case .Swap_Remove:
						idx := int(hot.slot_read_int(&in1_s))
						if is_bounded && coff + 4 <= len(blob) && idx >= 0 && idx < cur_len {
							last := cur_len - 1
							if idx != last {
								runtime.mem_copy(&blob[idx * elem_sz], &blob[last * elem_sz], elem_sz)
							}
							(cast(^i32)&blob[coff])^ = i32(last)
						}
					case .Get_Copy, .Get_Ref, .Len, .Sub_Slice:
					}
				}

			case .Or_Branch:
				val_s := _eval_node_input(g, bb, tH, raw_dt, n, 1, 0)
				ok_s  := _eval_node_input(g, bb, tH, raw_dt, n, 2, 0)
				_bb_set_live_pin(bb, cur_uid, 2, val_s)
				next_exec_pin = hot.slot_read_bool(&ok_s) ? 0 : 1

			case .Reroute_Knot:
				next_exec_pin = 0

			case .For_Loop:
				body_uid := _find_exec_target(g, cur_uid, 0)
				loop_slot := -1
				for &li, idx in bb.loop_indices {
					if !li.active || li.node_uid == cur_uid {
						li.node_uid = cur_uid
						li.active   = true
						li.elem_ptr = nil
						loop_slot   = idx
						break
					}
				}
				iters := 0
				switch n.for_mode {
				case .Range_Inclusive, .Range_Half_Open:
					first_s := _eval_node_input(g, bb, tH, raw_dt, n, 1, 0)
					last_s  := _eval_node_input(g, bb, tH, raw_dt, n, 2, 0)
					first_i := i64(hot.slot_read_int(&first_s))
					raw_end := i64(hot.slot_read_int(&last_s))
					last_inc := n.for_mode == .Range_Half_Open ? (raw_end - 1) : raw_end
					if last_inc >= first_i {
						idx := n.loop_reverse ? last_inc : first_i
						step: i64 = n.loop_reverse ? -1 : 1
						for (n.loop_reverse ? (idx >= first_i) : (idx <= last_inc)) {
							iters += 1
							if iters > VG_MAX_LOOP_ITERATIONS {
								visual_script_report_loop_fuse(tH, u32(cur_uid))
								break
							}
							if loop_slot >= 0 do bb.loop_indices[loop_slot].cur_idx = i32(idx)
							if body_uid != 0 {
								bb.loop_continue_requested = false
								_eval_exec_chain_from_uid(g, bb, tH, raw_dt, body_uid, call_depth + 1)
								if bb.custom_returned do break
								if bb.loop_break_requested {
									bb.loop_break_requested = false
									break
								}
								bb.loop_continue_requested = false
							}
							idx += step
						}
					}
				case .For_In_Value, .For_In_Ref:
					vi_for := vg_find_var_index(g, n.target_var_or_type)
					for_ck := (vi_for >= 0) ? vg_resolve_container_kind(g.variables[vi_for]) : .Single
					if vi_for >= 0 && g.variables[vi_for].pin_type == .Float && (for_ck == .Slice || for_ck == .Dynamic_Array) {
						seq := _vg_ensure_f32_seq_bb(g, bb, n.target_var_or_type)
						if seq != nil && len(seq^) > 0 {
							if loop_slot >= 0 do bb.loop_indices[loop_slot].elem_pin_type = .Float
							cnt := len(seq^)
							idx := n.loop_reverse ? (cnt - 1) : 0
							for idx >= 0 && idx < cnt {
								iters += 1
								if iters > VG_MAX_LOOP_ITERATIONS {
									visual_script_report_loop_fuse(tH, u32(cur_uid))
									break
								}
								seq = _vg_ensure_f32_seq_bb(g, bb, n.target_var_or_type)
								if seq == nil || idx < 0 || idx >= len(seq^) do break
								if loop_slot >= 0 {
									bb.loop_indices[loop_slot].cur_idx  = i32(idx)
									bb.loop_indices[loop_slot].elem_ptr = rawptr(&seq^[idx])
								}
								if body_uid != 0 {
									bb.loop_continue_requested = false
									_eval_exec_chain_from_uid(g, bb, tH, raw_dt, body_uid, call_depth + 1)
									if bb.custom_returned do break
									if bb.loop_break_requested {
										bb.loop_break_requested = false
										break
									}
									bb.loop_continue_requested = false
								}
								seq = _vg_ensure_f32_seq_bb(g, bb, n.target_var_or_type)
								if seq == nil do break
								cnt = len(seq^)
								idx = n.loop_reverse ? min(idx - 1, cnt - 1) : (idx + 1)
							}
						}
					} else if vi_for >= 0 && (for_ck == .Slice || for_ck == .Dynamic_Array) {
						vd := g.variables[vi_for]
						esz, eal := vg_scalar_type_size(g, vd.pin_type, vd.custom_type_name)
						seq_e := _vg_ensure_seq_bb(g, bb, n.target_var_or_type, esz, eal)
						if seq_e != nil && seq_e.length > 0 {
							if loop_slot >= 0 do bb.loop_indices[loop_slot].elem_pin_type = vd.pin_type
							cnt := seq_e.length
							idx := n.loop_reverse ? (cnt - 1) : 0
							for idx >= 0 && idx < cnt {
								iters += 1
								if iters > VG_MAX_LOOP_ITERATIONS {
									visual_script_report_loop_fuse(tH, u32(cur_uid))
									break
								}
								seq_e = _vg_ensure_seq_bb(g, bb, n.target_var_or_type, esz, eal)
								if seq_e == nil || idx < 0 || idx >= seq_e.length do break
								if loop_slot >= 0 {
									bb.loop_indices[loop_slot].cur_idx  = i32(idx)
									bb.loop_indices[loop_slot].elem_ptr = _vg_raw_seq_elem_ptr(seq_e, idx)
								}
								if body_uid != 0 {
									bb.loop_continue_requested = false
									_eval_exec_chain_from_uid(g, bb, tH, raw_dt, body_uid, call_depth + 1)
									if bb.custom_returned do break
									if bb.loop_break_requested {
										bb.loop_break_requested = false
										break
									}
									bb.loop_continue_requested = false
								}
								seq_e = _vg_ensure_seq_bb(g, bb, n.target_var_or_type, esz, eal)
								if seq_e == nil do break
								cnt = seq_e.length
								idx = n.loop_reverse ? min(idx - 1, cnt - 1) : (idx + 1)
							}
						}
					} else if v, blob, bok := _vg_get_var_blob(g, bb, n.target_var_or_type); bok && len(blob) > 0 {
						cap_len := v.array_count > 0 ? v.array_count : 8
						cnt := cap_len
						if vg_resolve_container_kind(v) == .Bounded_Array {
							coff := vg_bounded_array_count_offset(g, v)
							if coff + 4 <= len(blob) do cnt = clamp(int((cast(^i32)&blob[coff])^), 0, cap_len)
						}
						elem_sz, _ := vg_scalar_type_size(g, v.pin_type, v.custom_type_name)
						elem_sz = max(elem_sz, 1)
						if loop_slot >= 0 do bb.loop_indices[loop_slot].elem_pin_type = v.pin_type
						if cnt > 0 {
							idx := n.loop_reverse ? (cnt - 1) : 0
							for idx >= 0 && idx < cnt {
								iters += 1
								if iters > VG_MAX_LOOP_ITERATIONS {
									visual_script_report_loop_fuse(tH, u32(cur_uid))
									break
								}
								if loop_slot >= 0 {
									bb.loop_indices[loop_slot].cur_idx  = i32(idx)
									bb.loop_indices[loop_slot].elem_ptr = rawptr(&blob[idx * elem_sz])
								}
								if body_uid != 0 {
									bb.loop_continue_requested = false
									_eval_exec_chain_from_uid(g, bb, tH, raw_dt, body_uid, call_depth + 1)
									if bb.custom_returned do break
									if bb.loop_break_requested {
										bb.loop_break_requested = false
										break
									}
									bb.loop_continue_requested = false
								}
								if vg_resolve_container_kind(v) == .Bounded_Array {
									coff := vg_bounded_array_count_offset(g, v)
									if coff + 4 <= len(blob) do cnt = clamp(int((cast(^i32)&blob[coff])^), 0, cap_len)
								}
								idx = n.loop_reverse ? min(idx - 1, cnt - 1) : (idx + 1)
							}
						}
					}
				case .Condition:
					for {
						cond_s := _eval_node_input(g, bb, tH, raw_dt, n, 1, 0)
						if !hot.slot_read_bool(&cond_s) do break
						iters += 1
						if iters > VG_MAX_LOOP_ITERATIONS {
							visual_script_report_loop_fuse(tH, u32(cur_uid))
							break
						}
						if loop_slot >= 0 do bb.loop_indices[loop_slot].cur_idx = i32(iters - 1)
						if body_uid != 0 {
							bb.loop_continue_requested = false
							_eval_exec_chain_from_uid(g, bb, tH, raw_dt, body_uid, call_depth + 1)
							if bb.custom_returned do break
							if bb.loop_break_requested {
								bb.loop_break_requested = false
								break
							}
							bb.loop_continue_requested = false
						}
					}
				}
				if loop_slot >= 0 {
					bb.loop_indices[loop_slot].active   = false
					bb.loop_indices[loop_slot].elem_ptr = nil
				}
				if bb.custom_returned {
					cur_uid = 0
					continue
				}
				next_exec_pin = 2

			case .Delay_Timer:
				dur_s := _eval_node_input(g, bb, tH, raw_dt, n, 1, 0)
				rst_s := _eval_node_input(g, bb, tH, raw_dt, n, 2, 0)
				dur   := hot.slot_read_f32(&dur_s)
				ready, rem := visual_script_timer_step_runtime(tH, u32(cur_uid), dur, obj_dt, hot.slot_read_bool(&rst_s), false)
				if !ready && n.hot_proc_target != "" {
					visual_script_timer_arm_async_runtime(tH, u32(cur_uid), n.hot_proc_target)
				} else if ready && n.hot_proc_target != "" && _find_exec_target(g, cur_uid, 1) == 0 {
					_dispatch_bound_target(tH, n.hot_proc_target, hot_proc_slot_index(n.hot_proc_target, true), 0, dur, {}, true)
				}
				_bb_set_live_pin(bb, cur_uid, 2, {pin_type = .Float, val_f32 = max(dur - rem, f32(0.0))})
				next_exec_pin = ready ? 1 : 0

			case .Cooldown_Gate:
				dur_s := _eval_node_input(g, bb, tH, raw_dt, n, 1, 0)
				rst_s := _eval_node_input(g, bb, tH, raw_dt, n, 2, 0)
				dur   := hot.slot_read_f32(&dur_s)
				ready, rem := visual_script_timer_step_runtime(tH, u32(cur_uid), dur, obj_dt, hot.slot_read_bool(&rst_s), true)
				_bb_set_live_pin(bb, cur_uid, 2, {pin_type = .Float, val_f32 = rem})
				next_exec_pin = ready ? 0 : 1

			case .Spawn_Prefab:
				pf_s  := _eval_node_input(g, bb, tH, raw_dt, n, 1, 0)
				pos_s := _eval_node_input(g, bb, tH, raw_dt, n, 2, 0)
				rot_s := _eval_node_input(g, bb, tH, raw_dt, n, 3, 0)
				sp_h := visual_script_spawn_prefab_runtime(hot.slot_read_string(&pf_s), hot.slot_read_vec3(&pos_s), hot.slot_read_quat(&rot_s))
				_bb_set_live_pin(bb, cur_uid, 1, {pin_type = .Entity, val_ent = transform_to_hot_entity(sp_h)})
				_bb_set_live_pin(bb, cur_uid, 2, {pin_type = .Bool, val_bool = (sp_h != {})})

			case .Destroy_Entity:
				tgt_s := _eval_node_input(g, bb, tH, raw_dt, n, 1, 0)
				te    := hot.slot_read_entity(&tgt_s)
				tgt_h := te.generation != 0 ? hot_entity_to_transform(te) : tH
				visual_script_destroy_entity_runtime(tgt_h)

			case .Physics_Raycast:
				org_s := _eval_node_input(g, bb, tH, raw_dt, n, 1, 0)
				dir_s := _eval_node_input(g, bb, tH, raw_dt, n, 2, 0)
				dst_s := _eval_node_input(g, bb, tH, raw_dt, n, 3, 0)
				msk_s := _eval_node_input(g, bb, tH, raw_dt, n, 4, 0)
				rh := visual_script_physics_raycast_runtime(tH, hot.slot_read_vec3(&org_s), hot.slot_read_vec3(&dir_s), hot.slot_read_f32(&dst_s), hot.slot_read_u32(&msk_s))
				_bb_set_live_pin(bb, cur_uid, 1, {pin_type = .Bool,   val_bool = rh.hit})
				_bb_set_live_pin(bb, cur_uid, 2, {pin_type = .Vec3,   val_vec3 = rh.position})
				_bb_set_live_pin(bb, cur_uid, 3, {pin_type = .Vec3,   val_vec3 = rh.normal})
				_bb_set_live_pin(bb, cur_uid, 4, {pin_type = .Float,  val_f32  = rh.distance})
				_bb_set_live_pin(bb, cur_uid, 5, {pin_type = .Entity, val_ent  = rh.entity})

			case .Physics_Overlap_Sphere:
				ctr_s := _eval_node_input(g, bb, tH, raw_dt, n, 1, 0)
				rad_s := _eval_node_input(g, bb, tH, raw_dt, n, 2, 0)
				msk_s := _eval_node_input(g, bb, tH, raw_dt, n, 3, 0)
				cnt, closest := visual_script_physics_overlap_sphere_runtime(tH, hot.slot_read_vec3(&ctr_s), hot.slot_read_f32(&rad_s), hot.slot_read_u32(&msk_s))
				_bb_set_live_pin(bb, cur_uid, 1, {pin_type = .Int,    val_int = cnt})
				_bb_set_live_pin(bb, cur_uid, 2, {pin_type = .Entity, val_ent = transform_to_hot_entity(closest)})

			case .Physics_Add_Impulse:
				tgt_s := _eval_node_input(g, bb, tH, raw_dt, n, 1, 0)
				imp_s := _eval_node_input(g, bb, tH, raw_dt, n, 2, 0)
				vc_s  := _eval_node_input(g, bb, tH, raw_dt, n, 3, 0)
				te    := hot.slot_read_entity(&tgt_s)
				tgt_h := te.generation != 0 ? hot_entity_to_transform(te) : tH
				visual_script_physics_add_impulse_runtime(tgt_h, hot.slot_read_vec3(&imp_s), hot.slot_read_bool(&vc_s))

			case .Set_Transform_Euler:
				tgt_s   := _eval_node_input(g, bb, tH, raw_dt, n, 1, 0)
				pitch_s := _eval_node_input(g, bb, tH, raw_dt, n, 2, 0)
				yaw_s   := _eval_node_input(g, bb, tH, raw_dt, n, 3, 0)
				roll_s  := _eval_node_input(g, bb, tH, raw_dt, n, 4, 0)
				te      := hot.slot_read_entity(&tgt_s)
				tgt_h   := te.generation != 0 ? hot_entity_to_transform(te) : tH
				if w != nil {
					if t := pool_get(&w.transforms, Handle(tgt_h)); t != nil {
						t.rotation = quat_from_euler_xyz(hot.slot_read_f32(&pitch_s), hot.slot_read_f32(&yaw_s), hot.slot_read_f32(&roll_s))
					}
				}

			case .CSG_Brush_Stamp:
				pos_s := _eval_node_input(g, bb, tH, raw_dt, n, 1, 0)
				rad_s := _eval_node_input(g, bb, tH, raw_dt, n, 2, 0)
				imp_s := _eval_node_input(g, bb, tH, raw_dt, n, 3, 0)
				aff   := visual_script_csg_stamp_runtime(hot.slot_read_vec3(&pos_s), hot.slot_read_f32(&rad_s), hot.slot_read_f32(&imp_s), "")
				_bb_set_live_pin(bb, cur_uid, 1, {pin_type = .Int, val_int = aff})

			case .CSG_Bend_Beam:
				pos_s := _eval_node_input(g, bb, tH, raw_dt, n, 1, 0)
				dir_s := _eval_node_input(g, bb, tH, raw_dt, n, 2, 0)
				ax_s  := _eval_node_input(g, bb, tH, raw_dt, n, 3, 0)
				rad_s := _eval_node_input(g, bb, tH, raw_dt, n, 4, 0)
				ang_s := _eval_node_input(g, bb, tH, raw_dt, n, 5, 0)
				frc_s := _eval_node_input(g, bb, tH, raw_dt, n, 6, 0)
				aff, frac := visual_script_csg_bend_runtime(
					hot.slot_read_vec3(&pos_s),
					hot.slot_read_vec3(&dir_s),
					hot.slot_read_vec3(&ax_s),
					hot.slot_read_f32(&rad_s),
					hot.slot_read_f32(&ang_s),
					hot.slot_read_f32(&frc_s),
				)
				_bb_set_live_pin(bb, cur_uid, 1, {pin_type = .Int, val_int = aff})
				_bb_set_live_pin(bb, cur_uid, 2, {pin_type = .Bool, val_bool = frac})

			case .CSG_Dent_Stamp:
				pos_s := _eval_node_input(g, bb, tH, raw_dt, n, 1, 0)
				nrm_s := _eval_node_input(g, bb, tH, raw_dt, n, 2, 0)
				rad_s := _eval_node_input(g, bb, tH, raw_dt, n, 3, 0)
				dep_s := _eval_node_input(g, bb, tH, raw_dt, n, 4, 0)
				aff := visual_script_csg_dent_runtime(hot.slot_read_vec3(&pos_s), hot.slot_read_vec3(&nrm_s), hot.slot_read_f32(&rad_s), hot.slot_read_f32(&dep_s))
				_bb_set_live_pin(bb, cur_uid, 1, {pin_type = .Int, val_int = aff})

			case .CSG_Slice_Plane:
				pos_s := _eval_node_input(g, bb, tH, raw_dt, n, 1, 0)
				nrm_s := _eval_node_input(g, bb, tH, raw_dt, n, 2, 0)
				gap_s := _eval_node_input(g, bb, tH, raw_dt, n, 3, 0)
				cnt := visual_script_csg_slice_runtime(hot.slot_read_vec3(&pos_s), hot.slot_read_vec3(&nrm_s), hot.slot_read_f32(&gap_s), "")
				_bb_set_live_pin(bb, cur_uid, 1, {pin_type = .Int, val_int = cnt})

			case .CSG_Paint_Damage_Mat:
				tgt_s := _eval_node_input(g, bb, tH, raw_dt, n, 1, 0)
				mat_s := _eval_node_input(g, bb, tH, raw_dt, n, 2, 0)
				thr_s := _eval_node_input(g, bb, tH, raw_dt, n, 3, 0)
				te    := hot.slot_read_entity(&tgt_s)
				tgt_h := te.generation != 0 ? hot_entity_to_transform(te) : tH
				app := visual_script_csg_paint_damage_mat_runtime(tgt_h, hot.slot_read_string(&mat_s), hot.slot_read_f32(&thr_s))
				_bb_set_live_pin(bb, cur_uid, 1, {pin_type = .Bool, val_bool = app})

			case .Get_Component:
				tgt_s := _eval_node_input(g, bb, tH, raw_dt, n, 1, 0)
				te    := hot.slot_read_entity(&tgt_s)
				tgt_h := te.generation != 0 ? hot_entity_to_transform(te) : tH
				cname := n.target_var_or_type != "" ? n.target_var_or_type : "Light"
				comp_ptr, comp_sz := get_component_by_name_raw(tgt_h, cname)
				_bb_set_live_pin(bb, cur_uid, 1, {
					pin_type  = .Raw_Ptr,
					val_ptr   = comp_ptr,
					byte_size = comp_sz,
					type_tag  = hot.type_tag_hash(cname),
				})
				_bb_set_live_pin(bb, cur_uid, 2, {pin_type = .Bool, val_bool = comp_ptr != nil})

			case .Print_String:
				txt_s := _eval_node_input(g, bb, tH, raw_dt, n, 1, 0)
				scr_s := _eval_node_input(g, bb, tH, raw_dt, n, 2, 0)
				log_s := _eval_node_input(g, bb, tH, raw_dt, n, 3, 0)
				dur_s := _eval_node_input(g, bb, tH, raw_dt, n, 4, 0)
				col_s := _eval_node_input(g, bb, tH, raw_dt, n, 5, 0)
				msg_txt := hot.slot_read_string(&txt_s)
				to_scr  := hot.slot_read_bool(&scr_s)
				to_log  := hot.slot_read_bool(&log_s)
				dur     := hot.slot_read_f32(&dur_s)
				col_v3  := col_s.pin_type == .Vec4 ? [3]f32{col_s.val_vec4.x, col_s.val_vec4.y, col_s.val_vec4.z} : hot.slot_read_vec3(&col_s)
				col     := vg_vec3_to_rgb_u8(col_v3)
				if to_scr || to_log {
					print_screen(msg_txt, to_scr ? dur : 0, col, 0, to_log)
				}

			case .Print_String_3D:
				txt_s := _eval_node_input(g, bb, tH, raw_dt, n, 1, 0)
				pos_s := _eval_node_input(g, bb, tH, raw_dt, n, 2, 0)
				scr_s := _eval_node_input(g, bb, tH, raw_dt, n, 3, 0)
				log_s := _eval_node_input(g, bb, tH, raw_dt, n, 4, 0)
				dur_s := _eval_node_input(g, bb, tH, raw_dt, n, 5, 0)
				col_s := _eval_node_input(g, bb, tH, raw_dt, n, 6, 0)
				fscale: f32 = 1.0
				if len(n.inputs) > 7 {
					fsc_s := _eval_node_input(g, bb, tH, raw_dt, n, 7, 0)
					fscale = hot.slot_read_f32(&fsc_s)
				}
				msg_txt := hot.slot_read_string(&txt_s)
				wpos    := hot.slot_read_vec3(&pos_s)
				to_scr  := hot.slot_read_bool(&scr_s)
				to_log  := hot.slot_read_bool(&log_s)
				dur     := hot.slot_read_f32(&dur_s)
				col_v3  := col_s.pin_type == .Vec4 ? [3]f32{col_s.val_vec4.x, col_s.val_vec4.y, col_s.val_vec4.z} : hot.slot_read_vec3(&col_s)
				col     := vg_vec3_to_rgb_u8(col_v3)
				if to_scr || to_log {
					print_world_3d(msg_txt, wpos, to_scr ? dur : 0, col, fscale, 0, to_log)
				}

			case .Set_Time_Scale:
				sc_s := _eval_node_input(g, bb, tH, raw_dt, n, 1, 0)
				sc   := hot.slot_read_f32(&sc_s)
				if n.per_object_ts {
					transform_set_custom_time_scale(tH, sc)
				} else {
					set_time_scale(sc)
				}

			case .Bind_Input_Action:
				tp, tuid := _resolve_delegate_target_on_node(g, bb, tH, raw_dt, n, 1)
				visual_script_bind_action_runtime(tH, n.action_name, n.trigger_edge, int(n.input_priority), n.consume_input, tp, tuid)

			case .Bind_Input_Batch:
				bound_cnt := 0
				// Find wired `Make_Array` feeding pin 1 (`Inputs`)
				for wire in g.wires {
					if wire.to_uid == cur_uid && wire.to_pin == 1 {
						if arr_n := vg_find_node(g, wire.from_uid); arr_n != nil && arr_n.kind == .Make_Array {
							for ip in arr_n.inputs {
								act, tp, ed, prio, smask, pt_flag := vg_parse_input_desc_row(ip.default_str)
								if act == "" do continue
								tuid := 0
								if pn := vg_find_custom_proc_node(g, tp); pn != nil do tuid = pn.uid
								h: hot.Hot_Input_Handle
								if act == "Move" || act == "__Move" {
									h = hot_input_bind_vector(tH, false, tp, int(prio), smask, pt_flag, tuid)
								} else if act == "Look" || act == "__Look" {
									h = hot_input_bind_vector(tH, true, tp, int(prio), smask, pt_flag, tuid)
								} else {
									h = hot_input_bind(tH, act, tp, ed, int(prio), smask, pt_flag, tuid)
								}
								if h != 0 do bound_cnt += 1
							}
						}
						break
					}
				}
				_bb_set_live_pin(bb, cur_uid, 1, {pin_type = .Int, val_int = i32(bound_cnt)})

			case .Unbind_Input_Action:
				visual_script_unbind_action_runtime(tH, n.action_name)

			case .Bind_Input_Vector:
				tp, tuid := _resolve_delegate_target_on_node(g, bb, tH, raw_dt, n, 1)
				visual_script_bind_vector_runtime(tH, n.is_look_vector, int(n.input_priority), n.consume_input, tp, tuid)

			case .Unbind_Input_Vector:
				visual_script_unbind_vector_runtime(tH, n.is_look_vector)

			case .Bind_Debug_Key:
				tp, tuid := _resolve_delegate_target_on_node(g, bb, tH, raw_dt, n, 1)
				visual_script_bind_debug_key_runtime(tH, int(n.debug_key_code), n.trigger_edge, tp, tuid)

			case .Unbind_Debug_Key:
				visual_script_unbind_debug_key_runtime(tH, int(n.debug_key_code))

			case .Unbind_All_Inputs:
				visual_script_unbind_all_for_entity(tH)

			case .Delegate_Bind:
				tp, tuid := _resolve_delegate_target_on_node(g, bb, tH, raw_dt, n, 1)
				visual_script_bind_custom_delegate_runtime(tH, n.delegate_name, tp, tuid)

			case .Delegate_Unbind:
				visual_script_unbind_custom_delegate_runtime(tH, n.delegate_name)

			case .Delegate_Broadcast:
				pay_s := _eval_node_input(g, bb, tH, raw_dt, n, 1, 0)
				visual_script_broadcast_custom_delegate_runtime(tH, n.delegate_name, hot.slot_read_f32(&pay_s))

			case .Proc_Return:
				ri := 0
				for pi in 0 ..< len(n.inputs) {
					if n.inputs[pi].pin_type == .Exec || n.inputs[pi].split_parent_name != "" do continue
					if ri >= hot.HOT_MAX_ARGS do break
					bb.custom_return_vals[ri] = _eval_node_input(g, bb, tH, raw_dt, n, pi, 0)
					ri += 1
				}
				bb.custom_return_count = ri
				bb.custom_returned     = true
				cur_uid = 0
				continue

			case .Call_Blueprint_Proc:
				// Stage arguments & saved frame on `temp_allocator` so deep recursion stays far below OS stack limits!
				staged_args := make([]hot.Hot_Slot, hot.HOT_MAX_ARGS, context.temp_allocator)
				arg_n := 0
				first_float_valid := false
				first_float_val: f32 = 0
				for pi := 0; pi < len(n.inputs) && arg_n < hot.HOT_MAX_ARGS; pi += 1 {
					if n.inputs[pi].pin_type == .Exec || n.inputs[pi].split_parent_name != "" do continue
					staged_args[arg_n] = _eval_node_input(g, bb, tH, raw_dt, n, pi, 0)
					if arg_n == 0 && n.inputs[pi].pin_type == .Float {
						first_float_valid = true
						first_float_val = hot.slot_read_f32(&staged_args[0])
					}
					arg_n += 1
				}
				prev_args := make([]hot.Hot_Slot, hot.HOT_MAX_ARGS, context.temp_allocator)
				prev_rets := make([]hot.Hot_Slot, len(bb.custom_return_vals), context.temp_allocator)
				copy(prev_args, bb.custom_call_args[:])
				copy(prev_rets, bb.custom_return_vals[:])
				prev_cnt     := bb.custom_call_arg_count
				prev_ret_cnt := bb.custom_return_count
				prev_ret_flg := bb.custom_returned
				copy(bb.custom_call_args[:], staged_args)
				bb.custom_call_arg_count = arg_n
				if first_float_valid {
					bb.last_payload_f32 = first_float_val
				}
				bb.custom_return_count   = 0
				bb.custom_returned       = false
				if pn := vg_find_custom_proc_node(g, n.hot_proc_target); pn != nil {
					vg_eval_from_entry_uid(g, bb, tH, raw_dt, pn.uid, call_depth + 1)
				}
				// Expose returned values on `Call_Blueprint_Proc` output pins so downstream wires read them live!
				out_slot := 0
				for op, opi in n.outputs {
					if op.pin_type == .Exec || op.pin_type == .Delegate || op.split_parent_name != "" do continue
					if out_slot < bb.custom_return_count {
						_bb_set_live_pin(bb, n.uid, opi, bb.custom_return_vals[out_slot])
					}
					out_slot += 1
				}
				copy(bb.custom_call_args[:], prev_args)
				copy(bb.custom_return_vals[:], prev_rets)
				bb.custom_call_arg_count = prev_cnt
				bb.custom_return_count   = prev_ret_cnt
				bb.custom_returned       = prev_ret_flg

			case .Anim_IK_Target:
				eff_s := _eval_node_input(g, bb, tH, raw_dt, n, 1, 0)
				wt_s  := _eval_node_input(g, bb, tH, raw_dt, n, 2, 0)
				visual_script_anim_ik_target_runtime(tH, n.action_name != "" ? n.action_name : "Right_Hand", hot.slot_read_vec3(&eff_s), hot.slot_read_f32(&wt_s))

			case .VFX_Emitter_Spawn:
				rate_s  := _eval_node_input(g, bb, tH, raw_dt, n, 1, 0)
				burst_s := _eval_node_input(g, bb, tH, raw_dt, n, 2, 0)
				visual_script_vfx_spawn_runtime(tH, n.action_name, hot.slot_read_f32(&rate_s), hot.slot_read_int(&burst_s))

			case .Audio_Bus_Send:
				vol_s := _eval_node_input(g, bb, tH, raw_dt, n, 1, 0)
				cut_s := _eval_node_input(g, bb, tH, raw_dt, n, 2, 0)
				visual_script_audio_bus_send_runtime(n.action_name != "" ? n.action_name : "Music", hot.slot_read_f32(&vol_s), hot.slot_read_f32(&cut_s))

			case .Audio_Play_Spatial_3D:
				pos_s := _eval_node_input(g, bb, tH, raw_dt, n, 1, 0)
				vol_s := _eval_node_input(g, bb, tH, raw_dt, n, 2, 0)
				pit_s := _eval_node_input(g, bb, tH, raw_dt, n, 3, 0)
				visual_script_audio_play_3d_runtime(tH, n.action_name, hot.slot_read_vec3(&pos_s), hot.slot_read_f32(&vol_s), hot.slot_read_f32(&pit_s))

			case .AI_Find_Path_Move:
				pos_s := _eval_node_input(g, bb, tH, raw_dt, n, 1, 0)
				spd_s := _eval_node_input(g, bb, tH, raw_dt, n, 2, 0)
				_ = visual_script_ai_move_runtime(tH, hot.slot_read_vec3(&pos_s), hot.slot_read_f32(&spd_s))

			case .EQS_Run_Query:
				org_s := _eval_node_input(g, bb, tH, raw_dt, n, 1, 0)
				tgt_s := _eval_node_input(g, bb, tH, raw_dt, n, 2, 0)
				rad_s := _eval_node_input(g, bb, tH, raw_dt, n, 3, 0)
				stp_s := _eval_node_input(g, bb, tH, raw_dt, n, 4, 0)
				tp, tuid := _resolve_delegate_target_on_node(g, bb, tH, raw_dt, n, 5)
				gen, mode, dbg, los_flt, los_inv := vg_eqs_unpack_sub_op(n.sub_op)

				desc := hot.Hot_EQS_Query_Desc{
					owner         = transform_to_hot_entity(tH),
					generator     = gen,
					run_mode      = mode,
					debug_draw    = dbg,
					origin        = hot.slot_read_vec3(&org_s),
					target_pos    = hot.slot_read_vec3(&tgt_s),
					radius        = max(hot.slot_read_f32(&rad_s), f32(1.0)),
					step_size     = max(hot.slot_read_f32(&stp_s), f32(0.5)),
					vertical_span = 4.0,
					vertical_step = max(hot.slot_read_f32(&stp_s), f32(0.5)),
				}
				sc_i := 0
				desc.scorers[sc_i] = {kind = .Distance_To_Target, weight = 1.0}; sc_i += 1
				if gen == .Air3D_Grid || gen == .Air3D_Donut {
					desc.scorers[sc_i] = {kind = .Wall_Clearance_3D, weight = 0.6}; sc_i += 1
				}
				if los_flt {
					desc.scorers[sc_i] = {kind = .Physics_Line_Of_Sight, filter_only = true, invert = los_inv, weight = 1.0}; sc_i += 1
				}
				desc.scorer_count = i32(sc_i)
				if tp != "" {
					desc.on_complete_proc = strings.clone_to_cstring(tp, context.temp_allocator)
				}
				qid := eqs_submit_query(desc, bp_node_uid = tuid)
				_bb_set_live_pin(bb, cur_uid, 1, {pin_type = .Int64, val_i64 = i64(qid)})

			case .Emit_Gameplay_Event:
				tag_s := n.action_name
				if len(n.inputs) > 1 {
					ts := _eval_node_input(g, bb, tH, raw_dt, n, 1, 0)
					if read_t := hot.slot_read_string(&ts); read_t != "" do tag_s = read_t
				}
				target_h := _cp_read_entity_or_self(g, bb, tH, raw_dt, n, 2, 0, false)
				vec_v := [4]f32{}
				if len(n.inputs) > 3 {
					vs := _eval_node_input(g, bb, tH, raw_dt, n, 3, 0)
					vec_v = vs.pin_type == .Vec3 ? [4]f32{vs.val_vec3.x, vs.val_vec3.y, vs.val_vec3.z, 0} : hot.slot_read_vec4(&vs)
				}
				flg_v := u32(0)
				if len(n.inputs) > 4 {
					fs := _eval_node_input(g, bb, tH, raw_dt, n, 4, 0)
					flg_v = hot.slot_read_u32(&fs)
				}
				out_t := gameplay_event_emit(tag_s, tH, target_h, vec_v, flg_v)
				if len(n.outputs) > 1 {
					_bb_set_live_pin(bb, cur_uid, 1, {pin_type = .Gameplay_Tag, val_u32 = u32(out_t)})
				}

			case .Rig_Set_Control:
				// Executed natively in parallel by `MotionPlayer` workers via transpiled `rig_eval` procs.

			case .Call_Proc:
				// Live Tier-1 execution across all 6 L0 Gameplay API packages (`hot`, `move`, `phys`, `csg`, `vfx`, `audio`)
				// so dropped catalog nodes execute directly in Play Mode without needing native rebuilds!
				if _cp_domain_pkg(n) != "" {
					_eval_hot_call_proc_exec(g, bb, tH, raw_dt, n, cur_uid, w)
				}

			case .Call_Hot_Proc, .Odin_Function_Node:
				// Prioritize live VM lowering of `n.odin_body` for `.Odin_Function_Node` BEFORE evaluating
				// `frame.inputs` so pure-wired inputs with side effects are never evaluated twice!
				if n.kind == .Odin_Function_Node {
					if ran, halted := vg_vm_exec_standalone_odin_node(g, bb, tH, raw_dt, n, call_depth); ran {
						if halted {
							bb.custom_returned = true
							return
						}
						break
					}
				}
				frame: hot.Hot_Call_Frame
				arg_i := 0
				for pin_i in 1 ..< len(n.inputs) {
					if n.inputs[pin_i].split_parent_name != "" do continue
					if arg_i >= hot.HOT_MAX_ARGS do break
					frame.inputs[arg_i] = _eval_node_input(g, bb, tH, raw_dt, n, pin_i, 0)
					arg_i += 1
				}
				frame.input_count = i32(arg_i)
				if n.kind == .Odin_Function_Node {
					if n.hot_proc_target != "" && hot_proc_exists(n.hot_proc_target) {
						hot_proc_invoke(n.hot_proc_target, tH, obj_dt, &frame)
						_bb_sync_ref_string_slots_after_call(bb, &frame)
						out_ord := 0
						for op, opi in n.outputs {
							if op.pin_type == .Exec || op.pin_type == .Delegate || op.split_parent_name != "" do continue
							if out_ord >= int(frame.output_count) do break
							_bb_set_live_pin(bb, cur_uid, opi, frame.outputs[out_ord])
							out_ord += 1
						}
					}
				} else if n.hot_proc_target != "" && hot_proc_exists(n.hot_proc_target) {
					hot_proc_invoke(n.hot_proc_target, tH, obj_dt, &frame)
					_bb_sync_ref_string_slots_after_call(bb, &frame)
					out_ord := 0
					for op, opi in n.outputs {
						if op.pin_type == .Exec || op.pin_type == .Delegate || op.split_parent_name != "" do continue
						if out_ord >= int(frame.output_count) do break
						_bb_set_live_pin(bb, cur_uid, opi, frame.outputs[out_ord])
						out_ord += 1
					}
				}
			}
		}

		if entry_was_valid && !pool_valid(&w.transforms, Handle(tH)) do break
		cur_uid = _find_exec_target(g, cur_uid, next_exec_pin)
	}
}

@(private = "file")
_VG_Live_Exec_Thunk :: struct {
	parent_ctx: runtime.Context,
	g:          ^Visual_Graph,
	bb:         ^VG_Runtime_Blackboard,
	tH:         Transform_Handle,
	raw_dt:     f32,
	entry_uid:  int,
}

@(private = "file")
_vg_live_exec_thunk_proc :: proc "c" (arg: rawptr) {
	th := (^_VG_Live_Exec_Thunk)(arg)
	ctx := th.parent_ctx
	ctx.assertion_failure_proc = crash_journal.sandbox_assertion_failure_proc
	context = ctx
	vg_eval_from_entry_uid(th.g, th.bb, th.tH, th.raw_dt, th.entry_uid, 0)
}

@(private = "file")
_VG_Eval_Frame :: struct {
	g:              ^Visual_Graph,
	bb:             ^VG_Runtime_Blackboard,
	st:             ^_VS_Entity_State,
	saved_vm_depth: int,
}

@(private = "file", thread_local)
_vg_eval_frames: [16]_VG_Eval_Frame

@(private = "file", thread_local)
_vg_eval_frame_depth: int

@(private = "file")
_vg_eval_entry_sandboxed :: proc(g: ^Visual_Graph, bb: ^VG_Runtime_Blackboard, tH: Transform_Handle, raw_dt: f32, entry_uid: int) {
	if g == nil || bb == nil || entry_uid <= 0 || bb.loop_fuse_tripped_uid != 0 do return
	if _vg_eval_frame_depth >= len(_vg_eval_frames) do return

	pre_pos   := [3]f32{}
	pre_rot   := QUAT_IDENTITY
	pre_scale := [3]f32{1, 1, 1}
	has_tr    := false
	if w := ctx_world(); w != nil && pool_valid(&w.transforms, Handle(tH)) {
		if tr := pool_get(&w.transforms, Handle(tH)); tr != nil {
			pre_pos   = tr.position
			pre_rot   = tr.rotation
			pre_scale = tr.scale
			has_tr    = true
		}
	}

	// Retain `_VS_Entity_State` across live evaluation so synchronous self-destroy
	// (`.Destroy_Entity(self)` / `hot.destroy_entity(self)`) defers `_free_entity_state`
	// until after unwinding completes — eliminating blackboard UAF even under `longjmp`!
	st_ref := _vs_entity_state_retain(tH)
	base_depth := _vg_eval_frame_depth
	_vg_eval_frames[base_depth] = _VG_Eval_Frame{
		g              = g,
		bb             = bb,
		st             = st_ref,
		saved_vm_depth = g.vm_prog != nil ? g.vm_prog.exec_depth : 0,
	}
	_vg_eval_frame_depth = base_depth + 1

	if crash_journal.sandbox_is_active() {
		defer {
			if _vg_eval_frame_depth > base_depth {
				_vg_eval_frame_depth = base_depth
			}
			_vs_entity_state_release(st_ref)
		}
		vg_eval_from_entry_uid(g, bb, tH, raw_dt, entry_uid, 0)
	} else {
		thunk := _VG_Live_Exec_Thunk{
			parent_ctx = context,
			g          = g,
			bb         = bb,
			tH         = tH,
			raw_dt     = raw_dt,
			entry_uid  = entry_uid,
		}
		fault, ok := crash_journal.sandbox_exec(_vg_live_exec_thunk_proc, &thunk)
		if !ok {
			vg_vm_reset_budget()
			// Unwind EVERY active frame on `_vg_eval_frames` (including cross-entity nested
			// delegates/events `A -> B`), restoring `vm_prog.exec_depth`, clearing `loop_indices`,
			// releasing retained states, and quarantining ONLY the innermost faulting entity!
			top_idx := _vg_eval_frame_depth - 1
			fault_name := g.name
			if top_idx >= base_depth && _vg_eval_frames[top_idx].g != nil {
				fault_name = _vg_eval_frames[top_idx].g.name
			}
			for fi := top_idx; fi >= base_depth; fi -= 1 {
				fr := _vg_eval_frames[fi]
				_vg_eval_frames[fi] = {}
				if fr.g != nil {
					if fr.g.vm_prog != nil && fr.g.vm_prog.exec_depth > fr.saved_vm_depth {
						fr.g.vm_prog.exec_depth = fr.saved_vm_depth
					}
					if fr.saved_vm_depth == 0 {
						for rp in fr.g.vm_retired_progs {
							if rp != nil do rp.exec_depth = 0
						}
					}
				}
				if fr.bb != nil {
					for &li in fr.bb.loop_indices {
						li.active   = false
						li.elem_ptr = nil
					}
					if fi == top_idx && fr.bb.loop_fuse_tripped_uid == 0 {
						fr.bb.loop_fuse_tripped_uid = -1
					}
				}
				_vs_entity_state_release(fr.st)
			}
			_vg_eval_frame_depth = base_depth
			reason := crash_journal.sandbox_fault_reason(&fault)
			ffile  := crash_journal.sandbox_fault_file(&fault)
			fmt.printfln("[Wolf Guard] Live Blueprint '%s' faulted (%s:%d): %s", fault_name, ffile, fault.line, reason)
		} else {
			if _vg_eval_frame_depth > base_depth {
				_vg_eval_frames[base_depth] = {}
				_vg_eval_frame_depth = base_depth
			}
			_vs_entity_state_release(st_ref)
		}
	}

	if has_tr {
		_, _ = visual_script_verify_and_repair_entity(tH, pre_pos, pre_rot, pre_scale)
	}
}

// WolfGuard-sandboxed Tier-1 entry point for UID-targeted callbacks (Input, Delegate, Delay, EQS).
vg_eval_from_entry_uid_sandboxed :: proc(g: ^Visual_Graph, bb: ^VG_Runtime_Blackboard, tH: Transform_Handle, raw_dt: f32, entry_uid: int) {
	if g == nil || bb == nil || entry_uid <= 0 do return
	prev_ent := hot.set_current_entity(hot.Hot_Entity{index = u32(tH.index), generation = u16(tH.generation)})
	defer _ = hot.set_current_entity(prev_ent)
	_vg_eval_entry_sandboxed(g, bb, tH, raw_dt, entry_uid)
}

vg_eval_event_live :: proc(g: ^Visual_Graph, bb: ^VG_Runtime_Blackboard, tH: Transform_Handle, raw_dt: f32, event_kind: VG_Node_Kind) {
	if g == nil || bb == nil do return
	prev_ent := hot.set_current_entity(hot.Hot_Entity{index = u32(tH.index), generation = u16(tH.generation)})
	defer _ = hot.set_current_entity(prev_ent)
	for n in g.nodes {
		if n.kind == event_kind && n.enabled {
			_vg_eval_entry_sandboxed(g, bb, tH, raw_dt, n.uid)
			break
		}
	}
}

vg_eval_custom_proc_live :: proc(
	g:           ^Visual_Graph,
	bb:          ^VG_Runtime_Blackboard,
	tH:          Transform_Handle,
	raw_dt:      f32,
	proc_name:   string,
	payload_f32: f32    = 0.0,
	payload_v2:  [2]f32 = {},
	pressed:     bool   = true,
) -> bool {
	if g == nil || bb == nil || proc_name == "" do return false
	prev_ent := hot.set_current_entity(hot.Hot_Entity{index = u32(tH.index), generation = u16(tH.generation)})
	defer _ = hot.set_current_entity(prev_ent)
	vg_sync_blackboard(g, bb)
	bb.last_payload_f32 = payload_f32
	bb.last_payload_v2  = payload_v2
	bb.last_pressed     = pressed

	short_name := proc_name
	if sep := strings.index(proc_name, "__proc_"); sep >= 0 {
		short_name = proc_name[sep + len("__proc_"):]
	}

	for n in g.nodes {
		if n.kind == .Custom_Proc_Entry && n.enabled && n.inline_parent_uid == 0 {
			clean_g := g.name != "" ? g.name : "custom_graph"
			full_sym := fmt.tprintf("mhgraph_%s__proc_%s", clean_g, n.hot_proc_target)
			if n.hot_proc_target == proc_name || n.title == proc_name || full_sym == proc_name ||
			   (short_name != "" && (n.hot_proc_target == short_name || n.title == short_name)) {
				_vg_eval_entry_sandboxed(g, bb, tH, raw_dt, n.uid)
				return true
			}
		}
	}
	return false
}

vg_eval_gameplay_event_proc_live :: proc(
	g:         ^Visual_Graph,
	bb:        ^VG_Runtime_Blackboard,
	tH:        Transform_Handle,
	raw_dt:    f32,
	proc_name: string,
	ev:        hot.Hot_Gameplay_Event,
) -> bool {
	if g == nil || bb == nil || proc_name == "" do return false
	prev_ent := hot.set_current_entity(hot.Hot_Entity{index = u32(tH.index), generation = u16(tH.generation)})
	defer _ = hot.set_current_entity(prev_ent)
	vg_sync_blackboard(g, bb)
	prev_args := bb.custom_call_args
	prev_cnt  := bb.custom_call_arg_count
	defer {
		bb.custom_call_args      = prev_args
		bb.custom_call_arg_count = prev_cnt
	}

	bb.last_event_sender    = ev.sender.generation != 0 ? hot_entity_to_transform(ev.sender) : Transform_Handle{}
	bb.last_event_target    = ev.target.generation != 0 ? hot_entity_to_transform(ev.target) : Transform_Handle{}
	bb.last_event_tag       = ev.tag
	bb.last_event_vec       = ev.vec
	bb.last_event_flags     = ev.flags
	bb.trigger_other_entity = bb.last_event_sender
	bb.last_payload_f32     = ev.vec.x
	bb.last_payload_v2      = {ev.vec.x, ev.vec.y}
	bb.last_pressed         = ev.flags != 0
	bb.custom_call_args[0]  = {pin_type = .Entity,       val_ent  = ev.sender}
	bb.custom_call_args[1]  = {pin_type = .Entity,       val_ent  = ev.target}
	bb.custom_call_args[2]  = {pin_type = .Gameplay_Tag, val_u32  = u32(ev.tag)}
	bb.custom_call_args[3]  = {pin_type = .Vec4,         val_vec4 = ev.vec}
	bb.custom_call_args[4]  = {pin_type = .U32,          val_u32  = ev.flags}
	bb.custom_call_arg_count = 5

	return vg_eval_custom_proc_live(g, bb, tH, raw_dt, proc_name, ev.vec.x, {ev.vec.x, ev.vec.y}, ev.flags != 0)
}

@(private = "file")
_cp_find_pin :: proc(nd: ^VG_Node, nm: string, fallback_idx: int) -> int {
	for inp, pi in nd.inputs {
		if pi == 0 && inp.pin_type == .Exec do continue
		if inp.name == nm do return pi
	}
	return (fallback_idx >= 0 && fallback_idx < len(nd.inputs)) ? fallback_idx : -1
}

@(private = "file")
_cp_read_entity_or_self :: proc(
	g: ^Visual_Graph, bb: ^VG_Runtime_Blackboard, tH: Transform_Handle, raw_dt: f32,
	n: ^VG_Node, pin_idx: int, depth: int, default_to_self: bool,
) -> Transform_Handle {
	if pin_idx >= 0 && pin_idx < len(n.inputs) {
		es := _eval_node_input(g, bb, tH, raw_dt, n, pin_idx, depth)
		he := hot.slot_read_entity(&es)
		if he.generation != 0 do return hot_entity_to_transform(he)
	}
	return default_to_self ? tH : Transform_Handle{}
}

// Resolves canonical L0 Gameplay API domain key for `.Call_Proc`.
@(private = "file")
_cp_domain_pkg :: proc(n: ^VG_Node) -> string {
	if n == nil do return ""
	switch n.call_import_path {
	case "haati:engine/hot_api": return "hot"
	case "haati:engine/move":    return "move"
	case "haati:engine/phys":    return "phys"
	case "haati:engine/csg":     return "csg"
	case "haati:engine/vfx":     return "vfx"
	case "haati:engine/audio":   return "audio"
	case "haati:engine/scene":   return "scene"
	case "haati:engine/save":    return "save"
	case "haati:engine/cam":     return "cam"
	case "haati:engine/ui":      return "ui"
	case "haati:engine/anim":    return "anim"
	case "haati:engine/ai":      return "ai"
	case "haati:engine/dbg":     return "dbg"
	}
	switch n.call_import_alias {
	case "hot", "move", "phys", "csg", "vfx", "audio", "scene", "save", "cam", "ui", "anim", "ai", "dbg":
		return n.call_import_alias
	}
	return ""
}

@(private = "file")
_cp_pack_struct_slot :: proc(v: $T) -> hot.Hot_Slot {
	val := v
	slot := hot.Hot_Slot{pin_type = .Struct_Val, pass_mode = .Copy_Value, byte_size = u32(size_of(T))}
	when size_of(T) <= hot.HOT_MAX_STRUCT_BYTES {
		slot.val_byte_len = u8(size_of(T))
		runtime.mem_copy(&slot.val_bytes[0], &val, size_of(T))
	} else {
		buf := new(T, context.temp_allocator)
		buf^ = val
		slot.ref_ptr = buf
	}
	return slot
}

@(private = "file")
_cp_read_struct :: proc(s: ^hot.Hot_Slot, $T: typeid, fallback: T) -> T {
	out := fallback
	if s == nil || s.pin_type != .Struct_Val do return out
	src := hot.slot_ref_struct_bytes(s)
	if src == nil do return out
	sz := int(s.byte_size)
	if sz <= 0 do sz = int(s.val_byte_len)
	if sz >= size_of(T) {
		runtime.mem_copy(&out, src, size_of(T))
	}
	return out
}

// Pure L0 Gameplay API (`hot`/`move`/`phys`) catalog `.Call_Proc` live evaluator.
@(private = "file")
_eval_hot_call_proc_pure :: proc(
	g:           ^Visual_Graph,
	bb:          ^VG_Runtime_Blackboard,
	tH:          Transform_Handle,
	raw_dt:      f32,
	n:           ^VG_Node,
	out_pin_idx: int,
	depth:       int,
) -> (res: hot.Hot_Slot, ok: bool) {
	w := ctx_world()
	dom := _cp_domain_pkg(n)

	switch dom {
	case "phys":
		switch n.hot_proc_target {
		case "raycast":
			p_ign := _cp_find_pin(n, "ignore_self", 0)
			p_org := _cp_find_pin(n, "origin", 1)
			p_dir := _cp_find_pin(n, "dir", 2)
			p_dst := _cp_find_pin(n, "max_dist", 3)
			p_msk := _cp_find_pin(n, "channel_mask", 4)
			ign := _cp_read_entity_or_self(g, bb, tH, raw_dt, n, p_ign, depth + 1, true)
			org := p_org >= 0 ? _eval_node_input(g, bb, tH, raw_dt, n, p_org, depth + 1) : hot.Hot_Slot{}
			dir := p_dir >= 0 ? _eval_node_input(g, bb, tH, raw_dt, n, p_dir, depth + 1) : hot.Hot_Slot{}
			dst := p_dst >= 0 ? _eval_node_input(g, bb, tH, raw_dt, n, p_dst, depth + 1) : hot.Hot_Slot{pin_type = .Float, val_f32 = 100.0}
			msk := p_msk >= 0 ? _eval_node_input(g, bb, tH, raw_dt, n, p_msk, depth + 1) : hot.Hot_Slot{pin_type = .U32, val_u32 = 0xFFFFFFFF}
			rh := visual_script_physics_raycast_runtime(ign, hot.slot_read_vec3(&org), hot.slot_read_vec3(&dir), hot.slot_read_f32(&dst), hot.slot_read_u32(&msk))
			hit_slot := _cp_pack_struct_slot(rh)
			ok_slot  := hot.Hot_Slot{pin_type = .Bool, val_bool = rh.hit}
			if len(n.outputs) >= 1 do _bb_set_live_pin(bb, n.uid, 0, hit_slot)
			if len(n.outputs) >= 2 do _bb_set_live_pin(bb, n.uid, 1, ok_slot)
			return out_pin_idx == 1 ? ok_slot : hit_slot, true

		case "line_of_sight":
			p_ign := _cp_find_pin(n, "ignore_self", 0)
			p_frm := _cp_find_pin(n, "from", 1)
			p_to  := _cp_find_pin(n, "to", 2)
			p_msk := _cp_find_pin(n, "channel_mask", 3)
			ign := _cp_read_entity_or_self(g, bb, tH, raw_dt, n, p_ign, depth + 1, true)
			frm := p_frm >= 0 ? _eval_node_input(g, bb, tH, raw_dt, n, p_frm, depth + 1) : hot.Hot_Slot{}
			to  := p_to >= 0  ? _eval_node_input(g, bb, tH, raw_dt, n, p_to, depth + 1)  : hot.Hot_Slot{}
			msk := p_msk >= 0 ? _eval_node_input(g, bb, tH, raw_dt, n, p_msk, depth + 1) : hot.Hot_Slot{pin_type = .U32, val_u32 = hot.HOT_MASK_VISION_LOS}
			los := visual_script_physics_line_of_sight_runtime(ign, hot.slot_read_vec3(&frm), hot.slot_read_vec3(&to), hot.slot_read_u32(&msk))
			return {pin_type = .Bool, val_bool = los}, true

		case "sphere_cast":
			p_ign := _cp_find_pin(n, "ignore_self", 0)
			p_org := _cp_find_pin(n, "origin", 1)
			p_dir := _cp_find_pin(n, "dir", 2)
			p_rad := _cp_find_pin(n, "radius", 3)
			p_dst := _cp_find_pin(n, "max_dist", 4)
			p_msk := _cp_find_pin(n, "channel_mask", 5)
			ign := _cp_read_entity_or_self(g, bb, tH, raw_dt, n, p_ign, depth + 1, true)
			org := p_org >= 0 ? _eval_node_input(g, bb, tH, raw_dt, n, p_org, depth + 1) : hot.Hot_Slot{}
			dir := p_dir >= 0 ? _eval_node_input(g, bb, tH, raw_dt, n, p_dir, depth + 1) : hot.Hot_Slot{}
			rad := p_rad >= 0 ? _eval_node_input(g, bb, tH, raw_dt, n, p_rad, depth + 1) : hot.Hot_Slot{pin_type = .Float, val_f32 = 0.25}
			dst := p_dst >= 0 ? _eval_node_input(g, bb, tH, raw_dt, n, p_dst, depth + 1) : hot.Hot_Slot{pin_type = .Float, val_f32 = 100.0}
			msk := p_msk >= 0 ? _eval_node_input(g, bb, tH, raw_dt, n, p_msk, depth + 1) : hot.Hot_Slot{pin_type = .U32, val_u32 = hot.HOT_MASK_WEAPON_TRACE}
			rh := visual_script_physics_sphere_cast_runtime(ign, hot.slot_read_vec3(&org), hot.slot_read_vec3(&dir), hot.slot_read_f32(&rad), hot.slot_read_f32(&dst), hot.slot_read_u32(&msk))
			hit_slot := _cp_pack_struct_slot(rh)
			ok_slot  := hot.Hot_Slot{pin_type = .Bool, val_bool = rh.hit}
			if len(n.outputs) >= 1 do _bb_set_live_pin(bb, n.uid, 0, hit_slot)
			if len(n.outputs) >= 2 do _bb_set_live_pin(bb, n.uid, 1, ok_slot)
			return out_pin_idx == 1 ? ok_slot : hit_slot, true

		case "capsule_cast":
			p_ign := _cp_find_pin(n, "ignore_self", 0)
			p_p0  := _cp_find_pin(n, "p0", 1)
			p_p1  := _cp_find_pin(n, "p1", 2)
			p_rad := _cp_find_pin(n, "radius", 3)
			p_dir := _cp_find_pin(n, "dir", 4)
			p_dst := _cp_find_pin(n, "max_dist", 5)
			p_msk := _cp_find_pin(n, "channel_mask", 6)
			ign := _cp_read_entity_or_self(g, bb, tH, raw_dt, n, p_ign, depth + 1, true)
			p0  := p_p0 >= 0  ? _eval_node_input(g, bb, tH, raw_dt, n, p_p0, depth + 1)  : hot.Hot_Slot{}
			p1  := p_p1 >= 0  ? _eval_node_input(g, bb, tH, raw_dt, n, p_p1, depth + 1)  : hot.Hot_Slot{}
			rad := p_rad >= 0 ? _eval_node_input(g, bb, tH, raw_dt, n, p_rad, depth + 1) : hot.Hot_Slot{pin_type = .Float, val_f32 = 0.25}
			dir := p_dir >= 0 ? _eval_node_input(g, bb, tH, raw_dt, n, p_dir, depth + 1) : hot.Hot_Slot{}
			dst := p_dst >= 0 ? _eval_node_input(g, bb, tH, raw_dt, n, p_dst, depth + 1) : hot.Hot_Slot{pin_type = .Float, val_f32 = 100.0}
			msk := p_msk >= 0 ? _eval_node_input(g, bb, tH, raw_dt, n, p_msk, depth + 1) : hot.Hot_Slot{pin_type = .U32, val_u32 = hot.HOT_MASK_WEAPON_TRACE}
			rh := visual_script_physics_capsule_cast_runtime(ign, hot.slot_read_vec3(&p0), hot.slot_read_vec3(&p1), hot.slot_read_f32(&rad), hot.slot_read_vec3(&dir), hot.slot_read_f32(&dst), hot.slot_read_u32(&msk))
			hit_slot := _cp_pack_struct_slot(rh)
			ok_slot  := hot.Hot_Slot{pin_type = .Bool, val_bool = rh.hit}
			if len(n.outputs) >= 1 do _bb_set_live_pin(bb, n.uid, 0, hit_slot)
			if len(n.outputs) >= 2 do _bb_set_live_pin(bb, n.uid, 1, ok_slot)
			return out_pin_idx == 1 ? ok_slot : hit_slot, true

		case "sample_sdf":
			p_wp := _cp_find_pin(n, "world_pos", 0)
			wp := p_wp >= 0 ? _eval_node_input(g, bb, tH, raw_dt, n, p_wp, depth + 1) : hot.Hot_Slot{}
			d, nrm := world_sdf_query_distance_and_grad(hot.slot_read_vec3(&wp))
			d_slot := hot.Hot_Slot{pin_type = .Float, val_f32 = d}
			n_slot := hot.Hot_Slot{pin_type = .Vec3, val_vec3 = nrm}
			if len(n.outputs) >= 1 do _bb_set_live_pin(bb, n.uid, 0, d_slot)
			if len(n.outputs) >= 2 do _bb_set_live_pin(bb, n.uid, 1, n_slot)
			return out_pin_idx == 1 ? n_slot : d_slot, true

		case "sample_gravity":
			p_wp := _cp_find_pin(n, "world_pos", 0)
			wp := p_wp >= 0 ? _eval_node_input(g, bb, tH, raw_dt, n, p_wp, depth + 1) : hot.Hot_Slot{}
			grav, ov := visual_script_physics_sample_gravity_runtime(hot.slot_read_vec3(&wp))
			g_slot := hot.Hot_Slot{pin_type = .Vec3, val_vec3 = grav}
			o_slot := hot.Hot_Slot{pin_type = .Bool, val_bool = ov}
			if len(n.outputs) >= 1 do _bb_set_live_pin(bb, n.uid, 0, g_slot)
			if len(n.outputs) >= 2 do _bb_set_live_pin(bb, n.uid, 1, o_slot)
			return out_pin_idx == 1 ? o_slot : g_slot, true

		case "overlap_sphere":
			p_ign := _cp_find_pin(n, "ignore_self", 0)
			p_ctr := _cp_find_pin(n, "center", 1)
			p_rad := _cp_find_pin(n, "radius", 2)
			p_msk := _cp_find_pin(n, "channel_mask", 3)
			ign := _cp_read_entity_or_self(g, bb, tH, raw_dt, n, p_ign, depth + 1, true)
			ctr := p_ctr >= 0 ? _eval_node_input(g, bb, tH, raw_dt, n, p_ctr, depth + 1) : hot.Hot_Slot{}
			rad := p_rad >= 0 ? _eval_node_input(g, bb, tH, raw_dt, n, p_rad, depth + 1) : hot.Hot_Slot{pin_type = .Float, val_f32 = 2.0}
			msk := p_msk >= 0 ? _eval_node_input(g, bb, tH, raw_dt, n, p_msk, depth + 1) : hot.Hot_Slot{pin_type = .U32, val_u32 = 0xFFFFFFFF}
			cnt, closest := visual_script_physics_overlap_sphere_runtime(ign, hot.slot_read_vec3(&ctr), hot.slot_read_f32(&rad), hot.slot_read_u32(&msk))
			cnt_slot := hot.Hot_Slot{pin_type = .Int, val_int = i32(cnt)}
			ent_slot := hot.Hot_Slot{pin_type = .Entity, val_ent = transform_to_hot_entity(closest)}
			if len(n.outputs) >= 1 do _bb_set_live_pin(bb, n.uid, 0, cnt_slot)
			if len(n.outputs) >= 2 do _bb_set_live_pin(bb, n.uid, 1, ent_slot)
			return out_pin_idx == 1 ? ent_slot : cnt_slot, true

		case "get_velocity":
			tgt := _cp_read_entity_or_self(g, bb, tH, raw_dt, n, _cp_find_pin(n, "target", 0), depth + 1, true)
			lv, av, ok_v := visual_script_physics_get_velocity_runtime(tgt)
			l_slot := hot.Hot_Slot{pin_type = .Vec3, val_vec3 = lv}
			a_slot := hot.Hot_Slot{pin_type = .Vec3, val_vec3 = av}
			o_slot := hot.Hot_Slot{pin_type = .Bool, val_bool = ok_v}
			if len(n.outputs) >= 1 do _bb_set_live_pin(bb, n.uid, 0, l_slot)
			if len(n.outputs) >= 2 do _bb_set_live_pin(bb, n.uid, 1, a_slot)
			if len(n.outputs) >= 3 do _bb_set_live_pin(bb, n.uid, 2, o_slot)
			if out_pin_idx == 1 do return a_slot, true
			if out_pin_idx == 2 do return o_slot, true
			return l_slot, true

		case "get_axis_locks":
			tgt := _cp_read_entity_or_self(g, bb, tH, raw_dt, n, _cp_find_pin(n, "target", 0), depth + 1, true)
			bits := _vs_physics_bridge.get_axis_locks != nil ? _vs_physics_bridge.get_axis_locks(tgt) : u8(0)
			return {pin_type = .BitSet_U8, val_u64 = u64(bits)}, true
		}
		return {}, false

	case "scene":
		switch n.hot_proc_target {
		case "active_name":
			s := sm_scene_get_active()
			nm := s != nil ? s.path : ""
			out := hot.Hot_Slot{pin_type = .String, pass_mode = .Copy_Value}
			hot.slot_write_string(&out, nm)
			return out, true
		case "find_by_name":
			ns := _eval_node_input(g, bb, tH, raw_dt, n, _cp_find_pin(n, "name", 0), depth + 1)
			ent := script_find_entity_by_name(hot.slot_read_string(&ns))
			return {pin_type = .Entity, val_ent = transform_to_hot_entity(ent)}, true
		}
		return {}, false

	case "save":
		switch n.hot_proc_target {
		case "has_slot":
			ss := _eval_node_input(g, bb, tH, raw_dt, n, _cp_find_pin(n, "slot_name", 0), depth + 1)
			return {pin_type = .Bool, val_bool = script_save_has_slot(hot.slot_read_string(&ss))}, true
		case "has_key":
			ks := _eval_node_input(g, bb, tH, raw_dt, n, _cp_find_pin(n, "key", 0), depth + 1)
			return {pin_type = .Bool, val_bool = script_save_has_key(hot.slot_read_string(&ks))}, true
		case "get_int":
			ks := _eval_node_input(g, bb, tH, raw_dt, n, _cp_find_pin(n, "key", 0), depth + 1)
			fb := _eval_node_input(g, bb, tH, raw_dt, n, _cp_find_pin(n, "fallback", 1), depth + 1)
			return {pin_type = .Int64, val_i64 = script_save_get_int(hot.slot_read_string(&ks), hot.slot_read_i64(&fb))}, true
		case "get_f32":
			ks := _eval_node_input(g, bb, tH, raw_dt, n, _cp_find_pin(n, "key", 0), depth + 1)
			fb := _eval_node_input(g, bb, tH, raw_dt, n, _cp_find_pin(n, "fallback", 1), depth + 1)
			return {pin_type = .Float, val_f32 = script_save_get_f32(hot.slot_read_string(&ks), hot.slot_read_f32(&fb))}, true
		case "get_bool":
			ks := _eval_node_input(g, bb, tH, raw_dt, n, _cp_find_pin(n, "key", 0), depth + 1)
			fb := _eval_node_input(g, bb, tH, raw_dt, n, _cp_find_pin(n, "fallback", 1), depth + 1)
			return {pin_type = .Bool, val_bool = script_save_get_bool(hot.slot_read_string(&ks), hot.slot_read_bool(&fb))}, true
		case "get_vec3":
			ks := _eval_node_input(g, bb, tH, raw_dt, n, _cp_find_pin(n, "key", 0), depth + 1)
			fb := _eval_node_input(g, bb, tH, raw_dt, n, _cp_find_pin(n, "fallback", 1), depth + 1)
			return {pin_type = .Vec3, val_vec3 = script_save_get_vec3(hot.slot_read_string(&ks), hot.slot_read_vec3(&fb))}, true
		case "get_string":
			ks := _eval_node_input(g, bb, tH, raw_dt, n, _cp_find_pin(n, "key", 0), depth + 1)
			fb := _eval_node_input(g, bb, tH, raw_dt, n, _cp_find_pin(n, "fallback", 1), depth + 1)
			res_s := script_save_get_string(hot.slot_read_string(&ks), hot.slot_read_string(&fb), context.temp_allocator)
			out := hot.Hot_Slot{pin_type = .String, pass_mode = .Copy_Value}
			hot.slot_write_string(&out, res_s)
			return out, true
		}
		return {}, false

	case "cam":
		switch n.hot_proc_target {
		case "active":
			c := camera_active()
			ent := c != nil ? transform_to_hot_entity(c.owner) : hot.Hot_Entity{}
			return {pin_type = .Entity, val_ent = ent}, true
		case "get_fov":
			tgt := _cp_read_entity_or_self(g, bb, tH, raw_dt, n, _cp_find_pin(n, "target", 0), depth + 1, false)
			c: ^Camera
			if tgt != {} do _, c = transform_get_comp(tgt, Camera)
			else do c = camera_active()
			return {pin_type = .Float, val_f32 = c != nil ? c.fov : 60.0}, true
		case "screen_to_world_ray":
			sp := _eval_node_input(g, bb, tH, raw_dt, n, _cp_find_pin(n, "screen_px", 0), depth + 1)
			c := camera_active()
			org, dir: [3]f32
			ok_r := false
			if c != nil {
				vp := canvas_game_viewport()
				if vp.x <= 0 || vp.y <= 0 do vp = {1280, 720}
				r := camera_screen_ray(c, hot.slot_read_vec2(&sp), vp)
				org, dir, ok_r = r.origin, r.direction, true
			}
			o_s := hot.Hot_Slot{pin_type = .Vec3, val_vec3 = org}
			d_s := hot.Hot_Slot{pin_type = .Vec3, val_vec3 = dir}
			ok_s := hot.Hot_Slot{pin_type = .Bool, val_bool = ok_r}
			if len(n.outputs) >= 1 do _bb_set_live_pin(bb, n.uid, 0, o_s)
			if len(n.outputs) >= 2 do _bb_set_live_pin(bb, n.uid, 1, d_s)
			if len(n.outputs) >= 3 do _bb_set_live_pin(bb, n.uid, 2, ok_s)
			if out_pin_idx == 1 do return d_s, true
			if out_pin_idx == 2 do return ok_s, true
			return o_s, true
		case "world_to_screen":
			wp := _eval_node_input(g, bb, tH, raw_dt, n, _cp_find_pin(n, "world_pos", 0), depth + 1)
			scr: [2]f32
			vis := false
			if c := camera_active(); c != nil {
				vp := canvas_game_viewport()
				if vp.x <= 0 || vp.y <= 0 do vp = {1280, 720}
				view := camera_render_view(c, vp.x, vp.y)
				w3 := hot.slot_read_vec3(&wp)
				clip := view.view_proj * [4]f32{w3.x, w3.y, w3.z, 1.0}
				if clip.w > 1e-5 {
					ndc := clip.xyz / clip.w
					scr = {(ndc.x * 0.5 + 0.5) * vp.x, (0.5 - ndc.y * 0.5) * vp.y}
					vis = ndc.z >= 0.0 && ndc.z <= 1.0
				}
			}
			s_s := hot.Hot_Slot{pin_type = .Vec2, val_vec2 = scr}
			v_s := hot.Hot_Slot{pin_type = .Bool, val_bool = vis}
			if len(n.outputs) >= 1 do _bb_set_live_pin(bb, n.uid, 0, s_s)
			if len(n.outputs) >= 2 do _bb_set_live_pin(bb, n.uid, 1, v_s)
			return out_pin_idx == 1 ? v_s : s_s, true
		case "is_cursor_locked":
			return {pin_type = .Bool, val_bool = input.is_mouse_relative()}, true
		}
		return {}, false

	case "ui":
		switch n.hot_proc_target {
		case "is_pointer_over_ui":
			return {pin_type = .Bool, val_bool = ui_is_pointer_over_ui()}, true
		}
		return {}, false

	case "anim":
		switch n.hot_proc_target {
		case "is_playing":
			tgt := _cp_read_entity_or_self(g, bb, tH, raw_dt, n, _cp_find_pin(n, "target", 0), depth + 1, true)
			ip := _vs_anim_bridge.is_playing != nil && _vs_anim_bridge.is_playing(tgt)
			return {pin_type = .Bool, val_bool = ip}, true
		case "get_time":
			tgt := _cp_read_entity_or_self(g, bb, tH, raw_dt, n, _cp_find_pin(n, "target", 0), depth + 1, true)
			tm := _vs_anim_bridge.get_time != nil ? _vs_anim_bridge.get_time(tgt) : f32(0)
			return {pin_type = .Float, val_f32 = tm}, true
		}
		return {}, false

	case "audio":
		switch n.hot_proc_target {
		case "is_voice_playing":
			vs := _eval_node_input(g, bb, tH, raw_dt, n, _cp_find_pin(n, "voice", 0), depth + 1)
			playing := _vs_audio_bridge.is_voice_playing != nil && _vs_audio_bridge.is_voice_playing(hot.slot_read_u32(&vs))
			return {pin_type = .Bool, val_bool = playing}, true
		}
		return {}, false

	case "ai":
		switch n.hot_proc_target {
		case "check_arrival":
			tgt := _cp_read_entity_or_self(g, bb, tH, raw_dt, n, _cp_find_pin(n, "self", 0), depth + 1, true)
			gp_i := _cp_find_pin(n, "goal_pos", 1)
			ar_i := _cp_find_pin(n, "accept_radius", 2)
			goal_pos := [3]f32{}
			if gp_i >= 0 {
				gs := _eval_node_input(g, bb, tH, raw_dt, n, gp_i, depth + 1)
				goal_pos = hot.slot_read_vec3(&gs)
			}
			accept_r := f32(0.0)
			if ar_i >= 0 {
				ars := _eval_node_input(g, bb, tH, raw_dt, n, ar_i, depth + 1)
				accept_r = hot.slot_read_f32(&ars)
			}
			arr := visual_script_ai_arrived_runtime(tgt, accept_r, goal_pos)
			return {pin_type = .Bool, val_bool = arr}, true
		case "get_desired_velocity":
			tgt := _cp_read_entity_or_self(g, bb, tH, raw_dt, n, _cp_find_pin(n, "self", 0), depth + 1, true)
			vel, _ := nav_agent_get_desired_velocity(w, tgt)
			return {pin_type = .Vec3, val_vec3 = vel}, true
		}
		return {}, false

	case "move":
		switch n.hot_proc_target {
		case "project_on_plane":
			v := _eval_node_input(g, bb, tH, raw_dt, n, _cp_find_pin(n, "v", 0), depth + 1)
			nrm := _eval_node_input(g, bb, tH, raw_dt, n, _cp_find_pin(n, "normal", 1), depth + 1)
			return {pin_type = .Vec3, val_vec3 = move_pkg.project_on_plane(hot.slot_read_vec3(&v), hot.slot_read_vec3(&nrm))}, true
		case "reorient_on_slope":
			wsh := _eval_node_input(g, bb, tH, raw_dt, n, _cp_find_pin(n, "wish", 0), depth + 1)
			up  := _eval_node_input(g, bb, tH, raw_dt, n, _cp_find_pin(n, "up", 1), depth + 1)
			gn  := _eval_node_input(g, bb, tH, raw_dt, n, _cp_find_pin(n, "ground_normal", 2), depth + 1)
			return {pin_type = .Vec3, val_vec3 = move_pkg.reorient_on_slope(hot.slot_read_vec3(&wsh), hot.slot_read_vec3(&up), hot.slot_read_vec3(&gn))}, true
		case "clip_velocity":
			vel := _eval_node_input(g, bb, tH, raw_dt, n, _cp_find_pin(n, "vel", 0), depth + 1)
			nrm := _eval_node_input(g, bb, tH, raw_dt, n, _cp_find_pin(n, "normal", 1), depth + 1)
			ob  := _eval_node_input(g, bb, tH, raw_dt, n, _cp_find_pin(n, "overbounce", 2), depth + 1)
			return {pin_type = .Vec3, val_vec3 = move_pkg.clip_velocity(hot.slot_read_vec3(&vel), hot.slot_read_vec3(&nrm), hot.slot_read_f32(&ob))}, true
		case "apply_friction":
			vel := _eval_node_input(g, bb, tH, raw_dt, n, _cp_find_pin(n, "vel", 0), depth + 1)
			up  := _eval_node_input(g, bb, tH, raw_dt, n, _cp_find_pin(n, "up", 1), depth + 1)
			fr  := _eval_node_input(g, bb, tH, raw_dt, n, _cp_find_pin(n, "friction", 2), depth + 1)
			ss  := _eval_node_input(g, bb, tH, raw_dt, n, _cp_find_pin(n, "stop_speed", 3), depth + 1)
			dt  := _eval_node_input(g, bb, tH, raw_dt, n, _cp_find_pin(n, "dt", 4), depth + 1)
			return {pin_type = .Vec3, val_vec3 = move_pkg.apply_friction(hot.slot_read_vec3(&vel), hot.slot_read_vec3(&up), hot.slot_read_f32(&fr), hot.slot_read_f32(&ss), hot.slot_read_f32(&dt))}, true
		case "apply_wish_accel":
			vel := _eval_node_input(g, bb, tH, raw_dt, n, _cp_find_pin(n, "vel", 0), depth + 1)
			wd  := _eval_node_input(g, bb, tH, raw_dt, n, _cp_find_pin(n, "wish_dir", 1), depth + 1)
			up  := _eval_node_input(g, bb, tH, raw_dt, n, _cp_find_pin(n, "up", 2), depth + 1)
			ws  := _eval_node_input(g, bb, tH, raw_dt, n, _cp_find_pin(n, "wish_speed", 3), depth + 1)
			ac  := _eval_node_input(g, bb, tH, raw_dt, n, _cp_find_pin(n, "accel", 4), depth + 1)
			dt  := _eval_node_input(g, bb, tH, raw_dt, n, _cp_find_pin(n, "dt", 5), depth + 1)
			return {pin_type = .Vec3, val_vec3 = move_pkg.apply_wish_accel(hot.slot_read_vec3(&vel), hot.slot_read_vec3(&wd), hot.slot_read_vec3(&up), hot.slot_read_f32(&ws), hot.slot_read_f32(&ac), hot.slot_read_f32(&dt))}, true
		case "apply_gravity":
			vel := _eval_node_input(g, bb, tH, raw_dt, n, _cp_find_pin(n, "vel", 0), depth + 1)
			grv := _eval_node_input(g, bb, tH, raw_dt, n, _cp_find_pin(n, "gravity", 1), depth + 1)
			dt  := _eval_node_input(g, bb, tH, raw_dt, n, _cp_find_pin(n, "dt", 2), depth + 1)
			return {pin_type = .Vec3, val_vec3 = move_pkg.apply_gravity(hot.slot_read_vec3(&vel), hot.slot_read_vec3(&grv), hot.slot_read_f32(&dt))}, true
		case "compute_hover_force":
			hd := _eval_node_input(g, bb, tH, raw_dt, n, _cp_find_pin(n, "hit_dist", 0), depth + 1)
			rh := _eval_node_input(g, bb, tH, raw_dt, n, _cp_find_pin(n, "rest_height", 1), depth + 1)
			vv := _eval_node_input(g, bb, tH, raw_dt, n, _cp_find_pin(n, "vert_vel", 2), depth + 1)
			st := _eval_node_input(g, bb, tH, raw_dt, n, _cp_find_pin(n, "stiffness", 3), depth + 1)
			dp := _eval_node_input(g, bb, tH, raw_dt, n, _cp_find_pin(n, "damping", 4), depth + 1)
			mf := _eval_node_input(g, bb, tH, raw_dt, n, _cp_find_pin(n, "max_force", 5), depth + 1)
			return {pin_type = .Float, val_f32 = move_pkg.compute_hover_force(hot.slot_read_f32(&hd), hot.slot_read_f32(&rh), hot.slot_read_f32(&vv), hot.slot_read_f32(&st), hot.slot_read_f32(&dp), hot.slot_read_f32(&mf))}, true
		case "compute_wheel_forces":
			hd  := _eval_node_input(g, bb, tH, raw_dt, n, _cp_find_pin(n, "hit_dist", 0), depth + 1)
			pd  := _eval_node_input(g, bb, tH, raw_dt, n, _cp_find_pin(n, "prev_dist", 1), depth + 1)
			rl  := _eval_node_input(g, bb, tH, raw_dt, n, _cp_find_pin(n, "rest_len", 2), depth + 1)
			sk  := _eval_node_input(g, bb, tH, raw_dt, n, _cp_find_pin(n, "spring_k", 3), depth + 1)
			dc  := _eval_node_input(g, bb, tH, raw_dt, n, _cp_find_pin(n, "damper_c", 4), depth + 1)
			tv  := _eval_node_input(g, bb, tH, raw_dt, n, _cp_find_pin(n, "tire_vel", 5), depth + 1)
			fw  := _eval_node_input(g, bb, tH, raw_dt, n, _cp_find_pin(n, "forward", 6), depth + 1)
			rg  := _eval_node_input(g, bb, tH, raw_dt, n, _cp_find_pin(n, "right", 7), depth + 1)
			da  := _eval_node_input(g, bb, tH, raw_dt, n, _cp_find_pin(n, "drive_accel", 8), depth + 1)
			lg  := _eval_node_input(g, bb, tH, raw_dt, n, _cp_find_pin(n, "lateral_grip", 9), depth + 1)
			dt  := _eval_node_input(g, bb, tH, raw_dt, n, _cp_find_pin(n, "dt", 10), depth + 1)
			frc, cmp := move_pkg.compute_wheel_forces(hot.slot_read_f32(&hd), hot.slot_read_f32(&pd), hot.slot_read_f32(&rl), hot.slot_read_f32(&sk), hot.slot_read_f32(&dc), hot.slot_read_vec3(&tv), hot.slot_read_vec3(&fw), hot.slot_read_vec3(&rg), hot.slot_read_f32(&da), hot.slot_read_f32(&lg), hot.slot_read_f32(&dt))
			f_slot := hot.Hot_Slot{pin_type = .Vec3, val_vec3 = frc}
			c_slot := hot.Hot_Slot{pin_type = .Float, val_f32 = cmp}
			if len(n.outputs) >= 1 do _bb_set_live_pin(bb, n.uid, 0, f_slot)
			if len(n.outputs) >= 2 do _bb_set_live_pin(bb, n.uid, 1, c_slot)
			return out_pin_idx == 1 ? c_slot : f_slot, true
		case "depenetrate":
			ign := _cp_read_entity_or_self(g, bb, tH, raw_dt, n, _cp_find_pin(n, "self", 0), depth + 1, true)
			ps  := _eval_node_input(g, bb, tH, raw_dt, n, _cp_find_pin(n, "pos", 1), depth + 1)
			shs := _eval_node_input(g, bb, tH, raw_dt, n, _cp_find_pin(n, "shape", 2), depth + 1)
			msk := _eval_node_input(g, bb, tH, raw_dt, n, _cp_find_pin(n, "channel_mask", 3), depth + 1)
			its := _eval_node_input(g, bb, tH, raw_dt, n, _cp_find_pin(n, "iters", 4), depth + 1)
			sh := _cp_read_struct(&shs, hot.Move_Shape, {kind = .Capsule, radius = 0.35, half_height = 0.55})
			rpos, pen := visual_script_move_depenetrate_runtime(ign, hot.slot_read_vec3(&ps), sh, hot.slot_read_u32(&msk), hot.slot_read_int(&its))
			p_slot := hot.Hot_Slot{pin_type = .Vec3, val_vec3 = rpos}
			b_slot := hot.Hot_Slot{pin_type = .Bool, val_bool = pen}
			if len(n.outputs) >= 1 do _bb_set_live_pin(bb, n.uid, 0, p_slot)
			if len(n.outputs) >= 2 do _bb_set_live_pin(bb, n.uid, 1, b_slot)
			return out_pin_idx == 1 ? b_slot : p_slot, true
		case "probe_surface":
			ign := _cp_read_entity_or_self(g, bb, tH, raw_dt, n, _cp_find_pin(n, "self", 0), depth + 1, true)
			ps  := _eval_node_input(g, bb, tH, raw_dt, n, _cp_find_pin(n, "pos", 1), depth + 1)
			shs := _eval_node_input(g, bb, tH, raw_dt, n, _cp_find_pin(n, "shape", 2), depth + 1)
			dr  := _eval_node_input(g, bb, tH, raw_dt, n, _cp_find_pin(n, "dir", 3), depth + 1)
			md  := _eval_node_input(g, bb, tH, raw_dt, n, _cp_find_pin(n, "max_dist", 4), depth + 1)
			msl := _eval_node_input(g, bb, tH, raw_dt, n, _cp_find_pin(n, "max_slope_deg", 5), depth + 1)
			msk := _eval_node_input(g, bb, tH, raw_dt, n, _cp_find_pin(n, "channel_mask", 6), depth + 1)
			sh := _cp_read_struct(&shs, hot.Move_Shape, {kind = .Capsule, radius = 0.35, half_height = 0.55})
			c := visual_script_move_probe_surface_runtime(ign, hot.slot_read_vec3(&ps), sh, hot.slot_read_vec3(&dr), hot.slot_read_f32(&md), hot.slot_read_f32(&msl), hot.slot_read_u32(&msk))
			return _cp_pack_struct_slot(c), true
		case "try_step_up":
			ign := _cp_read_entity_or_self(g, bb, tH, raw_dt, n, _cp_find_pin(n, "self", 0), depth + 1, true)
			ps  := _eval_node_input(g, bb, tH, raw_dt, n, _cp_find_pin(n, "pos", 1), depth + 1)
			dl  := _eval_node_input(g, bb, tH, raw_dt, n, _cp_find_pin(n, "delta", 2), depth + 1)
			shs := _eval_node_input(g, bb, tH, raw_dt, n, _cp_find_pin(n, "shape", 3), depth + 1)
			ms  := _eval_node_input(g, bb, tH, raw_dt, n, _cp_find_pin(n, "max_step", 4), depth + 1)
			msl := _eval_node_input(g, bb, tH, raw_dt, n, _cp_find_pin(n, "max_slope_deg", 5), depth + 1)
			msk := _eval_node_input(g, bb, tH, raw_dt, n, _cp_find_pin(n, "channel_mask", 6), depth + 1)
			sh := _cp_read_struct(&shs, hot.Move_Shape, {kind = .Capsule, radius = 0.35, half_height = 0.55})
			np, stp := visual_script_move_try_step_up_runtime(ign, hot.slot_read_vec3(&ps), hot.slot_read_vec3(&dl), sh, hot.slot_read_f32(&ms), hot.slot_read_f32(&msl), hot.slot_read_u32(&msk))
			p_slot := hot.Hot_Slot{pin_type = .Vec3, val_vec3 = np}
			b_slot := hot.Hot_Slot{pin_type = .Bool, val_bool = stp}
			if len(n.outputs) >= 1 do _bb_set_live_pin(bb, n.uid, 0, p_slot)
			if len(n.outputs) >= 2 do _bb_set_live_pin(bb, n.uid, 1, b_slot)
			return out_pin_idx == 1 ? b_slot : p_slot, true
		case "stick_to_surface":
			ign := _cp_read_entity_or_self(g, bb, tH, raw_dt, n, _cp_find_pin(n, "self", 0), depth + 1, true)
			ps  := _eval_node_input(g, bb, tH, raw_dt, n, _cp_find_pin(n, "pos", 1), depth + 1)
			shs := _eval_node_input(g, bb, tH, raw_dt, n, _cp_find_pin(n, "shape", 2), depth + 1)
			sd  := _eval_node_input(g, bb, tH, raw_dt, n, _cp_find_pin(n, "snap_dist", 3), depth + 1)
			msl := _eval_node_input(g, bb, tH, raw_dt, n, _cp_find_pin(n, "max_slope_deg", 4), depth + 1)
			msk := _eval_node_input(g, bb, tH, raw_dt, n, _cp_find_pin(n, "channel_mask", 5), depth + 1)
			sh := _cp_read_struct(&shs, hot.Move_Shape, {kind = .Capsule, radius = 0.35, half_height = 0.55})
			np, c := visual_script_move_stick_surface_runtime(ign, hot.slot_read_vec3(&ps), sh, hot.slot_read_f32(&sd), hot.slot_read_f32(&msl), hot.slot_read_u32(&msk))
			p_slot := hot.Hot_Slot{pin_type = .Vec3, val_vec3 = np}
			c_slot := _cp_pack_struct_slot(c)
			if len(n.outputs) >= 1 do _bb_set_live_pin(bb, n.uid, 0, p_slot)
			if len(n.outputs) >= 2 do _bb_set_live_pin(bb, n.uid, 1, c_slot)
			return out_pin_idx == 1 ? c_slot : p_slot, true
		}
		return {}, false
	}

	switch n.hot_proc_target {
	case "has_tag":
		p_tgt := _cp_find_pin(n, "target", _cp_find_pin(n, "self", 0))
		p_tag := _cp_find_pin(n, "tag_name", 1)
		tgt := _cp_read_entity_or_self(g, bb, tH, raw_dt, n, p_tgt, depth + 1, true)
		ts  := p_tag >= 0 ? _eval_node_input(g, bb, tH, raw_dt, n, p_tag, depth + 1) : hot.Hot_Slot{}
		return {pin_type = .Bool, val_bool = transform_has_tag_name(tgt, hot.slot_read_string(&ts))}, true

	case "get_pos", "get_local_position", "get_world_pos", "get_world_position":
		p_ent := _cp_find_pin(n, "e", _cp_find_pin(n, "self", 0))
		ent := _cp_read_entity_or_self(g, bb, tH, raw_dt, n, p_ent, depth + 1, true)
		pos := [3]f32{}
		if w != nil && pool_valid(&w.transforms, Handle(ent)) {
			if n.hot_proc_target == "get_world_pos" || n.hot_proc_target == "get_world_position" {
				pos = transform_world_position(ent)
			} else if tr := pool_get(&w.transforms, Handle(ent)); tr != nil {
				pos = tr.position
			}
		}
		return {pin_type = .Vec3, val_vec3 = pos}, true

	case "get_forward", "get_up", "get_right":
		p_ent := _cp_find_pin(n, "e", _cp_find_pin(n, "self", 0))
		ent := _cp_read_entity_or_self(g, bb, tH, raw_dt, n, p_ent, depth + 1, true)
		axis := [3]f32{0, 0, -1}
		if n.hot_proc_target == "get_up" do axis = {0, 1, 0}
		else if n.hot_proc_target == "get_right" do axis = {1, 0, 0}
		if w != nil && pool_valid(&w.transforms, Handle(ent)) {
			q := quat_to_native(transform_world(ent).rotation)
			axis = linalg.quaternion128_mul_vector3(q, axis)
		}
		return {pin_type = .Vec3, val_vec3 = axis}, true

	case "get_parent":
		p_ent := _cp_find_pin(n, "e", _cp_find_pin(n, "self", 0))
		ent := _cp_read_entity_or_self(g, bb, tH, raw_dt, n, p_ent, depth + 1, true)
		par: hot.Hot_Entity
		if w != nil {
			if tr := pool_get(&w.transforms, Handle(ent)); tr != nil && pool_valid(&w.transforms, tr.parent.handle) {
				pH := Transform_Handle(tr.parent.handle)
				pH.type_key = .Transform
				par = transform_to_hot_entity(pH)
			}
		}
		return {pin_type = .Entity, val_ent = par}, true

	case "get_name":
		p_ent := _cp_find_pin(n, "e", _cp_find_pin(n, "self", 0))
		ent := _cp_read_entity_or_self(g, bb, tH, raw_dt, n, p_ent, depth + 1, true)
		nm := ""
		if w != nil {
			if tr := pool_get(&w.transforms, Handle(ent)); tr != nil do nm = tr.name
		}
		out := hot.Hot_Slot{pin_type = .String, pass_mode = .Copy_Value}
		hot.slot_write_string(&out, nm)
		return out, true

	case "get_time_scale":
		return {pin_type = .Float, val_f32 = time_scale()}, true

	case "get_unscaled_dt":
		return {pin_type = .Float, val_f32 = raw_dt}, true

	case "is_action_down", "is_action_pressed", "is_action_released":
		as := _eval_node_input(g, bb, tH, raw_dt, n, _cp_find_pin(n, "action_name", 0), depth + 1)
		id, ok_a := input_action_find_by_name(hot.slot_read_string(&as))
		val := false
		if ok_a {
			switch n.hot_proc_target {
			case "is_action_down":     val = input_action_is_down(id)
			case "is_action_pressed":  val = input_action_is_pressed(id)
			case "is_action_released": val = input_action_is_released(id)
			}
		}
		return {pin_type = .Bool, val_bool = val}, true

	case "get_move_input":
		return {pin_type = .Vec2, val_vec2 = input_action_movement_vector()}, true

	case "get_look_input":
		return {pin_type = .Vec2, val_vec2 = input_action_look_vector(unscaled_dt())}, true

	case "has_component":
		tgt := _cp_read_entity_or_self(g, bb, tH, raw_dt, n, _cp_find_pin(n, "target", 0), depth + 1, true)
		cs  := _eval_node_input(g, bb, tH, raw_dt, n, _cp_find_pin(n, "comp_name", 1), depth + 1)
		return {pin_type = .Bool, val_bool = component_has_by_name(tgt, hot.slot_read_string(&cs))}, true

	case "get_comp_f32", "get_comp_bool", "get_comp_int", "get_comp_vec3", "get_comp_vec4", "get_comp_string":
		tgt := _cp_read_entity_or_self(g, bb, tH, raw_dt, n, _cp_find_pin(n, "target", 0), depth + 1, true)
		cs  := _eval_node_input(g, bb, tH, raw_dt, n, _cp_find_pin(n, "comp_name", 1), depth + 1)
		fs  := _eval_node_input(g, bb, tH, raw_dt, n, _cp_find_pin(n, "field_name", 2), depth + 1)
		slot, ok_f := component_get_field_slot(tgt, hot.slot_read_string(&cs), hot.slot_read_string(&fs))
		ok_s := hot.Hot_Slot{pin_type = .Bool, val_bool = ok_f}
		val_s: hot.Hot_Slot
		switch n.hot_proc_target {
		case "get_comp_f32":    val_s = {pin_type = .Float, val_f32 = ok_f ? hot.slot_read_f32(&slot) : 0}
		case "get_comp_bool":   val_s = {pin_type = .Bool,  val_bool = ok_f ? hot.slot_read_bool(&slot) : false}
		case "get_comp_int":    val_s = {pin_type = .Int,   val_int = ok_f ? hot.slot_read_int(&slot) : 0}
		case "get_comp_vec3":   val_s = {pin_type = .Vec3,  val_vec3 = ok_f ? hot.slot_read_vec3(&slot) : {}}
		case "get_comp_vec4":   val_s = {pin_type = .Vec4,  val_vec4 = ok_f ? hot.slot_read_vec4(&slot) : {}}
		case "get_comp_string":
			val_s = {pin_type = .String, pass_mode = .Copy_Value}
			if ok_f do hot.slot_write_string(&val_s, hot.slot_read_string(&slot))
		}
		if len(n.outputs) >= 1 do _bb_set_live_pin(bb, n.uid, 0, val_s)
		if len(n.outputs) >= 2 do _bb_set_live_pin(bb, n.uid, 1, ok_s)
		return out_pin_idx == 1 ? ok_s : val_s, true
	}
	return {}, false
}

// Exec L0 Gameplay API (`hot`/`move`/`phys`/`csg`/`vfx`/`audio`) catalog `.Call_Proc` live evaluator.
@(private = "file")
_eval_hot_call_proc_exec :: proc(
	g:       ^Visual_Graph,
	bb:      ^VG_Runtime_Blackboard,
	tH:      Transform_Handle,
	raw_dt:  f32,
	n:       ^VG_Node,
	cur_uid: int,
	w:       ^World,
) {
	dom := _cp_domain_pkg(n)

	switch dom {
	case "phys":
		switch n.hot_proc_target {
		case "add_impulse":
			p_tgt := _cp_find_pin(n, "target", 1)
			p_imp := _cp_find_pin(n, "impulse", 2)
			if p_imp >= 0 {
				tgt := _cp_read_entity_or_self(g, bb, tH, raw_dt, n, p_tgt, 0, true)
				ims := _eval_node_input(g, bb, tH, raw_dt, n, p_imp, 0)
				is_vc := false
				if p_vc := _cp_find_pin(n, "is_vel_change", 3); p_vc >= 0 {
					vcs := _eval_node_input(g, bb, tH, raw_dt, n, p_vc, 0)
					is_vc = hot.slot_read_bool(&vcs)
				}
				visual_script_physics_add_impulse_runtime(tgt, hot.slot_read_vec3(&ims), is_vc)
			}
		case "set_velocity":
			tgt := _cp_read_entity_or_self(g, bb, tH, raw_dt, n, _cp_find_pin(n, "target", 1), 0, true)
			lvs := _eval_node_input(g, bb, tH, raw_dt, n, _cp_find_pin(n, "lin_vel", 2), 0)
			avs := _cp_find_pin(n, "ang_vel", 3) >= 0 ? _eval_node_input(g, bb, tH, raw_dt, n, _cp_find_pin(n, "ang_vel", 3), 0) : hot.Hot_Slot{}
			visual_script_physics_set_velocity_runtime(tgt, hot.slot_read_vec3(&lvs), hot.slot_read_vec3(&avs))
		case "add_force_at_point":
			tgt := _cp_read_entity_or_self(g, bb, tH, raw_dt, n, _cp_find_pin(n, "target", 1), 0, true)
			fs  := _eval_node_input(g, bb, tH, raw_dt, n, _cp_find_pin(n, "force", 2), 0)
			wps := _eval_node_input(g, bb, tH, raw_dt, n, _cp_find_pin(n, "world_point", 3), 0)
			dts := _eval_node_input(g, bb, tH, raw_dt, n, _cp_find_pin(n, "dt", 4), 0)
			visual_script_physics_add_force_at_point_runtime(tgt, hot.slot_read_vec3(&fs), hot.slot_read_vec3(&wps), hot.slot_read_f32(&dts))
		case "add_torque":
			tgt := _cp_read_entity_or_self(g, bb, tH, raw_dt, n, _cp_find_pin(n, "target", 1), 0, true)
			tqs := _eval_node_input(g, bb, tH, raw_dt, n, _cp_find_pin(n, "torque", 2), 0)
			dts := _eval_node_input(g, bb, tH, raw_dt, n, _cp_find_pin(n, "dt", 3), 0)
			visual_script_physics_add_torque_runtime(tgt, hot.slot_read_vec3(&tqs), hot.slot_read_f32(&dts))
		case "bind_on_hit":
			p_tgt := _cp_find_pin(n, "target", _cp_find_pin(n, "self", 1))
			p_tp  := _cp_find_pin(n, "target_proc", 2)
			if p_tp >= 0 {
				tgt := _cp_read_entity_or_self(g, bb, tH, raw_dt, n, p_tgt, 0, true)
				ps := _eval_node_input(g, bb, tH, raw_dt, n, p_tp, 0)
				tp_s := hot.slot_read_string(&ps)
				if tp_s == "" do tp_s, _ = _resolve_delegate_target_on_node(g, bb, tH, raw_dt, n, p_tp)
				if tp_s != "" do visual_script_bind_on_hit(tgt, tp_s)
			}
		case "unbind_on_hit":
			tgt := _cp_read_entity_or_self(g, bb, tH, raw_dt, n, _cp_find_pin(n, "target", _cp_find_pin(n, "self", 1)), 0, true)
			visual_script_unbind_on_hit(tgt)
		case "bind_on_overlap":
			p_tgt := _cp_find_pin(n, "target", _cp_find_pin(n, "self", 1))
			p_tp  := _cp_find_pin(n, "target_proc", 2)
			if p_tp >= 0 {
				tgt := _cp_read_entity_or_self(g, bb, tH, raw_dt, n, p_tgt, 0, true)
				ps := _eval_node_input(g, bb, tH, raw_dt, n, p_tp, 0)
				tp_s := hot.slot_read_string(&ps)
				if tp_s == "" do tp_s, _ = _resolve_delegate_target_on_node(g, bb, tH, raw_dt, n, p_tp)
				if tp_s != "" do visual_script_bind_on_overlap(tgt, tp_s)
			}
		case "unbind_on_overlap":
			tgt := _cp_read_entity_or_self(g, bb, tH, raw_dt, n, _cp_find_pin(n, "target", _cp_find_pin(n, "self", 1)), 0, true)
			visual_script_unbind_on_overlap(tgt)
		case "set_axis_locks":
			tgt := _cp_read_entity_or_self(g, bb, tH, raw_dt, n, _cp_find_pin(n, "target", 1), 0, true)
			ls  := _eval_node_input(g, bb, tH, raw_dt, n, _cp_find_pin(n, "locks", 2), 0)
			if _vs_physics_bridge.set_axis_locks != nil {
				_vs_physics_bridge.set_axis_locks(tgt, hot.slot_read_u8(&ls))
			}
		}
		return

	case "move":
		switch n.hot_proc_target {
		case "collide_and_slide":
			ign := _cp_read_entity_or_self(g, bb, tH, raw_dt, n, _cp_find_pin(n, "self", 1), 0, true)
			ps  := _eval_node_input(g, bb, tH, raw_dt, n, _cp_find_pin(n, "pos", 2), 0)
			vs  := _eval_node_input(g, bb, tH, raw_dt, n, _cp_find_pin(n, "vel", 3), 0)
			shs := _eval_node_input(g, bb, tH, raw_dt, n, _cp_find_pin(n, "shape", 4), 0)
			cfs := _eval_node_input(g, bb, tH, raw_dt, n, _cp_find_pin(n, "cfg", 5), 0)
			dts := _eval_node_input(g, bb, tH, raw_dt, n, _cp_find_pin(n, "dt", 6), 0)
			sh  := _cp_read_struct(&shs, hot.Move_Shape, {kind = .Capsule, radius = 0.35, half_height = 0.55})
			cfg := _cp_read_struct(&cfs, hot.Slide_Config, {max_bounces = 4, max_slope_deg = 45.0, channel_mask = hot.HOT_MASK_SOLID_MOVEMENT})
			sr  := visual_script_move_collide_slide_runtime(ign, hot.slot_read_vec3(&ps), hot.slot_read_vec3(&vs), sh, cfg, hot.slot_read_f32(&dts))
			if len(n.outputs) > 1 do _bb_set_live_pin(bb, cur_uid, 1, _cp_pack_struct_slot(sr))
		case "step_jump_timers":
			st_s := _eval_node_input(g, bb, tH, raw_dt, n, _cp_find_pin(n, "state", 1), 0)
			gr_s := _eval_node_input(g, bb, tH, raw_dt, n, _cp_find_pin(n, "grounded", 2), 0)
			jp_s := _eval_node_input(g, bb, tH, raw_dt, n, _cp_find_pin(n, "jump_pressed", 3), 0)
			cy_s := _eval_node_input(g, bb, tH, raw_dt, n, _cp_find_pin(n, "coyote_sec", 4), 0)
			bf_s := _eval_node_input(g, bb, tH, raw_dt, n, _cp_find_pin(n, "buffer_sec", 5), 0)
			dt_s := _eval_node_input(g, bb, tH, raw_dt, n, _cp_find_pin(n, "dt", 6), 0)
			should := false
			if st_s.pin_type == .Struct_Val && st_s.pass_mode == .By_Reference && st_s.ref_ptr != nil &&
			   st_s.byte_size >= u32(size_of(hot.Jump_Buffer_State)) {
				if valid_p, _ := hot.validate_raw_ptr(st_s.ref_ptr, align_of(hot.Jump_Buffer_State)); valid_p {
					j_ptr := (^hot.Jump_Buffer_State)(st_s.ref_ptr)
					should = move_pkg.step_jump_timers(j_ptr, hot.slot_read_bool(&gr_s), hot.slot_read_bool(&jp_s), hot.slot_read_f32(&cy_s), hot.slot_read_f32(&bf_s), hot.slot_read_f32(&dt_s))
				}
			}
			if len(n.outputs) > 1 do _bb_set_live_pin(bb, cur_uid, 1, {pin_type = .Bool, val_bool = should})
		}
		return

	case "csg":
		switch n.hot_proc_target {
		case "stamp_brush":
			wp := _eval_node_input(g, bb, tH, raw_dt, n, _cp_find_pin(n, "world_pos", 1), 0)
			rd := _eval_node_input(g, bb, tH, raw_dt, n, _cp_find_pin(n, "radius", 2), 0)
			im := _eval_node_input(g, bb, tH, raw_dt, n, _cp_find_pin(n, "impulse", 3), 0)
			cm := _eval_node_input(g, bb, tH, raw_dt, n, _cp_find_pin(n, "cut_mat_str", 4), 0)
			cnt := visual_script_csg_stamp_runtime(hot.slot_read_vec3(&wp), hot.slot_read_f32(&rd), hot.slot_read_f32(&im), hot.slot_read_string(&cm))
			if len(n.outputs) > 1 do _bb_set_live_pin(bb, cur_uid, 1, {pin_type = .Int, val_int = cnt})
		case "mesh_stamp":
			tgt := _cp_read_entity_or_self(g, bb, tH, raw_dt, n, _cp_find_pin(n, "target", 1), 0, false)
			sh  := _eval_node_input(g, bb, tH, raw_dt, n, _cp_find_pin(n, "shape", 2), 0)
			wp  := _eval_node_input(g, bb, tH, raw_dt, n, _cp_find_pin(n, "world_pos", 3), 0)
			wr  := _eval_node_input(g, bb, tH, raw_dt, n, _cp_find_pin(n, "world_rot", 4), 0)
			sz  := _eval_node_input(g, bb, tH, raw_dt, n, _cp_find_pin(n, "size", 5), 0)
			ql  := _eval_node_input(g, bb, tH, raw_dt, n, _cp_find_pin(n, "quality", 6), 0)
			cm  := _eval_node_input(g, bb, tH, raw_dt, n, _cp_find_pin(n, "cut_mat_str", 7), 0)
			cnt := visual_script_csg_mesh_stamp_runtime(tgt, hot.slot_read_u8(&sh), hot.slot_read_vec3(&wp), hot.slot_read_vec4(&wr), hot.slot_read_vec3(&sz), hot.slot_read_u8(&ql), hot.slot_read_string(&cm))
			if len(n.outputs) > 1 do _bb_set_live_pin(bb, cur_uid, 1, {pin_type = .Int, val_int = cnt})
		case "mesh_stamp_impact":
			tgt := _cp_read_entity_or_self(g, bb, tH, raw_dt, n, _cp_find_pin(n, "target", 1), 0, false)
			hp  := _eval_node_input(g, bb, tH, raw_dt, n, _cp_find_pin(n, "hit_pos", 2), 0)
			hn  := _eval_node_input(g, bb, tH, raw_dt, n, _cp_find_pin(n, "hit_normal", 3), 0)
			im  := _eval_node_input(g, bb, tH, raw_dt, n, _cp_find_pin(n, "impulse", 4), 0)
			rd  := _eval_node_input(g, bb, tH, raw_dt, n, _cp_find_pin(n, "radius", 5), 0)
			ql  := _eval_node_input(g, bb, tH, raw_dt, n, _cp_find_pin(n, "quality", 6), 0)
			cm  := _eval_node_input(g, bb, tH, raw_dt, n, _cp_find_pin(n, "cut_mat_str", 7), 0)
			cnt := visual_script_csg_mesh_stamp_impact_runtime(tgt, hot.slot_read_vec3(&hp), hot.slot_read_vec3(&hn), hot.slot_read_f32(&im), hot.slot_read_f32(&rd), hot.slot_read_u8(&ql), hot.slot_read_string(&cm))
			if len(n.outputs) > 1 do _bb_set_live_pin(bb, cur_uid, 1, {pin_type = .Int, val_int = cnt})
		case "stamp_entity":
			tgt := _cp_read_entity_or_self(g, bb, tH, raw_dt, n, _cp_find_pin(n, "target", 1), 0, true)
			wp  := _eval_node_input(g, bb, tH, raw_dt, n, _cp_find_pin(n, "world_pos", 2), 0)
			rd  := _eval_node_input(g, bb, tH, raw_dt, n, _cp_find_pin(n, "radius", 3), 0)
			im  := _eval_node_input(g, bb, tH, raw_dt, n, _cp_find_pin(n, "impulse", 4), 0)
			cm  := _eval_node_input(g, bb, tH, raw_dt, n, _cp_find_pin(n, "cut_mat_str", 5), 0)
			cnt := visual_script_csg_stamp_entity_runtime(tgt, hot.slot_read_vec3(&wp), hot.slot_read_f32(&rd), hot.slot_read_f32(&im), hot.slot_read_string(&cm))
			if len(n.outputs) > 1 do _bb_set_live_pin(bb, cur_uid, 1, {pin_type = .Int, val_int = cnt})
		case "slice_entity":
			tgt := _cp_read_entity_or_self(g, bb, tH, raw_dt, n, _cp_find_pin(n, "target", 1), 0, true)
			wp  := _eval_node_input(g, bb, tH, raw_dt, n, _cp_find_pin(n, "world_pos", 2), 0)
			pn  := _eval_node_input(g, bb, tH, raw_dt, n, _cp_find_pin(n, "plane_normal", 3), 0)
			sg  := _eval_node_input(g, bb, tH, raw_dt, n, _cp_find_pin(n, "split_gap", 4), 0)
			cm  := _eval_node_input(g, bb, tH, raw_dt, n, _cp_find_pin(n, "cut_mat_str", 5), 0)
			cnt := visual_script_csg_slice_entity_runtime(tgt, hot.slot_read_vec3(&wp), hot.slot_read_vec3(&pn), hot.slot_read_f32(&sg), hot.slot_read_string(&cm))
			if len(n.outputs) > 1 do _bb_set_live_pin(bb, cur_uid, 1, {pin_type = .Int, val_int = cnt})
		case "bend":
			wp := _eval_node_input(g, bb, tH, raw_dt, n, _cp_find_pin(n, "world_pos", 1), 0)
			hd := _eval_node_input(g, bb, tH, raw_dt, n, _cp_find_pin(n, "hit_dir", 2), 0)
			ba := _eval_node_input(g, bb, tH, raw_dt, n, _cp_find_pin(n, "beam_axis", 3), 0)
			rd := _eval_node_input(g, bb, tH, raw_dt, n, _cp_find_pin(n, "radius", 4), 0)
			ag := _eval_node_input(g, bb, tH, raw_dt, n, _cp_find_pin(n, "angle_rad", 5), 0)
			af := _eval_node_input(g, bb, tH, raw_dt, n, _cp_find_pin(n, "auto_fracture_rad", 6), 0)
			cnt, _ := visual_script_csg_bend_runtime(hot.slot_read_vec3(&wp), hot.slot_read_vec3(&hd), hot.slot_read_vec3(&ba), hot.slot_read_f32(&rd), hot.slot_read_f32(&ag), hot.slot_read_f32(&af))
			if len(n.outputs) > 1 do _bb_set_live_pin(bb, cur_uid, 1, {pin_type = .Int, val_int = cnt})
		case "dent":
			wp := _eval_node_input(g, bb, tH, raw_dt, n, _cp_find_pin(n, "world_pos", 1), 0)
			nm := _eval_node_input(g, bb, tH, raw_dt, n, _cp_find_pin(n, "normal", 2), 0)
			rd := _eval_node_input(g, bb, tH, raw_dt, n, _cp_find_pin(n, "radius", 3), 0)
			dp := _eval_node_input(g, bb, tH, raw_dt, n, _cp_find_pin(n, "depth", 4), 0)
			cnt := visual_script_csg_dent_runtime(hot.slot_read_vec3(&wp), hot.slot_read_vec3(&nm), hot.slot_read_f32(&rd), hot.slot_read_f32(&dp))
			if len(n.outputs) > 1 do _bb_set_live_pin(bb, cur_uid, 1, {pin_type = .Int, val_int = cnt})
		case "slice":
			wp := _eval_node_input(g, bb, tH, raw_dt, n, _cp_find_pin(n, "world_pos", 1), 0)
			pn := _eval_node_input(g, bb, tH, raw_dt, n, _cp_find_pin(n, "plane_normal", 2), 0)
			sg := _eval_node_input(g, bb, tH, raw_dt, n, _cp_find_pin(n, "split_gap", 3), 0)
			cm := _eval_node_input(g, bb, tH, raw_dt, n, _cp_find_pin(n, "cut_mat_str", 4), 0)
			cnt := visual_script_csg_slice_runtime(hot.slot_read_vec3(&wp), hot.slot_read_vec3(&pn), hot.slot_read_f32(&sg), hot.slot_read_string(&cm))
			if len(n.outputs) > 1 do _bb_set_live_pin(bb, cur_uid, 1, {pin_type = .Int, val_int = cnt})
		case "paint_damage_material":
			tgt := _cp_read_entity_or_self(g, bb, tH, raw_dt, n, _cp_find_pin(n, "target", 1), 0, true)
			ms  := _eval_node_input(g, bb, tH, raw_dt, n, _cp_find_pin(n, "mat_str", 2), 0)
			st  := _eval_node_input(g, bb, tH, raw_dt, n, _cp_find_pin(n, "strain_threshold", 3), 0)
			ok_p := visual_script_csg_paint_damage_mat_runtime(tgt, hot.slot_read_string(&ms), hot.slot_read_f32(&st))
			if len(n.outputs) > 1 do _bb_set_live_pin(bb, cur_uid, 1, {pin_type = .Bool, val_bool = ok_p})
		}
		return

	case "vfx":
		switch n.hot_proc_target {
		case "emitter_spawn":
			ent := _cp_read_entity_or_self(g, bb, tH, raw_dt, n, _cp_find_pin(n, "self", 1), 0, true)
			vs  := _eval_node_input(g, bb, tH, raw_dt, n, _cp_find_pin(n, "vfx_str", 2), 0)
			rt  := _eval_node_input(g, bb, tH, raw_dt, n, _cp_find_pin(n, "spawn_rate", 3), 0)
			bc  := _eval_node_input(g, bb, tH, raw_dt, n, _cp_find_pin(n, "burst_count", 4), 0)
			visual_script_vfx_spawn_runtime(ent, hot.slot_read_string(&vs), hot.slot_read_f32(&rt), hot.slot_read_int(&bc))
		case "emit_burst":
			tgt := _cp_read_entity_or_self(g, bb, tH, raw_dt, n, _cp_find_pin(n, "target", 1), 0, true)
			cnt := _eval_node_input(g, bb, tH, raw_dt, n, _cp_find_pin(n, "count", 2), 0)
			po  := _eval_node_input(g, bb, tH, raw_dt, n, _cp_find_pin(n, "pos_override", 3), 0)
			hpo := _eval_node_input(g, bb, tH, raw_dt, n, _cp_find_pin(n, "has_pos_override", 4), 0)
			gpu_vfx_emit_burst(tgt, hot.slot_read_int(&cnt), hot.slot_read_vec3(&po), hot.slot_read_bool(&hpo))
		case "set_rate":
			tgt := _cp_read_entity_or_self(g, bb, tH, raw_dt, n, _cp_find_pin(n, "target", 1), 0, true)
			rt  := _eval_node_input(g, bb, tH, raw_dt, n, _cp_find_pin(n, "spawn_rate", 2), 0)
			gpu_vfx_set_rate(tgt, hot.slot_read_f32(&rt))
		case "set_color":
			tgt := _cp_read_entity_or_self(g, bb, tH, raw_dt, n, _cp_find_pin(n, "target", 1), 0, true)
			cs  := _eval_node_input(g, bb, tH, raw_dt, n, _cp_find_pin(n, "color_start", 2), 0)
			ce  := _eval_node_input(g, bb, tH, raw_dt, n, _cp_find_pin(n, "color_end", 3), 0)
			gpu_vfx_set_color(tgt, hot.slot_read_vec4(&cs), hot.slot_read_vec4(&ce))
		case "set_attractor":
			tgt := _cp_read_entity_or_self(g, bb, tH, raw_dt, n, _cp_find_pin(n, "target", 1), 0, true)
			ap  := _eval_node_input(g, bb, tH, raw_dt, n, _cp_find_pin(n, "attractor_pos", 2), 0)
			st  := _eval_node_input(g, bb, tH, raw_dt, n, _cp_find_pin(n, "strength", 3), 0)
			gpu_vfx_set_attractor(tgt, hot.slot_read_vec3(&ap), hot.slot_read_f32(&st))
		case "set_wind":
			wd := _eval_node_input(g, bb, tH, raw_dt, n, _cp_find_pin(n, "wind", 1), 0)
			gpu_vfx_set_wind(hot.slot_read_vec3(&wd))
		case "bind_contact":
			tgt := _cp_read_entity_or_self(g, bb, tH, raw_dt, n, _cp_find_pin(n, "target", 1), 0, true)
			ps  := _eval_node_input(g, bb, tH, raw_dt, n, _cp_find_pin(n, "proc_name", 2), 0)
			gpu_vfx_bind_contact(tgt, hot.slot_read_string(&ps))
		case "spawn_on_entity_surface":
			tgt := _cp_read_entity_or_self(g, bb, tH, raw_dt, n, _cp_find_pin(n, "target", 1), 0, true)
			ow  := _eval_node_input(g, bb, tH, raw_dt, n, _cp_find_pin(n, "origin_world", 2), 0)
			pr  := _eval_node_input(g, bb, tH, raw_dt, n, _cp_find_pin(n, "preset_u8", 3), 0)
			sr  := _eval_node_input(g, bb, tH, raw_dt, n, _cp_find_pin(n, "spread_radius", 4), 0)
			out_h := gpu_vfx_spawn_on_entity_surface(tgt, hot.slot_read_vec3(&ow), GPU_VFX_Preset(hot.slot_read_u8(&pr)), hot.slot_read_f32(&sr))
			if len(n.outputs) > 1 do _bb_set_live_pin(bb, cur_uid, 1, {pin_type = .Entity, val_ent = transform_to_hot_entity(out_h)})
		case "water_add_ripple":
			we := _cp_read_entity_or_self(g, bb, tH, raw_dt, n, _cp_find_pin(n, "water_entity", 1), 0, true)
			wp := _eval_node_input(g, bb, tH, raw_dt, n, _cp_find_pin(n, "world_pos", 2), 0)
			st := _eval_node_input(g, bb, tH, raw_dt, n, _cp_find_pin(n, "strength", 3), 0)
			ok_r := water_surface_add_ripple(we, hot.slot_read_vec3(&wp), hot.slot_read_f32(&st))
			if len(n.outputs) > 1 do _bb_set_live_pin(bb, cur_uid, 1, {pin_type = .Bool, val_bool = ok_r})
		}
		return

	case "audio":
		switch n.hot_proc_target {
		case "play_spatial_3d":
			ent := _cp_read_entity_or_self(g, bb, tH, raw_dt, n, _cp_find_pin(n, "self", 1), 0, true)
			cs  := _eval_node_input(g, bb, tH, raw_dt, n, _cp_find_pin(n, "cue_str", 2), 0)
			wp  := _eval_node_input(g, bb, tH, raw_dt, n, _cp_find_pin(n, "world_pos", 3), 0)
			vl  := _eval_node_input(g, bb, tH, raw_dt, n, _cp_find_pin(n, "volume", 4), 0)
			pt  := _eval_node_input(g, bb, tH, raw_dt, n, _cp_find_pin(n, "pitch", 5), 0)
			visual_script_audio_play_3d_runtime(ent, hot.slot_read_string(&cs), hot.slot_read_vec3(&wp), hot.slot_read_f32(&vl), hot.slot_read_f32(&pt))
		case "set_bus_send":
			bn := _eval_node_input(g, bb, tH, raw_dt, n, _cp_find_pin(n, "bus_name", 1), 0)
			sl := _eval_node_input(g, bb, tH, raw_dt, n, _cp_find_pin(n, "send_level", 2), 0)
			lp := _eval_node_input(g, bb, tH, raw_dt, n, _cp_find_pin(n, "lowpass_hz", 3), 0)
			visual_script_audio_bus_send_runtime(hot.slot_read_string(&bn), hot.slot_read_f32(&sl), hot.slot_read_f32(&lp))
		case "play_2d":
			cs := _eval_node_input(g, bb, tH, raw_dt, n, _cp_find_pin(n, "cue_str", 1), 0)
			vl := _eval_node_input(g, bb, tH, raw_dt, n, _cp_find_pin(n, "volume", 2), 0)
			pt := _eval_node_input(g, bb, tH, raw_dt, n, _cp_find_pin(n, "pitch", 3), 0)
			bn := _eval_node_input(g, bb, tH, raw_dt, n, _cp_find_pin(n, "bus_name", 4), 0)
			lp := _eval_node_input(g, bb, tH, raw_dt, n, _cp_find_pin(n, "loop", 5), 0)
			vh := _vs_audio_bridge.play_2d != nil ? _vs_audio_bridge.play_2d(hot.slot_read_string(&cs), hot.slot_read_f32(&vl), hot.slot_read_f32(&pt), hot.slot_read_string(&bn), hot.slot_read_bool(&lp)) : u32(0)
			if len(n.outputs) > 1 do _bb_set_live_pin(bb, cur_uid, 1, {pin_type = .U32, val_u32 = vh})
		case "play_3d_handle":
			cs := _eval_node_input(g, bb, tH, raw_dt, n, _cp_find_pin(n, "cue_str", 1), 0)
			wp := _eval_node_input(g, bb, tH, raw_dt, n, _cp_find_pin(n, "world_pos", 2), 0)
			vl := _eval_node_input(g, bb, tH, raw_dt, n, _cp_find_pin(n, "volume", 3), 0)
			pt := _eval_node_input(g, bb, tH, raw_dt, n, _cp_find_pin(n, "pitch", 4), 0)
			bn := _eval_node_input(g, bb, tH, raw_dt, n, _cp_find_pin(n, "bus_name", 5), 0)
			lp := _eval_node_input(g, bb, tH, raw_dt, n, _cp_find_pin(n, "loop", 6), 0)
			vh := _vs_audio_bridge.play_3d_handle != nil ? _vs_audio_bridge.play_3d_handle(hot.slot_read_string(&cs), hot.slot_read_vec3(&wp), hot.slot_read_f32(&vl), hot.slot_read_f32(&pt), hot.slot_read_string(&bn), hot.slot_read_bool(&lp)) : u32(0)
			if len(n.outputs) > 1 do _bb_set_live_pin(bb, cur_uid, 1, {pin_type = .U32, val_u32 = vh})
		case "stop_voice":
			vs := _eval_node_input(g, bb, tH, raw_dt, n, _cp_find_pin(n, "voice", 1), 0)
			fm := _eval_node_input(g, bb, tH, raw_dt, n, _cp_find_pin(n, "fade_ms", 2), 0)
			if _vs_audio_bridge.stop_voice != nil do _vs_audio_bridge.stop_voice(hot.slot_read_u32(&vs), hot.slot_read_int(&fm))
		case "pause_voice":
			vs := _eval_node_input(g, bb, tH, raw_dt, n, _cp_find_pin(n, "voice", 1), 0)
			ps := _eval_node_input(g, bb, tH, raw_dt, n, _cp_find_pin(n, "paused", 2), 0)
			if _vs_audio_bridge.pause_voice != nil do _vs_audio_bridge.pause_voice(hot.slot_read_u32(&vs), hot.slot_read_bool(&ps))
		case "set_voice_pos":
			vs := _eval_node_input(g, bb, tH, raw_dt, n, _cp_find_pin(n, "voice", 1), 0)
			wp := _eval_node_input(g, bb, tH, raw_dt, n, _cp_find_pin(n, "world_pos", 2), 0)
			if _vs_audio_bridge.set_voice_pos != nil do _vs_audio_bridge.set_voice_pos(hot.slot_read_u32(&vs), hot.slot_read_vec3(&wp))
		case "set_voice_volume_pitch":
			vs := _eval_node_input(g, bb, tH, raw_dt, n, _cp_find_pin(n, "voice", 1), 0)
			vl := _eval_node_input(g, bb, tH, raw_dt, n, _cp_find_pin(n, "volume", 2), 0)
			pt := _eval_node_input(g, bb, tH, raw_dt, n, _cp_find_pin(n, "pitch", 3), 0)
			if _vs_audio_bridge.set_voice_vol_pitch != nil do _vs_audio_bridge.set_voice_vol_pitch(hot.slot_read_u32(&vs), hot.slot_read_f32(&vl), hot.slot_read_f32(&pt))
		}
		return

	case "scene":
		switch n.hot_proc_target {
		case "load":
			ps := _eval_node_input(g, bb, tH, raw_dt, n, _cp_find_pin(n, "scene_path", 1), 0)
			ok_l := script_scene_load(hot.slot_read_string(&ps))
			if len(n.outputs) > 1 do _bb_set_live_pin(bb, cur_uid, 1, {pin_type = .Bool, val_bool = ok_l})
		case "load_additive":
			ps := _eval_node_input(g, bb, tH, raw_dt, n, _cp_find_pin(n, "scene_path", 1), 0)
			ok_l := script_scene_load_additive(hot.slot_read_string(&ps))
			if len(n.outputs) > 1 do _bb_set_live_pin(bb, cur_uid, 1, {pin_type = .Bool, val_bool = ok_l})
		case "unload":
			ps := _eval_node_input(g, bb, tH, raw_dt, n, _cp_find_pin(n, "scene_path", 1), 0)
			ok_u := script_scene_unload(hot.slot_read_string(&ps))
			if len(n.outputs) > 1 do _bb_set_live_pin(bb, cur_uid, 1, {pin_type = .Bool, val_bool = ok_u})
		case "reload_active":
			ok_r := script_scene_reload_active()
			if len(n.outputs) > 1 do _bb_set_live_pin(bb, cur_uid, 1, {pin_type = .Bool, val_bool = ok_r})
		case "set_parent":
			ch := _cp_read_entity_or_self(g, bb, tH, raw_dt, n, _cp_find_pin(n, "child", 1), 0, true)
			pr := _cp_read_entity_or_self(g, bb, tH, raw_dt, n, _cp_find_pin(n, "parent", 2), 0, false)
			ok_p := false
			if w != nil && ch != {} && pool_valid(&w.transforms, Handle(ch)) && (pr == {} || pool_valid(&w.transforms, Handle(pr))) {
				transform_set_parent(ch, pr, -1, keep_world = true)
				ok_p = true
			}
			if len(n.outputs) > 1 do _bb_set_live_pin(bb, cur_uid, 1, {pin_type = .Bool, val_bool = ok_p})
		case "set_world_pos":
			tgt := _cp_read_entity_or_self(g, bb, tH, raw_dt, n, _cp_find_pin(n, "target", 1), 0, true)
			ps  := _eval_node_input(g, bb, tH, raw_dt, n, _cp_find_pin(n, "pos", 2), 0)
			if tgt != {} do transform_set_world_position(tgt, hot.slot_read_vec3(&ps))
		case "set_world_rot":
			tgt := _cp_read_entity_or_self(g, bb, tH, raw_dt, n, _cp_find_pin(n, "target", 1), 0, true)
			qs  := _eval_node_input(g, bb, tH, raw_dt, n, _cp_find_pin(n, "rot", 2), 0)
			if tgt != {} do transform_set_world_rotation(tgt, hot.slot_read_vec4(&qs))
		case "set_active":
			tgt := _cp_read_entity_or_self(g, bb, tH, raw_dt, n, _cp_find_pin(n, "target", 1), 0, true)
			ac  := _eval_node_input(g, bb, tH, raw_dt, n, _cp_find_pin(n, "active", 2), 0)
			if w != nil && tgt != {} {
				if tr := pool_get(&w.transforms, Handle(tgt)); tr != nil {
					tr.is_active = hot.slot_read_bool(&ac)
					wg_mark_transform_dirty(Handle(tgt))
				}
			}
		case "quit_game":
			script_quit_game()
		case "set_fullscreen":
			en := _eval_node_input(g, bb, tH, raw_dt, n, _cp_find_pin(n, "enabled", 1), 0)
			gfx.set_fullscreen(hot.slot_read_bool(&en))
		case "set_window_size":
			ws := _eval_node_input(g, bb, tH, raw_dt, n, _cp_find_pin(n, "width", 1), 0)
			hs := _eval_node_input(g, bb, tH, raw_dt, n, _cp_find_pin(n, "height", 2), 0)
			gfx.set_window_size(hot.slot_read_int(&ws), hot.slot_read_int(&hs))
		}
		return

	case "save":
		switch n.hot_proc_target {
		case "begin_slot":
			ss := _eval_node_input(g, bb, tH, raw_dt, n, _cp_find_pin(n, "slot_name", 1), 0)
			ok_s := script_save_begin_slot(hot.slot_read_string(&ss))
			if len(n.outputs) > 1 do _bb_set_live_pin(bb, cur_uid, 1, {pin_type = .Bool, val_bool = ok_s})
		case "commit_slot":
			ss := _eval_node_input(g, bb, tH, raw_dt, n, _cp_find_pin(n, "slot_name", 1), 0)
			ok_s := script_save_commit_slot(hot.slot_read_string(&ss))
			if len(n.outputs) > 1 do _bb_set_live_pin(bb, cur_uid, 1, {pin_type = .Bool, val_bool = ok_s})
		case "delete_slot":
			ss := _eval_node_input(g, bb, tH, raw_dt, n, _cp_find_pin(n, "slot_name", 1), 0)
			ok_s := script_save_delete_slot(hot.slot_read_string(&ss))
			if len(n.outputs) > 1 do _bb_set_live_pin(bb, cur_uid, 1, {pin_type = .Bool, val_bool = ok_s})
		case "set_int":
			ks := _eval_node_input(g, bb, tH, raw_dt, n, _cp_find_pin(n, "key", 1), 0)
			vs := _eval_node_input(g, bb, tH, raw_dt, n, _cp_find_pin(n, "val", 2), 0)
			script_save_set_int(hot.slot_read_string(&ks), hot.slot_read_i64(&vs))
		case "set_f32":
			ks := _eval_node_input(g, bb, tH, raw_dt, n, _cp_find_pin(n, "key", 1), 0)
			vs := _eval_node_input(g, bb, tH, raw_dt, n, _cp_find_pin(n, "val", 2), 0)
			script_save_set_f32(hot.slot_read_string(&ks), hot.slot_read_f32(&vs))
		case "set_bool":
			ks := _eval_node_input(g, bb, tH, raw_dt, n, _cp_find_pin(n, "key", 1), 0)
			vs := _eval_node_input(g, bb, tH, raw_dt, n, _cp_find_pin(n, "val", 2), 0)
			script_save_set_bool(hot.slot_read_string(&ks), hot.slot_read_bool(&vs))
		case "set_vec3":
			ks := _eval_node_input(g, bb, tH, raw_dt, n, _cp_find_pin(n, "key", 1), 0)
			vs := _eval_node_input(g, bb, tH, raw_dt, n, _cp_find_pin(n, "val", 2), 0)
			script_save_set_vec3(hot.slot_read_string(&ks), hot.slot_read_vec3(&vs))
		case "set_string":
			ks := _eval_node_input(g, bb, tH, raw_dt, n, _cp_find_pin(n, "key", 1), 0)
			vs := _eval_node_input(g, bb, tH, raw_dt, n, _cp_find_pin(n, "val", 2), 0)
			script_save_set_string(hot.slot_read_string(&ks), hot.slot_read_string(&vs))
		}
		return

	case "cam":
		api := hot_cartridge_api()
		switch n.hot_proc_target {
		case "set_active":
			tgt := _cp_read_entity_or_self(g, bb, tH, raw_dt, n, _cp_find_pin(n, "target", 1), 0, true)
			ok_c := api != nil && api.cam_set_active != nil && api.cam_set_active(transform_to_hot_entity(tgt))
			if len(n.outputs) > 1 do _bb_set_live_pin(bb, cur_uid, 1, {pin_type = .Bool, val_bool = ok_c})
		case "set_fov":
			tgt := _cp_read_entity_or_self(g, bb, tH, raw_dt, n, _cp_find_pin(n, "target", 1), 0, false)
			fs  := _eval_node_input(g, bb, tH, raw_dt, n, _cp_find_pin(n, "fov_deg", 2), 0)
			if api != nil && api.cam_set_fov != nil do api.cam_set_fov(transform_to_hot_entity(tgt), hot.slot_read_f32(&fs))
		case "add_shake":
			tr := _eval_node_input(g, bb, tH, raw_dt, n, _cp_find_pin(n, "trauma", 1), 0)
			du := _eval_node_input(g, bb, tH, raw_dt, n, _cp_find_pin(n, "duration", 2), 0)
			camera_add_shake(hot.slot_read_f32(&tr), hot.slot_read_f32(&du))
		case "set_cursor_locked":
			lk := _eval_node_input(g, bb, tH, raw_dt, n, _cp_find_pin(n, "locked", 1), 0)
			cursor_lock_set_script_override(hot.slot_read_bool(&lk))
		}
		return

	case "ui":
		switch n.hot_proc_target {
		case "set_text":
			tgt := _cp_read_entity_or_self(g, bb, tH, raw_dt, n, _cp_find_pin(n, "target", 1), 0, true)
			tx  := _eval_node_input(g, bb, tH, raw_dt, n, _cp_find_pin(n, "text", 2), 0)
			if _vs_ui_bridge.set_text != nil do _vs_ui_bridge.set_text(tgt, hot.slot_read_string(&tx))
		case "set_color":
			tgt := _cp_read_entity_or_self(g, bb, tH, raw_dt, n, _cp_find_pin(n, "target", 1), 0, true)
			co  := _eval_node_input(g, bb, tH, raw_dt, n, _cp_find_pin(n, "rgba", 2), 0)
			rgba := hot.slot_read_vec4(&co)
			if _, gr, _, ok_g := node_graphic(tgt); ok_g && gr != nil {
				gr.color = rgba
			} else if _vs_ui_bridge.set_color != nil {
				_vs_ui_bridge.set_color(tgt, rgba)
			}
		case "set_fill":
			tgt := _cp_read_entity_or_self(g, bb, tH, raw_dt, n, _cp_find_pin(n, "target", 1), 0, true)
			am  := _eval_node_input(g, bb, tH, raw_dt, n, _cp_find_pin(n, "amount", 2), 0)
			if _vs_ui_bridge.set_fill != nil do _vs_ui_bridge.set_fill(tgt, clamp(hot.slot_read_f32(&am), 0.0, 1.0))
		case "set_visible":
			tgt := _cp_read_entity_or_self(g, bb, tH, raw_dt, n, _cp_find_pin(n, "target", 1), 0, true)
			vs  := _eval_node_input(g, bb, tH, raw_dt, n, _cp_find_pin(n, "visible", 2), 0)
			if w != nil && tgt != {} {
				if tr := pool_get(&w.transforms, Handle(tgt)); tr != nil {
					tr.is_active = hot.slot_read_bool(&vs)
					wg_mark_transform_dirty(Handle(tgt))
				}
			}
		case "bind_on_click":
			tgt := _cp_read_entity_or_self(g, bb, tH, raw_dt, n, _cp_find_pin(n, "target", 1), 0, true)
			p_tp := _cp_find_pin(n, "target_proc", 2)
			if p_tp >= 0 && _vs_ui_bridge.bind_on_click != nil {
				ps := _eval_node_input(g, bb, tH, raw_dt, n, p_tp, 0)
				tp_s := hot.slot_read_string(&ps)
				if tp_s == "" do tp_s, _ = _resolve_delegate_target_on_node(g, bb, tH, raw_dt, n, p_tp)
				if tp_s != "" do _vs_ui_bridge.bind_on_click(tgt, tp_s)
			}
		case "unbind_on_click":
			tgt := _cp_read_entity_or_self(g, bb, tH, raw_dt, n, _cp_find_pin(n, "target", 1), 0, true)
			if _vs_ui_bridge.unbind_on_click != nil do _vs_ui_bridge.unbind_on_click(tgt)
		case "set_selected":
			tgt := _cp_read_entity_or_self(g, bb, tH, raw_dt, n, _cp_find_pin(n, "target", 1), 0, true)
			ui_set_selected(tgt)
		}
		return

	case "anim":
		switch n.hot_proc_target {
		case "play":
			tgt := _cp_read_entity_or_self(g, bb, tH, raw_dt, n, _cp_find_pin(n, "target", 1), 0, true)
			cs  := _eval_node_input(g, bb, tH, raw_dt, n, _cp_find_pin(n, "clip_or_state", 2), 0)
			fd  := _eval_node_input(g, bb, tH, raw_dt, n, _cp_find_pin(n, "fade_sec", 3), 0)
			ly  := _eval_node_input(g, bb, tH, raw_dt, n, _cp_find_pin(n, "layer", 4), 0)
			ok_p := _vs_anim_bridge.play != nil && _vs_anim_bridge.play(tgt, hot.slot_read_string(&cs), hot.slot_read_f32(&fd), hot.slot_read_int(&ly))
			if len(n.outputs) > 1 do _bb_set_live_pin(bb, cur_uid, 1, {pin_type = .Bool, val_bool = ok_p})
		case "stop":
			tgt := _cp_read_entity_or_self(g, bb, tH, raw_dt, n, _cp_find_pin(n, "target", 1), 0, true)
			ly  := _eval_node_input(g, bb, tH, raw_dt, n, _cp_find_pin(n, "layer", 2), 0)
			if _vs_anim_bridge.stop != nil do _vs_anim_bridge.stop(tgt, hot.slot_read_int(&ly))
		case "set_speed":
			tgt := _cp_read_entity_or_self(g, bb, tH, raw_dt, n, _cp_find_pin(n, "target", 1), 0, true)
			sp  := _eval_node_input(g, bb, tH, raw_dt, n, _cp_find_pin(n, "speed", 2), 0)
			if _vs_anim_bridge.set_speed != nil do _vs_anim_bridge.set_speed(tgt, hot.slot_read_f32(&sp))
		case "set_blend_param":
			tgt := _cp_read_entity_or_self(g, bb, tH, raw_dt, n, _cp_find_pin(n, "target", 1), 0, true)
			en  := _eval_node_input(g, bb, tH, raw_dt, n, _cp_find_pin(n, "entry_name", 2), 0)
			vl  := _eval_node_input(g, bb, tH, raw_dt, n, _cp_find_pin(n, "value", 3), 0)
			ok_b := _vs_anim_bridge.set_blend_param != nil && _vs_anim_bridge.set_blend_param(tgt, hot.slot_read_string(&en), hot.slot_read_f32(&vl))
			if len(n.outputs) > 1 do _bb_set_live_pin(bb, cur_uid, 1, {pin_type = .Bool, val_bool = ok_b})
		case "set_ik_target":
			tgt := _cp_read_entity_or_self(g, bb, tH, raw_dt, n, _cp_find_pin(n, "self", 1), 0, true)
			ef  := _eval_node_input(g, bb, tH, raw_dt, n, _cp_find_pin(n, "effector_name", 2), 0)
			wp  := _eval_node_input(g, bb, tH, raw_dt, n, _cp_find_pin(n, "world_pos", 3), 0)
			wt  := _eval_node_input(g, bb, tH, raw_dt, n, _cp_find_pin(n, "weight", 4), 0)
			visual_script_anim_ik_target_runtime(tgt, hot.slot_read_string(&ef), hot.slot_read_vec3(&wp), hot.slot_read_f32(&wt))
		case "play_sequence":
			tgt := _cp_read_entity_or_self(g, bb, tH, raw_dt, n, _cp_find_pin(n, "target", 1), 0, true)
			ok_q := _vs_anim_bridge.play_sequence != nil && _vs_anim_bridge.play_sequence(tgt)
			if len(n.outputs) > 1 do _bb_set_live_pin(bb, cur_uid, 1, {pin_type = .Bool, val_bool = ok_q})
		case "stop_sequence":
			tgt := _cp_read_entity_or_self(g, bb, tH, raw_dt, n, _cp_find_pin(n, "target", 1), 0, true)
			if _vs_anim_bridge.stop_sequence != nil do _vs_anim_bridge.stop_sequence(tgt)
		}
		return

	case "ai":
		switch n.hot_proc_target {
		case "find_path_move":
			tgt := _cp_read_entity_or_self(g, bb, tH, raw_dt, n, _cp_find_pin(n, "self", 1), 0, true)
			dst := _eval_node_input(g, bb, tH, raw_dt, n, _cp_find_pin(n, "dest", 2), 0)
			sp  := _eval_node_input(g, bb, tH, raw_dt, n, _cp_find_pin(n, "speed", 3), 0)
			ar  := _eval_node_input(g, bb, tH, raw_dt, n, _cp_find_pin(n, "arrival_dist", 4), 0)
			if w != nil && tgt != {} {
				if _, ag := transform_get_comp(tgt, NavMeshAgent); ag != nil {
					if sv := hot.slot_read_f32(&sp); sv > 0 do ag.speed = sv
					if av := hot.slot_read_f32(&ar); av > 0 do ag.stopping_distance = av
				}
			}
			ok_m := w != nil && nav_agent_set_destination(w, tgt, hot.slot_read_vec3(&dst))
			if len(n.outputs) > 1 do _bb_set_live_pin(bb, cur_uid, 1, {pin_type = .Bool, val_bool = ok_m})
		}
		return

	case "dbg":
		switch n.hot_proc_target {
		case "draw_line":
			va := _eval_node_input(g, bb, tH, raw_dt, n, _cp_find_pin(n, "a", 1), 0)
			vb := _eval_node_input(g, bb, tH, raw_dt, n, _cp_find_pin(n, "b", 2), 0)
			col := [4]f32{0, 1, 0, 1}
			dur := f32(0)
			if pc := _cp_find_pin(n, "color", 3); pc >= 0 { cs := _eval_node_input(g, bb, tH, raw_dt, n, pc, 0); col = hot.slot_read_vec4(&cs) }
			if pd := _cp_find_pin(n, "duration", 4); pd >= 0 { ds := _eval_node_input(g, bb, tH, raw_dt, n, pd, 0); dur = hot.slot_read_f32(&ds) }
			visual_script_debug_draw_line_runtime(hot.slot_read_vec3(&va), hot.slot_read_vec3(&vb), col, dur)
		case "draw_ray":
			vo := _eval_node_input(g, bb, tH, raw_dt, n, _cp_find_pin(n, "origin", 1), 0)
			vd := _eval_node_input(g, bb, tH, raw_dt, n, _cp_find_pin(n, "dir", 2), 0)
			lv := f32(1.0)
			col := [4]f32{1, 0.85, 0, 1}
			dur := f32(0)
			if pl := _cp_find_pin(n, "length", 3); pl >= 0 { ls := _eval_node_input(g, bb, tH, raw_dt, n, pl, 0); lv = hot.slot_read_f32(&ls) }
			if pc := _cp_find_pin(n, "color", 4); pc >= 0 { cs := _eval_node_input(g, bb, tH, raw_dt, n, pc, 0); col = hot.slot_read_vec4(&cs) }
			if pt := _cp_find_pin(n, "duration", 5); pt >= 0 { ts := _eval_node_input(g, bb, tH, raw_dt, n, pt, 0); dur = hot.slot_read_f32(&ts) }
			visual_script_debug_draw_ray_runtime(hot.slot_read_vec3(&vo), hot.slot_read_vec3(&vd), lv, col, dur)
		case "draw_sphere":
			vc := _eval_node_input(g, bb, tH, raw_dt, n, _cp_find_pin(n, "center", 1), 0)
			vr := _eval_node_input(g, bb, tH, raw_dt, n, _cp_find_pin(n, "radius", 2), 0)
			col := [4]f32{0, 0.85, 1, 1}
			dur := f32(0)
			if pk := _cp_find_pin(n, "color", 3); pk >= 0 { ks := _eval_node_input(g, bb, tH, raw_dt, n, pk, 0); col = hot.slot_read_vec4(&ks) }
			if pt := _cp_find_pin(n, "duration", 4); pt >= 0 { ts := _eval_node_input(g, bb, tH, raw_dt, n, pt, 0); dur = hot.slot_read_f32(&ts) }
			visual_script_debug_draw_sphere_runtime(hot.slot_read_vec3(&vc), hot.slot_read_f32(&vr), col, dur)
		case "draw_box":
			vc := _eval_node_input(g, bb, tH, raw_dt, n, _cp_find_pin(n, "center", 1), 0)
			vs := _eval_node_input(g, bb, tH, raw_dt, n, _cp_find_pin(n, "size", 2), 0)
			col := [4]f32{1, 0.5, 0, 1}
			dur := f32(0)
			if pk := _cp_find_pin(n, "color", 3); pk >= 0 { ks := _eval_node_input(g, bb, tH, raw_dt, n, pk, 0); col = hot.slot_read_vec4(&ks) }
			if pt := _cp_find_pin(n, "duration", 4); pt >= 0 { ts := _eval_node_input(g, bb, tH, raw_dt, n, pt, 0); dur = hot.slot_read_f32(&ts) }
			visual_script_debug_draw_box_runtime(hot.slot_read_vec3(&vc), hot.slot_read_vec3(&vs), col, dur)
		case "draw_capsule":
			va := _eval_node_input(g, bb, tH, raw_dt, n, _cp_find_pin(n, "a", 1), 0)
			vb := _eval_node_input(g, bb, tH, raw_dt, n, _cp_find_pin(n, "b", 2), 0)
			vr := _eval_node_input(g, bb, tH, raw_dt, n, _cp_find_pin(n, "radius", 3), 0)
			col := [4]f32{0.8, 0.4, 1, 1}
			dur := f32(0)
			if pk := _cp_find_pin(n, "color", 4); pk >= 0 { ks := _eval_node_input(g, bb, tH, raw_dt, n, pk, 0); col = hot.slot_read_vec4(&ks) }
			if pt := _cp_find_pin(n, "duration", 5); pt >= 0 { ts := _eval_node_input(g, bb, tH, raw_dt, n, pt, 0); dur = hot.slot_read_f32(&ts) }
			visual_script_debug_draw_capsule_runtime(hot.slot_read_vec3(&va), hot.slot_read_vec3(&vb), hot.slot_read_f32(&vr), col, dur)
		}
		return
	}

	switch n.hot_proc_target {
	case "print", "printf":
		p_msg := _cp_find_pin(n, "msg", _cp_find_pin(n, "fmt_str", 1))
		if p_msg >= 0 {
			ms := _eval_node_input(g, bb, tH, raw_dt, n, p_msg, 0)
			to_scr := true
			to_log := true
			dur    := f32(3.0)
			col    := [3]u8{51, 219, 255}
			if p_s := _cp_find_pin(n, "to_screen", -1); p_s >= 0 { sv := _eval_node_input(g, bb, tH, raw_dt, n, p_s, 0); to_scr = hot.slot_read_bool(&sv) }
			if p_l := _cp_find_pin(n, "to_log", -1); p_l >= 0    { lv := _eval_node_input(g, bb, tH, raw_dt, n, p_l, 0); to_log = hot.slot_read_bool(&lv) }
			if p_d := _cp_find_pin(n, "duration", -1); p_d >= 0  { dv := _eval_node_input(g, bb, tH, raw_dt, n, p_d, 0); dur = hot.slot_read_f32(&dv) }
			if p_c := _cp_find_pin(n, "color", -1); p_c >= 0 {
				cv := _eval_node_input(g, bb, tH, raw_dt, n, p_c, 0)
				col = vg_vec3_to_rgb_u8(cv.pin_type == .Vec4 ? [3]f32{cv.val_vec4.x, cv.val_vec4.y, cv.val_vec4.z} : hot.slot_read_vec3(&cv))
			}
			if to_scr || to_log {
				print_screen(hot.slot_read_string(&ms), to_scr ? dur : 0, col, 0, to_log)
			}
		}
	case "print_3d":
		p_msg := _cp_find_pin(n, "msg", 1)
		p_pos := _cp_find_pin(n, "world_pos", 2)
		if p_msg >= 0 && p_pos >= 0 {
			ms := _eval_node_input(g, bb, tH, raw_dt, n, p_msg, 0)
			ps := _eval_node_input(g, bb, tH, raw_dt, n, p_pos, 0)
			col := [3]u8{255, 235, 89}
			if p_c := _cp_find_pin(n, "color", -1); p_c >= 0 {
				cv := _eval_node_input(g, bb, tH, raw_dt, n, p_c, 0)
				col = vg_vec3_to_rgb_u8(cv.pin_type == .Vec4 ? [3]f32{cv.val_vec4.x, cv.val_vec4.y, cv.val_vec4.z} : hot.slot_read_vec3(&cv))
			}
			print_world_3d(hot.slot_read_string(&ms), hot.slot_read_vec3(&ps), 3.0, col, 1.0, 0, true)
		}
	case "log_info", "log_warn", "log_error":
		p_msg := _cp_find_pin(n, "msg", 1)
		if p_msg >= 0 {
			ms := _eval_node_input(g, bb, tH, raw_dt, n, p_msg, 0)
			print_screen(hot.slot_read_string(&ms), 0, {255, 255, 255}, 0, true)
		}
	case "emit_event", "emit_gameplay_event":
		p_tag := _cp_find_pin(n, "tag_name", 1)
		if p_tag >= 0 {
			ts := _eval_node_input(g, bb, tH, raw_dt, n, p_tag, 0)
			sender := _cp_read_entity_or_self(g, bb, tH, raw_dt, n, _cp_find_pin(n, "sender", 2), 0, true)
			target := _cp_read_entity_or_self(g, bb, tH, raw_dt, n, _cp_find_pin(n, "target", 3), 0, false)
			vec := [4]f32{}
			if p_v := _cp_find_pin(n, "vec", 4); p_v >= 0 {
				vs := _eval_node_input(g, bb, tH, raw_dt, n, p_v, 0)
				vec = vs.pin_type == .Vec3 ? [4]f32{vs.val_vec3.x, vs.val_vec3.y, vs.val_vec3.z, 0} : hot.slot_read_vec4(&vs)
			}
			flags := u32(0)
			if p_f := _cp_find_pin(n, "flags", 5); p_f >= 0 {
				fs := _eval_node_input(g, bb, tH, raw_dt, n, p_f, 0)
				flags = hot.slot_read_u32(&fs)
			}
			out_tag := gameplay_event_emit(hot.slot_read_string(&ts), sender, target, vec, flags)
			if len(n.outputs) > 1 {
				_bb_set_live_pin(bb, cur_uid, 1, {pin_type = .Gameplay_Tag, val_u32 = u32(out_tag)})
			}
		}
	case "bind_on_event", "bind_on_gameplay_event":
		p_lst := _cp_find_pin(n, "listener", 1)
		p_tag := _cp_find_pin(n, "tag_prefix", 2)
		p_tgt := _cp_find_pin(n, "target_proc", 3)
		if p_tgt >= 0 {
			lst := _cp_read_entity_or_self(g, bb, tH, raw_dt, n, p_lst, 0, true)
			tag_s := ""
			if p_tag >= 0 {
				ts := _eval_node_input(g, bb, tH, raw_dt, n, p_tag, 0)
				tag_s = hot.slot_read_string(&ts)
			}
			ps := _eval_node_input(g, bb, tH, raw_dt, n, p_tgt, 0)
			tp_s := hot.slot_read_string(&ps)
			if tp_s == "" do tp_s, _ = _resolve_delegate_target_on_node(g, bb, tH, raw_dt, n, p_tgt)
			if tp_s != "" do gameplay_event_bind(lst, tag_s, tp_s)
		}
	case "unbind_on_event", "unbind_on_gameplay_event":
		lst := _cp_read_entity_or_self(g, bb, tH, raw_dt, n, _cp_find_pin(n, "listener", 1), 0, true)
		tag_s := ""
		if p_tag := _cp_find_pin(n, "tag_prefix", 2); p_tag >= 0 {
			ts := _eval_node_input(g, bb, tH, raw_dt, n, p_tag, 0)
			tag_s = hot.slot_read_string(&ts)
		}
		gameplay_event_unbind(lst, tag_s)
	case "subscribe_delegate", "bind_delegate_listener":
		p_em := _cp_find_pin(n, "emitter", 1)
		p_dn := _cp_find_pin(n, "delegate_name", 2)
		p_ls := _cp_find_pin(n, "listener", 3)
		p_tp := _cp_find_pin(n, "target_proc", 4)
		if p_dn >= 0 && p_tp >= 0 {
			em := _cp_read_entity_or_self(g, bb, tH, raw_dt, n, p_em, 0, true)
			ls := _cp_read_entity_or_self(g, bb, tH, raw_dt, n, p_ls, 0, true)
			ds := _eval_node_input(g, bb, tH, raw_dt, n, p_dn, 0)
			ps := _eval_node_input(g, bb, tH, raw_dt, n, p_tp, 0)
			tp_s := hot.slot_read_string(&ps)
			if tp_s == "" do tp_s, _ = _resolve_delegate_target_on_node(g, bb, tH, raw_dt, n, p_tp)
			visual_script_bind_custom_delegate_runtime(em, hot.slot_read_string(&ds), tp_s, 0, ls)
		}
	case "unsubscribe_delegate", "unbind_delegate_listener":
		p_em := _cp_find_pin(n, "emitter", 1)
		p_dn := _cp_find_pin(n, "delegate_name", 2)
		p_ls := _cp_find_pin(n, "listener", 3)
		if p_dn >= 0 {
			em := _cp_read_entity_or_self(g, bb, tH, raw_dt, n, p_em, 0, true)
			ls := _cp_read_entity_or_self(g, bb, tH, raw_dt, n, p_ls, 0, true)
			ds := _eval_node_input(g, bb, tH, raw_dt, n, p_dn, 0)
			visual_script_unbind_custom_delegate_runtime(em, hot.slot_read_string(&ds), ls)
		}
	case "add_tag":
		p_tgt := _cp_find_pin(n, "target", _cp_find_pin(n, "self", 1))
		p_tag := _cp_find_pin(n, "tag_name", 2)
		if p_tag >= 0 {
			tgt := _cp_read_entity_or_self(g, bb, tH, raw_dt, n, p_tgt, 0, true)
			ts  := _eval_node_input(g, bb, tH, raw_dt, n, p_tag, 0)
			gt  := transform_add_tag_name(tgt, hot.slot_read_string(&ts))
			if len(n.outputs) > 1 {
				_bb_set_live_pin(bb, cur_uid, 1, {pin_type = .Gameplay_Tag, val_u32 = u32(gt)})
			}
		}
	case "remove_tag":
		p_tgt := _cp_find_pin(n, "target", _cp_find_pin(n, "self", 1))
		p_tag := _cp_find_pin(n, "tag_name", 2)
		if p_tag >= 0 {
			tgt := _cp_read_entity_or_self(g, bb, tH, raw_dt, n, p_tgt, 0, true)
			ts  := _eval_node_input(g, bb, tH, raw_dt, n, p_tag, 0)
			ok_r := transform_remove_tag_name(tgt, hot.slot_read_string(&ts))
			if len(n.outputs) > 1 {
				_bb_set_live_pin(bb, cur_uid, 1, {pin_type = .Bool, val_bool = ok_r})
			}
		}
	case "destroy_entity":
		tgt := _cp_read_entity_or_self(g, bb, tH, raw_dt, n, _cp_find_pin(n, "target", 1), 0, true)
		visual_script_destroy_entity_runtime(tgt)
	case "bind_input", "bind_input_u32", "bind_input_self_u32", "bind_action":
		p_act := _cp_find_pin(n, "action_name", 1)
		p_tgt := _cp_find_pin(n, "target_proc", 2)
		if p_act >= 0 && p_tgt >= 0 {
			as := _eval_node_input(g, bb, tH, raw_dt, n, p_act, 0)
			ts := _eval_node_input(g, bb, tH, raw_dt, n, p_tgt, 0)
			act_s := hot.slot_read_string(&as)
			tp_s  := hot.slot_read_string(&ts)
			if tp_s == "" {
				tp_s, _ = _resolve_delegate_target_on_node(g, bb, tH, raw_dt, n, p_tgt)
			}
			tuid := 0
			if pn := vg_find_custom_proc_node(g, tp_s); pn != nil do tuid = pn.uid
			edge := hot.Hot_Trigger_Edge.Pressed
			if p_ed := _cp_find_pin(n, "edge", _cp_find_pin(n, "trigger", -1)); p_ed >= 0 {
				ev := _eval_node_input(g, bb, tH, raw_dt, n, p_ed, 0)
				edge = hot.Hot_Trigger_Edge(clamp(hot.slot_read_int(&ev), 0, 3))
			}
			prio := 1
			if p_pr := _cp_find_pin(n, "priority", -1); p_pr >= 0 {
				pv := _eval_node_input(g, bb, tH, raw_dt, n, p_pr, 0)
				prio = int(hot.slot_read_int(&pv))
			}
			smask := u32(0)
			if p_mk := _cp_find_pin(n, "mask", _cp_find_pin(n, "state_mask", -1)); p_mk >= 0 {
				mv := _eval_node_input(g, bb, tH, raw_dt, n, p_mk, 0)
				smask = u32(hot.slot_read_int(&mv))
			}
			pt_flag := false
			if p_pt := _cp_find_pin(n, "passthrough", -1); p_pt >= 0 {
				ptv := _eval_node_input(g, bb, tH, raw_dt, n, p_pt, 0)
				pt_flag = hot.slot_read_bool(&ptv)
			} else if p_co := _cp_find_pin(n, "consume", -1); p_co >= 0 {
				cov := _eval_node_input(g, bb, tH, raw_dt, n, p_co, 0)
				pt_flag = !hot.slot_read_bool(&cov)
			}
			bind_ent := _cp_read_entity_or_self(g, bb, tH, raw_dt, n, _cp_find_pin(n, "self", -1), 0, true)
			h := hot_input_bind(bind_ent, act_s, tp_s, edge, prio, smask, pt_flag, tuid)
			if len(n.outputs) > 1 {
				_bb_set_live_pin(bb, cur_uid, 1, {pin_type = .Int64, val_i64 = i64(h)})
			}
		}
	case "bind_move", "bind_look":
		is_look := n.hot_proc_target == "bind_look"
		p_tgt := _cp_find_pin(n, "target_proc", 1)
		if p_tgt >= 0 {
			ts := _eval_node_input(g, bb, tH, raw_dt, n, p_tgt, 0)
			tp_s := hot.slot_read_string(&ts)
			if tp_s == "" {
				tp_s, _ = _resolve_delegate_target_on_node(g, bb, tH, raw_dt, n, p_tgt)
			}
			tuid := 0
			if pn := vg_find_custom_proc_node(g, tp_s); pn != nil do tuid = pn.uid
			prio := 1
			if p_pr := _cp_find_pin(n, "priority", -1); p_pr >= 0 {
				pv := _eval_node_input(g, bb, tH, raw_dt, n, p_pr, 0)
				prio = int(hot.slot_read_int(&pv))
			}
			smask := u32(0)
			if p_mk := _cp_find_pin(n, "mask", _cp_find_pin(n, "state_mask", -1)); p_mk >= 0 {
				mv := _eval_node_input(g, bb, tH, raw_dt, n, p_mk, 0)
				smask = u32(hot.slot_read_int(&mv))
			}
			pt_flag := false
			if p_pt := _cp_find_pin(n, "passthrough", -1); p_pt >= 0 {
				ptv := _eval_node_input(g, bb, tH, raw_dt, n, p_pt, 0)
				pt_flag = hot.slot_read_bool(&ptv)
			}
			bind_ent := _cp_read_entity_or_self(g, bb, tH, raw_dt, n, _cp_find_pin(n, "self", -1), 0, true)
			h := hot_input_bind_vector(bind_ent, is_look, tp_s, prio, smask, pt_flag, tuid)
			if len(n.outputs) > 1 {
				_bb_set_live_pin(bb, cur_uid, 1, {pin_type = .Int64, val_i64 = i64(h)})
			}
		}
	case "bind_delegate":
		p_dn := _cp_find_pin(n, "delegate_name", 1)
		p_tp := _cp_find_pin(n, "target_proc", 2)
		if p_dn >= 0 && p_tp >= 0 {
			ds := _eval_node_input(g, bb, tH, raw_dt, n, p_dn, 0)
			ts := _eval_node_input(g, bb, tH, raw_dt, n, p_tp, 0)
			tp_s := hot.slot_read_string(&ts)
			tuid := 0
			if pn := vg_find_custom_proc_node(g, tp_s); pn != nil do tuid = pn.uid
			visual_script_bind_custom_delegate_runtime(tH, hot.slot_read_string(&ds), tp_s, tuid)
		}
	case "broadcast_delegate":
		p_dn := _cp_find_pin(n, "delegate_name", 1)
		p_pl := _cp_find_pin(n, "payload_f32", -1)
		if p_dn >= 0 {
			ds := _eval_node_input(g, bb, tH, raw_dt, n, p_dn, 0)
			pay := f32(0)
			if p_pl >= 0 {
				ps := _eval_node_input(g, bb, tH, raw_dt, n, p_pl, 0)
				pay = hot.slot_read_f32(&ps)
			}
			visual_script_broadcast_custom_delegate_runtime(tH, hot.slot_read_string(&ds), pay)
		}
	case "set_mask":
		p_mk := _cp_find_pin(n, "mask", 1)
		if p_mk >= 0 {
			mv := _eval_node_input(g, bb, tH, raw_dt, n, p_mk, 0)
			hot_input_set_mask(tH, u32(hot.slot_read_int(&mv)))
		}
	case "rebind_action_key":
		as := _eval_node_input(g, bb, tH, raw_dt, n, _cp_find_pin(n, "action_name", 1), 0)
		ks := _eval_node_input(g, bb, tH, raw_dt, n, _cp_find_pin(n, "key_code", 2), 0)
		id, ok_a := input_action_find_by_name(hot.slot_read_string(&as))
		kc := hot.slot_read_int(&ks)
		ok_r := ok_a && id != 0 && kc >= 0 && kc <= 65535 && input_action_set_chord(id, 0, Input_Chord{code = u16(kc), kind = .Key}, persist = false)
		if len(n.outputs) > 1 do _bb_set_live_pin(bb, cur_uid, 1, {pin_type = .Bool, val_bool = ok_r})
	case "set_comp_f32", "set_comp_bool", "set_comp_int", "set_comp_vec3", "set_comp_vec4", "set_comp_string":
		tgt := _cp_read_entity_or_self(g, bb, tH, raw_dt, n, _cp_find_pin(n, "target", 1), 0, true)
		cs  := _eval_node_input(g, bb, tH, raw_dt, n, _cp_find_pin(n, "comp_name", 2), 0)
		fs  := _eval_node_input(g, bb, tH, raw_dt, n, _cp_find_pin(n, "field_name", 3), 0)
		vs  := _eval_node_input(g, bb, tH, raw_dt, n, _cp_find_pin(n, "val", 4), 0)
		ok_s := component_set_field_slot(tgt, hot.slot_read_string(&cs), hot.slot_read_string(&fs), &vs)
		if len(n.outputs) > 1 do _bb_set_live_pin(bb, cur_uid, 1, {pin_type = .Bool, val_bool = ok_s})
	case "set_pos":
		p_ent := _cp_find_pin(n, "e", _cp_find_pin(n, "self", 1))
		p_pos := _cp_find_pin(n, "p", _cp_find_pin(n, "pos", 2))
		if p_pos >= 0 && w != nil {
			ent := _cp_read_entity_or_self(g, bb, tH, raw_dt, n, p_ent, 0, true)
			pv := _eval_node_input(g, bb, tH, raw_dt, n, p_pos, 0)
			if tr := pool_get(&w.transforms, Handle(ent)); tr != nil {
				tr.position = hot.slot_read_vec3(&pv)
			}
		}
	case "debug_draw_line":
		pa := _cp_find_pin(n, "a", 1)
		pb := _cp_find_pin(n, "b", 2)
		if pa >= 0 && pb >= 0 {
			va := _eval_node_input(g, bb, tH, raw_dt, n, pa, 0)
			vb := _eval_node_input(g, bb, tH, raw_dt, n, pb, 0)
			col := [4]f32{0, 1, 0, 1}
			dur := f32(0)
			if pc := _cp_find_pin(n, "color", 3); pc >= 0 { cs := _eval_node_input(g, bb, tH, raw_dt, n, pc, 0); col = hot.slot_read_vec4(&cs) }
			if pd := _cp_find_pin(n, "duration", 4); pd >= 0 { ds := _eval_node_input(g, bb, tH, raw_dt, n, pd, 0); dur = hot.slot_read_f32(&ds) }
			visual_script_debug_draw_line_runtime(hot.slot_read_vec3(&va), hot.slot_read_vec3(&vb), col, dur)
		}
	case "debug_draw_ray":
		po := _cp_find_pin(n, "origin", 1)
		pd := _cp_find_pin(n, "dir", 2)
		if po >= 0 && pd >= 0 {
			vo := _eval_node_input(g, bb, tH, raw_dt, n, po, 0)
			vd := _eval_node_input(g, bb, tH, raw_dt, n, pd, 0)
			l_v := f32(1.0)
			col := [4]f32{1, 0.85, 0, 1}
			dur := f32(0)
			if pl := _cp_find_pin(n, "length", 3); pl >= 0 { ls := _eval_node_input(g, bb, tH, raw_dt, n, pl, 0); l_v = hot.slot_read_f32(&ls) }
			if pc := _cp_find_pin(n, "color", 4); pc >= 0 { cs := _eval_node_input(g, bb, tH, raw_dt, n, pc, 0); col = hot.slot_read_vec4(&cs) }
			if pt := _cp_find_pin(n, "duration", 5); pt >= 0 { ts := _eval_node_input(g, bb, tH, raw_dt, n, pt, 0); dur = hot.slot_read_f32(&ts) }
			visual_script_debug_draw_ray_runtime(hot.slot_read_vec3(&vo), hot.slot_read_vec3(&vd), l_v, col, dur)
		}
	case "debug_draw_sphere":
		pc := _cp_find_pin(n, "center", 1)
		pr := _cp_find_pin(n, "radius", 2)
		if pc >= 0 && pr >= 0 {
			vc := _eval_node_input(g, bb, tH, raw_dt, n, pc, 0)
			vr := _eval_node_input(g, bb, tH, raw_dt, n, pr, 0)
			col := [4]f32{0, 0.85, 1, 1}
			dur := f32(0)
			if pk := _cp_find_pin(n, "color", 3); pk >= 0 { ks := _eval_node_input(g, bb, tH, raw_dt, n, pk, 0); col = hot.slot_read_vec4(&ks) }
			if pt := _cp_find_pin(n, "duration", 4); pt >= 0 { ts := _eval_node_input(g, bb, tH, raw_dt, n, pt, 0); dur = hot.slot_read_f32(&ts) }
			visual_script_debug_draw_sphere_runtime(hot.slot_read_vec3(&vc), hot.slot_read_f32(&vr), col, dur)
		}
	case "debug_draw_box":
		pc := _cp_find_pin(n, "center", 1)
		ps := _cp_find_pin(n, "size", 2)
		if pc >= 0 && ps >= 0 {
			vc := _eval_node_input(g, bb, tH, raw_dt, n, pc, 0)
			vs := _eval_node_input(g, bb, tH, raw_dt, n, ps, 0)
			col := [4]f32{1, 0.5, 0, 1}
			dur := f32(0)
			if pk := _cp_find_pin(n, "color", 3); pk >= 0 { ks := _eval_node_input(g, bb, tH, raw_dt, n, pk, 0); col = hot.slot_read_vec4(&ks) }
			if pt := _cp_find_pin(n, "duration", 4); pt >= 0 { ts := _eval_node_input(g, bb, tH, raw_dt, n, pt, 0); dur = hot.slot_read_f32(&ts) }
			visual_script_debug_draw_box_runtime(hot.slot_read_vec3(&vc), hot.slot_read_vec3(&vs), col, dur)
		}
	case "debug_draw_capsule":
		pa := _cp_find_pin(n, "a", 1)
		pb := _cp_find_pin(n, "b", 2)
		pr := _cp_find_pin(n, "radius", 3)
		if pa >= 0 && pb >= 0 && pr >= 0 {
			va := _eval_node_input(g, bb, tH, raw_dt, n, pa, 0)
			vb := _eval_node_input(g, bb, tH, raw_dt, n, pb, 0)
			vr := _eval_node_input(g, bb, tH, raw_dt, n, pr, 0)
			col := [4]f32{0.8, 0.4, 1, 1}
			dur := f32(0)
			if pk := _cp_find_pin(n, "color", 4); pk >= 0 { ks := _eval_node_input(g, bb, tH, raw_dt, n, pk, 0); col = hot.slot_read_vec4(&ks) }
			if pt := _cp_find_pin(n, "duration", 5); pt >= 0 { ts := _eval_node_input(g, bb, tH, raw_dt, n, pt, 0); dur = hot.slot_read_f32(&ts) }
			visual_script_debug_draw_capsule_runtime(hot.slot_read_vec3(&va), hot.slot_read_vec3(&vb), hot.slot_read_f32(&vr), col, dur)
		}
	}
}

// Evaluates any `.Event_On_Gameplay_Event` entry nodes in `g` whose tag filter matches `ev.tag`.
vg_eval_gameplay_event_nodes_live :: proc(
	g:      ^Visual_Graph,
	bb:     ^VG_Runtime_Blackboard,
	tH:     Transform_Handle,
	raw_dt: f32,
	ev:     hot.Hot_Gameplay_Event,
) -> bool {
	if g == nil || bb == nil do return false
	w_ev := ctx_world()
	ev_was_valid := w_ev != nil && pool_valid(&w_ev.transforms, Handle(tH))
	fired := false
	for n in g.nodes {
		if ev_was_valid && !pool_valid(&w_ev.transforms, Handle(tH)) do break
		if n.kind != .Event_On_Gameplay_Event || !n.enabled do continue
		if n.action_name != "" {
			ft, found := gameplay_tag_find(n.action_name)
			if !found || !gameplay_tag_matches(ev.tag, ft) do continue
		}
		if !fired {
			vg_sync_blackboard(g, bb)
			bb.last_event_sender    = ev.sender.generation != 0 ? hot_entity_to_transform(ev.sender) : Transform_Handle{}
			bb.last_event_target    = ev.target.generation != 0 ? hot_entity_to_transform(ev.target) : Transform_Handle{}
			bb.last_event_tag       = ev.tag
			bb.last_event_vec       = ev.vec
			bb.last_event_flags     = ev.flags
			bb.trigger_other_entity = bb.last_event_sender
		}
		prev_ent := hot.set_current_entity(transform_to_hot_entity(tH))
		_vg_eval_entry_sandboxed(g, bb, tH, raw_dt, n.uid)
		_ = hot.set_current_entity(prev_ent)
		fired = true
	}
	return fired
}

// Evaluates `Event_Tick` in Tier-1 Safe In-RAM Mode (`0.00 ms` when `Event_Tick` is absent!)
// behind the Wolf Guard assertion + VEH sandbox so faulting live graphs trip cleanly without crashing.
vg_eval_graph_live :: proc(g: ^Visual_Graph, bb: ^VG_Runtime_Blackboard, tH: Transform_Handle, raw_dt: f32) {
	if g == nil || (bb != nil && bb.loop_fuse_tripped_uid != 0) do return
	vg_eval_event_live(g, bb, tH, raw_dt, .Event_Tick)
}
