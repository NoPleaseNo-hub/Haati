package engine

// SceneFile definition and scene-load / local-ID-remap / destroy operations.
// Previously emitted as static strings into `scene_generated.odin`; moved here
// verbatim as normal hand-written code.

import "core:slice"
import "core:strings"

@(typ_guid={guid = "0d489fce-9c04-4e4d-be12-f3f590d60cea"})
SceneFile :: struct {
	schema_version: int,
	root:           Local_ID,
	transforms:     [dynamic]Transform,
	nested_scenes:  [dynamic]NestedScene,
	breadcrumbs:    [dynamic]Breadcrumb,
	components:     [dynamic]Scene_TLV, // self-delimiting binary TLV records, every component type
}

_scene_load_as_child :: proc(
	sf: ^SceneFile,
	parent: Transform_Handle = {},
	s: ^Scene = nil,
	transform_scope_guid: Asset_GUID = {},
	skip_scene_local_id_registration := false,
) -> Transform_Handle {
	w := ctx_world()

	id_to_transform_handle := make(map[Local_ID]Handle, context.temp_allocator)

	if s != nil {
		scene_file_remap_merge_metadata(sf, s)
		for &ns_data in sf.nested_scenes {
			ns_copy := ns_data
			ns_copy.overrides = make([dynamic]Override, len(ns_data.overrides))
			for i in 0 ..< len(ns_data.overrides) {
				src := &ns_data.overrides[i]
				ns_copy.overrides[i] = Override{
					target        = src.target,
					property_path = strings.clone(src.property_path),
					value         = tlv_clone(src.value),
				}
			}
			ns_copy.removed_components = make([dynamic]Removed_Component, len(ns_data.removed_components))
			for i in 0 ..< len(ns_data.removed_components) {
				ns_copy.removed_components[i] = ns_data.removed_components[i]
			}
			ns_copy.added_components = make([dynamic]Added_Component, len(ns_data.added_components))
			for i in 0 ..< len(ns_data.added_components) {
				src := &ns_data.added_components[i]
				ns_copy.added_components[i] = Added_Component{
					owner     = src.owner,
					local_id  = src.local_id,
					type_guid = strings.clone(src.type_guid),
					data      = slice.clone(src.data),
				}
			}
			ns_copy.removed_objects = make([dynamic]Removed_Object, len(ns_data.removed_objects))
			for i in 0 ..< len(ns_data.removed_objects) {
				ns_copy.removed_objects[i] = ns_data.removed_objects[i]
			}
			ns_copy.added_objects = make([dynamic]Added_Object, len(ns_data.added_objects))
			for i in 0 ..< len(ns_data.added_objects) {
				src := &ns_data.added_objects[i]
				ns_copy.added_objects[i] = Added_Object{
					parent   = src.parent,
					local_id = src.local_id,
					data     = slice.clone(src.data),
				}
			}
			append(&s.nested_scenes, ns_copy)
		}
	}

	// Own-file loads stash unknown records on the scene; nested-prefab
	// materializations (scoped guid) never do — their file owns them.
	id_to_ext_handle := _scene_load_ext_components(sf, asset_guid_is_empty(transform_scope_guid) ? s : nil)

	for &t_data in sf.transforms {
		handle, t := pool_create(&w.transforms)
		handle.type_key = .Transform
		t^ = t_data
		t.scene = s
		if !asset_guid_is_empty(transform_scope_guid) {
			t.scene_asset_guid = transform_scope_guid
		} else if s != nil && !asset_guid_is_empty(s.asset_guid) {
			t.scene_asset_guid = s.asset_guid
		} else {
			t.scene_asset_guid = {}
		}
		if t.rotation == {0, 0, 0, 0} do t.rotation = QUAT_IDENTITY
		t_data.name = ""
		t_data.children = {}
		t_data.components = {}
		id_to_transform_handle[t_data.local_id] = handle
	}

	for _, handle in id_to_transform_handle {
		t := pool_get(&w.transforms, handle)
		if t == nil do continue

		if h, ok := resolve_handle(t.parent.pptr.local_id, id_to_transform_handle); ok {
			t.parent.handle = h
		}

		for &child in t.children {
			if h, ok := resolve_handle(child.pptr.local_id, id_to_transform_handle); ok {
				child.handle = h
			}
		}

		for &c in t.components {
			if h, ok := resolve_handle(c.local_id, id_to_ext_handle); ok {
				c.handle = h
				_ext_set_owner(w, h, Transform_Handle(handle))
			} else {
				// An unknown component (stashed, its package missing): no
				// instance. A zero handle would read as TypeKey 0.
				c.handle = Handle{type_key = INVALID_TYPE_KEY}
			}
		}
	}

	if s != nil {
		if !skip_scene_local_id_registration {
			for lid, h in id_to_transform_handle {
				// First-registered entry wins (inner-prefab namespace protection),
				// but a DEAD transform entry is a leftover of a destroyed object
				// (destroy never unregisters) — repair it so restored content
				// resolves again. Synthetic breadcrumb entries are never touched.
				if prev, exists := bimap_get(&s.local_ids, lid); !exists || (prev.type_key == .Transform && !pool_valid(&w.transforms, prev)) {
					bimap_insert(&s.local_ids, lid, h)
				}
			}
			for lid, h in id_to_ext_handle {
				bimap_insert(&s.local_ids, lid, h)
			}
		}
		for bc in sf.breadcrumbs {
			scene_breadcrumb_put(s, bc)
		}
		_file_lookup := make(map[Local_ID]Handle, context.temp_allocator)
		for lid, h in id_to_transform_handle do _file_lookup[lid] = h
		for lid, h in id_to_ext_handle do _file_lookup[lid] = h
		for _, h in id_to_ext_handle {
			_ext_resolve_refs(w, h, s, &_file_lookup)
		}
	}

	root_handle: Handle
	if sf.root != 0 {
		if h, ok := id_to_transform_handle[sf.root]; ok {
			root_handle = h
		}
	}

	if parent != {} && pool_valid(&w.transforms, Handle(parent)) && root_handle != {} {
		root_t := pool_get(&w.transforms, root_handle)
		if root_t != nil {
			root_t.parent = make_transform_ref(parent)
			p := pool_get(&w.transforms, Handle(parent))
			if p != nil {
				append(&p.children, Ref{pptr = PPtr{local_id = root_t.local_id}, handle = root_handle})
			}
		}
	}

	if s != nil {
		nested_scene_ensure_host_pegs(s)
	}

	return Transform_Handle(root_handle)
}

