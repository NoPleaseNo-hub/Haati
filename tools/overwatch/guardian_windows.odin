#+build windows
package overwatch_app

// =============================================================================
// Unified Wolf Guard Guardian, Hang Stack Walker, GDI Prompt & Crash Autopsy
// =============================================================================
// Runs inside `builds/Haati_Overwatch.exe --guardian` as a single tiny Win32
// daemon:
//   - Dormant `0.00% CPU` waiting on `[editor_process, vault_wake_event]` (~1 Hz)
//   - Monitors `heartbeat_ns` for main-thread hangs/deadlocks (skipping
//     `legit_blocking_depth > 0` and attached native debuggers)
//   - Captures remote symbolicated main-thread hang stacks via `DbgHelp`
//     `StackWalk64` (`logs/hang_<pid>.log` + `logs/hang_last.log`)
//   - Pops a zero-GPU Win32 GDI prompt (`Wait +10s` vs `Terminate & Resurrect`)
//   - Spills RAM Vault buffers to `logs/recovery/` (rolling max 3 crash sets)
//   - Writes Always-On Black-Box Crash Autopsies (`crash_autopsy_latest.md`)
//   - Attaches/detaches live Overwatch Flight Recorder SHM + GUI on demand!

import "base:intrinsics"
import "base:runtime"
import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:time"
import win32 "core:sys/windows"
import ow "haati:engine/overwatch_ipc"

foreign import dbghelp "system:Dbghelp.lib"

@(private = "file")
IMAGE_FILE_MACHINE_AMD64 :: win32.DWORD(0x8664)
@(private = "file")
CONTEXT_AMD64_FULL       :: win32.DWORD(0x0010000B)
@(private = "file")
SYMOPT_UNDNAME           :: win32.DWORD(0x00000002)
@(private = "file")
QS_ALLINPUT_FLAGS        :: win32.DWORD(0x04FF)

@(private = "file")
ADDRESS_MODE :: enum i32 {
	AddrMode1616 = 0,
	AddrMode1632 = 1,
	AddrModeReal = 2,
	AddrModeFlat = 3,
}

@(private = "file")
ADDRESS64 :: struct {
	Offset:  win32.DWORD64,
	Segment: win32.WORD,
	Mode:    ADDRESS_MODE,
}

@(private = "file")
KDHELP64 :: struct {
	Thread:                         win32.DWORD64,
	ThCallbackStack:                win32.DWORD,
	ThCallbackBStore:               win32.DWORD,
	NextCallback:                   win32.DWORD,
	FramePointer:                   win32.DWORD,
	KiCallUserMode:                 win32.DWORD64,
	KeUserCallbackDispatcher:       win32.DWORD64,
	SystemRangeStart:               win32.DWORD64,
	KiUserExceptionDispatcher:      win32.DWORD64,
	StackBase:                      win32.DWORD64,
	StackLimit:                     win32.DWORD64,
	BuildVersion:                   win32.DWORD,
	RetpolineStubFunctionTableSize: win32.DWORD,
	RetpolineStubFunctionTable:     win32.DWORD64,
	RetpolineStubOffset:            win32.DWORD,
	RetpolineStubSize:              win32.DWORD,
	Reserved0:                      [2]win32.DWORD64,
}

@(private = "file")
STACKFRAME64 :: struct {
	AddrPC:         ADDRESS64,
	AddrReturn:     ADDRESS64,
	AddrFrame:      ADDRESS64,
	AddrStack:      ADDRESS64,
	AddrBStore:     ADDRESS64,
	FuncTableEntry: win32.PVOID,
	Params:         [4]win32.DWORD64,
	Far:            win32.BOOL,
	Virtual:        win32.BOOL,
	Reserved:       [3]win32.DWORD64,
	KdHelp:         KDHELP64,
}

#assert(size_of(STACKFRAME64) == 264)

