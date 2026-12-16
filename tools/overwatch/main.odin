package overwatch_app

// =============================================================================
// Haati Overwatch — Out-of-Process Flight Recorder & Crash/Spike Autopsy
// =============================================================================
// Runs as a completely separate OS process (`builds/Haati_Overwatch.exe`).
// Reads lock-free OS Shared Memory (`haati:engine/overwatch_ipc`) written by
// `Haati.exe` only while engine hooks are EXTENDED.
//
// Why out-of-process?
// - Zero GPU contention (uses lightweight Win32 GDI or `--headless`, 0% GPU).
// - Survives instant engine segfaults (`EXCEPTION_ACCESS_VIOLATION`), stack
//   overflows, aborts, AND detects infinite-loop freezes (`> 2.5s` heartbeat stall)!
// - Writes both a high-rate CSV (`perf_record_<ts>.csv`) and an AI- & human-readable
//   Flight Autopsy Report (`overwatch_latest.md` + `overwatch_<ts>.md`) combining:
//     1. "What You Did" (every window, button, selection, undo/redo, hot-swap)
//     2. Exact Frame Spikes & Per-Phase Millisecond Breakdown
//     3. In-Flight Stuck Phase + Embedded `crash_<pid>.log` if the engine died!

import "base:intrinsics"
import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:slice"
import "core:strconv"
import "core:strings"
import "core:time"
import ow "haati:engine/overwatch_ipc"

Engine_Health :: enum u8 {
	Connecting = 0,
	Recording  = 1,
	Frozen     = 2,
	Crashed    = 3,
	Stopped    = 4,
}

SPARKLINE_CAP :: 220
RECENT_EVENTS_CAP :: 512
TOP_SPIKES_CAP :: 24

Recorder_Session :: struct {
	shm_name:          string,
	repo_root:         string,
	out_dir_abs:       string,
	csv_path:          string,
	md_latest_path:    string,
	md_session_path:   string,
	csv_file:          ^os.File,

	mapping:           ow.SHM_Mapping,
	engine_pid:        u32,
	engine_exit_code:  u32,
	health:            Engine_Health,
	guardian_mode:     bool,

	frame_read_seq:    u64,
	event_read_seq:    u64,

	// Rolling sparkline & statistics
	sparkline_ms:      [SPARKLINE_CAP]f32,
	sparkline_flags:   [SPARKLINE_CAP]u8,
	sparkline_samples: [SPARKLINE_CAP]ow.Overwatch_Frame_Sample,
	sparkline_head:    int,
	sparkline_count:   int,

	latest_frame:      ow.Overwatch_Frame_Sample,
	total_frames:      u64,
	total_spikes:      u32,
	severe_spikes:     u32,
	max_dt_ms:         f32,
	sum_dt_ms:         f64,
	min_mem_mb:        f32,
	max_mem_mb:        f32,

	// Histogram / rolling sample reservoir for p50 / p95 / p99
	dt_samples:        [dynamic]f32,
	dt_samples_head:   int,
	top_spikes:        [dynamic]ow.Overwatch_Frame_Sample,
	spike_samples:     [dynamic]ow.Overwatch_Frame_Sample,
	events_log:        [dynamic]ow.Overwatch_Event,

	// Last observed engine header snapshot (survives even after SHM closes)
	last_phase:        ow.Overwatch_Phase,
	last_context:      string,
	last_scene:        string,
	last_selected:     string,
	last_pawn_state:   string,
	alert_thresh_ms:   f32,
	hang_duration_ms:  f64,
	crash_log_excerpt: string,

	// Multi-core job system snapshot
	worker_count:          u32,
	frame_jobs:            u32,
	total_jobs:            u64,
	total_steals:          u64,
	main_assist_jobs:      u64,
	worker_jobs:           [64]u64,
	main_thread_id:        u32,
	worker_tids:           [64]u32,

	// Overwatch V2: Out-of-process hardware telemetry, UI toggles & peaks
	ui_cfg:                Overwatch_UI_Config,
	paused_display:        bool,
	sysmon:                Sysmon_Snapshot,
	peak_engine_cpu_pct:   f32,
	peak_main_thread_pct:  f32,
	peak_engine_gpu_pct:   f32,
	peak_vram_ded_mb:      f32,

	last_md_flush:         time.Tick,
	finalized:             bool,
}

g_session: Recorder_Session

@(private = "file")
_flag_val :: proc(args: []string, key: string) -> string {
	pref := fmt.tprintf("%s=", key)
	for a in args {
		if strings.has_prefix(a, pref) {
			return a[len(pref):]
		}
	}
	return ""
}

@(private = "file")
_has_flag :: proc(args: []string, key: string) -> bool {
	for a in args do if a == key do return true
	return false
}

// Deterministic sleep victim entry point for automated remote-stack-walker unit tests.
@(optimization_mode = "none")
wolf_guard_test_hang_victim_loop :: proc(ms: int, vault_name: string) {
	if vault_name != "" {
		if vm, ok := ow.vault_shm_open(vault_name); ok && vm.header != nil {
			intrinsics.atomic_store_explicit(&vm.header.main_thread_id, ow.current_thread_id(), .Release)
			ow.vault_shm_close(&vm)
		}
	}
	steps := max(ms / 20, 1)
	for _ in 0 ..< steps {
		time.sleep(20 * time.Millisecond)
	}
}

