// Shared lighting, attenuation, and 16-tile 4096x4096 shadow atlas sampling
// for Haati's built-in "lit" shader and custom surface shaders (PBR, Specular,
// Material Studio). Include after `#version 450` and set-2 user texture bindings `0..9`.
//
// SDL_GPU SPIR-V convention:
//   - Fragment sampled textures: set = 2 (0..9 user textures, 10=u_probe_atlas, 11=u_shadow_map, 12..13 reserved, 14=u_world_sdf_near, 15=u_world_sdf_far)
//   - Fragment uniform buffers:  set = 3 (binding 0 = LightUBO, binding 1 = MaterialUBO)

#ifndef HAATI_LIGHTING_COMMON_GLSL
#define HAATI_LIGHTING_COMMON_GLSL

layout(set = 2, binding = 10) uniform sampler2D u_probe_atlas;
layout(set = 2, binding = 11) uniform sampler2DShadow u_shadow_map;
layout(set = 2, binding = 14) uniform sampler3D u_world_sdf_near;
layout(set = 2, binding = 15) uniform sampler3D u_world_sdf_far;

#define MAX_LIGHTS 64
#define MAX_PROBES 32

struct GpuLight {
    vec4 pos_type;    // xyz = position, w = kind (0 dir, 1 point, 2 spot)
    vec4 dir_range;   // xyz = normalized travel direction, w = range
    vec4 color_outer; // rgb premultiplied by intensity, w = cos outer half-angle
    vec4 params;      // x = cos inner half-angle, y = shadow flag (<-1.5 casts), z = shadow_strength, w = shadow_bias
};

struct GpuProbe {
    vec4 pos_radius;   // xyz = probe world pos, w = influence radius (<= 0 inactive)
    vec4 box_min_int;  // xyz = parallax AABB min, w = intensity
    vec4 box_max_slot; // xyz = parallax AABB max, w = slot (0..63) + (box_proj ? 128.0 : 0.0)
};

layout(set = 3, binding = 0) uniform LightUBO {
    vec4 ambient_count;     // x = ambient floor, y = light count, z = delta_time (s), w = preview debug mode (0 = final)
    vec4 cam_pos;           // xyz = camera world position, w = elapsed time (s)
    GpuLight lights[MAX_LIGHTS];
    mat4 shadow_mats[16];   // 0..2 dir CSM, 3 spot, 4..9 point0, 10..15 point1
    vec4 cascade_splits;    // xyz = cascade max dists from cam, w = spot caster light index (<0 if none)
    vec4 shadow_atlas_info; // x = 1.0/atlas_dim, y = dir_enabled (>0.5), z = spot_alpha (0..1), w = any_enabled (>0.5)
    vec4 point_shadow_info; // x = point0 light idx (<0 none), y = point1 light idx (<0 none), z = p0_alpha (0..1), w = p1_alpha (0..1)
    vec4 probe_info;        // x = active count (0..32), y = spec_intensity, z = diffuse_gi_intensity, w = enabled (>0.5)
    vec4 probe_sky_top;       // rgb = linear sky top color, w = 1.0 / 2048.0
    vec4 probe_sky_horizon;   // rgb = linear sky horizon color, w = gi_active (>0.5 when GI solver is active)
    GpuProbe probes[MAX_PROBES];
    vec4 sdf_info;             // x = enabled (>0.5), y = dfao_intensity, z = near_inv_extent, w = far_inv_extent
    vec4 sdf_near_origin_step; // xyz = near min origin, w = near voxel size
    vec4 sdf_far_origin_step;  // xyz = far min origin,  w = far voxel size
};

// Engine frame timing & Material Studio preview debug mode (packed in LightUBO padding lanes).
float haati_time()       { return cam_pos.w; }
float haati_dt()         { return ambient_count.z; }
int   haati_debug_mode() { return int(round(ambient_count.w)); }

// Smooth falloff: 1 at the light, 0 at range.
float light_attenuation(GpuLight l, vec3 to_frag, float dist) {
    if (l.pos_type.w < 0.5) return 1.0; // directional
    float range = max(l.dir_range.w, 1e-4);
    float ratio = dist / range;
    float a = clamp(1.0 - ratio * ratio, 0.0, 1.0);
    a *= a;
    if (l.pos_type.w > 1.5) { // spot: fade between inner and outer cone
        float cos_a = dot(to_frag, l.dir_range.xyz);
        float inner = l.params.x;
        float outer = l.color_outer.w;
        a *= clamp((cos_a - outer) / max(inner - outer, 1e-4), 0.0, 1.0);
    }
    return a;
}

// Returns (uv_x, uv_y, uv_span) of tile 0..15 in the 4096x4096 variable-resolution shadow atlas:
//   0..2  : 2048x2048 Directional CSM cascades (span 0.5)
//   3     : 1024x1024 Primary Spot light       (span 0.25)
//   4..15 :  512x512  Point0 / Point1 faces    (span 0.125)
vec3 shadow_tile_rect(int tile) {
    if (tile == 0) return vec3(0.0, 0.0, 0.5);
    if (tile == 1) return vec3(0.5, 0.0, 0.5);
    if (tile == 2) return vec3(0.0, 0.5, 0.5);
    if (tile == 3) return vec3(0.5, 0.5, 0.25);
    int idx = tile - 4;
    if (idx < 4) {
        return vec3(0.75 + float(idx % 2) * 0.125, 0.5 + float(idx / 2) * 0.125, 0.125);
    }
    int k = idx - 4;
    return vec3(0.5 + float(k % 4) * 0.125, 0.75 + float(k / 4) * 0.125, 0.125);
}

// Selects cubemap face 0..5 (+X, -X, +Y, -Y, +Z, -Z) matching gfx.shadow_select_point_face.
int select_point_shadow_face(vec3 offset) {
    float ax = abs(offset.x);
    float ay = abs(offset.y);
    float az = abs(offset.z);
    if (ax >= ay && ax >= az) {
        return offset.x >= 0.0 ? 0 : 1;
    }
    if (ay >= az) {
        return offset.y >= 0.0 ? 2 : 3;
    }
    return offset.z >= 0.0 ? 4 : 5;
}

// Projects world_pos into shadow tile `tile` and also returns `clip` + `proj` so receiver-plane
// depth bias can be evaluated analytically from uniform screen-space world derivatives (zero helper-lane UB).
bool project_shadow_tile_ex(int tile, vec3 world_pos, vec3 n, vec3 L, float texel_world, float bias_mul, out vec2 tile_uv, out float proj_z, out vec4 out_clip, out vec3 out_proj) {
    float ndotl = clamp(dot(n, -L), 0.0, 1.0);
    float slope = sqrt(max(1.0 - ndotl * ndotl, 0.0));
    // Bounded normal-offset bias with quadratic grazing boost eliminates triangle-edge terminator acne on smooth spheres.
    float normal_offset = min(texel_world * (0.40 + 1.35 * slope * slope) * bias_mul, min(texel_world * 2.2, 0.14));
    vec3 biased_pos = world_pos + n * normal_offset;

    vec4 clip = shadow_mats[tile] * vec4(biased_pos, 1.0);
    if (clip.w <= 1e-6) return false;
    vec3 proj = clip.xyz / clip.w;
    // matrix4_*_z01 outputs Z in [0, 1]; framebuffer +Y is top -> V = 0.5 - 0.5*Y.
    tile_uv = vec2(proj.x * 0.5 + 0.5, 0.5 - proj.y * 0.5);
    if (tile_uv.x <= 0.004 || tile_uv.x >= 0.996 || tile_uv.y <= 0.004 || tile_uv.y >= 0.996) return false;
    if (proj.z <= 0.0 || proj.z >= 1.0) return false;
    proj_z = proj.z;
    out_clip = clip;
    out_proj = proj;
    return true;
}

