package engine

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

import catalog "catalog"
import gfx "gfx"
import "core:fmt"
import "core:math/linalg"
import "core:mem"
import "core:slice"
import "core:strings"

// One glTF mesh of the model (Unity's Mesh sub-asset). MeshFilter references
// a part as PPtr{model guid, part id} — the id is the persistent identity,
// minted by the importer and preserved by NAME across reimports (the meta's
// part list is Unity's internalIDToNameTable), so reordering meshes in the
// DCC never retargets a MeshFilter. The name is a view detail.
Mesh_Part :: struct {
    id:   Local_ID,
    name: string,
}

// A clip inside a model: one glTF animation, baked to its own artifact
// (mesh_clip_artifact_path) and addressable by its OWN guid, so a
// `clip: Asset_GUID` field names it exactly the way it names a standalone
// .anim. The guid lives in the model's .meta and is committed with it, the
// data stays in library/. Ids share the model's sub-asset id space with parts
// and, like parts, are matched by name across reimports, so a clip added in
// the DCC tool never renumbers the rest (docs/AnimationComponent.md).
Mesh_Clip :: struct {
    id:   Local_ID,
    name: string,
    guid: Asset_GUID,
    // The clip's import settings (`Animation_Clip_Settings` or future
    // motion settings), kept as `Opaque_TLV` because that type is the
    // plugin's, not the core engine's. Absent or empty = defaults.
    settings: Opaque_TLV,
    // The model no longer has a clip by this name. The entry stays so the
    // guid keeps resolving and the user can remap it to a renamed clip
    // instead of losing every reference. Nothing is baked for it.
    orphan: bool,
}

@(typ_guid={guid="fadd5659-ad40-4e00-95c7-908efc8e8631"})
MeshSettings :: struct {
    scale: f32, // uniform import scale
    // Importer-maintained id table, one entry per glTF mesh IN FILE ORDER
    // (entry i names part artifact _m<i>.bin). First mint is index + 1.
    parts: [dynamic]Mesh_Part,
    // Identity table, not a setting: shown and edited through the selected
    // clip's own section (e.g. plugin model_clips). The reflected drawer must
    // not walk it directly, since each entry's settings is an opaque TLV blob.
    clips: [dynamic]Mesh_Clip `inspect:"-"`,
}

default_mesh_settings :: proc() -> MeshSettings {
    return MeshSettings{scale = 1}
}

// A zero scale is no value (a meta predating the field): the default.
on_validate_MeshSettings :: proc(s: ^MeshSettings) {
    if s.scale == 0 do s.scale = 1
}

cleanup_MeshSettings :: proc(s: ^MeshSettings) {
    for &p in s.parts do delete(p.name)
    delete(s.parts)
    for &c in s.clips {
        delete(c.name)
        delete(([]u8)(c.settings))
    }
    delete(s.clips)
    s^ = {}
}

reset_MeshSettings :: proc(p: ^MeshSettings) {
    cleanup_MeshSettings(p)
    p^ = default_mesh_settings()
}

// Artifact layout (little-endian), see also _mesh_artifact_parse:
// "RIGMESH3" | vertex_count u32 | index_count u32 | submesh_count u32 |
// aabb_min [3]f32 | aabb_max [3]f32 | joint_count u32 | joint_name_bytes u32 |
// morph_count u32 (0 reserved) | vertices [vertex_count]gfx.Vertex |
// indices [index_count]u32 | submeshes [submesh_count]Mesh_Submesh |
// [if joint_count > 0: skin | inverse_binds | rest_local_pos |
//  rest_local_rot | rest_local_scale | parent_indices | topo_order | names]
// (RIGMESH3 replaces MHMESH2\0 and embeds full Skeleton_Data so runtime/editor
// tools never re-parse raw glTF/cgltf files; stale artifacts fail the magic
// check and mesh_load reimports from source.)
MESH_ARTIFACT_MAGIC :: "RIGMESH3"

Mesh_Artifact_Header :: struct #packed {
    magic:         [8]u8,
    vertex_count:  u32,
    index_count:   u32,
    submesh_count: u32,
    aabb_min:      [3]f32,
    aabb_max:      [3]f32,
    // Skin, 0 when the mesh is not skinned. When set, sections follow
    // `submeshes`: `Mesh_Skin_Vertex`, `inverse_binds`, `rest_local_pos`,
    // `rest_local_rot`, `rest_local_scale`, `parent_indices`, `topo_order`,
    // then `joint_name_bytes` of NUL-separated joint names.
    joint_count:      u32,
    joint_name_bytes: u32,
    morph_count:      u32, // reserved (0 in RIGMESH3)
}

