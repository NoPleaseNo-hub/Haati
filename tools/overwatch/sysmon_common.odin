package overwatch_app

// =============================================================================
// Overwatch V2 — Shared Hardware Telemetry Snapshot, Bottleneck Classifier &
// Persistent Toggle Configuration (`sysmon_common.odin`)
// =============================================================================
// All OS/hardware sampling executes strictly OUT-OF-PROCESS inside
// `Haati_Overwatch.exe` on a dedicated 2 Hz background thread, guaranteeing
// `0.00 ns` overhead inside `Haati.exe`.

import "core:encoding/json"
import "core:os"
import "core:path/filepath"
import "core:strconv"
import "core:strings"

SYSMON_HIST_CAP :: 96

Bottleneck_Kind :: enum u8 {
	Healthy          = 0,
	Main_Thread      = 1,
	GPU_Bound        = 2,
	VRAM_Pressure    = 3,
	Workers_Busy     = 4,
	RAM_Pressure     = 5,
}

Overwatch_UI_Config :: struct {
	show_frame:    bool,
	show_cpu:      bool,
	show_threads:  bool,
	show_gpu:      bool,
	show_memory:   bool,
	show_events:   bool,
	always_on_top: bool,
	ui_zoom:       f32,
}

overwatch_ui_config_default :: proc() -> Overwatch_UI_Config {
	return Overwatch_UI_Config{
		show_frame    = true,
		show_cpu      = true,
		show_threads  = true,
		show_gpu      = true,
		show_memory   = true,
		show_events   = true,
		always_on_top = true,
		ui_zoom       = 1.0,
	}
}

overwatch_ui_config_path :: proc(repo_root: string, allocator := context.temp_allocator) -> string {
	base := repo_root != "" ? repo_root : "."
	p, _ := filepath.join({base, "UserSettings", "overwatch_ui.json"}, allocator)
	return p
}

overwatch_ui_config_load :: proc(repo_root: string) -> Overwatch_UI_Config {
	cfg := overwatch_ui_config_default()
	p := overwatch_ui_config_path(repo_root, context.temp_allocator)
	raw, err := os.read_entire_file(p, context.temp_allocator)
	if err != nil || len(raw) == 0 do return cfg
	parsed := cfg
	if json.unmarshal(raw, &parsed, allocator = context.temp_allocator) == nil {
		if parsed.ui_zoom < 0.75 || parsed.ui_zoom > 1.75 {
			parsed.ui_zoom = 1.0
		}
		return parsed
	}
	return cfg
}

overwatch_ui_config_save :: proc(repo_root: string, cfg: Overwatch_UI_Config) {
	p := overwatch_ui_config_path(repo_root, context.temp_allocator)
	dir := filepath.dir(p)
	if dir != "" && dir != "." {
		_ = os.make_directory_all(dir)
	}
	if data, err := json.marshal(cfg, {pretty = true}, context.temp_allocator); err == nil {
		_ = os.write_entire_file(p, data)
	}
}

