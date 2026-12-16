// Temporally accumulates a 128x128 jittered supersampled cubemap face into
// a 64x64 Mip 0 tile inside the 2048x2048 reflection probe atlas with YCoCg neighborhood clamping.
#version 450

layout(location = 0) in vec2 frag_uv;

layout(set = 2, binding = 0) uniform sampler2D u_new_face;    // 128x128 supersampled capture
layout(set = 2, binding = 1) uniform sampler2D u_probe_atlas; // 2048x2048 previous atlas

layout(set = 3, binding = 0) uniform ProbeAccumUBO {
    vec4 params; // x = atlas_x_px, y = atlas_y_px, z = blend_alpha, w = 1.0 / 2048.0
};

layout(location = 0) out vec4 out_color;

vec3 rgb_to_ycocg(vec3 c) {
    float y  = 0.25 * c.r + 0.50 * c.g + 0.25 * c.b;
    float co = 0.50 * c.r - 0.50 * c.b;
    float cg = -0.25 * c.r + 0.50 * c.g - 0.25 * c.b;
    return vec3(y, co, cg);
}

vec3 ycocg_to_rgb(vec3 ycc) {
    float tmp = ycc.x - ycc.z;
    float r = tmp + ycc.y;
    float g = ycc.x + ycc.z;
    float b = tmp - ycc.y;
    return max(vec3(r, g, b), vec3(0.0));
}

void main() {
    float inv_cap = 1.0 / 128.0;
    vec2 sub_off = vec2(0.5 * inv_cap);
    vec3 c0 = max(textureLod(u_new_face, frag_uv + vec2(-sub_off.x, -sub_off.y), 0.0).rgb, vec3(0.0));
    vec3 c1 = max(textureLod(u_new_face, frag_uv + vec2( sub_off.x, -sub_off.y), 0.0).rgb, vec3(0.0));
    vec3 c2 = max(textureLod(u_new_face, frag_uv + vec2(-sub_off.x,  sub_off.y), 0.0).rgb, vec3(0.0));
    vec3 c3 = max(textureLod(u_new_face, frag_uv + vec2( sub_off.x,  sub_off.y), 0.0).rgb, vec3(0.0));
    vec3 curr = (c0 + c1 + c2 + c3) * 0.25;

    float alpha = clamp(params.z, 0.05, 1.0);
    if (alpha >= 0.999) {
        out_color = vec4(curr, 1.0);
        return;
    }

    vec3 ycc_min = vec3(1e20);
    vec3 ycc_max = vec3(-1e20);
    float mip0_step = 1.0 / 64.0;
    for (int dy = -1; dy <= 1; ++dy) {
        for (int dx = -1; dx <= 1; ++dx) {
            vec2 nuv = clamp(frag_uv + vec2(float(dx), float(dy)) * mip0_step, vec2(0.5 * inv_cap), vec2(1.0 - 0.5 * inv_cap));
            vec3 s = max(textureLod(u_new_face, nuv, 0.0).rgb, vec3(0.0));
            vec3 ycc = rgb_to_ycocg(s);
            ycc_min = min(ycc_min, ycc);
            ycc_max = max(ycc_max, ycc);
        }
    }

    vec2 prev_px = params.xy + frag_uv * 64.0;
    vec2 prev_uv = prev_px * params.w;
    vec3 prev = max(textureLod(u_probe_atlas, prev_uv, 0.0).rgb, vec3(0.0));
    vec3 prev_ycc = clamp(rgb_to_ycocg(prev), ycc_min, ycc_max);
    vec3 prev_clamped = ycocg_to_rgb(prev_ycc);

    out_color = vec4(max(mix(prev_clamped, curr, alpha), vec3(0.0)), 1.0);
}
