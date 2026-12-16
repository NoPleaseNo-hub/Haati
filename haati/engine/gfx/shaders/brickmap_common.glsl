// Shared 3-level u64 bitmask World Brickmap types, constants, bit helpers, and DDA traversal.
// Define `BM_INCLUDE_TRACE_HELPERS` before including (AFTER declaring `bm_super`, `bm_grid`,
// `bm_geom`, `bm_rad`, `bm_origin_voxel`, `bm_info`) to enable shared DDA & visibility procs.

#ifndef BM_TYPES_DEFINED
#define BM_TYPES_DEFINED

struct BrickGeom {
    uvec4 occ_coord;    // x = occ_lo, y = occ_hi, z = (bx & 0xFFFF) | ((by & 0xFFFF) << 16), w = bz
    vec4  albedo_rough; // rgb = linear surface albedo, w = roughness
    vec4  emissive_pad; // rgb = linear HDR emission, w = emissive flag
};

struct BrickRad {
    uvec2 face_rad[6];  // +X, -X, +Y, -Y, +Z, -Z: fp16-packed (rg, ba) via packHalf2x16
};

struct LumenEmitter {
    vec4 pos_radius; // xyz = world pos, w = influence range (m)
    vec4 rad_kind;   // rgb = linear HDR emission, w = physical source radius (m)
};

uvec2 pack_face_rad(vec4 fr) {
    return uvec2(packHalf2x16(fr.rg), packHalf2x16(fr.ba));
}

vec4 unpack_face_rad(uvec2 p) {
    return vec4(unpackHalf2x16(p.x), unpackHalf2x16(p.y));
}

const ivec3 BM_VOX_DIM   = ivec3(512, 256, 512);
const ivec3 BM_BRICK_DIM = ivec3(128, 64, 128);
const ivec3 BM_SUPER_DIM = ivec3(32, 16, 32);

const vec3 BM_FACE_N[6] = vec3[6](
    vec3( 1.0,  0.0,  0.0),
    vec3(-1.0,  0.0,  0.0),
    vec3( 0.0,  1.0,  0.0),
    vec3( 0.0, -1.0,  0.0),
    vec3( 0.0,  0.0,  1.0),
    vec3( 0.0,  0.0, -1.0)
);

const ivec3 FACE_N_I[6] = ivec3[6](
    ivec3( 1,  0,  0),
    ivec3(-1,  0,  0),
    ivec3( 0,  1,  0),
    ivec3( 0, -1,  0),
    ivec3( 0,  0,  1),
    ivec3( 0,  0, -1)
);

bool brick_bit_is_set(uvec2 occ, int bit) {
    return (bit < 32) ? (((occ.x >> uint(bit)) & 1u) != 0u) : (((occ.y >> uint(bit - 32)) & 1u) != 0u);
}

uvec2 compute_exposed_mask(uvec2 occ, uvec2 nb, int f) {
    uvec2 nb_solid;
    if (f == 0) { // +X
        nb_solid = ((occ >> 1u) & uvec2(0x77777777u)) | ((nb & uvec2(0x11111111u)) << 3u);
    } else if (f == 1) { // -X
        nb_solid = ((occ << 1u) & uvec2(0xEEEEEEEEu)) | ((nb & uvec2(0x88888888u)) >> 3u);
    } else if (f == 2) { // +Y
        nb_solid = ((occ >> 4u) & uvec2(0x0FFF0FFFu)) | ((nb & uvec2(0x000F000Fu)) << 12u);
    } else if (f == 3) { // -Y
        nb_solid = ((occ << 4u) & uvec2(0xFFF0FFF0u)) | ((nb & uvec2(0xF000F000u)) >> 12u);
    } else if (f == 4) { // +Z
        nb_solid.x = (occ.x >> 16u) | (occ.y << 16u);
        nb_solid.y = (occ.y >> 16u) | (nb.x  << 16u);
    } else { // -Z
        nb_solid.x = (nb.y  >> 16u) | (occ.x << 16u);
        nb_solid.y = (occ.x >> 16u) | (occ.y << 16u);
    }
    return occ & ~nb_solid;
}

