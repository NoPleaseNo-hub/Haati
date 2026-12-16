package engine

// Mesh cache keyed by (guid, part), mirroring texture2d.odin. Unlike
// textures, the raw glTF is never loaded at runtime — the imported artifact
// IS the runtime format (see asset_importer_mesh.odin); a missing OR stale
// artifact (format bump, corruption) triggers an import-then-retry.
// part == 0 is the whole baked model; part == i+1 is glTF mesh i in
// node-local space (MeshFilter.part).

import gfx "gfx"
import "log"
import "base:runtime"
import "core:encoding/uuid"
import "core:fmt"
import "core:math/linalg"
import "core:os"
import "core:slice"
import "core:strings"

Mesh :: struct {
    guid:             Asset_GUID,
    aabb_min:         [3]f32, // local-space bounds, for picking and selection outline
    aabb_max:         [3]f32,
    sdf_is_ellipsoid: bool,   // true when vertices form a sphere/ellipsoid shell inside the AABB (avoids cube-OBB SDF artifacts)
    submeshes:        []Mesh_Submesh, // per-material index ranges (owned, ≥1)
    gpu:              gfx.Mesh,
    external_gpu:     bool, // when true, caller (e.g. GPU compute deformer) owns `gpu` buffer lifetime

    // Skin, empty when the mesh is not skinned. All owned by the cache entry.
    //
    // `skin_gpu` is the bind pose and the per-vertex joints and weights on the
    // GPU, read by the skinning compute pass of every SkinnedMeshRenderer.
    // `skin`, `bind_vertices`, and `bind_indices` are also kept on the CPU for
    // ArmatureDeformedMesh weight painting, symmetry, and collider auto-fitting.
    skin_gpu:      gfx.Skin_Source,
    skin:          []Mesh_Skin_Vertex,       // parallel to bind_vertices
    bind_vertices: []gfx.Vertex,             // bind-pose positions and normals
    bind_indices:  []u32,                    // the skinned buffer draws these
    inverse_binds: []matrix[4, 4]f32,        // one per joint
    joint_names:   []string,                 // one per joint, for binding
    skeleton:      Skeleton_Data,            // embedded RIGMESH3 parent/topo/rest/hash tables
}

mesh_is_skinned :: proc(m: ^Mesh) -> bool {
    return m != nil && len(m.joint_names) > 0
}

// O(1)-sampled classifier: returns true when a mesh's vertices lie on the inscribed
// sphere/ellipsoid surface of `[aabb_min, aabb_max]` with zero protruding box/cylinder corners.
mesh_detect_ellipsoid_shape :: proc(vertices: []gfx.Vertex, aabb_min, aabb_max: [3]f32) -> bool {
    if len(vertices) < 24 do return false
    he := (aabb_max - aabb_min) * 0.5
    if he.x < 1e-4 || he.y < 1e-4 || he.z < 1e-4 do return false
    c := (aabb_min + aabb_max) * 0.5
    inv_he := [3]f32{1.0 / he.x, 1.0 / he.y, 1.0 / he.z}
    step := max(len(vertices) / 128, 1)
    sampled := 0
    on_shell := 0
    for i := 0; i < len(vertices); i += step {
        p := vertices[i].position
        ux := (p.x - c.x) * inv_he.x
        uy := (p.y - c.y) * inv_he.y
        uz := (p.z - c.z) * inv_he.z
        r2 := ux * ux + uy * uy + uz * uz
        if r2 > 1.15 do return false
        sampled += 1
        if r2 >= 0.80 do on_shell += 1
    }
    return sampled > 0 && on_shell * 100 >= sampled * 92
}

Mesh_Key :: struct {
    guid: Asset_GUID,
    part: i32,
}

mesh_cache: map[Mesh_Key]Mesh

// Loads that failed, so a broken asset is attempted ONCE rather than on every
// frame that draws it. A failing load re-imports from source, and re-importing
// a glTF several times a second floods the log and stalls the editor — the
// symptom that makes a missing artifact look like a performance bug rather than
// a missing artifact. Mirrors _shader_failed in shader.odin.
//
// Keyed by (guid, part): one unbuildable part must not stop the rest of the
// model loading. Cleared for an asset by mesh_unload, so a re-import or a
// changed file retries.
@(private = "file") _mesh_failed: map[Mesh_Key]bool

@(private = "file")
_Cached_Skeleton :: struct {
    joint_names:   []string,
    inverse_binds: []matrix[4, 4]f32,
    skeleton:      Skeleton_Data,
}
@(private = "file") _skeleton_cache:  map[Mesh_Key]_Cached_Skeleton
@(private = "file") _skeleton_failed: map[Mesh_Key]bool

// Whether the parts and clips caches are live. A flag, not a nil check on the
// maps: an empty `make(map)` allocates nothing and compares equal to nil until
// its first insert, so a nil check reads "not initialised" forever and nothing
// is ever cached. Mirrors _animation_clip_cache_ready.
@(private = "file") _mesh_cache_ready: bool

mesh_cache_init :: proc() {
    // Cross-frame caches: never the caller's allocator. A test's tracking
    // allocator frees what the test leaves when it ends, which left the global
    // map pointing at freed memory for the next test.
    mesh_cache = make(map[Mesh_Key]Mesh, runtime.default_allocator())
    _mesh_failed = make(map[Mesh_Key]bool, runtime.default_allocator())
    _skeleton_cache = make(map[Mesh_Key]_Cached_Skeleton, runtime.default_allocator())
    _skeleton_failed = make(map[Mesh_Key]bool, runtime.default_allocator())
    _mesh_parts = make(map[Asset_GUID][]Mesh_Part, runtime.default_allocator())
    _mesh_clips = make(map[Asset_GUID][]Mesh_Clip, runtime.default_allocator())
    _mesh_cache_ready = true
    // A reimport rewrites the model's artifact and the parts and clips lists
    // in its meta, so both cached lists and every loaded part go with it.
    @(static) hooked := false
    if !hooked {
        hooked = true
        asset_pipeline_add_reimport_hook(mesh_unload)
    }
}