@(default_calling_convention = "system")
foreign dbghelp {
	StackWalk64 :: proc(
		MachineType:              win32.DWORD,
		hProcess:                 win32.HANDLE,
		hThread:                  win32.HANDLE,
		StackFrame:               ^STACKFRAME64,
		ContextRecord:            win32.PVOID,
		ReadMemoryRoutine:        win32.PVOID,
		FunctionTableAccessRoutine: win32.PVOID,
		GetModuleBaseRoutine:     win32.PVOID,
		TranslateAddress:         win32.PVOID,
	) -> win32.BOOL ---
	SymFunctionTableAccess64 :: proc(hProcess: win32.HANDLE, AddrBase: win32.DWORD64) -> win32.PVOID ---
	SymGetModuleBase64       :: proc(hProcess: win32.HANDLE, qwAddr: win32.DWORD64) -> win32.DWORD64 ---
}

@(private = "file")
_Hang_Prompt_State :: struct {
	hwnd:           win32.HWND,
	cls_reg:        bool,
	btn_wait:       win32.RECT,
	btn_kill:       win32.RECT,
	want_wait:      bool,
	want_kill:      bool,
	editor_pid:     u32,
	stall_ms:       f64,
	phase_str:      string,
	label_str:      string,
	top_frame_str:  string,
}

@(private = "file")
_hp: _Hang_Prompt_State

@(private = "file")
_hang_prompt_is_open :: proc() -> bool {
	return _hp.hwnd != nil && bool(win32.IsWindow(_hp.hwnd))
}

@(private = "file")
_hang_prompt_close :: proc() {
	if _hp.hwnd != nil && bool(win32.IsWindow(_hp.hwnd)) {
		win32.DestroyWindow(_hp.hwnd)
	}
	_hp.hwnd = nil
}

@(private = "file")
_hang_prompt_open :: proc() {
	if _hang_prompt_is_open() {
		win32.ShowWindow(_hp.hwnd, win32.SW_SHOW)
		win32.InvalidateRect(_hp.hwnd, nil, false)
		return
	}
	gdi_ensure_fonts()
	hinst := win32.HANDLE(win32.GetModuleHandleW(nil))
	cls_name: cstring16 = "HaatiWolfGuardHangPromptClass"
	if !_hp.cls_reg {
		wc: win32.WNDCLASSEXW
		wc.cbSize        = size_of(win32.WNDCLASSEXW)
		wc.style         = win32.CS_HREDRAW | win32.CS_VREDRAW
		wc.lpfnWndProc   = _hang_prompt_wnd_proc
		wc.hInstance     = win32.HINSTANCE(hinst)
		wc.hCursor       = win32.LoadCursorA(nil, win32.IDC_ARROW)
		wc.lpszClassName = cls_name
		win32.RegisterClassExW(&wc)
		_hp.cls_reg = true
	}

	hwnd := win32.CreateWindowExW(
		win32.WS_EX_TOPMOST,
		cls_name,
		"Haati Wolf Guard — Main Thread Frozen",
		win32.WS_OVERLAPPED | win32.WS_CAPTION | win32.WS_SYSMENU | win32.WS_VISIBLE,
		160, 160, 560, 235,
		nil, nil, win32.HINSTANCE(hinst), nil,
	)
	_hp.hwnd = hwnd
	if hwnd != nil {
		win32.ShowWindow(hwnd, win32.SW_SHOW)
		win32.ShowWindow(hwnd, win32.SW_SHOW)
		win32.UpdateWindow(hwnd)
	}
}