bool project_shadow_tile(int tile, vec3 world_pos, vec3 n, vec3 L, float texel_world, float bias_mul, out vec2 tile_uv, out float proj_z) {
    vec4 _c;
    vec3 _p;
    return project_shadow_tile_ex(tile, world_pos, n, L, texel_world, bias_mul, tile_uv, proj_z, _c, _p);
}

// Analytical Receiver-Plane Depth Bias via projective Jacobian of `shadow_mats[tile]` applied to
// uniform-control-flow `dP_dx`/`dP_dy`: eliminates non-uniform `dFdx`/`dFdy` UB and cascade-seam quad contamination.
vec2 compute_receiver_plane_depth_bias_analytic(int tile, vec4 clip, vec3 proj, float tile_scale, vec3 dP_dx, vec3 dP_dy) {
    if (dot(dP_dx, dP_dx) <= 1e-16 && dot(dP_dy, dP_dy) <= 1e-16) {
        return vec2(0.0);
    }
    mat4 M = shadow_mats[tile];
    vec4 dc_dx = M * vec4(dP_dx, 0.0);
    vec4 dc_dy = M * vec4(dP_dy, 0.0);
    float inv_w = 1.0 / max(clip.w, 1e-6);
    vec3 dp_dx = (dc_dx.xyz - proj * dc_dx.w) * inv_w;
    vec3 dp_dy = (dc_dy.xyz - proj * dc_dy.w) * inv_w;
    vec3 d_dx = vec3(dp_dx.x * 0.5 * tile_scale, -dp_dx.y * 0.5 * tile_scale, dp_dx.z);
    vec3 d_dy = vec3(dp_dy.x * 0.5 * tile_scale, -dp_dy.y * 0.5 * tile_scale, dp_dy.z);
    float det = d_dx.x * d_dy.y - d_dx.y * d_dy.x;
    // Guard against ill-conditioned fp32 2x2 quad UV deltas near grazing terminators / wide shadow cascades.
    if (abs(det) <= 1e-5) {
        return vec2(0.0);
    }
    float inv_det = 1.0 / det;
    return vec2(
        ( d_dy.y * d_dx.z - d_dx.y * d_dy.z) * inv_det,
        (-d_dy.x * d_dx.z + d_dx.x * d_dy.z) * inv_det
    );
}

//filter_lod:
//  0 = 9-tap 5x5 B-Spline Tent PCF (Cascade 0 & 1, close/near Spot & Point lights)
//  1 = 4-tap 3x3 B-Spline Tent PCF (Cascade 2, far Spot & Point lights)
//  2 = 1-tap 2x2 Hardware Bilinear PCF (Probe / low-detail fallback)
//  3 = 1-tap IGN-Dithered 2x2 Bilinear PCF
float sample_shadow_tile_projected_lod_rpb(int tile, vec2 tile_uv, float proj_z, vec2 rpb, float depth_eps, float strength, int filter_lod) {
    bool single_probe_shadow = (shadow_atlas_info.w > 1.5);
    vec3 tr = single_probe_shadow ? vec3(0.0, 0.0, 1.0) : shadow_tile_rect(tile);
    float texel = shadow_atlas_info.x;
    vec2 uv_min = tr.xy + vec2(1.5 * texel);
    vec2 uv_max = tr.xy + vec2(tr.z - 1.5 * texel);
    vec2 center_uv = tr.xy + tile_uv * tr.z;
    float base_cmp = clamp(proj_z - depth_eps, 0.0, 1.0);

    if (filter_lod >= 2) {
        vec2 sample_uv = center_uv;
        if (filter_lod >= 3) {
            float ign = fract(52.9829189 * fract(dot(gl_FragCoord.xy, vec2(0.06711056, 0.00583715))));
            float ang = ign * 6.2831853;
            sample_uv += vec2(cos(ang), sin(ang)) * (0.42 * texel);
        }
        float sh1 = texture(u_shadow_map, vec3(clamp(sample_uv, uv_min, uv_max), base_cmp));
        return mix(1.0, sh1, clamp(strength, 0.0, 1.0));
    }

    float atlas_dim = 1.0 / max(texel, 1e-6);
    vec2 texel_pos = center_uv * atlas_dim;
    vec2 base_i    = floor(texel_pos + vec2(0.5));
    vec2 frac_st   = texel_pos + vec2(0.5) - base_i;
    vec2 base_uv   = (base_i - vec2(0.5)) * texel;
    float s = frac_st.x;
    float t = frac_st.y;

    if (filter_lod == 1) {
        // 4-tap 3x3 B-Spline Tent PCF via hardware 2x2 bilinear compares + clamped RPB per tap
        float uw0 = 3.0 - 2.0 * s;
        float uw1 = 1.0 + 2.0 * s;
        float u0 = ((2.0 - s) / uw0 - 1.0) * texel;
        float u1 = ( s        / uw1 + 1.0) * texel;

        float vw0 = 3.0 - 2.0 * t;
        float vw1 = 1.0 + 2.0 * t;
        float v0 = ((2.0 - t) / vw0 - 1.0) * texel;
        float v1 = ( t        / vw1 + 1.0) * texel;

        vec2 p00 = clamp(base_uv + vec2(u0, v0), uv_min, uv_max);
        vec2 p10 = clamp(base_uv + vec2(u1, v0), uv_min, uv_max);
        vec2 p01 = clamp(base_uv + vec2(u0, v1), uv_min, uv_max);
        vec2 p11 = clamp(base_uv + vec2(u1, v1), uv_min, uv_max);

        float sum3 = 0.0;
        sum3 += uw0 * vw0 * texture(u_shadow_map, vec3(p00, clamp(base_cmp + clamp(dot(p00 - center_uv, rpb), -0.00065, 0.00065), 0.0, 1.0)));
        sum3 += uw1 * vw0 * texture(u_shadow_map, vec3(p10, clamp(base_cmp + clamp(dot(p10 - center_uv, rpb), -0.00065, 0.00065), 0.0, 1.0)));
        sum3 += uw0 * vw1 * texture(u_shadow_map, vec3(p01, clamp(base_cmp + clamp(dot(p01 - center_uv, rpb), -0.00065, 0.00065), 0.0, 1.0)));
        sum3 += uw1 * vw1 * texture(u_shadow_map, vec3(p11, clamp(base_cmp + clamp(dot(p11 - center_uv, rpb), -0.00065, 0.00065), 0.0, 1.0)));
        return mix(1.0, sum3 * (1.0 / 16.0), clamp(strength, 0.0, 1.0));
    }

    // MJP / The Witness 9-tap 5x5 B-Spline Tent PCF using hardware 2x2 bilinear shadow compares + clamped RPB per tap
    float uw0 = 4.0 - 3.0 * s;
    float uw1 = 7.0;
    float uw2 = 1.0 + 3.0 * s;
    float u0 = ((3.0 - 2.0 * s) / uw0 - 2.0) * texel;
    float u1 = ((3.0 + s)       / uw1)       * texel;
    float u2 = ( s              / uw2 + 2.0) * texel;

    float vw0 = 4.0 - 3.0 * t;
    float vw1 = 7.0;
    float vw2 = 1.0 + 3.0 * t;
    float v0 = ((3.0 - 2.0 * t) / vw0 - 2.0) * texel;
    float v1 = ((3.0 + t)       / vw1)       * texel;
    float v2 = ( t              / vw2 + 2.0) * texel;

    float us[3] = float[3](u0, u1, u2);
    float uws[3] = float[3](uw0, uw1, uw2);
    float vs[3] = float[3](v0, v1, v2);
    float vws[3] = float[3](vw0, vw1, vw2);

    float sum = 0.0;
    for (int iy = 0; iy < 3; ++iy) {
        for (int ix = 0; ix < 3; ++ix) {
            vec2 pt = clamp(base_uv + vec2(us[ix], vs[iy]), uv_min, uv_max);
            float tap_cmp = clamp(base_cmp + clamp(dot(pt - center_uv, rpb), -0.00065, 0.00065), 0.0, 1.0);
            sum += uws[ix] * vws[iy] * texture(u_shadow_map, vec3(pt, tap_cmp));
        }
    }

    return mix(1.0, sum * (1.0 / 144.0), clamp(strength, 0.0, 1.0));
}