@(private = "file")
_mesh_destroy :: proc(mesh: ^Mesh) {
    cache_alloc := mesh_cache.allocator if mesh_cache.allocator.procedure != nil else runtime.default_allocator()
    prev_alloc := context.allocator
    context.allocator = cache_alloc
    defer context.allocator = prev_alloc
    if !mesh.external_gpu {
        gfx.mesh_destroy(&mesh.gpu)
    }
    delete(mesh.submeshes)
    gfx.skin_source_destroy(&mesh.skin_gpu)
    delete(mesh.skin)
    delete(mesh.bind_vertices)
    delete(mesh.bind_indices)
    delete(mesh.inverse_binds)
    for n in mesh.joint_names do delete(n)
    delete(mesh.joint_names)
    skeleton_data_destroy(&mesh.skeleton, cache_alloc)
}

mesh_cache_shutdown :: proc() {
    prev_alloc := context.allocator
    context.allocator = runtime.default_allocator()
    defer context.allocator = prev_alloc
    for _, &mesh in mesh_cache {
        _mesh_destroy(&mesh)
    }
    delete(mesh_cache)
    mesh_cache = nil
    delete(_mesh_failed)
    _mesh_failed = nil
    for _, &cs in _skeleton_cache {
        for n in cs.joint_names do delete(n)
        delete(cs.joint_names)
        delete(cs.inverse_binds)
        skeleton_data_destroy(&cs.skeleton, runtime.default_allocator())
    }
    delete(_skeleton_cache)
    _skeleton_cache = nil
    delete(_skeleton_failed)
    _skeleton_failed = nil
    for guid in _mesh_parts do _mesh_parts_free(guid)
    delete(_mesh_parts)
    _mesh_parts = nil
    for guid in _mesh_clips do _mesh_clips_free(guid)
    delete(_mesh_clips)
    _mesh_clips = nil
    _mesh_cache_ready = false
}

// Part id table per model, from the import settings (sprites' Texture2D
// pattern: cache-owned clones on the process heap, evicted on reimport).
@(private = "file") _mesh_parts: map[Asset_GUID][]Mesh_Part

@(private = "file")
_mesh_parts_free :: proc(guid: Asset_GUID) {
    alloc := runtime.default_allocator()
    if parts, ok := _mesh_parts[guid]; ok {
        for p in parts do delete(p.name, alloc)
        delete(parts, alloc)
    }
}

// The model's part id table, cached from its import settings.
mesh_parts :: proc(guid: Asset_GUID) -> []Mesh_Part {
    if _mesh_cache_ready {
        if parts, ok := _mesh_parts[guid]; ok do return parts
    }

    // Headless contexts (tests, scene tooling) run without the cache — read
    // per call onto the temp allocator instead of caching.
    cached := _mesh_cache_ready
    alloc := cached ? runtime.default_allocator() : context.temp_allocator
    prev_alloc := context.allocator
    context.allocator = alloc
    defer context.allocator = prev_alloc

    out: []Mesh_Part
    if path, pok := asset_db_get_path(uuid.Identifier(guid)); pok {
        if settings, sok := asset_pipeline_get_settings(path, context.temp_allocator); sok {
            if ms, is_mesh := settings.(MeshSettings); is_mesh && len(ms.parts) > 0 {
                out = make([]Mesh_Part, len(ms.parts), alloc)
                for p, i in ms.parts {
                    out[i] = Mesh_Part{id = p.id, name = strings.clone(p.name, alloc)}
                }
            }
        }
    }
    if cached do _mesh_parts[guid] = out // empty result caches too — no re-read per frame
    return out
}

// Resolves a part id to its FILE-ORDER index (the _m<i>.bin artifact).
mesh_part_index :: proc(guid: Asset_GUID, id: Local_ID) -> (i32, bool) {
    for p, i in mesh_parts(guid) {
        if p.id == id do return i32(i), true
    }
    return 0, false
}

// The model's clips, from its settings, cached the same way as parts.
@(private = "file") _mesh_clips: map[Asset_GUID][]Mesh_Clip

@(private = "file")
_mesh_clips_free :: proc(guid: Asset_GUID) {
    alloc := runtime.default_allocator()
    if clips, ok := _mesh_clips[guid]; ok {
        for c in clips do delete(c.name, alloc)
        delete(clips, alloc)
    }
}

mesh_clips :: proc(guid: Asset_GUID) -> []Mesh_Clip {
    if _mesh_cache_ready {
        if clips, ok := _mesh_clips[guid]; ok do return clips
    }
    cached := _mesh_cache_ready
    alloc := cached ? runtime.default_allocator() : context.temp_allocator
    prev_alloc := context.allocator
    context.allocator = alloc
    defer context.allocator = prev_alloc

    out: []Mesh_Clip
    if path, pok := asset_db_get_path(uuid.Identifier(guid)); pok {
        if settings, sok := asset_pipeline_get_settings(path, context.temp_allocator); sok {
            if ms, is_mesh := settings.(MeshSettings); is_mesh && len(ms.clips) > 0 {
                out = make([]Mesh_Clip, len(ms.clips), alloc)
                for c, i in ms.clips {
                    // Settings stay in the meta. The cache carries identity only.
                    out[i] = Mesh_Clip{id = c.id, name = strings.clone(c.name, alloc), guid = c.guid, orphan = c.orphan}
                }
            }
        }
    }
    if cached do _mesh_clips[guid] = out
    return out
}