@(private = "file")
_hang_prompt_wnd_proc :: proc "system" (hwnd: win32.HWND, msg: win32.UINT, wparam: win32.WPARAM, lparam: win32.LPARAM) -> win32.LRESULT {
	context = runtime.default_context()
	switch msg {
	case win32.WM_LBUTTONDOWN:
		mx := i32(i16(lparam & 0xFFFF))
		my := i32(i16((lparam >> 16) & 0xFFFF))
		if mx >= _hp.btn_wait.left && mx <= _hp.btn_wait.right && my >= _hp.btn_wait.top && my <= _hp.btn_wait.bottom {
			_hp.want_wait = true
		} else if mx >= _hp.btn_kill.left && mx <= _hp.btn_kill.right && my >= _hp.btn_kill.top && my <= _hp.btn_kill.bottom {
			_hp.want_kill = true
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
			_paint_hang_prompt(mem_dc, w, h)
			win32.BitBlt(hdc, 0, 0, w, h, mem_dc, 0, 0, win32.SRCCOPY)
			win32.SelectObject(mem_dc, old_bm)
			win32.DeleteObject(win32.HGDIOBJ(bmp))
			win32.DeleteDC(mem_dc)
		}
		win32.EndPaint(hwnd, &ps)
		return 0

	case win32.WM_CLOSE:
		_hp.want_wait = true
		return 0

	case win32.WM_DESTROY:
		if _hp.hwnd == hwnd {
			_hp.hwnd = nil
		}
		return 0
	}
	return win32.DefWindowProcW(hwnd, msg, wparam, lparam)
}

@(private = "file")
_paint_hang_prompt :: proc(hdc: win32.HDC, w, h: i32) {
	win32.SetBkMode(hdc, win32.BKMODE(OW_BK_TRANSPARENT))
	_fill_rect(hdc, {0, 0, w, h}, _rgb(18, 20, 26))
	_fill_rect(hdc, {10, 10, w - 10, 48}, _rgb(44, 24, 28))
	_draw_text(hdc, 20, 18, fmt.tprintf("Haati Main Thread Unresponsive (%.1fs)  |  PID %d", _hp.stall_ms / 1000.0, _hp.editor_pid), _rgb(255, 198, 92), _font_bold)

	_fill_rect(hdc, {10, 56, w - 10, h - 58}, _rgb(26, 29, 38))
	_draw_text(hdc, 20, 66, fmt.tprintf("Stuck Phase: %s  (%s)", _hp.phase_str, _hp.label_str != "" ? _hp.label_str : "-"), _rgb(232, 238, 248), _font_ui)
	_draw_text(hdc, 20, 90, fmt.tprintf("Top Frame: %s", _hp.top_frame_str != "" ? _hp.top_frame_str : "(walking stack...)"), _rgb(120, 196, 255), _font_mono)
	_draw_text(hdc, 20, 114, "Terminating will trigger Wolf Guard Vault Resurrection + Script Quarantine.", _rgb(156, 166, 184), _font_ui)

	_hp.btn_wait = {16, h - 46, 210, h - 12}
	_hp.btn_kill = {224, h - 46, w - 16, h - 12}
	_fill_rect(hdc, _hp.btn_wait, _rgb(40, 52, 74))
	_draw_text(hdc, _hp.btn_wait.left + 26, _hp.btn_wait.top + 8, "Wait Longer (+10s)", _rgb(220, 232, 248), _font_ui)
	_fill_rect(hdc, _hp.btn_kill, _rgb(138, 36, 44))
	_draw_text(hdc, _hp.btn_kill.left + 28, _hp.btn_kill.top + 8, "Terminate & Resurrect From Vault", _rgb(255, 224, 224), _font_bold)
}

@(private = "file")
_Aligned_Context :: struct #align(16) {
	ctx: win32.CONTEXT,
}

@(private = "file")
_Sym_Buffer :: struct #align(8) {
	raw: [size_of(win32.SYMBOL_INFOW) + 256 * size_of(win32.WCHAR)]u8,
}

