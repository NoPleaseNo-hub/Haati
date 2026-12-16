package engine

import "core:encoding/json"
import "core:encoding/uuid"
import "core:math/rand"
import "core:os"
import "core:fmt"
import "core:slice"
import "core:strings"
import "base:runtime"

// Walks `ptr` of type `ti` and, for every PPtr / Ref / Ref_Local / Owned found,
// resolves its `handle` from `local_id`.
//
// `file_local` is the id->handle table of the SceneFile the value was loaded
// from, when resolving happens at load time. Intra-file references MUST resolve
// against it, not the scene bimap: a nested prefab keeps its own local_id
// namespace (Unity resolves intra-prefab fileIDs the same way), and its ids are
// never registered in the host scene's bimap — a bimap lookup would either miss
// or, worse, silently bind to an unrelated host object with the same id. The
// bimap is the fallback for ids not present in the file (breadcrumb pegs).
// PPtr entries with a non-empty guid (cross-asset) are skipped — those are
// resolved separately at asset-resolve time.
_resolve_lid :: proc(s: ^Scene, file_local: ^map[Local_ID]Handle, lid: Local_ID) -> (Handle, bool) {
	if file_local != nil {
		if h, ok := file_local^[lid]; ok do return h, true
	}
	return bimap_get(&s.local_ids, lid)
}

// `only_unbound` restricts resolution to refs whose handle is not currently a
// live pool handle (zero, dead, or a synthetic breadcrumb placeholder). This is
// how the post-migration sweep stays namespace-safe: a ref that already holds a
// real handle was bound in its own file's namespace and must not be rebound via
// the host bimap (same-numbered lids across namespaces would mis-bind); a ref
// holding a placeholder is by definition breadcrumb-mediated and needs the
// migrated binding — regardless of which component owns it or how deep it sits.
//
// `authoritative` makes the serialized identity the single source of truth for
// the runtime handle: a local ref's handle is OVERWRITTEN — bound when the lid
// resolves, zeroed when the lid is 0 or unresolvable. Undo/redo applies need
// this: json.unmarshal writes only the fields present in the payload, so a
// stale handle from the pre-apply value survives underneath a cleared pptr
// (redo of "clear ref" left the field looking assigned). Load paths keep the
// default — freshly unmarshaled values have zero handles, and guid-bearing
// (cross-asset) refs are bound by asset resolution, not here.
// Generic reflection ref walker covering structs, pointers/unions (`Maybe(^T)`
// safe via `core.reflect_union_active_variant`), slices, dynamic arrays,
// fixed-capacity dynamic arrays, fixed arrays, enumerated arrays, and maps.
@(private)
_Ref_Visit_Kind :: enum u8 {
	PPtr,
	Ref,
	Ref_Local, // covers Ref_Local & Owned (identical memory layout)
}

@(private)
_Ref_Visitor :: #type proc(kind: _Ref_Visit_Kind, ptr: rawptr, user: rawptr)

@(private)
_walk_refs_in_value :: proc(
	ptr: rawptr,
	ti: ^runtime.Type_Info,
	visitor: _Ref_Visitor,
	user: rawptr,
	remap_for_hooks: ^map[Local_ID]Local_ID = nil,
) {
	if ptr == nil || ti == nil do return
	base := runtime.type_info_base(ti)
	if base == nil do return

	#partial switch info in base.variant {
	case ^runtime.Type_Info_Struct:
		tid := ti.id
		if hook, hooked := _ref_remap_hooks[tid]; hooked {
			if remap_for_hooks != nil do hook(ptr, remap_for_hooks)
			return
		}
		if tid == typeid_of(PPtr) {
			visitor(.PPtr, ptr, user)
			return
		}
		if tid == typeid_of(Ref) {
			visitor(.Ref, ptr, user)
			return
		}
		if tid == typeid_of(Ref_Local) || tid == typeid_of(Owned) {
			visitor(.Ref_Local, ptr, user)
			return
		}
		for i in 0 ..< int(info.field_count) {
			_walk_refs_in_value(rawptr(uintptr(ptr) + info.offsets[i]), info.types[i], visitor, user, remap_for_hooks)
		}

	case ^runtime.Type_Info_Union:
		vtid, is_nil := reflect_union_active_variant(ptr, info)
		if !is_nil && vtid != nil {
			_walk_refs_in_value(ptr, type_info_of(vtid), visitor, user, remap_for_hooks)
		}

	case ^runtime.Type_Info_Dynamic_Array:
		dyn := cast(^runtime.Raw_Dynamic_Array)ptr
		if dyn.data == nil || dyn.len == 0 do return
		for i in 0 ..< dyn.len {
			_walk_refs_in_value(rawptr(uintptr(dyn.data) + uintptr(i * info.elem_size)), info.elem, visitor, user, remap_for_hooks)
		}

	case ^runtime.Type_Info_Slice:
		sl := cast(^runtime.Raw_Slice)ptr
		if sl.data == nil || sl.len == 0 do return
		for i in 0 ..< sl.len {
			_walk_refs_in_value(rawptr(uintptr(sl.data) + uintptr(i * info.elem_size)), info.elem, visitor, user, remap_for_hooks)
		}

	case ^runtime.Type_Info_Fixed_Capacity_Dynamic_Array:
		n := (cast(^int)(uintptr(ptr) + info.len_offset))^
		if n < 0 || n > info.capacity do return
		for i in 0 ..< n {
			_walk_refs_in_value(rawptr(uintptr(ptr) + uintptr(i * info.elem_size)), info.elem, visitor, user, remap_for_hooks)
		}

	case ^runtime.Type_Info_Array:
		for i in 0 ..< info.count {
			_walk_refs_in_value(rawptr(uintptr(ptr) + uintptr(i * info.elem_size)), info.elem, visitor, user, remap_for_hooks)
		}

	case ^runtime.Type_Info_Enumerated_Array:
		for i in 0 ..< info.count {
			_walk_refs_in_value(rawptr(uintptr(ptr) + uintptr(i * info.elem_size)), info.elem, visitor, user, remap_for_hooks)
		}

	case ^runtime.Type_Info_Map:
		rm := cast(^runtime.Raw_Map)ptr
		if info.map_info == nil || rm.data == 0 || rm.len == 0 do return
		_, vs, hs, _, _ := runtime.map_kvh_data_dynamic(rm^, info.map_info)
		cap_n := uintptr(runtime.map_cap(rm^))
		for idx in uintptr(0) ..< cap_n {
			if runtime.map_hash_is_valid(hs[idx]) {
				vp := rawptr(runtime.map_cell_index_dynamic(vs, info.map_info.vs, idx))
				_walk_refs_in_value(vp, info.value, visitor, user, remap_for_hooks)
			}
		}
	}
}

_resolve_refs_in_value :: proc(ptr: rawptr, ti: ^runtime.Type_Info, s: ^Scene, file_local: ^map[Local_ID]Handle = nil, only_unbound := false, authoritative := false) {
	if ptr == nil || ti == nil || s == nil do return
	Ctx :: struct {
		s:             ^Scene,
		file_local:    ^map[Local_ID]Handle,
		only_unbound:  bool,
		authoritative: bool,
	}
	ctx := Ctx{s = s, file_local = file_local, only_unbound = only_unbound, authoritative = authoritative}
	_walk_refs_in_value(ptr, ti, proc(kind: _Ref_Visit_Kind, p: rawptr, u: rawptr) {
		c := cast(^Ctx)u
		#partial switch kind {
		case .Ref:
			ref := cast(^Ref)p
			if !asset_guid_is_empty(ref.pptr.guid) do return
			if ref.pptr.local_id != 0 {
				if c.only_unbound && world_pool_valid(ctx_world(), ref.handle) do return
				if h, ok := _resolve_lid(c.s, c.file_local, ref.pptr.local_id); ok {
					ref.handle = h
				} else if c.authoritative {
					ref.handle = {}
				}
			} else if c.authoritative {
				ref.handle = {}
			}
		case .Ref_Local:
			rl := cast(^Ref_Local)p
			if rl.local_id != 0 {
				if c.only_unbound && world_pool_valid(ctx_world(), rl.handle) do return
				if h, ok := _resolve_lid(c.s, c.file_local, rl.local_id); ok {
					rl.handle = h
				} else if c.authoritative {
					rl.handle = {}
				}
			} else if c.authoritative {
				rl.handle = {}
			}
		}
	}, &ctx)
}

_rewrite_handle_refs_in_value :: proc(ptr: rawptr, ti: ^runtime.Type_Info, old_h: Handle, new_h: Handle) {
	if ptr == nil || ti == nil do return
	Ctx :: struct { old_h, new_h: Handle }
	ctx := Ctx{old_h = old_h, new_h = new_h}
	_walk_refs_in_value(ptr, ti, proc(kind: _Ref_Visit_Kind, p: rawptr, u: rawptr) {
		c := cast(^Ctx)u
		#partial switch kind {
		case .Ref:
			ref := cast(^Ref)p
			if ref.handle == c.old_h do ref.handle = c.new_h
		case .Ref_Local:
			rl := cast(^Ref_Local)p
			if rl.handle == c.old_h do rl.handle = c.new_h
		}
	}, &ctx)
}

// New lid for a record during a SceneFile remap: the mapper decides (projection
// into / out of an instance namespace), or the scene counter mints one (paste).
_remap_new_id :: proc(s: ^Scene, mapper: proc(user: rawptr, old: Local_ID) -> Local_ID, user: rawptr, old: Local_ID) -> Local_ID {
	if mapper != nil do return mapper(user, old)
	return scene_new_lid(s)
}

Ref_Remap_Hook :: proc(ptr: rawptr, remap: ^map[Local_ID]Local_ID)

@(private) _ref_remap_hooks: map[typeid]Ref_Remap_Hook

@(init)
_ref_remap_hooks_init :: proc "contextless" () {
	context = runtime.default_context()
	_ref_remap_hooks = make(map[typeid]Ref_Remap_Hook, runtime.default_allocator())
}

register_ref_remap_hook :: proc(tid: typeid, hook: Ref_Remap_Hook) {
	context.allocator = runtime.default_allocator()
	_ref_remap_hooks[tid] = hook
}

_remap_refs_in_value :: proc(ptr: rawptr, ti: ^runtime.Type_Info, remap: ^map[Local_ID]Local_ID) {
	if ptr == nil || ti == nil || remap == nil do return
	_walk_refs_in_value(ptr, ti, proc(kind: _Ref_Visit_Kind, p: rawptr, u: rawptr) {
		rm := cast(^map[Local_ID]Local_ID)u
		// Only SCENE-INTERNAL references remap (guid empty); cross-asset PPtrs
		// point into another asset's namespace (mesh parts, sub-assets).
		switch kind {
		case .PPtr:
			pptr := cast(^PPtr)p
			if pptr.local_id != 0 && asset_guid_is_empty(pptr.guid) {
				if new_id, ok := rm^[pptr.local_id]; ok do pptr.local_id = new_id
			}
		case .Ref:
			ref := cast(^Ref)p
			if ref.pptr.local_id != 0 && asset_guid_is_empty(ref.pptr.guid) {
				if new_id, ok := rm^[ref.pptr.local_id]; ok do ref.pptr.local_id = new_id
			}
		case .Ref_Local:
			rl := cast(^Ref_Local)p
			if rl.local_id != 0 {
				if new_id, ok := rm^[rl.local_id]; ok do rl.local_id = new_id
			}
		}
	}, remap, remap)
}

