package widgets

// Icon buttons, in the shared package so every view gets the same look and
// the same centering.
//
// A glyph is NOT centered by passing it as the button's label: imgui centers
// a label by its advance width, and these glyphs carry side bearing, so the
// icon sits visibly off-center in a square box. Every icon button here takes
// an EMPTY label and draws the glyph centered on the button's own rect. That
// mistake has been made twice in this codebase, so it is fixed in one place.

import "core:math"
import im "haati:external/odin-imgui"
import thm "haati:editor/theme"

// icon_button's `tooltip` parameter shadows the tooltip proc, so the package
// reaches it under a second name (ui_help.odin).
_tooltip :: tooltip

// Draws `glyph` optically centered inside [rmin, rmax] on the current draw list,
// in the current text color. Uses the active baked font's true inked glyph bounds
// (`im.FontBaked_FindGlyph` X0..X1 / Y0..Y1, which already include scaled `GlyphOffset`)
// so Material, Phosphor, and ASCII icon glyphs sit dead-center at EVERY UI scale!
icon_draw_centered :: proc(glyph: cstring, rmin, rmax: im.Vec2, col_override: u32 = 0) {
	if glyph == nil do return
	s := string(glyph)
	if len(s) == 0 do return

	pos: im.Vec2
	used_ink_box := false
	if baked := im.GetFontBaked(); baked != nil {
		x_cursor: f32 = 0
		min_x := f32(1e9)
		max_x := f32(-1e9)
		min_y := f32(1e9)
		max_y := f32(-1e9)
		for r in s {
			g := im.FontBaked_FindGlyph(baked, im.Wchar(r))
			if g != nil {
				if g.X1 > g.X0 && g.Y1 > g.Y0 {
					min_x = min(min_x, x_cursor + g.X0)
					max_x = max(max_x, x_cursor + g.X1)
					min_y = min(min_y, g.Y0)
					max_y = max(max_y, g.Y1)
				}
				x_cursor += g.AdvanceX
			}
		}
		if max_x > min_x && max_y > min_y {
			pos = im.Vec2{
				math.round((rmin.x + rmax.x - (min_x + max_x)) * 0.5),
				math.round((rmin.y + rmax.y - (min_y + max_y)) * 0.5),
			}
			used_ink_box = true
		}
	}
	if !used_ink_box {
		sz := im.CalcTextSize(glyph, nil, false, -1)
		y_comp: f32 = -1.0 * (im.GetFontSize() / 15.0)
		pos = im.Vec2{
			math.round(rmin.x + (rmax.x - rmin.x - sz.x) * 0.5),
			math.round(rmin.y + (rmax.y - rmin.y - sz.y) * 0.5 + y_comp),
		}
	}
	col := col_override != 0 ? col_override : im.GetColorU32(.Text)
	im.DrawList_AddText(im.GetWindowDrawList(), pos, col, glyph)
}

// Drop-in optically centered icon button that honors caller-pushed button/text colors
// (no toggle-style override). `id` must start with "##" or "###".
// Passing `{0, 0}` for `size` creates a square `{GetFrameHeight(), GetFrameHeight()}` button;
// passing `{w, 0}` uses `{w, GetFrameHeight()}`.
icon_button_centered :: proc(
	glyph: cstring,
	id: cstring,
	size: im.Vec2 = {},
	use_phosphor := false,
) -> (clicked: bool) {
	fh := im.GetFrameHeight()
	eff_sz := im.Vec2{
		size.x > 0 ? size.x : fh,
		size.y > 0 ? size.y : fh,
	}
	clicked = im.Button(id, eff_sz)
	rmin := im.GetItemRectMin()
	rmax := im.GetItemRectMax()
	if use_phosphor do push_phosphor_font()
	icon_draw_centered(glyph, rmin, rmax)
	if use_phosphor do pop_phosphor_font()
	return
}

// Rectangular or square centered icon button (`size.x x size.y`). `id` must start with "##".
rect_icon_button :: proc(
	glyph: cstring,
	id: cstring,
	size: im.Vec2,
	tooltip: cstring = "",
	active := false,
	active_color := im.Vec4{},
	use_phosphor := false,
	loc := #caller_location,
) -> (clicked: bool) {
	nc, nv := push_toggle_button_style(active, active_color, false)
	clicked = im.Button(id, size)
	rmin := im.GetItemRectMin()
	rmax := im.GetItemRectMax()
	if use_phosphor do push_phosphor_font()
	icon_draw_centered(glyph, rmin, rmax)
	if use_phosphor do pop_phosphor_font()
	pop_toggle_button_style(nc, nv)
	if tooltip != nil && len(string(tooltip)) > 0 {
		_tooltip(tooltip, im.HoveredFlags_AllowWhenDisabled, loc)
	}
	return
}

// Square Phosphor (`icons.ICON_PH_*`) icon button with optical centering.
phosphor_icon_button :: proc(
	glyph: cstring,
	id: cstring,
	tooltip: cstring = "",
	active := false,
	size: f32 = 0,
	active_color := im.Vec4{},
	loc := #caller_location,
) -> (clicked: bool) {
	h := size > 0 ? size : im.GetFrameHeight()
	return rect_icon_button(glyph, id, im.Vec2{h, h}, tooltip, active, active_color, true, loc)
}

