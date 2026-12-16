// Built-in "water" PBR surface shader (`water.frag.glsl`).
// Combines GPU Gerstner wave mesh normals with dual-scrolling Voronoi/FBM micro-ripples,
// World SDF Beer-Lambert depth absorption & shoreline contact foam, physical Schlick Fresnel
// reflections via Haati's reflection probe atlas & dynamic lights, and translucent grazing alpha.
//
// SDL_GPU SPIR-V convention: set 2 bindings 0..9 user, 10..15 engine globals; set 3 bindings 0..1 UBOs.
#version 450

layout(location = 0) in vec2 frag_uv;
layout(location = 1) in vec4 frag_color; // a = vertex Gerstner crest foam factor
layout(location = 2) in vec3 frag_normal;
layout(location = 3) in vec3 frag_world_pos;

layout(set = 2, binding = 0) uniform sampler2D tex;

#include "lighting_common.glsl"
#include "pbr_surface.glsl"
#include "mat_procedural.glsl"

layout(set = 3, binding = 1) uniform WaterMaterialUBO {
    vec4 u_shallow_col; // rgb = linear shallow turquoise, w = base alpha (clarity)
    vec4 u_deep_col;    // rgb = linear deep basin blue,  w = foam_strength
    vec4 u_wave_params; // x = ripple_scale, y = ripple_speed, z = foam_width, w = roughness
    vec4 u_flow_params; // xy = flow_dir, z = caustic_strength, w = depth_scale
};

layout(location = 0) out vec4 out_color;
layout(location = 1) out vec4 out_albedo;

float eval_water_ripple(vec2 wp, vec2 fdir, float t, float scale) {
    vec2 p1 = wp * scale - fdir * (t * 0.55);
    vec2 p2 = wp * (scale * 1.85) + vec2(fdir.y, -fdir.x) * (t * 0.35) - fdir * (t * 0.25);
    vec3 v1 = mat_voronoi2d(p1, 13u);
    vec3 v2 = mat_voronoi2d(p2, 47u);
    float f = mat_fbm2d(wp * (scale * 0.9) - fdir * (t * 0.4), 3, 91u);
    return (v1.x * 0.45 + v2.x * 0.35 + f * 0.20);
}

