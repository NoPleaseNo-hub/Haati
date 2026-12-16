// =============================================================================
// HAATI MATERIAL FUNCTION LIBRARY — WATER SURFACE OPS (`mat_lib/water_surface.glsl`)
// =============================================================================
// Reusable Material Studio V2 `@mat_node` functions for custom PBR water shaders:
// dual-layer Voronoi/FBM ripples, Beer-Lambert depth absorption, and World SDF foam.

#ifndef HAATI_MAT_LIB_WATER_SURFACE_GLSL
#define HAATI_MAT_LIB_WATER_SURFACE_GLSL

/// @mat_node category="Water" desc="Dual-layer animated water ripple heightfield [0..1] from world XZ" default(scale=2.2) default(speed=1.0) default(flow_dir=0,-1) range(scale=0.2..16)
float mat_water_ripple_height(vec3 world_pos, vec2 flow_dir, float time, float scale, float speed) {
    float fl2 = dot(flow_dir, flow_dir);
    vec2 fdir = (fl2 > 1e-6) ? (flow_dir * inversesqrt(fl2)) : vec2(0.0, -1.0);
    float rt = time * max(speed, 0.05);
    vec2 p1 = world_pos.xz * max(scale, 0.1) - fdir * (rt * 0.55);
    vec2 p2 = world_pos.xz * (max(scale, 0.1) * 1.85) + vec2(fdir.y, -fdir.x) * (rt * 0.35);
    vec3 v1 = mat_voronoi2d(p1, 13u);
    vec3 v2 = mat_voronoi2d(p2, 47u);
    float f = mat_fbm2d(world_pos.xz * (max(scale, 0.1) * 0.9) - fdir * (rt * 0.4), 3, 91u);
    return clamp(v1.x * 0.45 + v2.x * 0.35 + f * 0.20, 0.0, 1.0);
}

/// @mat_node category="Water" desc="Beer-Lambert shallow-to-deep water color absorption using World SDF depth" default(shallow_col=0.06,0.34,0.42) default(deep_col=0.01,0.06,0.14) default(depth_scale=1.2) range(depth_scale=0.1..8)
vec3 mat_water_depth_absorb(vec3 world_pos, vec3 shallow_col, vec3 deep_col, float depth_scale) {
    float d = 1.0;
    if (sdf_info.x > 0.5) {
        d = max(sample_world_sdf(world_pos), 0.0);
    }
    float absorb = 1.0 - exp(-d * max(depth_scale, 0.05));
    return mix(shallow_col, deep_col, clamp(absorb, 0.0, 1.0));
}

/// @mat_node category="Water" desc="Animated World SDF shoreline contact foam mask [0..1] hugging walls and steps" default(foam_width=0.38) default(noise_scale=4.5) range(foam_width=0.05..2.0)
float mat_water_shore_foam(vec3 world_pos, float time, float foam_width, float noise_scale) {
    if (sdf_info.x <= 0.5) return 0.0;
    float sd = max(sample_world_sdf(world_pos), 0.0);
    float band = 1.0 - smoothstep(0.0, max(foam_width, 0.04), sd);
    float n = mat_fbm2d(world_pos.xz * max(noise_scale, 0.5) + vec2(0.0, -time * 0.6), 3, 211u);
    return clamp(band * smoothstep(0.32, 0.72, n + band * 0.55), 0.0, 1.0);
}

#endif
