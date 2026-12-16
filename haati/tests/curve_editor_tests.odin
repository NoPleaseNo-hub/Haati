package tests

import "core:math"
import "core:mem"
import "core:testing"

import ce "../editor/curve_editor"
import "../engine"

@(test)
test_phase4_curve_editor_ops_select_move_snap_delete_and_simplify :: proc(t: ^testing.T) {
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	prev_alloc := context.allocator
	context.allocator = mem.tracking_allocator(&track)
	defer {
		context.allocator = prev_alloc
		testing.expectf(t, len(track.allocation_map) == 0, "curve_editor_ops leaked %d allocations", len(track.allocation_map))
		testing.expectf(t, len(track.bad_free_array) == 0, "curve_editor_ops had %d bad frees", len(track.bad_free_array))
		mem.tracking_allocator_destroy(&track)
	}

	state: ce.Curve_Editor_State
	ce.curve_editor_state_init(&state, context.allocator)
	defer ce.curve_editor_state_destroy(&state)

	fc: engine.F_Curve
	defer engine.type_cleanup_fcurve_field(&fc)

	_ = ce.curve_editor_insert_key_at(&fc, 0.0, 0.0, .Bezier, .Auto_Clamped, select_new = false)
	_ = ce.curve_editor_insert_key_at(&fc, 0.5, 1.0, .Bezier, .Auto_Clamped, select_new = false)
	_ = ce.curve_editor_insert_key_at(&fc, 1.0, 0.2, .Bezier, .Auto_Clamped, select_new = false)

	views := [1]ce.Curve_Track_View{{
		curve   = &fc,
		label   = "Test.Channel",
		color   = {1, 0, 0, 1},
		visible = true,
	}}

	// Box-select middle key [0.25..0.75] x [0.5..1.5]
	sel_cnt := ce.curve_editor_box_select(views[:], 0.25, 0.75, 0.5, 1.5, additive = false)
	testing.expect_value(t, sel_cnt, 1)
	testing.expect(t, !ce.curve_key_is_selected(fc.keys[0]) && ce.curve_key_is_selected(fc.keys[1]) && !ce.curve_key_is_selected(fc.keys[2]))

	// Snapshot-based translate past key 2 (dt = +0.76 -> ~1.26, frame-snapped @ 30fps)
	ce.curve_editor_capture_drag_snapshots(&state, views[:])
	defer ce.curve_editor_clear_drag_snapshots(&state)

	moved := ce.curve_editor_translate_selected(&state, views[:], 0.76, 0.5, 30.0, snap_frames = true, clamp_min_t = true, min_t = 0.0)
	testing.expect(t, moved, "translate_selected must modify selected key")
	// Verify snapped grid (30 fps -> frame 38 = 1.266667s) and crossing past old key at 1.0 without losing selection
	expected_t := math.round(f32(0.5 + 0.76) * 30.0) / 30.0
	testing.expectf(t, abs(fc.keys[1].t - 1.0) < 1e-4, "key at 1.0 must now sit at index 1")
	testing.expectf(t, abs(fc.keys[2].t - expected_t) < 1e-4, "crossed key expected t=%f, got %f", expected_t, fc.keys[2].t)
	testing.expectf(t, abs(fc.keys[2].value - 1.5) < 1e-4, "crossed key expected val=1.5, got %f", fc.keys[2].value)
	testing.expect(t, ce.curve_key_is_selected(fc.keys[2]), "selection flag must follow crossed key after sort")

	// Cross back to confirm zero cumulative drift
	moved_back := ce.curve_editor_translate_selected(&state, views[:], 0.0, 0.0, 30.0, snap_frames = false, clamp_min_t = true, min_t = 0.0)
	testing.expect(t, moved_back)
	testing.expectf(t, abs(fc.keys[1].t - 0.5) < 1e-5 && abs(fc.keys[1].value - 1.0) < 1e-5, "snapshot restore must have zero float drift")

	// Delete selected key
	removed := ce.curve_editor_delete_selected(views[:])
	testing.expect_value(t, removed, 1)
	testing.expect_value(t, len(fc.keys), 2)

	// Simplify dense linear-ramp curve down to minimal endpoints via curve_editor_simplify_tracks
	clear(&fc.keys)
	for i in 0 ..= 30 {
		tt := f32(i) / 30.0
		_ = ce.curve_editor_insert_key_at(&fc, tt, tt * 2.0 + 1.0, .Linear, .Vector, select_new = true)
	}
	simp_cnt := ce.curve_editor_simplify_tracks(views[:], 30.0, 0.005)
	testing.expect_value(t, simp_cnt, 1)
	testing.expectf(t, len(fc.keys) <= 3, "collinear ramp should simplify heavily, got %d keys", len(fc.keys))
	mid_v := engine.fcurve_eval(&fc, 0.5)
	testing.expectf(t, abs(mid_v - 2.0) < 0.01, "simplified midpoint value expected 2.0, got %f", mid_v)
}

