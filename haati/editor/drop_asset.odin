package editor

import "base:runtime"
import "core:encoding/uuid"
import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strings"
import im "haati:external/odin-imgui"
import engine "../engine"
import "inspector"
import "menu"
import "undo"
import hooks "haati:editor/plugin_hooks"
import hierarchy "haati:editor/hierarchy"

extract_all_component_struct_names :: engine.extract_all_component_struct_names

// Finds the corresponding MenuNode in "Component" menu for any asset file path
find_component_node_for_asset :: proc(path: string) -> ^menu.MenuNode {
	root := menu.node_at("Component")
	if root == nil do return nil

	base_name := filepath.base(path)
	stem_name := filepath.stem(base_name)

	clean_path, _ := filepath.clean(path, context.temp_allocator)
	norm_path, _ := strings.replace_all(clean_path, "\\", "/", context.temp_allocator)

	extracted_names: [dynamic]string
	if strings.has_suffix(strings.to_lower(base_name, context.temp_allocator), ".odin") {
		if content_bytes, err := os.read_entire_file(norm_path, context.temp_allocator); err == nil {
			extracted_names = extract_all_component_struct_names(string(content_bytes))
		}
	}

	// 1. Try each extracted name first
	for name in extracted_names {
		if found := _search_component_tree(root, base_name, stem_name, name); found != nil {
			return found
		}
	}

	// 2. Try stem name / base name
	return _search_component_tree(root, base_name, stem_name, "")
}

@(private = "file")
_search_component_tree :: proc(node: ^menu.MenuNode, base_name, stem_name, target_type_name: string) -> ^menu.MenuNode {
	if node == nil do return nil

	if node.kind == .Action {
		// 1. Exact match on extracted struct name
		if target_type_name != "" && strings.equal_fold(node.name, target_type_name) {
			return node
		}
		// 2. Exact match on stem name
		if stem_name != "" && strings.equal_fold(node.name, stem_name) {
			return node
		}
		// 3. Match on origin containing base filename
		if base_name != "" && strings.contains(node.origin, base_name) {
			return node
		}
	}

	for child in node.children {
		if found := _search_component_tree(child, base_name, stem_name, target_type_name); found != nil {
			return found
		}
	}
	return nil
}

_get_transform_name :: proc(tH: engine.Transform_Handle) -> string {
	w := engine.ctx_world()
	if w == nil do return ""
	t := engine.pool_get(&w.transforms, engine.Handle(tH))
	if t != nil do return t.name
	return ""
}

@(private = "file")
_drop_lookup_asset_guid :: proc(norm_path: string) -> (engine.Asset_GUID, bool) {
	if guid, ok := engine.asset_db_get_guid(norm_path); ok do return engine.Asset_GUID(guid), true
	trimmed := strings.trim_prefix(strings.trim_prefix(norm_path, "../"), "./")
	if strings.has_prefix(trimmed, "plugins/") {
		trimmed = fmt.tprintf("packages/%s", strings.trim_prefix(trimmed, "plugins/"))
	} else if strings.has_prefix(trimmed, "haati/") {
		trimmed = strings.trim_prefix(trimmed, "haati/")
	} else if strings.has_prefix(trimmed, "moonhug/") {
		trimmed = strings.trim_prefix(trimmed, "moonhug/")
	}
	guid, ok := engine.asset_db_get_guid(trimmed)
	return engine.Asset_GUID(guid), ok
}

