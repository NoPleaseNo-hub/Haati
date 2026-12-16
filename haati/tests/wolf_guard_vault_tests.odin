package tests

import "base:intrinsics"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:testing"
import "core:time"
import stbi "vendor:stb/image"
import "../engine"
import ow "haati:engine/overwatch_ipc"
import widgets "haati:editor/widgets"

// Out-of-process Wolf Guard 16 MB Kernel RAM Vault write + read_and_consume roundtrip across Windows, macOS, and Linux.
@(test)
test_wolf_guard_kernel_ram_vault_roundtrip :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	when ODIN_OS == .Windows || ODIN_OS == .Linux || ODIN_OS == .Darwin {
		vault_name := fmt.tprintf("Local\\Haati_WD_UnitTest_%d", os.get_pid())
		vh, vok := engine.wolf_guard_vault_create(vault_name)
		testing.expect(t, vok && vh != nil, "wolf_guard_vault_create must create OS shared-memory vault")
		if !vok || vh == nil do return
		defer {
			engine.wolf_guard_vault_close(vh)
			ow.raw_shm_unlink(vault_name)
		}

		scene_str := "{\"root\":1,\"entities\":4}"
		tabs_str  := "[{\"path\":\"hot_scripts/player.odin\",\"text\":\"package hot_scripts\"}]"
		lids      := [?]u64{101, 202}
		snap := engine.Relaunch_SHM_Snapshot{
			has_scene_bytes = true,
			cam_pos         = {12.5, 4.0, -8.5},
			cam_yaw         = 0.75,
			cam_pitch       = -0.25,
			cam_dist        = 15.0,
			cam_target      = {1, 2, 3},
			cam_ortho       = false,
			cam_2d_mode     = true,
			selected_lids   = lids[:],
			scene_path      = "assets/scenes/arena.scene",
			scene_bytes     = transmute([]byte)scene_str,
		}

		testing.expect(t, engine.wolf_guard_vault_write(vh, snap, transmute([]byte)tabs_str), "wolf_guard_vault_write must succeed")

		rsnap, rtabs, rok := engine.wolf_guard_vault_read_and_consume(vault_name, context.temp_allocator)
		testing.expect(t, rok, "wolf_guard_vault_read_and_consume must restore staged snapshot")
		testing.expect(t, rsnap.has_scene_bytes && rsnap.cam_2d_mode, "camera and scene flags must roundtrip through Kernel RAM Vault")
		testing.expect(t, rsnap.cam_pos == snap.cam_pos, "cam_pos must roundtrip accurately")
		testing.expect_value(t, len(rsnap.selected_lids), 2)
		testing.expect_value(t, rsnap.selected_lids[1], u64(202))
		testing.expect_value(t, rsnap.scene_path, "assets/scenes/arena.scene")
		testing.expect_value(t, string(rsnap.scene_bytes), scene_str)
		testing.expect_value(t, string(rtabs), tabs_str)
	}
}

