package cad_csg_editor

// Interactive modal CAD/CSG tools: WorkPlane grid, Spline Sketch, Box Primitive, Push-Pull, Blast, Slicer & Soft Deform Brush.

import "base:runtime"
import "core:fmt"
import "core:math"
import "core:math/linalg"
import im "haati:external/odin-imgui"
import engine "haati:engine"
import "haati:engine/gizmos"
import input "haati:engine/input"
import "haati:editor/handles"
import "haati:editor/undo"
import cad_csg "haati:packages/cad_csg"
import physics3d "haati:packages/physics3d"

@(private = "package")
_draw_workplane_grid :: proc() {
	gizmos.in_world_space()
	gizmos.with_depth_test(true)

	o := _ed.plane.origin
	u := _ed.plane.u_axis
	v := _ed.plane.v_axis
	ext := _ed.grid_half_ext
	step := max(_ed.snap_step, 0.25)
	steps := int(math.round(ext / step))

	_, u_col := _world_axis_info(u)
	_, v_col := _world_axis_info(v)

	for i := -steps; i <= steps; i += 1 {
		dist := f32(i) * step
		is_major := (i == 0) || (abs(i) % 4 == 0)
		if i == 0 {
			gizmos.with_color(u_col)
			gizmos.line(o - u * ext, o + u * ext)
			gizmos.with_color(v_col)
			gizmos.line(o - v * ext, o + v * ext)
		} else {
			alpha: f32 = 0.34 if is_major else 0.14
			col := [4]f32{0.35, 0.78, 0.95, alpha} if _ed.plane.is_custom else [4]f32{0.58, 0.64, 0.72, alpha}
			gizmos.with_color(col)
			gizmos.line(o + v * dist - u * ext, o + v * dist + u * ext)
			gizmos.line(o + u * dist - v * ext, o + u * dist + v * ext)
		}
	}

	gizmos.with_color({1.0, 0.72, 0.18, 0.95} if _ed.plane_locked else {1.0, 0.85, 0.20, 0.72})
	gizmos.line(o, o + _ed.plane.normal * 0.8)
}

// Draws the 3D Polar Protractor Arc & Ray strictly from the placed anchor point + Magnetic OSNAP marker!
@(private = "package")
_draw_axis_snap_guide :: proc() {
	if _ed.draft_stage == .Extruding_Height || _ed.push_active do return
	if _ed.sub_tool != .Spline_Poly_Sketch && _ed.sub_tool != .Box_Primitive do return

	gizmos.in_world_space()
	gizmos.with_depth_test(false)

	// 1. Magnetic OSNAP Marker (`□ Vertex`, `△ Midpoint`, `◎ Center`)
	if _ed.osnap_active {
		p := _ed.osnap_world_pt
		n := _ed.plane.normal
		u := _ed.plane.u_axis
		v := _ed.plane.v_axis
		switch _ed.osnap_kind {
		case .None:
		case .Vertex:
			gizmos.with_color({0.20, 1.0, 0.48, 1.0})
			gizmos.wire_box(p, {0.20, 0.20, 0.20})
			_draw_3d_tracked_pill(p + n * 0.26, "Vertex", {0.25, 1.0, 0.55, 1.0})
		case .Midpoint:
			gizmos.with_color({0.25, 0.94, 1.0, 1.0})
			s: f32 = 0.13
			t0 := p + v * s
			t1 := p - v * (s * 0.7) - u * s
			t2 := p - v * (s * 0.7) + u * s
			gizmos.line(t0, t1)
			gizmos.line(t1, t2)
			gizmos.line(t2, t0)
			_draw_3d_tracked_pill(p + n * 0.26, "Midpoint", {0.32, 0.95, 1.0, 1.0})
		case .Face_Center:
			gizmos.with_color({1.0, 0.84, 0.22, 1.0})
			gizmos.wire_circle(p, n, 0.14, 18)
			_draw_3d_tracked_pill(p + n * 0.26, "Center", {1.0, 0.86, 0.28, 1.0})
		}
	}

	if !_ed.snap_guide_active do return

	from := _ed.snap_guide_from
	dir  := _ed.snap_guide_dir
	u    := _ed.plane.u_axis
	v    := _ed.plane.v_axis

	// 2. Outward Polar Ray starting AT `from` (plus subtle faint back-extension)
	faint_col := _ed.snap_guide_col
	faint_col.a *= 0.26
	gizmos.with_color(faint_col)
	gizmos.line(from - dir * 2.0, from)
	gizmos.with_color(_ed.snap_guide_col)
	gizmos.line(from, from + dir * max(_ed.polar_radial_len + 2.5, 5.0))

	// 3. 3D Polar Protractor Reference Arc & Configured Ticks centered at `from`!
	if _ed.polar_arc_active {
		arc_r := clamp(_ed.polar_radial_len * 0.38, 0.32, 1.35)
		// Subtle 360° protractor tick ring matching configured Polar step (capped at 72 ticks)
		gizmos.with_color({0.75, 0.84, 0.95, 0.30})
		gizmos.wire_circle(from, _ed.plane.normal, arc_r, 36)
		tick_step := clamp(_ed.polar_step_deg, 5.0, 90.0)
		num_ticks := clamp(int(math.round(360.0 / tick_step)), 4, 72)
		for tk := 0; tk < num_ticks; tk += 1 {
			ang_t := f32(tk) * (360.0 / f32(num_ticks)) * (math.PI / 180.0)
			td := u * math.cos(ang_t) + v * math.sin(ang_t)
			in_r := arc_r * (0.86 if (tk % 3 == 0) else 0.92)
			gizmos.line(from + td * in_r, from + td * arc_r)
		}
		// 0° reference baseline tick
		gizmos.with_color({1.0, 0.42, 0.42, 0.65})
		gizmos.line(from, from + u * (arc_r * 1.15))

		// Swept angle arc from `0°` to `_ed.polar_snapped_deg`
		gizmos.with_color(_ed.snap_guide_col)
		segs :: 16
		end_rad := _ed.polar_snapped_deg * (math.PI / 180.0)
		for s_i in 0 ..< segs {
			a0 := (f32(s_i) / f32(segs)) * end_rad
			a1 := (f32(s_i + 1) / f32(segs)) * end_rad
			p0 := from + (u * math.cos(a0) + v * math.sin(a0)) * (arc_r * 0.72)
			p1 := from + (u * math.cos(a1) + v * math.sin(a1)) * (arc_r * 0.72)
			gizmos.line(p0, p1)
		}
	}

	if len(_ed.snap_guide_label) > 0 && _ed.hover_valid {
		_draw_3d_tracked_pill(_ed.hover_snapped + _ed.plane.normal * 0.28, _ed.snap_guide_label, _ed.snap_guide_col)
	}
}

@(private = "package")
_find_hovered_sketch_point :: proc(hover_uv: [2]f32) -> int {
	thresh := max(_ed.snap_step * 0.45, 0.22)
	thresh_sq := thresh * thresh
	for p, i in _ed.sketch_points {
		if linalg.length2(p.uv - hover_uv) <= thresh_sq {
			return i
		}
	}
	return -1
}

@(private = "package")
_toggle_sketch_point_curve_mode :: proc(idx: int) {
	n := len(_ed.sketch_points)
	if idx < 0 || idx >= n do return
	pt := &_ed.sketch_points[idx]
	if pt.smooth || pt.has_bezier {
		pt.smooth = false
		pt.has_bezier = false
		pt.tangent_in_uv = {}
		pt.tangent_out_uv = {}
		return
	}
	pt.smooth = true
	pt.has_bezier = true
	pt.tension = _ed.sketch_tension
	prev_uv := _ed.sketch_points[(idx - 1 + n) % n].uv if (n >= 2 && (!_ed.spline_wall_strip || idx > 0)) else pt.uv
	next_uv := _ed.sketch_points[(idx + 1) % n].uv     if (n >= 2 && (!_ed.spline_wall_strip || idx + 1 < n)) else pt.uv
	chord := next_uv - prev_uv
	chord_len := linalg.length(chord)
	tan_dir := (chord / chord_len) if chord_len > 1e-4 else [2]f32{1, 0}
	lp := linalg.length(pt.uv - prev_uv)
	ln := linalg.length(next_uv - pt.uv)
	d_prev := lp if lp > 1e-4 else f32(0.8)
	d_next := ln if ln > 1e-4 else f32(0.8)
	scale := (1.0 - clamp(_ed.sketch_tension, 0.0, 0.85)) * 0.38
	h_len := clamp(min(d_prev, d_next) * scale, 0.18, 2.5)
	pt.tangent_out_uv = tan_dir * h_len
	pt.tangent_in_uv  = -tan_dir * h_len
}

@(private = "package")
_find_hovered_bezier_handle :: proc(hover_uv: [2]f32) -> (pt_idx: int, handle_kind: i8) {
	idx := _ed.sketch_selected_pt
	if idx < 0 || idx >= len(_ed.sketch_points) do return -1, 0
	pt := _ed.sketch_points[idx]
	if !pt.has_bezier do return -1, 0
	thresh_sq := math.pow(max(_ed.snap_step * 0.42, 0.20), 2)
	if linalg.length2((pt.uv + pt.tangent_out_uv) - hover_uv) <= thresh_sq {
		return idx, 2
	}
	if linalg.length2((pt.uv + pt.tangent_in_uv) - hover_uv) <= thresh_sq {
		return idx, 1
	}
	return -1, 0
}

@(private = "package")
_sketch_eval_segment_midpoint :: proc(seg_idx: int) -> [2]f32 {
	n := len(_ed.sketch_points)
	if n < 2 do return {}
	p1 := _ed.sketch_points[seg_idx]
	p2 := _ed.sketch_points[(seg_idx + 1) % n]
	if p1.has_bezier || p2.has_bezier {
		chord := p2.uv - p1.uv
		c0 := p1.uv
		c1 := p1.uv + p1.tangent_out_uv if p1.has_bezier else (p1.uv + chord * (0.25 if p1.smooth else 0.0))
		c2 := p2.uv + p2.tangent_in_uv  if p2.has_bezier else (p2.uv - chord * (0.25 if p2.smooth else 0.0))
		c3 := p2.uv
		return 0.125 * c0 + 0.375 * c1 + 0.375 * c2 + 0.125 * c3
	}
	if !p1.smooth && !p2.smooth {
		return (p1.uv + p2.uv) * 0.5
	}
	closed := !_ed.spline_wall_strip
	p0 := _ed.sketch_points[(seg_idx - 1 + n) % n] if (closed || seg_idx > 0) else p1
	p3 := _ed.sketch_points[(seg_idx + 2) % n]     if (closed || seg_idx + 2 < n) else p2
	tension := clamp((p1.tension + p2.tension) * 0.5, 0.0, 0.85)
	scale := (1.0 - tension) * 0.5
	m1 := (p2.uv - p0.uv) * scale if p1.smooth else (p2.uv - p1.uv) * 0.5
	m2 := (p3.uv - p1.uv) * scale if p2.smooth else (p2.uv - p1.uv) * 0.5
	return 0.5 * p1.uv + 0.125 * m1 + 0.5 * p2.uv - 0.125 * m2
}

