// Finalizes indirect dispatch/draw arguments, swaps alive ping-pong parity, and populates compact telemetry.
// Supports stage=0 (between sim and sub-spawn: prepares disp_sub) and stage=1 (post sub-spawn: finalizes next frame + draws + telemetry).
#version 450
#include "vfx_common.glsl"

layout(local_size_x = 1, local_size_y = 1, local_size_z = 1) in;

layout(std430, set = 1, binding = 0) buffer CountersBuf  { GpuVfxCounters ctr; };
layout(std430, set = 1, binding = 1) buffer IndirectBuf  { GpuVfxIndirect indirect; };
layout(std430, set = 1, binding = 2) buffer TelemetryBuf { GpuVfxTelemetry telemetry; };

layout(std140, set = 2, binding = 0) uniform FinalizeUBO {
    uvec4 params; // x = stage (0 = pre_sub_spawn, 1 = end_of_step), y = max_particles, z = sim_group_size (128)
};

void main() {
    uint gsize = max(params.z, 64u);
    if (params.x == 2u) {
        ctr.dead_count = clamp(ctr.dead_count, 0, int(params.y));
        uint alive_n = min(ctr.alive_count, params.y);
        indirect.disp_sim[0] = alive_n > 0u ? ((alive_n + gsize - 1u) / gsize) : 0u;
        indirect.disp_sim[1] = 1u;
        indirect.disp_sim[2] = 1u;
        indirect.disp_sim[3] = 0u;
        return;
    }
    if (params.x == 0u) {
        uint sub_n = min(ctr.sub_spawn_count, VFX_MAX_SPAWN_REQS);
        // Each workgroup of 64 threads handles up to 64 particles per sub-spawn request
        indirect.disp_sub[0] = sub_n > 0u ? 1u : 0u;
        indirect.disp_sub[1] = sub_n;
        indirect.disp_sub[2] = 1u;
        indirect.disp_sub[3] = 0u;
        return;
    }

    ctr.dead_count = clamp(ctr.dead_count, 0, int(params.y));
    uint next_alive = min(ctr.next_alive_count, params.y);
    ctr.alive_count = next_alive;
    ctr.alive_parity = ctr.alive_parity ^ 1u;

    indirect.disp_sim[0] = next_alive > 0u ? ((next_alive + gsize - 1u) / gsize) : 0u;
    indirect.disp_sim[1] = 1u;
    indirect.disp_sim[2] = 1u;
    indirect.disp_sim[3] = 0u;

    uint n_add    = min(ctr.draw_sprite_add, params.y);
    uint n_alpha  = min(ctr.draw_sprite_alpha, params.y);
    uint n_smoke  = min(ctr.draw_smoke_alpha, params.y);
    uint n_liquid = min(ctr.draw_liquid, params.y);
    uint r_add    = min(ctr.ribbon_add_count, VFX_MAX_RIBBONS);
    uint r_alpha  = min(ctr.ribbon_alpha_count, VFX_MAX_RIBBONS);

    // 6 vertices (2 triangles) per billboard quad instance
    indirect.draw_sprite_add[0] = n_add > 0u ? 6u : 0u;
    indirect.draw_sprite_add[1] = n_add;
    indirect.draw_sprite_add[2] = 0u;
    indirect.draw_sprite_add[3] = 0u;

    indirect.draw_sprite_alpha[0] = n_alpha > 0u ? 6u : 0u;
    indirect.draw_sprite_alpha[1] = n_alpha;
    indirect.draw_sprite_alpha[2] = 0u;
    indirect.draw_sprite_alpha[3] = 0u;

    indirect.draw_smoke_alpha[0] = n_smoke > 0u ? 6u : 0u;
    indirect.draw_smoke_alpha[1] = n_smoke;
    indirect.draw_smoke_alpha[2] = 0u;
    indirect.draw_smoke_alpha[3] = 0u;

    // 127 segments * 6 vertices = 762 vertices per ribbon instance
    uint rib_verts = (VFX_RIBBON_HISTORY - 1u) * 6u;
    indirect.draw_ribbon_add[0] = r_add > 0u ? rib_verts : 0u;
    indirect.draw_ribbon_add[1] = r_add;
    indirect.draw_ribbon_add[2] = 0u;
    indirect.draw_ribbon_add[3] = 0u;

    indirect.draw_ribbon_alpha[0] = r_alpha > 0u ? rib_verts : 0u;
    indirect.draw_ribbon_alpha[1] = r_alpha;
    indirect.draw_ribbon_alpha[2] = 0u;
    indirect.draw_ribbon_alpha[3] = 0u;

    indirect.draw_liquid[0] = n_liquid > 0u ? 6u : 0u;
    indirect.draw_liquid[1] = n_liquid;
    indirect.draw_liquid[2] = 0u;
    indirect.draw_liquid[3] = 0u;

    telemetry.alive_count        = next_alive;
    telemetry.dead_count         = uint(max(ctr.dead_count, 0));
    telemetry.sprite_add_drawn   = n_add;
    telemetry.sprite_alpha_drawn = n_alpha;
    telemetry.smoke_drawn        = n_smoke;
    telemetry.sub_spawns         = min(ctr.sub_spawn_count, VFX_MAX_SPAWN_REQS);
    telemetry.collisions         = ctr.telemetry_collisions;
    telemetry.p2p_pairs          = ctr.telemetry_p2p_pairs;
    telemetry.hash_overflows     = ctr.telemetry_hash_overflows;
    telemetry.contact_count      = min(ctr.contact_count, VFX_MAX_CONTACTS);
    telemetry.active_ribbons     = r_add + r_alpha;
    telemetry.hash_inserts       = ctr.telemetry_hash_inserts;
}
