// Half-resolution Horizon-Based GTAO contact & crevice ambient occlusion.
#version 450

layout(location = 0) in vec2 frag_uv;

layout(set = 2, binding = 0) uniform sampler2D u_depth;

layout(set = 3, binding = 0) uniform GtaoUBO {
    mat4 u_inv_proj;
    mat4 u_proj;
    vec4 params;         // x = inv_w, y = inv_h, z = radius_m, w = power
    vec4 full_size;      // x = full_w, y = full_h, z = 1/full_w, w = 1/full_h
    vec4 light_dir_sscs; // xyz = view-space dir TOWARD key light, w = sscs enabled (>0.5)
};

layout(location = 0) out vec4 out_color;
layout(location = 1) out vec4 out_bent_norm;

vec3 view_pos_at_px(vec2 px_i, out float raw_d) {
    vec2 max_px = max(full_size.xy - vec2(1.0), vec2(0.0));
    vec2 clamped = clamp(px_i, vec2(0.0), max_px);
    vec2 tex_uv = (clamped + vec2(0.5)) * full_size.zw;
    raw_d = texture(u_depth, tex_uv).r;
    vec4 clip = vec4(tex_uv.x * 2.0 - 1.0, 1.0 - tex_uv.y * 2.0, raw_d, 1.0);
    vec4 v = u_inv_proj * clip;
    return v.xyz / max(v.w, 1e-6);
}

vec3 view_pos_at(vec2 uv, out float raw_d) {
    return view_pos_at_px(floor(uv * full_size.xy), raw_d);
}

vec3 reconstruct_view_normal(vec2 center_px, vec3 P) {
    float dr, dl, dt, db;
    vec3 Pr = view_pos_at_px(center_px + vec2( 1.0,  0.0), dr);
    vec3 Pl = view_pos_at_px(center_px + vec2(-1.0,  0.0), dl);
    vec3 Pt = view_pos_at_px(center_px + vec2( 0.0, -1.0), dt);
    vec3 Pb = view_pos_at_px(center_px + vec2( 0.0,  1.0), db);

    vec3 ddx = (center_px.x <= 0.5) ? (Pr - P)
             : ((center_px.x >= full_size.x - 1.5) ? (P - Pl)
             : ((abs(Pr.z - P.z) < abs(P.z - Pl.z)) ? (Pr - P) : (P - Pl)));
    vec3 ddy = (center_px.y <= 0.5) ? (P - Pb)
             : ((center_px.y >= full_size.y - 1.5) ? (Pt - P)
             : ((abs(Pt.z - P.z) < abs(P.z - Pb.z)) ? (Pt - P) : (P - Pb)));
    float lx2 = dot(ddx, ddx);
    float ly2 = dot(ddy, ddy);
    float p2  = dot(P, P);
    vec3 fallback_n = (p2 > 1e-12) ? (-P * inversesqrt(p2)) : vec3(0.0, 0.0, 1.0);
    if (lx2 <= 1e-28 || ly2 <= 1e-28) return fallback_n;
    vec3 N = cross(ddx * inversesqrt(lx2), ddy * inversesqrt(ly2));
    float l2 = dot(N, N);
    if (l2 <= 1e-8) return fallback_n;
    N *= inversesqrt(l2);
    if (dot(N, P) > 0.0) N = -N;
    return N;
}

float ign(vec2 px) {
    return fract(52.9829189 * fract(dot(px, vec2(0.06711056, 0.00583715))));
}