@(private = "file")
_apply_dropped_material_to_control_rig_or_rope :: proc(
	raw_path:  string,
	target_tH: engine.Transform_Handle,
	drop_ray:  engine.Ray,
	has_ray:   bool,
) -> bool {
	if target_tH == {} || hooks.cad.resolve_dropped_material_guid == nil do return false
	mat_guid, _, m_ok := hooks.cad.resolve_dropped_material_guid(raw_path)
	if !m_ok do return false

	applied := false
	if hooks.rig.apply_dropped_material_to_rig != nil && hooks.rig.apply_dropped_material_to_rig(mat_guid, target_tH, drop_ray, has_ray) {
		applied = true
	} else if hooks.phys.apply_dropped_material_to_rope != nil && hooks.phys.apply_dropped_material_to_rope(mat_guid, target_tH) {
		applied = true
	}
	if applied {
		sel_scene_only(target_tH)
		engine.inspector_request_select(target_tH)
		if sc := engine.sm_scene_get_active(); sc != nil {
			sc.dirty = true
		}
	}
	return applied
}

@(private = "file")
_is_material_or_image_ext :: proc(ext: string) -> bool {
	switch ext {
	case ".mat", ".png", ".jpg", ".jpeg", ".bmp", ".tga", ".dds", ".webp":
		return true
	}
	return false
}

// Core fallback for dropping a `.mat` or image texture onto any `MeshRenderer` or
// `SkinnedMeshRenderer` even when `cad_csg` isn't loaded or for `.dds`/`.webp`.
@(private = "file")
_apply_dropped_material_core_fallback :: proc(
	norm_path: string,
	target_tH: engine.Transform_Handle,
) -> bool {
	if target_tH == {} do return false
	w := engine.ctx_world()
	if w == nil || !engine.pool_valid(&w.transforms, engine.Handle(target_tH)) do return false

	ext := strings.to_lower(filepath.ext(norm_path), context.temp_allocator)
	mat_guid: engine.Asset_GUID

	if ext == ".mat" {
		g, ok := _drop_lookup_asset_guid(norm_path)
		if !ok do return false
		mat_guid = g
	} else if _is_material_or_image_ext(ext) {
		tex_guid, tok := _drop_lookup_asset_guid(norm_path)
		if !tok do return false
		// If the entity already has a project material, update its albedo live;
		// otherwise create a clean `.mat` under `assets/materials/` referencing this texture.
		existing_guid: engine.Asset_GUID
		if _, mr := engine.transform_get_comp(target_tH, engine.MeshRenderer); mr != nil && len(mr.materials) > 0 {
			existing_guid = mr.materials[0]
		} else if _, smr := engine.transform_get_comp(target_tH, engine.SkinnedMeshRenderer); smr != nil && len(smr.materials) > 0 {
			existing_guid = smr.materials[0]
		}
		if !engine.asset_guid_is_empty(existing_guid) {
			if mp, pok := engine.asset_db_get_path(uuid.Identifier(existing_guid)); pok && strings.has_prefix(mp, "assets/") {
				if doc := inspector.asset_doc_get(mp); doc != nil && doc.data.id == typeid_of(engine.Material) && doc.data.data != nil {
					m := cast(^engine.Material)doc.data.data
					es := undo.edit_session_begin({undo.edit_target_asset(doc.guid, typeid_of(engine.Material))}, "Assign Albedo Texture")
					m.texture = tex_guid
					doc.dirty = true
					engine.material_preview(doc.guid, m^)
					_ = inspector.asset_doc_save(doc)
					undo.edit_session_end(&es)
					sel_scene_only(target_tH)
					engine.inspector_request_select(target_tH)
					return true
				}
			}
		}
		stem := strings.trim_suffix(filepath.base(norm_path), filepath.ext(norm_path))
		ng, _, cok := inspector.create_material_asset_on_disk({}, stem, tex_guid)
		if !cok do return false
		mat_guid = ng
	} else {
		return false
	}

	g := undo.group_begin("Apply Material")
	defer undo.group_end(&g)
	applied := false

	_, mr := engine.transform_get_comp(target_tH, engine.MeshRenderer)
	_, mf := engine.transform_get_comp(target_tH, engine.MeshFilter)
	if mr == nil && mf != nil {
		added, ptr := engine.transform_add_comp(target_tH, .MeshRenderer)
		mr = cast(^engine.MeshRenderer)ptr
		if t := engine.pool_get(&w.transforms, engine.Handle(target_tH)); t != nil && len(t.components) > 0 {
			undo.record_add_component(target_tH, added.handle, len(t.components) - 1)
		}
	}
	if mr != nil {
		mr_h, has_h := engine.comp_handle_of(&mr.base)
		sess: undo.Edit_Session
		if has_h {
			sess = undo.edit_session_begin({undo.edit_target_whole(mr_h)}, "Apply Material")
		}
		prev_a := context.allocator
		context.allocator = runtime.default_allocator()
		if len(mr.materials) == 0 {
			append(&mr.materials, mat_guid)
		} else {
			mr.materials[0] = mat_guid
		}
		context.allocator = prev_a
		if has_h {
			undo.edit_session_end(&sess)
		}
		applied = true
	} else if _, smr := engine.transform_get_comp(target_tH, engine.SkinnedMeshRenderer); smr != nil {
		smr_h, has_h := engine.comp_handle_of(&smr.base)
		sess: undo.Edit_Session
		if has_h {
			sess = undo.edit_session_begin({undo.edit_target_whole(smr_h)}, "Apply Material")
		}
		prev_a := context.allocator
		context.allocator = runtime.default_allocator()
		if len(smr.materials) == 0 {
			append(&smr.materials, mat_guid)
		} else {
			smr.materials[0] = mat_guid
		}
		context.allocator = prev_a
		if has_h {
			undo.edit_session_end(&sess)
		}
		applied = true
	}

	if applied {
		undo.group_commit(&g)
		sel_scene_only(target_tH)
		engine.inspector_request_select(target_tH)
		if sc := engine.sm_scene_get_active(); sc != nil {
			sc.dirty = true
		}
	}
	return applied
}