// 3-Zone Wolf Guard Vault independent zone writes preserve untouched zones.
@(test)
test_wolf_guard_vault_3zone_independent_updates :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	when ODIN_OS == .Windows || ODIN_OS == .Linux || ODIN_OS == .Darwin {
		vault_name := fmt.tprintf("Local\\Haati_WD_3ZoneTest_%d", os.get_pid())
		vh, vok := engine.wolf_guard_vault_create(vault_name)
		testing.expect(t, vok && vh != nil, "wolf_guard_vault_create must succeed")
		if !vok || vh == nil do return
		defer {
			engine.wolf_guard_vault_close(vh)
			ow.raw_shm_unlink(vault_name)
		}

		scene_str := "{\"scene\":1}"
		tabs_v1   := "[{\"abs_path\":\"a.odin\",\"content\":\"v1\"}]"
		tabs_v2   := "[{\"abs_path\":\"a.odin\",\"content\":\"v2\"}]"

		m1 := engine.Relaunch_SHM_Snapshot{
			cam_pos    = {1, 2, 3},
			cam_yaw    = 1.0,
			scene_path = "assets/s1.scene",
		}
		testing.expect(t, engine.wolf_guard_vault_write_meta(vh, m1), "initial Zone 0 meta write must succeed")
		testing.expect(t, engine.wolf_guard_vault_write_tabs(vh, transmute([]byte)tabs_v1), "initial Zone 1 tabs write must succeed")
		testing.expect(t, engine.wolf_guard_vault_write_scene(vh, true, transmute([]byte)scene_str), "initial Zone 2 scene write must succeed")

		// Update ONLY Zone 0 and Zone 1 without re-writing Zone 2
		m2 := m1
		m2.cam_yaw = 2.5
		testing.expect(t, engine.wolf_guard_vault_write_meta(vh, m2), "updated Zone 0 meta write must succeed")
		testing.expect(t, engine.wolf_guard_vault_write_tabs(vh, transmute([]byte)tabs_v2), "updated Zone 1 tabs write must succeed")

		rsnap, rtabs, rok := engine.wolf_guard_vault_read_and_consume(vault_name, context.temp_allocator)
		testing.expect(t, rok, "wolf_guard_vault_read_and_consume must read updated 3-zone vault")
		testing.expect_value(t, rsnap.cam_yaw, f32(2.5))
		testing.expect_value(t, string(rtabs), tabs_v2)
		testing.expect(t, rsnap.has_scene_bytes, "Zone 2 has_scene_bytes must remain intact across Zone 0/1 writes")
		testing.expect_value(t, string(rsnap.scene_bytes), scene_str)
	}
}

// Embedded Wolf Guard mascot asset decodes as a valid 96x96 PNG.
@(test)
test_wolf_guard_png_asset_embedded_valid :: proc(t: ^testing.T) {
	png := widgets.wolf_guard_png_bytes()
	testing.expect(t, len(png) > 64, "wolf_guard_96.png bytes must be embedded non-empty")
	if len(png) < 8 do return
	sig := [8]u8{0x89, 'P', 'N', 'G', '\r', '\n', 0x1A, '\n'}
	testing.expect(t, mem.compare(png[:8], sig[:]) == 0, "embedded asset must start with valid PNG header")

	w, h, comp: i32
	ok := bool(stbi.info_from_memory(raw_data(png), i32(len(png)), &w, &h, &comp))
	testing.expect(t, ok, "stbi.info_from_memory must parse embedded Wolf Guard PNG")
	testing.expect_value(t, w, 96)
	testing.expect_value(t, h, 96)
}

@(private = "file")
_remove_dir_files_shallow :: proc(dir: string) {
	if dh, err := os.open(dir); err == nil {
		if entries, rerr := os.read_dir(dh, -1, context.temp_allocator); rerr == nil {
			for e in entries {
				fp, jerr := filepath.join({dir, e.name}, context.temp_allocator)
				if jerr != nil do continue
				if e.type == .Directory {
					_remove_dir_files_shallow(fp)
				} else {
					_ = os.remove(fp)
				}
			}
		}
		os.close(dh)
	}
	_ = os.remove(dir)
}