Guardian_Config :: struct {
	editor_pid:      int,
	vault_name:      string,
	repo_root:       string,
	restart_exe:     string,
	restart_args:    []string,
	hang_timeout_ms: int,
	headless:        bool,
	auto_kill_hang:  bool,
}

resolve_logs_base_dir :: proc(repo_root: string, allocator := context.temp_allocator) -> string {
	mh_sub, _ := filepath.join({repo_root, "haati"}, context.temp_allocator)
	base_dir := os.exists(mh_sub) ? mh_sub : repo_root
	return strings.clone(base_dir, allocator)
}

resolve_overwatch_out_dir :: proc(repo_root: string, rel_out := "logs/overwatch", allocator := context.temp_allocator) -> string {
	base_dir := resolve_logs_base_dir(repo_root, context.temp_allocator)
	out_abs, _ := filepath.join({base_dir, rel_out != "" ? rel_out : "logs/overwatch"}, context.temp_allocator)
	os.make_directory_all(out_abs)
	return strings.clone(out_abs, allocator)
}

session_reset_for_reuse :: proc(s: ^Recorder_Session) {
	sysmon_stop()
	if s.csv_file != nil {
		os.close(s.csv_file)
		s.csv_file = nil
	}
	ow.shm_close(&s.mapping)

	delete(s.shm_name)
	delete(s.repo_root)
	delete(s.out_dir_abs)
	delete(s.csv_path)
	delete(s.md_latest_path)
	delete(s.md_session_path)
	delete(s.last_context)
	delete(s.last_scene)
	delete(s.last_selected)
	delete(s.last_pawn_state)
	delete(s.crash_log_excerpt)

	delete(s.dt_samples)
	delete(s.top_spikes)
	delete(s.spike_samples)
	delete(s.events_log)

	keep_guardian := s.guardian_mode
	s^ = Recorder_Session{
		guardian_mode   = keep_guardian,
		health          = .Connecting,
		alert_thresh_ms = 16.6667,
		ui_cfg          = overwatch_ui_config_default(),
		last_md_flush   = time.tick_now(),
	}
}

session_begin_live :: proc(s: ^Recorder_Session, shm_name: string, engine_pid: u32, repo_root: string) -> bool {
	session_reset_for_reuse(s)
	s.shm_name   = strings.clone(shm_name)
	s.repo_root  = strings.clone(repo_root)
	s.engine_pid = engine_pid
	s.ui_cfg     = overwatch_ui_config_load(repo_root)

	deadline := time.now()._nsec + i64(1500 * time.Millisecond)
	for time.now()._nsec < deadline {
		if m, ok := ow.shm_open(s.shm_name); ok && m.block != nil {
			if m.block.header.magic == ow.OW_MAGIC {
				s.mapping = m
				break
			}
			ow.shm_close(&m)
		}
		time.sleep(15 * time.Millisecond)
	}
	if s.mapping.block == nil {
		return false
	}

	blk := s.mapping.block
	if s.engine_pid == 0 {
		s.engine_pid = blk.header.engine_pid
	}
	intrinsics.atomic_store_explicit(&blk.header.recorder_pid, u32(os.get_pid()), .Release)
	s.health = .Recording
	sysmon_start(s.engine_pid)
	_init_output_files(s)
	return true
}

