package engine

// Runtime component registry: lets packages OUTSIDE engine (app, plugins)
// define components without engine importing them. A package registers a
// Component_Desc per component (prebuild generates those registrations); the
// engine then stores instances in per-World ext pools and serializes them as
// guid-tagged blob records (Ext_Component_Record) in scene files.
//
// On-disk identity is the component's type GUID — NEVER TypeKey, whose numeric
// value shifts whenever the set of types changes.
//
// Everything json/reflection-shaped is handled generically here via the desc's
// typeid; only pool instantiation and lifecycle thunks are generated per
// component (they need the concrete type at compile time).

import "base:runtime"
import "core:encoding/uuid"
import "core:fmt"
import "core:mem"
import "core:slice"
import "log"

Component_Desc :: struct {
	type_key:  TypeKey,
	type_guid: uuid.Identifier,
	tid:       typeid, // component type T
	ptr_tid:   typeid, // ^T — unmarshal needs a pointer-typed any

	// storage thunks (instantiated per World)
	pool_create:  proc() -> rawptr,
	pool_destroy: proc(pool: rawptr),
	make_entry:   proc(pool: rawptr) -> Pool_Entry,
	each_alive:   proc(pool: rawptr, fn: proc(key: TypeKey, comp: rawptr)),

	// Leaving the world, nil = none. reset_T, cleanup_T and on_validate_T are
	// not here: the type tables (core/type_lifecycle.odin) hold them for every
	// @(typ_guid) type, filled by register_type_guids.
	on_destroy:  proc(comp: rawptr),

	// Capability tags a reference field can name with `ref:"@Tag"` instead of
	// a type: every registered component carrying the tag is a valid target.
	// Declared on the component (`@(component={ref_tags="Output"})`), so a
	// plugin adds its own types to a field it never sees, and a disabled
	// plugin's types drop out of the picker with the plugin. The registry owns
	// the slice (component_register clones it); the strings are literals.
	ref_tags: []string,
}

// Every registered component carrying `tag`. Registration is per package at
// load, so this reads the live registry rather than any generated table — the
// set follows which plugins are actually present.
component_keys_with_ref_tag :: proc(tag: string, allocator := context.temp_allocator) -> []TypeKey {
	out := make([dynamic]TypeKey, allocator)
	for &desc, key in component_registry {
		if desc.tid == nil do continue
		for t in desc.ref_tags {
			if t == tag {
				append(&out, key)
				break
			}
		}
	}
	return out[:]
}

// Serialized external components are plain component objects (same shape as
// the typed arrays: base local_id/enabled + fields) carrying one extra key,
// EXT_TYPE_KEY, holding the component's type GUID (stable across builds).
// Keeping the shape identical to engine components means every JSON-level
// walker (override apply/diff/revert, lid collection) treats both the same.
EXT_TYPE_KEY :: "__type"

// TypeKey is a dense generated enum, so the registry is an array — every
// component lookup is an index, never a map hash. A slot with tid == nil is
// unregistered. The guid index stays a map (guids are not dense).
component_registry: [TypeKey]Component_Desc
_component_registry_by_guid: map[uuid.Identifier]TypeKey

component_register :: proc(desc: Component_Desc) {
	{
		// The registry is process-global: it must never borrow the caller's
		// allocator (the test runner hands every test a scoped tracking allocator
		// that is torn down afterwards — a registry allocated there would dangle).
		prev_alloc := context.allocator
		context.allocator = runtime.default_allocator()
		defer context.allocator = prev_alloc
		desc := desc
		// `ref_tags` arrives as a compound literal from the generated
		// registration proc, and a slice literal is backed by THAT proc's
		// stack. The registry outlives it, so it takes its own copy — the
		// strings inside are literals and need none. A re-registration frees
		// the copy it replaces.
		if prev := component_registry[desc.type_key].ref_tags; prev != nil do delete(prev)
		desc.ref_tags = len(desc.ref_tags) > 0 ? slice.clone(desc.ref_tags) : nil
		component_registry[desc.type_key] = desc
		_component_registry_by_guid[desc.type_guid] = desc.type_key

		if desc.on_destroy != nil do component_on_destroy_procs[desc.type_key] = desc.on_destroy
	}

	// Outside the override block: pools belong to the WORLD and must be
	// allocated under the caller's allocator — world destroy frees them under
	// that same one (a default-heap pool makes the editor's debug tracking
	// allocator panic with a bad free at shutdown).
	if c := ctx_get(); c != nil && c.world != nil {
		_world_ensure_ext_pool(c.world, desc)
	}
}

