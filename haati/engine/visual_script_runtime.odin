package engine

// Visual Script entity runtime: canary blobs, V2 field migration, sequences, timers/delays, bindings, play hooks & tick loop.

import "base:runtime"
import "core:encoding/uuid"
import "core:fmt"
import "core:math"
import "core:math/linalg"
import "core:mem"
import "core:path/filepath"
import "core:strings"
import "crash_journal"
import hot "hot_api"
import "input"

@(private = "file")
_vg_write_blob_canary :: #force_inline proc(buf: []u8, sz: int) {
	if sz < 0 || sz + VG_BLOB_TAIL_BYTES > len(buf) do return
	tail := VG_BLOB_CANARY_TAIL
	tag  := VG_BLOB_CANARY_HEAD ~ u64(sz)
	mem.copy(&buf[sz], &tail, size_of(u64))
	mem.copy(&buf[sz + 8], &tag, size_of(u64))
}

@(private = "file")
_vg_check_blob_canary :: #force_inline proc(buf: []u8, sz: int) -> bool {
	if sz <= 0 || sz + VG_BLOB_TAIL_BYTES > len(buf) do return true
	tail, tag: u64
	mem.copy(&tail, &buf[sz], size_of(u64))
	mem.copy(&tag, &buf[sz + 8], size_of(u64))
	return tail == VG_BLOB_CANARY_TAIL && tag == (VG_BLOB_CANARY_HEAD ~ u64(sz))
}

@(private = "package")
_vg_ensure_canary_blob_bb :: proc(bb: ^VG_Runtime_Blackboard, var_name: string, payload_bytes: int) -> []u8 {
	if bb == nil || var_name == "" do return nil
	sz := max(payload_bytes, 1)
	total := sz + VG_BLOB_TAIL_BYTES
	prev_alloc := context.allocator
	context.allocator = runtime.default_allocator()
	defer context.allocator = prev_alloc

	if bb.var_blobs == nil {
		bb.var_blobs = make(map[string][dynamic]u8, 4)
	}
	buf, exists := bb.var_blobs[var_name]
	if !exists {
		buf = make([dynamic]u8, total)
		_vg_write_blob_canary(buf[:], sz)
		bb.var_blobs[strings.clone(var_name)] = buf
		return buf[0:sz]
	}
	old_sz := len(buf) > VG_BLOB_TAIL_BYTES ? len(buf) - VG_BLOB_TAIL_BYTES : len(buf)
	if len(buf) < total {
		if old_sz > 0 && old_sz + VG_BLOB_TAIL_BYTES <= len(buf) {
			mem.zero(&buf[old_sz], VG_BLOB_TAIL_BYTES)
		}
		resize(&buf, total)
		_vg_write_blob_canary(buf[:], sz)
		bb.var_blobs[var_name] = buf
		return buf[0:sz]
	}
	return buf[0:old_sz]
}

visual_script_get_entity_var_blob_ptr :: proc(tH: Transform_Handle, var_name: string, byte_size: int) -> rawptr {
	if var_name == "" do return nil
	st := _get_or_create_entity_state(tH)
	if st == nil do return nil
	payload := _vg_ensure_canary_blob_bb(&st.bb, var_name, byte_size)
	return len(payload) > 0 ? rawptr(&payload[0]) : nil
}

// Persistent layout-hash-validated per-entity state blob (used by `hot.state(...)` and cross-delay captures).
visual_script_get_entity_state_blob :: proc(tH: Transform_Handle, state_key: string, byte_size: int, layout_hash: u64) -> (ptr: rawptr, was_reset: bool) {
	if state_key == "" do return nil, false
	st := _get_or_create_entity_state(tH)
	if st == nil do return nil, false
	bb := &st.bb
	sz := max(byte_size, 1)
	total := sz + VG_BLOB_TAIL_BYTES
	prev_alloc := context.allocator
	context.allocator = runtime.default_allocator()
	defer context.allocator = prev_alloc

	if bb.state_blobs == nil {
		bb.state_blobs = make(map[string]VG_State_Blob, 4)
	}
	entry, exists := bb.state_blobs[state_key]
	if !exists {
		buf := make([dynamic]u8, total)
		_vg_write_blob_canary(buf[:], sz)
		bb.state_blobs[strings.clone(state_key)] = VG_State_Blob{
			layout_hash  = layout_hash,
			payload_size = sz,
			buf          = buf,
		}
		return rawptr(&buf[0]), true
	}
	if entry.layout_hash != layout_hash || entry.payload_size != sz || len(entry.buf) < total {
		if len(entry.buf) > 0 {
			mem.zero(&entry.buf[0], len(entry.buf))
		}
		resize(&entry.buf, total)
		clear(&entry.fields)
		_vg_write_blob_canary(entry.buf[:], sz)
		entry.layout_hash  = layout_hash
		entry.payload_size = sz
		bb.state_blobs[state_key] = entry
		return rawptr(&entry.buf[0]), true
	}
	return rawptr(&entry.buf[0]), false
}

@(private = "file")
_vs_v2_migrated_blob_count: int

visual_script_migrated_blob_count :: proc() -> int {
	return _vs_v2_migrated_blob_count
}

@(private = "package")
_pin_is_numeric_scalar :: proc "contextless" (p: hot.Hot_Pin_Type) -> bool {
	#partial switch p {
	case .I8, .U8, .I16, .U16, .Int, .U32, .Int64, .U64, .Float, .F64:
		return true
	}
	return false
}

@(private = "file")
_read_numeric_scalar_f64 :: proc "contextless" (src: []u8, p: hot.Hot_Pin_Type) -> (fval: f64, ival: i64, ok: bool) {
	#partial switch p {
	case .I8:
		if len(src) >= 1 { v := transmute(i8)src[0]; return f64(v), i64(v), true }
	case .U8:
		if len(src) >= 1 { v := src[0]; return f64(v), i64(v), true }
	case .I16:
		if len(src) >= 2 { v := (cast(^i16)raw_data(src))^; return f64(v), i64(v), true }
	case .U16:
		if len(src) >= 2 { v := (cast(^u16)raw_data(src))^; return f64(v), i64(v), true }
	case .Int:
		if len(src) >= 4 { v := (cast(^i32)raw_data(src))^; return f64(v), i64(v), true }
	case .U32:
		if len(src) >= 4 { v := (cast(^u32)raw_data(src))^; return f64(v), i64(v), true }
	case .Int64:
		if len(src) >= 8 { v := (cast(^i64)raw_data(src))^; return f64(v), v, true }
	case .U64:
		if len(src) >= 8 { v := (cast(^u64)raw_data(src))^; return f64(v), i64(v), true }
	case .Float:
		if len(src) >= 4 { v := (cast(^f32)raw_data(src))^; return f64(v), i64(v), true }
	case .F64:
		if len(src) >= 8 { v := (cast(^f64)raw_data(src))^; return v, i64(v), true }
	}
	return 0, 0, false
}

@(private = "file")
_write_numeric_scalar_f64 :: proc "contextless" (dst: []u8, p: hot.Hot_Pin_Type, fval: f64, ival: i64) -> bool {
	#partial switch p {
	case .I8:
		if len(dst) >= 1 { dst[0] = transmute(u8)i8(ival); return true }
	case .U8:
		if len(dst) >= 1 { dst[0] = u8(max(ival, 0)); return true }
	case .I16:
		if len(dst) >= 2 { (cast(^i16)raw_data(dst))^ = i16(ival); return true }
	case .U16:
		if len(dst) >= 2 { (cast(^u16)raw_data(dst))^ = u16(max(ival, 0)); return true }
	case .Int:
		if len(dst) >= 4 { (cast(^i32)raw_data(dst))^ = i32(ival); return true }
	case .U32:
		if len(dst) >= 4 { (cast(^u32)raw_data(dst))^ = u32(max(ival, 0)); return true }
	case .Int64:
		if len(dst) >= 8 { (cast(^i64)raw_data(dst))^ = ival; return true }
	case .U64:
		if len(dst) >= 8 { (cast(^u64)raw_data(dst))^ = u64(max(ival, 0)); return true }
	case .Float:
		if len(dst) >= 4 { (cast(^f32)raw_data(dst))^ = f32(fval); return true }
	case .F64:
		if len(dst) >= 8 { (cast(^f64)raw_data(dst))^ = fval; return true }
	}
	return false
}

@(private = "file")
_pin_is_float_vec :: proc "contextless" (p: hot.Hot_Pin_Type) -> bool {
	return p == .Vec2 || p == .Vec3 || p == .Vec4
}

// Field-by-field hot state migrator: preserves matching fields across struct reordering,
// additions/removals, numeric widening/narrowing, and vector dimension resizing.
migrate_state_buffer_by_fields :: proc "contextless" (
	old_payload: []u8,
	old_fields:  []VG_Migrated_Field_Meta,
	new_payload: []u8,
	new_fields:  []hot.Hot_State_Field_Desc,
) -> (migrated_count: int) {
	for nf in new_fields {
		if nf.byte_size == 0 || int(nf.offset + nf.byte_size) > len(new_payload) do continue
		dst := new_payload[nf.offset : nf.offset + nf.byte_size]

		matched := false
		if nf.name_hash != 0 {
			for of in old_fields {
				if of.name_hash != nf.name_hash || of.byte_size == 0 do continue
				if int(of.offset + of.byte_size) > len(old_payload) do continue
				src := old_payload[of.offset : of.offset + of.byte_size]

				if of.pin_type == nf.pin_type && of.byte_size == nf.byte_size &&
				   ((of.pin_type != .Struct_Val && of.pin_type != .Raw_Ptr) || of.type_tag == nf.type_tag || of.type_tag == 0 || nf.type_tag == 0) {
					copy(dst, src)
					migrated_count += 1
					matched = true
					break
				}
				if _pin_is_numeric_scalar(of.pin_type) && _pin_is_numeric_scalar(nf.pin_type) {
					if fv, iv, ok := _read_numeric_scalar_f64(src, of.pin_type); ok {
						if _write_numeric_scalar_f64(dst, nf.pin_type, fv, iv) {
							migrated_count += 1
							matched = true
							break
						}
					}
				}
				if _pin_is_float_vec(of.pin_type) && _pin_is_float_vec(nf.pin_type) {
					if nf.has_default && nf.byte_size <= hot.HOT_FIELD_DEFAULT_MAX {
						def := nf.default_bytes
						copy(dst, def[:nf.byte_size])
					}
					n_copy := min(len(dst), len(src))
					copy(dst[:n_copy], src[:n_copy])
					migrated_count += 1
					matched = true
					break
				}
			}
		}

		if !matched && nf.has_default && nf.byte_size <= hot.HOT_FIELD_DEFAULT_MAX {
			def := nf.default_bytes
			copy(dst, def[:nf.byte_size])
		}
	}
	return migrated_count
}

@(private = "file")
_stamp_schema_fields :: proc(dst: ^[dynamic]VG_Migrated_Field_Meta, schema: ^hot.Hot_State_Schema_Desc) {
	clear(dst)
	if schema == nil || schema.field_count <= 0 || schema.fields == nil do return
	f_slice := schema.fields[:int(schema.field_count)]
	reserve(dst, len(f_slice))
	for fd in f_slice {
		append(dst, VG_Migrated_Field_Meta{
			name_hash = fd.name_hash,
			offset    = fd.offset,
			byte_size = fd.byte_size,
			pin_type  = fd.pin_type,
			type_tag  = fd.type_tag,
		})
	}
}

@(private = "file")
_apply_schema_defaults_to_fresh_buf :: proc "contextless" (payload: []u8, schema: ^hot.Hot_State_Schema_Desc) {
	if schema == nil || schema.field_count <= 0 || schema.fields == nil do return
	for fd in schema.fields[:int(schema.field_count)] {
		if !fd.has_default || fd.byte_size == 0 || fd.byte_size > hot.HOT_FIELD_DEFAULT_MAX do continue
		if int(fd.offset + fd.byte_size) <= len(payload) {
			def := fd.default_bytes
			copy(payload[fd.offset : fd.offset + fd.byte_size], def[:fd.byte_size])
		}
	}
}

// Non-allocating probe for an entity's persistent state blob (`hot.try_state`).
// NEVER creates entity state or allocates blobs when `tH` does not already own `state_key`.
visual_script_try_entity_state_blob :: proc(
	tH:          Transform_Handle,
	state_key:   string,
	layout_hash: u64,
	byte_size:   int,
) -> rawptr {
	if !_vs_rt.initialized || state_key == "" || tH == {} do return nil
	ek := _entity_key(tH)
	st, ok := _vs_rt.entities[ek]
	if !ok || st == nil || st.bb.state_blobs == nil do return nil
	entry, exists := st.bb.state_blobs[state_key]
	if !exists || len(entry.buf) == 0 do return nil
	if byte_size > 0 && entry.payload_size != byte_size do return nil
	if layout_hash != 0 && entry.layout_hash != 0 && entry.layout_hash != layout_hash do return nil
	return rawptr(&entry.buf[0])
}