Sysmon_Snapshot :: struct {
	valid:                    bool,
	sample_seq:               u64,

	// Static Hardware Spec (probed ONCE at startup)
	cpu_physical_cores:       u32,
	cpu_logical_cores:        u32,
	gpu_name:                 [96]u8,
	gpu_vram_total_mb:        f32,
	sys_ram_total_mb:         f32,

	// CPU Utilization (%)
	sys_cpu_pct:              f32, // 0..100% system-wide
	engine_cpu_pct:           f32, // 0..100% of total machine CPU
	engine_cpu_cores_used:    f32, // e.g. 2.40 logical cores active

	// Per-Thread OS CPU Utilization (0..100% of 1 core each)
	main_thread_pct:          f32,
	workers_avg_pct:          f32,
	workers_cores_used:       f32,
	other_threads_cores_used: f32, // audio / async checker / I/O threads
	active_worker_tids:       u32,
	worker_cpu_pct:           [64]f32,

	// CPU Memory (MB)
	engine_ram_working_mb:    f32,
	engine_ram_private_mb:    f32,
	sys_ram_used_mb:          f32,
	sys_ram_pct:              f32,

	// GPU Utilization (%) & VRAM (MB) via Windows WDDM PDH
	gpu_counters_ok:          bool,
	engine_gpu_pct:           f32,
	engine_gpu_3d_pct:        f32,
	engine_gpu_compute_pct:   f32,
	engine_gpu_copy_pct:      f32,
	sys_gpu_pct:              f32,
	engine_vram_ded_mb:       f32,
	engine_vram_shared_mb:    f32,
	sys_vram_ded_mb:          f32,

	// Rolling Sparkline Histories (2 Hz -> 48 seconds visible)
	hist_head:                int,
	hist_count:               int,
	hist_engine_cpu:          [SYSMON_HIST_CAP]f32,
	hist_sys_cpu:             [SYSMON_HIST_CAP]f32,
	hist_main_thread:         [SYSMON_HIST_CAP]f32,
	hist_engine_gpu:          [SYSMON_HIST_CAP]f32,
	hist_sys_gpu:             [SYSMON_HIST_CAP]f32,
}

sysmon_gpu_name_str :: proc(snap: ^Sysmon_Snapshot) -> string {
	if snap == nil do return ""
	n := 0
	for n < len(snap.gpu_name) && snap.gpu_name[n] != 0 do n += 1
	return string(snap.gpu_name[:n])
}

// Classifies the dominant real-time performance bottleneck from out-of-process telemetry.
sysmon_classify_bottleneck :: proc(snap: ^Sysmon_Snapshot) -> (kind: Bottleneck_Kind, label: string) {
	if snap == nil || !snap.valid do return .Healthy, "MEASURING..."
	if snap.gpu_vram_total_mb > 64.0 {
		vram_ratio := max(snap.engine_vram_ded_mb, snap.sys_vram_ded_mb) / snap.gpu_vram_total_mb
		if vram_ratio >= 0.88 {
			return .VRAM_Pressure, "VRAM PRESSURE"
		}
	}
	if snap.sys_ram_pct >= 92.0 {
		return .RAM_Pressure, "RAM PRESSURE"
	}
	if snap.gpu_counters_ok && snap.engine_gpu_pct >= 88.0 && snap.main_thread_pct < 78.0 {
		return .GPU_Bound, "GPU BOUND"
	}
	if snap.main_thread_pct >= 84.0 {
		return .Main_Thread, "MAIN-THREAD BOUND"
	}
	if snap.active_worker_tids > 0 && snap.workers_avg_pct >= 82.0 {
		return .Workers_Busy, "WORKERS SATURATED"
	}
	return .Healthy, "BALANCED"
}

// Helper for matching WDDM PDH GPU instance names like `pid_12345_luid_0x..._engtype_3D`
sysmon_parse_pdh_gpu_instance :: proc(inst: string, target_pid_prefix: string) -> (is_engine: bool, eng_kind: u8) {
	// eng_kind: 0 = other, 1 = 3D, 2 = Compute, 3 = Copy
	is_engine = target_pid_prefix != "" && strings.has_prefix(inst, target_pid_prefix)
	if idx := strings.index(inst, "engtype_"); idx >= 0 {
		et := inst[idx + len("engtype_"):]
		if strings.has_prefix(et, "3D") {
			eng_kind = 1
		} else if strings.has_prefix(et, "Compute") || strings.has_prefix(et, "Cuda") {
			eng_kind = 2
		} else if strings.has_prefix(et, "Copy") {
			eng_kind = 3
		}
	}
	return is_engine, eng_kind
}

