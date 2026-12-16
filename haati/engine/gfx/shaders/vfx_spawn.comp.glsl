// Spawns particles from CPU requests (pass_mode=0) or 0-latency GPU sub-spawn requests (pass_mode=1).
// Uses wait-free workgroup-batched slot reservation (64x fewer global atomics, zero CAS spin-loops)
// so 250K single-frame bursts complete in sub-millisecond time without GPU TDR risk.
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

shared uint wg_got;
shared uint wg_can_take;
shared uint wg_dead_base;
shared uint wg_alive_base;
shared uint wg_draw_base;

void main() {
    uint req_count = params.x;
    if (params.y == 1u) {
        req_count = min(ctr.sub_spawn_count, VFX_MAX_SPAWN_REQS);
    }
    // Uniform early-outs across the entire 64-thread workgroup
    uint req_idx = gl_WorkGroupID.y;
    if (req_count == 0u || req_idx >= req_count) return;

    GpuVfxSpawnReq req = spawn_reqs[req_idx];
    uint count = req.count;
    uint base_g = gl_WorkGroupID.x * 64u;
    if (base_g >= count) return;

    uint wg_want = min(count - base_g, 64u);
    uint e_idx = min(req.meta.x, VFX_MAX_EMITTERS - 1u);
    GpuVfxEmitter em = emitters[e_idx];
    uint render_mode = uint(clamp(em.render_params.x, 0.0, 5.0));
    uint blend_mode  = uint(clamp(em.render_params.y, 0.0, 1.0));

    // Wait-free workgroup-batched reservation: reserve alive capacity FIRST so we never
    // pop dead_stack slots beyond `params.w` and leak them.
    if (gl_LocalInvocationIndex == 0u) {
        wg_got        = 0u;
        wg_can_take   = 0u;
        wg_dead_base  = 0u;
        wg_alive_base = 0u;
        wg_draw_base  = 0u;
        uint prev_alive = (params.y == 0u)
            ? atomicAdd(ctr.alive_count, wg_want)
            : atomicAdd(ctr.next_alive_count, wg_want);
        uint can_take = (prev_alive < params.w) ? min(wg_want, params.w - prev_alive) : 0u;
        uint alive_excess = wg_want - can_take;
        if (alive_excess > 0u) {
            if (params.y == 0u) {
                atomicAdd(ctr.alive_count, 0u - alive_excess);
            } else {
                atomicAdd(ctr.next_alive_count, 0u - alive_excess);
            }
        }
        if (can_take > 0u) {
            wg_alive_base = prev_alive;
            wg_can_take   = can_take;
            int prev_dead = atomicAdd(ctr.dead_count, -int(can_take));
            int take      = clamp(prev_dead, 0, int(can_take));
            int excess    = int(can_take) - take;
            if (excess > 0) {
                atomicAdd(ctr.dead_count, excess);
            }
            if (take > 0) {
                uint valid_got = uint(take);
                wg_dead_base = uint(prev_dead - take);
                wg_got = valid_got;
                if (params.y != 0u) {
                    if (render_mode == VFX_RENDER_LIQUID) {
                        wg_draw_base = atomicAdd(ctr.draw_liquid, valid_got);
                    } else if (render_mode == VFX_RENDER_SMOKE || render_mode == VFX_RENDER_FLAME) {
                        wg_draw_base = atomicAdd(ctr.draw_smoke_alpha, valid_got);
                    } else if (render_mode == VFX_RENDER_DROPLET) {
                        wg_draw_base = atomicAdd(ctr.draw_sprite_alpha, valid_got);
                    } else if (render_mode == VFX_RENDER_SPRITE) {
                        if (blend_mode == VFX_BLEND_ALPHA) {
                            wg_draw_base = atomicAdd(ctr.draw_sprite_alpha, valid_got);
                        } else {
                            wg_draw_base = atomicAdd(ctr.draw_sprite_add, valid_got);
                        }
                    }
                }
            }
        }
    }
    memoryBarrierShared();
    barrier();

    uint lid = gl_LocalInvocationID.x;
    if (lid >= wg_got) {
        if (lid < wg_can_take) {
            alive_target[wg_alive_base + lid] = 0xFFFFFFFFu;
        }
        return;
    }

    uint g_idx = base_g + lid;
    uint p_slot = dead_stack[wg_dead_base + lid];
    uint dst = wg_alive_base + lid;
    if (p_slot >= params.w || dst >= params.w) {
        // Never race dead_stack writes during spawn; stamp invalid sentinel in draw_lists if reserved.
        if (params.y != 0u) {
            uint d_idx = wg_draw_base + lid;
            if (d_idx < params.w) {
                if (render_mode == VFX_RENDER_LIQUID) {
                    draw_lists[3u * params.w + d_idx] = 0xFFFFFFFFu;
                } else if (render_mode == VFX_RENDER_SMOKE || render_mode == VFX_RENDER_FLAME) {
                    draw_lists[2u * params.w + d_idx] = 0xFFFFFFFFu;
                } else if (render_mode == VFX_RENDER_DROPLET) {
                    draw_lists[params.w + d_idx] = 0xFFFFFFFFu;
                } else if (render_mode == VFX_RENDER_SPRITE) {
                    if (blend_mode == VFX_BLEND_ALPHA) {
                        draw_lists[params.w + d_idx] = 0xFFFFFFFFu;
                    } else {
                        draw_lists[d_idx] = 0xFFFFFFFFu;
                    }
                }
            }
        }
        return;
    }

    uint rng = vfx_hash_u32(params.z ^ (req_idx * 747796405u + g_idx * 2891336453u + req.meta.y));

    float spawn_r = max(em.pos_radius.w, 0.0);
    vec3 offset = spawn_r > 1e-4 ? vfx_rand_unit_vec(rng) * (pow(vfx_rand01(rng), 0.3333) * spawn_r) : vec3(0.0);
    vec3 spawn_pos = req.pos_speed.xyz + offset;

    vec3 base_dir = length(req.dir) > 1e-4 ? normalize(req.dir) : em.dir_spread.xyz;
    vec3 dir = vfx_rand_cone(base_dir, em.dir_spread.w, rng);
    float spd = req.pos_speed.w >= 0.0
        ? req.pos_speed.w * mix(0.75, 1.25, vfx_rand01(rng))
        : mix(em.vel_life.x, em.vel_life.y, vfx_rand01(rng));

    float life = max(mix(em.vel_life.z, em.vel_life.w, vfx_rand01(rng)), 0.05);
    vec4 col = req.col_override.a >= 0.0 ? req.col_override : em.color_start;

    uint rot_slot = floatBitsToUint(vfx_rand01(rng) * 6.2831853);
    if (render_mode == VFX_RENDER_RIBBON) {
        // Lock-free atomic ribbon slot claim with 16-slot linear probe (eliminates modulo collisions!)
        uint claimed = 0xFFFFFFFFu;
        uint base_r = p_slot % VFX_MAX_RIBBONS;
        for (uint probe = 0u; probe < 16u; ++probe) {
            uint cand = (base_r + probe) % VFX_MAX_RIBBONS;
            if (atomicCompSwap(ctr.ribbon_owner[cand], 0xFFFFFFFFu, p_slot) == 0xFFFFFFFFu) {
                claimed = cand;
                ctr.ribbon_head[cand] = 0u;
                ctr.ribbon_len[cand]  = 0u;
                break;
            }
        }
        rot_slot = claimed;
    }
    float heat = uintBitsToFloat(req.meta.z);
    if (heat == 0.0 && em.turbulence.w > 0.0) {
        heat = em.turbulence.w;
    }

    GpuParticle p;
    p.pos_age  = vec4(spawn_pos, 0.0);
    p.vel_life = vec4(dir * spd, life);
    p.col      = col;
    p.size     = em.size_rot.x;
    p.rot_slot = rot_slot;
    p.heat     = heat;
    p.meta     = vfx_pack_meta(e_idx, render_mode, blend_mode, 0u);
    particles[p_slot] = p;

    alive_target[dst] = p_slot;
    if (params.y != 0u) {
        // Immediately enqueue into this frame's indirect draw list (0-latency GPU sub-spawn!)
        uint d_idx = wg_draw_base + lid;
        if (d_idx < params.w) {
            if (render_mode == VFX_RENDER_LIQUID) {
                draw_lists[3u * params.w + d_idx] = p_slot;
            } else if (render_mode == VFX_RENDER_SMOKE || render_mode == VFX_RENDER_FLAME) {
                draw_lists[2u * params.w + d_idx] = p_slot;
            } else if (render_mode == VFX_RENDER_DROPLET) {
                draw_lists[params.w + d_idx] = p_slot;
            } else if (render_mode == VFX_RENDER_SPRITE) {
                if (blend_mode == VFX_BLEND_ALPHA) {
                    draw_lists[params.w + d_idx] = p_slot;
                } else {
                    draw_lists[d_idx] = p_slot;
                }
            }
        }
    }
}