float bm_slab_exit_t(vec3 ro_v, vec3 rd, vec3 inv_rd, ivec3 iv, int cell_sz, out int out_axis) {
    ivec3 cmin = (iv / cell_sz) * cell_sz;
    vec3 bnd = vec3(cmin) + vec3(
        rd.x >= 0.0 ? float(cell_sz) : 0.0,
        rd.y >= 0.0 ? float(cell_sz) : 0.0,
        rd.z >= 0.0 ? float(cell_sz) : 0.0
    );
    float tx = abs(rd.x) > 1e-6 ? (bnd.x - ro_v.x) * inv_rd.x : 1e30;
    float ty = abs(rd.y) > 1e-6 ? (bnd.y - ro_v.y) * inv_rd.y : 1e30;
    float tz = abs(rd.z) > 1e-6 ? (bnd.z - ro_v.z) * inv_rd.z : 1e30;
    if (tx <= ty && tx <= tz) { out_axis = 0; return max(tx, 0.0); }
    if (ty <= tz) { out_axis = 1; return max(ty, 0.0); }
    out_axis = 2;
    return max(tz, 0.0);
}

bool clip_brickmap_ray(vec3 ro_v, vec3 rd, vec3 inv_rd, inout float t_cur, float t_max, out int enter_axis) {
    vec3 ard = abs(rd);
    enter_axis = (ard.y >= ard.x && ard.y >= ard.z) ? 1 : ((ard.z >= ard.x) ? 2 : 0);

    vec3 p0 = ro_v + rd * t_cur;
    if (all(greaterThanEqual(p0, vec3(0.0))) && all(lessThan(p0, vec3(BM_VOX_DIM)))) {
        return t_cur < t_max;
    }

    float t_in = t_cur;
    float t_out = t_max;
    for (int a = 0; a < 3; ++a) {
        if (abs(rd[a]) <= 1e-6) {
            if (ro_v[a] < 0.0 || ro_v[a] >= float(BM_VOX_DIM[a])) return false;
        } else {
            float ta = (0.0 - ro_v[a]) * inv_rd[a];
            float tb = (float(BM_VOX_DIM[a]) - ro_v[a]) * inv_rd[a];
            float t_lo = min(ta, tb);
            float t_hi = max(ta, tb);
            if (t_lo > t_in) {
                t_in = t_lo;
                enter_axis = a;
            }
            t_out = min(t_out, t_hi);
        }
    }
    if (t_out <= t_in) return false;
    t_cur = t_in + 1e-3;
    return t_cur < t_out;
}

#endif // BM_TYPES_DEFINED

#ifdef BM_INCLUDE_TRACE_HELPERS

bool bm_point_is_solid(vec3 wp) {
    if (bm_info.x <= 0.5) return false;
    ivec3 iv = ivec3(floor((wp - bm_origin_voxel.xyz) * bm_info.z));
    if (any(lessThan(iv, ivec3(0))) || any(greaterThanEqual(iv, BM_VOX_DIM))) return false;
    ivec3 bc = iv >> 2;
    ivec3 sc = bc >> 2;
    int s_idx = (sc.z * BM_SUPER_DIM.y + sc.y) * BM_SUPER_DIM.x + sc.x;
    uvec2 sm = bm_super[s_idx];
    int s_bit = ((bc.z & 3) << 4) | ((bc.y & 3) << 2) | (bc.x & 3);
    if (!brick_bit_is_set(sm, s_bit)) return false;
    uint bm_gi = uint((bc.z * BM_BRICK_DIM.y + bc.y) * BM_BRICK_DIM.x + bc.x);
    uint bi1 = (bm_grid[bm_gi >> 1u] >> ((bm_gi & 1u) * 16u)) & 0xFFFFu;
    if (bi1 == 0u || bi1 > uint(max(bm_info.y, 0.0))) return false;
    int vbit = ((iv.z & 3) << 4) | ((iv.y & 3) << 2) | (iv.x & 3);
    return brick_bit_is_set(bm_geom[bi1 - 1u].occ_coord.xy, vbit);
}

