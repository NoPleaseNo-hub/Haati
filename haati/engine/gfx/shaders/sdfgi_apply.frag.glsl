// Candidate 2: Godot-style Cascaded SDFGI Resolve (Zero Temporal History -> Zero Smear)
// Combines relocated 3D octahedral clipmap probes + Chebyshev depth visibility + 2-tap
// World_SDF probe wall occlusion + analytical 360° dynamic emitters.
#version 450

layout(location = 0) in vec2 frag_uv;

layout(set = 2, binding = 0) uniform sampler2D u_depth;
layout(set = 2, binding = 1) uniform sampler2D u_sdfgi_rad;
layout(set = 2, binding = 2) uniform sampler2D u_sdfgi_vis;
layout(set = 2, binding = 3) uniform sampler2D u_sdfgi_meta;
layout(set = 2, binding = 4) uniform sampler3D u_world_sdf_near;
layout(set = 2, binding = 5) uniform sampler3D u_world_sdf_far;

struct BrickGeom {
    uvec4 occ_coord;
    vec4  albedo_rough;
    vec4  emissive_pad;
};
struct BrickRad {
    vec4  face_rad[6];
};
layout(std430, set = 2, binding = 6) readonly buffer SuperGrid    { uvec2     bm_super[]; };
layout(std430, set = 2, binding = 7) readonly buffer BrickGrid    { uint      bm_grid[];  };
layout(std430, set = 2, binding = 8) readonly buffer BrickGeomBuf { BrickGeom bm_geom[];  };
layout(std430, set = 2, binding = 9) readonly buffer BrickRadBuf  { BrickRad  bm_rad[];   };

struct LumenEmitter {
    vec4 pos_radius;
    vec4 rad_kind;
};

layout(set = 3, binding = 0) uniform SDFGIApplyUBO {
    mat4  u_inv_proj;
    mat4  u_inv_view;
    mat4  u_view_proj;
    vec4  full_size;            // x = full_w, y = full_h, z = 1/full_w, w = 1/full_h
    ivec4 origin_cell[2];       // xyz = origin cell
    vec4  spacings;             // x = c0 spacing, y = c1 spacing, z = gi_w, w = gi_h
    vec4  sdf_info;             // x = has_sdf, y = dfao_int, z = near_inv_ext, w = far_inv_ext
    vec4  sdf_near_origin_step; // xyz = near origin, w = near step
    vec4  sdf_far_origin_step;  // xyz = far origin, w = far step
    vec4  bm_origin_voxel;      // xyz = brickmap min origin, w = voxel size
    vec4  bm_info;              // x = active (>0.5), y = brick_count, z = inv_voxel, w = unused
    vec4  gi_params;            // x = emitter_count, y = normal_bias, z = view_bias, w = frame_idx
    vec4  cam_pos;
    LumenEmitter emitters[32];
};

layout(location = 0) out vec4 out_color;

int pos_mod(int a, int n) {
    int m = a % n;
    return m < 0 ? (m + n) : m;
}

vec2 oct_sign_nz(vec2 v) {
    return vec2(v.x >= 0.0 ? 1.0 : -1.0, v.y >= 0.0 ? 1.0 : -1.0);
}

vec2 oct_encode(vec3 n) {
    float l1 = abs(n.x) + abs(n.y) + abs(n.z);
    vec2 p = n.xy / max(l1, 1e-6);
    if (n.z < 0.0) {
        p = (vec2(1.0) - abs(p.yx)) * oct_sign_nz(p);
    }
    return p;
}

vec3 view_pos_fast(vec2 tex_uv, float raw_d) {
    vec2 ndc_xy = vec2(tex_uv.x * 2.0 - 1.0, 1.0 - tex_uv.y * 2.0);
    float w_den = u_inv_proj[2][3] * raw_d + u_inv_proj[3][3];
    float inv_w = 1.0 / (abs(w_den) > 1e-6 ? w_den : 1e-6);
    return vec3(
        (u_inv_proj[0][0] * ndc_xy.x + u_inv_proj[2][0] * raw_d + u_inv_proj[3][0]) * inv_w,
        (u_inv_proj[1][1] * ndc_xy.y + u_inv_proj[2][1] * raw_d + u_inv_proj[3][1]) * inv_w,
        (u_inv_proj[2][2] * raw_d + u_inv_proj[3][2]) * inv_w
    );
}

