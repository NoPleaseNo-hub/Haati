// Candidate 1 (Pass 1): UE5-style Adaptive Screen-Probe Placement + Upper-Hemisphere 2x Ray Tracing + Structured Importance Sampling
// Places uniform jittered probes per 16x16 full-res tile (Layer 0) and adaptive edge/corner probes (Layer 1),
// importance-samples 64 upper-hemisphere rays (16 coarse-quad + 48 CDF-stratified) using reprojected prev-frame
// probe radiance + emitters + SDFGI cache, and writes radiance + hit_dist (in .a) into the 8x8 hemi-octahedral tile.
#version 450

layout(local_size_x = 8, local_size_y = 8, local_size_z = 1) in;

layout(set = 0, binding = 0)  uniform sampler2D u_hdr;
layout(set = 0, binding = 1)  uniform sampler2D u_depth;
layout(set = 0, binding = 2)  uniform sampler3D u_world_sdf_near;
layout(set = 0, binding = 3)  uniform sampler3D u_world_sdf_far;
layout(set = 0, binding = 4)  uniform sampler3D u_world_rad_near;
layout(set = 0, binding = 5)  uniform sampler3D u_world_rad_far;
layout(set = 0, binding = 6)  uniform sampler3D u_world_norm_near;
layout(set = 0, binding = 7)  uniform sampler3D u_world_norm_far;
layout(set = 0, binding = 8)  uniform sampler2D u_sdfgi_rad;
layout(set = 0, binding = 9)  uniform sampler2D u_sdfgi_meta;
layout(set = 0, binding = 10) uniform sampler2D u_sp_prev_pos;
layout(set = 0, binding = 11) uniform sampler2D u_sp_prev_norm;
layout(set = 0, binding = 12) uniform sampler2D u_sp_prev_rad;

struct BrickGeom {
    uvec4 occ_coord;
    vec4  albedo_rough;
    vec4  emissive_pad;
};
struct BrickRad {
    vec4 face_rad[6];
};
layout(std430, set = 0, binding = 13) readonly buffer SuperGrid    { uvec2     bm_super[]; };
layout(std430, set = 0, binding = 14) readonly buffer BrickGrid    { uint      bm_grid[]; };
layout(std430, set = 0, binding = 15) readonly buffer BrickGeomBuf { BrickGeom bm_geom[]; };
layout(std430, set = 0, binding = 16) readonly buffer BrickRadBuf  { BrickRad  bm_rad[]; };

layout(set = 1, binding = 0, rgba16f) uniform writeonly image2D u_sp_pos_out;
layout(set = 1, binding = 1, rgba16f) uniform writeonly image2D u_sp_norm_out;
layout(set = 1, binding = 2, rgba16f) uniform writeonly image2D u_sp_rad_out;

struct LumenEmitter {
    vec4 pos_radius;
    vec4 rad_kind;
};

layout(set = 2, binding = 0) uniform LumenSPTraceUBO {
    mat4  u_inv_proj;
    mat4  u_inv_view;
    mat4  u_view_proj;
    vec4  sp_grid_info;         // x = sp_cols, y = sp_rows (per layer), z = frame_idx, w = max_trace_m
    vec4  full_size;            // x = full_w, y = full_h, z = 1/full_w, w = 1/full_h
    vec4  sdf_info;             // x = has_sdf, y = dfao_int, z = near_inv_ext, w = far_inv_ext
    vec4  sdf_near_origin_step; // xyz = near origin, w = near step
    vec4  sdf_far_origin_step;  // xyz = far origin, w = far step
    vec4  bm_origin_voxel;      // xyz = brickmap min origin, w = voxel size
    vec4  bm_info;              // x = active (>0.5), y = brick_count, z = inv_voxel, w = unused
    ivec4 sdfgi_origin_cell[2]; // xyz = origin cell
    vec4  sdfgi_spacings;       // x = c0 spacing, y = c1 spacing, z = unused, w = unused
    vec4  sky_top;              // rgb = sky zenith, w = void_mode
    vec4  sky_horizon;          // rgb = sky horizon, w = unused
    vec4  cam_pos;
    mat4  u_prev_view_proj;
    vec4  prev_info;            // x = has_prev (>0.5), y = emitter_count, z = sp_rows_per_layer, w = unused
    LumenEmitter emitters[32];
};

