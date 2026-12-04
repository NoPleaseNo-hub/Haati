package engine

// =============================================================================
// WOLFGUARD V4 — ASYNC ZERO-JSON DIRTY-BITMASK BINARY SNAPSHOT ENGINE (`HTWG0004`)
// =============================================================================
// Replaces synchronous main-thread JSON scene serialization with a private,
// WolfGuard-only raw binary snapshot pipeline designed for zero frame hitches:
//   1. Dirty Bitmask (`[]u64`, 1 bit per Transform pool slot) + `_world_ver` delta
//      detection so unchanged entities are NEVER re-read on the main thread.
//   2. Double-Buffered `core:mem/virtual.Arena` staging slabs (zero per-snapshot
//      heap churn, instant ~10 ns reset) — main thread stages ONLY dirty entities
//      in microseconds and returns immediately (ZERO `job_wait`!).
//   3. Multi-Core Background `core.job_dispatch` + `core.job_parallel_for` workers
//      encode dirty entities, maintain a compacting binary entity cache, assemble
//      the `HTWG0004` stream in parallel straight into the INACTIVE 15 MB Kernel
//      RAM Vault slot, compute IEEE CRC32, and atomically flip `scene_active_slot`.
//   4. Strict build-fingerprint + per-`TypeKey` `(GUID, size, layout_hash)` +
//      CRC32 guards reject stale/corrupt payloads before touching live World state.

import "base:intrinsics"
import "base:runtime"
import "core:encoding/endian"
import "core:encoding/uuid"
import "core:fmt"
import "core:hash"
import "core:math"
import "core:mem"
import "core:mem/virtual"
import "core:reflect"
import "core:strings"
import "core:sync"
import "core:time"
import core "haati:engine/core"

WG_SNAPSHOT_MAGIC       :: "HTWG0004"
WG_SNAPSHOT_VERSION     :: u32(4)
WG_SNAPSHOT_HEADER_SIZE :: 48
WG_SNAPSHOT_MAX_ITEMS   :: 2_000_000
WG_SNAPSHOT_MAX_DEPTH   :: 48
WG_INLINE_MASK_WORDS    :: 256 // 16,384 transform slots inline with zero heap allocs

WG_Snapshot_Telemetry :: struct {
	last_stage_us:      f64,
	last_encode_us:     f64,
	last_dirty_count:   u32,
	last_entity_count:  u32,
	last_bytes:         u32,
	total_snapshots:    u64,
	dropped_busy:       u64,
	active_vault_slot:  u32,
	inflight:           bool,
}

@(private = "file")
_WG_Schema_Entry :: struct {
	computed:    bool,
	valid:       bool,
	is_pod:      bool,
	key:         TypeKey,
	tid:         typeid,
	guid:        Asset_GUID,
	struct_size: u32,
	layout_hash: u64,
}

@(private = "file")
_WG_Staged_Comp :: struct {
	key:      TypeKey,
	local_id: Local_ID,
	enabled:  bool,
	is_pod:   bool,
	payload:  []u8,
}

@(private = "file")
_WG_Staged_Entity :: struct {
	local_id:                Local_ID,
	parent_lid:              Local_ID,
	position:                [3]f32,
	rotation:                [4]f32,
	scale:                   [3]f32,
	render_layer:            u32,
	custom_time_scale:       f32,
	flags:                   u8, // bit0=is_active, bit1=nested_owned, bit2=has_custom_ts, bit3=ignore_global_ts
	name:                    string,
	comps:                   []_WG_Staged_Comp,
}

@(private = "file")
_WG_Stage_Slot :: struct {
	arena:            virtual.Arena,
	arena_ready:      bool,
	scene_session_id: u32,
	scene_kind:       Scene_Kind,
	root_lid:         Local_ID,
	full_reset:       bool,
	ordered_lids:     []Local_ID,
	dirty_entities:   []_WG_Staged_Entity,
	used_schemas:     [TypeKey]bool,
	target_vault:     Wolf_Guard_Vault_Handle,
	out_bytes_ptr:    ^[]u8,
	out_alloc:        runtime.Allocator,
	stage_us:         f64,
}

@(private = "file")
_WG_Cache_Slice :: struct {
	data: []u8,
}

@(private = "file")
_WG_BG_Job_Ctx :: struct {
	slot_idx: int,
}

@(private = "file")
_wg_snap: struct {
	init_mu:           sync.Mutex,
	schemas_ready:     bool,
	build_fingerprint: u64,
	schemas:           [TypeKey]_WG_Schema_Entry,

	// Dirty bitmask (1 bit per World.transforms pool index)
	dirty_words:       [WG_INLINE_MASK_WORDS]u64,
	all_dirty:         u32,
	dirty_gen:         u64,

	// Main-thread delta mirror (detects direct struct-field edits without setters)
	last_scene_sid:    u32,
	last_world_ver:    [WG_INLINE_MASK_WORDS * 64]u32,
	last_comp_count:   [WG_INLINE_MASK_WORDS * 64]u32,
	last_lid:          [WG_INLINE_MASK_WORDS * 64]Local_ID,
	last_pos:          [WG_INLINE_MASK_WORDS * 64][3]f32,
	last_rot:          [WG_INLINE_MASK_WORDS * 64][4]f32,
	last_scl:          [WG_INLINE_MASK_WORDS * 64][3]f32,

	// Double-buffered main->background staging arenas
	stages:            [2]_WG_Stage_Slot,
	next_stage_idx:    int,
	inflight:          i32,
	fence:             core.Job_Fence,
	job_ctx:           [2]_WG_BG_Job_Ctx,

	// Background compacting entity binary cache (owned exclusively by BG job while inflight == 1)
	bg_mu:             sync.Mutex,
	cache_arenas:      [2]virtual.Arena,
	cache_arena_ready: [2]bool,
	cache_cur:         int,
	cache_scene_sid:   u32,
	cache_by_lid:      map[Local_ID]_WG_Cache_Slice,
	cache_schemas:     [TypeKey]bool,

	// Lock-free telemetry read by Shield HUD pill
	tele_mu:           sync.Mutex,
	tele:              WG_Snapshot_Telemetry,
}

// -----------------------------------------------------------------------------
// Dirty Bitmask Primitives (~2 ns per edit, zero allocations)
// -----------------------------------------------------------------------------

wg_mark_transform_dirty :: #force_inline proc "contextless" (h: Handle) {
	if h.generation == 0 do return
	idx := h.index
	word := idx >> 6
	if word < WG_INLINE_MASK_WORDS {
		bit := u64(1) << (idx & 63)
		intrinsics.atomic_or_explicit(&_wg_snap.dirty_words[word], bit, .Relaxed)
	} else {
		intrinsics.atomic_store_explicit(&_wg_snap.all_dirty, 1, .Release)
	}
	intrinsics.atomic_add_explicit(&_wg_snap.dirty_gen, 1, .Relaxed)
}

wg_mark_scene_all_dirty :: #force_inline proc "contextless" () {
	intrinsics.atomic_store_explicit(&_wg_snap.all_dirty, 1, .Release)
	intrinsics.atomic_add_explicit(&_wg_snap.dirty_gen, 1, .Relaxed)
}

wg_dirty_generation :: #force_inline proc "contextless" () -> u64 {
	return intrinsics.atomic_load_explicit(&_wg_snap.dirty_gen, .Acquire)
}

wg_dirty_bit_count :: proc "contextless" () -> int {
	if intrinsics.atomic_load_explicit(&_wg_snap.all_dirty, .Acquire) != 0 {
		return -1
	}
	total := 0
	for i in 0 ..< WG_INLINE_MASK_WORDS {
		w := intrinsics.atomic_load_explicit(&_wg_snap.dirty_words[i], .Relaxed)
		if w != 0 {
			total += int(intrinsics.count_ones(w))
		}
	}
	return total
}

wg_snapshot_telemetry :: proc() -> WG_Snapshot_Telemetry {
	sync.mutex_lock(&_wg_snap.tele_mu)
	t := _wg_snap.tele
	sync.mutex_unlock(&_wg_snap.tele_mu)
	t.inflight = intrinsics.atomic_load_explicit(&_wg_snap.inflight, .Acquire) != 0
	return t
}

wg_snapshot_is_inflight :: #force_inline proc "contextless" () -> bool {
	return intrinsics.atomic_load_explicit(&_wg_snap.inflight, .Acquire) != 0
}

// -----------------------------------------------------------------------------
// Schema Reflection, POD Classification & Structural Build Fingerprint
// -----------------------------------------------------------------------------

@(private = "file")
_fnv1a64_step :: #force_inline proc "contextless" (h: u64, data: []u8) -> u64 {
	out := h
	for b in data {
		out ~= u64(b)
		out *= 1099511628211
	}
	return out
}

@(private = "file")
_fnv1a64_u64 :: #force_inline proc "contextless" (h: u64, v: u64) -> u64 {
	b: [8]u8
	endian.put_u64(b[:], .Little, v)
	return _fnv1a64_step(h, b[:])
}

@(private = "file")
_field_has_json_skip :: proc(tag: string) -> bool {
	if tag == "" do return false
	s := reflect.Struct_Tag(tag)
	if jv, ok := reflect.struct_tag_lookup(s, "json"); ok {
		return jv == "-" || strings.has_prefix(jv, "-,")
	}
	return false
}