// Always-On Black-Box ring wrapping (64 milestones excluding Frame_Spike, 120 frames),
// blocking-depth suppression, debugger query sanity, and 64-worker Overwatch telemetry ABI.
@(test)
test_wolf_guard_blackbox_ring_and_64_worker_ipc :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	// Verify Overwatch header supports full 64 workers
	shm_hdr: ow.Overwatch_SHM_Header
	testing.expect_value(t, len(shm_hdr.worker_jobs), 64)
	testing.expect(t, !ow.is_process_being_debugged(0), "PID 0 must never report as being debugged")

	when ODIN_OS == .Windows || ODIN_OS == .Linux || ODIN_OS == .Darwin {
		vault_name := fmt.tprintf("Local\\Haati_WD_BBTest_%d", os.get_pid())
		vh, vok := engine.wolf_guard_vault_create(vault_name)
		testing.expect(t, vok && vh != nil, "wolf_guard_vault_create must succeed")
		if !vok || vh == nil do return
		defer {
			engine.wolf_guard_vault_close(vh)
			ow.raw_shm_unlink(vault_name)
		}

		engine.wolf_guard_vault_set_active(vh)
		defer engine.wolf_guard_vault_set_active(nil)

		hdr := engine.wolf_guard_vault_raw_header(vh)
		testing.expect(t, hdr != nil, "wolf_guard_vault_raw_header must return mapped header")
		if hdr == nil do return

		// Blocking depth accounting
		testing.expect_value(t, hdr.legit_blocking_depth, i32(0))
		engine.wolf_guard_blocking_begin()
		testing.expect_value(t, hdr.legit_blocking_depth, i32(1))
		engine.wolf_guard_blocking_end()
		testing.expect_value(t, hdr.legit_blocking_depth, i32(0))

		// Push 70 user events + noise .Frame_Spike events -> only last 64 non-spike milestones survive!
		for i in 1 ..= 70 {
			engine.overwatch_record_event(.User_Action, "Action", fmt.tprintf("Action #%d", i))
			engine.overwatch_record_event(.Frame_Spike, "Spike", "Should not evict user actions")
		}
		ev_out: [ow.WD_BLACKBOX_EVENT_CAP]ow.Wolf_Guard_Blackbox_Event
		ev_n := ow.wd_read_blackbox_events(hdr, ev_out[:])
		testing.expect_value(t, ev_n, ow.WD_BLACKBOX_EVENT_CAP)
		testing.expect_value(t, ow.read_fixed_str(ev_out[0].detail[:]), "Action #7")
		testing.expect_value(t, ow.read_fixed_str(ev_out[ev_n - 1].detail[:]), "Action #70")

		// Push 130 black-box frame samples -> last 120 survive in order
		for fi in u64(1) ..= 130 {
			ow.wd_push_blackbox_frame(hdr, fi, f32(fi) * 0.5, .Sim_Tick, ow.OW_FLAG_SIM_ACTIVE)
		}
		fr_out: [ow.WD_BLACKBOX_FRAME_CAP]ow.Wolf_Guard_Blackbox_Frame
		fr_n := ow.wd_read_blackbox_frames(hdr, fr_out[:])
		testing.expect_value(t, fr_n, ow.WD_BLACKBOX_FRAME_CAP)
		testing.expect_value(t, fr_out[0].frame_number, u64(11))
		testing.expect_value(t, fr_out[fr_n - 1].frame_number, u64(130))
	}
}

