package control_rig

// ArmatureDeformedMesh: High-flexibility skeletal & hybrid mesh renderer for the Control Rig system.
// Features:
// 1. Hybrid Mesh Support: Accurately deforms skeletal meshes via joint palettes, while also supporting
//    unskinned static meshes (armor attachments, weapons, props) transformed by the actor or root bone.
// 2. Level Transform Anchoring: Binds deformation relative to the actor's transform in the level so the
//    character never sits frozen at world (0,0,0) or detaches from level placement.
// 3. Auto Material & Texture Resolution: Automatically associates textured materials so meshes never render blank.
// 4. Control Rig Synergy: Directly syncs with ControlRig component bone resolvers and Euphoria dynamics.

import "core:fmt"
import "core:math"
import "core:math/linalg"
import "core:strings"
import engine "haati:engine"
import gfx "haati:engine/gfx"
import cad_csg "haati:packages/cad_csg"
import motion "haati:packages/motion"
import physics3d "haati:packages/physics3d"

@(init)
_register_armature_motion_hooks :: proc "contextless" () {
	context = {}
	motion.motion_register_armature_hooks(_motion_resolve_armature_target, _motion_invalidate_armature_owner)
}

@(private = "file")
_motion_resolve_armature_target :: proc(w: ^engine.World, node: engine.Transform_Handle) -> (mesh_guid: engine.Asset_GUID, part: i32, root_bone: engine.Transform_Handle, ok: bool) {
	if w == nil || node == {} do return {}, 0, {}, false
	_, adm := engine.transform_get_comp(node, ArmatureDeformedMesh)
	if adm == nil || !adm.enabled do return {}, 0, {}, false
	g := adm.mesh
	p := adm.bound_part
	if engine.asset_guid_is_empty(g) {
		if _, mf := engine.transform_get_comp(node, engine.MeshFilter); mf != nil && !engine.asset_guid_is_empty(mf.mesh.guid) {
			g = mf.mesh.guid
			if mp, mok := engine.mesh_filter_part(mf); mok do p = mp
		}
	}
	if engine.asset_guid_is_empty(g) do return {}, 0, {}, false
	rb := engine.resolve_ref_local_transform(w, adm.root_bone.handle)
	return g, p, rb, true
}

@(private = "file")
_motion_invalidate_armature_owner :: proc(w: ^engine.World, owner: engine.Transform_Handle) {
	invalidate_character_smr_palettes(w, owner)
}

@(component={menu="Animation/ArmatureDeformedMesh"})
@(typ_guid={guid = "9b4c718a-64d2-4e89-a215-3e91f07b1d42"})
ArmatureDeformedMesh :: struct {
	using base:             engine.CompData,

	// Mesh reference (supports .glb, .gltf submeshes, and .mesh)
	mesh:                   engine.Asset_GUID `ext:"mesh,glb,gltf"`,
	materials:              [dynamic]engine.Asset_GUID `ext:"mat" expand`,

	// Where joint names are resolved from. Unset searches actor or parent subtree.
	root_bone:              engine.Ref_Local `ref:"Transform"`,

	// Guarantees the mesh moves with the character actor's level transform
	anchor_to_actor:        bool,

	// If true, static (unskinned) meshes render rigidly attached to actor/bone rather than disappearing
	allow_static_mesh:      bool,

	// Auto-resolves default material/texture when materials array is empty
	auto_resolve_materials: bool,

	// Cast real-time planar floor shadows from active shadow-casting lights in the scene
	cast_shadows:           bool,

	// Custom bones & weight overrides (persisted per entity in .scene)
	custom_joint_names:     [dynamic]string `expand`,
	custom_inverse_binds:   [dynamic]matrix[4, 4]f32 `inspect:"-"`,
	custom_skin:            [dynamic]engine.Mesh_Skin_Vertex `inspect:"-"`,

	// Runtime state
	joints:                 [dynamic]engine.Transform_Handle `json:"-" inspect:"-"`,
	posed:                  [dynamic]gfx.Vertex `json:"-" inspect:"-"`,
	gpu:                    gfx.Dynamic_Mesh `json:"-" inspect:"-"`,
	gpu_skinned:            gfx.Skinned_Mesh `json:"-" inspect:"-"`,
	custom_skin_gpu:        gfx.Skin_Source `json:"-" inspect:"-"`,
	custom_skin_dirty:      bool `json:"-" inspect:"-"`,
	using_gpu_skin:         bool `json:"-" inspect:"-"`,
	gpu_wire:               gfx.Mesh `json:"-" inspect:"-"`,
	bound_guid:             engine.Asset_GUID `json:"-" inspect:"-"`,
	bound_part:             i32 `json:"-" inspect:"-"`,
	bound_root:             engine.Transform_Handle `json:"-" inspect:"-"`,
	bound_ready:            bool `json:"-" inspect:"-"`,
	posed_frame:            u64 `json:"-" inspect:"-"`,
	is_skinned:             bool `json:"-" inspect:"-"`,
	posed_min:              [3]f32 `json:"-" inspect:"-"`,
	posed_max:              [3]f32 `json:"-" inspect:"-"`,
	posed_ok:               bool `json:"-" inspect:"-"`,

	// Performance & pose caching
	last_palette:           [dynamic]matrix[4, 4]f32 `json:"-" inspect:"-"`,
	last_heatmap_idx:       int `json:"-" inspect:"-"`,
	last_heatmap_show:      bool `json:"-" inspect:"-"`,
	last_skin_count:        int `json:"-" inspect:"-"`,
	last_ghoul_blast_sig:   u64 `json:"-" inspect:"-"`,
	ghoul_clipped_guid:     engine.Asset_GUID `json:"-" inspect:"-"`,
	ghoul_cut_material_guid:engine.Asset_GUID `json:"-" inspect:"-"`,
	ghoul_active:           bool `json:"-" inspect:"-"`,
}

reset_ArmatureDeformedMesh :: proc(adm: ^ArmatureDeformedMesh) {
	adm.anchor_to_actor = true
	adm.allow_static_mesh = true
	adm.auto_resolve_materials = true
	adm.cast_shadows = true
	adm.bound_ready = false
	adm.posed_frame = max(u64)
	adm.last_heatmap_idx = -1
}

on_destroy_ArmatureDeformedMesh :: proc(adm: ^ArmatureDeformedMesh) {
	cleanup_ArmatureDeformedMesh(adm)
}

cleanup_ArmatureDeformedMesh :: proc(adm: ^ArmatureDeformedMesh) {
	if adm.gpu.index_count > 0 || adm.gpu.mesh.vbuf != nil {
		gfx.dynamic_mesh_destroy(&adm.gpu)
	}
	if adm.gpu_skinned.vbuf != nil || adm.gpu_skinned.index_count > 0 {
		gfx.skinned_mesh_destroy(&adm.gpu_skinned)
	}
	if adm.custom_skin_gpu.bind != nil {
		gfx.skin_source_destroy(&adm.custom_skin_gpu)
	}
	if adm.gpu_wire.ibuf != nil {
		gfx.dynamic_mesh_destroy_wire_indices(&adm.gpu_wire)
	}
	if !engine.asset_guid_is_empty(adm.ghoul_clipped_guid) {
		engine.mesh_remove_procedural(adm.ghoul_clipped_guid)
		adm.ghoul_clipped_guid = {}
	}
	delete(adm.joints)
	delete(adm.posed)
	delete(adm.last_palette)
	if adm.materials != nil do delete(adm.materials)
	for n in adm.custom_joint_names do delete(n)
	delete(adm.custom_joint_names)
	delete(adm.custom_inverse_binds)
	delete(adm.custom_skin)
	engine.comp_zero(adm)
}

armature_deformed_mesh_rebind :: proc(adm: ^ArmatureDeformedMesh) {
	adm.bound_ready = false
	adm.posed_frame = max(u64)
}

armature_deformed_mesh_spawn_skeleton :: proc(adm: ^ArmatureDeformedMesh) {
	w := engine.ctx_world()
	if w == nil do return

	owner_h := engine.Transform_Handle(adm.owner)
	if owner_h == {} || !engine.pool_valid(&w.transforms, engine.Handle(owner_h)) do return

	mesh_guid, mesh_part, has_ref := armature_resolve_mesh_ref(adm)
	if !has_ref do return

	// 1. Clean up any existing "Armature" subtree under owner to prevent duplicate bones
	ot := engine.pool_get(&w.transforms, engine.Handle(owner_h))
	if ot != nil {
		to_destroy := make([dynamic]engine.Transform_Handle, context.temp_allocator)
		for child in ot.children {
			ch := engine.Transform_Handle(child.handle)
			ct := engine.pool_get(&w.transforms, engine.Handle(ch))
			if ct != nil && strings.equal_fold(ct.name, "Armature") {
				append(&to_destroy, ch)
			}
		}
		for h in to_destroy {
			engine.transform_destroy(h)
		}
	}

	// 2. Spawn hierarchical bone tree directly from RIGMESH3 embedded Skeleton_Data (zero runtime cgltf).
	joint_names, _, skel, skel_ok := engine.mesh_load_skeleton(mesh_guid, mesh_part, context.temp_allocator)
	if !skel_ok || len(joint_names) == 0 do return

	armature_root_h := engine.transform_new("Armature", owner_h)
	spawned := make([]engine.Transform_Handle, len(joint_names), context.temp_allocator)
	for ji_u16 in skel.topo_order {
		ji := int(ji_u16)
		p_idx := int(skel.parent_indices[ji])
		parent_h := spawned[p_idx] if (p_idx >= 0 && p_idx < len(spawned) && spawned[p_idx] != {}) else armature_root_h
		b_h := engine.transform_new(joint_names[ji], parent_h)
		spawned[ji] = b_h
		if bt := engine.pool_get(&w.transforms, engine.Handle(b_h)); bt != nil {
			bt.position = skel.rest_local_pos[ji]
			bt.rotation = skel.rest_local_rot[ji]
			bt.scale    = skel.rest_local_scale[ji]
		}
	}

	if armature_root_h != {} {
		adm.root_bone = engine.Ref_Local{handle = engine.Handle(armature_root_h)}
	}
	adm.bound_ready = false
	adm.posed_frame = max(u64)

	if s := engine.sm_scene_get_active(); s != nil {
		s.dirty = true
	}
}

armature_deformed_mesh_reset_bind_pose :: proc(adm: ^ArmatureDeformedMesh) {
	w := engine.ctx_world()
	if w == nil do return

	owner_h := engine.Transform_Handle(adm.owner)
	if owner_h == {} || !engine.pool_valid(&w.transforms, engine.Handle(owner_h)) do return

	adm.bound_ready = false
	adm.posed_frame = max(u64)

	// When resetting to bind pose, we keep the rig active and will sync controls to rest pose
	_, rig := engine.transform_get_comp(owner_h, ControlRig)
	ot := engine.pool_get(&w.transforms, engine.Handle(owner_h))

	if s := engine.sm_scene_get_active(); s != nil {
		s.dirty = true
	}

	mesh_guid, mesh_part, has_ref := armature_resolve_mesh_ref(adm)
	if !has_ref do return

	search_root := owner_h
	if adm.root_bone.handle != {} && engine.pool_valid(&w.transforms, adm.root_bone.handle) {
		search_root = engine.Transform_Handle(adm.root_bone.handle)
	} else if ot != nil && ot.parent.handle != {} {
		parent_h := engine.Transform_Handle(ot.parent.handle)
		pt := engine.pool_get(&w.transforms, engine.Handle(parent_h))
		if pt != nil && pt.parent.handle != {} {
			search_root = parent_h
		}
	}

	// If no skeleton hierarchy exists yet under the actor, auto-detect or spawn it first
	if adm.root_bone.handle == {} || !engine.pool_valid(&w.transforms, adm.root_bone.handle) {
		has_bones := false
		if ot != nil {
			for child in ot.children {
				ch := engine.Transform_Handle(child.handle)
				ct := engine.pool_get(&w.transforms, engine.Handle(ch))
				if ct != nil && (strings.equal_fold(ct.name, "Armature") || strings.equal_fold(ct.name, "root") || strings.equal_fold(ct.name, "Hips") || strings.equal_fold(ct.name, "Pelvis")) {
					has_bones = true
					adm.root_bone = engine.Ref_Local{handle = engine.Handle(ch)}
					search_root = ch
					break
				}
			}
		}
		if !has_bones {
			armature_deformed_mesh_spawn_skeleton(adm)
			if adm.root_bone.handle != {} && engine.pool_valid(&w.transforms, adm.root_bone.handle) {
				search_root = engine.Transform_Handle(adm.root_bone.handle)
			}
		}
	}

	joint_names, _, skel, skel_ok := engine.mesh_load_skeleton(mesh_guid, mesh_part, context.temp_allocator)
	if skel_ok && len(joint_names) > 0 {
		j_count := len(joint_names)
		bone_handles := make([]engine.Transform_Handle, j_count, context.temp_allocator)
		for jn, i in joint_names {
			bone_h, found := _adm_find_bone_recursive(search_root, jn)
			if !found && search_root != owner_h {
				bone_h, found = _adm_find_bone_recursive(owner_h, jn)
			}
			if found && bone_h != {} && bone_h != owner_h {
				bone_handles[i] = bone_h
			}
		}

		// Compute model-space bind world matrices in topological order so joints sitting under ANY
		// non-joint ancestor wrapper (`Armature`, `RootNode`, `Skeleton`, `Armature.001`, etc.) convert
		// cleanly into their scene parent's local space without double-applying folded RIGMESH3 transforms!
		actor_tw := engine.transform_world(owner_h)
		actor_world := engine.trs_matrix(actor_tw.position, actor_tw.rotation, actor_tw.scale)
		world_mats := make([]matrix[4, 4]f32, j_count, context.temp_allocator)
		use_topo := len(skel.topo_order) == j_count
		for step in 0 ..< j_count {
			i := int(skel.topo_order[step]) if use_topo else step
			if i < 0 || i >= j_count do continue
			p_idx := int(skel.parent_indices[i]) if i < len(skel.parent_indices) else -1
			local_m := engine.trs_matrix(skel.rest_local_pos[i], skel.rest_local_rot[i], skel.rest_local_scale[i])
			world_mats[i] = (actor_world if p_idx < 0 else world_mats[p_idx]) * local_m

			bone_h := bone_handles[i]
			if bone_h == {} || bone_h == owner_h do continue
			bt := engine.pool_get(&w.transforms, engine.Handle(bone_h))
			if bt == nil || bt.parent.handle == {} do continue

			expected_parent := owner_h if p_idx < 0 else bone_handles[p_idx]
			scene_parent := engine.Transform_Handle(bt.parent.handle)
			is_folded_parent := (p_idx < 0 && scene_parent != owner_h) ||
				(p_idx >= 0 && (expected_parent == {} || scene_parent != expected_parent))
			if !is_folded_parent {
				bt.position = skel.rest_local_pos[i]
				bt.rotation = skel.rest_local_rot[i]
				bt.scale    = skel.rest_local_scale[i]
			} else if engine.pool_valid(&w.transforms, engine.Handle(scene_parent)) {
				ptw := engine.transform_world(scene_parent)
				pw := engine.trs_matrix(ptw.position, ptw.rotation, ptw.scale)
				if abs(linalg.determinant(pw)) > 1e-12 {
					bt.position, bt.rotation, bt.scale = engine.trs_decompose(linalg.matrix4_inverse(pw) * world_mats[i])
				} else {
					bt.position = skel.rest_local_pos[i]
					bt.rotation = skel.rest_local_rot[i]
					bt.scale    = skel.rest_local_scale[i]
				}
			}
			engine.wg_mark_transform_dirty(engine.Handle(bone_h))
		}
	}

	adm.bound_ready = false
	adm.posed_frame = max(u64)

	target_rig := rig
	if target_rig == nil && ot != nil && ot.parent.handle != {} {
		_, prig := engine.transform_get_comp(engine.Transform_Handle(ot.parent.handle), ControlRig)
		target_rig = prig
	}
	if target_rig != nil {
		// Re-capture authentic rest pose while bones are in their restored glTF bind transforms
		skeleton_bind_humanoid(&target_rig.bones, target_rig.owner)
		control_rig_sync_from_skeleton(target_rig)
	}
	if _, hpd := engine.transform_get_comp(owner_h, HandPoseDriver); hpd != nil {
		hand_pose_driver_rebind(hpd)
	} else if target_rig != nil {
		if _, phpd := engine.transform_get_comp(target_rig.owner, HandPoseDriver); phpd != nil {
			hand_pose_driver_rebind(phpd)
		}
	}

	if s := engine.sm_scene_get_active(); s != nil {
		s.dirty = true
	}
}