// Ghost (transparent at rest) Phosphor (`icons.ICON_PH_*`) icon button.
phosphor_ghost_icon_button :: proc(
	glyph: cstring,
	id: cstring,
	tooltip: cstring = "",
	active := false,
	size: f32 = 0,
	active_color := im.Vec4{},
	loc := #caller_location,
) -> (clicked: bool) {
	h := size > 0 ? size : im.GetFrameHeight()
	p := thm.palette()
	if active {
		return rect_icon_button(glyph, id, im.Vec2{h, h}, tooltip, true, active_color, true, loc)
	}
	press_flash := thm.with_alpha(active_color.w > 0 ? active_color : p.accent, p.is_light ? f32(0.28) : f32(0.40))
	im.PushStyleColorImVec4(.Button, {0, 0, 0, 0})
	im.PushStyleColorImVec4(.ButtonHovered, p.bg_hover)
	im.PushStyleColorImVec4(.ButtonActive, press_flash)
	im.PushStyleColorImVec4(.Text, p.text_muted)
	clicked = im.Button(id, im.Vec2{h, h})
	rmin := im.GetItemRectMin()
	rmax := im.GetItemRectMax()
	push_phosphor_font()
	icon_draw_centered(glyph, rmin, rmax)
	pop_phosphor_font()
	im.PopStyleColor(4)
	if tooltip != nil && len(string(tooltip)) > 0 {
		_tooltip(tooltip, im.HoveredFlags_AllowWhenDisabled, loc)
	}
	return
}

// A square icon button. `id` must start with "##" — it is the button's imgui
// id and never shows. `size` 0 takes one frame height, so a row of them lines
// up with the fields beside it.
//
// `active` lights the button the way a held toggle reads, and `tooltip` is
// shown on hover (also while disabled, so a disabled control can say why).
icon_button :: proc(
	glyph: cstring,
	id: cstring,
	tooltip: cstring = "",
	active := false,
	size: f32 = 0,
	active_color := im.Vec4{},
	loc := #caller_location,
) -> (clicked: bool) {
	h := size > 0 ? size : im.GetFrameHeight()
	nc, nv := push_toggle_button_style(active, active_color, false)
	clicked = im.Button(id, im.Vec2{h, h})
	icon_draw_centered(glyph, im.GetItemRectMin(), im.GetItemRectMax())
	pop_toggle_button_style(nc, nv)
	// Through the shared tooltip so debug tooltips can add the attribute that
	// registered whatever this button is part of. The parameter shadows the
	// proc name, so the call goes through the alias. `loc` is the CALLER's,
	// forwarded — a hand-drawn button should name the line that drew it, not
	// this helper.
	_tooltip(tooltip, im.HoveredFlags_AllowWhenDisabled, loc)
	return
}

// Transparent-at-rest toolbar/inline icon button using theme hover/active washes.
ghost_icon_button :: proc(
	glyph: cstring,
	id: cstring,
	tooltip: cstring = "",
	active := false,
	size: f32 = 0,
	active_color := im.Vec4{},
	loc := #caller_location,
) -> (clicked: bool) {
	h := size > 0 ? size : im.GetFrameHeight()
	p := thm.palette()
	if active {
		nc, nv := push_toggle_button_style(true, active_color, false)
		clicked = im.Button(id, im.Vec2{h, h})
		icon_draw_centered(glyph, im.GetItemRectMin(), im.GetItemRectMax())
		pop_toggle_button_style(nc, nv)
	} else {
		press_flash := thm.with_alpha(active_color.w > 0 ? active_color : p.accent, p.is_light ? f32(0.28) : f32(0.40))
		im.PushStyleColorImVec4(.Button, {0, 0, 0, 0})
		im.PushStyleColorImVec4(.ButtonHovered, p.bg_hover)
		im.PushStyleColorImVec4(.ButtonActive, press_flash)
		im.PushStyleColorImVec4(.Text, p.text_muted)
		clicked = im.Button(id, im.Vec2{h, h})
		icon_draw_centered(glyph, im.GetItemRectMin(), im.GetItemRectMax())
		im.PopStyleColor(4)
	}
	_tooltip(tooltip, im.HoveredFlags_AllowWhenDisabled, loc)
	return
}

// Merged Roboto + Material Symbols base UI font populated at startup by `editor_fonts_init`.
base_font: ^im.Font

// Standalone Phosphor Regular icon font handle populated at startup by `editor_fonts_init`.
phosphor_font: ^im.Font

// Monospace vector font populated at startup by `editor_fonts_init`.
mono_font: ^im.Font

// Pushes the Phosphor Regular composite font so `icons.ICON_PH_*` glyphs render cleanly.
// Passes `0.0` when `size <= 0` so ImGui preserves the active scaled font size (including
// global UI scale and per-window Ctrl+Wheel zoom). Always pair with `pop_phosphor_font()`.
push_phosphor_font :: proc(size: f32 = 0) {
	if phosphor_font != nil {
		px := size > 0 ? size : f32(0.0)
		im.PushFontFloat(phosphor_font, px)
	}
}

// Pops the Phosphor Regular composite font pushed by `push_phosphor_font`.
pop_phosphor_font :: proc() {
	if phosphor_font != nil {
		im.PopFont()
	}
}
