package haati_tool

// Building and running the editor, the game, the tests and the MCP shim.

import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strconv"
import "core:strings"
import "core:time"

EDITOR_BIN :: "builds/Haati" + EXE
ROOT_LAUNCHER_BIN :: "Haati_Editor" + EXE
MCP_BIN :: "builds/mcp_shim" + EXE
OVERWATCH_BIN :: "builds/Haati_Overwatch" + EXE
HAATI_CLI_BIN :: TOOLS_DIR + "/haati_cli" + EXE
WIN_ICON_RC :: "haati/editor/haati.rc"
WIN_ICON_RES :: "haati/editor/haati.res"
WIN_ICON_ICO :: "haati/editor/haati.ico"

// Returns `-resource:<path>` for Windows PE icon embedding, preferring the
// precompiled `.res` file so Odin skips spawning `rc.exe` on incremental builds
// AND succeeds on fresh `git clone` checkouts (equal mtimes) or hosts without
// `rc.exe` on PATH. Only falls back to compiling `.rc` when a resource compiler
// is actually available AND `.rc`/`.ico` is strictly newer than `.res`.
@(private = "file")
_win_icon_resource_arg :: proc() -> string {
	when ODIN_OS == .Windows {
		if os.exists(WIN_ICON_RES) {
			rc_stale := (os.exists(WIN_ICON_RC) && newer_than(WIN_ICON_RC, WIN_ICON_RES)) ||
				(os.exists(WIN_ICON_ICO) && newer_than(WIN_ICON_ICO, WIN_ICON_RES))
			if rc_stale && os.exists(WIN_ICON_RC) {
				if _, _, has_rc := _find_windows_rc_compiler(); has_rc {
					return fmt.tprintf("-resource:%s", WIN_ICON_RC)
				}
			}
			return fmt.tprintf("-resource:%s", WIN_ICON_RES)
		}
		if os.exists(WIN_ICON_RC) {
			if _, _, has_rc := _find_windows_rc_compiler(); has_rc {
				return fmt.tprintf("-resource:%s", WIN_ICON_RC)
			}
		}
	}
	return ""
}

// Refreshes the cached `builds/tools/haati_cli[.exe]` helper used by F7
// relaunch so in-editor hot-reloads skip recompiling `tools/haati` on every press.
// Skipped cleanly when `haati_cli` itself is the running process (write-locked).
build_haati_cli :: proc() -> bool {
	if file_is_write_locked(HAATI_CLI_BIN) do return true
	_, ok := tool_bin("haati_cli", "tools/haati", nil)
	return ok
}

// Drops stale package-generator imports from `package_gens_generated.odin`
// before prebuild compiles (folded directly in-process — no separate tool exe).
@(private = "file")
_prune_package_gens :: proc() -> bool {
	GENS_FILE :: "haati/prebuild/package_gens_generated.odin"
	PREFIX_HAATI :: "import _ \"haati:"
	PREFIX_LEGACY :: "import _ \"moonhug:"
	data, rerr := os.read_entire_file(GENS_FILE, context.temp_allocator)
	if rerr != nil do return true

	b := strings.builder_make(context.temp_allocator)
	changed := false
	rest := string(data)
	for line in strings.split_lines_iterator(&rest) {
		prefix := ""
		if strings.has_prefix(line, PREFIX_HAATI) {
			prefix = PREFIX_HAATI
		} else if strings.has_prefix(line, PREFIX_LEGACY) {
			prefix = PREFIX_LEGACY
		}
		if prefix != "" {
			rel := strings.trim_suffix(line[len(prefix):], "\"")
			path := strings.concatenate({"haati/", rel}, context.temp_allocator)
			if !dir_has_odin_files(path, depth = 4) {
				changed = true
				continue
			}
		}
		strings.write_string(&b, line)
		strings.write_string(&b, "\n")
	}
	if changed {
		if werr := os.write_entire_file(GENS_FILE, transmute([]byte)strings.to_string(b)); werr != nil {
			fmt.eprintfln("haati: failed to prune %s: %v", GENS_FILE, werr)
			return false
		}
	}
	return true
}

prebuild :: proc() -> bool {
	return prebuild_for_project(resolve_target_project_dir(g_cli_args))
}

prebuild_for_project :: proc(compiled_project_dir: string, force: bool = false) -> bool {
	_ = ensure_package_links()
	if !_prune_package_gens() do return false
	env := env_with_compiled_project(compiled_project_dir)
	gen_deps := package_gen_dirs()
	prebuild_deps := make([dynamic]string, 0, len(gen_deps) + 1, context.temp_allocator)
	append(&prebuild_deps, "haati/engine/catalog")
	append(&prebuild_deps, ..gen_deps)
	PREBUILD_STAMP :: TOOLS_DIR + "/prebuild_inputs.stamp"
	// Exit 2: the set of package generators changed and the prebuild rewrote
	// the file that imports them, so it is built again and run once more.
	for attempt in 0 ..< 2 {
		gen, gok := tool_bin_ex("prebuild", "haati/prebuild", prebuild_deps[:], attempt > 0, COLLECTION_HAATI, "-o:speed", "-use-separate-modules")
		if !gok do return false
		fp := _compute_prebuild_input_fingerprint(compiled_project_dir, gen)
		if attempt == 0 && !force &&
		   os.exists("haati/engine/registration/packages_generated.odin") &&
		   os.exists("haati/engine/registration/phases_generated.odin") &&
		   os.exists("haati/editor/plugin_types_generated.odin") &&
		   os.exists("haati/prebuild/package_gens_generated.odin") {
			if prev_fp, ferr := os.read_entire_file(PREBUILD_STAMP, context.temp_allocator); ferr == nil && string(prev_fp) == fp {
				return true
			}
		}
		code := run_env(env, gen)
		if code == 0 {
			_ = os.write_entire_file(PREBUILD_STAMP, transmute([]u8)fp)
			return true
		}
		if code == 2 && attempt == 0 do continue
		fmt.eprintfln("haati: prebuild failed (exit %d)", code)
		return false
	}
	return false
}