@(private = "file")
_wg_type_is_flat_pod :: proc(ti: ^runtime.Type_Info, is_top_comp := false, depth := 0) -> bool {
	if ti == nil || depth > WG_SNAPSHOT_MAX_DEPTH do return false
	tid := ti.id
	if tid == typeid_of(Ref) ||
	   tid == typeid_of(Ref_Local) ||
	   tid == typeid_of(Owned) ||
	   tid == typeid_of(Handle) ||
	   tid == typeid_of(Transform_Handle) ||
	   tid == typeid_of(Gameplay_Tag) {
		return false
	}
	if tid == typeid_of(PPtr) || tid == typeid_of(Asset_GUID) || tid == typeid_of(uuid.Identifier) {
		return true
	}

	base := runtime.type_info_base(ti)
	if base == nil do return false

	#partial switch info in base.variant {
	case runtime.Type_Info_Boolean,
	     runtime.Type_Info_Integer,
	     runtime.Type_Info_Rune,
	     runtime.Type_Info_Float,
	     runtime.Type_Info_Complex,
	     runtime.Type_Info_Quaternion,
	     runtime.Type_Info_Enum,
	     runtime.Type_Info_Bit_Set,
	     runtime.Type_Info_Matrix,
	     runtime.Type_Info_Simd_Vector:
		return true

	case runtime.Type_Info_Array:
		return _wg_type_is_flat_pod(info.elem, false, depth + 1)

	case runtime.Type_Info_Enumerated_Array:
		return _wg_type_is_flat_pod(info.elem, false, depth + 1)

	case runtime.Type_Info_Struct:
		if .raw_union in info.flags do return false
		count := int(info.field_count)
		for i in 0 ..< count {
			off := info.offsets[i]
			if is_top_comp && off < size_of(CompData) {
				continue
			}
			// If a component carries ANY json:"-" transient runtime field (GPU handles,
			// caches, pointers), use reflected binary serialization instead of raw memcpy
			// so transient pointers are NEVER copied into the snapshot!
			if _field_has_json_skip(info.tags[i]) {
				return false
			}
			if !_wg_type_is_flat_pod(info.types[i], false, depth + 1) {
				return false
			}
		}
		return true

	case:
		return false
	}
}

@(private = "file")
_wg_hash_type_layout :: proc(h: u64, ti: ^runtime.Type_Info, is_top_comp := false, depth := 0) -> u64 {
	if ti == nil || depth > WG_SNAPSHOT_MAX_DEPTH do return h
	out := _fnv1a64_u64(h, u64(ti.size))
	out = _fnv1a64_u64(out, u64(ti.align))

	base := runtime.type_info_base(ti)
	if base == nil do return out

	#partial switch info in base.variant {
	case runtime.Type_Info_Boolean:    return _fnv1a64_u64(out, 1)
	case runtime.Type_Info_Integer:    return _fnv1a64_u64(out, info.signed ? 2 : 3)
	case runtime.Type_Info_Float:      return _fnv1a64_u64(out, 4)
	case runtime.Type_Info_Rune:       return _fnv1a64_u64(out, 5)
	case runtime.Type_Info_String:     return _fnv1a64_u64(out, info.is_cstring ? 6 : 7)
	case runtime.Type_Info_Enum:       return _fnv1a64_u64(out, 8)
	case runtime.Type_Info_Bit_Set:    return _fnv1a64_u64(out, 9)
	case runtime.Type_Info_Quaternion: return _fnv1a64_u64(out, 10)
	case runtime.Type_Info_Matrix:     return _fnv1a64_u64(out, 11)
	case runtime.Type_Info_Array:
		out = _fnv1a64_u64(out, 12)
		out = _fnv1a64_u64(out, u64(info.count))
		return _wg_hash_type_layout(out, info.elem, false, depth + 1)
	case runtime.Type_Info_Enumerated_Array:
		out = _fnv1a64_u64(out, 13)
		out = _fnv1a64_u64(out, u64(info.count))
		return _wg_hash_type_layout(out, info.elem, false, depth + 1)
	case runtime.Type_Info_Slice:
		out = _fnv1a64_u64(out, 14)
		return _wg_hash_type_layout(out, info.elem, false, depth + 1)
	case runtime.Type_Info_Dynamic_Array:
		out = _fnv1a64_u64(out, 15)
		return _wg_hash_type_layout(out, info.elem, false, depth + 1)
	case runtime.Type_Info_Union:
		out = _fnv1a64_u64(out, 16)
		out = _fnv1a64_u64(out, u64(len(info.variants)))
		for v in info.variants {
			out = _wg_hash_type_layout(out, v, false, depth + 1)
		}
		return out
	case runtime.Type_Info_Struct:
		out = _fnv1a64_u64(out, 17)
		count := int(info.field_count)
		for i in 0 ..< count {
			off := info.offsets[i]
			if is_top_comp && off < size_of(CompData) do continue
			if _field_has_json_skip(info.tags[i]) do continue
			out = _fnv1a64_step(out, transmute([]u8)info.names[i])
			out = _fnv1a64_u64(out, u64(off))
			out = _wg_hash_type_layout(out, info.types[i], false, depth + 1)
		}
		return out
	case:
		return _fnv1a64_u64(out, 99)
	}
}

@(private = "file")
_wg_ensure_schemas :: proc() {
	if intrinsics.atomic_load_explicit(&_wg_snap.schemas_ready, .Acquire) {
		return
	}
	sync.mutex_lock(&_wg_snap.init_mu)
	defer sync.mutex_unlock(&_wg_snap.init_mu)
	if _wg_snap.schemas_ready do return

	fp: u64 = 14695981039346656037
	fp = _fnv1a64_u64(fp, u64(size_of(uintptr)))
	fp = _fnv1a64_u64(fp, u64(size_of(Transform)))
	fp = _fnv1a64_u64(fp, u64(size_of(CompData)))
	fp = _fnv1a64_u64(fp, u64(WG_SNAPSHOT_VERSION))

	for k in TypeKey {
		if k == INVALID_TYPE_KEY do continue
		tid := get_typeid_by_type_key(k)
		if tid == nil do continue
		ti := type_info_of(tid)
		if ti == nil || ti.size < size_of(CompData) do continue
		guid := Asset_GUID(get_guid_by_type_key(k))
		if asset_guid_is_empty(guid) do continue

		lh := _wg_hash_type_layout(14695981039346656037, ti, true, 0)
		is_pod := _wg_type_is_flat_pod(ti, true, 0)
		_wg_snap.schemas[k] = _WG_Schema_Entry{
			computed    = true,
			valid       = true,
			is_pod      = is_pod,
			key         = k,
			tid         = tid,
			guid        = guid,
			struct_size = u32(ti.size),
			layout_hash = lh,
		}

		raw_g := ([16]u8)(guid)
		fp = _fnv1a64_step(fp, raw_g[:])
		fp = _fnv1a64_u64(fp, u64(ti.size))
		fp = _fnv1a64_u64(fp, lh)
	}

	_wg_snap.build_fingerprint = fp
	intrinsics.atomic_store_explicit(&_wg_snap.schemas_ready, true, .Release)
}

wg_snapshot_build_fingerprint :: proc() -> u64 {
	_wg_ensure_schemas()
	return _wg_snap.build_fingerprint
}

// -----------------------------------------------------------------------------
// Zero-JSON Raw Binary Writer / Reader (Arena-Backed)
// -----------------------------------------------------------------------------

@(private = "file")
_WG_Buf :: struct {
	data: [dynamic]u8,
}

@(private = "file")
_wg_put_u8 :: #force_inline proc(b: ^_WG_Buf, v: u8) {
	append(&b.data, v)
}

@(private = "file")
_wg_put_u16 :: #force_inline proc(b: ^_WG_Buf, v: u16) {
	t: [2]u8
	endian.put_u16(t[:], .Little, v)
	append(&b.data, ..t[:])
}

@(private = "file")
_wg_put_u32 :: #force_inline proc(b: ^_WG_Buf, v: u32) {
	t: [4]u8
	endian.put_u32(t[:], .Little, v)
	append(&b.data, ..t[:])
}

@(private = "file")
_wg_put_i32 :: #force_inline proc(b: ^_WG_Buf, v: i32) {
	t: [4]u8
	endian.put_i32(t[:], .Little, v)
	append(&b.data, ..t[:])
}

@(private = "file")
_wg_put_u64 :: #force_inline proc(b: ^_WG_Buf, v: u64) {
	t: [8]u8
	endian.put_u64(t[:], .Little, v)
	append(&b.data, ..t[:])
}

@(private = "file")
_wg_put_i64 :: #force_inline proc(b: ^_WG_Buf, v: i64) {
	t: [8]u8
	endian.put_i64(t[:], .Little, v)
	append(&b.data, ..t[:])
}

@(private = "file")
_wg_put_f32 :: #force_inline proc(b: ^_WG_Buf, v: f32) {
	t: [4]u8
	clean := (math.is_nan(v) || math.is_inf(v)) ? f32(0) : v
	endian.put_f32(t[:], .Little, clean)
	append(&b.data, ..t[:])
}

@(private = "file")
_wg_put_bytes :: #force_inline proc(b: ^_WG_Buf, raw: []u8) {
	if len(raw) > 0 {
		append(&b.data, ..raw)
	}
}

@(private = "file")
_wg_put_str :: proc(b: ^_WG_Buf, s: string) {
	_wg_put_u32(b, u32(len(s)))
	if len(s) > 0 {
		append(&b.data, ..transmute([]u8)s)
	}
}

