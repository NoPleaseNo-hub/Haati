package engine

// =============================================================================
// NavInvoker Component — On-Demand 2.5D + 3D Volumetric NavMesh Streaming
// =============================================================================
// Place on the player, AI squad leaders, flying units, or probe anchors to stream
// 16m tiled 2.5D NavMesh + 3D NavVolume3D chunks within `generation_radius` and
// evict distant tiles beyond `removal_radius`.

@(component={max=256, menu="AI/NavInvoker"})
@(typ_guid={guid = "3d9c6e14-8a2b-47f1-b509-2f4c8e7a1365"})
NavInvoker :: struct {
	using base: CompData,

	generation_radius: f32,
	removal_radius:    f32,
	enable_3d_volume:  bool,
	volume_min_y:      f32, // Vertical bake floor offset relative to invoker world Y
	volume_max_y:      f32, // Vertical bake ceiling offset relative to invoker world Y
}

reset_NavInvoker :: proc(comp: ^NavInvoker) {
	cleanup_NavInvoker(comp)
	comp.generation_radius = 32.0
	comp.removal_radius    = 48.0
	comp.enable_3d_volume  = true
	comp.volume_min_y      = -8.0
	comp.volume_max_y      = 24.0
}

cleanup_NavInvoker :: proc(comp: ^NavInvoker) {
	if comp == nil do return
	comp_zero(comp)
}

on_destroy_NavInvoker :: proc(comp: ^NavInvoker) {
	_ = comp
}