// V2 persistent per-entity state blob with automatic field-by-field migration across struct edits.
visual_script_get_migrated_entity_state_blob :: proc(
	tH:            Transform_Handle,
	state_key:     string,
	schema:        ^hot.Hot_State_Schema_Desc,
	cartridge_gen: int,
) -> (ptr: rawptr, was_reset: bool, was_migrated: bool, gen_advanced: bool) {
	if state_key == "" || schema == nil do return nil, false, false, false
	st := _get_or_create_entity_state(tH)
	if st == nil do return nil, false, false, false
	bb := &st.bb
	sz := max(int(schema.total_size), 1)
	total := sz + VG_BLOB_TAIL_BYTES
	prev_alloc := context.allocator
	context.allocator = runtime.default_allocator()
	defer context.allocator = prev_alloc

	if bb.state_blobs == nil {
		bb.state_blobs = make(map[string]VG_State_Blob, 4)
	}
	entry, exists := bb.state_blobs[state_key]
	if !exists {
		buf := make([dynamic]u8, total)
		_apply_schema_defaults_to_fresh_buf(buf[:sz], schema)
		_vg_write_blob_canary(buf[:], sz)
		fields := make([dynamic]VG_Migrated_Field_Meta, 0, max(int(schema.field_count), 0))
		_stamp_schema_fields(&fields, schema)
		bb.state_blobs[strings.clone(state_key)] = VG_State_Blob{
			layout_hash   = schema.layout_hash,
			payload_size  = sz,
			last_seen_gen = cartridge_gen,
			buf           = buf,
			fields        = fields,
		}
		return rawptr(&buf[0]), true, false, false
	}

	// Fast O(1) path: identical field layout
	if entry.layout_hash == schema.layout_hash && entry.payload_size == sz && len(entry.buf) >= total {
		if cartridge_gen >= 0 && entry.last_seen_gen != cartridge_gen {
			gen_advanced        = true
			entry.last_seen_gen = cartridge_gen
			bb.state_blobs[state_key] = entry
		}
		return rawptr(&entry.buf[0]), false, false, gen_advanced
	}

	// Schema layout changed: migrate field-by-field if field metadata exists on both sides!
	old_gen := entry.last_seen_gen
	if len(entry.fields) > 0 && schema.field_count > 0 && schema.fields != nil && len(entry.buf) >= entry.payload_size {
		new_buf := make([dynamic]u8, total)
		migrate_state_buffer_by_fields(
			entry.buf[:entry.payload_size],
			entry.fields[:],
			new_buf[:sz],
			schema.fields[:int(schema.field_count)],
		)
		_vg_write_blob_canary(new_buf[:], sz)
		delete(entry.buf)
		entry.buf           = new_buf
		entry.layout_hash   = schema.layout_hash
		entry.payload_size  = sz
		entry.last_seen_gen = cartridge_gen
		_stamp_schema_fields(&entry.fields, schema)
		bb.state_blobs[state_key] = entry
		_vs_v2_migrated_blob_count += 1
		return rawptr(&new_buf[0]), false, true, true
	}

	// Fallback when previous blob lacked field metadata (e.g. upgraded from raw V1 blob)
	if len(entry.buf) > 0 {
		mem.zero(&entry.buf[0], len(entry.buf))
	}
	resize(&entry.buf, total)
	_apply_schema_defaults_to_fresh_buf(entry.buf[:sz], schema)
	_vg_write_blob_canary(entry.buf[:], sz)
	entry.layout_hash   = schema.layout_hash
	entry.payload_size  = sz
	entry.last_seen_gen = cartridge_gen
	_stamp_schema_fields(&entry.fields, schema)
	bb.state_blobs[state_key] = entry
	return rawptr(&entry.buf[0]), true, false, (cartridge_gen >= 0 && old_gen != cartridge_gen)
}

// Captures a full rollback checkpoint of an entity's Transform, Runner scratch, and Blackboard state blobs.
visual_script_capture_entity_checkpoint :: proc(tH: Transform_Handle) -> (cp: VG_Entity_Swap_Checkpoint) {
	if Handle(tH).generation == 0 do return {}
	prev_alloc := context.allocator
	context.allocator = runtime.default_allocator()
	defer context.allocator = prev_alloc

	cp.valid  = true
	cp.entity = tH
	if w := ctx_world(); w != nil && pool_valid(&w.transforms, Handle(tH)) {
		if t := pool_get(&w.transforms, Handle(tH)); t != nil {
			cp.has_transform = true
			cp.pre_pos       = t.position
			cp.pre_rot       = t.rotation
			cp.pre_scale     = t.scale
		}
		if _, r := transform_get_comp(tH, VisualScriptRunner); r != nil {
			cp.has_runner      = true
			cp.pre_state_accum = r.state_accum
			cp.pre_state_vec   = r.state_vec
		}
	}

	if _vs_rt.initialized {
		if st, ok := _vs_rt.entities[_entity_key(tH)]; ok && st != nil {
			cp.had_entity_state = true
			cp.slots            = st.bb.slots
			for vi in 0 ..< VG_MAX_VARS {
				if len(st.bb.str_heap[vi]) > 0 {
					s_copy := make([]u8, len(st.bb.str_heap[vi]))
					copy(s_copy, st.bb.str_heap[vi][:])
					cp.str_heap[vi] = s_copy
				}
				if rp := st.bb.slots[vi].ref_ptr; rp != nil {
					rpu := uintptr(rp)
					for k, v in st.bb.var_blobs {
						if len(v) == 0 do continue
						b0 := uintptr(&v[0])
						if rpu >= b0 && rpu < b0 + uintptr(len(v)) {
							cp.slot_blob_keys[vi]    = strings.clone(k)
							cp.slot_blob_offsets[vi] = int(rpu - b0)
							break
						}
					}
				}
			}
			if n_vb := len(st.bb.var_blobs); n_vb > 0 {
				cp.var_blobs = make([]VG_Var_Blob_Snapshot, n_vb)
				idx := 0
				for k, v in st.bb.var_blobs {
					b_copy := make([]u8, len(v))
					copy(b_copy, v[:])
					cp.var_blobs[idx] = VG_Var_Blob_Snapshot{key = strings.clone(k), buf = b_copy}
					idx += 1
				}
			}
			if n_sb := len(st.bb.state_blobs); n_sb > 0 {
				cp.state_blobs = make([]VG_State_Blob_Snapshot, n_sb)
				idx := 0
				for k, entry in st.bb.state_blobs {
					b_copy := make([]u8, len(entry.buf))
					copy(b_copy, entry.buf[:])
					var_f: []VG_Migrated_Field_Meta
					if len(entry.fields) > 0 {
						var_f = make([]VG_Migrated_Field_Meta, len(entry.fields))
						copy(var_f, entry.fields[:])
					}
					cp.state_blobs[idx] = VG_State_Blob_Snapshot{
						key           = strings.clone(k),
						layout_hash   = entry.layout_hash,
						payload_size  = entry.payload_size,
						last_seen_gen = entry.last_seen_gen,
						buf           = b_copy,
						fields        = var_f,
					}
					idx += 1
				}
			}
		}
	}
	return cp
}

// Restores an entity's Transform, Runner scratch, and Blackboard state blobs to a captured checkpoint.
visual_script_restore_entity_checkpoint :: proc(cp: ^VG_Entity_Swap_Checkpoint) {
	if cp == nil || !cp.valid do return
	prev_alloc := context.allocator
	context.allocator = runtime.default_allocator()
	defer context.allocator = prev_alloc

	tH := cp.entity
	if w := ctx_world(); w != nil && pool_valid(&w.transforms, Handle(tH)) {
		if cp.has_transform {
			if t := pool_get(&w.transforms, Handle(tH)); t != nil {
				t.position = cp.pre_pos
				t.rotation = cp.pre_rot
				t.scale    = cp.pre_scale
			}
		}
		if cp.has_runner {
			if _, r := transform_get_comp(tH, VisualScriptRunner); r != nil {
				r.state_accum = cp.pre_state_accum
				r.state_vec   = cp.pre_state_vec
			}
		}
	}

	if !cp.had_entity_state {
		// Preflight rollback on a previously stateless entity: remove only any newly allocated
		// `_vs_rt.entities` entry without wiping live input or gameplay-event subscriptions!
		if _vs_rt.initialized {
			ek := _entity_key(tH)
			if st, ok := _vs_rt.entities[ek]; ok {
				delete_key(&_vs_rt.entities, ek)
				if st != nil {
					_free_entity_state(st)
				}
			}
		}
		return
	}

	st := _get_or_create_entity_state(tH)
	if st == nil do return
	bb := &st.bb
	bb.slots = cp.slots

	for k, v in bb.var_blobs {
		delete(k)
		delete(v)
	}
	clear(&bb.var_blobs)
	if len(cp.var_blobs) > 0 {
		if bb.var_blobs == nil {
			bb.var_blobs = make(map[string][dynamic]u8, len(cp.var_blobs))
		}
		for snap in cp.var_blobs {
			d := make([dynamic]u8, len(snap.buf))
			copy(d[:], snap.buf)
			bb.var_blobs[strings.clone(snap.key)] = d
		}
	}

	// Restore per-slot string heaps and rebase slot pointers into restored `str_heap` / `var_blobs`
	// so rollback NEVER leaves dangling pointers into freed pre-rollback allocations.
	for vi in 0 ..< VG_MAX_VARS {
		if len(cp.str_heap[vi]) > 0 {
			if bb.str_heap[vi] == nil {
				bb.str_heap[vi] = make([dynamic]u8, len(cp.str_heap[vi]))
			} else {
				resize(&bb.str_heap[vi], len(cp.str_heap[vi]))
			}
			copy(bb.str_heap[vi][:], cp.str_heap[vi])
			if (bb.slots[vi].pin_type == .String || bb.slots[vi].pin_type == .Asset) && !bb.slots[vi].str_inline {
				s_len := max(len(bb.str_heap[vi]) - 1, 0)
				bb.slots[vi].val_cstr = cstring(&bb.str_heap[vi][0])
				bb.slots[vi].str_ptr  = s_len > 0 ? raw_data(bb.str_heap[vi][:]) : nil
				bb.slots[vi].str_len  = i32(s_len)
			}
		} else if bb.str_heap[vi] != nil {
			clear(&bb.str_heap[vi])
		}
		if bk := cp.slot_blob_keys[vi]; bk != "" {
			if new_v, has_v := bb.var_blobs[bk]; has_v && cp.slot_blob_offsets[vi] >= 0 && cp.slot_blob_offsets[vi] < len(new_v) {
				bb.slots[vi].ref_ptr = &new_v[cp.slot_blob_offsets[vi]]
			} else {
				bb.slots[vi].ref_ptr = nil
			}
		}
	}

	for k, entry in bb.state_blobs {
		delete(k)
		delete(entry.buf)
		delete(entry.fields)
	}
	clear(&bb.state_blobs)
	if len(cp.state_blobs) > 0 {
		if bb.state_blobs == nil {
			bb.state_blobs = make(map[string]VG_State_Blob, len(cp.state_blobs))
		}
		for snap in cp.state_blobs {
			d := make([dynamic]u8, len(snap.buf))
			copy(d[:], snap.buf)
			df := make([dynamic]VG_Migrated_Field_Meta, len(snap.fields))
			if len(snap.fields) > 0 {
				copy(df[:], snap.fields)
			}
			bb.state_blobs[strings.clone(snap.key)] = VG_State_Blob{
				layout_hash   = snap.layout_hash,
				payload_size  = snap.payload_size,
				last_seen_gen = snap.last_seen_gen,
				buf           = d,
				fields        = df,
			}
		}
	}
}

visual_script_free_entity_checkpoint :: proc(cp: ^VG_Entity_Swap_Checkpoint) {
	if cp == nil || !cp.valid do return
	prev_alloc := context.allocator
	context.allocator = runtime.default_allocator()
	defer context.allocator = prev_alloc

	for vi in 0 ..< VG_MAX_VARS {
		if cp.str_heap[vi] != nil do delete(cp.str_heap[vi])
		if cp.slot_blob_keys[vi] != "" do delete(cp.slot_blob_keys[vi])
	}
	for snap in cp.var_blobs {
		delete(snap.key)
		delete(snap.buf)
	}
	if cp.var_blobs != nil do delete(cp.var_blobs)

	for snap in cp.state_blobs {
		delete(snap.key)
		delete(snap.buf)
		if snap.fields != nil do delete(snap.fields)
	}
	if cp.state_blobs != nil do delete(cp.state_blobs)
	cp^ = {}
}

// Lists live entities bound to `proc_name` via `VisualScriptRunner.compiled_proc_name` or live delegates.
visual_script_entities_using_proc :: proc(proc_name: string, allocator := context.temp_allocator) -> []Transform_Handle {
	if proc_name == "" do return nil
	w := ctx_world()
	if w == nil do return nil
	out := make([dynamic]Transform_Handle, 0, 8, allocator)
	seen := make(map[u64]bool, 8, context.temp_allocator)

	if pool := visual_script_runners(w); pool != nil {
		it := pool_iterator(pool)
		for r, _ in pool_next(&it) {
			if r == nil || !r.enabled || r.compiled_proc_name != proc_name do continue
			if !pool_valid(&w.transforms, Handle(r.owner)) do continue
			ek := _entity_key(r.owner)
			if !seen[ek] {
				seen[ek] = true
				append(&out, r.owner)
			}
		}
	}

	hot_input_entities_using_proc(proc_name, &out, &seen, w)
	gameplay_event_entities_using_proc(proc_name, &out, &seen, w)
	if _vs_rt.initialized {
		for b in _vs_rt.debug_bindings {
			if b.target_proc == proc_name && pool_valid(&w.transforms, Handle(b.entity)) {
				ek := _entity_key(b.entity)
				if !seen[ek] {
					seen[ek] = true
					append(&out, b.entity)
				}
			}
		}
		for _, st in _vs_rt.entities {
			if st == nil || !pool_valid(&w.transforms, Handle(st.entity)) do continue
			if st.on_hit_proc == proc_name || st.on_overlap_proc == proc_name {
				ek := _entity_key(st.entity)
				if !seen[ek] {
					seen[ek] = true
					append(&out, st.entity)
				}
			}
			for _, list in st.custom_delegates {
				for item in list {
					if item.target_proc == proc_name {
						recv := Handle(item.listener_entity).generation != 0 ? item.listener_entity : st.entity
						if !pool_valid(&w.transforms, Handle(recv)) do continue
						ek := _entity_key(recv)
						if !seen[ek] {
							seen[ek] = true
							append(&out, recv)
						}
					}
				}
			}
		}
	}
	return out[:]
}

visual_script_get_entity_var_ptr_raw :: proc(tH: Transform_Handle, var_name: string, pin_type: hot.Hot_Pin_Type) -> rawptr {
	if var_name == "" do return nil
	if w := ctx_world(); w != nil && pool_valid(&w.transforms, Handle(tH)) {
		if _, r := transform_get_comp(tH, VisualScriptRunner); r != nil && r.graph_path != "" {
			if g := _get_or_load_disk_graph(r.graph_path); g != nil {
				if vi := vg_find_var_index(g, var_name); vi >= 0 && vi < VG_MAX_VARS && vi < len(g.variables) {
					vdecl := g.variables[vi]
					if vdecl.is_array || vdecl.pin_type == .Struct_Val {
						if st := _get_or_create_entity_state(tH); st != nil {
							_, blob, bok := _vg_get_var_blob(g, &st.bb, var_name)
							if bok && len(blob) > 0 {
								st.bb.slots[vi].ref_ptr   = &blob[0]
								st.bb.slots[vi].byte_size = u32(len(blob))
								return &blob[0]
							}
						}
					}
					return visual_script_get_entity_var_ptr(tH, vi)
				}
			}
		}
	}
	// Live preview / in-memory blackboard fallback: reuse existing `var_blobs[var_name]` if initialized
	// so `hot.var_ptr` on live-preview entities aliases the exact same Struct_Val/Array backing blob!
	if _vs_rt.initialized {
		if st, ok_st := _vs_rt.entities[_entity_key(tH)]; ok_st && st != nil && st.bb.var_blobs != nil {
			if blob, has_b := st.bb.var_blobs[var_name]; has_b && len(blob) > 0 {
				return &blob[0]
			}
		}
	}
	// Headless / standalone Cartridge fallback: allocate named POD backing storage!
	blob_key := fmt.tprintf("__raw_%s", var_name)
	_ = pin_type
	return visual_script_get_entity_var_blob_ptr(tH, blob_key, 64)
}