vec3 view_pos_at_px(vec2 px_i, out float raw_d) {
    vec2 clamped = clamp(px_i, vec2(0.0), max(full_size.xy - vec2(1.0), vec2(0.0)));
    vec2 tex_uv = (clamped + vec2(0.5)) * full_size.zw;
    raw_d = texture(u_depth, tex_uv).r;
    return view_pos_fast(tex_uv, raw_d);
}

vec3 reconstruct_view_normal(vec2 center_px, vec3 P) {
    float dr, dl, dt, db;
    vec3 Pr = view_pos_at_px(center_px + vec2( 1.0,  0.0), dr);
    vec3 Pl = view_pos_at_px(center_px + vec2(-1.0,  0.0), dl);
    vec3 Pt = view_pos_at_px(center_px + vec2( 0.0, -1.0), dt);
    vec3 Pb = view_pos_at_px(center_px + vec2( 0.0,  1.0), db);
    vec3 dx = (center_px.x <= 0.5) ? (Pr - P)
            : ((center_px.x >= full_size.x - 1.5) ? (P - Pl)
            : ((abs(Pr.z - P.z) < abs(P.z - Pl.z)) ? (Pr - P) : (P - Pl)));
    vec3 dy = (center_px.y <= 0.5) ? (Pb - P)
            : ((center_px.y >= full_size.y - 1.5) ? (P - Pt)
            : ((abs(Pb.z - P.z) < abs(P.z - Pt.z)) ? (Pb - P) : (P - Pt)));
    float lx2 = dot(dx, dx);
    float ly2 = dot(dy, dy);
    float p2  = dot(P, P);
    vec3 fallback_n = (p2 > 1e-12) ? (-P * inversesqrt(p2)) : vec3(0.0, 0.0, 1.0);
    if (lx2 <= 1e-28 || ly2 <= 1e-28) return fallback_n;
    vec3 n = cross(dx * inversesqrt(lx2), dy * inversesqrt(ly2));
    float l2 = dot(n, n);
    if (l2 <= 1e-8) return fallback_n;
    n *= inversesqrt(l2);
    if (dot(n, P) > 0.0) n = -n;
    return n;
}

float view_z_from_depth(float d) {
    float w_den = u_inv_proj[2][3] * d + u_inv_proj[3][3];
    return (u_inv_proj[2][2] * d + u_inv_proj[3][2]) / (abs(w_den) > 1e-6 ? w_den : 1e-6);
}

float sample_sdf_dist_only(vec3 wp) {
    if (sdf_info.x <= 0.5) return 100.0;
    vec3 n_uvw = (wp - sdf_near_origin_step.xyz) * sdf_info.z;
    if (all(greaterThanEqual(n_uvw, vec3(0.02))) && all(lessThanEqual(n_uvw, vec3(0.98)))) {
        return textureLod(u_world_sdf_near, n_uvw, 0.0).r;
    }
    vec3 f_uvw = (wp - sdf_far_origin_step.xyz) * sdf_info.w;
    if (all(greaterThanEqual(f_uvw, vec3(0.01))) && all(lessThanEqual(f_uvw, vec3(0.99)))) {
        return textureLod(u_world_sdf_far, f_uvw, 0.0).r;
    }
    return 100.0;
}

const ivec3 BM_VOX_DIM   = ivec3(512, 256, 512);
const ivec3 BM_BRICK_DIM = ivec3(128, 64, 128);
const ivec3 BM_SUPER_DIM = ivec3(32, 16, 32);

bool brick_bit_is_set(uvec2 occ, int bit) {
    return (bit < 32) ? (((occ.x >> uint(bit)) & 1u) != 0u) : (((occ.y >> uint(bit - 32)) & 1u) != 0u);
}

float slab_exit_t_axis(vec3 ro_v, vec3 rd, vec3 inv_rd, ivec3 iv, int cell_sz, out int out_axis) {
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
    if (bi1 == 0u) return false;
    int vbit = ((iv.z & 3) << 4) | ((iv.y & 3) << 2) | (iv.x & 3);
    return brick_bit_is_set(bm_geom[bi1 - 1u].occ_coord.xy, vbit);
}