float sample_shadow_tile_projected_lod(int tile, vec2 tile_uv, float proj_z, float depth_eps, float strength, int filter_lod) {
    return sample_shadow_tile_projected_lod_rpb(tile, tile_uv, proj_z, vec2(0.0), depth_eps, strength, filter_lod);
}

float sample_shadow_tile_projected(int tile, vec2 tile_uv, float proj_z, float depth_eps, float strength) {
    return sample_shadow_tile_projected_lod_rpb(tile, vec2(tile_uv), proj_z, vec2(0.0), depth_eps, strength, 1);
}

float eval_directional_shadow_deriv(vec3 world_pos, vec3 n, vec3 L, float base_bias, float strength, vec3 dP_dx, vec3 dP_dy) {
    float bias_mul = clamp(base_bias / 0.0015, 0.15, 4.0);
    float radii[3] = float[3](cascade_splits.x, cascade_splits.y, cascade_splits.z);
    bool single_probe_shadow = (shadow_atlas_info.w > 1.5);
    int max_casc = single_probe_shadow ? 1 : 3;

    for (int c = 0; c < max_casc; ++c) {
        float tw = (2.0 * max(radii[c], 1.0)) / 2048.0;
        vec2 uv_c;
        float pz_c;
        vec4 clip_c;
        vec3 proj_c;
        if (!project_shadow_tile_ex(c, world_pos, n, L, tw, bias_mul, uv_c, pz_c, clip_c, proj_c)) continue;

        float depth_eps = 0.00010 * bias_mul * (1.0 + float(c) * 0.35);
        float edge_dist = max(abs(uv_c.x - 0.5), abs(uv_c.y - 0.5)) * 2.0;
        int lod_c = single_probe_shadow ? 2 : (c >= 2 ? 1 : c);
        float ts_c = single_probe_shadow ? 1.0 : shadow_tile_rect(c).z;
        float rpb_fade = smoothstep(0.15, 0.42, clamp(dot(n, -L), 0.0, 1.0));
        vec2 rpb_c = (lod_c < 2 && rpb_fade > 1e-3) ? compute_receiver_plane_depth_bias_analytic(c, clip_c, proj_c, ts_c, dP_dx, dP_dy) * rpb_fade : vec2(0.0);
        float sh_c = sample_shadow_tile_projected_lod_rpb(c, uv_c, pz_c, rpb_c, depth_eps, strength, lod_c);

        // Tight 0.84..0.98 cascade blend keeps >70% of Cascade 0 pure sharp while hiding split seams.
        if (!single_probe_shadow && c < 2 && edge_dist > 0.84) {
            float tw_next = (2.0 * max(radii[c + 1], 1.0)) / 2048.0;
            vec2 uv_n;
            float pz_n;
            vec4 clip_n;
            vec3 proj_n;
            if (project_shadow_tile_ex(c + 1, world_pos, n, L, tw_next, bias_mul, uv_n, pz_n, clip_n, proj_n)) {
                float eps_n = 0.00010 * bias_mul * (1.0 + float(c + 1) * 0.35);
                int lod_n = (c + 1 >= 2) ? 1 : (c + 1);
                vec2 rpb_n = (lod_n < 2 && rpb_fade > 1e-3) ? compute_receiver_plane_depth_bias_analytic(c + 1, clip_n, proj_n, shadow_tile_rect(c + 1).z, dP_dx, dP_dy) * rpb_fade : vec2(0.0);
                float sh_n = sample_shadow_tile_projected_lod_rpb(c + 1, uv_n, pz_n, rpb_n, eps_n, strength, lod_n);
                float blend = smoothstep(0.84, 0.98, edge_dist);
                return mix(sh_c, sh_n, blend);
            }
        } else if ((single_probe_shadow || c == 2) && edge_dist > 0.86) {
            return mix(sh_c, 1.0, smoothstep(0.86, 0.99, edge_dist));
        }
        return sh_c;
    }
    return 1.0;
}

float eval_directional_shadow(vec3 world_pos, vec3 n, vec3 L, float base_bias, float strength) {
    return eval_directional_shadow_deriv(world_pos, n, L, base_bias, strength, vec3(0.0), vec3(0.0));
}

float sample_world_sdf(vec3 world_pos);

// 10-step 3D World SDF shadow raymarch for Point/Spot lights beyond the shadow-atlas slots,
// guaranteeing every solid wall/floor blocks direct light cleanly.
float eval_world_sdf_light_shadow(vec3 world_pos, vec3 n, vec3 light_pos, float dist, float strength) {
    if (sdf_info.x <= 0.5 || dist <= 0.25) return 1.0;
    float near_step = max(sdf_near_origin_step.w, 0.12);
    vec3 L_dir = (light_pos - world_pos) / dist;
    vec3 ro = world_pos + n * max(near_step * 0.65, 0.16);
    float sh_end = max(dist - 0.22, 0.10);
    float t = max(near_step * 0.50, 0.12);
    float slab_margin = near_step * 0.22;
    float vis = 1.0;
    float st_eff = clamp(strength, 0.0, 1.0);
    for (int s = 0; s < 10; ++s) {
        if (t >= sh_end) break;
        float sd = sample_world_sdf(ro + L_dir * t);
        float sd_eff = sd - slab_margin;
        if (sd_eff <= 0.0) {
            return 1.0 - st_eff;
        }
        vis = min(vis, clamp(4.5 * sd_eff / max(t, 0.15), 0.0, 1.0));
        if (vis <= 0.01) break;
        t += max(sd * 0.85, near_step * 0.45);
    }
    return mix(1.0, vis, st_eff);
}

float sample_shadow_tile_lod_smooth_rpb(int tile, vec2 uv, float pz, vec2 rpb, float eps, float strength, float dist, float d0, float d1) {
    if (dist <= d0) {
        return sample_shadow_tile_projected_lod_rpb(tile, uv, pz, rpb, eps, strength, 0);
    }
    if (dist >= d1) {
        return sample_shadow_tile_projected_lod_rpb(tile, uv, pz, rpb, eps, strength, 1);
    }
    float sh0 = sample_shadow_tile_projected_lod_rpb(tile, uv, pz, rpb, eps, strength, 0);
    float sh1 = sample_shadow_tile_projected_lod_rpb(tile, uv, pz, rpb, eps, strength, 1);
    return mix(sh0, sh1, smoothstep(d0, d1, dist));
}

