package haati_ui

// Button: a clickable graphic with Unity's Selectable transition. The pointer
// pass (engine.canvas_pointer_update, run by ui_tick below before any game
// update) says which node is hovered, pressed, selected and clicked; every
// Button derives its state from that and tints its target graphic's
// CanvasRenderer with the matching color, fading over fade_duration. A click
// (press and release on the node) sets `clicked` for the rest of the frame;
// game code polls button_clicked. The node needs a graphic with
// raycast_target on (Image or Text) to be hit at all.

import "base:runtime"
import "core:math"
import "core:strings"
import "haati:engine"
import input "haati:engine/input"

Selectable_Transition :: enum u8 {
	None,
	Color_Tint,
}

Selectable_State :: enum u8 {
	Normal,
	Highlighted,
	Pressed,
	Selected,
	Disabled,
}

// Unity's ColorBlock. Colors multiply the graphic's own color.
Color_Block :: struct {
	normal:           [4]f32 `decor:color()`,
	highlighted:      [4]f32 `decor:color()`,
	pressed:          [4]f32 `decor:color()`,
	selected:         [4]f32 `decor:color()`,
	disabled:         [4]f32 `decor:color()`,
	color_multiplier: f32,
	fade_duration:    f32, // seconds
}

@(component={menu="UI/Button"})
@(typ_guid={guid = "df76380d-f03d-4b86-9872-9f35af0d58e6"})
Button :: struct {
	using base:     engine.CompData,
	interactable:   bool,
	transition:     Selectable_Transition,
	target_graphic: engine.Ref_Local `ref:"Transform"`, // the node whose graphic takes the tint; empty = this node
	colors:         Color_Block,
	// Runtime state, never saved.
	state:   Selectable_State `json:"-" inspect:"-"`,
	clicked: bool             `json:"-" inspect:"-"`, // pressed and released on this node this frame
}

reset_Button :: proc(b: ^Button) {
	b.interactable = true
	b.transition = .Color_Tint
	b.colors = Color_Block{
		normal           = {1, 1, 1, 1},
		highlighted      = {0.96, 0.96, 0.96, 1},
		pressed          = {0.78, 0.78, 0.78, 1},
		selected         = {0.96, 0.96, 0.96, 1},
		disabled         = {0.78, 0.78, 0.78, 0.5},
		color_multiplier = 1,
		fade_duration    = 0.1,
	}
}

Button_Click_Proc :: #type proc(b: ^Button)

@(private = "file")
_button_click_callbacks: map[engine.Transform_Handle]Button_Click_Proc

@(private = "file")
_button_script_callbacks: map[engine.Transform_Handle]string

@(init)
_install_haati_ui_button_vs_bridge :: proc "contextless" () {
	context = runtime.default_context()
	engine.visual_script_install_ui_bridge(engine.Visual_Script_UI_Bridge{
		bind_on_click   = _vs_button_bind_on_click,
		unbind_on_click = _vs_button_unbind_on_click,
	})
}

@(private = "file")
_vs_button_bind_on_click :: proc(target: engine.Transform_Handle, target_proc: string) {
	if target == {} do return
	prev := context.allocator
	context.allocator = runtime.default_allocator()
	defer context.allocator = prev
	if old, has := _button_script_callbacks[target]; has {
		delete(old)
		delete_key(&_button_script_callbacks, target)
	}
	if target_proc != "" {
		_button_script_callbacks[target] = strings.clone(target_proc)
	}
}

@(private = "file")
_vs_button_unbind_on_click :: proc(target: engine.Transform_Handle) {
	if target == {} do return
	prev := context.allocator
	context.allocator = runtime.default_allocator()
	defer context.allocator = prev
	if old, has := _button_script_callbacks[target]; has {
		delete(old)
		delete_key(&_button_script_callbacks, target)
	}
}

button_set_on_click :: proc(b: ^Button, cb: Button_Click_Proc) {
	if b == nil || b.owner == {} do return
	prev := context.allocator
	context.allocator = runtime.default_allocator()
	defer context.allocator = prev
	if cb == nil {
		delete_key(&_button_click_callbacks, b.owner)
	} else {
		_button_click_callbacks[b.owner] = cb
	}
}

