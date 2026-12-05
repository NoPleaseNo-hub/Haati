// Single-pass HDR composite: merges linear scene HDR + bloom mip0, applies
// exposure and Narkowicz ACES fitted curve, then encodes linear -> sRGB.
// SDL_GPU SPIR-V convention: fragment samplers set=2, fragment UBO set=3.
#version 450

layout(location = 0) in vec2 frag_uv;

layout(set = 2, binding = 0) uniform sampler2D u_hdr;
layout(set = 2, binding = 1) uniform sampler2D u_bloom;
layout(set = 2, binding = 2) uniform sampler2D u_ao;
layout(set = 2, binding = 3) uniform sampler2D u_depth;
layout(set = 2, binding = 4) uniform sampler2D u_ssgi;
layout(set = 2, binding = 5) uniform sampler2D u_albedo;

layout(set = 3, binding = 0) uniform CompositeUBO {
    mat4 u_inv_proj;
    mat4 u_proj;
    vec4 params;          // x = exposure, y = bloom_intensity, z = tonemap_enabled (>0.5), w = bloom_enabled (>0.5)
    vec4 ao_params;       // x = ao_enabled (>0.5), y = ao_intensity, z = ao_power, w = sscs_enabled (>0.5)
    vec4 depth_params;    // x = 1/ao_w, y = 1/ao_h, z = ao_w, w = ao_h
    vec4 ssgi_params;     // x = gi_enabled (>0.5), y = gi_intensity, z = ssr_enabled (>0.5), w = unused
    vec4 gi_depth_params; // x = 1/gi_w, y = 1/gi_h, z = gi_w, w = gi_h
    vec4 sharp_params;    // x = 1/full_w, y = 1/full_h, z = sharpen_strength, w = tonemap_mode (0=CrispVulkan, 1=ACES, 2=Neutral)
};

layout(location = 0) out vec4 out_color;

float view_z_fast_comp(float raw_d) {
    float w_den = u_inv_proj[2][3] * raw_d + u_inv_proj[3][3];
    float inv_w = 1.0 / (abs(w_den) > 1e-6 ? w_den : 1e-6);
    return (u_inv_proj[2][2] * raw_d + u_inv_proj[3][2]) * inv_w;
}

vec3 view_pos_fast_comp(vec2 tex_uv, float raw_d) {
    vec2 ndc_xy = vec2(tex_uv.x * 2.0 - 1.0, 1.0 - tex_uv.y * 2.0);
    float w_den = u_inv_proj[2][3] * raw_d + u_inv_proj[3][3];
    float inv_w = 1.0 / (abs(w_den) > 1e-6 ? w_den : 1e-6);
    float vx = (u_inv_proj[0][0] * ndc_xy.x + u_inv_proj[2][0] * raw_d + u_inv_proj[3][0]) * inv_w;
    float vy = (u_inv_proj[1][1] * ndc_xy.y + u_inv_proj[2][1] * raw_d + u_inv_proj[3][1]) * inv_w;
    float vz = (u_inv_proj[2][2] * raw_d + u_inv_proj[3][2]) * inv_w;
    return vec3(vx, vy, vz);
}

vec3 view_pos_at_px_comp(vec2 px_i, out float raw_d) {
    vec2 full_dim = vec2(1.0) / max(sharp_params.xy, vec2(1e-5));
    vec2 clamped = clamp(px_i, vec2(0.0), max(full_dim - vec2(1.0), vec2(0.0)));
    vec2 tex_uv = (clamped + vec2(0.5)) * sharp_params.xy;
    raw_d = texture(u_depth, tex_uv).r;
    return view_pos_fast_comp(tex_uv, raw_d);
}

