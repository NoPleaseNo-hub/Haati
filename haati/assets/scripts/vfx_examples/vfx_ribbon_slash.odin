package vfx_examples

import "core:math"
@(require) import hot "haati:engine/hot_api"
import "haati:engine/vfx"

State :: struct {
	slash_phase: f32,
	color_a:     [4]f32,
	color_b:     [4]f32,
}

@(event = "init")
on_init :: proc(st: ^State, self: hot.Hot_Entity) {
	st.color_a = {0.35, 2.1, 3.6, 1.0}
	st.color_b = {2.4, 0.35, 2.9, 0.0}
	vfx.set_color(self, st.color_a, st.color_b)
	vfx.emit_burst(self, 12)
}

@(event = "tick")
on_tick :: proc(st: ^State, self: hot.Hot_Entity, dt: f32) {
	st.slash_phase += dt * 3.0
	origin := hot.get_world_pos(self)
	target := [3]f32{
		origin.x + math.cos(st.slash_phase) * 2.2,
		origin.y + 1.2 + math.sin(st.slash_phase * 2.0) * 0.8,
		origin.z + math.sin(st.slash_phase) * 2.2,
	}
	vfx.set_attractor(self, target, 12.0)
	// Pulse glowing ribbon gradient between cyan & violet over the swing
	k := 0.5 + 0.5 * math.sin(st.slash_phase * 0.5)
	vfx.set_color(
		self,
		{0.35 + k * 2.0, 2.1 - k * 1.2, 3.6, 1.0},
		{2.4, 0.35, 2.9 - k * 1.5, 0.0},
	)
}