// Compiled shader blobs are committed, so this toolchain is optional and the
// step is skipped when it is absent (only authoring shaders needs it).
// Unchanged shaders are skipped too — see shaders_compile.
shaders_if_available :: proc() -> bool {
	if !have("glslc") || !have("spirv-cross") do return true
	return shaders_compile()
}

// Recompiles the tiny (~4 KB) embedded Odin `-o:speed` COFF stencil library for
// `haati/engine/hot_gas` ONLY when `stencils.odin` is newer than its compiled `.obj`.
ensure_hot_gas_stencils :: proc() -> bool {
	when ODIN_OS == .Windows && ODIN_ARCH == .amd64 {
		src :: "haati/engine/hot_gas/stencils/stencils.odin"
		out_dir :: "haati/engine/hot_gas/stencils/compiled"
		out_obj :: out_dir + "/stencils_windows_amd64.obj"
		if !os.exists(src) do return true
		if os.exists(out_obj) && newer_than(out_obj, src) do return true
		os.make_directory_all(out_dir)
		return step("hot_gas stencils", odin_bin(), "build", "haati/engine/hot_gas/stencils", "-no-entry-point", VET, "-build-mode:obj", "-o:speed", fmt.tprintf("-out:%s", out_obj))
	}
	return true
}

build_overwatch :: proc(allow_skip_if_locked: bool = false, force: bool = false) -> bool {
	os.make_directory_all("builds")
	if allow_skip_if_locked && file_is_write_locked(OVERWATCH_BIN) {
		fmt.printfln("haati: %s is currently active/recording — keeping live recorder binary", OVERWATCH_BIN)
		return true
	}
	when ODIN_OS != .Windows {
		if !ensure_odin_imgui_archive(false) do return false
	}
	stamp_file :: "builds/overwatch.srcstamp"
	deps := []string{"haati/engine/overwatch_ipc"}
	build_args := make([dynamic]string, 0, 10, context.temp_allocator)
	append(&build_args, IGNORE_ATTRS, COLLECTION_HAATI, VET, "-debug", "-o:minimal")
	when ODIN_OS == .Windows {
		append(&build_args, "-subsystem:windows")
		if res_arg := _win_icon_resource_arg(); res_arg != "" {
			append(&build_args, res_arg)
		}
	} else {
		if lf := host_extra_linker_flags(false); lf != "" {
			append(&build_args, lf)
		}
	}
	fp := _compute_tool_fingerprint("tools/overwatch", deps, build_args[:])
	stale := force
	bin_t, berr := os.modification_time_by_path(OVERWATCH_BIN)
	if !stale && berr != nil {
		stale = true
	} else if !stale {
		if stamp_t, serr := os.modification_time_by_path(ODIN_STAMP); serr != nil || time.diff(bin_t, stamp_t) > 0 {
			stale = true
		} else if prev_fp, ferr := os.read_entire_file(stamp_file, context.temp_allocator); ferr != nil || string(prev_fp) != fp {
			stale = true
		} else if _any_odin_newer("tools/overwatch", bin_t) || _any_odin_newer("haati/engine/overwatch_ipc", bin_t) {
			stale = true
		}
		when ODIN_OS == .Windows {
			if !stale && os.exists(WIN_ICON_RC) && !newer_than(OVERWATCH_BIN, WIN_ICON_RC) do stale = true
			if !stale && os.exists(WIN_ICON_ICO) && !newer_than(OVERWATCH_BIN, WIN_ICON_ICO) do stale = true
		}
	}
	if !stale do return true

	cmd := make([dynamic]string, 0, len(build_args) + 4, context.temp_allocator)
	append(&cmd, odin_bin(), "build", "tools/overwatch")
	append(&cmd, ..build_args[:])
	append(&cmd, fmt.tprintf("-out:%s", OVERWATCH_BIN))
	if !step("overwatch build", ..cmd[:]) do return false
	_ = os.write_entire_file(stamp_file, transmute([]u8)fp)
	adhoc_codesign_darwin(OVERWATCH_BIN)
	return true
}

cmd_overwatch :: proc(args: []string) -> int {
	if !build_overwatch(false, force = has_flag(args, "--force")) do return 1
	fmt.printfln("haati: built %s", OVERWATCH_BIN)
	return 0
}

// build_root_launcher builds the tiny zero-lock root `Haati.exe` forwarder
// that launches `builds/Haati.exe` with the repo root as working directory and exits immediately.
build_root_launcher :: proc() -> bool {
	srcs := [?]string{"tools/launcher/main_common.odin", "tools/launcher/main_windows.odin", "tools/launcher/main_unix.odin"}
	has_any := false
	srcs_fresh := true
	for s in srcs {
		if os.exists(s) {
			has_any = true
			if !newer_than(ROOT_LAUNCHER_BIN, s) do srcs_fresh = false
		}
	}
	if !has_any do return true
	ico_fresh := !os.exists("haati/editor/haati.ico") || newer_than(ROOT_LAUNCHER_BIN, "haati/editor/haati.ico")
	rc_fresh  := !os.exists(WIN_ICON_RC) || newer_than(ROOT_LAUNCHER_BIN, WIN_ICON_RC)
	if os.exists(ROOT_LAUNCHER_BIN) && srcs_fresh && ico_fresh && rc_fresh do return true
	if file_is_write_locked(ROOT_LAUNCHER_BIN) do return true

	cmd := make([dynamic]string, context.temp_allocator)
	append(&cmd, odin_bin(), "build", "tools/launcher", fmt.tprintf("-out:%s", ROOT_LAUNCHER_BIN), "-o:minimal")
	when ODIN_OS == .Windows {
		append(&cmd, "-subsystem:windows")
		if res_arg := _win_icon_resource_arg(); res_arg != "" {
			append(&cmd, res_arg)
		}
	}
	if !step("root launcher build", ..cmd[:]) do return false
	adhoc_codesign_darwin(ROOT_LAUNCHER_BIN)
	return true
}

