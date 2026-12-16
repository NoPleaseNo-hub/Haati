package haati_ui

// Slider: interactive continuous or integer value slider supporting mouse/touch
// drag, keyboard/gamepad stepping when focused, and automatic fill + handle layout.

import "core:math"
import "haati:engine"
import input "haati:engine/input"

Slider_Direction :: enum u8 {
	Left_To_Right = 0,
	Right_To_Left = 1,
	Bottom_To_Top = 2,
	Top_To_Bottom = 3,
}

@(component={menu="UI/Slider"})
@(typ_guid={guid = "c71a8e54-6b29-4f83-a105-74d9e2c3b503"})
Slider :: struct {
	using base:    engine.CompData,
	interactable:  bool,
	direction:     Slider_Direction,
	min_value:     f32,
	max_value:     f32,
	value:         f32,
	whole_numbers: bool,
	step_size:     f32 `decor:range(0.001, 1.0) decor:tooltip(desc="Normalized increment per keyboard/gamepad nav press (ignored when whole_numbers is true, which steps by 1).")`,
	transition:    Selectable_Transition,
	target_graphic: engine.Ref_Local `ref:"Transform"`,
	fill_rect:      engine.Ref_Local `ref:"Transform"`,
	handle_rect:    engine.Ref_Local `ref:"Transform"`,
	colors:         Color_Block,
	// Runtime state, never saved.
	state:    Selectable_State `json:"-" inspect:"-"`,
	changed:  bool             `json:"-" inspect:"-"`,
	dragging: bool             `json:"-" inspect:"-"`,
}

reset_Slider :: proc(s: ^Slider) {
	s.interactable = true
	s.direction = .Left_To_Right
	s.min_value = 0.0
	s.max_value = 1.0
	s.value = 0.0
	s.whole_numbers = false
	s.step_size = 0.05
	s.transition = .Color_Tint
	s.colors = Color_Block{
		normal           = {1, 1, 1, 1},
		highlighted      = {0.96, 0.96, 0.96, 1},
		pressed          = {0.78, 0.78, 0.78, 1},
		selected         = {0.96, 0.96, 0.96, 1},
		disabled         = {0.78, 0.78, 0.78, 0.5},
		color_multiplier = 1,
		fade_duration    = 0.1,
	}
}

slider_is_horizontal :: proc(dir: Slider_Direction) -> bool {
	return dir == .Left_To_Right || dir == .Right_To_Left
}

slider_normalized_value :: proc(s: ^Slider) -> f32 {
	if s == nil do return 0
	span := s.max_value - s.min_value
	if abs(span) <= 1e-6 do return 0
	return clamp((s.value - s.min_value) / span, 0.0, 1.0)
}

slider_changed :: proc(s: ^Slider) -> bool {
	return s != nil && s.changed
}

slider_set_value :: proc(s: ^Slider, raw_val: f32) -> bool {
	if s == nil do return false
	lo := min(s.min_value, s.max_value)
	hi := max(s.min_value, s.max_value)
	v := clamp(raw_val, lo, hi)
	if s.whole_numbers {
		v = clamp(math.round(v), lo, hi)
	}
	diff := abs(v - s.value) > 1e-5
	s.value = v
	if diff do s.changed = true
	slider_sync_visuals(s)
	return diff
}

slider_set_normalized :: proc(s: ^Slider, t: f32) -> bool {
	if s == nil do return false
	c := clamp(t, 0.0, 1.0)
	return slider_set_value(s, s.min_value + (s.max_value - s.min_value) * c)
}

