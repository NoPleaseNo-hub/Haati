package engine

// Unified Engine Rendering & Graphics Settings (`graphics_settings.odin`).
// Exposed under `Edit -> Settings -> Engine -> Graphics & Rendering`.

GI_Solver_Mode :: enum u8 {
	Off                = 0,
	Screen_Probe_Lumen = 1,
	Cascaded_SDFGI     = 2,
}

Tonemap_Mode :: enum u8 {
	Crisp_Vulkan  = 0,
	ACES_Filmic   = 1,
	Neutral_Clamp = 2,
}

Graphics_Settings :: struct {
	default_shadow_strength:    f32    `decor:header("Direct Lighting & Shadows") decor:range(0.0, 1.0) decor:tooltip(desc="Default shadow opacity for new Light components (1.0 blocks 100% of direct light under roofs/platforms so indirect GI provides bounce).")`,
	shadowed_probe_captures:    bool   `decor:tooltip(desc="Reuse the main directional/spot/point shadow atlas when rendering reflection probes for realistic sunlit doorways and dark caves.")`,
	default_camera_clear_color: [4]f32 `decor:color() decor:tooltip(desc="Default void clear color assigned when creating or resetting Camera components (pure black by default).")`,

	gi_solver_mode:                GI_Solver_Mode `decor:header("Global Illumination") decor:tooltip(desc="Select GI solver: Screen_Probe_Lumen (Cinematic hybrid GI: richest bent-normal contact bounce & screen detail; world-seeded disocclusion), Cascaded_SDFGI (100% world-locked GI: zero camera-motion ripples, zero temporal lag; best for fast shooters, VR & large worlds), or Off.")`,
	probe_diffuse_gi_when_gi_off:  bool           `decor:tooltip(desc="Optional fallback when GI Solver is Off: allow reflection probes to inject indirect diffuse irradiance (off by default so GI=Off renders clean direct lighting).")`,
	ambient_enclosure_when_gi_off: bool           `decor:tooltip(desc="Optional fallback when GI Solver is Off: keep coarse World-SDF sky-enclosure darkening active on walls/recesses (off by default to prevent coarse SDF blotches when GI=Off).")`,
	lumen_intensity:            f32            `decor:range(0.0, 3.0) decor:tooltip(desc="Indirect bounce and emissive light intensity for active GI solver.")`,
	lumen_max_trace_m:          f32            `decor:range(4.0, 48.0) decor:tooltip(desc="Maximum 3D ray/SDF trace distance (meters) for indirect GI.")`,
	lumen_temporal_blend:       f32            `decor:range(0.0, 0.95) decor:tooltip(desc="Temporal accumulation factor for Screen-Probe Lumen (0 = raw single-frame resolve).")`,
	tonemap_mode:               Tonemap_Mode   `decor:header("Vulkan Crisp Display & Sharpening") decor:tooltip(desc="Crisp Vulkan preserves rich UT3/UT2004 primary colors and deep blacks without ACES pastel washout.")`,
	fxaa_enabled:               bool           `decor:tooltip(desc="Enable fast FXAA 3.11 edge antialiasing on 3D views before RCAS sharpening.")`,
	sharpen_strength:           f32            `decor:range(0.0, 1.0) decor:tooltip(desc="AMD RCAS contrast-adaptive sharpening applied cleanly to 3D views (0 = off).")`,

	skybox_enabled:             bool           `decor:header("Procedural Skybox & Atmospheric Fog") decor:tooltip(desc="Render analytic Rayleigh sky dome + sun disc on 3D background pixels whenever the scene is lit (disabled automatically in void/dark scenes).")`,
	sky_zenith_color:           [3]f32         `decor:color() decor:tooltip(desc="Upper zenith sky color (sRGB tint).")`,
	sky_horizon_color:          [3]f32         `decor:color() decor:tooltip(desc="Horizon haze sky color.")`,
	sky_ground_color:           [3]f32         `decor:color() decor:tooltip(desc="Lower hemisphere ground bounce tint.")`,
	fog_enabled:                bool           `decor:tooltip(desc="Enable analytic exponential distance + height fog on 3D geometry.")`,
	fog_color:                  [3]f32         `decor:color() decor:tooltip(desc="Atmospheric fog scatter color.")`,
	fog_density:                f32            `decor:range(0.0, 0.5) decor:tooltip(desc="Exponential fog density coefficient.")`,
	fog_start:                  f32            `decor:range(0.0, 500.0) decor:tooltip(desc="Distance from camera (meters) before fog begins accumulating.")`,
	fog_height_falloff:         f32            `decor:range(0.0, 2.0) decor:tooltip(desc="Vertical exponential density falloff rate (0 = uniform distance fog).")`,
	fog_base_height:            f32            `decor:range(-200.0, 200.0) decor:tooltip(desc="World Y elevation (meters) where fog reaches full density.")`,

	bloom_enabled:              bool           `decor:header("HDR Bloom") decor:tooltip(desc="Enable soft Jimenez dual-filter HDR bloom around emissives and bright specular highlights.")`,
	bloom_intensity:            f32            `decor:range(0.0, 2.0) decor:tooltip(desc="Additive HDR bloom halo intensity in SceneView and GameView.")`,
	bloom_threshold:            f32            `decor:range(0.0, 4.0) decor:tooltip(desc="Minimum linear HDR brightness required to contribute to bloom.")`,
	bloom_scatter:              f32            `decor:range(0.0, 1.0) decor:tooltip(desc="Bloom mip pyramid scatter blend radius.")`,

	world_sdf_enabled:          bool   `decor:header("World Distance Field & Contact AO") decor:tooltip(desc="Enable 2-cascade GPU 3D Signed Distance Field for soft crevice Distance Field AO (DFAO) and GI ray tracing.")`,
	dfao_intensity:             f32    `decor:range(0.0, 1.5) decor:tooltip(desc="Soft corner and wall-seam Distance Field Ambient Occlusion intensity from the World SDF.")`,
	gtao_enabled:               bool   `decor:header("Ambient Occlusion (GTAO & Contact Shadows)") decor:tooltip(desc="Enable half-resolution Horizon-Based GTAO contact & crevice darkening.")`,
	sscs_enabled:               bool   `decor:tooltip(desc="Enable 8-step Screen-Space Contact Shadows in tight floor/wall corners where shadow maps miss.")`,
	gtao_intensity:             f32    `decor:range(0.0, 2.0) decor:tooltip(desc="Luminance-aware contact darkening strength (full strength in dark crevices, reduced on bright sunlit faces).")`,
	gtao_radius_m:              f32    `decor:range(0.25, 4.0) decor:tooltip(desc="World-space neighborhood search radius (meters) for corner and floor-contact occlusion.")`,
	gtao_power:                 f32    `decor:range(0.5, 4.0) decor:tooltip(desc="Contrast exponent shaping the GTAO falloff curve.")`,
}

