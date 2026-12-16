// Compute baker for 2-Cascade 3D World Signed Distance Field (`64^3` R16_FLOAT D3)
// and matching 360-degree GPU 3D Surface Radiance Volume (`64^3` RGBA16_FLOAT D3).
// SDL_GPU SPIR-V compute descriptor sets:
//   - set = 0: read-only storage buffers (0=OBBs, 1=Hulls, 2=Planes)
//   - set = 1: read-write storage images (0=u_sdf_out r16f, 1=u_rad_out rgba16f)
//   - set = 2: uniform buffers (0=SDFBakeUBO)
#version 450

layout(local_size_x = 4, local_size_y = 4, local_size_z = 4) in;

struct SDF_OBB {
    vec4 center_pad;   // xyz = world center, w = shape_kind (0 = OBB box, 1 = ellipsoid/sphere)
    vec4 axis_x_hx;    // xyz = unit local X axis, w = half-extent X
    vec4 axis_y_hy;    // xyz = unit local Y axis, w = half-extent Y
    vec4 axis_z_hz;    // xyz = unit local Z axis, w = half-extent Z
    vec4 albedo_rough; // rgb = linear albedo, w = roughness
    vec4 emissive_pow; // rgb = linear HDR emission, w = flags
};

struct SDF_Hull {
    vec4 aabb_min_first; // xyz = world AABB min, w = float(first_plane)
    vec4 aabb_max_count; // xyz = world AABB max, w = float(plane_count)
    vec4 albedo_rough;   // rgb = linear albedo, w = roughness
    vec4 emissive_pow;   // rgb = linear HDR emission, w = flags
};

layout(std430, set = 0, binding = 0) readonly buffer OBBBuffer       { SDF_OBB  obbs[];   };
layout(std430, set = 0, binding = 1) readonly buffer HullBuffer      { SDF_Hull hulls[];  };
layout(std430, set = 0, binding = 2) readonly buffer PlaneBuffer     { vec4     planes[]; };
layout(std430, set = 0, binding = 3) readonly buffer CutSphereBuffer { vec4     cuts[];   };

layout(set = 1, binding = 0, r16f)    uniform writeonly image3D u_sdf_out;
layout(set = 1, binding = 1, rgba16f) uniform writeonly image3D u_rad_out;
layout(set = 1, binding = 2, rgba8)   uniform writeonly image3D u_norm_out;

layout(set = 2, binding = 0) uniform SDFBakeUBO {
    vec4  origin_step; // xyz = min world origin, w = voxel size (meters)
    uvec4 counts;      // x = dim (64), y = obb_count, z = hull_count, w = plane_count
    vec4  sun_dir_int; // xyz = unit vector TOWARD sun, w = has_sun (>0.5)
    vec4  sun_col_amb; // rgb = linear sun color * intensity, w = ambient floor
    vec4  sky_col_pad; // rgb = linear sky tint, w = f32(cut_sphere_count)
};

float sd_obb_n(vec3 p, SDF_OBB b, out vec3 out_n) {
    vec3 rel = p - b.center_pad.xyz;
    vec3 q = vec3(
        dot(rel, b.axis_x_hx.xyz),
        dot(rel, b.axis_y_hy.xyz),
        dot(rel, b.axis_z_hz.xyz)
    );
    vec3 half_ext = max(vec3(b.axis_x_hx.w, b.axis_y_hy.w, b.axis_z_hz.w), vec3(0.02));
    if (b.center_pad.w > 0.5) {
        if (abs(half_ext.x - half_ext.y) < 1e-3 && abs(half_ext.x - half_ext.z) < 1e-3) {
            float ql = length(q);
            vec3 ln = ql > 1e-6 ? (q / ql) : vec3(0.0, 1.0, 0.0);
            vec3 wn = b.axis_x_hx.xyz * ln.x + b.axis_y_hy.xyz * ln.y + b.axis_z_hz.xyz * ln.z;
            float l2 = dot(wn, wn);
            out_n = l2 > 1e-8 ? wn * inversesqrt(l2) : vec3(0.0, 1.0, 0.0);
            return ql - half_ext.x;
        }
        vec3 qn = q / half_ext;
        vec3 qg = qn / half_ext;
        float k0 = length(qn);
        float k1 = length(qg);
        if (k0 <= 1e-6 || k1 <= 1e-6) {
            out_n = vec3(0.0, 1.0, 0.0);
            return -min(half_ext.x, min(half_ext.y, half_ext.z));
        }
        vec3 ln = qg / k1;
        vec3 wn = b.axis_x_hx.xyz * ln.x + b.axis_y_hy.xyz * ln.y + b.axis_z_hz.xyz * ln.z;
        float l2 = dot(wn, wn);
        out_n = l2 > 1e-8 ? wn * inversesqrt(l2) : vec3(0.0, 1.0, 0.0);
        return k0 * (k0 - 1.0) / k1;
    }
    vec3 d = abs(q) - half_ext;
    vec3 ln;
    float max_d = max(d.x, max(d.y, d.z));
    if (max_d > 0.0) {
        vec3 md = max(d, vec3(0.0));
        vec3 s = vec3(q.x >= 0.0 ? 1.0 : -1.0, q.y >= 0.0 ? 1.0 : -1.0, q.z >= 0.0 ? 1.0 : -1.0);
        ln = md * s;
    } else if (d.x >= d.y && d.x >= d.z) {
        ln = vec3(q.x >= 0.0 ? 1.0 : -1.0, 0.0, 0.0);
    } else if (d.y >= d.z) {
        ln = vec3(0.0, q.y >= 0.0 ? 1.0 : -1.0, 0.0);
    } else {
        ln = vec3(0.0, 0.0, q.z >= 0.0 ? 1.0 : -1.0);
    }
    vec3 wn = b.axis_x_hx.xyz * ln.x + b.axis_y_hy.xyz * ln.y + b.axis_z_hz.xyz * ln.z;
    float l2 = dot(wn, wn);
    out_n = l2 > 1e-8 ? wn * inversesqrt(l2) : vec3(0.0, 1.0, 0.0);
    return length(max(d, vec3(0.0))) + min(max_d, 0.0);
}

