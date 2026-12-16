package control_rig_editor

// Registers Control Rig editor callbacks into L3 `haati:editor/plugin_hooks` at EditorInit
// so core `haati/editor` never hard-imports `haati:packages/control_rig`.

import "base:runtime"
import "core:math/linalg"
import engine "haati:engine"
import gfx "haati:engine/gfx"
import hooks "haati:editor/plugin_hooks"
import undo "haati:editor/undo"
import crig "haati:packages/control_rig"

@(phase={key=engine.Phase.EditorInit, order=1, mode=Editor})
control_rig_editor_register_hooks :: proc() {
	hooks.rig = hooks.Control_Rig_Editor_Hooks{
		get_viewport_mode             = _hook_get_viewport_mode,
		set_viewport_mode             = _hook_set_viewport_mode,
		get_char_edit_mode            = _hook_get_char_edit_mode,
		set_char_edit_mode            = _hook_set_char_edit_mode,
		is_brush_or_slider_dragging   = _hook_is_brush_or_slider_dragging,
		is_rig_gizmo_dragging         = control_rig_gizmo_is_dragging,
		get_armature_root_bone        = _hook_get_armature_root_bone,
		rig_controls_mode_active      = _hook_rig_controls_mode_active,
		clear_rig_selection_if_any    = _hook_clear_rig_selection_if_any,
		should_suppress_root_trs      = _hook_should_suppress_root_trs,
		draw_collider_transform_gizmo = draw_collider_mode_transform_gizmo,
		end_collider_gizmo_drag       = end_collider_mode_gizmo_drag,
		instantiate_gltf_model_auto   = _hook_instantiate_gltf_model_auto,
		apply_dropped_material_to_rig = _hook_apply_dropped_material_to_rig,
		has_armature_mesh                   = _hook_has_armature_mesh,
		set_armature_mesh_enabled           = _hook_set_armature_mesh_enabled,
		extract_posed_local_geometry        = _hook_extract_posed_local_geometry,
		reset_ghoul_wounds                  = _hook_reset_ghoul_wounds,
		invert_clip_to_control_rig_sequence = _hook_invert_clip_to_control_rig_sequence,
		invert_clip_blob_for_entity         = invert_clip_blob_for_entity,
		extract_canonical_control_frame     = extract_canonical_control_frame_for_entity,
		apply_canonical_control_frame       = apply_canonical_control_frame_for_entity,
		extract_preview_spine_chest         = extract_preview_spine_chest_for_entity,
		apply_preview_spine_chest           = apply_preview_spine_chest_for_entity,
	}
}

@(private = "file")
_hook_invert_clip_to_control_rig_sequence :: proc(ent: engine.Transform_Handle, out_path: string) -> bool {
	return bake_entity_clip_to_control_rig_sequence(ent, out_path)
}

@(private = "file")
_hook_get_viewport_mode :: proc() -> hooks.Scene_Viewport_Mode {
	return scene_viewport_mode
}

@(private = "file")
_hook_set_viewport_mode :: proc(m: hooks.Scene_Viewport_Mode) {
	scene_viewport_mode = m
}

@(private = "file")
_hook_get_char_edit_mode :: proc() -> hooks.Character_Edit_Mode {
	return character_edit_mode
}

@(private = "file")
_hook_set_char_edit_mode :: proc(m: hooks.Character_Edit_Mode) {
	character_edit_mode = m
}

@(private = "file")
_hook_is_brush_or_slider_dragging :: proc() -> bool {
	return is_brush_painting() || hand_pose_slider_dragging()
}

@(private = "file")
_find_adm_root_bone_rec :: proc(w: ^engine.World, cur: engine.Transform_Handle, depth: int) -> engine.Transform_Handle {
	if w == nil || cur == {} || depth > 8 || !engine.pool_valid(&w.transforms, engine.Handle(cur)) do return {}
	if _, adm := engine.transform_get_comp(cur, crig.ArmatureDeformedMesh); adm != nil && adm.root_bone.handle != {} {
		rb := engine.resolve_ref_local_transform(w, adm.root_bone.handle)
		if rb == {} do rb = engine.Transform_Handle(adm.root_bone.handle)
		if rb != {} && engine.pool_valid(&w.transforms, engine.Handle(rb)) do return rb
	}
	if t := engine.pool_get(&w.transforms, engine.Handle(cur)); t != nil {
		for ch in t.children {
			if found := _find_adm_root_bone_rec(w, engine.Transform_Handle(ch.handle), depth + 1); found != {} {
				return found
			}
		}
	}
	return {}
}

