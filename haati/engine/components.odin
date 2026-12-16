package engine

import "base:runtime"
import "core:reflect"
import "core:slice"
import "core:strings"
import hot "hot_api"

comp_init_base :: proc(comp: rawptr, owner: Transform_Handle) {
    w := ctx_world()
    t := pool_get(&w.transforms, Handle(owner))
    base := cast(^CompData)comp
    base.owner = owner
    base.enabled = true
    if t != nil && t.scene != nil {
        base.local_id = scene_new_lid(t.scene)
    }
}

transform_add_comp :: proc(tH: Transform_Handle, key: TypeKey) -> (Owned, rawptr) {
    w := ctx_world()
    t := pool_get(&w.transforms, Handle(tH))
    if t == nil do return {}, nil

    handle, pComp := world_pool_create(w, key)
    if pComp == nil do return {}, nil

    comp_init_base(pComp, tH)
    type_reset(key, pComp)

    base := cast(^CompData)pComp
    owned := Owned{handle = handle, local_id = base.local_id}
    if t.scene != nil && base.local_id != 0 {
        bimap_insert(&t.scene.local_ids, base.local_id, handle)
    }
    append(&t.components, owned)
    wg_mark_transform_dirty(Handle(tH))
    return owned, pComp
}

// Key-based get, the primitive under the typed accessors — for generic
// machinery that works in (TypeKey, rawptr) space and callers that hoist
// the key out of a hot loop. Symmetric with transform_add_comp.
transform_get_comp_key :: proc(tH: Transform_Handle, key: TypeKey) -> (Owned, rawptr) {
    w := ctx_world()
    t := pool_get(&w.transforms, Handle(tH))
    if t == nil do return {}, nil
    owned, idx := transform_find_comp(t, key)
    if idx < 0 do return {}, nil
    return owned, world_pool_get(w, owned.handle)
}

// The generated transform_get_comp's fallback: types without a generated
// fast path (package components) resolve through the type-key registry.
// No map lookup — every Owned entry carries its TypeKey, and key -> typeid
// is an array, so one pass over the (short) component list compares typeids.
_transform_get_comp_registered :: proc(tH: Transform_Handle, $T: typeid) -> (Owned, ^T) {
    w := ctx_world()
    t := pool_get(&w.transforms, Handle(tH))
    if t == nil do return {}, nil
    for c in t.components {
        if !_type_key_valid(c.handle.type_key) do continue
        if get_typeid_by_type_key(c.handle.type_key) != T do continue
        return c, cast(^T)world_pool_get(w, c.handle)
    }
    return {}, nil
}

// The generated transform_destroy_comp's fallback, same registry contract.
_transform_destroy_comp_registered :: proc(tH: Transform_Handle, $T: typeid) {
    w := ctx_world()
    t := pool_get(&w.transforms, Handle(tH))
    if t == nil do return
    for c, idx in t.components {
        if !_type_key_valid(c.handle.type_key) do continue
        if get_typeid_by_type_key(c.handle.type_key) != T do continue
        if ptr := world_pool_get(w, c.handle); ptr != nil do component_on_destroy(c.handle.type_key, ptr)
        world_pool_destroy(w, c.handle)
        ordered_remove(&t.components, idx)
        wg_mark_transform_dirty(Handle(tH))
        return
    }
}

transform_get_or_add_comp :: proc(tH: Transform_Handle, $T: typeid) -> (Owned, ^T) {
    owned, pComp := transform_get_comp(tH, T)
    if pComp != nil do return owned, pComp
    key, ok := get_type_key_by_typeid(T)
    if !ok do return {}, nil
    new_owned, raw := transform_add_comp(tH, key)
    return new_owned, cast(^T)raw
}

// Validates a VS bridge target entity handle and resolves its `^T` component in one step.
vs_resolve_entity_comp :: proc(entity_h: Handle, $T: typeid) -> (tH: Transform_Handle, comp: ^T, ok: bool) {
    w := ctx_world()
    if w == nil || entity_h == {} || !pool_valid(&w.transforms, entity_h) do return {}, nil, false
    tH = Transform_Handle(entity_h)
    _, comp = transform_get_comp(tH, T)
    return tH, comp, comp != nil
}

