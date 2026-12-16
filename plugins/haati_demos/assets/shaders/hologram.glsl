// HOLOGRAM SHIELD EXAMPLE — Animated scanline + Fresnel energy shell.
//
// How to use:
//   1. Assign `HologramShield.mat` (or set `custom_shader` to this file).
//   2. Tweak MaterialUBO properties:
//        holo_color        RGB = hologram color, W = HDR emission intensity (0 -> electric cyan 2.6)
//        fresnel_power     silhouette edge sharpness (0 -> 2.4)
//        scanline_density  horizontal scanlines per meter (0 -> 24.0)
//        scroll_speed      vertical scanline speed in m/s (0 -> 1.4)
//        core_fill         interior fill brightness 0..1 (0 -> 0.22)
#version 450

layout(location = 0) in vec2 frag_uv;
layout(location = 1) in vec4 frag_color;
layout(location = 2) in vec3 frag_normal;
layout(location = 3) in vec3 frag_world_pos;

layout(set = 2, binding = 0) uniform sampler2D tex;

#include "lighting_common.glsl"
#include "pbr_surface.glsl"

layout(set = 3, binding = 1) uniform MaterialUBO {
    vec4  holo_color;
    float fresnel_power;
    float scanline_density;
    float scroll_speed;
    float core_fill;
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

    vec4 hc = holo_color;
    if (hc == vec4(0.0)) hc = vec4(0.10, 0.92, 1.0, 2.6);
    float fpow  = fresnel_power    <= 0.0 ? 2.4  : clamp(fresnel_power, 0.5, 10.0);
    float dens  = scanline_density <= 0.0 ? 24.0 : clamp(scanline_density, 2.0, 120.0);
    float speed = scroll_speed     == 0.0 ? 1.4  : scroll_speed;
    float core  = core_fill        <= 0.0 ? 0.22 : clamp(core_fill, 0.0, 1.0);

    float t = haati_time();
    float ndotv = clamp(dot(geom_n, V), 0.0, 1.0);
    float fresnel = pow(1.0 - ndotv, fpow);

    // Crisp horizontal scanlines + slower traveling energy wave band
    float scan = 0.65 + 0.35 * sin((frag_world_pos.y * dens - t * speed * 6.0) * 6.2831853);
    float band = smoothstep(0.70, 1.0, 0.5 + 0.5 * sin(frag_world_pos.y * 3.5 - t * speed * 2.2));
    float flicker = 0.94 + 0.06 * sin(t * 23.0 + frag_world_pos.x * 7.0);

    float holo_mask = clamp(core * scan + fresnel * (1.25 + 0.45 * band) + band * 0.30, 0.0, 2.0);
    vec3 holo_lin = srgb_to_linear(hc.rgb);
    vec3 emissive = holo_lin * (holo_mask * max(hc.a, 0.0) * flicker);

    PBR_Surface_Input surf;
    surf.albedo_linear       = srgb_to_linear(base.rgb) * holo_lin * 0.35;
    surf.alpha               = clamp(base.a * (0.28 + 0.72 * fresnel + 0.20 * band), 0.18, 1.0);
    surf.world_normal        = geom_n;
    surf.geom_normal         = geom_n;
    surf.world_pos           = frag_world_pos;
    surf.metallic            = 0.15;
    surf.roughness           = 0.12;
    surf.ao                  = 1.0;
    surf.emissive_linear     = emissive;
    surf.enable_micro_detail = false;

    eval_pbr_surface(surf, frag_uv, out_color, out_albedo);
}
