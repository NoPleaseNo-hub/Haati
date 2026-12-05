// Spawns particles from CPU requests (pass_mode=0) or 0-latency GPU sub-spawn requests (pass_mode=1).
// Each thread processes one particle within a SpawnReq, popped atomically from dead_stack.
#version 450
#include "vfx_common.glsl"

layout(local_size_x = 64, local_size_y = 1, local_size_z = 1) in;

layout(std430, set = 0, binding = 0) readonly buffer EmittersBuf  { GpuVfxEmitter emitters[]; };
layout(std430, set = 0, binding = 1) readonly buffer SpawnReqsBuf { GpuVfxSpawnReq spawn_reqs[]; };

layout(std430, set = 1, binding = 0) buffer ParticlesBuf { GpuParticle particles[]; };
layout(std430, set = 1, binding = 1) buffer CountersBuf  { GpuVfxCounters ctr; };
layout(std430, set = 1, binding = 2) buffer AliveTgtBuf  { uint alive_target[]; };
layout(std430, set = 1, binding = 3) buffer DeadStackBuf { uint dead_stack[]; };
layout(std430, set = 1, binding = 4) buffer DrawListsBuf { uint draw_lists[]; };

layout(std140, set = 2, binding = 0) uniform SpawnUBO {
    uvec4 params; // x = req_count, y = pass_mode (0=CPU->alive_in, 1=GPUsub->alive_out+draw), z = frame_seed, w = max_particles
};

bool pop_free_slot(out uint slot) {
    int cur = atomicAdd(ctr.dead_count, 0);
    while (cur > 0) {
        int prev = atomicCompSwap(ctr.dead_count, cur, cur - 1);
        if (prev == cur) {
            slot = dead_stack[uint(cur - 1)];
            return true;
        }
        cur = prev;
    }
    slot = 0u;
    return false;
}

void main() {
    uint req_count = params.x;
    if (params.y == 1u) {
        req_count = min(ctr.sub_spawn_count, VFX_MAX_SPAWN_REQS);
    }
    if (req_count == 0u) return;

    // 2D dispatch: workgroup Y/row or linear index mapped across (req_idx, local_sub_idx)
    uint g_idx = gl_GlobalInvocationID.x;
    uint req_idx = gl_WorkGroupID.y;
    if (req_idx >= req_count) return;

    GpuVfxSpawnReq req = spawn_reqs[req_idx];
    uint count = floatBitsToUint(req.dir_count.w);
    if (g_idx >= count) return;

    uint e_idx = min(req.meta.x, VFX_MAX_EMITTERS - 1u);
    GpuVfxEmitter em = emitters[e_idx];

    uint p_slot;
    if (!pop_free_slot(p_slot)) return;
    if (p_slot >= params.w) return;

    uint rng = vfx_hash_u32(params.z ^ (req_idx * 747796405u + g_idx * 2891336453u + req.meta.y));

    float spawn_r = max(em.pos_radius.w, 0.0);
    vec3 offset = spawn_r > 1e-4 ? vfx_rand_unit_vec(rng) * (pow(vfx_rand01(rng), 0.3333) * spawn_r) : vec3(0.0);
    vec3 spawn_pos = req.pos_speed.xyz + offset;

    vec3 base_dir = length(req.dir_count.xyz) > 1e-4 ? normalize(req.dir_count.xyz) : em.dir_spread.xyz;
    vec3 dir = vfx_rand_cone(base_dir, em.dir_spread.w, rng);
    float spd = req.pos_speed.w >= 0.0
        ? req.pos_speed.w * mix(0.75, 1.25, vfx_rand01(rng))
        : mix(em.vel_life.x, em.vel_life.y, vfx_rand01(rng));

    float life = max(mix(em.vel_life.z, em.vel_life.w, vfx_rand01(rng)), 0.05);
    vec4 col = req.col_override.a >= 0.0 ? req.col_override : em.color_start;

    uint render_mode = uint(clamp(em.render_params.x, 0.0, 2.0));
    uint blend_mode  = uint(clamp(em.render_params.y, 0.0, 1.0));
    if (render_mode == VFX_RENDER_RIBBON) {
        uint r_slot = p_slot % VFX_MAX_RIBBONS;
        ctr.ribbon_len[r_slot] = 0u;
    }
    float rot = vfx_rand01(rng) * 6.2831853;
    float heat = uintBitsToFloat(req.meta.z);
    if (heat == 0.0 && em.turbulence.w > 0.0) {
        heat = em.turbulence.w;
    }

    GpuParticle p;
    p.pos_age  = vec4(spawn_pos, 0.0);
    p.vel_life = vec4(dir * spd, life);
    p.col      = col;
    p.aux      = vec4(em.size_rot.x, rot, heat, uintBitsToFloat(vfx_pack_meta(e_idx, render_mode, blend_mode, 0u)));
    particles[p_slot] = p;

    if (params.y == 0u) {
        uint dst = atomicAdd(ctr.alive_count, 1u);
        if (dst < params.w) {
            alive_target[dst] = p_slot;
        }
    } else {
        uint dst = atomicAdd(ctr.next_alive_count, 1u);
        if (dst < params.w) {
            alive_target[dst] = p_slot;
        }
        // Immediately enqueue into this frame's indirect draw list (0-latency GPU sub-spawn!)
        if (render_mode == VFX_RENDER_SMOKE) {
            uint d_idx = atomicAdd(ctr.draw_smoke_alpha, 1u);
            if (d_idx < params.w) draw_lists[2u * params.w + d_idx] = p_slot;
        } else if (render_mode == VFX_RENDER_SPRITE) {
            if (blend_mode == VFX_BLEND_ALPHA) {
                uint d_idx = atomicAdd(ctr.draw_sprite_alpha, 1u);
                if (d_idx < params.w) draw_lists[params.w + d_idx] = p_slot;
            } else {
                uint d_idx = atomicAdd(ctr.draw_sprite_add, 1u);
                if (d_idx < params.w) draw_lists[d_idx] = p_slot;
            }
        }
    }
}
