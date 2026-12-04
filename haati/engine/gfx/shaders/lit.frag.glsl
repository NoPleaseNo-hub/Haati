// Built-in "lit" shader: texture * color with a lambert term per light,
// plus 16-tile 4096x4096 shadow atlas sampling (tiles 0..2 Dir CSM, 3 Spot,
// 4..9 Point0 cubemap, 10..15 Point1 cubemap) with 9-tap PCF via lighting_common.glsl.
//
// SDL_GPU SPIR-V convention: fragment sampled textures live in set 2,
// fragment uniform buffers in set 3.
#version 450

layout(location = 0) in vec2 frag_uv;
layout(location = 1) in vec4 frag_color;
layout(location = 2) in vec3 frag_normal;
layout(location = 3) in vec3 frag_world_pos;

layout(set = 2, binding = 0) uniform sampler2D tex;
layout(set = 2, binding = 1) uniform sampler2D u_normal_map;
layout(set = 2, binding = 2) uniform sampler2D u_orm_map;
layout(set = 2, binding = 3) uniform sampler2D u_emissive_map;

#include "lighting_common.glsl"

layout(set = 3, binding = 1) uniform LitMaterialUBO {
    vec4 u_emission; // rgb = pre-linearized emission color * intensity, w = intensity
    vec4 u_pbr;      // x = metallic, y = roughness, z = normal_scale, w = ao_strength
    vec4 u_flags;    // x = has_normal_map, y = has_orm_map, z = has_emissive_map, w = alpha_cutoff
};

layout(location = 0) out vec4 out_color;
layout(location = 1) out vec4 out_albedo;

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
void apply_world_micro_detail(vec3 world_pos, vec3 geom_n, float cam_dist, inout vec3 albedo, inout vec3 n, inout float ao, inout float rough) {
    float dist_fade = 1.0 - smoothstep(4.5, 16.0, cam_dist);
    float rough_gate = smoothstep(0.18, 0.52, rough);
    float strength = dist_fade * rough_gate;
    if (strength <= 0.005) return;

    float px_world = max(length(dFdx(world_pos)), length(dFdy(world_pos)));
    float oct1_w = 1.0 - smoothstep(0.008, 0.024, px_world);
    if (oct1_w <= 0.005) return;
    float oct2_w = 1.0 - smoothstep(0.0025, 0.0085, px_world);

    vec3 blend = abs(geom_n);
    blend = pow(max(blend - vec3(0.15), vec3(0.001)), vec3(4.0));
    blend /= (blend.x + blend.y + blend.z);

    vec3 g_yz = micro_vnoise_grad(world_pos.yz * 26.0) * oct1_w;
    vec3 g_xz = micro_vnoise_grad(world_pos.xz * 26.0) * oct1_w;
    vec3 g_xy = micro_vnoise_grad(world_pos.xy * 26.0) * oct1_w;
    if (oct2_w > 0.005) {
        g_yz += micro_vnoise_grad(world_pos.yz * 78.0 + vec2(13.7, 7.1)) * (0.45 * oct2_w);
        g_xz += micro_vnoise_grad(world_pos.xz * 78.0 + vec2(5.3, 19.9)) * (0.45 * oct2_w);
        g_xy += micro_vnoise_grad(world_pos.xy * 78.0 + vec2(23.1, 3.7)) * (0.45 * oct2_w);
    }

    float norm_w = 1.0 / (oct1_w + 0.45 * oct2_w);
    float h_val = (g_yz.x * blend.x + g_xz.x * blend.y + g_xy.x * blend.z) * norm_w - 0.5;
    vec3 d_world = vec3(
        g_xz.y * blend.y + g_xy.y * blend.z,
        g_yz.y * blend.x + g_xy.z * blend.z,
        g_yz.z * blend.x + g_xz.z * blend.y
    ) * norm_w;
    vec3 surf_grad = d_world - geom_n * dot(d_world, geom_n);

    n = normalize(n - surf_grad * (0.042 * strength));
    ao *= clamp(1.0 + h_val * (0.075 * strength), 0.92, 1.04);
    albedo *= clamp(1.0 + h_val * (0.055 * strength), 0.94, 1.06);
    rough = clamp(rough - h_val * (0.035 * strength), 0.04, 1.0);
}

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
    map_n.xy *= n_scale;
    return normalize(mat3(T * invmax, B * invmax, N) * map_n);
}

