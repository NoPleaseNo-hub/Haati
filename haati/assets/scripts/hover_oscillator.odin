package hot_scripts

import "core:math"
import hot "haati:engine/hot_api"

// Default harmonic hover oscillator script (clean pure Odin + compact V2 `.bodin` layout).

Hover_Oscillator_State :: struct {
	amplitude: f32 `default:"0.4"`,
	frequency: f32 `default:"2.2"`,
	phase:     f32 `hide`,
}

on_init :: proc(st: ^Hover_Oscillator_State) {
	_ = hot.bind_action("Jump", "on_jump_boost", .Pressed, 10, false)
	_ = st
}

on_tick :: proc(st: ^Hover_Oscillator_State, dt: f32) {
	st.phase += dt * st.frequency * math.TAU
	wave_y := math.sin(st.phase) * st.amplitude
	if p := hot.pos_ref(); p != nil {
		p.y += wave_y * dt
	}
}

on_jump_boost :: proc(st: ^Hover_Oscillator_State, dt: f32) {
	_ = dt
	if p := hot.pos_ref(); p != nil {
		p.y += st.amplitude * 2.5
	}
}