@(private = "file")
_hook_get_armature_root_bone :: proc(tH: engine.Transform_Handle) -> engine.Transform_Handle {
	w := engine.ctx_world()
	if w == nil || tH == {} || !engine.pool_valid(&w.transforms, engine.Handle(tH)) do return {}
	if rb := _find_adm_root_bone_rec(w, tH, 0); rb != {} {
		return rb
	}
	// Fallback: if a ControlRig is bound to a sibling Armature skeleton, walk up from `pelvis` to the skeleton root.
	if _, rig := engine.transform_get_comp(tH, crig.ControlRig); rig != nil && rig.bones.pelvis != {} {
		cur := rig.bones.pelvis
		for _ in 0 ..< 16 {
			t := engine.pool_get(&w.transforms, engine.Handle(cur))
			if t == nil || t.parent.handle == {} do break
			par := engine.Transform_Handle(t.parent.handle)
			if par == tH do return {} // already inside tH subtree
			pt := engine.pool_get(&w.transforms, engine.Handle(par))
			if pt == nil || pt.parent.handle == {} do break // stop below scene root
			cur = par
		}
		if cur != {} && cur != tH && engine.pool_valid(&w.transforms, engine.Handle(cur)) {
			return cur
		}
	}
	return {}
}

@(private = "file")
_hook_rig_controls_mode_active :: proc() -> bool {
	return scene_viewport_mode == .Control_Rig &&
	       character_edit_mode == .Rig_Controls &&
	       show_rig_controls
}

@(private = "file")
_hook_clear_rig_selection_if_any :: proc() -> bool {
	if card(selected_rig_controls) > 0 {
		clear_rig_selection()
		return true
	}
	return false
}

@(private = "file")
_hook_should_suppress_root_trs :: proc(sel: engine.Transform_Handle) -> bool {
	if scene_viewport_mode != .Control_Rig || character_edit_mode != .Rig_Controls || !show_rig_controls {
		return false
	}
	active_char := get_active_character_owner()
	return sel == {} || sel == active_char || sel == selected_rig_owner
}

@(private = "file")
_hook_instantiate_gltf_model_auto :: proc(
	mesh_guid: engine.Asset_GUID,
	name:      string,
	parent:    engine.Transform_Handle,
	world_pos: [3]f32,
	set_pos:   bool,
) -> (engine.Transform_Handle, bool) {
	return crig.instantiate_gltf_model_auto(mesh_guid, name, parent, world_pos, set_pos)
}

