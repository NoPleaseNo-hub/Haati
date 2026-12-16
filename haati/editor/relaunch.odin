package editor

// Relaunch: rebuild and restart the editor the same way it was started.
//
// tools/mh launches the editor with MH_LAUNCH=<mode> ("run" or "debug"). The
// Relaunch button spawns `odin run tools/mh -- <mode>` with MH_RELAUNCH_PID
// set to this process, and the editor keeps running while that builds. mh
// writes builds/relaunch_ready once the build succeeds, this editor sees the
// file and quits through the normal path (settings saved), mh waits for the
// exit and launches the new binary. A failed build writes no marker, so the
// editor stays up and the compiler output is in the terminal mh runs in.
//
// Without MH_LAUNCH (a bare binary started by hand) the mode comes from how
// this binary was compiled: ODIN_DEBUG picks `debug`, otherwise `run`. Both
// produce the same builds/MoonHug, so the restart still rebuilds and runs the
// editor the way it is running now.

import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strconv"
import "core:strings"
import "core:time"
import im "haati:external/odin-imgui"
import "menu"
import "../engine"
import "../engine/log"
import "../engine/registration"
import cs "haati:editor/code_studio"
import editor_visuals "editor_visuals"
import "haati:editor/icons"
import thm "haati:editor/theme"
import "haati:editor/widgets"
import wnd "haati:editor/window"

RELAUNCH_MARKER :: "builds/relaunch_ready" // relative to the repository root

@(private = "file")
_relaunch: struct {
	pending:                   bool,
	skip_shm_snapshot:         bool,
	awaiting_dirty_confirm:    bool,
	dirty_confirmed:           bool,
	doppelganger:              bool,
	awaiting_doppelganger_warm: bool,
	awaiting_doppelganger:     bool,
	dop_wait_start:            time.Tick,
	process:                   engine.BG_Process,
	marker:                    string, // absolute path of the ready marker
	ack_file:                  string, // explicit commit ACK marker written only by `_relaunch_finish_ready_exit`
	dop_warm_file:             string, // written by Doppelganger child once GPU/Fonts/AssetDB pre-warm completes
	dop_snap_file:             string, // written by old editor with live SHM section name (or "none"/"cancel")
	dop_ready_file:            string, // written by Doppelganger child once Frame #1 is restored & shown
	log_file:                  string, // compiler output log (`builds/relaunch_build.log`)
	repo_root:                 string,
	shm_name:                  string, // OS kernel RAM section name (`Local\Haati_SHM_<pid>_<seq>`)
	target_project:            string, // recorded in launcher.json ONLY once the build succeeds
}

@(private = "file")
_relaunch_seq: int

@(private = "file")
_relaunch_shm_out_handle: engine.Relaunch_SHM_Handle

@(private = "file")
_relaunch_shm_restore_checked: bool

@(private = "file")
_pending_direct_switch_buf: [1024]u8
@(private = "file")
_pending_direct_switch_len: int
@(private = "file")
_pending_rebuild_proj_buf: [1024]u8
@(private = "file")
_pending_rebuild_proj_len: int
@(private = "file")
_pending_hub_switch: bool
@(private = "package")
_relaunch_exiting_for_rebuild: bool
@(private = "package")
_relaunch_skip_exit_save: bool

relaunch_skip_exit_save :: proc() -> bool {
	return _relaunch_skip_exit_save
}

relaunch_shm_restore_done :: proc() -> bool {
	return _relaunch_shm_restore_checked
}

@(private = "file")
_relaunch_err: struct {
	visible:   bool,
	exit_code: int,
	headline:  [256]u8,
	head_len:  int,
	full_log:  string,
	err_file:  string,
	err_line:  int,
}

@(private = "file")
_relaunch_err_clear :: proc() {
	if _relaunch_err.full_log != "" do delete(_relaunch_err.full_log)
	if _relaunch_err.err_file != "" do delete(_relaunch_err.err_file)
	_relaunch_err = {}
}

@(private = "file")
_parse_odin_error_loc :: proc(detail: string, allocator := context.temp_allocator) -> (file: string, line: int) {
	for raw_ln in strings.split_lines(detail, context.temp_allocator) {
		ln := strings.trim_space(raw_ln)
		if ln == "" do continue
		for ext in ([2]string{".odin(", ".bodin("}) {
			idx := strings.index(ln, ext)
			if idx < 0 do continue
			path_end := idx + len(ext) - 1 // include .odin / .bodin, exclude '('
			loc_start := idx + len(ext)
			rest := ln[loc_start:]
			col_i := strings.index_any(rest, ":)")
			if col_i <= 0 do continue
			if ln_num, lok := strconv.parse_int(rest[:col_i]); lok && ln_num > 0 {
				return strings.clone(strings.trim_space(ln[:path_end]), allocator), ln_num
			}
		}
	}
	return "", 0
}

@(private = "file")
_relaunch_err_set :: proc(exit_code: int, headline: string, detail: string) {
	_relaunch_err_clear()
	_relaunch_err.visible   = true
	_relaunch_err.exit_code = exit_code
	hl := strings.trim_space(headline)
	if hl == "" do hl = "Check Console for Odin compiler diagnostics."
	_relaunch_err.head_len  = copy(_relaunch_err.headline[:len(_relaunch_err.headline) - 1], hl)
	if detail != "" {
		_relaunch_err.full_log = strings.clone(detail)
		f, l := _parse_odin_error_loc(detail, context.temp_allocator)
		if f != "" {
			_relaunch_err.err_file = strings.clone(f)
			_relaunch_err.err_line = l
		}
	}
	if engine.is_project_hub_startup() {
		project_hub_notify_relaunch_failed(hl)
	}
}

// The mh mode that rebuilds and runs the editor the way it is running now:
// the one that started it, or, for a bare binary, the one matching its build.
relaunch_mode :: proc() -> string {
	if mode, ok := os.lookup_env("MH_LAUNCH", context.temp_allocator); ok && mode != "" {
		return mode
	}
	return "debug" when ODIN_DEBUG else "run"
}

// The exact command Relaunch runs, for the tooltip.
relaunch_command :: proc() -> string {
	return fmt.tprintf("odin run tools/haati -- %s", relaunch_mode())
}

relaunch_pending :: proc() -> bool {
	return _relaunch.pending || _relaunch_exiting_for_rebuild
}

// The repository root: the working directory is normalized to moonhug/ at
// startup, so the root is one level up.
@(private = "file")
_repo_root :: proc() -> string {
	return engine.resolve_repo_root(context.temp_allocator)
}

