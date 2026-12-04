// Interactive Hexagonal SDF Testing Ball shader:
//   - PBR surface shading + hexagonal Goldberg Voronoi grid highlight
//   - Live Reflection Probe + Studio reflection sampling with optional "Emit Reflection as Emissive"
//   - Optional HDR Emissive glow amplified by slime contact squish pressure
//   - Optional See-Through Refractive Lens + 3D World SDF Rainbow isoline visualization
#version 450

layout(location = 0) in vec2 frag_uv;
layout(location = 1) in vec4 frag_color;
layout(location = 2) in vec3 frag_normal;
layout(location = 3) in vec3 frag_world_pos;

layout(set = 2, binding = 0) uniform sampler2D tex;

#include "lighting_common.glsl"

layout(set = 3, binding = 1) uniform SlimeLensUBO {
    vec4 u_base_color;  // rgb = linear base albedo, a = lens_opacity
    vec4 u_emissive;    // rgb = linear HDR emission * intensity, a = emissive_enabled (>0.5)
    vec4 u_refl_params; // x = reflections_enabled, y = reflection_strength, z = emit_refl_as_emissive, w = refl_emissive_boost
    vec4 u_lens_params; // x = see_through_lens, y = sdf_rainbow_enabled, z = sdf_rainbow_scale, w = sdf_rainbow_intensity
    vec4 u_surf_params; // x = roughness, y = max_contact_pressure, z = ball_radius, w = show_hex_grid (>0.5)
    vec4 u_ball_center; // xyz = world center, w = unused
};

layout(location = 0) out vec4 out_color;
layout(location = 1) out vec4 out_albedo;

vec3 sdf_rainbow_palette(float d, float scale) {
    float phase = d * scale;
    vec3 pal = 0.5 + 0.5 * cos(6.2831853 * (phase + vec3(0.0, 0.33, 0.67)));
    float rings = pow(abs(sin(phase * 3.14159265)), 6.0);
    vec3 contact_hot = mix(vec3(1.0, 0.12, 0.04), vec3(1.0, 0.85, 0.15), clamp(d / 0.12, 0.0, 1.0));
    float contact_w = 1.0 - smoothstep(0.0, 0.16, d);
    vec3 band = pal * (0.35 + 0.85 * rings);
    return mix(band, contact_hot * 1.45, contact_w);
}

vec3 eval_studio_reflection(vec3 R, float rough) {
    float up = clamp(R.y * 0.5 + 0.5, 0.0, 1.0);
    vec3 ground_c = vec3(0.06, 0.08, 0.11);
    vec3 horizon_c = vec3(0.32, 0.42, 0.55);
    vec3 zenith_c = vec3(0.65, 0.82, 1.05);
    vec3 sky = mix(ground_c, mix(horizon_c, zenith_c, smoothstep(0.45, 0.98, up)), smoothstep(0.35, 0.65, up));
    // Crisp softbox highlights so metallic/glass slime facets read cleanly even without nearby probes.
    float lobe_power = mix(48.0, 6.0, rough);
    float s1 = pow(max(dot(R, normalize(vec3(0.45, 0.82, 0.35))), 0.0), lobe_power);
    float s2 = pow(max(dot(R, normalize(vec3(-0.75, 0.35, -0.55))), 0.0), lobe_power * 0.6);
    return sky * 0.45 + vec3(1.35, 1.30, 1.20) * s1 + vec3(0.35, 0.65, 1.0) * s2 * 0.65;
}