// Sibling component shortcut directly from any component pointer (`engine.get_comp(c, Light)`).
// Returns nil if `self_comp` is nil, detached, or its owning Transform lacks `T`.
get_comp :: proc(self_comp: ^$C, $T: typeid) -> ^T {
    if self_comp == nil do return nil
    owner := (cast(^CompData)self_comp).owner
    if owner == {} do return nil
    _, comp := transform_get_comp(owner, T)
    return comp
}

// Resolves a component (or `"Transform"`) on `tH` by struct type name (`"Light"`, `"Physics3D"`, etc.).
get_component_by_name_raw :: proc(tH: Transform_Handle, comp_name: string) -> (ptr: rawptr, byte_size: u32) {
    w := ctx_world()
    if w == nil || !pool_valid(&w.transforms, Handle(tH)) do return nil, 0
    name := strings.trim_space(comp_name)
    if dot := strings.last_index(name, "."); dot >= 0 && dot + 1 < len(name) {
        name = name[dot + 1:]
    }
    if name == "" do return nil, 0
    if name == "Transform" {
        return pool_get(&w.transforms, Handle(tH)), u32(size_of(Transform))
    }

    key, ok := reflect.enum_from_name(TypeKey, name)
    if !ok {
        names := reflect.enum_field_names(TypeKey)
        vals := reflect.enum_field_values(TypeKey)
        for n, idx in names {
            if strings.equal_fold(n, name) {
                key = TypeKey(vals[idx])
                ok = true
                break
            }
        }
    }
    if !ok do return nil, 0

    _, raw := transform_get_comp_key(tH, key)
    if raw != nil {
        if tid := get_typeid_by_type_key(key); tid != nil {
            if ti := type_info_of(tid); ti != nil {
                byte_size = u32(ti.size)
            }
        }
    }
    return raw, byte_size
}

transform_remove_comp :: proc(tH: Transform_Handle, comp_handle: Handle) {
    w := ctx_world()
    t := pool_get(&w.transforms, Handle(tH))
    if t == nil do return
    for i in 0 ..< len(t.components) {
        c := t.components[i]
        if c.handle.index == comp_handle.index && c.handle.generation == comp_handle.generation && c.handle.type_key == comp_handle.type_key {
            // An unknown component's entry has no instance (its package is
            // missing): the record goes with transform_remove_unknown_comp.
            if world_pool_valid(w, comp_handle) {
                if ptr := world_pool_get(w, comp_handle); ptr != nil do component_on_destroy(comp_handle.type_key, ptr)
                world_pool_destroy(w, comp_handle)
            }
            ordered_remove(&t.components, i)
            return
        }
    }
}

// The lifecycle tables (reset, cleanup, on_validate) are core's
// (core/type_lifecycle.odin): any @(typ_guid) type has them.

@(cleanup={type=string, priority=0})
type_cleanup_string_field :: proc(s: ^string) {
	if len(s^) > 0 do delete(s^)
	s^ = ""
}

component_on_destroy_procs: [TypeKey]proc(rawptr)

// A component instance leaves the world: its on_destroy_T (a physics body
// released, a voice stopped), then its cleanup_T frees what it owns. Runs on
// destroy and on removal, before the pool slot goes.
component_on_destroy :: proc(key: TypeKey, ptr: rawptr) {
	if fn := component_on_destroy_procs[key]; fn != nil do fn(ptr)
	type_cleanup(key, ptr)
}

// =============================================================================
// ZERO-HARDCODING GENERIC RTTI COMPONENT DISCOVERY & FIELD ACCESS
// =============================================================================
// Automatically discovers ALL registered built-in and user `@(component)` structs
// (plus `"Transform"`) via Odin `core:reflect` with zero hardcoded component switches.

