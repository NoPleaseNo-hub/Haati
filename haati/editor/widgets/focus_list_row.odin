package widgets

// Shared Cylindrical Drum-Roll Animated Search List Row (`focus_list_row`).
//
// Gives every scrollable search/picker list across Haati (Scene Add Node / Attach Component,
// Blueprint Studio Add Node & Pin-Drop, Shared Package Catalog Tree, Input Manager Picker,
// Search Everywhere, and Code Studio Autocomplete) a physical mechanical drum-roll feel
// rendered purely with 2D ImGui rects (zero textures, zero 3D meshes, zero heap allocs):
//   - Cylindrical projection around a smoothly damped `focus_y` (`1 - exp(-22 * dt)`):
//       t = clamp((row_center_y - focus_y) / (panel_h * 0.55), -1, 1)
//       theta = t * 1.25 rad (~72 deg),  c = cos(theta)
//       width  = 1.0 (full uniform width — zero horizontal shrinking/truncation!)
//       height ~ lerp(0.64, 1.0, c)     (smooth vertical focus sizing)
//       alpha  ~ lerp(0.28, 1.0, c^1.5) (natural edge recession into background)
//   - C1-continuous analytical outward vertical packing (`focus_list_calc_drum_packed_y`):
//     integrates `h_scale(t)` outward from `focus_y` so shrunken outer pills pull tightly
//     together with zero awkward gaps, zero row-boundary snap, zero TreeNode overlap, and
//     zero scrollbar jitter (underlying ImGui hit-test slots remain steady).
//   - Crisp 1 px `#252B36` subtle pill outlines on every visible non-focal row, with a
//     warm `#D4AF37` gold border + subtle warm sheen + enlarged integer-baked text
//     exclusively on the focal row (always painted LAST on top of sibling pills).
//   - Clean 0-spin idle settling (`focus_list_has_active_anim()`) + reduced-motion bypass
//     (`animated_search_focus = false`) + delayed hover tooltips (`tooltip_delayed`).

import "core:fmt"
import "core:math"
import im "haati:external/odin-imgui"
import thm "haati:editor/theme"

// Live Editor Settings toggle (synced from `editor_visuals.appearance_settings.animated_search_focus`).
// When `false` (reduced motion), rows highlight instantaneously with zero cylindrical warp or tween.
animated_search_focus: bool = true

Focus_Row_Anim_Config :: struct {
	max_scale:   f32, // Pop-forward text magnification (default 1.14x)
	slide_px:    f32, // Subtle playful horizontal slide-in (default 5.0 px)
	expand_y_px: f32, // Vertical pop-forward bleed on focal card (default 3.0 px)
	speed:       f32, // Exponential convergence rate (default 18.0 /s)
	settle_eps:  f32, // Snap threshold to release 0-spin idle pacing (default 0.002)
}

FOCUS_ROW_DEFAULT_CFG :: Focus_Row_Anim_Config{
	max_scale   = 1.14,
	slide_px    = 5.0,
	expand_y_px = 3.0,
	speed       = 18.0,
	settle_eps  = 0.002,
}

Focus_Drum_Config :: struct {
	radius_factor:  f32, // Virtual cylinder radius as fraction of panel height (default 0.55)
	max_angle_rad:  f32, // Max cylinder angle at |t| = 1 (default 1.25 rad ~= 71.6 deg)
	min_w_scale:    f32, // Outer width fraction via cos^2 (default 0.70)
	min_h_scale:    f32, // Outer height fraction via cos (default 0.48)
	min_alpha:      f32, // Outer opacity falloff via cos^1.5 (default 0.22)
	min_text_scale: f32, // Outer text scale via cos (default 0.78)
	focus_speed:    f32, // Exponential damping speed for focus_y (default 22.0 /s)
	focus_eps_px:   f32, // Pixel settle epsilon for 0-spin idle (default 0.25 px)
	pad_x:          f32, // Horizontal inset inside panel (default 6.0 px)
}

FOCUS_DRUM_DEFAULT_CFG :: Focus_Drum_Config{
	radius_factor  = 0.55,
	max_angle_rad  = 1.25,
	min_w_scale    = 1.00, // Full uniform horizontal width — NEVER shrink rows length-wise!
	min_h_scale    = 0.64,
	min_alpha      = 0.28,
	min_text_scale = 0.80,
	focus_speed    = 22.0,
	focus_eps_px   = 0.25,
	pad_x          = 6.0,
}

Focus_Drum_Row_Visual :: struct {
	rect_min:   [2]f32,
	rect_max:   [2]f32,
	alpha:      f32,
	text_scale: f32,
	cos_theta:  f32,
	w_scale:    f32,
	h_scale:    f32,
}

Focus_Row_Lens_Geom :: struct {
	card_min:     [2]f32,
	card_max:     [2]f32,
	pill_min:     [2]f32,
	pill_max:     [2]f32,
	text_scale:   f32,
	slide_x:      f32,
	shadow_alpha: f32,
	border_alpha: f32,
}

Focus_List_Row_Opts :: struct {
	id:              cstring,
	label:           string,
	icon:            cstring,
	badge_text:      string,
	badge_color:     im.Vec4,
	subtitle:        string,
	text_color:      im.Vec4, // zero alpha uses theme `text_primary`
	accent_color:    im.Vec4, // zero alpha uses theme `accent`
	selected:        bool,
	disabled:        bool,
	row_height:      f32, // <= 0 uses ImGui text line height + 6
	row_width:       f32, // <= 0 fills `GetContentRegionAvail().x`
	scroll_into:     bool,
	tooltip_doc:     string,
	tooltip_delay:   f32, // <= 0 uses global `widgets.tooltip_idle_delay_sec`
	allow_hover_sel: bool,
	compact:         bool, // tighter padding for dense autocomplete/menu lists
}

Focus_List_Row_Result :: struct {
	clicked: bool,
	hovered: bool,
	focus_t: f32,
}

// Crisp mechanical-drum palette accents (dark pill outline `#252B36`, gold focal highlight `#D4AF37`).
@(private = "file")
_DRUM_OUTLINE_DARK :: im.Vec4{37.0 / 255.0, 43.0 / 255.0, 54.0 / 255.0, 1.0} // #252B36
@(private = "file")
_DRUM_GOLD_BORDER  :: im.Vec4{212.0 / 255.0, 175.0 / 255.0, 55.0 / 255.0, 1.0} // #D4AF37