// Resolves the Odin compiler binary via bundled `<repo>/tools/odin/` first.
@(private = "file")
_odin_bin :: proc() -> string {
	return engine.resolve_odin_binary(context.temp_allocator)
}

// Opportunistically removes any stale unlocked `builds/mh_relaunch*`, `builds/MoonHug_relaunch*`,
// `builds/Haati_relaunch*`, or `builds/relaunch_*.log` files left over from earlier sessions.
@(private = "file")
_sweep_stale_relaunch_bins :: proc(root: string) {
	builds_dir, err := filepath.join({root, "builds"}, context.temp_allocator)
	if err != nil do return
	entries, derr := os.read_all_directory_by_path(builds_dir, context.temp_allocator)
	if derr != nil do return
	my_pid_tag := fmt.tprintf("_%d_", os.get_pid())
	for fi in entries {
		is_stale_relaunch := strings.has_prefix(fi.name, "mh_relaunch") ||
			strings.has_prefix(fi.name, "MoonHug_relaunch") ||
			strings.has_prefix(fi.name, "Haati_relaunch") ||
			fi.name == "relaunch_ready" ||
			(strings.has_prefix(fi.name, "relaunch_ready_") && !strings.contains(fi.name, my_pid_tag)) ||
			(strings.has_prefix(fi.name, "relaunch_ack_") && !strings.contains(fi.name, my_pid_tag)) ||
			(strings.has_prefix(fi.name, "relaunch_dop_warm_") && !strings.contains(fi.name, my_pid_tag)) ||
			(strings.has_prefix(fi.name, "relaunch_dop_snap_") && !strings.contains(fi.name, my_pid_tag)) ||
			(strings.has_prefix(fi.name, "relaunch_dop_ready_") && !strings.contains(fi.name, my_pid_tag)) ||
			(strings.has_prefix(fi.name, "relaunch_") && strings.has_suffix(fi.name, ".log"))
		if is_stale_relaunch {
			_ = os.remove(fi.fullpath) // silently ignored if still locked by an exiting helper
		}
	}
}

relaunch_has_explicit_project_arg :: proc(args: []string) -> bool {
	for a, i in args {
		if a == "--project-hub" || a == "--no-project" || strings.has_prefix(a, "--project=") do return true
		if a == "--project" && i + 1 < len(args) && strings.trim_space(args[i + 1]) != "" do return true
	}
	if env_p, ok := os.lookup_env("HAATI_PROJECT", context.temp_allocator); ok && strings.trim_space(env_p) != "" {
		return true
	}
	return false
}

relaunch_is_project_rebuilt_env :: proc() -> bool {
	if v, ok := os.lookup_env("MH_PROJECT_REBUILT", context.temp_allocator); ok {
		return v == "1"
	}
	return false
}

relaunch_needs_project_rebuild :: proc(proj_dir: string) -> bool {
	if proj_dir == "" do return false
	compiled := strings.trim_space(registration.COMPILED_PROJECT_DIR)
	if !engine.project_dir_has_odin_code(proj_dir) {
		// Switching to a blank or .bodin-only project while another project's Odin scripts
		// are compiled into this binary must rebuild cleanly to unlink the old project code.
		return compiled != ""
	}
	if compiled == "" {
		return true
	}
	return !engine.paths_equal(compiled, proj_dir)
}

@(private = "file")
_relaunch_clean_env :: proc(drop_project: bool, drop_rebuilt: bool, allocator := context.temp_allocator) -> [dynamic]string {
	env := make([dynamic]string, allocator)
	cur, err := os.environ(allocator)
	if err != nil do return env
	for kv in cur {
		eq := strings.index_byte(kv, '=')
		key := kv[:eq] if eq >= 0 else kv
		if strings.equal_fold(key, "MH_RELAUNCH_PID") ||
		   strings.equal_fold(key, "MH_RELAUNCH_SEQ") ||
		   strings.equal_fold(key, "MH_SHM_NAME") ||
		   strings.equal_fold(key, "MH_SHM_HANDOFF") ||
		   strings.equal_fold(key, "MH_DOPPELGANGER") ||
		   strings.equal_fold(key, "MH_DOPPELGANGER_PARENT_PID") ||
		   strings.equal_fold(key, "MH_DOPPELGANGER_WARM_FILE") ||
		   strings.equal_fold(key, "MH_DOPPELGANGER_SNAP_FILE") ||
		   strings.equal_fold(key, "MH_DOPPELGANGER_READY_FILE") ||
		   strings.equal_fold(key, "HAATI_WOLF_GUARD_VAULT") ||
		   strings.equal_fold(key, "HAATI_WOLF_GUARD_EXIT_CODE") ||
		   strings.equal_fold(key, "HAATI_WD_COOLDOWN_EPOCH") ||
		   strings.equal_fold(key, "HAATI_WD_CRASH_STREAK") ||
		   strings.equal_fold(key, "HAATI_WD_SAFE_HUB") ||
		   (drop_project && strings.equal_fold(key, "HAATI_PROJECT")) ||
		   (drop_rebuilt && strings.equal_fold(key, "MH_PROJECT_REBUILT")) {
			continue
		}
		append(&env, kv)
	}
	pinned := engine.env_with_bundled_odin_root(env[:], allocator)
	out := make([dynamic]string, len(pinned), allocator)
	copy(out[:], pinned)
	return out
}

// Returns the precompiled `builds/tools/haati_cli[.exe]` when it exists and is
// strictly up-to-date with `tools/haati/*.odin` and `.odin-root`, avoiding an
// expensive `odin run tools/haati` compile on every F7 relaunch or Package build.
@(private = "package")
_cached_haati_cli :: proc(root: string, allocator := context.temp_allocator) -> (string, bool) {
	cli_name := "haati_cli.exe" when ODIN_OS == .Windows else "haati_cli"
	cli_path, jerr := filepath.join({root, "builds", "tools", cli_name}, allocator)
	if jerr != nil do return "", false
	cli_t, cerr := os.modification_time_by_path(cli_path)
	if cerr != nil do return "", false

	if stamp_path, serr := filepath.join({root, "builds", "tools", ".odin-root"}, context.temp_allocator); serr == nil {
		if stamp_t, sterr := os.modification_time_by_path(stamp_path); sterr == nil && time.diff(cli_t, stamp_t) > 0 {
			return "", false
		}
	}
	src_dir, derr := filepath.join({root, "tools", "haati"}, context.temp_allocator)
	if derr != nil do return "", false
	entries, rerr := os.read_all_directory_by_path(src_dir, context.temp_allocator)
	if rerr != nil do return "", false
	for fi in entries {
		if fi.type == .Directory || !strings.has_suffix(fi.name, ".odin") do continue
		if time.diff(cli_t, fi.modification_time) > 0 {
			return "", false
		}
	}
	return cli_path, true
}

