#+build darwin, linux
package crash_journal

// POSIX Crash Journal: async-signal-safe alternate stack, signal handler,
// and libc `backtrace_symbols_fd` flushing over `crash_journal_common.odin`.

import "base:intrinsics"
import "core:c"
import "core:c/libc"
import posix "core:sys/posix"

when ODIN_OS == .Darwin {
	foreign import libc_sym "system:System"
} else {
	foreign import libc_sym "system:c"
}

@(default_calling_convention = "c")
foreign libc_sym {
	backtrace :: proc(buffer: [^]rawptr, size: c.int) -> c.int ---
	// Writes symbolized frames straight to an fd — the malloc-free counterpart
	// of backtrace_symbols, and the reason we can symbolize inside a handler.
	backtrace_symbols_fd :: proc(buffer: [^]rawptr, size: c.int, fd: c.int) ---
	dladdr :: proc(addr: rawptr, info: ^_Posix_Dl_Info) -> c.int ---
}

@(private = "file")
_Posix_Dl_Info :: struct {
	dli_fname: cstring,
	dli_fbase: rawptr,
	dli_sname: cstring,
	dli_saddr: rawptr,
}

_POSIX_ALT_STACK_BYTES :: 65536 when posix.SIGSTKSZ < 65536 else posix.SIGSTKSZ

@(private = "file", thread_local)
_posix_alt_stack: [_POSIX_ALT_STACK_BYTES]byte

@(private = "file", thread_local)
_posix_alt_stack_installed: bool

@(private = "file")
_posix_handlers_installed: i32

@(private = "file")
_posix_term_hook: proc "contextless" ()

@(private = "file")
_posix_term_installed: bool

@(private = "file")
_posix_term_signal_handler :: proc "c" (sig: posix.Signal, info: ^posix.siginfo_t, ctx: rawptr) {
	_ = info
	_ = ctx
	if _posix_term_hook != nil {
		_posix_term_hook()
	}
	_crash_restore_default(sig)
	posix.raise(sig)
}

// Installs a contextless SIGTERM/SIGINT/SIGHUP hook so SteamOS "Stop Game" or
// POSIX session shutdown marks Wolf Guard `clean_exit = 1` before terminating.
install_graceful_term_handler :: proc(fn: proc "contextless" ()) {
	_posix_term_hook = fn
	if _posix_term_installed do return
	_posix_term_installed = true
	act: posix.sigaction_t
	act.sa_sigaction = _posix_term_signal_handler
	act.sa_flags = {.SIGINFO}
	posix.sigemptyset(&act.sa_mask)
	for sig in ([?]posix.Signal{.SIGTERM, .SIGINT, .SIGHUP}) {
		posix.sigaction(sig, &act, nil)
	}
}

@(private = "package")
_ensure_sandbox_veh_installed :: proc() {
	// Always install a thread-local alternate signal stack for the calling thread
	// so concurrent faults on multiple threads never corrupt a shared alt-stack.
	if !_posix_alt_stack_installed {
		_posix_alt_stack_installed = true
		alt := posix.stack_t{
			ss_sp    = raw_data(_posix_alt_stack[:]),
			ss_size  = c.size_t(len(_posix_alt_stack)),
			ss_flags = {},
		}
		_ = posix.sigaltstack(&alt, nil)
	}

	if _, won := intrinsics.atomic_compare_exchange_strong_explicit(&_posix_handlers_installed, 0, 1, .Acq_Rel, .Acquire); !won {
		return
	}

	// Warm backtrace() outside signal context so glibc loads libgcc_s.so before any crash.
	warm_frames: [4]rawptr
	_ = backtrace(raw_data(warm_frames[:]), len(warm_frames))

	act: posix.sigaction_t
	act.sa_sigaction = _crash_signal_handler
	act.sa_flags = {.SIGINFO, .ONSTACK}
	posix.sigemptyset(&act.sa_mask)
	for sig in ([?]posix.Signal{.SIGSEGV, .SIGBUS, .SIGILL, .SIGFPE, .SIGABRT, SIGTRAP}) {
		posix.sigaction(sig, &act, nil)
	}
}

// Installs signal handlers. Safe to call twice — the second call is a no-op.
init :: proc(version := "", log_dir := "") {
	if _crash_common_init(version, log_dir) do return
	_ensure_sandbox_veh_installed()
}

refresh_symbols :: proc() {}

@(private = "package")
_resolve_sandbox_fault_symbols :: proc(f: ^Sandbox_Fault_Info) {
	if f == nil || f.fault_pc == 0 do return
	info: _Posix_Dl_Info
	if dladdr(rawptr(f.fault_pc), &info) != 0 {
		if f.proc_len == 0 && info.dli_sname != nil {
			f.proc_len = _sandbox_copy_cstr(f.proc_name[:], info.dli_sname)
		}
		if f.file_len == 0 && info.dli_fname != nil {
			f.file_len = _sandbox_copy_cstr(f.file[:], info.dli_fname)
		}
	}
}

SIGTRAP :: posix.Signal(5)

