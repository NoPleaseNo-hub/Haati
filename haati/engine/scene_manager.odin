package engine

import "base:runtime"
import "core:fmt"
import "core:slice"
import "core:strings"
import "core:encoding/uuid"
import "core:path/filepath"

MAX_SCENES :: 100
Scene_ID :: i16

scene_lib: map[Asset_GUID][]byte

// Pre-baked, fully-unpacked subtree bytes per prefab GUID. Built lazily on the
// first runtime instantiate (scene_instantiate_guid) by going through nested
// resolve + unpack once, then snapshotting the flat result. Subsequent
// instantiates of the same prefab skip the resolve work entirely and just
// scene_paste_subtree the cached bytes.
@(private)
scene_lib_unpacked_cache: map[Asset_GUID][]byte

SceneManager :: struct {
    loaded: [MAX_SCENES]^Scene,
    count: int,
    active_scene: Scene_ID,
}

sm_scene_get_active :: proc() -> ^Scene {
    scene_manager := ctx_scene_manager()
    if scene_manager == nil do return nil
    idx := scene_manager.active_scene
    if idx < 0 || int(idx) >= scene_manager.count do return nil
    return scene_manager.loaded[idx]
}

// The active scene only when it belongs to `w`, else nil. The scene manager
// is global while worlds are not — identity stamping (transform_new, reparent
// fallbacks) must use this so an object created in a preview world never
// binds to the live world's scene.
sm_scene_active_in_world :: proc(w: ^World) -> ^Scene {
    s := sm_scene_get_active()
    if s == nil || s.world != w do return nil
    return s
}

@(private = "file")
_sm_trim_count :: proc(scene_manager: ^SceneManager) {
    if scene_manager == nil do return
    for scene_manager.count > 0 && scene_manager.loaded[scene_manager.count - 1] == nil {
        scene_manager.count -= 1
    }
}

sm_loaded_scene_count :: proc() -> int {
    scene_manager := ctx_scene_manager()
    if scene_manager == nil do return 0
    n := 0
    limit := min(scene_manager.count, MAX_SCENES)
    for i in 0 ..< limit {
        if scene_manager.loaded[i] != nil do n += 1
    }
    return n
}

sm_scene_set_active :: proc(s: ^Scene) {
    scene_manager := ctx_scene_manager()
    if scene_manager == nil do return
    if s == nil {
        scene_manager.active_scene = -1
        return
    }
    for i in 0..<scene_manager.count {
        if scene_manager.loaded[i] == s {
            scene_manager.active_scene = Scene_ID(i)
            return
        }
    }
    slot := sm_find_free_slot()
    if slot >= 0 {
        scene_manager.loaded[slot] = s
        scene_manager.active_scene = slot
        if int(slot) >= scene_manager.count {
            scene_manager.count = int(slot) + 1
        }
    }
}

// Returns the active scene (ensuring its root transform is valid), or creates
// and activates a fresh untitled scene with a valid Root transform if no scene
// is currently active. Prevents interactive spawners (CAD CSG/Mesh tools,
// Shift+A catalog, GameObject menu) from silently no-oping in an empty viewport.
sm_ensure_active_scene :: proc(kind: Scene_Kind = .Scene3D) -> ^Scene {
    if s := sm_scene_get_active(); s != nil {
        scene_ensure_root(s)
        return s
    }
    if ctx_world() == nil || ctx_scene_manager() == nil do return nil
    s := scene_new(kind)
    sm_scene_set_active(s)
    scene_ensure_root(s)
    return s
}

sm_find_free_slot :: proc() -> Scene_ID {
    scene_manager := ctx_scene_manager()
    if scene_manager == nil do return -1
    for i in 0..<MAX_SCENES {
        if scene_manager.loaded[i] == nil {
            return Scene_ID(i)
        }
    }
    return -1
}

// Extensible per-scene asset eviction hooks (lets plugins pin active GUIDs or
// evict their own caches like audio buffers when scenes unload without upward imports).
Scene_Asset_Keep_Collector :: proc(keep: ^map[Asset_GUID]bool)
Scene_Asset_Evict_Hook     :: proc(keep: map[Asset_GUID]bool)

@(private = "file")
_scene_asset_keep_collectors: [dynamic]Scene_Asset_Keep_Collector
@(private = "file")
_scene_asset_evict_hooks: [dynamic]Scene_Asset_Evict_Hook

scene_register_asset_keep_collector :: proc(fn: Scene_Asset_Keep_Collector) {
    if fn == nil do return
    if _scene_asset_keep_collectors == nil {
        _scene_asset_keep_collectors = make([dynamic]Scene_Asset_Keep_Collector, 0, 4, runtime.default_allocator())
    }
    for existing in _scene_asset_keep_collectors {
        if existing == fn do return
    }
    append(&_scene_asset_keep_collectors, fn)
}

scene_register_asset_evict_hook :: proc(fn: Scene_Asset_Evict_Hook) {
    if fn == nil do return
    if _scene_asset_evict_hooks == nil {
        _scene_asset_evict_hooks = make([dynamic]Scene_Asset_Evict_Hook, 0, 4, runtime.default_allocator())
    }
    for existing in _scene_asset_evict_hooks {
        if existing == fn do return
    }
    append(&_scene_asset_evict_hooks, fn)
}

@(phase={key=Shutdown})
_scene_asset_evict_hooks_shutdown :: proc() {
    delete(_scene_asset_keep_collectors)
    delete(_scene_asset_evict_hooks)
    _scene_asset_keep_collectors = nil
    _scene_asset_evict_hooks = nil
}

