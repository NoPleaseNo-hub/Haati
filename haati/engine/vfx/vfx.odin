package vfx

// =============================================================================
// GPU VFX PARTICLE, SURFACE & WATER RIPPLE API (`import "haati:engine/vfx"`)
// =============================================================================
// Slim L0 gameplay facade for GPU particle emitters, bursts, attractors, wind,
// surface-hugging SDF emitters, particle contact callbacks, and water ripples.

import hot "haati:engine/hot_api"

emitter_spawn_api :: #force_inline proc "c" (api: ^hot.Engine_Hot_API, self: hot.Hot_Entity, vfx_str: cstring, spawn_rate: f32, burst_count: i32 = 0) {
	if api != nil && api.vfx_emitter_spawn != nil {
		api.vfx_emitter_spawn(self, vfx_str, spawn_rate, burst_count)
	}
}
emitter_spawn_ctx :: proc(self: hot.Hot_Entity, vfx_str: string, spawn_rate: f32, burst_count: i32 = 0) {
	api := hot.current_api()
	buf: [260]byte
	emitter_spawn_api(api, self, hot.to_cstr_temp(vfx_str, buf[:], api), spawn_rate, burst_count)
}
// Spawn or trigger a GPU VFX particle emitter burst on an entity.
emitter_spawn :: proc{emitter_spawn_api, emitter_spawn_ctx}

emit_burst_api :: #force_inline proc "c" (
	api:              ^hot.Engine_Hot_API,
	target:           hot.Hot_Entity,
	count:            i32,
	pos_override:     [3]f32 = {},
	has_pos_override: bool = false,
) {
	if api != nil && api.vfx_emit_burst != nil {
		api.vfx_emit_burst(target, count, pos_override, has_pos_override)
	}
}
emit_burst_ctx :: #force_inline proc(
	target:           hot.Hot_Entity,
	count:            i32,
	pos_override:     [3]f32 = {},
	has_pos_override: bool = false,
) {
	emit_burst_api(hot.current_api(), target, count, pos_override, has_pos_override)
}
// Emits an immediate burst of `count` GPU particles from `target` (optionally at `pos_override`).
emit_burst :: proc{emit_burst_api, emit_burst_ctx}

set_rate_api :: #force_inline proc "c" (api: ^hot.Engine_Hot_API, target: hot.Hot_Entity, spawn_rate: f32) {
	if api != nil && api.vfx_set_rate != nil do api.vfx_set_rate(target, spawn_rate)
}
set_rate_ctx :: #force_inline proc(target: hot.Hot_Entity, spawn_rate: f32) {
	set_rate_api(hot.current_api(), target, spawn_rate)
}
// Sets the continuous particle spawn rate (particles/sec) on a GPU VFX emitter entity.
set_rate :: proc{set_rate_api, set_rate_ctx}

set_color_api :: #force_inline proc "c" (api: ^hot.Engine_Hot_API, target: hot.Hot_Entity, color_start, color_end: [4]f32) {
	if api != nil && api.vfx_set_color != nil do api.vfx_set_color(target, color_start, color_end)
}
set_color_ctx :: #force_inline proc(target: hot.Hot_Entity, color_start, color_end: [4]f32) {
	set_color_api(hot.current_api(), target, color_start, color_end)
}
// Sets the start and end HDR RGBA color ramp on a GPU VFX emitter entity.
set_color :: proc{set_color_api, set_color_ctx}

set_attractor_api :: #force_inline proc "c" (api: ^hot.Engine_Hot_API, target: hot.Hot_Entity, attractor_pos: [3]f32, strength: f32) {
	if api != nil && api.vfx_set_attractor != nil do api.vfx_set_attractor(target, attractor_pos, strength)
}
set_attractor_ctx :: #force_inline proc(target: hot.Hot_Entity, attractor_pos: [3]f32, strength: f32) {
	set_attractor_api(hot.current_api(), target, attractor_pos, strength)
}
// Sets a point attractor position and pull/repel `strength` on a GPU VFX emitter entity.
set_attractor :: proc{set_attractor_api, set_attractor_ctx}

set_wind_api :: #force_inline proc "c" (api: ^hot.Engine_Hot_API, wind: [3]f32) {
	if api != nil && api.vfx_set_wind != nil do api.vfx_set_wind(wind)
}
set_wind_ctx :: #force_inline proc(wind: [3]f32) {
	set_wind_api(hot.current_api(), wind)
}
// Sets the global world-space wind force vector applied to GPU VFX particles.
set_wind :: proc{set_wind_api, set_wind_ctx}

bind_contact_api :: #force_inline proc "c" (api: ^hot.Engine_Hot_API, target: hot.Hot_Entity, proc_name: cstring) {
	if api != nil && api.vfx_bind_contact != nil do api.vfx_bind_contact(target, proc_name)
}
bind_contact_ctx :: proc(target: hot.Hot_Entity, proc_name: string) {
	api := hot.current_api()
	buf: [192]byte
	bind_contact_api(api, target, hot.to_cstr_temp(proc_name, buf[:], api))
}
// Binds a callback proc by name invoked when GPU particles from `target` impact world geometry.
bind_contact :: proc{bind_contact_api, bind_contact_ctx}

spawn_on_entity_surface_api :: #force_inline proc "c" (
	api:           ^hot.Engine_Hot_API,
	target:        hot.Hot_Entity,
	origin_world:  [3]f32 = {},
	preset_u8:     u8     = 7, // 7 = .Realistic_Flame
	spread_radius: f32    = 0,
) -> hot.Hot_Entity {
	if api == nil || api.vfx_spawn_on_entity_surface == nil do return {}
	return api.vfx_spawn_on_entity_surface(target, origin_world, preset_u8, spread_radius)
}
spawn_on_entity_surface_ctx :: #force_inline proc(
	target:        hot.Hot_Entity,
	origin_world:  [3]f32 = {},
	preset_u8:     u8     = 7,
	spread_radius: f32    = 0,
) -> hot.Hot_Entity {
	return spawn_on_entity_surface_api(hot.current_api(), target, origin_world, preset_u8, spread_radius)
}
// Spawns or updates a World-SDF-hugging VFX emitter across `target`'s surface starting at `origin_world`.
spawn_on_entity_surface :: proc{spawn_on_entity_surface_api, spawn_on_entity_surface_ctx}

water_add_ripple_api :: #force_inline proc "c" (api: ^hot.Engine_Hot_API, water_entity: hot.Hot_Entity, world_pos: [3]f32, strength: f32 = 0.08) -> bool {
	if api == nil || api.water_add_ripple == nil do return false
	return api.water_add_ripple(water_entity, world_pos, strength)
}
water_add_ripple_ctx :: #force_inline proc(water_entity: hot.Hot_Entity, world_pos: [3]f32, strength: f32 = 0.08) -> bool {
	return water_add_ripple_api(hot.current_api(), water_entity, world_pos, strength)
}
// Injects an expanding circular ripple ring into a `WaterSurface` entity at `world_pos`.
water_add_ripple :: proc{water_add_ripple_api, water_add_ripple_ctx}
