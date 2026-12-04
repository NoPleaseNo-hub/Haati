package widgets

// Unreal Engine style numeric input boxes:
// - Smooth, low-sensitivity horizontal drag (Shift = 0.1x fine precision, Alt = 5x coarse)
// - Double-click or Ctrl+Click to type any exact number directly
// - Unclamped by default (`clamp_enabled = false`) unless explicitly bounded

import "core:math"
import im "haati:external/odin-imgui"

@(private = "file")
_drag_speed_scale :: proc() -> f32 {
	io := im.GetIO()
	if io != nil {
		if io.KeyShift do return 0.1
		if io.KeyAlt   do return 5.0
	}
	return 1.0
}

drag_float_ue :: proc(
	label: cstring,
	v: ^f32,
	speed: f32 = 0.02,
	clamp_enabled: bool = false,
	min_v: f32 = 0.0,
	max_v: f32 = 0.0,
	format: cstring = "%.2f",
) -> bool {
	if v == nil do return false
	eff_speed := max(speed, f32(0.001)) * _drag_speed_scale()
	if clamp_enabled && max_v >= min_v {
		lo := math.min(min_v, max_v)
		hi := math.max(min_v, max_v)
		return im.DragFloat(label, v, eff_speed, lo, hi, format, {.ClampOnInput})
	}
	return im.DragFloat(label, v, eff_speed, 0.0, 0.0, format)
}

drag_float2_ue :: proc(
	label: cstring,
	v: ^[2]f32,
	speed: f32 = 0.02,
	clamp_enabled: bool = false,
	min_v: f32 = 0.0,
	max_v: f32 = 0.0,
	format: cstring = "%.2f",
) -> bool {
	if v == nil do return false
	eff_speed := max(speed, f32(0.001)) * _drag_speed_scale()
	if clamp_enabled && max_v >= min_v {
		lo := math.min(min_v, max_v)
		hi := math.max(min_v, max_v)
		return im.DragFloat2(label, v, eff_speed, lo, hi, format, {.ClampOnInput})
	}
	return im.DragFloat2(label, v, eff_speed, 0.0, 0.0, format)
}

drag_float3_ue :: proc(
	label: cstring,
	v: ^[3]f32,
	speed: f32 = 0.02,
	clamp_enabled: bool = false,
	min_v: f32 = 0.0,
	max_v: f32 = 0.0,
	format: cstring = "%.2f",
) -> bool {
	if v == nil do return false
	eff_speed := max(speed, f32(0.001)) * _drag_speed_scale()
	if clamp_enabled && max_v >= min_v {
		lo := math.min(min_v, max_v)
		hi := math.max(min_v, max_v)
		return im.DragFloat3(label, v, eff_speed, lo, hi, format, {.ClampOnInput})
	}
	return im.DragFloat3(label, v, eff_speed, 0.0, 0.0, format)
}

drag_int_ue :: proc(
	label: cstring,
	v: ^i32,
	speed: f32 = 0.25,
	clamp_enabled: bool = false,
	min_v: i32 = 0,
	max_v: i32 = 0,
	format: cstring = "%d",
) -> bool {
	if v == nil do return false
	eff_speed := max(speed, f32(0.05)) * _drag_speed_scale()
	if clamp_enabled && max_v >= min_v {
		lo := math.min(min_v, max_v)
		hi := math.max(min_v, max_v)
		return im.DragInt(label, v, eff_speed, lo, hi, format, {.ClampOnInput})
	}
	return im.DragInt(label, v, eff_speed, 0, 0, format)
}

drag_scalar_ue :: proc(
	label: cstring,
	data_type: im.DataType,
	p_data: rawptr,
	speed: f32 = 0.25,
	format: cstring = nil,
) -> bool {
	if p_data == nil do return false
	eff_speed := max(speed, f32(0.001)) * _drag_speed_scale()
	return im.DragScalar(label, data_type, p_data, eff_speed, nil, nil, format)
}