@(private = "package")
_find_hovered_sketch_midpoint :: proc(hover_uv: [2]f32) -> (seg_idx: int, mid_uv: [2]f32) {
	n := len(_ed.sketch_points)
	if n < 2 do return -1, {}
	seg_count := (n - 1) if _ed.spline_wall_strip else n
	thresh_sq := math.pow(max(_ed.snap_step * 0.40, 0.20), 2)
	for i in 0 ..< seg_count {
		mid := _sketch_eval_segment_midpoint(i)
		if linalg.length2(mid - hover_uv) <= thresh_sq {
			return i, mid
		}
	}
	return -1, {}
}

// Initializes 3D Ray-to-Axis extrusion from the 2D sketch's centroid along `_ed.plane.normal`.
@(private = "package")
_begin_spline_extrude_stage :: proc(ray: engine.Ray) {
	c2d: [2]f32
	for p in _ed.sketch_points do c2d += p.uv
	if len(_ed.sketch_points) > 0 do c2d /= f32(len(_ed.sketch_points))
	_ed.extrude_axis_origin    = _ed.plane.origin + _ed.plane.u_axis * c2d.x + _ed.plane.v_axis * c2d.y
	_ed.extrude_start_s        = _ray_closest_dist_along_axis(ray, _ed.extrude_axis_origin, _ed.plane.normal)
	_ed.extrude_height         = _default_extrude_height()
	_ed.hud_angle_field_active = false
	_ed.hud_locked_len_valid   = false
	_ed.draft_stage            = .Extruding_Height
}

// ============================================================================
// TOOL 1: 2D POLYLINE / BEZIER & CATMULL-ROM SPLINE SKETCHER & EXTRUDER
// ============================================================================

@(private = "package")
_update_and_draw_spline_sketch_tool :: proc(
	ray:         engine.Ray,
	wp_ok:       bool,
	wp_pt:       [3]f32,
	wp_uv:       [2]f32,
	shift_held:  bool,
	lmb_clicked: bool,
	lmb_down:    bool,
	rmb_clicked: bool,
) {
	_ = wp_pt
	min_extrude_pts := 2 if _ed.spline_wall_strip else 3

	// `Backspace` (when not typing a numeric override): returns from 3D Extrude -> Editable 2D Spline, or undoes last 2D step!
	if _ed.num_len == 0 && !_ed.hud_locked_len_valid && _key_just_pressed(.BACKSPACE, .Backspace) {
		if _ed.draft_stage == .Extruding_Height {
			_ed.draft_stage = .Editing_Profile_2D
			return
		} else if len(_ed.sketch_points) > 0 {
			if cad_sketch_can_undo() {
				cad_sketch_undo()
			} else {
				pop(&_ed.sketch_points)
				if len(_ed.sketch_points) == 0 do _ed.draft_stage = .Idle
			}
			return
		}
	}

	// `Delete` in Editable 2D Spline stage removes the currently selected control point (with Undo)
	if _ed.draft_stage == .Editing_Profile_2D && _key_just_pressed(.DELETE, .Delete) &&
	   _ed.sketch_selected_pt >= 0 && _ed.sketch_selected_pt < len(_ed.sketch_points) &&
	   len(_ed.sketch_points) > min_extrude_pts {
		_sketch_push_undo()
		ordered_remove(&_ed.sketch_points, _ed.sketch_selected_pt)
		if _ed.sketch_selected_pt >= len(_ed.sketch_points) {
			_ed.sketch_selected_pt = len(_ed.sketch_points) - 1
		}
		return
	}

	// Poll keyboard numeric overrides (`3.5` + Enter, `3.5` + Tab + `30` + Enter, or `3.5,2.0` + Enter)
	if _poll_numeric_keyboard_input() {
		if _ed.draft_stage == .Extruding_Height {
			_commit_drafted_spline_profile_brush()
			return
		}
	}

	if _ed.draft_stage != .Extruding_Height {
		// Enter or Space advances: Drawing -> Editable 2D Spline -> 3D Extrude!
		if (_key_just_pressed(.RETURN, .Enter) || _key_just_pressed(.KP_ENTER, .KeypadEnter) || _key_just_pressed(.SPACE, .Space)) &&
		   len(_ed.sketch_points) >= min_extrude_pts {
			if _ed.draft_stage == .Editing_Profile_2D {
				_begin_spline_extrude_stage(ray)
			} else {
				_ed.draft_stage = .Editing_Profile_2D
				if _ed.sketch_selected_pt < 0 do _ed.sketch_selected_pt = 0
			}
			return
		}

		if wp_ok {
			hovered_idx := _find_hovered_sketch_point(wp_uv)
			bz_pt, bz_handle := _find_hovered_bezier_handle(wp_uv)

			// Right-Click on an existing point toggles Sharp Corner <-> Editable Bezier Curve!
			if hovered_idx >= 0 && rmb_clicked {
				_sketch_push_undo()
				_ed.sketch_selected_pt = hovered_idx
				_toggle_sketch_point_curve_mode(hovered_idx)
			}

			// Dragging an existing control point OR Bezier tangent handle (`shift_held` breaks tangent symmetry)
			if _ed.sketch_drag_pt_idx >= 0 {
				handles.claim_mouse(true)
				if lmb_down && _ed.sketch_drag_pt_idx < len(_ed.sketch_points) {
					pt := &_ed.sketch_points[_ed.sketch_drag_pt_idx]
					if _ed.sketch_drag_handle == 1 {
						pt.has_bezier = true
						pt.smooth = true
						pt.tangent_in_uv = wp_uv - pt.uv
						if !shift_held {
							pt.tangent_out_uv = -pt.tangent_in_uv
						}
					} else if _ed.sketch_drag_handle == 2 {
						pt.has_bezier = true
						pt.smooth = true
						pt.tangent_out_uv = wp_uv - pt.uv
						if !shift_held {
							pt.tangent_in_uv = -pt.tangent_out_uv
						}
					} else {
						pt.uv = wp_uv
					}
				} else {
					_ed.sketch_drag_pt_idx = -1
					_ed.sketch_drag_handle = 0
				}
			} else if lmb_clicked {
				handles.claim_mouse(true)
				if bz_pt >= 0 && bz_handle != 0 {
					_sketch_push_undo()
					_ed.sketch_drag_pt_idx = bz_pt
					_ed.sketch_drag_handle = bz_handle
				} else if !_ed.spline_wall_strip && _ed.draft_stage == .Drawing_Footprint && hovered_idx == 0 && len(_ed.sketch_points) >= 3 {
					// Closing loop on P0 enters Editable 2D Spline mode before 3D Extrude!
					_ed.draft_stage = .Editing_Profile_2D
					_ed.sketch_selected_pt = 0
				} else if hovered_idx >= 0 {
					_sketch_push_undo()
					_ed.sketch_selected_pt = hovered_idx
					_ed.sketch_drag_pt_idx = hovered_idx
					_ed.sketch_drag_handle = 0
				} else if _ed.draft_stage == .Editing_Profile_2D {
					seg_idx, mid_uv := _find_hovered_sketch_midpoint(wp_uv)
					if seg_idx >= 0 {
						_sketch_push_undo()
						new_pt := cad_csg.CSG_Profile_Point{
							uv      = mid_uv,
							smooth  = _ed.sketch_next_smooth,
							tension = _ed.sketch_tension,
						}
						ins_idx := seg_idx + 1
						inject_at(&_ed.sketch_points, ins_idx, new_pt)
						_ed.sketch_selected_pt = ins_idx
						_ed.sketch_drag_pt_idx = ins_idx
						_ed.sketch_drag_handle = 0
					}
				} else {
					_sketch_push_undo()
					append(&_ed.sketch_points, cad_csg.CSG_Profile_Point{
						uv      = wp_uv,
						smooth  = _ed.sketch_next_smooth,
						tension = _ed.sketch_tension,
					})
					_ed.sketch_selected_pt     = len(_ed.sketch_points) - 1
					_ed.hud_angle_field_active = false
					_ed.hud_locked_len_valid   = false
					_ed.draft_stage = .Drawing_Footprint
				}
			}
		}
	} else {
		// Phase 3: Extruding 3D Height along WorkPlane Normal using 3D Ray-to-Axis projection!
		handles.claim_mouse(false)
		cur_s := _ray_closest_dist_along_axis(ray, _ed.extrude_axis_origin, _ed.plane.normal)
		raw_h := cur_s - _ed.extrude_start_s
		if abs(raw_h) < 0.05 {
			raw_h = _default_extrude_height()
		}
		snapped_h := raw_h if im.GetIO().KeyAlt else _snap_scalar(raw_h, _ed.snap_step)
		if abs(snapped_h) < _ed.snap_step && !im.GetIO().KeyAlt {
			snapped_h = -_ed.snap_step if (_ed.brush_op == .Subtract || raw_h < 0) else _ed.snap_step
		}
		_ed.extrude_height = snapped_h

		if lmb_clicked || _key_just_pressed(.RETURN, .Enter) || _key_just_pressed(.KP_ENTER, .KeypadEnter) {
			_commit_drafted_spline_profile_brush()
			return
		}
	}

	_draw_spline_sketch_preview(wp_ok, wp_uv)
}