// Generic helper replacing repeated per-component pool/lifecycle closure boilerplate in codegen.
component_register_typed :: proc(
	$T: typeid,
	$KEY: TypeKey,
	type_guid: uuid.Identifier,
	$N: int,
	on_destroy: proc(comp: rawptr) = nil,
	ref_tags: []string = nil,
) {
	component_register(Component_Desc{
		type_key     = KEY,
		type_guid    = type_guid,
		tid          = typeid_of(T),
		ptr_tid      = typeid_of(^T),
		pool_create  = proc() -> rawptr { p := new(Pool(T, N)); pool_init(p); return p },
		pool_destroy = proc(pool: rawptr) { p := cast(^Pool(T, N))pool; pool_free(p); free(p) },
		make_entry   = proc(pool: rawptr) -> Pool_Entry { return pool_make_entry(cast(^Pool(T, N))pool) },
		each_alive   = proc(pool: rawptr, fn: proc(key: TypeKey, comp: rawptr)) {
			it := pool_iterator(cast(^Pool(T, N))pool)
			for data, _ in pool_next(&it) do fn(KEY, data)
		},
		on_destroy   = on_destroy,
		ref_tags     = ref_tags,
	})
}

// Instantiate the desc's pool in this world (idempotent). Registration order
// and world creation order are decoupled: w_init ensures pools for descs
// registered before the world existed, component_register for the current one.
_world_ensure_ext_pool :: proc(w: ^World, desc: Component_Desc) {
	if w.ext_pools[desc.type_key] != nil do return
	pool := desc.pool_create()
	w.ext_pools[desc.type_key] = pool
	w.pool_table[desc.type_key] = desc.make_entry(pool)
	// collect_fn stays nil: world_pool_collect falls back to the generic blob
	// path for registered external components.
}

// Called from generated w_init.
_w_init_ext_pools :: proc(w: ^World) {
	for desc in component_registry {
		if desc.tid == nil do continue
		_world_ensure_ext_pool(w, desc)
	}
}

// Called from generated world_destroy_all.
_world_destroy_ext :: proc(w: ^World) {
	for desc, key in component_registry {
		if desc.tid == nil do continue
		pool := w.ext_pools[key]
		if pool == nil do continue
		if desc.each_alive != nil do desc.each_alive(pool, component_on_destroy)
		if desc.pool_destroy != nil do desc.pool_destroy(pool)
		w.ext_pools[key] = nil
		w.pool_table[key] = {}
	}
}

_ext_desc_for_tlv :: proc(tlv: Scene_TLV) -> (Component_Desc, bool) {
	guid, gstr, ok := tlv_obj_get_type_guid(tlv)
	if !ok do return {}, false
	key, has := _component_registry_by_guid[guid]
	if !has {
		fmt.printfln("[Scene] unknown external component type %s (not registered) — skipped", gstr)
		return {}, false
	}
	return component_registry[key], true
}

// Scene_TLV -> typed component memory (ptr must point at a zeroed T of
// desc.tid). Zero -> reset_T -> binary TLV -> on_validate_T: absent keys keep
// the type's reset default while the Serialization setting is on, and
// on_validate makes the result consistent. Zero JSON DOM allocation.
_ext_tlv_into :: proc(desc: Component_Desc, tlv: Scene_TLV, ptr: rawptr) -> bool {
	if !tlv_decode_over_reset(tlv, ptr, desc.tid) do return false
	type_on_validate(desc.type_key, ptr)
	return true
}

// typed component memory -> fresh "__type"-tagged Scene_TLV (zero JSON).
_ext_tlv_from :: proc(desc: Component_Desc, ptr: rawptr, allocator := context.allocator) -> (Scene_TLV, bool) {
	tlv, ok := tlv_encode_component(desc, ptr, allocator)
	if !ok {
		log.errorf("[Scene] Failed to serialize component %v to binary TLV", desc.tid)
		return nil, false
	}
	return tlv, true
}

