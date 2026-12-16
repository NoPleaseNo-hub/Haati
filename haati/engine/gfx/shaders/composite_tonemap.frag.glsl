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
layout(set = 2, binding = 6) uniform sampler2D u_fluid;

layout(set = 3, binding = 0) uniform CompositeUBO {
    mat4 u_inv_proj;
    mat4 u_proj;
    mat4 u_inv_view;
    vec4 params;          // x = exposure, y = bloom_intensity, z = tonemap_enabled (>0.5), w = bloom_enabled (>0.5)
    vec4 ao_params;       // x = ao_enabled (>0.5), y = ao_intensity, z = ao_power, w = sscs_enabled (>0.5)
    vec4 depth_params;    // x = 1/ao_w, y = 1/ao_h, z = ao_w, w = ao_h
    vec4 ssgi_params;     // x = gi_enabled (>0.5), y = gi_intensity, z = ssr_enabled (>0.5), w = fluid_enabled (>0.5)
    vec4 gi_depth_params; // x = 1/gi_w, y = 1/gi_h, z = gi_w, w = gi_h
    vec4 sharp_params;    // x = 1/full_w, y = 1/full_h, z = sharpen_strength, w = tonemap_mode (0=CrispVulkan, 1=ACES, 2=Neutral)
    vec4 aa_sky_params;   // x = fxaa_enabled (>0.5), y = skybox_enabled (>0.5), z = has_sun (>0.5), w = has_world_xform (>0.5)
    vec4 sky_top_sun;     // rgb = linear zenith color, w = sun_intensity
    vec4 sky_horizon;     // rgb = linear horizon color, w = unused
    vec4 sky_ground;      // rgb = linear ground color, w = unused
    vec4 sun_dir_ws;      // xyz = world-space unit dir TOWARD sun, w = unused
    vec4 sun_color_ws;    // rgb = normalized linear sun color, w = sun_intensity
    vec4 fog_params;      // x = fog_enabled (>0.5), y = density, z = start_dist, w = height_falloff
    vec4 fog_color_base;  // rgb = linear fog color, w = base_height
};

layout(location = 0) out vec4 out_color;

