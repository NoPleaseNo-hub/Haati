package editor

// Out-of-Process Crash Wolf Guard Guardian & Kernel RAM Vault integration.
// Spawns an idle 0% CPU child process (`--wolf-guard-guardian <pid> <vault>`) that monitors
// editor termination via Win32 `WaitForSingleObject`, resurrects the editor from the
// 16 MB Kernel RAM Vault (`Local\Haati_WD_*`), quarantines hot scripts on recovery, and
// displays a non-intrusive top-center recovery banner.

import "core:fmt"
import "core:hash"
import "core:mem"
import "core:os"
import "core:path/filepath"
import "core:strconv"
import "core:strings"
import im "haati:external/odin-imgui"
import "../engine"
import crash_journal "../engine/crash_journal"
import "../engine/log"
import cs "haati:editor/code_studio"
import "haati:editor/editor_visuals"
import "haati:editor/icons"
import thm "haati:editor/theme"
import "haati:editor/widgets"
import wnd "haati:editor/window"
import sim "./simulate"
import "undo"

@(private = "file")
_wd: struct {
	initialized:              bool,
	want_enabled:             bool,
	seq:                      int,
	uptime_sec:               f32,
	vault:                    engine.Wolf_Guard_Vault_Handle,
	guardian_proc:            engine.BG_Process,
	meta_timer:               f32,
	last_meta_hash:           u64,
	last_tabs_rev:            u64,
	tabs_idle_sec:            f32,
	last_scene_mut_seq:       u64,
	last_scene_sid:           u32,
	last_scene_dirty:         bool,
	scene_idle_sec:           f32,
	has_pending_restore:      bool,
	has_pending_tabs_restore: bool,
	staged_tabs_bytes:        int,
	pending_snap:             engine.Relaunch_SHM_Snapshot,
	pending_tabs_json:        []byte,
	show_banner:              bool,
	exit_code_buf:            [32]u8,
	exit_code_len:            int,
	restored_scene_bytes:     int,
	restored_tabs_count:      int,
	safe_hub_triggered:       bool,
	has_play_fault:           bool,
	play_fault:               crash_journal.Sandbox_Fault_Info,
	last_scene_path_buf:      [256]byte,
	last_scene_path_len:      int,
	last_wg_dirty_gen:        u64,
}

// Intercepts `--wolf-guard-guardian <pid> <vault_name> [restart_args...]` before GPU/SDL init
// so the child process runs as an ultra-lightweight 0% CPU OS guardian.
wolf_guard_check_guardian_cli :: proc() -> bool {
	args := os.args
	for i := 1; i < len(args); i += 1 {
		if args[i] == "--wolf-guard-guardian" {
			if i + 2 >= len(args) {
				os.exit(0)
			}
			pid, ok := strconv.parse_int(args[i + 1])
			vault_name := args[i + 2]
			if !ok || pid <= 0 || vault_name == "" {
				os.exit(0)
			}
			restart_args: []string = nil
			if i + 3 < len(args) {
				restart_args = args[i + 3:]
			}
			exe_path, eerr := os.get_executable_path(context.temp_allocator)
			if eerr != nil || exe_path == "" {
				os.exit(0)
			}
			code := engine.wolf_guard_run_guardian_blocking(pid, vault_name, exe_path, restart_args)
			os.exit(code)
		}
	}
	return false
}

@(private = "file")
_wolf_guard_has_skip_flag :: proc() -> bool {
	for a in os.args[1:] {
		if a == "--headless" || a == "--crash-test" {
			return true
		}
	}
	return false
}

@(private = "file")
_wd_find_log_file :: proc(rel_sub: string, allocator := context.temp_allocator) -> string {
	repo_root := engine.resolve_repo_root(context.temp_allocator)
	cands := [3]string{
		fmt.tprintf("%s/haati/%s", repo_root, rel_sub),
		fmt.tprintf("%s/%s", repo_root, rel_sub),
		rel_sub,
	}
	for c in cands {
		if c != "" && os.exists(c) {
			return strings.clone(c, allocator)
		}
	}
	return ""
}