@(private = "file")
_Focus_Anim_Slot :: struct {
	key:        u64,
	t:          f32,
	last_frame: i32,
}

@(private = "file")
_FOCUS_SLOT_CAP :: 64

@(private = "file")
_focus_slots: [_FOCUS_SLOT_CAP]_Focus_Anim_Slot

@(private = "file")
_Focus_Drum_Slot :: struct {
	key:             u64,
	focus_y:         f32,
	last_mouse_y:    f32,
	keyboard_locked: bool,
	initialized:     bool,
	last_frame:      i32,
}

@(private = "file")
_FOCUS_DRUM_CAP :: 24

@(private = "file")
_focus_drum_slots: [_FOCUS_DRUM_CAP]_Focus_Drum_Slot

@(private = "package")
_focus_last_active_frame: i32 = -10

@(private = "file")
_Focus_Buffered_Row :: struct {
	t:            f32,
	hovered:      bool,
	selected:     bool,
	scroll_into:  bool,
	base_min:     [2]f32,
	base_max:     [2]f32,
	clip_min:     [2]f32,
	clip_max:     [2]f32,
	text_col:     im.Vec4,
	accent_col:   im.Vec4,
	badge_col:    im.Vec4,
	disabled:     bool,
	compact:      bool,
	base_font_px: f32,
	icon_buf:     [16]u8,
	badge_buf:    [48]u8,
	label_buf:    [256]u8,
	sub_buf:      [192]u8,
}

@(private = "file")
_FOCUS_ROW_POOL_CAP :: 256

@(private = "file")
_focus_row_pool: [_FOCUS_ROW_POOL_CAP]_Focus_Buffered_Row

@(private = "file")
_focus_row_pool_len: int = 0

@(private = "file")
_Focus_List_Frame :: struct {
	drum_key:        u64,
	panel_min:       [2]f32,
	panel_max:       [2]f32,
	block_min_y:     f32,
	block_max_y:     f32,
	has_block_y:     bool,
	row_start:       int,
	row_count:       int,
	sel_center_y:    f32,
	has_sel:         bool,
	sel_scroll_into: bool,
	hov_center_y:    f32,
	has_hov:         bool,
	win_hovered:     bool,
}

@(private = "file")
_FOCUS_OVERLAY_STACK_MAX :: 8

@(private = "file")
_focus_list_stack: [_FOCUS_OVERLAY_STACK_MAX]_Focus_List_Frame

@(private = "file")
_focus_overlay_depth: int = 0

@(private = "file")
_copy_zbuf :: proc(dst: []u8, s: string) {
	if len(dst) == 0 do return
	safe := utf8_safe_prefix(s, len(dst) - 1)
	if len(safe) > 0 do copy(dst[:len(safe)], safe)
	dst[len(safe)] = 0
}

@(private = "file")
_sanitize_f32 :: #force_inline proc "contextless" (v, fallback: f32) -> f32 {
	return (math.is_nan(v) || math.is_inf(v)) ? fallback : v
}

// Pure framerate-independent exponential damper for search-row focus transitions.
// Sanitizes invalid/negative/huge `dt` and snaps cleanly at `settle_eps` so 0-spin idle
// pacing can sleep as soon as motion finishes.
focus_list_step_factor :: proc(
	current:    f32,
	target:     f32,
	dt:         f32,
	speed:      f32 = 18.0,
	settle_eps: f32 = 0.002,
	enabled:    bool = true,
) -> (next: f32, active: bool) {
	cur := clamp(_sanitize_f32(current, 0.0), 0.0, 1.0)
	tgt := clamp(_sanitize_f32(target,  0.0), 0.0, 1.0)
	if !enabled {
		return tgt, false
	}
	eps := clamp(_sanitize_f32(settle_eps, 0.002), 0.0001, 0.05)
	if abs(tgt - cur) <= eps {
		return tgt, false
	}
	safe_dt := _sanitize_f32(dt, 0.0)
	if safe_dt <= 0.0 {
		return cur, true
	}
	safe_dt = min(safe_dt, 0.1)
	spd   := max(_sanitize_f32(speed, 18.0), 1.0)
	alpha := 1.0 - math.exp(-spd * safe_dt)
	next   = clamp(cur + (tgt - cur) * alpha, 0.0, 1.0)
	if abs(tgt - next) <= eps {
		return tgt, false
	}
	return next, true
}

// Pure framerate-independent exponential damper for the virtual drum's `focus_y` coordinate.
// Uses `1 - exp(-22 * dt)` by default so sweeping the mouse feels like spinning a weighted drum,
// and snaps within `eps_px` (0.25 px) so 0-spin idle pacing sleeps immediately once settled.
focus_list_step_focus_y :: proc(
	current_y: f32,
	target_y:  f32,
	dt:        f32,
	speed:     f32 = 22.0,
	eps_px:    f32 = 0.25,
	enabled:   bool = true,
) -> (next_y: f32, active: bool) {
	tgt := _sanitize_f32(target_y, 0.0)
	cur := _sanitize_f32(current_y, tgt)
	if !enabled {
		return tgt, false
	}
	eps := clamp(_sanitize_f32(eps_px, 0.25), 0.01, 4.0)
	if abs(tgt - cur) <= eps {
		return tgt, false
	}
	safe_dt := _sanitize_f32(dt, 0.0)
	if safe_dt <= 0.0 {
		return cur, true
	}
	safe_dt = min(safe_dt, 0.1)
	spd    := max(_sanitize_f32(speed, 22.0), 1.0)
	alpha  := 1.0 - math.exp(-spd * safe_dt)
	next_y  = cur + (tgt - cur) * alpha
	if abs(tgt - next_y) <= eps {
		return tgt, false
	}
	return next_y, true
}