@(private = "file")
_comp_resolve_type_and_ptr :: proc(tH: Transform_Handle, comp_name: string) -> (ptr: rawptr, tid: typeid, is_transform: bool) {
	w := ctx_world()
	if w == nil || !pool_valid(&w.transforms, Handle(tH)) do return nil, nil, false
	name := strings.trim_space(comp_name)
	if dot := strings.last_index(name, "."); dot >= 0 && dot + 1 < len(name) {
		name = name[dot + 1:]
	}
	if name == "" do return nil, nil, false
	if strings.equal_fold(name, "Transform") {
		return pool_get(&w.transforms, Handle(tH)), typeid_of(Transform), true
	}
	key, ok := reflect.enum_from_name(TypeKey, name)
	if !ok {
		names := reflect.enum_field_names(TypeKey)
		vals := reflect.enum_field_values(TypeKey)
		for n, idx in names {
			if strings.equal_fold(n, name) {
				key = TypeKey(vals[idx])
				ok = true
				break
			}
		}
	}
	if !ok do return nil, nil, false
	_, raw := transform_get_comp_key(tH, key)
	if raw == nil do return nil, nil, false
	return raw, get_typeid_by_type_key(key), false
}

// Lists all registered component type names (sorted, including `"Transform"`) for Blueprint Studio pickers.
component_list_registered_names :: proc(allocator := context.temp_allocator) -> []string {
	names := reflect.enum_field_names(TypeKey)
	out := make([dynamic]string, 0, len(names) + 1, allocator)
	append(&out, strings.clone("Transform", allocator))
	for n in names {
		if n == "" || n == "None" do continue
		if key, ok := reflect.enum_from_name(TypeKey, n); ok {
			if get_typeid_by_type_key(key) != nil {
				append(&out, strings.clone(n, allocator))
			}
		}
	}
	slice.sort(out[:])
	return out[:]
}

@(private = "file")
_collect_struct_field_names_rec :: proc(ti: ^runtime.Type_Info, out: ^[dynamic]string, seen: ^map[string]bool, alloc: runtime.Allocator, depth := 0) {
	if ti == nil || depth > 4 do return
	base := runtime.type_info_base(ti)
	st, is_st := base.variant.(^runtime.Type_Info_Struct)
	if !is_st || st == nil do return
	for fi in 0 ..< int(st.field_count) {
		fname := st.names[fi]
		tag := st.tags[fi]
		if fname == "" || fname == "_" do continue
		if strings.contains(tag, `inspect:"-"`) || strings.contains(tag, `json:"-"`) do continue
		if .Using in st.field_flags[fi] {
			if fname == "base" do continue // skip CompData internals except `enabled`
			_collect_struct_field_names_rec(st.types[fi], out, seen, alloc, depth + 1)
			continue
		}
		if !(fname in seen^) {
			seen^[fname] = true
			append(out, strings.clone(fname, alloc))
		}
	}
}

// Lists all editable/readable reflected field names for a registered component type (or `"Transform"`).
component_list_field_names :: proc(comp_name: string, allocator := context.temp_allocator) -> []string {
	name := strings.trim_space(comp_name)
	if dot := strings.last_index(name, "."); dot >= 0 && dot + 1 < len(name) do name = name[dot + 1:]
	if name == "" do return nil
	tid: typeid
	if strings.equal_fold(name, "Transform") {
		tid = typeid_of(Transform)
	} else {
		key, ok := reflect.enum_from_name(TypeKey, name)
		if !ok {
			names := reflect.enum_field_names(TypeKey)
			vals := reflect.enum_field_values(TypeKey)
			for n, idx in names {
				if strings.equal_fold(n, name) { key = TypeKey(vals[idx]); ok = true; break }
			}
		}
		if ok do tid = get_typeid_by_type_key(key)
	}
	if tid == nil do return nil
	out := make([dynamic]string, 0, 16, allocator)
	seen := make(map[string]bool, 16, context.temp_allocator)
	if tid != typeid_of(Transform) {
		seen["enabled"] = true
		append(&out, strings.clone("enabled", allocator))
	}
	_collect_struct_field_names_rec(type_info_of(tid), &out, &seen, allocator)
	return out[:]
}

