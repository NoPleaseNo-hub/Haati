// GPU-driven camera-facing mitered ribbon trail vertex shader.
// Reads circular RibbonNodes ring directly from SSBO with 0 CPU geometry rebuild.
#version 450
#include "vfx_common.glsl"

layout(std430, set = 0, binding = 0) readonly buffer CountersBuf { GpuVfxCounters ctr; };
layout(std430, set = 0, binding = 1) readonly buffer RibbonBuf   { GpuVfxRibbonNode ribbon_nodes[]; };

layout(std140, set = 1, binding = 0) uniform RibbonVertUBO {
    mat4  view_proj;
    vec4  cam_pos_blend; // xyz = camera pos, w = blend_mode (0=add_list, 1=alpha_list)
    vec4  time_unused;   // x = time_sec
};

layout(location = 0) out vec2 frag_uv;
layout(location = 1) out vec4 frag_color;
layout(location = 2) out vec3 frag_world_pos;

GpuVfxRibbonNode get_chronological_node(uint r_slot, uint chrono_idx, uint total_len) {
    uint head = ctr.ribbon_head[r_slot];
    // oldest node is (head + 1 - total_len), newest is head
    uint ring_idx = (head + VFX_RIBBON_HISTORY + 1u - total_len + chrono_idx) % VFX_RIBBON_HISTORY;
    return ribbon_nodes[r_slot * VFX_RIBBON_HISTORY + ring_idx];
}

void main() {
    uint r_slot = cam_pos_blend.w < 0.5
        ? ctr.ribbon_add_list[min(uint(gl_InstanceIndex), VFX_MAX_RIBBONS - 1u)]
        : ctr.ribbon_alpha_list[min(uint(gl_InstanceIndex), VFX_MAX_RIBBONS - 1u)];
    r_slot = min(r_slot, VFX_MAX_RIBBONS - 1u);

    uint total_len = min(ctr.ribbon_len[r_slot], VFX_RIBBON_HISTORY);
    uint seg = uint(gl_VertexIndex) / 6u;
    uint tri_v = uint(gl_VertexIndex) % 6u;

    if (total_len < 2u || seg >= total_len - 1u) {
        gl_Position = vec4(0.0, 0.0, 2.0, 1.0); // clipped outside NDC
        frag_uv = vec2(0.0);
        frag_color = vec4(0.0);
        frag_world_pos = vec3(0.0);
        return;
    }

    // Quad layout across segment [seg, seg+1]:
    // along = 0 or 1, side = -1 or +1
    const float along_lut[6] = float[6](0.0, 1.0, 1.0, 0.0, 1.0, 0.0);
    const float side_lut[6]  = float[6](-1.0, -1.0, 1.0, -1.0, 1.0, 1.0);
    float along = along_lut[tri_v];
    float side  = side_lut[tri_v];

    uint idx_a = seg;
    uint idx_b = seg + 1u;
    GpuVfxRibbonNode n_a = get_chronological_node(r_slot, idx_a, total_len);
    GpuVfxRibbonNode n_b = get_chronological_node(r_slot, idx_b, total_len);

    // Reject discontinuous teleport jumps (> 4.5m between consecutive frames)
    if (length(n_b.pos_width.xyz - n_a.pos_width.xyz) > 4.5) {
        gl_Position = vec4(0.0, 0.0, 2.0, 1.0);
        frag_uv = vec2(0.0);
        frag_color = vec4(0.0);
        frag_world_pos = vec3(0.0);
        return;
    }

    vec3 p0 = mix(n_a.pos_width.xyz, n_b.pos_width.xyz, along);
    vec3 tan_dir = n_b.pos_width.xyz - n_a.pos_width.xyz;
    float tan_len = length(tan_dir);
    vec3 T = tan_len > 1e-4 ? (tan_dir / tan_len) : vec3(0.0, 1.0, 0.0);
    vec3 to_cam_v = cam_pos_blend.xyz - p0;
    float tc2 = dot(to_cam_v, to_cam_v);
    vec3 V = tc2 > 1e-8 ? (to_cam_v * inversesqrt(tc2)) : vec3(0.0, 0.0, 1.0);
    vec3 right = cross(V, T);
    float rlen = length(right);
    right = rlen > 1e-4 ? (right / rlen) : vec3(1.0, 0.0, 0.0);

    float u_global = (float(seg) + along) / max(float(total_len - 1u), 1.0);
    // Smooth taper at the tail (u=0 -> thin, u=1 -> full width near head)
    float taper = smoothstep(0.0, 0.35, u_global);
    float half_w = mix(n_a.pos_width.w, n_b.pos_width.w, along) * taper;

    vec3 world_pos = p0 + right * (side * half_w);
    gl_Position = view_proj * vec4(world_pos, 1.0);
    frag_uv = vec2(u_global, side * 0.5 + 0.5);
    vec3 rgb = mix(n_a.col_age.rgb, n_b.col_age.rgb, along);
    float col_a = clamp(mix(n_a.col_age.a, n_b.col_age.a, along), 0.0, 1.0);
    frag_color = vec4(rgb, taper * col_a);
    frag_world_pos = world_pos;
}