#assert(size_of(Mesh_Artifact_Header) == 56)

// Embedded runtime skeleton hierarchy & rest pose carried inside RIGMESH3
// artifacts so Pose_SOA FK, bind-pose resets, skeleton spawning, and
// retargeting run natively without runtime cgltf parsing.
Skeleton_Data :: struct {
    parent_indices:    []i16,    // -1 if no parent inside skin.joints
    topo_order:        []u16,    // parent always precedes child
    rest_local_pos:    [][3]f32, // joint-local rest translation (import-scaled)
    rest_local_rot:    [][4]f32, // joint-local rest rotation quaternion [x, y, z, w]
    rest_local_scale:  [][3]f32, // joint-local rest scale
    joint_name_hashes: []u64,    // FNV-1a64 of lowercase joint_names[i]
    joint_norm_hashes: []u64,    // FNV-1a64 of mesh_normalize_bone_name(joint_names[i])

    // Derived runtime caches populated once at skeleton/mesh load (eliminates per-frame FK/hashing/full-AABB bloat).
    skeleton_hash:     u64,
    rest_actor_pos:    [][3]f32,
    rest_actor_rot:    [][4]f32,
    rest_actor_scale:  [][3]f32,
    joint_aabb_min:    [][3]f32,
    joint_aabb_max:    [][3]f32,
    joint_aabb_valid:  []bool,
}

// Populates `skeleton_hash` and `rest_actor_pos/rot/scale` once at skeleton load time.
skeleton_populate_derived :: proc(s: ^Skeleton_Data, alloc := context.allocator) {
    if s == nil do return
    n := len(s.parent_indices)
    if n <= 0 || len(s.topo_order) < n do return

    if len(s.joint_norm_hashes) > 0 {
        sorted := make([]u64, len(s.joint_norm_hashes), context.temp_allocator)
        copy(sorted, s.joint_norm_hashes)
        slice.sort(sorted)
        s.skeleton_hash = catalog.pak_fnv1a64(slice.to_bytes(sorted))
    }

    if len(s.rest_local_pos) >= n && len(s.rest_local_rot) >= n && len(s.rest_local_scale) >= n {
        s.rest_actor_pos   = make([][3]f32, n, alloc)
        s.rest_actor_rot   = make([][4]f32, n, alloc)
        s.rest_actor_scale = make([][3]f32, n, alloc)
        for ji_u16 in s.topo_order[:n] {
            ji := int(ji_u16)
            if ji < 0 || ji >= n do continue
            lp := s.rest_local_pos[ji]
            lr := quat_from_native(linalg.normalize(quat_to_native(s.rest_local_rot[ji])))
            ls := s.rest_local_scale[ji]
            p := int(s.parent_indices[ji])
            if p >= 0 && p < n {
                pr := quat_to_native(s.rest_actor_rot[p])
                s.rest_actor_pos[ji]   = s.rest_actor_pos[p] + linalg.quaternion128_mul_vector3(pr, s.rest_actor_scale[p] * lp)
                s.rest_actor_rot[ji]   = quat_from_native(linalg.normalize(pr * quat_to_native(lr)))
                s.rest_actor_scale[ji] = s.rest_actor_scale[p] * ls
            } else {
                s.rest_actor_pos[ji]   = lp
                s.rest_actor_rot[ji]   = lr
                s.rest_actor_scale[ji] = ls
            }
        }
    }
}

// Computes tight per-joint bind-space AABBs from skinned mesh vertices once at mesh load.
skeleton_populate_joint_aabbs :: proc(
    s:        ^Skeleton_Data,
    vertices: []gfx.Vertex,
    skin:     []Mesh_Skin_Vertex,
    alloc := context.allocator,
) {
    if s == nil do return
    j_count := len(s.parent_indices)
    v_count := min(len(vertices), len(skin))
    if j_count <= 0 || v_count <= 0 do return

    s.joint_aabb_min   = make([][3]f32, j_count, alloc)
    s.joint_aabb_max   = make([][3]f32, j_count, alloc)
    s.joint_aabb_valid = make([]bool, j_count, alloc)
    for j in 0 ..< j_count {
        s.joint_aabb_min[j] = {max(f32), max(f32), max(f32)}
        s.joint_aabb_max[j] = {-max(f32), -max(f32), -max(f32)}
    }
    for vi in 0 ..< v_count {
        p := vertices[vi].position
        sv := skin[vi]
        for k in 0 ..< 4 {
            if sv.weights[k] <= 0.01 do continue
            ji := int(sv.joints[k])
            if ji < 0 || ji >= j_count do continue
            s.joint_aabb_min[ji] = linalg.min(s.joint_aabb_min[ji], p)
            s.joint_aabb_max[ji] = linalg.max(s.joint_aabb_max[ji], p)
            s.joint_aabb_valid[ji] = true
        }
    }
}

