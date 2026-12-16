package engine

// =============================================================================
// DIRECT BINARY TLV REFLECTION CODEC (`Scene_TLV`)
// =============================================================================
// Self-delimiting flat binary TLV (`[]u8`) encoded and decoded directly over
// Odin's `runtime.Type_Info` reflection tables (zero `json.Value` DOM AST).
// Wire tags match `HTSCN001` 1:1 (Null=0, Boolean=1, Integer=2, Float=3,
// String=4, Array=5, Object=6).

import "base:runtime"
import "core:encoding/endian"
import "core:encoding/json"
import "core:encoding/uuid"
import "core:fmt"
import "core:math"
import "core:mem"
import "core:reflect"
import "core:slice"
import "core:strconv"
import "core:strings"
import "core:sync"
import "core"
import "log"

Scene_TLV :: []u8
// Raw pre-encoded Scene_TLV bytes stored opaquely on reflection structs
// (e.g., Mesh_Clip.settings) so plugins keep ownership of nested typed blobs
// without referencing `json.Value`.
Opaque_TLV :: distinct []u8

@(private)
_TLV_Tag :: enum u8 {
	Null    = 0,
	Boolean = 1,
	Integer = 2,
	Float   = 3,
	String  = 4,
	Array   = 5,
	Object  = 6,
}

_TLV_MAX_DEPTH :: _SCENE_BIN_MAX_JSON_DEPTH
_TLV_MAX_ITEMS :: _SCENE_BIN_MAX_ITEMS

// Registry of guid-tagged union types (populated by serialization.register_union_type).
@(private = "file") _tagged_unions_mu: sync.RW_Mutex
@(private = "file") _tagged_unions:    map[typeid]bool

register_tagged_union_type :: proc(tid: typeid) {
	if tid == nil do return
	sync.rw_mutex_lock(&_tagged_unions_mu)
	defer sync.rw_mutex_unlock(&_tagged_unions_mu)
	if _tagged_unions == nil {
		_tagged_unions = make(map[typeid]bool, 8, runtime.default_allocator())
	}
	_tagged_unions[tid] = true
}

@(private = "file")
_is_tagged_union_type :: proc(tid: typeid) -> bool {
	if tid == nil do return false
	sync.rw_mutex_shared_lock(&_tagged_unions_mu)
	defer sync.rw_mutex_shared_unlock(&_tagged_unions_mu)
	return _tagged_unions != nil && _tagged_unions[tid]
}

// -----------------------------------------------------------------------------
// Low-Level Framing, Scalar Constructors, Validation & O(N) Equality
// -----------------------------------------------------------------------------

tlv_clone :: proc(src: Scene_TLV, allocator := context.allocator) -> Scene_TLV {
	if len(src) == 0 do return nil
	out := make([]u8, len(src), allocator)
	copy(out, src)
	return out
}

tlv_make_int :: proc(v: i64, allocator := context.allocator) -> Scene_TLV {
	out := make([]u8, 9, allocator)
	out[0] = u8(_TLV_Tag.Integer)
	endian.put_i64(out[1:9], .Little, v)
	return out
}

tlv_make_float :: proc(v: f64, allocator := context.allocator) -> Scene_TLV {
	out := make([]u8, 9, allocator)
	out[0] = u8(_TLV_Tag.Float)
	clean := (math.is_nan(v) || math.is_inf(v) || v == 0) ? f64(0) : v
	endian.put_f64(out[1:9], .Little, clean)
	return out
}

tlv_make_string :: proc(s: string, allocator := context.allocator) -> Scene_TLV {
	out := make([]u8, 5 + len(s), allocator)
	out[0] = u8(_TLV_Tag.String)
	endian.put_u32(out[1:5], .Little, u32(len(s)))
	if len(s) > 0 do copy(out[5:], s)
	return out
}

@(private = "file")
_br_f64_tlv :: #force_inline proc(r: ^_Bin_Reader) -> (f64, bool) {
	if _br_rem(r) < 8 do return 0, false
	v, ok := endian.get_f64(r.buf[r.pos:r.pos + 8], .Little)
	if !ok do return 0, false
	r.pos += 8
	return v, true
}

@(private = "file")
_bw_tlv_int :: #force_inline proc(w: ^_Bin_Writer, v: i64) {
	_bw_u8(w, u8(_TLV_Tag.Integer))
	_bw_i64(w, v)
}

@(private = "file")
_bw_tlv_float :: #force_inline proc(w: ^_Bin_Writer, v: f64, scrubbed_nan: ^bool = nil) {
	clean := v
	if math.is_nan(clean) || math.is_inf(clean) {
		if scrubbed_nan != nil do scrubbed_nan^ = true
		clean = 0
	} else if clean == 0 {
		clean = 0
	}
	_bw_u8(w, u8(_TLV_Tag.Float))
	b: [8]u8
	endian.put_f64(b[:], .Little, clean)
	append(&w.buf, ..b[:])
}

@(private = "file")
_bw_tlv_str :: #force_inline proc(w: ^_Bin_Writer, s: string) {
	_bw_u8(w, u8(_TLV_Tag.String))
	_bw_str(w, s)
}

@(private = "file")
_tlv_read_str_slice :: proc(r: ^_Bin_Reader) -> (string, bool) {
	n, ok := _br_u32(r)
	if !ok do return "", false
	ni := int(n)
	if ni < 0 || ni > _br_rem(r) do return "", false
	s := string(r.buf[r.pos:r.pos + ni])
	r.pos += ni
	return s, true
}

@(private = "file")
_tlv_read_seq_count :: proc(r: ^_Bin_Reader, expected: _TLV_Tag, min_elem_bytes: int) -> (u32, bool) {
	tb, tok := _br_u8(r)
	if !tok || _TLV_Tag(tb) != expected do return 0, false
	cnt, cok := _br_u32(r)
	if !cok || cnt > _TLV_MAX_ITEMS || int(cnt) * min_elem_bytes > _br_rem(r) do return 0, false
	return cnt, true
}

@(private = "file")
_tlv_f64_to_i64 :: #force_inline proc(fv: f64) -> (i64, bool) {
	if math.is_nan(fv) || math.is_inf(fv) do return 0, false
	if fv < f64(min(i64)) || fv >= 9223372036854775808.0 do return 0, false
	return i64(fv), true
}

@(private = "file")
_tlv_read_num_i64 :: proc(r: ^_Bin_Reader) -> (i64, bool) {
	tb, tok := _br_u8(r)
	if !tok do return 0, false
	#partial switch _TLV_Tag(tb) {
	case .Integer:
		return _br_i64(r)
	case .Float:
		fv, fok := _br_f64_tlv(r)
		if !fok do return 0, false
		return _tlv_f64_to_i64(fv)
	}
	return 0, false
}

@(private = "file")
_tlv_read_num_f64 :: proc(r: ^_Bin_Reader) -> (f64, bool) {
	tb, tok := _br_u8(r)
	if !tok do return 0, false
	#partial switch _TLV_Tag(tb) {
	case .Float:
		fv, fok := _br_f64_tlv(r)
		if !fok do return 0, false
		if math.is_nan(fv) || math.is_inf(fv) do fv = 0
		return fv, true
	case .Integer:
		iv, iok := _br_i64(r)
		if !iok do return 0, false
		return f64(iv), true
	}
	return 0, false
}

// Bounds-checks and skips one complete TLV value in `r`. Zero heap allocations.
tlv_validate_next :: proc(r: ^_Bin_Reader, depth := 0) -> bool {
	if depth > _TLV_MAX_DEPTH do return false
	tb, tok := _br_u8(r)
	if !tok do return false
	switch _TLV_Tag(tb) {
	case .Null:
		return true
	case .Boolean:
		_, bok := _br_u8(r)
		return bok
	case .Integer, .Float:
		if _br_rem(r) < 8 do return false
		r.pos += 8
		return true
	case .String:
		_, sok := _tlv_read_str_slice(r)
		return sok
	case .Array:
		cnt, cok := _br_u32(r)
		if !cok || cnt > _TLV_MAX_ITEMS || int(cnt) > _br_rem(r) do return false
		for _ in 0 ..< cnt {
			if !tlv_validate_next(r, depth + 1) do return false
		}
		return true
	case .Object:
		cnt, cok := _br_u32(r)
		if !cok || cnt > _TLV_MAX_ITEMS || int(cnt) * 5 > _br_rem(r) do return false
		for _ in 0 ..< cnt {
			if _, kok := _tlv_read_str_slice(r); !kok do return false
			if !tlv_validate_next(r, depth + 1) do return false
		}
		return true
	}
	return false
}

tlv_validate_full :: proc(tlv: Scene_TLV) -> bool {
	if len(tlv) == 0 do return false
	r := _Bin_Reader{buf = tlv, pos = 0}
	return tlv_validate_next(&r, 0) && r.pos == len(tlv)
}

@(private = "file")
_tlv_next_slice_at :: proc(r: ^_Bin_Reader, depth: int) -> (Scene_TLV, bool) {
	start := r.pos
	if !tlv_validate_next(r, depth) do return nil, false
	return r.buf[start:r.pos], true
}

