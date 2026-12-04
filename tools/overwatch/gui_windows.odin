#+build windows
package overwatch_app

// =============================================================================
// Overwatch V2 — Modular Toggleable Win32 GDI Telemetry Cockpit (0% GPU Usage!)
// =============================================================================
// Renders a sleek Antigravity-styled dark telemetry monitor at 15 Hz on a Win32
// timer while polling lock-free SHM every 16 ms and out-of-process hardware
// counters (CPU / Threads / GPU / RAM / VRAM) on a 2 Hz background thread.
//
// Features:
//   - Zero GPU contention (pure double-buffered Win32 GDI) — survives GPU hangs!
//   - Live Bottleneck Classifier badge (BALANCED / MAIN-THREAD / GPU / VRAM / WORKERS)
//   - Clickable, persisted Toggle Chip Bar: [Frame] [CPU] [Threads] [GPU] [RAM/VRAM] [Events]
//   - Disabling a card collapses its space cleanly AND skips its OS counter polling!
//   - [Pin] Always-on-Top toggle, [Pause] Freeze-Frame inspection, [+Mark], [Report], [Stop]

import "base:runtime"
import "core:fmt"
import "core:slice"
import win32 "core:sys/windows"
import ow "haati:engine/overwatch_ipc"

foreign import gdi32 "system:Gdi32.lib"
foreign import shell32 "system:Shell32.lib"
foreign import user32 "system:User32.lib"

@(default_calling_convention = "system")
foreign gdi32 {
	SetTextColor       :: proc(hdc: win32.HDC, color: win32.COLORREF) -> win32.COLORREF ---
	CreateFontW        :: proc(cHeight, cWidth, cEscapement, cOrientation, cWeight: win32.INT, bItalic, bUnderline, bStrikeOut, iCharSet, iOutPrecision, iClipPrecision, iQuality, iPitchAndFamily: win32.DWORD, pszFaceName: win32.LPCWSTR) -> win32.HFONT ---
	MoveToEx           :: proc(hdc: win32.HDC, x, y: win32.INT, lppt: ^win32.POINT) -> win32.BOOL ---
	LineTo             :: proc(hdc: win32.HDC, x, y: win32.INT) -> win32.BOOL ---
	CreatePen          :: proc(iStyle, cWidth: win32.INT, color: win32.COLORREF) -> win32.HPEN ---
	RoundRect          :: proc(hdc: win32.HDC, left, top, right, bottom, width, height: win32.INT) -> win32.BOOL ---
}

@(default_calling_convention = "system")
foreign shell32 {
	@(link_name = "ShellExecuteW")
	_sh32_ShellExecuteW :: proc(
		hwnd:         win32.HWND,
		lpOperation:  win32.LPCWSTR,
		lpFile:       win32.LPCWSTR,
		lpParameters: win32.LPCWSTR,
		lpDirectory:  win32.LPCWSTR,
		nShowCmd:     win32.INT,
	) -> win32.HINSTANCE ---
}

@(default_calling_convention = "system")
foreign user32 {
	@(link_name = "GetKeyState")
	_u32_GetKeyState :: proc(nVirtKey: win32.INT) -> i16 ---
}

OW_BK_TRANSPARENT  :: 1
OW_DT_LEFT         :: 0x00000000
OW_DT_CENTER       :: 0x00000001
OW_DT_RIGHT        :: 0x00000002
OW_DT_VCENTER      :: 0x00000004
OW_DT_SINGLELINE   :: 0x00000020
OW_DT_NOPREFIX     :: 0x00000800
OW_DT_END_ELLIPSIS :: 0x00008000

OW_WM_KEYDOWN      :: win32.UINT(0x0100)
OW_WM_MOUSEMOVE    :: win32.UINT(0x0200)
OW_WM_MOUSEWHEEL   :: win32.UINT(0x020A)
OW_MK_CONTROL      :: uintptr(0x0008)
OW_VK_CONTROL      :: win32.INT(0x11)
OW_VK_ESCAPE       :: uintptr(0x1B)

@(private = "package") _font_ui:      win32.HFONT
@(private = "package") _font_bold:    win32.HFONT
@(private = "package") _font_mono:    win32.HFONT
@(private = "file")    _font_small:   win32.HFONT
@(private = "file")    _font_badge:   win32.HFONT

@(private = "file") _ow_hwnd:        win32.HWND
@(private = "file") _ow_cls_reg:     bool
@(private = "file") _ow_fonts_ok:    bool
@(private = "file") _ow_fonts_zoom:  f32 = 1.0

// Hit-test rectangles & interactive hover/inspect state updated on every paint
@(private = "file") _btn_pin:           win32.RECT
@(private = "file") _btn_pause:         win32.RECT
@(private = "file") _btn_mark:          win32.RECT
@(private = "file") _btn_report:        win32.RECT
@(private = "file") _btn_stop:          win32.RECT
@(private = "file") _btn_close_inspect: win32.RECT
@(private = "file") _toggle_rects:      [6]win32.RECT

@(private = "file") _mouse_x:           i32 = -1
@(private = "file") _mouse_y:           i32 = -1
@(private = "file") _timeline_scroll:   int = 0 // 0 = newest at top; >0 = scrolled older

// Sparkline bar hit-testing (Card 1)
@(private = "file") _plot_hit_rc:       win32.RECT
@(private = "file") _bar_hit_count:     int
@(private = "file") _bar_hit_x0:        [SPARKLINE_CAP]i32
@(private = "file") _bar_hit_x1:        [SPARKLINE_CAP]i32
@(private = "file") _bar_hit_samples:   [SPARKLINE_CAP]ow.Overwatch_Frame_Sample

// Timeline row hit-testing (Card 6)
MAX_VISIBLE_EVENT_ROWS :: 64
@(private = "file") _timeline_hit_rc:   win32.RECT
@(private = "file") _row_hit_count:     int
@(private = "file") _row_hit_rects:     [MAX_VISIBLE_EVENT_ROWS]win32.RECT
@(private = "file") _row_hit_ev_idx:    [MAX_VISIBLE_EVENT_ROWS]int

// Clicked spike / culprit inspection state
@(private = "file")
_Inspected_Culprit :: struct {
	active:       bool,
	frame_number: u64,
	has_sample:   bool,
	sample:       ow.Overwatch_Frame_Sample,
	has_event:    bool,
	event:        ow.Overwatch_Event,
	trigger_buf:  [224]u8,
	trigger_len:  int,
}
@(private = "file") _inspected: _Inspected_Culprit

// Complete frozen snapshot used when user clicks `[Pause]` so ALL graphs, counters,
// spike totals, AND the culprit/event timeline freeze cleanly while background recording continues!
@(private = "file")
_Paused_View :: struct {
	valid:                  bool,
	latest_frame:           ow.Overwatch_Frame_Sample,
	sparkline_ms:           [SPARKLINE_CAP]f32,
	sparkline_flags:        [SPARKLINE_CAP]u8,
	sparkline_samples:      [SPARKLINE_CAP]ow.Overwatch_Frame_Sample,
	sparkline_head:         int,
	sparkline_count:        int,
	total_spikes:           u32,
	severe_spikes:          u32,
	max_dt_ms:              f32,
	last_phase:             ow.Overwatch_Phase,
	last_scene:             [96]u8,
	last_selected:          [96]u8,
	sysmon:                 Sysmon_Snapshot,
	peak_engine_cpu_pct:    f32,
	peak_main_thread_pct:   f32,
	peak_engine_gpu_pct:    f32,
	peak_vram_ded_mb:       f32,
	worker_count:           u32,
	frame_jobs:             u32,
	total_jobs:             u64,
	total_steals:           u64,
	main_assist:            u64,
	worker_jobs:            [64]u64,
	events_snapshot:        [dynamic]ow.Overwatch_Event,
	spike_samples_snapshot: [dynamic]ow.Overwatch_Frame_Sample,
	top_spikes_snapshot:    [dynamic]ow.Overwatch_Frame_Sample,
}

@(private = "file") _paused_view: _Paused_View

@(private = "file")
_pt_in_rect :: #force_inline proc "contextless" (mx, my: i32, rc: win32.RECT) -> bool {
	return rc.right > rc.left && rc.bottom > rc.top && mx >= rc.left && mx <= rc.right && my >= rc.top && my <= rc.bottom
}

@(private = "file")
_scale_px :: #force_inline proc "contextless" (px: i32, zoom: f32) -> i32 {
	return max(i32(f32(px) * zoom + 0.5), 1)
}

@(private = "file")
_ensure_gui_resources :: proc() -> cstring16 {
	gdi_ensure_fonts()
	hinst := win32.HANDLE(win32.GetModuleHandleW(nil))
	cls_name: cstring16 = "HaatiOverwatchWndClass"
	if !_ow_cls_reg {
		wc: win32.WNDCLASSEXW
		wc.cbSize        = size_of(win32.WNDCLASSEXW)
		wc.style         = win32.CS_HREDRAW | win32.CS_VREDRAW
		wc.lpfnWndProc   = _ow_wnd_proc
		wc.hInstance     = win32.HINSTANCE(hinst)
		wc.hCursor       = win32.LoadCursorA(nil, win32.IDC_ARROW)
		wc.lpszClassName = cls_name
		win32.RegisterClassExW(&wc)
		_ow_cls_reg = true
	}
	return cls_name
}

gdi_rebuild_fonts :: proc(zoom_in: f32) {
	z := clamp(zoom_in, 0.75, 1.75)
	if _ow_fonts_ok && abs(z - _ow_fonts_zoom) < 0.01 {
		return
	}
	if _ow_fonts_ok {
		if _font_ui    != nil do win32.DeleteObject(win32.HGDIOBJ(_font_ui))
		if _font_bold  != nil do win32.DeleteObject(win32.HGDIOBJ(_font_bold))
		if _font_mono  != nil do win32.DeleteObject(win32.HGDIOBJ(_font_mono))
		if _font_small != nil do win32.DeleteObject(win32.HGDIOBJ(_font_small))
		if _font_badge != nil do win32.DeleteObject(win32.HGDIOBJ(_font_badge))
	}
	_font_ui    = CreateFontW(-win32.INT(_scale_px(13, z)), 0, 0, 0, 400, 0, 0, 0, 1, 0, 0, 5, 0, win32.L("Segoe UI"))
	_font_bold  = CreateFontW(-win32.INT(_scale_px(14, z)), 0, 0, 0, 700, 0, 0, 0, 1, 0, 0, 5, 0, win32.L("Segoe UI"))
	_font_mono  = CreateFontW(-win32.INT(_scale_px(12, z)), 0, 0, 0, 400, 0, 0, 0, 1, 0, 0, 5, 0, win32.L("Consolas"))
	_font_small = CreateFontW(-win32.INT(_scale_px(11, z)), 0, 0, 0, 400, 0, 0, 0, 1, 0, 0, 5, 0, win32.L("Consolas"))
	_font_badge = CreateFontW(-win32.INT(_scale_px(11, z)), 0, 0, 0, 700, 0, 0, 0, 1, 0, 0, 5, 0, win32.L("Segoe UI"))
	_ow_fonts_ok   = true
	_ow_fonts_zoom = z
}