@(private = "file")
_wolf_guard_start_guardian :: proc() {
	if _wd.vault != nil || _wolf_guard_has_skip_flag() do return

	exe_path, eerr := os.get_executable_path(context.temp_allocator)
	if eerr != nil || exe_path == "" do return

	pid := os.get_pid()
	_wd.seq += 1
	vault_name := fmt.tprintf("Local\\Haati_WD_%d_%d", pid, _wd.seq)
	v, vok := engine.wolf_guard_vault_create(vault_name)
	if !vok || v == nil do return

	_wd.vault = v
	engine.wolf_guard_vault_set_active(_wd.vault)
	_wd.meta_timer = 0.45
	_wd.tabs_idle_sec = 0
	_wd.scene_idle_sec = 0
	_wd.last_meta_hash = 0
	_wd.last_tabs_rev = 0
	_wd.last_scene_dirty = false

	repo_root := engine.resolve_repo_root(context.temp_allocator)
	exe_ext :: ".exe" when ODIN_OS == .Windows else ""
	ow_bin := ""
	if repo_root != "" {
		cand_ow, _ := filepath.join({repo_root, "builds", "Haati_Overwatch" + exe_ext}, context.temp_allocator)
		if os.exists(cand_ow) {
			ow_bin = cand_ow
		}
	}

	cmd := make([dynamic]string, 0, 8, context.temp_allocator)
	if ow_bin != "" {
		// Unified Guardian + Overwatch Daemon (tiny GDI/Win32 process, zero duplicate editor PE!)
		append(
			&cmd,
			ow_bin,
			"--guardian",
			fmt.tprintf("--pid=%d", pid),
			fmt.tprintf("--vault=%s", vault_name),
			fmt.tprintf("--repo=%s", repo_root),
			fmt.tprintf("--restart-exe=%s", exe_path),
		)
	} else {
		append(&cmd, exe_path, "--wolf-guard-guardian", fmt.tprintf("%d", pid), vault_name)
	}
	if engine.is_project_hub_startup() {
		append(&cmd, "--project-hub")
	} else if proj := engine.active_project_root(); proj != "" {
		append(&cmd, fmt.tprintf("--project=%s", proj))
	}

	env := make([dynamic]string, context.temp_allocator)
	if cur, cerr := os.environ(context.temp_allocator); cerr == nil {
		for kv in cur {
			if strings.has_prefix(kv, "HAATI_WOLF_GUARD_VAULT=") ||
			   strings.has_prefix(kv, "HAATI_WOLF_GUARD_EXIT_CODE=") {
				continue
			}
			append(&env, kv)
		}
	}

	work_dir := repo_root != "" ? repo_root : filepath.dir(exe_path)
	proc_out, started := engine.bg_process_start_to_file(
		work_dir,
		cmd[:],
		env[:],
		"",
	)
	if started {
		_wd.guardian_proc = proc_out
	} else {
		engine.wolf_guard_vault_close(_wd.vault)
		_wd.vault = nil
	}
}

@(private = "file")
_wolf_guard_stop_guardian :: proc() {
	engine.wg_snapshot_shutdown()
	engine.wolf_guard_vault_set_active(nil)
	if _wd.vault != nil {
		engine.wolf_guard_vault_mark_clean_exit(_wd.vault)
	}
	if _wd.guardian_proc.pid > 0 {
		_, _ = engine.bg_process_wait(&_wd.guardian_proc, 120)
	}
	_wd.guardian_proc = {}
	if _wd.vault != nil {
		engine.wolf_guard_vault_close(_wd.vault)
		_wd.vault = nil
	}
}

// Consumes any Kernel RAM Vault left behind by an unexpected crash and quarantines Studio/hot-scripts.
// Note: Guardian arming is deferred until after startup warmup (frames_presented >= 120 && uptime_sec >= 3.0)
// so a startup fault can never trigger an infinite crash-restart loop.
wolf_guard_init :: proc() {
	if _wd.initialized do return
	_wd.initialized = true
	_wd.uptime_sec  = 0
	engine.g_hot_cartridge_pre_load_hook = wolf_guard_flush_now

	if safe_env, has_safe := os.lookup_env("HAATI_WD_SAFE_HUB", context.temp_allocator); has_safe && safe_env == "1" {
		_wd.safe_hub_triggered = true
		_wd.show_banner        = true
		wnd.close("odin_micro_studio")
		wnd.close("mh_visual_script")
		wnd.close("material_editor")
	}

	if vault_env, has_v := os.lookup_env("HAATI_WOLF_GUARD_VAULT", context.temp_allocator); has_v && vault_env != "" {
		// Prevent auto-reopened Code Studio / Blueprint Studio / Material Studio from immediately faulting on frame 1 during crash recovery.
		wnd.close("odin_micro_studio")
		wnd.close("mh_visual_script")
		wnd.close("material_editor")
		snap, tabs_json, rok := engine.wolf_guard_vault_read_and_consume(vault_env, context.allocator)
		engine.hot_cartridge_set_quarantined(true)
		_wd.show_banner = true
		_wd.exit_code_len = 0
		if ec, has_ec := os.lookup_env("HAATI_WOLF_GUARD_EXIT_CODE", context.temp_allocator); has_ec && ec != "" {
			_wd.exit_code_len = copy(_wd.exit_code_buf[:len(_wd.exit_code_buf) - 1], ec)
		}
		exit_str := _wd.exit_code_len > 0 ? string(_wd.exit_code_buf[:_wd.exit_code_len]) : "unknown"
		if rok {
			_wd.has_pending_restore      = true
			_wd.has_pending_tabs_restore = len(tabs_json) > 0
			_wd.staged_tabs_bytes        = len(tabs_json)
			_wd.pending_snap             = snap
			_wd.pending_tabs_json        = tabs_json
			_wd.restored_scene_bytes     = len(snap.scene_bytes)
			log.warningf("[Wolf Guard] Resurrected after unexpected exit (%s); staged %d scene bytes + %d tab bytes; hot scripts & Studio quarantined.", exit_str, len(snap.scene_bytes), len(tabs_json))
		} else {
			engine.relaunch_shm_snapshot_destroy(&snap, context.allocator)
			if tabs_json != nil do delete(tabs_json, context.allocator)

			// Fallback to Guardian emergency disk spill if RAM Vault expired (e.g. cold boot > 6s)
			rec_sc_path := _wd_find_log_file("logs/recovery/last_crash.scene")
			if rec_sc_path != "" {
				if raw_sc, serr := os.read_entire_file(rec_sc_path, context.allocator); serr == nil && len(raw_sc) > 0 {
					_wd.pending_snap.has_scene_bytes = true
					_wd.pending_snap.scene_bytes     = raw_sc
					_wd.has_pending_restore          = true
					_wd.restored_scene_bytes         = len(raw_sc)
				}
			}
			rec_meta_path := _wd_find_log_file("logs/recovery/last_crash_meta.txt")
			if rec_meta_path != "" {
				if mraw, merr := os.read_entire_file(rec_meta_path, context.temp_allocator); merr == nil {
					for ln in strings.split_lines(string(mraw), context.temp_allocator) {
						if strings.has_prefix(ln, "scene_path=") {
							sp := strings.trim_space(ln[len("scene_path="):])
							if sp != "" && _wd.pending_snap.scene_path == "" {
								_wd.pending_snap.scene_path = strings.clone(sp, context.allocator)
							}
						}
					}
				}
			}
			rec_tb_path := _wd_find_log_file("logs/recovery/last_crash_tabs.json")
			if rec_tb_path != "" {
				if raw_tb, terr := os.read_entire_file(rec_tb_path, context.allocator); terr == nil && len(raw_tb) > 0 {
					_wd.pending_tabs_json        = raw_tb
					_wd.has_pending_tabs_restore = true
					_wd.staged_tabs_bytes        = len(raw_tb)
				}
			}
			log.warningf("[Wolf Guard] Resurrected after unexpected exit (%s); hot scripts & Studio quarantined (disk fallback: %d scene / %d tab bytes).", exit_str, _wd.restored_scene_bytes, _wd.staged_tabs_bytes)
		}
	}

	_wd.want_enabled = editor_visuals.code_ide_settings.enable_wolf_guard
}

