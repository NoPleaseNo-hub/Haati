// SSFR Pass 4: Reconstructs smooth continuous liquid normals from bilaterally-filtered depth,
// evaluates depth-guarded screen-space refraction + Beer-Lambert optical absorption +
// glossy subsurface/gel body lighting + Schlick Fresnel environment reflection + GGX specular,
// outputting premultiplied HDR `vec4(fluid_hdr, coverage)` for composite_tonemap.
#version 450

layout(location = 0) in vec2 frag_uv;

layout(set = 2, binding = 0) uniform sampler2D u_fluid_depth;
layout(set = 2, binding = 1) uniform sampler2D u_fluid_thick;
layout(set = 2, binding = 2) uniform sampler2D u_hdr;
layout(set = 2, binding = 3) uniform sampler2D u_scene_depth;
layout(set = 2, binding = 4) uniform sampler2D u_probe_atlas;

layout(std140, set = 3, binding = 0) uniform FluidShadeUBO {
    mat4 u_inv_proj;
    mat4 u_inv_view;
    vec4 inv_res_params; // xy = 1/w, 1/h, z = refract_strength, w = probe_slot (<0 none)
    vec4 sun_dir_amb;    // xyz = light dir TO sun, w = ambient
    vec4 sun_col_gel;    // rgb = linear sun color * intensity, w = gel_opacity_scale
    vec4 sky_top;        // rgb = linear sky top, w = void_mode (>0.5 dark)
    vec4 sky_horizon;    // rgb = linear sky horizon, w = probe_spec_intensity
};

layout(location = 0) out vec4 out_fluid;

vec3 reconstruct_view_pos(vec2 uv, float linear_z) {
    vec2 ndc = vec2(uv.x * 2.0 - 1.0, (1.0 - uv.y) * 2.0 - 1.0);
    vec4 p = u_inv_proj * vec4(ndc, 0.5, 1.0);
    vec3 ray = p.xyz / max(p.w, 1e-6);
    float scale = linear_z / max(-ray.z, 1e-4);
    return ray * scale;
}

float linearize_scene_z(vec2 uv, float d01) {
    vec2 ndc = vec2(uv.x * 2.0 - 1.0, (1.0 - uv.y) * 2.0 - 1.0);
    vec4 p = u_inv_proj * vec4(ndc, d01, 1.0);
    return max(-(p.z / max(p.w, 1e-6)), 0.001);
}

vec2 sample_probe_atlas_uv(vec3 dir, int slot) {
    float ax = abs(dir.x);
    float ay = abs(dir.y);
    float az = abs(dir.z);
    int face = 0;
    vec2 fuv = vec2(0.5);
    // Exact match to `probe_atlas_uv` in `lighting_common.glsl` & `probe_dir_to_face_uv` in `reflection_probes.odin`.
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
    const float pad = 0.5 / 64.0;
    vec2 local_uv = clamp(fuv, vec2(pad), vec2(1.0 - pad));
    // Mip 0 in 2048x2048 atlas: 4 slots/row x 6 faces x 64px
    int col = (slot % 4) * 6 + face;
    int row = slot / 4;
    vec2 px = vec2(float(col * 64) + local_uv.x * 64.0, float(row * 64) + local_uv.y * 64.0);
    return px / 2048.0;
}

vec3 eval_env_reflection(vec3 R_ws) {
    vec3 sky_up  = sky_top.w > 0.5 ? vec3(0.04, 0.05, 0.07) : max(sky_top.rgb, vec3(0.02));
    vec3 sky_hor = sky_top.w > 0.5 ? vec3(0.08, 0.09, 0.12) : max(sky_horizon.rgb, vec3(0.02));
    vec3 gnd_col = sky_hor * 0.25;
    vec3 env_sky = R_ws.y >= 0.0
        ? mix(sky_hor, sky_up, pow(clamp(R_ws.y, 0.0, 1.0), 0.55))
        : mix(sky_hor, gnd_col, clamp(-R_ws.y * 1.4, 0.0, 1.0));

    int p_slot = inv_res_params.w >= -0.5 ? int(floor(inv_res_params.w + 0.5)) : -1;
    if (p_slot >= 0 && p_slot < 64 && sky_horizon.w > 0.01) {
        vec2 puv = sample_probe_atlas_uv(R_ws, p_slot);
        vec3 p_col = texture(u_probe_atlas, puv).rgb;
        if (!any(isnan(p_col)) && !any(isinf(p_col))) {
            p_col = clamp(p_col, vec3(0.0), vec3(12.0));
            return mix(env_sky, p_col * sky_horizon.w, 0.80);
        }
    }
    return env_sky;
}