void main() {
    if (ddgi_scroll_count[0].w > 0.5 && !gl_FrontFacing) {
        out_color = vec4(-10.0, 0.0, 0.0, 1.0);
        out_albedo = vec4(0.0, 0.0, 0.0, 1.0);
        return;
    }
    vec4 base = sample_tex_crisp(tex, frag_uv) * frag_color;
    if (u_flags.w > 0.001 && base.a < u_flags.w) {
        discard;
    }
    vec3 albedo = srgb_to_linear(base.rgb);

    const float EMISSIVE_HDR_SCALE = 2.0;
    vec3 emissive = max(u_emission.rgb, vec3(0.0)) * EMISSIVE_HDR_SCALE;
    if (u_flags.z > 0.5) {
        vec3 em_tex = srgb_to_linear(sample_tex_crisp(u_emissive_map, frag_uv).rgb);
        emissive = ((u_emission.w > 0.0001) ? (emissive * em_tex) : (em_tex * EMISSIVE_HDR_SCALE));
    }

    float ambient = ambient_count.x;
    int count = int(ambient_count.y);
    bool probes_on = (probe_info.w > 0.5 && probe_info.x > 0.5) || (ddgi_info.x > 0.5);
    if (count <= 0 && ambient >= 0.999) {
        out_color = vec4(albedo + emissive, base.a);
        out_albedo = vec4(clamp(base.rgb, vec3(0.0), vec3(1.0)), 1.0);
        return;
    }
    if (count <= 0 && ambient <= 0.0001 && !probes_on) {
        out_color = vec4(emissive, base.a);
        out_albedo = vec4(clamp(base.rgb, vec3(0.0), vec3(1.0)), 1.0);
        return;
    }

    const float PI = 3.14159265359;
    vec3 geom_n = normalize(frag_normal);
    vec3 n = geom_n;
    if (u_flags.x > 0.5) {
        vec3 n_tex = sample_tex_crisp(u_normal_map, frag_uv).xyz;
        n = perturb_normal_cotangent(n, frag_world_pos, frag_uv, n_tex, max(u_pbr.z, 0.0));
    }

    float metallic = clamp(u_pbr.x, 0.0, 1.0);
    float rough = clamp(u_pbr.y, 0.04, 1.0);
    float ao = 1.0;
    if (u_flags.y > 0.5) {
        vec3 orm = sample_tex_crisp(u_orm_map, frag_uv).rgb;
        ao = mix(1.0, orm.r, clamp(u_pbr.w, 0.0, 1.0));
        rough = clamp(rough * orm.g, 0.04, 1.0);
        metallic = clamp(max(metallic, orm.b), 0.0, 1.0);
    }

    vec3 to_cam = cam_pos.xyz - frag_world_pos;
    float cam_dist = length(to_cam);
    vec3 v = to_cam / max(cam_dist, 1e-6);
    if (ddgi_scroll_count[0].w <= 0.5) {
        apply_world_micro_detail(frag_world_pos, geom_n, cam_dist, albedo, n, ao, rough);
    }
    vec3 R = reflect(-v, n);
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
            dir_sun_dir = normalize(-lights[i].dir_range.xyz);
            dir_sun_col = lights[i].color_outer.rgb;
            break;
        }
    }

    bool dir_shadow_used = false;
    float dfao = (ddgi_scroll_count[0].w <= 0.5) ? eval_world_dfao(frag_world_pos, n) : 1.0;
    float amb_enclosure = eval_ambient_enclosure(frag_world_pos, n);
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
        float cov = eval_reflection_probes_ex(frag_world_pos, n, R, rough, probe_spec, probe_diff, spec_cov);
        if (cov > 1e-4) {
            lo += probe_diff * diffuse_albedo * (1.0 - f_amb) * ao * dfao;
            lo += probe_spec * f_amb * env_spec_energy * probe_info.y * ao;
        }
    }
    if (metallic > 0.01 && spec_cov < 0.999) {
        vec3 sky_spec = eval_analytic_sky_spec(frag_world_pos, n, R, rough, dir_sun_dir, dir_sun_col, has_dir_sun, ambient);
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
            vec3 d = gl.pos_type.xyz - frag_world_pos;
            dist = length(d);
            l = d / max(dist, 1e-6);
            L_to_frag = -l;
        }
        float nol = max(dot(n, l), 0.0);
        float atten = light_attenuation(gl, L_to_frag, dist);
        if (nol <= 0.0 || atten <= 1e-4) continue;

        float shadow = 1.0;
        if (gl.pos_type.w >= 0.5 || !dir_shadow_used) {
            shadow = eval_light_shadow(i, gl, frag_world_pos, n, L_to_frag, nol);
            if (gl.pos_type.w < 0.5 && gl.params.y < -1.5) dir_shadow_used = true;
        }

        vec3 h = normalize(v + l);
        float noh = max(dot(n, h), 0.0);
        float denom = noh * noh * (a2 - 1.0) + 1.0;
        float D = a2 / (PI * denom * denom);
        float G = (nol / (nol * (1.0 - k) + k)) * (nov / (nov * (1.0 - k) + k));
        float om_hv = 1.0 - clamp(dot(h, v), 0.0, 1.0);
        float om_hv2 = om_hv * om_hv;
        vec3 F = f0 + (1.0 - f0) * (om_hv2 * om_hv2 * om_hv);
        vec3 spec = (D * G * F) / max(4.0 * nol * nov, 1e-4);
        vec3 diffuse_brdf = (vec3(1.0) - F) * diffuse_albedo;
        lo += (diffuse_brdf + spec) * gl.color_outer.rgb * (nol * atten * shadow);
    }

    // Emit pure linear HDR radiance; single-pass ACES + linear_to_srgb + full-res SSR run in post-FX.
    // Smooth-shaded curved meshes (`fwidth(geom_n) > 0`, e.g. spheres) suppress depth-triangle SSR so
    // curved meshes stay 100% smooth on their vertex-normal ReflectionProbe while flat CSG gets crisp SSR!
    float curved_mesh_gate = smoothstep(0.0008, 0.0040, length(fwidth(geom_n)));
    float r_pack = clamp(mix(rough, 0.96, curved_mesh_gate), 0.04, 0.96);
    float packed_mr = (metallic >= 0.50) ? (0.02 + r_pack * 0.46) : (0.50 + r_pack * 0.48);
    vec3 srgb_alb = clamp(pow(max(albedo, vec3(0.0)), vec3(1.0 / 2.2)), vec3(0.0), vec3(1.0));
    out_color = vec4(max(lo, vec3(0.0)), base.a);
    out_albedo = vec4(srgb_alb, packed_mr);
}