@(private = "file")
_walk_remote_thread_pcs :: proc(h_proc: win32.HANDLE, tid: u32, pcs: []u64) -> (pc_count: int, capture_note: string) {
	if tid == 0 {
		return 0, "thread_id is 0"
	}
	access := win32.DWORD(win32.THREAD_SUSPEND_RESUME | win32.THREAD_GET_CONTEXT | win32.THREAD_QUERY_INFORMATION)
	h_thread := win32.OpenThread(access, win32.FALSE, win32.DWORD(tid))
	if h_thread == nil || h_thread == win32.INVALID_HANDLE_VALUE {
		return 0, fmt.tprintf("OpenThread(tid=%d) failed (err=%d)", tid, win32.GetLastError())
	}
	defer win32.CloseHandle(h_thread)

	if win32.SuspendThread(h_thread) == win32.DWORD(0xFFFF_FFFF) {
		return 0, fmt.tprintf("SuspendThread(tid=%d) failed (err=%d)", tid, win32.GetLastError())
	}
	resumed := false
	defer if !resumed {
		_ = win32.ResumeThread(h_thread)
	}

	aligned: _Aligned_Context
	aligned.ctx.ContextFlags = CONTEXT_AMD64_FULL
	if win32.GetThreadContext(h_thread, &aligned.ctx) != win32.FALSE {
		sf: STACKFRAME64
		sf.AddrPC.Offset    = aligned.ctx.Rip
		sf.AddrPC.Mode      = .AddrModeFlat
		sf.AddrFrame.Offset = aligned.ctx.Rbp
		sf.AddrFrame.Mode   = .AddrModeFlat
		sf.AddrStack.Offset = aligned.ctx.Rsp
		sf.AddrStack.Mode   = .AddrModeFlat

		fn_access := rawptr(SymFunctionTableAccess64)
		mod_base  := rawptr(SymGetModuleBase64)
		for frame_i := 0; frame_i < len(pcs); frame_i += 1 {
			ok_walk := StackWalk64(
				IMAGE_FILE_MACHINE_AMD64,
				h_proc,
				h_thread,
				&sf,
				&aligned.ctx,
				nil,
				fn_access,
				mod_base,
				nil,
			)
			if ok_walk == win32.FALSE || sf.AddrPC.Offset == 0 {
				break
			}
			pcs[pc_count] = u64(sf.AddrPC.Offset)
			pc_count += 1
			if sf.AddrReturn.Offset == 0 do break
		}
		if pc_count == 0 {
			pcs[0] = u64(aligned.ctx.Rip)
			pc_count = 1
		}
	} else {
		capture_note = fmt.tprintf("GetThreadContext(tid=%d) failed (err=%d)", tid, win32.GetLastError())
	}

	_ = win32.ResumeThread(h_thread)
	resumed = true
	return pc_count, capture_note
}

@(private = "file")
_format_remote_stack :: proc(
	b:            ^strings.Builder,
	h_proc:       win32.HANDLE,
	syms_ready:   bool,
	pcs:          []u64,
	engine_root:  string,
	project_root: string,
) -> (first_any_frame, first_user_frame: string, mentions_job_wait: bool, is_idle_wait: bool) {
	if len(pcs) == 0 {
		fmt.sbprintln(b, "  (no frames walked)")
		return "", "", false, false
	}
	sym_storage: _Sym_Buffer
	line_info: win32.IMAGEHLP_LINEW64
	for addr, i in pcs {
		sym_name := ""
		file_loc := ""
		if syms_ready {
			sym_storage = {}
			sym := cast(^win32.SYMBOL_INFOW)&sym_storage.raw[0]
			sym.SizeOfStruct = size_of(win32.SYMBOL_INFOW)
			sym.MaxNameLen   = 255
			disp64: win32.DWORD64 = 0
			if win32.SymFromAddrW(h_proc, win32.DWORD64(addr), &disp64, sym) != win32.FALSE && sym.NameLen > 0 {
				name_u16 := (cast([^]u16)&sym.Name[0])[:sym.NameLen]
				if decoded, derr := win32.utf16_to_utf8(name_u16, context.temp_allocator); derr == nil {
					sym_name = decoded
				}
			}
			line_info = {}
			line_info.SizeOfStruct = size_of(win32.IMAGEHLP_LINEW64)
			disp32: win32.DWORD = 0
			if win32.SymGetLineFromAddrW64(h_proc, win32.DWORD64(addr), &disp32, &line_info) != win32.FALSE && line_info.FileName != nil {
				if df, derr := win32.wstring_to_utf8(line_info.FileName, -1, context.temp_allocator); derr == nil && df != "" {
					red_df := ow.redact_report_path(df, engine_root, project_root, context.temp_allocator)
					file_loc = fmt.tprintf(" (%s:%d)", red_df, line_info.LineNumber)
				}
			}
		}

		if i == 0 && sym_name != "" {
			if strings.contains(sym_name, "NtWaitFor") ||
			   strings.contains(sym_name, "NtDelayExecution") ||
			   strings.contains(sym_name, "WaitForSingleObject") ||
			   strings.contains(sym_name, "WaitForMultipleObjects") {
				is_idle_wait = true
			}
		}
		if sym_name != "" && strings.contains(sym_name, "job_wait") {
			mentions_job_wait = true
		}

		frame_desc := sym_name != "" ? fmt.tprintf("%s%s", sym_name, file_loc) : fmt.tprintf("0x%016X", addr)
		fmt.sbprintfln(b, "  #%02d  0x%016X  %s", i, addr, frame_desc)
		if first_any_frame == "" {
			first_any_frame = frame_desc
		}
		if first_user_frame == "" && file_loc != "" {
			first_user_frame = frame_desc
		}
	}
	return first_any_frame, first_user_frame, mentions_job_wait, is_idle_wait
}

