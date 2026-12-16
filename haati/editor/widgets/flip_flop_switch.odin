package widgets

// Reusable Animated Flip-Flop Toggle Switch (`flip_flop_switch.odin`).
//
// Tactile capsule switch with exponential thumb-slide damping (reusing `focus_list_step_factor`),
// subtle accent glow when ON, 1px specular thumb rim, clickable optional label, and 0-spin
// idle settling via `_focus_last_active_frame`.

import "core:math"
import im "haati:external/odin-imgui"
import thm "haati:editor/theme"

@(private = "file")
_Flip_Flop_Slot :: struct {
	key:        u64,
	t:          f32,
	last_frame: i32,
}

@(private = "file")
_FLIP_FLOP_CAP :: 32

@(private = "file")
_flip_flop_slots: [_FLIP_FLOP_CAP]_Flip_Flop_Slot

// Pure animation stepper for a 0..1 toggle switch (unit-testable, 0-spin settle).
flip_flop_step_anim :: proc(cur_t, target_t, dt: f32) -> (next_t: f32, active: bool) {
	if !animated_search_focus || dt <= 0.0 {
		return clamp(target_t, 0.0, 1.0), false
	}
	return focus_list_step_factor(cur_t, clamp(target_t, 0.0, 1.0), dt, 18.0, 0.002)
}

@(private = "file")
_flip_flop_slot_get :: proc(key: u64, init_t: f32, frame: i32) -> ^_Flip_Flop_Slot {
	oldest := 0
	for i in 0 ..< _FLIP_FLOP_CAP {
		if _flip_flop_slots[i].key == key {
			_flip_flop_slots[i].last_frame = frame
			return &_flip_flop_slots[i]
		}
		if _flip_flop_slots[i].key == 0 || _flip_flop_slots[i].last_frame < _flip_flop_slots[oldest].last_frame {
			oldest = i
		}
	}
	_flip_flop_slots[oldest] = _Flip_Flop_Slot{key = key, t = init_t, last_frame = frame}
	return &_flip_flop_slots[oldest]
}

// Draws a tactile animated Flip-Flop capsule toggle switch.
// Returns `true` on the frame `value^` was toggled.
flip_flop_switch :: proc(
	id:           cstring,
	value:        ^bool,
	label:        cstring = nil,
	tooltip_text: cstring = nil,
) -> (toggled: bool) {
	if value == nil do return false

	p     := thm.palette()
	dl    := im.GetWindowDrawList()
	io    := im.GetIO()
	frame := im.GetFrameCount()
	dt    := clamp(io.DeltaTime, 0.0, 0.05)

	im.PushID(id)
	defer im.PopID()

	fh      := im.GetFrameHeight()
	track_h := max(fh * 0.78, 16.0)
	track_w := max(track_h * 1.92, 32.0)
	pad_y   := max((fh - track_h) * 0.5, 0.0)

	label_w := f32(0.0)
	label_gap := f32(0.0)
	if label != nil && len(label) > 0 {
		label_w   = im.CalcTextSize(label).x
		label_gap = 6.0
	}

	origin := im.GetCursorScreenPos()
	im.InvisibleButton("##ff_btn", {track_w + label_gap + label_w, fh})
	hov := im.IsItemHovered()
	if im.IsItemClicked(.Left) {
		value^  = !value^
		toggled = true
	}
	if hov {
		im.SetMouseCursor(.Hand)
		if tooltip_text != nil && len(tooltip_text) > 0 {
			tooltip(tooltip_text)
		}
	}

	key := u64(im.GetItemID())
	target_t := value^ ? f32(1.0) : f32(0.0)
	slot := _flip_flop_slot_get(key, target_t, frame)
	next_t, anim_active := flip_flop_step_anim(slot.t, target_t, dt)
	slot.t = next_t
	if anim_active {
		_focus_last_active_frame = frame
	}

	t := clamp(slot.t, 0.0, 1.0)
	rmin := im.Vec2{origin.x, origin.y + pad_y}
	rmax := im.Vec2{origin.x + track_w, origin.y + pad_y + track_h}
	rad  := track_h * 0.5

	// Track background: recessed dark slate (OFF) -> warm accent (ON)
	off_bg := thm.with_alpha(p.bg_elevated, 0.95)
	on_bg  := thm.with_alpha(p.accent, 0.88)
	bg_col := im.Vec4{
		math.lerp(off_bg.x, on_bg.x, t),
		math.lerp(off_bg.y, on_bg.y, t),
		math.lerp(off_bg.z, on_bg.z, t),
		math.lerp(off_bg.w, on_bg.w, t),
	}

	// Subtle outer accent halo when ON or hovered
	if t > 0.05 || hov {
		halo_a := max(t * 0.24, hov ? f32(0.14) : f32(0.0))
		im.DrawList_AddRectFilled(dl, {rmin.x - 1.5, rmin.y - 1.5}, {rmax.x + 1.5, rmax.y + 1.5}, im.GetColorU32ImVec4(thm.with_alpha(p.accent, halo_a)), rad + 1.5)
	}
	im.DrawList_AddRectFilled(dl, rmin, rmax, im.GetColorU32ImVec4(bg_col), rad)

	// Crisp border rim
	bdr_col := hov ? thm.with_alpha(p.accent, 0.85) : (t > 0.5 ? thm.with_alpha(p.accent, 0.95) : p.border_subtle)
	im.DrawList_AddRect(dl, rmin, rmax, im.GetColorU32ImVec4(bdr_col), rad, 1.0)

	// Thumb knob with soft drop-shadow + specular center highlight
	inset   := max(track_h * 0.14, 2.0)
	knob_r  := rad - inset
	left_x  := rmin.x + rad
	right_x := rmax.x - rad
	kx      := math.lerp(left_x, right_x, t)
	ky      := rmin.y + rad
	im.DrawList_AddCircleFilled(dl, {kx, ky + 1.0}, knob_r, im.GetColorU32ImVec4({0, 0, 0, 0.32}), 16)
	knob_col := value^ ? im.Vec4{0.97, 0.98, 1.0, 1.0} : im.Vec4{0.78, 0.82, 0.88, 1.0}
	im.DrawList_AddCircleFilled(dl, {kx, ky}, knob_r, im.GetColorU32ImVec4(knob_col), 16)
	im.DrawList_AddCircle(dl, {kx, ky}, knob_r, im.GetColorU32ImVec4({1.0, 1.0, 1.0, 0.40}), 16, 1.0)

	if label != nil && len(label) > 0 {
		txt_col := value^ ? p.text_primary : (hov ? p.text_primary : p.text_muted)
		ty := origin.y + (fh - im.GetTextLineHeight()) * 0.5
		im.DrawList_AddText(dl, {rmax.x + label_gap, ty}, im.GetColorU32ImVec4(txt_col), label)
	}
	return toggled
}
