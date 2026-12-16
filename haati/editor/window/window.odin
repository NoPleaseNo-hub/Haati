package window

// Plugin-openable editor windows (docs/Plugins.md). A window is DECLARED with
// @(editor_window={id, title, width, height}) on its content-draw proc —
// prebuild registers every declaration here — and OPENED by id, usually from a
// @(menu_item) proc, the way Unity's [MenuItem] calls EditorWindow.GetWindow.
//
// State: the registry and open list live here for the process lifetime (reopen
// from the menu after a restart). imgui.ini persists dock position and size by
// title; width/height from the attribute apply only when imgui.ini has no
// entry yet (Cond.FirstUseEver). Window CONTENTS live in the owning plugin.
//
// An editor subpackage like menu/inspector/undo: plugin editor/ packages import
// it, the editor root draws it once per frame (draw_all).

import "base:runtime"
import "core:mem"
import "core:strings"
import "core:fmt"
import "core:math"
import "core:path/filepath"
import "core:time"
import im "haati:external/odin-imgui"
import crash_journal "haati:engine/crash_journal"
import "haati:engine/log"
import icons "haati:editor/icons"
import thm "haati:editor/theme"
import widgets "haati:editor/widgets"

Draw_Proc :: proc()

// Optional callback wired by editor root to jump to a faulted panel's Odin source.
on_jump_to_fault_hook: proc(file: string, line: int)

// Optional callback wired by editor root to abort any CPU-open gfx pass after a
// WolfGuard sandbox `longjmp` unwound past `gfx.pass_end()`.
on_surface_fault_cleanup_hook: proc()

// Optional close-guard hook: called when the user clicks a registered window's `[X]` button.
// Return `false` to cancel the immediate close (e.g., to prompt for unsaved script tabs).
on_window_closing_hook: proc(id: string) -> bool

_Registered :: struct {
	id:           string,  // stable handle from the attribute
	plain_title:  string,  // the title as declared, without icon or id
	icon:         string,  // icon rune string declared on the window
	title:        cstring, // the imgui window name: "<icon> <title>###<id>"
	draw:         Draw_Proc,
	default_size: im.Vec2, // {} = imgui's default
	faulted:      bool,
	last_fault:   crash_journal.Sandbox_Fault_Info,
	// The @(editor_window) that declared it, with its file and line, as
	// rendered by the generator. Shown on the tab's menu button with debug tooltips on.
	origin:       string,
}

_Open :: struct {
	reg:  int, // index into _registry
	open: bool,
}

_registry: [dynamic]_Registered
_open_windows: [dynamic]_Open
_closed_window_ids: [dynamic]string // LIFO stack for Ctrl+Shift+T reopen closed tab
_focus_request: int = -1 // registry index to focus next frame
main_dockspace_id: im.ID
main_central_dock_id: im.ID
// Extendable telemetry hooks (nil when Overwatch recorder is stopped -> 0ns overhead).
on_window_event_hook:     proc(action: string, id: string)
on_window_slow_draw_hook: proc(id: string, duration_ms: f32)

// Records a closed window ID so Ctrl+Shift+T can reopen it in LIFO order.
push_closed :: proc(id: string) {
	if id == "" do return
	prev := context.allocator
	context.allocator = runtime.default_allocator()
	defer context.allocator = prev
	for i := len(_closed_window_ids) - 1; i >= 0; i -= 1 {
		if _closed_window_ids[i] == id {
			delete(_closed_window_ids[i])
			ordered_remove(&_closed_window_ids, i)
		}
	}
	if len(_closed_window_ids) >= 32 {
		delete(_closed_window_ids[0])
		ordered_remove(&_closed_window_ids, 0)
	}
	append(&_closed_window_ids, strings.clone(id))
}

reopen_last_closed :: proc() -> (reopened_id: string, ok: bool) {
	for len(_closed_window_ids) > 0 {
		idx := len(_closed_window_ids) - 1
		id := _closed_window_ids[idx]
		ordered_remove(&_closed_window_ids, idx)
		if !is_open(id) {
			open(id)
			reopened_id = strings.clone(id, context.temp_allocator)
			delete(id, runtime.default_allocator())
			return reopened_id, true
		}
		delete(id, runtime.default_allocator())
	}
	return "", false
}

// Called by the generated _register_editor_windows (editor_window_gen). The
// imgui window name is "<icon> <title>###<id>": the icon and title show, the
// id stays the imgui id whatever they are.
register :: proc(id: string, title: string, icon: string, draw: Draw_Proc, width, height: f32, origin := "") {
	for &r in _registry {
		if r.id == id {
			log.errorf("editor_window: duplicate id %q (%s ignored)", id, title)
			return
		}
	}
	prev := context.allocator
	context.allocator = runtime.default_allocator()
	defer context.allocator = prev
	append(&_registry, _Registered{
		id           = id,
		plain_title  = title,
		icon         = icon,
		title        = strings.clone_to_cstring(fmt.tprintf("%s %s###%s", icon, title, id), runtime.default_allocator()),
		draw         = draw,
		default_size = {width, height},
		origin       = origin,
	})
}

// Looks up the registered icon rune for a window by its plain title (e.g. for Window menu entries).
icon_by_plain_title :: proc(plain_title: string) -> string {
	for &r in _registry {
		if r.plain_title == plain_title do return r.icon
	}
	return ""
}

// Every registered window's plain title and id, for imgui.ini migration
// (the ini names a window "###<id>" now that titles carry icons).
Title_Id :: struct {
	title: string,
	id:    string,
}

registered :: proc(allocator := context.temp_allocator) -> []Title_Id {
	out := make([]Title_Id, len(_registry), allocator)
	for r, i in _registry do out[i] = {r.plain_title, r.id}
	return out
}

// The ids of every currently open window — the editor persists these in
// editor_settings so a session reopens what was open (imgui.ini already
// keeps position and size, but not whether the window existed).
open_ids :: proc(allocator := context.temp_allocator) -> []string {
	out := make([dynamic]string, 0, len(_open_windows), allocator)
	for &e in _open_windows {
		if e.open do append(&out, _registry[e.reg].id)
	}
	return out[:]
}

// Reopen the windows named by a previous open_ids — unknown ids (a package
// that is no longer installed) are skipped quietly, unlike `open`.
open_saved :: proc(ids: []string) {
	prev := context.allocator
	context.allocator = runtime.default_allocator()
	defer context.allocator = prev
	for id in ids {
		resolved_id := id == "editor_defaults" ? "project_settings" : id
		for &r, ri in _registry {
			if r.id != resolved_id do continue
			already := false
			for &e in _open_windows do if e.reg == ri do already = true
			if !already do append(&_open_windows, _Open{reg = ri, open = true})
			break
		}
	}
}