@(private = "file")
_adm_on_mesh_reimported :: proc(guid: engine.Asset_GUID) {
	w := engine.ctx_world()
	if w == nil do return
	pool := armature_deformed_meshes(w)
	if pool == nil do return
	it := engine.pool_iterator(pool)
	for adm, _ in engine.pool_next(&it) {
		resolved_guid, _, has_ref := armature_resolve_mesh_ref(adm)
		if adm.bound_guid != guid && adm.mesh != guid && (!has_ref || resolved_guid != guid) do continue
		if adm.gpu.index_count > 0 || adm.gpu.mesh.vbuf != nil {
			gfx.dynamic_mesh_destroy(&adm.gpu)
		}
		gfx.skinned_mesh_destroy(&adm.gpu_skinned)
		if adm.custom_skin_gpu.bind != nil {
			gfx.skin_source_destroy(&adm.custom_skin_gpu)
		}
		if adm.gpu_wire.ibuf != nil {
			gfx.dynamic_mesh_destroy_wire_indices(&adm.gpu_wire)
		}
		clear(&adm.posed)
		adm.bound_ready = false
		adm.using_gpu_skin = false
		adm.posed_ok = false
		adm.posed_frame = max(u64)
		if _, rig := engine.transform_get_comp(adm.owner, ControlRig); rig != nil {
			rig.bones.bound = false
		}
		if _, hpd := engine.transform_get_comp(adm.owner, HandPoseDriver); hpd != nil {
			hpd.left_calib.bound = false
			hpd.right_calib.bound = false
		}
	}
	// Also invalidate ControlRig / HandPoseDriver on characters using plain SkinnedMeshRenderer / MeshFilter.
	_entity_uses_mesh_guid :: proc(w: ^engine.World, ent: engine.Transform_Handle, guid: engine.Asset_GUID) -> bool {
		if ent == {} || !engine.pool_valid(&w.transforms, engine.Handle(ent)) do return false
		if _, smr := engine.transform_get_comp(ent, engine.SkinnedMeshRenderer); smr != nil && smr.bound_guid == guid do return true
		if _, mf := engine.transform_get_comp(ent, engine.MeshFilter); mf != nil && mf.mesh.guid == guid do return true
		if t := engine.pool_get(&w.transforms, engine.Handle(ent)); t != nil {
			for ch in t.children {
				ch_h := engine.Transform_Handle(ch.handle)
				if _, smr := engine.transform_get_comp(ch_h, engine.SkinnedMeshRenderer); smr != nil && smr.bound_guid == guid do return true
				if _, mf := engine.transform_get_comp(ch_h, engine.MeshFilter); mf != nil && mf.mesh.guid == guid do return true
			}
		}
		return false
	}
	if rpool := control_rigs(w); rpool != nil {
		rit := engine.pool_iterator(rpool)
		for rig, _ in engine.pool_next(&rit) {
			if _entity_uses_mesh_guid(w, rig.owner, guid) {
				rig.bones.bound = false
			}
		}
	}
	if hpool := hand_pose_drivers(w); hpool != nil {
		hit := engine.pool_iterator(hpool)
		for hpd, _ in engine.pool_next(&hit) {
			if _entity_uses_mesh_guid(w, hpd.owner, guid) {
				hpd.left_calib.bound = false
				hpd.right_calib.bound = false
			}
		}
	}
}

@(private = "file")
_adm_ensure_reimport_hook :: proc() {
	@(static) hooked := false
	if !hooked {
		hooked = true
		engine.asset_pipeline_add_reimport_hook(_adm_on_mesh_reimported)
	}
}

// Collector registered into engine.render_register_collector
@(phase={key=engine.Phase.ImportersInit, order=3})
armature_deformed_mesh_package_init :: proc() {
	@(static) done := false
	if done do return
	done = true
	engine.render_register_collector(_collect_armature_deformed_meshes)
	_adm_ensure_reimport_hook()
}

// Gameplay-phase Ghoul CSG damage & dismemberment sync (runs ONCE per simulation tick
// AFTER physics_interpolate_update at order=1000 so Ghoul skinning has zero 1-frame lag).
@(update={order=1050})
_armature_deformed_mesh_ghoul_update :: proc(dt: f32) {
	_ = dt
	w := engine.ctx_world()
	if w == nil do return
	pool := armature_deformed_meshes(w)
	if pool == nil || pool.count == 0 do return
	it := engine.pool_iterator(pool)
	for adm, _ in engine.pool_next(&it) {
		if !adm.enabled do continue
		owner_h := engine.Transform_Handle(adm.owner)
		if !engine.pool_valid(&w.transforms, engine.Handle(owner_h)) do continue
		if !engine.transform_active_in_hierarchy(adm.owner) do continue
		mesh_guid := adm.mesh
		part: i32 = 0
		if engine.asset_guid_is_empty(mesh_guid) {
			_, mf := engine.transform_get_comp(owner_h, engine.MeshFilter)
			if mf != nil && !engine.asset_guid_is_empty(mf.mesh.guid) {
				mesh_guid = mf.mesh.guid
				if p, ok := engine.mesh_filter_part(mf); ok do part = p
			}
		}
		if engine.asset_guid_is_empty(mesh_guid) do continue
		mesh, mesh_ok := engine.mesh_load(mesh_guid, part)
		if !mesh_ok || !engine.mesh_is_skinned(mesh) do continue
		if adm.bound_ready && !_adm_joints_alive(adm) do adm.bound_ready = false
		if !_adm_bind(adm, mesh, mesh_guid, part, owner_h) do continue
		if !_adm_has_any_joint_csg(adm, w) && !adm.ghoul_active do continue
		_adm_skin_pose(adm, mesh, owner_h, allow_world_mutations = true)
		adm.posed_frame = gfx.frame_index
	}
}

@(private = "file")
_collect_armature_deformed_meshes :: proc(view: engine.Render_View, out: ^[dynamic]engine.Render_Command) {
	w := engine.ctx_world()
	if w == nil do return

	it := engine.pool_iterator(armature_deformed_meshes(w))
	for adm, _ in engine.pool_next(&it) {
		if !adm.enabled do continue
		owner_h := engine.Transform_Handle(adm.owner)
		t := engine.pool_get(&w.transforms, engine.Handle(owner_h))
		if t == nil || !engine.transform_active_in_hierarchy(adm.owner) do continue
		if t.render_layer & view.layer_mask == 0 do continue

		// Determine mesh GUID & part
		mesh_guid := adm.mesh
		part: i32 = 0
		if engine.asset_guid_is_empty(mesh_guid) {
			// Fallback: check sibling MeshFilter on the same entity
			_, mf := engine.transform_get_comp(owner_h, engine.MeshFilter)
			if mf != nil && !engine.asset_guid_is_empty(mf.mesh.guid) {
				mesh_guid = mf.mesh.guid
				if p, ok := engine.mesh_filter_part(mf); ok do part = p
			}
		}

		if engine.asset_guid_is_empty(mesh_guid) do continue

		mesh, mesh_ok := engine.mesh_load(mesh_guid, part)
		if !mesh_ok do continue

		is_mesh_skinned := engine.mesh_is_skinned(mesh)
		adm.is_skinned = is_mesh_skinned

		// 1. Static Mesh Branch (armor, weapon, prop, or unrigged model)
		if !is_mesh_skinned {
			if adm.bound_ready || len(adm.joints) > 0 || len(adm.posed) > 0 {
				adm.bound_ready = false
				adm.bound_guid  = {}
				adm.bound_part  = -1
				adm.posed_ok    = false
				clear(&adm.joints)
				clear(&adm.posed)
				clear(&adm.last_palette)
			}
			if !adm.allow_static_mesh do continue

			actor_tw := engine.transform_world(owner_h)
			model_mat := engine.trs_matrix(actor_tw.position, actor_tw.rotation, actor_tw.scale)

			// If a root_bone is explicitly set, attach to that bone instead
			if adm.root_bone.handle != {} && engine.pool_valid(&w.transforms, adm.root_bone.handle) {
				bone_tw := engine.transform_world(engine.Transform_Handle(adm.root_bone.handle))
				model_mat = engine.trs_matrix(bone_tw.position, bone_tw.rotation, bone_tw.scale)
			}

			append(out, engine.Render_Command{
				owner   = owner_h,
				variant = engine.Draw_Mesh{
					mesh      = mesh_guid,
					part      = part,
					materials = adm.materials[:],
					model     = model_mat,
					no_shadow = !adm.cast_shadows,
				},
			})
			continue
		}

		// 2. Skinned Mesh Branch
		if adm.bound_ready && !_adm_joints_alive(adm) {
			adm.bound_ready = false
		}

		if !_adm_bind(adm, mesh, mesh_guid, part, owner_h) do continue

		if adm.posed_frame != gfx.frame_index {
			_adm_skin_pose(adm, mesh, owner_h)
			adm.posed_frame = gfx.frame_index
		}
		if adm.posed_ok && !engine.render_view_frustum_test_aabb(view, adm.posed_min, adm.posed_max, linalg.MATRIX4F32_IDENTITY) {
			continue
		}

		active_mesh := &adm.gpu_skinned.mesh if adm.using_gpu_skin else &adm.gpu.mesh

		// Hardware wireframe overlay: lazily created only when weight painting/heatmap wireframe is active
		wire_mesh_ptr: ^gfx.Mesh = nil
		wire_col := [4]f32{0, 0, 0, 0}
		is_heatmap := ((show_bone_weights_heatmap && active_heatmap_joint_idx >= 0) || weight_painting_active) && heatmap_shading_unlit
		if show_mesh_wireframe && (weight_painting_active || show_bone_weights_heatmap) && active_mesh.vbuf != nil {
			if adm.gpu_wire.ibuf == nil && len(mesh.bind_indices) > 0 {
				adm.gpu_wire = gfx.dynamic_mesh_create_wire_indices(mesh.bind_indices, active_mesh.vbuf)
			}
			if adm.gpu_wire.index_count > 0 && adm.gpu_wire.ibuf != nil {
				adm.gpu_wire.vbuf        = active_mesh.vbuf
				adm.gpu_wire.base_vertex = active_mesh.base_vertex
				wire_mesh_ptr = &adm.gpu_wire
				wire_col = wireframe_overlay_color
			}
		}

		// Draw deformed mesh (or procedural Ghoul-clipped mesh when sliced/blasted/boolean-cut!)
		use_ghoul_mesh := adm.ghoul_active && !is_heatmap && !engine.asset_guid_is_empty(adm.ghoul_clipped_guid) && engine.mesh_is_cached(adm.ghoul_clipped_guid)
		draw_mats := adm.materials[:]
		if use_ghoul_mesh && !engine.asset_guid_is_empty(adm.ghoul_cut_material_guid) {
			sub_n := max(len(mesh.submeshes), 1)
			ext_mats := make([]engine.Asset_GUID, sub_n + 1, context.temp_allocator)
			copy(ext_mats[:min(len(adm.materials), sub_n)], adm.materials[:])
			ext_mats[sub_n] = adm.ghoul_cut_material_guid
			draw_mats = ext_mats
		}
		append(out, engine.Render_Command{
			owner   = owner_h,
			variant = engine.Draw_Mesh{
				mesh             = adm.ghoul_clipped_guid if use_ghoul_mesh else mesh_guid,
				part             = 0 if use_ghoul_mesh else part,
				materials        = draw_mats,
				model            = linalg.MATRIX4F32_IDENTITY,
				skinned          = nil if use_ghoul_mesh else active_mesh,
				wire_mesh        = nil if use_ghoul_mesh else wire_mesh_ptr,
				wire_color       = wire_col,
				unlit_heatmap    = is_heatmap,
				no_shadow        = !adm.cast_shadows,
				has_world_bounds = adm.posed_ok,
				world_bounds_min = adm.posed_min,
				world_bounds_max = adm.posed_max,
			},
		})
	}
}

@(private = "file")
_make_adm_ghoul_guid :: proc(tH: engine.Transform_Handle) -> engine.Asset_GUID {
	raw: [16]u8
	h_bits := transmute(u64)tH
	raw[0] = 0x47 // 'G'
	raw[1] = 0x48 // 'H'
	raw[2] = 0x4F // 'O'
	raw[3] = 0x55 // 'U'
	for i in 0 ..< 8 {
		raw[4 + i] = u8((h_bits >> (uint(i) * 8)) & 0xFF)
	}
	raw[12] = 0x99
	return engine.Asset_GUID(raw)
}

@(private = "file")
_adm_joints_alive :: proc(adm: ^ArmatureDeformedMesh) -> bool {
	w := engine.ctx_world()
	if w == nil do return false
	for h in adm.joints {
		if h == {} do continue
		if !engine.pool_valid(&w.transforms, engine.Handle(h)) do return false
	}
	return true
}

@(private = "file")
_adm_find_bone_recursive :: proc(root: engine.Transform_Handle, name: string) -> (engine.Transform_Handle, bool) {
	return skeleton_find_bone_by_name(root, name)
}

@(private = "file")
_adm_bind :: proc(adm: ^ArmatureDeformedMesh, mesh: ^engine.Mesh, guid: engine.Asset_GUID, part: i32, owner: engine.Transform_Handle) -> bool {
	w := engine.ctx_world()
	if w == nil do return false

	// Resolve search root:
	// Priority 1: adm.root_bone
	// Priority 2: ControlRig search root (if ControlRig exists on owner or parent)
	// Priority 3: Parent transform (standard glTF layout where armature is sibling)
	// Priority 4: Owner transform
	root := owner
	if adm.root_bone.handle != {} && engine.pool_valid(&w.transforms, adm.root_bone.handle) {
		root = engine.Transform_Handle(adm.root_bone.handle)
	} else {
		// Look for ControlRig on owner
		_, rig := engine.transform_get_comp(owner, ControlRig)
		if rig != nil && rig.bones.search_root != {} {
			root = rig.bones.search_root
		} else {
			ot := engine.pool_get(&w.transforms, engine.Handle(owner))
			if ot != nil && ot.parent.handle != {} {
				parent_h := engine.Transform_Handle(ot.parent.handle)
				pt := engine.pool_get(&w.transforms, engine.Handle(parent_h))
				if pt != nil && pt.parent.handle != {} {
					// Also check parent for ControlRig
					_, prig := engine.transform_get_comp(parent_h, ControlRig)
					if prig != nil && prig.bones.search_root != {} {
						root = prig.bones.search_root
					} else {
						root = parent_h
					}
				}
			}
		}
	}

	_adm_ensure_reimport_hook()
	gpu_ibuf_ok := gfx.device() == nil || adm.gpu_skinned.vbuf == nil ||
		(adm.gpu_skinned.mesh.ibuf == mesh.gpu.ibuf && adm.gpu_skinned.vertex_count == mesh.skin_gpu.vertex_count && adm.gpu_skinned.mesh.index_count == mesh.gpu.index_count)
	if adm.bound_ready && adm.bound_guid == guid && adm.bound_part == part && adm.bound_root == root && gpu_ibuf_ok {
		return true
	}

	if adm.gpu.index_count > 0 || adm.gpu.mesh.vbuf != nil {
		gfx.dynamic_mesh_destroy(&adm.gpu)
	}
	if adm.gpu_skinned.vbuf != nil || adm.gpu_skinned.index_count > 0 {
		gfx.skinned_mesh_destroy(&adm.gpu_skinned)
	}
	if adm.custom_skin_gpu.bind != nil {
		gfx.skin_source_destroy(&adm.custom_skin_gpu)
	}
	if adm.gpu_wire.ibuf != nil {
		gfx.dynamic_mesh_destroy_wire_indices(&adm.gpu_wire)
	}
	adm.bound_ready = false
	adm.posed_frame = max(u64)
	adm.posed_ok = false
	adm.using_gpu_skin = false

	if adm.joints == nil do adm.joints = make([dynamic]engine.Transform_Handle)
	clear(&adm.joints)

	missing := 0
	for name in mesh.joint_names {
		h, ok := _adm_find_bone_recursive(root, name)
		if !ok do missing += 1
		append(&adm.joints, h)
	}
	for name in adm.custom_joint_names {
		h, ok := _adm_find_bone_recursive(root, name)
		if !ok do missing += 1
		append(&adm.joints, h)
	}
	armature_sync_custom_inverse_binds(adm)

	indices := mesh.bind_indices
	if len(indices) == 0 do return false

	total_joints := len(mesh.inverse_binds) + len(adm.custom_inverse_binds)
	if gfx.device() != nil && mesh.skin_gpu.bind != nil && mesh.gpu.ibuf != nil {
		adm.gpu_skinned = gfx.skinned_mesh_create(
			int(mesh.skin_gpu.vertex_count),
			max(total_joints, 1),
			mesh.gpu.ibuf,
			mesh.gpu.index_count,
		)
	}
	adm.custom_skin_dirty = len(adm.custom_skin) == len(mesh.bind_vertices)

	adm.bound_guid = guid
	adm.bound_part = part
	adm.bound_root = root
	adm.bound_ready = true
	return true
}

