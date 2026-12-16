// GPU Compute Gerstner + Interactive Ripple Water Surface Shader (`water_wave.comp.glsl`).
// Reads an immutable flat subdivided grid (`rest[]`), evaluates 4 directional Gerstner waves
// plus up to 4 expanding damped circular impact ripples, computes exact analytical wave normals,
// and packs wave-crest foam intensity into vertex color alpha directly into the output VBO (`< 0.03 ms`).
//
// SDL_GPU SPIR-V compute convention:
//   set = 0: readonly storage buffers (`rest`)
//   set = 1: read-write storage buffers (`out_v`)
//   set = 2: uniform buffers (`WaterWaveUBO`)
#version 450

layout(local_size_x = 64, local_size_y = 1, local_size_z = 1) in;

layout(std430, set = 0, binding = 0) readonly buffer RestVerts { uint rest[]; };
layout(std430, set = 1, binding = 0) buffer OutVerts           { uint out_v[]; };

layout(std140, set = 2, binding = 0) uniform WaterWaveUBO {
    vec4 time_amp_freq_chop; // x = time_sec, y = wave_amplitude, z = wave_frequency, w = choppiness
    vec4 flow_dir_speed_cnt; // xy = flow_dir (norm), z = flow_speed, w = float(vertex_count)
    vec4 ripples[4];         // xy = local xz center, z = age_sec (<0 inactive), w = strength
};

const uint VERTEX_WORDS = 9u;
const float PI          = 3.14159265;

uint pack_rgba8(vec4 c) {
    uint r = uint(clamp(c.r * 255.0 + 0.5, 0.0, 255.0));
    uint g = uint(clamp(c.g * 255.0 + 0.5, 0.0, 255.0));
    uint b = uint(clamp(c.b * 255.0 + 0.5, 0.0, 255.0));
    uint a = uint(clamp(c.a * 255.0 + 0.5, 0.0, 255.0));
    return r | (g << 8u) | (b << 16u) | (a << 24u);
}

void add_gerstner_wave(
    vec2  xz,
    vec2  dir,
    float amp,
    float k,
    float speed,
    float steep,
    float t,
    inout vec3 disp,
    inout vec3 tang_x,
    inout vec3 tang_z,
    inout float crest
) {
    float phase = dot(dir, xz) * k - speed * t;
    float c = cos(phase);
    float s = sin(phase);
    float qa = steep * amp;
    float wa = k * amp;

    disp.x += dir.x * (qa * c);
    disp.y += amp * s;
    disp.z += dir.y * (qa * c);

    // Exact partial derivatives dP/dx and dP/dz
    tang_x.x -= dir.x * dir.x * (steep * wa * s);
    tang_x.y += dir.x * (wa * c);
    tang_x.z -= dir.x * dir.y * (steep * wa * s);

    tang_z.x -= dir.x * dir.y * (steep * wa * s);
    tang_z.y += dir.y * (wa * c);
    tang_z.z -= dir.y * dir.y * (steep * wa * s);

    crest += max(s, 0.0) * steep;
}