// Streaming O(N) semantic equality between two TLV readers (cross-compares
// Int/Float with `1e-6` epsilon; bounds-checked and duplicate-key-proof).
@(private = "file")
_tlv_readers_equal :: proc(ra, rb: ^_Bin_Reader, depth: int) -> bool {
	if depth > _TLV_MAX_DEPTH do return false
	ta, oka := _br_u8(ra)
	tb, okb := _br_u8(rb)
	if !oka || !okb do return false
	switch _TLV_Tag(ta) {
	case .Null:
		return _TLV_Tag(tb) == .Null
	case .Boolean:
		if _TLV_Tag(tb) != .Boolean do return false
		va, o1 := _br_u8(ra)
		vb, o2 := _br_u8(rb)
		return o1 && o2 && ((va != 0) == (vb != 0))
	case .Integer:
		va, o1 := _br_i64(ra)
		if !o1 do return false
		#partial switch _TLV_Tag(tb) {
		case .Integer:
			vb, o2 := _br_i64(rb)
			return o2 && va == vb
		case .Float:
			vb, o2 := _br_f64_tlv(rb)
			return o2 && abs(f64(va) - vb) <= 1e-6
		}
		return false
	case .Float:
		va, o1 := _br_f64_tlv(ra)
		if !o1 do return false
		#partial switch _TLV_Tag(tb) {
		case .Float:
			vb, o2 := _br_f64_tlv(rb)
			return o2 && abs(va - vb) <= 1e-6
		case .Integer:
			vb, o2 := _br_i64(rb)
			return o2 && abs(va - f64(vb)) <= 1e-6
		}
		return false
	case .String:
		if _TLV_Tag(tb) != .String do return false
		sa, o1 := _tlv_read_str_slice(ra)
		sb, o2 := _tlv_read_str_slice(rb)
		return o1 && o2 && sa == sb
	case .Array:
		if _TLV_Tag(tb) != .Array do return false
		ca, o1 := _br_u32(ra)
		cb, o2 := _br_u32(rb)
		if !o1 || !o2 || ca != cb || ca > _TLV_MAX_ITEMS || int(ca) > _br_rem(ra) || int(cb) > _br_rem(rb) do return false
		for _ in 0 ..< ca {
			if !_tlv_readers_equal(ra, rb, depth + 1) do return false
		}
		return true
	case .Object:
		if _TLV_Tag(tb) != .Object do return false
		ca, o1 := _br_u32(ra)
		cb, o2 := _br_u32(rb)
		if !o1 || !o2 || ca > _TLV_MAX_ITEMS || cb > _TLV_MAX_ITEMS do return false
		if int(ca) * 5 > _br_rem(ra) || int(cb) * 5 > _br_rem(rb) do return false

		// Zero-alloc sorted fast path when entry counts and key ordering match.
		a_save, b_save := ra.pos, rb.pos
		if ca == cb {
			same_order := true
			prev_k := ""
			has_prev := false
			for _ in 0 ..< ca {
				ka, k1 := _tlv_read_str_slice(ra)
				kb, k2 := _tlv_read_str_slice(rb)
				if !k1 || !k2 do return false
				if ka != kb || (has_prev && ka == prev_k) {
					same_order = false
					break
				}
				prev_k = ka
				has_prev = true
				if !_tlv_readers_equal(ra, rb, depth + 1) do return false
			}
			if same_order do return true
		}

		// Fallback for unsorted or duplicate-key objects: build deduplicated maps.
		ra.pos, rb.pos = a_save, b_save
		amap := make(map[string]Scene_TLV, int(ca), context.temp_allocator)
		for _ in 0 ..< ca {
			k, kok := _tlv_read_str_slice(ra)
			if !kok do return false
			v, vok := _tlv_next_slice_at(ra, depth + 1)
			if !vok do return false
			amap[k] = v
		}
		bmap := make(map[string]Scene_TLV, int(cb), context.temp_allocator)
		for _ in 0 ..< cb {
			k, kok := _tlv_read_str_slice(rb)
			if !kok do return false
			v, vok := _tlv_next_slice_at(rb, depth + 1)
			if !vok do return false
			bmap[k] = v
		}
		if len(amap) != len(bmap) do return false
		for k, va in amap {
			vb, has := bmap[k]
			if !has || !tlv_values_equal(va, vb, depth + 1) do return false
		}
		return true
	}
	return false
}

tlv_values_equal :: proc(a, b: Scene_TLV, depth := 0) -> bool {
	if len(a) == 0 || len(b) == 0 || depth > _TLV_MAX_DEPTH do return false
	if slice.equal(a, b) do return depth > 0 || tlv_validate_full(a)
	ra := _Bin_Reader{buf = a, pos = 0}
	rb := _Bin_Reader{buf = b, pos = 0}
	return _tlv_readers_equal(&ra, &rb, depth) && ra.pos == len(a) && rb.pos == len(b)
}

// -----------------------------------------------------------------------------
// Direct Reflection Encoder: Odin value -> Scene_TLV (Zero JSON)
// -----------------------------------------------------------------------------

@(private = "file")
_TLV_Field_Ref :: struct {
	key:        string,
	ptr:        rawptr,
	tid:        typeid,
	inject_str: string,
	is_inject:  bool,
}

@(private = "file")
_tlv_is_runtime_local_key :: #force_inline proc(k: string) -> bool {
	return len(k) > 0 && k[0] == '_' && !strings.has_prefix(k, "__")
}

@(private = "file")
_tlv_parse_json_tag :: proc(raw_tag: string) -> (wire_name: string, skip: bool, omitempty: bool) {
	if struct_tag_is_transient(raw_tag) do return "", true, false
	jtag := reflect.struct_tag_get(reflect.Struct_Tag(raw_tag), "json")
	if jtag == "" do return "", false, false
	name := jtag
	rest := ""
	if comma := strings.index_byte(jtag, ','); comma >= 0 {
		name = jtag[:comma]
		rest = jtag[comma + 1:]
	}
	if name == "-" do return "", true, false
	for part in strings.split_iterator(&rest, ",") {
		if part == "omitempty" do omitempty = true
	}
	return name, false, omitempty
}

@(private = "file")
_tlv_is_omitempty :: proc(ptr: rawptr, tid: typeid) -> bool {
	if ptr == nil || tid == nil do return true
	ti := runtime.type_info_core(type_info_of(tid))
	if ti == nil do return true
	#partial switch info in ti.variant {
	case ^runtime.Type_Info_String:
		if info.is_cstring {
			cs := (cast(^cstring)ptr)^
			return cs == nil || len(string(cs)) == 0
		}
		return len((cast(^string)ptr)^) == 0
	case ^runtime.Type_Info_Any:
		return (cast(^any)ptr)^ == nil
	case ^runtime.Type_Info_Type_Id:
		return (cast(^typeid)ptr)^ == nil
	case ^runtime.Type_Info_Pointer, ^runtime.Type_Info_Multi_Pointer, ^runtime.Type_Info_Procedure:
		return (cast(^rawptr)ptr)^ == nil
	case ^runtime.Type_Info_Dynamic_Array:
		return (cast(^runtime.Raw_Dynamic_Array)ptr).len == 0
	case ^runtime.Type_Info_Fixed_Capacity_Dynamic_Array:
		return (cast(^int)(uintptr(ptr) + info.len_offset))^ == 0
	case ^runtime.Type_Info_Slice:
		return (cast(^runtime.Raw_Slice)ptr).len == 0
	case ^runtime.Type_Info_Map:
		return (cast(^runtime.Raw_Map)ptr).len == 0
	case ^runtime.Type_Info_Union, ^runtime.Type_Info_Bit_Set:
		return reflect.is_nil(any{ptr, tid})
	}
	return false
}

@(private = "file")
_tlv_collect_struct_fields :: proc(ptr: rawptr, info: ^runtime.Type_Info_Struct, out: ^[dynamic]_TLV_Field_Ref) {
	for i in 0 ..< int(info.field_count) {
		name := info.names[i]
		wire_name, skip, omitempty := _tlv_parse_json_tag(info.tags[i])
		if skip do continue
		if wire_name == "" && name == "_" && (.Using not_in info.field_flags[i]) do continue

		ftype := info.types[i]
		fptr := rawptr(uintptr(ptr) + info.offsets[i])
		if omitempty && _tlv_is_omitempty(fptr, ftype.id) do continue

		if wire_name == "" && (.Using in info.field_flags[i]) && name == "_" {
			if sub, is_sub := runtime.type_info_base(ftype).variant.(^runtime.Type_Info_Struct); is_sub {
				_tlv_collect_struct_fields(fptr, sub, out)
				continue
			}
		}

		final_key := wire_name != "" ? wire_name : name
		if _tlv_is_runtime_local_key(final_key) do continue
		append(out, _TLV_Field_Ref{key = final_key, ptr = fptr, tid = ftype.id})
	}
}

@(private = "file")
_tlv_byte_order :: #force_inline proc(e: runtime.Platform_Endianness) -> endian.Byte_Order {
	switch e {
	case .Little:   return .Little
	case .Big:      return .Big
	case .Platform: return ODIN_ENDIAN == .Big ? .Big : .Little
	}
	return .Little
}

@(private = "file")
_tlv_read_int_bits :: proc(ptr: rawptr, size: int, signed: bool, order: runtime.Platform_Endianness) -> (u64, bool) {
	if size == 1 {
		if signed do return u64(i64((cast(^i8)ptr)^)), true
		return u64((cast(^u8)ptr)^), true
	}
	bo := _tlv_byte_order(order)
	b := slice.bytes_from_ptr(ptr, size)
	switch size {
	case 2:
		if signed { v, ok := endian.get_i16(b, bo); return u64(i64(v)), ok }
		v, ok := endian.get_u16(b, bo); return u64(v), ok
	case 4:
		if signed { v, ok := endian.get_i32(b, bo); return u64(i64(v)), ok }
		v, ok := endian.get_u32(b, bo); return u64(v), ok
	case 8:
		if signed { v, ok := endian.get_i64(b, bo); return u64(v), ok }
		return endian.get_u64(b, bo)
	}
	return 0, false
}

@(private = "file")
_tlv_write_int_bits :: proc(ptr: rawptr, size: int, signed: bool, order: runtime.Platform_Endianness, bits: u64) -> bool {
	if size == 1 {
		if signed { (cast(^i8)ptr)^ = i8(i64(bits)) } else { (cast(^u8)ptr)^ = u8(bits) }
		return true
	}
	bo := _tlv_byte_order(order)
	b := slice.bytes_from_ptr(ptr, size)
	switch size {
	case 2:
		if signed do return endian.put_i16(b, bo, i16(i64(bits)))
		return endian.put_u16(b, bo, u16(bits))
	case 4:
		if signed do return endian.put_i32(b, bo, i32(i64(bits)))
		return endian.put_u32(b, bo, u32(bits))
	case 8:
		if signed do return endian.put_i64(b, bo, i64(bits))
		return endian.put_u64(b, bo, bits)
	}
	return false
}

@(private = "file")
_tlv_read_float_as_f64 :: proc(ptr: rawptr, size: int, order: runtime.Platform_Endianness) -> (f64, bool) {
	bo := _tlv_byte_order(order)
	b := slice.bytes_from_ptr(ptr, size)
	switch size {
	case 2: v, ok := endian.get_f16(b, bo); return f64(v), ok
	case 4: v, ok := endian.get_f32(b, bo); return f64(v), ok
	case 8: return endian.get_f64(b, bo)
	}
	return 0, false
}

