package vfx_examples

@(require) import hot "haati:engine/hot_api"
import "haati:engine/vfx"

State :: struct {
	cooldown:       f32,
	impact_count:   i32,
	last_hit_pos:   [3]f32,
	emissive_burst: [4]f32,
}

@(event = "init")
on_init :: proc(st: ^State, self: hot.Hot_Entity) {
	st.emissive_burst = {3.4, 1.25, 0.25, 1.0}
	vfx.bind_contact(self, "On_Fireball_Hit")
	vfx.emit_burst(self, 256)
}

@(event = "tick")
on_tick :: proc(st: ^State, self: hot.Hot_Entity, dt: f32) {
	st.cooldown -= dt
	if st.cooldown <= 0 {
		st.cooldown = 1.5
		vfx.emit_burst(self, 96)
	}
}

@(event = "custom")
On_Fireball_Hit :: proc(st: ^State, self: hot.Hot_Entity, hit_pos: [3]f32, hit_normal: [3]f32, impact_speed: f32) {
	st.impact_count += 1
	st.last_hit_pos = hit_pos
	// Flash bright yellow-orange sparks at the async SDF impact site
	vfx.set_color(self, st.emissive_burst, {0.9, 0.15, 0.02, 0.0})
	if impact_speed > 3.0 {
		vfx.emit_burst(self, 48, hit_pos + hit_normal * 0.08, true)
	}
}