main :: proc() {
	args := os.args[1:]

	// Test-only probe path for automated Guardian resurrection verification:
	// only applies to the resurrected target process (never `--guardian` or `--sleep-victim-ms` itself),
	// recording received CLI args and marking `consumed = 1` on the Wolf Guard Vault.
	if !_has_flag(args, "--guardian") && _flag_val(args, "--sleep-victim-ms") == "" {
		if probe, has_probe := os.lookup_env("HAATI_WD_TEST_CONSUME_ONLY", context.temp_allocator); has_probe && probe == "1" {
			if args_out, has_out := os.lookup_env("HAATI_WD_TEST_ARGS_OUT", context.temp_allocator); has_out && args_out != "" {
				joined := strings.join(os.args, "\n", context.temp_allocator)
				_ = os.write_entire_file(args_out, transmute([]u8)joined)
			}
			if vault_env, has_v := os.lookup_env("HAATI_WOLF_GUARD_VAULT", context.temp_allocator); has_v && vault_env != "" {
				if m, mok := ow.vault_shm_open(vault_env); mok && m.header != nil {
					intrinsics.atomic_store(&m.header.consumed, 1)
					ow.vault_shm_close(&m)
				}
			}
			return
		}
	}

	// Mode 0: Automated Hang Victim Mode for unit test verification (`--sleep-victim-ms=N`)
	if victim_ms_s := _flag_val(args, "--sleep-victim-ms"); victim_ms_s != "" {
		ms := 4000
		if parsed, ok := strconv.parse_int(victim_ms_s); ok && parsed > 0 {
			ms = parsed
		}
		wolf_guard_test_hang_victim_loop(ms, _flag_val(args, "--vault"))
		return
	}

	// Mode 1: Unified Out-of-Process Wolf Guard Guardian + On-Demand Overwatch Daemon (`--guardian`)
	if _has_flag(args, "--guardian") {
		code := 0
		{
			vault_name  := strings.clone(_flag_val(args, "--vault"), context.allocator)
			pid_s       := _flag_val(args, "--pid")
			repo_root   := strings.clone(_flag_val(args, "--repo"), context.allocator)
			restart_exe := strings.clone(_flag_val(args, "--restart-exe"), context.allocator)
			hang_ms_s   := _flag_val(args, "--hang-timeout-ms")
			headless    := _has_flag(args, "--headless")
			auto_kill   := _has_flag(args, "--auto-kill-hang")
			defer {
				delete(vault_name)
				delete(repo_root)
				delete(restart_exe)
			}

			if repo_root == "" {
				delete(repo_root)
				if cwd, err := os.get_working_directory(context.temp_allocator); err == nil {
					repo_root = strings.clone(cwd, context.allocator)
				} else {
					repo_root = strings.clone(".", context.allocator)
				}
			}

			parsed_pid := 0
			if pid_s != "" {
				if p, ok := strconv.parse_int(pid_s); ok do parsed_pid = p
			}
			hang_ms := 5000
			if hang_ms_s != "" {
				if hm, ok := strconv.parse_int(hang_ms_s); ok && hm >= 100 {
					hang_ms = hm
				}
			}

			// Heap-allocated so guardian loop `free_all(context.temp_allocator)` never invalidates `cfg.restart_args`.
			restart_args := make([dynamic]string, 0, 4, context.allocator)
			defer {
				for s in restart_args do delete(s)
				delete(restart_args)
			}
			for a in args {
				if a == "--project-hub" || strings.has_prefix(a, "--project=") {
					append(&restart_args, strings.clone(a, context.allocator))
				}
			}

			code = run_unified_guardian(Guardian_Config{
				editor_pid      = parsed_pid,
				vault_name      = vault_name,
				repo_root       = repo_root,
				restart_exe     = restart_exe,
				restart_args    = restart_args[:],
				hang_timeout_ms = hang_ms,
				headless        = headless,
				auto_kill_hang  = auto_kill,
			})
		}
		os.exit(code)
	}

	// Mode 2: Standalone Overwatch Flight Recorder (`--shm=...`)
	shm_name  := _flag_val(args, "--shm")
	pid_s     := _flag_val(args, "--pid")
	repo_root := _flag_val(args, "--repo")
	max_ms_s  := _flag_val(args, "--max-ms")
	headless  := _has_flag(args, "--headless")

	if repo_root == "" {
		if cwd, err := os.get_working_directory(context.temp_allocator); err == nil {
			repo_root = strings.clone(cwd)
		} else {
			repo_root = "."
		}
	}

	parsed_pid := 0
	if pid_s != "" {
		if p, ok := strconv.parse_int(pid_s); ok do parsed_pid = p
	}
	if shm_name == "" && parsed_pid > 0 {
		shm_name = fmt.tprintf("%s%d", ow.OW_DEFAULT_SHM_PREFIX, parsed_pid)
	}

	g_session.shm_name        = strings.clone(shm_name)
	g_session.repo_root       = strings.clone(repo_root)
	g_session.engine_pid      = u32(parsed_pid)
	g_session.health          = .Connecting
	g_session.alert_thresh_ms = 16.6667
	g_session.ui_cfg          = overwatch_ui_config_load(repo_root)
	g_session.last_md_flush   = time.tick_now()

	// Try connecting to Shared Memory (retry up to 2.5s in case launched concurrently)
	deadline := time.now()._nsec + i64(2500 * time.Millisecond)
	for time.now()._nsec < deadline {
		if m, ok := ow.shm_open(g_session.shm_name); ok && m.block != nil {
			if m.block.header.magic == ow.OW_MAGIC {
				g_session.mapping = m
				break
			}
			ow.shm_close(&m)
		}
		time.sleep(15 * time.Millisecond)
	}

	if g_session.mapping.block != nil {
		blk := g_session.mapping.block
		if g_session.engine_pid == 0 {
			g_session.engine_pid = blk.header.engine_pid
		}
		intrinsics.atomic_store_explicit(&blk.header.recorder_pid, u32(os.get_pid()), .Release)
		g_session.health = .Recording
	}
	sysmon_start(g_session.engine_pid)

	_init_output_files(&g_session)

	max_ms := 0
	if max_ms_s != "" {
		if m, ok := strconv.parse_int(max_ms_s); ok do max_ms = m
	}

	if headless {
		start_t := time.tick_now()
		for {
			session_poll_and_drain(&g_session)
			if g_session.health == .Stopped || g_session.health == .Crashed {
				free_all(context.temp_allocator)
				break
			}
			if max_ms > 0 && time.duration_milliseconds(time.tick_since(start_t)) >= f64(max_ms) {
				session_request_stop(&g_session)
				session_poll_and_drain(&g_session)
				free_all(context.temp_allocator)
				break
			}
			free_all(context.temp_allocator)
			time.sleep(8 * time.Millisecond)
		}
		session_finalize(&g_session)
	} else {
		run_overwatch_gui(&g_session)
		session_finalize(&g_session)
	}
}