@(private = "file")
_relaunch_spawn :: proc(extra_mh_args: []string, mark_project_rebuilt: bool, skip_shm_snapshot: bool = false, target_project: string = "") -> bool {
	if _relaunch.pending do return true
	root := _repo_root()
	mode := relaunch_mode()

	_sweep_stale_relaunch_bins(root)

	pid := os.get_pid()
	_relaunch_seq += 1
	shm_name := "" if skip_shm_snapshot else fmt.tprintf("Local\\Haati_SHM_%d_%d", pid, _relaunch_seq)
	builds_dir, _ := filepath.join({root, "builds"}, context.temp_allocator)
	_ = os.make_directory_all(builds_dir)
	// Per-PID + sequence marker prevents an aborted earlier compile from ever
	// triggering a ready-exit on a newer project switch sequence!
	marker, _ := filepath.join({builds_dir, fmt.tprintf("relaunch_ready_%d_%d", pid, _relaunch_seq)}, context.temp_allocator)
	if os.exists(marker) do _ = os.remove(marker)

	drop_proj := false
	for a in extra_mh_args {
		if a == "--no-project" || a == "--project-hub" || a == "--project" || strings.has_prefix(a, "--project=") {
			drop_proj = true
			break
		}
	}
	use_doppelganger := !skip_shm_snapshot &&
		!engine.is_project_hub_startup() &&
		!sim_is_active() &&
		editor_visuals.code_ide_settings.native_reload_mode == .Seamless_Doppelganger
	if use_doppelganger && !_relaunch_has_doppelganger_ram_headroom() {
		log.info("[relaunch] available RAM below 1.5 GB — falling back from Doppelganger to Low-Memory Sequential handoff")
		use_doppelganger = false
	}

	env := _relaunch_clean_env(drop_project = drop_proj, drop_rebuilt = true, allocator = context.temp_allocator)
	append(&env, fmt.tprintf("MH_RELAUNCH_PID=%d", pid))
	append(&env, fmt.tprintf("MH_RELAUNCH_SEQ=%d", _relaunch_seq))
	if !skip_shm_snapshot && shm_name != "" {
		append(&env, fmt.tprintf("MH_SHM_NAME=%s", shm_name))
	}
	if use_doppelganger {
		append(&env, "MH_DOPPELGANGER=2")
	}
	if mark_project_rebuilt {
		append(&env, "MH_PROJECT_REBUILT=1")
	}

	odin_exe := _odin_bin()
	log_path, _ := filepath.join({builds_dir, fmt.tprintf("relaunch_%d_%d.log", pid, _relaunch_seq)}, context.temp_allocator)
	ack_path, _ := filepath.join({builds_dir, fmt.tprintf("relaunch_ack_%d_%d", pid, _relaunch_seq)}, context.temp_allocator)
	dop_warm_path, _ := filepath.join({builds_dir, fmt.tprintf("relaunch_dop_warm_%d_%d", pid, _relaunch_seq)}, context.temp_allocator)
	dop_snap_path, _ := filepath.join({builds_dir, fmt.tprintf("relaunch_dop_snap_%d_%d", pid, _relaunch_seq)}, context.temp_allocator)
	dop_ready_path, _ := filepath.join({builds_dir, fmt.tprintf("relaunch_dop_ready_%d_%d", pid, _relaunch_seq)}, context.temp_allocator)
	if os.exists(ack_path) do _ = os.remove(ack_path)
	if os.exists(dop_warm_path) do _ = os.remove(dop_warm_path)
	if os.exists(dop_snap_path) do _ = os.remove(dop_snap_path)
	if os.exists(dop_ready_path) do _ = os.remove(dop_ready_path)

	cmd := make([dynamic]string, context.temp_allocator)
	if cached_cli, ok_cli := _cached_haati_cli(root, context.temp_allocator); ok_cli {
		append(&cmd, cached_cli, mode)
	} else {
		// Unique PID + sequence output path prevents MSVC `LNK1104` even if a prior relaunch
		// helper is still finishing its SHM handoff!
		mh_out := fmt.tprintf("-out:builds/mh_relaunch_%d_%d.exe", pid, _relaunch_seq) when ODIN_OS == .Windows else fmt.tprintf("-out:builds/mh_relaunch_%d_%d", pid, _relaunch_seq)
		append(&cmd, odin_exe, "run", "tools/haati", mh_out, "--", mode)
	}
	for a in extra_mh_args {
		if a != "" do append(&cmd, a)
	}

	process, started := engine.bg_process_start_to_file(
		root,
		cmd[:],
		env[:],
		log_path,
	)
	if !started {
		msg := fmt.tprintf("Cannot start `%s` (odin resolved as `%s`).", relaunch_command(), odin_exe)
		log.errorf("[relaunch] %s", msg)
		_relaunch_err_set(-1, msg, "")
		menu.show_console = true
		return false
	}
	_relaunch_err_clear()
	_relaunch = {
		pending           = true,
		skip_shm_snapshot = skip_shm_snapshot,
		doppelganger      = use_doppelganger,
		process           = process,
		marker            = strings.clone(marker),
		ack_file          = strings.clone(ack_path),
		dop_warm_file     = strings.clone(dop_warm_path),
		dop_snap_file     = strings.clone(dop_snap_path),
		dop_ready_file    = strings.clone(dop_ready_path),
		log_file          = strings.clone(log_path),
		repo_root         = strings.clone(root),
		shm_name          = strings.clone(shm_name),
		target_project    = target_project != "" ? strings.clone(target_project) : "",
	}
	mode_lbl := "Seamless Doppelganger" if use_doppelganger else "Low-Memory Sequential"
	log.infof("[relaunch] building silently (%s) with `%s`", mode_lbl, relaunch_command())
	return true
}

@(private = "file")
_relaunch_start_self_confirmed :: proc() {
	if engine.is_project_hub_startup() {
		_ = _relaunch_spawn({"--project-hub"}, false)
	} else if proj := engine.active_project_root(); proj != "" {
		_ = _relaunch_spawn({fmt.tprintf("--project=%s", proj)}, false)
	} else {
		_ = _relaunch_spawn({"--no-project"}, false)
	}
}

