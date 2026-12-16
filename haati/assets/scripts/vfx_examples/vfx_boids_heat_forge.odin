package vfx_examples

import "core:math"
@(require) import hot "haati:engine/hot_api"
import "haati:engine/vfx"

State :: struct {
	phase:         f32,
	orbit_radius:  f32,
	forge_center:  [3]f32,
	ember_tint:    [4]f32,
}

@(event = "init")
on_init :: proc(st: ^State, self: hot.Hot_Entity) {
	st.orbit_radius = 2.8
	st.forge_center = hot.get_world_pos(self)
	st.ember_tint   = {2.8, 0.95, 0.22, 1.0}
	vfx.set_color(self, st.ember_tint, {0.22, 0.24, 0.28, 0.0})
	vfx.emit_burst(self, 512)
}

@(event = "tick")
on_tick :: proc(st: ^State, self: hot.Hot_Entity, dt: f32) {
	st.phase += dt * 1.4
	// Orbit GPU P2P attractor inside the forge so ember particles & smoke plume churn organically
	attractor := [3]f32{
		st.forge_center.x + math.cos(st.phase) * st.orbit_radius,
		st.forge_center.y + 1.5 + math.sin(st.phase * 0.7) * 0.6,
		st.forge_center.z + math.sin(st.phase) * st.orbit_radius,
	}
	vfx.set_attractor(self, attractor, 5.5)
	vfx.set_wind({math.cos(st.phase * 0.5) * 1.2, 0.2, math.sin(st.phase * 0.5) * 1.2})
}
