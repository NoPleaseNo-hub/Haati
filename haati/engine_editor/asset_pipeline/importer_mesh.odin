package asset_pipeline

// glTF mesh importer (docs/SDL3Renderer.md #5, docs/Meshes.md). One import
// writes:
// - the WHOLE-MODEL artifact (<guid>.bin): every node's world transform baked
//   into one vertex blob — what MeshFilter.part == 0 draws;
// - one PART artifact per glTF mesh (<guid>_m<i>.bin): vertices left in
//   node-local space, so a transform hierarchy (extracted scene, animation)
//   positions them at draw time — MeshFilter.part == i+1.
// Indices are grouped BY MATERIAL into submeshes (Unity model: primitives
// sharing a glTF material merge into one submesh, ordered by first
// appearance — across the file for the whole model, within the mesh for a
// part). MeshRenderer.materials assigns one Material asset per submesh.
// Prefer .glb: a .gltf + external .bin pair works, but the .bin gets its own
// (harmless) guid/meta from the AssetDB walk.
//
// The artifact FORMAT (header, submesh record, magic, parse) lives in the
// engine (asset_importer_mesh.odin) — runtime mesh loading reads it.

import cgltf "vendor:cgltf"
import "core:fmt"
import "core:math/linalg"
import "core:strings"
import "haati:engine"
import gfx "haati:engine/gfx"
import "haati:engine/log"

