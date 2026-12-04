#+build windows
package overwatch_app

// =============================================================================
// Overwatch V2 — Out-of-Process Windows Hardware & Thread Sampler (0.00 ns Engine Cost)
// =============================================================================
// Runs on a dedicated background thread inside `Haati_Overwatch.exe` at 2 Hz:
//   - CPU Topology: `GetLogicalProcessorInformationEx` + `GetSystemInfo` (ONCE)
//   - GPU Spec:     `dxgi.dll` `CreateDXGIFactory1` -> `EnumAdapters1` -> `GetDesc1` (ONCE)
//   - CPU %:        `GetSystemTimes` + `GetProcessTimes` (2 Hz)
//   - Thread %:     `OpenThread` + `GetThreadTimes` for Main Thread + Workers 0..63 (2 Hz)
//   - CPU RAM:      `GlobalMemoryStatusEx` + `K32GetProcessMemoryInfo` (2 Hz)
//   - GPU % & VRAM: `pdh.dll` WDDM GPU Engine & GPU Memory counters (1 Hz)
//
// Toggling any card OFF in Overwatch V2 immediately skips its OS queries.

import "base:runtime"
import "core:fmt"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"
import win32 "core:sys/windows"
import ow "haati:engine/overwatch_ipc"

foreign import _sm_k32 "system:Kernel32.lib"
foreign import _sm_psapi "system:Psapi.lib"

@(private = "file")
_MEMORYSTATUSEX :: struct {
	dwLength:                win32.DWORD,
	dwMemoryLoad:            win32.DWORD,
	ullTotalPhys:            u64,
	ullAvailPhys:            u64,
	ullTotalPageFile:        u64,
	ullAvailPageFile:        u64,
	ullTotalVirtual:         u64,
	ullAvailVirtual:         u64,
	ullAvailExtendedVirtual: u64,
}

