// Window, event pump, and frame timing on SDL3. Input state lives in the
// engine/input package — poll_events feeds it events, call sites read it
// through `import "engine/input"` and never touch SDL directly.
//
// gfx never imports engine: it knows nothing about assets, scenes, or
// components. See docs/SDL3Renderer.md.
package gfx

import "core:strings"
import sdl "vendor:sdl3"
import "../input"

_platform: struct {
	window:         ^sdl.Window,
	quit_requested: bool,
	perf_freq:      f64,
	last_counter:   u64,
	delta:          f32,
	elapsed:        f64,
}

// Creates the SDL window (hidden when show=false so the caller can apply
// saved geometry first, then show_window). GPU device setup lives in
// init() in gfx.odin, which calls this.
_platform_init :: proc(title: cstring, width, height: i32, show := true, app_id: cstring = "com.haati.editor", fullscreen := false, borderless := false) -> bool {
	_ = sdl.SetHint("SDL_APP_ID", app_id != nil && app_id != "" ? app_id : "com.haati.editor")
	if !sdl.Init({.VIDEO, .GAMEPAD}) {
		if !sdl.Init({.VIDEO}) {
			return false
		}
	}
	// The click that gives the window focus is delivered as a click too, as
	// a game expects (macOS swallows it by default).
	_ = sdl.SetHint(sdl.HINT_MOUSE_FOCUS_CLICKTHROUGH, "1")
	_ = sdl.SetHint(sdl.HINT_WINDOW_ACTIVATE_WHEN_RAISED, "1")
	flags := sdl.WindowFlags{.RESIZABLE, .HIGH_PIXEL_DENSITY}
	if !show do flags += {.HIDDEN}
	if fullscreen do flags += {.FULLSCREEN}
	if borderless do flags += {.BORDERLESS}
	_platform.window = sdl.CreateWindow(title, width, height, flags)
	if _platform.window == nil {
		sdl.Quit()
		return false
	}
	_apply_native_dark_window_chrome(_platform.window)
	input.attach_window(_platform.window)
	_platform.perf_freq = f64(sdl.GetPerformanceFrequency())
	_platform.last_counter = sdl.GetPerformanceCounter()
	return true
}

_platform_shutdown :: proc() {
	_cleanup_native_dark_window_chrome()
	if _platform.window != nil {
		sdl.DestroyWindow(_platform.window)
		_platform.window = nil
	}
	sdl.Quit()
}

// Escape hatch for the editor's imgui platform backend init.
window :: proc() -> ^sdl.Window {
	return _platform.window
}

// Applies native dark titlebar/caption/erase-brush chrome to secondary OS windows (e.g. ImGui multi-viewports).
apply_dark_window_chrome :: proc(w: ^sdl.Window) {
	_apply_native_dark_window_chrome(w)
}

show_window :: proc() {
	sdl.ShowWindow(_platform.window)
	// ShowWindow maps the window but doesn't activate the app (macOS): a
	// window created HIDDEN (editor: saved geometry applies before first
	// present) would start behind everything. RaiseWindow activates + focuses.
	_ = sdl.RaiseWindow(_platform.window)
}

// Drains the SDL event queue once per frame: updates the input snapshot and
// forwards every event to event_cb (the editor passes imgui's ProcessEvent).
poll_events :: proc(event_cb: proc(e: ^sdl.Event) = nil) {
	input.frame_reset()
	ws := window_size()
	ps := pixel_size()
	input.default_viewport_dpi({f32(ws.x), f32(ws.y)}, {f32(ps.x), f32(ps.y)})
	e: sdl.Event
	main_id := sdl.GetWindowID(_platform.window)
	for sdl.PollEvent(&e) {
		if event_cb != nil && !(input.is_mouse_relative() && e.type == .MOUSE_MOTION) {
			event_cb(&e)
		}
		#partial switch e.type {
		case .QUIT:
			_platform.quit_requested = true
		case .WINDOW_CLOSE_REQUESTED:
			// Only the main window quits. Secondary OS windows (editor panels
			// popped out as imgui viewports) are closed by the imgui backend,
			// which reads the same event — closing one must not end the app.
			if e.window.windowID == main_id do _platform.quit_requested = true
		case:
			input.apply_event(&e)
		}
	}
	input.frame_events_done()
}

quit_requested :: proc() -> bool {
	return _platform.quit_requested
}

clear_quit_request :: proc() {
	_platform.quit_requested = false
}

set_fullscreen :: proc(enabled: bool) {
	if _platform.window != nil {
		_ = sdl.SetWindowFullscreen(_platform.window, enabled)
	}
}