@(private = "file")
_relaunch_abort_in_flight :: proc() {
	if !_relaunch.pending do return
	_relaunch.awaiting_dirty_confirm = false
	if _relaunch.dop_snap_file != "" && _relaunch.doppelganger {
		_ = os.write_entire_file(_relaunch.dop_snap_file, "cancel")
	}
	if _relaunch.marker != "" && os.exists(_relaunch.marker) {
		_ = os.remove(_relaunch.marker)
	}
	if _relaunch.ack_file != "" && os.exists(_relaunch.ack_file) {
		_ = os.remove(_relaunch.ack_file)
	}
	if _relaunch.dop_warm_file != "" && os.exists(_relaunch.dop_warm_file) {
		_ = os.remove(_relaunch.dop_warm_file)
	}
	if _relaunch.dop_ready_file != "" && os.exists(_relaunch.dop_ready_file) {
		_ = os.remove(_relaunch.dop_ready_file)
	}
	engine.bg_process_kill(&_relaunch.process)
	if _relaunch.log_file != "" && os.exists(_relaunch.log_file) {
		_ = os.remove(_relaunch.log_file)
	}
	_relaunch_clear()
}

@(private = "file")
_relaunch_start_pending_project_confirmed :: proc() {
	if _pending_rebuild_proj_len <= 0 do return
	target := strings.clone(string(_pending_rebuild_proj_buf[:_pending_rebuild_proj_len]), context.temp_allocator)
	_pending_rebuild_proj_len = 0
	_relaunch_abort_in_flight()
	if engine.project_dir_has_odin_code(target) {
		log.infof("[project] '%s' contains Odin scripts — compiling project package before switching...", target)
	} else {
		log.infof("[project] unlinking previous project Odin package before switching to '%s'...", target)
	}
	_ = relaunch_request_project(target, skip_shm_snapshot = true)
}

@(private = "file")
_relaunch_confirm_direct_switch :: proc() {
	_relaunch_abort_in_flight()
	_confirm_quit_action()
}

@(private = "file")
_relaunch_has_dirty_additive_scene :: proc() -> bool {
	if sm := engine.ctx_scene_manager(); sm != nil {
		act_sc := engine.sm_scene_get_active()
		for sc in sm.loaded[:sm.count] {
			if sc != nil && sc != act_sc && sc.dirty {
				return true
			}
		}
	}
	return false
}

relaunch_request :: proc() {
	if relaunch_pending() do return
	// Seamless SHM Relaunch bridges the active scene in RAM with zero disk writes — only
	// prompt about scenes when Play Mode is active or a non-active additive scene is dirty.
	include_scene := sim_is_active() || _relaunch_has_dirty_additive_scene()
	if !engine.is_project_hub_startup() && _editor_prompt_unsaved_before_action("relaunching the editor", _relaunch_start_self_confirmed, "Save All & Relaunch", "Discard & Relaunch", include_scene = include_scene) {
		return
	}
	_relaunch_start_self_confirmed()
}

relaunch_request_project :: proc(project_dir: string, skip_shm_snapshot: bool = false) -> bool {
	if project_dir == "" do return false
	return _relaunch_spawn({fmt.tprintf("--project=%s", project_dir)}, true, skip_shm_snapshot, target_project = project_dir)
}

open_or_switch_project :: proc(project_dir: string) -> (ok: bool, err_msg: string) {
	if project_dir == "" {
		return false, "Select or enter a project folder path first."
	}
	abs_dir, aerr := filepath.abs(project_dir, context.temp_allocator)
	if aerr != nil || abs_dir == "" {
		abs_dir = project_dir
	}
	norm, _ := strings.replace_all(abs_dir, "\\", "/", context.temp_allocator)
	norm = strings.trim_right(norm, "/")
	if !os.exists(norm) || !os.is_dir(norm) {
		return false, fmt.tprintf("Folder does not exist: %s", norm)
	}
	if engine.path_overlaps_engine_root(norm) {
		return false, "Project folder cannot be inside, equal to, or an ancestor of the Haati Engine folder."
	}

	if relaunch_needs_project_rebuild(norm) {
		if len(norm) >= len(_pending_rebuild_proj_buf) {
			return false, "Project path is too long."
		}
		_pending_rebuild_proj_len = copy(_pending_rebuild_proj_buf[:], norm)
		if !engine.is_project_hub_startup() && _editor_prompt_unsaved_before_action("switching projects", _relaunch_start_pending_project_confirmed, "Save All & Switch", "Discard & Switch") {
			return true, ""
		}
		_relaunch_start_pending_project_confirmed()
		if !relaunch_pending() {
			hl := _relaunch_err.head_len > 0 ? strings.clone(string(_relaunch_err.headline[:_relaunch_err.head_len]), context.temp_allocator) : "Failed to start compiler process for project rebuild."
			return false, hl
		}
		return true, ""
	}

	if len(norm) >= len(_pending_direct_switch_buf) {
		return false, "Project path is too long."
	}
	_pending_direct_switch_len = copy(_pending_direct_switch_buf[:], norm)
	if !engine.is_project_hub_startup() && _editor_prompt_unsaved_before_action("switching projects", _relaunch_confirm_direct_switch, "Save All & Switch", "Discard & Switch") {
		return true, ""
	}
	_relaunch_confirm_direct_switch()
	return true, ""
}

relaunch_boot_to_project_hub :: proc() {
	_pending_hub_switch = true
	_pending_direct_switch_len = 0
	if !engine.is_project_hub_startup() && _editor_prompt_unsaved_before_action("returning to Project Hub", _relaunch_confirm_direct_switch, "Save All & Continue", "Discard & Continue") {
		return
	}
	_relaunch_confirm_direct_switch()
}

relaunch_cancel_pending_switch :: proc() {
	_pending_hub_switch = false
	_pending_direct_switch_len = 0
	_pending_rebuild_proj_len = 0
	if _relaunch.awaiting_dirty_confirm {
		_relaunch.awaiting_dirty_confirm = false
		if _relaunch.dop_snap_file != "" && _relaunch.doppelganger {
			_ = os.write_entire_file(_relaunch.dop_snap_file, "cancel")
		}
		if _relaunch.marker != "" && os.exists(_relaunch.marker) {
			_ = os.remove(_relaunch.marker)
		}
		if _relaunch.ack_file != "" && os.exists(_relaunch.ack_file) {
			_ = os.remove(_relaunch.ack_file)
		}
		// Give the waiting `haati` helper a moment to see marker deletion and clean up its staged binary,
		// then terminate the entire process tree if still alive so it can never spawn a duplicate editor.
		if exited, _ := engine.bg_process_wait(&_relaunch.process, 400); !exited {
			engine.bg_process_kill(&_relaunch.process)
		}
		_relaunch_clear()
	}
}

