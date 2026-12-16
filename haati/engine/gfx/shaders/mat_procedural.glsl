// GPU-Native Procedural Pattern, Noise & Triplanar Library for Haati Material Studio.
// Replaces the legacy 128x128 CPU texture baker + GLSL checkerboard stub with
// resolution-independent, real-time procedural evaluation in linear color space.
#ifndef HAATI_MAT_PROCEDURAL_GLSL
#define HAATI_MAT_PROCEDURAL_GLSL

float mat_hash21(ivec2 p, uint seed) {
    uint h = uint(p.x) * 374761393u + uint(p.y) * 668265263u + seed * 1442695041u;
    h = (h ^ (h >> 13u)) * 1274126177u;
    h = h ^ (h >> 16u);
    return float(h & 0xFFFFu) / 65535.0;
}

float mat_vnoise2d(vec2 p, uint seed) {
    ivec2 ip = ivec2(floor(p));
    vec2 f = fract(p);
    vec2 u = f * f * (3.0 - 2.0 * f);
    float v00 = mat_hash21(ip + ivec2(0, 0), seed);
    float v10 = mat_hash21(ip + ivec2(1, 0), seed);
    float v01 = mat_hash21(ip + ivec2(0, 1), seed);
    float v11 = mat_hash21(ip + ivec2(1, 1), seed);
    return mix(mix(v00, v10, u.x), mix(v01, v11, u.x), u.y);
}

float mat_fbm2d(vec2 p, int octaves, uint seed) {
    float sum = 0.0;
    float amp = 0.5;
    float freq = 1.0;
    float norm = 0.0;
    int oct = clamp(octaves, 1, 6);
    for (int i = 0; i < oct; ++i) {
        sum += amp * mat_vnoise2d(p * freq, seed + uint(i) * 1013u);
        norm += amp;
        freq *= 2.02;
        amp *= 0.5;
    }
    return sum / max(norm, 1e-4);
}

// Returns vec3(f1_dist, edge_dist = f2 - f1, cell_hash)
vec3 mat_voronoi2d(vec2 p, uint seed) {
    ivec2 ip = ivec2(floor(p));
    float d1_sq = 1e18;
    float d2_sq = 1e18;
    float best_id = 0.5;
    for (int dy = -1; dy <= 1; ++dy) {
        for (int dx = -1; dx <= 1; ++dx) {
            ivec2 cell = ip + ivec2(dx, dy);
            vec2 pt = vec2(cell) + vec2(mat_hash21(cell, seed + 17u), mat_hash21(cell, seed + 53u));
            vec2 diff = p - pt;
            float dsq = dot(diff, diff);
            if (dsq < d1_sq) {
                d2_sq = d1_sq;
                d1_sq = dsq;
                best_id = mat_hash21(cell, seed + 99u);
            } else if (dsq < d2_sq) {
                d2_sq = dsq;
            }
        }
    }
    float d1 = sqrt(d1_sq);
    float d2 = sqrt(d2_sq);
    return vec3(d1, max(d2 - d1, 0.0), best_id);
}

// 2D Simplex Noise in [0..1] (Ashima / Gustavson)
float mat_simplex2d(vec2 v) {
    const vec4 C = vec4(0.211324865405187, 0.366025403784439, -0.577350269189626, 0.024390243902439);
    vec2 i = floor(v + dot(v, C.yy));
    vec2 x0 = v - i + dot(i, C.xx);
    vec2 i1 = (x0.x > x0.y) ? vec2(1.0, 0.0) : vec2(0.0, 1.0);
    vec4 x12 = x0.xyxy + C.xxzz;
    x12.xy -= i1;
    i = mod(i, 289.0);
    vec3 py = mod(((vec3(0.0, i1.y, 1.0) + i.y) * 34.0 + 1.0) * (vec3(0.0, i1.y, 1.0) + i.y), 289.0);
    vec3 px = py + i.x + vec3(0.0, i1.x, 1.0);
    vec3 p = mod((px * 34.0 + 1.0) * px, 289.0);
    vec3 m = max(0.5 - vec3(dot(x0, x0), dot(x12.xy, x12.xy), dot(x12.zw, x12.zw)), 0.0);
    m = m * m;
    m = m * m;
    vec3 x = 2.0 * fract(p * C.www) - 1.0;
    vec3 h = abs(x) - 0.5;
    vec3 ox = floor(x + 0.5);
    vec3 a0 = x - ox;
    m *= 1.79284291400159 - 0.85373472095314 * (a0 * a0 + h * h);
    vec3 g;
    g.x = a0.x * x0.x + h.x * x0.y;
    g.yz = a0.yz * x12.xz + h.yz * x12.yw;
    return clamp(0.5 + 0.5 * (130.0 * dot(m, g)), 0.0, 1.0);
}

