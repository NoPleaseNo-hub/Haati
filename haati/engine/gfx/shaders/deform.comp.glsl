// GPU Soft Deformer & Steel-Beam Nonlinear Bender: one thread per vertex.
// Reads immutable rest vertices (`rest[]`) + up to 16 `Deform_Stamp_GPU` structs
// (`stamp_data[]`), evaluates radial Dent/Bulge/Ripple/Twist + nonlinear Hermite
// `Bend_Beam` (matching SDF inverse-warp), computes analytical finite-difference
// tangent normals, and writes `Vertex` words directly into the cycling output VBO.
//
// SDL_GPU SPIR-V compute convention:
//   set = 0: readonly storage buffers (`rest`, `stamp_data`)
//   set = 1: read-write storage buffers (`out_v`)
//   set = 2: uniform buffers (`Params`)
#version 450

layout(local_size_x = 64, local_size_y = 1, local_size_z = 1) in;

layout(std430, set = 0, binding = 0) readonly buffer RestVerts { uint rest[]; };
layout(std430, set = 0, binding = 1) readonly buffer Stamps    { vec4 stamp_data[]; };
layout(std430, set = 1, binding = 0) buffer OutVerts           { uint out_v[]; };

layout(set = 2, binding = 0) uniform Params {
    uint vertex_count;
    uint stamp_count;
    uint flags;
    uint _pad;
};

const uint VERTEX_WORDS = 9u;
const uint MAX_STAMPS   = 32u;
const float PI          = 3.14159265;

vec3 safe_norm(vec3 v, vec3 fb) {
    float l2 = dot(v, v);
    return l2 > 1e-8 ? v * inversesqrt(l2) : fb;
}

vec3 rodrigues_rot(vec3 v, vec3 axis, float ang) {
    if (abs(ang) < 1e-6) return v;
    float c = cos(ang);
    float s = sin(ang);
    return v * c + cross(axis, v) * s + axis * (dot(axis, v) * (1.0 - c));
}

float bend_smoothstep(float u) {
    float t = clamp(u, 0.0, 1.0);
    return t * t * (3.0 - 2.0 * t);
}

void tangent_basis(vec3 n, out vec3 tu, out vec3 tv) {
    vec3 up = abs(n.y) < 0.9 ? vec3(0.0, 1.0, 0.0) : vec3(1.0, 0.0, 0.0);
    tu = safe_norm(cross(up, n), vec3(1.0, 0.0, 0.0));
    tv = safe_norm(cross(n, tu), vec3(0.0, 0.0, 1.0));
}

vec3 eval_deform_pos(vec3 p0, uint sc, out float out_strain) {
    vec3 cur = p0;
    float strain = 0.0;
    uint cnt = min(sc, MAX_STAMPS);
    for (uint si = 0u; si < cnt; si++) {
        vec4 pr = stamp_data[si * 4u + 0u];
        vec4 nd = stamp_data[si * 4u + 1u];
        vec4 bm = stamp_data[si * 4u + 2u];
        vec4 ap = stamp_data[si * 4u + 3u];

        vec3 st_pos  = pr.xyz;
        float rad    = max(pr.w, 0.15);
        vec3 st_nrm  = nd.xyz;
        float total_d = nd.w;
        if (abs(total_d) < 1e-5) continue;

        int mode = int(bm.w + 0.5);
        if (mode == 4) {
            // .Bend_Beam
            vec3 b_ax = abs(dot(bm.xyz, bm.xyz)) > 1e-6 ? normalize(bm.xyz) :
                        (abs(st_nrm.y) < 0.9 ? vec3(0.0, 1.0, 0.0) : vec3(1.0, 0.0, 0.0));
            vec3 b_dir_raw = (-st_nrm) - b_ax * dot(-st_nrm, b_ax);
            vec3 b_dir_fb  = cross(b_ax, abs(b_ax.z) < 0.9 ? vec3(0.0, 0.0, 1.0) : vec3(1.0, 0.0, 0.0));
            vec3 b_dir     = safe_norm(b_dir_raw, safe_norm(b_dir_fb, vec3(0.0, 0.0, 1.0)));
            vec3 h_rot     = cross(b_ax, b_dir);
            if (dot(h_rot, h_rot) > 0.25) {
                h_rot = normalize(h_rot);
                float max_ang = clamp(total_d / rad, -2.60, 2.60);
                vec3 rel = cur - st_pos;
                float s = dot(rel, b_ax);
                if (s > 0.0 && abs(max_ang) > 1e-5) {
                    float u = clamp(s / rad, 0.0, 1.0);
                    float ang = max_ang * bend_smoothstep(u);
                    cur = st_pos + rodrigues_rot(rel, h_rot, ang);
                    if (u > 0.0 && u < 1.0) {
                        strain = max(strain, clamp(4.0 * u * (1.0 - u) * (abs(max_ang) / 0.55), 0.0, 1.0));
                    } else if (u >= 1.0 && abs(max_ang) > 0.55) {
                        strain = max(strain, clamp(abs(max_ang) * 0.25, 0.0, 0.30));
                    }
                }
            }
            continue;
        }

        vec3 rel = p0 - st_pos;
        float r2 = dot(rel, rel);
        if (r2 >= rad * rad) continue;

        float r = sqrt(r2);
        float q = r / rad;
        float omq2 = 1.0 - q * q;
        float w = omq2 * omq2;

        if (mode == 0) {
            float rim_bulge = 0.22 * sin(q * PI) * w;
            vec3 tang = rel - st_nrm * dot(rel, st_nrm);
            vec3 t_dir = safe_norm(tang, vec3(0.0));
            cur += (-st_nrm * (total_d * w)) + t_dir * (total_d * rim_bulge);
        } else if (mode == 1) {
            cur += st_nrm * (total_d * w);
        } else if (mode == 2) {
            float wave = cos(q * PI * 3.0 - ap.x * 8.0) * w;
            cur += st_nrm * (total_d * wave);
        } else if (mode == 3) {
            vec3 swirl = cross(st_nrm, rel);
            cur += swirl * (total_d * w * 1.35 / rad);
        }
        strain = max(strain, clamp((abs(total_d) * w) / max(rad * 0.35, 0.08), 0.0, 1.0));
    }
    out_strain = strain;
    return cur;
}