@(test)
test_phase4_curve_editor_bezier_and_hermite_handle_dragging :: proc(t: ^testing.T) {
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	prev_alloc := context.allocator
	context.allocator = mem.tracking_allocator(&track)
	defer {
		context.allocator = prev_alloc
		testing.expectf(t, len(track.allocation_map) == 0, "handle test leaked %d allocations", len(track.allocation_map))
		testing.expectf(t, len(track.bad_free_array) == 0, "handle test had %d bad frees", len(track.bad_free_array))
		mem.tracking_allocator_destroy(&track)
	}

	// 1. Bezier handle dragging: Auto_Clamped -> Aligned mirror, and Free independence
	fc: engine.F_Curve
	defer engine.type_cleanup_fcurve_field(&fc)
	_ = ce.curve_editor_insert_key_at(&fc, 0.0, 0.0, .Bezier, .Auto_Clamped, select_new = false)
	_ = ce.curve_editor_insert_key_at(&fc, 1.0, 1.0, .Bezier, .Auto_Clamped, select_new = true)
	_ = ce.curve_editor_insert_key_at(&fc, 2.0, 2.0, .Bezier, .Auto_Clamped, select_new = false)

	orig_in_dt := fc.keys[1].in_dt
	orig_in_dv := fc.keys[1].in_dv
	orig_in_len := math.sqrt(orig_in_dt * orig_in_dt + orig_in_dv * orig_in_dv)

	// Drag Out handle upward: must promote Auto_Clamped -> Aligned and mirror In handle while keeping l_in
	ok_drag := ce.curve_editor_drag_handle(&fc, 1, .Out, 1.4, 2.2)
	testing.expect(t, ok_drag)
	testing.expect(t, fc.keys[1].handle_mode == .Aligned, "dragging Auto_Clamped handle must promote to Aligned")
	testing.expect(t, fc.keys[1].out_dt > 0 && fc.keys[1].in_dt < 0, "Bezier dt bounds must hold")
	new_in_len := math.sqrt(fc.keys[1].in_dt * fc.keys[1].in_dt + fc.keys[1].in_dv * fc.keys[1].in_dv)
	testing.expectf(t, abs(new_in_len - orig_in_len) < 1e-4, "Aligned handle drag must preserve opposite arm length (%f vs %f)", new_in_len, orig_in_len)
	slope_out := fc.keys[1].out_dv / fc.keys[1].out_dt
	slope_in := fc.keys[1].in_dv / fc.keys[1].in_dt
	testing.expectf(t, abs(slope_out - slope_in) < 1e-4, "Aligned handles must match slope (%f vs %f)", slope_out, slope_in)

	// Switch to Free mode -> dragging Out handle must leave In handle untouched
	views := [1]ce.Curve_Track_View{{curve = &fc, visible = true}}
	_ = ce.curve_editor_set_selected_handle_mode(views[:], .Free)
	saved_in_dt := fc.keys[1].in_dt
	saved_in_dv := fc.keys[1].in_dv
	_ = ce.curve_editor_drag_handle(&fc, 1, .Out, 1.3, 0.2)
	testing.expectf(t, abs(fc.keys[1].in_dt - saved_in_dt) < 1e-6 && abs(fc.keys[1].in_dv - saved_in_dv) < 1e-6, "Free handle drag must leave opposite handle unchanged")

	// 2. Bezier -> Hermite -> Bezier slope conversion roundtrip
	pre_out_slope := fc.keys[1].out_dv / fc.keys[1].out_dt
	pre_in_slope := fc.keys[1].in_dv / fc.keys[1].in_dt
	converted := ce.curve_editor_set_selected_interp(views[:], .Hermite)
	testing.expect_value(t, converted, 1)
	testing.expect(t, fc.keys[1].interp == .Hermite)
	testing.expectf(t, abs(fc.keys[1].in_dt - pre_in_slope) < 1e-3 && abs(fc.keys[1].out_dt - pre_out_slope) < 1e-3, "Bezier -> Hermite must preserve exact slopes")

	// Drag Hermite handle directly
	ht, hv, h_ok := ce.curve_key_handle_pos(&fc, 1, .Out)
	testing.expect(t, h_ok && ht > 1.0)
	_ = hv
	_ = ce.curve_editor_drag_handle(&fc, 1, .Out, 1.25, 1.5) // slope = (1.5 - 1.0) / 0.25 = 2.0
	testing.expectf(t, abs(fc.keys[1].out_dt - 2.0) < 1e-3, "Hermite handle drag must set out slope 2.0, got %f", fc.keys[1].out_dt)

	// Convert back to Bezier
	_ = ce.curve_editor_set_selected_interp(views[:], .Bezier)
	testing.expect(t, fc.keys[1].interp == .Bezier)
	testing.expectf(t, abs((fc.keys[1].out_dv / fc.keys[1].out_dt) - 2.0) < 1e-3, "Hermite -> Bezier must preserve slope")
}