_collect_transform_tree :: proc(w: ^World, tH: Transform_Handle, sf: ^SceneFile) {
	t := pool_get(&w.transforms, Handle(tH))
	if t == nil do return
	if t.nested_owned do return

	// When `tH` hosts a native NestedScene, additions already recorded on that
	// NestedScene (`added_components` / `added_objects`) are serialized inside
	// the NS record — skip re-emitting them directly on the host transform or
	// reload would instantiate a second duplicate copy.
	host_ns: ^NestedScene
	if t.scene != nil {
		if cand := scene_find_nested_scene_for_host(t.scene, tH); cand != nil && cand.expand_parent == {} {
			host_ns = cand
		}
	}
	_host_has_added_comp :: proc(ns: ^NestedScene, lid: Local_ID) -> bool {
		if ns == nil do return false
		src := lid
		if mapped, ok := ns.source_of_inst[lid]; ok do src = mapped
		for ac in ns.added_components {
			if ac.local_id == lid || ac.local_id == src do return true
		}
		return false
	}
	_host_has_added_obj :: proc(ns: ^NestedScene, lid: Local_ID) -> bool {
		if ns == nil do return false
		src := lid
		if mapped, ok := ns.source_of_inst[lid]; ok do src = mapped
		for ao in ns.added_objects {
			if ao.local_id == lid || ao.local_id == src do return true
		}
		return false
	}

	t_copy := t^
	t_copy.name = strings.clone(t.name)
	t_copy.children = make([dynamic]Ref, 0, len(t.children))
	for child in t.children {
		ct := pool_get(&w.transforms, child.handle)
		if ct != nil && (ct.nested_owned || _host_has_added_obj(host_ns, ct.local_id)) do continue
		append(&t_copy.children, child)
	}
	t_copy.components = make([dynamic]Owned, 0, len(t.components))
	for c in t.components {
		if c.handle.type_key == INVALID_TYPE_KEY do continue
		raw := world_pool_get(w, c.handle)
		if raw != nil {
			base := cast(^CompData)raw
			if base.nested_owned || _host_has_added_comp(host_ns, base.local_id) do continue
		}
		append(&t_copy.components, c)
	}
	append(&sf.transforms, t_copy)

	for &c in t.components {
		if c.handle.type_key == INVALID_TYPE_KEY do continue
		raw := world_pool_get(w, c.handle)
		if raw != nil {
			base := cast(^CompData)raw
			if base.nested_owned || _host_has_added_comp(host_ns, base.local_id) do continue
		}
		world_pool_collect(w, c.handle, sf)
	}

	for child in t.children {
		ct := pool_get(&w.transforms, child.handle)
		if ct != nil && (ct.nested_owned || _host_has_added_obj(host_ns, ct.local_id)) do continue
		_collect_transform_tree(w, Transform_Handle(child.handle), sf)
	}
}

// Walks a variant's resolved root subtree and collects only the variant's OWN
// added content — non-nested-owned transforms grafted under the (nested-owned)
// base content. Each such transform's serialized parent lid is rewritten to its
// nearest nested-owned ancestor's lid (the base namespace lid), so that on
// reload the addition grafts back under the materialized base.
// `root_subst` remaps the synthesized placeholder root's runtime lid to the
// base root SOURCE lid that is written as sf.root, so additions parented at the
// placeholder serialize with a parent lid that reload can graft against.
_collect_variant_added_subtree :: proc(w: ^World, tH: Transform_Handle, sf: ^SceneFile, root_tH: Transform_Handle, root_subst: Local_ID) {
	t := pool_get(&w.transforms, Handle(tH))
	if t == nil do return
	// Stop at inner nested prefab hosts: additions parented inside inner prefabs
	// are captured as deep `Added_Object` records on the root NS by
	// `_capture_object_edits`, so emitting them into `sf.transforms` too would double-record.
	if tH != root_tH && t.scene != nil {
		if owning := scene_find_nested_scene_for_host(t.scene, tH); owning != nil && !nested_scene_is_root_variant(t.scene, owning) {
			return
		}
	}
	// The parent lid additions should serialize with: the base-namespace source
	// lid for the placeholder root, else the ancestor's own (base-namespace) lid.
	parent_lid := tH == root_tH ? root_subst : t.local_id
	for child in t.children {
		ct := pool_get(&w.transforms, child.handle)
		if ct == nil do continue
		if ct.nested_owned {
			// Stay within the base subtree looking for added (non-owned) content.
			_collect_variant_added_subtree(w, Transform_Handle(child.handle), sf, root_tH, root_subst)
			continue
		}
		// Non-nested-owned child of a nested-owned ancestor → variant addition.
		// Collect its (non-owned) subtree, then pin its parent lid to the base
		// ancestor so the graft is reconstructable on load.
		before := len(sf.transforms)
		_collect_transform_tree(w, Transform_Handle(child.handle), sf)
		for i in before..<len(sf.transforms) {
			if sf.transforms[i].local_id == ct.local_id {
				sf.transforms[i].parent = Ref{ pptr = PPtr{local_id = parent_lid} }
				break
			}
		}
	}
}

// Walks the nested-owned subtree for override capture. `outer_ns` is the
// NestedScene we're capturing for; `outer_host` is the live transform it
// resolves to. Items belonging to a *different* NS (inner prefabs nested under
// this one) live in their own namespace and would collide with the outer
// prefab's local_ids during diff (see Unity's PrefabInstance/m_Modifications
// model — overrides only address items in the immediate prefab). When we hit
// such a boundary we still serialize the host transform itself (it is the
// outer prefab's content), but stop pulling in its components and children.
_collect_nested_owned_subtree :: proc(
	w: ^World,
	tH: Transform_Handle,
	sf: ^SceneFile,
	root_local_id_override: Local_ID = 0,
	outer_ns: ^NestedScene = nil,
	outer_host: Transform_Handle = {},
) {
	t := pool_get(&w.transforms, Handle(tH))
	if t == nil do return

	is_inner_boundary := false
	if outer_ns != nil && tH != outer_host {
		owning := scene_find_nested_scene_for_host(t.scene, tH)
		if owning != nil && owning != outer_ns do is_inner_boundary = true
	}

	t_copy := t^
	if root_local_id_override != 0 do t_copy.local_id = root_local_id_override
	t_copy.name = strings.clone(t.name)
	t_copy.children = make([dynamic]Ref, 0, len(t.children))
	if !is_inner_boundary {
		for child in t.children {
			ct := pool_get(&w.transforms, child.handle)
			if ct != nil do append(&t_copy.children, child)
		}
	}
	// Nested-owned components are the instance's prefab content. NON-owned
	// components on nested-owned content are host ADDITIONS — they are
	// collected too, so override capture can see them and record them as
	// added_components (docs/NestedPrefabs.md); without them the working copy
	// would look identical to the prefab and the addition would be lost.
	t_copy.components = make([dynamic]Owned, 0, len(t.components))
	if !is_inner_boundary {
		for c in t.components {
			if c.handle.type_key == INVALID_TYPE_KEY do continue
			raw := world_pool_get(w, c.handle)
			if raw != nil do append(&t_copy.components, c)
		}
	}
	append(&sf.transforms, t_copy)

	if is_inner_boundary do return

	for &c in t.components {
		if c.handle.type_key == INVALID_TYPE_KEY do continue
		raw := world_pool_get(w, c.handle)
		if raw == nil do continue
		world_pool_collect(w, c.handle, sf)
	}

	for child in t.children {
		ct := pool_get(&w.transforms, child.handle)
		if ct != nil && ct.nested_owned {
			_collect_nested_owned_subtree(w, Transform_Handle(child.handle), sf, 0, outer_ns, outer_host)
		}
	}
}

// Computes the prefab-chain baked base for `ns`: starting from `ns.source_prefab`'s
// raw, applies each prefab in the chain's NS-for-this-child overrides in order
// (outermost-first), producing the bytes that represent "what `ns` looks like
// before any root-scene overrides are applied." Caller owns the returned bytes
// when ok is true.
//
// For native NS (expand_parent == {}) this is just the prefab raw — no chain.
// For depth-N inner NS, walks N levels of outer prefab files.
// Package-visible wrapper so nested_scene_revert_override can reuse this exact
// baseline (capture and revert then agree on what "before overrides" means).
chain_baked_base_for_ns :: proc(s: ^Scene, ns: ^NestedScene) -> ([]byte, bool) {
	return _chain_baked_base_for_ns(s, ns)
}

@(private = "file")
_chain_baked_base_for_ns :: proc(s: ^Scene, ns: ^NestedScene) -> ([]byte, bool) {
	if s == nil || ns == nil do return nil, false

	// Baseline = the prefab RESOLVED (variant inheritance flattened: base +
	// the variant's own overrides + additions). For a flat prefab this is its
	// raw bytes. Using raw here would diff against an unresolved variant file
	// and lose overrides on nested-variant content.
	prefab_raw, owned := _prefab_resolved_bytes(ns.source_prefab)
	if prefab_raw == nil do return nil, false
	defer if owned do delete(prefab_raw)

	clone_raw :: proc(src: []byte) -> []byte {
		out := make([]byte, len(src))
		copy(out, src)
		return out
	}

	if ns.expand_parent == {} {
		return clone_raw(prefab_raw), true
	}

	// Build the chain of (outer_prefab_guid, transform_parent_in_outer) hops
	// from `ns` outward to root, then walk in reverse (outermost-first) and at
	// each level apply that level's outer prefab's NS-for-(next inner)
	// overrides to the next prefab raw. The final result is `ns.source_prefab`
	// raw with every level's overrides on top.
	// The hop identifies the child NS's RECORD IN THE OUTER FILE by its
	// file-stable lid (local_id_in_parent) — runtime metadata like
	// transform_parent is projected into the host namespace and no longer
	// matches file values.
	Hop :: struct { outer_guid: Asset_GUID, child_guid: Asset_GUID, child_ns_file_lid: Local_ID }
	hops := make([dynamic]Hop, 0, 4, context.temp_allocator)

	cur := ns
	for _ in 0 ..< 64 {
		ep := cur.expand_parent
		if ep == {} do break
		outer := scene_find_nested_scene_for_host(s, ep)
		if outer == nil do return nil, false
		append(&hops, Hop{
			outer_guid        = outer.source_prefab,
			child_guid        = cur.source_prefab,
			child_ns_file_lid = _ns_projection_key(cur),
		})
		cur = outer
	}

	// Walk hops in reverse (outermost-first). Carry both shallow and deep edits
	// (field overrides + structural edits) down the chain so deep overrides from
	// outer prefabs or variants bake cleanly into the leaf baseline.
	cur_raw := prefab_raw
	cur_owns := false
	has_baked_outer := false
	ok_ret := false
	defer if !ok_ret && cur_owns do delete(cur_raw)

	carried_ovs := make([dynamic]Override, 0, 4, context.temp_allocator)
	carried_rc  := make([dynamic]Removed_Component, 0, 4, context.temp_allocator)
	carried_ac  := make([dynamic]Added_Component, 0, 4, context.temp_allocator)
	carried_ro  := make([dynamic]Removed_Object, 0, 4, context.temp_allocator)
	carried_ao  := make([dynamic]Added_Object, 0, 4, context.temp_allocator)

	for i := len(hops) - 1; i >= 0; i -= 1 {
		hop := hops[i]
		outer_copy: []byte
		if has_baked_outer {
			// `cur_raw` already holds `hop.outer_guid` with all enclosing hops' overrides baked in!
			outer_copy = make([]byte, len(cur_raw), context.temp_allocator)
			copy(outer_copy, cur_raw)
		} else {
			// Outermost hop: read RESOLVED outer bytes (flattening any outer variant inheritance).
			outer_raw, outer_owned := _prefab_resolved_bytes(hop.outer_guid)
			if outer_raw == nil do return nil, false
			outer_copy = make([]byte, len(outer_raw), context.temp_allocator)
			copy(outer_copy, outer_raw)
			if outer_owned do delete(outer_raw)
		}
		outer_sf: SceneFile
		if scene_file_unmarshal(outer_copy, &outer_sf) != nil do return nil, false

		level_ovs := make([dynamic]Override, 0, len(carried_ovs) + 4, context.temp_allocator)
		level_rc  := make([dynamic]Removed_Component, 0, len(carried_rc), context.temp_allocator)
		level_ac  := make([dynamic]Added_Component, 0, len(carried_ac), context.temp_allocator)
		level_ro  := make([dynamic]Removed_Object, 0, len(carried_ro), context.temp_allocator)
		level_ao  := make([dynamic]Added_Object, 0, len(carried_ao), context.temp_allocator)

		for &m in outer_sf.nested_scenes {
			if m.source_prefab != hop.child_guid do continue
			if m.local_id != hop.child_ns_file_lid do continue
			for &ov in m.overrides {
				append(&level_ovs, Override{
					target        = ov.target,
					property_path = strings.clone(ov.property_path, context.temp_allocator),
					value         = tlv_clone(ov.value, context.temp_allocator),
				})
			}
			for rc in m.removed_components do append(&level_rc, rc)
			for &ac in m.added_components {
				append(&level_ac, Added_Component{
					owner     = ac.owner,
					local_id  = ac.local_id,
					type_guid = strings.clone(ac.type_guid, context.temp_allocator),
					data      = slice.clone(ac.data, context.temp_allocator),
				})
			}
			for ro in m.removed_objects do append(&level_ro, ro)
			for &ao in m.added_objects {
				append(&level_ao, Added_Object{
					parent   = ao.parent,
					local_id = ao.local_id,
					data     = slice.clone(ao.data, context.temp_allocator),
				})
			}
			break
		}
		// Outer enclosing layers' deep edits unproject through this hop and override inner records.
		for ov in carried_ovs {
			unp := ov
			unp.target.local_id = local_id_unproject(hop.child_ns_file_lid, ov.target.local_id)
			append(&level_ovs, unp)
		}
		for rc in carried_rc {
			unp := rc
			unp.target.local_id = local_id_unproject(hop.child_ns_file_lid, rc.target.local_id)
			append(&level_rc, unp)
		}
		for ac in carried_ac {
			unp := ac
			unp.owner.local_id = local_id_unproject(hop.child_ns_file_lid, ac.owner.local_id)
			append(&level_ac, unp)
		}
		for ro in carried_ro {
			unp := ro
			unp.target.local_id = local_id_unproject(hop.child_ns_file_lid, ro.target.local_id)
			append(&level_ro, unp)
		}
		for ao in carried_ao {
			unp := ao
			unp.parent.local_id = local_id_unproject(hop.child_ns_file_lid, ao.parent.local_id)
			append(&level_ao, unp)
		}
		scene_file_destroy(&outer_sf)

		// Resolve the child prefab (flattening variant inheritance) before applying
		// this level's shallow edits; carry deeper edits forward to the next hop.
		child_raw, child_owns := _prefab_resolved_bytes(hop.child_guid)
		if child_raw == nil do return nil, false

		field_baked := nested_scene_apply_overrides(child_raw, level_ovs[:], hop.child_guid)
		field_owns := raw_data(field_baked) != raw_data(child_raw)
		struct_baked := nested_scene_apply_component_edits(
			field_baked, level_rc[:], level_ac[:], hop.child_guid, level_ro[:], level_ao[:])
		struct_owns := raw_data(struct_baked) != raw_data(field_baked)

		next_buf: []byte
		if struct_owns {
			next_buf = struct_baked
			if field_owns do delete(field_baked)
		} else if field_owns {
			next_buf = field_baked
		} else {
			next_buf = clone_raw(child_raw)
		}
		if child_owns do delete(child_raw)

		clear(&carried_ovs)
		for ov in level_ovs {
			if ov.target.guid != hop.child_guid && !asset_guid_is_empty(ov.target.guid) do append(&carried_ovs, ov)
		}
		clear(&carried_rc)
		for rc in level_rc {
			if rc.target.guid != hop.child_guid && !asset_guid_is_empty(rc.target.guid) do append(&carried_rc, rc)
		}
		clear(&carried_ac)
		for ac in level_ac {
			if ac.owner.guid != hop.child_guid && !asset_guid_is_empty(ac.owner.guid) do append(&carried_ac, ac)
		}
		clear(&carried_ro)
		for ro in level_ro {
			if ro.target.guid != hop.child_guid && !asset_guid_is_empty(ro.target.guid) do append(&carried_ro, ro)
		}
		clear(&carried_ao)
		for ao in level_ao {
			if ao.parent.guid != hop.child_guid && !asset_guid_is_empty(ao.parent.guid) do append(&carried_ao, ao)
		}

		if cur_owns do delete(cur_raw)
		cur_raw = next_buf
		cur_owns = true
		has_baked_outer = true
	}

	ok_ret = true
	if !cur_owns do return clone_raw(cur_raw), true
	return cur_raw, true
}

