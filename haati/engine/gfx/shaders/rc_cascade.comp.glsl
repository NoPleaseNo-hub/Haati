// Candidate 3 (Passes 1 & 2): Hybrid Screen-Space Radiance Cascades (8x8 Compute Solver)
//   - Cascade 1 (probe_step=8 -> 8x8=64 angles per 8x8 half-res tile): traces far interval against Brickmap/World SDF
//   - Cascade 0 (probe_step=4 -> 4x4=16 angles per 4x4 half-res tile): traces depth-scaled near interval via Screen-Space + Brickmap/SDF
//     and merges into 2x2 Cascade 1 sub-bins using shared-memory cached probe geometry (eliminates 16x-64x redundant reconstruction).
//
// SDL_GPU SPIR-V compute descriptor sets:
//   set = 0: 11 samplers (0..10) + 4 readonly storage buffers (11..14)
//   set = 1: 1 writeonly storage texture (0 = u_out_cascade)
//   set = 2: 1 uniform buffer (0 = RCCascadeUBO)
#version 450

layout(local_size_x = 8, local_size_y = 8, local_size_z = 1) in;

layout(set = 0, binding = 0) uniform sampler2D u_hdr;
layout(set = 0, binding = 1) uniform sampler2D u_depth;
layout(set = 0, binding = 2) uniform sampler2D u_upper_cascade;
layout(set = 0, binding = 3) uniform sampler3D u_world_sdf_near;
layout(set = 0, binding = 4) uniform sampler3D u_world_sdf_far;
layout(set = 0, binding = 5) uniform sampler3D u_world_rad_near;
layout(set = 0, binding = 6) uniform sampler3D u_world_rad_far;
layout(set = 0, binding = 7) uniform sampler3D u_world_norm_near;
layout(set = 0, binding = 8) uniform sampler3D u_world_norm_far;
layout(set = 0, binding = 9) uniform sampler2D u_sdfgi_rad;
layout(set = 0, binding = 10) uniform sampler2D u_sdfgi_meta;

struct BrickGeom {
    uvec4 occ_coord;
    vec4  albedo_rough;
    vec4  emissive_pad;
};
struct BrickRad {
    vec4 face_rad[6];
};
layout(std430, set = 0, binding = 11) readonly buffer SuperGrid    { uvec2     bm_super[]; };
layout(std430, set = 0, binding = 12) readonly buffer BrickGrid    { uint      bm_grid[]; };
layout(std430, set = 0, binding = 13) readonly buffer BrickGeomBuf { BrickGeom bm_geom[]; };
layout(std430, set = 0, binding = 14) readonly buffer BrickRadBuf  { BrickRad  bm_rad[]; };

layout(set = 1, binding = 0, rgba16f) writeonly uniform image2D u_out_cascade;

layout(set = 2, binding = 0) uniform RCCascadeUBO {
    mat4  u_inv_proj;
    mat4  u_inv_view;
    mat4  u_view_proj;
    vec4  grid_info;            // x = ao_w, y = ao_h, z = 1/ao_w, w = 1/ao_h
    vec4  full_size;            // x = full_w, y = full_h, z = 1/full_w, w = 1/full_h
    vec4  rc_params;            // x = cascade_idx (0 or 1), y = probe_step (4 or 8), z = t_start, w = t_end
    vec4  sdf_info;             // x = has_sdf, y = dfao_int, z = near_inv_ext, w = far_inv_ext
    vec4  sdf_near_origin_step; // xyz = near origin, w = near step
    vec4  sdf_far_origin_step;  // xyz = far origin, w = far step
    vec4  bm_origin_voxel;      // xyz = brickmap min origin, w = voxel size
    vec4  bm_info;              // x = active (>0.5), y = brick_count, z = inv_voxel, w = unused
    ivec4 sdfgi_origin_cell[2]; // xyz = origin cell
    vec4  sdfgi_spacings;       // x = c0 spacing, y = c1 spacing, z = unused, w = unused
    vec4  sky_top;              // rgb = sky top, w = void_mode
    vec4  sky_horizon;          // rgb = sky horizon, w = unused
    vec4  cam_pos;
};

