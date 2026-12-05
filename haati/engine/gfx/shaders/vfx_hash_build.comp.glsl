// Inserts active P2P/heat particles into the 65536-bucket x 16-slot GPU spatial hash grid.
// Optimized: read-before-atomic saturation early-out + workgroup shared-memory telemetry aggregation.
#version 450
#include "vfx_common.glsl"

layout(local_size_x = 128, local_size_y = 1, local_size_z = 1) in;

layout(std430, set = 0, binding = 0) readonly buffer ParticlesBuf { GpuParticle particles[]; };
layout(std430, set = 0, binding = 1) readonly buffer AliveInBuf   { uint alive_in[]; };
layout(std430, set = 0, binding = 2) readonly buffer EmittersBuf  { GpuVfxEmitter emitters[]; };

layout(std430, set = 1, binding = 0) buffer CountersBuf  { GpuVfxCounters ctr; };
layout(std430, set = 1, binding = 1) buffer HashCntBuf   { uint hash_counts[]; };
layout(std430, set = 1, binding = 2) buffer HashSlotsBuf { uint hash_slots[]; };

layout(std140, set = 2, binding = 0) uniform HashBuildUBO {
    vec4 params; // x = inv_cell_size, yzw = reserved
};

shared uint wg_inserts;
shared uint wg_overflows;

void main() {
    if (gl_LocalInvocationIndex == 0u) {
        wg_inserts   = 0u;
        wg_overflows = 0u;
    }
    barrier();

    uint thread_i = gl_GlobalInvocationID.x;
    uint alive_n = ctr.alive_count;
    if (thread_i < alive_n) {
        uint p_idx = alive_in[thread_i];
        if (p_idx < VFX_MAX_PARTICLES) {
            GpuParticle p = particles[p_idx];
            if (p.pos_age.w >= 0.0 && p.pos_age.w < p.vel_life.w) {
                uint meta = floatBitsToUint(p.aux.w);
                uint e_idx = min(vfx_meta_emitter(meta), VFX_MAX_EMITTERS - 1u);
                GpuVfxEmitter em = emitters[e_idx];

                bool needs_hash = (em.p2p_params.x > 0.5) || (p.aux.z > 0.05) || (em.turbulence.w > 0.05);
                if (needs_hash) {
                    ivec3 cell = ivec3(floor(p.pos_age.xyz * params.x));
                    uint bucket = vfx_spatial_cell_hash(cell);

                    // Read-before-atomic saturation early-out: prevents global L2 atomic storms on dense buckets
                    if (hash_counts[bucket] >= VFX_HASH_SLOTS) {
                        atomicAdd(wg_overflows, 1u);
                    } else {
                        uint slot = atomicAdd(hash_counts[bucket], 1u);
                        if (slot < VFX_HASH_SLOTS) {
                            hash_slots[bucket * VFX_HASH_SLOTS + slot] = p_idx;
                            atomicAdd(wg_inserts, 1u);
                        } else {
                            atomicAdd(wg_overflows, 1u);
                        }
                    }
                }
            }
        }
    }

    barrier();
    if (gl_LocalInvocationIndex == 0u) {
        if (wg_inserts > 0u)   atomicAdd(ctr.telemetry_hash_inserts, wg_inserts);
        if (wg_overflows > 0u) atomicAdd(ctr.telemetry_hash_overflows, wg_overflows);
    }
}
