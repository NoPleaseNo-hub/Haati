package crash_journal

// Shared signal-safe crash journal state, path builder, fixed-buffer writers,
// and UTC date formatting shared across OS-specific handlers.

import "base:intrinsics"
import "base:runtime"
import "core:c/libc"
import "core:os"
import "core:strings"

CRASH_MAX_FRAMES     :: 64
CRASH_BREADCRUMB_MAX :: 256
CRASH_DIR            :: "logs"

@(private = "package")
_crash: struct {
	installed:       bool,
	in_handler:      i32,
	frames:          [CRASH_MAX_FRAMES]rawptr,
	breadcrumb:     [CRASH_BREADCRUMB_MAX]byte,
	breadcrumb_len: int,
	path:           [512]byte, // logs/crash_<pid>.log, built once at init
	path_len:       int,
	last_path:      [512]byte, // logs/crash_last.log, built once at init
	last_path_len:  int,
	version:        [64]byte, // handed to init, written in the header
	version_len:    int,
	out_buf:          [16384]byte,
	out_len:          int,
	engine_root:      [512]byte,
	engine_root_len:  int,
	project_root:     [512]byte,
	project_root_len: int,
	fatal_hook:       proc "contextless" (),
	fatal_hook_busy:  bool,
}

// Registers the Engine and active Project root paths for zero-heap privacy redaction
// in fatal crash logs (`logs/crash_<pid>.log`) so user home paths / PC names never leak.
set_privacy_roots :: proc(engine_root, project_root: string) {
	_copy_norm_root :: proc(dst: []byte, src: string) -> int {
		s := strings.trim_space(src)
		n := 0
		for i := 0; i < len(s) && n < len(dst); i += 1 {
			c := s[i]
			if c == '\\' do c = '/'
			dst[n] = c
			n += 1
		}
		for n > 1 && dst[n - 1] == '/' {
			n -= 1
		}
		return n
	}
	_crash.engine_root_len  = _copy_norm_root(_crash.engine_root[:], engine_root)
	_crash.project_root_len = _copy_norm_root(_crash.project_root[:], project_root)
}

// Registers a contextless last-chance hook invoked right before native fatal crash termination.
set_fatal_flush_hook :: proc "contextless" (fn: proc "contextless" ()) {
	_crash.fatal_hook = fn
}

@(private = "file")
_crash_apply_log_dir :: proc(log_dir: string) {
	crash_dir := ""
	if log_dir != "" {
		clean_dir := strings.trim_right(log_dir, "/\\")
		if clean_dir != "" {
			_ = os.make_directory_all(clean_dir)
			if os.is_dir(clean_dir) {
				crash_dir = clean_dir
			}
		}
	} else {
		crash_dir = CRASH_DIR
		if err := os.make_directory(crash_dir); err != nil && !os.is_dir(crash_dir) {
			crash_dir = ""
		}
	}
	if crash_dir == "" {
		// Fallback for read-only install dirs (Program Files / macOS .app bundles) or explicit Hub logs -> writable OS temp dir.
		if tmp, terr := os.temp_dir(context.temp_allocator); terr == nil && tmp != "" {
			alt := strings.concatenate({strings.trim_right(tmp, "/\\"), "/haati_logs"}, context.temp_allocator)
			_ = os.make_directory_all(alt)
			if os.is_dir(alt) do crash_dir = alt
		}
		if crash_dir == "" do crash_dir = CRASH_DIR
	}
	_crash_build_path(crash_dir)
}

// Retargets crash journal log output after `init` (e.g. when entering Project Hub
// startup mode late via Shift-hold so logs never land inside the engine directory).
set_log_dir :: proc(log_dir: string) {
	_crash_apply_log_dir(log_dir)
	_os_sync_crash_paths()
}

@(private = "package")
_crash_common_init :: proc(version: string, log_dir: string = "") -> (already_installed: bool) {
	// The version updates even on a repeat call — only handler install is once-only.
	v := version
	for len(v) > 0 && (v[len(v) - 1] == '\n' || v[len(v) - 1] == '\r' || v[len(v) - 1] == ' ') {
		v = v[:len(v) - 1]
	}
	n := min(len(v), len(_crash.version))
	copy(_crash.version[:n], v[:n])
	_crash.version_len = n

	if _crash.installed do return true
	_crash.installed = true

	_crash_apply_log_dir(log_dir)
	return false
}