@(private = "file")
_WG_Reader :: struct {
	data: []u8,
	pos:  int,
	err:  bool,
}

@(private = "file")
_wg_get_u8 :: #force_inline proc(r: ^_WG_Reader) -> u8 {
	if r.err || r.pos + 1 > len(r.data) {
		r.err = true
		return 0
	}
	v := r.data[r.pos]
	r.pos += 1
	return v
}

@(private = "file")
_wg_get_u16 :: #force_inline proc(r: ^_WG_Reader) -> u16 {
	if r.err || r.pos + 2 > len(r.data) {
		r.err = true
		return 0
	}
	v, ok := endian.get_u16(r.data[r.pos:r.pos + 2], .Little)
	if !ok do r.err = true
	r.pos += 2
	return v
}

@(private = "file")
_wg_get_u32 :: #force_inline proc(r: ^_WG_Reader) -> u32 {
	if r.err || r.pos + 4 > len(r.data) {
		r.err = true
		return 0
	}
	v, ok := endian.get_u32(r.data[r.pos:r.pos + 4], .Little)
	if !ok do r.err = true
	r.pos += 4
	return v
}

@(private = "file")
_wg_get_i32 :: #force_inline proc(r: ^_WG_Reader) -> i32 {
	if r.err || r.pos + 4 > len(r.data) {
		r.err = true
		return 0
	}
	v, ok := endian.get_i32(r.data[r.pos:r.pos + 4], .Little)
	if !ok do r.err = true
	r.pos += 4
	return v
}

@(private = "file")
_wg_get_u64 :: #force_inline proc(r: ^_WG_Reader) -> u64 {
	if r.err || r.pos + 8 > len(r.data) {
		r.err = true
		return 0
	}
	v, ok := endian.get_u64(r.data[r.pos:r.pos + 8], .Little)
	if !ok do r.err = true
	r.pos += 8
	return v
}

@(private = "file")
_wg_get_i64 :: #force_inline proc(r: ^_WG_Reader) -> i64 {
	if r.err || r.pos + 8 > len(r.data) {
		r.err = true
		return 0
	}
	v, ok := endian.get_i64(r.data[r.pos:r.pos + 8], .Little)
	if !ok do r.err = true
	r.pos += 8
	return v
}

@(private = "file")
_wg_get_f32 :: #force_inline proc(r: ^_WG_Reader) -> f32 {
	if r.err || r.pos + 4 > len(r.data) {
		r.err = true
		return 0
	}
	v, ok := endian.get_f32(r.data[r.pos:r.pos + 4], .Little)
	if !ok do r.err = true
	r.pos += 4
	return (math.is_nan(v) || math.is_inf(v)) ? f32(0) : v
}

@(private = "file")
_wg_get_slice :: #force_inline proc(r: ^_WG_Reader, n: int) -> []u8 {
	if r.err || n < 0 || r.pos + n > len(r.data) {
		r.err = true
		return nil
	}
	s := r.data[r.pos:r.pos + n]
	r.pos += n
	return s
}

@(private = "file")
_wg_get_str_view :: proc(r: ^_WG_Reader) -> string {
	n := int(_wg_get_u32(r))
	if r.err || n > WG_SNAPSHOT_MAX_ITEMS {
		r.err = true
		return ""
	}
	raw := _wg_get_slice(r, n)
	if r.err || n == 0 do return ""
	return string(raw)
}

// Zero-JSON binary reflection encoder for non-POD components (handles Strings,
// Slices, Dynamic Arrays, Unions, Refs, Gameplay_Tags, and skips json:"-").
@(private = "file")
_wg_write_value_binary :: proc(b: ^_WG_Buf, ptr: rawptr, ti: ^runtime.Type_Info, is_top_comp := false, depth := 0) {
	if ptr == nil || ti == nil || depth > WG_SNAPSHOT_MAX_DEPTH do return
	tid := ti.id

	if tid == typeid_of(Ref) {
		ref := cast(^Ref)ptr
		_wg_put_i64(b, i64(ref.pptr.local_id))
		g := ([16]u8)(ref.pptr.guid)
		_wg_put_bytes(b, g[:])
		return
	}
	if tid == typeid_of(Ref_Local) || tid == typeid_of(Owned) {
		rl := cast(^Ref_Local)ptr
		_wg_put_i64(b, i64(rl.local_id))
		return
	}
	if tid == typeid_of(PPtr) {
		p := cast(^PPtr)ptr
		_wg_put_i64(b, i64(p.local_id))
		g := ([16]u8)(p.guid)
		_wg_put_bytes(b, g[:])
		return
	}
	if tid == typeid_of(Asset_GUID) || tid == typeid_of(uuid.Identifier) {
		raw := ([^]u8)(ptr)[:16]
		_wg_put_bytes(b, raw)
		return
	}
	if tid == typeid_of(Gameplay_Tag) {
		gt := cast(^Gameplay_Tag)ptr
		_wg_put_str(b, gameplay_tag_name(gt^))
		return
	}
	if tid == typeid_of(Handle) || tid == typeid_of(Transform_Handle) {
		return
	}

	base := runtime.type_info_base(ti)
	if base == nil do return

	#partial switch info in base.variant {
	case runtime.Type_Info_Boolean,
	     runtime.Type_Info_Integer,
	     runtime.Type_Info_Rune,
	     runtime.Type_Info_Float,
	     runtime.Type_Info_Complex,
	     runtime.Type_Info_Quaternion,
	     runtime.Type_Info_Enum,
	     runtime.Type_Info_Bit_Set,
	     runtime.Type_Info_Matrix,
	     runtime.Type_Info_Simd_Vector:
		_wg_put_bytes(b, ([^]u8)(ptr)[:ti.size])

	case runtime.Type_Info_String:
		if info.is_cstring {
			cs := (cast(^cstring)ptr)^
			s := cs != nil ? string(cs) : ""
			_wg_put_str(b, s)
		} else {
			s := (cast(^string)ptr)^
			_wg_put_str(b, s)
		}

	case runtime.Type_Info_Array:
		if _wg_type_is_flat_pod(info.elem, false, depth + 1) {
			_wg_put_bytes(b, ([^]u8)(ptr)[:ti.size])
		} else {
			for i in 0 ..< info.count {
				ep := rawptr(uintptr(ptr) + uintptr(i * info.elem_size))
				_wg_write_value_binary(b, ep, info.elem, false, depth + 1)
			}
		}

	case runtime.Type_Info_Enumerated_Array:
		if _wg_type_is_flat_pod(info.elem, false, depth + 1) {
			_wg_put_bytes(b, ([^]u8)(ptr)[:ti.size])
		} else {
			for i in 0 ..< info.count {
				ep := rawptr(uintptr(ptr) + uintptr(i * info.elem_size))
				_wg_write_value_binary(b, ep, info.elem, false, depth + 1)
			}
		}

	case runtime.Type_Info_Slice:
		raw_s := cast(^runtime.Raw_Slice)ptr
		n := raw_s.data != nil ? max(raw_s.len, 0) : 0
		_wg_put_u32(b, u32(n))
		if n > 0 {
			if _wg_type_is_flat_pod(info.elem, false, depth + 1) {
				_wg_put_bytes(b, ([^]u8)(raw_s.data)[:n * info.elem_size])
			} else {
				for i in 0 ..< n {
					ep := rawptr(uintptr(raw_s.data) + uintptr(i * info.elem_size))
					_wg_write_value_binary(b, ep, info.elem, false, depth + 1)
				}
			}
		}

	case runtime.Type_Info_Dynamic_Array:
		raw_d := cast(^runtime.Raw_Dynamic_Array)ptr
		n := raw_d.data != nil ? max(raw_d.len, 0) : 0
		_wg_put_u32(b, u32(n))
		if n > 0 {
			if _wg_type_is_flat_pod(info.elem, false, depth + 1) {
				_wg_put_bytes(b, ([^]u8)(raw_d.data)[:n * info.elem_size])
			} else {
				for i in 0 ..< n {
					ep := rawptr(uintptr(raw_d.data) + uintptr(i * info.elem_size))
					_wg_write_value_binary(b, ep, info.elem, false, depth + 1)
				}
			}
		}

	case runtime.Type_Info_Union:
		tag_ptr := rawptr(uintptr(ptr) + info.tag_offset)
		tag: i64
		switch info.tag_type.size {
		case 1: tag = i64((cast(^u8)tag_ptr)^)
		case 2: tag = i64((cast(^u16)tag_ptr)^)
		case 4: tag = i64((cast(^u32)tag_ptr)^)
		case 8: tag = i64((cast(^u64)tag_ptr)^)
		}
		idx := tag if info.no_nil else tag - 1
		if idx < 0 || int(idx) >= len(info.variants) {
			_wg_put_i32(b, -1)
		} else {
			_wg_put_i32(b, i32(idx))
			_wg_write_value_binary(b, ptr, info.variants[idx], false, depth + 1)
		}

	case runtime.Type_Info_Struct:
		if .raw_union in info.flags do return
		count := int(info.field_count)
		for i in 0 ..< count {
			off := info.offsets[i]
			if is_top_comp && off < size_of(CompData) do continue
			if _field_has_json_skip(info.tags[i]) do continue
			fp := rawptr(uintptr(ptr) + off)
			_wg_write_value_binary(b, fp, info.types[i], false, depth + 1)
		}
	}
}