void main() {
    float d0 = texture(u_fluid_depth, frag_uv).r;
    if (d0 <= 1e-4) {
        out_fluid = vec4(0.0);
        return;
    }

    vec4 th_raw = texture(u_fluid_thick, frag_uv);
    float thick = max(th_raw.a, 0.0);
    if (thick <= 0.004) {
        out_fluid = vec4(0.0);
        return;
    }
    vec3 tint = clamp(th_raw.rgb / max(thick, 1e-4), vec3(0.02), vec3(6.0));

    // Reconstruct smooth view-space surface normal via smaller-delta finite differences
    // (selects the neighbor closer in depth to d0 so liquid silhouettes have zero dark halo rings!)
    vec2 px = inv_res_params.xy;
    vec3 P0 = reconstruct_view_pos(frag_uv, d0);

    float dR = texture(u_fluid_depth, clamp(frag_uv + vec2(px.x, 0.0), vec2(0.0), vec2(1.0))).r;
    float dL = texture(u_fluid_depth, clamp(frag_uv - vec2(px.x, 0.0), vec2(0.0), vec2(1.0))).r;
    float dD = texture(u_fluid_depth, clamp(frag_uv + vec2(0.0, px.y), vec2(0.0), vec2(1.0))).r;
    float dU = texture(u_fluid_depth, clamp(frag_uv - vec2(0.0, px.y), vec2(0.0), vec2(1.0))).r;

    vec3 ddx = vec3(1.0, 0.0, 0.0);
    bool hasR = dR > 1e-4;
    bool hasL = dL > 1e-4;
    if (hasR && hasL) {
        vec3 dxR = reconstruct_view_pos(frag_uv + vec2(px.x, 0.0), dR) - P0;
        vec3 dxL = P0 - reconstruct_view_pos(frag_uv - vec2(px.x, 0.0), dL);
        ddx = (abs(dR - d0) < abs(dL - d0)) ? dxR : dxL;
    } else if (hasR) {
        ddx = reconstruct_view_pos(frag_uv + vec2(px.x, 0.0), dR) - P0;
    } else if (hasL) {
        ddx = P0 - reconstruct_view_pos(frag_uv - vec2(px.x, 0.0), dL);
    }

    vec3 ddy = vec3(0.0, -1.0, 0.0);
    bool hasD = dD > 1e-4;
    bool hasU = dU > 1e-4;
    if (hasD && hasU) {
        vec3 dyD = reconstruct_view_pos(frag_uv + vec2(0.0, px.y), dD) - P0;
        vec3 dyU = P0 - reconstruct_view_pos(frag_uv - vec2(0.0, px.y), dU);
        ddy = (abs(dD - d0) < abs(dU - d0)) ? dyD : dyU;
    } else if (hasD) {
        ddy = reconstruct_view_pos(frag_uv + vec2(0.0, px.y), dD) - P0;
    } else if (hasU) {
        ddy = P0 - reconstruct_view_pos(frag_uv - vec2(0.0, px.y), dU);
    }

    // In Vulkan UV space, +v goes DOWN (-Y in view space), so cross(ddx, -ddy) faces +Z (toward camera)
    vec3 n_raw = cross(ddx, -ddy);
    float n_len2 = dot(n_raw, n_raw);
    vec3 N_vs = (n_len2 > 1e-10) ? (n_raw * inversesqrt(n_len2)) : vec3(0.0, 0.0, 1.0);
    if (N_vs.z < 0.0) N_vs = -N_vs;

    vec3 V_vs = normalize(-P0);
    mat3 inv_v3 = mat3(u_inv_view);
    vec3 N_ws = normalize(inv_v3 * N_vs);
    vec3 V_ws = normalize(inv_v3 * V_vs);
    float ndv = max(dot(N_ws, V_ws), 0.001);

    // Depth-guarded screen-space refraction of scene HDR behind the liquid
    // (+v points down in Vulkan/Metal UV space while +Y points up in view space -> negate N_vs.y)
    vec2 refr_off = vec2(N_vs.x, -N_vs.y) * clamp(thick * inv_res_params.z, 0.004, 0.042);
    vec2 refr_uv = clamp(frag_uv + refr_off, vec2(0.001), vec2(0.999));
    float refr_scene_d01 = texture(u_scene_depth, refr_uv).r;
    float refr_scene_z = linearize_scene_z(refr_uv, refr_scene_d01);
    if (refr_scene_z < d0 - 0.12) {
        refr_uv = frag_uv; // Foreground object guard: never smear objects in front of liquid!
    }
    vec3 bg_hdr = texture(u_hdr, refr_uv).rgb;
    if (any(isnan(bg_hdr)) || any(isinf(bg_hdr))) bg_hdr = vec3(0.0);
    bg_hdr = clamp(bg_hdr, vec3(0.0), vec3(16.0));

    // Beer-Lambert optical absorption (transparent edges, deeply saturated core)
    vec3 absorb_coeff = max(vec3(1.0) - clamp(tint, vec3(0.02), vec3(0.98)), vec3(0.04));
    vec3 transmit = exp(-absorb_coeff * thick * 2.6);
    vec3 refracted = bg_hdr * transmit;

    // Glossy Portal-2 gel / cohesive liquid body shading (subsurface wrapped diffuse + rim translucency)
    vec3 L_ws = normalize(length(sun_dir_amb.xyz) > 1e-4 ? sun_dir_amb.xyz : vec3(0.45, 0.80, 0.35));
    vec3 sun_col = max(sun_col_gel.rgb, vec3(0.0));
    float amb = max(sun_dir_amb.w, 0.08);
    float wrap_ndl = clamp((dot(N_ws, L_ws) + 0.45) / 1.45, 0.0, 1.0);
    float back_sss = pow(clamp(dot(V_ws, -L_ws + N_ws * 0.45), 0.0, 1.0), 3.0) * exp(-thick * 0.85);
    vec3 hemi_sky = mix(vec3(0.06, 0.08, 0.10), max(sky_top.rgb, vec3(0.14, 0.18, 0.24)), N_ws.y * 0.5 + 0.5);
    vec3 body_col = tint * (sun_col * (wrap_ndl * 0.78 + back_sss * 0.42) + hemi_sky * (0.28 + amb));

    // Blend refracted background -> cohesive glossy gel body smoothly with optical thickness
    float gel_opacity = clamp((1.0 - exp(-thick * max(sun_col_gel.w, 0.8))) * 0.92, 0.0, 0.94);
    vec3 base_liquid = mix(refracted, body_col, gel_opacity);

    // Schlick Fresnel environment reflection + crisp wet GGX sun specular (roughness = 0.065)
    float fresnel = 0.035 + 0.965 * pow(clamp(1.0 - ndv, 0.0, 1.0), 5.0);
    vec3 R_ws = reflect(-V_ws, N_ws);
    vec3 env_refl = eval_env_reflection(R_ws);

    vec3 hv = L_ws + V_ws;
    float hv2 = dot(hv, hv);
    vec3 H_ws = hv2 > 1e-8 ? (hv * inversesqrt(hv2)) : N_ws;
    float ndh = max(dot(N_ws, H_ws), 0.0);
    float ndl = max(dot(N_ws, L_ws), 0.0);
    float alpha2 = 0.065 * 0.065 * 0.065 * 0.065;
    float denom = ndh * ndh * (alpha2 - 1.0) + 1.0;
    float ggx_d = alpha2 / max(3.14159265 * denom * denom, 1e-5);
    float spec_vis = 0.25 / max(ndv * ndl + 0.08, 0.08);
    vec3 sun_spec = sun_col * min(ggx_d * spec_vis * ndl * (0.04 + 0.96 * fresnel), 8.0);

    // Subtle specular rim sheen accentuates curved blobs and flowing sheets
    vec3 rim_sheen = mix(vec3(0.85, 0.94, 1.0), tint * 1.35 + vec3(0.25), 0.45) * pow(1.0 - ndv, 3.2) * 0.35;

    vec3 final_hdr = mix(base_liquid, env_refl, clamp(fresnel * 0.88, 0.0, 0.92)) + sun_spec + rim_sheen;
    float cov = smoothstep(0.015, 0.14, thick);
    out_fluid = vec4(final_hdr * cov, cov);
}
