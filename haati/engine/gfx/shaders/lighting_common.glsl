// Shared lighting, attenuation, and 16-tile 4096x4096 shadow atlas sampling
// for Haati's built-in "lit" shader and custom surface shaders (PBR, Specular,
// Material Studio). Include after `#version 450` and set-2 texture bindings `0..6`.
//
// SDL_GPU SPIR-V convention:
//   - Fragment sampled textures: set = 2 (6=u_probe_atlas, 7=u_shadow_map, 8=u_ddgi_irradiance, 9=u_ddgi_depth, 10=u_world_sdf_near, 11=u_world_sdf_far)
//   - Fragment uniform buffers:  set = 3 (binding 0 = LightUBO, binding 1 = MaterialUBO)

layout(set = 2, binding = 6) uniform sampler2D u_probe_atlas;
layout(set = 2, binding = 7) uniform sampler2DShadow u_shadow_map;
layout(set = 2, binding = 8) uniform sampler2D u_ddgi_irradiance;
layout(set = 2, binding = 9) uniform sampler2D u_ddgi_depth;
layout(set = 2, binding = 10) uniform sampler3D u_world_sdf_near;
layout(set = 2, binding = 11) uniform sampler3D u_world_sdf_far;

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
    vec4 ambient_count;     // x = ambient floor, y = light count
    vec4 cam_pos;           // xyz = camera world position
    GpuLight lights[MAX_LIGHTS];
    mat4 shadow_mats[16];   // 0..2 dir CSM, 3 spot, 4..9 point0, 10..15 point1
    vec4 cascade_splits;    // xyz = cascade max dists from cam, w = spot caster light index (<0 if none)
    vec4 shadow_atlas_info; // x = 1.0/atlas_dim, y = dir_enabled (>0.5), z = spot_alpha (0..1), w = any_enabled (>0.5)
    vec4 point_shadow_info; // x = point0 light idx (<0 none), y = point1 light idx (<0 none), z = p0_alpha (0..1), w = p1_alpha (0..1)
    vec4 probe_info;        // x = active count (0..32), y = spec_intensity, z = diffuse_gi_intensity, w = enabled (>0.5)
    vec4 probe_sky_top;       // rgb = linear sky top color, w = 1.0 / 2048.0
    vec4 probe_sky_horizon;   // rgb = linear sky horizon color, w = unused
    GpuProbe probes[MAX_PROBES];
    vec4 ddgi_info;            // x = enabled (>0.5), y = intensity, z = normal_bias, w = view_bias
    vec4 ddgi_origin_step[3];  // xyz = cascade world origin, w = spacing
    vec4 ddgi_scroll_count[3]; // xyz = integer toroidal scroll offset, w = capture active (>0.5)
    vec4 sdf_info;             // x = enabled (>0.5), y = dfao_intensity, z = near_inv_extent, w = far_inv_extent
    vec4 sdf_near_origin_step; // xyz = near min origin, w = near voxel size
    vec4 sdf_far_origin_step;  // xyz = far min origin,  w = far voxel size
};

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

bool project_shadow_tile(int tile, vec3 world_pos, vec3 n, vec3 L, float texel_world, float bias_mul, out vec2 tile_uv, out float proj_z) {
    float ndotl = clamp(dot(n, -L), 0.0, 1.0);
    float slope = sqrt(max(1.0 - ndotl * ndotl, 0.0));
    float normal_offset = min(texel_world * (0.42 + 0.85 * slope) * bias_mul, max(texel_world * 1.65, 0.028));
    vec3 biased_pos = world_pos + n * normal_offset;

    vec4 clip = shadow_mats[tile] * vec4(biased_pos, 1.0);
    if (clip.w <= 1e-6) return false;
    vec3 proj = clip.xyz / clip.w;
    // matrix4_*_z01 outputs Z in [0, 1]; framebuffer +Y is top -> V = 0.5 - 0.5*Y.
    tile_uv = vec2(proj.x * 0.5 + 0.5, 0.5 - proj.y * 0.5);
    if (tile_uv.x <= 0.004 || tile_uv.x >= 0.996 || tile_uv.y <= 0.004 || tile_uv.y >= 0.996) return false;
    if (proj.z <= 0.0 || proj.z >= 1.0) return false;
    proj_z = proj.z;
    return true;
}

