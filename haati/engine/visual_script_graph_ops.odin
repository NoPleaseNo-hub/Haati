package engine

// Visual Graph pin type tables, struct layouts, destroy/clone/eq, clipboard, wire compatibility, auto-cast & pin splitting.

import "base:runtime"
import "core:fmt"
import "core:strconv"
import "core:strings"
import hot "hot_api"

// =============================================================================
// Graph Lifecycle, Pin Type Naming & Strict `● Copy` vs `◆ ^Ref` vs `◇ Delegate`
// =============================================================================

@(rodata)
_PIN_ODIN_SCALAR_TYPE := [hot.Hot_Pin_Type]string{
	.Exec       = "exec",
	.Bool       = "bool",
	.Int        = "i32",
	.Float      = "f32",
	.Vec3       = "[3]f32",
	.Quat       = "[4]f32",
	.Entity     = "hot.Hot_Entity",
	.Delegate   = "hot.Hot_Delegate",
	.Vec2       = "[2]f32",
	.Vec4       = "[4]f32",
	.Int64      = "i64",
	.String     = "cstring",
	.Asset      = "cstring",
	.U8         = "u8",
	.I8         = "i8",
	.U16        = "u16",
	.I16        = "i16",
	.U32        = "u32",
	.U64        = "u64",
	.F64        = "f64",
	.Enum_U8    = "u8",
	.BitSet_U8  = "u8",
	.Struct_Val   = "rawptr",
	.Raw_Ptr      = "rawptr",
	.Gameplay_Tag = "hot.Hot_Gameplay_Tag",
}

@(rodata)
_PIN_ODIN_ARRAY_TYPE := [hot.Hot_Pin_Type]string{
	.Exec       = "exec",
	.Bool       = "[8]bool",
	.Int        = "[8]i32",
	.Float      = "[8]f32",
	.Vec3       = "[8][3]f32",
	.Quat       = "[8][4]f32",
	.Entity     = "[8]hot.Hot_Entity",
	.Delegate   = "hot.Hot_Delegate",
	.Vec2       = "[8][2]f32",
	.Vec4       = "[8][4]f32",
	.Int64      = "[8]i64",
	.String     = "[8]cstring",
	.Asset      = "[8]cstring",
	.U8         = "[8]u8",
	.I8         = "[8]i8",
	.U16        = "[8]u16",
	.I16        = "[8]i16",
	.U32        = "[8]u32",
	.U64        = "[8]u64",
	.F64        = "[8]f64",
	.Enum_U8    = "[8]u8",
	.BitSet_U8  = "[8]u8",
	.Struct_Val   = "[8]rawptr",
	.Raw_Ptr      = "[8]rawptr",
	.Gameplay_Tag = "[8]hot.Hot_Gameplay_Tag",
}

vg_pin_odin_type :: proc(pt: hot.Hot_Pin_Type, is_array: bool = false) -> string {
	if is_array do return _PIN_ODIN_ARRAY_TYPE[pt]
	return _PIN_ODIN_SCALAR_TYPE[pt]
}

vg_sanitize_bp_token :: proc(raw: string, allocator := context.temp_allocator) -> string {
	if raw == "" do return strings.clone("raw", allocator)
	switch raw {
	case "[2]f32": return strings.clone("Vec2", allocator)
	case "[3]f32": return strings.clone("Vec3", allocator)
	case "[4]f32": return strings.clone("Vec4", allocator)
	}
	b := strings.builder_make(0, len(raw), allocator)
	for i in 0 ..< len(raw) {
		ch := raw[i]
		is_ok := (ch >= 'a' && ch <= 'z') || (ch >= 'A' && ch <= 'Z') || (ch >= '0' && ch <= '9') || ch == '_'
		strings.write_byte(&b, is_ok ? ch : '_')
	}
	return strings.to_string(b)
}

vg_find_enum_decl :: proc(g: ^Visual_Graph, name: string) -> ^VG_Enum_Decl {
	if g == nil || name == "" do return nil
	lookup := strings.trim_space(name)
	if strings.has_prefix(lookup, "bit_set[") {
		inner := lookup[len("bit_set["):]
		if rb := strings.last_index_byte(inner, ']'); rb >= 0 do inner = inner[:rb]
		if semi := strings.index_byte(inner, ';'); semi >= 0 do inner = inner[:semi]
		lookup = strings.trim_space(inner)
	}
	for &e in g.enums {
		if e.name == lookup || (e.bitset_name != "" && e.bitset_name == lookup) do return &e
	}
	return nil
}

vg_find_struct_decl :: proc(g: ^Visual_Graph, name: string) -> ^VG_Struct_Decl {
	if g == nil || name == "" do return nil
	for &s in g.structs {
		if s.name == name do return &s
	}
	return nil
}

vg_find_bit_field_decl :: proc(g: ^Visual_Graph, name: string) -> ^VG_Bit_Field_Decl {
	if g == nil || name == "" do return nil
	for &bf in g.bit_fields {
		if bf.name == name do return &bf
	}
	return nil
}

VG_Struct_Field_Layout :: struct {
	name:           string,
	pin_type:       hot.Hot_Pin_Type,
	container_kind: VG_Container_Kind,
	fixed_len:      i32,
	custom_type:    string,
	enum_variants:  string,
	offset:         int,
	size:           int,
	align:          int,
	bit_offset:     int,
	bit_width:      int,
}

vg_struct_field_odin_type :: proc(g: ^Visual_Graph, f: VG_Struct_Field, allocator := context.temp_allocator) -> string {
	v_tmp := VG_Var_Decl{
		pin_type         = f.pin_type,
		is_array         = f.container_kind != .Single,
		container_kind   = f.container_kind,
		array_count      = int(f.fixed_len),
		custom_type_name = f.pin_type == .String && f.is_odin_string ? "string" : f.custom_type,
	}
	return vg_var_odin_type_ex(g, v_tmp, allocator)
}

@(private = "file")
_vg_backing_int_size_align :: proc(raw: string) -> (int, int, bool) {
	switch strings.trim_space(raw) {
	case "u8", "i8", "byte":                                              return 1, 1, true
	case "u16", "i16", "u16le", "u16be", "i16le", "i16be":                return 2, 2, true
	case "u32", "i32", "u32le", "u32be", "i32le", "i32be":                return 4, 4, true
	case "u64", "i64", "u64le", "u64be", "i64le", "i64be", "uint", "int", "uintptr": return 8, 8, true
	case "u128", "i128", "u128le", "u128be", "i128le", "i128be":          return 16, 16, true
	}
	return 0, 0, false
}

// Resolves the Odin backing integer type, byte size, and alignment for a `bit_set[...]` pin/var.
// Honors explicit `bit_set[E; T]`, enum `bitset_backing_type`, or derives minimal power-of-two width
// from `len(ed.variants)` (`<=8: u8`, `<=16: u16`, `<=32: u32`, `<=64: u64`).
vg_bitset_enum_bounds :: proc(ed: VG_Enum_Decl) -> (lower, upper: i64, has_variants: bool) {
	if len(ed.variants) == 0 do return 0, 0, false
	lo := max(i64)
	hi := min(i64)
	for vi in 0 ..< len(ed.variants) {
		ev := vg_enum_variant_value(ed, vi)
		if ev < lo do lo = ev
		if ev > hi do hi = ev
	}
	return lo, hi, true
}

// Returns whether `custom_type` (or its backing `VG_Enum_Decl`) uses an explicit Odin underlying type
// (`bit_set[E; T]`, where Odin fixes `lower = 0`) vs implicit `bit_set[E]` (where Odin shifts `lower = min(E)`).
vg_bitset_uses_explicit_backing :: proc(g: ^Visual_Graph, custom_type: string) -> (explicit: bool, backing: string, size: int, align: int) {
	ct := strings.trim_space(custom_type)
	if semi := strings.index_byte(ct, ';'); semi >= 0 {
		rest := ct[semi + 1:]
		if rb := strings.last_index_byte(rest, ']'); rb > 0 do rest = rest[:rb]
		rest = strings.trim_space(rest)
		if sz, al, ok := _vg_backing_int_size_align(rest); ok {
			return true, rest, sz, al
		}
	}
	if ed := vg_find_enum_decl(g, ct); ed != nil {
		if ed.bitset_backing_type != "" {
			if sz, al, ok := _vg_backing_int_size_align(ed.bitset_backing_type); ok {
				return true, strings.trim_space(ed.bitset_backing_type), sz, al
			}
		}
		if lo, hi, has := vg_bitset_enum_bounds(ed^); has {
			span := hi - lo + 1
			bt, sz, al := "u8", 1, 1
			if span > 64      { bt, sz, al = "u128", 16, 16 }
			else if span > 32 { bt, sz, al = "u64",  8,  8 }
			else if span > 16 { bt, sz, al = "u32",  4,  4 }
			else if span > 8  { bt, sz, al = "u16",  2,  2 }
			// Visual-authored 0-based enums (`lo == 0`) emit `bit_set[E; T]` safely (`lower == 0 == lo`);
			// negative, positive-offset (`lo != 0`), or code-authored implicit `bit_set[E]` MUST stay implicit!
			if !ed.code_authored && lo == 0 && hi < i64(sz * 8) {
				return true, bt, sz, al
			}
			return false, bt, sz, al
		}
	}
	return false, "u8", 1, 1
}

// Maps an enum value `val_i64` to its 0-based bit index inside `bit_set[E]` or `bit_set[E; T]`,
// matching Odin's exact compiler rules (`lower = 0` when explicit backing `; T` is set; `lower = min(E)` when implicit!).
vg_bitset_enum_bit_index :: proc(g: ^Visual_Graph, enum_or_bs_name: string, val_i64: i64) -> (bit_idx: u64, ok: bool) {
	if g != nil && enum_or_bs_name != "" {
		explicit, _, bsz, _ := vg_bitset_uses_explicit_backing(g, enum_or_bs_name)
		if explicit {
			max_bits := i64(min(bsz * 8, 64))
			if val_i64 < 0 || val_i64 >= max_bits do return 0, false
			return u64(val_i64), true
		}
		if ed := vg_find_enum_decl(g, enum_or_bs_name); ed != nil {
			if lo, _, has := vg_bitset_enum_bounds(ed^); has {
				off := val_i64 - lo
				if off < 0 || off >= 64 do return 0, false
				return u64(off), true
			}
		}
	}
	if val_i64 < 0 || val_i64 >= 64 do return 0, false
	return u64(val_i64), true
}

vg_resolve_bitset_backing :: proc(g: ^Visual_Graph, custom_type: string) -> (backing: string, size: int, align: int) {
	_, bt, sz, al := vg_bitset_uses_explicit_backing(g, custom_type)
	return bt, sz, al
}