shared vec3  s_P_world[4];
shared vec3  s_N_world[4];
shared vec3  s_T_world[4];
shared vec3  s_B_world[4];
shared vec3  s_P_view[4];
shared float s_valid[4];

shared vec3  s_c1_P[4][4];
shared vec3  s_c1_N[4][4];
shared vec3  s_c1_T[4][4];
shared vec3  s_c1_B[4][4];
shared float s_c1_valid[4][4];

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

vec3 oct_decode(vec2 e) {
    vec3 v = vec3(e.xy, 1.0 - abs(e.x) - abs(e.y));
    if (v.z < 0.0) {
        v.xy = (vec2(1.0) - abs(v.yx)) * oct_sign_nz(v.xy);
    }
    return normalize(v);
}

vec2 hemi_oct_encode(vec3 v) {
    vec3 p = v / max(abs(v.x) + abs(v.y) + abs(v.z), 1e-6);
    return vec2(p.x + p.y, p.x - p.y);
}

vec3 hemi_oct_decode(vec2 e) {
    vec2 t = vec2(e.x + e.y, e.x - e.y) * 0.5;
    vec3 v = vec3(t.x, t.y, 1.0 - abs(t.x) - abs(t.y));
    return normalize(v);
}

// Branchless orthonormal basis (Duff et al. 2017) with seam shifted off n.z == 0
void build_onb(vec3 n, out vec3 b1, out vec3 b2) {
    float s = (n.z >= -0.05) ? 1.0 : -1.0;
    float a = -1.0 / (s + n.z);
    float b = n.x * n.y * a;
    b1 = vec3(1.0 + s * n.x * n.x * a, s * b, -s * n.x);
    b2 = vec3(b, s + n.y * n.y * a, -n.y);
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
    raw_d = textureLod(u_depth, tex_uv, 0.0).r;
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

vec3 eval_sky_or_void(vec3 dir) {
    if (sky_top.w > 0.5) return vec3(0.0);
    float up = clamp(dir.y * 0.5 + 0.5, 0.0, 1.0);
    return mix(sky_horizon.rgb, sky_top.rgb, smoothstep(0.25, 0.95, up));
}

bool probe_surface_at_half_px(vec2 half_px, out vec3 P_world, out vec3 N_world, out vec3 P_view) {
    vec2 fpx = clamp(floor((half_px + vec2(0.5)) * grid_info.zw * full_size.xy), vec2(0.0), max(full_size.xy - vec2(1.0), vec2(0.0)));
    float d;
    P_view = view_pos_at_px(fpx, d);
    if (d >= 0.9999) {
        P_world = vec3(0.0);
        N_world = vec3(0.0, 1.0, 0.0);
        return false;
    }
    vec3 N_view = reconstruct_view_normal(fpx, P_view);
    P_world = (u_inv_view * vec4(P_view, 1.0)).xyz;
    N_world = normalize((u_inv_view * vec4(N_view, 0.0)).xyz);
    return true;
}

bool trace_screen_interval(vec3 ro_world, vec3 surf_p_world, vec3 surf_n_world, vec3 rd_world, float t0, float t1, float jitter, out vec3 out_rad, out float out_t) {
    out_rad = vec3(0.0);
    out_t = t1;
    vec4 clip_0 = u_view_proj * vec4(ro_world + rd_world * t0, 1.0);
    vec4 clip_1 = u_view_proj * vec4(ro_world + rd_world * t1, 1.0);
    for (int s = 1; s <= 12; ++s) {
        float frac = clamp((float(s) - 1.0 + jitter) / 12.0, 0.02, 1.0);
        vec4 clip = mix(clip_0, clip_1, frac);
        if (clip.w <= 1e-4) break;
        vec3 ndc = clip.xyz / clip.w;
        vec2 suv = vec2(ndc.x * 0.5 + 0.5, 0.5 - ndc.y * 0.5);
        if (any(lessThan(suv, vec2(0.01))) || any(greaterThan(suv, vec2(0.99)))) break;
        float scene_d = textureLod(u_depth, suv, 0.0).r;
        if (scene_d >= 0.9999) continue;
        float thickness = view_z_from_depth(scene_d) - view_z_from_depth(ndc.z);
        if (thickness > 0.04 && thickness < 0.28) {
            float hit_t = mix(t0, t1, frac);
            vec3 P_hit_v = view_pos_fast(suv, scene_d);
            vec3 P_hit_w = (u_inv_view * vec4(P_hit_v, 1.0)).xyz;
            if (dot(P_hit_w - surf_p_world, surf_n_world) < max(0.075, hit_t * 0.065)) continue;
            vec3 raw = max(textureLod(u_hdr, suv, 0.0).rgb, vec3(0.0));
            float pk = max(raw.r, max(raw.g, raw.b));
            out_rad = (pk > 2.5) ? (raw * (2.5 / pk)) : raw;
            out_t = hit_t;
            return true;
        }
    }
    return false;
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

const vec3 BM_FACE_N[6] = vec3[6](
    vec3( 1.0,  0.0,  0.0),
    vec3(-1.0,  0.0,  0.0),
    vec3( 0.0,  1.0,  0.0),
    vec3( 0.0, -1.0,  0.0),
    vec3( 0.0,  0.0,  1.0),
    vec3( 0.0,  0.0, -1.0)
);

bool brick_bit_is_set(uvec2 occ, int bit) {
    return (bit < 32) ? (((occ.x >> uint(bit)) & 1u) != 0u) : (((occ.y >> uint(bit - 32)) & 1u) != 0u);
}

uint load_bm_idx(ivec3 bc) {
    uint idx = uint((bc.z * BM_BRICK_DIM.y + bc.y) * BM_BRICK_DIM.x + bc.x);
    return (bm_grid[idx >> 1u] >> ((idx & 1u) * 16u)) & 0xFFFFu;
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
    uint bi1 = load_bm_idx(bc);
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

float segment_brickmap_visible(vec3 p_surf, vec3 p_probe) {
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
                uint bi1 = load_bm_idx(bc);
                if (bi1 == 0u) {
                    step_sz = 4;
                } else {
                    uvec2 occ = bm_geom[bi1 - 1u].occ_coord.xy;
                    int vbit = ((iv.z & 3) << 4) | ((iv.y & 3) << 2) | (iv.x & 3);
                    if (brick_bit_is_set(occ, vbit)) {
                        return 0.0;
                    }
                    step_sz = 1;
                }
            }
        }
        int dummy_axis;
        t_cur = max(bm_slab_exit_t(ro_v, rd, inv_rd, iv, step_sz, dummy_axis) + 1e-3, t_cur + 0.05);
    }
    return 1.0;
}

