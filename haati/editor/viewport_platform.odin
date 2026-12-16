package editor

// Guards around imgui's multi-viewport platform windows (panels popped out
// into their own OS windows, plus the tooltips/popups that spill outside the
// main window). See window/viewports.odin for the pop-out feature itself.
//
// WHY: imgui's SDL3 backend parents every secondary OS window to another one
// (SDL_SetWindowParent: tooltips/popups to the window they belong to, panels
// to the main window). SDL_DestroyWindow destroys a window's CHILDREN too,
// behind imgui's back. When a popped panel's OS window went away (reunite,
// merge back, the temporary window used while dragging), SDL silently killed
// the tooltip/popup windows parented to it; imgui then released them from the
// GPU by window id, found nothing, and the SDL Vulkan driver kept a window
// event watch with a dangling SDL_Window pointer (plus a leaked swapchain).
// When a later window reused that address, a resize/focus event (alt-tab)
// ran the stale watch and SDL wrote through a NULL window-data pointer:
// access violation inside SDL3.dll (Windows event log, exception 0xc000041d).
//
// FIX: no SDL parent links between imgui's OS windows, so only imgui ever
// destroys them, always in its own order (renderer release, then window).
// The backend sets the parent at creation and re-applies it in UpdateWindow
// only when imgui's parent changes, so both hooks unparent after the original.

import "base:runtime"
import im "haati:external/odin-imgui"
import im_sdl "haati:external/odin-imgui/imgui_impl_sdl3"
import sdl "vendor:sdl3"
import gfx "../engine/gfx"
import input "../engine/input"
import wnd "haati:editor/window"

@(private = "file") _orig_platform_create_window:   proc "c" (vp: ^im.Viewport)
@(private = "file") _orig_platform_update_window:   proc "c" (vp: ^im.Viewport)
@(private = "file") _orig_platform_show_window:     proc "c" (vp: ^im.Viewport)
@(private = "file") _orig_renderer_create_window:   proc "c" (vp: ^im.Viewport)
@(private = "file") _orig_renderer_render_window:   proc "c" (vp: ^im.Viewport, render_arg: rawptr)
@(private = "file") _orig_renderer_swap_buffers:    proc "c" (vp: ^im.Viewport, render_arg: rawptr)
@(private = "file") _suppress_secondary_show:       bool

@(private = "file") _mixed_hz_skip_main:    bool
@(private = "file") _mixed_hz_drag_vp_id:   im.ID
@(private = "file") _last_main_present_ns:  u64

@(private = "file")
_Sec_Throttle_Slot :: struct {
	id:      im.ID,
	last_ns: u64,
	skipped: bool,
}

@(private = "file") _sec_throttle_slots: [32]_Sec_Throttle_Slot
@(private = "file") _editor_mouse_drag_active: bool
@(private = "file") _last_input_activity_ns: u64

viewport_note_user_activity :: proc() {
	_last_input_activity_ns = sdl.GetTicksNS()
}

viewport_idle_ms :: proc(now_ns: u64) -> f64 {
	if _last_input_activity_ns == 0 || now_ns <= _last_input_activity_ns {
		return 0.0
	}
	return f64(now_ns - _last_input_activity_ns) / 1_000_000.0
}

@(private = "file")
_sec_slot_for_vp :: proc "c" (vp_id: im.ID) -> ^_Sec_Throttle_Slot {
	free_idx := -1
	oldest_idx := 0
	for &s, i in _sec_throttle_slots {
		if s.id == vp_id do return &s
		if s.id == 0 && free_idx < 0 do free_idx = i
		if s.last_ns < _sec_throttle_slots[oldest_idx].last_ns do oldest_idx = i
	}
	idx := free_idx >= 0 ? free_idx : oldest_idx
	_sec_throttle_slots[idx] = {id = vp_id}
	return &_sec_throttle_slots[idx]
}