// Emergency disk spill writes exact Zone 1 tabs + Zone 2 scene and prunes timestamped backups to 3.
@(test)
test_wolf_guard_emergency_disk_spill_and_rolling_retention :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	when ODIN_OS == .Windows || ODIN_OS == .Linux || ODIN_OS == .Darwin {
		pid := os.get_pid()
		repo_root := engine.resolve_repo_root(context.temp_allocator)
		rec_dir, _ := filepath.join({repo_root, "builds", fmt.tprintf("_wd_spill_test_%d", pid)}, context.temp_allocator)
		defer _remove_dir_files_shallow(rec_dir)

		vault_name := fmt.tprintf("Local\\Haati_WD_SpillTest_%d", pid)
		vh, vok := engine.wolf_guard_vault_create(vault_name)
		testing.expect(t, vok && vh != nil, "wolf_guard_vault_create must succeed")
		if !vok || vh == nil do return
		defer {
			engine.wolf_guard_vault_close(vh)
			ow.raw_shm_unlink(vault_name)
		}

		scene_str := "HTSCN_SPILL_TEST_SCENE_BYTES"
		tabs_str  := "[{\"abs_path\":\"hot_scripts/hero.odin\",\"content\":\"package hot_scripts\"}]"
		snap := engine.Relaunch_SHM_Snapshot{
			has_scene_bytes = true,
			scene_path      = "assets/scenes/spill.scene",
			scene_bytes     = transmute([]byte)scene_str,
		}
		testing.expect(t, engine.wolf_guard_vault_write(vh, snap, transmute([]byte)tabs_str), "wolf_guard_vault_write must succeed")

		last_res: ow.Vault_Spill_Result
		for i in 0 ..< 5 {
			last_res = engine.wolf_guard_vault_spill_recovery(vault_name, rec_dir, fmt.tprintf("spill_%d", i), 3, context.temp_allocator)
			testing.expect(t, last_res.spilled, "spill_recovery must spill scene & tabs to disk")
		}

		// Verify last_crash.scene & last_crash_tabs.json exact payloads
		sc_raw, sc_err := os.read_entire_file(filepath.join({rec_dir, "last_crash.scene"}, context.temp_allocator) or_else "", context.temp_allocator)
		tb_raw, tb_err := os.read_entire_file(filepath.join({rec_dir, "last_crash_tabs.json"}, context.temp_allocator) or_else "", context.temp_allocator)
		testing.expect(t, sc_err == nil && string(sc_raw) == scene_str, "last_crash.scene must match Zone 2 bytes")
		testing.expect(t, tb_err == nil && string(tb_raw) == tabs_str, "last_crash_tabs.json must match Zone 1 bytes")

		// Verify rolling cap <= 3 timestamped .scene & <= 3 timestamped _tabs.json
		ts_scene_count := 0
		ts_tabs_count  := 0
		if dh, derr := os.open(rec_dir); derr == nil {
			if entries, rerr := os.read_dir(dh, -1, context.temp_allocator); rerr == nil {
				for e in entries {
					if strings.has_prefix(e.name, "crash_") && strings.has_suffix(e.name, ".scene") do ts_scene_count += 1
					if strings.has_prefix(e.name, "crash_") && strings.has_suffix(e.name, "_tabs.json") do ts_tabs_count += 1
				}
			}
			os.close(dh)
		}
		testing.expect_value(t, ts_scene_count, 3)
		testing.expect_value(t, ts_tabs_count, 3)
	}
}

