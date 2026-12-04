#+build darwin
package overwatch_app

// =============================================================================
// Overwatch V2 — Out-of-Process macOS (Darwin / Apple Silicon & x64) Sampler
// =============================================================================
// Runs on a dedicated 2 Hz background thread inside `Haati_Overwatch`:
//   - CPU / SoC Spec: `sysctlbyname` (`hw.physicalcpu`, `hw.logicalcpu`,
//                     `hw.memsize`, `machdep.cpu.brand_string`) (ONCE)
//   - System CPU %:   `host_statistics(HOST_CPU_LOAD_INFO)` (2 Hz)
//   - System RAM:     `host_statistics64(HOST_VM_INFO64)` (2 Hz)
//   - Engine CPU/RAM: `proc_pidinfo(pid, PROC_PIDTASKINFO)` + `mach_timebase_info` (2 Hz)

import "base:runtime"
import "core:sync"
import "core:thread"
import "core:time"

foreign import libsystem "system:System"

@(private = "file")
_DARWIN_HOST_CPU_LOAD_INFO       :: i32(3)
@(private = "file")
_DARWIN_HOST_CPU_LOAD_INFO_COUNT :: u32(4)
@(private = "file")
_DARWIN_HOST_VM_INFO64           :: i32(4)
@(private = "file")
_DARWIN_HOST_VM_INFO64_COUNT     :: u32(size_of(_Darwin_VM_Statistics64) / size_of(u32))
@(private = "file")
_DARWIN_PROC_PIDTASKINFO         :: i32(4)

@(private = "file")
_Darwin_Host_CPU_Load_Info :: struct {
	cpu_ticks: [4]u32, // USER=0, SYSTEM=1, IDLE=2, NICE=3
}

@(private = "file")
_Darwin_VM_Statistics64 :: struct {
	free_count:                          u32,
	active_count:                        u32,
	inactive_count:                      u32,
	wire_count:                          u32,
	zero_fill_count:                     u64,
	reactivations:                       u64,
	pageins:                             u64,
	pageouts:                            u64,
	faults:                              u64,
	cow_faults:                          u64,
	lookups:                             u64,
	hits:                                u64,
	purges:                              u64,
	purgeable_count:                     u32,
	speculative_count:                   u32,
	decompressions:                      u64,
	compressions:                        u64,
	swapins:                             u64,
	swapouts:                            u64,
	compressor_page_count:               u32,
	throttled_count:                     u32,
	external_page_count:                 u32,
	internal_page_count:                 u32,
	total_uncompressed_pages_in_compressor: u64,
}