gdi_ensure_fonts :: proc() {
	z := g_session.ui_cfg.ui_zoom
	if z < 0.75 || z > 1.75 do z = 1.0
	gdi_rebuild_fonts(z)
}

@(private = "package")
_rgb :: #force_inline proc "contextless" (r, g, b: u8) -> win32.COLORREF {
	return win32.COLORREF(u32(r) | (u32(g) << 8) | (u32(b) << 16))
}

@(private = "package")
_fill_rect :: proc(hdc: win32.HDC, rc: win32.RECT, col: win32.COLORREF) {
	if rc.right <= rc.left || rc.bottom <= rc.top do return
	rc_mut := rc
	br := win32.CreateSolidBrush(col)
	win32.FillRect(hdc, &rc_mut, br)
	win32.DeleteObject(win32.HGDIOBJ(br))
}

@(private = "file")
_fill_round_rect :: proc(hdc: win32.HDC, rc: win32.RECT, radius: i32, fill_col, border_col: win32.COLORREF) {
	if rc.right <= rc.left || rc.bottom <= rc.top do return
	br := win32.CreateSolidBrush(fill_col)
	pn := CreatePen(0, 1, border_col)
	old_b := win32.SelectObject(hdc, win32.HGDIOBJ(br))
	old_p := win32.SelectObject(hdc, win32.HGDIOBJ(pn))
	RoundRect(hdc, rc.left, rc.top, rc.right, rc.bottom, radius, radius)
	win32.SelectObject(hdc, old_b)
	win32.SelectObject(hdc, old_p)
	win32.DeleteObject(win32.HGDIOBJ(br))
	win32.DeleteObject(win32.HGDIOBJ(pn))
}

@(private = "package")
_draw_text :: proc(hdc: win32.HDC, x, y: i32, s: string, col: win32.COLORREF, font: win32.HFONT) {
	if s == "" do return
	old := win32.SelectObject(hdc, win32.HGDIOBJ(font))
	SetTextColor(hdc, col)
	ws := win32.utf8_to_wstring(s, context.temp_allocator)
	rc := win32.RECT{x, y, x + 900, y + 24}
	win32.DrawTextW(hdc, cstring16(ws), -1, &rc, win32.DrawTextFormat(OW_DT_LEFT | OW_DT_SINGLELINE | OW_DT_NOPREFIX))
	win32.SelectObject(hdc, old)
}

@(private = "file")
_draw_text_rect :: proc(hdc: win32.HDC, rc: win32.RECT, s: string, col: win32.COLORREF, font: win32.HFONT, align_flags: u32 = OW_DT_LEFT) {
	if s == "" || rc.right <= rc.left || rc.bottom <= rc.top do return
	old := win32.SelectObject(hdc, win32.HGDIOBJ(font))
	SetTextColor(hdc, col)
	ws := win32.utf8_to_wstring(s, context.temp_allocator)
	rc_m := rc
	win32.DrawTextW(hdc, cstring16(ws), -1, &rc_m, win32.DrawTextFormat(align_flags | OW_DT_VCENTER | OW_DT_SINGLELINE | OW_DT_NOPREFIX | OW_DT_END_ELLIPSIS))
	win32.SelectObject(hdc, old)
}

@(private = "file")
_draw_hline :: proc(hdc: win32.HDC, x0, x1, y: i32, col: win32.COLORREF) {
	if x1 <= x0 do return
	pn := CreatePen(0, 1, col)
	old := win32.SelectObject(hdc, win32.HGDIOBJ(pn))
	MoveToEx(hdc, x0, y, nil)
	LineTo(hdc, x1, y)
	win32.SelectObject(hdc, old)
	win32.DeleteObject(win32.HGDIOBJ(pn))
}

@(private = "file")
_apply_window_topmost :: proc(hwnd: win32.HWND, topmost: bool) {
	if hwnd == nil do return
	insert_after := topmost ? win32.HWND_TOPMOST : transmute(win32.HWND)int(-2) // HWND_NOTOPMOST
	win32.SetWindowPos(hwnd, insert_after, 0, 0, 0, 0, win32.SWP_NOMOVE | win32.SWP_NOSIZE | win32.SWP_NOACTIVATE)
}

overwatch_gui_is_open :: proc() -> bool {
	return _ow_hwnd != nil && bool(win32.IsWindow(_ow_hwnd))
}

overwatch_gui_open_window :: proc(s: ^Recorder_Session) -> bool {
	if overwatch_gui_is_open() {
		win32.ShowWindow(_ow_hwnd, win32.SW_SHOWNOACTIVATE)
		win32.ShowWindow(_ow_hwnd, win32.SW_SHOW)
		_apply_window_topmost(_ow_hwnd, s.ui_cfg.always_on_top)
		win32.UpdateWindow(_ow_hwnd)
		return true
	}
	cls_name := _ensure_gui_resources()
	hinst := win32.HANDLE(win32.GetModuleHandleW(nil))
	ex_style: win32.DWORD = s.ui_cfg.always_on_top ? win32.WS_EX_TOPMOST : 0
	hwnd := win32.CreateWindowExW(
		ex_style,
		cls_name,
		"Haati Overwatch V2 — Out-of-Process Telemetry Cockpit",
		win32.WS_OVERLAPPEDWINDOW | win32.WS_VISIBLE,
		60, 60, 690, 660,
		nil, nil, win32.HINSTANCE(hinst), nil,
	)
	if hwnd == nil do return false
	_ow_hwnd = hwnd
	// Double ShowWindow defeats Guardian's inherited STARTUPINFO SW_HIDE without stealing focus.
	win32.ShowWindow(hwnd, win32.SW_SHOWNOACTIVATE)
	win32.ShowWindow(hwnd, win32.SW_SHOWNOACTIVATE)
	_apply_window_topmost(hwnd, s.ui_cfg.always_on_top)
	win32.UpdateWindow(hwnd)
	win32.SetTimer(hwnd, 1, 16, nil)  // 60 Hz lock-free SHM drain
	win32.SetTimer(hwnd, 2, 66, nil)  // 15 Hz zero-GPU GDI repaint
	return true
}

overwatch_gui_invalidate :: proc() {
	if overwatch_gui_is_open() {
		win32.InvalidateRect(_ow_hwnd, nil, false)
	}
}

overwatch_gui_close_window :: proc() {
	if _ow_hwnd != nil && bool(win32.IsWindow(_ow_hwnd)) {
		win32.DestroyWindow(_ow_hwnd)
	}
	_ow_hwnd = nil
}

run_overwatch_gui :: proc(s: ^Recorder_Session) {
	if !overwatch_gui_open_window(s) do return

	msg: win32.MSG
	for win32.GetMessageW(&msg, nil, 0, 0) > 0 {
		win32.TranslateMessage(&msg)
		win32.DispatchMessageW(&msg)
		free_all(context.temp_allocator)
	}
}

@(private = "file")
_clear_paused_view :: proc() {
	delete(_paused_view.events_snapshot)
	delete(_paused_view.spike_samples_snapshot)
	delete(_paused_view.top_spikes_snapshot)
	_paused_view = {}
}

@(private = "file")
_capture_paused_view :: proc(s: ^Recorder_Session) {
	_clear_paused_view()
	_paused_view = _Paused_View{
		valid                  = true,
		latest_frame           = s.latest_frame,
		sparkline_ms           = s.sparkline_ms,
		sparkline_flags        = s.sparkline_flags,
		sparkline_samples      = s.sparkline_samples,
		sparkline_head         = s.sparkline_head,
		sparkline_count        = s.sparkline_count,
		total_spikes           = s.total_spikes,
		severe_spikes          = s.severe_spikes,
		max_dt_ms              = s.max_dt_ms,
		last_phase             = s.last_phase,
		sysmon                 = s.sysmon,
		peak_engine_cpu_pct    = s.peak_engine_cpu_pct,
		peak_main_thread_pct   = s.peak_main_thread_pct,
		peak_engine_gpu_pct    = s.peak_engine_gpu_pct,
		peak_vram_ded_mb       = s.peak_vram_ded_mb,
		worker_count           = s.worker_count,
		frame_jobs             = s.frame_jobs,
		total_jobs             = s.total_jobs,
		total_steals           = s.total_steals,
		main_assist            = s.main_assist_jobs,
		worker_jobs            = s.worker_jobs,
		events_snapshot        = slice.clone_to_dynamic(s.events_log[:]),
		spike_samples_snapshot = slice.clone_to_dynamic(s.spike_samples[:]),
		top_spikes_snapshot    = slice.clone_to_dynamic(s.top_spikes[:]),
	}
	ow.write_fixed_str(_paused_view.last_scene[:], s.last_scene)
	ow.write_fixed_str(_paused_view.last_selected[:], s.last_selected)
}

@(private = "file")
_lookup_sample_for_frame :: proc(s: ^Recorder_Session, use_p: bool, frame_num: u64) -> (ow.Overwatch_Frame_Sample, bool) {
	if frame_num == 0 do return {}, false
	sp_samples := use_p ? _paused_view.sparkline_samples[:] : s.sparkline_samples[:]
	sp_cnt     := use_p ? _paused_view.sparkline_count : s.sparkline_count
	sp_hd      := use_p ? _paused_view.sparkline_head : s.sparkline_head
	for i in 0 ..< sp_cnt {
		idx := (sp_hd - 1 - i + SPARKLINE_CAP) % SPARKLINE_CAP
		if sp_samples[idx].frame_number == frame_num {
			return sp_samples[idx], true
		}
	}
	spikes := use_p ? _paused_view.spike_samples_snapshot[:] : s.spike_samples[:]
	for i := len(spikes) - 1; i >= 0; i -= 1 {
		if spikes[i].frame_number == frame_num {
			return spikes[i], true
		}
	}
	tops := use_p ? _paused_view.top_spikes_snapshot[:] : s.top_spikes[:]
	for sp in tops {
		if sp.frame_number == frame_num {
			return sp, true
		}
	}
	return {}, false
}