@(private = "package")
_vg_ensure_f32_seq_bb :: proc(g: ^Visual_Graph, bb: ^VG_Runtime_Blackboard, var_name: string) -> ^[dynamic]f32 {
	if bb == nil || var_name == "" do return nil
	alloc := _vs_rt_alloc()
	if bb.var_f32_seqs == nil {
		bb.var_f32_seqs = make(map[string][dynamic]f32, 4, alloc)
	}
	if var_name in bb.var_f32_seqs {
		return &bb.var_f32_seqs[var_name]
	}
	seq := make([dynamic]f32, 0, 8, alloc)
	if g != nil {
		if vi := vg_find_var_index(g, var_name); vi >= 0 && vi < len(g.variables) {
			v := g.variables[vi]
			if len(v.default_f32_list) > 0 {
				resize(&seq, len(v.default_f32_list))
				copy(seq[:], v.default_f32_list[:])
			}
		}
	}
	key_c := strings.clone(var_name, alloc)
	bb.var_f32_seqs[key_c] = seq
	return &bb.var_f32_seqs[var_name]
}

visual_script_get_entity_var_f32_seq_ptr :: proc(tH: Transform_Handle, var_name: string) -> (data: ^f32, length: i32, capacity: i32) {
	if var_name == "" do return nil, 0, 0
	st := _get_or_create_entity_state(tH)
	if st == nil do return nil, 0, 0
	var_g: ^Visual_Graph = nil
	if w := ctx_world(); w != nil && pool_valid(&w.transforms, Handle(tH)) {
		if _, r := transform_get_comp(tH, VisualScriptRunner); r != nil && r.graph_path != "" {
			var_g = _get_or_load_disk_graph(r.graph_path)
		}
	}
	seq := _vg_ensure_f32_seq_bb(var_g, &st.bb, var_name)
	if seq == nil do return nil, 0, 0
	raw := (cast(^runtime.Raw_Dynamic_Array)seq)^
	return (^f32)(raw.data), i32(raw.len), i32(raw.cap)
}

@(private = "file")
_VG_MAX_SEQ_BYTES :: 16 * 1024 * 1024
@(private = "file")
_VG_MAX_SEQ_ELEM_SIZE :: 64 * 1024

@(private = "package")
_vg_sync_f32_seq_bb :: proc(bb: ^VG_Runtime_Blackboard, var_name: string, data: ^f32, length: i32) {
	if bb == nil || var_name == "" do return
	seq := _vg_ensure_f32_seq_bb(nil, bb, var_name)
	if seq == nil do return
	max_n := _VG_MAX_SEQ_BYTES / size_of(f32)
	n := clamp(int(length), 0, max_n)
	// Never adopt untrusted raw C-ABI pointers as host-owned `mem.free`-able buffers;
	// always copy into host-managed storage (or update length in-place if identical pointer).
	if data != raw_data(seq^) {
		resize(seq, n)
		if n > 0 && data != nil {
			src_sl := ([^]f32)(data)[:n]
			copy(seq^[:n], src_sl)
		}
	} else {
		raw := cast(^runtime.Raw_Dynamic_Array)seq
		raw.len = min(n, raw.cap)
	}
}

visual_script_sync_entity_var_f32_seq :: proc(tH: Transform_Handle, var_name: string, data: ^f32, length: i32, capacity: i32) {
	_ = capacity
	if var_name == "" do return
	st := _get_or_create_entity_state(tH)
	if st == nil do return
	_vg_sync_f32_seq_bb(&st.bb, var_name, data, length)
}

@(private = "file")
_vg_raw_seq_reserve :: proc(entry: ^VG_Raw_Seq_Entry, min_cap: int) {
	if entry == nil || min_cap <= entry.capacity do return
	elem_sz := clamp(entry.elem_size, 1, _VG_MAX_SEQ_ELEM_SIZE)
	elem_al := max(entry.elem_align, 8)
	max_cap := _VG_MAX_SEQ_BYTES / elem_sz
	if min_cap > max_cap do return
	new_cap := min(max(entry.capacity * 2, min_cap, 8), max_cap)
	new_buf, err := mem.alloc(new_cap * elem_sz, elem_al, runtime.default_allocator())
	if err != nil || new_buf == nil do return
	if entry.data != nil && entry.length > 0 {
		copy_len := min(entry.length, new_cap)
		mem.copy(new_buf, entry.data, copy_len * elem_sz)
	}
	if entry.owns_alloc && entry.data != nil {
		mem.free(entry.data, runtime.default_allocator())
	}
	entry.data       = new_buf
	entry.capacity   = new_cap
	entry.owns_alloc = true
}

@(private = "package")
_vg_raw_seq_elem_ptr :: #force_inline proc(entry: ^VG_Raw_Seq_Entry, idx: int) -> rawptr {
	if entry == nil || entry.data == nil || idx < 0 || idx >= entry.length do return nil
	return rawptr(uintptr(entry.data) + uintptr(idx * max(entry.elem_size, 1)))
}

@(private = "package")
_vg_raw_seq_append :: proc(entry: ^VG_Raw_Seq_Entry, src: rawptr) -> bool {
	if entry == nil do return false
	elem_sz := max(entry.elem_size, 1)
	if entry.length + 1 > entry.capacity || !entry.owns_alloc {
		_vg_raw_seq_reserve(entry, entry.length + 1)
	}
	if entry.data == nil || entry.length + 1 > entry.capacity do return false
	dst := rawptr(uintptr(entry.data) + uintptr(entry.length * elem_sz))
	if src != nil {
		mem.copy(dst, src, elem_sz)
	} else {
		mem.zero(dst, elem_sz)
	}
	entry.length += 1
	return true
}

@(private = "package")
_vg_ensure_seq_bb :: proc(g: ^Visual_Graph, bb: ^VG_Runtime_Blackboard, var_name: string, elem_size, elem_align: int) -> ^VG_Raw_Seq_Entry {
	if bb == nil || var_name == "" do return nil
	prev_alloc := context.allocator
	context.allocator = runtime.default_allocator()
	defer context.allocator = prev_alloc
	if bb.var_seqs == nil {
		bb.var_seqs = make(map[string]VG_Raw_Seq_Entry, 4)
	}
	if var_name in bb.var_seqs {
		ep := &bb.var_seqs[var_name]
		req_sz := max(elem_size, 1)
		req_al := max(elem_align, 8)
		if req_sz != ep.elem_size || req_al > ep.elem_align {
			if ep.owns_alloc && ep.data != nil {
				mem.free(ep.data, runtime.default_allocator())
			}
			ep.elem_size  = req_sz
			ep.elem_align = max(ep.elem_align, req_al)
			ep.data, _    = mem.alloc(8 * ep.elem_size, ep.elem_align, runtime.default_allocator())
			ep.length     = 0
			ep.capacity   = ep.data != nil ? 8 : 0
			ep.owns_alloc = ep.data != nil
		}
		return ep
	}
	esz := max(elem_size, 1)
	eal := max(elem_align, 8)
	init_cap := 8
	init_len := 0
	if g != nil {
		if vi := vg_find_var_index(g, var_name); vi >= 0 && vi < len(g.variables) {
			v := g.variables[vi]
			if v.pin_type == .Float && len(v.default_f32_list) > 0 {
				init_len = len(v.default_f32_list)
				init_cap = max(init_len, 8)
			}
		}
	}
	buf, _ := mem.alloc(init_cap * esz, eal, runtime.default_allocator())
	if g != nil && init_len > 0 && buf != nil {
		if vi := vg_find_var_index(g, var_name); vi >= 0 && vi < len(g.variables) {
			v := g.variables[vi]
			if v.pin_type == .Float && len(v.default_f32_list) >= init_len && esz >= size_of(f32) {
				mem.copy(buf, raw_data(v.default_f32_list[:]), init_len * size_of(f32))
			}
		}
	}
	key_c := strings.clone(var_name)
	bb.var_seqs[key_c] = VG_Raw_Seq_Entry{
		data       = buf,
		length     = init_len,
		capacity   = init_cap,
		elem_size  = esz,
		elem_align = eal,
		owns_alloc = true,
	}
	return &bb.var_seqs[var_name]
}

visual_script_get_entity_var_seq_ptr :: proc(tH: Transform_Handle, var_name: string, elem_size, elem_align: i32) -> (data: rawptr, length: i32, capacity: i32) {
	if var_name == "" do return nil, 0, 0
	st := _get_or_create_entity_state(tH)
	if st == nil do return nil, 0, 0
	var_g: ^Visual_Graph = nil
	if w := ctx_world(); w != nil && pool_valid(&w.transforms, Handle(tH)) {
		if _, r := transform_get_comp(tH, VisualScriptRunner); r != nil && r.graph_path != "" {
			var_g = _get_or_load_disk_graph(r.graph_path)
		}
	}
	entry := _vg_ensure_seq_bb(var_g, &st.bb, var_name, int(elem_size), int(elem_align))
	if entry == nil do return nil, 0, 0
	return entry.data, i32(entry.length), i32(entry.capacity)
}

@(private = "package")
_vg_sync_raw_seq_bb :: proc(bb: ^VG_Runtime_Blackboard, var_name: string, data: rawptr, elem_size, elem_align, length: i32) {
	if bb == nil || var_name == "" do return
	esz := clamp(int(elem_size), 1, _VG_MAX_SEQ_ELEM_SIZE)
	eal := clamp(int(elem_align), 8, 64)
	// Never free `existing.data` inside `_vg_ensure_seq_bb` and then UAF-copy from `data`
	// when the caller passed back our own pointer with a changed element layout!
	if bb.var_seqs != nil && var_name in bb.var_seqs {
		existing := &bb.var_seqs[var_name]
		if data != nil && data == existing.data && (esz != existing.elem_size || eal > existing.elem_align) {
			_ = _vg_ensure_seq_bb(nil, bb, var_name, esz, eal)
			return
		}
	}
	entry := _vg_ensure_seq_bb(nil, bb, var_name, esz, eal)
	if entry == nil do return
	max_n := _VG_MAX_SEQ_BYTES / esz
	n := clamp(int(length), 0, max_n)
	// Always copy into host-owned storage (never adopt untrusted raw C-ABI pointers as host-freeable).
	if data != entry.data {
		if n > 0 {
			_vg_raw_seq_reserve(entry, n)
			if entry.data != nil && data != nil && entry.capacity >= n {
				mem.copy(entry.data, data, n * esz)
				entry.length = n
			} else {
				entry.length = 0
			}
		} else {
			entry.length = 0
		}
	} else {
		entry.length = min(n, entry.capacity)
	}
}

visual_script_sync_entity_var_seq :: proc(tH: Transform_Handle, var_name: string, data: rawptr, elem_size, elem_align, length, capacity: i32) {
	_ = capacity
	if var_name == "" do return
	st := _get_or_create_entity_state(tH)
	if st == nil do return
	_vg_sync_raw_seq_bb(&st.bb, var_name, data, elem_size, elem_align, length)
}

// Verifies per-entity blackboard heap canaries and sanitizes NaN/Inf Transform fields written by scripts.
visual_script_verify_and_repair_entity :: proc(
	tH:        Transform_Handle,
	pre_pos:   [3]f32,
	pre_rot:   [4]f32,
	pre_scale: [3]f32,
) -> (corrupted_var: string, nan_repaired: bool) {
	if bb := visual_script_get_entity_bb(tH); bb != nil {
		if bb.var_blobs != nil {
			for k, &buf in bb.var_blobs {
				if len(buf) < VG_BLOB_TAIL_BYTES + 1 do continue
				clean_len := len(buf) - VG_BLOB_TAIL_BYTES
				if !_vg_check_blob_canary(buf[:], clean_len) {
					mem.zero(&buf[0], clean_len)
					_vg_write_blob_canary(buf[:], clean_len)
					corrupted_var = strings.clone(k, context.temp_allocator)
					break
				}
			}
		}
		if corrupted_var == "" && bb.state_blobs != nil {
			for k, &entry in bb.state_blobs {
				clean_len := entry.payload_size
				if clean_len <= 0 || len(entry.buf) < clean_len + VG_BLOB_TAIL_BYTES do continue
				if !_vg_check_blob_canary(entry.buf[:], clean_len) {
					mem.zero(&entry.buf[0], clean_len)
					_vg_write_blob_canary(entry.buf[:], clean_len)
					corrupted_var = strings.clone(k, context.temp_allocator)
					break
				}
			}
		}
	}
	if w := ctx_world(); w != nil && pool_valid(&w.transforms, Handle(tH)) {
		if t := pool_get(&w.transforms, Handle(tH)); t != nil {
			pos_bad := math.is_nan(t.position.x) || math.is_nan(t.position.y) || math.is_nan(t.position.z) || math.is_inf(t.position.x) || math.is_inf(t.position.y) || math.is_inf(t.position.z)
			scl_bad := math.is_nan(t.scale.x) || math.is_nan(t.scale.y) || math.is_nan(t.scale.z) || math.is_inf(t.scale.x) || math.is_inf(t.scale.y) || math.is_inf(t.scale.z)
			rq := t.rotation
			rot_bad := math.is_nan(rq.x) || math.is_nan(rq.y) || math.is_nan(rq.z) || math.is_nan(rq.w) || math.is_inf(rq.x) || math.is_inf(rq.y) || math.is_inf(rq.z) || math.is_inf(rq.w)
			if pos_bad || scl_bad || rot_bad {
				if pos_bad do t.position = pre_pos
				if scl_bad do t.scale    = pre_scale
				if rot_bad do t.rotation = pre_rot
				nan_repaired = true
			}
		}
	}
	return corrupted_var, nan_repaired
}

