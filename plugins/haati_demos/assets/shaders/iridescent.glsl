// IRIDESCENT THIN-FILM EXAMPLE — View-angle spectral interference over metallic PBR.
//
// How to use:
//   1. Assign `IridescentShell.mat` (or set `custom_shader` to this file).
//   2. Orbit the camera to see view-dependent violet -> sapphire -> emerald -> gold shifts.
//   3. Tweak MaterialUBO properties:
//        base_tint       RGB = substrate base color, W = iridescence strength 0..1 (0 -> 0.90)
//        film_thickness  optical film thickness factor (0 -> 1.85; try 0.8..3.5)
//        color_shift     spectral phase offset (0 -> 0.35)
//        roughness       surface roughness (0 -> 0.12)
//        metallic        surface metallic (0 -> 0.92)
#version 450

layout(location = 0) in vec2 frag_uv;
layout(location = 1) in vec4 frag_color;
layout(location = 2) in vec3 frag_normal;
layout(location = 3) in vec3 frag_world_pos;

layout(set = 2, binding = 0) uniform sampler2D tex;

#include "lighting_common.glsl"
#include "pbr_surface.glsl"

layout(set = 3, binding = 1) uniform MaterialUBO {
    vec4  base_tint;
    float film_thickness;
    float color_shift;
    float roughness;
    float metallic;
};

layout(location = 0) out vec4 out_color;
layout(location = 1) out vec4 out_albedo;

void main() {
    vec4 base = sample_tex_crisp(tex, frag_uv) * frag_color;

    float fn_l2 = dot(frag_normal, frag_normal);
    vec3 geom_n = (fn_l2 > 1e-10) ? (frag_normal * inversesqrt(fn_l2)) : vec3(0.0, 1.0, 0.0);
    vec3 to_cam = cam_pos.xyz - frag_world_pos;
    float dist_cam = length(to_cam);
    vec3 V = dist_cam > 1e-6 ? (to_cam / dist_cam) : geom_n;
    if (!gl_FrontFacing && dot(geom_n, V) < 0.0) {
        geom_n = -geom_n;
    }

    vec4 bt = base_tint;
    if (bt == vec4(0.0)) bt = vec4(0.16, 0.18, 0.24, 0.90);
    float thick = film_thickness <= 0.0 ? 1.85 : clamp(film_thickness, 0.2, 6.0);
    float shift = color_shift    == 0.0 ? 0.35 : color_shift;
    float rough = roughness      <= 0.0 ? 0.12 : clamp(roughness, 0.04, 1.0);
    float metal = metallic       <= 0.0 ? 0.92 : clamp(metallic, 0.0, 1.0);

    float ndotv = clamp(dot(geom_n, V), 0.0, 1.0);
    // Airy-inspired cosine spectral interference curve across RGB wavelengths
    float opd = thick * (1.0 - 0.55 * ndotv) + shift;
    vec3 spectrum = 0.5 + 0.5 * cos(6.2831853 * (opd + vec3(0.00, 0.33, 0.67)));
    spectrum = mix(vec3(0.15), spectrum, 0.88);

    vec3 sub_lin = srgb_to_linear(base.rgb * bt.rgb);
    vec3 irid_lin = srgb_to_linear(spectrum);
    float irid_w = clamp(bt.a, 0.0, 1.0) * (0.45 + 0.55 * pow(1.0 - ndotv, 1.4));

    PBR_Surface_Input surf;
    surf.albedo_linear       = mix(sub_lin, irid_lin, irid_w);
    surf.alpha               = base.a;
    surf.world_normal        = geom_n;
    surf.geom_normal         = geom_n;
    surf.world_pos           = frag_world_pos;
    surf.metallic            = metal;
    surf.roughness           = rough;
    surf.ao                  = 1.0;
    surf.emissive_linear     = irid_lin * (0.08 * pow(1.0 - ndotv, 2.2));
    surf.enable_micro_detail = false;

    eval_pbr_surface(surf, frag_uv, out_color, out_albedo);
}
