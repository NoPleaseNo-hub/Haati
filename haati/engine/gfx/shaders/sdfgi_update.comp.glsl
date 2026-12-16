// 2-Cascade 360° Toroidal Cascaded SDFGI Compute Updater (Godot-style World Radiance Cache)
// Cascade 0: 16x8x16 @ 2.0m spacing (32x16x32m)
// Cascade 1: 16x8x16 @ 5.5m spacing (88x44x88m)
// Total = 4096 probes packed into 64x64 atlas of 8x8 tiles (6x6 octahedral interior + 1px mirror gutter).
// Also serves as the 360° persistent World Radiance Cache for Screen-Probe Lumen & Radiance Cascades.
#version 450

layout(local_size_x = 8, local_size_y = 8, local_size_z = 1) in;

layout(set = 0, binding = 0) uniform sampler2D u_prev_rad;
layout(set = 0, binding = 1) uniform sampler2D u_prev_vis;
layout(set = 0, binding = 2) uniform sampler2D u_prev_meta;
layout(set = 0, binding = 3) uniform sampler3D u_world_sdf_near;
layout(set = 0, binding = 4) uniform sampler3D u_world_sdf_far;
layout(set = 0, binding = 5) uniform sampler3D u_world_rad_near;
layout(set = 0, binding = 6) uniform sampler3D u_world_rad_far;
layout(set = 0, binding = 7) uniform sampler3D u_world_norm_near;
layout(set = 0, binding = 8) uniform sampler3D u_world_norm_far;

#include "gi_common.glsl"
#include "brickmap_common.glsl"

layout(std430, set = 0, binding = 9)  readonly buffer SuperGrid    { uvec2     bm_super[]; };
layout(std430, set = 0, binding = 10) readonly buffer BrickGrid    { uint      bm_grid[]; };
layout(std430, set = 0, binding = 11) readonly buffer BrickGeomBuf { BrickGeom bm_geom[]; };
layout(std430, set = 0, binding = 12) readonly buffer BrickRadBuf  { BrickRad  bm_rad[]; };

layout(set = 1, binding = 0, rgba16f) uniform writeonly image2D u_dst_rad;
layout(set = 1, binding = 1, rgba16f) uniform writeonly image2D u_dst_vis;
layout(set = 1, binding = 2, rgba16f) uniform writeonly image2D u_dst_meta;

layout(set = 2, binding = 0) uniform SDFGIUpdateUBO {
    ivec4 origin_cell[2];       // xyz = current toroidal origin cell
    ivec4 prev_origin_cell[2];  // xyz = previous toroidal origin cell
    vec4  spacings;             // x = c0 spacing, y = c1 spacing, z = c0 max reloc, w = c1 max reloc
    vec4  update_params;        // x = frame_idx, y = force_all (>0.5), z = base_hysteresis, w = emitter_count
    vec4  sdf_info;             // x = has_sdf (>0.5), y = dfao_int, z = near_inv_ext, w = far_inv_ext
    vec4  sdf_near_origin_step; // xyz = near origin, w = near step
    vec4  sdf_far_origin_step;  // xyz = far origin, w = far step
    vec4  bm_origin_voxel;      // xyz = brickmap min origin, w = voxel size (0.20m)
    vec4  bm_info;              // x = active (>0.5), y = brick_count, z = inv_voxel, w = unused
    vec4  sky_top;              // rgb = sky top, w = void_mode
    vec4  sky_horizon;          // rgb = sky horizon, w = unused
    LumenEmitter emitters[32];
};

shared vec3  s_ray_dir[128];
shared vec3  s_ray_rad[128];
shared float s_ray_dist[128];
shared vec4  s_tile_rad[64];
shared vec4  s_tile_vis[64];
shared vec3  s_probe_pos;
shared vec4  s_meta;
shared ivec3 s_wc;
shared float s_skip_copy;
shared float s_scrolled;

vec3 oct_decode(vec2 e) {
    vec3 v = vec3(e.xy, 1.0 - abs(e.x) - abs(e.y));
    if (v.z < 0.0) {
        v.xy = (vec2(1.0) - abs(v.yx)) * oct_sign_nz(v.xy);
    }
    return normalize(v);
}

