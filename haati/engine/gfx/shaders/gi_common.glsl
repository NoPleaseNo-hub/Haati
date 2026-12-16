// Shared GI math, octahedral encoding, orthonormal basis, and finite HDR sanitization
// for Lumen Screen-Probe, Cascaded SDFGI, and Composite Tonemap shaders.

int pos_mod(int a, int n) {
    int m = a % n;
    return m < 0 ? (m + n) : m;
}

vec2 oct_sign_nz(vec2 v) {
    return vec2(v.x >= 0.0 ? 1.0 : -1.0, v.y >= 0.0 ? 1.0 : -1.0);
}

vec2 oct_encode(vec3 n) {
    float l1 = abs(n.x) + abs(n.y) + abs(n.z);
    vec2 p = n.xy / max(l1, 1e-6);
    if (n.z < 0.0) {
        p = (vec2(1.0) - abs(p.yx)) * oct_sign_nz(p);
    }
    return p;
}

vec2 hemi_oct_encode(vec3 v) {
    vec3 p = v / max(abs(v.x) + abs(v.y) + abs(v.z), 1e-6);
    return vec2(p.x + p.y, p.x - p.y);
}

vec3 hemi_oct_decode(vec2 e) {
    vec2 t = vec2(e.x + e.y, e.x - e.y) * 0.5;
    vec3 v = vec3(t.x, t.y, 1.0 - abs(t.x) - abs(t.y));
    return normalize(v);
}

// Branchless orthonormal basis (Duff et al. 2017) shared identically by trace & filter passes.
void build_onb(vec3 n, out vec3 b1, out vec3 b2) {
    float s = (n.z >= 0.0) ? 1.0 : -1.0;
    float a = -1.0 / (s + n.z);
    float b = n.x * n.y * a;
    b1 = vec3(1.0 + s * n.x * n.x * a, s * b, -s * n.x);
    b2 = vec3(b, s + n.y * n.y * a, -n.y);
}

vec3 sanitize_hdr(vec3 c) {
    vec3 r = vec3(
        (isnan(c.x) || isinf(c.x)) ? 0.0 : c.x,
        (isnan(c.y) || isinf(c.y)) ? 0.0 : c.y,
        (isnan(c.z) || isinf(c.z)) ? 0.0 : c.z
    );
    return clamp(r, vec3(0.0), vec3(65000.0));
}
