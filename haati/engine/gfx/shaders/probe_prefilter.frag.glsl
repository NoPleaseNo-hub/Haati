// Cross-face seamless cubemap atlas prefilter shader for Dynamic Reflection Probes.
// Pairs with `postfx.vert.glsl` (`frag_uv` spans [0..1] across 6 side-by-side faces).
//   - Pass 0 (src_mip = 0): convolves Mip 0 (64x64) -> Mip 1 (32x32) glossy GGX lobe
//   - Pass 1 (src_mip = 1): convolves Mip 1 (32x32) -> Mip 2 (16x16) diffuse irradiance
#version 450

layout(location = 0) in vec2 frag_uv;

layout(set = 2, binding = 0) uniform sampler2D u_probe_atlas;

layout(set = 3, binding = 0) uniform ProbePrefilterUBO {
    vec4 params; // x = slot (0..63), y = src_mip (0 or 1), z = cone_spread, w = 1.0 / 2048.0
};

layout(location = 0) out vec4 out_color;

vec3 probe_face_uv_to_dir(int face, vec2 uv) {
    float s = uv.x * 2.0 - 1.0;
    float t = 1.0 - uv.y * 2.0;
    if (face == 0) return normalize(vec3( 1.0,  t,  s)); // +X
    if (face == 1) return normalize(vec3(-1.0,  t, -s)); // -X
    if (face == 2) return normalize(vec3( s,  1.0,  t)); // +Y
    if (face == 3) return normalize(vec3( s, -1.0, -t)); // -Y
    if (face == 4) return normalize(vec3(-s,  t,  1.0)); // +Z
    return                normalize(vec3( s,  t, -1.0)); // -Z
}

vec2 probe_atlas_uv_for_dir(int slot, int mip, vec3 dir) {
    float ax = abs(dir.x);
    float ay = abs(dir.y);
    float az = abs(dir.z);
    int face;
    vec2 fuv;
    if (ax >= ay && ax >= az) {
        if (dir.x >= 0.0) {
            face = 0;
            fuv = vec2(0.5 + 0.5 * (dir.z / max(ax, 1e-6)), 0.5 - 0.5 * (dir.y / max(ax, 1e-6)));
        } else {
            face = 1;
            fuv = vec2(0.5 - 0.5 * (dir.z / max(ax, 1e-6)), 0.5 - 0.5 * (dir.y / max(ax, 1e-6)));
        }
    } else if (ay >= az) {
        if (dir.y >= 0.0) {
            face = 2;
            fuv = vec2(0.5 + 0.5 * (dir.x / max(ay, 1e-6)), 0.5 - 0.5 * (dir.z / max(ay, 1e-6)));
        } else {
            face = 3;
            fuv = vec2(0.5 + 0.5 * (dir.x / max(ay, 1e-6)), 0.5 + 0.5 * (dir.z / max(ay, 1e-6)));
        }
    } else {
        if (dir.z >= 0.0) {
            face = 4;
            fuv = vec2(0.5 - 0.5 * (dir.x / max(az, 1e-6)), 0.5 - 0.5 * (dir.y / max(az, 1e-6)));
        } else {
            face = 5;
            fuv = vec2(0.5 + 0.5 * (dir.x / max(az, 1e-6)), 0.5 - 0.5 * (dir.y / max(az, 1e-6)));
        }
    }
    float face_px = mip == 0 ? 64.0 : (mip == 1 ? 32.0 : 16.0);
    float pad = 0.5 / face_px;
    fuv = clamp(fuv, vec2(pad), vec2(1.0 - pad));
    int col = (slot % 4) * 6 + face;
    int row = slot / 4;
    vec2 org = vec2(0.0);
    if (mip == 1) {
        org = vec2(0.0, 1024.0);
    } else if (mip == 2) {
        org = vec2(768.0, 1024.0);
    }
    return (org + (vec2(float(col), float(row)) + fuv) * face_px) * params.w;
}

void main() {
    int slot = clamp(int(round(params.x)), 0, 63);
    int src_mip = clamp(int(round(params.y)), 0, 1);

    int face = clamp(int(floor(frag_uv.x * 6.0)), 0, 5);
    vec2 face_uv = vec2(fract(frag_uv.x * 6.0), frag_uv.y);
    vec3 N = probe_face_uv_to_dir(face, face_uv);

    vec3 up_ref = abs(N.y) < 0.999 ? vec3(0.0, 1.0, 0.0) : vec3(1.0, 0.0, 0.0);
    vec3 T = normalize(cross(up_ref, N));
    vec3 B = cross(N, T);

    const float GOLDEN_ANGLE = 2.39996323;
    vec3 acc = vec3(0.0);
    float w_sum = 0.0;

    if (src_mip == 0) {
        // Glossy prefilter: 16-tap Fibonacci cone around N across all 6 faces
        float cos_outer = clamp(1.0 - params.z, 0.25, 0.98);
        for (int i = 0; i < 16; ++i) {
            float u = (float(i) + 0.5) / 16.0;
            float cos_t = sqrt(mix(1.0, cos_outer, u));
            float sin_t = sqrt(max(1.0 - cos_t * cos_t, 0.0));
            float phi = float(i) * GOLDEN_ANGLE;
            vec3 L = normalize(T * (cos(phi) * sin_t) + B * (sin(phi) * sin_t) + N * cos_t);
            vec2 uv = probe_atlas_uv_for_dir(slot, 0, L);
            vec3 c = textureLod(u_probe_atlas, uv, 0.0).rgb;
            acc += c * cos_t;
            w_sum += cos_t;
        }
    } else {
        // Diffuse hemisphere irradiance: 32-tap cosine-weighted Fibonacci hemisphere
        for (int i = 0; i < 32; ++i) {
            float u = (float(i) + 0.5) / 32.0;
            float cos_t = sqrt(max(1.0 - u, 0.0));
            float sin_t = sqrt(u);
            float phi = float(i) * GOLDEN_ANGLE;
            vec3 L = normalize(T * (cos(phi) * sin_t) + B * (sin(phi) * sin_t) + N * cos_t);
            vec2 uv = probe_atlas_uv_for_dir(slot, 1, L);
            vec3 c = textureLod(u_probe_atlas, uv, 0.0).rgb;
            acc += c;
            w_sum += 1.0;
        }
    }

    out_color = vec4(max(acc / max(w_sum, 1e-4), vec3(0.0)), 1.0);
}
