package engine

// Binary HTBDN003 `.bodin` sidecar codec, layout overlay application, and local cache persistence.

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strconv"
import "core:strings"
import "core:sync"
import "haati:engine/core"
import hot "hot_api"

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
	return strings.concatenate({path, ".bodin"}, allocator)
}

vg_is_bodin_v3_bytes :: proc(data: []u8) -> bool {
	return len(data) >= 24 && string(data[:8]) == BODIN_V3_MAGIC
}

vg_is_bodin_sidecar_bytes :: proc(data: []u8) -> bool {
	return vg_is_bodin_v3_bytes(data)
}

@(private = "package")
_b2_parse_vec2 :: proc(tok: string) -> [2]f32 {
	c := strings.index_byte(tok, ',')
	if c < 0 do return {}
	x, _ := strconv.parse_f32(tok[:c])
	y, _ := strconv.parse_f32(tok[c + 1:])
	return {x, y}
}

@(private = "package")
_b2_parse_vec3 :: proc(tok: string) -> [3]f32 {
	parts := strings.split(tok, ",", context.temp_allocator)
	if len(parts) < 3 do return {}
	x, _ := strconv.parse_f32(parts[0])
	y, _ := strconv.parse_f32(parts[1])
	z, _ := strconv.parse_f32(parts[2])
	return {x, y, z}
}

@(private = "package")
_b2_parse_vec4 :: proc(tok: string) -> [4]f32 {
	parts := strings.split(tok, ",", context.temp_allocator)
	if len(parts) < 4 do return {}
	x, _ := strconv.parse_f32(parts[0])
	y, _ := strconv.parse_f32(parts[1])
	z, _ := strconv.parse_f32(parts[2])
	w, _ := strconv.parse_f32(parts[3])
	return {x, y, z, w}
}

@(private = "package")
_b2_clone_opt :: #force_inline proc(s: string) -> string {
	return s != "" ? strings.clone(s) : ""
}

// =============================================================================
// `.bodin` V3 Compact Bitmask Binary Codec (`HTBDN003`, FNV-1a64 Verified)
// =============================================================================
// Deduplicated UTF-8 string pool + unsigned LEB128 varints + per-record presence
// bitmasks so default/zero fields take 0 bytes (~3-5x smaller than V2 text,
// instant single-pass CPU decode, and bit-flip tampering detected via FNV-1a64).

@(private = "package")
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
	if idx > u64(len(r.strs)) do return "", false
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
	if p.bound_expr        != ""           do pm |= 1 << 13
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
	if (pm & (1 << 13)) != 0 do _b3_w_uvar(buf, u64(_b3_intern(pool, p.bound_expr)))
}

@(private = "file")
_b3_free_pin_strings :: proc(p: ^VG_Pin_Def) {
	if p.name              != "" do delete(p.name)
	if p.custom_type_name  != "" do delete(p.custom_type_name)
	if p.enum_variants     != "" do delete(p.enum_variants)
	if p.default_str       != "" do delete(p.default_str)
	if p.split_parent_name != "" do delete(p.split_parent_name)
	if p.split_field_name  != "" do delete(p.split_field_name)
	if p.bound_expr        != "" do delete(p.bound_expr)
}

