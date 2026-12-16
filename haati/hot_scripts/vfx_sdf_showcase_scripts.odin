package hot_scripts

// =============================================================================
// SDF GPU PARTICLE SHOWCASE SCRIPTS (`vfx_sdf_showcase_scripts.odin`)
// =============================================================================
// Live hot-swappable `@(hot_proc)` behaviors driving the 5 interactive stations
// in Proving Grounds District 4 (`District4_SDF_VFX_Sanctuary`):
//   1. `vfx_sdf_plasma_cascade_tick`  — Sweeping HDR plasma sparks ricocheting down CSG stairs
//   2. `vfx_on_sdf_cascade_impact`    — GPU -> CPU async SDF contact callback spawning shockwave sparks
//   3. `vfx_sdf_thermal_hearth_tick`  — Breathing forge embers coupling heat into spatial-hash smoke
//   4. `vfx_sdf_ribbon_helix_tick`    — Rising Lissajous plasma ribbons weaving through SDF obelisk/arches
//   5. `vfx_sdf_boids_flock_tick`     — GPU spatial-hash Boids flock chasing orbital figure-8 lure
//   6. `vfx_sdf_boids_lure_tick`      — Emissive target orb orbiting through the 8-column SDF aviary
//   7. `vfx_sdf_fluid_fountain_tick`  — Hydro-SDF aqueduct nozzle pulsing P2P fluid jets onto splitter wedge

import "core:math"
import hot "haati:engine/hot_api"
import "haati:engine/vfx"

@(private = "file")
_pg_boids_orbit_offset :: #force_inline proc "c" (t: f32) -> [3]f32 {
	// Lemniscate figure-8 weaving inside the 8-column aviary ring (R ~ 3.2m)
	return {
		math.sin(t * 1.15) * 2.45,
		0.45 + math.sin(t * 2.30) * 0.65,
		math.sin(t * 0.575) * 2.15,
	}
}

// Station 1: Plasma Cascade — sweeps emitter nozzle across obsidian CSG stairs and fires
// periodic overdrive bursts whose impacts bounce & spawn 0-latency GPU sub-sparks.
@(hot_proc)
vfx_sdf_plasma_cascade_tick :: proc "c" (api: ^hot.Engine_Hot_API, self: hot.Hot_Entity, dt: f32, frame: ^hot.Hot_Call_Frame) {
	if frame == nil do return
	sweep_amp := hot.slot_read_f32(&frame.inputs[0])
	speed_hz  := hot.slot_read_f32(&frame.inputs[1])
	phase     := hot.slot_ref_f32(&frame.inputs[2])
	home      := hot.slot_ref_vec3(&frame.inputs[3])
	if sweep_amp <= 0.0 do sweep_amp = 2.1
	if speed_hz  <= 0.0 do speed_hz  = 0.85
	if phase == nil || home == nil do return

	eff_dt := api != nil && api.get_object_dt != nil ? api.get_object_dt(self, dt) : dt
	if phase^ <= 0.00001 {
		if pos := hot.pos_ref(api, self); pos != nil {
			home^ = pos^
		} else {
			home^ = hot.get_world_pos(api, self)
		}
	}
	prev_t := phase^
	phase^ += eff_dt
	t := phase^

	// 1. Oscillate spark nozzle across the top terrace of the 5-step CSG staircase
	if pos := hot.pos_ref(api, self); pos != nil {
		pos.x = home.x + math.sin(t * speed_hz * math.TAU * 0.5) * sweep_amp
		pos.y = home.y + math.sin(t * 2.4) * 0.12
		pos.z = home.z
	}

	// 2. Smooth restrained HDR plasma shift between molten solar gold and electric cyan (no floor whiteout)
	mix_k := 0.5 + 0.5 * math.sin(t * 0.9)
	c_start := [4]f32{
		math.lerp(f32(2.15), f32(0.35), mix_k),
		math.lerp(f32(0.88), f32(1.55), mix_k),
		math.lerp(f32(0.20), f32(2.35), mix_k),
		1.0,
	}
	c_end := [4]f32{
		math.lerp(f32(0.85), f32(0.12), mix_k),
		math.lerp(f32(0.14), f32(0.45), mix_k),
		math.lerp(f32(0.03), f32(1.45), mix_k),
		0.0,
	}
	vfx.set_color(api, self, c_start, c_end)

	// 3. Fire a crisp plasma salvo every ~2.6s so multi-bounce SDF arcs stay readable
	pulse_period :: f32(2.6)
	if math.floor(t / pulse_period) > math.floor(prev_t / pulse_period) {
		vfx.emit_burst(api, self, 72, {}, false)
	}
}