// Parses the aggregate `cpu  user nice system idle iowait irq softirq steal ...` line from Linux `/proc/stat`.
parse_proc_stat_cpu_totals :: proc(text: string) -> (total: u64, idle: u64, ok: bool) {
	rest := text
	for line in strings.split_lines_iterator(&rest) {
		if !strings.has_prefix(line, "cpu ") do continue
		s := strings.trim_space(line[3:])
		col := 0
		for tok in strings.fields_iterator(&s) {
			v, pok := strconv.parse_u64(tok)
			if !pok do continue
			total += v
			// columns: 0=user, 1=nice, 2=system, 3=idle, 4=iowait, 5=irq, 6=softirq, 7=steal
			if col == 3 || col == 4 {
				idle += v
			}
			col += 1
		}
		return total, idle, col >= 4
	}
	return 0, 0, false
}

// Parses `utime + stime` jiffies and resident `rss` pages from Linux `/proc/<pid>/stat` or `/proc/<pid>/task/<tid>/stat`.
// Handles process/thread `comm` names containing spaces or nested parentheses by scanning past the last `')'`.
parse_proc_pid_stat_ticks :: proc(text: string) -> (ticks: u64, rss_pages: u64, ok: bool) {
	rparen := strings.last_index_byte(text, ')')
	if rparen < 0 || rparen + 1 >= len(text) do return 0, 0, false
	after := strings.trim_space(text[rparen + 1:])
	col := 0
	utime := u64(0)
	stime := u64(0)
	got_u := false
	got_s := false
	for tok in strings.fields_iterator(&after) {
		switch col {
		case 11:
			if v, pok := strconv.parse_u64(tok); pok {
				utime = v
				got_u = true
			}
		case 12:
			if v, pok := strconv.parse_u64(tok); pok {
				stime = v
				got_s = true
			}
		case 21:
			if v, pok := strconv.parse_u64(tok); pok {
				rss_pages = v
			}
			return utime + stime, rss_pages, got_u && got_s
		}
		col += 1
	}
	return utime + stime, rss_pages, got_u && got_s
}

// Parses `MemTotal:` and `MemAvailable:` (or fallback `MemFree:` + `Buffers:` + `Cached:`) from Linux `/proc/meminfo` in MiB.
parse_proc_meminfo_mb :: proc(text: string) -> (total_mb: f32, avail_mb: f32, ok: bool) {
	rest := text
	total_kb := u64(0)
	avail_kb := u64(0)
	has_total := false
	has_avail := false
	free_kb := u64(0)
	buf_kb := u64(0)
	cache_kb := u64(0)
	for line in strings.split_lines_iterator(&rest) {
		colon := strings.index_byte(line, ':')
		if colon <= 0 do continue
		key := strings.trim_space(line[:colon])
		val_str := strings.trim_space(line[colon + 1:])
		tok, _ := strings.fields_iterator(&val_str)
		kb, pok := strconv.parse_u64(tok)
		if !pok do continue
		switch key {
		case "MemTotal":
			total_kb = kb
			has_total = true
		case "MemAvailable":
			avail_kb = kb
			has_avail = true
		case "MemFree":
			free_kb = kb
		case "Buffers":
			buf_kb = kb
		case "Cached":
			cache_kb = kb
		}
	}
	if !has_total || total_kb == 0 do return 0, 0, false
	if !has_avail {
		avail_kb = min(total_kb, free_kb + buf_kb + cache_kb)
	}
	return f32(total_kb) / 1024.0, f32(avail_kb) / 1024.0, true
}

// Parses `VmRSS:` in MiB from Linux `/proc/<pid>/status`.
parse_proc_status_rss_mb :: proc(text: string) -> (rss_mb: f32, ok: bool) {
	rest := text
	for line in strings.split_lines_iterator(&rest) {
		if !strings.has_prefix(line, "VmRSS:") do continue
		val_str := strings.trim_space(line[len("VmRSS:"):])
		tok, _ := strings.fields_iterator(&val_str)
		if kb, pok := strconv.parse_u64(tok); pok {
			return f32(kb) / 1024.0, true
		}
	}
	return 0, false
}