@(private = "file")
_collect_value_asset_guids :: proc(val_ptr: rawptr, ti: ^runtime.Type_Info, keep: ^map[Asset_GUID]bool, depth: int) {
    if val_ptr == nil || ti == nil || depth > 8 do return
    if ti.id == typeid_of(Asset_GUID) {
        g := (^Asset_GUID)(val_ptr)^
        if !asset_guid_is_empty(g) {
            keep^[g] = true
        }
        return
    }
    if ti.id == typeid_of(PPtr) {
        p := (^PPtr)(val_ptr)^
        if !asset_guid_is_empty(p.guid) {
            keep^[p.guid] = true
        }
        return
    }
    base := runtime.type_info_base(ti)
    #partial switch v in base.variant {
    case ^runtime.Type_Info_Struct:
        for fi in 0 ..< int(v.field_count) {
            ft := v.types[fi]
            if ft == nil do continue
            _collect_value_asset_guids(rawptr(uintptr(val_ptr) + v.offsets[fi]), ft, keep, depth + 1)
        }
    case ^runtime.Type_Info_Array:
        if v.elem == nil || v.elem_size <= 0 do return
        for i in 0 ..< v.count {
            _collect_value_asset_guids(rawptr(uintptr(val_ptr) + uintptr(i * v.elem_size)), v.elem, keep, depth + 1)
        }
    case ^runtime.Type_Info_Slice:
        if v.elem == nil || v.elem_size <= 0 do return
        raw := (^runtime.Raw_Slice)(val_ptr)^
        if raw.data == nil || raw.len <= 0 do return
        for i in 0 ..< raw.len {
            _collect_value_asset_guids(rawptr(uintptr(raw.data) + uintptr(i * v.elem_size)), v.elem, keep, depth + 1)
        }
    case ^runtime.Type_Info_Dynamic_Array:
        if v.elem == nil || v.elem_size <= 0 do return
        raw := (^runtime.Raw_Dynamic_Array)(val_ptr)^
        if raw.data == nil || raw.len <= 0 do return
        for i in 0 ..< raw.len {
            _collect_value_asset_guids(rawptr(uintptr(raw.data) + uintptr(i * v.elem_size)), v.elem, keep, depth + 1)
        }
    }
}

// Generic RTTI collector: scans every live component on every Transform in `w`
// (covering engine, plugin, and user script components with zero hardcoded switches)
// plus expands textures referenced by live Material cache entries.
scene_collect_live_asset_guids :: proc(w: ^World, keep: ^map[Asset_GUID]bool) {
    if w == nil || keep == nil do return
    it := pool_iterator(&w.transforms)
    for t, _ in pool_next(&it) {
        if !asset_guid_is_empty(t.scene_asset_guid) {
            keep^[t.scene_asset_guid] = true
        }
        for c in t.components {
            if !_type_key_valid(c.handle.type_key) do continue
            raw := world_pool_get(w, c.handle)
            if raw == nil do continue
            tid := get_typeid_by_type_key(c.handle.type_key)
            if tid == nil do continue
            _collect_value_asset_guids(raw, type_info_of(tid), keep, 0)
        }
    }
    // Expand transitive material -> texture/shader references for already-loaded materials.
    mat_guids := make([dynamic]Asset_GUID, 0, len(keep^), context.temp_allocator)
    for g in keep^ {
        if g in material_cache {
            append(&mat_guids, g)
        }
    }
    for mg in mat_guids {
        if mat, ok := &material_cache[mg]; ok {
            if !asset_guid_is_empty(mat.texture)       do keep^[mat.texture] = true
            if !asset_guid_is_empty(mat.normal_map)    do keep^[mat.normal_map] = true
            if !asset_guid_is_empty(mat.orm_map)       do keep^[mat.orm_map] = true
            if !asset_guid_is_empty(mat.emissive_map)  do keep^[mat.emissive_map] = true
            if !asset_guid_is_empty(mat.custom_shader) do keep^[mat.custom_shader] = true
            for mt in mat.textures {
                if !asset_guid_is_empty(mt.texture) do keep^[mt.texture] = true
            }
        }
    }
}

// Evicts unused cached textures, meshes, and plugin-registered caches that are
// not referenced by any remaining loaded scene (or `extra_world`).
scene_evict_unused_assets :: proc(extra_world: ^World = nil) -> (evicted_textures: int, evicted_meshes: int) {
    keep := make(map[Asset_GUID]bool, 64, context.temp_allocator)
    visited_worlds := make([dynamic]^World, 0, 4, context.temp_allocator)
    collect_world := proc(w: ^World, visited: ^[dynamic]^World, keep: ^map[Asset_GUID]bool) {
        if w == nil do return
        for vw in visited^ {
            if vw == w do return
        }
        append(visited, w)
        scene_collect_live_asset_guids(w, keep)
    }

    if sm := ctx_scene_manager(); sm != nil {
        for i in 0 ..< sm.count {
            sc := sm.loaded[i]
            if sc != nil && sm_scene_is_valid(sc) {
                collect_world(sc.world, &visited_worlds, &keep)
            }
        }
    }
    collect_world(extra_world, &visited_worlds, &keep)
    collect_world(ctx_world(), &visited_worlds, &keep)

    for fn in _scene_asset_keep_collectors {
        if fn != nil do fn(&keep)
    }

    evicted_textures = texture_cache_evict_unused(keep)
    evicted_meshes   = mesh_cache_evict_unused(keep)
    for hook in _scene_asset_evict_hooks {
        if hook != nil do hook(keep)
    }
    return evicted_textures, evicted_meshes
}

