// Shared constants, packed data structs, hash helpers, curl noise, and
// 2-cascade World SDF sampling + gradient normal evaluation for Haati GPU VFX.

#define VFX_MAX_PARTICLES       262144u
#define VFX_MAX_EMITTERS        256u
#define VFX_MAX_RIBBONS         1024u
#define VFX_RIBBON_HISTORY      64u
#define VFX_HASH_BUCKETS        65536u
#define VFX_HASH_SLOTS          16u
#define VFX_MAX_CONTACTS        1024u
#define VFX_MAX_SPAWN_REQS      4096u
#define VFX_HASH_CELL_SIZE      1.15

// Modes stored inside emitter parameters
#define VFX_SDF_NONE   0
#define VFX_SDF_BOUNCE 1
#define VFX_SDF_SLIDE  2
#define VFX_SDF_STICK  3
#define VFX_SDF_KILL   4

#define VFX_P2P_NONE       0
#define VFX_P2P_BOIDS      1
#define VFX_P2P_FLUID      2
#define VFX_P2P_HEAT_SMOKE 3
#define VFX_P2P_CHAIN      4

#define VFX_RENDER_SPRITE  0
#define VFX_RENDER_SMOKE   1
#define VFX_RENDER_RIBBON  2
#define VFX_RENDER_FLAME   3
#define VFX_RENDER_DROPLET 4
#define VFX_RENDER_LIQUID  5

#define VFX_BLEND_ADDITIVE 0
#define VFX_BLEND_ALPHA    1

// Particle metadata bit packing (inside meta):
//   bits  0..9  : emitter_idx (0..1023)
//   bits 10..12 : render_mode (0..7: Sprite, Smoke, Ribbon, Flame, Droplet)
//   bit  13     : blend_mode  (0 = Additive, 1 = Alpha/Premultiplied)
//   bits 16..23 : bounces     (0..255)
uint vfx_pack_meta(uint emitter_idx, uint render_mode, uint blend_mode, uint bounces) {
    return (emitter_idx & 0x3FFu)
         | ((render_mode & 0x7u) << 10u)
         | ((blend_mode & 0x1u) << 13u)
         | ((bounces & 0xFFu) << 16u);
}

uint vfx_meta_emitter(uint m)     { return m & 0x3FFu; }
uint vfx_meta_render_mode(uint m) { return (m >> 10u) & 0x7u; }
uint vfx_meta_blend_mode(uint m)  { return (m >> 13u) & 0x1u; }
uint vfx_meta_bounces(uint m)     { return (m >> 16u) & 0xFFu; }
uint vfx_meta_with_bounces(uint m, uint b) { return (m & 0xFF00FFFFu) | ((b & 0xFFu) << 16u); }

// 64 bytes per particle (single cache line AoS — zero FTZ bit-packing through floats!)
struct GpuParticle {
    vec4  pos_age;  // xyz = world position, w = age (<0 means dead)
    vec4  vel_life; // xyz = velocity, w = max_life
    vec4  col;      // rgba linear HDR color
    float size;     // world billboard / ribbon size
    uint  rot_slot; // floatBitsToUint(rot_rad) for sprite/smoke; raw uint ribbon_slot for ribbons
    float heat;     // thermal energy
    uint  meta;     // raw uint vfx_pack_meta(...)
};

