package engine

import "core:math"
import "gfx"

GPU_VFX_Preset :: enum u8 {
	Custom           = 0,
	SDF_Sparks       = 1,
	Volumetric_Smoke = 2,
	Energy_Ribbon    = 3,
	Boids_Swarm      = 4,
	Ember_Heat_Smoke = 5,
	Fluid_Splash     = 6,
	Realistic_Flame  = 7,
	Liquid_Gel       = 8,
}

@(component={max=256, menu="Effects/GPU VFX Emitter (AAA)"})
@(typ_guid={guid="d4b9f3a2-7c81-4e6a-9c52-880f2b4e71a9"})
GPU_VFX_Emitter :: struct {
	using base: CompData,

	// Emitter & Timing
	preset:         GPU_VFX_Preset `decor:header("Emitter & Timing")`,
	playing:        bool,
	looping:        bool,
	spawn_rate:     f32,
	burst_on_start: i32,
	spawn_radius:   f32,
	life_min:       f32,
	life_max:       f32,

	// Velocity & Render
	world_direction:  [3]f32            `decor:header("Velocity & Render")`,
	cone_spread_deg:  f32,
	speed_min:        f32,
	speed_max:        f32,
	render_mode:      gfx.Vfx_Render_Mode,
	blend_mode:       gfx.Vfx_Blend_Mode,
	size_start:       f32,
	size_end:         f32,
	velocity_stretch: f32,
	angular_vel:      f32,
	color_start:      [4]f32            `decor:color()`,
	color_end:        [4]f32            `decor:color()`,

	// Physics & Curl Turbulence
	gravity:            f32    `decor:header("Physics & Curl Turbulence")`,
	drag:               f32,
	curl_amp:           f32,
	curl_freq:          f32,
	wind_multiplier:    f32,
	heat_emission:      f32,
	attractor_position: [3]f32,
	attractor_strength: f32,

	// World SDF Collision & Contact
	sdf_mode:            gfx.Vfx_Sdf_Mode `decor:header("World SDF Collision & Contact")`,
	particle_radius:     f32,
	bounce_restitution:  f32,
	slide_friction:      f32,
	report_contacts:     bool,
	contact_event_proc:  string,
	impact_tag:          string `decor:tooltip(desc="Open-ended Gameplay Tag dispatched as a coalesced Hot_Gameplay_Event to hit entities (e.g. 'VFX.Fire', 'VFX.Spark', 'VFX.Water').")`,
	impact_delay_sec:    f32    `decor:range(0.0, 5.0) decor:tooltip(desc="Optional delay (seconds) before coalesced impact events arrive at the target (great for thermal ignition or pawn reaction delay).")`,
	impact_energy_scale: f32    `decor:range(0.01, 100.0)`,
	sub_emit_preset:     GPU_VFX_Preset,
	sub_emit_count:      i32,

	// GPU P2P Communication
	p2p_mode:                 gfx.Vfx_P2P_Mode `decor:header("GPU P2P Communication")`,
	neighbor_radius:          f32,
	separation_strength:      f32,
	alignment_or_heat_absorb: f32,
	cohesion_or_buoyancy:     f32,
	max_neighbors:            i32,

	// Internal runtime tracking (not persisted/inspected)
	_runtime_slot:  i32            `json:"-" inspector:"hidden"`,
	_slot_bound:    bool           `json:"-" inspector:"hidden"`,
	_spawn_accum:   f32            `json:"-" inspector:"hidden"`,
	_play_elapsed:  f32            `json:"-" inspector:"hidden"`,
	_burst_fired:   bool           `json:"-" inspector:"hidden"`,
	_last_preset:   GPU_VFX_Preset `json:"-" inspector:"hidden"`,
	_preset_synced: bool           `json:"-" inspector:"hidden"`,
}