button_clear_callbacks :: proc(free_map := false) {
	prev := context.allocator
	context.allocator = runtime.default_allocator()
	defer context.allocator = prev
	clear(&_button_click_callbacks)
	for _, s in _button_script_callbacks {
		delete(s)
	}
	clear(&_button_script_callbacks)
	if free_map {
		delete(_button_click_callbacks)
		_button_click_callbacks = nil
		delete(_button_script_callbacks)
		_button_script_callbacks = nil
	}
}

@(private = "file")
_button_clear_owner_callback :: proc(b: ^Button) {
	if b == nil || b.owner == {} do return
	prev := context.allocator
	context.allocator = runtime.default_allocator()
	defer context.allocator = prev
	delete_key(&_button_click_callbacks, b.owner)
	if old, has := _button_script_callbacks[b.owner]; has {
		delete(old)
		delete_key(&_button_script_callbacks, b.owner)
	}
}

cleanup_Button :: proc(b: ^Button) {
	_button_clear_owner_callback(b)
	engine.comp_zero(b)
}

on_destroy_Button :: proc(b: ^Button) {
	_button_clear_owner_callback(b)
}

@(phase={key=ExitingPlayMode})
_button_callbacks_on_exit_play :: proc() {
	button_clear_callbacks(free_map = false)
}

@(phase={key=Shutdown})
_button_callbacks_shutdown :: proc() {
	button_clear_callbacks(free_map = true)
}

// True on the frame the button was clicked. Read after ui_tick (any
// @(update) at order 0 or later).
button_clicked :: proc(b: ^Button) -> bool {
	return b.clicked
}

UI_Nav_Candidate :: struct {
	node:   engine.Transform_Handle,
	center: [2]f32, // canvas-space center (x right, y up)
}

// Picks the best 2D spatial neighbor from `candidates` along `nav_input`
// (x: -1 left/+1 right, y: -1 up/+1 down in screen space -> flipped to canvas Y-up).
// Strongly prefers candidates aligned on the navigation axis (`along + 3*perp`),
// wrapping cleanly to the far edge when already at a boundary.
ui_spatial_nav_pick :: proc(candidates: []UI_Nav_Candidate, current: engine.Transform_Handle, nav_input: [2]i32) -> engine.Transform_Handle {
	if len(candidates) == 0 do return {}
	if nav_input == {0, 0} do return current

	cur_idx := -1
	for c, i in candidates {
		if c.node == current {
			cur_idx = i
			break
		}
	}

	// Screen y-down -> canvas y-up direction vector.
	dir := [2]f32{f32(nav_input.x), -f32(nav_input.y)}
	dlen := math.sqrt(dir.x * dir.x + dir.y * dir.y)
	if dlen <= 1e-6 do return candidates[0].node
	dir /= dlen
	perp_dir := [2]f32{-dir.y, dir.x}

	if cur_idx < 0 {
		// Nothing selected yet: pick the edge entry opposite the movement direction (e.g. top-most on Down).
		best := candidates[0].node
		best_proj := candidates[0].center.x * dir.x + candidates[0].center.y * dir.y
		for c in candidates[1:] {
			p := c.center.x * dir.x + c.center.y * dir.y
			if p < best_proj {
				best_proj = p
				best = c.node
			}
		}
		return best
	}

	cur_pos := candidates[cur_idx].center
	best_fwd: engine.Transform_Handle
	best_fwd_score := f32(1e30)
	best_wrap: engine.Transform_Handle
	best_wrap_score := f32(1e30)

	for c, i in candidates {
		if i == cur_idx do continue
		delta := c.center - cur_pos
		along := delta.x * dir.x + delta.y * dir.y
		perp  := abs(delta.x * perp_dir.x + delta.y * perp_dir.y)
		if along > 1e-3 {
			score := along + 3.0 * perp
			if score < best_fwd_score {
				best_fwd_score = score
				best_fwd = c.node
			}
		} else {
			// Wrap candidate: furthest back along `-dir`, with tight perpendicular alignment preference.
			wrap_score := along + 0.35 * perp
			if wrap_score < best_wrap_score {
				best_wrap_score = wrap_score
				best_wrap = c.node
			}
		}
	}

	if best_fwd != {} do return best_fwd
	if best_wrap != {} do return best_wrap
	return current
}

