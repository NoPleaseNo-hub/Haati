// SSFR Pass 1 Fragment: evaluates exact sphere hemisphere depth against opaque scene depth,
// writes hardware Z for closest-surface resolution, and outputs linear view-space depth (`-P_vs.z`).
#version 450

layout(location = 0) in vec2  v_quad_uv;
layout(location = 1) in vec3  v_view_center;
layout(location = 2) in float v_radius;
layout(location = 3) in vec4  v_col;

layout(set = 2, binding = 0) uniform sampler2D u_scene_depth;

layout(std140, set = 3, binding = 0) uniform FluidDepthUBO {
    mat4 u_proj;
    vec4 inv_res; // xy = 1/w, 1/h
};

layout(location = 0) out float out_linear_depth;

void main() {
    float r2 = dot(v_quad_uv, v_quad_uv);
    if (r2 > 1.0 || v_radius <= 0.0) discard;

    float nz = sqrt(max(0.0, 1.0 - r2));
    // Right-handed view space looks down -Z, so front hemisphere shifts +Z toward camera
    vec3 p_vs = v_view_center + vec3(v_quad_uv * v_radius, v_radius * nz);
    if (p_vs.z >= -0.02) discard;

    vec4 clip = u_proj * vec4(p_vs, 1.0);
    float frag_d = clip.z / max(clip.w, 1e-6);
    if (frag_d <= 0.0 || frag_d >= 1.0) discard;

    vec2 uv = gl_FragCoord.xy * inv_res.xy;
    float scene_d = texture(u_scene_depth, uv).r;
    if (frag_d >= scene_d) discard;

    gl_FragDepth = frag_d;
    out_linear_depth = max(-p_vs.z, 0.001);
}