// build_editor: generate, shaders, compile. `out` is named Haati so the OS
// displays Haati in window/process switchers.
// When `fast_relaunch` is true, skips rebuilding auxiliary tools (`Overwatch`, `mcp_shim`,
// root launcher, `haati_cli`). When `out_mount != nil`, ownership of the temporary
// compile mount is returned to the caller so Doppelganger can overlap unmount/prebuild
// restore with the child process's cold Vulkan/Font boot.
build_editor :: proc(
	debug: bool,
	out_bin: string = EDITOR_BIN,
	want_console: bool = false,
	args_for_project: []string = nil,
	fast_relaunch: bool = false,
	out_mount: ^Compile_Project_Mount = nil,
) -> bool {
	cli := args_for_project if len(args_for_project) > 0 else g_cli_args
	mount := mount_project_for_compile(cli)
	keep_mount := false
	defer if !keep_mount {
		unmount_project_for_compile(&mount)
	}
	if mount.failed do return false

	if !ensure_odin_imgui_archive(false) do return false
	if !ensure_hot_gas_stencils() do return false
	if !prebuild_for_project(mount.compiled_project_dir) do return false
	if !shaders_if_available() do return false
	if !fast_relaunch {
		if !build_overwatch(allow_skip_if_locked = true) do return false
		_ = build_mcp_shim(allow_skip_if_locked = true, quiet_stdout = false)
	}
	os.make_directory_all("builds")
	// Clean out any legacy DLL cartridge build directories/artifacts from older builds.
	for stale_dir in ([?]string{"builds/hot_cartridge_src", "builds/hot_units", "builds/sandbox_cartridge"}) {
		if os.is_dir(stale_dir) && _unlink_all_junctions_under(stale_dir) {
			_ = os.remove_all(stale_dir)
		}
	}
	for ext in ([?]string{".dll", ".pdb", ".lib", ".exp", ".rdi", ".dylib", ".so"}) {
		stale := fmt.tprintf("builds/hot_cartridge_latest%s", ext)
		if os.exists(stale) && !file_is_write_locked(stale) {
			_ = os.remove(stale)
		}
	}
	if !fast_relaunch || (ODIN_OS == .Windows && !os.exists("builds/SDL3.dll")) {
		sync_runtime_dlls("builds", false)
	}
	cmd := make([dynamic]string, context.temp_allocator)
	append(&cmd, odin_bin(), "build", "haati/editor", IGNORE_ATTRS, COLLECTION_HAATI)
	if mount.collection_flag != "" {
		append(&cmd, mount.collection_flag)
	}
	append(&cmd, VET)
	if debug do append(&cmd, "-debug")
	when ODIN_OS == .Windows {
		if !want_console {
			append(&cmd, "-subsystem:windows")
		}
		if res_arg := _win_icon_resource_arg(); res_arg != "" {
			append(&cmd, res_arg)
		}
	} else {
		_ = want_console
		if lf := host_extra_linker_flags(false); lf != "" {
			append(&cmd, lf)
		}
	}
	append(&cmd, fmt.tprintf("-out:%s", out_bin))
	if !step("editor build", ..cmd[:]) do return false
	adhoc_codesign_darwin(out_bin)
	if !fast_relaunch {
		_ = build_root_launcher()
		_ = build_haati_cli()
	}
	if out_mount != nil {
		out_mount^ = mount
		keep_mount = true
	}
	return true
}

// Build then run as a CHILD process, not `odin run`: `odin run` keeps the
// ~1GB compiler resident for the whole life of the editor just to wait on it.
cmd_run :: proc(args: []string) -> int {
	return launch_editor("run", !has_flag(args, "--release"))
}

cmd_debug :: proc(args: []string) -> int {
	return launch_editor("debug", true)
}

// The file that tells a running editor its replacement is built. Lives under
// builds/ so `mh clean` removes a stale one.
RELAUNCH_MARKER :: "builds/relaunch_ready"

// Build and launch the editor for `mode` ("run" or "debug"). The editor gets
// MH_LAUNCH=<mode> so its Relaunch button can rerun this exact command.
//
// Relaunch handshake (editor/relaunch.odin): the editor spawns `mh <mode>`
// with MH_RELAUNCH_PID set to its own pid and keeps running while the build
// goes. On Windows, a running .exe is locked by the OS against overwrite, so
// relaunch compiles to RELAUNCH_STAGE_BIN first. On a successful build this
// writes RELAUNCH_MARKER, waits for the old editor to exit, swaps the staged
// binary into EDITOR_BIN, removes the marker and launches the new one.
@(private = "package")
_env_key_matches :: proc(kv: string, keys: []string) -> bool {
	eq := strings.index_byte(kv, '=')
	if eq <= 0 do return false
	k := kv[:eq]
	for want in keys {
		if strings.equal_fold(k, want) do return true
	}
	return false
}