void main() {
    // Keep binding 0 referenced uniformly across SPIR-V / MSL backends
    vec4 tex_tint = texture(tex, frag_uv);
    float t = haati_time();

    float fn_l2 = dot(frag_normal, frag_normal);
    vec3 geom_n = (fn_l2 > 1e-10) ? (frag_normal * inversesqrt(fn_l2)) : vec3(0.0, 1.0, 0.0);
    vec3 to_cam = cam_pos.xyz - frag_world_pos;
    float tc2 = dot(to_cam, to_cam);
    vec3 view_dir = (tc2 > 1e-10) ? (to_cam * inversesqrt(tc2)) : vec3(0.0, 1.0, 0.0);
    if (!gl_FrontFacing && dot(geom_n, view_dir) < 0.0) {
        geom_n = -geom_n;
    }

    vec2 fdir = u_flow_params.xy;
    float fl2 = dot(fdir, fdir);
    fdir = (fl2 > 1e-6) ? (fdir * inversesqrt(fl2)) : vec2(0.0, -1.0);

    float r_scale = max(u_wave_params.x, 0.2);
    float r_speed = max(u_wave_params.y, 0.05);
    float rt = t * r_speed;

    // Dual-layer procedural micro-ripple heightfield + analytical finite-difference tangent tilt
    vec2 wp = frag_world_pos.xz;
    float h_c = eval_water_ripple(wp, fdir, rt, r_scale);
    float eps = 0.06;
    float h_x = eval_water_ripple(wp + vec2(eps, 0.0), fdir, rt, r_scale);
    float h_z = eval_water_ripple(wp + vec2(0.0, eps), fdir, rt, r_scale);
    vec3 ripple_tilt = vec3((h_c - h_x) * 1.15, 0.0, (h_c - h_z) * 1.15);

    // Attenuate micro-ripple slope smoothly with camera distance so distant water reads glassy, not noisy
    float cam_dist = sqrt(max(tc2, 1e-6));
    float dist_fade = clamp(1.0 - smoothstep(14.0, 48.0, cam_dist), 0.25, 1.0);
    vec3 n = normalize(geom_n + ripple_tilt * dist_fade);

    // World SDF shoreline & depth estimation (zero extra depth-prepass copy needed!)
    float depth_est = 1.1;
    float shore_foam = 0.0;
    float foam_w = max(u_wave_params.z, 0.05);
    if (sdf_info.x > 0.5) {
        float sd = sample_world_sdf(frag_world_pos);
        depth_est = max(sd, 0.0);
        // Contact foam hugs walls/obstacles/basin steps where SDF approaches 0
        float f_noise = mat_fbm2d(wp * (r_scale * 2.2) - fdir * (rt * 0.9), 3, 211u);
        float shore_band = 1.0 - smoothstep(0.0, foam_w, max(sd, 0.0));
        float ripple_ring = smoothstep(0.32, 0.72, f_noise + shore_band * 0.55);
        shore_foam = shore_band * ripple_ring;
    }

    // Beer-Lambert shallow -> deep absorption + subtle Voronoi caustic shimmer in shallow basins
    float depth_scale = max(u_flow_params.w, 0.2);
    float absorb = 1.0 - exp(-depth_est * depth_scale);
    vec3 water_albedo = mix(u_shallow_col.rgb, u_deep_col.rgb, clamp(absorb, 0.0, 1.0)) * tex_tint.rgb;

    float caust_str = max(u_flow_params.z, 0.0);
    if (caust_str > 0.001) {
        vec3 cv = mat_voronoi2d(wp * (r_scale * 1.65) - fdir * (rt * 0.65), 73u);
        float caustic_line = pow(1.0 - clamp(cv.y * 2.6, 0.0, 1.0), 3.0);
        float shallow_mask = exp(-depth_est * 0.75);
        water_albedo += u_shallow_col.rgb * (caustic_line * caust_str * shallow_mask * 0.55);
    }

    // Combine shoreline foam + Gerstner wave-crest foam
    float foam_str = clamp(u_deep_col.w, 0.0, 2.0);
    float crest_foam = clamp(frag_color.a * 0.85, 0.0, 1.0) * smoothstep(0.45, 0.85, h_c);
    float foam = clamp((shore_foam * 0.92 + crest_foam * 0.55) * foam_str, 0.0, 1.0);

    vec3 final_albedo = mix(water_albedo, vec3(0.84, 0.90, 0.94), foam);
    float base_rough = clamp(u_wave_params.w, 0.04, 0.65);
    float final_rough = mix(base_rough, 0.58, foam);

    // Physical Schlick Fresnel (water IOR 1.333 -> F0 = 0.02): transparent looking down, reflective at grazing angles
    float ndv = clamp(dot(n, view_dir), 0.0, 1.0);
    float fresnel = 0.02 + 0.98 * pow(1.0 - ndv, 5.0);
    float base_alpha = clamp(u_shallow_col.w, 0.20, 0.96);
    float depth_alpha = mix(base_alpha, min(base_alpha + 0.34, 0.96), clamp(absorb, 0.0, 1.0));
    float final_alpha = clamp(max(mix(depth_alpha, 0.95, fresnel * 0.82), foam * 0.92), 0.20, 0.98);

    PBR_Surface_Input surf;
    surf.albedo_linear       = final_albedo;
    surf.alpha               = final_alpha;
    surf.world_normal        = n;
    surf.geom_normal         = geom_n;
    surf.world_pos           = frag_world_pos;
    surf.metallic            = 0.0;
    surf.roughness           = final_rough;
    surf.ao                  = 1.0;
    surf.emissive_linear     = vec3(0.0);
    surf.enable_micro_detail = false;

    eval_pbr_surface(surf, frag_uv, out_color, out_albedo);
    out_color.a = final_alpha;
}