// Resolves a clip id to its FILE-ORDER index (the _a<i>.bin artifact). Orphans
// have no artifact and sit after every real clip, so they never resolve.
mesh_clip_index :: proc(guid: Asset_GUID, id: Local_ID) -> (i32, bool) {
    for c, i in mesh_clips(guid) {
        if c.id == id do return i32(i), !c.orphan
    }
    return 0, false
}

// A MeshFilter's PPtr resolved for mesh_load: local_id 0 = the whole model
// (part 0), otherwise the id's part. ok=false when the id no longer exists
// in the model's table — the filter draws nothing, like a missing mesh.
mesh_filter_part :: proc(mf: ^MeshFilter) -> (part: i32, ok: bool) {
    if mf.mesh.local_id == 0 do return 0, true
    idx, found := mesh_part_index(mf.mesh.guid, mf.mesh.local_id)
    if !found do return 0, false
    return idx + 1, true
}

// Loads what a MeshFilter references — the whole model or its part.
mesh_load_filter :: proc(mf: ^MeshFilter) -> (^Mesh, bool) {
    part, ok := mesh_filter_part(mf)
    if !ok do return nil, false
    return mesh_load(mf.mesh.guid, part)
}

// Returns true if `(guid, part)` is currently resident in `mesh_cache` with a valid GPU buffer.
// Safe to call for procedural meshes without triggering disk artifact lookup or `_mesh_failed`.
mesh_is_cached :: proc(guid: Asset_GUID, part: i32 = 0) -> bool {
    if !_mesh_cache_ready && len(mesh_cache) == 0 do return false
    key := Mesh_Key{guid, part}
    if m, ok := &mesh_cache[key]; ok {
        return len(m.submeshes) > 0 && (gfx.device() == nil || m.gpu.index_count > 0)
    }
    return false
}

// Returns cached local AABB bounds if `(guid, part)` is resident in `mesh_cache` with non-degenerate bounds.
mesh_cached_bounds :: proc(guid: Asset_GUID, part: i32 = 0) -> (aabb_min, aabb_max: [3]f32, ok: bool) {
    if !_mesh_cache_ready && len(mesh_cache) == 0 do return {}, {}, false
    if m, found := &mesh_cache[Mesh_Key{guid, part}]; found {
        return m.aabb_min, m.aabb_max, m.aabb_max != m.aabb_min
    }
    return {}, {}, false
}

mesh_load :: proc(guid: Asset_GUID, part: i32 = 0) -> (^Mesh, bool) {
    key := Mesh_Key{guid, part}
    if mesh, ok := &mesh_cache[key]; ok {
        return mesh, true
    }
    // Known bad: do not re-import it again this session.
    if key in _mesh_failed do return nil, false
    // Headless contexts (tests, scene tooling) have no GPU device.
    if gfx.device() == nil do return nil, false

    prev_alloc := context.allocator
    context.allocator = runtime.default_allocator()
    defer context.allocator = prev_alloc

    whole := _artifact_path(uuid.Identifier(guid))
    defer delete(whole)
    artifact := ""
    if whole != "" {
        artifact = part > 0 ? mesh_part_artifact_path(whole, int(part - 1), context.temp_allocator) : whole
    }

    header: Mesh_Artifact_Header
    vertices: []gfx.Vertex
    indices: []u32
    submeshes: []Mesh_Submesh
    blob: []u8
    parse_ok := false
    if artifact != "" {
        if b, read_err := vfs_read_entire_file(artifact, context.temp_allocator); read_err == nil {
            blob = b
            header, vertices, indices, submeshes, parse_ok = _mesh_artifact_parse(blob)
        }
    }
    if !parse_ok {
        // Artifact missing (fresh clone, cleaned library/, lazy package) or stale (format
        // bump): import from source and retry once. Every exit below marks the
        // key failed — the retry is once per session, not once per frame.
        source_path, path_ok := asset_db_get_path(uuid.Identifier(guid))
        if !path_ok {
            _mesh_failed[key] = true
            return nil, false
        }
        if !asset_pipeline_request_import(source_path, force = whole != "") {
            _mesh_failed[key] = true
            return nil, false
        }
        delete(whole)
        whole = _artifact_path(uuid.Identifier(guid))
        if whole == "" {
            _mesh_failed[key] = true
            return nil, false
        }
        artifact = part > 0 ? mesh_part_artifact_path(whole, int(part - 1), context.temp_allocator) : whole
        if b, retry_err := vfs_read_entire_file(artifact, context.temp_allocator); retry_err == nil {
            blob = b
            header, vertices, indices, submeshes, parse_ok = _mesh_artifact_parse(blob)
            if !parse_ok {
                log.errorf("[Mesh] artifact unparseable after re-import: %s (part %d)", artifact, part)
                _mesh_failed[key] = true
                return nil, false
            }
        } else {
            log.errorf("[Mesh] artifact unreadable after re-import: %s (part %d)", artifact, part)
            _mesh_failed[key] = true
            return nil, false
        }
    }

    gpu := gfx.mesh_create(vertices, indices)
    if gpu.index_count == 0 {
        log.errorf("[Mesh] GPU upload produced no indices: %s (part %d, %d verts)", artifact, part, len(vertices))
        _mesh_failed[key] = true
        return nil, false
    }

    owned_submeshes := make([]Mesh_Submesh, len(submeshes))
    copy(owned_submeshes, submeshes)
    m := Mesh{
        guid             = guid,
        aabb_min         = header.aabb_min,
        aabb_max         = header.aabb_max,
        sdf_is_ellipsoid = mesh_detect_ellipsoid_shape(vertices, header.aabb_min, header.aabb_max),
        submeshes        = owned_submeshes,
        gpu              = gpu,
    }
    // A skinned mesh uploads its bind pose and skin data for the GPU compute
    // skinning pass, and keeps CPU slices + embedded Skeleton_Data.
    if sv, sok := _mesh_artifact_parse_skin(blob, header); sok {
        m.skin_gpu = gfx.skin_source_create(vertices, sv.skin)
        m.skin = make([]Mesh_Skin_Vertex, len(sv.skin))
        copy(m.skin, sv.skin)
        m.bind_vertices = make([]gfx.Vertex, len(vertices))
        copy(m.bind_vertices, vertices)
        m.bind_indices = make([]u32, len(indices))
        copy(m.bind_indices, indices)
        m.joint_names, m.inverse_binds, m.skeleton = _mesh_clone_skeleton_from_view(sv, int(header.joint_count), runtime.default_allocator())
        skeleton_populate_joint_aabbs(&m.skeleton, vertices, sv.skin, runtime.default_allocator())
    }
    mesh_cache[key] = m
    _mark_sdf_dirty_runtime()
    return &mesh_cache[key], true
}

