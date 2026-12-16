// SSFR Pass 1 Vertex: expands each `.Liquid` particle into a camera-facing view-space
// sphere impostor quad so overlapping fluid particles fuse cleanly via hardware Z + bilateral blur.
#version 450
#include "vfx_common.glsl"

layout(std430, set = 0, binding = 0) readonly buffer ParticlesBuf { GpuParticle particles[]; };
layout(std430, set = 0, binding = 1) readonly buffer DrawListBuf  { uint draw_lists[]; };

layout(std140, set = 1, binding = 0) uniform FluidVertUBO {
    mat4 u_view;
    mat4 u_proj;
    vec4 list_info; // x = list_offset, y = radius_scale, z = unused, w = unused
};

layout(location = 0) out vec2  v_quad_uv;
layout(location = 1) out vec3  v_view_center;
layout(location = 2) out float v_radius;
layout(location = 3) out vec4  v_col;

const vec2 QUAD_OFF[6] = vec2[6](
    vec2(-1.0, -1.0), vec2( 1.0, -1.0), vec2( 1.0,  1.0),
    vec2(-1.0, -1.0), vec2( 1.0,  1.0), vec2(-1.0,  1.0)
);

void main() {
    uint list_off = uint(list_info.x + 0.5);
    uint p_idx = draw_lists[list_off + uint(gl_InstanceIndex)];
    if (p_idx >= VFX_MAX_PARTICLES) {
        gl_Position = vec4(2.0, 2.0, 2.0, 1.0);
        v_quad_uv = vec2(0.0);
        v_view_center = vec3(0.0);
        v_radius = 0.0;
        v_col = vec4(0.0);
        return;
    }

    GpuParticle p = particles[p_idx];
    if (p.pos_age.w < 0.0) {
        gl_Position = vec4(2.0, 2.0, 2.0, 1.0);
        v_quad_uv = vec2(0.0);
        v_view_center = vec3(0.0);
        v_radius = 0.0;
        v_col = vec4(0.0);
        return;
    }

    vec3 view_center = (u_view * vec4(p.pos_age.xyz, 1.0)).xyz;
    float radius = clamp(p.size * max(list_info.y, 0.25), 0.04, 1.35);
    if (view_center.z > -0.06) {
        gl_Position = vec4(2.0, 2.0, 2.0, 1.0);
        v_quad_uv = vec2(0.0);
        v_view_center = vec3(0.0);
        v_radius = 0.0;
        v_col = vec4(0.0);
        return;
    }

    vec2 q = QUAD_OFF[gl_VertexIndex % 6];
    // Expand billboard slightly outward in view-space XY so sphere silhouette never clips at perspective edges
    vec3 vpos = view_center + vec3(q * radius * 1.15, 0.0);
    gl_Position   = u_proj * vec4(vpos, 1.0);
    v_quad_uv     = q * 1.15;
    v_view_center = view_center;
    v_radius      = radius;
    v_col         = p.col;
}
