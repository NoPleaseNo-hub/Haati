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
            float rel_dz = abs(s.a - curr_key) / max(curr_key, 0.015);
            float w = exp(-rel_dz * rel_dz * 36.0);
            vec3 c = max(s.rgb, vec3(0.0));
            m1 += c * w;
            m2 += c * c * w;
            w_sum += w;
        }
    }
    vec3 mean = m1 / max(w_sum, 1e-4);
    vec3 var = max(m2 / max(w_sum, 1e-4) - mean * mean, vec3(0.0));
    vec3 sigma = sqrt(var);

    // Reproject world surface position into previous frame's UV space.
    vec4 clip = vec4(frag_uv.x * 2.0 - 1.0, 1.0 - frag_uv.y * 2.0, raw_d, 1.0);
    vec4 vpos = u_inv_proj * clip;
    vec3 P_view = vpos.xyz / (abs(vpos.w) > 1e-6 ? vpos.w : 1e-6);
    vec3 P_world = (u_inv_view * vec4(P_view, 1.0)).xyz;
    vec4 prev_clip = u_prev_view_proj * vec4(P_world, 1.0);

    vec3 out_rgb = max(curr.rgb, vec3(0.0));
    float reproj_conf = 0.0;
    if (prev_clip.w > 1e-4) {
        vec2 prev_ndc = prev_clip.xy / prev_clip.w;
        vec2 prev_uv = vec2(prev_ndc.x * 0.5 + 0.5, 0.5 - prev_ndc.y * 0.5);
        if (all(greaterThanEqual(prev_uv, vec2(0.002))) && all(lessThanEqual(prev_uv, vec2(0.998)))) {
            // Velocity-adaptive variance clamping: wide when stationary so noisy stochastic rays
            // converge cleanly with zero flicker; tighter during fast camera motion to stop ghosting.
            float motion_px = length((prev_uv - frag_uv) / max(params.zw, vec2(1e-5)));
            float motion_t = smoothstep(0.25, 1.8, motion_px);
            float sigma_mul = mix(2.6, 1.35, motion_t);
            float clamp_slack = mix(0.025, 0.008, motion_t);
            vec3 clamp_min = max(mean - sigma * sigma_mul - vec3(clamp_slack), vec3(0.0));
            vec3 clamp_max = mean + sigma * sigma_mul + vec3(clamp_slack);

            vec4 hist = texture(u_prev_hist, prev_uv);
            float dz_hist = abs(hist.a - curr_key) / max(curr_key, 0.015);
            float w_depth = exp(-dz_hist * dz_hist * 96.0);
            vec3 hist_clamped = clamp(max(hist.rgb, vec3(0.0)), clamp_min, clamp_max);
            float mean_luma = dot(mean, vec3(0.2126, 0.7152, 0.0722));
            float dark_boost = 1.0 - smoothstep(0.002, 0.038, mean_luma);
            float stationary_blend = mix(clamp(params.x, 0.0, 0.85), max(clamp(params.x, 0.0, 0.85), 0.86), dark_boost);
            float moving_blend     = mix(min(params.x, 0.36), 0.58, dark_boost);
            float base_blend = mix(stationary_blend, moving_blend, smoothstep(0.35, 2.0, motion_px));
            float blend = base_blend * w_depth;
            out_rgb = mix(out_rgb, hist_clamped, blend);
            reproj_conf = w_depth;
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
