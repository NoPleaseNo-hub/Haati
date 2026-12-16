package core

import "core:math"

// Fast IEC sRGB -> linear approximation (Chilliant cubic on [0, 1]; max error < 0.001, ~10x faster than math.pow).
// For HDR values > 1.0, falls back to pow(x, 2.2) to prevent cubic overshoot.
srgb_to_linear_f32 :: #force_inline proc "contextless" (c: f32) -> f32 {
	x := max(c, f32(0.0))
	if x > 1.0 do return math.pow(x, f32(2.2))
	return x * (x * (x * 0.305306011 + 0.682171111) + 0.012522878)
}

srgb_to_linear_rgb :: #force_inline proc "contextless" (c: [3]f32) -> [3]f32 {
	return {srgb_to_linear_f32(c.x), srgb_to_linear_f32(c.y), srgb_to_linear_f32(c.z)}
}