@(private = "file")
_find_struct_field_rec :: proc(ti: ^runtime.Type_Info, field_name: string, base_off: uintptr = 0, depth := 0) -> (off: uintptr, fti: ^runtime.Type_Info, ok: bool) {
	if ti == nil || depth > 4 do return 0, nil, false
	base := runtime.type_info_base(ti)
	st, is_st := base.variant.(^runtime.Type_Info_Struct)
	if !is_st || st == nil do return 0, nil, false
	for fi in 0 ..< int(st.field_count) {
		if strings.equal_fold(st.names[fi], field_name) {
			return base_off + st.offsets[fi], st.types[fi], true
		}
	}
	for fi in 0 ..< int(st.field_count) {
		if .Using in st.field_flags[fi] {
			if fo, ft, found := _find_struct_field_rec(st.types[fi], field_name, base_off + st.offsets[fi], depth + 1); found {
				return fo, ft, true
			}
		}
	}
	return 0, nil, false
}

component_has_by_name :: proc(tH: Transform_Handle, comp_name: string) -> bool {
	ptr, _, _ := _comp_resolve_type_and_ptr(tH, comp_name)
	return ptr != nil
}

// Reads ANY reflected field of ANY registered component (or `"Transform"`) on `tH` into a `Hot_Slot`.
component_get_field_slot :: proc(tH: Transform_Handle, comp_name, field_name: string) -> (slot: hot.Hot_Slot, ok: bool) {
	ptr, tid, _ := _comp_resolve_type_and_ptr(tH, comp_name)
	if ptr == nil || tid == nil || field_name == "" do return {}, false
	off, fti, found := _find_struct_field_rec(type_info_of(tid), strings.trim_space(field_name))
	if !found || fti == nil do return {}, false
	fptr := rawptr(uintptr(ptr) + off)
	base := runtime.type_info_base(fti)

	#partial switch v in base.variant {
	case ^runtime.Type_Info_Float:
		switch base.size {
		case 4: return hot.Hot_Slot{pin_type = .Float, val_f32 = (cast(^f32)fptr)^}, true
		case 8: return hot.Hot_Slot{pin_type = .Float, val_f32 = f32((cast(^f64)fptr)^)}, true
		}
	case ^runtime.Type_Info_Boolean:
		return hot.Hot_Slot{pin_type = .Bool, val_bool = (cast(^bool)fptr)^}, true
	case ^runtime.Type_Info_Integer:
		iv: i32
		switch base.size {
		case 1: iv = v.signed ? i32((cast(^i8)fptr)^) : i32((cast(^u8)fptr)^)
		case 2: iv = v.signed ? i32((cast(^i16)fptr)^) : i32((cast(^u16)fptr)^)
		case 4: iv = v.signed ? (cast(^i32)fptr)^ : i32((cast(^u32)fptr)^)
		case 8: iv = v.signed ? i32((cast(^i64)fptr)^) : i32((cast(^u64)fptr)^)
		}
		return hot.Hot_Slot{pin_type = .Int, val_int = iv}, true
	case ^runtime.Type_Info_Enum:
		iv: i32
		switch base.size {
		case 1: iv = i32((cast(^u8)fptr)^)
		case 2: iv = i32((cast(^u16)fptr)^)
		case 4: iv = (cast(^i32)fptr)^
		case 8: iv = i32((cast(^i64)fptr)^)
		}
		return hot.Hot_Slot{pin_type = .Int, val_int = iv}, true
	case ^runtime.Type_Info_String:
		if !v.is_cstring {
			s := (cast(^string)fptr)^
			hot.slot_write_string_alloc(nil, &slot, s)
			return slot, true
		}
	case ^runtime.Type_Info_Array:
		elem_base := runtime.type_info_base(v.elem)
		if _, is_f := elem_base.variant.(^runtime.Type_Info_Float); is_f && elem_base.size == 4 {
			switch v.count {
			case 2:
				v2 := (cast(^[2]f32)fptr)^
				return hot.Hot_Slot{pin_type = .Vec2, val_vec2 = v2}, true
			case 3:
				return hot.Hot_Slot{pin_type = .Vec3, val_vec3 = (cast(^[3]f32)fptr)^}, true
			case 4:
				return hot.Hot_Slot{pin_type = .Vec4, val_vec4 = (cast(^[4]f32)fptr)^}, true
			}
		}
	case ^runtime.Type_Info_Quaternion:
		if base.size == 16 {
			q := (cast(^quaternion128)fptr)^
			return hot.Hot_Slot{pin_type = .Vec4, val_vec4 = {imag(q), jmag(q), kmag(q), real(q)}}, true
		}
	}
	return {}, false
}