@(private = "file")
_tlv_write_float_to_ptr :: proc(ptr: rawptr, size: int, order: runtime.Platform_Endianness, val: f64) -> bool {
	bo := _tlv_byte_order(order)
	b := slice.bytes_from_ptr(ptr, size)
	switch size {
	case 2: return endian.put_f16(b, bo, f16(val))
	case 4: return endian.put_f32(b, bo, f32(val))
	case 8: return endian.put_f64(b, bo, val)
	}
	return false
}

@(private = "file")
_tlv_read_bool :: proc(ptr: rawptr, size: int) -> (bool, bool) {
	switch size {
	case 1: return (cast(^u8)ptr)^ != 0, true
	case 2: return (cast(^u16)ptr)^ != 0, true
	case 4: return (cast(^u32)ptr)^ != 0, true
	case 8: return (cast(^u64)ptr)^ != 0, true
	}
	return false, false
}

@(private = "file")
_tlv_write_bool_to_ptr :: proc(ptr: rawptr, size: int, b: bool) -> bool {
	v := u64(1 if b else 0)
	switch size {
	case 1: (cast(^u8)ptr)^  = u8(v)
	case 2: (cast(^u16)ptr)^ = u16(v)
	case 4: (cast(^u32)ptr)^ = u32(v)
	case 8: (cast(^u64)ptr)^ = v
	case:   return false
	}
	return true
}

@(private = "file")
_tlv_write_elem_seq :: proc(
	w: ^_Bin_Writer,
	base: rawptr,
	count: int,
	elem_size: int,
	elem_tid: typeid,
	scrubbed_nan: ^bool,
	depth: int,
) -> bool {
	_bw_u8(w, u8(_TLV_Tag.Array))
	_bw_u32(w, u32(count))
	for i in 0 ..< count {
		ep := rawptr(uintptr(base) + uintptr(i * elem_size))
		if !_tlv_write_any(w, ep, elem_tid, "", "", scrubbed_nan, depth + 1) do return false
	}
	return true
}

@(private = "file")
_tlv_encode_struct :: proc(
	w: ^_Bin_Writer,
	ptr: rawptr,
	info: ^runtime.Type_Info_Struct,
	inject_key: string,
	inject_str: string,
	scrubbed_nan: ^bool,
	depth: int,
) -> bool {
	if .raw_union in info.flags do return false
	fields := make([dynamic]_TLV_Field_Ref, 0, int(info.field_count) + 1, context.temp_allocator)
	_tlv_collect_struct_fields(ptr, info, &fields)
	if inject_key != "" {
		replaced := false
		for &f in fields {
			if f.key == inject_key {
				f.is_inject = true
				f.inject_str = inject_str
				replaced = true
				break
			}
		}
		if !replaced {
			append(&fields, _TLV_Field_Ref{key = inject_key, inject_str = inject_str, is_inject = true})
		}
	}
	slice.sort_by(fields[:], proc(a, b: _TLV_Field_Ref) -> bool { return a.key < b.key })
	_bw_u8(w, u8(_TLV_Tag.Object))
	_bw_u32(w, u32(len(fields)))
	for f in fields {
		_bw_str(w, f.key)
		if f.is_inject {
			_bw_tlv_str(w, f.inject_str)
		} else if !_tlv_write_any(w, f.ptr, f.tid, "", "", scrubbed_nan, depth + 1) {
			return false
		}
	}
	return true
}

@(private = "file")
_tlv_write_any :: proc(
	w: ^_Bin_Writer,
	ptr: rawptr,
	tid: typeid,
	inject_key: string,
	inject_str: string,
	scrubbed_nan: ^bool,
	depth: int,
) -> bool {
	if depth > _TLV_MAX_DEPTH do return false
	if ptr == nil || tid == nil {
		_bw_u8(w, u8(_TLV_Tag.Null))
		return true
	}

	if tid == typeid_of(Asset_GUID) {
		guid := (cast(^Asset_GUID)ptr)^
		buf: [uuid.EXPECTED_LENGTH]byte
		_bw_tlv_str(w, uuid.to_string(uuid.Identifier(guid), buf[:]))
		return true
	}
	if tid == typeid_of(Gameplay_Tag) {
		_bw_tlv_str(w, gameplay_tag_name((cast(^Gameplay_Tag)ptr)^))
		return true
	}
	if tid == typeid_of(matrix[4, 4]f32) {
		flat := transmute([16]f32)(cast(^matrix[4, 4]f32)ptr)^
		_bw_u8(w, u8(_TLV_Tag.Array))
		_bw_u32(w, 16)
		for f in flat do _bw_tlv_float(w, f64(f), scrubbed_nan)
		return true
	}
	if tid == typeid_of(Opaque_TLV) {
		raw := ([]u8)((cast(^Opaque_TLV)ptr)^)
		if len(raw) == 0 {
			_bw_u8(w, u8(_TLV_Tag.Null))
			return true
		}
		if !tlv_validate_full(raw) do return false
		append(&w.buf, ..raw)
		return true
	}
	if tid == typeid_of(json.Value) {
		return _tlv_write_json_value(w, (cast(^json.Value)ptr)^, scrubbed_nan, depth)
	}

	ti := type_info_of(tid)
	if ti == nil do return false
	base := runtime.type_info_base(ti)
	if base == nil do return false

	#partial switch info in base.variant {
	case ^runtime.Type_Info_Boolean:
		b, ok := _tlv_read_bool(ptr, ti.size)
		if !ok do return false
		_bw_u8(w, u8(_TLV_Tag.Boolean))
		_bw_u8(w, b ? 1 : 0)
		return true

	case ^runtime.Type_Info_Integer:
		if ti.size > 8 do return false
		bits, ok := _tlv_read_int_bits(ptr, ti.size, info.signed, info.endianness)
		if !ok do return false
		_bw_tlv_int(w, i64(bits))
		return true

	case ^runtime.Type_Info_Rune:
		_bw_tlv_str(w, fmt.tprintf("%r", (cast(^rune)ptr)^))
		return true

	case ^runtime.Type_Info_Float:
		fv, ok := _tlv_read_float_as_f64(ptr, ti.size, info.endianness)
		if !ok do return false
		_bw_tlv_float(w, fv, scrubbed_nan)
		return true

	case ^runtime.Type_Info_String:
		s := ""
		if info.is_cstring {
			if cs := (cast(^cstring)ptr)^; cs != nil do s = string(cs)
		} else {
			s = (cast(^string)ptr)^
		}
		_bw_tlv_str(w, s)
		return true

	case ^runtime.Type_Info_Enum:
		ebase := runtime.type_info_base(info.base)
		eint, is_int := ebase.variant.(^runtime.Type_Info_Integer)
		if !is_int || ebase.size > 8 do return false
		bits, ok := _tlv_read_int_bits(ptr, ebase.size, eint.signed, eint.endianness)
		if !ok do return false
		_bw_tlv_int(w, i64(bits))
		return true

	case ^runtime.Type_Info_Bit_Set, ^runtime.Type_Info_Bit_Field:
		bits, ok := _tlv_read_int_bits(ptr, ti.size, false, .Platform)
		if !ok do return false
		_bw_tlv_int(w, i64(bits))
		return true

	case ^runtime.Type_Info_Array:
		return _tlv_write_elem_seq(w, ptr, info.count, info.elem_size, info.elem.id, scrubbed_nan, depth)

	case ^runtime.Type_Info_Slice:
		sl := cast(^runtime.Raw_Slice)ptr
		return _tlv_write_elem_seq(w, sl.data, sl.len, info.elem_size, info.elem.id, scrubbed_nan, depth)

	case ^runtime.Type_Info_Dynamic_Array:
		da := cast(^runtime.Raw_Dynamic_Array)ptr
		return _tlv_write_elem_seq(w, da.data, da.len, info.elem_size, info.elem.id, scrubbed_nan, depth)

	case ^runtime.Type_Info_Fixed_Capacity_Dynamic_Array:
		n := (cast(^int)(uintptr(ptr) + info.len_offset))^
		if n < 0 || n > info.capacity do n = 0
		return _tlv_write_elem_seq(w, ptr, n, info.elem_size, info.elem.id, scrubbed_nan, depth)

	case ^runtime.Type_Info_Enumerated_Array:
		enum_info, is_enum := runtime.type_info_base(info.index).variant.(^runtime.Type_Info_Enum)
		if !is_enum do return false
		Entry :: struct { name: string, ptr: rawptr }
		entries := make([dynamic]Entry, 0, info.count, context.temp_allocator)
		for i in 0 ..< info.count {
			if idx, found := slice.linear_search(enum_info.values, info.min_value + runtime.Type_Info_Enum_Value(i)); found {
				append(&entries, Entry{name = enum_info.names[idx], ptr = rawptr(uintptr(ptr) + uintptr(i * info.elem_size))})
			}
		}
		slice.sort_by(entries[:], proc(a, b: Entry) -> bool { return a.name < b.name })
		_bw_u8(w, u8(_TLV_Tag.Object))
		_bw_u32(w, u32(len(entries)))
		for e in entries {
			_bw_str(w, e.name)
			if !_tlv_write_any(w, e.ptr, info.elem.id, "", "", scrubbed_nan, depth + 1) do return false
		}
		return true

	case ^runtime.Type_Info_Map:
		rm := cast(^runtime.Raw_Map)ptr
		if info.map_info == nil || rm.data == 0 || rm.len == 0 {
			_bw_u8(w, u8(_TLV_Tag.Object))
			_bw_u32(w, 0)
			return true
		}
		Map_Entry :: struct { key: string, val: rawptr }
		entries := make([dynamic]Map_Entry, 0, rm.len, context.temp_allocator)
		ks, vs, hs, _, _ := runtime.map_kvh_data_dynamic(rm^, info.map_info)
		cap_n := uintptr(runtime.map_cap(rm^))
		kti := runtime.type_info_base(info.key)
		for bidx in uintptr(0) ..< cap_n {
			if !runtime.map_hash_is_valid(hs[bidx]) do continue
			kp := rawptr(runtime.map_cell_index_dynamic(ks, info.map_info.ks, bidx))
			vp := rawptr(runtime.map_cell_index_dynamic(vs, info.map_info.vs, bidx))
			kstr: string
			#partial switch kinfo in kti.variant {
			case ^runtime.Type_Info_String:
				if kinfo.is_cstring {
					if cs := (cast(^cstring)kp)^; cs != nil do kstr = string(cs)
				} else {
					kstr = (cast(^string)kp)^
				}
			case ^runtime.Type_Info_Integer:
				bits, iok := _tlv_read_int_bits(kp, kti.size, kinfo.signed, kinfo.endianness)
				if !iok do return false
				kstr = fmt.tprintf("%d", i64(bits)) if kinfo.signed else fmt.tprintf("%d", bits)
			case:
				return false
			}
			append(&entries, Map_Entry{key = kstr, val = vp})
		}
		slice.sort_by(entries[:], proc(a, b: Map_Entry) -> bool { return a.key < b.key })
		_bw_u8(w, u8(_TLV_Tag.Object))
		_bw_u32(w, u32(len(entries)))
		for e in entries {
			_bw_str(w, e.key)
			if !_tlv_write_any(w, e.val, info.value.id, "", "", scrubbed_nan, depth + 1) do return false
		}
		return true

	case ^runtime.Type_Info_Union:
		vtid, is_nil := core.reflect_union_active_variant(ptr, info)
		if is_nil || vtid == nil {
			_bw_u8(w, u8(_TLV_Tag.Null))
			return true
		}
		if _is_tagged_union_type(tid) {
			guid := get_guid_by_typeid(vtid)
			buf: [uuid.EXPECTED_LENGTH]byte
			gstr := uuid.to_string(guid, buf[:])
			if vstruct, is_s := runtime.type_info_base(type_info_of(vtid)).variant.(^runtime.Type_Info_Struct); is_s {
				return _tlv_encode_struct(w, ptr, vstruct, "__type_guid", gstr, scrubbed_nan, depth)
			}
			_bw_u8(w, u8(_TLV_Tag.Object))
			_bw_u32(w, 2)
			_bw_str(w, "__type_guid")
			_bw_tlv_str(w, gstr)
			_bw_str(w, "__value")
			return _tlv_write_any(w, ptr, vtid, "", "", scrubbed_nan, depth + 1)
		}
		return _tlv_write_any(w, ptr, vtid, "", "", scrubbed_nan, depth + 1)

	case ^runtime.Type_Info_Struct:
		return _tlv_encode_struct(w, ptr, info, inject_key, inject_str, scrubbed_nan, depth)

	case ^runtime.Type_Info_Pointer:
		if tid == typeid_of(json.Null) {
			_bw_u8(w, u8(_TLV_Tag.Null))
			return true
		}
		return false

	case ^runtime.Type_Info_Any:
		av := (cast(^any)ptr)^
		return _tlv_write_any(w, av.data, av.id, inject_key, inject_str, scrubbed_nan, depth + 1)
	}
	return false
}

