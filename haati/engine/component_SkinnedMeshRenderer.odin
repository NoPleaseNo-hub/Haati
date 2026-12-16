package engine

// SkinnedMeshRenderer: draws a mesh deformed by a skeleton of transforms.
//
// Skinning runs on the GPU (gfx/skinning.odin). Every frame the joint matrix
// palette is uploaded and a compute pass writes the posed vertices into a
// per-renderer vertex buffer, which the ordinary mesh pipeline then draws: no
// vertex format change and no shader variant in the graphics pipelines.
//
// JOINTS ARE SCENE TRANSFORMS, found by NAME, the same way animation channels
// find theirs. So a skinned character animates through the existing clip and
// TimelineAnimator paths with nothing added: a clip moves the joint transforms,
// this reads them.
//
// The renderer's OWN transform does not move the mesh. Skin matrices already
// carry each joint's world transform, so the result is world space and the
// draw uses an identity model matrix. Moving a character means moving its root
// bone, which is the glTF rule and Unity's.

import "core:math/linalg"
import "core:slice"
import gfx "gfx"
import "log"

@(component={menu="Mesh/SkinnedMeshRenderer"})
@(typ_guid={guid = "5f2e77c4-8a3b-4d19-9e06-1c7b4a2f3d85"})
SkinnedMeshRenderer :: struct {
    using base: CompData,

    // One material per submesh, like MeshRenderer.
    materials: [dynamic]Asset_GUID `ext:"mat" expand`,

    // Where joint names are resolved from. Unset searches the parent's subtree,
    // which is where an extracted glTF puts the armature next to the mesh.
    root_bone:    Ref_Local `ref:"Transform"`,
    cast_shadows: bool,

    // Runtime. `joints` is parallel to the mesh's joint_names, `gpu` holds the
    // palette and posed vertex buffers on the GPU.
    joints:      [dynamic]Transform_Handle `json:"-" inspect:"-"`,
    gpu:         gfx.Skinned_Mesh `json:"-" inspect:"-"`,
    bound_guid:  Asset_GUID `json:"-" inspect:"-"`, // what `joints` was built for
    bound_part:  i32 `json:"-" inspect:"-"`,
    bound_root:             Transform_Handle `json:"-" inspect:"-"`, // the subtree it searched
    bound_ready:            bool `json:"-" inspect:"-"`,
    joints_bound:           bool `json:"-" inspect:"-"`, // true only when `joints` holds resolved Transform handles
    posed_frame:            u64 `json:"-" inspect:"-"`, // gfx.frame_index the skinning last ran in
    external_palette_frame: u64 `json:"-" inspect:"-"`, // gfx.frame_index external Motion/Rig palette was submitted in
    // The skin matrices the posed buffer was built from. A frame whose palette
    // is equal keeps the buffer: an idle pose costs one palette build and
    // compare, not an upload and a dispatch.
    palette:     [dynamic]matrix[4, 4]f32 `json:"-" inspect:"-"`,
    // World bounds of the posed mesh, computed by _skin_pose from the palette
    // and the bind-pose box (see there). Kept because the skinned bounds are
    // the only ones that describe where the mesh actually IS — the mesh's own
    // aabb is the bind pose in the skeleton's space, which a posed character
    // has usually left entirely. `posed_ok` says they have been computed.
    posed_min:   [3]f32 `json:"-" inspect:"-"`,
    posed_max:   [3]f32 `json:"-" inspect:"-"`,
    posed_ok:    bool `json:"-" inspect:"-"`,
    // Version hash of owner/root_bone/joint transforms at last `_skin_pose`, so
    // offscreen Transform-driven characters moving back into view are never culled
    // against stale previous-frame bounds.
    posed_joints_ver: u64 `json:"-" inspect:"-"`,
}