// Returns the secondary OS viewport currently being dragged or edge-resized by the user.
// NOTE: Never access im.Window fields after BgClickFlags (e.g., RootWindowDockTree, DockNode_)
// because odin-imgui expands C++ bitfields and shifts those struct offsets.
viewport_active_dragged_os_viewport :: proc "c" () -> ^im.Viewport {
	g_ctx := im.GetCurrentContext()
	if g_ctx == nil do return nil
	target_win := g_ctx.MovingWindow
	if target_win == nil && g_ctx.ActiveIdWindow != nil && g_ctx.ActiveIdWindow.ResizeBorderHeld != 0xFF {
		target_win = g_ctx.ActiveIdWindow
	}
	if target_win == nil do return nil
	vp: ^im.Viewport
	if target_win.Viewport != nil {
		vp = (^im.Viewport)(target_win.Viewport)
	} else if target_win.ViewportId != 0 {
		vp = im.FindViewportByID(target_win.ViewportId)
	}
	if vp == nil do return nil
	main_vp := im.GetMainViewport()
	if main_vp != nil && vp.ID_ == main_vp.ID_ do return nil
	return vp
}

@(private = "file")
_renderer_render_window_hook :: proc "c" (vp: ^im.Viewport, render_arg: rawptr) {
	drag_vp := viewport_active_dragged_os_viewport()
	if drag_vp != nil && vp != nil && vp.ID_ != drag_vp.ID_ {
		slot := _sec_slot_for_vp(vp.ID_)
		now_ns := sdl.GetTicksNS()
		if slot.last_ns != 0 && now_ns - slot.last_ns < 40_000_000 {
			slot.skipped = true
			return
		}
		slot.last_ns = now_ns
		slot.skipped = false
	} else if vp != nil {
		slot := _sec_slot_for_vp(vp.ID_)
		slot.last_ns = sdl.GetTicksNS()
		slot.skipped = false
		if drag_vp != nil && vp.ID_ == drag_vp.ID_ {
			context = runtime.default_context()
			if w := _viewport_sdl_window(vp); w != nil && gfx.device() != nil {
				_ = sdl.WaitForGPUSwapchain(gfx.device(), w)
			}
		}
	}
	if _orig_renderer_render_window != nil do _orig_renderer_render_window(vp, render_arg)
}

@(private = "file")
_renderer_swap_buffers_hook :: proc "c" (vp: ^im.Viewport, render_arg: rawptr) {
	if drag_vp := viewport_active_dragged_os_viewport(); drag_vp != nil && vp != nil && vp.ID_ != drag_vp.ID_ {
		slot := _sec_slot_for_vp(vp.ID_)
		if slot.skipped do return
	}
	if _orig_renderer_swap_buffers != nil do _orig_renderer_swap_buffers(vp, render_arg)
}

// Resolve the SDL_Window from a viewport's PlatformHandle (handles both SDL_WindowID
// and direct ^sdl.Window pointer conventions across ImGui SDL3 backend versions).
@(private = "file")
_viewport_sdl_window :: proc "c" (vp: ^im.Viewport) -> ^sdl.Window {
	if vp == nil || vp.PlatformHandle == nil do return nil
	raw := uintptr(vp.PlatformHandle)
	if w := sdl.GetWindowFromID(sdl.WindowID(raw)); w != nil {
		return w
	}
	// Never cast a small integer `SDL_WindowID` (e.g. closed window ID `2`) to `^sdl.Window`.
	if raw < 0x10000 do return nil
	return (^sdl.Window)(vp.PlatformHandle)
}

@(private = "file")
_unparent_viewport_window :: proc "c" (vp: ^im.Viewport) {
	w := _viewport_sdl_window(vp)
	if w != nil && sdl.GetWindowParent(w) != nil {
		_ = sdl.SetWindowParent(w, nil)
	}
}

@(private = "file")
_platform_create_window_hook :: proc "c" (vp: ^im.Viewport) {
	if _orig_platform_create_window != nil do _orig_platform_create_window(vp)
	_unparent_viewport_window(vp)
	context = runtime.default_context()
	if w := _viewport_sdl_window(vp); w != nil {
		gfx.apply_dark_window_chrome(w)
	}
}

@(private = "file")
_platform_update_window_hook :: proc "c" (vp: ^im.Viewport) {
	if _orig_platform_update_window != nil do _orig_platform_update_window(vp)
	_unparent_viewport_window(vp)
}

@(private = "file")
_platform_show_window_hook :: proc "c" (vp: ^im.Viewport) {
	if _suppress_secondary_show {
		main_vp := im.GetMainViewport()
		if main_vp == nil || vp == nil || vp.ID_ != main_vp.ID_ {
			return
		}
	}
	if _orig_platform_show_window != nil do _orig_platform_show_window(vp)
}