// Receiver-Plane Depth Bias via screen-space UV-depth Jacobian: computes exact depth gradient across filter taps
// so angled surfaces don't acne across wide PCF kernels without increasing peter-panning normal offset.
vec2 compute_receiver_plane_depth_bias(vec2 atlas_uv, float proj_z) {
    vec3 uvz = vec3(atlas_uv, proj_z);
    vec3 d_dx = dFdx(uvz);
    vec3 d_dy = dFdy(uvz);
    float det = d_dx.x * d_dy.y - d_dx.y * d_dy.x;
    // Guard against ill-conditioned fp32 2x2 quad UV deltas on wide shadow cascades so flat floors never Moire-band.
    if (abs(det) <= 1e-7) {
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
float sample_shadow_tile_projected_lod(int tile, vec2 tile_uv, float proj_z, float depth_eps, float strength, int filter_lod) {
    bool single_probe_shadow = (shadow_atlas_info.x > 0.0003);
    vec3 tr = single_probe_shadow ? vec3(0.0, 0.0, 1.0) : shadow_tile_rect(tile);
    float texel = shadow_atlas_info.x;
    vec2 uv_min = tr.xy + vec2(1.5 * texel);
    vec2 uv_max = tr.xy + vec2(tr.z - 1.5 * texel);
    vec2 center_uv = tr.xy + tile_uv * tr.z;
    float base_cmp = clamp(proj_z - depth_eps, 0.0, 1.0);
    vec2 rpb = compute_receiver_plane_depth_bias(center_uv, proj_z);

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
        sum3 += uw0 * vw0 * texture(u_shadow_map, vec3(p00, clamp(base_cmp + clamp(dot(p00 - center_uv, rpb), -0.00025, 0.00025), 0.0, 1.0)));
        sum3 += uw1 * vw0 * texture(u_shadow_map, vec3(p10, clamp(base_cmp + clamp(dot(p10 - center_uv, rpb), -0.00025, 0.00025), 0.0, 1.0)));
        sum3 += uw0 * vw1 * texture(u_shadow_map, vec3(p01, clamp(base_cmp + clamp(dot(p01 - center_uv, rpb), -0.00025, 0.00025), 0.0, 1.0)));
        sum3 += uw1 * vw1 * texture(u_shadow_map, vec3(p11, clamp(base_cmp + clamp(dot(p11 - center_uv, rpb), -0.00025, 0.00025), 0.0, 1.0)));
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
            float tap_cmp = clamp(base_cmp + clamp(dot(pt - center_uv, rpb), -0.00025, 0.00025), 0.0, 1.0);
            sum += uws[ix] * vws[iy] * texture(u_shadow_map, vec3(pt, tap_cmp));
        }
    }

    return mix(1.0, sum * (1.0 / 144.0), clamp(strength, 0.0, 1.0));
}

float sample_shadow_tile_projected(int tile, vec2 tile_uv, float proj_z, float depth_eps, float strength) {
    return sample_shadow_tile_projected_lod(tile, vec2(tile_uv), proj_z, depth_eps, strength, 1);
}