@(private = "file")
_find_matching_event_for_frame :: proc(ev_list: []ow.Overwatch_Event, frame_num: u64, prefer_spike: bool) -> int {
	if len(ev_list) == 0 || frame_num == 0 do return -1
	// 1. Exact frame match (preferring .Frame_Spike if multiple events share a frame)
	exact_any := -1
	for ei := len(ev_list) - 1; ei >= 0; ei -= 1 {
		if ev_list[ei].frame_number == frame_num {
			if ev_list[ei].kind == .Frame_Spike {
				return ei
			}
			if exact_any < 0 do exact_any = ei
		}
	}
	if exact_any >= 0 do return exact_any

	// 2. Nearest spike within ±3 frames (spike event emission can land on frame N or N+1)
	if prefer_spike {
		best_idx  := -1
		best_diff := u64(4)
		for ei := len(ev_list) - 1; ei >= 0; ei -= 1 {
			if ev_list[ei].kind != .Frame_Spike do continue
			fn := ev_list[ei].frame_number
			diff := fn >= frame_num ? (fn - frame_num) : (frame_num - fn)
			if diff < best_diff {
				best_diff = diff
				best_idx  = ei
			}
		}
		if best_idx >= 0 do return best_idx
	}

	// 3. Nearest preceding event at or before `frame_num`
	for ei := len(ev_list) - 1; ei >= 0; ei -= 1 {
		if ev_list[ei].frame_number <= frame_num {
			return ei
		}
	}
	return -1
}

@(private = "file")
_fill_preceding_trigger :: proc(ins: ^_Inspected_Culprit, ev_list: []ow.Overwatch_Event, frame_num: u64, elapsed_ms: f64) {
	ins.trigger_len = 0
	for ei := len(ev_list) - 1; ei >= 0; ei -= 1 {
		ev := ev_list[ei]
		if ev.frame_number > frame_num do continue
		if ev.kind == .Frame_Spike || ev.kind == .Session_Lifecycle do continue
		dt_s := max((elapsed_ms - ev.elapsed_ms) / 1000.0, 0.0)
		det  := ow.read_fixed_str(ev.detail[:])
		msg  := fmt.tprintf("%.2fs after [%s] %s", dt_s, ow.event_kind_name(ev.kind), det)
		ow.write_fixed_str(ins.trigger_buf[:], msg)
		ins.trigger_len = min(len(msg), len(ins.trigger_buf) - 1)
		return
	}
	msg := "No recent user UI/selection action immediately prior"
	ow.write_fixed_str(ins.trigger_buf[:], msg)
	ins.trigger_len = len(msg)
}

@(private = "file")
_inspect_from_bar :: proc(s: ^Recorder_Session, bar_idx: int) {
	if bar_idx < 0 || bar_idx >= _bar_hit_count do return
	use_p   := s.paused_display && _paused_view.valid
	ev_list := use_p ? _paused_view.events_snapshot[:] : s.events_log[:]
	smp     := _bar_hit_samples[bar_idx]
	ins := _Inspected_Culprit{
		active       = true,
		frame_number = smp.frame_number,
		has_sample   = smp.frame_number > 0,
		sample       = smp,
	}
	ev_idx := _find_matching_event_for_frame(ev_list, smp.frame_number, (smp.flags & ow.OW_FLAG_SPIKE_WARN) != 0)
	if ev_idx >= 0 && ev_idx < len(ev_list) {
		ins.has_event = true
		ins.event     = ev_list[ev_idx]
	}
	_fill_preceding_trigger(&ins, ev_list, smp.frame_number, smp.elapsed_ms)
	_inspected = ins
}

@(private = "file")
_inspect_from_event :: proc(s: ^Recorder_Session, ev_idx: int) {
	use_p   := s.paused_display && _paused_view.valid
	ev_list := use_p ? _paused_view.events_snapshot[:] : s.events_log[:]
	if ev_idx < 0 || ev_idx >= len(ev_list) do return
	ev := ev_list[ev_idx]
	ins := _Inspected_Culprit{
		active       = true,
		frame_number = ev.frame_number,
		has_event    = true,
		event        = ev,
	}
	if smp, ok := _lookup_sample_for_frame(s, use_p, ev.frame_number); ok {
		ins.has_sample = true
		ins.sample     = smp
	}
	_fill_preceding_trigger(&ins, ev_list[:ev_idx], ev.frame_number, ev.elapsed_ms)
	_inspected = ins
}

@(private = "file")
_find_hovered_bar_idx :: proc(mx, my: i32) -> int {
	if _bar_hit_count <= 0 || !_pt_in_rect(mx, my, _plot_hit_rc) do return -1
	exact_i := -1
	for i in 0 ..< _bar_hit_count {
		if mx >= _bar_hit_x0[i] && mx <= _bar_hit_x1[i] {
			exact_i = i
			break
		}
	}
	// Magnetic snap (±4 px) toward spike bars so narrow 2px spikes are effortless to hover!
	best_spike_i  := -1
	best_spike_ms := f32(0)
	for i in 0 ..< _bar_hit_count {
		smp := _bar_hit_samples[i]
		if (smp.flags & ow.OW_FLAG_SPIKE_WARN) == 0 do continue
		cx := (_bar_hit_x0[i] + _bar_hit_x1[i]) / 2
		if abs(mx - cx) <= 4 && smp.dt_ms > best_spike_ms {
			best_spike_ms = smp.dt_ms
			best_spike_i  = i
		}
	}
	if best_spike_i >= 0 {
		if exact_i < 0 || (_bar_hit_samples[exact_i].flags & ow.OW_FLAG_SPIKE_WARN) == 0 {
			return best_spike_i
		}
	}
	return exact_i
}

@(private = "file")
_find_hovered_row_ev_idx :: proc(mx, my: i32) -> int {
	if _row_hit_count <= 0 || !_pt_in_rect(mx, my, _timeline_hit_rc) do return -1
	for i in 0 ..< _row_hit_count {
		if _pt_in_rect(mx, my, _row_hit_rects[i]) {
			return _row_hit_ev_idx[i]
		}
	}
	return -1
}

@(private = "file")
_open_report_external :: proc(s: ^Recorder_Session) {
	if s.md_latest_path == "" do return
	ws := win32.utf8_to_wstring(s.md_latest_path, context.temp_allocator)
	_ = _sh32_ShellExecuteW(_ow_hwnd, win32.L("open"), cstring16(ws), nil, nil, win32.SW_SHOWNORMAL)
}

