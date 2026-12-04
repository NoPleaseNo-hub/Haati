// Separable 1D Depth-Aware Cross-Bilateral Blur for GTAO + SSCS (requires nearest u_ao_raw).
#version 450

layout(location = 0) in vec2 frag_uv;

layout(set = 2, binding = 0) uniform sampler2D u_ao_raw;
layout(set = 2, binding = 1) uniform sampler2D u_depth;
layout(set = 2, binding = 2) uniform sampler2D u_bent_raw;

layout(set = 3, binding = 0) uniform GtaoBlurUBO {
    vec4 params; // x = step_dx, y = step_dy, z = edge_sharpness, w = unused
};

layout(location = 0) out vec4 out_color;
layout(location = 1) out vec4 out_bent_norm;

void main() {
    vec4 c_center = texture(u_ao_raw, frag_uv);
    float d_center = texture(u_depth, frag_uv).r;
    if (d_center >= 0.9999) {
        out_color = vec4(1.0, c_center.g, 1.0, 1.0);
        out_bent_norm = vec4(0.0, 0.0, 1.0, 1.0);
        return;
    }

    vec2 step_dir = params.xy * 1.25;
    float edge_k = max(params.z, 1.0);
    float center_key = c_center.g;

    float ao_acc = c_center.r * 2.0;
    float ao_w   = 2.0;
    float cs_acc = c_center.b * 2.5;
    float cs_w   = 2.5;
    vec3 bent_acc = texture(u_bent_raw, frag_uv).rgb * 2.0;

    for (int i = -4; i <= 4; ++i) {
        if (i == 0) continue;
        vec2 suv = clamp(frag_uv + float(i) * step_dir, vec2(0.0001), vec2(0.9999));
        vec4 sc = texture(u_ao_raw, suv);
        float d = texture(u_depth, suv).r;
        if (d >= 0.9999) continue;

        float rel_dz = abs(sc.g - center_key) / max(center_key, 0.018);
        float w_z = exp(-rel_dz * rel_dz * edge_k * 22.0);
        float r2 = float(i * i);
        float w_sp = exp(-r2 * 0.16);
        float w_ao = w_z * w_sp;
        ao_acc   += sc.r * w_ao;
        ao_w     += w_ao;
        bent_acc += texture(u_bent_raw, suv).rgb * w_ao;

        // Keep Screen-Space Contact Shadows tighter across edges so corners stay crisp.
        float w_cs = w_z * exp(-r2 * 0.45);
        cs_acc += sc.b * w_cs;
        cs_w   += w_cs;
    }

    float out_ao = clamp(ao_acc / max(ao_w, 1e-4), 0.0, 1.0);
    float out_cs = clamp(cs_acc / max(cs_w, 1e-4), 0.0, 1.0);
    float bl2 = dot(bent_acc, bent_acc);
    vec3 out_bn = (bl2 > 1e-6) ? (bent_acc * inversesqrt(bl2)) : vec3(0.0, 0.0, 1.0);
    out_color = vec4(out_ao, center_key, out_cs, 1.0);
    out_bent_norm = vec4(out_bn, out_ao);
}