wolf_guard_set_enabled :: proc(enabled: bool) {
	_wd.want_enabled = enabled
	if !_wd.initialized do return
	if enabled {
		_wolf_guard_start_guardian()
	} else {
		_wolf_guard_stop_guardian()
	}
}

wolf_guard_is_armed :: proc() -> bool {
	return _wd.vault != nil
}

wolf_guard_want_enabled :: proc() -> bool {
	return _wd.want_enabled
}

wolf_guard_notify_clean_exit :: proc() {
	if _wd.vault != nil {
		engine.wolf_guard_vault_mark_clean_exit(_wd.vault)
	}
}

wolf_guard_shutdown :: proc() {
	if !_wd.initialized do return
	engine.g_hot_cartridge_pre_load_hook = nil
	if _wd.has_pending_restore {
		engine.relaunch_shm_snapshot_destroy(&_wd.pending_snap, context.allocator)
		_wd.has_pending_restore = false
	}
	if _wd.pending_tabs_json != nil {
		delete(_wd.pending_tabs_json, context.allocator)
		_wd.pending_tabs_json = nil
	}
	_wd.has_pending_tabs_restore = false
	_wolf_guard_stop_guardian()
	_wd.initialized = false
}

@(private = "file")
_wd_hash_meta_snap :: proc(snap: engine.Relaunch_SHM_Snapshot) -> u64 {
	h := u64(14695981039346656037)
	vals := [11]f32{
		snap.cam_pos.x, snap.cam_pos.y, snap.cam_pos.z,
		snap.cam_yaw, snap.cam_pitch, snap.cam_dist,
		snap.cam_target.x, snap.cam_target.y, snap.cam_target.z,
		snap.cam_ortho ? 1.0 : 0.0, snap.cam_2d_mode ? 1.0 : 0.0,
	}
	h = hash.fnv64a(mem.byte_slice(&vals[0], size_of(vals)), h)
	guid := snap.scene_guid
	h = hash.fnv64a(guid[:], h)
	if len(snap.scene_path) > 0 {
		h = hash.fnv64a(transmute([]u8)snap.scene_path, h)
	}
	if len(snap.selected_lids) > 0 {
		h = hash.fnv64a(mem.byte_slice(raw_data(snap.selected_lids), len(snap.selected_lids) * size_of(u64)), h)
	}
	return h
}