@(private = "file")
_PROCESS_MEMORY_COUNTERS :: struct {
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
foreign _sm_k32 {
	@(link_name = "GetSystemTimes")
	_k32_GetSystemTimes :: proc(lpIdleTime, lpKernelTime, lpUserTime: ^win32.FILETIME) -> win32.BOOL ---
	@(link_name = "GetProcessTimes")
	_k32_GetProcessTimes :: proc(hProcess: win32.HANDLE, lpCreation, lpExit, lpKernel, lpUser: ^win32.FILETIME) -> win32.BOOL ---
	@(link_name = "GetThreadTimes")
	_k32_GetThreadTimes :: proc(hThread: win32.HANDLE, lpCreation, lpExit, lpKernel, lpUser: ^win32.FILETIME) -> win32.BOOL ---
	@(link_name = "GlobalMemoryStatusEx")
	_k32_GlobalMemoryStatusEx :: proc(lpBuffer: ^_MEMORYSTATUSEX) -> win32.BOOL ---
	@(link_name = "GetLogicalProcessorInformationEx")
	_k32_GetLogicalProcessorInformationEx :: proc(RelationshipType: win32.DWORD, Buffer: rawptr, ReturnedLength: ^win32.DWORD) -> win32.BOOL ---
}

@(default_calling_convention = "system")
foreign _sm_psapi {
	@(link_name = "K32GetProcessMemoryInfo")
	_psapi_GetProcessMemoryInfo :: proc(Process: win32.HANDLE, ppsmemCounters: ^_PROCESS_MEMORY_COUNTERS, cb: win32.DWORD) -> win32.BOOL ---
}

// =============================================================================
// Dynamic `dxgi.dll` (ONCE at startup for GPU Name + Total Dedicated VRAM)
// =============================================================================

@(private = "file")
_DXGI_GUID :: struct {
	Data1: u32,
	Data2: u16,
	Data3: u16,
	Data4: [8]u8,
}

@(private = "file")
_DXGI_ADAPTER_DESC1 :: struct {
	Description:           [128]u16,
	VendorId:              u32,
	DeviceId:              u32,
	SubSysId:              u32,
	Revision:              u32,
	DedicatedVideoMemory:  uint,
	DedicatedSystemMemory: uint,
	SharedSystemMemory:    uint,
	AdapterLuid:           [2]u32,
	Flags:                 u32,
}

@(private = "file")
_COM_VTable_Header :: struct {
	QueryInterface: proc "system" (this: rawptr, riid: ^_DXGI_GUID, ppv: ^rawptr) -> i32,
	AddRef:         proc "system" (this: rawptr) -> u32,
	Release:        proc "system" (this: rawptr) -> u32,
}

@(private = "file")
_IDXGIFactory1_VTable :: struct {
	using _unk:    _COM_VTable_Header,
	_obj_pad:      [4]rawptr, // SetPrivateData, SetPrivateDataInterface, GetPrivateData, GetParent
	_fac_pad:      [5]rawptr, // EnumAdapters, MakeWindowAssociation, GetWindowAssociation, CreateSwapChain, CreateSoftwareAdapter
	EnumAdapters1: proc "system" (this: rawptr, Adapter: u32, ppAdapter: ^rawptr) -> i32,
}

@(private = "file")
_IDXGIAdapter1_VTable :: struct {
	using _unk: _COM_VTable_Header,
	_obj_pad:   [4]rawptr,
	_adp_pad:   [3]rawptr, // EnumOutputs, GetDesc, CheckInterfaceSupport
	GetDesc1:   proc "system" (this: rawptr, pDesc: ^_DXGI_ADAPTER_DESC1) -> i32,
}

@(private = "file")
_COM_Object :: struct {
	vtable: rawptr,
}

@(private = "file")
_probe_primary_gpu_dxgi :: proc() -> (name_utf8: string, vram_mb: f32) {
	dll := win32.LoadLibraryW(win32.L("dxgi.dll"))
	if dll == nil do return "GPU (Unknown)", 0
	defer win32.FreeLibrary(dll)

	fn_raw := win32.GetProcAddress(dll, "CreateDXGIFactory1")
	if fn_raw == nil do return "GPU (Unknown)", 0
	CreateDXGIFactory1 := cast(proc "system" (riid: ^_DXGI_GUID, ppFactory: ^rawptr) -> i32)fn_raw

	iid_factory1 := _DXGI_GUID{0x770aae78, 0xf26f, 0x4dba, {0xa8, 0x29, 0x25, 0x3c, 0x83, 0xd1, 0xb3, 0x87}}
	factory_ptr: rawptr
	if CreateDXGIFactory1(&iid_factory1, &factory_ptr) < 0 || factory_ptr == nil {
		return "GPU (Unknown)", 0
	}
	fac_vt := cast(^_IDXGIFactory1_VTable)(cast(^_COM_Object)factory_ptr).vtable
	defer fac_vt.Release(factory_ptr)

	best_name := "GPU (Unknown)"
	best_vram: uint = 0
	for idx := u32(0); idx < 16; idx += 1 {
		adp_ptr: rawptr
		hr := fac_vt.EnumAdapters1(factory_ptr, idx, &adp_ptr)
		if hr < 0 || adp_ptr == nil do break
		adp_vt := cast(^_IDXGIAdapter1_VTable)(cast(^_COM_Object)adp_ptr).vtable
		desc: _DXGI_ADAPTER_DESC1
		if adp_vt.GetDesc1(adp_ptr, &desc) >= 0 {
			is_software := (desc.Flags & 2) != 0 // DXGI_ADAPTER_FLAG_SOFTWARE
			if !is_software && (desc.DedicatedVideoMemory > best_vram || best_vram == 0) {
				best_vram = desc.DedicatedVideoMemory
				if s, serr := win32.utf16_to_utf8(desc.Description[:], context.temp_allocator); serr == nil {
					best_name = strings.trim_right_null(s)
				}
			}
		}
		adp_vt.Release(adp_ptr)
	}
	return best_name, f32(f64(best_vram) / (1024.0 * 1024.0))
}

// =============================================================================
// Dynamic `pdh.dll` (Out-of-Process WDDM GPU % & VRAM Counters, 1 Hz)
// =============================================================================

@(private = "file") _PDH_FMT_DOUBLE   :: win32.DWORD(0x00000200)
@(private = "file") _PDH_MORE_DATA    :: win32.DWORD(0x800007D2)
@(private = "file") _PDH_CSTATUS_OK   :: win32.DWORD(0x00000000)
@(private = "file") _PDH_CSTATUS_NEW  :: win32.DWORD(0x00000001)

@(private = "file")
_PDH_FMT_COUNTERVALUE :: struct {
	CStatus:     win32.DWORD,
	_pad:        win32.DWORD,
	doubleValue: f64,
}
#assert(size_of(_PDH_FMT_COUNTERVALUE) == 16)

@(private = "file")
_PDH_FMT_COUNTERVALUE_ITEM_W :: struct {
	szName:   [^]u16,
	FmtValue: _PDH_FMT_COUNTERVALUE,
}
#assert(size_of(_PDH_FMT_COUNTERVALUE_ITEM_W) == 24)

@(private = "file")
_PDH_State :: struct {
	dll:                win32.HMODULE,
	open_query:         proc "system" (szDataSource: win32.LPCWSTR, dwUserData: uintptr, phQuery: ^rawptr) -> win32.DWORD,
	add_eng_counter:    proc "system" (hQuery: rawptr, szFullCounterPath: win32.LPCWSTR, dwUserData: uintptr, phCounter: ^rawptr) -> win32.DWORD,
	collect_query:      proc "system" (hQuery: rawptr) -> win32.DWORD,
	get_fmt_array:      proc "system" (hCounter: rawptr, dwFormat: win32.DWORD, lpdwBufferSize: ^win32.DWORD, lpdwItemCount: ^win32.DWORD, ItemBuffer: rawptr) -> win32.DWORD,
	close_query:        proc "system" (hQuery: rawptr) -> win32.DWORD,

	query:              rawptr,
	c_gpu_eng:          rawptr,
	c_proc_vram_ded:    rawptr,
	c_proc_vram_shared: rawptr,
	c_adp_vram_ded:     rawptr,
	primed:             bool,
	ok:                 bool,
	scratch_buf:        [dynamic]u8,
}

@(private = "file")
_pdh_init :: proc(p: ^_PDH_State) -> bool {
	if p.ok do return true
	dll := win32.LoadLibraryW(win32.L("pdh.dll"))
	if dll == nil do return false
	p.dll                = dll
	p.open_query         = cast(type_of(p.open_query))win32.GetProcAddress(dll, "PdhOpenQueryW")
	p.add_eng_counter    = cast(type_of(p.add_eng_counter))win32.GetProcAddress(dll, "PdhAddEnglishCounterW")
	p.collect_query      = cast(type_of(p.collect_query))win32.GetProcAddress(dll, "PdhCollectQueryData")
	p.get_fmt_array      = cast(type_of(p.get_fmt_array))win32.GetProcAddress(dll, "PdhGetFormattedCounterArrayW")
	p.close_query        = cast(type_of(p.close_query))win32.GetProcAddress(dll, "PdhCloseQuery")
	if p.open_query == nil || p.add_eng_counter == nil || p.collect_query == nil || p.get_fmt_array == nil || p.close_query == nil {
		win32.FreeLibrary(dll)
		p.dll = nil
		return false
	}

	if p.open_query(nil, 0, &p.query) != 0 || p.query == nil {
		win32.FreeLibrary(dll)
		p.dll = nil
		return false
	}

	_ = p.add_eng_counter(p.query, win32.L("\\GPU Engine(*)\\Utilization Percentage"), 0, &p.c_gpu_eng)
	_ = p.add_eng_counter(p.query, win32.L("\\GPU Process Memory(*)\\Dedicated Usage"), 0, &p.c_proc_vram_ded)
	_ = p.add_eng_counter(p.query, win32.L("\\GPU Process Memory(*)\\Shared Usage"), 0, &p.c_proc_vram_shared)
	_ = p.add_eng_counter(p.query, win32.L("\\GPU Adapter Memory(*)\\Dedicated Usage"), 0, &p.c_adp_vram_ded)
	if p.c_gpu_eng == nil && p.c_proc_vram_ded == nil {
		_ = p.close_query(p.query)
		p.query = nil
		win32.FreeLibrary(dll)
		p.dll = nil
		return false
	}

	// First collect primes rate counters (`Utilization Percentage` requires 2 samples)
	_ = p.collect_query(p.query)
	p.primed = false
	p.ok = true
	return true
}

@(private = "file")
_pdh_shutdown :: proc(p: ^_PDH_State) {
	if p.query != nil && p.close_query != nil {
		_ = p.close_query(p.query)
		p.query = nil
	}
	if p.dll != nil {
		win32.FreeLibrary(p.dll)
		p.dll = nil
	}
	delete(p.scratch_buf)
	p^ = {}
}

@(private = "file")
_pdh_read_array :: proc(p: ^_PDH_State, counter: rawptr) -> []_PDH_FMT_COUNTERVALUE_ITEM_W {
	if !p.ok || counter == nil do return nil
	buf_sz: win32.DWORD = 0
	cnt:    win32.DWORD = 0
	st := p.get_fmt_array(counter, _PDH_FMT_DOUBLE, &buf_sz, &cnt, nil)
	if st != _PDH_MORE_DATA || buf_sz == 0 do return nil
	if int(buf_sz) > len(p.scratch_buf) {
		prev_a := context.allocator
		context.allocator = runtime.default_allocator()
		resize(&p.scratch_buf, int(buf_sz) + 256)
		context.allocator = prev_a
	}
	st = p.get_fmt_array(counter, _PDH_FMT_DOUBLE, &buf_sz, &cnt, raw_data(p.scratch_buf))
	if st != 0 || cnt == 0 do return nil
	items := cast([^]_PDH_FMT_COUNTERVALUE_ITEM_W)raw_data(p.scratch_buf)
	return items[:cnt]
}

@(private = "file")
_wstr_to_temp_utf8 :: proc(ws: [^]u16) -> string {
	if ws == nil do return ""
	n := 0
	for n < 512 && ws[n] != 0 do n += 1
	if n == 0 do return ""
	s, err := win32.utf16_to_utf8(ws[:n], context.temp_allocator)
	if err != nil do return ""
	return s
}

@(private = "file")
_pdh_sample_gpu :: proc(p: ^_PDH_State, engine_pid: u32, snap: ^Sysmon_Snapshot) {
	if !p.ok || p.query == nil do return
	if p.collect_query(p.query) != 0 do return
	if !p.primed {
		p.primed = true
		return
	}

	pid_pref := engine_pid != 0 ? fmt.tprintf("pid_%d_", engine_pid) : ""
	snap.gpu_counters_ok = true

	// 1. GPU Engine Utilization % (System + Engine broken down by 3D / Compute / Copy)
	if items := _pdh_read_array(p, p.c_gpu_eng); len(items) > 0 {
		eng_3d, eng_comp, eng_copy, eng_other: f64
		sys_3d, sys_comp, sys_copy, sys_other: f64
		for it in items {
			cs := it.FmtValue.CStatus
			if cs != _PDH_CSTATUS_OK && cs != _PDH_CSTATUS_NEW do continue
			v := it.FmtValue.doubleValue
			if v <= 0.0 || v > 100.0 do continue
			nm := _wstr_to_temp_utf8(it.szName)
			is_eng, ek := sysmon_parse_pdh_gpu_instance(nm, pid_pref)
			switch ek {
			case 1:
				sys_3d += v
				if is_eng do eng_3d += v
			case 2:
				sys_comp += v
				if is_eng do eng_comp += v
			case 3:
				sys_copy += v
				if is_eng do eng_copy += v
			case:
				sys_other += v
				if is_eng do eng_other += v
			}
		}
		snap.engine_gpu_3d_pct      = f32(clamp(eng_3d, 0, 100))
		snap.engine_gpu_compute_pct = f32(clamp(eng_comp, 0, 100))
		snap.engine_gpu_copy_pct    = f32(clamp(eng_copy, 0, 100))
		snap.engine_gpu_pct         = f32(clamp(max(max(eng_3d, eng_comp), max(eng_copy, eng_other)), 0, 100))
		snap.sys_gpu_pct            = f32(clamp(max(max(sys_3d, sys_comp), max(sys_copy, sys_other)), 0, 100))
	}

	// 2. Engine Dedicated & Shared VRAM (MB)
	if pid_pref != "" {
		if items := _pdh_read_array(p, p.c_proc_vram_ded); len(items) > 0 {
			total_b: f64 = 0
			for it in items {
				cs := it.FmtValue.CStatus
				if cs != _PDH_CSTATUS_OK && cs != _PDH_CSTATUS_NEW do continue
				nm := _wstr_to_temp_utf8(it.szName)
				if strings.has_prefix(nm, pid_pref) && it.FmtValue.doubleValue > 0 {
					total_b += it.FmtValue.doubleValue
				}
			}
			snap.engine_vram_ded_mb = f32(total_b / (1024.0 * 1024.0))
		}
		if items := _pdh_read_array(p, p.c_proc_vram_shared); len(items) > 0 {
			total_b: f64 = 0
			for it in items {
				cs := it.FmtValue.CStatus
				if cs != _PDH_CSTATUS_OK && cs != _PDH_CSTATUS_NEW do continue
				nm := _wstr_to_temp_utf8(it.szName)
				if strings.has_prefix(nm, pid_pref) && it.FmtValue.doubleValue > 0 {
					total_b += it.FmtValue.doubleValue
				}
			}
			snap.engine_vram_shared_mb = f32(total_b / (1024.0 * 1024.0))
		}
	}

	// 3. System-Wide GPU Adapter Dedicated VRAM Used (MB)
	if items := _pdh_read_array(p, p.c_adp_vram_ded); len(items) > 0 {
		best_b: f64 = 0
		for it in items {
			cs := it.FmtValue.CStatus
			if cs != _PDH_CSTATUS_OK && cs != _PDH_CSTATUS_NEW do continue
			if it.FmtValue.doubleValue > best_b {
				best_b = it.FmtValue.doubleValue
			}
		}
		snap.sys_vram_ded_mb = f32(best_b / (1024.0 * 1024.0))
	}
}

// =============================================================================
// CPU Topology & Win32 Process/Thread Times Helpers
// =============================================================================

@(private = "file")
_ft_u64 :: #force_inline proc "contextless" (ft: win32.FILETIME) -> u64 {
	return (u64(ft.dwHighDateTime) << 32) | u64(ft.dwLowDateTime)
}