// World-space bounds of the skinned mesh as of the last pose. The skin
// matrices produce world space directly (see _skin_pose), which is why the
// draw command uses an identity model and why nothing is transformed here.
//
// False until the renderer has been skinned at least once. Before that the
// only bounds available are the bind pose's, which sit wherever the skeleton
// was authored rather than where the object is, so this reports nothing rather
// than reporting somewhere wrong.
skinned_mesh_world_bounds :: proc(smr: ^SkinnedMeshRenderer) -> (lo, hi: [3]f32, ok: bool) {
    if smr == nil || !smr.posed_ok do return {}, {}, false
    return smr.posed_min, smr.posed_max, true
}

reset_SkinnedMeshRenderer :: proc(smr: ^SkinnedMeshRenderer) {
    smr.cast_shadows = true
    smr.posed_frame = max(u64)
    smr.external_palette_frame = max(u64)
}

on_destroy_SkinnedMeshRenderer :: proc(smr: ^SkinnedMeshRenderer) {
    cleanup_SkinnedMeshRenderer(smr)
}

cleanup_SkinnedMeshRenderer :: proc(smr: ^SkinnedMeshRenderer) {
    gfx.skinned_mesh_destroy(&smr.gpu)
    delete(smr.joints)
    delete(smr.palette)
    if smr.materials != nil do delete(smr.materials)
    comp_zero(smr)
}

// False when a joint that RESOLVED at bind time is dead now: the skeleton was
// rebuilt under us by a delete and recreate, an undo, or a prefab reload.
// Holding the dead handle would pose that joint's bind pose forever, so the
// binding is thrown away and the names are resolved again.
//
// A joint that never resolved stays zero and is not a reason to rebind — it is
// already reported at bind time and rebinding would just repeat the search.
skin_joints_alive :: proc(smr: ^SkinnedMeshRenderer) -> bool {
    w := ctx_world()
    for h in smr.joints {
        if h == {} do continue
        if !pool_valid(&w.transforms, Handle(h)) do return false
    }
    return true
}

// Re-resolve the joints by name. Renaming a bone is not observable from here —
// no hierarchy version exists and names are written directly — so a rename after
// bind needs this. A deleted joint or a repointed root bone rebinds on its own.
@(inspector_button={label="Rebind Joints", row=-1})
skinned_mesh_rebind :: proc(smr: ^SkinnedMeshRenderer) {
    gfx.skinned_mesh_destroy(&smr.gpu)
    smr.bound_ready = false
}

// Depth-first search for a transform by name.
@(private = "file")
_bone_by_name :: proc(h: Transform_Handle, name: string) -> (Transform_Handle, bool) {
    return transform_find_descendant_by_name(h, name)
}

// Builds a flat pre-order name->Transform_Handle table in O(N) so _skin_bind resolves
// all M joints in O(N + M) instead of repeating a full recursive DFS per joint (CMPX-06).
@(private = "file")
_populate_bone_map :: proc(w: ^World, h: Transform_Handle, table: ^map[string]Transform_Handle) {
    t := pool_get(&w.transforms, Handle(h))
    if t == nil do return
    if len(t.name) > 0 && (t.name not_in table^) {
        table^[t.name] = h
    }
    for ch in t.children {
        _populate_bone_map(w, Transform_Handle(ch.handle), table)
    }
}

// Resolves a `Ref_Local` handle that may point either directly at a `Transform`
// or at a component on an entity into its owning `Transform_Handle`.
resolve_ref_local_transform :: proc(w: ^World, h: Handle) -> Transform_Handle {
    if w == nil || h == {} do return {}
    if h.type_key == .Transform {
        return pool_valid(&w.transforms, h) ? Transform_Handle(h) : {}
    }
    if world_pool_valid(w, h) {
        if base := cast(^CompData)world_pool_get(w, h); base != nil && pool_valid(&w.transforms, Handle(base.owner)) {
            return base.owner
        }
    }
    return {}
}

// The subtree joint names are looked up in: the explicit root bone, else the
// renderer's parent (mesh and armature usually sit side by side), else the
// renderer itself.
@(private = "file")
_skin_search_root :: proc(smr: ^SkinnedMeshRenderer) -> Transform_Handle {
    w := ctx_world()
    if root_h := resolve_ref_local_transform(w, smr.root_bone.handle); root_h != {} {
        return root_h
    }
    if t := pool_get(&w.transforms, Handle(smr.owner)); t != nil && t.parent.handle != {} {
        return Transform_Handle(t.parent.handle)
    }
    return smr.owner
}