// Drops an asset onto a specific transform (or creates a new entity if target_tH is empty)
editor_drop_asset_on_transform :: proc(path: string, target_tH: engine.Transform_Handle, spawn_pos: [3]f32 = {}) -> bool {
	clean_path, _ := filepath.clean(path, context.temp_allocator)
	norm_path, _ := strings.replace_all(clean_path, "\\", "/", context.temp_allocator)
	ext := strings.to_lower(filepath.ext(norm_path), context.temp_allocator)

	scene := engine.sm_scene_get_active()
	if scene == nil do return false
	root_tH := engine.Transform_Handle(scene.root.handle)

	// 1. Scene files (.scene) -> Instantiate as child or in root
	if ext == ".scene" {
		parent_tH := target_tH if target_tH != {} else root_tH
		guid, ok := _drop_lookup_asset_guid(norm_path)

		if ok {
			new_tH := engine.scene_instantiate_guid_nested(engine.Asset_GUID(guid), parent_tH)
			if new_tH != {} {
				if spawn_pos != {} {
					engine.transform_set_world_position(new_tH, spawn_pos)
				}
				undo.record_create(new_tH, parent_tH)
				sel_scene_only(new_tH)
				fmt.printfln("[Haati] Instantiated scene '%s' under '%s'", filepath.base(norm_path), _get_transform_name(parent_tH))
				return true
			}
		} else {
			// Additive load by path
			if loaded := engine.scene_load_additive_path(norm_path); loaded != nil {
				fmt.printfln("[Haati] Loaded scene '%s' additively", filepath.base(norm_path))
				return true
			}
		}
		return false
	}

	// 2. 3D Model files (.glb, .gltf) -> Auto-detect Skeletal Mesh (Control Rig) vs. Static Mesh!
	if ext == ".glb" || ext == ".gltf" {
		parent_tH := target_tH if target_tH != {} else root_tH
		guid, ok := _drop_lookup_asset_guid(norm_path)
		if ok && hooks.rig.instantiate_gltf_model_auto != nil {
			stem := filepath.stem(filepath.base(norm_path))
			new_tH, is_skel := hooks.rig.instantiate_gltf_model_auto(
				engine.Asset_GUID(guid),
				stem,
				parent_tH,
				spawn_pos,
				spawn_pos != {},
			)
			if new_tH != {} {
				undo.record_create(new_tH, parent_tH)
				sel_scene_only(new_tH)
				kind_str := "Control Rig Skeletal Mesh" if is_skel else "Static 3D Mesh"
				fmt.printfln("[Haati] Spawned %s '%s' under '%s'", kind_str, filepath.base(norm_path), _get_transform_name(parent_tH))
				return true
			}
		}
		return false
	}

	// 2b. Binary Faker CSG (.fmesh)
	if ext == ".fmesh" && hooks.cad.spawn_faker_mesh_from_binary != nil {
		parent_tH := target_tH if target_tH != {} else root_tH
		pos := spawn_pos if spawn_pos != {} else scene_cam_target
		new_tH := hooks.cad.spawn_faker_mesh_from_binary(pos, norm_path)
		if new_tH != {} {
			if target_tH != {} {
				engine.transform_set_parent(new_tH, target_tH, -1, keep_world = spawn_pos != {})
			}
			undo.record_create(new_tH, parent_tH)
			scene.dirty = true
			sel_scene_only(new_tH)
			fmt.printfln("[Haati] Spawned Faker CSG '%s'", filepath.base(norm_path))
			return true
		}
		return false
	}

	// 2c. Material (.mat) & Texture (.png, .jpg, .jpeg, .bmp, .tga, .dds, .webp) -> Apply to object & under-cursor UV face!
	if _is_material_or_image_ext(ext) {
		dest_tH := target_tH if target_tH != {} else hierarchy_get_selected()
		if _apply_dropped_material_to_control_rig_or_rope(norm_path, dest_tH, {}, false) {
			fmt.printfln("[Haati] Applied material/texture '%s' to '%s'", filepath.base(norm_path), _get_transform_name(dest_tH))
			return true
		}
		if hooks.cad.apply_dropped_material_or_texture != nil && hooks.cad.apply_dropped_material_or_texture(norm_path, dest_tH, {}, false) {
			fmt.printfln("[Haati] Applied material/texture '%s' to '%s'", filepath.base(norm_path), _get_transform_name(dest_tH))
			return true
		}
		if _apply_dropped_material_core_fallback(norm_path, dest_tH) {
			fmt.printfln("[Haati] Applied material/texture '%s' to '%s'", filepath.base(norm_path), _get_transform_name(dest_tH))
			return true
		}
		return false
	}

	// 3. Script / Blueprint files (.bodin, .odin)
	if ext == ".bodin" {
		if dest_tH, attached := hierarchy.vh_attach_script_asset(target_tH, norm_path, true, spawn_pos); attached {
			sel_scene_only(dest_tH)
			return true
		}
		return false
	}
	node := find_component_node_for_asset(norm_path)
	if node != nil {
		g := undo.group_begin(fmt.tprintf("Add %s", node.name))
		defer undo.group_end(&g)
		dest_tH := target_tH
		created_new := false
		if dest_tH == {} {
			// Godot-style: if dropped in empty space, create a new GameObject named after the component!
			dest_tH = engine.transform_new(node.name, root_tH)
			if dest_tH != {} {
				engine.transform_ensure_unique_name(dest_tH)
				if spawn_pos != {} {
					engine.transform_set_world_position(dest_tH, spawn_pos)
				}
				undo.record_create(dest_tH, root_tH)
				created_new = true
				fmt.printfln("[Haati] Created new entity '%s' for component '%s'", node.name, node.name)
			}
		}

		sel_scene_only(dest_tH)
		if node.action != nil {
			node.action()
			undo.group_commit(&g)
			fmt.printfln("[Haati] Added component '%s' to '%s'", node.name, _get_transform_name(dest_tH))
			return true
		}
		if created_new {
			undo.group_commit(&g)
		} else {
			undo.group_abort(&g)
		}
	} else if ext == ".odin" {
		// Detect if it declared a component that hasn't been built yet
		base_name := filepath.base(norm_path)
		if content_bytes, err := os.read_entire_file(norm_path, context.temp_allocator); err == nil {
			names := extract_all_component_struct_names(string(content_bytes))
			if len(names) > 0 {
				fmt.printfln("[Haati] Script '%s' declares component '%s'. Run 'haati build' to compile it into the binary first.", base_name, names[0])
				return false
			}
		}
		fmt.printfln("[Haati] Script '%s' does not appear to contain a registered @(component).", base_name)
	}

	return false
}