relaunch_execute_pending_direct_switch :: proc() {
	if _pending_hub_switch {
		_pending_hub_switch = false
		exe_path, eerr := os.get_executable_path(context.temp_allocator)
		if eerr != nil || exe_path == "" do return
		env := _relaunch_clean_env(drop_project = true, drop_rebuilt = true, allocator = context.temp_allocator)
		root := _repo_root()
		work_dir := root != "" ? root : filepath.dir(exe_path)
		if !engine.bg_process_spawn_detached(work_dir, {exe_path, "--project-hub"}, env[:]) {
			fmt.eprintfln("[project] failed to launch Project Hub")
			return
		}
		return
	}
	if _pending_direct_switch_len <= 0 do return
	target_dir := string(_pending_direct_switch_buf[:_pending_direct_switch_len])
	disp := engine.project_read_display_name(target_dir, context.temp_allocator)
	_ = engine.launcher_record_open_project(target_dir, disp)
	exe_path, eerr := os.get_executable_path(context.temp_allocator)
	if eerr != nil || exe_path == "" {
		_pending_direct_switch_len = 0
		return
	}
	env := _relaunch_clean_env(drop_project = true, drop_rebuilt = true, allocator = context.temp_allocator)
	root := _repo_root()
	work_dir := root != "" ? root : filepath.dir(exe_path)
	proj_flag := fmt.tprintf("--project=%s", target_dir)
	_pending_direct_switch_len = 0
	if !engine.bg_process_spawn_detached(work_dir, {exe_path, proj_flag}, env[:]) {
		fmt.eprintfln("[project] failed to launch replacement editor for %q", target_dir)
		return
	}
}

relaunch_shutdown :: proc() {
	if _relaunch.pending {
		if !_relaunch_exiting_for_rebuild {
			_relaunch_abort_in_flight()
		} else {
			_relaunch_clear()
		}
	}
	_relaunch_err_clear()
}

@(private = "file")
_relaunch_confirm_doppelganger_dirty_cb :: proc() {
	if !_relaunch.pending do return
	_relaunch.awaiting_dirty_confirm = false
	_relaunch.dirty_confirmed = true
}

@(private = "file")
_relaunch_finish_doppelganger_snap :: proc() {
	if !_relaunch.pending do return
	_relaunch.awaiting_dirty_confirm = false
	if _relaunch.target_project != "" {
		disp := engine.project_read_display_name(_relaunch.target_project, context.temp_allocator)
		_ = engine.launcher_record_open_project(_relaunch.target_project, disp)
	}
	// Pre-Warm-Then-Snap: the hidden Doppelganger child is ALREADY past SDL3/Vulkan/Fonts/AssetDB!
	// Capture fresh-to-the-millisecond geometry, tabs, settings, imgui.ini, and RAM SHM snapshot
	// with 0 ms bridge wait (this editor stays alive holding the SHM handle until child signals ready).
	save_editor_settings()
	settings_save_all()
	_save_user_settings()
	engine.async_io_flush()
	if io := im.GetIO(); io != nil && io.IniFilename != nil {
		im.SaveIniSettingsToDisk(io.IniFilename)
	}
	snap_payload := "none"
	if !_relaunch.skip_shm_snapshot && _relaunch.shm_name != "" && !sim_is_active() {
		scene_2d_stop_previews()
		if _relaunch_capture_to_shm(_relaunch.shm_name, wait_for_bridge = false) {
			snap_payload = _relaunch.shm_name
		}
	}
	if _relaunch.dop_warm_file != "" && os.exists(_relaunch.dop_warm_file) {
		_ = os.remove(_relaunch.dop_warm_file)
	}
	if _relaunch.dop_snap_file != "" {
		_ = os.write_entire_file(_relaunch.dop_snap_file, snap_payload)
	}
	_relaunch.awaiting_doppelganger_warm = false
	_relaunch.awaiting_doppelganger = true
	_relaunch.dop_wait_start = time.tick_now()
	log.info("[relaunch] Doppelganger pre-warmed — delivered live RAM snapshot for instant Frame #1 swap")
}

@(private = "file")
_relaunch_consume_dop_ready_if_present :: proc() -> bool {
	if _relaunch.dop_ready_file == "" || !os.exists(_relaunch.dop_ready_file) do return false
	status_bytes, _ := os.read_entire_file(_relaunch.dop_ready_file, context.temp_allocator)
	status := strings.trim_space(string(status_bytes))
	_ = os.remove(_relaunch.dop_ready_file)
	if strings.has_prefix(status, "failed") {
		msg := "Doppelganger replacement failed during startup; kept current editor open."
		if status == "failed:child_exited" {
			msg = "Doppelganger replacement exited unexpectedly during startup (check logs/crash_last.log); kept current editor open."
		} else if status == "failed:spawn" {
			msg = "Could not spawn Doppelganger replacement executable; kept current editor open."
		}
		log.errorf("[relaunch] %s (%s)", msg, status)
		_relaunch_err_set(-1, msg, "")
		_relaunch_clear()
		return true
	}
	// Replacement window is already shown at the exact pixel rect with Frame #1 restored!
	// Exit immediately without re-saving settings so we never clobber the live replacement.
	if _relaunch.marker != "" && os.exists(_relaunch.marker) do _ = os.remove(_relaunch.marker)
	if _relaunch.dop_warm_file != "" && os.exists(_relaunch.dop_warm_file) do _ = os.remove(_relaunch.dop_warm_file)
	if _relaunch.dop_snap_file != "" && os.exists(_relaunch.dop_snap_file) do _ = os.remove(_relaunch.dop_snap_file)
	_relaunch_exiting_for_rebuild = true
	_relaunch_skip_exit_save = true
	_relaunch_clear()
	wolf_guard_notify_clean_exit()
	menu.quit_requested = true
	return true
}