void main() {
    vec2 center_px = floor(frag_uv * full_size.xy);
    vec2 center_uv = (center_px + vec2(0.5)) * full_size.zw;
    float raw_d;
    vec3 P = view_pos_at_px(center_px, raw_d);
    if (raw_d >= 0.9999) {
        out_color = vec4(1.0, 1.0, 0.0, 1.0);
        out_bent_norm = vec4(0.0, 0.0, 1.0, 1.0);
        return;
    }

    float radius = clamp(params.z, 0.25, 4.0);
    vec3 N = reconstruct_view_normal(center_px, P);
    float p_l2 = dot(P, P);
    vec3 V = (p_l2 > 1e-12) ? (-P * inversesqrt(p_l2)) : vec3(0.0, 0.0, 1.0);
    float view_dist = max(-P.z, 0.15);

    // FOV-aware screen radius clamped to [3, 48] pixels so wide/narrow FOVs keep consistent seams.
    float proj_scale_y = 0.5 / max(abs(u_inv_proj[1][1]), 1e-4);
    float px_radius = clamp((radius / view_dist) * proj_scale_y * full_size.y, 3.0, 48.0);
    float noise_a = ign(gl_FragCoord.xy) * 3.14159265;
    float jitter_s = ign(gl_FragCoord.xy + vec2(17.0, 31.0));

    // True Jimenez SIGGRAPH 2016 Ground-Truth Ambient Occlusion (GTAO):
    // projects `N` onto each slice plane `(slice_dir, V)` and evaluates the exact closed-form
    // cosine-weighted hemisphere visibility integral + analytic bent normal.
    const float PI = 3.14159265;
    const float HALF_PI = 1.57079633;
    float vis_sum = 0.0;
    float w_sum = 0.0;
    vec3 bent_acc = vec3(0.0);
    for (int d = 0; d < 6; ++d) {
        float ang = noise_a + float(d) * (PI / 6.0);
        vec2 slice_2d = vec2(cos(ang), sin(ang));
        vec2 dir_px = slice_2d * (full_size.zw * px_radius);

        // View-space slice direction (screen +Y goes down while view +Y goes up)
        vec3 slice_dir_vs = vec3(slice_2d.x, -slice_2d.y, 0.0);
        vec3 ortho_dir = slice_dir_vs - V * dot(slice_dir_vs, V);
        float od_len = length(ortho_dir);
        if (od_len <= 1e-5) continue;
        vec3 slice_t = ortho_dir / od_len;
        vec3 slice_n = cross(V, slice_t);

        // Project shading normal `N` onto slice plane `(slice_t, V)`
        vec3 N_proj = N - slice_n * dot(N, slice_n);
        float n_proj_len = length(N_proj);
        if (n_proj_len <= 1e-5) continue;
        vec3 N_proj_n = N_proj / n_proj_len;
        float cos_n = clamp(dot(N_proj_n, V), -1.0, 1.0);
        float n_angle = sign(dot(N_proj_n, slice_t)) * acos(cos_n);

        // Initialize horizon angles at the tangent plane edges `n_angle +/- PI/2`
        float h1 = n_angle - HALF_PI;
        float h2 = n_angle + HALF_PI;
        // Track signed horizon cos wrt V on -slice_t (`sign_i=1`) and +slice_t (`sign_i=0`)
        float c_neg = -1.0;
        float c_pos = -1.0;

        for (int s = 1; s <= 6; ++s) {
            float frac = (float(s) - 0.5 + 0.5 * jitter_s) / 6.0;
            vec2 off = dir_px * (frac * frac);

            for (int sign_i = 0; sign_i < 2; ++sign_i) {
                vec2 suv = center_uv + (sign_i == 0 ? off : -off);
                if (suv.x <= 0.0005 || suv.x >= 0.9995 || suv.y <= 0.0005 || suv.y >= 0.9995) continue;
                float sd;
                vec3 S = view_pos_at(suv, sd);
                if (sd >= 0.9999) continue;
                vec3 diff = S - P;
                float dist2 = dot(diff, diff);
                if (dist2 < 0.0016 || dist2 > radius * radius * 2.25) continue;
                float dist = sqrt(dist2);
                vec3 step_dir = diff / dist;
                float falloff = clamp(1.0 - dist / (radius * 1.5), 0.0, 1.0);
                // Smoothly blend distant occluder cosine toward -1 (horizon unoccluded)
                float h_cos = mix(-1.0, clamp(dot(step_dir, V), -1.0, 1.0), falloff * falloff);
                if (sign_i == 0) {
                    c_pos = max(c_pos, h_cos);
                } else {
                    c_neg = max(c_neg, h_cos);
                }
            }
        }

        // Convert max cosines to horizon angles clamped strictly to visible hemisphere `[n_angle - PI/2, n_angle + PI/2]`
        // (never clamp `h1` down to `n_angle`, which erases valid occluders when `n_angle < 0`).
        float theta_neg = (c_neg > -0.999) ? -acos(clamp(c_neg, -1.0, 1.0)) : (n_angle - HALF_PI);
        float theta_pos = (c_pos > -0.999) ?  acos(clamp(c_pos, -1.0, 1.0)) : (n_angle + HALF_PI);
        h1 = clamp(theta_neg, n_angle - HALF_PI, n_angle + HALF_PI);
        h2 = clamp(theta_pos, n_angle - HALF_PI, n_angle + HALF_PI);
        if (h1 > h2) {
            float mid_h = 0.5 * (h1 + h2);
            h1 = mid_h;
            h2 = mid_h;
        }

        float sin_n = sin(n_angle);
        float vis1 = 0.25 * (-cos(2.0 * h1 - n_angle) + cos_n + 2.0 * h1 * sin_n);
        float vis2 = 0.25 * (-cos(2.0 * h2 - n_angle) + cos_n + 2.0 * h2 * sin_n);
        float slice_vis = max(vis1 + vis2, 0.0);
        // Jimenez 2016: `n_proj_len` is the Jacobian factor inside the azimuthal integral (avg 2/PI on grazing planes),
        // so the Monte Carlo average divides by `valid_slices`, NOT by `sum(n_proj_len)`.
        vis_sum += n_proj_len * slice_vis;
        w_sum += 1.0;

        // Analytic bent normal bisects the unoccluded cone `[h1, h2]` inside the slice plane
        float b_ang = 0.5 * (h1 + h2);
        vec3 slice_bent = V * cos(b_ang) + slice_t * sin(b_ang);
        bent_acc += slice_bent * (n_proj_len * max(min(slice_vis, 1.0), 0.08));
    }

    // Store linear visibility here so `gtao_blur` filters linear AO; `ao_power` is applied once in `composite_tonemap`.
    float ao = clamp((w_sum > 0.5) ? (vis_sum / w_sum) : 1.0, 0.08, 1.0);
    float bl2 = dot(bent_acc, bent_acc);
    vec3 bent_n = (bl2 > 1e-6) ? (bent_acc * inversesqrt(bl2)) : N;
    if (dot(bent_n, N) < 0.05) {
        vec3 m = mix(N, bent_n, 0.5);
        float ml2 = dot(m, m);
        bent_n = (ml2 > 1e-6) ? (m * inversesqrt(ml2)) : N;
    }

    // 8-Step Screen-Space Contact Shadow (SSCS) toward primary directional light for tight seams.
    float contact_shadow = 1.0;
    if (light_dir_sscs.w > 0.5) {
        float l_l2 = dot(light_dir_sscs.xyz, light_dir_sscs.xyz);
        vec3 L_vs = (l_l2 > 1e-10) ? (light_dir_sscs.xyz * inversesqrt(l_l2)) : vec3(0.0, 1.0, 0.0);
        if (dot(N, L_vs) > 0.02) {
            float max_trace = clamp(0.45 + view_dist * 0.015, 0.35, 0.85);
            vec3 ray_start = P + N * 0.012;
            float occ_cs = 0.0;
            for (int i = 1; i <= 8; ++i) {
                float t = ((float(i) - 0.5 + 0.5 * jitter_s) / 8.0) * max_trace;
                vec3 ray_p = ray_start + L_vs * t;
                vec4 clip = u_proj * vec4(ray_p, 1.0);
                if (clip.w <= 1e-5) continue;
                vec2 suv = vec2((clip.x / clip.w) * 0.5 + 0.5, 0.5 - (clip.y / clip.w) * 0.5);
                if (suv.x <= 0.0005 || suv.x >= 0.9995 || suv.y <= 0.0005 || suv.y >= 0.9995) break;
                float sd;
                vec3 surf_p = view_pos_at(suv, sd);
                if (sd >= 0.9999) continue;
                // View space faces -Z: a surface closer to camera has larger z (less negative -z).
                float depth_delta = surf_p.z - ray_p.z;
                float thickness = max(0.18 + view_dist * 0.01, 0.18);
                float min_delta = max(0.014, view_dist * 0.0022);
                if (depth_delta > min_delta && depth_delta < thickness) {
                    float fade = clamp(1.0 - t / max_trace, 0.0, 1.0);
                    occ_cs = max(occ_cs, fade);
                }
            }
            contact_shadow = clamp(1.0 - occ_cs * 0.80, 0.20, 1.0);
        }
    }

    float depth_key = clamp(view_dist / 100.0, 0.0, 1.0);
    out_color = vec4(ao, depth_key, contact_shadow, 1.0);
    out_bent_norm = vec4(bent_n, ao);
}
