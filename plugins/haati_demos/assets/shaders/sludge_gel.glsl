// PORTAL-STYLE COHESIVE GEL / SLUDGE SURFACE EXAMPLE — Glossy viscous animated liquid shader.
//
// Combines 2-octave analytical scrolling ripple normals (`micro_vnoise_grad`), deep subsurface
// color variation, wet Fresnel sheen, and mirror-low roughness for glossy Portal-2-style gels
// on meshes, puddles, or pipes (complements the particle-driven SSFR `.Liquid_Gel` emitter).
//
// How to use:
//   1. Assign `PortalGel.mat` (or set `custom_shader` to this file).
//   2. Tweak MaterialUBO properties:
//        gel_color        RGB = viscous gel hue, W = subsurface sheen (0 -> propulsion blue 0.85)
//        ripple_scale     world-space viscous wave scale (0 -> 3.6)
//        flow_speed       scrolling viscosity speed (0 -> 0.85)
//        ripple_strength  normal-perturbation strength (0 -> 0.24)
//        glossiness       0..1 wet gloss (0 -> 0.96 -> roughness 0.05)
#version 450

layout(location = 0) in vec2 frag_uv;
layout(location = 1) in vec4 frag_color;
layout(location = 2) in vec3 frag_normal;
layout(location = 3) in vec3 frag_world_pos;

layout(set = 2, binding = 0) uniform sampler2D tex;

#include "lighting_common.glsl"
#include "pbr_surface.glsl"

layout(set = 3, binding = 1) uniform MaterialUBO {
    vec4  gel_color;
    float ripple_scale;
    float flow_speed;
    float ripple_strength;
    float glossiness;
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

    vec4 gc = gel_color;
    if (gc == vec4(0.0)) gc = vec4(0.06, 0.54, 0.98, 0.85);
    float r_scale = ripple_scale    <= 0.0 ? 3.6  : clamp(ripple_scale, 0.5, 24.0);
    float f_spd   = flow_speed      == 0.0 ? 0.85 : flow_speed;
    float r_str   = ripple_strength <= 0.0 ? 0.24 : clamp(ripple_strength, 0.0, 1.0);
    float gloss   = glossiness      <= 0.0 ? 0.96 : clamp(glossiness, 0.0, 1.0);

    float t = haati_time() * f_spd;
    // World-space triplanar analytical noise gradient projected onto `geom_n`:
    // zero polar seam, zero origin-distance stretching, and smooth viscous ripples on spheres & walls alike.
    vec3 blend = abs(geom_n);
    blend = pow(max(blend - vec3(0.15), vec3(0.001)), vec3(4.0));
    blend /= (blend.x + blend.y + blend.z);

    vec2 off1 = vec2(0.0, -t * 1.15);
    vec2 off2 = vec2(t * 0.65 + 4.7, -t * 0.85 + 9.2);
    vec3 g1_yz = micro_vnoise_grad(frag_world_pos.yz * r_scale + off1);
    vec3 g1_xz = micro_vnoise_grad(frag_world_pos.xz * r_scale + off1);
    vec3 g1_xy = micro_vnoise_grad(frag_world_pos.xy * r_scale + off1);
    vec3 g2_yz = micro_vnoise_grad(frag_world_pos.yz * (r_scale * 1.95) + off2) * 0.55;
    vec3 g2_xz = micro_vnoise_grad(frag_world_pos.xz * (r_scale * 1.95) + off2) * 0.55;
    vec3 g2_xy = micro_vnoise_grad(frag_world_pos.xy * (r_scale * 1.95) + off2) * 0.55;

    vec3 g_yz = g1_yz + g2_yz;
    vec3 g_xz = g1_xz + g2_xz;
    vec3 g_xy = g1_xy + g2_xy;

    vec3 d_world = vec3(
        g_xz.y * blend.y + g_xy.y * blend.z,
        g_yz.y * blend.x + g_xy.z * blend.z,
        g_yz.z * blend.x + g_xz.z * blend.y
    );
    vec3 surf_grad = d_world - geom_n * dot(d_world, geom_n);
    vec3 n_pert = geom_n - surf_grad * r_str;
    float n_l2 = dot(n_pert, n_pert);
    vec3 n = (n_l2 > 1e-10) ? (n_pert * inversesqrt(n_l2)) : geom_n;

    float ndotv = clamp(dot(n, V), 0.0, 1.0);
    float fresnel = pow(1.0 - ndotv, 3.6);
    float h1 = g1_yz.x * blend.x + g1_xz.x * blend.y + g1_xy.x * blend.z;
    float h2 = (g2_yz.x * blend.x + g2_xz.x * blend.y + g2_xy.x * blend.z) / 0.55;
    float crest = clamp(h1 * 0.65 + h2 * 0.35, 0.0, 1.0);

    vec3 body_lin = srgb_to_linear(base.rgb * gc.rgb);
    vec3 deep_lin = body_lin * 0.52;
    vec3 sss_lin  = mix(deep_lin, body_lin * 1.25, 0.35 + 0.65 * crest);
    // Subtle translucent rim sheen like thick backlit Portal gel
    vec3 rim_sheen = body_lin * (fresnel * clamp(gc.a, 0.0, 2.0) * 0.45);

    PBR_Surface_Input surf;
    surf.albedo_linear       = sss_lin;
    surf.alpha               = base.a;
    surf.world_normal        = n;
    surf.geom_normal         = geom_n;
    surf.world_pos           = frag_world_pos;
    surf.metallic            = 0.06;
    surf.roughness           = mix(0.28, 0.045, gloss);
    surf.ao                  = 1.0;
    surf.emissive_linear     = rim_sheen;
    surf.enable_micro_detail = false;

    eval_pbr_surface(surf, frag_uv, out_color, out_albedo);
}