@(private = "file")
_relaunch_finish_ready_exit :: proc() {
	if !_relaunch.pending do return
	_relaunch.awaiting_dirty_confirm = false
	// Persist `last_project_path` ONLY once the project's script build actually succeeded,
	// so failed opens never trap subsequent launches in a broken auto-rebuild loop.
	if _relaunch.target_project != "" {
		disp := engine.project_read_display_name(_relaunch.target_project, context.temp_allocator)
		_ = engine.launcher_record_open_project(_relaunch.target_project, disp)
	}
	if !engine.is_project_hub_startup() {
		save_editor_settings()
		settings_save_all()
		_save_user_settings()
		engine.async_io_flush()
	}
	if !_relaunch.skip_shm_snapshot && _relaunch.shm_name != "" && !sim_is_active() {
		scene_2d_stop_previews()
		_ = _relaunch_capture_to_shm(_relaunch.shm_name, wait_for_bridge = true)
		log.infof("[relaunch] build ready, restarting (RAM snapshot bridged)")
	} else {
		log.infof("[relaunch] build ready, restarting")
	}
	// Write explicit commit ACK right before exiting so an orphaned helper can NEVER
	// ghost-respawn an editor on normal Quit, Crash, Hub switch, or Direct Project switch.
	if _relaunch.ack_file != "" {
		_ = os.write_entire_file(_relaunch.ack_file, "ack")
	}
	_relaunch_exiting_for_rebuild = true
	_relaunch_clear()
	wolf_guard_notify_clean_exit()
	menu.quit_requested = true
}

// Once per frame. Quits when the replacement is built, or drops the request
// when the build fails.
relaunch_tick :: proc() {
	if !_relaunch.pending do return

	if _relaunch.awaiting_doppelganger {
		if _relaunch_consume_dop_ready_if_present() do return
		if time.tick_since(_relaunch.dop_wait_start) > 20 * time.Second {
			log.error("[relaunch] Doppelganger Frame #1 handoff timed out after 20s — keeping current editor alive")
			_relaunch_err_set(-1, "Doppelganger timed out during Frame #1 swap; kept current editor open.", "")
			_relaunch_clear()
			return
		}
		return
	}

	if _relaunch.awaiting_doppelganger_warm {
		if _relaunch_consume_dop_ready_if_present() do return
		if _relaunch.awaiting_dirty_confirm do return
		if _relaunch.dop_warm_file != "" && os.exists(_relaunch.dop_warm_file) {
			if !_relaunch.dirty_confirmed {
				has_dirty_additive := _relaunch_has_dirty_additive_scene()
				include_scene := _relaunch.skip_shm_snapshot || _relaunch.shm_name == "" || sim_is_active() || has_dirty_additive
				if _editor_prompt_unsaved_before_action("completing the editor relaunch", _relaunch_confirm_doppelganger_dirty_cb, "Save All & Relaunch", "Discard & Relaunch", include_scene = include_scene) {
					_relaunch.awaiting_dirty_confirm = true
					return
				}
			}
			_relaunch_finish_doppelganger_snap()
			return
		}
		if time.tick_since(_relaunch.dop_wait_start) > 25 * time.Second {
			log.error("[relaunch] Doppelganger pre-warm timed out after 25s — keeping current editor alive")
			if _relaunch.dop_snap_file != "" {
				_ = os.write_entire_file(_relaunch.dop_snap_file, "cancel")
			}
			_relaunch_err_set(-1, "Doppelganger timed out during pre-warm; kept current editor open.", "")
			_relaunch_clear()
			return
		}
		return
	}

	if os.exists(_relaunch.marker) {
		if _relaunch.doppelganger && !engine.is_project_hub_startup() {
			// Child is already spawned and pre-warming in parallel! Show any unsaved-files
			// dialog right away so cold GPU/Font init overlaps the user's click!
			_relaunch.awaiting_doppelganger_warm = true
			_relaunch.dop_wait_start = time.tick_now()
			has_dirty_additive := _relaunch_has_dirty_additive_scene()
			include_scene := _relaunch.skip_shm_snapshot || _relaunch.shm_name == "" || sim_is_active() || has_dirty_additive
			if _editor_prompt_unsaved_before_action("completing the editor relaunch", _relaunch_confirm_doppelganger_dirty_cb, "Save All & Relaunch", "Discard & Relaunch", include_scene = include_scene) {
				_relaunch.awaiting_dirty_confirm = true
			}
			return
		}
		if _relaunch.awaiting_dirty_confirm do return
		// Prompt if any unsaved surface, an unbridged Scene, or any dirty additive scene (SHM bridges active scene only) was modified.
		has_dirty_additive := _relaunch_has_dirty_additive_scene()
		include_scene := _relaunch.skip_shm_snapshot || _relaunch.shm_name == "" || sim_is_active() || has_dirty_additive
		if _editor_prompt_unsaved_before_action("completing the editor relaunch", _relaunch_finish_ready_exit, "Save All & Relaunch", "Discard & Relaunch", include_scene = include_scene) {
			_relaunch.awaiting_dirty_confirm = true
			return
		}
		_relaunch_finish_ready_exit()
		return
	}

	// A finished mh with no marker means the build failed (a success only
	// exits after this editor is gone).
	exited, exit_code := engine.bg_process_poll(&_relaunch.process)
	if exited {
		detail := ""
		if _relaunch.log_file != "" {
			if raw, rerr := os.read_entire_file(_relaunch.log_file, context.temp_allocator); rerr == nil {
				detail = strings.trim_space(string(raw))
			}
			_ = os.remove(_relaunch.log_file)
		}
		if detail != "" {
			first_err := detail
			for ln in strings.split_lines(detail, context.temp_allocator) {
				tl := strings.trim_space(ln)
				if tl == "" || strings.has_prefix(tl, "timing:") do continue
				first_err = tl
				break
			}
			log.errorf("[relaunch] build failed (haati exit %d): %s\n%s", exit_code, first_err, detail)
			_relaunch_err_set(exit_code, first_err, detail)
		} else {
			log.errorf("[relaunch] build failed (haati exit %d), editor keeps running", exit_code)
			_relaunch_err_set(exit_code, "Relaunch compiler exited with errors (check Console).", "")
		}
		menu.show_console = true
		_relaunch_clear()
	}
}

@(private = "file")
_relaunch_clear :: proc() {
	engine.bg_process_detach(&_relaunch.process)
	delete(_relaunch.marker)
	delete(_relaunch.ack_file)
	delete(_relaunch.dop_warm_file)
	delete(_relaunch.dop_snap_file)
	delete(_relaunch.dop_ready_file)
	delete(_relaunch.log_file)
	delete(_relaunch.repo_root)
	delete(_relaunch.shm_name)
	delete(_relaunch.target_project)
	_relaunch = {}
}