// 224 bytes (14 x vec4) per emitter
struct GpuVfxEmitter {
    vec4  pos_radius;    // xyz = world pos, w = spawn sphere/disk radius
    vec4  dir_spread;    // xyz = normalized direction, w = cone spread rad
    vec4  vel_life;      // x = speed_min, y = speed_max, z = life_min, w = life_max
    vec4  size_rot;      // x = size_start, y = size_end, z = vel_stretch, w = ang_vel
    vec4  color_start;   // rgba HDR
    vec4  color_end;     // rgba HDR
    vec4  physics;       // x = gravity, y = drag, z = restitution, w = friction
    vec4  turbulence;    // x = curl_amp, y = curl_freq, z = wind_mult, w = heat_emit
    vec4  sdf_params;    // x = sdf_mode, y = radius, z = report_contact (>0.5), w = max_contacts_flag
    vec4  p2p_params;    // x = p2p_mode, y = neighbor_radius, z = sep_or_repel, w = align_or_absorb
    vec4  p2p_extra;     // x = coh_or_buoyancy, y = max_neighbors, z = sub_emit_idx (<0 none), w = sub_emit_count
    vec4  render_params; // x = render_mode, y = blend_mode, z = ribbon_w_or_density, w = ribbon_slot (<0 none)
    vec4  attractor_pos; // xyz = attractor world pos, w = strength (0 off, >0 pull, <0 push)
    uvec4 flags;         // x = active (0/1), y = emitter_id, z = flags_bits, w = reserved
};

// 64 bytes per spawn request (CPU burst/rate or GPU sub-spawn)
struct GpuVfxSpawnReq {
    vec4  pos_speed;    // xyz = pos, w = speed override (<0 uses emitter speed)
    vec3  dir;          // direction (len<=0 uses emitter cone)
    uint  count;        // raw uint particle count (FTZ-safe)
    vec4  col_override; // rgba (a < 0 uses emitter color_start)
    uvec4 meta;         // x = emitter_idx, y = seed_offset, z = floatBitsToUint(heat_init), w = spawn_kind
};

// 32 bytes per async contact event
struct GpuVfxContact {
    vec4 pos_speed;   // xyz = world impact point, w = impact speed
    vec3 normal;      // xyz = world surface normal
    uint emitter_idx; // raw uint emitter index (FTZ-safe)
};

// 32 bytes per ribbon trail ring node
struct GpuVfxRibbonNode {
    vec4 pos_width; // xyz = world position, w = ribbon half-width
    vec4 col_age;   // rgb = HDR color, w = creation time_sec
};

// 20544 bytes global atomic counters, lock-free ribbon ownership & ribbon rings
struct GpuVfxCounters {
    uint alive_count;
    uint next_alive_count;
    int  dead_count;
    uint alive_parity;

    uint draw_sprite_add;
    uint draw_sprite_alpha;
    uint draw_smoke_alpha;
    uint ribbon_add_count;

    uint ribbon_alpha_count;
    uint sub_spawn_count;
    uint contact_count;
    uint telemetry_collisions;

    uint telemetry_p2p_pairs;
    uint telemetry_hash_overflows;
    uint telemetry_hash_inserts;
    uint draw_liquid;

    uint ribbon_add_list[VFX_MAX_RIBBONS];
    uint ribbon_alpha_list[VFX_MAX_RIBBONS];
    uint ribbon_head[VFX_MAX_RIBBONS];
    uint ribbon_len[VFX_MAX_RIBBONS];
    uint ribbon_owner[VFX_MAX_RIBBONS];
};

// 128 bytes indirect compute + draw command block (never bound when consumed as INDIRECT)
struct GpuVfxIndirect {
    uint disp_sim[4];
    uint disp_sub[4];
    uint draw_sprite_add[4];
    uint draw_sprite_alpha[4];
    uint draw_smoke_alpha[4];
    uint draw_ribbon_add[4];
    uint draw_ribbon_alpha[4];
    uint draw_liquid[4];
};

// 48 bytes compact telemetry download struct
struct GpuVfxTelemetry {
    uint alive_count;
    uint dead_count;
    uint sprite_add_drawn;
    uint sprite_alpha_drawn;
    uint smoke_drawn;
    uint sub_spawns;
    uint collisions;
    uint p2p_pairs;
    uint hash_overflows;
    uint contact_count;
    uint active_ribbons;
    uint hash_inserts;
};

// Fast PCG / spatial hashes
uint vfx_hash_u32(uint x) {
    x = ((x >> 16u) ^ x) * 0x45d9f3bu;
    x = ((x >> 16u) ^ x) * 0x45d9f3bu;
    x = (x >> 16u) ^ x;
    return x;
}

