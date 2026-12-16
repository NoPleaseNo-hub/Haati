#+build !darwin
#+build !linux
package crash_journal

// Windows Crash Journal: `SetUnhandledExceptionFilter` (+ stack-overflow VEH),
// SIGABRT, `RtlCaptureStackBackTrace` + `DbgHelp` symbolication (`SymFromAddrW`
// / `SymGetLineFromAddrW64`), and zero-heap Win32 `WriteFile` flushing to both
// `logs/crash_<pid>.log` and `logs/crash_last.log`.

import "base:intrinsics"
import "base:runtime"
import "core:c"
import "core:c/libc"
import "core:sync"
import "core:unicode/utf16"
import win32 "core:sys/windows"

foreign import kernel32 "system:Kernel32.lib"
foreign import dbghelp "system:Dbghelp.lib"
when ODIN_OS == .Windows {
	foreign import ucrt "system:libucrt.lib"
}

SYMOPT_UNDNAME :: win32.DWORD(0x00000002)

@(default_calling_convention = "system")
foreign kernel32 {
	RtlCaptureStackBackTrace :: proc(
		FramesToSkip:    win32.DWORD,
		FramesToCapture: win32.DWORD,
		BackTrace:       [^]rawptr,
		BackTraceHash:   ^win32.DWORD,
	) -> win32.WORD ---
	SetThreadStackGuarantee :: proc(StackSizeInBytes: ^win32.ULONG) -> win32.BOOL ---
	IsDebuggerPresent :: proc() -> win32.BOOL ---
}

when ODIN_OS == .Windows {
	@(default_calling_convention = "c")
	foreign ucrt {
		_resetstkoflw :: proc() -> c.int ---
	}
}

@(default_calling_convention = "system")
foreign dbghelp {
	SymRefreshModuleList :: proc(hProcess: win32.HANDLE) -> win32.BOOL ---
}

@(private = "file")
_win_veh_handle: rawptr
@(private = "file")
_win_veh_installed: i32
@(private = "file")
_sigabrt_handler_installed: i32
@(private = "file")
_syms_ready: bool
@(private = "file")
_in_stack_overflow: bool
@(private = "file")
_win_path_w: [512]u16
@(private = "file")
_win_last_path_w: [512]u16
@(private = "file")
_dbghelp_busy: i32
@(private = "file")
_sym_buf: [(size_of(win32.SYMBOL_INFOW) + 256 * size_of(u16) + 7) / 8]u64
@(private = "file")
_line_info: win32.IMAGEHLP_LINEW64

@(private = "file")
_dbghelp_try_lock :: proc "contextless" () -> bool {
	_, ok := intrinsics.atomic_compare_exchange_strong_explicit(&_dbghelp_busy, 0, 1, .Acquire, .Relaxed)
	return ok
}

@(private = "file")
_dbghelp_lock :: proc() {
	for !_dbghelp_try_lock() {
		when ODIN_OS == .Windows {
			win32.Sleep(0)
		}
	}
}

@(private = "file")
_dbghelp_unlock :: proc "contextless" () {
	intrinsics.atomic_store_explicit(&_dbghelp_busy, 0, .Release)
}

@(private = "file")
_copy_utf8_to_w :: proc(dst: []u16, src: []byte) {
	if len(dst) == 0 do return
	n := utf16.encode_string(dst[:len(dst) - 1], string(src))
	dst[n] = 0
}

@(private = "package")
_os_sync_crash_paths :: proc() {
	when ODIN_OS == .Windows {
		if _crash.path_len > 0 {
			_copy_utf8_to_w(_win_path_w[:], _crash.path[:_crash.path_len])
		} else {
			_win_path_w[0] = 0
		}
		if _crash.last_path_len > 0 {
			_copy_utf8_to_w(_win_last_path_w[:], _crash.last_path[:_crash.last_path_len])
		} else {
			_win_last_path_w[0] = 0
		}
	}
}

init :: proc(version := "", log_dir := "") {
	if _crash_common_init(version, log_dir) do return

	when ODIN_OS == .Windows {
		_os_sync_crash_paths()
		win32.SymSetOptions(win32.SYMOPT_LOAD_LINES | win32.SYMOPT_DEFERRED_LOADS | SYMOPT_UNDNAME)
		_syms_ready = bool(win32.SymInitialize(win32.GetCurrentProcess(), nil, win32.TRUE))
		// Primary fatal handler: UnhandledExceptionFilter avoids first-chance
		// exceptions caught intentionally by drivers or OS libraries.
		win32.SetUnhandledExceptionFilter(_win_unhandled_filter)
		// Stack overflow cannot unwind to the top-level filter, so keep a
		// narrow VEH strictly for EXCEPTION_STACK_OVERFLOW.
		if _, won := intrinsics.atomic_compare_exchange_strong_explicit(&_win_veh_installed, 0, 1, .Acq_Rel, .Acquire); won {
			_win_veh_handle = win32.AddVectoredExceptionHandler(1, _win_veh_handler)
		}
	}
	if _, won := intrinsics.atomic_compare_exchange_strong_explicit(&_sigabrt_handler_installed, 0, 1, .Acq_Rel, .Acquire); won {
		libc.signal(libc.SIGABRT, _c_sigabrt_handler)
	}
}