// Serializes the active authored scene, 3D camera, and selection directly into an OS
// shared-memory section (`CreateFileMappingW`) with 0 disk writes, and waits briefly
// Captures current camera, unsaved active scene bytes, and `Local_ID` selection for zero-disk RAM handoff/vaults.
relaunch_capture_snapshot :: proc(allocator := context.temp_allocator) -> (snap: engine.Relaunch_SHM_Snapshot, ok: bool) {
	lids := make([dynamic]u64, allocator)
	if w := engine.ctx_world(); w != nil {
		for tH in sel_scene_inspected() {
			if t := engine.pool_get(&w.transforms, engine.Handle(tH)); t != nil && t.local_id != 0 {
				append(&lids, u64(t.local_id))
			}
		}
	}

	scene_bytes: []byte
	has_bytes := false
	scene_dirty := false
	scene_path := ""
	scene_guid: [16]u8 = {}

	if !sim_is_active() {
		if active_sc := engine.sm_scene_get_active(); active_sc != nil {
			scene_dirty = active_sc.dirty
			if active_sc.path != "" {
				scene_path = strings.clone(active_sc.path, allocator)
				if g, gok := engine.asset_db_get_guid(active_sc.path); gok {
					scene_guid = ([16]u8)(g)
				}
			}
			if raw, sok := engine.scene_serialize(active_sc); sok {
				if len(raw) > 0 {
					scene_bytes = make([]byte, len(raw), allocator)
					copy(scene_bytes, raw)
				}
				delete(raw)
				has_bytes = true
			}
		}
	}

	snap = engine.Relaunch_SHM_Snapshot{
		has_scene_bytes = has_bytes,
		scene_dirty     = scene_dirty,
		cam_pos         = scene_cam_pos,
		cam_yaw         = scene_cam_yaw,
		cam_pitch       = scene_cam_pitch,
		cam_dist        = scene_cam_dist,
		cam_target      = scene_cam_target,
		cam_ortho       = scene_cam_ortho,
		cam_2d_mode     = scene_2d_mode,
		scene_guid      = scene_guid,
		selected_lids   = lids[:],
		scene_path      = scene_path,
		scene_bytes     = scene_bytes,
	}
	return snap, true
}

// Applies a captured camera + scene bytes + selection snapshot back into the live editor.
// Returns `true` when scene restoration succeeded (or no scene bytes were requested).
relaunch_apply_snapshot :: proc(snap: ^engine.Relaunch_SHM_Snapshot) -> bool {
	if snap == nil do return false

	// 1. Restore 3D / 2D Scene Camera state
	scene_cam_pos     = snap.cam_pos
	scene_cam_yaw     = snap.cam_yaw
	scene_cam_pitch   = snap.cam_pitch
	scene_cam_dist    = snap.cam_dist
	scene_cam_target  = snap.cam_target
	_fly_yaw_target   = snap.cam_yaw
	_fly_pitch_target = snap.cam_pitch
	scene_cam_ortho   = snap.cam_ortho
	scene_2d_mode     = snap.cam_2d_mode

	// 2. Restore live unsaved active scene bytes + `Local_ID` selection
	var_sc: ^engine.Scene = engine.sm_scene_get_active()
	if snap.has_scene_bytes && len(snap.scene_bytes) > 0 {
		target_sc: ^engine.Scene = nil
		guid := engine.Asset_GUID(snap.scene_guid)
		if guid == {} && snap.scene_path != "" {
			if g_found, g_ok := engine.asset_db_lookup_guid_any(snap.scene_path); g_ok && g_found != {} {
				guid = g_found
			}
		}
		if guid != {} {
			target_sc = engine.sm_scene_find_by_guid(guid)
		}
		if target_sc == nil && snap.scene_path != "" {
			if sm := engine.ctx_scene_manager(); sm != nil {
				for i in 0 ..< sm.count {
					sc := sm.loaded[i]
					if sc != nil && sc.path == snap.scene_path {
						target_sc = sc
						break
					}
				}
			}
		}
		if target_sc == nil {
			target_sc = engine.sm_scene_get_active()
		}

		if target_sc != nil {
			if engine.wg_snapshot_is_v4_bytes(snap.scene_bytes) {
				var_sc = engine.wg_snapshot_reload_in_place(target_sc, snap.scene_bytes, guid, snap.scene_path)
			} else {
				var_sc = engine.scene_reload_in_place_bytes(target_sc, snap.scene_bytes, guid, snap.scene_path)
			}
		} else {
			if engine.wg_snapshot_is_v4_bytes(snap.scene_bytes) {
				var_sc = engine.wg_snapshot_load_single(snap.scene_bytes, guid, snap.scene_path)
			} else {
				var_sc = engine.scene_load_single_bytes(snap.scene_bytes, guid, snap.scene_path)
			}
		}
		if var_sc != nil {
			var_sc.dirty = snap.scene_dirty
		}
	} else if snap.scene_path != "" {
		if var_sc == nil || var_sc.path != snap.scene_path {
			if var_sc != nil {
				var_sc = engine.scene_reload_in_place_path(var_sc, snap.scene_path)
			} else {
				var_sc = engine.scene_load_single_path(snap.scene_path)
			}
		}
	}

	if var_sc != nil && len(snap.selected_lids) > 0 {
		handles := make([dynamic]engine.Transform_Handle, context.temp_allocator)
		for lid in snap.selected_lids {
			if h, hok := engine.bimap_get(&var_sc.local_ids, engine.Local_ID(lid)); hok {
				append(&handles, engine.Transform_Handle(h))
			} else if th, tok := engine.scene_find_selectable_transform_local_id(var_sc, engine.Local_ID(lid)); tok {
				append(&handles, th)
			}
		}
		if len(handles) > 0 {
			sel_scene_set(handles[:])
		}
	}
	if snap.has_scene_bytes && len(snap.scene_bytes) > 0 {
		return var_sc != nil
	}
	return true
}

// Serializes live scene, camera, and selection into OS shared memory.
// Sequential relaunch waits for `haati_cli` to pin the handle before exiting;
// Doppelganger keeps this editor alive until `"ready"`, skipping the bridge wait (0 ms stall).
@(private = "file")
_relaunch_capture_to_shm :: proc(shm_name: string, wait_for_bridge: bool = true) -> bool {
	if shm_name == "" do return false
	if _relaunch_shm_out_handle != nil {
		engine.relaunch_shm_close(_relaunch_shm_out_handle)
		_relaunch_shm_out_handle = nil
	}

	snap, snap_ok := relaunch_capture_snapshot(context.temp_allocator)
	if !snap_ok do return false

	if h, ok := engine.relaunch_shm_create(shm_name, snap); ok {
		_relaunch_shm_out_handle = h
		if wait_for_bridge {
			_ = engine.relaunch_shm_wait_bridged(h, 3000)
		}
		return true
	}
	return false
}

// Marks SHM restore complete when no RAM snapshot is pending (e.g., Doppelganger `"none"` snap).
relaunch_shm_mark_restored :: proc() {
	_relaunch_shm_restore_checked = true
}