@(private = "file")
_Remap_AO_Temp :: struct {
	ao:         ^Added_Object,
	frag:       SceneFile,
	ext_temps:  [dynamic]_Ext_Remap_Temp,
	nested_aos: [dynamic]_Remap_AO_Temp,
}

@(private = "file")
_remap_ns_additions_begin :: proc(
	sf:    ^SceneFile,
	s:     ^Scene,
	remap: ^map[Local_ID]Local_ID,
	depth: int,
) -> [dynamic]_Remap_AO_Temp {
	out := make([dynamic]_Remap_AO_Temp, 0, 4, context.temp_allocator)
	if depth > 16 do return out
	for &ns in sf.nested_scenes {
		for &ac in ns.added_components {
			if ac.local_id != 0 {
				if existing, ok := remap[ac.local_id]; ok {
					ac.local_id = existing
				} else {
					nid := scene_new_lid(s)
					remap[ac.local_id] = nid
					ac.local_id = nid
				}
			}
		}
		for &ao in ns.added_objects {
			frag: SceneFile
			if len(ao.data) > 0 && scene_file_unmarshal(ao.data, &frag) == nil {
				for &t in frag.transforms {
					if existing, ok := remap[t.local_id]; ok {
						t.local_id = existing
					} else {
						nid := scene_new_lid(s)
						remap[t.local_id] = nid
						t.local_id = nid
					}
				}
				ext_temps := _scene_file_remap_ext_begin(&frag, s, remap, nil, nil)
				for &sub_ns in frag.nested_scenes {
					nid := scene_new_lid(s)
					remap[sub_ns.local_id] = nid
					sub_ns.local_id = nid
					sub_ns.local_id_in_parent = nid
				}
				for &bc in frag.breadcrumbs {
					nid := scene_new_lid(s)
					remap[bc.local_id] = nid
					bc.local_id = nid
				}
				nested_aos := _remap_ns_additions_begin(&frag, s, remap, depth + 1)
				if nid, ok := remap[ao.local_id]; ok {
					ao.local_id = nid
				} else if ao.local_id != 0 {
					nid := scene_new_lid(s)
					remap[ao.local_id] = nid
					ao.local_id = nid
				}
				append(&out, _Remap_AO_Temp{
					ao         = &ao,
					frag       = frag,
					ext_temps  = ext_temps,
					nested_aos = nested_aos,
				})
			} else if ao.local_id != 0 {
				if existing, ok := remap[ao.local_id]; ok {
					ao.local_id = existing
				} else {
					nid := scene_new_lid(s)
					remap[ao.local_id] = nid
					ao.local_id = nid
				}
			}
		}
	}
	return out
}

