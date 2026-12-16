// =============================================================================
// HAATI MATERIAL FUNCTION LIBRARY — PROCEDURAL PATTERNS (`mat_lib/procedural.glsl`)
// =============================================================================
// Thin annotated node entry points over `mat_procedural.glsl` (zero duplicated math).

#ifndef HAATI_MAT_LIB_PROCEDURAL_GLSL
#define HAATI_MAT_LIB_PROCEDURAL_GLSL

#include "mat_procedural.glsl"

/// @mat_node category="Procedural" desc="2D Simplex noise in [0..1]" default(scale=4.0) range(scale=0.1..64)
float mat_simplex_noise(vec2 uv, float scale) {
    return mat_simplex2d(uv * max(scale, 0.01));
}

/// @mat_node category="Procedural" desc="2D Value noise in [0..1] with seed" default(scale=4.0) default(seed=1.0) range(scale=0.1..64)
float mat_value_noise(vec2 uv, float scale, float seed) {
    return mat_vnoise2d(uv * max(scale, 0.01), uint(max(seed, 0.0)));
}

/// @mat_node category="Procedural" desc="Multi-octave Fractal Brownian Motion noise in [0..1]" default(scale=4.0) default(octaves=4) range(scale=0.1..64) range(octaves=1..6)
float mat_fbm_noise(vec2 uv, float scale, int octaves) {
    return mat_fbm2d(uv * max(scale, 0.01), octaves, 1337u);
}

/// @mat_node category="Procedural" desc="2D Voronoi returning vec3(f1_dist, edge_dist, cell_id)" default(scale=5.0) range(scale=0.1..64)
vec3 mat_voronoi(vec2 uv, float scale) {
    return mat_voronoi2d(uv * max(scale, 0.01), 1337u);
}

/// @mat_node category="Procedural" desc="Procedural checkerboard blending col_a and col_b" default(scale=8.0) default(col_a=0.85,0.85,0.85,1) default(col_b=0.15,0.15,0.15,1) range(scale=1..64)
vec4 mat_checker(vec2 uv, float scale, vec4 col_a, vec4 col_b) {
    return mat_proc_pattern(8, uv, scale, col_a, col_b);
}

/// @mat_node category="Procedural" desc="2D horizontal UV gradient ramp" default(col_a=0.1,0.1,0.1,1) default(col_b=1,1,1,1)
vec4 mat_gradient_2d(vec2 uv, vec4 col_a, vec4 col_b) {
    return mat_proc_pattern(7, uv, 1.0, col_a, col_b);
}

/// @mat_node category="Procedural" desc="Procedural masonry brick pattern" default(scale=4.0) default(brick_col=0.55,0.18,0.12,1) default(mortar_col=0.65,0.62,0.58,1) range(scale=0.5..32)
vec4 mat_brick_pattern(vec2 uv, float scale, vec4 brick_col, vec4 mortar_col) {
    return mat_proc_pattern(4, uv, scale, brick_col, mortar_col);
}

/// @mat_node category="Procedural" desc="Procedural Voronoi rock/plaster crack mask" default(scale=5.0) default(base_col=0.75,0.75,0.75,1) default(crack_col=0.08,0.08,0.08,1) range(scale=0.5..32)
vec4 mat_voronoi_cracks(vec2 uv, float scale, vec4 base_col, vec4 crack_col) {
    return mat_proc_pattern(6, uv, scale, base_col, crack_col);
}

/// @mat_node category="Procedural" desc="World-space triplanar sRGB color texture projection -> linear RGBA" default(scale=0.5) default(sharpness=4.0) range(scale=0.05..16) range(sharpness=0.5..16)
vec4 mat_triplanar_color(sampler2D smp, vec3 world_pos, vec3 world_n, float scale, float sharpness) {
    return mat_triplanar_sample_color(smp, world_pos, world_n, scale, sharpness);
}

/// @mat_node category="Procedural" desc="World-space triplanar linear data texture projection (Normal/ORM/Mask)" default(scale=0.5) default(sharpness=4.0) range(scale=0.05..16) range(sharpness=0.5..16)
vec4 mat_triplanar(sampler2D smp, vec3 world_pos, vec3 world_n, float scale, float sharpness) {
    return mat_triplanar_sample(smp, world_pos, world_n, scale, sharpness);
}

#endif