visual_script_timer_step_runtime :: proc(
	tH:          Transform_Handle,
	node_uid:    u32,
	duration:    f32,
	dt:          f32,
	reset:       bool,
	is_cooldown: bool,
) -> (ready: bool, rem: f32) {
	st := _get_or_create_entity_state(tH)
	if st == nil do return false, 0.0
	prev_alloc := context.allocator
	context.allocator = runtime.default_allocator()
	defer context.allocator = prev_alloc

	if st.bb.node_timers == nil {
		st.bb.node_timers = make(map[u32]VG_Timer_Entry, 4)
	}
	dur := max(duration, f32(0.0))
	if is_cooldown {
		if reset {
			if existing, has_ex := st.bb.node_timers[node_uid]; has_ex && existing.async_done_proc != "" {
				delete(existing.async_done_proc)
			}
			delete_key(&st.bb.node_timers, node_uid)
			return true, f32(0.0)
		}
		entry, exists := st.bb.node_timers[node_uid]
		if exists && entry.remaining > 0.0 && (!_vs_rt.inside_runners_tick || entry.last_tick_epoch != _vs_rt.tick_epoch) {
			entry.remaining = max(entry.remaining - dt, f32(0.0))
			entry.last_tick_epoch = _vs_rt.tick_epoch
			st.bb.node_timers[node_uid] = entry
		}
		if !exists || entry.remaining <= 0.0 {
			st.bb.node_timers[node_uid] = VG_Timer_Entry{
				remaining       = dur,
				is_cooldown     = true,
				last_tick_epoch = _vs_rt.tick_epoch,
			}
			return true, dur
		}
		return false, entry.remaining
	}

	// Delay Timer (supports both synchronous Event_Tick polling and latent Event_Init continuation)
	entry, exists := st.bb.node_timers[node_uid]
	if !exists || reset || entry.async_completed {
		if exists && entry.async_done_proc != "" {
			delete(entry.async_done_proc)
		}
		entry = VG_Timer_Entry{
			remaining           = dur,
			duration            = dur,
			is_cooldown         = false,
			last_tick_epoch     = reset ? _vs_rt.tick_epoch : 0,
			last_step_epoch     = _vs_rt.tick_epoch,
			async_armed         = reset && dur > 0.0,
			async_completed     = false,
			async_done_node_uid = int(node_uid),
			async_done_slot     = -1,
		}
		if reset {
			st.bb.node_timers[node_uid] = entry
			return dur <= 0.0, entry.remaining
		}
	} else {
		entry.duration = dur
		entry.last_step_epoch = _vs_rt.tick_epoch
	}
	if entry.remaining > 0.0 && (!_vs_rt.inside_runners_tick || entry.last_tick_epoch != _vs_rt.tick_epoch) {
		entry.remaining = max(entry.remaining - dt, f32(0.0))
		entry.last_tick_epoch = _vs_rt.tick_epoch
	}
	is_ready := entry.remaining <= 0.0
	if is_ready {
		entry.async_armed = false
	} else {
		entry.async_armed = true
		entry.async_done_node_uid = int(node_uid)
	}
	st.bb.node_timers[node_uid] = entry
	return is_ready, entry.remaining
}

visual_script_timer_arm_async_runtime :: proc(tH: Transform_Handle, node_uid: u32, done_proc: string) {
	st := _get_or_create_entity_state(tH)
	if st == nil || st.bb.node_timers == nil do return
	entry, exists := st.bb.node_timers[node_uid]
	if !exists || entry.is_cooldown || entry.remaining <= 0.0 do return
	entry.async_armed = true
	entry.async_done_node_uid = int(node_uid)
	if done_proc != "" && entry.async_done_proc != done_proc {
		prev_alloc := context.allocator
		context.allocator = runtime.default_allocator()
		if entry.async_done_proc != "" do delete(entry.async_done_proc)
		entry.async_done_proc = strings.clone(done_proc)
		context.allocator = prev_alloc
		entry.async_done_slot = hot_proc_slot_index(done_proc, true)
	}
	st.bb.node_timers[node_uid] = entry
}

// First-class entity-scoped async delay (`hot.delay(self, seconds, "target_proc")`).
// Automatically advances in `visual_script_runners_tick` (even with no `on_tick`) and cancels if entity dies.
visual_script_delay_runtime :: proc(tH: Transform_Handle, seconds: f32, target_proc: string, timer_id: u32 = 0) {
	if target_proc == "" do return
	w := ctx_world()
	if w != nil && tH != {} && !pool_valid(&w.transforms, Handle(tH)) do return
	dur := max(seconds, f32(0.0))
	if dur <= 0.0 {
		_dispatch_bound_target(tH, target_proc, hot_proc_slot_index(target_proc, true), 0, 0.0, {}, true)
		return
	}
	st := _get_or_create_entity_state(tH)
	if st == nil do return
	prev_alloc := context.allocator
	context.allocator = runtime.default_allocator()
	defer context.allocator = prev_alloc
	if st.bb.node_timers == nil {
		st.bb.node_timers = make(map[u32]VG_Timer_Entry, 4)
	}
	tid := timer_id
	if tid == 0 {
		h: u32 = 2166136261
		for i in 0 ..< len(target_proc) {
			h = (h ~ u32(target_proc[i])) * 16777619
		}
		tid = h != 0 ? h : 0xD1A70001
	}
	if existing, has_ex := st.bb.node_timers[tid]; has_ex && existing.async_done_proc != "" {
		delete(existing.async_done_proc)
	}
	st.bb.node_timers[tid] = VG_Timer_Entry{
		remaining           = dur,
		duration            = dur,
		is_cooldown         = false,
		last_tick_epoch     = _vs_rt.tick_epoch,
		last_step_epoch     = _vs_rt.tick_epoch,
		async_armed         = true,
		async_completed     = false,
		async_done_node_uid = 0,
		async_done_proc     = strings.clone(target_proc),
		async_done_slot     = hot_proc_slot_index(target_proc, true),
	}
}

@(private = "package")
_f32_is_finite :: #force_inline proc "contextless" (v: f32) -> bool {
	return !math.is_nan(v) && !math.is_inf(v, 0)
}

@(private = "package")
_vec3_is_finite :: #force_inline proc "contextless" (v: [3]f32) -> bool {
	return !math.is_nan(v.x) && !math.is_inf(v.x, 0) &&
	       !math.is_nan(v.y) && !math.is_inf(v.y, 0) &&
	       !math.is_nan(v.z) && !math.is_inf(v.z, 0)
}

@(private = "package")
_vec4_is_finite :: #force_inline proc "contextless" (v: [4]f32) -> bool {
	return !math.is_nan(v.x) && !math.is_inf(v.x, 0) &&
	       !math.is_nan(v.y) && !math.is_inf(v.y, 0) &&
	       !math.is_nan(v.z) && !math.is_inf(v.z, 0) &&
	       !math.is_nan(v.w) && !math.is_inf(v.w, 0)
}

visual_script_spawn_prefab_runtime :: proc(prefab_guid_str: string, world_pos: [3]f32, world_rot: [4]f32) -> Transform_Handle {
	w := ctx_world()
	if w == nil do return {}
	_ensure_vs_rt()

	crash_journal.enter_unrecoverable_zone()
	defer crash_journal.leave_unrecoverable_zone()

	safe_pos := _vec3_is_finite(world_pos) ? world_pos : [3]f32{}
	safe_rot := _vec4_is_finite(world_rot) ? world_rot : QUAT_IDENTITY

	parent: Transform_Handle
	if sc := sm_scene_get_active(); sc != nil {
		parent = Transform_Handle(sc.root.handle)
	}
	res: Transform_Handle
	if prefab_guid_str != "" && prefab_guid_str != "__empty_entity__" {
		guid: Asset_GUID
		has_guid := false
		if parsed, perr := uuid.read(prefab_guid_str); perr == nil {
			guid = Asset_GUID(parsed)
			has_guid = true
		} else if found, gok := asset_db_get_guid(prefab_guid_str); gok {
			guid = Asset_GUID(found)
			has_guid = true
		}
		if has_guid && parent != {} {
			res = scene_instantiate_guid(guid, parent)
		}
	}
	if res == {} && (prefab_guid_str == "" || prefab_guid_str == "__empty_entity__") {
		res = transform_new("SpawnedEntity", parent)
	}
	if res != {} && pool_valid(&w.transforms, Handle(res)) {
		transform_set_world_position(res, safe_pos)
		if safe_rot != ([4]f32{0, 0, 0, 0}) {
			transform_set_world_rotation(res, safe_rot)
		}
	}
	return res
}

visual_script_destroy_entity_runtime :: proc(target: Transform_Handle) {
	if target == {} do return
	if w := ctx_world(); w != nil && pool_valid(&w.transforms, Handle(target)) {
		transform_destroy(target)
	}
}

visual_script_ai_move_runtime :: proc(tH: Transform_Handle, goal_pos: [3]f32, speed_override: f32) -> bool {
	w := ctx_world()
	if w == nil || !pool_valid(&w.transforms, Handle(tH)) do return false
	if _, ag := transform_get_comp(tH, NavMeshAgent); ag != nil {
		if speed_override > 0 do ag.speed = speed_override
		return nav_agent_set_destination(w, tH, goal_pos)
	}
	return false
}

visual_script_ai_arrived_runtime :: proc(tH: Transform_Handle, accept_radius: f32, goal_pos: [3]f32 = {}) -> bool {
	w := ctx_world()
	if w == nil || !pool_valid(&w.transforms, Handle(tH)) do return false
	_, ag := transform_get_comp(tH, NavMeshAgent)
	if goal_pos != ([3]f32{}) {
		tw := transform_world(tH)
		r := accept_radius > 0.0 ? accept_radius : (ag != nil && ag.stopping_distance > 0.0 ? ag.stopping_distance : f32(0.5))
		return linalg.length2(tw.position - goal_pos) <= r * r
	}
	if ag != nil && ag.has_destination {
		tw := transform_world(tH)
		r := accept_radius > 0.0 ? accept_radius : ag.stopping_distance
		if linalg.length2(tw.position - ag.target_position) <= r * r do return true
		if accept_radius > 0.0 do return false
	}
	return nav_agent_has_arrived(w, tH)
}

visual_script_physics_raycast_runtime :: proc(ignore_self: Transform_Handle, origin, dir: [3]f32, max_dist: f32, channel_mask: u32) -> hot.Hot_Raycast_Hit {
	if _vs_physics_bridge.raycast_masked != nil {
		hit, _ := _vs_physics_bridge.raycast_masked(origin, dir, max_dist, channel_mask, ignore_self)
		return hit
	}
	return {}
}

visual_script_physics_line_of_sight_runtime :: proc(ignore_self: Transform_Handle, from, to: [3]f32, channel_mask: u32) -> bool {
	if _vs_physics_bridge.line_of_sight != nil {
		return _vs_physics_bridge.line_of_sight(from, to, channel_mask, ignore_self)
	}
	return true
}

visual_script_physics_raycast_all_runtime :: proc(ignore_self: Transform_Handle, origin, dir: [3]f32, max_dist: f32, channel_mask: u32, out: []hot.Hot_Raycast_Hit) -> int {
	if _vs_physics_bridge.raycast_all != nil {
		return _vs_physics_bridge.raycast_all(origin, dir, max_dist, channel_mask, ignore_self, out)
	}
	return 0
}

visual_script_physics_sphere_cast_runtime :: proc(ignore_self: Transform_Handle, origin, dir: [3]f32, radius, max_dist: f32, channel_mask: u32) -> hot.Hot_Raycast_Hit {
	if _vs_physics_bridge.sphere_cast != nil {
		hit, _ := _vs_physics_bridge.sphere_cast(origin, dir, radius, max_dist, channel_mask, ignore_self)
		return hit
	}
	return {}
}

visual_script_physics_capsule_cast_runtime :: proc(ignore_self: Transform_Handle, p0, p1: [3]f32, radius: f32, dir: [3]f32, max_dist: f32, channel_mask: u32) -> hot.Hot_Raycast_Hit {
	if _vs_physics_bridge.capsule_cast != nil {
		hit, _ := _vs_physics_bridge.capsule_cast(p0, p1, radius, dir, max_dist, channel_mask, ignore_self)
		return hit
	}
	return {}
}

visual_script_debug_draw_line_runtime :: proc(a, b: [3]f32, color: [4]f32, duration: f32) {
	if _vs_debug_draw_bridge.draw_line != nil do _vs_debug_draw_bridge.draw_line(a, b, color, duration)
}

visual_script_debug_draw_ray_runtime :: proc(origin, dir: [3]f32, length: f32, color: [4]f32, duration: f32) {
	if _vs_debug_draw_bridge.draw_ray != nil do _vs_debug_draw_bridge.draw_ray(origin, dir, length, color, duration)
}

visual_script_debug_draw_sphere_runtime :: proc(center: [3]f32, radius: f32, color: [4]f32, duration: f32) {
	if _vs_debug_draw_bridge.draw_sphere != nil do _vs_debug_draw_bridge.draw_sphere(center, radius, color, duration)
}

visual_script_debug_draw_box_runtime :: proc(center, size: [3]f32, color: [4]f32, duration: f32) {
	if _vs_debug_draw_bridge.draw_box != nil do _vs_debug_draw_bridge.draw_box(center, size, color, duration)
}

visual_script_debug_draw_capsule_runtime :: proc(a, b: [3]f32, radius: f32, color: [4]f32, duration: f32) {
	if _vs_debug_draw_bridge.draw_capsule != nil do _vs_debug_draw_bridge.draw_capsule(a, b, radius, color, duration)
}

visual_script_physics_overlap_sphere_runtime :: proc(ignore_self: Transform_Handle, center: [3]f32, radius: f32, channel_mask: u32) -> (i32, Transform_Handle) {
	if _vs_physics_bridge.overlap_sphere != nil {
		return _vs_physics_bridge.overlap_sphere(center, radius, channel_mask, ignore_self)
	}
	return 0, {}
}

visual_script_physics_overlap_sphere_all :: proc(ignore_self: Transform_Handle, center: [3]f32, radius: f32, channel_mask: u32, out: []Transform_Handle) -> int {
	if _vs_physics_bridge.overlap_sphere_all != nil {
		return _vs_physics_bridge.overlap_sphere_all(center, radius, channel_mask, ignore_self, out)
	}
	return 0
}

visual_script_physics_add_impulse_runtime :: proc(target: Transform_Handle, impulse: [3]f32, is_vel_change: bool) {
	if _vs_physics_bridge.add_impulse != nil {
		_vs_physics_bridge.add_impulse(target, impulse, is_vel_change)
	}
}

visual_script_move_depenetrate_runtime :: proc(ignore_owner: Transform_Handle, pos: [3]f32, shape: hot.Move_Shape, mask: u32, iters: i32) -> (resolved_pos: [3]f32, was_penetrating: bool) {
	if _vs_physics_bridge.move_depenetrate != nil {
		return _vs_physics_bridge.move_depenetrate(ignore_owner, pos, shape, mask, iters)
	}
	return pos, false
}

visual_script_move_probe_surface_runtime :: proc(ignore_owner: Transform_Handle, pos: [3]f32, shape: hot.Move_Shape, dir: [3]f32, max_dist, max_slope_deg: f32, mask: u32) -> hot.Surface_Contact {
	if _vs_physics_bridge.move_probe_surface != nil {
		return _vs_physics_bridge.move_probe_surface(ignore_owner, pos, shape, dir, max_dist, max_slope_deg, mask)
	}
	return {}
}