@(private = "file")
_probe_cpu_cores :: proc() -> (physical: u32, logical: u32) {
	si: win32.SYSTEM_INFO
	win32.GetSystemInfo(&si)
	logical = max(u32(si.dwNumberOfProcessors), 1)

	buf_len: win32.DWORD = 0
	_ = _k32_GetLogicalProcessorInformationEx(0, nil, &buf_len) // RelationProcessorCore == 0
	if buf_len > 0 && buf_len < 1024 * 1024 {
		buf := make([]u8, int(buf_len), context.temp_allocator)
		if _k32_GetLogicalProcessorInformationEx(0, raw_data(buf), &buf_len) != win32.FALSE {
			off := 0
			for off + 8 <= int(buf_len) {
				rel := (cast(^u32)&buf[off])^
				sz  := (cast(^u32)&buf[off + 4])^
				if sz < 8 do break
				if rel == 0 {
					physical += 1
				}
				off += int(sz)
			}
		}
	}
	if physical == 0 do physical = logical
	return physical, logical
}

// =============================================================================
// Background Sampler Thread State (Zero Blocking on Overwatch UI OR Engine!)
// =============================================================================

@(private = "file")
_Thread_Sample_Slot :: struct {
	tid:      u32,
	handle:   win32.HANDLE,
	prev_cpu: u64,
	has_prev: bool,
}