float sd_aabb(vec3 p, vec3 bmin, vec3 bmax) {
    vec3 c = (bmin + bmax) * 0.5;
    vec3 h = max((bmax - bmin) * 0.5, vec3(0.01));
    vec3 d = abs(p - c) - h;
    return length(max(d, vec3(0.0))) + min(max(d.x, max(d.y, d.z)), 0.0);
}

float eval_point_sdf_shadow(vec3 p, uint n_obb, uint n_hull, uint max_planes, uint n_cuts, float max_d) {
    float best = max_d;
    for (uint i = 0u; i < n_obb; ++i) {
        vec3 n_tmp;
        best = min(best, sd_obb_n(p, obbs[i], n_tmp));
        if (n_cuts == 0u && best <= 0.0) return best;
    }
    for (uint i = 0u; i < n_hull; ++i) {
        SDF_Hull h = hulls[i];
        float aabb_d = sd_aabb(p, h.aabb_min_first.xyz, h.aabb_max_count.xyz);
        if (aabb_d >= best) continue;
        uint first_p = uint(max(h.aabb_min_first.w + 0.5, 0.0));
        uint cnt_p   = uint(max(h.aabb_max_count.w + 0.5, 0.0));
        if (cnt_p == 0u || first_p > max_planes || cnt_p > max_planes - first_p) {
            best = min(best, aabb_d);
            continue;
        }
        float hull_d = -max_d;
        for (uint pi = 0u; pi < cnt_p; ++pi) {
            vec4 pl = planes[first_p + pi];
            hull_d = max(hull_d, dot(pl.xyz, p) + pl.w);
        }
        best = min(best, hull_d);
        if (n_cuts == 0u && best <= 0.0) return best;
    }
    for (uint ci = 0u; ci < n_cuts; ++ci) {
        vec4 cut = cuts[ci];
        float carve_d = cut.w - length(p - cut.xyz);
        best = max(best, carve_d);
    }
    return best;
}

