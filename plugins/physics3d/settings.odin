package physics3d

// Physics 3D (Macklin) project settings.
// Displayed in Edit -> Project Settings with full reflection, undo/redo,
// and saved automatically to ProjectSettings/physics_3d_(macklin).json.

import "core:math"
import "haati:engine"

Physics3D_Settings :: struct {
	async_multithreaded_solver: bool `decor:tooltip(desc="When enabled (default), Macklin Physics dispatches broadphase, narrowphase, and constraint solving across background CPU worker threads via Haati JobSystem. Disable to force single-threaded execution.")`,
	worker_threads:             int  `decor:tooltip(desc="Worker threads hint (0 = Auto-detect via engine JobSystem).")`,
	fixed_framerate_hz:         f32  `decor:tooltip(desc="Physics simulation fixed tick rate in Hz (ticks per second). Synced with Time.fixed_rate.")`,
	fixed_update_interval_ms:   f32  `decor:tooltip(desc="Fixed physics update interval in milliseconds (1000 / fixed_framerate_hz). Editing either Hz or ms automatically updates the other.")`,
	gravity:                    [3]f32,
	gravity_scale:              f32 `decor:range(-10, 10) decor:tooltip(desc="Global multiplier applied to world gravity (1.0 = Earth -9.81 m/s^2, 2.0 = snappier arcade/large-scale gravity, 0.0 = zero-G).")`,
	collision_steps:            int  `decor:tooltip(desc="Number of SDF sub-steps per fixed physics tick.")`,
	max_bodies:                 int,
	max_body_pairs:             int,
	max_contact_constraints:    int,
	contact_tolerance:          f32,
	default_linear_damping:     f32,
	default_angular_damping:    f32,
	enable_continuous_cd:       bool,
	channel_1_name:             string,
	channel_2_name:             string,
	channel_3_name:             string,
	channel_4_name:             string,
	channel_5_name:             string,
	channel_6_name:             string,
	channel_7_name:             string,
	channel_8_name:             string,
}

@(project_settings={name="Physics 3D (Macklin)"})
physics3d_settings := Physics3D_Settings{
	async_multithreaded_solver = true,
	worker_threads             = 0,
	fixed_framerate_hz         = 60.0,
	fixed_update_interval_ms   = 16.6667,
	gravity                    = GRAVITY_DEFAULT,
	gravity_scale              = 1.0,
	collision_steps            = 1,
	max_bodies                 = 10240,
	max_body_pairs             = 65536,
	max_contact_constraints    = 10240,
	contact_tolerance          = 0.02,
	default_linear_damping     = 0.05,
	default_angular_damping    = 0.05,
	enable_continuous_cd       = true,
	channel_1_name             = "Channel 1",
	channel_2_name             = "Channel 2",
	channel_3_name             = "Channel 3",
	channel_4_name             = "Channel 4",
	channel_5_name             = "Channel 5",
	channel_6_name             = "Channel 6",
	channel_7_name             = "Channel 7",
	channel_8_name             = "Channel 8",
}

collision_channel_label :: proc(idx: int) -> string {
	switch idx {
	case 0: return len(physics3d_settings.channel_1_name) > 0 ? physics3d_settings.channel_1_name : "Channel 1"
	case 1: return len(physics3d_settings.channel_2_name) > 0 ? physics3d_settings.channel_2_name : "Channel 2"
	case 2: return len(physics3d_settings.channel_3_name) > 0 ? physics3d_settings.channel_3_name : "Channel 3"
	case 3: return len(physics3d_settings.channel_4_name) > 0 ? physics3d_settings.channel_4_name : "Channel 4"
	case 4: return len(physics3d_settings.channel_5_name) > 0 ? physics3d_settings.channel_5_name : "Channel 5"
	case 5: return len(physics3d_settings.channel_6_name) > 0 ? physics3d_settings.channel_6_name : "Channel 6"
	case 6: return len(physics3d_settings.channel_7_name) > 0 ? physics3d_settings.channel_7_name : "Channel 7"
	case 7: return len(physics3d_settings.channel_8_name) > 0 ? physics3d_settings.channel_8_name : "Channel 8"
	}
	return "Channel"
}