@(private = "file")
_append_busy_worker_stacks :: proc(
	b:              ^strings.Builder,
	h_proc:         win32.HANDLE,
	editor_pid:     u32,
	main_thread_id: u32,
	syms_ready:     bool,
	engine_root:    string,
	project_root:   string,
) {
	snap := win32.CreateToolhelp32Snapshot(win32.TH32CS_SNAPTHREAD, 0)
	if snap == nil || snap == win32.INVALID_HANDLE_VALUE do return
	defer win32.CloseHandle(snap)

	te: win32.THREADENTRY32
	te.dwSize = size_of(win32.THREADENTRY32)
	if win32.Thread32First(snap, &te) == win32.FALSE do return

	emitted := 0
	for {
		if te.th32OwnerProcessID == win32.DWORD(editor_pid) && u32(te.th32ThreadID) != main_thread_id {
			w_pcs: [24]u64
			w_count, _ := _walk_remote_thread_pcs(h_proc, u32(te.th32ThreadID), w_pcs[:])
			if w_count > 0 {
				tmp_b := strings.builder_make(0, 1024, context.temp_allocator)
				_, _, _, is_idle := _format_remote_stack(&tmp_b, h_proc, syms_ready, w_pcs[:w_count], engine_root, project_root)
				if !is_idle {
					if emitted == 0 {
						fmt.sbprintln(b, "")
						fmt.sbprintln(b, "Active Non-Idle Sibling / Worker Threads (main thread blocked in job_wait):")
					}
					fmt.sbprintfln(b, "Worker Thread TID %d:", te.th32ThreadID)
					strings.write_string(b, strings.to_string(tmp_b))
					emitted += 1
					if emitted >= 6 do break
				}
			}
		}
		if win32.Thread32Next(snap, &te) == win32.FALSE do break
	}
}