visual_script_move_collide_slide_runtime :: proc(ignore_owner: Transform_Handle, pos, vel: [3]f32, shape: hot.Move_Shape, cfg: hot.Slide_Config, dt: f32) -> hot.Slide_Result {
	if _vs_physics_bridge.move_collide_slide != nil {
		return _vs_physics_bridge.move_collide_slide(ignore_owner, pos, vel, shape, cfg, dt)
	}
	return hot.Slide_Result{new_pos = pos + vel * max(dt, f32(0.0)), new_vel = vel}
}

visual_script_move_try_step_up_runtime :: proc(ignore_owner: Transform_Handle, pos, delta: [3]f32, shape: hot.Move_Shape, max_step, max_slope_deg: f32, mask: u32) -> (new_pos: [3]f32, stepped: bool) {
	if _vs_physics_bridge.move_try_step_up != nil {
		return _vs_physics_bridge.move_try_step_up(ignore_owner, pos, delta, shape, max_step, max_slope_deg, mask)
	}
	return pos, false
}

visual_script_move_stick_surface_runtime :: proc(ignore_owner: Transform_Handle, pos: [3]f32, shape: hot.Move_Shape, snap_dist, max_slope_deg: f32, mask: u32) -> (new_pos: [3]f32, contact: hot.Surface_Contact) {
	if _vs_physics_bridge.move_stick_surface != nil {
		return _vs_physics_bridge.move_stick_surface(ignore_owner, pos, shape, snap_dist, max_slope_deg, mask)
	}
	return pos, {}
}

visual_script_physics_get_velocity_runtime :: proc(target: Transform_Handle) -> (lin_vel, ang_vel: [3]f32, ok: bool) {
	if _vs_physics_bridge.get_velocity != nil {
		return _vs_physics_bridge.get_velocity(target)
	}
	return {}, {}, false
}

visual_script_physics_set_velocity_runtime :: proc(target: Transform_Handle, lin_vel, ang_vel: [3]f32) {
	if _vs_physics_bridge.set_velocity != nil {
		_vs_physics_bridge.set_velocity(target, lin_vel, ang_vel)
	}
}

visual_script_physics_add_force_at_point_runtime :: proc(target: Transform_Handle, force, world_point: [3]f32, dt: f32) {
	if _vs_physics_bridge.add_force_at_point != nil {
		_vs_physics_bridge.add_force_at_point(target, force, world_point, dt)
	}
}

visual_script_physics_add_torque_runtime :: proc(target: Transform_Handle, torque: [3]f32, dt: f32) {
	if _vs_physics_bridge.add_torque != nil {
		_vs_physics_bridge.add_torque(target, torque, dt)
	}
}

visual_script_physics_sample_gravity_runtime :: proc(world_pos: [3]f32) -> (gravity: [3]f32, overridden: bool) {
	if _vs_physics_bridge.sample_gravity != nil {
		return _vs_physics_bridge.sample_gravity(world_pos)
	}
	return {0, -9.81, 0}, false
}

visual_script_audio_play_3d_runtime :: proc(tH: Transform_Handle, cue_str: string, world_pos: [3]f32, volume: f32, pitch: f32) {
	if _vs_audio_bridge.play_spatial_3d != nil {
		_vs_audio_bridge.play_spatial_3d(tH, cue_str, world_pos, volume, pitch)
	}
}

visual_script_audio_bus_send_runtime :: proc(bus_name: string, send_level: f32, lowpass_hz: f32) {
	if _vs_audio_bridge.bus_send != nil {
		_vs_audio_bridge.bus_send(bus_name, send_level, lowpass_hz)
	}
}

visual_script_vfx_spawn_runtime :: proc(tH: Transform_Handle, vfx_str: string, spawn_rate: f32, burst_count: i32) {
	_ = vfx_str
	if spawn_rate >= 0 {
		gpu_vfx_set_rate(tH, spawn_rate)
	}
	if burst_count > 0 {
		gpu_vfx_emit_burst(tH, burst_count)
	}
}

visual_script_anim_ik_target_runtime :: proc(tH: Transform_Handle, effector_name: string, world_target: [3]f32, weight: f32) {
	if _vs_anim_bridge.set_ik_target != nil {
		_vs_anim_bridge.set_ik_target(tH, effector_name, world_target, weight)
	}
}

visual_script_csg_stamp_runtime :: proc(world_pos: [3]f32, radius: f32, impulse: f32, cut_mat_str: string) -> i32 {
	if _vs_csg_bridge.brush_stamp != nil {
		return _vs_csg_bridge.brush_stamp(world_pos, radius, impulse, cut_mat_str)
	}
	return 0
}

visual_script_csg_bend_runtime :: proc(world_pos, hit_dir, beam_axis: [3]f32, radius, angle_rad, auto_fracture_rad: f32) -> (i32, bool) {
	if _vs_csg_bridge.bend_beam != nil {
		return _vs_csg_bridge.bend_beam(world_pos, hit_dir, beam_axis, radius, angle_rad, auto_fracture_rad)
	}
	return 0, false
}

visual_script_csg_dent_runtime :: proc(world_pos, normal: [3]f32, radius, depth: f32) -> i32 {
	if _vs_csg_bridge.dent_stamp != nil {
		return _vs_csg_bridge.dent_stamp(world_pos, normal, radius, depth)
	}
	return 0
}

visual_script_csg_slice_runtime :: proc(world_pos, plane_normal: [3]f32, split_gap: f32, cut_mat_str: string) -> i32 {
	if _vs_csg_bridge.slice_plane != nil {
		return _vs_csg_bridge.slice_plane(world_pos, plane_normal, split_gap, cut_mat_str)
	}
	return 0
}

visual_script_csg_paint_damage_mat_runtime :: proc(target: Transform_Handle, mat_str: string, strain_threshold: f32) -> bool {
	if _vs_csg_bridge.paint_damage_mat != nil {
		return _vs_csg_bridge.paint_damage_mat(target, mat_str, strain_threshold)
	}
	return false
}

visual_script_csg_mesh_stamp_runtime :: proc(target: Transform_Handle, shape_u8: u8, world_pos: [3]f32, world_rot: [4]f32, size: [3]f32, quality: u8, cut_mat_str: string) -> i32 {
	if _vs_csg_bridge.mesh_stamp != nil {
		return _vs_csg_bridge.mesh_stamp(target, shape_u8, world_pos, world_rot, size, quality, cut_mat_str)
	}
	return 0
}

visual_script_csg_mesh_stamp_impact_runtime :: proc(target: Transform_Handle, hit_pos, hit_normal: [3]f32, impulse, radius: f32, quality: u8, cut_mat_str: string) -> i32 {
	if _vs_csg_bridge.mesh_stamp_impact != nil {
		return _vs_csg_bridge.mesh_stamp_impact(target, hit_pos, hit_normal, impulse, radius, quality, cut_mat_str)
	}
	return 0
}

visual_script_csg_stamp_entity_runtime :: proc(target: Transform_Handle, world_pos: [3]f32, radius, impulse: f32, cut_mat_str: string) -> i32 {
	if _vs_csg_bridge.stamp_entity != nil {
		return _vs_csg_bridge.stamp_entity(target, world_pos, radius, impulse, cut_mat_str)
	}
	return 0
}

visual_script_csg_slice_entity_runtime :: proc(target: Transform_Handle, world_pos, plane_normal: [3]f32, split_gap: f32, cut_mat_str: string) -> i32 {
	if _vs_csg_bridge.slice_entity != nil {
		return _vs_csg_bridge.slice_entity(target, world_pos, plane_normal, split_gap, cut_mat_str)
	}
	return 0
}

visual_script_set_entity_string_var :: proc(tH: Transform_Handle, var_index: int, val: string) {
	if var_index < 0 || var_index >= VG_MAX_VARS do return
	st := _get_or_create_entity_state(tH)
	if st == nil do return
	_bb_write_string_slot(&st.bb, var_index, val)
}

@(private = "package")
_entity_has_live_override :: proc(w: ^World, tH: Transform_Handle) -> bool {
	if w == nil || !pool_valid(&w.transforms, Handle(tH)) do return false
	if _, r := transform_get_comp(tH, VisualScriptRunner); r != nil && _vg_graph_has_live_override(r.graph_path) {
		return true
	}
	return false
}

// Invokes a bound Odin Delegate target (`Hot_Delegate` / `proc_slot` / Tier-1 `node_uid`).
@(private = "package")
_dispatch_bound_target :: proc(
	tH:          Transform_Handle,
	target_proc: string,
	proc_slot:   i32,
	node_uid:    int,
	payload_f32: f32,
	payload_v2:  [2]f32,
	pressed:     bool,
) {
	w := ctx_world()
	if w != nil && !pool_valid(&w.transforms, Handle(tH)) do return
	dt := _vs_rt.last_dt > 0 ? _vs_rt.last_dt : (1.0 / 60.0)

	// 1. Live Blueprint Studio unsaved preview hook (0 ms)
	if visual_script_live_callback_hook != nil {
		if visual_script_live_callback_hook(tH, node_uid, target_proc, dt, payload_f32, payload_v2, pressed) {
			return
		}
	}

	// 2. Compiled `@(hot_proc)` native machine code dispatch (`~1.5 ns`, survives `F7` hot-swaps!)
	// Skip stale compiled native slots when this entity's graph has an active live override so
	// freshly saved Tier-1 disk `.bodin` changes execute via Step 3 below.
	if !_entity_has_live_override(w, tH) {
		if proc_slot >= 0 {
			if hot_proc_slot_has_fn(proc_slot) {
				frame: hot.Hot_Call_Frame
				frame.inputs[0] = {pin_type = .Float, val_f32  = payload_f32}
				frame.inputs[1] = {pin_type = .Vec2,  val_vec2 = payload_v2}
				frame.inputs[2] = {pin_type = .Bool,  val_bool = pressed}
				frame.input_count = 3
				_ = hot_proc_invoke_slot(proc_slot, tH, dt, &frame)
				return
			}
		} else if target_proc != "" {
			if resolved := hot_proc_slot_index(target_proc, false); resolved >= 0 && hot_proc_slot_has_fn(resolved) {
				frame: hot.Hot_Call_Frame
				frame.inputs[0] = {pin_type = .Float, val_f32  = payload_f32}
				frame.inputs[1] = {pin_type = .Vec2,  val_vec2 = payload_v2}
				frame.inputs[2] = {pin_type = .Bool,  val_bool = pressed}
				frame.input_count = 3
				_ = hot_proc_invoke_slot(resolved, tH, dt, &frame)
				return
			}
		}
	}

	// 3. Tier-1 disk `.mhgraph` fallback (works before first `F7` bake AND in headless unit tests!)
	st := _get_or_create_entity_state(tH)
	if st == nil do return
	var_g: ^Visual_Graph = nil
	if w != nil && pool_valid(&w.transforms, Handle(tH)) {
		if _, r := transform_get_comp(tH, VisualScriptRunner); r != nil && r.graph_path != "" {
			var_g = _get_or_load_disk_graph(r.graph_path)
		}
	}
	if var_g != nil {
		st.bb.last_payload_f32 = payload_f32
		st.bb.last_payload_v2  = payload_v2
		st.bb.last_pressed     = pressed
		short_tgt := target_proc
		if sep := strings.index(target_proc, "__proc_"); sep >= 0 {
			short_tgt = target_proc[sep + len("__proc_"):]
		}
		use_uid := false
		if node_uid > 0 {
			if nd := vg_find_node(var_g, node_uid); nd != nil {
				if nd.kind == .Custom_Proc_Entry {
					use_uid = (short_tgt == "" || nd.hot_proc_target == short_tgt || nd.title == short_tgt)
				} else if nd.kind == .Delay_Timer || target_proc == "" {
					use_uid = true
				}
			}
		}
		if use_uid {
			vg_eval_from_entry_uid_sandboxed(var_g, &st.bb, tH, dt, node_uid)
		} else if target_proc != "" {
			vg_eval_custom_proc_live(var_g, &st.bb, tH, dt, target_proc, payload_f32, payload_v2, pressed)
		}
	}
}

// Public entry point for plugin bridges (e.g. `ui.bind_on_click`) to invoke a named
// `@(hot_proc)` or Tier-1 `.bodin` event proc on `tH`.
visual_script_invoke_bound_proc :: proc(tH: Transform_Handle, target_proc: string) {
	if target_proc == "" do return
	_dispatch_bound_target(tH, target_proc, -1, 0, 1.0, {}, true)
}

// Dispatches an async EQS completion result on the main thread into either a compiled
// `@(hot_proc)` / `.bodin` procedure (`frame.inputs[0..5]`) or Tier-1 live Blueprint evaluation.
visual_script_dispatch_eqs_complete :: proc(tH: Transform_Handle, target_proc: string, node_uid: int, res: ^hot.Hot_EQS_Result) {
	if res == nil do return
	w := ctx_world()
	if w != nil && tH != {} && !pool_valid(&w.transforms, Handle(tH)) do return
	dt := _vs_rt.last_dt > 0 ? _vs_rt.last_dt : (1.0 / 60.0)
	ok_flag := res.status == .Success && res.count > 0

	// 1a. Live Blueprint Studio unsaved preview hook takes precedence over stale native procs (0 ms)
	if tH != {} && visual_script_live_callback_hook != nil {
		if visual_script_live_callback_hook(tH, node_uid, target_proc, dt, res.best_score, {res.best_pos.x, res.best_pos.z}, ok_flag) {
			return
		}
	}

	override_active := false
	if w != nil && tH != {} && pool_valid(&w.transforms, Handle(tH)) {
		if _, r_eq := transform_get_comp(tH, VisualScriptRunner); r_eq != nil && _vg_graph_has_live_override(r_eq.graph_path) {
			override_active = true
		}
	}
	if !override_active && target_proc != "" && hot_proc_exists(target_proc) {
		frame: hot.Hot_Call_Frame
		frame.inputs[0] = {pin_type = .Float, val_f32 = res.best_score}
		frame.inputs[1] = {pin_type = .Vec2,  val_vec2 = {res.best_pos.x, res.best_pos.z}}
		frame.inputs[2] = {pin_type = .Bool,  val_bool = ok_flag}
		frame.inputs[3] = {pin_type = .Raw_Ptr, val_ptr = res, byte_size = u32(size_of(hot.Hot_EQS_Result)), type_tag = hot.type_tag_hash("Hot_EQS_Result")}
		frame.inputs[4] = {pin_type = .Vec3,  val_vec3 = res.best_pos}
		frame.inputs[5] = {pin_type = .Int,   val_int  = res.count}
		frame.input_count = 6
		if hot_proc_invoke(target_proc, tH, dt, &frame) {
			return
		}
	}

	if tH == {} do return
	st := _get_or_create_entity_state(tH)
	if st == nil do return
	st.bb.last_eqs_best_pos   = res.best_pos
	st.bb.last_eqs_count      = res.count
	st.bb.last_eqs_result_ptr = res
	var_g: ^Visual_Graph = nil
	if w != nil && pool_valid(&w.transforms, Handle(tH)) {
		if _, r := transform_get_comp(tH, VisualScriptRunner); r != nil && r.graph_path != "" {
			var_g = _get_or_load_disk_graph(r.graph_path)
		}
	}
	if var_g != nil {
		st.bb.last_payload_f32 = res.best_score
		st.bb.last_payload_v2  = {res.best_pos.x, res.best_pos.z}
		st.bb.last_pressed     = ok_flag
		short_tgt := target_proc
		if sep := strings.index(target_proc, "__proc_"); sep >= 0 {
			short_tgt = target_proc[sep + len("__proc_"):]
		}
		use_uid := false
		if node_uid > 0 {
			if nd := vg_find_node(var_g, node_uid); nd != nil {
				if nd.kind == .Custom_Proc_Entry {
					use_uid = (short_tgt == "" || nd.hot_proc_target == short_tgt || nd.title == short_tgt)
				} else if nd.kind == .Delay_Timer || target_proc == "" {
					use_uid = true
				}
			}
		}
		if use_uid {
			vg_eval_from_entry_uid_sandboxed(var_g, &st.bb, tH, dt, node_uid)
		} else if target_proc != "" {
			vg_eval_custom_proc_live(var_g, &st.bb, tH, dt, target_proc, res.best_score, {res.best_pos.x, res.best_pos.z}, ok_flag)
		}
	}
}