float vfx_rand01(inout uint state) {
    state = vfx_hash_u32(state + 0x9E3779B9u);
    return float(state & 0x00FFFFFFu) / 16777216.0;
}

vec3 vfx_rand_unit_vec(inout uint state) {
    float z = vfx_rand01(state) * 2.0 - 1.0;
    float a = vfx_rand01(state) * 6.2831853;
    float r = sqrt(max(1.0 - z * z, 0.0));
    return vec3(r * cos(a), r * sin(a), z);
}

vec3 vfx_rand_cone(vec3 dir, float spread_rad, inout uint state) {
    vec3 d = length(dir) > 1e-4 ? normalize(dir) : vec3(0.0, 1.0, 0.0);
    if (spread_rad <= 1e-4) return d;
    vec3 up = abs(d.y) < 0.99 ? vec3(0.0, 1.0, 0.0) : vec3(1.0, 0.0, 0.0);
    vec3 t = normalize(cross(up, d));
    vec3 b = cross(d, t);
    float cos_max = cos(min(spread_rad, 3.14159));
    float cos_t = mix(cos_max, 1.0, vfx_rand01(state));
    float sin_t = sqrt(max(1.0 - cos_t * cos_t, 0.0));
    float phi = vfx_rand01(state) * 6.2831853;
    return normalize(t * (sin_t * cos(phi)) + b * (sin_t * sin(phi)) + d * cos_t);
}

uint vfx_spatial_cell_hash(ivec3 c) {
    uint h = uint(c.x) * 73856093u ^ uint(c.y) * 19349663u ^ uint(c.z) * 83492791u;
    return h & (VFX_HASH_BUCKETS - 1u);
}

// True analytical divergence-free curl turbulence: F = curl(Psi), so div(F) == 0 identically everywhere.
// Vector potential Psi = (sin(a*y)*cos(b*z), sin(c*z)*cos(d*x), sin(e*x)*cos(f*y)) + harmonic octave.
vec3 vfx_curl_noise(vec3 p, float t) {
    vec3 q = p + vec3(t * 0.37, -t * 0.23, t * 0.19);
    // Octave 1 partial derivatives of Psi:
    float dPsiz_dy = -1.2 * sin(1.8 * q.x + 0.6 * t) * sin(1.2 * q.y);
    float dPsiy_dz =  1.5 * cos(1.5 * q.z - 0.4 * t) * cos(1.6 * q.x);
    float dPsix_dz = -1.7 * sin(1.3 * q.y + 0.5 * t) * sin(1.7 * q.z);
    float dPsiz_dx =  1.8 * cos(1.8 * q.x + 0.6 * t) * cos(1.2 * q.y);
    float dPsiy_dx = -1.6 * sin(1.5 * q.z - 0.4 * t) * sin(1.6 * q.x);
    float dPsix_dy =  1.3 * cos(1.3 * q.y + 0.5 * t) * cos(1.7 * q.z);

    vec3 f1 = vec3(dPsiz_dy - dPsiy_dz, dPsix_dz - dPsiz_dx, dPsiy_dx - dPsix_dy);

    // Octave 2 (scaled harmonic vector potential):
    vec3 q2 = q * 2.13 + vec3(1.7, 3.1, 5.3);
    float d2z_dy = -sin(q2.x) * sin(q2.y);
    float d2y_dz =  cos(q2.z) * cos(q2.x);
    float d2x_dz = -sin(q2.y) * sin(q2.z);
    float d2z_dx =  cos(q2.x) * cos(q2.y);
    float d2y_dx = -sin(q2.z) * sin(q2.x);
    float d2x_dy =  cos(q2.y) * cos(q2.z);

    vec3 f2 = vec3(d2z_dy - d2y_dz, d2x_dz - d2z_dx, d2y_dx - d2x_dy) * (0.45 * 2.13);
    return (f1 + f2) * 0.45;
}

