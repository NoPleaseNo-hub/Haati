// 2D 3x3 Plane-Distance + Depth Edge-Stopping A-Trous Denoiser for Mini-Lumen.
// Reconstructs view normal once per center pixel and uses fast scalar unprojection per tap
// to prevent vaseline corner smearing while eliminating high-frequency checkerboard noise.
#version 450

layout(location = 0) in vec2 frag_uv;

layout(set = 2, binding = 0) uniform sampler2D u_lumen_in;
layout(set = 2, binding = 1) uniform sampler2D u_depth;

layout(set = 3, binding = 0) uniform LumenDenoiseUBO {
    mat4 u_inv_proj;
    vec4 params;    // x = inv_probe_w, y = inv_probe_h, z = stride_px, w = depth_sigma
    vec4 full_size; // x = full_w, y = full_h, z = 1/full_w, w = 1/full_h
};

layout(location = 0) out vec4 out_color;

#include "screen_common.glsl"

// Fast 2-tap normal reconstruction for A-Trous neighbor taps (falls back to opposite side on depth cliff).
vec3 reconstruct_tap_normal(vec2 tap_px, vec3 P) {
    float dr, db;
    vec3 Pr = view_pos_at_px(tap_px + vec2(1.0, 0.0), dr);
    vec3 dx = Pr - P;
    if (tap_px.x >= full_size.x - 1.5 || abs(Pr.z - P.z) > max(abs(P.z) * 0.025, 0.06)) {
        float dl;
        vec3 Pl = view_pos_at_px(tap_px + vec2(-1.0, 0.0), dl);
        if (tap_px.x >= full_size.x - 1.5 || abs(P.z - Pl.z) < abs(Pr.z - P.z)) {
            dx = P - Pl;
        }
    }
    vec3 Pb = view_pos_at_px(tap_px + vec2(0.0, 1.0), db);
    vec3 dy = Pb - P;
    if (tap_px.y >= full_size.y - 1.5 || abs(Pb.z - P.z) > max(abs(P.z) * 0.025, 0.06)) {
        float dt;
        vec3 Pt = view_pos_at_px(tap_px + vec2(0.0, -1.0), dt);
        if (tap_px.y >= full_size.y - 1.5 || abs(P.z - Pt.z) < abs(Pb.z - P.z)) {
            dy = P - Pt;
        }
    }
    float lx2 = dot(dx, dx);
    float ly2 = dot(dy, dy);
    float p2  = dot(P, P);
    vec3 fallback_n = (p2 > 1e-12) ? (-P * inversesqrt(p2)) : vec3(0.0, 0.0, 1.0);
    if (lx2 <= 1e-28 || ly2 <= 1e-28) return fallback_n;
    vec3 n = cross(dx * inversesqrt(lx2), dy * inversesqrt(ly2));
    float len2 = dot(n, n);
    if (len2 <= 1e-8) return fallback_n;
    n *= inversesqrt(len2);
    if (dot(n, P) > 0.0) n = -n;
    return n;
}

void main() {
    vec4 c_center = texture(u_lumen_in, frag_uv);
    vec2 center_px = clamp(floor(frag_uv * full_size.xy), vec2(0.0), max(full_size.xy - vec2(1.0), vec2(0.0)));
    float d_center;
    vec3 P_center = view_pos_at_px(center_px, d_center);
    if (d_center >= 0.9999) {
        out_color = vec4(0.0, 0.0, 0.0, 1.0);
        return;
    }

    vec3 N_center = reconstruct_view_normal(center_px, P_center);
    float center_key = c_center.a;
    vec2 step_uv = params.xy * max(params.z, 1.0);
    float facing_z = clamp(abs(N_center.z), 0.0, 1.0);
    float depth_sig = max(params.w, 10.0) * mix(0.06, 1.0, facing_z);
    float plane_sigma = max(abs(P_center.z) * 0.032, 0.045);
    float inv_plane_sig2 = 1.0 / (plane_sigma * plane_sigma);

    vec3 center_rgb = max(c_center.rgb, vec3(0.0));
    float center_luma = dot(center_rgb, vec3(0.2126, 0.7152, 0.0722));
    // Stronger spatial smoothing on flat dark walls (center_w 0.70) while keeping crisp detail in lit bounce (1.35).
    float center_w = mix(0.70, 1.35, smoothstep(0.004, 0.055, center_luma));
    vec3 rgb_acc = center_rgb * center_w;
    float w_acc  = center_w;

    for (int oy = -1; oy <= 1; ++oy) {
        for (int ox = -1; ox <= 1; ++ox) {
            if (ox == 0 && oy == 0) continue;
            vec2 suv = clamp(frag_uv + vec2(float(ox), float(oy)) * step_uv, vec2(0.001), vec2(0.999));
            float d_tap = textureLod(u_depth, suv, 0.0).r;
            if (d_tap >= 0.9999) continue;

            vec4 sc = textureLod(u_lumen_in, suv, 0.0);
            vec3 P_tap = view_pos_fast(suv, d_tap);
            vec2 tap_px = clamp(floor(suv * full_size.xy), vec2(0.0), max(full_size.xy - vec2(1.0), vec2(0.0)));
            vec3 N_tap = reconstruct_tap_normal(tap_px, P_tap);

            // Symmetric plane distance + normal dot stops 90-deg corner & floor-to-wall bleed even at stride 4.
            float plane_dist = max(abs(dot(P_tap - P_center, N_center)), abs(dot(P_center - P_tap, N_tap)));
            float w_plane = exp(-(plane_dist * plane_dist) * inv_plane_sig2);

            float nd = max(dot(N_tap, N_center), 0.0);
            float nd2 = nd * nd;
            float w_norm = nd2 * nd2 * nd2 * nd2; // pow(nd, 8)

            float rel_dz = abs(sc.a - center_key) / max(center_key, 0.015);
            float w_z = exp(-rel_dz * rel_dz * depth_sig);

            float w_k = (ox != 0 && oy != 0) ? 0.5 : 0.75;
            float w = w_k * w_plane * w_norm * w_z;
            rgb_acc += max(sc.rgb, vec3(0.0)) * w;
            w_acc   += w;
        }
    }

    vec3 out_rgb = max(rgb_acc / max(w_acc, 1e-4), vec3(0.0));
    out_color = vec4(out_rgb, center_key);
}
