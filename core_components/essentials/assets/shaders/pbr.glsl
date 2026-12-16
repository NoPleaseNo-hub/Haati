// PBR EXAMPLE — glTF-style metallic-roughness shading (Cook-Torrance GGX)
// under the scene's directional Light. This is the multi-texture showcase:
// bindings 1..4 become named texture rows on the Material, assign a glTF
// model's maps to them (Damaged Helmet works out of the box).
//
// How to use:
//   1. Create a Material, set `custom_shader` to this file.
//   2. `texture` = the model's albedo/baseColor map.
//   3. Assign the auto-filled texture rows:
//        metal_rough_tex  glTF metallicRoughness (g=roughness, b=metallic)
//        normal_tex       tangent-space normal map
//        ao_tex           ambient occlusion (r channel)
//        emissive_tex     emissive map
//        env_tex          EQUIRECT environment for reflections (IBL) — try
//                         assets/textures/studio_env.png; set env_tex_amount
//                         to 1 after assigning
//   4. Tweak the auto-filled properties:
//        emissive_color   rgb tint for the emissive map, w = strength (0 = off)
//        metallic         factor over the map (0 falls back to 1)
//        roughness        factor over the map (0 falls back to 1)
//        normal_strength  0 = normal map OFF (leave 0 unless normal_tex is
//                         assigned — the white fallback texture is not a
//                         valid normal map), 1 = full
//        env_strength     reflection amount (0 falls back to 1; metals are
//                         mostly THIS — without it chrome renders flat grey;
//                         >1 brightens, the env texture is LDR)
//        env_tex_amount   0 = built-in gradient environment, 1 = env_tex
//                         (leave 0 unless env_tex is assigned — the white
//                         fallback texture is not a valid environment)
//
// Unassigned texture rows bind WHITE: metal_rough/ao neutral, emissive
// gated by emissive_color.w, normals gated by normal_strength.
//
// Tangents: the mesh has none, so the tangent frame is derived per-pixel
// from position/uv derivatives (Schüler's cotangent frame) — good enough
// until imported tangents land. Albedo/emissive are treated as sRGB and the
// result is re-encoded (the rest of the engine is gamma-naive; doing it
// in-shader keeps PBR plausible without a linear pipeline).
#version 450

layout(location = 0) in vec2 frag_uv;
layout(location = 1) in vec4 frag_color;
layout(location = 2) in vec3 frag_normal;
layout(location = 3) in vec3 frag_world_pos;

layout(set = 2, binding = 0) uniform sampler2D tex;             // albedo
layout(set = 2, binding = 1) uniform sampler2D metal_rough_tex; // g=rough, b=metal
layout(set = 2, binding = 2) uniform sampler2D normal_tex;
layout(set = 2, binding = 3) uniform sampler2D ao_tex;
layout(set = 2, binding = 4) uniform sampler2D emissive_tex;
layout(set = 2, binding = 5) uniform sampler2D env_tex; // equirect environment

#include "lighting_common.glsl"

layout(set = 3, binding = 1) uniform MaterialUBO {
    vec4  emissive_color;   // rgb tint, w strength (0 = emissive off)
    float metallic;         // factor over the map; 0 falls back to 1
    float roughness;        // factor over the map; 0 falls back to 1
    float normal_strength;  // 0 = normal map off
    float env_strength;     // env reflection amount; 0 falls back to 1
    float env_tex_amount;   // 0 = gradient env, 1 = env_tex (equirect)
};

layout(location = 0) out vec4 out_color;

const float PI = 3.14159265359;