@(private = "file")
_mark_sdf_dirty_runtime :: #force_inline proc() {
    if gfx.device() != nil {
        world_sdf_mark_dirty_debounced(12)
    } else {
        world_sdf_mark_dirty()
    }
}

// Drops every cached part of the asset, and lets failed parts try again — this
// is the call a re-import makes, and the new artifact deserves a fresh attempt.
mesh_unload :: proc(guid: Asset_GUID) {
    _mesh_unload_impl(guid, true)
}

// Evicts cached disk-backed / non-external-GPU meshes whose GUID is not in `keep`,
// reclaiming GPU vertex/index buffers safely via gfx's deferred release queue.
mesh_cache_evict_unused :: proc(keep: map[Asset_GUID]bool) -> int {
    if len(mesh_cache) == 0 do return 0
    evict_set := make(map[Asset_GUID]bool, 16, context.temp_allocator)
    for key, &m in mesh_cache {
        if m.external_gpu do continue
        if !(key.guid in keep) {
            evict_set[key.guid] = true
        }
    }
    for guid in evict_set {
        _mesh_unload_impl(guid, mark_sdf_dirty = false)
    }
    return len(evict_set)
}

@(private = "file")
_mesh_unload_impl :: proc(guid: Asset_GUID, mark_sdf_dirty: bool) {
    prev_alloc := context.allocator
    context.allocator = runtime.default_allocator()
    defer context.allocator = prev_alloc
    if mark_sdf_dirty {
        _mark_sdf_dirty_runtime()
    }
    _mesh_parts_free(guid)
    delete_key(&_mesh_parts, guid)
    _mesh_clips_free(guid)
    delete_key(&_mesh_clips, guid)
    keys := make([dynamic]Mesh_Key, context.temp_allocator)
    for key in mesh_cache {
        if key.guid == guid do append(&keys, key)
    }
    for key in keys {
        mesh := &mesh_cache[key]
        _mesh_destroy(mesh)
        delete_key(&mesh_cache, key)
    }

    failed := make([dynamic]Mesh_Key, context.temp_allocator)
    for key in _mesh_failed {
        if key.guid == guid do append(&failed, key)
    }
    for key in failed {
        delete_key(&_mesh_failed, key)
    }
    skel_keys := make([dynamic]Mesh_Key, context.temp_allocator)
    for key in _skeleton_cache {
        if key.guid == guid do append(&skel_keys, key)
    }
    for key in skel_keys {
        cs := &_skeleton_cache[key]
        for n in cs.joint_names do delete(n)
        delete(cs.joint_names)
        delete(cs.inverse_binds)
        skeleton_data_destroy(&cs.skeleton, runtime.default_allocator())
        delete_key(&_skeleton_cache, key)
    }
    skel_failed := make([dynamic]Mesh_Key, context.temp_allocator)
    for key in _skeleton_failed {
        if key.guid == guid do append(&skel_failed, key)
    }
    for key in skel_failed {
        delete_key(&_skeleton_failed, key)
    }
}

// Creates or updates an in-memory procedural/CSG mesh directly in `mesh_cache`
// under `(guid, 0)`. Allows runtime CSG chunks, CAD blockout brushes, and
// fractured debris to render with standard `MeshFilter` + `MeshRenderer`
// (inheriting full multi-light shading, materials, selection outlines, and picking).
mesh_upsert_procedural :: proc(
    guid:             Asset_GUID,
    vertices:         []gfx.Vertex,
    indices:          []u32,
    submeshes:        []Mesh_Submesh = nil,
    keep_cpu_buffers: bool = true,
    mark_sdf_dirty:   bool = true,
) -> (^Mesh, bool) {
    if len(vertices) == 0 || len(indices) == 0 do return nil, false
    alloc := mesh_cache.allocator if mesh_cache.allocator.procedure != nil else runtime.default_allocator()
    prev_alloc := context.allocator
    context.allocator = alloc
    defer context.allocator = prev_alloc
    if mesh_cache == nil {
        mesh_cache = make(map[Mesh_Key]Mesh, alloc)
    }

    key := Mesh_Key{guid, 0}
    delete_key(&_mesh_failed, key)

    if existing, ok := &mesh_cache[key]; ok {
        _mesh_destroy(existing)
        delete_key(&mesh_cache, key)
    }

    aabb_min := vertices[0].position
    aabb_max := vertices[0].position
    for v in vertices[1:] {
        aabb_min.x = min(aabb_min.x, v.position.x)
        aabb_min.y = min(aabb_min.y, v.position.y)
        aabb_min.z = min(aabb_min.z, v.position.z)
        aabb_max.x = max(aabb_max.x, v.position.x)
        aabb_max.y = max(aabb_max.y, v.position.y)
        aabb_max.z = max(aabb_max.z, v.position.z)
    }

    gpu: gfx.Mesh
    if gfx.device() != nil {
        gpu = gfx.mesh_create(vertices, indices)
    }

    owned_submeshes: []Mesh_Submesh
    if len(submeshes) > 0 {
        owned_submeshes = make([]Mesh_Submesh, len(submeshes), alloc)
        copy(owned_submeshes, submeshes)
    } else {
        owned_submeshes = make([]Mesh_Submesh, 1, alloc)
        owned_submeshes[0] = Mesh_Submesh{
            first_index = 0,
            index_count = u32(len(indices)),
        }
    }

    m := Mesh{
        guid             = guid,
        aabb_min         = aabb_min,
        aabb_max         = aabb_max,
        sdf_is_ellipsoid = mesh_detect_ellipsoid_shape(vertices, aabb_min, aabb_max),
        submeshes        = owned_submeshes,
        gpu              = gpu,
    }
    if keep_cpu_buffers {
        m.bind_vertices = make([]gfx.Vertex, len(vertices), alloc)
        copy(m.bind_vertices, vertices)
        m.bind_indices = make([]u32, len(indices), alloc)
        copy(m.bind_indices, indices)
    }
    mesh_cache[key] = m
    if mark_sdf_dirty {
        _mark_sdf_dirty_runtime()
    }
    return &mesh_cache[key], true
}

