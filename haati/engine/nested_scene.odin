package engine

import "core:mem"
import "core:slice"
import "core:strings"
import "base:runtime"
import "core:os"
import "core:fmt"
import "core:encoding/uuid"

// Unity-style override target: a PPtr directly carrying (deepest_prefab_guid,
// projected_lid). The owning NestedScene supplies the implicit `scene_instance`,
// matching Unity's PrefabInstance.m_Modifications[i].target = {fileID, guid}.
//
// For shallow overrides (the target lives in `ns.source_prefab`), `target.guid`
// equals `ns.source_prefab` and `target.local_id` is the row's lid in that prefab.
//
// For deep overrides (target lives N levels below `ns.source_prefab`),
// `target.guid` names the deepest prefab and `target.local_id` is the leaf
// prefab-namespace lid XOR-projected through every inner NS's
// `local_id_in_parent` on the way up. Same-prefab-instantiated-twice yields
// distinct projected lids per outer instance.
Override :: struct {
    target:        PPtr,
    property_path: string,
    value:         Scene_TLV,
}

// Breadcrumb is a stripped placeholder modeled after Unity's stripped objects.
// Each instance of a cross-scene Handle reference (deep override target,
// Ref_Local picker into a nested-owned object, NS host peg) gets a Breadcrumb
// in the host scene file. Resolution at load:
//   * (scene_instance, scene_source) → walk the runtime NS tree from the
//     anchor to find the matching destination.
//   * For depth-1 (target lives directly in scene_instance's source_prefab),
//     scene_source.guid == that prefab's GUID and scene_source.local_id is the
//     prefab-namespace lid.
//   * For depth-N (target lives N levels deep through inner NSs), scene_source
//     names the deepest prefab; resolution searches s.nested_scenes for an NS
//     descending from scene_instance whose source_prefab matches and contains
//     the target.
// LIMITATION: Same-prefab-instantiated-twice along one chain ambiguates. This
// matches Unity's model only when XOR projection is added (planned migration
// stages 2-3, see docs/UnityStyleMigration.md).
Breadcrumb :: struct {
    local_id:           Local_ID,  // referrer will use this local_id for resolving
    scene_source:       PPtr,      // final destination: (deepest prefab guid, local_id in that prefab)
    scene_instance:     Local_ID,  // local_id of NestedScene record this breadcrumb is anchored to
}

pptr_equals :: proc(a, b: PPtr) -> bool {
	return a.local_id == b.local_id && a.guid == b.guid
}

scene_file_remap_merge_metadata :: proc(sf: ^SceneFile, s: ^Scene) {
	if s == nil do return
	used := make(map[Local_ID]bool, context.temp_allocator)
	for lid, _ in s.local_ids.forward {
		used[lid] = true
	}
	for lid, _ in s.breadcrumb_data {
		used[lid] = true
	}
	for ns in s.nested_scenes {
		used[ns.local_id] = true
	}

	ns_remap := make(map[Local_ID]Local_ID, context.temp_allocator)
	for &ns in sf.nested_scenes {
		old := ns.local_id
		// Capture the file-stable lid before any potential remap. For NSs
		// loaded from a prefab file this preserves the prefab-namespace lid
		// used as the projection key in deep-target XOR encoding. For NSs
		// already carrying a non-zero local_id_in_parent (round-tripped via
		// outer scene file), keep the existing value.
		if ns.local_id_in_parent == 0 {
			ns.local_id_in_parent = old
		}
		if used[old] {
			new_id := scene_new_lid(s)
			ns_remap[old] = new_id
			ns.local_id = new_id
			used[new_id] = true
		} else {
			used[old] = true
		}
	}

	for &bc in sf.breadcrumbs {
		if new_inst, ok := ns_remap[bc.scene_instance]; ok {
			bc.scene_instance = new_inst
		}
	}

	bc_remap := make(map[Local_ID]Local_ID, context.temp_allocator)
	for &bc in sf.breadcrumbs {
		old := bc.local_id
		if used[old] {
			new_id := scene_new_lid(s)
			bc_remap[old] = new_id
			bc.local_id = new_id
			used[new_id] = true
		} else {
			used[old] = true
		}
	}

	for &ns in sf.nested_scenes {
		if new_bid, ok := bc_remap[ns.host_breadcrumb_id]; ok {
			ns.host_breadcrumb_id = new_bid
		}
	}
}

// Zero-JSON binary TLV baking of shallow overrides into `raw` (the scene bytes
// for the prefab whose GUID is `prefab_guid`). Deep overrides (target.guid !=
// prefab_guid) are skipped — they apply at their own level.
nested_scene_apply_overrides :: proc(raw: []byte, overrides: []Override, prefab_guid: Asset_GUID = {}) -> []byte {
	if len(overrides) == 0 do return raw

	prev_alloc := context.allocator
	context.allocator = context.temp_allocator
	defer context.allocator = prev_alloc

	sf: SceneFile
	if scene_file_unmarshal(raw, &sf) != nil do return raw

	skip_filter := asset_guid_is_empty(prefab_guid)
	modified := false
	for ov in overrides {
		if !skip_filter && ov.target.guid != prefab_guid do continue
		if len(ov.value) == 0 do continue

		patched := false
		for &tr in sf.transforms {
			if tr.local_id != ov.target.local_id do continue
			if fp, ftid, ok := _nested_revert_field_ptr(&tr, Transform, ov.property_path); ok && fp != nil {
				if fti := type_info_of(ftid); fti != nil && fti.size > 0 {
					tmp_buf := make([]u8, fti.size, context.temp_allocator)
					if tlv_decode_into(ov.value, raw_data(tmp_buf), ftid, context.temp_allocator) {
						mem.copy(fp, raw_data(tmp_buf), fti.size)
						modified = true
					}
				}
			}
			patched = true
			break
		}
		if patched do continue

		for &comp in sf.components {
			lid, lid_ok := tlv_obj_get_lid(comp)
			if !lid_ok || lid != ov.target.local_id do continue
			if updated, uok := tlv_obj_set_path(comp, ov.property_path, ov.value, context.temp_allocator); uok {
				comp = updated
				modified = true
			}
			break
		}
	}

	if !modified do return raw
	data, bok := scene_binary_encode(&sf, prev_alloc)
	if !bok do return raw
	return data
}

// Structural edits on an instance's components/objects, baked directly into the
// binary SceneFile without any JSON DOM round-trip.
nested_scene_apply_component_edits :: proc(
	raw: []byte,
	removed: []Removed_Component,
	added: []Added_Component,
	prefab_guid: Asset_GUID = {},
	removed_objs: []Removed_Object = nil,
	added_objs: []Added_Object = nil,
	out_added_lids: ^map[Local_ID]bool = nil,
) -> []byte {
	if len(removed) == 0 && len(added) == 0 && len(removed_objs) == 0 && len(added_objs) == 0 do return raw

	prev_alloc := context.allocator
	context.allocator = context.temp_allocator
	defer context.allocator = prev_alloc

	sf: SceneFile
	if scene_file_unmarshal(raw, &sf) != nil do return raw

	skip_filter := asset_guid_is_empty(prefab_guid)

	// --- Removals: drop the component TLV record AND the owner's components entry.
	for rc in removed {
		if !skip_filter && rc.target.guid != prefab_guid do continue
		_sf_remove_component_row(&sf, rc.target.local_id)
	}

	// --- Additions: stamp __type + base.local_id on the binary TLV and link under owner transform.
	for ac in added {
		if !skip_filter && ac.owner.guid != prefab_guid do continue
		_sf_add_component_row(&sf, ac, out_added_lids)
	}

	// --- Removed objects: drop the subtree and unlink it from its parent.
	for ro in removed_objs {
		if !skip_filter && ro.target.guid != prefab_guid do continue
		_sf_remove_object_subtree(&sf, ro.target.local_id)
	}

	// --- Added objects: graft the stored SceneFile fragment under its prefab parent.
	for ao in added_objs {
		if !skip_filter && ao.parent.guid != prefab_guid do continue
		_sf_add_object_subtree(&sf, ao, out_added_lids)
	}

	data, bok := scene_binary_encode(&sf, prev_alloc)
	if !bok do return raw
	return data
}

@(private)
_sf_remove_object_subtree :: proc(sf: ^SceneFile, lid: Local_ID) {
	doomed := make(map[Local_ID]bool, 0, context.temp_allocator)
	doomed[lid] = true
	for {
		grew := false
		for &tr in sf.transforms {
			if tr.local_id in doomed do continue
			if p := tr.parent.pptr.local_id; p != 0 && p in doomed {
				doomed[tr.local_id] = true
				grew = true
			}
		}
		if !grew do break
	}

	doomed_comps := make(map[Local_ID]bool, 0, context.temp_allocator)
	for &tr in sf.transforms {
		if !(tr.local_id in doomed) do continue
		for c in tr.components {
			if c.local_id != 0 do doomed_comps[c.local_id] = true
		}
	}

	cw := 0
	for c in sf.components {
		if clid, cok := tlv_obj_get_lid(c); cok && clid in doomed_comps do continue
		sf.components[cw] = c
		cw += 1
	}
	resize(&sf.components, cw)

	for &tr in sf.transforms {
		if tr.local_id in doomed do continue
		w := 0
		for ch in tr.children {
			if ch.pptr.local_id != 0 && ch.pptr.local_id in doomed do continue
			tr.children[w] = ch
			w += 1
		}
		resize(&tr.children, w)
	}

	tw := 0
	for tr in sf.transforms {
		if tr.local_id in doomed do continue
		sf.transforms[tw] = tr
		tw += 1
	}
	resize(&sf.transforms, tw)
}

@(private)
_sf_add_object_subtree :: proc(sf: ^SceneFile, ao: Added_Object, out_added_lids: ^map[Local_ID]bool = nil) {
	if len(ao.data) == 0 do return
	parent_idx := -1
	for &tr, idx in sf.transforms {
		if tr.local_id == ao.parent.local_id {
			parent_idx = idx
			break
		}
	}
	if parent_idx < 0 do return

	frag: SceneFile
	if scene_file_unmarshal(ao.data, &frag) != nil do return
	defer scene_file_destroy(&frag)

	// Deduplicate by Local_ID so applying an Added_Object into a Base prefab can never
	// append colliding duplicate transforms, components, or child references.
	existing_t := make(map[Local_ID]bool, len(sf.transforms), context.temp_allocator)
	for &tr in sf.transforms do existing_t[tr.local_id] = true
	existing_c := make(map[Local_ID]bool, len(sf.components), context.temp_allocator)
	for c in sf.components {
		if clid, cok := tlv_obj_get_lid(c); cok do existing_c[clid] = true
	}

	for &tr in frag.transforms {
		if tr.local_id in existing_t do continue
		if tr.local_id == ao.local_id {
			tr.parent = Ref{pptr = PPtr{local_id = ao.parent.local_id}}
		}
		tr_copy := tr
		tr_copy.name = strings.clone(tr.name)
		tr_copy.children = make([dynamic]Ref, len(tr.children))
		copy(tr_copy.children[:], tr.children[:])
		tr_copy.components = make([dynamic]Owned, len(tr.components))
		copy(tr_copy.components[:], tr.components[:])
		append(&sf.transforms, tr_copy)
		existing_t[tr.local_id] = true
		if out_added_lids != nil && tr.local_id != 0 do out_added_lids[tr.local_id] = true
	}
	for c in frag.components {
		if clid, cok := tlv_obj_get_lid(c); cok {
			if clid in existing_c do continue
			if out_added_lids != nil && clid != 0 do out_added_lids[clid] = true
		}
		c_copy := make([]byte, len(c))
		copy(c_copy, c)
		append(&sf.components, c_copy)
	}
	has_child := false
	for ch in sf.transforms[parent_idx].children {
		if ch.pptr.local_id == ao.local_id { has_child = true; break }
	}
	if !has_child {
		append(&sf.transforms[parent_idx].children, Ref{pptr = PPtr{local_id = ao.local_id}})
	}
}

@(private)
_sf_remove_component_row :: proc(sf: ^SceneFile, lid: Local_ID) {
	for c, idx in sf.components {
		if clid, cok := tlv_obj_get_lid(c); cok && clid == lid {
			ordered_remove(&sf.components, idx)
			break
		}
	}
	for &tr in sf.transforms {
		for entry, ei in tr.components {
			if entry.local_id == lid {
				ordered_remove(&tr.components, ei)
				return
			}
		}
	}
}

@(private)
_sf_add_component_row :: proc(sf: ^SceneFile, ac: Added_Component, out_added_lids: ^map[Local_ID]bool = nil) {
	if !tlv_validate_full(ac.data) do return
	owner_idx := -1
	for &tr, idx in sf.transforms {
		if tr.local_id == ac.owner.local_id {
			owner_idx = idx
			break
		}
	}
	if owner_idx < 0 do return

	for c in sf.components {
		if clid, cok := tlv_obj_get_lid(c); cok && clid == ac.local_id do return
	}

	stamped, sok := tlv_obj_stamp_component(ac.data, ac.type_guid, ac.local_id, context.temp_allocator)
	if !sok do return
	append(&sf.components, stamped)
	has_owned := false
	for o in sf.transforms[owner_idx].components {
		if o.local_id == ac.local_id { has_owned = true; break }
	}
	if !has_owned {
		append(&sf.transforms[owner_idx].components, Owned{local_id = ac.local_id})
	}
	if out_added_lids != nil && ac.local_id != 0 do out_added_lids[ac.local_id] = true
}

// Component-set difference between a prefab baseline and an instance's live
// content directly over binary SceneFiles (zero JSON).
nested_scene_diff_component_sets :: proc(
	base_raw, work_raw: []byte,
	prefab_guid: Asset_GUID,
	live_added: ^map[Local_ID]bool,
) -> (removed: []Removed_Component, added: []Added_Component, ok: bool) {
	prev_alloc := context.allocator
	context.allocator = context.temp_allocator
	defer context.allocator = prev_alloc

	base_sf, work_sf: SceneFile
	if scene_file_unmarshal(base_raw, &base_sf) != nil do return nil, nil, false
	if scene_file_unmarshal(work_raw, &work_sf) != nil do return nil, nil, false

	base_lids := make(map[Local_ID]bool, len(base_sf.components), context.temp_allocator)
	work_lids := make(map[Local_ID]bool, len(work_sf.components), context.temp_allocator)
	base_comp_owner := make(map[Local_ID]Local_ID, len(base_sf.components), context.temp_allocator)
	work_tr_lids := make(map[Local_ID]bool, len(work_sf.transforms), context.temp_allocator)
	for &tr in base_sf.transforms {
		for entry in tr.components {
			if entry.local_id != 0 do base_comp_owner[entry.local_id] = tr.local_id
		}
	}
	for &tr in work_sf.transforms {
		if tr.local_id != 0 do work_tr_lids[tr.local_id] = true
	}
	for c in base_sf.components {
		if lid, lok := tlv_obj_get_lid(c); lok && lid != 0 do base_lids[lid] = true
	}
	for c in work_sf.components {
		if lid, lok := tlv_obj_get_lid(c); lok && lid != 0 do work_lids[lid] = true
	}

	rem := make([dynamic]Removed_Component, context.temp_allocator)
	for lid in base_lids {
		if lid in work_lids do continue
		// Skip components whose owning transform was itself removed (already covered by removed_objects).
		if own, has_own := base_comp_owner[lid]; has_own && !(own in work_tr_lids) do continue
		append(&rem, Removed_Component{target = PPtr{guid = prefab_guid, local_id = lid}})
	}

	add := make([dynamic]Added_Component, context.temp_allocator)
	for c in work_sf.components {
		lid, lok := tlv_obj_get_lid(c)
		if !lok || lid == 0 || lid in base_lids do continue
		if live_added != nil && !(lid in live_added^) do continue
		_, type_guid, tg_ok := tlv_obj_get_type_guid(c)
		if !tg_ok || type_guid == "" do continue
		owner_lid := Local_ID(0)
		find_owner: for &tr in work_sf.transforms {
			for entry in tr.components {
				if entry.local_id == lid {
					owner_lid = tr.local_id
					break find_owner
				}
			}
		}
		if owner_lid == 0 do continue
		append(&add, Added_Component{
			owner     = PPtr{guid = prefab_guid, local_id = owner_lid},
			local_id  = lid,
			type_guid = type_guid,
			data      = c,
		})
	}
	return rem[:], add[:], true
}

nested_scene_diff_overrides :: proc(base_raw: []byte, work_raw: []byte, prefab_guid: Asset_GUID = {}) -> [dynamic]Override {
	out := make([dynamic]Override)
	if !scene_bytes_is_binary(base_raw) || !scene_bytes_is_binary(work_raw) do return out

	prev := context.allocator
	context.allocator = context.temp_allocator
	base_sf, work_sf: SceneFile
	bok := scene_binary_decode(base_raw, &base_sf, context.temp_allocator)
	wok := scene_binary_decode(work_raw, &work_sf, context.temp_allocator)
	context.allocator = prev
	if !bok || !wok do return out

	// Diff Transforms by local_id directly through temp binary TLV (zero JSON).
	base_tr_by_id := make(map[Local_ID]^Transform, len(base_sf.transforms), context.temp_allocator)
	for &bt in base_sf.transforms {
		if !(bt.local_id in base_tr_by_id) do base_tr_by_id[bt.local_id] = &bt
	}
	for &wt in work_sf.transforms {
		if bt, has := base_tr_by_id[wt.local_id]; has {
			btlv, ok1 := tlv_encode_any(bt, typeid_of(Transform), context.temp_allocator)
			wtlv, ok2 := tlv_encode_any(&wt, typeid_of(Transform), context.temp_allocator)
			if ok1 && ok2 {
				tlv_diff_objects_typed(btlv, wtlv, "", PPtr{guid = prefab_guid, local_id = wt.local_id}, &out, typeid_of(Transform))
			}
		}
	}

	// Diff Components directly over their pre-encoded binary TLV slices (zero encode/decode!).
	base_comp_by_id := make(map[Local_ID]Scene_TLV, len(base_sf.components), context.temp_allocator)
	for bc in base_sf.components {
		if bid, bid_ok := tlv_obj_get_lid(bc); bid_ok && !(bid in base_comp_by_id) {
			base_comp_by_id[bid] = bc
		}
	}
	for wc in work_sf.components {
		tid, tid_ok := tlv_obj_get_lid(wc)
		if !tid_ok do continue
		if bc, has := base_comp_by_id[tid]; has {
			tlv_diff_objects(bc, wc, "", PPtr{guid = prefab_guid, local_id = tid}, &out)
		}
	}

	slice.sort_by(out[:], proc(a, b: Override) -> bool {
		if a.target.local_id != b.target.local_id do return a.target.local_id < b.target.local_id
		ga := transmute(u128be)a.target.guid
		gb := transmute(u128be)b.target.guid
		if ga != gb do return ga < gb
		return a.property_path < b.property_path
	})

	return out
}

NestedScene :: struct {
    local_id:             Local_ID,
    // For native NSs this equals `local_id`. For inner NSs this is the NS's
    // file-stable lid in its parent prefab file (before any host-scene remap).
    // Used as the projection key for Unity-style XOR-encoded deep-target
    // disambiguation: same-prefab-instantiated-twice yields different
    // local_id_in_parent values across the two outer-prefab PrefabInstances,
    // so projecting a deep object's lid through them produces unique results.
    local_id_in_parent:   Local_ID,
    source_prefab:        Asset_GUID,
    transform_parent:     Local_ID,
    host_breadcrumb_id:   Local_ID,
    sibling_index:        int,
    source_root_id:       Local_ID `json:"-"`,
    expand_parent:        Transform_Handle `json:"-"`,
    overrides:            [dynamic]Override,
    // Components removed from / added to this instance's content. Separate
    // lists rather than Override entries (Unity's m_RemovedComponents /
    // m_AddedComponents): an Override names a FIELD to patch, which cannot
    // express "this component is not here" or "this component is extra".
    removed_components:   [dynamic]Removed_Component,
    added_components:     [dynamic]Added_Component,
    removed_objects:      [dynamic]Removed_Object,
    added_objects:        [dynamic]Added_Object,
    // Runtime instance-lid -> source-prefab-lid map, rebuilt on every resolve
    // (Unity: m_CorrespondingSourceObject). Instance lids are composed
    // deterministically (nested_lid_compose) so source->instance needs no map;
    // this is the inverse for override capture, which must write source lids.
    source_of_inst:       map[Local_ID]Local_ID `json:"-"`,
}

