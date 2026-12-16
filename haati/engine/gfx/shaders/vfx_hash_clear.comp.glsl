// Clears spatial hash bucket counters and per-frame atomic accumulators before simulation.
#version 450
#include "vfx_common.glsl"

layout(local_size_x = 256, local_size_y = 1, local_size_z = 1) in;

layout(std430, set = 1, binding = 0) buffer CountersBuf { GpuVfxCounters ctr; };
layout(std430, set = 1, binding = 1) buffer HashCntBuf  { uint hash_counts[]; };

layout(std140, set = 2, binding = 0) uniform ClearUBO {
    uvec4 params; // x = hash_buckets, y = frame_seed
};

void main() {
    uint idx = gl_GlobalInvocationID.x;
    if (idx < params.x) {
        hash_counts[idx] = 0u;
    }
    if (idx == 0u) {
        ctr.next_alive_count         = 0u;
        ctr.draw_sprite_add          = 0u;
        ctr.draw_sprite_alpha        = 0u;
        ctr.draw_smoke_alpha         = 0u;
        ctr.draw_liquid              = 0u;
        ctr.ribbon_add_count         = 0u;
        ctr.ribbon_alpha_count       = 0u;
        ctr.sub_spawn_count          = 0u;
        ctr.contact_count            = 0u;
        ctr.telemetry_collisions     = 0u;
        ctr.telemetry_p2p_pairs      = 0u;
        ctr.telemetry_hash_overflows = 0u;
        ctr.telemetry_hash_inserts   = 0u;
    }
}