// Registers or updates a procedural cache entry whose GPU vertex/index buffers are owned externally
// (e.g. GPU compute soft deformer cycling buffers), bypassing CPU staging and GPU recreate churn.
mesh_upsert_external_gpu :: proc(
    guid:           Asset_GUID,
    gpu:            gfx.Mesh,
    aabb_min:       [3]f32,
    aabb_max:       [3]f32,
    submeshes:      []Mesh_Submesh = nil,
    mark_sdf_dirty: bool = false,
) -> (^Mesh, bool) {
    if gpu.vbuf == nil || gpu.ibuf == nil || gpu.index_count == 0 do return nil, false
    alloc := mesh_cache.allocator if mesh_cache.allocator.procedure != nil else runtime.default_allocator()
    prev_alloc := context.allocator
    context.allocator = alloc
    defer context.allocator = prev_alloc
    if mesh_cache == nil {
        mesh_cache = make(map[Mesh_Key]Mesh, alloc)
    }

    key := Mesh_Key{guid, 0}
    delete_key(&_mesh_failed, key)
    if existing, ok := &mesh_cache[key]; ok {
        _mesh_destroy(existing)
        delete_key(&mesh_cache, key)
    }

    owned_submeshes: []Mesh_Submesh
    if len(submeshes) > 0 {
        owned_submeshes = make([]Mesh_Submesh, len(submeshes), alloc)
        copy(owned_submeshes, submeshes)
    } else {
        owned_submeshes = make([]Mesh_Submesh, 1, alloc)
        owned_submeshes[0] = Mesh_Submesh{
            first_index = 0,
            index_count = gpu.index_count,
        }
    }

    mesh_cache[key] = Mesh{
        guid         = guid,
        aabb_min     = aabb_min,
        aabb_max     = aabb_max,
        submeshes    = owned_submeshes,
        gpu          = gpu,
        external_gpu = true,
    }
    if mark_sdf_dirty {
        _mark_sdf_dirty_runtime()
    }
    return &mesh_cache[key], true
}

mesh_remove_procedural :: proc(guid: Asset_GUID, mark_sdf_dirty: bool = true) {
    if !_mesh_cache_ready && len(mesh_cache) == 0 do return
    _mesh_unload_impl(guid, mark_sdf_dirty)
}

mesh_local_bounds :: proc(guid: Asset_GUID, part: i32 = 0) -> (bmin, bmax: [3]f32, ok: bool) {
    if !_mesh_cache_ready && len(mesh_cache) == 0 do return {}, {}, false
    if m, mok := &mesh_cache[Mesh_Key{guid, part}]; mok {
        return m.aabb_min, m.aabb_max, true
    }
    return {}, {}, false
}