sm_scene_unload :: proc(scene: ^Scene) {
    if scene == nil do return
    if !sm_scene_is_valid(scene) do return
    scene_manager := ctx_scene_manager()
    if scene_manager == nil do return
    w := scene.world

    found := false
    was_active := false
    for i in 0..<scene_manager.count {
        if scene_manager.loaded[i] == scene {
            was_active = scene_manager.active_scene == Scene_ID(i)
            scene_destroy(scene)
            scene_manager.loaded[i] = nil
            if was_active {
                scene_manager.active_scene = -1
            }
            found = true
            break
        }
    }
    if !found do return
    _sm_trim_count(scene_manager)
    if was_active {
        for i in 0..<scene_manager.count {
            cand := scene_manager.loaded[i]
            if cand != nil && sm_scene_is_valid(cand) && cand.world == w {
                scene_manager.active_scene = Scene_ID(i)
                break
            }
        }
        if scene_manager.active_scene < 0 {
            for i in 0..<scene_manager.count {
                cand := scene_manager.loaded[i]
                if cand != nil && sm_scene_is_valid(cand) {
                    scene_manager.active_scene = Scene_ID(i)
                    break
                }
            }
        }
    }
    // Reclaim VRAM for textures/meshes no longer referenced by any remaining loaded scene.
    _, _ = scene_evict_unused_assets(w)
}

sm_scene_destroy_or_unload :: proc(scene: ^Scene) {
	if scene == nil do return
	scene_manager := ctx_scene_manager()
	if scene_manager != nil {
		for i in 0 ..< scene_manager.count {
			if scene_manager.loaded[i] == scene {
				sm_scene_unload(scene)
				return
			}
		}
	}
	scene_destroy(scene)
}

sm_scene_is_valid :: proc(scene: ^Scene) -> bool {
    return scene != nil && scene.generation > 0
}

// True when the pointer is one of the currently loaded scenes. Distinct from
// sm_scene_is_valid: a stale pointer into freed memory must never be
// dereferenced, so identity is checked against the loaded slots first.
sm_scene_is_loaded :: proc(scene: ^Scene) -> bool {
    if scene == nil do return false
    scene_manager := ctx_scene_manager()
    if scene_manager == nil do return false
    for i in 0..<scene_manager.count {
        if scene_manager.loaded[i] == scene do return sm_scene_is_valid(scene)
    }
    return false
}

// The loaded scene with this session id (Scene.session_id), or nil. 0 never matches.
sm_scene_find_by_session_id :: proc(id: u32) -> ^Scene {
    if id == 0 do return nil
    scene_manager := ctx_scene_manager()
    if scene_manager == nil do return nil
    for i in 0..<scene_manager.count {
        s := scene_manager.loaded[i]
        if s != nil && sm_scene_is_valid(s) && s.session_id == id do return s
    }
    return nil
}

// The loaded scene backed by the given asset, or nil (empty guid never matches).
sm_scene_find_by_guid :: proc(guid: Asset_GUID) -> ^Scene {
    if asset_guid_is_empty(guid) do return nil
    scene_manager := ctx_scene_manager()
    if scene_manager == nil do return nil
    for i in 0..<scene_manager.count {
        s := scene_manager.loaded[i]
        if s != nil && sm_scene_is_valid(s) && s.asset_guid == guid do return s
    }
    return nil
}

sm_scene_invalidate :: proc(scene: ^Scene) {
    if scene == nil do return
    scene.generation = 0
}

_scene_load_single :: proc(scene_file: ^SceneFile, scene_asset_guid: Asset_GUID = {}) -> ^Scene {
    scene_manager := ctx_scene_manager()
    if scene_manager == nil do return nil
    for i in 0..<scene_manager.count {
        if scene_manager.loaded[i] != nil {
            sm_scene_unload(scene_manager.loaded[i])
        }
    }
    scene_manager.count = 0
    scene_manager.active_scene = -1
    gpu_vfx_clear_all()
    return _scene_load_additive(scene_file, scene_asset_guid)
}

// Replace ONE loaded scene's contents from a SceneFile, leaving every other loaded
// scene untouched. The replacement takes over the target's slot, keeping its index
// and active-scene status. _scene_load_single is the whole-world form.
//
// The Scene POINTER does not survive: scene_destroy frees it, so callers re-read
// the returned pointer. Handles into the old scene are invalid too, since every
// object is re-created; identity is re-resolved by local_id. The scene's own
// identity, session_id, carries over to the replacement.
scene_reload_in_place :: proc(target: ^Scene, scene_file: ^SceneFile, scene_asset_guid: Asset_GUID = {}) -> ^Scene {
    if target == nil do return nil
    scene_manager := ctx_scene_manager()
    if scene_manager == nil do return nil

    slot := -1
    for i in 0 ..< scene_manager.count {
        if scene_manager.loaded[i] == target {
            slot = i
            break
        }
    }
    if slot < 0 do return nil // not loaded: nothing to replace in place

    was_active := scene_manager.active_scene == Scene_ID(slot)
    session_id := target.session_id

    // Destroy `target` BEFORE clearing the slot (matching `sm_scene_unload`) so entity
    // cleanup hooks see live-scene membership, then clear the slot before building the
    // replacement so `_scene_load_additive`'s slot search can reuse it.
    scene_destroy(target)
    scene_manager.loaded[slot] = nil
    if was_active do scene_manager.active_scene = -1

    s := _scene_load_additive(scene_file, scene_asset_guid)
    if s == nil {
        // The old scene is already gone; the slot stays empty.
        _sm_trim_count(scene_manager)
        return nil
    }
    s.session_id = session_id // the same scene to everything that outlives the reload

    // _scene_load_additive takes the first free slot, which is a lower one if any
    // was free. Move it back so indices are stable across a restore.
    for i in 0 ..< scene_manager.count {
        if scene_manager.loaded[i] == s && i != slot {
            scene_manager.loaded[i] = nil
            scene_manager.loaded[slot] = s
            if scene_manager.active_scene == Scene_ID(i) {
                scene_manager.active_scene = Scene_ID(slot)
            }
            break
        }
    }
    if int(slot) >= scene_manager.count do scene_manager.count = int(slot) + 1
    _sm_trim_count(scene_manager)
    if was_active do scene_manager.active_scene = Scene_ID(slot)
    return s
}

