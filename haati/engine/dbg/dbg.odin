package dbg

// =============================================================================
// TIMED WORLD-SPACE DEBUG DRAW API (`import "haati:engine/dbg"`)
// =============================================================================
// Slim L0 gameplay facade for `.Game`-channel timed debug wireframe primitives
// visible in both Scene and Game views (`duration == 0` lasts 1 frame).

import hot "haati:engine/hot_api"

draw_line_api :: #force_inline proc "c" (api: ^hot.Engine_Hot_API, a, b: [3]f32, color: [4]f32 = {0, 1, 0, 1}, duration: f32 = 0) {
	if api != nil && api.debug_draw_line != nil do api.debug_draw_line(a, b, color, duration)
}
draw_line_ctx :: #force_inline proc(a, b: [3]f32, color: [4]f32 = {0, 1, 0, 1}, duration: f32 = 0) {
	draw_line_api(hot.current_api(), a, b, color, duration)
}
// Draws a world-space debug line segment visible in Scene & Game views (`duration == 0` lasts 1 frame).
draw_line :: proc{draw_line_api, draw_line_ctx}

draw_ray_api :: #force_inline proc "c" (api: ^hot.Engine_Hot_API, origin, dir: [3]f32, length: f32 = 1.0, color: [4]f32 = {1, 0.85, 0, 1}, duration: f32 = 0) {
	if api != nil && api.debug_draw_ray != nil do api.debug_draw_ray(origin, dir, length, color, duration)
}
draw_ray_ctx :: #force_inline proc(origin, dir: [3]f32, length: f32 = 1.0, color: [4]f32 = {1, 0.85, 0, 1}, duration: f32 = 0) {
	draw_ray_api(hot.current_api(), origin, dir, length, color, duration)
}
// Draws a world-space debug arrow from `origin` along `dir * length` (ideal for visualizing traces & normals).
draw_ray :: proc{draw_ray_api, draw_ray_ctx}

draw_sphere_api :: #force_inline proc "c" (api: ^hot.Engine_Hot_API, center: [3]f32, radius: f32, color: [4]f32 = {0, 0.85, 1, 1}, duration: f32 = 0) {
	if api != nil && api.debug_draw_sphere != nil do api.debug_draw_sphere(center, radius, color, duration)
}
draw_sphere_ctx :: #force_inline proc(center: [3]f32, radius: f32, color: [4]f32 = {0, 0.85, 1, 1}, duration: f32 = 0) {
	draw_sphere_api(hot.current_api(), center, radius, color, duration)
}
// Draws a wireframe debug sphere at `center` with `radius` in Scene & Game views.
draw_sphere :: proc{draw_sphere_api, draw_sphere_ctx}

draw_box_api :: #force_inline proc "c" (api: ^hot.Engine_Hot_API, center, size: [3]f32, color: [4]f32 = {1, 0.5, 0, 1}, duration: f32 = 0) {
	if api != nil && api.debug_draw_box != nil do api.debug_draw_box(center, size, color, duration)
}
draw_box_ctx :: #force_inline proc(center, size: [3]f32, color: [4]f32 = {1, 0.5, 0, 1}, duration: f32 = 0) {
	draw_box_api(hot.current_api(), center, size, color, duration)
}
// Draws a wireframe debug box at `center` with full extents `size` in Scene & Game views.
draw_box :: proc{draw_box_api, draw_box_ctx}

draw_capsule_api :: #force_inline proc "c" (api: ^hot.Engine_Hot_API, a, b: [3]f32, radius: f32, color: [4]f32 = {0.8, 0.4, 1, 1}, duration: f32 = 0) {
	if api != nil && api.debug_draw_capsule != nil do api.debug_draw_capsule(a, b, radius, color, duration)
}
draw_capsule_ctx :: #force_inline proc(a, b: [3]f32, radius: f32, color: [4]f32 = {0.8, 0.4, 1, 1}, duration: f32 = 0) {
	draw_capsule_api(hot.current_api(), a, b, radius, color, duration)
}
// Draws a wireframe debug capsule spanning `[a, b]` with `radius` in Scene & Game views.
draw_capsule :: proc{draw_capsule_api, draw_capsule_ctx}
