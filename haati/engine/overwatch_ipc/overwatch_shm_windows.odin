#+build windows
package overwatch_ipc

import "core:mem"
import win32 "core:sys/windows"

foreign import kernel32 "system:Kernel32.lib"
foreign import psapi "system:Psapi.lib"

@(default_calling_convention = "system")
foreign kernel32 {
	OpenFileMappingW :: proc(
		dwDesiredAccess: win32.DWORD,
		bInheritHandle:  win32.BOOL,
		lpName:          win32.LPCWSTR,
	) -> win32.HANDLE ---
	@(link_name = "IsDebuggerPresent")
	_k32_IsDebuggerPresent :: proc() -> win32.BOOL ---
	@(link_name = "CheckRemoteDebuggerPresent")
	_k32_CheckRemoteDebuggerPresent :: proc(
		hProcess:          win32.HANDLE,
		pbDebuggerPresent: ^win32.BOOL,
	) -> win32.BOOL ---
}

PROCESS_MEMORY_COUNTERS :: struct {
	cb:                         win32.DWORD,
	PageFaultCount:             win32.DWORD,
	PeakWorkingSetSize:         uint,
	WorkingSetSize:             uint,
	QuotaPeakPagedPoolUsage:    uint,
	QuotaPagedPoolUsage:        uint,
	QuotaPeakNonPagedPoolUsage: uint,
	QuotaNonPagedPoolUsage:     uint,
	PagefileUsage:              uint,
	PeakPagefileUsage:          uint,
}

@(default_calling_convention = "system")
foreign psapi {
	K32GetProcessMemoryInfo :: proc(
		Process:  win32.HANDLE,
		ppsmemCounters: ^PROCESS_MEMORY_COUNTERS,
		cb:       win32.DWORD,
	) -> win32.BOOL ---
}

SHM_Mapping :: struct {
	handle: win32.HANDLE,
	block:  ^Overwatch_SHM_Block,
}

shm_create :: proc(name: string) -> (m: SHM_Mapping, ok: bool) {
	if name == "" do return {}, false
	wname := win32.utf8_to_wstring(name, context.temp_allocator)
	sz := uint(size_of(Overwatch_SHM_Block))
	h := win32.CreateFileMappingW(
		win32.INVALID_HANDLE_VALUE,
		nil,
		win32.PAGE_READWRITE,
		win32.DWORD(u64(sz) >> 32),
		win32.DWORD(u64(sz) & 0xFFFF_FFFF),
		wname,
	)
	if h == nil || h == win32.INVALID_HANDLE_VALUE do return {}, false

	already_existed := win32.GetLastError() == win32.ERROR_ALREADY_EXISTS
	view := win32.MapViewOfFile(h, win32.FILE_MAP_ALL_ACCESS, 0, 0, sz)
	if view == nil {
		win32.CloseHandle(h)
		return {}, false
	}
	blk := cast(^Overwatch_SHM_Block)view
	if !already_existed {
		mem.zero(blk, int(sz))
	}
	return SHM_Mapping{handle = h, block = blk}, true
}

shm_open :: proc(name: string) -> (m: SHM_Mapping, ok: bool) {
	if name == "" do return {}, false
	wname := win32.utf8_to_wstring(name, context.temp_allocator)
	h := OpenFileMappingW(win32.FILE_MAP_ALL_ACCESS, false, wname)
	if h == nil || h == win32.INVALID_HANDLE_VALUE do return {}, false

	view := win32.MapViewOfFile(h, win32.FILE_MAP_ALL_ACCESS, 0, 0, uint(size_of(Overwatch_SHM_Block)))
	if view == nil {
		win32.CloseHandle(h)
		return {}, false
	}
	return SHM_Mapping{handle = h, block = cast(^Overwatch_SHM_Block)view}, true
}

shm_close :: proc(m: ^SHM_Mapping) {
	if m == nil do return
	if m.block != nil {
		win32.UnmapViewOfFile(m.block)
		m.block = nil
	}
	if m.handle != nil && m.handle != win32.INVALID_HANDLE_VALUE {
		win32.CloseHandle(win32.HANDLE(m.handle))
		m.handle = nil
	}
}

current_working_set_mb :: proc() -> f32 {
	pmc: PROCESS_MEMORY_COUNTERS
	pmc.cb = size_of(PROCESS_MEMORY_COUNTERS)
	if K32GetProcessMemoryInfo(win32.GetCurrentProcess(), &pmc, pmc.cb) {
		return f32(f64(pmc.WorkingSetSize) / (1024.0 * 1024.0))
	}
	return 0
}