// Holds secondary OS pop-out windows hidden during Doppelganger Stage 1 warmup while
// keeping `im.UpdatePlatformWindows()` active every frame (preventing Dear ImGui's
// FrameCountPlatformEnded assert), then reveals all secondary windows together on Stage 2.
viewport_platform_set_suppress_secondary_show :: proc(suppress: bool) {
	if _suppress_secondary_show == suppress do return
	_suppress_secondary_show = suppress
	if !suppress && _orig_platform_show_window != nil {
		pio := im.GetPlatformIO()
		main_vp := im.GetMainViewport()
		if pio != nil && pio.Viewports.Size > 1 && pio.Viewports.Data != nil {
			vps := ([^]^im.Viewport)(pio.Viewports.Data)[:pio.Viewports.Size]
			for vp in vps {
				if vp == nil || (main_vp != nil && vp.ID_ == main_vp.ID_) do continue
				_orig_platform_show_window(vp)
			}
		}
	}
}

@(private = "file")
_renderer_create_window_hook :: proc "c" (vp: ^im.Viewport) {
	if _orig_renderer_create_window != nil do _orig_renderer_create_window(vp)
	context = runtime.default_context()
	if w := _viewport_sdl_window(vp); w != nil && gfx.device() != nil {
		mode := viewport_secondary_present_mode(gfx.device(), w)
		_ = sdl.SetGPUSwapchainParameters(gfx.device(), w, .SDR, mode)
	}
}

viewport_is_editor_sdl_window :: proc(w: ^sdl.Window) -> bool {
	if w == nil do return false
	if w == gfx.window() do return true
	pio := im.GetPlatformIO()
	if pio != nil && pio.Viewports.Size > 0 && pio.Viewports.Data != nil {
		vps := ([^]^im.Viewport)(pio.Viewports.Data)[:pio.Viewports.Size]
		for vp in vps {
			if _viewport_sdl_window(vp) == w do return true
		}
	}
	return false
}

viewport_find_by_sdl_window :: proc(w: ^sdl.Window) -> ^im.Viewport {
	if w == nil do return nil
	pio := im.GetPlatformIO()
	if pio != nil && pio.Viewports.Size > 0 && pio.Viewports.Data != nil {
		vps := ([^]^im.Viewport)(pio.Viewports.Data)[:pio.Viewports.Size]
		for vp in vps {
			if _viewport_sdl_window(vp) == w do return vp
		}
	}
	return nil
}

viewport_platform_process_sdl_event :: proc(e: ^sdl.Event) {
	if e == nil do return
	#partial switch e.type {
	case .MOUSE_MOTION, .MOUSE_BUTTON_DOWN, .MOUSE_BUTTON_UP, .MOUSE_WHEEL,
	     .KEY_DOWN, .KEY_UP, .TEXT_INPUT, .TEXT_EDITING,
	     .DROP_FILE, .DROP_TEXT, .DROP_BEGIN, .DROP_COMPLETE,
	     .GAMEPAD_AXIS_MOTION, .GAMEPAD_BUTTON_DOWN, .GAMEPAD_BUTTON_UP,
	     .WINDOW_RESIZED, .WINDOW_PIXEL_SIZE_CHANGED, .WINDOW_MOVED, .WINDOW_EXPOSED, .WINDOW_FOCUS_GAINED,
	     .WINDOW_CLOSE_REQUESTED:
		viewport_note_user_activity()
	}
	#partial switch e.type {
	case .WINDOW_FOCUS_LOST:
		// Switching between the main window and floating ImGui OS viewports emits FOCUS_LOST
		// on the old window while another editor window holds focus; suppress ClearInputMouse().
		if viewport_is_editor_sdl_window(sdl.GetKeyboardFocus()) {
			return
		}
	case .MOUSE_BUTTON_DOWN:
		// Ensure clicking a borderless secondary ImGui viewport immediately activates/focuses it
		// before ImGui processes the click, instead of one frame late after poll_events().
		if win := sdl.GetWindowFromID(e.button.windowID); win != nil && win != sdl.GetKeyboardFocus() {
			if viewport_is_editor_sdl_window(win) {
				_ = sdl.RaiseWindow(win)
			}
		}
	case .MOUSE_MOTION:
		// Drop stale window-local WM_MOUSEMOVE jitter during OS-window drags.
		if _editor_mouse_drag_active && viewport_active_dragged_os_viewport() != nil {
			return
		}
	}
	im_sdl.ProcessEvent(e)
	if e.type == .WINDOW_CLOSE_REQUESTED {
		if win := sdl.GetWindowFromID(e.window.windowID); win != nil && win != gfx.window() {
			if vp := viewport_find_by_sdl_window(win); vp != nil {
				main_vp := im.GetMainViewport()
				if main_vp == nil || vp.ID_ != main_vp.ID_ {
					vp.PlatformRequestClose = true
					wnd.notify_viewport_close_requested(vp.ID_)
				}
			}
		}
	}
}