gpu_vfx_apply_preset :: proc(comp: ^GPU_VFX_Emitter, preset: GPU_VFX_Preset) {
	if comp == nil do return
	comp.preset         = preset
	comp._last_preset   = preset
	comp._preset_synced = true
	if preset == .Custom do return
	// Clear optional preset-specific fields so switching presets never leaks stale attractor/contact/sub-emitter state.
	comp.attractor_position = {}
	comp.attractor_strength = 0.0
	comp.report_contacts    = false
	comp.sub_emit_preset    = .Custom
	comp.sub_emit_count     = 0
	switch preset {
	case .Custom:
		return
	case .SDF_Sparks:
		comp.spawn_rate               = 650
		comp.burst_on_start           = 128
		comp.spawn_radius             = 0.12
		comp.life_min                 = 1.2
		comp.life_max                 = 2.6
		comp.world_direction          = {0, 1, 0}
		comp.cone_spread_deg          = 55
		comp.speed_min                = 5.5
		comp.speed_max                = 13.0
		comp.render_mode              = .Sprite
		comp.blend_mode               = .Additive
		comp.size_start               = 0.11
		comp.size_end                 = 0.02
		comp.velocity_stretch         = 0.28
		comp.angular_vel              = 0
		comp.color_start              = {3.2, 1.45, 0.35, 1.0}
		comp.color_end                = {1.1, 0.15, 0.02, 0.0}
		comp.gravity                  = 9.81
		comp.drag                     = 0.35
		comp.curl_amp                 = 2.4
		comp.curl_freq                = 1.1
		comp.wind_multiplier          = 0.25
		comp.heat_emission            = 1.8
		comp.sdf_mode                 = .Bounce
		comp.particle_radius          = 0.06
		comp.bounce_restitution       = 0.68
		comp.slide_friction           = 0.18
		comp.report_contacts          = true
		comp.sub_emit_preset          = .Custom
		comp.sub_emit_count           = 3
		comp.p2p_mode                 = .None
	case .Volumetric_Smoke:
		comp.spawn_rate               = 120
		comp.burst_on_start           = 24
		comp.spawn_radius             = 0.45
		comp.life_min                 = 2.5
		comp.life_max                 = 4.5
		comp.world_direction          = {0, 1, 0}
		comp.cone_spread_deg          = 25
		comp.speed_min                = 1.1
		comp.speed_max                = 2.4
		comp.render_mode              = .Smoke
		comp.blend_mode               = .Alpha
		comp.size_start               = 0.85
		comp.size_end                 = 2.6
		comp.velocity_stretch         = 0
		comp.angular_vel              = 0.65
		comp.color_start              = {0.65, 0.68, 0.72, 0.72}
		comp.color_end                = {0.35, 0.38, 0.42, 0.0}
		comp.gravity                  = -0.65
		comp.drag                     = 0.75
		comp.curl_amp                 = 1.8
		comp.curl_freq                = 0.55
		comp.wind_multiplier          = 1.0
		comp.heat_emission            = 0.0
		comp.sdf_mode                 = .Slide
		comp.particle_radius          = 0.35
		comp.bounce_restitution       = 0.15
		comp.slide_friction           = 0.1
		comp.sub_emit_count           = 0
		comp.p2p_mode                 = .Heat_Smoke
		comp.neighbor_radius          = 1.1
		comp.separation_strength      = 1.5
		comp.alignment_or_heat_absorb = 2.5
		comp.cohesion_or_buoyancy     = 2.2
		comp.max_neighbors            = 12
	case .Energy_Ribbon:
		comp.spawn_rate               = 6
		comp.burst_on_start           = 12
		comp.spawn_radius             = 0.35
		comp.life_min                 = 2.0
		comp.life_max                 = 3.0
		comp.world_direction          = {1, 0.4, 0}
		comp.cone_spread_deg          = 120
		comp.speed_min                = 6.0
		comp.speed_max                = 10.0
		comp.render_mode              = .Ribbon
		comp.blend_mode               = .Additive
		comp.size_start               = 0.24
		comp.size_end                 = 0.04
		comp.velocity_stretch         = 0
		comp.angular_vel              = 0
		comp.color_start              = {0.35, 1.85, 3.4, 1.0}
		comp.color_end                = {1.4, 0.25, 2.8, 0.0}
		comp.gravity                  = 0.0
		comp.drag                     = 0.05
		comp.curl_amp                 = 9.0
		comp.curl_freq                = 0.85
		comp.wind_multiplier          = 0.1
		comp.heat_emission            = 1.2
		comp.attractor_strength       = 6.0
		comp.sdf_mode                 = .Bounce
		comp.particle_radius          = 0.1
		comp.bounce_restitution       = 0.85
		comp.slide_friction           = 0.05
		comp.p2p_mode                 = .None
	case .Boids_Swarm:
		comp.spawn_rate               = 0
		comp.burst_on_start           = 512
		comp.spawn_radius             = 1.6
		comp.life_min                 = 12.0
		comp.life_max                 = 18.0
		comp.world_direction          = {0, 1, 0}
		comp.cone_spread_deg          = 180
		comp.speed_min                = 3.5
		comp.speed_max                = 5.5
		comp.render_mode              = .Sprite
		comp.blend_mode               = .Additive
		comp.size_start               = 0.14
		comp.size_end                 = 0.10
		comp.velocity_stretch         = 0.18
		comp.angular_vel              = 0
		comp.color_start              = {0.45, 2.1, 2.6, 1.0}
		comp.color_end                = {0.15, 0.8, 2.2, 0.15}
		comp.gravity                  = 0.0
		comp.drag                     = 0.18
		comp.curl_amp                 = 1.2
		comp.curl_freq                = 0.6
		comp.attractor_strength       = 4.5
		comp.sdf_mode                 = .Bounce
		comp.particle_radius          = 0.15
		comp.bounce_restitution       = 0.8
		comp.slide_friction           = 0.05
		comp.p2p_mode                 = .Boids
		comp.neighbor_radius          = 0.72
		comp.separation_strength      = 6.5
		comp.alignment_or_heat_absorb = 3.2
		comp.cohesion_or_buoyancy     = 2.1
		comp.max_neighbors            = 12
	case .Ember_Heat_Smoke:
		comp.spawn_rate               = 420
		comp.burst_on_start           = 64
		comp.spawn_radius             = 0.4
		comp.life_min                 = 1.6
		comp.life_max                 = 3.4
		comp.world_direction          = {0, 1, 0}
		comp.cone_spread_deg          = 35
		comp.speed_min                = 2.0
		comp.speed_max                = 5.0
		comp.render_mode              = .Smoke
		comp.blend_mode               = .Alpha
		comp.size_start               = 0.55
		comp.size_end                 = 1.9
		comp.angular_vel              = 1.1
		comp.color_start              = {1.1, 0.75, 0.55, 0.78}
		comp.color_end                = {0.25, 0.25, 0.28, 0.0}
		comp.gravity                  = -1.2
		comp.drag                     = 0.55
		comp.curl_amp                 = 3.4
		comp.curl_freq                = 0.85
		comp.wind_multiplier          = 0.8
		comp.heat_emission            = 2.6
		comp.sdf_mode                 = .Slide
		comp.particle_radius          = 0.28
		comp.p2p_mode                 = .Heat_Smoke
		comp.neighbor_radius          = 0.75
		comp.separation_strength      = 1.8
		comp.alignment_or_heat_absorb = 3.5
		comp.cohesion_or_buoyancy     = 2.8
		comp.max_neighbors            = 12
	case .Fluid_Splash:
		comp.spawn_rate               = 420
		comp.burst_on_start           = 96
		comp.spawn_radius             = 0.16
		comp.life_min                 = 1.6
		comp.life_max                 = 2.6
		comp.world_direction          = {0, 0.35, -1}
		comp.cone_spread_deg          = 14
		comp.speed_min                = 2.6
		comp.speed_max                = 4.2
		comp.render_mode              = .Liquid
		comp.blend_mode               = .Alpha
		comp.size_start               = 0.28
		comp.size_end                 = 0.34
		comp.velocity_stretch         = 0.0
		comp.color_start              = {0.14, 0.64, 0.86, 0.92}
		comp.color_end                = {0.22, 0.72, 0.92, 0.78}
		comp.gravity                  = 9.81
		comp.drag                     = 0.12
		comp.curl_amp                 = 0.18
		comp.curl_freq                = 0.65
		comp.heat_emission            = 0.0
		comp.sdf_mode                 = .Slide
		comp.particle_radius          = 0.11
		comp.bounce_restitution       = 0.08
		comp.slide_friction           = 0.03
		comp.p2p_mode                 = .Fluid
		comp.neighbor_radius          = 0.58
		comp.separation_strength      = 6.5
		comp.alignment_or_heat_absorb = 3.6
		comp.cohesion_or_buoyancy     = 5.2
		comp.max_neighbors            = 16
	case .Liquid_Gel:
		comp.spawn_rate               = 480
		comp.burst_on_start           = 128
		comp.spawn_radius             = 0.14
		comp.life_min                 = 2.2
		comp.life_max                 = 3.4
		comp.world_direction          = {0, 0.2, -1}
		comp.cone_spread_deg          = 10
		comp.speed_min                = 2.4
		comp.speed_max                = 3.8
		comp.render_mode              = .Liquid
		comp.blend_mode               = .Alpha
		comp.size_start               = 0.32
		comp.size_end                 = 0.38
		comp.velocity_stretch         = 0.0
		comp.color_start              = {0.12, 0.52, 0.98, 1.0}
		comp.color_end                = {0.08, 0.44, 0.94, 0.95}
		comp.gravity                  = 9.81
		comp.drag                     = 0.20
		comp.curl_amp                 = 0.10
		comp.curl_freq                = 0.5
		comp.heat_emission            = 0.0
		comp.sdf_mode                 = .Slide
		comp.particle_radius          = 0.13
		comp.bounce_restitution       = 0.12
		comp.slide_friction           = 0.05
		comp.p2p_mode                 = .Fluid
		comp.neighbor_radius          = 0.64
		comp.separation_strength      = 5.8
		comp.alignment_or_heat_absorb = 4.5
		comp.cohesion_or_buoyancy     = 6.8
		comp.max_neighbors            = 16
	case .Realistic_Flame:
		comp.spawn_rate               = 95
		comp.burst_on_start           = 24
		comp.spawn_radius             = 0.42
		comp.life_min                 = 0.65
		comp.life_max                 = 1.35
		comp.world_direction          = {0, 1, 0}
		comp.cone_spread_deg          = 16
		comp.speed_min                = 1.2
		comp.speed_max                = 2.6
		comp.render_mode              = .Flame
		comp.blend_mode               = .Alpha
		comp.size_start               = 0.62
		comp.size_end                 = 1.38
		comp.velocity_stretch         = 0.0
		comp.angular_vel              = 0.0
		comp.color_start              = {1.0, 0.94, 0.82, 0.95}
		comp.color_end                = {0.82, 0.42, 0.22, 0.0}
		comp.gravity                  = -2.4
		comp.drag                     = 0.70
		comp.curl_amp                 = 1.65
		comp.curl_freq                = 1.15
		comp.wind_multiplier          = 0.55
		comp.heat_emission            = 2.8
		comp.sdf_mode                 = .Slide
		comp.particle_radius          = 0.22
		comp.bounce_restitution       = 0.08
		comp.slide_friction           = 0.10
		comp.p2p_mode                 = .Heat_Smoke
		comp.neighbor_radius          = 0.90
		comp.separation_strength      = 1.2
		comp.alignment_or_heat_absorb = 2.4
		comp.cohesion_or_buoyancy     = 2.6
		comp.max_neighbors            = 10
	}
}

