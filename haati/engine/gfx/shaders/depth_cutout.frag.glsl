// Alpha-cutout fragment shader for shadow-atlas depth passes (foliage, fences, grates).
// Receives `alpha_cutoff` in `u_params.x` and material `color.a` in `u_params.y` via CutoutUBO
// so mesh vertex colors (`in_color.rgb`) never corrupt the cutout threshold.
#version 450

layout(location = 0) in vec2 frag_uv;
layout(location = 1) in vec4 frag_color;

layout(set = 2, binding = 0) uniform sampler2D tex;
layout(set = 3, binding = 0) uniform CutoutUBO {
    vec4 u_params; // x = alpha_cutoff, y = material color_alpha
};

void main() {
    float cutoff = u_params.x;
    float alpha = texture(tex, frag_uv).a * frag_color.a * u_params.y;
    if (cutoff > 0.001 && alpha < cutoff) {
        discard;
    }
}