viewport_begin_mixed_hz_frame :: proc() -> bool {
	drag_vp := viewport_active_dragged_os_viewport()
	_mixed_hz_drag_vp_id = drag_vp != nil ? drag_vp.ID_ : 0
	_mixed_hz_skip_main = false
	if drag_vp != nil {
		now_ns := sdl.GetTicksNS()
		if _last_main_present_ns != 0 && now_ns - _last_main_present_ns < 80_000_000 {
			_mixed_hz_skip_main = true
		}
	} else if viewport_any_secondary_window() {
		main_hz := viewport_main_refresh_hz()
		target_hz := viewport_target_refresh_hz()
		if target_hz > main_hz + 5.0 {
			main_interval_ns := u64(1_000_000_000.0 / f64(max(main_hz, 30.0)))
			now_ns := sdl.GetTicksNS()
			if _last_main_present_ns != 0 && now_ns - _last_main_present_ns < main_interval_ns {
				_mixed_hz_skip_main = true
			}
		}
	}
	return _mixed_hz_skip_main
}

viewport_note_main_presented :: proc() {
	_last_main_present_ns = sdl.GetTicksNS()
}

viewport_should_skip_rt_render :: proc(win_vp: ^im.Viewport, rt: ^gfx.Render_Target, w, h: i32) -> bool {
	if !_mixed_hz_skip_main || rt == nil || rt.width != w || rt.height != h || win_vp == nil {
		return false
	}
	if _mixed_hz_drag_vp_id != 0 {
		return win_vp.ID_ != _mixed_hz_drag_vp_id
	}
	main_vp := im.GetMainViewport()
	return main_vp != nil && win_vp.ID_ == main_vp.ID_
}

// True when ImGui currently hosts any secondary platform window (popped-out panel,
// dragged floating window, or spilled-over popup).
viewport_any_secondary_window :: proc() -> bool {
	pio := im.GetPlatformIO()
	return pio != nil && pio.Viewports.Size > 1
}

// True while a left-mouse drag initiated inside any editor viewport is active.
viewport_is_mouse_dragging :: proc() -> bool {
	return _editor_mouse_drag_active
}

// True when ANY editor OS window (main or popped-out secondary viewport) currently holds
// keyboard or mouse focus.
viewport_any_editor_window_has_focus :: proc() -> bool {
	return _any_editor_sdl_window_has_focus()
}

@(private = "file")
_any_editor_sdl_window_has_focus :: proc() -> bool {
	mf := sdl.GetMouseFocus()
	kf := sdl.GetKeyboardFocus()
	if mf == nil && kf == nil do return false
	main_w := gfx.window()
	if main_w != nil && (mf == main_w || kf == main_w) do return true
	pio := im.GetPlatformIO()
	if pio != nil && pio.Viewports.Size > 0 && pio.Viewports.Data != nil {
		vps := ([^]^im.Viewport)(pio.Viewports.Data)[:pio.Viewports.Size]
		for vp in vps {
			w := _viewport_sdl_window(vp)
			if w != nil && (mf == w || kf == w) do return true
		}
	}
	return false
}

// Returns the refresh rate (Hz) of the main editor window's display.
viewport_main_refresh_hz :: proc() -> f32 {
	if w := gfx.window(); w != nil {
		if did := sdl.GetDisplayForWindow(w); did != 0 {
			dm := sdl.GetDesktopDisplayMode(did)
			if dm != nil && dm.refresh_rate > 1.0 {
				return clamp(dm.refresh_rate, 30.0, 500.0)
			}
		}
	}
	return 60.0
}