// A variant's root NS: transform_parent == 0, not pulled in from an inner
// prefab (expand_parent == {}). Returns the first such record in `s`, or nil.
_scene_find_root_variant_ns :: proc(s: ^Scene) -> ^NestedScene {
    if s == nil do return nil
    for &ns in s.nested_scenes {
        if ns.transform_parent == 0 && ns.expand_parent == {} {
            return &ns
        }
    }
    return nil
}

// Materializes a top-level variant: the base prefab becomes this scene's root.
// Bakes the base with the variant's own overrides, loads it so the base root is
// the (native) scene root with nested-owned descendants, rebinds the root NS to
// be hosted by the base root (so its overrides are the editable set, exactly
// like a normal nested scene), and grafts the variant's additions under it.
// Returns the base root handle (the new scene root), or {} on failure.
_variant_materialize_root :: proc(s: ^Scene, root_ns: ^NestedScene, file_root_lid: Local_ID) -> Transform_Handle {
    w := ctx_world()
    guid := root_ns.source_prefab
    if guid == (Asset_GUID{}) do return {}

    // Resolve the base (recursively flattening if the base is itself a variant),
    // then bake THIS variant's own overrides onto it. The base content becomes
    // the baked baseline; the root NS's overrides stay live (editable).
    base_bytes, base_owned := _prefab_resolved_bytes(guid)
    if base_bytes == nil do return {}
    defer if base_owned do delete(base_bytes)

    field_baked := nested_scene_apply_overrides(base_bytes, root_ns.overrides[:], guid)
    field_owned := raw_data(field_baked) != raw_data(base_bytes)
    defer if field_owned do delete(field_baked)

    // The variant's structural records bake in like its field overrides, so
    // top-level open matches what the flatten produces for nested use.
    baked := nested_scene_apply_component_edits(
        field_baked, root_ns.removed_components[:], root_ns.added_components[:], guid,
        root_ns.removed_objects[:], root_ns.added_objects[:])
    baked_owned := raw_data(baked) != raw_data(field_baked)
    defer if baked_owned do delete(baked)

    base_sf: SceneFile
    if scene_file_unmarshal(baked, &base_sf) != nil do return {}
    defer scene_file_destroy(&base_sf)

    base_root_lid := base_sf.root
    // Capture the NS by local_id: _scene_load_as_child appends to s.nested_scenes
    // and may reallocate it, dangling the `root_ns` pointer. Re-fetch after and
    // use `rns` for all post-append access (root_ns is a param, can't reassign).
    root_ns_lid := root_ns.local_id
    nested_before := len(s.nested_scenes)
    base_root_tH := _scene_load_as_child(&base_sf, {}, s, guid, true)
    if base_root_tH == {} do return {}
    rns, rns_ok := scene_nested_scene_by_local_id(s, root_ns_lid)
    if !rns_ok do return {}
    rns.source_root_id = base_root_lid

    // Base content is the baked baseline: mark descendants nested-owned (NOT the
    // base root transform itself — it is this scene's native root). The base
    // root belongs to THIS scene now, so retag its scope guid to the variant's
    // (otherwise the hierarchy/host checks reject it as foreign content). Its
    // inherited COMPONENTS are baseline (`nested_owned = true`), while components
    // and objects added by this variant stay host-authored (`nested_owned = false`)
    // so subsequent saves re-capture them cleanly.
    added_objs_live := make(map[Local_ID]bool, 0, context.temp_allocator)
    for ao in rns.added_objects {
        if ao.parent.guid == guid do added_objs_live[ao.local_id] = true
    }
    added_comps_live := make(map[Local_ID]bool, 0, context.temp_allocator)
    for ac in rns.added_components {
        if ac.owner.guid == guid do added_comps_live[ac.local_id] = true
    }
    br := pool_get(&w.transforms, Handle(base_root_tH))
    if br != nil {
        br.scene_asset_guid = s.asset_guid
        for &c in br.components {
            raw := world_pool_get(w, c.handle)
            if raw != nil {
                base := cast(^CompData)raw
                base.nested_owned = !(base.local_id in added_comps_live)
            }
        }
        for child in br.children do _mark_subtree_nested_owned(Transform_Handle(child.handle), &added_objs_live, &added_comps_live)
    }
    // Inner NSs the base pulled in are anchored to the base subtree.
    for i in nested_before..<len(s.nested_scenes) {
        if s.nested_scenes[i].expand_parent == {} {
            s.nested_scenes[i].expand_parent = base_root_tH
        }
    }

    // The root NS is now hosted by the base root (ordinary hosted NS). Save
    // writes transform_parent back to 0 (nested_scene_is_root_variant).
    br = pool_get(&w.transforms, Handle(base_root_tH))
    if br != nil {
        rns.transform_parent = br.local_id
        nested_scene_attach_host_breadcrumb(s, rns, br.local_id)
    }

    // Graft the variant's own additions (loaded rootless because their parent
    // lid lives in the base prefab, which the variant file omits) under their
    // matching base transform (root OR any non-root base descendant). Collect
    // first, then graft in local_id order so sibling order stays deterministic.
    if br != nil {
        added: [dynamic]Transform_Handle
        defer delete(added)
        it := pool_iterator(&w.transforms)
        for at, h in pool_next(&it) {
            if at.scene != s || at.nested_owned do continue
            h := h
            h.type_key = .Transform
            atH := Transform_Handle(h)
            if atH == base_root_tH do continue
            if pool_valid(&w.transforms, at.parent.handle) do continue
            if at.parent.pptr.local_id == 0 do continue
            append(&added, atH)
        }
        slice.sort_by(added[:], proc(a, b: Transform_Handle) -> bool {
            w := ctx_world()
            ta := pool_get(&w.transforms, Handle(a))
            tb := pool_get(&w.transforms, Handle(b))
            if ta == nil || tb == nil do return false
            return ta.local_id < tb.local_id
        })
        for atH in added {
            at := pool_get(&w.transforms, Handle(atH))
            if at == nil do continue
            // If `at.local_id` already exists in the materialized base (e.g. an Applied
            // Added_Object now baked into Base), drop the stale rootless duplicate instead
            // of grafting a colliding Local_ID.
            if _find_lid_in_subtree(base_root_tH, at.local_id) != {} {
                transform_destroy(atH)
                continue
            }
            target_parent_tH := base_root_tH
            if at.parent.pptr.local_id != base_root_lid {
                ph := _find_lid_in_subtree(base_root_tH, at.parent.pptr.local_id)
                if ph == {} || ph.type_key != .Transform do continue
                target_parent_tH = Transform_Handle(ph)
            }
            at.parent = make_transform_ref(target_parent_tH)
            pt := pool_get(&w.transforms, Handle(target_parent_tH))
            if pt != nil do append(&pt.children, Ref{ pptr = PPtr{local_id = at.local_id}, handle = Handle(atH) })
        }
    }
    return base_root_tH
}