@(private = "file")
_hook_apply_dropped_material_to_rig :: proc(
	mat_guid:  engine.Asset_GUID,
	target_tH: engine.Transform_Handle,
	drop_ray:  engine.Ray,
	has_ray:   bool,
) -> bool {
	w := engine.ctx_world()
	if w == nil || target_tH == {} || !engine.pool_valid(&w.transforms, engine.Handle(target_tH)) do return false
	_, adm := engine.transform_get_comp(target_tH, crig.ArmatureDeformedMesh)
	if adm == nil || !adm.enabled do return false

	mesh_guid := adm.mesh
	part: i32 = 0
	_, sib_mf := engine.transform_get_comp(target_tH, engine.MeshFilter)
	if engine.asset_guid_is_empty(mesh_guid) && sib_mf != nil && !engine.asset_guid_is_empty(sib_mf.mesh.guid) {
		mesh_guid = sib_mf.mesh.guid
		if p, ok := engine.mesh_filter_part(sib_mf); ok do part = p
	}

	slot_idx := 0
	if has_ray && !engine.asset_guid_is_empty(mesh_guid) && linalg.length2(drop_ray.direction) > 1e-6 {
		if mesh, mok := engine.mesh_load(mesh_guid, part); mok && mesh != nil && len(mesh.submeshes) > 1 {
			if adm.is_skinned && (len(adm.posed) == 0 || adm.using_gpu_skin) {
				_, _, _, _ = crig.armature_ensure_posed_world_geometry(adm)
			}
			if adm.is_skinned && len(adm.posed) > 0 && len(mesh.bind_indices) >= 3 {
				if s, _, hit := engine.ray_hit_mesh_submesh(drop_ray, adm.posed[:], mesh.bind_indices, mesh.submeshes); hit {
					slot_idx = s
				}
			} else {
				verts := mesh.bind_vertices
				inds := mesh.bind_indices
				if len(verts) == 0 || len(inds) < 3 {
					tmp_mf := sib_mf^ if (engine.asset_guid_is_empty(adm.mesh) && sib_mf != nil) else engine.MeshFilter{mesh = engine.PPtr{guid = mesh_guid}}
					if v_cpu, i_cpu, cpu_ok := engine.mesh_read_cpu_geometry(&tmp_mf, context.temp_allocator); cpu_ok {
						verts = v_cpu
						inds = i_cpu
					}
				}
				if len(verts) > 0 && len(inds) >= 3 {
					tw := engine.transform_world(target_tH)
					model_mat := engine.trs_matrix(tw.position, tw.rotation, tw.scale)
					if adm.root_bone.handle != {} && engine.pool_valid(&w.transforms, adm.root_bone.handle) {
						btw := engine.transform_world(engine.Transform_Handle(adm.root_bone.handle))
						model_mat = engine.trs_matrix(btw.position, btw.rotation, btw.scale)
					}
					if abs(linalg.determinant(model_mat)) > 1e-8 {
						inv := linalg.inverse(model_mat)
						local_o := (inv * [4]f32{drop_ray.origin.x, drop_ray.origin.y, drop_ray.origin.z, 1}).xyz
						local_d := (inv * [4]f32{drop_ray.direction.x, drop_ray.direction.y, drop_ray.direction.z, 0}).xyz
						if s, _, hit := engine.ray_hit_mesh_submesh(engine.Ray{origin = local_o, direction = local_d}, verts, inds, mesh.submeshes); hit {
							slot_idx = s
						}
					}
				}
			}
		}
	}

	comp_h, hok := engine.comp_handle_of(&adm.base)
	sess: undo.Edit_Session
	if hok {
		sess = undo.edit_session_begin({undo.edit_target_whole(comp_h)}, "Apply Material")
	}
	prev_a := context.allocator
	context.allocator = runtime.default_allocator()
	for len(adm.materials) <= slot_idx {
		append(&adm.materials, engine.Asset_GUID{})
	}
	adm.materials[slot_idx] = mat_guid
	context.allocator = prev_a
	if hok {
		undo.edit_session_end(&sess)
	}
	return true
}

@(private = "file")
_hook_has_armature_mesh :: proc(tH: engine.Transform_Handle) -> (exists: bool, enabled: bool) {
	w := engine.ctx_world()
	if w == nil || tH == {} || !engine.pool_valid(&w.transforms, engine.Handle(tH)) do return false, false
	_, adm := engine.transform_get_comp(tH, crig.ArmatureDeformedMesh)
	if adm == nil do return false, false
	return true, adm.enabled
}

@(private = "file")
_hook_set_armature_mesh_enabled :: proc(tH: engine.Transform_Handle, enabled: bool) -> bool {
	w := engine.ctx_world()
	if w == nil || tH == {} || !engine.pool_valid(&w.transforms, engine.Handle(tH)) do return false
	_, adm := engine.transform_get_comp(tH, crig.ArmatureDeformedMesh)
	if adm == nil do return false
	adm.enabled = enabled
	return true
}

@(private = "file")
_hook_extract_posed_local_geometry :: proc(tH: engine.Transform_Handle, allocator: runtime.Allocator) -> (verts: []gfx.Vertex, inds: []u32, ok: bool) {
	v, i, _, res_ok := crig.armature_extract_posed_local_geometry(tH, allocator)
	return v, i, res_ok
}

@(private = "file")
_hook_reset_ghoul_wounds :: proc(tH: engine.Transform_Handle) -> bool {
	return smart_collider_reset_ghoul_wounds(tH) > 0
}
