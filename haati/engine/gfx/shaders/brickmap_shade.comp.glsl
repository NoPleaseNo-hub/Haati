// Computes 6-face directional surface radiance (direct sun w/ 3-level u64 bitmask shadow DDA
// + sky ambient + emissives + 32 dynamic 360° emitters) for every occupied 4x4x4 brick.
//
// SDL_GPU SPIR-V convention:
//   set = 0: readonly storage buffers (0 = SuperGrid, 1 = BrickGrid, 2 = BrickGeomBuf)
//   set = 1: read-write storage buffer (0 = BrickRadBuf)
//   set = 2: uniform buffer (0 = BrickmapShadeUBO)
#version 450

layout(local_size_x = 64, local_size_y = 1, local_size_z = 1) in;

struct BrickGeom {
    uvec4 occ_coord;    // x = occ_lo, y = occ_hi, z = (bx & 0xFFFF) | ((by & 0xFFFF) << 16), w = bz
    vec4  albedo_rough; // rgb = linear surface albedo, w = roughness
    vec4  emissive_pad; // rgb = linear HDR emission, w = emissive flag
};

struct BrickRad {
    vec4 face_rad[6];   // +X, -X, +Y, -Y, +Z, -Z (.a = exposed flag)
};

struct LumenEmitter {
    vec4 pos_radius; // xyz = world pos, w = influence range (m)
    vec4 rad_kind;   // rgb = linear HDR emission, w = physical source radius (m)
};

layout(std430, set = 0, binding = 0) readonly buffer SuperGrid    { uvec2     super_grid[]; };
layout(std430, set = 0, binding = 1) readonly buffer BrickGrid    { uint      brick_grid[]; };
layout(std430, set = 0, binding = 2) readonly buffer BrickGeomBuf { BrickGeom brick_geom[]; };

layout(std430, set = 1, binding = 0) buffer BrickRadBuf { BrickRad brick_rad[]; };

layout(set = 2, binding = 0) uniform BrickmapShadeUBO {
    vec4         bm_origin_voxel; // xyz = world min origin, w = voxel size (0.20m)
    uvec4        counts;          // x = brick_count, y = emitter_count, z = unused, w = unused
    vec4         sun_dir_int;     // xyz = unit dir TOWARD sun, w = has_sun (>0.5)
    vec4         sun_col_amb;     // rgb = linear sun color * intensity, w = ambient floor
    vec4         sky_col_pad;     // rgb = linear sky tint, w = unused
    LumenEmitter emitters[32];
};

const ivec3 BM_VOX_DIM  = ivec3(512, 256, 512);
const ivec3 BM_BRICK_DIM = ivec3(128, 64, 128);
const ivec3 BM_SUPER_DIM = ivec3(32, 16, 32);

bool brick_bit_is_set(uvec2 occ, int bit) {
    return (bit < 32) ? (((occ.x >> uint(bit)) & 1u) != 0u) : (((occ.y >> uint(bit - 32)) & 1u) != 0u);
}

bool super_has_brick(ivec3 bc) {
    ivec3 sc = bc >> 2;
    int s_idx = (sc.z * BM_SUPER_DIM.y + sc.y) * BM_SUPER_DIM.x + sc.x;
    uvec2 sm = super_grid[s_idx];
    int s_bit = ((bc.z & 3) << 4) | ((bc.y & 3) << 2) | (bc.x & 3);
    return brick_bit_is_set(sm, s_bit);
}

uint load_brick_idx(ivec3 bc) {
    uint idx = uint((bc.z * BM_BRICK_DIM.y + bc.y) * BM_BRICK_DIM.x + bc.x);
    return (brick_grid[idx >> 1u] >> ((idx & 1u) * 16u)) & 0xFFFFu;
}