@(private = "file")
_b3_r_pin :: proc(r: ^_B3_Reader) -> (out_p: VG_Pin_Def, ok: bool) {
	p: VG_Pin_Def
	defer if !ok do _b3_free_pin_strings(&p)

	if p.name, ok = _b3_r_str(r); !ok do return {}, false
	pt_u8, ok_pt := _b3_r_u8(r)
	packed, ok_pk := _b3_r_u8(r)
	pm, ok_pm := _b3_r_u16(r)
	if !ok_pt || !ok_pk || !ok_pm do return {}, false

	if pt_u8 > u8(max(hot.Hot_Pin_Type)) do return {}, false
	pm_raw := packed & 0x3
	ck_raw := (packed >> 2) & 0x7
	if pm_raw > u8(max(hot.Hot_Pass_Mode)) || ck_raw > u8(max(VG_Container_Kind)) do return {}, false
	p.pin_type       = hot.Hot_Pin_Type(pt_u8)
	p.pass_mode      = hot.Hot_Pass_Mode(pm_raw)
	p.container_kind = VG_Container_Kind(ck_raw)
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
	if (pm & (1 << 13)) != 0 { if p.bound_expr, ok = _b3_r_str(r); !ok do return {}, false }
	ok = true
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
		if len(g.using_spaces) > 0       do sec_mask |= 1 << 1
		if len(g.delegates)    > 0       do sec_mask |= 1 << 2
		if len(g.enums)        > 0       do sec_mask |= 1 << 3
		if len(g.structs)      > 0       do sec_mask |= 1 << 4
		if len(g.variables)    > 0       do sec_mask |= 1 << 5
		if len(g.nodes)        > 0       do sec_mask |= 1 << 6
		if len(g.wires)        > 0       do sec_mask |= 1 << 7
		if len(g.comments)     > 0       do sec_mask |= 1 << 8
		if g.primary_state_name != ""    do sec_mask |= 1 << 9
		if len(g.bit_fields)   > 0       do sec_mask |= 1 << 10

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
				hb_flags: u8 = (ed.has_bitset ? 1 : 0) |
				               (ed.bitset_backing_type != "" ? 2 : 0) |
				               (ed.backing_type != "" ? 4 : 0) |
				               (len(ed.variant_values) > 0 ? 8 : 0)
				_b3_w_u8(&body, hb_flags)
				_b3_w_uvar(&body, u64(_b3_intern(&pool, ed.bitset_name)))
				if (hb_flags & 2) != 0 {
					_b3_w_uvar(&body, u64(_b3_intern(&pool, ed.bitset_backing_type)))
				}
				if (hb_flags & 4) != 0 {
					_b3_w_uvar(&body, u64(_b3_intern(&pool, ed.backing_type)))
				}
				_b3_w_uvar(&body, u64(len(ed.variants)))
				for vr in ed.variants do _b3_w_uvar(&body, u64(_b3_intern(&pool, vr)))
				if (hb_flags & 8) != 0 {
					_b3_w_uvar(&body, u64(len(ed.variant_values)))
					for vv in ed.variant_values do _b3_w_uvar(&body, u64(_b3_intern(&pool, vv)))
				}
			}
		}
		if (sec_mask & (1 << 4)) != 0 {
			_b3_w_uvar(&body, u64(len(g.structs)))
			for sd in g.structs {
				_b3_w_uvar(&body, u64(_b3_intern(&pool, sd.name)))
				_b3_w_uvar(&body, u64(_b3_intern(&pool, sd.using_parent_name)))
				_b3_w_uvar(&body, u64(_b3_intern(&pool, sd.using_field_name)))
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
					if f.is_using                      do fm |= 1 << 12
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
				if v.is_using                      do vm |= 1 << 18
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
			real_node_cnt := 0
			for n in g.nodes {
				if n.inline_parent_uid == 0 do real_node_cnt += 1
			}
			_b3_w_uvar(&body, u64(real_node_cnt))
			for n in g.nodes {
				if n.inline_parent_uid != 0 do continue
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
				if n.inline_expanded             do nm |= 1 << 19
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
			transient_uids := make(map[int]bool, 8, context.temp_allocator)
			for n in g.nodes {
				if n.inline_parent_uid != 0 do transient_uids[n.uid] = true
			}
			real_wire_cnt := 0
			for w in g.wires {
				if !transient_uids[w.from_uid] && !transient_uids[w.to_uid] do real_wire_cnt += 1
			}
			_b3_w_uvar(&body, u64(real_wire_cnt))
			for w in g.wires {
				if transient_uids[w.from_uid] || transient_uids[w.to_uid] do continue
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
		if (sec_mask & (1 << 9)) != 0 {
			_b3_w_uvar(&body, u64(_b3_intern(&pool, g.primary_state_name)))
		}
		if (sec_mask & (1 << 10)) != 0 {
			_b3_w_uvar(&body, u64(len(g.bit_fields)))
			for bf in g.bit_fields {
				_b3_w_uvar(&body, u64(_b3_intern(&pool, bf.name)))
				_b3_w_uvar(&body, u64(_b3_intern(&pool, bf.backing_type)))
				_b3_w_uvar(&body, u64(len(bf.fields)))
				for m in bf.fields {
					_b3_w_uvar(&body, u64(_b3_intern(&pool, m.name)))
					_b3_w_uvar(&body, u64(_b3_intern(&pool, m.type_name)))
					_b3_w_uvar(&body, u64(max(m.bit_width, 1)))
				}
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
	_b3_rem :: #force_inline proc(r: ^_B3_Reader) -> u64 {
		return r.pos <= len(r.buf) ? u64(len(r.buf) - r.pos) : 0
	}
	str_cnt_u, ok_sc := _b3_r_uvar(&r)
	if !ok_sc || str_cnt_u > _b3_rem(&r) do return {}, 1.0, 0, false
	strs := make([]string, int(str_cnt_u), context.temp_allocator)
	for si in 0 ..< int(str_cnt_u) {
		slen_u, ok_sl := _b3_r_uvar(&r)
		if !ok_sl || slen_u > _b3_rem(&r) do return {}, 1.0, 0, false
		strs[si] = string(payload[r.pos : r.pos + int(slen_u)])
		r.pos += int(slen_u)
	}
	r.strs = strs

	tmp: Visual_Graph
	parse_ok := false
	defer if !parse_ok do vg_destroy_graph(&tmp)

	ok_r: bool
	if tmp.name, ok_r = _b3_r_str(&r); !ok_r do return {}, 1.0, 0, false
	dom_u8: u8
	if dom_u8, ok_r = _b3_r_u8(&r); !ok_r || int(dom_u8) > int(max(VG_Graph_Domain)) do return {}, 1.0, 0, false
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
		if !ok_c || cnt > _b3_rem(&r) do return {}, 1.0, 0, false
		for _ in 0 ..< int(cnt) {
			sp, ok_sp := _b3_r_str(&r)
			if !ok_sp do return {}, 1.0, 0, false
			append(&tmp.using_spaces, sp)
		}
	}
	if (sec_mask & (1 << 2)) != 0 {
		cnt, ok_c := _b3_r_uvar(&r)
		if !ok_c || cnt > _b3_rem(&r) do return {}, 1.0, 0, false
		for _ in 0 ..< int(cnt) {
			dl, ok_dl := _b3_r_str(&r)
			if !ok_dl do return {}, 1.0, 0, false
			append(&tmp.delegates, dl)
		}
	}
	if (sec_mask & (1 << 3)) != 0 {
		cnt, ok_c := _b3_r_uvar(&r)
		if !ok_c || cnt > _b3_rem(&r) do return {}, 1.0, 0, false
		for _ in 0 ..< int(cnt) {
			ed: VG_Enum_Decl
			if ed.name, ok_r = _b3_r_str(&r); !ok_r do return {}, 1.0, 0, false
			hb: u8
			if hb, ok_r = _b3_r_u8(&r); !ok_r { delete(ed.name); return {}, 1.0, 0, false }
			ed.has_bitset = (hb & 1) != 0
			if ed.bitset_name, ok_r = _b3_r_str(&r); !ok_r { delete(ed.name); return {}, 1.0, 0, false }
			if (hb & 2) != 0 {
				if ed.bitset_backing_type, ok_r = _b3_r_str(&r); !ok_r {
					delete(ed.name); delete(ed.bitset_name)
					return {}, 1.0, 0, false
				}
			}
			if (hb & 4) != 0 {
				if ed.backing_type, ok_r = _b3_r_str(&r); !ok_r {
					delete(ed.name); delete(ed.bitset_name); delete(ed.bitset_backing_type)
					return {}, 1.0, 0, false
				}
			}
			vc, ok_vc := _b3_r_uvar(&r)
			if !ok_vc || vc > _b3_rem(&r) {
				if ed.name != "" do delete(ed.name)
				if ed.backing_type != "" do delete(ed.backing_type)
				if ed.bitset_name != "" do delete(ed.bitset_name)
				if ed.bitset_backing_type != "" do delete(ed.bitset_backing_type)
				return {}, 1.0, 0, false
			}
			for _ in 0 ..< int(vc) {
				vr, ok_vr := _b3_r_str(&r)
				if !ok_vr {
					delete(ed.name); delete(ed.backing_type); delete(ed.bitset_name); delete(ed.bitset_backing_type)
					for ev in ed.variants do delete(ev)
					delete(ed.variants)
					return {}, 1.0, 0, false
				}
				append(&ed.variants, vr)
			}
			if (hb & 8) != 0 {
				vvc, ok_vvc := _b3_r_uvar(&r)
				if !ok_vvc || vvc > _b3_rem(&r) {
					delete(ed.name); delete(ed.backing_type); delete(ed.bitset_name); delete(ed.bitset_backing_type)
					for ev in ed.variants do delete(ev)
					delete(ed.variants)
					return {}, 1.0, 0, false
				}
				for _ in 0 ..< int(vvc) {
					vv, ok_vv := _b3_r_str(&r)
					if !ok_vv {
						delete(ed.name); delete(ed.backing_type); delete(ed.bitset_name); delete(ed.bitset_backing_type)
						for ev in ed.variants do delete(ev)
						delete(ed.variants)
						for evv in ed.variant_values do delete(evv)
						delete(ed.variant_values)
						return {}, 1.0, 0, false
					}
					append(&ed.variant_values, vv)
				}
			}
			append(&tmp.enums, ed)
		}
	}
	if (sec_mask & (1 << 4)) != 0 {
		scnt, ok_sc2 := _b3_r_uvar(&r)
		if !ok_sc2 || scnt > _b3_rem(&r) do return {}, 1.0, 0, false
		for _ in 0 ..< int(scnt) {
			sd: VG_Struct_Decl
			ok_f: bool
			if sd.name, ok_f = _b3_r_str(&r); !ok_f do return {}, 1.0, 0, false
			if sd.using_parent_name, ok_f = _b3_r_str(&r); !ok_f { delete(sd.name); return {}, 1.0, 0, false }
			if sd.using_field_name, ok_f = _b3_r_str(&r); !ok_f { delete(sd.name); delete(sd.using_parent_name); return {}, 1.0, 0, false }
			fc, ok_fc := _b3_r_uvar(&r)
			if !ok_fc || fc > _b3_rem(&r) { delete(sd.name); delete(sd.using_parent_name); delete(sd.using_field_name); return {}, 1.0, 0, false }
			for _ in 0 ..< int(fc) {
				f: VG_Struct_Field
				if f.name, ok_f = _b3_r_str(&r); !ok_f do break
				pt_u8, ck_u8: u8
				fm: u16
				if pt_u8, ok_f = _b3_r_u8(&r); !ok_f || int(pt_u8) > int(max(hot.Hot_Pin_Type)) { ok_f = false }
				if ok_f { if ck_u8, ok_f = _b3_r_u8(&r); !ok_f || int(ck_u8) > int(max(VG_Container_Kind)) { ok_f = false } }
				if ok_f { fm, ok_f = _b3_r_u16(&r) }
				if ok_f {
					f.pin_type       = hot.Hot_Pin_Type(pt_u8)
					f.container_kind = VG_Container_Kind(ck_u8)
					f.is_hidden      = (fm & (1 << 0)) != 0
					f.is_odin_string = (fm & (1 << 1)) != 0
					f.default_bool   = (fm & (1 << 2)) != 0
					f.is_using       = (fm & (1 << 12)) != 0
					if (fm & (1 << 3))  != 0 { f.custom_type, ok_f = _b3_r_str(&r) }
					if ok_f && (fm & (1 << 4))  != 0 { fl: i64; fl, ok_f = _b3_r_svar(&r); f.fixed_len = i32(fl) }
					if ok_f && (fm & (1 << 5))  != 0 { f.default_f32, ok_f = _b3_r_f32(&r) }
					if ok_f && (fm & (1 << 6))  != 0 { di: i64; di, ok_f = _b3_r_svar(&r); f.default_int = i32(di) }
					if ok_f && (fm & (1 << 7))  != 0 { f.default_u64, ok_f = _b3_r_uvar(&r) }
					if ok_f && (fm & (1 << 8))  != 0 { f.default_f64, ok_f = _b3_r_f64(&r) }
					if ok_f && (fm & (1 << 9))  != 0 { for c in 0 ..< 2 { if f.default_vec2[c], ok_f = _b3_r_f32(&r); !ok_f do break } }
					if ok_f && (fm & (1 << 10)) != 0 { for c in 0 ..< 3 { if f.default_vec3[c], ok_f = _b3_r_f32(&r); !ok_f do break } }
					if ok_f && (fm & (1 << 11)) != 0 { for c in 0 ..< 4 { if f.default_vec4[c], ok_f = _b3_r_f32(&r); !ok_f do break } }
				}
				if !ok_f {
					if f.name != "" do delete(f.name)
					if f.custom_type != "" do delete(f.custom_type)
					break
				}
				append(&sd.fields, f)
			}
			append(&tmp.structs, sd)
			if !ok_f do return {}, 1.0, 0, false
		}
	}
	if (sec_mask & (1 << 5)) != 0 {
		vcnt, ok_vc := _b3_r_uvar(&r)
		if !ok_vc || vcnt > _b3_rem(&r) do return {}, 1.0, 0, false
		for _ in 0 ..< int(vcnt) {
			v: VG_Var_Decl
			ok_v: bool
			if v.name, ok_v = _b3_r_str(&r); !ok_v do return {}, 1.0, 0, false
			pt_u8, ck_u8: u8
			vm: u32
			if pt_u8, ok_v = _b3_r_u8(&r); !ok_v || int(pt_u8) > int(max(hot.Hot_Pin_Type)) { delete(v.name); return {}, 1.0, 0, false }
			if ck_u8, ok_v = _b3_r_u8(&r); !ok_v || int(ck_u8) > int(max(VG_Container_Kind)) { delete(v.name); return {}, 1.0, 0, false }
			if vm,    ok_v = _b3_r_u32(&r); !ok_v { delete(v.name); return {}, 1.0, 0, false }
			v.pin_type          = hot.Hot_Pin_Type(pt_u8)
			v.container_kind    = VG_Container_Kind(ck_u8)
			v.is_array          = v.container_kind != .Single
			v.array_is_bounded  = v.container_kind == .Bounded_Array
			v.instance_editable = (vm & (1 << 0)) != 0
			v.default_bool      = (vm & (1 << 1)) != 0
			v.is_using          = (vm & (1 << 18)) != 0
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
				if ok_v && lcnt <= _b3_rem(&r) / 4 {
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
		if !ok_nc || ncnt > _b3_rem(&r) do return {}, 1.0, 0, false
		for _ in 0 ..< int(ncnt) {
			nd: VG_Node
			uid_u, kind_u: u64
			flags: u8
			nm: u32
			ok_n := true
			if uid_u,  ok_n = _b3_r_uvar(&r); !ok_n do return {}, 1.0, 0, false
			if kind_u, ok_n = _b3_r_uvar(&r); !ok_n || kind_u > u64(max(VG_Node_Kind)) do return {}, 1.0, 0, false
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
			if ok_n && (nm & (1 << 5))  != 0 { mv: u8; mv, ok_n = _b3_r_u8(&r); if ok_n && int(mv) <= int(max(VG_Math_Op)) { nd.math_op = VG_Math_Op(mv) } else { ok_n = false } }
			if ok_n && (nm & (1 << 6))  != 0 { fm: u8; fm, ok_n = _b3_r_u8(&r); if ok_n && int(fm) <= int(max(VG_For_Mode)) { nd.for_mode = VG_For_Mode(fm) } else { ok_n = false } }
			if ok_n && (nm & (1 << 7))  != 0 { sv: i64; sv, ok_n = _b3_r_svar(&r); nd.sub_op = int(sv) }
			if ok_n && (nm & (1 << 8))  != 0 { tev: u8; tev, ok_n = _b3_r_u8(&r); if ok_n && int(tev) <= int(max(hot.Hot_Trigger_Edge)) { nd.trigger_edge = hot.Hot_Trigger_Edge(tev) } else { ok_n = false } }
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
				if ok_n && ic <= _b3_rem(&r) {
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
				if ok_n && oc <= _b3_rem(&r) {
					for _ in 0 ..< int(oc) {
						pn, ok_p := _b3_r_pin(&r)
						if !ok_p { ok_n = false; break }
						append(&nd.outputs, pn)
					}
				} else {
					ok_n = false
				}
			}
			nd.inline_expanded = (nm & (1 << 19)) != 0
			append(&tmp.nodes, nd)
			if !ok_n do return {}, 1.0, 0, false
			if nd.uid > tmp.next_uid do tmp.next_uid = nd.uid
		}
	}
	if (sec_mask & (1 << 7)) != 0 {
		wcnt, ok_wc := _b3_r_uvar(&r)
		if !ok_wc || wcnt > _b3_rem(&r) / 4 do return {}, 1.0, 0, false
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
		if !ok_cc || ccnt > _b3_rem(&r) / 32 do return {}, 1.0, 0, false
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
	if (sec_mask & (1 << 9)) != 0 {
		if tmp.primary_state_name, ok_r = _b3_r_str(&r); !ok_r do return {}, 1.0, 0, false
	}
	if (sec_mask & (1 << 10)) != 0 {
		bfcnt, ok_bf := _b3_r_uvar(&r)
		if !ok_bf || bfcnt > _b3_rem(&r) do return {}, 1.0, 0, false
		for _ in 0 ..< int(bfcnt) {
			bf: VG_Bit_Field_Decl
			ok_b := true
			if bf.name, ok_b = _b3_r_str(&r); !ok_b do return {}, 1.0, 0, false
			if bf.backing_type, ok_b = _b3_r_str(&r); !ok_b { delete(bf.name); return {}, 1.0, 0, false }
			mcnt, ok_mc := _b3_r_uvar(&r)
			if !ok_mc || mcnt > _b3_rem(&r) {
				delete(bf.name); delete(bf.backing_type)
				return {}, 1.0, 0, false
			}
			for _ in 0 ..< int(mcnt) {
				m: VG_Bit_Field_Member
				if m.name, ok_b = _b3_r_str(&r); !ok_b do break
				if m.type_name, ok_b = _b3_r_str(&r); !ok_b { delete(m.name); break }
				bw: u64
				if bw, ok_b = _b3_r_uvar(&r); !ok_b { delete(m.name); delete(m.type_name); break }
				m.bit_width = max(int(bw), 1)
				append(&bf.fields, m)
			}
			append(&tmp.bit_fields, bf)
			if !ok_b do return {}, 1.0, 0, false
		}
	}

	parse_ok = true
	vg_ensure_default_spaces(&tmp)
	vg_infer_missing_owner_procs(&tmp)
	// Re-materialize transient lifted visual nodes for any persisted inline-expanded Odin_Function_Nodes
	base_n_cnt := len(tmp.nodes)
	for ni in 0 ..< base_n_cnt {
		if tmp.nodes[ni].inline_expanded && tmp.nodes[ni].kind == .Odin_Function_Node && tmp.nodes[ni].inline_parent_uid == 0 {
			host_u := tmp.nodes[ni].uid
			host_p := tmp.nodes[ni].pos
			if _, _, ok_ex := vg_expand_odin_fn_inline(&tmp, host_u, host_u); ok_ex {
				_, _, _ = vg_layout_inline_bubble(&tmp, host_u, host_p)
			}
		}
	}
	vg_destroy_graph(g)
	g^ = tmp
	return pan, zoom, wire_style, true
}

vg_parse_bodin_sidecar :: proc(g: ^Visual_Graph, data: []u8) -> (pan: [2]f32, zoom: f32, wire_style: int, ok: bool) {
	return vg_parse_bodin_v3(g, data)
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
	if !path_is_writable_in_active_project(odin_path) || !path_is_writable_in_active_project(bodin_path) {
		return "", "", false
	}

	if dir := filepath.dir(bodin_path); dir != "" && dir != "." {
		_ = os.make_directory_all(dir)
	}

	if clean_odin_source != "" {
		if !os_write_file_atomic(odin_path, transmute([]u8)clean_odin_source) {
			return "", "", false
		}
	}
	b3_bytes := vg_serialize_bodin_v3(g, pan, zoom, wire_style, context.temp_allocator)
	if !os_write_file_atomic(bodin_path, b3_bytes) {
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

	// Helper: update a matched root node's position and carry its inline-expanded bubble children along!
	_apply_matched_pos :: proc(g: ^Visual_Graph, gi: int, new_pos: [2]f32) {
		delta := new_pos - g.nodes[gi].pos
		g.nodes[gi].pos = new_pos
		if g.nodes[gi].inline_expanded && (abs(delta.x) > 0.001 || abs(delta.y) > 0.001) {
			vg_shift_inline_bubble_subtree(g, g.nodes[gi].uid, delta)
		}
	}

	// Pass 1: Exact `(kind, title, owner_proc)` match
	for &gn, gi in dst.nodes {
		if gn.inline_parent_uid != 0 do continue
		for &pn, pi in prev.nodes {
			if used[pi] || pn.inline_parent_uid != 0 do continue
			if pn.kind == gn.kind && pn.title == gn.title && pn.owner_proc == gn.owner_proc {
				_apply_matched_pos(dst, gi, pn.pos)
				used[pi] = true
				dst_matched[gi] = true
				matched_count += 1
				break
			}
		}
	}

	// Pass 2: Structural Rename Recovery for entry/top-level procedure nodes (e.g. `On_Jump -> On_Dash`)
	_is_proc_header_kind :: #force_inline proc(k: VG_Node_Kind) -> bool {
		return k == .Custom_Proc_Entry || k == .Odin_Function_Node || k == .Event_Init || k == .Event_Tick || k == .Event_Destroy ||
		       k == .Event_On_Trigger || k == .Event_On_Hit || k == .Event_On_Overlap_Enter || k == .Event_On_Overlap_Exit || k == .Event_On_Gameplay_Event || k == .Event_Rig_Eval
	}
	for &gn, gi in dst.nodes {
		if dst_matched[gi] || gn.inline_parent_uid != 0 || !_is_proc_header_kind(gn.kind) do continue
		best_pi := -1
		best_score := -1
		for &pn, pi in prev.nodes {
			if used[pi] || pn.inline_parent_uid != 0 || pn.kind != gn.kind do continue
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
			_apply_matched_pos(dst, gi, pn.pos)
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
			if dst_matched[gi] || gn.inline_parent_uid != 0 || gn.owner_proc == "" do continue
			for &pn, pi in prev.nodes {
				if used[pi] || pn.inline_parent_uid != 0 || pn.kind != gn.kind || pn.title != gn.title do continue
				mapped_owner, has_map := renamed_procs[pn.owner_proc]
				if has_map && mapped_owner == gn.owner_proc {
					_apply_matched_pos(dst, gi, pn.pos)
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
		if dst_matched[gi] || gn.inline_parent_uid != 0 do continue
		for &pn, pi in prev.nodes {
			if used[pi] || pn.inline_parent_uid != 0 do continue
			if pn.kind == gn.kind && pn.title == gn.title {
				_apply_matched_pos(dst, gi, pn.pos)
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
		case .Event_Init, .Event_Tick, .Event_Destroy, .Event_On_Trigger,
		     .Event_On_Hit, .Event_On_Overlap_Enter, .Event_On_Overlap_Exit, .Event_On_Gameplay_Event, .Event_Rig_Eval, .Custom_Proc_Entry:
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
		if used[pi] || reachable[pi] || pn.inline_parent_uid != 0 || _is_proc_header_kind(pn.kind) do continue
		dst.next_uid += 1
		new_uid := dst.next_uid
		cn := vg_clone_node(&pn)
		cn.uid = new_uid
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

	// Preserve Blueprint variable editor metadata (`slider_min`, `slider_max`, `category`,
	// `tooltip_text`) and fallback `default_f32_list` when re-lifting from clean `.odin`.
	for &dv in dst.variables {
		if dv.name == "" do continue
		for &pv in prev.variables {
			if pv.name != dv.name do continue
			if dv.slider_min == 0 && dv.slider_max == 0 && (pv.slider_min != 0 || pv.slider_max != 0) {
				dv.slider_min = pv.slider_min
				dv.slider_max = pv.slider_max
			}
			if dv.category == "" && pv.category != "" {
				dv.category = strings.clone(pv.category)
			}
			if dv.tooltip_text == "" && pv.tooltip_text != "" {
				dv.tooltip_text = strings.clone(pv.tooltip_text)
			}
			if len(dv.default_f32_list) == 0 && len(pv.default_f32_list) > 0 &&
			   dv.pin_type == pv.pin_type && vg_resolve_container_kind(dv) == vg_resolve_container_kind(pv) {
				for fv in pv.default_f32_list {
					append(&dv.default_f32_list, fv)
				}
			}
			break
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
_local_cache_write_mu: sync.Mutex

@(private = "file")
_Local_Cache_Seq_Slot :: struct {
	path_hash: u64,
	seq:       u64,
}

@(private = "file")
_local_cache_submit_seq: u64
@(private = "file")
_local_cache_committed: [64]_Local_Cache_Seq_Slot
@(private = "file")
_local_cache_committed_next: int

@(private = "file")
_Local_Cache_Write_Args :: struct {
	cache_path: string,
	data:       []u8,
	seq:        u64,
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
	sync.mutex_lock(&_local_cache_write_mu)
	defer sync.mutex_unlock(&_local_cache_write_mu)
	// Enforce per-path monotonic write ordering (zero-alloc fixed BSS table) so Script B never drops Script A.
	ph := _b3_fnv1a64(transmute([]u8)args.cache_path)
	slot_idx := -1
	for &s, i in _local_cache_committed {
		if s.path_hash == ph && s.seq != 0 {
			if args.seq < s.seq do return
			slot_idx = i
			break
		}
	}
	if os_write_file_atomic(args.cache_path, args.data) {
		if slot_idx < 0 {
			slot_idx = _local_cache_committed_next
			_local_cache_committed_next = (_local_cache_committed_next + 1) % len(_local_cache_committed)
		}
		_local_cache_committed[slot_idx] = {path_hash = ph, seq = args.seq}
	}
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
	args.seq        = sync.atomic_add(&_local_cache_submit_seq, 1) + 1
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
	return pan, zoom, wire_style, mc > 0 || len(tmp.comments) > 0 || len(tmp.variables) > 0
}