@(private = "file")
_last_focused_window_id: string

// Most recently focused registered window id (for seamless relaunch/restart focus restoration).
last_focused_id :: proc() -> string {
	return _last_focused_window_id
}

// Requests focus on a currently open registered window by id (no-op if closed/unknown).
focus_id :: proc(id: string) {
	if id == "" do return
	for &r, ri in _registry {
		if r.id == id {
			for &e in _open_windows {
				if e.reg == ri && e.open {
					_focus_request = ri
					return
				}
			}
			return
		}
	}
}

@(private = "file")
_pending_settings_tab: string

// Open the unified Settings window pre-selected on a specific tab name (e.g. "Code & Script IDE").
open_settings_tab :: proc(tab_name: string) {
	if len(_pending_settings_tab) > 0 {
		delete(_pending_settings_tab, runtime.default_allocator())
		_pending_settings_tab = ""
	}
	if len(tab_name) > 0 {
		_pending_settings_tab = strings.clone(tab_name, runtime.default_allocator())
	}
	open("project_settings")
}

// Consume any pending tab selection queued for the unified Settings window.
consume_pending_settings_tab :: proc(allocator := context.temp_allocator) -> string {
	if len(_pending_settings_tab) == 0 do return ""
	out := strings.clone(_pending_settings_tab, allocator)
	delete(_pending_settings_tab, runtime.default_allocator())
	_pending_settings_tab = ""
	return out
}

// Show the window declared under `id`, or focus it if already open.
open :: proc(id: string) {
	resolved_id := id == "editor_defaults" ? "project_settings" : id
	for &r, ri in _registry {
		if r.id != resolved_id do continue
		for &e in _open_windows {
			if e.reg == ri {
				e.open = true
				_focus_request = ri
				request_focus_by_title(r.title)
				if on_window_event_hook != nil do on_window_event_hook("Focus Window", resolved_id)
				return
			}
		}
		append(&_open_windows, _Open{reg = ri, open = true})
		_focus_request = ri
		request_focus_by_title(r.title)
		if on_window_event_hook != nil do on_window_event_hook("Open Window", resolved_id)
		return
	}
	log.errorf("editor_window: unknown id %q (declare it with @(editor_window={{id=...}}))", id)
}

close :: proc(id: string) {
	for &e in _open_windows {
		if _registry[e.reg].id == id {
			e.open = false
			push_closed(id)
			if on_window_event_hook != nil do on_window_event_hook("Close Window", id)
		}
	}
}

// The origin of the window declared under `id`, for debug tooltips. Unknown ids
// (a built-in view, which is not a registered window) answer "".
origin_of :: proc(id: string) -> string {
	for &r in _registry {
		if r.id == id do return r.origin
	}
	return ""
}

is_open :: proc(id: string) -> bool {
	for &e in _open_windows {
		if _registry[e.reg].id == id && e.open do return true
	}
	return false
}

// Returns the ImGui window title ("<icon> <title>###<id>") for a registered id.
title_of :: proc(id: string) -> cstring {
	for &r in _registry {
		if r.id == id do return r.title
	}
	return nil
}

// Main UI scale factor (1.0 = default 100%)
main_scale: f32 = 1.0

@(private = "file")
_window_scales: map[string]f32

get_main_scale :: proc() -> f32 {
	return main_scale
}

set_main_scale :: proc(scale: f32) {
	main_scale = math.clamp(scale, 0.6, 2.5)
	thm.set_ui_scale(main_scale)
}

sync_main_scale :: proc() {
	thm.set_ui_scale(main_scale)
}

get_window_scale :: proc(id: string) -> f32 {
	if _window_scales == nil do return 1.0
	s, ok := _window_scales[id]
	if !ok || s <= 0.01 do return 1.0
	return s
}

set_window_scale :: proc(id: string, scale: f32) {
	if id == "" do return
	def_alloc := runtime.default_allocator()
	if _window_scales == nil {
		_window_scales = make(map[string]f32, 8, def_alloc)
	}
	clamped := math.clamp(scale, 0.6, 2.5)
	if id in _window_scales {
		_window_scales[id] = clamped
	} else {
		_window_scales[strings.clone(id, def_alloc)] = clamped
	}
}

reset_window_scale :: proc(id: string) {
	if _window_scales != nil {
		if k, _ := delete_key(&_window_scales, id); len(k) > 0 {
			delete(k, runtime.default_allocator())
		}
	}
}

reset_all_scales :: proc() {
	main_scale = 1.0
	if _window_scales != nil {
		for k in _window_scales {
			delete(k, runtime.default_allocator())
		}
		clear(&_window_scales)
	}
}

get_all_window_scales :: proc(allocator := context.temp_allocator) -> map[string]f32 {
	out := make(map[string]f32, len(_window_scales), allocator)
	for k, v in _window_scales {
		out[strings.clone(k, allocator)] = v
	}
	return out
}

set_all_window_scales :: proc(scales: map[string]f32) {
	def_alloc := runtime.default_allocator()
	if _window_scales == nil {
		_window_scales = make(map[string]f32, 8, def_alloc)
	} else {
		for k in _window_scales {
			delete(k, def_alloc)
		}
		clear(&_window_scales)
	}
	for k, v in scales {
		if v > 0.01 {
			_window_scales[strings.clone(k, def_alloc)] = v
		}
	}
}

get_effective_scale :: proc(id: string) -> f32 {
	return main_scale * get_window_scale(id)
}

// ─────────────────────────────────────────────────────────────
// CENTRALIZED MODAL DIALOGS (AUTORESIZING & ROOT SCALED)
// ─────────────────────────────────────────────────────────────

show_confirm_dialog :: proc(title: string, message: string, confirm_label: string = "Confirm", on_confirm: proc() = nil, is_danger: bool = true, cancel_label: string = "Cancel", on_cancel: proc() = nil) {
	buttons := [2]widgets.Dialog_Button{
		{label = confirm_label, action = on_confirm, is_default = !is_danger, is_danger = is_danger},
		{label = cancel_label, action = on_cancel, is_cancel = true},
	}
	widgets.dialog_open(widgets.Dialog{
		title       = title,
		description = message,
		icon        = is_danger ? icons.ICON_MD_WARNING : icons.ICON_MD_HELP,
		buttons     = buttons[:],
	})
}

close_confirm_dialog :: proc() {
	widgets.dialog_close()
}