@(private = "file")
_wg_read_value_binary :: proc(r: ^_WG_Reader, ptr: rawptr, ti: ^runtime.Type_Info, is_top_comp := false, depth := 0) {
	if r.err || ptr == nil || ti == nil || depth > WG_SNAPSHOT_MAX_DEPTH do return
	tid := ti.id

	if tid == typeid_of(Ref) {
		ref := cast(^Ref)ptr
		lid := Local_ID(_wg_get_i64(r))
		gb := _wg_get_slice(r, 16)
		if r.err do return
		g: [16]u8
		copy(g[:], gb)
		ref.pptr = PPtr{local_id = lid, guid = Asset_GUID(g)}
		ref.handle = {}
		return
	}
	if tid == typeid_of(Ref_Local) || tid == typeid_of(Owned) {
		rl := cast(^Ref_Local)ptr
		rl.local_id = Local_ID(_wg_get_i64(r))
		rl.handle = {}
		return
	}
	if tid == typeid_of(PPtr) {
		p := cast(^PPtr)ptr
		lid := Local_ID(_wg_get_i64(r))
		gb := _wg_get_slice(r, 16)
		if r.err do return
		g: [16]u8
		copy(g[:], gb)
		p.local_id = lid
		p.guid = Asset_GUID(g)
		return
	}
	if tid == typeid_of(Asset_GUID) || tid == typeid_of(uuid.Identifier) {
		gb := _wg_get_slice(r, 16)
		if r.err do return
		mem.copy(ptr, raw_data(gb), 16)
		return
	}
	if tid == typeid_of(Gameplay_Tag) {
		name := _wg_get_str_view(r)
		if r.err do return
		(cast(^Gameplay_Tag)ptr)^ = name != "" ? gameplay_tag_make(name) : {}
		return
	}
	if tid == typeid_of(Handle) || tid == typeid_of(Transform_Handle) {
		return
	}

	base := runtime.type_info_base(ti)
	if base == nil do return

	#partial switch info in base.variant {
	case runtime.Type_Info_Boolean,
	     runtime.Type_Info_Integer,
	     runtime.Type_Info_Rune,
	     runtime.Type_Info_Float,
	     runtime.Type_Info_Complex,
	     runtime.Type_Info_Quaternion,
	     runtime.Type_Info_Enum,
	     runtime.Type_Info_Bit_Set,
	     runtime.Type_Info_Matrix,
	     runtime.Type_Info_Simd_Vector:
		raw := _wg_get_slice(r, ti.size)
		if r.err do return
		mem.copy(ptr, raw_data(raw), ti.size)

	case runtime.Type_Info_String:
		s := _wg_get_str_view(r)
		if r.err do return
		if info.is_cstring {
			(cast(^cstring)ptr)^ = s != "" ? strings.clone_to_cstring(s) : nil
		} else {
			(cast(^string)ptr)^ = s != "" ? strings.clone(s) : ""
		}

	case runtime.Type_Info_Array:
		if _wg_type_is_flat_pod(info.elem, false, depth + 1) {
			raw := _wg_get_slice(r, ti.size)
			if r.err do return
			mem.copy(ptr, raw_data(raw), ti.size)
		} else {
			for i in 0 ..< info.count {
				ep := rawptr(uintptr(ptr) + uintptr(i * info.elem_size))
				_wg_read_value_binary(r, ep, info.elem, false, depth + 1)
				if r.err do return
			}
		}

	case runtime.Type_Info_Enumerated_Array:
		if _wg_type_is_flat_pod(info.elem, false, depth + 1) {
			raw := _wg_get_slice(r, ti.size)
			if r.err do return
			mem.copy(ptr, raw_data(raw), ti.size)
		} else {
			for i in 0 ..< info.count {
				ep := rawptr(uintptr(ptr) + uintptr(i * info.elem_size))
				_wg_read_value_binary(r, ep, info.elem, false, depth + 1)
				if r.err do return
			}
		}

	case runtime.Type_Info_Slice:
		n := int(_wg_get_u32(r))
		rem := len(r.data) - r.pos
		if r.err || n < 0 || n > WG_SNAPSHOT_MAX_ITEMS || n > rem {
			r.err = true
			return
		}
		raw_s := cast(^runtime.Raw_Slice)ptr
		if n == 0 {
			raw_s.data = nil
			raw_s.len  = 0
			return
		}
		elem_pod := _wg_type_is_flat_pod(info.elem, false, depth + 1)
		if info.elem_size <= 0 || (elem_pod && n > rem / info.elem_size) {
			r.err = true
			return
		}
		total_sz := n * info.elem_size
		buf, aerr := mem.alloc(total_sz, max(info.elem.align, 1))
		if aerr != nil || buf == nil {
			r.err = true
			return
		}
		mem.zero(buf, total_sz)
		raw_s.data = buf
		raw_s.len  = n
		if elem_pod {
			src := _wg_get_slice(r, total_sz)
			if r.err do return
			mem.copy(buf, raw_data(src), total_sz)
		} else {
			for i in 0 ..< n {
				ep := rawptr(uintptr(buf) + uintptr(i * info.elem_size))
				_wg_read_value_binary(r, ep, info.elem, false, depth + 1)
				if r.err do return
			}
		}

	case runtime.Type_Info_Dynamic_Array:
		n := int(_wg_get_u32(r))
		rem := len(r.data) - r.pos
		if r.err || n < 0 || n > WG_SNAPSHOT_MAX_ITEMS || n > rem {
			r.err = true
			return
		}
		raw_d := cast(^runtime.Raw_Dynamic_Array)ptr
		if raw_d.allocator.procedure == nil {
			raw_d.allocator = context.allocator
		}
		if n == 0 {
			raw_d.len = 0
			return
		}
		elem_pod := _wg_type_is_flat_pod(info.elem, false, depth + 1)
		if info.elem_size <= 0 || (elem_pod && n > rem / info.elem_size) {
			r.err = true
			return
		}
		total_sz := n * info.elem_size
		if raw_d.cap < n {
			if raw_d.data != nil {
				mem.free(raw_d.data, raw_d.allocator)
			}
			buf, aerr := mem.alloc(total_sz, max(info.elem.align, 1), raw_d.allocator)
			if aerr != nil || buf == nil {
				r.err = true
				return
			}
			raw_d.data = buf
			raw_d.cap  = n
		}
		mem.zero(raw_d.data, total_sz)
		raw_d.len = n
		if elem_pod {
			src := _wg_get_slice(r, total_sz)
			if r.err do return
			mem.copy(raw_d.data, raw_data(src), total_sz)
		} else {
			for i in 0 ..< n {
				ep := rawptr(uintptr(raw_d.data) + uintptr(i * info.elem_size))
				_wg_read_value_binary(r, ep, info.elem, false, depth + 1)
				if r.err do return
			}
		}

	case runtime.Type_Info_Union:
		idx := _wg_get_i32(r)
		if r.err do return
		tag_ptr := rawptr(uintptr(ptr) + info.tag_offset)
		if idx < 0 || int(idx) >= len(info.variants) {
			mem.zero(ptr, ti.size)
			return
		}
		tag_val := i64(idx) if info.no_nil else i64(idx + 1)
		switch info.tag_type.size {
		case 1: (cast(^u8)tag_ptr)^  = u8(tag_val)
		case 2: (cast(^u16)tag_ptr)^ = u16(tag_val)
		case 4: (cast(^u32)tag_ptr)^ = u32(tag_val)
		case 8: (cast(^u64)tag_ptr)^ = u64(tag_val)
		}
		_wg_read_value_binary(r, ptr, info.variants[idx], false, depth + 1)

	case runtime.Type_Info_Struct:
		if .raw_union in info.flags do return
		count := int(info.field_count)
		for i in 0 ..< count {
			off := info.offsets[i]
			if is_top_comp && off < size_of(CompData) do continue
			if _field_has_json_skip(info.tags[i]) do continue
			fp := rawptr(uintptr(ptr) + off)
			_wg_read_value_binary(r, fp, info.types[i], false, depth + 1)
			if r.err do return
		}
	}
}

// -----------------------------------------------------------------------------
// Main-Thread Dirty Staging (Virtual Arena, Microsecond-Scale, Zero JSON)
// -----------------------------------------------------------------------------

@(private = "file")
_wg_collect_tree_dfs :: proc(
	w:           ^World,
	h:           Handle,
	out_handles: ^[dynamic]Handle,
	out_lids:    ^[dynamic]Local_ID,
	depth        := 0,
) {
	if depth > 256 || !pool_valid(&w.transforms, h) do return
	t := pool_get(&w.transforms, h)
	if t == nil || t.destroy do return
	append(out_handles, h)
	append(out_lids, t.local_id)
	for child in t.children {
		_wg_collect_tree_dfs(w, child.handle, out_handles, out_lids, depth + 1)
	}
}

