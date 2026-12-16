package mesh_editor

// Editor half of the engine's mesh components: the MeshFilter mesh/part
// picker and the model files' sub-asset provider (parts, then clips, in the
// project window). This is the ONE provider for model files: the registry
// keeps the last registration per extension, so a second provider for .glb
// silently replaces whichever ran first. Compiled into the editor binary only.

import "base:runtime"
import "core:encoding/uuid"
import "core:fmt"
import "core:path/filepath"
import "core:strings"
import "haati:engine"
import im "haati:external/odin-imgui"
import "haati:editor/inspector"
import "haati:editor/subassets"
import "haati:editor/undo"

_MODEL_EXTS := [?]string{".glb", ".gltf"}

_is_model_path :: proc(path: string) -> bool {
	ext := strings.to_lower(filepath.ext(path), context.temp_allocator)
	for e in _MODEL_EXTS do if ext == e do return true
	return false
}

@(phase={key=engine.Phase.EditorInit, order=1, mode=Editor})
mesh_editor_install :: proc() {
	inspector.add_component_wrapper(typeid_of(engine.MeshFilter), _mesh_filter_inspector)
	for ext in _MODEL_EXTS {
		subassets.register(ext, subassets.Provider{list = _model_sub_assets, open = _model_sub_open})
	}
}

_model_sub_open :: proc(path: string, guid: engine.Asset_GUID, id: engine.Local_ID) {
	_ = path
	if subassets.clip_open == nil do return
	for c in engine.mesh_clips(guid) {
		if c.id == id && !c.orphan && !engine.asset_guid_is_empty(c.guid) {
			subassets.clip_open(c.guid)
			return
		}
	}
}

// Parts first, then the clips baked from the model's animations
// (engine.Mesh_Clip). An orphan clip, gone from the model but still
// referenced, stays listed so its section can remap it.
_model_sub_assets :: proc(path: string, allocator: runtime.Allocator) -> []subassets.Sub_Asset {
	guid, ok := engine.asset_db_get_guid(path)
	if !ok do return nil
	parts := engine.mesh_parts(engine.Asset_GUID(guid))
	clips := engine.mesh_clips(engine.Asset_GUID(guid))
	if len(parts) + len(clips) == 0 do return nil
	out := make([dynamic]subassets.Sub_Asset, 0, len(parts) + len(clips), allocator)
	for p in parts do append(&out, subassets.Sub_Asset{id = p.id, name = p.name})
	for c in clips {
		name := c.orphan ? fmt.aprintf("%s (missing)", c.name, allocator = allocator) : c.name
		append(&out, subassets.Sub_Asset{id = c.id, name = name})
	}
	return out[:]
}

_mesh_display :: proc(ref: engine.PPtr) -> string {
	if engine.asset_guid_is_empty(ref.guid) do return "None"
	path, pok := engine.asset_db_get_path(uuid.Identifier(ref.guid))
	if !pok do return fmt.tprintf("%v", ref.guid)
	base := filepath.stem(filepath.base(path))
	if ref.local_id == 0 do return base
	for p in engine.mesh_parts(ref.guid) {
		if p.id == ref.local_id do return fmt.tprintf("%s/%s", base, p.name)
	}
	return fmt.tprintf("%s/(missing)", base)
}