reset_GPU_VFX_Emitter :: proc(comp: ^GPU_VFX_Emitter) {
	if comp == nil do return
	if len(comp.contact_event_proc) > 0 {
		delete(comp.contact_event_proc)
		comp.contact_event_proc = ""
	}
	if len(comp.impact_tag) > 0 {
		delete(comp.impact_tag)
		comp.impact_tag = ""
	}
	comp.playing             = true
	comp.looping             = true
	comp._runtime_slot       = -1
	comp._slot_bound         = false
	comp._spawn_accum        = 0
	comp._burst_fired        = false
	comp.max_neighbors       = 12
	comp.impact_energy_scale = 1.0
	gpu_vfx_apply_preset(comp, .SDF_Sparks)
	comp._last_preset        = comp.preset
	comp._preset_synced      = false
}

cleanup_GPU_VFX_Emitter :: proc(comp: ^GPU_VFX_Emitter) {
	if comp == nil do return
	on_destroy_GPU_VFX_Emitter(comp)
	if len(comp.contact_event_proc) > 0 {
		delete(comp.contact_event_proc)
		comp.contact_event_proc = ""
	}
	if len(comp.impact_tag) > 0 {
		delete(comp.impact_tag)
		comp.impact_tag = ""
	}
	comp_zero(comp)
	comp._runtime_slot = -1
}

