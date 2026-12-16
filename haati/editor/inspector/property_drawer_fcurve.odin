package inspector

// Property drawer for engine.F_Curve — reusable Bezier/Hermite/Ease animation curve
// using the shared L3 `curve_editor` widget in an interactive popup.

import "core:fmt"
import im "haati:external/odin-imgui"
import "../../engine"
import ce "../curve_editor"
import thm "../theme"
import widgets "../widgets"

@(private = "file")
_fcurve_popup_state: ce.Curve_Editor_State
@(private = "file")
_fcurve_popup_inited: bool

@(phase={key=engine.Phase.Shutdown, order=25, mode=Editor})
_fcurve_drawer_shutdown :: proc() {
	if _fcurve_popup_inited {
		ce.curve_editor_state_destroy(&_fcurve_popup_state)
		_fcurve_popup_inited = false
	}
}

@(property_drawer={type = engine.F_Curve, priority = 0})
draw_fcurve_property :: proc(ptr: rawptr, tid: typeid, label: cstring) {
	fc := cast(^engine.F_Curve)ptr
	field_row(label)

	w := max(im.GetContentRegionAvail().x, 1.0)
	h := max(im.GetFrameHeight(), 1.0)
	p0 := im.GetCursorScreenPos()
	p1 := im.Vec2{p0.x + w, p0.y + h}
	popup_id := fmt.ctprintf("fcurve_edit##%s", label)
	if im.InvisibleButton(fmt.ctprintf("##fcurve_%s", label), im.Vec2{w, h}) {
		ce.curve_editor_state_init(&_fcurve_popup_state)
		_fcurve_popup_inited = true
		views := [1]ce.Curve_Track_View{{
			curve   = fc,
			label   = string(label),
			color   = {0.36, 0.82, 0.96, 1.0},
			visible = true,
		}}
		ce.curve_editor_frame_all(&_fcurve_popup_state, views[:])
		im.OpenPopup(popup_id)
	}

	accent := thm.palette().accent
	ce.curve_plot_mini(fc, p0, p1, accent)

	dl := im.GetWindowDrawList()
	badge := fmt.ctprintf("%d keys", len(fc.keys))
	bsz := im.CalcTextSize(badge, nil, false, -1)
	if w > bsz.x + 12.0 {
		im.DrawList_AddText(dl, {p1.x - bsz.x - 6.0, p0.y + (h - bsz.y) * 0.5}, im.GetColorU32(.TextDisabled), badge)
	}

	im.SetNextWindowSize({580, 340}, .FirstUseEver)
	if im.BeginPopup(popup_id) {
		field_edit_row_hold()
		if !_fcurve_popup_inited {
			ce.curve_editor_state_init(&_fcurve_popup_state)
			_fcurve_popup_inited = true
		}
		views := [1]ce.Curve_Track_View{{
			curve   = fc,
			label   = string(label),
			color   = {0.36, 0.82, 0.96, 1.0},
			visible = true,
		}}
		if im.SmallButton("Clear Curve") {
			clear(&fc.keys)
			ce.curve_editor_frame_all(&_fcurve_popup_state, views[:])
			mark_inspector_changed()
		}
		im.SameLine()
		widgets.text_disabled("Double-click or press I to insert, Delete/X removes, drag handles")

		cfg := ce.DEFAULT_CURVE_EDITOR_CONFIG
		cfg.show_ruler = false
		cfg.show_playhead = false
		cfg.height = max(im.GetContentRegionAvail().y, f32(220.0))
		res := ce.curve_editor_draw("inspector_fcurve_canvas", &_fcurve_popup_state, views[:], cfg)
		if res.changed {
			mark_inspector_changed()
		}
		im.EndPopup()
	}
}