float eval_light_shadow_deriv(int light_idx, GpuLight l, vec3 world_pos, vec3 n, vec3 L, float diffuse, vec3 dP_dx, vec3 dP_dy) {
    if (diffuse <= 0.0 || l.params.y >= -1.5) {
        return 1.0;
    }
    float bias = l.params.w > 0.0 ? l.params.w : 0.0015;
    if (l.pos_type.w < 0.5) {
        if (shadow_atlas_info.w > 0.5 && shadow_atlas_info.y > 0.5) {
            return eval_directional_shadow_deriv(world_pos, n, L, bias, l.params.z, dP_dx, dP_dy);
        }
        return 1.0;
    }
    float bias_mul = clamp(bias / 0.0015, 0.15, 4.0);
    float dist = length(world_pos - l.pos_type.xyz);
    bool single_probe_shadow = (shadow_atlas_info.w > 1.5);
    float rpb_fade_l = smoothstep(0.15, 0.42, clamp(dot(n, -L), 0.0, 1.0));
    if (l.pos_type.w > 1.5) {
        int spot_caster = int(round(cascade_splits.w));
        float spot_alpha = clamp(shadow_atlas_info.z, 0.0, 1.0);
        if (shadow_atlas_info.w > 0.5 && light_idx == spot_caster && spot_alpha > 0.005) {
            float outer_cos = clamp(l.color_outer.w, 0.05, 0.999);
            float half_tan = sqrt(max(1.0 - outer_cos * outer_cos, 0.001)) / outer_cos;
            float tw = clamp((2.0 * dist * half_tan) / 1024.0, 0.002, 0.25);
            vec2 suv;
            float spz;
            vec4 sclip;
            vec3 sproj;
            if (project_shadow_tile_ex(3, world_pos, n, L, tw, bias_mul, suv, spz, sclip, sproj)) {
                float ts3 = single_probe_shadow ? 1.0 : shadow_tile_rect(3).z;
                vec2 rpb3 = (rpb_fade_l > 1e-3) ? compute_receiver_plane_depth_bias_analytic(3, sclip, sproj, ts3, dP_dx, dP_dy) * rpb_fade_l : vec2(0.0);
                float sh_at = sample_shadow_tile_lod_smooth_rpb(3, suv, spz, rpb3, 0.00006 * bias_mul, l.params.z, dist, 15.0, 23.0);
                float edge_s = max(abs(suv.x - 0.5), abs(suv.y - 0.5)) * 2.0;
                float w_at = spot_alpha * (1.0 - smoothstep(0.86, 0.985, edge_s));
                if (w_at >= 0.999) return sh_at;
                float sh_sdf = eval_world_sdf_light_shadow(world_pos, n, l.pos_type.xyz, dist, l.params.z);
                return mix(sh_sdf, sh_at, w_at);
            }
        }
        return eval_world_sdf_light_shadow(world_pos, n, l.pos_type.xyz, dist, l.params.z);
    }
    int face = select_point_shadow_face(world_pos - l.pos_type.xyz);
    int p0 = int(round(point_shadow_info.x));
    int p1 = int(round(point_shadow_info.y));
    float tw = clamp((2.0 * dist * 1.036) / 512.0, 0.003, 0.35);
    float w_p0 = clamp(point_shadow_info.z, 0.0, 1.0);
    if (shadow_atlas_info.w > 0.5 && light_idx == p0 && w_p0 > 0.005) {
        vec2 puv;
        float ppz;
        vec4 pclip;
        vec3 pproj;
        if (project_shadow_tile_ex(4 + face, world_pos, n, L, tw, bias_mul, puv, ppz, pclip, pproj)) {
            float tsp = single_probe_shadow ? 1.0 : shadow_tile_rect(4 + face).z;
            vec2 rpbp = (rpb_fade_l > 1e-3) ? compute_receiver_plane_depth_bias_analytic(4 + face, pclip, pproj, tsp, dP_dx, dP_dy) * rpb_fade_l : vec2(0.0);
            float sh_at = sample_shadow_tile_lod_smooth_rpb(4 + face, puv, ppz, rpbp, 0.00008 * bias_mul, l.params.z, dist, 6.5, 10.5);
            if (w_p0 >= 0.999) return sh_at;
            float sh_sdf = eval_world_sdf_light_shadow(world_pos, n, l.pos_type.xyz, dist, l.params.z);
            return mix(sh_sdf, sh_at, w_p0);
        }
    }
    float w_p1 = clamp(point_shadow_info.w, 0.0, 1.0);
    if (shadow_atlas_info.w > 0.5 && light_idx == p1 && w_p1 > 0.005) {
        vec2 puv;
        float ppz;
        vec4 pclip;
        vec3 pproj;
        if (project_shadow_tile_ex(10 + face, world_pos, n, L, tw, bias_mul, puv, ppz, pclip, pproj)) {
            float tsp = single_probe_shadow ? 1.0 : shadow_tile_rect(10 + face).z;
            vec2 rpbp = (rpb_fade_l > 1e-3) ? compute_receiver_plane_depth_bias_analytic(10 + face, pclip, pproj, tsp, dP_dx, dP_dy) * rpb_fade_l : vec2(0.0);
            float sh_at = sample_shadow_tile_lod_smooth_rpb(10 + face, puv, ppz, rpbp, 0.00008 * bias_mul, l.params.z, dist, 6.5, 10.5);
            if (w_p1 >= 0.999) return sh_at;
            float sh_sdf = eval_world_sdf_light_shadow(world_pos, n, l.pos_type.xyz, dist, l.params.z);
            return mix(sh_sdf, sh_at, w_p1);
        }
    }
    return eval_world_sdf_light_shadow(world_pos, n, l.pos_type.xyz, dist, l.params.z);
}

float eval_light_shadow(int light_idx, GpuLight l, vec3 world_pos, vec3 n, vec3 L, float diffuse) {
    return eval_light_shadow_deriv(light_idx, l, world_pos, n, L, diffuse, vec3(0.0), vec3(0.0));
}

// Per-pixel tangent frame from screen-space derivatives (no mesh tangents required).
mat3 cotangent_frame(vec3 N, vec3 p, vec2 uv) {
    vec3 dp1 = dFdx(p);
    vec3 dp2 = dFdy(p);
    vec2 duv1 = dFdx(uv);
    vec2 duv2 = dFdy(uv);
    float p_s = inversesqrt(max(max(dot(dp1, dp1), dot(dp2, dp2)), 1e-28));
    float uv_s = inversesqrt(max(max(dot(duv1, duv1), dot(duv2, duv2)), 1e-28));
    dp1 *= p_s;
    dp2 *= p_s;
    duv1 *= uv_s;
    duv2 *= uv_s;
    vec3 dp2perp = cross(dp2, N);
    vec3 dp1perp = cross(N, dp1);
    vec3 T = dp2perp * duv1.x + dp1perp * duv2.x;
    vec3 B = dp2perp * duv1.y + dp1perp * duv2.y;
    float tb_max = max(dot(T, T), dot(B, B));
    if (tb_max <= 1e-12) return mat3(vec3(0.0), vec3(0.0), N);
    float invmax = inversesqrt(tb_max);
    return mat3(T * invmax, B * invmax, N);
}