// Exact C1-continuous analytical outward packing for a row on the cylindrical drum.
// Integrates `h_scale(u) = lerp(min_h, 1.0, cos(u * max_angle))` outward from `focus_y`
// so shrunken outer rows pull tightly together (`dy ~= h + gap * cos(theta)`) with
// zero empty gaps, zero row-boundary snap, and zero scrollbar jitter.
focus_list_calc_drum_packed_y :: proc(
	row_center_y: f32,
	focus_y:      f32,
	panel_h:      f32,
	base_h:       f32,
	cfg := FOCUS_DRUM_DEFAULT_CFG,
) -> f32 {
	cy     := _sanitize_f32(row_center_y, 0.0)
	fy     := _sanitize_f32(focus_y, cy)
	bh     := max(_sanitize_f32(base_h, 24.0), 8.0)
	ph     := max(_sanitize_f32(panel_h, bh * 6.0), bh * 2.0)
	rf     := clamp(_sanitize_f32(cfg.radius_factor, 0.55), 0.2, 2.0)
	ang    := clamp(_sanitize_f32(cfg.max_angle_rad, 1.25), 0.1, 1.50)
	min_h  := clamp(_sanitize_f32(cfg.min_h_scale, 0.48), 0.25, 1.0)
	radius := max(ph * rf, bh * 2.5, 40.0)

	t_raw := (cy - fy) / radius
	abs_t := abs(t_raw)
	sign: f32 = t_raw >= 0.0 ? 1.0 : -1.0

	if abs_t <= 1.0 {
		offset_norm := min_h * t_raw + (1.0 - min_h) * (math.sin(t_raw * ang) / ang)
		return fy + radius * offset_norm
	}
	edge_norm  := min_h + (1.0 - min_h) * (math.sin(ang) / ang)
	edge_slope := math.lerp(min_h, f32(1.0), math.cos(ang))
	return fy + sign * radius * (edge_norm + edge_slope * (abs_t - 1.0))
}

// Pure 2D cylindrical drum-roll projection for a single row (`t -> theta -> cos(theta)`).
// Derives centered width (`c^2`), foreshortened height (`c`), packed Y position,
// opacity falloff (`c^1.5`), and text scale (`c`) with full NaN/Inf/tiny-panel guards.
focus_list_calc_drum_row :: proc(
	panel_min:    [2]f32,
	panel_max:    [2]f32,
	row_center_y: f32,
	focus_y:      f32,
	base_h:       f32,
	cfg := FOCUS_DRUM_DEFAULT_CFG,
	pack_y:       bool = true,
) -> (vis: Focus_Drum_Row_Visual) {
	px0 := _sanitize_f32(panel_min.x, 0.0)
	py0 := _sanitize_f32(panel_min.y, 0.0)
	px1 := _sanitize_f32(panel_max.x, px0 + 120.0)
	py1 := _sanitize_f32(panel_max.y, py0 + 200.0)
	lo_x, hi_x := min(px0, px1), max(px0, px1)
	lo_y, hi_y := min(py0, py1), max(py0, py1)
	pw := max(hi_x - lo_x, 12.0)
	ph := max(hi_y - lo_y, 24.0)

	bh     := max(_sanitize_f32(base_h, 24.0), 6.0)
	cy     := _sanitize_f32(row_center_y, (lo_y + hi_y) * 0.5)
	fy     := _sanitize_f32(focus_y, cy)
	rf     := clamp(_sanitize_f32(cfg.radius_factor, 0.55), 0.2, 2.0)
	ang    := clamp(_sanitize_f32(cfg.max_angle_rad, 1.25), 0.1, 1.50)
	min_w  := clamp(_sanitize_f32(cfg.min_w_scale, 1.00), 0.35, 1.0)
	min_h  := clamp(_sanitize_f32(cfg.min_h_scale, 0.64), 0.25, 1.0)
	min_a  := clamp(_sanitize_f32(cfg.min_alpha, 0.28), 0.05, 1.0)
	min_ts := clamp(_sanitize_f32(cfg.min_text_scale, 0.80), 0.55, 1.0)
	pad_x  := clamp(_sanitize_f32(cfg.pad_x, 6.0), 0.0, pw * 0.25)

	radius := max(ph * rf, bh * 2.5, 40.0)
	t      := clamp((cy - fy) / radius, -1.0, 1.0)
	theta  := t * ang
	c      := clamp(math.cos(theta), 0.0, 1.0)

	w_scale    := min_w >= 0.999 ? f32(1.0) : math.lerp(min_w, f32(1.0), c * c)
	h_scale    := math.lerp(min_h, f32(1.0), c)
	alpha      := math.lerp(min_a, f32(1.0), c * math.sqrt(c))
	text_scale := math.lerp(min_ts, f32(1.0), c)

	max_w := max(pw - pad_x * 2.0, 8.0)
	w     := max(max_w * w_scale, 8.0)
	h     := max(bh * h_scale, 4.0)

	center_y := pack_y ? focus_list_calc_drum_packed_y(cy, fy, ph, bh, cfg) : cy
	rx0 := lo_x + (pw - w) * 0.5
	ry0 := center_y - h * 0.5

	return Focus_Drum_Row_Visual{
		rect_min   = {rx0, ry0},
		rect_max   = {rx0 + w, ry0 + h},
		alpha      = alpha,
		text_scale = text_scale,
		cos_theta  = c,
		w_scale    = w_scale,
		h_scale    = h_scale,
	}
}

// Quantizes text size to crisp integer pixel heights (`[6..96]`) so Dear ImGui 1.92
// never bakes dozens of fractional atlas strips during a 60-240 Hz drum sweep or tween.
focus_list_quantize_font_size :: proc(base_px: f32, scale: f32) -> f32 {
	b := (math.is_nan(base_px) || math.is_inf(base_px) || base_px <= 1.0) ? f32(14.0) : clamp(base_px, 6.0, 72.0)
	s := (math.is_nan(scale)   || math.is_inf(scale)) ? f32(1.0) : clamp(scale, 0.75, 3.00)
	return clamp(math.round(b * s), 6.0, 96.0)
}