on_destroy_GPU_VFX_Emitter :: proc(comp: ^GPU_VFX_Emitter) {
	if comp == nil do return
	if comp._slot_bound && comp._runtime_slot >= 0 {
		gpu_vfx_release_slot(int(comp._runtime_slot))
	}
	comp._slot_bound   = false
	comp._runtime_slot = -1
	if comp.owner != {} {
		gpu_vfx_unbind_entity(comp.owner)
	}
}

@(private)
_gpu_vfx_to_desc :: proc(comp: ^GPU_VFX_Emitter, world_pos: [3]f32, slot: int, sub_slot: int) -> gfx.Gpu_Vfx_Emitter {
	d := comp.world_direction
	dlen := math.sqrt(d.x*d.x + d.y*d.y + d.z*d.z)
	if dlen > 1e-4 {
		d /= dlen
	} else {
		d = {0, 1, 0}
	}
	spread_rad := comp.cone_spread_deg * (math.PI / 180.0)
	return gfx.Gpu_Vfx_Emitter{
		pos_radius    = {world_pos.x, world_pos.y, world_pos.z, max(comp.spawn_radius, 0)},
		dir_spread    = {d.x, d.y, d.z, clamp(spread_rad, 0, math.PI)},
		vel_life      = {comp.speed_min, max(comp.speed_max, comp.speed_min), max(comp.life_min, 0.05), max(comp.life_max, max(comp.life_min, 0.05))},
		size_rot      = {max(comp.size_start, 0.005), max(comp.size_end, 0.002), comp.velocity_stretch, comp.angular_vel},
		color_start   = comp.color_start,
		color_end     = comp.color_end,
		physics       = {comp.gravity, max(comp.drag, 0), comp.bounce_restitution, comp.slide_friction},
		turbulence    = {comp.curl_amp, max(comp.curl_freq, 0.05), comp.wind_multiplier, comp.heat_emission},
		sdf_params    = {f32(comp.sdf_mode), max(comp.particle_radius, 0.02), (comp.report_contacts || comp.impact_tag != "") ? 1.0 : 0.0, 0},
		p2p_params    = {f32(comp.p2p_mode), max(comp.neighbor_radius, 0.1), comp.separation_strength, comp.alignment_or_heat_absorb},
		p2p_extra     = {comp.cohesion_or_buoyancy, f32(clamp(comp.max_neighbors, 4, 24)), f32(sub_slot), f32(max(comp.sub_emit_count, 0))},
		render_params = {f32(comp.render_mode), f32(comp.blend_mode), 1.0, f32(slot)},
		attractor_pos = {comp.attractor_position.x, comp.attractor_position.y, comp.attractor_position.z, comp.attractor_strength},
		flags         = {comp.playing ? 1 : 0, u32(max(slot, 0)), 0, 0},
	}
}
