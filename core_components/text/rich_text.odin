package text

// Dual-Color Mixing, Multi-Stop Corner Gradients & Rich-Text Inline Markup Parser.
//
// Supported inline tags (when `Text.rich_text == true`):
//   <color=#RRGGBB[AA]|name>...</color>         Foreground color override
//   <gradient=#A,#B>...</gradient>              Dual-color vertical gradient span (alias: <grad=...>)
//   <mark=#RRGGBB[AA]|name>...</mark>           Background highlight marker quad behind glyphs (<mark> = warm yellow)
//   <b>...</b>, <i>...</i>, <u>...</u>, <s>...</s>  Inline style overrides
//   \<                                          Literal '<'

import "core:strings"
import "core:unicode/utf8"

Text_Color_Mode :: enum u8 {
	Solid = 0,
	Gradient_Vertical,   // primary (top) -> secondary (bottom)
	Gradient_Horizontal, // primary (left) -> secondary (right)
	Gradient_Diagonal,   // primary (top-left) -> secondary (bottom-right)
	Four_Corner,         // tl = color, tr = color_secondary, bl = color_bottom_left, br = color_bottom_right
}

Text_Gradient_Scope :: enum u8 {
	Per_Glyph = 0, // each character receives the full dual-color blend
	Across_Block,  // smooth gradient interpolated across the entire text block
}

Rich_Rune_Style :: struct {
	color:       [4]f32,
	grad_a:      [4]f32,
	grad_b:      [4]f32,
	mark_color:  [4]f32,
	extra_style: Font_Style,
	has_color:   bool,
	has_grad:    bool,
	has_mark:    bool,
}

@(private = "file")
_hex_nibble :: #force_inline proc(c: u8) -> (u8, bool) {
	switch c {
	case '0' ..= '9': return c - '0', true
	case 'a' ..= 'f': return c - 'a' + 10, true
	case 'A' ..= 'F': return c - 'A' + 10, true
	}
	return 0, false
}

// Parses `#RGB`, `#RGBA`, `#RRGGBB`, `#RRGGBBAA`, or a standard color name.
parse_rich_color :: proc(raw: string, default_alpha: f32 = 1.0) -> (col: [4]f32, ok: bool) {
	s := strings.trim_space(raw)
	if len(s) == 0 do return {}, false
	if s[0] == '#' {
		hex := s[1:]
		switch len(hex) {
		case 3, 4:
			r, r_ok := _hex_nibble(hex[0])
			g, g_ok := _hex_nibble(hex[1])
			b, b_ok := _hex_nibble(hex[2])
			if !r_ok || !g_ok || !b_ok do return {}, false
			a := default_alpha
			if len(hex) == 4 {
				an, a_ok := _hex_nibble(hex[3])
				if !a_ok do return {}, false
				a = f32(an * 17) / 255.0
			}
			return {f32(r * 17) / 255.0, f32(g * 17) / 255.0, f32(b * 17) / 255.0, a}, true
		case 6, 8:
			r0, ok0 := _hex_nibble(hex[0])
			r1, ok1 := _hex_nibble(hex[1])
			g0, ok2 := _hex_nibble(hex[2])
			g1, ok3 := _hex_nibble(hex[3])
			b0, ok4 := _hex_nibble(hex[4])
			b1, ok5 := _hex_nibble(hex[5])
			if !(ok0 && ok1 && ok2 && ok3 && ok4 && ok5) do return {}, false
			a := default_alpha
			if len(hex) == 8 {
				a0, oka0 := _hex_nibble(hex[6])
				a1, oka1 := _hex_nibble(hex[7])
				if !(oka0 && oka1) do return {}, false
				a = f32((a0 << 4) | a1) / 255.0
			}
			return {f32((r0 << 4) | r1) / 255.0, f32((g0 << 4) | g1) / 255.0, f32((b0 << 4) | b1) / 255.0, a}, true
		}
		return {}, false
	}

	low := strings.to_lower(s, context.temp_allocator)
	switch low {
	case "white":         return {1.00, 1.00, 1.00, default_alpha}, true
	case "black":         return {0.00, 0.00, 0.00, default_alpha}, true
	case "red":           return {0.96, 0.24, 0.24, default_alpha}, true
	case "green":         return {0.22, 0.88, 0.42, default_alpha}, true
	case "blue":          return {0.26, 0.56, 1.00, default_alpha}, true
	case "yellow":        return {1.00, 0.90, 0.20, default_alpha}, true
	case "cyan", "aqua":  return {0.18, 0.92, 0.96, default_alpha}, true
	case "magenta":       return {0.96, 0.28, 0.88, default_alpha}, true
	case "orange":        return {1.00, 0.56, 0.16, default_alpha}, true
	case "purple":        return {0.66, 0.36, 0.96, default_alpha}, true
	case "pink":          return {1.00, 0.46, 0.72, default_alpha}, true
	case "gold":          return {1.00, 0.82, 0.28, default_alpha}, true
	case "gray", "grey":  return {0.60, 0.62, 0.66, default_alpha}, true
	}
	return {}, false
}