refresh_symbols :: proc() {
	when ODIN_OS == .Windows {
		_dbghelp_lock()
		defer _dbghelp_unlock()
		if _syms_ready {
			_ = SymRefreshModuleList(win32.GetCurrentProcess())
		}
	}
}

@(private = "package")
_resolve_sandbox_fault_symbols :: proc(f: ^Sandbox_Fault_Info) {
	when ODIN_OS == .Windows {
		if f == nil || f.fault_pc == 0 || (f.file_len > 0 && f.proc_len > 0) do return
		_dbghelp_lock()
		defer _dbghelp_unlock()
		if !_syms_ready do return

		proc_h := win32.GetCurrentProcess()
		_sym_buf = {}
		sym := (^win32.SYMBOL_INFOW)(raw_data(_sym_buf[:]))
		sym.SizeOfStruct = size_of(win32.SYMBOL_INFOW)
		sym.MaxNameLen   = 255
		disp64: win32.DWORD64 = 0
		if f.proc_len == 0 && win32.SymFromAddrW(proc_h, win32.DWORD64(f.fault_pc), &disp64, sym) != win32.FALSE {
			f.proc_len = _copy_utf8_from_utf16(f.proc_name[:], &sym.Name[0], int(sym.NameLen))
		}
		_line_info = {}
		_line_info.SizeOfStruct = size_of(win32.IMAGEHLP_LINEW64)
		disp32: win32.DWORD = 0
		if f.file_len == 0 && win32.SymGetLineFromAddrW64(proc_h, win32.DWORD64(f.fault_pc), &disp32, &_line_info) != win32.FALSE && _line_info.FileName != nil {
			f.file_len = _copy_utf8_from_utf16(f.file[:], ([^]u16)(_line_info.FileName), -1)
			f.line     = i32(_line_info.LineNumber)
		}
	}
}

@(thread_local)
_tl_stack_guarantee_ok: bool

@(thread_local)
_tl_wg_slot_idx: i32 // 1-based slot index into _wg_hang_state.slots (0 = unassigned)

_WG_MAX_SLOTS :: 16

@(private = "file")
_WG_Hang_Slot :: struct {
	claimed:       i32,
	tid:           u32,
	thread_h:      win32.HANDLE,
	unrec_ptr:     ^i32,
	depth_ptr:     ^int,
	armed_depth:   int,
	armed_gen:     u64,
	in_suspend:    i32,
	deadline_qpc:  i64,
	target_fault:  ^Sandbox_Fault_Info,
}

@(private = "file")
_wg_hang_state: struct {
	init_lock:   sync.Mutex,
	slot_lock:   sync.Mutex,
	started:     i32,
	wake_event:  win32.HANDLE,
	seq_counter: u64,
	qpc_freq:    i64,
	slots:       [_WG_MAX_SLOTS]_WG_Hang_Slot,
}

@(private = "package")
_ensure_sandbox_veh_installed :: proc() {
	if _, won := intrinsics.atomic_compare_exchange_strong_explicit(&_sigabrt_handler_installed, 0, 1, .Acq_Rel, .Acquire); won {
		libc.signal(libc.SIGABRT, _c_sigabrt_handler)
	}
	when ODIN_OS == .Windows {
		if _, won := intrinsics.atomic_compare_exchange_strong_explicit(&_win_veh_installed, 0, 1, .Acq_Rel, .Acquire); won {
			_win_veh_handle = win32.AddVectoredExceptionHandler(1, _win_veh_handler)
		}
		if !_tl_stack_guarantee_ok {
			guarantee := win32.ULONG(32768)
			if SetThreadStackGuarantee(&guarantee) != win32.FALSE {
				_tl_stack_guarantee_ok = true
			}
		}
	}
}

@(private = "package")
_os_post_sandbox_unwind :: proc(f: ^Sandbox_Fault_Info) {
	when ODIN_OS == .Windows {
		if f != nil && f.code == u32(win32.EXCEPTION_STACK_OVERFLOW) {
			_ = _resetstkoflw()
		}
	}
}

@(private = "file")
_sys_dll_ranges: [16][2]uintptr
@(private = "file")
_sys_dll_count: int