@(private = "file")
_adm_has_any_joint_csg :: proc(adm: ^ArmatureDeformedMesh, w: ^engine.World) -> bool {
	if adm == nil || w == nil do return false
	for jh in adm.joints {
		if jh == {} || !engine.pool_valid(&w.transforms, engine.Handle(jh)) do continue
		if _, vol := engine.transform_get_comp(jh, cad_csg.CSGVolume); vol != nil && vol.enabled {
			return true
		}
	}
	return false
}

@(private = "file")
_adm_skin_pose :: proc(adm: ^ArmatureDeformedMesh, mesh: ^engine.Mesh, owner: engine.Transform_Handle, allow_world_mutations := false, force_cpu := false) {
	w := engine.ctx_world()
	if w == nil do return

	actor_tw := engine.transform_world(owner)
	actor_m := engine.trs_matrix(actor_tw.position, actor_tw.rotation, actor_tw.scale)

	armature_sync_custom_inverse_binds(adm)

	total_joints := len(mesh.inverse_binds) + len(adm.custom_inverse_binds)
	palette := make([]matrix[4, 4]f32, total_joints, context.temp_allocator)
	for j in 0 ..< total_joints {
		inv_bind: matrix[4, 4]f32
		if j < len(mesh.inverse_binds) {
			inv_bind = mesh.inverse_binds[j]
		} else {
			inv_bind = adm.custom_inverse_binds[j - len(mesh.inverse_binds)]
		}
		palette[j] = linalg.MATRIX4F32_IDENTITY
		if j >= len(adm.joints) do continue
		h := adm.joints[j]
		if h == {} || !engine.pool_valid(&w.transforms, engine.Handle(h)) {
			// If joint is missing and anchor_to_actor is true:
			// In bind pose, bone_transform * inverse_bind = IDENTITY.
			// Transforming that rest pose by actor_m gives actor_m * IDENTITY = actor_m.
			if adm.anchor_to_actor {
				palette[j] = actor_m
			} else {
				palette[j] = linalg.MATRIX4F32_IDENTITY
			}
			continue
		}
		tw := engine.transform_world(h)
		if math.is_nan(tw.position.x) || math.is_nan(tw.position.y) || math.is_nan(tw.position.z) ||
		   math.is_nan(tw.rotation.x) || math.is_nan(tw.rotation.y) || math.is_nan(tw.rotation.z) || math.is_nan(tw.rotation.w) {
			if adm.anchor_to_actor {
				palette[j] = actor_m
			} else {
				palette[j] = linalg.MATRIX4F32_IDENTITY
			}
			continue
		}
		palette[j] = engine.trs_matrix(tw.position, tw.rotation, tw.scale) * inv_bind
	}

	// HIGH-EFFICIENCY POSE CACHING: Skip vertex recalculation and PCIe GPU upload
	// if bone transforms and skinning parameters haven't changed!
	palette_changed := (len(adm.last_palette) != total_joints)
	if !palette_changed {
		for j in 0 ..< total_joints {
			if palette[j] != adm.last_palette[j] {
				palette_changed = true
				break
			}
		}
	}

	is_heatmap_active := (show_bone_weights_heatmap || weight_painting_active) && active_heatmap_joint_idx >= 0
	heatmap_changed := (adm.last_heatmap_idx != active_heatmap_joint_idx) || (adm.last_heatmap_show != is_heatmap_active)
	skin_changed := (len(adm.custom_skin) != adm.last_skin_count) || adm.custom_skin_dirty
	force_recompute := (adm.posed_frame == max(u64))
	need_ghoul_scan := _adm_has_any_joint_csg(adm, w) || adm.ghoul_active

	_requeue_idle_gpu_skin :: proc(adm: ^ArmatureDeformedMesh, mesh: ^engine.Mesh, palette: []matrix[4, 4]f32) {
		// Shared GPU skinning pool cycles per frame (`cycle = true`); re-queue the cached
		// palette onto this frame's slice so idle meshes never alias or reference freed pools.
		if adm.using_gpu_skin && gfx.device() != nil && adm.gpu_skinned.vbuf != nil && adm.gpu_skinned.queued_frame != gfx.frame_index {
			src := (len(adm.custom_skin) == len(mesh.bind_vertices) && adm.custom_skin_gpu.bind != nil) ? adm.custom_skin_gpu : mesh.skin_gpu
			if src.bind != nil {
				gfx.skinned_mesh_pose(&adm.gpu_skinned, src, palette)
			}
		}
	}

	if !palette_changed && !heatmap_changed && !skin_changed && !force_cpu && !force_recompute && !need_ghoul_scan && adm.posed_ok {
		_requeue_idle_gpu_skin(adm, mesh, palette)
		return
	}

	// Check for bone-attached Ghoul CSG wounds, Clip Plane slices, and Mesh Boolean cuts!
	bone_world_hulls: [][dynamic]cad_csg.CSG_Convex
	joint_damaged:    []bool
	joint_severed:    []bool
	ghoul_sig:        u64 = 0
	any_joint_damaged := false
	cut_mat_override: engine.Asset_GUID = {}

	if need_ghoul_scan {
		bone_world_hulls = make([][dynamic]cad_csg.CSG_Convex, total_joints, context.temp_allocator)
		joint_damaged    = make([]bool, total_joints, context.temp_allocator)
		joint_severed    = make([]bool, total_joints, context.temp_allocator)
		is_trunk_bone   := make([]bool, total_joints, context.temp_allocator)

	// Identify core torso/trunk bones (`Hips`, `Pelvis`, `Spine`, `Chest`, `Torso`, `Root`)
	// so slicing or blasting the pelvis/spine carves a wound gash without deleting the entire upper body!
	for j in 0 ..< min(total_joints, len(adm.joints)) {
		jh := adm.joints[j]
		if jh == {} || !engine.pool_valid(&w.transforms, engine.Handle(jh)) do continue
		jt := engine.pool_get(&w.transforms, engine.Handle(jh))
		if jt == nil do continue

		// Check if `jh` has any parent inside `adm.joints`
		has_joint_parent := false
		curr_p := jt.parent.handle
		for step in 0 ..< 4 {
			if curr_p == {} do break
			ph := engine.Transform_Handle(curr_p)
			for cand_i in 0 ..< min(total_joints, len(adm.joints)) {
				if adm.joints[cand_i] == ph {
					has_joint_parent = true
					break
				}
			}
			if has_joint_parent do break
			pt := engine.pool_get(&w.transforms, curr_p)
			if pt == nil do break
			curr_p = pt.parent.handle
			_ = step
		}

		if !has_joint_parent {
			is_trunk_bone[j] = true
		} else if len(jt.name) > 0 {
			lower_n := strings.to_lower(jt.name, context.temp_allocator)
			if (strings.contains(lower_n, "hip") || strings.contains(lower_n, "pelvis") ||
			    strings.contains(lower_n, "spine") || strings.contains(lower_n, "chest") ||
			    strings.contains(lower_n, "torso") || strings.contains(lower_n, "abdomen") ||
			    strings.contains(lower_n, "waist") || strings.contains(lower_n, "root")) &&
			   !strings.contains(lower_n, "leg") && !strings.contains(lower_n, "thigh") &&
			   !strings.contains(lower_n, "arm") && !strings.contains(lower_n, "shoulder") {
				is_trunk_bone[j] = true
			}
		}
	}

	for j in 0 ..< min(total_joints, len(adm.joints)) {
		jh := adm.joints[j]
		if jh == {} || !engine.pool_valid(&w.transforms, engine.Handle(jh)) do continue
		_, vol := engine.transform_get_comp(jh, cad_csg.CSGVolume)
		if vol == nil || !vol.enabled do continue
		if .Compiled not_in vol.runtime_flags {
			if allow_world_mutations {
				cad_csg.csg_volume_rebuild(vol)
			} else {
				continue
			}
		}

		// Gather surviving local hulls from `vol.chunks` (or fallback to `vol.runtime_hulls`)
		local_hulls := make([dynamic]cad_csg.CSG_Convex, 0, 8, context.temp_allocator)
		for _, ch in vol.chunks {
			if ch == nil do continue
			for h in ch.destructible_hulls {
				if len(h.planes) >= 4 do append(&local_hulls, h)
			}
			for h in ch.indestructible_hulls {
				if len(h.planes) >= 4 do append(&local_hulls, h)
			}
		}
		if len(local_hulls) == 0 && len(vol.runtime_hulls) > 0 && len(vol.chunks) == 0 {
			for h in vol.runtime_hulls {
				if len(h.planes) >= 4 do append(&local_hulls, h)
			}
		}

		is_cut := len(vol.recorded_blasts) > 0 || len(vol.brushes) > 0 || len(local_hulls) != 1
		ghoul_sig = (ghoul_sig ~ u64(j * 131 + len(local_hulls) * 17 + len(vol.recorded_blasts) * 31)) * 1099511628211
		for lh, hi in local_hulls {
			ghoul_sig = (ghoul_sig ~ u64(len(lh.planes) + hi * 7)) * 1099511628211
			ghoul_sig ~= u64(transmute(u32)lh.aabb_min.x) ~ (u64(transmute(u32)lh.aabb_max.y) << 16)
			for p in lh.planes {
				if p.mat_slot >= 1 || !p.uv_lock_brush {
					is_cut = true
				}
			}
		}
		if !is_cut do continue

		if !engine.asset_guid_is_empty(vol.faker_cut_material_guid) {
			cut_mat_override = vol.faker_cut_material_guid
			raw_cm := transmute([2]u64)vol.faker_cut_material_guid
			ghoul_sig = (ghoul_sig ~ raw_cm[0] ~ raw_cm[1]) * 1099511628211
		}
		joint_damaged[j]  = true
		any_joint_damaged = true

		// Proximal Joint `{0, 0, 0}` Connectivity Filter (for appendicular limbs only):
		// Keep ONLY the convex hulls of limb bone `j` that remain connected (directly or via `convex_touches`)
		// to bone `j`'s proximal joint origin `{0, 0, 0}` (where bone `j` attaches to its parent bone!).
		// Trunk bones (`Hips`, `Pelvis`, `Spine`, `Chest`) are exempt so slicing the pelvis never deletes the torso!
		if !is_trunk_bone[j] && len(local_hulls) > 1 {
			btw := engine.transform_world(jh)
			bone_scale := max(max(abs(btw.scale.x), abs(btw.scale.y)), abs(btw.scale.z))
			inv_s := f32(1.0) / max(bone_scale, f32(1e-4))
			n_lh := len(local_hulls)
			keep_lh := make([]bool, n_lh, context.temp_allocator)
			bfs_q   := make([dynamic]int, 0, n_lh, context.temp_allocator)

			for lh, hi in local_hulls {
				in_root := true
				for p in lh.planes {
					tol_r: f32 = (0.035 if (!p.uv_lock_brush || p.mat_slot >= 1) else 0.095) * inv_s
					// Distance from origin `{0,0,0}` to plane: `dot(n, 0) - d = -p.dist`
					if -p.dist > tol_r {
						in_root = false
						break
					}
				}
				if in_root {
					keep_lh[hi] = true
					append(&bfs_q, hi)
				}
			}

			if len(bfs_q) > 0 {
				head := 0
				for head < len(bfs_q) {
					curr := bfs_q[head]
					head += 1
					for nj in 0 ..< n_lh {
						if keep_lh[nj] do continue
						if cad_csg.convex_touches(local_hulls[curr], local_hulls[nj], 0.025 * inv_s) {
							keep_lh[nj] = true
							append(&bfs_q, nj)
						}
					}
				}

				pruned_hulls := make([dynamic]cad_csg.CSG_Convex, 0, len(bfs_q), context.temp_allocator)
				pruned_any   := false
				for lh, hi in local_hulls {
					if keep_lh[hi] {
						append(&pruned_hulls, lh)
					} else {
						pruned_any = true
					}
				}
				local_hulls = pruned_hulls

				// Also purge disconnected distal hulls from `vol.chunks` during simulation update (never inside render collection!)
				if pruned_any && allow_world_mutations {
					for _, ch in vol.chunks {
						if ch == nil do continue
						for hi := len(ch.destructible_hulls) - 1; hi >= 0; hi -= 1 {
							dh := ch.destructible_hulls[hi]
							still_kept := false
							for kh in local_hulls {
								if linalg.length2(dh.centroid - kh.centroid) < 1e-4 {
									still_kept = true
									break
								}
							}
							if !still_kept {
								cad_csg.convex_destroy(&ch.destructible_hulls[hi])
								ordered_remove(&ch.destructible_hulls, hi)
								ch.dirty_physics = true
								ch.dirty_gpu     = true
							}
						}
					}
					cad_csg.csg_volume_sync_colliders_only(vol)
				}
			}
		}

		if len(local_hulls) == 0 {
			joint_severed[j] = true
			continue
		}

		// Transform `local_hulls` of bone `j` into World Space so skin triangles & child joints can be clipped directly!
		jtw := engine.transform_world(jh)
		sc := jtw.scale
		for ax in 0 ..< 3 do if abs(sc[ax]) < 1e-4 do sc[ax] = 1.0
		j_scale := max(max(abs(sc.x), abs(sc.y)), abs(sc.z))
		j_min_ext := 0.003 * max(j_scale, f32(1e-3))
		j_model := engine.trs_matrix(jtw.position, jtw.rotation, sc)
		j_inv_t := linalg.transpose(linalg.inverse(j_model))

		w_hulls := make([dynamic]cad_csg.CSG_Convex, 0, len(local_hulls), context.temp_allocator)
		for lh in local_hulls {
			wh := cad_csg.CSG_Convex{
				planes   = make([dynamic]cad_csg.CSG_Plane, 0, len(lh.planes), context.temp_allocator),
				anchored = lh.anchored,
				brush_id = lh.brush_id,
			}
			for p in lh.planes {
				pt_l := p.normal * p.dist
				pt_w := (j_model * [4]f32{pt_l.x, pt_l.y, pt_l.z, 1.0}).xyz
				n_w  := linalg.normalize0((j_inv_t * [4]f32{p.normal.x, p.normal.y, p.normal.z, 0.0}).xyz)
				if linalg.length2(n_w) < 0.25 do n_w = p.normal
				wp := p
				wp.normal = n_w
				wp.dist   = linalg.dot(n_w, pt_w)
				append(&wh.planes, wp)
			}
			if cad_csg.convex_rebuild_bounds_and_prune(&wh, prune_redundant = false, min_extent = j_min_ext) {
				append(&w_hulls, wh)
			}
		}
		bone_world_hulls[j] = w_hulls
		if len(w_hulls) == 0 {
			joint_severed[j] = true
		}
	}

	// Propagate limb dismemberment down the bone hierarchy:
	// 1) If ancestor bone `p_idx` is severed, child limb bone `j` is severed.
	// 2) If ancestor bone `p_idx` was sliced/blasted (`joint_damaged[p_idx]`) such that child limb bone `j`'s joint origin
	//    now lies on the cut-away side of `p_idx`'s active cut planes (`!p.uv_lock_brush || p.mat_slot == 1`),
	//    then child limb bone `j` was severed off by the cut on `p_idx`!
	//    Note: We NEVER test uncut outer skin wrapper planes (`p.uv_lock_brush && p.mat_slot == 0`) here, and we
	//    never auto-sever core trunk bones (`Hips`, `Spine`, `Chest`) so slicing the pelvis never deletes the upper body!
	if any_joint_damaged {
		for pass in 0 ..< 8 {
			changed_sev := false
			for j in 0 ..< min(total_joints, len(adm.joints)) {
				if joint_severed[j] || is_trunk_bone[j] do continue
				jh := adm.joints[j]
				if jh == {} || !engine.pool_valid(&w.transforms, engine.Handle(jh)) do continue

				// Walk up `jt.parent` up to 4 ancestor steps to find the closest parent joint in `adm.joints`
				curr_h := jh
				p_idx  := -1
				for _ in 0 ..< 4 {
					ct := engine.pool_get(&w.transforms, engine.Handle(curr_h))
					if ct == nil || ct.parent.handle == {} do break
					parent_h := engine.Transform_Handle(ct.parent.handle)
					for cand_i in 0 ..< min(total_joints, len(adm.joints)) {
						if adm.joints[cand_i] == parent_h {
							p_idx = cand_i
							break
						}
					}
					if p_idx >= 0 do break
					curr_h = parent_h
				}
				if p_idx < 0 do continue

				if joint_severed[p_idx] {
					joint_severed[j] = true
					changed_sev      = true
					continue
				}
				if joint_damaged[p_idx] && !is_trunk_bone[p_idx] {
					j_pos := engine.transform_world(jh).position
					p_tw := engine.transform_world(adm.joints[p_idx])
					p_sc := max(max(abs(p_tw.scale.x), abs(p_tw.scale.y)), abs(p_tw.scale.z))
					cut_tol := 0.025 * max(p_sc, f32(1e-3))
					inside_any := false
					for wh in bone_world_hulls[p_idx] {
						in_h := true
						for p in wh.planes {
							if p.uv_lock_brush && p.mat_slot == 0 do continue
							if linalg.dot(p.normal, j_pos) - p.dist > cut_tol {
								in_h = false
								break
							}
						}
						if in_h {
							inside_any = true
							break
						}
					}
					if !inside_any {
						joint_severed[j] = true
						changed_sev      = true
					}
				}
			}
			if !changed_sev do break
			_ = pass
		}

		// Retire physics colliders & primitive wireframe colliders on all completely severed child bones
		// ONLY during simulation update (never mutating physics/CSG state from the render collector!).
		for j in 0 ..< min(total_joints, len(adm.joints)) {
			if !joint_severed[j] do continue
			jh := adm.joints[j]
			if jh == {} || !engine.pool_valid(&w.transforms, engine.Handle(jh)) do continue
			ghoul_sig = (ghoul_sig ~ u64(j * 997 + 0x5E7E)) * 1099511628211
			if !allow_world_mutations do continue
			if _, vol_s := engine.transform_get_comp(jh, cad_csg.CSGVolume); vol_s != nil {
				for _, ch_s in vol_s.chunks {
					if ch_s == nil do continue
					if len(ch_s.destructible_hulls) > 0 || len(ch_s.indices) > 0 {
						for &dh in ch_s.destructible_hulls do cad_csg.convex_destroy(&dh)
						clear(&ch_s.destructible_hulls)
						clear(&ch_s.verts)
						clear(&ch_s.indices)
						ch_s.dirty_physics = true
						ch_s.dirty_gpu     = true
						cad_csg.csg_volume_sync_colliders_only(vol_s)
					}
				}
			}
			if _, cap_s := engine.transform_get_comp(jh, physics3d.CapsuleCollider); cap_s != nil do cap_s.enabled = false
			if _, box_s := engine.transform_get_comp(jh, physics3d.BoxCollider);     box_s != nil do box_s.enabled = false
			if _, sph_s := engine.transform_get_comp(jh, physics3d.SphereCollider);  sph_s != nil do sph_s.enabled = false
		}
	}
	} // end if need_ghoul_scan

	ghoul_changed := (ghoul_sig != adm.last_ghoul_blast_sig)
	if !palette_changed && !heatmap_changed && !skin_changed && !ghoul_changed && !force_cpu && !force_recompute && adm.posed_ok {
		_requeue_idle_gpu_skin(adm, mesh, palette)
		return
	}

	// Update cached state
	if len(adm.last_palette) != total_joints {
		if adm.last_palette == nil do adm.last_palette = make([dynamic]matrix[4, 4]f32)
		resize(&adm.last_palette, total_joints)
	}
	copy(adm.last_palette[:], palette)
	adm.last_heatmap_idx     = active_heatmap_joint_idx
	adm.last_heatmap_show    = is_heatmap_active
	adm.last_skin_count      = len(adm.custom_skin)
	adm.last_ghoul_blast_sig = ghoul_sig

	// GPU compute skinning fast path (default when not heatmap, Ghoul CSG wounded, or CPU-readback forced)
	if !force_cpu && !is_heatmap_active && !any_joint_damaged && gfx.device() != nil && mesh.skin_gpu.bind != nil {
		if adm.gpu_skinned.vbuf == nil || adm.gpu_skinned.mesh.ibuf != mesh.gpu.ibuf || adm.gpu_skinned.vertex_count != mesh.skin_gpu.vertex_count || adm.gpu_skinned.mesh.index_count != mesh.gpu.index_count || int(adm.gpu_skinned.joint_count) < max(total_joints, 1) {
			gfx.skinned_mesh_destroy(&adm.gpu_skinned)
			if mesh.gpu.ibuf != nil {
				adm.gpu_skinned = gfx.skinned_mesh_create(int(mesh.skin_gpu.vertex_count), max(total_joints, 1), mesh.gpu.ibuf, mesh.gpu.index_count)
			}
		}
		src := mesh.skin_gpu
		if len(adm.custom_skin) == len(mesh.bind_vertices) {
			if adm.custom_skin_dirty || adm.custom_skin_gpu.bind == nil {
				if adm.custom_skin_gpu.bind != nil {
					gfx.skin_source_destroy(&adm.custom_skin_gpu)
				}
				adm.custom_skin_gpu = gfx.skin_source_create(mesh.bind_vertices, adm.custom_skin[:])
				adm.custom_skin_dirty = false
			}
			if adm.custom_skin_gpu.bind != nil {
				src = adm.custom_skin_gpu
			}
		} else {
			adm.custom_skin_dirty = false
		}
		if adm.gpu_skinned.vbuf != nil && src.bind != nil {
			if lo_g, hi_g, ok_g := engine.skinned_mesh_compute_world_bounds(mesh, palette); ok_g {
				adm.posed_min = lo_g
				adm.posed_max = hi_g
				adm.posed_ok  = true
			}
			gfx.skinned_mesh_pose(&adm.gpu_skinned, src, palette)
			adm.using_gpu_skin = true
			adm.ghoul_active   = false
			return
		}
	}

	// CPU fallback (weight heatmaps, active Ghoul CSG wounds, headless tools, or geometry extraction)
	if len(adm.posed) != len(mesh.bind_vertices) {
		if adm.posed == nil do adm.posed = make([dynamic]gfx.Vertex)
		resize(&adm.posed, len(mesh.bind_vertices))
	}
	if gfx.device() != nil && adm.gpu.index_count == 0 && len(mesh.bind_indices) > 0 {
		adm.gpu = gfx.dynamic_mesh_create(len(mesh.bind_vertices), mesh.bind_indices)
	}

	lo := [3]f32{max(f32), max(f32), max(f32)}
	hi := [3]f32{min(f32), min(f32), min(f32)}

	use_custom_skin := len(adm.custom_skin) == len(mesh.bind_vertices)
	if !use_custom_skin && len(mesh.skin) < len(mesh.bind_vertices) do return
	num_palette := len(palette)
	vert_dom_j := make([]int, len(mesh.bind_vertices), context.temp_allocator)

	#no_bounds_check for i in 0 ..< len(mesh.bind_vertices) {
		v := mesh.bind_vertices[i]
		sv := use_custom_skin ? adm.custom_skin[i] : mesh.skin[i]

		c0, c1, c2, c3: [3]f32
		nrm: [3]f32
		total: f32
		dom_j := -1
		dom_w: f32 = 0.0
		bn := v.normal

		for k in 0 ..< 4 {
			wgt := sv.weights[k]
			if wgt <= 0 do continue
			ji := int(sv.joints[k])
			if ji >= num_palette do continue
			if wgt > dom_w {
				dom_w = wgt
				dom_j = ji
			}
			pm := palette[ji]
			m0 := pm[0].xyz
			m1 := pm[1].xyz
			m2 := pm[2].xyz
			c0 += m0 * wgt
			c1 += m1 * wgt
			c2 += m2 * wgt
			c3 += pm[3].xyz * wgt
			// Signed cofactor matrix (matches skin.comp.glsl) for exact non-uniform/mirrored normals
			cf0 := linalg.cross(m1, m2)
			det_sign: f32 = -1.0 if linalg.dot(m0, cf0) < 0.0 else 1.0
			cf1 := linalg.cross(m2, m0)
			cf2 := linalg.cross(m0, m1)
			nrm += (cf0 * bn.x + cf1 * bn.y + cf2 * bn.z) * (wgt * det_sign)
			total += wgt
		}
		vert_dom_j[i] = dom_j

		if total > 0 {
			inv_total := 1.0 / total
			v.position = (c0 * v.position.x + c1 * v.position.y + c2 * v.position.z + c3) * inv_total
			nlen := linalg.length(nrm)
			v.normal = (nrm / nlen) if nlen > 1e-6 else bn
		} else if adm.anchor_to_actor {
			// Vertices without bone weight anchor to the actor's level transform!
			p4 := actor_m * [4]f32{v.position.x, v.position.y, v.position.z, 1}
			v.position = p4.xyz
			m0 := actor_m[0].xyz
			m1 := actor_m[1].xyz
			m2 := actor_m[2].xyz
			cf0 := linalg.cross(m1, m2)
			det_sign: f32 = -1.0 if linalg.dot(m0, cf0) < 0.0 else 1.0
			cf1 := linalg.cross(m2, m0)
			cf2 := linalg.cross(m0, m1)
			an := (cf0 * bn.x + cf1 * bn.y + cf2 * bn.z) * det_sign
			alen := linalg.length(an)
			v.normal = (an / alen) if alen > 1e-6 else bn
		}

		// Weight Heatmap overlay
		if is_heatmap_active {
			wgt: f32 = 0.0
			for k in 0 ..< 4 {
				if int(sv.joints[k]) == active_heatmap_joint_idx {
					wgt = sv.weights[k]
					break
				}
			}
			v.color = bone_weight_to_color(wgt)
		} else {
			v.color = {255, 255, 255, 255}
		}

		adm.posed[i] = v
		lo = {min(lo.x, v.position.x), min(lo.y, v.position.y), min(lo.z, v.position.z)}
		hi = {max(hi.x, v.position.x), max(hi.y, v.position.y), max(hi.z, v.position.z)}
	}

	if len(mesh.bind_vertices) > 0 {
		adm.posed_min = lo
		adm.posed_max = hi
		adm.posed_ok  = true
	}
	adm.using_gpu_skin = false
	if gfx.device() != nil && adm.gpu.index_count > 0 {
		gfx.dynamic_mesh_update(&adm.gpu, adm.posed[:])
	}

	// Build exact Ghoul CSG boolean-clipped & wound-capped procedural mesh when any bone is sliced/blasted/cut!
	if !any_joint_damaged || is_heatmap_active || len(mesh.bind_indices) < 3 {
		adm.ghoul_active = false
		return
	}

	if engine.asset_guid_is_empty(adm.ghoul_clipped_guid) {
		adm.ghoul_clipped_guid = _make_adm_ghoul_guid(owner)
	}

	out_verts := make([dynamic]gfx.Vertex, 0, len(adm.posed) + 256, context.temp_allocator)
	out_inds  := make([dynamic]u32, 0, len(mesh.bind_indices) + 512, context.temp_allocator)
	buf_a     := make([dynamic]gfx.Vertex, 0, 16, context.temp_allocator)
	buf_b     := make([dynamic]gfx.Vertex, 0, 16, context.temp_allocator)
	char_scale := max((linalg.length(actor_m[0].xyz) + linalg.length(actor_m[1].xyz) + linalg.length(actor_m[2].xyz)) / 3.0, f32(1e-4))
	ghoul_aabb_pad  := f32(0.08) * char_scale
	ghoul_plane_eps := max(f32(1e-4) * char_scale, f32(1e-6))
	ghoul_near_band := f32(0.085) * char_scale
	ghoul_cap_pad   := f32(0.004) * char_scale

	// Sutherland-Hodgman 3D vertex polygon clipper against a single half-space plane `(n, d)`
	// Preserves original vertex colors so multi-material white stripes / decals never turn red!
	clip_vert_poly :: proc(in_v: []gfx.Vertex, n: [3]f32, d: f32, out_v: ^[dynamic]gfx.Vertex) {
		clear(out_v)
		m := len(in_v)
		if m < 3 do return
		EPS :: f32(1e-5)
		prev := in_v[m - 1]
		prev_s := linalg.dot(n, prev.position) - d
		for curr in in_v {
			curr_s := linalg.dot(n, curr.position) - d
			if curr_s <= EPS {
				if prev_s > EPS {
					t := clamp(prev_s / (prev_s - curr_s), 0.0, 1.0)
					append(out_v, gfx.Vertex{
						position = linalg.lerp(prev.position, curr.position, t),
						normal   = linalg.normalize0(linalg.lerp(prev.normal, curr.normal, t)),
						uv       = linalg.lerp(prev.uv, curr.uv, t),
						color    = {
							u8(clamp(linalg.lerp(f32(prev.color.r), f32(curr.color.r), t), 0, 255)),
							u8(clamp(linalg.lerp(f32(prev.color.g), f32(curr.color.g), t), 0, 255)),
							u8(clamp(linalg.lerp(f32(prev.color.b), f32(curr.color.b), t), 0, 255)),
							prev.color.a,
						},
					})
				}
				append(out_v, curr)
			} else if prev_s <= EPS {
				t := clamp(prev_s / (prev_s - curr_s), 0.0, 1.0)
				append(out_v, gfx.Vertex{
					position = linalg.lerp(prev.position, curr.position, t),
					normal   = linalg.normalize0(linalg.lerp(prev.normal, curr.normal, t)),
					uv       = linalg.lerp(prev.uv, curr.uv, t),
					color    = {
						u8(clamp(linalg.lerp(f32(prev.color.r), f32(curr.color.r), t), 0, 255)),
						u8(clamp(linalg.lerp(f32(prev.color.g), f32(curr.color.g), t), 0, 255)),
						u8(clamp(linalg.lerp(f32(prev.color.b), f32(curr.color.b), t), 0, 255)),
						prev.color.a,
					},
				})
			}
			prev   = curr
			prev_s = curr_s
		}
	}

	bone_skin_pts := make([][dynamic][3]f32, total_joints, context.temp_allocator)
	for j in 0 ..< total_joints {
		if joint_damaged[j] && !joint_severed[j] {
			bone_skin_pts[j] = make([dynamic][3]f32, 0, 64, context.temp_allocator)
		}
	}

	// Preserve multi-material `mesh.submeshes` 1:1 so `adm.materials[0]` (e.g. red body),
	// `adm.materials[1]` (e.g. white hip stripes/traces), etc. map to their exact original submeshes!
	fallback_sub := [1]engine.Mesh_Submesh{{first_index = 0, index_count = u32(len(mesh.bind_indices))}}
	src_subs := mesh.submeshes[:] if len(mesh.submeshes) > 0 else fallback_sub[:]
	sub_inds := make([][dynamic]u32, len(src_subs), context.temp_allocator)
	for s_i in 0 ..< len(src_subs) {
		sub_inds[s_i] = make([dynamic]u32, 0, int(src_subs[s_i].index_count) + 128, context.temp_allocator)
	}

	for sub, sub_idx in src_subs {
		t_start := int(sub.first_index) / 3
		t_end   := min(int(sub.first_index + sub.index_count) / 3, len(mesh.bind_indices) / 3)
		cur_sub_inds := &sub_inds[sub_idx]

		for t in t_start ..< t_end {
			i0 := mesh.bind_indices[t * 3 + 0]
			i1 := mesh.bind_indices[t * 3 + 1]
			i2 := mesh.bind_indices[t * 3 + 2]
			if int(i0) >= len(adm.posed) || int(i1) >= len(adm.posed) || int(i2) >= len(adm.posed) do continue

			j0 := vert_dom_j[i0]
			j1 := vert_dom_j[i1]
			j2 := vert_dom_j[i2]

			sev0 := j0 >= 0 && j0 < total_joints && joint_severed[j0]
			sev1 := j1 >= 0 && j1 < total_joints && joint_severed[j1]
			sev2 := j2 >= 0 && j2 < total_joints && joint_severed[j2]

			// Discard triangle if all dominant joints are completely severed
			if sev0 && sev1 && sev2 {
				continue
			}

			// Determine if this triangle is influenced by any damaged bone (`dmg_j`)
			dmg_j := -1
			if !sev0 && j0 >= 0 && j0 < total_joints && joint_damaged[j0] do dmg_j = j0
			else if !sev1 && j1 >= 0 && j1 < total_joints && joint_damaged[j1] do dmg_j = j1
			else if !sev2 && j2 >= 0 && j2 < total_joints && joint_damaged[j2] do dmg_j = j2

			if dmg_j < 0 {
				// Check secondary skin weights (`w >= 0.12`) across the 3 vertices so triangles near elbow/knee joints clip cleanly!
				verts_idx := [3]u32{i0, i1, i2}
				outer_w: for vi in verts_idx {
					sv := use_custom_skin ? adm.custom_skin[vi] : mesh.skin[vi]
					for k in 0 ..< 4 {
						if sv.weights[k] < 0.12 do continue
						ji := int(sv.joints[k])
						if ji >= 0 && ji < total_joints && joint_damaged[ji] && !joint_severed[ji] {
							dmg_j = ji
							break outer_w
						}
					}
				}
			}

			if (sev0 || sev1 || sev2) && dmg_j < 0 {
				continue
			}

			v0 := adm.posed[i0]
			v1 := adm.posed[i1]
			v2 := adm.posed[i2]

			if dmg_j < 0 {
				base := u32(len(out_verts))
				append(&out_verts, v0, v1, v2)
				append(cur_sub_inds, base + 0, base + 1, base + 2)
				continue
			}

			// Fast O(1) Unsplit Path: if all 3 vertices `(v0, v1, v2)` lie inside the same surviving hull of `bone_world_hulls[dmg_j]`
			// (with respect to cut planes), emit the original triangle unsplit so multi-material seams stay 100% crisp!
			t_min := linalg.min(v0.position, linalg.min(v1.position, v2.position))
			t_max := linalg.max(v0.position, linalg.max(v1.position, v2.position))

			fully_inside_single_hull := false
			for wh in bone_world_hulls[dmg_j] {
				if !cad_csg.aabb_overlaps(t_min, t_max, wh.aabb_min, wh.aabb_max, ghoul_aabb_pad) do continue
				in_wh := true
				for p in wh.planes {
					if p.uv_lock_brush && p.mat_slot == 0 do continue
					if linalg.dot(p.normal, v0.position) - p.dist > ghoul_plane_eps ||
					   linalg.dot(p.normal, v1.position) - p.dist > ghoul_plane_eps ||
					   linalg.dot(p.normal, v2.position) - p.dist > ghoul_plane_eps {
						in_wh = false
						break
					}
				}
				if in_wh {
					fully_inside_single_hull = true
					break
				}
			}

			if fully_inside_single_hull {
				base := u32(len(out_verts))
				append(&out_verts, v0, v1, v2)
				append(cur_sub_inds, base + 0, base + 1, base + 2)
				append(&bone_skin_pts[dmg_j], v0.position, v1.position, v2.position)
				continue
			}

			// Clip triangle `(v0, v1, v2)` against the surviving convex hulls of `bone_world_hulls[dmg_j]`
			// (only clipping against newly created cut/partition planes `!p.uv_lock_brush` so uncut outer skin is 100% preserved!)
			for wh in bone_world_hulls[dmg_j] {
				if !cad_csg.aabb_overlaps(t_min, t_max, wh.aabb_min, wh.aabb_max, ghoul_aabb_pad) do continue
				clear(&buf_a)
				append(&buf_a, v0, v1, v2)
				for p in wh.planes {
					if p.uv_lock_brush && p.mat_slot == 0 do continue
					clip_vert_poly(buf_a[:], p.normal, p.dist, &buf_b)
					buf_a, buf_b = buf_b, buf_a
					if len(buf_a) < 3 do break
				}
				if len(buf_a) >= 3 {
					base := u32(len(out_verts))
					for cv in buf_a {
						append(&out_verts, cv)
						append(&bone_skin_pts[dmg_j], cv.position)
					}
					for k in 1 ..< u32(len(buf_a) - 1) {
						append(cur_sub_inds, base, base + k, base + k + 1)
					}
				}
			}
		}
	}

	// Emit interior wound cross-section caps / crater walls (`f.mat_slot == 1`) from each damaged bone's surviving hulls,
	// clipped tightly against the 12-direction 2D support polygon of `bone_skin_pts[j]` near the cut plane (just like `.fmesh`!)
	has_custom_cut_mat := !engine.asset_guid_is_empty(cut_mat_override)
	adm.ghoul_cut_material_guid = cut_mat_override
	cap_sub_inds := make([dynamic]u32, 0, 128, context.temp_allocator)
	cap_col := [4]u8{255, 255, 255, 255} if has_custom_cut_mat else [4]u8{148, 22, 22, 255}

	cap_faces := make([dynamic]cad_csg.CSG_Face_Poly, 0, 32, context.temp_allocator)
	cap_poly_a := make([dynamic][3]f32, 0, 16, context.temp_allocator)
	cap_poly_b := make([dynamic][3]f32, 0, 16, context.temp_allocator)

	for j in 0 ..< total_joints {
		if !joint_damaged[j] || joint_severed[j] || len(bone_world_hulls[j]) == 0 do continue
		clear(&cap_faces)
		cad_csg.csg_extract_clean_polygons_from_hulls(bone_world_hulls[j][:], &cap_faces, context.temp_allocator)
		skin_pts_j := bone_skin_pts[j][:]

		for f in cap_faces {
			if f.mat_slot == 0 || len(f.verts) < 3 do continue
			u_ax, v_ax := cad_csg.plane_tangent_basis(f.normal)

			clear(&cap_poly_a)
			append(&cap_poly_a, ..f.verts[:])

			// Clip `cap_poly_a` against the 12-direction 2D support contour of `skin_pts_j` near `f`
			// so the crimson wound cap never protrudes outside the limb's actual skin mesh!
			if len(skin_pts_j) >= 3 {
				f_d := linalg.dot(f.normal, f.verts[0])
				near_cnt := 0
				for sp in skin_pts_j {
					if abs(linalg.dot(f.normal, sp) - f_d) <= ghoul_near_band {
						near_cnt += 1
					}
				}
				use_near := near_cnt >= 3
				for d_i in 0 ..< 12 {
					ang := f32(d_i) * (2.0 * math.PI / 12.0)
					dir_w := linalg.normalize0(u_ax * math.cos(ang) + v_ax * math.sin(ang))
					max_sup: f32 = -1e9
					for sp in skin_pts_j {
						if use_near && abs(linalg.dot(f.normal, sp) - f_d) > ghoul_near_band do continue
						pr := linalg.dot(dir_w, sp)
						if pr > max_sup do max_sup = pr
					}
					if max_sup > -1e8 {
						cad_csg.clip_polygon_by_plane(cap_poly_a[:], cad_csg.CSG_Plane{normal = dir_w, dist = max_sup + ghoul_cap_pad}, &cap_poly_b)
						cap_poly_a, cap_poly_b = cap_poly_b, cap_poly_a
						if len(cap_poly_a) < 3 do break
					}
				}
			}
			if len(cap_poly_a) < 3 do continue

			base := u32(len(out_verts))
			for pt in cap_poly_a {
				append(&out_verts, gfx.Vertex{
					position = pt,
					normal   = f.normal,
					uv       = {linalg.dot(pt, u_ax), linalg.dot(pt, v_ax)},
					color    = cap_col,
				})
			}
			for k in 1 ..< u32(len(cap_poly_a) - 1) {
				if has_custom_cut_mat {
					append(&cap_sub_inds, base, base + k, base + k + 1)
				} else {
					append(&sub_inds[0], base, base + k, base + k + 1)
				}
			}
		}
	}

	out_subs := make([dynamic]engine.Mesh_Submesh, 0, len(src_subs) + 1, context.temp_allocator)
	for s_i in 0 ..< len(src_subs) {
		first_i := u32(len(out_inds))
		cnt_i   := u32(len(sub_inds[s_i]))
		if cnt_i > 0 {
			append(&out_inds, ..sub_inds[s_i][:])
		}
		append(&out_subs, engine.Mesh_Submesh{
			first_index = first_i,
			index_count = cnt_i,
		})
	}
	if has_custom_cut_mat && len(cap_sub_inds) > 0 {
		first_cap := u32(len(out_inds))
		append(&out_inds, ..cap_sub_inds[:])
		append(&out_subs, engine.Mesh_Submesh{
			first_index = first_cap,
			index_count = u32(len(cap_sub_inds)),
		})
	}

	if len(out_verts) >= 3 && len(out_inds) >= 3 {
		engine.mesh_upsert_procedural(adm.ghoul_clipped_guid, out_verts[:], out_inds[:], out_subs[:], keep_cpu_buffers = false)
		adm.ghoul_active = true
	} else {
		adm.ghoul_active = false
	}
}