@(private = "file")
_wd_flush_meta :: proc() {
	if _wd.vault == nil do return
	active_sc_z0 := engine.sm_scene_get_active()
	cur_sc_path := active_sc_z0 != nil ? active_sc_z0.path : ""
	lids := make([dynamic]u64, 0, 8, context.temp_allocator)
	if w := engine.ctx_world(); w != nil {
		for tH in sel_scene_inspected() {
			if t := engine.pool_get(&w.transforms, engine.Handle(tH)); t != nil && t.local_id != 0 {
				append(&lids, u64(t.local_id))
			}
		}
	}
	sc_guid: [16]u8 = {}
	if cur_sc_path != "" {
		if g, gok := engine.asset_db_get_guid(cur_sc_path); gok {
			sc_guid = ([16]u8)(g)
		}
	}
	meta_snap := engine.Relaunch_SHM_Snapshot{
		cam_pos       = scene_cam_pos,
		cam_yaw       = scene_cam_yaw,
		cam_pitch     = scene_cam_pitch,
		cam_dist      = scene_cam_dist,
		cam_target    = scene_cam_target,
		cam_ortho     = scene_cam_ortho,
		cam_2d_mode   = scene_2d_mode,
		scene_guid    = sc_guid,
		selected_lids = lids[:],
		scene_path    = cur_sc_path,
	}
	mh := _wd_hash_meta_snap(meta_snap)
	if mh != _wd.last_meta_hash {
		if engine.wolf_guard_vault_write_meta(_wd.vault, meta_snap) {
			_wd.last_meta_hash = mh
			n := min(len(cur_sc_path), len(_wd.last_scene_path_buf))
			copy(_wd.last_scene_path_buf[:n], cur_sc_path[:n])
			_wd.last_scene_path_len = n
		}
	}
}

@(private = "file")
_wd_flush_tabs :: proc(cur_tabs_rev: u64) {
	if _wd.vault == nil do return
	engine.overwatch_phase_begin(.Asset_Refresh, "wolf_guard_tabs_flush")
	defer engine.overwatch_phase_end(.Asset_Refresh)
	tabs_json := cs.export_dirty_tabs_json(context.temp_allocator)
	if engine.wolf_guard_vault_write_tabs(_wd.vault, tabs_json) {
		_wd.last_tabs_rev = cur_tabs_rev
	}
	_wd.tabs_idle_sec = 0
}

// Strictly non-blocking async WolfGuard V4 scene snapshot dispatcher.
// Stages ONLY dirty-bitmask entities into a pre-reserved virtual.Arena on the main
// thread (~50 us) and offloads multi-core `HTWG0004` binary assembly + double-buffered
// Kernel Vault commit onto background job-system workers. NEVER blocks or runs JSON!
@(private = "file")
_wd_flush_scene_async :: proc(active_sc: ^engine.Scene, cur_mut: u64, cur_wg_gen: u64, sc_sid: u32, sc_dirty: bool, force_full := false) {
	if _wd.vault == nil do return
	if !sc_dirty {
		if engine.wg_snapshot_is_inflight() {
			// Wait until background job finishes on a later frame — NEVER stall main thread!
			return
		}
		_wd.scene_idle_sec = 0
		_ = engine.wolf_guard_vault_write_scene_v4(_wd.vault, false, nil)
		_wd.last_scene_dirty   = false
		_wd.last_scene_mut_seq = cur_mut
		_wd.last_wg_dirty_gen  = cur_wg_gen
		_wd.last_scene_sid     = sc_sid
		return
	}

	if engine.wg_snapshot_is_inflight() {
		// Previous async capture still committing into the inactive Vault slot — coalesce next tick.
		_wd.scene_idle_sec = 0.45
		return
	}

	_wd.scene_idle_sec = 0
	if engine.wg_snapshot_dispatch_async(active_sc, _wd.vault, force_full) {
		_wd.last_scene_dirty   = true
		_wd.last_scene_mut_seq = cur_mut
		_wd.last_wg_dirty_gen  = cur_wg_gen
		_wd.last_scene_sid     = sc_sid
	}
}

// Non-blocking pre-action flush before Play Mode or F7 Hot-Swap:
// Updates Zone 0/1 immediately and stages dirty Zone 2 entities asynchronously (~50 us, zero `job_wait`!).
wolf_guard_flush_now :: proc() {
	if _wd.vault == nil do return
	if !sim_is_active() {
		_wd_flush_meta()
		_wd.meta_timer = 0
	}
	cur_tabs_rev := cs.dirty_tabs_revision()
	if cur_tabs_rev != _wd.last_tabs_rev {
		_wd_flush_tabs(cur_tabs_rev)
	}
	active_sc  := engine.sm_scene_get_active()
	cur_mut    := undo.current_scene_mutation_seq()
	cur_wg_gen := engine.wg_dirty_generation()
	sc_dirty   := active_sc != nil && active_sc.dirty
	sc_sid     := active_sc != nil ? active_sc.session_id : 0
	if !sim_is_active() {
		if !sc_dirty {
			if _wd.last_scene_dirty || sc_sid != _wd.last_scene_sid {
				_wd_flush_scene_async(active_sc, cur_mut, cur_wg_gen, sc_sid, false)
			}
		} else if cur_mut != _wd.last_scene_mut_seq || cur_wg_gen != _wd.last_wg_dirty_gen || sc_sid != _wd.last_scene_sid || !_wd.last_scene_dirty {
			_wd_flush_scene_async(active_sc, cur_mut, cur_wg_gen, sc_sid, true, force_full = (sc_sid != _wd.last_scene_sid))
		}
	}
}