shared vec3  s_p_world;
shared vec3  s_n_world;
shared vec3  s_T;
shared vec3  s_B;
shared vec3  s_ro_safe;
shared vec2  s_chosen_uv;
shared float s_ro_in_air;
shared float s_valid;
shared float s_depth_key;

shared ivec2 s_prev_probe;
shared float s_prev_ok;
shared vec3  s_prev_T;
shared vec3  s_prev_B;
shared vec3  s_prev_N;

shared float s_pdf[64];
shared float s_cdf[64];
shared int   s_tr_cell[64];
shared vec3  s_tr_rad[64];
shared float s_tr_dist[64];
shared vec3  s_emit_dir[32];
shared float s_emit_w[32];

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

vec2 hemi_oct_encode(vec3 v) {
    vec3 p = v / max(abs(v.x) + abs(v.y) + abs(v.z), 1e-6);
    return vec2(p.x + p.y, p.x - p.y);
}

vec3 hemi_oct_decode(vec2 e) {
    vec2 t = vec2(e.x + e.y, e.x - e.y) * 0.5;
    vec3 v = vec3(t.x, t.y, 1.0 - abs(t.x) - abs(t.y));
    return normalize(v);
}

// Branchless orthonormal basis (Duff et al. 2017)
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

vec3 eval_sky_or_void(vec3 dir) {
    if (sky_top.w > 0.5) return vec3(0.0);
    float up = clamp(dir.y * 0.5 + 0.5, 0.0, 1.0);
    return mix(sky_horizon.rgb, sky_top.rgb, smoothstep(0.25, 0.95, up));
}

bool trace_screen_ray(vec3 ro_world, vec3 surf_p_world, vec3 surf_n_world, vec3 rd_world, float max_ss_dist, float jitter, out vec3 out_rad, out float out_hit_t) {
    out_rad = vec3(0.0);
    out_hit_t = max_ss_dist;
    vec4 clip_0 = u_view_proj * vec4(ro_world, 1.0);
    vec4 clip_1 = u_view_proj * vec4(ro_world + rd_world * max_ss_dist, 1.0);
    for (int s = 1; s <= 16; ++s) {
        float frac = clamp((float(s) - 1.0 + jitter) / 16.0, 0.02, 1.0);
        vec4 clip = mix(clip_0, clip_1, frac);
        if (clip.w <= 1e-4) break;
        vec3 ndc = clip.xyz / clip.w;
        vec2 suv = vec2(ndc.x * 0.5 + 0.5, 0.5 - ndc.y * 0.5);
        if (any(lessThan(suv, vec2(0.01))) || any(greaterThan(suv, vec2(0.99)))) break;
        float scene_d = texture(u_depth, suv).r;
        if (scene_d >= 0.9999) continue;
        float thickness = view_z_from_depth(scene_d) - view_z_from_depth(ndc.z);
        if (thickness > 0.03 && thickness < 0.24) {
            float hit_t = max(max_ss_dist * frac, 0.06);
            // Reject coplanar self-wall hits: a flat wall cannot bounce light onto itself!
            vec3 P_hit_v = view_pos_fast(suv, scene_d);
            vec3 P_hit_w = (u_inv_view * vec4(P_hit_v, 1.0)).xyz;
            float plane_h = dot(P_hit_w - surf_p_world, surf_n_world);
            if (plane_h < max(0.075, hit_t * 0.065)) continue;

            vec3 raw = max(texture(u_hdr, suv).rgb, vec3(0.0));
            float pk = max(raw.r, max(raw.g, raw.b));
            out_rad = (pk > 2.0) ? (raw * (2.0 / pk)) : raw;
            out_hit_t = hit_t;
            return true;
        }
    }
    return false;
}