// --- BONE WEIGHT HEATMAP & RIG EXPANSION AUTHORING ---

show_bone_weights_heatmap: bool
active_heatmap_joint_idx:  int = -1
active_heatmap_bone_h:     engine.Transform_Handle
show_mesh_wireframe:       bool = true
wireframe_overlay_color:   [4]f32 = {0.08, 0.08, 0.12, 0.28} // Refined, non-obscuring topological wireframe (Blender style)
heatmap_shading_unlit:     bool = true                       // 100% emissive flat shading prevents lighting/textures from darkening heatmap colors
weight_painting_active:    bool

bone_weight_to_color :: proc(w: f32) -> [4]u8 {
	if w <= 0.001 {
		return {45, 48, 58, 255} // Slate dark tint for uninfluenced mesh
	}
	t := clamp(w, 0.0, 1.0)
	r, g, b: f32
	if t < 0.25 {
		// Dark blue -> Cyan
		f := t / 0.25
		r = 0.0
		g = f * 0.8
		b = 0.8 + f * 0.2
	} else if t < 0.50 {
		// Cyan -> Green
		f := (t - 0.25) / 0.25
		r = 0.0
		g = 0.8 + f * 0.2
		b = 1.0 - f
	} else if t < 0.75 {
		// Green -> Yellow
		f := (t - 0.50) / 0.25
		r = f
		g = 1.0
		b = 0.0
	} else {
		// Yellow -> Bright Red
		f := (t - 0.75) / 0.25
		r = 1.0
		g = 1.0 - f
		b = 0.0
	}
	return {u8(clamp(r * 255.0, 0.0, 255.0)), u8(clamp(g * 255.0, 0.0, 255.0)), u8(clamp(b * 255.0, 0.0, 255.0)), 255}
}