@(private = "file")
_ui_node_is_focusable :: proc(w: ^engine.World, node: engine.Transform_Handle) -> bool {
	if _, b := engine.transform_get_comp(node, Button); b != nil && b.enabled && b.interactable {
		return true
	}
	if _, s := engine.transform_get_comp(node, Slider); s != nil && s.enabled && s.interactable {
		return true
	}
	if _, tg := engine.transform_get_comp(node, Toggle); tg != nil && tg.enabled && tg.interactable {
		return true
	}
	return false
}

// Resolves all interactable focusable widgets scoped to the active Canvas
// (either the canvas owning `current`, or the highest-sort_order active canvas with widgets).
ui_collect_canvas_nav_candidates :: proc(w: ^engine.World, current: engine.Transform_Handle, out: ^[dynamic]UI_Nav_Candidate) {
	if w == nil || out == nil do return
	screen := input.viewport_size()
	if screen.x <= 0 || screen.y <= 0 do screen = engine.canvas_game_viewport()

	target_canvas: engine.Transform_Handle
	if current != {} && engine.pool_valid(&w.transforms, engine.Handle(current)) {
		c := engine.canvas_of(current)
		if c != {} && engine.transform_active_in_hierarchy(c) {
			if _, cv := engine.transform_get_comp(c, engine.Canvas); cv != nil && cv.enabled {
				target_canvas = c
			}
		}
	}

	nodes := make([dynamic]engine.Node_Rect, 0, 32, context.temp_allocator)
	collect_from_canvas := proc(w: ^engine.World, c_tH: engine.Transform_Handle, screen: [2]f32, nodes: ^[dynamic]engine.Node_Rect, out: ^[dynamic]UI_Nav_Candidate) {
		clear(nodes)
		root, _, _ := engine.canvas_placement(c_tH, screen)
		engine.canvas_resolve_rects(c_tH, root, nodes)
		for n in nodes^ {
			if !n.interactable do continue
			if !_ui_node_is_focusable(w, n.tH) do continue
			center_local := n.rect.pos + n.rect.size * 0.5
			center_canvas := engine.rect_apply(n.xform, center_local).xy
			append(out, UI_Nav_Candidate{node = n.tH, center = center_canvas})
		}
	}

	if target_canvas != {} {
		collect_from_canvas(w, target_canvas, screen, &nodes, out)
		if len(out^) > 0 do return
	}

	// Pick the highest-priority active Canvas (Overlay > World, then highest sort_order) with focusables.
	best_canvas: engine.Transform_Handle
	best_is_overlay := false
	best_sort := min(i32)
	cand_tmp := make([dynamic]UI_Nav_Candidate, 0, 16, context.temp_allocator)
	it := engine.pool_iterator(engine.canvases(w))
	for cv, _ in engine.pool_next(&it) {
		if !cv.enabled || !engine.transform_active_in_hierarchy(cv.owner) do continue
		is_ov := cv.render_mode == .ScreenSpaceOverlay || cv.render_mode == .ScreenSpace3DTracked
		if best_canvas != {} {
			if best_is_overlay && !is_ov do continue
			if best_is_overlay == is_ov && cv.sort_order < best_sort do continue
		}
		clear(&cand_tmp)
		collect_from_canvas(w, cv.owner, screen, &nodes, &cand_tmp)
		if len(cand_tmp) > 0 {
			best_canvas = cv.owner
			best_is_overlay = is_ov
			best_sort = cv.sort_order
			clear(out)
			append(out, ..cand_tmp[:])
		}
	}
}

