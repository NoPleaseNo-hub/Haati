#+build linux
package overwatch_app

// =============================================================================
// Overwatch V2 — Out-of-Process Linux / SteamOS Hardware Sampler
// =============================================================================
// Runs on a dedicated 2 Hz background thread inside `Haati_Overwatch`:
//   - CPU Topology: `/proc/cpuinfo` physical/logical cores + `_CLK_TCK`/`_PAGESIZE` (ONCE)
//   - GPU Spec:     `/sys/class/drm/card*/device` (amdgpu VRAM + product/PCI ID) (ONCE)
//   - CPU %:        `/proc/stat` + `/proc/<pid>/stat` (2 Hz)
//   - Thread %:     `/proc/<pid>/task/<tid>/stat` for Main + Workers 0..63 (2 Hz)
//   - CPU RAM:      `/proc/meminfo` + `/proc/<pid>/status` (2 Hz)
//   - GPU % & VRAM: DRM sysfs `gpu_busy_percent`, `mem_info_vram_used`, `mem_info_gtt_used` (2 Hz)

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:sync"
import posix "core:sys/posix"
import "core:thread"
import "core:time"

@(private = "file")
_Linux_Sysmon_State :: struct {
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
_sm: _Linux_Sysmon_State

@(private = "file")
_read_proc_text :: proc(path: string) -> (string, bool) {
	raw, err := os.read_entire_file(path, context.temp_allocator)
	if err != nil || len(raw) == 0 do return "", false
	return string(raw), true
}

@(private = "file")
_read_sysfs_u64 :: proc(dir, leaf: string) -> (u64, bool) {
	path := fmt.tprintf("%s/%s", dir, leaf)
	txt, ok := _read_proc_text(path)
	if !ok do return 0, false
	return strconv.parse_u64(strings.trim_space(txt))
}

@(private = "file")
_detect_linux_topology :: proc(snap: ^Sysmon_Snapshot) {
	logical := u32(0)
	// Track unique (physical_id << 16 | core_id) pairs up to 256 logical cores.
	seen_cores: [256]u64
	seen_count := 0
	if txt, ok := _read_proc_text("/proc/cpuinfo"); ok {
		cur_phys := u64(0)
		cur_core := u64(0)
		have_phys := false
		have_core := false
		rest := txt
		for line in strings.split_lines_iterator(&rest) {
			trim := strings.trim_space(line)
			if trim == "" {
				if have_core {
					key := ((cur_phys & 0xFFFF_FFFF) << 32) | (cur_core & 0xFFFF_FFFF)
					dup := false
					for i in 0 ..< seen_count {
						if seen_cores[i] == key {
							dup = true
							break
						}
					}
					if !dup && seen_count < len(seen_cores) {
						seen_cores[seen_count] = key
						seen_count += 1
					}
				}
				cur_phys, cur_core = 0, 0
				have_phys, have_core = false, false
				continue
			}
			colon := strings.index_byte(trim, ':')
			if colon <= 0 do continue
			key := strings.trim_space(trim[:colon])
			val := strings.trim_space(trim[colon + 1:])
			switch key {
			case "processor":
				logical += 1
			case "physical id":
				if v, pok := strconv.parse_u64(val); pok {
					cur_phys = v
					have_phys = true
				}
			case "core id":
				if v, pok := strconv.parse_u64(val); pok {
					cur_core = v
					have_core = true
				}
			}
			_ = have_phys
		}
		if have_core {
			key := ((cur_phys & 0xFFFF_FFFF) << 32) | (cur_core & 0xFFFF_FFFF)
			dup := false
			for i in 0 ..< seen_count {
				if seen_cores[i] == key {
					dup = true
					break
				}
			}
			if !dup && seen_count < len(seen_cores) {
				seen_cores[seen_count] = key
				seen_count += 1
			}
		}
	}
	if logical == 0 do logical = 1
	snap.cpu_logical_cores  = logical
	snap.cpu_physical_cores = seen_count > 0 ? u32(seen_count) : logical
}

@(private = "file")
_detect_linux_gpu :: proc(snap: ^Sysmon_Snapshot) -> (card_dev_dir: string) {
	best_dir := ""
	for i in 0 ..< 8 {
		cand := fmt.tprintf("/sys/class/drm/card%d/device", i)
		if !os.exists(cand) do continue
		has_busy := os.exists(fmt.tprintf("%s/gpu_busy_percent", cand))
		has_vram := os.exists(fmt.tprintf("%s/mem_info_vram_total", cand))
		if !has_busy && !has_vram {
			if best_dir == "" && os.exists(fmt.tprintf("%s/uevent", cand)) {
				best_dir = cand
			}
			continue
		}
		best_dir = cand
		break
	}
	if best_dir == "" do return ""

	name := ""
	if ptxt, pok := _read_proc_text(fmt.tprintf("%s/product_name", best_dir)); pok {
		name = strings.trim_space(ptxt)
	}
	if name == "" {
		drv := ""
		pci := ""
		if utxt, uok := _read_proc_text(fmt.tprintf("%s/uevent", best_dir)); uok {
			rest := utxt
			for line in strings.split_lines_iterator(&rest) {
				if strings.has_prefix(line, "DRIVER=") {
					drv = strings.trim_space(line[len("DRIVER="):])
				} else if strings.has_prefix(line, "PCI_ID=") {
					pci = strings.trim_space(line[len("PCI_ID="):])
				}
			}
		}
		if drv != "" && pci != "" {
			name = fmt.tprintf("%s (%s)", drv, pci)
		} else if drv != "" {
			name = drv
		} else {
			name = "DRM GPU"
		}
	}
	n := min(len(name), len(snap.gpu_name) - 1)
	if n > 0 {
		copy(snap.gpu_name[:n], name[:n])
		snap.gpu_name[n] = 0
	}
	if vram_b, vok := _read_sysfs_u64(best_dir, "mem_info_vram_total"); vok && vram_b > 0 {
		snap.gpu_vram_total_mb = f32(f64(vram_b) / (1024.0 * 1024.0))
	}
	return strings.clone(best_dir)
}

@(private = "file")
_parse_fdinfo_u64_prefix :: proc(val: string) -> (u64, bool) {
	s := strings.trim_space(val)
	if s == "" do return 0, false
	end := 0
	for end < len(s) && s[end] >= '0' && s[end] <= '9' {
		end += 1
	}
	if end == 0 do return 0, false
	return strconv.parse_u64(s[:end])
}

@(private = "file")
_sample_linux_drm_fdinfo :: proc(pid: u32) -> (gfx_ns: u64, compute_ns: u64, vram_mb: f32, gtt_mb: f32, ok: bool) {
	dir_path := fmt.tprintf("/proc/%d/fdinfo", pid)
	dh, derr := os.open(dir_path)
	if derr != nil do return 0, 0, 0, 0, false
	entries, rerr := os.read_dir(dh, -1, context.temp_allocator)
	os.close(dh)
	if rerr != nil || len(entries) == 0 do return 0, 0, 0, 0, false

	seen_clients: [16]u64
	seen_count := 0
	total_vram_kib := u64(0)
	total_gtt_kib  := u64(0)
	found_any := false

	for e in entries {
		if e.type == .Directory do continue
		txt, tok := _read_proc_text(fmt.tprintf("%s/%s", dir_path, e.name))
		if !tok || !strings.contains(txt, "drm-client-id:") do continue

		client_id := u64(0)
		has_cid   := false
		cur_gfx   := u64(0)
		cur_comp  := u64(0)
		cur_vram  := u64(0)
		cur_gtt   := u64(0)

		rest := txt
		for line in strings.split_lines_iterator(&rest) {
			colon := strings.index_byte(line, ':')
			if colon <= 0 do continue
			k := strings.trim_space(line[:colon])
			v := strings.trim_space(line[colon + 1:])
			switch k {
			case "drm-client-id":
				if parsed, pok := _parse_fdinfo_u64_prefix(v); pok {
					client_id = parsed
					has_cid   = true
				}
			case "drm-engine-gfx", "drm-engine-render":
				if parsed, pok := _parse_fdinfo_u64_prefix(v); pok do cur_gfx += parsed
			case "drm-engine-compute":
				if parsed, pok := _parse_fdinfo_u64_prefix(v); pok do cur_comp += parsed
			case "drm-memory-vram":
				if parsed, pok := _parse_fdinfo_u64_prefix(v); pok do cur_vram = parsed
			case "drm-memory-gtt":
				if parsed, pok := _parse_fdinfo_u64_prefix(v); pok do cur_gtt = parsed
			}
		}
		if !has_cid do continue
		dup := false
		for i in 0 ..< seen_count {
			if seen_clients[i] == client_id {
				dup = true
				break
			}
		}
		if dup do continue
		if seen_count < len(seen_clients) {
			seen_clients[seen_count] = client_id
			seen_count += 1
		}
		gfx_ns         += cur_gfx
		compute_ns     += cur_comp
		total_vram_kib += cur_vram
		total_gtt_kib  += cur_gtt
		found_any       = true
	}

	if !found_any do return 0, 0, 0, 0, false
	return gfx_ns, compute_ns, f32(f64(total_vram_kib) / 1024.0), f32(f64(total_gtt_kib) / 1024.0), true
}

@(private = "file")
_sysmon_thread_proc :: proc(t: ^thread.Thread) {
	context.allocator = runtime.default_allocator()
	local: Sysmon_Snapshot
	_detect_linux_topology(&local)
	gpu_dir := _detect_linux_gpu(&local)
	defer delete(gpu_dir)

	clk_tck := posix.sysconf(._CLK_TCK)
	if clk_tck <= 0 do clk_tck = 100
	ticks_per_sec := f64(clk_tck)

	prev_pid := u32(0)
	prev_sys_total := u64(0)
	prev_sys_idle  := u64(0)
	have_sys_cpu   := false

	prev_proc_ticks := u64(0)
	prev_wall_tick  := time.tick_now()
	have_proc_cpu   := false

	prev_main_tid   := u32(0)
	prev_main_ticks := u64(0)
	have_main_cpu   := false

	prev_wtids:  [64]u32
	prev_wticks: [64]u64
	have_wtick:  [64]bool

	prev_fdinfo_gfx_ns     := u64(0)
	prev_fdinfo_compute_ns := u64(0)
	have_fdinfo_gpu        := false

	for {
		sync.mutex_lock(&_sm.mu)
		stop         := _sm.stop_req
		pid          := _sm.target_pid
		main_tid     := _sm.target_main_tid
		wcount       := min(_sm.target_wcount, u32(64))
		wtids        := _sm.target_wtids
		want_cpu     := _sm.want_cpu
		want_threads := _sm.want_threads
		want_gpu     := _sm.want_gpu
		want_mem     := _sm.want_mem
		sync.mutex_unlock(&_sm.mu)
		if stop do break

		if pid != prev_pid {
			prev_pid        = pid
			have_proc_cpu   = false
			have_main_cpu   = false
			prev_main_tid   = 0
			have_wtick      = {}
			have_fdinfo_gpu = false
		}

		now_tick := time.tick_now()
		wall_sec := time.duration_seconds(time.tick_since(prev_wall_tick))
		prev_wall_tick = now_tick
		if wall_sec < 0.05 do wall_sec = 0.5

		if want_cpu {
			if stxt, sok := _read_proc_text("/proc/stat"); sok {
				if tot, idle, pok := parse_proc_stat_cpu_totals(stxt); pok {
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
			if pid != 0 {
				if ptxt, pok := _read_proc_text(fmt.tprintf("/proc/%d/stat", pid)); pok {
					if pticks, _, tok := parse_proc_pid_stat_ticks(ptxt); tok {
						if have_proc_cpu && pticks >= prev_proc_ticks {
							dsec := f64(pticks - prev_proc_ticks) / ticks_per_sec
							cores := f32(dsec / wall_sec)
							local.engine_cpu_cores_used = max(0.0, cores)
							local.engine_cpu_pct = clamp(cores / f32(max(local.cpu_logical_cores, u32(1))) * 100.0, 0.0, 100.0)
						}
						prev_proc_ticks = pticks
						have_proc_cpu   = true
					}
				}
			}
		}

		main_cores := f32(0)
		if want_threads && pid != 0 {
			if main_tid != prev_main_tid {
				prev_main_tid = main_tid
				have_main_cpu = false
			}
			if main_tid != 0 {
				if mtxt, mok := _read_proc_text(fmt.tprintf("/proc/%d/task/%d/stat", pid, main_tid)); mok {
					if mticks, _, tok := parse_proc_pid_stat_ticks(mtxt); tok {
						if have_main_cpu && mticks >= prev_main_ticks {
							dsec := f64(mticks - prev_main_ticks) / ticks_per_sec
							main_cores = f32(dsec / wall_sec)
							local.main_thread_pct = clamp(main_cores * 100.0, 0.0, 100.0)
						}
						prev_main_ticks = mticks
						have_main_cpu   = true
					}
				}
			}
			wsum := f32(0)
			wcores := f32(0)
			w_active := u32(0)
			for i in 0 ..< int(wcount) {
				tid := wtids[i]
				if tid == 0 {
					local.worker_cpu_pct[i] = 0
					have_wtick[i] = false
					continue
				}
				if tid != prev_wtids[i] {
					prev_wtids[i] = tid
					have_wtick[i] = false
				}
				if wtxt, wok := _read_proc_text(fmt.tprintf("/proc/%d/task/%d/stat", pid, tid)); wok {
					if wticks, _, tok := parse_proc_pid_stat_ticks(wtxt); tok {
						w_active += 1
						if have_wtick[i] && wticks >= prev_wticks[i] {
							dsec := f64(wticks - prev_wticks[i]) / ticks_per_sec
							cused := f32(dsec / wall_sec)
							pct := clamp(cused * 100.0, 0.0, 100.0)
							local.worker_cpu_pct[i] = pct
							wsum += pct
							wcores += max(0.0, cused)
						}
						prev_wticks[i] = wticks
						have_wtick[i]  = true
					}
				}
			}
			for i in int(wcount) ..< 64 {
				local.worker_cpu_pct[i] = 0
				have_wtick[i] = false
			}
			local.active_worker_tids       = w_active
			local.workers_cores_used       = wcores
			local.workers_avg_pct          = w_active > 0 ? clamp(wsum / f32(w_active), 0.0, 100.0) : 0.0
			local.other_threads_cores_used = max(0.0, local.engine_cpu_cores_used - main_cores - wcores)
		}

		if want_mem {
			if mtxt, mok := _read_proc_text("/proc/meminfo"); mok {
				if tot_mb, avail_mb, pok := parse_proc_meminfo_mb(mtxt); pok {
					used_mb := max(0.0, tot_mb - avail_mb)
					local.sys_ram_total_mb = tot_mb
					local.sys_ram_used_mb  = used_mb
					local.sys_ram_pct      = tot_mb > 0 ? clamp(used_mb / tot_mb * 100.0, 0.0, 100.0) : 0.0
				}
			}
			if pid != 0 {
				if ptxt, pok := _read_proc_text(fmt.tprintf("/proc/%d/status", pid)); pok {
					if rss_mb, rok := parse_proc_status_rss_mb(ptxt); rok {
						local.engine_ram_working_mb = rss_mb
						local.engine_ram_private_mb = rss_mb
					}
				}
			}
		}

		if want_gpu {
			if gpu_dir != "" {
				if busy, bok := _read_sysfs_u64(gpu_dir, "gpu_busy_percent"); bok {
					bp := clamp(f32(busy), 0.0, 100.0)
					local.gpu_counters_ok   = true
					local.sys_gpu_pct       = bp
					local.engine_gpu_pct    = bp
					local.engine_gpu_3d_pct = bp
				}
				if vused, vok := _read_sysfs_u64(gpu_dir, "mem_info_vram_used"); vok {
					vmb := f32(f64(vused) / (1024.0 * 1024.0))
					local.sys_vram_ded_mb    = vmb
					local.engine_vram_ded_mb = vmb
				}
				if gused, gok := _read_sysfs_u64(gpu_dir, "mem_info_gtt_used"); gok {
					local.engine_vram_shared_mb = f32(f64(gused) / (1024.0 * 1024.0))
				}
			}
			// Prefer per-process DRM fdinfo counters (SteamOS AMDGPU / Mesa RADV / ANV) when available
			if pid != 0 {
				if gfx_ns, comp_ns, fd_vram_mb, fd_gtt_mb, fok := _sample_linux_drm_fdinfo(pid); fok {
					local.gpu_counters_ok = true
					if fd_vram_mb > 0 do local.engine_vram_ded_mb = fd_vram_mb
					if fd_gtt_mb > 0  do local.engine_vram_shared_mb = fd_gtt_mb
					if have_fdinfo_gpu && wall_sec > 0.01 {
						dgfx  := gfx_ns >= prev_fdinfo_gfx_ns ? f64(gfx_ns - prev_fdinfo_gfx_ns) : 0.0
						dcomp := comp_ns >= prev_fdinfo_compute_ns ? f64(comp_ns - prev_fdinfo_compute_ns) : 0.0
						gfx_pct  := clamp(f32((dgfx / (wall_sec * 1_000_000_000.0)) * 100.0), 0.0, 100.0)
						comp_pct := clamp(f32((dcomp / (wall_sec * 1_000_000_000.0)) * 100.0), 0.0, 100.0)
						local.engine_gpu_3d_pct      = gfx_pct
						local.engine_gpu_compute_pct = comp_pct
						local.engine_gpu_pct         = clamp(max(gfx_pct, comp_pct), 0.0, 100.0)
						if local.sys_gpu_pct < local.engine_gpu_pct {
							local.sys_gpu_pct = local.engine_gpu_pct
						}
					}
					prev_fdinfo_gfx_ns     = gfx_ns
					prev_fdinfo_compute_ns = comp_ns
					have_fdinfo_gpu        = true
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