tlv_encode_any :: proc(
	ptr: rawptr,
	tid: typeid,
	allocator := context.allocator,
	inject_key: string = "",
	inject_str: string = "",
) -> (Scene_TLV, bool) {
	if ptr == nil || tid == nil do return nil, false
	w := _Bin_Writer{buf = make([dynamic]u8, 0, 128, allocator)}
	scrubbed := false
	if !_tlv_write_any(&w, ptr, tid, inject_key, inject_str, &scrubbed, 0) {
		delete(w.buf)
		return nil, false
	}
	if scrubbed {
		log.warningf("[Wolf Guard] Sanitized NaN/Inf float in %v before save", tid)
	}
	return w.buf[:], true
}

tlv_encode_component :: proc(desc: Component_Desc, comp: rawptr, allocator := context.allocator) -> (Scene_TLV, bool) {
	if comp == nil || desc.tid == nil do return nil, false
	buf: [uuid.EXPECTED_LENGTH]byte
	return tlv_encode_any(comp, desc.tid, allocator, EXT_TYPE_KEY, uuid.to_string(desc.type_guid, buf[:]))
}

// -----------------------------------------------------------------------------
// Direct Reflection Decoder: Scene_TLV -> Odin value (Zero JSON, With Reset)
// -----------------------------------------------------------------------------

@(private)
_tlv_cleanup_partial :: proc(ptr: rawptr, tid: typeid, allocator: runtime.Allocator) {
	if ptr == nil || tid == nil do return
	if key, ok := get_type_key_by_typeid(tid); ok && key != .Transform && type_has_cleanup(key) {
		prev := context.allocator
		context.allocator = allocator
		type_cleanup(key, ptr)
		context.allocator = prev
		return
	}
	binary_snapshot_cleanup_value(ptr, tid, false, allocator)
}

@(private = "file")
_tlv_decode_asset_guid :: proc(r: ^_Bin_Reader, dst: ^Asset_GUID) -> bool {
	tb, tok := _br_u8(r)
	if !tok do return false
	#partial switch _TLV_Tag(tb) {
	case .Null:
		dst^ = {}
		return true
	case .String:
		s, sok := _tlv_read_str_slice(r)
		if !sok do return false
		if len(s) == 0 {
			dst^ = {}
			return true
		}
		if id, err := uuid.read(s); err == nil {
			dst^ = Asset_GUID(id)
			return true
		}
		return false
	case .Array:
		cnt, cok := _br_u32(r)
		if !cok do return false
		if cnt == 0 {
			dst^ = {}
			return true
		}
		if cnt != 16 do return false
		raw: [16]u8
		for i in 0 ..< 16 {
			iv, iok := _tlv_read_num_i64(r)
			if !iok do return false
			raw[i] = u8(clamp(iv, 0, 255))
		}
		dst^ = Asset_GUID(raw)
		return true
	}
	return false
}

@(private = "file")
_tlv_decode_gameplay_tag :: proc(r: ^_Bin_Reader, dst: ^Gameplay_Tag) -> bool {
	if _br_rem(r) < 1 do return false
	#partial switch _TLV_Tag(r.buf[r.pos]) {
	case .Null:
		r.pos += 1
		dst^ = GAMEPLAY_TAG_NONE
		return true
	case .String:
		r.pos += 1
		s, sok := _tlv_read_str_slice(r)
		if !sok do return false
		dst^ = gameplay_tag_make(s)
		return true
	case .Integer, .Float:
		iv, iok := _tlv_read_num_i64(r)
		if !iok do return false
		dst^ = Gameplay_Tag(u32(max(iv, 0)))
		return true
	}
	return false
}

@(private = "file")
_tlv_decode_mat4 :: proc(r: ^_Bin_Reader, dst: ^matrix[4, 4]f32) -> bool {
	tb, tok := _br_u8(r)
	if !tok do return false
	#partial switch _TLV_Tag(tb) {
	case .Null:
		dst^ = {}
		return true
	case .Array:
		cnt, cok := _br_u32(r)
		if !cok do return false
		if cnt == 0 {
			dst^ = {}
			return true
		}
		if cnt == 16 {
			flat: [16]f32
			for i in 0 ..< 16 {
				fv, fok := _tlv_read_num_f64(r)
				if !fok do return false
				flat[i] = f32(fv)
			}
			dst^ = transmute(matrix[4, 4]f32)flat
			return true
		}
		if cnt == 4 {
			m: matrix[4, 4]f32
			for col in 0 ..< 4 {
				rcnt, rcok := _tlv_read_seq_count(r, .Array, 1)
				if !rcok || rcnt != 4 do return false
				for row in 0 ..< 4 {
					fv, fok := _tlv_read_num_f64(r)
					if !fok do return false
					m[col, row] = f32(fv)
				}
			}
			dst^ = m
			return true
		}
	}
	return false
}

// Package-internal struct field lookup honoring `json:"wire_name"`, `json:"-"`,
// `using _:`, and skipping `_`-prefixed runtime-local / `_` padding fields.
@(private)
_tlv_lookup_struct_field :: proc(
	ptr: rawptr,
	info: ^runtime.Type_Info_Struct,
	key: string,
) -> (fptr: rawptr, ftid: typeid, ok: bool) {
	if _tlv_is_runtime_local_key(key) do return nil, nil, false
	for i in 0 ..< int(info.field_count) {
		name := info.names[i]
		wire_name, skip, _ := _tlv_parse_json_tag(info.tags[i])
		if skip do continue
		if wire_name == "" && name == "_" && (.Using not_in info.field_flags[i]) do continue
		ftype := info.types[i]
		off := info.offsets[i]
		if wire_name == "" && (.Using in info.field_flags[i]) && name == "_" {
			if sub, is_sub := runtime.type_info_base(ftype).variant.(^runtime.Type_Info_Struct); is_sub {
				if fp, ft, fok := _tlv_lookup_struct_field(rawptr(uintptr(ptr) + off), sub, key); fok {
					return fp, ft, true
				}
				continue
			}
		}
		final_key := wire_name != "" ? wire_name : name
		if _tlv_is_runtime_local_key(final_key) do continue
		if final_key == key {
			return rawptr(uintptr(ptr) + off), ftype.id, true
		}
	}
	return nil, nil, false
}

@(private = "file")
_tlv_decode_alloc_seq :: proc(
	r: ^_Bin_Reader,
	elem_ti: ^runtime.Type_Info,
	elem_size: int,
	allocator: runtime.Allocator,
	depth: int,
) -> (data: rawptr, count: int, ok: bool) {
	cnt, cok := _tlv_read_seq_count(r, .Array, 1)
	if !cok do return nil, 0, false
	if cnt == 0 do return nil, 0, true
	total_sz := int(cnt) * max(elem_size, 1)
	buf, berr := mem.alloc_bytes(total_sz, max(elem_ti.align, 1), allocator)
	if berr != nil do return nil, 0, false
	mem.zero_slice(buf)
	base := raw_data(buf)
	for i in 0 ..< int(cnt) {
		ep := rawptr(uintptr(base) + uintptr(i * elem_size))
		if !_tlv_decode_value(r, ep, elem_ti.id, allocator, depth + 1) {
			for j in 0 ..= i {
				_tlv_cleanup_partial(rawptr(uintptr(base) + uintptr(j * elem_size)), elem_ti.id, allocator)
			}
			mem.free_bytes(buf, allocator)
			return nil, 0, false
		}
	}
	return base, int(cnt), true
}

