package engine

import "core:math"

// Fixed-rate simulation tick (docs/FixedTick.md). ONE project tick rate — no
// independent per-system rates; coarse systems schedule with the divisor on
// their @(fixed_update) attribute instead. The app loop drives the generated
// __fixed_update through fixed_frame_ticks (classic accumulator):
//
//   steps := engine.fixed_frame_ticks(gfx.delta_time())
//   for _ in 0 ..< steps {
//       engine.fixed_tick_begin()
//       input.fixed_latch()
//       __fixed_update(engine.fixed_dt())
//       engine.fixed_tick_advance()
//   }
//
// @(update) stays per-frame for view-side work (tweens, camera, UI).

// 60 rather than Unity's 50: with view interpolation deferred, 60 aligns
// 1:1 with 60 Hz displays (1:2 with 120 Hz ProMotion) so fixed-stepped
// motion shows no cadence judder. Revisit when interpolation lands.
FIXED_RATE_DEFAULT :: f32(60)

// Spiral-of-death guard: after a stall (window drag, debugger pause) at most
// this many catch-up ticks run and the REST OF THE BACKLOG IS DROPPED — the
// sim jumps rather than freezing the frame loop trying to catch up.
FIXED_MAX_CATCHUP_TICKS :: 2

_fixed: struct {
	rate:        f32,
	accumulator: f64,
	tick:        u64,
	in_tick:     bool, // between fixed_tick_begin and fixed_tick_advance
}

fixed_rate :: proc() -> f32 {
	if _fixed.rate > 0 do return _fixed.rate
	_ensure_time_settings()
	if time_settings.fixed_rate > 0 do return time_settings.fixed_rate
	return FIXED_RATE_DEFAULT
}

// Explicit override; wins over the Time project setting until reset to 0.
// Takes effect at the next frame's accumulation.
fixed_set_rate :: proc(hz: f32) {
	_fixed.rate = hz
}

fixed_dt :: proc() -> f32 {
	return 1.0 / fixed_rate()
}

// Normalized [0, 1] remainder inside the fixed-step accumulator for visual
// pose interpolation between the previous and current physics states.
fixed_interpolation_alpha :: proc() -> f32 {
	dt := f64(fixed_dt())
	if dt <= 1e-9 do return 1.0
	return clamp(f32(_fixed.accumulator / dt), 0.0, 1.0)
}

// Index of the tick currently running (advance AFTER each tick). Divisor
// scheduling in the generated dispatcher reads this: `tick % N == 0`.
fixed_tick_index :: proc() -> u64 {
	return _fixed.tick
}

// A tick starts. Gizmos the previous tick recorded go now: they stayed up to
// here so frames that run no tick still show them.
fixed_tick_begin :: proc() {
	_fixed.in_tick = true
	if uc := ctx_get(); uc != nil do gizmo_buffer_clear_lifetime(&uc.gizmos, .Fixed_Tick)
}

fixed_tick_advance :: proc() {
	_fixed.tick += 1
	_fixed.in_tick = false
}

// True while a fixed tick runs (engine/gizmos records with .Fixed_Tick then).
fixed_in_tick :: proc() -> bool {
	return _fixed.in_tick
}

// Consume a frame's dt and return how many fixed ticks to run now (0..max).
// The fractional remainder stays in the accumulator for the next frame.
// - When `0 < time_scale() <= 1.0`: accumulates unscaled `frame_dt` so fixed ticks
//   continue firing at smooth 60Hz wall-clock cadence while `scaled_fixed_dt()` scales
//   the step delta (eliminating 3 FPS slow-mo stair-stepping!).
// - When `time_scale() > 1.0`: scales accumulated time by `time_scale()` so fast-forward
//   executes multiple safe `fixed_dt()` sub-steps per frame without physics tunneling.
// - When `time_scale() <= 0.0`: returns 0 ticks (simulation frozen).
fixed_frame_ticks :: proc(frame_dt: f32) -> int {
	if math.is_nan(frame_dt) || math.is_inf(frame_dt) || frame_dt <= 0.0 do return 0
	g := time_scale()
	if math.is_nan(g) || math.is_inf(g) || g <= 0.0 do return 0
	dt := f64(fixed_dt())
	if dt <= 0.0 do return 0
	max_catchup := FIXED_MAX_CATCHUP_TICKS if g <= 1.0 else int(min(f32(FIXED_MAX_CATCHUP_TICKS) * g + 0.999, 25.0))
	acc_dt := f64(frame_dt) if g <= 1.0 else f64(frame_dt) * f64(g)
	if math.is_nan(acc_dt) || math.is_inf(acc_dt) || acc_dt <= 0.0 do return 0
	if math.is_nan(_fixed.accumulator) || math.is_inf(_fixed.accumulator) || _fixed.accumulator < 0.0 {
		_fixed.accumulator = 0.0
	}
	// Cap accumulator BEFORE loop so huge finite dt never spins millions of iterations.
	max_acc := dt * f64(max_catchup + 1)
	if _fixed.accumulator + acc_dt >= max_acc {
		_fixed.accumulator = 0.0
		return max_catchup
	}
	_fixed.accumulator += acc_dt
	n := 0
	for _fixed.accumulator >= dt && n < max_catchup {
		_fixed.accumulator -= dt
		n += 1
	}
	return n
}

// Tests / playmode restarts.
fixed_reset :: proc() {
	_fixed = {}
	// The last tick's gizmos describe a run that ended, and the game clock
	// restarts, so its timed gizmos go too.
	if uc := ctx_get(); uc != nil {
		gizmo_buffer_clear_lifetime(&uc.gizmos, .Fixed_Tick)
		gizmo_buffer_clear_clock(&uc.gizmos, .Game)
	}
}