// Station 1 Contact Callback: Asynchronous GPU -> CPU SDF surface impact handler.
// Triggered with inputs: [0]=hit_pos (Vec3), [1]=sdf_normal (Vec3), [2]=impact_speed (f32).
// Note: secondary impact sparks are handled at 0-latency on GPU via `sub_emit_preset = .SDF_Sparks`
// on a non-reporting sub-template (never re-bursting into `self`'s own reporting emitter, which
// would cause an unbounded contact -> burst chain reaction). Instead this callback publishes a
// clean POD `Hot_Gameplay_Event` onto the open-ended event bus for gameplay/audio/VFX listeners.
@(hot_proc)
vfx_on_sdf_cascade_impact :: proc "c" (api: ^hot.Engine_Hot_API, self: hot.Hot_Entity, _dt: f32, frame: ^hot.Hot_Call_Frame) {
	if frame == nil || api == nil do return
	hit_pos   := hot.slot_read_vec3(&frame.inputs[0])
	hit_nrm   := hot.slot_read_vec3(&frame.inputs[1])
	impact_sp := hot.slot_read_f32(&frame.inputs[2])
	if impact_sp < 4.2 do return

	emit_pos := hit_pos + hit_nrm * 0.04
	if api.emit_gameplay_event != nil {
		_ = api.emit_gameplay_event("VFX.Spark.Hit", self, {}, {emit_pos.x, emit_pos.y, emit_pos.z, impact_sp}, 0)
	}
}

// Station 2: Thermal Chimney Hearth — modulates rising ember surges that conduct
// thermal energy into neighboring volumetric smoke puffs inside the 2x2x2 spatial hash.
@(hot_proc)
vfx_sdf_thermal_hearth_tick :: proc "c" (api: ^hot.Engine_Hot_API, self: hot.Hot_Entity, dt: f32, frame: ^hot.Hot_Call_Frame) {
	if frame == nil do return
	base_rate := hot.slot_read_f32(&frame.inputs[0])
	pulse_amp := hot.slot_read_f32(&frame.inputs[1])
	phase     := hot.slot_ref_f32(&frame.inputs[2])
	home      := hot.slot_ref_vec3(&frame.inputs[3])
	if base_rate <= 0.0 do base_rate = 140.0
	if pulse_amp <= 0.0 do pulse_amp = 95.0
	if phase == nil || home == nil do return

	eff_dt := api != nil && api.get_object_dt != nil ? api.get_object_dt(self, dt) : dt
	if phase^ <= 0.00001 {
		home^ = hot.get_world_pos(api, self)
	}
	prev_t := phase^
	phase^ += eff_dt
	t := phase^

	// Breathing forge flare rate (keep wind untouched so Station 2 never pollutes neighboring stations)
	surge := 0.5 + 0.5 * math.sin(t * 1.45)
	vfx.set_rate(api, self, base_rate + surge * pulse_amp)

	// Periodic ember flare burst rising through the physical flame & smoke plume
	flare_period :: f32(3.2)
	if math.floor(t / flare_period) > math.floor(prev_t / flare_period) {
		vfx.emit_burst(api, self, 36, {}, false)
	}
}

// Station 3: Helix Plasma Monolith — orbiting attractor driving 64-node HDR energy ribbons
// through the perforated CSG arch ring while cycling cyan -> violet -> magenta plasma gradients.
@(hot_proc)
vfx_sdf_ribbon_helix_tick :: proc "c" (api: ^hot.Engine_Hot_API, self: hot.Hot_Entity, dt: f32, frame: ^hot.Hot_Call_Frame) {
	if frame == nil do return
	orbit_r   := hot.slot_read_f32(&frame.inputs[0])
	angular_v := hot.slot_read_f32(&frame.inputs[1])
	phase     := hot.slot_ref_f32(&frame.inputs[2])
	home      := hot.slot_ref_vec3(&frame.inputs[3])
	if orbit_r   <= 0.0 do orbit_r   = 2.65
	if angular_v <= 0.0 do angular_v = 1.9
	if phase == nil || home == nil do return

	eff_dt := api != nil && api.get_object_dt != nil ? api.get_object_dt(self, dt) : dt
	if phase^ <= 0.00001 {
		home^ = hot.get_world_pos(api, self)
	}
	phase^ += eff_dt
	t := phase^

	ang := t * angular_v
	att_pos := [3]f32{
		home.x + math.cos(ang) * orbit_r,
		home.y + 1.85 + math.sin(t * 2.6) * 1.35,
		home.z + math.sin(ang) * orbit_r,
	}
	vfx.set_attractor(api, self, att_pos, 10.5)

	hue_mix := 0.5 + 0.5 * math.sin(t * 0.75)
	c0 := [4]f32{
		math.lerp(f32(0.30), f32(2.90), hue_mix),
		math.lerp(f32(2.40), f32(0.45), hue_mix),
		math.lerp(f32(3.80), f32(3.40), hue_mix),
		1.0,
	}
	c1 := [4]f32{
		math.lerp(f32(1.40), f32(0.25), hue_mix),
		math.lerp(f32(0.20), f32(1.20), hue_mix),
		math.lerp(f32(2.80), f32(2.90), hue_mix),
		0.0,
	}
	vfx.set_color(api, self, c0, c1)
}

