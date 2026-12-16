#+build windows
package haati_tool

import "core:fmt"
import "core:os"
import "core:strings"
import win "core:sys/windows"

foreign import _k32_ext "system:Kernel32.lib"

@(private = "file")
_JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE :: u32(0x00002000)

@(private = "file")
_JOBOBJECT_BASIC_LIMIT_INFORMATION :: struct {
	PerProcessUserTimeLimit: i64,
	PerJobUserTimeLimit:     i64,
	LimitFlags:              u32,
	MinimumWorkingSetSize:   uintptr,
	MaximumWorkingSetSize:   uintptr,
	ActiveProcessLimit:      u32,
	Affinity:                uintptr,
	PriorityClass:           u32,
	SchedulingClass:         u32,
}

@(private = "file")
_IO_COUNTERS :: struct {
	ReadOperationCount:  u64,
	WriteOperationCount: u64,
	OtherOperationCount: u64,
	ReadTransferCount:   u64,
	WriteTransferCount:  u64,
	OtherTransferCount:  u64,
}

@(private = "file")
_JOBOBJECT_EXTENDED_LIMIT_INFORMATION :: struct {
	BasicLimitInformation: _JOBOBJECT_BASIC_LIMIT_INFORMATION,
	IoInfo:                _IO_COUNTERS,
	ProcessMemoryLimit:    uintptr,
	JobMemoryLimit:        uintptr,
	PeakProcessMemoryUsed: uintptr,
	PeakJobMemoryUsed:     uintptr,
}

#assert(size_of(_JOBOBJECT_EXTENDED_LIMIT_INFORMATION) == (144 when size_of(uintptr) == 8 else 112))

@(private = "file")
_WAIT_ABANDONED :: win.DWORD(0x00000080)

@(default_calling_convention = "system")
foreign _k32_ext {
	CreateMutexW            :: proc(lpMutexAttributes: rawptr, bInitialOwner: win.BOOL, lpName: win.LPCWSTR) -> win.HANDLE ---
	ReleaseMutex            :: proc(hMutex: win.HANDLE) -> win.BOOL ---
	CreateJobObjectW        :: proc(lpJobAttributes: rawptr, lpName: win.LPCWSTR) -> win.HANDLE ---
	SetInformationJobObject :: proc(hJob: win.HANDLE, JobObjectInformationClass: win.DWORD, lpJobObjectInformation: rawptr, cbJobObjectInformationLength: win.DWORD) -> win.BOOL ---
	AssignProcessToJobObject :: proc(hJob: win.HANDLE, hProcess: win.HANDLE) -> win.BOOL ---
	TerminateJobObject      :: proc(hJob: win.HANDLE, uExitCode: win.UINT) -> win.BOOL ---
}

// process_alive reports whether a process with this pid exists and is currently running.
process_alive :: proc(pid: int) -> bool {
	if pid <= 0 do return false
	desired_access := win.SYNCHRONIZE | win.PROCESS_QUERY_LIMITED_INFORMATION
	handle := win.OpenProcess(desired_access, false, win.DWORD(pid))
	if handle == nil {
		return win.GetLastError() == win.ERROR_ACCESS_DENIED
	}
	defer win.CloseHandle(handle)
	return win.WaitForSingleObject(handle, 0) == win.WAIT_TIMEOUT
}

// process_start_time_id returns the OS creation timestamp for `pid` (0 if unavailable),
// allowing callers to detect PID reuse after a crash or reboot.
process_start_time_id :: proc(pid: int) -> u64 {
	if pid <= 0 do return 0
	handle := win.OpenProcess(win.PROCESS_QUERY_LIMITED_INFORMATION, false, win.DWORD(pid))
	if handle == nil do return 0
	defer win.CloseHandle(handle)
	creation, exit_t, kernel_t, user_t: win.FILETIME
	if !win.GetProcessTimes(handle, &creation, &exit_t, &kernel_t, &user_t) {
		return 0
	}
	return (u64(creation.dwHighDateTime) << 32) | u64(creation.dwLowDateTime)
}

process_matches_identity :: proc(pid: int, start_id: u64) -> bool {
	if !process_alive(pid) do return false
	if start_id != 0 {
		cur := process_start_time_id(pid)
		if cur != 0 && cur != start_id do return false
	}
	return true
}

// Removes an NTFS directory junction or directory symlink via Win32 RemoveDirectoryW
// directly — never spawns cmd.exe, works with `&`/spaces/parens, and never recurses.
os_remove_dir_link_native :: proc(link_path: string) -> bool {
	if link_path == "" do return false
	win_link, _ := strings.replace_all(link_path, "/", "\\", context.temp_allocator)
	wpath := win.utf8_to_wstring(win_link, context.temp_allocator)
	if wpath == nil do return false
	return bool(win.RemoveDirectoryW(wpath))
}

Compile_Mount_Lock :: distinct rawptr

compile_mount_lock_acquire :: proc(repo_key: string) -> Compile_Mount_Lock {
	h: u64 = 0xcbf29ce484222325
	for i in 0 ..< len(repo_key) {
		ch := repo_key[i]
		if ch >= 'A' && ch <= 'Z' do ch += 'a' - 'A'
		if ch == '\\' do ch = '/'
		h ~= u64(ch)
		h *= 0x100000001b3
	}
	name := fmt.tprintf("Local\\Haati_CompileMount_%016x", h)
	wname := win.utf8_to_wstring(name, context.temp_allocator)
	mtx := CreateMutexW(nil, win.FALSE, wname)
	if mtx == nil do return nil
	res := win.WaitForSingleObject(mtx, win.INFINITE)
	if res != win.WAIT_OBJECT_0 && res != _WAIT_ABANDONED {
		win.CloseHandle(mtx)
		return nil
	}
	return Compile_Mount_Lock(mtx)
}

compile_mount_lock_release :: proc(lock: Compile_Mount_Lock) {
	if lock == nil do return
	mtx := win.HANDLE(lock)
	_ = ReleaseMutex(mtx)
	win.CloseHandle(mtx)
}

Child_Job :: distinct rawptr

child_job_attach :: proc(p: os.Process) -> Child_Job {
	if p.handle == 0 do return nil
	job := CreateJobObjectW(nil, nil)
	if job == nil do return nil
	info := _JOBOBJECT_EXTENDED_LIMIT_INFORMATION{}
	info.BasicLimitInformation.LimitFlags = _JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE
	// JobObjectExtendedLimitInformation == 9
	if !SetInformationJobObject(job, 9, &info, u32(size_of(info))) {
		win.CloseHandle(job)
		return nil
	}
	if !AssignProcessToJobObject(job, win.HANDLE(p.handle)) {
		win.CloseHandle(job)
		return nil
	}
	return Child_Job(job)
}

child_job_kill_and_close :: proc(job: Child_Job) {
	if job == nil do return
	h := win.HANDLE(job)
	_ = TerminateJobObject(h, 1)
	win.CloseHandle(h)
}

child_job_close :: proc(job: Child_Job) {
	if job == nil do return
	win.CloseHandle(win.HANDLE(job))
}