@(private = "file")
_build_relaunch_env_and_cmd :: proc(
	mode, bin, shm_name: string,
	pinned_shm: SHM_Pin,
	dop_ready_file: string = "",
	dop_warm_file: string = "",
	dop_snap_file: string = "",
	dop_parent_pid: int = 0,
) -> ([]string, []string) {
	env := make([dynamic]string, context.temp_allocator)
	no_proj_launch := has_flag(g_cli_args, "--project-hub") || has_flag(g_cli_args, "--no-project")
	proj_arg := flag_value(g_cli_args, "--project")
	drop_proj_env := no_proj_launch || proj_arg != ""
	strip_keys := [?]string{
		"MH_RELAUNCH_PID", "MH_RELAUNCH_SEQ", "MH_LAUNCH",
		"MH_SHM_NAME", "MH_SHM_HANDOFF",
		"MH_DOPPELGANGER", "MH_DOPPELGANGER_PARENT_PID",
		"MH_DOPPELGANGER_WARM_FILE", "MH_DOPPELGANGER_SNAP_FILE", "MH_DOPPELGANGER_READY_FILE",
	}
	proj_keys  := [?]string{"HAATI_PROJECT"}
	if cur, err := os.environ(context.temp_allocator); err == nil {
		for kv in cur {
			// Never inherit the handshake pid: the new editor is not relaunching.
			if _env_key_matches(kv, strip_keys[:]) do continue
			// Strip stale HAATI_PROJECT whenever launching Hub/no-project OR switching to an explicit --project.
			if drop_proj_env && _env_key_matches(kv, proj_keys[:]) do continue
			append(&env, kv)
		}
	}
	append(&env, fmt.tprintf("MH_LAUNCH=%s", mode))
	if pinned_shm != nil && shm_name != "" {
		append(&env, fmt.tprintf("MH_SHM_HANDOFF=%s", shm_name))
	}
	if dop_parent_pid > 0 {
		append(&env, fmt.tprintf("MH_DOPPELGANGER_PARENT_PID=%d", dop_parent_pid))
	}
	if dop_warm_file != "" {
		append(&env, fmt.tprintf("MH_DOPPELGANGER_WARM_FILE=%s", dop_warm_file))
	}
	if dop_snap_file != "" {
		append(&env, fmt.tprintf("MH_DOPPELGANGER_SNAP_FILE=%s", dop_snap_file))
	}
	if dop_ready_file != "" {
		append(&env, fmt.tprintf("MH_DOPPELGANGER_READY_FILE=%s", dop_ready_file))
	}
	launch_cmd := make([dynamic]string, context.temp_allocator)
	append(&launch_cmd, bin)
	if proj_arg != "" && !no_proj_launch {
		append(&launch_cmd, fmt.tprintf("--project=%s", proj_arg))
	} else if no_proj_launch {
		append(&launch_cmd, "--project-hub")
	}
	return env[:], launch_cmd[:]
}

@(private = "file")
_sweep_stale_live_editor_bins :: proc() {
	dh, derr := os.open("builds")
	if derr != nil do return
	entries, rerr := os.read_dir(dh, -1, context.temp_allocator)
	os.close(dh)
	if rerr != nil do return
	for e in entries {
		if e.type == .Directory do continue
		if !strings.has_prefix(e.name, "Haati_live_") do continue
		p := fmt.tprintf("builds/%s", e.name)
		if !file_is_write_locked(p) {
			_ = os.remove(p)
		}
	}
}