is_pid_alive :: proc(pid: u32) -> (alive: bool, exit_code: u32) {
	if pid == 0 do return false, 0
	PROCESS_QUERY_LIMITED_INFORMATION :: win32.DWORD(0x1000)
	SYNCHRONIZE :: win32.DWORD(0x00100000)
	h := win32.OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION | SYNCHRONIZE, false, pid)
	if h == nil do return false, 0
	defer win32.CloseHandle(h)

	wait_res := win32.WaitForSingleObject(h, 0)
	if wait_res == win32.WAIT_TIMEOUT {
		return true, 259 // STILL_ACTIVE
	}
	code: win32.DWORD = 0
	_ = win32.GetExitCodeProcess(h, &code)
	return false, u32(code)
}

current_thread_id :: proc() -> u32 {
	return u32(win32.GetCurrentThreadId())
}

// Returns true if the target process (or current process when `pid == 0`) has a native debugger attached.
is_process_being_debugged :: proc(pid: u32) -> bool {
	cur_pid := u32(win32.GetCurrentProcessId())
	if pid == 0 || pid == cur_pid {
		if _k32_IsDebuggerPresent() != win32.FALSE do return true
		dbg: win32.BOOL = win32.FALSE
		if _k32_CheckRemoteDebuggerPresent(win32.GetCurrentProcess(), &dbg) != win32.FALSE {
			return dbg != win32.FALSE
		}
		return false
	}

	PROCESS_QUERY_INFORMATION         :: win32.DWORD(0x0400)
	PROCESS_QUERY_LIMITED_INFORMATION :: win32.DWORD(0x1000)
	h := win32.OpenProcess(PROCESS_QUERY_INFORMATION, win32.FALSE, win32.DWORD(pid))
	if h == nil || h == win32.INVALID_HANDLE_VALUE {
		h = win32.OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, win32.FALSE, win32.DWORD(pid))
	}
	if h == nil || h == win32.INVALID_HANDLE_VALUE do return false
	defer win32.CloseHandle(h)

	dbg: win32.BOOL = win32.FALSE
	if _k32_CheckRemoteDebuggerPresent(h, &dbg) != win32.FALSE {
		return dbg != win32.FALSE
	}
	return false
}

// =============================================================================
// Wolf Guard Vault Shared Memory + Companion Wake Event
// =============================================================================

Vault_Mapping :: struct {
	handle:     win32.HANDLE,
	wake_event: win32.HANDLE,
	view:       rawptr,
	header:     ^Wolf_Guard_Vault_Header,
}

@(private = "file")
_open_or_create_wake_event :: proc(vault_name: string) -> win32.HANDLE {
	name_buf: [160]u8
	wname_str := wd_wake_event_name(vault_name, name_buf[:])
	if wname_str == "" do return nil
	wname := win32.utf8_to_wstring(wname_str, context.temp_allocator)
	return win32.CreateEventW(nil, win32.FALSE, win32.FALSE, wname)
}

vault_shm_create :: proc(name: string) -> (m: Vault_Mapping, ok: bool) {
	if name == "" do return {}, false
	wname := win32.utf8_to_wstring(name, context.temp_allocator)
	sz := uint(WD_VAULT_CAP)
	h := win32.CreateFileMappingW(
		win32.INVALID_HANDLE_VALUE,
		nil,
		win32.PAGE_READWRITE,
		win32.DWORD(u64(sz) >> 32),
		win32.DWORD(u64(sz) & 0xFFFF_FFFF),
		wname,
	)
	if h == nil || h == win32.INVALID_HANDLE_VALUE do return {}, false

	view := win32.MapViewOfFile(h, win32.FILE_MAP_ALL_ACCESS, 0, 0, win32.SIZE_T(sz))
	if view == nil {
		win32.CloseHandle(h)
		return {}, false
	}
	mem.zero(view, size_of(Wolf_Guard_Vault_Header))
	hdr := cast(^Wolf_Guard_Vault_Header)view
	hdr.magic = WD_VAULT_MAGIC

	ev := _open_or_create_wake_event(name)
	return Vault_Mapping{
		handle     = h,
		wake_event = ev,
		view       = view,
		header     = hdr,
	}, true
}

vault_shm_open :: proc(name: string) -> (m: Vault_Mapping, ok: bool) {
	if name == "" do return {}, false
	wname := win32.utf8_to_wstring(name, context.temp_allocator)
	h := OpenFileMappingW(win32.FILE_MAP_ALL_ACCESS, win32.FALSE, wname)
	if h == nil || h == win32.INVALID_HANDLE_VALUE do return {}, false

	view := win32.MapViewOfFile(h, win32.FILE_MAP_ALL_ACCESS, 0, 0, win32.SIZE_T(WD_VAULT_CAP))
	if view == nil {
		win32.CloseHandle(h)
		return {}, false
	}
	hdr := cast(^Wolf_Guard_Vault_Header)view
	ev := _open_or_create_wake_event(name)
	return Vault_Mapping{
		handle     = h,
		wake_event = ev,
		view       = view,
		header     = hdr,
	}, true
}

