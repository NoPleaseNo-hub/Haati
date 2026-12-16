// FRESNEL RIM EXAMPLE — Full PBR surface with customizable Schlick Fresnel energy rim.
//
// How to use:
//   1. Assign `FresnelRim.mat` (or create a Material and set `custom_shader` to this file).
//   2. Tweak the auto-filled MaterialUBO properties in the Inspector or Material Studio:
//        rim_color    RGB = Fresnel edge glow tint, W = intensity (0 falls back to cyan 2.4)
//        rim_power    exponent controlling rim tightness (0 falls back to 3.2; try 1.5..6.0)
//        metallic     base metallic factor (0 falls back to 0.18)
//        roughness    base roughness (0 falls back to 0.24)
//        pulse_speed  breathing speed in rad/s (0 falls back to 1.4; negative disables pulse)
#version 450

layout(location = 0) in vec2 frag_uv;
layout(location = 1) in vec4 frag_color;
layout(location = 2) in vec3 frag_normal;
layout(location = 3) in vec3 frag_world_pos;

layout(set = 2, binding = 0) uniform sampler2D tex;

#include "lighting_common.glsl"
#include "pbr_surface.glsl"

layout(set = 3, binding = 1) uniform MaterialUBO {
    vec4  rim_color;
    float rim_power;
    float metallic;
    float roughness;
    float pulse_speed;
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

    vec4 rc = rim_color;
    if (rc == vec4(0.0)) rc = vec4(0.16, 0.86, 1.0, 2.4);
    float power = rim_power <= 0.0 ? 3.2 : clamp(rim_power, 0.5, 12.0);
    float metal = metallic  <= 0.0 ? 0.18 : clamp(metallic, 0.0, 1.0);
    float rough = roughness <= 0.0 ? 0.24 : clamp(roughness, 0.04, 1.0);
    float pulse = 1.0;
    if (pulse_speed >= 0.0) {
        float spd = pulse_speed == 0.0 ? 1.4 : pulse_speed;
        pulse = 0.84 + 0.16 * sin(haati_time() * spd);
    }

    float ndotv = clamp(dot(geom_n, V), 0.0, 1.0);
    float fresnel = pow(1.0 - ndotv, power);
    vec3 rim_emissive = srgb_to_linear(rc.rgb) * (fresnel * max(rc.a, 0.0) * pulse);

    PBR_Surface_Input surf;
    surf.albedo_linear       = srgb_to_linear(base.rgb);
    surf.alpha               = base.a;
    surf.world_normal        = geom_n;
    surf.geom_normal         = geom_n;
    surf.world_pos           = frag_world_pos;
    surf.metallic            = metal;
    surf.roughness           = rough;
    surf.ao                  = 1.0;
    surf.emissive_linear     = rim_emissive;
    surf.enable_micro_detail = false;

    eval_pbr_surface(surf, frag_uv, out_color, out_albedo);
}