// The pointer pass, 2D spatial per-canvas navigation, then every Button/Slider/Toggle's
// state and tint. Runs before gameplay updates so they see this frame's clicks & changes.
@(update={order=-100})
ui_tick :: proc(dt: f32) {
	engine.canvas_pointer_update()
	w := engine.ctx_world()
	if w == nil do return

	if !input.is_mouse_relative() {
		nav := engine.ui_nav_move_pressed(dt)
		// If a Slider is currently selected and nav aligns with its axis, step the slider instead of moving focus.
		if nav != {0, 0} {
			if sel := engine.ui_pointer().selected; sel != {} && engine.pool_valid(&w.transforms, engine.Handle(sel)) {
				if _, sl := engine.transform_get_comp(sel, Slider); sl != nil && sl.enabled && sl.interactable && canvas_group_is_interactable(sel) {
					if slider_is_horizontal(sl.direction) && nav.x != 0 {
						step_dir := nav.x if sl.direction == .Left_To_Right else -nav.x
						slider_step(sl, step_dir)
						nav.x = 0
					} else if !slider_is_horizontal(sl.direction) && nav.y != 0 {
						// Screen nav.y: UP=-1, DOWN=+1 -> Bottom_To_Top increases on UP (-nav.y).
						step_dir := -nav.y if sl.direction == .Bottom_To_Top else nav.y
						slider_step(sl, step_dir)
						nav.y = 0
					}
				}
			}
		}

		if nav != {0, 0} {
			cands := make([dynamic]UI_Nav_Candidate, 0, 16, context.temp_allocator)
			ui_collect_canvas_nav_candidates(w, engine.ui_pointer().selected, &cands)
			if len(cands) > 0 {
				next_sel := ui_spatial_nav_pick(cands[:], engine.ui_pointer().selected, nav)
				if next_sel != {} {
					engine.ui_set_selected(next_sel)
				}
			}
		}
	}

	pointer := engine.ui_pointer()
	submit := !input.is_mouse_relative() && engine.ui_submit_pressed()
	fired := make([dynamic]engine.Transform_Handle, 0, 4, context.temp_allocator)

	it := engine.pool_iterator(buttons(w))
	for b, _ in engine.pool_next(&it) {
		if !b.enabled || !engine.transform_active_in_hierarchy(b.owner) {
			b.clicked = false
			continue
		}
		node := b.owner
		eff_interactable := b.interactable && canvas_group_is_interactable(node)
		b.clicked = eff_interactable && (pointer.clicked == node || (submit && pointer.selected == node))
		if b.clicked {
			append(&fired, node)
		}
		switch {
		case !eff_interactable:       b.state = .Disabled
		case pointer.pressed == node:  b.state = .Pressed
		case pointer.hovered == node:  b.state = .Highlighted
		case pointer.selected == node: b.state = .Selected
		case:                          b.state = .Normal
		}
		if b.transition == .Color_Tint do _button_tint(b, dt)
	}

	_sliders_tick(w, pointer, dt)
	_toggles_tick(w, pointer, submit, dt)

	for node in fired {
		if !engine.pool_valid(&w.transforms, engine.Handle(node)) do continue
		if !engine.transform_active_in_hierarchy(node) do continue
		_, live_btn := engine.transform_get_comp(node, Button)
		if live_btn == nil || !live_btn.enabled || !live_btn.interactable || !canvas_group_is_interactable(node) do continue
		if cb, ok := _button_click_callbacks[node]; ok && cb != nil {
			cb(live_btn)
		}
		if script_proc, has_sp := _button_script_callbacks[node]; has_sp && script_proc != "" {
			proc_copy := strings.clone(script_proc, context.temp_allocator)
			engine.visual_script_invoke_bound_proc(node, proc_copy)
		}
	}
}

@(private = "package")
_apply_color_block_tint :: proc(target_tH: engine.Transform_Handle, c: Color_Block, state: Selectable_State, dt: f32) {
	_, cr := engine.transform_get_comp(target_tH, engine.CanvasRenderer)
	if cr == nil do return
	want: [4]f32
	switch state {
	case .Normal:      want = c.normal
	case .Highlighted: want = c.highlighted
	case .Pressed:     want = c.pressed
	case .Selected:    want = c.selected
	case .Disabled:    want = c.disabled
	}
	want *= c.color_multiplier
	if !cr.tinted || c.fade_duration <= 0 {
		engine.canvas_renderer_set_tint(cr, want)
		return
	}
	// Move a fraction of the way each frame: done within fade_duration.
	t := min(dt / c.fade_duration, 1)
	engine.canvas_renderer_set_tint(cr, cr.tint + (want - cr.tint) * t)
}

@(private = "file")
_button_tint :: proc(b: ^Button, dt: f32) {
	target_tH := engine.Transform_Handle(b.target_graphic.handle)
	if target_tH == {} do target_tH = b.owner
	_apply_color_block_tint(target_tH, b.colors, b.state, dt)
}