// Re-materializes an open top-level Prefab Variant scene `s` in-place after its
// Base Prefab (or any ancestor / inner nested prefab) was saved, preserving:
// - `s`'s `^Scene` pointer, `path`, `asset_guid`, and `dirty` flag,
// - existing variant overrides & structural edits on the root NS (WITHOUT re-diffing
//   old live base values against the newly updated Base, which would invent fake reverse overrides!),
// - all live variant-added children (under root OR any non-root base descendant),
// - the uncomposed base `Local_ID` namespace (never poisoning lids with `INSTANCE_LID_BIT`).
@(private = "package")
_variant_rematerialize_in_place :: proc(s: ^Scene) -> bool {
    if s == nil do return false
    w := ctx_world()
    if w == nil do return false

    root_tH := Transform_Handle(s.root.handle)
    if root_tH == {} || !pool_valid(&w.transforms, Handle(root_tH)) do return false

    var_ns: ^NestedScene = nil
    for &ns in s.nested_scenes {
        if nested_scene_is_root_variant(s, &ns) {
            var_ns = &ns
            break
        }
    }
    if var_ns == nil do return false

    // Refresh any live unsaved Added_Components (and edits to them) BEFORE tearing down
    // the scene root so unsaved edits survive Base Prefab save propagation!
    nested_scene_sync_live_additions(s, var_ns)

    // Build an in-memory variant delta `SceneFile` containing:
    //  1) The root variant NestedScene record (with `transform_parent = 0` and its existing overrides/structural records),
    //  2) Any non-root native NestedScenes (e.g. a prefab attached under a variant-added child) + their breadcrumbs,
    //  3) All live `!nested_owned` variant-added subtrees anchored to their base parent lids.
    sf: SceneFile
    defer scene_file_destroy(&sf)
    sf.root = var_ns.source_root_id
    if sf.root == 0 {
        if rt := pool_get(&w.transforms, Handle(root_tH)); rt != nil {
            sf.root = rt.local_id
        }
    }
    _collect_variant_added_subtree(w, root_tH, &sf, root_tH, sf.root)

    ns_copy := NestedScene{
        local_id         = var_ns.local_id,
        source_prefab    = var_ns.source_prefab,
        transform_parent = 0,
        source_root_id   = sf.root,
    }
    for ov in var_ns.overrides {
        val_copy := make([]byte, len(ov.value))
        copy(val_copy, ov.value)
        append(&ns_copy.overrides, Override{
            target        = ov.target,
            property_path = strings.clone(ov.property_path),
            value         = val_copy,
        })
    }
    for rc in var_ns.removed_components {
        append(&ns_copy.removed_components, rc)
    }
    for ac in var_ns.added_components {
        dc := make([]byte, len(ac.data))
        copy(dc, ac.data)
        append(&ns_copy.added_components, Added_Component{
            owner     = ac.owner,
            local_id  = ac.local_id,
            type_guid = strings.clone(ac.type_guid),
            data      = dc,
        })
    }
    for ro in var_ns.removed_objects {
        append(&ns_copy.removed_objects, ro)
    }
    for ao in var_ns.added_objects {
        dc := make([]byte, len(ao.data))
        copy(dc, ao.data)
        append(&ns_copy.added_objects, Added_Object{
            parent   = ao.parent,
            local_id = ao.local_id,
            data     = dc,
        })
    }
    append(&sf.nested_scenes, ns_copy)
    non_root_native_lids := make(map[Local_ID]bool, 0, context.temp_allocator)
    for &ns in s.nested_scenes {
        if ns.expand_parent != {} || nested_scene_is_root_variant(s, &ns) do continue
        if nested_scene_resolve_host_handle(s, &ns) == {} do continue
        nested_scene_sync_live_additions(s, &ns)
        append(&sf.nested_scenes, _clone_nested_scene_owned(&ns, context.allocator))
        non_root_native_lids[ns.local_id] = true
    }
    for _, bc in s.breadcrumb_data {
        if bc.scene_instance == var_ns.local_id do continue
        if non_root_native_lids[bc.scene_instance] {
            append(&sf.breadcrumbs, bc)
        } else if _, has_owner := scene_nested_scene_by_local_id(s, bc.scene_instance); !has_owner {
            append(&sf.breadcrumbs, bc)
        }
    }

    // Tear down old live transforms and scene bookkeeping in-place (preserving `s.path`, `s.asset_guid`, `s.dirty`).
    if s.root.handle != {} && pool_valid(&w.transforms, s.root.handle) {
        transform_destroy(Transform_Handle(s.root.handle))
    }
    strays := make([dynamic]Handle, context.temp_allocator)
    it := pool_iterator(&w.transforms)
    for t, h in pool_next(&it) {
        if t.scene != s do continue
        hh := h
        hh.type_key = .Transform
        append(&strays, hh)
    }
    for h in strays {
        if pool_valid(&w.transforms, h) do transform_destroy(Transform_Handle(h))
    }
    s.root = {}
    for &ns in s.nested_scenes {
        nested_scene_free_owned(&ns)
        delete(ns.source_of_inst)
    }
    clear(&s.nested_scenes)
    for &uc in s.unknown_components {
        delete(uc.tlv)
    }
    clear(&s.unknown_components)
    node_clear_locks_for_scene(s)
    cleanup_Bimap(&s.local_ids)
    s.local_ids = {}
    clear(&s.breadcrumb_data)

    new_root_tH := _scene_load_as_child(&sf, {}, s)
    is_variant_root := false
    if new_root_tH == {} {
        if root_ns := _scene_find_root_variant_ns(s); root_ns != nil {
            new_root_tH = _variant_materialize_root(s, root_ns, sf.root)
            is_variant_root = new_root_tH != {}
        }
    }
    if new_root_tH != {} {
        scene_set_root(s, new_root_tH)
        if is_variant_root {
            if rt := pool_get(&w.transforms, Handle(new_root_tH)); rt != nil {
                children := make([]Ref, len(rt.children), context.temp_allocator)
                copy(children, rt.children[:])
                for child in children do _scene_resolve_nested_in_subtree(Transform_Handle(child.handle))
            }
            for &ns in s.nested_scenes {
                if nested_scene_is_root_variant(s, &ns) {
                    nested_scene_apply_deep_overrides_live(new_root_tH, &ns)
                    break
                }
            }
        } else {
            _scene_resolve_nested_in_subtree(new_root_tH)
        }
        _scene_resolve_breadcrumb_targets(s)
        return true
    }
    scene_ensure_root(s)
    return false
}

