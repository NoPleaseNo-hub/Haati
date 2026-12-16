package inspector

// Inspector V2 core state:
// - Shared property & Blueprint filter state (`Ctrl+F` / `[Filter]` + `Modified Only`)
// - Cached true-default prototypes per reflected type (`type_reset`) for accurate
//   modified-value detection and inline `[↺]` reset-to-default with Undo
// - Per-field Color <-> Vector display mode overrides
// - Ambient row metadata for label tooltips, hover highlighting, and axis reset defaults

import "base:runtime"
import "core:mem"
import "core:reflect"
import "core:slice"
import "core:strings"
import engine "../../engine"
import "../undo"
import "haati:editor/widgets"

// ── Shared Inspector Filter State ─────────────────────────────────────────────

Inspector_Filter_State :: struct {
	open:          bool,
	focus_pending: bool,
	modified_only: bool,
	query_buf:     [128]byte,
}

@(private = "file")
_filter: Inspector_Filter_State

filter_state :: proc() -> ^Inspector_Filter_State {
	return &_filter
}

filter_query :: proc() -> string {
	raw := string(cstring(raw_data(_filter.query_buf[:])))
	return strings.trim_space(raw)
}

filter_is_active :: proc() -> bool {
	return _filter.modified_only || filter_query() != ""
}

filter_open_and_focus :: proc() {
	_filter.open = true
	_filter.focus_pending = true
}

filter_clear_and_close :: proc() {
	_filter.open = false
	_filter.focus_pending = false
	_filter.modified_only = false
	_filter.query_buf = {}
}

filter_matches :: proc(raw_name, humanized_name, comp_name: string, is_modified: bool) -> bool {
	if _filter.modified_only && !is_modified do return false
	q := filter_query()
	if q == "" do return true
	pq := engine.prepare_search_query(q, context.temp_allocator)
	return engine.search_match_fields(&pq, raw_name, humanized_name, comp_name)
}

struct_has_visible_match :: proc(
	ptr:         rawptr,
	tid:         typeid,
	comp_name:   string,
	path_prefix: string = "",
	depth:       int = 0,
) -> bool {
	if !filter_is_active() do return true
	if tid == nil || depth >= 4 do return false
	names := reflect.struct_field_names(tid)
	types := reflect.struct_field_types(tid)
	for i in 0 ..< len(names) {
		if types[i].id == typeid_of(engine.CompData) do continue
		fi := reflect.struct_field_at(tid, i)
		inspect_val, has_inspect := reflect.struct_tag_lookup(fi.tag, "inspect")
		if (has_inspect && inspect_val == "-") || _tag_has_flag(fi.tag, "hide") || _tag_has_flag(fi.tag, "transient") do continue
		if !has_inspect && engine.struct_tag_is_transient(string(fi.tag)) do continue
		fname := names[i]
		if strings.has_prefix(fname, "_") do continue

		humanized := widgets.humanize_label(fname, context.temp_allocator)
		full_path := path_prefix == "" ? fname : strings.concatenate({path_prefix, ".", fname}, context.temp_allocator)
		fptr := ptr != nil ? rawptr(uintptr(ptr) + fi.offset) : nil

		is_mod := fptr != nil && field_is_modified(tid, fptr, types[i].id, fi.offset, full_path)
		if filter_matches(fname, humanized, comp_name, is_mod) do return true

		// Recurse into non-drawer nested structs.
		if _, has_drawer := mapPropertyDrawer[types[i].id]; !has_drawer && !is_array_type(types[i].id) && !is_enum_type(types[i].id) && !is_bit_set_type(types[i].id) {
			if reflect.is_struct(types[i]) {
				if struct_has_visible_match(fptr, types[i].id, comp_name, full_path, depth + 1) do return true
			}
		}
	}
	return false
}

// ── Ambient Row & Entity Metadata ─────────────────────────────────────────────

current_entity_owner:     engine.Transform_Handle
current_field_raw_name:   string
current_field_type_name:  string
current_field_tag:        reflect.Struct_Tag
current_field_modified:   bool
current_field_overridden: bool
current_field_default_vec4: [4]f32

set_current_entity_owner :: proc(tH: engine.Transform_Handle) -> engine.Transform_Handle {
	prev := current_entity_owner
	current_entity_owner = tH
	return prev
}

