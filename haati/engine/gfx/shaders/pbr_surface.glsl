// Shared PBR Surface Shading, Cotangent Normal Perturbation, Mikkelsen Bump Mapping,
// Tangent-Space Parallax Offset, Crisp Sampling, World Micro-Detail & SSR MRT Packing.
//
// Include AFTER `#include "lighting_common.glsl"`. Both built-in `lit.frag.glsl` and
// Material Studio compiled shaders evaluate through `eval_pbr_surface(...)` so they
// stay 100% pixel-identical across shadows, reflection probes, sky spec, DDGI, World SDF
// DFAO, micro-detail, and SSR albedo MRT output.

#ifndef HAATI_PBR_SURFACE_GLSL
#define HAATI_PBR_SURFACE_GLSL

// Derivative-guided anti-aliased sub-texel crisp filter: eliminates bilinear magnification blur on
// procedural/tile/CSG textures close-up while preserving 16x anisotropic mipmapping at distance.
vec4 sample_tex_crisp(sampler2D smp, vec2 uv) {
    ivec2 isz = textureSize(smp, 0);
    if (isz.x <= 4 || isz.y <= 4) {
        return texture(smp, uv);
    }
    vec2 sz = vec2(isz);
    vec2 dx = dFdx(uv);
    vec2 dy = dFdy(uv);
    vec2 fw = max(abs(dx) + abs(dy), vec2(1e-6)) * sz;
    float max_fw = max(fw.x, fw.y);
    if (max_fw >= 0.90) {
        return textureGrad(smp, uv, dx, dy);
    }
    float crisp_amt = (1.0 - smoothstep(0.30, 0.90, max_fw)) * 0.78;
    vec2 p = uv * sz - vec2(0.5);
    vec2 i = floor(p);
    vec2 f = p - i;
    vec2 f_sharp = clamp((f - vec2(0.5)) / max(fw * 1.28, vec2(1e-4)) + vec2(0.5), vec2(0.0), vec2(1.0));
    vec2 f_cubic = f * f * (3.0 - 2.0 * f);
    vec2 uv_crisp = (i + mix(f_cubic, f_sharp, crisp_amt) + vec2(0.5)) / sz;
    return textureGrad(smp, uv_crisp, dx, dy);
}

float micro_hash21(vec2 p) {
    vec3 p3 = fract(vec3(p.xyx) * 0.1031);
    p3 += dot(p3, p3.yzx + 33.33);
    return fract((p3.x + p3.y) * p3.z);
}

// Analytical 2D value noise returning vec3(value, dV/dx, dV/dy) for zero-VRAM micro-normal detail.
vec3 micro_vnoise_grad(vec2 x) {
    vec2 i = floor(x);
    vec2 f = x - i;
    vec2 u = f * f * (3.0 - 2.0 * f);
    vec2 du = 6.0 * f * (1.0 - f);
    float a = micro_hash21(i + vec2(0.0, 0.0));
    float b = micro_hash21(i + vec2(1.0, 0.0));
    float c = micro_hash21(i + vec2(0.0, 1.0));
    float d = micro_hash21(i + vec2(1.0, 1.0));
    float k0 = a;
    float k1 = b - a;
    float k2 = c - a;
    float k3 = a - b - c + d;
    return vec3(
        k0 + k1 * u.x + k2 * u.y + k3 * u.x * u.y,
        du.x * (k1 + k3 * u.y),
        du.y * (k2 + k3 * u.x)
    );
}