vec3 reconstruct_view_normal_comp(vec2 center_px, vec3 P, out bool silhouette_edge) {
    vec2 full_dim = vec2(1.0) / max(sharp_params.xy, vec2(1e-5));
    float dr, dl, dt, db;
    vec3 Pr = view_pos_at_px_comp(center_px + vec2( 1.0,  0.0), dr);
    vec3 Pl = view_pos_at_px_comp(center_px + vec2(-1.0,  0.0), dl);
    vec3 Pt = view_pos_at_px_comp(center_px + vec2( 0.0, -1.0), dt);
    vec3 Pb = view_pos_at_px_comp(center_px + vec2( 0.0,  1.0), db);

    float dz_x = (center_px.x <= 0.5) ? abs(Pr.z - P.z)
               : ((center_px.x >= full_dim.x - 1.5) ? abs(P.z - Pl.z)
               : min(abs(Pr.z - P.z), abs(P.z - Pl.z)));
    float dz_y = (center_px.y <= 0.5) ? abs(Pb.z - P.z)
               : ((center_px.y >= full_dim.y - 1.5) ? abs(P.z - Pt.z)
               : min(abs(Pb.z - P.z), abs(P.z - Pt.z)));
    float sil_thresh = max(0.08, abs(P.z) * 0.025);
    silhouette_edge = (dz_x > sil_thresh || dz_y > sil_thresh);

    vec3 dx = (center_px.x <= 0.5) ? (Pr - P)
            : ((center_px.x >= full_dim.x - 1.5) ? (P - Pl)
            : ((abs(Pr.z - P.z) < abs(P.z - Pl.z)) ? (Pr - P) : (P - Pl)));
    vec3 dy = (center_px.y <= 0.5) ? (Pb - P)
            : ((center_px.y >= full_dim.y - 1.5) ? (P - Pt)
            : ((abs(Pb.z - P.z) < abs(P.z - Pt.z)) ? (Pb - P) : (P - Pt)));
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

// 18-step exponential view-space Screen-Space Reflection raymarch + 4-step binary search refinement.
// Seamlessly falls back (returns 0.0) to ReflectionProbe / Analytic Sky when off-screen or occluded.
float trace_ssr_comp(vec3 P_full, vec3 N_full, vec3 V_inc, float rough, out vec3 out_rad) {
    out_rad = vec3(0.0);
    vec3 R_vs = reflect(V_inc, N_full);
    float cam_back_fade = 1.0 - smoothstep(0.20, 0.65, R_vs.z);
    if (cam_back_fade <= 0.01) return 0.0;

    float ign = fract(52.9829189 * fract(dot(gl_FragCoord.xy, vec2(0.06711056, 0.00583715))));
    vec3 ro = P_full + N_full * max(0.016, abs(P_full.z) * 0.0022);
    float step_len = 0.052;
    float jitter_mul = mix(0.92 + 0.16 * ign, 0.78 + 0.44 * ign, smoothstep(0.08, 0.42, rough));
    float t = step_len * jitter_mul;
    float t_prev = 0.0;
    float prev_dz = -1.0;
    int behind_steps = 0;
    vec2 full_dim = vec2(1.0) / max(sharp_params.xy, vec2(1e-5));

    for (int i = 0; i < 18; ++i) {
        vec3 ray_p = ro + R_vs * t;
        if (ray_p.z >= -0.06) break;
        vec4 clip = u_proj * vec4(ray_p, 1.0);
        if (clip.w <= 1e-5) break;
        vec2 suv = vec2((clip.x / clip.w) * 0.5 + 0.5, 0.5 - (clip.y / clip.w) * 0.5);
        if (suv.x <= 0.003 || suv.x >= 0.997 || suv.y <= 0.003 || suv.y >= 0.997) break;

        float sd = texture(u_depth, suv).r;
        if (sd < 0.9999) {
            float surf_z = view_z_fast_comp(sd);
            float dz = surf_z - ray_p.z;
            float max_thick = max(0.20, step_len * 1.65 + abs(ray_p.z) * 0.014);
            bool in_thick = (dz > 0.003 && dz < max_thick);
            // Catch steep/fast steps that crossed straight through a solid wall divider (`prev_dz <= 0.02 -> dz > 0`).
            bool crossed_wall = (dz > 0.003 && prev_dz <= 0.02);
            if (in_thick || crossed_wall) {
                float lo_t = t_prev;
                float hi_t = t;
                for (int b = 0; b < 4; ++b) {
                    float mid_t = 0.5 * (lo_t + hi_t);
                    vec3 mp = ro + R_vs * mid_t;
                    vec4 mc = u_proj * vec4(mp, 1.0);
                    float inv_mw = 1.0 / max(mc.w, 1e-5);
                    vec2 muv = vec2((mc.x * inv_mw) * 0.5 + 0.5, 0.5 - (mc.y * inv_mw) * 0.5);
                    float msd = texture(u_depth, muv).r;
                    float mdz = (msd < 0.9999) ? (view_z_fast_comp(msd) - mp.z) : -1.0;
                    if (mdz > 0.0) {
                        hi_t = mid_t;
                        suv = muv;
                        sd = msd;
                        dz = mdz;
                    } else {
                        lo_t = mid_t;
                    }
                }
                if (sd < 0.9999 && dz >= -0.025 && dz < max_thick * 0.85) {
                    // Reject backface hits (ray penetrating a wall divider from behind to X-ray the next room).
                    vec2 hit_px = floor(suv * full_dim);
                    vec3 P_hit = view_pos_fast_comp(suv, sd);
                    bool hit_sil = false;
                    vec3 N_hit = reconstruct_view_normal_comp(hit_px, P_hit, hit_sil);
                    if (dot(N_hit, R_vs) > 0.28) {
                        break;
                    }

                    float edge_x = smoothstep(0.01, 0.14, min(suv.x, 1.0 - suv.x));
                    float edge_y = smoothstep(0.02, 0.34, min(suv.y, 1.0 - suv.y));
                    float edge_fade = edge_x * edge_y;
                    float dist_fade = 1.0 - smoothstep(12.5, 19.5, hi_t);
                    float gloss_fade = 1.0 - smoothstep(0.05, 0.35, rough);
                    gloss_fade *= gloss_fade;

                    vec3 hit_col = max(texture(u_hdr, suv).rgb, vec3(0.0));
                    if (rough > 0.13) {
                        vec2 blur_r = sharp_params.xy * ((rough - 0.11) * 7.5);
                        vec3 c_n = max(texture(u_hdr, clamp(suv + vec2( 0.0, -blur_r.y), vec2(0.002), vec2(0.998))).rgb, vec3(0.0));
                        vec3 c_s = max(texture(u_hdr, clamp(suv + vec2( 0.0,  blur_r.y), vec2(0.002), vec2(0.998))).rgb, vec3(0.0));
                        vec3 c_w = max(texture(u_hdr, clamp(suv + vec2(-blur_r.x,  0.0), vec2(0.002), vec2(0.998))).rgb, vec3(0.0));
                        vec3 c_e = max(texture(u_hdr, clamp(suv + vec2( blur_r.x,  0.0), vec2(0.002), vec2(0.998))).rgb, vec3(0.0));
                        hit_col = hit_col * 0.36 + (c_n + c_s + c_w + c_e) * 0.16;
                    }
                    out_rad = min(hit_col, vec3(6.5));
                    return clamp(edge_fade * dist_fade * gloss_fade * cam_back_fade, 0.0, 1.0);
                }
                // Crossed behind a wall blocker without converging onto its front face: stop so SSR never X-rays behind walls!
                break;
            }
            if (dz >= max_thick) {
                behind_steps += 1;
                if (behind_steps >= 2) break;
            } else {
                behind_steps = 0;
            }
            prev_dz = dz;
        } else {
            prev_dz = -1.0;
            behind_steps = 0;
        }
        t_prev = t;
        step_len *= 1.19;
        t += step_len;
    }
    return 0.0;
}

vec3 aces_fitted(vec3 x) {
    const float a = 2.51;
    const float b = 0.03;
    const float c = 2.43;
    const float d = 0.59;
    const float e = 0.14;
    return clamp((x * (a * x + b)) / (x * (c * x + d) + e), 0.0, 1.0);
}

// UT3/UT2004-inspired crisp curve: deep blacks, vibrant primary hues without ACES pastel washout.
vec3 tonemap_crisp_vulkan(vec3 x) {
    vec3 c = max(x, vec3(0.0));
    float luma = max(dot(c, vec3(0.2126, 0.7152, 0.0722)), 1e-5);
    float toe = luma / (luma + 0.015);
    c *= mix(toe, 1.0, smoothstep(0.0, 0.18, luma));
    float shoulder_l = luma / (1.0 + luma * 0.65);
    vec3 lum_mapped = c * (shoulder_l / luma);
    vec3 soft_chan = c / (vec3(1.0) + c * 0.55);
    return clamp(mix(lum_mapped, soft_chan, 0.35), 0.0, 1.0);
}

void main() {
    vec4 hdr = texture(u_hdr, frag_uv);
    vec3 col = max(hdr.rgb, vec3(0.0));
    if (sharp_params.z > 0.005) {
        vec2 ts = sharp_params.xy;
        vec3 nb_n = max(texture(u_hdr, frag_uv + vec2( 0.0, -ts.y)).rgb, vec3(0.0));
        vec3 nb_s = max(texture(u_hdr, frag_uv + vec2( 0.0,  ts.y)).rgb, vec3(0.0));
        vec3 nb_w = max(texture(u_hdr, frag_uv + vec2(-ts.x,  0.0)).rgb, vec3(0.0));
        vec3 nb_e = max(texture(u_hdr, frag_uv + vec2( ts.x,  0.0)).rgb, vec3(0.0));
        vec3 mn = min(col, min(min(nb_n, nb_s), min(nb_w, nb_e)));
        vec3 mx = max(col, max(max(nb_n, nb_s), max(nb_w, nb_e)));
        float l_c = dot(col,  vec3(0.2126, 0.7152, 0.0722));
        float l_n = dot(nb_n, vec3(0.2126, 0.7152, 0.0722));
        float l_s = dot(nb_s, vec3(0.2126, 0.7152, 0.0722));
        float l_w = dot(nb_w, vec3(0.2126, 0.7152, 0.0722));
        float l_e = dot(nb_e, vec3(0.2126, 0.7152, 0.0722));
        float l_min = min(l_c, min(min(l_n, l_s), min(l_w, l_e)));
        float l_max = max(l_c, max(max(l_n, l_s), max(l_w, l_e)));
        float nz = 0.25 * (l_n + l_s + l_w + l_e) - l_c;
        float adaptive = clamp(1.0 - abs(nz) / max(l_max - l_min, 0.08), 0.25, 1.0);
        float peak_l = max(col.r, max(col.g, col.b));
        float hdr_damp = 1.0 / (1.0 + max(peak_l - 1.0, 0.0) * 1.5);
        float dark_sharp_gate = smoothstep(0.008, 0.055, l_c);
        float k = clamp(-0.16 * clamp(sharp_params.z, 0.0, 1.0) * adaptive * hdr_damp * dark_sharp_gate, -0.1875, 0.0);
        vec3 sharpened = (col + (nb_n + nb_s + nb_w + nb_e) * k) / max(1.0 + 4.0 * k, 1e-4);
        col = clamp(sharpened, mn, mx);
    }
    bool need_ao   = ao_params.x > 0.5 && ao_params.y > 1e-4;
    bool need_ssgi = ssgi_params.x > 0.5 && ssgi_params.y > 1e-4;
    bool need_ssr  = ssgi_params.z > 0.5;
    if (need_ao || need_ssgi || need_ssr) {
        float full_d = texture(u_depth, frag_uv).r;
        if (full_d < 0.9999) {
            vec4 alb_rough = texture(u_albedo, frag_uv);
            float packed_mr = alb_rough.a;
            float metal_flag = (packed_mr >= 0.015 && packed_mr < 0.495) ? 1.0 : 0.0;
            float rough = (metal_flag > 0.5)
                ? clamp((packed_mr - 0.02) / 0.46, 0.04, 1.0)
                : ((packed_mr >= 0.495) ? clamp((packed_mr - 0.50) / 0.48, 0.04, 1.0) : 1.0);
            bool pixel_ssr = need_ssr && (rough < 0.35);

            if (need_ao || need_ssgi || pixel_ssr) {
                vec3 P_full = view_pos_fast_comp(frag_uv, full_d);
                vec2 full_px = floor(frag_uv / max(sharp_params.xy, vec2(1e-5)));
                bool sil_edge = false;
                vec3 N_full = reconstruct_view_normal_comp(full_px, P_full, sil_edge);
                float full_key = clamp(max(-P_full.z, 0.15) / 100.0, 0.0, 1.0);
                float up_depth_sig = mix(3.2, 40.0, clamp(abs(N_full.z), 0.0, 1.0));
                float plane_sig = max(abs(P_full.z) * 0.032, 0.04);
                float inv_plane_sig2 = 1.0 / (plane_sig * plane_sig);
                vec3 surf_albedo = pow(max(alb_rough.rgb, vec3(0.0)), vec3(2.2));

                if (pixel_ssr && !sil_edge) {
                    vec3 V_inc = (abs(u_proj[3][3]) > 0.5) ? vec3(0.0, 0.0, -1.0) : normalize(P_full);
                    vec3 ssr_rad;
                    float ssr_alpha = trace_ssr_comp(P_full, N_full, V_inc, rough, ssr_rad);
                    if (ssr_alpha > 0.002) {
                        float nov_vs = clamp(dot(N_full, -V_inc), 0.0, 1.0);
                        float om_nv = 1.0 - nov_vs;
                        float om_nv2 = om_nv * om_nv;
                        vec3 f0 = mix(vec3(0.04), surf_albedo, metal_flag);
                        vec3 f_max = max(vec3(1.0 - rough), f0);
                        vec3 F_spec = f0 + (f_max - f0) * (om_nv2 * om_nv2 * om_nv);
                        // Replace blurry low-res cubemap specular energy where SSR hits while preserving direct sun glints.
                        vec3 sun_glint = max(col - vec3(1.6), vec3(0.0));
                        vec3 spec_replace = mix(clamp(F_spec * 0.85, vec3(0.0), vec3(0.75)), vec3(0.88), metal_flag);
                        vec3 retained = max(col - sun_glint, vec3(0.0)) * (vec3(1.0) - spec_replace * ssr_alpha) + sun_glint;
                        col = retained + ssr_rad * F_spec * ssr_alpha;
                    }
                }

                vec2 ao_coord = frag_uv * depth_params.zw - vec2(0.5);
                vec2 i0 = floor(ao_coord);
                vec2 f = clamp(ao_coord - i0, vec2(0.0), vec2(1.0));
                vec2 max_c = max(depth_params.zw - vec2(1.0), vec2(0.0));

                vec4 tap_acc = vec4(0.0); // x = ao, y = sscs, z = w_sum
                if (need_ao) {
                    for (int oy = 0; oy <= 1; ++oy) {
                        float wy = (oy == 0) ? (1.0 - f.y) : f.y;
                        for (int ox = 0; ox <= 1; ++ox) {
                            float wx = (ox == 0) ? (1.0 - f.x) : f.x;
                            vec2 tc = clamp(i0 + vec2(float(ox), float(oy)), vec2(0.0), max_c);
                            vec2 suv = (tc + vec2(0.5)) * depth_params.xy;
                            vec4 s = texture(u_ao, suv);
                            float d_tap = texture(u_depth, suv).r;
                            vec3 P_tap = view_pos_fast_comp(suv, d_tap);
                            float plane_dist = abs(dot(P_tap - P_full, N_full));
                            float w_plane = exp(-(plane_dist * plane_dist) * inv_plane_sig2);
                            float rel_dz = abs(s.g - full_key) / max(full_key, 0.015);
                            float w = max(wx * wy, 1e-4) * exp(-rel_dz * rel_dz * up_depth_sig) * w_plane;
                            tap_acc.x += s.r * w;
                            tap_acc.y += s.b * w;
                            tap_acc.z += w;
                        }
                    }
                }

                vec4 ssgi_acc = vec4(0.0); // rgb = bounce, a = w_sum
                if (need_ssgi) {
                    vec2 gi_coord = frag_uv * gi_depth_params.zw - vec2(0.5);
                    vec2 gi_i0 = floor(gi_coord);
                    vec2 gi_f = clamp(gi_coord - gi_i0, vec2(0.0), vec2(1.0));
                    vec2 gi_max_c = max(gi_depth_params.zw - vec2(1.0), vec2(0.0));
                    for (int oy = 0; oy <= 1; ++oy) {
                        float wy = (oy == 0) ? (1.0 - gi_f.y) : gi_f.y;
                        for (int ox = 0; ox <= 1; ++ox) {
                            float wx = (ox == 0) ? (1.0 - gi_f.x) : gi_f.x;
                            vec2 tc = clamp(gi_i0 + vec2(float(ox), float(oy)), vec2(0.0), gi_max_c);
                            vec2 suv = (tc + vec2(0.5)) * gi_depth_params.xy;
                            vec4 sg = texture(u_ssgi, suv);
                            float d_tap = texture(u_depth, suv).r;
                            vec3 P_tap = view_pos_fast_comp(suv, d_tap);
                            float plane_dist = abs(dot(P_tap - P_full, N_full));
                            float w_plane = exp(-(plane_dist * plane_dist) * inv_plane_sig2);
                            float rel_dz = abs(sg.a - full_key) / max(full_key, 0.015);
                            float w = max(wx * wy, 1e-4) * exp(-rel_dz * rel_dz * up_depth_sig) * w_plane;
                            ssgi_acc.rgb += max(sg.rgb, vec3(0.0)) * w;
                            ssgi_acc.a   += w;
                        }
                    }
                }

                float luma = dot(col, vec3(0.2126, 0.7152, 0.0722));
                float peak_hdr = max(luma, max(col.r, max(col.g, col.b)) * 0.75);
                float emissive_protect = smoothstep(0.85, 1.8, peak_hdr);

                vec3 ssgi_rgb = vec3(0.0);
                float gi_luma = 0.0;
                if (need_ssgi) {
                    ssgi_rgb = (ssgi_acc.a > 1e-5)
                        ? (ssgi_acc.rgb / ssgi_acc.a)
                        : max(texture(u_ssgi, frag_uv).rgb, vec3(0.0));
                    gi_luma = dot(ssgi_rgb, vec3(0.2126, 0.7152, 0.0722)) * ssgi_params.y;
                }

                float total_luma = luma + gi_luma;
                float dark_calm = smoothstep(0.008, 0.065, total_luma);
                float gi_ao_mod = 1.0;
                if (need_ao) {
                    vec2 up_vals = (tap_acc.z > 1e-5)
                        ? (tap_acc.xy / tap_acc.z)
                        : texture(u_ao, frag_uv).rb;

                    float eff_ao_pow = mix(1.0, max(ao_params.z, 0.25), dark_calm);
                    float ao = pow(clamp(up_vals.x, 0.0, 1.0), eff_ao_pow);
                    float sscs = (ao_params.w > 0.5) ? clamp(up_vals.y, 0.25, 1.0) : 1.0;

                    float indir_weight = mix(1.0, 0.35, clamp(luma / (luma + 0.5), 0.0, 1.0)) * mix(0.45, 1.0, dark_calm);
                    float ao_factor = mix(1.0, ao, clamp(ao_params.y * indir_weight, 0.0, 1.0));
                    // Gate 8-step jittered sun contact shadows (SSCS) out of unlit/shadowed areas so dark walls stay grain-free.
                    float direct_lit_gate = smoothstep(0.018, 0.11, luma);
                    float sscs_factor = mix(1.0, sscs, clamp(ao_params.y * mix(1.0, 0.6, indir_weight), 0.0, 1.0) * direct_lit_gate);
                    float combined_factor = mix(ao_factor * sscs_factor, 1.0, emissive_protect);
                    col *= combined_factor;
                    gi_ao_mod = mix(1.0, ao, 0.78) * mix(1.0, sscs, 0.45 * direct_lit_gate);
                }
                if (need_ssgi) {
                    vec3 gi_diff_alb = surf_albedo * mix(1.0, 0.12, metal_flag);
                    float self_em_guard = 1.0 - smoothstep(1.2, 3.0, peak_hdr);
                    col += ssgi_rgb * gi_diff_alb * ssgi_params.y * self_em_guard * gi_ao_mod;
                }
            }
        }
    }
    if (params.w > 0.5) {
        vec3 bloom = max(texture(u_bloom, frag_uv).rgb, vec3(0.0));
        col += bloom * params.y;
    }
    col *= params.x;
    if (params.z > 0.5) {
        if (sharp_params.w < 0.5) {
            col = tonemap_crisp_vulkan(col);
        } else if (sharp_params.w < 1.5) {
            col = aces_fitted(col);
        } else {
            col = clamp(col, vec3(0.0), vec3(1.0));
        }
    } else {
        col = clamp(col, vec3(0.0), vec3(1.0));
    }
    vec3 srgb = pow(max(col, vec3(0.0)), vec3(1.0 / 2.2));
    out_color = vec4(srgb, clamp(hdr.a, 0.0, 1.0));
}