// Captures root-scene overrides for `ns` directly into the open scene's root
// native NS. Diffs `ns`'s prefab-chain-baked base against the live
// nested-owned subtree; each resulting (target, property_path, value) is
// emitted onto the **native** NS that owns this chain (with target rewritten
// to a breadcrumb local_id when `ns` is an inner NS, or kept as the prefab
// lid when `ns` IS native). Inner-NS records never accumulate overrides under
// this design — they are runtime artifacts only.
//
// Caller is responsible for clearing native_ns.overrides BEFORE the first
// call across all NS records, and for clearing every NS's overrides AFTER
// (the inner ones must end up empty so resolve and serialization see a
// consistent picture).
// Un-projects a collected working SceneFile's lids in-place through `m`
// (live composed lids -> source prefab namespace) directly on typed transforms
// and binary TLV component blobs — zero JSON marshal/parse round-trips.
@(private = "file")
_sf_remap_work_lids :: proc(sf: ^SceneFile, m: ^map[Local_ID]Local_ID) {
	if sf == nil || m == nil || len(m^) == 0 do return
	if src, ok := m^[sf.root]; ok do sf.root = src
	for &tr in sf.transforms {
		if src, ok := m^[tr.local_id]; ok do tr.local_id = src
		if asset_guid_is_empty(tr.parent.pptr.guid) {
			if src, ok := m^[tr.parent.pptr.local_id]; ok do tr.parent.pptr.local_id = src
		}
		for &ch in tr.children {
			if asset_guid_is_empty(ch.pptr.guid) {
				if src, ok := m^[ch.pptr.local_id]; ok do ch.pptr.local_id = src
			}
		}
		for &c in tr.components {
			if src, ok := m^[c.local_id]; ok do c.local_id = src
		}
	}
	for &comp in sf.components {
		if remapped, rok := tlv_remap_lids(comp, m); rok {
			delete(comp)
			comp = remapped
		}
	}
}

_capture_overrides_to_native :: proc(s: ^Scene, ns: ^NestedScene) -> bool {
	w := ctx_world()
	if ns.source_prefab == (Asset_GUID{}) do return false

	host_tH := nested_scene_resolve_host_handle(s, ns)
	if host_tH == {} do return false
	host_t := pool_get(&w.transforms, Handle(host_tH))
	if host_t == nil do return false

	// Resolved prefab bytes (variant inheritance flattened) — used for the base
	// root id and the missing-target cleanup, both of which must see the
	// variant's full resolved lid set, not the raw variant file.
	prefab_raw, prefab_raw_owned := _prefab_resolved_bytes(ns.source_prefab)
	if prefab_raw == nil do return false
	defer if prefab_raw_owned do delete(prefab_raw)

	prefab_root_id: Local_ID
	{
		prefab_copy := make([]byte, len(prefab_raw), context.temp_allocator)
		copy(prefab_copy, prefab_raw)
		base_sf: SceneFile
		if scene_file_unmarshal(prefab_copy, &base_sf) == nil {
			prefab_root_id = base_sf.root
			scene_file_destroy(&base_sf)
		}
	}

	work_sf := SceneFile{schema_version = SCENE_SCHEMA_VERSION}
	work_sf.root = prefab_root_id != 0 ? prefab_root_id : host_t.local_id
	_collect_nested_owned_subtree(w, host_tH, &work_sf, prefab_root_id, ns, host_tH)
	defer scene_file_destroy_shallow(&work_sf)

	// The live instance carries composed instance lids; the diff baseline is
	// the prefab file — un-project the working SceneFile directly to source namespace.
	_sf_remap_work_lids(&work_sf, &ns.source_of_inst)
	work_raw, wok := scene_binary_encode(&work_sf)
	if !wok {
		fmt.printf("[Scene] Failed to encode working copy for override capture\n")
		return false
	}
	defer delete(work_raw)

	base_raw, ok := _chain_baked_base_for_ns(s, ns)
	if !ok do return false
	defer delete(base_raw)

	// Normalize the prefab base's component records to the live struct field
	// set: a prefab authored before a component gained a field omits that key,
	// but the live content always serializes it — without this, an unchanged
	// save captures every such field as a spurious override.
	diff_base := base_raw
	if normalized, nok := _normalize_component_records(base_raw); nok do diff_base = normalized

	diff := nested_scene_diff_overrides(diff_base, work_raw, ns.source_prefab)
	defer {
		// `diff` ownership is transferred into native_ns.overrides (or freed if
		// any entries are skipped); destroy the dynamic-array shell at end.
		delete(diff)
	}

	_drop_overrides_with_missing_targets(&diff, base_raw)

	// Locate the native NS that owns the override list. Inner NSs aren't
	// persisted — overrides on them flow up to the enclosing native NS as
	// breadcrumb-keyed deep overrides.
	native_ns: ^NestedScene = ns
	if ns.expand_parent != {} {
		_, nat_ns, chok := _inner_chain_to_native(s, ns)
		if !chok || nat_ns == nil {
			for &ov in diff {
				delete(ov.property_path)
				delete(ov.value)
			}
			return false
		}
		native_ns = nat_ns
	}

	// Pre-compute the inner-NS chain for projection. Top-down: chain[0] is the
	// outermost inner NS's local_id_in_parent (immediately under native_ns),
	// chain[last] is `ns`'s. Empty when ns IS native (shallow case).
	chain_lids: [dynamic]Local_ID
	if ns.expand_parent != {} {
		ch, _, chok := _inner_chain_lids_to_native(s, ns)
		if !chok {
			for &ov in diff {
				delete(ov.property_path)
				delete(ov.value)
			}
			return false
		}
		chain_lids = ch
	}

	for &ov in diff {
		// Diff stamped target = (ns.source_prefab, lid_in_inner_prefab).
		// For native NSs (no chain) this is the final shape. For inner NSs we
		// project lid_in_inner_prefab up through each enclosing inner NS's
		// local_id_in_parent so same-prefab-instantiated-twice produces
		// distinct projections; target.guid stays as `ns.source_prefab` (the
		// deepest prefab the field lives in, regardless of chain depth).
		final_target := ov.target
		if ns.expand_parent != {} {
			projected := ov.target.local_id
			for i := len(chain_lids) - 1; i >= 0; i -= 1 {
				projected = local_id_project(chain_lids[i], projected)
			}
			final_target.local_id = projected
		}

		// Append on native NS, deduping (target, property_path).
		dup := false
		for &existing in native_ns.overrides {
			if pptr_equals(existing.target, final_target) && existing.property_path == ov.property_path {
				dup = true
				break
			}
		}
		if dup {
			delete(ov.property_path)
			delete(ov.value)
			continue
		}
		append(&native_ns.overrides, Override{
			target        = final_target,
			property_path = ov.property_path,
			value         = ov.value,
		})
	}

	// Structural component edits: components the instance lost or gained
	// relative to its prefab. Same baseline and working copy the field diff
	// used, so the two stay consistent by construction.
	_capture_component_edits(s, ns, native_ns, diff_base, work_raw, chain_lids[:])
	_capture_object_edits(s, ns, native_ns, chain_lids[:])
	return true
}

// The instance's component sets, read from the LIVE world rather than from
// serialized text. Whether a component is prefab content is a live fact
// (`CompData.nested_owned`); JSON lid matching cannot substitute, because a
// component owned by a DEEPER nesting level un-projects with that level's
// table, not the level being captured, and would read as an unmatched — i.e.
// added — row. This is our equivalent of Unity answering the same question
// from the object's own m_CorrespondingSourceObject.
//
// Temp-allocated.
@(private = "file")
_live_added_components :: proc(s: ^Scene, ns: ^NestedScene) -> map[Local_ID]bool {
	added := make(map[Local_ID]bool, 0, context.temp_allocator)
	w := ctx_world()
	host_tH := nested_scene_resolve_host_handle(s, ns)
	if host_tH == {} do return added

	_walk :: proc(w: ^World, s: ^Scene, ns: ^NestedScene, tH: Transform_Handle, out: ^map[Local_ID]bool, is_root: bool) {
		t := pool_get(&w.transforms, Handle(tH))
		if t == nil do return
		if !is_root {
			if owning := scene_find_nested_scene_for_host(s, tH); owning != nil && owning != ns {
				return
			}
		}
		if is_root || t.nested_owned {
			for comp in t.components {
				if comp.handle.type_key == INVALID_TYPE_KEY do continue
				raw := world_pool_get(w, comp.handle)
				if raw == nil do continue
				base := cast(^CompData)raw
				if !base.nested_owned {
					// Match `_sf_remap_work_lids`: map composed live lids back to
					// source namespace so reloaded additions survive Save #2+.
					src_lid := base.local_id
					if mapped, has_src := ns.source_of_inst[base.local_id]; has_src {
						src_lid = mapped
					}
					out^[src_lid] = true
				}
			}
		}
		for child in t.children {
			ct := pool_get(&w.transforms, child.handle)
			if ct != nil && ct.nested_owned {
				_walk(w, s, ns, Transform_Handle(child.handle), out, false)
			}
		}
	}
	_walk(w, s, ns, host_tH, &added, true)
	return added
}