vg_enum_is_signed :: proc(g: ^Visual_Graph, enum_name: string) -> bool {
	ed := vg_find_enum_decl(g, enum_name)
	if ed == nil do return false
	bt := strings.trim_space(ed.backing_type)
	return bt == "i8" || bt == "i16" || bt == "i32" || bt == "i64" || bt == "int" || (bt == "" && ed.code_authored)
}

// Single source of truth for mapping an integer enum value to a variant name & ordinal index.
// Always prioritizes `VG_Enum_Decl` explicit values before falling back to CSV `enum_variants`.
vg_enum_variant_name_for_value :: proc(
	g:                ^Visual_Graph,
	custom_type_name: string,
	enum_variants:    string,
	raw_u64:          u64,
	raw_int:          i32,
) -> (name: string, idx: int, ok: bool) {
	val_i64 := raw_u64 != 0 ? transmute(i64)raw_u64 : i64(raw_int)
	if g != nil && custom_type_name != "" {
		if ed := vg_find_enum_decl(g, custom_type_name); ed != nil && len(ed.variants) > 0 {
			if fi := vg_enum_find_variant_index_by_value(ed^, val_i64); fi >= 0 {
				return ed.variants[fi], fi, true
			}
			ci := clamp(int(val_i64), 0, len(ed.variants) - 1)
			return ed.variants[ci], ci, true
		}
	}
	if enum_variants != "" {
		vars := strings.split(enum_variants, ",", context.temp_allocator)
		if len(vars) > 0 {
			ci := clamp(int(val_i64), 0, len(vars) - 1)
			return strings.trim_space(vars[ci]), ci, true
		}
	}
	return "", -1, false
}

vg_destroy_enum_decl :: proc(ed: ^VG_Enum_Decl) {
	if ed == nil do return
	if ed.name != "" do delete(ed.name)
	if ed.backing_type != "" do delete(ed.backing_type)
	if ed.bitset_name != "" do delete(ed.bitset_name)
	if ed.bitset_backing_type != "" do delete(ed.bitset_backing_type)
	for v in ed.variants do delete(v)
	delete(ed.variants)
	for vv in ed.variant_values do delete(vv)
	delete(ed.variant_values)
	ed^ = {}
}

// Single source of truth for resolving an enum variant's integer value (honoring explicit
// `ed.variant_values` literals and auto-incrementing subsequent variants).
vg_enum_variant_value :: proc(ed: VG_Enum_Decl, idx: int) -> i64 {
	if idx < 0 || idx >= len(ed.variants) do return i64(idx)
	if len(ed.variant_values) == 0 do return i64(idx)
	cur_val := i64(0)
	for vi in 0 ..= idx {
		if vi < len(ed.variant_values) && strings.trim_space(ed.variant_values[vi]) != "" {
			if _, _, piv, puv, pok := _parse_odin_num_lit(ed.variant_values[vi]); pok {
				cur_val = piv != 0 ? piv : transmute(i64)puv
			}
		}
		if vi == idx do return cur_val
		cur_val += 1
	}
	return i64(idx)
}

// Finds the 0-based variant index whose resolved enum value equals `val` (-1 if not found).
vg_enum_find_variant_index_by_value :: proc(ed: VG_Enum_Decl, val: i64) -> int {
	for vi in 0 ..< len(ed.variants) {
		if vg_enum_variant_value(ed, vi) == val do return vi
	}
	return -1
}

// Canonical enum value resolver supporting symbolic `default_str` (".Heavy" / "Heavy") and explicit values.
vg_enum_resolve_value :: proc(g: ^Visual_Graph, custom_type, default_str: string, default_u64: u64, default_int: i32) -> u64 {
	if default_str != "" {
		if ed := vg_find_enum_decl(g, custom_type); ed != nil {
			want := strings.trim_prefix(strings.trim_space(default_str), ".")
			for vr, vi in ed.variants {
				if strings.equal_fold(vr, want) {
					return transmute(u64)vg_enum_variant_value(ed^, vi)
				}
			}
		}
	}
	if default_u64 != 0 do return default_u64
	if default_int != 0 do return transmute(u64)i64(default_int)
	return 0
}

vg_scalar_type_size :: proc(g: ^Visual_Graph, pt: hot.Hot_Pin_Type, custom_type: string = "", depth: int = 0) -> (size: int, align: int) {
	switch pt {
	case .Exec:       return 0, 1
	case .Bool:
		switch strings.trim_space(custom_type) {
		case "b16": return 2, 2
		case "b32": return 4, 4
		case "b64": return 8, 8
		}
		return 1, 1
	case .U8, .I8:    return 1, 1
	case .Enum_U8:
		if ed := vg_find_enum_decl(g, custom_type); ed != nil {
			if ed.backing_type != "" {
				if sz, al, ok := _vg_backing_int_size_align(ed.backing_type); ok do return sz, al
			} else if ed.code_authored {
				return size_of(int), align_of(int)
			}
		}
		return 1, 1
	case .BitSet_U8:
		_, sz, al := vg_resolve_bitset_backing(g, custom_type)
		return sz, al
	case .U16, .I16:  return 2, 2
	case .Int:
		if strings.trim_space(custom_type) == "int" do return size_of(int), align_of(int)
		return 4, 4
	case .U32, .Float: return 4, 4
	case .Int64, .U64, .F64: return 8, 8
	case .Vec2:
		if strings.trim_space(custom_type) == "[2]f64" do return 16, 8
		return 8, 4
	case .Vec3:
		ct := strings.trim_space(custom_type)
		if ct == "[3]u8"  do return 3, 1
		if ct == "[3]f64" do return 24, 8
		return 12, 4
	case .Vec4:
		if strings.trim_space(custom_type) == "[4]f64" do return 32, 8
		return 16, 4
	case .Quat:       return 16, 4
	case .Entity:     return size_of(hot.Hot_Entity), align_of(hot.Hot_Entity)
	case .Delegate:   return size_of(hot.Hot_Delegate), align_of(hot.Hot_Delegate)
	case .String, .Asset:
		if pt == .String && strings.trim_space(custom_type) == "string" {
			return size_of(string), align_of(string)
		}
		return size_of(cstring), align_of(cstring)
	case .Raw_Ptr:    return size_of(rawptr), align_of(rawptr)
	case .Gameplay_Tag: return size_of(hot.Hot_Gameplay_Tag), align_of(hot.Hot_Gameplay_Tag)
	case .Struct_Val:
		ct := strings.trim_space(custom_type)
		// Pointer / multi-pointer / rawptr / typeid / cstring / proc fields are always 8B pointers on x86_64!
		if strings.has_prefix(ct, "^") || strings.has_prefix(ct, "[^]") ||
		   ct == "rawptr" || ct == "typeid" || ct == "cstring" ||
		   strings.has_prefix(ct, "proc(") || strings.has_prefix(ct, "proc ") {
			return size_of(rawptr), align_of(rawptr)
		}
		if depth >= 4 || g == nil || ct == "" do return 16, 4
		_, total_sz, total_al := vg_struct_layout(g, ct, context.temp_allocator, depth + 1)
		return max(total_sz, 1), max(total_al, 1)
	}
	return 4, 4
}

