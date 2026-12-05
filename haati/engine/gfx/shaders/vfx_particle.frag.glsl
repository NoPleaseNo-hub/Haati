// Sprite/Spark & Volumetric FBM Smoke fragment shader lit by Haati World SDF Radiance + Sun/Point lights.
#version 450
#include "vfx_common.glsl"

layout(location = 0) in vec2 frag_uv;
layout(location = 1) in vec4 frag_color;
layout(location = 2) in vec3 frag_world_pos;
layout(location = 3) in vec4 frag_params; // x = render_mode, y = heat, z = seed, w = life_frac

layout(set = 2, binding = 0) uniform sampler3D u_sdf_near;
layout(set = 2, binding = 1) uniform sampler3D u_sdf_far;
layout(set = 2, binding = 2) uniform sampler3D u_rad_near;
layout(set = 2, binding = 3) uniform sampler3D u_rad_far;

#define VFX_MAX_FRAG_LIGHTS 8
layout(std140, set = 3, binding = 0) uniform VfxFragUBO {
    vec4 cam_pos;
    vec4 sun_dir_amb;           // xyz = normalized vector TO directional sun/light, w = ambient
    vec4 sun_col_count;         // rgb = sun HDR color * intensity, w = active point light count
    vec4 sdf_info;              // x = enabled (>0.5), y = dfao, z = near_inv_extent, w = far_inv_extent
    vec4 sdf_near_origin_step;
    vec4 sdf_far_origin_step;
    vec4 vol_params;            // x = time_sec, y = smoke_density, z = rad_boost, w = forward_scatter_g
    vec4 point_pos_rad[VFX_MAX_FRAG_LIGHTS]; // xyz = world pos, w = range
    vec4 point_col[VFX_MAX_FRAG_LIGHTS];     // rgb = color * intensity
};

layout(location = 0) out vec4 out_color;
layout(location = 1) out vec4 out_albedo;

float vfx_fbm3(vec3 p) {
    float n = 0.0;
    n += 0.50 * (0.5 + 0.5 * sin(p.x * 3.1 + sin(p.y * 2.7 + p.z * 2.3)));
    n += 0.30 * (0.5 + 0.5 * sin(p.y * 5.9 + cos(p.z * 5.3 - p.x * 4.7)));
    n += 0.20 * (0.5 + 0.5 * sin(p.z * 11.3 + sin(p.x * 10.7 + p.y * 9.9)));
    return n;
}

void main() {
    vec2 p = frag_uv * 2.0 - 1.0;
    float r2 = dot(p, p);
    if (r2 > 1.0) discard;

    float life_fade = sin(clamp(frag_params.w, 0.0, 1.0) * 3.14159265);
    life_fade = smoothstep(0.0, 0.25, frag_params.w) * (1.0 - smoothstep(0.70, 1.0, frag_params.w));

    if (frag_params.x < 0.5) {
        // Crisp glowing spark / additive sprite core with hot blackbody center
        float core = exp(-r2 * 5.2);
        float halo = pow(max(1.0 - r2, 0.0), 2.2) * 0.45;
        float mask = (core + halo) * clamp(life_fade + 0.15, 0.0, 1.0);
        vec3 col = frag_color.rgb * (1.0 + core * (1.4 + frag_params.y * 0.9));
        float a = clamp(frag_color.a * mask, 0.0, 1.0);
        out_color = vec4(col * a, a);
        out_albedo = vec4(0.0);
        return;
    }

    // Volumetric Smoke / Plume mode: 3D animated FBM + World SDF Radiance + Henyey-Greenstein scattering
    float r = sqrt(r2);
    float base_disk = pow(1.0 - r2, 1.45);
    vec3 noise_p = frag_world_pos * 1.45 + vec3(frag_params.z * 17.3, -vol_params.x * 0.55, frag_params.z * 9.1);
    float fbm = vfx_fbm3(noise_p);
    float edge_erode = smoothstep(0.18 + r * 0.52, 0.92, fbm);
    float density = base_disk * edge_erode * clamp(life_fade + 0.12, 0.0, 1.0) * vol_params.y;
    if (density < 0.01) discard;

    // Soft-edge fade against 3D World SDF walls/floors so smoke billboards never slice harshly into CSGs
    if (sdf_info.x > 0.5) {
        float sd = vfx_sample_sdf(u_sdf_near, u_sdf_far, sdf_info, sdf_near_origin_step, sdf_far_origin_step, frag_world_pos);
        density *= smoothstep(-0.08, 0.24, sd);
        if (density < 0.01) discard;
    }

    // Volumetric spherical normal + FBM micro-relief normal
    vec3 view_dir = normalize(cam_pos.xyz - frag_world_pos);
    float z = sqrt(max(1.0 - r2, 0.0));
    vec3 n_macro = normalize(vec3(p.x, p.y, z));
    vec3 grad = vec3(fbm - 0.5, (vfx_fbm3(noise_p + vec3(0.0, 0.12, 0.0)) - fbm) * 3.0, 0.35);
    vec3 n_vol = normalize(n_macro + grad * 0.45);

    // Directional light wrap diffuse + Henyey-Greenstein forward scattering
    vec3 L = normalize(sun_dir_amb.xyz);
    float ndl_wrap = clamp((dot(n_vol, L) + 0.45) / 1.45, 0.0, 1.0);
    float cos_theta = dot(-view_dir, L);
    float g = clamp(vol_params.w, -0.7, 0.8);
    float hg = (1.0 - g * g) / (4.0 * 3.14159265 * pow(max(1.0 + g * g - 2.0 * g * cos_theta, 0.05), 1.5));
    vec3 lit = sun_col_count.rgb * (ndl_wrap * 0.72 + hg * 0.85) + vec3(sun_dir_amb.w * 0.55);

    // Sample World Radiance volume (3D diffuse bounce light inside rooms!)
    lit += vfx_sample_radiance(u_rad_near, u_rad_far, sdf_info, sdf_near_origin_step, sdf_far_origin_step, frag_world_pos) * vol_params.z;

    // Up to 8 local dynamic point lights illuminating the volumetric plume from inside
    int pcnt = min(int(sun_col_count.w + 0.5), VFX_MAX_FRAG_LIGHTS);
    for (int i = 0; i < pcnt; ++i) {
        vec3 to_l = point_pos_rad[i].xyz - frag_world_pos;
        float dist = length(to_l);
        float rng = max(point_pos_rad[i].w, 0.1);
        if (dist < rng) {
            float att = clamp(1.0 - (dist / rng) * (dist / rng), 0.0, 1.0);
            att *= att;
            float wdiff = clamp((dot(n_vol, to_l / max(dist, 1e-4)) + 0.55) / 1.55, 0.0, 1.0);
            lit += point_col[i].rgb * (att * (0.45 + 0.75 * wdiff));
        }
    }

    // Internal fire heat glow in dense smoke cores
    vec3 smoke_rgb = frag_color.rgb * lit;
    if (frag_params.y > 0.05) {
        float fire_mask = exp(-r2 * 3.0) * fbm * clamp(frag_params.y, 0.0, 3.0);
        smoke_rgb += vec3(3.2, 1.05, 0.22) * fire_mask;
    }

    float out_a = clamp(frag_color.a * density, 0.0, 0.96);
    out_color = vec4(smoke_rgb * out_a, out_a);
    out_albedo = vec4(0.0);
}