@(private = "package")
_draw_spline_sketch_preview :: proc(wp_ok: bool, wp_uv: [2]f32) {
	gizmos.in_world_space()
	gizmos.with_depth_test(false)

	o := _ed.plane.origin
	u := _ed.plane.u_axis
	v := _ed.plane.v_axis
	n := _ed.plane.normal

	// Draw cursor snap marker during Drawing_Footprint / Idle
	if wp_ok && (_ed.draft_stage == .Idle || _ed.draft_stage == .Drawing_Footprint) {
		pt3 := o + u * wp_uv.x + v * wp_uv.y
		marker_col := [4]f32{1.0, 0.78, 0.22, 0.95} if _ed.sketch_next_smooth else [4]f32{0.25, 0.92, 1.0, 0.95}
		gizmos.with_color(marker_col)
		if _ed.sketch_next_smooth {
			gizmos.solid_sphere(pt3, 0.08)
		} else {
			gizmos.wire_box(pt3, {0.14, 0.14, 0.14})
		}
	}

	if len(_ed.sketch_points) == 0 do return

	preview_pts := make([dynamic]cad_csg.CSG_Profile_Point, 0, len(_ed.sketch_points) + 1, context.temp_allocator)
	append(&preview_pts, .._ed.sketch_points[:])
	is_closed := (_ed.draft_stage == .Extruding_Height || _ed.draft_stage == .Editing_Profile_2D) && !_ed.spline_wall_strip
	if _ed.draft_stage == .Drawing_Footprint && wp_ok && _ed.sketch_drag_pt_idx < 0 {
		if !_ed.spline_wall_strip && len(preview_pts) >= 3 && linalg.length(wp_uv - preview_pts[0].uv) <= max(_ed.snap_step * 0.45, 0.22) {
			is_closed = true
		} else {
			append(&preview_pts, cad_csg.CSG_Profile_Point{
				uv      = wp_uv,
				smooth  = _ed.sketch_next_smooth,
				tension = _ed.sketch_tension,
			})
		}
	}

	curve_col := [4]f32{0.22, 0.95, 0.55, 0.95} if _ed.brush_op == .Add else [4]f32{1.0, 0.32, 0.28, 0.98}
	gizmos.with_color(curve_col)

	if _ed.spline_wall_strip && len(preview_pts) >= 2 {
		wall_pts := _build_wall_strip_polygon_2d(preview_pts[:], _ed.spline_wall_thickness, context.temp_allocator)
		wn := len(wall_pts)
		for i in 0 ..< wn {
			pa := wall_pts[i].uv
			pb := wall_pts[(i + 1) % wn].uv
			p0 := o + u * pa.x + v * pa.y
			p1 := o + u * pb.x + v * pb.y
			gizmos.line(p0, p1)
			if _ed.draft_stage == .Extruding_Height {
				h := _ed.extrude_height
				gizmos.line(p0 + n * h, p1 + n * h)
				gizmos.line(p0, p0 + n * h)
			}
		}
	} else {
		poly2d := cad_csg.csg_eval_profile_2d(preview_pts[:], is_closed, 8, context.temp_allocator)
		seg_limit := len(poly2d) if is_closed else max(len(poly2d) - 1, 0)
		for i in 0 ..< seg_limit {
			pa := poly2d[i]
			pb := poly2d[(i + 1) % len(poly2d)]
			p0 := o + u * pa.x + v * pa.y
			p1 := o + u * pb.x + v * pb.y
			gizmos.line(p0, p1)

			if _ed.draft_stage == .Extruding_Height {
				h := _ed.extrude_height
				gizmos.line(p0 + n * h, p1 + n * h)
				if i % 2 == 0 {
					gizmos.line(p0, p0 + n * h)
				}
			}
		}
	}

	// Control points + selected Bezier handles + segment midpoint `+` insert handles in Editing_Profile_2D
	for cp, idx in _ed.sketch_points {
		cp3 := o + u * cp.uv.x + v * cp.uv.y
		is_sel := (idx == _ed.sketch_selected_pt && _ed.draft_stage == .Editing_Profile_2D)
		if is_sel {
			gizmos.with_color({1.0, 0.36, 0.92, 1.0})
			gizmos.solid_sphere(cp3, 0.12)
		} else if idx == 0 {
			gizmos.with_color({0.20, 1.0, 0.45, 1.0})
			gizmos.solid_sphere(cp3, 0.11)
		} else if cp.smooth || cp.has_bezier {
			gizmos.with_color({1.0, 0.78, 0.20, 0.95})
			gizmos.solid_sphere(cp3, 0.085)
		} else {
			gizmos.with_color({0.25, 0.90, 1.0, 0.95})
			gizmos.wire_box(cp3, {0.14, 0.14, 0.14})
		}

		if (is_sel || _ed.draft_stage == .Editing_Profile_2D) && cp.has_bezier {
			hin3  := o + u * (cp.uv.x + cp.tangent_in_uv.x)  + v * (cp.uv.y + cp.tangent_in_uv.y)
			hout3 := o + u * (cp.uv.x + cp.tangent_out_uv.x) + v * (cp.uv.y + cp.tangent_out_uv.y)
			gizmos.with_color({1.0, 0.62, 0.18, 0.85} if is_sel else {1.0, 0.62, 0.18, 0.35})
			gizmos.line(hin3, cp3)
			gizmos.line(cp3, hout3)
			if is_sel {
				gizmos.with_color({0.98, 0.44, 0.96, 1.0})
				gizmos.wire_box(hin3,  {0.11, 0.11, 0.11})
				gizmos.wire_box(hout3, {0.11, 0.11, 0.11})
			}
		}
	}

	if _ed.draft_stage == .Editing_Profile_2D && len(_ed.sketch_points) >= 2 {
		seg_count := (len(_ed.sketch_points) - 1) if _ed.spline_wall_strip else len(_ed.sketch_points)
		hov_seg := -1
		if wp_ok {
			hov_seg, _ = _find_hovered_sketch_midpoint(wp_uv)
		}
		for si in 0 ..< seg_count {
			mid_uv := _sketch_eval_segment_midpoint(si)
			mid_3d := o + u * mid_uv.x + v * mid_uv.y
			gizmos.with_color({0.25, 1.0, 0.75, 1.0} if si == hov_seg else {0.62, 0.82, 0.92, 0.65})
			gizmos.wire_circle(mid_3d, n, 0.085 if si == hov_seg else 0.06, 12)
			if si == hov_seg {
				_draw_3d_tracked_pill(mid_3d + n * 0.22, "+ Insert Pt", {0.32, 1.0, 0.76, 1.0})
			}
		}
	}

	// Crisp, non-verbose numeric 3D callouts
	if _ed.draft_stage == .Extruding_Height {
		base_c := _ed.extrude_axis_origin
		top_c  := base_c + n * _ed.extrude_height
		gizmos.with_color({1.0, 0.88, 0.22, 1.0})
		gizmos.line(base_c, top_c)
		gizmos.solid_sphere(top_c, 0.11)
		h_lbl := fmt.tprintf("H: %+.2f m", _ed.extrude_height)
		_draw_3d_tracked_pill((base_c + top_c) * 0.5, h_lbl, {0.35, 1.0, 0.55, 1.0} if _ed.brush_op == .Add else {1.0, 0.42, 0.38, 1.0})
	} else if _ed.draft_stage == .Drawing_Footprint && wp_ok && len(_ed.sketch_points) > 0 {
		last_uv := _ed.sketch_points[len(_ed.sketch_points) - 1].uv
		du := wp_uv.x - last_uv.x
		dv := wp_uv.y - last_uv.y
		seg_len := math.sqrt(du * du + dv * dv)
		ang_deg := math.atan2(dv, du) * (180.0 / math.PI)
		mid_uv := (last_uv + wp_uv) * 0.5
		mid_3d := o + u * mid_uv.x + v * mid_uv.y
		seg_lbl := fmt.tprintf("%.2f m  (%+.1f°)", seg_len, ang_deg)
		_draw_3d_tracked_pill(mid_3d, seg_lbl, {0.55, 0.92, 1.0, 1.0})

		if !_ed.spline_wall_strip && len(_ed.sketch_points) >= 3 && linalg.length(wp_uv - _ed.sketch_points[0].uv) <= max(_ed.snap_step * 0.45, 0.22) {
			p0_3d := o + u * _ed.sketch_points[0].uv.x + v * _ed.sketch_points[0].uv.y
			_draw_3d_tracked_pill(p0_3d + n * 0.24, "Edit 2D Spline", {0.35, 1.0, 0.58, 1.0})
		}
	}

	if _ed.num_len > 0 || _ed.hud_locked_len_valid {
		num_str := string(_ed.num_buf[:_ed.num_len])
		tag := fmt.tprintf("Ang: %s_°", num_str) if _ed.hud_angle_field_active else fmt.tprintf("L: %s_ m", num_str)
		_draw_3d_tracked_pill(o + u * wp_uv.x + v * wp_uv.y + n * 0.42, tag, {1.0, 0.65, 1.0, 1.0})
	}
}

// ============================================================================
// TOOL 2: BOX / PRIMITIVE BUILDER (With 3D Ray-Axis Extrusion & Boolean Cut Penetration)
// ============================================================================

@(private = "package")
_update_and_draw_box_primitive_tool :: proc(
	ray:         engine.Ray,
	wp_ok:       bool,
	wp_pt:       [3]f32,
	wp_uv:       [2]f32,
	lmb_clicked: bool,
	lmb_down:    bool,
) {
	if _ed.draft_stage != .Idle {
		if _poll_numeric_keyboard_input() {
			_commit_drafted_box_brush()
			_ed.draft_stage = .Idle
			_ed.footprint_dragged = false
			return
		}
	}

	switch _ed.draft_stage {
	case .Idle, .Editing_Profile_2D:
		if wp_ok {
			gizmos.in_world_space()
			gizmos.with_depth_test(false)
			gizmos.with_color({0.25, 0.92, 1.0, 0.95})
			gizmos.solid_sphere(wp_pt, 0.08)
			if lmb_clicked {
				handles.claim_mouse(true)
				_ed.start_uv = wp_uv
				_ed.curr_uv = wp_uv + {_ed.snap_step, _ed.snap_step}
				_ed.extrude_height = _default_extrude_height()
				_ed.num_len = 0
				_ed.footprint_dragged = false
				_ed.draft_stage = .Drawing_Footprint
			}
		}

	case .Drawing_Footprint:
		handles.claim_mouse(lmb_down)
		if wp_ok {
			_ed.curr_uv = wp_uv
			if lmb_down && linalg.length(wp_uv - _ed.start_uv) >= max(_ed.snap_step * 0.45, 0.15) {
				_ed.footprint_dragged = true
			}
		}
		// Supports BOTH Click+Drag+Release footprint AND Click-Corner-A -> Click-Corner-B!
		if (_ed.footprint_dragged && !lmb_down) || (!_ed.footprint_dragged && lmb_clicked) {
			mid_uv := (_ed.start_uv + _ed.curr_uv) * 0.5
			_ed.extrude_axis_origin = _ed.plane.origin + _ed.plane.u_axis * mid_uv.x + _ed.plane.v_axis * mid_uv.y
			_ed.extrude_start_s     = _ray_closest_dist_along_axis(ray, _ed.extrude_axis_origin, _ed.plane.normal)
			_ed.extrude_height      = _default_extrude_height()
			_ed.draft_stage         = .Extruding_Height
		}

	case .Extruding_Height:
		handles.claim_mouse(false)
		cur_s := _ray_closest_dist_along_axis(ray, _ed.extrude_axis_origin, _ed.plane.normal)
		raw_h := cur_s - _ed.extrude_start_s
		if abs(raw_h) < 0.05 {
			raw_h = _default_extrude_height()
		}
		snapped_h := _snap_scalar(raw_h, _ed.snap_step)
		if abs(snapped_h) < _ed.snap_step {
			snapped_h = -_ed.snap_step if (_ed.brush_op == .Subtract || raw_h < 0) else _ed.snap_step
		}
		_ed.extrude_height = snapped_h

		if lmb_clicked || _key_just_pressed(.RETURN, .Enter) || _key_just_pressed(.KP_ENTER, .KeypadEnter) {
			_commit_drafted_box_brush()
			_ed.draft_stage = .Idle
			_ed.footprint_dragged = false
		}
	}

	if _ed.draft_stage != .Idle {
		_draw_box_draft_preview()
	}
}