vg_struct_layout :: proc(
	g:           ^Visual_Graph,
	struct_name: string,
	allocator := context.temp_allocator,
	depth:       int = 0,
) -> (fields: []VG_Struct_Field_Layout, total_size: int, total_align: int) {
	if g == nil || struct_name == "" || depth >= 4 do return nil, 0, 1
	sd := vg_find_struct_decl(g, struct_name)
	if sd == nil {
		if bf := vg_find_bit_field_decl(g, struct_name); bf != nil {
			bsz, bal := vg_bit_field_size_align(bf^)
			out_bf := make([dynamic]VG_Struct_Field_Layout, 0, len(bf.fields), allocator)
			bit_off := 0
			for m in bf.fields {
				mpt, mcust := vg_bitfield_member_pin_type(g, m.type_name)
				bw := max(m.bit_width, 1)
				ev_csv := ""
				if mpt == .Enum_U8 && mcust != "" {
					if ed := vg_find_enum_decl(g, mcust); ed != nil && len(ed.variants) > 0 {
						ev_csv = strings.join(ed.variants[:], ",", allocator)
					}
				}
				append(&out_bf, VG_Struct_Field_Layout{
					name          = m.name,
					pin_type      = mpt,
					custom_type   = mcust,
					enum_variants = ev_csv,
					offset        = bit_off / 8,
					size          = (bw + 7) / 8,
					align         = 1,
					bit_offset    = bit_off,
					bit_width     = bw,
				})
				bit_off += bw
			}
			return out_bf[:], max(bsz, 1), max(bal, 1)
		}
		// Fallback to Proc_Catalog for imported engine/plugin/hot structs (e.g. Hot_Raycast_Hit, Move_Shape, Slide_Config).
		if cat_fields := proc_catalog_find_type_fields(struct_name, "", context.temp_allocator); len(cat_fields) > 0 {
			out_cat := make([dynamic]VG_Struct_Field_Layout, 0, len(cat_fields), allocator)
			cur_off := 0
			max_align := 1
			for cf in cat_fields {
				eff_ct := cf.custom_type != "" ? cf.custom_type : strings.trim_space(cf.odin_type)
				f_sz, f_al := vg_scalar_type_size(g, cf.pin_type, eff_ct, depth + 1)
				fixed_n: i32 = 0
				switch cf.container {
				case .Single:
				case .Fixed_Array:
					if strings.has_prefix(cf.odin_type, "[") {
						if rb := strings.index_byte(cf.odin_type, ']'); rb > 1 {
							if n_arr, ok_n := strconv.parse_int(strings.trim_space(cf.odin_type[1:rb])); ok_n && n_arr > 0 {
								fixed_n = i32(n_arr)
								f_sz = max(f_sz, 1) * n_arr
							}
						}
					}
				case .Slice:
					f_sz, f_al = 16, 8
				case .Dynamic_Array:
					f_sz, f_al = 40, 8
				case .Bounded_Array:
					data_b := (8 * max(f_sz, 1) + 3) &~ 3
					f_sz = ((data_b + 4) + max(f_al, 4) - 1) &~ (max(f_al, 4) - 1)
					f_al = max(f_al, 4)
				}
				f_al = max(f_al, 1)
				cur_off = (cur_off + f_al - 1) &~ (f_al - 1)
				append(&out_cat, VG_Struct_Field_Layout{
					name           = strings.clone(cf.name, allocator),
					pin_type       = cf.pin_type,
					container_kind = cf.container,
					fixed_len      = fixed_n,
					custom_type    = cf.custom_type != "" ? strings.clone(cf.custom_type, allocator) : "",
					enum_variants  = cf.enum_variants != "" ? strings.clone(cf.enum_variants, allocator) : "",
					offset         = cur_off,
					size           = f_sz,
					align          = f_al,
				})
				cur_off += f_sz
				max_align = max(max_align, f_al)
			}
			aligned_total := cur_off == 0 ? 0 : ((cur_off + max_align - 1) &~ (max_align - 1))
			return out_cat[:], aligned_total, max_align
		}
		return nil, 0, 1
	}

	out := make([dynamic]VG_Struct_Field_Layout, 0, len(sd.fields) + 4, allocator)
	cur_off := 0
	max_align := 1

	if sd.using_parent_name != "" && sd.using_parent_name != struct_name {
		p_fields, p_size, p_align := vg_struct_layout(g, sd.using_parent_name, allocator, depth + 1)
		for pf in p_fields {
			append(&out, pf)
		}
		cur_off = p_size
		max_align = max(max_align, p_align)
	}

	for f in sd.fields {
		if f.is_using && f.container_kind == .Single && f.custom_type != "" && f.custom_type != struct_name {
			p_fields, p_size, p_align := vg_struct_layout(g, f.custom_type, allocator, depth + 1)
			if len(p_fields) > 0 || p_size > 0 {
				p_al := max(p_align, 1)
				cur_off = (cur_off + p_al - 1) &~ (p_al - 1)
				for pf in p_fields {
					shifted := pf
					shifted.offset += cur_off
					if shifted.bit_width > 0 {
						shifted.bit_offset += cur_off * 8
					}
					append(&out, shifted)
				}
				cur_off += p_size
				max_align = max(max_align, p_al)
				continue
			}
		}
		f_sz, f_al := vg_scalar_type_size(g, f.pin_type, f.custom_type, depth + 1)
		if f.pin_type == .String && f.is_odin_string {
			f_sz, f_al = size_of(string), align_of(string)
		}
		switch f.container_kind {
		case .Single:
		case .Fixed_Array:
			f_sz = max(f_sz, 1) * max(int(f.fixed_len), 1)
		case .Slice:
			f_sz, f_al = 16, 8
		case .Dynamic_Array:
			f_sz, f_al = 40, 8
		case .Bounded_Array:
			cnt := f.fixed_len > 0 ? int(f.fixed_len) : 8
			data_b := (cnt * max(f_sz, 1) + 3) &~ 3
			f_sz = ((data_b + 4) + max(f_al, 4) - 1) &~ (max(f_al, 4) - 1)
			f_al = max(f_al, 4)
		}
		f_al = max(f_al, 1)
		cur_off = (cur_off + f_al - 1) &~ (f_al - 1)
		ev_csv := ""
		if (f.pin_type == .Enum_U8 || f.pin_type == .BitSet_U8) && f.custom_type != "" {
			if ed := vg_find_enum_decl(g, f.custom_type); ed != nil && len(ed.variants) > 0 {
				ev_csv = strings.join(ed.variants[:], ",", allocator)
			}
		}
		append(&out, VG_Struct_Field_Layout{
			name           = f.name,
			pin_type       = f.pin_type,
			container_kind = f.container_kind,
			fixed_len      = f.fixed_len,
			custom_type    = f.pin_type == .String && f.is_odin_string ? "string" : f.custom_type,
			enum_variants  = ev_csv,
			offset         = cur_off,
			size           = f_sz,
			align          = f_al,
		})
		cur_off += f_sz
		max_align = max(max_align, f_al)
	}

	aligned_total := cur_off == 0 ? 0 : ((cur_off + max_align - 1) &~ (max_align - 1))
	return out[:], aligned_total, max_align
}

vg_bounded_array_count_offset :: proc(g: ^Visual_Graph, v: VG_Var_Decl) -> int {
	elem_sz, _ := vg_scalar_type_size(g, v.pin_type, v.custom_type_name)
	cnt := v.array_count > 0 ? v.array_count : 8
	data_bytes := cnt * max(elem_sz, 1)
	return (data_bytes + 3) &~ 3
}

vg_var_byte_size :: proc(g: ^Visual_Graph, v: VG_Var_Decl) -> int {
	elem_sz, elem_al := vg_scalar_type_size(g, v.pin_type, v.custom_type_name)
	elem_sz = max(elem_sz, 1)
	elem_al = max(elem_al, 1)
	ck := vg_resolve_container_kind(v)
	switch ck {
	case .Single:        return elem_sz
	case .Slice:         return 16
	case .Dynamic_Array: return 40
	case .Bounded_Array:
		cnt_off := vg_bounded_array_count_offset(g, v)
		st_al := max(elem_al, 4)
		return ((cnt_off + 4) + st_al - 1) &~ (st_al - 1)
	case .Fixed_Array:
		cnt := v.array_count > 0 ? v.array_count : 8
		return cnt * elem_sz
	}
	return elem_sz
}

vg_resolve_container_kind :: #force_inline proc(v: VG_Var_Decl) -> VG_Container_Kind {
	if v.container_kind != .Single do return v.container_kind
	if v.is_array {
		return v.array_is_bounded ? .Bounded_Array : .Fixed_Array
	}
	return .Single
}

vg_pin_container_kind :: #force_inline proc(p: VG_Pin_Def) -> VG_Container_Kind {
	if p.container_kind != .Single do return p.container_kind
	return p.is_array ? .Fixed_Array : .Single
}

vg_var_odin_type_ex :: proc(g: ^Visual_Graph, v: VG_Var_Decl, allocator := context.temp_allocator) -> string {
	base := vg_pin_odin_type(v.pin_type, false)
	if v.custom_type_name != "" {
		if v.pin_type == .BitSet_U8 {
			if strings.has_prefix(v.custom_type_name, "bit_set[") {
				base = v.custom_type_name
			} else if ed := vg_find_enum_decl(g, v.custom_type_name); ed != nil {
				if ed.bitset_name != "" {
					base = ed.bitset_name
				} else if explicit, bt, _, _ := vg_bitset_uses_explicit_backing(g, ed.name); explicit {
					base = fmt.tprintf("bit_set[%s; %s]", ed.name, bt)
				} else {
					base = fmt.tprintf("bit_set[%s]", ed.name)
				}
			} else {
				base = v.custom_type_name
			}
		} else {
			// Preserve any exact Odin type expression verbatim (`f16`, `u128`, `^MyStruct`,
			// `MyBitField`, `quaternion128`, `matrix[4, 4]f32`, `engine.Color`, `[3]u8`, `string`, `int`, etc.).
			base = v.custom_type_name
		}
	}
	ck := vg_resolve_container_kind(v)
	switch ck {
	case .Single:
		return strings.clone(base, allocator)
	case .Slice:
		return fmt.aprintf("[]%s", base, allocator = allocator)
	case .Dynamic_Array:
		return fmt.aprintf("[dynamic]%s", base, allocator = allocator)
	case .Bounded_Array:
		cnt := v.array_count > 0 ? v.array_count : 8
		return fmt.aprintf("BP_Bounded_%s_%d", vg_sanitize_bp_token(base, context.temp_allocator), cnt, allocator = allocator)
	case .Fixed_Array:
		cnt := v.array_count > 0 ? v.array_count : 8
		return fmt.aprintf("[%d]%s", cnt, base, allocator = allocator)
	}
	return strings.clone(base, allocator)
}

vg_has_tick_event :: proc(g: ^Visual_Graph) -> bool {
	if g == nil do return false
	for n in g.nodes {
		if n.kind == .Event_Tick && n.enabled do return true
	}
	return false
}

vg_has_using_space :: proc(g: ^Visual_Graph, space_id: string) -> bool {
	if g == nil do return false
	for s in g.using_spaces {
		if s == space_id do return true
	}
	return false
}

vg_toggle_using_space :: proc(g: ^Visual_Graph, space_id: string) -> bool {
	if g == nil || space_id == "" do return false
	for s, i in g.using_spaces {
		if s == space_id {
			delete(s)
			ordered_remove(&g.using_spaces, i)
			return false
		}
	}
	append(&g.using_spaces, strings.clone(space_id))
	return true
}

vg_ensure_default_spaces :: proc(g: ^Visual_Graph) {
	if g == nil || len(g.using_spaces) > 0 do return
	append(&g.using_spaces, strings.clone("self"))
	append(&g.using_spaces, strings.clone("hot"))
	append(&g.using_spaces, strings.clone("math"))
	append(&g.using_spaces, strings.clone("linalg"))
}

_vg_destroy_pin_strings :: proc(p: ^VG_Pin_Def) {
	delete(p.name)
	delete(p.default_str)
	delete(p.custom_type_name)
	delete(p.split_parent_name)
	delete(p.split_field_name)
	delete(p.enum_variants)
	delete(p.bound_expr)
}

// Sets or clears an AnimGraph-style inline pin binding (`"st.Color"`, `"self"`, etc.) on `p`.
vg_pin_set_bound_expr :: proc(p: ^VG_Pin_Def, expr: string) {
	if p == nil do return
	if p.bound_expr != "" {
		delete(p.bound_expr)
		p.bound_expr = ""
	}
	trimmed := strings.trim_space(expr)
	if trimmed != "" {
		p.bound_expr = strings.clone(trimmed)
	}
}

// Extracts the `Visual_Graph` state variable name from an inline `bound_expr` (`"st.Color"` / `"Color"`).
vg_pin_bound_var_name :: proc(g: ^Visual_Graph, expr: string) -> (var_name: string, ok: bool) {
	if g == nil || expr == "" do return "", false
	e := strings.trim_space(expr)
	if strings.has_prefix(e, "&") do e = strings.trim_space(e[1:])
	if dot := strings.index_byte(e, '.'); dot > 0 && dot + 1 < len(e) {
		pfx := e[:dot]
		if pfx == "st" || pfx == "state" || pfx == "bp" || pfx == "_bp" {
			cand := e[dot + 1:]
			if !strings.contains_any(cand, ".()[]+-*/ ") && vg_find_var_index(g, cand) >= 0 {
				return cand, true
			}
		}
		return "", false
	}
	if !strings.contains_any(e, ".()[]+-*/ ") && vg_find_var_index(g, e) >= 0 {
		return e, true
	}
	return "", false
}