// Station 4: Bio-Luminescent Boids Aviary — drives GPU spatial-hash boids swarm around
// the moving figure-8 orbital lure inside the 8-column SDF colonnade.
@(hot_proc)
vfx_sdf_boids_flock_tick :: proc "c" (api: ^hot.Engine_Hot_API, self: hot.Hot_Entity, dt: f32, frame: ^hot.Hot_Call_Frame) {
	if frame == nil do return
	lure_strength := hot.slot_read_f32(&frame.inputs[0])
	speed_scale   := hot.slot_read_f32(&frame.inputs[1])
	phase         := hot.slot_ref_f32(&frame.inputs[2])
	home          := hot.slot_ref_vec3(&frame.inputs[3])
	if lure_strength <= 0.0 do lure_strength = 7.5
	if speed_scale   <= 0.0 do speed_scale   = 1.0
	if phase == nil || home == nil do return

	eff_dt := api != nil && api.get_object_dt != nil ? api.get_object_dt(self, dt) : dt
	if phase^ <= 0.00001 {
		home^ = hot.get_world_pos(api, self)
	}
	phase^ += eff_dt * speed_scale
	lure_pos := home^ + _pg_boids_orbit_offset(phase^)
	vfx.set_attractor(api, self, lure_pos, lure_strength)
}

// Station 4 Lure Mesh: Glowing emissive orb following the exact same figure-8 orbit
// so the user visually sees the attractor target the GPU boids chase around the columns.
@(hot_proc)
vfx_sdf_boids_lure_tick :: proc "c" (api: ^hot.Engine_Hot_API, self: hot.Hot_Entity, dt: f32, frame: ^hot.Hot_Call_Frame) {
	if frame == nil do return
	speed_scale := hot.slot_read_f32(&frame.inputs[1])
	phase       := hot.slot_ref_f32(&frame.inputs[2])
	home        := hot.slot_ref_vec3(&frame.inputs[3])
	if speed_scale <= 0.0 do speed_scale = 1.0
	if phase == nil || home == nil do return

	eff_dt := api != nil && api.get_object_dt != nil ? api.get_object_dt(self, dt) : dt
	if phase^ <= 0.00001 {
		if pos := hot.pos_ref(api, self); pos != nil {
			home^ = pos^
		} else {
			home^ = hot.get_world_pos(api, self)
		}
	}
	phase^ += eff_dt * speed_scale
	if pos := hot.pos_ref(api, self); pos != nil {
		pos^ = home^ + _pg_boids_orbit_offset(phase^)
	}
}

// Station 5: Hydro-SDF Aqueduct & Portal-Style Cohesive Liquid Gel — pulses unified SSFR liquid
// flow sliding down the 3-tier chute, parting cleanly around the CSG splitter wedge into the basin.
@(hot_proc)
vfx_sdf_fluid_fountain_tick :: proc "c" (api: ^hot.Engine_Hot_API, self: hot.Hot_Entity, dt: f32, frame: ^hot.Hot_Call_Frame) {
	if frame == nil do return
	base_flow := hot.slot_read_f32(&frame.inputs[0])
	sway_amp  := hot.slot_read_f32(&frame.inputs[1])
	phase     := hot.slot_ref_f32(&frame.inputs[2])
	home      := hot.slot_ref_vec3(&frame.inputs[3])
	if base_flow <= 0.0 do base_flow = 440.0
	if sway_amp  <= 0.0 do sway_amp  = 0.42
	if phase == nil || home == nil do return

	eff_dt := api != nil && api.get_object_dt != nil ? api.get_object_dt(self, dt) : dt
	if phase^ <= 0.00001 {
		if pos := hot.pos_ref(api, self); pos != nil {
			home^ = pos^
		} else {
			home^ = hot.get_world_pos(api, self)
		}
	}
	prev_t := phase^
	phase^ += eff_dt
	t := phase^

	// Subtle side-to-side spigot sway directly above the central CSG splitter wedge
	if pos := hot.pos_ref(api, self); pos != nil {
		pos.x = home.x + math.sin(t * 1.15) * sway_amp
		pos.y = home.y
		pos.z = home.z
	}

	flow_wave := 0.5 + 0.5 * math.sin(t * 1.4)
	vfx.set_rate(api, self, base_flow + flow_wave * 90.0)
	// Dense glossy cerulean-cyan gel body color for continuous Screen-Space Fluid Rendering (VFX_RENDER_LIQUID)
	vfx.set_color(
		api,
		self,
		{0.12, math.lerp(f32(0.58), f32(0.70), flow_wave), 0.96, 0.98},
		{0.18, 0.78, 0.98, 0.92},
	)

	surge_period :: f32(3.4)
	if math.floor(t / surge_period) > math.floor(prev_t / surge_period) {
		vfx.emit_burst(api, self, 64, {}, false)
	}
}