Text_Dialog_Opts :: struct {
	title:            string,
	prompt:           string,
	initial_text:     string,
	confirm_label:    string,
	cancel_label:     string,
	select_stem_only: bool,
	on_apply:         proc(string),
	on_cancel:        proc(),
}

Rename_Dialog :: struct {
	open:             bool,
	wants_popup:      bool,
	title:            string,
	prompt:           string,
	confirm_label:    string,
	cancel_label:     string,
	select_stem_only: bool,
	stem_selected:    bool,
	buffer:           [256]u8,
	focus:            bool,
	on_apply:         proc(string),
	on_cancel:        proc(),
}

@(private = "file")
_active_rename: Rename_Dialog

open_scene_handler: proc(path: string, prompt_save: bool) -> bool

request_open_scene :: proc(path: string, prompt_save := true) -> bool {
	if open_scene_handler == nil do return false
	return open_scene_handler(path, prompt_save)
}

modal_scale: f32 = 1.0

get_modal_scale :: proc() -> f32 {
	return modal_scale
}

set_modal_scale :: proc(s: f32) {
	modal_scale = math.clamp(s, 0.7, 2.0)
}

show_text_input_dialog :: proc(opts: Text_Dialog_Opts) {
	close_rename_dialog()
	prev := context.allocator
	context.allocator = runtime.default_allocator()
	defer context.allocator = prev
	_active_rename = Rename_Dialog{
		open             = true,
		wants_popup      = true,
		title            = strings.clone(opts.title),
		prompt           = strings.clone(len(opts.prompt) > 0 ? opts.prompt : "New Name:"),
		confirm_label    = strings.clone(len(opts.confirm_label) > 0 ? opts.confirm_label : "Apply"),
		cancel_label     = strings.clone(len(opts.cancel_label) > 0 ? opts.cancel_label : "Cancel"),
		select_stem_only = opts.select_stem_only,
		focus            = true,
		on_apply         = opts.on_apply,
		on_cancel        = opts.on_cancel,
	}
	mem.zero(&_active_rename.buffer, len(_active_rename.buffer))
	name_bytes := transmute([]u8)opts.initial_text
	copy_len := min(len(name_bytes), len(_active_rename.buffer) - 1)
	if copy_len > 0 do copy(_active_rename.buffer[:], name_bytes[:copy_len])
}

// Returns true while the centralized root Rename / Save-As modal dialog is active.
is_rename_dialog_open :: proc() -> bool {
	return _active_rename.open
}

show_rename_dialog :: proc(title: string, current_name: string, on_apply: proc(string), on_cancel: proc() = nil) {
	show_text_input_dialog(Text_Dialog_Opts{
		title        = title,
		initial_text = current_name,
		on_apply     = on_apply,
		on_cancel    = on_cancel,
	})
}

close_rename_dialog :: proc() {
	prev := context.allocator
	context.allocator = runtime.default_allocator()
	defer context.allocator = prev
	if len(_active_rename.title) > 0         do delete(_active_rename.title)
	if len(_active_rename.prompt) > 0        do delete(_active_rename.prompt)
	if len(_active_rename.confirm_label) > 0 do delete(_active_rename.confirm_label)
	if len(_active_rename.cancel_label) > 0  do delete(_active_rename.cancel_label)
	_active_rename.title         = ""
	_active_rename.prompt        = ""
	_active_rename.confirm_label = ""
	_active_rename.cancel_label  = ""
	_active_rename.open          = false
	_active_rename.on_apply      = nil
	_active_rename.on_cancel     = nil
}

@(private = "file")
_rename_input_callback :: proc "c" (data: ^im.InputTextCallbackData) -> i32 {
	if data == nil || data.UserData == nil do return 0
	dlg := cast(^Rename_Dialog)data.UserData
	if dlg.select_stem_only && !dlg.stem_selected && data.EventActivated && data.BufTextLen > 0 {
		buf := (cast([^]u8)data.Buf)[:data.BufTextLen]
		dot := -1
		for i := len(buf) - 1; i >= 0; i -= 1 {
			if buf[i] == '.' {
				dot = i
				break
			}
		}
		sel_end := i32(dot > 0 ? dot : int(data.BufTextLen))
		data.SelectionStart = 0
		data.SelectionEnd = sel_end
		data.CursorPos = sel_end
		dlg.stem_selected = true
	}
	return 0
}

// ─────────────────────────────────────────────────────────────
// GLOBAL CTRL + MOUSEWHEEL ZOOM ROUTER & PER-WINDOW CUSTOMIZATION
// ─────────────────────────────────────────────────────────────
// Every window in the editor participates in one centralized `Ctrl + MouseWheel`
// (plus `Ctrl + 0` reset and `Ctrl + =/-`) zoom contract:
//   1. Windows that zoom a custom canvas/timeline/grid (`uses_independent_pane_zoom(id)`
//      or `register_window_zoom_handler(id, fn)`) adjust their own domain zoom while
//      keeping toolbars/chrome at 100% crispness.
//   2. All other editor & plugin windows (`Inspector`, `Hierarchy`, `Console`, `Output`,
//      `History`, `Settings`, `CAD & CSG`, etc.) automatically scale their font & widget
//      metrics via `scoped_window_zoom`, suppressing vertical scroll bleed while `Ctrl`
//      is held and flashing a crisp `"Zoom: 125% (Ctrl+0)"` HUD pill.

Window_Zoom_Handler :: proc(wheel_delta: f32, reset_to_default: bool)

@(private = "file") _custom_zoom_handlers:   map[string]Window_Zoom_Handler
@(private = "file") _zoom_hud_window_id_buf: [128]u8
@(private = "file") _zoom_hud_label_buf:     [64]u8
@(private = "file") _zoom_hud_until_sec:     f64

register_window_zoom_handler :: proc(id: string, handler: Window_Zoom_Handler) {
	if id == "" do return
	prev := context.allocator
	context.allocator = runtime.default_allocator()
	defer context.allocator = prev
	if _custom_zoom_handlers == nil {
		_custom_zoom_handlers = make(map[string]Window_Zoom_Handler)
	}
	if id in _custom_zoom_handlers {
		_custom_zoom_handlers[id] = handler
	} else {
		_custom_zoom_handlers[strings.clone(id)] = handler
	}
}

notify_zoom_hud :: proc(id: string, scale: f32, custom_label := "") {
	widgets.buf_set(_zoom_hud_window_id_buf[:], id)
	lbl := custom_label != "" ? custom_label : fmt.tprintf("Zoom: %.0f%%  (Ctrl+0)", math.round(scale * 100.0))
	widgets.buf_set(_zoom_hud_label_buf[:], lbl)
	if im.GetCurrentContext() != nil {
		_zoom_hud_until_sec = im.GetTime() + 1.15
	}
}