_import_mesh :: proc(source_path: string, artifact_path: string, settings: rawptr) -> bool {
    mesh_settings := settings != nil ? (cast(^engine.MeshSettings)settings)^ : engine.default_mesh_settings()
    scale := mesh_settings.scale > 0 ? mesh_settings.scale : 1

    path_c := strings.clone_to_cstring(source_path, context.temp_allocator)
    opts := cgltf.options{}
    data, parse_res := cgltf.parse_file(opts, path_c)
    if parse_res != .success {
        fmt.printf("[Pipeline] Failed to parse glTF: %s (%v)\n", source_path, parse_res)
        return false
    }
    defer cgltf.free(data)

    if load_res := cgltf.load_buffers(opts, data, path_c); load_res != .success {
        if load_res == .file_not_found {
            log.errorf("[Pipeline] glTF buffer file missing for %s — a .gltf references an external .bin that must sit next to it (or use .glb)", source_path)
        } else {
            log.errorf("[Pipeline] Failed to load glTF buffers: %s (%v)", source_path, load_res)
        }
        return false
    }

    // Whole model: every mesh node baked through its world transform, buckets
    // ordered by material first-appearance across the file.
    whole := _mesh_build_make()
    for &node in data.nodes {
        if node.mesh == nil do continue

        world_flat: [16]f32
        cgltf.node_transform_world(&node, &world_flat[0])
        world := transmute(matrix[4, 4]f32)world_flat // cgltf is column-major, same as Odin

        // Merge skin joints (deduplicated by cgltf node pointer) and remap JOINTS_0 indices
        // so multi-skin glTF whole-model imports (`part == 0`) never cross-corrupt palettes.
        joint_remap: []u16
        if node.skin != nil {
            joint_remap = _mesh_take_skin(&whole, node.skin, scale)
        }
        if !_mesh_append_mesh(&whole, node.mesh, world, scale, source_path, node.skin, joint_remap) do return false
    }

    total_indices := 0
    for &b in whole.buckets {
        total_indices += len(b.indices)
    }
    if len(whole.vertices) == 0 || total_indices == 0 {
        fmt.printf("[Pipeline] glTF has no triangle geometry: %s\n", source_path)
        return false
    }

    engine._ensure_artifact_dir(artifact_path)
    if !_mesh_write_artifact(artifact_path, &whole) do return false
    fmt.printf("[Pipeline] Imported mesh: %s -> %s (%d verts, %d submeshes)\n",
        source_path, artifact_path, len(whole.vertices), len(whole.buckets))

    // Parts: one artifact per glTF mesh in NODE-LOCAL space (identity
    // transform) — a MeshFilter part reference draws it under its own
    // transform. Meshes several nodes share import once.
    for &mesh, mi in data.meshes {
        part := _mesh_build_make()
        // The skin belongs to the NODE, not the mesh, so find a node using
        // this mesh to learn whether it is skinned.
        part_skin: ^cgltf.skin
        for &node in data.nodes {
            if node.mesh == &mesh && node.skin != nil {
                part_skin = node.skin
                break
            }
        }
        if part_skin != nil do _ = _mesh_take_skin(&part, part_skin, scale)
        if !_mesh_append_mesh(&part, &mesh, linalg.MATRIX4F32_IDENTITY, scale, source_path, part_skin) do return false
        if len(part.vertices) == 0 do continue
        part_path := engine.mesh_part_artifact_path(artifact_path, mi, context.temp_allocator)
        if !_mesh_write_artifact(part_path, &part) do return false
    }

    // Maintain the part id table in the settings (the driver persists the
    // refinement to the meta): file order, ids preserved by NAME across
    // reimports so DCC reorders never retarget a MeshFilter. First mint is
    // index + 1, new names continue past the highest id. The settings
    // instance lives on the import call's temp allocator
    // (_read_import_meta) — the refined table does too, and the driver
    // marshals it to the meta right after the run.
    // One artifact per glTF animation, through the animation package's baker
    // (importer_registry.odin). A model with clips and no baker still lists
    // them below, so their guids exist and references keep resolving.
    if gltf_clip_baker != nil {
        for &an, ai in data.animations {
            out := engine.mesh_clip_artifact_path(artifact_path, ai, context.temp_allocator)
            // The clip's settings from the meta, matched by name (the list is
            // rebuilt below, so this reads the incoming one).
            clip_settings: engine.Opaque_TLV
            if settings != nil {
                name := an.name != nil ? string(an.name) : fmt.tprintf("anim_%d", ai)
                for c in (cast(^engine.MeshSettings)settings).clips do if c.name == name { clip_settings = c.settings; break }
            }
            if !gltf_clip_baker(data, &an, clip_settings, out, scale) {
                fmt.printf("[Pipeline] Failed to bake clip %d of %s\n", ai, source_path)
                return false
            }
        }
    }

    if settings != nil {
        ms := cast(^engine.MeshSettings)settings
        old := ms.parts
        old_clips := ms.clips
        ms.parts = make([dynamic]engine.Mesh_Part, context.temp_allocator)
        ms.clips = make([dynamic]engine.Mesh_Clip, context.temp_allocator)
        // Parts and clips share one id space (a sub-asset id must be unique
        // within its model), so both allocate above everything already used.
        max_id := engine.Local_ID(0)
        for p in old do max_id = max(max_id, p.id)
        for c in old_clips do max_id = max(max_id, c.id)
        for &mesh, mi in data.meshes {
            name := mesh.name != nil ? string(mesh.name) : fmt.tprintf("mesh_%d", mi)
            id := engine.Local_ID(0)
            for p in old do if p.name == name { id = p.id; break }
            if id == 0 {
                id = len(old) == 0 && len(old_clips) == 0 ? engine.Local_ID(mi + 1) : max_id + 1
                max_id = max(max_id, id)
            }
            append(&ms.parts, engine.Mesh_Part{id = id, name = strings.clone(name, context.temp_allocator)})
        }
        // Clips keep id, guid AND settings by name: the guid is what scenes
        // reference, and it must survive every reimport. Real clips first, in
        // file order (mesh_clip_index relies on it), orphans after.
        matched := make([]bool, len(old_clips), context.temp_allocator)
        for &an, ai in data.animations {
            name := an.name != nil ? string(an.name) : fmt.tprintf("anim_%d", ai)
            entry := engine.Mesh_Clip{name = strings.clone(name, context.temp_allocator)}
            for c, ci in old_clips do if c.name == name {
                entry.id, entry.guid, entry.settings = c.id, c.guid, c.settings
                matched[ci] = true
                break
            }
            if entry.id == 0 {
                max_id += 1
                entry.id = max_id
            }
            if entry.guid == {} do entry.guid = engine.asset_db_new_guid()
            append(&ms.clips, entry)
        }
        // A clip the model lost keeps its entry as an orphan, so references
        // to it still name something and it can be remapped to a renamed clip.
        for c, ci in old_clips {
            if matched[ci] do continue
            o := c
            o.orphan = true
            append(&ms.clips, o)
        }
    }
    return true
}

