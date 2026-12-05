package core

// Fast IEC sRGB -> linear approximation (Chilliant cubic; max error < 0.001, ~10x faster than math.pow).
srgb_to_linear_f32 :: #force_inline proc "contextless" (c: f32) -> f32 {
	x := max(c, f32(0.0))
	return x * (x * (x * 0.305306011 + 0.682171111) + 0.012522878)
}

srgb_to_linear_rgb :: #force_inline proc "contextless" (c: [3]f32) -> [3]f32 {
	return {srgb_to_linear_f32(c.x), srgb_to_linear_f32(c.y), srgb_to_linear_f32(c.z)}
}