// Roots of host-added subtrees DIRECTLY owned by `ns` — a non-owned transform
// whose parent is a transform in THIS instance's content.
//
// Ownership comes from `ns.source_of_inst`, which maps this instance's live
// composed lids to the source lids in its own prefab file. That table is the
// authoritative one-level oracle: a live transform's lid is a key in exactly
// the NS that owns it, never an outer one. (scene_find_nested_scene_for_host
// is NOT usable here — its own doc-comment notes it takes the first fuzzy lid
// match and cross-matches look-alike lids across variant namespaces, which is
// what attributed one added subtree to two levels.)
//
// Each NS reports only what IT directly owns, so an addition is attributed to
// exactly one level and counted once. Depth is handled by the caller, which
// projects the parent lid up the inner-NS chain onto the enclosing native NS —
// Unity keeps the record in the file containing the instance and addresses a
// deep parent by a composed fileID, rather than writing into the source prefab.
@(private = "file")
_live_added_objects :: proc(s: ^Scene, ns: ^NestedScene) -> (added: [dynamic]Transform_Handle) {
	added = make([dynamic]Transform_Handle, context.temp_allocator)
	w := ctx_world()
	host_tH := nested_scene_resolve_host_handle(s, ns)
	if host_tH == {} do return

	// Every live transform this instance owns, plus the host itself (the
	// absorbed prefab root, whose lid is the host's, not a composed one).
	owned := make(map[Local_ID]bool, 0, context.temp_allocator)
	for inst_lid in ns.source_of_inst do owned[inst_lid] = true
	if ht := pool_get(&w.transforms, Handle(host_tH)); ht != nil do owned[ht.local_id] = true

	it := pool_iterator(&w.transforms)
	for t, h in pool_next(&it) {
		if t.scene != s do continue
		if t.nested_owned do continue // prefab content, not an addition
		pt := pool_get(&w.transforms, t.parent.handle)
		if pt == nil do continue
		// A child of another host-added (`!pt.nested_owned`) transform belongs to
		// that addition's subtree, NOT a second Added_Object root — even when its
		// parent's lid was projected into `ns.source_of_inst` during resolve!
		if !pt.nested_owned && t.parent.handle != Handle(host_tH) do continue
		if !(pt.local_id in owned) do continue // parent isn't this instance's content
		h := h
		h.type_key = .Transform
		append(&added, Transform_Handle(h))
	}
	return
}

// Records added objects for `ns` onto the enclosing NATIVE NS.
//
// Unity records an addition in the file that CONTAINS the instance — the scene
// or outer prefab holding the PrefabInstance, never the source prefab. That
// holds at any depth: a modification targeting an object inside a prefab nested
// within the instance still lives in the outer file, addressed by a COMPOSED
// fileID, (nested_PrefabInstance_fileID ^ object_fileID) & mask. Our
// local_id_project is that same XOR fold, so a deep addition projects up the
// inner-NS chain exactly as field overrides and component edits already do.
//
// Inner NS records are themselves never persisted, so an addition parented to
// inner content is written to the native NS with a projected parent lid, and
// _find_descendant_ns_by_projection decodes it back at resolve.
@(private = "package")
_capture_object_edits :: proc(s: ^Scene, ns: ^NestedScene, native_ns: ^NestedScene, chain_lids: []Local_ID) {
	// A ROOT VARIANT's additions are written by the variant save path
	// (_collect_variant_added_subtree); capturing here would double-record.
	if nested_scene_is_root_variant(s, ns) do return
	if native_ns == nil do return

	w := ctx_world()
	for root_tH in _live_added_objects(s, ns) {
		rt := pool_get(&w.transforms, Handle(root_tH))
		if rt == nil do continue
		pt := pool_get(&w.transforms, rt.parent.handle)
		if pt == nil do continue

		// Live composed lid -> this prefab's own source lid. The host itself
		// stands in for the absorbed prefab root, whose source lid is
		// ns.source_root_id.
		src_parent_lid, has_src := ns.source_of_inst[pt.local_id]
		if !has_src {
			host_tH := nested_scene_resolve_host_handle(s, ns)
			if host_tH != {} && Handle(host_tH) == rt.parent.handle && ns.source_root_id != 0 {
				src_parent_lid = ns.source_root_id
			} else {
				continue
			}
		}

		// Fold through each enclosing inner NS so the address is meaningful in
		// the native NS's file (empty chain for a native ns == unchanged).
		parent_lid := src_parent_lid
		for i := len(chain_lids) - 1; i >= 0; i -= 1 {
			parent_lid = local_id_project(chain_lids[i], parent_lid)
		}
		parent_guid := ns.source_prefab

		orig_lid := rt.local_id
		if mapped, has_orig := ns.source_of_inst[rt.local_id]; has_orig {
			orig_lid = mapped
		}

		frag := SceneFile{schema_version = SCENE_SCHEMA_VERSION}
		frag.root = rt.local_id
		_collect_transform_tree(w, root_tH, &frag)
		defer scene_file_destroy_shallow(&frag)
		// Un-project composed live lids back to pre-composition authored lids so
		// Save #2 -> Reload #2 is idempotent and never double-composes or breaks Refs.
		_sf_remap_work_lids(&frag, &ns.source_of_inst)
		frag.root = orig_lid
		bytes, bok := scene_binary_encode(&frag)
		if !bok do continue

		updated := false
		for &existing in native_ns.added_objects {
			if existing.local_id == orig_lid {
				delete(existing.data)
				existing.parent = PPtr{guid = parent_guid, local_id = parent_lid}
				existing.data   = bytes
				updated = true
				break
			}
		}
		if updated do continue
		append(&native_ns.added_objects, Added_Object{
			parent   = PPtr{guid = parent_guid, local_id = parent_lid},
			local_id = orig_lid,
			data     = bytes,
		})
	}
}

// Records removed/added components onto `native_ns`, projecting targets up the
// inner-NS chain exactly as field overrides are projected.
@(private = "file")
_capture_component_edits :: proc(
	s: ^Scene,
	ns: ^NestedScene,
	native_ns: ^NestedScene,
	base_raw, work_raw: []byte,
	chain_lids: []Local_ID,
) {
	live_added := _live_added_components(s, ns)
	removed, added, ok := nested_scene_diff_component_sets(base_raw, work_raw, ns.source_prefab, &live_added)
	if !ok do return

	project :: proc(lid: Local_ID, chain: []Local_ID) -> Local_ID {
		out := lid
		for i := len(chain) - 1; i >= 0; i -= 1 {
			out = local_id_project(chain[i], out)
		}
		return out
	}

	for rc in removed {
		target := rc.target
		target.local_id = project(target.local_id, chain_lids)
		dup := false
		for existing in native_ns.removed_components {
			if pptr_equals(existing.target, target) {
				dup = true
				break
			}
		}
		if dup do continue
		append(&native_ns.removed_components, Removed_Component{target = target})
	}

	for ac in added {
		owner := ac.owner
		owner.local_id = project(owner.local_id, chain_lids)
		updated := false
		for &existing in native_ns.added_components {
			if existing.local_id == ac.local_id {
				delete(existing.type_guid)
				delete(existing.data)
				existing.owner     = owner
				existing.type_guid = strings.clone(ac.type_guid)
				existing.data      = slice.clone(ac.data)
				updated = true
				break
			}
		}
		if updated do continue
		append(&native_ns.added_components, Added_Component{
			owner     = owner,
			local_id  = ac.local_id,
			type_guid = strings.clone(ac.type_guid),
			data      = slice.clone(ac.data),
		})
	}
}

// Returns the set of local_ids that appear in the prefab base file's transforms
// and components. Used by the override cleanup pass (zero JSON).
_collect_prefab_local_ids :: proc(base_raw: []byte, allocator := context.allocator) -> (map[Local_ID]bool, bool) {
	out := make(map[Local_ID]bool, 0, allocator)
	prev := context.allocator
	context.allocator = context.temp_allocator
	sf: SceneFile
	err := scene_file_unmarshal(base_raw, &sf)
	context.allocator = prev
	if err != nil {
		delete(out)
		return nil, false
	}
	for &tr in sf.transforms {
		if tr.local_id != 0 do out[tr.local_id] = true
	}
	for c in sf.components {
		if lid, lok := tlv_obj_get_lid(c); lok && lid != 0 do out[lid] = true
	}
	return out, true
}

_drop_overrides_with_missing_targets :: proc(overrides: ^[dynamic]Override, base_raw: []byte) {
	ids, ok := _collect_prefab_local_ids(base_raw)
	if !ok do return
	defer delete(ids)
	write := 0
	for i in 0 ..< len(overrides) {
		ov := overrides[i]
		if ids[ov.target.local_id] {
			overrides[write] = ov
			write += 1
		} else {
			delete(ov.property_path)
			delete(ov.value)
		}
	}
	resize(overrides, write)
}

// Walks `inner_m`'s ancestry (via expand_parent) and returns the chain of
// prefab hops from the native NS down to (but not including) `inner_m`'s own
// hop, plus the native NS itself. The chain is top-down: chain[0] is the
// hop from the native NS into the next inner level. Each entry is a PPtr
// (prefab guid, host transform local_id in PARENT prefab namespace).
// Public wrapper around the file-private chain walker. Used by Ref_Local
// picker assignment to build the (native_ns, scene_path) tuple needed for
// breadcrumb_create when the chosen target is nested-owned.
_inner_chain_to_native_public :: proc(s: ^Scene, inner_m: ^NestedScene) -> ([dynamic]PPtr, ^NestedScene, bool) {
	return _inner_chain_to_native(s, inner_m)
}

// Public wrapper around the lid-collecting chain walker. Returns the chain of
// inner NS local_id_in_parent values from inner_m up to (but not including)
// native, top-down. Used by the Ref_Local picker to project the chosen
// target's lid the same way override capture does.
_inner_chain_lids_to_native_public :: proc(s: ^Scene, inner_m: ^NestedScene) -> ([dynamic]Local_ID, ^NestedScene, bool) {
	return _inner_chain_lids_to_native(s, inner_m)
}

// Shared inner-NS walker: returns top-down slice of inner `^NestedScene` nodes
// from outermost inner NS down to `inner_m`, plus the enclosing native `^NestedScene`.
@(private)
_inner_ns_chain_to_native :: proc(s: ^Scene, inner_m: ^NestedScene) -> ([dynamic]^NestedScene, ^NestedScene, bool) {
	chain := make([dynamic]^NestedScene, 0, 4, context.temp_allocator)
	if s == nil || inner_m == nil || inner_m.expand_parent == {} do return chain, nil, false
	w := ctx_world()
	append(&chain, inner_m)
	cur := inner_m
	for _ in 0 ..< 64 {
		ep := cur.expand_parent
		if ep == {} do return chain, nil, false
		et := pool_get(&w.transforms, Handle(ep))
		if et == nil do return chain, nil, false
		if !et.nested_owned {
			for &n2 in s.nested_scenes {
				if n2.expand_parent != {} do continue
				if !nested_scene_hosts_transform(s, &n2, ep) do continue
				slice.reverse(chain[:])
				return chain, &n2, true
			}
			return chain, nil, false
		}
		next: ^NestedScene = nil
		for &n2 in s.nested_scenes {
			if n2.expand_parent != {} && nested_scene_hosts_transform(s, &n2, ep) {
				next = &n2
				break
			}
		}
		if next == nil do return chain, nil, false
		append(&chain, next)
		cur = next
	}
	return chain, nil, false
}

_inner_chain_lids_to_native :: proc(s: ^Scene, inner_m: ^NestedScene) -> ([dynamic]Local_ID, ^NestedScene, bool) {
	nodes, native, ok := _inner_ns_chain_to_native(s, inner_m)
	out := make([dynamic]Local_ID, 0, len(nodes), context.temp_allocator)
	if !ok do return out, nil, false
	for n in nodes do append(&out, _ns_projection_key(n))
	return out, native, true
}

@(private = "file")
_inner_chain_to_native :: proc(s: ^Scene, inner_m: ^NestedScene) -> ([dynamic]PPtr, ^NestedScene, bool) {
	nodes, native, ok := _inner_ns_chain_to_native(s, inner_m)
	out := make([dynamic]PPtr, 0, len(nodes), context.temp_allocator)
	if !ok do return out, nil, false
	for n in nodes do append(&out, PPtr{local_id = n.transform_parent, guid = n.source_prefab})
	return out, native, true
}

