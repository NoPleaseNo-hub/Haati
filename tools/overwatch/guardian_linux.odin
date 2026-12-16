#+build linux, darwin
package overwatch_app

// =============================================================================
// POSIX (SteamOS / Linux & macOS) Unified Wolf Guard Guardian Daemon
// =============================================================================
// Attaches to the 16 MB POSIX SHM Vault, attaches/detaches live Overwatch
// Flight Recorder streams + Cockpit UI via `live_ow_seq`, detects main-thread
// hangs, captures kernel stack snapshots on Linux, spills emergency recovery
// data + black-box autopsies, and resurrects on crash.

import "base:intrinsics"
import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strings"
import posix "core:sys/posix"
import "core:time"
import ow "haati:engine/overwatch_ipc"

@(private = "file")
_capture_posix_hang_diagnostics :: proc(
	editor_pid:    int,
	main_tid:      u32,
	logs_base_dir: string,
	phase:         ow.Overwatch_Phase,
	label:         string,
	stall_ms:      f64,
	allocator := context.allocator,
	engine_root:   string = "",
	project_root:  string = "",
) -> string {
	b := strings.builder_make(0, 2048, context.temp_allocator)
	fmt.sbprintfln(&b, "Wolf Guard Main-Thread Hang Snapshot — PID %d (TID %d)", editor_pid, main_tid)
	fmt.sbprintfln(&b, "Stalled: %.1f ms | In-Flight Phase: %s (%s)", stall_ms, ow.phase_name(phase), label != "" ? label : "-")

	when ODIN_OS == .Linux {
		wchan_path := main_tid > 0 \
			? fmt.tprintf("/proc/%d/task/%d/wchan", editor_pid, main_tid) \
			: fmt.tprintf("/proc/%d/wchan", editor_pid)
		if raw_w, werr := os.read_entire_file(wchan_path, context.temp_allocator); werr == nil && len(raw_w) > 0 {
			fmt.sbprintfln(&b, "Kernel wchan: %s", strings.trim_space(string(raw_w)))
		}
		stack_path := main_tid > 0 \
			? fmt.tprintf("/proc/%d/task/%d/stack", editor_pid, main_tid) \
			: fmt.tprintf("/proc/%d/stack", editor_pid)
		if raw_s, serr := os.read_entire_file(stack_path, context.temp_allocator); serr == nil && len(raw_s) > 0 {
			fmt.sbprintln(&b, "Kernel thread stack:")
			fmt.sbprintln(&b, strings.trim_right_space(string(raw_s)))
		}
	}

	txt := ow.redact_report_text(strings.to_string(b), engine_root, project_root, context.temp_allocator)
	logs_dir, _ := filepath.join({logs_base_dir, "logs"}, context.temp_allocator)
	_ = os.make_directory_all(logs_dir)
	p_pid, _  := filepath.join({logs_dir, fmt.tprintf("hang_%d.log", editor_pid)}, context.temp_allocator)
	p_last, _ := filepath.join({logs_dir, "hang_last.log"}, context.temp_allocator)
	_ = os.write_entire_file(p_pid, transmute([]u8)txt)
	_ = os.write_entire_file(p_last, transmute([]u8)txt)
	return strings.clone(txt, allocator)
}