// Drops an asset into the 3D Scene Viewport:
// Picks the 3D entity under the mouse cursor, or selected entity, or creates a new entity.
editor_drop_asset_in_scene :: proc(path: string, mouse_screen_pos: im.Vec2) -> bool {
	px := mouse_screen_pos.x - _scene_img_min.x
	py := mouse_screen_pos.y - _scene_img_min.y
	tH, hit := scene_view_pick(_scene_view_last, px, py)

	ext := strings.to_lower(filepath.ext(path), context.temp_allocator)
	if _is_material_or_image_ext(ext) {
		ray := engine.render_view_screen_ray(_scene_view_last, px, py)
		picked_tH := tH if hit else {}
		if _apply_dropped_material_to_control_rig_or_rope(path, picked_tH, ray, true) {
			fmt.printfln("[Haati] Applied material/texture '%s' to Control Rig / Rope object", filepath.base(path))
			return true
		}
		if hooks.cad.apply_dropped_material_or_texture != nil && hooks.cad.apply_dropped_material_or_texture(path, picked_tH, ray, true) {
			fmt.printfln("[Haati] Applied material/texture '%s' to object & under-cursor UV face", filepath.base(path))
			return true
		}
		clean_p, _ := filepath.clean(path, context.temp_allocator)
		norm_p, _ := strings.replace_all(clean_p, "\\", "/", context.temp_allocator)
		dest_tH := picked_tH if picked_tH != {} else hierarchy_get_selected()
		if _apply_dropped_material_core_fallback(norm_p, dest_tH) {
			fmt.printfln("[Haati] Applied material/texture '%s' to '%s'", filepath.base(norm_p), _get_transform_name(dest_tH))
			return true
		}
	}

	if ext == ".glb" || ext == ".gltf" || ext == ".fmesh" || ext == ".scene" {
		ray := engine.render_view_screen_ray(_scene_view_last, px, py)
		drop_pos := scene_cam_target
		if hooks.cad.raycast_csg_world != nil {
			if hp, c_ok := hooks.cad.raycast_csg_world(ray); c_ok {
				drop_pos = hp
			} else if abs(ray.direction.y) > 1e-4 {
				t_ground := -ray.origin.y / ray.direction.y
				if t_ground > 0.1 && t_ground < 200.0 {
					drop_pos = ray.origin + ray.direction * t_ground
				}
			}
		} else if abs(ray.direction.y) > 1e-4 {
			t_ground := -ray.origin.y / ray.direction.y
			if t_ground > 0.1 && t_ground < 200.0 {
				drop_pos = ray.origin + ray.direction * t_ground
			}
		}
		return editor_drop_asset_on_transform(path, {}, drop_pos)
	}

	if hit {
		return editor_drop_asset_on_transform(path, tH)
	}

	// If no direct 3D object was under cursor, check if an entity is currently selected
	selected_tH := hierarchy_get_selected()
	if selected_tH != _HANDLE_NONE {
		return editor_drop_asset_on_transform(path, selected_tH)
	}

	// Otherwise Godot style: create a new object in scene at camera focus point
	return editor_drop_asset_on_transform(path, {}, scene_cam_target)
}