// Updates optional `fill_rect` (RectTransform anchors / Filled Image) and `handle_rect` anchor.
slider_sync_visuals :: proc(s: ^Slider) {
	if s == nil do return
	t := slider_normalized_value(s)

	if fill_tH := engine.Transform_Handle(s.fill_rect.handle); fill_tH != {} {
		if _, img := engine.transform_get_comp(fill_tH, Image); img != nil && img.image_type == .Filled {
			img.fill_amount = t
		} else if _, rt := engine.transform_get_comp(fill_tH, engine.RectTransform); rt != nil {
			switch s.direction {
			case .Left_To_Right:
				rt.anchor_min.x = 0.0
				rt.anchor_max.x = t
			case .Right_To_Left:
				rt.anchor_min.x = 1.0 - t
				rt.anchor_max.x = 1.0
			case .Bottom_To_Top:
				rt.anchor_min.y = 0.0
				rt.anchor_max.y = t
			case .Top_To_Bottom:
				rt.anchor_min.y = 1.0 - t
				rt.anchor_max.y = 1.0
			}
		}
	}

	if handle_tH := engine.Transform_Handle(s.handle_rect.handle); handle_tH != {} {
		if _, rt := engine.transform_get_comp(handle_tH, engine.RectTransform); rt != nil {
			switch s.direction {
			case .Left_To_Right:
				rt.anchor_min.x = t
				rt.anchor_max.x = t
			case .Right_To_Left:
				rt.anchor_min.x = 1.0 - t
				rt.anchor_max.x = 1.0 - t
			case .Bottom_To_Top:
				rt.anchor_min.y = t
				rt.anchor_max.y = t
			case .Top_To_Bottom:
				rt.anchor_min.y = 1.0 - t
				rt.anchor_max.y = 1.0 - t
			}
		}
	}
}

// Applies one keyboard/gamepad nav step (`delta` = -1 or +1) along the slider's axis.
slider_step :: proc(s: ^Slider, delta: i32) -> bool {
	if s == nil || delta == 0 do return false
	if s.whole_numbers {
		return slider_set_value(s, s.value + f32(delta))
	}
	step := s.step_size > 1e-4 ? s.step_size : 0.05
	return slider_set_normalized(s, slider_normalized_value(s) + f32(delta) * step)
}

@(private = "package")
_slider_matches_node :: proc(s: ^Slider, node: engine.Transform_Handle) -> bool {
	if s == nil || node == {} do return false
	if node == s.owner do return true
	if engine.Transform_Handle(s.handle_rect.handle) == node do return true
	if engine.Transform_Handle(s.fill_rect.handle) == node do return true
	return false
}

@(private = "package")
_sliders_tick :: proc(w: ^engine.World, pointer: engine.UI_Pointer, dt: f32) {
	vp := input.viewport_size()
	mouse_down := input.mouse_down(.Left)

	it := engine.pool_iterator(sliders(w))
	for s, _ in engine.pool_next(&it) {
		s.changed = false
		if !s.enabled || !engine.transform_active_in_hierarchy(s.owner) {
			s.dragging = false
			continue
		}
		eff_interactable := s.interactable && canvas_group_is_interactable(s.owner)
		node := s.owner
		if !eff_interactable {
			s.dragging = false
			s.state = .Disabled
		} else {
			if _slider_matches_node(s, pointer.pressed) && mouse_down {
				s.dragging = true
				engine.ui_set_selected(node)
			} else if !mouse_down {
				s.dragging = false
			}

			if s.dragging {
				if uv, ok := engine.canvas_screen_to_node_normalized(node, pointer.position, vp); ok {
					t: f32
					switch s.direction {
					case .Left_To_Right: t = uv.x
					case .Right_To_Left: t = 1.0 - uv.x
					case .Bottom_To_Top: t = uv.y
					case .Top_To_Bottom: t = 1.0 - uv.y
					}
					slider_set_normalized(s, t)
				}
			} else {
				slider_sync_visuals(s)
			}

			switch {
			case s.dragging || _slider_matches_node(s, pointer.pressed): s.state = .Pressed
			case _slider_matches_node(s, pointer.hovered):               s.state = .Highlighted
			case pointer.selected == node:                               s.state = .Selected
			case:                                                        s.state = .Normal
			}
		}
		if s.transition == .Color_Tint {
			target := engine.Transform_Handle(s.target_graphic.handle)
			if target == {} do target = node
			_apply_color_block_tint(target, s.colors, s.state, dt)
		}
	}
}