// Frees everything a NestedScene record owns. One proc so a new owned list
// (removed/added components) can't be missed at one of the teardown sites.
// `source_of_inst` is NOT freed here — some callers purge instance lids
// through it first and delete it themselves.
nested_scene_free_owned :: proc(ns: ^NestedScene) {
    if ns == nil do return
    for &ov in ns.overrides {
        delete(ov.property_path)
        delete(ov.value)
    }
    delete(ns.overrides)
    ns.overrides = nil
    delete(ns.removed_components)
    ns.removed_components = nil
    for &ac in ns.added_components {
        delete(ac.type_guid)
        delete(ac.data)
    }
    delete(ns.added_components)
    ns.added_components = nil
    delete(ns.removed_objects)
    ns.removed_objects = nil
    for &ao in ns.added_objects {
        delete(ao.data)
    }
    delete(ns.added_objects)
    ns.added_objects = nil
}

// What an instance records on top of its prefab: the five owned lists of a
// NestedScene, deep-copied. The editor's Prefab Apply undo keeps one from
// before and one from after an Apply, and puts the right one back.
Nested_Records :: struct {
    overrides:          [dynamic]Override,
    removed_components: [dynamic]Removed_Component,
    added_components:   [dynamic]Added_Component,
    removed_objects:    [dynamic]Removed_Object,
    added_objects:      [dynamic]Added_Object,
}

nested_records_capture :: proc(ns: ^NestedScene) -> Nested_Records {
    if ns == nil do return {}
    return _nested_records_clone(Nested_Records{
        overrides          = ns.overrides,
        removed_components = ns.removed_components,
        added_components   = ns.added_components,
        removed_objects    = ns.removed_objects,
        added_objects      = ns.added_objects,
    })
}

// Replaces the record's lists with copies of `r` (r stays owned by the caller).
nested_records_restore :: proc(ns: ^NestedScene, r: Nested_Records) {
    if ns == nil do return
    nested_scene_free_owned(ns)
    c := _nested_records_clone(r)
    ns.overrides          = c.overrides
    ns.removed_components = c.removed_components
    ns.added_components   = c.added_components
    ns.removed_objects    = c.removed_objects
    ns.added_objects      = c.added_objects
}

nested_records_destroy :: proc(r: ^Nested_Records) {
    tmp := NestedScene{
        overrides          = r.overrides,
        removed_components = r.removed_components,
        added_components   = r.added_components,
        removed_objects    = r.removed_objects,
        added_objects      = r.added_objects,
    }
    nested_scene_free_owned(&tmp)
    r^ = {}
}

@(private = "file")
_nested_records_clone :: proc(r: Nested_Records) -> Nested_Records {
    tmp := NestedScene{
        overrides          = r.overrides,
        removed_components = r.removed_components,
        added_components   = r.added_components,
        removed_objects    = r.removed_objects,
        added_objects      = r.added_objects,
    }
    cloned := _clone_nested_scene_owned(&tmp)
    return {
        overrides          = cloned.overrides,
        removed_components = cloned.removed_components,
        added_components   = cloned.added_components,
        removed_objects    = cloned.removed_objects,
        added_objects      = cloned.added_objects,
    }
}

// A component the prefab declares that this instance does NOT have. `target`
// names the component row in the prefab it lives in, encoded exactly like
// Override.target (deep targets XOR-projected up the chain), so one resolution
// rule serves both.
Removed_Component :: struct {
    target: PPtr,
}

// A component this instance has that its prefab does not. The component data
// is carried as a binary Scene_TLV record so it survives without a row in any
// prefab file; `owner` names the prefab transform it hangs off (Override.target
// encoding), and `local_id` is the lid its record uses within this scene file.
Added_Component :: struct {
    owner:     PPtr,
    local_id:  Local_ID,
    type_guid: string,
    data:      Scene_TLV, // the component's serialized binary TLV fields
}

// An OBJECT the prefab declares that this instance does NOT have. Removing an
// object takes its whole subtree with it — the prefab's own structure decides
// what "below" means (Unity: m_RemovedGameObjects).
Removed_Object :: struct {
    target: PPtr,
}

// A transform subtree the host added under this instance's prefab content
// (Unity: m_AddedGameObjects). It has no row in any prefab file, so it carries
// its own content as a binary HTSCN001 SceneFile fragment.
Added_Object :: struct {
    parent:   PPtr,     // the prefab transform the subtree hangs off
    local_id: Local_ID, // the subtree root's lid
    data:     []u8,     // binary HTSCN001 SceneFile fragment: transforms + their components
}

// Deterministic instance lid for one object of a materialized prefab instance —
// Unity computes instanced-object fileIDs the same way (a hash of the source
// fileID and the PrefabInstance id). Determinism is what lets references into
// nested content be plain lids that survive save/reload. The result is tagged
// with bit 52 (never collides with counter-minted authored lids) and kept
// below 2^53 so a lid survives any f64/json round-trip exactly.
INSTANCE_LID_BIT :: Local_ID(1) << 52

nested_lid_compose :: proc(instance_key: Local_ID, source_lid: Local_ID) -> Local_ID {
    h := u64(instance_key) * 0x9E3779B97F4A7C15
    h ~= u64(source_lid) + 0x9E3779B97F4A7C15 + (h << 6) + (h >> 2)
    h *= 0xBF58476D1CE4E5B9
    h ~= h >> 27
    return Local_ID(i64(h) & ((1 << 52) - 1)) | INSTANCE_LID_BIT
}

// The runtime lid of `source_lid` inside `ns`'s materialized instance. The
// prefab's root is absorbed into the host transform, so it maps to the host's
// own lid rather than a composed one.
nested_scene_instance_lid :: proc(s: ^Scene, ns: ^NestedScene, source_lid: Local_ID) -> Local_ID {
    if source_lid == ns.source_root_id {
        w := ctx_world()
        host_tH := nested_scene_resolve_host_handle(s, ns)
        if host_t := pool_get(&w.transforms, Handle(host_tH)); host_t != nil {
            return host_t.local_id
        }
    }
    // A ROOT VARIANT loads its base directly into this scene, keeping the base's
    // own lids (_variant_materialize_root) — no projection runs, so
    // source_of_inst stays empty and source lid IS live lid. Composing here
    // would invent a lid nothing is registered under, and every lookup keyed
    // through this proc (revert, override display) would silently miss.
    if nested_scene_is_root_variant(s, ns) do return source_lid
    return nested_lid_compose(ns.local_id, source_lid)
}

// Remove a torn-down instance's composed lids from the scene bimap (the host
// lid stays — it is host-authored). Stale entries would dangle on destroyed
// handles until the next resolve overwrote them.
_ns_purge_instance_lids :: proc(s: ^Scene, ns: ^NestedScene) {
    if s == nil || ns == nil do return
    for lid in ns.source_of_inst {
        if lid & INSTANCE_LID_BIT != 0 do bimap_remove_by_key(&s.local_ids, lid)
    }
}

transform_is_nested_owned :: proc(tH: Transform_Handle) -> bool {
    w := ctx_world()
    t := pool_get(&w.transforms, Handle(tH))
    if t == nil do return false
    return t.nested_owned
}

@(private = "file")
_walk_ancestor_nested_host :: proc(tH: Transform_Handle, allow_nested_owned: bool, stop_at_first_non_owned: bool) -> Transform_Handle {
    w := ctx_world()
    current := tH
    for _ in 0 ..< 4096 {
        if !pool_valid(&w.transforms, Handle(current)) do return {}
        t := pool_get(&w.transforms, Handle(current))
        if t == nil do return {}
        if allow_nested_owned || !t.nested_owned {
            if scene_find_nested_scene_for_host(t.scene, current) != nil do return current
            if stop_at_first_non_owned && !t.nested_owned do return {}
        }
        current = Transform_Handle(t.parent.handle)
    }
    return {}
}

transform_find_nested_host :: proc(tH: Transform_Handle) -> Transform_Handle {
    return _walk_ancestor_nested_host(tH, false, false)
}

transform_immediate_nested_host :: proc(tH: Transform_Handle) -> Transform_Handle {
    return _walk_ancestor_nested_host(tH, true, false)
}

transform_nested_enclosing_host :: proc(tH: Transform_Handle) -> Transform_Handle {
    return _walk_ancestor_nested_host(tH, false, true)
}

@(private = "file")
_transform_is_descendant_or_self :: proc(tH, ancestorH: Transform_Handle) -> bool {
	w := ctx_world()
	h := tH
	for _ in 0 ..< 4096 {
		if h == ancestorH do return true
		t := pool_get(&w.transforms, Handle(h))
		if t == nil do return false
		if t.parent.handle == {} do return false
		h = Transform_Handle(t.parent.handle)
	}
	return false
}

@(private = "file")
_nested_scene_scan_hosts_for_lid :: proc(s: ^Scene, ns: ^NestedScene, lid: Local_ID) -> (Transform_Handle, int) {
	if s == nil || ns == nil || lid == 0 do return {}, 0
	if ns.host_breadcrumb_id != 0 {
		bc, ok := breadcrumb_get(s, ns.host_breadcrumb_id)
		if !ok || bc.scene_instance != ns.local_id do return {}, 0
		if !asset_guid_is_empty(bc.scene_source.guid) do return {}, 0
		if bc.scene_source.local_id != lid do return {}, 0
	}
	w := ctx_world()
	first: Transform_Handle = {}
	n := 0
	it := pool_iterator(&w.transforms)
	for tt, h in pool_next(&it) {
		if tt.scene != s || tt.local_id != lid do continue
		h := h
		h.type_key = .Transform
		tH := Transform_Handle(h)
		if ns.expand_parent != {} {
			if !tt.nested_owned do continue
			if !_transform_is_descendant_or_self(tH, ns.expand_parent) do continue
		} else {
			// A native NS's host is host-authored — never nested_owned. Without
			// this filter, absorbed prefab content whose (prefab-namespace) lid
			// happens to equal the host's lid makes the scan ambiguous (n > 1)
			// and host identification fails.
			if tt.nested_owned do continue
		}
		if n == 0 do first = tH
		n += 1
	}
	return first, n
}

nested_row_direct_for_host :: proc(s: ^Scene, host_tH: Transform_Handle) -> ^NestedScene {
	ht := pool_get(&ctx_world().transforms, Handle(host_tH))
	if ht == nil || ht.scene != s || ht.nested_owned do return nil
	for &on in s.nested_scenes {
		if on.transform_parent == ht.local_id {
			return &on
		}
	}
	return nil
}

nested_scene_hosts_transform :: proc(s: ^Scene, ns: ^NestedScene, host_tH: Transform_Handle) -> bool {
	if s == nil do return false
	t := pool_get(&ctx_world().transforms, Handle(host_tH))
	if t == nil || t.scene != s do return false
	if ns.expand_parent != {} {
		if !_transform_is_descendant_or_self(host_tH, ns.expand_parent) {
			return false
		}
	}
	if ns.host_breadcrumb_id != 0 {
		bc, ok := breadcrumb_get(s, ns.host_breadcrumb_id)
		if !ok || bc.scene_instance != ns.local_id do return false
		if !asset_guid_is_empty(bc.scene_source.guid) do return false
		lid := bc.scene_source.local_id

		if !t.nested_owned {
			if dir := nested_row_direct_for_host(s, host_tH); dir != nil {
				if ns.source_prefab != dir.source_prefab {
					return false
				}
			}
		}

		if t.nested_owned && t.local_id == lid {
			if ns.expand_parent != {} {
				// The descendant-or-self check at the top of this proc already
				// scoped host_tH to ns.expand_parent's subtree. Within that
				// subtree, the breadcrumb's scene_source.local_id uniquely
				// identifies the host transform (each inner NS in the parent
				// prefab has a distinct transform_parent). transform_find_nested_host
				// would walk past the immediate inner host all the way to the
				// outermost native host, which gave wrong answers for chains
				// 3+ levels deep — so don't use it here.
				return true
			}
			if dir := nested_row_direct_for_host(s, transform_find_nested_host(host_tH)); dir != nil {
				return ns.source_prefab != dir.source_prefab
			}
			return false
		}

		if h, ok2 := bimap_get(&s.local_ids, lid); ok2 {
			return h == Handle(host_tH)
		}
		want, n := _nested_scene_scan_hosts_for_lid(s, ns, lid)
		return n == 1 && want == host_tH
	}
	if ns.transform_parent != t.local_id do return false
	if h, ok2 := bimap_get(&s.local_ids, ns.transform_parent); ok2 {
		return h == Handle(host_tH)
	}
	want, n := _nested_scene_scan_hosts_for_lid(s, ns, ns.transform_parent)
	return n == 1 && want == host_tH
}

// On-disk / freshly-loaded marker for a variant's root NestedScene:
// transform_parent == 0 (no host transform in the file) and native
// (expand_parent == {}). At load this is rebound to a synthesized placeholder
// host so resolution/inspector/save treat it as an ordinary hosted NS; save
// writes transform_parent back to 0.
nested_scene_is_root :: proc(ns: ^NestedScene) -> bool {
	return ns != nil && ns.transform_parent == 0 && ns.expand_parent == {}
}

// Runtime marker for a loaded variant's root NS: a native NS (expand_parent
// == {}) whose host transform IS the scene root (the synthesized placeholder).
// Used by save to write transform_parent back to 0 and to avoid emitting the
// placeholder as a transform.
nested_scene_is_root_variant :: proc(s: ^Scene, ns: ^NestedScene) -> bool {
	if s == nil || ns == nil || ns.expand_parent != {} do return false
	if s.root.handle == {} do return false
	host := nested_scene_resolve_host_handle(s, ns)
	return host != {} && Handle(host) == s.root.handle
}

nested_scene_resolve_host_handle :: proc(s: ^Scene, ns: ^NestedScene) -> Transform_Handle {
	if s == nil || ns == nil do return {}

	lid := ns.transform_parent
	if ns.host_breadcrumb_id != 0 {
		bc, ok := breadcrumb_get(s, ns.host_breadcrumb_id)
		if !ok || bc.scene_instance != ns.local_id do return {}
		if !asset_guid_is_empty(bc.scene_source.guid) do return {}
		lid = bc.scene_source.local_id
	}

	if ns.expand_parent != {} {
		first, n := _nested_scene_scan_hosts_for_lid(s, ns, lid)
		if n == 1 do return first
		return {}
	}

	if h, ok2 := bimap_get(&s.local_ids, lid); ok2 {
		cand := Transform_Handle(h)
		if nested_scene_hosts_transform(s, ns, cand) do return cand
	}
	first, n := _nested_scene_scan_hosts_for_lid(s, ns, lid)
	if n == 1 do return first
	return {}
}

nested_scene_attach_host_breadcrumb :: proc(s: ^Scene, ns: ^NestedScene, host_local_id: Local_ID) -> bool {
    if s == nil || ns == nil || host_local_id == 0 do return false
    peg := scene_new_lid(s)
    if !scene_breadcrumb_put(
        s,
        Breadcrumb{
            local_id       = peg,
            scene_source   = PPtr{local_id = host_local_id, guid = Asset_GUID{}},
            scene_instance = ns.local_id,
        },
    ) {
        return false
    }
    ns.host_breadcrumb_id = peg
    return true
}

nested_scene_ensure_host_pegs :: proc(s: ^Scene) {
    if s == nil do return
    for &ns in s.nested_scenes {
        if ns.host_breadcrumb_id != 0 do continue
        if ns.transform_parent == 0 do continue
        nested_scene_attach_host_breadcrumb(s, &ns, ns.transform_parent)
    }
}

scene_find_nested_scene_for_host :: proc(s: ^Scene, host_tH: Transform_Handle) -> ^NestedScene {
	if s == nil do return nil
	w := ctx_world()
	t := pool_get(&w.transforms, Handle(host_tH))
	if t == nil || t.scene != s do return nil
	for &ns in s.nested_scenes {
		if nested_scene_hosts_transform(s, &ns, host_tH) do return &ns
	}
	return nil
}

// Deterministic host->NS map, built from the NS side: each record resolves
// ITS OWN host (nested_scene_resolve_host_handle scopes lids to the record's
// subtree and demands uniqueness). The reverse question — "which NS hosts this
// transform?" (scene_find_nested_scene_for_host) — scans records and takes the
// FIRST fuzzy lid match, so look-alike lids across unprojected variant
// namespaces can cross-match and the winner depends on record order. Use this
// map when iterating many rows (hierarchy): one pass, order-independent.
// Pointers are into s.nested_scenes — valid until records are added/removed.
scene_nested_hosts_map :: proc(s: ^Scene, allocator := context.temp_allocator) -> map[Transform_Handle]^NestedScene {
	out := make(map[Transform_Handle]^NestedScene, allocator)
	if s == nil do return out
	for &ns in s.nested_scenes {
		h := nested_scene_resolve_host_handle(s, &ns)
		if h == {} do continue
		if _, taken := out[h]; taken do continue
		out[h] = &ns
	}
	return out
}

// Returns the prefab's bytes with variant inheritance flattened: for a flat
// prefab, its raw bytes (owned=false, an alias of scene_lib); for a variant
// (a file whose nested_scenes hold a record with transform_parent == 0), the
// base resolved + the variant's own overrides baked in + the variant's added
// transforms merged — a normal flat scene file. Recurses for variant-of-variant.
// `owned` is true when the returned slice is freshly allocated (caller frees).
// The XOR projection key for an NS. The invariant (docs/NestedPrefabs.md) is
// local_id_in_parent == local_id for native NSs; some older files were authored
// with local_id_in_parent == 0 (invalid — lids start at 1), which breaks
// (un)projection. Fall back to local_id so deep-override lids round-trip.
_ns_projection_key :: proc(ns: ^NestedScene) -> Local_ID {
    if ns.local_id_in_parent != 0 do return ns.local_id_in_parent
    return ns.local_id
}