// Briefly suspends `main_thread_id`, captures its callstack via DbgHelp `StackWalk64`,
// immediately resumes the thread, then writes symbolicated `logs/hang_<pid>.log` & `hang_last.log`.
capture_remote_thread_hang_stack :: proc(
	h_proc:         win32.HANDLE,
	editor_pid:     u32,
	main_thread_id: u32,
	logs_base_dir:  string,
	phase:          ow.Overwatch_Phase,
	label:          string,
	stall_ms:       f64,
	allocator       := context.temp_allocator,
	engine_root:    string = "",
	project_root:   string = "",
) -> (top_frame: string, full_log: string) {
	pcs: [48]u64

	// Initialize DbgHelp BEFORE suspending the target thread to avoid holding/contenting locks while suspended.
	_ = win32.SymSetOptions(win32.SYMOPT_LOAD_LINES | win32.SYMOPT_DEFERRED_LOADS | SYMOPT_UNDNAME)
	syms_ready := bool(win32.SymInitialize(h_proc, nil, win32.TRUE))
	defer if syms_ready {
		_ = win32.SymCleanup(h_proc)
	}

	pc_count, capture_note := _walk_remote_thread_pcs(h_proc, main_thread_id, pcs[:])

	b := strings.builder_make(0, 4096, context.temp_allocator)
	fmt.sbprintfln(&b, "Haati Wolf Guard Main-Thread Hang Report")
	fmt.sbprintfln(&b, "PID: %d | Main Thread ID: %d", editor_pid, main_thread_id)
	fmt.sbprintfln(&b, "Stall Duration: %.1f ms", stall_ms)
	fmt.sbprintfln(&b, "In-Flight Phase: %s (%s)", ow.phase_name(phase), label != "" ? label : "-")
	if capture_note != "" {
		fmt.sbprintfln(&b, "Capture Note: %s", capture_note)
	}
	fmt.sbprintln(&b, "")
	fmt.sbprintln(&b, "Stack Trace (Captured Out-of-Process via DbgHelp StackWalk64):")

	first_any_frame, first_user_frame, mentions_job_wait, _ := _format_remote_stack(&b, h_proc, syms_ready, pcs[:pc_count], engine_root, project_root)
	if mentions_job_wait {
		_append_busy_worker_stacks(&b, h_proc, editor_pid, main_thread_id, syms_ready, engine_root, project_root)
	}

	logs_dir, _ := filepath.join({logs_base_dir, "logs"}, context.temp_allocator)
	_ = os.make_directory_all(logs_dir)
	txt := ow.redact_report_text(strings.to_string(b), engine_root, project_root, context.temp_allocator)
	hang_pid_path, _  := filepath.join({logs_dir, fmt.tprintf("hang_%d.log", editor_pid)}, context.temp_allocator)
	hang_last_path, _ := filepath.join({logs_dir, "hang_last.log"}, context.temp_allocator)
	_ = os.write_entire_file(hang_pid_path, transmute([]u8)txt)
	_ = os.write_entire_file(hang_last_path, transmute([]u8)txt)

	chosen_top := first_user_frame != "" ? first_user_frame : first_any_frame
	if chosen_top == "" {
		chosen_top = ow.phase_name(phase)
	}
	chosen_top = ow.redact_report_text(chosen_top, engine_root, project_root, context.temp_allocator)
	return strings.clone(chosen_top, allocator), strings.clone(txt, allocator)
}

@(private = "file")
_pump_win32_messages :: proc() {
	msg: win32.MSG
	for win32.PeekMessageW(&msg, nil, 0, 0, win32.PM_REMOVE) != win32.FALSE {
		win32.TranslateMessage(&msg)
		win32.DispatchMessageW(&msg)
	}
}

