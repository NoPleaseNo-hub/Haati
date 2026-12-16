package code_canvas

// =============================================================================
// CODE CANVAS TEXT MEASUREMENT, TAB EXPANSION & IME HELPERS (`canvas_render.odin`)
// =============================================================================
// Shared by the virtualized Odin IDE DrawList renderer in `code_studio`:
//   - Tab-aware UTF-8 DrawList text rendering preserving literal `\t` bytes
//   - Sub-pixel prefix width measurement & inverse mouse X -> byte-column hit-testing
//   - Dear ImGui + SDL3 IME activation anchored to the live caret

import "core:mem"
import "core:unicode/utf8"
import im "haati:external/odin-imgui"

@(private = "file")
_str_cptr_range :: #force_inline proc(s: string) -> (begin, end: cstring) {
	if len(s) == 0 do return nil, nil
	p := raw_data(s)
	return cstring(p), cstring(mem.ptr_offset(p, len(s)))
}

@(private = "file")
_measure_str_px :: #force_inline proc(s: string) -> f32 {
	if len(s) == 0 do return 0.0
	b, e := _str_cptr_range(s)
	if font := im.GetFont(); font != nil {
		return im.Font_CalcTextSizeA(font, im.GetFontSize(), max(f32), 0.0, b, e).x
	}
	return im.CalcTextSize(b, e).x
}

// Renders `s` onto `dl` expanding literal `\t` to visual `tab_width` stops while keeping
// the backing Piece Table / buffer bytes 100% untouched (zero temp allocations)!
draw_tab_expanded_text :: proc(dl: ^im.DrawList, s: string, base_x, ly: f32, cur_x: ^f32, vis_col: ^int, tab_width: int, space_w: f32, col_u32: u32) {
	tw := max(tab_width, 1)
	seg_s := 0
	for i := 0; i < len(s); i += 1 {
		if s[i] == '\t' {
			if i > seg_s {
				chunk := s[seg_s:i]
				b, e := _str_cptr_range(chunk)
				im.DrawList_AddText(dl, {base_x + cur_x^, ly}, col_u32, b, e)
				cur_x^ += _measure_str_px(chunk)
				vis_col^ += utf8.rune_count_in_string(chunk)
			}
			step := tw - (vis_col^ % tw)
			cur_x^ += f32(step) * space_w
			vis_col^ += step
			seg_s = i + 1
		}
	}
	if seg_s < len(s) {
		chunk := s[seg_s:]
		b, e := _str_cptr_range(chunk)
		im.DrawList_AddText(dl, {base_x + cur_x^, ly}, col_u32, b, e)
		cur_x^ += _measure_str_px(chunk)
		vis_col^ += utf8.rune_count_in_string(chunk)
	}
}

// Expands a logical line's bytes into a display column offset `x` cleanly respecting `\t` tab stops (zero temp allocations)!
measure_line_prefix_px :: proc(line_str: string, byte_col: int, tab_width: int, space_w: f32) -> f32 {
	lim := clamp(byte_col, 0, len(line_str))
	tw := max(tab_width, 1)
	x: f32 = 0.0
	col_vis := 0
	seg_start := 0
	for i := 0; i < lim; i += 1 {
		if line_str[i] == '\t' {
			if i > seg_start {
				seg := line_str[seg_start:i]
				x += _measure_str_px(seg)
				col_vis += utf8.rune_count_in_string(seg)
			}
			step := tw - (col_vis % tw)
			x += f32(step) * space_w
			col_vis += step
			seg_start = i + 1
		}
	}
	if lim > seg_start {
		x += _measure_str_px(line_str[seg_start:lim])
	}
	return x
}

@(private = "file")
_hit_test_tabfree_segment :: proc(seg: string, target_x: f32) -> int {
	n := len(seg)
	if n == 0 || target_x <= 0.0 do return 0
	// Binary search over UTF-8 rune boundaries: O(log N) Font_CalcTextSizeA calls, zero allocations!
	lo := 0
	hi := n
	for lo < hi {
		mid := (lo + hi) / 2
		// Snap `mid` to start of its UTF-8 codepoint
		for mid > lo && (seg[mid] & 0xC0) == 0x80 {
			mid -= 1
		}
		if mid == lo {
			// Advance one rune from `lo`
			_, sz := utf8.decode_rune_in_string(seg[lo:])
			if sz <= 0 do sz = 1
			nxt := min(lo + sz, n)
			w_lo  := _measure_str_px(seg[:lo])
			w_nxt := _measure_str_px(seg[:nxt])
			return target_x < (w_lo + w_nxt) * 0.5 ? lo : nxt
		}
		if _measure_str_px(seg[:mid]) <= target_x {
			lo = mid
		} else {
			hi = mid
		}
	}
	return lo
}

// Converts an X pixel offset relative to line start back into the nearest UTF-8 byte column (zero allocations, O(log N))!
hit_test_line_byte_col :: proc(line_str: string, rel_x: f32, tab_width: int, space_w: f32) -> int {
	if rel_x <= 0.0 || len(line_str) == 0 do return 0
	tw := max(tab_width, 1)
	x: f32 = 0.0
	col_vis := 0
	seg_start := 0
	n := len(line_str)
	for i := 0; i <= n; i += 1 {
		is_tab := i < n && line_str[i] == '\t'
		if !is_tab && i < n do continue
		if i > seg_start {
			seg := line_str[seg_start:i]
			seg_w := _measure_str_px(seg)
			if rel_x < x + seg_w {
				return seg_start + _hit_test_tabfree_segment(seg, rel_x - x)
			}
			x += seg_w
			col_vis += utf8.rune_count_in_string(seg)
		}
		if is_tab {
			step := tw - (col_vis % tw)
			tab_w := f32(step) * space_w
			if rel_x < x + tab_w * 0.5 {
				return i
			}
			if rel_x < x + tab_w {
				return i + 1
			}
			x += tab_w
			col_vis += step
			seg_start = i + 1
		}
	}
	return n
}

// Activates Dear ImGui + SDL3 text input (`SDL_StartTextInput`) when a custom DrawList
// code canvas is focused, and anchors the OS IME popup directly to the live caret!
canvas_activate_text_input :: proc(caret_pos: im.Vec2, line_h: f32) {
	if io := im.GetIO(); io != nil {
		io.WantTextInput = true
	}
	im.SetNextFrameWantCaptureKeyboard(true)
	if ctx := im.GetCurrentContext(); ctx != nil {
		ctx.PlatformImeData_.WantTextInput   = true
		ctx.PlatformImeData_.WantVisible     = true
		ctx.PlatformImeData_.InputPos        = caret_pos
		ctx.PlatformImeData_.InputLineHeight = max(line_h, 12.0)
		if vp := im.GetWindowViewport(); vp != nil {
			ctx.PlatformImeData_.ViewportId = vp.ID_
		}
	}
}