@(private = "file")
_init_output_files :: proc(s: ^Recorder_Session) {
	rel_out := "logs/overwatch"
	if s.mapping.block != nil {
		cfg_out := ow.read_fixed_str(s.mapping.block.header.output_dir[:])
		if cfg_out != "" do rel_out = cfg_out
	}

	out_abs := resolve_overwatch_out_dir(s.repo_root, rel_out, context.temp_allocator)
	s.out_dir_abs = strings.clone(out_abs)

	ts_ms := time.now()._nsec / 1_000_000
	s.csv_path        = strings.clone(fmt.tprintf("%s/perf_record_%d.csv", out_abs, ts_ms))
	s.md_latest_path  = strings.clone(fmt.tprintf("%s/overwatch_latest.md", out_abs))
	s.md_session_path = strings.clone(fmt.tprintf("%s/overwatch_%d.md", out_abs, ts_ms))

	if f, err := os.open(s.csv_path, os.File_Flags{.Write, .Create, .Trunc}); err == nil {
		s.csv_file = f
		_, _ = os.write_string(f, "frame,elapsed_ms,dt_ms,fps,sim_ms,ui_ms,render_ms,present_ms,mem_mb,transforms,raycasts,culprit_phase,spike_flag,cpu_pct,main_thr_pct,gpu_pct,vram_mb\n")
	}
}

session_request_stop :: proc(s: ^Recorder_Session) {
	if s.mapping.block != nil {
		intrinsics.atomic_store_explicit(&s.mapping.block.header.stop_requested, true, .Release)
	}
	if s.health == .Recording || s.health == .Connecting || s.health == .Frozen {
		s.health = .Stopped
	}
}

session_request_bookmark :: proc(s: ^Recorder_Session) {
	if s.mapping.block != nil {
		intrinsics.atomic_store_explicit(&s.mapping.block.header.marker_requested, true, .Release)
	}
}

