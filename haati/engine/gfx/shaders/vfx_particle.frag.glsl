// Sprite/Spark, Volumetric FBM Smoke, Physical Blackbody+Soot Flame & Non-Glowing Lit Water Droplet shader.
// All modes lit by Haati World SDF Radiance + Sun/Point lights with camera-distance contrast stability.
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

// Smooth 2D value noise for upward-scrolling turbulent flame tongues
float vfx_hash2(vec2 p) {
    p = fract(p * vec2(123.34, 456.21));
    p += dot(p, p + 45.32);
    return fract(p.x * p.y);
}

float vfx_noise2(vec2 p) {
    vec2 i = floor(p);
    vec2 f = fract(p);
    vec2 u = f * f * (3.0 - 2.0 * f);
    float a = vfx_hash2(i);
    float b = vfx_hash2(i + vec2(1.0, 0.0));
    float c = vfx_hash2(i + vec2(0.0, 1.0));
    float d = vfx_hash2(i + vec2(1.0, 1.0));
    return mix(mix(a, b, u.x), mix(c, d, u.x), u.y);
}

float vfx_flame_fbm(vec2 p) {
    float v = 0.0;
    float a = 0.52;
    mat2 rot = mat2(0.80, 0.60, -0.60, 0.80);
    for (int i = 0; i < 4; ++i) {
        v += a * vfx_noise2(p);
        p = rot * p * 2.05 + vec2(1.7, 9.2);
        a *= 0.50;
    }
    return v;
}

// Physical blackbody temperature ramp (t in [0..1]: dark soot -> crimson -> fiery orange -> incandescent core)
vec3 vfx_blackbody(float temp) {
    float t = clamp(temp, 0.0, 1.0);
    vec3 c_soot   = vec3(0.035, 0.030, 0.032);
    vec3 c_red    = vec3(1.15,  0.14,  0.02);
    vec3 c_orange = vec3(2.85,  0.72,  0.07);
    vec3 c_gold   = vec3(4.20,  2.15,  0.42);
    vec3 c_white  = vec3(5.60,  4.80,  3.20);
    if (t < 0.25) return mix(c_soot,   c_red,    t / 0.25);
    if (t < 0.55) return mix(c_red,    c_orange, (t - 0.25) / 0.30);
    if (t < 0.82) return mix(c_orange, c_gold,   (t - 0.55) / 0.27);
    return mix(c_gold, c_white, (t - 0.82) / 0.18);
}