_prefab_resolved_bytes :: proc(guid: Asset_GUID, depth := 0) -> (out: []byte, owned: bool) {
    if depth > 32 do return nil, false
    raw, has := scene_lib[guid]
    if !has {
        if !scene_lib_register(guid) do return nil, false
        raw, has = scene_lib[guid]
        if !has do return nil, false
    }

    vf: SceneFile
    {
        cpy := make([]byte, len(raw), context.temp_allocator)
        copy(cpy, raw)
        if scene_file_unmarshal(cpy, &vf) != nil do return nil, false
    }
    root_ns_idx := -1
    for ns, i in vf.nested_scenes {
        if ns.transform_parent == 0 {
            root_ns_idx = i
            break
        }
    }
    if root_ns_idx < 0 {
        scene_file_destroy(&vf)
        return raw, false   // flat prefab — raw bytes are already resolved
    }

    root_ns := vf.nested_scenes[root_ns_idx]

    // Resolve the base (recursively flatten if it too is a variant), then bake
    // this variant's overrides onto it.
    base_bytes, base_owned := _prefab_resolved_bytes(root_ns.source_prefab, depth + 1)
    if base_bytes == nil {
        scene_file_destroy(&vf)
        return nil, false
    }
    field_baked := nested_scene_apply_overrides(base_bytes, root_ns.overrides[:], root_ns.source_prefab)
    field_owned := raw_data(field_baked) != raw_data(base_bytes)
    // The variant's structural records (components/objects added to or removed
    // from base content) bake in too, so they hold when the variant nests.
    baked := nested_scene_apply_component_edits(
        field_baked, root_ns.removed_components[:], root_ns.added_components[:], root_ns.source_prefab,
        root_ns.removed_objects[:], root_ns.added_objects[:])
    struct_owned := raw_data(baked) != raw_data(field_baked)
    if struct_owned && field_owned do delete(field_baked)
    baked_owned := field_owned || struct_owned
    if base_owned && baked_owned do delete(base_bytes)

    base_sf: SceneFile
    {
        cpy := make([]byte, len(baked), context.temp_allocator)
        copy(cpy, baked)
        ok := scene_file_unmarshal(cpy, &base_sf) == nil
        if baked_owned do delete(baked)
        else if base_owned do delete(base_bytes)
        if !ok {
            scene_file_destroy(&vf)
            return nil, false
        }
    }

    // Merge the variant's own additions (transforms + components + inner NSs)
    // into the base. Their parent lids already reference the base root lid
    // (== base_sf.root), so no rewrite is needed; transfer ownership and clear
    // vf's containers so scene_file_destroy(&vf) doesn't double-free. Also link
    // each addition into its parent's `children` list (the base file's parent
    // transform doesn't list the variant's additions), so the load materializes
    // them under the base rather than orphaning them.
    for t in vf.transforms {
        append(&base_sf.transforms, t)
        for &bt in base_sf.transforms {
            if bt.local_id == t.parent.pptr.local_id {
                already_child := false
                for ch in bt.children {
                    if ch.pptr.local_id == t.local_id {
                        already_child = true
                        break
                    }
                }
                if !already_child {
                    append(&bt.children, Ref{ pptr = PPtr{local_id = t.local_id} })
                }
                break
            }
        }
    }
    for v in vf.components   do append(&base_sf.components, v)
    base_ns_count := len(base_sf.nested_scenes)
    for ns, i in vf.nested_scenes {
        if i == root_ns_idx do continue
        append(&base_sf.nested_scenes, ns)
    }

    // DEEP edits on the variant's root NS target content INSIDE the base's own
    // nested prefabs (guid != root_ns.source_prefab), so they weren't baked
    // above (which only matches shallow targets in the base's namespace). Carry
    // every deep field override AND structural edit forward onto each inner NS
    // inherited from base (un-projecting by its projection key), covering both
    // depth-1 inner prefabs and depth-2+ transitive descendants (V -> A -> B -> C).
    // Only the inner NS records that actually contain the target apply them; the
    // rest are harmless no-ops.
    for i in 0 ..< base_ns_count {
        inner := &base_sf.nested_scenes[i]
        proj_key := _ns_projection_key(inner)
        for ov in root_ns.overrides {
            if ov.target.guid == root_ns.source_prefab || asset_guid_is_empty(ov.target.guid) do continue
            tgt := PPtr{guid = ov.target.guid, local_id = local_id_unproject(proj_key, ov.target.local_id)}
            replaced := false
            for &existing in inner.overrides {
                if pptr_equals(existing.target, tgt) && existing.property_path == ov.property_path {
                    delete(existing.value)
                    existing.value = tlv_clone(ov.value)
                    replaced = true
                    break
                }
            }
            if !replaced {
                append(&inner.overrides, Override{
                    target        = tgt,
                    property_path = strings.clone(ov.property_path),
                    value         = tlv_clone(ov.value),
                })
            }
        }
        for rc in root_ns.removed_components {
            if rc.target.guid == root_ns.source_prefab || asset_guid_is_empty(rc.target.guid) do continue
            tgt := PPtr{guid = rc.target.guid, local_id = local_id_unproject(proj_key, rc.target.local_id)}
            dup := false
            for existing in inner.removed_components {
                if pptr_equals(existing.target, tgt) { dup = true; break }
            }
            if !dup do append(&inner.removed_components, Removed_Component{target = tgt})
        }
        for ac in root_ns.added_components {
            if ac.owner.guid == root_ns.source_prefab || asset_guid_is_empty(ac.owner.guid) do continue
            own := PPtr{guid = ac.owner.guid, local_id = local_id_unproject(proj_key, ac.owner.local_id)}
            dup := false
            for existing in inner.added_components {
                if existing.local_id == ac.local_id { dup = true; break }
            }
            if !dup {
                append(&inner.added_components, Added_Component{
                    owner     = own,
                    local_id  = ac.local_id,
                    type_guid = strings.clone(ac.type_guid),
                    data      = slice.clone(ac.data),
                })
            }
        }
        for ro in root_ns.removed_objects {
            if ro.target.guid == root_ns.source_prefab || asset_guid_is_empty(ro.target.guid) do continue
            tgt := PPtr{guid = ro.target.guid, local_id = local_id_unproject(proj_key, ro.target.local_id)}
            dup := false
            for existing in inner.removed_objects {
                if pptr_equals(existing.target, tgt) { dup = true; break }
            }
            if !dup do append(&inner.removed_objects, Removed_Object{target = tgt})
        }
        for ao in root_ns.added_objects {
            if ao.parent.guid == root_ns.source_prefab || asset_guid_is_empty(ao.parent.guid) do continue
            par := PPtr{guid = ao.parent.guid, local_id = local_id_unproject(proj_key, ao.parent.local_id)}
            dup := false
            for existing in inner.added_objects {
                if existing.local_id == ao.local_id { dup = true; break }
            }
            if !dup {
                append(&inner.added_objects, Added_Object{
                    parent   = par,
                    local_id = ao.local_id,
                    data     = slice.clone(ao.data),
                })
            }
        }
    }

    for bc in vf.breadcrumbs do append(&base_sf.breadcrumbs, bc)
    // base_sf.root stays the base root lid. Detach moved containers from vf so
    // scene_file_destroy(&vf) below doesn't double-free their elements (the
    // root NS's overrides were consumed into the bake and are freed with vf).
    {
        // Free only the root NS's owned payloads (field overrides AND the
        // structural lists the bake consumed); the other NS records were moved.
        nested_scene_free_owned(&vf.nested_scenes[root_ns_idx])
    }
    delete(vf.transforms); vf.transforms = nil
    delete(vf.nested_scenes); vf.nested_scenes = nil
    delete(vf.breadcrumbs); vf.breadcrumbs = nil
    delete(vf.components); vf.components = nil

    data, bok := scene_binary_encode(&base_sf)
    scene_file_destroy(&base_sf)
    if !bok do return nil, false
    return data, true
}

// Guids currently being resolved up the active resolve stack. A prefab that
// (directly or via a variant chain) nests itself would otherwise recurse
// forever; we detect the repeat and skip it instead of crashing.
@(private = "file")
_resolve_guid_stack: [dynamic]Asset_GUID

// Rewrite refs bound to a destroyed prefab-root handle across a transform's
// components and its whole subtree (see call site in nested_scene_resolve).
@(private)
_nested_rewrite_root_handle :: proc(tH: Transform_Handle, old_h: Handle, new_h: Handle) {
    w := ctx_world()
    t := pool_get(&w.transforms, Handle(tH))
    if t == nil do return
    for c in t.components {
        raw := world_pool_get(w, c.handle)
        if raw == nil do continue
        tid := get_typeid_by_type_key(c.handle.type_key)
        if tid == nil do continue
        _rewrite_handle_refs_in_value(raw, type_info_of(tid), old_h, new_h)
    }
    for child in t.children {
        _nested_rewrite_root_handle(Transform_Handle(child.handle), old_h, new_h)
    }
}

nested_scene_resolve :: proc(host_tH: Transform_Handle) {
    w := ctx_world()
    host_t := pool_get(&w.transforms, Handle(host_tH))
    if host_t == nil do return

    _nested_scene_unresolve(host_tH)

    ns := scene_find_nested_scene_for_host(host_t.scene, host_tH)
    if ns == nil do return
    guid := ns.source_prefab
    empty_guid := Asset_GUID{}
    if guid == empty_guid do return

    // Cycle guard: if this prefab is already being resolved higher on the stack,
    // a nesting cycle exists (e.g. a prefab that nests its own variant). Skip it
    // — the host stays an unresolved nested-scene placeholder rather than
    // overflowing the stack.
    for g in _resolve_guid_stack {
        if g == guid {
            fmt.printf("[NestedScene] cycle detected resolving %v; skipping to avoid infinite nesting\n", guid)
            return
        }
    }
    if _resolve_guid_stack == nil {
        _resolve_guid_stack = make([dynamic]Asset_GUID, 0, 8, runtime.default_allocator())
    }
    append(&_resolve_guid_stack, guid)
    defer {
        pop(&_resolve_guid_stack)
        if len(_resolve_guid_stack) == 0 {
            delete(_resolve_guid_stack)
            _resolve_guid_stack = nil
        }
    }

    // The prefab bytes, with any variant inheritance resolved to a flat scene
    // file (base + the variant's own overrides + additions). For a flat prefab
    // this is just its raw bytes. This makes a variant nest exactly like any
    // other prefab — its own overrides are baked into this baked baseline, so
    // only the HOST scene's overrides remain editable (Unity's model).
    resolved, resolved_owned := _prefab_resolved_bytes(guid)
    if resolved == nil do return
    defer if resolved_owned do delete(resolved)

	// NOTE: a `defer` closes over the VARIABLE, so each stage's bytes get their
	// own name — reassigning one shared `baked` would make the first defer free
	// whatever the last stage produced (double free + leak).
	field_baked := nested_scene_apply_overrides(resolved, ns.overrides[:], ns.source_prefab)
	field_baked_owned := len(ns.overrides) > 0 && raw_data(field_baked) != raw_data(resolved)
	defer if field_baked_owned do delete(field_baked)

	// Structural component edits ride on top of the field patches, so the
	// materialized instance is missing removed components and carries added
	// ones (docs/NestedPrefabs.md).
	// For NATIVE instances (`expand_parent == {}`), collect the exact host-authored
	// `Local_ID`s inserted by `added_objects` / `added_components` so `_project_mapper`
	// preserves their original host-scene lids uncomposed — keeping sibling nested prefabs
	// hosted on Added_Objects (`transform_parent` / breadcrumbs) and external `Ref`s valid!
	is_native_ns := ns.expand_parent == {}
	native_added_lids := make(map[Local_ID]bool, 0, context.temp_allocator)
	baked := nested_scene_apply_component_edits(
		field_baked, ns.removed_components[:], ns.added_components[:], ns.source_prefab,
		ns.removed_objects[:], ns.added_objects[:],
		&native_added_lids if is_native_ns else nil,
	)
	structural_owned := raw_data(baked) != raw_data(field_baked)
	defer if structural_owned do delete(baked)

    sf: SceneFile
    if err := scene_file_unmarshal(baked, &sf); err != nil do return
    defer scene_file_destroy(&sf)

    host_scene := host_t.scene
    ns.source_root_id = sf.root

    // Project the instance into the host namespace (Unity: instanced objects
    // get deterministic fileIDs composed from source fileID x PrefabInstance).
    // The prefab root maps to the host transform's own lid — the root is
    // absorbed into the host, so refs to it resolve to the host naturally.
    // Everything else composes via nested_lid_compose; the generated remap
    // rewrites all records, refs, and NS/breadcrumb metadata in one walk.
    // Native host-authored additions keep their uncomposed host-scene lids.
    _Project_Ctx :: struct {
        key:               Local_ID,
        root:              Local_ID,
        host_lid:          Local_ID,
        ns:                ^NestedScene,
        scene:             ^Scene,
        native_added_lids: ^map[Local_ID]bool,
    }
    _project_mapper :: proc(user: rawptr, old: Local_ID) -> Local_ID {
        c := cast(^_Project_Ctx)user
        if c.native_added_lids != nil && (old in c.native_added_lids^) {
            return old
        }
        new_id := old == c.root ? c.host_lid : nested_lid_compose(c.key, old)
        // The 52-bit hash makes collisions astronomically unlikely, but a silent
        // one would corrupt the bimap and be near-impossible to trace — so check
        // both ways it could happen and log loudly. This instance's own lids were
        // purged just before the remap, so any bimap hit is foreign content.
        if prev, dup := c.ns.source_of_inst[new_id]; dup && prev != old {
            fmt.printfln("[Scene] COMPOSED LID COLLISION: instance %v sources %v and %v both hash to %v — overrides/refs will mis-target", c.key, prev, old, new_id)
        } else if old != c.root {
            if _, taken := bimap_get(&c.scene.local_ids, new_id); taken {
                fmt.printfln("[Scene] COMPOSED LID COLLISION: instance %v source %v hashes to %v, already registered to other scene content — overrides/refs will mis-target", c.key, old, new_id)
            }
        }
        c.ns.source_of_inst[new_id] = old
        return new_id
    }
    _ns_purge_instance_lids(host_scene, ns)
    delete(ns.source_of_inst)
    ns.source_of_inst = make(map[Local_ID]Local_ID)
    pctx := _Project_Ctx{
        key               = ns.local_id,
        root              = sf.root,
        host_lid          = host_t.local_id,
        ns                = ns,
        scene             = host_scene,
        native_added_lids = &native_added_lids if is_native_ns else nil,
    }
    _scene_file_remap_local_ids(&sf, host_scene, _project_mapper, &pctx)
    // Inner NS records: local_id_in_parent is the XOR projection key for deep
    // override targets and must stay the FILE-stable lid. Older files carry 0
    // (the key then fell back to local_id, which was the file lid before this
    // projection existed) — pin it to the pre-projection lid.
    for &insf in sf.nested_scenes {
        if insf.local_id_in_parent == 0 {
            insf.local_id_in_parent = ns.source_of_inst[insf.local_id]
        }
    }

    // The host transform must be reachable by lid before the instance's refs
    // resolve (refs to the prefab root now carry the host's lid). File-loaded
    // hosts are already registered; runtime-instantiated ones are not.
    if _, reg := bimap_get(&host_scene.local_ids, host_t.local_id); !reg {
        bimap_insert(&host_scene.local_ids, host_t.local_id, Handle(host_tH))
    }

    nested_before := len(host_scene.nested_scenes)
    nested_root_tH := _scene_load_as_child(&sf, host_tH, host_scene, ns.source_prefab)

    for i in nested_before..<len(host_scene.nested_scenes) {
        if host_scene.nested_scenes[i].expand_parent == {} {
            host_scene.nested_scenes[i].expand_parent = host_tH
        }
    }

    // Re-fetch `ns` immediately after `_scene_load_as_child`: appending inner
    // NestedScene records into `host_scene.nested_scenes` can reallocate the
    // slice and dangle the earlier `ns` pointer!
    ns = scene_find_nested_scene_for_host(host_scene, host_tH)
    if ns == nil do return

    if nested_root_tH == {} do return

    nested_root := pool_get(&w.transforms, Handle(nested_root_tH))
    if nested_root == nil do return

    host_t = pool_get(&w.transforms, Handle(host_tH))

    for i in 0..<len(host_t.children) {
        if host_t.children[i].handle == Handle(nested_root_tH) {
            ordered_remove(&host_t.children, i)
            break
        }
    }

    // Host additions grafted into a NATIVE instance's bake are instance content
    // but not PREFAB content — leave them `nested_owned = false` so Save #2+
    // re-captures them. Native additions retain their uncomposed host lids.
    is_native_ns = ns.expand_parent == {}
    added_live := make(map[Local_ID]bool, 0, context.temp_allocator)
    added_comps_live := make(map[Local_ID]bool, 0, context.temp_allocator)
    if is_native_ns {
        for ao in ns.added_objects {
            if ao.parent.guid == ns.source_prefab {
                added_live[ao.local_id] = true
            }
        }
        for ac in ns.added_components {
            if ac.owner.guid == ns.source_prefab {
                added_comps_live[ac.local_id] = true
            }
        }
    }

    for &c in nested_root.components {
        if world_pool_valid(w, c.handle) {
            raw_c := world_pool_get(w, c.handle)
            if raw_c != nil {
                base := cast(^CompData)raw_c
                is_added := base.local_id in added_comps_live
                src_lid := ns.source_of_inst[base.local_id]
                // Check whether a non-owned component with matching lid already sits on `host_t`:
                // - If `is_added`: preserve the live non-owned component and drop the duplicate incoming one.
                // - If `!is_added`: the component was just Applied into the prefab/Base; destroy the stale
                //   live non-owned copy and attach this freshly resolved `nested_owned = true` component!
                dup_idx := -1
                for hc, hci in host_t.components {
                    if !world_pool_valid(w, hc.handle) do continue
                    if hraw := world_pool_get(w, hc.handle); hraw != nil {
                        hb := cast(^CompData)hraw
                        if !hb.nested_owned && (hb.local_id == base.local_id || (src_lid != 0 && hb.local_id == src_lid)) {
                            dup_idx = hci
                            break
                        }
                    }
                }
                if dup_idx >= 0 {
                    if is_added {
                        if cur_h, ok := bimap_get(&host_scene.local_ids, base.local_id); ok && cur_h == c.handle {
                            bimap_remove_by_key(&host_scene.local_ids, base.local_id)
                        }
                        world_pool_destroy(w, c.handle)
                        continue
                    } else {
                        stale_hc := host_t.components[dup_idx]
                        ordered_remove(&host_t.components, dup_idx)
                        if sraw := world_pool_get(w, stale_hc.handle); sraw != nil {
                            sb := cast(^CompData)sraw
                            if cur_h, ok := bimap_get(&host_scene.local_ids, sb.local_id); ok && cur_h == stale_hc.handle {
                                bimap_remove_by_key(&host_scene.local_ids, sb.local_id)
                            }
                        }
                        world_pool_destroy(w, stale_hc.handle)
                    }
                }
                base.owner = host_tH
                base.nested_owned = !is_added
            }
        }
        append(&host_t.components, c)
    }
    clear(&nested_root.components)

    grafted_added := make(map[Transform_Handle]bool, 0, context.temp_allocator)
    for child in nested_root.children {
        ct := pool_get(&w.transforms, child.handle)
        if ct == nil do continue
        is_added_child := ct.local_id in added_live
        src_lid := ns.source_of_inst[ct.local_id]
        dup_child_h := Transform_Handle{}
        for hch in host_t.children {
            if hct := pool_get(&w.transforms, hch.handle); hct != nil && !hct.nested_owned {
                if hct.local_id == ct.local_id || (src_lid != 0 && hct.local_id == src_lid) {
                    dup_child_h = Transform_Handle(hch.handle)
                    break
                }
            }
        }
        if dup_child_h != {} {
            if is_added_child {
                ct.parent = {}
                transform_destroy(Transform_Handle(child.handle))
                continue
            } else {
                // Child was just Applied into the prefab/Base: replace stale live non-owned copy
                // with the freshly resolved `nested_owned = true` subtree.
                transform_destroy(dup_child_h)
            }
        }
        ct.parent = make_transform_ref(host_tH)
        append(&host_t.children, child)
        if is_added_child {
            grafted_added[Transform_Handle(child.handle)] = true
        }
        _mark_subtree_nested_owned(Transform_Handle(child.handle), &added_live, &added_comps_live)
    }
    clear(&nested_root.children)

    transform_destroy(nested_root_tH)

    // The prefab's root transform is gone — the host transform took its place.
    // Any Ref/Ref_Local in the absorbed components that resolved to the prefab
    // root (e.g. a component on the root referencing its own transform) must be
    // redirected to the host, or it dangles on a destroyed handle.
    _nested_rewrite_root_handle(host_tH, Handle(nested_root_tH), Handle(host_tH))

    // Resolve nested scenes within the absorbed (now nested-owned) base content
    // AND within any newly grafted host-added subtrees (e.g. a Weapon prefab nested
    // under this Character prefab instance!).
    host_t = pool_get(&w.transforms, Handle(host_tH))
    if host_t != nil {
        children_copy := make([]Ref, len(host_t.children), context.temp_allocator)
        copy(children_copy, host_t.children[:])
        for child in children_copy {
            ct := pool_get(&w.transforms, child.handle)
            if ct == nil do continue
            ch_tH := Transform_Handle(child.handle)
            if ct.nested_owned || (ch_tH in grafted_added) {
                _scene_resolve_nested_in_subtree(ch_tH)
            }
        }
    }

    // Apply deep overrides (those whose breadcrumb has a scene_path through
    // inner prefabs) by patching the live tree directly. Per docs/NestedPrefabs.md
    // overrides live at the root scene level only; inner NS records carry their
    // own prefab-baked overrides but never copies of root's. We locate each
    // deep target via reflection over the materialized subtree, then run
    // type_cleanup_by_typeid on the live field to free what's there before
    // decoding the new binary Scene_TLV value into the same slot.
    //
    // Re-fetch `ns`: the recursive resolve above appends to s.nested_scenes,
    // which can reallocate the dynamic array and dangle the `ns` captured at the
    // top of this proc (EXC_BAD_ACCESS when iterating ns.overrides otherwise).
    ns = scene_find_nested_scene_for_host(host_scene, host_tH)
    if ns == nil do return
    _nested_scene_apply_deep_overrides_live(host_tH, ns)
}

// Re-marks a restored subtree as prefab content. Undo of a nested delete needs
// this: the payload round-trips through the loader, which creates plain
// host-authored rows, and without the flag the next save would emit them into
// the host file as an addition.
transform_mark_subtree_nested_owned :: proc(root_tH: Transform_Handle) {
    _mark_subtree_nested_owned(root_tH)
}

// `skip` holds the live lids of host-added subtree roots grafted into this
// instance. They sit inside the materialized tree but are NOT prefab content:
// marking them owned would hide them from the next save's capture walk, so the
// addition would vanish from the file on the following write. Their whole
// subtree is skipped — everything under a host addition is host-authored too.
@(private = "file")
_retag_subtree_scene_guid :: proc(root_tH: Transform_Handle, scene_guid: Asset_GUID) {
    w := ctx_world()
    t := pool_get(&w.transforms, Handle(root_tH))
    if t == nil do return
    t.scene_asset_guid = scene_guid
    for child in t.children {
        _retag_subtree_scene_guid(Transform_Handle(child.handle), scene_guid)
    }
}

_mark_subtree_nested_owned :: proc(root_tH: Transform_Handle, skip: ^map[Local_ID]bool = nil, skip_comps: ^map[Local_ID]bool = nil) {
    w := ctx_world()
    t := pool_get(&w.transforms, Handle(root_tH))
    if t == nil do return
    if skip != nil && t.local_id in skip^ {
        if t.scene != nil {
            _retag_subtree_scene_guid(root_tH, t.scene.asset_guid)
        }
        return
    }
    t.nested_owned = true
    for &c in t.components {
        raw := world_pool_get(w, c.handle)
        if raw == nil do continue
        base := cast(^CompData)raw
        if skip_comps != nil && base.local_id in skip_comps^ {
            base.nested_owned = false
            continue
        }
        base.nested_owned = true
    }
    for child in t.children {
        _mark_subtree_nested_owned(Transform_Handle(child.handle), skip, skip_comps)
    }
}