@(private = "file")
_tlv_decode_value :: proc(
	r: ^_Bin_Reader,
	ptr: rawptr,
	tid: typeid,
	allocator: runtime.Allocator,
	depth: int,
	present_keys: ^map[string]bool = nil,
) -> bool {
	if ptr == nil || tid == nil || depth > _TLV_MAX_DEPTH do return false
	ti := type_info_of(tid)
	if ti == nil || _br_rem(r) < 1 do return false

	if tid == typeid_of(Asset_GUID)    do return _tlv_decode_asset_guid(r, cast(^Asset_GUID)ptr)
	if tid == typeid_of(Gameplay_Tag)  do return _tlv_decode_gameplay_tag(r, cast(^Gameplay_Tag)ptr)
	if tid == typeid_of(matrix[4, 4]f32) do return _tlv_decode_mat4(r, cast(^matrix[4, 4]f32)ptr)
	if tid == typeid_of(Opaque_TLV) {
		if _TLV_Tag(r.buf[r.pos]) == .Null {
			r.pos += 1
			(cast(^Opaque_TLV)ptr)^ = nil
			return true
		}
		sub, sok := _tlv_next_slice_at(r, depth)
		if !sok do return false
		(cast(^Opaque_TLV)ptr)^ = Opaque_TLV(tlv_clone(sub, allocator))
		return true
	}
	if tid == typeid_of(json.Value) {
		val, vok := _br_json_value_from_tlv(r, allocator, depth)
		if !vok do return false
		(cast(^json.Value)ptr)^ = val
		return true
	}

	if _TLV_Tag(r.buf[r.pos]) == .Null {
		r.pos += 1
		mem.zero(ptr, ti.size)
		return true
	}

	base := runtime.type_info_base(ti)
	if base == nil do return false

	#partial switch info in base.variant {
	case ^runtime.Type_Info_Boolean:
		tb, tok := _br_u8(r)
		if !tok || _TLV_Tag(tb) != .Boolean do return false
		b, bok := _br_u8(r)
		return bok && _tlv_write_bool_to_ptr(ptr, ti.size, b != 0)

	case ^runtime.Type_Info_Integer:
		if ti.size > 8 do return false
		iv, iok := _tlv_read_num_i64(r)
		return iok && _tlv_write_int_bits(ptr, ti.size, info.signed, info.endianness, u64(iv))

	case ^runtime.Type_Info_Float:
		fv, fok := _tlv_read_num_f64(r)
		return fok && _tlv_write_float_to_ptr(ptr, ti.size, info.endianness, fv)

	case ^runtime.Type_Info_Rune:
		if _TLV_Tag(r.buf[r.pos]) == .String {
			r.pos += 1
			s, sok := _tlv_read_str_slice(r)
			if !sok do return false
			rv := rune(0)
			for ch in s { rv = ch; break }
			(cast(^rune)ptr)^ = rv
			return true
		}
		iv, iok := _tlv_read_num_i64(r)
		if !iok do return false
		(cast(^rune)ptr)^ = rune(iv)
		return true

	case ^runtime.Type_Info_String:
		tb, tok := _br_u8(r)
		if !tok || _TLV_Tag(tb) != .String do return false
		s, sok := _tlv_read_str_slice(r)
		if !sok do return false
		if info.is_cstring {
			cs, cerr := strings.clone_to_cstring(s, allocator)
			if cerr != nil do return false
			(cast(^cstring)ptr)^ = cs
		} else {
			(cast(^string)ptr)^ = strings.clone(s, allocator)
		}
		return true

	case ^runtime.Type_Info_Enum:
		ebase := runtime.type_info_base(info.base)
		eint, is_int := ebase.variant.(^runtime.Type_Info_Integer)
		if !is_int || ebase.size > 8 do return false
		if _TLV_Tag(r.buf[r.pos]) == .String {
			r.pos += 1
			s, sok := _tlv_read_str_slice(r)
			if !sok do return false
			for name, idx in info.names {
				if name == s {
					return _tlv_write_int_bits(ptr, ebase.size, eint.signed, eint.endianness, u64(i64(info.values[idx])))
				}
			}
			return true // unknown enum name keeps zero
		}
		iv, iok := _tlv_read_num_i64(r)
		return iok && _tlv_write_int_bits(ptr, ebase.size, eint.signed, eint.endianness, u64(iv))

	case ^runtime.Type_Info_Bit_Set, ^runtime.Type_Info_Bit_Field:
		iv, iok := _tlv_read_num_i64(r)
		return iok && _tlv_write_int_bits(ptr, ti.size, false, .Platform, u64(iv))

	case ^runtime.Type_Info_Array:
		cnt, cok := _tlv_read_seq_count(r, .Array, 1)
		if !cok || int(cnt) > info.count do return false
		for i in 0 ..< int(cnt) {
			ep := rawptr(uintptr(ptr) + uintptr(i * info.elem_size))
			if !_tlv_decode_value(r, ep, info.elem.id, allocator, depth + 1) do return false
		}
		return true

	case ^runtime.Type_Info_Slice:
		data, cnt, ok := _tlv_decode_alloc_seq(r, info.elem, info.elem_size, allocator, depth)
		if !ok do return false
		(cast(^mem.Raw_Slice)ptr)^ = {data = data, len = cnt}
		return true

	case ^runtime.Type_Info_Dynamic_Array:
		data, cnt, ok := _tlv_decode_alloc_seq(r, info.elem, info.elem_size, allocator, depth)
		if !ok do return false
		(cast(^mem.Raw_Dynamic_Array)ptr)^ = {data = data, len = cnt, cap = cnt, allocator = allocator}
		return true

	case ^runtime.Type_Info_Fixed_Capacity_Dynamic_Array:
		cnt, cok := _tlv_read_seq_count(r, .Array, 1)
		if !cok || int(cnt) > info.capacity do return false
		(cast(^int)(uintptr(ptr) + info.len_offset))^ = int(cnt)
		for i in 0 ..< int(cnt) {
			ep := rawptr(uintptr(ptr) + uintptr(i * info.elem_size))
			if !_tlv_decode_value(r, ep, info.elem.id, allocator, depth + 1) do return false
		}
		return true

	case ^runtime.Type_Info_Enumerated_Array:
		enum_info, is_enum := runtime.type_info_base(info.index).variant.(^runtime.Type_Info_Enum)
		if !is_enum do return false
		cnt, cok := _tlv_read_seq_count(r, .Object, 5)
		if !cok do return false
		seen_slots := make([]bool, info.count, context.temp_allocator)
		for _ in 0 ..< cnt {
			k, kok := _tlv_read_str_slice(r)
			if !kok do return false
			matched := false
			for name, ni in enum_info.names {
				if name != k do continue
				slot := int(enum_info.values[ni] - info.min_value)
				if slot >= 0 && slot < info.count {
					ep := rawptr(uintptr(ptr) + uintptr(slot * info.elem_size))
					if seen_slots[slot] {
						_tlv_cleanup_partial(ep, info.elem.id, allocator)
						if info.elem_size > 0 do mem.zero(ep, info.elem_size)
					}
					seen_slots[slot] = true
					if !_tlv_decode_value(r, ep, info.elem.id, allocator, depth + 1) do return false
					matched = true
				}
				break
			}
			if !matched && !tlv_validate_next(r, depth + 1) do return false
		}
		return true

	case ^runtime.Type_Info_Map:
		cnt, cok := _tlv_read_seq_count(r, .Object, 5)
		if !cok do return false
		rm := cast(^runtime.Raw_Map)ptr
		if info.map_info == nil do return cnt == 0
		rm.allocator = allocator
		if cnt == 0 do return true

		kti := runtime.type_info_base(info.key)
		k_sz := max(info.key.size, 1)
		v_sz := max(info.value.size, 1)
		key_buf, kerr := mem.alloc(k_sz, max(info.key.align, 1), context.temp_allocator)
		val_buf, verr := mem.alloc(v_sz, max(info.value.align, 1), context.temp_allocator)
		if kerr != nil || verr != nil || key_buf == nil || val_buf == nil do return false

		prev_alloc := context.allocator
		context.allocator = allocator
		defer context.allocator = prev_alloc

		for _ in 0 ..< cnt {
			kstr, ksok := _tlv_read_str_slice(r)
			if !ksok {
				binary_snapshot_cleanup_value(ptr, tid, false, allocator)
				return false
			}
			mem.zero(key_buf, k_sz)
			mem.zero(val_buf, v_sz)

			key_ok := false
			#partial switch kinfo in kti.variant {
			case ^runtime.Type_Info_String:
				if kinfo.is_cstring {
					if cs, cerr := strings.clone_to_cstring(kstr, allocator); cerr == nil {
						(cast(^cstring)key_buf)^ = cs
						key_ok = true
					}
				} else {
					(cast(^string)key_buf)^ = strings.clone(kstr, allocator)
					key_ok = true
				}
			case ^runtime.Type_Info_Integer:
				if kinfo.signed {
					if iv, iok := strconv.parse_i64(kstr); iok {
						key_ok = _tlv_write_int_bits(key_buf, kti.size, true, kinfo.endianness, u64(iv))
					}
				} else {
					if uv, uok := strconv.parse_u64(kstr); uok {
						key_ok = _tlv_write_int_bits(key_buf, kti.size, false, kinfo.endianness, uv)
					}
				}
			}
			if !key_ok {
				binary_snapshot_cleanup_value(ptr, tid, false, allocator)
				return false
			}

			if !_tlv_decode_value(r, val_buf, info.value.id, allocator, depth + 1) {
				_tlv_cleanup_partial(key_buf, info.key.id, allocator)
				_tlv_cleanup_partial(val_buf, info.value.id, allocator)
				binary_snapshot_cleanup_value(ptr, tid, false, allocator)
				return false
			}

			if existing_idx, exists := runtime.map_lookup_dynamic(rm^, info.map_info, uintptr(key_buf)); exists {
				_, vs, _, _, _ := runtime.map_kvh_data_dynamic(rm^, info.map_info)
				old_vp := rawptr(runtime.map_cell_index_dynamic(vs, info.map_info.vs, existing_idx))
				_tlv_cleanup_partial(old_vp, info.value.id, allocator)
				if info.value.size > 0 do mem.copy_non_overlapping(old_vp, val_buf, info.value.size)
				_tlv_cleanup_partial(key_buf, info.key.id, allocator)
			} else if _, merr := runtime.__dynamic_map_set_without_hash(rm, info.map_info, key_buf, val_buf); merr != nil {
				_tlv_cleanup_partial(key_buf, info.key.id, allocator)
				_tlv_cleanup_partial(val_buf, info.value.id, allocator)
				binary_snapshot_cleanup_value(ptr, tid, false, allocator)
				return false
			}
		}
		return true

	case ^runtime.Type_Info_Union:
		if !_is_tagged_union_type(tid) {
			if len(info.variants) == 0 do return false
			save := r.pos
			for vti in info.variants {
				if vti == nil do continue
				r.pos = save
				mem.zero(ptr, ti.size)
				if _tlv_decode_value(r, ptr, vti.id, allocator, depth + 1) {
					reflect.set_union_variant_typeid(any{ptr, tid}, vti.id)
					return true
				}
				_tlv_cleanup_partial(ptr, vti.id, allocator)
			}
			mem.zero(ptr, ti.size)
			r.pos = save
			return false
		}

		// Tagged union: Object carrying `"__type_guid"` + variant fields (depth-threaded).
		obj_slice, obj_ok := _tlv_next_slice_at(r, depth + 1)
		if !obj_ok || len(obj_slice) == 0 || _TLV_Tag(obj_slice[0]) != .Object do return false

		gstr, has_g := tlv_obj_get_string(obj_slice, "__type_guid")
		if !has_g do return false
		guid, gerr := uuid.read(gstr)
		if gerr != nil do return false
		vtid, known := get_typeid_by_guid_ok(guid)
		if !known do return false

		// CORE-C1: verify `vtid` is a real variant of this union AND fits.
		allowed := false
		for vt in info.variants {
			if vt != nil && vt.id == vtid { allowed = true; break }
		}
		vti := type_info_of(vtid)
		if !allowed || vti == nil || vti.size > ti.size do return false

		vptr, aerr := mem.alloc(max(vti.size, 1), max(vti.align, 1), allocator)
		if aerr != nil || vptr == nil do return false
		mem.zero(vptr, max(vti.size, 1))

		payload := obj_slice
		if _, is_s := runtime.type_info_base(vti).variant.(^runtime.Type_Info_Struct); !is_s {
			vfield, has_v := tlv_obj_get_field(obj_slice, "__value")
			if !has_v {
				mem.free(vptr, allocator)
				return false
			}
			payload = vfield
		}

		if !_tlv_decode_over_reset_depth(payload, vptr, vtid, allocator, depth + 1) {
			_tlv_cleanup_partial(vptr, vtid, allocator)
			mem.free(vptr, allocator)
			return false
		}
		type_on_validate_by_typeid(vtid, vptr)
		mem.copy(ptr, vptr, vti.size)
		reflect.set_union_variant_typeid(any{ptr, tid}, vtid)
		mem.free(vptr, allocator)
		return true

	case ^runtime.Type_Info_Struct:
		if .raw_union in info.flags do return false
		cnt, cok := _tlv_read_seq_count(r, .Object, 5)
		if !cok do return false
		seen_local: map[string]bool
		if cnt > 1 do seen_local = make(map[string]bool, int(cnt), context.temp_allocator)
		for _ in 0 ..< cnt {
			k, kok := _tlv_read_str_slice(r)
			if !kok do return false
			if present_keys != nil do present_keys^[k] = true
			fp, ftid, found := _tlv_lookup_struct_field(ptr, info, k)
			if !found {
				if !tlv_validate_next(r, depth + 1) do return false
				continue
			}
			if cnt > 1 {
				if seen_local[k] {
					_tlv_cleanup_partial(fp, ftid, allocator)
					if fti := type_info_of(ftid); fti != nil && fti.size > 0 do mem.zero(fp, fti.size)
				}
				seen_local[k] = true
			}
			if !_tlv_decode_value(r, fp, ftid, allocator, depth + 1) do return false
		}
		return true
	}
	return false
}