void main() {
    uvec3 gid = gl_GlobalInvocationID;
    uint dim = counts.x;
    if (gid.x >= dim || gid.y >= dim || gid.z >= dim) return;

    vec3 world_p = origin_step.xyz + (vec3(gid) + vec3(0.5)) * origin_step.w;
    float max_d = origin_step.w * float(dim);
    float best_d = max_d;
    vec3 best_n = vec3(0.0, 1.0, 0.0);
    vec3 best_albedo = vec3(0.65);
    vec3 best_emissive = vec3(0.0);

    uint n_obb = counts.y;
    for (uint i = 0u; i < n_obb; ++i) {
        vec3 on;
        float od = sd_obb_n(world_p, obbs[i], on);
        if (od < best_d) {
            best_d = od;
            best_n = on;
            best_albedo = obbs[i].albedo_rough.rgb;
            best_emissive = obbs[i].emissive_pow.rgb;
        }
    }

    uint n_hull = counts.z;
    uint max_planes = counts.w;
    for (uint i = 0u; i < n_hull; ++i) {
        SDF_Hull h = hulls[i];
        float aabb_d = sd_aabb(world_p, h.aabb_min_first.xyz, h.aabb_max_count.xyz);
        if (aabb_d >= best_d) continue;

        uint first_p = uint(max(h.aabb_min_first.w + 0.5, 0.0));
        uint cnt_p   = uint(max(h.aabb_max_count.w + 0.5, 0.0));
        if (cnt_p == 0u || first_p > max_planes || cnt_p > max_planes - first_p) {
            if (aabb_d < best_d) {
                best_d = aabb_d;
                best_albedo = h.albedo_rough.rgb;
                best_emissive = h.emissive_pow.rgb;
            }
            continue;
        }
        float hull_d = -max_d;
        vec3 hull_n = vec3(0.0, 1.0, 0.0);
        for (uint pi = 0u; pi < cnt_p; ++pi) {
            vec4 pl = planes[first_p + pi];
            float pd = dot(pl.xyz, world_p) + pl.w;
            if (pd > hull_d) {
                hull_d = pd;
                hull_n = pl.xyz;
            }
        }
        // Outside the convex hull (`hull_d > 0`), combine with the exact Euclidean AABB distance
        // so axis-aligned CSG box corners use true Euclidean distance instead of L-infinity squares!
        float eff_hull_d = (hull_d > 0.0) ? max(hull_d, aabb_d) : hull_d;
        if (eff_hull_d < best_d) {
            best_d = eff_hull_d;
            best_n = hull_n;
            best_albedo = h.albedo_rough.rgb;
            best_emissive = h.emissive_pow.rgb;
        }
    }

    uint n_cuts = uint(max(sky_col_pad.w + 0.5, 0.0));
    for (uint ci = 0u; ci < n_cuts; ++ci) {
        vec4 cut = cuts[ci];
        vec3 dvec = world_p - cut.xyz;
        float dlen = length(dvec);
        float carve_d = cut.w - dlen;
        if (carve_d > best_d) {
            best_d = carve_d;
            best_n = dlen > 1e-4 ? -(dvec / dlen) : vec3(0.0, 1.0, 0.0);
        }
    }

    imageStore(u_sdf_out, ivec3(gid), vec4(clamp(best_d, -max_d, max_d), 0.0, 0.0, 0.0));

    // Directional Air-Side Surface Radiance + World Normal Volume:
    // Strictly fills only exterior air-side voxels near real surfaces; 14-step adaptive sphere-trace
    // sun shadow guarantees 0.25m-0.40m walls/roofs never get skipped by shadow step gaps.
    vec4 rad_out  = vec4(min(max(best_emissive, vec3(0.0)), vec3(65000.0)), 0.0);
    vec4 norm_out = vec4(0.5, 1.0, 0.5, 0.0);
    if (best_d > 0.002 && best_d < origin_step.w * 1.25) {
        float sh_bias = min(origin_step.w * 0.45, 0.15);
        vec3 surf_p = world_p + best_n * (max(0.0, -best_d) + sh_bias);
        float sun_vis = 1.0;
        float ndotl = 0.0;
        if (sun_dir_int.w > 0.5) {
            ndotl = max(dot(best_n, sun_dir_int.xyz), 0.0);
            if (ndotl > 0.01) {
                float t_sh = sh_bias;
                float t_sh_max = origin_step.w * float(dim);
                float sh_hit = min(origin_step.w * 0.14, 0.04);
                float sh_min = min(origin_step.w * 0.35, 0.14);
                for (int s = 0; s < 20; ++s) {
                    if (t_sh >= t_sh_max) break;
                    float ds = eval_point_sdf_shadow(surf_p + sun_dir_int.xyz * t_sh, n_obb, n_hull, max_planes, n_cuts, max_d);
                    if (ds < sh_hit) {
                        sun_vis = 0.0;
                        break;
                    }
                    sun_vis = min(sun_vis, clamp(ds / (origin_step.w * 0.65), 0.0, 1.0));
                    t_sh += max(ds * 0.85, sh_min);
                }
            }
        }
        const float INV_PI = 0.318309886;
        vec3 direct_lit = (best_albedo * INV_PI) * (sun_col_amb.rgb * (ndotl * sun_vis)) + best_albedo * (sky_col_pad.rgb * sun_col_amb.w);
        vec3 rad = direct_lit + best_emissive * 0.30;
        rad_out  = vec4(min(max(rad, vec3(0.0)), vec3(65000.0)), 1.0);
        norm_out = vec4(best_n * 0.5 + 0.5, 1.0);
    }
    imageStore(u_rad_out, ivec3(gid), rad_out);
    imageStore(u_norm_out, ivec3(gid), norm_out);
}