_nested_scene_unresolve :: proc(host_tH: Transform_Handle) {
    w := ctx_world()
    host_t := pool_get(&w.transforms, Handle(host_tH))
    if host_t == nil do return
    s := host_t.scene

    to_destroy_children := make([dynamic]Transform_Handle, 0, len(host_t.children), context.temp_allocator)
    for child in host_t.children {
        ct := pool_get(&w.transforms, child.handle)
        if ct == nil do continue
        if ct.nested_owned {
            append(&to_destroy_children, Transform_Handle(child.handle))
        }
    }
    for tH in to_destroy_children {
        transform_destroy(tH)
    }

    host_t = pool_get(&w.transforms, Handle(host_tH))
    if host_t == nil do return

    to_remove_comps := make([dynamic]Handle, 0, len(host_t.components), context.temp_allocator)
    for c in host_t.components {
        if !world_pool_valid(w, c.handle) do continue
        raw := world_pool_get(w, c.handle)
        if raw == nil do continue
        base := cast(^CompData)raw
        if base.nested_owned {
            append(&to_remove_comps, c.handle)
        }
    }
    for h in to_remove_comps {
        transform_remove_comp(host_tH, h)
    }

    // Drop inner NS records whose expand_parent was in the subtree we just
    // destroyed. Without this, _scene_load_as_child will re-clone fresh inner
    // NS records (with new expand_parent values) on the next resolve, leaving
    // the old ones as zombies in s.nested_scenes — they'd shadow the fresh
    // ones in chain walks and break subsequent resolves.
    if s != nil {
        write := 0
        for i in 0 ..< len(s.nested_scenes) {
            ns := s.nested_scenes[i]
            // Native NS records (expand_parent == {}) are persistent metadata —
            // never drop them here.
            if ns.expand_parent == {} {
                s.nested_scenes[write] = ns
                write += 1
                continue
            }
            // Stale if the host transform it was anchored to no longer exists
            // (its subtree was destroyed above), OR if it was anchored directly
            // at `host_tH` — those inner records belong to THIS instance's
            // expansion, which we just tore down. host_tH itself stays valid on
            // a re-resolve (only its nested-owned children are destroyed), so
            // the `!ep_valid` check alone misses them, leaving stale records
            // that shadow the fresh clones in chain walks and corrupt sibling
            // instances of the same prefab.
            ep := ns.expand_parent
            ep_valid := pool_valid(&w.transforms, Handle(ep))
            if !ep_valid || ep == host_tH {
                breadcrumb_clear_for_nested_scene(s, ns.local_id)
                _ns_purge_instance_lids(s, &ns)
                delete(ns.source_of_inst)
                nested_scene_free_owned(&ns)
                continue
            }
            s.nested_scenes[write] = ns
            write += 1
        }
        resize(&s.nested_scenes, write)
    }
}

_scene_resolve_nested_in_subtree :: proc(root_tH: Transform_Handle) {
    w := ctx_world()
    t := pool_get(&w.transforms, Handle(root_tH))
    if t == nil do return

    if scene_find_nested_scene_for_host(t.scene, root_tH) != nil {
        nested_scene_resolve(root_tH)
        return
    }

    children_copy := make([]Ref, len(t.children), context.temp_allocator)
    copy(children_copy, t.children[:])
    for child in children_copy {
        _scene_resolve_nested_in_subtree(Transform_Handle(child.handle))
    }
}

scene_resolve_all_nested :: proc(root_tH: Transform_Handle) {
    _scene_resolve_nested_in_subtree(root_tH)
}

// True when an override stored at `ov_path` affects the field drawn at
// `field_path`: exact match, or the override targets a sub-property of the
// field. The inspector draws struct-valued fields (e.g. a Ref_Local) as ONE
// widget at "turret" while the diff stores the change at "turret.local_id" —
// Unity likewise marks a parent property overridden when any child is.
override_path_covers :: proc(field_path: string, ov_path: string) -> bool {
    if ov_path == field_path do return true
    return len(ov_path) > len(field_path) + 1 &&
        strings.has_prefix(ov_path, field_path) &&
        ov_path[len(field_path)] == '.'
}

nested_scene_has_override :: proc(ns: ^NestedScene, target: PPtr, property_path: string) -> bool {
    if ns == nil do return false
    for &ov in ns.overrides {
        if pptr_equals(ov.target, target) && override_path_covers(property_path, ov.property_path) do return true
    }
    return false
}

// Records an override from a LIVE edit, so the blue marker, Revert and Apply
// work the instant a field changes instead of only after a save (the save-time
// diff in _capture_overrides_to_native is the other producer).
//
// STICKY, like Unity: an entry, once recorded, is only removed by an explicit
// nested_scene_revert_override. Setting a field back to its base value by hand
// KEEPS the override — membership is never recomputed from a comparison
// (docs/PrefabsSpec.md §4.1: overrides grow only).
//
// `field_ptr`/`field_tid` name the live field; its current value is marshaled
// as the override value. Same-(target, path) entries are replaced in place, so
// repeated edits to one field never accumulate duplicates.
//
// `created` distinguishes a NEW entry from an update of an existing one, so
// undo can remove exactly the override its edit introduced and leave a
// pre-existing one alone (see undo's Record_Override_Command).
nested_scene_record_override :: proc(
    s: ^Scene,
    ns: ^NestedScene,
    target: PPtr,
    property_path: string,
    field_ptr: rawptr,
    field_tid: typeid,
) -> (created: bool, ok: bool) {
    if s == nil || ns == nil || field_ptr == nil || property_path == "" do return false, false

    val, eok := tlv_encode_any(field_ptr, field_tid)
    if !eok do return false, false

    // Replace an existing exact entry rather than appending a second one.
    for &ov in ns.overrides {
        if !pptr_equals(ov.target, target) || ov.property_path != property_path do continue
        delete(ov.value)
        ov.value = val
        return false, true
    }

    // A coarser entry already covering this path (e.g. "turret" covering
    // "turret.local_id") keeps ownership; conversely if the new path is coarser
    // than existing finer entries, collapse those finer entries to avoid duplicates.
    for &ov in ns.overrides {
        if pptr_equals(ov.target, target) && override_path_covers(ov.property_path, property_path) {
            delete(val)
            return false, false
        }
    }
    write := 0
    for i in 0 ..< len(ns.overrides) {
        ov := ns.overrides[i]
        if pptr_equals(ov.target, target) && override_path_covers(property_path, ov.property_path) {
            delete(ov.property_path)
            delete(ov.value)
            continue
        }
        ns.overrides[write] = ov
        write += 1
    }
    resize(&ns.overrides, write)

    append(&ns.overrides, Override{
        target        = target,
        property_path = strings.clone(property_path),
        value         = val,
    })
    return true, true
}

// The live field behind `(host, target_lid, property_path)`, for undo's redo
// path (re-record an override from the value the undo stack just restored).
//
// `target_lid` is a LIVE lid, the way the inspector reports it — NOT a
// source-namespace lid. The two coincide for a shallow instance but diverge in
// a deep chain, where live lids are composed with INSTANCE_LID_BIT, so the
// bimap is consulted directly and the source-namespace resolve (which composes
// the lid before looking up) is only the fallback.
nested_scene_find_live_field :: proc(
    s: ^Scene,
    inner_host_tH: Transform_Handle,
    target_lid: Local_ID,
    property_path: string,
) -> (rawptr, typeid, bool) {
    if s == nil do return nil, nil, false

    if h, ok := bimap_get(&s.local_ids, target_lid); ok {
        if ptr, tid, found := _nested_live_field_on_handle(h, property_path); found {
            return ptr, tid, true
        }
    }

    leaf_ns := scene_find_nested_scene_for_host(s, inner_host_tH)
    if leaf_ns == nil do return nil, nil, false
    return _nested_find_revert_target(s, leaf_ns, target_lid, property_path, nil)
}

// Field resolution on an already-resolved entity: a transform target also
// searches its attached components, since a transform-targeted override may
// address a component on it (mirrors _nested_find_revert_target).
@(private)
_nested_live_field_on_handle :: proc(h: Handle, property_path: string) -> (rawptr, typeid, bool) {
    w := ctx_world()
    if h == {} do return nil, nil, false

    if h.type_key == .Transform {
        t := pool_get(&w.transforms, h)
        if t == nil do return nil, nil, false
        if fp, ftid, ok := _nested_revert_field_ptr(t, Transform, property_path); ok {
            return fp, ftid, true
        }
        for c in t.components {
            if c.handle.type_key == INVALID_TYPE_KEY do continue
            comp_ptr := world_pool_get(w, c.handle)
            if comp_ptr == nil do continue
            comp_tid := get_typeid_by_type_key(c.handle.type_key)
            if comp_tid == nil do continue
            if fp, ftid, ok := _nested_revert_field_ptr(comp_ptr, comp_tid, property_path); ok {
                return fp, ftid, true
            }
        }
        return nil, nil, false
    }

    comp_ptr := world_pool_get(w, h)
    if comp_ptr == nil do return nil, nil, false
    comp_tid := get_typeid_by_type_key(h.type_key)
    if comp_tid == nil do return nil, nil, false
    return _nested_revert_field_ptr(comp_ptr, comp_tid, property_path)
}

// Drops the exact `(target, property_path)` entry — the bookkeeping inverse of
// nested_scene_record_override, for undo of the edit that CREATED an override.
// Unlike nested_scene_revert_override this only removes the record: the caller
// (undo) restores the field value itself. Returns true when an entry went away.
nested_scene_unrecord_override :: proc(ns: ^NestedScene, target: PPtr, property_path: string) -> bool {
    if ns == nil do return false
    for i in 0 ..< len(ns.overrides) {
        ov := ns.overrides[i]
        if !pptr_equals(ov.target, target) || ov.property_path != property_path do continue
        delete(ov.property_path)
        delete(ov.value)
        ordered_remove(&ns.overrides, i)
        return true
    }
    return false
}

nested_scene_unrecord_override_for_host :: proc(
    s: ^Scene,
    inner_host_tH: Transform_Handle,
    target_lid: Local_ID,
    property_path: string,
) -> bool {
    root_ns, target, ok := nested_scene_locate_root_override(s, inner_host_tH, target_lid)
    if !ok || root_ns == nil do return false
    return nested_scene_unrecord_override(root_ns, target, property_path)
}

// --- Structural component edits on a prefab instance -------------------------
// Live counterparts of the removed_components / added_components records: the
// editor mutates the world, these keep the NS bookkeeping in step so the edit
// survives save AND the next resolve (which rebuilds from the prefab).

// Marks `comp_lid` (a live component lid on nested content) as removed from the
// instance. Returns false when the component isn't prefab content — a host
// ADDITION is removed by simply deleting it (and dropping its added_components
// entry), never by recording a removal.
nested_scene_record_component_removed :: proc(
    s: ^Scene,
    inner_host_tH: Transform_Handle,
    comp_lid: Local_ID,
) -> (created: bool, ok: bool) {
    root_ns, target, loc_ok := nested_scene_locate_root_override(s, inner_host_tH, comp_lid)
    if !loc_ok || root_ns == nil do return false, false

    // An added component is not prefab content: retract the addition instead.
    for i in 0 ..< len(root_ns.added_components) {
        ac_lid := root_ns.added_components[i].local_id
        if ac_lid != target.local_id && ac_lid != comp_lid do continue
        ac := root_ns.added_components[i]
        delete(ac.type_guid)
        delete(ac.data)
        ordered_remove(&root_ns.added_components, i)
        return false, true
    }

    for rc in root_ns.removed_components {
        if pptr_equals(rc.target, target) do return false, true // already recorded
    }
    append(&root_ns.removed_components, Removed_Component{target = target})
    return true, true
}

// Records that this instance does NOT have the prefab object `obj_lid`. The
// live transform is destroyed by the caller; this is the bookkeeping that makes
// the deletion survive the next resolve.
//
// Deleting an ADDED object retracts the addition instead — it was never prefab
// content, so there is nothing to suppress.
nested_scene_record_object_removed :: proc(
    s: ^Scene,
    inner_host_tH: Transform_Handle,
    obj_lid: Local_ID,
) -> (created: bool, ok: bool) {
    root_ns, target, loc_ok := nested_scene_locate_root_override(s, inner_host_tH, obj_lid)
    if !loc_ok || root_ns == nil do return false, false

    for i in 0 ..< len(root_ns.added_objects) {
        ao_lid := root_ns.added_objects[i].local_id
        if ao_lid != target.local_id && ao_lid != obj_lid do continue
        delete(root_ns.added_objects[i].data)
        ordered_remove(&root_ns.added_objects, i)
        return false, true
    }

    for ro in root_ns.removed_objects {
        if pptr_equals(ro.target, target) do return false, true // already recorded
    }
    append(&root_ns.removed_objects, Removed_Object{target = target})
    return true, true
}

// Drops an object-removal record (undo of a delete). The caller restores the
// live transform subtree itself.
nested_scene_unrecord_object_removed :: proc(
    s: ^Scene,
    inner_host_tH: Transform_Handle,
    obj_lid: Local_ID,
) -> bool {
    root_ns, target, loc_ok := nested_scene_locate_root_override(s, inner_host_tH, obj_lid)
    if !loc_ok || root_ns == nil do return false
    for i in 0 ..< len(root_ns.removed_objects) {
        if !pptr_equals(root_ns.removed_objects[i].target, target) do continue
        ordered_remove(&root_ns.removed_objects, i)
        return true
    }
    return false
}

// Drops a removal record, restoring the component to prefab-supplied content
// (undo of a remove). The caller re-creates the live component itself.
nested_scene_unrecord_component_removed :: proc(
    s: ^Scene,
    inner_host_tH: Transform_Handle,
    comp_lid: Local_ID,
) -> bool {
    root_ns, target, loc_ok := nested_scene_locate_root_override(s, inner_host_tH, comp_lid)
    if !loc_ok || root_ns == nil do return false
    for i in 0 ..< len(root_ns.removed_components) {
        if !pptr_equals(root_ns.removed_components[i].target, target) do continue
        ordered_remove(&root_ns.removed_components, i)
        return true
    }
    return false
}

// Records a component the editor just added to nested content, so it survives
// the next resolve. `owner_lid` is the live lid of the transform it hangs off,
// `comp_ptr`/`comp_tid` the live component, `type_guid` its registered type id.
nested_scene_record_component_added :: proc(
    s: ^Scene,
    inner_host_tH: Transform_Handle,
    owner_lid: Local_ID,
    comp_lid: Local_ID,
    type_guid: string,
    comp_ptr: rawptr,
    comp_tid: typeid,
) -> (created: bool, ok: bool) {
    if comp_ptr == nil || type_guid == "" do return false, false
    root_ns, owner_target, loc_ok := nested_scene_locate_root_override(s, inner_host_tH, owner_lid)
    if !loc_ok || root_ns == nil do return false, false

    tlv, eok := tlv_encode_any(comp_ptr, comp_tid, context.allocator, EXT_TYPE_KEY, type_guid)
    if !eok do return false, false

    for &ac in root_ns.added_components {
        if ac.local_id != comp_lid do continue
        delete(ac.data)
        ac.data = tlv
        return false, true
    }
    append(&root_ns.added_components, Added_Component{
        owner     = owner_target,
        local_id  = comp_lid,
        type_guid = strings.clone(type_guid),
        data      = tlv,
    })
    return true, true
}

// Re-adds an addition record from saved binary Scene_TLV data, for redo of an add.
nested_scene_restore_component_added :: proc(
    ns: ^NestedScene,
    owner: PPtr,
    comp_lid: Local_ID,
    type_guid: string,
    comp_data: []u8,
) -> bool {
    if ns == nil || type_guid == "" || !tlv_validate_full(comp_data) do return false
    cloned := tlv_clone(comp_data)
    for &ac in ns.added_components {
        if ac.local_id != comp_lid do continue
        delete(ac.data)
        ac.data = cloned
        return true
    }
    append(&ns.added_components, Added_Component{
        owner     = owner,
        local_id  = comp_lid,
        type_guid = strings.clone(type_guid),
        data      = cloned,
    })
    return true
}

// Drops an addition record (undo of an add). The caller destroys the live
// component itself.
nested_scene_unrecord_component_added :: proc(
    s: ^Scene,
    inner_host_tH: Transform_Handle,
    comp_lid: Local_ID,
) -> bool {
    root_ns, target, loc_ok := nested_scene_locate_root_override(s, inner_host_tH, comp_lid)
    if !loc_ok || root_ns == nil do return false
    for i in 0 ..< len(root_ns.added_components) {
        ac_lid := root_ns.added_components[i].local_id
        if ac_lid != target.local_id && ac_lid != comp_lid do continue
        ac := root_ns.added_components[i]
        delete(ac.type_guid)
        delete(ac.data)
        ordered_remove(&root_ns.added_components, i)
        return true
    }
    return false
}

// Puts an override entry back verbatim, for undo of a Revert. `value_bytes` is
// binary `Scene_TLV`. Replaces a same-(target, path) entry.
nested_scene_restore_override :: proc(
    ns: ^NestedScene,
    target: PPtr,
    property_path: string,
    value_bytes: []byte,
) -> bool {
    if ns == nil || property_path == "" || !tlv_validate_full(value_bytes) do return false
    val := tlv_clone(value_bytes)

    for &ov in ns.overrides {
        if !pptr_equals(ov.target, target) || ov.property_path != property_path do continue
        delete(ov.value)
        ov.value = val
        return true
    }
    append(&ns.overrides, Override{
        target        = target,
        property_path = strings.clone(property_path),
        value         = val,
    })
    return true
}

// The override entries matching `(target, property_path)` under path-covering
// rules — what a Revert at `property_path` will remove. Values are binary TLV
// slices cloned into `context.temp_allocator`; caller clones what it keeps.
nested_scene_overrides_covered_by :: proc(
    ns: ^NestedScene,
    target: PPtr,
    property_path: string,
) -> (targets: []PPtr, paths: []string, values: [][]byte) {
    if ns == nil do return nil, nil, nil
    t_out := make([dynamic]PPtr, context.temp_allocator)
    p_out := make([dynamic]string, context.temp_allocator)
    v_out := make([dynamic][]byte, context.temp_allocator)
    for &ov in ns.overrides {
        if !pptr_equals(ov.target, target) do continue
        if !override_path_covers(property_path, ov.property_path) do continue
        append(&t_out, ov.target)
        append(&p_out, ov.property_path)
        append(&v_out, tlv_clone(ov.value, context.temp_allocator))
    }
    return t_out[:], p_out[:], v_out[:]
}

// Live-edit recording keyed the way the inspector sees the world: the host
// transform of the nested instance plus the live local_id of the edited row.
// Resolves to the ROOT scene's NS and the correctly projected target (deep
// chains included) via the same locate the marker and Revert use, so all
// three agree by construction.
nested_scene_record_override_for_host :: proc(
    s: ^Scene,
    inner_host_tH: Transform_Handle,
    target_lid: Local_ID,
    property_path: string,
    field_ptr: rawptr,
    field_tid: typeid,
) -> (created: bool, ok: bool) {
    root_ns, target, loc_ok := nested_scene_locate_root_override(s, inner_host_tH, target_lid)
    if !loc_ok || root_ns == nil do return false, false
    return nested_scene_record_override(s, root_ns, target, property_path, field_ptr, field_tid)
}

// Walks from `inner_host_tH` up the chain of expand_parent hosts to the root
// native NS, collecting (prefab_guid, transform_parent) hops along the way.
// Returns the root NS and the chain hops (top-down: chain[0] is the hop from
// the root NS into the next inner level; chain[last] is the hop into
// `inner_host_tH`'s NS). For native hosts (no chain) returns chain==nil.
//
// Like _nested_chain_to_root but collects each inner NS's
// local_id_in_parent (the projection key) instead of (transform_parent, guid).
// Top-down: chain[0] is the outermost inner NS's lid, chain[last] is the
// inner NS hosting `inner_host_tH`. Used to forward-project a target lid into
// the encoding stored in breadcrumbs (locate path) and to un-project it
// during resolution. Empty chain means inner_host_tH is native.
@(private = "file")
_nested_walk_chain_to_root :: proc(
    s: ^Scene,
    inner_host_tH: Transform_Handle,
    allocator := context.temp_allocator,
) -> (^NestedScene, [dynamic]^NestedScene, bool) {
    if s == nil do return nil, nil, false
    inner_ns := scene_find_nested_scene_for_host(s, inner_host_tH)
    if inner_ns == nil do return nil, nil, false
    if inner_ns.expand_parent == {} do return inner_ns, nil, true
    chain := make([dynamic]^NestedScene, 0, 4, allocator)
    cur := inner_ns
    for _ in 0 ..< 64 {
        append(&chain, cur)
        ep := cur.expand_parent
        if ep == {} do break
        outer := scene_find_nested_scene_for_host(s, ep)
        if outer == nil do return nil, chain, false
        if outer.expand_parent == {} {
            slice.reverse(chain[:])
            return outer, chain, true
        }
        cur = outer
    }
    return nil, chain, false
}