@(private = "file")
_Sysmon_Worker :: struct {
	mu:              sync.Mutex,
	started:         bool,
	stop_req:        bool,
	thr:             ^thread.Thread,

	// Requested targets (updated by Overwatch main loop)
	target_pid:      u32,
	target_main_tid: u32,
	target_wcount:   u32,
	target_wtids:    [64]u32,
	want_cpu:        bool,
	want_threads:    bool,
	want_gpu:        bool,
	want_mem:        bool,

	// Published snapshot read by Overwatch GDI paint & autopsy writer
	pub:             Sysmon_Snapshot,
}

@(private = "file")
_sm: _Sysmon_Worker

@(private = "file")
_close_thread_slot :: proc(slot: ^_Thread_Sample_Slot) {
	if slot.handle != nil {
		win32.CloseHandle(slot.handle)
		slot.handle = nil
	}
	slot.tid      = 0
	slot.prev_cpu = 0
	slot.has_prev = false
}

@(private = "file")
_sample_thread_slot :: proc(slot: ^_Thread_Sample_Slot, want_tid: u32, wall_100ns: f64) -> f32 {
	if want_tid == 0 {
		if slot.handle != nil do _close_thread_slot(slot)
		return 0
	}
	if slot.tid != want_tid {
		_close_thread_slot(slot)
		THREAD_QUERY_LIMITED_INFORMATION :: win32.DWORD(0x0800)
		slot.handle = win32.OpenThread(THREAD_QUERY_LIMITED_INFORMATION, win32.FALSE, win32.DWORD(want_tid))
		slot.tid    = want_tid
	}
	if slot.handle == nil do return 0
	ct, et, kt, ut: win32.FILETIME
	if _k32_GetThreadTimes(slot.handle, &ct, &et, &kt, &ut) == win32.FALSE do return 0
	now_cpu := _ft_u64(kt) + _ft_u64(ut)
	pct: f32 = 0
	if slot.has_prev && now_cpu >= slot.prev_cpu && wall_100ns > 1.0 {
		pct = f32(clamp(100.0 * f64(now_cpu - slot.prev_cpu) / wall_100ns, 0.0, 100.0))
	}
	slot.prev_cpu = now_cpu
	slot.has_prev = true
	return pct
}