// Save path: world_pool_collect serializes registered components directly into sf.components as binary TLV.
_ext_collect_component :: proc(desc: Component_Desc, comp: rawptr, sf: ^SceneFile) {
	tlv, ok := _ext_tlv_from(desc, comp)
	if !ok do return
	append(&sf.components, tlv)
}

// Load path: create pool instances for every component TLV record. Returns
// local_id -> handle (temp allocator). Records whose guid has no registered
// desc are STASHED verbatim on `s` (when given) instead of dropped — they
// re-emit byte-identically on save so a binary without that package can't
// destroy the data (Unity's missing-script behavior).
_scene_load_ext_components :: proc(sf: ^SceneFile, s: ^Scene = nil) -> map[Local_ID]Handle {
	w := ctx_world()
	out := make(map[Local_ID]Handle, context.temp_allocator)
	for v in sf.components {
		desc, ok := _ext_desc_for_tlv(v)
		if !ok {
			_stash_unknown_component(sf, s, v)
			continue
		}
		_world_ensure_ext_pool(w, desc)
		handle, ptr := world_pool_create(w, desc.type_key)
		if ptr == nil do continue
		if !_ext_tlv_into(desc, v, ptr) {
			// The type IS registered but the record won't parse into it
			// (corrupt/incompatible field). Dropping it silently loses data on
			// the next save — preserve it verbatim exactly like an unknown type.
			_, guid_str, _ := tlv_obj_get_type_guid(v)
			if guid_str == "" do guid_str = "?"
			log.errorf("[Scene] Component %s failed to parse into its registered type — preserved verbatim, not loaded", guid_str)
			world_pool_destroy(w, handle)
			_stash_unknown_component(sf, s, v)
			continue
		}
		base := cast(^CompData)ptr
		out[base.local_id] = handle
	}
	return out
}

// Preserve an unresolvable record verbatim: clone its binary TLV bytes plus the
// lid of the transform whose components list references it.
_stash_unknown_component :: proc(sf: ^SceneFile, s: ^Scene, tlv: Scene_TLV) {
	if s == nil || len(tlv) == 0 do return
	lid, lid_ok := tlv_obj_get_lid(tlv)
	if !lid_ok || lid == 0 do return
	for &tr in sf.transforms {
		for c in tr.components {
			if c.local_id != lid do continue
			guid_str, has_g := tlv_obj_get_string(tlv, EXT_TYPE_KEY)
			if !has_g do guid_str = "?"
			log.warningf("[Scene] Unknown component type %s (lid %d) — preserved, not loaded (package missing?)", guid_str, lid)
			append(&s.unknown_components, Unknown_Component{
				owner_lid = tr.local_id,
				local_id  = lid,
				tlv       = tlv_clone(tlv),
			})
			return
		}
	}
}

_ext_set_owner :: proc(w: ^World, h: Handle, owner: Transform_Handle) {
	ptr := world_pool_get(w, h)
	if ptr != nil do (cast(^CompData)ptr).owner = owner
}

_ext_resolve_refs :: proc(w: ^World, h: Handle, s: ^Scene, file_local: ^map[Local_ID]Handle = nil) {
	if !_type_key_valid(h.type_key) do return
	desc := component_registry[h.type_key]
	if desc.tid == nil do return
	ptr := world_pool_get(w, h)
	if ptr != nil do _resolve_refs_in_value(ptr, type_info_of(desc.tid), s, file_local)
}

// Remap support for scene paste/instantiate. Records round-trip directly through
// binary TLV -> typed temp instance -> ref remap -> binary TLV (zero JSON).
_Ext_Remap_Temp :: struct {
	desc:       Component_Desc,
	ptr:        rawptr,
	val:        ^Scene_TLV,
	is_raw_tlv: bool,
	new_lid:    Local_ID,
}