armature_get_bone_joint_index :: proc(adm: ^ArmatureDeformedMesh, bone_h: engine.Transform_Handle) -> int {
	if adm == nil || bone_h == {} do return -1
	for j in 0 ..< len(adm.joints) {
		if adm.joints[j] == bone_h do return j
	}
	return -1
}

armature_get_bone_weight_stats :: proc(adm: ^ArmatureDeformedMesh, bone_h: engine.Transform_Handle) -> (count: int, max_w: f32, avg_w: f32) {
	if adm == nil || bone_h == {} do return 0, 0, 0
	j_idx := armature_get_bone_joint_index(adm, bone_h)
	if j_idx < 0 do return 0, 0, 0

	mesh_guid, mesh_part, has_ref := armature_resolve_mesh_ref(adm)
	if !has_ref do return 0, 0, 0
	mesh, mok := engine.mesh_load(mesh_guid, mesh_part)
	if !mok || mesh == nil do return 0, 0, 0

	use_custom := len(adm.custom_skin) == len(mesh.bind_vertices)
	if !use_custom && len(mesh.skin) < len(mesh.bind_vertices) do return 0, 0, 0
	total_sum: f32 = 0

	for i in 0 ..< len(mesh.bind_vertices) {
		sv := use_custom ? adm.custom_skin[i] : mesh.skin[i]
		for k in 0 ..< 4 {
			if int(sv.joints[k]) == j_idx && sv.weights[k] > 0.001 {
				count += 1
				if sv.weights[k] > max_w do max_w = sv.weights[k]
				total_sum += sv.weights[k]
				break
			}
		}
	}
	if count > 0 do avg_w = total_sum / f32(count)
	return count, max_w, avg_w
}

// Synchronizes adm.custom_inverse_binds to match adm.custom_joint_names.
// Recomputes any missing or identity bind matrices from the bone's current world transform.
armature_sync_custom_inverse_binds :: proc(adm: ^ArmatureDeformedMesh) {
	if adm == nil do return
	w := engine.ctx_world()
	if w == nil do return

	num_custom := len(adm.custom_joint_names)
	if num_custom == 0 {
		clear(&adm.custom_inverse_binds)
		return
	}

	if adm.custom_inverse_binds == nil {
		adm.custom_inverse_binds = make([dynamic]matrix[4, 4]f32)
	}

	for len(adm.custom_inverse_binds) < num_custom {
		append(&adm.custom_inverse_binds, linalg.MATRIX4F32_IDENTITY)
	}
	if len(adm.custom_inverse_binds) > num_custom {
		resize(&adm.custom_inverse_binds, num_custom)
	}

	owner_h := engine.Transform_Handle(adm.owner)
	actor_tw := engine.transform_world(owner_h)
	actor_m := engine.trs_matrix(actor_tw.position, actor_tw.rotation, actor_tw.scale)
	has_inv_actor := abs(linalg.determinant(actor_m)) > 1e-12
	inv_actor_m := linalg.inverse(actor_m) if has_inv_actor else linalg.MATRIX4F32_IDENTITY

	search_root := engine.Transform_Handle(adm.root_bone.handle)
	if search_root == {} do search_root = owner_h

	base_joints, _ := armature_resolve_base_joint_count(adm)

	for i in 0 ..< num_custom {
		name := adm.custom_joint_names[i]
		joint_idx := base_joints + i
		bone_h: engine.Transform_Handle
		found := false

		// Fast path O(1): check already-bound handle in adm.joints first!
		if joint_idx < len(adm.joints) {
			cand_h := adm.joints[joint_idx]
			if cand_h != {} && engine.pool_valid(&w.transforms, engine.Handle(cand_h)) {
				bone_h = cand_h
				found = true
			}
		}

		if !found {
			bone_h, found = _adm_find_bone_recursive(search_root, name)
			if !found && search_root != owner_h {
				bone_h, found = _adm_find_bone_recursive(owner_h, name)
			}
		}

		if found && bone_h != {} && engine.pool_valid(&w.transforms, engine.Handle(bone_h)) {
			// Also sync name if transform.name was edited
			cbt := engine.pool_get(&w.transforms, engine.Handle(bone_h))
			if cbt != nil && cbt.name != adm.custom_joint_names[i] {
				delete(adm.custom_joint_names[i])
				adm.custom_joint_names[i] = strings.clone(cbt.name)
			}
			if joint_idx < len(adm.joints) {
				adm.joints[joint_idx] = bone_h
			}

			// If this slot is uninitialized (identity matrix):
			if adm.custom_inverse_binds[i] == linalg.MATRIX4F32_IDENTITY && has_inv_actor {
				bone_tw := engine.transform_world(bone_h)
				bone_m := engine.trs_matrix(bone_tw.position, bone_tw.rotation, bone_tw.scale)
				local_bone_m := inv_actor_m * bone_m
				if abs(linalg.determinant(local_bone_m)) > 1e-12 {
					adm.custom_inverse_binds[i] = linalg.inverse(local_bone_m)
				}
			}
		}
	}
}