_scene_load_additive :: proc(scene_file: ^SceneFile, scene_asset_guid: Asset_GUID = {}) -> ^Scene {
    scene_manager := ctx_scene_manager()
    if scene_manager == nil do return nil
    s := scene_new()
    s.asset_guid = scene_asset_guid

    root_tH := _scene_load_as_child(scene_file, {}, s)

    // A variant's root is a NestedScene with transform_parent == 0 — the file
    // names the base root lid as sf.root but contains no such transform, so
    // _scene_load_as_child returns {}. Materialize the variant: the BASE root
    // becomes this scene's (native) root, the base's descendants are nested-
    // owned baked baseline, the variant's own overrides stay live on the root
    // NS (the editable set), and the variant's additions graft under the base.
    is_variant_root := false
    if root_tH == {} {
        if root_ns := _scene_find_root_variant_ns(s); root_ns != nil {
            root_tH = _variant_materialize_root(s, root_ns, scene_file.root)
            is_variant_root = root_tH != {}
        }
    }

    if root_tH != {} {
        scene_set_root(s, root_tH)
    } else {
        scene_ensure_root(s)
    }

    slot := sm_find_free_slot()
    if slot < 0 {
        fmt.printf("[SceneManager] No free scene slots\n")
        scene_destroy(s)
        return nil
    }

    scene_manager.loaded[slot] = s
    if int(slot) >= scene_manager.count {
        scene_manager.count = int(slot) + 1
    }

    if scene_manager.active_scene < 0 {
        scene_manager.active_scene = slot
    }

    if root_tH != {} {
        if is_variant_root {
            // The variant root NS is already materialized by
            // _variant_materialize_root; resolving the root again would
            // double-resolve. Resolve only its children (deeper nesting +
            // additions that themselves nest).
            rt := pool_get(&ctx_world().transforms, Handle(root_tH))
            if rt != nil {
                children := make([]Ref, len(rt.children), context.temp_allocator)
                copy(children, rt.children[:])
                for child in children do _scene_resolve_nested_in_subtree(Transform_Handle(child.handle))
            }
            // The root NS's SHALLOW overrides were baked at materialize time, but
            // its DEEP overrides (targeting content inside the base's own nested
            // prefabs) must be patched onto the now-resolved live tree — the same
            // post-resolve pass nested_scene_resolve runs for ordinary hosts.
            // Post-materialize the root NS has transform_parent == base root lid
            // (not 0), so find it via nested_scene_is_root_variant, not the
            // pre-materialize _scene_find_root_variant_ns.
            for &ns in s.nested_scenes {
                if nested_scene_is_root_variant(s, &ns) {
                    nested_scene_apply_deep_overrides_live(root_tH, &ns)
                    break
                }
            }
        } else {
            _scene_resolve_nested_in_subtree(root_tH)
        }
        _scene_resolve_breadcrumb_targets(s)
    }
    return s
}