Row_Meta_Scope :: struct {
	raw_name:     string,
	type_name:    string,
	tag:          reflect.Struct_Tag,
	modified:     bool,
	overridden:   bool,
	default_vec4: [4]f32,
}

row_meta_push :: proc(
	raw_name:   string,
	type_name:  string,
	tag:        reflect.Struct_Tag,
	modified:   bool,
	overridden: bool,
	def_v4:     [4]f32,
) -> (prev: Row_Meta_Scope) {
	prev = {
		raw_name     = current_field_raw_name,
		type_name    = current_field_type_name,
		tag          = current_field_tag,
		modified     = current_field_modified,
		overridden   = current_field_overridden,
		default_vec4 = current_field_default_vec4,
	}
	current_field_raw_name     = raw_name
	current_field_type_name    = type_name
	current_field_tag          = tag
	current_field_modified     = modified
	current_field_overridden   = overridden
	current_field_default_vec4 = def_v4
	return prev
}

row_meta_pop :: proc(prev: Row_Meta_Scope) {
	current_field_raw_name     = prev.raw_name
	current_field_type_name    = prev.type_name
	current_field_tag          = prev.tag
	current_field_modified     = prev.modified
	current_field_overridden   = prev.overridden
	current_field_default_vec4 = prev.default_vec4
}

// ── True-Default Prototype Cache & Reset Helpers ──────────────────────────────

@(private = "file")
_default_proto_cache: map[typeid]rawptr

@(private = "file")
_field_semantic_overrides: map[u64]widgets.Field_Semantic

default_proto_for_type :: proc(tid: typeid) -> rawptr {
	if tid == nil do return nil
	if ptr, cached := _default_proto_cache[tid]; cached {
		return ptr
	}
	if _default_proto_cache == nil {
		_default_proto_cache = make(map[typeid]rawptr, 64, runtime.default_allocator())
	}
	key, ok := engine.get_type_key_by_typeid(tid)
	if !ok || !engine.type_has_reset(key) {
		_default_proto_cache[tid] = nil
		return nil
	}
	ti := type_info_of(tid)
	if ti == nil || ti.size <= 0 {
		_default_proto_cache[tid] = nil
		return nil
	}
	prev_alloc := context.allocator
	context.allocator = runtime.default_allocator()
	defer context.allocator = prev_alloc

	scratch, err := mem.alloc(ti.size, max(ti.align, 1))
	if err != nil || scratch == nil {
		_default_proto_cache[tid] = nil
		return nil
	}
	mem.zero(scratch, ti.size)
	engine.type_reset(key, scratch)
	_default_proto_cache[tid] = scratch
	return scratch
}

field_default_ptr :: proc(owner_tid: typeid, field_offset: uintptr) -> rawptr {
	proto := default_proto_for_type(owner_tid)
	if proto == nil do return nil
	return rawptr(uintptr(proto) + field_offset)
}

field_default_vec4 :: proc(owner_tid: typeid, field_tid: typeid, field_offset: uintptr, field_path: string) -> [4]f32 {
	if owner_tid == typeid_of(engine.Transform) {
		if field_path == "scale" do return {1, 1, 1, 0}
		if field_path == "rotation" do return engine.QUAT_IDENTITY
	}
	def_ptr := field_default_ptr(owner_tid, field_offset)
	if def_ptr == nil do return {}
	switch field_tid {
	case typeid_of([2]f32):
		v := (cast(^[2]f32)def_ptr)^
		return {v.x, v.y, 0, 0}
	case typeid_of([3]f32):
		v := (cast(^[3]f32)def_ptr)^
		return {v.x, v.y, v.z, 0}
	case typeid_of([4]f32):
		return (cast(^[4]f32)def_ptr)^
	}
	return {}
}

field_is_resettable :: proc(field_tid: typeid) -> bool {
	if field_tid == nil do return false
	if key, ok := engine.get_type_key_by_typeid(field_tid); ok && engine.type_has_reset(key) {
		return true
	}
	if field_tid == typeid_of(string) || field_tid == typeid_of(engine.Asset_GUID) || field_tid == typeid_of(engine.Gameplay_Tag) {
		return true
	}
	ti := runtime.type_info_base(type_info_of(field_tid))
	if ti == nil do return false
	if reflect.is_integer(ti) || reflect.is_float(ti) || reflect.is_boolean(ti) || reflect.is_enum(ti) || is_bit_set_type(field_tid) {
		return true
	}
	if arr, is_arr := ti.variant.(^runtime.Type_Info_Array); is_arr && arr.elem != nil {
		eti := runtime.type_info_base(arr.elem)
		return reflect.is_integer(eti) || reflect.is_float(eti) || reflect.is_boolean(eti) || reflect.is_enum(eti)
	}
	return false
}