// End-to-end out-of-process Unified Guardian test: detects frozen heartbeat, captures hang diagnostics,
// spills recovery files, and writes crash_autopsy_latest.md across Windows, macOS, and Linux.
@(test)
test_unified_guardian_hang_stack_capture_and_blackbox_autopsy :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	when ODIN_OS == .Windows || ODIN_OS == .Linux || ODIN_OS == .Darwin {
		pid := os.get_pid()
		repo_root := engine.resolve_repo_root(context.temp_allocator)
		exe_ext :: ".exe" when ODIN_OS == .Windows else ""
		ow_bin, _ := filepath.join({repo_root, "builds", "Haati_Overwatch" + exe_ext}, context.temp_allocator)
		testing.expectf(t, os.exists(ow_bin), "expected %s to exist (run `haati -- overwatch` first)", ow_bin)
		if !os.exists(ow_bin) do return

		temp_repo, _ := filepath.join({repo_root, "builds", fmt.tprintf("_wd_hang_test_%d", pid)}, context.temp_allocator)
		_ = os.make_directory_all(temp_repo)
		defer _remove_dir_files_shallow(temp_repo)

		vault_name := fmt.tprintf("Local\\Haati_WD_HangTest_%d", pid)
		vh, vok := engine.wolf_guard_vault_create(vault_name)
		testing.expect(t, vok && vh != nil, "wolf_guard_vault_create must succeed")
		if !vok || vh == nil do return
		defer {
			engine.wolf_guard_vault_close(vh)
			ow.raw_shm_unlink(vault_name)
		}

		scene_str := "HTSCN_HANG_RESCUE_PAYLOAD"
		tabs_str  := "[{\"abs_path\":\"hot_scripts/boss.odin\",\"content\":\"package hot_scripts\"}]"
		snap := engine.Relaunch_SHM_Snapshot{
			has_scene_bytes = true,
			scene_path      = "assets/scenes/boss.scene",
			scene_bytes     = transmute([]byte)scene_str,
		}
		testing.expect(t, engine.wolf_guard_vault_write(vh, snap, transmute([]byte)tabs_str), "wolf_guard_vault_write must succeed")

		hdr := engine.wolf_guard_vault_raw_header(vh)
		testing.expect(t, hdr != nil, "header pointer must be non-nil")
		if hdr == nil do return

		ow.wd_push_blackbox_event(hdr, 42, 1250.0, .Selection, .Editor_UI, 0, "Selection", "Selected entity 'BossTurret'")
		ow.wd_push_blackbox_event(hdr, 43, 1300.0, .User_Action, .Editor_UI, 0, "Shortcut", "Pressed F7 (Hot-Swap)")
		ow.wd_push_blackbox_frame(hdr, 43, 48.5, .Sim_Tick, ow.OW_FLAG_SPIKE_WARN | ow.OW_FLAG_SPIKE_SEVERE | ow.OW_FLAG_SIM_ACTIVE)
		intrinsics.atomic_store_explicit(&hdr.inflight_phase, u32(ow.Overwatch_Phase.Sim_Tick), .Release)
		ow.write_fixed_str(hdr.inflight_label[:], "HeavyPhysicsStep")
		intrinsics.atomic_store_explicit(&hdr.main_thread_id, 0, .Release)
		intrinsics.atomic_store_explicit(&hdr.heartbeat_ns, time.tick_now()._nsec - i64(2000 * time.Millisecond), .Release)

		victim, verr := os.process_start({
			working_dir = repo_root,
			command     = {ow_bin, "--sleep-victim-ms=8000", fmt.tprintf("--vault=%s", vault_name)},
		})
		testing.expectf(t, verr == nil, "victim sleep process must start cleanly: %v", verr)
		if verr != nil do return
		defer {
			_ = os.process_kill(victim)
		}

		// Wait until victim publishes its main OS thread ID
		t_wait := time.tick_now()
		for intrinsics.atomic_load_explicit(&hdr.main_thread_id, .Acquire) == 0 && time.duration_milliseconds(time.tick_since(t_wait)) < 2000.0 {
			time.sleep(10 * time.Millisecond)
		}
		testing.expect(t, intrinsics.atomic_load_explicit(&hdr.main_thread_id, .Acquire) != 0, "victim must publish main_thread_id")

		guardian, gerr := os.process_start({
			working_dir = repo_root,
			command     = {
				ow_bin,
				"--guardian",
				"--headless",
				fmt.tprintf("--vault=%s", vault_name),
				fmt.tprintf("--pid=%d", victim.pid),
				fmt.tprintf("--repo=%s", temp_repo),
				"--hang-timeout-ms=200",
				"--auto-kill-hang",
			},
		})
		testing.expectf(t, gerr == nil, "unified guardian process must start cleanly: %v", gerr)
		if gerr != nil do return

		vst, vwerr := os.process_wait(victim)
		gst, gwerr := os.process_wait(guardian)
		when ODIN_OS == .Windows {
			testing.expectf(t, vwerr == nil && u32(vst.exit_code) == ow.WD_HANG_EXIT_CODE, "guardian must terminate victim with 0xDEAD484E (got err=%v code=0x%08X)", vwerr, u32(vst.exit_code))
		} else {
			testing.expectf(t, vwerr == nil && vst.exit_code != 0, "guardian must terminate hung victim with SIGKILL (got err=%v code=%d)", vwerr, vst.exit_code)
		}
		testing.expectf(t, gwerr == nil && gst.exit_code == 0, "guardian must exit cleanly (err=%v code=%d)", gwerr, gst.exit_code)

		// 1. Verify hang diagnostic log
		hang_log_path, _ := filepath.join({temp_repo, "logs", fmt.tprintf("hang_%d.log", victim.pid)}, context.temp_allocator)
		hang_bytes, herr := os.read_entire_file(hang_log_path, context.temp_allocator)
		testing.expectf(t, herr == nil && len(hang_bytes) > 0, "hang log must exist at %s", hang_log_path)
		if herr == nil {
			hlog := string(hang_bytes)
			when ODIN_OS == .Windows {
				testing.expect(t, strings.contains(hlog, "StackWalk64") && strings.contains(hlog, "0x"), "hang log must contain walked stack addresses")
				testing.expect(t, strings.contains(hlog, "wolf_guard_test_hang_victim_loop"), "DbgHelp must symbolicate victim loop function from Haati_Overwatch.pdb")
			} else {
				testing.expect(t, strings.contains(hlog, "Hang Snapshot") && strings.contains(hlog, "HeavyPhysicsStep"), "POSIX hang log must record stuck phase & label")
			}
		}

		// 2. Verify emergency disk spill
		rec_sc, rserr := os.read_entire_file(filepath.join({temp_repo, "logs", "recovery", "last_crash.scene"}, context.temp_allocator) or_else "", context.temp_allocator)
		rec_tb, rterr := os.read_entire_file(filepath.join({temp_repo, "logs", "recovery", "last_crash_tabs.json"}, context.temp_allocator) or_else "", context.temp_allocator)
		testing.expect(t, rserr == nil && string(rec_sc) == scene_str, "guardian must spill last_crash.scene on hang kill")
		testing.expect(t, rterr == nil && string(rec_tb) == tabs_str, "guardian must spill last_crash_tabs.json on hang kill")

		// 3. Verify always-on black-box crash autopsy Markdown
		autopsy_path, _ := filepath.join({temp_repo, "logs", "overwatch", "crash_autopsy_latest.md"}, context.temp_allocator)
		au_bytes, aerr := os.read_entire_file(autopsy_path, context.temp_allocator)
		testing.expectf(t, aerr == nil && len(au_bytes) > 0, "crash_autopsy_latest.md must exist at %s", autopsy_path)
		if aerr == nil {
			au := string(au_bytes)
			testing.expect(t, strings.contains(au, "BossTurret"), "autopsy must include black-box selection milestone")
			testing.expect(t, strings.contains(au, "Pressed F7 (Hot-Swap)"), "autopsy must include black-box action milestone")
			testing.expect(t, strings.contains(au, "Sim_Tick"), "autopsy must include black-box frame spike culprit")
			testing.expect(t, strings.contains(au, "0xDEAD484E"), "autopsy must record confirmed hang exit code")
		}
	}
}