@(private)
_clone_nested_scene_owned :: proc(ns: ^NestedScene, allocator := context.allocator) -> NestedScene {
	rec := ns^
	rec.source_of_inst = nil
	rec.overrides = make([dynamic]Override, len(ns.overrides), allocator)
	for i in 0 ..< len(ns.overrides) {
		src := &ns.overrides[i]
		rec.overrides[i] = Override{
			target        = src.target,
			property_path = strings.clone(src.property_path, allocator),
			value         = tlv_clone(src.value, allocator),
		}
	}
	rec.removed_components = make([dynamic]Removed_Component, len(ns.removed_components), allocator)
	for i in 0 ..< len(ns.removed_components) {
		rec.removed_components[i] = ns.removed_components[i]
	}
	rec.added_components = make([dynamic]Added_Component, len(ns.added_components), allocator)
	for i in 0 ..< len(ns.added_components) {
		src := &ns.added_components[i]
		rec.added_components[i] = Added_Component{
			owner     = src.owner,
			local_id  = src.local_id,
			type_guid = strings.clone(src.type_guid, allocator),
			data      = slice.clone(src.data, allocator),
		}
	}
	rec.removed_objects = make([dynamic]Removed_Object, len(ns.removed_objects), allocator)
	for i in 0 ..< len(ns.removed_objects) {
		rec.removed_objects[i] = ns.removed_objects[i]
	}
	rec.added_objects = make([dynamic]Added_Object, len(ns.added_objects), allocator)
	for i in 0 ..< len(ns.added_objects) {
		src := &ns.added_objects[i]
		rec.added_objects[i] = Added_Object{
			parent   = src.parent,
			local_id = src.local_id,
			data     = slice.clone(src.data, allocator),
		}
	}
	return rec
}

@(private = "file")
_scene_build_file :: proc(s: ^Scene, deep_clone_ns: bool, sf_allocator: runtime.Allocator) -> (sf: SceneFile, ok: bool) {
	if s == nil do return {}, false
	w := ctx_world()
	world_scrub_non_finite_transforms(w)

	// Per docs/PrefabsSpec.md §3.2, overrides live at the root scene level only.
	// Capture writes directly onto each chain's native NS; inner-NS records
	// keep the overrides they loaded from their inner-prefab files (those are
	// runtime-only — used by per-level shallow bake during resolve, never
	// persisted by save's filter).
	//
	// The diff repopulates native NS overrides from scratch, so entries it
	// cannot reproduce are SET ASIDE first and merged back after: a live-
	// recorded override whose value now equals the prefab baseline diffs to
	// nothing, and dropping it would silently un-stick what the user
	// overrode (see nested_scene_record_override — overrides grow only).
	_Kept_Struct :: struct {
		ns_lid:             Local_ID,
		removed_components: [dynamic]Removed_Component,
		added_components:   [dynamic]Added_Component,
		added_objects:      [dynamic]Added_Object,
	}
	kept := make([dynamic]Override, 0, 8, context.temp_allocator)
	kept_owner := make([dynamic]Local_ID, 0, 8, context.temp_allocator)
	kept_struct := make([dynamic]_Kept_Struct, 0, 8, context.temp_allocator)
	for &ns in s.nested_scenes {
		if ns.expand_parent != {} do continue
		for &ov in ns.overrides {
			append(&kept, ov)
			append(&kept_owner, ns.local_id)
		}
		clear(&ns.overrides)
		// Set aside structural edits instead of freeing up-front: if the source prefab
		// (or an inner prefab in its chain) is missing/unresolvable during capture,
		// these records are restored intact instead of silently wiped on save!
		ks := _Kept_Struct{
			ns_lid             = ns.local_id,
			removed_components = make([dynamic]Removed_Component, len(ns.removed_components), context.temp_allocator),
			added_components   = make([dynamic]Added_Component, len(ns.added_components), context.temp_allocator),
			added_objects      = make([dynamic]Added_Object, len(ns.added_objects), context.temp_allocator),
		}
		copy(ks.removed_components[:], ns.removed_components[:])
		copy(ks.added_components[:], ns.added_components[:])
		copy(ks.added_objects[:], ns.added_objects[:])
		append(&kept_struct, ks)
		clear(&ns.removed_components)
		clear(&ns.added_components)
		clear(&ns.added_objects)
	}
	capture_failed := make(map[Local_ID]bool, 8, context.temp_allocator)
	for &ns in s.nested_scenes {
		if !_capture_overrides_to_native(s, &ns) {
			if ns.expand_parent == {} {
				capture_failed[ns.local_id] = true
			} else if _, nat_ns, chok := _inner_chain_to_native(s, &ns); chok && nat_ns != nil {
				capture_failed[nat_ns.local_id] = true
			}
		}
	}
	// Restore set-aside structural records for any native NS whose prefab chain failed to
	// resolve; otherwise free the superseded heap payloads cleanly.
	for &ks in kept_struct {
		ns, ns_ok := scene_nested_scene_by_local_id(s, ks.ns_lid)
		if capture_failed[ks.ns_lid] && ns_ok && ns != nil {
			for rc in ks.removed_components {
				dup := false
				for existing in ns.removed_components {
					if pptr_equals(existing.target, rc.target) {
						dup = true
						break
					}
				}
				if !dup do append(&ns.removed_components, rc)
			}
			for ac in ks.added_components {
				dup := false
				for existing in ns.added_components {
					if existing.local_id == ac.local_id {
						dup = true
						break
					}
				}
				if !dup {
					append(&ns.added_components, ac)
				} else {
					delete(ac.type_guid)
					delete(ac.data)
				}
			}
			for ao in ks.added_objects {
				dup := false
				for existing in ns.added_objects {
					if existing.local_id == ao.local_id {
						dup = true
						break
					}
				}
				if !dup {
					append(&ns.added_objects, ao)
				} else {
					delete(ao.data)
				}
			}
		} else {
			for ac in ks.added_components {
				delete(ac.type_guid)
				delete(ac.data)
			}
			for ao in ks.added_objects {
				delete(ao.data)
			}
		}
	}
	// Merge: the diff's value wins for anything it found (it reflects the live
	// world); set-aside entries it missed are restored, transferring ownership
	// of their heap payloads. Everything else is freed.
	for i in 0 ..< len(kept) {
		ov := kept[i]
		restored := false
		if ns, ns_ok := scene_nested_scene_by_local_id(s, kept_owner[i]); ns_ok && ns != nil {
			if !nested_scene_has_override(ns, ov.target, ov.property_path) {
				append(&ns.overrides, ov)
				restored = true
			}
		}
		if !restored {
			delete(ov.property_path)
			delete(ov.value)
		}
	}

	// Prune orphan breadcrumbs whose owning NS no longer references them as a
	// host peg. Cross-scene Handle pegs (no NS owner) are left alone — they're
	// referenced via Handle/PPtr fields elsewhere. Breadcrumbs whose bimap
	// entry has been bound to a real runtime handle (type_key != INVALID_TYPE_KEY)
	// are also kept: those were created by the Ref_Local picker for a
	// nested-owned target and the reference is live.
	{
		ns_referenced := make(map[Local_ID]bool, 0, context.temp_allocator)
		for &ns in s.nested_scenes {
			if ns.host_breadcrumb_id != 0 do ns_referenced[ns.host_breadcrumb_id] = true
		}
		to_drop := make([dynamic]Local_ID, 0, 8, context.temp_allocator)
		for lid, bc in s.breadcrumb_data {
			if _, has_owner := scene_nested_scene_by_local_id(s, bc.scene_instance); !has_owner do continue
			if ns_referenced[lid] do continue
			if h, b_ok := bimap_get(&s.local_ids, lid); b_ok && h.type_key != INVALID_TYPE_KEY do continue
			append(&to_drop, lid)
		}
		for lid in to_drop do breadcrumb_remove(s, lid)
	}

	prev_alloc := context.allocator
	context.allocator = sf_allocator
	defer context.allocator = prev_alloc

	sf = SceneFile{schema_version = SCENE_SCHEMA_VERSION}

	// Only persist NS records that belong to this scene file. Records with
	// `expand_parent` set were pulled in from inner prefabs during resolve
	// (see nested_scene_resolve at nested_scene.odin:582) and live in
	// `s.nested_scenes` purely for in-memory operations — saving them would
	// duplicate the inner prefab's metadata into this file and, on reload,
	// turn the inner host transforms into ghost nested-scene hosts.
	native_ns_lids := make(map[Local_ID]bool, 0, context.temp_allocator)
	root_variant_ns_lid := Local_ID(0)
	for &ns in s.nested_scenes {
		if ns.expand_parent != {} do continue
		// Prune ORPHAN NS records: a native NS whose host transform no longer
		// exists is leaked metadata (e.g. the host was deleted but the record
		// wasn't). Persisting it produces a ghost host on reload — this is how
		// bullet.scene accumulated a phantom bullet_Variant NS. Root variants
		// (host == s.root) are always valid.
		if !nested_scene_is_root_variant(s, &ns) {
			if nested_scene_resolve_host_handle(s, &ns) == {} {
				fmt.printf("[Scene] pruning orphan NS lid=%d src=%v (no host transform)\n", ns.local_id, ns.source_prefab)
				continue
			}
		}
		rec := _clone_nested_scene_owned(&ns, sf_allocator) if deep_clone_ns else ns
		// A variant's root NS is hosted by a synthesized placeholder root that
		// is NOT persisted. Write it back in its on-disk shape: transform_parent
		// == 0 (the variant marker) and no host breadcrumb.
		if nested_scene_is_root_variant(s, &ns) {
			rec.transform_parent = 0
			rec.host_breadcrumb_id = 0
			root_variant_ns_lid = ns.local_id
		}
		append(&sf.nested_scenes, rec)
		native_ns_lids[ns.local_id] = true
	}
	for _, bc in s.breadcrumb_data {
		// The root-variant NS's host peg points at the synthesized placeholder,
		// which isn't persisted — drop it (the on-disk record has no host).
		if root_variant_ns_lid != 0 && bc.scene_instance == root_variant_ns_lid do continue
		// Keep only breadcrumbs whose owning NestedScene is also native (or
		// that aren't host pegs at all — cross-scene Handle pegs survive).
		if native_ns_lids[bc.scene_instance] {
			append(&sf.breadcrumbs, bc)
		} else if _, has_owner := scene_nested_scene_by_local_id(s, bc.scene_instance); !has_owner {
			append(&sf.breadcrumbs, bc)
		}
	}
	// breadcrumb_data is a map — iteration order varies with world history, so
	// an unchanged scene would serialize its breadcrumbs in a different order
	// from one editor session to the next. Sort for byte-stable output.
	slice.sort_by(sf.breadcrumbs[:], proc(a, b: Breadcrumb) -> bool { return a.local_id < b.local_id })

	if s.root.handle != {} {
		t := pool_get(&w.transforms, s.root.handle)
		if t != nil {
			// Variant case: the scene root is a synthesized placeholder hosting
			// the root-variant NS. Don't write the placeholder or the base's
			// transforms (they live in the base file) — only the variant's own
			// ADDED content (non-nested-owned transforms under the base subtree).
			// sf.root names the base root source lid so reload re-materializes
			// the base via the (transform_parent: 0) root NS.
			root_ns: ^NestedScene
			for &ns in s.nested_scenes {
				if nested_scene_is_root_variant(s, &ns) {
					root_ns = &ns
					break
				}
			}
			if root_ns != nil {
				sf.root = root_ns.source_root_id != 0 ? root_ns.source_root_id : t.local_id
				_collect_variant_added_subtree(w, Transform_Handle(s.root.handle), &sf, Transform_Handle(s.root.handle), sf.root)
			} else {
				sf.root = t.local_id
				_collect_transform_tree(w, Transform_Handle(s.root.handle), &sf)
			}
		}
	}

	// Unknown components preserved from load:
	// re-emit each record verbatim and restore the owning transform's
	// components entry — a missing package must never wipe data. A record
	// whose transform is gone from the file dies with it (deleted transform).
	// The live transform usually still CARRIES the entry (its handle just
	// never resolved, so the collect kept it) — append only when absent, or
	// every save cycle grows the list by one duplicate.
	for &uc in s.unknown_components {
		for &tr in sf.transforms {
			if tr.local_id != uc.owner_lid do continue
			already := false
			for c in tr.components {
				if c.local_id == uc.local_id {
					already = true
					break
				}
			}
			if !already do append(&tr.components, Owned{local_id = uc.local_id})
			append(&sf.components, tlv_clone(uc.tlv))
			break
		}
	}

	return sf, true
}

