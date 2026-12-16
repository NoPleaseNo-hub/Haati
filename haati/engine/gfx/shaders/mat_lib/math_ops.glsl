// =============================================================================
// HAATI MATERIAL FUNCTION LIBRARY — MATH & COLOR OPS (`mat_lib/math_ops.glsl`)
// =============================================================================
// Auto-discovered by Shader Studio V2 (`glsl_catalog.odin`). Add any GLSL
// function with `/// @mat_node` metadata and it instantly becomes a typed node!

#ifndef HAATI_MAT_LIB_MATH_OPS_GLSL
#define HAATI_MAT_LIB_MATH_OPS_GLSL

/// @mat_node category="Math" desc="Add two RGB colors or vectors" default(a=0,0,0) default(b=0,0,0)
vec3 mat_add3(vec3 a, vec3 b) {
    return a + b;
}

/// @mat_node category="Math" desc="Subtract B from A" default(a=1,1,1) default(b=0,0,0)
vec3 mat_sub3(vec3 a, vec3 b) {
    return a - b;
}

/// @mat_node category="Math" desc="Multiply two RGB colors or vectors" default(a=1,1,1) default(b=1,1,1)
vec3 mat_mul3(vec3 a, vec3 b) {
    return a * b;
}

/// @mat_node category="Math" desc="Sign-preserving safe divide A / B" default(a=1,1,1) default(b=1,1,1)
vec3 mat_div3(vec3 a, vec3 b) {
    vec3 s = mix(vec3(-1.0), vec3(1.0), step(vec3(0.0), b));
    return a / (s * max(abs(b), vec3(1e-4)));
}

/// @mat_node category="Math" desc="Scale RGB vector by scalar" default(v=1,1,1) default(s=1.0)
vec3 mat_scale3(vec3 v, float s) {
    return v * s;
}

/// @mat_node category="Math" desc="Linear interpolation between A and B by T" default(a=0,0,0) default(b=1,1,1) default(t=0.5) range(t=0..1)
vec3 mat_lerp3(vec3 a, vec3 b, float t) {
    return mix(a, b, clamp(t, 0.0, 1.0));
}

/// @mat_node category="Math" desc="Scalar linear interpolation between A and B" default(a=0.0) default(b=1.0) default(t=0.5) range(t=0..1)
float mat_lerp(float a, float b, float t) {
    return mix(a, b, clamp(t, 0.0, 1.0));
}

/// @mat_node category="Math" desc="Remap value from [in_min..in_max] into [out_min..out_max]" default(v=0.5) default(in_min=0.0) default(in_max=1.0) default(out_min=0.0) default(out_max=1.0)
float mat_remap(float v, float in_min, float in_max, float out_min, float out_max) {
    float denom = abs(in_max - in_min) > 1e-5 ? (in_max - in_min) : 1.0;
    float t = clamp((v - in_min) / denom, 0.0, 1.0);
    return mix(out_min, out_max, t);
}

/// @mat_node category="Math" desc="Smooth Hermite interpolation between edge0 and edge1" default(edge0=0.0) default(edge1=1.0) default(x=0.5)
float mat_smoothstep(float edge0, float edge1, float x) {
    return smoothstep(edge0, max(edge1, edge0 + 1e-5), x);
}

/// @mat_node category="Math" desc="Clamp scalar to [0..1]" default(x=0.5)
float mat_saturate(float x) {
    return clamp(x, 0.0, 1.0);
}

/// @mat_node category="Math" desc="One minus scalar (1.0 - x)" default(x=0.5) range(x=0..1)
float mat_one_minus(float x) {
    return 1.0 - x;
}

/// @mat_node category="Math" desc="Safe power pow(max(base, 1e-5), max(exp, 0.01))" default(base=0.5) default(exponent=2.0) range(exponent=0.05..16)
float mat_pow_safe(float base, float exponent) {
    return pow(max(base, 1e-5), max(exponent, 0.01));
}

/// @mat_node category="Math" desc="Safe RGB power curve" default(base=0.5,0.5,0.5) default(exponent=2.0) range(exponent=0.05..16)
vec3 mat_pow3_safe(vec3 base, float exponent) {
    return pow(max(base, vec3(1e-5)), vec3(max(exponent, 0.01)));
}

/// @mat_node category="Math" desc="Dot product of two 3D vectors" default(a=0,1,0) default(b=0,1,0)
float mat_dot3(vec3 a, vec3 b) {
    return dot(a, b);
}

/// @mat_node category="Math" desc="Safe normalize of 3D vector" default(v=0,1,0)
vec3 mat_normalize3(vec3 v) {
    float l2 = dot(v, v);
    return l2 > 1e-10 ? (v * inversesqrt(l2)) : vec3(0.0, 1.0, 0.0);
}

/// @mat_node category="Color" desc="Adjust linear RGB contrast & brightness" default(col=0.5,0.5,0.5) default(contrast=1.0) default(brightness=0.0) range(contrast=0.1..4) range(brightness=-1..1)
vec3 mat_contrast_brightness(vec3 col, float contrast, float brightness) {
    return max((col - vec3(0.5)) * contrast + vec3(0.5) + vec3(brightness), vec3(0.0));
}

/// @mat_node category="Color" desc="Desaturate linear RGB toward Rec.709 luminance" default(col=1,1,1) default(amount=0.5) range(amount=0..1)
vec3 mat_desaturate(vec3 col, float amount) {
    float luma = dot(col, vec3(0.2126, 0.7152, 0.0722));
    return mix(col, vec3(luma), clamp(amount, 0.0, 1.0));
}

/// @mat_node category="Color" desc="Convert sRGB color literal to linear RGB" default(srgb=1,1,1)
vec3 mat_srgb_to_linear(vec3 srgb) {
    return pow(max(srgb, vec3(0.0)), vec3(2.2));
}

/// @mat_node category="Color" desc="Pack 3 scalars into vec3" default(x=0.0) default(y=0.0) default(z=0.0)
vec3 mat_make_vec3(float x, float y, float z) {
    return vec3(x, y, z);
}

/// @mat_node category="Color" desc="Pack RGB vec3 and alpha into vec4" default(rgb=1,1,1) default(a=1.0) range(a=0..1)
vec4 mat_make_vec4(vec3 rgb, float a) {
    return vec4(rgb, a);
}

#endif