// After nested resolve materializes inner subtrees, walk every Breadcrumb that
// represents a cross-scene reference (scene_source.guid is non-empty — host
// pegs have empty guid) and migrate its bimap entry from the synthetic
// placeholder to the real runtime Handle of its target. Then sweep every pooled
// component and rebind refs that are still UNBOUND (zero, dead, or synthetic
// placeholder handles) — those are by definition breadcrumb-mediated, whichever
// component owns them and at whatever nesting depth. Refs already holding live
// handles were bound in their own file's namespace at load time and are left
// alone (rebinding them via the host bimap would mis-bind same-numbered lids
// across namespaces).
@(private)
_scene_resolve_breadcrumb_targets :: proc(s: ^Scene) {
    if s == nil do return
    for lid, bc in s.breadcrumb_data {
        if asset_guid_is_empty(bc.scene_source.guid) do continue
        real := nested_resolve_breadcrumb_to_handle(s, bc)
        if real == {} do continue
        bimap_remove_by_key(&s.local_ids, lid)
        bimap_insert(&s.local_ids, lid, real)
    }

    scene_rebind_unbound_refs(s)
}

// Sweeps every pooled component in `s` and rebinds refs that are UNBOUND
// (zero, dead, or synthetic placeholder handles) via the scene's live lid
// index. Refs already holding live handles are left alone. Load runs this
// after nested resolve, and undo runs it after restoring deleted content —
// components OUTSIDE the restored subtree still hold dead handles to it, and
// only a scene-wide pass can reach them.
scene_rebind_unbound_refs :: proc(s: ^Scene) {
    if s == nil do return
    w := ctx_world()
    it := pool_iterator(&w.transforms)
    for t, _ in pool_next(&it) {
        if t.scene != s do continue
        for c in t.components {
            if c.handle.type_key == INVALID_TYPE_KEY do continue
            raw := world_pool_get(w, c.handle)
            if raw == nil do continue
            tid := get_typeid_by_type_key(c.handle.type_key)
            if tid == nil do continue
            _resolve_refs_in_value(raw, type_info_of(tid), s, nil, only_unbound = true)
        }
    }
}

sm_shutdown :: proc() {
    scene_manager := ctx_scene_manager()
    if scene_manager != nil {
        for i in 0..<scene_manager.count {
            if scene_manager.loaded[i] != nil {
                scene_destroy(scene_manager.loaded[i])
                scene_manager.loaded[i] = nil
            }
        }
        scene_manager.count = 0
        scene_manager.active_scene = -1
    }
    navmesh_clear_active()
}

scene_lib_shutdown :: proc() {
	context.allocator = runtime.default_allocator()
	for _, data in scene_lib {
		delete(data)
	}
	delete(scene_lib)
	scene_lib = make(map[Asset_GUID][]byte)

	for _, data in scene_lib_unpacked_cache {
		delete(data)
	}
	delete(scene_lib_unpacked_cache)
	scene_lib_unpacked_cache = make(map[Asset_GUID][]byte)
}

// Drops the cached unpacked snapshot for `guid`. Call when the prefab source
// changes (e.g., user saves an edit to the .scene file) so the next runtime
// instantiate picks up the new content. Editor-side instantiation uses
// scene_instantiate_guid_nested, which doesn't touch this cache.
scene_lib_unpacked_invalidate :: proc(guid: Asset_GUID) {
	// Any outer prefab or variant transitively referencing `guid` holds a baked
	// unpacked snapshot containing `guid`'s old content; clear the cache so
	// transitive dependents never serve stale bytes.
	_ = guid
	context.allocator = runtime.default_allocator()
	for _, data in scene_lib_unpacked_cache {
		delete(data)
	}
	clear(&scene_lib_unpacked_cache)
}

scene_lib_register :: proc(guid: Asset_GUID) -> bool {
	if _, ok := scene_lib[guid]; ok {
		return true
	}
	// scene_lib is PROCESS-GLOBAL: its bytes must never borrow the caller's
	// allocator (a test's scoped tracking allocator tears down while the cache
	// entry lives on — later reads walk freed memory).
	context.allocator = runtime.default_allocator()
	path, ok := asset_db_get_path(uuid.Identifier(guid))
	if !ok do return false
	data, err := vfs_read_entire_file(path, context.allocator)
	if err != nil do return false
	scene_lib[guid] = data
	return true
}