// Applies any staged scene recovery snapshot once scenes settle, runs proactive
// runtime firewalls (Edit-Mode NaN/bounds scrub + 2 Hz RAM spike sentinel), and
// dispatches strictly async `HTWG0004` dirty-bitmask snapshots into the double-buffered Vault.
wolf_guard_tick :: proc(frames_presented: int, dt: f32) {
	dt_c := clamp(dt, 0.0, 0.25)
	_wd.uptime_sec += dt_c

	// Proactive runtime firewalls (zero-alloc)
	playing := sim_is_active()
	if !playing {
		_ = engine.wg_firewall_scrub_world()
	}
	engine.wg_firewall_poll_memory(playing)

	if _wd.has_pending_restore && frames_presented >= 4 && len(_pending_scene_loads) == 0 {
		relaunch_apply_snapshot(&_wd.pending_snap)
		engine.relaunch_shm_snapshot_destroy(&_wd.pending_snap, context.allocator)
		_wd.has_pending_restore = false
	}

	if pf, pf_ok := sim.take_last_play_fault(); pf_ok {
		_wd.play_fault     = pf
		_wd.has_play_fault = true
		_wd.show_banner    = true
	}

	// Arm WolfGuard Vault & Guardian immediately (no 3s blind window; Guardian's 90s crash-streak breaker still protects boot loops).
	if _wd.want_enabled && _wd.vault == nil && frames_presented >= 2 {
		_wolf_guard_start_guardian()
	}

	if _wd.vault == nil || frames_presented < 3 do return

	// Zone 0: Camera, selection & active scene path/GUID (~200 ns, only when changed, immediate on scene switch)
	active_sc_z0 := engine.sm_scene_get_active()
	cur_sc_path := active_sc_z0 != nil ? active_sc_z0.path : ""
	prev_sc_path := _wd.last_scene_path_len > 0 ? string(_wd.last_scene_path_buf[:_wd.last_scene_path_len]) : ""
	scene_switched := cur_sc_path != prev_sc_path

	_wd.meta_timer += dt_c
	if (_wd.meta_timer >= 0.5 || scene_switched) && !playing {
		_wd.meta_timer = 0
		_wd_flush_meta()
	}

	// Zone 1: Dirty Code Studio tabs (`0.00 ms` unless an actual tab edit happened, debounced 0.25s)
	cur_tabs_rev := cs.dirty_tabs_revision()
	if cur_tabs_rev != _wd.last_tabs_rev {
		_wd.tabs_idle_sec += dt_c
		if _wd.tabs_idle_sec >= 0.25 {
			_wd_flush_tabs(cur_tabs_rev)
		}
	} else {
		_wd.tabs_idle_sec = 0
	}

	// Zone 2: Async Dirty-Bitmask `HTWG0004` Binary Snapshot (debounced 0.6s after edits, strictly non-blocking!)
	active_sc  := engine.sm_scene_get_active()
	cur_mut    := undo.current_scene_mutation_seq()
	cur_wg_gen := engine.wg_dirty_generation()
	sc_dirty   := active_sc != nil && active_sc.dirty
	sc_sid     := active_sc != nil ? active_sc.session_id : 0
	if !sc_dirty {
		_wd.scene_idle_sec = 0
		if _wd.last_scene_dirty || sc_sid != _wd.last_scene_sid {
			_wd_flush_scene_async(active_sc, cur_mut, cur_wg_gen, sc_sid, false)
		}
	} else if cur_mut != _wd.last_scene_mut_seq || cur_wg_gen != _wd.last_wg_dirty_gen || sc_sid != _wd.last_scene_sid || !_wd.last_scene_dirty {
		if !playing && !im.IsAnyItemActive() && !im.IsMouseDown(.Left) && !im.IsMouseDown(.Right) && !im.IsMouseDown(.Middle) {
			_wd.scene_idle_sec += dt_c
			if _wd.scene_idle_sec >= 0.60 {
				_wd_flush_scene_async(active_sc, cur_mut, cur_wg_gen, sc_sid, true, force_full = (sc_sid != _wd.last_scene_sid))
			}
		} else {
			_wd.scene_idle_sec = 0
		}
	} else {
		_wd.scene_idle_sec = 0
	}
}