scene_snapshot_owned_file :: proc(s: ^Scene, allocator := context.allocator) -> (sf: SceneFile, ok: bool) {
	return _scene_build_file(s, true, allocator)
}

scene_file_destroy_with_allocator :: proc(sf: ^SceneFile, allocator := context.allocator) {
	if sf == nil do return
	prev_alloc := context.allocator
	context.allocator = allocator
	scene_file_destroy(sf)
	context.allocator = prev_alloc
}

// Serializes the scene's CURRENT in-memory state to scene-file bytes without
// touching disk or any caches. Runs the same normalization a save does
// (override recapture, orphan pruning). Caller owns the returned bytes. Used
// by scene_save and by Play's live-state snapshot.
scene_serialize :: proc(s: ^Scene) -> ([]byte, bool) {
	sf, sok := _scene_build_file(s, false, context.allocator)
	if !sok do return nil, false

	data, bin_ok := scene_binary_encode(&sf)
	scene_file_destroy_shallow(&sf)
	if !bin_ok {
		fmt.printf("[Scene] Failed to encode HTSCN001 scene\n")
		return nil, false
	}
	return data, true
}
// Canonicalizes float text in marshaled JSON. Core's writer emits floats at
// fixed width — f32 fields with 8 fraction digits, f64 (every json.Value
// number) with 16 — so the same value serializes to different text depending
// on whether it took the typed-struct or the json.Value path, and one scene
// file mixes both. Trimming trailing fraction zeros converges the two forms.
// One digit always stays after the '.' so the token reparses as Float, not
// Integer (override diffs compare parsed values, and Integer(1) != Float(1.0)).
// Numbers inside strings and exponent forms are untouched. Returns a new
// allocation.
json_canonicalize_floats :: proc(data: []byte, allocator := context.allocator) -> []byte {
	out := make([dynamic]byte, 0, len(data), allocator)
	in_string := false
	i := 0
	for i < len(data) {
		c := data[i]
		if in_string {
			append(&out, c)
			if c == '\\' && i + 1 < len(data) {
				append(&out, data[i + 1])
				i += 2
				continue
			}
			if c == '"' do in_string = false
			i += 1
			continue
		}
		if c == '"' {
			in_string = true
			append(&out, c)
			i += 1
			continue
		}
		if c != '-' && (c < '0' || c > '9') {
			append(&out, c)
			i += 1
			continue
		}
		start := i
		dot := -1
		exp := false
		scan: for i < len(data) {
			switch data[i] {
			case '0' ..= '9', '-', '+':
			case '.':
				if dot < 0 do dot = i - start
			case 'e', 'E':
				exp = true
			case:
				break scan
			}
			i += 1
		}
		tok := data[start:i]
		end := len(tok)
		if dot >= 0 && !exp {
			for end > dot + 2 && tok[end - 1] == '0' do end -= 1
		}
		append(&out, ..tok[:end])
	}
	return out[:]
}

@(private = "file") _scene_before_save_hooks: [8]proc()
@(private = "file") _scene_before_save_hook_count: int

// Registers an editor/runtime callback invoked right before any scene serialization to disk
// (e.g. stopping transient Edit-Mode viewport previews so preview poses never leak into `.scene` files).
scene_register_before_save_hook :: proc(fn: proc()) {
	if fn == nil do return
	for i in 0 ..< _scene_before_save_hook_count {
		if _scene_before_save_hooks[i] == fn do return
	}
	if _scene_before_save_hook_count < len(_scene_before_save_hooks) {
		_scene_before_save_hooks[_scene_before_save_hook_count] = fn
		_scene_before_save_hook_count += 1
	}
}

@(private = "file")
_scene_run_before_save_hooks :: proc() {
	for i in 0 ..< _scene_before_save_hook_count {
		if _scene_before_save_hooks[i] != nil {
			_scene_before_save_hooks[i]()
		}
	}
}

scene_save :: proc(s: ^Scene, path: string) -> bool {
	if !path_is_writable_in_active_project(path) {
		fmt.printf("[Scene] Refusing to write scene outside active project or into read-only/symlink path '%s'.\n", path)
		return false
	}
	_scene_run_before_save_hooks()
	data, ok := scene_serialize(s)
	if !ok do return false
	defer delete(data)

	if !os_write_file_atomic(path, data) {
		fmt.printf("[Scene] Failed to write file atomically: %s\n", path)
		return false
	}

	if s.path != path {
		delete(s.path)
		s.path = strings.clone(path)
	}
	s.dirty = false

	// Per docs/NestedPrefabs.md "Changes propagation": saving a prefab walks
	// all live `NestedScene` records whose `source_prefab` GUID matches the
	// saved asset and reloads them. Refresh `scene_lib`'s cached bytes for
	// this asset, drop the unpacked-snapshot cache, and re-resolve every
	// native NS whose chain transitively contains this guid in any loaded
	// scene — including the scene we just saved (its own nested instances of
	// itself, if any, plus any sibling NSs that depend on it via inner chain).
	if guid, gok := asset_db_get_guid(path); gok {
		_prefab_bytes_committed(Asset_GUID(guid), data)
	}

	// Keep the AssetDB current: a save can change the root's components (picker
	// index) or create the file (Save As). Incremental — unchanged assets cost
	// nothing. Skipped when no db is initialized (headless scene tooling).
	if asset_db.root_path != "" {
		asset_db_request_refresh()
	}

	fmt.printf("[Scene] Saved scene to %s\n", path)
	return true
}

// Authors a prefab-variant scene file at `out_path` whose root is a NestedScene
// over the base scene at `base_path` (transform_parent == 0, no overrides, no
// added content). Mirrors the on-disk shape produced by saving a variant. The
// caller is responsible for refreshing AssetDB so the new file gets a .meta and
// for loading it. Returns false if the base can't be read or has no GUID.
scene_create_variant_file :: proc(base_path: string, out_path: string) -> bool {
	if !path_is_writable_in_active_project(out_path) {
		fmt.printf("[Scene] Refusing to create scene variant outside active project or into read-only/symlink path: %s\n", out_path)
		return false
	}
	base_guid, gok := asset_db_get_guid(base_path)
	if !gok do return false

	base_sf, lok := scene_file_load(base_path)
	if !lok do return false
	base_root_lid := base_sf.root
	scene_file_destroy(&base_sf)
	if base_root_lid == 0 do return false

	// Build a minimal variant SceneFile: one root NS, no own transforms. `root`
	// references the base root lid so reload re-materializes the base via the
	// root-variant load path. No live Scene exists here, so mint the NS lid
	// with a bare draw — the only lids it could collide with are the base's
	// materialized ones, and a 52-bit draw repeats one of those with
	// probability ~n/2^52 (retry only guards the known root lid and zero).
	ns_lid := Local_ID(rand.uint64()) & AUTHORED_LID_MASK
	for ns_lid == 0 || ns_lid == base_root_lid {
		ns_lid = Local_ID(rand.uint64()) & AUTHORED_LID_MASK
	}
	vf := SceneFile{
		schema_version = SCENE_SCHEMA_VERSION,
	}
	vf.root = base_root_lid
	append(&vf.nested_scenes, NestedScene{
		local_id           = ns_lid,
		local_id_in_parent = ns_lid,
		source_prefab      = Asset_GUID(base_guid),
		transform_parent   = 0,
		host_breadcrumb_id = 0,
		sibling_index      = 0,
		overrides          = make([dynamic]Override),
	})
	defer scene_file_destroy(&vf)

	data, bin_ok := scene_binary_encode(&vf)
	if !bin_ok {
		fmt.printf("[Scene] Failed to encode variant HTSCN001 scene\n")
		return false
	}
	defer delete(data)

	if !os_write_file_atomic(out_path, data) {
		fmt.printf("[Scene] Failed to write variant file atomically: %s\n", out_path)
		return false
	}
	return true
}

// Refreshes the in-memory caches for a prefab GUID after its file bytes
// changed on disk, then re-propagates to every loaded scene. Shared by
// scene_save (saving a prefab) and nested_scene_apply_override (baking an
// override into a parent prefab). `data` is copied — caller retains ownership.
_prefab_bytes_committed :: proc(guid: Asset_GUID, data: []byte) {
	_prefab_bytes_refresh(guid, data)
	_propagate_prefab_save(guid)
}

// Cache-only half of `_prefab_bytes_committed`: refresh `scene_lib` bytes and
// drop the unpacked snapshot WITHOUT re-propagating. Lets a caller mutate
// several prefab files (and its own in-memory NS state) before triggering a
// single propagation pass — avoids re-resolving against a half-updated world.
_prefab_bytes_refresh :: proc(guid: Asset_GUID, data: []byte) {
	// scene_lib is process-global — its bytes must not borrow the caller's
	// allocator (see scene_lib_register).
	context.allocator = runtime.default_allocator()
	if existing, has := scene_lib[guid]; has do delete(existing)
	fresh := make([]byte, len(data))
	copy(fresh, data)
	scene_lib[guid] = fresh
	scene_lib_unpacked_invalidate(guid)
}

// Writes a prefab file and refreshes the cached bytes its instances resolve
// from. Call prefab_propagate after to re-resolve the loaded instances.
prefab_file_write :: proc(guid: Asset_GUID, data: []byte) -> bool {
	path, ok := asset_db_get_path(uuid.Identifier(guid))
	if !ok do return false
	if !path_is_writable_in_active_project(path) {
		fmt.printf("[Prefab] Refusing to overwrite read-only or out-of-project prefab: %s\n", path)
		return false
	}
	if !os_write_file_atomic(path, data) do return false
	_prefab_bytes_refresh(guid, data)
	return true
}

// Re-resolve pass for a saved/edited prefab guid. Exposed for Apply's deferred
// propagation. (`_propagate_prefab_save` is file-private to scene_file.odin.)
prefab_propagate :: proc(guid: Asset_GUID) {
	_propagate_prefab_save(guid)
}

// Returns true iff `prefab_guid == ancestor_guid` or `prefab_guid` inherits from
// `ancestor_guid` via a Prefab Variant chain (`V -> ... -> ancestor_guid`).
@(private = "file")
_prefab_inherits_from :: proc(prefab_guid, ancestor_guid: Asset_GUID) -> bool {
	if prefab_guid == (Asset_GUID{}) || ancestor_guid == (Asset_GUID{}) do return false
	cur := prefab_guid
	for _ in 0 ..< 16 {
		if cur == ancestor_guid do return true
		next_g: Asset_GUID
		if info, ok := asset_db_get_root_info(cur); ok && info.is_variant && info.base_prefab != (Asset_GUID{}) {
			next_g = info.base_prefab
		} else if raw, ok_raw := _prefab_raw_bytes(cur); ok_raw && raw != nil {
			sf: SceneFile
			if scene_file_unmarshal(raw, &sf) == nil {
				for &ns in sf.nested_scenes {
					if ns.transform_parent == 0 && ns.source_prefab != (Asset_GUID{}) {
						next_g = ns.source_prefab
						break
					}
				}
				scene_file_destroy(&sf)
			}
		}
		if next_g == (Asset_GUID{}) || next_g == cur do break
		cur = next_g
	}
	return false
}