@(private = "file")
_floats_near :: #force_inline proc(a, b: f32) -> bool {
	return abs(a - b) <= 1e-5
}

field_is_modified :: proc(
	owner_tid:    typeid,
	field_ptr:    rawptr,
	field_tid:    typeid,
	field_offset: uintptr,
	field_path:   string,
) -> bool {
	if field_ptr == nil || field_tid == nil do return false

	if owner_tid == typeid_of(engine.Transform) {
		if field_path == "scale" && field_tid == typeid_of([3]f32) {
			v := (cast(^[3]f32)field_ptr)^
			return !_floats_near(v.x, 1) || !_floats_near(v.y, 1) || !_floats_near(v.z, 1)
		}
		if field_path == "rotation" && field_tid == typeid_of([4]f32) {
			v := (cast(^[4]f32)field_ptr)^
			q := engine.QUAT_IDENTITY
			return !_floats_near(v.x, q.x) || !_floats_near(v.y, q.y) || !_floats_near(v.z, q.z) || !_floats_near(v.w, q.w)
		}
	}

	def_ptr := field_default_ptr(owner_tid, field_offset)

	switch field_tid {
	case typeid_of(f32):
		cur := (cast(^f32)field_ptr)^
		def := (cast(^f32)def_ptr)^ if def_ptr != nil else f32(0)
		return !_floats_near(cur, def)
	case typeid_of(f64):
		cur := (cast(^f64)field_ptr)^
		def := (cast(^f64)def_ptr)^ if def_ptr != nil else f64(0)
		return abs(cur - def) > 1e-6
	case typeid_of([2]f32):
		cur := (cast(^[2]f32)field_ptr)^
		def := (cast(^[2]f32)def_ptr)^ if def_ptr != nil else [2]f32{}
		return !_floats_near(cur.x, def.x) || !_floats_near(cur.y, def.y)
	case typeid_of([3]f32):
		cur := (cast(^[3]f32)field_ptr)^
		def := (cast(^[3]f32)def_ptr)^ if def_ptr != nil else [3]f32{}
		return !_floats_near(cur.x, def.x) || !_floats_near(cur.y, def.y) || !_floats_near(cur.z, def.z)
	case typeid_of([4]f32):
		cur := (cast(^[4]f32)field_ptr)^
		def := (cast(^[4]f32)def_ptr)^ if def_ptr != nil else [4]f32{}
		return !_floats_near(cur.x, def.x) || !_floats_near(cur.y, def.y) || !_floats_near(cur.z, def.z) || !_floats_near(cur.w, def.w)
	case typeid_of(string):
		cur := (cast(^string)field_ptr)^
		def := (cast(^string)def_ptr)^ if def_ptr != nil else ""
		return cur != def
	}

	fti := type_info_of(field_tid)
	if fti == nil || fti.size <= 0 do return false
	base_ti := runtime.type_info_base(fti)
	is_plain_pod := reflect.is_integer(base_ti) || reflect.is_boolean(base_ti) || reflect.is_enum(base_ti) || is_bit_set_type(field_tid) ||
		field_tid == typeid_of(engine.Asset_GUID) || field_tid == typeid_of(engine.Gameplay_Tag)
	if !is_plain_pod do return false

	cur_bytes := slice.bytes_from_ptr(field_ptr, fti.size)
	if def_ptr != nil {
		def_bytes := slice.bytes_from_ptr(def_ptr, fti.size)
		return !slice.equal(cur_bytes, def_bytes)
	}
	for b in cur_bytes {
		if b != 0 do return true
	}
	return false
}