@(private = "file")
_mesh_build_make :: proc() -> _Mesh_Build {
    return {
        vertices         = make([dynamic]gfx.Vertex, context.temp_allocator),
        buckets          = make([dynamic]_Submesh_Bucket, context.temp_allocator),
        skin             = nil, // stays nil until a skin is taken
        joint_names      = make([dynamic]string, context.temp_allocator),
        inverse_binds    = make([dynamic]matrix[4, 4]f32, context.temp_allocator),
        parent_indices   = make([dynamic]i16, context.temp_allocator),
        topo_order       = make([dynamic]u16, context.temp_allocator),
        rest_local_pos   = make([dynamic][3]f32, context.temp_allocator),
        rest_local_rot   = make([dynamic][4]f32, context.temp_allocator),
        rest_local_scale = make([dynamic][3]f32, context.temp_allocator),
    }
}

@(private = "file")
_normalize_quat_xyzw :: proc(q: [4]f32) -> [4]f32 {
    len_sq := q.x * q.x + q.y * q.y + q.z * q.z + q.w * q.w
    if len_sq > 1e-12 {
        return q / linalg.sqrt(len_sq)
    }
    return {0, 0, 0, 1}
}

@(private = "file")
_decompose_trs :: proc(m: matrix[4, 4]f32) -> (pos: [3]f32, rot: [4]f32, scl: [3]f32) {
    pos = m[3].xyz
    c0 := m[0].xyz
    c1 := m[1].xyz
    c2 := m[2].xyz
    sx := linalg.length(c0)
    sy := linalg.length(c1)
    sz := linalg.length(c2)
    // Flip Z axis on negative-determinant bases so rotation_from_matrix3 stays orthonormal (+1 det).
    if linalg.dot(linalg.cross(c0, c1), c2) < 0 {
        sz = -sz
        c2 = -c2
    }
    scl = {sx, sy, sz}
    r0 := (c0 / sx) if abs(sx) > 1e-6 else [3]f32{1, 0, 0}
    r1 := (c1 / sy) if abs(sy) > 1e-6 else [3]f32{0, 1, 0}
    r2 := (c2 / abs(sz)) if abs(sz) > 1e-6 else [3]f32{0, 0, 1}
    rot_mat := matrix[3, 3]f32{
        r0.x, r1.x, r2.x,
        r0.y, r1.y, r2.y,
        r0.z, r1.z, r2.z,
    }
    rot = _normalize_quat_xyzw(engine.quat_from_native(linalg.quaternion_from_matrix3(rot_mat)))
    return pos, rot, scl
}