// End-to-end out-of-process Unified Guardian resurrection regression guard:
// Verifies `--project=...` restart_args survive long-lived Guardian loop `temp_allocator`
// clears and crash autopsy writes, and Guardian exits cleanly after restart.
@(test)
test_unified_guardian_resurrection_preserves_restart_args :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	when ODIN_OS == .Windows || ODIN_OS == .Linux || ODIN_OS == .Darwin {
		pid := os.get_pid()
		repo_root := engine.resolve_repo_root(context.temp_allocator)
		exe_ext :: ".exe" when ODIN_OS == .Windows else ""
		ow_bin, _ := filepath.join({repo_root, "builds", "Haati_Overwatch" + exe_ext}, context.temp_allocator)
		testing.expectf(t, os.exists(ow_bin), "expected %s to exist (run `haati -- overwatch` first)", ow_bin)
		if !os.exists(ow_bin) do return

		temp_repo, _ := filepath.join({repo_root, "builds", fmt.tprintf("_wd_resurrect_test_%d", pid)}, context.temp_allocator)
		_ = os.make_directory_all(temp_repo)
		defer _remove_dir_files_shallow(temp_repo)

		vault_name := fmt.tprintf("Local\\Haati_WD_ResurrectTest_%d", pid)
		vh, vok := engine.wolf_guard_vault_create(vault_name)
		testing.expect(t, vok && vh != nil, "wolf_guard_vault_create must succeed")
		if !vok || vh == nil do return
		defer {
			engine.wolf_guard_vault_close(vh)
			ow.raw_shm_unlink(vault_name)
		}

		scene_str := "HTSCN_RESURRECT_ARGS_SCENE"
		tabs_str  := "[{\"abs_path\":\"hot_scripts/resurrect.odin\",\"content\":\"package hot_scripts\"}]"
		snap := engine.Relaunch_SHM_Snapshot{
			has_scene_bytes = true,
			scene_path      = "assets/scenes/resurrect.scene",
			scene_bytes     = transmute([]byte)scene_str,
		}
		testing.expect(t, engine.wolf_guard_vault_write(vh, snap, transmute([]byte)tabs_str), "wolf_guard_vault_write must succeed")

		hdr := engine.wolf_guard_vault_raw_header(vh)
		testing.expect(t, hdr != nil, "header pointer must be non-nil")
		if hdr == nil do return

		for i in 1 ..= 12 {
			ow.wd_push_blackbox_event(hdr, u64(i), f64(i) * 50.0, .Selection, .Editor_UI, 0, "Selection", fmt.tprintf("Selected entity 'ResurrectObj_%d'", i))
		}
		for fi in u64(1) ..= 16 {
			ow.wd_push_blackbox_frame(hdr, fi, 12.0 + f32(fi), .Editor_UI, ow.OW_FLAG_SPIKE_WARN)
		}
		intrinsics.atomic_store_explicit(&hdr.inflight_phase, u32(ow.Overwatch_Phase.Plugin_Windows), .Release)
		ow.write_fixed_str(hdr.inflight_label[:], "ResurrectProbe")
		intrinsics.atomic_store_explicit(&hdr.main_thread_id, 0, .Release)
		intrinsics.atomic_store_explicit(&hdr.heartbeat_ns, time.tick_now()._nsec - i64(2000 * time.Millisecond), .Release)

		victim, verr := os.process_start({
			working_dir = repo_root,
			command     = {ow_bin, "--sleep-victim-ms=8000", fmt.tprintf("--vault=%s", vault_name)},
		})
		testing.expectf(t, verr == nil, "victim sleep process must start cleanly: %v", verr)
		if verr != nil do return
		defer {
			_ = os.process_kill(victim)
		}

		t_wait := time.tick_now()
		for intrinsics.atomic_load_explicit(&hdr.main_thread_id, .Acquire) == 0 && time.duration_milliseconds(time.tick_since(t_wait)) < 2000.0 {
			time.sleep(10 * time.Millisecond)
		}
		testing.expect(t, intrinsics.atomic_load_explicit(&hdr.main_thread_id, .Acquire) != 0, "victim must publish main_thread_id")

		args_out_path, _ := filepath.join({temp_repo, "restarted_args.txt"}, context.temp_allocator)
		g_env := make([dynamic]string, 0, 64, context.temp_allocator)
		if cur_env, eerr := os.environ(context.temp_allocator); eerr == nil {
			for kv in cur_env {
				if strings.has_prefix(kv, "HAATI_WD_COOLDOWN_EPOCH=") ||
				   strings.has_prefix(kv, "HAATI_WD_CRASH_STREAK=") ||
				   strings.has_prefix(kv, "HAATI_WD_SAFE_HUB=") ||
				   strings.has_prefix(kv, "HAATI_WOLF_GUARD_VAULT=") ||
				   strings.has_prefix(kv, "HAATI_WD_TEST_CONSUME_ONLY=") ||
				   strings.has_prefix(kv, "HAATI_WD_TEST_ARGS_OUT=") {
					continue
				}
				append(&g_env, kv)
			}
		}
		append(&g_env, "HAATI_WD_TEST_CONSUME_ONLY=1")
		append(&g_env, fmt.tprintf("HAATI_WD_TEST_ARGS_OUT=%s", args_out_path))

		expected_proj_arg :: "--project=/Fake/Project/Alpha"
		guardian, gerr := os.process_start({
			working_dir = repo_root,
			env         = g_env[:],
			command     = {
				ow_bin,
				"--guardian",
				"--headless",
				fmt.tprintf("--vault=%s", vault_name),
				fmt.tprintf("--pid=%d", victim.pid),
				fmt.tprintf("--repo=%s", temp_repo),
				fmt.tprintf("--restart-exe=%s", ow_bin),
				"--hang-timeout-ms=200",
				"--auto-kill-hang",
				expected_proj_arg,
			},
		})
		testing.expectf(t, gerr == nil, "unified guardian process must start cleanly: %v", gerr)
		if gerr != nil do return

		vst, vwerr := os.process_wait(victim)
		gst, gwerr := os.process_wait(guardian)
		when ODIN_OS == .Windows {
			testing.expectf(t, vwerr == nil && u32(vst.exit_code) == ow.WD_HANG_EXIT_CODE, "guardian must terminate victim with 0xDEAD484E (got err=%v code=0x%08X)", vwerr, u32(vst.exit_code))
		} else {
			testing.expectf(t, vwerr == nil && vst.exit_code != 0, "guardian must terminate hung victim with SIGKILL (got err=%v code=%d)", vwerr, vst.exit_code)
		}
		testing.expectf(t, gwerr == nil && gst.exit_code == 0, "guardian must exit cleanly after resurrection (got err=%v code=0x%08X)", gwerr, u32(gst.exit_code))
		testing.expect_value(t, intrinsics.atomic_load(&hdr.consumed), u32(1))

		args_bytes, aerr := os.read_entire_file(args_out_path, context.temp_allocator)
		testing.expectf(t, aerr == nil && len(args_bytes) > 0, "resurrected process must record launched args at %s", args_out_path)
		if aerr == nil {
			testing.expectf(t, strings.contains(string(args_bytes), expected_proj_arg), "resurrected args must preserve %q intact, got:\n%s", expected_proj_arg, string(args_bytes))
		}
	}
}