@(private = "package")
_draw_box_draft_preview :: proc() {
	u_min := min(_ed.start_uv.x, _ed.curr_uv.x)
	u_max := max(_ed.start_uv.x, _ed.curr_uv.x)
	v_min := min(_ed.start_uv.y, _ed.curr_uv.y)
	v_max := max(_ed.start_uv.y, _ed.curr_uv.y)
	step := max(_ed.snap_step, 0.1)
	if u_max - u_min < step * 0.5 do u_max = u_min + step
	if v_max - v_min < step * 0.5 do v_max = v_min + step

	w_u := u_max - u_min
	d_v := v_max - v_min
	diag := math.sqrt(w_u * w_u + d_v * d_v)

	o := _ed.plane.origin
	u := _ed.plane.u_axis
	v := _ed.plane.v_axis
	n := _ed.plane.normal

	c00 := o + u * u_min + v * v_min
	c10 := o + u * u_max + v * v_min
	c11 := o + u * u_max + v * v_max
	c01 := o + u * u_min + v * v_max

	gizmos.in_world_space()
	gizmos.with_depth_test(false)

	wire_col := [4]f32{0.22, 0.92, 0.48, 0.95} if _ed.brush_op == .Add else [4]f32{1.0, 0.28, 0.24, 0.98}
	gizmos.with_color(wire_col)

	gizmos.line(c00, c10)
	gizmos.line(c10, c11)
	gizmos.line(c11, c01)
	gizmos.line(c01, c00)

	gizmos.with_color({1.0, 0.84, 0.22, 0.70})
	gizmos.line(c00, c11)

	h_n := _ed.extrude_height if _ed.draft_stage == .Extruding_Height else f32(0.0)
	if _ed.draft_stage == .Extruding_Height {
		t00 := c00 + n * h_n
		t10 := c10 + n * h_n
		t11 := c11 + n * h_n
		t01 := c01 + n * h_n
		gizmos.with_color(wire_col)
		gizmos.line(t00, t10)
		gizmos.line(t10, t11)
		gizmos.line(t11, t01)
		gizmos.line(t01, t00)
		gizmos.line(c00, t00)
		gizmos.line(c10, t10)
		gizmos.line(c11, t11)
		gizmos.line(c01, t01)

		// Draw X-Ray diagonal cross on cut faces when Boolean Subtracting so the cutout is unmistakable!
		if _ed.brush_op == .Subtract {
			gizmos.with_color({1.0, 0.20, 0.18, 0.85})
			gizmos.line(t00, t11)
			gizmos.line(t10, t01)
			gizmos.line(c00, t11)
		}
	}

	u_name, _ := _world_axis_info(u)
	v_name, _ := _world_axis_info(v)
	_draw_3d_tracked_pill((c00 + c10) * 0.5, fmt.tprintf("%s: %.2f m", u_name, w_u), {1.0, 0.48, 0.48, 1.0})
	_draw_3d_tracked_pill((c10 + c11) * 0.5, fmt.tprintf("%s: %.2f m", v_name, d_v), {0.48, 0.78, 1.0, 1.0})
	_draw_3d_tracked_pill((c00 + c11) * 0.5, fmt.tprintf("Diag: %.2f m", diag), {1.0, 0.86, 0.35, 1.0})

	if _ed.draft_stage == .Extruding_Height {
		op_tag := "+ADD" if _ed.brush_op == .Add else "-CUT HOLE"
		mid_h := c11 + n * (h_n * 0.5)
		_draw_3d_tracked_pill(mid_h, fmt.tprintf("%s  H: %.2f m (Click/Enter)", op_tag, h_n), {0.35, 1.0, 0.55, 1.0} if _ed.brush_op == .Add else {1.0, 0.42, 0.38, 1.0})
	}

	if _ed.num_len > 0 {
		num_str := string(_ed.num_buf[:_ed.num_len])
		_draw_3d_tracked_pill(c00 + n * (h_n + 0.4), fmt.tprintf("Typed: %s_ (Enter)", num_str), {1.0, 0.65, 1.0, 1.0})
	}
}

// ============================================================================
// TOOL 3: BLENDER-STYLE FACE EXTRUDE / INTRUDE + AXIS SELECTION (`Normal`, `X`, `Y`, `Z`, `Free`)
// Works on BOTH Polygon Meshes (`Editable_Poly_Mesh` / `MeshFilter`) AND `CSGVolume` Brushes!
// ============================================================================

@(private = "package")
_update_and_draw_face_push_pull :: proc(
	ray:         engine.Ray,
	hit_mesh:    bool,
	hit_pos:     [3]f32,
	hit_norm:    [3]f32,
	hit_vol:     ^cad_csg.CSGVolume,
	hit_b_idx:   int,
	lmb_clicked: bool,
	lmb_down:    bool,
) {
	// Allow typing an exact extrude/intrude distance while dragging or after selecting a face!
	if _ed.push_active {
		if _poll_numeric_keyboard_input() {
			return
		}
	}

	if !_ed.push_active {
		// 1. First check if the cursor ray hits a Polygon Mesh (`MeshFilter` / `Editable_Poly_Mesh`) face!
		if poly_tH, poly_fi, poly_t, poly_hit_p, poly_norm, poly_ok := _raycast_scene_poly_mesh_for_extrude(ray); poly_ok && (!hit_mesh || poly_t <= linalg.length(hit_pos - ray.origin) + 0.02) {
			tw_poly := engine.transform_world(poly_tH)
			origin := tw_poly.position
			ax_dir, ax_lbl, ax_col := _resolve_extrude_axis_dir(poly_norm)

			gizmos.in_world_space()
			gizmos.with_depth_test(false)

			// Draw highlighted polygon face ring + extrusion axis guide line
			if poly_fi >= 0 && poly_fi < len(_mesh_ed.faces) {
				pf := _mesh_ed.faces[poly_fi]
				m := len(pf.verts)
				gizmos.with_color({1.0, 0.85, 0.18, 0.98})
				for i in 0 ..< m {
					va := origin + _mesh_ed.verts[pf.verts[i]]
					vb := origin + _mesh_ed.verts[pf.verts[(i + 1) % m]]
					gizmos.line(va, vb)
				}
			}
			gizmos.with_color(ax_col)
			gizmos.line(poly_hit_p - ax_dir * 4.0, poly_hit_p + ax_dir * 4.0)
			gizmos.wire_circle(poly_hit_p, poly_norm, 0.28, 20)
			gizmos.solid_sphere(poly_hit_p + ax_dir * 0.65, 0.08)

			_draw_3d_tracked_pill(
				poly_hit_p + poly_norm * 0.85,
				fmt.tprintf("Mesh Face #%d: Extrude (+Out) / Intrude (-In) | Axis: %s [Keys: N/X/Y/Z/G] | Inset: %.0f%%", poly_fi, ax_lbl, _ed.extrude_inset_margin * 100.0),
				ax_col,
			)

			if lmb_clicked {
				handles.claim_mouse(true)
				_begin_poly_face_interactive_extrude(poly_tH, poly_fi, poly_hit_p, poly_norm, ax_dir, ray)
			}
			return
		}

		// 2. Otherwise check if the cursor ray hits ANY `CSGVolume` Face (authored `brushes`, converted `runtime_hulls`, or compiled `chunks`)!
		if hit_mesh && hit_vol != nil {
			b_idx := hit_b_idx
			tw_hit := engine.transform_world(engine.Transform_Handle(hit_vol.owner))
			hit_m := engine.trs_matrix(tw_hit.position, tw_hit.rotation, tw_hit.scale)
			hit_det := linalg.determinant(hit_m)
			if math.is_nan(hit_det) || math.is_inf(hit_det, 0) || abs(hit_det) < 1e-12 do return
			inv_hit_m := linalg.inverse(hit_m)
			local_p := (inv_hit_m * [4]f32{hit_pos.x, hit_pos.y, hit_pos.z, 1.0}).xyz
			local_n := linalg.normalize0((linalg.transpose(hit_m) * [4]f32{hit_norm.x, hit_norm.y, hit_norm.z, 0.0}).xyz)
			if linalg.length2(local_n) < 1e-4 do local_n = {0, 1, 0}

			if (b_idx < 0 || b_idx >= len(hit_vol.brushes)) && len(hit_vol.brushes) > 0 {
				best_d := max(f32)
				for candidate, ci in hit_vol.brushes {
					d := linalg.length2(local_p - candidate.center)
					if d < best_d {
						best_d = d
						b_idx = ci
					}
				}
			}

			// Extract the exact 3D polygon (`CSG_Face_Poly`) of the hovered face on this CSGVolume!
			face_verts, face_n_loc, face_c_loc, face_col, rt_hi, rt_pi, face_ok := _extract_hovered_csg_face_poly(hit_vol, b_idx, local_p, local_n)
			ax_dir, ax_lbl, ax_col := _resolve_extrude_axis_dir(hit_norm)

			gizmos.in_world_space()
			gizmos.with_depth_test(false)
			gizmos.with_color({1.0, 0.85, 0.18, 0.98})

			// Draw the exact polygon outline of the hovered face (or a fallback quad if not extracted)
			if face_ok && len(face_verts) >= 3 {
				m := len(face_verts)
				for i in 0 ..< m {
					va := (hit_m * [4]f32{face_verts[i].x, face_verts[i].y, face_verts[i].z, 1.0}).xyz
					vb := (hit_m * [4]f32{face_verts[(i + 1) % m].x, face_verts[(i + 1) % m].y, face_verts[(i + 1) % m].z, 1.0}).xyz
					gizmos.line(va, vb)
				}
			} else {
				ft_u, ft_v := cad_csg.plane_tangent_basis(hit_norm)
				q_half: f32 = 0.45
				gizmos.line(hit_pos - ft_u * q_half - ft_v * q_half, hit_pos + ft_u * q_half - ft_v * q_half)
				gizmos.line(hit_pos + ft_u * q_half - ft_v * q_half, hit_pos + ft_u * q_half + ft_v * q_half)
				gizmos.line(hit_pos + ft_u * q_half + ft_v * q_half, hit_pos - ft_u * q_half + ft_v * q_half)
				gizmos.line(hit_pos - ft_u * q_half + ft_v * q_half, hit_pos - ft_u * q_half - ft_v * q_half)
			}
			gizmos.wire_circle(hit_pos, hit_norm, 0.30, 20)

			gizmos.with_color(ax_col)
			gizmos.line(hit_pos - ax_dir * 4.0, hit_pos + ax_dir * 4.0)
			gizmos.solid_sphere(hit_pos + ax_dir * 0.70, 0.08)

			has_brush := (b_idx >= 0 && b_idx < len(hit_vol.brushes))
			yaw_deg: f32 = hit_vol.brushes[b_idx].yaw_deg if has_brush else 0.0
			rad := math.to_radians(yaw_deg)
			cos_y := math.cos(rad)
			sin_y := math.sin(rad)
			bn := [3]f32{
				local_n.x * cos_y - local_n.z * sin_y,
				local_n.y,
				local_n.x * sin_y + local_n.z * cos_y,
			}
			ax := 0
			an := [3]f32{abs(bn.x), abs(bn.y), abs(bn.z)}
			if an.y >= an.x && an.y >= an.z {
				ax = 1
			} else if an.z >= an.x && an.z >= an.y {
				ax = 2
			}
			sgn: f32 = 1.0 if bn[ax] >= 0 else -1.0

			axis_local_vec := [3]f32{0, 0, 0}
			axis_local_vec[ax] = sgn
			rot_local_n := [3]f32{
				axis_local_vec.x * cos_y + axis_local_vec.z * sin_y,
				axis_local_vec.y,
				-axis_local_vec.x * sin_y + axis_local_vec.z * cos_y,
			}

			plane_names := [3][2]string{{"-X", "+X"}, {"-Y", "+Y"}, {"-Z", "+Z"}}
			face_tag := plane_names[ax][1 if sgn > 0 else 0]
			target_name := "CSG Hull"
			if has_brush {
				b := hit_vol.brushes[b_idx]
				target_name = b.name
				if b.primitive == .Profile_2D {
					face_tag = "Cap" if abs(linalg.dot(local_n, b.plane_normal)) > 0.65 else "Side Wall"
				}
			}
			mode_tag := "Extrude Face (+Out) / Intrude Pocket (-In)" if _ed.extrude_csg_behavior == .Extrude_Intrude_Segment else "Move Face Plane"
			_draw_3d_tracked_pill(
				hit_pos + hit_norm * 0.85,
				fmt.tprintf("%s: %s [%s] | Axis: %s [N/X/Y/Z/G, Tab=Mode]", mode_tag, target_name, face_tag, ax_lbl),
				ax_col,
			)

			if lmb_clicked {
				handles.claim_mouse(true)
				prev_alloc := context.allocator
				context.allocator = runtime.default_allocator()
				defer context.allocator = prev_alloc

				csg_history_ensure_baseline(hit_vol)
				_ed.push_active            = true
				_ed.push_is_poly_mesh      = false
				_ed.push_vol_owner         = engine.Transform_Handle(hit_vol.owner)
				_ed.push_brush_idx         = b_idx if has_brush else -1
				_ed.push_spawned_brush_idx = -1
				_ed.push_hull_idx          = rt_hi
				_ed.push_plane_idx         = rt_pi
				_ed.push_world_origin      = hit_pos
				_ed.push_world_normal      = linalg.normalize0(hit_norm)
				_ed.push_drag_axis_world   = ax_dir
				_ed.push_start_s           = _ray_closest_dist_along_axis(ray, _ed.push_world_origin, _ed.push_drag_axis_world)
				_ed.push_current_delta     = 0
				_ed.push_face_color        = face_col

				if rt_hi >= 0 && rt_hi < len(hit_vol.runtime_hulls) && rt_pi >= 0 && rt_pi < len(hit_vol.runtime_hulls[rt_hi].planes) {
					_ed.push_orig_plane_dist = hit_vol.runtime_hulls[rt_hi].planes[rt_pi].dist
				}

				// Store the exact 2D polygon profile of the clicked face for true face-only Extrude / Intrude!
				clear(&_ed.push_face_profile)
				if face_ok && len(face_verts) >= 3 {
					fn_use := linalg.normalize0(face_n_loc)
					fu, fv := cad_csg.plane_tangent_basis(fn_use)
					_ed.push_local_normal      = fn_use
					_ed.push_face_u            = fu
					_ed.push_face_v            = fv
					_ed.push_face_center_local = face_c_loc
					for v in face_verts {
						rel := v - face_c_loc
						append(&_ed.push_face_profile, cad_csg.CSG_Profile_Point{
							uv      = {linalg.dot(rel, fu), linalg.dot(rel, fv)},
							smooth  = false,
							tension = 0.25,
						})
					}
				} else {
					fn_use := linalg.normalize0(local_n)
					fu, fv := cad_csg.plane_tangent_basis(fn_use)
					_ed.push_local_normal      = fn_use
					_ed.push_face_u            = fu
					_ed.push_face_v            = fv
					_ed.push_face_center_local = local_p
					for corner in ([4][2]f32{{-0.5, -0.5}, {0.5, -0.5}, {0.5, 0.5}, {-0.5, 0.5}}) {
						append(&_ed.push_face_profile, cad_csg.CSG_Profile_Point{uv = corner})
					}
				}

				if has_brush {
					b := hit_vol.brushes[b_idx]
					_ed.push_orig_center = b.center
					_ed.push_orig_size   = b.size
					_ed.push_orig_height = b.extrude_height
					if b.primitive == .Profile_2D {
						cap_dot := linalg.dot(local_n, b.plane_normal)
						if abs(cap_dot) > 0.65 {
							_ed.push_face_axis = 3
							_ed.push_face_sign = 1.0 if cap_dot >= 0 else -1.0
						} else {
							_ed.push_face_axis = 4
							_ed.push_face_sign = 1.0
							_ed.push_wall_dir_2d = linalg.normalize0([2]f32{
								linalg.dot(local_n, b.plane_u),
								linalg.dot(local_n, b.plane_v),
							})
							clear(&_ed.push_orig_profile)
							append(&_ed.push_orig_profile, ..b.profile_points[:])
						}
					} else {
						_ed.push_face_axis = ax
						_ed.push_face_sign = sgn
						if !face_ok {
							_ed.push_local_normal = linalg.normalize0(rot_local_n)
						}
					}
				}

				_ed.selected_brush_idx = b_idx
				_ed.num_len            = 0
				engine.inspector_request_select(engine.Transform_Handle(hit_vol.owner))
			}
		}
	} else {
		handles.claim_mouse(true)
		// Allow live switching of Extrusion Axis (`N`/`X`/`Y`/`Z`/`G`) even mid-drag!
		ax_dir, ax_lbl, ax_col := _resolve_extrude_axis_dir(_ed.push_world_normal)
		if ax_dir != _ed.push_drag_axis_world {
			_ed.push_drag_axis_world = ax_dir
			_ed.push_start_s = _ray_closest_dist_along_axis(ray, _ed.push_world_origin, _ed.push_drag_axis_world) - _ed.push_current_delta
		}

		cur_s := _ray_closest_dist_along_axis(ray, _ed.push_world_origin, _ed.push_drag_axis_world)
		raw_d := cur_s - _ed.push_start_s
		delta := _snap_scalar(raw_d, _ed.snap_step)

		// Compute free-cursor 3D offset if in `.Free_Cursor` mode
		free_off := [3]f32{0, 0, 0}
		if _ed.extrude_axis_mode == .Free_Cursor {
			f := handles.frame()
			cam_fwd := [3]f32{-f.view.view[2, 0], -f.view.view[2, 1], -f.view.view[2, 2]}
			denom := linalg.dot(ray.direction, cam_fwd)
			if abs(denom) > 1e-4 {
				t_p := linalg.dot(_ed.push_world_origin - ray.origin, cam_fwd) / denom
				free_off = (ray.origin + ray.direction * t_p) - _ed.push_world_origin
			}
		}

		_apply_face_push_pull_delta(delta, free_off)

		cur_face_pt := _ed.push_world_origin + (_ed.push_drag_axis_world * delta if _ed.extrude_axis_mode != .Free_Cursor else free_off)
		gizmos.in_world_space()
		gizmos.with_depth_test(false)
		gizmos.with_color(ax_col)
		gizmos.line(_ed.push_world_origin - _ed.push_drag_axis_world * 5.0, _ed.push_world_origin + _ed.push_drag_axis_world * 5.0)
		gizmos.line(_ed.push_world_origin, cur_face_pt)
		gizmos.solid_sphere(cur_face_pt, 0.11)

		action_str := "EXTRUDE (+Out)" if delta >= 0 else "INTRUDE (-In)"
		lbl := fmt.tprintf("%s: %+.2f m | Axis: %s [N/X/Y/Z/G] (Type value + Enter or Release)", action_str, delta, ax_lbl)
		_draw_3d_tracked_pill(cur_face_pt + _ed.push_world_normal * 0.35, lbl, ax_col)

		if !lmb_down {
			_finish_active_face_push_pull(_ed.push_current_delta)
		}
	}
}