uvec2 load_neighbor_occ(ivec3 nbc) {
    if (any(lessThan(nbc, ivec3(0))) || any(greaterThanEqual(nbc, BM_BRICK_DIM))) {
        return uvec2(0u);
    }
    if (!super_has_brick(nbc)) return uvec2(0u);
    uint bi1 = load_brick_idx(nbc);
    if (bi1 == 0u) return uvec2(0u);
    return brick_geom[bi1 - 1u].occ_coord.xy;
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

vec3 exposed_local_centroid(uvec2 m, int cnt) {
    int sx = bitCount(m.x & 0x22222222u) + bitCount(m.y & 0x22222222u)
           + 2 * (bitCount(m.x & 0x44444444u) + bitCount(m.y & 0x44444444u))
           + 3 * (bitCount(m.x & 0x88888888u) + bitCount(m.y & 0x88888888u));
    int sy = bitCount(m.x & 0x00F000F0u) + bitCount(m.y & 0x00F000F0u)
           + 2 * (bitCount(m.x & 0x0F000F00u) + bitCount(m.y & 0x0F000F00u))
           + 3 * (bitCount(m.x & 0xF000F000u) + bitCount(m.y & 0xF000F000u));
    int sz = bitCount(m.x >> 16u)
           + 2 * bitCount(m.y & 0x0000FFFFu)
           + 3 * bitCount(m.y >> 16u);
    return vec3(float(sx), float(sy), float(sz)) / float(cnt);
}

vec3 exposed_bit_air_pt(ivec3 base_iv, int bit, vec3 nf, float vox) {
    ivec3 loc = ivec3(bit & 3, (bit >> 2) & 3, (bit >> 4) & 3);
    return bm_origin_voxel.xyz + (vec3(base_iv + loc) + vec3(0.5) + nf * 0.62) * vox;
}

int first_exposed_bit(uvec2 m) {
    if (m.x != 0u) return findLSB(m.x);
    return 32 + findLSB(m.y);
}

float slab_exit_t(vec3 ro_v, vec3 rd, vec3 inv_rd, ivec3 iv, int cell_sz) {
    ivec3 cmin = (iv / cell_sz) * cell_sz;
    vec3 bnd = vec3(cmin) + vec3(
        rd.x >= 0.0 ? float(cell_sz) : 0.0,
        rd.y >= 0.0 ? float(cell_sz) : 0.0,
        rd.z >= 0.0 ? float(cell_sz) : 0.0
    );
    float tx = abs(rd.x) > 1e-6 ? (bnd.x - ro_v.x) * inv_rd.x : 1e30;
    float ty = abs(rd.y) > 1e-6 ? (bnd.y - ro_v.y) * inv_rd.y : 1e30;
    float tz = abs(rd.z) > 1e-6 ? (bnd.z - ro_v.z) * inv_rd.z : 1e30;
    return max(min(tx, min(ty, tz)), 0.0);
}

bool bm_point_is_solid(vec3 wp) {
    float inv_vx = 1.0 / max(bm_origin_voxel.w, 1e-4);
    ivec3 iv = ivec3(floor((wp - bm_origin_voxel.xyz) * inv_vx));
    if (any(lessThan(iv, ivec3(0))) || any(greaterThanEqual(iv, BM_VOX_DIM))) {
        return false;
    }
    ivec3 bc = iv >> 2;
    if (!super_has_brick(bc)) return false;
    uint bi1 = load_brick_idx(bc);
    if (bi1 == 0u) return false;
    int vbit = ((iv.z & 3) << 4) | ((iv.y & 3) << 2) | (iv.x & 3);
    return brick_bit_is_set(brick_geom[bi1 - 1u].occ_coord.xy, vbit);
}

// Returns 0.0 if blocked by any occupied 0.20m voxel within max_dist_m, 1.0 if clear.
float trace_brickmap_shadow(vec3 ro_world, vec3 rd, float max_dist_m, bool ignore_emissive) {
    float vox = bm_origin_voxel.w;
    float inv_vx = 1.0 / max(vox, 1e-4);
    vec3 ro_v = (ro_world - bm_origin_voxel.xyz) * inv_vx;
    float t_cur = 0.05;
    float t_max = max_dist_m * inv_vx;
    if (t_max <= t_cur) return 1.0;

    vec3 inv_rd = vec3(
        abs(rd.x) > 1e-6 ? (1.0 / rd.x) : 1e30,
        abs(rd.y) > 1e-6 ? (1.0 / rd.y) : 1e30,
        abs(rd.z) > 1e-6 ? (1.0 / rd.z) : 1e30
    );

    for (int step = 0; step < 96; ++step) {
        if (t_cur >= t_max) break;
        vec3 p = ro_v + rd * t_cur;
        ivec3 iv = ivec3(floor(p));
        if (any(lessThan(iv, ivec3(0))) || any(greaterThanEqual(iv, BM_VOX_DIM))) {
            break;
        }
        ivec3 bc = iv >> 2;
        ivec3 sc = bc >> 2;
        int s_idx = (sc.z * BM_SUPER_DIM.y + sc.y) * BM_SUPER_DIM.x + sc.x;
        uvec2 sm = super_grid[s_idx];
        if ((sm.x | sm.y) == 0u) {
            t_cur = max(slab_exit_t(ro_v, rd, inv_rd, iv, 16) + 1e-3, t_cur + 1.0);
            continue;
        }
        int s_bit = ((bc.z & 3) << 4) | ((bc.y & 3) << 2) | (bc.x & 3);
        if (!brick_bit_is_set(sm, s_bit)) {
            t_cur = max(slab_exit_t(ro_v, rd, inv_rd, iv, 4) + 1e-3, t_cur + 0.5);
            continue;
        }
        uint bi1 = load_brick_idx(bc);
        if (bi1 == 0u) {
            t_cur = max(slab_exit_t(ro_v, rd, inv_rd, iv, 4) + 1e-3, t_cur + 0.5);
            continue;
        }
        BrickGeom hit_g = brick_geom[bi1 - 1u];
        int vbit = ((iv.z & 3) << 4) | ((iv.y & 3) << 2) | (iv.x & 3);
        if (brick_bit_is_set(hit_g.occ_coord.xy, vbit)) {
            if (!ignore_emissive || hit_g.emissive_pad.w < 0.5) {
                return 0.0;
            }
        }
        t_cur = max(slab_exit_t(ro_v, rd, inv_rd, iv, 1) + 1e-3, t_cur + 0.25);
    }
    return 1.0;
}

void main() {
    uint bi = gl_GlobalInvocationID.x;
    if (bi >= counts.x) return;

    BrickGeom g = brick_geom[bi];
    uvec2 occ = g.occ_coord.xy;
    ivec3 bc = ivec3(
        int(g.occ_coord.z & 0xFFFFu),
        int(g.occ_coord.z >> 16u),
        int(g.occ_coord.w)
    );
    ivec3 base_iv = bc << 2;
    vec3 albedo   = g.albedo_rough.rgb;
    vec3 emissive = g.emissive_pad.rgb;
    float vox     = bm_origin_voxel.w;

    const ivec3 FACE_N_I[6] = ivec3[6](
        ivec3( 1,  0,  0),
        ivec3(-1,  0,  0),
        ivec3( 0,  1,  0),
        ivec3( 0, -1,  0),
        ivec3( 0,  0,  1),
        ivec3( 0,  0, -1)
    );

    bool has_sun  = sun_dir_int.w > 0.5;
    vec3 sun_dir  = sun_dir_int.xyz;
    vec3 sun_col  = sun_col_amb.rgb;
    float amb     = sun_col_amb.w;
    vec3 sky_col  = sky_col_pad.rgb;
    uint n_emit   = min(counts.y, 32u);

    for (int f = 0; f < 6; ++f) {
        ivec3 nf_i = FACE_N_I[f];
        vec3 nf    = vec3(nf_i);

        uvec2 nb_occ = load_neighbor_occ(bc + nf_i);
        uvec2 exp_mask = compute_exposed_mask(occ, nb_occ, f);
        int exposed_cnt = bitCount(exp_mask.x) + bitCount(exp_mask.y);

        if (exposed_cnt == 0) {
            brick_rad[bi].face_rad[f] = vec4(0.0);
            continue;
        }

        vec3 centroid_v = vec3(base_iv) + exposed_local_centroid(exp_mask, exposed_cnt);
        vec3 p_face = bm_origin_voxel.xyz + (centroid_v + vec3(0.5) + nf * 0.62) * vox;
        if (bm_point_is_solid(p_face)) {
            p_face = exposed_bit_air_pt(base_iv, first_exposed_bit(exp_mask), nf, vox);
        }

        float sun_vis = 0.0;
        float ndotl   = 0.0;
        if (has_sun) {
            ndotl = max(dot(nf, sun_dir), 0.0);
            if (ndotl > 0.01) {
                int taps[4];
                int n_taps = 0;
                if (exp_mask.x != 0u) {
                    int b0 = findLSB(exp_mask.x);
                    int b1 = findMSB(exp_mask.x);
                    taps[n_taps++] = b0;
                    if (b1 != b0) taps[n_taps++] = b1;
                }
                if (exp_mask.y != 0u) {
                    int b2 = 32 + findLSB(exp_mask.y);
                    int b3 = 32 + findMSB(exp_mask.y);
                    taps[n_taps++] = b2;
                    if (b3 != b2) taps[n_taps++] = b3;
                }
                float vis_sum = 0.0;
                float vis_cnt = 0.0;
                float vis_min = 1.0;
                float vis_max = 0.0;
                for (int ti = 0; ti < n_taps; ++ti) {
                    vec3 tap_p = exposed_bit_air_pt(base_iv, taps[ti], nf, vox);
                    if (bm_point_is_solid(tap_p)) continue;
                    float v = trace_brickmap_shadow(tap_p, sun_dir, 64.0, false);
                    vis_sum += v;
                    vis_cnt += 1.0;
                    vis_min = min(vis_min, v);
                    vis_max = max(vis_max, v);
                }
                if (vis_cnt > 0.5) {
                    float vis_avg = vis_sum / vis_cnt;
                    // Corner/overhang bricks (partially abutted by a perpendicular slab) stay conservative
                    // so 1 sunlit exterior lip voxel never illuminates the shadowed inner crease.
                    sun_vis = (exposed_cnt < 16 && vis_min < 0.01 && vis_max > 0.5)
                        ? mix(vis_avg, vis_min, 0.72)
                        : vis_avg;
                } else {
                    sun_vis = trace_brickmap_shadow(p_face, sun_dir, 64.0, false);
                }
            }
        }

        float sky_vis = 0.0;
        if (amb > 1e-4 && nf.y >= -0.15) {
            vec3 dir_z = normalize(nf * 0.35 + vec3(0.0, 0.94, 0.0));
            vec3 dir_h = normalize(nf * 0.82 + vec3(0.0, 0.57, 0.0));
            sky_vis = 0.65 * trace_brickmap_shadow(p_face, dir_z, 14.0, false)
                    + 0.35 * trace_brickmap_shadow(p_face, dir_h, 14.0, false);
        }

        vec3 rad = albedo * (sun_col * (ndotl * sun_vis) + sky_col * (amb * sky_vis)) + emissive * 0.40;

        for (uint ei = 0u; ei < n_emit; ++ei) {
            vec3 to_l = emitters[ei].pos_radius.xyz - p_face;
            float radius = max(emitters[ei].pos_radius.w, 0.35);
            float d2 = dot(to_l, to_l);
            if (d2 >= radius * radius) continue;

            float dist = sqrt(max(d2, 1e-4));
            vec3 L = to_l / dist;
            float ndotl_e = max(dot(nf, L), 0.0);
            if (ndotl_e <= 0.004) continue;

            float norm_d = dist / radius;
            float win = clamp(1.0 - norm_d * norm_d * norm_d * norm_d, 0.0, 1.0);
            win *= win;
            float src_r = max(emitters[ei].rad_kind.w, 0.25);
            float att = win / (1.0 + d2 * 0.38);

            float sh_dist = dist - max(src_r * 1.15, 0.35);
            float vis_e = (sh_dist > 0.15) ? trace_brickmap_shadow(p_face, L, sh_dist, true) : 1.0;
            rad += max(emitters[ei].rad_kind.rgb, vec3(0.0)) * (ndotl_e * att * vis_e * 0.65) * albedo;
        }

        brick_rad[bi].face_rad[f] = vec4(max(rad, vec3(0.0)), 1.0);
    }
}