@(test)
test_doppelganger_shm_zero_wait_handoff_and_pid_alive :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	// 1. Current process PID must report alive, while PID 0 reports not alive.
	my_pid := u32(os.get_pid())
	alive_self, _ := engine.relaunch_pid_is_alive(my_pid)
	testing.expect(t, alive_self, "relaunch_pid_is_alive must report true for current process PID")
	alive_zero, _ := engine.relaunch_pid_is_alive(0)
	testing.expect(t, !alive_zero, "relaunch_pid_is_alive(0) must report false")

	// 2. Doppelganger Pre-Warm-Then-Snap RAM handoff works without bridge pinning while sender stays alive.
	shm_name := fmt.tprintf("Local\\Haati_DopTest_%d", my_pid)
	payload := "HTSCN_DOPPELGANGER_PREWARM_SNAP"
	lids := [2]u64{101, 202}
	in_snap := engine.Relaunch_SHM_Snapshot{
		has_scene_bytes = true,
		scene_dirty     = true,
		cam_pos         = {1.5, 4.25, -8.0},
		cam_yaw         = 0.75,
		cam_pitch       = -0.35,
		cam_dist        = 9.5,
		cam_target      = {0.0, 1.0, 0.0},
		cam_ortho       = false,
		cam_2d_mode     = false,
		scene_guid      = {1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16},
		selected_lids   = lids[:],
		scene_path      = "assets/scenes/doppelganger_live.scene",
		scene_bytes     = transmute([]byte)payload,
	}
	h, ok := engine.relaunch_shm_create(shm_name, in_snap)
	testing.expect(t, ok && h != nil, "relaunch_shm_create must succeed")
	if !ok || h == nil do return
	defer engine.relaunch_shm_close(h, unlink_if_owner = true)

	// Child reads directly from the live parent's SHM handle with 0 ms bridge wait.
	out_snap, rok := engine.relaunch_shm_read(shm_name)
	testing.expect(t, rok, "relaunch_shm_read must consume live parent SHM without bridge wait")
	if !rok do return
	defer engine.relaunch_shm_snapshot_destroy(&out_snap)

	testing.expect(t, out_snap.has_scene_bytes && out_snap.scene_dirty, "scene bytes & dirty flag must survive SHM handoff")
	testing.expect_value(t, out_snap.cam_pos, in_snap.cam_pos)
	testing.expect_value(t, out_snap.scene_guid, in_snap.scene_guid)
	testing.expect_value(t, out_snap.scene_path, in_snap.scene_path)
	testing.expect_value(t, string(out_snap.scene_bytes), payload)
	testing.expect_value(t, len(out_snap.selected_lids), 2)
	if len(out_snap.selected_lids) == 2 {
		testing.expect_value(t, out_snap.selected_lids[0], u64(101))
		testing.expect_value(t, out_snap.selected_lids[1], u64(202))
	}
}