// Non-owning views into the skin/skeleton section of a validated RIGMESH3 blob.
Mesh_Skin_View :: struct {
    skin:             []Mesh_Skin_Vertex,
    inverse_binds:    []matrix[4, 4]f32,
    rest_local_pos:   [][3]f32,
    rest_local_rot:   [][4]f32,
    rest_local_scale: [][3]f32,
    parent_indices:   []i16,
    topo_order:       []u16,
    names:            []u8,
}

// Exact 64-bit FNV-1a hash reusing catalog.pak_fnv1a64.
mesh_hash_fnv1a64 :: #force_inline proc(s: string) -> u64 {
    return catalog.pak_fnv1a64(transmute([]u8)s)
}

// Zero-allocation ASCII-lowercase 64-bit FNV-1a hash for fast bone lookup.
mesh_hash_lower_fnv1a64 :: proc(s: string) -> u64 {
    h: u64 = 14695981039346656037
    for i in 0 ..< len(s) {
        c := s[i]
        if c >= 'A' && c <= 'Z' do c += 'a' - 'A'
        h ~= u64(c)
        h *= 1099511628211
    }
    return h
}

// Canonical humanoid bone name normalizer: lowercases, strips common rig
// exporter prefixes (`mixamorig:`, `DEF-`, `Bip01_`, `CC_Base_`, `J_Bip_`, etc.)
// and removes `.`, `_`, `-`, ` `, `:` punctuation.
mesh_normalize_bone_name :: proc(name: string, allocator := context.temp_allocator) -> string {
    low_buf: [128]u8
    s: string
    if len(name) <= len(low_buf) {
        for i in 0 ..< len(name) {
            c := name[i]
            if c >= 'A' && c <= 'Z' do c += 'a' - 'A'
            low_buf[i] = c
        }
        s = string(low_buf[:len(name)])
    } else {
        s = strings.to_lower(name, context.temp_allocator)
    }
    prefixes := []string{
        "mixamorig:", "mixamorig1:", "mixamorig2:", "mixamorig3:", "mixamorig4:", "mixamorig5:", "mixamorig6:", "mixamorig7:", "mixamorig8:", "mixamorig9:",
        "mixamorig_", "mixamorig1_", "mixamorig2_",
        "def-", "def_", "org-", "org_", "mch-", "mch_",
        "bip01_", "bip01 ", "bip02_", "bip001_", "bip01-",
        "cc_base_", "cc_base-",
        // Preserve VRM L_/R_ chirality (`J_Bip_L_UpperLeg` -> `lupperleg`, `J_Bip_R_UpperLeg` -> `rupperleg`).
        "j_bip_c_", "j_bip_",
        "character1_", "character_", "char_",
        "root_", "bone_",
    }
    for p in prefixes {
        if strings.has_prefix(s, p) {
            s = s[len(p):]
            break
        }
    }
    b := strings.builder_make(allocator)
    for r in s {
        if r != '.' && r != '_' && r != '-' && r != ' ' && r != ':' {
            strings.write_rune(&b, r)
        }
    }
    return strings.to_string(b)
}

skeleton_build_hashes :: proc(joint_names: []string, alloc := context.allocator) -> (name_hashes, norm_hashes: []u64) {
    n := len(joint_names)
    if n == 0 do return nil, nil
    name_hashes = make([]u64, n, alloc)
    norm_hashes = make([]u64, n, alloc)
    for name, i in joint_names {
        name_hashes[i] = mesh_hash_lower_fnv1a64(name)
        norm := mesh_normalize_bone_name(name, context.temp_allocator)
        norm_hashes[i] = mesh_hash_fnv1a64(norm)
    }
    return name_hashes, norm_hashes
}

