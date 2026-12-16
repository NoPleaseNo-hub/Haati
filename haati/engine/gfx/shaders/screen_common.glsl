// Shared view-space depth unprojection and edge-aware normal reconstruction.
// Include AFTER declaring `u_depth` (sampler2D) and `u_inv_proj` (mat4).
// Uses `SCREEN_FULL_DIM` / `SCREEN_INV_DIM` macros (defaulting to `full_size.xy` / `full_size.zw`).

#ifndef SCREEN_FULL_DIM
#define SCREEN_FULL_DIM full_size.xy
#endif
#ifndef SCREEN_INV_DIM
#define SCREEN_INV_DIM full_size.zw
#endif

float view_z_from_depth(float raw_d) {
    float w_den = u_inv_proj[2][3] * raw_d + u_inv_proj[3][3];
    float inv_w = 1.0 / (abs(w_den) > 1e-6 ? w_den : 1e-6);
    return (u_inv_proj[2][2] * raw_d + u_inv_proj[3][2]) * inv_w;
}

vec3 view_pos_fast(vec2 tex_uv, float raw_d) {
    vec2 ndc_xy = vec2(tex_uv.x * 2.0 - 1.0, 1.0 - tex_uv.y * 2.0);
    float w_den = u_inv_proj[2][3] * raw_d + u_inv_proj[3][3];
    float inv_w = 1.0 / (abs(w_den) > 1e-6 ? w_den : 1e-6);
    return vec3(
        (u_inv_proj[0][0] * ndc_xy.x + u_inv_proj[2][0] * raw_d + u_inv_proj[3][0]) * inv_w,
        (u_inv_proj[1][1] * ndc_xy.y + u_inv_proj[2][1] * raw_d + u_inv_proj[3][1]) * inv_w,
        (u_inv_proj[2][2] * raw_d + u_inv_proj[3][2]) * inv_w
    );
}

vec3 view_pos_at_px(vec2 px_i, out float raw_d) {
    vec2 dim = SCREEN_FULL_DIM;
    vec2 clamped = clamp(px_i, vec2(0.0), max(dim - vec2(1.0), vec2(0.0)));
    vec2 tex_uv = (clamped + vec2(0.5)) * SCREEN_INV_DIM;
    raw_d = texture(u_depth, tex_uv).r;
    return view_pos_fast(tex_uv, raw_d);
}

vec3 reconstruct_view_normal_ex(vec2 center_px, vec3 P, out bool silhouette_edge) {
    vec2 dim = SCREEN_FULL_DIM;
    float dr, dl, dt, db;
    vec3 Pr = view_pos_at_px(center_px + vec2( 1.0,  0.0), dr);
    vec3 Pl = view_pos_at_px(center_px + vec2(-1.0,  0.0), dl);
    vec3 Pt = view_pos_at_px(center_px + vec2( 0.0, -1.0), dt);
    vec3 Pb = view_pos_at_px(center_px + vec2( 0.0,  1.0), db);

    float dz_x = (center_px.x <= 0.5) ? abs(Pr.z - P.z)
               : ((center_px.x >= dim.x - 1.5) ? abs(P.z - Pl.z)
               : min(abs(Pr.z - P.z), abs(P.z - Pl.z)));
    float dz_y = (center_px.y <= 0.5) ? abs(Pb.z - P.z)
               : ((center_px.y >= dim.y - 1.5) ? abs(P.z - Pt.z)
               : min(abs(Pb.z - P.z), abs(P.z - Pt.z)));
    float sil_thresh = max(0.08, abs(P.z) * 0.025);
    silhouette_edge = (dz_x > sil_thresh || dz_y > sil_thresh);

    vec3 dx = (center_px.x <= 0.5) ? (Pr - P)
            : ((center_px.x >= dim.x - 1.5) ? (P - Pl)
            : ((abs(Pr.z - P.z) < abs(P.z - Pl.z)) ? (Pr - P) : (P - Pl)));
    vec3 dy = (center_px.y <= 0.5) ? (Pb - P)
            : ((center_px.y >= dim.y - 1.5) ? (P - Pt)
            : ((abs(Pb.z - P.z) < abs(P.z - Pt.z)) ? (Pb - P) : (P - Pt)));
    float lx2 = dot(dx, dx);
    float ly2 = dot(dy, dy);
    float p2  = dot(P, P);
    vec3 fallback_n = (p2 > 1e-12) ? (-P * inversesqrt(p2)) : vec3(0.0, 0.0, 1.0);
    if (lx2 <= 1e-28 || ly2 <= 1e-28) return fallback_n;
    vec3 n = cross(dx * inversesqrt(lx2), dy * inversesqrt(ly2));
    float len2 = dot(n, n);
    if (len2 <= 1e-8) return fallback_n;
    n *= inversesqrt(len2);
    if (dot(n, P) > 0.0) n = -n;
    return n;
}

vec3 reconstruct_view_normal(vec2 center_px, vec3 P) {
    bool _unused_sil;
    return reconstruct_view_normal_ex(center_px, P, _unused_sil);
}