@(private = "file")
_nested_chain_to_root_lids :: proc(
    s: ^Scene,
    inner_host_tH: Transform_Handle,
    allocator := context.temp_allocator,
) -> (^NestedScene, [dynamic]Local_ID, bool) {
    root_ns, nodes, ok := _nested_walk_chain_to_root(s, inner_host_tH, context.temp_allocator)
    if !ok || nodes == nil do return root_ns, nil, ok
    out := make([dynamic]Local_ID, 0, len(nodes), allocator)
    for n in nodes do append(&out, _ns_projection_key(n))
    return root_ns, out, true
}

@(private = "file")
_nested_chain_to_root :: proc(
    s: ^Scene,
    inner_host_tH: Transform_Handle,
    allocator := context.temp_allocator,
) -> (^NestedScene, [dynamic]PPtr, bool) {
    root_ns, nodes, ok := _nested_walk_chain_to_root(s, inner_host_tH, context.temp_allocator)
    if !ok || nodes == nil do return root_ns, nil, ok
    out := make([dynamic]PPtr, 0, len(nodes), allocator)
    for n in nodes do append(&out, PPtr{guid = n.source_prefab, local_id = n.transform_parent})
    return root_ns, out, true
}

// For a UI context where the user is inspecting a transform/component inside a
// nested-owned subtree, returns the root native NS and the (guid, projected lid)
// that root would hold as `Override.target` for `target_lid` in
// `inner_host_tH`'s prefab namespace. For native hosts the target is
// `(root_ns.source_prefab, target_lid)` — no projection needed. For deep hosts
// the target's guid names the leaf prefab and its lid is `target_lid` projected
// through every inner NS's `local_id_in_parent` on the way up. Caller compares
// the returned target against existing `ov.target` values via `pptr_equals`.
nested_scene_locate_root_override :: proc(
    s: ^Scene,
    inner_host_tH: Transform_Handle,
    target_lid: Local_ID,
) -> (^NestedScene, PPtr, bool) {
    if s == nil do return nil, {}, false
    root_ns, _, ok := _nested_chain_to_root(s, inner_host_tH)
    if !ok || root_ns == nil do return nil, {}, false

    leaf_ns := scene_find_nested_scene_for_host(s, inner_host_tH)
    if leaf_ns == nil do return nil, {}, false

    // Callers pass LIVE lids; override targets are SOURCE-namespace (file
    // format). Un-map through the leaf instance's correspondence table first.
    tlid := target_lid
    if src_lid, has_src := leaf_ns.source_of_inst[tlid]; has_src {
        tlid = src_lid
    }

    // Native host case: target lid is directly in the root NS prefab namespace.
    if leaf_ns.expand_parent == {} {
        return root_ns, PPtr{guid = root_ns.source_prefab, local_id = tlid}, true
    }

    _, lid_chain, lok := _nested_chain_to_root_lids(s, inner_host_tH)
    if !lok do return nil, {}, false

    // Forward-project the source lid through the chain (top-down): for each NS
    // from root to leaf, XOR the running value by that NS's local_id_in_parent.
    projected := tlid
    for i := len(lid_chain) - 1; i >= 0; i -= 1 {
        projected = local_id_project(lid_chain[i], projected)
    }

    return root_ns, PPtr{guid = leaf_ns.source_prefab, local_id = projected}, true
}

// Checks whether root scene has an override on (target_lid, property_path) for
// a transform/component that lives inside `inner_host_tH`'s nested subtree.
nested_scene_has_root_override :: proc(
    s: ^Scene,
    inner_host_tH: Transform_Handle,
    target_lid: Local_ID,
    property_path: string,
) -> bool {
    root_ns, target, ok := nested_scene_locate_root_override(s, inner_host_tH, target_lid)
    if !ok || root_ns == nil do return false
    return nested_scene_has_override(root_ns, target, property_path)
}

// Like nested_scene_has_root_override but returns true if the root NS has ANY
// override on `target_lid` regardless of property_path. Used for the "is any
// field on this transform/component overridden by root scene" check that
// drives component-header coloring.
nested_scene_has_any_root_override_for_target :: proc(
    s: ^Scene,
    inner_host_tH: Transform_Handle,
    target_lid: Local_ID,
) -> bool {
    root_ns, target, ok := nested_scene_locate_root_override(s, inner_host_tH, target_lid)
    if !ok || root_ns == nil do return false
    for &ov in root_ns.overrides {
        if pptr_equals(ov.target, target) do return true
    }
    return false
}

_nested_revert_field_ptr :: proc(ptr: rawptr, tid: typeid, path: string) -> (rawptr, typeid, bool) {
    if ptr == nil || tid == nil || path == "" do return nil, nil, false
    ti := type_info_of(tid)
    if ti == nil do return nil, nil, false
    sinfo, is_struct := runtime.type_info_base(ti).variant.(^runtime.Type_Info_Struct)
    if !is_struct do return nil, nil, false
    dot := strings.index_byte(path, '.')
    key := path if dot < 0 else path[:dot]
    fp, ftid, ok := _tlv_lookup_struct_field(ptr, sinfo, key)
    if !ok do return nil, nil, false
    if dot < 0 do return fp, ftid, true
    return _nested_revert_field_ptr(fp, ftid, path[dot + 1:])
}

// Locates the live field pointer for `(target_id, property_path)` inside
// `ns`'s instance: composed-lid bimap lookup, then field resolution on the
// entity (a transform target also searches its attached components — a
// root-targeted override may address a component on the absorbed root).
// `revert_field_ptr`, when set, must match the located pointer (the inspector
// passes the field it is drawing as a consistency guard).
// Public wrapper: the Overrides dropdown wraps its revert in an undo
// Value_Command, which needs the live field pointer up front — the same one
// nested_scene_revert_override will write through.
// Also returns the HANDLE that owns the field (the transform, or the component
// it lives on) — undo's Value_Command is keyed by owner, so the caller has to
// push that owner before opening the edit scope.
nested_scene_find_revert_target :: proc(
    s: ^Scene,
    ns: ^NestedScene,
    target: PPtr,
    property_path: string,
) -> (rawptr, typeid, Handle, bool) {
    if s == nil || ns == nil do return nil, nil, {}, false
    leaf_ns := ns
    leaf_lid := target.local_id
    if !asset_guid_is_empty(target.guid) && target.guid != ns.source_prefab {
        host := nested_scene_resolve_host_handle(s, ns)
        if _, lns, lid := _nested_walk_override_target(s, host, target); lns != nil {
            leaf_ns = lns
            leaf_lid = lid
        }
    }
    fp, ftid, ok := _nested_find_revert_target(s, leaf_ns, leaf_lid, property_path, nil)
    if !ok do return nil, nil, {}, false
    return fp, ftid, _nested_field_owner_handle(s, leaf_ns, leaf_lid, fp), true
}

// Which live object physically contains `field_ptr`: the transform itself, or
// one of its components.
@(private = "file")
_nested_field_owner_handle :: proc(s: ^Scene, ns: ^NestedScene, lid: Local_ID, field_ptr: rawptr) -> Handle {
    w := ctx_world()
    h := _find_source_handle_in_instance(s, ns, lid)
    if h == {} do return {}
    if h.type_key != .Transform do return h

    t := pool_get(&w.transforms, h)
    if t == nil do return {}
    fp := uintptr(field_ptr)
    if tp := uintptr(rawptr(t)); fp >= tp && fp < tp + uintptr(size_of(Transform)) do return h
    for c in t.components {
        if c.handle.type_key == INVALID_TYPE_KEY do continue
        raw := world_pool_get(w, c.handle)
        if raw == nil do continue
        ti := type_info_of(get_typeid_by_type_key(c.handle.type_key))
        if ti == nil do continue
        cp := uintptr(raw)
        if fp >= cp && fp < cp + uintptr(ti.size) do return c.handle
    }
    return h
}

@(private = "file")
_nested_find_revert_target :: proc(
    s: ^Scene,
    ns: ^NestedScene,
    target_id: Local_ID,
    property_path: string,
    revert_field_ptr: rawptr,
) -> (rawptr, typeid, bool) {
    w := ctx_world()
    h := _find_source_handle_in_instance(s, ns, target_id)
    if h == {} do return nil, nil, false

    try :: proc(fp: rawptr, ftid: typeid, ok: bool, want: rawptr) -> (rawptr, typeid, bool) {
        if ok && (want == nil || uintptr(want) == uintptr(fp)) do return fp, ftid, true
        return nil, nil, false
    }

    if h.type_key == .Transform {
        t := pool_get(&w.transforms, h)
        if t == nil do return nil, nil, false
        fp, ftid, ok := _nested_revert_field_ptr(t, Transform, property_path)
        if rp, rtid, rok := try(fp, ftid, ok, revert_field_ptr); rok do return rp, rtid, true
        for c in t.components {
            if c.handle.type_key == INVALID_TYPE_KEY do continue
            comp_ptr := world_pool_get(w, c.handle)
            if comp_ptr == nil do continue
            comp_tid := get_typeid_by_type_key(c.handle.type_key)
            if comp_tid == nil do continue
            cfp, cftid, cok := _nested_revert_field_ptr(comp_ptr, comp_tid, property_path)
            if rp, rtid, rok := try(cfp, cftid, cok, revert_field_ptr); rok do return rp, rtid, true
        }
        return nil, nil, false
    }

    comp_ptr := world_pool_get(w, h)
    if comp_ptr == nil do return nil, nil, false
    comp_tid := get_typeid_by_type_key(h.type_key)
    if comp_tid == nil do return nil, nil, false
    fp, ftid, ok := _nested_revert_field_ptr(comp_ptr, comp_tid, property_path)
    return try(fp, ftid, ok, revert_field_ptr)
}

// Locates the leaf NS host for an Override.target (a PPtr carrying
// (deepest_prefab_guid, projected_lid)) plus the un-projected lid within that
// leaf's prefab namespace. DFS through inner NSs descending from native_host,
// un-projecting target.local_id by each visited NS's local_id_in_parent. At a
// candidate whose source_prefab matches target.guid, verify by checking the
// candidate's resolved subtree contains the un-projected lid. Returns
// ({}, nil, 0) if not found.
// Public wrapper: the overrides list resolves each row's target to a live
// object the same way revert does, so the label names what the revert touches.
nested_scene_walk_override_target :: proc(
    s: ^Scene,
    native_host_tH: Transform_Handle,
    target: PPtr,
) -> (Transform_Handle, ^NestedScene, Local_ID) {
    return _nested_walk_override_target(s, native_host_tH, target)
}

@(private = "file")
_nested_walk_override_target :: proc(
    s: ^Scene,
    native_host_tH: Transform_Handle,
    target: PPtr,
) -> (Transform_Handle, ^NestedScene, Local_ID) {
    if s == nil do return {}, nil, 0
    if asset_guid_is_empty(target.guid) do return {}, nil, 0

    // Single-level: target lives directly inside native_host's expansion.
    // No projection chain — the lid is already in target.guid's namespace.
    native_ns := scene_find_nested_scene_for_host(s, native_host_tH)
    if native_ns != nil && native_ns.source_prefab == target.guid {
        return native_host_tH, native_ns, target.local_id
    }

    // Multi-level: descend, un-projecting at each NS level.
    return _find_descendant_ns_by_projection(s, native_host_tH, target.guid, target.local_id)
}

// DFS through inner NSs descending from start_host_tH, looking for one whose
// source_prefab matches target_guid where the un-projected lid resolves to a
// real entity in the candidate's subtree. At each NS level the projected value
// is XORed by that NS's local_id_in_parent to peel off one level.
@(private = "file")
_find_descendant_ns_by_projection :: proc(
    s: ^Scene,
    start_host_tH: Transform_Handle,
    target_guid: Asset_GUID,
    projected: Local_ID,
) -> (Transform_Handle, ^NestedScene, Local_ID) {
    for &cand in s.nested_scenes {
        if cand.expand_parent != start_host_tH do continue
        cand_host := nested_scene_resolve_host_handle(s, &cand)
        if cand_host == {} do continue

        // Un-project one level using this candidate's projection key.
        next_projected := local_id_unproject(_ns_projection_key(&cand), projected)

        if cand.source_prefab == target_guid {
            // Verify next_projected resolves in this candidate's instance.
            if _find_source_handle_in_instance(s, &cand, next_projected) != {} {
                return cand_host, &cand, next_projected
            }
            // Wrong branch: continue searching.
        }
        if h, n, lid := _find_descendant_ns_by_projection(s, cand_host, target_guid, next_projected); n != nil {
            return h, n, lid
        }
    }
    return {}, nil, 0
}

@(private = "file")
ChainHop :: struct { guid: Asset_GUID, lid_in_parent: Local_ID }

// Builds the hop chain from `start_host_tH` down to (and including) the inner
// NS whose source_prefab == target_guid AND that actually owns the un-projected
// `projected` lid (live instance OR source/base prefab file, so removed rows on
// repeated nested prefab instances disambiguate cleanly too). Returns false if
// not found.
@(private = "file")
_collect_chain_to_prefab :: proc(
    s: ^Scene,
    start_host_tH: Transform_Handle,
    target_guid: Asset_GUID,
    projected: Local_ID,
    out: ^[dynamic]ChainHop,
) -> bool {
    for &cand in s.nested_scenes {
        if cand.expand_parent != start_host_tH do continue
        cand_host := nested_scene_resolve_host_handle(s, &cand)
        if cand_host == {} do continue
        key := _ns_projection_key(&cand)
        next_proj := projected != 0 ? local_id_unproject(key, projected) : 0
        append(out, ChainHop{guid = cand.source_prefab, lid_in_parent = key})
        if cand.source_prefab == target_guid {
            if projected == 0 ||
               _find_source_handle_in_instance(s, &cand, next_proj) != {} ||
               _prefab_or_base_contains_lid(cand.source_prefab, next_proj) {
                return true
            }
        }
        if _collect_chain_to_prefab(s, cand_host, target_guid, next_proj, out) do return true
        // Backtrack — wrong branch.
        if len(out^) > 0 do pop(out)
    }
    return false
}

// Resolves a breadcrumb to the real runtime Handle of its target. For deep
// breadcrumbs (scene_path non-empty) walks the chain to find the leaf NS host
// then locates the target by prefab-namespaced lid in the host's nested-owned
// subtree. For depth-1 (path empty) the leaf is the native NS host itself.
// Returns {} when any step fails (chain stale, NS not yet materialized, target
// not found). Used by load-time resolution to migrate breadcrumb bimap
// entries from synthetic placeholders to the real target handle.
nested_resolve_breadcrumb_to_handle :: proc(s: ^Scene, bc: Breadcrumb) -> Handle {
    if s == nil do return {}
    // Find the native NS this breadcrumb is anchored to.
    native_ns: ^NestedScene = nil
    for &ns in s.nested_scenes {
        if ns.expand_parent != {} do continue
        if ns.local_id == bc.scene_instance {
            native_ns = &ns
            break
        }
    }
    if native_ns == nil do return {}

    native_host := nested_scene_resolve_host_handle(s, native_ns)
    if native_host == {} do return {}

    // Determine if target is in the native NS's own prefab (depth-1) or
    // deeper. If scene_source.guid matches native_ns.source_prefab, depth-1.
    leaf_host: Transform_Handle
    leaf_ns: ^NestedScene
    leaf_lid: Local_ID
    if asset_guid_is_empty(bc.scene_source.guid) || bc.scene_source.guid == native_ns.source_prefab {
        leaf_host = native_host
        leaf_ns = native_ns
        leaf_lid = bc.scene_source.local_id
    } else {
        leaf_host, leaf_ns, leaf_lid = _nested_walk_override_target(s, native_host, bc.scene_source)
        if leaf_host == {} || leaf_ns == nil do return {}
    }

    return _find_source_handle_in_instance(s, leaf_ns, leaf_lid)
}

// The live handle of a source-prefab lid inside `ns`'s materialized instance.
// Instance lids are registered scene-wide, so this is a composed-lid bimap
// lookup — no subtree walking.
// Public wrapper: the overrides list resolves rows to live objects with the
// same rule revert uses, so a row's label names exactly what its revert touches.
nested_scene_find_source_handle :: proc(s: ^Scene, ns: ^NestedScene, source_lid: Local_ID) -> Handle {
    return _find_source_handle_in_instance(s, ns, source_lid)
}

@(private = "file")
_find_source_handle_in_instance :: proc(s: ^Scene, ns: ^NestedScene, source_lid: Local_ID) -> Handle {
    if s == nil || ns == nil do return {}
    if h, ok := bimap_get(&s.local_ids, nested_scene_instance_lid(s, ns, source_lid)); ok {
        return h
    }
    // A ROOT VARIANT's base content is loaded with registration SKIPPED
    // (_variant_materialize_root), so the variant's own authored lids keep the
    // namespace and the base's lids collide with nothing. Nothing is registered
    // under them, so the bimap cannot answer — walk the live subtree instead and
    // match on the lid each object carries.
    if nested_scene_is_root_variant(s, ns) {
        return _find_lid_in_subtree(nested_scene_resolve_host_handle(s, ns), source_lid)
    }
    return {}
}

// Depth-first search for the transform or component carrying `lid`. Used where
// the scene bimap has no entry — see _find_source_handle_in_instance and _variant_materialize_root.
@(private = "package")
_find_lid_in_subtree :: proc(root_tH: Transform_Handle, lid: Local_ID) -> Handle {
    w := ctx_world()
    t := pool_get(&w.transforms, Handle(root_tH))
    if t == nil do return {}
    if t.local_id == lid do return Handle(root_tH)
    for c in t.components {
        if c.handle.type_key == INVALID_TYPE_KEY do continue
        raw := world_pool_get(w, c.handle)
        if raw == nil do continue
        if (cast(^CompData)raw).local_id == lid do return c.handle
    }
    for child in t.children {
        if h := _find_lid_in_subtree(Transform_Handle(child.handle), lid); h != {} do return h
    }
    return {}
}

// Patches the live field at `(target_id, property_path)` inside `ns`'s
// instance using binary `Scene_TLV` `value`. `cleanup_T` (registered as `type_cleanup_by_typeid`)
// is contracted to free + zero the field, so decoding sees a valid empty
// slot. Returns true on success. Logs and returns false when the locate fails
// or the field type has no registered pointer typeid.
// Public wrapper: undo of a dropdown revert has to restore the live value as
// well as the record (see nested_override_restore_field).
nested_scene_patch_live_field :: proc(
    s: ^Scene,
    ns: ^NestedScene,
    target_id: Local_ID,
    property_path: string,
    value: Scene_TLV,
) -> bool {
    return _nested_patch_live_field(s, ns, target_id, property_path, value)
}

@(private = "file")
_nested_patch_live_field :: proc(
    s: ^Scene,
    ns: ^NestedScene,
    target_id: Local_ID,
    property_path: string,
    value: Scene_TLV,
) -> bool {
    live_ptr, live_tid, found := _nested_find_revert_target(s, ns, target_id, property_path, nil)
    if !found || live_ptr == nil do return false

    if !tlv_decode_into_live_field(value, live_ptr, live_tid) do return false
    // Override values may hold Ref_Local source lids — bind them into the
    // instance namespace (composed lid + live handle).
    _nested_bind_source_refs_in_value(live_ptr, type_info_of(live_tid), s, ns)
    return true
}

// Iterates root NS's `overrides`, applies the deep ones (target.guid points to
// some prefab deeper than ns.source_prefab) by patching the live tree. Shallow
// overrides (target.guid == ns.source_prefab) were already folded in by
// `nested_scene_apply_overrides` during bake.
// Package-visible entry for the variant-root load path (scene_manager): the
// materialized variant root never goes through nested_scene_resolve, so its
// deep overrides must be applied explicitly after its subtree resolves.
nested_scene_apply_deep_overrides_live :: proc(host_tH: Transform_Handle, ns: ^NestedScene) {
    _nested_scene_apply_deep_overrides_live(host_tH, ns)
}