field_reset_to_default :: proc(
	owner_tid:    typeid,
	field_ptr:    rawptr,
	field_tid:    typeid,
	field_offset: uintptr,
	record:       Override_Field,
	peer_offset:  uintptr = max(uintptr),
) -> bool {
	if field_ptr == nil || field_tid == nil do return false
	if engine.inspector_is_readonly() do return false

	full_ti := type_info_of(field_tid)
	if full_ti == nil do return false

	eff_peer_offset := peer_offset if peer_offset != max(uintptr) else (_multi_base_offset + field_offset)

	// Build undo targets for owner + multi-selected peers.
	targets := make([dynamic]undo.Edit_Target, 0, len(_multi_peers) + 1, context.temp_allocator)
	if o, ok := undo.current_owner(); ok {
		switch o.kind {
		case .None:
		case .Pooled:
			append(&targets, undo.edit_target_pooled(o.handle, field_ptr, field_tid))
		case .Asset:
			append(&targets, undo.Edit_Target{
				kind = .Asset, asset_guid = o.asset_guid, asset_tid = o.asset_tid, asset_doc = o.asset_doc,
				field_ptr = field_ptr, field_tid = field_tid,
			})
		case .Raw:
			append(&targets, undo.Edit_Target{
				kind = .Raw, raw_ptr = o.base_ptr, raw_tid = o.raw_tid,
				field_ptr = field_ptr, field_tid = field_tid,
			})
		case .Scene:
			if sc := undo.resolve_scene(o.scene); sc != nil {
				append(&targets, undo.edit_target_scene(sc, field_ptr, field_tid))
			}
		}
	}
	for peer in _multi_peers {
		if p := _multi_peer_ptr(peer, eff_peer_offset); p != nil {
			append(&targets, undo.edit_target_pooled(peer.handle, p, field_tid))
		}
	}

	sess: undo.Edit_Session
	has_sess := len(targets) > 0
	if has_sess {
		sess = undo.edit_session_begin(targets[:], "Reset Field")
	}

	_apply_default_to_ptr :: proc(dst: rawptr, owner_tid: typeid, field_tid: typeid, field_offset: uintptr, path: string, ti: ^runtime.Type_Info) {
		if dst == nil || ti == nil do return
		if owner_tid == typeid_of(engine.Transform) {
			if path == "scale" && field_tid == typeid_of([3]f32) {
				(cast(^[3]f32)dst)^ = {1, 1, 1}
				return
			}
			if path == "rotation" && field_tid == typeid_of([4]f32) {
				(cast(^[4]f32)dst)^ = engine.QUAT_IDENTITY
				return
			}
		}
		def_ptr := field_default_ptr(owner_tid, field_offset)
		if field_tid == typeid_of(string) {
			sp := cast(^string)dst
			def_s := (cast(^string)def_ptr)^ if def_ptr != nil else ""
			// Guard against bad-freeing a compile-time `.rdata` default literal still sitting in `dst`.
			if sp^ != "" && raw_data(sp^) != raw_data(def_s) {
				delete(sp^)
			}
			sp^ = def_s != "" ? strings.clone(def_s) : ""
			return
		}
		if key, ok := engine.get_type_key_by_typeid(field_tid); ok && engine.type_has_reset(key) {
			if engine.type_has_cleanup(key) {
				engine.type_cleanup(key, dst)
			} else {
				engine.binary_snapshot_cleanup_value(dst, field_tid, false, context.allocator)
			}
			engine.type_reset(key, dst)
			return
		}
		// Never raw `mem.copy` / `mem.zero` over heap containers (`[]T`, `[dynamic]T`, `map[K]V`,
		// structs containing strings/slices/maps): encode the default prototype and atomically
		// deep-replace `dst` so existing heap memory is freed and prototype storage is never aliased!
		if def_ptr != nil {
			if snap, enc_ok := engine.binary_snapshot_encode_tagged(def_ptr, field_tid, false, context.temp_allocator); enc_ok {
				if engine.binary_snapshot_replace_tagged(snap, dst, field_tid, false, context.allocator) {
					return
				}
			}
			engine.binary_snapshot_cleanup_value(dst, field_tid, false, context.allocator)
			mem.copy(dst, def_ptr, ti.size)
		} else {
			engine.binary_snapshot_cleanup_value(dst, field_tid, false, context.allocator)
			mem.zero(dst, ti.size)
		}
	}

	_apply_default_to_ptr(field_ptr, owner_tid, field_tid, field_offset, record.path, full_ti)
	for peer in _multi_peers {
		if p := _multi_peer_ptr(peer, eff_peer_offset); p != nil {
			_apply_default_to_ptr(p, owner_tid, field_tid, field_offset, record.path, full_ti)
		}
	}

	if has_sess {
		undo.edit_session_end(&sess)
	}

	record_nested_override(record.ptr, record.tid, record.path, true)
	for peer in _multi_peers {
		if p := _multi_peer_ptr(peer, eff_peer_offset); p != nil {
			record_peer_override(peer, p, field_tid, record.path)
		}
	}
	mark_inspector_changed()
	return true
}