// Non-intrusive top-center recovery banner shown after Wolf Guard Guardian resurrection or subsystem trip.
wolf_guard_draw_recovery_banner :: proc() {
	sub_name, sub_fault, has_sub := engine.subsystem_first_tripped_info()
	if !_wd.show_banner && !has_sub do return

	if vp := im.GetMainViewport(); vp != nil {
		im.SetNextWindowViewport(vp.ID_)
		im.SetNextWindowPos({vp.WorkPos.x + vp.WorkSize.x * 0.5, vp.WorkPos.y + 42.0}, .Appearing, {0.5, 0.0})
	}

	p := thm.palette()
	im.PushStyleColorImVec4(.WindowBg, p.bg_elevated)
	im.PushStyleColorImVec4(.Border, thm.with_alpha(p.status_error, 0.90))
	im.PushStyleVar(.WindowRounding, 8.0)
	im.PushStyleVar(.WindowBorderSize, 1.5)
	im.PushStyleVarImVec2(.WindowPadding, im.Vec2{14, 10})
	defer {
		im.PopStyleVar(3)
		im.PopStyleColor(2)
	}

	flags := im.WindowFlags{.NoTitleBar, .NoResize, .NoScrollbar, .NoCollapse, .AlwaysAutoResize, .NoSavedSettings, .NoFocusOnAppearing, .NoNavInputs, .NoNavFocus, .NoDocking}
	if im.Begin("##wd_recovery_banner", nil, flags) {
		exit_str := _wd.exit_code_len > 0 ? string(_wd.exit_code_buf[:_wd.exit_code_len]) : "unknown"
		quarantined := engine.hot_cartridge_is_quarantined()

		widgets.wolf_guard_draw(36.0, p.status_warning)
		im.SameLine(0, 12)
		im.BeginGroup()
		if has_sub && !_wd.show_banner {
			f_head   := crash_journal.sandbox_fault_headline(&sub_fault)
			f_reason := crash_journal.sandbox_fault_reason(&sub_fault)
			f_file   := crash_journal.sandbox_fault_file(&sub_fault)
			f_proc   := crash_journal.sandbox_fault_proc(&sub_fault)
			widgets.text_coloredf(p.status_error, "%s Subsystem '%s' Amputated — %s", icons.ICON_MD_WARNING, sub_name, f_head)
			widgets.textf("%s (%s:%d in %s)", f_reason != "" ? f_reason : "Runtime fault", f_file != "" ? filepath.base(f_file) : "<module>", sub_fault.line, f_proc != "" ? f_proc : "update")
		} else if _wd.has_play_fault {
			f_head   := crash_journal.sandbox_fault_headline(&_wd.play_fault)
			f_reason := crash_journal.sandbox_fault_reason(&_wd.play_fault)
			f_file   := crash_journal.sandbox_fault_file(&_wd.play_fault)
			f_proc   := crash_journal.sandbox_fault_proc(&_wd.play_fault)
			widgets.text_coloredf(p.status_error, "%s %s", icons.ICON_MD_WARNING, f_head)
			widgets.textf("%s (%s:%d in %s)", f_reason != "" ? f_reason : "Runtime fault", f_file != "" ? filepath.base(f_file) : "<script>", _wd.play_fault.line, f_proc != "" ? f_proc : "proc")
		} else {
			widgets.text_coloredf(p.status_error, "%s Wolf Guard Recovery -- Restored From Kernel RAM Vault", icons.ICON_MD_WARNING)
			if _wd.safe_hub_triggered {
				widgets.text_coloredf(p.status_warning, "Wolf Guard Safe Mode: 2 rapid crashes detected (<90s) -- booted safely into Project Hub.")
			}
			if exit_str == "0xDEAD484E" {
				widgets.text_coloredf(p.status_warning, "Main-thread hang/deadlock terminated (0xDEAD484E) -- Wolf Guard rescued scene & script buffers.")
			}
			if _wd.has_pending_tabs_restore && len(_wd.pending_tabs_json) > 0 {
				widgets.textf("Unexpected exit (code %s): recovered %d scene byte(s) + staged %d unsaved script byte(s).", exit_str, _wd.restored_scene_bytes, _wd.staged_tabs_bytes)
			} else {
				widgets.textf("Unexpected exit (code %s): recovered %d scene byte(s) and %d dirty script tab(s).", exit_str, _wd.restored_scene_bytes, _wd.restored_tabs_count)
			}
			if quarantined {
				widgets.text_coloredf(p.status_warning, "Hot scripts are QUARANTINED to prevent repeat crashes. Fix/Recompile (F7) or Re-Arm manually.")
			} else {
				widgets.text_disabledf("Hot scripts re-armed.")
			}
		}
		im.EndGroup()

		im.Spacing()
		if has_sub && !_wd.show_banner {
			f_file := crash_journal.sandbox_fault_file(&sub_fault)
			if f_file != "" && im.Button("Jump to Fault") {
				_ = cs.open_file_in_studio(f_file, int(sub_fault.line))
				wnd.open("odin_micro_studio")
			}
			if f_file != "" do im.SameLine(0, 8)
			if im.Button("Re-Arm Module(s)") {
				engine.subsystem_rearm_all()
			}
			im.SameLine(0, 8)
		} else if _wd.has_play_fault {
			f_file := crash_journal.sandbox_fault_file(&_wd.play_fault)
			if f_file != "" && im.Button("Jump to Fault") {
				_ = cs.open_file_in_studio(f_file, int(_wd.play_fault.line))
			}
			if f_file != "" do im.SameLine(0, 8)
		} else if _wd.has_pending_tabs_restore && len(_wd.pending_tabs_json) > 0 {
			if im.Button("Restore Unsaved Script Tabs") {
				_wd.restored_tabs_count = cs.restore_dirty_tabs_json(_wd.pending_tabs_json)
				delete(_wd.pending_tabs_json, context.allocator)
				_wd.pending_tabs_json = nil
				_wd.has_pending_tabs_restore = false
				if _wd.restored_tabs_count > 0 {
					wnd.open("odin_micro_studio")
				}
			}
			im.SameLine(0, 8)
			if im.Button("Discard Unsaved Tabs") {
				delete(_wd.pending_tabs_json, context.allocator)
				_wd.pending_tabs_json = nil
				_wd.has_pending_tabs_restore = false
			}
			im.SameLine(0, 8)
		}
		if im.Button("Open Crash Log") {
			lp := ""
			if exit_str == "0xDEAD484E" {
				lp = _wd_find_log_file("logs/hang_last.log")
			}
			if lp == "" {
				lp = crash_journal.last_path()
			}
			if lp == "" || !os.exists(lp) {
				lp = _wd_find_log_file("logs/crash_last.log")
			}
			if lp != "" && os.exists(lp) {
				engine.os_open_in_os(lp)
			}
		}
		autopsy_path := _wd_find_log_file("logs/overwatch/crash_autopsy_latest.md")
		if autopsy_path != "" {
			im.SameLine(0, 8)
			if im.Button("Open Crash Autopsy") {
				cs.open_file_in_studio(autopsy_path)
				wnd.open("odin_micro_studio")
			}
		}
		if quarantined {
			im.SameLine(0, 8)
			if im.Button("Re-Arm Scripts") {
				engine.hot_cartridge_clear_faults()
			}
		}
		if !engine.is_project_hub_startup() {
			im.SameLine(0, 8)
			if im.Button("Open Project Hub") {
				relaunch_boot_to_project_hub()
			}
		}
		im.SameLine(0, 8)
		if im.Button("Dismiss") {
			_wd.show_banner    = false
			_wd.has_play_fault = false
		}
	}
	im.End()
}

