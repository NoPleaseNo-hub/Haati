// Glowing energy ribbon trail fragment shader with bright core and soft edge feather.
#version 450
#include "vfx_common.glsl"

layout(location = 0) in vec2 frag_uv;
layout(location = 1) in vec4 frag_color;
layout(location = 2) in vec3 frag_world_pos;

layout(set = 2, binding = 0) uniform sampler3D u_rad_near;

layout(std140, set = 3, binding = 0) uniform RibbonFragUBO {
    vec4 params; // x = time_sec, y = edge_sharpness, z = core_boost, w = pulse_freq
};

layout(location = 0) out vec4 out_color;
layout(location = 1) out vec4 out_albedo;

void main() {
    float v = abs(frag_uv.y * 2.0 - 1.0);
    float edge = pow(max(1.0 - v, 0.0), max(params.y, 1.4));
    float core = exp(-v * v * 7.5) * params.z;
    float pulse = 0.85 + 0.15 * sin(frag_uv.x * max(params.w, 12.0) - params.x * 10.0);

    float alpha = clamp((edge + core * 0.5) * frag_color.a, 0.0, 1.0);
    if (alpha < 0.005) discard;

    vec3 rgb = frag_color.rgb * (edge + core) * pulse;
    out_color = vec4(rgb * alpha, alpha);
    out_albedo = vec4(0.0);
}