void main() {
    vec4 dummy_tex = texture(tex, frag_uv);
    float unused_tint = dummy_tex.a * 0.0;
    const float PI = 3.14159265359;

    vec3 n = normalize(frag_normal);
    if (!gl_FrontFacing) n = -n;
    vec3 v = normalize(cam_pos.xyz - frag_world_pos);
    float nov = max(dot(n, v), 1e-4);
    float fresnel_edge = pow(clamp(1.0 - nov, 0.0, 1.0), 3.0);

    vec3 albedo = max(u_base_color.rgb, vec3(0.0));
    float rough = clamp(u_surf_params.x, 0.04, 1.0);
    float metallic = (u_refl_params.x > 0.5) ? 0.35 : 0.05;
    vec3 f0 = mix(vec3(0.04), albedo, metallic);
    vec3 diffuse_albedo = albedo * (1.0 - metallic);
    float a = rough * rough;
    float a2 = a * a;
    float k = ((rough + 1.0) * (rough + 1.0)) / 8.0;

    float contact = clamp(frag_color.r, 0.0, 1.0);
    int count = int(ambient_count.y);
    float ambient = ambient_count.x;

    vec3 lo = diffuse_albedo * ambient + vec3(unused_tint);
    vec3 F_view = f0 + (max(vec3(1.0 - rough), f0) - f0) * pow(1.0 - nov, 5.0);

    // Direct scene lights
    bool dir_shadow_used = false;
    for (int i = 0; i < count; ++i) {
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
        vec3 F = f0 + (1.0 - f0) * pow(1.0 - max(dot(h, v), 0.0), 5.0);
        vec3 spec = (D * G * F) / max(4.0 * nol * nov, 1e-4);
        vec3 diffuse_brdf = (vec3(1.0) - F) * diffuse_albedo;
        lo += (diffuse_brdf + spec) * gl.color_outer.rgb * (nol * atten * shadow);
    }

    // Dual Voronoi Hexagon / Pentagon geodesic lattice from triangle barycentric coordinates
    float b_x = clamp(frag_uv.x, 0.0, 1.0);
    float b_y = clamp(frag_uv.y, 0.0, 1.0);
    float b_z = max(1.0 - b_x - b_y, 0.0);
    float b_max = max(b_x, max(b_y, b_z));
    float b_min = min(b_x, min(b_y, b_z));
    float b_mid = 1.0 - b_max - b_min;
    float hex_edge = (u_surf_params.w > 0.5) ? (1.0 - smoothstep(0.012, 0.055, b_max - b_mid)) : 0.0;

    // Live Reflections + "Emit Reflection as Emissive Layer"
    vec3 R = reflect(-v, n);
    vec3 probe_spec = vec3(0.0);
    vec3 probe_diff = vec3(0.0);
    float cov = 0.0;
    if (u_refl_params.x > 0.5) {
        cov = eval_reflection_probes(frag_world_pos, n, R, rough, probe_spec, probe_diff);
        vec3 studio = eval_studio_reflection(R, rough);
        vec3 refl_env = (cov > 1e-4) ? mix(studio, probe_spec, clamp(cov, 0.0, 1.0)) : studio;
        refl_env *= max(u_refl_params.y, 0.0);

        float gloss_w = (1.0 - rough * 0.65);
        lo += refl_env * F_view * gloss_w;

        // Emit reflection directly as an HDR emissive layer (drives bloom & illuminates nearby surfaces!)
        if (u_refl_params.z > 0.5) {
            float em_boost = max(u_refl_params.w, 0.0);
            lo += refl_env * (0.35 + 0.65 * fresnel_edge) * em_boost;
        }
    }

    // See-Through Lens + 3D World SDF Rainbow Isoline Field
    float rainbow_energy = 0.0;
    if (u_lens_params.y > 0.5) {
        float rb_scale = max(u_lens_params.z, 0.2);
        float rb_int = max(u_lens_params.w, 0.0);
        float d_surf = sample_world_sdf(frag_world_pos);
        vec3 surf_rb = sdf_rainbow_palette(d_surf, rb_scale);

        vec3 lens_rb = surf_rb * (0.35 + 0.65 * fresnel_edge + contact * 0.90);
        if (u_lens_params.x > 0.5 && sdf_info.x > 0.5) {
            vec3 refr_dir = refract(-v, n, 0.78);
            if (dot(refr_dir, refr_dir) < 1e-4) refr_dir = -v;
            float span = clamp(u_surf_params.z * 2.8, 0.8, 4.5);
            vec3 acc_rb = vec3(0.0);
            float w_rb = 0.0;
            for (int s = 1; s <= 10; ++s) {
                float t = (float(s) / 10.0) * span;
                vec3 sp = frag_world_pos + refr_dir * t;
                float sd = sample_world_sdf(sp);
                float near_iso = exp(-abs(sd) * 1.45);
                float wt = (0.35 + 0.95 * near_iso) * (1.0 - float(s - 1) * 0.06);
                acc_rb += sdf_rainbow_palette(sd, rb_scale) * wt;
                w_rb += wt;
            }
            vec3 ray_rb = acc_rb / max(w_rb, 1e-4);
            lens_rb = mix(lens_rb, ray_rb, 0.65);
        }

        vec3 rb_final = lens_rb * rb_int * (0.65 + hex_edge * 0.95);
        lo += rb_final;
        rainbow_energy = dot(rb_final, vec3(0.2126, 0.7152, 0.0722));
    }

    // Hex wireframe edge tint & Direct Emissive layer (amplified at slime contact pressure zones!)
    vec3 hex_tint = (u_emissive.a > 0.5) ? max(u_emissive.rgb, vec3(0.2, 0.9, 1.0)) : mix(albedo * 1.6, vec3(0.3, 0.95, 1.0), 0.65);
    lo += hex_tint * hex_edge * (0.35 + contact * 0.95);

    if (u_emissive.a > 0.5) {
        lo += max(u_emissive.rgb, vec3(0.0)) * (0.45 + 0.75 * fresnel_edge + contact * 1.15);
    }

    float out_alpha = 1.0;
    if (u_lens_params.x > 0.5) {
        float refl_luma = (u_refl_params.x > 0.5) ? dot(probe_spec, vec3(0.2126, 0.7152, 0.0722)) * 0.15 : 0.0;
        out_alpha = clamp(u_base_color.a + fresnel_edge * 0.52 + hex_edge * 0.35 + min(rainbow_energy * 0.25, 0.45) + min(refl_luma, 0.25), 0.14, 0.96);
    }

    out_color = vec4(max(lo, vec3(0.0)), out_alpha);
    out_albedo = vec4(pow(clamp(u_base_color.rgb, vec3(0.0), vec3(1.0)), vec3(1.0 / 2.2)), out_alpha);
}