// Records what the process is currently doing. Overwrites the previous one —
// this is the "last known activity", not a trail. Cheap enough to call per
// operation (a copy into fixed storage, no allocation). Safe from any thread
// in the sense that a torn breadcrumb is still better than none.
breadcrumb :: proc(text: string) {
	n := min(len(text), CRASH_BREADCRUMB_MAX)
	copy(_crash.breadcrumb[:n], text[:n])
	_crash.breadcrumb_len = n
}

breadcrumb_clear :: proc() {
	_crash.breadcrumb_len = 0
}

// Install as context.assertion_failure_proc to journal panics and asserts.
assertion_failure :: proc(prefix, message: string, loc: runtime.Source_Code_Location) -> ! {
	if _, entered := intrinsics.atomic_compare_exchange_strong_explicit(&_crash.in_handler, 0, 1, .Acq_Rel, .Acquire); entered {
		_crash_write_assert(prefix, message, loc)
	}
	runtime.default_assertion_failure_proc(prefix, message, loc)
}

@(private = "package")
_buf_reset :: proc "contextless" () {
	_crash.out_len = 0
}

@(private = "package")
_w :: proc "contextless" (s: string) {
	if len(s) == 0 do return
	rem := len(_crash.out_buf) - _crash.out_len
	if rem <= 0 do return
	n := min(len(s), rem)
	copy(_crash.out_buf[_crash.out_len:_crash.out_len + n], s[:n])
	_crash.out_len += n
}

@(private = "package")
_w_hex :: proc "contextless" (v: u64) {
	digits := "0123456789abcdef"
	buf: [16]byte
	i := len(buf)
	val := v
	if val == 0 {
		i -= 1
		buf[i] = '0'
	}
	for val > 0 {
		i -= 1
		buf[i] = digits[val & 0xF]
		val >>= 4
	}
	_w(string(buf[i:]))
}

@(private = "package")
_w_int :: proc "contextless" (v: int) {
	buf: [20]byte
	i := len(buf)
	val := v
	if val < 0 {
		_w("-")
		val = -val
	}
	if val == 0 {
		i -= 1
		buf[i] = '0'
	}
	for val > 0 {
		i -= 1
		buf[i] = byte('0' + val % 10)
		val /= 10
	}
	_w(string(buf[i:]))
}

@(private = "package")
_w_utf16 :: proc "contextless" (ws: [^]u16, units := -1, limit := 512) {
	if ws == nil do return
	i := 0
	for i < limit {
		if units >= 0 && i >= units do break
		u := ws[i]
		if u == 0 do break
		i += 1
		cp := u32(u)
		if cp >= 0xD800 && cp <= 0xDBFF && (units < 0 || i < units) {
			lo := u32(ws[i])
			if lo >= 0xDC00 && lo <= 0xDFFF {
				cp = 0x10000 + ((cp - 0xD800) << 10) + (lo - 0xDC00)
				i += 1
			}
		}
		buf: [4]byte
		if cp < 0x80 {
			buf[0] = byte(cp)
			_w(string(buf[:1]))
		} else if cp < 0x800 {
			buf[0] = byte(0xC0 | (cp >> 6))
			buf[1] = byte(0x80 | (cp & 0x3F))
			_w(string(buf[:2]))
		} else if cp < 0x10000 {
			buf[0] = byte(0xE0 | (cp >> 12))
			buf[1] = byte(0x80 | ((cp >> 6) & 0x3F))
			buf[2] = byte(0x80 | (cp & 0x3F))
			_w(string(buf[:3]))
		} else {
			buf[0] = byte(0xF0 | (cp >> 18))
			buf[1] = byte(0x80 | ((cp >> 12) & 0x3F))
			buf[2] = byte(0x80 | ((cp >> 6) & 0x3F))
			buf[3] = byte(0x80 | (cp & 0x3F))
			_w(string(buf[:4]))
		}
	}
}

