// Pass 2 of Option A+ Surface Cache: propagates 2nd-bounce diffuse indirect radiance
// across the 6 exposed faces (+X, -X, +Y, -Y, +Z, -Z) of every occupied 4x4x4 brick
// using 24 deterministic cosine-weighted rays through the 3-level u64 bitmask hierarchy.
//
// SDL_GPU SPIR-V compute descriptor sets:
//   set = 0: readonly storage buffers (0=SuperGrid, 1=BrickGrid, 2=BrickGeomBuf, 3=BrickRadDirectBuf)
//   set = 1: read-write storage buffer (0=BrickRadOutBuf)
//   set = 2: uniform buffer (0=BrickmapBounceUBO)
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

layout(std430, set = 0, binding = 0) readonly buffer SuperGrid         { uvec2     super_grid[];      };
layout(std430, set = 0, binding = 1) readonly buffer BrickGrid         { uint      brick_grid[];      };
layout(std430, set = 0, binding = 2) readonly buffer BrickGeomBuf      { BrickGeom brick_geom[];      };
layout(std430, set = 0, binding = 3) readonly buffer BrickRadDirectBuf { BrickRad  brick_rad_direct[];};

layout(std430, set = 1, binding = 0) buffer BrickRadOutBuf { BrickRad brick_rad_out[]; };

layout(set = 2, binding = 0) uniform BrickmapBounceUBO {
    vec4  bm_origin_voxel; // xyz = world min origin, w = voxel size (0.20m)
    uvec4 counts;          // x = brick_count, y = unused, z = unused, w = unused
    vec4  sky_col_pad;     // rgb = linear sky tint, w = ambient floor
};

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

uint load_brick_idx(ivec3 bc) {
    uint idx = uint((bc.z * BM_BRICK_DIM.y + bc.y) * BM_BRICK_DIM.x + bc.x);
    return (brick_grid[idx >> 1u] >> ((idx & 1u) * 16u)) & 0xFFFFu;
}