// Computes exact pop-forward lens geometry from a fixed underlying row slot (`base_min..base_max`).
focus_list_compute_lens_geometry :: proc(
	base_min: [2]f32,
	base_max: [2]f32,
	t:        f32,
	cfg := FOCUS_ROW_DEFAULT_CFG,
) -> (g: Focus_Row_Lens_Geom) {
	clamped_t := clamp(_sanitize_f32(t, 0.0), 0.0, 1.0)
	lo := [2]f32{min(base_min.x, base_max.x), min(base_min.y, base_max.y)}
	hi := [2]f32{max(base_min.x, base_max.x), max(base_min.y, base_max.y)}
	// Quadratic ease-out on top of exponential decay gives a snappy pop-in with gentle landing.
	e := clamped_t * (2.0 - clamped_t)
	ex_y := clamp(_sanitize_f32(cfg.expand_y_px, 3.0), 0.0, 8.0) * e
	ex_x := f32(2.0) * e

	g.card_min     = {lo.x - ex_x, lo.y - ex_y}
	g.card_max     = {hi.x + ex_x, hi.y + ex_y}
	card_h         := max(g.card_max.y - g.card_min.y, 0.0)
	pill_w         := f32(3.5) * e
	pill_inset     := min(f32(3.0), card_h * 0.25)
	g.pill_min     = {min(g.card_min.x + 1.0, g.card_max.x), g.card_min.y + pill_inset}
	g.pill_max     = {min(g.pill_min.x + pill_w, g.card_max.x), max(g.card_max.y - pill_inset, g.pill_min.y)}
	g.text_scale   = 1.0 + (clamp(_sanitize_f32(cfg.max_scale, 1.14), 1.0, 1.30) - 1.0) * e
	g.slide_x      = clamp(_sanitize_f32(cfg.slide_px, 5.0), 0.0, 16.0) * e
	g.shadow_alpha = 0.28 * e
	g.border_alpha = 0.62 * e
	return g
}

// Returns `true` ONLY while at least one search-list row or drum `focus_y` actively moved on the
// current or immediately preceding ImGui frame (used by editor main loop to avoid sleeping
// mid-tween, while dropping back to 0% idle CPU/GPU the instant all motion settles or closes).
focus_list_has_active_anim :: proc() -> bool {
	if !animated_search_focus do return false
	if im.GetCurrentContext() == nil do return false
	cur_f := im.GetFrameCount()
	return _focus_last_active_frame >= cur_f - 1
}

// Marks the current frame as having an active UI focus spring (e.g. Text IDE Drum Roll)
// so the 0-spin idle frame pacer stays smooth until the spring settles.
focus_list_note_active_anim :: proc() {
	if im.GetCurrentContext() == nil do return
	_focus_last_active_frame = im.GetFrameCount()
}

// Resets all cached row animation slots, drum `focus_y` states & overlay stack (clean state for tests or shutdown).
focus_list_reset_anim_state :: proc() {
	for &s in _focus_slots do s = {}
	for &d in _focus_drum_slots do d = {}
	_focus_last_active_frame = -10
	_focus_overlay_depth     = 0
	_focus_row_pool_len      = 0
	for &fr in _focus_list_stack do fr = {}
}

@(private = "file")
_focus_step_slot :: proc(key: u64, target: f32, dt: f32, cur_frame: i32, cfg: Focus_Row_Anim_Config) -> f32 {
	if !animated_search_focus {
		return target
	}
	found := -1
	free_i := -1
	oldest_i := 0
	for &s, i in _focus_slots {
		if s.key == key && key != 0 {
			found = i
			break
		}
		if s.key == 0 && free_i < 0 {
			free_i = i
		}
		if s.last_frame < _focus_slots[oldest_i].last_frame ||
		   (s.last_frame == _focus_slots[oldest_i].last_frame && s.t < _focus_slots[oldest_i].t) {
			oldest_i = i
		}
	}

	// Never allocate or evict animation slots for steady unfocused rows (`target == 0`),
	// keeping 100-10,000-row lists completely immune to LRU eviction thrash and busy-spin!
	if found < 0 && target <= 0.0001 {
		return 0.0
	}

	idx := found
	if idx < 0 {
		idx = free_i >= 0 ? free_i : oldest_i
		_focus_slots[idx] = _Focus_Anim_Slot{
			key        = key,
			t          = 0.0,
			last_frame = cur_frame - 1,
		}
	} else if cur_frame - _focus_slots[idx].last_frame > 3 {
		// Popup was reopened after being closed -> start cleanly from 0 so reopen pops smoothly!
		_focus_slots[idx].t = 0.0
	}

	next_t, active := focus_list_step_factor(_focus_slots[idx].t, target, dt, cfg.speed, cfg.settle_eps, true)
	if !active && next_t <= 0.0001 {
		// Recycle settled unfocused slot immediately!
		_focus_slots[idx] = {}
		return 0.0
	}
	_focus_slots[idx].t          = next_t
	_focus_slots[idx].last_frame = cur_frame
	if active {
		_focus_last_active_frame = cur_frame
	}
	return next_t
}

@(private = "file")
_focus_get_or_create_drum :: proc(key: u64, cur_frame: i32) -> ^_Focus_Drum_Slot {
	free_i := -1
	oldest_i := 0
	for &d, i in _focus_drum_slots {
		if d.initialized && d.key == key {
			return &d
		}
		if !d.initialized && free_i < 0 {
			free_i = i
		}
		if d.last_frame < _focus_drum_slots[oldest_i].last_frame {
			oldest_i = i
		}
	}
	idx := free_i >= 0 ? free_i : oldest_i
	_focus_drum_slots[idx] = _Focus_Drum_Slot{
		key         = key,
		initialized = false,
		last_frame  = cur_frame - 10,
	}
	return &_focus_drum_slots[idx]
}

// Brackets a scrollable list of `focus_list_row(...)` items so visible pills are projected
// onto the virtual drum (`cos(theta)` width/height/packed-Y/alpha) and the focal gold card
// is painted LAST on top of sibling pills — clipped strictly to the scroll viewport and
// always underneath delayed hover tooltips.
focus_list_begin :: proc() {
	if _focus_overlay_depth < _FOCUS_OVERLAY_STACK_MAX {
		dl := im.GetWindowDrawList()
		cmin := dl != nil ? im.DrawList_GetClipRectMin(dl) : im.Vec2{0, 0}
		cmax := dl != nil ? im.DrawList_GetClipRectMax(dl) : im.Vec2{300, 300}
		win_id := u64(im.GetID("##flr_drum_panel"))
		_focus_list_stack[_focus_overlay_depth] = _Focus_List_Frame{
			drum_key    = win_id ~ (u64(_focus_overlay_depth + 1) * 0x9e3779b97f4a7c15),
			panel_min   = {cmin.x, cmin.y},
			panel_max   = {cmax.x, cmax.y},
			row_start   = _focus_row_pool_len,
			row_count   = 0,
			win_hovered = im.IsWindowHovered(im.HoveredFlags_ChildWindows | im.HoveredFlags_AllowWhenBlockedByActiveItem),
		}
	}
	_focus_overlay_depth += 1
}