float eval_directional_shadow(vec3 world_pos, vec3 n, vec3 L, float base_bias, float strength) {
    float bias_mul = clamp(base_bias / 0.0015, 0.15, 4.0);
    float radii[3] = float[3](cascade_splits.x, cascade_splits.y, cascade_splits.z);
    bool single_probe_shadow = (shadow_atlas_info.x > 0.0003);
    int max_casc = single_probe_shadow ? 1 : 3;

    for (int c = 0; c < max_casc; ++c) {
        float tw = (2.0 * max(radii[c], 1.0)) / 2048.0;
        vec2 uv_c;
        float pz_c;
        if (!project_shadow_tile(c, world_pos, n, L, tw, bias_mul, uv_c, pz_c)) continue;

        float depth_eps = 0.00012 * bias_mul * (1.0 + float(c) * 0.55);
        float edge_dist = max(abs(uv_c.x - 0.5), abs(uv_c.y - 0.5)) * 2.0;
        // Crisp 4-tap 3x3 B-Spline Tent PCF across all directional cascades: 2x sharper contact edges,
        // zero blur jump across cascade splits, and 2.25x fewer shadow-atlas fetches per fragment.
        int lod_c = single_probe_shadow ? 2 : 1;
        float sh_c = sample_shadow_tile_projected_lod(c, uv_c, pz_c, depth_eps, strength, lod_c);

        if (!single_probe_shadow && c < 2 && edge_dist > 0.55) {
            float tw_next = (2.0 * max(radii[c + 1], 1.0)) / 2048.0;
            vec2 uv_n;
            float pz_n;
            if (project_shadow_tile(c + 1, world_pos, n, L, tw_next, bias_mul, uv_n, pz_n)) {
                float eps_n = 0.00012 * bias_mul * (1.0 + float(c + 1) * 0.55);
                float sh_n = sample_shadow_tile_projected_lod(c + 1, uv_n, pz_n, eps_n, strength, 1);
                float blend = smoothstep(0.55, 0.96, edge_dist);
                return mix(sh_c, sh_n, blend);
            }
        } else if ((single_probe_shadow || c == 2) && edge_dist > 0.68) {
            return mix(sh_c, 1.0, smoothstep(0.68, 0.98, edge_dist));
        }
        return sh_c;
    }
    return 1.0;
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

float sample_shadow_tile_lod_smooth(int tile, vec2 uv, float pz, float eps, float strength, float dist, float d0, float d1) {
    if (dist <= d0) {
        return sample_shadow_tile_projected_lod(tile, uv, pz, eps, strength, 0);
    }
    if (dist >= d1) {
        return sample_shadow_tile_projected_lod(tile, uv, pz, eps, strength, 1);
    }
    float sh0 = sample_shadow_tile_projected_lod(tile, uv, pz, eps, strength, 0);
    float sh1 = sample_shadow_tile_projected_lod(tile, uv, pz, eps, strength, 1);
    return mix(sh0, sh1, smoothstep(d0, d1, dist));
}

float eval_light_shadow(int light_idx, GpuLight l, vec3 world_pos, vec3 n, vec3 L, float diffuse) {
    if (diffuse <= 0.0 || l.params.y >= -1.5) {
        return 1.0;
    }
    float bias = l.params.w > 0.0 ? l.params.w : 0.0015;
    if (l.pos_type.w < 0.5) {
        if (shadow_atlas_info.w > 0.5 && shadow_atlas_info.y > 0.5) {
            return eval_directional_shadow(world_pos, n, L, bias, l.params.z);
        }
        return 1.0;
    }
    float bias_mul = clamp(bias / 0.0015, 0.15, 4.0);
    float dist = length(world_pos - l.pos_type.xyz);
    if (l.pos_type.w > 1.5) {
        int spot_caster = int(round(cascade_splits.w));
        float spot_alpha = clamp(shadow_atlas_info.z, 0.0, 1.0);
        if (shadow_atlas_info.w > 0.5 && light_idx == spot_caster && spot_alpha > 0.005) {
            float outer_cos = clamp(l.color_outer.w, 0.05, 0.999);
            float half_tan = sqrt(max(1.0 - outer_cos * outer_cos, 0.001)) / outer_cos;
            float tw = clamp((2.0 * dist * half_tan) / 1024.0, 0.002, 0.25);
            vec2 suv;
            float spz;
            if (project_shadow_tile(3, world_pos, n, L, tw, bias_mul, suv, spz)) {
                float sh_at = sample_shadow_tile_lod_smooth(3, suv, spz, 0.00006 * bias_mul, l.params.z, dist, 15.0, 23.0);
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
        if (project_shadow_tile(4 + face, world_pos, n, L, tw, bias_mul, puv, ppz)) {
            float sh_at = sample_shadow_tile_lod_smooth(4 + face, puv, ppz, 0.00008 * bias_mul, l.params.z, dist, 6.5, 10.5);
            if (w_p0 >= 0.999) return sh_at;
            float sh_sdf = eval_world_sdf_light_shadow(world_pos, n, l.pos_type.xyz, dist, l.params.z);
            return mix(sh_sdf, sh_at, w_p0);
        }
    }
    float w_p1 = clamp(point_shadow_info.w, 0.0, 1.0);
    if (shadow_atlas_info.w > 0.5 && light_idx == p1 && w_p1 > 0.005) {
        vec2 puv;
        float ppz;
        if (project_shadow_tile(10 + face, world_pos, n, L, tw, bias_mul, puv, ppz)) {
            float sh_at = sample_shadow_tile_lod_smooth(10 + face, puv, ppz, 0.00008 * bias_mul, l.params.z, dist, 6.5, 10.5);
            if (w_p1 >= 0.999) return sh_at;
            float sh_sdf = eval_world_sdf_light_shadow(world_pos, n, l.pos_type.xyz, dist, l.params.z);
            return mix(sh_sdf, sh_at, w_p1);
        }
    }
    return eval_world_sdf_light_shadow(world_pos, n, l.pos_type.xyz, dist, l.params.z);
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
    vec3 rd = normalize(r_dir);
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
    vec3 corr = normalize(hit_pos - probe_pos);
    vec3 ctr = (box_min + box_max) * 0.5;
    vec3 ext = max((box_max - box_min) * 0.5, vec3(0.05));
    vec3 q = abs(world_pos - ctr) / ext;
    float q_max = max(q.x, max(q.y, q.z));
    float box_blend = 1.0 - smoothstep(0.70, 1.00, q_max);
    return normalize(mix(rd, corr, box_blend));
}

vec3 sample_probe_specular(int slot, vec3 dir, float rough) {
    float r = clamp(rough, 0.0, 1.0);
    float lod = pow(r, 0.65) * 2.0;
    if (lod <= 1.0) {
        vec3 c0 = texture(u_probe_atlas, probe_atlas_uv(slot, 0, dir)).rgb;
        vec3 c1 = texture(u_probe_atlas, probe_atlas_uv(slot, 1, dir)).rgb;
        return mix(c0, c1, lod);
    }
    vec3 c1 = texture(u_probe_atlas, probe_atlas_uv(slot, 1, dir)).rgb;
    vec3 c2 = texture(u_probe_atlas, probe_atlas_uv(slot, 2, dir)).rgb;
    return mix(c1, c2, clamp(lod - 1.0, 0.0, 1.0));
}

vec3 sample_probe_irradiance(int slot, vec3 n) {
    return texture(u_probe_atlas, probe_atlas_uv(slot, 2, normalize(n))).rgb;
}

// =============================================================================
// Cascaded Toroidal DDGI Diffuse GI + Chebyshev Visibility Sampling
// =============================================================================

vec2 ddgi_oct_encode(vec3 n) {
    float l1 = abs(n.x) + abs(n.y) + abs(n.z);
    n /= max(l1, 1e-6);
    if (n.y < 0.0) {
        vec2 sgn = vec2(n.x >= 0.0 ? 1.0 : -1.0, n.z >= 0.0 ? 1.0 : -1.0);
        vec2 w = (1.0 - abs(n.zx)) * sgn;
        n.x = w.x;
        n.z = w.y;
    }
    return n.xz * 0.5 + 0.5;
}

int ddgi_probe_global_idx(int cascade, ivec3 cell) {
    ivec3 dims = (cascade == 0) ? ivec3(12, 4, 12) : ivec3(8, 4, 8);
    ivec3 wrapped = ((cell % dims) + dims) % dims;
    int base_idx = (cascade == 0) ? 0 : ((cascade == 1) ? 576 : 832);
    return base_idx + wrapped.y * (dims.x * dims.z) + wrapped.z * dims.x + wrapped.x;
}

vec3 ddgi_probe_offset(int cascade, ivec3 cell) {
    int gidx = ddgi_probe_global_idx(cascade, cell);
    vec4 m = texelFetch(u_ddgi_irradiance, ivec2(gidx % 32, 342 + gidx / 32), 0);
    return clamp(m.xyz, vec3(-2.5), vec3(2.5));
}

vec2 ddgi_atlas_uv(int cascade, ivec3 cell, vec3 dir, float tile_px, float inner_px, float atlas_w, float atlas_h) {
    int global_idx = ddgi_probe_global_idx(cascade, cell);
    int col = global_idx % 32;
    int row = global_idx / 32;
    vec2 oct_uv = clamp(ddgi_oct_encode(normalize(dir)), vec2(0.0), vec2(1.0));
    vec2 tile_px_pos = vec2(1.0) + oct_uv * inner_px;
    return vec2((float(col) * tile_px + tile_px_pos.x) / atlas_w, (float(row) * tile_px + tile_px_pos.y) / atlas_h);
}

vec3 eval_ddgi_cascade(int c, vec3 world_pos, vec3 n, vec3 V, out float cascade_cov) {
    cascade_cov = 0.0;
    vec3 origin = ddgi_origin_step[c].xyz;
    float spacing = ddgi_origin_step[c].w;
    if (spacing <= 0.01) return vec3(0.0);

    ivec3 dims = (c == 0) ? ivec3(12, 4, 12) : ivec3(8, 4, 8);
    float bias_dist = min(spacing * 0.12, 0.40) * max(ddgi_info.z, 0.0);
    vec3 bias_vec = (n * 0.72 + V * 0.28) * bias_dist;
    vec3 biased_pos = world_pos + bias_vec;
    vec3 grid_coord = (biased_pos - origin) / spacing;

    vec3 grid_max = vec3(dims - ivec3(1));
    if (any(lessThan(grid_coord, vec3(-0.95))) || any(greaterThan(grid_coord, grid_max + vec3(0.95)))) {
        return vec3(0.0);
    }

    float margin_x = min(grid_coord.x, grid_max.x - grid_coord.x);
    float margin_y = min(grid_coord.y + 0.35, grid_max.y - grid_coord.y);
    float margin_z = min(grid_coord.z, grid_max.z - grid_coord.z);
    float min_margin = min(min(margin_x, margin_y), margin_z);
    float edge_w = (c == 2)
        ? smoothstep(-0.85, 0.15, min_margin)
        : smoothstep(-0.25, 0.45, min_margin);
    if (edge_w <= 1e-4) return vec3(0.0);

    ivec3 scroll = ivec3(round(ddgi_scroll_count[c].xyz));
    ivec3 base_cell = ivec3(clamp(floor(grid_coord), vec3(0.0), vec3(dims - ivec3(2))));
    vec3 alpha = clamp(grid_coord - vec3(base_cell), vec3(0.0), vec3(1.0));

    vec3 irr_sum = vec3(0.0);
    float w_sum = 0.0;
    float vis_tri_sum = 0.0;
    int valid_corners = 0;

    for (int dz = 0; dz <= 1; ++dz) {
        float wz = dz == 0 ? (1.0 - alpha.z) : alpha.z;
        for (int dy = 0; dy <= 1; ++dy) {
            float wy = dy == 0 ? (1.0 - alpha.y) : alpha.y;
            for (int dx = 0; dx <= 1; ++dx) {
                float wx = dx == 0 ? (1.0 - alpha.x) : alpha.x;
                float tri_raw = wx * wy * wz;

                ivec3 local_cell = base_cell + ivec3(dx, dy, dz);
                ivec3 world_cell = scroll + local_cell;
                vec3 probe_pos = origin + vec3(local_cell) * spacing + ddgi_probe_offset(c, world_cell);

                vec3 bdelta = biased_pos - probe_pos;
                float bdist = length(bdelta);
                vec3 probe_to_pt = bdist > 1e-4 ? (bdelta / bdist) : vec3(0.0, 1.0, 0.0);

                vec4 d_sample = texture(u_ddgi_depth, ddgi_atlas_uv(c, world_cell, probe_to_pt, 34.0, 32.0, 1088.0, 1156.0));
                float w_valid = smoothstep(0.15, 0.85, d_sample.b);
                if (w_valid <= 1e-4) continue;
                valid_corners += 1;

                vec3 raw_dir = normalize(probe_pos - world_pos);
                float ndp = dot(raw_dir, n);
                float wrap = 0.5 * (ndp + 1.0);
                float w_back = max(0.04, wrap * wrap * 0.85 + smoothstep(-0.08, 0.25, ndp) * 0.15);

                float w_cheb = 1.0;
                float d_ref = d_sample.r;
                if (bdist > d_ref) {
                    float raw_var = abs(d_sample.g - d_sample.r * d_sample.r);
                    float max_var = max(0.28 * d_ref * d_ref, 0.15 * spacing);
                    float min_var = mix(0.045, 0.015, abs(dot(probe_to_pt, n))) * spacing;
                    float variance = clamp(raw_var, min_var, max_var);
                    float d_diff = bdist - d_ref;
                    w_cheb = variance / (variance + d_diff * d_diff);
                    w_cheb = pow(clamp(w_cheb, 0.0, 1.0), 1.5);
                }

                vis_tri_sum += tri_raw * w_valid * smoothstep(0.0, 0.18, w_cheb);

                float w = tri_raw * w_valid * w_back * w_cheb;
                if (w <= 1e-6) continue;

                vec3 irr = max(texture(u_ddgi_irradiance, ddgi_atlas_uv(c, world_cell, n, 10.0, 8.0, 320.0, 376.0)).rgb, vec3(0.0));
                irr_sum += irr * w;
                w_sum += w;
            }
        }
    }

    if (valid_corners == 0 || w_sum <= 1e-6) return vec3(0.0);
    cascade_cov = edge_w * smoothstep(0.005, 0.08, vis_tri_sum);
    return max(irr_sum / w_sum, vec3(0.0));
}

vec3 eval_ddgi_irradiance(vec3 world_pos, vec3 n, vec3 V, out float out_cov) {
    out_cov = 0.0;
    if (ddgi_info.x <= 0.5) return vec3(0.0);

    vec3 acc = vec3(0.0);
    float rem = 1.0;
    for (int c = 0; c < 3; ++c) {
        float c_cov;
        vec3 c_irr = eval_ddgi_cascade(c, world_pos, n, V, c_cov);
        if (c_cov > 1e-4) {
            float contrib = c_cov * rem;
            acc += c_irr * contrib;
            rem *= (1.0 - c_cov);
            if (rem <= 1e-3) break;
        }
    }
    out_cov = clamp(1.0 - rem, 0.0, 1.0);
    if (out_cov <= 1e-4) return vec3(0.0);
    return (acc / out_cov) * max(ddgi_info.y, 0.0);
}

void decode_probe_slot_flags(float w_raw, out int slot, out bool box_proj, out float amb_mul) {
    int packed = max(int(round(w_raw)), 0);
    int lo = packed & 255;
    int hi = packed >> 8;
    box_proj = (lo >= 100);
    slot = clamp(lo - (box_proj ? 128 : 0), 0, 63);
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
    for (int s = 0; s < 10; ++s) {
        if (t >= t_end) break;
        float d = sample_world_sdf(p0 + dir * t);
        min_d = min(min_d, d);
        if (d <= 0.03) return 0.0;
        t += clamp(d * 0.85, 0.14, 1.20);
    }
    return smoothstep(0.03, 0.14, min_d);
}

// Probe visibility check that distinguishes self-occlusion on convex foreground props
// (e.g. a camera-facing sphere in front of the room probe) from genuine wall dividers.
float eval_probe_sdf_vis(vec3 world_pos, vec3 n, vec3 V_cam, vec3 probe_pos) {
    vec3 vis_origin = world_pos + n * 0.08 + V_cam * 0.12;
    float direct_vis = eval_sdf_segment_vis(vis_origin, probe_pos);
    if (direct_vis >= 0.85) return direct_vis;

    vec3 to_p = probe_pos - world_pos;
    float dist = length(to_p);
    if (dist <= 0.25) return 1.0;
    vec3 dir = to_p / dist;

    // Only attempt local prop-skirt bypass when the probe sits behind/beside the surface normal;
    // a divider wall keeps all 0.85m local waypoints on the same side of the wall so leg 2 still hits it.
    if (dot(n, dir) < 0.35) {
        vec3 p_start = world_pos + n * 0.20 + V_cam * 0.14;
        vec3 up_ref = abs(dir.y) < 0.9 ? vec3(0.0, 1.0, 0.0) : vec3(1.0, 0.0, 0.0);
        vec3 t_horiz = normalize(cross(dir, up_ref));
        vec3 cand[3] = vec3[3](
            p_start + vec3(0.0, 0.85, 0.0),
            p_start + t_horiz * 0.85,
            p_start - t_horiz * 0.85
        );
        for (int k = 0; k < 3; ++k) {
            if (sample_world_sdf(cand[k]) > 0.12) {
                float v_leg1 = eval_sdf_segment_vis(p_start, cand[k]);
                if (v_leg1 > 0.5) {
                    float v_leg2 = eval_sdf_segment_vis(cand[k], probe_pos);
                    direct_vis = max(direct_vis, min(v_leg1, v_leg2));
                    if (direct_vis >= 0.9) break;
                }
            }
        }
    }
    return direct_vis;
}

float eval_reflection_probes_ex(vec3 world_pos, vec3 n, vec3 r, float rough, out vec3 out_spec, out vec3 out_diff, out float out_spec_cov) {
    out_spec = vec3(0.0);
    out_diff = vec3(0.0);
    out_spec_cov = 0.0;

    vec3 V_cam = normalize(cam_pos.xyz - world_pos);
    float ddgi_cov = 0.0;
    vec3 ddgi_diff = eval_ddgi_irradiance(world_pos, n, V_cam, ddgi_cov);

    float spec_cov = 0.0;
    vec3 fallback_diff = vec3(0.0);
    bool use_ddgi = ddgi_info.x > 0.5;
    if (probe_info.w > 0.5 && !(use_ddgi && probe_info.y <= 1e-4)) {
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
                float wall_vis = eval_probe_sdf_vis(world_pos, n, V_cam, pr.pos_radius.xyz);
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
                    vec3 rk = bp ? parallax_correct_dir(world_pos, r, pk.pos_radius.xyz, pk.box_min_int.xyz, pk.box_max_slot.xyz) : normalize(r);
                    float intk = pk.box_min_int.w;
                    spec_acc += sample_probe_specular(slot, rk, rough) * intk * bk;
                    if (!use_ddgi && probe_info.z > 1e-4) {
                        diff_acc += sample_probe_irradiance(slot, n) * (intk * amb_mk * bk);
                    }
                }
                out_spec = max(spec_acc * spec_cov, vec3(0.0));
                fallback_diff = max(diff_acc * spec_cov, vec3(0.0));
            }
        }
    }

    if (use_ddgi) {
        out_diff = ddgi_diff * ddgi_cov;
    } else {
        out_diff = fallback_diff * max(probe_info.z, 0.0);
    }
    out_spec_cov = spec_cov;
    return max(spec_cov, ddgi_cov);
}