// Resolves both 2-segment (`st.<var>`) and 3-segment (`st.<struct_or_bf>.<field>`) Quick-Bind expressions.
vg_resolve_bound_expr_target :: proc(g: ^Visual_Graph, expr: string) -> (
	var_idx:     int,
	field_idx:   int,
	is_bitfield: bool,
	target_pin:  VG_Pin_Def,
	ok:          bool,
) {
	if g == nil || expr == "" do return -1, -1, false, {}, false
	e := strings.trim_space(expr)
	if strings.has_prefix(e, "&") do e = strings.trim_space(e[1:])
	if strings.contains_any(e, "()[]+-*/ ") do return -1, -1, false, {}, false
	parts := strings.split(e, ".", context.temp_allocator)
	// Strip leading `st.` / `state.` prefix when present (or bare `<var>` / `<var>.<field>`).
	var_nm := ""
	fld_nm := ""
	if len(parts) == 1 {
		var_nm = parts[0]
	} else if len(parts) == 2 {
		is_st_pfx := parts[0] == "st" || parts[0] == "state" || parts[0] == "bp" || parts[0] == "_bp"
		if is_st_pfx {
			var_nm = parts[1]
		} else if vi0 := vg_find_var_index(g, parts[0]); vi0 >= 0 {
			var_nm = parts[0]
			fld_nm = parts[1]
		}
	} else if len(parts) == 3 {
		is_st_pfx := parts[0] == "st" || parts[0] == "state" || parts[0] == "bp" || parts[0] == "_bp"
		if !is_st_pfx do return -1, -1, false, {}, false
		var_nm = parts[1]
		fld_nm = parts[2]
	} else {
		return -1, -1, false, {}, false
	}
	vi := vg_find_var_index(g, var_nm)
	if vi < 0 do return -1, -1, false, {}, false
	v := g.variables[vi]
	if fld_nm == "" {
		return vi, -1, false, VG_Pin_Def{
			pin_type         = v.pin_type,
			custom_type_name = v.custom_type_name,
			container_kind   = vg_resolve_container_kind(v),
			is_array         = vg_resolve_container_kind(v) != .Single,
			is_addressable   = true,
		}, true
	}
	if v.pin_type != .Struct_Val || v.custom_type_name == "" || vg_resolve_container_kind(v) != .Single {
		return -1, -1, false, {}, false
	}
	// Resolve struct fields via `vg_struct_layout` so `field_idx` matches `_eval_read_struct_or_bf_field` 1:1
	// (including inherited `using_parent_name` fields prepended into the flattened layout!).
	if vg_find_struct_decl(g, v.custom_type_name) != nil {
		fl, _, _ := vg_struct_layout(g, v.custom_type_name, context.temp_allocator)
		for sf, sfi in fl {
			if sf.name == fld_nm {
				return vi, sfi, sf.bit_width > 0, VG_Pin_Def{
					pin_type         = sf.pin_type,
					custom_type_name = sf.custom_type,
					container_kind   = sf.container_kind,
					is_array         = sf.container_kind != .Single,
					is_addressable   = sf.bit_width == 0,
				}, true
			}
		}
	}
	// Check `bit_field` members (preserving `b8`..`b64` bools and graph enum types)
	for &bf in g.bit_fields {
		if bf.name != v.custom_type_name do continue
		for bm, bmi in bf.fields {
			if bm.name == fld_nm {
				pt, ct := vg_bitfield_member_pin_type(g, bm.type_name)
				return vi, bmi, true, VG_Pin_Def{pin_type = pt, custom_type_name = ct}, true
			}
		}
	}
	return -1, -1, false, {}, false
}

// Maps an Odin `bit_field` member type string (`bool`, `b8`..`b64`, integer widths, or graph enum)
// to its exact `Hot_Pin_Type` + optional custom type name.
vg_bitfield_member_pin_type :: proc(g: ^Visual_Graph, raw_type: string) -> (pt: hot.Hot_Pin_Type, custom_type: string) {
	tn := strings.trim_space(raw_type)
	switch tn {
	case "bool":                       return .Bool, ""
	case "b8", "b16", "b32", "b64":    return .Bool, tn
	case "u8", "byte":                 return .U8, ""
	case "i8":                         return .I8, ""
	case "u16":                        return .U16, ""
	case "u16le", "u16be":             return .U16, tn
	case "i16":                        return .I16, ""
	case "i16le", "i16be":             return .I16, tn
	case "u32":                        return .U32, ""
	case "u32le", "u32be":             return .U32, tn
	case "i32":                        return .Int, ""
	case "i32le", "i32be":             return .Int, tn
	case "u64", "uint":                return .U64, ""
	case "u64le", "u64be", "uintptr":  return .U64, tn
	case "i64", "int":                 return .Int64, ""
	case "i64le", "i64be":             return .Int64, tn
	}
	if g != nil && vg_find_enum_decl(g, tn) != nil {
		return .Enum_U8, tn
	}
	return .U8, tn
}

// Returns true when state variable `v` can be inline-bound onto input pin `p`.
vg_pin_can_bind_var :: proc(p: VG_Pin_Def, v: VG_Var_Decl) -> bool {
	if p.pin_type == .Exec || p.pin_type == .Delegate do return false
	if vg_pin_container_kind(p) != vg_resolve_container_kind(v) do return false
	if p.pin_type == v.pin_type {
		if (p.pin_type == .Struct_Val || p.pin_type == .Enum_U8 || p.pin_type == .BitSet_U8) &&
		   p.custom_type_name != "" && v.custom_type_name != "" {
			return p.custom_type_name == v.custom_type_name
		}
		if p.custom_type_name == "[3]u8" || v.custom_type_name == "[3]u8" {
			return p.custom_type_name == v.custom_type_name
		}
		if p.pass_mode == .By_Reference && (p.pin_type == .String || p.pin_type == .Asset) {
			return (p.custom_type_name == "string") == (v.custom_type_name == "string")
		}
		return true
	}
	// By-reference (`^T`) pins require exact matching underlying types — never cross-width casts!
	if p.pass_mode == .By_Reference do return false
	// Allow numeric & vector/quat interop matching wire compatibility
	is_num :: proc(pt: hot.Hot_Pin_Type) -> bool {
		#partial switch pt {
		case .Float, .F64, .Int, .Int64, .U8, .I8, .U16, .I16, .U32, .U64:
			return true
		}
		return false
	}
	if is_num(p.pin_type) && is_num(v.pin_type) do return true
	if (p.pin_type == .Vec4 && v.pin_type == .Quat) || (p.pin_type == .Quat && v.pin_type == .Vec4) do return true
	if (p.pin_type == .String && v.pin_type == .Asset) || (p.pin_type == .Asset && v.pin_type == .String) do return true
	return false
}

// Returns true when resolved Quick-Bind target `src` (variable or struct/bit_field member) can bind onto input pin `dst`.
vg_pin_can_bind_pin :: proc(dst, src: VG_Pin_Def) -> bool {
	if dst.pin_type == .Exec || dst.pin_type == .Delegate do return false
	if dst.pass_mode == .By_Reference && !src.is_addressable do return false
	if ok_c, _ := vg_can_connect_pins(src, dst); ok_c do return true
	if dst.pass_mode == .By_Reference do return false
	if vg_pin_container_kind(dst) != .Single || vg_pin_container_kind(src) != .Single do return false
	if _vg_is_numeric_scalar(dst.pin_type) && _vg_is_numeric_scalar(src.pin_type) do return true
	if (dst.pin_type == .String && src.pin_type == .Asset) || (dst.pin_type == .Asset && src.pin_type == .String) do return true
	return false
}

vg_destroy_node :: proc(n: ^VG_Node) {
	delete(n.title)
	delete(n.owner_proc)
	delete(n.var_name)
	delete(n.hot_proc_target)
	delete(n.call_import_path)
	delete(n.call_import_alias)
	delete(n.odin_body)
	delete(n.math_expr)
	delete(n.action_name)
	delete(n.delegate_name)
	delete(n.target_var_or_type)
	delete(n.doc_comment)
	delete(n.lifted_delay_proc)
	for &p in n.inputs  do _vg_destroy_pin_strings(&p)
	for &p in n.outputs do _vg_destroy_pin_strings(&p)
	delete(n.inputs)
	delete(n.outputs)
	n^ = {}
}

vg_destroy_graph :: proc(g: ^Visual_Graph) {
	if g.vm_prog != nil {
		vg_vm_destroy(g.vm_prog)
		g.vm_prog = nil
	}
	for rp in g.vm_retired_progs {
		if rp != nil do vg_vm_destroy(rp)
	}
	delete(g.vm_retired_progs)
	delete(g.name)
	delete(g.package_target)
	delete(g.primary_state_name)
	for s in g.using_spaces do delete(s)
	delete(g.using_spaces)
	for d in g.delegates do delete(d)
	delete(g.delegates)
	for &e in g.enums {
		delete(e.name)
		delete(e.backing_type)
		delete(e.bitset_name)
		delete(e.bitset_backing_type)
		for v in e.variants do delete(v)
		delete(e.variants)
		for vv in e.variant_values do delete(vv)
		delete(e.variant_values)
	}
	delete(g.enums)
	for &s in g.structs {
		delete(s.name)
		delete(s.using_parent_name)
		delete(s.using_field_name)
		for &f in s.fields {
			delete(f.name)
			delete(f.custom_type)
		}
		delete(s.fields)
	}
	delete(g.structs)
	for &bf in g.bit_fields {
		delete(bf.name)
		delete(bf.backing_type)
		for &m in bf.fields {
			delete(m.name)
			delete(m.type_name)
		}
		delete(bf.fields)
	}
	delete(g.bit_fields)
	for v in g.variables {
		delete(v.name)
		delete(v.default_str)
		delete(v.custom_type_name)
		delete(v.category)
		delete(v.tooltip_text)
		delete(v.default_f32_list)
	}
	delete(g.variables)
	for &n in g.nodes do vg_destroy_node(&n)
	delete(g.nodes)
	delete(g.wires)
	for &c in g.comments do delete(c.title)
	delete(g.comments)
	g^ = {}
}

vg_clone_node :: proc(n: ^VG_Node, allocator := context.allocator) -> VG_Node {
	if n == nil do return {}
	cn := n^
	cn.title              = n.title != "" ? strings.clone(n.title, allocator) : ""
	cn.owner_proc         = n.owner_proc != "" ? strings.clone(n.owner_proc, allocator) : ""
	cn.var_name           = n.var_name != "" ? strings.clone(n.var_name, allocator) : ""
	cn.hot_proc_target    = n.hot_proc_target != "" ? strings.clone(n.hot_proc_target, allocator) : ""
	cn.call_import_path   = n.call_import_path != "" ? strings.clone(n.call_import_path, allocator) : ""
	cn.call_import_alias  = n.call_import_alias != "" ? strings.clone(n.call_import_alias, allocator) : ""
	cn.odin_body          = n.odin_body != "" ? strings.clone(n.odin_body, allocator) : ""
	cn.math_expr          = n.math_expr != "" ? strings.clone(n.math_expr, allocator) : ""
	cn.action_name        = n.action_name != "" ? strings.clone(n.action_name, allocator) : ""
	cn.delegate_name      = n.delegate_name != "" ? strings.clone(n.delegate_name, allocator) : ""
	cn.target_var_or_type = n.target_var_or_type != "" ? strings.clone(n.target_var_or_type, allocator) : ""
	cn.doc_comment        = n.doc_comment != "" ? strings.clone(n.doc_comment, allocator) : ""
	cn.lifted_delay_proc  = n.lifted_delay_proc != "" ? strings.clone(n.lifted_delay_proc, allocator) : ""
	cn.inputs             = make([dynamic]VG_Pin_Def, len(n.inputs), allocator)
	cn.outputs            = make([dynamic]VG_Pin_Def, len(n.outputs), allocator)
	for &p, pi in n.inputs  do cn.inputs[pi] = _vg_clone_pin(&p, allocator)
	for &p, pi in n.outputs do cn.outputs[pi] = _vg_clone_pin(&p, allocator)
	return cn
}