@(private = "package")
_w_2d :: proc "contextless" (v: int) {
	buf := [2]byte{byte('0' + v / 10 % 10), byte('0' + v % 10)}
	_w(string(buf[:]))
}

// YYYY-MM-DD HH:MM:SS from unix seconds (Hinnant's civil_from_days).
@(private = "package")
_w_utc :: proc "contextless" (epoch: i64) {
	days := epoch / 86400
	secs := epoch % 86400
	if secs < 0 {
		secs += 86400
		days -= 1
	}
	z := days + 719468
	era := (z >= 0 ? z : z - 146096) / 146097
	doe := z - era * 146097
	yoe := (doe - doe / 1460 + doe / 36524 - doe / 146096) / 365
	y := yoe + era * 400
	doy := doe - (365 * yoe + yoe / 4 - yoe / 100)
	mp := (5 * doy + 2) / 153
	d := doy - (153 * mp + 2) / 5 + 1
	m := mp + 3 if mp < 10 else mp - 9
	if m <= 2 do y += 1

	_w_int(int(y))
	_w("-")
	_w_2d(int(m))
	_w("-")
	_w_2d(int(d))
	_w(" ")
	_w_2d(int(secs / 3600))
	_w(":")
	_w_2d(int(secs / 60 % 60))
	_w(":")
	_w_2d(int(secs % 60))
}

@(private = "package")
_crash_write_header :: proc "contextless" () {
	_w("=== Haati crash ===\n")
	if _crash.version_len > 0 {
		_w("version: ")
		_w(string(_crash.version[:_crash.version_len]))
		_w("\n")
	}
	if epoch_sec, ok := _os_epoch_sec(); ok {
		_w("time: ")
		_w_utc(epoch_sec)
		_w(" UTC\n")
	}
}

@(private = "package")
_crash_write_breadcrumb :: proc "contextless" () {
	if _crash.breadcrumb_len <= 0 do return
	_w("doing: ")
	_w(string(_crash.breadcrumb[:_crash.breadcrumb_len]))
	_w("\n")
}

@(private = "package")
_crash_write :: proc "contextless" (reason: string, addr: rawptr, fault_pc: rawptr = nil, fault_lr: rawptr = nil) {
	if _crash.fatal_hook != nil && !_crash.fatal_hook_busy && reason != "EXCEPTION_STACK_OVERFLOW (stack overflow)" {
		_crash.fatal_hook_busy = true
		_crash.fatal_hook()
		_crash.fatal_hook_busy = false
	}
	_buf_reset()
	_crash_write_header()
	_w("reason: ")
	_w(reason)
	_w("\n")
	if addr != nil {
		_w("fault address: 0x")
		_w_hex(u64(uintptr(addr)))
		_w("\n")
	}
	_crash_write_breadcrumb()
	_os_flush_and_stack(fault_pc, fault_lr)
}

@(private = "file")
_ascii_lo :: #force_inline proc "contextless" (c: byte) -> byte {
	return (c >= 'A' && c <= 'Z') ? (c + 32) : c
}

@(private = "file")
_path_prefix_eq_ci :: proc "contextless" (path: []byte, plen: int, root: []byte, rlen: int) -> bool {
	if rlen <= 0 || plen < rlen do return false
	for i in 0 ..< rlen {
		a := path[i]
		if a == '\\' do a = '/'
		b := root[i]
		if b == '\\' do b = '/'
		if _ascii_lo(a) != _ascii_lo(b) do return false
	}
	if plen == rlen do return true
	sep := path[rlen]
	return sep == '/' || sep == '\\'
}

@(private = "file")
_find_anchor_ci :: proc "contextless" (buf: []byte, n: int, anchor: string) -> int {
	al := len(anchor)
	if al == 0 || n < al do return -1
	for i := 0; i <= n - al; i += 1 {
		ok := true
		for j in 0 ..< al {
			if _ascii_lo(buf[i + j]) != _ascii_lo(anchor[j]) {
				ok = false
				break
			}
		}
		if ok do return i
	}
	return -1
}