@(private = "file")
_remap_ns_additions_finish :: proc(
	sf:       ^SceneFile,
	ao_temps: ^[dynamic]_Remap_AO_Temp,
	remap:    ^map[Local_ID]Local_ID,
) {
	for &ns in sf.nested_scenes {
		for &ac in ns.added_components {
			if len(ac.data) == 0 do continue
			if remapped, rok := tlv_remap_lids(ac.data, remap, context.allocator); rok {
				delete(ac.data)
				ac.data = remapped
			}
			if ac.local_id != 0 {
				_, has_top := tlv_obj_get_field(ac.data, "local_id")
				lid_path := has_top ? "local_id" : "base.local_id"
				if patched, pok := tlv_obj_set_path(ac.data, lid_path, tlv_make_int(i64(ac.local_id), context.temp_allocator), context.allocator); pok {
					delete(ac.data)
					ac.data = patched
				}
			}
		}
	}
	for &aot in ao_temps^ {
		_remap_ns_additions_finish(&aot.frag, &aot.nested_aos, remap)
		for &t in aot.frag.transforms {
			if t.parent.pptr.local_id != 0 {
				if nid, ok := remap[t.parent.pptr.local_id]; ok do t.parent.pptr.local_id = nid
			}
			for &child in t.children {
				if nid, ok := remap[child.pptr.local_id]; ok do child.pptr.local_id = nid
			}
			for &c in t.components {
				if nid, ok := remap[c.local_id]; ok do c.local_id = nid
			}
		}
		for &sub_ns in aot.frag.nested_scenes {
			if nid, ok := remap[sub_ns.transform_parent]; ok do sub_ns.transform_parent = nid
			if sub_ns.host_breadcrumb_id != 0 {
				if nid, ok := remap[sub_ns.host_breadcrumb_id]; ok do sub_ns.host_breadcrumb_id = nid
			}
		}
		for &bc in aot.frag.breadcrumbs {
			if nid, ok := remap[bc.scene_instance]; ok do bc.scene_instance = nid
			if asset_guid_is_empty(bc.scene_source.guid) {
				if nid, ok := remap[bc.scene_source.local_id]; ok do bc.scene_source.local_id = nid
			}
		}
		if nid, ok := remap[aot.frag.root]; ok {
			aot.frag.root = nid
		}
		_scene_file_remap_ext_finish(aot.ext_temps, remap)
		if encoded, eok := scene_binary_encode(&aot.frag); eok {
			delete(aot.ao.data)
			aot.ao.data = encoded
		}
		scene_file_destroy(&aot.frag)
	}
}