@(private = "file")
_cache_system_dll_ranges :: proc() {
	when ODIN_OS == .Windows {
		_sys_dll_count = 0
		for nm in ([?]string{
			"ntdll.dll", "kernel32.dll", "kernelbase.dll", "ucrtbase.dll",
			"msvcrt.dll", "vcruntime140.dll", "user32.dll", "win32u.dll", "gdi32.dll",
		}) {
			wbuf: [64]u16
			_copy_utf8_to_w(wbuf[:], transmute([]byte)nm)
			mod := win32.GetModuleHandleW(win32.LPCWSTR(raw_data(wbuf[:])))
			if mod == nil do continue
			base := uintptr(mod)
			if ((^u16)(base))^ != 0x5A4D do continue
			lfanew := ((^i32)(base + 0x3C))^
			if lfanew <= 0 || lfanew >= 4096 do continue
			if ((^u32)(base + uintptr(lfanew)))^ != 0x00004550 do continue
			img_sz := ((^u32)(base + uintptr(lfanew) + 0x50))^
			if img_sz > 0 && img_sz < 0x40000000 && _sys_dll_count < len(_sys_dll_ranges) {
				_sys_dll_ranges[_sys_dll_count] = {base, base + uintptr(img_sz)}
				_sys_dll_count += 1
			}
		}
	}
}

@(private = "file")
_is_system_dll_addr :: proc "contextless" (pc: uintptr) -> bool {
	if pc == 0 do return false
	for i := 0; i < _sys_dll_count; i += 1 {
		r := _sys_dll_ranges[i]
		if pc >= r[0] && pc < r[1] do return true
	}
	return false
}