// Explicitly establishes the bone's current position & orientation as its authentic rest / bind pose.
// Recomputes M_inv = (M_actor^-1 * M_bone)^-1 = M_bone^-1 * M_actor.
// This immediately eliminates polygon jumping/popping for all vertices weighted to this bone.
armature_set_bone_rest_pose :: proc(adm: ^ArmatureDeformedMesh, bone_h: engine.Transform_Handle) -> bool {
	if adm == nil || bone_h == {} do return false
	w := engine.ctx_world()
	if w == nil || !engine.pool_valid(&w.transforms, engine.Handle(bone_h)) do return false

	bt := engine.pool_get(&w.transforms, engine.Handle(bone_h))
	if bt == nil do return false

	custom_idx := -1
	for name, idx in adm.custom_joint_names {
		if strings.equal_fold(name, bt.name) {
			custom_idx = idx
			break
		}
	}

	// Fallback: match via adm.joints if bone was renamed
	base_joints, _ := armature_resolve_base_joint_count(adm)
	if custom_idx < 0 {
		for j in 0 ..< len(adm.joints) {
			if adm.joints[j] == bone_h && j >= base_joints {
				c_idx := j - base_joints
				if c_idx < len(adm.custom_joint_names) {
					custom_idx = c_idx
					delete(adm.custom_joint_names[c_idx])
					adm.custom_joint_names[c_idx] = strings.clone(bt.name)
				}
				break
			}
		}
	}
	if custom_idx < 0 do return false

	if adm.custom_inverse_binds == nil {
		adm.custom_inverse_binds = make([dynamic]matrix[4, 4]f32)
	}
	for len(adm.custom_inverse_binds) <= custom_idx {
		append(&adm.custom_inverse_binds, linalg.MATRIX4F32_IDENTITY)
	}

	owner_h := engine.Transform_Handle(adm.owner)
	actor_tw := engine.transform_world(owner_h)
	bone_tw := engine.transform_world(bone_h)

	actor_m := engine.trs_matrix(actor_tw.position, actor_tw.rotation, actor_tw.scale)
	bone_m := engine.trs_matrix(bone_tw.position, bone_tw.rotation, bone_tw.scale)
	if abs(linalg.determinant(actor_m)) <= 1e-12 do return false

	local_bone_m := linalg.inverse(actor_m) * bone_m
	if abs(linalg.determinant(local_bone_m)) <= 1e-12 do return false
	adm.custom_inverse_binds[custom_idx] = linalg.inverse(local_bone_m)

	adm.posed_frame = max(u64)
	if s := engine.sm_scene_get_active(); s != nil do s.dirty = true
	return true
}

// Recomputes rest pose / inverse bind matrices for all custom bones on this mesh.
armature_set_all_custom_bones_rest_pose :: proc(adm: ^ArmatureDeformedMesh) -> int {
	if adm == nil do return 0
	w := engine.ctx_world()
	if w == nil do return 0

	owner_h := engine.Transform_Handle(adm.owner)
	search_root := engine.Transform_Handle(adm.root_bone.handle)
	if search_root == {} do search_root = owner_h

	count := 0
	for name in adm.custom_joint_names {
		bone_h, found := _adm_find_bone_recursive(search_root, name)
		if !found && search_root != owner_h {
			bone_h, found = _adm_find_bone_recursive(owner_h, name)
		}
		if found && bone_h != {} {
			if armature_set_bone_rest_pose(adm, bone_h) do count += 1
		}
	}
	return count
}

armature_add_child_bone :: proc(adm: ^ArmatureDeformedMesh, parent_bone_h: engine.Transform_Handle, bone_name: string, local_pos: [3]f32) -> (new_bone_h: engine.Transform_Handle, ok: bool) {
	if adm == nil || parent_bone_h == {} do return {}, false
	w := engine.ctx_world()
	if w == nil do return {}, false

	// 1. Spawn new transform parented under parent_bone_h
	new_bone_h = engine.transform_new(bone_name, parent_bone_h)
	engine.transform_set_local_position(new_bone_h, local_pos)

	// 2. Compute authentic Inverse Bind Matrix
	// In rest pose: M_inv = (M_actor^-1 * M_bone)^-1 = M_bone^-1 * M_actor
	owner_h := engine.Transform_Handle(adm.owner)
	actor_tw := engine.transform_world(owner_h)
	bone_tw := engine.transform_world(new_bone_h)

	actor_m := engine.trs_matrix(actor_tw.position, actor_tw.rotation, actor_tw.scale)
	bone_m := engine.trs_matrix(bone_tw.position, bone_tw.rotation, bone_tw.scale)

	inv_bind := linalg.MATRIX4F32_IDENTITY
	if abs(linalg.determinant(actor_m)) > 1e-12 {
		local_bone_m := linalg.inverse(actor_m) * bone_m
		if abs(linalg.determinant(local_bone_m)) > 1e-12 {
			inv_bind = linalg.inverse(local_bone_m)
		}
	}

	// 3. Register in custom_joint_names and custom_inverse_binds, ensuring `adm.joints` is
	//    aligned to `base_joints + custom_idx` even if the armature has not been bound yet.
	base_joints, _ := armature_resolve_base_joint_count(adm)
	expected_pre := base_joints + len(adm.custom_joint_names)
	if len(adm.joints) < expected_pre {
		armature_deformed_mesh_rebind(adm)
		for len(adm.joints) < expected_pre {
			append(&adm.joints, engine.Transform_Handle{})
		}
	}
	append(&adm.custom_joint_names, strings.clone(bone_name))
	append(&adm.custom_inverse_binds, inv_bind)
	append(&adm.joints, new_bone_h)

	// Invalidate frame pose to force re-evaluation
	adm.posed_frame = max(u64)
	if s := engine.sm_scene_get_active(); s != nil do s.dirty = true
	return new_bone_h, true
}

armature_apply_spherical_weight_falloff :: proc(adm: ^ArmatureDeformedMesh, bone_h: engine.Transform_Handle, radius: f32, max_weight: f32) -> int {
	if adm == nil || bone_h == {} || radius <= 0.001 do return 0
	w := engine.ctx_world()
	if w == nil do return 0

	new_j_idx := armature_get_bone_joint_index(adm, bone_h)
	if new_j_idx < 0 do return 0

	bt := engine.pool_get(&w.transforms, engine.Handle(bone_h))
	if bt == nil || bt.parent.handle == {} do return 0
	parent_h := engine.Transform_Handle(bt.parent.handle)
	parent_j_idx := armature_get_bone_joint_index(adm, parent_h)

	mesh_guid, mesh_part, has_ref := armature_resolve_mesh_ref(adm)
	if !has_ref do return 0
	mesh, mok := engine.mesh_load(mesh_guid, mesh_part)
	if !mok || mesh == nil do return 0

	// Lazy initialize custom_skin copy if empty
	if len(adm.custom_skin) != len(mesh.bind_vertices) {
		if adm.custom_skin == nil do adm.custom_skin = make([dynamic]engine.Mesh_Skin_Vertex)
		resize(&adm.custom_skin, len(mesh.bind_vertices))
		copy(adm.custom_skin[:], mesh.skin)
	}

	// Bone position in actor local mesh space (accounting for actor scale)
	owner_h := engine.Transform_Handle(adm.owner)
	actor_tw := engine.transform_world(owner_h)
	bone_tw := engine.transform_world(bone_h)

	inv_actor_rot := linalg.quaternion_inverse(safe_quat_native(engine.quat_to_native(actor_tw.rotation)))
	bone_local_pos := linalg.quaternion128_mul_vector3(inv_actor_rot, bone_tw.position - actor_tw.position)
	sx := abs(actor_tw.scale.x) > 1e-6 ? actor_tw.scale.x : f32(1.0)
	sy := abs(actor_tw.scale.y) > 1e-6 ? actor_tw.scale.y : f32(1.0)
	sz := abs(actor_tw.scale.z) > 1e-6 ? actor_tw.scale.z : f32(1.0)
	bone_local_pos = {bone_local_pos.x / sx, bone_local_pos.y / sy, bone_local_pos.z / sz}

	affected_count := 0
	clamp_max := clamp(max_weight, 0.05, 1.0)

	for i in 0 ..< len(mesh.bind_vertices) {
		v_pos := mesh.bind_vertices[i].position
		dist := linalg.distance(v_pos, bone_local_pos)
		if dist >= radius do continue

		// Smooth cubic polynomial falloff: (1 - (d/R)^2)^2
		t := dist / radius
		falloff := (1.0 - t * t) * (1.0 - t * t)
		desired_w := falloff * clamp_max

		sv := &adm.custom_skin[i]

		// 1. Check if new bone is already an influence
		new_slot := -1
		for k in 0 ..< 4 {
			if int(sv.joints[k]) == new_j_idx {
				new_slot = k
				break
			}
		}

		// 2. Check if parent bone is an influence (to steal weight from)
		parent_slot := -1
		if parent_j_idx >= 0 {
			for k in 0 ..< 4 {
				if int(sv.joints[k]) == parent_j_idx {
					parent_slot = k
					break
				}
			}
		}

		if new_slot >= 0 {
			// Already influenced: adjust weight towards desired_w
			cur_w := sv.weights[new_slot]
			diff := desired_w - cur_w
			if diff > 0 && parent_slot >= 0 {
				stolen := min(diff, sv.weights[parent_slot])
				sv.weights[parent_slot] -= stolen
				sv.weights[new_slot] += stolen
			} else if diff < 0 && parent_slot >= 0 {
				sv.weights[new_slot] += diff
				sv.weights[parent_slot] -= diff
			}
		} else {
			// New influence: find slot
			// If parent exists, steal directly from parent!
			if parent_slot >= 0 && sv.weights[parent_slot] > 0.05 {
				// Find an empty slot (weight == 0) or replace minimum slot
				target_slot := -1
				min_k := 0
				min_val: f32 = 999.0
				for k in 0 ..< 4 {
					if sv.weights[k] <= 0.001 {
						target_slot = k
						break
					}
					if k != parent_slot && sv.weights[k] < min_val {
						min_val = sv.weights[k]
						min_k = k
					}
				}
				if target_slot < 0 do target_slot = min_k

				stolen := min(desired_w, sv.weights[parent_slot] * 0.90)
				sv.weights[parent_slot] -= stolen

				sv.joints[target_slot] = u16(new_j_idx)
				sv.weights[target_slot] = stolen
			}
		}

		// Enforce strict normalization: sum(weights) == 1.0
		sum: f32 = 0
		for k in 0 ..< 4 do sum += sv.weights[k]
		if sum > 0.0001 {
			for k in 0 ..< 4 do sv.weights[k] /= sum
		}
		affected_count += 1
	}

	adm.custom_skin_dirty = true
	adm.posed_frame = max(u64)
	if s := engine.sm_scene_get_active(); s != nil do s.dirty = true
	return affected_count
}

// Marks custom skin weights dirty and forces GPU/CPU skin re-upload & recompute on next frame.
armature_mark_skin_dirty :: proc(adm: ^ArmatureDeformedMesh) {
	if adm == nil do return
	adm.custom_skin_dirty = true
	adm.posed_frame = max(u64)
}

// Resolves `(mesh_guid, part)` for an ArmatureDeformedMesh, falling back to sibling `MeshFilter`.
armature_resolve_mesh_ref :: proc(adm: ^ArmatureDeformedMesh) -> (guid: engine.Asset_GUID, part: i32, ok: bool) {
	if adm == nil do return {}, 0, false
	if !engine.asset_guid_is_empty(adm.mesh) {
		return adm.mesh, adm.bound_part, true
	}
	if _, mf := engine.transform_get_comp(adm.owner, engine.MeshFilter); mf != nil && !engine.asset_guid_is_empty(mf.mesh.guid) {
		p: i32 = 0
		if mp, pok := engine.mesh_filter_part(mf); pok do p = mp
		return mf.mesh.guid, p, true
	}
	return {}, 0, false
}

// Resolves base skeleton joint count (works with GPU `mesh_load` and headless `mesh_load_skeleton`).
armature_resolve_base_joint_count :: proc(adm: ^ArmatureDeformedMesh) -> (count: int, ok: bool) {
	mesh_guid, part, has_ref := armature_resolve_mesh_ref(adm)
	if !has_ref do return 0, false
	if mesh, mok := engine.mesh_load(mesh_guid, part); mok && mesh != nil {
		return len(mesh.joint_names), len(mesh.joint_names) > 0
	}
	if jn, _, _, sok := engine.mesh_load_skeleton(mesh_guid, part, context.temp_allocator); sok {
		return len(jn), len(jn) > 0
	}
	return 0, false
}

armature_remove_custom_bone :: proc(adm: ^ArmatureDeformedMesh, bone_h: engine.Transform_Handle) -> bool {
	if adm == nil || bone_h == {} do return false
	w := engine.ctx_world()
	if w == nil do return false

	bt := engine.pool_get(&w.transforms, engine.Handle(bone_h))
	if bt == nil do return false

	// First recursively remove any child custom bones so `transform_destroy(bone_h)`
	// never leaves orphaned entries in `adm.custom_joint_names` / `custom_inverse_binds`.
	if len(bt.children) > 0 {
		child_hs := make([dynamic]engine.Transform_Handle, 0, len(bt.children), context.temp_allocator)
		for ch in bt.children {
			if ch.handle != {} do append(&child_hs, engine.Transform_Handle(ch.handle))
		}
		for ch_h in child_hs {
			_ = armature_remove_custom_bone(adm, ch_h)
		}
		bt = engine.pool_get(&w.transforms, engine.Handle(bone_h))
		if bt == nil do return false
	}
	bone_name := bt.name

	armature_sync_custom_inverse_binds(adm)

	// Find in custom_joint_names
	custom_idx := -1
	for i in 0 ..< len(adm.custom_joint_names) {
		if strings.equal_fold(adm.custom_joint_names[i], bone_name) {
			custom_idx = i
			break
		}
	}

	base_joints, bj_ok := armature_resolve_base_joint_count(adm)
	if (!bj_ok || base_joints <= 0) && (len(adm.joints) > 0 || len(adm.custom_skin) > 0) {
		return false
	}

	// Fallback: match via adm.joints handle if bone was renamed
	if custom_idx < 0 {
		for j in 0 ..< len(adm.joints) {
			if adm.joints[j] == bone_h && j >= base_joints {
				c_idx := j - base_joints
				if c_idx < len(adm.custom_joint_names) {
					custom_idx = c_idx
				}
				break
			}
		}
	}
	if custom_idx < 0 do return false

	full_j_idx := base_joints + custom_idx

	// If custom skin exists, transfer any weight back to parent bone
	parent_j_idx := -1
	if bt.parent.handle != {} {
		parent_j_idx = armature_get_bone_joint_index(adm, engine.Transform_Handle(bt.parent.handle))
	}

	if len(adm.custom_skin) > 0 {
		for i in 0 ..< len(adm.custom_skin) {
			sv := &adm.custom_skin[i]
			for k in 0 ..< 4 {
				if int(sv.joints[k]) == full_j_idx {
					wgt := sv.weights[k]
					sv.weights[k] = 0
					sv.joints[k]  = 0
					if parent_j_idx >= 0 && wgt > 0.0 {
						added_to_existing := false
						for pk in 0 ..< 4 {
							if pk != k && int(sv.joints[pk]) == parent_j_idx && sv.weights[pk] > 0.0 {
								sv.weights[pk] += wgt
								added_to_existing = true
								break
							}
						}
						if !added_to_existing {
							sv.joints[k]  = u16(parent_j_idx)
							sv.weights[k] = wgt
						}
					}
				}
			}
			// Shift down any custom joint indices above `full_j_idx` to match `ordered_remove` below
			tot_w: f32 = 0.0
			for pk in 0 ..< 4 {
				if int(sv.joints[pk]) > full_j_idx {
					sv.joints[pk] -= 1
				}
				tot_w += sv.weights[pk]
			}
			if tot_w > 0.0001 {
				for pk in 0 ..< 4 do sv.weights[pk] /= tot_w
			}
		}
	}

	// Remove from custom arrays
	delete(adm.custom_joint_names[custom_idx])
	ordered_remove(&adm.custom_joint_names, custom_idx)
	if custom_idx < len(adm.custom_inverse_binds) {
		ordered_remove(&adm.custom_inverse_binds, custom_idx)
	}

	// Remove from joints array
	for j in 0 ..< len(adm.joints) {
		if adm.joints[j] == bone_h {
			ordered_remove(&adm.joints, j)
			break
		}
	}

	// Destroy transform entity
	engine.transform_destroy(bone_h)

	adm.custom_skin_dirty = len(adm.custom_skin) > 0
	adm.bound_ready = false
	adm.posed_frame = max(u64)
	if s := engine.sm_scene_get_active(); s != nil do s.dirty = true
	return true
}