// Returns the target display refresh rate (Hz) of whichever editor OS window
// currently owns drag focus or focus, falling back across active ImGui viewports or 60 Hz.
viewport_target_refresh_hz :: proc() -> f32 {
	g_ctx := im.GetCurrentContext()
	if viewport_active_dragged_os_viewport() != nil || (g_ctx != nil && (g_ctx.MovingWindow != nil || g_ctx.DragDropActive)) {
		gx, gy: f32
		_ = sdl.GetGlobalMouseState(&gx, &gy)
		if did := sdl.GetDisplayForPoint({i32(gx), i32(gy)}); did != 0 {
			dm := sdl.GetDesktopDisplayMode(did)
			if dm != nil && dm.refresh_rate > 1.0 {
				return clamp(dm.refresh_rate, 30.0, 500.0)
			}
		}
	}
	target_win := sdl.GetKeyboardFocus()
	if target_win == nil do target_win = sdl.GetMouseFocus()
	if target_win == nil do target_win = gfx.window()
	if target_win != nil {
		did := sdl.GetDisplayForWindow(target_win)
		if did != 0 {
			dm := sdl.GetDesktopDisplayMode(did)
			if dm != nil && dm.refresh_rate > 1.0 {
				return clamp(dm.refresh_rate, 30.0, 500.0)
			}
		}
	}
	pio := im.GetPlatformIO()
	if pio != nil && pio.Viewports.Size > 0 && pio.Viewports.Data != nil {
		max_hz := f32(0)
		vps := ([^]^im.Viewport)(pio.Viewports.Data)[:pio.Viewports.Size]
		for vp in vps {
			w := _viewport_sdl_window(vp)
			if w == nil do continue
			did := sdl.GetDisplayForWindow(w)
			if did == 0 do continue
			dm := sdl.GetDesktopDisplayMode(did)
			if dm != nil && dm.refresh_rate > max_hz {
				max_hz = dm.refresh_rate
			}
		}
		if max_hz > 1.0 do return clamp(max_hz, 30.0, 500.0)
	}
	return 60.0
}

viewport_main_covered_by_secondary :: proc() -> bool {
	main_w := gfx.window()
	if main_w == nil do return false
	kf := sdl.GetKeyboardFocus()
	mf := sdl.GetMouseFocus()
	if kf == main_w || mf == main_w do return false

	pio := im.GetPlatformIO()
	if pio == nil || pio.Viewports.Size <= 1 || pio.Viewports.Data == nil do return false
	main_vp := im.GetMainViewport()
	if main_vp == nil || main_vp.Size.x <= 0 || main_vp.Size.y <= 0 do return false
	vps := ([^]^im.Viewport)(pio.Viewports.Data)[:pio.Viewports.Size]
	for i in 1 ..< int(pio.Viewports.Size) {
		vp := vps[i]
		w := _viewport_sdl_window(vp)
		if vp == nil || w == nil do continue
		if kf != w && mf != w do continue
		flags := sdl.GetWindowFlags(w)
		if .MINIMIZED in flags || .HIDDEN in flags do continue
		if vp.Pos.x <= main_vp.Pos.x &&
		   vp.Pos.y <= main_vp.Pos.y &&
		   vp.Pos.x + vp.Size.x >= main_vp.Pos.x + main_vp.Size.x &&
		   vp.Pos.y + vp.Size.y >= main_vp.Pos.y + main_vp.Size.y {
			return true
		}
	}
	return false
}