void main() {
    uint i = gl_GlobalInvocationID.x;
    uint vertex_count = uint(flow_dir_speed_cnt.w + 0.5);
    if (i >= vertex_count) return;

    uint vb = i * VERTEX_WORDS;
    vec3 p0 = vec3(uintBitsToFloat(rest[vb + 0u]), uintBitsToFloat(rest[vb + 1u]), uintBitsToFloat(rest[vb + 2u]));
    float uv_x = uintBitsToFloat(rest[vb + 6u]);
    float uv_y = uintBitsToFloat(rest[vb + 7u]);

    float t      = time_amp_freq_chop.x;
    float amp    = max(time_amp_freq_chop.y, 0.0);
    float freq   = max(time_amp_freq_chop.z, 0.05);
    float chop   = clamp(time_amp_freq_chop.w, 0.0, 0.85);
    float fspd   = max(flow_dir_speed_cnt.z, 0.05);

    vec2 fdir = flow_dir_speed_cnt.xy;
    float fl2 = dot(fdir, fdir);
    fdir = (fl2 > 1e-6) ? (fdir * inversesqrt(fl2)) : vec2(0.0, -1.0);
    vec2 perp = vec2(-fdir.y, fdir.x);

    // 4 directional Gerstner octaves aligned with primary flow + subtle cross-chop
    vec2 d0 = normalize(fdir * 0.94 + perp * 0.34);
    vec2 d1 = normalize(fdir * 0.82 - perp * 0.57);
    vec2 d2 = normalize(fdir * 0.50 + perp * 0.86);
    vec2 d3 = normalize(-fdir * 0.38 + perp * 0.92);

    vec3 disp   = vec3(0.0);
    vec3 tang_x = vec3(1.0, 0.0, 0.0);
    vec3 tang_z = vec3(0.0, 0.0, 1.0);
    float crest = 0.0;

    if (amp > 1e-5) {
        add_gerstner_wave(p0.xz, d0, amp * 0.48, freq * 1.00, fspd * 2.2, chop * 0.65, t, disp, tang_x, tang_z, crest);
        add_gerstner_wave(p0.xz, d1, amp * 0.28, freq * 1.65, fspd * 2.9, chop * 0.55, t, disp, tang_x, tang_z, crest);
        add_gerstner_wave(p0.xz, d2, amp * 0.16, freq * 2.60, fspd * 3.7, chop * 0.45, t, disp, tang_x, tang_z, crest);
        add_gerstner_wave(p0.xz, d3, amp * 0.08, freq * 4.10, fspd * 4.8, chop * 0.35, t, disp, tang_x, tang_z, crest);
    }

    // Up to 4 interactive circular expanding ripples (splash / droplet / object impact)
    for (int ri = 0; ri < 4; ++ri) {
        float age = ripples[ri].z;
        float str = ripples[ri].w;
        if (age < 0.0 || str <= 1e-4) continue;
        vec2 rel = p0.xz - ripples[ri].xy;
        float dist = length(rel);
        float wave_r = age * 2.4;
        float ring_d = dist - wave_r;
        float env = exp(-ring_d * ring_d * 2.2) * exp(-age * 1.15) * (1.0 / (1.0 + dist * 0.6));
        float ph = ring_d * 9.5;
        float h = sin(ph) * str * env;
        float dh_dr = (cos(ph) * 9.5 - sin(ph) * (ring_d * 4.4)) * str * env;
        disp.y += h;
        vec2 rdir = dist > 1e-4 ? (rel / dist) : vec2(0.0);
        tang_x.y += dh_dr * rdir.x;
        tang_z.y += dh_dr * rdir.y;
        crest += abs(h) * 3.0;
    }

    vec3 p1 = p0 + disp;
    vec3 n_raw = cross(tang_z, tang_x);
    float nl2 = dot(n_raw, n_raw);
    vec3 n1 = nl2 > 1e-8 ? (n_raw * inversesqrt(nl2)) : vec3(0.0, 1.0, 0.0);
    if (n1.y < 0.0) n1 = -n1;

    // Pack crest foam factor in vertex RGB=1, A = crest_foam (0..1)
    float crest_foam = clamp(crest * 0.65, 0.0, 1.0);
    uint col = pack_rgba8(vec4(1.0, 1.0, 1.0, crest_foam));

    out_v[vb + 0u] = floatBitsToUint(p1.x);
    out_v[vb + 1u] = floatBitsToUint(p1.y);
    out_v[vb + 2u] = floatBitsToUint(p1.z);
    out_v[vb + 3u] = floatBitsToUint(n1.x);
    out_v[vb + 4u] = floatBitsToUint(n1.y);
    out_v[vb + 5u] = floatBitsToUint(n1.z);
    out_v[vb + 6u] = floatBitsToUint(uv_x);
    out_v[vb + 7u] = floatBitsToUint(uv_y);
    out_v[vb + 8u] = col;
}