VG_Graph_Clipboard :: struct {
	nodes: [dynamic]VG_Node,
	wires: [dynamic]VG_Wire,
}

vg_destroy_clipboard :: proc(cb: ^VG_Graph_Clipboard) {
	if cb == nil do return
	for &n in cb.nodes do vg_destroy_node(&n)
	delete(cb.nodes)
	delete(cb.wires)
	cb^ = {}
}

// Copies the selected nodes and all internal wires between them into `cb` (deep-cloned, allocator-safe).
vg_copy_nodes_to_clipboard :: proc(g: ^Visual_Graph, uids: []int, cb: ^VG_Graph_Clipboard, allocator := context.allocator) -> int {
	if g == nil || cb == nil do return 0
	prev := context.allocator
	context.allocator = allocator
	defer context.allocator = prev

	vg_destroy_clipboard(cb)
	if len(uids) == 0 do return 0

	sel_set := make(map[int]bool, len(uids) * 2, context.temp_allocator)
	copied_proc_bodies := make(map[string]bool, 4, context.temp_allocator)
	for u in uids {
		if u <= 0 do continue
		sel_set[u] = true
		if en := vg_find_node(g, u); en != nil && en.kind == .Custom_Proc_Entry {
			pnm := en.hot_proc_target != "" ? en.hot_proc_target : en.title
			if pnm != "" do copied_proc_bodies[pnm] = true
		}
	}
	// When duplicating a standalone Custom Event / Procedure entry (with no body nodes explicitly
	// selected), bring along its entire owned subgraph body + wires! If the caller explicitly selected
	// a subset of nodes inside the proc, respect their exact selection.
	if len(copied_proc_bodies) > 0 {
		explicit_body := make(map[string]bool, 4, context.temp_allocator)
		for &n in g.nodes {
			if (n.uid in sel_set) && n.kind != .Custom_Proc_Entry && n.owner_proc != "" {
				explicit_body[n.owner_proc] = true
			}
		}
		for &n in g.nodes {
			if n.owner_proc != "" && (n.owner_proc in copied_proc_bodies) && !(n.owner_proc in explicit_body) {
				sel_set[n.uid] = true
			}
		}
	}

	for &n in g.nodes {
		if !(n.uid in sel_set) || n.inline_parent_uid != 0 do continue
		append(&cb.nodes, vg_clone_node(&n, allocator))
	}
	if len(cb.nodes) == 0 do return 0

	for w in g.wires {
		if (w.from_uid in sel_set) && (w.to_uid in sel_set) {
			append(&cb.wires, w)
		}
	}
	return len(cb.nodes)
}

@(private = "file")
_vg_has_lifecycle_node :: proc(g: ^Visual_Graph, kind: VG_Node_Kind) -> bool {
	if g == nil do return false
	for n in g.nodes do if n.kind == kind do return true
	return false
}

@(private = "package")
_vg_unique_custom_proc_name :: proc(g: ^Visual_Graph, base_name: string, allocator := context.temp_allocator) -> string {
	base := base_name != "" ? base_name : "On_Custom_Event"
	if vg_find_custom_proc_node(g, base) == nil {
		return strings.clone(base, allocator)
	}
	for sfx := 2; sfx < 10000; sfx += 1 {
		cand := fmt.tprintf("%s_%d", base, sfx)
		if vg_find_custom_proc_node(g, cand) == nil {
			return strings.clone(cand, allocator)
		}
	}
	return fmt.aprintf("%s_%d", base, g.next_uid + 1, allocator = allocator)
}

// Pastes nodes & internal wires from `cb` into `g`, remapping UIDs, auto-uniquifying duplicated
// Custom Event names, skipping duplicate singleton lifecycle events, and shifting positions by `offset`.
vg_paste_clipboard_into_graph :: proc(
	g:               ^Visual_Graph,
	cb:              ^VG_Graph_Clipboard,
	offset:          [2]f32 = {40, 40},
	active_subgraph: string = "",
	out_new_uids:    ^[dynamic]int = nil,
) -> int {
	if g == nil || cb == nil || len(cb.nodes) == 0 do return 0

	uid_map      := make(map[int]int, len(cb.nodes), context.temp_allocator)
	proc_rename  := make(map[string]string, 4, context.temp_allocator)
	copied_procs := make(map[string]bool, 4, context.temp_allocator)
	for &src_n in cb.nodes {
		if src_n.kind == .Custom_Proc_Entry {
			nm := src_n.hot_proc_target != "" ? src_n.hot_proc_target : src_n.title
			if nm != "" do copied_procs[nm] = true
		}
	}
	pasted_start := len(g.nodes)

	for &src_n in cb.nodes {
		// Never duplicate singleton lifecycle entry events if already present in target graph
		if (src_n.kind == .Event_Init || src_n.kind == .Event_Tick || src_n.kind == .Event_Destroy ||
		    src_n.kind == .Event_On_Trigger || src_n.kind == .Event_On_Hit ||
		    src_n.kind == .Event_On_Overlap_Enter || src_n.kind == .Event_On_Overlap_Exit) &&
		   _vg_has_lifecycle_node(g, src_n.kind) {
			continue
		}
		g.next_uid += 1
		new_uid := g.next_uid
		cn := vg_clone_node(&src_n, context.allocator)
		cn.uid           = new_uid
		cn.pos          += offset
		cn.code_authored = false
		cn.lifted_hash   = 0

		if cn.kind == .Custom_Proc_Entry {
			old_nm := cn.hot_proc_target != "" ? cn.hot_proc_target : cn.title
			uniq   := _vg_unique_custom_proc_name(g, old_nm, context.temp_allocator)
			if uniq != old_nm {
				proc_rename[strings.clone(old_nm, context.temp_allocator)] = strings.clone(uniq, context.temp_allocator)
			}
			delete(cn.hot_proc_target)
			cn.hot_proc_target = strings.clone(uniq)
			delete(cn.owner_proc)
			cn.owner_proc = strings.clone(uniq)
			delete(cn.title)
			cn.title = strings.clone(uniq)
		} else if !(cn.owner_proc in copied_procs) &&
		          cn.kind != .Event_Init && cn.kind != .Event_Tick && cn.kind != .Event_Destroy &&
		          cn.kind != .Event_On_Trigger && cn.kind != .Event_On_Hit &&
		          cn.kind != .Event_On_Overlap_Enter && cn.kind != .Event_On_Overlap_Exit &&
		          cn.kind != .Event_On_Gameplay_Event && cn.kind != .Event_Rig_Eval {
			delete(cn.owner_proc)
			cn.owner_proc = active_subgraph != "" ? strings.clone(active_subgraph) : ""
		}

		append(&g.nodes, cn)
		uid_map[src_n.uid] = new_uid
		if out_new_uids != nil do append(out_new_uids, new_uid)
	}

	// Update internal references within pasted subgraph if any pasted Custom_Proc_Entry was auto-renamed
	if len(proc_rename) > 0 {
		for ni := pasted_start; ni < len(g.nodes); ni += 1 {
			pn := &g.nodes[ni]
			if pn.kind == .Custom_Proc_Entry do continue
			if mapped_o, ok_o := proc_rename[pn.owner_proc]; ok_o {
				delete(pn.owner_proc)
				pn.owner_proc = strings.clone(mapped_o)
			}
			if mapped_t, ok_t := proc_rename[pn.hot_proc_target]; ok_t {
				delete(pn.hot_proc_target)
				pn.hot_proc_target = strings.clone(mapped_t)
				if pn.kind == .Call_Blueprint_Proc {
					delete(pn.title)
					pn.title = strings.clone(fmt.tprintf("Call %s()", mapped_t))
				}
			}
		}
	}

	for w in cb.wires {
		new_from, ok_f := uid_map[w.from_uid]
		new_to, ok_t   := uid_map[w.to_uid]
		if ok_f && ok_t {
			append(&g.wires, VG_Wire{
				from_uid = new_from,
				from_pin = w.from_pin,
				to_uid   = new_to,
				to_pin   = w.to_pin,
			})
		}
	}

	return len(g.nodes) - pasted_start
}

// One-step duplicate (`Ctrl+D`) for selected nodes + internal wires.
vg_duplicate_nodes_in_graph :: proc(
	g:               ^Visual_Graph,
	uids:            []int,
	offset:          [2]f32 = {40, 40},
	active_subgraph: string = "",
	out_new_uids:    ^[dynamic]int = nil,
) -> int {
	if g == nil || len(uids) == 0 do return 0
	tmp: VG_Graph_Clipboard
	defer vg_destroy_clipboard(&tmp)
	if vg_copy_nodes_to_clipboard(g, uids, &tmp, context.allocator) == 0 do return 0
	return vg_paste_clipboard_into_graph(g, &tmp, offset, active_subgraph, out_new_uids)
}

_vg_clone_pin :: proc(p: ^VG_Pin_Def, allocator: runtime.Allocator) -> VG_Pin_Def {
	out := p^
	out.name              = p.name != "" ? strings.clone(p.name, allocator) : ""
	out.default_str       = p.default_str != "" ? strings.clone(p.default_str, allocator) : ""
	out.custom_type_name  = p.custom_type_name != "" ? strings.clone(p.custom_type_name, allocator) : ""
	out.split_parent_name = p.split_parent_name != "" ? strings.clone(p.split_parent_name, allocator) : ""
	out.split_field_name  = p.split_field_name != "" ? strings.clone(p.split_field_name, allocator) : ""
	out.enum_variants     = p.enum_variants != "" ? strings.clone(p.enum_variants, allocator) : ""
	out.bound_expr        = p.bound_expr != "" ? strings.clone(p.bound_expr, allocator) : ""
	return out
}

