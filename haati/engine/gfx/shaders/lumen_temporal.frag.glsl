// Mini-Lumen Temporal Accumulation + 3x3 Neighborhood Variance Clamp (GPU High Path)
#version 450

layout(location = 0) in vec2 frag_uv;

layout(set = 2, binding = 0) uniform sampler2D u_curr_lumen;
layout(set = 2, binding = 1) uniform sampler2D u_prev_hist;
layout(set = 2, binding = 2) uniform sampler2D u_depth;

layout(set = 3, binding = 0) uniform LumenTemporalUBO {
    mat4 u_inv_proj;
    mat4 u_inv_view;
    mat4 u_prev_view_proj;
    vec4 params;    // x = temporal_blend, y = has_history (>0.5), z = 1/probe_w, w = 1/probe_h
    vec4 full_size; // x = full_w, y = full_h, z = 1/full_w, w = 1/full_h
};

layout(location = 0) out vec4 out_color;

void main() {
    vec4 curr = texture(u_curr_lumen, frag_uv);
    float raw_d = texture(u_depth, frag_uv).r;
    if (raw_d >= 0.9999) {
        out_color = vec4(0.0, 0.0, 0.0, 1.0);
        return;
    }

    float curr_key = curr.a;
    if (params.y <= 0.5 || params.x <= 1e-3) {
        out_color = vec4(max(curr.rgb, vec3(0.0)), curr_key);
        return;
    }

    // 3x3 neighborhood depth-weighted mean & variance box to suppress ghosting on dynamic lights.
    vec2 px_step = params.zw;
    vec3 m1 = vec3(0.0);
    vec3 m2 = vec3(0.0);
    float w_sum = 0.0;
    for (int y = -1; y <= 1; ++y) {
        for (int x = -1; x <= 1; ++x) {
            vec2 suv = clamp(frag_uv + vec2(float(x), float(y)) * px_step, vec2(0.001), vec2(0.999));
            vec4 s = texture(u_curr_lumen, suv);
            if (s.a >= 0.995) continue;
            float rel_dz = abs(s.a - curr_key) / max(curr_key, 0.015);
            float w = exp(-rel_dz * rel_dz * 36.0);
            vec3 c = (any(isnan(s.rgb)) || any(isinf(s.rgb))) ? vec3(0.0) : max(s.rgb, vec3(0.0));
            m1 += c * w;
            m2 += c * c * w;
            w_sum += w;
        }
    }
    vec3 mean = m1 / max(w_sum, 1e-4);
    vec3 var = max(m2 / max(w_sum, 1e-4) - mean * mean, vec3(0.0));
    vec3 sigma = sqrt(var);

    // Reproject world surface position into previous frame's UV space + exact previous linear depth key.
    vec4 clip = vec4(frag_uv.x * 2.0 - 1.0, 1.0 - frag_uv.y * 2.0, raw_d, 1.0);
    vec4 vpos = u_inv_proj * clip;
    vec3 P_view = vpos.xyz / (abs(vpos.w) > 1e-6 ? vpos.w : 1e-6);
    vec3 P_world = (u_inv_view * vec4(P_view, 1.0)).xyz;
    vec4 prev_clip = u_prev_view_proj * vec4(P_world, 1.0);

    vec3 out_rgb = (any(isnan(curr.rgb)) || any(isinf(curr.rgb))) ? vec3(0.0) : max(curr.rgb, vec3(0.0));
    float reproj_conf = 0.0;
    if (prev_clip.w > 1e-4) {
        vec2 prev_ndc = prev_clip.xy / prev_clip.w;
        vec2 prev_uv = vec2(prev_ndc.x * 0.5 + 0.5, 0.5 - prev_ndc.y * 0.5);
        if (all(greaterThanEqual(prev_uv, vec2(0.002))) && all(lessThanEqual(prev_uv, vec2(0.998)))) {
            // For perspective projection, `prev_clip.w == -P_prev_view.z`; compare `hist.a` against `prev_key`
            // (NOT `curr_key`!) so forward/backward/angled camera pans never falsely reject valid static history!
            bool is_persp = abs(u_inv_proj[2][3]) > 1e-4;
            float prev_key = is_persp ? clamp(max(prev_clip.w, 0.15) / 100.0, 0.0, 0.98) : curr_key;

            // Manual 2x2 depth-aware bilinear history gather prevents edge depth-key smearing and sub-pixel breathing.
            vec2 hist_dim = vec2(1.0) / max(params.zw, vec2(1e-5));
            vec2 hist_coord = prev_uv * hist_dim - vec2(0.5);
            ivec2 h0 = ivec2(floor(hist_coord));
            vec2 hf = clamp(hist_coord - vec2(h0), vec2(0.0), vec2(1.0));
            ivec2 hmax = max(ivec2(hist_dim + vec2(0.5)) - ivec2(1), ivec2(0));

            vec3 hist_acc = vec3(0.0);
            float hist_w = 0.0;
            for (int by = 0; by <= 1; ++by) {
                float wy = (by == 0) ? (1.0 - hf.y) : hf.y;
                for (int bx = 0; bx <= 1; ++bx) {
                    float wx = (bx == 0) ? (1.0 - hf.x) : hf.x;
                    ivec2 tc = clamp(h0 + ivec2(bx, by), ivec2(0), hmax);
                    vec4 hs = texelFetch(u_prev_hist, tc, 0);
                    if (hs.a >= 0.995) continue;
                    float dz_h = abs(hs.a - prev_key) / max(prev_key, 0.015);
                    float wd = exp(-dz_h * dz_h * 120.0);
                    float w = wx * wy * wd;
                    vec3 hc = (any(isnan(hs.rgb)) || any(isinf(hs.rgb))) ? vec3(0.0) : max(hs.rgb, vec3(0.0));
                    hist_acc += hc * w;
                    hist_w += w;
                }
            }

            if (hist_w > 0.04) {
                vec3 hist_rgb = hist_acc / hist_w;
                float motion_px = length((prev_uv - frag_uv) / max(params.zw, vec2(1e-5)));
                // Keep wide variance protection and strong temporal accumulation across slow/medium camera pans
                // because camera reprojection is exact; only tighten gently on rapid pans so dynamic lights stay snappy.
                float fast_t = smoothstep(2.5, 10.0, motion_px);
                float sigma_mul = mix(2.75, 1.85, fast_t);
                float mean_luma = dot(mean, vec3(0.2126, 0.7152, 0.0722));
                float clamp_slack = mix(0.024, 0.014, fast_t) * smoothstep(0.001, 0.020, mean_luma);
                vec3 clamp_min = max(mean - sigma * sigma_mul - vec3(clamp_slack), vec3(0.0));
                vec3 clamp_max = mean + sigma * sigma_mul + vec3(clamp_slack);

                vec3 hist_clamped = clamp(hist_rgb, clamp_min, clamp_max);
                float dark_boost = 1.0 - smoothstep(0.002, 0.045, mean_luma);
                float target_blend = mix(clamp(params.x, 0.0, 0.90), max(clamp(params.x, 0.0, 0.90), 0.91), dark_boost);
                float fast_blend   = mix(min(target_blend, 0.76), 0.84, dark_boost);
                float base_blend   = mix(target_blend, fast_blend, fast_t);
                float conf = clamp(hist_w / 0.65, 0.0, 1.0);
                float blend = base_blend * conf;
                out_rgb = mix(out_rgb, hist_clamped, blend);
                reproj_conf = conf;
            }
        }
    }

    // Disocclusion stabilization: clamp 1-frame fireflies on newly exposed pixels and blend
    // softly with depth-weighted neighborhood mean so fast camera pans stay flicker-free.
    if (reproj_conf < 0.5) {
        vec3 clamped_disocc = min(out_rgb, mean + sigma * 1.35 + vec3(0.015));
        out_rgb = mix(clamped_disocc, mean, (1.0 - reproj_conf) * 0.55);
    }

    out_color = vec4(max(out_rgb, vec3(0.0)), curr_key);
}