vec4 heatmap_color(float s) {
    float t = clamp(s, 0.0, 1.0);
    float r = 0.0, g = 0.0, b = 0.0;
    if (t < 0.25) {
        float k = t / 0.25;
        r = 0.10 * (1.0 - k); g = 0.25 + 0.75 * k; b = 0.95;
    } else if (t < 0.50) {
        float k = (t - 0.25) / 0.25;
        r = 0.0; g = 1.0; b = 0.95 * (1.0 - k) + 0.15 * k;
    } else if (t < 0.75) {
        float k = (t - 0.50) / 0.25;
        r = k; g = 1.0; b = 0.15 * (1.0 - k);
    } else {
        float k = (t - 0.75) / 0.25;
        r = 1.0; g = 1.0 - 0.85 * k; b = 0.08 * k;
    }
    return vec4(r, g, b, 1.0);
}

uint pack_rgba8(vec4 c) {
    uint r = uint(clamp(c.r * 255.0 + 0.5, 0.0, 255.0));
    uint g = uint(clamp(c.g * 255.0 + 0.5, 0.0, 255.0));
    uint b = uint(clamp(c.b * 255.0 + 0.5, 0.0, 255.0));
    uint a = uint(clamp(c.a * 255.0 + 0.5, 0.0, 255.0));
    return r | (g << 8u) | (b << 16u) | (a << 24u);
}

void main() {
    uint i = gl_GlobalInvocationID.x;
    if (i >= vertex_count) return;

    uint vb = i * VERTEX_WORDS;
    vec3 p0 = vec3(uintBitsToFloat(rest[vb + 0u]), uintBitsToFloat(rest[vb + 1u]), uintBitsToFloat(rest[vb + 2u]));
    vec3 n0 = safe_norm(vec3(uintBitsToFloat(rest[vb + 3u]), uintBitsToFloat(rest[vb + 4u]), uintBitsToFloat(rest[vb + 5u])), vec3(0.0, 1.0, 0.0));

    float strain = 0.0;
    vec3 p1 = eval_deform_pos(p0, stamp_count, strain);
    vec3 dp = p1 - p0;
    vec3 n1 = n0;
    if (dot(dp, dp) > 1e-10) {
        float eps = 0.04;
        vec3 tu, tv;
        tangent_basis(n0, tu, tv);
        float s_dummy;
        vec3 pu = eval_deform_pos(p0 + tu * eps, stamp_count, s_dummy) - (p0 + tu * eps);
        vec3 pv = eval_deform_pos(p0 + tv * eps, stamp_count, s_dummy) - (p0 + tv * eps);
        vec3 du = tu + (pu - dp) * (1.0 / eps);
        vec3 dv = tv + (pv - dp) * (1.0 / eps);
        // `tangent_basis(n0, tu, tv)` is strictly right-handed (`cross(tu, tv) == +n0`), so `cross(du, dv)`
        // preserves exact outward orientation even for >90-degree beam bends (never flip by `dot(np, n0)`).
        vec3 np = cross(du, dv);
        if (dot(np, np) > 1e-6) {
            n1 = normalize(np);
        }
    }

    uint col = rest[vb + 8u];
    if ((flags & 1u) != 0u) {
        col = pack_rgba8(heatmap_color(strain));
    } else if (strain > 0.02) {
        float darken = clamp(1.0 - strain * 0.28, 0.65, 1.0);
        vec4 c = vec4(
            float((col      ) & 0xFFu) / 255.0 * darken,
            float((col >>  8) & 0xFFu) / 255.0 * darken,
            float((col >> 16) & 0xFFu) / 255.0 * darken,
            float((col >> 24) & 0xFFu) / 255.0
        );
        col = pack_rgba8(c);
    }

    out_v[vb + 0u] = floatBitsToUint(p1.x);
    out_v[vb + 1u] = floatBitsToUint(p1.y);
    out_v[vb + 2u] = floatBitsToUint(p1.z);
    out_v[vb + 3u] = floatBitsToUint(n1.x);
    out_v[vb + 4u] = floatBitsToUint(n1.y);
    out_v[vb + 5u] = floatBitsToUint(n1.z);
    out_v[vb + 6u] = rest[vb + 6u];
    out_v[vb + 7u] = rest[vb + 7u];
    out_v[vb + 8u] = col;
}