#include "gi_common.glsl"
#define SCREEN_FULL_DIM (vec2(1.0) / max(sharp_params.xy, vec2(1e-5)))
#define SCREEN_INV_DIM sharp_params.xy
#include "screen_common.glsl"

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
            float surf_z = view_z_from_depth(sd);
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
                    float mdz = (msd < 0.9999) ? (view_z_from_depth(msd) - mp.z) : -1.0;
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
                    vec3 P_hit = view_pos_fast(suv, sd);
                    bool hit_sil = false;
                    vec3 N_hit = reconstruct_view_normal_ex(hit_px, P_hit, hit_sil);
                    if (dot(N_hit, R_vs) > 0.28) {
                        break;
                    }

                    float edge_x = smoothstep(0.01, 0.14, min(suv.x, 1.0 - suv.x));
                    float edge_y = smoothstep(0.02, 0.34, min(suv.y, 1.0 - suv.y));
                    float edge_fade = edge_x * edge_y;
                    float dist_fade = 1.0 - smoothstep(12.5, 19.5, hi_t);
                    float gloss_fade = 1.0 - smoothstep(0.05, 0.35, rough);
                    gloss_fade *= gloss_fade;

                    vec3 hit_col = sanitize_hdr(texture(u_hdr, suv).rgb);
                    if (rough > 0.13) {
                        vec2 blur_r = sharp_params.xy * ((rough - 0.11) * 7.5);
                        vec3 c_n = sanitize_hdr(texture(u_hdr, clamp(suv + vec2( 0.0, -blur_r.y), vec2(0.002), vec2(0.998))).rgb);
                        vec3 c_s = sanitize_hdr(texture(u_hdr, clamp(suv + vec2( 0.0,  blur_r.y), vec2(0.002), vec2(0.998))).rgb);
                        vec3 c_w = sanitize_hdr(texture(u_hdr, clamp(suv + vec2(-blur_r.x,  0.0), vec2(0.002), vec2(0.998))).rgb);
                        vec3 c_e = sanitize_hdr(texture(u_hdr, clamp(suv + vec2( blur_r.x,  0.0), vec2(0.002), vec2(0.998))).rgb);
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

// Crisp filmic curve: deep blacks, vibrant primary hues, and smooth asymptotic rolloff to 1.0 (zero hard-clipping).
vec3 tonemap_crisp_vulkan(vec3 x) {
    vec3 c = max(x, vec3(0.0)) * 1.18;
    float luma = max(dot(c, vec3(0.2126, 0.7152, 0.0722)), 1e-5);
    float toe = luma / (luma + 0.015);
    c *= mix(toe, 1.0, smoothstep(0.0, 0.18, luma));
    float luma_t = max(dot(c, vec3(0.2126, 0.7152, 0.0722)), 1e-5);
    float shoulder_l = luma_t / (1.0 + luma_t);
    vec3 lum_mapped = c * (shoulder_l / luma_t);
    vec3 soft_chan = c / (vec3(1.0) + c);
    return clamp(mix(lum_mapped, soft_chan, 0.35), 0.0, 1.0);
}

// Reinhard tone-compressed perceptual luma keeps FXAA edge detection stable across HDR highlights.
float fxaa_luma(vec3 c) {
    vec3 tm = c / (vec3(1.0) + max(c, vec3(0.0)));
    return dot(tm, vec3(0.299, 0.587, 0.114));
}

// Fast FXAA 3.11 edge antialiasing in linear HDR space (runs BEFORE RCAS sharpening
// so silhouettes smooth cleanly without RCAS amplifying staircase jaggies).
vec3 apply_fxaa_hdr(vec2 uv, vec3 col_m, vec2 rcp_frame) {
    vec3 col_n  = sanitize_hdr(texture(u_hdr, uv + vec2( 0.0, -rcp_frame.y)).rgb);
    vec3 col_s  = sanitize_hdr(texture(u_hdr, uv + vec2( 0.0,  rcp_frame.y)).rgb);
    vec3 col_w  = sanitize_hdr(texture(u_hdr, uv + vec2(-rcp_frame.x,  0.0)).rgb);
    vec3 col_e  = sanitize_hdr(texture(u_hdr, uv + vec2( rcp_frame.x,  0.0)).rgb);

    float l_m = fxaa_luma(col_m);
    float l_n = fxaa_luma(col_n);
    float l_s = fxaa_luma(col_s);
    float l_w = fxaa_luma(col_w);
    float l_e = fxaa_luma(col_e);

    float l_min = min(l_m, min(min(l_n, l_s), min(l_w, l_e)));
    float l_max = max(l_m, max(max(l_n, l_s), max(l_w, l_e)));
    float l_range = l_max - l_min;
    if (l_range < max(0.0312, l_max * 0.125)) {
        return col_m;
    }

    float l_nw = fxaa_luma(sanitize_hdr(texture(u_hdr, uv + vec2(-rcp_frame.x, -rcp_frame.y)).rgb));
    float l_ne = fxaa_luma(sanitize_hdr(texture(u_hdr, uv + vec2( rcp_frame.x, -rcp_frame.y)).rgb));
    float l_sw = fxaa_luma(sanitize_hdr(texture(u_hdr, uv + vec2(-rcp_frame.x,  rcp_frame.y)).rgb));
    float l_se = fxaa_luma(sanitize_hdr(texture(u_hdr, uv + vec2( rcp_frame.x,  rcp_frame.y)).rgb));

    float l_ns = l_n + l_s;
    float l_we = l_w + l_e;
    float subpix_l = abs(0.25 * (l_ns + l_we) - l_m) / max(l_range, 1e-4);
    float subpix_c = clamp(subpix_l, 0.0, 1.0);
    float subpix_b = (-2.0 * subpix_c + 3.0) * subpix_c * subpix_c;
    float subpix_f = subpix_b * subpix_b * 0.65;

    float edge_h = abs(-2.0 * l_w + (l_nw + l_sw)) + abs(-2.0 * l_m + l_ns) * 2.0 + abs(-2.0 * l_e + (l_ne + l_se));
    float edge_v = abs(-2.0 * l_n + (l_nw + l_ne)) + abs(-2.0 * l_m + l_we) * 2.0 + abs(-2.0 * l_s + (l_sw + l_se));
    bool is_horiz = edge_h >= edge_v;

    float l_pos = is_horiz ? l_s : l_e;
    float l_neg = is_horiz ? l_n : l_w;
    float grad_pos = abs(l_pos - l_m);
    float grad_neg = abs(l_neg - l_m);
    float step_len = is_horiz ? rcp_frame.y : rcp_frame.x;
    float l_edge;
    float grad_scaled;
    if (grad_neg >= grad_pos) {
        step_len = -step_len;
        l_edge = 0.5 * (l_neg + l_m);
        grad_scaled = grad_neg * 0.25;
    } else {
        l_edge = 0.5 * (l_pos + l_m);
        grad_scaled = grad_pos * 0.25;
    }

    vec2 base_uv = uv;
    vec2 tangent = is_horiz ? vec2(rcp_frame.x, 0.0) : vec2(0.0, rcp_frame.y);
    if (is_horiz) base_uv.y += step_len * 0.5;
    else          base_uv.x += step_len * 0.5;

    vec2 uv_p = base_uv + tangent;
    vec2 uv_n = base_uv - tangent;
    float end_p = fxaa_luma(sanitize_hdr(texture(u_hdr, uv_p).rgb)) - l_edge;
    float end_n = fxaa_luma(sanitize_hdr(texture(u_hdr, uv_n).rgb)) - l_edge;
    bool done_p = abs(end_p) >= grad_scaled;
    bool done_n = abs(end_n) >= grad_scaled;

    const float steps[4] = float[4](1.0, 1.5, 2.0, 4.0);
    for (int i = 0; i < 4; ++i) {
        if (!done_p) {
            uv_p += tangent * steps[i];
            end_p = fxaa_luma(sanitize_hdr(texture(u_hdr, uv_p).rgb)) - l_edge;
            done_p = abs(end_p) >= grad_scaled;
        }
        if (!done_n) {
            uv_n -= tangent * steps[i];
            end_n = fxaa_luma(sanitize_hdr(texture(u_hdr, uv_n).rgb)) - l_edge;
            done_n = abs(end_n) >= grad_scaled;
        }
        if (done_p && done_n) break;
    }

    float dist_p = is_horiz ? (uv_p.x - uv.x) : (uv_p.y - uv.y);
    float dist_n = is_horiz ? (uv.x - uv_n.x) : (uv.y - uv_n.y);
    float span = max(dist_p + dist_n, 1e-5);
    bool closer_n = dist_n < dist_p;
    float end_closest = closer_n ? end_n : end_p;
    bool good_span = ((end_closest < 0.0) != ((l_m - l_edge) < 0.0));
    float pixel_off = good_span ? (0.5 - min(dist_n, dist_p) / span) : 0.0;
    float final_off = max(pixel_off, subpix_f);

    vec2 final_uv = uv;
    if (is_horiz) final_uv.y += final_off * step_len;
    else          final_uv.x += final_off * step_len;
    return sanitize_hdr(texture(u_hdr, clamp(final_uv, vec2(0.0), vec2(1.0))).rgb);
}

// Analytic Rayleigh sky gradient + horizon haze + ground hemisphere + optional sun disc.
vec3 eval_procedural_sky(vec3 rd_ws) {
    vec3 top_c = max(sky_top_sun.rgb, vec3(0.0));
    vec3 hor_c = max(sky_horizon.rgb, vec3(0.0));
    vec3 gnd_c = max(sky_ground.rgb, vec3(0.0));
    float y = rd_ws.y;
    vec3 sky;
    if (y >= 0.0) {
        float h = pow(1.0 - clamp(y, 0.0, 1.0), 2.8);
        sky = mix(top_c, hor_c, h);
    } else {
        float g = pow(clamp(-y, 0.0, 1.0), 0.55);
        sky = mix(hor_c, gnd_c, g);
    }
    if (aa_sky_params.z > 0.5) {
        vec3 sdir = normalize(sun_dir_ws.xyz);
        float cos_t = clamp(dot(rd_ws, sdir), 0.0, 1.0);
        float mie = pow(cos_t, 12.0) * 0.24 + pow(cos_t, 96.0) * 0.65;
        float disc = smoothstep(0.99935, 0.99985, cos_t) * 4.5;
        float sun_above = smoothstep(-0.08, 0.12, sdir.y);
        vec3 light_col = max(sun_color_ws.rgb, vec3(0.0));
        // Gentle Rayleigh horizon extinction when the sun sits low, preserving custom RGB light hues.
        vec3 horizon_ext = mix(vec3(1.0, 0.72, 0.48), vec3(1.0), clamp(sdir.y * 2.5, 0.0, 1.0));
        vec3 sun_tint = light_col * horizon_ext;
        sky += sun_tint * (mie + disc) * max(sun_color_ws.w, 0.0) * sun_above;
    }
    return sky;
}

void main() {
    vec4 hdr = texture(u_hdr, frag_uv);
    vec3 col = sanitize_hdr(hdr.rgb);
    // 1. FXAA runs BEFORE RCAS so anti-aliased silhouettes get crisp without jagged ringing.
    if (aa_sky_params.x > 0.5) {
        col = apply_fxaa_hdr(frag_uv, col, sharp_params.xy);
    }
    if (sharp_params.z > 0.005) {
        vec2 ts = sharp_params.xy;
        vec3 nb_n = sanitize_hdr(texture(u_hdr, frag_uv + vec2( 0.0, -ts.y)).rgb);
        vec3 nb_s = sanitize_hdr(texture(u_hdr, frag_uv + vec2( 0.0,  ts.y)).rgb);
        vec3 nb_w = sanitize_hdr(texture(u_hdr, frag_uv + vec2(-ts.x,  0.0)).rgb);
        vec3 nb_e = sanitize_hdr(texture(u_hdr, frag_uv + vec2( ts.x,  0.0)).rgb);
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
    bool need_sky  = aa_sky_params.y > 0.5 && aa_sky_params.w > 0.5;
    bool need_fog  = fog_params.x > 0.5 && fog_params.y > 1e-5 && aa_sky_params.w > 0.5;
    float full_d = (need_ao || need_ssgi || need_ssr || need_sky || need_fog) ? texture(u_depth, frag_uv).r : 1.0;
    if (need_sky && full_d >= 0.9999) {
        vec3 p_far = view_pos_fast(frag_uv, 0.999);
        float pf2 = dot(p_far, p_far);
        vec3 rd_vs = pf2 > 1e-10 ? (p_far * inversesqrt(pf2)) : vec3(0.0, 0.0, -1.0);
        vec3 rd_ws = normalize((u_inv_view * vec4(rd_vs, 0.0)).xyz);
        vec3 sky_col = eval_procedural_sky(rd_ws);
        // Preserve non-depth-writing transparents, water, 3D quads, and GPU particles over sky:
        // HDR clears to (0,0,0,0) when procedural sky is active so alpha-blended surfaces carry
        // premultiplied RGB + coverage A, and additive particles carry light RGB with A=0.
        float cov = clamp(hdr.a, 0.0, 1.0);
        col = sanitize_hdr(hdr.rgb) + sky_col * (1.0 - cov);
    }
    if (need_ao || need_ssgi || need_ssr) {
        if (full_d < 0.9999) {
            vec4 alb_rough = texture(u_albedo, frag_uv);
            float packed_mr = alb_rough.a;
            float metal_flag = (packed_mr >= 0.015 && packed_mr < 0.495) ? 1.0 : 0.0;
            float rough = (metal_flag > 0.5)
                ? clamp((packed_mr - 0.02) / 0.46, 0.04, 1.0)
                : ((packed_mr >= 0.495) ? clamp((packed_mr - 0.50) / 0.48, 0.04, 1.0) : 1.0);
            bool pixel_ssr = need_ssr && (rough < 0.35);

            if (need_ao || need_ssgi || pixel_ssr) {
                vec3 P_full = view_pos_fast(frag_uv, full_d);
                vec2 full_px = floor(frag_uv / max(sharp_params.xy, vec2(1e-5)));
                bool sil_edge = false;
                vec3 N_full = reconstruct_view_normal_ex(full_px, P_full, sil_edge);
                float full_key = clamp(max(-P_full.z, 0.15) / 100.0, 0.0, 1.0);
                float up_depth_sig = mix(3.2, 40.0, clamp(abs(N_full.z), 0.0, 1.0));
                float plane_sig = max(abs(P_full.z) * 0.032, 0.04);
                float inv_plane_sig2 = 1.0 / (plane_sig * plane_sig);
                vec3 surf_albedo = pow(clamp(sanitize_hdr(alb_rough.rgb), vec3(0.0), vec3(1.0)), vec3(2.2));

                if (pixel_ssr && !sil_edge) {
                    float pf_len2 = dot(P_full, P_full);
                    vec3 V_inc = (abs(u_proj[3][3]) > 0.5 || pf_len2 <= 1e-10) ? vec3(0.0, 0.0, -1.0) : (P_full * inversesqrt(pf_len2));
                    vec3 ssr_rad;
                    float ssr_alpha = trace_ssr_comp(P_full, N_full, V_inc, rough, ssr_rad);
                    if (ssr_alpha > 0.002) {
                        float nov_vs = clamp(dot(N_full, -V_inc), 0.0, 1.0);
                        float om_nv = 1.0 - nov_vs;
                        float om_nv2 = om_nv * om_nv;
                        vec3 f0 = mix(vec3(0.04), surf_albedo, metal_flag);
                        vec3 f_max = max(vec3(1.0 - rough), f0);
                        vec3 F_spec = f0 + (f_max - f0) * (om_nv2 * om_nv2 * om_nv);
                        // Replace specular IBL energy where SSR hits while preserving direct sun glints & dielectric diffuse/emission.
                        vec3 sun_glint = max(col - vec3(1.6), vec3(0.0));
                        vec3 dielec_replace = clamp(F_spec * (1.0 - rough) * 0.55, vec3(0.0), vec3(0.35));
                        vec3 spec_replace = mix(dielec_replace, vec3(0.88), metal_flag);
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
                            if (isnan(s.r) || isinf(s.r)) s.r = 1.0;
                            if (isnan(s.b) || isinf(s.b)) s.b = 1.0;
                            float d_tap = texture(u_depth, suv).r;
                            vec3 P_tap = view_pos_fast(suv, d_tap);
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
                            vec3 P_tap = view_pos_fast(suv, d_tap);
                            float plane_dist = abs(dot(P_tap - P_full, N_full));
                            float w_plane = exp(-(plane_dist * plane_dist) * inv_plane_sig2);
                            float rel_dz = abs(sg.a - full_key) / max(full_key, 0.015);
                            float w = max(wx * wy, 1e-4) * exp(-rel_dz * rel_dz * up_depth_sig) * w_plane;
                            ssgi_acc.rgb += sanitize_hdr(sg.rgb) * w;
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
                        : sanitize_hdr(texture(u_ssgi, frag_uv).rgb);
                    gi_luma = dot(ssgi_rgb, vec3(0.2126, 0.7152, 0.0722)) * ssgi_params.y;
                }

                float total_luma = luma + gi_luma;
                float dark_calm = smoothstep(0.008, 0.065, total_luma);
                float gi_ao_mod = 1.0;
                if (need_ao) {
                    vec2 ao_raw = texture(u_ao, frag_uv).rb;
                    if (isnan(ao_raw.x) || isinf(ao_raw.x)) ao_raw.x = 1.0;
                    if (isnan(ao_raw.y) || isinf(ao_raw.y)) ao_raw.y = 1.0;
                    vec2 up_vals = (tap_acc.z > 1e-5)
                        ? (tap_acc.xy / tap_acc.z)
                        : ao_raw;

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
                    // Indirect GI already carries near-field occlusion; avoid double-crushing crevices or applying direct-sun SSCS to GI.
                    gi_ao_mod = mix(1.0, ao, 0.45);
                }
                if (need_ssgi) {
                    vec3 gi_diff_alb = surf_albedo * mix(1.0, 0.12, metal_flag);
                    float self_em_guard = 1.0 - smoothstep(1.2, 3.0, peak_hdr);
                    col += ssgi_rgb * gi_diff_alb * ssgi_params.y * self_em_guard * gi_ao_mod;
                }
            }
        }
    }
    if (ssgi_params.w > 0.5) {
        vec4 fl = texture(u_fluid, frag_uv);
        float fa = clamp(fl.a, 0.0, 1.0);
        col = col * (1.0 - fa) + sanitize_hdr(fl.rgb);
    }
    // Analytic exponential distance + height fog in linear HDR space (before bloom & tonemap).
    if (need_fog && full_d < 0.9999) {
        vec3 p_vs = view_pos_fast(frag_uv, full_d);
        vec3 p_ws = (u_inv_view * vec4(p_vs, 1.0)).xyz;
        float dist = length(p_vs);
        float eff_dist = max(dist - fog_params.z, 0.0);
        float density_int = fog_params.y * eff_dist;
        float h_falloff = fog_params.w;
        if (h_falloff > 1e-4) {
            float cam_y = u_inv_view[3].y - fog_color_base.w;
            float ray_dy = p_ws.y - u_inv_view[3].y;
            float c_h = exp(-clamp(cam_y * h_falloff, -40.0, 40.0));
            float t_h = ray_dy * h_falloff;
            float h_factor = (abs(t_h) > 1e-4) ? ((1.0 - exp(-clamp(t_h, -40.0, 40.0))) / t_h) : 1.0;
            density_int = fog_params.y * eff_dist * c_h * h_factor;
        }
        float fog_f = clamp(1.0 - exp(-max(density_int, 0.0)), 0.0, 1.0);
        col = mix(col, max(fog_color_base.rgb, vec3(0.0)), fog_f);
    }
    if (params.w > 0.5) {
        vec3 bloom = sanitize_hdr(texture(u_bloom, frag_uv).rgb);
        col += bloom * params.y;
    }
    col = sanitize_hdr(col * params.x);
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
    out_color = vec4(srgb, need_sky ? 1.0 : clamp(hdr.a, 0.0, 1.0));
}