_scene_file_remap_ext_begin :: proc(sf: ^SceneFile, s: ^Scene, remap: ^map[Local_ID]Local_ID, mapper: proc(user: rawptr, old: Local_ID) -> Local_ID = nil, user: rawptr = nil) -> [dynamic]_Ext_Remap_Temp {
	_remap_raw_unknown_tlv :: proc(temps: ^[dynamic]_Ext_Remap_Temp, v: ^Scene_TLV, s: ^Scene, remap: ^map[Local_ID]Local_ID, mapper: proc(user: rawptr, old: Local_ID) -> Local_ID, user: rawptr) {
		new_id: Local_ID = 0
		old_lid, has_lid := tlv_obj_get_lid(v^)
		if has_lid && old_lid != 0 {
			new_id = _remap_new_id(s, mapper, user, old_lid)
			remap[old_lid] = new_id
		}
		// Defer patching own `local_id` until AFTER `tlv_remap_lids` in `_scene_file_remap_ext_finish`
		// so a newly minted `new_id` that collides with another old LID is never double-remapped.
		append(temps, _Ext_Remap_Temp{val = v, is_raw_tlv = true, new_lid = new_id})
	}
	temps := make([dynamic]_Ext_Remap_Temp, context.temp_allocator)
	for &v in sf.components {
		desc, ok := _ext_desc_for_tlv(v)
		if !ok {
			_remap_raw_unknown_tlv(&temps, &v, s, remap, mapper, user)
			continue
		}
		ti := type_info_of(desc.tid)
		ptr, aerr := mem.alloc(ti.size, ti.align) // zero-initialized
		if aerr != nil {
			_remap_raw_unknown_tlv(&temps, &v, s, remap, mapper, user)
			continue
		}
		if !_ext_tlv_into(desc, v, ptr) {
			_tlv_cleanup_partial(ptr, desc.tid, context.allocator)
			mem.free(ptr)
			_remap_raw_unknown_tlv(&temps, &v, s, remap, mapper, user)
			continue
		}
		base := cast(^CompData)ptr
		new_id := _remap_new_id(s, mapper, user, base.local_id)
		remap[base.local_id] = new_id
		base.local_id = new_id
		append(&temps, _Ext_Remap_Temp{desc = desc, ptr = ptr, val = &v})
	}
	return temps
}

_scene_file_remap_ext_finish :: proc(temps: [dynamic]_Ext_Remap_Temp, remap: ^map[Local_ID]Local_ID) {
	for &t in temps {
		if t.is_raw_tlv {
			if remapped, rok := tlv_remap_lids(t.val^, remap, context.allocator); rok {
				delete(t.val^)
				t.val^ = remapped
			}
			if t.new_lid != 0 {
				_, has_top := tlv_obj_get_field(t.val^, "local_id")
				lid_path := has_top ? "local_id" : "base.local_id"
				if patched, pok := tlv_obj_set_path(t.val^, lid_path, tlv_make_int(i64(t.new_lid), context.temp_allocator), context.allocator); pok {
					delete(t.val^)
					t.val^ = patched
				}
			}
			continue
		}
		_remap_refs_in_value(t.ptr, type_info_of(t.desc.tid), remap)
		if tlv, ok := _ext_tlv_from(t.desc, t.ptr); ok {
			delete(t.val^)
			t.val^ = tlv
		}
		_tlv_cleanup_partial(t.ptr, t.desc.tid, context.allocator)
		mem.free(t.ptr)
	}
	delete(temps)
}

// Called from generated scene_file_destroy.
_scene_file_destroy_ext :: proc(sf: ^SceneFile) {
	for c in sf.components {
		delete(c)
	}
	delete(sf.components)
}

// Rewrite each component TLV record through its registered type: decode into a
// zeroed temp struct (honoring reset defaults), then re-encode directly to TLV.
// The result has the SAME field set the LIVE struct produces on save, so an
// override diff of (normalized prefab base) vs (live content) never fires on
// fields the prefab file simply omitted. Zero JSON DOM allocation.
_normalize_component_records :: proc(raw: []byte, allocator := context.temp_allocator) -> ([]byte, bool) {
	prev := context.allocator
	context.allocator = context.temp_allocator
	defer context.allocator = prev

	sf: SceneFile
	if scene_file_unmarshal(raw, &sf) != nil do return nil, false

	for &rec in sf.components {
		desc, ok := _ext_desc_for_tlv(rec)
		if !ok do continue // unknown type: leave verbatim
		ti := type_info_of(desc.tid)
		ptr, aerr := mem.alloc(ti.size, ti.align) // zero, temp-allocated
		if aerr != nil do continue
		if !_ext_tlv_into(desc, rec, ptr) do continue // corrupt: leave verbatim
		nv, nok := _ext_tlv_from(desc, ptr, context.temp_allocator)
		if !nok do continue
		rec = nv
	}

	return scene_binary_encode(&sf, allocator)
}