launch_editor :: proc(mode: string, with_debug: bool = true) -> int {
	_sweep_stale_live_editor_bins()
	pid_str, has_pid := os.lookup_env("MH_RELAUNCH_PID", context.temp_allocator)
	pid_str = strings.trim_space(pid_str)
	relaunching := has_pid && pid_str != ""
	seq_str, _ := os.lookup_env("MH_RELAUNCH_SEQ", context.temp_allocator)
	shm_name, _ := os.lookup_env("MH_SHM_NAME", context.temp_allocator)
	stage_tag := pid_str != "" ? (seq_str != "" ? fmt.tprintf("%s_%s", pid_str, seq_str) : pid_str) : "stage"
	stage_bin := fmt.tprintf("builds/Haati_relaunch_%s%s", stage_tag, EXE)
	target_bin := stage_bin if relaunching else EDITOR_BIN
	if !relaunching && file_is_write_locked(EDITOR_BIN) {
		target_bin = fmt.tprintf("builds/Haati_live_%d%s", os.get_pid(), EXE)
	}
	want_console := false
	if v, ok := os.lookup_env("MH_CONSOLE", context.temp_allocator); ok && v == "1" do want_console = true
	dop_env_raw, _ := os.lookup_env("MH_DOPPELGANGER", context.temp_allocator)
	dop_ver := strings.trim_space(dop_env_raw)
	doppelganger_v2 := relaunching && dop_ver == "2"
	doppelganger_v1 := relaunching && dop_ver == "1"
	doppelganger := doppelganger_v2 || doppelganger_v1
	deferred_mount: Compile_Project_Mount
	defer if deferred_mount.lock != nil || deferred_mount.mounted_by_us {
		unmount_project_for_compile(&deferred_mount)
	}
	mount_out := &deferred_mount if doppelganger else nil
	if !build_editor(with_debug, target_bin, want_console, fast_relaunch = relaunching, out_mount = mount_out) do return 1

	pinned_shm: SHM_Pin = nil
	defer shm_bridge_join()

	if relaunching {
		marker_path := fmt.tprintf("builds/relaunch_ready_%s", stage_tag)
		ack_path := fmt.tprintf("builds/relaunch_ack_%s", stage_tag)

		if doppelganger {
			pid, has_valid_pid := strconv.parse_int(pid_str)
			if has_valid_pid && !process_alive(pid) {
				unmount_project_for_compile(&deferred_mount)
				_ = os.remove(stage_bin)
				when ODIN_OS == .Windows {
					_ = os.remove(fmt.tprintf("builds/Haati_relaunch_%s.pdb", stage_tag))
				}
				fmt.printfln("haati: editor %d exited before Doppelganger spawn; aborting", pid)
				return 0
			}

			_abs_rel :: proc(rel: string) -> string {
				if a, aerr := filepath.abs(rel, context.temp_allocator); aerr == nil && a != "" {
					return a
				}
				return rel
			}
			dop_warm_abs  := _abs_rel(fmt.tprintf("builds/relaunch_dop_warm_%s", stage_tag))
			dop_snap_abs  := _abs_rel(fmt.tprintf("builds/relaunch_dop_snap_%s", stage_tag))
			dop_ready_abs := _abs_rel(fmt.tprintf("builds/relaunch_dop_ready_%s", stage_tag))
			_ = os.remove(dop_warm_abs)
			_ = os.remove(dop_snap_abs)
			_ = os.remove(dop_ready_abs)

			child_pid := 0
			spawned := false
			adhoc_codesign_darwin(stage_bin)
			if doppelganger_v2 {
				// Two-Phase Pre-Warm-Then-Snap Seamless Doppelganger (v2):
				// Spawn hidden replacement IMMEDIATELY so OS/Vulkan/Fonts/AssetDB cold init runs
				// in parallel with live editing and junction unmount/prebuild restore!
				env, launch_cmd := _build_relaunch_env_and_cmd(
					mode,
					stage_bin,
					"",
					nil,
					dop_ready_file = dop_ready_abs,
					dop_warm_file  = dop_warm_abs,
					dop_snap_file  = dop_snap_abs,
					dop_parent_pid = pid if has_valid_pid else 0,
				)
				child_pid, spawned = spawn_detached_env_pid(env, ..launch_cmd)
				if !spawned {
					_ = os.write_entire_file(dop_ready_abs, "failed:spawn")
					_ = os.write_entire_file(marker_path, "prewarming")
					unmount_project_for_compile(&deferred_mount)
					return 1
				}
				_ = os.write_entire_file(marker_path, "prewarming")
				fmt.printfln("haati: built (Pre-Warm Doppelganger pid=%d), warming behind editor %d", child_pid, pid)
				unmount_project_for_compile(&deferred_mount)
			} else {
				// Live-upgrade bridge for an already-running v1 editor (`MH_DOPPELGANGER=1`):
				// wait for editor ACK + pin SHM, then spawn the fixed v2 child directly into Stage 1!
				if has_valid_pid {
					_ = os.write_entire_file(marker_path, "ready")
					fmt.printfln("haati: built (Doppelganger v1->v2 bridge), waiting for editor %d ACK", pid)
					t0 := time.tick_now()
					for process_alive(pid) && os.exists(marker_path) && !os.exists(ack_path) && time.tick_since(t0) < 10 * time.Minute {
						if pinned_shm == nil && shm_name != "" {
							pinned_shm = shm_bridge_try_pin(shm_name)
						}
						time.sleep(5 * time.Millisecond)
					}
					if !process_alive(pid) || !os.exists(ack_path) {
						_ = os.remove(marker_path)
						_ = os.remove(ack_path)
						_ = os.remove(stage_bin)
						when ODIN_OS == .Windows {
							_ = os.remove(fmt.tprintf("builds/Haati_relaunch_%s.pdb", stage_tag))
						}
						shm_bridge_close(pinned_shm)
						unmount_project_for_compile(&deferred_mount)
						return 0
					}
					if pinned_shm == nil && shm_name != "" {
						pinned_shm = shm_bridge_try_pin(shm_name)
					}
					_ = os.remove(marker_path)
					_ = os.remove(ack_path)
				}
				env, launch_cmd := _build_relaunch_env_and_cmd(
					mode,
					stage_bin,
					shm_name,
					pinned_shm,
					dop_ready_file = dop_ready_abs,
					dop_parent_pid = pid if has_valid_pid else 0,
				)
				child_pid, spawned = spawn_detached_env_pid(env, ..launch_cmd)
				if !spawned {
					_ = os.write_entire_file(dop_ready_abs, "failed:spawn")
					shm_bridge_close(pinned_shm)
					unmount_project_for_compile(&deferred_mount)
					return 1
				}
				if pinned_shm != nil && shm_name != "" {
					shm_bridge_release_when_consumed(pinned_shm)
				}
				unmount_project_for_compile(&deferred_mount)
			}

			t_mon := time.tick_now()
			child_died_early := false
			for time.tick_since(t_mon) < 10 * time.Minute {
				if has_valid_pid && !process_alive(pid) {
					break
				}
				if child_pid > 0 && !process_alive(child_pid) {
					child_died_early = true
					break
				}
				time.sleep(25 * time.Millisecond)
			}

			if child_died_early {
				cancelled := doppelganger_v2 && !os.exists(marker_path)
				if !cancelled && os.exists(dop_snap_abs) {
					if sb, serr := os.read_entire_file(dop_snap_abs, context.temp_allocator); serr == nil {
						if strings.trim_space(string(sb)) == "cancel" {
							cancelled = true
						}
					}
				}
				if !cancelled && !os.exists(dop_ready_abs) {
					_ = os.write_entire_file(dop_ready_abs, "failed:child_exited")
				}
				_ = os.remove(marker_path)
				_ = os.remove(ack_path)
				_ = os.remove(dop_warm_abs)
				_ = os.remove(dop_snap_abs)
				_ = os.remove(stage_bin)
				when ODIN_OS == .Windows {
					_ = os.remove(fmt.tprintf("builds/Haati_relaunch_%s.pdb", stage_tag))
				}
				if cancelled {
					fmt.printfln("haati: Doppelganger relaunch cancelled by editor %d", pid)
					return 0
				}
				fmt.eprintfln("haati: Doppelganger child pid=%d exited before completing handoff", child_pid)
				return 1
			}

			// Old editor exited after handoff (or user quit): sync `builds/Haati.exe` + `.pdb` on disk.
			if has_valid_pid && !process_alive(pid) && (child_pid <= 0 || process_alive(child_pid)) {
				for _ in 0 ..< 25 {
					if _copy_file(stage_bin, EDITOR_BIN) do break
					time.sleep(40 * time.Millisecond)
				}
				when ODIN_OS == .Windows {
					stage_pdb := fmt.tprintf("builds/Haati_relaunch_%s.pdb", stage_tag)
					if os.exists(stage_pdb) {
						_ = _copy_file(stage_pdb, "builds/Haati.pdb")
					}
				}
			}
			_ = os.remove(marker_path)
			_ = os.remove(ack_path)
			_ = os.remove(dop_warm_abs)
			_ = os.remove(dop_snap_abs)
			return 0
		}

		if pid, ok := strconv.parse_int(pid_str); ok {
			_ = os.write_entire_file(marker_path, "ready")
			fmt.printfln("haati: built, waiting for editor %d to exit", pid)
			// Poll while old editor is alive AND marker still exists (deleted if user cancels
			// the Unsaved Changes dialog). Allow generous time for user interaction on the modal,
			// but NEVER spawn a second concurrent editor while `pid` is still alive!
			t0 := time.tick_now()
			for process_alive(pid) && os.exists(marker_path) && time.tick_since(t0) < 10 * time.Minute {
				if pinned_shm == nil && shm_name != "" {
					pinned_shm = shm_bridge_try_pin(shm_name)
				}
				time.sleep(25 * time.Millisecond)
			}
			// Require BOTH that the old editor exited AND that it wrote the explicit commit ACK
			// (`_relaunch_finish_ready_exit`). If the user quit normally, crashed, switched to Hub,
			// or direct-switched projects mid-compile, `ack_path` is absent -> abort cleanly with zero ghost respawn!
			if process_alive(pid) || !os.exists(ack_path) {
				_ = os.remove(marker_path)
				_ = os.remove(ack_path)
				_ = os.remove(stage_bin)
				when ODIN_OS == .Windows {
					_ = os.remove(fmt.tprintf("builds/Haati_relaunch_%s.pdb", stage_tag))
				}
				shm_bridge_close(pinned_shm)
				fmt.printfln("haati: relaunch cancelled or unacknowledged by editor %d; aborting duplicate launch", pid)
				return 0
			}
			if pinned_shm == nil && shm_name != "" {
				pinned_shm = shm_bridge_try_pin(shm_name)
			}
			_ = os.remove(marker_path)
			_ = os.remove(ack_path)
		}
		// Swap staged binary into EDITOR_BIN (retry briefly on Windows while
		// the kernel releases the exiting process's file lock).
		swapped := false
		for _ in 0 ..< 40 {
			if os.exists(EDITOR_BIN) {
				_ = os.remove(EDITOR_BIN)
			}
			if os.rename(stage_bin, EDITOR_BIN) == nil {
				swapped = true
				break
			}
			time.sleep(50 * time.Millisecond)
		}
		if !swapped {
			if _copy_file(stage_bin, EDITOR_BIN) {
				_ = os.remove(stage_bin)
				swapped = true
			}
		}
		launch_bin := EDITOR_BIN if swapped else stage_bin
		adhoc_codesign_darwin(launch_bin)
		when ODIN_OS == .Windows {
			stage_pdb := fmt.tprintf("builds/Haati_relaunch_%s.pdb", stage_tag)
			editor_pdb :: "builds/Haati.pdb"
			if swapped {
				if os.exists(stage_pdb) {
					if os.exists(editor_pdb) {
						_ = os.remove(editor_pdb)
					}
					if os.rename(stage_pdb, editor_pdb) != nil {
						if _copy_file(stage_pdb, editor_pdb) {
							_ = os.remove(stage_pdb)
						}
					}
				} else if os.exists(editor_pdb) {
					// Release relaunch produced no PDB; remove stale debug symbols so crash stacks never mis-symbolize.
					_ = os.remove(editor_pdb)
				}
			}
		}
		if !swapped {
			fmt.eprintfln("haati: could not replace %s with %s; launching staged binary directly", EDITOR_BIN, stage_bin)
		}
		env, launch_cmd := _build_relaunch_env_and_cmd(mode, launch_bin, shm_name, pinned_shm)
		// Spawn replacement editor detached FIRST; only start the SHM release waiter if spawn succeeded!
		if !spawn_detached_env(env, ..launch_cmd) {
			shm_bridge_close(pinned_shm)
			return 1
		}
		if pinned_shm != nil && shm_name != "" {
			shm_bridge_release_when_consumed(pinned_shm)
		}
		return 0
	}

	env, launch_cmd := _build_relaunch_env_and_cmd(mode, target_bin, shm_name, pinned_shm)
	return run_env(env, ..launch_cmd)
}