vec3 srgb_to_linear(vec3 c) {
    return pow(max(c, vec3(0.0)), vec3(2.2));
}

vec3 linear_to_srgb(vec3 c) {
    return pow(max(c, vec3(0.0)), vec3(1.0 / 2.2));
}

vec3 aces_tonemap(vec3 x) {
    const float a = 2.51;
    const float b = 0.03;
    const float c = 2.43;
    const float d = 0.59;
    const float e = 0.14;
    return clamp((x * (a * x + b)) / (x * (c * x + d) + e), 0.0, 1.0);
}

// =============================================================================
// Dynamic Reflection Probe & Diffuse GI Atlas Sampling (2048x2048, 64 resident slots x 3 mips)
// =============================================================================

vec2 probe_atlas_uv(int slot, int mip, vec3 dir) {
    float ax = abs(dir.x);
    float ay = abs(dir.y);
    float az = abs(dir.z);
    int face;
    vec2 fuv;
    if (ax >= ay && ax >= az) {
        if (dir.x >= 0.0) {
            face = 0;
            fuv = vec2(0.5 + 0.5 * (dir.z / max(ax, 1e-6)), 0.5 - 0.5 * (dir.y / max(ax, 1e-6)));
        } else {
            face = 1;
            fuv = vec2(0.5 - 0.5 * (dir.z / max(ax, 1e-6)), 0.5 - 0.5 * (dir.y / max(ax, 1e-6)));
        }
    } else if (ay >= az) {
        if (dir.y >= 0.0) {
            face = 2;
            fuv = vec2(0.5 + 0.5 * (dir.x / max(ay, 1e-6)), 0.5 - 0.5 * (dir.z / max(ay, 1e-6)));
        } else {
            face = 3;
            fuv = vec2(0.5 + 0.5 * (dir.x / max(ay, 1e-6)), 0.5 + 0.5 * (dir.z / max(ay, 1e-6)));
        }
    } else {
        if (dir.z >= 0.0) {
            face = 4;
            fuv = vec2(0.5 - 0.5 * (dir.x / max(az, 1e-6)), 0.5 - 0.5 * (dir.y / max(az, 1e-6)));
        } else {
            face = 5;
            fuv = vec2(0.5 + 0.5 * (dir.x / max(az, 1e-6)), 0.5 - 0.5 * (dir.y / max(az, 1e-6)));
        }
    }
    float face_px = mip == 0 ? 64.0 : (mip == 1 ? 32.0 : 16.0);
    float pad = 0.5 / face_px;
    fuv = clamp(fuv, vec2(pad), vec2(1.0 - pad));
    int col = (slot % 4) * 6 + face;
    int row = slot / 4;
    vec2 org = vec2(0.0);
    if (mip == 1) {
        org = vec2(0.0, 1024.0);
    } else if (mip == 2) {
        org = vec2(768.0, 1024.0);
    }
    float inv_dim = probe_sky_top.w > 0.0 ? probe_sky_top.w : (1.0 / 2048.0);
    return (org + (vec2(float(col), float(row)) + fuv) * face_px) * inv_dim;
}

vec3 parallax_correct_dir(vec3 world_pos, vec3 r_dir, vec3 probe_pos, vec3 box_min, vec3 box_max) {
    float rd_l2 = dot(r_dir, r_dir);
    vec3 rd = (rd_l2 > 1e-10) ? (r_dir * inversesqrt(rd_l2)) : vec3(0.0, 1.0, 0.0);
    vec3 inv_r = vec3(
        abs(rd.x) > 1e-5 ? 1.0 / rd.x : 1e5,
        abs(rd.y) > 1e-5 ? 1.0 / rd.y : 1e5,
        abs(rd.z) > 1e-5 ? 1.0 / rd.z : 1e5
    );
    vec3 t0 = (box_max - world_pos) * inv_r;
    vec3 t1 = (box_min - world_pos) * inv_r;
    vec3 t_far = max(t0, t1);
    float dist = max(min(min(t_far.x, t_far.y), t_far.z), 0.0);
    if (dist <= 0.0) return rd;
    vec3 hit_pos = world_pos + rd * dist;
    vec3 corr_v = hit_pos - probe_pos;
    float corr_l2 = dot(corr_v, corr_v);
    vec3 corr = corr_l2 > 1e-8 ? (corr_v * inversesqrt(corr_l2)) : rd;
    vec3 ctr = (box_min + box_max) * 0.5;
    vec3 ext = max((box_max - box_min) * 0.5, vec3(0.05));
    vec3 q = abs(world_pos - ctr) / ext;
    float q_max = max(q.x, max(q.y, q.z));
    float box_blend = 1.0 - smoothstep(0.70, 1.00, q_max);
    vec3 blended = mix(rd, corr, box_blend);
    float bl2 = dot(blended, blended);
    return bl2 > 1e-8 ? (blended * inversesqrt(bl2)) : rd;
}

vec3 sample_probe_specular(int slot, vec3 dir, float rough) {
    float r = clamp(rough, 0.0, 1.0);
    float lod = pow(r, 0.65) * 2.0;
    if (lod <= 1.0) {
        vec3 c0 = textureLod(u_probe_atlas, probe_atlas_uv(slot, 0, dir), 0.0).rgb;
        vec3 c1 = textureLod(u_probe_atlas, probe_atlas_uv(slot, 1, dir), 0.0).rgb;
        return mix(c0, c1, lod);
    }
    vec3 c1 = textureLod(u_probe_atlas, probe_atlas_uv(slot, 1, dir), 0.0).rgb;
    vec3 c2 = textureLod(u_probe_atlas, probe_atlas_uv(slot, 2, dir), 0.0).rgb;
    return mix(c1, c2, clamp(lod - 1.0, 0.0, 1.0));
}

vec3 sample_probe_irradiance(int slot, vec3 n) {
    float n_l2 = dot(n, n);
    vec3 nn = (n_l2 > 1e-10) ? (n * inversesqrt(n_l2)) : vec3(0.0, 1.0, 0.0);
    return textureLod(u_probe_atlas, probe_atlas_uv(slot, 2, nn), 0.0).rgb;
}

void decode_probe_slot_flags(float w_raw, out int slot, out bool box_proj, out float amb_mul) {
    int packed = max(int(round(w_raw)), 0);
    int lo = packed & 255;
    int hi = packed >> 8;
    box_proj = ((lo & 128) != 0);
    slot = clamp(lo & 63, 0, 63);
    amb_mul = (hi > 0) ? (float(hi - 1) * (1.0 / 64.0)) : 1.0;
}

float eval_sdf_segment_vis(vec3 p0, vec3 p1) {
    if (sdf_info.x <= 0.5) return 1.0;
    vec3 seg = p1 - p0;
    float len = length(seg);
    if (len <= 0.25) return 1.0;
    vec3 dir = seg / len;
    float near_step = max(sdf_near_origin_step.w, 0.14);
    float t = max(near_step * 0.70, 0.14);
    float t_end = len - 0.18;
    float min_d = 100.0;
    for (int s = 0; s < 12; ++s) {
        if (t >= t_end) break;
        float d = sample_world_sdf(p0 + dir * t);
        min_d = min(min_d, d);
        if (d <= -0.05) return 0.0;
        t += clamp(d * 0.85, 0.14, 1.20);
    }
    return smoothstep(-0.04, 0.06, min_d);
}