@(private = "file")
_tlv_swap_absent_fields :: proc(dst, src: rawptr, info: ^runtime.Type_Info_Struct, present: ^map[string]bool) {
	for i in 0 ..< int(info.field_count) {
		off := info.offsets[i]
		ftype := info.types[i]
		name := info.names[i]
		wire_name, skip, _ := _tlv_parse_json_tag(info.tags[i])
		if wire_name == "" && (.Using in info.field_flags[i]) && name == "_" {
			if sub, ok := runtime.type_info_base(ftype).variant.(^runtime.Type_Info_Struct); ok {
				_tlv_swap_absent_fields(rawptr(uintptr(dst) + off), rawptr(uintptr(src) + off), sub, present)
				continue
			}
		}
		if !skip {
			final_key := wire_name != "" ? wire_name : name
			if final_key in present^ do continue
		}
		a := rawptr(uintptr(dst) + off)
		b := rawptr(uintptr(src) + off)
		if skip {
			// Transfer reset defaults of `json:"-"` runtime fields from `scratch` into `dst` and zero `scratch`
			// so `defer _tlv_cleanup_partial(scratch)` never sees raw `0` handles swapped back from `dst`.
			if ftype.size > 0 {
				mem.copy_non_overlapping(a, b, ftype.size)
				mem.zero(b, ftype.size)
			}
			continue
		}
		rem := ftype.size
		cur: uintptr = 0
		swap_buf: [256]byte
		for rem > 0 {
			chunk := min(rem, len(swap_buf))
			pa := rawptr(uintptr(a) + cur)
			pb := rawptr(uintptr(b) + cur)
			mem.copy_non_overlapping(&swap_buf[0], pa, chunk)
			mem.copy_non_overlapping(pa, pb, chunk)
			mem.copy_non_overlapping(pb, &swap_buf[0], chunk)
			rem -= chunk
			cur += uintptr(chunk)
		}
	}
}

tlv_decode_into :: proc(tlv: Scene_TLV, ptr: rawptr, tid: typeid, allocator := context.allocator) -> bool {
	if len(tlv) == 0 || ptr == nil || tid == nil do return false
	r := _Bin_Reader{buf = tlv, pos = 0}
	if !_tlv_decode_value(&r, ptr, tid, allocator, 0) || r.pos != len(tlv) {
		_tlv_cleanup_partial(ptr, tid, allocator)
		return false
	}
	return true
}

@(private = "file")
_tlv_decode_over_reset_depth :: proc(tlv: Scene_TLV, ptr: rawptr, tid: typeid, allocator: runtime.Allocator, depth: int) -> bool {
	if len(tlv) == 0 || ptr == nil || tid == nil || depth > _TLV_MAX_DEPTH do return false
	ti := type_info_of(tid)
	if ti == nil do return false
	sinfo, is_struct := runtime.type_info_base(ti).variant.(^runtime.Type_Info_Struct)

	key, has_key := get_type_key_by_typeid(tid)
	needs_reset := core.serialization_settings.load_defaults_for_missing_fields &&
		is_struct && has_key && type_has_reset(key) && _TLV_Tag(tlv[0]) == .Object

	if !needs_reset {
		r := _Bin_Reader{buf = tlv, pos = 0}
		if !_tlv_decode_value(&r, ptr, tid, allocator, depth) || r.pos != len(tlv) {
			_tlv_cleanup_partial(ptr, tid, allocator)
			return false
		}
		return true
	}

	prev_alloc := context.allocator
	context.allocator = allocator
	defer context.allocator = prev_alloc

	scratch, aerr := mem.alloc(max(ti.size, 1), max(ti.align, 1), allocator)
	if aerr != nil || scratch == nil do return false
	defer mem.free(scratch, allocator)
	mem.zero(scratch, max(ti.size, 1))
	type_reset(key, scratch)
	defer _tlv_cleanup_partial(scratch, tid, allocator)

	present := make(map[string]bool, int(sinfo.field_count), context.temp_allocator)
	r := _Bin_Reader{buf = tlv, pos = 0}
	if !_tlv_decode_value(&r, ptr, tid, allocator, depth, &present) || r.pos != len(tlv) {
		_tlv_cleanup_partial(ptr, tid, allocator)
		return false
	}
	_tlv_swap_absent_fields(ptr, scratch, sinfo, &present)
	return true
}

tlv_decode_over_reset :: proc(tlv: Scene_TLV, ptr: rawptr, tid: typeid, allocator := context.allocator) -> bool {
	return _tlv_decode_over_reset_depth(tlv, ptr, tid, allocator, 0)
}

tlv_decode_into_live_field :: proc(tlv: Scene_TLV, ptr: rawptr, tid: typeid, allocator := context.allocator) -> bool {
	if len(tlv) == 0 || ptr == nil || tid == nil do return false
	ti := type_info_of(tid)
	if ti == nil do return false
	if ti.size > 0 {
		probe, perr := mem.alloc_bytes(ti.size, max(ti.align, 1), context.temp_allocator)
		if perr != nil do return false
		mem.zero_slice(probe)
		if !tlv_decode_into(tlv, raw_data(probe), tid, context.temp_allocator) do return false
	}
	_tlv_cleanup_partial(ptr, tid, allocator)
	mem.zero(ptr, ti.size)
	return tlv_decode_into(tlv, ptr, tid, allocator)
}

// Safely cleans up and zero-initializes a live field when reverting to a base
// prefab whose serialized TLV omits the field (e.g. newly added or default-omitted field).
tlv_reset_live_field_to_zero :: proc(ptr: rawptr, tid: typeid, allocator := context.allocator) -> bool {
	if ptr == nil || tid == nil do return false
	ti := type_info_of(tid)
	if ti == nil do return false
	_tlv_cleanup_partial(ptr, tid, allocator)
	if ti.size > 0 {
		mem.zero(ptr, ti.size)
	}
	return true
}

// -----------------------------------------------------------------------------
// Zero-DOM TLV Query, Patch, Cross-Asset-Safe LID Remap, Diff & GUID Harvest
// -----------------------------------------------------------------------------

tlv_obj_get_field :: proc(obj_tlv: Scene_TLV, key: string) -> (Scene_TLV, bool) {
	if len(obj_tlv) < 5 do return nil, false
	r := _Bin_Reader{buf = obj_tlv, pos = 0}
	cnt, cok := _tlv_read_seq_count(&r, .Object, 5)
	if !cok do return nil, false
	for _ in 0 ..< cnt {
		k, kok := _tlv_read_str_slice(&r)
		if !kok do return nil, false
		v, vok := _tlv_next_slice_at(&r, 0)
		if !vok do return nil, false
		if k == key do return v, true
	}
	return nil, false
}

tlv_obj_get_path :: proc(obj_tlv: Scene_TLV, path: string) -> (Scene_TLV, bool) {
	cur := obj_tlv
	rem := path
	for {
		dot := strings.index_byte(rem, '.')
		key := rem if dot < 0 else rem[:dot]
		sub, ok := tlv_obj_get_field(cur, key)
		if !ok do return nil, false
		if dot < 0 do return sub, true
		cur = sub
		rem = rem[dot + 1:]
	}
}