@(private = "file")
_Darwin_Proc_TaskInfo :: struct {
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

@(private = "file")
_Darwin_Mach_Timebase_Info :: struct {
	numer: u32,
	denom: u32,
}

@(default_calling_convention = "c")
foreign libsystem {
	sysctlbyname       :: proc(name: cstring, oldp: rawptr, oldlenp: ^uint, newp: rawptr, newlen: uint) -> i32 ---
	mach_host_self     :: proc() -> u32 ---
	host_page_size     :: proc(host: u32, out_page_size: ^uint) -> i32 ---
	host_statistics    :: proc(host: u32, flavor: i32, host_info_out: rawptr, host_info_outCnt: ^u32) -> i32 ---
	host_statistics64  :: proc(host: u32, flavor: i32, host_info64_out: rawptr, host_info64_outCnt: ^u32) -> i32 ---
	proc_pidinfo       :: proc(pid: i32, flavor: i32, arg: u64, buffer: rawptr, buffersize: i32) -> i32 ---
	mach_timebase_info :: proc(info: ^_Darwin_Mach_Timebase_Info) -> i32 ---
}

@(private = "file")
_Darwin_Sysmon_State :: struct {
	mu:              sync.Mutex,
	started:         bool,
	stop_req:        bool,
	thr:             ^thread.Thread,
	target_pid:      u32,
	target_main_tid: u32,
	target_wcount:   u32,
	target_wtids:    [64]u32,
	want_cpu:        bool,
	want_threads:    bool,
	want_gpu:        bool,
	want_mem:        bool,
	pub:             Sysmon_Snapshot,
}

@(private = "file")
_sm: _Darwin_Sysmon_State

@(private = "file")
_sysctl_u32 :: proc(name: cstring) -> (u32, bool) {
	v: u32 = 0
	sz: uint = size_of(u32)
	if sysctlbyname(name, &v, &sz, nil, 0) == 0 && v > 0 {
		return v, true
	}
	return 0, false
}

@(private = "file")
_sysctl_u64 :: proc(name: cstring) -> (u64, bool) {
	v: u64 = 0
	sz: uint = size_of(u64)
	if sysctlbyname(name, &v, &sz, nil, 0) == 0 && v > 0 {
		return v, true
	}
	return 0, false
}

@(private = "file")
_detect_darwin_spec :: proc(snap: ^Sysmon_Snapshot) -> (page_size_bytes: u64, ns_per_mach_tick: f64) {
	phys, pok := _sysctl_u32("hw.physicalcpu")
	logi, lok := _sysctl_u32("hw.logicalcpu")
	if !lok || logi == 0 do logi = 1
	if !pok || phys == 0 do phys = logi
	snap.cpu_physical_cores = phys
	snap.cpu_logical_cores  = logi

	if mem_b, mok := _sysctl_u64("hw.memsize"); mok {
		mb := f32(f64(mem_b) / (1024.0 * 1024.0))
		snap.sys_ram_total_mb  = mb
		// Unified memory architecture on Apple Silicon shares system memory pool with Metal GPU.
		snap.gpu_vram_total_mb = mb
	}

	brand_buf: [96]u8
	bsz: uint = len(brand_buf) - 1
	if sysctlbyname("machdep.cpu.brand_string", &brand_buf[0], &bsz, nil, 0) == 0 && bsz > 0 {
		copy(snap.gpu_name[:], brand_buf[:])
		snap.gpu_name[len(snap.gpu_name) - 1] = 0
	} else {
		fallback := "Apple Metal GPU"
		copy(snap.gpu_name[:len(fallback)], fallback)
		snap.gpu_name[len(fallback)] = 0
	}

	ps: uint = 4096
	if host_page_size(mach_host_self(), &ps) != 0 || ps == 0 {
		ps = 16384
	}

	tb := _Darwin_Mach_Timebase_Info{numer = 1, denom = 1}
	_ = mach_timebase_info(&tb)
	if tb.denom == 0 do tb.denom = 1
	return u64(ps), f64(tb.numer) / f64(tb.denom)
}

@(private = "file")
_sysmon_thread_proc :: proc(t: ^thread.Thread) {
	context.allocator = runtime.default_allocator()
	local: Sysmon_Snapshot
	page_bytes, ns_per_tick := _detect_darwin_spec(&local)
	host_port := mach_host_self()

	prev_pid       := u32(0)
	prev_sys_total := u64(0)
	prev_sys_idle  := u64(0)
	have_sys_cpu   := false

	prev_proc_ns   := f64(0)
	prev_wall_tick := time.tick_now()
	have_proc_cpu  := false

	for {
		sync.mutex_lock(&_sm.mu)
		stop         := _sm.stop_req
		pid          := _sm.target_pid
		wcount       := min(_sm.target_wcount, u32(64))
		want_cpu     := _sm.want_cpu
		want_threads := _sm.want_threads
		want_mem     := _sm.want_mem
		sync.mutex_unlock(&_sm.mu)
		if stop do break

		if pid != prev_pid {
			prev_pid      = pid
			have_proc_cpu = false
		}

		now_tick := time.tick_now()
		wall_sec := time.duration_seconds(time.tick_since(prev_wall_tick))
		prev_wall_tick = now_tick
		if wall_sec < 0.05 do wall_sec = 0.5

		if want_cpu {
			cpu_info: _Darwin_Host_CPU_Load_Info
			cnt := _DARWIN_HOST_CPU_LOAD_INFO_COUNT
			if host_statistics(host_port, _DARWIN_HOST_CPU_LOAD_INFO, &cpu_info, &cnt) == 0 {
				tot  := u64(cpu_info.cpu_ticks[0]) + u64(cpu_info.cpu_ticks[1]) + u64(cpu_info.cpu_ticks[2]) + u64(cpu_info.cpu_ticks[3])
				idle := u64(cpu_info.cpu_ticks[2])
				if have_sys_cpu && tot > prev_sys_total {
					dtot  := f64(tot - prev_sys_total)
					didle := idle >= prev_sys_idle ? f64(idle - prev_sys_idle) : 0.0
					local.sys_cpu_pct = clamp(f32(((max(dtot - didle, 0.0)) / dtot) * 100.0), 0.0, 100.0)
				}
				prev_sys_total = tot
				prev_sys_idle  = idle
				have_sys_cpu   = true
			}
		}

		if (want_cpu || want_mem || want_threads) && pid != 0 {
			ti: _Darwin_Proc_TaskInfo
			got := proc_pidinfo(i32(pid), _DARWIN_PROC_PIDTASKINFO, 0, &ti, size_of(_Darwin_Proc_TaskInfo))
			if got == size_of(_Darwin_Proc_TaskInfo) {
				if want_mem {
					rss_mb := f32(f64(ti.pti_resident_size) / (1024.0 * 1024.0))
					local.engine_ram_working_mb = rss_mb
					local.engine_ram_private_mb = rss_mb
				}
				if want_cpu || want_threads {
					total_ns := f64(ti.pti_total_user + ti.pti_total_system) * ns_per_tick
					if have_proc_cpu && total_ns >= prev_proc_ns {
						dsec  := (total_ns - prev_proc_ns) / 1_000_000_000.0
						cores := f32(dsec / wall_sec)
						local.engine_cpu_cores_used = max(0.0, cores)
						local.engine_cpu_pct = clamp(cores / f32(max(local.cpu_logical_cores, u32(1))) * 100.0, 0.0, 100.0)
						local.active_worker_tids = wcount
					}
					prev_proc_ns  = total_ns
					have_proc_cpu = true
				}
			}
		}

		if want_mem {
			vm_info: _Darwin_VM_Statistics64
			vcnt := _DARWIN_HOST_VM_INFO64_COUNT
			if host_statistics64(host_port, _DARWIN_HOST_VM_INFO64, &vm_info, &vcnt) == 0 {
				used_pages := u64(vm_info.active_count) + u64(vm_info.wire_count) + u64(vm_info.compressor_page_count)
				used_mb := f32(f64(used_pages * page_bytes) / (1024.0 * 1024.0))
				local.sys_ram_used_mb = used_mb
				if local.sys_ram_total_mb > 0 {
					local.sys_ram_pct = clamp(used_mb / local.sys_ram_total_mb * 100.0, 0.0, 100.0)
				}
			}
		}

		local.hist_engine_cpu[local.hist_head]  = local.engine_cpu_pct
		local.hist_sys_cpu[local.hist_head]     = local.sys_cpu_pct
		local.hist_main_thread[local.hist_head] = local.main_thread_pct
		local.hist_engine_gpu[local.hist_head]  = local.engine_gpu_pct
		local.hist_sys_gpu[local.hist_head]     = local.sys_gpu_pct
		local.hist_head = (local.hist_head + 1) % SYSMON_HIST_CAP
		if local.hist_count < SYSMON_HIST_CAP do local.hist_count += 1
		local.sample_seq += 1
		local.valid = true

		sync.mutex_lock(&_sm.mu)
		_sm.pub = local
		sync.mutex_unlock(&_sm.mu)

		free_all(context.temp_allocator)
		for _ in 0 ..< 10 {
			sync.mutex_lock(&_sm.mu)
			s_now := _sm.stop_req
			sync.mutex_unlock(&_sm.mu)
			if s_now do break
			time.sleep(50 * time.Millisecond)
		}
	}
}

sysmon_start :: proc(engine_pid: u32) {
	sync.mutex_lock(&_sm.mu)
	defer sync.mutex_unlock(&_sm.mu)
	_sm.target_pid   = engine_pid
	_sm.want_cpu     = true
	_sm.want_threads = true
	_sm.want_gpu     = true
	_sm.want_mem     = true
	if _sm.started do return
	_sm.stop_req = false
	_sm.started  = true
	prev_a := context.allocator
	context.allocator = runtime.default_allocator()
	defer context.allocator = prev_a
	t := thread.create(_sysmon_thread_proc)
	if t != nil {
		thread.start(t)
		_sm.thr = t
	}
}

sysmon_stop :: proc() {
	sync.mutex_lock(&_sm.mu)
	if !_sm.started {
		sync.mutex_unlock(&_sm.mu)
		return
	}
	_sm.stop_req = true
	th := _sm.thr
	_sm.thr = nil
	_sm.started = false
	sync.mutex_unlock(&_sm.mu)
	if th != nil {
		thread.join(th)
		thread.destroy(th)
	}
}

sysmon_update_targets :: proc(
	engine_pid:   u32,
	main_tid:     u32,
	worker_count: u32,
	worker_tids:  [64]u32,
	want_cpu:     bool,
	want_threads: bool,
	want_gpu:     bool,
	want_mem:     bool,
) {
	sync.mutex_lock(&_sm.mu)
	_sm.target_pid      = engine_pid
	_sm.target_main_tid = main_tid
	_sm.target_wcount   = worker_count
	_sm.target_wtids    = worker_tids
	_sm.want_cpu        = want_cpu
	_sm.want_threads    = want_threads
	_sm.want_gpu        = want_gpu
	_sm.want_mem        = want_mem
	sync.mutex_unlock(&_sm.mu)
}

sysmon_read_snapshot :: proc() -> Sysmon_Snapshot {
	sync.mutex_lock(&_sm.mu)
	defer sync.mutex_unlock(&_sm.mu)
	return _sm.pub
}