@(private = "file")
_nested_scene_apply_deep_overrides_live :: proc(host_tH: Transform_Handle, ns: ^NestedScene) {
    if ns == nil do return
    w := ctx_world()
    host_t := pool_get(&w.transforms, Handle(host_tH))
    if host_t == nil do return
    s := host_t.scene
    if s == nil do return

    // Track by local_id so any mutation to `s.nested_scenes` (removing/adding
    // deep objects that host nested prefabs) can never dangle `ns`.
    ns_lid := ns.local_id
    is_native := ns.expand_parent == {}

    _nested_apply_deep_removed_objects_live(s, host_tH, ns_lid)
    _nested_apply_deep_removed_components_live(s, host_tH, ns_lid)
    _nested_apply_deep_added_objects_live(s, host_tH, ns_lid, is_native)
    _nested_apply_deep_added_components_live(s, host_tH, ns_lid, is_native)

    cur_ns, ok := scene_nested_scene_by_local_id(s, ns_lid)
    if !ok || cur_ns == nil do return

    for &ov in cur_ns.overrides {
        if asset_guid_is_empty(ov.target.guid) do continue
        if ov.target.guid == cur_ns.source_prefab do continue

        // Deep: descend from native_host, un-projecting through each inner NS
        // by its local_id_in_parent.
        leaf_host, leaf_ns, leaf_lid := _nested_walk_override_target(s, host_tH, ov.target)
        if leaf_host == {} || leaf_ns == nil do continue
        _nested_patch_live_field(s, leaf_ns, leaf_lid, ov.property_path, ov.value)
    }
}

@(private = "file")
_nested_unregister_subtree_lids :: proc(s: ^Scene, w: ^World, tH: Transform_Handle, inside: ^map[Handle]bool) {
    t := pool_get(&w.transforms, Handle(tH))
    if t == nil do return
    k := Handle(tH)
    k.type_key = .Transform
    inside^[k] = true
    bimap_remove_by_val(&s.local_ids, k)
    for c in t.components {
        if c.handle.type_key == INVALID_TYPE_KEY do continue
        bimap_remove_by_val(&s.local_ids, c.handle)
    }
    for child in t.children {
        _nested_unregister_subtree_lids(s, w, Transform_Handle(child.handle), inside)
    }
}

// Removes inner-prefab objects suppressed by a deep Removed_Object record.
@(private = "file")
_nested_apply_deep_removed_objects_live :: proc(s: ^Scene, host_tH: Transform_Handle, ns_lid: Local_ID) {
    cur_ns, ok := scene_nested_scene_by_local_id(s, ns_lid)
    if !ok || cur_ns == nil || len(cur_ns.removed_objects) == 0 do return
    w := ctx_world()
    src_prefab := cur_ns.source_prefab
    targets := make([dynamic]PPtr, 0, len(cur_ns.removed_objects), context.temp_allocator)
    for ro in cur_ns.removed_objects {
        if ro.target.guid == src_prefab || asset_guid_is_empty(ro.target.guid) do continue
        append(&targets, ro.target)
    }
    for tgt in targets {
        _, leaf_ns, leaf_lid := _nested_walk_override_target(s, host_tH, tgt)
        if leaf_ns == nil do continue
        h := _find_source_handle_in_instance(s, leaf_ns, leaf_lid)
        if h == {} || h.type_key != .Transform do continue
        doomed_tH := Transform_Handle(h)
        if doomed_tH == host_tH do continue

        inside := make(map[Handle]bool, 0, context.temp_allocator)
        _nested_unregister_subtree_lids(s, w, doomed_tH, &inside)

        doomed_ns := make([dynamic]Local_ID, 0, 4, context.temp_allocator)
        for &cand in s.nested_scenes {
            if cand.expand_parent == {} do continue
            ep_k := Handle(cand.expand_parent); ep_k.type_key = .Transform
            if ep_k in inside {
                append(&doomed_ns, cand.local_id)
                continue
            }
            if ch := nested_scene_resolve_host_handle(s, &cand); ch != {} {
                ch_k := Handle(ch); ch_k.type_key = .Transform
                if ch_k in inside do append(&doomed_ns, cand.local_id)
            }
        }
        transform_destroy(doomed_tH)
        for dlid in doomed_ns {
            for i in 0 ..< len(s.nested_scenes) {
                if s.nested_scenes[i].local_id != dlid do continue
                breadcrumb_clear_for_nested_scene(s, dlid)
                _ns_purge_instance_lids(s, &s.nested_scenes[i])
                delete(s.nested_scenes[i].source_of_inst)
                nested_scene_free_owned(&s.nested_scenes[i])
                ordered_remove(&s.nested_scenes, i)
                break
            }
        }
    }
}

// Removes inner-prefab components suppressed by a deep Removed_Component record.
@(private = "file")
_nested_apply_deep_removed_components_live :: proc(s: ^Scene, host_tH: Transform_Handle, ns_lid: Local_ID) {
    cur_ns, ok := scene_nested_scene_by_local_id(s, ns_lid)
    if !ok || cur_ns == nil || len(cur_ns.removed_components) == 0 do return
    w := ctx_world()
    for rc in cur_ns.removed_components {
        if rc.target.guid == cur_ns.source_prefab || asset_guid_is_empty(rc.target.guid) do continue
        _, leaf_ns, leaf_lid := _nested_walk_override_target(s, host_tH, rc.target)
        if leaf_ns == nil do continue
        h := _find_source_handle_in_instance(s, leaf_ns, leaf_lid)
        if h == {} || h.type_key == .Transform do continue
        raw := world_pool_get(w, h)
        if raw == nil do continue
        owner_tH := (cast(^CompData)raw).owner
        bimap_remove_by_val(&s.local_ids, h)
        transform_remove_comp(owner_tH, h)
    }
}

// Grafts additions whose parent lives inside a prefab nested WITHIN this
// instance. The shallow graft works on the source prefab's bytes, where such a
// parent does not exist — the inner prefab has not been expanded at that point.
// These records address their parent by the XOR-composed lid (Unity's
// nested_PrefabInstance ^ object fileID), so they resolve only once the whole
// chain is materialized, which is here.
@(private = "file")
_nested_apply_deep_added_objects_live :: proc(s: ^Scene, host_tH: Transform_Handle, ns_lid: Local_ID, is_native: bool) {
    cur_ns, ok := scene_nested_scene_by_local_id(s, ns_lid)
    if !ok || cur_ns == nil || len(cur_ns.added_objects) == 0 do return
    w := ctx_world()
    src_prefab := cur_ns.source_prefab
    aos := make([dynamic]Added_Object, 0, len(cur_ns.added_objects), context.temp_allocator)
    for &ao in cur_ns.added_objects {
        // Shallow records (parent in this instance's own prefab) were already
        // grafted into the bytes — re-adding them here would duplicate.
        if ao.parent.guid == src_prefab || asset_guid_is_empty(ao.parent.guid) do continue
        append(&aos, Added_Object{parent = ao.parent, local_id = ao.local_id, data = slice.clone(ao.data, context.temp_allocator)})
    }
    for &ao in aos {
        _, leaf_ns, leaf_lid := _nested_walk_override_target(s, host_tH, ao.parent)
        if leaf_ns == nil do continue
        parent_tH := _find_source_handle_in_instance(s, leaf_ns, leaf_lid)
        if parent_tH == {} || parent_tH.type_key != .Transform do continue

        if is_native {
            if prev, live := bimap_get(&s.local_ids, ao.local_id); live && pool_valid(&w.transforms, prev) do continue
        }
        if pt := pool_get(&w.transforms, parent_tH); pt != nil {
            dup := false
            for ch in pt.children {
                if ct := pool_get(&w.transforms, ch.handle); ct != nil && ct.local_id == ao.local_id {
                    dup = true
                    break
                }
            }
            if dup do continue
        }

        sf: SceneFile
        if scene_file_unmarshal(ao.data, &sf) != nil do continue
        defer scene_file_destroy(&sf)
        scope_guid := Asset_GUID{} if is_native else leaf_ns.source_prefab
        added_tH := _scene_load_as_child(&sf, Transform_Handle(parent_tH), s, scope_guid, !is_native)
        if added_tH == {} do continue
        if is_native {
            // Host-authored content inside prefab material: leave un-owned so
            // the next save re-captures it (see _mark_subtree_nested_owned).
            if at := pool_get(&w.transforms, Handle(added_tH)); at != nil do at.nested_owned = false
            _scene_resolve_nested_in_subtree(added_tH)
        } else {
            _mark_subtree_nested_owned(added_tH)
            _scene_resolve_nested_in_subtree(added_tH)
        }
    }
}

// Attaches host-added components targeting transforms inside nested inner prefabs.
@(private = "file")
_nested_apply_deep_added_components_live :: proc(s: ^Scene, host_tH: Transform_Handle, ns_lid: Local_ID, is_native: bool) {
    cur_ns, ok := scene_nested_scene_by_local_id(s, ns_lid)
    if !ok || cur_ns == nil || len(cur_ns.added_components) == 0 do return
    w := ctx_world()
    for &ac in cur_ns.added_components {
        if ac.owner.guid == cur_ns.source_prefab || asset_guid_is_empty(ac.owner.guid) do continue
        _, leaf_ns, leaf_lid := _nested_walk_override_target(s, host_tH, ac.owner)
        if leaf_ns == nil do continue
        owner_h := _find_source_handle_in_instance(s, leaf_ns, leaf_lid)
        if owner_h == {} || owner_h.type_key != .Transform do continue
        owner_tH := Transform_Handle(owner_h)
        owner_t := pool_get(&w.transforms, owner_h)
        if owner_t == nil do continue

        live_lid := ac.local_id if is_native else nested_lid_compose(leaf_ns.local_id, ac.local_id)
        if prev, live := bimap_get(&s.local_ids, live_lid); live && world_pool_valid(w, prev) do continue
        dup := false
        for ec in owner_t.components {
            if !world_pool_valid(w, ec.handle) do continue
            if eraw := world_pool_get(w, ec.handle); eraw != nil {
                eb := cast(^CompData)eraw
                if eb.local_id == live_lid || eb.local_id == ac.local_id {
                    dup = true
                    break
                }
            }
        }
        if dup do continue

        if !tlv_validate_full(ac.data) do continue
        stamped, sok := tlv_obj_stamp_component(ac.data, ac.type_guid, live_lid, context.temp_allocator)
        if !sok do continue
        desc, dok := _ext_desc_for_tlv(stamped)
        if !dok do continue
        _world_ensure_ext_pool(w, desc)
        comp_h, comp_ptr := world_pool_create(w, desc.type_key)
        if comp_ptr == nil do continue
        if !_ext_tlv_into(desc, stamped, comp_ptr) {
            world_pool_destroy(w, comp_h)
            continue
        }
        base := cast(^CompData)comp_ptr
        base.local_id = live_lid
        base.owner = owner_tH
        base.nested_owned = !is_native
        append(&owner_t.components, Owned{local_id = live_lid, handle = comp_h})
        if !is_native {
            leaf_ns.source_of_inst[live_lid] = ac.local_id
        }
        bimap_insert(&s.local_ids, live_lid, comp_h)
        _ext_resolve_refs(w, comp_h, s, nil)
    }
}

// The revert baseline: the value of `property_path` at row `leaf_lid` in
// `leaf_ns`'s chain-baked base, extracted directly as binary `Scene_TLV` (zero JSON).
@(private = "file")
_nested_resolved_field_tlv :: proc(s: ^Scene, leaf_ns: ^NestedScene, leaf_lid: Local_ID, property_path: string) -> (val: Scene_TLV, found_field: bool, found_row: bool) {
    raw, ok := chain_baked_base_for_ns(s, leaf_ns)
    if !ok do return nil, false, false
    defer delete(raw)

    prev := context.allocator
    context.allocator = context.temp_allocator
    sf: SceneFile
    uerr := scene_file_unmarshal(raw, &sf)
    context.allocator = prev
    if uerr != nil do return nil, false, false

    for &tr in sf.transforms {
        if tr.local_id != leaf_lid do continue
        if tr_tlv, tok := tlv_encode_any(&tr, typeid_of(Transform), context.temp_allocator); tok {
            if fv, fok := tlv_obj_get_path(tr_tlv, property_path); fok {
                return tlv_clone(fv), true, true
            }
        }
        return nil, false, true
    }
    for c in sf.components {
        if lid, lok := tlv_obj_get_lid(c); lok && lid == leaf_lid {
            if fv, fok := tlv_obj_get_path(c, property_path); fok {
                return tlv_clone(fv), true, true
            }
            return nil, false, true
        }
    }
    return nil, false, false
}

nested_scene_revert_override :: proc(
    s: ^Scene,
    ns: ^NestedScene,
    target: PPtr,
    property_path: string,
    revert_field_ptr: rawptr = nil,
) {
    if s == nil || ns == nil do return
    // Defensive copy in case caller passed a slice aliasing `ns.overrides[i].property_path`
    // which gets freed mid-loop when multiple covered overrides are pruned.
    property_path := strings.clone(property_path, context.temp_allocator)

    has_match := false
    for &ov in ns.overrides {
        if pptr_equals(ov.target, target) && override_path_covers(property_path, ov.property_path) {
            has_match = true
            break
        }
    }
    if !has_match do return

    // Locate the live field AND the leaf prefab the field lives in. The same
    // walk used by deep-override APPLY recovers the leaf NS + leaf-prefab lid;
    // reuse it so revert and apply agree on the target. For a shallow override
    // the leaf prefab is ns.source_prefab and the lid is target.local_id.
    native_host_tH := nested_scene_resolve_host_handle(s, ns)
    leaf_target := target.local_id
    leaf_ns := ns

    is_deep := !asset_guid_is_empty(target.guid) && target.guid != ns.source_prefab
    if is_deep {
        lh, lns, lid := _nested_walk_override_target(s, native_host_tH, target)
        if lh != {} && lns != nil {
            leaf_target = lid
            leaf_ns = lns
        }
    }

    live_ptr, live_tid, found := _nested_find_revert_target(s, leaf_ns, leaf_target, property_path, revert_field_ptr)
    if found && live_ptr != nil {
        baseline, found_field, found_row := _nested_resolved_field_tlv(s, leaf_ns, leaf_target, property_path)
        if found_field {
            defer delete(baseline)
            if tlv_decode_into_live_field(baseline, live_ptr, live_tid) {
                // The baseline's Ref_Local lids are source-namespace — bind
                // them to instance lids + live handles.
                _nested_bind_source_refs_in_value(live_ptr, type_info_of(live_tid), s, leaf_ns)
            }
        } else if found_row {
            // Base prefab row exists but omits this field (newly added struct field or
            // default-omitted value): reset the live field to its Odin zero baseline.
            _ = tlv_reset_live_field_to_zero(live_ptr, live_tid)
        }
    }

    // Remove ALL covered entries (sub-property overrides of a struct-valued
    // field revert together with it; duplicates from stale data go too) —
    // leaving any behind would keep the field visually flagged as overridden
    // and require another revert click.
    write := 0
    for i in 0..<len(ns.overrides) {
        ov := ns.overrides[i]
        if pptr_equals(ov.target, target) && override_path_covers(property_path, ov.property_path) {
            delete(ov.property_path)
            delete(ov.value)
            continue
        }
        ns.overrides[write] = ov
        write += 1
    }
    resize(&ns.overrides, write)
}

// Walks a value freshly decoded from SOURCE-namespace binary Scene_TLV (an override
// value or a revert baseline) and binds every Ref/Ref_Local into `ns`'s
// instance: source lid -> composed instance lid + live handle from the bimap.
// Lids already carrying INSTANCE_LID_BIT (or pointing outside the prefab, e.g.
// host lids in ref-override values) resolve through the bimap as-is.
_nested_bind_source_refs_in_value :: proc(ptr: rawptr, ti: ^runtime.Type_Info, s: ^Scene, ns: ^NestedScene) {
    if ptr == nil || ti == nil || s == nil || ns == nil do return
    Ctx :: struct { s: ^Scene, ns: ^NestedScene }
    ctx := Ctx{s = s, ns = ns}
    _walk_refs_in_value(ptr, ti, proc(kind: _Ref_Visit_Kind, p: rawptr, u: rawptr) {
        c := cast(^Ctx)u
        bind :: proc(s: ^Scene, ns: ^NestedScene, lid: ^Local_ID, handle: ^Handle) {
            if lid^ == 0 do return
            inst := lid^
            if inst & INSTANCE_LID_BIT == 0 {
                if candidate := nested_scene_instance_lid(s, ns, lid^); candidate != 0 {
                    if _, ok := bimap_get(&s.local_ids, candidate); ok do inst = candidate
                }
            }
            if h, ok := bimap_get(&s.local_ids, inst); ok {
                lid^ = inst
                handle^ = h
            }
        }
        #partial switch kind {
        case .Ref:
            ref := cast(^Ref)p
            if asset_guid_is_empty(ref.pptr.guid) do bind(c.s, c.ns, &ref.pptr.local_id, &ref.handle)
        case .Ref_Local:
            rl := cast(^Ref_Local)p
            bind(c.s, c.ns, &rl.local_id, &rl.handle)
        }
    }, &ctx)
}

// ============================== Apply ========================================
//
// Apply pushes overrides INTO a prefab file (spec §4.8) — the mirror of revert.
// One core (`nested_scene_apply_entries`) serves the per-field context menu and
// the Overrides dropdown, for all five override kinds.
//
// The possible destinations for a subject form a chain from the instance's own
// prefab down to the file that physically owns the row (closest → base):
//   - each NESTING ancestor holds the value as a record on its NS-for-child,
//   - each VARIANT in the leaf's inheritance chain holds it as a record on its
//     root NS (a variant file has no base rows to patch),
//   - the OWNER file gets the value baked onto its own rows.
//
// The write model is a resave of each touched scene file: bake edits run the
// same procs the resolve-time bake uses, record edits mutate the typed
// SceneFile, and the result marshals with scene_serialize's options — the file
// comes out exactly as if the edit had been made while editing that prefab.

Apply_Target :: struct {
    guid:     Asset_GUID,
    is_owner: bool, // bake into this file's own rows; false = recorded as override
}

@(private = "file")
_Apply_Level :: struct {
    guid:         Asset_GUID, // the file written at this level
    is_owner:     bool,
    variant_root: bool,       // record goes on the file's root NS
    rec_child:    Asset_GUID, // nesting record identity in the file: source_prefab
    rec_lid:      Local_ID,   //   and file-stable local_id
    subject_guid: Asset_GUID, // guid the record names at this level
    subject_lid:  Local_ID,   // subject lid in this level's namespace
}

// The apply chain for one subject, closest → owner. Fails when the live chain
// or the physical row cannot be resolved (stale record). Temp-allocated.
@(private = "file")
_apply_chain_for_subject :: proc(s: ^Scene, ns: ^NestedScene, subject: PPtr) -> ([]_Apply_Level, bool) {
    if s == nil || ns == nil do return nil, false
    levels := make([dynamic]_Apply_Level, context.temp_allocator)

    nesting_owner := ns.source_prefab
    owner_lid := subject.local_id
    is_deep := !asset_guid_is_empty(subject.guid) && subject.guid != ns.source_prefab
    if is_deep {
        native_host := nested_scene_resolve_host_handle(s, ns)
        if native_host == {} do return nil, false
        hops := make([dynamic]ChainHop, 0, 4, context.temp_allocator)
        if !_collect_chain_to_prefab(s, native_host, subject.guid, subject.local_id, &hops) do return nil, false
        n := len(hops)
        if n == 0 do return nil, false

        // Ancestor record levels, closest first (levels_up n+1 .. 2).
        for j := n + 1; j >= 2; j -= 1 {
            g, idir, plid, rc, tgt, rtp, ok := _apply_resolve_parent(s, ns, subject, j)
            if !ok || idir do return nil, false
            // A variant file carries only its own additions and records — the
            // NS record may physically live down `g`'s base chain.
            file_g, fok := _file_owning_ns_record(g, rc, rtp)
            if !fok do return nil, false
            append(&levels, _Apply_Level{
                guid = file_g, rec_child = rc, rec_lid = rtp,
                subject_guid = tgt, subject_lid = plid,
            })
        }
        _, _, plid1, _, _, _, ok1 := _apply_resolve_parent(s, ns, subject, 1)
        if !ok1 do return nil, false
        nesting_owner = subject.guid
        owner_lid = plid1
    }

    // Variant descent: the row physically lives at the bottom of the leaf's
    // inheritance chain — every variant on the way holds the value as an
    // override on its root NS instead. Lids pass through unchanged (the
    // flatten preserves base lids); the record names the DIRECT base, matching
    // what the variant's own override capture writes.
    cur_guid := nesting_owner
    for _ in 0 ..< 33 {
        if _prefab_file_contains_lid(cur_guid, owner_lid) {
            append(&levels, _Apply_Level{guid = cur_guid, is_owner = true, subject_lid = owner_lid})
            return levels[:], true
        }
        info, iok := asset_db_get_root_info(cur_guid)
        if !iok || !info.is_variant do return nil, false
        append(&levels, _Apply_Level{
            guid = cur_guid, variant_root = true,
            subject_guid = info.base_prefab, subject_lid = owner_lid,
        })
        cur_guid = info.base_prefab
    }
    return nil, false
}