float sample_sdf_dist_only(vec3 wp) {
    if (sdf_info.x <= 0.5) return 100.0;
    vec3 n_uvw = (wp - sdf_near_origin_step.xyz) * sdf_info.z;
    if (all(greaterThanEqual(n_uvw, vec3(0.02))) && all(lessThanEqual(n_uvw, vec3(0.98)))) {
        return texture(u_world_sdf_near, n_uvw).r;
    }
    vec3 f_uvw = (wp - sdf_far_origin_step.xyz) * sdf_info.w;
    if (all(greaterThanEqual(f_uvw, vec3(0.01))) && all(lessThanEqual(f_uvw, vec3(0.99)))) {
        return texture(u_world_sdf_far, f_uvw).r;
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
                uint bm_gi = uint((bc.z * BM_BRICK_DIM.y + bc.y) * BM_BRICK_DIM.x + bc.x);
                uint bi1 = (bm_grid[bm_gi >> 1u] >> ((bm_gi & 1u) * 16u)) & 0xFFFFu;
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
        uint bm_gi = uint((bc.z * BM_BRICK_DIM.y + bc.y) * BM_BRICK_DIM.x + bc.x);
        uint bi1 = (bm_grid[bm_gi >> 1u] >> ((bm_gi & 1u) * 16u)) & 0xFFFFu;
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
                            // Origin itself is embedded inside solid geometry: stay occluded (never escape to sky).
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

vec3 sample_sdfgi_at(vec3 wp_hit, vec3 N_dir, bool check_vis, out bool found) {
    found = false;
    for (int c = 0; c < 2; ++c) {
        float sp = (c == 0) ? sdfgi_spacings.x : sdfgi_spacings.y;
        ivec3 org = sdfgi_origin_cell[c].xyz;
        vec3 wp_q = wp_hit + N_dir * min(sp * 0.38, 0.55);
        vec3 fcell = wp_q / sp - vec3(org);
        if (any(lessThan(fcell, vec3(0.0))) || any(greaterThan(fcell, vec3(15.0, 7.0, 15.0)))) continue;
        ivec3 wc = org + clamp(ivec3(floor(fcell)), ivec3(0), ivec3(15, 7, 15));
        int tx = pos_mod(wc.x, 16);
        int ty = pos_mod(wc.y, 8);
        int tz = pos_mod(wc.z, 16);
        int p_idx = c * 2048 + ty * 256 + tz * 16 + tx;
        ivec2 pc = ivec2(p_idx & 63, p_idx >> 6);
        vec4 meta = texelFetch(u_sdfgi_meta, pc, 0);
        if (meta.w < 0.0) break;
        if (check_vis) {
            vec3 p_pos = (vec3(wc) + vec3(0.5)) * sp + meta.xyz;
            if (dot(p_pos - wp_hit, N_dir) <= -0.05) break;
            float vis_w = segment_wall_visibility(wp_hit + N_dir * 0.14, p_pos);
            if (vis_w <= 0.02) break;
            vec2 oct_uv = oct_encode(N_dir) * 0.5 + 0.5;
            vec2 px = vec2(pc * 8) + vec2(1.0) + oct_uv * 6.0;
            found = true;
            return max(texture(u_sdfgi_rad, px / 512.0).rgb, vec3(0.0)) * vis_w;
        }
        vec2 oct_uv = oct_encode(N_dir) * 0.5 + 0.5;
        vec2 px = vec2(pc * 8) + vec2(1.0) + oct_uv * 6.0;
        found = true;
        return max(texture(u_sdfgi_rad, px / 512.0).rgb, vec3(0.0));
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
        rad   = texture(u_world_rad_near, uvw);
        n_enc = texture(u_world_norm_near, uvw);
    } else {
        vec3 uvw = clamp((wp_air - sdf_far_origin_step.xyz) * sdf_info.w, vec3(0.01), vec3(0.99));
        rad   = texture(u_world_rad_far, uvw);
        n_enc = texture(u_world_norm_far, uvw);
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

vec3 trace_sdf_or_cache(vec3 ro, vec3 rd, float max_dist, out float out_hit_d) {
    out_hit_d = max_dist;
    if (bm_info.x > 0.5) {
        vec3 bm_rad_hit, bm_n;
        float bm_d;
        bool bm_esc, bm_tmax;
        if (trace_brickmap_dda(ro, rd, 0.0, max_dist, bm_rad_hit, bm_d, bm_n, bm_esc, bm_tmax)) {
            vec3 surf = bm_rad_hit;
            bool has_mb = false;
            vec3 wp_hit = ro + rd * bm_d;
            vec3 mb = sample_sdfgi_at(wp_hit, bm_n, true, has_mb);
            if (has_mb) surf += mb * 0.16;
            out_hit_d = max(bm_d, 0.10);
            return surf;
        }
        if (bm_tmax && !bm_esc) {
            bool has_far = false;
            vec3 far_c = sample_sdfgi_at(ro + rd * (max_dist * 0.85), -rd, false, has_far);
            return has_far ? far_c : vec3(0.0);
        }
        if (!bm_esc) out_hit_d = 0.25;
        return bm_esc ? eval_sky_or_void(rd) : vec3(0.0);
    }
    if (sdf_info.x > 0.5) {
        float near_step = max(sdf_near_origin_step.w, 0.1);
        float hit_eps = max(near_step * 0.44, 0.075);
        float min_step = max(near_step * 0.34, 0.055);
        float t = 0.08;
        float last_d = 100.0;
        bool escaped = false;

        for (int i = 0; i < 22; ++i) {
            if (t >= max_dist) {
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
                d = texture(u_world_sdf_near, n_uvw).r;
            } else if (in_far) {
                d = texture(u_world_sdf_far, f_uvw).r;
                use_near = false;
            } else {
                escaped = true;
                break;
            }
            last_d = d;

            if (t > 0.14 && d <= hit_eps) {
                vec3 wp_front = wp - rd * max(-d, 0.0);
                vec3 vn;
                vec3 surf = sample_directional_surface_radiance(wp_front, rd, use_near, vn);
                bool has_mb = false;
                vec3 mb = sample_sdfgi_at(wp_front, vn, true, has_mb);
                if (has_mb) surf += mb * 0.32;
                out_hit_d = max(t, 0.14);
                return surf;
            }
            t += max(d * 0.80, min_step);
        }
        float sky_vis = escaped ? 1.0 : smoothstep(0.55, 1.40, last_d);
        return eval_sky_or_void(rd) * sky_vis;
    }
    return eval_sky_or_void(rd);
}

void main() {
    ivec2 probe_xy = ivec2(gl_WorkGroupID.xy);
    ivec2 local_xy = ivec2(gl_LocalInvocationID.xy);
    int tid = local_xy.y * 8 + local_xy.x;

    int sp_cols = max(int(sp_grid_info.x + 0.5), 1);
    int sp_rows = max(int(sp_grid_info.y + 0.5), 1);
    int layer   = (probe_xy.y >= sp_rows) ? 1 : 0;
    ivec2 tile_xy = ivec2(probe_xy.x, probe_xy.y - layer * sp_rows);
    int fmod = int(sp_grid_info.z + 0.5) & 3;

    if (tid == 0) {
        vec2 tile_org = vec2(tile_xy * 16);
        vec2 max_full = max(full_size.xy - vec2(1.0), vec2(0.0));
        const vec2 H4[4] = vec2[4](
            vec2(-1.25, -1.25),
            vec2( 1.25,  0.75),
            vec2(-0.75,  1.25),
            vec2( 1.25, -0.75)
        );
        int h_idx = (fmod + (tile_xy.x ^ tile_xy.y)) & 3;
        vec2 px0 = clamp(tile_org + vec2(8.0) + H4[h_idx], vec2(0.0), max_full);
        float d0;
        vec3 P0_v = view_pos_at_px(px0, d0);
        if (d0 >= 0.9999) {
            const vec2 offs[4] = vec2[4](vec2(4.0, 4.0), vec2(12.0, 4.0), vec2(4.0, 12.0), vec2(12.0, 12.0));
            for (int k = 0; k < 4; ++k) {
                vec2 cand_px = clamp(tile_org + offs[k], vec2(0.0), max_full);
                float dc;
                vec3 Pc = view_pos_at_px(cand_px, dc);
                if (dc < 0.9999) {
                    px0 = cand_px;
                    P0_v = Pc;
                    d0 = dc;
                    break;
                }
            }
        }

        vec3 P0_w = vec3(0.0);
        vec3 N0_w = vec3(0.0, 1.0, 0.0);
        if (d0 < 0.9999) {
            vec3 N0_v = reconstruct_view_normal(px0, P0_v);
            P0_w = (u_inv_view * vec4(P0_v, 1.0)).xyz;
            N0_w = normalize((u_inv_view * vec4(N0_v, 0.0)).xyz);
        }

        bool place_ok = false;
        vec2 chosen_px = px0;
        vec3 chosen_Pw = P0_w;
        vec3 chosen_Nw = N0_w;
        float chosen_zv = P0_v.z;

        if (d0 < 0.9999) {
            if (layer == 0) {
                place_ok = true;
            } else {
                // Layer 1 Adaptive Subdivision: spawn a second probe inside 8x8 quadrant on depth/normal discontinuities
                const vec2 Q_OFFS[4] = vec2[4](vec2(4.0, 4.0), vec2(12.0, 4.0), vec2(4.0, 12.0), vec2(12.0, 12.0));
                vec2 q_jit = H4[h_idx] * 0.4;
                float plane_sig = max(abs(P0_v.z) * 0.045, 0.08);
                float best_score = 0.0;
                for (int q = 0; q < 4; ++q) {
                    vec2 qpx = clamp(tile_org + Q_OFFS[q] + q_jit, vec2(0.0), max_full);
                    float dq;
                    vec3 Pq_v = view_pos_at_px(qpx, dq);
                    if (dq >= 0.9999) continue;
                    vec3 Nq_v = reconstruct_view_normal(qpx, Pq_v);
                    vec3 Pq_w = (u_inv_view * vec4(Pq_v, 1.0)).xyz;
                    vec3 Nq_w = normalize((u_inv_view * vec4(Nq_v, 0.0)).xyz);
                    float plane_err = abs(dot(Pq_w - P0_w, N0_w)) / plane_sig;
                    float norm_err  = 1.0 - max(dot(Nq_w, N0_w), 0.0);
                    float score     = plane_err + norm_err * 3.5;
                    if (score > best_score) {
                        best_score = score;
                        chosen_px  = qpx;
                        chosen_Pw  = Pq_w;
                        chosen_Nw  = Nq_w;
                        chosen_zv  = Pq_v.z;
                    }
                }
                place_ok = (best_score >= 0.85);
            }
        }

        s_prev_ok = 0.0;
        s_prev_probe = ivec2(0);
        if (!place_ok) {
            s_valid = 0.0;
            s_p_world = vec3(0.0);
            s_n_world = vec3(0.0, 1.0, 0.0);
            s_depth_key = 1.0;
            imageStore(u_sp_pos_out, probe_xy, vec4(0.0, 0.0, 0.0, -1.0));
            imageStore(u_sp_norm_out, probe_xy, vec4(0.0, 1.0, 0.0, 0.0));
        } else {
            s_valid = 1.0;
            s_p_world = chosen_Pw;
            s_n_world = chosen_Nw;
            s_chosen_uv = clamp((chosen_px + vec2(0.5)) * full_size.zw, vec2(0.002), vec2(0.998));
            vec3 V_probe = normalize(cam_pos.xyz - chosen_Pw);
            float n_bias_p = (bm_info.x > 0.5) ? max(bm_origin_voxel.w * 1.15, 0.23) : max(max(sdf_near_origin_step.w, 0.1) * 0.65, 0.16);
            bool in_air = true;
            s_ro_safe = (bm_info.x > 0.5)
                ? bm_safe_ray_origin(chosen_Pw, chosen_Nw, V_probe, n_bias_p, in_air)
                : (chosen_Pw + chosen_Nw * n_bias_p);
            s_ro_in_air = in_air ? 1.0 : 0.0;
            build_onb(s_n_world, s_T, s_B);
            s_depth_key = clamp(max(-chosen_zv, 0.15) / 100.0, 0.0, 1.0);
            vec2 loc = clamp(chosen_px - tile_org, vec2(0.0), vec2(15.0));
            float packed_loc = 1.0 + floor(loc.x) + floor(loc.y) * 16.0;
            imageStore(u_sp_pos_out, probe_xy, vec4(s_p_world, s_depth_key));
            imageStore(u_sp_norm_out, probe_xy, vec4(s_n_world, packed_loc));

            // Reproject current surface into previous frame Screen-Probe atlas for Structured Importance Sampling
            if (prev_info.x > 0.5) {
                vec4 prev_clip = u_prev_view_proj * vec4(s_p_world, 1.0);
                if (prev_clip.w > 1e-4) {
                    vec2 prev_ndc = prev_clip.xy / prev_clip.w;
                    vec2 prev_uv  = vec2(prev_ndc.x * 0.5 + 0.5, 0.5 - prev_ndc.y * 0.5);
                    if (all(greaterThanEqual(prev_uv, vec2(0.005))) && all(lessThanEqual(prev_uv, vec2(0.995)))) {
                        ivec2 pt = clamp(ivec2(floor(prev_uv * vec2(float(sp_cols), float(sp_rows)))), ivec2(0), ivec2(sp_cols - 1, sp_rows - 1));
                        float best_d2 = 1e20;
                        float max_match_d = max(abs(chosen_zv) * 0.14, 0.42);
                        for (int pl = 0; pl < 2; ++pl) {
                            ivec2 prc = ivec2(pt.x, pt.y + pl * sp_rows);
                            vec4 pp4 = texelFetch(u_sp_prev_pos, prc, 0);
                            vec4 pn4 = texelFetch(u_sp_prev_norm, prc, 0);
                            if (pp4.w < 0.0 || pn4.w < 0.5) continue;
                            vec3 pnw = normalize(pn4.xyz);
                            if (dot(pnw, s_n_world) < 0.78) continue;
                            // Plane-distance guard stops reprojecting a bright probe across a thin wall on fast motion.
                            if (abs(dot(pp4.xyz - s_p_world, s_n_world)) > 0.16) continue;
                            float d2 = dot(pp4.xyz - s_p_world, pp4.xyz - s_p_world);
                            if (d2 <= max_match_d * max_match_d && d2 < best_d2) {
                                best_d2 = d2;
                                s_prev_ok = 1.0;
                                s_prev_probe = prc;
                                s_prev_N = pnw;
                            }
                        }
                        if (s_prev_ok > 0.5) {
                            build_onb(s_prev_N, s_prev_T, s_prev_B);
                        }
                    }
                }
            }
        }
    }
    barrier();

    ivec2 rad_px = probe_xy * 8 + local_xy;
    if (s_valid < 0.5) {
        imageStore(u_sp_rad_out, rad_px, vec4(0.0));
        return;
    }

    // Unbiased 64-Bin Stratified Hemisphere Sampling:
    // Every 8x8 hemi-octahedral bin traces 1 low-discrepancy R2-jittered ray directly in its own cell
    // (100% bin coverage -> zero 2x2 quad splatting bloat on narrow high-contrast sunlit slits!),
    // blended softly with reprojected previous-frame directional radiance for rock-solid convergence.
    float jit_phase = fract(dot(vec2(tile_xy), vec2(0.75487766, 0.56984029)) + float(fmod) * 0.25);
    vec2 r2_jit = fract(vec2(0.5) + float(tid) * vec2(0.75487766, 0.56984029) + vec2(jit_phase, fract(jit_phase * 1.6180339)));
    vec2 sub_jit = vec2(0.18) + r2_jit * 0.64;
    vec2 ray_oct = ((vec2(local_xy) + sub_jit) / 8.0) * 2.0 - vec2(1.0);
    vec3 ray_loc = hemi_oct_decode(ray_oct);
    vec3 rd = normalize(s_T * ray_loc.x + s_B * ray_loc.y + s_n_world * ray_loc.z);

    // Trace Screen-Space (coplanar-rejected) + Brickmap/World-SDF + SDFGI Cache
    float max_trace = clamp(sp_grid_info.w, 4.0, 64.0);
    float j_ss = fract(dot(vec2(probe_xy) + vec2(local_xy) * 0.125, vec2(0.75487766, 0.56984029)) + float(fmod) * 0.25);

    float ss_dist = (bm_info.x > 0.5) ? min(1.8, max_trace * 0.18) : min(3.2, max_trace * 0.25);
    vec3 rad = vec3(0.0);
    float hit_dist = max_trace;
    if (!trace_screen_ray(s_p_world + s_n_world * 0.06, s_p_world, s_n_world, rd, ss_dist, j_ss, rad, hit_dist)) {
        if (bm_info.x > 0.5 && s_ro_in_air < 0.5) {
            rad = vec3(0.0);
            hit_dist = 0.05;
        } else {
            rad = trace_sdf_or_cache(s_ro_safe, rd, max_trace, hit_dist);
        }
    }

    rad = max(rad, vec3(0.0));
    // Soft Karis compression prevents 1 narrow sunlit-slit ray from becoming an HDR firefly streak
    float rad_luma = dot(rad, vec3(0.2126, 0.7152, 0.0722));
    rad *= 1.0 / (1.0 + rad_luma * 0.35);
    float out_dist = clamp(hit_dist, 0.05, max_trace);

    // Per-bin probe-space temporal hysteresis smooths narrow-slit ray misses BEFORE SH projection.
    // On screen disocclusion (`s_prev_ok < 0.5`), seed from the persistent world-space SDFGI corridor
    // cache when available; if no valid probe covers this spot, anchor softly to the current screen-space
    // lighting at this pixel so dark rooms start dark and lit areas never flash from a blank canvas!
    vec2 oct_center = ((vec2(local_xy) + vec2(0.5)) / 8.0) * 2.0 - vec2(1.0);
    vec3 rd_center_loc = hemi_oct_decode(oct_center);
    vec3 rd_center = s_T * rd_center_loc.x + s_B * rd_center_loc.y + s_n_world * rd_center_loc.z;
    if (s_prev_ok > 0.5) {
        vec3 dloc_p = vec3(dot(rd_center, s_prev_T), dot(rd_center, s_prev_B), dot(rd_center, s_prev_N));
        if (dloc_p.z > 0.02) {
            vec2 puv = hemi_oct_encode(dloc_p) * 0.5 + 0.5;
            ivec2 pbin = clamp(ivec2(floor(puv * 8.0)), ivec2(0), ivec2(7));
            vec4 pr = texelFetch(u_sp_prev_rad, s_prev_probe * 8 + pbin, 0);
            if (pr.a > 1e-3) {
                vec3 prev_r = max(pr.rgb, vec3(0.0));
                rad = mix(rad, prev_r, 0.62);
                out_dist = mix(out_dist, clamp(pr.a, 0.05, max_trace), 0.50);
            }
        }
    } else {
        bool has_ws = false;
        vec3 ws_seed = sample_sdfgi_at(s_ro_safe, rd_center, true, has_ws);
        if (has_ws) {
            rad = mix(rad, ws_seed, 0.42);
        } else {
            vec3 ss_hdr = max(textureLod(u_hdr, s_chosen_uv, 0.0).rgb, vec3(0.0));
            vec3 ss_seed = min(ss_hdr * 0.28, vec3(0.55));
            rad = mix(rad, ss_seed, 0.32);
        }
    }

    imageStore(u_sp_rad_out, rad_px, vec4(rad, out_dist));
}