// Resolve every joint name to a transform and allocate the skinning buffers.
// Rebuilt when the referenced mesh changes; a joint that never resolves stays
// zero and contributes its bind pose, so a partial skeleton deforms what it
// can rather than collapsing the mesh.
@(private = "file")
_smr_on_mesh_reimported :: proc(guid: Asset_GUID) {
    w := ctx_world()
    if w == nil do return
    pool := skinned_mesh_renderers(w)
    if pool == nil do return
    it := pool_iterator(pool)
    for smr, _ in pool_next(&it) {
        if smr.bound_guid != guid do continue
        gfx.skinned_mesh_destroy(&smr.gpu)
        clear(&smr.joints)
        clear(&smr.palette)
        smr.bound_ready = false
        smr.joints_bound = false
        smr.posed_ok = false
        smr.posed_frame = max(u64)
        smr.external_palette_frame = max(u64)
    }
}

@(private = "file")
_smr_ensure_reimport_hook :: proc() {
    @(static) hooked := false
    if !hooked {
        hooked = true
        asset_pipeline_add_reimport_hook(_smr_on_mesh_reimported)
    }
}

@(private = "file")
_smr_gpu_matches_mesh :: #force_inline proc(smr: ^SkinnedMeshRenderer, mesh: ^Mesh) -> bool {
    if gfx.device() == nil do return true
    return smr.gpu.mesh.ibuf == mesh.gpu.ibuf &&
           smr.gpu.vertex_count == mesh.skin_gpu.vertex_count &&
           smr.gpu.mesh.index_count == mesh.gpu.index_count
}

@(private = "file")
_skin_bind :: proc(smr: ^SkinnedMeshRenderer, mesh: ^Mesh, guid: Asset_GUID, part: i32) -> bool {
    _smr_ensure_reimport_hook()
    root := _skin_search_root(smr)
    // The search root counts as part of the binding: repointing root_bone must
    // re-resolve the joints, not keep the ones found under the old subtree.
    // Also validate borrowed `mesh.gpu.ibuf` & counts so hot-reimported meshes never cause GPU UAF.
    if smr.bound_ready && smr.joints_bound && smr.bound_guid == guid && smr.bound_part == part && smr.bound_root == root && _smr_gpu_matches_mesh(smr, mesh) {
        return true
    }
    gfx.skinned_mesh_destroy(&smr.gpu)
    clear(&smr.joints)
    // A new buffer holds nothing yet, so the next pose is built whatever it is.
    clear(&smr.palette)
    smr.bound_ready = false
    smr.joints_bound = false
    smr.posed_ok = false

    w := ctx_world()
    bone_map := make(map[string]Transform_Handle, max(len(mesh.joint_names) * 2, 32), context.temp_allocator)
    if w != nil && root != {} {
        _populate_bone_map(w, root, &bone_map)
    }

    missing := 0
    if smr.joints == nil do smr.joints = make([dynamic]Transform_Handle)
    for name in mesh.joint_names {
        h, ok := bone_map[name]
        if !ok do missing += 1
        append(&smr.joints, h)
    }
    if missing > 0 {
        log.infof("[Skin] %d of %d joints not found under %q — those vertices keep their bind pose",
            missing, len(mesh.joint_names), _transform_name(root))
    }

    smr.gpu = gfx.skinned_mesh_create(int(mesh.skin_gpu.vertex_count), len(mesh.inverse_binds), mesh.gpu.ibuf, mesh.gpu.index_count)
    if smr.gpu.index_count == 0 do return false

    smr.bound_guid, smr.bound_part, smr.bound_root, smr.bound_ready, smr.joints_bound = guid, part, root, true, true
    smr.posed_frame = max(u64)
    smr.external_palette_frame = max(u64)
    return true
}

