// Candidate 1 (Pass 2): UE5 Hit-Distance Parallax-Corrected 3x3 Spatial Screen-Probe Filter + Upper-Hemisphere L1 SH Projection
#version 450

layout(local_size_x = 8, local_size_y = 8, local_size_z = 1) in;

layout(set = 0, binding = 0) uniform sampler2D u_sp_pos;
layout(set = 0, binding = 1) uniform sampler2D u_sp_norm;
layout(set = 0, binding = 2) uniform sampler2D u_sp_rad;

layout(set = 1, binding = 0, rgba16f) uniform writeonly image2D u_sp_sh_out;

layout(set = 2, binding = 0) uniform LumenSPFilterUBO {
    vec4 sp_dims; // x = sp_cols, y = sp_rows (per layer), z = total_rows, w = unused
};

shared vec3  s_p_self;
shared vec3  s_n_self;
shared vec3  s_T_self;
shared vec3  s_B_self;
shared float s_valid_self;
shared float s_depth_m;
shared vec3  s_rad[64];
shared vec3  s_dir[64];
shared float s_cos_w[64];

#include "gi_common.glsl"

void main() {
    ivec2 probe_xy = ivec2(gl_WorkGroupID.xy);
    ivec2 local_xy = ivec2(gl_LocalInvocationID.xy);
    int tid = local_xy.y * 8 + local_xy.x;

    int sp_cols  = max(int(sp_dims.x + 0.5), 1);
    int sp_rows  = max(int(sp_dims.y + 0.5), 1);
    int layer    = (probe_xy.y >= sp_rows) ? 1 : 0;
    ivec2 tile_xy = ivec2(probe_xy.x, probe_xy.y - layer * sp_rows);
    ivec2 max_tile = max(ivec2(sp_cols, sp_rows) - ivec2(1), ivec2(0));

    if (tid == 0) {
        vec4 p4 = texelFetch(u_sp_pos, probe_xy, 0);
        vec4 n4 = texelFetch(u_sp_norm, probe_xy, 0);
        s_p_self = p4.xyz;
        float n4_l2 = dot(n4.xyz, n4.xyz);
        s_n_self = (n4.w > 0.5 && n4_l2 > 1e-8) ? (n4.xyz * inversesqrt(n4_l2)) : vec3(0.0, 1.0, 0.0);
        s_valid_self = (p4.w >= 0.0 && n4.w > 0.5) ? 1.0 : 0.0;
        s_depth_m = max(abs(p4.w) * 100.0, 0.25);
        build_onb(s_n_self, s_T_self, s_B_self);
    }
    barrier();

    if (s_valid_self < 0.5) {
        if (tid < 3) {
            imageStore(u_sp_sh_out, ivec2(probe_xy.x * 3 + tid, probe_xy.y), vec4(0.0));
        }
        return;
    }

    vec2 oct_uv = ((vec2(local_xy) + vec2(0.5)) / 8.0) * 2.0 - vec2(1.0);
    vec3 rd_loc = hemi_oct_decode(oct_uv);
    vec3 rd_world = normalize(s_T_self * rd_loc.x + s_B_self * rd_loc.y + s_n_self * rd_loc.z);

    vec4 self_r = texelFetch(u_sp_rad, probe_xy * 8 + local_xy, 0);
    bool self_ok = self_r.a > 1e-3 && !isnan(self_r.a) && !isinf(self_r.a);
    vec3 self_rgb = (any(isnan(self_r.rgb)) || any(isinf(self_r.rgb))) ? vec3(0.0) : max(self_r.rgb, vec3(0.0));
    vec3 acc = self_ok ? self_rgb : vec3(0.0);
    float w_sum = self_ok ? 1.0 : 0.0;
    float self_dist = self_ok ? self_r.a : 4.0;
    vec3 H_self = s_p_self + rd_world * max(self_dist, 0.20);

    float max_plane_d = clamp(s_depth_m * 0.05, 0.12, 0.20);

    // 3x3 Hit-Distance Parallax-Corrected Probe Spatial Filter (UE5 ScreenProbeFilter)
    for (int oy = -1; oy <= 1; ++oy) {
        for (int ox = -1; ox <= 1; ++ox) {
            if (ox == 0 && oy == 0) continue;
            ivec2 nt = clamp(tile_xy + ivec2(ox, oy), ivec2(0), max_tile);
            if (nt == tile_xy) continue;

            // Pick best matching layer (Layer 0 first, fallback to Layer 1 adaptive probe)
            ivec2 nb_probe = ivec2(-1);
            vec4 np4 = vec4(0.0);
            vec4 nn4 = vec4(0.0);
            float pd = 0.0;
            float nd = 0.0;
            for (int l = 0; l < 2; ++l) {
                ivec2 cand_rc = ivec2(nt.x, nt.y + l * sp_rows);
                vec4 cp4 = texelFetch(u_sp_pos, cand_rc, 0);
                vec4 cn4 = texelFetch(u_sp_norm, cand_rc, 0);
                if (cp4.w < 0.0 || cn4.w < 0.5) continue;
                float cpd = abs(dot(cp4.xyz - s_p_self, s_n_self));
                if (cpd >= max_plane_d) continue;
                float cn4_l2 = dot(cn4.xyz, cn4.xyz);
                if (cn4_l2 <= 1e-8) continue;
                float cnd = dot(cn4.xyz * inversesqrt(cn4_l2), s_n_self);
                if (cnd < 0.78) continue;
                nb_probe = cand_rc;
                np4 = cp4;
                nn4 = cn4;
                pd = cpd;
                nd = cnd;
                break;
            }
            if (nb_probe.x < 0) continue;

            // Reproject world hit point to neighbor probe & reject large parallax shifts (keeps near corners crisp)
            vec3 to_h = H_self - np4.xyz;
            float d_nb = length(to_h);
            vec3 dir_nb = (d_nb > 1e-4) ? (to_h / d_nb) : rd_world;
            float cos_par = dot(dir_nb, rd_world);
            float w_par = smoothstep(0.68, 0.78, cos_par) * mix(0.20, 1.0, smoothstep(0.78, 0.96, cos_par));
            if (w_par <= 1e-3) continue;

            float nn4_l2 = dot(nn4.xyz, nn4.xyz);
            if (nn4_l2 <= 1e-8) continue;
            vec3 nb_N = nn4.xyz * inversesqrt(nn4_l2);
            vec3 nb_T, nb_B;
            build_onb(nb_N, nb_T, nb_B);
            vec3 dloc_nb = vec3(dot(dir_nb, nb_T), dot(dir_nb, nb_B), dot(dir_nb, nb_N));
            if (dloc_nb.z <= 0.02) continue;

            vec2 nb_uv = hemi_oct_encode(dloc_nb) * 0.5 + 0.5;
            ivec2 nb_bin = clamp(ivec2(floor(nb_uv * 8.0)), ivec2(0), ivec2(7));
            vec4 nr = texelFetch(u_sp_rad, nb_probe * 8 + nb_bin, 0);
            if (nr.a <= 1e-3) continue;

            float dist_diff = abs(nr.a - d_nb) / max(self_dist * 0.65, 0.75);
            // Keep a soft 0.24 coplanar spatial floor so narrow sunlit slits share smoothly across adjacent wall probes
            // instead of isolating into streaky 16x16 probe islands!
            float w_hd = max(exp(-dist_diff * dist_diff), 0.24);
            float w_sp = (ox != 0 && oy != 0) ? 0.50 : 0.78;
            float w = w_sp * (1.0 - pd / max_plane_d) * nd * w_par * w_hd;
            vec3 nr_rgb = (any(isnan(nr.rgb)) || any(isinf(nr.rgb))) ? vec3(0.0) : max(nr.rgb, vec3(0.0));
            acc += nr_rgb * w;
            w_sum += w;
        }
    }

    s_rad[tid]   = (w_sum > 1e-4) ? (acc / w_sum) : vec3(0.0);
    s_dir[tid]   = rd_world;
    s_cos_w[tid] = clamp(rd_loc.z, 0.04, 1.0);
    barrier();

    // Channels 0, 1, 2 -> R, G, B Lambertian cosine-weighted L1 SH over all 64 upper-hemisphere bins
    // (eliminates 20x grazing-horizon energy exaggeration that projected wall-parallel streaks!).
    if (tid < 3) {
        float c0 = 0.0;
        vec3  c1 = vec3(0.0);
        float w_tot = 0.0;
        for (int i = 0; i < 64; ++i) {
            float cw  = s_cos_w[i];
            float val = s_rad[i][tid];
            c0    += val * cw;
            c1    += (val * cw) * s_dir[i];
            w_tot += cw;
        }
        float inv_w = 1.0 / max(w_tot, 1e-4);
        vec4 sh = vec4(c0 * (0.5 * inv_w), c1 * (0.72 * inv_w));
        imageStore(u_sp_sh_out, ivec2(probe_xy.x * 3 + tid, probe_xy.y), sh);
    }
}
