// =============================================================================
// HAATI MATERIAL FUNCTION LIBRARY — SURFACE & UV OPS (`mat_lib/surface_utils.glsl`)
// =============================================================================
// Annotated GLSL functions for UV pan/tile/rotate, sRGB/Linear crisp sampling,
// Fresnel rim, tangent-space parallax, Mikkelsen height-to-normal & blending.

#ifndef HAATI_MAT_LIB_SURFACE_UTILS_GLSL
#define HAATI_MAT_LIB_SURFACE_UTILS_GLSL

/// @mat_node category="UV" desc="Scale, rotate (deg) and offset UV coordinates" default(tiling=1,1) default(offset=0,0) default(rot_deg=0.0) range(rot_deg=-360..360)
vec2 mat_uv_transform(vec2 uv, vec2 tiling, vec2 offset, float rot_deg) {
    float rad = radians(rot_deg);
    float cs = cos(rad);
    float sn = sin(rad);
    vec2 centered = uv - vec2(0.5);
    vec2 rotated = vec2(centered.x * cs - centered.y * sn, centered.x * sn + centered.y * cs) + vec2(0.5);
    return rotated * tiling + offset;
}

/// @mat_node category="UV" desc="Scroll UV coordinates continuously over elapsed time" default(speed=0.2,0.0)
vec2 mat_uv_panner(vec2 uv, vec2 speed, float time) {
    return uv + speed * time;
}

/// @mat_node category="Texture" desc="Sample sRGB color texture with crisp sub-texel filter -> linear RGBA"
vec4 mat_sample_color(sampler2D smp, vec2 uv) {
    vec4 s = sample_tex_crisp(smp, uv);
    return vec4(srgb_to_linear(s.rgb), s.a);
}

/// @mat_node category="Texture" desc="Sample linear data texture (Normal / ORM / Height / Mask) without gamma decode"
vec4 mat_sample_data(sampler2D smp, vec2 uv) {
    return sample_tex_crisp(smp, uv);
}

/// @mat_node category="Surface" desc="Schlick Fresnel rim factor pow(1 - dot(N, V), power)" default(power=3.0) default(base_reflect=0.04) range(power=0.5..12) range(base_reflect=0..1)
float mat_fresnel(vec3 world_normal, vec3 view_dir, float power, float base_reflect) {
    float nl2 = dot(world_normal, world_normal);
    float vl2 = dot(view_dir, view_dir);
    vec3 n = (nl2 > 1e-10) ? (world_normal * inversesqrt(nl2)) : vec3(0.0, 1.0, 0.0);
    vec3 v = (vl2 > 1e-10) ? (view_dir * inversesqrt(vl2)) : n;
    float ndv = clamp(dot(n, v), 0.0, 1.0);
    return clamp(base_reflect + (1.0 - base_reflect) * pow(1.0 - ndv, max(power, 0.05)), 0.0, 1.0);
}

/// @mat_node category="Surface" desc="Tangent-space parallax BumpOffset UV displacement" default(height=0.5) default(ratio=0.04) default(ref_plane=0.5) range(ratio=-0.2..0.2) range(ref_plane=0..1)
vec2 mat_bump_offset(vec2 uv, vec3 world_pos, vec3 world_normal, vec3 view_dir, float height, float ratio, float ref_plane) {
    return parallax_uv_tangent(uv, world_pos, world_normal, view_dir, height, ratio, ref_plane);
}

/// @mat_node category="Surface" desc="Mikkelsen derivative heightfield -> encoded tangent-space normal [0..1]" default(height=0.5) default(strength=1.5) range(strength=0..8)
vec3 mat_bump_normal(vec3 world_normal, vec3 world_pos, vec2 uv, float height, float strength) {
    return height_to_tangent_normal(world_normal, world_pos, uv, height, strength);
}

/// @mat_node category="Surface" desc="Reoriented detail normal blend (RNM) in encoded [0..1] tangent space" default(base_n=0.5,0.5,1) default(detail_n=0.5,0.5,1) default(weight=1.0) range(weight=0..1)
vec3 mat_detail_normal_blend(vec3 base_n, vec3 detail_n, float weight) {
    // Reconstruct BC5 2-channel Z when input blue channel is near zero (matching `pbr_surface.glsl`).
    vec3 b_enc = base_n;
    if (b_enc.z < 0.01) {
        vec2 xy = b_enc.xy * 2.0 - 1.0;
        b_enc.z = sqrt(max(1.0 - dot(xy, xy), 0.0)) * 0.5 + 0.5;
    }
    vec3 d_enc = detail_n;
    if (d_enc.z < 0.01) {
        vec2 xy = d_enc.xy * 2.0 - 1.0;
        d_enc.z = sqrt(max(1.0 - dot(xy, xy), 0.0)) * 0.5 + 0.5;
    }
    vec3 t = b_enc * vec3(2.0, 2.0, 2.0) + vec3(-1.0, -1.0, 0.0);
    vec3 d_raw = mix(vec3(0.5, 0.5, 1.0), d_enc, clamp(weight, 0.0, 1.0));
    vec3 u = d_raw * vec3(-2.0, -2.0, 2.0) + vec3(1.0, 1.0, -1.0);
    // Division-free Reoriented Normal Mapping (`t.z` is already >= 0 in tangent space).
    vec3 r = t * dot(t, u) - u * t.z;
    float rl2 = dot(r, r);
    vec3 n = (rl2 > 1e-10) ? (r * inversesqrt(rl2)) : vec3(0.0, 0.0, 1.0);
    return n * 0.5 + vec3(0.5);
}

/// @mat_node category="Surface" desc="Height-lerp blend between two layers with sharp transition contrast" default(h_a=0.5) default(h_b=0.5) default(contrast=0.15) range(contrast=0.01..1)
vec4 mat_height_blend(vec4 col_a, float h_a, vec4 col_b, float h_b, float contrast) {
    float c = max(contrast, 0.01);
    float ma = max(h_a, h_b) - c;
    float wa = max(h_a - ma, 0.0);
    float wb = max(h_b - ma, 0.0);
    return (col_a * wa + col_b * wb) / max(wa + wb, 1e-5);
}

#endif
