package cad_csg_editor

// Registers CAD/CSG editor callbacks into L3 `haati:editor/plugin_hooks` at EditorInit
// so core `haati/editor` never hard-imports `haati:packages/cad_csg`.

import engine "haati:engine"
import hooks "haati:editor/plugin_hooks"
import "haati:editor/undo"
import cad_csg "haati:packages/cad_csg"

@(phase={key=engine.Phase.EditorInit, order=1, mode=Editor})
cad_csg_editor_register_hooks :: proc() {
	hooks.cad = hooks.Cad_Editor_Hooks{
		left_drawer_wants_mouse            = left_drawer_wants_mouse,
		get_floating_obstruction_rect      = get_cad_floating_obstruction_rect,
		draw_left_drawer                   = draw_cad_left_drawer,
		draw_context_menu_filtered         = draw_scene_context_menu_cad_items_filtered,
		draw_context_menu                  = draw_scene_context_menu_cad_items,
		is_cad_tool_active                 = is_cad_tool_active,
		deactivate_cad_tool                = deactivate_cad_tool,
		is_in_cad_mode                     = is_in_cad_mode,
		is_cad_tool_busy                   = is_cad_tool_busy,
		is_editing_csg_brush               = is_editing_csg_brush,
		are_transform_tool_hotkeys_enabled = are_transform_tool_hotkeys_enabled,
		are_subtool_number_hotkeys_enabled = are_subtool_number_hotkeys_enabled,
		is_bool_preview_active             = is_csg_bool_preview_active,
		bool_preview_consumed_escape       = csg_bool_preview_consumed_escape,
		mesh_editor_owns_viewport          = mesh_editor_owns_viewport,
		mesh_editor_wants_mouse            = mesh_editor_wants_mouse,
		mesh_editor_can_undo               = mesh_editor_can_undo,
		mesh_editor_can_redo               = mesh_editor_can_redo,
		mesh_editor_undo                   = mesh_editor_undo,
		mesh_editor_redo                   = mesh_editor_redo,
		mesh_editor_has_sub_selection      = mesh_editor_has_sub_selection,
		mesh_editor_delete_selection       = mesh_editor_delete_selection,
		cad_sketch_can_undo                = cad_sketch_can_undo,
		cad_sketch_can_redo                = cad_sketch_can_redo,
		cad_sketch_undo                    = cad_sketch_undo,
		cad_sketch_redo                    = cad_sketch_redo,
		draw_gizmos                        = cad_csg_draw_gizmos,
		get_object_world_aabb_for_ruler    = get_object_world_aabb_for_ruler,
		resolve_dropped_material_guid      = resolve_dropped_material_guid,
		apply_dropped_material_or_texture  = apply_dropped_material_or_texture,
		get_selected_csg_material_guid     = _hook_get_selected_csg_material_guid,
		apply_material_to_csg_entity       = _hook_apply_material_to_csg_entity,
		spawn_faker_mesh_from_binary       = _hook_spawn_faker_mesh_from_binary,
		raycast_csg_world                  = _hook_raycast_csg_world,
		is_faker_mesh_entity               = _hook_is_faker_mesh_entity,
		is_faker_mesh_comp_handle          = _hook_is_faker_mesh_comp_handle,
		set_faker_mesh_guid                = _hook_set_faker_mesh_guid,
		read_faker_binary_header           = _hook_read_faker_binary_header,
		update_faker_binary_settings       = _hook_update_faker_binary_settings,
		add_box_brush_to_volume            = _hook_add_box_brush_to_volume,
		rebuild_csg_volume                 = _hook_rebuild_csg_volume,
	}
	engine.scene_register_before_save_hook(_cad_persist_edited_procedural_meshes_before_save)
}

@(private = "file")
_hook_get_selected_csg_material_guid :: proc(tH: engine.Transform_Handle) -> (engine.Asset_GUID, bool) {
	if _, vol := engine.transform_get_comp(tH, cad_csg.CSGVolume); vol != nil {
		if fmat := cad_csg.csg_faker_material_guid(vol); !engine.asset_guid_is_empty(fmat) {
			return fmat, true
		}
		if !engine.asset_guid_is_empty(vol.custom_material_guid) {
			return vol.custom_material_guid, true
		}
	}
	return {}, false
}

@(private = "file")
_hook_apply_material_to_csg_entity :: proc(tH: engine.Transform_Handle, mat_guid: engine.Asset_GUID) -> bool {
	if vol_h, vol := engine.transform_get_comp(tH, cad_csg.CSGVolume); vol != nil {
		g := undo.group_begin("Assign Material to CSG")
		defer undo.group_end(&g)
		sess := undo.edit_session_begin({undo.edit_target_whole(vol_h.handle)})
		vol.custom_material_guid = mat_guid
		if (vol.kind == .Faker_Mesh) {
			cad_csg.csg_ensure_faker(vol).material_guid = mat_guid
		}
		for &b in vol.brushes {
			b.color = {255, 255, 255, 255}
		}
		for &rh in vol.runtime_hulls {
			for &pl in rh.planes {
				pl.color = {255, 255, 255, 255}
			}
		}
		cad_csg.csg_volume_rebuild(vol)
		cad_csg.csg_volume_upload_gpu_now(vol)
		undo.edit_session_end(&sess)
		undo.group_commit(&g)
		return true
	}
	return false
}