cmd_build :: proc(args: []string) -> int {
	out_bin := EDITOR_BIN
	if file_is_write_locked(EDITOR_BIN) {
		out_bin = "builds/Haati_staged" + EXE
		fmt.printfln("haati: %s is currently open/locked — staging build to %s", EDITOR_BIN, out_bin)
	}
	if !build_editor(!has_flag(args, "--release"), out_bin, has_flag(args, "--console"), args) do return 1
	fmt.printfln("haati: built %s", out_bin)
	return 0
}

// Ground-truth compiler typecheck (`odin check`). Runs prebuild first by default
// so newly added `@(component)` / `@(editor_window)` declarations are generated;
// pass `--fast` on file-save hooks to skip prebuild (~420ms full-repo check),
// `--pkg=<dir>` to check an isolated package (`-no-entry-point`), and `--json`
// to emit machine-readable `-json-errors` for Antigravity and the in-engine studio.
cmd_check :: proc(args: []string) -> int {
	mount := mount_project_for_compile(args)
	defer unmount_project_for_compile(&mount)
	if mount.failed do return 1

	if !has_flag(args, "--fast") {
		if !prebuild_for_project(mount.compiled_project_dir) do return 1
	}
	pkg := flag_value(args, "--pkg")
	cmd := make([dynamic]string, context.temp_allocator)
	if pkg == "" {
		append(&cmd, odin_bin(), "check", "haati/editor", IGNORE_ATTRS, COLLECTION_HAATI)
		if mount.collection_flag != "" do append(&cmd, mount.collection_flag)
		append(&cmd, VET)
	} else {
		append(&cmd, odin_bin(), "check", pkg, "-no-entry-point", IGNORE_ATTRS, COLLECTION_HAATI)
		if mount.collection_flag != "" do append(&cmd, mount.collection_flag)
		if strings.has_prefix(pkg, "haati/tests") {
			append(&cmd, VET, "-define:ODIN_TEST_THREADS=1")
		}
	}
	if has_flag(args, "--json") {
		append(&cmd, "-json-errors")
	}
	return run(..cmd[:])
}

cmd_prebuild :: proc(args: []string) -> int {
	mount := mount_project_for_compile(args)
	defer unmount_project_for_compile(&mount)
	if mount.failed do return 1
	return 0 if prebuild_for_project(mount.compiled_project_dir, force = true) else 1
}

// Gathers dependencies into each plugin's haati.plugin. The work lives
// beside prebuild, which reads the same imports.
cmd_deps :: proc(args: []string) -> int {
	bin, ok := tool_bin("gather_plugin_deps", "haati/prebuild/gather_plugin_deps", {"haati/prebuild/gen_facts", "haati/prebuild/gen_core", "haati/prebuild/gen_db", "haati/engine/catalog"}, COLLECTION_HAATI)
	if !ok do return 1
	cmd := make([dynamic]string, context.temp_allocator)
	append(&cmd, bin)
	append(&cmd, ..args)
	return 0 if step("deps", ..cmd[:]) else 1
}