// Nyquist-bandlimited world-space triplanar micro-grain (0 bytes VRAM): gives CSG walls, floors,
// blast craters, and sliced faces crisp close-up mineral detail while keeping mirrors optically pure.
void apply_world_micro_detail(vec3 world_pos, vec3 geom_n, float cam_dist, float px_world, inout vec3 albedo, inout vec3 n, inout float ao, inout float rough) {
    float dist_fade = 1.0 - smoothstep(4.5, 16.0, cam_dist);
    float rough_gate = smoothstep(0.18, 0.52, rough);
    float strength = dist_fade * rough_gate;
    if (strength <= 0.005) return;

    float oct1_w = 1.0 - smoothstep(0.008, 0.024, px_world);
    if (oct1_w <= 0.005) return;
    float oct2_w = 1.0 - smoothstep(0.0025, 0.0085, px_world);

    vec3 blend = abs(geom_n);
    blend = pow(max(blend - vec3(0.15), vec3(0.001)), vec3(4.0));
    blend /= (blend.x + blend.y + blend.z);

    // Apply exact chain-rule frequency multipliers (`26.0` and `78.0`) to noise spatial derivatives
    // (normalized by `1/26` into the outer micro-normal amplitude so octave 2 contributes its true 3x slope).
    vec3 g_yz = micro_vnoise_grad(world_pos.yz * 26.0) * oct1_w;
    vec3 g_xz = micro_vnoise_grad(world_pos.xz * 26.0) * oct1_w;
    vec3 g_xy = micro_vnoise_grad(world_pos.xy * 26.0) * oct1_w;
    g_yz.yz *= 26.0;
    g_xz.yz *= 26.0;
    g_xy.yz *= 26.0;
    if (oct2_w > 0.005) {
        vec3 g2_yz = micro_vnoise_grad(world_pos.yz * 78.0 + vec2(13.7, 7.1)) * (0.45 * oct2_w);
        vec3 g2_xz = micro_vnoise_grad(world_pos.xz * 78.0 + vec2(5.3, 19.9)) * (0.45 * oct2_w);
        vec3 g2_xy = micro_vnoise_grad(world_pos.xy * 78.0 + vec2(23.1, 3.7)) * (0.45 * oct2_w);
        g2_yz.yz *= 78.0;
        g2_xz.yz *= 78.0;
        g2_xy.yz *= 78.0;
        g_yz += g2_yz;
        g_xz += g2_xz;
        g_xy += g2_xy;
    }

    float norm_w = 1.0 / (oct1_w + 0.45 * oct2_w);
    float h_val = (g_yz.x * blend.x + g_xz.x * blend.y + g_xy.x * blend.z) * norm_w - 0.5;
    vec3 d_world = vec3(
        g_xz.y * blend.y + g_xy.y * blend.z,
        g_yz.y * blend.x + g_xy.z * blend.z,
        g_yz.z * blend.x + g_xz.z * blend.y
    ) * (norm_w / 26.0);
    vec3 surf_grad = d_world - geom_n * dot(d_world, geom_n);

    vec3 n_pert = n - surf_grad * (0.042 * strength);
    float npl2 = dot(n_pert, n_pert);
    if (npl2 > 1e-10) {
        n = n_pert * inversesqrt(npl2);
    }
    ao *= clamp(1.0 + h_val * (0.075 * strength), 0.92, 1.04);
    albedo *= clamp(1.0 + h_val * (0.055 * strength), 0.94, 1.06);
    rough = clamp(rough - h_val * (0.035 * strength), 0.04, 1.0);
}

// Per-pixel tangent-space normal map decode using Schüler's cotangent frame.
// `tex_n` is encoded in [0..1] tangent space (0.5, 0.5, 1.0 = flat surface).
vec3 perturb_normal_cotangent(vec3 N, vec3 pos, vec2 uv, vec3 tex_n, float n_scale) {
    vec3 dp1 = dFdx(pos);
    vec3 dp2 = dFdy(pos);
    vec2 duv1 = dFdx(uv);
    vec2 duv2 = dFdy(uv);
    float p_max2 = max(dot(dp1, dp1), dot(dp2, dp2));
    float uv_max2 = max(dot(duv1, duv1), dot(duv2, duv2));
    if (p_max2 <= 1e-28 || uv_max2 <= 1e-28) return N;
    float p_s = inversesqrt(p_max2);
    float uv_s = inversesqrt(uv_max2);
    dp1 *= p_s;
    dp2 *= p_s;
    duv1 *= uv_s;
    duv2 *= uv_s;
    vec3 dp2perp = cross(dp2, N);
    vec3 dp1perp = cross(N, dp1);
    vec3 T = dp2perp * duv1.x + dp1perp * duv2.x;
    vec3 B = dp2perp * duv1.y + dp1perp * duv2.y;
    float tb_max = max(dot(T, T), dot(B, B));
    if (tb_max <= 1e-10) return N;
    float invmax = inversesqrt(tb_max);
    vec3 map_n = tex_n * 2.0 - 1.0;
    // 2-channel BC5_RG_UNORM normal maps leave B == 0.0 -> reconstruct unit tangent Z.
    if (tex_n.z < 0.01) {
        map_n.z = sqrt(max(1.0 - dot(map_n.xy, map_n.xy), 0.0));
    }
    map_n.xy *= n_scale;
    vec3 pert_n = mat3(T * invmax, B * invmax, N) * map_n;
    float pnl2 = dot(pert_n, pert_n);
    return (pnl2 > 1e-10) ? (pert_n * inversesqrt(pnl2)) : N;
}