// Record a skin's joints, inverse binds, and embedded hierarchy/rest TRS on the
// build. Vertex `JOINTS_0` indices index `skin.joints`, so skin joint order is
// preserved and `topo_order` stores parent-before-child evaluation order.
@(private = "file")
_mesh_take_skin :: proc(build: ^_Mesh_Build, skin: ^cgltf.skin, scale: f32) -> (joint_remap: []u16) {
    if skin == nil || len(skin.joints) == 0 do return nil
    if build.skin == nil {
        build.skin = make([dynamic]engine.Mesh_Skin_Vertex, context.temp_allocator)
        build.skin_node_to_idx = make(map[^cgltf.node]i16, max(len(skin.joints) * 2, 16), context.temp_allocator)
        build.skin_nodes = make([dynamic]^cgltf.node, 0, len(skin.joints), context.temp_allocator)
    }

    j_count := len(skin.joints)
    remap := make([]u16, j_count, context.temp_allocator)
    identity := true
    added_any := false

    // Pass 1: register any new joint nodes from `skin` into `build` so parent lookup sees them all.
    new_local_indices := make([dynamic]int, 0, j_count, context.temp_allocator)
    for joint, ji in skin.joints {
        if existing, ok := build.skin_node_to_idx[joint]; ok {
            remap[ji] = u16(existing)
            if int(existing) != ji do identity = false
        } else {
            new_idx := len(build.skin_nodes)
            build.skin_node_to_idx[joint] = i16(new_idx)
            append(&build.skin_nodes, joint)
            remap[ji] = u16(new_idx)
            if new_idx != ji do identity = false
            append(&new_local_indices, ji)
            added_any = true
        }
    }

    if !added_any {
        return identity ? nil : remap
    }

    for ji in new_local_indices {
        joint := skin.joints[ji]
        name := joint.name != nil ? string(joint.name) : ""
        if name == "" do name = fmt.tprintf("joint_%d", int(remap[ji]))
        append(&build.joint_names, name)

        m := linalg.MATRIX4F32_IDENTITY
        if skin.inverse_bind_matrices != nil {
            flat: [16]f32
            _ = cgltf.accessor_read_float(skin.inverse_bind_matrices, uint(ji), &flat[0], 16)
            m = transmute(matrix[4, 4]f32)flat
        }
        m[0, 3] *= scale
        m[1, 3] *= scale
        m[2, 3] *= scale
        append(&build.inverse_binds, m)
    }

    // Recompute parent links and rest local TRS across ALL merged skin joints so a subset skin
    // appearing before the full-body skin never leaves shared joints orphaned from later-added parents.
    total_j := len(build.skin_nodes)
    clear(&build.parent_indices)
    clear(&build.rest_local_pos)
    clear(&build.rest_local_rot)
    clear(&build.rest_local_scale)
    for joint in build.skin_nodes {
        p_idx: i16 = -1
        curr := joint.parent
        for curr != nil {
            if idx, ok := build.skin_node_to_idx[curr]; ok {
                p_idx = idx
                break
            }
            curr = curr.parent
        }
        append(&build.parent_indices, p_idx)

        pos: [3]f32
        rot: [4]f32 = {0, 0, 0, 1}
        scl: [3]f32 = {1, 1, 1}
        if p_idx >= 0 {
            parent_node := build.skin_nodes[p_idx]
            if joint.parent == parent_node {
                if joint.has_matrix {
                    lm := transmute(matrix[4, 4]f32)joint.matrix_
                    pos, rot, scl = _decompose_trs(lm)
                } else {
                    if joint.has_translation do pos = joint.translation
                    if joint.has_rotation do rot = _normalize_quat_xyzw(joint.rotation)
                    if joint.has_scale do scl = joint.scale
                }
            } else {
                // Fold intermediate non-joint nodes between parent joint and child joint.
                pw_flat, cw_flat: [16]f32
                cgltf.node_transform_world(parent_node, &pw_flat[0])
                cgltf.node_transform_world(joint, &cw_flat[0])
                pw := transmute(matrix[4, 4]f32)pw_flat
                cw := transmute(matrix[4, 4]f32)cw_flat
                pos, rot, scl = _decompose_trs(linalg.inverse(pw) * cw)
            }
        } else {
            // Root skin joint: fold any non-joint Armature ancestor transform (e.g. Blender 0.01 scale / 90deg X).
            w_flat: [16]f32
            cgltf.node_transform_world(joint, &w_flat[0])
            pos, rot, scl = _decompose_trs(transmute(matrix[4, 4]f32)w_flat)
        }
        // Uniform-scale conjugation S(s) * L * S(1/s) scales local translation by import_scale.
        pos *= scale
        append(&build.rest_local_pos, pos)
        append(&build.rest_local_rot, rot)
        append(&build.rest_local_scale, scl)
    }

    // Deterministic parent-before-child topological order across all merged joints.
    clear(&build.topo_order)
    if total_j > 0 {
        placed := make([]bool, total_j, context.temp_allocator)
        for len(build.topo_order) < total_j {
            progressed := false
            for ji in 0 ..< total_j {
                if placed[ji] do continue
                p := int(build.parent_indices[ji])
                if p < 0 || placed[p] {
                    placed[ji] = true
                    append(&build.topo_order, u16(ji))
                    progressed = true
                }
            }
            if !progressed {
                // Defensive cycle breaker so corrupt glTF graphs still remain valid.
                for ji in 0 ..< total_j {
                    if !placed[ji] {
                        build.parent_indices[ji] = -1
                        placed[ji] = true
                        append(&build.topo_order, u16(ji))
                        break
                    }
                }
            }
        }
    }
    return identity ? nil : remap
}