// Migrates legacy JSON haati_plugin.json and .meta sidecars in `args` (or `.`) to Haati-KV.
cmd_migrate_meta :: proc(args: []string) -> int {
	bin, ok := tool_bin("migrate_meta", "haati/prebuild/migrate_meta", {"haati/engine/catalog"}, COLLECTION_HAATI)
	if !ok do return 1
	cmd := make([dynamic]string, context.temp_allocator)
	append(&cmd, bin)
	append(&cmd, ..args)
	return 0 if step("migrate-meta", ..cmd[:]) else 1
}

// The game, through its run config — the same path the editor's Play button
// takes, so a terminal run and a Play run agree.
cmd_app :: proc(args: []string) -> int {
	is_run_only   := has_flag(args, "--run-only")
	is_build_only := has_flag(args, "--build-only")
	config := "run_debug.odin" if has_flag(args, "--debug") else "run.odin"

	// Forward runconfig modifiers (`--dev`, `--build-only`, `--run-only`, scene args) to run.odin.
	rc_args := make([dynamic]string, 0, len(args), context.temp_allocator)
	for i := 0; i < len(args); i += 1 {
		a := args[i]
		if a == "--debug" || a == "--no-project" || a == "--project-hub" || strings.has_prefix(a, "--project=") do continue
		if a == "--project" {
			if i + 1 < len(args) && !strings.has_prefix(args[i + 1], "--") do i += 1
			continue
		}
		append(&rc_args, a)
	}

	_run_app_rc :: proc(config, collection_flag, proj_dir, extra_flag: string, rc_args: []string) -> int {
		cmd := make([dynamic]string, context.temp_allocator)
		append(&cmd, odin_bin(), "run", fmt.tprintf("haati/packages/app/run_configs/%s", config), "-file", IGNORE_ATTRS, COLLECTION_HAATI)
		if collection_flag != "" do append(&cmd, collection_flag)
		if extra_flag != "" || len(rc_args) > 0 {
			append(&cmd, "--")
			if extra_flag != "" do append(&cmd, extra_flag)
			for a in rc_args do append(&cmd, a)
		}
		if proj_dir != "" {
			extra := [1]string{fmt.tprintf("HAATI_PROJECT=%s", proj_dir)}
			return run_with_env(extra[:], ..cmd[:])
		}
		clear_env := [1]string{"HAATI_PROJECT="}
		return run_with_env(clear_env[:], ..cmd[:])
	}

	// Pure `--run-only` launches the existing binary without acquiring the compile-mount lock/junction.
	if is_run_only {
		explicit_proj := strings.trim_space(flag_value(args, "--project"))
		proj_dir := resolve_target_project_dir(args)
		if proj_dir == "" && explicit_proj != "" && !has_flag(args, "--project-hub") && !has_flag(args, "--no-project") {
			fmt.eprintfln("haati: error — --project directory does not exist: %q", explicit_proj)
			return 1
		}
		return _run_app_rc(config, "", proj_dir, "", rc_args[:])
	}

	mount := mount_project_for_compile(args)
	defer unmount_project_for_compile(&mount)
	if mount.failed do return 1

	if !ensure_odin_imgui_archive(false) do return 1
	if !ensure_hot_gas_stencils() do return 1
	if !prebuild_for_project(mount.compiled_project_dir) do return 1
	os.make_directory_all("builds")
	sync_runtime_dlls("builds", false)

	if is_build_only {
		return _run_app_rc(config, mount.collection_flag, mount.project_dir, "", rc_args[:])
	}

	// Build & stage inside the compile-mount lock/junction, then unmount BEFORE launching
	// the game process so a long-lived game session never pins the compile mount or junction.
	proj_dir := strings.clone(mount.project_dir, context.temp_allocator)
	build_rc := _run_app_rc(config, mount.collection_flag, proj_dir, "--build-only", rc_args[:])
	unmount_project_for_compile(&mount)
	if build_rc != 0 do return build_rc
	return _run_app_rc(config, "", proj_dir, "--run-only", rc_args[:])
}

// -define:ODIN_TEST_THREADS=1 keeps tests serial: they share the asset db and
// fixture files on disk. Codegen runs first: the test binary compiles the
// generated registrations, and a stale one fails the compile against renamed
// types. Supports --pkg=<path> (default: haati/tests), --stress (haati/tests/stress),
// and --name=<filter>.
cmd_test :: proc(args: []string) -> int {
	mount := mount_project_for_compile(args, explicit_only = true)
	defer unmount_project_for_compile(&mount)
	if mount.failed do return 1

	if !ensure_odin_imgui_archive(false) do return 1
	if !ensure_hot_gas_stencils() do return 1
	if !prebuild_for_project(mount.compiled_project_dir) do return 1
	_ = build_overwatch(allow_skip_if_locked = true)
	os.make_directory_all("builds")
	sync_runtime_dlls("builds", false)
	stress := has_flag(args, "--stress")
	adversarial := has_flag(args, "--adversarial")
	pkg := flag_value(args, "--pkg")
	if pkg == "" {
		if adversarial {
			pkg = "haati/tests/adversarial"
		} else if stress {
			pkg = "haati/tests/stress"
		} else {
			pkg = "haati/tests"
		}
	}
	cmd := make([dynamic]string, context.temp_allocator)
	append(&cmd, odin_bin(), "test", pkg)
	if pkg == "haati/tests" {
		append(&cmd, "-all-packages")
	}
	append(&cmd, IGNORE_ATTRS, COLLECTION_HAATI)
	if mount.collection_flag != "" do append(&cmd, mount.collection_flag)
	out_bin := "builds/adversarial_runner" if adversarial else ("builds/stress_runner" if stress else "builds/test_runner")
	append(&cmd, VET, "-define:ODIN_TEST_THREADS=1", fmt.tprintf("-out:%s%s", out_bin, EXE))
	if lf := host_extra_linker_flags(false); lf != "" {
		append(&cmd, lf)
	}
	if name := flag_value(args, "--name"); name != "" {
		append(&cmd, fmt.tprintf("-define:ODIN_TEST_NAMES=%s", name))
	}
	timeout := (300 * time.Second) if (stress || adversarial) else (120 * time.Second)
	return run_test_checked(timeout, ..cmd[:])
}