// Measures the compact WolfGuard V4 Shield status pill label for status-bar alignment.
wolf_guard_shield_pill_label :: proc() -> (label: cstring, color: im.Vec4) {
	p := thm.palette()
	fw := engine.wg_firewall_status()
	surf_faults := wnd.faulted_surface_count()
	sub_faults  := engine.subsystem_tripped_count()
	quar_ents   := engine.subsystem_quarantined_entity_count()
	quarantined := engine.hot_cartridge_is_quarantined()

	if surf_faults > 0 || sub_faults > 0 || fw.level == .Critical {
		total_f := surf_faults + sub_faults
		if total_f > 0 {
			return fmt.ctprintf("%s Shield: %d Isolated", icons.ICON_MD_SHIELD, total_f), p.status_error
		}
		return fmt.ctprintf("%s Shield: Alert", icons.ICON_MD_SHIELD), p.status_error
	}
	if quarantined || quar_ents > 0 || fw.level == .Warning || !_wd.want_enabled {
		if fw.total_scrubbed_transforms > 0 {
			return fmt.ctprintf("%s Shield: %d Scrubbed", icons.ICON_MD_SHIELD, fw.total_scrubbed_transforms), p.status_warning
		}
		if quarantined || quar_ents > 0 {
			return fmt.ctprintf("%s Shield: Quarantined", icons.ICON_MD_SHIELD), p.status_warning
		}
		if !_wd.want_enabled {
			return fmt.ctprintf("%s Shield: Off", icons.ICON_MD_SHIELD), p.text_muted
		}
		return fmt.ctprintf("%s Shield: Warn", icons.ICON_MD_SHIELD), p.status_warning
	}
	return fmt.ctprintf("%s WolfGuard V4", icons.ICON_MD_SHIELD), p.status_success
}