vec3 bm_safe_ray_origin(vec3 P, vec3 N, vec3 V, float bias, out bool out_in_air) {
    vec3 c0 = P + N * bias;
    if (!bm_point_is_solid(c0)) { out_in_air = true; return c0; }
    vec3 c1 = P + N * 0.08 + V * 0.14;
    if (!bm_point_is_solid(c1)) { out_in_air = true; return c1; }
    vec3 c2 = P + N * 0.04 + V * 0.24;
    if (!bm_point_is_solid(c2)) { out_in_air = true; return c2; }
    vec3 c3 = P + V * 0.30;
    if (!bm_point_is_solid(c3)) { out_in_air = true; return c3; }
    out_in_air = false;
    return c1;
}

bool trace_brickmap_local_contact(vec3 ro_world, vec3 rd, float max_dist_m, out vec3 out_rad) {
    out_rad = vec3(0.0);
    float inv_vx = bm_info.z;
    vec3 ro_v = (ro_world - bm_origin_voxel.xyz) * inv_vx;
    float t_cur = 0.001;
    float t_max = max_dist_m * inv_vx;
    if (t_max <= t_cur) return false;

    vec3 inv_rd = vec3(
        abs(rd.x) > 1e-6 ? (1.0 / rd.x) : 1e30,
        abs(rd.y) > 1e-6 ? (1.0 / rd.y) : 1e30,
        abs(rd.z) > 1e-6 ? (1.0 / rd.z) : 1e30
    );
    vec3 ard = abs(rd);
    int enter_axis = (ard.y >= ard.x && ard.y >= ard.z) ? 1 : ((ard.z >= ard.x) ? 2 : 0);

    for (int step = 0; step < 20; ++step) {
        if (t_cur >= t_max) break;
        vec3 p = ro_v + rd * t_cur;
        ivec3 iv = ivec3(floor(p));
        if (any(lessThan(iv, ivec3(0))) || any(greaterThanEqual(iv, BM_VOX_DIM))) break;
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
                if (bi1 == 0u) {
                    step_sz = 4;
                } else {
                    uint bi = bi1 - 1u;
                    uvec2 occ = bm_geom[bi].occ_coord.xy;
                    int vbit = ((iv.z & 3) << 4) | ((iv.y & 3) << 2) | (iv.x & 3);
                    if (brick_bit_is_set(occ, vbit)) {
                        if (step == 0 && t_cur <= 0.05) {
                            out_rad = vec3(0.0);
                            return true;
                        }
                        int face = enter_axis * 2 + (rd[enter_axis] > 0.0 ? 1 : 0);
                        vec4 fr = bm_rad[bi].face_rad[face];
                        // Never borrow sunlit exterior faces onto an unexposed interior corner seam.
                        vec3 hit_r = (fr.a >= 0.5) ? (max(fr.rgb, vec3(0.0)) * 0.55) : vec3(0.0);
                        out_rad = hit_r / (vec3(1.0) + hit_r * 0.25);
                        return true;
                    }
                    step_sz = 1;
                }
            }
        }
        int next_axis = 0;
        float t_exit = slab_exit_t_axis(ro_v, rd, inv_rd, iv, step_sz, next_axis);
        t_cur = max(t_exit + 1e-3, t_cur + 0.03);
        enter_axis = next_axis;
    }
    return false;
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

    for (int step = 0; step < 48; ++step) {
        if (t_cur >= t_end) break;
        vec3 p = ro_v + rd * t_cur;
        ivec3 iv = ivec3(floor(p));
        if (any(lessThan(iv, ivec3(0))) || any(greaterThanEqual(iv, BM_VOX_DIM))) break;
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
                if (bi1 == 0u) {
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
        t_cur = max(slab_exit_t(ro_v, rd, inv_rd, iv, step_sz) + 1e-3, t_cur + 0.05);
    }
    return 1.0;
}

float segment_wall_visibility(vec3 p_surf, vec3 p_probe) {
    if (bm_info.x > 0.5) return segment_brickmap_visible(p_surf, p_probe, false);
    if (sdf_info.x <= 0.5) return 1.0;
    vec3 seg = p_probe - p_surf;
    float seg_len = length(seg);
    if (seg_len <= 0.16) return 1.0;
    vec3 dir = seg / seg_len;
    float t = 0.08;
    float t_end = seg_len - 0.14;
    float min_d = 100.0;
    for (int s = 0; s < 8; ++s) {
        if (t >= t_end) break;
        float d = sample_sdf_dist_only(p_surf + dir * t);
        min_d = min(min_d, d);
        if (d <= 0.0) return 0.0;
        t += max(d * 0.85, 0.08);
    }
    return smoothstep(0.0, 0.10, min_d);
}