// ============================================================================
// TOOL 4: INTERACTIVE MESH STAMP (NORMAL CARVE / IMPACT PHYSICS / IMPACT BEND)
// ============================================================================

@(private = "package")
_fire_active_mesh_stamp :: proc(target, norm: [3]f32) {
	yaw_q := linalg.quaternion_angle_axis_f32(math.to_radians(_ed.stamp_yaw_deg), {0, 1, 0})
	rot_v := engine.quat_from_native(yaw_q)
	eff_sz := _ed.stamp_size
	if eff_sz.x <= 0.05 && eff_sz.y <= 0.05 && eff_sz.z <= 0.05 {
		d := max(_ed.blast_radius * 2.0, f32(0.24))
		eff_sz = {d, d, d}
	}
	if _ed.stamp_shape == .Sphere {
		d := max(_ed.blast_radius * 2.0, f32(0.24))
		eff_sz = {d, d, d}
	}
	q_u8 := _ed.stamp_quality if _ed.stamp_quality > 0 else u8(128)
	cut_alb := tool_cut_albedo_u8()
	switch _ed.stamp_mode {
	case .Normal_Stamp:
		cad_csg.destruct_mesh_stamp(
			target              = {},
			shape               = _ed.stamp_shape,
			world_pos           = target,
			world_rot           = rot_v,
			size                = eff_sz,
			quality             = q_u8,
			cut_mat_guid        = _ed.tool_cut_material_guid,
			cut_albedo_override = cut_alb,
		)
	case .Impact_Physics:
		cad_csg.destruct_mesh_stamp_impact(
			target              = {},
			hit_pos             = target,
			hit_normal          = norm,
			impulse             = _ed.blast_impulse,
			radius              = _ed.blast_radius,
			quality             = q_u8,
			cut_mat_guid        = _ed.tool_cut_material_guid,
			shape               = _ed.stamp_shape,
			world_rot           = rot_v,
			size                = eff_sz,
			force_bend          = false,
			cut_albedo_override = cut_alb,
		)
	case .Impact_Bend:
		cad_csg.destruct_mesh_stamp_impact(
			target              = {},
			hit_pos             = target,
			hit_normal          = norm,
			impulse             = _ed.blast_impulse,
			radius              = _ed.blast_radius,
			quality             = q_u8,
			cut_mat_guid        = _ed.tool_cut_material_guid,
			shape               = _ed.stamp_shape,
			world_rot           = rot_v,
			size                = eff_sz,
			force_bend          = true,
			cut_albedo_override = cut_alb,
		)
	}
}