// Polls and consumes `Ctrl + MouseWheel` (and `Ctrl + =/- / 0` when focused) for any hovered custom pane/canvas.
consume_ctrl_wheel :: proc(hovered: bool, focused: bool = false, step: f32 = 0.10) -> (delta: f32, reset: bool) {
	io := im.GetIO()
	if !io.KeyCtrl do return 0, false
	if hovered && io.MouseWheel != 0 {
		w := io.MouseWheel
		io.MouseWheel = 0
		return w * step, false
	}
	if (hovered || focused) && !io.WantTextInput {
		if im.IsKeyPressed(._0, false) || im.IsKeyPressed(.Keypad0, false) {
			return 0, true
		}
		if im.IsKeyPressed(.Equal, false) || im.IsKeyPressed(.KeypadAdd, false) {
			return step, false
		}
		if im.IsKeyPressed(.Minus, false) || im.IsKeyPressed(.KeypadSubtract, false) {
			return -step, false
		}
	}
	return 0, false
}

uses_independent_pane_zoom :: proc(id: string) -> bool {
	// Studio workspaces, timeline/sprite/UV canvases, 3D/2D viewports & content browsers
	// apply Ctrl+MouseWheel to their own canvas/camera/tiles so toolbars & headers never distort!
	if _custom_zoom_handlers != nil && id in _custom_zoom_handlers {
		return true
	}
	return id == "odin_micro_studio" ||
	       id == "haati_visual_script" ||
	       id == "file_explorer" ||
	       id == "material_editor" ||
	       id == "sequencer" ||
	       id == "sprite_editor" ||
	       id == "uv_editor" ||
	       id == "tween_graph" ||
	       id == "Scene" ||
	       id == "Scene 2D" ||
	       id == "Game"
}

Window_Zoom_Scope :: struct {
	id:            string,
	has_per_scale: bool,
	has_eff_scale: bool,
	scroll_step:   widgets.Scroll_Zoom_Step_Scope,
}

@(private = "file")
_draw_zoom_hud_if_active :: proc(id: string) {
	if id == "" || widgets.buf_str(_zoom_hud_window_id_buf[:]) != id do return
	now := im.GetTime()
	rem := _zoom_hud_until_sec - now
	if rem <= 0 do return
	txt := widgets.buf_str(_zoom_hud_label_buf[:])
	if txt == "" do return

	alpha := f32(clamp(rem / 0.35, 0.0, 1.0))
	if alpha <= 0.004 do return
	p     := thm.palette()
	dl    := im.GetWindowDrawList()
	if dl == nil do return
	wpos  := im.GetWindowPos()
	wsz   := im.GetWindowSize()
	if wsz.x < 8.0 || wsz.y < 8.0 do return
	cstr  := widgets.temp_cstr(txt)
	tsz   := im.CalcTextSize(cstr)
	if tsz.x <= 0.0 || tsz.y <= 0.0 do return
	pad   := im.Vec2{8.0, 4.0}
	rmax  := im.Vec2{wpos.x + wsz.x - 14.0, wpos.y + 32.0 + tsz.y + pad.y * 2.0}
	rmin  := im.Vec2{rmax.x - tsz.x - pad.x * 2.0, wpos.y + 32.0}
	if rmin.x >= rmax.x || rmin.y >= rmax.y do return
	if math.is_nan(rmin.x) || math.is_nan(rmin.y) || math.is_nan(rmax.x) || math.is_nan(rmax.y) do return
	im.DrawList_AddRectFilled(dl, rmin, rmax, im.GetColorU32ImVec4(thm.with_alpha(p.bg_elevated, 0.94 * alpha)), 5.0)
	im.DrawList_AddRect(dl, rmin, rmax, im.GetColorU32ImVec4(thm.with_alpha(p.accent, 0.85 * alpha)), 5.0, 1.0)
	im.DrawList_AddText(dl, rmin + pad, im.GetColorU32ImVec4(thm.with_alpha(p.text_primary, alpha)), cstr)
}

end_window_zoom :: proc(scope: Window_Zoom_Scope) {
	widgets.scroll_zoom_pop_step(scope.scroll_step)
	if scope.has_eff_scale {
		im.PopStyleVar(5)
	}
	if scope.has_per_scale {
		im.PopFont()
	}
	if scope.id != "" {
		_draw_zoom_hud_if_active(scope.id)
	}
}

@(deferred_out = end_window_zoom)
scoped_window_zoom :: proc(title_or_id: cstring) -> Window_Zoom_Scope {
	id := _key(title_or_id)
	hovered := im.IsWindowHovered(im.HoveredFlags_RootWindow | im.HoveredFlags_ChildWindows | im.HoveredFlags_AllowWhenBlockedByActiveItem)
	focused := im.IsWindowFocused(im.FocusedFlags_RootAndChildWindows)

	if _custom_zoom_handlers != nil {
		if handler, ok := _custom_zoom_handlers[id]; ok && handler != nil {
			delta, reset := consume_ctrl_wheel(hovered, focused, 1.0)
			if reset || delta != 0 {
				handler(delta, reset)
			}
			return Window_Zoom_Scope{id = id, scroll_step = widgets.scroll_zoom_push_step(1.0, 1.0)}
		}
	}

	indep_zoom := uses_independent_pane_zoom(id)
	zoom_old := f32(1.0)
	zoom_new := f32(1.0)
	if !indep_zoom {
		delta, reset := consume_ctrl_wheel(hovered, focused, 0.06)
		if reset {
			zoom_old = get_window_scale(id)
			zoom_new = 1.0
			reset_window_scale(id)
			notify_zoom_hud(id, 1.0)
			widgets.apply_mouse_anchored_scroll_zoom(zoom_old, zoom_new)
		} else if delta != 0 {
			zoom_old = get_window_scale(id)
			zoom_new = math.clamp(zoom_old + delta, 0.6, 2.5)
			set_window_scale(id, zoom_new)
			notify_zoom_hud(id, zoom_new)
			widgets.apply_mouse_anchored_scroll_zoom(zoom_old, zoom_new)
		}
	}
	scroll_step := widgets.scroll_zoom_push_step(zoom_old, zoom_new)

	per_scale := indep_zoom ? f32(1.0) : get_window_scale(id)
	has_per_scale := abs(per_scale - 1.0) > 0.01

	st := im.GetStyle()
	if has_per_scale {
		im.PushFontFloat(nil, st.FontSizeBase * per_scale)
		im.PushStyleVarImVec2(.FramePadding, {st.FramePadding.x * per_scale, st.FramePadding.y * per_scale})
		im.PushStyleVarImVec2(.ItemSpacing, {st.ItemSpacing.x * per_scale, st.ItemSpacing.y * per_scale})
		im.PushStyleVarImVec2(.ItemInnerSpacing, {st.ItemInnerSpacing.x * per_scale, st.ItemInnerSpacing.y * per_scale})
		im.PushStyleVarImVec2(.CellPadding, {st.CellPadding.x * per_scale, st.CellPadding.y * per_scale})
		im.PushStyleVar(.IndentSpacing, st.IndentSpacing * per_scale)
	}
	return Window_Zoom_Scope{
		id            = id,
		has_per_scale = has_per_scale,
		has_eff_scale = has_per_scale,
		scroll_step   = scroll_step,
	}
}