// One material-keyed index bucket (nil = "no material") of a build in flight.
_Submesh_Bucket :: struct {
    material: ^cgltf.material,
    indices:  [dynamic]u32,
}

_Mesh_Build :: struct {
    vertices: [dynamic]gfx.Vertex,
    buckets:  [dynamic]_Submesh_Bucket,

    // Skin, filled only when a primitive carries JOINTS_0/WEIGHTS_0. `skin`
    // stays parallel to `vertices` — a build that mixes skinned and static
    // primitives pads the static ones with a zero binding rather than going
    // ragged.
    skin:             [dynamic]engine.Mesh_Skin_Vertex,
    skin_nodes:       [dynamic]^cgltf.node,
    skin_node_to_idx: map[^cgltf.node]i16,
    joint_names:      [dynamic]string,
    inverse_binds:    [dynamic]matrix[4, 4]f32,
    parent_indices:   [dynamic]i16,
    topo_order:       [dynamic]u16,
    rest_local_pos:   [dynamic][3]f32,
    rest_local_rot:   [dynamic][4]f32,
    rest_local_scale: [dynamic][3]f32,
}

// Append every triangle primitive of one glTF mesh through `world`, bucketing
// indices by material (first appearance within this build). Returns false
// only on hard import errors (Draco).
_mesh_append_mesh :: proc(build: ^_Mesh_Build, mesh: ^cgltf.mesh, world: matrix[4, 4]f32, scale: f32, source_path: string, skin: ^cgltf.skin = nil, joint_remap: []u16 = nil) -> bool {
    // Rotation/scale part for normals (unlit shader — plain rotation is
    // fine; inverse-transpose only matters once lighting lands).
    normal_mat := matrix[3, 3]f32{
        world[0, 0], world[0, 1], world[0, 2],
        world[1, 0], world[1, 1], world[1, 2],
        world[2, 0], world[2, 1], world[2, 2],
    }
    // Negative-scale nodes mirror the geometry: flip triangle winding so
    // front faces stay front once backface culling is enabled.
    flip_winding := linalg.determinant(normal_mat) < 0

    for &prim in mesh.primitives {
        if prim.type != .triangles do continue
        if prim.has_draco_mesh_compression {
            log.errorf("[Pipeline] %s uses Draco compression (unsupported) — re-export without compression", source_path)
            return false
        }

        pos_acc, norm_acc, uv_acc, joint_acc, weight_acc: ^cgltf.accessor
        for &attr in prim.attributes {
            #partial switch attr.type {
            case .position:
                if pos_acc == nil do pos_acc = attr.data
            case .normal:
                if norm_acc == nil do norm_acc = attr.data
            case .texcoord:
                if uv_acc == nil && attr.index == 0 do uv_acc = attr.data
            case .joints:
                if joint_acc == nil && attr.index == 0 do joint_acc = attr.data
            case .weights:
                if weight_acc == nil && attr.index == 0 do weight_acc = attr.data
            }
        }
        if pos_acc == nil do continue
        // A skin needs both halves. One without the other is a broken export,
        // and treating it as skinned would collapse the mesh to the origin.
        skinned := skin != nil && joint_acc != nil && weight_acc != nil

        bucket: ^_Submesh_Bucket
        for &b in build.buckets {
            if b.material == prim.material {
                bucket = &b
                break
            }
        }
        if bucket == nil {
            append(&build.buckets, _Submesh_Bucket{
                material = prim.material,
                indices  = make([dynamic]u32, context.temp_allocator),
            })
            bucket = &build.buckets[len(build.buckets) - 1]
        }

        base_vertex := u32(len(build.vertices))
        vcount := uint(pos_acc.count)

        for vi in 0 ..< vcount {
            v: gfx.Vertex
            v.color = {255, 255, 255, 255}

            p: [3]f32
            _ = cgltf.accessor_read_float(pos_acc, vi, &p[0], 3)
            if skinned {
                // Skinned vertices stay in BIND space: the skin matrices put
                // them in world space at draw time, and glTF ignores the mesh
                // node's own transform for a skinned mesh. Baking `world` in
                // would apply it twice.
                v.position = p * scale
            } else {
                p4 := world * [4]f32{p.x, p.y, p.z, 1}
                v.position = p4.xyz * scale
            }

            if norm_acc != nil && vi < uint(norm_acc.count) {
                n: [3]f32
                _ = cgltf.accessor_read_float(norm_acc, vi, &n[0], 3)
                v.normal = skinned ? linalg.normalize0(n) : linalg.normalize0(normal_mat * n)
            } else {
                v.normal = {0, 0, 1} // flat fallback; fine for unlit
            }
            if uv_acc != nil && vi < uint(uv_acc.count) {
                _ = cgltf.accessor_read_float(uv_acc, vi, &v.uv[0], 2)
            }
            append(&build.vertices, v)

            // Keep `skin` parallel to `vertices` whenever this build has any
            // skinned primitive at all.
            if skin == nil do continue
            sv: engine.Mesh_Skin_Vertex
            if skinned {
                // Joint indices are integers, read as integers. Blender writes
                // them as UNSIGNED_BYTE and other exporters as UNSIGNED_SHORT,
                // which accessor_read_uint widens for both.
                j: [4]u32
                _ = cgltf.accessor_read_uint(joint_acc, vi, &j[0], 4)
                _ = cgltf.accessor_read_float(weight_acc, vi, &sv.weights[0], 4)
                for k in 0 ..< 4 {
                    idx := int(j[k])
                    if joint_remap != nil && idx >= 0 && idx < len(joint_remap) {
                        sv.joints[k] = joint_remap[idx]
                    } else {
                        sv.joints[k] = u16(j[k])
                    }
                }
                // A zero-weight vertex would vanish at the origin. Pin it to
                // its first joint instead, which is what a rigid vertex means.
                if sv.weights[0] + sv.weights[1] + sv.weights[2] + sv.weights[3] <= 0 {
                    sv.weights[0] = 1
                }
            }
            for len(build.skin) < len(build.vertices) - 1 {
                append(&build.skin, engine.Mesh_Skin_Vertex{weights = {1, 0, 0, 0}})
            }
            append(&build.skin, sv)
        }

        first_index := len(bucket.indices)
        if prim.indices != nil {
            icount := uint(prim.indices.count)
            prim_indices := make([]u32, icount, context.temp_allocator)
            _ = cgltf.accessor_unpack_indices(prim.indices, raw_data(prim_indices), size_of(u32), icount)
            for idx in prim_indices {
                append(&bucket.indices, base_vertex + idx)
            }
        } else {
            for vi in 0 ..< u32(vcount) {
                append(&bucket.indices, base_vertex + vi)
            }
        }
        if flip_winding && !skinned {
            for tri := first_index; tri + 2 < len(bucket.indices); tri += 3 {
                bucket.indices[tri + 1], bucket.indices[tri + 2] = bucket.indices[tri + 2], bucket.indices[tri + 1]
            }
        }
    }
    return true
}

