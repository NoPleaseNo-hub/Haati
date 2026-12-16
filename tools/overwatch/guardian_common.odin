package overwatch_app

// =============================================================================
// Shared Wolf Guard Guardian Helpers — Black-Box Crash Autopsy & Resurrection
// =============================================================================

import "base:intrinsics"
import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:slice"
import "core:strconv"
import "core:strings"
import "core:time"
import ow "haati:engine/overwatch_ipc"

// Writes `crash_autopsy_latest.md` + timestamped `crash_autopsy_<ms>.md` from RAM Vault black-box rings.
// Extracts `--project=<path>` from Guardian restart_args (returns "" in `--no-project` mode).
guardian_extract_project_root :: proc(cfg: Guardian_Config) -> string {
	for ai := 0; ai < len(cfg.restart_args); ai += 1 {
		a := cfg.restart_args[ai]
		if strings.has_prefix(a, "--project=") {
			return strings.trim_space(a[len("--project="):])
		} else if a == "--project" && ai + 1 < len(cfg.restart_args) {
			return strings.trim_space(cfg.restart_args[ai + 1])
		}
	}
	return ""
}

write_blackbox_crash_autopsy :: proc(
	hdr:           ^ow.Wolf_Guard_Vault_Header,
	cfg:           Guardian_Config,
	logs_base_dir: string,
	project_root:  string,
	exit_code:     u32,
	hang_killed:   bool,
	stall_ms:      f64,
	hang_excerpt:  string,
	spill:         ow.Vault_Spill_Result,
) {
	if hdr == nil do return
	out_dir := resolve_overwatch_out_dir(cfg.repo_root, "logs/overwatch", context.temp_allocator)

	scene_path := "(none)"
	for _ in 0 ..< 8 {
		mseq1 := intrinsics.atomic_load_explicit(&hdr.meta_seq, .Acquire)
		if (mseq1 & 1) != 0 {
			intrinsics.cpu_relax()
			continue
		}
		plen := clamp(int(hdr.scene_path_len), 0, len(hdr.scene_path_buf))
		cand_path := "(none)"
		if plen > 0 {
			cand_path = strings.clone(string(hdr.scene_path_buf[:plen]), context.temp_allocator)
		}
		intrinsics.atomic_thread_fence(.Acquire)
		if mseq1 == intrinsics.atomic_load_explicit(&hdr.meta_seq, .Acquire) {
			scene_path = cand_path
			break
		}
		intrinsics.cpu_relax()
	}

	stuck_phase := ow.Overwatch_Phase(intrinsics.atomic_load_explicit(&hdr.inflight_phase, .Acquire))
	stuck_label := ow.read_fixed_str(hdr.inflight_label[:])

	b := strings.builder_make(0, 8192, context.temp_allocator)
	fmt.sbprintln(&b, "# Haati Wolf Guard — Always-On Black-Box Crash Autopsy")
	fmt.sbprintln(&b)
	if hang_killed {
		fmt.sbprintfln(&b, "- **Termination Reason:** Confirmed Main-Thread Hang / Deadlock (Exit Code: `0x%08X`, stalled `%.0f ms`)", exit_code, stall_ms)
	} else {
		fmt.sbprintfln(&b, "- **Termination Reason:** Unexpected Engine Exit / Crash (Exit Code: `0x%08X` / `%d`)", exit_code, exit_code)
	}
	fmt.sbprintfln(&b, "- **Engine PID:** `%d` | **Guardian PID:** `%d`", cfg.editor_pid, os.get_pid())
	fmt.sbprintfln(&b, "- **Active Scene:** `%s`", ow.redact_report_path(scene_path, cfg.repo_root, project_root, context.temp_allocator))
	fmt.sbprintfln(&b, "- **Last In-Flight Phase:** `%s` (`%s`)", ow.phase_name(stuck_phase), stuck_label != "" ? stuck_label : "-")
	if spill.spilled {
		fmt.sbprintfln(&b, "- **Emergency Disk Spill:** scene=`%s` (%d B), tabs=`%s` (%d B)",
			spill.scene_file != "" ? ow.redact_report_path(spill.scene_file, cfg.repo_root, project_root, context.temp_allocator) : "-",
			spill.scene_bytes_len,
			spill.tabs_file != "" ? ow.redact_report_path(spill.tabs_file, cfg.repo_root, project_root, context.temp_allocator) : "-",
			spill.tabs_bytes_len,
		)
	}
	fmt.sbprintln(&b)

	// 1. Last 64 Black-Box User & Editor Milestones
	ev_buf: [ow.WD_BLACKBOX_EVENT_CAP]ow.Wolf_Guard_Blackbox_Event
	ev_n := ow.wd_read_blackbox_events(hdr, ev_buf[:])
	fmt.sbprintfln(&b, "## 1. \"What You Did Before the Crash\" (Last %d Milestones)", ev_n)
	fmt.sbprintln(&b)
	if ev_n == 0 {
		fmt.sbprintln(&b, "_No user/editor milestones recorded before exit._")
	} else {
		fmt.sbprintln(&b, "| Time (s) | Frame | Kind | Category | Detail |")
		fmt.sbprintln(&b, "| ---: | ---: | :--- | :--- | :--- |")
		for i in 0 ..< ev_n {
			ev := &ev_buf[i]
			cat := ow.read_fixed_str(ev.category[:])
			det := ow.redact_report_text(ow.read_fixed_str(ev.detail[:]), cfg.repo_root, project_root, context.temp_allocator)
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

	// 2. Last 120 Frame Timings
	fr_buf: [ow.WD_BLACKBOX_FRAME_CAP]ow.Wolf_Guard_Blackbox_Frame
	fr_n := ow.wd_read_blackbox_frames(hdr, fr_buf[:])
	fmt.sbprintfln(&b, "## 2. Recent Frame Pacing (Last %d Frames)", fr_n)
	fmt.sbprintln(&b)
	if fr_n == 0 {
		fmt.sbprintln(&b, "_No frame timing samples recorded before exit._")
	} else {
		min_ms := fr_buf[0].dt_ms
		max_ms := fr_buf[0].dt_ms
		sum_ms := f64(0)
		warn_cnt := 0
		sev_cnt  := 0
		for i in 0 ..< fr_n {
			dt := fr_buf[i].dt_ms
			if dt < min_ms do min_ms = dt
			if dt > max_ms do max_ms = dt
			sum_ms += f64(dt)
			if (fr_buf[i].flags & ow.OW_FLAG_SPIKE_WARN) != 0 do warn_cnt += 1
			if (fr_buf[i].flags & ow.OW_FLAG_SPIKE_SEVERE) != 0 do sev_cnt += 1
		}
		avg_ms := sum_ms / f64(fr_n)
		fmt.sbprintfln(&b, "- **Summary:** avg `%.2f ms` (`%.1f FPS`) | min `%.2f ms` | max `%.2f ms` | spikes: `%d` warn / `%d` severe",
			avg_ms, avg_ms > 0.01 ? 1000.0 / avg_ms : 0.0, min_ms, max_ms, warn_cnt, sev_cnt)
		fmt.sbprintln(&b)

		slowest := make([dynamic]ow.Wolf_Guard_Blackbox_Frame, 0, fr_n, context.temp_allocator)
		for i in 0 ..< fr_n {
			append(&slowest, fr_buf[i])
		}
		slice.sort_by(slowest[:], proc(a, b: ow.Wolf_Guard_Blackbox_Frame) -> bool { return a.dt_ms > b.dt_ms })
		top_n := min(len(slowest), 8)
		fmt.sbprintln(&b, "| Frame | `dt_ms` | Culprit Phase | Sim Active |")
		fmt.sbprintln(&b, "| ---: | ---: | :--- | :--- |")
		for i in 0 ..< top_n {
			s := slowest[i]
			fmt.sbprintfln(&b, "| `#%d` | `%.2f ms` | `%s` | `%v` |",
				s.frame_number,
				s.dt_ms,
				ow.phase_name(s.culprit_phase),
				(s.flags & ow.OW_FLAG_SIM_ACTIVE) != 0,
			)
		}
	}
	fmt.sbprintln(&b)

	// 3. Stack & Crash Log Attachment
	attached_log := hang_excerpt
	if attached_log == "" {
		time.sleep(60 * time.Millisecond)
		cand_crash, _ := filepath.join({logs_base_dir, "logs", fmt.tprintf("crash_%d.log", cfg.editor_pid)}, context.temp_allocator)
		if raw, rerr := os.read_entire_file(cand_crash, context.temp_allocator); rerr == nil && len(raw) > 0 {
			attached_log = string(raw)
		}
	}
	if attached_log != "" {
		fmt.sbprintln(&b, "## 3. Captured Stack / Fault Log")
		fmt.sbprintln(&b)
		fmt.sbprintln(&b, "```text")
		fmt.sbprintln(&b, strings.trim_right_space(ow.redact_report_text(attached_log, cfg.repo_root, project_root, context.temp_allocator)))
		fmt.sbprintln(&b, "```")
	}

	ts_ms := time.now()._nsec / 1_000_000
	autopsy_latest, _ := filepath.join({out_dir, "crash_autopsy_latest.md"}, context.temp_allocator)
	autopsy_ts, _     := filepath.join({out_dir, fmt.tprintf("crash_autopsy_%d.md", ts_ms)}, context.temp_allocator)
	bytes := transmute([]u8)strings.to_string(b)
	_ = os.write_entire_file(autopsy_latest, bytes)
	_ = os.write_entire_file(autopsy_ts, bytes)
}

// Spills Vault buffers, writes crash autopsy, enforces crash-streak circuit breaker, and resurrects editor.
guardian_handle_crash_and_resurrect :: proc(
	m:             ^ow.Vault_Mapping,
	cfg:           Guardian_Config,
	logs_base_dir: string,
	exit_code:     u32,
	was_hang_kill: bool,
	hang_stall_ms: f64,
	hang_excerpt:  string,
) {
	if m == nil || m.header == nil do return
	hdr := m.header

	crashed_proj := guardian_extract_project_root(cfg)
	rec_dir, _ := filepath.join({logs_base_dir, "logs", "recovery"}, context.temp_allocator)
	reason_tag := was_hang_kill ? "hang" : "crash"
	spill := ow.spill_vault_recovery_to_disk(m.view, rec_dir, reason_tag, 3, context.temp_allocator, crashed_proj, cfg.repo_root)
	write_blackbox_crash_autopsy(hdr, cfg, logs_base_dir, crashed_proj, exit_code, was_hang_kill, hang_stall_ms, hang_excerpt, spill)

	if cfg.restart_exe == "" {
		ow.raw_shm_unlink(cfg.vault_name)
		return
	}

	// Crash-streak circuit breaker & Safe-Mode Project Hub fallback
	now_sec := i64(time.to_unix_nanoseconds(time.now()) / 1_000_000_000)
	prev_sec := i64(0)
	if cd_s, has_cd := os.lookup_env("HAATI_WD_COOLDOWN_EPOCH", context.temp_allocator); has_cd && cd_s != "" {
		if parsed_sec, lok := strconv.parse_i64(cd_s); lok && parsed_sec > 0 {
			prev_sec = parsed_sec
		}
	}
	prev_streak := 0
	if st_s, has_st := os.lookup_env("HAATI_WD_CRASH_STREAK", context.temp_allocator); has_st && st_s != "" {
		if parsed_st, sok := strconv.parse_int(st_s); sok && parsed_st > 0 {
			prev_streak = parsed_st
		}
	}

	in_window := prev_sec > 0 && (now_sec - prev_sec) >= 0 && (now_sec - prev_sec) < 90
	if in_window && prev_streak >= 2 {
		ow.raw_shm_unlink(cfg.vault_name)
		return
	}
	use_safe_hub := in_window && prev_streak == 1
	next_streak  := in_window ? (prev_streak + 1) : 1

	env := make([dynamic]string, context.temp_allocator)
	_has_prefix_ci :: proc(kv, pref: string) -> bool {
		return len(kv) >= len(pref) && strings.equal_fold(kv[:len(pref)], pref)
	}
	if cur, err := os.environ(context.temp_allocator); err == nil {
		for kv in cur {
			if _has_prefix_ci(kv, "MH_RELAUNCH_PID=") ||
			   _has_prefix_ci(kv, "MH_RELAUNCH_SEQ=") ||
			   _has_prefix_ci(kv, "MH_SHM_NAME=") ||
			   _has_prefix_ci(kv, "MH_SHM_HANDOFF=") ||
			   _has_prefix_ci(kv, "MH_PROJECT_REBUILT=") ||
			   _has_prefix_ci(kv, "HAATI_WOLF_GUARD_VAULT=") ||
			   _has_prefix_ci(kv, "HAATI_WOLF_GUARD_EXIT_CODE=") ||
			   _has_prefix_ci(kv, "HAATI_WD_COOLDOWN_EPOCH=") ||
			   _has_prefix_ci(kv, "HAATI_WD_CRASH_STREAK=") ||
			   _has_prefix_ci(kv, "HAATI_WD_SAFE_HUB=") {
				continue
			}
			append(&env, kv)
		}
	}
	append(&env, fmt.tprintf("HAATI_WOLF_GUARD_VAULT=%s", cfg.vault_name))
	append(&env, fmt.tprintf("HAATI_WOLF_GUARD_EXIT_CODE=0x%08X", exit_code))
	append(&env, fmt.tprintf("HAATI_WD_COOLDOWN_EPOCH=%d", now_sec))
	append(&env, fmt.tprintf("HAATI_WD_CRASH_STREAK=%d", next_streak))
	if use_safe_hub {
		append(&env, "HAATI_WD_SAFE_HUB=1")
	}

	cmd := make([dynamic]string, 0, 2 + len(cfg.restart_args), context.temp_allocator)
	append(&cmd, cfg.restart_exe)
	if use_safe_hub {
		for a in cfg.restart_args {
			if a != "" && a != "--project-hub" && !strings.has_prefix(a, "--project=") {
				append(&cmd, a)
			}
		}
		append(&cmd, "--project-hub")
	} else {
		for a in cfg.restart_args {
			if a != "" do append(&cmd, a)
		}
	}

	intrinsics.atomic_store(&hdr.consumed, 0)
	res_workdir := cfg.repo_root
	if res_workdir == "" {
		prev_alloc := context.allocator
		context.allocator = context.temp_allocator
		res_workdir = filepath.dir(cfg.restart_exe)
		context.allocator = prev_alloc
	}
	p_res, serr := os.process_start({
		command     = cmd[:],
		env         = env[:],
		working_dir = res_workdir,
	})
	if serr != nil {
		ow.raw_shm_unlink(cfg.vault_name)
		return
	}
	_, _ = os.process_wait(p_res, 0)

	t0 := time.tick_now()
	for time.duration_milliseconds(time.tick_since(t0)) < 6000.0 {
		if intrinsics.atomic_load(&hdr.consumed) != 0 {
			break
		}
		time.sleep(25 * time.Millisecond)
	}
	ow.raw_shm_unlink(cfg.vault_name)
}