@(private = "file")
_vg_pins_equal :: proc(a, b: []VG_Pin_Def) -> bool {
	if len(a) != len(b) do return false
	for i in 0 ..< len(a) {
		pa, pb := a[i], b[i]
		if pa.pin_type != pb.pin_type || pa.pass_mode != pb.pass_mode || pa.is_addressable != pb.is_addressable || pa.is_array != pb.is_array || pa.container_kind != pb.container_kind {
			return false
		}
		if pa.default_f32 != pb.default_f32 || pa.default_int != pb.default_int || pa.default_i64 != pb.default_i64 || pa.default_u64 != pb.default_u64 || pa.default_f64 != pb.default_f64 || pa.default_bool != pb.default_bool {
			return false
		}
		if pa.default_vec2 != pb.default_vec2 || pa.default_vec3 != pb.default_vec3 || pa.default_vec4 != pb.default_vec4 || pa.split_expanded != pb.split_expanded {
			return false
		}
		if pa.name != pb.name || pa.default_str != pb.default_str || pa.custom_type_name != pb.custom_type_name || pa.split_parent_name != pb.split_parent_name || pa.split_field_name != pb.split_field_name || pa.enum_variants != pb.enum_variants || pa.bound_expr != pb.bound_expr {
			return false
		}
	}
	return true
}

vg_clone_graph :: proc(src: ^Visual_Graph, allocator := context.allocator) -> Visual_Graph {
	if src == nil do return {}
	dst := Visual_Graph{
		name                 = src.name != "" ? strings.clone(src.name, allocator) : "",
		domain               = src.domain,
		package_target       = src.package_target != "" ? strings.clone(src.package_target, allocator) : "",
		primary_state_name   = src.primary_state_name != "" ? strings.clone(src.primary_state_name, allocator) : "",
		next_uid             = src.next_uid,
		code_authored_source = src.code_authored_source,
		lifted_state_hash    = src.lifted_state_hash,
		using_spaces         = make([dynamic]string, len(src.using_spaces), allocator),
		delegates      = make([dynamic]string, len(src.delegates), allocator),
		enums          = make([dynamic]VG_Enum_Decl, len(src.enums), allocator),
		structs        = make([dynamic]VG_Struct_Decl, len(src.structs), allocator),
		bit_fields     = make([dynamic]VG_Bit_Field_Decl, len(src.bit_fields), allocator),
		variables      = make([dynamic]VG_Var_Decl, len(src.variables), allocator),
		nodes          = make([dynamic]VG_Node, len(src.nodes), allocator),
		wires          = make([dynamic]VG_Wire, len(src.wires), allocator),
		comments       = make([dynamic]VG_Comment_Box, len(src.comments), allocator),
	}
	for s, i in src.using_spaces {
		dst.using_spaces[i] = s != "" ? strings.clone(s, allocator) : ""
	}
	for d, i in src.delegates {
		dst.delegates[i] = d != "" ? strings.clone(d, allocator) : ""
	}
	for &e, ei in src.enums {
		ce := VG_Enum_Decl{
			name                = e.name != "" ? strings.clone(e.name, allocator) : "",
			backing_type        = e.backing_type != "" ? strings.clone(e.backing_type, allocator) : "",
			variants            = make([dynamic]string, len(e.variants), allocator),
			variant_values      = len(e.variant_values) > 0 ? make([dynamic]string, len(e.variant_values), allocator) : nil,
			has_bitset          = e.has_bitset,
			bitset_name         = e.bitset_name != "" ? strings.clone(e.bitset_name, allocator) : "",
			bitset_backing_type = e.bitset_backing_type != "" ? strings.clone(e.bitset_backing_type, allocator) : "",
			code_authored       = e.code_authored,
			source_line         = e.source_line,
			lifted_hash         = e.lifted_hash,
		}
		for v, vi in e.variants {
			ce.variants[vi] = v != "" ? strings.clone(v, allocator) : ""
		}
		for vv, vvi in e.variant_values {
			ce.variant_values[vvi] = vv != "" ? strings.clone(vv, allocator) : ""
		}
		dst.enums[ei] = ce
	}
	for &s, si in src.structs {
		cs := VG_Struct_Decl{
			name                 = s.name != "" ? strings.clone(s.name, allocator) : "",
			using_parent_name    = s.using_parent_name != "" ? strings.clone(s.using_parent_name, allocator) : "",
			using_field_name     = s.using_field_name != "" ? strings.clone(s.using_field_name, allocator) : "",
			fields               = make([dynamic]VG_Struct_Field, len(s.fields), allocator),
			code_authored        = s.code_authored,
			source_line          = s.source_line,
			lifted_hash          = s.lifted_hash,
			has_rich_odin_syntax = s.has_rich_odin_syntax,
		}
		for &f, fi in s.fields {
			cf := f
			cf.name        = f.name != "" ? strings.clone(f.name, allocator) : ""
			cf.custom_type = f.custom_type != "" ? strings.clone(f.custom_type, allocator) : ""
			cs.fields[fi] = cf
		}
		dst.structs[si] = cs
	}
	for &bf, bfi in src.bit_fields {
		cbf := VG_Bit_Field_Decl{
			name          = bf.name != "" ? strings.clone(bf.name, allocator) : "",
			backing_type  = bf.backing_type != "" ? strings.clone(bf.backing_type, allocator) : "",
			fields        = make([dynamic]VG_Bit_Field_Member, len(bf.fields), allocator),
			code_authored = bf.code_authored,
			source_line   = bf.source_line,
			lifted_hash   = bf.lifted_hash,
		}
		for &m, mi in bf.fields {
			cbf.fields[mi] = VG_Bit_Field_Member{
				name      = m.name != "" ? strings.clone(m.name, allocator) : "",
				type_name = m.type_name != "" ? strings.clone(m.type_name, allocator) : "",
				bit_width = m.bit_width,
			}
		}
		dst.bit_fields[bfi] = cbf
	}
	for &v, vi in src.variables {
		cv := v
		cv.name             = v.name != "" ? strings.clone(v.name, allocator) : ""
		cv.default_str      = v.default_str != "" ? strings.clone(v.default_str, allocator) : ""
		cv.custom_type_name = v.custom_type_name != "" ? strings.clone(v.custom_type_name, allocator) : ""
		cv.category         = v.category != "" ? strings.clone(v.category, allocator) : ""
		cv.tooltip_text     = v.tooltip_text != "" ? strings.clone(v.tooltip_text, allocator) : ""
		if len(v.default_f32_list) > 0 {
			cv.default_f32_list = make([dynamic]f32, len(v.default_f32_list), allocator)
			copy(cv.default_f32_list[:], v.default_f32_list[:])
		} else {
			cv.default_f32_list = nil
		}
		dst.variables[vi] = cv
	}
	for &n, ni in src.nodes {
		dst.nodes[ni] = vg_clone_node(&n, allocator)
	}
	copy(dst.wires[:], src.wires[:])
	for &c, ci in src.comments {
		dc := c
		dc.title = c.title != "" ? strings.clone(c.title, allocator) : ""
		dst.comments[ci] = dc
	}
	return dst
}

vg_graphs_equal :: proc(a, b: ^Visual_Graph) -> bool {
	if a == nil || b == nil do return a == b
	if a.domain != b.domain || a.next_uid != b.next_uid || a.name != b.name || a.package_target != b.package_target || a.primary_state_name != b.primary_state_name {
		return false
	}
	if len(a.using_spaces) != len(b.using_spaces) || len(a.delegates) != len(b.delegates) || len(a.enums) != len(b.enums) || len(a.structs) != len(b.structs) || len(a.bit_fields) != len(b.bit_fields) || len(a.variables) != len(b.variables) || len(a.nodes) != len(b.nodes) || len(a.wires) != len(b.wires) || len(a.comments) != len(b.comments) {
		return false
	}
	for i in 0 ..< len(a.using_spaces) do if a.using_spaces[i] != b.using_spaces[i] do return false
	for i in 0 ..< len(a.delegates)    do if a.delegates[i] != b.delegates[i]       do return false
	for i in 0 ..< len(a.enums) {
		ea, eb := &a.enums[i], &b.enums[i]
		if ea.name != eb.name || ea.backing_type != eb.backing_type || ea.has_bitset != eb.has_bitset || ea.bitset_name != eb.bitset_name || ea.bitset_backing_type != eb.bitset_backing_type || len(ea.variants) != len(eb.variants) || len(ea.variant_values) != len(eb.variant_values) do return false
		for vi in 0 ..< len(ea.variants) do if ea.variants[vi] != eb.variants[vi] do return false
		for vi in 0 ..< len(ea.variant_values) do if ea.variant_values[vi] != eb.variant_values[vi] do return false
	}
	for i in 0 ..< len(a.structs) {
		sa, sb := &a.structs[i], &b.structs[i]
		if sa.name != sb.name || sa.using_parent_name != sb.using_parent_name || sa.using_field_name != sb.using_field_name || len(sa.fields) != len(sb.fields) do return false
		for fi in 0 ..< len(sa.fields) {
			fa, fb := sa.fields[fi], sb.fields[fi]
			if fa.name != fb.name || fa.pin_type != fb.pin_type || fa.container_kind != fb.container_kind || fa.fixed_len != fb.fixed_len || fa.custom_type != fb.custom_type || fa.is_hidden != fb.is_hidden || fa.is_odin_string != fb.is_odin_string || fa.is_using != fb.is_using || fa.default_f32 != fb.default_f32 || fa.default_int != fb.default_int || fa.default_u64 != fb.default_u64 || fa.default_f64 != fb.default_f64 || fa.default_bool != fb.default_bool || fa.default_vec2 != fb.default_vec2 || fa.default_vec3 != fb.default_vec3 || fa.default_vec4 != fb.default_vec4 {
				return false
			}
		}
	}
	for i in 0 ..< len(a.bit_fields) {
		ba, bb := &a.bit_fields[i], &b.bit_fields[i]
		if ba.name != bb.name || ba.backing_type != bb.backing_type || len(ba.fields) != len(bb.fields) do return false
		for fi in 0 ..< len(ba.fields) {
			fa, fb := ba.fields[fi], bb.fields[fi]
			if fa.name != fb.name || fa.type_name != fb.type_name || fa.bit_width != fb.bit_width do return false
		}
	}
	for i in 0 ..< len(a.variables) {
		va, vb := &a.variables[i], &b.variables[i]
		if va.pin_type != vb.pin_type || va.is_array != vb.is_array || vg_resolve_container_kind(va^) != vg_resolve_container_kind(vb^) || va.array_count != vb.array_count || va.array_is_bounded != vb.array_is_bounded || va.instance_editable != vb.instance_editable || va.slider_min != vb.slider_min || va.slider_max != vb.slider_max {
			return false
		}
		if va.default_f32 != vb.default_f32 || va.default_int != vb.default_int || va.default_i64 != vb.default_i64 || va.default_u64 != vb.default_u64 || va.default_f64 != vb.default_f64 || va.default_bool != vb.default_bool || va.default_vec2 != vb.default_vec2 || va.default_vec3 != vb.default_vec3 || va.default_vec4 != vb.default_vec4 {
			return false
		}
		if va.name != vb.name || va.default_str != vb.default_str || va.custom_type_name != vb.custom_type_name || va.category != vb.category || va.tooltip_text != vb.tooltip_text {
			return false
		}
		if len(va.default_f32_list) != len(vb.default_f32_list) do return false
		for li in 0 ..< len(va.default_f32_list) do if va.default_f32_list[li] != vb.default_f32_list[li] do return false
	}
	for i in 0 ..< len(a.nodes) {
		na, nb := &a.nodes[i], &b.nodes[i]
		if na.uid != nb.uid || na.kind != nb.kind || na.pos != nb.pos || na.enabled != nb.enabled || na.proc_use_odin_body != nb.proc_use_odin_body || na.is_pure != nb.is_pure || na.var_as_ref != nb.var_as_ref || na.math_op != nb.math_op || na.per_object_ts != nb.per_object_ts || na.for_mode != nb.for_mode || na.loop_reverse != nb.loop_reverse || na.sub_op != nb.sub_op || na.trigger_edge != nb.trigger_edge || na.input_priority != nb.input_priority || na.consume_input != nb.consume_input || na.is_look_vector != nb.is_look_vector || na.debug_key_code != nb.debug_key_code {
			return false
		}
		if na.title != nb.title || na.owner_proc != nb.owner_proc || na.var_name != nb.var_name || na.hot_proc_target != nb.hot_proc_target || na.call_import_path != nb.call_import_path || na.call_import_alias != nb.call_import_alias || na.odin_body != nb.odin_body || na.math_expr != nb.math_expr || na.action_name != nb.action_name || na.delegate_name != nb.delegate_name || na.target_var_or_type != nb.target_var_or_type {
			return false
		}
		if !_vg_pins_equal(na.inputs[:], nb.inputs[:]) || !_vg_pins_equal(na.outputs[:], nb.outputs[:]) {
			return false
		}
	}
	for i in 0 ..< len(a.wires) {
		if a.wires[i] != b.wires[i] do return false
	}
	for i in 0 ..< len(a.comments) {
		ca, cb := &a.comments[i], &b.comments[i]
		if ca.title != cb.title || ca.pos != cb.pos || ca.size != cb.size || ca.color != cb.color do return false
	}
	return true
}