bool bm_voxel_is_solid(vec3 wp) {
    return bm_point_is_solid(wp);
}

vec3 bm_safe_ray_origin(vec3 P, vec3 N, vec3 V, float bias, out bool out_in_air) {
    // Brickmap voxels (`vx = bm_origin_voxel.w`, ~0.20m) + 0.025m pad can protrude ~0.125m
    // past an analytical half-meter CSG face. Step candidates cleanly past the quantized shell
    // along outward normal `N` (and view `V`) so alcove walls/corners never falsely report solid!
    float vx = max(bm_origin_voxel.w, 0.12);
    float eff_bias = max(min(bias, vx * 1.10), vx * 0.82);
    vec3 c0 = P + N * eff_bias + V * (vx * 0.30);
    if (!bm_point_is_solid(c0)) { out_in_air = true; return c0; }
    vec3 c1 = P + N * (vx * 1.15) + V * (vx * 0.45);
    if (!bm_point_is_solid(c1)) { out_in_air = true; return c1; }
    vec3 c2 = P + N * (vx * 0.55) + V * (vx * 0.95);
    if (!bm_point_is_solid(c2)) { out_in_air = true; return c2; }
    vec3 c3 = P + N * (vx * 1.45);
    if (!bm_point_is_solid(c3)) { out_in_air = true; return c3; }
    vec3 c4 = P + V * (vx * 1.35);
    if (!bm_point_is_solid(c4)) { out_in_air = true; return c4; }
    out_in_air = false;
    return c1;
}

float segment_brickmap_visible(vec3 p_surf, vec3 p_probe, bool skip_emissive) {
    vec3 seg = p_probe - p_surf;
    float seg_len = length(seg);
    if (seg_len <= 0.04) return 1.0;
    vec3 rd = seg / seg_len;
    float inv_vx = bm_info.z;
    vec3 ro_v = (p_surf - bm_origin_voxel.xyz) * inv_vx;
    float t_cur = 0.02;
    float t_end = max(seg_len - 0.04, 0.0) * inv_vx;
    if (t_end <= t_cur) return 1.0;

    vec3 inv_rd = vec3(
        abs(rd.x) > 1e-6 ? (1.0 / rd.x) : 1e30,
        abs(rd.y) > 1e-6 ? (1.0 / rd.y) : 1e30,
        abs(rd.z) > 1e-6 ? (1.0 / rd.z) : 1e30
    );

    bool exited_volume = false;
    for (int step = 0; step < 96; ++step) {
        if (t_cur >= t_end) break;
        vec3 p = ro_v + rd * t_cur;
        ivec3 iv = ivec3(floor(p));
        if (any(lessThan(iv, ivec3(0))) || any(greaterThanEqual(iv, BM_VOX_DIM))) {
            exited_volume = true;
            break;
        }
        ivec3 bc = iv >> 2;
        ivec3 sc = bc >> 2;
        int s_idx = (sc.z * BM_SUPER_DIM.y + sc.y) * BM_SUPER_DIM.x + sc.x;
        uvec2 sm = bm_super[s_idx];
        int step_sz = 1;
        if ((sm.x | sm.y) == 0u) {
            step_sz = 16;
        } else {
            int s_bit = ((bc.z & 3) << 4) | ((bc.y & 3) << 2) | (bc.x & 3);
            if (!brick_bit_is_set(sm, s_bit)) {
                step_sz = 4;
            } else {
                uint bm_gi = uint((bc.z * BM_BRICK_DIM.y + bc.y) * BM_BRICK_DIM.x + bc.x);
                uint bi1 = (bm_grid[bm_gi >> 1u] >> ((bm_gi & 1u) * 16u)) & 0xFFFFu;
                if (bi1 == 0u || bi1 > uint(max(bm_info.y, 0.0))) {
                    step_sz = 4;
                } else {
                    if (!skip_emissive || bm_geom[bi1 - 1u].emissive_pad.w < 0.5) {
                        uvec2 occ = bm_geom[bi1 - 1u].occ_coord.xy;
                        int vbit = ((iv.z & 3) << 4) | ((iv.y & 3) << 2) | (iv.x & 3);
                        if (brick_bit_is_set(occ, vbit)) {
                            return 0.0;
                        }
                    }
                    step_sz = 1;
                }
            }
        }
        int dummy_axis;
        t_cur = max(bm_slab_exit_t(ro_v, rd, inv_rd, iv, step_sz, dummy_axis) + 1e-3, t_cur + 0.05);
    }
    return (t_cur >= t_end || exited_volume) ? 1.0 : 0.0;
}