// Probe visibility check that distinguishes self-occlusion on foreground props
// (e.g. spheres, pedestals, pillars in the same room) from genuine room-divider walls.
// Stepping toward the visible camera (`+V_cam`) stays strictly in open room air on the
// fragment's side of any wall divider while avoiding pedestals/crevices beneath curved props.
float eval_probe_sdf_vis(vec3 world_pos, vec3 n, vec3 V_cam, float cam_dist, vec3 probe_pos) {
    float cam_step = min(cam_dist * 0.45, 0.35);
    vec3 p_cam = world_pos + V_cam * cam_step;
    vec3 p_air = p_cam + n * 0.06;
    if (sample_world_sdf(p_air) < sample_world_sdf(p_cam)) {
        p_air = p_cam;
    }

    float direct_vis = eval_sdf_segment_vis(p_air, probe_pos);
    float bypass_blend = smoothstep(0.95, 0.45, direct_vis);
    if (bypass_blend <= 0.001) return direct_vis;

    vec3 to_p = probe_pos - p_air;
    float dist = length(to_p);
    if (dist <= 0.25) return 1.0;
    vec3 dir = to_p / dist;

    // Local prop-skirt bypass from camera-side open air `p_air`: 5 offsets skirt foreground
    // curved props/pedestals (0.5m hero spheres, pillars) without jumping over room-divider walls.
    // Smoothly ramped by `bypass_blend` so grazing recesses never snap/pop between legs.
    vec3 up_ref = abs(dir.y) < 0.9 ? vec3(0.0, 1.0, 0.0) : vec3(1.0, 0.0, 0.0);
    vec3 t_horiz = normalize(cross(dir, up_ref));
    vec3 t_vert = normalize(cross(t_horiz, dir));
    if (t_vert.y < 0.0) t_vert = -t_vert;

    float extra_cam = min(cam_dist * 0.45, 0.60);
    vec3 cand[5] = vec3[5](
        p_air + vec3(0.0, 0.95, 0.0),
        p_air + t_horiz * 0.95,
        p_air - t_horiz * 0.95,
        p_air + t_vert * 1.35,
        p_air + V_cam * extra_cam + vec3(0.0, 0.85, 0.0)
    );
    float bypass_vis = direct_vis;
    for (int k = 0; k < 5; ++k) {
        float cand_air = smoothstep(-0.02, 0.14, sample_world_sdf(cand[k]));
        if (cand_air > 0.05) {
            float v_leg1 = eval_sdf_segment_vis(p_air, cand[k]);
            if (v_leg1 > 0.05) {
                float v_leg2 = eval_sdf_segment_vis(cand[k], probe_pos);
                bypass_vis = max(bypass_vis, min(cand_air, min(v_leg1, v_leg2)));
                if (bypass_vis >= 0.95) break;
            }
        }
    }
    return mix(direct_vis, bypass_vis, bypass_blend);
}

float eval_reflection_probes_ex(vec3 world_pos, vec3 n, vec3 r, float rough, out vec3 out_spec, out vec3 out_diff, out float out_spec_cov) {
    out_spec = vec3(0.0);
    out_diff = vec3(0.0);
    out_spec_cov = 0.0;

    vec3 to_cam_p = cam_pos.xyz - world_pos;
    float cam_dist_p = length(to_cam_p);
    vec3 V_cam = to_cam_p / max(cam_dist_p, 1e-6);

    float spec_cov = 0.0;
    vec3 fallback_diff = vec3(0.0);
    if (probe_info.w > 0.5) {
        int n_probes = clamp(int(round(probe_info.x)), 0, MAX_PROBES);
        if (n_probes > 0) {
            int idx[4] = int[4](-1, -1, -1, -1);
            float wts[4] = float[4](0.0, 0.0, 0.0, 0.0);
            for (int i = 0; i < n_probes; ++i) {
                GpuProbe pr = probes[i];
                float rad = pr.pos_radius.w;
                if (rad <= 1e-3 || pr.box_min_int.w <= 1e-4) continue;
                float dist = length(world_pos - pr.pos_radius.xyz);
                float d_norm = dist / rad;
                if (d_norm >= 1.25) continue;

                float w = 1.0 - smoothstep(0.25, 1.05, d_norm);
                int slot_i;
                bool box_proj;
                float amb_m_i;
                decode_probe_slot_flags(pr.box_max_slot.w, slot_i, box_proj, amb_m_i);
                if (box_proj) {
                    vec3 bmin = pr.box_min_int.xyz;
                    vec3 bmax = pr.box_max_slot.xyz;
                    vec3 ext = max((bmax - bmin) * 0.5, vec3(0.05));
                    vec3 ctr = (bmin + bmax) * 0.5;
                    vec3 q = abs(world_pos - ctr) / ext;
                    float q_max = max(q.x, max(q.y, q.z));
                    float w_box = 1.0 - smoothstep(0.55, 1.15, q_max);
                    w = w_box * clamp(w * 2.0, 0.0, 1.0);
                }
                if (w <= 1e-4) continue;
                // Block probes located across solid wall dividers without self-occluding curved foreground props.
                float wall_vis = eval_probe_sdf_vis(world_pos, n, V_cam, cam_dist_p, pr.pos_radius.xyz);
                w *= wall_vis;
                if (w <= 1e-4) continue;

                if (w > wts[0]) {
                    idx[3] = idx[2]; wts[3] = wts[2];
                    idx[2] = idx[1]; wts[2] = wts[1];
                    idx[1] = idx[0]; wts[1] = wts[0];
                    idx[0] = i;      wts[0] = w;
                } else if (w > wts[1]) {
                    idx[3] = idx[2]; wts[3] = wts[2];
                    idx[2] = idx[1]; wts[2] = wts[1];
                    idx[1] = i;      wts[1] = w;
                } else if (w > wts[2]) {
                    idx[3] = idx[2]; wts[3] = wts[2];
                    idx[2] = i;      wts[2] = w;
                } else if (w > wts[3]) {
                    idx[3] = i;      wts[3] = w;
                }
            }

            if (idx[0] >= 0 && wts[0] > 1e-4) {
                float w_sum = wts[0] + wts[1] + wts[2] + wts[3];
                spec_cov = clamp(w_sum, 0.0, 1.0);
                vec3 spec_acc = vec3(0.0);
                vec3 diff_acc = vec3(0.0);

                for (int k = 0; k < 4; ++k) {
                    if (idx[k] < 0 || wts[k] <= 1e-4) continue;
                    float bk = wts[k] / w_sum;
                    GpuProbe pk = probes[idx[k]];
                    int slot;
                    bool bp;
                    float amb_mk;
                    decode_probe_slot_flags(pk.box_max_slot.w, slot, bp, amb_mk);
                    float r_l2 = dot(r, r);
                    vec3 r_unit = (r_l2 > 1e-10) ? (r * inversesqrt(r_l2)) : vec3(0.0, 1.0, 0.0);
                    vec3 rk = bp ? parallax_correct_dir(world_pos, r_unit, pk.pos_radius.xyz, pk.box_min_int.xyz, pk.box_max_slot.xyz) : r_unit;
                    float intk = pk.box_min_int.w;
                    spec_acc += sample_probe_specular(slot, rk, rough) * intk * bk;
                    if (probe_info.z > 1e-4) {
                        diff_acc += sample_probe_irradiance(slot, n) * (intk * amb_mk * bk);
                    }
                }
                out_spec = max(spec_acc * spec_cov, vec3(0.0));
                fallback_diff = max(diff_acc * spec_cov, vec3(0.0));
            }
        }
    }

    out_diff = fallback_diff * max(probe_info.z, 0.0);
    out_spec_cov = spec_cov;
    return spec_cov;
}