vg_find_node :: proc(g: ^Visual_Graph, uid: int) -> ^VG_Node {
	if g == nil do return nil
	for &n in g.nodes {
		if n.uid == uid do return &n
	}
	return nil
}

vg_find_custom_proc_node :: proc(g: ^Visual_Graph, proc_name: string) -> ^VG_Node {
	if g == nil || proc_name == "" do return nil
	for &n in g.nodes {
		if n.kind == .Custom_Proc_Entry && n.inline_parent_uid == 0 && (n.hot_proc_target == proc_name || n.title == proc_name) {
			return &n
		}
	}
	return nil
}

// Finds a top-level local procedure definition (`Custom_Proc_Entry` or non-inline-stmt `Odin_Function_Node`)
// in `g` by name (`hot_proc_target` or `title`).
vg_find_local_proc_node :: proc(g: ^Visual_Graph, proc_name: string) -> ^VG_Node {
	if g == nil || proc_name == "" do return nil
	if en := vg_find_custom_proc_node(g, proc_name); en != nil do return en
	for &n in g.nodes {
		if n.inline_parent_uid != 0 || n.kind != .Odin_Function_Node do continue
		if vg_is_inline_odin_stmt_node(&n) do continue
		if n.hot_proc_target == proc_name || n.title == proc_name {
			return &n
		}
	}
	return nil
}

// Finds the transient docked Entry node (`Custom_Proc_Entry`) inside an inline-expanded bubble host.
vg_find_inline_entry_node :: proc(g: ^Visual_Graph, parent_uid: int) -> ^VG_Node {
	if g == nil || parent_uid <= 0 do return nil
	for &n in g.nodes {
		if n.inline_parent_uid == parent_uid && n.kind == .Custom_Proc_Entry {
			return &n
		}
	}
	return nil
}

vg_find_var_index :: proc(g: ^Visual_Graph, name: string) -> int {
	if g == nil do return -1
	for v, i in g.variables {
		if v.name == name do return i
	}
	return -1
}

// Enforces type compatibility, `Delegate` matching, AND `Copy (T)` vs `^Ref (^T)` addressability!
@(private = "file")
_vg_custom_type_compatible :: proc(a, b: string) -> bool {
	if a == "" || b == "" || a == b do return true
	dot_a := strings.last_index_byte(a, '.')
	dot_b := strings.last_index_byte(b, '.')
	// If both are explicitly package-qualified, require exact package + type match.
	if dot_a >= 0 && dot_b >= 0 do return false
	bare_a := dot_a >= 0 ? a[dot_a + 1:] : a
	bare_b := dot_b >= 0 ? b[dot_b + 1:] : b
	return bare_a == bare_b
}

// Returns true when an input pin accepts a direct `◇ Delegate` wire from a Custom Event node
// (including `hot.bind_input`'s `target_proc` string parameter, Unreal Bind-Event style!).
vg_pin_accepts_delegate :: proc(p: VG_Pin_Def) -> bool {
	if p.pin_type == .Delegate do return true
	if p.pin_type == .String && vg_pin_container_kind(p) == .Single {
		return p.name == "target_proc" || p.name == "proc_name" || p.name == "callback_proc"
	}
	return false
}

vg_can_connect_pins :: proc(src: VG_Pin_Def, dst: VG_Pin_Def) -> (ok: bool, reason: string) {
	if src.pin_type == .Delegate && vg_pin_accepts_delegate(dst) {
		return true, ""
	}
	vec4_quat_compat := (src.pin_type == .Vec4 && dst.pin_type == .Quat) || (src.pin_type == .Quat && dst.pin_type == .Vec4)
	if src.pin_type != dst.pin_type && !vec4_quat_compat {
		if dst.pin_type == .Delegate || src.pin_type == .Delegate {
			return false, "Delegate pins only connect to Blueprint Procedure (Delegate) or target_proc pins!"
		}
		return false, "Pin data types do not match"
	}
	src_ck := vg_pin_container_kind(src)
	dst_ck := vg_pin_container_kind(dst)
	if (src_ck != .Single) != (dst_ck != .Single) {
		return false, "Array/Slice pin cannot connect directly to scalar pin"
	}
	if src_ck != dst_ck && dst_ck != .Slice {
		return false, "Array container kinds do not match (target requires exact array layout)"
	}
	if !_vg_custom_type_compatible(src.custom_type_name, dst.custom_type_name) {
		return false, "Custom enum/struct types do not match"
	}
	if src.pin_type == .Exec || src.pin_type == .Delegate {
		return true, ""
	}
	// CRITICAL INVARIANT: A `By_Reference (^T)` input pin MUST receive an addressable lvalue with matching ABI layout!
	if dst.pass_mode == .By_Reference {
		if !src.is_addressable {
			return false, "Reference (^T) pin requires an addressable Variable or Transform field (^Ref output), not a temporary rvalue!"
		}
		if (dst.pin_type == .String || dst.pin_type == .Asset) && (src.custom_type_name == "string") != (dst.custom_type_name == "string") {
			return false, "Reference string (^string vs ^cstring) layouts do not match"
		}
	}
	return true, ""
}

_vg_is_numeric_scalar :: #force_inline proc "contextless" (pt: hot.Hot_Pin_Type) -> bool {
	return _pin_is_numeric_scalar(pt)
}

_vg_is_display_stringable :: #force_inline proc(pt: hot.Hot_Pin_Type) -> bool {
	return pt in (bit_set[hot.Hot_Pin_Type]{.Int, .Int64, .Float, .U8, .I8, .U16, .I16, .U32, .U64, .F64, .Bool, .Vec2, .Vec3, .Vec4, .Quat, .Enum_U8, .Gameplay_Tag})
}

// Strict safe auto-conversion rules for Visual Graph pins:
// - BANS unchecked `Raw_Ptr` auto-casts (no blind `(cast(^T)p)^` or `Entity.index -> rawptr`).
// - BANS silent `Float/Int <-> Enum_U8` and `numeric <-> Gameplay_Tag` corruption.
// - BANS silent `Vec -> Float` scalar truncation (use Split Pin `.x` explicitly).
// - BANS formatting numbers into callback/action-name string pins (`target_proc`, `action_name`).
vg_are_types_autocastable :: proc(src: VG_Pin_Def, dst: VG_Pin_Def) -> bool {
	if src.pin_type == dst.pin_type do return false
	if src.is_array || dst.is_array || src.container_kind != .Single || dst.container_kind != .Single do return false
	if dst.pass_mode == .By_Reference do return false
	if src.pin_type == .Raw_Ptr || dst.pin_type == .Raw_Ptr do return false
	if dst.pin_type == .String {
		// Never auto-format numbers into delegate/action-name lookup pins!
		if vg_pin_accepts_delegate(dst) || dst.name == "action_name" || dst.name == "action" {
			return false
		}
		return _vg_is_display_stringable(src.pin_type)
	}
	if _vg_is_numeric_scalar(src.pin_type) && _vg_is_numeric_scalar(dst.pin_type) do return true
	// Vector narrowing between vectors only (`Vec4 -> Vec3/Vec2`, `Vec3 -> Vec2`; use Split Pin for scalars)
	if src.pin_type == .Vec4 && dst.pin_type in (bit_set[hot.Hot_Pin_Type]{.Vec3, .Vec2}) do return true
	if src.pin_type == .Vec3 && dst.pin_type == .Vec2 do return true
	// Scalar splat to vector (`Float`/`F64` -> `Vec2`/`Vec3`/`Vec4`)
	if (src.pin_type == .Float || src.pin_type == .F64) && dst.pin_type in (bit_set[hot.Hot_Pin_Type]{.Vec2, .Vec3, .Vec4}) do return true
	return false
}

// Returns true when `src` can plug into a `.Math_Expr` wildcard input pin (any single non-Exec,
// non-Delegate, non-Array data value: numbers, bool, string, entity, enum, tag, pointer, vectors).
vg_can_connect_math_expr_wildcard :: proc(src: VG_Pin_Def) -> (ok: bool, reason: string) {
	if src.pin_type == .Exec || src.pin_type == .Delegate {
		return false, "Expression input pins only accept data values (not Exec or Delegate pins)"
	}
	if vg_pin_container_kind(src) != .Single || src.is_array {
		return false, "Expression input pins accept single values (use Array Op to read an element first)"
	}
	return true, ""
}