when ODIN_OS == .Windows {
	@(private = "file")
	_slot_in_unrecoverable_zone :: #force_inline proc "contextless" (slot: ^_WG_Hang_Slot) -> bool {
		up := intrinsics.atomic_load_explicit(&slot.unrec_ptr, .Acquire)
		return up != nil && intrinsics.atomic_load_explicit(up, .Acquire) > 0
	}

	@(private = "file")
	_win_wolf_guard_hang_thread_proc :: proc "system" (_param: rawptr) -> win32.DWORD {
		for {
			now_li: win32.LARGE_INTEGER
			_ = win32.QueryPerformanceCounter(&now_li)
			now_qpc := i64(now_li)

			any_armed := false
			min_wait_ms := i32(10)

			for si in 0 ..< _WG_MAX_SLOTS {
				slot := &_wg_hang_state.slots[si]
				gen := intrinsics.atomic_load_explicit(&slot.armed_gen, .Acquire)
				if gen == 0 do continue
				any_armed = true

				deadline := intrinsics.atomic_load_explicit(&slot.deadline_qpc, .Acquire)
				if now_qpc < deadline {
					rem_ticks := deadline - now_qpc
					rem_ms := i32((rem_ticks * 1000) / max(_wg_hang_state.qpc_freq, i64(1)))
					w := clamp(rem_ms, i32(1), i32(10))
					if w < min_wait_ms do min_wait_ms = w
					continue
				}

				// Never suspend/hijack a thread while a native debugger (WinDbg/VS/RAD/LLDB) is attached,
				// otherwise pausing at a breakpoint in Play Mode triggers a spurious infinite-loop abort.
				if IsDebuggerPresent() != win32.FALSE {
					_ = intrinsics.atomic_compare_exchange_strong_explicit(&slot.armed_gen, gen, 0, .Acq_Rel, .Acquire)
					continue
				}

				// Deadline expired for this thread slot: retry boundedly until target leaves system DLLs & unrecoverable zones.
				aborted := false
				for _ in 0 ..< 60 {
					if intrinsics.atomic_load_explicit(&slot.armed_gen, .Acquire) != gen {
						aborted = true
						break
					}
					if _slot_in_unrecoverable_zone(slot) {
						win32.Sleep(2)
						continue
					}
					t_handle := slot.thread_h
					f_ptr    := intrinsics.atomic_load_explicit(&slot.target_fault, .Acquire)
					if t_handle == nil || f_ptr == nil {
						aborted = true
						break
					}

					intrinsics.atomic_store_explicit(&slot.in_suspend, 1, .Seq_Cst)
					prev_susp := win32.SuspendThread(t_handle)
					if prev_susp == 0xFFFFFFFF {
						intrinsics.atomic_store_explicit(&slot.in_suspend, 0, .Seq_Cst)
						aborted = true
						break
					}
					dp := intrinsics.atomic_load_explicit(&slot.depth_ptr, .Acquire)
					ad := intrinsics.atomic_load_explicit(&slot.armed_depth, .Acquire)
					depth_stale := dp == nil || dp^ != ad
					if intrinsics.atomic_load_explicit(&slot.armed_gen, .Seq_Cst) != gen || depth_stale || _slot_in_unrecoverable_zone(slot) {
						if depth_stale {
							_ = intrinsics.atomic_compare_exchange_strong_explicit(&slot.armed_gen, gen, 0, .Acq_Rel, .Acquire)
						}
						_ = win32.ResumeThread(t_handle)
						intrinsics.atomic_store_explicit(&slot.in_suspend, 0, .Release)
						if !depth_stale && _slot_in_unrecoverable_zone(slot) {
							win32.Sleep(2)
							continue
						}
						aborted = true
						break
					}

					ctx_box: struct #align(16) {
						ctx: win32.CONTEXT,
					}
					// CONTEXT_AMD64 | CONTEXT_CONTROL (0x00100001)
					ctx_box.ctx.ContextFlags = 0x00100001
					in_sys := false
					if win32.GetThreadContext(t_handle, &ctx_box.ctx) != win32.FALSE {
						when ODIN_ARCH == .amd64 {
							if _is_system_dll_addr(uintptr(ctx_box.ctx.Rip)) {
								in_sys = true
							} else {
								orig_rip := uintptr(ctx_box.ctx.Rip)
								ctx_box.ctx.Rip = u64(uintptr(rawptr(_win_sandbox_abort_trampoline)))
								ctx_box.ctx.Rsp = (ctx_box.ctx.Rsp & ~u64(15)) - 8
								if win32.SetThreadContext(t_handle, &ctx_box.ctx) != win32.FALSE {
									f_ptr.occurred = true
									f_ptr.code     = SANDBOX_CODE_INFINITE_LOOP
									f_ptr.fault_pc = orig_rip
									f_ptr.reason_len = _sandbox_copy_str(
										f_ptr.reason[:],
										"Infinite loop / script hang timed out — WolfGuard pulled the plug.",
									)
									_ = intrinsics.atomic_compare_exchange_strong_explicit(&slot.armed_gen, gen, 0, .Acq_Rel, .Acquire)
									_ = win32.ResumeThread(t_handle)
									intrinsics.atomic_store_explicit(&slot.in_suspend, 0, .Release)
									aborted = true
									break
								}
							}
						}
					}
					_ = win32.ResumeThread(t_handle)
					intrinsics.atomic_store_explicit(&slot.in_suspend, 0, .Release)
					if in_sys {
						win32.Sleep(2)
						continue
					}
					aborted = true
					break
				}
				// Retire expired generation after bounded retry cap so we never spin in a 500 Hz SuspendThread storm.
				if !aborted {
					_ = intrinsics.atomic_compare_exchange_strong_explicit(&slot.armed_gen, gen, 0, .Acq_Rel, .Acquire)
				}
			}

			if !any_armed {
				_ = win32.WaitForSingleObject(_wg_hang_state.wake_event, win32.INFINITE)
			} else {
				_ = win32.WaitForSingleObject(_wg_hang_state.wake_event, win32.DWORD(min_wait_ms))
			}
		}
		return 0
	}

	@(private = "file")
	_wg_acquire_thread_slot :: proc() -> i32 {
		if _tl_wg_slot_idx > 0 do return _tl_wg_slot_idx - 1
		sync.mutex_lock(&_wg_hang_state.slot_lock)
		defer sync.mutex_unlock(&_wg_hang_state.slot_lock)

		cur_tid := u32(win32.GetCurrentThreadId())
		free_idx := i32(-1)
		// First look for an unclaimed slot; if none, reclaim any slot whose owner thread has exited.
		for i in 0 ..< _WG_MAX_SLOTS {
			slot := &_wg_hang_state.slots[i]
			if intrinsics.atomic_load_explicit(&slot.claimed, .Acquire) == 0 {
				free_idx = i32(i)
				break
			}
		}
		if free_idx < 0 {
			for i in 0 ..< _WG_MAX_SLOTS {
				slot := &_wg_hang_state.slots[i]
				if intrinsics.atomic_load_explicit(&slot.armed_gen, .Acquire) != 0 do continue
				if intrinsics.atomic_load_explicit(&slot.in_suspend, .Acquire) != 0 do continue
				if slot.thread_h != nil && win32.WaitForSingleObject(slot.thread_h, 0) == win32.WAIT_OBJECT_0 {
					_ = win32.CloseHandle(slot.thread_h)
					slot.thread_h  = nil
					slot.tid       = 0
					slot.unrec_ptr = nil
					slot.depth_ptr = nil
					intrinsics.atomic_store_explicit(&slot.claimed, 0, .Release)
					free_idx = i32(i)
					break
				}
			}
		}
		if free_idx < 0 do return -1

		slot := &_wg_hang_state.slots[free_idx]
		cur_p := win32.GetCurrentProcess()
		cur_t := win32.GetCurrentThread()
		th: win32.HANDLE
		if win32.DuplicateHandle(cur_p, cur_t, cur_p, &th, win32.THREAD_ALL_ACCESS, win32.FALSE, 0) == win32.FALSE || th == nil {
			return -1
		}
		slot.tid      = cur_tid
		slot.thread_h = th
		intrinsics.atomic_store_explicit(&slot.unrec_ptr, &_unrecoverable_zone_depth, .Release)
		intrinsics.atomic_store_explicit(&slot.depth_ptr, &_sandbox_depth, .Release)
		intrinsics.atomic_store_explicit(&slot.claimed, 1, .Release)
		_tl_wg_slot_idx = free_idx + 1
		return free_idx
	}
}

