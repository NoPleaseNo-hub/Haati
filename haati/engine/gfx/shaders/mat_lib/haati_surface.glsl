// =============================================================================
// HAATI MATERIAL & SHADER STUDIO V2 — STANDARD SURFACE HEADER (`haati_surface.glsl`)
// =============================================================================
// Included by every `.shader.glsl` Master Shader. Provides:
//   - Standard vertex-to-fragment inputs (`frag_uv`, `frag_color`, `frag_normal`, `frag_world_pos`)
//   - Dual MRT outputs (`out_color`, `out_albedo` for SSR / GI)
//   - `Surface_Input` & `Surface_Output` structs + `surface_output_default()`
//   - `haati_shade_surface(...)` bridging cleanly into Haati's shared `eval_pbr_surface(...)`
//     (100% parity with built-in `lit.frag.glsl` across shadows, DDGI, probes, DFAO & debug views).

#ifndef HAATI_SURFACE_GLSL
#define HAATI_SURFACE_GLSL

#include "lighting_common.glsl"
#include "pbr_surface.glsl"
#include "mat_procedural.glsl"

struct Surface_Input {
    vec2  uv;
    vec4  vertex_color;
    vec3  world_pos;
    vec3  world_normal;
    vec3  geom_normal;
    vec3  view_dir;
    float time;
};

struct Surface_Output {
    vec3  albedo;           // Linear RGB base color
    float alpha;            // Opacity [0..1]
    float metallic;         // [0..1]
    float roughness;        // [0.04..1]
    float ao;               // [0..1]
    vec3  normal_ts;        // Encoded tangent-space normal [0..1], flat = (0.5, 0.5, 1.0)
    float normal_strength;  // Tangent normal perturbation scale
    vec3  emissive;         // Linear HDR emission radiance
    float alpha_cutoff;     // >0.001 discards fragments with alpha < alpha_cutoff
    bool  unlit;            // true bypasses PBR lighting (emits albedo + emissive directly)
};

Surface_Output surface_output_default() {
    Surface_Output o;
    o.albedo          = vec3(0.8);
    o.alpha           = 1.0;
    o.metallic        = 0.0;
    o.roughness       = 0.55;
    o.ao              = 1.0;
    o.normal_ts       = vec3(0.5, 0.5, 1.0);
    o.normal_strength = 1.0;
    o.emissive        = vec3(0.0);
    o.alpha_cutoff    = 0.0;
    o.unlit           = false;
    return o;
}

Surface_Input surface_input_from_frag(vec2 uv, vec4 vcol, vec3 wpos, vec3 wn_raw) {
    float nl2 = dot(wn_raw, wn_raw);
    vec3 gn = (nl2 > 1e-10) ? (wn_raw * inversesqrt(nl2)) : vec3(0.0, 1.0, 0.0);
    vec3 to_cam = cam_pos.xyz - wpos;
    float cl2 = dot(to_cam, to_cam);
    vec3 vd = (cl2 > 1e-10) ? (to_cam * inversesqrt(cl2)) : gn;
    if (!gl_FrontFacing && dot(gn, vd) < 0.0) {
        gn = -gn;
    }
    Surface_Input s;
    s.uv           = uv;
    s.vertex_color = vcol;
    s.world_pos    = wpos;
    s.world_normal = gn;
    s.geom_normal  = gn;
    s.view_dir     = vd;
    s.time         = cam_pos.w;
    return s;
}

void haati_shade_surface(Surface_Input sinp, Surface_Output sout, out vec4 out_col, out vec4 out_alb) {
    bool alpha_clipped = (sout.alpha_cutoff > 0.001 && sout.alpha < sout.alpha_cutoff);

    vec3 n = sinp.world_normal;
    // Evaluate cotangent derivatives unconditionally so helper lanes stay uniform (GLSL 450 spec).
    vec3 perturbed_n = perturb_normal_cotangent(n, sinp.world_pos, sinp.uv, sout.normal_ts, max(sout.normal_strength, 0.0));
    vec3 delta_ts = sout.normal_ts - vec3(0.5, 0.5, 1.0);
    if (dot(delta_ts, delta_ts) > 1e-6 && sout.normal_strength > 1e-5) {
        n = perturbed_n;
    }

    if (sout.unlit) {
        vec3 col = max(sout.albedo, vec3(0.0)) + max(sout.emissive, vec3(0.0));
        out_col = vec4(col, clamp(sout.alpha, 0.0, 1.0));
        out_alb = vec4(clamp(linear_to_srgb(max(sout.albedo, vec3(0.0))), vec3(0.0), vec3(1.0)), 1.0);
    } else {
        PBR_Surface_Input pbr;
        pbr.albedo_linear       = max(sout.albedo, vec3(0.0));
        pbr.alpha               = clamp(sout.alpha, 0.0, 1.0);
        pbr.world_normal        = n;
        pbr.geom_normal         = sinp.geom_normal;
        pbr.world_pos           = sinp.world_pos;
        pbr.metallic            = clamp(sout.metallic, 0.0, 1.0);
        pbr.roughness           = clamp(sout.roughness, 0.04, 1.0);
        pbr.ao                  = clamp(sout.ao, 0.0, 1.0);
        pbr.emissive_linear     = max(sout.emissive, vec3(0.0));
        pbr.enable_micro_detail = true;
        eval_pbr_surface(pbr, sinp.uv, out_col, out_alb);
    }

    if (alpha_clipped) {
        discard;
    }
}

#endif