bool bm_has_overhead_roof(vec3 wp) {
    if (bm_info.x <= 0.5) return false;
    float inv_vx = bm_info.z;
    vec3 p_v = (wp - bm_origin_voxel.xyz) * inv_vx;
    ivec3 iv = ivec3(floor(p_v));
    if (iv.x < 0 || iv.x >= BM_VOX_DIM.x || iv.z < 0 || iv.z >= BM_VOX_DIM.z) return false;
    int max_y = min(BM_VOX_DIM.y - 1, iv.y + 80);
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
        uint bi1 = load_bm_idx(bc);
        if (bi1 == 0u) {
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

    for (int step = 0; step < 128; ++step) {
        if (t_cur >= t_max) {
            out_hit_tmax = true;
            out_escaped = (rd.y > 0.08) && !bm_has_overhead_roof(ro_world + rd * t_end_m);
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
                uint bi1 = load_bm_idx(bc);
                if (bi1 == 0u) {
                    step_sz = 4;
                } else {
                    uint bi = bi1 - 1u;
                    uvec2 occ = bm_geom[bi].occ_coord.xy;
                    int vbit = ((iv.z & 3) << 4) | ((iv.y & 3) << 2) | (iv.x & 3);
                    if (brick_bit_is_set(occ, vbit)) {
                        if (step == 0 && t_cur <= 0.05) {
                            out_rad = vec3(0.0);
                            out_hit_d = 0.05;
                            out_n = -rd;
                            out_escaped = false;
                            return true;
                        }
                        int face = enter_axis * 2 + (rd[enter_axis] > 0.0 ? 1 : 0);
                        vec4 fr = bm_rad[bi].face_rad[face];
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

    out_hit_tmax = true;
    out_escaped = false;
    return false;
}

float segment_wall_visibility(vec3 p_surf, vec3 p_probe) {
    if (bm_info.x > 0.5) return segment_brickmap_visible(p_surf, p_probe);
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

vec3 sample_sdfgi_at(vec3 wp_hit, vec3 N_dir, out bool found) {
    found = false;
    for (int c = 0; c < 2; ++c) {
        float sp = (c == 0) ? sdfgi_spacings.x : sdfgi_spacings.y;
        ivec3 org = sdfgi_origin_cell[c].xyz;
        vec3 wp_q = wp_hit + N_dir * min(sp * 0.38, 0.55);
        vec3 fcell = wp_q / sp - vec3(org);
        if (any(lessThan(fcell, vec3(0.0))) || any(greaterThan(fcell, vec3(15.0, 7.0, 15.0)))) continue;
        ivec3 wc = org + clamp(ivec3(floor(fcell)), ivec3(0), ivec3(15, 7, 15));
        int p_idx = c * 2048 + pos_mod(wc.y, 8) * 256 + pos_mod(wc.z, 16) * 16 + pos_mod(wc.x, 16);
        ivec2 pc = ivec2(p_idx & 63, p_idx >> 6);
        vec4 meta = texelFetch(u_sdfgi_meta, pc, 0);
        if (meta.w < 0.0) break;
        vec3 p_pos = (vec3(wc) + vec3(0.5)) * sp + meta.xyz;
        if (dot(p_pos - wp_hit, N_dir) <= -0.05) break;
        float vis_w = segment_wall_visibility(wp_hit + N_dir * 0.14, p_pos);
        if (vis_w <= 0.02) break;
        vec2 oct_uv = oct_encode(N_dir) * 0.5 + 0.5;
        vec2 px = vec2(pc * 8) + vec2(1.0) + oct_uv * 6.0;
        found = true;
        return max(textureLod(u_sdfgi_rad, px / 512.0, 0.0).rgb, vec3(0.0)) * vis_w;
    }
    return vec3(0.0);
}

vec3 sample_directional_surface_radiance(vec3 wp_hit, vec3 rd, bool near_cascade, out vec3 out_n) {
    float step_m = near_cascade ? sdf_near_origin_step.w : sdf_far_origin_step.w;
    vec3 wp_air = wp_hit - rd * max(step_m * 0.70, 0.14);
    vec4 rad;
    vec4 n_enc;
    if (near_cascade) {
        vec3 uvw = clamp((wp_air - sdf_near_origin_step.xyz) * sdf_info.z, vec3(0.01), vec3(0.99));
        rad   = textureLod(u_world_rad_near, uvw, 0.0);
        n_enc = textureLod(u_world_norm_near, uvw, 0.0);
    } else {
        vec3 uvw = clamp((wp_air - sdf_far_origin_step.xyz) * sdf_info.w, vec3(0.01), vec3(0.99));
        rad   = textureLod(u_world_rad_far, uvw, 0.0);
        n_enc = textureLod(u_world_norm_far, uvw, 0.0);
    }
    if (rad.a <= 0.05 || n_enc.a <= 0.05) {
        out_n = -rd;
        return vec3(0.0);
    }
    vec3 vn = normalize(n_enc.rgb * 2.0 - vec3(1.0));
    out_n = vn;
    float side = smoothstep(0.02, 0.28, dot(vn, -rd));
    return max(rad.rgb / max(rad.a, 0.30), vec3(0.0)) * side;
}

bool trace_sdf_interval(vec3 ro, vec3 rd, float t_start, float t_end, int steps, out vec3 out_rad, out float out_sky_vis) {
    out_rad = vec3(0.0);
    out_sky_vis = 1.0;
    if (bm_info.x > 0.5) {
        vec3 bm_rad_hit, bm_n;
        float bm_d;
        bool bm_esc, bm_tmax;
        if (trace_brickmap_dda(ro, rd, t_start, t_end, bm_rad_hit, bm_d, bm_n, bm_esc, bm_tmax)) {
            vec3 surf = bm_rad_hit;
            bool has_mb = false;
            vec3 wp_hit = ro + rd * bm_d;
            vec3 mb = sample_sdfgi_at(wp_hit, bm_n, has_mb);
            if (has_mb) surf += mb * 0.16;
            out_rad = surf / (vec3(1.0) + surf * 0.12);
            return true;
        }
        if (bm_tmax && !bm_esc) {
            bool has_far = false;
            vec3 far_c = sample_sdfgi_at(ro + rd * (t_end * 0.85), -rd, has_far);
            out_rad = has_far ? far_c : vec3(0.0);
            out_sky_vis = 0.0;
            return has_far;
        }
        if (!bm_esc) out_sky_vis = 0.0;
        return false;
    }
    if (sdf_info.x <= 0.5) return false;
    float near_step = max(sdf_near_origin_step.w, 0.1);
    float hit_eps = max(near_step * 0.44, 0.075);
    float min_step = max(near_step * 0.34, 0.055);
    float t = t_start;
    float last_d = 100.0;
    bool escaped = false;

    for (int i = 0; i < steps; ++i) {
        if (t > t_end) {
            escaped = true;
            break;
        }
        vec3 wp = ro + rd * t;
        vec3 n_uvw = (wp - sdf_near_origin_step.xyz) * sdf_info.z;
        vec3 f_uvw = (wp - sdf_far_origin_step.xyz) * sdf_info.w;
        bool in_near = all(greaterThanEqual(n_uvw, vec3(0.02))) && all(lessThanEqual(n_uvw, vec3(0.98)));
        bool in_far  = all(greaterThanEqual(f_uvw, vec3(0.01))) && all(lessThanEqual(f_uvw, vec3(0.99)));

        float d = 100.0;
        bool use_near = true;
        if (in_near) {
            d = textureLod(u_world_sdf_near, n_uvw, 0.0).r;
        } else if (in_far) {
            d = textureLod(u_world_sdf_far, f_uvw, 0.0).r;
            use_near = false;
        } else {
            escaped = true;
            break;
        }
        last_d = d;
        if (d <= hit_eps && t >= t_start + 0.04) {
            vec3 wp_front = wp - rd * max(-d, 0.0);
            vec3 vn;
            vec3 surf = sample_directional_surface_radiance(wp_front, rd, use_near, vn);
            bool has_mb = false;
            vec3 mb = sample_sdfgi_at(wp_front, vn, has_mb);
            if (has_mb) surf += mb * 0.32;
            out_rad = surf / (vec3(1.0) + surf * 0.12);
            return true;
        }
        t += max(d * 0.80, min_step);
    }
    if (!escaped) {
        out_sky_vis = smoothstep(0.55, 1.40, last_d);
    }
    return false;
}

void main() {
    ivec2 px       = ivec2(gl_GlobalInvocationID.xy);
    ivec2 local_xy = ivec2(gl_LocalInvocationID.xy);
    ivec2 grid_dim = max(ivec2(grid_info.xy + 0.5), ivec2(1));
    vec2  half_max = max(grid_info.xy - vec2(1.0), vec2(0.0));

    bool  is_c1    = (rc_params.x > 0.5);
    int   step_px  = is_c1 ? 8 : 4;
    ivec2 probe_id = px / step_px;
    ivec2 dir_id   = px % step_px;
    int   sub_idx  = is_c1 ? 0 : (((local_xy.y >> 2) << 1) | (local_xy.x >> 2));

    vec2 probe_half_px = min(vec2(probe_id * step_px) + vec2(float(step_px) * 0.5), half_max);

    // Reconstruct probe surface ONCE per probe tile (1x per 64 threads in C1, 4x per 64 threads in C0)
    bool is_probe_leader = is_c1 ? (local_xy.x == 0 && local_xy.y == 0)
                                 : ((local_xy.x & 3) == 0 && (local_xy.y & 3) == 0);
    if (is_probe_leader) {
        vec3 Pw, Nw, Pv;
        bool ok = probe_surface_at_half_px(probe_half_px, Pw, Nw, Pv);
        s_P_world[sub_idx] = Pw;
        s_N_world[sub_idx] = Nw;
        if (ok) {
            vec3 Tw, Bw;
            build_onb(Nw, Tw, Bw);
            s_T_world[sub_idx] = Tw;
            s_B_world[sub_idx] = Bw;
        } else {
            s_T_world[sub_idx] = vec3(1.0, 0.0, 0.0);
            s_B_world[sub_idx] = vec3(0.0, 0.0, 1.0);
        }
        s_P_view[sub_idx]  = Pv;
        s_valid[sub_idx]   = ok ? 1.0 : 0.0;
    }

    // For C0, also cache the 4 bilinear C1 neighbor probe surfaces once per 4x4 tile
    ivec2 c1_max  = max((grid_dim - ivec2(1)) / 8, ivec2(0));
    vec2  c1_f    = (probe_half_px - vec2(4.0)) / 8.0;
    ivec2 c1_base = ivec2(floor(c1_f));
    if (!is_c1) {
        int sub_tid = (local_xy.y & 3) * 4 + (local_xy.x & 3);
        if (sub_tid < 4) {
            int bx = sub_tid & 1;
            int by = sub_tid >> 1;
            ivec2 c1_p = clamp(c1_base + ivec2(bx, by), ivec2(0), c1_max);
            vec2 c1_hp = min(vec2(c1_p * 8) + vec2(4.0), half_max);
            vec3 Pc1, Nc1, Pv1;
            bool ok1 = probe_surface_at_half_px(c1_hp, Pc1, Nc1, Pv1);
            s_c1_P[sub_idx][sub_tid]     = Pc1;
            s_c1_N[sub_idx][sub_tid]     = Nc1;
            if (ok1) {
                vec3 Tc1, Bc1;
                build_onb(Nc1, Tc1, Bc1);
                s_c1_T[sub_idx][sub_tid] = Tc1;
                s_c1_B[sub_idx][sub_tid] = Bc1;
            } else {
                s_c1_T[sub_idx][sub_tid] = vec3(1.0, 0.0, 0.0);
                s_c1_B[sub_idx][sub_tid] = vec3(0.0, 0.0, 1.0);
            }
            s_c1_valid[sub_idx][sub_tid] = ok1 ? 1.0 : 0.0;
        }
    }
    barrier();

    if (px.x >= grid_dim.x || px.y >= grid_dim.y) return;

    if (s_valid[sub_idx] < 0.5) {
        imageStore(u_out_cascade, px, vec4(0.0));
        return;
    }

    vec3 P_world = s_P_world[sub_idx];
    vec3 N_world = s_N_world[sub_idx];
    vec3 T_world = s_T_world[sub_idx];
    vec3 B_world = s_B_world[sub_idx];
    vec3 P_view  = s_P_view[sub_idx];

    vec2 sub_off = vec2(0.5);
    vec2 oct_uv = ((vec2(dir_id) + sub_off) / float(step_px)) * 2.0 - vec2(1.0);
    vec3 rd_loc = hemi_oct_decode(oct_uv);
    vec3 rd     = normalize(T_world * rd_loc.x + B_world * rd_loc.y + N_world * rd_loc.z);

    // Depth-scaled split distance keeps C0 interval >= screen-space probe spacing at distance
    float proj_scale_y = 0.5 / max(abs(u_inv_proj[1][1]), 1e-4);
    float px_world_m   = max(-P_view.z, 0.25) / max(proj_scale_y * grid_info.y, 1.0);
    float depth_split  = clamp(px_world_m * 10.0, 1.20, 5.0);

    float near_step  = max(sdf_near_origin_step.w, 0.1);
    float ray_n_bias = (bm_info.x > 0.5) ? max(bm_origin_voxel.w * 1.15, 0.23) : max(near_step * 0.65, 0.16);
    vec3  V_world    = normalize(cam_pos.xyz - P_world);
    bool  ro_in_air  = true;
    vec3  trace_ro   = (bm_info.x > 0.5)
        ? bm_safe_ray_origin(P_world, N_world, V_world, ray_n_bias, ro_in_air)
        : (P_world + N_world * ray_n_bias);
    if (bm_info.x > 0.5 && !ro_in_air) {
        imageStore(u_out_cascade, px, vec4(0.0));
        return;
    }
    float t0 = rc_params.z;
    float t1 = rc_params.w;

    if (is_c1) {
        vec3 hit_rad = vec3(0.0);
        float sky_vis = 1.0;
        float c1_t0 = min(max(max(t0, depth_split * 0.88), 0.35), max(t1 - 0.25, 0.35));
        if (trace_sdf_interval(trace_ro, rd, c1_t0, t1, 20, hit_rad, sky_vis)) {
            imageStore(u_out_cascade, px, vec4(max(hit_rad, vec3(0.0)), 0.0));
        } else {
            imageStore(u_out_cascade, px, vec4(max(eval_sky_or_void(rd) * sky_vis, vec3(0.0)), 0.0));
        }
        return;
    }

    // Cascade 0: depth-scaled near interval + merge into 4 bilinear C1 probes x 4 sub-directions
    float c0_t1 = max(t1, depth_split);
    vec3 near_rad = vec3(0.0);
    float j_rc = fract(dot(vec2(probe_id) + vec2(dir_id) * 0.25, vec2(0.75487766, 0.56984029)));
    float ss_max_rc = (bm_info.x > 0.5) ? min(c0_t1, 1.15) : min(c0_t1, 2.0);
    float ss_hit_t = ss_max_rc;
    if (trace_screen_interval(P_world + N_world * 0.05, P_world, N_world, rd, 0.06, ss_max_rc, j_rc, near_rad, ss_hit_t)) {
        float ss_pk = max(near_rad.r, max(near_rad.g, near_rad.b));
        if (ss_pk >= 0.015 || bm_info.x <= 0.5) {
            bool ss_mb = false;
            vec3 mb = sample_sdfgi_at(P_world + rd * ss_hit_t, -rd, ss_mb);
            if (ss_mb) near_rad += mb * 0.18;
            near_rad = near_rad / (vec3(1.0) + near_rad * 0.08);
            imageStore(u_out_cascade, px, vec4(max(near_rad, vec3(0.0)), 0.0));
            return;
        }
    }
    float near_sky_vis = 1.0;
    if (trace_sdf_interval(trace_ro, rd, t0, c0_t1, 12, near_rad, near_sky_vis)) {
        imageStore(u_out_cascade, px, vec4(max(near_rad, vec3(0.0)), 0.0));
        return;
    }

    // Merge into Cascade 1 (step 8, 8x8 directions) using cached shared C1 probe surfaces
    vec2 f = clamp(c1_f - vec2(c1_base), vec2(0.0), vec2(1.0));
    float plane_sig = max(abs(P_view.z) * 0.055, 0.12);
    float inv_sig2 = 1.0 / (plane_sig * plane_sig);
    vec3 merge_acc = vec3(0.0);
    float w_sum    = 0.0;

    for (int by = 0; by <= 1; ++by) {
        float wy = (by == 0) ? (1.0 - f.y) : f.y;
        for (int bx = 0; bx <= 1; ++bx) {
            float wx = (bx == 0) ? (1.0 - f.x) : f.x;
            int nb_i = by * 2 + bx;
            if (s_c1_valid[sub_idx][nb_i] < 0.5) continue;

            vec3 Pc1 = s_c1_P[sub_idx][nb_i];
            vec3 Nc1 = s_c1_N[sub_idx][nb_i];
            float wb = max(wx * wy, 1e-3);
            float pd = abs(dot(Pc1 - P_world, N_world));
            float nd = max(dot(Nc1, N_world), 0.0);
            float nd2 = nd * nd;
            float wp = exp(-(pd * pd) * inv_sig2) * (nd2 * nd2);
            float w = wb * wp;
            if (w <= 1e-4) continue;

            vec3 Tc1 = s_c1_T[sub_idx][nb_i];
            vec3 Bc1 = s_c1_B[sub_idx][nb_i];
            ivec2 c1_p = clamp(c1_base + ivec2(bx, by), ivec2(0), c1_max);
            bool frame_aligned = (nd > 0.995 && dot(Tc1, T_world) > 0.99 && dot(Bc1, B_world) > 0.99);
            vec3 avg_4 = vec3(0.0);
            float sub_cnt = 0.0;
            for (int ay = 0; ay <= 1; ++ay) {
                for (int ax = 0; ax <= 1; ++ax) {
                    ivec2 sub_bin = dir_id * 2 + ivec2(ax, ay);
                    ivec2 up_dir = sub_bin;
                    if (!frame_aligned) {
                        vec2 sub_oct = ((vec2(sub_bin) + vec2(0.5)) / 8.0) * 2.0 - vec2(1.0);
                        vec3 sub_loc = hemi_oct_decode(sub_oct);
                        vec3 sub_w   = T_world * sub_loc.x + B_world * sub_loc.y + N_world * sub_loc.z;
                        vec3 sub_c1  = vec3(dot(sub_w, Tc1), dot(sub_w, Bc1), dot(sub_w, Nc1));
                        if (sub_c1.z <= 0.02) continue;
                        vec2 puv = hemi_oct_encode(sub_c1) * 0.5 + vec2(0.5);
                        up_dir = clamp(ivec2(floor(puv * 8.0)), ivec2(0), ivec2(7));
                    }
                    avg_4 += max(texelFetch(u_upper_cascade, c1_p * 8 + up_dir, 0).rgb, vec3(0.0));
                    sub_cnt += 1.0;
                }
            }
            if (sub_cnt > 0.5) {
                merge_acc += (avg_4 / sub_cnt) * w;
                w_sum += w;
            }
        }
    }

    vec3 out_rad;
    if (w_sum > 1e-4) {
        out_rad = merge_acc / w_sum;
    } else {
        vec3 fb_rad = vec3(0.0);
        float fb_sky = 1.0;
        float fb_t0 = max(c0_t1 - 0.15, 0.35);
        if (trace_sdf_interval(trace_ro, rd, fb_t0, 24.0, 16, fb_rad, fb_sky)) {
            out_rad = fb_rad;
        } else {
            out_rad = eval_sky_or_void(rd) * fb_sky;
        }
    }
    imageStore(u_out_cascade, px, vec4(max(out_rad, vec3(0.0)), 0.0));
}