float eval_reflection_probes(vec3 world_pos, vec3 n, vec3 r, float rough, out vec3 out_spec, out vec3 out_diff) {
    float dummy_cov = 0.0;
    return eval_reflection_probes_ex(world_pos, n, r, rough, out_spec, out_diff, dummy_cov);
}

float sample_world_sdf(vec3 world_pos) {
    if (sdf_info.x <= 0.5) return 100.0;
    vec3 n_uvw = (world_pos - sdf_near_origin_step.xyz) * sdf_info.z;
    if (all(greaterThan(n_uvw, vec3(0.02))) && all(lessThan(n_uvw, vec3(0.98)))) {
        float dn = textureLod(u_world_sdf_near, n_uvw, 0.0).r;
        float margin = min(min(n_uvw.x, 1.0 - n_uvw.x), min(min(n_uvw.y, 1.0 - n_uvw.y), min(n_uvw.z, 1.0 - n_uvw.z)));
        if (margin >= 0.08) return dn;
        vec3 f_uvw = (world_pos - sdf_far_origin_step.xyz) * sdf_info.w;
        if (all(greaterThan(f_uvw, vec3(0.01))) && all(lessThan(f_uvw, vec3(0.99)))) {
            float df = textureLod(u_world_sdf_far, f_uvw, 0.0).r;
            return mix(df, dn, smoothstep(0.02, 0.08, margin));
        }
        return dn;
    }
    vec3 f_uvw = (world_pos - sdf_far_origin_step.xyz) * sdf_info.w;
    if (all(greaterThan(f_uvw, vec3(0.01))) && all(lessThan(f_uvw, vec3(0.99)))) {
        return textureLod(u_world_sdf_far, f_uvw, 0.0).r;
    }
    return 100.0;
}

// 5-tap hemispherical Distance Field Ambient Occlusion (DFAO) tuned for 0.18m near SDF.
// Spreading outer taps into a symmetric cone around `n` keeps wall/floor crevices grounded
// without stamping a duplicate straight-down square shadow underneath floating objects.
float eval_world_dfao(vec3 world_pos, vec3 n) {
    if (sdf_info.x <= 0.5 || sdf_info.y <= 1e-4) return 1.0;
    // Start strictly > 1.3 near voxels (0.24m > 0.18m) off flat surfaces so voxel-grid
    // trilinear quantization never produces wavy dark blotches on flat walls.
    float near_step = max(sdf_near_origin_step.w, 0.18);
    vec3 base_p = world_pos + n * (near_step * 1.35);
    float d0 = sample_world_sdf(base_p);
    // Only soften extreme deep-solid burial; never invert concave 90-degree corners/lips upward to 1.0!
    float buried = 1.0 - smoothstep(-0.45, -0.18, sample_world_sdf(world_pos + n * 0.08));

    vec3 up_ref = abs(n.y) < 0.90 ? vec3(0.0, 1.0, 0.0) : vec3(1.0, 0.0, 0.0);
    vec3 t_ax = normalize(cross(up_ref, n));
    vec3 b_ax = cross(n, t_ax);

    const float t_center = 0.30;
    float d_c = sample_world_sdf(base_p + n * t_center);
    float occ = (1.0 - clamp((d_c + 0.08) / (t_center + 0.24), 0.0, 1.0)) * 0.24;
    float w_tot = 0.24;

    vec3 cone_dirs[4] = vec3[4](
        normalize(n * 0.70 + t_ax * 0.714),
        normalize(n * 0.70 - t_ax * 0.714),
        normalize(n * 0.70 + b_ax * 0.714),
        normalize(n * 0.70 - b_ax * 0.714)
    );
    const float cone_dists[4] = float[4](0.64, 0.64, 1.18, 1.18);
    const float cone_wts[4]   = float[4](0.21, 0.21, 0.17, 0.17);
    for (int i = 0; i < 4; ++i) {
        float t = cone_dists[i];
        float d = sample_world_sdf(base_p + cone_dirs[i] * t);
        float ratio = clamp((d + 0.08) / max(t + 0.24, 0.24), 0.0, 1.0);
        occ += (1.0 - ratio) * cone_wts[i];
        w_tot += cone_wts[i];
    }
    float crease_occ = 1.0 - smoothstep(-0.08, 0.26, d0);
    float occ_norm = clamp(smoothstep(0.24, 0.86, occ / max(w_tot, 1e-4)) + crease_occ * 0.16, 0.0, 1.0);
    float ao_raw = clamp(1.0 - occ_norm * clamp(sdf_info.y, 0.0, 1.25) * 0.42, 0.72, 1.0);
    return mix(ao_raw, max(ao_raw, 0.88), buried * 0.5);
}

// SDF-occluded outdoor analytic sky reflection for metallic surfaces outside local ReflectionProbes.
// Uses adaptive SDF sphere-tracing so thin wall dividers & roofs always block exterior sky reflections.
vec3 eval_analytic_sky_spec(vec3 world_pos, vec3 n, vec3 r, float rough, vec3 sun_dir, vec3 sun_col, bool has_sun, float ambient) {
    if (!has_sun && ambient <= 0.005) return vec3(0.0);

    float open_r = 1.0;
    if (sdf_info.x > 0.5) {
        vec3 ro = world_pos + n * 0.14;
        float t = 0.20;
        for (int i = 0; i < 8; ++i) {
            float d = sample_world_sdf(ro + r * t);
            if (d <= 0.02) {
                open_r = 0.0;
                break;
            }
            open_r = min(open_r, clamp((d + 0.06) / (t * 0.45), 0.0, 1.0));
            if (open_r <= 0.02 || t > 10.0) break;
            t += clamp(d * 0.85, 0.18, 1.15);
        }
    }
    if (open_r <= 0.02) return vec3(0.0);

    vec3 zenith  = max(probe_sky_top.rgb,     vec3(0.24, 0.44, 0.78));
    vec3 horizon = max(probe_sky_horizon.rgb, vec3(0.68, 0.76, 0.86));
    vec3 ground  = vec3(0.18, 0.16, 0.14);

    float ry = clamp(r.y, -1.0, 1.0);
    vec3 sky_col = (ry >= 0.0)
        ? mix(horizon, zenith, pow(ry, mix(0.65, 1.35, rough)))
        : mix(horizon, ground, smoothstep(0.0, 0.45, -ry));

    // Roughness attenuates sky horizon contrast slightly toward mid-hemisphere average
    vec3 hemi_avg = mix(horizon, (zenith + ground) * 0.5, 0.45);
    vec3 dome = mix(sky_col, hemi_avg, clamp(rough * 0.65, 0.0, 0.70));

    if (has_sun) {
        float cos_sun = max(dot(r, normalize(sun_dir)), 0.0);
        float sun_exp = mix(48.0, 3.0, rough * rough);
        dome += sun_col * pow(cos_sun, sun_exp) * mix(0.35, 0.08, rough);
    }

    float sun_luma = dot(sun_col, vec3(0.2126, 0.7152, 0.0722));
    float env_scale = has_sun ? clamp(sun_luma * 0.32, 0.14, 0.75) : clamp(ambient * 1.2, 0.0, 0.45);
    return max(dome * (open_r * env_scale), vec3(0.0));
}