// Converts a scalar heightfield into an encoded [0..1] tangent-space normal using
// Mikkelsen (2010) "Bump Mapping Unparametrized Surfaces on the GPU" so the result
// composes cleanly into `perturb_normal_cotangent` (scale- and orientation-invariant).
vec3 height_to_tangent_normal(vec3 N, vec3 pos, vec2 uv, float height, float strength) {
    vec3 dpdx = dFdx(pos);
    vec3 dpdy = dFdy(pos);
    vec3 r1 = cross(dpdy, N);
    vec3 r2 = cross(N, dpdx);
    float det = dot(dpdx, r1);
    if (abs(det) <= 1e-20) return vec3(0.5, 0.5, 1.0);
    float dhdx = dFdx(height);
    float dhdy = dFdy(height);
    vec3 surf_grad = sign(det) * (dhdx * r1 + dhdy * r2);
    vec3 wn_raw = abs(det) * N - surf_grad * strength;
    float wnl2 = dot(wn_raw, wn_raw);
    vec3 world_n = (wnl2 > 1e-12) ? (wn_raw * inversesqrt(wnl2)) : N;
    mat3 tbn = cotangent_frame(N, pos, uv);
    float t_len = length(tbn[0]);
    float b_len = length(tbn[1]);
    if (t_len <= 1e-6 || b_len <= 1e-6) return vec3(0.5, 0.5, 1.0);
    vec3 ts_n = normalize(vec3(
        dot(world_n, tbn[0] / t_len),
        dot(world_n, tbn[1] / b_len),
        max(dot(world_n, N), 0.05)
    ));
    return ts_n * 0.5 + vec3(0.5);
}

// True tangent-space parallax offset (Unreal BumpOffset equivalent with grazing-angle limiting).
vec2 parallax_uv_tangent(vec2 uv, vec3 pos, vec3 N, vec3 V, float height, float height_ratio, float ref_plane) {
    mat3 tbn = cotangent_frame(N, pos, uv);
    float t_len = length(tbn[0]);
    float b_len = length(tbn[1]);
    if (t_len <= 1e-6 || b_len <= 1e-6) return uv;
    vec3 T = tbn[0] / t_len;
    vec3 B = tbn[1] / b_len;
    vec3 v_ts = vec3(dot(V, T), dot(V, B), abs(dot(V, N)));
    vec2 view_xy = v_ts.xy / (v_ts.z + 0.42);
    return uv + view_xy * ((height - ref_plane) * height_ratio);
}

struct PBR_Surface_Input {
    vec3  albedo_linear;       // Linear RGB albedo
    float alpha;               // Opacity [0..1]
    vec3  world_normal;        // Unit world-space normal (post normal-map)
    vec3  geom_normal;         // Unit geometric vertex normal (for micro-detail & SSR gate)
    vec3  world_pos;           // Fragment world-space position
    float metallic;            // [0..1]
    float roughness;           // [0.04..1]
    float ao;                  // [0..1]
    vec3  emissive_linear;     // Linear HDR emission radiance (already scaled by EMISSIVE_HDR_SCALE)
    bool  enable_micro_detail; // Apply Nyquist world micro-grain on rough close-up surfaces
};