session_poll_and_drain :: proc(s: ^Recorder_Session) {
	blk := s.mapping.block
	if blk == nil do return

	// 1. Snapshot live header context strings
	s.alert_thresh_ms = blk.header.alert_threshold_ms > 1.0 ? blk.header.alert_threshold_ms : 16.6667
	s.last_phase      = ow.Overwatch_Phase(intrinsics.atomic_load_explicit(&blk.header.inflight_phase, .Acquire))

	delete(s.last_context)
	s.last_context = strings.clone(ow.read_fixed_str(blk.header.inflight_context[:]))
	delete(s.last_scene)
	s.last_scene = strings.clone(ow.read_fixed_str(blk.header.active_scene[:]))
	delete(s.last_selected)
	s.last_selected = strings.clone(ow.read_fixed_str(blk.header.selected_object[:]))
	delete(s.last_pawn_state)
	s.last_pawn_state = strings.clone(ow.read_fixed_str(blk.header.pawn_state[:]))

	s.worker_count     = intrinsics.atomic_load_explicit(&blk.header.worker_count, .Relaxed)
	s.frame_jobs       = intrinsics.atomic_load_explicit(&blk.header.frame_jobs_dispatched, .Relaxed)
	s.total_jobs       = intrinsics.atomic_load_explicit(&blk.header.total_jobs_executed, .Relaxed)
	s.total_steals     = intrinsics.atomic_load_explicit(&blk.header.total_work_steals, .Relaxed)
	s.main_assist_jobs = intrinsics.atomic_load_explicit(&blk.header.main_assist_jobs, .Relaxed)
	s.main_thread_id   = intrinsics.atomic_load_explicit(&blk.header.main_thread_id, .Relaxed)
	for wi in 0 ..< len(s.worker_jobs) {
		s.worker_jobs[wi] = intrinsics.atomic_load_explicit(&blk.header.worker_jobs[wi], .Relaxed)
		s.worker_tids[wi] = intrinsics.atomic_load_explicit(&blk.header.worker_thread_ids[wi], .Relaxed)
	}

	// Sync out-of-process hardware sampler targets & active card toggles (0.00 ns engine cost!)
	sysmon_update_targets(
		s.engine_pid,
		s.main_thread_id,
		s.worker_count,
		s.worker_tids,
		s.ui_cfg.show_cpu,
		s.ui_cfg.show_threads,
		s.ui_cfg.show_gpu,
		s.ui_cfg.show_memory,
	)
	s.sysmon = sysmon_read_snapshot()
	if s.sysmon.valid {
		if s.sysmon.engine_cpu_pct > s.peak_engine_cpu_pct do s.peak_engine_cpu_pct = s.sysmon.engine_cpu_pct
		if s.sysmon.main_thread_pct > s.peak_main_thread_pct do s.peak_main_thread_pct = s.sysmon.main_thread_pct
		if s.sysmon.engine_gpu_pct > s.peak_engine_gpu_pct do s.peak_engine_gpu_pct = s.sysmon.engine_gpu_pct
		if s.sysmon.engine_vram_ded_mb > s.peak_vram_ded_mb do s.peak_vram_ded_mb = s.sysmon.engine_vram_ded_mb
	}

	// 2. Drain lock-free Frame Ring Buffer
	f_write := intrinsics.atomic_load_explicit(&blk.header.frame_write_seq, .Acquire)
	if f_write > s.frame_read_seq + ow.OW_FRAME_RING_CAP {
		s.frame_read_seq = f_write - ow.OW_FRAME_RING_CAP
	}
	for s.frame_read_seq < f_write {
		next_seq := s.frame_read_seq + 1
		slot := &blk.frames[next_seq & ow.OW_FRAME_RING_MASK]
		slot_seq := intrinsics.atomic_load_explicit(&slot.seq, .Acquire)
		if slot_seq < next_seq {
			// Writer has not finished publishing this slot yet — retry on next poll without dropping it.
			break
		}
		if slot_seq == next_seq {
			sample := slot^
			// Acquire fence prevents ARM64/weakly-ordered CPUs from hoisting the second seq check above `slot^`.
			intrinsics.atomic_thread_fence(.Acquire)
			verify_seq := intrinsics.atomic_load_explicit(&slot.seq, .Acquire)
			if verify_seq == next_seq {
				_ingest_frame(s, sample)
			} else if verify_seq < next_seq {
				break
			}
		}
		s.frame_read_seq = next_seq
	}

	// 3. Drain lock-free User Action & Spike Event Ring Buffer
	e_write := intrinsics.atomic_load_explicit(&blk.header.event_write_seq, .Acquire)
	if e_write > s.event_read_seq + ow.OW_EVENT_RING_CAP {
		s.event_read_seq = e_write - ow.OW_EVENT_RING_CAP
	}
	for s.event_read_seq < e_write {
		next_seq := s.event_read_seq + 1
		slot := &blk.events[next_seq & ow.OW_EVENT_RING_MASK]
		slot_seq := intrinsics.atomic_load_explicit(&slot.seq, .Acquire)
		if slot_seq < next_seq {
			break
		}
		if slot_seq == next_seq {
			ev := slot^
			intrinsics.atomic_thread_fence(.Acquire)
			verify_seq := intrinsics.atomic_load_explicit(&slot.seq, .Acquire)
			if verify_seq == next_seq {
				if len(s.events_log) >= RECENT_EVENTS_CAP {
					ordered_remove(&s.events_log, 0)
				}
				append(&s.events_log, ev)
			} else if verify_seq < next_seq {
				break
			}
		}
		s.event_read_seq = next_seq
	}

	// 4. Check Graceful Retraction vs Engine Crash vs Infinite-Loop Freeze!
	hooks_ext := bool(intrinsics.atomic_load_explicit(&blk.header.hooks_extended, .Acquire))
	stop_req  := bool(intrinsics.atomic_load_explicit(&blk.header.stop_requested, .Acquire))

	if !hooks_ext || stop_req {
		if s.health != .Crashed && s.health != .Stopped {
			s.health = .Stopped
			_write_markdown_report(s)
		}
		return
	}

	if s.engine_pid != 0 && s.health != .Crashed && s.health != .Stopped {
		alive, exit_code := ow.is_pid_alive(s.engine_pid)
		if !alive {
			s.engine_exit_code = exit_code
			// On POSIX `is_pid_alive` cannot observe a non-child process's exit code
			// (always returns 0), so dying with `hooks_extended && !stop_requested`
			// is an unexpected crash. On Windows `GetExitCodeProcess` provides the real code.
			when ODIN_OS == .Windows {
				s.health = (exit_code == 0) ? .Stopped : .Crashed
			} else {
				s.health = .Crashed
			}
			if s.health == .Crashed {
				// Give `crash_journal` a brief moment to finish flushing `logs/crash_<pid>.log`
				time.sleep(80 * time.Millisecond)
				_try_attach_crash_log(s)
				crash_md := fmt.tprintf("%s/overwatch_%d_CRASH.md", s.out_dir_abs, time.now()._nsec / 1_000_000)
				delete(s.md_session_path)
				s.md_session_path = strings.clone(crash_md)
			}
			_write_markdown_report(s)
			return
		}

		// Alive — check heartbeat for infinite loop / deadlock hang (skip while debugger attached!)
		if ow.is_process_being_debugged(s.engine_pid) {
			if s.health == .Frozen {
				s.health = .Recording
				s.hang_duration_ms = 0
			}
		} else {
			hb_ns := intrinsics.atomic_load_explicit(&blk.header.engine_heartbeat_ns, .Acquire)
			if hb_ns > 0 {
				stall_ms := f64(time.tick_now()._nsec - hb_ns) / 1_000_000.0
				if stall_ms >= 2500.0 {
					was_frozen := s.health == .Frozen
					s.health = .Frozen
					s.hang_duration_ms = stall_ms
					if !was_frozen {
						_write_markdown_report(s)
					}
				} else if s.health == .Frozen {
					s.health = .Recording
					s.hang_duration_ms = 0
				}
			}
		}
	}

	// Periodic live flush every 750ms so `overwatch_latest.md` is always fresh on disk!
	if time.duration_milliseconds(time.tick_since(s.last_md_flush)) >= 750.0 {
		s.last_md_flush = time.tick_now()
		_write_markdown_report(s)
	}
}