@(private = "file")
_wg_stage_scene_dirty :: proc(
	s:            ^Scene,
	stage:        ^_WG_Stage_Slot,
	force_full:   bool,
	target_vault: Wolf_Guard_Vault_Handle,
	out_bytes:    ^[]u8 = nil,
	out_alloc:    runtime.Allocator = {},
) -> bool {
	if s == nil do return false
	w := s.world != nil ? s.world : ctx_world()
	if w == nil || !pool_valid(&w.transforms, s.root.handle) do return false

	_wg_ensure_schemas()
	t0 := time.tick_now()

	if !stage.arena_ready {
		if err := virtual.arena_init_growing(&stage.arena, 2 * mem.Megabyte); err != nil {
			return false
		}
		stage.arena_ready = true
	} else {
		virtual.arena_free_all(&stage.arena)
	}

	a := virtual.arena_allocator(&stage.arena)
	stage.scene_session_id = s.session_id
	stage.scene_kind       = s.scene_kind
	stage.target_vault     = target_vault
	stage.out_bytes_ptr    = out_bytes
	stage.out_alloc        = out_alloc
	stage.used_schemas     = {}

	scene_switched := s.session_id != _wg_snap.last_scene_sid
	global_all_dirty := intrinsics.atomic_exchange_explicit(&_wg_snap.all_dirty, 0, .Acq_Rel) != 0
	do_full := force_full || scene_switched || global_all_dirty
	stage.full_reset = do_full

	// Consume dirty words atomically
	local_mask: [WG_INLINE_MASK_WORDS]u64
	if !do_full {
		for i in 0 ..< WG_INLINE_MASK_WORDS {
			local_mask[i] = intrinsics.atomic_exchange_explicit(&_wg_snap.dirty_words[i], 0, .Acq_Rel)
		}
	} else {
		for i in 0 ..< WG_INLINE_MASK_WORDS {
			intrinsics.atomic_store_explicit(&_wg_snap.dirty_words[i], 0, .Relaxed)
		}
		_wg_snap.last_scene_sid = s.session_id
	}

	handles := make([dynamic]Handle, 0, max(w.transforms.count, 32), a)
	lids    := make([dynamic]Local_ID, 0, max(w.transforms.count, 32), a)
	_wg_collect_tree_dfs(w, s.root.handle, &handles, &lids)
	if len(handles) == 0 do return false

	root_t := pool_get(&w.transforms, s.root.handle)
	stage.root_lid = root_t != nil ? root_t.local_id : 0
	stage.ordered_lids = lids[:]

	dirty_list := make([dynamic]_WG_Staged_Entity, 0, do_full ? len(handles) : 32, a)
	scratch := _WG_Buf{data = make([dynamic]u8, 0, 512, a)}

	for h in handles {
		t := pool_get(&w.transforms, h)
		if t == nil do continue

		slot := int(h.index)
		is_dirty := do_full
		if !is_dirty {
			if slot >= WG_INLINE_MASK_WORDS * 64 {
				is_dirty = true
			} else {
				dirty_bit := ((local_mask[slot >> 6] >> u64(slot & 63)) & 1) != 0
				if dirty_bit ||
				   _wg_snap.last_lid[slot] != t.local_id ||
				   _wg_snap.last_world_ver[slot] != t._world_ver ||
				   _wg_snap.last_comp_count[slot] != u32(len(t.components)) ||
				   _wg_snap.last_pos[slot] != t.position ||
				   _wg_snap.last_rot[slot] != t.rotation ||
				   _wg_snap.last_scl[slot] != t.scale {
					is_dirty = true
				}
			}
		}
		if !is_dirty do continue

		if slot < WG_INLINE_MASK_WORDS * 64 {
			_wg_snap.last_lid[slot]        = t.local_id
			_wg_snap.last_world_ver[slot]  = t._world_ver
			_wg_snap.last_comp_count[slot] = u32(len(t.components))
			_wg_snap.last_pos[slot]        = t.position
			_wg_snap.last_rot[slot]        = t.rotation
			_wg_snap.last_scl[slot]        = t.scale
		}

		parent_lid: Local_ID = 0
		if pool_valid(&w.transforms, t.parent.handle) {
			if pt := pool_get(&w.transforms, t.parent.handle); pt != nil {
				parent_lid = pt.local_id
			}
		}

		tflags: u8 = 0
		if t.is_active                 do tflags |= 1 << 0
		if t.nested_owned              do tflags |= 1 << 1
		if t._has_custom_time_scale    do tflags |= 1 << 2
		if t._ignore_global_time_scale do tflags |= 1 << 3

		name_copy := t.name != "" ? strings.clone(t.name, a) : ""

		staged_comps := make([dynamic]_WG_Staged_Comp, 0, len(t.components), a)
		for owned in t.components {
			key := owned.handle.type_key
			if key == INVALID_TYPE_KEY || !_type_key_valid(key) do continue
			sch := &_wg_snap.schemas[key]
			if !sch.valid do continue
			raw_ptr := world_pool_get(w, owned.handle)
			if raw_ptr == nil do continue

			base := cast(^CompData)raw_ptr
			comp_lid := base.local_id != 0 ? base.local_id : owned.local_id
			stage.used_schemas[key] = true

			payload: []u8 = nil
			if sch.is_pod {
				pod_sz := int(sch.struct_size) - size_of(CompData)
				if pod_sz > 0 {
					payload = make([]u8, pod_sz, a)
					mem.copy(raw_data(payload), rawptr(uintptr(raw_ptr) + size_of(CompData)), pod_sz)
				}
			} else {
				clear(&scratch.data)
				_wg_write_value_binary(&scratch, raw_ptr, type_info_of(sch.tid), true, 0)
				if len(scratch.data) > 0 {
					payload = make([]u8, len(scratch.data), a)
					copy(payload, scratch.data[:])
				}
			}

			append(&staged_comps, _WG_Staged_Comp{
				key      = key,
				local_id = comp_lid,
				enabled  = base.enabled,
				is_pod   = sch.is_pod,
				payload  = payload,
			})
		}

		append(&dirty_list, _WG_Staged_Entity{
			local_id          = t.local_id,
			parent_lid        = parent_lid,
			position          = t.position,
			rotation          = t.rotation,
			scale             = t.scale,
			render_layer      = t.render_layer,
			custom_time_scale = t._custom_time_scale,
			flags             = tflags,
			name              = name_copy,
			comps             = staged_comps[:],
		})
	}

	stage.dirty_entities = dirty_list[:]
	stage.stage_us = time.duration_microseconds(time.tick_since(t0))
	return true
}

// -----------------------------------------------------------------------------
// Multi-Core Background Assembly & Double-Buffered Kernel Vault Commit
// -----------------------------------------------------------------------------

@(private = "file")
_wg_encode_single_entity_record :: proc(e: ^_WG_Staged_Entity, buf: ^_WG_Buf) {
	_wg_put_i64(buf, i64(e.local_id))
	_wg_put_i64(buf, i64(e.parent_lid))
	_wg_put_f32(buf, e.position.x)
	_wg_put_f32(buf, e.position.y)
	_wg_put_f32(buf, e.position.z)
	_wg_put_f32(buf, e.rotation.x)
	_wg_put_f32(buf, e.rotation.y)
	_wg_put_f32(buf, e.rotation.z)
	_wg_put_f32(buf, e.rotation.w)
	_wg_put_f32(buf, e.scale.x)
	_wg_put_f32(buf, e.scale.y)
	_wg_put_f32(buf, e.scale.z)
	_wg_put_u32(buf, e.render_layer)
	_wg_put_f32(buf, e.custom_time_scale)
	_wg_put_u8(buf, e.flags)
	_wg_put_str(buf, e.name)
	_wg_put_u32(buf, u32(len(e.comps)))
	for c in e.comps {
		// Store stable TypeKey enum value inside cached entity record (remapped via Schema Table on read)
		_wg_put_u16(buf, u16(c.key))
		_wg_put_u8(buf, c.is_pod ? 0 : 1)
		_wg_put_u8(buf, c.enabled ? 1 : 0)
		_wg_put_i64(buf, i64(c.local_id))
		_wg_put_u32(buf, u32(len(c.payload)))
		_wg_put_bytes(buf, c.payload)
	}
}

@(private = "file")
_WG_Par_Encode_Ctx :: struct {
	entities:    []_WG_Staged_Entity,
	out_records: [][]u8,
	alloc:       runtime.Allocator,
}

@(private = "file")
_wg_par_encode_worker :: proc(start_idx, end_idx: int, user_data: rawptr) {
	ctx := (^_WG_Par_Encode_Ctx)(user_data)
	local_buf := _WG_Buf{data = make([dynamic]u8, 0, 512, context.temp_allocator)}
	defer delete(local_buf.data)

	for i in start_idx ..< end_idx {
		clear(&local_buf.data)
		_wg_encode_single_entity_record(&ctx.entities[i], &local_buf)
		// virtual.Arena has an internal mutex on allocation, so concurrent chunk commits are thread-safe.
		dst := make([]u8, len(local_buf.data), ctx.alloc)
		copy(dst, local_buf.data[:])
		ctx.out_records[i] = dst
	}
}

@(private = "file")
_WG_Par_Copy_Ctx :: struct {
	dst_base: [^]u8,
	srcs:     [][]u8,
	offsets:  []int,
}

@(private = "file")
_wg_par_copy_worker :: proc(start_idx, end_idx: int, user_data: rawptr) {
	ctx := (^_WG_Par_Copy_Ctx)(user_data)
	for i in start_idx ..< end_idx {
		src := ctx.srcs[i]
		if len(src) > 0 {
			mem.copy(rawptr(uintptr(ctx.dst_base) + uintptr(ctx.offsets[i])), raw_data(src), len(src))
		}
	}
}