// Default fields, then the Mesh object row — the sprites picker's shape: a
// flat list of every model and its parts. Dropping a model file assigns the
// whole model, dropping a part row (project window) the exact part.
_mesh_filter_inspector :: proc(ctx: ^inspector.Component_Ctx) {
	inspector.draw(ctx)
	mf := cast(^engine.MeshFilter)ctx.ptr

	has_value := !engine.asset_guid_is_empty(mf.mesh.guid)
	display := _mesh_display(mf.mesh)

	value_clicked, value_double, cleared: bool
	dropped: string
	dropped_ref: engine.PPtr
	dropped_ref_ok: bool
	if inspector._picker_field_row("Mesh", display, has_value, &value_clicked, &cleared, &value_double, &dropped, &dropped_ref, &dropped_ref_ok) {
		im.OpenPopup("mesh_picker")
	}
	if value_clicked && has_value {
		engine.inspector_request_ping_asset(mf.mesh.guid)
	}
	if cleared {
		_set_mesh(mf, {})
	}
	if dropped != "" && _is_model_path(dropped) {
		if guid, gok := engine.asset_db_get_guid(dropped); gok {
			_set_mesh(mf, engine.PPtr{guid = engine.Asset_GUID(guid)})
		}
	}
	if dropped_ref_ok {
		// A model row carries parts AND clips. Only a part (or the whole
		// model, id 0) is a mesh.
		_, is_part := engine.mesh_part_index(dropped_ref.guid, dropped_ref.local_id)
		if path, pok := engine.asset_db_get_path(uuid.Identifier(dropped_ref.guid)); pok && _is_model_path(path) && (dropped_ref.local_id == 0 || is_part) {
			_set_mesh(mf, dropped_ref)
		}
	}

	im.SetNextWindowSizeConstraints({520, 340}, {660, 480})
	if im.BeginPopup("mesh_picker") {
		search := inspector._picker_search_bar()
		items := _collect_mesh_picker_items()
		res := inspector.draw_asset_picker_panel("mesh_picker_panel", items[:], search, inspector.Asset_Picker_Opts{
			show_none   = true,
			show_locate = has_value,
			current     = mf.mesh,
			popup_h     = 300,
		})
		if res.cleared do _set_mesh(mf, {})
		if res.locate_clicked && has_value {
			engine.inspector_request_ping_asset(mf.mesh.guid)
		}
		if res.has_picked {
			_set_mesh(mf, res.picked)
		}
		im.EndPopup()
	}
}

// Collects every model and mesh part into `[]inspector.Asset_Picker_Item` for the
// unified non-blocking side-preview picker (zero synchronous mesh loads!).
@(private = "file")
_collect_mesh_picker_items :: proc() -> [dynamic]inspector.Asset_Picker_Item {
	items := make([dynamic]inspector.Asset_Picker_Item, 0, 32, context.temp_allocator)
	for path, raw_guid in engine.asset_db.path_to_guid {
		if !_is_model_path(path) do continue
		guid := engine.Asset_GUID(raw_guid)
		base := filepath.stem(filepath.base(path))
		parts := engine.mesh_parts(guid)
		sub_str := len(parts) > 0 ? fmt.tprintf("%d parts", len(parts)) : ""
		append(&items, inspector.Asset_Picker_Item{
			path      = path,
			label     = base,
			sub_label = sub_str,
			ext       = filepath.ext(path),
			entry     = engine.PPtr{guid = guid},
		})
		for p in parts {
			if p.id == 0 do continue
			append(&items, inspector.Asset_Picker_Item{
				path      = path,
				label     = fmt.tprintf("%s / %s", base, p.name),
				sub_label = filepath.base(path),
				ext       = filepath.ext(path),
				entry     = engine.PPtr{guid = guid, local_id = p.id},
			})
		}
	}
	return items
}

_set_mesh :: proc(mf: ^engine.MeshFilter, ref: engine.PPtr) {
	if mf == nil do return
	peers := inspector.multi_peers()
	if len(peers) == 0 && mf.mesh == ref do return

	targets := make([dynamic]undo.Edit_Target, 0, 1 + len(peers), context.temp_allocator)
	if owner, ok := undo.current_owner(); ok && owner.kind == .Pooled {
		append(&targets, undo.edit_target_pooled(owner.handle, &mf.mesh, typeid_of(engine.PPtr)))
	}
	for p in peers {
		if pmf := cast(^engine.MeshFilter)p.base; pmf != nil && p.handle != {} {
			append(&targets, undo.edit_target_pooled(p.handle, &pmf.mesh, typeid_of(engine.PPtr)))
		}
	}

	sess := undo.edit_session_begin(targets[:], "Assign Mesh")
	mf.mesh = ref
	for p in peers {
		if pmf := cast(^engine.MeshFilter)p.base; pmf != nil {
			pmf.mesh = ref
		}
	}
	undo.edit_session_end(&sess)
	if s := engine.sm_scene_get_active(); s != nil do s.dirty = true
	inspector.mark_inspector_changed()
	inspector.record_nested_override(&mf.mesh, typeid_of(engine.PPtr), "mesh", true)
}