focus_list_end :: proc() {
	if _focus_overlay_depth <= 0 do return
	_focus_overlay_depth -= 1
	if _focus_overlay_depth >= _FOCUS_OVERLAY_STACK_MAX do return
	fr := &_focus_list_stack[_focus_overlay_depth]
	defer {
		_focus_row_pool_len = min(fr.row_start, _FOCUS_ROW_POOL_CAP)
		fr.row_count = 0
	}
	if fr.row_count <= 0 do return
	_draw_focus_drum_pass(fr)
}

@(private = "file")
_draw_drum_pill_row :: proc(
	dl:        ^im.DrawList,
	r:         ^_Focus_Buffered_Row,
	card_min:  [2]f32,
	card_max:  [2]f32,
	alpha:     f32,
	text_scale:f32,
	is_focal:  bool,
	focal_t:   f32,
) {
	p := thm.palette()
	is_light_theme := (p.bg_elevated.x + p.bg_elevated.y + p.bg_elevated.z) > 1.5
	a := clamp(alpha, 0.0, 1.0)
	if a <= 0.01 || card_max.x <= card_min.x + 1.0 || card_max.y <= card_min.y + 1.0 do return

	card_h := card_max.y - card_min.y
	rounding := clamp(card_h * 0.22, 3.0, 6.0)

	if is_focal {
		e := focal_t * (2.0 - focal_t)
		// 1. Soft elevation drop shadow under focal pill
		sh_a := 0.30 * e * a
		if sh_a > 0.01 {
			im.DrawList_AddRectFilled(
				dl,
				{card_min.x + 1.0, card_min.y + 2.0},
				{card_max.x + 2.0, card_max.y + 4.0},
				im.GetColorU32ImVec4({0.0, 0.0, 0.0, sh_a}),
				rounding + 1.0,
			)
		}

		// 2. Elevated focal pill fill with subtle warm gold sheen (opaque so underlying pills never ghost through)
		base_bg := p.bg_elevated
		gold := _DRUM_GOLD_BORDER
		card_bg := im.Vec4{
			base_bg.x + (gold.x - base_bg.x) * 0.13 * e,
			base_bg.y + (gold.y - base_bg.y) * 0.13 * e,
			base_bg.z + (gold.z - base_bg.z) * 0.13 * e,
			0.98 * a,
		}
		im.DrawList_AddRectFilled(dl, card_min, card_max, im.GetColorU32ImVec4(card_bg), rounding)

		// 3. Exclusive #D4AF37 gold focal border + crisp accent focus bar
		gold_alpha := (0.45 + 0.50 * e) * a
		im.DrawList_AddRect(dl, card_min, card_max, im.GetColorU32ImVec4(thm.with_alpha(gold, gold_alpha)), rounding, 1.35)

		pill_w := f32(3.0) * max(e, 0.35)
		pill_inset := min(f32(3.0), card_h * 0.25)
		pill_min := [2]f32{min(card_min.x + 1.5, card_max.x), card_min.y + pill_inset}
		pill_max := [2]f32{min(pill_min.x + pill_w, card_max.x), max(card_max.y - pill_inset, pill_min.y)}
		if pill_max.x > pill_min.x + 0.5 && pill_max.y > pill_min.y + 0.5 {
			im.DrawList_AddRectFilled(dl, pill_min, pill_max, im.GetColorU32ImVec4(thm.with_alpha(gold, a)), 1.5)
		}
	} else {
		// Non-focal drum pill: subtle surface body + crisp 1 px `#252B36` outline scaled by cylindrical alpha.
		// These outlines visually communicate each pill's curving, shrinking width & height!
		pill_fill := is_light_theme \
			? thm.with_alpha(p.bg_elevated, 0.55 * a) \
			: im.Vec4{24.0 / 255.0, 28.0 / 255.0, 36.0 / 255.0, 0.58 * a}
		outline_col := is_light_theme \
			? im.Vec4{0.35, 0.38, 0.45, 0.45 * a} \
			: thm.with_alpha(_DRUM_OUTLINE_DARK, 0.92 * a)

		im.DrawList_AddRectFilled(dl, card_min, card_max, im.GetColorU32ImVec4(pill_fill), rounding)
		im.DrawList_AddRect(dl, card_min, card_max, im.GetColorU32ImVec4(outline_col), rounding, 1.0)
	}

	// 4. Crisp integer-baked icon + badge + label + right-aligned subtitle
	font    := im.GetFont()
	base_px := r.base_font_px > 1.0 ? r.base_font_px : im.GetFontSize()
	draw_px := focus_list_quantize_font_size(base_px, text_scale)
	scale_k := draw_px / max(base_px, 1.0)

	slide_x := is_focal ? ((r.compact ? f32(3.5) : f32(5.0)) * (focal_t * (2.0 - focal_t))) : f32(0.0)
	text_y  := card_min.y + max((card_h - draw_px) * 0.5, 0.5)
	x_cur   := card_min.x + (r.compact ? f32(7.0) : f32(9.0)) + slide_x

	alpha_mul: f32 = (r.disabled ? 0.48 : 1.0) * a
	txt_col := thm.with_alpha(r.text_col, r.text_col.w * alpha_mul)
	bdg_col := thm.with_alpha(r.badge_col, r.badge_col.w * alpha_mul)
	ico_col := thm.with_alpha(r.accent_col, (is_focal ? 1.0 : 0.92) * alpha_mul)
	sub_col := thm.with_alpha(p.text_muted, (is_focal ? 0.92 : 0.82) * alpha_mul)

	badge_s := string(cstring(raw_data(r.badge_buf[:])))
	icon_s  := string(cstring(raw_data(r.icon_buf[:])))
	label_s := string(cstring(raw_data(r.label_buf[:])))
	sub_s   := string(cstring(raw_data(r.sub_buf[:])))

	right_limit := card_max.x - 8.0
	if sub_s != "" {
		sub_c  := cstring(raw_data(r.sub_buf[:]))
		sub_px := focus_list_quantize_font_size(base_px, min(text_scale, 1.0))
		sub_sk := sub_px / max(base_px, 1.0)
		sub_w  := im.CalcTextSize(sub_c).x * sub_sk
		sub_x  := max(card_max.x - sub_w - 8.0, card_min.x + (card_max.x - card_min.x) * 0.56)
		sub_y  := card_min.y + max((card_h - sub_px) * 0.5, 0.5)
		im.DrawList_PushClipRect(dl, {sub_x, card_min.y}, {right_limit, card_max.y}, true)
		im.DrawList_AddTextImFontPtr(dl, font, sub_px, {sub_x, sub_y}, im.GetColorU32ImVec4(sub_col), sub_c)
		im.DrawList_PopClipRect(dl)
		right_limit = max(sub_x - 8.0, x_cur + 24.0)
	}

	im.DrawList_PushClipRect(dl, {card_min.x + 3.0, card_min.y}, {right_limit, card_max.y}, true)
	if badge_s != "" {
		bc   := fmt.ctprintf("[%s]", badge_s)
		b_px := focus_list_quantize_font_size(base_px, min(text_scale, 1.0))
		b_sk := b_px / max(base_px, 1.0)
		b_y  := card_min.y + max((card_h - b_px) * 0.5, 0.5)
		im.DrawList_AddTextImFontPtr(dl, font, b_px, {x_cur, b_y}, im.GetColorU32ImVec4(bdg_col), bc)
		x_cur += im.CalcTextSize(bc).x * b_sk + 6.0
	}
	if icon_s != "" {
		ic_c := cstring(raw_data(r.icon_buf[:]))
		im.DrawList_AddTextImFontPtr(dl, font, draw_px, {x_cur, text_y}, im.GetColorU32ImVec4(ico_col), ic_c)
		x_cur += im.CalcTextSize(ic_c).x * scale_k + 6.0
	}
	if label_s != "" {
		lc := cstring(raw_data(r.label_buf[:]))
		im.DrawList_AddTextImFontPtr(dl, font, draw_px, {x_cur, text_y}, im.GetColorU32ImVec4(txt_col), lc)
	}
	im.DrawList_PopClipRect(dl)
}

