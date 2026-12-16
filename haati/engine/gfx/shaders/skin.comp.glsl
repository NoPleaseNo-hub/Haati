// GPU skinning: one thread per vertex. Reads the bind-pose vertex and its four
// joint indices and weights, blends the skinning matrix once, computes one 3x3
// cofactor normal matrix, and writes into the shared posed vertex SSBO pool at
// `out_vertex_offset + i`.
//
// SDL_GPU SPIR-V convention for compute: set 0 = read-only storage buffers,
// set 1 = read-write storage buffers, set 2 = uniform buffers.
#version 450

layout(local_size_x = 64, local_size_y = 1, local_size_z = 1) in;

layout(std430, set = 0, binding = 0) readonly buffer Bind    { uint bind[]; };
layout(std430, set = 0, binding = 1) readonly buffer Skin    { uint skin[]; };
layout(std430, set = 0, binding = 2) readonly buffer Palette { mat4 palette[]; };
layout(std430, set = 1, binding = 0) buffer Out              { uint posed[]; };

layout(set = 2, binding = 0) uniform Params {
    uint vertex_count;
    uint joint_count;
    uint palette_offset;
    uint out_vertex_offset;
};

const uint VERTEX_WORDS = 9; // 3 position + 3 normal + 2 uv + 1 packed color
const uint SKIN_WORDS   = 6; // 2 words of u16 joints + 4 weights

void main() {
    uint i = gl_GlobalInvocationID.x;
    if (i >= vertex_count) return;

    uint vb = i * VERTEX_WORDS;
    vec3 p = vec3(uintBitsToFloat(bind[vb + 0]), uintBitsToFloat(bind[vb + 1]), uintBitsToFloat(bind[vb + 2]));
    vec3 n = vec3(uintBitsToFloat(bind[vb + 3]), uintBitsToFloat(bind[vb + 4]), uintBitsToFloat(bind[vb + 5]));

    uint sb = i * SKIN_WORDS;
    uint j01 = skin[sb + 0];
    uint j23 = skin[sb + 1];
    uint joints[4] = uint[4](j01 & 0xFFFFu, j01 >> 16, j23 & 0xFFFFu, j23 >> 16);

    mat4 skin_m = mat4(0.0);
    float total = 0.0;
    for (uint k = 0; k < 4; k++) {
        float w = uintBitsToFloat(skin[sb + 2 + k]);
        if (w <= 0.0 || joints[k] >= joint_count) continue;
        skin_m += w * palette[palette_offset + joints[k]];
        total += w;
    }

    // No usable weight keeps the bind pose rather than collapsing to the origin.
    if (total > 0.0) {
        skin_m *= (1.0 / total);
        p = (skin_m * vec4(p, 1.0)).xyz;
        vec3 m0 = skin_m[0].xyz;
        vec3 m1 = skin_m[1].xyz;
        vec3 m2 = skin_m[2].xyz;
        vec3 c0 = cross(m1, m2);
        float det_sign = (dot(m0, c0) < 0.0) ? -1.0 : 1.0;
        mat3 nmat = mat3(c0, cross(m2, m0), cross(m0, m1));
        vec3 nrm = (nmat * n) * det_sign;
        float nlen = length(nrm);
        n = nlen > 1e-6 ? (nrm / nlen) : n;
    }

    uint ob = (out_vertex_offset + i) * VERTEX_WORDS;
    posed[ob + 0] = floatBitsToUint(p.x);
    posed[ob + 1] = floatBitsToUint(p.y);
    posed[ob + 2] = floatBitsToUint(p.z);
    posed[ob + 3] = floatBitsToUint(n.x);
    posed[ob + 4] = floatBitsToUint(n.y);
    posed[ob + 5] = floatBitsToUint(n.z);
    posed[ob + 6] = bind[vb + 6];
    posed[ob + 7] = bind[vb + 7];
    posed[ob + 8] = bind[vb + 8];
}