// Arvo's O(1) center + abs-extent AABB projection per joint.
// Uses tight per-joint bind-space AABBs when available (avoiding 3x-5x full-body inflation),
// falling back to the mesh bind AABB only when per-joint bounds are absent.
skinned_mesh_compute_world_bounds :: proc(mesh: ^Mesh, palette: []matrix[4, 4]f32) -> (lo, hi: [3]f32, ok: bool) {
    if mesh == nil || len(palette) == 0 do return {}, {}, false
    lo = [3]f32{max(f32), max(f32), max(f32)}
    hi = [3]f32{-max(f32), -max(f32), -max(f32)}
    has_per_joint := len(mesh.skeleton.joint_aabb_valid) == len(palette) &&
                     len(mesh.skeleton.joint_aabb_min) == len(palette) &&
                     len(mesh.skeleton.joint_aabb_max) == len(palette)
    any_box := false
    if has_per_joint {
        for m, j in palette {
            if !mesh.skeleton.joint_aabb_valid[j] do continue
            bc := (mesh.skeleton.joint_aabb_min[j] + mesh.skeleton.joint_aabb_max[j]) * 0.5
            be := (mesh.skeleton.joint_aabb_max[j] - mesh.skeleton.joint_aabb_min[j]) * 0.5
            wc := (m * [4]f32{bc.x, bc.y, bc.z, 1.0}).xyz
            we := [3]f32{
                abs(m[0, 0]) * be.x + abs(m[0, 1]) * be.y + abs(m[0, 2]) * be.z,
                abs(m[1, 0]) * be.x + abs(m[1, 1]) * be.y + abs(m[1, 2]) * be.z,
                abs(m[2, 0]) * be.x + abs(m[2, 1]) * be.y + abs(m[2, 2]) * be.z,
            }
            lo = linalg.min(lo, wc - we)
            hi = linalg.max(hi, wc + we)
            any_box = true
        }
    }
    if !any_box {
        bind_center := (mesh.aabb_min + mesh.aabb_max) * 0.5
        bind_ext    := (mesh.aabb_max - mesh.aabb_min) * 0.5
        for m in palette {
            wc := (m * [4]f32{bind_center.x, bind_center.y, bind_center.z, 1.0}).xyz
            we := [3]f32{
                abs(m[0, 0]) * bind_ext.x + abs(m[0, 1]) * bind_ext.y + abs(m[0, 2]) * bind_ext.z,
                abs(m[1, 0]) * bind_ext.x + abs(m[1, 1]) * bind_ext.y + abs(m[1, 2]) * bind_ext.z,
                abs(m[2, 0]) * bind_ext.x + abs(m[2, 1]) * bind_ext.y + abs(m[2, 2]) * bind_ext.z,
            }
            lo = linalg.min(lo, wc - we)
            hi = linalg.max(hi, wc + we)
        }
    }
    return lo, hi, true
}