_scene_file_remap_local_ids :: proc(
	sf: ^SceneFile,
	s: ^Scene,
	mapper: proc(user: rawptr, old: Local_ID) -> Local_ID = nil,
	user: rawptr = nil,
) {
	if s == nil do return
	remap := make(map[Local_ID]Local_ID)
	defer delete(remap)

	for &t in sf.transforms {
		new_id := _remap_new_id(s, mapper, user, t.local_id)
		remap[t.local_id] = new_id
		t.local_id = new_id
	}

	ext_temps := _scene_file_remap_ext_begin(sf, s, &remap, mapper, user)
	for &ns in sf.nested_scenes {
		new_id := _remap_new_id(s, mapper, user, ns.local_id)
		remap[ns.local_id] = new_id
		ns.local_id = new_id
		if mapper == nil {
			ns.local_id_in_parent = new_id
		}
	}
	for &bc in sf.breadcrumbs {
		old := bc.local_id
		new_id := _remap_new_id(s, mapper, user, old)
		remap[old] = new_id
		bc.local_id = new_id
	}
	// On Paste / Duplicate (`mapper == nil`), native prefab additions (`added_components` /
	// `added_objects`) keep uncomposed host-scene lids when resolved, so mint fresh host lids
	// into the shared `remap` table before fixing up cross-references (`transform_parent`,
	// breadcrumbs, component Refs) to guarantee zero LID collisions across duplicated instances!
	ao_temps: [dynamic]_Remap_AO_Temp
	if mapper == nil {
		ao_temps = _remap_ns_additions_begin(sf, s, &remap, 0)
	}

	for &t in sf.transforms {
		if t.parent.pptr.local_id != 0 {
			if new_id, ok := remap[t.parent.pptr.local_id]; ok {
				t.parent.pptr.local_id = new_id
			}
		}
		for &child in t.children {
			if new_id, ok := remap[child.pptr.local_id]; ok {
				child.pptr.local_id = new_id
			}
		}
		for &c in t.components {
			if new_id, ok := remap[c.local_id]; ok {
				c.local_id = new_id
			}
		}
	}

	for &ns in sf.nested_scenes {
		if new_id, ok := remap[ns.transform_parent]; ok {
			ns.transform_parent = new_id
		}
	}

	for &bc in sf.breadcrumbs {
		if new_id, ok := remap[bc.scene_instance]; ok {
			bc.scene_instance = new_id
		}
	}

	for &ns in sf.nested_scenes {
		if ns.host_breadcrumb_id != 0 {
			if nid, ok := remap[ns.host_breadcrumb_id]; ok {
				ns.host_breadcrumb_id = nid
			}
		}
	}
	for &bc in sf.breadcrumbs {
		if asset_guid_is_empty(bc.scene_source.guid) {
			if nid, ok := remap[bc.scene_source.local_id]; ok {
				bc.scene_source.local_id = nid
			}
		}
	}

	if new_root, ok := remap[sf.root]; ok {
		sf.root = new_root
	}

	_scene_file_remap_ext_finish(ext_temps, &remap)
	if mapper == nil {
		_remap_ns_additions_finish(sf, &ao_temps, &remap)
	}
}

scene_file_destroy :: proc(sf: ^SceneFile) {
	for &t in sf.transforms {
		delete(t.name)
		delete(t.children)
		delete(t.components)
	}
	delete(sf.transforms)
	for &ns in sf.nested_scenes {
		for &ov in ns.overrides {
			delete(ov.property_path)
			delete(ov.value)
		}
		delete(ns.overrides)
		delete(ns.removed_components)
		for &ac in ns.added_components {
			delete(ac.type_guid)
			delete(ac.data)
		}
		delete(ns.added_components)
		delete(ns.removed_objects)
		for &ao in ns.added_objects {
			delete(ao.data)
		}
		delete(ns.added_objects)
	}
	delete(sf.nested_scenes)
	delete(sf.breadcrumbs)
	_scene_file_destroy_ext(sf)
}

cleanup_SceneFile :: proc(sf: ^SceneFile) {
	scene_file_destroy(sf)
	sf^ = {}
}

scene_file_destroy_shallow :: proc(sf: ^SceneFile) {
	for &t in sf.transforms {
		delete(t.name)
		delete(t.children)
		delete(t.components)
	}
	delete(sf.transforms)
	delete(sf.nested_scenes)
	delete(sf.breadcrumbs)
	_scene_file_destroy_ext(sf)
}
