package physics3d

// 3D Physics Wrapper (Macklin SDF) project settings.
// Displayed in Edit -> Project Settings with full reflection, undo/redo,
// and persisted in ProjectSettings/.

import "core:math"
import "haati:engine"

Physics3D_Settings :: struct {
	async_multithreaded_solver: bool `decor:tooltip(desc="When enabled (default), Macklin Physics dispatches broadphase, narrowphase, and constraint solving across background CPU worker threads via Haati JobSystem. Disable to force single-threaded execution.")`,
	fixed_framerate_hz:         f32  `decor:tooltip(desc="Physics simulation fixed tick rate in Hz (ticks per second). Synced with Time.fixed_rate.")`,
	fixed_update_interval_ms:   f32  `decor:tooltip(desc="Fixed physics update interval in milliseconds (1000 / fixed_framerate_hz). Editing either Hz or ms automatically updates the other.")`,
	gravity:                    [3]f32,
	gravity_scale:              f32 `decor:range(-10, 10) decor:tooltip(desc="Global multiplier applied to world gravity (1.0 = Earth -9.81 m/s^2, 2.0 = snappier arcade/large-scale gravity, 0.0 = zero-G).")`,
	collision_steps:            int  `decor:tooltip(desc="Number of SDF sub-steps per fixed physics tick.")`,
	contact_tolerance:          f32,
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

@(project_settings={name="3D Physics Wrapper (Macklin SDF)"})
physics3d_settings := Physics3D_Settings{
	async_multithreaded_solver = true,
	fixed_framerate_hz         = 60.0,
	fixed_update_interval_ms   = 16.6667,
	gravity                    = GRAVITY_DEFAULT,
	gravity_scale              = 1.0,
	collision_steps            = 1,
	contact_tolerance          = 0.02,
	enable_continuous_cd       = true,
	// Keep empty by default (no static .rodata pointers passed to `delete()` when edited/undone);
	// `collision_channel_label` provides the default "Channel N" display fallback.
	channel_1_name             = "",
	channel_2_name             = "",
	channel_3_name             = "",
	channel_4_name             = "",
	channel_5_name             = "",
	channel_6_name             = "",
	channel_7_name             = "",
	channel_8_name             = "",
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
	applied_hz:         f32,
	applied_ms:         f32,
}

// Polled to sync changes from Project Settings editor (`3D Physics Wrapper (Macklin SDF)` <-> `Time` & `SDF_World`)
_settings_sync :: proc() {
	if !_settings.loaded {
		_settings.loaded = true
		engine.project_settings_load("Physics 3D (SDF)", &physics3d_settings)
		engine.project_settings_load("Physics 3D (Macklin)", &physics3d_settings)
		engine.project_settings_load("3D Physics Wrapper (Macklin SDF)", &physics3d_settings)
		if physics3d_settings.fixed_framerate_hz <= 1.0 {
			physics3d_settings.fixed_framerate_hz = max(engine.time_settings.fixed_rate, 60.0)
		}
		physics3d_settings.fixed_update_interval_ms = 1000.0 / physics3d_settings.fixed_framerate_hz
		engine.time_settings.fixed_rate = physics3d_settings.fixed_framerate_hz

		_settings.applied_grav       = physics3d_settings.gravity
		_settings.applied_grav_scale = physics3d_settings.gravity_scale
		_settings.applied_async      = physics3d_settings.async_multithreaded_solver
		_settings.applied_hz         = physics3d_settings.fixed_framerate_hz
		_settings.applied_ms         = physics3d_settings.fixed_update_interval_ms

		eff_g := physics3d_settings.gravity * physics3d_settings.gravity_scale
		if !_state.gravity_initialized {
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

	if physics3d_settings.async_multithreaded_solver != _settings.applied_async {
		_settings.applied_async = physics3d_settings.async_multithreaded_solver
		if _state.world != nil {
			_state.world.config.use_multithreading = physics3d_settings.async_multithreaded_solver
		}
	}
}