tlv_obj_get_string :: proc(obj_tlv: Scene_TLV, key: string) -> (string, bool) {
	v, ok := tlv_obj_get_field(obj_tlv, key)
	if !ok || len(v) < 5 || _TLV_Tag(v[0]) != .String do return "", false
	r := _Bin_Reader{buf = v, pos = 1}
	return _tlv_read_str_slice(&r)
}

@(private = "file")
_tlv_as_local_id :: proc(v: Scene_TLV) -> (Local_ID, bool) {
	if len(v) < 9 do return 0, false
	r := _Bin_Reader{buf = v, pos = 0}
	iv, ok := _tlv_read_num_i64(&r)
	return Local_ID(iv), ok
}

tlv_obj_get_lid :: proc(obj_tlv: Scene_TLV) -> (Local_ID, bool) {
	if v, ok := tlv_obj_get_field(obj_tlv, "local_id"); ok do return _tlv_as_local_id(v)
	if bv, ok := tlv_obj_get_field(obj_tlv, "base"); ok {
		if lv, lok := tlv_obj_get_field(bv, "local_id"); lok do return _tlv_as_local_id(lv)
	}
	return 0, false
}

tlv_obj_get_type_guid :: proc(obj_tlv: Scene_TLV) -> (guid: uuid.Identifier, guid_str: string, ok: bool) {
	gs, has := tlv_obj_get_string(obj_tlv, EXT_TYPE_KEY)
	if !has do return {}, "", false
	id, err := uuid.read(gs)
	if err != nil do return {}, gs, false
	return id, gs, true
}

@(private = "file")
_TLV_KV :: struct { key: string, val: Scene_TLV }

@(private = "file")
_tlv_read_obj_entries :: proc(obj_tlv: Scene_TLV, allocator := context.temp_allocator) -> ([dynamic]_TLV_KV, bool) {
	if len(obj_tlv) < 5 do return nil, false
	r := _Bin_Reader{buf = obj_tlv, pos = 0}
	cnt, cok := _tlv_read_seq_count(&r, .Object, 5)
	if !cok do return nil, false
	entries := make([dynamic]_TLV_KV, 0, int(cnt) + 1, allocator)
	for _ in 0 ..< cnt {
		k, kok := _tlv_read_str_slice(&r)
		if !kok do return nil, false
		v, vok := _tlv_next_slice_at(&r, 0)
		if !vok do return nil, false
		append(&entries, _TLV_KV{key = k, val = v})
	}
	return entries, true
}

@(private = "file")
_tlv_write_obj_entries :: proc(entries: []_TLV_KV, allocator := context.allocator) -> Scene_TLV {
	slice.sort_by(entries, proc(a, b: _TLV_KV) -> bool { return a.key < b.key })
	w := _Bin_Writer{buf = make([dynamic]u8, 0, 64, allocator)}
	_bw_u8(&w, u8(_TLV_Tag.Object))
	_bw_u32(&w, u32(len(entries)))
	for e in entries {
		_bw_str(&w, e.key)
		append(&w.buf, ..e.val)
	}
	return w.buf[:]
}

tlv_obj_set_path :: proc(obj_tlv: Scene_TLV, path: string, val_tlv: Scene_TLV, allocator := context.allocator) -> (Scene_TLV, bool) {
	if len(val_tlv) == 0 || path == "" do return nil, false
	entries, ok := _tlv_read_obj_entries(obj_tlv, context.temp_allocator)
	if !ok do entries = make([dynamic]_TLV_KV, 0, 2, context.temp_allocator)

	dot := strings.index_byte(path, '.')
	if dot < 0 {
		for &e in entries {
			if e.key == path {
				e.val = val_tlv
				return _tlv_write_obj_entries(entries[:], allocator), true
			}
		}
		append(&entries, _TLV_KV{key = path, val = val_tlv})
		return _tlv_write_obj_entries(entries[:], allocator), true
	}

	key, rest := path[:dot], path[dot + 1:]
	idx := -1
	for e, i in entries {
		if e.key == key { idx = i; break }
	}
	existing_sub: Scene_TLV
	if idx >= 0 && len(entries[idx].val) > 0 && _TLV_Tag(entries[idx].val[0]) == .Object {
		existing_sub = entries[idx].val
	}
	new_sub, sok := tlv_obj_set_path(existing_sub, rest, val_tlv, context.temp_allocator)
	if !sok do return nil, false
	if idx >= 0 { entries[idx].val = new_sub } else { append(&entries, _TLV_KV{key = key, val = new_sub}) }
	return _tlv_write_obj_entries(entries[:], allocator), true
}

tlv_obj_stamp_component :: proc(obj_tlv: Scene_TLV, type_guid: string, local_id: Local_ID, allocator := context.allocator) -> (Scene_TLV, bool) {
	s1, ok1 := tlv_obj_set_path(obj_tlv, EXT_TYPE_KEY, tlv_make_string(type_guid, context.temp_allocator), context.temp_allocator)
	if !ok1 do return nil, false
	return tlv_obj_set_path(s1, "base.local_id", tlv_make_int(i64(local_id), context.temp_allocator), allocator)
}

// True when `obj_tlv` carries a non-zero `"guid"` field (i.e. a cross-asset
// `PPtr`/`Ref` whose `"local_id"` belongs to another asset's namespace and
// MUST NOT be remapped through this scene's local_id table).
@(private = "file")
_tlv_obj_has_nonzero_guid :: proc(obj_tlv: Scene_TLV) -> bool {
	gs, has := tlv_obj_get_string(obj_tlv, "guid")
	if !has || len(gs) == 0 do return false
	id, err := uuid.read(gs)
	if err != nil do return true // non-empty foreign/unparseable guid: do not corrupt
	return !asset_guid_is_empty(Asset_GUID(id))
}

// Recursively remaps scene-internal `"local_id"` entries in `tlv` through `m`,
// skipping cross-asset `PPtr`/`Ref` objects carrying a non-zero `"guid"`.
tlv_remap_lids :: proc(tlv: Scene_TLV, m: ^map[Local_ID]Local_ID, allocator := context.allocator) -> (Scene_TLV, bool) {
	if len(tlv) == 0 do return nil, false
	if m == nil || len(m^) == 0 {
		if !tlv_validate_full(tlv) do return nil, false
		return tlv_clone(tlv, allocator), true
	}
	r := _Bin_Reader{buf = tlv, pos = 0}
	w := _Bin_Writer{buf = make([dynamic]u8, 0, len(tlv), allocator)}
	if !_tlv_remap_lids_rec(&r, &w, m, 0) || r.pos != len(tlv) {
		delete(w.buf)
		return nil, false
	}
	return w.buf[:], true
}

@(private = "file")
_tlv_remap_lids_rec :: proc(r: ^_Bin_Reader, w: ^_Bin_Writer, m: ^map[Local_ID]Local_ID, depth: int) -> bool {
	if depth > _TLV_MAX_DEPTH || _br_rem(r) < 1 do return false
	tag := _TLV_Tag(r.buf[r.pos])
	#partial switch tag {
	case .Null, .Boolean, .Integer, .Float, .String:
		start := r.pos
		if !tlv_validate_next(r, depth) do return false
		append(&w.buf, ..r.buf[start:r.pos])
		return true
	case .Array:
		cnt, cok := _tlv_read_seq_count(r, .Array, 1)
		if !cok do return false
		_bw_u8(w, u8(_TLV_Tag.Array))
		_bw_u32(w, cnt)
		for _ in 0 ..< cnt {
			if !_tlv_remap_lids_rec(r, w, m, depth + 1) do return false
		}
		return true
	case .Object:
		obj_start := r.pos
		skip_own_lid := _tlv_obj_has_nonzero_guid(r.buf[obj_start:])
		cnt, cok := _tlv_read_seq_count(r, .Object, 5)
		if !cok do return false
		_bw_u8(w, u8(_TLV_Tag.Object))
		_bw_u32(w, cnt)
		for _ in 0 ..< cnt {
			k, kok := _tlv_read_str_slice(r)
			if !kok do return false
			_bw_str(w, k)
			if k == "local_id" && !skip_own_lid && _br_rem(r) >= 9 {
				vstart := r.pos
				if iv, iok := _tlv_read_num_i64(r); iok {
					if src, has := m^[Local_ID(iv)]; has do iv = i64(src)
					if _TLV_Tag(r.buf[vstart]) == .Float {
						_bw_tlv_float(w, f64(iv))
					} else {
						_bw_tlv_int(w, iv)
					}
					continue
				}
				r.pos = vstart
			}
			if !_tlv_remap_lids_rec(r, w, m, depth + 1) do return false
		}
		return true
	}
	return false
}

@(private = "file")
_tlv_lookup_struct_field_type :: proc(tid: typeid, key: string) -> typeid {
	if tid == nil || key == "" do return nil
	ti := type_info_of(tid)
	if ti == nil do return nil
	sinfo, is_struct := runtime.type_info_base(ti).variant.(^runtime.Type_Info_Struct)
	if !is_struct do return nil
	for i in 0 ..< int(sinfo.field_count) {
		name := sinfo.names[i]
		wire_name, skip, _ := _tlv_parse_json_tag(sinfo.tags[i])
		if skip do continue
		if wire_name == "" && name == "_" && (.Using not_in sinfo.field_flags[i]) do continue
		ftype := sinfo.types[i]
		if wire_name == "" && (.Using in sinfo.field_flags[i]) && name == "_" {
			if sub_tid := _tlv_lookup_struct_field_type(ftype.id, key); sub_tid != nil {
				return sub_tid
			}
			continue
		}
		final_key := wire_name != "" ? wire_name : name
		if final_key == key do return ftype.id
	}
	return nil
}

@(private = "file")
_tlv_is_atomic_object_diff :: proc(field_tid: typeid, base_val, work_val: Scene_TLV) -> bool {
	if _, has_b := tlv_obj_get_string(base_val, "__type_guid"); has_b do return true
	if _, has_w := tlv_obj_get_string(work_val, "__type_guid"); has_w do return true
	if field_tid != nil {
		if ti := type_info_of(field_tid); ti != nil {
			#partial switch _ in runtime.type_info_base(ti).variant {
			case ^runtime.Type_Info_Map, ^runtime.Type_Info_Union:
				return true
			}
		}
	}
	return false
}

