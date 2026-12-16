#+build darwin
package overwatch_ipc

import "core:c"
import "core:os"

foreign import darwin_sys "system:System"

@(private = "file")
_PROC_PIDTASKINFO :: c.int(4)

@(private = "file")
_Darwin_Proc_Task_Info :: struct {
	pti_virtual_size:      u64,
	pti_resident_size:     u64,
	pti_total_user:        u64,
	pti_total_system:      u64,
	pti_threads_user:      u64,
	pti_threads_system:    u64,
	pti_policy:            i32,
	pti_faults:            i32,
	pti_pageins:           i32,
	pti_cow_faults:        i32,
	pti_messages_sent:     i32,
	pti_messages_received: i32,
	pti_syscalls_mach:     i32,
	pti_syscalls_unix:     i32,
	pti_csw:               i32,
	pti_threadnum:         i32,
	pti_numrunning:        i32,
	pti_priority:          i32,
}

@(default_calling_convention = "c")
foreign darwin_sys {
	proc_pidinfo        :: proc(pid: c.int, flavor: c.int, arg: u64, buffer: rawptr, buffersize: c.int) -> c.int ---
	pthread_threadid_np :: proc(thread: rawptr, thread_id: ^u64) -> c.int ---
	sysctl              :: proc(name: [^]c.int, namelen: c.uint, oldp: rawptr, oldlenp: ^c.size_t, newp: rawptr, newlen: c.size_t) -> c.int ---
}

@(private = "package")
_os_pid_is_non_zombie :: proc(_pid: u32) -> bool {
	return true
}

current_working_set_mb :: proc() -> f32 {
	info: _Darwin_Proc_Task_Info
	got := proc_pidinfo(c.int(os.get_pid()), _PROC_PIDTASKINFO, 0, &info, c.int(size_of(_Darwin_Proc_Task_Info)))
	if got <= 0 do return 0
	return f32(f64(info.pti_resident_size) / (1024.0 * 1024.0))
}

current_thread_id :: proc() -> u32 {
	tid: u64 = 0
	if pthread_threadid_np(nil, &tid) == 0 {
		return u32(tid)
	}
	return 0
}

is_process_being_debugged :: proc(pid: u32) -> bool {
	// Query `kinfo_proc` via `sysctl([CTL_KERN=1, KERN_PROC=14, KERN_PROC_PID=1, pid])`;
	// `kp_proc.p_flag` sits at byte offset 32 on 64-bit Darwin (`P_TRACED = 0x00000800`).
	eff_pid := pid != 0 ? c.int(pid) : c.int(os.get_pid())
	mib := [4]c.int{1, 14, 1, eff_pid}
	_Aligned_KInfo :: struct #align(8) {
		bytes: [648]u8,
	}
	buf: _Aligned_KInfo
	sz: c.size_t = size_of(buf.bytes)
	if sysctl(&mib[0], 4, &buf.bytes[0], &sz, nil, 0) != 0 || sz < 40 {
		return false
	}
	p_flag := (cast(^i32)&buf.bytes[32])^
	return (p_flag & 0x00000800) != 0
}