@(private = "package")
_update_and_draw_mesh_stamp_tool :: proc(
	mp:          [2]f32,
	hit_mesh:    bool,
	hit_pos:     [3]f32,
	hit_norm:    [3]f32,
	hit_vol:     ^cad_csg.CSGVolume,
	wp_ok:       bool,
	wp_pt:       [3]f32,
	lmb_clicked: bool,
) {
	_ = mp
	if !hit_mesh && !wp_ok do return
	target := hit_pos if hit_mesh else wp_pt
	norm   := hit_norm if hit_mesh else _ed.plane.normal

	mode_s := "Normal" if _ed.stamp_mode == .Normal_Stamp else ("Impact" if _ed.stamp_mode == .Impact_Physics else "Impact Bend")
	shape_s: string
	switch _ed.stamp_shape {
	case .Sphere:      shape_s = "Sphere"
	case .Box:         shape_s = "Box"
	case .Cylinder:    shape_s = "Cylinder"
	case .Plane_Slice: shape_s = "Slice"
	}
	pill_text := fmt.tprintf("Mesh Stamp [%s | %s | Q:%d] R:%.2fm (Click / B | Tab Mode | Shift+Tab Shape | [ ] Size)", mode_s, shape_s, int(_ed.stamp_quality), _ed.blast_radius)
	pill_col  := [4]f32{0.25, 0.85, 1.0, 1.0} if _ed.stamp_mode == .Normal_Stamp else ([4]f32{1.0, 0.50, 0.25, 1.0} if _ed.stamp_mode == .Impact_Physics else [4]f32{0.85, 0.45, 1.0, 1.0})

	if _ed.stamp_mode == .Impact_Physics && hit_mesh && hit_vol != nil {
		res_mult := hit_vol.blast_resistance if hit_vol.blast_resistance > 0.05 else 1.0
		adj_imp  := _ed.blast_impulse / res_mult
		adj_rad  := _ed.blast_radius / math.sqrt(res_mult)
		can_fracture, _, _, _, soft_dent := cad_csg.csg_eval_blast_against_material(hit_vol.material_preset, adj_rad, adj_imp)
		has_destructible := (hit_vol.kind == .Faker_Mesh)
		if !has_destructible {
			for _, ch in hit_vol.chunks {
				if ch != nil && (len(ch.destructible_hulls) > 0 || (ch.voxel_grid64 != nil && ch.voxel_grid64.has_cuts)) {
					has_destructible = true
					break
				}
			}
		}
		if !has_destructible {
			pill_text = "Mesh Stamp: Indestructible Brush (enable Destructible on brush)"
			pill_col  = {1.0, 0.72, 0.25, 1.0}
		} else if !can_fracture {
			row := cad_csg.csg_get_material_row(hit_vol.material_preset)
			if soft_dent > 0.005 || row.fracture_pattern == .Plastic_Dent_Only {
				pill_text = fmt.tprintf("Mesh Stamp [Impact -> Auto Bend/Dent on %s] Q:%d", row.name, int(_ed.stamp_quality))
				pill_col  = {0.85, 0.45, 1.0, 1.0}
			} else {
				req_imp := row.yield_blast_force * res_mult
				pill_text = fmt.tprintf("Mesh Stamp [Impact]: %s needs Imp >= %.0f (cur %.0f) — Tab for Normal Stamp", row.name, req_imp, _ed.blast_impulse)
				pill_col  = {1.0, 0.72, 0.25, 1.0}
			}
		}
	}

	yaw_q := linalg.quaternion_angle_axis_f32(math.to_radians(_ed.stamp_yaw_deg), {0, 1, 0})
	gizmos.in_world_space()
	gizmos.with_depth_test(false)
	gizmos.with_color(pill_col)
	switch _ed.stamp_shape {
	case .Sphere:
		gizmos.wire_sphere(target, _ed.blast_radius)
		gizmos.wire_circle(target, norm, _ed.blast_radius * 0.65, 24)
	case .Box:
		gizmos.with_matrix(engine.trs_matrix(target, engine.quat_from_native(yaw_q), {1, 1, 1}))
		gizmos.wire_box({0, 0, 0}, _ed.stamp_size)
	case .Cylinder:
		gizmos.with_matrix(engine.trs_matrix(target, engine.quat_from_native(yaw_q), {1, 1, 1}))
		hy := _ed.stamp_size.y * 0.5
		cr := max(_ed.stamp_size.x, _ed.stamp_size.z) * 0.5
		gizmos.wire_circle({0, -hy, 0}, {0, 1, 0}, cr, 24)
		gizmos.wire_circle({0,  hy, 0}, {0, 1, 0}, cr, 24)
		gizmos.line({-cr, -hy, 0}, {-cr, hy, 0})
		gizmos.line({ cr, -hy, 0}, { cr, hy, 0})
		gizmos.line({0, -hy, -cr}, {0, hy, -cr})
		gizmos.line({0, -hy,  cr}, {0, hy,  cr})
	case .Plane_Slice:
		pn := linalg.normalize0(linalg.quaternion128_mul_vector3(yaw_q, [3]f32{0, 1, 0}))
		gizmos.wire_circle(target, pn, max(_ed.blast_radius, 0.5), 32)
		gizmos.line(target, target + pn * max(_ed.blast_radius * 0.75, 0.4))
	}

	_draw_3d_tracked_pill(target + norm * (_ed.blast_radius + 0.2), pill_text, pill_col)

	if lmb_clicked {
		handles.claim_mouse(true)
		_fire_active_mesh_stamp(target, norm)
	}
}

// ============================================================================
// TOOL 5: SABRECSG / REALTIMECSG 2-POINT CSG CLIP PLANE SLICER
// (Perspective-Exact Camera-Ray Knife Plane + Live 3D Cross-Section Contour!)
// ============================================================================

// Computes and draws the exact 3D polygon cross-section loops where the cutting plane `(world_pt, world_n)`
// intersects every convex hull of `vol`, so the user sees the exact laser cut wrapping around the 3D mesh!
@(private = "package")
_draw_clip_plane_mesh_contour :: proc(vol: ^cad_csg.CSGVolume, world_pt, world_n: [3]f32) -> (hit_hull_count: int) {
	if vol == nil || linalg.length2(world_n) < 0.25 do return 0
	if (.Compiled not_in vol.runtime_flags) {
		cad_csg.csg_volume_rebuild(vol)
	}

	tw := engine.transform_world(engine.Transform_Handle(vol.owner))
	model := engine.trs_matrix(tw.position, tw.rotation, tw.scale)
	det := linalg.determinant(model)
	if math.is_nan(det) || math.is_inf(det, 0) || abs(det) < 1e-12 do return 0
	inv_m := linalg.inverse(model)
	local_pt := (inv_m * [4]f32{world_pt.x, world_pt.y, world_pt.z, 1.0}).xyz
	local_n  := linalg.normalize0((linalg.transpose(model) * [4]f32{world_n.x, world_n.y, world_n.z, 0.0}).xyz)
	if linalg.length2(local_n) < 1e-4 do return 0
	local_d  := linalg.dot(local_n, local_pt)

	u_ax, v_ax := cad_csg.plane_tangent_basis(local_n)
	origin := local_n * local_d
	EXT :: f32(256.0)

	buf_a := make([dynamic][3]f32, 0, 32, context.temp_allocator)
	buf_b := make([dynamic][3]f32, 0, 32, context.temp_allocator)

	gizmos.in_world_space()
	gizmos.with_depth_test(false)
	gizmos.with_color({0.10, 1.0, 0.92, 1.0}) // Bright Laser Cyan cross-section contour

	for _, ch in vol.chunks {
		if ch == nil do continue
		for pass in 0 ..< 2 {
			hulls := ch.destructible_hulls[:] if pass == 0 else ch.indestructible_hulls[:]
			for h in hulls {
				// Quick AABB vs plane check
				c_box := (h.aabb_min + h.aabb_max) * 0.5
				e_box := (h.aabb_max - h.aabb_min) * 0.5
				r_eff := abs(local_n.x) * e_box.x + abs(local_n.y) * e_box.y + abs(local_n.z) * e_box.z
				if abs(linalg.dot(local_n, c_box) - local_d) > r_eff + 0.01 do continue

				clear(&buf_a)
				append(&buf_a, origin - u_ax * EXT - v_ax * EXT)
				append(&buf_a, origin + u_ax * EXT - v_ax * EXT)
				append(&buf_a, origin + u_ax * EXT + v_ax * EXT)
				append(&buf_a, origin - u_ax * EXT + v_ax * EXT)

				for p in h.planes {
					cad_csg.clip_polygon_by_plane(buf_a[:], p, &buf_b)
					buf_a, buf_b = buf_b, buf_a
					if len(buf_a) < 3 do break
				}

				if len(buf_a) >= 3 && cad_csg.polygon_area(buf_a[:]) > 1e-4 {
					hit_hull_count += 1
					m := len(buf_a)
					for i in 0 ..< m {
						va := (model * [4]f32{buf_a[i].x, buf_a[i].y, buf_a[i].z, 1.0}).xyz
						vb := (model * [4]f32{buf_a[(i + 1) % m].x, buf_a[(i + 1) % m].y, buf_a[(i + 1) % m].z, 1.0}).xyz
						gizmos.line(va, vb)
					}
				}
			}
		}
	}
	return hit_hull_count
}