@(private = "file")
_hook_spawn_faker_mesh_from_binary :: proc(pos: [3]f32, path: string) -> engine.Transform_Handle {
	return cad_csg.csg_spawn_faker_mesh_from_binary(pos, path)
}

@(private = "file")
_hook_raycast_csg_world :: proc(ray: engine.Ray) -> ([3]f32, bool) {
	hp, _, _, _, _, ok := cad_csg.csg_raycast_world(ray)
	return hp, ok
}

@(private = "file")
_hook_is_faker_mesh_entity :: proc(tH: engine.Transform_Handle) -> bool {
	_, vol := engine.transform_get_comp(tH, cad_csg.CSGVolume)
	return vol != nil && (vol.kind == .Faker_Mesh)
}

@(private = "file")
_hook_is_faker_mesh_comp_handle :: proc(h: engine.Handle) -> bool {
	w := engine.ctx_world()
	if w == nil do return false
	vol := engine.pool_get(cad_csg.csg_volumes(w), h)
	return vol != nil && (vol.kind == .Faker_Mesh)
}

@(private = "file")
_hook_set_faker_mesh_guid :: proc(tH: engine.Transform_Handle, mesh_guid: engine.Asset_GUID) -> bool {
	if vol_h, vol := engine.transform_get_comp(tH, cad_csg.CSGVolume); vol != nil && (vol.kind == .Faker_Mesh) {
		es := undo.edit_session_begin({undo.edit_target_whole(vol_h.handle)}, "Set Faker Mesh")
		fk := cad_csg.csg_ensure_faker(vol)
		changed := fk.mesh_guid != mesh_guid
		fk.mesh_guid = mesh_guid
		vol.runtime_flags += {.GPU_Dirty}
		if changed {
			cad_csg.csg_volume_invalidate_faker_physics(vol)
		}
		undo.edit_session_end(&es)
		return true
	}
	return false
}

@(private = "file")
_hook_read_faker_binary_header :: proc(path: string) -> (hooks.Fmesh_Header_Info, bool) {
	arch, ok := cad_csg.csg_read_faker_binary_header(path)
	if !ok do return {}, false
	return hooks.Fmesh_Header_Info{
		hull_count       = i32(arch.hull_count),
		margin           = arch.margin,
		material_preset  = u8(arch.material_preset),
		blast_resistance = arch.blast_resistance,
		split_on_slice   = arch.split_on_slice,
		is_dynamic_rb    = arch.is_dynamic_rb,
		mesh_guid        = arch.mesh_guid,
	}, true
}

@(private = "file")
_hook_update_faker_binary_settings :: proc(path: string, preset: u8, blast_res: f32, split_on_slice, is_dynamic_rb: bool) -> bool {
	return cad_csg.csg_update_faker_binary_settings(
		path,
		cad_csg.CSG_Material_Preset(preset),
		blast_res,
		split_on_slice,
		is_dynamic_rb,
	)
}

@(private = "file")
_hook_add_box_brush_to_volume :: proc(
	vol_ptr:      rawptr,
	name:         string,
	subtract:     bool,
	pos, size:    [3]f32,
	color:        [4]u8,
	destructible: bool,
	anchored:     bool,
) {
	vol := cast(^cad_csg.CSGVolume)vol_ptr
	if vol == nil do return
	op := cad_csg.Brush_Op.Subtract if subtract else cad_csg.Brush_Op.Add
	_ = cad_csg.csg_volume_add_brush(vol, name, op, .Box, pos, size, 0, color, destructible, anchored)
}

@(private = "file")
_hook_rebuild_csg_volume :: proc(vol_ptr: rawptr) {
	vol := cast(^cad_csg.CSGVolume)vol_ptr
	if vol == nil do return
	cad_csg.csg_volume_rebuild(vol)
}

@(private = "file")
_create_csg_role_volume :: proc(name: string, role: cad_csg.CSG_Volume_Role) {
	scene := engine.sm_scene_get_active()
	if scene == nil do return
	w := engine.ctx_world()
	if w == nil do return
	root := engine.Transform_Handle(scene.root.handle)

	g := undo.group_begin(name)
	defer undo.group_end(&g)

	tH := undo.record_create_child(name, root)
	if tH == {} do return
	owned, ptr := engine.transform_add_comp(tH, .CSGVolume)
	if vol := cast(^cad_csg.CSGVolume)ptr; vol != nil {
		vol.volume_role = role
		col := [4]u8{255, 184, 42, 255} if role == .Trigger_Volume else [4]u8{64, 235, 108, 255}
		_ = cad_csg.csg_volume_add_brush(vol, "Volume Box", .Add, .Box, {0, 0, 0}, {2.0, 2.0, 2.0}, 0, col, false, true)
		cad_csg.csg_volume_rebuild_hulls_only(vol)
		if t := engine.pool_get(&w.transforms, engine.Handle(tH)); t != nil {
			undo.record_add_component(tH, owned.handle, len(t.components) - 1)
		}
	}
	undo.group_commit(&g)
	engine.inspector_request_select(tH)
}

@(menu_item={path="GameObject/Volume/CSG Trigger Volume", order=13, shortcut=""})
create_csg_trigger_volume_menu :: proc() {
	_create_csg_role_volume("CSG Trigger Volume", .Trigger_Volume)
}

@(menu_item={path="GameObject/Volume/CSG Collision Volume", order=14, shortcut=""})
create_csg_collision_volume_menu :: proc() {
	_create_csg_role_volume("CSG Collision Volume", .Collision_Only)
}