// A prefab's file bytes from scene_lib, registering on first touch.
@(private = "package")
_prefab_raw_bytes :: proc(guid: Asset_GUID) -> ([]byte, bool) {
    raw, has := scene_lib[guid]
    if !has {
        if !scene_lib_register(guid) do return nil, false
        raw, has = scene_lib[guid]
        if !has do return nil, false
    }
    return raw, true
}

// A prefab's file parsed into a temp SceneFile — read-only lifetime, no destroy.
@(private = "file")
_prefab_file_temp :: proc(guid: Asset_GUID) -> (sf: SceneFile, ok: bool) {
    raw, rok := _prefab_raw_bytes(guid)
    if !rok do return {}, false
    prev := context.allocator
    context.allocator = context.temp_allocator
    defer context.allocator = prev
    cpy := make([]byte, len(raw))
    copy(cpy, raw)
    if scene_file_unmarshal(cpy, &sf) != nil do return {}, false
    return sf, true
}

// Whether `guid`'s file or any base along its variant chain owns `lid`.
@(private = "file")
_prefab_or_base_contains_lid :: proc(guid: Asset_GUID, lid: Local_ID) -> bool {
    cur := guid
    for _ in 0 ..< 33 {
        if _prefab_file_contains_lid(cur, lid) do return true
        info, iok := asset_db_get_root_info(cur)
        if !iok || !info.is_variant do return false
        cur = info.base_prefab
    }
    return false
}

// Whether `guid`'s file has a row (transform or component) with `lid`.
@(private = "file")
_prefab_file_contains_lid :: proc(guid: Asset_GUID, lid: Local_ID) -> bool {
    sf, ok := _prefab_file_temp(guid)
    if !ok do return false
    for &tr in sf.transforms {
        if tr.local_id == lid do return true
    }
    for rec in sf.components {
        if l, lok := tlv_obj_get_lid(rec); lok && l == lid do return true
    }
    return false
}

// The file that physically holds the NS record (source_prefab == rec_child,
// local_id == rec_lid): `guid` itself, or — when `guid` is a variant whose
// base contributed the record — the first file down its base chain that has it.
@(private = "file")
_file_owning_ns_record :: proc(guid: Asset_GUID, rec_child: Asset_GUID, rec_lid: Local_ID) -> (Asset_GUID, bool) {
    g := guid
    for _ in 0 ..< 33 {
        sf, ok := _prefab_file_temp(g)
        if !ok do return {}, false
        for &nsr in sf.nested_scenes {
            if nsr.source_prefab == rec_child && nsr.local_id == rec_lid do return g, true
        }
        info, iok := asset_db_get_root_info(g)
        if !iok || !info.is_variant do return {}, false
        g = info.base_prefab
    }
    return {}, false
}

// A structural record is expressible at a level when the resolve-time bake can
// apply it there: baked into the owner, on a variant's root NS (always shallow
// from that file), or on a nesting record whose direct child IS the subject's
// prefab. Deeper nesting records would need a deep structural bake pass that
// does not exist.
@(private = "file")
_level_structural_ok :: proc(lv: _Apply_Level) -> bool {
    return lv.is_owner || lv.variant_root || lv.subject_guid == lv.rec_child
}

// The user-facing target list for one subject, closest → owner. Field
// overrides can apply at every level; pass `structural = true` to keep only
// the levels a structural record is expressible at. Temp-allocated; empty when
// the chain cannot be resolved.
nested_scene_apply_targets :: proc(s: ^Scene, ns: ^NestedScene, subject: PPtr, structural := false) -> []Apply_Target {
    out := make([dynamic]Apply_Target, context.temp_allocator)
    chain, ok := _apply_chain_for_subject(s, ns, subject)
    if !ok do return out[:]
    for &lv in chain {
        if structural && !_level_structural_ok(lv) do continue
        append(&out, Apply_Target{guid = lv.guid, is_owner = lv.is_owner})
    }
    return out[:]
}

// Targets valid for EVERY chosen entry — the Overrides dropdown's Apply menu.
// Ordered by the first entry's chain (closest → base). `is_owner` only when
// the level bakes for all entries. Temp-allocated.
nested_scene_apply_targets_common :: proc(
    s: ^Scene, ns: ^NestedScene,
    entries: []Override_Entry, which: ^map[int]bool = nil,
) -> []Apply_Target {
    out := make([dynamic]Apply_Target, context.temp_allocator)
    first := true
    for e, i in entries {
        if which != nil && !(i in which^) do continue
        subject := e.target
        #partial switch e.kind {
        case .Added_Component, .Added_Object: subject = e.owner
        }
        tl := nested_scene_apply_targets(s, ns, subject, e.kind != .Modified_Property)
        if first {
            append(&out, ..tl)
            first = false
            continue
        }
        w := 0
        for &tg in out {
            keep := false
            for cand in tl {
                if cand.guid == tg.guid {
                    keep = true
                    tg.is_owner = tg.is_owner && cand.is_owner
                    break
                }
            }
            if keep {
                out[w] = tg
                w += 1
            }
        }
        resize(&out, w)
    }
    if first do resize(&out, 0)
    return out[:]
}

// Per-field convenience over the core: one Modified_Property entry, target
// picked by `levels_up` counted 1-based from the DEEP end of the chain
// (1 = the owner file, len(targets) = the instance's own prefab).
nested_scene_apply_override :: proc(
    s: ^Scene, ns: ^NestedScene,
    target: PPtr, property_path: string, levels_up: int = 1,
) -> bool {
    if s == nil || ns == nil || levels_up < 1 do return false
    targets := nested_scene_apply_targets(s, ns, target)
    if levels_up > len(targets) do return false
    host := nested_scene_resolve_host_handle(s, ns)
    if host == {} do return false
    entry := Override_Entry{kind = .Modified_Property, target = target, property_path = property_path}
    return nested_scene_apply_entries(s, Transform_Handle(host), targets[len(targets) - levels_up].guid, {entry})
}

// Determines which prefab file an Apply writes into and in what shape.
// Level model (1-based, deepest -> shallowest):
//   lvl 1            = the field's OWNER prefab (`target.guid` for deep, or
//                      `ns.source_prefab` for shallow). Applied as a DIRECT
//                      field patch (the value is baked into that prefab; it
//                      stops being an override). "Apply to Scene <owner>".
//   lvl 2 .. levels  = each ancestor prefab between the owner and the open
//                      scene's direct prefab (`ns.source_prefab`). Applied as
//                      an override RECORD in that ancestor. "Apply as Override
//                      in <ancestor>".
// For a SHALLOW override (`target.guid == ns.source_prefab`) the owner IS the
// open scene's direct prefab, so there is exactly one level (bake).
// For a DEEP override over hop chain `hops` (len n), levels = n + 1: lvl 1 bakes
// into the leaf (`hops[n-1].guid`), lvl 2 records into `hops[n-2]`'s host …
// lvl n+1 records into `ns.source_prefab`.
@(private = "file")
_apply_resolve_parent :: proc(
    s: ^Scene, ns: ^NestedScene, target: PPtr, levels_up: int,
) -> (parent_guid: Asset_GUID, is_direct: bool, parent_lid: Local_ID,
      rec_child_guid: Asset_GUID, tgt_guid: Asset_GUID, rec_ns_lid: Local_ID, ok: bool) {
    if levels_up < 1 do return {}, false, 0, {}, {}, 0, false

    is_deep := !asset_guid_is_empty(target.guid) && target.guid != ns.source_prefab
    if !is_deep {
        // Shallow: only level 1 (bake into ns.source_prefab's own row).
        if levels_up != 1 do return {}, false, 0, {}, {}, 0, false
        return ns.source_prefab, true, target.local_id, {}, {}, 0, true
    }

    native_host := nested_scene_resolve_host_handle(s, ns)
    if native_host == {} do return {}, false, 0, {}, {}, 0, false

    hops := make([dynamic]ChainHop, 0, 4, context.temp_allocator)
    if !_collect_chain_to_prefab(s, native_host, target.guid, target.local_id, &hops) do return {}, false, 0, {}, {}, 0, false
    n := len(hops)
    if n == 0 do return {}, false, 0, {}, {}, 0, false
    if levels_up > n + 1 do return {}, false, 0, {}, {}, 0, false

    if levels_up == 1 {
        // Bake directly into the owner (leaf) prefab. The lid is the root lid
        // fully un-projected through every hop into the leaf's own namespace.
        plid := target.local_id
        for hop in hops {
            plid = local_id_unproject(hop.lid_in_parent, plid)
        }
        return target.guid, true, plid, {}, {}, 0, true
    }

    // levels_up in 2..n+1 → ancestor override. Map to the host-prefab index:
    // the ancestor stack is [hops[n-2], …, hops[0], ns.source_prefab]; the
    // override RECORD lives in the prefab one above the record's child. Define
    // a := levels_up-1 in 1..n (an "override depth" identical to the old model).
    a := levels_up - 1
    // File = stack[n-a]: ns.source_prefab when n-a == 0, else hops[n-a-1].
    file_idx := n - a
    file_guid := ns.source_prefab if file_idx == 0 else hops[file_idx - 1].guid
    // Record's child NS source_prefab = hops[n-a]; override target.guid stays leaf.
    child_hop := hops[n - a]

    // Un-project the root lid through the first n-a+1 hops (hops[0 .. n-a]).
    plid := target.local_id
    for i in 0..=(n - a) {
        plid = local_id_unproject(hops[i].lid_in_parent, plid)
    }

    return file_guid, false, plid, child_hop.guid, target.guid, child_hop.lid_in_parent, true
}

@(private = "file")
_Rec_Merge :: struct {
    variant_root:  bool,
    rec_child:     Asset_GUID,
    rec_lid:       Local_ID,
    kind:          Override_Entry_Kind,
    subject:       PPtr,
    property_path: string,
    value:         Scene_TLV,
    payload_lid:   Local_ID,
    type_guid:     string,
    payload_data:  []u8,
}

@(private = "file")
_Rec_Clear :: struct {
    variant_root:  bool,
    rec_child:     Asset_GUID,
    rec_lid:       Local_ID,
    subject_lid:   Local_ID,
    property_path: string,
}

// Everything one prefab file receives from an apply, so each file is written
// exactly once however many entries land in it.
@(private = "file")
_File_Edit :: struct {
    guid:     Asset_GUID,
    bake_ovs: [dynamic]Override,
    bake_rc:  [dynamic]Removed_Component,
    bake_ac:  [dynamic]Added_Component,
    bake_ro:  [dynamic]Removed_Object,
    bake_ao:  [dynamic]Added_Object,
    merges:   [dynamic]_Rec_Merge,
    clears:   [dynamic]_Rec_Clear,
}

@(private = "file")
_root_override_value :: proc(ns: ^NestedScene, target: PPtr, property_path: string) -> (Scene_TLV, bool) {
    for &ov in ns.overrides {
        if pptr_equals(ov.target, target) && ov.property_path == property_path {
            return tlv_clone(ov.value, context.temp_allocator), true
        }
    }
    return nil, false
}

@(private = "file")
_root_added_component :: proc(ns: ^NestedScene, lid: Local_ID) -> (Added_Component, bool) {
    for &ac in ns.added_components {
        if ac.local_id == lid do return ac, true
    }
    return {}, false
}

@(private = "file")
_root_added_object :: proc(ns: ^NestedScene, lid: Local_ID) -> (Added_Object, bool) {
    for &ao in ns.added_objects {
        if ao.local_id == lid do return ao, true
    }
    return {}, false
}

// One prefab file an Apply wrote (nested_scene_apply_entries `written`).
Applied_File :: struct {
    guid:   Asset_GUID,
    before: []byte,
    after:  []byte,
}

applied_files_destroy :: proc(files: []Applied_File) {
    for f in files {
        delete(f.before)
        delete(f.after)
    }
}

// Applies the chosen entries into `target_guid` — one of the subjects' chain
// prefabs (nested_scene_apply_targets). Field overrides also clear the same
// field from every chain level SHALLOWER than the target, since shallower-wins
// precedence would otherwise shadow the applied value (§4.8).
//
// Every destination is resolved and every file's new bytes are computed before
// anything is written, so a failing entry aborts the whole apply with the
// files and the live records untouched. On success the applied records drop
// from the root NS — field values stay live, they ARE the new baseline — and
// each touched prefab propagates once: peer instances with their own override
// keep it, peers without pick up the new value. The editor records it as one
// undo step (undo.apply_to_prefab) from `written` and the record snapshots.
//
// `which` filters `entries` by index (nil = all). Triggers propagation, so
// `ns` pointers into s.nested_scenes are invalid afterward.
//
// `written`, when given, receives every file the apply wrote with its bytes
// before and after (context allocator, applied_files_destroy). The editor's
// undo keeps them to write the old bytes back.
// Synchronizes live unsaved host additions (`!nested_owned` components & objects)
// and live unsaved edits to existing Added_Components / Added_Objects onto `native_ns`
// BEFORE destructive teardown (prefab save propagation, variant rematerialize) or
// baking ("Apply to Prefab"), preventing silent loss of unsaved authoring edits!
@(private = "package")
nested_scene_sync_live_additions :: proc(s: ^Scene, native_ns: ^NestedScene) {
    if s == nil || native_ns == nil || native_ns.expand_parent != {} do return
    w := ctx_world()
    if w == nil do return

    root_host := nested_scene_resolve_host_handle(s, native_ns)
    if root_host == {} do return

    // 1. Refresh / capture all live `!nested_owned` components sitting on `root_host`
    //    or any `nested_owned` descendant (including inner nested prefabs).
    _sync_comps_in_subtree :: proc(
        w: ^World,
        s: ^Scene,
        native_ns: ^NestedScene,
        cur_ns: ^NestedScene,
        cur_host: Transform_Handle,
        tH: Transform_Handle,
    ) {
        t := pool_get(&w.transforms, Handle(tH))
        if t == nil do return

        eff_ns   := cur_ns
        eff_host := cur_host
        if tH != cur_host {
            if inner := scene_find_nested_scene_for_host(s, tH); inner != nil && inner != cur_ns {
                eff_ns   = inner
                eff_host = tH
            }
        }

        for c in t.components {
            if !world_pool_valid(w, c.handle) do continue
            raw := world_pool_get(w, c.handle)
            if raw == nil do continue
            base := cast(^CompData)raw
            if base.nested_owned do continue
            if !_type_key_valid(c.handle.type_key) do continue
            desc := component_registry[c.handle.type_key]
            if desc.tid == nil do continue
            guid_str := uuid.to_string_allocated(desc.type_guid, context.temp_allocator)
            if guid_str == "" do continue
            rns, owner_target, loc_ok := nested_scene_locate_root_override(s, eff_host, t.local_id)
            if !loc_ok || rns != native_ns do continue
            tlv, eok := _ext_tlv_from(desc, raw, context.allocator)
            if !eok do continue

            updated := false
            for &ac in native_ns.added_components {
                if ac.local_id == base.local_id {
                    delete(ac.data)
                    ac.data = tlv
                    ac.owner = owner_target
                    updated = true
                    break
                }
            }
            if !updated {
                append(&native_ns.added_components, Added_Component{
                    owner     = owner_target,
                    local_id  = base.local_id,
                    type_guid = strings.clone(guid_str),
                    data      = tlv,
                })
            }
        }

        for child in t.children {
            ct := pool_get(&w.transforms, child.handle)
            if ct == nil || !ct.nested_owned do continue
            _sync_comps_in_subtree(w, s, native_ns, eff_ns, eff_host, Transform_Handle(child.handle))
        }
    }
    _sync_comps_in_subtree(w, s, native_ns, native_ns, root_host, root_host)

    // 2. For regular native instances (not open root Variants, whose added objects
    //    are collected live via `_collect_variant_added_subtree`), refresh / capture
    //    all live `!nested_owned` added objects under `native_ns` and its inner NSs.
    if !nested_scene_is_root_variant(s, native_ns) {
        _capture_object_edits(s, native_ns, native_ns, nil)
        for &sub_ns in s.nested_scenes {
            if sub_ns.expand_parent == {} do continue
            // Walk inner-NS chain up to its enclosing native NS.
            chain := make([dynamic]Local_ID, 0, 4, context.temp_allocator)
            cur := &sub_ns
            owner_native: ^NestedScene = nil
            for _ in 0 ..< 64 {
                ep := cur.expand_parent
                if ep == {} {
                    owner_native = cur
                    break
                }
                cl := cur.local_id_in_parent != 0 ? cur.local_id_in_parent : cur.local_id
                append(&chain, cl)
                outer := scene_find_nested_scene_for_host(s, ep)
                if outer == nil do break
                if outer.expand_parent == {} {
                    owner_native = outer
                    break
                }
                cur = outer
            }
            if owner_native != native_ns do continue
            // `_capture_object_edits` expects outermost-first `chain_lids`.
            for i := 0; i < len(chain) / 2; i += 1 {
                j := len(chain) - 1 - i
                chain[i], chain[j] = chain[j], chain[i]
            }
            _capture_object_edits(s, &sub_ns, native_ns, chain[:])
        }
    }
}

