package scene

// =============================================================================
// SCENE, ENTITY HIERARCHY & APP LIFECYCLE API (`import "haati:engine/scene"`)
// =============================================================================
// Slim L0 gameplay facade for scene transitions, additive streaming, entity lookup,
// reparenting, world-space transforms, visibility, and standalone display/quit control.

import hot "haati:engine/hot_api"

load_api :: #force_inline proc "c" (api: ^hot.Engine_Hot_API, scene_path: cstring) -> bool {
	if api == nil || api.scene_load == nil do return false
	return api.scene_load(scene_path)
}
load_ctx :: proc(scene_path: string) -> bool {
	api := hot.current_api()
	buf: [260]byte
	return load_api(api, hot.to_cstr_temp(scene_path, buf[:], api))
}
// Unloads active scenes and loads `scene_path` as the single active scene.
load :: proc{load_api, load_ctx}

load_additive_api :: #force_inline proc "c" (api: ^hot.Engine_Hot_API, scene_path: cstring) -> bool {
	if api == nil || api.scene_load_additive == nil do return false
	return api.scene_load_additive(scene_path)
}
load_additive_ctx :: proc(scene_path: string) -> bool {
	api := hot.current_api()
	buf: [260]byte
	return load_additive_api(api, hot.to_cstr_temp(scene_path, buf[:], api))
}
// Loads `scene_path` additively alongside currently loaded scenes.
load_additive :: proc{load_additive_api, load_additive_ctx}

unload_api :: #force_inline proc "c" (api: ^hot.Engine_Hot_API, scene_path: cstring) -> bool {
	if api == nil || api.scene_unload == nil do return false
	return api.scene_unload(scene_path)
}
unload_ctx :: proc(scene_path: string) -> bool {
	api := hot.current_api()
	buf: [260]byte
	return unload_api(api, hot.to_cstr_temp(scene_path, buf[:], api))
}
// Unloads an additively loaded scene matching `scene_path` (or name).
unload :: proc{unload_api, unload_ctx}

reload_active_api :: #force_inline proc "c" (api: ^hot.Engine_Hot_API) -> bool {
	if api == nil || api.scene_reload_active == nil do return false
	return api.scene_reload_active()
}
reload_active_ctx :: #force_inline proc() -> bool {
	return reload_active_api(hot.current_api())
}
// Reloads the currently active scene from disk/VFS (e.g. level restart on death).
reload_active :: proc{reload_active_api, reload_active_ctx}

active_name_api :: #force_inline proc "c" (api: ^hot.Engine_Hot_API, buf: []u8) -> string {
	if api == nil || api.scene_active_name == nil || len(buf) == 0 do return ""
	n := int(api.scene_active_name(raw_data(buf), i32(len(buf))))
	if n <= 0 do return ""
	return string(buf[:min(n, len(buf))])
}
active_name_ctx :: #force_inline proc(buf: []u8) -> string {
	return active_name_api(hot.current_api(), buf)
}
// Copies the active scene's path/name into caller-owned `buf` and returns it as a string.
active_name :: proc{active_name_api, active_name_ctx}

find_by_name_api :: #force_inline proc "c" (api: ^hot.Engine_Hot_API, name: cstring) -> hot.Hot_Entity {
	if api == nil || api.scene_find_by_name == nil do return {}
	return api.scene_find_by_name(name)
}
find_by_name_ctx :: proc(name: string) -> hot.Hot_Entity {
	api := hot.current_api()
	buf: [160]byte
	return find_by_name_api(api, hot.to_cstr_temp(name, buf[:], api))
}
// Finds the first active entity in the world whose Transform name matches `name`.
find_by_name :: proc{find_by_name_api, find_by_name_ctx}

set_parent_api :: #force_inline proc "c" (api: ^hot.Engine_Hot_API, child: hot.Hot_Entity, parent: hot.Hot_Entity) -> bool {
	if api == nil || api.scene_set_parent == nil do return false
	return api.scene_set_parent(child, parent)
}
set_parent_ctx :: #force_inline proc(child: hot.Hot_Entity, parent: hot.Hot_Entity) -> bool {
	return set_parent_api(hot.current_api(), child, parent)
}
// Reparents `child` under `parent` (pass empty `hot.Hot_Entity{}` to detach to scene root).
set_parent :: proc{set_parent_api, set_parent_ctx}

set_world_pos_api :: #force_inline proc "c" (api: ^hot.Engine_Hot_API, target: hot.Hot_Entity, world_pos: [3]f32) {
	if api != nil && api.scene_set_world_pos != nil do api.scene_set_world_pos(target, world_pos)
}
set_world_pos_ctx :: #force_inline proc(target: hot.Hot_Entity, world_pos: [3]f32) {
	set_world_pos_api(hot.current_api(), target, world_pos)
}
// Sets an entity's world-space position directly (accounting for parent hierarchy).
set_world_pos :: proc{set_world_pos_api, set_world_pos_ctx}