tlv_diff_objects :: proc(
	base_tlv, work_tlv: Scene_TLV,
	prefix: string,
	target: PPtr,
	out: ^[dynamic]Override,
	depth := 0,
) {
	tlv_diff_objects_typed(base_tlv, work_tlv, prefix, target, out, nil, depth)
}

tlv_diff_objects_typed :: proc(
	base_tlv, work_tlv: Scene_TLV,
	prefix: string,
	target: PPtr,
	out: ^[dynamic]Override,
	obj_tid: typeid,
	depth := 0,
) {
	if depth > _TLV_MAX_DEPTH do return
	base_entries, bok := _tlv_read_obj_entries(base_tlv, context.temp_allocator)
	work_entries, wok := _tlv_read_obj_entries(work_tlv, context.temp_allocator)
	if !bok || !wok do return

	eff_tid := obj_tid
	if eff_tid == nil && prefix == "" {
		if gs, has_g := tlv_obj_get_string(base_tlv, EXT_TYPE_KEY); has_g {
			if id, err := uuid.read(gs); err == nil {
				if resolved_tid, tok := get_typeid_by_guid_ok(id); tok {
					eff_tid = resolved_tid
				}
			}
		}
	}

	base_map := make(map[string]Scene_TLV, len(base_entries), context.temp_allocator)
	for e in base_entries do base_map[e.key] = e.val
	work_map := make(map[string]bool, len(work_entries), context.temp_allocator)
	for e in work_entries do work_map[e.key] = true

	for we in work_entries {
		key := we.key
		if prefix == "" && (key == "parent" || key == "children" || key == "components" || key == EXT_TYPE_KEY) do continue
		full_path := prefix == "" ? key : strings.concatenate({prefix, ".", key}, context.temp_allocator)
		if full_path == "local_id" || full_path == "base.local_id" do continue

		field_tid := _tlv_lookup_struct_field_type(eff_tid, key)
		base_val, has_base := base_map[key]
		if has_base && len(we.val) > 0 && len(base_val) > 0 &&
		   _TLV_Tag(we.val[0]) == .Object && _TLV_Tag(base_val[0]) == .Object &&
		   !_tlv_is_atomic_object_diff(field_tid, base_val, we.val) {
			tlv_diff_objects_typed(base_val, we.val, full_path, target, out, field_tid, depth + 1)
			continue
		}
		if !has_base || !tlv_values_equal(base_val, we.val) {
			append(out, Override{
				target        = target,
				property_path = strings.clone(full_path),
				value         = tlv_clone(we.val),
			})
		}
	}

	// Emit explicit `.Null` overrides for keys present in `base` that were removed/cleared in `work`
	// (cleared `omitempty` strings/slices/maps/structs/unions so they never resurrect from base prefab).
	null_tlv := [1]u8{u8(_TLV_Tag.Null)}
	for be in base_entries {
		key := be.key
		if key in work_map do continue
		if prefix == "" && (key == "parent" || key == "children" || key == "components" || key == EXT_TYPE_KEY) do continue
		full_path := prefix == "" ? key : strings.concatenate({prefix, ".", key}, context.temp_allocator)
		if full_path == "local_id" || full_path == "base.local_id" do continue
		append(out, Override{
			target        = target,
			property_path = strings.clone(full_path),
			value         = tlv_clone(null_tlv[:]),
		})
	}
}

// Zero-alloc scan of a TLV buffer harvesting all 36-char UUID strings into `set`.
tlv_collect_guids :: proc(tlv: Scene_TLV, set: ^map[Asset_GUID]bool, skip_type_key := false, depth := 0) {
	if len(tlv) == 0 || depth > _TLV_MAX_DEPTH do return
	r := _Bin_Reader{buf = tlv, pos = 0}
	_tlv_collect_guids_rec(&r, set, skip_type_key, depth)
}

@(private = "file")
_tlv_collect_guids_rec :: proc(r: ^_Bin_Reader, set: ^map[Asset_GUID]bool, skip_type_key: bool, depth: int) {
	if depth > _TLV_MAX_DEPTH || _br_rem(r) < 1 do return
	#partial switch _TLV_Tag(r.buf[r.pos]) {
	case .Null, .Boolean, .Integer, .Float:
		_ = tlv_validate_next(r, depth)
	case .String:
		r.pos += 1
		s, sok := _tlv_read_str_slice(r)
		if sok && len(s) == 36 {
			if id, err := uuid.read(s); err == nil {
				g := Asset_GUID(id)
				if !asset_guid_is_empty(g) do set^[g] = true
			}
		}
	case .Array:
		cnt, cok := _tlv_read_seq_count(r, .Array, 1)
		if !cok do return
		for _ in 0 ..< cnt do _tlv_collect_guids_rec(r, set, false, depth + 1)
	case .Object:
		cnt, cok := _tlv_read_seq_count(r, .Object, 5)
		if !cok do return
		for _ in 0 ..< cnt {
			k, kok := _tlv_read_str_slice(r)
			if !kok do return
			if skip_type_key && k == EXT_TYPE_KEY {
				_ = tlv_validate_next(r, depth + 1)
				continue
			}
			_tlv_collect_guids_rec(r, set, false, depth + 1)
		}
	}
}

// -----------------------------------------------------------------------------
// Thin JSON Boundary Helpers (MCP JSON-RPC Property Set & `json.Value` Fields)
// -----------------------------------------------------------------------------

@(private = "file")
_tlv_write_json_value :: proc(w: ^_Bin_Writer, v: json.Value, scrubbed_nan: ^bool, depth: int) -> bool {
	if depth > _TLV_MAX_DEPTH do return false
	if v == nil {
		_bw_u8(w, u8(_TLV_Tag.Null))
		return true
	}
	switch val in v {
	case json.Null:
		_bw_u8(w, u8(_TLV_Tag.Null))
	case json.Boolean:
		_bw_u8(w, u8(_TLV_Tag.Boolean))
		_bw_u8(w, val ? 1 : 0)
	case json.Integer:
		_bw_tlv_int(w, i64(val))
	case json.Float:
		_bw_tlv_float(w, f64(val), scrubbed_nan)
	case json.String:
		_bw_tlv_str(w, string(val))
	case json.Array:
		_bw_u8(w, u8(_TLV_Tag.Array))
		_bw_u32(w, u32(len(val)))
		for item in val {
			if !_tlv_write_json_value(w, item, scrubbed_nan, depth + 1) do return false
		}
	case json.Object:
		_bw_u8(w, u8(_TLV_Tag.Object))
		keys := make([dynamic]string, 0, len(val), context.temp_allocator)
		for k in val {
			if !_tlv_is_runtime_local_key(k) do append(&keys, k)
		}
		_bw_u32(w, u32(len(keys)))
		if len(keys) > 0 {
			slice.sort(keys[:])
			for k in keys {
				_bw_str(w, k)
				if !_tlv_write_json_value(w, val[k], scrubbed_nan, depth + 1) do return false
			}
		}
	}
	return true
}

tlv_from_json_bytes :: proc(raw: []u8, allocator := context.allocator) -> (Scene_TLV, bool) {
	if len(raw) == 0 do return nil, false
	v, perr := json.parse(raw, .JSON, true, context.temp_allocator)
	if perr != nil do return nil, false
	w := _Bin_Writer{buf = make([dynamic]u8, 0, 64, allocator)}
	if !_tlv_write_json_value(&w, v, nil, 0) {
		delete(w.buf)
		return nil, false
	}
	return w.buf[:], true
}

@(private = "file")
_br_json_value_from_tlv :: proc(r: ^_Bin_Reader, allocator := context.allocator, depth: int = 0) -> (json.Value, bool) {
	if depth > _TLV_MAX_DEPTH do return nil, false
	tb, tok := _br_u8(r)
	if !tok do return nil, false
	switch _TLV_Tag(tb) {
	case .Null:
		return json.Null{}, true
	case .Boolean:
		b, bok := _br_u8(r)
		if !bok do return nil, false
		return json.Boolean(b != 0), true
	case .Integer:
		iv, iok := _br_i64(r)
		if !iok do return nil, false
		return json.Integer(iv), true
	case .Float:
		fv, fok := _br_f64_tlv(r)
		if !fok do return nil, false
		return json.Float(fv), true
	case .String:
		s, sok := _br_str(r, allocator)
		if !sok do return nil, false
		return json.String(s), true
	case .Array:
		cnt, cok := _br_u32(r)
		if !cok || cnt > _TLV_MAX_ITEMS || int(cnt) > _br_rem(r) do return nil, false
		arr := make(json.Array, 0, int(cnt), allocator)
		for _ in 0 ..< cnt {
			elem, eok := _br_json_value_from_tlv(r, allocator, depth + 1)
			if !eok {
				for it in arr do json.destroy_value(it, allocator)
				delete(arr)
				return nil, false
			}
			append(&arr, elem)
		}
		return arr, true
	case .Object:
		cnt, cok := _br_u32(r)
		if !cok || cnt > _TLV_MAX_ITEMS || int(cnt) * 5 > _br_rem(r) do return nil, false
		obj := make(json.Object, int(cnt), allocator)
		for _ in 0 ..< cnt {
			k, kok := _br_str(r, allocator)
			if !kok {
				for ok_k, ok_v in obj { delete(ok_k, allocator); json.destroy_value(ok_v, allocator) }
				delete(obj)
				return nil, false
			}
			val, vok := _br_json_value_from_tlv(r, allocator, depth + 1)
			if !vok {
				delete(k, allocator)
				for ok_k, ok_v in obj { delete(ok_k, allocator); json.destroy_value(ok_v, allocator) }
				delete(obj)
				return nil, false
			}
			if prev_val, dup := obj[k]; dup {
				json.destroy_value(prev_val, allocator)
				obj[k] = val
				delete(k, allocator)
			} else {
				obj[k] = val
			}
		}
		return obj, true
	}
	return nil, false
}

// Decodes one binary `Scene_TLV` record to a `json.Value` on `allocator` (used by MCP inspection boundaries).
tlv_to_json_value :: proc(tlv: Scene_TLV, allocator := context.allocator) -> (json.Value, bool) {
	if len(tlv) == 0 do return json.Null{}, true
	r := _Bin_Reader{buf = tlv, pos = 0}
	v, ok := _br_json_value_from_tlv(&r, allocator, 0)
	if !ok do return nil, false
	return v, true
}