@(private = "file")
_draw_focus_drum_pass :: proc(fr: ^_Focus_List_Frame) {
	dl := im.GetWindowDrawList()
	if dl == nil || fr.row_count <= 0 do return
	start := fr.row_start
	end   := min(fr.row_start + fr.row_count, _FOCUS_ROW_POOL_CAP)
	if end <= start do return

	io        := im.GetIO()
	dt        := io.DeltaTime
	cur_frame := im.GetFrameCount()
	mouse_pos := io.MousePos

	// Resolve smooth mechanical-drum `focus_y` for this scroll panel:
	// tracks smoothed mouse Y when hovering inside the list, or smoothly spins to the
	// keyboard-selected row's center when stepping with Up/Down!
	drum := _focus_get_or_create_drum(fr.drum_key, cur_frame)
	mouse_in_panel := fr.win_hovered &&
		mouse_pos.x >= fr.panel_min.x && mouse_pos.x <= fr.panel_max.x &&
		mouse_pos.y >= fr.panel_min.y && mouse_pos.y <= fr.panel_max.y

	if fr.sel_scroll_into && fr.has_sel {
		drum.keyboard_locked = true
	} else if mouse_in_panel && (!drum.initialized || abs(mouse_pos.y - drum.last_mouse_y) > 1.5) {
		drum.keyboard_locked = false
	}
	if mouse_in_panel {
		drum.last_mouse_y = mouse_pos.y
	}

	target_y: f32
	if drum.keyboard_locked && fr.has_sel {
		target_y = fr.sel_center_y
	} else if mouse_in_panel {
		target_y = mouse_pos.y
	} else if fr.has_sel {
		target_y = fr.sel_center_y
	} else if fr.has_hov {
		target_y = fr.hov_center_y
	} else {
		target_y = (fr.panel_min.y + fr.panel_max.y) * 0.5
	}

	dcfg := FOCUS_DRUM_DEFAULT_CFG
	if !drum.initialized || (cur_frame - drum.last_frame) > 3 {
		// First frame / popup reopened -> initialize cleanly at target so no cross-screen jump occurs!
		drum.focus_y     = target_y
		drum.initialized = true
	} else {
		next_y, y_active := focus_list_step_focus_y(drum.focus_y, target_y, dt, dcfg.focus_speed, dcfg.focus_eps_px, animated_search_focus)
		drum.focus_y = next_y
		if y_active {
			_focus_last_active_frame = cur_frame
		}
	}
	drum.last_frame = cur_frame

	// Identify the single top-most focal row (hovered/selected or highest focus_t) to paint LAST on top.
	focal_idx := -1
	best_score: f32 = -1.0
	for i := start; i < end; i += 1 {
		r := &_focus_row_pool[i]
		if !r.hovered && !r.selected && r.t <= 0.02 do continue
		sc := r.t + (r.hovered ? f32(2.0) : (r.selected ? f32(1.0) : f32(0.0)))
		if sc > best_score {
			best_score = sc
			focal_idx  = i
		}
	}

	// Clamp vertical drum packing inside this `focus_list_begin/end` block so multi-folder
	// lists (`TreeNodeEx` headers in Package Tree / Blueprint Palette) never bleed over headers!
	pack_focus_y := fr.has_block_y ? clamp(drum.focus_y, fr.block_min_y, fr.block_max_y) : drum.focus_y

	im.DrawList_PushClipRect(dl, fr.panel_min, fr.panel_max, false)
	defer im.DrawList_PopClipRect(dl)

	// Pass 1: Paint all non-focal visible rows with cylindrical width/height/packed-Y/alpha & `#252B36` pill border.
	for i := start; i < end; i += 1 {
		if i == focal_idx do continue
		r := &_focus_row_pool[i]
		row_h := max(r.base_max.y - r.base_min.y, 8.0)
		row_cy := (r.base_min.y + r.base_max.y) * 0.5
		row_panel_min := [2]f32{r.base_min.x, fr.panel_min.y}
		row_panel_max := [2]f32{r.base_max.x, fr.panel_max.y}

		vis := focus_list_calc_drum_row(row_panel_min, row_panel_max, row_cy, pack_focus_y, row_h, dcfg, pack_y = true)
		// If this row is cooling down from focus (`r.t > 0.02`), blend smoothly toward full card width!
		if r.t > 0.02 {
			vis.rect_min.x = math.lerp(vis.rect_min.x, r.base_min.x, r.t)
			vis.rect_max.x = math.lerp(vis.rect_max.x, r.base_max.x, r.t)
			vis.alpha      = math.lerp(vis.alpha, f32(1.0), r.t)
			vis.text_scale = math.lerp(vis.text_scale, f32(1.0), r.t)
		}
		// Keep packed pill strictly inside block vertical bounds (protects sibling TreeNode headers)
		if fr.has_block_y {
			h_cur := vis.rect_max.y - vis.rect_min.y
			if vis.rect_min.y < fr.block_min_y {
				vis.rect_min.y = fr.block_min_y
				vis.rect_max.y = fr.block_min_y + h_cur
			} else if vis.rect_max.y > fr.block_max_y {
				vis.rect_max.y = fr.block_max_y
				vis.rect_min.y = fr.block_max_y - h_cur
			}
		}
		_draw_drum_pill_row(dl, r, vis.rect_min, vis.rect_max, vis.alpha, vis.text_scale, false, r.t)
	}

	// Pass 2: Paint the focal row LAST on top with gold `#D4AF37` border, soft elevation shadow & crisp enlarged text!
	if focal_idx >= start && focal_idx < end {
		r := &_focus_row_pool[focal_idx]
		row_h  := max(r.base_max.y - r.base_min.y, 8.0)
		row_cy := (r.base_min.y + r.base_max.y) * 0.5
		row_panel_min := [2]f32{r.base_min.x, fr.panel_min.y}
		row_panel_max := [2]f32{r.base_max.x, fr.panel_max.y}

		vis := focus_list_calc_drum_row(row_panel_min, row_panel_max, row_cy, pack_focus_y, row_h, dcfg, pack_y = true)
		// Blend smoothly from drum pill into full-width elevated focal gold card as `r.t -> 1`
		lcfg := FOCUS_ROW_DEFAULT_CFG
		if r.compact {
			lcfg.max_scale   = 1.11
			lcfg.slide_px    = 4.0
			lcfg.expand_y_px = 2.0
		}
		lens := focus_list_compute_lens_geometry(
			{r.base_min.x + dcfg.pad_x, vis.rect_min.y},
			{r.base_max.x - dcfg.pad_x, vis.rect_max.y},
			r.t,
			lcfg,
		)
		cmin := [2]f32{
			math.lerp(vis.rect_min.x, lens.card_min.x, r.t),
			math.lerp(vis.rect_min.y, lens.card_min.y, r.t),
		}
		cmax := [2]f32{
			math.lerp(vis.rect_max.x, lens.card_max.x, r.t),
			math.lerp(vis.rect_max.y, lens.card_max.y, r.t),
		}
		focal_alpha := math.lerp(vis.alpha, f32(1.0), max(r.t, 0.75))
		focal_ts    := math.lerp(vis.text_scale, lens.text_scale, r.t)
		_draw_drum_pill_row(dl, r, cmin, cmax, focal_alpha, focal_ts, true, max(r.t, 0.15))
	}
}

