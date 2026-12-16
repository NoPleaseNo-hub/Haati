package widgets

import "core:strings"

Field_Semantic :: enum u8 {
	Generic,
	Color_RGB,
	Color_RGBA,
	Position,
	Direction,
	Rotation_Euler,
	Rotation_Quat,
	Scale,
	Input_Action,
	Event_Proc,
}

Field_Value_Kind :: enum u8 {
	Scalar,
	Vec2,
	Vec3,
	Vec4,
	Quat,
	String,
	Color_RGB_U8,
	Other,
}

@(private = "file")
_tag_contains_flag :: proc(tag_text, flag: string) -> bool {
	if tag_text == "" || flag == "" do return false
	if strings.contains(tag_text, flag) {
		// Verify word/token boundary around match so e.g. "raw" doesn't match "drawer".
		idx := 0
		for {
			pos := strings.index(tag_text[idx:], flag)
			if pos < 0 do break
			abs_pos := idx + pos
			end_pos := abs_pos + len(flag)
			left_ok := abs_pos == 0 || !_is_ident_char(tag_text[abs_pos - 1])
			right_ok := end_pos == len(tag_text) || !_is_ident_char(tag_text[end_pos])
			if left_ok && right_ok do return true
			idx = abs_pos + 1
		}
	}
	return false
}

@(private = "file")
_is_ident_char :: #force_inline proc(c: byte) -> bool {
	return (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '_'
}

// Classifies a component struct field, Blueprint State variable, or Blueprint node pin
// by explicit struct tag first, then compound word-token inference over `name`.
infer_field_semantic :: proc(name: string, kind: Field_Value_Kind, tag_text: string = "") -> Field_Semantic {
	// Priority 1: Explicit struct/pin tag hints
	if tag_text != "" {
		if _tag_contains_flag(tag_text, "raw") {
			return .Generic
		}
		if kind == .Vec3 && (_tag_contains_flag(tag_text, "color") || strings.contains(tag_text, "decor:color")) {
			return .Color_RGB
		}
		if (kind == .Vec4 || kind == .Other) && (_tag_contains_flag(tag_text, "color") || strings.contains(tag_text, "decor:color")) {
			return .Color_RGBA
		}
		if kind == .Vec3 && (_tag_contains_flag(tag_text, "pos") || _tag_contains_flag(tag_text, "position") || _tag_contains_flag(tag_text, "loc")) {
			return .Position
		}
		if kind == .Vec3 && (_tag_contains_flag(tag_text, "dir") || _tag_contains_flag(tag_text, "direction") || _tag_contains_flag(tag_text, "normal")) {
			return .Direction
		}
		if _tag_contains_flag(tag_text, "rot") || _tag_contains_flag(tag_text, "rotation") || _tag_contains_flag(tag_text, "euler") {
			if kind == .Vec4 || kind == .Quat do return .Rotation_Quat
			if kind == .Vec3 do return .Rotation_Euler
		}
		if kind == .Vec3 && _tag_contains_flag(tag_text, "scale") {
			return .Scale
		}
		if kind == .String && (_tag_contains_flag(tag_text, "action") || _tag_contains_flag(tag_text, "input_action")) {
			return .Input_Action
		}
		if kind == .String && (_tag_contains_flag(tag_text, "event_proc") || _tag_contains_flag(tag_text, "target_proc")) {
			return .Event_Proc
		}
	}

	if name == "" {
		return kind == .Quat ? .Rotation_Quat : .Generic
	}

	words := _split_ident_words(name, context.temp_allocator)

	if kind == .String {
		has_action := false
		has_target_or_event := false
		has_proc_or_cb := false
		prev_lw := ""
		for w in words {
			lw := strings.to_lower(w, context.temp_allocator)
			switch lw {
			case "action", "actions":
				has_action = true
			case "input":
				if prev_lw == "action" do has_action = true
			case "callback", "handler":
				return .Event_Proc
			case "target", "event":
				has_target_or_event = true
			case "proc", "name":
				if has_target_or_event do has_proc_or_cb = true
			}
			prev_lw = lw
		}
		if has_action do return .Input_Action
		if has_target_or_event && has_proc_or_cb do return .Event_Proc
		return .Generic
	}

	if kind == .Color_RGB_U8 {
		return .Color_RGB
	}
	if kind != .Vec3 && kind != .Vec4 && kind != .Quat {
		return .Generic
	}

	has_scale := false
	has_dir := false
	has_rot := false
	has_pos := false
	has_color := false
	has_blocker := false

	for w in words {
		lw := strings.to_lower(w, context.temp_allocator)
		switch lw {
		case "scale", "size", "extents", "extent", "bounds", "half":
			if lw != "half" {
				has_scale = true
			}
		case "normal", "normals", "dir", "direction", "axis", "forward", "up", "right", "tangent":
			has_dir = true
		case "rot", "rotation", "euler", "angles", "angle", "pitch", "yaw", "roll", "quat", "orientation":
			has_rot = true
		case "pos", "position", "loc", "location", "point", "origin", "target", "offset", "anchor", "spawn", "pivot":
			has_pos = true
		case "color", "colour", "tint", "albedo", "emissive", "emission", "ambient", "diffuse", "specular", "rgba", "rgb":
			has_color = true
		case "vel", "velocity", "speed", "accel", "acceleration", "force", "impulse", "angular",
		     "uv", "index", "count", "mode", "mask", "intensity", "power", "strength",
		     "weight", "radius", "range", "distance", "threshold", "factor", "bias":
			has_blocker = true
		}
	}

	// Compound-noun precedence: e.g. `color_scale` -> Scale, `world_normal` -> Direction,
	// `emissive_intensity` -> Generic, `text_location` -> Position, `base_color` -> Color.
	if kind == .Vec3 {
		if has_scale   do return .Scale
		if has_dir     do return .Direction
		if has_rot     do return .Rotation_Euler
		if has_pos     do return .Position
		if has_blocker do return .Generic
		if has_color   do return .Color_RGB
		return .Generic
	}

	// Vec4 / Quat
	if has_scale   do return .Generic
	if has_rot     do return .Rotation_Quat
	if has_blocker do return .Generic
	if has_color   do return .Color_RGBA
	return kind == .Quat ? .Rotation_Quat : .Generic
}

field_semantic_label :: proc(s: Field_Semantic) -> string {
	switch s {
	case .Generic:        return "Raw Floats"
	case .Color_RGB:      return "Color (RGB)"
	case .Color_RGBA:     return "Color (RGBA)"
	case .Position:       return "Position (3D Gizmo)"
	case .Direction:      return "Direction / Normal"
	case .Rotation_Euler: return "Rotation (Euler deg)"
	case .Rotation_Quat:  return "Rotation (Quat)"
	case .Scale:          return "Scale / Bounds"
	case .Input_Action:   return "Input Action"
	case .Event_Proc:     return "Event Procedure"
	}
	return "Raw Floats"
}

field_semantic_is_color :: #force_inline proc(s: Field_Semantic) -> bool {
	return s == .Color_RGB || s == .Color_RGBA
}

field_semantic_is_gizmoable :: #force_inline proc(s: Field_Semantic) -> bool {
	return s == .Position || s == .Direction || s == .Scale || s == .Rotation_Euler
}