// Runtime spawn: instantiates a prefab as a flat (unpacked) transform tree
// under `parent`. The first call for a given GUID does the full nested
// resolve + unpack and snapshots the result into scene_lib_unpacked_cache;
// every subsequent call just scene_paste_subtree's the cached bytes — no
// resolve, no override application, no NS bookkeeping at runtime.
scene_instantiate_guid :: proc(guid: Asset_GUID, parent: Transform_Handle) -> Transform_Handle {
    if parent == {} do return {}

    if cached, has := scene_lib_unpacked_cache[guid]; has {
        return scene_paste_subtree(cached, parent)
    }

    host_tH := scene_instantiate_guid_nested(guid, parent)
    if host_tH == {} do return {}
    nested_scene_unpack_subtree(host_tH)

    if bytes := scene_copy_subtree(host_tH); bytes != nil {
        // Process-global cache: the snapshot AND the map's own storage live
        // under the default allocator (see scene_lib_register); `bytes` came
        // from the caller's allocator and is freed there before the switch.
        owned := make([]byte, len(bytes), runtime.default_allocator())
        copy(owned, bytes)
        delete(bytes)
        context.allocator = runtime.default_allocator()
        scene_lib_unpacked_cache[guid] = owned
    }
    return host_tH
}

// Editor spawn: instantiates a prefab as a NestedScene reference under
// `parent`. Keeps NS metadata and `nested_owned` flags so the editor can show
// override badges, capture edits as overrides on save, etc.
scene_instantiate_guid_nested :: proc(guid: Asset_GUID, parent: Transform_Handle) -> Transform_Handle {
    if !scene_lib_register(guid) do return {}
    w := ctx_world()
    pt := pool_get(&w.transforms, Handle(parent))
    if pt == nil do return {}
    sc := pt.scene
    if sc == nil do return {}

    // Inheritance (variant base, transform_parent==0) and composition (nested
    // instance, transform_parent!=0) are separate concepts (Unity: Prefab Variant
    // vs Nested Prefab). This is the COMPOSITION entry point. Unity forbids the
    // cross-concept loop where composition closes an inheritance chain — e.g.
    // nesting bullet_Variant inside bullet when bullet_Variant's base IS bullet
    // (bullet would re-expand a variant of itself forever). Reject when either
    // side inherits from the other along the variant base chain. Plain instance
    // nesting (a second `c` under bullet) is fine and allowed, as in Unity.
    if sc.asset_guid != (Asset_GUID{}) && guid != sc.asset_guid {
        if _prefab_inherits_from(guid, sc.asset_guid) || _prefab_inherits_from(sc.asset_guid, guid) {
            fmt.printf("[NestedScene] refusing to nest %v into scene %v — would close an inheritance cycle (Unity forbids nesting a variant of an ancestor)\n", guid, sc.asset_guid)
            return {}
        }
    }

    name := ""
    if path, ok := asset_db_get_path(uuid.Identifier(guid)); ok {
        name = filepath.stem(path)
    }

    host_tH := transform_new(name, parent)
    if host_tH == {} do return {}

    // Seed host's local scale/rotation from the prefab's root transform.
    // After resolve, the prefab's root transform is destroyed and its content
    // absorbed into the host; without this, the host keeps transform_new's
    // identity defaults and a scaled/rotated prefab (e.g., bullet's [0.1] root
    // scale) renders at the wrong size. Position is left at 0 so callers can
    // place the instance in the world.
    if root_scale, root_rot, ok := _prefab_raw_root_scale_rotation(guid); ok {
        if ht := pool_get(&w.transforms, Handle(host_tH)); ht != nil {
            ht.scale = root_scale
            ht.rotation = root_rot
        }
    }

    pt = pool_get(&w.transforms, Handle(parent))
    sibling_idx := len(pt.children) - 1
    if nested_scene_add(sc, guid, host_tH, sibling_idx) == nil {
        transform_destroy(host_tH)
        return {}
    }
    nested_scene_resolve(host_tH)
    return host_tH
}

// True if prefab `guid` IS `needle` or, transitively, INHERITS from `needle`
// (its variant base chain — the transform_parent==0 NS — leads back to needle).
// Used to reject nesting cycles: nesting a variant of X inside X re-expands X
// forever. Instance-nesting (nesting the same prefab as a sibling) is NOT a
// cycle and is allowed — only inheritance is followed here, not every nested
// instance. Bounded by a depth guard against already-corrupt data.
@(private)
_prefab_inherits_from :: proc(guid: Asset_GUID, needle: Asset_GUID, depth := 0) -> bool {
    if guid == needle do return true
    if depth > 32 do return false
    if !scene_lib_register(guid) do return false
    raw, has := scene_lib[guid]
    if !has do return false

    sf: SceneFile
    cpy := make([]byte, len(raw), context.temp_allocator)
    copy(cpy, raw)
    if scene_file_unmarshal(cpy, &sf) != nil do return false
    defer scene_file_destroy(&sf)

    // Follow ONLY the variant base (the root NS with transform_parent == 0).
    for &ns in sf.nested_scenes {
        if ns.transform_parent != 0 do continue
        if ns.source_prefab == (Asset_GUID{}) do continue
        return _prefab_inherits_from(ns.source_prefab, needle, depth + 1)
    }
    return false
}

@(private)
_prefab_raw_root_scale_rotation :: proc(guid: Asset_GUID) -> (scale: [3]f32, rotation: [4]f32, ok: bool) {
    raw, owned := _prefab_resolved_bytes(guid)
    if raw == nil do return {1, 1, 1}, QUAT_IDENTITY, false
    defer if owned do delete(raw)
    sf: SceneFile
    if err := scene_file_unmarshal(raw, &sf); err != nil do return {1, 1, 1}, QUAT_IDENTITY, false
    defer scene_file_destroy(&sf)
    for &t in sf.transforms {
        if t.local_id == sf.root {
            r := t.rotation
            if r == {0, 0, 0, 0} do r = QUAT_IDENTITY
            return t.scale, r, true
        }
    }
    return {1, 1, 1}, QUAT_IDENTITY, false
}