void main() {
    vec4 base_px = texture(tex, frag_uv) * frag_color;
    vec3 albedo = srgb_to_linear(base_px.rgb);

    float metal_f = metallic  <= 0.0 ? 1.0 : metallic;
    float rough_f = roughness <= 0.0 ? 1.0 : roughness;
    vec4 mr = texture(metal_rough_tex, frag_uv);
    float rough = clamp(mr.g * rough_f, 0.04, 1.0); // floor keeps GGX finite
    float metal = clamp(mr.b * metal_f, 0.0, 1.0);

    float fn_len2 = dot(frag_normal, frag_normal);
    vec3 n = fn_len2 > 1e-8 ? frag_normal * inversesqrt(fn_len2) : vec3(0.0, 1.0, 0.0);
    if (normal_strength > 0.0) {
        vec3 nm = texture(normal_tex, frag_uv).xyz * 2.0 - 1.0;
        nm.xy *= normal_strength;
        vec3 pn = cotangent_frame(n, frag_world_pos, frag_uv) * nm;
        float pn_len2 = dot(pn, pn);
        if (pn_len2 > 1e-8) n = pn * inversesqrt(pn_len2);
    }

    vec3 v_raw = cam_pos.xyz - frag_world_pos;
    float v_len2 = dot(v_raw, v_raw);
    vec3 v = v_len2 > 1e-8 ? v_raw * inversesqrt(v_len2) : vec3(0.0, 0.0, 1.0);
    float nov = max(dot(n, v), 1e-4);
    vec3 f0 = mix(vec3(0.04), albedo, metal);

    // One Cook-Torrance evaluation per light: GGX distribution, Smith-Schlick
    // geometry, Schlick fresnel, shared attenuation and 16-tile shadow atlas.
    vec3 lo = vec3(0.0);
    int light_n = int(ambient_count.y);
    bool dir_shadow_used = false;
    for (int i = 0; i < light_n; ++i) {
        GpuLight gl = lights[i];
        vec3 l;
        vec3 L_to_frag;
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
        float atten = light_attenuation(gl, L_to_frag, dist);
        float nol = max(dot(n, l), 0.0);
        if (atten <= 1e-4 || nol <= 0.0) continue;

        vec3 h_raw = v + l;
        float h_len2 = dot(h_raw, h_raw);
        vec3 h = h_len2 > 1e-8 ? h_raw * inversesqrt(h_len2) : n;
        float noh = clamp(dot(n, h), 0.0, 1.0);

        float a = rough * rough;
        float a2 = a * a;
        float denom = noh * noh * (a2 - 1.0) + 1.0;
        float D = a2 / max(PI * denom * denom, 1e-7);
        float k = (rough + 1.0) * (rough + 1.0) / 8.0;
        float G = (nol / (nol * (1.0 - k) + k)) * (nov / (nov * (1.0 - k) + k));
        float om_hv = 1.0 - clamp(dot(h, v), 0.0, 1.0);
        float om_hv2 = om_hv * om_hv;
        vec3 F = f0 + (1.0 - f0) * (om_hv2 * om_hv2 * om_hv);

        vec3 spec = (D * G * F) / max(4.0 * nol * nov, 1e-4);
        // Diffuse keeps parity with the lit shader (no 1/π); the specular lobe
        // stays physical — an extra ×π there blows out highlights.
        vec3 diffuse = (1.0 - F) * (1.0 - metal) * albedo;
        float shadow = 1.0;
        if (gl.pos_type.w >= 0.5 || !dir_shadow_used) {
            shadow = eval_light_shadow(i, gl, frag_world_pos, n, L_to_frag, nol);
            if (gl.pos_type.w < 0.5 && gl.params.y < -1.5) dir_shadow_used = true;
        }
        lo += (diffuse + spec) * gl.color_outer.rgb * (nol * atten * shadow);
    }

    float ao = texture(ao_tex, frag_uv).r;

    // Environment reflections: dynamic time-sliced cubemap probes where covered,
    // falling back to the sky/ground gradient, and blended toward custom equirect
    // env_tex when env_tex_amount is raised.
    float env_f = env_strength <= 0.0 ? 1.0 : env_strength;
    vec3 r = reflect(-v, n);
    vec3 sky = vec3(0.62, 0.68, 0.78);
    vec3 ground = vec3(0.22, 0.20, 0.18);
    vec3 env = mix(ground, sky, clamp(r.y * 0.5 + 0.5, 0.0, 1.0));
    vec3 probe_spec = vec3(0.0);
    vec3 probe_diff = vec3(0.0);
    float probe_cov = eval_reflection_probes(frag_world_pos, n, r, rough, probe_spec, probe_diff);
    if (probe_cov > 1e-4) {
        env = mix(env, probe_spec * max(probe_info.y, 0.0), clamp(probe_cov, 0.0, 1.0));
    }
    float tex_amt = clamp(env_tex_amount, 0.0, 1.0);
    if (tex_amt > 0.0) {
        vec2 euv = vec2(atan(r.z, r.x) / (2.0 * PI) + 0.5,
                        acos(clamp(r.y, -1.0, 1.0)) / PI);
        vec3 env_px = srgb_to_linear(texture(env_tex, euv).rgb);
        env = mix(env, env_px, tex_amt * (1.0 - rough * 0.85));
    }
    float om_nv = 1.0 - clamp(nov, 0.0, 1.0);
    float om_nv2 = om_nv * om_nv;
    vec3 f_amb = f0 + (max(vec3(1.0 - rough), f0) - f0) * (om_nv2 * om_nv2 * om_nv);
    vec3 env_spec = env * f_amb * (1.0 - rough * rough) * ao * env_f;
    if (light_n == 0 && ambient_count.x <= 0.001 && probe_cov <= 1e-4) {
        env_spec = vec3(0.0);
    }

    // Diffuse ambient + rayless probe bounce irradiance cedes energy to reflection.
    vec3 diffuse_indirect = albedo * (1.0 - metal) * (1.0 - f_amb) * ao;
    vec3 ambient = diffuse_indirect * ambient_count.x;
    if (probe_cov > 1e-4) {
        ambient += diffuse_indirect * probe_diff;
    }

    vec3 emissive = srgb_to_linear(texture(emissive_tex, frag_uv).rgb)
                  * emissive_color.rgb * emissive_color.w;

    // Emit finite linear HDR radiance clamped safely below fp16 max (65504.0).
    vec3 rgb = min(max(lo + ambient + env_spec + emissive, vec3(0.0)), vec3(65000.0));
    out_color = vec4(rgb, base_px.a);
}