@(project_settings={name="Graphics & Rendering"})
graphics_settings := Graphics_Settings{
	default_shadow_strength    = 1.0,
	shadowed_probe_captures    = true,
	default_camera_clear_color = {0.0, 0.0, 0.0, 1.0},

	gi_solver_mode                = .Cascaded_SDFGI,
	probe_diffuse_gi_when_gi_off  = false,
	ambient_enclosure_when_gi_off = false,
	lumen_intensity            = 1.0,
	lumen_max_trace_m          = 20.0,
	lumen_temporal_blend       = 0.78,
	tonemap_mode               = .Crisp_Vulkan,
	fxaa_enabled               = true,
	sharpen_strength           = 0.35,

	skybox_enabled             = true,
	sky_zenith_color           = {0.22, 0.42, 0.78},
	sky_horizon_color          = {0.58, 0.70, 0.84},
	sky_ground_color           = {0.14, 0.14, 0.16},
	fog_enabled                = false,
	fog_color                  = {0.58, 0.68, 0.80},
	fog_density                = 0.015,
	fog_start                  = 12.0,
	fog_height_falloff         = 0.08,
	fog_base_height            = 0.0,

	bloom_enabled              = true,
	bloom_intensity            = 0.35,
	bloom_threshold            = 0.90,
	bloom_scatter              = 0.72,

	world_sdf_enabled          = true,
	dfao_intensity             = 0.55,
	gtao_enabled               = true,
	sscs_enabled               = true,
	gtao_intensity             = 0.85,
	gtao_radius_m              = 1.4,
	gtao_power                 = 1.25,
}

gi_lumen_is_active :: proc() -> bool {
	return graphics_settings.gi_solver_mode == .Screen_Probe_Lumen
}

gi_sdfgi_is_active :: proc() -> bool {
	return graphics_settings.gi_solver_mode == .Cascaded_SDFGI
}

gi_any_sdf_gi_is_active :: proc() -> bool {
	return graphics_settings.gi_solver_mode != .Off
}