// Submits a precomputed skin palette (e.g. from MotionPlayer Stage 4 / Body Harmonics)
// without walking scene Transform hierarchies. Marks `external_palette_frame` so
// `skinned_mesh_collect` preserves the submitted palette for the current frame.
skinned_mesh_submit_palette :: proc(
    smr:     ^SkinnedMeshRenderer,
    mesh:    ^Mesh,
    guid:    Asset_GUID,
    part:    i32,
    palette: []matrix[4, 4]f32,
) -> bool {
    if smr == nil || mesh == nil || len(palette) == 0 do return false
    _smr_ensure_reimport_hook()
    joint_cap := max(len(mesh.inverse_binds), len(palette))
    if !smr.bound_ready || smr.bound_guid != guid || smr.bound_part != part || !_smr_gpu_matches_mesh(smr, mesh) || (gfx.device() != nil && int(smr.gpu.joint_count) < joint_cap) {
        gfx.skinned_mesh_destroy(&smr.gpu)
        clear(&smr.joints)
        clear(&smr.palette)
        smr.bound_ready = false
        smr.joints_bound = false
        smr.posed_ok = false
        smr.bound_guid = guid
        smr.bound_part = part
        smr.bound_root = smr.owner
        if gfx.device() != nil && mesh.skin_gpu.vertex_count > 0 && mesh.gpu.ibuf != nil {
            smr.gpu = gfx.skinned_mesh_create(int(mesh.skin_gpu.vertex_count), joint_cap, mesh.gpu.ibuf, mesh.gpu.index_count)
            if smr.gpu.index_count == 0 do return false
        }
        smr.bound_ready = true
    }

    if slice.equal(palette, smr.palette[:]) && smr.posed_ok {
        if gfx.device() != nil && mesh.skin_gpu.bind != nil && smr.gpu.queued_frame != gfx.frame_index {
            gfx.skinned_mesh_pose(&smr.gpu, mesh.skin_gpu, smr.palette[:])
        }
        smr.posed_frame = gfx.frame_index
        smr.external_palette_frame = gfx.frame_index
        return true
    }

    if smr.palette == nil do smr.palette = make([dynamic]matrix[4, 4]f32)
    resize(&smr.palette, len(palette))
    copy(smr.palette[:], palette)

    smr.posed_min, smr.posed_max, smr.posed_ok = skinned_mesh_compute_world_bounds(mesh, palette)
    if gfx.device() != nil && mesh.skin_gpu.bind != nil {
        gfx.skinned_mesh_pose(&smr.gpu, mesh.skin_gpu, palette)
    }
    smr.posed_frame = gfx.frame_index
    smr.external_palette_frame = gfx.frame_index
    return true
}

@(private = "file")
_transform_name :: proc(h: Transform_Handle) -> string {
    w := ctx_world()
    t := pool_get(&w.transforms, Handle(h))
    return t != nil ? t.name : "<gone>"
}

@(private = "file")
_skin_joints_ver_hash :: proc(w: ^World, smr: ^SkinnedMeshRenderer) -> u64 {
    if w == nil || smr == nil do return 0
    h: u64 = 14695981039346656037
    if pool_valid(&w.transforms, Handle(smr.owner)) {
        _, v := _transform_world_with_ver(w, smr.owner)
        h = (h ~ u64(v)) * 1099511628211
    }
    if root_h := resolve_ref_local_transform(w, smr.root_bone.handle); root_h != {} {
        _, v := _transform_world_with_ver(w, root_h)
        h = (h ~ u64(v)) * 1099511628211
    }
    for jh in smr.joints {
        if jh == {} || !pool_valid(&w.transforms, Handle(jh)) do continue
        _, v := _transform_world_with_ver(w, jh)
        h = (h ~ u64(v)) * 1099511628211
    }
    if h == 0 do h = 1
    return h
}

// Build the palette from the current joint world transforms and, when it
// changed, upload it and run the skinning pass.
@(private = "file")
_skin_pose :: proc(smr: ^SkinnedMeshRenderer, mesh: ^Mesh) {
    w := ctx_world()
    fallback_m := linalg.MATRIX4F32_IDENTITY
    if w != nil {
        if root_h := resolve_ref_local_transform(w, smr.root_bone.handle); root_h != {} {
            tw := transform_world(root_h)
            fallback_m = trs_matrix(tw.position, tw.rotation, tw.scale)
        } else if pool_valid(&w.transforms, Handle(smr.owner)) {
            tw := transform_world(smr.owner)
            fallback_m = trs_matrix(tw.position, tw.rotation, tw.scale)
        }
    }
    // skin[j] = joint world * inverse bind. The inverse bind puts a vertex into
    // the joint's local space at bind time, the world matrix puts it back where
    // the joint is now. Missing joints fall back to root_bone / owner transform.
    palette := make([]matrix[4, 4]f32, len(mesh.inverse_binds), context.temp_allocator)
    for j in 0 ..< len(palette) {
        palette[j] = fallback_m
        if j >= len(smr.joints) do continue
        h := smr.joints[j]
        if !pool_valid(&w.transforms, Handle(h)) do continue
        tw := transform_world(h)
        palette[j] = trs_matrix(tw.position, tw.rotation, tw.scale) * mesh.inverse_binds[j]
    }
    if slice.equal(palette, smr.palette[:]) {
        if gfx.device() != nil && mesh.skin_gpu.bind != nil && smr.gpu.queued_frame != gfx.frame_index {
            gfx.skinned_mesh_pose(&smr.gpu, mesh.skin_gpu, smr.palette[:])
        }
        return
    }
    if smr.palette == nil do smr.palette = make([dynamic]matrix[4, 4]f32)
    resize(&smr.palette, len(palette))
    copy(smr.palette[:], palette)

    if lo, hi, ok := skinned_mesh_compute_world_bounds(mesh, palette); ok {
        smr.posed_min, smr.posed_max, smr.posed_ok = lo, hi, true
    }

    gfx.skinned_mesh_pose(&smr.gpu, mesh.skin_gpu, palette)
}