vg_eqs_pack_sub_op :: #force_inline proc(
	gen:        hot.Hot_EQS_Generator_Kind,
	mode:       hot.Hot_EQS_Run_Mode,
	debug_draw: bool,
	los_filter: bool,
	los_invert: bool,
) -> int {
	v := int(gen) & 0xF
	v |= (int(mode) & 0xF) << 4
	if debug_draw do v |= 1 << 8
	if los_filter do v |= 1 << 9
	if los_invert do v |= 1 << 10
	return v
}

vg_eqs_unpack_sub_op :: #force_inline proc(sub_op: int) -> (
	gen:        hot.Hot_EQS_Generator_Kind,
	mode:       hot.Hot_EQS_Run_Mode,
	debug_draw: bool,
	los_filter: bool,
	los_invert: bool,
) {
	gen_i := clamp(sub_op & 0xF, 0, 4)
	mode_i := clamp((sub_op >> 4) & 0xF, 0, 3)
	gen        = hot.Hot_EQS_Generator_Kind(gen_i)
	mode       = hot.Hot_EQS_Run_Mode(mode_i)
	debug_draw = ((sub_op >> 8) & 1) != 0
	los_filter = ((sub_op >> 9) & 1) != 0
	los_invert = ((sub_op >> 10) & 1) != 0
	return
}

visual_script_bind_action_runtime :: proc(
	tH:          Transform_Handle,
	action_name: string,
	trigger:     hot.Hot_Trigger_Edge,
	priority:    int,
	consume:     bool,
	target_proc: string,
	node_uid:    int,
) -> u32 {
	if action_name == "" || (target_proc == "" && node_uid <= 0) do return 0
	_ensure_vs_rt()
	// Route legacy `bind_action` straight into the 16-byte `Hot_Input_Slot` table (preserving `consume` & replace semantics!).
	return u32(hot_input_bind(
		tH               = tH,
		action_name      = action_name,
		target_proc      = target_proc,
		edge             = trigger,
		priority         = priority,
		state_mask       = 0,
		passthrough      = !consume,
		node_uid         = node_uid,
		replace_existing = true,
	))
}

visual_script_unbind_action_runtime :: proc(tH: Transform_Handle, action_name: string) {
	hot_input_unbind_action_for_entity(tH, action_name)
}

visual_script_bind_vector_runtime :: proc(
	tH:          Transform_Handle,
	is_look:     bool,
	priority:    int,
	consume:     bool,
	target_proc: string,
	node_uid:    int,
) -> u32 {
	if target_proc == "" && node_uid <= 0 do return 0
	_ensure_vs_rt()
	return u32(hot_input_bind_vector(
		tH               = tH,
		is_look          = is_look,
		target_proc      = target_proc,
		priority         = priority,
		state_mask       = 0,
		passthrough      = !consume,
		node_uid         = node_uid,
		replace_existing = true,
	))
}

visual_script_unbind_vector_runtime :: proc(tH: Transform_Handle, is_look: bool) {
	hot_input_unbind_vector_for_entity(tH, is_look)
}

visual_script_bind_debug_key_runtime :: proc(
	tH:          Transform_Handle,
	key_code:    int,
	trigger:     hot.Hot_Trigger_Edge,
	target_proc: string,
	node_uid:    int,
) -> u32 {
	if key_code <= 0 || (target_proc == "" && node_uid <= 0) do return 0
	_ensure_vs_rt()
	visual_script_unbind_debug_key_runtime(tH, key_code)

	alloc := _vs_rt_alloc()
	tok := _vs_rt.next_token_id
	_vs_rt.next_token_id += 1
	slot := target_proc != "" ? hot_proc_slot_index(target_proc, true) : -1

	append(&_vs_rt.debug_bindings, _VS_Debug_Key_Binding{
		token_id    = tok,
		entity      = tH,
		key_code    = key_code,
		trigger     = trigger,
		target_proc = target_proc != "" ? strings.clone(target_proc, alloc) : "",
		proc_slot   = slot,
		node_uid    = node_uid,
	})
	return tok
}

visual_script_unbind_debug_key_runtime :: proc(tH: Transform_Handle, key_code: int) {
	if !_vs_rt.initialized do return
	alloc := _vs_rt_alloc()
	for i := len(_vs_rt.debug_bindings) - 1; i >= 0; i -= 1 {
		b := _vs_rt.debug_bindings[i]
		if b.entity == tH && (key_code <= 0 || b.key_code == key_code) {
			if b.target_proc != "" do delete(b.target_proc, alloc)
			ordered_remove(&_vs_rt.debug_bindings, i)
		}
	}
}

visual_script_unbind_all_for_entity :: proc(tH: Transform_Handle) {
	hot_input_unbind_all_for_entity(tH)
	if !_vs_rt.initialized do return
	visual_script_unbind_debug_key_runtime(tH, 0)
}

visual_script_bind_custom_delegate_runtime :: proc(
	tH:              Transform_Handle,
	delegate_name:   string,
	target_proc:     string,
	node_uid:        int,
	listener_entity: Transform_Handle = {},
) {
	if delegate_name == "" || (target_proc == "" && node_uid <= 0) do return
	st := _get_or_create_entity_state(tH)
	if st == nil do return
	alloc := _vs_rt_alloc()
	slot := target_proc != "" ? hot_proc_slot_index(target_proc, true) : -1

	list, has := st.custom_delegates[delegate_name]
	if !has {
		list = make([dynamic]_VS_Custom_Delegate_Listener, 0, 2, alloc)
	}
	// Replace duplicate listener so re-binding is idempotent!
	req_has_l := Handle(listener_entity).generation != 0
	for &item in list {
		item_has_l := Handle(item.listener_entity).generation != 0
		same_listener := (item_has_l == req_has_l) && (!req_has_l || _entity_key(item.listener_entity) == _entity_key(listener_entity))
		if same_listener && ((target_proc != "" && item.target_proc == target_proc) || (node_uid > 0 && item.node_uid == node_uid)) {
			item.proc_slot = slot
			st.custom_delegates[delegate_name] = list
			return
		}
	}
	append(&list, _VS_Custom_Delegate_Listener{
		listener_entity = listener_entity,
		target_proc     = target_proc != "" ? strings.clone(target_proc, alloc) : "",
		proc_slot       = slot,
		node_uid        = node_uid,
	})
	if !has {
		st.custom_delegates[strings.clone(delegate_name, alloc)] = list
	} else {
		st.custom_delegates[delegate_name] = list
	}
}

visual_script_unbind_custom_delegate_runtime :: proc(tH: Transform_Handle, delegate_name: string, listener_entity: Transform_Handle = {}) {
	if !_vs_rt.initialized do return
	ek := _entity_key(tH)
	st, ok := _vs_rt.entities[ek]
	if !ok || st == nil do return
	alloc := _vs_rt_alloc()
	if list, has := st.custom_delegates[delegate_name]; has {
		if Handle(listener_entity).generation == 0 {
			for item in list {
				if item.target_proc != "" do delete(item.target_proc, alloc)
			}
			clear(&list)
		} else {
			want_ek := _entity_key(listener_entity)
			for i := len(list) - 1; i >= 0; i -= 1 {
				if Handle(list[i].listener_entity).generation != 0 && _entity_key(list[i].listener_entity) == want_ek {
					if list[i].target_proc != "" do delete(list[i].target_proc, alloc)
					ordered_remove(&list, i)
				}
			}
		}
		st.custom_delegates[delegate_name] = list
	}
}

visual_script_broadcast_custom_delegate_runtime :: proc(tH: Transform_Handle, delegate_name: string, payload_f32: f32) {
	if !_vs_rt.initialized do return
	ek := _entity_key(tH)
	st, ok := _vs_rt.entities[ek]
	if !ok || st == nil do return
	if list, has := st.custom_delegates[delegate_name]; has {
		// Snapshot slice + cloned `target_proc` strings on temp allocator so a listener can safely `Unbind` or `Bind` mid-broadcast!
		snap := make([]_VS_Custom_Delegate_Listener, len(list), context.temp_allocator)
		for item, si in list {
			snap[si] = item
			if item.target_proc != "" do snap[si].target_proc = strings.clone(item.target_proc, context.temp_allocator)
		}
		w := ctx_world()
		sender_hot := transform_to_hot_entity(tH)
		dt := _vs_rt.last_dt > 0 ? _vs_rt.last_dt : (1.0 / 60.0)
		for item in snap {
			recv_ent := item.listener_entity if item.listener_entity != {} else tH
			if w != nil && !pool_valid(&w.transforms, Handle(recv_ent)) do continue
			if lst := _get_or_create_entity_state(recv_ent); lst != nil {
				lst.bb.last_delegate_sender = tH
			}
			// 1. Live Blueprint Studio unsaved preview hook takes priority over compiled native slots!
			if visual_script_live_callback_hook != nil {
				if visual_script_live_callback_hook(recv_ent, item.node_uid, item.target_proc, dt, payload_f32, {}, true) {
					continue
				}
			}
			// 2. Compiled native dispatch (skipped when `recv_ent` has a live override so Step 3 runs the freshly saved Tier-1 disk graph!)
			if !_entity_has_live_override(w, recv_ent) {
				if item.proc_slot >= 0 {
					if hot_proc_slot_has_fn(item.proc_slot) {
						frame: hot.Hot_Call_Frame
						frame.inputs[0] = {pin_type = .Float,  val_f32  = payload_f32}
						frame.inputs[1] = {pin_type = .Vec2,   val_vec2 = {}}
						frame.inputs[2] = {pin_type = .Bool,   val_bool = true}
						frame.inputs[3] = {pin_type = .Entity, val_ent  = sender_hot}
						frame.input_count = 4
						_ = hot_proc_invoke_slot(item.proc_slot, recv_ent, dt, &frame)
						continue
					}
				} else if item.target_proc != "" {
					if resolved := hot_proc_slot_index(item.target_proc, false); resolved >= 0 && hot_proc_slot_has_fn(resolved) {
						frame: hot.Hot_Call_Frame
						frame.inputs[0] = {pin_type = .Float,  val_f32  = payload_f32}
						frame.inputs[1] = {pin_type = .Vec2,   val_vec2 = {}}
						frame.inputs[2] = {pin_type = .Bool,   val_bool = true}
						frame.inputs[3] = {pin_type = .Entity, val_ent  = sender_hot}
						frame.input_count = 4
						_ = hot_proc_invoke_slot(resolved, recv_ent, dt, &frame)
						continue
					}
				}
			}
			_dispatch_bound_target(recv_ent, item.target_proc, item.proc_slot, item.node_uid, payload_f32, {}, true)
		}
	}
}

visual_script_bind_on_hit :: proc(tH: Transform_Handle, target_proc: string) {
	if tH == {} || target_proc == "" do return
	st := _get_or_create_entity_state(tH)
	if st == nil do return
	alloc := _vs_rt_alloc()
	if st.on_hit_proc != "" do delete(st.on_hit_proc, alloc)
	st.on_hit_proc = strings.clone(target_proc, alloc)
	st.on_hit_slot = hot_proc_slot_index(target_proc, true)
}

visual_script_unbind_on_hit :: proc(tH: Transform_Handle) {
	if !_vs_rt.initialized || tH == {} do return
	st, ok := _vs_rt.entities[_entity_key(tH)]
	if !ok || st == nil do return
	if st.on_hit_proc != "" {
		delete(st.on_hit_proc, _vs_rt_alloc())
		st.on_hit_proc = ""
	}
	st.on_hit_slot = -1
}

visual_script_bind_on_overlap :: proc(tH: Transform_Handle, target_proc: string) {
	if tH == {} || target_proc == "" do return
	st := _get_or_create_entity_state(tH)
	if st == nil do return
	alloc := _vs_rt_alloc()
	if st.on_overlap_proc != "" do delete(st.on_overlap_proc, alloc)
	st.on_overlap_proc = strings.clone(target_proc, alloc)
	st.on_overlap_slot = hot_proc_slot_index(target_proc, true)
}

visual_script_unbind_on_overlap :: proc(tH: Transform_Handle) {
	if !_vs_rt.initialized || tH == {} do return
	st, ok := _vs_rt.entities[_entity_key(tH)]
	if !ok || st == nil do return
	if st.on_overlap_proc != "" {
		delete(st.on_overlap_proc, _vs_rt_alloc())
		st.on_overlap_proc = ""
	}
	st.on_overlap_slot = -1
}

vg_destroy_blackboard :: proc(bb: ^VG_Runtime_Blackboard) {
	if bb == nil do return
	alloc := _vs_rt_alloc()
	delete(bb.last_exec_path)
	for i in 0 ..< VG_MAX_VARS {
		delete(bb.str_heap[i])
	}
	for cs in bb.override_cstrs {
		delete(cs, alloc)
	}
	delete(bb.override_cstrs)
	for _, cs in bb.interned_cstrs {
		delete(cs, alloc)
	}
	delete(bb.interned_cstrs)
	for _, buf in bb.live_pin_blobs {
		delete(buf)
	}
	delete(bb.live_pin_blobs)
	for k, v in bb.var_blobs {
		delete(k, alloc)
		delete(v)
	}
	delete(bb.var_blobs)
	for k, entry in bb.state_blobs {
		delete(k, alloc)
		delete(entry.buf)
		delete(entry.fields)
	}
	delete(bb.state_blobs)
	for k, v in bb.var_f32_seqs {
		delete(k, alloc)
		delete(v)
	}
	delete(bb.var_f32_seqs)
	for k, entry in bb.var_seqs {
		delete(k, alloc)
		if entry.owns_alloc && entry.data != nil {
			mem.free(entry.data, alloc)
		}
	}
	delete(bb.var_seqs)
	for _, entry in bb.node_timers {
		if entry.async_done_proc != "" do delete(entry.async_done_proc, alloc)
	}
	delete(bb.node_timers)
	delete(bb.live_pin_values)
	bb^ = {}
}