// Draws the clickable WolfGuard V4 Shield pill & interactive diagnostic/action popup
// inside the bottom editor status bar.
wolf_guard_draw_shield_pill :: proc() {
	p := thm.palette()
	lbl, col := wolf_guard_shield_pill_label()

	im.PushStyleColorImVec4(.Button, thm.with_alpha(col, 0.14))
	im.PushStyleColorImVec4(.ButtonHovered, thm.with_alpha(col, 0.26))
	im.PushStyleColorImVec4(.ButtonActive, thm.with_alpha(col, 0.36))
	im.PushStyleColorImVec4(.Text, col)
	im.PushStyleVar(.FrameRounding, 4.0)
	im.PushStyleVarImVec2(.FramePadding, {6.0, 1.0})
	clicked := im.SmallButton(lbl)
	im.PopStyleVar(2)
	im.PopStyleColor(4)

	if im.IsItemHovered(im.HoveredFlags_DelayShort) {
		fw   := engine.wg_firewall_status()
		tele := engine.wg_snapshot_telemetry()
		if im.BeginTooltip() {
			widgets.text_coloredf(col, "%s WolfGuard V4 — Async Bodyguard", icons.ICON_MD_SHIELD)
			widgets.textf("Vault: %s  |  Slot %d  |  Snapshots: %d",
				_wd.vault != nil ? "Armed (32 MB Double-Buffered)" : "Disarmed",
				tele.active_vault_slot,
				tele.total_snapshots)
			widgets.textf("Last HTWG0004: stage %.0f us, bg %.0f us (%d/%d dirty, %.1f KB)",
				tele.last_stage_us, tele.last_encode_us,
				tele.last_dirty_count, tele.last_entity_count,
				f64(tele.last_bytes) / 1024.0)
			widgets.textf("Memory Sentinel: %.0f MB RSS (peak %.0f MB, %+.1f MB/s)",
				fw.rss_mb, fw.rss_peak_mb, fw.rss_growth_mb_s)
			widgets.text_disabledf("Click for isolated surfaces, firewalls, and 1-click actions")
			im.EndTooltip()
		}
	}

	if clicked {
		im.OpenPopup("##WolfGuardShieldPopup")
	}

	if im.BeginPopup("##WolfGuardShieldPopup") {
		fw          := engine.wg_firewall_status()
		tele        := engine.wg_snapshot_telemetry()
		surf_faults := wnd.faulted_surface_count()
		sub_faults  := engine.subsystem_tripped_count()
		quar_ents   := engine.subsystem_quarantined_entity_count()
		quarantined := engine.hot_cartridge_is_quarantined()

		widgets.wolf_guard_draw(24.0, col)
		im.SameLine(0, 8)
		widgets.text_coloredf(col, "WolfGuard V4 Shield")
		im.Separator()

		// 1. In-Process Isolation
		widgets.textf("Isolated UI Surfaces: %d  |  Tripped Modules: %d  |  Quarantined Entities: %d",
			surf_faults, sub_faults, quar_ents)
		if slbl, sfault, has_s := wnd.first_faulted_surface_info(); has_s {
			sfile := crash_journal.sandbox_fault_file(&sfault)
			widgets.text_coloredf(p.status_error, "  Surface '%s': %s (%s:%d)",
				slbl, crash_journal.sandbox_fault_reason(&sfault),
				sfile != "" ? filepath.base(sfile) : "<ui>", sfault.line)
			if sfile != "" && im.SmallButton("Jump to Surface Fault##wg_jmp_surf") {
				wnd.jump_to_fault(sfile, int(sfault.line))
				im.CloseCurrentPopup()
			}
		}
		if pname, pfault, has_p := engine.subsystem_first_tripped_info(); has_p {
			pfile := crash_journal.sandbox_fault_file(&pfault)
			widgets.text_coloredf(p.status_error, "  Module '%s': %s (%s:%d)",
				pname, crash_journal.sandbox_fault_reason(&pfault),
				pfile != "" ? filepath.base(pfile) : "<module>", pfault.line)
			if pfile != "" && im.SmallButton("Jump to Module Fault##wg_jmp_mod") {
				_ = cs.open_file_in_studio(pfile, int(pfault.line))
				wnd.open("odin_micro_studio")
				im.CloseCurrentPopup()
			}
		}

		// 2. Proactive Firewalls
		im.Separator()
		widgets.textf("NaN/Bounds Scrubbed: %d  |  Sim Freeze Trips: %d",
			fw.total_scrubbed_transforms, fw.sim_fuse_trips)
		widgets.textf("Memory Sentinel: %.0f MB RSS (peak %.0f MB, %+.1f MB/s)",
			fw.rss_mb, fw.rss_peak_mb, fw.rss_growth_mb_s)
		if fw.incident_count > 0 {
			incs: [4]engine.WG_Firewall_Incident
			n_inc := engine.wg_firewall_read_incidents(incs[:])
			for i := n_inc - 1; i >= 0; i -= 1 {
				inc := &incs[i]
				ename := inc.name_len > 0 ? string(inc.entity_name[:inc.name_len]) : "<entity>"
				det   := inc.detail_len > 0 ? string(inc.detail[:inc.detail_len]) : ""
				widgets.text_coloredf(p.status_warning, "  [%s] %s", ename, det)
			}
		}

		// 3. Async Binary Snapshot Telemetry
		im.Separator()
		widgets.textf("HTWG0004 Async Snapshot: stage %.0f us | bg %.0f us | %.1f KB",
			tele.last_stage_us, tele.last_encode_us, f64(tele.last_bytes) / 1024.0)
		widgets.text_disabledf("Dirty/Total: %d/%d | Vault Slot %d | Total: %d%s",
			tele.last_dirty_count, tele.last_entity_count,
			tele.active_vault_slot, tele.total_snapshots,
			tele.inflight ? " (syncing...)" : "")

		// 4. 1-Click Bodyguard Actions
		im.Separator()
		if surf_faults > 0 {
			if im.Button("Retry Faulted Surfaces") {
				_ = wnd.retry_all_faulted_surfaces()
			}
			im.SameLine(0, 6)
		}
		if sub_faults > 0 || quar_ents > 0 || quarantined {
			if im.Button("Re-Arm Modules & Scripts") {
				engine.subsystem_rearm_on_hot_swap()
				engine.hot_cartridge_clear_faults()
			}
			im.SameLine(0, 6)
		}
		if _wd.vault != nil {
			if im.Button("Async Snapshot Now") {
				if active_sc := engine.sm_scene_get_active(); active_sc != nil {
					_ = engine.wg_snapshot_dispatch_async(active_sc, _wd.vault, true)
				}
			}
			im.SameLine(0, 6)
		}
		if autopsy := _wd_find_log_file("logs/overwatch/crash_autopsy_latest.md"); autopsy != "" {
			if im.Button("Open Autopsy") {
				_ = cs.open_file_in_studio(autopsy)
				wnd.open("odin_micro_studio")
				im.CloseCurrentPopup()
			}
			im.SameLine(0, 6)
		}
		if im.Button("WolfGuard Settings") {
			wnd.open_settings_tab("Wolf Guard")
			im.CloseCurrentPopup()
		}
		if fw.total_scrubbed_transforms > 0 || fw.sim_fuse_trips > 0 {
			im.SameLine(0, 6)
			if im.Button("Clear Alerts") {
				engine.wg_firewall_reset()
			}
		}

		im.EndPopup()
	}
}
