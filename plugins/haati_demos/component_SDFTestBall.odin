package haati_demos

import engine "haati:engine"

// =============================================================================
// SDFTestBall — Interactive Hexagonal Slime & Rainbow SDF Lens Component
// =============================================================================
// Deforms smoothly around nearby World SDF geometry (slime squish + lateral bulge),
// supports live reflection-as-emissive output, direct HDR emissive glow, and
// a refractive see-through rainbow SDF lens visualizing distances near objects.

@(component={max=32, menu="Rendering/SDF Test Ball (Slime Lens)"})
@(typ_guid={guid = "d4e8a1b2-7c3f-4901-9e5a-6b2c8f4d1e30"})
SDFTestBall :: struct {
	using base: engine.CompData,

	radius:                     f32    `decor:header("Hex Geodesic Mesh") decor:range(0.15, 5.0)`,
	hex_subdivisions:           int    `decor:range(1, 3)`,
	faceted_hex_look:           bool   `decor:tooltip(desc="Flat-shaded crystal facets with hexagonal Goldberg Voronoi grid lines")`,

	slime_squish_enabled:       bool   `decor:header("SDF Slime Deformation")`,
	squish_strength:            f32    `decor:range(0.0, 2.0) decor:tooltip(desc="Outward SDF push & volume-preserving lateral slime bulge around solid surfaces")`,
	squish_margin:              f32    `decor:range(0.0, 0.75) decor:tooltip(desc="Soft cushion envelope (meters) where the slime starts flattening before contact")`,

	base_color:                 [4]f32 `decor:header("Surface & Lens Material") decor:color()`,
	roughness:                  f32    `decor:range(0.04, 1.0)`,

	reflections_enabled:        bool   `decor:header("Reflections & Emissive Layer")`,
	reflection_strength:        f32    `decor:range(0.0, 3.0)`,
	emit_reflection_as_emissive: bool  `decor:tooltip(desc="Route sampled reflections directly into HDR emissive output so reflections bloom and bounce light")`,
	reflection_emissive_boost:  f32    `decor:range(0.0, 4.0)`,

	emissive_enabled:           bool,
	emissive_color:             [4]f32 `decor:color()`,
	emissive_intensity:         f32    `decor:range(0.0, 12.0)`,

	see_through_lens:           bool   `decor:header("See-Through SDF Rainbow Lens")`,
	lens_opacity:               f32    `decor:range(0.05, 1.0)`,
	sdf_rainbow_enabled:        bool,
	sdf_rainbow_scale:          f32    `decor:range(0.2, 6.0) decor:tooltip(desc="Frequency of rainbow SDF distance contour bands")`,
	sdf_rainbow_intensity:      f32    `decor:range(0.0, 4.0)`,
}

reset_SDFTestBall :: proc(comp: ^SDFTestBall) {
	cleanup_SDFTestBall(comp)
	comp.radius                      = 0.85
	comp.hex_subdivisions            = 2
	comp.faceted_hex_look            = true
	comp.slime_squish_enabled        = true
	comp.squish_strength             = 1.0
	comp.squish_margin               = 0.14
	comp.base_color                  = {0.20, 0.88, 0.78, 1.0}
	comp.roughness                   = 0.08
	comp.reflections_enabled         = true
	comp.reflection_strength         = 1.35
	comp.emit_reflection_as_emissive = true
	comp.reflection_emissive_boost   = 1.25
	comp.emissive_enabled            = false
	comp.emissive_color              = {0.25, 0.95, 1.0, 1.0}
	comp.emissive_intensity          = 2.0
	comp.see_through_lens            = true
	comp.lens_opacity                = 0.24
	comp.sdf_rainbow_enabled         = true
	comp.sdf_rainbow_scale           = 2.2
	comp.sdf_rainbow_intensity       = 1.35
}

cleanup_SDFTestBall :: proc(comp: ^SDFTestBall) {
	if comp == nil do return
	if comp.owner != {} {
		_sdf_test_ball_release_runtime(comp.owner)
	}
	engine.comp_zero(comp)
}

on_destroy_SDFTestBall :: proc(comp: ^SDFTestBall) {
	if comp != nil && comp.owner != {} {
		_sdf_test_ball_release_runtime(comp.owner)
	}
}