// Reads CPU vertices and triangle indices for any `MeshFilter` (both procedural in-memory meshes
// and disk-backed glTF mesh artifacts) so the CAD Mesh Editor and Mesh->CSG Compliance Checker
// can inspect, edit, and convert any mesh in the scene.
mesh_read_cpu_geometry :: proc(mf: ^MeshFilter, alloc := context.temp_allocator) -> (vertices: []gfx.Vertex, indices: []u32, ok: bool) {
    if mf == nil || asset_guid_is_empty(mf.mesh.guid) do return nil, nil, false
    part, pok := mesh_filter_part(mf)
    if !pok do return nil, nil, false

    key := Mesh_Key{mf.mesh.guid, part}
    if _mesh_cache_ready || len(mesh_cache) > 0 {
        if m, mok := &mesh_cache[key]; mok && len(m.bind_vertices) > 0 && len(m.bind_indices) > 0 {
            v_out := make([]gfx.Vertex, len(m.bind_vertices), alloc)
            copy(v_out, m.bind_vertices)
            i_out := make([]u32, len(m.bind_indices), alloc)
            copy(i_out, m.bind_indices)
            return v_out, i_out, true
        }
    }

    whole := _artifact_path(uuid.Identifier(mf.mesh.guid))
    defer delete(whole)
    artifact := ""
    if whole != "" {
        artifact = part > 0 ? mesh_part_artifact_path(whole, int(part - 1), context.temp_allocator) : whole
    }
    verts: []gfx.Vertex
    inds: []u32
    parse_ok := false
    if artifact != "" {
        if blob, read_err := vfs_read_entire_file(artifact, context.temp_allocator); read_err == nil {
            _, verts, inds, _, parse_ok = _mesh_artifact_parse(blob)
        }
    }
    if !parse_ok || len(verts) == 0 || len(inds) == 0 {
        if source_path, path_ok := asset_db_get_path(uuid.Identifier(mf.mesh.guid)); path_ok &&
           asset_pipeline_request_import(source_path, force = whole != "") {
            delete(whole)
            whole = _artifact_path(uuid.Identifier(mf.mesh.guid))
            if whole != "" {
                artifact = part > 0 ? mesh_part_artifact_path(whole, int(part - 1), context.temp_allocator) : whole
                if blob2, err2 := vfs_read_entire_file(artifact, context.temp_allocator); err2 == nil {
                    _, verts, inds, _, parse_ok = _mesh_artifact_parse(blob2)
                }
            }
        }
    }
    if !parse_ok || len(verts) == 0 || len(inds) == 0 do return nil, nil, false

    // Cache CPU vertices/indices on the resident `Mesh` entry so repeated queries never hit disk
    if _mesh_cache_ready {
        if m, mok := &mesh_cache[key]; mok && len(m.bind_vertices) == 0 {
            c_alloc := mesh_cache.allocator if mesh_cache.allocator.procedure != nil else runtime.default_allocator()
            m.bind_vertices = make([]gfx.Vertex, len(verts), c_alloc)
            copy(m.bind_vertices, verts)
            m.bind_indices = make([]u32, len(inds), c_alloc)
            copy(m.bind_indices, inds)
        }
    }
    // Always return caller-owned cloned slices on `alloc` (never interior pointers into the artifact blob!)
    v_out := make([]gfx.Vertex, len(verts), alloc)
    copy(v_out, verts)
    i_out := make([]u32, len(inds), alloc)
    copy(i_out, inds)
    return v_out, i_out, true
}

@(private = "file")
_mesh_clone_skeleton_from_view :: proc(
    sv: Mesh_Skin_View,
    joint_count: int,
    alloc: runtime.Allocator,
) -> (joint_names: []string, inverse_binds: []matrix[4, 4]f32, skel: Skeleton_Data) {
    if joint_count <= 0 do return nil, nil, {}
    split := mesh_joint_names(sv.names, joint_count, context.temp_allocator)
    joint_names = make([]string, joint_count, alloc)
    for i in 0 ..< joint_count {
        joint_names[i] = strings.clone(split[i], alloc)
    }
    inverse_binds = make([]matrix[4, 4]f32, joint_count, alloc)
    copy(inverse_binds, sv.inverse_binds)

    skel.parent_indices = make([]i16, joint_count, alloc)
    copy(skel.parent_indices, sv.parent_indices)
    skel.topo_order = make([]u16, joint_count, alloc)
    copy(skel.topo_order, sv.topo_order)
    skel.rest_local_pos = make([][3]f32, joint_count, alloc)
    copy(skel.rest_local_pos, sv.rest_local_pos)
    skel.rest_local_rot = make([][4]f32, joint_count, alloc)
    copy(skel.rest_local_rot, sv.rest_local_rot)
    skel.rest_local_scale = make([][3]f32, joint_count, alloc)
    copy(skel.rest_local_scale, sv.rest_local_scale)
    skel.joint_name_hashes, skel.joint_norm_hashes = skeleton_build_hashes(joint_names, alloc)
    skeleton_populate_derived(&skel, alloc)
    return joint_names, inverse_binds, skel
}

@(private = "file")
_skeleton_clone_out :: proc(
    src_names: []string,
    src_ib:    []matrix[4, 4]f32,
    src_skel:  ^Skeleton_Data,
    alloc:     runtime.Allocator,
) -> (joint_names: []string, inverse_binds: []matrix[4, 4]f32, skel: Skeleton_Data) {
    j := len(src_names)
    if j == 0 do return nil, nil, {}
    joint_names = make([]string, j, alloc)
    for n, i in src_names do joint_names[i] = strings.clone(n, alloc)
    inverse_binds = make([]matrix[4, 4]f32, j, alloc)
    copy(inverse_binds, src_ib)
    skel.parent_indices = make([]i16, j, alloc)
    copy(skel.parent_indices, src_skel.parent_indices)
    skel.topo_order = make([]u16, j, alloc)
    copy(skel.topo_order, src_skel.topo_order)
    skel.rest_local_pos = make([][3]f32, j, alloc)
    copy(skel.rest_local_pos, src_skel.rest_local_pos)
    skel.rest_local_rot = make([][4]f32, j, alloc)
    copy(skel.rest_local_rot, src_skel.rest_local_rot)
    skel.rest_local_scale = make([][3]f32, j, alloc)
    copy(skel.rest_local_scale, src_skel.rest_local_scale)
    skel.joint_name_hashes = make([]u64, j, alloc)
    copy(skel.joint_name_hashes, src_skel.joint_name_hashes)
    skel.joint_norm_hashes = make([]u64, j, alloc)
    copy(skel.joint_norm_hashes, src_skel.joint_norm_hashes)
    skel.skeleton_hash = src_skel.skeleton_hash
    if len(src_skel.rest_actor_pos) == j {
        skel.rest_actor_pos   = make([][3]f32, j, alloc)
        skel.rest_actor_rot   = make([][4]f32, j, alloc)
        skel.rest_actor_scale = make([][3]f32, j, alloc)
        copy(skel.rest_actor_pos, src_skel.rest_actor_pos)
        copy(skel.rest_actor_rot, src_skel.rest_actor_rot)
        copy(skel.rest_actor_scale, src_skel.rest_actor_scale)
    }
    if len(src_skel.joint_aabb_valid) == j {
        skel.joint_aabb_min   = make([][3]f32, j, alloc)
        skel.joint_aabb_max   = make([][3]f32, j, alloc)
        skel.joint_aabb_valid = make([]bool, j, alloc)
        copy(skel.joint_aabb_min, src_skel.joint_aabb_min)
        copy(skel.joint_aabb_max, src_skel.joint_aabb_max)
        copy(skel.joint_aabb_valid, src_skel.joint_aabb_valid)
    }
    return joint_names, inverse_binds, skel
}