skeleton_data_destroy :: proc(s: ^Skeleton_Data, allocator := context.allocator) {
    if s == nil do return
    delete(s.parent_indices, allocator)
    delete(s.topo_order, allocator)
    delete(s.rest_local_pos, allocator)
    delete(s.rest_local_rot, allocator)
    delete(s.rest_local_scale, allocator)
    delete(s.joint_name_hashes, allocator)
    delete(s.joint_norm_hashes, allocator)
    delete(s.rest_actor_pos, allocator)
    delete(s.rest_actor_rot, allocator)
    delete(s.rest_actor_scale, allocator)
    delete(s.joint_aabb_min, allocator)
    delete(s.joint_aabb_max, allocator)
    delete(s.joint_aabb_valid, allocator)
    s^ = {}
}

// One vertex's skin binding, up to four joints as glTF allows.
//
// `joints` indexes the SKIN's joint list, NOT glTF node indices. Reading them
// as node indices is the classic "my character explodes" bug. Blender writes
// them as UNSIGNED_BYTE, other exporters as UNSIGNED_SHORT, so the importer
// widens both to u16. The layout is gfx's, since the artifact bytes go to the
// GPU as they are.
Mesh_Skin_Vertex :: gfx.Skin_Vertex

// An index range drawn with one material (materials[i] on the renderer).
Mesh_Submesh :: struct #packed {
    first_index: u32,
    index_count: u32,
}

// "<artifact minus .bin>_m<i>.bin" — the per-glTF-mesh part artifact.
mesh_part_artifact_path :: proc(artifact_path: string, mesh_index: int, alloc := context.allocator) -> string {
    base := strings.trim_suffix(artifact_path, ".bin")
    return fmt.aprintf("%s_m%d.bin", base, mesh_index, allocator = alloc)
}

// The clip fan-out beside the parts: <key>_a<i>.bin, `i` the glTF animation
// index. The catalog export copies these by probing the same pattern.
mesh_clip_artifact_path :: proc(artifact_path: string, clip_index: int, alloc := context.allocator) -> string {
    base := strings.trim_suffix(artifact_path, ".bin")
    return fmt.aprintf("%s_a%d.bin", base, clip_index, allocator = alloc)
}

// Validates an artifact blob and returns views into it (no copies) — shared
// by mesh_load and the import tests. Fails on stale/corrupt artifacts;
// mesh_load reimports from source on parse failure.
_mesh_artifact_parse :: proc(blob: []u8) -> (header: Mesh_Artifact_Header, vertices: []gfx.Vertex, indices: []u32, submeshes: []Mesh_Submesh, ok: bool) {
    if len(blob) < size_of(Mesh_Artifact_Header) do return
    mem.copy_non_overlapping(&header, raw_data(blob), size_of(Mesh_Artifact_Header))
    if string(header.magic[:]) != MESH_ARTIFACT_MAGIC do return
    if header.submesh_count == 0 do return
    if header.morph_count != 0 do return
    if header.joint_count > 32767 do return

    vert_bytes_u := u64(header.vertex_count) * u64(size_of(gfx.Vertex))
    index_bytes_u := u64(header.index_count) * u64(size_of(u32))
    submesh_bytes_u := u64(header.submesh_count) * u64(size_of(Mesh_Submesh))
    skin_bytes_u := _mesh_skin_bytes_u64(header)
    total_u := u64(size_of(Mesh_Artifact_Header)) + vert_bytes_u + index_bytes_u + submesh_bytes_u + skin_bytes_u
    if total_u != u64(len(blob)) do return
    // Guarantee slice pointer casts satisfy 4-byte alignment (size_of(Mesh_Artifact_Header)==56 is 8B/4B-aligned).
    if uintptr(raw_data(blob)) % 4 != 0 do return

    vert_bytes := int(vert_bytes_u)
    index_bytes := int(index_bytes_u)

    verts_ptr := raw_data(blob[size_of(Mesh_Artifact_Header):])
    vertices = ([^]gfx.Vertex)(verts_ptr)[:header.vertex_count]
    idx_ptr := raw_data(blob[size_of(Mesh_Artifact_Header) + vert_bytes:])
    indices = ([^]u32)(idx_ptr)[:header.index_count]
    sub_ptr := raw_data(blob[size_of(Mesh_Artifact_Header) + vert_bytes + index_bytes:])
    submeshes = ([^]Mesh_Submesh)(sub_ptr)[:header.submesh_count]

    // Ranges must stay inside the index blob (defense against corrupt cache).
    for s in submeshes {
        if u64(s.first_index) + u64(s.index_count) > u64(header.index_count) do return {}, nil, nil, nil, false
    }
    if header.joint_count > 0 {
        if _, sok := _mesh_artifact_parse_skin(blob, header); !sok {
            return {}, nil, nil, nil, false
        }
    }
    return header, vertices, indices, submeshes, true
}