@(private = "file")
_wg_ensure_cache_arena :: proc(idx: int) -> bool {
	if _wg_snap.cache_arena_ready[idx] do return true
	if err := virtual.arena_init_growing(&_wg_snap.cache_arenas[idx], 4 * mem.Megabyte); err != nil {
		return false
	}
	_wg_snap.cache_arena_ready[idx] = true
	return true
}

@(private = "file")
_wg_assemble_from_stage :: proc(stage: ^_WG_Stage_Slot) {
	sync.mutex_lock(&_wg_snap.bg_mu)
	defer sync.mutex_unlock(&_wg_snap.bg_mu)

	t0 := time.tick_now()
	if _wg_snap.cache_by_lid == nil {
		_wg_snap.cache_by_lid = make(map[Local_ID]_WG_Cache_Slice, 128, runtime.default_allocator())
	}
	cur := _wg_snap.cache_cur
	if !_wg_ensure_cache_arena(cur) do return

	if stage.full_reset || stage.scene_session_id != _wg_snap.cache_scene_sid {
		clear(&_wg_snap.cache_by_lid)
		_wg_snap.cache_schemas = {}
		virtual.arena_free_all(&_wg_snap.cache_arenas[cur])
		_wg_snap.cache_scene_sid = stage.scene_session_id
	}

	// Merge schemas referenced by this dirty batch
	for k in TypeKey {
		if stage.used_schemas[k] {
			_wg_snap.cache_schemas[k] = true
		}
	}

	// 1. Encode dirty entities into persistent cache arena (multi-core when >= 32 dirty entities!)
	cache_alloc := virtual.arena_allocator(&_wg_snap.cache_arenas[cur])
	n_dirty := len(stage.dirty_entities)
	if n_dirty > 0 {
		encoded := make([][]u8, n_dirty, context.temp_allocator)
		pctx := _WG_Par_Encode_Ctx{
			entities    = stage.dirty_entities,
			out_records = encoded,
			alloc       = cache_alloc,
		}
		if n_dirty >= 32 {
			core.job_parallel_for(n_dirty, 16, _wg_par_encode_worker, &pctx)
		} else {
			_wg_par_encode_worker(0, n_dirty, &pctx)
		}
		for i in 0 ..< n_dirty {
			_wg_snap.cache_by_lid[stage.dirty_entities[i].local_id] = _WG_Cache_Slice{data = encoded[i]}
		}
	}

	// 2. Collect ordered live entity slices + prefix-sum byte offsets
	n_ent := len(stage.ordered_lids)
	srcs      := make([dynamic][]u8, 0, n_ent, context.temp_allocator)
	live_lids := make([dynamic]Local_ID, 0, n_ent, context.temp_allocator)
	offsets   := make([dynamic]int, 0, n_ent, context.temp_allocator)

	// Build compact schema table (only TypeKeys actually present in cached scene)
	schema_keys := make([dynamic]TypeKey, 0, 32, context.temp_allocator)
	for k in TypeKey {
		if _wg_snap.cache_schemas[k] && _wg_snap.schemas[k].valid {
			append(&schema_keys, k)
		}
	}
	schema_table_bytes := len(schema_keys) * (2 + 16 + 4 + 8 + 1) // type_key(2) + guid(16) + size(4) + layout_hash(8) + is_pod(1) = 31 bytes

	entities_bytes := 0
	for lid in stage.ordered_lids {
		rec, has := _wg_snap.cache_by_lid[lid]
		if !has || len(rec.data) == 0 do continue
		append(&offsets, entities_bytes)
		append(&srcs, rec.data)
		append(&live_lids, lid)
		entities_bytes += len(rec.data)
	}
	live_count := len(srcs)

	payload_len := schema_table_bytes + entities_bytes
	total_len   := WG_SNAPSHOT_HEADER_SIZE + payload_len

	// Compact cache arena automatically if historical edits grew > 16 MB
	if _wg_snap.cache_arenas[cur].total_used > 16 * mem.Megabyte {
		other := 1 - cur
		if _wg_ensure_cache_arena(other) {
			virtual.arena_free_all(&_wg_snap.cache_arenas[other])
			oa := virtual.arena_allocator(&_wg_snap.cache_arenas[other])
			clear(&_wg_snap.cache_by_lid)
			for i in 0 ..< live_count {
				lid := live_lids[i]
				cpy := make([]u8, len(srcs[i]), oa)
				copy(cpy, srcs[i])
				srcs[i] = cpy
				_wg_snap.cache_by_lid[lid] = _WG_Cache_Slice{data = cpy}
			}
			virtual.arena_free_all(&_wg_snap.cache_arenas[cur])
			_wg_snap.cache_cur = other
		}
	}

	// 3. Acquire destination buffer: directly into INACTIVE Kernel RAM Vault slot (zero copy!) or caller slice.
	dst_slice: []u8 = nil
	vault_slot: u32 = 0
	using_vault := false

	if stage.target_vault != nil {
		if total_len <= WOLF_GUARD_VAULT_SCENE_SLOT_CAP {
			if vdst, vslot, vok := wolf_guard_vault_begin_scene_slot(stage.target_vault); vok {
				dst_slice   = vdst[:total_len]
				vault_slot  = vslot
				using_vault = true
			}
		}
	} else if stage.out_bytes_ptr != nil {
		alloc := stage.out_alloc.procedure != nil ? stage.out_alloc : runtime.default_allocator()
		dst_slice = make([]u8, total_len, alloc)
		stage.out_bytes_ptr^ = dst_slice
	}

	if dst_slice == nil || len(dst_slice) < total_len {
		return
	}

	// 4. Write Schema Table right after 48-byte Header
	pos := WG_SNAPSHOT_HEADER_SIZE
	for k in schema_keys {
		sch := &_wg_snap.schemas[k]
		endian.put_u16(dst_slice[pos:pos + 2], .Little, u16(k))
		pos += 2
		raw_g := ([16]u8)(sch.guid)
		copy(dst_slice[pos:pos + 16], raw_g[:])
		pos += 16
		endian.put_u32(dst_slice[pos:pos + 4], .Little, sch.struct_size)
		pos += 4
		endian.put_u64(dst_slice[pos:pos + 8], .Little, sch.layout_hash)
		pos += 8
		dst_slice[pos] = sch.is_pod ? 1 : 0
		pos += 1
	}

	// 5. Parallel multi-core copy of entity chunks directly into destination buffer!
	if live_count > 0 {
		cctx := _WG_Par_Copy_Ctx{
			dst_base = cast([^]u8)(uintptr(raw_data(dst_slice)) + uintptr(pos)),
			srcs     = srcs[:],
			offsets  = offsets[:],
		}
		if live_count >= 128 {
			core.job_parallel_for(live_count, 64, _wg_par_copy_worker, &cctx)
		} else {
			_wg_par_copy_worker(0, live_count, &cctx)
		}
	}

	// 6. Compute IEEE CRC32 over payload [48..total_len) and write fixed 48-byte header
	payload_crc := hash.crc32(dst_slice[WG_SNAPSHOT_HEADER_SIZE:total_len])
	copy(dst_slice[0:8], WG_SNAPSHOT_MAGIC)
	endian.put_u32(dst_slice[8:12],  .Little, WG_SNAPSHOT_VERSION)
	endian.put_u32(dst_slice[12:16], .Little, u32(stage.scene_kind))
	endian.put_u64(dst_slice[16:24], .Little, _wg_snap.build_fingerprint)
	endian.put_u32(dst_slice[24:28], .Little, u32(len(schema_keys)))
	endian.put_u32(dst_slice[28:32], .Little, u32(live_count))
	endian.put_i64(dst_slice[32:40], .Little, i64(stage.root_lid))
	endian.put_u32(dst_slice[40:44], .Little, payload_crc)
	endian.put_u32(dst_slice[44:48], .Little, u32(payload_len))

	// 7. Atomically flip Kernel RAM Vault active slot!
	if using_vault {
		full_crc := hash.crc32(dst_slice[:total_len])
		_ = wolf_guard_vault_commit_scene_slot(stage.target_vault, vault_slot, true, total_len, full_crc)
	}

	enc_us := time.duration_microseconds(time.tick_since(t0))
	sync.mutex_lock(&_wg_snap.tele_mu)
	_wg_snap.tele.last_stage_us     = stage.stage_us
	_wg_snap.tele.last_encode_us    = enc_us
	_wg_snap.tele.last_dirty_count  = u32(n_dirty)
	_wg_snap.tele.last_entity_count = u32(live_count)
	_wg_snap.tele.last_bytes        = u32(total_len)
	_wg_snap.tele.total_snapshots  += 1
	if using_vault {
		_wg_snap.tele.active_vault_slot = vault_slot
	}
	sync.mutex_unlock(&_wg_snap.tele_mu)
}

@(private = "file")
_wg_bg_worker_entry :: proc(user_data: rawptr) {
	defer intrinsics.atomic_store_explicit(&_wg_snap.inflight, 0, .Release)
	jctx := (^_WG_BG_Job_Ctx)(user_data)
	if jctx == nil do return
	stage := &_wg_snap.stages[jctx.slot_idx & 1]
	_wg_assemble_from_stage(stage)
	free_all(context.temp_allocator)
}