vault_shm_signal_wake :: proc(m: ^Vault_Mapping) {
	if m == nil do return
	if m.wake_event != nil && m.wake_event != win32.INVALID_HANDLE_VALUE {
		_ = win32.SetEvent(m.wake_event)
	}
}

vault_shm_close :: proc(m: ^Vault_Mapping) {
	if m == nil do return
	if m.view != nil {
		win32.UnmapViewOfFile(m.view)
		m.view = nil
		m.header = nil
	}
	if m.wake_event != nil && m.wake_event != win32.INVALID_HANDLE_VALUE {
		win32.CloseHandle(m.wake_event)
		m.wake_event = nil
	}
	if m.handle != nil && m.handle != win32.INVALID_HANDLE_VALUE {
		win32.CloseHandle(win32.HANDLE(m.handle))
		m.handle = nil
	}
}

raw_shm_create :: proc(name: string, size_bytes: uint) -> (m: Raw_SHM_Mapping, ok: bool) {
	if name == "" || size_bytes == 0 do return {}, false
	wname := win32.utf8_to_wstring(name, context.temp_allocator)
	h := win32.CreateFileMappingW(
		win32.INVALID_HANDLE_VALUE,
		nil,
		win32.PAGE_READWRITE,
		win32.DWORD(u64(size_bytes) >> 32),
		win32.DWORD(u64(size_bytes) & 0xFFFF_FFFF),
		wname,
	)
	if h == nil || h == win32.INVALID_HANDLE_VALUE do return {}, false

	view := win32.MapViewOfFile(h, win32.FILE_MAP_ALL_ACCESS, 0, 0, win32.SIZE_T(size_bytes))
	if view == nil {
		win32.CloseHandle(h)
		return {}, false
	}
	return Raw_SHM_Mapping{handle = h, view = view, size = size_bytes, is_owner = true}, true
}

raw_shm_open :: proc(name: string, size_bytes: uint) -> (m: Raw_SHM_Mapping, ok: bool) {
	if name == "" || size_bytes == 0 do return {}, false
	wname := win32.utf8_to_wstring(name, context.temp_allocator)
	h := OpenFileMappingW(win32.FILE_MAP_ALL_ACCESS, win32.FALSE, wname)
	if h == nil || h == win32.INVALID_HANDLE_VALUE do return {}, false

	view := win32.MapViewOfFile(h, win32.FILE_MAP_ALL_ACCESS, 0, 0, win32.SIZE_T(size_bytes))
	if view == nil {
		win32.CloseHandle(h)
		return {}, false
	}
	return Raw_SHM_Mapping{handle = h, view = view, size = size_bytes}, true
}

raw_shm_close :: proc(m: ^Raw_SHM_Mapping, unlink_if_owner := false) {
	_ = unlink_if_owner
	if m == nil do return
	if m.view != nil {
		win32.UnmapViewOfFile(m.view)
		m.view = nil
	}
	if m.handle != nil && m.handle != win32.INVALID_HANDLE_VALUE {
		win32.CloseHandle(win32.HANDLE(m.handle))
		m.handle = nil
	}
	m.size = 0
}

raw_shm_unlink :: proc(name: string) {
	_ = name
}

// Blocks up to `timeout_ms` (`< 0` waits indefinitely) for `pid` to exit and returns its exit code.
wait_pid_exit :: proc(pid: u32, timeout_ms: int) -> (exit_code: u32, ok: bool) {
	if pid == 0 do return 0, false
	h := win32.OpenProcess(win32.SYNCHRONIZE | win32.PROCESS_QUERY_LIMITED_INFORMATION, win32.FALSE, win32.DWORD(pid))
	if h == nil || h == win32.INVALID_HANDLE_VALUE {
		return 0, false
	}
	defer win32.CloseHandle(h)
	w_ms := win32.INFINITE if timeout_ms < 0 else win32.DWORD(timeout_ms)
	res := win32.WaitForSingleObject(h, w_ms)
	if res == win32.WAIT_TIMEOUT {
		return 259, false
	}
	code: win32.DWORD = 0
	_ = win32.GetExitCodeProcess(h, &code)
	return u32(code), res == win32.WAIT_OBJECT_0
}