@(private = "file")
_Win_Draw_Thunk :: struct {
	ctx:      runtime.Context,
	fn:       Draw_Proc,
	zoom_key: cstring,
}

@(private = "file")
_win_draw_thunk_proc :: proc "c" (arg: rawptr) {
	th := (^_Win_Draw_Thunk)(arg)
	c := th.ctx
	c.assertion_failure_proc = crash_journal.sandbox_assertion_failure_proc
	context = c
	if th.zoom_key != nil {
		scoped_window_zoom(th.zoom_key)
		if th.fn != nil do th.fn()
	} else {
		if th.fn != nil do th.fn()
	}
}

MAX_GUARDED_SURFACES :: 32

@(private = "file")
_Guarded_Surface :: struct {
	id:         string,
	label:      string,
	faulted:    bool,
	fault_hits: u32,
	last_fault: crash_journal.Sandbox_Fault_Info,
}

@(private = "file")
_guarded_surfaces: [MAX_GUARDED_SURFACES]_Guarded_Surface
@(private = "file")
_guarded_surface_count: int

@(private = "file")
_find_or_add_guarded_surface :: proc(id: string, label: string) -> ^_Guarded_Surface {
	for i in 0 ..< _guarded_surface_count {
		if _guarded_surfaces[i].id == id {
			return &_guarded_surfaces[i]
		}
	}
	if _guarded_surface_count >= MAX_GUARDED_SURFACES do return nil
	s := &_guarded_surfaces[_guarded_surface_count]
	_guarded_surface_count += 1
	def_alloc := runtime.default_allocator()
	s^ = _Guarded_Surface{
		id    = strings.clone(id, def_alloc),
		label = strings.clone(label != "" ? label : id, def_alloc),
	}
	return s
}

@(private = "file")
_recover_imgui_error_state :: proc(err_state: ^im.ErrorRecoveryState) {
	if im.GetCurrentContext() == nil || err_state == nil do return
	io_rec := im.GetIO()
	prev_assert  := io_rec.ConfigErrorRecoveryEnableAssert
	prev_tooltip := io_rec.ConfigErrorRecoveryEnableTooltip
	io_rec.ConfigErrorRecoveryEnableAssert  = false
	io_rec.ConfigErrorRecoveryEnableTooltip = false
	im.ErrorRecoveryTryToRecoverState(err_state)
	io_rec.ConfigErrorRecoveryEnableAssert  = prev_assert
	io_rec.ConfigErrorRecoveryEnableTooltip = prev_tooltip
}

@(private = "file")
_draw_fault_card_common :: proc(label: string, fallback_proc: string, fault: ^crash_journal.Sandbox_Fault_Info, faulted: ^bool, is_open: ^bool) {
	p := thm.palette()
	widgets.wolf_guard_draw(28.0, p.status_warning)
	im.SameLine(0, 10)
	im.BeginGroup()
	widgets.text_coloredf(p.status_error, "%s WolfGuard Isolated Faulted Surface '%s'", icons.ICON_MD_WARNING, label)
	reason := crash_journal.sandbox_fault_reason(fault)
	ffile  := crash_journal.sandbox_fault_file(fault)
	fproc  := crash_journal.sandbox_fault_proc(fault)
	widgets.textf("%s (%s:%d in %s)",
		reason != "" ? reason : "Runtime fault",
		ffile != "" ? filepath.base(ffile) : "<surface>",
		fault.line,
		fproc != "" ? fproc : fallback_proc)
	im.EndGroup()
	im.Spacing()
	if ffile != "" && on_jump_to_fault_hook != nil {
		if im.Button("Jump to Fault") {
			on_jump_to_fault_hook(ffile, int(fault.line))
		}
		im.SameLine(0, 8)
	}
	if im.Button("Retry Surface") {
		faulted^ = false
		fault^   = {}
	}
	if is_open != nil {
		im.SameLine(0, 8)
		if im.Button("Close Tab") {
			is_open^ = false
		}
	}
}

@(private = "file")
_draw_amputated_panel_card :: proc(r: ^_Registered, is_open: ^bool) {
	_draw_fault_card_common(r.plain_title, r.id, &r.last_fault, &r.faulted, is_open)
}

// Runs a built-in editor view or UI pass behind WolfGuard's in-process sandbox
// (catching Odin panics, bounds traps, Win64 VEH read/null faults, and C/C++
// ImGui SIGABRT assertions) with automatic Dear ImGui stack recovery.
run_guarded_surface :: proc(id: string, title: cstring, fn: Draw_Proc, draw_recovery_window := true) -> bool {
	if fn == nil do return true
	label := title != nil ? _key(title) : id
	surf := _find_or_add_guarded_surface(id, label)

	if surf != nil && surf.faulted {
		if draw_recovery_window && title != nil && im.GetCurrentContext() != nil {
			if begin(title, nil, {.NoCollapse}) {
				_draw_fault_card_common(surf.label, surf.id, &surf.last_fault, &surf.faulted, nil)
			}
			im.End()
		}
		return false
	}

	im_ctx := im.GetCurrentContext()
	err_state: im.ErrorRecoveryState
	if im_ctx != nil {
		im.ErrorRecoveryStoreState(&err_state)
	}

	thunk := _Win_Draw_Thunk{ctx = context, fn = fn}
	has_slow_hook := on_window_slow_draw_hook != nil
	t_draw_0 := time.tick_now() if has_slow_hook else time.Tick{}
	fault, draw_ok := crash_journal.sandbox_exec(_win_draw_thunk_proc, &thunk)
	if has_slow_hook {
		draw_ms := time.duration_milliseconds(time.tick_since(t_draw_0))
		if draw_ms >= 16.7 {
			on_window_slow_draw_hook(id, f32(draw_ms))
		}
	}
	if !draw_ok {
		_recover_imgui_error_state(&err_state)
		if on_surface_fault_cleanup_hook != nil do on_surface_fault_cleanup_hook()
		if surf != nil {
			surf.faulted    = true
			surf.fault_hits += 1
			surf.last_fault = fault
		}
		log.error(fmt.tprintf("[WolfGuard] Isolated editor surface '%s' (%s:%d): %s",
			id,
			crash_journal.sandbox_fault_file(&fault),
			fault.line,
			crash_journal.sandbox_fault_reason(&fault)))
		return false
	}
	return true
}