// Bytes the skin and embedded skeleton sections occupy after the submesh table.
// Zero when the mesh carries no skin.
_mesh_skin_bytes_u64 :: proc(h: Mesh_Artifact_Header) -> u64 {
    if h.joint_count == 0 do return 0
    j := u64(h.joint_count)
    return u64(h.vertex_count) * u64(size_of(Mesh_Skin_Vertex)) +
           j * (u64(size_of(matrix[4, 4]f32)) +
                u64(size_of([3]f32)) +
                u64(size_of([4]f32)) +
                u64(size_of([3]f32)) +
                u64(size_of(i16)) +
                u64(size_of(u16))) +
           u64(h.joint_name_bytes)
}

_mesh_skin_bytes :: proc(h: Mesh_Artifact_Header) -> int {
    return int(_mesh_skin_bytes_u64(h))
}

_mesh_artifact_parse_skin :: proc(blob: []u8, header: Mesh_Artifact_Header) -> (view: Mesh_Skin_View, ok: bool) {
    if header.joint_count == 0 || header.joint_count > 32767 || header.morph_count != 0 do return {}, false
    if uintptr(raw_data(blob)) % 4 != 0 do return {}, false
    off_u := u64(size_of(Mesh_Artifact_Header)) +
        u64(header.vertex_count) * u64(size_of(gfx.Vertex)) +
        u64(header.index_count) * u64(size_of(u32)) +
        u64(header.submesh_count) * u64(size_of(Mesh_Submesh))
    skin_u := _mesh_skin_bytes_u64(header)
    if off_u > u64(len(blob)) || skin_u > u64(len(blob)) - off_u do return {}, false
    off := int(off_u)
    j := int(header.joint_count)

    view.skin = ([^]Mesh_Skin_Vertex)(raw_data(blob[off:]))[:header.vertex_count]
    off += int(header.vertex_count) * size_of(Mesh_Skin_Vertex)
    view.inverse_binds = ([^]matrix[4, 4]f32)(raw_data(blob[off:]))[:j]
    off += j * size_of(matrix[4, 4]f32)
    view.rest_local_pos = ([^][3]f32)(raw_data(blob[off:]))[:j]
    off += j * size_of([3]f32)
    view.rest_local_rot = ([^][4]f32)(raw_data(blob[off:]))[:j]
    off += j * size_of([4]f32)
    view.rest_local_scale = ([^][3]f32)(raw_data(blob[off:]))[:j]
    off += j * size_of([3]f32)
    view.parent_indices = ([^]i16)(raw_data(blob[off:]))[:j]
    off += j * size_of(i16)
    view.topo_order = ([^]u16)(raw_data(blob[off:]))[:j]
    off += j * size_of(u16)
    view.names = blob[off:off + int(header.joint_name_bytes)]

    // Validate parent_indices bounds and topological order invariants.
    rank := make([]int, j, context.temp_allocator)
    for &r in rank do r = -1
    for pos in 0 ..< j {
        ti := int(view.topo_order[pos])
        if ti < 0 || ti >= j || rank[ti] >= 0 do return {}, false
        rank[ti] = pos
    }
    for ji in 0 ..< j {
        p := int(view.parent_indices[ji])
        if p < -1 || p >= j || p == ji do return {}, false
        if p >= 0 && rank[p] >= rank[ji] do return {}, false
    }
    nul_count := 0
    for b in view.names {
        if b == 0 do nul_count += 1
    }
    if nul_count != j do return {}, false
    return view, true
}

// Split the NUL-separated joint name blob. Slices point into `names`.
mesh_joint_names :: proc(names: []u8, count: int, alloc := context.allocator) -> []string {
    out := make([]string, count, alloc)
    start, n := 0, 0
    for i in 0 ..< len(names) {
        if names[i] != 0 do continue
        if n < count do out[n] = string(names[start:i])
        n += 1
        start = i + 1
    }
    return out
}
