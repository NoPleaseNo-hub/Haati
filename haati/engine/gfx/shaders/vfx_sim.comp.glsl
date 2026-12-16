// GPU-only particle simulation: curl turbulence, attractors, wind, 2-cascade World SDF collision
// (Bounce/Slide/Stick/Kill + 0-latency GPU sub-spawns + async contact events),
// 2x2x2 spatial-hash P2P communication (Boids / Fluid / Ember-Smoke heat coupling / Chain),
// ribbon trail ring stamping, and workgroup-shared atomic compaction into alive/draw lists.
#version 450
#include "vfx_common.glsl"

layout(local_size_x = 128, local_size_y = 1, local_size_z = 1) in;

layout(set = 0, binding = 0) uniform sampler3D u_sdf_near;
layout(set = 0, binding = 1) uniform sampler3D u_sdf_far;

layout(std430, set = 0, binding = 2) readonly buffer AliveInBuf     { uint alive_in[]; };
layout(std430, set = 0, binding = 3) readonly buffer EmittersBuf    { GpuVfxEmitter emitters[]; };
layout(std430, set = 0, binding = 4) readonly buffer HashCntBuf     { uint hash_counts[]; };
layout(std430, set = 0, binding = 5) readonly buffer HashSlotsBuf   { uint hash_slots[]; };
layout(std430, set = 0, binding = 6) readonly buffer ParticlesInBuf { GpuParticle particles_in[]; };

layout(std430, set = 1, binding = 0) buffer ParticlesOutBuf { GpuParticle particles_out[]; };
layout(std430, set = 1, binding = 1) buffer CountersBuf  { GpuVfxCounters ctr; };
layout(std430, set = 1, binding = 2) buffer AliveOutBuf  { uint alive_out[]; };
layout(std430, set = 1, binding = 3) buffer DeadStackBuf { uint dead_stack[]; };
layout(std430, set = 1, binding = 4) buffer DrawListsBuf { uint draw_lists[]; };
layout(std430, set = 1, binding = 5) buffer ContactsBuf  { GpuVfxContact contacts[]; };
layout(std430, set = 1, binding = 6) buffer SubReqsBuf   { GpuVfxSpawnReq sub_reqs[]; };
layout(std430, set = 1, binding = 7) buffer RibbonBuf    { GpuVfxRibbonNode ribbon_nodes[]; };

layout(std140, set = 2, binding = 0) uniform SimUBO {
    vec4  dt_time;              // x = dt, y = time_sec, z = inv_cell_size, w = max_particles
    vec4  wind_sub;             // xyz = global wind, w = sub_emit_enabled (>0.5)
    vec4  sdf_info;             // x = enabled, y = dfao, z = near_inv_extent, w = far_inv_extent
    vec4  sdf_near_origin_step; // xyz = min origin, w = voxel step
    vec4  sdf_far_origin_step;  // xyz = min origin, w = voxel step
    uvec4 flags;                // x = frame_seed, y = max_contacts, z = max_sub_reqs, w = bit0: p2p_enabled
};

// Shared workgroup compaction accumulators (128x fewer global atomic operations at 256K scale!)
shared uint wg_alive;
shared uint wg_s_add;
shared uint wg_s_alpha;
shared uint wg_smoke;
shared uint wg_liquid;
shared uint wg_p2p;
shared uint wg_coll;

shared uint base_alive;
shared uint base_s_add;
shared uint base_s_alpha;
shared uint base_smoke;
shared uint base_liquid;

void kill_particle(uint p_idx, uint meta, uint rot_slot) {
    if (vfx_meta_render_mode(meta) == VFX_RENDER_RIBBON) {
        uint r_slot = rot_slot;
        if (r_slot < VFX_MAX_RIBBONS) {
            if (atomicCompSwap(ctr.ribbon_owner[r_slot], p_idx, 0xFFFFFFFFu) == p_idx) {
                ctr.ribbon_len[r_slot] = 0u;
            }
        }
    }
    particles_out[p_idx].pos_age.w = -1.0;
    int top = atomicAdd(ctr.dead_count, 1);
    if (top >= 0 && uint(top) < uint(dt_time.w)) {
        dead_stack[uint(top)] = p_idx;
    }
}