// Loads a RIGMESH3 asset's embedded skeleton & inverse-bind tables without requiring a GPU device.
// Safe in headless tests, importers, bone spawners, and animation inverters.
mesh_load_skeleton :: proc(
    guid: Asset_GUID,
    part: i32 = 0,
    alloc := context.temp_allocator,
) -> (joint_names: []string, inverse_binds: []matrix[4, 4]f32, skel: Skeleton_Data, ok: bool) {
    if asset_guid_is_empty(guid) do return nil, nil, {}, false
    key := Mesh_Key{guid, part}
    if _mesh_cache_ready || len(mesh_cache) > 0 {
        if m, mok := &mesh_cache[key]; mok && len(m.joint_names) > 0 && len(m.skeleton.topo_order) == len(m.joint_names) {
            joint_names, inverse_binds, skel = _skeleton_clone_out(m.joint_names, m.inverse_binds, &m.skeleton, alloc)
            return joint_names, inverse_binds, skel, true
        }
    }
    if _mesh_cache_ready {
        if cs, cok := &_skeleton_cache[key]; cok {
            if len(cs.joint_names) == 0 do return nil, nil, {}, false
            joint_names, inverse_binds, skel = _skeleton_clone_out(cs.joint_names, cs.inverse_binds, &cs.skeleton, alloc)
            return joint_names, inverse_binds, skel, true
        }
        if key in _skeleton_failed do return nil, nil, {}, false
    }

    whole := _artifact_path(uuid.Identifier(guid))
    defer delete(whole)
    artifact := ""
    if whole != "" {
        artifact = part > 0 ? mesh_part_artifact_path(whole, int(part - 1), context.temp_allocator) : whole
    }

    header: Mesh_Artifact_Header
    sv: Mesh_Skin_View
    artifact_valid := false
    has_skin := false
    if artifact != "" {
        if blob, read_err := vfs_read_entire_file(artifact, context.temp_allocator); read_err == nil {
            if h, _, _, _, h_ok := _mesh_artifact_parse(blob); h_ok {
                artifact_valid = true
                header = h
                if h.joint_count > 0 {
                    if skin_v, s_ok := _mesh_artifact_parse_skin(blob, h); s_ok {
                        sv = skin_v
                        has_skin = true
                    }
                }
            }
        }
    }
    if !artifact_valid {
        if source_path, path_ok := asset_db_get_path(uuid.Identifier(guid)); path_ok &&
           asset_pipeline_request_import(source_path, force = whole != "") {
            delete(whole)
            whole = _artifact_path(uuid.Identifier(guid))
            if whole != "" {
                artifact = part > 0 ? mesh_part_artifact_path(whole, int(part - 1), context.temp_allocator) : whole
                if blob2, err2 := vfs_read_entire_file(artifact, context.temp_allocator); err2 == nil {
                    if h2, _, _, _, h2_ok := _mesh_artifact_parse(blob2); h2_ok {
                        artifact_valid = true
                        header = h2
                        if h2.joint_count > 0 {
                            if skin_v2, s2_ok := _mesh_artifact_parse_skin(blob2, h2); s2_ok {
                                sv = skin_v2
                                has_skin = true
                            }
                        }
                    }
                }
            }
        }
    }
    if !has_skin || header.joint_count == 0 {
        if _mesh_cache_ready {
            if artifact_valid {
                // Valid unskinned mesh: negative-cache so headless ticks never hit disk again.
                _skeleton_cache[key] = {}
            } else {
                _skeleton_failed[key] = true
            }
        }
        return nil, nil, {}, false
    }

    if _mesh_cache_ready {
        c_alloc := runtime.default_allocator()
        c_jn, c_ib, c_sk := _mesh_clone_skeleton_from_view(sv, int(header.joint_count), c_alloc)
        _skeleton_cache[key] = _Cached_Skeleton{
            joint_names   = c_jn,
            inverse_binds = c_ib,
            skeleton      = c_sk,
        }
        joint_names, inverse_binds, skel = _skeleton_clone_out(c_jn, c_ib, &c_sk, alloc)
        return joint_names, inverse_binds, skel, true
    }

    joint_names, inverse_binds, skel = _mesh_clone_skeleton_from_view(sv, int(header.joint_count), alloc)
    return joint_names, inverse_binds, skel, true
}