is_fullscreen :: proc() -> bool {
	if _platform.window == nil do return false
	return .FULLSCREEN in sdl.GetWindowFlags(_platform.window)
}

set_borderless :: proc(enabled: bool) {
	if _platform.window != nil {
		_ = sdl.SetWindowBordered(_platform.window, !enabled)
	}
}

// Sets the OS window/taskbar icon from tightly-packed RGBA8 pixel data.
set_window_icon_rgba :: proc(pixels: [^]u8, width, height: i32) -> bool {
	if _platform.window == nil || pixels == nil || width <= 0 || height <= 0 do return false
	surface := sdl.CreateSurfaceFrom(width, height, .RGBA32, pixels, width * 4)
	if surface == nil do return false
	defer sdl.DestroySurface(surface)
	return bool(sdl.SetWindowIcon(_platform.window, surface))
}

// Returns the OS-sanctioned per-application writable user data directory
// (AppData/Roaming on Windows, ~/Library/Application Support on macOS, ~/.local/share on Linux).
pref_dir :: proc(org, app: string, allocator := context.temp_allocator) -> (path: string, ok: bool) {
	o := len(org) > 0 ? org : "Haati"
	a := len(app) > 0 ? app : "HaatiApp"
	c_org := strings.clone_to_cstring(o, context.temp_allocator)
	c_app := strings.clone_to_cstring(a, context.temp_allocator)
	raw := sdl.GetPrefPath(c_org, c_app)
	if raw == nil do return "", false
	defer sdl.free(rawptr(raw))
	norm, _ := strings.replace_all(string(cstring(raw)), "\\", "/", context.temp_allocator)
	norm = strings.trim_right(norm, "/")
	res, err := strings.clone(norm, allocator)
	return res, err == nil && len(res) > 0
}

set_window_size :: proc(width, height: i32) {
	if _platform.window != nil && width > 64 && height > 64 {
		_ = sdl.SetWindowSize(_platform.window, width, height)
	}
}

request_quit :: proc() {
	_platform.quit_requested = true
}

// Computes the frame's dt (called from frame_begin in gfx.odin). Frame pacing
// itself comes from swapchain vsync — there is no SetTargetFPS equivalent;
// dt-based logic handles 120Hz fine.
_platform_frame_tick :: proc() {
	now := sdl.GetPerformanceCounter()
	if _platform.perf_freq <= 0 {
		_platform.delta = 0
		_platform.last_counter = now
		return
	}
	dt := f32(f64(now - _platform.last_counter) / _platform.perf_freq)
	_platform.last_counter = now
	if dt < 0 do dt = 0
	// Clamp huge gaps (debugger pause, window drag) so dt-driven logic
	// doesn't explode.
	if dt > 0.25 do dt = 0.25
	_platform.delta = dt
	_platform.elapsed += f64(_platform.delta)
}

delta_time :: proc() -> f32 {
	return _platform.delta
}

elapsed_time :: proc() -> f32 {
	return f32(_platform.elapsed)
}

window_size :: proc() -> [2]i32 {
	w, h: i32
	sdl.GetWindowSize(_platform.window, &w, &h)
	return {w, h}
}

// Framebuffer pixels (differs from window_size on HiDPI).
pixel_size :: proc() -> [2]i32 {
	w, h: i32
	sdl.GetWindowSizeInPixels(_platform.window, &w, &h)
	return {w, h}
}

is_wayland_video_driver :: proc() -> bool {
	drv := sdl.GetCurrentVideoDriver()
	return drv != nil && string(drv) == "wayland"
}

window_position :: proc() -> [2]i32 {
	if is_wayland_video_driver() do return {0, 0}
	x, y: i32
	if !sdl.GetWindowPosition(_platform.window, &x, &y) do return {0, 0}
	return {x, y}
}

set_window_geometry :: proc(x, y, w, h: i32) {
	sdl.SetWindowSize(_platform.window, w, h)
	if !is_wayland_video_driver() {
		sdl.SetWindowPosition(_platform.window, x, y)
	}
}

maximize_window :: proc() {
	if _platform.window != nil {
		sdl.MaximizeWindow(_platform.window)
	}
}

// Usable bounds (excluding menu bar/dock) of the display the window is on.
display_usable_bounds :: proc() -> (x, y, w, h: i32) {
	display := sdl.GetDisplayForWindow(_platform.window)
	rect: sdl.Rect
	if sdl.GetDisplayUsableBounds(display, &rect) {
		return rect.x, rect.y, rect.w, rect.h
	}
	return 0, 0, 1280, 800
}