@(private = "package")
_update_and_draw_clip_plane_tool :: proc(
	hit_mesh:    bool,
	hit_pos:     [3]f32,
	hit_norm:    [3]f32,
	hit_vol:     ^cad_csg.CSGVolume,
	wp_ok:       bool,
	wp_pt:       [3]f32,
	lmb_clicked: bool,
	rmb_clicked: bool,
) {
	if rmb_clicked && _ed.clip_has_pt_a {
		_ed.clip_has_pt_a = false
		_ed.clip_vol_owner = {}
		return
	}
	if !hit_mesh && !wp_ok && !_ed.clip_has_pt_a do return

	f := handles.frame()
	v := f.view
	cam_right := [3]f32{v.view[0, 0], v.view[0, 1], v.view[0, 2]}
	cam_up    := [3]f32{v.view[1, 0], v.view[1, 1], v.view[1, 2]}
	cam_fwd   := [3]f32{-v.view[2, 0], -v.view[2, 1], -v.view[2, 2]}
	is_ortho  := abs(v.proj[3, 3]) > 0.5

	raw_pt := hit_pos if hit_mesh else wp_pt
	// Use exact surface hit point by default so perspective never jumps off the cursor;
	// hold Ctrl to snap Point A / Point B to the metric grid step!
	ctrl_snap := im.GetIO().KeyCtrl
	snapped_pt := raw_pt
	if ctrl_snap || (!hit_mesh && wp_ok) {
		step := _ed.snap_step if ctrl_snap else max(_ed.snap_step * 0.25, 0.05)
		snapped_pt = {
			_snap_scalar(raw_pt.x, step),
			_snap_scalar(raw_pt.y, step),
			_snap_scalar(raw_pt.z, step),
		}
	}

	surf_n := hit_norm if (hit_mesh && linalg.length2(hit_norm) > 0.25) else _ed.plane.normal

	gizmos.in_world_space()
	gizmos.with_depth_test(false)

	mode_names := [3]string{"Split Both Halves", "Keep Back (-N)", "Keep Front (+N)"}
	m_str := mode_names[clamp(int(_ed.clip_mode), 0, 2)]
	ax_c := active_axis_constraint()

	if !_ed.clip_has_pt_a {
		gizmos.with_color({0.20, 1.0, 0.92, 0.98})
		gizmos.solid_sphere(snapped_pt, 0.07)
		gizmos.wire_circle(snapped_pt, surf_n, 0.24, 20)

		// If the user locked X, Y, or Z axis, preview the exact axis-locked slice contour even before clicking!
		if ax_c != .Free {
			ax_n := [3]f32{1, 0, 0} if ax_c == .X else ([3]f32{0, 1, 0} if ax_c == .Y else [3]f32{0, 0, 1})
			vol_prev := hit_vol if hit_vol != nil else _resolve_csg_handle(_ed.clip_vol_owner)
			if vol_prev == nil do vol_prev, _ = _resolve_active_volume(false)
			_draw_clip_plane_mesh_contour(vol_prev, snapped_pt, ax_n)
		}

		ax_hint := "View Knife (Perspective-Exact)" if ax_c == .Free else ("Locked X Plane" if ax_c == .X else ("Locked Y Plane" if ax_c == .Y else "Locked Z Plane"))
		_draw_3d_tracked_pill(
			snapped_pt + surf_n * 0.38,
			fmt.tprintf("CSG Clip [%s | %s]: Click Point A (X/Y/Z=Axis Plane, Tab=Mode)", m_str, ax_hint),
			{0.35, 0.95, 1.0, 1.0},
		)
		if lmb_clicked && (hit_mesh || wp_ok) {
			handles.claim_mouse(true)
			vol_target := hit_vol
			if vol_target == nil {
				vol_target, _ = _resolve_active_volume(false)
			}
			_ed.clip_vol_owner    = engine.Transform_Handle(vol_target.owner) if vol_target != nil else {}
			_ed.clip_pt_a         = snapped_pt
			_ed.clip_pt_b         = snapped_pt
			_ed.clip_surface_norm = surf_n
			_ed.clip_has_pt_a     = true
		}
		return
	}

	// Point A is placed: project the current mouse ray (`f.ray`) onto the camera-aligned plane at `pt_a`
	// so the cut line is 100% free of depth/perspective distortion!
	pt_a := _ed.clip_pt_a
	denom_v := linalg.dot(f.ray.direction, cam_fwd)
	pt_b_view := snapped_pt
	if abs(denom_v) > 1e-4 {
		t_v := linalg.dot(pt_a - f.ray.origin, cam_fwd) / denom_v
		if t_v > 0.01 {
			pt_b_view = f.ray.origin + f.ray.direction * t_v
		}
	}

	// Compute 2D screen-plane offset `(dx, dy)` from Point A to the cursor
	rel_v := pt_b_view - pt_a
	dx := linalg.dot(rel_v, cam_right)
	dy := linalg.dot(rel_v, cam_up)
	dist_2d := math.sqrt(dx * dx + dy * dy)
	ang_deg := math.to_degrees(math.atan2(dy, dx))

	// Snap screen angle when Shift is held (15° increments) OR magnetically snap to 0°/45°/90° within 6° when Axis Snap is enabled!
	shift_held := f.input.shift || input.key_down(.LSHIFT) || input.key_down(.RSHIFT)
	snapped_angle := false
	if dist_2d > 0.02 {
		if shift_held {
			snap_deg := clamp(_ed.polar_step_deg, 0.5, 90.0) if _ed.polar_step_deg > 0.1 else f32(15.0)
			ang_deg = math.round(ang_deg / snap_deg) * snap_deg
			snapped_angle = true
		} else if _ed.axis_snap_enabled {
			snap_deg := clamp(_ed.polar_step_deg, 0.5, 90.0) if _ed.polar_step_deg > 0.1 else f32(15.0)
			nearest_s := math.round(ang_deg / snap_deg) * snap_deg
			if abs(ang_deg - nearest_s) <= min(snap_deg * 0.45, 6.0) {
				ang_deg = nearest_s
				snapped_angle = true
			}
		}
		if snapped_angle {
			rad := math.to_radians(ang_deg)
			dx = math.cos(rad) * dist_2d
			dy = math.sin(rad) * dist_2d
			pt_b_view = pt_a + cam_right * dx + cam_up * dy
		}
	}
	_ed.clip_pt_b = pt_b_view

	// Determine the exact 3D cutting plane normal `plane_n`:
	// - If World X/Y/Z Axis Lock is active, lock the plane normal to that exact world axis!
	// - Otherwise, construct the exact Camera-Ray Knife Plane passing through the Camera Eye, `pt_a`, and `pt_b_view`
	//   so the cutting plane projects to a razor-straight line between Point A and Point B on screen!
	sight_dir := cam_fwd if is_ortho else linalg.normalize0(pt_a - v.cam_pos)
	cut_tan   := linalg.normalize0(pt_b_view - pt_a)
	plane_n: [3]f32
	if ax_c == .X {
		plane_n = {1, 0, 0}
		cut_tan = {0, 0, 1} if abs(cam_fwd.y) > 0.7 else {0, 1, 0}
	} else if ax_c == .Y {
		plane_n = {0, 1, 0}
		cut_tan = {1, 0, 0}
	} else if ax_c == .Z {
		plane_n = {0, 0, 1}
		cut_tan = {1, 0, 0} if abs(cam_fwd.y) > 0.7 else {0, 1, 0}
	} else if linalg.length2(cut_tan) > 1e-4 {
		plane_n = linalg.normalize0(linalg.cross(cut_tan, sight_dir))
	} else {
		plane_n = cam_right
		cut_tan = cam_up
	}

	// Draw the live 3D cross-section contour ring directly on the CSGVolume's surfaces!
	vol := _resolve_csg_handle(_ed.clip_vol_owner)
	if vol == nil {
		vol, _ = _resolve_active_volume(false)
	}
	sliced_preview_n := _draw_clip_plane_mesh_contour(vol, pt_a, plane_n)

	// Draw the screen-aligned Knife Line from Point A to Point B + extended guide line
	gizmos.with_color({0.20, 1.0, 0.48, 1.0})
	gizmos.solid_sphere(pt_a, 0.08)
	gizmos.with_color({1.0, 0.88, 0.20, 1.0})
	gizmos.solid_sphere(pt_b_view, 0.08)
	gizmos.line(pt_a, pt_b_view)

	gizmos.with_color({0.25, 0.95, 1.0, 0.55})
	gizmos.line(pt_a - cut_tan * 8.0, pt_b_view + cut_tan * 8.0)

	// Draw +Normal arrow at the midpoint so Keep Front (+N) vs Keep Back (-N) is unmistakable
	mid := (pt_a + pt_b_view) * 0.5
	gizmos.with_color({1.0, 0.40, 0.26, 0.98})
	gizmos.line(mid, mid + plane_n * 0.85)
	gizmos.solid_sphere(mid + plane_n * 0.85, 0.06)

	snap_tag := fmt.tprintf("Angle: %.0f° (Snapped)", ang_deg) if snapped_angle else fmt.tprintf("Angle: %.1f° (Shift=15° Snap)", ang_deg)
	if ax_c != .Free {
		snap_tag = "Locked World X Plane" if ax_c == .X else ("Locked World Y Plane" if ax_c == .Y else "Locked World Z Plane")
	}
	_draw_3d_tracked_pill(
		mid + cam_up * 0.42,
		fmt.tprintf("Knife Cut [%s] | %s | Hits %d hull(s) | Click or Enter to Slice! (Tab=Mode, RMB=Cancel)", m_str, snap_tag, sliced_preview_n),
		{0.25, 1.0, 0.92, 1.0} if sliced_preview_n > 0 else {1.0, 0.78, 0.28, 1.0},
	)

	commit := (lmb_clicked && (dist_2d >= 0.03 || ax_c != .Free)) ||
	          _key_just_pressed(.RETURN, .Enter) ||
	          _key_just_pressed(.KP_ENTER, .KeypadEnter)
	if commit {
		handles.claim_mouse(true)
		if vol == nil {
			sel_h := engine.inspector_active_selection()
			if sel_h != {} {
				_, mf_sel := engine.transform_get_comp(sel_h, engine.MeshFilter)
				if mf_sel != nil {
					_sync_mesh_editor_with_selection()
					_, rb_sel := engine.transform_get_comp(sel_h, physics3d.Rigidbody)
					is_dyn_sel := rb_sel != nil && rb_sel.enabled && !rb_sel.is_kinematic
					conv_h := convert_editable_mesh_to_csg(make_dynamic_physics = is_dyn_sel, append_to_active_volume = false)
					if conv_h != {} {
						_, vol = engine.transform_get_comp(conv_h, cad_csg.CSGVolume)
					}
				}
			}
		}
		w := engine.ctx_world()
		target_owners := make([dynamic]engine.Transform_Handle, 0, 8, context.temp_allocator)
		if vol != nil && vol.owner != {} {
			append(&target_owners, engine.Transform_Handle(vol.owner))
		}

		// Also include any sibling CSGVolume pieces or bone-attached Ghoul CSG volumes straddled by the knife stroke `pt_a .. pt_b_view`
		// so multi-angle slashing across already-split halves or across a skeletal rig slices all straddled pieces cleanly!
		// When slicing a dynamic rigidbody (`vol.is_dynamic_rigidbody`), never accidentally slice static world floors/walls underneath it.
		if w != nil {
			k_min   := linalg.min(pt_a, pt_b_view) - [3]f32{0.6, 0.6, 0.6}
			k_max   := linalg.max(pt_a, pt_b_view) + [3]f32{0.6, 0.6, 0.6}
			world_d := linalg.dot(plane_n, pt_a)
			v_it := engine.pool_iterator(cad_csg.csg_volumes(w))
			for cand_v, _ in engine.pool_next(&v_it) {
				if !cand_v.enabled do continue
				if vol != nil && (.Dynamic_Rigidbody in vol.flags) && (.Dynamic_Rigidbody not_in cand_v.flags) && (cand_v.kind != .Ghoul_Bone) {
					continue
				}
				cand_h := engine.Transform_Handle(cand_v.owner)
				already := false
				for th in target_owners do if th == cand_h { already = true; break }
				if already do continue
				lo, hi, aok := cad_csg.csg_volume_local_aabb(cand_v)
				if !aok do continue
				ctw := engine.transform_world(cand_h)
				c_mat := engine.trs_matrix(ctw.position, ctw.rotation, ctw.scale)
				w_min := [3]f32{ 1e30,  1e30,  1e30}
				w_max := [3]f32{-1e30, -1e30, -1e30}
				min_p: f32 =  1e30
				max_p: f32 = -1e30
				for cx in 0 ..< 2 {
					for cy in 0 ..< 2 {
						for cz in 0 ..< 2 {
							lc := [3]f32{
								lo.x if cx == 0 else hi.x,
								lo.y if cy == 0 else hi.y,
								lo.z if cz == 0 else hi.z,
							}
							wc := (c_mat * [4]f32{lc.x, lc.y, lc.z, 1.0}).xyz
							w_min = linalg.min(w_min, wc)
							w_max = linalg.max(w_max, wc)
							sd := linalg.dot(plane_n, wc) - world_d
							min_p = min(min_p, sd)
							max_p = max(max_p, sd)
						}
					}
				}
				if !cad_csg.aabb_overlaps(w_min, w_max, k_min, k_max, 0.25) do continue
				// Fast O(1) Plane-Straddle Filter: skip sibling volumes that do not actually cross the cutting plane!
				if _ed.clip_mode == .Split_Both && (min_p >= -0.002 || max_p <= 0.002) do continue
				if _ed.clip_mode == .Keep_Back  && max_p <= 0.002 do continue
				if _ed.clip_mode == .Keep_Front && min_p >= -0.002 do continue
				append(&target_owners, cand_h)
			}
		}

		if len(target_owners) > 0 {
			sc_active := engine.sm_scene_get_active()
			g := undo.group_begin("Slice CSG")
			defer undo.group_end(&g)
			any_sliced := false
			spawned_hs := make([dynamic]engine.Transform_Handle, 0, 16, context.temp_allocator)

			// Fast O(N) naming + async Jobs V2 clipping lets slices dispatch in < 15ms and drain at 8/frame!
			immediate_budget := 8
			for t_owner in target_owners {
				if w == nil || !engine.pool_valid(&w.transforms, engine.Handle(t_owner)) do continue
				vol_h, cur_v := engine.transform_get_comp(t_owner, cad_csg.CSGVolume)
				if cur_v == nil || !cur_v.enabled do continue
				tr_p := engine.pool_get(&w.transforms, engine.Handle(t_owner))
				if tr_p == nil do continue

				cut_alb := tool_cut_albedo_u8()
				if (cur_v.kind != .Ghoul_Bone) && immediate_budget <= 0 {
					append(&_pending_slice_queue, Pending_Slice_Op{
						owner        = t_owner,
						world_pt     = pt_a,
						world_normal = plane_n,
						mode         = _ed.clip_mode,
						split_gap    = _ed.clip_split_gap,
						cut_mat_guid = _ed.tool_cut_material_guid,
						cut_albedo   = cut_alb,
					})
					continue
				}

				parent_h := engine.Transform_Handle(sc_active.root.handle) if sc_active != nil else engine.Transform_Handle{}
				if tr_p.parent.handle != {} {
					parent_h = engine.Transform_Handle(tr_p.parent.handle)
				}
				tw := engine.transform_world(t_owner)
				m_t := engine.trs_matrix(tw.position, tw.rotation, tw.scale)
				if m_det := linalg.determinant(m_t); math.is_nan(m_det) || math.is_inf(m_det, 0) || abs(m_det) < 1e-12 do continue
				inv_m := linalg.inverse(m_t)
				local_pt := (inv_m * [4]f32{pt_a.x, pt_a.y, pt_a.z, 1.0}).xyz
				local_n  := linalg.normalize0((linalg.transpose(m_t) * [4]f32{plane_n.x, plane_n.y, plane_n.z, 0.0}).xyz)
				local_d  := linalg.dot(local_n, local_pt)

				sess := undo.edit_session_begin({
					undo.edit_target_transform(t_owner, &tr_p.position, typeid_of([3]f32)),
					undo.edit_target_whole(vol_h.handle),
				}, "Slice CSG")
				clear(&spawned_hs)
				sc_cnt := cad_csg.csg_volume_clip_by_plane(cur_v, local_n, local_d, _ed.clip_mode, _ed.clip_split_gap, _ed.tool_cut_material_guid, cut_alb, &spawned_hs)
				undo.edit_session_end(&sess)
				for sp_h in spawned_hs {
					undo.record_create(sp_h, parent_h)
				}
				if sc_cnt > 0 {
					any_sliced = true
					if (cur_v.kind != .Ghoul_Bone) {
						immediate_budget -= 1
					}
				}
			}
			if any_sliced {
				undo.group_commit(&g)
			}
			_ed.selected_brush_idx = -1
		}
		_ed.clip_has_pt_a = false
		_ed.clip_vol_owner = {}
	}
}