// Writes a binary glTF 2.0 `.glb` asset under `assets/meshes/<sanitized>.glb` using the active-project
// write jail + atomic replace, refreshes `AssetDB`, and returns the persisted disk `Asset_GUID`.
mesh_save_glb_to_project :: proc(
    raw_name: string,
    verts:    []gfx.Vertex,
    inds:     []u32,
    alloc     := context.temp_allocator,
) -> (glb_path: string, guid: Asset_GUID, ok: bool) {
    if len(verts) < 3 || len(inds) < 3 do return "", {}, false
    safe_name := sanitize_filename_segment(raw_name, "Haati_Mesh", context.temp_allocator)
    base_dir := asset_db.root_path
    if len(base_dir) == 0 {
        if !has_active_project() do return "", {}, false
        base_dir = fmt.tprintf("%s/assets", strings.trim_right(active_project_root(), "/\\"))
    }
    meshes_dir := fmt.tprintf("%s/meshes", strings.trim_right(base_dir, "/\\"))
    if !path_is_writable_in_active_project(meshes_dir) do return "", {}, false
    out_path := fmt.tprintf("%s/%s.glb", meshes_dir, safe_name)
    if !path_is_writable_in_active_project(out_path) do return "", {}, false
    _ = os.make_directory_all(meshes_dir)

    v_cnt := len(verts)
    i_cnt := len(inds)
    pos_arr  := make([][3]f32, v_cnt, context.temp_allocator)
    norm_arr := make([][3]f32, v_cnt, context.temp_allocator)
    uv_arr   := make([][2]f32, v_cnt, context.temp_allocator)
    min_p := [3]f32{ max(f32),  max(f32),  max(f32)}
    max_p := [3]f32{-max(f32), -max(f32), -max(f32)}
    for v, vi in verts {
        pos_arr[vi]  = v.position
        norm_arr[vi] = v.normal
        uv_arr[vi]   = v.uv
        min_p = linalg.min(min_p, v.position)
        max_p = linalg.max(max_p, v.position)
    }

    pos_bytes  := v_cnt * size_of([3]f32)
    norm_bytes := v_cnt * size_of([3]f32)
    uv_bytes   := v_cnt * size_of([2]f32)
    ind_bytes  := i_cnt * size_of(u32)

    off_pos  := 0
    off_norm := off_pos + pos_bytes
    off_uv   := off_norm + norm_bytes
    off_ind  := off_uv + uv_bytes
    bin_raw_len := off_ind + ind_bytes
    bin_pad_len := (bin_raw_len + 3) & ~int(3)

    json_str := fmt.tprintf(
        `{{"asset":{{"version":"2.0","generator":"Haati Engine"}},"scene":0,"scenes":[{{"nodes":[0]}}],"nodes":[{{"mesh":0,"name":"%s"}}],"meshes":[{{"name":"%s","primitives":[{{"attributes":{{"POSITION":0,"NORMAL":1,"TEXCOORD_0":2}},"indices":3,"mode":4}}]}}],"buffers":[{{"byteLength":%d}}],"bufferViews":[{{"buffer":0,"byteOffset":%d,"byteLength":%d,"target":34962}},{{"buffer":0,"byteOffset":%d,"byteLength":%d,"target":34962}},{{"buffer":0,"byteOffset":%d,"byteLength":%d,"target":34962}},{{"buffer":0,"byteOffset":%d,"byteLength":%d,"target":34963}}],"accessors":[{{"bufferView":0,"componentType":5126,"count":%d,"type":"VEC3","min":[%.6f,%.6f,%.6f],"max":[%.6f,%.6f,%.6f]}},{{"bufferView":1,"componentType":5126,"count":%d,"type":"VEC3"}},{{"bufferView":2,"componentType":5126,"count":%d,"type":"VEC2"}},{{"bufferView":3,"componentType":5125,"count":%d,"type":"SCALAR"}}]}}`,
        safe_name, safe_name,
        bin_pad_len,
        off_pos, pos_bytes,
        off_norm, norm_bytes,
        off_uv, uv_bytes,
        off_ind, ind_bytes,
        v_cnt, min_p.x, min_p.y, min_p.z, max_p.x, max_p.y, max_p.z,
        v_cnt,
        v_cnt,
        i_cnt,
    )
    json_raw_len := len(json_str)
    json_pad_len := (json_raw_len + 3) & ~int(3)
    total_glb_len := 12 + 8 + json_pad_len + 8 + bin_pad_len

    glb_buf := make([]u8, total_glb_len, context.temp_allocator)
    write_u32_le :: #force_inline proc(dst: []u8, offset: int, val: u32) {
        dst[offset + 0] = u8(val & 0xFF)
        dst[offset + 1] = u8((val >> 8) & 0xFF)
        dst[offset + 2] = u8((val >> 16) & 0xFF)
        dst[offset + 3] = u8((val >> 24) & 0xFF)
    }
    write_u32_le(glb_buf, 0, 0x46546C67)
    write_u32_le(glb_buf, 4, 2)
    write_u32_le(glb_buf, 8, u32(total_glb_len))
    write_u32_le(glb_buf, 12, u32(json_pad_len))
    write_u32_le(glb_buf, 16, 0x4E4F534A)
    copy(glb_buf[20 : 20 + json_raw_len], transmute([]u8)json_str)
    for i in json_raw_len ..< json_pad_len {
        glb_buf[20 + i] = 0x20
    }
    bin_chunk_off := 20 + json_pad_len
    write_u32_le(glb_buf, bin_chunk_off + 0, u32(bin_pad_len))
    write_u32_le(glb_buf, bin_chunk_off + 4, 0x004E4942)
    bin_data := glb_buf[bin_chunk_off + 8 : bin_chunk_off + 8 + bin_pad_len]
    copy(bin_data[off_pos  : off_pos  + pos_bytes],  slice.to_bytes(pos_arr))
    copy(bin_data[off_norm : off_norm + norm_bytes], slice.to_bytes(norm_arr))
    copy(bin_data[off_uv   : off_uv   + uv_bytes],   slice.to_bytes(uv_arr))
    copy(bin_data[off_ind  : off_ind  + ind_bytes],  slice.to_bytes(inds))

    if !os_write_file_atomic(out_path, glb_buf) {
        return "", {}, false
    }

    disk_guid: Asset_GUID
    if len(asset_db.root_path) > 0 {
        asset_db_request_refresh()
        if disk_id, g_ok := asset_db_get_guid(out_path); g_ok {
            disk_guid = Asset_GUID(disk_id)
        } else {
            return "", {}, false
        }
    }
    return strings.clone(out_path, alloc), disk_guid, true
}