// Samples the hardware OS cursor right before `im.NewFrame()` during active
// editor mouse drags so window dragging has minimal intra-frame latency inside
// the main window and never drops motion/release events when crossing into or
// out of secondary OS viewports over the desktop.
viewport_platform_sync_drag_mouse :: proc() {
	io := im.GetIO()
	if io == nil || .ViewportsEnable not_in io.ConfigFlags {
		gfx.skip_swapchain_wait_on_drag = false
		gfx.skip_swapchain_wait_secondary = false
		gfx.skip_main_swapchain = false
		return
	}
	if input.is_mouse_relative() {
		_editor_mouse_drag_active = false
		gfx.skip_swapchain_wait_on_drag = false
		gfx.skip_swapchain_wait_secondary = viewport_any_secondary_window()
		gfx.skip_main_swapchain = viewport_main_covered_by_secondary()
		return
	}

	gx, gy: f32
	btns := sdl.GetGlobalMouseState(&gx, &gy)
	left_down := .LEFT in btns

	mf := sdl.GetMouseFocus()
	kf := sdl.GetKeyboardFocus()
	any_focus := viewport_is_editor_sdl_window(mf) || viewport_is_editor_sdl_window(kf)

	mouse_pos_invalid := io.MousePos.x <= -1e30 || io.MousePos.y <= -1e30
	if any_focus && (mouse_pos_invalid || input.focus_gained() || mf != nil) {
		im.IO_AddMousePosEvent(io, gx, gy)
		if hov_vp := viewport_find_by_sdl_window(mf); hov_vp != nil && .HasMouseHoveredViewport in io.BackendFlags {
			im.IO_AddMouseViewportEvent(io, hov_vp.ID_)
		}
	}

	g_ctx := im.GetCurrentContext()
	drag_vp := viewport_active_dragged_os_viewport()
	moving_win := g_ctx != nil && g_ctx.MovingWindow != nil
	drag_drop_active := g_ctx != nil && g_ctx.DragDropActive
	active_drag := moving_win || drag_drop_active || drag_vp != nil

	if !_editor_mouse_drag_active {
		if left_down && active_drag && (any_focus || im.IsMouseDown(.Left)) {
			_editor_mouse_drag_active = true
		}
	}

	if _editor_mouse_drag_active {
		if active_drag {
			im.IO_AddMousePosEvent(io, gx, gy)
		}
		if !left_down {
			if active_drag {
				im.IO_AddMouseButtonEvent(io, 0, false)
			}
			_editor_mouse_drag_active = false
		}
	}

	if io.WantTextInput {
		kf := sdl.GetKeyboardFocus()
		if kf != nil && _any_editor_sdl_window_has_focus() && !sdl.TextInputActive(kf) {
			_ = sdl.StartTextInput(kf)
		}
	}

	has_secondary := viewport_any_secondary_window()
	gfx.set_multi_viewport_present_mode(has_secondary)
	gfx.skip_swapchain_wait_on_drag = _editor_mouse_drag_active && active_drag && has_secondary
	gfx.skip_swapchain_wait_secondary = has_secondary
	gfx.skip_main_swapchain = viewport_main_covered_by_secondary()
}

// After both imgui backends are initialized (they install the callbacks).
viewport_platform_install :: proc() {
	pio := im.GetPlatformIO()
	if pio.Platform_CreateWindow != nil && pio.Platform_CreateWindow != _platform_create_window_hook {
		_orig_platform_create_window = pio.Platform_CreateWindow
		pio.Platform_CreateWindow = _platform_create_window_hook
	}
	if pio.Platform_UpdateWindow != nil && pio.Platform_UpdateWindow != _platform_update_window_hook {
		_orig_platform_update_window = pio.Platform_UpdateWindow
		pio.Platform_UpdateWindow = _platform_update_window_hook
	}
	if pio.Platform_ShowWindow != nil && pio.Platform_ShowWindow != _platform_show_window_hook {
		_orig_platform_show_window = pio.Platform_ShowWindow
		pio.Platform_ShowWindow = _platform_show_window_hook
	}
	if pio.Renderer_CreateWindow != nil && pio.Renderer_CreateWindow != _renderer_create_window_hook {
		_orig_renderer_create_window = pio.Renderer_CreateWindow
		pio.Renderer_CreateWindow = _renderer_create_window_hook
	}
	if pio.Renderer_RenderWindow != nil && pio.Renderer_RenderWindow != _renderer_render_window_hook {
		_orig_renderer_render_window = pio.Renderer_RenderWindow
		pio.Renderer_RenderWindow = _renderer_render_window_hook
	}
	if pio.Renderer_SwapBuffers != nil && pio.Renderer_SwapBuffers != _renderer_swap_buffers_hook {
		_orig_renderer_swap_buffers = pio.Renderer_SwapBuffers
		pio.Renderer_SwapBuffers = _renderer_swap_buffers_hook
	}
}

// Present mode for the secondary OS windows. The main window's vsync paces
// the loop; a second vsynced (FIFO) swapchain can wait for another vblank on
// its own and halve the frame rate while a panel is popped out or being
// dragged. MAILBOX, else IMMEDIATE (windowed + compositor: no visible
// tearing), else VSYNC, the one mode every driver supports. Probed on the
// main window — secondary windows share the device and display path.
viewport_secondary_present_mode :: proc "contextless" (device: ^sdl.GPUDevice, main_window: ^sdl.Window) -> sdl.GPUPresentMode {
	if device == nil || main_window == nil do return .VSYNC
	if sdl.WindowSupportsGPUPresentMode(device, main_window, .MAILBOX) do return .MAILBOX
	if sdl.WindowSupportsGPUPresentMode(device, main_window, .IMMEDIATE) do return .IMMEDIATE
	return .VSYNC
}