// Walks all loaded scenes and re-resolves every native NS whose chain
// transitively contains `saved_guid` (including Variant inheritance chains
// `V -> ... -> saved_guid`). Open top-level Prefab Variants are re-materialized
// in-place via `_variant_rematerialize_in_place` so variant-added children and
// the uncomposed base Local_ID namespace are never destroyed or corrupted.
@(private = "file")
_propagate_prefab_save :: proc(saved_guid: Asset_GUID) {
	// No user context (e.g. asset_db_init before a world exists) means no
	// loaded scenes to propagate into.
	if ctx_get() == nil do return
	sm := ctx_scene_manager()
	for i in 0 ..< sm.count {
		s := sm.loaded[i]
		if s == nil do continue

		// Collect native NS local_ids whose chain (nesting OR variant inheritance) involves saved_guid.
		to_reresolve := make([dynamic]Local_ID, 0, 8, context.temp_allocator)
		for &ns in s.nested_scenes {
			if !_prefab_inherits_from(ns.source_prefab, saved_guid) do continue
			// Walk to the native ancestor.
			cur := &ns
			if cur.expand_parent == {} {
				append(&to_reresolve, cur.local_id)
				continue
			}
			for _ in 0 ..< 64 {
				ep := cur.expand_parent
				if ep == {} {
					append(&to_reresolve, cur.local_id)
					break
				}
				outer := scene_find_nested_scene_for_host(s, ep)
				if outer == nil do break
				if outer.expand_parent == {} {
					append(&to_reresolve, outer.local_id)
					break
				}
				cur = outer
			}
		}

		// If the scene itself is an open top-level Prefab Variant whose root NS is affected,
		// rematerialize the variant in-place (preserving variant-added children & uncomposed base lids).
		rematerialized_variant := false
		for lid in to_reresolve {
			if ns_ptr, has := scene_nested_scene_by_local_id(s, lid); has && ns_ptr != nil && nested_scene_is_root_variant(s, ns_ptr) {
				_ = _variant_rematerialize_in_place(s)
				rematerialized_variant = true
				break
			}
		}
		if rematerialized_variant do continue

		// Dedup.
		seen := make(map[Local_ID]bool, 0, context.temp_allocator)
		for lid in to_reresolve {
			if seen[lid] do continue
			seen[lid] = true
			ns_ptr, has := scene_nested_scene_by_local_id(s, lid)
			if !has || ns_ptr == nil do continue
			host_tH := nested_scene_resolve_host_handle(s, ns_ptr)
			if host_tH == {} do continue
			// Sync any live unsaved Added_Components / Added_Objects (and edits to them)
			// BEFORE `nested_scene_resolve` unresolves and destroys `nested_owned` subtrees!
			nested_scene_sync_live_additions(s, ns_ptr)
			nested_scene_resolve(host_tH)
		}
	}
}

scene_file_load :: proc(filepath: string) -> (SceneFile, bool) {
	data, read_ok := vfs_read_entire_file(filepath, context.allocator)
	if read_ok != nil {
		fmt.printf("[Scene] Failed to read file: %s\n", filepath)
		return {}, false
	}
	defer delete(data)

	sf: SceneFile
	unmarshal_err := scene_file_unmarshal(data, &sf)
	if unmarshal_err != nil {
		fmt.printf("[Scene] Failed to unmarshal scene: %v\n", unmarshal_err)
		return {}, false
	}

	return sf, true
}

// SceneFile unmarshal front door: strictly binary HTSCN001 -> Scene_TLV (zero JSON).
scene_file_unmarshal :: proc(data: []byte, sf: ^SceneFile) -> json.Unmarshal_Error {
	if !scene_bytes_is_binary(data) || !scene_binary_decode(data, sf) {
		return json.Unmarshal_Data_Error.Invalid_Data
	}
	return nil
}

resolve_handle :: proc(local_id: Local_ID, id_map: map[Local_ID]Handle) -> (Handle, bool) {
	if local_id == 0 do return {}, false
	if h, ok := id_map[local_id]; ok {
		return h, true
	}
	return {}, false
}

scene_load_single_path :: proc(path: string) -> ^Scene {
	// Callers may pass an active scene's own path, which _scene_load_single
	// frees when unloading loaded scenes. Clone first so reads stay valid.
	p := strings.clone(path, context.temp_allocator)
	sf, ok := scene_file_load(p)
	if !ok do return nil
	defer scene_file_destroy(&sf)

	scene_guid: Asset_GUID = {}
	if g, gok := asset_db_get_guid(p); gok {
		scene_guid = Asset_GUID(g)
	}
	s := _scene_load_single(&sf, scene_guid)
	if s != nil {
		s.path = strings.clone(p)
	}
	return s
}

// Load a scene from BYTES in the on-disk scene format, replacing everything
// loaded: the in-memory twin of scene_load_single_path. `path` and `guid` are
// restated by the caller, since bytes carry neither.
scene_load_single_bytes :: proc(data: []byte, guid: Asset_GUID = {}, path := "") -> ^Scene {
	p := strings.clone(path, context.temp_allocator)
	sf: SceneFile
	if err := scene_file_unmarshal(data, &sf); err != nil {
		fmt.printf("[Scene] Failed to unmarshal scene bytes: %v\n", err)
		return nil
	}
	defer scene_file_destroy(&sf)

	s := _scene_load_single(&sf, guid)
	if s != nil && len(p) > 0 {
		s.path = strings.clone(p)
	}
	return s
}

// Replace ONE loaded scene from bytes, leaving other loaded scenes alone: the
// in-place counterpart of scene_load_single_bytes. Returns nil if the bytes do not
// parse or the load fails, with the target already destroyed.
scene_reload_in_place_bytes :: proc(target: ^Scene, data: []byte, guid: Asset_GUID = {}, path := "") -> ^Scene {
	p := strings.clone(path, context.temp_allocator)
	sf: SceneFile
	if err := scene_file_unmarshal(data, &sf); err != nil {
		fmt.printf("[Scene] Failed to unmarshal scene bytes: %v\n", err)
		return nil
	}
	defer scene_file_destroy(&sf)

	s := scene_reload_in_place(target, &sf, guid)
	if s != nil && len(p) > 0 {
		s.path = strings.clone(p)
	}
	return s
}

// Reload ONE loaded scene from a file, leaving other loaded scenes alone: the
// path counterpart of scene_reload_in_place_bytes. The scene keeps its slot and
// its active status, so the hierarchy shows it where it was.
//
// Returns nil if the file does not parse or the load fails, with the target
// already destroyed. The Scene POINTER does not survive either way — callers
// re-read the returned one.
scene_reload_in_place_path :: proc(target: ^Scene, path: string) -> ^Scene {
	// Callers pass target.path, which scene_destroy frees partway through the
	// reload. Copy it first so every read below is of live memory.
	p := strings.clone(path, context.temp_allocator)
	sf, ok := scene_file_load(p)
	if !ok do return nil
	defer scene_file_destroy(&sf)

	scene_guid: Asset_GUID = {}
	if g, gok := asset_db_get_guid(p); gok {
		scene_guid = Asset_GUID(g)
	}
	s := scene_reload_in_place(target, &sf, scene_guid)
	if s != nil {
		s.path = strings.clone(p)
	}
	return s
}

scene_load_additive_path :: proc(path: string) -> ^Scene {
	p := strings.clone(path, context.temp_allocator)
	sf, ok := scene_file_load(p)
	if !ok do return nil
	defer scene_file_destroy(&sf)

	scene_guid: Asset_GUID = {}
	if g, gok := asset_db_get_guid(p); gok {
		scene_guid = Asset_GUID(g)
	}
	s := _scene_load_additive(&sf, scene_guid)
	if s != nil {
		s.path = strings.clone(p)
	}
	return s
}

// Loads a serialized scene snapshot additively without touching disk (used by Play->Stop
// rollback to restore scenes that were unloaded during Play, preserving unsaved edits).
scene_load_additive_bytes :: proc(data: []byte, guid: Asset_GUID = {}, path := "", session_id: u32 = 0, dirty := false) -> ^Scene {
	sf: SceneFile
	if err := scene_file_unmarshal(data, &sf); err != nil {
		fmt.printf("[Scene] Failed to unmarshal additive scene bytes: %v\n", err)
		return nil
	}
	defer scene_file_destroy(&sf)

	s := _scene_load_additive(&sf, guid)
	if s != nil {
		if len(path) > 0 {
			s.path = strings.clone(path)
		}
		if session_id != 0 {
			s.session_id = session_id
		}
		s.dirty = dirty
	}
	return s
}

// `include_nested_owned` captures PREFAB CONTENT too. _collect_transform_tree
// refuses nested-owned nodes because the host scene must never emit prefab
// content into its own file — but undo capture is not a file write: deleting
// prefab content needs the subtree preserved so undo can put it back.
// Collects a transform subtree regardless of nested_owned, with every
// component. Used by undo capture (see scene_copy_subtree) — never by a save.
@(private)
_collect_subtree_verbatim :: proc(w: ^World, tH: Transform_Handle, sf: ^SceneFile) {
	t := pool_get(&w.transforms, Handle(tH))
	if t == nil do return

	t_copy := t^
	t_copy.name = strings.clone(t.name)
	t_copy.children = make([dynamic]Ref, 0, len(t.children))
	for child in t.children {
		if ct := pool_get(&w.transforms, child.handle); ct != nil {
			append(&t_copy.children, child)
		}
	}
	t_copy.components = make([dynamic]Owned, 0, len(t.components))
	for c in t.components {
		if c.handle.type_key == INVALID_TYPE_KEY do continue
		if world_pool_get(w, c.handle) != nil do append(&t_copy.components, c)
	}
	append(&sf.transforms, t_copy)

	for &c in t.components {
		if c.handle.type_key == INVALID_TYPE_KEY do continue
		if world_pool_get(w, c.handle) == nil do continue
		world_pool_collect(w, c.handle, sf)
	}
	for child in t.children {
		if ct := pool_get(&w.transforms, child.handle); ct != nil {
			_collect_subtree_verbatim(w, Transform_Handle(child.handle), sf)
		}
	}
}

scene_copy_subtree :: proc(tH: Transform_Handle, include_nested_owned := false) -> []byte {
	w := ctx_world()
	t := pool_get(&w.transforms, Handle(tH))
	if t == nil do return nil

	sf := SceneFile{schema_version = SCENE_SCHEMA_VERSION}
	sf.root = t.local_id
	if include_nested_owned {
		_collect_subtree_verbatim(w, tH, &sf)
	} else {
		if t.scene != nil {
			_sync_subtree_nested_additions(t.scene, tH)
		}
		_collect_transform_tree(w, tH, &sf)
		if t.scene != nil {
			_collect_subtree_nested_scenes(t.scene, tH, &sf)
		}
	}
	defer scene_file_destroy_shallow(&sf)

	data, bok := scene_binary_encode(&sf)
	if !bok {
		fmt.printf("[Scene] Failed to encode subtree as HTSCN001\n")
		return nil
	}
	return data
}

@(private = "file")
_subtree_handle_set :: proc(w: ^World, tH: Transform_Handle, out: ^map[Handle]bool) {
	t := pool_get(&w.transforms, Handle(tH))
	if t == nil do return
	k := Handle(tH)
	k.type_key = .Transform
	out^[k] = true
	for child in t.children {
		_subtree_handle_set(w, Transform_Handle(child.handle), out)
	}
}

@(private = "file")
_sync_subtree_nested_additions :: proc(s: ^Scene, tH: Transform_Handle) {
	if s == nil || len(s.nested_scenes) == 0 do return
	w := ctx_world()
	inside := make(map[Handle]bool, 0, context.temp_allocator)
	_subtree_handle_set(w, tH, &inside)

	_Sync_Item :: struct {
		ns_idx: int,
		depth:  int,
	}
	items := make([dynamic]_Sync_Item, 0, 8, context.temp_allocator)
	for &ns, idx in s.nested_scenes {
		if ns.expand_parent != {} do continue
		if nested_scene_is_root_variant(s, &ns) do continue
		host := nested_scene_resolve_host_handle(s, &ns)
		if host == {} do continue
		hk := Handle(host)
		hk.type_key = .Transform
		if hk not_in inside do continue
		d := 0
		cur := host
		for _ in 0 ..< 128 {
			ct := pool_get(&w.transforms, Handle(cur))
			if ct == nil || ct.parent.handle == {} do break
			cur = Transform_Handle(ct.parent.handle)
			d += 1
		}
		append(&items, _Sync_Item{ns_idx = idx, depth = d})
	}
	// Sync deepest native instances first so child prefabs hosted on added objects
	// record their own additions before outer prefabs snapshot those added objects.
	slice.sort_by(items[:], proc(a, b: _Sync_Item) -> bool { return a.depth > b.depth })
	for it in items {
		nested_scene_sync_live_additions(s, &s.nested_scenes[it.ns_idx])
	}
}

@(private = "file")
_collect_subtree_nested_scenes :: proc(s: ^Scene, tH: Transform_Handle, sf: ^SceneFile) {
	if s == nil || len(s.nested_scenes) == 0 do return
	w := ctx_world()
	inside := make(map[Handle]bool, 0, context.temp_allocator)
	_subtree_handle_set(w, tH, &inside)

	kept_ns := make(map[Local_ID]bool, 0, context.temp_allocator)
	for &ns in s.nested_scenes {
		if ns.expand_parent != {} do continue
		if nested_scene_is_root_variant(s, &ns) do continue
		host := nested_scene_resolve_host_handle(s, &ns)
		if host == {} do continue
		hk := Handle(host)
		hk.type_key = .Transform
		if hk not_in inside do continue
		append(&sf.nested_scenes, ns)
		kept_ns[ns.local_id] = true
	}
	for _, bc in s.breadcrumb_data {
		if kept_ns[bc.scene_instance] {
			append(&sf.breadcrumbs, bc)
		}
	}
	slice.sort_by(sf.breadcrumbs[:], proc(a, b: Breadcrumb) -> bool { return a.local_id < b.local_id })
}