@(private = "file")
_ow_wnd_proc :: proc "system" (hwnd: win32.HWND, msg: win32.UINT, wparam: win32.WPARAM, lparam: win32.LPARAM) -> win32.LRESULT {
	context = runtime.default_context()
	switch msg {
	case win32.WM_TIMER:
		if wparam == 1 {
			session_poll_and_drain(&g_session)
		} else if wparam == 2 {
			win32.InvalidateRect(hwnd, nil, false)
		}
		return 0

	case OW_WM_MOUSEMOVE:
		mx := i32(i16(lparam & 0xFFFF))
		my := i32(i16((lparam >> 16) & 0xFFFF))
		if mx != _mouse_x || my != _mouse_y {
			_mouse_x = mx
			_mouse_y = my
			if _pt_in_rect(mx, my, _plot_hit_rc) || _pt_in_rect(mx, my, _timeline_hit_rc) {
				win32.InvalidateRect(hwnd, nil, false)
			}
		}
		return 0

	case OW_WM_MOUSEWHEEL:
		wheel_delta := i16((wparam >> 16) & 0xFFFF)
		steps := int(wheel_delta) / 120
		if steps == 0 {
			steps = wheel_delta > 0 ? 1 : (wheel_delta < 0 ? -1 : 0)
		}
		ctrl_held := (uintptr(wparam) & OW_MK_CONTROL) != 0 || _u32_GetKeyState(OW_VK_CONTROL) < 0
		if ctrl_held && steps != 0 {
			cur_z := g_session.ui_cfg.ui_zoom
			if cur_z < 0.75 || cur_z > 1.75 do cur_z = 1.0
			new_z := clamp(cur_z + f32(steps) * 0.10, 0.75, 1.75)
			if abs(new_z - cur_z) > 0.001 {
				g_session.ui_cfg.ui_zoom = new_z
				gdi_rebuild_fonts(new_z)
				overwatch_ui_config_save(g_session.repo_root, g_session.ui_cfg)
				win32.InvalidateRect(hwnd, nil, false)
			}
			return 0
		}
		if steps != 0 {
			use_p   := g_session.paused_display && _paused_view.valid
			ev_len  := use_p ? len(_paused_view.events_snapshot) : len(g_session.events_log)
			max_scr := max(ev_len - 1, 0)
			_timeline_scroll = clamp(_timeline_scroll - steps * 3, 0, max_scr)
			win32.InvalidateRect(hwnd, nil, false)
			return 0
		}
		return 0

	case OW_WM_KEYDOWN:
		ctrl_held := _u32_GetKeyState(OW_VK_CONTROL) < 0
		if ctrl_held && (uintptr(wparam) == '0' || uintptr(wparam) == 0x60) {
			g_session.ui_cfg.ui_zoom = 1.0
			gdi_rebuild_fonts(1.0)
			overwatch_ui_config_save(g_session.repo_root, g_session.ui_cfg)
			win32.InvalidateRect(hwnd, nil, false)
			return 0
		}
		if uintptr(wparam) == OW_VK_ESCAPE && _inspected.active {
			_inspected.active = false
			win32.InvalidateRect(hwnd, nil, false)
			return 0
		}

	case win32.WM_SETCURSOR:
		pt: win32.POINT
		if win32.GetCursorPos(&pt) != win32.FALSE && win32.ScreenToClient(hwnd, &pt) != win32.FALSE {
			over := _pt_in_rect(pt.x, pt.y, _btn_pin) ||
			        _pt_in_rect(pt.x, pt.y, _btn_pause) ||
			        _pt_in_rect(pt.x, pt.y, _btn_mark) ||
			        _pt_in_rect(pt.x, pt.y, _btn_report) ||
			        _pt_in_rect(pt.x, pt.y, _btn_stop) ||
			        (_inspected.active && _pt_in_rect(pt.x, pt.y, _btn_close_inspect)) ||
			        _find_hovered_bar_idx(pt.x, pt.y) >= 0 ||
			        _find_hovered_row_ev_idx(pt.x, pt.y) >= 0
			if !over {
				for tr in _toggle_rects {
					if _pt_in_rect(pt.x, pt.y, tr) {
						over = true
						break
					}
				}
			}
			if over {
				win32.SetCursor(win32.LoadCursorA(nil, win32.IDC_HAND))
				return 1
			}
		}

	case win32.WM_LBUTTONDOWN:
		mx := i32(i16(lparam & 0xFFFF))
		my := i32(i16((lparam >> 16) & 0xFFFF))
		_mouse_x = mx
		_mouse_y = my

		if _inspected.active && _pt_in_rect(mx, my, _btn_close_inspect) {
			_inspected.active = false
			win32.InvalidateRect(hwnd, nil, false)
			return 0
		}

		if _pt_in_rect(mx, my, _btn_pin) {
			g_session.ui_cfg.always_on_top = !g_session.ui_cfg.always_on_top
			_apply_window_topmost(hwnd, g_session.ui_cfg.always_on_top)
			overwatch_ui_config_save(g_session.repo_root, g_session.ui_cfg)
			win32.InvalidateRect(hwnd, nil, false)
			return 0
		}
		if _pt_in_rect(mx, my, _btn_pause) {
			g_session.paused_display = !g_session.paused_display
			if g_session.paused_display {
				_capture_paused_view(&g_session)
			} else {
				_clear_paused_view()
				_timeline_scroll = 0
			}
			win32.InvalidateRect(hwnd, nil, false)
			return 0
		}
		if _pt_in_rect(mx, my, _btn_mark) {
			session_request_bookmark(&g_session)
			win32.InvalidateRect(hwnd, nil, false)
			return 0
		}
		if _pt_in_rect(mx, my, _btn_report) {
			_open_report_external(&g_session)
			return 0
		}
		if _pt_in_rect(mx, my, _btn_stop) {
			session_request_stop(&g_session)
			session_finalize(&g_session)
			if g_session.guardian_mode {
				overwatch_gui_close_window()
			} else {
				win32.InvalidateRect(hwnd, nil, false)
			}
			return 0
		}

		// Toggle Chip clicks (persisted immediately + updates background sampler masks!)
		for ti in 0 ..< 6 {
			if _pt_in_rect(mx, my, _toggle_rects[ti]) {
				switch ti {
				case 0: g_session.ui_cfg.show_frame   = !g_session.ui_cfg.show_frame
				case 1: g_session.ui_cfg.show_cpu     = !g_session.ui_cfg.show_cpu
				case 2: g_session.ui_cfg.show_threads = !g_session.ui_cfg.show_threads
				case 3: g_session.ui_cfg.show_gpu     = !g_session.ui_cfg.show_gpu
				case 4: g_session.ui_cfg.show_memory  = !g_session.ui_cfg.show_memory
				case 5: g_session.ui_cfg.show_events  = !g_session.ui_cfg.show_events
				}
				overwatch_ui_config_save(g_session.repo_root, g_session.ui_cfg)
				win32.InvalidateRect(hwnd, nil, false)
				return 0
			}
		}

		// Click a bar in the Frame-Time Graph -> open Culprit Forensics (+ auto-show Events card if hidden)
		if bar_i := _find_hovered_bar_idx(mx, my); bar_i >= 0 {
			_inspect_from_bar(&g_session, bar_i)
			g_session.ui_cfg.show_events = true
			win32.InvalidateRect(hwnd, nil, false)
			return 0
		}

		// Click any culprit/event row in Live Timeline -> open Culprit Forensics
		if ev_i := _find_hovered_row_ev_idx(mx, my); ev_i >= 0 {
			_inspect_from_event(&g_session, ev_i)
			win32.InvalidateRect(hwnd, nil, false)
			return 0
		}
		return 0

	case win32.WM_PAINT:
		ps: win32.PAINTSTRUCT
		hdc := win32.BeginPaint(hwnd, &ps)
		rc: win32.RECT
		win32.GetClientRect(hwnd, &rc)
		w := rc.right - rc.left
		h := rc.bottom - rc.top
		if w > 0 && h > 0 {
			mem_dc := win32.CreateCompatibleDC(hdc)
			bmp    := win32.CreateCompatibleBitmap(hdc, w, h)
			old_bm := win32.SelectObject(mem_dc, win32.HGDIOBJ(bmp))
			_paint_dashboard(mem_dc, w, h, &g_session)
			win32.BitBlt(hdc, 0, 0, w, h, mem_dc, 0, 0, win32.SRCCOPY)
			win32.SelectObject(mem_dc, old_bm)
			win32.DeleteObject(win32.HGDIOBJ(bmp))
			win32.DeleteDC(mem_dc)
		}
		win32.EndPaint(hwnd, &ps)
		return 0

	case win32.WM_CLOSE:
		_clear_paused_view()
		session_request_stop(&g_session)
		session_finalize(&g_session)
		win32.DestroyWindow(hwnd)
		return 0

	case win32.WM_DESTROY:
		_clear_paused_view()
		session_request_stop(&g_session)
		session_finalize(&g_session)
		if _ow_hwnd == hwnd {
			_ow_hwnd = nil
		}
		if !g_session.guardian_mode {
			win32.PostQuitMessage(0)
		}
		return 0
	}
	return win32.DefWindowProcW(hwnd, msg, wparam, lparam)
}

@(private = "file")
_draw_pct_sparkline :: proc(
	hdc:        win32.HDC,
	rc:         win32.RECT,
	sys_hist:   []f32,
	eng_hist:   []f32,
	head:       int,
	count:      int,
	sys_col:    win32.COLORREF,
	eng_col:    win32.COLORREF,
	grid_col:   win32.COLORREF,
) {
	pw := rc.right - rc.left
	ph := rc.bottom - rc.top
	if pw < 20 || ph < 12 do return

	// 50% and 85% reference lines
	y50 := rc.bottom - ph / 2
	y85 := rc.bottom - i32(f32(ph) * 0.85)
	_draw_hline(hdc, rc.left, rc.right, y50, grid_col)
	_draw_hline(hdc, rc.left, rc.right, y85, _rgb(72, 46, 52))

	if count <= 0 do return
	cap_n := len(eng_hist)
	bar_w := max(pw / i32(cap_n), 2)
	max_bars := min(count, int(pw / bar_w))
	start_i := (head - max_bars + cap_n) % cap_n
	for i in 0 ..< max_bars {
		idx := (start_i + i) % cap_n
		bx0 := rc.left + i32(i) * bar_w
		bx1 := min(bx0 + max(bar_w - 1, 1), rc.right)
		if bx0 >= rc.right do break
		sv := clamp(sys_hist[idx], 0, 100)
		ev := clamp(eng_hist[idx], 0, 100)
		if sv > 0.5 {
			sh := clamp(i32(sv / 100.0 * f32(ph)), 1, ph)
			_fill_rect(hdc, {bx0, rc.bottom - sh, bx1, rc.bottom}, sys_col)
		}
		if ev > 0.5 {
			eh := clamp(i32(ev / 100.0 * f32(ph)), 2, ph)
			_fill_rect(hdc, {bx0, rc.bottom - eh, bx1, rc.bottom}, eng_col)
		}
	}
}

@(private = "file")
_draw_dual_meter :: proc(
	hdc:       win32.HDC,
	rc:        win32.RECT,
	sys_frac:  f32,
	eng_frac:  f32,
	bg_col:    win32.COLORREF,
	border_c:  win32.COLORREF,
	sys_col:   win32.COLORREF,
	eng_col:   win32.COLORREF,
) {
	_fill_round_rect(hdc, rc, 4, bg_col, border_c)
	iw := max((rc.right - rc.left) - 2, 0)
	if iw <= 0 do return
	sf := clamp(sys_frac, 0, 1)
	ef := clamp(eng_frac, 0, 1)
	if sf > 0.005 {
		sw := clamp(i32(sf * f32(iw)), 2, iw)
		_fill_rect(hdc, {rc.left + 1, rc.top + 1, rc.left + 1 + sw, rc.bottom - 1}, sys_col)
	}
	if ef > 0.005 {
		ew := clamp(i32(ef * f32(iw)), 2, iw)
		_fill_rect(hdc, {rc.left + 1, rc.top + 1, rc.left + 1 + ew, rc.bottom - 1}, eng_col)
	}
}