// Canonical Haati PBR + GI + Shadows + Analytic Sky + SSR Albedo MRT evaluator.
// Debug modes (only non-zero inside Material Studio preview passes via `haati_debug_mode()`):
//   0 = Final PBR Lit | 1 = Albedo | 2 = World Normal | 3 = Roughness | 4 = Metallic |
//   5 = AO | 6 = Emissive HDR | 7 = UV Grid | 8 = Alpha
void eval_pbr_surface(PBR_Surface_Input s, vec2 debug_uv, out vec4 out_col, out vec4 out_alb) {
    vec3 albedo   = max(s.albedo_linear, vec3(0.0));
    float alpha   = clamp(s.alpha, 0.0, 1.0);
    float gn_l2 = dot(s.geom_normal, s.geom_normal);
    vec3 geom_n = (gn_l2 > 1e-10) ? (s.geom_normal * inversesqrt(gn_l2)) : vec3(0.0, 1.0, 0.0);
    float wn_l2 = dot(s.world_normal, s.world_normal);
    vec3 n      = (wn_l2 > 1e-10) ? (s.world_normal * inversesqrt(wn_l2)) : geom_n;
    float metallic = clamp(s.metallic, 0.0, 1.0);
    float rough    = clamp(s.roughness, 0.04, 1.0);
    float ao       = clamp(s.ao, 0.0, 1.0);
    vec3 emissive  = max(s.emissive_linear, vec3(0.0));

    // Compute screen-space geometric derivatives ONCE in strictly uniform control flow (zero helper-lane UB).
    vec3 dP_dx = dFdx(s.world_pos);
    vec3 dP_dy = dFdy(s.world_pos);
    vec3 dn_dx = dFdx(geom_n);
    vec3 dn_dy = dFdy(geom_n);
    float px_world = max(length(dP_dx), length(dP_dy));
    float world_fp = max(length(abs(dP_dx) + abs(dP_dy)), 1e-4);
    float world_curv = length(abs(dn_dx) + abs(dn_dy)) / world_fp;

    int dbg = haati_debug_mode();
    if (dbg > 0) {
        vec3 dc = albedo;
        if (dbg == 1)      dc = albedo;
        else if (dbg == 2) dc = srgb_to_linear(clamp(n * 0.5 + vec3(0.5), vec3(0.0), vec3(1.0)));
        else if (dbg == 3) dc = srgb_to_linear(vec3(rough));
        else if (dbg == 4) dc = srgb_to_linear(vec3(metallic));
        else if (dbg == 5) dc = srgb_to_linear(vec3(ao));
        else if (dbg == 6) dc = emissive;
        else if (dbg == 7) {
            vec2 g = floor(debug_uv * 8.0);
            float chk = mod(g.x + g.y, 2.0);
            dc = srgb_to_linear(mix(vec3(fract(debug_uv), 0.15), vec3(fract(debug_uv) * 0.55 + 0.45, 0.35), chk));
        } else if (dbg == 8) dc = srgb_to_linear(vec3(alpha));
        out_col = vec4(dc, 1.0);
        out_alb = vec4(clamp(linear_to_srgb(dc), vec3(0.0), vec3(1.0)), 1.0);
        return;
    }

    vec3 srgb_base = clamp(linear_to_srgb(albedo), vec3(0.0), vec3(1.0));
    float ambient = ambient_count.x;
    int count = int(ambient_count.y);
    bool probes_on = (probe_info.w > 0.5 && probe_info.x > 0.5);
    if (count <= 0 && ambient >= 0.999) {
        out_col = vec4(albedo + emissive, alpha);
        out_alb = vec4(srgb_base, 1.0);
        return;
    }
    if (count <= 0 && ambient <= 0.0001 && !probes_on) {
        out_col = vec4(emissive, alpha);
        out_alb = vec4(srgb_base, 1.0);
        return;
    }

    const float PI = 3.14159265359;
    vec3 to_cam = cam_pos.xyz - s.world_pos;
    float cam_dist = length(to_cam);
    vec3 v = cam_dist > 1e-6 ? (to_cam / cam_dist) : n;
    if (s.enable_micro_detail) {
        apply_world_micro_detail(s.world_pos, geom_n, cam_dist, px_world, albedo, n, ao, rough);
    }
    vec3 R_raw = reflect(-v, n);
    float R_len2 = dot(R_raw, R_raw);
    vec3 R = R_len2 > 1e-8 ? (R_raw * inversesqrt(R_len2)) : n;
    float nov = clamp(dot(n, v), 1e-4, 1.0);
    vec3 f0 = mix(vec3(0.04), albedo, metallic);
    vec3 diffuse_albedo = albedo * (1.0 - metallic);
    float a = rough * rough;
    float a2 = a * a;
    float k = ((rough + 1.0) * (rough + 1.0)) / 8.0;

    bool has_dir_sun = false;
    vec3 dir_sun_dir = vec3(0.42, 0.84, 0.34);
    vec3 dir_sun_col = vec3(0.0);
    for (int i = 0; i < count; ++i) {
        if (lights[i].pos_type.w < 0.5) {
            has_dir_sun = true;
            vec3 sd = -lights[i].dir_range.xyz;
            float sd2 = dot(sd, sd);
            dir_sun_dir = sd2 > 1e-8 ? (sd * inversesqrt(sd2)) : vec3(0.42, 0.84, 0.34);
            dir_sun_col = lights[i].color_outer.rgb;
            break;
        }
    }

    bool dir_shadow_used = false;
    float dfao = eval_world_dfao(s.world_pos, geom_n);
    float amb_enclosure = eval_ambient_enclosure(s.world_pos, geom_n);
    vec3 lo = diffuse_albedo * (ambient * amb_enclosure) * ao * dfao + emissive;
    float om_nov = 1.0 - nov;
    float om_nov2 = om_nov * om_nov;
    vec3 f_amb = f0 + (max(vec3(1.0 - rough), f0) - f0) * (om_nov2 * om_nov2 * om_nov);
    float matte_fade = 1.0 - smoothstep(0.60, 0.92, rough) * 0.55;
    float env_spec_energy = mix((1.0 - rough) * (1.0 - rough) * matte_fade, 1.0 - rough * 0.32, metallic);
    float spec_cov = 0.0;
    if (probes_on) {
        vec3 probe_spec = vec3(0.0);
        vec3 probe_diff = vec3(0.0);
        float cov = eval_reflection_probes_ex(s.world_pos, n, R, rough, probe_spec, probe_diff, spec_cov);
        if (cov > 1e-4) {
            lo += probe_diff * diffuse_albedo * (1.0 - f_amb) * ao * dfao;
            lo += probe_spec * f_amb * env_spec_energy * probe_info.y * ao;
        }
    }
    if (metallic > 0.01 && spec_cov < 0.999) {
        vec3 sky_spec = eval_analytic_sky_spec(s.world_pos, n, R, rough, dir_sun_dir, dir_sun_col, has_dir_sun, ambient);
        lo += sky_spec * f_amb * env_spec_energy * (1.0 - spec_cov) * metallic * ao * dfao;
    }
    for (int i = 0; i < count; ++i) {
        GpuLight gl = lights[i];
        vec3 l;         // unit vector from fragment toward light
        vec3 L_to_frag; // direction light travels toward fragment
        float dist = 0.0;
        if (gl.pos_type.w < 0.5) {
            L_to_frag = gl.dir_range.xyz;
            l = -L_to_frag;
        } else {
            vec3 d = gl.pos_type.xyz - s.world_pos;
            dist = length(d);
            l = d / max(dist, 1e-6);
            L_to_frag = -l;
        }
        float nol = max(dot(n, l), 0.0);
        float geom_horizon = smoothstep(-0.02, 0.08, dot(geom_n, l));
        float atten = light_attenuation(gl, L_to_frag, dist);
        if (nol <= 0.0 || geom_horizon <= 0.0 || atten <= 1e-4) continue;

        float shadow = 1.0;
        if (gl.pos_type.w >= 0.5 || !dir_shadow_used) {
            shadow = eval_light_shadow_deriv(i, gl, s.world_pos, geom_n, L_to_frag, nol, dP_dx, dP_dy);
            if (gl.pos_type.w < 0.5 && gl.params.y < -1.5) dir_shadow_used = true;
        }

        vec3 hv = v + l;
        float hv2 = dot(hv, hv);
        vec3 h = hv2 > 1e-8 ? (hv * inversesqrt(hv2)) : n;
        float noh = max(dot(n, h), 0.0);
        float denom = noh * noh * (a2 - 1.0) + 1.0;
        float D = a2 / (PI * denom * denom);
        float G = (nol / (nol * (1.0 - k) + k)) * (nov / (nov * (1.0 - k) + k));
        float om_hv = 1.0 - clamp(dot(h, v), 0.0, 1.0);
        float om_hv2 = om_hv * om_hv;
        vec3 F = f0 + (1.0 - f0) * (om_hv2 * om_hv2 * om_hv);
        vec3 spec = (D * G * F) / max(4.0 * nol * nov, 1e-4);
        vec3 diffuse_brdf = (vec3(1.0) - F) * (diffuse_albedo / PI);
        lo += (diffuse_brdf + spec) * gl.color_outer.rgb * (nol * geom_horizon * atten * shadow);
    }

    // Emit pure linear HDR radiance; single-pass ACES + linear_to_srgb + full-res SSR run in post-FX.
    // Smooth-shaded curved meshes suppress depth-triangle SSR so curved meshes stay 100% smooth on
    // their vertex-normal ReflectionProbe while flat CSG gets crisp SSR. Dividing `fwidth(geom_n)`
    // by `fwidth(world_pos)` computes world-space curvature (1/R), invariant to camera distance & FOV!
    float curved_mesh_gate = smoothstep(0.08, 0.35, world_curv);
    float r_pack = clamp(mix(rough, 0.96, curved_mesh_gate), 0.04, 0.96);
    float packed_mr = (metallic >= 0.50) ? (0.02 + r_pack * 0.46) : (0.50 + r_pack * 0.48);
    vec3 srgb_alb = clamp(linear_to_srgb(albedo), vec3(0.0), vec3(1.0));
    // Clamp strictly below fp16 max (65504) so grazing low-roughness GGX highlights cannot overflow to +Inf -> NaN.
    vec3 safe_lo = min(max(lo, vec3(0.0)), vec3(65000.0));
    if (any(isnan(safe_lo)) || any(isinf(safe_lo))) safe_lo = vec3(0.0);
    out_col = vec4(safe_lo, alpha);
    out_alb = vec4(srgb_alb, packed_mr);
}

#endif