vec3 sample_sdfgi_cascade(int cascade, vec3 P_world, vec3 N_world, vec3 V_world, out float out_alpha) {
    out_alpha = 0.0;
    float sp = (cascade == 0) ? spacings.x : spacings.y;
    ivec3 org = origin_cell[cascade].xyz;
    vec3 grid_pos = P_world / sp - vec3(0.5) - vec3(org);
    if (any(lessThan(grid_pos, vec3(-0.5))) || any(greaterThan(grid_pos, vec3(15.5, 7.5, 15.5)))) {
        return vec3(0.0);
    }

    vec3 max_grid = vec3(15.0, 7.0, 15.0);
    vec3 clamped_pos = clamp(grid_pos, vec3(0.0), max_grid);
    ivec3 base_c = ivec3(floor(clamped_pos));
    vec3 alpha = clamped_pos - vec3(base_c);

    // Cascade fade factor near grid outer walls
    vec3 edge_d = min(grid_pos, max_grid - grid_pos);
    float min_edge = min(edge_d.x, min(edge_d.y, edge_d.z));
    float border_fade = clamp((min_edge + 0.5) / 1.5, 0.0, 1.0);
    if (border_fade <= 1e-3) return vec3(0.0);

    vec3 bias_p = P_world + N_world * min(sp * clamp(gi_params.y, 0.04, 0.22), 0.20)
                          + V_world * min(sp * clamp(gi_params.z, 0.02, 0.10), 0.08);
    bool vis_air = true;
    vec3 vis_start = (bm_info.x > 0.5)
        ? bm_safe_ray_origin(P_world, N_world, V_world, 0.14, vis_air)
        : (P_world + N_world * 0.14 + V_world * 0.06);
    vec2 n_oct = oct_encode(N_world) * 0.5 + 0.5;

    vec3 sum_irr = vec3(0.0);
    float sum_w = 0.0;

    for (int i = 0; i < 8; ++i) {
        ivec3 off = ivec3(i & 1, (i >> 1) & 1, (i >> 2) & 1);
        ivec3 cell = clamp(base_c + off, ivec3(0), ivec3(15, 7, 15));
        ivec3 wc = org + cell;
        int tx = pos_mod(wc.x, 16);
        int ty = pos_mod(wc.y, 8);
        int tz = pos_mod(wc.z, 16);
        int p_idx = cascade * 2048 + ty * 256 + tz * 16 + tx;
        ivec2 pc = ivec2(p_idx & 63, p_idx >> 6);

        vec4 meta = texelFetch(u_sdfgi_meta, pc, 0);
        if (meta.w < 0.0) continue;

        vec3 p_pos = (vec3(wc) + vec3(0.5)) * sp + meta.xyz;
        vec3 to_p = p_pos - P_world;
        float dist_p = length(to_p);
        vec3 dir_to_p = (dist_p > 1e-4) ? (to_p / dist_p) : N_world;

        // Smooth NVIDIA DDGI backface wrap + front-plane gate eliminates circular probe-footprint disks.
        float ndp = dot(dir_to_p, N_world);
        float smooth_wrap = pow(clamp((ndp + 1.0) * 0.5, 0.0, 1.0), 2.0) + 0.20;
        float front_gate  = smoothstep(-0.12, 0.06, ndp);
        float w_dir       = smooth_wrap * front_gate;
        if (w_dir <= 1e-4) continue;

        // Chebyshev depth visibility (guard bias_p against overshooting relocated wall probes)
        vec3 eff_bias_p = bias_p;
        float p_height = dot(p_pos - P_world, N_world);
        if (p_height > 0.02 && dot(p_pos - eff_bias_p, N_world) <= 0.02) {
            eff_bias_p = P_world + N_world * min(0.08, p_height * 0.45);
        }
        vec3 to_bias = p_pos - eff_bias_p;
        float b_dist = length(to_bias);
        vec3 dir_to_bias = (b_dist > 1e-4) ? (to_bias / b_dist) : -N_world;
        vec2 vis_oct = oct_encode(-dir_to_bias) * 0.5 + 0.5;
        vec2 vis_px = vec2(pc * 8) + vec2(1.0) + vis_oct * 6.0;
        vec4 vis_s = textureLod(u_sdfgi_vis, vis_px / 512.0, 0.0);
        float w_cheb = 1.0;
        if (vis_s.a > 0.25 && b_dist > vis_s.r) {
            float var = abs(vis_s.g - vis_s.r * vis_s.r);
            float dd = b_dist - vis_s.r;
            w_cheb = clamp(var / max(var + dd * dd, 1e-4), 0.0, 1.0);
            w_cheb = w_cheb * w_cheb;
        }

        // Exact 3D wall blocker check using safe corner origin so thin CSG seams never leak exterior probes.
        float w_wall = segment_wall_visibility(vis_start, p_pos);

        vec3 tri_v = mix(vec3(1.0) - alpha, alpha, vec3(off));
        float w_tri = max(tri_v.x * tri_v.y * tri_v.z, 1e-4);
        float w = w_tri * w_dir * w_cheb * w_wall;
        const float CRUSH_THRESH = 0.20;
        if (w < CRUSH_THRESH) {
            w *= (w * w) / (CRUSH_THRESH * CRUSH_THRESH);
        }

        if (w > 1e-5) {
            vec2 irr_px = vec2(pc * 8) + vec2(1.0) + n_oct * 6.0;
            vec3 irr = max(textureLod(u_sdfgi_rad, irr_px / 512.0, 0.0).rgb, vec3(0.0));
            sum_irr += sqrt(irr) * w;
            sum_w   += w;
        }
    }

    out_alpha = border_fade;
    if (sum_w <= 1e-4) return vec3(0.0);
    vec3 avg_sqrt = sum_irr / sum_w;
    return avg_sqrt * avg_sqrt;
}

