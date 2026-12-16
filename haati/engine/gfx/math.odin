// Projection helpers for SDL_GPU's clip space: z ∈ [0,1] (Vulkan/Metal/D3D
// style). core:math/linalg's perspective is GL-style z ∈ [-1,1] — don't mix.
package gfx

import "core:math"

// fovy in radians. Right-handed, looking down -Z, depth 0 at near.
matrix4_perspective_z01 :: proc(fovy, aspect, near, far: f32) -> matrix[4, 4]f32 {
	safe_fovy := fovy
	if math.is_nan(safe_fovy) || math.is_inf(safe_fovy, 0) {
		safe_fovy = f32(math.PI * 0.25)
	}
	safe_fovy = clamp(safe_fovy, f32(0.01), f32(math.PI - 0.01))
	safe_aspect := (aspect > 1e-5 && !math.is_nan(aspect) && !math.is_inf(aspect, 0)) ? aspect : f32(1.0)
	safe_near := (near >= 1e-4 && !math.is_nan(near) && !math.is_inf(near, 0)) ? near : f32(1e-4)
	safe_far := (far > safe_near + 1e-4 && !math.is_nan(far) && !math.is_inf(far, 0)) ? far : safe_near + 1000.0
	f := 1 / math.tan(safe_fovy * 0.5)
	return matrix[4, 4]f32{
		f / safe_aspect, 0, 0, 0,
		0, f, 0, 0,
		0, 0, safe_far / (safe_near - safe_far), (safe_near * safe_far) / (safe_near - safe_far),
		0, 0, -1, 0,
	}
}

matrix4_ortho_z01 :: proc(left, right, bottom, top, near, far: f32) -> matrix[4, 4]f32 {
	dx := abs(right - left) > 1e-5 ? (right - left) : f32(1.0)
	dy := abs(top - bottom) > 1e-5 ? (top - bottom) : f32(1.0)
	dz := abs(near - far)   > 1e-5 ? (near - far)   : f32(-1.0)
	return matrix[4, 4]f32{
		2 / dx, 0, 0, -(left + right) / dx,
		0, 2 / dy, 0, -(bottom + top) / dy,
		0, 0, 1 / dz, near / dz,
		0, 0, 0, 1,
	}
}

// Screen-space pixels: origin top-left, y down — for debug text / overlays.
matrix4_ortho_pixels :: proc(width, height: f32) -> matrix[4, 4]f32 {
	return matrix4_ortho_z01(0, width, height, 0, -1, 1)
}