@(private = "package")
_os_wolf_guard_hang_arm :: proc(timeout_ms: i32, fault_ptr: ^Sandbox_Fault_Info) -> (tok: _OS_Wolf_Guard_Hang_Token) {
	when ODIN_OS == .Windows {
		if timeout_ms <= 0 || fault_ptr == nil do return {}
		if intrinsics.atomic_load_explicit(&_wg_hang_state.started, .Acquire) == 0 {
			sync.mutex_lock(&_wg_hang_state.init_lock)
			if intrinsics.atomic_load_explicit(&_wg_hang_state.started, .Relaxed) == 0 {
				_cache_system_dll_ranges()
				freq_li: win32.LARGE_INTEGER
				_ = win32.QueryPerformanceFrequency(&freq_li)
				_wg_hang_state.qpc_freq   = max(i64(freq_li), i64(1))
				_wg_hang_state.wake_event = win32.CreateEventW(nil, win32.FALSE, win32.FALSE, nil)
				if _wg_hang_state.wake_event != nil {
					h_thr := win32.CreateThread(nil, 0, _win_wolf_guard_hang_thread_proc, nil, 0, nil)
					if h_thr != nil {
						_ = win32.CloseHandle(h_thr)
						intrinsics.atomic_store_explicit(&_wg_hang_state.started, 1, .Release)
					}
				}
			}
			sync.mutex_unlock(&_wg_hang_state.init_lock)
		}
		if intrinsics.atomic_load_explicit(&_wg_hang_state.started, .Acquire) == 0 do return {}
		si := _wg_acquire_thread_slot()
		if si < 0 do return {}
		slot := &_wg_hang_state.slots[si]

		// Disarm any outer nested timeout briefly before publishing inner timeout so watchdog never reads mixed fields.
		prev_gen := intrinsics.atomic_exchange_explicit(&slot.armed_gen, 0, .Seq_Cst)
		for intrinsics.atomic_load_explicit(&slot.in_suspend, .Seq_Cst) != 0 {
			win32.Sleep(0)
		}

		tok.active        = true
		tok.slot_idx      = si
		tok.prev_gen      = prev_gen
		tok.prev_deadline = intrinsics.atomic_load_explicit(&slot.deadline_qpc, .Acquire)
		tok.prev_fault    = intrinsics.atomic_load_explicit(&slot.target_fault, .Acquire)
		tok.prev_depth    = intrinsics.atomic_load_explicit(&slot.armed_depth, .Acquire)

		now_li: win32.LARGE_INTEGER
		_ = win32.QueryPerformanceCounter(&now_li)
		deadline := i64(now_li) + (i64(timeout_ms) * _wg_hang_state.qpc_freq) / 1000
		new_gen  := intrinsics.atomic_add_explicit(&_wg_hang_state.seq_counter, 1, .Acq_Rel) + 1
		if new_gen == 0 {
			new_gen = intrinsics.atomic_add_explicit(&_wg_hang_state.seq_counter, 1, .Acq_Rel) + 1
		}
		tok.gen = new_gen

		intrinsics.atomic_store_explicit(&slot.unrec_ptr, &_unrecoverable_zone_depth, .Release)
		intrinsics.atomic_store_explicit(&slot.depth_ptr, &_sandbox_depth, .Release)
		intrinsics.atomic_store_explicit(&slot.armed_depth, _sandbox_depth, .Release)
		intrinsics.atomic_store_explicit(&slot.target_fault, fault_ptr, .Release)
		intrinsics.atomic_store_explicit(&slot.deadline_qpc, deadline, .Release)
		intrinsics.atomic_store_explicit(&slot.armed_gen, new_gen, .Release)
		_ = win32.SetEvent(_wg_hang_state.wake_event)
		return tok
	}
	return {}
}

@(private = "package")
_os_wolf_guard_hang_abort_current :: proc "contextless" () {
	when ODIN_OS == .Windows {
		si := _tl_wg_slot_idx - 1
		if si >= 0 && si < _WG_MAX_SLOTS {
			intrinsics.atomic_store_explicit(&_wg_hang_state.slots[si].armed_gen, 0, .Seq_Cst)
		}
	}
}

@(private = "package")
_os_wolf_guard_hang_disarm :: proc(tok: _OS_Wolf_Guard_Hang_Token) {
	when ODIN_OS == .Windows {
		if !tok.active || tok.slot_idx < 0 || tok.slot_idx >= _WG_MAX_SLOTS do return
		slot := &_wg_hang_state.slots[tok.slot_idx]
		// Clear armed_gen FIRST and wait for any in-flight SuspendThread before restoring outer timeout fields.
		intrinsics.atomic_store_explicit(&slot.armed_gen, 0, .Seq_Cst)
		for intrinsics.atomic_load_explicit(&slot.in_suspend, .Seq_Cst) != 0 {
			win32.Sleep(0)
		}
		if tok.prev_gen != 0 {
			intrinsics.atomic_store_explicit(&slot.armed_depth, tok.prev_depth, .Release)
			intrinsics.atomic_store_explicit(&slot.target_fault, tok.prev_fault, .Release)
			intrinsics.atomic_store_explicit(&slot.deadline_qpc, tok.prev_deadline, .Release)
			intrinsics.atomic_store_explicit(&slot.armed_gen, tok.prev_gen, .Release)
			_ = win32.SetEvent(_wg_hang_state.wake_event)
		}
	}
}