// Reads either an explicit SHM section name (from Pre-Warm-Then-Snap Doppelganger) or
// `MH_SHM_HANDOFF` ONCE early at boot so the active scene is loaded directly from RAM
// without double-loading the stale `.scene` from disk first.
relaunch_shm_read_pending :: proc(explicit_shm_name: string = "", allocator := context.allocator) -> (snap: engine.Relaunch_SHM_Snapshot, ok: bool) {
	if _relaunch_shm_restore_checked do return {}, false
	name := strings.trim_space(explicit_shm_name)
	if name == "" {
		env_name, found := os.lookup_env("MH_SHM_HANDOFF", context.temp_allocator)
		if !found do return {}, false
		name = strings.trim_space(env_name)
	}
	if name == "" || name == "none" do return {}, false
	_relaunch_shm_restore_checked = true
	return engine.relaunch_shm_read(name, allocator)
}

// Fallback SHM restore when early boot read did not consume `MH_SHM_HANDOFF`.
relaunch_shm_tick_restore :: proc(frames_presented: int) {
	if _relaunch_shm_restore_checked do return
	if frames_presented < 4 || len(_pending_scene_loads) > 0 do return
	_relaunch_shm_restore_checked = true

	handoff_name, found := os.lookup_env("MH_SHM_HANDOFF", context.temp_allocator)
	if !found || handoff_name == "" do return

	snap, ok := engine.relaunch_shm_read(handoff_name)
	if !ok do return
	defer engine.relaunch_shm_snapshot_destroy(&snap)

	_ = relaunch_apply_snapshot(&snap)

	log.infof("[relaunch] Restored live scene (%d bytes), 3D camera, and %d selected item(s) from OS RAM", len(snap.scene_bytes), len(snap.selected_lids))
}

relaunch_shm_cleanup :: proc() {
	if _relaunch_shm_out_handle != nil {
		engine.relaunch_shm_close(_relaunch_shm_out_handle)
		_relaunch_shm_out_handle = nil
	}
}

@(menu_item={path="File/Relaunch", order=9, shortcut=""})
file_relaunch_menu :: proc() { relaunch_request() }

// Top-center non-blocking status banner while a background native rebuild (`F7` / Relaunch) is in flight,
// so the editor never appears to abruptly vanish/restart without warning.
relaunch_draw_status_banner :: proc() {
	if !_relaunch.pending || _relaunch_exiting_for_rebuild || engine.is_project_hub_startup() do return

	if vp := im.GetMainViewport(); vp != nil {
		im.SetNextWindowViewport(vp.ID_)
		im.SetNextWindowPos({vp.WorkPos.x + vp.WorkSize.x * 0.5, vp.WorkPos.y + 42.0}, .Always, {0.5, 0.0})
	}

	p := thm.palette()
	im.PushStyleColorImVec4(.WindowBg, p.bg_elevated)
	im.PushStyleColorImVec4(.Border, thm.with_alpha(p.accent, 0.85))
	im.PushStyleVar(.WindowRounding, 8.0)
	im.PushStyleVar(.WindowBorderSize, 1.5)
	im.PushStyleVarImVec2(.WindowPadding, im.Vec2{14, 8})
	defer {
		im.PopStyleVar(3)
		im.PopStyleColor(2)
	}

	flags := im.WindowFlags{.NoTitleBar, .NoResize, .NoScrollbar, .NoCollapse, .AlwaysAutoResize, .NoSavedSettings, .NoFocusOnAppearing, .NoNavInputs, .NoNavFocus, .NoDocking}
	if im.Begin("##relaunch_progress_banner", nil, flags) {
		if _relaunch.awaiting_doppelganger {
			widgets.text_coloredf(p.accent, "%s Swapping to Seamless Doppelganger on Frame #1...", icons.ICON_MD_SYNC)
		} else if _relaunch.awaiting_doppelganger_warm {
			widgets.text_coloredf(p.accent, "%s Pre-warming Seamless Doppelganger in background — keep editing!", icons.ICON_MD_SYNC)
			im.SameLine(0, 10)
			if im.SmallButton("Cancel##rl_cancel_warm") {
				_relaunch_abort_in_flight()
				log.info("[relaunch] Doppelganger pre-warm cancelled by user")
			}
		} else {
			widgets.text_coloredf(p.accent, "%s Rebuilding Haati.exe in background — editor will restart cleanly when done", icons.ICON_MD_SYNC)
			im.SameLine(0, 10)
			if im.SmallButton("Cancel Rebuild##rl_cancel_bg") {
				_relaunch_abort_in_flight()
				log.info("[relaunch] background rebuild cancelled by user")
			}
		}
	}
	im.End()
}

// Top-center non-intrusive diagnostic banner when a silent Relaunch build fails to compile.
relaunch_draw_error_banner :: proc() {
	if !_relaunch_err.visible do return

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
	if im.Begin("##relaunch_err_banner", nil, flags) {
		widgets.text_coloredf(p.status_error, "%s Relaunch Build Failed (haati exit %d)", icons.ICON_MD_ERROR, _relaunch_err.exit_code)
		head := _relaunch_err.head_len > 0 ? string(_relaunch_err.headline[:_relaunch_err.head_len]) : "Compilation failed."
		widgets.textf("%s", head)

		im.Spacing()
		if engine.is_project_hub_startup() {
			if _relaunch_err.full_log != "" {
				if im.Button(fmt.ctprintf("%s Copy Error Log", icons.ICON_MD_CONTENT_COPY)) {
					im.SetClipboardText(strings.clone_to_cstring(_relaunch_err.full_log, context.temp_allocator))
				}
				im.SameLine(0, 8)
			}
			if im.Button("Dismiss##rl_err_dismiss") {
				_relaunch_err_clear()
			}
		} else {
			if im.Button(fmt.ctprintf("%s Open Console", icons.ICON_MD_TERMINAL)) {
				menu.show_console = true
			}
			if _relaunch_err.err_file != "" {
				im.SameLine(0, 8)
				if im.Button(fmt.ctprintf("%s Jump to Problem", icons.ICON_MD_CODE)) {
					cs.open_file_in_studio(_relaunch_err.err_file, _relaunch_err.err_line)
					wnd.open("odin_micro_studio")
				}
			}
			im.SameLine(0, 8)
			if im.Button(fmt.ctprintf("%s Retry Relaunch", icons.ICON_MD_REFRESH)) {
				relaunch_request()
			}
			im.SameLine(0, 8)
			if im.Button("Dismiss##rl_err_dismiss") {
				_relaunch_err_clear()
			}
		}
	}
	im.End()
}
