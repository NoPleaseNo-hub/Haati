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

@(component={menu="Mesh/MeshRenderer"})
@(typ_guid={guid = "73e161a0-c599-4cfb-9826-447e05baa76c"})
MeshRenderer :: struct {
    using base: CompData,
    materials:    [dynamic]Asset_GUID `ext:"mat" expand`,
    cast_shadows: bool,
    mobility:     Object_Mobility,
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
    comp_zero(mr)
}