nested_scene_apply_entries :: proc(
    s: ^Scene,
    host_tH: Transform_Handle,
    target_guid: Asset_GUID,
    entries: []Override_Entry,
    which: ^map[int]bool = nil,
    written: ^[dynamic]Applied_File = nil,
) -> bool {
    if s == nil do return false
    ns := scene_find_nested_scene_for_host(s, host_tH)
    if ns == nil || ns.expand_parent != {} do return false

    // Refresh live Added_Component / Added_Object bytes BEFORE reading `_root_added_*`
    // so unsaved Inspector edits to added components/objects are baked into the prefab!
    nested_scene_sync_live_additions(s, ns)

    _Out :: struct {
        guid: Asset_GUID,
        path: string,
        data: []byte,
    }
    outs := make([dynamic]_Out, context.temp_allocator)
    applied := make([dynamic]Override_Entry, context.temp_allocator)

    {
        // Planning and byte computation allocate on TEMP only (the _File_Edit
        // arrays, parsed trees, marshaled outputs) — nothing to free on the
        // failure paths, and the arena outlives the writes below.
        prev_alloc := context.allocator
        context.allocator = context.temp_allocator
        defer context.allocator = prev_alloc

        edits := make([dynamic]_File_Edit)
        file_edit_idx :: proc(edits: ^[dynamic]_File_Edit, g: Asset_GUID) -> int {
            for &fe, i in edits^ {
                if fe.guid == g do return i
            }
            append(edits, _File_Edit{guid = g})
            return len(edits^) - 1
        }

        for e, i in entries {
            if which != nil && !(i in which^) do continue
            subject := e.target
            #partial switch e.kind {
            case .Added_Component, .Added_Object: subject = e.owner
            }
            chain, cok := _apply_chain_for_subject(s, ns, subject)
            if !cok do return false
            tgt_idx := -1
            for &lv, li in chain {
                if lv.guid == target_guid {
                    tgt_idx = li
                    break
                }
            }
            if tgt_idx < 0 do return false
            lv := chain[tgt_idx]
            if e.kind != .Modified_Property && !_level_structural_ok(lv) do return false

            fi := file_edit_idx(&edits, lv.guid)
            if lv.is_owner {
                switch e.kind {
                case .Modified_Property:
                    val, vok := _root_override_value(ns, e.target, e.property_path)
                    if !vok do return false
                    append(&edits[fi].bake_ovs, Override{
                        target        = PPtr{guid = lv.guid, local_id = lv.subject_lid},
                        property_path = e.property_path,
                        value         = val,
                    })
                case .Removed_Component:
                    append(&edits[fi].bake_rc, Removed_Component{
                        target = PPtr{guid = lv.guid, local_id = lv.subject_lid},
                    })
                case .Added_Component:
                    ac, aok := _root_added_component(ns, e.local_id)
                    if !aok do return false
                    append(&edits[fi].bake_ac, Added_Component{
                        owner     = PPtr{guid = lv.guid, local_id = lv.subject_lid},
                        local_id  = ac.local_id,
                        type_guid = ac.type_guid,
                        data      = ac.data,
                    })
                case .Removed_Object:
                    append(&edits[fi].bake_ro, Removed_Object{
                        target = PPtr{guid = lv.guid, local_id = lv.subject_lid},
                    })
                case .Added_Object:
                    ao, aok := _root_added_object(ns, e.local_id)
                    if !aok do return false
                    append(&edits[fi].bake_ao, Added_Object{
                        parent   = PPtr{guid = lv.guid, local_id = lv.subject_lid},
                        local_id = ao.local_id,
                        data     = ao.data,
                    })
                }
            } else {
                m := _Rec_Merge{
                    variant_root = lv.variant_root,
                    rec_child = lv.rec_child, rec_lid = lv.rec_lid,
                    kind = e.kind,
                    subject = PPtr{guid = lv.subject_guid, local_id = lv.subject_lid},
                    property_path = e.property_path,
                }
                #partial switch e.kind {
                case .Modified_Property:
                    val, vok := _root_override_value(ns, e.target, e.property_path)
                    if !vok do return false
                    m.value = val
                case .Added_Component:
                    ac, aok := _root_added_component(ns, e.local_id)
                    if !aok do return false
                    m.payload_lid = ac.local_id
                    m.type_guid = ac.type_guid
                    m.payload_data = ac.data
                case .Added_Object:
                    ao, aok := _root_added_object(ns, e.local_id)
                    if !aok do return false
                    m.payload_lid = ao.local_id
                    m.payload_data = ao.data
                }
                append(&edits[fi].merges, m)
            }

            if e.kind == .Modified_Property {
                for li in 0 ..< tgt_idx {
                    clv := chain[li]
                    ci := file_edit_idx(&edits, clv.guid)
                    append(&edits[ci].clears, _Rec_Clear{
                        variant_root = clv.variant_root,
                        rec_child = clv.rec_child, rec_lid = clv.rec_lid,
                        subject_lid = clv.subject_lid,
                        property_path = e.property_path,
                    })
                }
            }
            append(&applied, e)
        }
        if len(applied) == 0 do return false

        for &fe in edits {
            data, dok := _apply_file_edit_bytes(&fe)
            if !dok do return false
            path, pok := asset_db_get_path(uuid.Identifier(fe.guid))
            if !pok do return false
            if !path_is_writable_in_active_project(path) {
                fmt.printf("[Prefab] Refusing to overwrite read-only or out-of-project prefab: %s\n", path)
                return false
            }
            append(&outs, _Out{guid = fe.guid, path = path, data = data})
        }
    }

    for &o in outs {
        if written != nil {
            before, rerr := os.read_entire_file(o.path, context.allocator)
            if rerr != nil do return false
            append(written, Applied_File{guid = o.guid, before = before, after = slice.clone(o.data)})
        }
        if !os_write_file_atomic(o.path, o.data) do return false
        _prefab_bytes_refresh(o.guid, o.data)
    }

    // The files now carry the applied state — drop the live records. Field
    // records go WITHOUT touching the live value (it is the new baseline); the
    // structural drop is the same record removal revert performs.
    w_apply := ctx_world()
    for &e in applied {
        if e.kind == .Modified_Property {
            write := 0
            for i in 0 ..< len(ns.overrides) {
                ov := ns.overrides[i]
                if pptr_equals(ov.target, e.target) && ov.property_path == e.property_path {
                    delete(ov.property_path)
                    delete(ov.value)
                    continue
                }
                ns.overrides[write] = ov
                write += 1
            }
            resize(&ns.overrides, write)
        } else {
            // Mark just-applied Added_Component / Added_Object as `nested_owned = true`
            // BEFORE `prefab_propagate` runs `nested_scene_sync_live_additions`, so the
            // applied item is NOT re-captured as a host addition and is cleanly replaced
            // by the freshly baked prefab copy during re-resolve!
            if e.kind == .Added_Component && e.local_id != 0 && w_apply != nil {
                marked_c := false
                if ch, ok_c := bimap_get(&s.local_ids, e.local_id); ok_c && world_pool_valid(w_apply, ch) {
                    if raw := world_pool_get(w_apply, ch); raw != nil {
                        (cast(^CompData)raw).nested_owned = true
                        marked_c = true
                    }
                }
                if !marked_c {
                    _mark_comp_by_lid :: proc(w: ^World, tH: Transform_Handle, lid: Local_ID) -> bool {
                        t := pool_get(&w.transforms, Handle(tH))
                        if t == nil do return false
                        for c in t.components {
                            if !world_pool_valid(w, c.handle) do continue
                            if raw := world_pool_get(w, c.handle); raw != nil {
                                b := cast(^CompData)raw
                                if !b.nested_owned && b.local_id == lid {
                                    b.nested_owned = true
                                    return true
                                }
                            }
                        }
                        for ch in t.children {
                            if _mark_comp_by_lid(w, Transform_Handle(ch.handle), lid) do return true
                        }
                        return false
                    }
                    _mark_comp_by_lid(w_apply, host_tH, e.local_id)
                }
            } else if e.kind == .Added_Object && e.local_id != 0 && w_apply != nil {
                marked_o := false
                if oh, ok_o := bimap_get(&s.local_ids, e.local_id); ok_o && oh.type_key == .Transform && pool_valid(&w_apply.transforms, oh) {
                    _mark_subtree_nested_owned(Transform_Handle(oh))
                    marked_o = true
                }
                if !marked_o {
                    _mark_obj_by_lid :: proc(w: ^World, tH: Transform_Handle, lid: Local_ID) -> bool {
                        t := pool_get(&w.transforms, Handle(tH))
                        if t == nil do return false
                        if !t.nested_owned && t.local_id == lid {
                            _mark_subtree_nested_owned(tH)
                            return true
                        }
                        for ch in t.children {
                            if _mark_obj_by_lid(w, Transform_Handle(ch.handle), lid) do return true
                        }
                        return false
                    }
                    _mark_obj_by_lid(w_apply, host_tH, e.local_id)
                }
            }
            nested_override_entry_revert(s, ns, e)
        }
    }

    // One propagation per touched prefab, after all files and the in-memory
    // state agree. NOTE: this re-resolves and may reallocate s.nested_scenes,
    // so `ns` must not be used after this point.
    for &o in outs {
        prefab_propagate(o.guid)
    }
    return true
}

// One file's new bytes: bake edits ride the resolve-time bake procs over the
// raw bytes, record merges and clears mutate the typed SceneFile, and the
// result marshals with scene_serialize's options. Everything temp-allocated,
// the returned bytes included.
@(private = "file")
_apply_file_edit_bytes :: proc(fe: ^_File_Edit) -> ([]byte, bool) {
    raw, rok := _prefab_raw_bytes(fe.guid)
    if !rok do return nil, false

    prev := context.allocator
    context.allocator = context.temp_allocator
    defer context.allocator = prev

    baked := raw
    if len(fe.bake_ovs) > 0 {
        baked = nested_scene_apply_overrides(baked, fe.bake_ovs[:], fe.guid)
    }
    baked = nested_scene_apply_component_edits(
        baked, fe.bake_rc[:], fe.bake_ac[:], fe.guid, fe.bake_ro[:], fe.bake_ao[:])

    sf: SceneFile
    cpy := make([]byte, len(baked))
    copy(cpy, baked)
    if scene_file_unmarshal(cpy, &sf) != nil do return nil, false

    for &m in fe.merges {
        if !_sf_merge_record(&sf, &m) do return nil, false
    }
    for &c in fe.clears {
        // A missing record or override is fine — nothing shadows there.
        _sf_clear_override(&sf, &c)
    }

    return scene_binary_encode(&sf, context.temp_allocator)
}

@(private = "file")
_sf_find_record_ns :: proc(sf: ^SceneFile, variant_root: bool, rec_child: Asset_GUID, rec_lid: Local_ID) -> ^NestedScene {
    for &nsr in sf.nested_scenes {
        if variant_root {
            if nsr.transform_parent == 0 do return &nsr
        } else if nsr.source_prefab == rec_child && nsr.local_id == rec_lid {
            return &nsr
        }
    }
    return nil
}

// Merges one record onto the file's NS. Replace-or-append for fields, identity-
// deduped append for the structural kinds — the shapes are the typed record
// structs themselves, so the file comes out exactly as a save would write it.
// Runs on a temp SceneFile: clones land on temp, nothing is destroyed.
@(private = "file")
_sf_merge_record :: proc(sf: ^SceneFile, m: ^_Rec_Merge) -> bool {
    nsr := _sf_find_record_ns(sf, m.variant_root, m.rec_child, m.rec_lid)
    if nsr == nil do return false
    switch m.kind {
    case .Modified_Property:
        for &ov in nsr.overrides {
            if pptr_equals(ov.target, m.subject) && ov.property_path == m.property_path {
                ov.value = tlv_clone(m.value, context.temp_allocator)
                return true
            }
        }
        append(&nsr.overrides, Override{
            target        = m.subject,
            property_path = strings.clone(m.property_path, context.temp_allocator),
            value         = tlv_clone(m.value, context.temp_allocator),
        })
    case .Removed_Component:
        for &rc in nsr.removed_components {
            if pptr_equals(rc.target, m.subject) do return true
        }
        append(&nsr.removed_components, Removed_Component{target = m.subject})
    case .Added_Component:
        for &ac in nsr.added_components {
            if ac.local_id == m.payload_lid {
                ac.owner = m.subject
                ac.type_guid = strings.clone(m.type_guid, context.temp_allocator)
                ac.data = slice.clone(m.payload_data, context.temp_allocator)
                return true
            }
        }
        append(&nsr.added_components, Added_Component{
            owner     = m.subject,
            local_id  = m.payload_lid,
            type_guid = strings.clone(m.type_guid, context.temp_allocator),
            data      = slice.clone(m.payload_data, context.temp_allocator),
        })
    case .Removed_Object:
        for &ro in nsr.removed_objects {
            if pptr_equals(ro.target, m.subject) do return true
        }
        append(&nsr.removed_objects, Removed_Object{target = m.subject})
    case .Added_Object:
        for &ao in nsr.added_objects {
            if ao.local_id == m.payload_lid {
                ao.parent = m.subject
                ao.data = slice.clone(m.payload_data, context.temp_allocator)
                return true
            }
        }
        append(&nsr.added_objects, Added_Object{
            parent   = m.subject,
            local_id = m.payload_lid,
            data     = slice.clone(m.payload_data, context.temp_allocator),
        })
    }
    return true
}

// Removes every (subject_lid, property_path) override from the file's NS —
// the clear-above-target half of Apply. Matching by lid alone mirrors what the
// level's own capture writes (one guid per lid at one level).
@(private = "file")
_sf_clear_override :: proc(sf: ^SceneFile, c: ^_Rec_Clear) {
    nsr := _sf_find_record_ns(sf, c.variant_root, c.rec_child, c.rec_lid)
    if nsr == nil do return
    write := 0
    for i in 0 ..< len(nsr.overrides) {
        ov := nsr.overrides[i]
        if ov.target.local_id == c.subject_lid && ov.property_path == c.property_path do continue
        nsr.overrides[write] = ov
        write += 1
    }
    resize(&nsr.overrides, write)
}


nested_scene_add :: proc(s: ^Scene, source_prefab: Asset_GUID, host_tH: Transform_Handle, sibling_index: int) -> ^NestedScene {
    if s == nil do return nil
    w := ctx_world()
    t := pool_get(&w.transforms, Handle(host_tH))
    if t == nil do return nil
    ns := NestedScene{
        local_id         = scene_new_lid(s),
        source_prefab    = source_prefab,
        transform_parent = t.local_id,
        sibling_index    = sibling_index,
    }
    append(&s.nested_scenes, ns)
    ns_ptr := &s.nested_scenes[len(s.nested_scenes) - 1]
    nested_scene_attach_host_breadcrumb(s, ns_ptr, t.local_id)
    return ns_ptr
}

// Strips nested-scene metadata from `host_tH`'s subtree, leaving plain
// transforms/components in place. Used for runtime instantiation: the
// override-baked content from `nested_scene_resolve` is kept, but the
// NestedScene records, breadcrumbs, and `nested_owned` flags are dropped so
// the spawned subtree behaves like a flat hierarchy with no editor bookkeeping.
nested_scene_unpack_subtree :: proc(host_tH: Transform_Handle) {
    w := ctx_world()
    ht := pool_get(&w.transforms, Handle(host_tH))
    if ht == nil do return
    s := ht.scene
    if s == nil do return

    // Clear nested-owned flags AND renumber transforms/components with fresh
    // scene-unique local_ids. The resolved subtree carries lids from multiple
    // prefab namespaces (e.g. bullet's "Transform" lid=2 alongside c.scene's
    // own lid=2), which is fine while they're nested-owned because they aren't
    // registered in s.local_ids — but scene_copy_subtree serializes them by
    // their `local_id` field, producing binary SceneFile data with duplicate ids that break
    // _scene_file_remap_local_ids on every subsequent paste.
    remap := make(map[Local_ID]Local_ID, 0, context.temp_allocator)

    renumber :: proc(w: ^World, tH: Transform_Handle, s: ^Scene, remap: ^map[Local_ID]Local_ID) {
        t := pool_get(&w.transforms, Handle(tH))
        if t == nil do return
        t.nested_owned = false

        old_lid := t.local_id
        new_lid := scene_new_lid(s)
        if old_lid != 0 {
            remap[old_lid] = new_lid
        }
        bimap_remove_by_val(&s.local_ids, Handle(tH))
        if pool_valid(&w.transforms, t.parent.handle) {
            pt := pool_get(&w.transforms, t.parent.handle)
            if pt != nil {
                for &child in pt.children {
                    if child.handle == Handle(tH) {
                        child.pptr.local_id = new_lid
                        break
                    }
                }
            }
        }
        for child in t.children {
            ct := pool_get(&w.transforms, child.handle)
            if ct == nil do continue
            if ct.parent.pptr.local_id == t.local_id {
                ct.parent.pptr.local_id = new_lid
            }
        }
        t.local_id = new_lid
        bimap_insert(&s.local_ids, new_lid, Handle(tH))

        for &c in t.components {
            if c.handle.type_key == INVALID_TYPE_KEY do continue
            if !world_pool_valid(w, c.handle) do continue
            raw := world_pool_get(w, c.handle)
            if raw == nil do continue
            base := cast(^CompData)raw
            base.nested_owned = false
            old_clid := base.local_id
            new_clid := scene_new_lid(s)
            if old_clid != 0 {
                remap[old_clid] = new_clid
            }
            bimap_remove_by_val(&s.local_ids, c.handle)
            base.local_id = new_clid
            c.local_id = new_clid
            bimap_insert(&s.local_ids, new_clid, c.handle)
        }

        for child in t.children {
            renumber(w, Transform_Handle(child.handle), s, remap)
        }
    }
    remap_subtree_refs :: proc(w: ^World, tH: Transform_Handle, remap: ^map[Local_ID]Local_ID) {
        t := pool_get(&w.transforms, Handle(tH))
        if t == nil do return
        for &c in t.components {
            if c.handle.type_key == INVALID_TYPE_KEY do continue
            if !world_pool_valid(w, c.handle) do continue
            raw := world_pool_get(w, c.handle)
            if raw == nil do continue
            ti := type_info_of(get_typeid_by_type_key(c.handle.type_key))
            if ti != nil {
                _remap_refs_in_value(raw, ti, remap)
            }
        }
        for child in t.children {
            remap_subtree_refs(w, Transform_Handle(child.handle), remap)
        }
    }
    is_in_subtree :: proc(w: ^World, tH, root: Transform_Handle) -> bool {
        cur := tH
        for cur != {} {
            if cur == root do return true
            ct := pool_get(&w.transforms, Handle(cur))
            if ct == nil do return false
            cur = Transform_Handle(ct.parent.handle)
        }
        return false
    }

    // Drop the subtree's NS records BEFORE the renumber: host resolution is
    // lid-based (host pegs, transform_parent), and the renumber re-mints every
    // lid — after it, no record's host resolves and every record silently
    // leaks into the scene's metadata.
    ns_lids := make([dynamic]Local_ID, 0, 8, context.temp_allocator)
    for &ns in s.nested_scenes {
        host := nested_scene_resolve_host_handle(s, &ns)
        if host == {} do continue
        if is_in_subtree(w, host, host_tH) {
            append(&ns_lids, ns.local_id)
        }
    }

    for ns_lid in ns_lids {
        breadcrumb_clear_for_nested_scene(s, ns_lid)
        for i in 0..<len(s.nested_scenes) {
            if s.nested_scenes[i].local_id != ns_lid do continue
            ns := &s.nested_scenes[i]
            _ns_purge_instance_lids(s, ns)
            delete(ns.source_of_inst)
            nested_scene_free_owned(ns)
            ordered_remove(&s.nested_scenes, i)
            break
        }
    }

    renumber(w, host_tH, s, &remap)
    remap_subtree_refs(w, host_tH, &remap)
}

nested_scene_remove :: proc(s: ^Scene, host_tH: Transform_Handle) {
    if s == nil do return
    w := ctx_world()
    t := pool_get(&w.transforms, Handle(host_tH))
    if t == nil do return
    for i in 0 ..< len(s.nested_scenes) {
        if nested_scene_hosts_transform(s, &s.nested_scenes[i], host_tH) {
            ns := &s.nested_scenes[i]
            breadcrumb_clear_for_nested_scene(s, ns.local_id)
            _ns_purge_instance_lids(s, ns)
            delete(ns.source_of_inst)
            nested_scene_free_owned(ns)
            ordered_remove(&s.nested_scenes, i)
            return
        }
    }
}

scene_nested_scene_by_local_id :: proc(s: ^Scene, ns_local_id: Local_ID) -> (^NestedScene, bool) {
    if s == nil do return nil, false
    for &ns in s.nested_scenes {
        if ns.local_id == ns_local_id do return &ns, true
    }
    return nil, false
}

BREADCRUMB_SYNTH_HANDLE_INDEX_BASE :: u32(0x8000_0000)

breadcrumb_alloc_synthetic_handle :: proc(s: ^Scene) -> Handle {
    s.breadcrumb_synth_seq += 1
    return Handle{
        index      = BREADCRUMB_SYNTH_HANDLE_INDEX_BASE + s.breadcrumb_synth_seq,
        generation = 0,
        type_key   = INVALID_TYPE_KEY,
    }
}

scene_breadcrumb_put :: proc(s: ^Scene, bc: Breadcrumb) -> bool {
    if s == nil || bc.local_id == 0 do return false
    if _, had := s.breadcrumb_data[bc.local_id]; had {
        bimap_remove_by_key(&s.local_ids, bc.local_id)
    }
    h := breadcrumb_alloc_synthetic_handle(s)
    bimap_insert(&s.local_ids, bc.local_id, h)
    s.breadcrumb_data[bc.local_id] = bc
    return true
}

breadcrumb_get :: proc(s: ^Scene, placeholder_local_id: Local_ID) -> (Breadcrumb, bool) {
    if s == nil || placeholder_local_id == 0 do return {}, false
    bc, ok := s.breadcrumb_data[placeholder_local_id]
    return bc, ok
}

breadcrumb_placeholder :: proc(s: ^Scene, scene_instance: Local_ID, src: PPtr) -> (Local_ID, bool) {
    if s == nil || scene_instance == 0 do return 0, false
    for _, bc in s.breadcrumb_data {
        if bc.scene_instance != scene_instance do continue
        if !pptr_equals(bc.scene_source, src) do continue
        return bc.local_id, true
    }
    return 0, false
}

breadcrumb_create :: proc(s: ^Scene, scene_instance: Local_ID, src: PPtr) -> (Local_ID, bool) {
    if s == nil || scene_instance == 0 do return 0, false
    if _, ok := scene_nested_scene_by_local_id(s, scene_instance); !ok do return 0, false
    if ph, ok := breadcrumb_placeholder(s, scene_instance, src); ok {
        return ph, true
    }
    lid := scene_new_lid(s)
    if !scene_breadcrumb_put(s, Breadcrumb{
        local_id       = lid,
        scene_source   = src,
        scene_instance = scene_instance,
    }) {
        return 0, false
    }
    return lid, true
}

breadcrumb_materialize_target :: proc(s: ^Scene, scene_instance: Local_ID, target: PPtr) -> (PPtr, bool) {
    if s == nil || scene_instance == 0 do return {}, false
    if asset_guid_is_empty(target.guid) {
        return target, true
    }
    peg, ok := breadcrumb_create(s, scene_instance, target)
    if !ok do return {}, false
    return PPtr{local_id = peg, guid = Asset_GUID{}}, true
}

breadcrumb_remove :: proc(s: ^Scene, placeholder_local_id: Local_ID) -> bool {
    if s == nil || placeholder_local_id == 0 do return false
    if _, ok := s.breadcrumb_data[placeholder_local_id]; !ok do return false
    bimap_remove_by_key(&s.local_ids, placeholder_local_id)
    delete_key(&s.breadcrumb_data, placeholder_local_id)
    return true
}

breadcrumb_clear_for_nested_scene :: proc(s: ^Scene, scene_instance: Local_ID) {
    if s == nil || scene_instance == 0 do return
    to_del := make([dynamic]Local_ID, 0, 8, context.temp_allocator)
    for _, bc in s.breadcrumb_data {
        if bc.scene_instance == scene_instance {
            append(&to_del, bc.local_id)
        }
    }
    for lid in to_del {
        breadcrumb_remove(s, lid)
    }
}

breadcrumb_is_placeholder :: proc(s: ^Scene, local_id: Local_ID) -> bool {
    if s == nil || local_id == 0 do return false
    _, ok := s.breadcrumb_data[local_id]
    return ok
}