// Strips supported rich-text tags into `plain` and fills one `Rich_Rune_Style` per UTF-8 rune.
// Malformed or unknown tags remain untouched as literal text.
parse_rich_text :: proc(input: string, allocator := context.temp_allocator) -> (plain: string, styles: []Rich_Rune_Style, has_markup: bool) {
	if strings.index_byte(input, '<') < 0 {
		return input, nil, false
	}

	_Grad_Pair :: struct { a, b: [4]f32, seq: int }
	_Color_Entry :: struct { col: [4]f32, seq: int }

	color_stack: [16]_Color_Entry
	color_depth := 0
	grad_stack:  [16]_Grad_Pair
	grad_depth  := 0
	mark_stack:  [16][4]f32
	mark_depth  := 0
	fg_seq      := 0
	bold_cnt, italic_cnt, under_cnt, strike_cnt: int

	b := strings.builder_make(0, len(input), allocator)
	st := make([dynamic]Rich_Rune_Style, 0, len(input), allocator)

	cur_style :: proc(
		color_stack: ^[16]_Color_Entry, color_depth: int,
		grad_stack:  ^[16]_Grad_Pair, grad_depth: int,
		mark_stack:  ^[16][4]f32, mark_depth: int,
		bold_cnt, italic_cnt, under_cnt, strike_cnt: int,
	) -> Rich_Rune_Style {
		s: Rich_Rune_Style
		// Innermost (most recently opened) foreground tag wins when <color> and <gradient> nest.
		color_seq := color_depth > 0 ? color_stack[color_depth - 1].seq : 0
		grad_seq  := grad_depth > 0 ? grad_stack[grad_depth - 1].seq : 0
		if color_depth > 0 && color_seq >= grad_seq {
			s.has_color = true
			s.color = color_stack[color_depth - 1].col
		} else if grad_depth > 0 {
			s.has_grad = true
			s.grad_a = grad_stack[grad_depth - 1].a
			s.grad_b = grad_stack[grad_depth - 1].b
		}
		if mark_depth > 0 {
			s.has_mark = true
			s.mark_color = mark_stack[mark_depth - 1]
		}
		if bold_cnt > 0   do s.extra_style += {.Bold}
		if italic_cnt > 0 do s.extra_style += {.Italic}
		if under_cnt > 0  do s.extra_style += {.Underline}
		if strike_cnt > 0 do s.extra_style += {.Strikethrough}
		return s
	}

	i := 0
	for i < len(input) {
		// Escaped '\<' -> literal '<'
		if input[i] == '\\' && i + 1 < len(input) && input[i + 1] == '<' {
			has_markup = true
			strings.write_byte(&b, '<')
			append(&st, cur_style(&color_stack, color_depth, &grad_stack, grad_depth, &mark_stack, mark_depth, bold_cnt, italic_cnt, under_cnt, strike_cnt))
			i += 2
			continue
		}

		if input[i] == '<' {
			close_idx := strings.index_byte(input[i + 1:], '>')
			if close_idx > 0 {
				tag_raw := strings.trim_space(input[i + 1 : i + 1 + close_idx])
				matched := false
				low := strings.to_lower(tag_raw, context.temp_allocator)
				switch {
				case low == "b":
					bold_cnt += 1
					matched = true
				case low == "/b":
					if bold_cnt > 0 do bold_cnt -= 1
					matched = true
				case low == "i":
					italic_cnt += 1
					matched = true
				case low == "/i":
					if italic_cnt > 0 do italic_cnt -= 1
					matched = true
				case low == "u":
					under_cnt += 1
					matched = true
				case low == "/u":
					if under_cnt > 0 do under_cnt -= 1
					matched = true
				case low == "s":
					strike_cnt += 1
					matched = true
				case low == "/s":
					if strike_cnt > 0 do strike_cnt -= 1
					matched = true
				case strings.has_prefix(low, "color="):
					if col, cok := parse_rich_color(tag_raw[6:], 1.0); cok {
						if color_depth < len(color_stack) {
							fg_seq += 1
							color_stack[color_depth] = {col = col, seq = fg_seq}
							color_depth += 1
						}
						matched = true
					}
				case low == "/color":
					if color_depth > 0 do color_depth -= 1
					matched = true
				case strings.has_prefix(low, "gradient=") || strings.has_prefix(low, "grad="):
					eq := strings.index_byte(tag_raw, '=')
					arg := tag_raw[eq + 1:]
					if comma := strings.index_byte(arg, ','); comma > 0 {
						ca, oka := parse_rich_color(arg[:comma], 1.0)
						cb, okb := parse_rich_color(arg[comma + 1:], 1.0)
						if oka && okb {
							if grad_depth < len(grad_stack) {
								fg_seq += 1
								grad_stack[grad_depth] = {a = ca, b = cb, seq = fg_seq}
								grad_depth += 1
							}
							matched = true
						}
					}
				case low == "/gradient" || low == "/grad":
					if grad_depth > 0 do grad_depth -= 1
					matched = true
				case low == "mark":
					if mark_depth < len(mark_stack) {
						mark_stack[mark_depth] = {1.0, 0.88, 0.18, 0.45}
						mark_depth += 1
					}
					matched = true
				case strings.has_prefix(low, "mark="):
					if col, cok := parse_rich_color(tag_raw[5:], 0.45); cok {
						if mark_depth < len(mark_stack) {
							mark_stack[mark_depth] = col
							mark_depth += 1
						}
						matched = true
					}
				case low == "/mark":
					if mark_depth > 0 do mark_depth -= 1
					matched = true
				}
				if matched {
					has_markup = true
					i += close_idx + 2
					continue
				}
			}
		}

		r, w := utf8.decode_rune_in_string(input[i:])
		if w <= 0 do break
		strings.write_rune(&b, r)
		append(&st, cur_style(&color_stack, color_depth, &grad_stack, grad_depth, &mark_stack, mark_depth, bold_cnt, italic_cnt, under_cnt, strike_cnt))
		i += w
	}

	if !has_markup {
		strings.builder_destroy(&b)
		delete(st)
		return input, nil, false
	}
	return strings.to_string(b), st[:], true
}