void main() {
    vec2 p = frag_uv * 2.0 - 1.0;
    float r2 = dot(p, p);
    int rmode = int(frag_params.x + 0.5);

    vec3 to_cam_v = cam_pos.xyz - frag_world_pos;
    float tc2 = dot(to_cam_v, to_cam_v);
    float cam_dist = sqrt(max(tc2, 1e-6));
    vec3 view_dir = tc2 > 1e-8 ? (to_cam_v * inversesqrt(tc2)) : vec3(0.0, 0.0, 1.0);

    float life = clamp(frag_params.w, 0.0, 1.0);
    float life_fade = smoothstep(0.0, 0.22, life) * (1.0 - smoothstep(0.70, 1.0, life));

    // =========================================================================
    // MODE 3: DEDICATED PHYSICAL BLACKBODY + SOOT DUAL-BLEND FLAME
    // Premultiplied alpha (`ONE, ONE_MINUS_SRC_ALPHA`):
    //   - Hot luminous core -> low alpha (additive glow) + vivid blackbody HDR
    //   - Cool licking tip / dark soot -> high alpha + dark charcoal smoke in ONE pass!
    // =========================================================================
    if (rmode == VFX_RENDER_FLAME) {
        if (abs(p.x) > 1.0 || abs(p.y) > 1.0) discard;

        float seed = frag_params.z * 37.0;
        float t = vol_params.x;
        // Upward-scrolling domain-warped UV creates sharp curling flame tongues instead of round blobs!
        vec2 fuv = vec2(p.x * 1.45, p.y * 1.15);
        vec2 warp = vec2(
            vfx_flame_fbm(fuv * 1.9 + vec2(seed, -t * 2.4)) - 0.5,
            vfx_flame_fbm(fuv * 2.3 + vec2(seed + 11.3, -t * 3.1)) - 0.5
        );
        // Stronger horizontal curl as flame rises toward the tip (`frag_uv.y`: 0=base, 1=tip)
        float h_frac = clamp(frag_uv.y, 0.0, 1.0);
        vec2 warped_p = p + warp * vec2(0.45 + h_frac * 0.48, 0.25);

        // Tapered teardrop flame envelope: wide rounded base -> narrow licking tip
        float taper = mix(0.88, 0.14, pow(h_frac, 0.85));
        float dx = warped_p.x / max(taper, 0.10);
        float dy = (warped_p.y + 0.12) * 1.08;
        float env = clamp(1.0 - (dx * dx * 0.82 + dy * dy * 0.92), 0.0, 1.0);

        float turb = vfx_flame_fbm(vec2(warped_p.x * 2.8 + seed, warped_p.y * 2.2 - t * 3.6));
        float shape = smoothstep(0.14 + life * 0.22, 0.78, env * (0.55 + turb * 0.85));
        if (shape < 0.015) discard;

        // Soft World SDF clipping against chimney walls/hearth floor
        if (sdf_info.x > 0.5) {
            float sd = vfx_sample_sdf(u_sdf_near, u_sdf_far, sdf_info, sdf_near_origin_step, sdf_far_origin_step, frag_world_pos);
            shape *= smoothstep(-0.06, 0.18, sd);
            if (shape < 0.015) discard;
        }

        // Temperature falls with height, outer edge, and particle age (base core = incandescent, tip/late = soot smoke)
        float heat_norm = clamp(frag_params.y * 0.45, 0.35, 1.4);
        float temp = env * (1.15 - h_frac * 0.82) * (1.0 - life * 0.62) * (0.65 + turb * 0.55) * heat_norm;

        // Distance-aware contrast: preserve crisp tongue silhouette & tame over-bloom when viewed from afar!
        float far_att = mix(1.0, 0.62, smoothstep(10.0, 34.0, cam_dist));
        float fire_emit_mask = smoothstep(0.18, 0.58, temp);
        float soot_mask = (1.0 - fire_emit_mask) * smoothstep(0.12, 0.48, life + h_frac * 0.45);

        vec3 fire_rgb = vfx_blackbody(temp) * frag_color.rgb * far_att;
        // Ambient-lit dark charcoal soot around cool outer tongues & upper flame tips
        vec3 soot_lit = vec3(0.04, 0.036, 0.038) * (0.55 + sun_dir_amb.w * 0.9)
                      + vfx_sample_radiance(u_rad_near, u_rad_far, sdf_info, sdf_near_origin_step, sdf_far_origin_step, frag_world_pos) * 0.08;

        float alpha_fire = shape * fire_emit_mask * (0.24 + 0.18 * (1.0 - temp));
        float alpha_soot = shape * soot_mask * 0.56;
        float out_a = clamp((alpha_fire + alpha_soot) * life_fade * frag_color.a, 0.0, 0.88);
        // Premultiplied dual-blend output: emissive fire adds brightly while soot occludes cleanly,
        // and fades cleanly to zero when `frag_color.a` approaches 0!
        vec3 premul = (fire_rgb * (shape * fire_emit_mask * life_fade * 0.72) + soot_lit * (alpha_soot * life_fade)) * frag_color.a;
        out_color = vec4(premul, out_a);
        out_albedo = vec4(0.0);
        return;
    }

    if (r2 > 1.0) discard;

    // =========================================================================
    // MODE 4: NON-GLOWING PHYSICALLY LIT WATER / LIQUID DROPLET & FOAM SPRAY
    // Zero HDR bloom! Uses spherical normal + Fresnel glint + directional/point lighting.
    // =========================================================================
    if (rmode == VFX_RENDER_DROPLET) {
        float r = sqrt(r2);
        float z = sqrt(max(1.0 - r2, 0.0));
        // Soft water-drop silhouette with organic edge variation
        float edge_n = vfx_noise2(p * 2.4 + vec2(frag_params.z * 19.0, -vol_params.x * 1.8));
        float mask = smoothstep(1.0, 0.35, r + (edge_n - 0.5) * 0.26) * clamp(life_fade + 0.18, 0.0, 1.0);
        if (mask < 0.02) discard;

        if (sdf_info.x > 0.5) {
            float sd = vfx_sample_sdf(u_sdf_near, u_sdf_far, sdf_info, sdf_near_origin_step, sdf_far_origin_step, frag_world_pos);
            mask *= smoothstep(-0.04, 0.12, sd);
            if (mask < 0.02) discard;
        }

        vec3 up_ref = abs(view_dir.y) < 0.99 ? vec3(0.0, 1.0, 0.0) : vec3(1.0, 0.0, 0.0);
        vec3 b_right = normalize(cross(up_ref, view_dir));
        vec3 b_up    = cross(view_dir, b_right);
        vec3 n_w = normalize(b_right * p.x + b_up * p.y + view_dir * z);

        float l2 = dot(sun_dir_amb.xyz, sun_dir_amb.xyz);
        vec3 L = l2 > 1e-8 ? (sun_dir_amb.xyz * inversesqrt(l2)) : vec3(0.3, 0.9, 0.2);
        vec3 hv = L + view_dir;
        float h2 = dot(hv, hv);
        vec3 H = h2 > 1e-8 ? (hv * inversesqrt(h2)) : n_w;
        float ndl = clamp((dot(n_w, L) + 0.35) / 1.35, 0.0, 1.0);
        float spec = pow(clamp(dot(n_w, H), 0.0, 1.0), 42.0);
        float fresnel = 0.04 + 0.96 * pow(1.0 - clamp(dot(n_w, view_dir), 0.0, 1.0), 4.0);

        // Strictly physical diffuse base (< 1.0 linear) so droplets NEVER glow like neon orbs!
        vec3 base_tint = clamp(frag_color.rgb, vec3(0.0), vec3(0.92));
        vec3 sky_refl = vec3(0.42, 0.62, 0.82) * max(sun_dir_amb.w * 1.4, 0.28);
        vec3 lit = base_tint * (sun_col_count.rgb * ndl * 0.55 + vec3(sun_dir_amb.w * 0.45));
        lit += vfx_sample_radiance(u_rad_near, u_rad_far, sdf_info, sdf_near_origin_step, sdf_far_origin_step, frag_world_pos) * 0.32 * base_tint;

        int pcnt = min(int(sun_col_count.w + 0.5), VFX_MAX_FRAG_LIGHTS);
        for (int i = 0; i < pcnt; ++i) {
            vec3 to_l = point_pos_rad[i].xyz - frag_world_pos;
            float dist = length(to_l);
            float rng = max(point_pos_rad[i].w, 0.1);
            if (dist < rng) {
                float att = clamp(1.0 - (dist / rng) * (dist / rng), 0.0, 1.0);
                att *= att;
                vec3 pl_dir = to_l / max(dist, 1e-4);
                float pl_diff = clamp((dot(n_w, pl_dir) + 0.35) / 1.35, 0.0, 1.0);
                vec3 pl_hv = pl_dir + view_dir;
                float pl_h2 = dot(pl_hv, pl_hv);
                vec3 pl_h = pl_h2 > 1e-8 ? (pl_hv * inversesqrt(pl_h2)) : n_w;
                float pl_spec = pow(clamp(dot(n_w, pl_h), 0.0, 1.0), 36.0);
                lit += point_col[i].rgb * att * (base_tint * pl_diff * 0.35 + vec3(pl_spec * 0.42));
            }
        }

        // Crisp sun/sky Fresnel rim + subtle specular glint (clamped below bloom blowout)
        vec3 drop_rgb = mix(lit, sky_refl + vec3(0.75, 0.88, 0.96) * 0.30, fresnel * 0.58)
                      + min(sun_col_count.rgb, vec3(1.4)) * (spec * 0.55);
        drop_rgb = min(drop_rgb, vec3(1.15));

        // Gently attenuate distant droplets so they merge into misty spray instead of clumping
        float far_a = mix(1.0, 0.65, smoothstep(10.0, 32.0, cam_dist));
        float out_a = clamp(frag_color.a * mask * (0.48 + fresnel * 0.38) * far_a, 0.0, 0.85);
        out_color = vec4(drop_rgb * out_a, out_a);
        out_albedo = vec4(0.0);
        return;
    }

    // =========================================================================
    // MODE 0: GLOWING SPARK / ADDITIVE SPRITE
    // =========================================================================
    if (rmode == VFX_RENDER_SPRITE) {
        // Distance-aware intensity scaling prevents overlapping spark carpets from blowing out to solid white!
        float far_att = mix(1.0, 0.52, smoothstep(10.0, 34.0, cam_dist));
        float core = exp(-r2 * 5.8);
        float halo = pow(max(1.0 - r2, 0.0), 2.5) * 0.36;
        float mask = (core + halo) * clamp(life_fade + 0.15, 0.0, 1.0);
        vec3 col = frag_color.rgb * (1.0 + core * (1.05 + frag_params.y * 0.55)) * far_att;
        float a = clamp(frag_color.a * mask, 0.0, 1.0);
        out_color = vec4(col * a, a);
        out_albedo = vec4(0.0);
        return;
    }

    // =========================================================================
    // MODE 1: VOLUMETRIC FBM SMOKE / PLUME
    // =========================================================================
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

    vec3 up_ref = abs(view_dir.y) < 0.99 ? vec3(0.0, 1.0, 0.0) : vec3(1.0, 0.0, 0.0);
    vec3 b_right = normalize(cross(up_ref, view_dir));
    vec3 b_up    = cross(view_dir, b_right);
    float z = sqrt(max(1.0 - r2, 0.0));
    vec3 n_macro = normalize(vec3(p.x, p.y, z));
    vec3 grad = vec3(fbm - 0.5, (vfx_fbm3(noise_p + vec3(0.0, 0.12, 0.0)) - fbm) * 3.0, 0.35);
    vec3 n_local = normalize(n_macro + grad * 0.45);
    vec3 n_vol = normalize(b_right * n_local.x + b_up * n_local.y + view_dir * n_local.z);

    // Directional light wrap diffuse + Henyey-Greenstein forward scattering
    float l2 = dot(sun_dir_amb.xyz, sun_dir_amb.xyz);
    vec3 L = l2 > 1e-8 ? (sun_dir_amb.xyz * inversesqrt(l2)) : vec3(0.0, 1.0, 0.0);
    float ndl_wrap = clamp((dot(n_vol, L) + 0.45) / 1.45, 0.0, 1.0);
    float cos_theta = dot(-view_dir, L);
    float g = clamp(vol_params.w, -0.7, 0.8);
    float hg = (1.0 - g * g) / (4.0 * 3.14159265 * pow(max(1.0 + g * g - 2.0 * g * cos_theta, 0.05), 1.5));
    vec3 lit = sun_col_count.rgb * (ndl_wrap * 0.72 + hg * 0.85) + vec3(sun_dir_amb.w * 0.55);

    lit += vfx_sample_radiance(u_rad_near, u_rad_far, sdf_info, sdf_near_origin_step, sdf_far_origin_step, frag_world_pos) * vol_params.z;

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

    // Internal ember scatter in hot smoke cores (restrained so smoke stays volumetric, not neon orange)
    vec3 smoke_rgb = frag_color.rgb * lit;
    if (frag_params.y > 0.15) {
        float fire_mask = exp(-r2 * 3.4) * fbm * clamp((frag_params.y - 0.15) * 0.65, 0.0, 1.6);
        smoke_rgb += vec3(2.4, 0.68, 0.14) * fire_mask;
    }

    float out_a = clamp(frag_color.a * density, 0.0, 0.94);
    out_color = vec4(smoke_rgb * out_a, out_a);
    out_albedo = vec4(0.0);
}
