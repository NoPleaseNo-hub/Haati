// GPU-instanced world vertex shader (shared by every built-in & custom fragment shader):
// pulls per-instance (model, tint) from a vertex read-only SSBO so N copies of the same
// mesh + material draw in 1 DrawGPUIndexedPrimitives call.
//
// SDL_GPU SPIR-V convention: vertex RO SSBOs live in set 0, vertex UBOs live in set 1.
#version 450

layout(location = 0) in vec3 in_position;
layout(location = 1) in vec3 in_normal;
layout(location = 2) in vec2 in_uv;
layout(location = 3) in vec4 in_color;

struct InstanceData {
    mat4 model;
    vec4 tint;
};

layout(std430, set = 0, binding = 0) readonly buffer InstancesBuf {
    InstanceData instances[];
};

layout(set = 1, binding = 0) uniform UBO {
    mat4 view_proj;
    mat4 model; // unused; preserves identical _Uniform byte size with world.vert
    vec4 tint;  // x = base first_instance offset (portable across Vulkan & Metal)
};

layout(location = 0) out vec2 frag_uv;
layout(location = 1) out vec4 frag_color;
layout(location = 2) out vec3 frag_normal;
layout(location = 3) out vec3 frag_world_pos;

void main() {
    uint idx = uint(tint.x + 0.5) + uint(gl_InstanceIndex);
    mat4 inst_model = instances[idx].model;
    vec4 inst_tint  = instances[idx].tint;

    vec4 world = inst_model * vec4(in_position, 1.0);
    gl_Position = view_proj * world;
    frag_uv     = in_uv;
    frag_color  = in_color * inst_tint;

    // Signed cofactor normal matrix preserves normal perpendicularity under non-uniform
    // scale and outward orientation on mirrored negative-scale meshes.
    vec3 m0 = inst_model[0].xyz;
    vec3 m1 = inst_model[1].xyz;
    vec3 m2 = inst_model[2].xyz;
    vec3 c0 = cross(m1, m2);
    float det_sign = (dot(m0, c0) < 0.0) ? -1.0 : 1.0;
    mat3 normal_mat = mat3(c0, cross(m2, m0), cross(m0, m1));
    frag_normal = (normal_mat * in_normal) * det_sign;
    frag_world_pos = world.xyz;
}
