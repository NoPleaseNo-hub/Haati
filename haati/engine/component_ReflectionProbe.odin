package engine

// =============================================================================
// ReflectionProbe Component — Tier-1 Manual Strategic Cubemap & GI Probe
// =============================================================================
// Author explicit hero reflection/irradiance volumes for mirrors, shiny floors,
// corridors, and enclosed rooms. Takes highest atlas slot priority ahead of
// Tier-2 EQS open-space probes and Tier-3 fixed fallback grid probes.

Reflection_Probe_Update_Mode :: enum u8 {
	Dynamic_Time_Sliced = 0, // Re-captures incrementally whenever lights or CSG/world geometry change
	On_Awake_And_Dirty  = 1, // Bakes once on appear and on CSG/geometry edits
	Manual              = 2, // Only re-bakes on explicit Bake/Rebake action
}

@(component={max=64, menu="Lighting/ReflectionProbe"})
@(typ_guid={guid = "8f4b2c71-6e93-4d18-a5c2-1b7e904d3a62"})
ReflectionProbe :: struct {
	using base: CompData,

	intensity:        f32                        `decor:min(0)`,
	influence_radius: f32                        `decor:min(0.5)`,
	box_projection:   bool,
	box_extents:      [3]f32                     `decor:min(0.5)`,
	priority:         i32,
	update_mode:      Reflection_Probe_Update_Mode,
	diffuse_gi_boost: f32                        `decor:range(0, 4)`,
	near_clip:        f32                        `decor:range(0.05, 2.0)`,
	far_clip:         f32                        `decor:range(5.0, 250.0)`,
}

reset_ReflectionProbe :: proc(comp: ^ReflectionProbe) {
	cleanup_ReflectionProbe(comp)
	comp.intensity        = 1.0
	comp.influence_radius = 12.0
	comp.box_projection   = true
	comp.box_extents      = {8.0, 5.0, 8.0}
	comp.priority         = 0
	comp.update_mode      = .Dynamic_Time_Sliced
	comp.diffuse_gi_boost = 1.0
	comp.near_clip        = 0.15
	comp.far_clip         = 80.0
}

cleanup_ReflectionProbe :: proc(comp: ^ReflectionProbe) {
	if comp == nil do return
	comp_zero(comp)
}

on_destroy_ReflectionProbe :: proc(comp: ^ReflectionProbe) {
	_ = comp
	reflection_probes_mark_all_dirty()
}