float trace_screen_shadow(vec3 ro_world, vec3 L_dir, float max_dist) {
    if (max_dist <= 0.12) return 1.0;
    vec4 clip_0 = u_view_proj * vec4(ro_world + L_dir * 0.14, 1.0);
    vec4 clip_1 = u_view_proj * vec4(ro_world + L_dir * max_dist, 1.0);
    for (int s = 1; s <= 6; ++s) {
        float frac = float(s) / 7.0;
        vec4 clip = mix(clip_0, clip_1, frac);
        if (clip.w <= 1e-4) break;
        vec3 ndc = clip.xyz / clip.w;
        vec2 suv = vec2(ndc.x * 0.5 + 0.5, 0.5 - ndc.y * 0.5);
        if (any(lessThan(suv, vec2(0.01))) || any(greaterThan(suv, vec2(0.99)))) continue;
        float scene_d = texture(u_depth, suv).r;
        if (scene_d >= 0.9999) continue;
        float thickness = view_z_from_depth(scene_d) - view_z_from_depth(ndc.z);
        if (thickness > 0.025 && thickness < 0.85) return 0.0;
    }
    return 1.0;
}

vec3 eval_dynamic_emitters(vec3 P_world, vec3 N_world, int n_emit) {
    float near_step = max(sdf_near_origin_step.w, 0.1);
    vec3 sh_origin_sdf = P_world + N_world * max(near_step * 0.85, 0.22);
    vec3 sh_origin_ss  = P_world + N_world * 0.05;
    float sh_min_step  = max(near_step * 0.45, 0.10);
    float slab_margin  = near_step * 0.30;
    vec3 emit_gi = vec3(0.0);

    for (int ei = 0; ei < n_emit; ++ei) {
        vec3 to_light = emitters[ei].pos_radius.xyz - P_world;
        float radius = max(emitters[ei].pos_radius.w, 0.35);
        float d2 = dot(to_light, to_light);
        if (d2 >= radius * radius) continue;

        float dist = sqrt(max(d2, 1e-4));
        vec3 L = to_light / dist;
        float ndotl = clamp(dot(N_world, L), 0.0, 1.0);
        if (ndotl <= 0.002) continue;

        float norm_d = dist / radius;
        float win = clamp(1.0 - norm_d * norm_d * norm_d * norm_d, 0.0, 1.0);
        win *= win;
        float src_r = max(emitters[ei].rad_kind.w, 0.25);
        float att = win / (1.0 + d2 * 0.38);

        float clear_r = max(src_r * 2.4 + 0.45, 1.15);
        float vis = 1.0;
        if (bm_info.x <= 0.5 && (dist > src_r * 2.1 + 0.35 || dist > clear_r + 0.50)) {
            vis = trace_screen_shadow(sh_origin_ss, L, max(dist - clear_r, 0.0));
        }
        if (vis > 0.01 && dist > src_r + 0.15) {
            if (bm_info.x > 0.5) {
                vec3 end_pt = emitters[ei].pos_radius.xyz - L * max(src_r * 1.45, 0.45);
                vis = min(vis, segment_brickmap_visible(P_world + N_world * 0.16, end_pt, true));
            } else if (sdf_info.x > 0.5) {
                float sh_end = max(dist - max(src_r * 1.10, 0.32), 0.12);
                float t_s = max(near_step * 0.55, 0.14);
                for (int s = 0; s < 12; ++s) {
                    if (t_s >= sh_end) break;
                    float sd = sample_sdf_dist_only(sh_origin_sdf + L * t_s);
                    float sd_eff = sd - slab_margin;
                    if (sd_eff <= 0.0) {
                        vis = 0.0;
                        break;
                    }
                    vis = min(vis, clamp(4.2 * sd_eff / max(t_s, 0.15), 0.0, 1.0));
                    if (vis <= 0.01) break;
                    t_s += max(sd * 0.85, sh_min_step);
                }
            }
        }
        emit_gi += max(emitters[ei].rad_kind.rgb, vec3(0.0)) * (ndotl * att * vis);
    }
    return emit_gi * ((bm_info.x > 0.5) ? 0.72 : 1.15);
}