run_unified_guardian :: proc(cfg: Guardian_Config) -> int {
	if cfg.editor_pid <= 0 || cfg.vault_name == "" do return 0

	m, mok := ow.vault_shm_open(cfg.vault_name)
	if !mok || m.header == nil {
		return 0
	}
	defer ow.vault_shm_close(&m)

	hdr := m.header
	if hdr.magic != ow.WD_VAULT_MAGIC do return 0
	intrinsics.atomic_store_explicit(&hdr.guardian_attached, 1, .Release)
	intrinsics.atomic_store_explicit(&hdr.guardian_pid, u32(os.get_pid()), .Release)

	proc_access := win32.PROCESS_QUERY_INFORMATION | win32.PROCESS_VM_READ | win32.SYNCHRONIZE | win32.PROCESS_TERMINATE
	h_proc := win32.OpenProcess(proc_access, win32.FALSE, win32.DWORD(cfg.editor_pid))
	if h_proc == nil || h_proc == win32.INVALID_HANDLE_VALUE {
		fallback_access := win32.PROCESS_QUERY_LIMITED_INFORMATION | win32.SYNCHRONIZE | win32.PROCESS_TERMINATE
		h_proc = win32.OpenProcess(fallback_access, win32.FALSE, win32.DWORD(cfg.editor_pid))
	}
	if h_proc == nil || h_proc == win32.INVALID_HANDLE_VALUE {
		return 0
	}
	defer win32.CloseHandle(h_proc)

	logs_base_dir := resolve_logs_base_dir(cfg.repo_root, context.allocator)
	defer delete(logs_base_dir)

	g_session.guardian_mode = true
	live_session_open := false
	last_ow_seq := u32(0)
	last_gui_paint_tick := time.tick_now()
	last_hang_paint_tick := time.tick_now()

	snooze_until_ns := i64(0)
	hang_captured := false
	hang_killed := false
	hang_stall_ms := f64(0)
	last_hang_top := ""
	last_hang_excerpt := ""
	defer {
		delete(last_hang_top)
		delete(last_hang_excerpt)
	}

	wait_handles: [2]win32.HANDLE
	handle_count: win32.DWORD = 1
	wait_handles[0] = h_proc
	if m.wake_event != nil && m.wake_event != win32.INVALID_HANDLE_VALUE {
		wait_handles[1] = m.wake_event
		handle_count = 2
	}

	for {
		// 1. Check if monitored editor process has terminated
		if win32.WaitForSingleObject(h_proc, 0) != win32.WAIT_TIMEOUT {
			break
		}

		// 2. Check dynamic Overwatch SHM attach/detach commands from editor Corner Island
		ow_seq := intrinsics.atomic_load_explicit(&hdr.live_ow_seq, .Acquire)
		if ow_seq != last_ow_seq {
			last_ow_seq = ow_seq
			want_active := intrinsics.atomic_load_explicit(&hdr.live_ow_active, .Acquire) != 0
			want_gui    := intrinsics.atomic_load_explicit(&hdr.live_ow_show_gui, .Acquire) != 0
			shm_name    := ow.read_fixed_str(hdr.live_ow_shm_name[:])
			if want_active {
				if shm_name != "" && session_begin_live(&g_session, shm_name, u32(cfg.editor_pid), cfg.repo_root) {
					live_session_open = true
					if !cfg.headless && want_gui {
						_ = overwatch_gui_open_window(&g_session)
					}
				}
			} else {
				if live_session_open {
					session_request_stop(&g_session)
					session_finalize(&g_session)
					live_session_open = false
				}
				overwatch_gui_close_window()
			}
		}

		// 3. Pump live Overwatch SHM ring & GDI dashboard if recording
		if live_session_open {
			session_poll_and_drain(&g_session)
			if g_session.health == .Stopped || g_session.health == .Crashed {
				session_finalize(&g_session)
				live_session_open = false
				overwatch_gui_close_window()
			} else if overwatch_gui_is_open() && time.duration_milliseconds(time.tick_since(last_gui_paint_tick)) >= 66.0 {
				last_gui_paint_tick = time.tick_now()
				overwatch_gui_invalidate()
			}
		}

		// 4. Deadlock / Infinite-Loop / GPU-Hang Wolf Guard check
		hb_ns     := intrinsics.atomic_load_explicit(&hdr.heartbeat_ns, .Acquire)
		blk_depth := intrinsics.atomic_load_explicit(&hdr.legit_blocking_depth, .Acquire)
		clean     := intrinsics.atomic_load_explicit(&hdr.clean_exit, .Acquire) != 0
		if clean {
			break
		}
		is_dbg    := ow.is_process_being_debugged(u32(cfg.editor_pid))
		now_ns    := time.tick_now()._nsec
		stall_ms  := hb_ns > 0 ? f64(now_ns - hb_ns) / 1_000_000.0 : 0.0
		stalled   := hb_ns > 0 && blk_depth <= 0 && !clean && !is_dbg && stall_ms >= f64(cfg.hang_timeout_ms)

		if !stalled {
			if _hang_prompt_is_open() {
				_hang_prompt_close()
			}
			hang_captured = false
			_hp.want_wait = false
			_hp.want_kill = false
		} else if now_ns >= snooze_until_ns {
			hang_stall_ms = stall_ms
			stuck_phase := ow.Overwatch_Phase(intrinsics.atomic_load_explicit(&hdr.inflight_phase, .Acquire))
			stuck_label := ow.read_fixed_str(hdr.inflight_label[:])
			if !hang_captured {
				tid := intrinsics.atomic_load_explicit(&hdr.main_thread_id, .Acquire)
				crashed_proj := guardian_extract_project_root(cfg)
				top_f, full_l := capture_remote_thread_hang_stack(
					h_proc,
					u32(cfg.editor_pid),
					tid,
					logs_base_dir,
					stuck_phase,
					stuck_label,
					stall_ms,
					context.allocator,
					cfg.repo_root,
					crashed_proj,
				)
				delete(last_hang_top)
				delete(last_hang_excerpt)
				last_hang_top     = top_f
				last_hang_excerpt = full_l
				hang_captured     = true
			}

			if cfg.auto_kill_hang || _hp.want_kill {
				_hp.want_kill = false
				hang_killed = true
				intrinsics.atomic_store_explicit(&hdr.hang_kill_requested, 1, .Release)
				_hang_prompt_close()
				_ = win32.TerminateProcess(h_proc, ow.WD_HANG_EXIT_CODE)
				break
			}

			if _hp.want_wait {
				_hp.want_wait = false
				snooze_until_ns = time.tick_now()._nsec + i64(10 * time.Second)
				_hang_prompt_close()
			} else if !cfg.headless {
				_hp.editor_pid    = u32(cfg.editor_pid)
				_hp.stall_ms      = stall_ms
				_hp.phase_str     = ow.phase_name(stuck_phase)
				_hp.label_str     = stuck_label
				_hp.top_frame_str = last_hang_top
				if !_hang_prompt_is_open() {
					_hang_prompt_open()
					last_hang_paint_tick = time.tick_now()
				} else if time.duration_milliseconds(time.tick_since(last_hang_paint_tick)) >= 250.0 {
					last_hang_paint_tick = time.tick_now()
					win32.InvalidateRect(_hp.hwnd, nil, false)
				}
			}
		}

		// 5. Pump Win32 UI events and sleep efficiently
		if !cfg.headless {
			_pump_win32_messages()
		}
		any_ui := live_session_open || overwatch_gui_is_open() || _hang_prompt_is_open()
		wait_ms: win32.DWORD = any_ui ? 16 : win32.DWORD(clamp(cfg.hang_timeout_ms / 3, 25, 1000))
		if !cfg.headless {
			_ = win32.MsgWaitForMultipleObjects(handle_count, &wait_handles[0], win32.FALSE, wait_ms, QS_ALLINPUT_FLAGS)
			_pump_win32_messages()
		} else {
			_ = win32.WaitForMultipleObjects(handle_count, &wait_handles[0], win32.FALSE, wait_ms)
		}
		free_all(context.temp_allocator)
	}

	_hang_prompt_close()
	overwatch_gui_close_window()

	if live_session_open {
		session_poll_and_drain(&g_session)
		session_finalize(&g_session)
		live_session_open = false
	}
	session_reset_for_reuse(&g_session)

	was_hang_kill := hang_killed || intrinsics.atomic_load_explicit(&hdr.hang_kill_requested, .Acquire) != 0
	if intrinsics.atomic_load_explicit(&hdr.clean_exit, .Acquire) != 0 && !was_hang_kill {
		return 0
	}

	// Wait briefly until kernel confirms process exit code
	_ = win32.WaitForSingleObject(h_proc, 1000)
	exit_code: win32.DWORD = 0
	_ = win32.GetExitCodeProcess(h_proc, &exit_code)

	if exit_code == 0 && !was_hang_kill {
		return 0
	}

	// Unexpected crash or confirmed hang kill: spill recovery, write autopsy, and resurrect editor.
	guardian_handle_crash_and_resurrect(&m, cfg, logs_base_dir, u32(exit_code), was_hang_kill, hang_stall_ms, last_hang_excerpt)
	return 0
}