run_unified_guardian :: proc(cfg: Guardian_Config) -> int {
	if cfg.editor_pid <= 0 || cfg.vault_name == "" do return 0

	m, mok := ow.vault_shm_open(cfg.vault_name)
	if !mok || m.header == nil {
		return 0
	}
	defer ow.vault_shm_close(&m)

	hdr := m.header
	if hdr.magic != ow.WD_VAULT_MAGIC do return 0
	intrinsics.atomic_store_explicit(&hdr.guardian_attached, 1, .Release)
	intrinsics.atomic_store_explicit(&hdr.guardian_pid, u32(os.get_pid()), .Release)

	logs_base_dir := resolve_logs_base_dir(cfg.repo_root, context.allocator)
	defer delete(logs_base_dir)

	g_session.guardian_mode = true
	live_session_open := false
	last_ow_seq := u32(0)
	hang_captured := false
	hang_killed := false
	hang_stall_ms := f64(0)
	hang_note := ""
	defer delete(hang_note)

	sleep_ms := clamp(cfg.hang_timeout_ms / 4, 25, 250)

	for {
		alive, _ := ow.is_pid_alive(u32(cfg.editor_pid))
		if !alive do break

		ow_seq := intrinsics.atomic_load_explicit(&hdr.live_ow_seq, .Acquire)
		if ow_seq != last_ow_seq {
			last_ow_seq = ow_seq
			want_active := intrinsics.atomic_load_explicit(&hdr.live_ow_active, .Acquire) != 0
			want_gui    := intrinsics.atomic_load_explicit(&hdr.live_ow_show_gui, .Acquire) != 0
			shm_name    := ow.read_fixed_str(hdr.live_ow_shm_name[:])
			if want_active {
				if shm_name != "" && session_begin_live(&g_session, shm_name, u32(cfg.editor_pid), cfg.repo_root) {
					live_session_open = true
					if !cfg.headless && want_gui {
						_ = overwatch_gui_open_window(&g_session)
					}
				}
			} else {
				if live_session_open {
					session_request_stop(&g_session)
					session_finalize(&g_session)
					live_session_open = false
				}
				overwatch_gui_close_window()
			}
		}

		if live_session_open {
			session_poll_and_drain(&g_session)
			if overwatch_gui_is_open() {
				overwatch_gui_pump_frame(&g_session)
			}
			if g_session.health == .Stopped || g_session.health == .Crashed {
				session_finalize(&g_session)
				live_session_open = false
				overwatch_gui_close_window()
			}
		}

		hb_ns     := intrinsics.atomic_load_explicit(&hdr.heartbeat_ns, .Acquire)
		blk_depth := intrinsics.atomic_load_explicit(&hdr.legit_blocking_depth, .Acquire)
		clean     := intrinsics.atomic_load_explicit(&hdr.clean_exit, .Acquire) != 0
		if clean {
			break
		}
		is_dbg    := ow.is_process_being_debugged(u32(cfg.editor_pid))
		now_ns    := time.tick_now()._nsec
		stall_ms  := hb_ns > 0 ? f64(now_ns - hb_ns) / 1_000_000.0 : 0.0
		stalled   := hb_ns > 0 && blk_depth <= 0 && !clean && !is_dbg && stall_ms >= f64(cfg.hang_timeout_ms)

		if !stalled {
			hang_captured = false
		} else {
			stuck_phase := ow.Overwatch_Phase(intrinsics.atomic_load_explicit(&hdr.inflight_phase, .Acquire))
			stuck_label := ow.read_fixed_str(hdr.inflight_label[:])
			if !hang_captured {
				main_tid := intrinsics.atomic_load_explicit(&hdr.main_thread_id, .Acquire)
				crashed_proj := guardian_extract_project_root(cfg)
				delete(hang_note)
				hang_note = _capture_posix_hang_diagnostics(
					cfg.editor_pid,
					main_tid,
					logs_base_dir,
					stuck_phase,
					stuck_label,
					stall_ms,
					context.allocator,
					cfg.repo_root,
					crashed_proj,
				)
				hang_captured = true
			}
			if cfg.auto_kill_hang {
				hang_killed   = true
				hang_stall_ms = stall_ms
				intrinsics.atomic_store_explicit(&hdr.hang_kill_requested, 1, .Release)
				_ = posix.kill(posix.pid_t(cfg.editor_pid), .SIGKILL)
				break
			}
		}

		free_all(context.temp_allocator)
		step_ms := (live_session_open || overwatch_gui_is_open()) ? 16 : sleep_ms
		time.sleep(time.Duration(step_ms) * time.Millisecond)
	}

	overwatch_gui_close_window()
	if live_session_open {
		session_poll_and_drain(&g_session)
		session_finalize(&g_session)
		live_session_open = false
	}
	session_reset_for_reuse(&g_session)

	was_hang_kill := hang_killed || intrinsics.atomic_load_explicit(&hdr.hang_kill_requested, .Acquire) != 0
	clean_exit    := intrinsics.atomic_load_explicit(&hdr.clean_exit, .Acquire) != 0
	if clean_exit && !was_hang_kill {
		ow.raw_shm_unlink(cfg.vault_name)
		return 0
	}

	exit_code := was_hang_kill ? ow.WD_HANG_EXIT_CODE : u32(1)
	guardian_handle_crash_and_resurrect(&m, cfg, logs_base_dir, exit_code, was_hang_kill, hang_stall_ms, hang_note)
	return 0
}