@(private = "file")
_c_sigabrt_handler :: proc "c" (_sig: c.int) {
	// MSVC UCRT resets SIGABRT to SIG_DFL immediately on delivery — re-arm first
	// so consecutive C/C++ IM_ASSERT / abort() faults inside sandboxes stay trapped!
	libc.signal(libc.SIGABRT, _c_sigabrt_handler)

	if _sandbox_depth > 0 && !in_unrecoverable_zone() {
		context = runtime.default_context()
		caller_pc: uintptr = 0
		when ODIN_OS == .Windows {
			frames: [8]rawptr
			n := int(RtlCaptureStackBackTrace(2, 8, &frames[0], nil))
			if n > 0 {
				// Pick the deepest non-CRT frame when available (typically skips raise/abort/_wassert).
				idx := min(3, n - 1)
				caller_pc = uintptr(frames[idx])
			}
		}
		_sandbox_fault = {
			occurred = true,
			code     = 0xC0000409,
			fault_pc = caller_pc,
		}
		_sandbox_fault.reason_len = _sandbox_copy_str(_sandbox_fault.reason[:], "SIGABRT (C/C++ abort or assertion failure)")
		_os_wolf_guard_hang_abort_current()
		slot := _sandbox_depth - 1
		if slot < 0 do slot = 0
		_sandbox_depth = slot
		libc.longjmp(&_sandbox_jmp_stack[slot], 1)
	}

	if intrinsics.atomic_exchange_explicit(&_crash.in_handler, 1, .Acq_Rel) == 0 {
		_crash_write("SIGABRT (C/C++ abort or assertion failure)", nil, nil)
	}
}