@(private = "file")
_paint_dashboard :: proc(hdc: win32.HDC, w, h: i32, s: ^Recorder_Session) {
	gdi_ensure_fonts()
	zoom := _ow_fonts_zoom
	win32.SetBkMode(hdc, win32.BKMODE(OW_BK_TRANSPARENT))

	// Antigravity V2 Dark Palette
	bg_main    := _rgb(14, 16, 21)
	bg_card    := _rgb(22, 25, 33)
	bg_well    := _rgb(16, 18, 25)
	bdr_card   := _rgb(38, 44, 58)
	txt_prim   := _rgb(236, 241, 249)
	txt_sec    := _rgb(184, 194, 212)
	txt_muted  := _rgb(124, 134, 152)
	col_ok     := _rgb(66, 222, 138)
	col_warn   := _rgb(248, 192, 58)
	col_err    := _rgb(255, 84, 92)
	col_acc    := _rgb(92, 178, 255)
	col_cyan   := _rgb(56, 206, 218)
	col_purple := _rgb(176, 126, 255)

	_fill_rect(hdc, {0, 0, w, h}, bg_main)

	// Reset per-frame hit-test tables before painting
	_plot_hit_rc       = {}
	_bar_hit_count     = 0
	_timeline_hit_rc   = {}
	_row_hit_count     = 0
	_btn_close_inspect = {}

	// Pick live vs COMPLETE frozen display view (recording keeps draining behind the scenes when paused!)
	use_p       := s.paused_display && _paused_view.valid
	f           := use_p ? _paused_view.latest_frame : s.latest_frame
	sm          := use_p ? _paused_view.sysmon : s.sysmon
	sp_ms       := use_p ? _paused_view.sparkline_ms[:] : s.sparkline_ms[:]
	sp_fl       := use_p ? _paused_view.sparkline_flags[:] : s.sparkline_flags[:]
	sp_samples  := use_p ? _paused_view.sparkline_samples[:] : s.sparkline_samples[:]
	sp_hd       := use_p ? _paused_view.sparkline_head : s.sparkline_head
	sp_cnt      := use_p ? _paused_view.sparkline_count : s.sparkline_count
	tot_spikes  := use_p ? _paused_view.total_spikes : s.total_spikes
	max_dt      := use_p ? _paused_view.max_dt_ms : s.max_dt_ms
	cur_phase   := use_p ? _paused_view.last_phase : s.last_phase
	cur_scene   := use_p ? ow.read_fixed_str(_paused_view.last_scene[:]) : s.last_scene
	pk_cpu      := use_p ? _paused_view.peak_engine_cpu_pct : s.peak_engine_cpu_pct
	pk_main_thr := use_p ? _paused_view.peak_main_thread_pct : s.peak_main_thread_pct
	ev_list     := use_p ? _paused_view.events_snapshot[:] : s.events_log[:]
	wcnt        := use_p ? _paused_view.worker_count : s.worker_count
	fjobs       := use_p ? _paused_view.frame_jobs : s.frame_jobs
	tjobs       := use_p ? _paused_view.total_jobs : s.total_jobs
	tsteal      := use_p ? _paused_view.total_steals : s.total_steals
	massist     := use_p ? _paused_view.main_assist : s.main_assist_jobs

	// =========================================================================
	// 1. TOP HEADER BAR + BOTTLENECK VERDICT + ACTION BUTTONS
	// =========================================================================
	hdr_bot := _scale_px(46, zoom)
	_fill_round_rect(hdc, {8, 8, w - 8, hdr_bot}, 6, bg_card, use_p ? col_warn : bdr_card)

	// Right-aligned compact action buttons
	btn_y0 := i32(13)
	btn_y1 := max(hdr_bot - 5, 28)
	bx := w - 14
	w_stop := _scale_px(56, zoom)
	w_rep  := _scale_px(56, zoom)
	w_mark := _scale_px(54, zoom)
	w_pau  := _scale_px(58, zoom)
	w_pin  := _scale_px(42, zoom)
	_btn_stop   = {bx - w_stop, btn_y0, bx, btn_y1}; bx -= (w_stop + 6)
	_btn_report = {bx - w_rep,  btn_y0, bx, btn_y1}; bx -= (w_rep + 6)
	_btn_mark   = {bx - w_mark, btn_y0, bx, btn_y1}; bx -= (w_mark + 6)
	_btn_pause  = {bx - w_pau,  btn_y0, bx, btn_y1}; bx -= (w_pau + 6)
	_btn_pin    = {bx - w_pin,  btn_y0, bx, btn_y1}; bx -= (w_pin + 8)

	pin_bg := s.ui_cfg.always_on_top ? _rgb(34, 62, 92) : _rgb(28, 32, 42)
	pin_tx := s.ui_cfg.always_on_top ? col_acc : txt_muted
	_fill_round_rect(hdc, _btn_pin, 4, pin_bg, s.ui_cfg.always_on_top ? _rgb(64, 120, 178) : bdr_card)
	_draw_text_rect(hdc, _btn_pin, "Pin", pin_tx, _font_badge, OW_DT_CENTER)

	pau_bg := s.paused_display ? _rgb(96, 72, 22) : _rgb(28, 32, 42)
	pau_tx := s.paused_display ? col_warn : txt_sec
	_fill_round_rect(hdc, _btn_pause, 4, pau_bg, s.paused_display ? col_warn : bdr_card)
	_draw_text_rect(hdc, _btn_pause, s.paused_display ? "Resume" : "Pause", pau_tx, _font_badge, OW_DT_CENTER)

	_fill_round_rect(hdc, _btn_mark, 4, _rgb(32, 46, 68), _rgb(54, 82, 120))
	_draw_text_rect(hdc, _btn_mark, "+Mark", col_acc, _font_badge, OW_DT_CENTER)

	_fill_round_rect(hdc, _btn_report, 4, _rgb(30, 38, 52), bdr_card)
	_draw_text_rect(hdc, _btn_report, "Report", txt_sec, _font_badge, OW_DT_CENTER)

	_fill_round_rect(hdc, _btn_stop, 4, _rgb(82, 28, 34), _rgb(148, 52, 62))
	_draw_text_rect(hdc, _btn_stop, "Stop", _rgb(255, 172, 178), _font_badge, OW_DT_CENTER)

	// Bottleneck diagnostic badge right to the left of buttons (when enough width)
	bn_kind, bn_lbl := sysmon_classify_bottleneck(&sm)
	bn_col := col_ok
	bn_bg  := _rgb(22, 50, 38)
	switch bn_kind {
	case .Healthy:       bn_col = col_ok;     bn_bg = _rgb(22, 48, 36)
	case .Main_Thread:   bn_col = col_warn;   bn_bg = _rgb(68, 52, 20)
	case .GPU_Bound:     bn_col = col_purple; bn_bg = _rgb(50, 34, 72)
	case .VRAM_Pressure: bn_col = col_err;    bn_bg = _rgb(76, 26, 32)
	case .Workers_Busy:  bn_col = col_cyan;   bn_bg = _rgb(22, 54, 62)
	case .RAM_Pressure:  bn_col = col_err;    bn_bg = _rgb(76, 26, 32)
	}
	status_right := bx
	bn_w := _scale_px(126, zoom)
	if bx > 310 {
		bn_rc := win32.RECT{bx - bn_w, btn_y0 + 1, bx, btn_y1 - 1}
		_fill_round_rect(hdc, bn_rc, 4, bn_bg, bn_col)
		_draw_text_rect(hdc, bn_rc, bn_lbl, bn_col, _font_badge, OW_DT_CENTER)
		status_right = bn_rc.left - 8
	}

	badge_col := col_ok
	badge_txt := "RECORDING"
	switch s.health {
	case .Connecting:
		badge_col = col_acc
		badge_txt = "CONNECTING..."
	case .Recording:
		if use_p {
			badge_col = col_warn
			badge_txt = fmt.tprintf("PAUSED  PID %d  |  %.0f FPS  |  Spikes: %d (Frozen)", s.engine_pid, f.fps, tot_spikes)
		} else {
			badge_col = col_ok
			badge_txt = fmt.tprintf("LIVE  PID %d  |  %.0f FPS  |  Spikes: %d", s.engine_pid, f.fps, tot_spikes)
		}
	case .Frozen:
		badge_col = col_warn
		badge_txt = fmt.tprintf("HANG (%.1fs) in %s", s.hang_duration_ms / 1000.0, ow.phase_name(cur_phase))
	case .Crashed:
		badge_col = col_err
		badge_txt = fmt.tprintf("CRASHED (0x%X) — Autopsy Saved", s.engine_exit_code)
	case .Stopped:
		badge_col = txt_muted
		badge_txt = fmt.tprintf("STOPPED — Spikes: %d", tot_spikes)
	}
	dot_mid := (8 + hdr_bot) / 2
	_fill_round_rect(hdc, {16, dot_mid - 4, 24, dot_mid + 4}, 8, badge_col, badge_col)
	_draw_text_rect(hdc, {30, 10, max(status_right, 100), hdr_bot - 2}, badge_txt, badge_col, _font_bold)

	// =========================================================================
	// 2. TOGGLE CHIP BAR + ZOOM BADGE + HARDWARE SPEC SUMMARY
	// =========================================================================
	tbar_y0 := hdr_bot + 6
	tbar_y1 := tbar_y0 + _scale_px(24, zoom)
	toggle_labels := [6]string{"Frame", "CPU", "Threads", "GPU", "RAM/VRAM", "Events"}
	toggle_states := [6]bool{
		s.ui_cfg.show_frame,
		s.ui_cfg.show_cpu,
		s.ui_cfg.show_threads,
		s.ui_cfg.show_gpu,
		s.ui_cfg.show_memory,
		s.ui_cfg.show_events,
	}
	toggle_widths := [6]i32{58, 48, 66, 48, 82, 60}
	tx: i32 = 8
	for ti in 0 ..< 6 {
		cw := _scale_px(toggle_widths[ti], zoom)
		rc := win32.RECT{tx, tbar_y0, tx + cw, tbar_y1}
		_toggle_rects[ti] = rc
		on := toggle_states[ti]
		c_bg  := on ? _rgb(30, 50, 74) : _rgb(20, 23, 30)
		c_bdr := on ? _rgb(72, 134, 200) : _rgb(38, 42, 54)
		c_txt := on ? txt_prim : txt_muted
		_fill_round_rect(hdc, rc, 4, c_bg, c_bdr)
		lbl := on ? fmt.tprintf("+ %s", toggle_labels[ti]) : toggle_labels[ti]
		_draw_text_rect(hdc, rc, lbl, c_txt, _font_badge, OW_DT_CENTER)
		tx += cw + 5
	}

	if abs(zoom - 1.0) > 0.01 && tx + 86 < w - 10 {
		z_rc := win32.RECT{tx + 2, tbar_y0, tx + _scale_px(86, zoom), tbar_y1}
		_fill_round_rect(hdc, z_rc, 4, _rgb(26, 40, 58), col_cyan)
		_draw_text_rect(hdc, z_rc, fmt.tprintf("Zoom %.0f%%", zoom * 100.0), col_cyan, _font_small, OW_DT_CENTER)
		tx = z_rc.right + 4
	}

	// Hardware spec readout on right side of toggle bar
	if w - tx > 90 && sm.cpu_logical_cores > 0 {
		hw_txt := sm.gpu_vram_total_mb > 0 \
			? fmt.tprintf("%dP/%dT | %.0fGB RAM | %.0fGB VRAM", sm.cpu_physical_cores, sm.cpu_logical_cores, sm.sys_ram_total_mb / 1024.0, sm.gpu_vram_total_mb / 1024.0) \
			: fmt.tprintf("%dP/%dT | %.0fGB RAM", sm.cpu_physical_cores, sm.cpu_logical_cores, sm.sys_ram_total_mb / 1024.0)
		_draw_text_rect(hdc, {tx + 4, tbar_y0, w - 10, tbar_y1}, hw_txt, txt_muted, _font_small, OW_DT_RIGHT)
	}

	// =========================================================================
	// 3. DYNAMICALLY STACKED TELEMETRY CARDS
	// =========================================================================
	cur_y   := tbar_y1 + 6
	card_x0 := i32(8)
	card_x1 := w - 8
	card_w  := max(card_x1 - card_x0, 100)

	hov_bar_idx        := -1
	hov_bar_frame      := u64(0)
	auto_sync_ev_idx   := -1

	// --- CARD 1: FRAME TIME + INTERACTIVE SPIKE BAR GRAPH + STACKED PHASE BAR ---
	if s.ui_cfg.show_frame && cur_y + 90 < h {
		card_h := _scale_px(132, zoom)
		cy0    := cur_y
		cy1    := cur_y + card_h
		_fill_round_rect(hdc, {card_x0, cy0, card_x1, cy1}, 6, bg_card, bdr_card)

		row_top_h := _scale_px(22, zoom)
		pbar_h    := _scale_px(10, zoom)
		leg_h     := _scale_px(20, zoom)
		plot_rc   := win32.RECT{card_x0 + 10, cy0 + row_top_h + 2, card_x1 - _scale_px(42, zoom), cy1 - leg_h - pbar_h - 6}
		_plot_hit_rc = plot_rc
		_fill_rect(hdc, plot_rc, bg_well)

		plot_h := max(plot_rc.bottom - plot_rc.top, 10)
		max_scale_ms: f32 = 50.0
		y_16 := plot_rc.bottom - i32((16.667 / max_scale_ms) * f32(plot_h))
		y_33 := plot_rc.bottom - i32((33.333 / max_scale_ms) * f32(plot_h))
		_draw_hline(hdc, plot_rc.left, plot_rc.right, y_16, _rgb(40, 82, 62))
		_draw_hline(hdc, plot_rc.left, plot_rc.right, y_33, _rgb(92, 42, 48))

		_draw_text_rect(hdc, {plot_rc.right + 3, plot_rc.top - 2, card_x1 - 4, plot_rc.top + 14}, "50ms", txt_muted, _font_small)
		_draw_text_rect(hdc, {plot_rc.right + 3, y_33 - 7, card_x1 - 4, y_33 + 7}, "33ms", _rgb(200, 96, 102), _font_small)
		_draw_text_rect(hdc, {plot_rc.right + 3, y_16 - 7, card_x1 - 4, y_16 + 7}, "16ms", _rgb(84, 178, 128), _font_small)

		// Pre-populate bar hit rects so hover/click sync works on the exact current frame layout!
		if sp_cnt > 0 {
			avail_w := max(plot_rc.right - plot_rc.left, 1)
			bar_w   := max(avail_w / SPARKLINE_CAP, 2)
			max_b   := min(sp_cnt, int(avail_w / bar_w))
			start_i := (sp_hd - max_b + SPARKLINE_CAP) % SPARKLINE_CAP
			for i in 0 ..< max_b {
				idx := (start_i + i) % SPARKLINE_CAP
				bx0 := plot_rc.left + i32(i) * bar_w
				if bx0 >= plot_rc.right do break
				bx1 := min(bx0 + bar_w, plot_rc.right)
				_bar_hit_x0[_bar_hit_count]      = bx0
				_bar_hit_x1[_bar_hit_count]      = bx1
				_bar_hit_samples[_bar_hit_count] = sp_samples[idx]
				if _bar_hit_samples[_bar_hit_count].dt_ms <= 0 {
					_bar_hit_samples[_bar_hit_count].dt_ms = sp_ms[idx]
					_bar_hit_samples[_bar_hit_count].flags = sp_fl[idx]
				}
				_bar_hit_count += 1
			}
		}

		hov_bar_idx = _find_hovered_bar_idx(_mouse_x, _mouse_y)
		if hov_bar_idx >= 0 {
			hs := _bar_hit_samples[hov_bar_idx]
			hov_bar_frame    = hs.frame_number
			auto_sync_ev_idx = _find_matching_event_for_frame(ev_list, hs.frame_number, (hs.flags & ow.OW_FLAG_SPIKE_WARN) != 0)
		}

		// Also check if mouse is hovering a timeline row from previous frame's layout to cross-highlight the graph bar
		prev_hov_ev_frame := u64(0)
		if hov_bar_idx < 0 && _inspected.active {
			prev_hov_ev_frame = _inspected.frame_number
		}

		// Paint sparkline bars + hovered/inspected highlight column
		for i in 0 ..< _bar_hit_count {
			smp   := _bar_hit_samples[i]
			ms    := smp.dt_ms
			fl    := smp.flags
			bh    := clamp(i32((ms / max_scale_ms) * f32(plot_h)), 2, plot_h)
			bx0   := _bar_hit_x0[i]
			bx1   := max(_bar_hit_x1[i] - 1, bx0 + 1)
			is_hv := (i == hov_bar_idx) || (smp.frame_number > 0 && smp.frame_number == prev_hov_ev_frame)
			if is_hv {
				_fill_rect(hdc, {max(bx0 - 1, plot_rc.left), plot_rc.top, min(bx1 + 1, plot_rc.right), plot_rc.bottom}, _rgb(36, 54, 78))
			}
			bcol := (fl & ow.OW_FLAG_SPIKE_SEVERE) != 0 ? col_err : ((fl & ow.OW_FLAG_SPIKE_WARN) != 0 ? col_warn : col_ok)
			if is_hv {
				bcol = _rgb(255, 255, 255)
			}
			_fill_rect(hdc, {bx0, plot_rc.bottom - bh, min(bx1, plot_rc.right), plot_rc.bottom}, bcol)
		}

		// Card 1 Header (switches to live hover forensic readout when hovering over the graph!)
		disp_f := f
		if hov_bar_idx >= 0 {
			disp_f = _bar_hit_samples[hov_bar_idx]
			hdr_hov := fmt.tprintf("HOVER #%d  %.2f ms  |  Culprit: %s  (Click bar to inspect culprit details)",
				disp_f.frame_number, disp_f.dt_ms, ow.phase_name(disp_f.culprit_phase))
			_draw_text_rect(hdc, {card_x0 + 10, cy0 + 3, card_x1 - 10, cy0 + row_top_h}, hdr_hov, col_warn, _font_bold)
		} else {
			hdr := fmt.tprintf("FRAME  %.2f ms (%.0f FPS)  |  Max: %.1f ms  |  Transforms: %d  |  Scene: %s",
				f.dt_ms, f.fps, max_dt, f.transform_count, cur_scene != "" ? cur_scene : "-")
			_draw_text_rect(hdc, {card_x0 + 10, cy0 + 3, card_x1 - 10, cy0 + row_top_h}, hdr, txt_prim, _font_ui)
		}

		// Visual stacked phase proportion bar (tracks hovered bar when hovering!)
		pbar := win32.RECT{card_x0 + 10, plot_rc.bottom + 4, card_x1 - 10, plot_rc.bottom + 4 + pbar_h}
		_fill_rect(hdc, pbar, bg_well)
		tot_p := max(disp_f.sim_ms + disp_f.ui_ms + disp_f.render_ms + disp_f.present_ms, 0.001)
		pw := pbar.right - pbar.left
		px := pbar.left
		segs := [4]struct { ms: f32, col: win32.COLORREF }{
			{disp_f.sim_ms, col_cyan},
			{disp_f.ui_ms, col_acc},
			{disp_f.render_ms, col_purple},
			{disp_f.present_ms, col_warn},
		}
		for seg in segs {
			sw := i32((seg.ms / tot_p) * f32(pw))
			if sw > 0 {
				_fill_rect(hdc, {px, pbar.top, min(px + sw, pbar.right), pbar.bottom}, seg.col)
				px += sw
			}
		}

		phase_lbl := hov_bar_idx >= 0 ? ow.phase_name(disp_f.culprit_phase) : ow.phase_name(cur_phase)
		leg := fmt.tprintf("Sim: %.2fms  |  UI: %.2fms  |  Render: %.2fms  |  Present: %.2fms  |  %s: %s",
			disp_f.sim_ms, disp_f.ui_ms, disp_f.render_ms, disp_f.present_ms,
			hov_bar_idx >= 0 ? "Culprit" : "In-Flight", phase_lbl)
		_draw_text_rect(hdc, {card_x0 + 10, pbar.bottom + 2, card_x1 - 10, cy1 - 2}, leg, col_acc, _font_mono)

		cur_y = cy1 + 6
	}

	// --- CARD 2: CPU USAGE + CORES + ROLLING SPARKLINE ---
	if s.ui_cfg.show_cpu && cur_y + 64 < h {
		card_h := _scale_px(76, zoom)
		cy0 := cur_y
		cy1 := cur_y + card_h
		_fill_round_rect(hdc, {card_x0, cy0, card_x1, cy1}, 6, bg_card, bdr_card)

		cpu_hdr := fmt.tprintf("CPU  Engine: %.1f%% (%.2f / %d cores)  |  System: %.1f%%  |  Peak: %.1f%%",
			sm.engine_cpu_pct, sm.engine_cpu_cores_used, max(sm.cpu_logical_cores, 1), sm.sys_cpu_pct, pk_cpu)
		_draw_text_rect(hdc, {card_x0 + 10, cy0 + 4, card_x1 - 10, cy0 + _scale_px(22, zoom)}, cpu_hdr, txt_prim, _font_ui)

		cpu_rc := win32.RECT{card_x0 + 10, cy0 + _scale_px(24, zoom), card_x1 - _scale_px(42, zoom), cy1 - 8}
		_fill_rect(hdc, cpu_rc, bg_well)
		_draw_pct_sparkline(hdc, cpu_rc, sm.hist_sys_cpu[:], sm.hist_engine_cpu[:], sm.hist_head, sm.hist_count, _rgb(44, 58, 78), col_acc, _rgb(38, 46, 60))
		_draw_text_rect(hdc, {cpu_rc.right + 3, cpu_rc.top - 2, card_x1 - 4, cpu_rc.top + 12}, "100%", txt_muted, _font_small)
		_draw_text_rect(hdc, {cpu_rc.right + 3, cpu_rc.bottom - 12, card_x1 - 4, cpu_rc.bottom + 2}, "0%", txt_muted, _font_small)

		cur_y = cy1 + 6
	}

	// --- CARD 3: MAIN THREAD + WORKER THREADS + PER-WORKER MINI BAR GRID ---
	if s.ui_cfg.show_threads && cur_y + 84 < h {
		card_h := _scale_px(104, zoom)
		cy0 := cur_y
		cy1 := cur_y + card_h
		_fill_round_rect(hdc, {card_x0, cy0, card_x1, cy1}, 6, bg_card, bdr_card)

		thr_hdr := fmt.tprintf("THREADS  Main: %.0f%% (Peak %.0f%%)  |  Workers (%d): avg %.0f%% (%.2fc)  |  Other (I/O/IDE): %.2fc",
			sm.main_thread_pct, pk_main_thr, wcnt, sm.workers_avg_pct, sm.workers_cores_used, sm.other_threads_cores_used)
		_draw_text_rect(hdc, {card_x0 + 10, cy0 + 4, card_x1 - 10, cy0 + _scale_px(22, zoom)}, thr_hdr, txt_prim, _font_ui)

		m_top := cy0 + _scale_px(24, zoom)
		m_bot := cy0 + _scale_px(38, zoom)
		_draw_text_rect(hdc, {card_x0 + 10, m_top, card_x0 + _scale_px(84, zoom), m_bot}, "Main Thr:", txt_sec, _font_mono)
		m_col := sm.main_thread_pct >= 84.0 ? col_err : (sm.main_thread_pct >= 62.0 ? col_warn : col_ok)
		m_rc := win32.RECT{card_x0 + _scale_px(86, zoom), m_top + 1, card_x1 - _scale_px(56, zoom), m_bot - 1}
		_draw_dual_meter(hdc, m_rc, 0, sm.main_thread_pct / 100.0, bg_well, bdr_card, bg_well, m_col)
		_draw_text_rect(hdc, {m_rc.right + 6, m_top, card_x1 - 8, m_bot}, fmt.tprintf("%3.0f%%", sm.main_thread_pct), m_col, _font_mono, OW_DT_RIGHT)

		w_plot := win32.RECT{card_x0 + 10, m_bot + 4, card_x1 - 10, cy1 - _scale_px(22, zoom)}
		_fill_rect(hdc, w_plot, bg_well)
		_draw_hline(hdc, w_plot.left, w_plot.right, w_plot.top + (w_plot.bottom - w_plot.top) / 2, _rgb(34, 40, 52))
		disp_w := clamp(int(wcnt), 1, 32)
		slot_w := max((w_plot.right - w_plot.left - 4) / i32(disp_w), 8)
		wph := max((w_plot.bottom - w_plot.top) - 14, 8)
		for wi in 0 ..< disp_w {
			wx0 := w_plot.left + 2 + i32(wi) * slot_w
			wx1 := min(wx0 + max(slot_w - 3, 4), w_plot.right - 2)
			if wx0 >= w_plot.right - 2 do break
			wp := clamp(sm.worker_cpu_pct[wi], 0, 100)
			wcol := wp >= 82.0 ? col_warn : (wp >= 10.0 ? col_cyan : _rgb(54, 72, 92))
			wh := clamp(i32(wp / 100.0 * f32(wph)), 2, wph)
			bar_bot := w_plot.bottom - 12
			_fill_rect(hdc, {wx0, bar_bot - wh, wx1, bar_bot}, wcol)
			if slot_w >= 16 {
				_draw_text_rect(hdc, {wx0, bar_bot, wx1 + 2, w_plot.bottom}, fmt.tprintf("W%d", wi), txt_muted, _font_small, OW_DT_CENTER)
			}
		}

		job_str := fmt.tprintf("Jobs/f: %d  |  Total Jobs: %d  |  Work Steals: %d  |  Main Assist: %d",
			fjobs, tjobs, tsteal, massist)
		_draw_text_rect(hdc, {card_x0 + 10, w_plot.bottom + 2, card_x1 - 10, cy1 - 2}, job_str, col_cyan, _font_mono)

		cur_y = cy1 + 6
	}

	// --- CARD 4: GPU UTILIZATION % (3D / COMPUTE / COPY) + SPARKLINE ---
	if s.ui_cfg.show_gpu && cur_y + 64 < h {
		card_h := _scale_px(76, zoom)
		cy0 := cur_y
		cy1 := cur_y + card_h
		_fill_round_rect(hdc, {card_x0, cy0, card_x1, cy1}, 6, bg_card, bdr_card)

		gpu_nm := sysmon_gpu_name_str(&sm)
		gpu_hdr := sm.gpu_counters_ok \
			? fmt.tprintf("GPU  Engine: %.1f%% (3D:%.0f%% Comp:%.0f%% Copy:%.0f%%)  |  Sys: %.1f%%",
				sm.engine_gpu_pct, sm.engine_gpu_3d_pct, sm.engine_gpu_compute_pct, sm.engine_gpu_copy_pct, sm.sys_gpu_pct) \
			: "GPU  Waiting for Windows WDDM GPU counters..."
		split_x := card_x0 + (card_w * 68) / 100
		_draw_text_rect(hdc, {card_x0 + 10, cy0 + 4, split_x, cy0 + _scale_px(22, zoom)}, gpu_hdr, txt_prim, _font_ui)
		if gpu_nm != "" {
			_draw_text_rect(hdc, {split_x + 4, cy0 + 4, card_x1 - 10, cy0 + _scale_px(22, zoom)}, gpu_nm, col_purple, _font_small, OW_DT_RIGHT)
		}

		gpu_rc := win32.RECT{card_x0 + 10, cy0 + _scale_px(24, zoom), card_x1 - _scale_px(42, zoom), cy1 - 8}
		_fill_rect(hdc, gpu_rc, bg_well)
		_draw_pct_sparkline(hdc, gpu_rc, sm.hist_sys_gpu[:], sm.hist_engine_gpu[:], sm.hist_head, sm.hist_count, _rgb(54, 44, 74), col_purple, _rgb(42, 38, 56))
		_draw_text_rect(hdc, {gpu_rc.right + 3, gpu_rc.top - 2, card_x1 - 4, gpu_rc.top + 12}, "100%", txt_muted, _font_small)
		_draw_text_rect(hdc, {gpu_rc.right + 3, gpu_rc.bottom - 12, card_x1 - 4, gpu_rc.bottom + 2}, "0%", txt_muted, _font_small)

		cur_y = cy1 + 6
	}

	// --- CARD 5: CPU RAM + GPU VRAM METERS ---
	if s.ui_cfg.show_memory && cur_y + 64 < h {
		card_h := _scale_px(74, zoom)
		cy0 := cur_y
		cy1 := cur_y + card_h
		_fill_round_rect(hdc, {card_x0, cy0, card_x1, cy1}, 6, bg_card, bdr_card)

		eng_ws := sm.engine_ram_working_mb > 0 ? sm.engine_ram_working_mb : f.working_set_mb
		ram_tot := max(sm.sys_ram_total_mb, 1.0)
		ram_lbl := fmt.tprintf("CPU RAM   Engine: %.0f MB WS (%.0f MB Priv)   |   System: %.1f / %.1f GB (%.0f%%)",
			eng_ws, sm.engine_ram_private_mb, sm.sys_ram_used_mb / 1024.0, ram_tot / 1024.0, sm.sys_ram_pct)
		r1_txt_bot := cy0 + _scale_px(20, zoom)
		r1_bar_bot := cy0 + _scale_px(32, zoom)
		_draw_text_rect(hdc, {card_x0 + 10, cy0 + 4, card_x1 - 10, r1_txt_bot}, ram_lbl, txt_prim, _font_mono)
		ram_bar := win32.RECT{card_x0 + 10, r1_txt_bot + 1, card_x1 - 10, r1_bar_bot}
		ram_eng_col := sm.sys_ram_pct >= 90.0 ? col_err : col_ok
		_draw_dual_meter(hdc, ram_bar, sm.sys_ram_used_mb / ram_tot, eng_ws / ram_tot, bg_well, bdr_card, _rgb(44, 62, 76), ram_eng_col)

		vram_tot := max(sm.gpu_vram_total_mb, 1.0)
		vram_sys_pct := sm.gpu_vram_total_mb > 0 ? clamp(100.0 * sm.sys_vram_ded_mb / vram_tot, 0, 100) : 0
		vram_lbl := sm.gpu_vram_total_mb > 0 \
			? fmt.tprintf("GPU VRAM  Engine: %.0f MB Ded (+%.0f MB Shr)  |  System: %.1f / %.1f GB (%.0f%%)",
				sm.engine_vram_ded_mb, sm.engine_vram_shared_mb, sm.sys_vram_ded_mb / 1024.0, vram_tot / 1024.0, vram_sys_pct) \
			: fmt.tprintf("GPU VRAM  Engine: %.0f MB Ded (+%.0f MB Shr)", sm.engine_vram_ded_mb, sm.engine_vram_shared_mb)
		r2_txt_top := r1_bar_bot + 4
		r2_txt_bot := r2_txt_top + _scale_px(16, zoom)
		_draw_text_rect(hdc, {card_x0 + 10, r2_txt_top, card_x1 - 10, r2_txt_bot}, vram_lbl, txt_prim, _font_mono)
		vram_bar := win32.RECT{card_x0 + 10, r2_txt_bot + 1, card_x1 - 10, cy1 - 6}
		vram_col := vram_sys_pct >= 88.0 ? col_err : (vram_sys_pct >= 74.0 ? col_warn : col_purple)
		_draw_dual_meter(hdc, vram_bar, sm.sys_vram_ded_mb / vram_tot, sm.engine_vram_ded_mb / vram_tot, bg_well, bdr_card, _rgb(58, 44, 80), vram_col)

		cur_y = cy1 + 6
	}

	// --- CARD 6: INTERACTIVE CULPRIT FORENSICS + SCROLLABLE TIMELINE ---
	if (s.ui_cfg.show_events || _inspected.active) && h - cur_y >= 54 {
		ey0 := cur_y
		ey1 := h - 8
		_fill_round_rect(hdc, {card_x0, ey0, card_x1, ey1}, 6, bg_card, bdr_card)

		title_txt := use_p \
			? fmt.tprintf("PAUSED TIMELINE (%d events frozen) — Hover graph to locate, Click row for Forensics", len(ev_list)) \
			: fmt.tprintf("LIVE TIMELINE (%d events) — Hover spike to highlight, Click culprit for Forensics", len(ev_list))
		hdr_row_b := ey0 + _scale_px(24, zoom)
		_draw_text_rect(hdc, {card_x0 + 10, ey0 + 4, card_x1 - 10, hdr_row_b}, title_txt, use_p ? col_warn : txt_prim, _font_bold)

		list_top := hdr_row_b + 2

		// Optional Pinned Culprit Forensics Panel (opened when clicking any spike bar or culprit row!)
		if _inspected.active && ey1 - list_top >= 86 {
			det_h := min(_scale_px(92, zoom), max((ey1 - list_top) * 58 / 100, _scale_px(76, zoom)))
			det_rc := win32.RECT{card_x0 + 8, list_top, card_x1 - 8, list_top + det_h}
			_fill_round_rect(hdc, det_rc, 5, _rgb(26, 31, 44), col_warn)

			cls_w := _scale_px(54, zoom)
			_btn_close_inspect = {det_rc.right - cls_w - 6, det_rc.top + 4, det_rc.right - 6, det_rc.top + _scale_px(22, zoom)}
			_fill_round_rect(hdc, _btn_close_inspect, 4, _rgb(58, 34, 40), col_err)
			_draw_text_rect(hdc, _btn_close_inspect, "Close", _rgb(255, 196, 200), _font_badge, OW_DT_CENTER)

			lh := _scale_px(17, zoom)
			ry := det_rc.top + 4
			if _inspected.has_sample {
				sp := _inspected.sample
				over_ms := sp.dt_ms - 16.667
				culprit_ms := sp.sim_ms
				#partial switch sp.culprit_phase {
				case .Editor_UI, .Gizmo_Pass, .Plugin_Windows: culprit_ms = sp.ui_ms
				case .Scene_3D_View, .Scene_2D_View, .Game_View: culprit_ms = sp.render_ms
				case .Swapchain_Present: culprit_ms = sp.present_ms
				}
				share_pct := sp.dt_ms > 0.01 ? clamp(100.0 * culprit_ms / sp.dt_ms, 0.0, 100.0) : 0.0
				l1 := fmt.tprintf("CULPRIT FORENSICS  #%d @ %.2fs  |  Total: %.2f ms (%+.2f ms vs 60Hz)  |  Dominant: %s (%.0f%%)",
					sp.frame_number, sp.elapsed_ms / 1000.0, sp.dt_ms, over_ms, ow.phase_name(sp.culprit_phase), share_pct)
				_draw_text_rect(hdc, {det_rc.left + 8, ry, _btn_close_inspect.left - 6, ry + lh}, l1, col_warn, _font_bold)
				ry += lh + 1

				l2 := fmt.tprintf("Phases:  Sim/Phys %.2f ms  |  Editor UI %.2f ms  |  3D/2D Render %.2f ms  |  Present %.2f ms",
					sp.sim_ms, sp.ui_ms, sp.render_ms, sp.present_ms)
				_draw_text_rect(hdc, {det_rc.left + 8, ry, det_rc.right - 8, ry + lh}, l2, col_cyan, _font_mono)
				ry += lh + 1

				trig := string(_inspected.trigger_buf[:_inspected.trigger_len])
				l3 := fmt.tprintf("Scene Load: %d Transforms, %d Raycasts, %.1f MB RAM  |  Trigger: %s",
					sp.transform_count, sp.raycast_count, sp.working_set_mb, trig)
				_draw_text_rect(hdc, {det_rc.left + 8, ry, det_rc.right - 8, ry + lh}, l3, txt_sec, _font_mono)
				ry += lh + 1

				if _inspected.has_event {
					ev_det := ow.read_fixed_str(_inspected.event.detail[:])
					l4 := fmt.tprintf("Event Log: [%s] %s", ow.event_kind_name(_inspected.event.kind), ev_det)
					_draw_text_rect(hdc, {det_rc.left + 8, ry, det_rc.right - 8, min(ry + lh, det_rc.bottom - 2)}, l4, txt_muted, _font_small)
				}
			} else if _inspected.has_event {
				ev := _inspected.event
				cat := ow.read_fixed_str(ev.category[:])
				det := ow.read_fixed_str(ev.detail[:])
				l1 := fmt.tprintf("EVENT FORENSICS  #%d @ %.2fs  |  Kind: %s  |  Phase: %s  |  Duration: %.2f ms",
					ev.frame_number, ev.elapsed_ms / 1000.0, ow.event_kind_name(ev.kind), ow.phase_name(ev.phase), ev.duration_ms)
				_draw_text_rect(hdc, {det_rc.left + 8, ry, _btn_close_inspect.left - 6, ry + lh}, l1, col_acc, _font_bold)
				ry += lh + 2

				l2 := fmt.tprintf("Category: %s  |  Detail: %s", cat != "" ? cat : "-", det)
				_draw_text_rect(hdc, {det_rc.left + 8, ry, det_rc.right - 8, ry + lh}, l2, txt_prim, _font_mono)
				ry += lh + 2

				trig := string(_inspected.trigger_buf[:_inspected.trigger_len])
				_draw_text_rect(hdc, {det_rc.left + 8, ry, det_rc.right - 8, min(ry + lh, det_rc.bottom - 2)}, fmt.tprintf("Prior Action: %s", trig), txt_sec, _font_mono)
			}
			list_top = det_rc.bottom + 5
		}

		row_h    := max(_scale_px(17, zoom), 14)
		avail_h  := max(ey1 - 4 - list_top, 0)
		max_rows := clamp(int(avail_h / row_h), 1, MAX_VISIBLE_EVENT_ROWS)
		ev_total := len(ev_list)

		_timeline_hit_rc = {card_x0 + 6, list_top, card_x1 - 14, ey1 - 4}

		// Auto-scroll timeline to reveal the culprit row when hovering a spike in Card 1!
		max_scroll := max(ev_total - max_rows, 0)
		if auto_sync_ev_idx >= 0 && ev_total > 0 {
			// Rows render newest-first: row offset `r` corresponds to `ei = (ev_total - 1) - (_timeline_scroll + r)`.
			dist_from_newest := (ev_total - 1) - auto_sync_ev_idx
			if dist_from_newest < _timeline_scroll {
				_timeline_scroll = dist_from_newest
			} else if dist_from_newest >= _timeline_scroll + max_rows {
				_timeline_scroll = dist_from_newest - max_rows + 1
			}
		}
		_timeline_scroll = clamp(_timeline_scroll, 0, max_scroll)

		start_newest := (ev_total - 1) - _timeline_scroll
		first_ev     := max(start_newest - max_rows + 1, 0)
		row_y        := list_top
		for ei := start_newest; ei >= first_ev && _row_hit_count < MAX_VISIBLE_EVENT_ROWS; ei -= 1 {
			ev     := ev_list[ei]
			row_rc := win32.RECT{card_x0 + 8, row_y, card_x1 - 16, row_y + row_h}
			_row_hit_rects[_row_hit_count]  = row_rc
			_row_hit_ev_idx[_row_hit_count] = ei
			_row_hit_count += 1

			is_row_hov  := _pt_in_rect(_mouse_x, _mouse_y, row_rc)
			is_bar_sync := (ei == auto_sync_ev_idx) || (hov_bar_frame > 0 && ev.frame_number == hov_bar_frame)
			is_pinned   := _inspected.active && ((_inspected.has_event && _inspected.event.seq == ev.seq && ev.seq != 0) || (_inspected.frame_number == ev.frame_number && ev.kind == .Frame_Spike))

			if is_bar_sync || is_pinned {
				_fill_round_rect(hdc, row_rc, 3, _rgb(66, 52, 22), col_warn)
			} else if is_row_hov {
				_fill_round_rect(hdc, row_rc, 3, _rgb(32, 42, 58), col_acc)
			}

			// If user hovers a timeline row directly, highlight its matching bar in Card 1!
			if is_row_hov && _bar_hit_count > 0 && ev.frame_number > 0 {
				for bi in 0 ..< _bar_hit_count {
					if _bar_hit_samples[bi].frame_number == ev.frame_number {
						bx0 := _bar_hit_x0[bi]
						bx1 := max(_bar_hit_x1[bi], bx0 + 2)
						_fill_rect(hdc, {bx0, _plot_hit_rc.top, bx1, _plot_hit_rc.top + 4}, col_cyan)
						break
					}
				}
			}

			det  := ow.read_fixed_str(ev.detail[:])
			ecol := txt_sec
			#partial switch ev.kind {
			case .Frame_Spike:       ecol = col_warn
			case .Bookmark:          ecol = col_acc
			case .Session_Lifecycle: ecol = col_ok
			case .Hot_Reload:        ecol = col_purple
			case .Warning_Error:     ecol = col_err
			}
			if is_bar_sync || is_row_hov || is_pinned {
				ecol = txt_prim
			}
			prefix := is_bar_sync ? ">> " : "   "
			line := fmt.tprintf("%s[%6.1fs #%d] %-7s %s", prefix, ev.elapsed_ms / 1000.0, ev.frame_number, ow.event_kind_name(ev.kind), det)
			_draw_text_rect(hdc, {row_rc.left + 4, row_rc.top, row_rc.right - 4, row_rc.bottom}, line, ecol, _font_mono)
			row_y += row_h
		}

		// Scrollbar track & thumb on right side of Card 6 when events exceed visible rows
		if ev_total > max_rows && avail_h > 16 {
			sb_x0 := card_x1 - 12
			sb_x1 := card_x1 - 6
			_fill_rect(hdc, {sb_x0, list_top, sb_x1, ey1 - 6}, bg_well)
			track_h := max((ey1 - 6) - list_top, 10)
			thumb_h := clamp(i32(f32(max_rows) / f32(ev_total) * f32(track_h)), 12, track_h)
			scroll_frac := max_scroll > 0 ? f32(_timeline_scroll) / f32(max_scroll) : 0.0
			thumb_y := list_top + i32(scroll_frac * f32(track_h - thumb_h))
			_fill_rect(hdc, {sb_x0, thumb_y, sb_x1, thumb_y + thumb_h}, _rgb(84, 104, 134))
		}
	}
}
