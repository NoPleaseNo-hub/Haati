package haati_ui

// Toggle: interactive boolean checkbox/switch widget with automatic checkmark
// visibility sync, pointer click, and keyboard/gamepad Submit activation.

import "haati:engine"

@(component={menu="UI/Toggle"})
@(typ_guid={guid = "e25b7d93-1c48-4e62-b839-56a1f0d8e604"})
Toggle :: struct {
	using base:     engine.CompData,
	interactable:   bool,
	is_on:          bool,
	transition:     Selectable_Transition,
	target_graphic: engine.Ref_Local `ref:"Transform"`,
	checkmark:      engine.Ref_Local `ref:"Transform"`,
	colors:         Color_Block,
	// Runtime state, never saved.
	state:   Selectable_State `json:"-" inspect:"-"`,
	changed: bool             `json:"-" inspect:"-"`,
}

reset_Toggle :: proc(tg: ^Toggle) {
	tg.interactable = true
	tg.is_on = false
	tg.transition = .Color_Tint
	tg.colors = Color_Block{
		normal           = {1, 1, 1, 1},
		highlighted      = {0.96, 0.96, 0.96, 1},
		pressed          = {0.78, 0.78, 0.78, 1},
		selected         = {0.96, 0.96, 0.96, 1},
		disabled         = {0.78, 0.78, 0.78, 0.5},
		color_multiplier = 1,
		fade_duration    = 0.1,
	}
}

toggle_changed :: proc(tg: ^Toggle) -> bool {
	return tg != nil && tg.changed
}

toggle_set_is_on :: proc(tg: ^Toggle, on: bool) -> bool {
	if tg == nil do return false
	diff := tg.is_on != on
	tg.is_on = on
	if diff do tg.changed = true
	toggle_sync_visuals(tg)
	return diff
}

toggle_sync_visuals :: proc(tg: ^Toggle) {
	if tg == nil do return
	if chk_tH := engine.Transform_Handle(tg.checkmark.handle); chk_tH != {} {
		if _, cr := engine.transform_get_comp(chk_tH, engine.CanvasRenderer); cr != nil {
			cr.enabled = tg.is_on
		}
	}
}

@(private = "package")
_toggles_tick :: proc(w: ^engine.World, pointer: engine.UI_Pointer, submit: bool, dt: f32) {
	it := engine.pool_iterator(toggles(w))
	for tg, _ in engine.pool_next(&it) {
		tg.changed = false
		if !tg.enabled || !engine.transform_active_in_hierarchy(tg.owner) do continue
		eff_interactable := tg.interactable && canvas_group_is_interactable(tg.owner)
		node := tg.owner
		if !eff_interactable {
			tg.state = .Disabled
		} else {
			activated := (pointer.clicked == node) || (submit && pointer.selected == node)
			if activated {
				toggle_set_is_on(tg, !tg.is_on)
			} else {
				toggle_sync_visuals(tg)
			}
			switch {
			case pointer.pressed == node:  tg.state = .Pressed
			case pointer.hovered == node:  tg.state = .Highlighted
			case pointer.selected == node: tg.state = .Selected
			case:                          tg.state = .Normal
			}
		}
		if tg.transition == .Color_Tint {
			target := engine.Transform_Handle(tg.target_graphic.handle)
			if target == {} do target = node
			_apply_color_block_tint(target, tg.colors, tg.state, dt)
		}
	}
}
