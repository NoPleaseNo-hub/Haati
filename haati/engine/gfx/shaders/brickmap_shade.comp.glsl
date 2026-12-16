// Computes 6-face directional surface radiance (direct sun w/ 3-level u64 bitmask shadow DDA
// + sky ambient + emissives + 32 dynamic 360° emitters) for every occupied 4x4x4 brick.
//
// SDL_GPU SPIR-V convention:
//   set = 0: readonly storage buffers (0 = SuperGrid, 1 = BrickGrid, 2 = BrickGeomBuf)
//   set = 1: read-write storage buffer (0 = BrickRadBuf)
//   set = 2: uniform buffer (0 = BrickmapShadeUBO)
#version 450

layout(local_size_x = 64, local_size_y = 1, local_size_z = 1) in;

#include "brickmap_common.glsl"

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
    if (bi1 == 0u || bi1 > counts.x) return uvec2(0u);
    return brick_geom[bi1 - 1u].occ_coord.xy;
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
    if (bi1 == 0u || bi1 > counts.x) return false;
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

    bool exited_vol = false;
    for (int step = 0; step < 160; ++step) {
        if (t_cur >= t_max) break;
        vec3 p = ro_v + rd * t_cur;
        ivec3 iv = ivec3(floor(p));
        if (any(lessThan(iv, ivec3(0))) || any(greaterThanEqual(iv, BM_VOX_DIM))) {
            exited_vol = true;
            break;
        }
        ivec3 bc = iv >> 2;
        ivec3 sc = bc >> 2;
        int s_idx = (sc.z * BM_SUPER_DIM.y + sc.y) * BM_SUPER_DIM.x + sc.x;
        uvec2 sm = super_grid[s_idx];
        if ((sm.x | sm.y) == 0u) {
            t_cur = max(slab_exit_t(ro_v, rd, inv_rd, iv, 16) + 1e-3, t_cur + 0.04);
            continue;
        }
        int s_bit = ((bc.z & 3) << 4) | ((bc.y & 3) << 2) | (bc.x & 3);
        if (!brick_bit_is_set(sm, s_bit)) {
            t_cur = max(slab_exit_t(ro_v, rd, inv_rd, iv, 4) + 1e-3, t_cur + 0.04);
            continue;
        }
        uint bi1 = load_brick_idx(bc);
        if (bi1 == 0u || bi1 > counts.x) {
            t_cur = max(slab_exit_t(ro_v, rd, inv_rd, iv, 4) + 1e-3, t_cur + 0.04);
            continue;
        }
        BrickGeom hit_g = brick_geom[bi1 - 1u];
        int vbit = ((iv.z & 3) << 4) | ((iv.y & 3) << 2) | (iv.x & 3);
        if (brick_bit_is_set(hit_g.occ_coord.xy, vbit)) {
            if (!ignore_emissive || hit_g.emissive_pad.w < 0.5) {
                return 0.0;
            }
        }
        t_cur = max(slab_exit_t(ro_v, rd, inv_rd, iv, 1) + 1e-3, t_cur + 0.04);
    }
    return (t_cur >= t_max || exited_vol) ? 1.0 : 0.0;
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
            brick_rad[bi].face_rad[f] = uvec2(0u);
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
                    bool straddling = (vis_min < 0.01 && vis_max > 0.5);
                    // Distinguish enclosed roof/wall-corner straddling bricks (must stay strongly conservative
                    // to seal dark rooms) from open-sky exterior shadow borders (deserve smooth 4-tap penumbra).
                    bool enclosed_straddle = straddling && (trace_brickmap_shadow(p_face, vec3(0.0, 1.0, 0.0), 10.0, false) < 0.5);
                    if (straddling && !enclosed_straddle && exposed_cnt >= 4) {
                        if (!bm_point_is_solid(p_face)) {
                            vis_sum += trace_brickmap_shadow(p_face, sun_dir, 64.0, false);
                            vis_cnt += 1.0;
                        }
                        uint mid_x = exp_mask.x & 0xFFFF0000u;
                        if (mid_x != 0u) {
                            vec3 mp = exposed_bit_air_pt(base_iv, findLSB(mid_x), nf, vox);
                            if (!bm_point_is_solid(mp)) {
                                vis_sum += trace_brickmap_shadow(mp, sun_dir, 64.0, false);
                                vis_cnt += 1.0;
                            }
                            int msb_mx = findMSB(mid_x);
                            if (msb_mx != findLSB(mid_x)) {
                                vec3 mp2 = exposed_bit_air_pt(base_iv, msb_mx, nf, vox);
                                if (!bm_point_is_solid(mp2)) {
                                    vis_sum += trace_brickmap_shadow(mp2, sun_dir, 64.0, false);
                                    vis_cnt += 1.0;
                                }
                            }
                        }
                        uint mid_y = exp_mask.y & 0x0000FFFFu;
                        if (mid_y != 0u) {
                            int lsb_my = findLSB(mid_y);
                            vec3 mp_lo = exposed_bit_air_pt(base_iv, 32 + lsb_my, nf, vox);
                            if (!bm_point_is_solid(mp_lo)) {
                                vis_sum += trace_brickmap_shadow(mp_lo, sun_dir, 64.0, false);
                                vis_cnt += 1.0;
                            }
                            int msb_my = findMSB(mid_y);
                            if (msb_my != lsb_my) {
                                vec3 mp_hi = exposed_bit_air_pt(base_iv, 32 + msb_my, nf, vox);
                                if (!bm_point_is_solid(mp_hi)) {
                                    vis_sum += trace_brickmap_shadow(mp_hi, sun_dir, 64.0, false);
                                    vis_cnt += 1.0;
                                }
                            }
                        }
                    }
                    float vis_avg = vis_sum / vis_cnt;
                    sun_vis = enclosed_straddle ? mix(vis_avg, 0.0, 0.92) : vis_avg;
                } else {
                    sun_vis = trace_brickmap_shadow(p_face, sun_dir, 64.0, false);
                }
            }
        }

        float sky_vis = 0.0;
        if (amb > 1e-4 && nf.y >= -0.15) {
            if (nf.y > 0.55) {
                // Upward floor faces: sample zenith + 4 diagonal 44°-elevation sky-escape rays so
                // floating objects don't collapse brickmap sky bounce into a second vertical shadow,
                // while sealed dark rooms still block all 5 hemisphere rays.
                float vz = trace_brickmap_shadow(p_face, vec3(0.0, 1.0, 0.0), 14.0, false);
                float vd = 0.25 * (
                    trace_brickmap_shadow(p_face, vec3( 0.719, 0.695,  0.000), 10.0, false) +
                    trace_brickmap_shadow(p_face, vec3(-0.719, 0.695,  0.000), 10.0, false) +
                    trace_brickmap_shadow(p_face, vec3( 0.000, 0.695,  0.719), 10.0, false) +
                    trace_brickmap_shadow(p_face, vec3( 0.000, 0.695, -0.719), 10.0, false)
                );
                sky_vis = 0.20 * vz + 0.80 * vd;
            } else {
                vec3 dir_z = normalize(nf * 0.35 + vec3(0.0, 0.94, 0.0));
                vec3 dir_h = normalize(nf * 0.82 + vec3(0.0, 0.57, 0.0));
                float vz_c = trace_brickmap_shadow(p_face, dir_z, 14.0, false);
                float vh_c = trace_brickmap_shadow(p_face, dir_h, 14.0, false);
                float sv_min = 0.65 * vz_c + 0.35 * vh_c;
                float sv_max = sv_min;
                if (exp_mask.x != 0u) {
                    vec3 tp0 = exposed_bit_air_pt(base_iv, findLSB(exp_mask.x), nf, vox);
                    if (!bm_point_is_solid(tp0)) {
                        float s0 = 0.65 * trace_brickmap_shadow(tp0, dir_z, 14.0, false) + 0.35 * trace_brickmap_shadow(tp0, dir_h, 14.0, false);
                        sv_min = min(sv_min, s0);
                        sv_max = max(sv_max, s0);
                    }
                }
                if (exp_mask.y != 0u) {
                    vec3 tp1 = exposed_bit_air_pt(base_iv, 32 + findMSB(exp_mask.y), nf, vox);
                    if (!bm_point_is_solid(tp1)) {
                        float s1 = 0.65 * trace_brickmap_shadow(tp1, dir_z, 14.0, false) + 0.35 * trace_brickmap_shadow(tp1, dir_h, 14.0, false);
                        sv_min = min(sv_min, s1);
                        sv_max = max(sv_max, s1);
                    }
                }
                sky_vis = (sv_min < 0.05 && sv_max > 0.35) ? sv_min : 0.5 * (sv_min + sv_max);
            }
        }

        const float INV_PI = 0.318309886;
        vec3 rad = (albedo * INV_PI) * (sun_col * (ndotl * sun_vis)) + albedo * (sky_col * (amb * sky_vis)) + emissive * 0.40;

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
            rad += max(emitters[ei].rad_kind.rgb, vec3(0.0)) * (ndotl_e * att * vis_e * 0.65) * (albedo * INV_PI);
        }

        brick_rad[bi].face_rad[f] = pack_face_rad(vec4(clamp(rad, vec3(0.0), vec3(65000.0)), 1.0));
    }
}