set_world_rot_api :: #force_inline proc "c" (api: ^hot.Engine_Hot_API, target: hot.Hot_Entity, world_rot: [4]f32) {
	if api != nil && api.scene_set_world_rot != nil do api.scene_set_world_rot(target, world_rot)
}
set_world_rot_ctx :: #force_inline proc(target: hot.Hot_Entity, world_rot: [4]f32) {
	set_world_rot_api(hot.current_api(), target, world_rot)
}
// Sets an entity's world-space quaternion rotation `[x, y, z, w]` directly.
set_world_rot :: proc{set_world_rot_api, set_world_rot_ctx}

set_active_api :: #force_inline proc "c" (api: ^hot.Engine_Hot_API, target: hot.Hot_Entity, active: bool) {
	if api != nil && api.scene_set_active != nil do api.scene_set_active(target, active)
}
set_active_ctx :: #force_inline proc(target: hot.Hot_Entity, active: bool) {
	set_active_api(hot.current_api(), target, active)
}
// Enables or disables an entity and its subtree in the active scene hierarchy.
set_active :: proc{set_active_api, set_active_ctx}

quit_game_api :: #force_inline proc "c" (api: ^hot.Engine_Hot_API) {
	if api != nil && api.app_quit != nil do api.app_quit()
}
quit_game_ctx :: #force_inline proc() {
	quit_game_api(hot.current_api())
}
// Requests clean exit in standalone builds (or stops Play mode inside the Editor).
quit_game :: proc{quit_game_api, quit_game_ctx}

set_fullscreen_api :: #force_inline proc "c" (api: ^hot.Engine_Hot_API, enabled: bool) {
	if api != nil && api.app_set_fullscreen != nil do api.app_set_fullscreen(enabled)
}
set_fullscreen_ctx :: #force_inline proc(enabled: bool) {
	set_fullscreen_api(hot.current_api(), enabled)
}
// Toggles fullscreen display mode on the game window.
set_fullscreen :: proc{set_fullscreen_api, set_fullscreen_ctx}

set_window_size_api :: #force_inline proc "c" (api: ^hot.Engine_Hot_API, width: i32, height: i32) {
	if api != nil && api.app_set_window_size != nil do api.app_set_window_size(width, height)
}
set_window_size_ctx :: #force_inline proc(width: i32, height: i32) {
	set_window_size_api(hot.current_api(), width, height)
}
// Resizes the standalone game window to `width x height` pixels.
set_window_size :: proc{set_window_size_api, set_window_size_ctx}

set_vsync_api :: #force_inline proc "c" (api: ^hot.Engine_Hot_API, enabled: bool) {
	if api != nil && api.app_set_vsync != nil do api.app_set_vsync(enabled)
}
set_vsync_ctx :: #force_inline proc(enabled: bool) {
	set_vsync_api(hot.current_api(), enabled)
}
// Enables or disables swapchain VSync (true = VSYNC, false = IMMEDIATE/uncapped).
set_vsync :: proc{set_vsync_api, set_vsync_ctx}

set_present_mode_api :: #force_inline proc "c" (api: ^hot.Engine_Hot_API, mode: u8) {
	if api != nil && api.app_set_present_mode != nil do api.app_set_present_mode(mode)
}
set_present_mode_ctx :: #force_inline proc(mode: u8) {
	set_present_mode_api(hot.current_api(), mode)
}
// Sets explicit GPU swapchain present mode (0 = Auto/VSync, 1 = VSync, 2 = Mailbox, 3 = Immediate).
set_present_mode :: proc{set_present_mode_api, set_present_mode_ctx}

is_fullscreen_api :: #force_inline proc "c" (api: ^hot.Engine_Hot_API) -> bool {
	if api == nil || api.app_is_fullscreen == nil do return false
	return api.app_is_fullscreen()
}
is_fullscreen_ctx :: #force_inline proc() -> bool {
	return is_fullscreen_api(hot.current_api())
}
// Returns true when the game window is currently in fullscreen mode.
is_fullscreen :: proc{is_fullscreen_api, is_fullscreen_ctx}

set_borderless_api :: #force_inline proc "c" (api: ^hot.Engine_Hot_API, enabled: bool) {
	if api != nil && api.app_set_borderless != nil do api.app_set_borderless(enabled)
}
set_borderless_ctx :: #force_inline proc(enabled: bool) {
	set_borderless_api(hot.current_api(), enabled)
}
// Toggles borderless window style on the standalone game window.
set_borderless :: proc{set_borderless_api, set_borderless_ctx}