// World-space triplanar texture sampling for linear data maps (blend power = sharpness, default ~4.0).
vec4 mat_triplanar_sample(sampler2D smp, vec3 world_pos, vec3 world_n, float scale, float sharpness) {
    vec3 w = pow(max(abs(world_n), vec3(1e-4)), vec3(max(sharpness, 0.5)));
    w /= max(w.x + w.y + w.z, 1e-5);
    vec4 sx = texture(smp, world_pos.yz * scale);
    vec4 sy = texture(smp, world_pos.xz * scale);
    vec4 sz = texture(smp, world_pos.xy * scale);
    return sx * w.x + sy * w.y + sz * w.z;
}

// World-space triplanar sRGB color texture sampling (linearizes each axis before blending -> linear RGBA).
vec4 mat_triplanar_sample_color(sampler2D smp, vec3 world_pos, vec3 world_n, float scale, float sharpness) {
    vec3 w = pow(max(abs(world_n), vec3(1e-4)), vec3(max(sharpness, 0.5)));
    w /= max(w.x + w.y + w.z, 1e-5);
    vec4 sx = texture(smp, world_pos.yz * scale);
    vec4 sy = texture(smp, world_pos.xz * scale);
    vec4 sz = texture(smp, world_pos.xy * scale);
    vec3 lin_x = pow(max(sx.rgb, vec3(0.0)), vec3(2.2));
    vec3 lin_y = pow(max(sy.rgb, vec3(0.0)), vec3(2.2));
    vec3 lin_z = pow(max(sz.rgb, vec3(0.0)), vec3(2.2));
    return vec4(lin_x * w.x + lin_y * w.y + lin_z * w.z, sx.a * w.x + sy.a * w.y + sz.a * w.z);
}