float eval_reflection_probes(vec3 world_pos, vec3 n, vec3 r, float rough, out vec3 out_spec, out vec3 out_diff) {
    float dummy_cov = 0.0;
    return eval_reflection_probes_ex(world_pos, n, r, rough, out_spec, out_diff, dummy_cov);
}

float sample_world_sdf(vec3 world_pos) {
    if (sdf_info.x <= 0.5) return 100.0;
    vec3 n_uvw = (world_pos - sdf_near_origin_step.xyz) * sdf_info.z;
    if (all(greaterThan(n_uvw, vec3(0.02))) && all(lessThan(n_uvw, vec3(0.98)))) {
        float dn = texture(u_world_sdf_near, n_uvw).r;
        float margin = min(min(n_uvw.x, 1.0 - n_uvw.x), min(min(n_uvw.y, 1.0 - n_uvw.y), min(n_uvw.z, 1.0 - n_uvw.z)));
        if (margin >= 0.08) return dn;
        vec3 f_uvw = (world_pos - sdf_far_origin_step.xyz) * sdf_info.w;
        if (all(greaterThan(f_uvw, vec3(0.01))) && all(lessThan(f_uvw, vec3(0.99)))) {
            float df = texture(u_world_sdf_far, f_uvw).r;
            return mix(df, dn, smoothstep(0.02, 0.08, margin));
        }
        return dn;
    }
    vec3 f_uvw = (world_pos - sdf_far_origin_step.xyz) * sdf_info.w;
    if (all(greaterThan(f_uvw, vec3(0.01))) && all(lessThan(f_uvw, vec3(0.99)))) {
        return texture(u_world_sdf_far, f_uvw).r;
    }
    return 100.0;
}