// Zero-heap, signal-safe privacy path redactor: strips host user/PC prefixes outside
// `<engine>` / `<project>` so crash journals never expose `C:\Users\<name>\...`.
redact_path_contextless :: proc "contextless" (raw_path: string, dst: []byte) -> string {
	if len(raw_path) == 0 || len(dst) == 0 do return ""
	norm: [512]byte
	n := min(len(raw_path), len(norm))
	for i in 0 ..< n {
		c := raw_path[i]
		norm[i] = (c == '\\') ? '/' : c
	}

	write_pref_and_tail :: proc "contextless" (dst: []byte, pref: string, tail: []byte) -> string {
		out_n := 0
		for i := 0; i < len(pref) && out_n < len(dst); i += 1 {
			dst[out_n] = pref[i]
			out_n += 1
		}
		start := 0
		for start < len(tail) && tail[start] == '/' do start += 1
		for i := start; i < len(tail) && out_n < len(dst); i += 1 {
			dst[out_n] = tail[i]
			out_n += 1
		}
		return string(dst[:out_n])
	}

	if _crash.engine_root_len > 0 && _path_prefix_eq_ci(norm[:], n, _crash.engine_root[:], _crash.engine_root_len) {
		return write_pref_and_tail(dst, "<engine>/", norm[_crash.engine_root_len:n])
	}
	if _crash.project_root_len > 0 && _path_prefix_eq_ci(norm[:], n, _crash.project_root[:], _crash.project_root_len) {
		return write_pref_and_tail(dst, "<project>/", norm[_crash.project_root_len:n])
	}

	if idx := _find_anchor_ci(norm[:], n, "/haati_engine/"); idx >= 0 {
		return write_pref_and_tail(dst, "<engine>/", norm[idx + len("/haati_engine/"):n])
	}
	anchors := [?]string{"/core_components/", "/haati/", "/plugins/", "/tools/"}
	for anc in anchors {
		if idx := _find_anchor_ci(norm[:], n, anc); idx >= 0 {
			return write_pref_and_tail(dst, "<engine>/", norm[idx + 1:n])
		}
	}

	// Any other absolute path (drive letter `C:/`, UNC `//`, or POSIX `/Users/...`, `/home/...`)
	// is redacted to `<external>/<basename>` so no username or PC path leaks!
	is_abs := (n >= 2 && norm[1] == ':') || (n >= 1 && norm[0] == '/')
	if is_abs {
		last_sl := -1
		for i := n - 1; i >= 0; i -= 1 {
			if norm[i] == '/' {
				last_sl = i
				break
			}
		}
		base := last_sl >= 0 ? norm[last_sl + 1:n] : norm[:n]
		return write_pref_and_tail(dst, "<external>/", base)
	}

	out_n := min(n, len(dst))
	for i in 0 ..< out_n do dst[i] = norm[i]
	return string(dst[:out_n])
}

@(private = "package")
_w_redacted_path :: proc "contextless" (raw_path: string) {
	buf: [512]byte
	red := redact_path_contextless(raw_path, buf[:])
	_w(red)
}

@(private = "package")
_crash_write_assert :: proc "contextless" (prefix, message: string, loc: runtime.Source_Code_Location) {
	if _crash.fatal_hook != nil && !_crash.fatal_hook_busy {
		_crash.fatal_hook_busy = true
		_crash.fatal_hook()
		_crash.fatal_hook_busy = false
	}
	_buf_reset()
	_crash_write_header()
	_w("reason: ")
	_w(prefix)
	if message != "" {
		_w(": ")
		_w(message)
	}
	_w("\n")
	_w("at: ")
	_w_redacted_path(loc.file_path)
	_w(":")
	_w_int(int(loc.line))
	if loc.procedure != "" {
		_w(" in ")
		_w(loc.procedure)
	}
	_w("\n")
	_crash_write_breadcrumb()
	_os_flush_and_stack(nil, nil)
}