@(private = "file")
_ingest_frame :: proc(s: ^Recorder_Session, sample: ow.Overwatch_Frame_Sample) {
	s.latest_frame = sample
	s.total_frames += 1
	s.sum_dt_ms += f64(sample.dt_ms)
	if sample.dt_ms > s.max_dt_ms do s.max_dt_ms = sample.dt_ms

	if sample.working_set_mb > 0 {
		if s.min_mem_mb == 0 || sample.working_set_mb < s.min_mem_mb do s.min_mem_mb = sample.working_set_mb
		if sample.working_set_mb > s.max_mem_mb do s.max_mem_mb = sample.working_set_mb
	}

	if (sample.flags & ow.OW_FLAG_SPIKE_WARN) != 0 && sample.frame_number > 5 {
		s.total_spikes += 1
		if (sample.flags & ow.OW_FLAG_SPIKE_SEVERE) != 0 {
			s.severe_spikes += 1
		}
		_record_top_spike(s, sample)
		if len(s.spike_samples) >= RECENT_EVENTS_CAP {
			ordered_remove(&s.spike_samples, 0)
		}
		append(&s.spike_samples, sample)
	}

	// Sparkline circular buffer
	s.sparkline_ms[s.sparkline_head]      = sample.dt_ms
	s.sparkline_flags[s.sparkline_head]   = sample.flags
	s.sparkline_samples[s.sparkline_head] = sample
	s.sparkline_head = (s.sparkline_head + 1) % SPARKLINE_CAP
	if s.sparkline_count < SPARKLINE_CAP do s.sparkline_count += 1

	DT_SAMPLES_CAP :: 36_000
	if len(s.dt_samples) < DT_SAMPLES_CAP {
		append(&s.dt_samples, sample.dt_ms)
	} else {
		s.dt_samples[s.dt_samples_head] = sample.dt_ms
		s.dt_samples_head = (s.dt_samples_head + 1) % DT_SAMPLES_CAP
	}

	if s.csv_file != nil {
		line := fmt.tprintf(
			"%d,%.2f,%.3f,%.1f,%.3f,%.3f,%.3f,%.3f,%.1f,%d,%d,%s,%d,%.1f,%.1f,%.1f,%.1f\n",
			sample.frame_number,
			sample.elapsed_ms,
			sample.dt_ms,
			sample.fps,
			sample.sim_ms,
			sample.ui_ms,
			sample.render_ms,
			sample.present_ms,
			sample.working_set_mb,
			sample.transform_count,
			sample.raycast_count,
			ow.phase_name(sample.culprit_phase),
			sample.flags,
			s.sysmon.engine_cpu_pct,
			s.sysmon.main_thread_pct,
			s.sysmon.engine_gpu_pct,
			s.sysmon.engine_vram_ded_mb,
		)
		_, _ = os.write_string(s.csv_file, line)
	}
}

@(private = "file")
_record_top_spike :: proc(s: ^Recorder_Session, sample: ow.Overwatch_Frame_Sample) {
	if len(s.top_spikes) < TOP_SPIKES_CAP {
		append(&s.top_spikes, sample)
	} else {
		min_i := 0
		for i in 1 ..< len(s.top_spikes) {
			if s.top_spikes[i].dt_ms < s.top_spikes[min_i].dt_ms do min_i = i
		}
		if sample.dt_ms > s.top_spikes[min_i].dt_ms {
			s.top_spikes[min_i] = sample
		}
	}
}

@(private = "file")
_try_attach_crash_log :: proc(s: ^Recorder_Session) {
	candidates := [2]string{
		fmt.tprintf("%s/haati/logs/crash_%d.log", s.repo_root, s.engine_pid),
		fmt.tprintf("%s/logs/crash_%d.log", s.repo_root, s.engine_pid),
	}
	for p in candidates {
		if raw, err := os.read_entire_file(p, context.temp_allocator); err == nil && len(raw) > 0 {
			delete(s.crash_log_excerpt)
			s.crash_log_excerpt = strings.clone(string(raw))
			return
		}
	}
}