// Non-blocking async V4 snapshot: stages ONLY dirty entities into the inactive
// virtual.Arena in microseconds and dispatches multi-core background encoding +
// double-buffered Kernel RAM Vault commit. Never calls `job_wait` on main thread!
wg_snapshot_dispatch_async :: proc(s: ^Scene, vault: Wolf_Guard_Vault_Handle, force_full := false) -> bool {
	if s == nil || vault == nil do return false
	if _, won := intrinsics.atomic_compare_exchange_strong_explicit(&_wg_snap.inflight, 0, 1, .Acq_Rel, .Relaxed); !won {
		sync.mutex_lock(&_wg_snap.tele_mu)
		_wg_snap.tele.dropped_busy += 1
		sync.mutex_unlock(&_wg_snap.tele_mu)
		return false
	}

	idx := _wg_snap.next_stage_idx & 1
	_wg_snap.next_stage_idx = 1 - idx
	stage := &_wg_snap.stages[idx]

	if !_wg_stage_scene_dirty(s, stage, force_full, vault) {
		intrinsics.atomic_store_explicit(&_wg_snap.inflight, 0, .Release)
		return false
	}

	_wg_snap.job_ctx[idx] = _WG_BG_Job_Ctx{slot_idx = idx}
	core.job_dispatch(_wg_bg_worker_entry, &_wg_snap.job_ctx[idx], &_wg_snap.fence, .Background)
	return true
}

// Encodes `s` directly to an owned `HTWG0004` byte slice (used by tests and
// Relaunch SHM handoff where caller needs the encoded bytes immediately).
wg_snapshot_encode_bytes :: proc(s: ^Scene, allocator := context.allocator, force_full := true) -> ([]u8, bool) {
	if s == nil do return nil, false
	wg_snapshot_wait_idle()
	idx := _wg_snap.next_stage_idx & 1
	_wg_snap.next_stage_idx = 1 - idx
	stage := &_wg_snap.stages[idx]

	out_bytes: []u8 = nil
	if !_wg_stage_scene_dirty(s, stage, force_full, nil, &out_bytes, allocator) {
		return nil, false
	}
	_wg_assemble_from_stage(stage)
	return out_bytes, len(out_bytes) >= WG_SNAPSHOT_HEADER_SIZE
}

// Waits for any in-flight background snapshot job (ONLY for clean shutdown / tests!).
wg_snapshot_wait_idle :: proc() {
	core.job_wait(&_wg_snap.fence, assist_bg = true)
	for intrinsics.atomic_load_explicit(&_wg_snap.inflight, .Acquire) != 0 {
		intrinsics.cpu_relax()
	}
}

// Cleanly destroys virtual arenas & entity binary cache (zero leaks on exit / test teardown).
wg_snapshot_shutdown :: proc() {
	wg_snapshot_wait_idle()
	sync.mutex_lock(&_wg_snap.bg_mu)
	defer sync.mutex_unlock(&_wg_snap.bg_mu)

	for i in 0 ..< 2 {
		if _wg_snap.stages[i].arena_ready {
			virtual.arena_destroy(&_wg_snap.stages[i].arena)
			_wg_snap.stages[i].arena_ready = false
		}
		if _wg_snap.cache_arena_ready[i] {
			virtual.arena_destroy(&_wg_snap.cache_arenas[i])
			_wg_snap.cache_arena_ready[i] = false
		}
	}
	if _wg_snap.cache_by_lid != nil {
		delete(_wg_snap.cache_by_lid)
		_wg_snap.cache_by_lid = nil
	}
	_wg_snap.cache_scene_sid = 0
	_wg_snap.last_scene_sid  = 0
	_wg_snap.cache_schemas   = {}
}

// -----------------------------------------------------------------------------
// Fast Zero-JSON Private Binary Restore (`HTWG0004` -> Live Scene)
// -----------------------------------------------------------------------------

wg_snapshot_is_v4_bytes :: proc(data: []byte) -> bool {
	return len(data) >= WG_SNAPSHOT_HEADER_SIZE && string(data[:8]) == WG_SNAPSHOT_MAGIC
}

@(private = "file")
_WG_Schema_Map_Entry :: struct {
	file_key:    u16,
	live_key:    TypeKey,
	live_tid:    typeid,
	struct_size: u32,
	is_pod:      bool,
	compatible:  bool,
}

@(private = "file")
_WG_Parsed_Comp :: struct {
	file_key: u16,
	encoding: u8,
	enabled:  bool,
	local_id: Local_ID,
	payload:  []u8,
}

@(private = "file")
_WG_Parsed_Entity :: struct {
	local_id:          Local_ID,
	parent_lid:        Local_ID,
	position:          [3]f32,
	rotation:          [4]f32,
	scale:             [3]f32,
	render_layer:      u32,
	custom_time_scale: f32,
	flags:             u8,
	name:              string,
	comps:             []_WG_Parsed_Comp,
}

@(private = "file")
_WG_Parsed_Doc :: struct {
	scene_kind: Scene_Kind,
	root_lid:   Local_ID,
	schemas:    map[u16]_WG_Schema_Map_Entry,
	entities:   []_WG_Parsed_Entity,
}

@(private = "file")
_wg_parse_v4_doc :: proc(data: []byte, allocator := context.temp_allocator) -> (doc: _WG_Parsed_Doc, ok: bool) {
	if !wg_snapshot_is_v4_bytes(data) do return {}, false
	_wg_ensure_schemas()

	version, _ := endian.get_u32(data[8:12], .Little)
	if version != WG_SNAPSHOT_VERSION do return {}, false

	skind_u32, _ := endian.get_u32(data[12:16], .Little)
	fp, _        := endian.get_u64(data[16:24], .Little)
	schema_n, _  := endian.get_u32(data[24:28], .Little)
	ent_n, _     := endian.get_u32(data[28:32], .Little)
	root_lid, _  := endian.get_i64(data[32:40], .Little)
	want_crc, _  := endian.get_u32(data[40:44], .Little)
	pay_len, _   := endian.get_u32(data[44:48], .Little)

	if fp != _wg_snap.build_fingerprint {
		fmt.printfln("[WolfGuard V4] Rejected binary snapshot: build fingerprint mismatch (got 0x%016X, want 0x%016X)", fp, _wg_snap.build_fingerprint)
		return {}, false
	}
	if int(pay_len) != len(data) - WG_SNAPSHOT_HEADER_SIZE {
		return {}, false
	}
	if hash.crc32(data[WG_SNAPSHOT_HEADER_SIZE:]) != want_crc {
		fmt.printfln("[WolfGuard V4] Rejected binary snapshot: CRC32 mismatch")
		return {}, false
	}
	if schema_n > 4096 || ent_n == 0 || ent_n > WG_SNAPSHOT_MAX_ITEMS {
		return {}, false
	}
	// Anti-OOM pre-check: each schema entry is 31 bytes and each entity record is at least 73 bytes.
	if int(schema_n) * 31 > int(pay_len) {
		return {}, false
	}

	r := _WG_Reader{data = data, pos = WG_SNAPSHOT_HEADER_SIZE}
	doc.scene_kind = Scene_Kind(skind_u32) if skind_u32 <= u32(Scene_Kind.Scene2D) else .Scene3D
	doc.root_lid   = Local_ID(root_lid)
	doc.schemas    = make(map[u16]_WG_Schema_Map_Entry, max(int(schema_n), 8), allocator)

	for _ in 0 ..< int(schema_n) {
		fkey := _wg_get_u16(&r)
		gb   := _wg_get_slice(&r, 16)
		ssz  := _wg_get_u32(&r)
		lh   := _wg_get_u64(&r)
		pod  := _wg_get_u8(&r) != 0
		if r.err do return {}, false

		raw_g: [16]u8
		copy(raw_g[:], gb)
		tid, has_tid := get_typeid_by_guid_ok(uuid.Identifier(raw_g))
		entry := _WG_Schema_Map_Entry{
			file_key    = fkey,
			struct_size = ssz,
			is_pod      = pod,
		}
		if has_tid && tid != nil {
			if lkey, kok := get_type_key_by_typeid(tid); kok {
				live_sch := &_wg_snap.schemas[lkey]
				if live_sch.valid && live_sch.struct_size == ssz && live_sch.layout_hash == lh && live_sch.is_pod == pod {
					entry.live_key   = lkey
					entry.live_tid   = tid
					entry.compatible = true
				}
			}
		}
		doc.schemas[fkey] = entry
	}

	if int(ent_n) > (len(data) - r.pos) / 73 {
		return {}, false
	}
	entities := make([]_WG_Parsed_Entity, int(ent_n), allocator)
	for i in 0 ..< int(ent_n) {
		e := &entities[i]
		e.local_id          = Local_ID(_wg_get_i64(&r))
		e.parent_lid        = Local_ID(_wg_get_i64(&r))
		e.position          = {_wg_get_f32(&r), _wg_get_f32(&r), _wg_get_f32(&r)}
		e.rotation          = {_wg_get_f32(&r), _wg_get_f32(&r), _wg_get_f32(&r), _wg_get_f32(&r)}
		e.scale             = {_wg_get_f32(&r), _wg_get_f32(&r), _wg_get_f32(&r)}
		e.render_layer      = _wg_get_u32(&r)
		e.custom_time_scale = _wg_get_f32(&r)
		e.flags             = _wg_get_u8(&r)
		e.name              = _wg_get_str_view(&r)
		comp_n := int(_wg_get_u32(&r))
		if r.err || comp_n > 256 || comp_n > (len(data) - r.pos) / 16 do return {}, false

		if comp_n > 0 {
			comps := make([]_WG_Parsed_Comp, comp_n, allocator)
			for c_i in 0 ..< comp_n {
				c := &comps[c_i]
				c.file_key = _wg_get_u16(&r)
				c.encoding = _wg_get_u8(&r)
				c.enabled  = _wg_get_u8(&r) != 0
				c.local_id = Local_ID(_wg_get_i64(&r))
				dlen := int(_wg_get_u32(&r))
				if r.err || dlen > WOLF_GUARD_VAULT_SCENE_SLOT_CAP || dlen > len(data) - r.pos do return {}, false
				c.payload = _wg_get_slice(&r, dlen)
				if r.err do return {}, false
			}
			e.comps = comps
		}
	}
	if r.err || r.pos != len(data) do return {}, false
	doc.entities = entities
	return doc, true
}