@(private = "package")
_free_entity_state :: proc(st: ^_VS_Entity_State) {
	if st == nil do return
	alloc := _vs_rt_alloc()
	vg_destroy_blackboard(&st.bb)
	if st.graph_path_bound != "" do delete(st.graph_path_bound, alloc)
	if st.on_hit_proc != "" do delete(st.on_hit_proc, alloc)
	if st.on_overlap_proc != "" do delete(st.on_overlap_proc, alloc)
	for k, list in st.custom_delegates {
		delete(k, alloc)
		for item in list {
			if item.target_proc != "" do delete(item.target_proc, alloc)
		}
		delete(list)
	}
	delete(st.custom_delegates)
	free(st, alloc)
}

@(private = "package")
_vs_entity_state_retain :: proc(tH: Transform_Handle) -> ^_VS_Entity_State {
	if !_vs_rt.initialized || tH == {} do return nil
	if st, ok := _vs_rt.entities[_entity_key(tH)]; ok && st != nil {
		st.exec_depth += 1
		return st
	}
	return nil
}

@(private = "package")
_vs_entity_state_release :: proc(st: ^_VS_Entity_State) {
	if st == nil do return
	if st.exec_depth > 0 do st.exec_depth -= 1
	if st.exec_depth == 0 && st.pending_free {
		_free_entity_state(st)
	}
}

visual_script_destroy_entity_state :: proc(tH: Transform_Handle) {
	gameplay_event_unbind_all_for_entity(tH)
	if !_vs_rt.initialized do return
	visual_script_unbind_all_for_entity(tH)
	ek := _entity_key(tH)
	if st, ok := _vs_rt.entities[ek]; ok && st != nil {
		delete_key(&_vs_rt.entities, ek)
		if st.exec_depth > 0 {
			st.pending_free = true
		} else {
			_free_entity_state(st)
		}
	}
	// Evict any cross-entity delegate subscriptions where the destroyed entity was a listener.
	alloc := _vs_rt_alloc()
	for _, other_st in _vs_rt.entities {
		if other_st == nil do continue
		for dk, &list in other_st.custom_delegates {
			_ = dk
			for i := len(list) - 1; i >= 0; i -= 1 {
				if Handle(list[i].listener_entity).generation != 0 && _entity_key(list[i].listener_entity) == ek {
					if list[i].target_proc != "" do delete(list[i].target_proc, alloc)
					ordered_remove(&list, i)
				}
			}
		}
	}
}

// Ensures every VisualScriptRunner starts Play Mode with fresh runtime state (`init_fired = false`),
// even when loading legacy `.scene` files saved before `init_fired` carried `json:"-"`.
@(phase={key=Phase.EnteredPlayMode, order=-50})
visual_script_entering_play_mode :: proc() {
	visual_script_reset_runtime_state()
}

// Resets all runtime Blueprint bindings & per-entity Blackboards when Play/Simulate stops!
@(phase={key=Phase.ExitingPlayMode, order=0})
visual_script_exiting_play_mode :: proc() {
	visual_script_reset_runtime_state()
}

@(phase={key=Phase.Shutdown, order=90})
_visual_script_live_overrides_shutdown :: proc() {
	vg_clear_graph_live_overrides()
}

visual_script_reset_runtime_state :: proc() {
	hot_cartridge_clear_faults()
	hot_input_reset_all()
	gameplay_event_reset()
	if _vs_rt.initialized {
		alloc := _vs_rt_alloc()
		for b in _vs_rt.debug_bindings {
			if b.target_proc != "" do delete(b.target_proc, alloc)
		}
		clear(&_vs_rt.debug_bindings)

		for _, st in _vs_rt.entities {
			_free_entity_state(st)
		}
		clear(&_vs_rt.entities)
	}

	if w := ctx_world(); w != nil {
		if pool := visual_script_runners(w); pool != nil {
			it := pool_iterator(pool)
			for r, _ in pool_next(&it) {
				if r != nil {
					r.init_fired  = false
					r.state_accum = 0.0
					r.state_vec   = {}
				}
			}
		}
	}
}

// Deterministic helpers for headless unit tests & Studio debug simulation buttons!
visual_script_active_action_binding_count :: proc() -> int {
	return hot_input_active_discrete_binding_count()
}

visual_script_fire_action_for_test :: proc(action_name: string, pressed: bool = true) -> int {
	return hot_input_dispatch_action(action_name, pressed, !pressed, pressed)
}

visual_script_fire_debug_key_for_test :: proc(key_code: int, pressed: bool = true) -> int {
	if !_vs_rt.initialized do return 0
	snap := make([dynamic]_VS_Debug_Key_Binding, 0, len(_vs_rt.debug_bindings), context.temp_allocator)
	for b in _vs_rt.debug_bindings {
		if b.key_code == key_code {
			bc := b
			if b.target_proc != "" do bc.target_proc = strings.clone(b.target_proc, context.temp_allocator)
			append(&snap, bc)
		}
	}
	fired := 0
	for b in snap {
		fire := false
		switch b.trigger {
		case .Pressed:  fire = pressed
		case .Released: fire = !pressed
		case .Both:     fire = true
		case .Held:     fire = pressed
		}
		if fire {
			fired += 1
			_dispatch_bound_target(b.entity, b.target_proc, b.proc_slot, b.node_uid, pressed ? 1.0 : 0.0, {}, pressed)
		}
	}
	return fired
}

// Guards against a stale default `compiled_proc_name` (such as `mhgraph_hover_oscillator`)
// hijacking a runner whose `graph_path` was changed to a different Blueprint script.
@(private = "package")
_runner_compiled_proc_matches_graph :: proc(r: ^VisualScriptRunner) -> bool {
	if r == nil || r.compiled_proc_name == "" do return false
	if r.graph_path == "" do return true
	cp_stem := strings.trim_prefix(r.compiled_proc_name, "mhgraph_")
	gp_stem := filepath.stem(filepath.base(r.graph_path))
	// Compare ignoring non-alnum separators so `hover-oscillator` matches `hover_oscillator`
	sb := strings.builder_make(0, len(gp_stem), context.temp_allocator)
	for i in 0 ..< len(gp_stem) {
		ch := gp_stem[i]
		if (ch >= 'a' && ch <= 'z') || (ch >= 'A' && ch <= 'Z') || (ch >= '0' && ch <= '9') || ch == '_' {
			strings.write_byte(&sb, ch)
		} else {
			strings.write_byte(&sb, '_')
		}
	}
	return strings.equal_fold(cp_stem, strings.to_string(sb))
}

// Optional live editor event hook so Hit/Overlap/Trigger/Destroy events run unsaved live graphs too.
visual_script_live_event_hook: proc(graph_path: string, tH: Transform_Handle, dt: f32, r: ^VisualScriptRunner, ev_kind: VG_Node_Kind) -> bool

// Tracks Blueprint paths edited & saved in this editor session (without native cartridge rebuild)
// so runtime runners execute fresh VM bytecode instead of stale compiled native procs.
@(private = "file")
_vs_live_override_paths: map[string]bool

vg_mark_graph_live_override :: proc(graph_path: string) {
	if graph_path == "" do return
	k := _vg_canonical_graph_cache_key(graph_path, context.temp_allocator)
	if k == "" do return
	prev := context.allocator
	context.allocator = runtime.default_allocator()
	defer context.allocator = prev
	if _vs_live_override_paths == nil {
		_vs_live_override_paths = make(map[string]bool, 8)
	}
	if !(k in _vs_live_override_paths) {
		_vs_live_override_paths[strings.clone(k)] = true
	}
}

vg_clear_graph_live_overrides :: proc() {
	for k in _vs_live_override_paths do delete(k, runtime.default_allocator())
	delete(_vs_live_override_paths)
	_vs_live_override_paths = nil
}

@(private = "file")
_vg_graph_has_live_override :: proc(graph_path: string) -> bool {
	if graph_path == "" || len(_vs_live_override_paths) == 0 do return false
	k := _vg_canonical_graph_cache_key(graph_path, context.temp_allocator)
	return k != "" && _vs_live_override_paths[k]
}

@(private = "package")
_fire_runner_destroy_event :: proc(r: ^VisualScriptRunner) {
	if r == nil || !r.init_fired do return
	tH := r.owner
	if r.live_preview && visual_script_live_event_hook != nil && r.graph_path != "" {
		if visual_script_live_event_hook(r.graph_path, tH, 0.0, r, .Event_Destroy) do return
	}
	destroy_sym := fmt.tprintf("%s__on_destroy", r.compiled_proc_name)
	if !_vg_graph_has_live_override(r.graph_path) && _runner_compiled_proc_matches_graph(r) && hot_proc_exists(destroy_sym) {
		hot_proc_invoke(destroy_sym, tH, 0.0, nil)
		return
	}
	if r.graph_path != "" {
		if g := _get_or_load_disk_graph(r.graph_path); g != nil {
			if st := _get_or_create_entity_state(tH, g, r); st != nil {
				vg_eval_event_live(g, &st.bb, tH, 0.0, .Event_Destroy)
			}
		}
	}
}