uvec2 load_neighbor_occ(ivec3 nbc) {
    if (any(lessThan(nbc, ivec3(0))) || any(greaterThanEqual(nbc, BM_BRICK_DIM))) {
        return uvec2(0u);
    }
    ivec3 sc = nbc >> 2;
    int s_idx = (sc.z * BM_SUPER_DIM.y + sc.y) * BM_SUPER_DIM.x + sc.x;
    uvec2 sm = super_grid[s_idx];
    int s_bit = ((nbc.z & 3) << 4) | ((nbc.y & 3) << 2) | (nbc.x & 3);
    if (!brick_bit_is_set(sm, s_bit)) return uvec2(0u);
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

float slab_exit_t(vec3 ro_v, vec3 rd, vec3 inv_rd, ivec3 iv, int cell_sz, out int out_axis) {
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

bool bm_point_is_solid(vec3 wp) {
    float inv_vx = 1.0 / max(bm_origin_voxel.w, 1e-4);
    ivec3 iv = ivec3(floor((wp - bm_origin_voxel.xyz) * inv_vx));
    if (any(lessThan(iv, ivec3(0))) || any(greaterThanEqual(iv, BM_VOX_DIM))) {
        return false;
    }
    ivec3 bc = iv >> 2;
    ivec3 sc = bc >> 2;
    int s_idx = (sc.z * BM_SUPER_DIM.y + sc.y) * BM_SUPER_DIM.x + sc.x;
    uvec2 sm = super_grid[s_idx];
    int s_bit = ((bc.z & 3) << 4) | ((bc.y & 3) << 2) | (bc.x & 3);
    if (!brick_bit_is_set(sm, s_bit)) return false;
    uint bi1 = load_brick_idx(bc);
    if (bi1 == 0u) return false;
    int vbit = ((iv.z & 3) << 4) | ((iv.y & 3) << 2) | (iv.x & 3);
    return brick_bit_is_set(brick_geom[bi1 - 1u].occ_coord.xy, vbit);
}

vec3 trace_direct_bounce_ray(vec3 ro_world, vec3 rd, float max_dist_m) {
    float vox = bm_origin_voxel.w;
    float inv_vx = 1.0 / max(vox, 1e-4);
    vec3 ro_v = (ro_world - bm_origin_voxel.xyz) * inv_vx;
    float t_cur = 0.001;
    float t_max = max_dist_m * inv_vx;
    if (t_max <= t_cur) return vec3(0.0);

    vec3 inv_rd = vec3(
        abs(rd.x) > 1e-6 ? (1.0 / rd.x) : 1e30,
        abs(rd.y) > 1e-6 ? (1.0 / rd.y) : 1e30,
        abs(rd.z) > 1e-6 ? (1.0 / rd.z) : 1e30
    );

    vec3 ard = abs(rd);
    int enter_axis = (ard.y >= ard.x && ard.y >= ard.z) ? 1 : ((ard.z >= ard.x) ? 2 : 0);

    for (int step = 0; step < 48; ++step) {
        if (t_cur >= t_max) break;
        vec3 p = ro_v + rd * t_cur;
        ivec3 iv = ivec3(floor(p));
        if (any(lessThan(iv, ivec3(0))) || any(greaterThanEqual(iv, BM_VOX_DIM))) {
            return (sky_col_pad.w > 0.001) ? (max(sky_col_pad.rgb, vec3(0.0)) * sky_col_pad.w) : vec3(0.0);
        }
        ivec3 bc = iv >> 2;
        ivec3 sc = bc >> 2;
        int s_idx = (sc.z * BM_SUPER_DIM.y + sc.y) * BM_SUPER_DIM.x + sc.x;
        uvec2 sm = super_grid[s_idx];
        int step_sz = 1;
        if ((sm.x | sm.y) == 0u) {
            step_sz = 16;
        } else {
            int s_bit = ((bc.z & 3) << 4) | ((bc.y & 3) << 2) | (bc.x & 3);
            if (!brick_bit_is_set(sm, s_bit)) {
                step_sz = 4;
            } else {
                uint bi1 = load_brick_idx(bc);
                if (bi1 == 0u) {
                    step_sz = 4;
                } else {
                    uint bi = bi1 - 1u;
                    uvec2 occ = brick_geom[bi].occ_coord.xy;
                    int vbit = ((iv.z & 3) << 4) | ((iv.y & 3) << 2) | (iv.x & 3);
                    if (brick_bit_is_set(occ, vbit)) {
                        int hit_face = enter_axis * 2 + (rd[enter_axis] > 0.0 ? 1 : 0);
                        vec4 fr = brick_rad_direct[bi].face_rad[hit_face];
                        // Never borrow sunlit exterior faces onto an unexposed interior corner seam.
                        if (fr.a < 0.5) return vec3(0.0);
                        return max(fr.rgb, vec3(0.0));
                    }
                    step_sz = 1;
                }
            }
        }
        int next_axis = 0;
        float t_exit = slab_exit_t(ro_v, rd, inv_rd, iv, step_sz, next_axis);
        t_cur = max(t_exit + 1e-3, t_cur + 0.04);
        enter_axis = next_axis;
    }
    return vec3(0.0);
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
    vec3 albedo = clamp(g.albedo_rough.rgb, vec3(0.0), vec3(0.95));
    float vox = bm_origin_voxel.w;

    for (int f = 0; f < 6; ++f) {
        vec4 direct = brick_rad_direct[bi].face_rad[f];
        if (direct.a < 0.5) {
            brick_rad_out[bi].face_rad[f] = vec4(0.0);
            continue;
        }

        ivec3 nf_i = FACE_N_I[f];
        vec3 nf = BM_FACE_N[f];
        uvec2 nb_occ = load_neighbor_occ(bc + nf_i);
        uvec2 exp_mask = compute_exposed_mask(occ, nb_occ, f);
        int exposed_cnt = bitCount(exp_mask.x) + bitCount(exp_mask.y);
        if (exposed_cnt == 0) {
            brick_rad_out[bi].face_rad[f] = direct;
            continue;
        }

        vec3 centroid_v = vec3(base_iv) + exposed_local_centroid(exp_mask, exposed_cnt);
        vec3 p_face = bm_origin_voxel.xyz + (centroid_v + vec3(0.5) + nf * 0.62) * vox;
        if (bm_point_is_solid(p_face)) {
            p_face = exposed_bit_air_pt(base_iv, first_exposed_bit(exp_mask), nf, vox);
        }
        vec3 up_ref = abs(nf.y) < 0.9 ? vec3(0.0, 1.0, 0.0) : vec3(1.0, 0.0, 0.0);
        vec3 T = normalize(cross(up_ref, nf));
        vec3 B = cross(nf, T);

        const float base_phi = 0.37;
        vec3 bounce_acc = vec3(0.0);
        for (int r = 0; r < 24; ++r) {
            float u1 = (float(r) + 0.5) / 24.0;
            float phi = base_phi + float(r) * 2.3999632; // golden angle
            float sin_theta = sqrt(u1);
            float cos_theta = sqrt(max(1.0 - u1, 0.0));
            vec3 rd = normalize(T * (cos(phi) * sin_theta) + B * (sin(phi) * sin_theta) + nf * cos_theta);
            vec3 hr = trace_direct_bounce_ray(p_face, rd, 16.0);
            float pk = max(hr.r, max(hr.g, hr.b));
            if (pk > 6.0) hr *= 6.0 / pk;
            bounce_acc += hr;
        }

        vec3 sec = albedo * (bounce_acc / 24.0) * 0.36;
        float sec_pk = max(sec.r, max(sec.g, sec.b));
        if (sec_pk > 2.5) sec *= 2.5 / sec_pk;

        brick_rad_out[bi].face_rad[f] = vec4(max(direct.rgb + sec, vec3(0.0)), 1.0);
    }
}
