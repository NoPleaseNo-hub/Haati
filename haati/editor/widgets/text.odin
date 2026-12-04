package widgets

// Type-safe, format-bug-proof ImGui text helpers.
// Routes through im.TextUnformatted(start, end) + Odin fmt.tprintf(..any)
// so untyped Odin strings (icons.ICON_MD_*, MIXED_VALUE_TEXT), 64-bit ints,
// and arbitrary runtime text containing '%' (compiler diagnostics, URLs, paths)
// can never trigger C #c_varargs ABI corruption or vsnprintf crashes.

import "core:fmt"
import "core:strings"
import im "haati:external/odin-imgui"

text :: proc(s: string) {
	if len(s) == 0 {
		im.TextUnformatted("")
		return
	}
	raw := raw_data(s)
	start := cstring(raw)
	end := cstring(rawptr(uintptr(raw) + uintptr(len(s))))
	im.TextUnformatted(start, end)
}

textf :: proc(format: string, args: ..any) {
	text(fmt.tprintf(format, ..args))
}

text_colored :: proc(col: im.Vec4, s: string) {
	im.PushStyleColorImVec4(.Text, col)
	text(s)
	im.PopStyleColor()
}

text_coloredf :: proc(col: im.Vec4, format: string, args: ..any) {
	text_colored(col, fmt.tprintf(format, ..args))
}

text_disabled :: proc(s: string) {
	im.PushStyleColorImVec4(.Text, im.GetStyleColorVec4(.TextDisabled)^)
	text(s)
	im.PopStyleColor()
}

text_disabledf :: proc(format: string, args: ..any) {
	text_disabled(fmt.tprintf(format, ..args))
}

text_wrapped :: proc(s: string) {
	im.PushTextWrapPos(0.0)
	text(s)
	im.PopTextWrapPos()
}

text_wrappedf :: proc(format: string, args: ..any) {
	text_wrapped(fmt.tprintf(format, ..args))
}

// Truncates `s` to at most `max_bytes` bytes without splitting a multi-byte UTF-8 sequence.
utf8_safe_prefix :: proc(s: string, max_bytes: int) -> string {
	if max_bytes <= 0 do return ""
	if len(s) <= max_bytes do return s
	end := max_bytes
	for end > 0 && (s[end] & 0xC0) == 0x80 {
		end -= 1
	}
	return s[:end]
}

// Splits `ident` on `_` and camelCase/PascalCase boundaries into temporary word slices.
@(private = "file")
_split_ident_words :: proc(s: string, allocator := context.temp_allocator) -> []string {
	out := make([dynamic]string, 0, 8, allocator)
	start := 0
	for i := 0; i < len(s); i += 1 {
		c := s[i]
		if c == '_' || c == '-' || c == ' ' {
			if i > start do append(&out, s[start:i])
			start = i + 1
			continue
		}
		if i > start {
			prev := s[i - 1]
			is_upper := c >= 'A' && c <= 'Z'
			prev_lower := prev >= 'a' && prev <= 'z'
			prev_digit := prev >= '0' && prev <= '9'
			next_lower := i + 1 < len(s) && s[i + 1] >= 'a' && s[i + 1] <= 'z'
			prev_upper := prev >= 'A' && prev <= 'Z'
			// Split `fooBar` at `B`, and `RGBColor` between `B` and `C`.
			if is_upper && (prev_lower || prev_digit || (prev_upper && next_lower)) {
				append(&out, s[start:i])
				start = i
			}
		}
	}
	if start < len(s) do append(&out, s[start:])
	return out[:]
}