// 4-tap Distance Field Ambient Occlusion (DFAO) along surface normal tuned for 0.18m near SDF.
float eval_world_dfao(vec3 world_pos, vec3 n) {
    if (sdf_info.x <= 0.5 || sdf_info.y <= 1e-4) return 1.0;
    vec3 base_p = world_pos + n * 0.14;
    float d0 = sample_world_sdf(base_p);
    // Only soften extreme deep-solid burial; never invert concave 90-degree corners/lips upward to 1.0!
    float buried = 1.0 - smoothstep(-0.45, -0.18, sample_world_sdf(world_pos + n * 0.06));

    const float taps[4] = float[4](0.32, 0.72, 1.30, 2.05);
    const float wts[4]  = float[4](0.40, 0.28, 0.20, 0.12);
    float occ = 0.0;
    float w_tot = 0.0;
    for (int i = 0; i < 4; ++i) {
        float t = taps[i];
        float d = sample_world_sdf(base_p + n * t);
        float ratio = clamp((d + 0.06) / max(t + 0.20, 0.20), 0.0, 1.0);
        occ += (1.0 - ratio) * wts[i];
        w_tot += wts[i];
    }
    float crease_occ = 1.0 - smoothstep(-0.10, 0.14, d0);
    float occ_norm = clamp(smoothstep(0.18, 0.82, occ / max(w_tot, 1e-4)) + crease_occ * 0.28, 0.0, 1.0);
    float ao_raw = clamp(1.0 - occ_norm * clamp(sdf_info.y, 0.0, 1.25) * 0.55, 0.62, 1.0);
    return mix(ao_raw, max(ao_raw, 0.86), buried * 0.5);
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
    if (ambient_count.y <= 0.5 || ddgi_scroll_count[0].w > 0.5) return 1.0;

    float sky_scale = 1.0;
    if (sdf_info.x > 0.5) {
        vec3 ro = world_pos + n * 0.24;
        vec3 dir_zenith = normalize(vec3(0.0, 0.88, 0.0) + n * 0.28);
        vec3 dir_hemi   = normalize(n * 0.78 + vec3(0.0, 0.42, 0.0));
        // Adaptive SDF sphere-tracing prevents fixed steps from jumping over thin roofs.
        float open_z = 1.0;
        float tz = 0.25;
        for (int i = 0; i < 8; ++i) {
            float dz = sample_world_sdf(ro + dir_zenith * tz);
            open_z = min(open_z, clamp((dz + 0.12) / (tz * 0.55), 0.0, 1.0));
            if (open_z <= 0.02 || tz > 8.5) break;
            tz += clamp(dz * 0.85, 0.18, 1.15);
        }
        float open_h = 1.0;
        float th = 0.25;
        for (int i = 0; i < 8; ++i) {
            float dh = sample_world_sdf(ro + dir_hemi * th);
            open_h = min(open_h, clamp((dh + 0.12) / (th * 0.55), 0.0, 1.0));
            if (open_h <= 0.02 || th > 8.5) break;
            th += clamp(dh * 0.85, 0.18, 1.15);
        }
        float sky_vis = clamp(max(open_z * 0.85, open_h * 0.65) + 0.25 * open_z * open_h, 0.0, 1.0);
        sky_scale = mix(0.22, 1.0, smoothstep(0.05, 0.75, sky_vis));
    }

    float probe_scale = 1.0;
    if (probe_info.w > 0.5) {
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