// Renames a CUSTOM skeleton bone (both transform entity and custom_joint_names registration).
// Refuses renaming base glTF skeleton bones so mesh joint-name bindings can never be broken.
armature_rename_bone :: proc(adm: ^ArmatureDeformedMesh, bone_h: engine.Transform_Handle, new_name: string) -> bool {
	if adm == nil || bone_h == {} do return false
	cleaned := strings.trim_space(new_name)
	if len(cleaned) == 0 do return false
	w := engine.ctx_world()
	if w == nil do return false

	bt := engine.pool_get(&w.transforms, engine.Handle(bone_h))
	if bt == nil do return false

	old_name := strings.clone(bt.name, context.temp_allocator)
	base_joints, _ := armature_resolve_base_joint_count(adm)

	// Verify this is a custom bone (never allow renaming base glTF skeleton joints!).
	custom_idx := -1
	for j in base_joints ..< len(adm.joints) {
		if adm.joints[j] == bone_h {
			c_idx := j - base_joints
			if c_idx >= 0 && c_idx < len(adm.custom_joint_names) {
				custom_idx = c_idx
			}
			break
		}
	}
	if custom_idx < 0 {
		for i in 0 ..< len(adm.custom_joint_names) {
			if strings.equal_fold(adm.custom_joint_names[i], old_name) {
				custom_idx = i
				break
			}
		}
	}
	if custom_idx < 0 do return false

	// 1. Rename the transform entity
	delete(bt.name)
	bt.name = strings.clone(cleaned)

	// 2. Synchronize adm.custom_joint_names
	delete(adm.custom_joint_names[custom_idx])
	adm.custom_joint_names[custom_idx] = strings.clone(cleaned)

	adm.posed_frame = max(u64)
	if s := engine.sm_scene_get_active(); s != nil do s.dirty = true
	return true
}

// Scans and cleans any orphan ghost bones that have no corresponding transform entity in the scene.
armature_clean_ghost_bones :: proc(adm: ^ArmatureDeformedMesh) -> int {
	if adm == nil do return 0
	w := engine.ctx_world()
	if w == nil do return 0

	owner_h := engine.Transform_Handle(adm.owner)
	search_root := engine.Transform_Handle(adm.root_bone.handle)
	if search_root == {} do search_root = owner_h

	base_joints, bj_ok := armature_resolve_base_joint_count(adm)
	if (!bj_ok || base_joints <= 0) && (len(adm.joints) > 0 || len(adm.custom_skin) > 0) {
		return 0
	}

	removed := 0
	i := 0
	for i < len(adm.custom_joint_names) {
		name := adm.custom_joint_names[i]
		bone_h, found := _adm_find_bone_recursive(search_root, name)
		if !found && search_root != owner_h {
			bone_h, found = _adm_find_bone_recursive(owner_h, name)
		}

		joint_idx := base_joints + i
		has_live_handle := false
		if joint_idx < len(adm.joints) {
			jh := adm.joints[joint_idx]
			if jh != {} && engine.pool_valid(&w.transforms, engine.Handle(jh)) {
				has_live_handle = true
				if !found {
					// Bone was renamed! Update name instead of removing
					cbt := engine.pool_get(&w.transforms, engine.Handle(jh))
					if cbt != nil {
						delete(adm.custom_joint_names[i])
						adm.custom_joint_names[i] = strings.clone(cbt.name)
						found = true
					}
				}
			}
		}

		if !found && !has_live_handle {
			// Truly a ghost bone! Remap custom skin weights & indices before removing so remaining
			// custom bones never index wrong vertex groups or out-of-range joints.
			for &sv in adm.custom_skin {
				tot_w: f32 = 0.0
				for pk in 0 ..< 4 {
					if int(sv.joints[pk]) == joint_idx {
						sv.joints[pk] = 0
						sv.weights[pk] = 0.0
					} else if int(sv.joints[pk]) > joint_idx {
						sv.joints[pk] -= 1
					}
					tot_w += sv.weights[pk]
				}
				if tot_w > 0.0001 {
					for pk in 0 ..< 4 do sv.weights[pk] /= tot_w
				}
			}
			delete(adm.custom_joint_names[i])
			ordered_remove(&adm.custom_joint_names, i)
			if i < len(adm.custom_inverse_binds) {
				ordered_remove(&adm.custom_inverse_binds, i)
			}
			if joint_idx < len(adm.joints) {
				ordered_remove(&adm.joints, joint_idx)
			}
			removed += 1
		} else {
			i += 1
		}
	}

	if removed > 0 {
		adm.custom_skin_dirty = len(adm.custom_skin) > 0
		adm.bound_ready = false
		adm.posed_frame = max(u64)
		if s := engine.sm_scene_get_active(); s != nil do s.dirty = true
	}
	return removed
}

armature_get_mirrored_bone_name :: proc(src_name: string) -> (opp_name: string, ok: bool) {
	// Suffixes: _l / _r, _L / _R, .l / .r, .L / .R
	if strings.ends_with(src_name, "_l")  do return fmt.tprintf("%s_r", src_name[:len(src_name)-2]), true
	if strings.ends_with(src_name, "_L")  do return fmt.tprintf("%s_R", src_name[:len(src_name)-2]), true
	if strings.ends_with(src_name, "_r")  do return fmt.tprintf("%s_l", src_name[:len(src_name)-2]), true
	if strings.ends_with(src_name, "_R")  do return fmt.tprintf("%s_L", src_name[:len(src_name)-2]), true
	if strings.ends_with(src_name, ".l")  do return fmt.tprintf("%s.r", src_name[:len(src_name)-2]), true
	if strings.ends_with(src_name, ".L")  do return fmt.tprintf("%s.R", src_name[:len(src_name)-2]), true
	if strings.ends_with(src_name, ".r")  do return fmt.tprintf("%s.l", src_name[:len(src_name)-2]), true
	if strings.ends_with(src_name, ".R")  do return fmt.tprintf("%s.L", src_name[:len(src_name)-2]), true

	// Prefixes: l_ / r_, L_ / R_, left_ / right_, Left_ / Right_
	if strings.starts_with(src_name, "l_")     do return fmt.tprintf("r_%s", src_name[2:]), true
	if strings.starts_with(src_name, "L_")     do return fmt.tprintf("R_%s", src_name[2:]), true
	if strings.starts_with(src_name, "r_")     do return fmt.tprintf("l_%s", src_name[2:]), true
	if strings.starts_with(src_name, "R_")     do return fmt.tprintf("L_%s", src_name[2:]), true
	if strings.starts_with(src_name, "left_")  do return fmt.tprintf("right_%s", src_name[5:]), true
	if strings.starts_with(src_name, "Left_")  do return fmt.tprintf("Right_%s", src_name[5:]), true
	if strings.starts_with(src_name, "right_") do return fmt.tprintf("left_%s", src_name[6:]), true
	if strings.starts_with(src_name, "Right_") do return fmt.tprintf("Left_%s", src_name[6:]), true

	return "", false
}