// Concatenate a build's buckets into the artifact blob and write it.
_mesh_write_artifact :: proc(path: string, build: ^_Mesh_Build) -> bool {
    vertices := &build.vertices
    total_indices := 0
    for &b in build.buckets {
        total_indices += len(b.indices)
    }
    indices := make([dynamic]u32, 0, total_indices, context.temp_allocator)
    submeshes := make([dynamic]engine.Mesh_Submesh, 0, len(build.buckets), context.temp_allocator)
    for &b in build.buckets {
        if len(b.indices) == 0 do continue
        append(&submeshes, engine.Mesh_Submesh{
            first_index = u32(len(indices)),
            index_count = u32(len(b.indices)),
        })
        append(&indices, ..b.indices[:])
    }
    if len(vertices) == 0 || len(indices) == 0 do return false

    // A skin that never reached every vertex would desync the parallel array,
    // so pad it before the counts are written.
    skinned := len(build.joint_names) > 0 && build.skin != nil
    if skinned {
        for len(build.skin) < len(vertices) {
            append(&build.skin, engine.Mesh_Skin_Vertex{weights = {1, 0, 0, 0}})
        }
    }
    name_blob := make([dynamic]u8, 0, 256, context.temp_allocator)
    if skinned {
        for n in build.joint_names {
            append(&name_blob, ..transmute([]u8)n)
            append(&name_blob, 0)
        }
    }

    header := engine.Mesh_Artifact_Header{
        vertex_count     = u32(len(vertices)),
        index_count      = u32(len(indices)),
        submesh_count    = u32(len(submeshes)),
        aabb_min         = vertices[0].position,
        aabb_max         = vertices[0].position,
        joint_count      = skinned ? u32(len(build.joint_names)) : 0,
        joint_name_bytes = skinned ? u32(len(name_blob)) : 0,
        morph_count      = 0,
    }
    copy(header.magic[:], engine.MESH_ARTIFACT_MAGIC)
    for &v in vertices {
        header.aabb_min = linalg.min(header.aabb_min, v.position)
        header.aabb_max = linalg.max(header.aabb_max, v.position)
    }

    blob := make([dynamic]u8, 0, size_of(header) + len(vertices) * size_of(gfx.Vertex) + len(indices) * size_of(u32) + len(submeshes) * size_of(engine.Mesh_Submesh), context.temp_allocator)
    header_bytes := (^[size_of(engine.Mesh_Artifact_Header)]u8)(&header)
    append(&blob, ..header_bytes[:])
    vert_bytes := ([^]u8)(raw_data(vertices^))[:len(vertices) * size_of(gfx.Vertex)]
    append(&blob, ..vert_bytes)
    index_bytes := ([^]u8)(raw_data(indices))[:len(indices) * size_of(u32)]
    append(&blob, ..index_bytes)
    submesh_bytes := ([^]u8)(raw_data(submeshes))[:len(submeshes) * size_of(engine.Mesh_Submesh)]
    append(&blob, ..submesh_bytes)
    if skinned {
        skin_bytes := ([^]u8)(raw_data(build.skin))[:len(build.skin) * size_of(engine.Mesh_Skin_Vertex)]
        append(&blob, ..skin_bytes)
        ib_bytes := ([^]u8)(raw_data(build.inverse_binds))[:len(build.inverse_binds) * size_of(matrix[4, 4]f32)]
        append(&blob, ..ib_bytes)
        pos_bytes := ([^]u8)(raw_data(build.rest_local_pos))[:len(build.rest_local_pos) * size_of([3]f32)]
        append(&blob, ..pos_bytes)
        rot_bytes := ([^]u8)(raw_data(build.rest_local_rot))[:len(build.rest_local_rot) * size_of([4]f32)]
        append(&blob, ..rot_bytes)
        scl_bytes := ([^]u8)(raw_data(build.rest_local_scale))[:len(build.rest_local_scale) * size_of([3]f32)]
        append(&blob, ..scl_bytes)
        par_bytes := ([^]u8)(raw_data(build.parent_indices))[:len(build.parent_indices) * size_of(i16)]
        append(&blob, ..par_bytes)
        topo_bytes := ([^]u8)(raw_data(build.topo_order))[:len(build.topo_order) * size_of(u16)]
        append(&blob, ..topo_bytes)
        append(&blob, ..name_blob[:])
    }

    if !engine.os_write_file_atomic(path, blob[:]) {
        fmt.printf("[Pipeline] Failed to write mesh artifact: %s\n", path)
        return false
    }
    return true
}
