package tests

import "core:math"
import "core:math/ease"
import "core:mem"
import "core:testing"

import "haati:engine"

@(test)
test_phase2_fcurve_interp_modes_and_handles :: proc(t: ^testing.T) {
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	prev_alloc := context.allocator
	context.allocator = mem.tracking_allocator(&track)
	defer {
		context.allocator = prev_alloc
		testing.expectf(t, len(track.allocation_map) == 0, "F_Curve leaked %d allocations", len(track.allocation_map))
		testing.expectf(t, len(track.bad_free_array) == 0, "F_Curve had %d bad frees", len(track.bad_free_array))
		mem.tracking_allocator_destroy(&track)
	}

	// 1. Constant + Linear
	{
		c: engine.F_Curve
		defer engine.type_cleanup_fcurve_field(&c)
		engine.fcurve_insert_key(&c, {t = 0.0, value = 2.0, interp = .Constant})
		engine.fcurve_insert_key(&c, {t = 1.0, value = 10.0, interp = .Linear})
		engine.fcurve_insert_key(&c, {t = 3.0, value = 14.0, interp = .Linear})

		testing.expectf(t, abs(engine.fcurve_eval(&c, 0.5) - 2.0) < 1e-4, "Constant must hold k0 before k1")
		testing.expectf(t, abs(engine.fcurve_eval(&c, 2.0) - 12.0) < 1e-4, "Linear midpoint expected 12.0")

		// Pre/post extrapolations
		c.pre_extrap = .Hold
		c.post_extrap = .Hold
		testing.expectf(t, abs(engine.fcurve_eval(&c, -1.0) - 2.0) < 1e-4, "Pre-hold mismatch")
		testing.expectf(t, abs(engine.fcurve_eval(&c, 5.0) - 14.0) < 1e-4, "Post-hold mismatch")

		c.post_extrap = .Linear
		testing.expectf(t, abs(engine.fcurve_eval(&c, 5.0) - 18.0) < 1e-4, "Post-linear extrapolation expected 18.0")

		c.post_extrap = .Loop
		testing.expectf(t, abs(engine.fcurve_eval(&c, 5.0) - 12.0) < 1e-4, "Post-loop expected f(2.0)=12.0")

		c.post_extrap = .Ping_Pong
		testing.expectf(t, abs(engine.fcurve_eval(&c, 4.0) - 12.0) < 1e-4, "Post-pingpong expected mirror at t=2.0 -> 12.0")
	}

	// 2. Hermite exact analytical value and derivative (glTF CUBICSPLINE convention: slopes in in_dt/out_dt)
	{
		h_keys := [2]engine.F_Curve_Key{
			{t = 0.0, value = 0.0, out_dt = 4.0, interp = .Hermite, handle_mode = .Free},
			{t = 1.0, value = 1.0, in_dt = -2.0, interp = .Hermite, handle_mode = .Free},
		}
		v_mid := engine.fcurve_eval_slice(h_keys[:], 0.5)
		d_mid := engine.fcurve_eval_derivative_slice(h_keys[:], 0.5)
		testing.expectf(t, abs(v_mid - 1.25) < 1e-4, "Hermite v(0.5) expected 1.25, got %f", v_mid)
		testing.expectf(t, abs(d_mid - 1.0) < 1e-4, "Hermite dv/dt(0.5) expected 1.0, got %f", d_mid)
	}

	// 3. Bezier + Auto_Clamped monotonic handle clamping (no overshoot beyond extrema)
	{
		b: engine.F_Curve
		defer engine.type_cleanup_fcurve_field(&b)
		engine.fcurve_insert_key(&b, {t = 0.0, value = 0.0, interp = .Bezier, handle_mode = .Auto_Clamped})
		engine.fcurve_insert_key(&b, {t = 1.0, value = 10.0, interp = .Bezier, handle_mode = .Auto_Clamped})
		engine.fcurve_insert_key(&b, {t = 2.0, value = 10.0, interp = .Bezier, handle_mode = .Auto_Clamped})
		engine.fcurve_recompute_handles(b.keys[:])

		for s in 0 ..= 20 {
			tt := f32(s) * 0.1
			vv := engine.fcurve_eval(&b, tt)
			testing.expectf(t, vv >= -1e-4 && vv <= 10.0 + 1e-4, "Auto_Clamped Bezier must not overshoot [0,10]: f(%f)=%f", tt, vv)
		}

		// Oversized overlapping Bezier handles must still clamp monotonically in time.
		clamped := [2]engine.F_Curve_Key{
			{t = 0.0, value = 0.0, out_dt = 5.0, out_dv = 2.0, interp = .Bezier, handle_mode = .Free},
			{t = 1.0, value = 4.0, in_dt = -5.0, in_dv = -2.0, interp = .Bezier, handle_mode = .Free},
		}
		vb := engine.fcurve_eval_slice(clamped[:], 0.5)
		testing.expect(t, !math.is_nan(vb) && vb >= 0.0 && vb <= 4.0, "Clamped overlapping Bezier must remain monotone")
	}

	// 4. Ease + Keyframe edit (insert/remove/RDP simplify)
	{
		e_keys := [2]engine.F_Curve_Key{
			{t = 0.0, value = 0.0, interp = .Ease, ease_type = u8(ease.Ease.Quadratic_In)},
			{t = 2.0, value = 8.0, interp = .Linear},
		}
		ve := engine.fcurve_eval_slice(e_keys[:], 1.0)
		testing.expectf(t, abs(ve - 2.0) < 1e-4, "Quadratic_In Ease midpoint expected 2.0, got %f", ve)

		samples_t := [5]f32{0.0, 0.25, 0.5, 0.75, 1.0}
		samples_v := [5]f32{0.0, 2.5, 5.0, 7.5, 10.0}
		simplified := engine.fcurve_simplify_rdp(samples_t[:], samples_v[:], 1e-3, context.allocator)
		defer delete(simplified)
		testing.expectf(t, len(simplified) == 2, "Collinear 5 samples must simplify to 2 keys, got %d", len(simplified))

		ec: engine.F_Curve
		defer engine.type_cleanup_fcurve_field(&ec)
		idx0 := engine.fcurve_insert_key(&ec, {t = 0.5, value = 3.0})
		_ = engine.fcurve_insert_key(&ec, {t = 0.1, value = 1.0})
		testing.expect(t, idx0 == 0 && len(ec.keys) == 2 && ec.keys[0].t < ec.keys[1].t, "insert_key must keep keys sorted")
		engine.fcurve_remove_key(&ec, 0)
		testing.expect(t, len(ec.keys) == 1, "remove_key must shrink slice")
	}
}