@(private = "file")
_wg_instantiate_parsed_scene :: proc(doc: ^_WG_Parsed_Doc, guid: Asset_GUID, path: string) -> ^Scene {
	w := ctx_world()
	sm := ctx_scene_manager()
	if w == nil || sm == nil do return nil

	s := scene_new(doc.scene_kind)
	s.asset_guid = guid
	if len(path) > 0 {
		s.path = strings.clone(path)
	}

	file_local := make(map[Local_ID]Handle, max(len(doc.entities) * 2, 32), context.temp_allocator)
	created_tH := make([]Transform_Handle, len(doc.entities), context.temp_allocator)

	// Pass 1: Allocate all Transforms + register deduplicated Local_IDs
	root_tH: Transform_Handle = {}
	for &e, i in doc.entities {
		th, t := pool_create(&w.transforms)
		tH := Transform_Handle(th)
		created_tH[i] = tH

		lid := e.local_id
		if lid == 0 || (lid in file_local) {
			lid = scene_new_lid(s)
		}
		t.local_id                  = lid
		t.scene                     = s
		t.scene_asset_guid          = guid
		t.name                      = e.name != "" ? strings.clone(e.name) : ""
		t.is_active                 = (e.flags & (1 << 0)) != 0
		t.nested_owned              = (e.flags & (1 << 1)) != 0
		t._has_custom_time_scale    = (e.flags & (1 << 2)) != 0
		t._ignore_global_time_scale = (e.flags & (1 << 3)) != 0
		t._custom_time_scale        = e.custom_time_scale
		t.position                  = e.position
		t.rotation                  = e.rotation
		if t.rotation == {0, 0, 0, 0} do t.rotation = QUAT_IDENTITY
		t.scale                     = e.scale
		t.render_layer              = e.render_layer
		t._world_ver                = 1

		file_local[t.local_id] = Handle(tH)
		bimap_insert(&s.local_ids, t.local_id, Handle(tH))
		if e.local_id == doc.root_lid || (root_tH == {} && e.parent_lid == 0) {
			root_tH = tH
		}
	}
	if root_tH == {} && len(created_tH) > 0 {
		root_tH = created_tH[0]
	}

	// Pass 2: Re-link parent -> child relationships in exact original order
	for &e, i in doc.entities {
		tH := created_tH[i]
		if tH == root_tH do continue
		if e.parent_lid != 0 {
			if ph, has_p := file_local[e.parent_lid]; has_p && pool_valid(&w.transforms, ph) {
				transform_set_parent(tH, Transform_Handle(ph))
			}
		}
		// Guarantee no detached islands or rejected parent cycles leak outside root_tH!
		if tr := pool_get(&w.transforms, Handle(tH)); tr != nil && !pool_valid(&w.transforms, tr.parent.handle) && root_tH != {} {
			transform_set_parent(tH, root_tH)
		}
	}

	// Pass 3: Restore components (raw POD memcpy or zero-JSON binary decode)
	type_comp_pair :: struct {
		key: TypeKey,
		ptr: rawptr,
	}
	restored_comps := make([dynamic]type_comp_pair, 0, len(doc.entities), context.temp_allocator)

	for &e, i in doc.entities {
		tH := created_tH[i]
		t := pool_get(&w.transforms, Handle(tH))
		if t == nil do continue

		for &c in e.comps {
			sch, has_sch := doc.schemas[c.file_key]
			if !has_sch || !sch.compatible do continue

			ch, raw_ptr := world_pool_create(w, sch.live_key)
			if raw_ptr == nil do continue
			comp_init_base(raw_ptr, tH)

			base := cast(^CompData)raw_ptr
			base.owner    = tH
			base.enabled  = c.enabled
			base.local_id = c.local_id != 0 ? c.local_id : scene_new_lid(s)

			if c.encoding == 0 && sch.is_pod {
				pod_sz := int(sch.struct_size) - size_of(CompData)
				if pod_sz > 0 && len(c.payload) == pod_sz {
					mem.copy(rawptr(uintptr(raw_ptr) + size_of(CompData)), raw_data(c.payload), pod_sz)
				} else {
					type_reset(sch.live_key, raw_ptr)
					base.owner    = tH
					base.enabled  = c.enabled
					base.local_id = c.local_id != 0 ? c.local_id : scene_new_lid(s)
				}
			} else if len(c.payload) > 0 {
				cr := _WG_Reader{data = c.payload}
				_wg_read_value_binary(&cr, raw_ptr, type_info_of(sch.live_tid), true, 0)
				if cr.err {
					// Roll back partial decode so corrupt component payload never leaves half-allocated fields
					type_cleanup(sch.live_key, raw_ptr)
					comp_init_base(raw_ptr, tH)
					type_reset(sch.live_key, raw_ptr)
					base.owner    = tH
					base.enabled  = c.enabled
					base.local_id = c.local_id != 0 ? c.local_id : scene_new_lid(s)
				}
			} else {
				type_reset(sch.live_key, raw_ptr)
				base.owner    = tH
				base.enabled  = c.enabled
				base.local_id = c.local_id != 0 ? c.local_id : scene_new_lid(s)
			}

			owned := Owned{handle = ch, local_id = base.local_id}
			append(&t.components, owned)
			file_local[base.local_id] = ch
			bimap_insert(&s.local_ids, base.local_id, ch)
			append(&restored_comps, type_comp_pair{key = sch.live_key, ptr = raw_ptr})
		}
	}

	// Pass 4: Resolve internal Ref / Ref_Local / Owned handles & invoke on_validate
	for rc in restored_comps {
		if tid := get_typeid_by_type_key(rc.key); tid != nil {
			_resolve_refs_in_value(rc.ptr, type_info_of(tid), s, &file_local, false, true)
		}
		type_on_validate(rc.key, rc.ptr)
	}

	if root_tH != {} {
		scene_set_root(s, root_tH)
	} else {
		scene_ensure_root(s)
	}

	slot := sm_find_free_slot()
	if slot < 0 {
		scene_destroy(s)
		return nil
	}
	sm.loaded[slot] = s
	if int(slot) >= sm.count {
		sm.count = int(slot) + 1
	}
	if sm.active_scene < 0 {
		sm.active_scene = slot
	}
	wg_mark_scene_all_dirty()
	return s
}

// Restores a `HTWG0004` private binary snapshot in-place over `target` (preserving
// slot index, active status, and `session_id`), validating CRC32 & build fingerprint
// BEFORE destroying `target`.
wg_snapshot_reload_in_place :: proc(target: ^Scene, data: []byte, guid: Asset_GUID = {}, path := "") -> ^Scene {
	if target == nil do return nil
	sm := ctx_scene_manager()
	if sm == nil do return nil

	doc, ok := _wg_parse_v4_doc(data, context.temp_allocator)
	if !ok do return nil

	slot := -1
	for i in 0 ..< sm.count {
		if sm.loaded[i] == target {
			slot = i
			break
		}
	}
	if slot < 0 do return nil

	was_active := sm.active_scene == Scene_ID(slot)
	session_id := target.session_id

	sm.loaded[slot] = nil
	if was_active do sm.active_scene = -1
	scene_destroy(target)

	s := _wg_instantiate_parsed_scene(&doc, guid, path)
	if s == nil {
		for sm.count > 0 && sm.loaded[sm.count - 1] == nil do sm.count -= 1
		return nil
	}
	s.session_id = session_id

	for i in 0 ..< sm.count {
		if sm.loaded[i] == s && i != slot {
			sm.loaded[i]    = nil
			sm.loaded[slot] = s
			if sm.active_scene == Scene_ID(i) {
				sm.active_scene = Scene_ID(slot)
			}
			break
		}
	}
	if int(slot) >= sm.count do sm.count = int(slot) + 1
	for sm.count > 0 && sm.loaded[sm.count - 1] == nil do sm.count -= 1
	if was_active do sm.active_scene = Scene_ID(slot)
	return s
}

// Restores a `HTWG0004` private binary snapshot as the single loaded scene.
wg_snapshot_load_single :: proc(data: []byte, guid: Asset_GUID = {}, path := "") -> ^Scene {
	sm := ctx_scene_manager()
	if sm == nil do return nil

	doc, ok := _wg_parse_v4_doc(data, context.temp_allocator)
	if !ok do return nil

	for i in 0 ..< sm.count {
		if sm.loaded[i] != nil {
			sm_scene_unload(sm.loaded[i])
		}
	}
	sm.count = 0
	sm.active_scene = -1
	return _wg_instantiate_parsed_scene(&doc, guid, path)
}