void main() {
    if (gl_LocalInvocationIndex == 0u) {
        wg_alive   = 0u;
        wg_s_add   = 0u;
        wg_s_alpha = 0u;
        wg_smoke   = 0u;
        wg_liquid  = 0u;
        wg_p2p     = 0u;
        wg_coll    = 0u;
    }
    barrier();

    uint max_p = uint(dt_time.w);
    uint thread_i = gl_GlobalInvocationID.x;
    uint alive_n = ctr.alive_count;

    bool survived = false;
    uint p_idx = 0u;
    uint local_alive_off = 0u;
    uint draw_kind = 0u; // 0=none(ribbon), 1=sprite_add, 2=sprite_alpha, 3=smoke_alpha
    uint local_draw_off = 0u;

    do {
        if (thread_i >= alive_n) break;
        p_idx = alive_in[thread_i];
        if (p_idx >= max_p) break;

        GpuParticle p = particles_in[p_idx];
        float age = p.pos_age.w;
        float max_life = p.vel_life.w;
        if (age < 0.0 || max_life <= 0.0) break;

        uint meta = p.meta;
        float dt = clamp(dt_time.x, 0.0, 0.05);
        age += dt;
        if (age >= max_life) {
            kill_particle(p_idx, meta, p.rot_slot);
            break;
        }

        uint e_idx = min(vfx_meta_emitter(meta), VFX_MAX_EMITTERS - 1u);
        GpuVfxEmitter em = emitters[e_idx];

        vec3 pos = p.pos_age.xyz;
        vec3 vel = p.vel_life.xyz;
        float heat = p.heat;
        float life_frac = clamp(age / max_life, 0.0, 1.0);

        // 1. Gravity, Wind, Curl Noise Turbulence & Attractor
        vel.y -= em.physics.x * dt;
        vel += wind_sub.xyz * (em.turbulence.z * dt);

        if (em.turbulence.x > 1e-4) {
            vec3 curl = vfx_curl_noise(pos * max(em.turbulence.y, 0.1), dt_time.y);
            vel += curl * (em.turbulence.x * dt);
        }

        if (abs(em.attractor_pos.w) > 1e-4) {
            vec3 to_att = em.attractor_pos.xyz - pos;
            float dist_sq = dot(to_att, to_att) + 0.25;
            vec3 dir_att = to_att * inversesqrt(dist_sq);
            vel += dir_att * ((em.attractor_pos.w / (1.0 + dist_sq * 0.05)) * dt);
        }

        // 2. GPU Spatial-Hash Particle-to-Particle Communication (2x2x2 shifted neighborhood = 8 buckets)
        int p2p_mode = int(em.p2p_params.x + 0.5);
        if (p2p_mode != VFX_P2P_NONE && (flags.w & 1u) != 0u) {
            float nbr_r = max(em.p2p_params.y, 0.1);
            float nbr_r2 = nbr_r * nbr_r;
            uint max_nbr = clamp(uint(em.p2p_extra.y), 4u, 24u);

            vec3 sep_sum   = vec3(0.0);
            vec3 align_sum = vec3(0.0);
            vec3 coh_sum   = vec3(0.0);
            vec3 fluid_f   = vec3(0.0);
            float heat_in  = 0.0;
            vec3 best_chain = vec3(0.0);
            float best_chain_score = -1.0;

            uint nbr_count = 0u;
            uint pair_checks = 0u;
            // Exact coverage: 2x2x2 shifted lookup guarantees 100% coverage for `nbr_r <= 0.5 * cell_size`;
            // 3x3x3 centered lookup guarantees 100% coverage up to `nbr_r <= cell_size` (1.15m covers all presets).
            bool use_3x3x3 = (nbr_r * dt_time.z) > 0.5;
            ivec3 base_c = use_3x3x3
                ? (ivec3(floor(pos * dt_time.z)) - ivec3(1))
                : ivec3(floor(pos * dt_time.z - 0.5));
            int n_span = use_3x3x3 ? 2 : 1;

            for (int dz = 0; dz <= n_span && nbr_count < max_nbr; ++dz) {
                for (int dy = 0; dy <= n_span && nbr_count < max_nbr; ++dy) {
                    for (int dx = 0; dx <= n_span && nbr_count < max_nbr; ++dx) {
                        uint bucket = vfx_spatial_cell_hash(base_c + ivec3(dx, dy, dz));
                        uint cnt = hash_counts[bucket];
                        if (cnt == 0u) continue;
                        cnt = min(cnt, VFX_HASH_SLOTS);
                        uint base_slot = bucket * VFX_HASH_SLOTS;
                        for (uint s = 0u; s < cnt && nbr_count < max_nbr; ++s) {
                            uint j = hash_slots[base_slot + s];
                            if (j == p_idx || j >= max_p) continue;
                            pair_checks++;

                            // Read-only ping-pong `particles_in`: zero read/write data race across workgroups!
                            vec3 q_pos = particles_in[j].pos_age.xyz;
                            vec3 diff = pos - q_pos;
                            float d2 = dot(diff, diff);
                            if (d2 >= nbr_r2 || d2 < 1e-6) continue;

                            float d = sqrt(d2);
                            float w = 1.0 - (d / nbr_r);
                            nbr_count++;

                            if (p2p_mode == VFX_P2P_BOIDS) {
                                vec3 q_vel = particles_in[j].vel_life.xyz;
                                sep_sum += (diff / d) * w;
                                align_sum += q_vel;
                                coh_sum += q_pos;
                            } else if (p2p_mode == VFX_P2P_FLUID) {
                                vec3 q_vel = particles_in[j].vel_life.xyz;
                                fluid_f += (diff / d) * (w * w);
                                align_sum += (q_vel - vel) * w;
                                coh_sum += q_pos;
                            } else if (p2p_mode == VFX_P2P_HEAT_SMOKE) {
                                float q_heat = particles_in[j].heat;
                                if (q_heat > heat) {
                                    heat_in += (q_heat - heat) * w;
                                }
                                fluid_f += (diff / d) * (w * 0.25);
                            } else if (p2p_mode == VFX_P2P_CHAIN) {
                                float score = particles_in[j].heat + w;
                                if (score > best_chain_score && d > 0.05) {
                                    best_chain_score = score;
                                    best_chain = (q_pos - pos) / d;
                                }
                            }
                        }
                    }
                }
            }

            if (pair_checks > 0u) {
                atomicAdd(wg_p2p, pair_checks);
            }

            if (nbr_count > 0u) {
                float inv_n = 1.0 / float(nbr_count);
                if (p2p_mode == VFX_P2P_BOIDS) {
                    vec3 steer = sep_sum * em.p2p_params.z
                               + ((align_sum * inv_n) - vel) * em.p2p_params.w
                               + ((coh_sum * inv_n) - pos) * em.p2p_extra.x;
                    vel += steer * dt;
                } else if (p2p_mode == VFX_P2P_FLUID) {
                    vec3 coh_f = ((coh_sum * inv_n) - pos) * em.p2p_extra.x;
                    vel += (fluid_f * em.p2p_params.z + align_sum * em.p2p_params.w + coh_f) * dt;
                } else if (p2p_mode == VFX_P2P_HEAT_SMOKE) {
                    heat = clamp(heat + heat_in * em.p2p_params.w * dt, 0.0, 5.0);
                    vel.y += heat * em.p2p_extra.x * dt;
                    vel += fluid_f * (em.p2p_params.z * dt);
                } else if (p2p_mode == VFX_P2P_CHAIN && best_chain_score > 0.0) {
                    vel += best_chain * (em.p2p_params.z * dt);
                }
            }
        }

        // Thermal buoyancy & cooling
        if (heat > 0.01) {
            heat = max(heat - 0.55 * dt, 0.0);
            if (int(em.render_params.x + 0.5) == VFX_RENDER_SMOKE) {
                vel.y += heat * 1.15 * dt;
            }
        }

        // Air drag
        if (em.physics.y > 0.0) {
            vel *= exp(-em.physics.y * dt);
        }

        vec3 next_pos = pos + vel * dt;

        // 3. True 2-Cascade World SDF Collision + 0-Latency Sub-Emitter + Async Contact Events
        int sdf_mode = int(em.sdf_params.x + 0.5);
        float pradius = max(em.sdf_params.y, 0.02);
        bool killed_by_sdf = false;
        if (sdf_mode != VFX_SDF_NONE && sdf_info.x > 0.5) {
            float sd = vfx_sample_sdf(u_sdf_near, u_sdf_far, sdf_info, sdf_near_origin_step, sdf_far_origin_step, next_pos);
            if (sd < pradius) {
                vec3 n = vfx_sdf_normal(u_sdf_near, u_sdf_far, sdf_info, sdf_near_origin_step, sdf_far_origin_step, next_pos);
                float push = pradius - sd;
                next_pos += n * push;

                float impact_speed = length(vel);
                atomicAdd(wg_coll, 1u);

                uint bounces = vfx_meta_bounces(meta);
                if (em.sdf_params.z > 0.5 && impact_speed > 1.25 && bounces == 0u) {
                    uint c_idx = atomicAdd(ctr.contact_count, 1u);
                    if (c_idx < min(flags.y, VFX_MAX_CONTACTS)) {
                        contacts[c_idx].pos_speed   = vec4(next_pos, impact_speed);
                        contacts[c_idx].normal      = n;
                        contacts[c_idx].emitter_idx = e_idx;
                    }
                }

                int sub_idx = int(em.p2p_extra.z);
                uint sub_cnt = uint(max(em.p2p_extra.w, 0.0));
                if (wind_sub.w > 0.5 && sub_idx >= 0 && sub_cnt > 0u && bounces < 2u && impact_speed > 2.0) {
                    uint s_idx = atomicAdd(ctr.sub_spawn_count, 1u);
                    if (s_idx < min(flags.z, VFX_MAX_SPAWN_REQS)) {
                        vec3 refl = reflect(vel / max(impact_speed, 1e-4), n);
                        sub_reqs[s_idx].pos_speed    = vec4(next_pos + n * 0.03, impact_speed * 0.55);
                        sub_reqs[s_idx].dir          = normalize(mix(n, refl, 0.65));
                        sub_reqs[s_idx].count        = min(sub_cnt, 64u);
                        sub_reqs[s_idx].col_override = vec4(0.0, 0.0, 0.0, -1.0);
                        sub_reqs[s_idx].meta         = uvec4(uint(sub_idx), p_idx ^ flags.x, floatBitsToUint(heat * 0.8), 1u);
                    }
                }

                meta = vfx_meta_with_bounces(meta, min(bounces + 1u, 250u));

                if (sdf_mode == VFX_SDF_KILL) {
                    kill_particle(p_idx, meta, p.rot_slot);
                    killed_by_sdf = true;
                } else if (sdf_mode == VFX_SDF_STICK) {
                    vel = vec3(0.0);
                } else if (sdf_mode == VFX_SDF_SLIDE) {
                    float vn = dot(vel, n);
                    if (vn < 0.0) vel -= n * vn;
                    // Frame-rate-independent continuous surface sliding friction
                    vel *= exp(-max(em.physics.w, 0.0) * 12.0 * dt);
                } else {
                    float vn = dot(vel, n);
                    if (vn < 0.0) {
                        vec3 vt = vel - n * vn;
                        vel = vt * max(1.0 - em.physics.w, 0.0) - n * (vn * clamp(em.physics.z, 0.0, 1.0));
                    }
                }
            }
        }
        if (killed_by_sdf) break;

        // 4. Visual interpolation & write back to ping-pong `particles_out`
        uint render_mode = vfx_meta_render_mode(meta);
        uint blend_mode  = vfx_meta_blend_mode(meta);
        float cur_size = mix(em.size_rot.x, em.size_rot.y, life_frac);
        uint cur_rot_slot = (render_mode == VFX_RENDER_RIBBON)
            ? p.rot_slot
            : floatBitsToUint(uintBitsToFloat(p.rot_slot) + em.size_rot.w * dt);
        vec4 cur_col   = mix(em.color_start, em.color_end, life_frac);
        if (heat > 0.15 && render_mode != VFX_RENDER_DROPLET && render_mode != VFX_RENDER_FLAME) {
            vec3 fire_glow = vec3(2.8, 0.95, 0.25) * clamp((heat - 0.15) * 0.8, 0.0, 1.5);
            cur_col.rgb = mix(cur_col.rgb, cur_col.rgb + fire_glow, 0.65);
        }

        p.pos_age  = vec4(next_pos, age);
        p.vel_life = vec4(vel, max_life);
        p.col      = cur_col;
        p.size     = cur_size;
        p.rot_slot = cur_rot_slot;
        p.heat     = heat;
        p.meta     = meta;
        particles_out[p_idx] = p;

        survived = true;
        local_alive_off = atomicAdd(wg_alive, 1u);

        if (render_mode == VFX_RENDER_RIBBON) {
            uint r_slot = cur_rot_slot;
            if (r_slot < VFX_MAX_RIBBONS && ctr.ribbon_owner[r_slot] == p_idx) {
                uint prev_len = ctr.ribbon_len[r_slot];
                uint head = (prev_len == 0u) ? 0u : ((ctr.ribbon_head[r_slot] + 1u) % VFX_RIBBON_HISTORY);
                ctr.ribbon_head[r_slot] = head;
                GpuVfxRibbonNode node;
                node.pos_width = vec4(next_pos, max(cur_size * 0.5, 0.02));
                node.col_age   = vec4(cur_col.rgb, clamp(cur_col.a, 0.0, 1.0));
                ribbon_nodes[r_slot * VFX_RIBBON_HISTORY + head] = node;

                if (prev_len < VFX_RIBBON_HISTORY) {
                    ctr.ribbon_len[r_slot] = prev_len + 1u;
                }
                if (blend_mode == VFX_BLEND_ALPHA) {
                    uint ri = atomicAdd(ctr.ribbon_alpha_count, 1u);
                    if (ri < VFX_MAX_RIBBONS) ctr.ribbon_alpha_list[ri] = r_slot;
                } else {
                    uint ri = atomicAdd(ctr.ribbon_add_count, 1u);
                    if (ri < VFX_MAX_RIBBONS) ctr.ribbon_add_list[ri] = r_slot;
                }
            }
        } else if (render_mode == VFX_RENDER_LIQUID) {
            draw_kind = 4u;
            local_draw_off = atomicAdd(wg_liquid, 1u);
        } else if (render_mode == VFX_RENDER_SMOKE || render_mode == VFX_RENDER_FLAME) {
            draw_kind = 3u;
            local_draw_off = atomicAdd(wg_smoke, 1u);
        } else if (render_mode == VFX_RENDER_DROPLET || blend_mode == VFX_BLEND_ALPHA) {
            draw_kind = 2u;
            local_draw_off = atomicAdd(wg_s_alpha, 1u);
        } else {
            draw_kind = 1u;
            local_draw_off = atomicAdd(wg_s_add, 1u);
        }
    } while (false);

    // Workgroup-aggregated global offset reservation (ONE global atomic per group!)
    barrier();
    if (gl_LocalInvocationIndex == 0u) {
        base_alive   = wg_alive   > 0u ? atomicAdd(ctr.next_alive_count, wg_alive) : 0u;
        base_s_add   = wg_s_add   > 0u ? atomicAdd(ctr.draw_sprite_add, wg_s_add)  : 0u;
        base_s_alpha = wg_s_alpha > 0u ? atomicAdd(ctr.draw_sprite_alpha, wg_s_alpha) : 0u;
        base_smoke   = wg_smoke   > 0u ? atomicAdd(ctr.draw_smoke_alpha, wg_smoke) : 0u;
        base_liquid  = wg_liquid  > 0u ? atomicAdd(ctr.draw_liquid, wg_liquid) : 0u;
        if (wg_p2p  > 0u) atomicAdd(ctr.telemetry_p2p_pairs, wg_p2p);
        if (wg_coll > 0u) atomicAdd(ctr.telemetry_collisions, wg_coll);
    }
    barrier();

    if (survived) {
        uint a_out = base_alive + local_alive_off;
        if (a_out < max_p) {
            alive_out[a_out] = p_idx;
        }
        if (draw_kind == 1u) {
            uint d = base_s_add + local_draw_off;
            if (d < max_p) draw_lists[d] = p_idx;
        } else if (draw_kind == 2u) {
            uint d = base_s_alpha + local_draw_off;
            if (d < max_p) draw_lists[max_p + d] = p_idx;
        } else if (draw_kind == 3u) {
            uint d = base_smoke + local_draw_off;
            if (d < max_p) draw_lists[2u * max_p + d] = p_idx;
        } else if (draw_kind == 4u) {
            uint d = base_liquid + local_draw_off;
            if (d < max_p) draw_lists[3u * max_p + d] = p_idx;
        }
    }
}