// Draws one animated search-list row with steady hit-test cadence, cylindrical drum-roll
// projection inside `focus_list_begin/end`, and zero-hardcoding delayed hover tooltip.
focus_list_row :: proc(opts: Focus_List_Row_Opts) -> (res: Focus_List_Row_Result) {
	p := thm.palette()
	base_px := im.GetFontSize()
	row_h := opts.row_height > 0 ? opts.row_height : (base_px + (opts.compact ? f32(5.0) : f32(8.0)))
	avail_w := im.GetContentRegionAvail().x
	row_w := opts.row_width > 0 ? opts.row_width : max(avail_w, 40.0)

	row_min := im.GetCursorScreenPos()
	row_max := [2]f32{row_min.x + row_w, row_min.y + row_h}

	id_c := (opts.id != nil && len(opts.id) > 0) \
		? opts.id \
		: (opts.label != "" ? fmt.ctprintf("##flr_%s", opts.label) : fmt.ctprintf("##flr_%.1f_%.1f", row_min.x, row_min.y))
	if opts.disabled do im.BeginDisabled()
	clicked := im.InvisibleButton(id_c, {row_w, row_h})
	if opts.disabled do im.EndDisabled()

	hovered := im.IsItemHovered(im.HoveredFlags_AllowWhenDisabled)
	item_id := im.GetItemID()
	res.clicked = clicked && !opts.disabled
	res.hovered = hovered

	if opts.selected && opts.scroll_into {
		im.SetScrollHereY(0.45)
	}

	// Stationary idle-delayed tooltip positioned cleanly to the side of the list panel
	// so it never overlaps adjacent rows!
	if hovered && opts.tooltip_doc != "" {
		eff_delay := opts.tooltip_delay > 0 ? opts.tooltip_delay : -1.0
		if _focus_overlay_depth > 0 && _focus_overlay_depth <= _FOCUS_OVERLAY_STACK_MAX {
			fr_tip := &_focus_list_stack[_focus_overlay_depth - 1]
			vp := im.GetWindowViewport()
			tip_x := fr_tip.panel_max.x + 16.0
			tip_y := clamp(row_min.y, fr_tip.panel_min.y, max(fr_tip.panel_max.y - 40.0, fr_tip.panel_min.y))
			if vp != nil && tip_x + 280.0 > vp.WorkPos.x + vp.WorkSize.x {
				tip_x = max(fr_tip.panel_min.x - 296.0, vp.WorkPos.x + 6.0)
			}
			im.SetNextWindowPos({tip_x, tip_y}, .Always)
		}
		tooltip_delayed(fmt.ctprintf("%s", opts.tooltip_doc), eff_delay, im.HoveredFlags_AllowWhenDisabled)
	}

	accent_col := opts.accent_color.w > 0.001 ? opts.accent_color : p.accent
	text_col   := opts.text_color.w   > 0.001 ? opts.text_color   : p.text_primary
	badge_col  := opts.badge_color.w  > 0.001 ? opts.badge_color  : accent_col

	// Compute smooth pop-forward animation factor `t` (`0..1`)
	target_t: f32 = (hovered || opts.selected) ? 1.0 : 0.0
	cfg := FOCUS_ROW_DEFAULT_CFG
	if opts.compact {
		cfg.max_scale   = 1.11
		cfg.slide_px    = 4.0
		cfg.expand_y_px = 2.0
	}
	dt := im.GetIO().DeltaTime
	cur_frame := im.GetFrameCount()
	t := _focus_step_slot(u64(item_id), target_t, dt, cur_frame, cfg)
	res.focus_t = t

	// When animated cylindrical drum-roll is enabled and inside `focus_list_begin/end`,
	// buffer visible rows (0 heap allocs!) so `focus_list_end()` projects every pill around
	// the smoothed drum `focus_y` and paints the gold focal row LAST on top!
	if animated_search_focus && _focus_overlay_depth > 0 && _focus_overlay_depth <= _FOCUS_OVERLAY_STACK_MAX {
		fr := &_focus_list_stack[_focus_overlay_depth - 1]
		if !fr.has_block_y {
			fr.block_min_y = row_min.y
			fr.block_max_y = row_max.y
			fr.has_block_y = true
		} else {
			fr.block_min_y = min(fr.block_min_y, row_min.y)
			fr.block_max_y = max(fr.block_max_y, row_max.y)
		}

		row_cy := (row_min.y + row_max.y) * 0.5
		if opts.selected {
			fr.sel_center_y    = row_cy
			fr.has_sel         = true
			fr.sel_scroll_into = fr.sel_scroll_into || opts.scroll_into
		}
		if hovered {
			fr.hov_center_y = row_cy
			fr.has_hov      = true
		}

		// Cull rows far outside the visible scroll viewport (keeps 10,000-row lists O(visible)!)
		// Keep a generous 2.5-row margin so rows pulling inward onto the drum edges stay visible!
		vis_pad := row_h * 2.5 + 16.0
		in_view := row_max.y >= fr.panel_min.y - vis_pad && row_min.y <= fr.panel_max.y + vis_pad
		if !in_view && !hovered && !opts.selected && t <= 0.02 {
			return res
		}

		if _focus_row_pool_len < _FOCUS_ROW_POOL_CAP {
			slot := &_focus_row_pool[_focus_row_pool_len]
			_focus_row_pool_len += 1
			fr.row_count += 1
			slot^ = _Focus_Buffered_Row{
				t            = t,
				hovered      = hovered,
				selected     = opts.selected,
				scroll_into  = opts.scroll_into,
				base_min     = row_min,
				base_max     = row_max,
				clip_min     = fr.panel_min,
				clip_max     = fr.panel_max,
				text_col     = text_col,
				accent_col   = accent_col,
				badge_col    = badge_col,
				disabled     = opts.disabled,
				compact      = opts.compact,
				base_font_px = base_px,
			}
			if opts.icon != nil do _copy_zbuf(slot.icon_buf[:], string(opts.icon))
			_copy_zbuf(slot.badge_buf[:], opts.badge_text)
			_copy_zbuf(slot.label_buf[:], opts.label)
			_copy_zbuf(slot.sub_buf[:], opts.subtitle)
			return res
		}
	}

	// Reduced-motion static highlight OR standalone fallback outside `focus_list_begin/end` (0 allocs!).
	dl := im.GetWindowDrawList()
	if dl == nil do return res
	if hovered || opts.selected {
		im.DrawList_AddRectFilled(dl, row_min, row_max, im.GetColorU32ImVec4(thm.with_alpha(accent_col, opts.selected ? 0.24 : 0.16)), 4.0)
		im.DrawList_AddRectFilled(dl, {row_min.x, row_min.y + 3.0}, {row_min.x + 2.5, row_max.y - 3.0}, im.GetColorU32ImVec4(accent_col), 1.5)
	}

	alpha_mul: f32 = opts.disabled ? 0.48 : 1.0
	tc := thm.with_alpha(text_col, text_col.w * alpha_mul)
	bc := thm.with_alpha(badge_col, badge_col.w * alpha_mul)
	sc := thm.with_alpha(p.text_muted, 0.85 * alpha_mul)

	text_y := row_min.y + max((row_h - base_px) * 0.5, 1.0)
	x_cur  := row_min.x + (opts.compact ? f32(6.0) : f32(8.0))
	right_lim := row_max.x - 6.0

	if opts.subtitle != "" {
		sub_c := fmt.ctprintf("%s", opts.subtitle)
		sub_w := im.CalcTextSize(sub_c).x
		sub_x := max(row_max.x - sub_w - 6.0, row_min.x + row_w * 0.56)
		im.DrawList_PushClipRect(dl, {sub_x, row_min.y}, {right_lim, row_max.y}, true)
		im.DrawList_AddText(dl, {sub_x, text_y}, im.GetColorU32ImVec4(sc), sub_c)
		im.DrawList_PopClipRect(dl)
		right_lim = max(sub_x - 8.0, x_cur + 24.0)
	}

	im.DrawList_PushClipRect(dl, {row_min.x + 2.0, row_min.y}, {right_lim, row_max.y}, true)
	if opts.badge_text != "" {
		b_c := fmt.ctprintf("[%s]", opts.badge_text)
		im.DrawList_AddText(dl, {x_cur, text_y}, im.GetColorU32ImVec4(bc), b_c)
		x_cur += im.CalcTextSize(b_c).x + 6.0
	}
	if opts.icon != nil && len(string(opts.icon)) > 0 {
		im.DrawList_AddText(dl, {x_cur, text_y}, im.GetColorU32ImVec4(thm.with_alpha(accent_col, 0.90 * alpha_mul)), opts.icon)
		x_cur += im.CalcTextSize(opts.icon).x + 6.0
	}
	if opts.label != "" {
		im.DrawList_AddText(dl, {x_cur, text_y}, im.GetColorU32ImVec4(tc), fmt.ctprintf("%s", opts.label))
	}
	im.DrawList_PopClipRect(dl)
	return res
}
