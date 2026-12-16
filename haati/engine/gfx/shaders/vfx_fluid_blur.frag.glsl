// SSFR Pass 3: Separable narrow-range bilateral depth filter (Truong & Yuksel 2018).
// Smooths discrete sphere impostors into ONE continuous glossy liquid surface while
// clamping across large depth discontinuities so silhouettes stay razor-sharp.
#version 450

layout(location = 0) in vec2 frag_uv;

layout(set = 2, binding = 0) uniform sampler2D u_fluid_depth;

layout(std140, set = 3, binding = 0) uniform FluidBlurUBO {
    vec4 dir_params;  // xy = step direction (1,0) or (0,1), zw = 1/w, 1/h
    vec4 blur_params; // x = proj_x_scale (0.5 * w * proj[0][0]), y = world_radius, z = depth_thresh, w = max_px_radius
};

layout(location = 0) out float out_depth;

void main() {
    float d0 = texture(u_fluid_depth, frag_uv).r;
    if (d0 <= 1e-4) {
        out_depth = 0.0;
        return;
    }

    int max_r = int(clamp(blur_params.w, 2.0, 18.0));
    int r_px  = clamp(int(blur_params.y * blur_params.x / max(d0, 0.35)), 2, max_r);
    float sigma_s = max(float(r_px) * 0.52, 1.0);
    float inv_2ss = 0.5 / (sigma_s * sigma_s);

    // Narrow-range depth window scales mildly with distance so both close-up & mid-range streams fuse smoothly
    float thresh = blur_params.z * (1.0 + d0 * 0.04);
    float inv_2sr = 0.5 / max(thresh * thresh * 0.35, 1e-5);
    float hi_clip = d0 + thresh * 1.4;
    float lo_clip = max(d0 - thresh * 1.1, 0.01);

    vec2 step_uv = dir_params.xy * dir_params.zw;
    float sum = d0;
    float wsum = 1.0;

    for (int i = 1; i <= 18; ++i) {
        if (i > r_px) break;
        float fi = float(i);
        float ws = exp(-fi * fi * inv_2ss);

        vec2 off = step_uv * fi;
        float dp = texture(u_fluid_depth, clamp(frag_uv + off, vec2(0.0), vec2(1.0))).r;
        if (dp > 1e-4 && dp >= lo_clip && dp <= hi_clip) {
            float dd = dp - d0;
            float wr = exp(-dd * dd * inv_2sr);
            float w = ws * wr;
            sum += dp * w;
            wsum += w;
        }
        float dm = texture(u_fluid_depth, clamp(frag_uv - off, vec2(0.0), vec2(1.0))).r;
        if (dm > 1e-4 && dm >= lo_clip && dm <= hi_clip) {
            float dd = dm - d0;
            float wr = exp(-dd * dd * inv_2sr);
            float w = ws * wr;
            sum += dm * w;
            wsum += w;
        }
    }

    out_depth = sum / max(wsum, 1e-5);
}