void main() {
    vec2 center_px = clamp(floor(frag_uv * full_size.xy), vec2(0.0), max(full_size.xy - vec2(1.0), vec2(0.0)));
    float raw_d;
    vec3 P_view = view_pos_at_px(center_px, raw_d);
    if (raw_d >= 0.9999) {
        out_color = vec4(0.0, 0.0, 0.0, 1.0);
        return;
    }

    float depth_key = clamp(max(-P_view.z, 0.15) / 100.0, 0.0, 1.0);
    vec3 N_view = reconstruct_view_normal(center_px, P_view);
    vec3 P_world = (u_inv_view * vec4(P_view, 1.0)).xyz;
    vec3 N_world = normalize((u_inv_view * vec4(N_view, 0.0)).xyz);
    vec3 V_world = normalize(cam_pos.xyz - P_world);

    float a0 = 0.0;
    vec3 c0 = sample_sdfgi_cascade(0, P_world, N_world, V_world, a0);
    vec3 gi = c0;
    if (a0 < 0.99) {
        float a1 = 0.0;
        vec3 c1 = sample_sdfgi_cascade(1, P_world, N_world, V_world, a1);
        gi = (a1 > 1e-4) ? mix(c1, c0, a0) : c0;
    }

    // 100% World-Space Locked 6-Ray Contact Gather: zero screen-pixel jitter (`center_px` / `frame_idx`)
    // so camera panning/rotation causes zero shadow or GI ripples.
    if (bm_info.x > 0.5) {
        vec3 up_ref = abs(N_world.y) < 0.9 ? vec3(0.0, 1.0, 0.0) : vec3(1.0, 0.0, 0.0);
        vec3 T = normalize(cross(up_ref, N_world));
        vec3 B = cross(N_world, T);
        bool c_in_air = true;
        vec3 ro_c = bm_safe_ray_origin(P_world, N_world, V_world, 0.22, c_in_air);
        vec3 local_acc = vec3(0.0);
        const float U1[6] = float[6](0.22, 0.34, 0.46, 0.58, 0.68, 0.78);
        for (int r = 0; r < 6; ++r) {
            float u1 = U1[r];
            float phi = float(r) * (6.2831853 / 6.0) + 0.35;
            float st = sqrt(u1);
            float ct = sqrt(max(1.0 - u1, 0.0));
            vec3 rd = normalize(T * (cos(phi) * st) + B * (sin(phi) * st) + N_world * ct);
            vec3 hit_r;
            if (!c_in_air) {
                local_acc += vec3(0.0);
            } else if (trace_brickmap_local_contact(ro_c, rd, 3.4, hit_r)) {
                local_acc += hit_r;
            } else {
                local_acc += gi;
            }
        }
        vec3 local_avg = local_acc / 6.0;
        float rad_luma = max(dot(gi, vec3(0.2126, 0.7152, 0.0722)), dot(local_avg, vec3(0.2126, 0.7152, 0.0722)));
        gi = mix(gi, local_avg, 0.30 * smoothstep(0.004, 0.045, rad_luma));
    }

    int n_emit = min(int(gi_params.x + 0.5), 32);
    if (n_emit > 0) {
        gi += eval_dynamic_emitters(P_world, N_world, n_emit);
    }

    out_color = vec4(max(gi, vec3(0.0)), depth_key);
}
