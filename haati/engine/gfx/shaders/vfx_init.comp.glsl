// Initializes the 256K GPU particle free-stack, zero counters, and indirect buffers.
// Compute SDL3 SPIR-V convention: RW SSBOs on set=1, UBO on set=2.
#version 450
#include "vfx_common.glsl"

layout(local_size_x = 256, local_size_y = 1, local_size_z = 1) in;

layout(std430, set = 1, binding = 0) buffer ParticlesBuf { GpuParticle particles[]; };
layout(std430, set = 1, binding = 1) buffer CountersBuf  { GpuVfxCounters ctr; };
layout(std430, set = 1, binding = 2) buffer DeadStackBuf { uint dead_stack[]; };
layout(std430, set = 1, binding = 3) buffer HashCntBuf   { uint hash_counts[]; };
layout(std430, set = 1, binding = 4) buffer IndirectBuf  { GpuVfxIndirect indirect; };
layout(std430, set = 1, binding = 5) buffer RibbonBuf    { GpuVfxRibbonNode ribbon_nodes[]; };

layout(std140, set = 2, binding = 0) uniform InitUBO {
    uvec4 params; // x = max_particles, y = hash_buckets, z = ribbon_nodes_total
};

void main() {
    uint idx = gl_GlobalInvocationID.x;
    if (idx < params.x) {
        particles[idx].pos_age  = vec4(0.0, -1000.0, 0.0, -1.0);
        particles[idx].vel_life = vec4(0.0);
        particles[idx].col      = vec4(0.0);
        particles[idx].size     = 0.0;
        particles[idx].rot_slot = 0u;
        particles[idx].heat     = 0.0;
        particles[idx].meta     = 0u;
        dead_stack[idx] = (params.x - 1u) - idx;
    }
    if (idx < params.y) {
        hash_counts[idx] = 0u;
    }
    if (idx < params.z) {
        ribbon_nodes[idx].pos_width = vec4(0.0);
        ribbon_nodes[idx].col_age   = vec4(0.0, 0.0, 0.0, -1.0);
    }
    if (idx == 0u) {
        ctr.alive_count              = 0u;
        ctr.next_alive_count         = 0u;
        ctr.dead_count               = int(params.x);
        ctr.alive_parity             = 0u;
        ctr.draw_sprite_add          = 0u;
        ctr.draw_sprite_alpha        = 0u;
        ctr.draw_smoke_alpha         = 0u;
        ctr.ribbon_add_count         = 0u;
        ctr.ribbon_alpha_count       = 0u;
        ctr.sub_spawn_count          = 0u;
        ctr.contact_count            = 0u;
        ctr.telemetry_collisions     = 0u;
        ctr.telemetry_p2p_pairs      = 0u;
        ctr.telemetry_hash_overflows = 0u;
        ctr.telemetry_hash_inserts   = 0u;
        ctr.draw_liquid              = 0u;
        for (uint r = 0u; r < VFX_MAX_RIBBONS; ++r) {
            ctr.ribbon_add_list[r]   = 0u;
            ctr.ribbon_alpha_list[r] = 0u;
            ctr.ribbon_head[r]       = 0u;
            ctr.ribbon_len[r]        = 0u;
            ctr.ribbon_owner[r]      = 0xFFFFFFFFu;
        }
        for (uint k = 0u; k < 4u; ++k) {
            indirect.disp_sim[k]          = 0u;
            indirect.disp_sub[k]          = 0u;
            indirect.draw_sprite_add[k]   = 0u;
            indirect.draw_sprite_alpha[k] = 0u;
            indirect.draw_smoke_alpha[k]  = 0u;
            indirect.draw_ribbon_add[k]   = 0u;
            indirect.draw_ribbon_alpha[k] = 0u;
            indirect.draw_liquid[k]       = 0u;
        }
        indirect.disp_sim[1] = 1u;
        indirect.disp_sim[2] = 1u;
        indirect.disp_sub[1] = 1u;
        indirect.disp_sub[2] = 1u;
    }
}