when ODIN_OS == .Windows {
	@(private = "file")
	_fatal_exception_reason :: proc "contextless" (code: win32.DWORD) -> (reason: string, fatal: bool) {
		switch code {
		case win32.EXCEPTION_ACCESS_VIOLATION:      return "EXCEPTION_ACCESS_VIOLATION (invalid memory reference)", true
		case win32.EXCEPTION_IN_PAGE_ERROR:         return "EXCEPTION_IN_PAGE_ERROR (bad memory access)", true
		case win32.EXCEPTION_ILLEGAL_INSTRUCTION:   return "Illegal Instruction / Runtime Trap (EXCEPTION_ILLEGAL_INSTRUCTION)", true
		case win32.EXCEPTION_INT_DIVIDE_BY_ZERO:    return "EXCEPTION_INT_DIVIDE_BY_ZERO (integer divide by zero)", true
		case win32.EXCEPTION_FLT_DIVIDE_BY_ZERO:    return "EXCEPTION_FLT_DIVIDE_BY_ZERO (float divide by zero)", true
		case win32.EXCEPTION_STACK_OVERFLOW:        return "EXCEPTION_STACK_OVERFLOW (stack overflow)", true
		case win32.EXCEPTION_ARRAY_BOUNDS_EXCEEDED: return "EXCEPTION_ARRAY_BOUNDS_EXCEEDED", true
		case win32.EXCEPTION_DATATYPE_MISALIGNMENT: return "EXCEPTION_DATATYPE_MISALIGNMENT", true
		}
		return "", false
	}

	@(private = "file")
	_win_unhandled_filter :: proc "system" (ep: ^win32.EXCEPTION_POINTERS) -> win32.LONG {
		if ep == nil || ep.ExceptionRecord == nil {
			return win32.EXCEPTION_CONTINUE_SEARCH
		}
		reason, fatal := _fatal_exception_reason(ep.ExceptionRecord.ExceptionCode)
		if !fatal {
			return win32.EXCEPTION_CONTINUE_SEARCH
		}
		if intrinsics.atomic_exchange_explicit(&_crash.in_handler, 1, .Acq_Rel) == 0 {
			addr := ep.ExceptionRecord.ExceptionAddress
			_crash_write(reason, addr, addr)
		}
		return win32.EXCEPTION_CONTINUE_SEARCH
	}

	@(private = "file")
	_copy_utf8_from_utf16 :: proc "contextless" (dst: []byte, ws: [^]u16, units := -1) -> int {
		if len(dst) == 0 || ws == nil do return 0
		out_i := 0
		in_i  := 0
		for out_i < len(dst) - 4 {
			if units >= 0 && in_i >= units do break
			u := ws[in_i]
			if u == 0 do break
			in_i += 1
			cp := u32(u)
			if cp >= 0xD800 && cp <= 0xDBFF && (units < 0 || in_i < units) {
				lo := u32(ws[in_i])
				if lo >= 0xDC00 && lo <= 0xDFFF {
					cp = 0x10000 + ((cp - 0xD800) << 10) + (lo - 0xDC00)
					in_i += 1
				}
			}
			if cp < 0x80 {
				dst[out_i] = byte(cp); out_i += 1
			} else if cp < 0x800 {
				dst[out_i] = byte(0xC0 | (cp >> 6)); out_i += 1
				dst[out_i] = byte(0x80 | (cp & 0x3F)); out_i += 1
			} else if cp < 0x10000 {
				dst[out_i] = byte(0xE0 | (cp >> 12)); out_i += 1
				dst[out_i] = byte(0x80 | ((cp >> 6) & 0x3F)); out_i += 1
				dst[out_i] = byte(0x80 | (cp & 0x3F)); out_i += 1
			} else {
				dst[out_i] = byte(0xF0 | (cp >> 18)); out_i += 1
				dst[out_i] = byte(0x80 | ((cp >> 12) & 0x3F)); out_i += 1
				dst[out_i] = byte(0x80 | ((cp >> 6) & 0x3F)); out_i += 1
				dst[out_i] = byte(0x80 | (cp & 0x3F)); out_i += 1
			}
		}
		dst[out_i] = 0
		return out_i
	}

	@(private = "file")
	_win_sandbox_abort_trampoline :: proc "c" () {
		context = runtime.default_context()
		slot := _sandbox_depth - 1
		if slot < 0 do slot = 0
		_sandbox_depth = slot
		libc.longjmp(&_sandbox_jmp_stack[slot], 1)
	}

	@(private = "file")
	_win_veh_handler :: proc "system" (ep: ^win32.EXCEPTION_POINTERS) -> win32.LONG {
		if ep == nil || ep.ExceptionRecord == nil {
			return win32.EXCEPTION_CONTINUE_SEARCH
		}
		code := ep.ExceptionRecord.ExceptionCode
		if _sandbox_depth > 0 && !in_unrecoverable_zone() && ep.ContextRecord != nil {
			can_unwind := false
			switch code {
			case win32.EXCEPTION_BREAKPOINT,
			     win32.EXCEPTION_ARRAY_BOUNDS_EXCEEDED,
			     win32.EXCEPTION_ILLEGAL_INSTRUCTION,
			     win32.EXCEPTION_INT_DIVIDE_BY_ZERO,
			     win32.EXCEPTION_FLT_DIVIDE_BY_ZERO,
			     win32.EXCEPTION_DATATYPE_MISALIGNMENT:
				can_unwind = true
			case win32.EXCEPTION_STACK_OVERFLOW:
				// Only unwind in-place when SetThreadStackGuarantee(32 KB) succeeded on this thread,
				// guaranteeing committed reserve stack for the tiny longjmp trampoline before _resetstkoflw().
				if _tl_stack_guarantee_ok {
					can_unwind = true
				}
			case win32.EXCEPTION_ACCESS_VIOLATION:
				// Only unwind reads or near-null derefs (<64 KB); refuse wild-pointer heap writes.
				if ep.ExceptionRecord.NumberParameters < 2 {
					can_unwind = true
				} else {
					access_kind := uintptr(ep.ExceptionRecord.ExceptionInformation[0])
					target_addr := uintptr(ep.ExceptionRecord.ExceptionInformation[1])
					if access_kind == 0 || target_addr < 0x10000 {
						can_unwind = true
					}
				}
			case:
			}

			if can_unwind {
				reason, _ := _fatal_exception_reason(code)
				if reason == "" && code == win32.EXCEPTION_BREAKPOINT {
					reason = "Runtime Trap / Bounds Check Failure (EXCEPTION_BREAKPOINT)"
				} else if reason == "" {
					reason = "Unhandled Runtime Exception"
				}
				// Never allocate or take DbgHelp locks inside VEH; defer symbolication past longjmp!
				_sandbox_fault = {
					occurred = true,
					code     = u32(code),
					fault_pc = uintptr(ep.ExceptionRecord.ExceptionAddress),
				}
				_sandbox_fault.reason_len = _sandbox_copy_str(_sandbox_fault.reason[:], reason)
				// Disarm current thread's hang watchdog BEFORE unwinding so a simultaneous
				// timeout cannot redirect RIP a second time into an enclosing outer sandbox.
				_os_wolf_guard_hang_abort_current()
				ep.ContextRecord.Rip = u64(uintptr(rawptr(_win_sandbox_abort_trampoline)))
				ep.ContextRecord.Rsp = (ep.ContextRecord.Rsp & ~u64(15)) - 8
				return win32.EXCEPTION_CONTINUE_EXECUTION
			}
		}
		if code != win32.EXCEPTION_STACK_OVERFLOW {
			return win32.EXCEPTION_CONTINUE_SEARCH
		}
		if intrinsics.atomic_exchange_explicit(&_crash.in_handler, 1, .Acq_Rel) == 0 {
			_in_stack_overflow = true
			addr := ep.ExceptionRecord.ExceptionAddress
			_crash_write("EXCEPTION_STACK_OVERFLOW (stack overflow)", addr, addr)
			_in_stack_overflow = false
		}
		return win32.EXCEPTION_CONTINUE_SEARCH
	}

	@(private = "file")
	_win_write_file :: proc "contextless" (path_w: win32.wstring, data: []byte) {
		if path_w == nil || ([^]u16)(path_w)[0] == 0 || len(data) <= 0 do return
		h := win32.CreateFileW(
			path_w,
			win32.GENERIC_WRITE,
			win32.FILE_SHARE_READ | win32.FILE_SHARE_WRITE | win32.FILE_SHARE_DELETE,
			nil,
			win32.CREATE_ALWAYS,
			win32.FILE_ATTRIBUTE_NORMAL,
			nil,
		)
		if h == win32.INVALID_HANDLE_VALUE do return
		defer win32.CloseHandle(h)
		written_total := 0
		for written_total < len(data) {
			chunk := min(len(data) - written_total, 65536)
			written: win32.DWORD = 0
			if win32.WriteFile(h, &data[written_total], win32.DWORD(chunk), &written, nil) == win32.FALSE || written == 0 {
				break
			}
			written_total += int(written)
		}
	}
}