// Formats an Odin `snake_case` or `camelCase` identifier into a clean UI label
// with smart unit suffixes and acronym casing (`problem_check_delay_sec` -> `"Problem Check Delay (s)"`).
humanize_label :: proc(ident: string, allocator := context.temp_allocator) -> string {
	if ident == "" do return ""
	s := ident
	unit_suffix := ""
	if strings.has_suffix(s, "_sec") {
		s = s[:len(s) - 4]
		unit_suffix = " (s)"
	} else if strings.has_suffix(s, "_ms") {
		s = s[:len(s) - 3]
		unit_suffix = " (ms)"
	} else if strings.has_suffix(s, "_hz") {
		s = s[:len(s) - 3]
		unit_suffix = " (Hz)"
	} else if strings.has_suffix(s, "_px") {
		s = s[:len(s) - 3]
		unit_suffix = " (px)"
	} else if strings.has_suffix(s, "_pct") {
		s = s[:len(s) - 4]
		unit_suffix = " (%)"
	} else if strings.has_suffix(s, "_deg") {
		s = s[:len(s) - 4]
		unit_suffix = " (deg)"
	} else if strings.has_suffix(s, "_mb") {
		s = s[:len(s) - 3]
		unit_suffix = " (MB)"
	}

	parts := _split_ident_words(s, context.temp_allocator)
	sb := strings.builder_make(0, len(ident) + 12, allocator)
	wrote := 0
	for raw_w in parts {
		if raw_w == "" do continue
		if wrote > 0 do strings.write_byte(&sb, ' ')
		wrote += 1
		lw := strings.to_lower(raw_w, context.temp_allocator)
		switch lw {
		case "ui":    strings.write_string(&sb, "UI")
		case "ide":   strings.write_string(&sb, "IDE")
		case "fps":   strings.write_string(&sb, "FPS")
		case "hz":    strings.write_string(&sb, "Hz")
		case "csg":   strings.write_string(&sb, "CSG")
		case "ik":    strings.write_string(&sb, "IK")
		case "mcp":   strings.write_string(&sb, "MCP")
		case "vfs":   strings.write_string(&sb, "VFS")
		case "ssao":  strings.write_string(&sb, "SSAO")
		case "fxaa":  strings.write_string(&sb, "FXAA")
		case "taa":   strings.write_string(&sb, "TAA")
		case "gi":    strings.write_string(&sb, "GI")
		case "fov":   strings.write_string(&sb, "FOV")
		case "lod":   strings.write_string(&sb, "LOD")
		case "gpu":   strings.write_string(&sb, "GPU")
		case "cpu":   strings.write_string(&sb, "CPU")
		case "dpi":   strings.write_string(&sb, "DPI")
		case "os":    strings.write_string(&sb, "OS")
		case "ram":   strings.write_string(&sb, "RAM")
		case "ai":    strings.write_string(&sb, "AI")
		case "vfx":   strings.write_string(&sb, "VFX")
		case "vsync": strings.write_string(&sb, "VSync")
		case "rgb":   strings.write_string(&sb, "RGB")
		case "rgba":  strings.write_string(&sb, "RGBA")
		case "hdr":   strings.write_string(&sb, "HDR")
		case "uv":    strings.write_string(&sb, "UV")
		case "id":    strings.write_string(&sb, "ID")
		case "2d":    strings.write_string(&sb, "2D")
		case "3d":    strings.write_string(&sb, "3D")
		case:
			c0 := lw[0]
			if c0 >= 'a' && c0 <= 'z' {
				strings.write_byte(&sb, c0 - 32)
				strings.write_string(&sb, lw[1:])
			} else {
				strings.write_string(&sb, lw)
			}
		}
	}
	if unit_suffix != "" {
		strings.write_string(&sb, unit_suffix)
	}
	return strings.to_string(sb)
}

// Low-LOC token heuristic identifying color-valued `[3]f32` / `[4]f32` fields
// without false positives on scalar/spatial modifiers like `color_scale` or `emissive_intensity`.
is_color_field_name :: proc(name: string) -> bool {
	if name == "" do return false
	has_color_tok := false
	for w in _split_ident_words(name, context.temp_allocator) {
		lw := strings.to_lower(w, context.temp_allocator)
		switch lw {
		case "scale", "offset", "dir", "direction", "pos", "position", "vel", "velocity",
		     "size", "extents", "bounds", "uv", "normal", "rot", "rotation", "angle",
		     "euler", "quat", "speed", "index", "count", "mode", "mask", "intensity",
		     "power", "strength", "weight", "radius", "range", "distance", "threshold",
		     "factor", "bias":
			return false
		case "color", "colour", "tint", "albedo", "emissive", "emission",
		     "ambient", "diffuse", "specular", "rgba", "rgb":
			has_color_tok = true
		}
	}
	return has_color_tok
}