vec3 fib_sphere_dir(int idx, float phase_rot) {
    float n = 128.0;
    float y = 1.0 - (float(idx) + 0.5) * (2.0 / n);
    float r = sqrt(max(1.0 - y * y, 0.0));
    float phi = float(idx) * 2.39996323 + phase_rot;
    return vec3(cos(phi) * r, y, sin(phi) * r);
}

vec3 eval_sky_or_void(vec3 dir) {
    if (sky_top.w > 0.5) return vec3(0.0);
    float up = clamp(dir.y * 0.5 + 0.5, 0.0, 1.0);
    return mix(sky_horizon.rgb, sky_top.rgb, smoothstep(0.25, 0.95, up));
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

vec3 eval_sdf_grad(vec3 wp) {
    float e = max(sdf_near_origin_step.w * 0.65, 0.16);
    float dx = sample_sdf_dist_only(wp + vec3(e, 0.0, 0.0)) - sample_sdf_dist_only(wp - vec3(e, 0.0, 0.0));
    float dy = sample_sdf_dist_only(wp + vec3(0.0, e, 0.0)) - sample_sdf_dist_only(wp - vec3(0.0, e, 0.0));
    float dz = sample_sdf_dist_only(wp + vec3(0.0, 0.0, e)) - sample_sdf_dist_only(wp - vec3(0.0, 0.0, e));
    vec3 g = vec3(dx, dy, dz);
    float l2 = dot(g, g);
    return l2 > 1e-8 ? g * inversesqrt(l2) : vec3(0.0, 1.0, 0.0);
}

vec3 eval_emitters_at_surface(vec3 P_world, vec3 N_world, int n_emit) {
    vec3 acc = vec3(0.0);
    float near_step = max(sdf_near_origin_step.w, 0.1);
    float sh_min_step = max(near_step * 0.6, 0.15);
    float slab_margin = near_step * 0.28;
    vec3 sh_origin = P_world + N_world * max(near_step * 0.85, 0.22);

    for (int ei = 0; ei < n_emit; ++ei) {
        vec3 to_l = emitters[ei].pos_radius.xyz - P_world;
        float radius = max(emitters[ei].pos_radius.w, 0.35);
        float d2 = dot(to_l, to_l);
        if (d2 >= radius * radius) continue;

        float dist = sqrt(max(d2, 1e-4));
        vec3 L = to_l / dist;
        float ndotl = clamp(dot(N_world, L), 0.0, 1.0);
        if (ndotl <= 0.004) continue;

        float norm_d = dist / radius;
        float win = clamp(1.0 - norm_d * norm_d * norm_d * norm_d, 0.0, 1.0);
        win *= win;
        float src_r = max(emitters[ei].rad_kind.w, 0.25);
        float att = win / (1.0 + d2 * 0.38);

        float vis = 1.0;
        if (sdf_info.x > 0.5 && dist > src_r + 0.15) {
            float sh_end = max(dist - max(src_r * 1.1, 0.32), 0.12);
            float t_s = max(near_step * 0.55, 0.14);
            for (int s = 0; s < 8; ++s) {
                if (t_s >= sh_end) break;
                float sd = sample_sdf_dist_only(sh_origin + L * t_s);
                float sd_eff = sd - slab_margin;
                if (sd_eff <= 0.0) {
                    vis = 0.0;
                    break;
                }
                vis = min(vis, clamp(4.2 * sd_eff / max(t_s, 0.15), 0.0, 1.0));
                if (vis <= 0.01) break;
                t_s += max(sd * 0.88, sh_min_step);
            }
        }
        acc += max(emitters[ei].rad_kind.rgb, vec3(0.0)) * (ndotl * att * vis);
    }
    return acc * 0.65;
}

#define BM_INCLUDE_TRACE_HELPERS
#define BM_INCLUDE_FULL_DDA
#include "brickmap_common.glsl"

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

vec3 sample_prev_cache_cascade(int cascade, vec3 wp_hit, vec3 N_dir) {
    if (update_params.y > 1.5) return vec3(0.0);
    float sp = (cascade == 0) ? spacings.x : spacings.y;
    ivec3 org = prev_origin_cell[cascade].xyz;
    vec3 wp_q = wp_hit + N_dir * min(sp * 0.38, 0.55);
    vec3 fcell = wp_q / sp - vec3(org);
    if (any(lessThan(fcell, vec3(0.0))) || any(greaterThanEqual(fcell, vec3(16.0, 8.0, 16.0)))) {
        return vec3(0.0);
    }
    ivec3 c0 = clamp(ivec3(floor(fcell)), ivec3(0), ivec3(15, 7, 15));
    ivec3 wc = org + c0;
    int tx = pos_mod(wc.x, 16);
    int ty = pos_mod(wc.y, 8);
    int tz = pos_mod(wc.z, 16);
    int p_idx = cascade * 2048 + ty * 256 + tz * 16 + tx;
    ivec2 pc = ivec2(p_idx & 63, p_idx >> 6);
    vec4 meta = texelFetch(u_prev_meta, pc, 0);
    if (meta.w < 0.0) return vec3(0.0);
    vec3 p_pos = (vec3(wc) + vec3(0.5)) * sp + meta.xyz;
    if (dot(p_pos - wp_hit, N_dir) <= -0.05) return vec3(0.0);
    float vis_w = segment_wall_visibility(wp_hit + N_dir * 0.14, p_pos);
    if (vis_w <= 0.02) return vec3(0.0);
    vec2 oct_uv = oct_encode(N_dir) * 0.5 + 0.5;
    vec2 px = vec2(pc * 8) + vec2(1.0) + oct_uv * 6.0;
    vec3 prev_c = texture(u_prev_rad, px / 512.0).rgb;
    if (any(isnan(prev_c)) || any(isinf(prev_c))) return vec3(0.0);
    return max(prev_c, vec3(0.0)) * vis_w;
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
    vec3 vn_raw = n_enc.rgb * 2.0 - vec3(1.0);
    float vnl2 = dot(vn_raw, vn_raw);
    vec3 vn = (vnl2 > 1e-6) ? (vn_raw * inversesqrt(vnl2)) : -rd;
    out_n = vn;
    // Directional surface gate: never pull sunlit top-side radiance onto an underside hit.
    float side = smoothstep(0.02, 0.28, dot(vn, -rd));
    return max(rad.rgb / max(rad.a, 0.30), vec3(0.0)) * side;
}

void main() {
    ivec2 probe_rc = ivec2(gl_WorkGroupID.xy);
    ivec2 local_xy = ivec2(gl_LocalInvocationID.xy);
    int tid = local_xy.y * 8 + local_xy.x;

    int probe_idx = probe_rc.y * 64 + probe_rc.x;
    int cascade = probe_idx >> 11;
    int lp = probe_idx & 2047;
    int ty = lp >> 8;
    int tz = (lp >> 4) & 15;
    int tx = lp & 15;

    if (tid == 0) {
        ivec3 org = origin_cell[cascade].xyz;
        ivec3 prev_org = prev_origin_cell[cascade].xyz;
        ivec3 wc = org + ivec3(
            pos_mod(tx - org.x, 16),
            pos_mod(ty - org.y, 8),
            pos_mod(tz - org.z, 16)
        );
        s_wc = wc;
        bool scrolled_in = (wc.x < prev_org.x || wc.x >= prev_org.x + 16 ||
                            wc.y < prev_org.y || wc.y >= prev_org.y + 8 ||
                            wc.z < prev_org.z || wc.z >= prev_org.z + 16);
        s_scrolled = scrolled_in ? 1.0 : 0.0;

        uint fidx = uint(max(update_params.x + 0.5, 0.0));
        bool cold_all = update_params.y > 1.5;
        bool near_all = (update_params.y > 0.75) && (cascade == 0);
        bool active_slice = ((uint(probe_idx) & 3u) == (fidx & 3u));

        if (!cold_all && !near_all && !scrolled_in && !active_slice) {
            s_skip_copy = 1.0;
            s_meta = texelFetch(u_prev_meta, probe_rc, 0);
        } else {
            s_skip_copy = 0.0;
            float sp = (cascade == 0) ? spacings.x : spacings.y;
            float max_reloc = (cascade == 0) ? spacings.z : spacings.w;
            vec3 nom = (vec3(wc) + vec3(0.5)) * sp;
            vec3 cur = nom;
            if (bm_info.x > 0.5) {
                // Consistent world-anchored brickmap relocation across 14 directions (6 cardinal + 8 diagonal)
                // and 3 radii up to max_reloc so probes embedded in angled walls/thick slabs escape cleanly.
                if (bm_voxel_is_solid(cur)) {
                    const vec3 CARD[6] = vec3[6](
                        vec3(1,0,0), vec3(-1,0,0), vec3(0,1,0), vec3(0,-1,0), vec3(0,0,1), vec3(0,0,-1)
                    );
                    const float D = 0.57735027;
                    const vec3 RELOC_DIRS[14] = vec3[14](
                        vec3( 1, 0, 0), vec3(-1, 0, 0), vec3( 0, 1, 0), vec3( 0,-1, 0), vec3( 0, 0, 1), vec3( 0, 0,-1),
                        vec3( D, D, D), vec3(-D, D, D), vec3( D,-D, D), vec3(-D,-D, D),
                        vec3( D, D,-D), vec3(-D, D,-D), vec3( D,-D,-D), vec3(-D,-D,-D)
                    );
                    const float RADII[3] = float[3](0.28, 0.56, 0.84);
                    bool freed = false;
                    int best_clear = -1;
                    vec3 best_cand = cur;
                    for (int pass_r = 0; pass_r < 3 && !freed; ++pass_r) {
                        float step_m = min(RADII[pass_r], max_reloc);
                        if (step_m <= 0.05) continue;
                        for (int k = 0; k < 14; ++k) {
                            vec3 cand = nom + RELOC_DIRS[k] * step_m;
                            if (length(cand - nom) <= max_reloc + 1e-4 && !bm_voxel_is_solid(cand)) {
                                int clear_cnt = 0;
                                for (int nb = 0; nb < 6; ++nb) {
                                    if (!bm_voxel_is_solid(cand + CARD[nb] * 0.24)) clear_cnt += 1;
                                }
                                if (clear_cnt > best_clear) {
                                    best_clear = clear_cnt;
                                    best_cand = cand;
                                    freed = true;
                                }
                            }
                        }
                    }
                    if (!freed) {
                        s_probe_pos = nom;
                        s_meta = vec4(0.0, 0.0, 0.0, -1.0);
                    } else {
                        s_probe_pos = best_cand;
                        s_meta = vec4(best_cand - nom, 1.0);
                    }
                } else {
                    s_probe_pos = cur;
                    s_meta = vec4(0.0, 0.0, 0.0, 1.0);
                }
            } else if (sdf_info.x > 0.5) {
                float clear_target = min(sp * 0.30, 0.48);
                for (int r = 0; r < 3; ++r) {
                    float d = sample_sdf_dist_only(cur);
                    if (d >= clear_target) break;
                    vec3 g = eval_sdf_grad(cur);
                    float push = min((clear_target + 0.03) - d, max_reloc);
                    vec3 cand = cur + g * push;
                    vec3 off = cand - nom;
                    float olen = length(off);
                    if (olen > max_reloc && olen > 1e-5) {
                        cand = nom + (off / olen) * max_reloc;
                    }
                    cur = cand;
                }
                float d_final = sample_sdf_dist_only(cur);
                if (d_final < -0.10) {
                    s_probe_pos = nom;
                    s_meta = vec4(0.0, 0.0, 0.0, -1.0);
                } else {
                    s_probe_pos = cur;
                    s_meta = vec4(cur - nom, 1.0);
                }
            } else {
                s_probe_pos = nom;
                s_meta = vec4(0.0, 0.0, 0.0, 1.0);
            }
        }
    }
    barrier();

    ivec2 dst_px = probe_rc * 8 + local_xy;
    if (s_skip_copy > 0.5) {
        imageStore(u_dst_rad, dst_px, texelFetch(u_prev_rad, dst_px, 0));
        imageStore(u_dst_vis, dst_px, texelFetch(u_prev_vis, dst_px, 0));
        if (tid == 0) {
            imageStore(u_dst_meta, probe_rc, s_meta);
        }
        return;
    }

    if (s_meta.w < 0.0) {
        imageStore(u_dst_rad, dst_px, vec4(0.0, 0.0, 0.0, 1.0));
        imageStore(u_dst_vis, dst_px, vec4(0.0, 0.0, 0.0, 0.0));
        if (tid == 0) {
            imageStore(u_dst_meta, probe_rc, s_meta);
        }
        return;
    }

    float sp = (cascade == 0) ? spacings.x : spacings.y;
    float max_ray_d = clamp(sp * 12.0, 10.0, 48.0);
    float phase = fract(dot(vec3(s_wc), vec3(0.75487766, 0.56984029, 0.43015971))) * 6.2831853;

    for (int pass = 0; pass < 2; ++pass) {
        int ridx = tid + pass * 64;
        vec3 rd = fib_sphere_dir(ridx, phase);

        vec3 ray_rad = eval_sky_or_void(rd);
        float ray_hit_d = max_ray_d;

        if (bm_info.x > 0.5) {
            vec3 bm_rad_hit, bm_n;
            float bm_d;
            bool bm_esc, bm_tmax;
            if (trace_brickmap_dda(s_probe_pos, rd, 0.0, max_ray_d, bm_rad_hit, bm_d, bm_n, bm_esc, bm_tmax)) {
                vec3 surf_rad = bm_rad_hit;
                if (update_params.y < 1.5) {
                    vec3 wp_hit = s_probe_pos + rd * bm_d;
                    int mb_c = (s_scrolled > 0.5) ? 1 : cascade;
                    surf_rad += sample_prev_cache_cascade(mb_c, wp_hit, bm_n) * 0.16;
                }
                ray_rad = surf_rad / (vec3(1.0) + surf_rad * 0.12);
                ray_hit_d = bm_d;
            } else if (bm_tmax && !bm_esc) {
                // Only borrow far cascade radiance when the endpoint is unoccluded from the probe (prevents dark-room bleed).
                vec3 end_p = s_probe_pos + rd * (max_ray_d * 0.85);
                bool has_roof = bm_has_overhead_roof(end_p);
                vec3 far_c = (!has_roof && update_params.y < 1.5 && segment_brickmap_visible(s_probe_pos, end_p, false) > 0.5)
                    ? sample_prev_cache_cascade(1, end_p, -rd)
                    : vec3(0.0);
                ray_rad = far_c;
            } else if (!bm_esc) {
                ray_rad = vec3(0.0);
            }
        } else if (sdf_info.x > 0.5) {
            float t = 0.08;
            float hit_bias = max(sdf_near_origin_step.w * 0.44, 0.075);
            float min_step = max(sdf_near_origin_step.w * 0.34, 0.055);
            bool hit = false;
            bool hit_near = true;
            bool escaped = false;
            float last_d = 100.0;
            vec3 wp_hit = s_probe_pos;

            for (int s = 0; s < 24; ++s) {
                if (t >= max_ray_d) {
                    escaped = true;
                    break;
                }
                vec3 wp = s_probe_pos + rd * t;
                vec3 n_uvw = (wp - sdf_near_origin_step.xyz) * sdf_info.z;
                vec3 f_uvw = (wp - sdf_far_origin_step.xyz) * sdf_info.w;
                bool in_near = all(greaterThanEqual(n_uvw, vec3(0.02))) && all(lessThanEqual(n_uvw, vec3(0.98)));
                bool in_far  = all(greaterThanEqual(f_uvw, vec3(0.01))) && all(lessThanEqual(f_uvw, vec3(0.99)));

                float d = 100.0;
                bool is_n = true;
                if (in_near) {
                    d = texture(u_world_sdf_near, n_uvw).r;
                } else if (in_far) {
                    d = texture(u_world_sdf_far, f_uvw).r;
                    is_n = false;
                } else {
                    escaped = true;
                    break;
                }
                last_d = d;
                if (t > 0.12 && d <= hit_bias) {
                    hit = true;
                    hit_near = is_n;
                    wp_hit = wp - rd * max(-d, 0.0);
                    ray_hit_d = t;
                    break;
                }
                t += max(d * 0.80, min_step);
            }

            if (hit) {
                vec3 surf_n;
                vec3 surf_rad = sample_directional_surface_radiance(wp_hit, rd, hit_near, surf_n);
                int n_emit = min(int(update_params.w + 0.5), 32);
                if (n_emit > 0) {
                    surf_rad += eval_emitters_at_surface(wp_hit - rd * 0.12, surf_n, n_emit);
                }
                if (update_params.y < 1.5 && s_scrolled < 0.5) {
                    surf_rad += sample_prev_cache_cascade(cascade, wp_hit, surf_n) * 0.38;
                }
                ray_rad = surf_rad / (vec3(1.0) + surf_rad * 0.12);
            } else if (!escaped) {
                ray_rad *= smoothstep(0.55, 1.40, last_d);
            }
        }

        s_ray_dir[ridx]  = rd;
        s_ray_rad[ridx]  = max(ray_rad, vec3(0.0));
        s_ray_dist[ridx] = min(ray_hit_d, sp * 2.4);
    }
    barrier();

    bool is_interior = (local_xy.x >= 1 && local_xy.x <= 6 && local_xy.y >= 1 && local_xy.y <= 6);
    if (is_interior) {
        vec2 o_uv = ((vec2(local_xy - ivec2(1)) + vec2(0.5)) / 6.0) * 2.0 - vec2(1.0);
        vec3 texel_dir = oct_decode(o_uv);

        vec3 irr_sum = vec3(0.0);
        float w_irr = 0.0;
        float d_sum = 0.0;
        float d2_sum = 0.0;
        float d_min = sp * 2.4;
        float w_vis = 0.0;

        for (int r = 0; r < 128; ++r) {
            float nd = max(dot(texel_dir, s_ray_dir[r]), 0.0);
            if (nd > 1e-4) {
                irr_sum += s_ray_rad[r] * nd;
                w_irr   += nd;
                float nd2  = nd * nd;
                float nd4  = nd2 * nd2;
                float nd8  = nd4 * nd4;
                float nd16 = nd8 * nd8;
                float vw   = nd16 * nd8 * nd4;
                float rd_m = s_ray_dist[r];
                d_sum  += rd_m * vw;
                d2_sum += (rd_m * rd_m) * vw;
                w_vis  += vw;
                if (nd > 0.55) {
                    d_min = min(d_min, rd_m);
                }
            }
        }

        vec3 new_irr = max(irr_sum / max(w_irr, 1e-4), vec3(0.0));
        float mean_d = (w_vis > 1e-5) ? (d_sum / w_vis) : (sp * 2.4);
        float mean_d2 = (w_vis > 1e-5) ? (d2_sum / w_vis) : (mean_d * mean_d);
        vec4 new_vis = vec4(mean_d, mean_d2, d_min, 1.0);

        float hyst = clamp(update_params.z, 0.0, 0.92);
        if (update_params.y > 1.5 || s_scrolled > 0.5) {
            hyst = 0.0;
        } else if (update_params.y > 0.75) {
            hyst = 0.45;
        } else if (update_params.y > 0.25) {
            hyst = 0.62;
        }
        float eff_hyst = hyst;
        if (eff_hyst > 0.01) {
            vec4 prev_rad = texelFetch(u_prev_rad, dst_px, 0);
            vec4 prev_vis = texelFetch(u_prev_vis, dst_px, 0);
            bool rad_ok = !any(isnan(prev_rad.rgb)) && !any(isinf(prev_rad.rgb)) && prev_rad.a > 0.5;
            bool vis_ok = !any(isnan(prev_vis)) && !any(isinf(prev_vis)) && prev_vis.a > 0.5;
            s_tile_rad[tid] = vec4(rad_ok ? mix(new_irr, max(prev_rad.rgb, vec3(0.0)), eff_hyst) : new_irr, 1.0);
            s_tile_vis[tid] = vis_ok ? mix(new_vis, prev_vis, eff_hyst) : new_vis;
        } else {
            // Cold-start / scrolled-in probe: never touch prev atlas (prevents Inf * 0.0 = NaN poisoning!).
            s_tile_rad[tid] = vec4(new_irr, 1.0);
            s_tile_vis[tid] = new_vis;
        }
    }
    barrier();

    if (!is_interior) {
        ivec2 src = local_xy;
        bool bx = (local_xy.x == 0 || local_xy.x == 7);
        bool by = (local_xy.y == 0 || local_xy.y == 7);
        if (bx && by) {
            src.x = (local_xy.x == 0) ? 6 : 1;
            src.y = (local_xy.y == 0) ? 6 : 1;
        } else if (by) {
            src.x = 7 - local_xy.x;
            src.y = (local_xy.y == 0) ? 1 : 6;
        } else {
            src.x = (local_xy.x == 0) ? 1 : 6;
            src.y = 7 - local_xy.y;
        }
        int src_tid = src.y * 8 + src.x;
        s_tile_rad[tid] = s_tile_rad[src_tid];
        s_tile_vis[tid] = s_tile_vis[src_tid];
    }
    barrier();

    imageStore(u_dst_rad, dst_px, s_tile_rad[tid]);
    imageStore(u_dst_vis, dst_px, s_tile_vis[tid]);
    if (tid == 0) {
        imageStore(u_dst_meta, probe_rc, s_meta);
    }
}