// Destroys the subtree at `tH` like transform_destroy, and drops the records
// of the prefab instances hosted in it so copies, undo and the hierarchy no
// longer slow down with each duplicate/delete/undo cycle.
transform_destroy_with_records :: proc(tH: Transform_Handle) {
	w := ctx_world()
	t := pool_get(&w.transforms, Handle(tH))
	if t == nil do return
	s := t.scene
	if t.nested_owned || s == nil || len(s.nested_scenes) == 0 {
		transform_destroy(tH)
		return
	}
	inside := make(map[Handle]bool, 0, context.temp_allocator)
	_subtree_handle_set(w, tH, &inside)
	in_subtree :: proc(inside: ^map[Handle]bool, h: Transform_Handle) -> bool {
		k := Handle(h)
		k.type_key = .Transform
		return k in inside^
	}
	doomed := make([dynamic]Local_ID, 0, context.temp_allocator)
	for &ns in s.nested_scenes {
		if ns.expand_parent != {} {
			if in_subtree(&inside, ns.expand_parent) do append(&doomed, ns.local_id)
			continue
		}
		if nested_scene_is_root_variant(s, &ns) do continue
		if host := nested_scene_resolve_host_handle(s, &ns); host != {} && in_subtree(&inside, host) {
			append(&doomed, ns.local_id)
		}
	}
	transform_destroy(tH)
	for lid in doomed {
		for i in 0 ..< len(s.nested_scenes) {
			if s.nested_scenes[i].local_id != lid do continue
			breadcrumb_clear_for_nested_scene(s, lid)
			nested_scene_free_owned(&s.nested_scenes[i])
			delete(s.nested_scenes[i].source_of_inst)
			ordered_remove(&s.nested_scenes, i)
			break
		}
	}
}

// Saves a set of live Transform subtrees directly into a standalone `.scene` file on disk
// under a freshly synthesized Root Transform (or appended under the existing scene's Root Transform
// when `append_to_existing` is true) without instantiating or destroying any temporary live Scene or World components.
scene_save_subtrees_to_file :: proc(
	s:                  ^Scene,
	targets:            []Transform_Handle,
	world_positions:    [][3]f32,
	world_rotations:    [][4]f32,
	world_scales:       [][3]f32,
	root_name:          string,
	out_path:           string,
	append_to_existing: bool = false,
) -> bool {
	if s == nil || len(targets) == 0 do return false
	if !path_is_writable_in_active_project(out_path) {
		fmt.printf("[Scene] Refusing to write subtrees outside active project or into read-only/symlink path: %s\n", out_path)
		return false
	}
	_scene_run_before_save_hooks()
	w := ctx_world()
	if w == nil do return false

	root_lid := scene_new_lid(s)

	sf := SceneFile{
		schema_version = SCENE_SCHEMA_VERSION,
		root           = root_lid,
	}
	defer scene_file_destroy_shallow(&sf)

	root_t: Transform
	root_t.local_id     = root_lid
	root_t.is_active    = true
	root_t.name         = strings.clone(len(root_name) > 0 ? root_name : "Root")
	root_t.position     = {0, 0, 0}
	root_t.rotation     = QUAT_IDENTITY
	root_t.scale        = {1, 1, 1}
	root_t.render_layer = 1
	root_t.children     = make([dynamic]Ref, 0, len(targets))
	root_t.components   = make([dynamic]Owned)
	append(&sf.transforms, root_t)

	collected_any := false
	for h, idx in targets {
		if h == {} || !pool_valid(&w.transforms, Handle(h)) do continue
		before_idx := len(sf.transforms)
		_collect_subtree_verbatim(w, h, &sf)
		if len(sf.transforms) <= before_idx do continue

		collected_any = true
		sub_root := &sf.transforms[before_idx]
		sub_root.parent = Ref{pptr = PPtr{local_id = root_lid}}
		if idx < len(world_positions) do sub_root.position = world_positions[idx]
		if idx < len(world_rotations) do sub_root.rotation = world_rotations[idx]
		if idx < len(world_scales)    do sub_root.scale    = world_scales[idx]

		for ti in before_idx ..< len(sf.transforms) {
			sf.transforms[ti].nested_owned = false
		}
		append(&sf.transforms[0].children, Ref{pptr = PPtr{local_id = sub_root.local_id}})
	}

	if !collected_any do return false

	data: []byte
	encoded_merged := false

	// When appending into an existing scene on disk, remap any colliding `Local_ID`s
	// in `sf` (transforms, components, refs, and TLV payloads) so every appended entity
	// gets a unique ID inside `existing_sf`, then transfer directly (zero JSON).
	if append_to_existing && os.exists(out_path) {
		if existing_sf, ok := scene_file_load(out_path); ok && len(existing_sf.transforms) > 0 {
			defer scene_file_destroy(&existing_sf)
			existing_root_lid := existing_sf.root != 0 ? existing_sf.root : existing_sf.transforms[0].local_id
			root_idx := 0
			for tr, ti in existing_sf.transforms {
				if tr.local_id == existing_root_lid {
					root_idx = ti
					break
				}
			}

			used_lids := make(map[Local_ID]bool, len(existing_sf.transforms) + len(existing_sf.components) + len(sf.transforms) + 16, context.temp_allocator)
			max_lid: Local_ID = 0
			_record_used_lid :: proc(used: ^map[Local_ID]bool, mx: ^Local_ID, lid: Local_ID) {
				if lid == 0 do return
				used^[lid] = true
				if lid > mx^ do mx^ = lid
			}
			for tr in existing_sf.transforms {
				_record_used_lid(&used_lids, &max_lid, tr.local_id)
				for c in tr.components do _record_used_lid(&used_lids, &max_lid, c.local_id)
			}
			for comp_tlv in existing_sf.components {
				if cid, cok := tlv_obj_get_lid(comp_tlv); cok {
					_record_used_lid(&used_lids, &max_lid, cid)
				}
			}
			for ns in existing_sf.nested_scenes do _record_used_lid(&used_lids, &max_lid, ns.local_id)
			for bc in existing_sf.breadcrumbs do _record_used_lid(&used_lids, &max_lid, bc.local_id)
			// Ensure minted IDs sit strictly above existing IDs in both scenes.
			for tr in sf.transforms {
				if tr.local_id > max_lid do max_lid = tr.local_id
				for c in tr.components {
					if c.local_id > max_lid do max_lid = c.local_id
				}
			}
			for comp_tlv in sf.components {
				if cid, cok := tlv_obj_get_lid(comp_tlv); cok && cid > max_lid do max_lid = cid
			}

			_Append_Remap_Ctx :: struct {
				used:              ^map[Local_ID]bool,
				next_lid:          Local_ID,
				synth_root_lid:    Local_ID,
				existing_root_lid: Local_ID,
			}
			remap_ctx := _Append_Remap_Ctx{
				used              = &used_lids,
				next_lid          = max_lid,
				synth_root_lid    = root_lid,
				existing_root_lid = existing_root_lid,
			}
			_scene_file_remap_local_ids(&sf, s, proc(user: rawptr, old: Local_ID) -> Local_ID {
				c := cast(^_Append_Remap_Ctx)user
				if old == c.synth_root_lid do return c.existing_root_lid
				if old != 0 && !(old in c.used^) {
					c.used^[old] = true
					return old
				}
				for {
					c.next_lid += 1
					if !(c.next_lid in c.used^) {
						c.used^[c.next_lid] = true
						return c.next_lid
					}
				}
			}, &remap_ctx)

			if len(sf.transforms) > 0 {
				for ch in sf.transforms[0].children {
					append(&existing_sf.transforms[root_idx].children, ch)
				}
				for ti in 1 ..< len(sf.transforms) {
					append(&existing_sf.transforms, sf.transforms[ti])
				}
				if len(sf.transforms) > 1 {
					resize(&sf.transforms, 1)
				}
			}
			for comp_tlv in sf.components {
				append(&existing_sf.components, comp_tlv)
			}
			clear(&sf.components)

			if mbin, mbok := scene_binary_encode(&existing_sf); mbok {
				data = mbin
				encoded_merged = true
			}
		}
	}

	if !encoded_merged {
		// Never silently overwrite an existing scene file when append/merge failed!
		if append_to_existing && os.exists(out_path) {
			fmt.printf("[Scene] Refusing to overwrite existing scene %s after subtree append merge failed\n", out_path)
			return false
		}
		bin, bok := scene_binary_encode(&sf)
		if !bok {
			fmt.printf("[Scene] Failed to encode separated HTSCN001 scene\n")
			return false
		}
		data = bin
	}
	defer delete(data)

	if !os_write_file_atomic(out_path, data) {
		fmt.printf("[Scene] Failed to write separated scene file atomically: %s\n", out_path)
		return false
	}

	if guid, gok := asset_db_get_guid(out_path); gok {
		_prefab_bytes_committed(Asset_GUID(guid), data)
	}
	if asset_db.root_path != "" {
		asset_db_request_refresh()
	}
	fmt.printf("[Scene] Saved separated scene to %s\n", out_path)
	return true
}

// Writes a clean empty `.scene` file on disk with a single Root Transform.
scene_save_empty_to_file :: proc(root_name: string, out_path: string) -> bool {
	if !path_is_writable_in_active_project(out_path) {
		fmt.printf("[Scene] Refusing to create empty scene outside active project or into read-only/symlink path: %s\n", out_path)
		return false
	}
	root_lid := Local_ID(rand.uint64()) & AUTHORED_LID_MASK
	if root_lid == 0 do root_lid = 1
	sf := SceneFile{
		schema_version = SCENE_SCHEMA_VERSION,
		root           = root_lid,
	}
	defer scene_file_destroy_shallow(&sf)

	root_t: Transform
	root_t.local_id     = root_lid
	root_t.is_active    = true
	root_t.name         = strings.clone(len(root_name) > 0 ? root_name : "Root")
	root_t.position     = {0, 0, 0}
	root_t.rotation     = QUAT_IDENTITY
	root_t.scale        = {1, 1, 1}
	root_t.render_layer = 1
	root_t.children     = make([dynamic]Ref)
	root_t.components   = make([dynamic]Owned)
	append(&sf.transforms, root_t)

	data, bin_ok := scene_binary_encode(&sf)
	if !bin_ok do return false
	defer delete(data)

	if !os_write_file_atomic(out_path, data) do return false
	if asset_db.root_path != "" {
		asset_db_request_refresh()
	}
	return true
}

scene_paste_subtree :: proc(data: []byte, parent: Transform_Handle) -> Transform_Handle {
	if parent == {} || len(data) == 0 do return {}
	w := ctx_world()
	if !pool_valid(&w.transforms, Handle(parent)) do return {}

	sf: SceneFile
	if err := scene_file_unmarshal(data, &sf); err != nil {
		fmt.printf("[Scene] Failed to unmarshal subtree: %v\n", err)
		return {}
	}
	defer scene_file_destroy(&sf)

	pt := pool_get(&w.transforms, Handle(parent))
	s := pt.scene

	_scene_file_remap_local_ids(&sf, s)
	root_tH := _scene_load_as_child(&sf, parent, s)
	// Resolve builds the AUTHORING structures (live prefab-content/override split
	// the inspector edits through). The standalone app only needs the objects, so
	// this is an editor-binary question, not a gameplay-state one - Simulate must
	// keep resolving or prefabs break mid-run.
	if root_tH != {} && application_is_editor() {
		_scene_resolve_nested_in_subtree(root_tH)
	}
	return root_tH
}

scene_duplicate_subtree :: proc(tH: Transform_Handle) -> Transform_Handle {
	w := ctx_world()
	t := pool_get(&w.transforms, Handle(tH))
	if t == nil do return {}

	parent := Transform_Handle(t.parent.handle)
	if !pool_valid(&w.transforms, Handle(parent)) do return {}

	data := scene_copy_subtree(tH)
	defer delete(data)

	return scene_paste_subtree(data, parent)
}