@(private = "file")
_settings: struct {
	loaded:             bool,
	applied_grav:       [3]f32,
	applied_grav_scale: f32,
	applied_async:      bool,
	applied_threads:    int,
	applied_hz:         f32,
	applied_ms:         f32,
}

// Polled to sync changes from Project Settings editor (`Physics 3D (Macklin)` <-> `Time` & `SDF_World`)
_settings_sync :: proc() {
	if !_settings.loaded {
		_settings.loaded = true
		engine.project_settings_load("Physics 3D (SDF)", &physics3d_settings)
		engine.project_settings_load("Physics 3D (Macklin)", &physics3d_settings)
		if physics3d_settings.fixed_framerate_hz <= 1.0 {
			physics3d_settings.fixed_framerate_hz = max(engine.time_settings.fixed_rate, 60.0)
		}
		physics3d_settings.fixed_update_interval_ms = 1000.0 / physics3d_settings.fixed_framerate_hz
		engine.time_settings.fixed_rate = physics3d_settings.fixed_framerate_hz

		_settings.applied_grav       = physics3d_settings.gravity
		_settings.applied_grav_scale = physics3d_settings.gravity_scale
		_settings.applied_async      = physics3d_settings.async_multithreaded_solver
		_settings.applied_threads    = physics3d_settings.worker_threads
		_settings.applied_hz         = physics3d_settings.fixed_framerate_hz
		_settings.applied_ms         = physics3d_settings.fixed_update_interval_ms

		eff_g := physics3d_settings.gravity * physics3d_settings.gravity_scale
		if _state.gravity == {} && eff_g != {} {
			set_gravity(eff_g)
		} else if abs(physics3d_settings.gravity_scale - 1.0) > 1e-4 {
			set_gravity(eff_g)
		}
		return
	}

	if physics3d_settings.gravity != _settings.applied_grav ||
	   abs(physics3d_settings.gravity_scale - _settings.applied_grav_scale) > 1e-4 {
		_settings.applied_grav       = physics3d_settings.gravity
		_settings.applied_grav_scale = physics3d_settings.gravity_scale
		set_gravity(physics3d_settings.gravity * physics3d_settings.gravity_scale)
	}

	if abs(physics3d_settings.fixed_framerate_hz - _settings.applied_hz) > 0.01 {
		hz := clamp(physics3d_settings.fixed_framerate_hz, 10.0, 240.0)
		physics3d_settings.fixed_framerate_hz = hz
		physics3d_settings.fixed_update_interval_ms = 1000.0 / hz
		engine.time_settings.fixed_rate = hz
		_settings.applied_hz = hz
		_settings.applied_ms = physics3d_settings.fixed_update_interval_ms
	} else if abs(physics3d_settings.fixed_update_interval_ms - _settings.applied_ms) > 0.01 {
		ms := clamp(physics3d_settings.fixed_update_interval_ms, 4.0, 100.0)
		hz := math.round(1000.0 / ms)
		physics3d_settings.fixed_update_interval_ms = ms
		physics3d_settings.fixed_framerate_hz = hz
		engine.time_settings.fixed_rate = hz
		_settings.applied_ms = ms
		_settings.applied_hz = hz
	} else if abs(engine.time_settings.fixed_rate - _settings.applied_hz) > 0.01 && engine.time_settings.fixed_rate >= 1.0 {
		hz := engine.time_settings.fixed_rate
		physics3d_settings.fixed_framerate_hz = hz
		physics3d_settings.fixed_update_interval_ms = 1000.0 / hz
		_settings.applied_hz = hz
		_settings.applied_ms = physics3d_settings.fixed_update_interval_ms
	}

	if physics3d_settings.async_multithreaded_solver != _settings.applied_async ||
	   physics3d_settings.worker_threads != _settings.applied_threads {
		_settings.applied_async   = physics3d_settings.async_multithreaded_solver
		_settings.applied_threads = physics3d_settings.worker_threads
		if _state.world != nil {
			_state.world.config.use_multithreading = physics3d_settings.async_multithreaded_solver
		}
	}
}