@(private = "file")
_crash_signal_handler :: proc "c" (sig: posix.Signal, info: ^posix.siginfo_t, ctx: rawptr) {
	// Live hot-cartridge script sandbox unwind (POSIX counterpart of Win64 VEH recovery).
	if _sandbox_depth > 0 && !in_unrecoverable_zone() {
		if sig == .SIGSEGV || sig == .SIGBUS || sig == .SIGILL || sig == .SIGFPE || sig == SIGTRAP || sig == .SIGABRT {
			reason_str: cstring = "POSIX hardware signal"
			#partial switch sig {
			case .SIGSEGV: reason_str = "SIGSEGV (invalid memory access in script)"
			case .SIGBUS:  reason_str = "SIGBUS (bus/alignment fault in script)"
			case .SIGILL:  reason_str = "SIGILL (illegal instruction in script)"
			case .SIGFPE:  reason_str = "SIGFPE (division by zero / float fault in script)"
			case SIGTRAP:  reason_str = "SIGTRAP (runtime trap / bounds check / assertion in script)"
			case .SIGABRT: reason_str = "SIGABRT (abort / assertion failure in script)"
			}
			pc, _ := _crash_fault_pc(ctx)
			_sandbox_fault = {
				occurred = true,
				code     = u32(sig),
				fault_pc = uintptr(pc),
			}
			_sandbox_fault.reason_len = _sandbox_copy_cstr(_sandbox_fault.reason[:], reason_str)
			unblock: posix.sigset_t
			posix.sigemptyset(&unblock)
			posix.sigaddset(&unblock, sig)
			_ = posix.pthread_sigmask(.UNBLOCK, &unblock, nil)
			slot := _sandbox_depth - 1
			_sandbox_depth = slot
			libc.longjmp(&_sandbox_jmp_stack[slot], 1)
		}
	}

	if intrinsics.atomic_exchange_explicit(&_crash.in_handler, 1, .Acq_Rel) != 0 {
		_crash_restore_default(sig)
		posix.raise(sig)
		return
	}

	reason: string
	#partial switch sig {
	case .SIGSEGV: reason = "SIGSEGV (invalid memory reference)"
	case .SIGBUS:  reason = "SIGBUS (bad memory access)"
	case .SIGILL:  reason = "SIGILL (illegal instruction)"
	case .SIGFPE:  reason = "SIGFPE (arithmetic error)"
	case .SIGABRT: reason = "SIGABRT (abort)"
	case SIGTRAP:  reason = "SIGTRAP (failed assert or panic — message is on stderr)"
	case:          reason = "unknown signal"
	}
	addr: rawptr = info != nil ? info.si_addr : nil

	fault_pc, fault_lr := _crash_fault_pc(ctx)
	_crash_write(reason, addr, fault_pc, fault_lr)

	_crash_restore_default(sig)
	posix.raise(sig)
}

@(private = "file")
_crash_restore_default :: proc "c" (sig: posix.Signal) {
	act: posix.sigaction_t
	act.sa_handler = auto_cast posix.SIG_DFL
	posix.sigaction(sig, &act, nil)
}

@(private = "file")
_crash_open :: proc "contextless" (p: [^]byte, plen: int) -> posix.FD {
	if plen <= 0 do return -1
	return posix.open(cstring(p),
		{.WRONLY, .CREAT, .TRUNC}, {.IWUSR, .IRUSR, .IRGRP, .IROTH})
}

@(private = "package")
_os_epoch_sec :: proc "contextless" () -> (i64, bool) {
	ts: posix.timespec
	if posix.clock_gettime(.REALTIME, &ts) == .OK {
		return i64(ts.tv_sec), true
	}
	return 0, false
}

@(private = "package")
_os_flush_and_stack :: proc "contextless" (fault_pc: rawptr, fault_lr: rawptr) {
	_w("stack:\n")
	fd := _crash_open(raw_data(_crash.path[:]), _crash.path_len)
	fd_last := _crash_open(raw_data(_crash.last_path[:]), _crash.last_path_len)
	if fd < 0 && fd_last < 0 do return
	defer if fd >= 0 do posix.close(fd)
	defer if fd_last >= 0 do posix.close(fd_last)

	if _crash.out_len > 0 {
		if fd >= 0 do _ = posix.write(fd, raw_data(_crash.out_buf[:]), c.size_t(_crash.out_len))
		if fd_last >= 0 do _ = posix.write(fd_last, raw_data(_crash.out_buf[:]), c.size_t(_crash.out_len))
	}

	n := 0
	if fault_pc != nil {
		_crash.frames[n] = fault_pc
		n += 1
	}
	if fault_lr != nil && fault_lr != fault_pc {
		_crash.frames[n] = fault_lr
		n += 1
	}
	scratch: [CRASH_MAX_FRAMES]rawptr
	captured := int(backtrace(raw_data(scratch[:]), CRASH_MAX_FRAMES))
	HANDLER_FRAMES :: 4
	first := min(HANDLER_FRAMES, captured)
	for i in first ..< captured {
		if n >= CRASH_MAX_FRAMES do break
		f := scratch[i]
		if f == fault_pc || f == fault_lr do continue
		_crash.frames[n] = f
		n += 1
	}
	if n <= 0 {
		msg := "  <unavailable; see 'at:' above>\n"
		if fd >= 0 do _ = posix.write(fd, raw_data(msg), c.size_t(len(msg)))
		if fd_last >= 0 do _ = posix.write(fd_last, raw_data(msg), c.size_t(len(msg)))
		return
	}
	if fd >= 0 do backtrace_symbols_fd(raw_data(_crash.frames[:]), c.int(n), c.int(fd))
	if fd_last >= 0 do backtrace_symbols_fd(raw_data(_crash.frames[:]), c.int(n), c.int(fd_last))
}

@(private = "package")
_os_sync_crash_paths :: proc() {}

@(private = "package")
_os_post_sandbox_unwind :: proc(_f: ^Sandbox_Fault_Info) {}

@(private = "package")
_os_wolf_guard_hang_arm :: proc(_timeout_ms: i32, _fault_ptr: ^Sandbox_Fault_Info) -> _OS_Wolf_Guard_Hang_Token {
	return {}
}

@(private = "package")
_os_wolf_guard_hang_disarm :: proc(_tok: _OS_Wolf_Guard_Hang_Token) {}

@(private = "package")
_os_wolf_guard_hang_abort_current :: proc "contextless" () {}
