package engine

// Draws the sibling MeshFilter's mesh with Material assets (material.odin),
// one per submesh (Unity model: submesh i uses materials[i]). Missing or
// empty entries render plain white, lit.

// Controls whether a MeshRenderer is baked into the static World_SDF / brickmap
// or moves smoothly at runtime without triggering global GI/SDF rebuilds.
Object_Mobility :: enum u8 {
    Static  = 0, // Baked into static World_SDF & u64 Brickmap (edits/destruction update incrementally)
    Movable = 1, // Moving platforms, elevators, doors: excluded from static World_SDF/Brickmap rebuilds
    Dynamic = 2, // Physics rigidbodies & fast props: excluded from static World_SDF/Brickmap rebuilds
}

// Distance-based Mesh Level-of-Detail entry. When the camera exceeds
// `max_distance` meters from the entity, rendering switches to `mesh`.
Mesh_LOD :: struct {
    mesh:         Asset_GUID `ext:"glb,gltf,obj,fbx"`,
    max_distance: f32        `decor:range(0.0, 2000.0) decor:tooltip(desc="Switch to this LOD mesh when camera distance exceeds max_distance meters.")`,
}

@(component={menu="Mesh/MeshRenderer"})
@(typ_guid={guid = "73e161a0-c599-4cfb-9826-447e05baa76c"})
MeshRenderer :: struct {
    using base: CompData,
    materials:    [dynamic]Asset_GUID `ext:"mat" expand`,
    lod_levels:   [dynamic]Mesh_LOD   `decor:tooltip(desc="Optional distance-based LOD mesh overrides (sorted or unsorted by max_distance meters).")`,
    cast_shadows: bool,
    mobility:     Object_Mobility,
}

// Selects the coarsest configured LOD whose `max_distance` is exceeded by
// camera distance, falling back to LOD0 `(base_mesh, base_part)`.
mesh_renderer_select_lod :: proc(
    base_mesh:  Asset_GUID,
    base_part:  i32,
    lod_levels: []Mesh_LOD,
    cam_pos:    [3]f32,
    entity_pos: [3]f32,
) -> (mesh: Asset_GUID, part: i32) {
    if len(lod_levels) == 0 do return base_mesh, base_part
    d := entity_pos - cam_pos
    dist_sq := d.x * d.x + d.y * d.y + d.z * d.z
    best_mesh := base_mesh
    best_part := base_part
    best_dist := f32(-1.0)
    for lod in lod_levels {
        if lod.max_distance <= 0 || asset_guid_is_empty(lod.mesh) do continue
        if dist_sq >= lod.max_distance * lod.max_distance && lod.max_distance > best_dist {
            best_dist = lod.max_distance
            best_mesh = lod.mesh
            best_part = 0
        }
    }
    return best_mesh, best_part
}

reset_MeshRenderer :: proc(mr: ^MeshRenderer) {
    mr.cast_shadows = true
    mr.mobility = .Static
}

on_destroy_MeshRenderer :: proc(mr: ^MeshRenderer) {
    cleanup_MeshRenderer(mr)
}

cleanup_MeshRenderer :: proc(mr: ^MeshRenderer) {
    if mr.materials != nil do delete(mr.materials)
    if mr.lod_levels != nil do delete(mr.lod_levels)
    comp_zero(mr)
}