// Total count of currently isolated plugin windows + built-in editor surfaces.
faulted_surface_count :: proc() -> int {
	n := 0
	for &r in _registry {
		if r.faulted do n += 1
	}
	for i in 0 ..< _guarded_surface_count {
		if _guarded_surfaces[i].faulted do n += 1
	}
	return n
}

// First currently isolated panel or built-in surface for HUD display / Jump-to-Fault.
first_faulted_surface_info :: proc() -> (label: string, fault: crash_journal.Sandbox_Fault_Info, has: bool) {
	for i in 0 ..< _guarded_surface_count {
		s := &_guarded_surfaces[i]
		if s.faulted {
			return s.label, s.last_fault, true
		}
	}
	for &r in _registry {
		if r.faulted {
			return r.plain_title, r.last_fault, true
		}
	}
	return "", {}, false
}

// Clears fault isolation on all plugin panels and built-in guarded surfaces.
retry_all_faulted_surfaces :: proc() -> int {
	cleared := 0
	for &r in _registry {
		if r.faulted {
			r.faulted    = false
			r.last_fault = {}
			cleared += 1
		}
	}
	for i in 0 ..< _guarded_surface_count {
		s := &_guarded_surfaces[i]
		if s.faulted {
			s.faulted    = false
			s.last_fault = {}
			cleared += 1
		}
	}
	return cleared
}

// Invokes the registered Code Studio jump hook for a faulted file:line.
jump_to_fault :: proc(file: string, line: int) {
	if file != "" && on_jump_to_fault_hook != nil {
		on_jump_to_fault_hook(file, line)
	}
}

// One call per editor frame, after the built-in views. Removal happens here,
// the frame after the close button flips `open`.
// Iterates forward so saved `open_ids()` order matches draw/Z-order identically across relaunches.
draw_all :: proc() {
	for i := 0; i < len(_open_windows); {
		win_reg := _open_windows[i].reg
		if !_open_windows[i].open {
			win_id := _registry[win_reg].id
			if on_window_closing_hook != nil && !on_window_closing_hook(win_id) {
				_open_windows[i].open = true
			} else {
				push_closed(win_id)
				ordered_remove(&_open_windows, i)
				continue
			}
		}
		r := &_registry[win_reg]
		if r.default_size != {} {
			im.SetNextWindowSize(r.default_size, .FirstUseEver)
		}
		if _focus_request == win_reg {
			im.SetNextWindowFocus()
			_focus_request = -1
		}
		// NoCollapse matches every built-in view — no collapse triangle when
		// the window floats. Enable HorizontalScrollbar when zoomed up so narrow
		// docked panes never clip right-hand content off-screen.
		indep_zoom := uses_independent_pane_zoom(r.id)
		per_scale_pre := indep_zoom ? f32(1.0) : get_window_scale(r.id)
		win_flags := im.WindowFlags{.NoCollapse}
		if per_scale_pre > 1.05 {
			win_flags += {.HorizontalScrollbar}
		}
		if begin(r.title, &_open_windows[i].open, win_flags) {
			if im.IsWindowFocused({.RootWindow, .ChildWindows}) {
				_last_focused_window_id = r.id
			}
			if r.faulted {
				_draw_amputated_panel_card(r, &_open_windows[i].open)
			} else {
				im_ctx := im.GetCurrentContext()
				err_state: im.ErrorRecoveryState
				if im_ctx != nil {
					im.ErrorRecoveryStoreState(&err_state)
				}

				// Run BOTH scoped_window_zoom (including its zoom HUD draw!) and panel draw
				// inside the WolfGuard sandbox so C++ ImGui asserts can never escape.
				thunk := _Win_Draw_Thunk{ctx = context, fn = r.draw, zoom_key = r.title}
				has_slow_hook := on_window_slow_draw_hook != nil
				t_draw_0 := time.tick_now() if has_slow_hook else time.Tick{}
				fault, draw_ok := crash_journal.sandbox_exec(_win_draw_thunk_proc, &thunk)
				if has_slow_hook {
					draw_ms := time.duration_milliseconds(time.tick_since(t_draw_0))
					if draw_ms >= 16.7 {
						on_window_slow_draw_hook(r.id, f32(draw_ms))
					}
				}
				if !draw_ok {
					_recover_imgui_error_state(&err_state)
					if on_surface_fault_cleanup_hook != nil do on_surface_fault_cleanup_hook()
					r.faulted    = true
					r.last_fault = fault
					log.error(fmt.tprintf("[WolfGuard] Isolated editor panel '%s' (%s:%d): %s",
						r.id,
						crash_journal.sandbox_fault_file(&fault),
						fault.line,
						crash_journal.sandbox_fault_reason(&fault)))
				}
			}

			// Re-locate entry by `win_reg` because `r.draw()` may have called `wnd.open(...)`,
			// reallocating `_open_windows` and invalidating any pointer taken before the draw.
			open_ptr: ^bool = nil
			for &ow in _open_windows {
				if ow.reg == win_reg {
					open_ptr = &ow.open
					break
				}
			}
			decorate_floating_window(r.title, open_ptr)
		}
		im.End()
		i += 1
	}

	// Draw centralized modal dialogs at root viewport level (independent scale, always auto-resizes, no clipping!)
	st := im.GetStyle()
	has_modal_font := abs(modal_scale - 1.0) > 0.01

	// Centralized Rename Dialog (Auto-resizes cleanly at viewport root, independent scale)
	if _active_rename.open {
		if has_modal_font do im.PushFontFloat(nil, st.FontSizeBase * modal_scale)
		wpos, wsz := monitor_work_rect_at(im.GetMousePos(), true)
		im.SetNextWindowPos(wpos + wsz * 0.5, .Appearing, im.Vec2{0.5, 0.5})
		modal_flags := im.WindowFlags{.AlwaysAutoResize, .NoSavedSettings}
		modal_title := strings.clone_to_cstring(fmt.tprintf("%s###CentralRenameModal", _active_rename.title), context.temp_allocator)
		if _active_rename.wants_popup {
			_active_rename.wants_popup = false
			im.OpenPopup(modal_title)
		}

		keep_open := true
		if im.BeginPopupModal(modal_title, &keep_open, modal_flags) {
			io := im.GetIO()
			if io.KeyCtrl && io.MouseWheel != 0 {
				set_modal_scale(modal_scale + io.MouseWheel * 0.05)
			}

			widgets.text_coloredf(thm.palette().accent, "%s  %s", icons.ICON_MD_EDIT, _active_rename.title)
			im.Separator()
			im.Spacing()

			im.TextUnformatted(widgets.temp_cstr(_active_rename.prompt))
			im.SetNextItemWidth(320.0)
			if _active_rename.focus {
				im.SetKeyboardFocusHere()
				_active_rename.focus = false
			}
			in_flags: im.InputTextFlags = {.EnterReturnsTrue}
			enter_pressed := false
			if _active_rename.select_stem_only {
				in_flags += {.CallbackAlways}
				enter_pressed = im.InputText("##CentralRenameInput", cstring(raw_data(_active_rename.buffer[:])), len(_active_rename.buffer), in_flags, _rename_input_callback, &_active_rename)
			} else {
				in_flags += {.AutoSelectAll}
				enter_pressed = im.InputText("##CentralRenameInput", cstring(raw_data(_active_rename.buffer[:])), len(_active_rename.buffer), in_flags)
			}

			im.Spacing()
			im.Separator()
			im.Spacing()

			confirmed := im.Button(fmt.ctprintf("%s  %s", icons.ICON_MD_CHECK, _active_rename.confirm_label), {110, 30}) || enter_pressed
			im.SameLine(0, 15)
			cancelled := !confirmed && (im.Button(fmt.ctprintf("%s  %s", icons.ICON_MD_CLOSE, _active_rename.cancel_label), {110, 30}) || im.IsKeyPressed(.Escape) || !keep_open)
			if confirmed {
				name := strings.string_from_null_terminated_ptr(raw_data(_active_rename.buffer[:]), len(_active_rename.buffer))
				cb := _active_rename.on_apply
				close_rename_dialog()
				im.CloseCurrentPopup()
				if cb != nil do cb(name)
			} else if cancelled {
				cb := _active_rename.on_cancel
				close_rename_dialog()
				im.CloseCurrentPopup()
				if cb != nil do cb()
			}
			im.EndPopup()
		} else if !keep_open {
			cb := _active_rename.on_cancel
			close_rename_dialog()
			if cb != nil do cb()
		} else if _active_rename.open && !im.IsPopupOpen("", im.PopupFlags_AnyPopupId) {
			_active_rename.wants_popup = true
		}
		if has_modal_font do im.PopFont()
	}
}