@(private = "file")
_write_markdown_report :: proc(s: ^Recorder_Session) {
	b := strings.builder_make(0, 8192, context.temp_allocator)

	status_str := "RECORDING LIVE"
	switch s.health {
	case .Connecting: status_str = "CONNECTING"
	case .Recording:  status_str = "RECORDING LIVE"
	case .Frozen:     status_str = fmt.tprintf("WARNING — ENGINE HANG / FREEZE DETECTED (%.0f ms without heartbeat)", s.hang_duration_ms)
	case .Crashed:    status_str = fmt.tprintf("CRITICAL — ENGINE CRASHED (Exit Code: 0x%X / %d)", s.engine_exit_code, s.engine_exit_code)
	case .Stopped:    status_str = "COMPLETED CLEANLY (Hooks Retracted)"
	}

	fmt.sbprintfln(&b, "# Haati Overwatch Flight Recording & Performance Autopsy")
	fmt.sbprintln(&b)
	fmt.sbprintfln(&b, "- **Session Status:** %s", status_str)
	fmt.sbprintfln(&b, "- **Engine PID:** `%d` | **Recorder PID:** `%d`", s.engine_pid, os.get_pid())
	fmt.sbprintfln(&b, "- **Last In-Flight Engine Phase:** `%s` (`%s`)", ow.phase_name(s.last_phase), s.last_context)
	fmt.sbprintfln(&b, "- **Active Scene:** `%s` | **Selected Object:** `%s` | **Pawn/GAS State:** `%s`",
		s.last_scene != "" ? ow.redact_report_path(s.last_scene, s.repo_root, "", context.temp_allocator) : "(none)",
		s.last_selected != "" ? s.last_selected : "(none)",
		s.last_pawn_state != "" ? s.last_pawn_state : "Idle",
	)
	fmt.sbprintfln(&b, "- **CSV Raw Stream:** `%s`", ow.redact_report_path(s.csv_path, s.repo_root, "", context.temp_allocator))
	fmt.sbprintln(&b)

	// Percentile calculation
	avg_ms := s.total_frames > 0 ? (s.sum_dt_ms / f64(s.total_frames)) : 0.0
	p50, p95, p99: f32 = 0, 0, 0
	if len(s.dt_samples) > 0 {
		sorted := slice.clone(s.dt_samples[:], context.temp_allocator)
		slice.sort(sorted)
		p50 = sorted[(len(sorted) - 1) * 50 / 100]
		p95 = sorted[(len(sorted) - 1) * 95 / 100]
		p99 = sorted[(len(sorted) - 1) * 99 / 100]
	}

	fmt.sbprintln(&b, "## 1. Frame Time & Memory Summary")
	fmt.sbprintln(&b)
	fmt.sbprintln(&b, "| Metric | Value |")
	fmt.sbprintln(&b, "| :--- | :--- |")
	fmt.sbprintfln(&b, "| Total Frames Recorded | `%d` |", s.total_frames)
	fmt.sbprintfln(&b, "| Average Frame Time | `%.2f ms` (`%.1f FPS`) |", avg_ms, avg_ms > 0.01 ? (1000.0 / avg_ms) : 0.0)
	fmt.sbprintfln(&b, "| Percentiles (`p50` / `p95` / `p99`) | `%.2f ms` / `%.2f ms` / `%.2f ms` |", p50, p95, p99)
	fmt.sbprintfln(&b, "| Worst Frame Spike (`max`) | `%.2f ms` |", s.max_dt_ms)
	fmt.sbprintfln(&b, "| Spikes (`>= %.1f ms` / `>= 33.3 ms`) | `%d` warn / `%d` severe |", s.alert_thresh_ms, s.total_spikes, s.severe_spikes)
	fmt.sbprintfln(&b, "| Process Working Set RAM | `%.1f MB` → `%.1f MB` |", s.min_mem_mb, s.max_mem_mb)
	fmt.sbprintln(&b)

	fmt.sbprintln(&b, "### Hardware, Threads & GPU Telemetry (Out-of-Process, 0 ns Engine Cost)")
	fmt.sbprintln(&b)
	fmt.sbprintln(&b, "| Metric | Value |")
	fmt.sbprintln(&b, "| :--- | :--- |")
	_, bn_lbl := sysmon_classify_bottleneck(&s.sysmon)
	fmt.sbprintfln(&b, "| Live Bottleneck Classification | `%s` |", bn_lbl)
	if s.sysmon.cpu_logical_cores > 0 {
		fmt.sbprintfln(&b, "| CPU Cores | `%d Physical / %d Logical` (`%d` Engine Workers) |", s.sysmon.cpu_physical_cores, s.sysmon.cpu_logical_cores, s.worker_count)
	}
	fmt.sbprintfln(&b, "| Engine CPU Usage | `%.1f%%` (Peak `%.1f%%`, `%.2f` cores; System `%.1f%%`) |", s.sysmon.engine_cpu_pct, s.peak_engine_cpu_pct, s.sysmon.engine_cpu_cores_used, s.sysmon.sys_cpu_pct)
	fmt.sbprintfln(&b, "| Main Thread CPU | `%.1f%%` of 1 core (Peak `%.1f%%`) |", s.sysmon.main_thread_pct, s.peak_main_thread_pct)
	fmt.sbprintfln(&b, "| Worker Threads CPU | `avg %.1f%%` (`%.2f` cores across `%d` workers; Other threads `%.2f` cores) |", s.sysmon.workers_avg_pct, s.sysmon.workers_cores_used, s.sysmon.active_worker_tids, s.sysmon.other_threads_cores_used)
	if gpu_nm := sysmon_gpu_name_str(&s.sysmon); gpu_nm != "" {
		fmt.sbprintfln(&b, "| Primary GPU | `%s` (`%.1f GB` Dedicated VRAM) |", gpu_nm, s.sysmon.gpu_vram_total_mb / 1024.0)
	}
	if s.sysmon.gpu_counters_ok {
		fmt.sbprintfln(&b, "| Engine GPU Usage | `%.1f%%` (Peak `%.1f%%` — 3D: `%.1f%%`, Compute: `%.1f%%`, Copy: `%.1f%%`; System `%.1f%%`) |",
			s.sysmon.engine_gpu_pct, s.peak_engine_gpu_pct, s.sysmon.engine_gpu_3d_pct, s.sysmon.engine_gpu_compute_pct, s.sysmon.engine_gpu_copy_pct, s.sysmon.sys_gpu_pct)
		fmt.sbprintfln(&b, "| Engine GPU VRAM | `%.0f MB` Dedicated (Peak `%.0f MB`) + `%.0f MB` Shared (System `%.1f / %.1f GB`) |",
			s.sysmon.engine_vram_ded_mb, s.peak_vram_ded_mb, s.sysmon.engine_vram_shared_mb, s.sysmon.sys_vram_ded_mb / 1024.0, s.sysmon.gpu_vram_total_mb / 1024.0)
	}
	if s.sysmon.sys_ram_total_mb > 0 {
		fmt.sbprintfln(&b, "| CPU RAM | Engine `%.0f MB` WS (`%.0f MB` Private) / System `%.1f / %.1f GB` (`%.0f%%`) |",
			s.sysmon.engine_ram_working_mb > 0 ? s.sysmon.engine_ram_working_mb : s.latest_frame.working_set_mb,
			s.sysmon.engine_ram_private_mb,
			s.sysmon.sys_ram_used_mb / 1024.0,
			s.sysmon.sys_ram_total_mb / 1024.0,
			s.sysmon.sys_ram_pct)
	}
	fmt.sbprintln(&b)

	fmt.sbprintln(&b, "### Multi-Core Job System Telemetry")
	fmt.sbprintln(&b)
	fmt.sbprintln(&b, "| Metric | Value |")
	fmt.sbprintln(&b, "|---|---|")
	fmt.sbprintfln(&b, "| Worker Threads | `%d` |", s.worker_count)
	fmt.sbprintfln(&b, "| Last Frame Jobs | `%d` |", s.frame_jobs)
	fmt.sbprintfln(&b, "| Total Jobs Executed | `%d` |", s.total_jobs)
	fmt.sbprintfln(&b, "| Total Work Steals | `%d` |", s.total_steals)
	fmt.sbprintfln(&b, "| Main-Thread Assist Jobs | `%d` |", s.main_assist_jobs)
	if s.worker_count > 0 {
		fmt.sbprint(&b, "| Per-Worker Jobs | `")
		wc := min(int(s.worker_count), len(s.worker_jobs))
		for wi in 0 ..< wc {
			if wi > 0 do fmt.sbprint(&b, ", ")
			fmt.sbprintf(&b, "W%d:%d", wi, s.worker_jobs[wi])
		}
		fmt.sbprintln(&b, "` |")
	}
	fmt.sbprintln(&b)

	// Top Spikes Table
	fmt.sbprintln(&b, "## 2. Worst Performance Spikes (Subsystem Breakdown)")
	fmt.sbprintln(&b)
	if len(s.top_spikes) == 0 {
		fmt.sbprintln(&b, "_No frame spikes above threshold recorded in this session._")
	} else {
		spikes_sorted := slice.clone(s.top_spikes[:], context.temp_allocator)
		slice.sort_by(spikes_sorted, proc(a, b: ow.Overwatch_Frame_Sample) -> bool { return a.dt_ms > b.dt_ms })
		fmt.sbprintln(&b, "| Frame | Time (s) | Total `dt` | Sim/Phys | Editor UI | 3D/2D Render | Present | RAM (MB) | Dominant Culprit |")
		fmt.sbprintln(&b, "| ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | :--- |")
		for sp in spikes_sorted {
			fmt.sbprintfln(&b, "| `#%d` | `%.2fs` | **`%.2f ms`** | `%.2f ms` | `%.2f ms` | `%.2f ms` | `%.2f ms` | `%.1f` | `%s` |",
				sp.frame_number,
				sp.elapsed_ms / 1000.0,
				sp.dt_ms,
				sp.sim_ms,
				sp.ui_ms,
				sp.render_ms,
				sp.present_ms,
				sp.working_set_mb,
				ow.phase_name(sp.culprit_phase),
			)
		}
	}
	fmt.sbprintln(&b)

	// Chronological "What You Did + Spikes" Timeline
	fmt.sbprintln(&b, "## 3. Chronological \"What You Did\" & Spike Timeline")
	fmt.sbprintln(&b)
	if len(s.events_log) == 0 {
		fmt.sbprintln(&b, "_No user actions or spike events recorded yet._")
	} else {
		fmt.sbprintln(&b, "| Time (s) | Frame | Kind | Category | Detail |")
		fmt.sbprintln(&b, "| ---: | ---: | :--- | :--- | :--- |")
		for &ev in s.events_log {
			cat := ow.read_fixed_str(ev.category[:])
			det := ow.redact_report_text(ow.read_fixed_str(ev.detail[:]), s.repo_root, "", context.temp_allocator)
			fmt.sbprintfln(&b, "| `%.2fs` | `#%d` | `%s` | %s | %s |",
				ev.elapsed_ms / 1000.0,
				ev.frame_number,
				ow.event_kind_name(ev.kind),
				cat,
				det,
			)
		}
	}
	fmt.sbprintln(&b)

	if s.crash_log_excerpt != "" {
		fmt.sbprintln(&b, "## 4. Attached Engine Crash Journal (`crash_<pid>.log`)")
		fmt.sbprintln(&b)
		fmt.sbprintln(&b, "```text")
		fmt.sbprintln(&b, ow.redact_report_text(s.crash_log_excerpt, s.repo_root, "", context.temp_allocator))
		fmt.sbprintln(&b, "```")
	}

	report_bytes := transmute([]u8)strings.to_string(b)
	_ = os.write_entire_file(s.md_latest_path, report_bytes)
	_ = os.write_entire_file(s.md_session_path, report_bytes)
}

session_finalize :: proc(s: ^Recorder_Session) {
	if s.finalized do return
	s.finalized = true
	session_poll_and_drain(s)
	if s.health == .Recording || s.health == .Connecting {
		s.health = .Stopped
	}
	_write_markdown_report(s)
	if s.csv_file != nil {
		os.close(s.csv_file)
		s.csv_file = nil
	}
	sysmon_stop()
	ow.shm_close(&s.mapping)
}