// logs/crash_<pid>.log and logs/crash_last.log, built at init so the handler never formats a path.
@(private = "package")
_crash_build_path :: proc(dir: string = CRASH_DIR) {
	clean_dir := strings.trim_right(dir, "/\\")
	if clean_dir == "" do clean_dir = CRASH_DIR
	max_p := len(_crash.path) - 1
	prefix := strings.concatenate({clean_dir, "/crash_"}, context.temp_allocator)
	n := copy(_crash.path[:max_p], prefix)
	pid := os.get_pid()
	digits: [20]byte
	d := len(digits)
	v := pid if pid > 0 else 0
	if v == 0 {
		d -= 1
		digits[d] = '0'
	}
	for v > 0 {
		d -= 1
		digits[d] = byte('0' + v % 10)
		v /= 10
	}
	n += copy(_crash.path[n:max_p], digits[d:])
	n += copy(_crash.path[n:max_p], ".log")
	_crash.path[n] = 0
	_crash.path_len = n

	max_l := len(_crash.last_path) - 1
	last_str := strings.concatenate({clean_dir, "/crash_last.log"}, context.temp_allocator)
	ln := copy(_crash.last_path[:max_l], last_str)
	_crash.last_path[ln] = 0
	_crash.last_path_len = ln
}

// Test hook: writes a journal entry as if a signal had fired, without
// crashing. Used by the test suite and `crash_journal_selftest`.
write_test_entry :: proc(reason: string) {
	if !_crash.installed {
		init()
	}
	was := intrinsics.atomic_exchange_explicit(&_crash.in_handler, 1, .Acq_Rel)
	defer intrinsics.atomic_store_explicit(&_crash.in_handler, was, .Release)
	_crash_write(reason, nil, nil, nil)
}

path :: proc() -> string {
	if _crash.path_len <= 0 do return ""
	return string(_crash.path[:_crash.path_len])
}

last_path :: proc() -> string {
	if _crash.last_path_len <= 0 do return ""
	return string(_crash.last_path[:_crash.last_path_len])
}

// Deliberate fault — proves the handler works end to end. Only reachable
// from --crash-test.
//
// A plain null-pointer write is NOT usable here: that is undefined behaviour,
// and optimized builds delete it outright (the self-test then "passes" while
// testing nothing). Writing through a volatile-loaded address the compiler
// cannot reason about produces a real SIGSEGV in every build mode.
@(optimization_mode = "none")
test_crash :: proc() {
	breadcrumb("test_crash (deliberate)")
	addr: uintptr = 0x8 // never mapped
	p := (^int)(intrinsics.volatile_load(&addr))
	intrinsics.volatile_store(p, 1)
}

// =============================================================================
// Two-Layer Hot-Cartridge Script Sandbox (Odin Assertion Trap + VEH Unwind)
// =============================================================================

Sandbox_Fault_Info :: struct {
	occurred:   bool,
	code:       u32,
	line:       i32,
	fault_pc:   uintptr,
	reason:     [256]byte,
	reason_len: int,
	file:       [260]byte,
	file_len:   int,
	proc_name:  [128]byte,
	proc_len:   int,
}

sandbox_fault_reason :: proc(f: ^Sandbox_Fault_Info) -> string {
	if f == nil || f.reason_len <= 0 do return ""
	return string(f.reason[:min(f.reason_len, len(f.reason))])
}

sandbox_fault_file :: proc(f: ^Sandbox_Fault_Info) -> string {
	if f == nil || f.file_len <= 0 do return ""
	return string(f.file[:min(f.file_len, len(f.file))])
}

sandbox_fault_proc :: proc(f: ^Sandbox_Fault_Info) -> string {
	if f == nil || f.proc_len <= 0 do return ""
	return string(f.proc_name[:min(f.proc_len, len(f.proc_name))])
}

// Human-friendly headline for WolfGuard banners and logs ("Good job, you played yourself! ...").
sandbox_fault_headline :: proc(f: ^Sandbox_Fault_Info) -> string {
	if f == nil do return "Good job, you played yourself! Script fault caught by WolfGuard"
	switch f.code {
	case SANDBOX_CODE_INFINITE_LOOP:
		return "Good job, you played yourself! Infinite loop / script hang timed out"
	case 0xC00000FD:
		return "Good job, you played yourself! Stack overflow (infinite recursion)"
	case 0xC0000094, 0xC000008E:
		return "Good job, you played yourself! Divided by zero"
	case 0xC000001D:
		return "Good job, you played yourself! Runtime trap / illegal instruction (e.g. divide by zero)"
	case 0xC0000005:
		return "Good job, you played yourself! Dereferenced a nil / invalid pointer"
	case 0x80000003, 0xC000008C:
		return "Good job, you played yourself! Out-of-bounds index or runtime trap"
	}
	return "Good job, you played yourself! Script fault caught by WolfGuard"
}

