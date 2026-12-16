package ui

// =============================================================================
// RUNTIME GAME HUD & UI API (`import "haati:engine/ui"`)
// =============================================================================
// Slim L0 gameplay facade for updating HUD Text, Image/Slider fill & colors,
// widget visibility, button click callbacks, and UI pointer/focus state.

import hot "haati:engine/hot_api"

set_text_api :: #force_inline proc "c" (api: ^hot.Engine_Hot_API, target: hot.Hot_Entity, text: cstring) {
	if api != nil && api.ui_set_text != nil do api.ui_set_text(target, text)
}
set_text_ctx :: proc(target: hot.Hot_Entity, text: string) {
	api := hot.current_api()
	buf: [256]byte
	set_text_api(api, target, hot.to_cstr_temp(text, buf[:], api))
}
// Sets the displayed string on a `Text` UI component attached to `target`.
set_text :: proc{set_text_api, set_text_ctx}

set_color_api :: #force_inline proc "c" (api: ^hot.Engine_Hot_API, target: hot.Hot_Entity, rgba: [4]f32) {
	if api != nil && api.ui_set_color != nil do api.ui_set_color(target, rgba)
}
set_color_ctx :: #force_inline proc(target: hot.Hot_Entity, rgba: [4]f32) {
	set_color_api(hot.current_api(), target, rgba)
}
// Sets the RGBA color on a HUD `Image`, `Text`, or `CanvasRenderer` attached to `target`.
set_color :: proc{set_color_api, set_color_ctx}

set_fill_api :: #force_inline proc "c" (api: ^hot.Engine_Hot_API, target: hot.Hot_Entity, amount: f32) {
	if api != nil && api.ui_set_fill != nil do api.ui_set_fill(target, amount)
}
set_fill_ctx :: #force_inline proc(target: hot.Hot_Entity, amount: f32) {
	set_fill_api(hot.current_api(), target, amount)
}
// Sets normalized fill progress `[0..1]` on a Filled `Image` health/progress bar or `Slider` on `target`.
set_fill :: proc{set_fill_api, set_fill_ctx}

set_visible_api :: #force_inline proc "c" (api: ^hot.Engine_Hot_API, target: hot.Hot_Entity, visible: bool) {
	if api != nil && api.ui_set_visible != nil do api.ui_set_visible(target, visible)
}
set_visible_ctx :: #force_inline proc(target: hot.Hot_Entity, visible: bool) {
	set_visible_api(hot.current_api(), target, visible)
}
// Shows or hides a HUD widget / panel entity (`target`) and its children.
set_visible :: proc{set_visible_api, set_visible_ctx}

bind_on_click_api :: #force_inline proc "c" (api: ^hot.Engine_Hot_API, target: hot.Hot_Entity, target_proc: cstring) {
	if api != nil && api.ui_bind_on_click != nil do api.ui_bind_on_click(target, target_proc)
}
bind_on_click_ctx :: proc(target: hot.Hot_Entity, target_proc: string) {
	api := hot.current_api()
	buf: [160]byte
	bind_on_click_api(api, target, hot.to_cstr_temp(target_proc, buf[:], api))
}
// Binds a script/Blueprint callback proc by name invoked whenever the `Button` on `target` is clicked.
bind_on_click :: proc{bind_on_click_api, bind_on_click_ctx}

unbind_on_click_api :: #force_inline proc "c" (api: ^hot.Engine_Hot_API, target: hot.Hot_Entity) {
	if api != nil && api.ui_unbind_on_click != nil do api.ui_unbind_on_click(target)
}
unbind_on_click_ctx :: #force_inline proc(target: hot.Hot_Entity) {
	unbind_on_click_api(hot.current_api(), target)
}
// Removes any script click callback bound to the `Button` on `target`.
unbind_on_click :: proc{unbind_on_click_api, unbind_on_click_ctx}

is_pointer_over_ui_api :: #force_inline proc "c" (api: ^hot.Engine_Hot_API) -> bool {
	if api == nil || api.ui_is_pointer_over == nil do return false
	return api.ui_is_pointer_over()
}
is_pointer_over_ui_ctx :: #force_inline proc() -> bool {
	return is_pointer_over_ui_api(hot.current_api())
}
// Returns `true` when the mouse pointer is hovering over an active raycastable UI widget.
is_pointer_over_ui :: proc{is_pointer_over_ui_api, is_pointer_over_ui_ctx}

set_selected_api :: #force_inline proc "c" (api: ^hot.Engine_Hot_API, target: hot.Hot_Entity) {
	if api != nil && api.ui_set_selected != nil do api.ui_set_selected(target)
}
set_selected_ctx :: #force_inline proc(target: hot.Hot_Entity) {
	set_selected_api(hot.current_api(), target)
}
// Moves keyboard/gamepad UI focus to `target` (pass `{}` to clear selection).
set_selected :: proc{set_selected_api, set_selected_ctx}