// Smoothly attenuates flat global ambient inside enclosed unlit rooms/caves (via trilinear World SDF
// roof/hemisphere openness — zero stochastic noise!) and honors manual ReflectionProbe `diffuse_gi_boost`
// darkening/boost volumes, while leaving Unlit mode (`ambient_count.y <= 0.5`) and open exteriors at 1.0.
float eval_ambient_enclosure(vec3 world_pos, vec3 n) {
    if (ambient_count.y <= 0.5) return 1.0;

    float sky_scale = 1.0;
    // Only evaluate World-SDF ambient enclosure when a GI solver is active; when GI is Off,
    // keep ambient clean and uniform without coarse voxel-grid mottling on flat walls.
    if (sdf_info.x > 0.5 && probe_sky_horizon.w > 0.5) {
        float near_step = max(sdf_near_origin_step.w, 0.18);
        vec3 ro = world_pos + n * (near_step * 1.45);

        // 1. Tight overhead roof shaft (`0.15 * t + 0.05` cone): detects actual ceilings directly
        //    above without mistaking lateral walls 1-4m away for a roof over an open sunlit floor!
        vec3 dir_up = normalize(vec3(0.0, 1.0, 0.0) + n * 0.10);
        float open_up = 1.0;
        float tu = 0.18;
        for (int i = 0; i < 12; ++i) {
            float du = sample_world_sdf(ro + dir_up * tu);
            if (du <= -0.02) { open_up = 0.0; break; }
            open_up = min(open_up, smoothstep(-0.02, tu * 0.15 + 0.05, du));
            if (open_up <= 0.01 || tu > 6.5) break;
            tu += clamp(du * 0.85, 0.14, 0.85);
        }

        float sky_vis = open_up;
        if (n.y > 0.55) {
            // On upward-facing floors/ramps, `dir_n` and `dir_sky` would otherwise collapse onto
            // `(0, 1, 0)`, turning any small floating prop overhead into a pitch-black enclosed room
            // (a fake second vertical shadow!). Sample 4 diagonal 44°-elevation sky-escape rays:
            // open-air ground under a floating cube sees open sky (1.0), while a sealed dark room
            // blocks both overhead and all 4 diagonal rays (0.0).
            const vec3 diag_dirs[4] = vec3[4](
                vec3( 0.719, 0.695,  0.000),
                vec3(-0.719, 0.695,  0.000),
                vec3( 0.000, 0.695,  0.719),
                vec3( 0.000, 0.695, -0.719)
            );
            float open_diag = 0.0;
            for (int k = 0; k < 4; ++k) {
                float od = 1.0;
                float td = 0.20;
                for (int i = 0; i < 10; ++i) {
                    float dd = sample_world_sdf(ro + diag_dirs[k] * td);
                    if (dd <= -0.02) { od = 0.0; break; }
                    od = min(od, smoothstep(-0.02, td * 0.18 + 0.06, dd));
                    if (od <= 0.01 || td > 5.5) break;
                    td += clamp(dd * 0.85, 0.16, 0.85);
                }
                open_diag += od;
            }
            open_diag *= 0.25;
            sky_vis = clamp(open_up * 0.16 + open_diag * 0.84, 0.0, 1.0);
        } else {
            // 2. Outward surface-normal ray: distinguishes open-front alcoves/windows (where the
            //    interior faces open sky/air) from truly sealed 6-wall dark rooms.
            vec3 dir_n = (n.y < -0.55) ? normalize(vec3(n.x, 0.15, n.z) + vec3(0.0, 0.05, 0.0)) : normalize(n);
            float open_n = 1.0;
            float tn = 0.18;
            for (int i = 0; i < 10; ++i) {
                float dn = sample_world_sdf(ro + dir_n * tn);
                if (dn <= -0.02) { open_n = 0.0; break; }
                open_n = min(open_n, smoothstep(-0.02, tn * 0.22 + 0.07, dn));
                if (open_n <= 0.01 || tn > 5.5) break;
                tn += clamp(dn * 0.85, 0.16, 0.85);
            }

            // 3. Tilted sky-hemisphere ray (distinct from `dir_up` on vertical walls and overhangs).
            vec3 dir_sky = normalize(n * 0.65 + vec3(0.0, 0.76, 0.0));
            float open_sky = 1.0;
            float ts = 0.18;
            for (int i = 0; i < 10; ++i) {
                float ds = sample_world_sdf(ro + dir_sky * ts);
                if (ds <= -0.02) { open_sky = 0.0; break; }
                open_sky = min(open_sky, smoothstep(-0.02, ts * 0.22 + 0.07, ds));
                if (open_sky <= 0.01 || ts > 5.5) break;
                ts += clamp(ds * 0.85, 0.16, 0.85);
            }

            sky_vis = clamp(max(open_up, max(open_n * 0.72, open_sky * 0.82)), 0.0, 1.0);
        }
        sky_scale = mix(0.0, 1.0, smoothstep(0.04, 0.68, sky_vis));
    }

    float probe_scale = 1.0;
    if (probe_info.w > 0.5) {
        vec3 to_cam_e = cam_pos.xyz - world_pos;
        float cam_dist_e = length(to_cam_e);
        vec3 V_cam_e = to_cam_e / max(cam_dist_e, 1e-6);
        int n_probes = clamp(int(round(probe_info.x)), 0, MAX_PROBES);
        float w_sum = 0.0;
        float mul_acc = 0.0;
        for (int i = 0; i < n_probes; ++i) {
            GpuProbe pr = probes[i];
            float rad = pr.pos_radius.w;
            if (rad <= 1e-3) continue;
            int slot_i;
            bool bp_i;
            float amb_m;
            decode_probe_slot_flags(pr.box_max_slot.w, slot_i, bp_i, amb_m);
            if (abs(amb_m - 1.0) <= 1e-3 && pr.box_min_int.w <= 1e-4) continue;
            float dist = length(world_pos - pr.pos_radius.xyz);
            float d_norm = dist / rad;
            if (d_norm >= 1.25) continue;
            float w = 1.0 - smoothstep(0.25, 1.05, d_norm);
            if (bp_i) {
                vec3 bmin = pr.box_min_int.xyz;
                vec3 bmax = pr.box_max_slot.xyz;
                vec3 ext = max((bmax - bmin) * 0.5, vec3(0.05));
                vec3 ctr = (bmin + bmax) * 0.5;
                vec3 q = abs(world_pos - ctr) / ext;
                float q_max = max(q.x, max(q.y, q.z));
                float w_box = 1.0 - smoothstep(0.55, 1.15, q_max);
                w = w_box * clamp(w * 2.0, 0.0, 1.0);
            }
            if (w <= 1e-4) continue;
            // Prevent dark interior room probes from bleeding through thin walls onto exterior surfaces.
            w *= eval_probe_sdf_vis(world_pos, n, V_cam_e, cam_dist_e, pr.pos_radius.xyz);
            if (w <= 1e-4) continue;
            w_sum += w;
            mul_acc += clamp(amb_m, 0.0, 2.0) * w;
        }
        if (w_sum > 1e-4) {
            float avg_mul = mul_acc / w_sum;
            probe_scale = mix(1.0, avg_mul, clamp(w_sum, 0.0, 1.0));
        }
    }
    return sky_scale * probe_scale;
}

#endif