// ============================================================================
// TOOL 6: SOFT DEFORMER BODY BRUSH (WORKS ON MESH, CSG VOLUME & FAKER CSG + COLLISION!)
// (Deforms visual vertices AND updates SDF CSG/Mesh collision! RMB rotates camera normally and NEVER resets!)
// ============================================================================

@(private = "package")
_update_and_draw_soft_deform_brush_tool :: proc(
	hit_mesh:    bool,
	hit_pos:     [3]f32,
	hit_norm:    [3]f32,
	hit_vol:     ^cad_csg.CSGVolume,
	wp_ok:       bool,
	wp_pt:       [3]f32,
	lmb_clicked: bool,
	rmb_clicked: bool,
) {
	_ = rmb_clicked // Right-click is reserved for camera rotation — NEVER reset deformations on RMB!

	// Skip expensive editable poly raycast whenever CSG already hit or the selected entity owns an active CSGVolume!
	f := handles.frame()
	poly_hit := false
	poly_pos:  [3]f32
	poly_norm: [3]f32
	poly_t:    f32 = max(f32)
	sel_has_csg := false
	if w := engine.ctx_world(); w != nil {
		if sel := engine.inspector_active_selection(); sel != {} && engine.pool_valid(&w.transforms, engine.Handle(sel)) {
			if _, csg_v := engine.transform_get_comp(sel, cad_csg.CSGVolume); csg_v != nil && csg_v.enabled {
				sel_has_csg = true
			}
		}
	}
	if f.valid && hit_vol == nil && !sel_has_csg {
		poly_pos, poly_norm, poly_t, poly_hit = raycast_editable_poly_mesh_world(f.ray)
	}

	use_poly := false
	if poly_hit {
		if !hit_mesh {
			use_poly = true
		} else if f.valid {
			csg_t := linalg.length(hit_pos - f.ray.origin)
			if poly_t <= csg_t + 0.02 {
				use_poly = true
			}
		}
	}

	if !hit_mesh && !poly_hit && !wp_ok do return
	target := poly_pos if use_poly else (hit_pos if hit_mesh else wp_pt)
	norm   := poly_norm if use_poly else (hit_norm if (hit_mesh && linalg.length2(hit_norm) > 0.25) else _ed.plane.normal)

	vol := hit_vol if !use_poly else nil
	if vol == nil && !use_poly {
		vol, _ = _resolve_active_volume(false)
	}

	gizmos.in_world_space()
	gizmos.with_depth_test(false)

	mode_names := [5]string{"Dent Inward (-N)", "Bulge Outward (+N)", "Shockwave Ripple (Wave)", "Twist Shear (Vortex)", "Bend Beam (Cantilever)"}
	m_str := mode_names[clamp(int(_ed.deform_mode), 0, 4)]

	// Draw GPU Compute Destruction & Deform Lab preview sphere + directional vector
	gizmos.with_color({0.95, 0.35, 1.0, 0.92})
	gizmos.wire_sphere(target, _ed.deform_radius)
	gizmos.wire_circle(target, norm, _ed.deform_radius * 0.55, 24)

	// Compute view-aligned cantilever beam axis for `.Bend_Beam` (orthogonal to hit normal)
	// and preview the hinge line + beam span so the user sees exact bend direction before clicking.
	bend_axis_preview := [3]f32{1, 0, 0} if abs(norm.y) > 0.9 else [3]f32{0, 1, 0}
	if _ed.deform_mode == .Bend_Beam {
		if f.valid {
			v_tan := f.ray.direction - norm * linalg.dot(f.ray.direction, norm)
			if linalg.length2(v_tan) > 1e-4 {
				bend_axis_preview = linalg.normalize0(v_tan)
			}
		}
		hinge_line := linalg.normalize0(linalg.cross(bend_axis_preview, norm))
		if linalg.length2(hinge_line) > 0.25 {
			gizmos.with_color({1.0, 0.78, 0.22, 0.95})
			gizmos.line(target - hinge_line * _ed.deform_radius, target + hinge_line * _ed.deform_radius)
		}
		gizmos.with_color({0.30, 0.85, 1.0, 0.95})
		gizmos.line(target, target + bend_axis_preview * _ed.deform_radius)
	}

	disp_dir := -norm if (_ed.deform_mode == .Dent_Inward || _ed.deform_mode == .Bend_Beam) else norm
	gizmos.with_color({0.25, 1.0, 0.85, 1.0})
	gizmos.line(target, target + disp_dir * _ed.deform_amplitude)
	gizmos.solid_sphere(target + disp_dir * _ed.deform_amplitude, 0.08)

	target_kind_info := " | Target: [POLY MESH]"
	if vol != nil {
		mat_row := cad_csg.csg_get_material_properties(vol.material_preset)
		kind_tag := "[FAKER CSG]" if (vol.kind == .Faker_Mesh) else "[CSG VOLUME]"
		target_kind_info = fmt.tprintf(" | %s Mat: %s", kind_tag, mat_row.name)
	}
	_draw_3d_tracked_pill(
		target + norm * (_ed.deform_radius + 0.25),
		fmt.tprintf("Deform Lab [%s] R:%.2fm Amp:%.2fm%s (LMB=Apply GPU Deform, Tab=Mode, Ctrl+Z=Undo)", m_str, _ed.deform_radius, _ed.deform_amplitude, target_kind_info),
		{0.95, 0.55, 1.0, 1.0},
	)

	if lmb_clicked {
		if use_poly || (vol == nil && len(_mesh_ed.verts) > 0 && _mesh_ed.target_owner != {}) {
			handles.claim_mouse(true)
			_ = apply_soft_deform_to_editable_poly_mesh(
				target,
				norm,
				_ed.deform_radius,
				_ed.deform_amplitude,
				_ed.deform_mode,
			)
		} else if vol != nil {
			handles.claim_mouse(true)
			vol_owner := engine.Transform_Handle(vol.owner)
			csg_history_ensure_baseline(vol)
			vol.flags += {.Soft_Deform}
			if _ed.deform_mode == .Bend_Beam {
				ang := clamp(_ed.deform_amplitude * 0.65, 0.08, 1.2)
				_, _ = cad_csg.destruct_bend(target, -norm, bend_axis_preview, _ed.deform_radius, ang, 0.0, vol)
			} else {
				_ = cad_csg.csg_apply_soft_deform_impulse(
					target,
					norm,
					_ed.deform_radius,
					_ed.deform_amplitude,
					_ed.deform_mode,
					vol,
				)
			}
			if w := engine.ctx_world(); w != nil && vol_owner != {} && engine.pool_valid(&w.transforms, engine.Handle(vol_owner)) {
				if _, vol_after := engine.transform_get_comp(vol_owner, cad_csg.CSGVolume); vol_after != nil {
					csg_history_commit(vol_after)
				}
			}
			if s := engine.sm_scene_get_active(); s != nil do s.dirty = true
		}
	}
}

// Visualizes the Soft Deformer Coordinate-Offset Renderer Math in 3D:
// 1. Draws the Undeformed SDF CSG Collision Cage in green (`p_0`)
// 2. Draws 3D Displacement Vector Arrows `p_0 -> p'` (`delta_p(x, t)`) and strain-colored deformed vertices (`p'`)!
@(private = "package")
_draw_soft_deform_renderer_math_debug :: proc(vol: ^cad_csg.CSGVolume) {
	if vol == nil || len(vol.soft_deform_stamps) == 0 do return
	tw := engine.transform_world(engine.Transform_Handle(vol.owner))
	model := engine.trs_matrix(tw.position, tw.rotation, tw.scale)

	gizmos.in_world_space()
	gizmos.with_depth_test(false)

	// 1. Draw each active Soft Deformer stamp center & radius
	for st, si in vol.soft_deform_stamps {
		wp := (model * [4]f32{st.local_pos.x, st.local_pos.y, st.local_pos.z, 1.0}).xyz
		gizmos.with_color({0.85, 0.35, 1.0, 0.45})
		gizmos.wire_sphere(wp, st.radius)
		if si == len(vol.soft_deform_stamps) - 1 {
			tot_amp := st.plastic_depth + st.elastic_depth
			_draw_3d_tracked_pill(wp + {0, st.radius + 0.18, 0}, fmt.tprintf("Deform Stamp #%d (%v | Amp:%.2fm)", si + 1, st.mode, tot_amp), {0.92, 0.55, 1.0, 0.95})
		}
	}

	// 2. Sample chunk vertices to draw 3D displacement vector arrows `p_0 (Collision) -> p' (Deformed Visual)`!
	arrow_budget := 180
	for _, ch in vol.chunks {
		if ch == nil || len(ch.verts) == 0 do continue
		step := max(len(ch.verts) / 48, 1)
		for vi := 0; vi < len(ch.verts) && arrow_budget > 0; vi += step {
			p0_loc := ch.verts[vi].position
			disp_loc, strain := cad_csg.csg_eval_soft_deform_offset(vol.soft_deform_stamps[:], p0_loc)
			if linalg.length2(disp_loc) < 1e-4 do continue
			p1_loc := p0_loc + disp_loc
			p0_w := (model * [4]f32{p0_loc.x, p0_loc.y, p0_loc.z, 1.0}).xyz
			p1_w := (model * [4]f32{p1_loc.x, p1_loc.y, p1_loc.z, 1.0}).xyz

			// Undeformed collision point p0 (Green dot)
			gizmos.with_color({0.20, 0.95, 0.40, 0.85})
			gizmos.solid_sphere(p0_w, 0.025)

			// Displacement vector arrow p0 -> p1 (Heat-colored by strain)
			hc := cad_csg.csg_strain_to_heatmap_color(strain)
			gizmos.with_color({f32(hc[0]) / 255.0, f32(hc[1]) / 255.0, f32(hc[2]) / 255.0, 0.95})
			gizmos.line(p0_w, p1_w)
			gizmos.solid_sphere(p1_w, 0.035)
			arrow_budget -= 1
		}
	}
}

@(private = "package")
_draw_3d_tracked_pill :: proc(
	world_pos: [3]f32,
	text:      string,
	col:       [4]f32,
) {
	gizmos.in_world_space()
	gizmos.with_depth_test(false)
	gizmos.with_color(col)
	gizmos.label(world_pos, text, align = {0.5, 0.5}, scale = 1.05)
}
