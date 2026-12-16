// GPU-driven instanced billboard & velocity-stretched spark vertex shader.
// Zero CPU vertex upload! Pulls particle state + draw index directly via SSBO.
// SDL3 SPIR-V vertex convention: RO SSBOs on set=0, UBO on set=1.
#version 450
#include "vfx_common.glsl"

layout(std430, set = 0, binding = 0) readonly buffer ParticlesBuf { GpuParticle particles[]; };
layout(std430, set = 0, binding = 1) readonly buffer DrawListsBuf { uint draw_lists[]; };
layout(std430, set = 0, binding = 2) readonly buffer EmittersBuf  { GpuVfxEmitter emitters[]; };

layout(std140, set = 1, binding = 0) uniform VfxVertUBO {
    mat4 view_proj;
    vec3 cam_right;
    uint list_offset;
    vec4 cam_up_time;     // xyz = camera up,    w = time_sec
    vec4 cam_pos_stretch; // xyz = camera pos,   w = global scale
};

layout(location = 0) out vec2 frag_uv;
layout(location = 1) out vec4 frag_color;
layout(location = 2) out vec3 frag_world_pos;
layout(location = 3) out vec4 frag_params; // x = render_mode, y = heat, z = seed, w = life_frac

void main() {
    uint list_off = list_offset;
    uint p_idx = draw_lists[list_off + uint(gl_InstanceIndex)];
    if (p_idx >= VFX_MAX_PARTICLES) {
        gl_Position = vec4(2.0, 2.0, 2.0, 1.0);
        frag_uv = vec2(0.0);
        frag_color = vec4(0.0);
        frag_world_pos = vec3(0.0);
        frag_params = vec4(0.0);
        return;
    }
    GpuParticle p = particles[p_idx];

    uint meta = p.meta;
    uint e_idx = min(vfx_meta_emitter(meta), VFX_MAX_EMITTERS - 1u);
    GpuVfxEmitter em = emitters[e_idx];

    // Quad triangle corner lookup for gl_VertexIndex 0..5
    const vec2 corners[6] = vec2[6](
        vec2(-1.0, -1.0), vec2( 1.0, -1.0), vec2( 1.0,  1.0),
        vec2(-1.0, -1.0), vec2( 1.0,  1.0), vec2(-1.0,  1.0)
    );
    vec2 c = corners[gl_VertexIndex % 6];

    vec3 center = p.pos_age.xyz;
    float radius = max(p.size * 0.5, 0.002);
    float life_frac = clamp(p.pos_age.w / max(p.vel_life.w, 1e-4), 0.0, 1.0);

    vec3 right = cam_right;
    vec3 up    = cam_up_time.xyz;

    float stretch = em.size_rot.z;
    float spd = length(p.vel_life.xyz);
    vec3 world_pos;

    uint rmode = vfx_meta_render_mode(meta);
    if (stretch > 0.01 && spd > 0.25 && (rmode == VFX_RENDER_SPRITE || rmode == VFX_RENDER_DROPLET)) {
        // Velocity-aligned spark/droplet stretch in camera plane
        vec3 to_cam_v = cam_pos_stretch.xyz - center;
        float tc2 = dot(to_cam_v, to_cam_v);
        vec3 to_cam = tc2 > 1e-8 ? (to_cam_v * inversesqrt(tc2)) : vec3(0.0, 0.0, 1.0);
        vec3 vdir = p.vel_life.xyz / spd;
        vec3 side = cross(to_cam, vdir);
        float side_len = length(side);
        if (side_len > 1e-3) {
            side /= side_len;
            float max_len = (rmode == VFX_RENDER_DROPLET) ? 3.5 : 14.0;
            float len_scale = min(1.0 + spd * stretch, max_len);
            world_pos = center + side * (c.x * radius) + vdir * (c.y * radius * len_scale);
        } else {
            world_pos = center + right * (c.x * radius) + up * (c.y * radius);
        }
    } else if (rmode == VFX_RENDER_FLAME) {
        // Upright flame tongues: stretch vertically along world-up so fire licks upward cleanly from any angle!
        vec3 to_cam_v = cam_pos_stretch.xyz - center;
        float tc2 = dot(to_cam_v, to_cam_v);
        vec3 to_cam = tc2 > 1e-8 ? (to_cam_v * inversesqrt(tc2)) : vec3(0.0, 0.0, 1.0);
        vec3 f_up = vec3(0.0, 1.0, 0.0);
        vec3 f_right = cross(f_up, to_cam);
        float fr_len = length(f_right);
        f_right = fr_len > 1e-3 ? (f_right / fr_len) : right;
        float tall = 1.48;
        world_pos = center + f_right * (c.x * radius) + f_up * (c.y * radius * tall);
    } else {
        float rot = uintBitsToFloat(p.rot_slot);
        float cr = cos(rot);
        float sr = sin(rot);
        vec2 rc = vec2(c.x * cr - c.y * sr, c.x * sr + c.y * cr);
        world_pos = center + right * (rc.x * radius) + up * (rc.y * radius);
    }

    gl_Position = view_proj * vec4(world_pos, 1.0);
    frag_uv = c * 0.5 + 0.5;
    frag_color = p.col;
    frag_world_pos = world_pos;
    frag_params = vec4(
        float(vfx_meta_render_mode(meta)),
        p.heat,
        float(p_idx % 1024u) * 0.0009765625,
        life_frac
    );
}