// Ticks all enabled `VisualScriptRunner` Blueprint components right after `input_manager_dispatch` (`order=-20`)!
@(update={order=-15})
visual_script_runners_tick :: proc(dt: f32) {
	w := ctx_world()
	if w == nil do return
	_ensure_vs_rt()
	_vs_rt.last_dt = dt
	_vs_rt.tick_epoch += 1
	_vs_rt.inside_runners_tick = true
	defer _vs_rt.inside_runners_tick = false

	// 0. Advance active Blueprint Delay & Cooldown timers ONCE per tick frame.
	for _, st in _vs_rt.entities {
		if st == nil || st.bb.node_timers == nil do continue
		obj_dt := (st.entity != {} && pool_valid(&w.transforms, Handle(st.entity))) ? transform_dt(st.entity, dt) : dt
		for _, &entry in st.bb.node_timers {
			if entry.remaining > 0.0 && entry.last_tick_epoch != _vs_rt.tick_epoch {
				entry.remaining = max(entry.remaining - obj_dt, f32(0.0))
				entry.last_tick_epoch = _vs_rt.tick_epoch
			}
		}
	}

	// 0b. Flush any anti-stuck-key / stolen-release latches dirtied by state-mask or mute changes
	hot_input_flush_stolen_latches()

	// 1. Poll `[DEV]` Debug Key Bindings (`0 ns` when `len(_vs_rt.debug_bindings) == 0`!)
	if len(_vs_rt.debug_bindings) > 0 {
		snap_dbg := make([]_VS_Debug_Key_Binding, len(_vs_rt.debug_bindings), context.temp_allocator)
		for b, bi in _vs_rt.debug_bindings {
			snap_dbg[bi] = b
			if b.target_proc != "" do snap_dbg[bi].target_proc = strings.clone(b.target_proc, context.temp_allocator)
		}
		for b in snap_dbg {
			if !pool_valid(&w.transforms, Handle(b.entity)) do continue
			k := input.Key(b.key_code)
			kp := input.key_pressed(k)
			kr := input.key_released(k)
			if kp && (b.trigger == .Pressed || b.trigger == .Both) {
				_dispatch_bound_target(b.entity, b.target_proc, b.proc_slot, b.node_uid, 1.0, {}, true)
			} else if kr && (b.trigger == .Released || b.trigger == .Both) {
				_dispatch_bound_target(b.entity, b.target_proc, b.proc_slot, b.node_uid, 0.0, {}, false)
			} else if b.trigger == .Held && input.key_down(k) {
				_dispatch_bound_target(b.entity, b.target_proc, b.proc_slot, b.node_uid, 1.0, {}, true)
			}
		}
	}

	// 1b. Pump tag-routed POD gameplay events (`Hot_Gameplay_Event`)
	gameplay_event_pump(dt)

	// 1b. Poll Physics solid Hit events -> direct `hot.bind_on_hit` callbacks AND `.Event_On_Hit`
	if _vs_physics_bridge.poll_hits != nil {
		solid_hits := _vs_physics_bridge.poll_hits(context.temp_allocator)
		dispatch_hit_side :: proc(w: ^World, self_h, other_h: Transform_Handle, pt, norm, rel_v: [3]f32, imp, pen: f32, dt: f32) {
			if self_h == {} || other_h == {} || !pool_valid(&w.transforms, Handle(self_h)) do return
			// Direct Odin / Blueprint callback bound via `hot.bind_on_hit` (3-tier live -> native -> disk VM)
			if _vs_rt.initialized {
				if st_b, ok_b := _vs_rt.entities[_entity_key(self_h)]; ok_b && st_b != nil && st_b.on_hit_proc != "" {
					proc_nm := strings.clone(st_b.on_hit_proc, context.temp_allocator)
					slot := st_b.on_hit_slot
					st_b.bb.trigger_other_entity = other_h
					st_b.bb.hit_point   = pt
					st_b.bb.hit_normal  = norm
					st_b.bb.hit_impulse = imp
					handled := false
					if visual_script_live_callback_hook != nil {
						handled = visual_script_live_callback_hook(self_h, 0, proc_nm, dt, imp, {pt.x, pt.y}, true)
					}
					if !handled && !_entity_has_live_override(w, self_h) {
						frame: hot.Hot_Call_Frame
						frame.inputs[0] = {pin_type = .Entity, val_ent = transform_to_hot_entity(other_h)}
						frame.inputs[1] = {pin_type = .Vec3,   val_vec3 = pt}
						frame.inputs[2] = {pin_type = .Vec3,   val_vec3 = norm}
						frame.inputs[3] = {pin_type = .Float,  val_f32  = imp}
						frame.inputs[4] = {pin_type = .Vec3,   val_vec3 = rel_v}
						frame.inputs[5] = {pin_type = .Float,  val_f32  = pen}
						frame.input_count = 6
						if slot >= 0 {
							if hot_proc_slot_has_fn(slot) {
								_ = hot_proc_invoke_slot(slot, self_h, dt, &frame)
								handled = true
							}
						} else if resolved := hot_proc_slot_index(proc_nm, false); resolved >= 0 && hot_proc_slot_has_fn(resolved) {
							_ = hot_proc_invoke_slot(resolved, self_h, dt, &frame)
							handled = true
						}
					}
					if !handled {
						if _, r_cb := transform_get_comp(self_h, VisualScriptRunner); r_cb != nil && r_cb.graph_path != "" {
							if g_disk := _get_or_load_disk_graph(r_cb.graph_path); g_disk != nil {
								vg_eval_custom_proc_live(g_disk, &st_b.bb, self_h, dt, proc_nm, imp, {pt.x, pt.y}, true)
							}
						}
					}
				}
			}
			// VisualScriptRunner `.Event_On_Hit`
			if _, r := transform_get_comp(self_h, VisualScriptRunner); r != nil && r.enabled {
				st := _get_or_create_entity_state(self_h, nil, r)
				if st == nil do return
				st.bb.trigger_other_entity = other_h
				st.bb.hit_point   = pt
				st.bb.hit_normal  = norm
				st.bb.hit_impulse = imp
				if r.live_preview && visual_script_live_event_hook != nil && r.graph_path != "" {
					if visual_script_live_event_hook(r.graph_path, self_h, dt, r, .Event_On_Hit) do return
				}
				hit_sym := fmt.tprintf("%s__on_hit", r.compiled_proc_name)
				if !_vg_graph_has_live_override(r.graph_path) && _runner_compiled_proc_matches_graph(r) && hot_proc_exists(hit_sym) {
					frame: hot.Hot_Call_Frame
					frame.inputs[0] = {pin_type = .Entity, val_ent  = transform_to_hot_entity(other_h)}
					frame.inputs[1] = {pin_type = .Vec3,   val_vec3 = pt}
					frame.inputs[2] = {pin_type = .Vec3,   val_vec3 = norm}
					frame.inputs[3] = {pin_type = .Float,  val_f32  = imp}
					frame.input_count = 4
					hot_proc_invoke(hit_sym, self_h, dt, &frame)
				} else if g_disk := _get_or_load_disk_graph(r.graph_path); g_disk != nil {
					vg_eval_event_live(g_disk, &st.bb, self_h, dt, .Event_On_Hit)
				}
			}
		}
		for h in solid_hits {
			dispatch_hit_side(w, h.a, h.b, h.point,  h.normal,  h.rel_velocity, h.impulse, h.penetration, dt)
			if h.a != h.b {
				dispatch_hit_side(w, h.b, h.a, h.point, -h.normal, -h.rel_velocity, h.impulse, h.penetration, dt)
			}
		}
	}

	// 1c. Poll Physics Trigger Overlap Enter/Exit -> direct `hot.bind_on_overlap` callbacks AND `.Event_On_Overlap_Enter`/`.Event_On_Overlap_Exit`
	if _vs_physics_bridge.poll_overlaps != nil {
		ov_events := _vs_physics_bridge.poll_overlaps(context.temp_allocator)
		dispatch_overlap_side :: proc(w: ^World, self_h, other_h: Transform_Handle, entered: bool, pt, norm: [3]f32, dt: f32) {
			if self_h == {} || other_h == {} || !pool_valid(&w.transforms, Handle(self_h)) do return
			if _vs_rt.initialized {
				if st_b, ok_b := _vs_rt.entities[_entity_key(self_h)]; ok_b && st_b != nil && st_b.on_overlap_proc != "" {
					proc_nm := strings.clone(st_b.on_overlap_proc, context.temp_allocator)
					slot := st_b.on_overlap_slot
					st_b.bb.trigger_other_entity = other_h
					st_b.bb.hit_point  = pt
					st_b.bb.hit_normal = norm
					handled := false
					if visual_script_live_callback_hook != nil {
						handled = visual_script_live_callback_hook(self_h, 0, proc_nm, dt, entered ? 1.0 : 0.0, {pt.x, pt.y}, entered)
					}
					if !handled && !_entity_has_live_override(w, self_h) {
						frame: hot.Hot_Call_Frame
						frame.inputs[0] = {pin_type = .Entity, val_ent  = transform_to_hot_entity(other_h)}
						frame.inputs[1] = {pin_type = .Bool,   val_bool = entered}
						frame.inputs[2] = {pin_type = .Vec3,   val_vec3 = pt}
						frame.inputs[3] = {pin_type = .Vec3,   val_vec3 = norm}
						frame.input_count = 4
						if slot >= 0 {
							if hot_proc_slot_has_fn(slot) {
								_ = hot_proc_invoke_slot(slot, self_h, dt, &frame)
								handled = true
							}
						} else if resolved := hot_proc_slot_index(proc_nm, false); resolved >= 0 && hot_proc_slot_has_fn(resolved) {
							_ = hot_proc_invoke_slot(resolved, self_h, dt, &frame)
							handled = true
						}
					}
					if !handled {
						if _, r_cb := transform_get_comp(self_h, VisualScriptRunner); r_cb != nil && r_cb.graph_path != "" {
							if g_disk := _get_or_load_disk_graph(r_cb.graph_path); g_disk != nil {
								vg_eval_custom_proc_live(g_disk, &st_b.bb, self_h, dt, proc_nm, entered ? 1.0 : 0.0, {pt.x, pt.y}, entered)
							}
						}
					}
				}
			}
			if _, r := transform_get_comp(self_h, VisualScriptRunner); r != nil && r.enabled {
				st := _get_or_create_entity_state(self_h, nil, r)
				if st == nil do return
				st.bb.trigger_other_entity = other_h
				st.bb.hit_point  = pt
				st.bb.hit_normal = norm
				ev_kind := VG_Node_Kind.Event_On_Overlap_Enter if entered else VG_Node_Kind.Event_On_Overlap_Exit
				if r.live_preview && visual_script_live_event_hook != nil && r.graph_path != "" {
					if visual_script_live_event_hook(r.graph_path, self_h, dt, r, ev_kind) do return
				}
				ev_sym  := fmt.tprintf("%s__%s", r.compiled_proc_name, "on_overlap_enter" if entered else "on_overlap_exit")
				if !_vg_graph_has_live_override(r.graph_path) && _runner_compiled_proc_matches_graph(r) && hot_proc_exists(ev_sym) {
					frame: hot.Hot_Call_Frame
					frame.inputs[0] = {pin_type = .Entity, val_ent = transform_to_hot_entity(other_h)}
					frame.input_count = 1
					hot_proc_invoke(ev_sym, self_h, dt, &frame)
				} else if g_disk := _get_or_load_disk_graph(r.graph_path); g_disk != nil {
					vg_eval_event_live(g_disk, &st.bb, self_h, dt, ev_kind)
				}
			}
		}
		for ov in ov_events {
			dispatch_overlap_side(w, ov.trigger, ov.other, ov.entered, ov.point,  ov.normal, dt)
			if ov.trigger != ov.other {
				dispatch_overlap_side(w, ov.other, ov.trigger, ov.entered, ov.point, -ov.normal, dt)
			}
		}
	}

	// 1d. Poll Legacy Physics trigger / contact begin events for `.Event_On_Trigger`
	if _vs_physics_bridge.poll_triggers != nil {
		hits := _vs_physics_bridge.poll_triggers(context.temp_allocator)
		for h in hits {
			if h.self_entity == {} || !pool_valid(&w.transforms, Handle(h.self_entity)) do continue
			if _, r := transform_get_comp(h.self_entity, VisualScriptRunner); r != nil && r.enabled {
				st := _get_or_create_entity_state(h.self_entity, nil, r)
				if st == nil do continue
				st.bb.trigger_other_entity = h.other_entity
				if r.live_preview && visual_script_live_event_hook != nil && r.graph_path != "" {
					if visual_script_live_event_hook(r.graph_path, h.self_entity, dt, r, .Event_On_Trigger) do continue
				}
				trig_sym := fmt.tprintf("%s__on_trigger", r.compiled_proc_name)
				if !_vg_graph_has_live_override(r.graph_path) && _runner_compiled_proc_matches_graph(r) && hot_proc_exists(trig_sym) {
					frame: hot.Hot_Call_Frame
					frame.inputs[0] = {pin_type = .Entity, val_ent = transform_to_hot_entity(h.other_entity)}
					frame.input_count = 1
					hot_proc_invoke(trig_sym, h.self_entity, dt, &frame)
				} else if g_disk := _get_or_load_disk_graph(r.graph_path); g_disk != nil {
					vg_eval_event_live(g_disk, &st.bb, h.self_entity, dt, .Event_On_Trigger)
				}
			}
		}
	}

	pool := visual_script_runners(w)
	if pool != nil {
		it := pool_iterator(pool)
		for r_iter, r_handle in pool_next(&it) {
			r := r_iter
			if r == nil || !r.enabled do continue
			tH := r.owner
			if !pool_valid(&w.transforms, Handle(tH)) do continue

			// 2. If the Blueprint Studio has unsaved live edits open for this graph, evaluate Tier-1 (0 ms)!
			if r.live_preview && visual_script_live_editor_hook != nil && r.graph_path != "" {
				if visual_script_live_editor_hook(r.graph_path, tH, dt, r) {
					continue
				}
			}

			// 3. Fire `Event_Init` (`BeginPlay`) ONCE per entity before any Tick!
			use_compiled := _runner_compiled_proc_matches_graph(r) && !_vg_graph_has_live_override(r.graph_path)
			if !r.init_fired {
				r.init_fired = true
				g_disk := _get_or_load_disk_graph(r.graph_path)
				st := _get_or_create_entity_state(tH, g_disk, r)
				init_sym := fmt.tprintf("%s__on_init", r.compiled_proc_name)
				if use_compiled && hot_proc_exists(init_sym) {
					hot_proc_invoke(init_sym, tH, dt, nil)
				} else if g_disk != nil && st != nil {
					vg_eval_event_live(g_disk, &st.bb, tH, dt, .Event_Init)
				}
				// `Event_Init` may synchronously destroy `tH` or remove `VisualScriptRunner`!
				if !pool_valid(&w.transforms, Handle(tH)) || !pool_valid(pool, r_handle) do continue
				r = pool_get(pool, r_handle)
				if r == nil || !r.enabled do continue
			}

			// 4. Opt-In Tick: If compiled `r.compiled_proc_name` exists, run native machine code;
			//    if not compiled yet (or `Event_Tick` was omitted for pure event-driven Blueprints!),
			//    skip in `0 ns` when `Event_Tick` is absent!
			if use_compiled && hot_proc_exists(r.compiled_proc_name) {
				frame: hot.Hot_Call_Frame
				frame.inputs[0] = {pin_type = .Float, pass_mode = .Copy_Value,   val_f32 = r.param_a}
				frame.inputs[1] = {pin_type = .Float, pass_mode = .Copy_Value,   val_f32 = r.param_b}
				frame.inputs[2] = {pin_type = .Float, pass_mode = .By_Reference, ref_ptr = &r.state_accum}
				frame.inputs[3] = {pin_type = .Vec3,  pass_mode = .By_Reference, ref_ptr = &r.state_vec}
				frame.input_count = 4
				hot_proc_invoke(r.compiled_proc_name, tH, dt, &frame)
			} else if r.graph_path != "" {
				if g_disk := _get_or_load_disk_graph(r.graph_path); g_disk != nil && vg_has_tick_event(g_disk) {
					if st := _get_or_create_entity_state(tH, g_disk, r); st != nil {
						vg_eval_graph_live(g_disk, &st.bb, tH, dt)
					}
				}
			}
		}
	}

	// 5. Fire async/latent Delay_Timer completions that were NOT already stepped synchronously by Event_Tick this frame.
	_Pending_Delay_Fire :: struct {
		entity:    Transform_Handle,
		node_uid:  int,
		done_proc: string,
		done_slot: i32,
		duration:  f32,
	}
	expired := make([dynamic]_Pending_Delay_Fire, 0, 4, context.temp_allocator)
	for _, st in _vs_rt.entities {
		if st == nil || st.bb.node_timers == nil || st.entity == {} do continue
		if !pool_valid(&w.transforms, Handle(st.entity)) do continue
		for n_uid, &entry in st.bb.node_timers {
			if !entry.is_cooldown && entry.async_armed && entry.remaining <= 0.0 && entry.last_step_epoch != _vs_rt.tick_epoch {
				entry.async_armed     = false
				entry.async_completed = true
				append(&expired, _Pending_Delay_Fire{
					entity    = st.entity,
					node_uid  = entry.async_done_node_uid > 0 ? entry.async_done_node_uid : (entry.async_done_proc != "" ? 0 : int(n_uid)),
					done_proc = entry.async_done_proc != "" ? strings.clone(entry.async_done_proc, context.temp_allocator) : "",
					done_slot = entry.async_done_slot,
					duration  = entry.duration,
				})
			}
		}
	}
	for ex in expired {
		_dispatch_bound_target(ex.entity, ex.done_proc, ex.done_slot, ex.node_uid, ex.duration, {}, true)
	}
}
// Scrubs any `val_cstr` pointers inside entity blackboards that point outside
// `bb.str_bufs[vi]` (e.g. `.rodata` string literals from a hot-reloaded DLL)
// by copying them into host-owned inline `str_bufs` and clearing volatile
// `live_pin_values` before unloading the cartridge DLLs.
visual_script_scrub_external_cstrings :: proc() {
	if !_vs_rt.initialized do return
	for _, st in _vs_rt.entities {
		if st == nil do continue
		bb := &st.bb
		for vi in 0 ..< VG_MAX_VARS {
			slot := &bb.slots[vi]
			if slot.pin_type != .String && slot.pin_type != .Asset do continue
			s := hot.slot_read_string(slot)
			if len(bb.str_heap[vi]) > 0 {
				buf_start := uintptr(raw_data(bb.str_heap[vi][:]))
				buf_end   := buf_start + uintptr(len(bb.str_heap[vi]))
				ptr_val   := slot.val_cstr != nil ? uintptr(rawptr(slot.val_cstr)) : uintptr(slot.str_ptr)
				if ptr_val >= buf_start && ptr_val < buf_end do continue
			}
			_bb_write_string_slot(bb, vi, s)
		}
		if bb.live_pin_values != nil {
			clear(&bb.live_pin_values)
		}
		if bb.live_pin_blobs != nil {
			for _, buf in bb.live_pin_blobs {
				delete(buf)
			}
			clear(&bb.live_pin_blobs)
		}
	}
}

// =============================================================================
// Tier-1 Crash-Proof In-RAM Graph Evaluator (`0.00 ms`, Zero Segfault Risk)
// =============================================================================

// Writes a scalar/vector/handle `Hot_Slot` value into a live cartridge variable pointer (shared by evaluator & inspector).
vg_write_slot_to_var_ptr :: proc(dst: rawptr, pt: hot.Hot_Pin_Type, val: ^hot.Hot_Slot, copy_bytes: int = 0) {
	_slot_write_to_ptr(dst, pt, val, copy_bytes)
}