shutdown :: proc() {
	def_alloc := runtime.default_allocator()
	close_confirm_dialog()
	close_rename_dialog()
	for &r in _registry {
		if r.title != nil {
			delete(r.title, def_alloc)
			r.title = nil
		}
	}
	delete(_registry)
	_registry = nil
	delete(_open_windows)
	_open_windows = nil
	for id in _closed_window_ids {
		delete(id, def_alloc)
	}
	delete(_closed_window_ids)
	_closed_window_ids = nil
	if _window_scales != nil {
		for k in _window_scales {
			delete(k, def_alloc)
		}
		delete(_window_scales)
		_window_scales = nil
	}
	if _custom_zoom_handlers != nil {
		for k in _custom_zoom_handlers {
			delete(k, def_alloc)
		}
		delete(_custom_zoom_handlers)
		_custom_zoom_handlers = nil
	}
	if len(_pending_settings_tab) > 0 {
		delete(_pending_settings_tab, def_alloc)
		_pending_settings_tab = ""
	}
	for i in 0 ..< _guarded_surface_count {
		delete(_guarded_surfaces[i].id, def_alloc)
		delete(_guarded_surfaces[i].label, def_alloc)
		_guarded_surfaces[i] = {}
	}
	_guarded_surface_count = 0
	viewports_shutdown()
}

_get_central_dock_target :: proc() -> im.ID {
	if main_central_dock_id != 0 {
		if leaf := resolve_leaf_dock_node(main_central_dock_id); leaf != 0 do return leaf
	}
	if main_dockspace_id != 0 {
		if central := im.DockBuilderGetCentralNode(main_dockspace_id); central != nil {
			if leaf := resolve_leaf_dock_node(central.ID_); leaf != 0 do return leaf
		}
		return resolve_leaf_dock_node(main_dockspace_id)
	}
	return 0
}

// Draws a pixel-crisp Maximize (`[□]`) or Restore (`[❐]`) vector glyph centered inside `[bmin, bmax]`.
draw_maximize_restore_icon :: proc(dl: ^im.DrawList, bmin, bmax: im.Vec2, is_maximized: bool, col: u32) {
	center := (bmin + bmax) * 0.5
	h := bmax.y - bmin.y
	r := max(h * 0.21, 4.0)
	if !is_maximized {
		im.DrawList_AddRect(dl, {center.x - r, center.y - r}, {center.x + r, center.y + r}, col, 1.0, 1.6)
		im.DrawList_AddLine(dl, {center.x - r, center.y - r + 1.0}, {center.x + r, center.y - r + 1.0}, col, 1.8)
	} else {
		// Back window top-right corner + front window square
		off := max(r * 0.34, 1.8)
		fmin := im.Vec2{center.x - r - off * 0.35, center.y - r + off * 0.55}
		fmax := im.Vec2{center.x + r - off * 0.35, center.y + r + off * 0.55}
		b0   := im.Vec2{fmin.x + off, fmin.y - off}
		b1   := im.Vec2{fmax.x + off, fmax.y - off}
		im.DrawList_AddLine(dl, {b0.x, fmin.y}, b0, col, 1.5)
		im.DrawList_AddLine(dl, b0, {b1.x, b0.y}, col, 1.5)
		im.DrawList_AddLine(dl, {b1.x, b0.y}, b1, col, 1.5)
		im.DrawList_AddLine(dl, {fmax.x, b1.y}, b1, col, 1.5)
		im.DrawList_AddRect(dl, fmin, fmax, col, 0.8, 1.6)
	}
}