// Sample near/far 3D World SDF given explicitly bound sampler3D volumes & uniform vec4s
float vfx_sample_sdf(
    sampler3D sdf_near,
    sampler3D sdf_far,
    vec4 sdf_info,
    vec4 near_origin_step,
    vec4 far_origin_step,
    vec3 world_pos
) {
    if (sdf_info.x <= 0.5) return 100.0;
    vec3 nuvw = (world_pos - near_origin_step.xyz) * sdf_info.z;
    if (all(greaterThan(nuvw, vec3(0.02))) && all(lessThan(nuvw, vec3(0.98)))) {
        float dn = textureLod(sdf_near, nuvw, 0.0).r;
        float margin = min(min(nuvw.x, 1.0 - nuvw.x), min(min(nuvw.y, 1.0 - nuvw.y), min(nuvw.z, 1.0 - nuvw.z)));
        if (margin < 0.08) {
            vec3 fuvw = (world_pos - far_origin_step.xyz) * sdf_info.w;
            if (all(greaterThan(fuvw, vec3(0.01))) && all(lessThan(fuvw, vec3(0.99)))) {
                float df = textureLod(sdf_far, fuvw, 0.0).r;
                return mix(df, dn, smoothstep(0.02, 0.08, margin));
            }
        }
        return dn;
    }
    vec3 fuvw = (world_pos - far_origin_step.xyz) * sdf_info.w;
    if (all(greaterThan(fuvw, vec3(0.01))) && all(lessThan(fuvw, vec3(0.99)))) {
        return textureLod(sdf_far, fuvw, 0.0).r;
    }
    return 100.0;
}

// 4-tap tetrahedral central gradient normal (fast & isotropic)
vec3 vfx_sdf_normal(
    sampler3D sdf_near,
    sampler3D sdf_far,
    vec4 sdf_info,
    vec4 near_origin_step,
    vec4 far_origin_step,
    vec3 p
) {
    float h = max(near_origin_step.w * 0.65, 0.08);
    vec3 k0 = vec3( 1.0, -1.0, -1.0);
    vec3 k1 = vec3(-1.0, -1.0,  1.0);
    vec3 k2 = vec3(-1.0,  1.0, -1.0);
    vec3 k3 = vec3( 1.0,  1.0,  1.0);
    vec3 g = k0 * vfx_sample_sdf(sdf_near, sdf_far, sdf_info, near_origin_step, far_origin_step, p + k0 * h)
           + k1 * vfx_sample_sdf(sdf_near, sdf_far, sdf_info, near_origin_step, far_origin_step, p + k1 * h)
           + k2 * vfx_sample_sdf(sdf_near, sdf_far, sdf_info, near_origin_step, far_origin_step, p + k2 * h)
           + k3 * vfx_sample_sdf(sdf_near, sdf_far, sdf_info, near_origin_step, far_origin_step, p + k3 * h);
    float len = length(g);
    return len > 1e-5 ? (g / len) : vec3(0.0, 1.0, 0.0);
}

// Sample pre-baked 3D Radiance volume (near/far cascades) for self-illuminated volumetric smoke
vec3 vfx_sample_radiance(
    sampler3D rad_near,
    sampler3D rad_far,
    vec4 sdf_info,
    vec4 near_origin_step,
    vec4 far_origin_step,
    vec3 world_pos
) {
    if (sdf_info.x <= 0.5) return vec3(0.0);
    vec3 nuvw = (world_pos - near_origin_step.xyz) * sdf_info.z;
    if (all(greaterThan(nuvw, vec3(0.02))) && all(lessThan(nuvw, vec3(0.98)))) {
        return textureLod(rad_near, nuvw, 0.0).rgb;
    }
    vec3 fuvw = (world_pos - far_origin_step.xyz) * sdf_info.w;
    if (all(greaterThan(fuvw, vec3(0.01))) && all(lessThan(fuvw, vec3(0.99)))) {
        return textureLod(rad_far, fuvw, 0.0).rgb;
    }
    return vec3(0.0);
}