// Unwinds immediately out of an active `sandbox_exec` block with a custom synthetic fault.
sandbox_trigger_custom_fault :: proc(code: u32, reason, file, proc_name: string, line: i32 = 0) -> bool {
	if _sandbox_depth <= 0 || in_unrecoverable_zone() do return false
	_sandbox_fault = {
		occurred = true,
		code     = code,
		line     = line,
	}
	_sandbox_fault.reason_len = _sandbox_copy_str(_sandbox_fault.reason[:], reason)
	_sandbox_fault.file_len   = _sandbox_copy_str(_sandbox_fault.file[:], file)
	_sandbox_fault.proc_len   = _sandbox_copy_str(_sandbox_fault.proc_name[:], proc_name)
	_os_wolf_guard_hang_abort_current()
	slot := _sandbox_depth - 1
	_sandbox_depth = slot
	libc.longjmp(&_sandbox_jmp_stack[slot], 1)
}

SANDBOX_MAX_DEPTH :: 4

SANDBOX_CODE_INFINITE_LOOP :: u32(0xE000_100F)

@(private = "package")
_OS_Wolf_Guard_Hang_Token :: struct {
	active:        bool,
	slot_idx:      i32,
	gen:           u64,
	prev_gen:      u64,
	prev_deadline: i64,
	prev_fault:    ^Sandbox_Fault_Info,
	prev_depth:    int,
}

@(thread_local)
_sandbox_depth: int

@(thread_local)
_sandbox_fault: Sandbox_Fault_Info

@(thread_local)
_sandbox_jmp_stack: [SANDBOX_MAX_DEPTH]libc.jmp_buf

@(thread_local, private = "package")
_unrecoverable_zone_depth: i32

// Marks regions (e.g. active SDL_GPU command/render pass or SDF physics step)
// where a VEH longjmp would wedge driver/allocator/worker locks and poison state.
// Thread-local so one thread's GPU/physics zone never disables sandboxing on another thread.
enter_unrecoverable_zone :: proc "contextless" () {
	intrinsics.atomic_add_explicit(&_unrecoverable_zone_depth, 1, .Acq_Rel)
}

leave_unrecoverable_zone :: proc "contextless" () {
	cur := intrinsics.atomic_load_explicit(&_unrecoverable_zone_depth, .Relaxed)
	if cur > 0 {
		intrinsics.atomic_store_explicit(&_unrecoverable_zone_depth, cur - 1, .Release)
	}
}

in_unrecoverable_zone :: #force_inline proc "contextless" () -> bool {
	return intrinsics.atomic_load_explicit(&_unrecoverable_zone_depth, .Acquire) > 0
}

@(private = "package")
_sandbox_copy_cstr :: proc "contextless" (dst: []byte, s: cstring) -> int {
	if len(dst) == 0 || s == nil do return 0
	raw := ([^]byte)(rawptr(s))
	n := 0
	for n < len(dst) - 1 && raw[n] != 0 {
		dst[n] = raw[n]
		n += 1
	}
	dst[n] = 0
	return n
}

@(private = "package")
_sandbox_copy_str :: proc "contextless" (dst: []byte, s: string) -> int {
	if len(dst) == 0 || len(s) == 0 do return 0
	n := min(len(s), len(dst) - 1)
	copy(dst[:n], s[:n])
	dst[n] = 0
	return n
}