@(private = "file")
_sysmon_thread_proc :: proc(t: ^thread.Thread) {
	_ = t
	context = runtime.default_context()

	phys_cores, log_cores := _probe_cpu_cores()
	gpu_name_s, gpu_vram_mb := _probe_primary_gpu_dxgi()
	msex_init: _MEMORYSTATUSEX
	msex_init.dwLength = size_of(_MEMORYSTATUSEX)
	sys_ram_total_mb: f32 = 0
	if _k32_GlobalMemoryStatusEx(&msex_init) != win32.FALSE {
		sys_ram_total_mb = f32(f64(msex_init.ullTotalPhys) / (1024.0 * 1024.0))
	}

	local: Sysmon_Snapshot
	local.cpu_physical_cores = phys_cores
	local.cpu_logical_cores  = log_cores
	ow.write_fixed_str(local.gpu_name[:], gpu_name_s)
	local.gpu_vram_total_mb  = gpu_vram_mb
	local.sys_ram_total_mb   = sys_ram_total_mb

	pdh: _PDH_State
	defer _pdh_shutdown(&pdh)

	proc_pid:      u32 = 0
	proc_handle:   win32.HANDLE = nil
	defer if proc_handle != nil do win32.CloseHandle(proc_handle)

	main_slot:     _Thread_Sample_Slot
	worker_slots:  [64]_Thread_Sample_Slot
	defer {
		_close_thread_slot(&main_slot)
		for &ws in worker_slots do _close_thread_slot(&ws)
	}

	prev_sys_idle, prev_sys_kern, prev_sys_user: u64
	has_prev_sys := false
	prev_proc_cpu: u64 = 0
	has_prev_proc := false
	prev_tick := time.tick_now()
	gpu_tick_div := 0

	for {
		sync.mutex_lock(&_sm.mu)
		stop         := _sm.stop_req
		want_pid     := _sm.target_pid
		want_main    := _sm.target_main_tid
		want_wc      := min(int(_sm.target_wcount), 64)
		want_wtids   := _sm.target_wtids
		want_cpu     := _sm.want_cpu
		want_threads := _sm.want_threads
		want_gpu     := _sm.want_gpu
		want_mem     := _sm.want_mem
		sync.mutex_unlock(&_sm.mu)

		if stop do break

		now_tick := time.tick_now()
		dt_ns := f64(time.duration_nanoseconds(time.tick_diff(prev_tick, now_tick)))
		wall_100ns := dt_ns / 100.0
		prev_tick = now_tick

		// Reopen target engine process handle if PID changed
		if want_pid != proc_pid {
			if proc_handle != nil {
				win32.CloseHandle(proc_handle)
				proc_handle = nil
			}
			proc_pid      = want_pid
			has_prev_proc = false
			prev_proc_cpu = 0
			if proc_pid != 0 {
				PROCESS_QUERY_LIMITED_INFORMATION :: win32.DWORD(0x1000)
				proc_handle = win32.OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, win32.FALSE, win32.DWORD(proc_pid))
			}
		}

		// 1. CPU % (System + Engine Process)
		if want_cpu || want_threads {
			idle_ft, kern_ft, user_ft: win32.FILETIME
			if _k32_GetSystemTimes(&idle_ft, &kern_ft, &user_ft) != win32.FALSE {
				ni := _ft_u64(idle_ft)
				nk := _ft_u64(kern_ft)
				nu := _ft_u64(user_ft)
				if has_prev_sys && nk >= prev_sys_kern && nu >= prev_sys_user && ni >= prev_sys_idle {
					dtot := f64((nk - prev_sys_kern) + (nu - prev_sys_user))
					didl := f64(ni - prev_sys_idle)
					if dtot > 1.0 {
						local.sys_cpu_pct = f32(clamp(100.0 * (dtot - didl) / dtot, 0.0, 100.0))
					}
				}
				prev_sys_idle = ni
				prev_sys_kern = nk
				prev_sys_user = nu
				has_prev_sys  = true
			}

			if proc_handle != nil {
				ct, et, kt, ut: win32.FILETIME
				if _k32_GetProcessTimes(proc_handle, &ct, &et, &kt, &ut) != win32.FALSE {
					ncpu := _ft_u64(kt) + _ft_u64(ut)
					if has_prev_proc && ncpu >= prev_proc_cpu && wall_100ns > 1.0 {
						cores_used := f64(ncpu - prev_proc_cpu) / wall_100ns
						local.engine_cpu_cores_used = f32(clamp(cores_used, 0.0, f64(log_cores)))
						local.engine_cpu_pct        = f32(clamp(100.0 * cores_used / f64(log_cores), 0.0, 100.0))
					}
					prev_proc_cpu = ncpu
					has_prev_proc = true
				}
			}
		}

		// 2. Per-Thread OS CPU % (Main Thread + Workers 0..N)
		if want_threads {
			local.main_thread_pct = _sample_thread_slot(&main_slot, want_main, wall_100ns)
			sum_w: f32 = 0
			active_w: u32 = 0
			for wi in 0 ..< 64 {
				wtid := wi < want_wc ? want_wtids[wi] : 0
				if wtid != 0 {
					p := _sample_thread_slot(&worker_slots[wi], wtid, wall_100ns)
					local.worker_cpu_pct[wi] = p
					sum_w += p
					active_w += 1
				} else {
					if worker_slots[wi].handle != nil do _close_thread_slot(&worker_slots[wi])
					local.worker_cpu_pct[wi] = 0
				}
			}
			local.active_worker_tids       = active_w
			local.workers_cores_used       = sum_w / 100.0
			local.workers_avg_pct          = active_w > 0 ? (sum_w / f32(active_w)) : 0
			local.other_threads_cores_used = max(local.engine_cpu_cores_used - (local.main_thread_pct / 100.0) - local.workers_cores_used, 0.0)
		}

		// 3. CPU RAM (System + Engine Working Set / Private Commit)
		if want_mem {
			msex: _MEMORYSTATUSEX
			msex.dwLength = size_of(_MEMORYSTATUSEX)
			if _k32_GlobalMemoryStatusEx(&msex) != win32.FALSE && msex.ullTotalPhys > 0 {
				tot_mb := f32(f64(msex.ullTotalPhys) / (1024.0 * 1024.0))
				av_mb  := f32(f64(msex.ullAvailPhys) / (1024.0 * 1024.0))
				local.sys_ram_total_mb = tot_mb
				local.sys_ram_used_mb  = max(tot_mb - av_mb, 0)
				local.sys_ram_pct      = clamp(100.0 * local.sys_ram_used_mb / tot_mb, 0, 100)
			}
			if proc_handle != nil {
				pmc: _PROCESS_MEMORY_COUNTERS
				pmc.cb = size_of(_PROCESS_MEMORY_COUNTERS)
				if _psapi_GetProcessMemoryInfo(proc_handle, &pmc, pmc.cb) != win32.FALSE {
					local.engine_ram_working_mb = f32(f64(pmc.WorkingSetSize) / (1024.0 * 1024.0))
					local.engine_ram_private_mb = f32(f64(pmc.PagefileUsage) / (1024.0 * 1024.0))
				}
			}
		}

		// 4. GPU Utilization % & VRAM via WDDM PDH (1 Hz = every 2nd 500 ms tick)
		if want_gpu || want_mem {
			if !pdh.ok {
				_ = _pdh_init(&pdh)
			}
			if pdh.ok && (gpu_tick_div % 2 == 0 || !pdh.primed) {
				_pdh_sample_gpu(&pdh, proc_pid, &local)
			}
			gpu_tick_div += 1
		}

		// Append rolling sparkline sample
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
		// Sleep 500 ms in small 50 ms slices so stop exits immediately!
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