vg_can_connect_or_autocast_pins :: proc(src: VG_Pin_Def, dst: VG_Pin_Def) -> (direct_ok: bool, needs_cast: bool, reason: string) {
	if ok, r := vg_can_connect_pins(src, dst); ok {
		return true, false, ""
	} else {
		if vg_are_types_autocastable(src, dst) {
			return false, true, ""
		}
		return false, false, r
	}
}

vg_can_split_pin :: proc(g: ^Visual_Graph, p: VG_Pin_Def, is_output := false) -> bool {
	if p.split_expanded || p.split_parent_name != "" || p.is_array || (!is_output && p.pass_mode == .By_Reference) {
		return false
	}
	#partial switch p.pin_type {
	case .Vec2, .Vec3, .Vec4, .Quat:
		return true
	case .Struct_Val:
		if vg_find_struct_decl(g, p.custom_type_name) != nil || vg_find_bit_field_decl(g, p.custom_type_name) != nil {
			fields, _, _ := vg_struct_layout(g, p.custom_type_name, context.temp_allocator)
			return len(fields) > 0
		}
		if p.custom_type_name != "" {
			cat_fields := proc_catalog_find_type_fields(p.custom_type_name, "", context.temp_allocator)
			return len(cat_fields) > 0
		}
	}
	return false
}

_remove_wires_on_pin_and_shift :: proc(g: ^Visual_Graph, node_uid: int, is_output: bool, pin_idx: int) {
	if g == nil do return
	for wi := len(g.wires) - 1; wi >= 0; wi -= 1 {
		w := &g.wires[wi]
		if is_output {
			if w.from_uid == node_uid {
				if w.from_pin == pin_idx {
					ordered_remove(&g.wires, wi)
				} else if w.from_pin > pin_idx {
					w.from_pin -= 1
				}
			}
		} else {
			if w.to_uid == node_uid {
				if w.to_pin == pin_idx {
					ordered_remove(&g.wires, wi)
				} else if w.to_pin > pin_idx {
					w.to_pin -= 1
				}
			}
		}
	}
}

vg_split_pin_inline :: proc(g: ^Visual_Graph, node_uid: int, is_output: bool, pin_idx: int) -> bool {
	n := vg_find_node(g, node_uid)
	if n == nil do return false
	pins := is_output ? &n.outputs : &n.inputs
	if pin_idx < 0 || pin_idx >= len(pins^) do return false
	p := &pins^[pin_idx]
	if !vg_can_split_pin(g, p^, is_output) do return false

	// Disconnect any wire previously bound directly to the parent pin
	for wi := len(g.wires) - 1; wi >= 0; wi -= 1 {
		w := g.wires[wi]
		if (is_output && w.from_uid == node_uid && w.from_pin == pin_idx) ||
		   (!is_output && w.to_uid == node_uid && w.to_pin == pin_idx) {
			ordered_remove(&g.wires, wi)
		}
	}

	parent_name := strings.clone(p.name, context.temp_allocator)
	parent_addr := p.is_addressable
	p.split_expanded = true

	#partial switch p.pin_type {
	case .Vec2:
		comps := [2]struct{ f: string, def: f32 }{{"x", p.default_vec2.x}, {"y", p.default_vec2.y}}
		for c in comps {
			append(pins, VG_Pin_Def{
				name              = strings.clone(fmt.tprintf("%s.%s", parent_name, c.f)),
				pin_type          = .Float,
				is_addressable    = is_output && parent_addr,
				default_f32       = c.def,
				split_parent_name = strings.clone(parent_name),
				split_field_name  = strings.clone(c.f),
			})
		}
	case .Vec3:
		comps := [3]struct{ f: string, def: f32 }{{"x", p.default_vec3.x}, {"y", p.default_vec3.y}, {"z", p.default_vec3.z}}
		for c in comps {
			append(pins, VG_Pin_Def{
				name              = strings.clone(fmt.tprintf("%s.%s", parent_name, c.f)),
				pin_type          = .Float,
				is_addressable    = is_output && parent_addr,
				default_f32       = c.def,
				split_parent_name = strings.clone(parent_name),
				split_field_name  = strings.clone(c.f),
			})
		}
	case .Vec4, .Quat:
		def4 := p.pin_type == .Quat && p.default_vec4 == ({0, 0, 0, 0}) ? [4]f32{0, 0, 0, 1} : p.default_vec4
		comps := [4]struct{ f: string, def: f32 }{{"x", def4.x}, {"y", def4.y}, {"z", def4.z}, {"w", def4.w}}
		for c in comps {
			append(pins, VG_Pin_Def{
				name              = strings.clone(fmt.tprintf("%s.%s", parent_name, c.f)),
				pin_type          = .Float,
				is_addressable    = is_output && parent_addr,
				default_f32       = c.def,
				split_parent_name = strings.clone(parent_name),
				split_field_name  = strings.clone(c.f),
			})
		}
	case .Struct_Val:
		fl, _, _ := vg_struct_layout(g, p.custom_type_name, context.temp_allocator)
		if len(fl) > 0 {
			for f in fl {
				append(pins, VG_Pin_Def{
					name              = strings.clone(fmt.tprintf("%s.%s", parent_name, f.name)),
					pin_type          = f.pin_type,
					container_kind    = f.container_kind,
					is_array          = f.container_kind != .Single,
					custom_type_name  = f.custom_type != "" ? strings.clone(f.custom_type) : "",
					enum_variants     = f.enum_variants != "" ? strings.clone(f.enum_variants) : "",
					is_addressable    = is_output && parent_addr && f.bit_width == 0,
					split_parent_name = strings.clone(parent_name),
					split_field_name  = strings.clone(f.name),
				})
			}
		} else if p.custom_type_name != "" {
			cat_fields := proc_catalog_find_type_fields(p.custom_type_name, "", context.temp_allocator)
			for cf in cat_fields {
				append(pins, VG_Pin_Def{
					name              = strings.clone(fmt.tprintf("%s.%s", parent_name, cf.name)),
					pin_type          = cf.pin_type,
					container_kind    = cf.container,
					is_array          = cf.container != .Single,
					custom_type_name  = cf.custom_type != "" ? strings.clone(cf.custom_type) : "",
					enum_variants     = cf.enum_variants != "" ? strings.clone(cf.enum_variants) : "",
					is_addressable    = is_output && parent_addr,
					split_parent_name = strings.clone(parent_name),
					split_field_name  = strings.clone(cf.name),
				})
			}
		}
	}
	return true
}

vg_recombine_split_pin :: proc(g: ^Visual_Graph, node_uid: int, is_output: bool, pin_idx: int) -> bool {
	n := vg_find_node(g, node_uid)
	if n == nil do return false
	pins := is_output ? &n.outputs : &n.inputs
	if pin_idx < 0 || pin_idx >= len(pins^) do return false
	if !pins^[pin_idx].split_expanded do return false

	parent_name := strings.clone(pins^[pin_idx].name, context.temp_allocator)
	for i := len(pins^) - 1; i >= 0; i -= 1 {
		if pins^[i].split_parent_name == parent_name {
			_remove_wires_on_pin_and_shift(g, node_uid, is_output, i)
			_vg_destroy_pin_strings(&pins^[i])
			ordered_remove(pins, i)
		}
	}
	// Refresh parent index (in case any earlier pins shifted, though child pins always sit after parent)
	for &p in pins^ {
		if p.name == parent_name {
			p.split_expanded = false
		}
	}
	return true
}

// Returns the index (>= 0) of the first opposite-direction pin on `cand` that can legally
// connect with `drag_pin` (respecting `pin_type`, `is_array`, `custom_type_name`, `Copy T` vs `^Ref ^T`, and `Auto_Cast`),
// or `-1` if `cand` has no compatible pin.
vg_find_compatible_pin_on_node :: proc(drag_from_out: bool, drag_pin: VG_Pin_Def, cand: ^VG_Node, allow_autocast: bool = true) -> int {
	if cand == nil do return -1
	if drag_from_out {
		for ip, ii in cand.inputs {
			if ip.split_expanded do continue
			if ok, _ := vg_can_connect_pins(drag_pin, ip); ok do return ii
		}
		if allow_autocast {
			for ip, ii in cand.inputs {
				if ip.split_expanded do continue
				if vg_are_types_autocastable(drag_pin, ip) do return ii
			}
		}
	} else {
		for op, oi in cand.outputs {
			if op.split_expanded do continue
			if ok, _ := vg_can_connect_pins(op, drag_pin); ok do return oi
		}
		if allow_autocast {
			for op, oi in cand.outputs {
				if op.split_expanded do continue
				if vg_are_types_autocastable(op, drag_pin) do return oi
			}
		}
	}
	return -1
}

// Probes whether spawning `kind` with `custom_name` inside `g` yields a node with a legal
// opposite-direction pin for `drag_pin` using only `context.temp_allocator`.
vg_probe_compatible_pin :: proc(g: ^Visual_Graph, kind: VG_Node_Kind, custom_name: string, drag_from_out: bool, drag_pin: VG_Pin_Def) -> int {
	context.allocator = context.temp_allocator
	scratch: Visual_Graph
	if g != nil {
		scratch.name     = g.name
		scratch.domain   = g.domain
		scratch.next_uid = g.next_uid
		if len(g.variables) > 0 {
			scratch.variables = make([dynamic]VG_Var_Decl, len(g.variables), context.temp_allocator)
			copy(scratch.variables[:], g.variables[:])
		}
		if len(g.delegates) > 0 {
			scratch.delegates = make([dynamic]string, len(g.delegates), context.temp_allocator)
			copy(scratch.delegates[:], g.delegates[:])
		}
		if len(g.enums) > 0 {
			scratch.enums = make([dynamic]VG_Enum_Decl, len(g.enums), context.temp_allocator)
			copy(scratch.enums[:], g.enums[:])
		}
		if len(g.structs) > 0 {
			scratch.structs = make([dynamic]VG_Struct_Decl, len(g.structs), context.temp_allocator)
			copy(scratch.structs[:], g.structs[:])
		}
		if len(g.nodes) > 0 {
			scratch.nodes = make([dynamic]VG_Node, len(g.nodes), len(g.nodes) + 1, context.temp_allocator)
			copy(scratch.nodes[:], g.nodes[:])
		}
	}
	uid := vg_add_node(&scratch, kind, {}, custom_name)
	cand := vg_find_node(&scratch, uid)
	return vg_find_compatible_pin_on_node(drag_from_out, drag_pin, cand, false)
}