sandbox_record_assertion_fault :: proc "c" (msg, file, proc_name: cstring, line: i32) {
	if _sandbox_depth <= 0 || in_unrecoverable_zone() do return
	_sandbox_fault = {
		occurred = true,
		code     = 1,
		line     = line,
	}
	_sandbox_fault.reason_len = _sandbox_copy_cstr(_sandbox_fault.reason[:], msg)
	_sandbox_fault.file_len   = _sandbox_copy_cstr(_sandbox_fault.file[:], file)
	_sandbox_fault.proc_len   = _sandbox_copy_cstr(_sandbox_fault.proc_name[:], proc_name)
	_os_wolf_guard_hang_abort_current()
	slot := _sandbox_depth - 1
	_sandbox_depth = slot
	libc.longjmp(&_sandbox_jmp_stack[slot], 1)
}

sandbox_is_active :: proc "contextless" () -> bool {
	return _sandbox_depth > 0
}

// Assertion failure handler usable inside `sandbox_exec` blocks: records fault location into fixed
// static storage with zero heap allocations and unwinds cleanly back to `sandbox_exec`.
sandbox_assertion_failure_proc :: proc(prefix, message: string, loc: runtime.Source_Code_Location) -> ! {
	if _sandbox_depth > 0 && !in_unrecoverable_zone() {
		_sandbox_fault = {
			occurred = true,
			code     = 1,
			line     = loc.line,
		}
		n := _sandbox_copy_str(_sandbox_fault.reason[:], prefix)
		if message != "" && n < len(_sandbox_fault.reason) - 3 {
			if n > 0 {
				_sandbox_fault.reason[n] = ':'
				_sandbox_fault.reason[n + 1] = ' '
				n += 2
			}
			n += _sandbox_copy_str(_sandbox_fault.reason[n:], message)
		}
		_sandbox_fault.reason_len = n
		_sandbox_fault.file_len   = _sandbox_copy_str(_sandbox_fault.file[:], loc.file_path)
		_sandbox_fault.proc_len   = _sandbox_copy_str(_sandbox_fault.proc_name[:], loc.procedure)
		_os_wolf_guard_hang_abort_current()
		slot := _sandbox_depth - 1
		_sandbox_depth = slot
		libc.longjmp(&_sandbox_jmp_stack[slot], 1)
	}
	assertion_failure(prefix, message, loc)
}

@(private = "file", thread_local)
_sandbox_wg_tokens: [SANDBOX_MAX_DEPTH]_OS_Wolf_Guard_Hang_Token

@(optimization_mode = "none")
sandbox_exec_with_timeout :: proc(fn: proc "c" (rawptr), arg: rawptr, timeout_ms: i32) -> (fault: Sandbox_Fault_Info, ok: bool) {
	if fn == nil do return {}, true
	_ensure_sandbox_veh_installed()
	if _sandbox_depth >= SANDBOX_MAX_DEPTH || in_unrecoverable_zone() {
		fn(arg)
		return {}, true
	}
	slot := _sandbox_depth
	prev_fault := _sandbox_fault
	_sandbox_fault = {}
	_sandbox_wg_tokens[slot] = {}
	// Populate `jmp_buf` via `setjmp` FIRST before incrementing `_sandbox_depth` or arming
	// the hang watchdog so neither VEH nor the watchdog can ever `longjmp` through an uninitialized slot.
	if libc.setjmp(&_sandbox_jmp_stack[slot]) == 0 {
		_sandbox_depth = slot + 1
		_sandbox_wg_tokens[slot] = _os_wolf_guard_hang_arm(timeout_ms, &_sandbox_fault)
		fn(arg)
		_os_wolf_guard_hang_disarm(_sandbox_wg_tokens[slot])
		_sandbox_wg_tokens[slot] = {}
		_sandbox_depth = slot
		_sandbox_fault = prev_fault
		return {}, true
	}
	_os_wolf_guard_hang_disarm(_sandbox_wg_tokens[slot])
	_sandbox_wg_tokens[slot] = {}
	caught := _sandbox_fault
	_sandbox_depth = slot
	_sandbox_fault = prev_fault
	_os_post_sandbox_unwind(&caught)
	_resolve_sandbox_fault_symbols(&caught)
	return caught, false
}

@(optimization_mode = "none")
sandbox_exec :: proc(fn: proc "c" (rawptr), arg: rawptr) -> (fault: Sandbox_Fault_Info, ok: bool) {
	return sandbox_exec_with_timeout(fn, arg, 0)
}