// Writes a `Hot_Slot` value into ANY reflected field of ANY registered component (or `"Transform"`) on `tH`.
component_set_field_slot :: proc(tH: Transform_Handle, comp_name, field_name: string, val: ^hot.Hot_Slot) -> bool {
	if val == nil do return false
	ptr, tid, _ := _comp_resolve_type_and_ptr(tH, comp_name)
	if ptr == nil || tid == nil || field_name == "" do return false
	off, fti, found := _find_struct_field_rec(type_info_of(tid), strings.trim_space(field_name))
	if !found || fti == nil do return false
	fptr := rawptr(uintptr(ptr) + off)
	base := runtime.type_info_base(fti)

	wrote := false
	#partial switch v in base.variant {
	case ^runtime.Type_Info_Float:
		fv := hot.slot_read_f32(val)
		switch base.size {
		case 4: (cast(^f32)fptr)^ = fv; wrote = true
		case 8: (cast(^f64)fptr)^ = f64(fv); wrote = true
		}
	case ^runtime.Type_Info_Boolean:
		(cast(^bool)fptr)^ = hot.slot_read_bool(val); wrote = true
	case ^runtime.Type_Info_Integer:
		iv := hot.slot_read_int(val)
		switch base.size {
		case 1:
			if v.signed { (cast(^i8)fptr)^ = i8(iv) } else { (cast(^u8)fptr)^ = u8(max(iv, 0)) }
			wrote = true
		case 2:
			if v.signed { (cast(^i16)fptr)^ = i16(iv) } else { (cast(^u16)fptr)^ = u16(max(iv, 0)) }
			wrote = true
		case 4:
			if v.signed { (cast(^i32)fptr)^ = iv } else { (cast(^u32)fptr)^ = u32(max(iv, 0)) }
			wrote = true
		case 8:
			if v.signed { (cast(^i64)fptr)^ = i64(iv) } else { (cast(^u64)fptr)^ = u64(max(iv, 0)) }
			wrote = true
		}
	case ^runtime.Type_Info_Enum:
		iv := hot.slot_read_int(val)
		switch base.size {
		case 1: (cast(^u8)fptr)^ = u8(max(iv, 0)); wrote = true
		case 2: (cast(^u16)fptr)^ = u16(max(iv, 0)); wrote = true
		case 4: (cast(^i32)fptr)^ = iv; wrote = true
		case 8: (cast(^i64)fptr)^ = i64(iv); wrote = true
		}
	case ^runtime.Type_Info_String:
		if !v.is_cstring {
			dst := cast(^string)fptr
			new_s := hot.slot_read_string(val)
			cloned := new_s != "" ? strings.clone(new_s) : ""
			if len(dst^) > 0 do delete(dst^)
			dst^ = cloned
			wrote = true
		}
	case ^runtime.Type_Info_Array:
		elem_base := runtime.type_info_base(v.elem)
		if _, is_f := elem_base.variant.(^runtime.Type_Info_Float); is_f && elem_base.size == 4 {
			switch v.count {
			case 2:
				(cast(^[2]f32)fptr)^ = hot.slot_read_vec2(val)
				wrote = true
			case 3:
				(cast(^[3]f32)fptr)^ = hot.slot_read_vec3(val)
				wrote = true
			case 4:
				(cast(^[4]f32)fptr)^ = hot.slot_read_vec4(val)
				wrote = true
			}
		}
	case ^runtime.Type_Info_Quaternion:
		if base.size == 16 {
			v4 := hot.slot_read_vec4(val)
			(cast(^quaternion128)fptr)^ = quaternion(x = v4.x, y = v4.y, z = v4.z, w = v4.w)
			wrote = true
		}
	}
	if wrote {
		wg_mark_transform_dirty(Handle(tH))
	}
	return wrote
}