@(private = "file")
_lerp_c4 :: #force_inline proc(a, b: [4]f32, t: f32) -> [4]f32 {
	tc := clamp(t, f32(0.0), f32(1.0))
	return a + (b - a) * tc
}

// Evaluates per-corner colors `[bl, br, tr, tl]` for a quad using dual-color or 4-corner mode.
compute_quad_corner_colors :: proc(
	mode:       Text_Color_Mode,
	scope:      Text_Gradient_Scope,
	primary:    [4]f32,
	secondary:  [4]f32,
	bot_left:   [4]f32,
	bot_right:  [4]f32,
	q_pos:      [2]f32,
	q_size:     [2]f32,
	block_min:  [2]f32,
	block_size: [2]f32,
) -> [4][4]f32 {
	if mode == .Solid {
		return {primary, primary, primary, primary}
	}

	u0, u1, v0, v1: f32 = 0.0, 1.0, 0.0, 1.0
	if scope == .Across_Block {
		bw := max(block_size.x, f32(1e-3))
		bh := max(block_size.y, f32(1e-3))
		u0 = clamp((q_pos.x - block_min.x) / bw, f32(0.0), f32(1.0))
		u1 = clamp((q_pos.x + q_size.x - block_min.x) / bw, f32(0.0), f32(1.0))
		// v=0 at top, v=1 at bottom (matches intuitive top->bottom gradient direction)
		v1 = clamp(1.0 - (q_pos.y - block_min.y) / bh, f32(0.0), f32(1.0))
		v0 = clamp(1.0 - (q_pos.y + q_size.y - block_min.y) / bh, f32(0.0), f32(1.0))
	}

	eval_uv :: proc(mode: Text_Color_Mode, c0, c1, c_bl, c_br: [4]f32, u, v: f32) -> [4]f32 {
		switch mode {
		case .Solid:
			return c0
		case .Gradient_Vertical:
			return _lerp_c4(c0, c1, v)
		case .Gradient_Horizontal:
			return _lerp_c4(c0, c1, u)
		case .Gradient_Diagonal:
			return _lerp_c4(c0, c1, clamp((u + v) * 0.5, f32(0.0), f32(1.0)))
		case .Four_Corner:
			top := _lerp_c4(c0, c1, u)
			bot := _lerp_c4(c_bl, c_br, u)
			return _lerp_c4(top, bot, v)
		}
		return c0
	}

	// Corner order: [0]=bl (u0,v1), [1]=br (u1,v1), [2]=tr (u1,v0), [3]=tl (u0,v0)
	return {
		eval_uv(mode, primary, secondary, bot_left, bot_right, u0, v1),
		eval_uv(mode, primary, secondary, bot_left, bot_right, u1, v1),
		eval_uv(mode, primary, secondary, bot_left, bot_right, u1, v0),
		eval_uv(mode, primary, secondary, bot_left, bot_right, u0, v0),
	}
}