// Exact GPU port of all 9 Haati CSG_Proc_Texture_Pattern variants (0..8).
// Inputs `c1`, `c2` are linear RGBA colors; returns linear RGBA.
vec4 mat_proc_pattern(int pat, vec2 uv_in, float scale_in, vec4 c1, vec4 c2) {
    vec2 uv = fract(uv_in);
    float u = uv.x;
    float v = uv.y;
    float scale = max(scale_in, 0.25);
    const uint seed = 1337u;

    if (pat == 0) {
        // Glass_Frosted_Streaks
        const float thick = 0.035;
        const float frost = 0.08;
        float diag1 = u * 0.72 + v * 0.68;
        float t0 = (diag1 - 0.52) / max(thick * 2.2, 0.08);
        float t1 = (diag1 - 0.49) / max(thick * 0.55, 0.018);
        float t2 = (diag1 - 0.68) / max(thick * 0.75, 0.025);
        float t3 = (diag1 - 1.02) / max(thick * 1.4, 0.045);
        float sheen = clamp(0.22 * exp(-(t0 * t0)) + 0.30 * exp(-(t1 * t1)) + 0.18 * exp(-(t2 * t2)) + 0.10 * exp(-(t3 * t3)), 0.0, 1.0);
        float sky_grad = clamp(1.0 - v * 0.65, 0.0, 1.0);
        float border_d = min(min(u, 1.0 - u), min(v, 1.0 - v));
        float edge_refract = clamp(1.0 - border_d / max(thick * 1.15, 0.045), 0.0, 1.0);
        edge_refract *= edge_refract;
        float frost_term = (frost > 0.22) ? ((mat_fbm2d(uv * scale * 3.0, 4, seed) - 0.5) * (frost - 0.20) * 0.35) : 0.0;
        vec3 sea_green = vec3(0.148, 0.681, 0.612); // linear equivalent of (0.42, 0.84, 0.80)
        vec3 base_rgb = mix(c1.rgb, sea_green, edge_refract * 0.28 + (1.0 - sky_grad) * 0.06);
        float mix_t = clamp(sheen * 0.55 + edge_refract * 0.45 + frost_term, 0.0, 1.0);
        return vec4(max(mix(base_rgb, c2.rgb, mix_t), vec3(0.0)), clamp(c1.a + sheen * 0.18 + edge_refract * 0.90 + abs(frost_term) * 0.10, 0.08, 0.78));
    }
    if (pat == 1) {
        // Glass_Wired_Reinforced
        const float thick = 0.045;
        float du = abs(fract((u + v) * scale) - 0.5);
        float dv = abs(fract((u - v + 10.0) * scale) - 0.5);
        float wire_d = min(du, dv);
        float is_wire = clamp(1.0 - wire_d / max(thick, 0.02), 0.0, 1.0);
        float diag = fract(u + v * 0.8);
        float tg = (diag - 0.38) / 0.05;
        float glint = 0.45 * exp(-(tg * tg));
        return vec4(mix(c1.rgb + vec3(glint), c2.rgb, is_wire), clamp(mix(c1.a + glint * 0.35, c2.a, is_wire), 0.12, 0.98));
    }
    if (pat == 2) {
        // Sheet_Ice_Crystalline
        const float thick = 0.06;
        const float frost = 0.35;
        vec3 vor = mat_voronoi2d(uv * scale, seed);
        float vein = clamp(1.0 - vor.y / max(thick * 1.4, 0.03), 0.0, 1.0);
        float n_val = mat_fbm2d(uv * scale * 2.5, 4, seed + 7u);
        float facet_tint = (vor.z - 0.5) * 0.18 + (n_val - 0.5) * frost * 0.30;
        return vec4(max(mix(c1.rgb + vec3(facet_tint), c2.rgb, vein), vec3(0.0)), clamp(c1.a + vein * 0.42 + facet_tint * 0.25, 0.15, 0.95));
    }
    if (pat == 3) {
        // Concrete_Pitted
        const float frost = 0.45;
        float n_base = mat_fbm2d(uv * scale, 4, seed);
        float n_fine = mat_vnoise2d(uv * scale * 6.0, seed + 31u);
        float pit = (n_fine < 0.16) ? ((0.16 - n_fine) * 3.5 * frost) : 0.0;
        float t_val = clamp((n_base - 0.5) * frost * 1.6 + 0.5 - pit, 0.0, 1.0);
        return mix(c2, c1, t_val);
    }
    if (pat == 4) {
        // Brick_Masonry
        const float thick = 0.07;
        const float frost = 0.25;
        float rows_y = v * scale * 2.0;
        int row_i = int(floor(rows_y));
        float brick_v = rows_y - float(row_i);
        float offset_u = float(row_i & 1) * 0.5;
        float cols_x = u * scale + offset_u;
        int col_i = int(floor(cols_x));
        float brick_u = cols_x - float(col_i);
        float mortar_u = min(brick_u, 1.0 - brick_u);
        float mortar_v = min(brick_v, 1.0 - brick_v) * 0.5;
        float fw = max(max(fwidth(uv_in.x * scale), fwidth(uv_in.y * scale * 2.0)) * 0.5, 1e-4);
        float edge_m = smoothstep(thick * 0.5 - fw, thick * 0.5 + fw, min(mortar_u, mortar_v));
        float b_var = (mat_hash21(ivec2(col_i, row_i), seed) - 0.5) * 0.22;
        float grit = (mat_fbm2d(uv * scale * 3.0, 3, seed) - 0.5) * frost * 0.35;
        vec4 brick_col = vec4(max(c1.rgb * (1.0 + b_var + grit), vec3(0.0)), c1.a);
        return mix(c2, brick_col, edge_m);
    }
    if (pat == 5) {
        // Brushed_Metal_Panel
        const float thick = 0.04;
        const float frost = 0.25;
        float aniso = mat_fbm2d(vec2(u * scale * 0.5, v * scale * 18.0), 3, seed);
        float spec = 0.14 * sin((u + v * 0.35) * 6.2831853);
        float border_d = min(min(u, 1.0 - u), min(v, 1.0 - v));
        float fw = max(max(fwidth(uv_in.x), fwidth(uv_in.y)) * 0.75, 1e-4);
        float panel_m = smoothstep(thick * 0.45 - fw, thick * 0.45 + fw, border_d);
        float delta = (aniso - 0.5) * frost * 0.45 + spec;
        vec4 metal_col = vec4(max(c1.rgb * (1.0 + delta), vec3(0.0)), c1.a);
        return mix(c2, metal_col, panel_m);
    }
    if (pat == 6) {
        // Voronoi_Cracks
        const float thick = 0.06;
        const float frost = 0.25;
        vec3 vor = mat_voronoi2d(uv * scale, seed);
        float crack = clamp(1.0 - vor.y / max(thick, 0.015), 0.0, 1.0);
        float shade = (vor.z - 0.5) * frost * 0.35;
        return mix(vec4(max(c1.rgb * (1.0 + shade), vec3(0.0)), c1.a), c2, crack);
    }
    if (pat == 7) {
        // Gradient_Ramp_2D
        return mix(c1, c2, clamp(u, 0.0, 1.0));
    }
    // pat == 8: UV_Checker_Grid (default)
    vec2 cell = floor(uv * scale);
    float chk = mod(cell.x + cell.y, 2.0);
    return mix(c1, c2, chk);
}
#endif