float segment_brickmap_visible(vec3 p_surf, vec3 p_probe) {
    return segment_brickmap_visible(p_surf, p_probe, false);
}

#ifdef BM_INCLUDE_FULL_DDA

bool bm_has_overhead_roof(vec3 wp) {
    if (bm_info.x <= 0.5) return false;
    float inv_vx = bm_info.z;
    vec3 p_v = (wp - bm_origin_voxel.xyz) * inv_vx;
    ivec3 iv = ivec3(floor(p_v));
    if (iv.x < 0 || iv.x >= BM_VOX_DIM.x || iv.z < 0 || iv.z >= BM_VOX_DIM.z) return false;
    int max_y = min(BM_VOX_DIM.y - 1, iv.y + 80); // up to 16m overhead
    int iy = max(iv.y + 1, 0);
    for (int step = 0; step < 24 && iy <= max_y; ++step) {
        ivec3 bc = ivec3(iv.x, iy, iv.z) >> 2;
        ivec3 sc = bc >> 2;
        int s_idx = (sc.z * BM_SUPER_DIM.y + sc.y) * BM_SUPER_DIM.x + sc.x;
        uvec2 sm = bm_super[s_idx];
        if ((sm.x | sm.y) == 0u) {
            iy = (sc.y + 1) * 16;
            continue;
        }
        int s_bit = ((bc.z & 3) << 4) | ((bc.y & 3) << 2) | (bc.x & 3);
        if (!brick_bit_is_set(sm, s_bit)) {
            iy = (bc.y + 1) * 4;
            continue;
        }
        uint bm_gi = uint((bc.z * BM_BRICK_DIM.y + bc.y) * BM_BRICK_DIM.x + bc.x);
        uint bi1 = (bm_grid[bm_gi >> 1u] >> ((bm_gi & 1u) * 16u)) & 0xFFFFu;
        if (bi1 == 0u || bi1 > uint(max(bm_info.y, 0.0))) {
            iy = (bc.y + 1) * 4;
            continue;
        }
        uvec2 occ = bm_geom[bi1 - 1u].occ_coord.xy;
        int top_y = min(max_y, bc.y * 4 + 3);
        for (int yy = iy; yy <= top_y; ++yy) {
            int vbit = ((iv.z & 3) << 4) | ((yy & 3) << 2) | (iv.x & 3);
            if (brick_bit_is_set(occ, vbit)) return true;
        }
        iy = top_y + 1;
    }
    return false;
}

