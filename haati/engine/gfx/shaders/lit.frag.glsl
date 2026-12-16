// Built-in "lit" shader: standard PBR metallic-roughness + tangent normal map + ORM + HDR emissive,
// evaluated through the shared `pbr_surface.glsl` contract so built-in materials and Material Studio
// graph shaders share 100% identical lighting, shadows, reflection probes, DDGI, DFAO, micro-detail,
// and SSR albedo MRT packing.
//
// SDL_GPU SPIR-V convention: fragment sampled textures live in set 2 (0..9 user, 10..15 engine globals),
// fragment uniform buffers in set 3 (0 = LightUBO, 1 = MaterialUBO).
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
#include "pbr_surface.glsl"

layout(set = 3, binding = 1) uniform LitMaterialUBO {
    vec4 u_emission; // rgb = pre-linearized emission color * intensity, w = intensity
    vec4 u_pbr;      // x = metallic, y = roughness, z = normal_scale, w = ao_strength
    vec4 u_flags;    // x = has_normal_map, y = has_orm_map, z = has_emissive_map, w = alpha_cutoff
};

layout(location = 0) out vec4 out_color;
layout(location = 1) out vec4 out_albedo;

void main() {
    vec4 base = sample_tex_crisp(tex, frag_uv) * frag_color;
    bool alpha_clipped = (u_flags.w > 0.001 && base.a < u_flags.w);

    vec3 emissive = max(u_emission.rgb, vec3(0.0));
    if (u_flags.z > 0.5) {
        vec3 em_tex = srgb_to_linear(sample_tex_crisp(u_emissive_map, frag_uv).rgb);
        emissive = (u_emission.w > 0.0001) ? (emissive * em_tex) : em_tex;
    }

    float fn_l2 = dot(frag_normal, frag_normal);
    vec3 geom_n = (fn_l2 > 1e-10) ? (frag_normal * inversesqrt(fn_l2)) : vec3(0.0, 1.0, 0.0);
    if (!gl_FrontFacing && dot(geom_n, cam_pos.xyz - frag_world_pos) < 0.0) {
        geom_n = -geom_n;
    }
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
        metallic = clamp(metallic * orm.b, 0.0, 1.0);
    }

    PBR_Surface_Input surf;
    surf.albedo_linear       = srgb_to_linear(base.rgb);
    surf.alpha               = base.a;
    surf.world_normal        = n;
    surf.geom_normal         = geom_n;
    surf.world_pos           = frag_world_pos;
    surf.metallic            = metallic;
    surf.roughness           = rough;
    surf.ao                  = ao;
    surf.emissive_linear     = emissive;
    surf.enable_micro_detail = true;

    eval_pbr_surface(surf, frag_uv, out_color, out_albedo);
    if (alpha_clipped) {
        discard;
    }
}