@(private = "package")
_os_epoch_sec :: proc "contextless" () -> (i64, bool) {
	when ODIN_OS == .Windows {
		ft: win32.FILETIME
		win32.GetSystemTimeAsFileTime(&ft)
		epoch_sec := win32.FILETIME_as_unix_nanoseconds(ft) / 1_000_000_000
		if epoch_sec <= 0 do return 0, false
		return epoch_sec, true
	}
	return 0, false
}

@(private = "package")
_os_flush_and_stack :: proc "contextless" (fault_pc: rawptr, _fault_lr: rawptr) {
	_w("stack:\n")
	n := 0
	if fault_pc != nil {
		_crash.frames[n] = fault_pc
		n += 1
	}
	when ODIN_OS == .Windows {
		scratch: [CRASH_MAX_FRAMES]rawptr
		captured := int(RtlCaptureStackBackTrace(3, CRASH_MAX_FRAMES, raw_data(scratch[:]), nil))
		for i in 0 ..< captured {
			if n >= CRASH_MAX_FRAMES do break
			f := scratch[i]
			if f == nil || f == fault_pc do continue
			_crash.frames[n] = f
			n += 1
		}
	}
	if n <= 0 {
		_w("  <unavailable; see 'at:' above>\n")
	} else {
		// Flush raw header + raw hex PCs to disk FIRST (zero heap / zero DbgHelp locks!)
		// so even if DbgHelp deadlocks or faults on a corrupted heap, the raw crash journal survives.
		pre_sym_len := _crash.out_len
		for i in 0 ..< n {
			addr := u64(uintptr(_crash.frames[i]))
			_w("  #")
			_w_int(i)
			_w(" 0x")
			_w_hex(addr)
			_w("\n")
		}
		when ODIN_OS == .Windows {
			if _crash.out_len > 0 {
				raw_payload := _crash.out_buf[:_crash.out_len]
				_win_write_file(win32.wstring(&_win_path_w[0]), raw_payload)
				_win_write_file(win32.wstring(&_win_last_path_w[0]), raw_payload)
			}
			if _syms_ready && !_in_stack_overflow && _dbghelp_try_lock() {
				defer _dbghelp_unlock()
				_crash.out_len = pre_sym_len
				proc_h := win32.GetCurrentProcess()
				for i in 0 ..< n {
					addr := u64(uintptr(_crash.frames[i]))
					_w("  #")
					_w_int(i)
					_w(" 0x")
					_w_hex(addr)
					_sym_buf = {}
					sym := (^win32.SYMBOL_INFOW)(raw_data(_sym_buf[:]))
					sym.SizeOfStruct = size_of(win32.SYMBOL_INFOW)
					sym.MaxNameLen = 255
					disp64: win32.DWORD64 = 0
					if win32.SymFromAddrW(proc_h, win32.DWORD64(addr), &disp64, sym) != win32.FALSE {
						_w(" ")
						_w_utf16(&sym.Name[0], int(sym.NameLen), 255)
						if disp64 > 0 {
							_w("+0x")
							_w_hex(u64(disp64))
						}
					}
					_line_info = {}
					_line_info.SizeOfStruct = size_of(win32.IMAGEHLP_LINEW64)
					disp32: win32.DWORD = 0
					if win32.SymGetLineFromAddrW64(proc_h, win32.DWORD64(addr), &disp32, &_line_info) != win32.FALSE && _line_info.FileName != nil {
						_w(" (")
						path_utf8: [512]byte
						pn := 0
						fp_w := ([^]u16)(_line_info.FileName)
						for pn < len(path_utf8) {
							u := fp_w[pn]
							if u == 0 do break
							path_utf8[pn] = u < 128 ? byte(u) : '?'
							pn += 1
						}
						_w_redacted_path(string(path_utf8[:pn]))
						_w(":")
						_w_int(int(_line_info.LineNumber))
						_w(")")
					}
					_w("\n")
				}
			}
		}
	}

	if _crash.out_len <= 0 do return
	when ODIN_OS == .Windows {
		payload := _crash.out_buf[:_crash.out_len]
		_win_write_file(win32.wstring(&_win_path_w[0]), payload)
		_win_write_file(win32.wstring(&_win_last_path_w[0]), payload)
	}
}
