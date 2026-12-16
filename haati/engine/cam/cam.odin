package cam

// =============================================================================
// CAMERA & CURSOR CONTROL API (`import "haati:engine/cam"`)
// =============================================================================
// Slim L0 gameplay facade for active camera selection, FOV, trauma shake,
// screen-to-world ray projection, world-to-screen projection, and cursor lock.

import hot "haati:engine/hot_api"

active_api :: #force_inline proc "c" (api: ^hot.Engine_Hot_API) -> hot.Hot_Entity {
	if api == nil || api.cam_active == nil do return {}
	return api.cam_active()
}
active_ctx :: #force_inline proc() -> hot.Hot_Entity {
	return active_api(hot.current_api())
}
// Returns the currently active Game Camera entity handle.
active :: proc{active_api, active_ctx}

set_active_api :: #force_inline proc "c" (api: ^hot.Engine_Hot_API, target: hot.Hot_Entity) -> bool {
	if api == nil || api.cam_set_active == nil do return false
	return api.cam_set_active(target)
}
set_active_ctx :: #force_inline proc(target: hot.Hot_Entity) -> bool {
	return set_active_api(hot.current_api(), target)
}
// Switches the primary active Game Camera to `target` (must have a `Camera` component).
set_active :: proc{set_active_api, set_active_ctx}

set_fov_api :: #force_inline proc "c" (api: ^hot.Engine_Hot_API, target: hot.Hot_Entity, fov_deg: f32) {
	if api != nil && api.cam_set_fov != nil do api.cam_set_fov(target, fov_deg)
}
set_fov_ctx :: #force_inline proc(target: hot.Hot_Entity, fov_deg: f32) {
	set_fov_api(hot.current_api(), target, fov_deg)
}
// Sets vertical Field of View in degrees (`1..179`) on `target` camera (or active camera if empty).
set_fov :: proc{set_fov_api, set_fov_ctx}

get_fov_api :: #force_inline proc "c" (api: ^hot.Engine_Hot_API, target: hot.Hot_Entity) -> f32 {
	if api == nil || api.cam_get_fov == nil do return 60.0
	return api.cam_get_fov(target)
}
get_fov_ctx :: #force_inline proc(target: hot.Hot_Entity) -> f32 {
	return get_fov_api(hot.current_api(), target)
}
// Returns vertical Field of View in degrees of `target` camera (or active camera if empty).
get_fov :: proc{get_fov_api, get_fov_ctx}

add_shake_api :: #force_inline proc "c" (api: ^hot.Engine_Hot_API, trauma: f32, duration: f32 = 0.25) {
	if api != nil && api.cam_add_shake != nil do api.cam_add_shake(trauma, duration)
}
add_shake_ctx :: #force_inline proc(trauma: f32, duration: f32 = 0.25) {
	add_shake_api(hot.current_api(), trauma, duration)
}
// Adds decaying camera trauma shake (`trauma` in `0..1`, `duration` in seconds) to the active Game Camera.
add_shake :: proc{add_shake_api, add_shake_ctx}

screen_to_world_ray_api :: #force_inline proc "c" (
	api:       ^hot.Engine_Hot_API,
	screen_px: [2]f32,
) -> (origin: [3]f32, dir: [3]f32, ok: bool) {
	if api == nil || api.cam_screen_to_world_ray == nil do return {}, {0, 0, -1}, false
	ok = api.cam_screen_to_world_ray(screen_px, &origin, &dir)
	return
}
screen_to_world_ray_ctx :: #force_inline proc(screen_px: [2]f32) -> (origin: [3]f32, dir: [3]f32, ok: bool) {
	return screen_to_world_ray_api(hot.current_api(), screen_px)
}
// Unprojects viewport pixel coordinates `screen_px` through the active Game Camera into a world ray `(origin, dir)`.
screen_to_world_ray :: proc{screen_to_world_ray_api, screen_to_world_ray_ctx}

world_to_screen_api :: #force_inline proc "c" (
	api:       ^hot.Engine_Hot_API,
	world_pos: [3]f32,
) -> (screen_px: [2]f32, in_front: bool) {
	if api == nil || api.cam_world_to_screen == nil do return {}, false
	in_front = api.cam_world_to_screen(world_pos, &screen_px)
	return
}
world_to_screen_ctx :: #force_inline proc(world_pos: [3]f32) -> (screen_px: [2]f32, in_front: bool) {
	return world_to_screen_api(hot.current_api(), world_pos)
}
// Projects a 3D world position onto Game viewport pixel coordinates (`in_front == false` if behind camera).
world_to_screen :: proc{world_to_screen_api, world_to_screen_ctx}

set_cursor_locked_api :: #force_inline proc "c" (api: ^hot.Engine_Hot_API, locked: bool) {
	if api != nil && api.cam_set_cursor_locked != nil do api.cam_set_cursor_locked(locked)
}
set_cursor_locked_ctx :: #force_inline proc(locked: bool) {
	set_cursor_locked_api(hot.current_api(), locked)
}
// Locks and hides the mouse cursor for FPS/TPS look (`true`), or unlocks and shows it for menus/inventories (`false`).
set_cursor_locked :: proc{set_cursor_locked_api, set_cursor_locked_ctx}

is_cursor_locked_api :: #force_inline proc "c" (api: ^hot.Engine_Hot_API) -> bool {
	if api == nil || api.cam_is_cursor_locked == nil do return false
	return api.cam_is_cursor_locked()
}
is_cursor_locked_ctx :: #force_inline proc() -> bool {
	return is_cursor_locked_api(hot.current_api())
}
// Returns `true` when the mouse cursor is currently captured/locked in relative look mode.
is_cursor_locked :: proc{is_cursor_locked_api, is_cursor_locked_ctx}
