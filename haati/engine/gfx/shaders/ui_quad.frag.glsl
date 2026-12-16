// Direct-sRGB UI overlay fragment shader (rendered after PostFX onto the LDR swapchain/target).
// Avoids HDR bloom, tonemap, RCAS sharpening, and double-gamma on HUD panels & sprites.
#version 450

layout(location = 0) in vec2 frag_uv;
layout(location = 1) in vec4 frag_color;

layout(set = 2, binding = 0) uniform sampler2D tex;

layout(location = 0) out vec4 out_color;

void main() {
    out_color = texture(tex, frag_uv) * frag_color;
}