// ── Field Semantic Inference & Runtime Mode Overrides ───────────────────────

field_semantic_for_id :: proc(
	id:         u64,
	field_name: string,
	kind:       widgets.Field_Value_Kind,
	tag:        reflect.Struct_Tag = "",
) -> (sem, auto_sem: widgets.Field_Semantic) {
	auto_sem = widgets.infer_field_semantic(field_name, kind, string(tag))
	if id != 0 {
		if ov, has := _field_semantic_overrides[id]; has {
			return ov, auto_sem
		}
	}
	return auto_sem, auto_sem
}

field_set_semantic_override_id :: proc(id: u64, sem: widgets.Field_Semantic) {
	if id == 0 do return
	if _field_semantic_overrides == nil {
		_field_semantic_overrides = make(map[u64]widgets.Field_Semantic, 32, runtime.default_allocator())
	}
	_field_semantic_overrides[id] = sem
}

field_clear_semantic_override_id :: proc(id: u64) {
	if id == 0 || _field_semantic_overrides == nil do return
	delete_key(&_field_semantic_overrides, id)
}

field_is_color_mode_id :: proc(id: u64, field_name: string, tag: reflect.Struct_Tag = "") -> (is_color: bool, auto_detected: bool) {
	sem, auto_sem := field_semantic_for_id(id, field_name, .Vec4, tag)
	return widgets.field_semantic_is_color(sem), widgets.field_semantic_is_color(auto_sem)
}

field_toggle_color_mode_id :: proc(id: u64, current_is_color: bool, is_vec4: bool = true) {
	if id == 0 do return
	if current_is_color {
		field_set_semantic_override_id(id, .Generic)
	} else {
		field_set_semantic_override_id(id, is_vec4 ? .Color_RGBA : .Color_RGB)
	}
}

@(private = "file")
_stable_field_override_id :: proc(ptr: rawptr, field_name: string) -> u64 {
	// Key by stable `(entity_handle, raw_field_name, field_name)` when inspecting a scene entity
	// so overrides survive undo/reload/pool reallocations instead of aliasing raw heap pointers.
	if current_entity_owner != {} || current_field_raw_name != "" {
		h: u64 = 0xcbf29ce484222325
		mix_u64 :: proc(hv: ^u64, v: u64) {
			hv^ ~= v
			hv^ *= 0x100000001b3
		}
		mix_str :: proc(hv: ^u64, s: string) {
			for i in 0 ..< len(s) {
				hv^ ~= u64(s[i])
				hv^ *= 0x100000001b3
			}
			hv^ ~= 0xff
			hv^ *= 0x100000001b3
		}
		eh := engine.Handle(current_entity_owner)
		mix_u64(&h, (u64(eh.index) << 32) | u64(eh.generation))
		mix_str(&h, current_field_raw_name)
		mix_str(&h, field_name)
		if h == 0 do h = 1
		return h
	}
	return u64(uintptr(ptr))
}

field_is_color_mode :: proc(ptr: rawptr, field_name: string, tag: reflect.Struct_Tag) -> (is_color: bool, auto_detected: bool) {
	return field_is_color_mode_id(_stable_field_override_id(ptr, field_name), field_name, tag)
}

field_toggle_color_mode :: proc(ptr: rawptr, current_is_color: bool, is_vec4: bool = true) {
	field_toggle_color_mode_id(_stable_field_override_id(ptr, current_field_raw_name), current_is_color, is_vec4)
}

inspector_v2_shutdown :: proc() {
	def_alloc := runtime.default_allocator()
	prev_alloc := context.allocator
	context.allocator = def_alloc
	for tid, proto in _default_proto_cache {
		if proto != nil {
			if key, ok := engine.get_type_key_by_typeid(tid); ok && engine.type_has_cleanup(key) {
				engine.type_cleanup(key, proto)
			} else {
				engine.binary_snapshot_cleanup_value(proto, tid, false, def_alloc)
			}
			mem.free(proto, def_alloc)
		}
	}
	context.allocator = prev_alloc
	delete(_default_proto_cache)
	_default_proto_cache = nil
	delete(_field_semantic_overrides)
	_field_semantic_overrides = nil
	vec3_gizmo_shutdown()
}