// Builds or reuses the cached `builds/mcp_shim[.exe]` binary (rebuilt only when
// `haati/mcp_shim` or `haati/editor/mcp` sources change).
build_mcp_shim :: proc(allow_skip_if_locked: bool = false, quiet_stdout: bool = true) -> bool {
	os.make_directory_all("builds")
	if allow_skip_if_locked && file_is_write_locked(MCP_BIN) {
		return true
	}
	stamp_file :: "builds/mcp_shim.srcstamp"
	deps := []string{"haati/editor/mcp"}
	build_args := []string{IGNORE_ATTRS, COLLECTION_HAATI, VET, "-o:minimal"}
	fp := _compute_tool_fingerprint("haati/mcp_shim", deps, build_args)
	stale := false
	bin_t, berr := os.modification_time_by_path(MCP_BIN)
	if berr != nil {
		stale = true
	} else {
		if prev_fp, ferr := os.read_entire_file(stamp_file, context.temp_allocator); ferr != nil || string(prev_fp) != fp {
			stale = true
		} else if _any_odin_newer("haati/mcp_shim", bin_t) || _any_odin_newer("haati/editor/mcp", bin_t) {
			stale = true
		}
	}
	if !stale do return true

	cmd := make([dynamic]string, 0, 10, context.temp_allocator)
	append(&cmd, odin_bin(), "build", "haati/mcp_shim")
	append(&cmd, ..build_args)
	append(&cmd, fmt.tprintf("-out:%s", MCP_BIN))
	code := run_stdout_to_stderr(..cmd[:]) if quiet_stdout else run(..cmd[:])
	if code != 0 do return false
	_ = os.write_entire_file(stamp_file, transmute([]u8)fp)
	adhoc_codesign_darwin(MCP_BIN)
	return true
}

// The MCP stdio server the client spawns.
// Build diagnostics go to stderr so stdout stays a clean JSON-RPC stream.
cmd_mcp :: proc(args: []string) -> int {
	if !build_mcp_shim(allow_skip_if_locked = true, quiet_stdout = true) {
		return 1
	}
	mcp_cmd := make([dynamic]string, 0, len(args) + 1, context.temp_allocator)
	append(&mcp_cmd, MCP_BIN)
	append(&mcp_cmd, ..args)
	return run(..mcp_cmd[:])
}

// Recursively unlinks EVERY NTFS junction / symlink anywhere under `dir` using
// os.lstat (never descending into reparse points). Returns false immediately if
// ANY junction/symlink fails to unlink so `os.remove_all` is never called on a
// tree containing live junctions.
@(private = "package")
_unlink_all_junctions_under :: proc(raw_dir: string) -> bool {
	dir := raw_dir
	for len(dir) > 1 && (dir[len(dir) - 1] == '/' || dir[len(dir) - 1] == '\\') {
		when ODIN_OS == .Windows {
			if len(dir) == 3 && dir[1] == ':' do break
		}
		dir = dir[:len(dir) - 1]
	}
	if dir == "" || !os.exists(dir) do return true
	if root_info, lerr := os.lstat(dir, context.temp_allocator); lerr == nil {
		_, rlerr := os.read_link(dir, context.temp_allocator)
		if root_info.type == .Symlink || rlerr == nil {
			ok := _remove_dir_link_os(dir)
			if !ok {
				ok = os.remove(dir) == nil
			}
			if !ok {
				fmt.eprintfln("haati: clean failed to unlink top-level junction/symlink %q — aborting before remove_all", dir)
			}
			return ok
		}
	}
	dh, derr := os.open(dir)
	if derr != nil do return false
	entries, rerr := os.read_dir(dh, -1, context.temp_allocator)
	os.close(dh)
	if rerr != nil do return false
	for e in entries {
		p := fmt.tprintf("%s/%s", dir, e.name)
		info, lerr := os.lstat(p, context.temp_allocator)
		if lerr != nil {
			fmt.eprintfln("haati: clean cannot lstat %q: %v", p, lerr)
			return false
		}
		_, rlerr := os.read_link(p, context.temp_allocator)
		if info.type == .Symlink || rlerr == nil {
			ok := _remove_dir_link_os(p)
			if !ok {
				ok = os.remove(p) == nil
			}
			if !ok {
				fmt.eprintfln("haati: clean failed to unlink junction/symlink %q — aborting before remove_all", p)
				return false
			}
			continue
		}
		if info.type == .Directory {
			if !_unlink_all_junctions_under(p) do return false
		}
	}
	return true
}

// builds/ is build output and library/ is derived data — both are gitignored
// and rebuild on the next run. builds/ itself is committed (a .gitkeep), so
// the directory is emptied rather than removed.
cmd_clean :: proc(args: []string) -> int {
	if !sweep_stale_compile_mount() {
		fmt.eprintln("haati: clean aborted because stale compile mount could not be safely unlinked")
		return 1
	}
	if os.is_dir("builds") {
		if !_unlink_all_junctions_under("builds") {
			fmt.eprintln("haati: clean aborted before os.remove_all(\"builds\") to protect junction targets")
			return 1
		}
	}
	os.remove_all("builds")
	os.make_directory_all("builds")
	_ = os.write_entire_file("builds/.gitkeep", []u8{})
	if os.exists(ROOT_LAUNCHER_BIN) && !file_is_write_locked(ROOT_LAUNCHER_BIN) {
		_ = os.remove(ROOT_LAUNCHER_BIN)
	}
	fmt.println("haati: emptied builds/")
	if has_flag(args, "--all") {
		if os.is_dir("haati/library") {
			if !_unlink_all_junctions_under("haati/library") {
				fmt.eprintln("haati: clean --all aborted before os.remove_all(\"haati/library\") to protect junction targets")
				return 1
			}
			os.remove_all("haati/library")
		}
		fmt.println("haati: removed haati/library/")
	}
	return 0
}