bool trace_brickmap_dda(
    vec3 ro_world, vec3 rd, float t_start_m, float t_end_m,
    out vec3 out_rad, out float out_hit_d, out vec3 out_n, out bool out_escaped, out bool out_hit_tmax
) {
    out_rad = vec3(0.0);
    out_hit_d = t_end_m;
    out_n = -rd;
    out_escaped = true;
    out_hit_tmax = false;

    float vox = bm_origin_voxel.w;
    float inv_vx = bm_info.z;
    vec3 ro_v = (ro_world - bm_origin_voxel.xyz) * inv_vx;
    float t_cur = max(0.001, t_start_m * inv_vx);
    float t_max = t_end_m * inv_vx;
    if (t_max <= t_cur) return false;

    vec3 inv_rd = vec3(
        abs(rd.x) > 1e-6 ? (1.0 / rd.x) : 1e30,
        abs(rd.y) > 1e-6 ? (1.0 / rd.y) : 1e30,
        abs(rd.z) > 1e-6 ? (1.0 / rd.z) : 1e30
    );

    int enter_axis = 0;
    if (!clip_brickmap_ray(ro_v, rd, inv_rd, t_cur, t_max, enter_axis)) {
        return false;
    }

    for (int step = 0; step < 192; ++step) {
        if (t_cur >= t_max) {
            out_hit_tmax = true;
            // Preserve horizon radiance down to -0.10 elevation instead of cutting sky black below +4.6 deg.
            out_escaped = (rd.y > -0.10) && !bm_has_overhead_roof(ro_world + rd * t_end_m);
            return false;
        }
        vec3 p = ro_v + rd * t_cur;
        ivec3 iv = ivec3(floor(p));
        if (any(lessThan(iv, ivec3(0))) || any(greaterThanEqual(iv, BM_VOX_DIM))) {
            out_escaped = true;
            return false;
        }

        ivec3 bc = iv >> 2;
        ivec3 sc = bc >> 2;
        int s_idx = (sc.z * BM_SUPER_DIM.y + sc.y) * BM_SUPER_DIM.x + sc.x;
        uvec2 sm = bm_super[s_idx];
        int step_sz = 1;

        if ((sm.x | sm.y) == 0u) {
            step_sz = 16;
        } else {
            int s_bit = ((bc.z & 3) << 4) | ((bc.y & 3) << 2) | (bc.x & 3);
            if (!brick_bit_is_set(sm, s_bit)) {
                step_sz = 4;
            } else {
                uint bm_gi = uint((bc.z * BM_BRICK_DIM.y + bc.y) * BM_BRICK_DIM.x + bc.x);
                uint bi1 = (bm_grid[bm_gi >> 1u] >> ((bm_gi & 1u) * 16u)) & 0xFFFFu;
                if (bi1 == 0u || bi1 > uint(max(bm_info.y, 0.0))) {
                    step_sz = 4;
                } else {
                    uint bi = bi1 - 1u;
                    uvec2 occ = bm_geom[bi].occ_coord.xy;
                    int vbit = ((iv.z & 3) << 4) | ((iv.y & 3) << 2) | (iv.x & 3);
                    if (brick_bit_is_set(occ, vbit)) {
                        if (step == 0 && t_cur <= 0.05) {
                            // Origin itself is embedded inside solid geometry: stay occluded.
                            out_rad = vec3(0.0);
                            out_hit_d = 0.05;
                            out_n = -rd;
                            out_escaped = false;
                            return true;
                        }
                        int face = enter_axis * 2 + (rd[enter_axis] > 0.0 ? 1 : 0);
                        vec4 fr = unpack_face_rad(bm_rad[bi].face_rad[face]);
                        // Never borrow sunlit exterior faces onto an unexposed interior corner seam.
                        vec3 hit_rad = (fr.a >= 0.5) ? fr.rgb : vec3(0.0);
                        out_rad = max(hit_rad, vec3(0.0));
                        out_hit_d = max(t_cur * vox, 0.05);
                        out_n = BM_FACE_N[face];
                        out_escaped = false;
                        return true;
                    }
                    step_sz = 1;
                }
            }
        }

        int next_axis = 0;
        float t_exit = bm_slab_exit_t(ro_v, rd, inv_rd, iv, step_sz, next_axis);
        t_cur = max(t_exit + 1e-3, t_cur + 0.02);
        enter_axis = next_axis;
    }

    // Loop exhaustion inside brickmap volume stays conservatively occluded so grazing interior rays never leak sky/far GI.
    out_hit_tmax = false;
    out_escaped = false;
    return false;
}

#endif // BM_INCLUDE_FULL_DDA
#endif // BM_INCLUDE_TRACE_HELPERS