armature_mirror_bone_and_weights :: proc(adm: ^ArmatureDeformedMesh, bone_h: engine.Transform_Handle) -> bool {
	if adm == nil || bone_h == {} do return false
	w := engine.ctx_world()
	if w == nil do return false

	bt := engine.pool_get(&w.transforms, engine.Handle(bone_h))
	if bt == nil || bt.parent.handle == {} do return false

	opp_name, name_ok := armature_get_mirrored_bone_name(bt.name)
	if !name_ok do return false

	actor_h := engine.Transform_Handle(adm.owner)
	search_root := engine.Transform_Handle(adm.root_bone.handle)
	if search_root == {} do search_root = actor_h

	parent_h := engine.Transform_Handle(bt.parent.handle)
	target_parent_h := parent_h
	if pt := engine.pool_get(&w.transforms, engine.Handle(parent_h)); pt != nil {
		if opp_p_name, pok := armature_get_mirrored_bone_name(pt.name); pok {
			opp_ph, pfound := _adm_find_bone_recursive(search_root, opp_p_name)
			if (!pfound || opp_ph == {}) && search_root != actor_h {
				opp_ph, pfound = _adm_find_bone_recursive(actor_h, opp_p_name)
			}
			if pfound && opp_ph != {} {
				target_parent_h = opp_ph
			}
		}
	}
	actor_tw := engine.transform_world(actor_h)
	actor_m  := engine.trs_matrix(actor_tw.position, actor_tw.rotation, actor_tw.scale)
	has_actor_m := abs(linalg.determinant(actor_m)) > 1e-12
	inv_actor_m := linalg.inverse(actor_m) if has_actor_m else linalg.MATRIX4F32_IDENTITY
	mirrored_pos := [3]f32{-bt.position.x, bt.position.y, bt.position.z}
	mirrored_rot := [4]f32{bt.rotation.x, -bt.rotation.y, -bt.rotation.z, bt.rotation.w}
	if has_actor_m {
		bone_wp := engine.transform_world_position(bone_h)
		bone_ap := (inv_actor_m * [4]f32{bone_wp.x, bone_wp.y, bone_wp.z, 1.0}).xyz
		mir_wp  := (actor_m * [4]f32{-bone_ap.x, bone_ap.y, bone_ap.z, 1.0}).xyz
		ptw     := engine.transform_world(target_parent_h)
		pm      := engine.trs_matrix(ptw.position, ptw.rotation, ptw.scale)
		if abs(linalg.determinant(pm)) > 1e-12 {
			mirrored_pos = (linalg.inverse(pm) * [4]f32{mir_wp.x, mir_wp.y, mir_wp.z, 1.0}).xyz
		}
		// Sagittal conjugation S * R_bone_actor * S in actor space, transformed into target_parent_h local space
		q_actor := safe_quat_native(engine.quat_to_native(actor_tw.rotation))
		q_bone  := safe_quat_native(engine.quat_to_native(engine.transform_world_rotation(bone_h)))
		q_par   := safe_quat_native(engine.quat_to_native(ptw.rotation))
		q_a     := safe_quat_native(linalg.quaternion_inverse(q_actor) * q_bone)
		q_a_mir := safe_quat_native(quaternion(x = q_a.x, y = -q_a.y, z = -q_a.z, w = q_a.w))
		q_w_mir := safe_quat_native(q_actor * q_a_mir)
		mirrored_rot = engine.quat_from_native(safe_quat_native(linalg.quaternion_inverse(q_par) * q_w_mir))
	}

	opp_h, found := _adm_find_bone_recursive(target_parent_h, opp_name)
	if !found || opp_h == {} {
		h, ok := armature_add_child_bone(adm, target_parent_h, opp_name, mirrored_pos)
		if !ok do return false
		opp_h = h
		if ot := engine.pool_get(&w.transforms, engine.Handle(opp_h)); ot != nil {
			ot.rotation = mirrored_rot
			engine.wg_mark_transform_dirty(engine.Handle(opp_h))
		}
		armature_set_bone_rest_pose(adm, opp_h)
	} else {
		engine.transform_set_local_position(opp_h, mirrored_pos)
		if ot := engine.pool_get(&w.transforms, engine.Handle(opp_h)); ot != nil {
			ot.rotation = mirrored_rot
			engine.wg_mark_transform_dirty(engine.Handle(opp_h))
		}
		armature_set_bone_rest_pose(adm, opp_h)
	}

	// Copy SpringBone if present (reuse existing SpringBone if already mirrored)
	_, src_sb := engine.transform_get_comp(bone_h, SpringBone)
	if src_sb != nil {
		_, opp_sb := engine.transform_get_or_add_comp(opp_h, SpringBone)
		if opp_sb != nil {
			opp_sb.stiffness     = src_sb.stiffness
			opp_sb.damping       = src_sb.damping
			opp_sb.gravity       = src_sb.gravity
			opp_sb.drag          = src_sb.drag
			opp_sb.max_angle_deg = src_sb.max_angle_deg
			opp_sb.bone_length   = src_sb.bone_length
			fwd_mir := src_sb.forward_axis
			if has_actor_m {
				src_q := safe_quat_native(engine.quat_to_native(engine.transform_world_rotation(bone_h)))
				opp_q := safe_quat_native(engine.quat_to_native(engine.transform_world_rotation(opp_h)))
				fwd_w := linalg.quaternion128_mul_vector3(src_q, src_sb.forward_axis)
				fwd_a := (inv_actor_m * [4]f32{fwd_w.x, fwd_w.y, fwd_w.z, 0.0}).xyz
				fwd_mw := (actor_m * [4]f32{-fwd_a.x, fwd_a.y, fwd_a.z, 0.0}).xyz
				fwd_mir = safe_normalize(linalg.quaternion128_mul_vector3(linalg.quaternion_inverse(opp_q), fwd_mw), src_sb.forward_axis)
			}
			opp_sb.forward_axis  = fwd_mir
			opp_sb.initialized   = false
		}
	}

	// Authentic 1:1 Symmetrical Vertex Weight Mirroring across X=0
	mesh_guid, mesh_part, has_ref := armature_resolve_mesh_ref(adm)
	if !has_ref do return true
	mesh, mok := engine.mesh_load(mesh_guid, mesh_part)
	if !mok || mesh == nil || len(mesh.bind_vertices) == 0 do return true

	// Ensure custom_skin is allocated
	if len(adm.custom_skin) != len(mesh.bind_vertices) {
		if len(mesh.skin) < len(mesh.bind_vertices) do return true
		if adm.custom_skin == nil do adm.custom_skin = make([dynamic]engine.Mesh_Skin_Vertex)
		resize(&adm.custom_skin, len(mesh.bind_vertices))
		copy(adm.custom_skin[:], mesh.skin)
	}

	src_j_idx := armature_get_bone_joint_index(adm, bone_h)
	opp_j_idx := armature_get_bone_joint_index(adm, opp_h)
	if src_j_idx < 0 || opp_j_idx < 0 do return true

	// Resolve opposite bone's true parent joint index for BOTH base skeleton bones AND custom bones.
	opp_parent_j_idx := -1
	if ot := engine.pool_get(&w.transforms, engine.Handle(opp_h)); ot != nil && ot.parent.handle != {} {
		opp_parent_j_idx = armature_get_bone_joint_index(adm, engine.Transform_Handle(ot.parent.handle))
	}
	if opp_parent_j_idx < 0 && opp_j_idx < len(mesh.skeleton.parent_indices) {
		opp_parent_j_idx = int(mesh.skeleton.parent_indices[opp_j_idx])
	}
	if opp_parent_j_idx == opp_j_idx do opp_parent_j_idx = -1

	// 1. Clear any existing weights for opp_j_idx on target side, preserving partition of unity
	//    so vertices whose source weight was erased never collapse to zero total weight.
	for i in 0 ..< len(adm.custom_skin) {
		sv := &adm.custom_skin[i]
		cleared_slot := -1
		for k in 0 ..< 4 {
			if int(sv.joints[k]) == opp_j_idx && sv.weights[k] > 0.0 {
				sv.weights[k] = 0.0
				cleared_slot = k
			}
		}
		if cleared_slot >= 0 {
			rem_sum: f32 = 0.0
			for k in 0 ..< 4 do rem_sum += sv.weights[k]
			if rem_sum > 0.001 {
				for k in 0 ..< 4 do sv.weights[k] /= rem_sum
			} else if opp_parent_j_idx >= 0 {
				sv.joints[cleared_slot]  = u16(opp_parent_j_idx)
				sv.weights[cleared_slot] = 1.0
			}
		}
	}

	// 2. Map every vertex weighted on src_j_idx to its geometric mirror across X=0.
	//    Snapshot `src_skin` before mutating `adm.custom_skin` so centerline / symmetric writes never corrupt later reads,
	//    and scale search tolerances relative to bind-mesh diagonal so cm-scale and giant meshes mirror identically.
	src_skin := make([]engine.Mesh_Skin_Vertex, len(adm.custom_skin), context.temp_allocator)
	copy(src_skin, adm.custom_skin[:])

	mesh_diag := linalg.length(mesh.aabb_max - mesh.aabb_min)
	if mesh_diag < 1e-5 {
		bmin := mesh.bind_vertices[0].position
		bmax := bmin
		for bv in mesh.bind_vertices {
			bmin = linalg.min(bmin, bv.position)
			bmax = linalg.max(bmax, bv.position)
		}
		mesh_diag = linalg.length(bmax - bmin)
	}
	mesh_diag = max(mesh_diag, f32(0.01))
	max_d := max(mesh_diag * f32(0.025), f32(1e-3))
	max_d2 := max_d * max_d
	coinc_eps := max(mesh_diag * f32(1e-4), f32(1e-5))
	coinc_eps2 := coinc_eps * coinc_eps

	// Build an O(V) 3D spatial hash grid (cell width = `max_d`) once so both mirror lookup
	// and coincident UV-seam fan-out execute via exact O(1) 27-neighbor cell queries.
	inv_cell := 1.0 / max(max_d, f32(1e-4))
	v_grid := make(map[[3]i32][dynamic]int, len(mesh.bind_vertices), context.temp_allocator)
	for bv, j in mesh.bind_vertices {
		p := bv.position
		key := [3]i32{
			i32(math.floor(p.x * inv_cell)),
			i32(math.floor(p.y * inv_cell)),
			i32(math.floor(p.z * inv_cell)),
		}
		if bucket, ok := &v_grid[key]; ok {
			append(bucket, j)
		} else {
			nb := make([dynamic]int, 0, 4, context.temp_allocator)
			append(&nb, j)
			v_grid[key] = nb
		}
	}
	coinc_targets := make([dynamic]int, 0, 8, context.temp_allocator)

	for i in 0 ..< len(mesh.bind_vertices) {
		src_w: f32 = 0.0
		sv_src := src_skin[i]
		for k in 0 ..< 4 {
			if int(sv_src.joints[k]) == src_j_idx {
				src_w = sv_src.weights[k]
				break
			}
		}
		if src_w <= 0.001 do continue

		// Mirrored point across sagittal plane
		p_src := mesh.bind_vertices[i].position
		p_target := [3]f32{-p_src.x, p_src.y, p_src.z}

		// Find closest vertex within `max_d` via O(1) 27-neighbor spatial hash query
		best_j := -1
		best_d2 := max_d2
		tcx := i32(math.floor(p_target.x * inv_cell))
		tcy := i32(math.floor(p_target.y * inv_cell))
		tcz := i32(math.floor(p_target.z * inv_cell))
		for dz in i32(-1) ..= i32(1) {
			for dy in i32(-1) ..= i32(1) {
				for dx in i32(-1) ..= i32(1) {
					bucket, ok := v_grid[{tcx + dx, tcy + dy, tcz + dz}]
					if !ok do continue
					for j in bucket {
						d2 := linalg.length2(mesh.bind_vertices[j].position - p_target)
						if d2 < best_d2 {
							best_d2 = d2
							best_j = j
						}
					}
				}
			}
		}

		if best_j >= 0 && best_d2 < max_d2 {
			// Gather ALL coincident vertices at `best_p` via O(1) 27-neighbor lookup so split UV/hard-normal seams never tear!
			best_p := mesh.bind_vertices[best_j].position
			clear(&coinc_targets)
			bcx := i32(math.floor(best_p.x * inv_cell))
			bcy := i32(math.floor(best_p.y * inv_cell))
			bcz := i32(math.floor(best_p.z * inv_cell))
			for dz in i32(-1) ..= i32(1) {
				for dy in i32(-1) ..= i32(1) {
					for dx in i32(-1) ..= i32(1) {
						bucket, ok := v_grid[{bcx + dx, bcy + dy, bcz + dz}]
						if !ok do continue
						for tj in bucket {
							if tj != best_j {
								ptj := mesh.bind_vertices[tj].position
								if abs(ptj.x - best_p.x) > coinc_eps || abs(ptj.y - best_p.y) > coinc_eps || abs(ptj.z - best_p.z) > coinc_eps do continue
								if linalg.length2(ptj - best_p) > coinc_eps2 do continue
							}
							append(&coinc_targets, tj)
						}
					}
				}
			}
			for tj in coinc_targets {
				sv_opp := &adm.custom_skin[tj]

				// Assign slot for opp_j_idx
				slot := -1
				for k in 0 ..< 4 {
					if int(sv_opp.joints[k]) == opp_j_idx {
						slot = k
						break
					}
				}
				if slot < 0 {
					min_k := 0
					min_val: f32 = 999.0
					for k in 0 ..< 4 {
						if sv_opp.weights[k] < 0.001 {
							min_k = k
							break
						}
						if sv_opp.weights[k] < min_val {
							min_val = sv_opp.weights[k]
							min_k = k
						}
					}
					slot = min_k
					sv_opp.joints[slot] = u16(opp_j_idx)
				}

				sv_opp.weights[slot] = src_w

				// Scale other slots to sum to 1.0 - src_w
				rem := max(0.0, 1.0 - src_w)
				other_sum: f32 = 0.0
				for k in 0 ..< 4 {
					if k != slot do other_sum += sv_opp.weights[k]
				}
				if other_sum > 0.001 {
					for k in 0 ..< 4 {
						if k != slot {
							sv_opp.weights[k] = (sv_opp.weights[k] / other_sum) * rem
						}
					}
				} else {
					if opp_parent_j_idx >= 0 && opp_parent_j_idx != opp_j_idx && rem > 0.001 {
						p_slot := (slot + 1) % 4
						for k in 0 ..< 4 {
							if k != slot && int(sv_opp.joints[k]) == opp_parent_j_idx {
								p_slot = k
								break
							}
						}
						sv_opp.joints[p_slot] = u16(opp_parent_j_idx)
						sv_opp.weights[p_slot] = rem
					} else {
						sv_opp.weights[slot] = 1.0
					}
				}

				// Enforce partition of unity
				tot: f32 = 0.0
				for k in 0 ..< 4 do tot += sv_opp.weights[k]
				if tot > 0.001 {
					for k in 0 ..< 4 do sv_opp.weights[k] /= tot
				}
			}
		}
	}

	adm.custom_skin_dirty = len(adm.custom_skin) > 0
	adm.posed_frame = max(u64)
	if s := engine.sm_scene_get_active(); s != nil do s.dirty = true
	return true
}

// Automatically detects whether a `.glb` / `.gltf` asset (`mesh_guid`) is a Skeletal Mesh (has skin/joints)
// or a Static Mesh:
// - If Skeletal Mesh: spawns a Control Rig character (`ArmatureDeformedMesh` + `ControlRig` + `HumanoidIkSolver` + full Bone Tree)!
// - If Static Mesh:   spawns a standard 3D Mesh entity (`MeshFilter` + `MeshRenderer`)!
instantiate_gltf_model_auto :: proc(
	mesh_guid:     engine.Asset_GUID,
	model_name:    string,
	parent_tH:     engine.Transform_Handle,
	spawn_pos:     [3]f32 = {},
	has_spawn_pos: bool   = false,
) -> (new_tH: engine.Transform_Handle, is_skeletal: bool) {
	w := engine.ctx_world()
	scene := engine.sm_scene_get_active()
	if w == nil || scene == nil || engine.asset_guid_is_empty(mesh_guid) {
		return {}, false
	}

	parent := parent_tH if (parent_tH != {} && engine.pool_valid(&w.transforms, engine.Handle(parent_tH))) else engine.Transform_Handle(scene.root.handle)
	safe_name := model_name if len(model_name) > 0 else "GLTF_Model"

	mesh, mok := engine.mesh_load(mesh_guid, 0)
	is_skeletal = mok && mesh != nil && engine.mesh_is_skinned(mesh)
	if !is_skeletal {
		_, _, _, skel_ok := engine.mesh_load_skeleton(mesh_guid, 0, context.temp_allocator)
		is_skeletal = skel_ok
	}

	new_tH = engine.transform_new(safe_name, parent)
	if new_tH == {} do return {}, false
	engine.transform_ensure_unique_name(new_tH)
	if has_spawn_pos {
		engine.transform_set_world_position(new_tH, spawn_pos)
	}

	if is_skeletal {
		_, adm_ptr := engine.transform_add_comp(new_tH, .ArmatureDeformedMesh)
		if adm := cast(^ArmatureDeformedMesh)adm_ptr; adm != nil {
			reset_ArmatureDeformedMesh(adm)
			adm.mesh                   = mesh_guid
			adm.anchor_to_actor        = true
			adm.auto_resolve_materials = true
			adm.cast_shadows           = true
			armature_deformed_mesh_spawn_skeleton(adm)
			armature_deformed_mesh_reset_bind_pose(adm)
		}
		_, rig_ptr := engine.transform_add_comp(new_tH, .ControlRig)
		if rig := cast(^ControlRig)rig_ptr; rig != nil {
			reset_ControlRig(rig)
			skeleton_bind_humanoid(&rig.bones, new_tH)
			control_rig_sync_from_skeleton(rig)
		}
		_, ik_ptr := engine.transform_add_comp(new_tH, .HumanoidIkSolver)
		if ik := cast(^HumanoidIkSolver)ik_ptr; ik != nil {
			reset_HumanoidIkSolver(ik)
		}
	} else {
		_, mf_ptr := engine.transform_add_comp(new_tH, .MeshFilter)
		if mf := cast(^engine.MeshFilter)mf_ptr; mf != nil {
			mf.mesh = engine.PPtr{guid = mesh_guid, local_id = 0}
		}
		_, mr_ptr := engine.transform_add_comp(new_tH, .MeshRenderer)
		if mr := cast(^engine.MeshRenderer)mr_ptr; mr != nil {
			mr.cast_shadows = true
		}
	}

	scene.dirty = true
	return new_tH, is_skeletal
}

// Extracts the current posed vertices & triangle indices of an `ArmatureDeformedMesh` in the entity's local space
// so a posed skeletal mesh / humanoid statue can be wrapped directly into a static `CSGVolume` or `Faker CSG`!
armature_extract_posed_local_geometry :: proc(
	target_h:  engine.Transform_Handle,
	allocator := context.temp_allocator,
) -> (verts: []gfx.Vertex, indices: []u32, mesh_guid: engine.Asset_GUID, ok: bool) {
	w := engine.ctx_world()
	if w == nil || target_h == {} || !engine.pool_valid(&w.transforms, engine.Handle(target_h)) {
		return nil, nil, {}, false
	}
	_, adm := engine.transform_get_comp(target_h, ArmatureDeformedMesh)
	if adm == nil || !adm.enabled {
		return nil, nil, {}, false
	}
	resolved_guid, resolved_part, has_ref := armature_resolve_mesh_ref(adm)
	if !has_ref {
		return nil, nil, {}, false
	}
	mesh, mok := engine.mesh_load(resolved_guid, resolved_part)
	if !mok || mesh == nil || len(mesh.bind_vertices) < 3 || len(mesh.bind_indices) < 3 {
		return nil, nil, {}, false
	}
	if engine.mesh_is_skinned(mesh) {
		if !adm.bound_ready || !_adm_joints_alive(adm) {
			_ = _adm_bind(adm, mesh, resolved_guid, resolved_part, target_h)
		}
		if adm.bound_ready {
			_adm_skin_pose(adm, mesh, target_h, force_cpu = true)
		}
	}

	tw := engine.transform_world(target_h)
	model := engine.trs_matrix(tw.position, tw.rotation, tw.scale)
	if abs(linalg.determinant(model)) <= 1e-12 {
		return nil, nil, {}, false
	}
	inv_model := linalg.inverse(model)
	norm_model := linalg.transpose(model)

	src_v := adm.posed[:] if (len(adm.posed) == len(mesh.bind_vertices) && engine.mesh_is_skinned(mesh)) else mesh.bind_vertices
	out_v := make([]gfx.Vertex, len(src_v), allocator)
	for v, i in src_v {
		out_v[i] = v
		if len(adm.posed) == len(mesh.bind_vertices) && engine.mesh_is_skinned(mesh) {
			// `adm.posed` vertices are in world space; transform back to `target_h` local space!
			// Normals use `(inv_model^-1)^T = transpose(model)` for exact non-uniform/mirrored scale.
			lp4 := inv_model * [4]f32{v.position.x, v.position.y, v.position.z, 1.0}
			ln4 := norm_model * [4]f32{v.normal.x, v.normal.y, v.normal.z, 0.0}
			out_v[i].position = lp4.xyz
			out_v[i].normal   = linalg.normalize0(ln4.xyz)
		}
	}
	out_i := make([]u32, len(mesh.bind_indices), allocator)
	copy(out_i, mesh.bind_indices)
	return out_v, out_i, resolved_guid, true
}

// Ensures `adm.posed` is bound and evaluated for the current bone transforms, returning world-space posed vertices,
// triangle indices, and the underlying `^engine.Mesh` for ray-traced anatomical collider fitting and auto-rigging.
armature_ensure_posed_world_geometry :: proc(
	adm: ^ArmatureDeformedMesh,
) -> (world_verts: []gfx.Vertex, indices: []u32, mesh: ^engine.Mesh, ok: bool) {
	resolved_guid, resolved_part, has_ref := armature_resolve_mesh_ref(adm)
	if !has_ref do return nil, nil, nil, false
	w := engine.ctx_world()
	if w == nil do return nil, nil, nil, false
	owner_h := engine.Transform_Handle(adm.owner)
	if owner_h == {} || !engine.pool_valid(&w.transforms, engine.Handle(owner_h)) do return nil, nil, nil, false

	m, mok := engine.mesh_load(resolved_guid, resolved_part)
	if !mok || m == nil || len(m.bind_vertices) < 3 || len(m.bind_indices) < 3 {
		return nil, nil, nil, false
	}
	if engine.mesh_is_skinned(m) {
		if !adm.bound_ready || !_adm_joints_alive(adm) {
			_ = _adm_bind(adm, m, resolved_guid, resolved_part, owner_h)
		}
		if adm.bound_ready {
			adm.posed_frame = max(u64)
			_adm_skin_pose(adm, m, owner_h, force_cpu = true)
		}
	}
	if len(adm.posed) == len(m.bind_vertices) {
		return adm.posed[:], m.bind_indices, m, true
	}
	return m.bind_vertices, m.bind_indices, m, true
}