decorate_floating_window :: proc(title: cstring, p_open: ^bool = nil) {
	// Docked or not: pop-out bookkeeping (dock slot, rect, OS window) is
	// recorded every frame so reunite knows where the panel came from.
	_track_current(title)
	if im.IsWindowDocked() do return
	cur_win := im.GetCurrentWindow()
	if cur_win == nil do return

	win_pos := im.GetWindowPos()
	win_size := im.GetWindowSize()
	style := im.GetStyle()
	title_h := im.GetFrameHeight()
	btn_w := max(title_h * 1.22, 26.0)
	if win_size.x < btn_w * 2.5 do return

	right_x := win_pos.x + win_size.x - style.WindowBorderSize

	close_min := im.Vec2{right_x - btn_w, win_pos.y + style.WindowBorderSize}
	close_max := im.Vec2{right_x, win_pos.y + title_h}

	max_min := im.Vec2{close_min.x - btn_w - 2.0, win_pos.y + style.WindowBorderSize}
	max_max := im.Vec2{close_min.x - 2.0, win_pos.y + title_h}

	// Register real ImGui items onto the title bar (with AllowOverlap and without advancing
	// layout cursor) so clicking [□] / [X] holds ActiveId across press->release instead of
	// falling through to Dear ImGui's UpdateMouseMovingWindowEndFrame() title-bar drag!
	max_bb   := im.Rect{Min = max_min, Max = max_max}
	close_bb := im.Rect{Min = close_min, Max = close_max}
	im.PushClipRect(win_pos, win_pos + {win_size.x, title_h + 2.0}, false)

	max_id   := im.Window_GetIDStr(cur_win, "##haati_title_max")
	close_id := im.Window_GetIDStr(cur_win, "##haati_title_close")
	im.KeepAliveID(max_id)
	im.KeepAliveID(close_id)

	im.SetNextItemAllowOverlap()
	_ = im.ItemAdd(max_bb, max_id)
	max_hovered, max_active: bool
	max_clicked := im.ButtonBehavior(max_bb, max_id, &max_hovered, &max_active, {})

	im.SetNextItemAllowOverlap()
	_ = im.ItemAdd(close_bb, close_id)
	close_hovered, close_active: bool
	close_clicked := im.ButtonBehavior(close_bb, close_id, &close_hovered, &close_active, {})

	im.PopClipRect()

	if close_hovered || max_hovered || close_active || max_active {
		im.SetMouseCursor(.Arrow)
		im.StopMouseMovingWindow()
	}

	outside := viewports_enabled() && in_own_os_window(title)
	is_max  := is_window_maximized(title)

	mouse_pos := im.GetMousePos()
	is_win_hovered := im.IsWindowHovered(im.HoveredFlags_AllowWhenBlockedByActiveItem | im.HoveredFlags_RootAndChildWindows)
	in_title_bar := mouse_pos.x >= win_pos.x && mouse_pos.x < max_min.x && mouse_pos.y >= win_pos.y && mouse_pos.y <= win_pos.y + title_h
	if max_clicked || (in_title_bar && is_win_hovered && im.IsMouseDoubleClicked(.Left)) {
		im.StopMouseMovingWindow()
		im.ClearActiveID()
		toggle_maximize_window(title, win_pos, win_size, outside)
		is_max = is_window_maximized(title)
	}

	if close_clicked {
		im.StopMouseMovingWindow()
		im.ClearActiveID()
		if p_open != nil {
			p_open^ = false
		}
		s := string(title)
		if idx := strings.last_index(s, "###"); idx >= 0 {
			close(s[idx + 3:])
		} else {
			close(s)
		}
	}

	dl := im.GetWindowDrawList()
	im.DrawList_PushClipRect(dl, win_pos, win_pos + win_size, false)

	// 1. Maximize / Restore ("Make Window Big") button
	max_bg := max_active ? im.GetColorU32ImVec4(im.Vec4{0.18, 0.34, 0.42, 1.0}) : (max_hovered ? im.GetColorU32ImVec4(im.Vec4{0.26, 0.46, 0.58, 1.0}) : im.GetColorU32ImVec4(im.Vec4{0.20, 0.25, 0.34, 0.88}))
	im.DrawList_AddRectFilled(dl, max_min, max_max, max_bg, 2.0)
	max_icon_col := max_hovered ? im.GetColorU32ImVec4(im.Vec4{1.0, 1.0, 1.0, 1.0}) : im.GetColorU32ImVec4(im.Vec4{0.90, 0.94, 1.0, 0.95})
	draw_maximize_restore_icon(dl, max_min, max_max, is_max, max_icon_col)

	// 2. Red square Close button (distinct, high contrast red square with centered white X)
	close_bg := close_active ? im.GetColorU32ImVec4(im.Vec4{0.60, 0.10, 0.10, 1.0}) : (close_hovered ? im.GetColorU32ImVec4(im.Vec4{0.96, 0.22, 0.22, 1.0}) : im.GetColorU32ImVec4(im.Vec4{0.80, 0.16, 0.16, 0.92}))
	im.DrawList_AddRectFilled(dl, close_min, close_max, close_bg, 2.0)

	// Crisp centered white cross 'X'
	center := (close_min + close_max) * 0.5
	cross_r := title_h * 0.20
	white := im.GetColorU32ImVec4(im.Vec4{1.0, 1.0, 1.0, 1.0})
	im.DrawList_AddLine(dl, {center.x - cross_r, center.y - cross_r}, {center.x + cross_r, center.y + cross_r}, white, 2.0)
	im.DrawList_AddLine(dl, {center.x - cross_r, center.y + cross_r}, {center.x + cross_r, center.y - cross_r}, white, 2.0)

	im.DrawList_PopClipRect(dl)

	if !im.IsMouseDown(.Left) {
		if max_hovered   do widgets.tooltip_unchecked(is_max ? "Restore Window Size" : "Maximize Window")
		if close_hovered do widgets.tooltip_unchecked("Close Window")
	}

	// Allow Right-Click on a floating window's title bar to inspect its `.odin` source script
	// (only show hover tooltip when Debug Tooltips is explicitly enabled and not dragging, so normal drags never spawn tooltip OS windows!).
	if in_title_bar && is_win_hovered && (widgets.ui_debug_tooltips || im.IsMouseClicked(.Right)) && !im.IsMouseDown(.Left) {
		s := string(title)
		win_id := s
		disp := s
		if idx := strings.last_index(s, "###"); idx >= 0 {
			win_id = s[idx + 3:]
			disp = s[:idx]
		}
		orig := origin_of(win_id)
		if len(orig) > 0 {
			prev_orig := widgets.ui_origin_push(orig)
			widgets.tooltip_unchecked(strings.clone_to_cstring(disp, context.temp_allocator))
			widgets.ui_origin_pop(prev_orig)
		}
	}
}