// Hand every enabled SkinnedMeshRenderer's draw to `out`. Called from the
// render collector once PER VIEW, so the draw command is appended for each
// view but the skinning itself runs once per frame per renderer — the frame
// stamp below. Skinning is a pure function of the bind pose and the current
// joint transforms, so a second view in the same frame would upload the same
// palette and dispatch the same pass again.
skinned_mesh_collect :: proc(out: ^[dynamic]Render_Command, view: Render_View) {
    w := ctx_world()
    it := pool_iterator(skinned_mesh_renderers(w))
    for smr, _ in pool_next(&it) {
        if !smr.enabled do continue
        t := pool_get(&w.transforms, Handle(smr.owner))
        if t == nil || !transform_active_in_hierarchy(smr.owner) do continue
        if t.render_layer & view.layer_mask == 0 do continue

        _, mf := transform_get_comp(Transform_Handle(smr.owner), MeshFilter)
        if mf == nil || asset_guid_is_empty(mf.mesh.guid) do continue
        part, part_ok := mesh_filter_part(mf)
        if !part_ok do continue
        mesh, mesh_ok := mesh_load(mf.mesh.guid, part)
        if !mesh_ok || !mesh_is_skinned(mesh) do continue

        if !(smr.external_palette_frame == gfx.frame_index && smr.bound_ready && smr.bound_guid == mf.mesh.guid && smr.bound_part == part && _smr_gpu_matches_mesh(smr, mesh)) {
            // Checked before the bind, so a frame is never drawn through a palette
            // that holds a dead joint.
            if smr.bound_ready && (!smr.joints_bound || !skin_joints_alive(smr)) {
                gfx.skinned_mesh_destroy(&smr.gpu)
                smr.bound_ready = false
            }
            if !_skin_bind(smr, mesh, mf.mesh.guid, part) do continue
            cur_ver := _skin_joints_ver_hash(w, smr)
            if smr.posed_ok && smr.posed_joints_ver == cur_ver && smr.posed_joints_ver != 0 &&
                !render_view_frustum_test_aabb(view, smr.posed_min, smr.posed_max, linalg.MATRIX4F32_IDENTITY) {
                continue
            }
            if smr.posed_frame != gfx.frame_index {
                _skin_pose(smr, mesh)
                smr.posed_frame = gfx.frame_index
                smr.posed_joints_ver = cur_ver
            }
        }
        if smr.posed_ok && !render_view_frustum_test_aabb(view, smr.posed_min, smr.posed_max, linalg.MATRIX4F32_IDENTITY) {
            continue
        }

        // Identity model: skin matrices already produced world space.
        append(out, Render_Command{
            owner   = Transform_Handle(smr.owner),
            variant = Draw_Mesh{
                mesh             = mf.mesh.guid,
                part             = part,
                materials        = smr.materials[:],
                model            = linalg.MATRIX4F32_IDENTITY,
                skinned          = &smr.gpu.mesh,
                no_shadow        = !smr.cast_shadows,
                has_world_bounds = smr.posed_ok,
                world_bounds_min = smr.posed_min,
                world_bounds_max = smr.posed_max,
            },
        })
    }
}
