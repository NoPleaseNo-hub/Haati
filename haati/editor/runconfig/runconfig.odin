package runconfig

// Support library for run configurations (docs/Plugins.md). A run config is an
// Odin PROGRAM, not a shell script: the editor compiles it with the host
// toolchain and runs it from the REPO ROOT, passing the live-scene snapshot
// path as an argument.
//
// Odin is already a hard dependency of this repo, so a config written in Odin
// runs anywhere the editor does — no sh on Windows, no per-OS script variants,
// no manifest schema to grow as the build story does. Cross-compiling, code
// signing, staging assets, launching a sidecar: all just code, using whatever
// this package and the rest of the repo already provide.
//
// This package is what keeps a config down to a few lines. It owns the shared
// odin flags, the platform executable suffix, output-directory creation, and
// stdio inheritance.
//
// Children inherit THIS process's stdout/stderr, which are the pipes the editor
// reads. So `odin build` diagnostics and the game's own tagged mh_log lines both
// reach the editor console with no extra wiring, exactly as they did when
// configs were scripts.

import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "haati:engine/catalog"

// Appended to every `out` path, so one config source names one binary on every
// platform and nothing depends on whether the compiler adds a suffix itself.
EXE_SUFFIX :: ".exe" when ODIN_OS == .Windows else ""

// A build of one package. `flags` is the escape hatch for anything this struct
// does not name — "-debug", "-o:speed", "-target:windows_amd64", "-define:X=Y".
// It is deliberately not a schema for those: a config is code, so a config that
// needs a matrix of targets writes a loop.
Config :: struct {
	package_path: string,   // repo-root relative, e.g. "haati/packages/app"
	out:          string,   // repo-root relative, e.g. "builds/app" (no suffix)
	flags:        []string,
}

// The repo root, found by walking up from the current directory looking for the
// `moonhug/` folder that every config path is relative to.
find_repo_root :: proc() -> (root: string, ok: bool) {
	dir, err := os.get_working_directory(context.temp_allocator)
	if err != nil do return "", false
	for {
		marker, jerr := filepath.join({dir, "haati"}, context.temp_allocator)
		if jerr == nil && os.is_directory(marker) do return dir, true
		parent := filepath.dir(dir)
		if parent == dir do return "", false // hit the filesystem root
		dir = parent
	}
}

// Anchors the process at the repo root, so repo-root-relative paths mean the
// same thing however the config was launched — from the editor, from the repo
// root, or from any subdirectory. `build` does this for you.
chdir_repo_root :: proc() -> bool {
	root, ok := find_repo_root()
	if !ok {
		fmt.eprintf("run config: cannot find the repo root (no haati/ folder at or above the working directory)\n")
		return false
	}
	if err := os.set_working_directory(root); err != nil {
		fmt.eprintf("run config: cannot enter repo root %s: %v\n", root, err)
		return false
	}
	return true
}

// The editor's toolbar modifiers arrive as flags, honored inside the rc procs
// so config files stay straight-line scripts:
//
//   (none)        build, export the data dir, run the export   (the shipping shape)
//   --dev         Alt        build, run against the editor's live library catalog, no export
//   --run-only    Shift      run what the last build produced, no compile, no staging
//   --build-only  Alt+Shift  build and stage, skip every run step
FLAGS :: [?]string{"--dev", "--run-only", "--build-only"}

build_only :: proc() -> bool { return _flag("--build-only") }
run_only   :: proc() -> bool { return _flag("--run-only") }
dev_run    :: proc() -> bool { return _flag("--dev") }

@(private = "file")
_flag :: proc(name: string) -> bool {
	for arg in os.args[1:] {
		if arg == name do return true
	}
	return false
}

@(private = "file")
_is_rc_flag :: proc(arg: string) -> bool {
	for f in FLAGS do if arg == f do return true
	return false
}

// The scene the invoker passed (the editor's Build button forwards its
// live-scene snapshot). "" when launched bare or from the Play button — the
// config's own pinned scene then applies.
scene_arg :: proc() -> string {
	args := os.args[1:]
	for i := 0; i < len(args); i += 1 {
		arg := args[i]
		if arg == "--project" || arg == "--out" || arg == "--catalog" {
			i += 1
			continue
		}
		if !strings.has_prefix(arg, "--") do return arg
	}
	return ""
}

// THE one-call config: build, export the data dir, run the export. The
// modifiers (see FLAGS) turn the same call into a dev run, a run of the last
// build, or a build with no run, so one config file and one toolbar button
// cover every way of playing. `scene` is the pinned boot scene, moonhug-
// relative. An invoker scene (the editor's live snapshot) wins for the RUN
// only, never for what gets staged. Does not return.
play :: proc(cfg: Config, scene := "") {
	if dev_run() {
		// No export: the game reads the editor's in-place catalog, the way it
		// does under Simulate. Pass --catalog explicitly so any stale <exe>_data
		// beside the binary never shadows library/catalog.bin (and respect HAATI_PROJECT).
		cat_flag := "--catalog"
		if proj_root := strings.trim_space(os.get_env("HAATI_PROJECT", context.temp_allocator)); proj_root != "" {
			if pc, perr := filepath.join({proj_root, "library", "catalog.bin"}, context.temp_allocator); perr == nil && pc != "" {
				cat_flag = fmt.tprintf("--catalog=%s", pc)
			}
		}
		if scene != "" && scene_arg() == "" {
			build_and_run(cfg, cat_flag, scene)
		} else {
			build_and_run(cfg, cat_flag)
		}
	}
	if _, ok := build(cfg); !ok do exit_build_failed(cfg.package_path)
	// When an invoker scene (e.g. library/state_cache/play_scene_snapshot.scene)
	// overrides the config's pinned scene, stage the full catalog ("") so nested
	// prefabs/meshes from the active scene are never pruned out of <out>_data.
	invoker_scene := scene_arg()
	export_scene := (invoker_scene != "" && invoker_scene != scene) ? "" : scene
	if !export_data(cfg.out, export_scene) do exit_build_failed(strings.concatenate({cfg.out, " data"}, context.temp_allocator))
	run_build(cfg.out)
}

// Builds `cfg`, then runs the result and exits with ITS exit code, so the editor
// reports what the game reported. Does not return.
build_and_run :: proc(cfg: Config, extra: ..string) {
	exe, ok := build(cfg)
	if !ok {
		fmt.eprintf("run config: build failed for %s\n", cfg.package_path)
		os.exit(1)
	}
	if build_only() do os.exit(0)
	os.exit(run(exe, ..extra))
}

// Stage the build's data dir: <out>_data beside the binary (Unity's
// Game + Game_Data layout), copied from the editor-maintained
// library/catalog.json with a relocatable catalog written beside it. `scene`
// is the config's pinned boot scene (moonhug-relative asset path) — the
// staged data is ALWAYS the config's own build, so bare launches reproduce
// it exactly. The editor's scene only ever affects the run (scene_arg,
// forwarded by the run procs), never the build.
export_data :: proc(out: string, scene := "") -> bool {
	if !chdir_repo_root() do return false
	norm_out, _ := strings.replace_all(out, "\\", "/", context.temp_allocator)
	data_dir := fmt.tprintf("%s_data", norm_out)
	// Run-only (Shift): keep the last build's staged data.
	if run_only() {
		cat_bin, _ := filepath.join({data_dir, "catalog.bin"}, context.temp_allocator)
		if !os.exists(cat_bin) {
			fmt.eprintf("run config: no staged data at %s — build first (run without Shift)\n", data_dir)
			return false
		}
		return true
	}
	proj_root := strings.trim_space(os.get_env("HAATI_PROJECT", context.temp_allocator))
	src_root := "haati"
	src_catalog := "haati/library/catalog.bin"
	fb_root := ""
	fb_art := ""
	if proj_root != "" {
		cand, cerr := filepath.join({proj_root, "library", "catalog.bin"}, context.temp_allocator)
		if cerr != nil || !os.exists(cand) {
			fmt.eprintf("run config: missing external project catalog %s — open the project in the editor or import assets first\n", cand)
			return false
		}
		src_root = proj_root
		src_catalog = cand
		fb_root = "haati"
		fb_art = "haati/library/artifacts"
	}
	if !catalog.export_from(src_catalog, data_dir, scene, root = src_root, fallback_root = fb_root, fallback_artifact_dir = fb_art) {
		fmt.eprintf("run config: data export failed for %s (is the editor's catalog current?)\n", out)
		return false
	}
	if !catalog.stage_runtime_extras(src_root, data_dir, proj_root != "") {
		fmt.eprintf("run config: runtime extras staging failed for %s\n", out)
		return false
	}
	return true
}

// A config's error exit with a uniform message. Does not return.
exit_build_failed :: proc(what: string) {
	fmt.eprintf("run config: build failed for %s\n", what)
	os.exit(1)
}

// Runs a built binary under the catalog pipeline: --catalog against its own data dir. An invoker
// scene (the editor Build button's live-scene snapshot) forwards to the game
// and overrides the exported boot scene for THIS run only — assets still
// resolve through the catalog. Honors --build-only. Does not return.
run_build :: proc(out: string) {
	if build_only() do os.exit(0)
	if !chdir_repo_root() do os.exit(1)
	norm_out, _ := strings.replace_all(out, "\\", "/", context.temp_allocator)
	rel := strings.concatenate({norm_out, EXE_SUFFIX}, context.temp_allocator)
	cwd, _ := os.get_working_directory(context.temp_allocator)
	abs := rel
	if !filepath.is_abs(rel) {
		abs, _ = filepath.join({cwd, rel}, context.temp_allocator)
	}
	data_dir := fmt.tprintf("%s_data", norm_out)
	cat_abs: string
	if filepath.is_abs(data_dir) {
		cat_abs, _ = filepath.join({data_dir, "catalog.bin"}, context.temp_allocator)
	} else {
		cat_abs, _ = filepath.join({cwd, data_dir, "catalog.bin"}, context.temp_allocator)
	}
	cmd := make([dynamic]string, context.temp_allocator)
	append(&cmd, abs, fmt.tprintf("--catalog=%s", cat_abs))
	if scene := scene_arg(); scene != "" do append(&cmd, scene)
	os.exit(spawn(cmd[:]))
}

// Compiles `cfg` and returns the ABSOLUTE path to the binary. Creates the
// output directory first, the way `mkdir -p` did in the old scripts.
//
// Absolute matters: os.process_start resolves command[0] in the PARENT process,
// so a bare name goes through PATH but anything containing a '/' is opened
// relative to the CALLER's cwd rather than the child's working_dir. Returning
// an absolute path keeps `run` correct no matter where a config is invoked from.
build :: proc(cfg: Config) -> (exe: string, ok: bool) {
	// Anchor first: Config paths are repo-root relative, and the editor is not
	// the only caller — a config run from a terminal starts wherever you are.
	if !chdir_repo_root() do return "", false

	rel := strings.concatenate({cfg.out, EXE_SUFFIX}, context.temp_allocator)

	// Run-only (Shift): skip the compile, hand back the last build's binary.
	if run_only() {
		if !os.exists(rel) {
			fmt.eprintf("run config: no binary at %s — build first (run without Shift)\n", rel)
			return "", false
		}
		cwd, _ := os.get_working_directory(context.temp_allocator)
		abs, _ := filepath.join({cwd, rel}, context.temp_allocator)
		return abs, true
	}

	if dir := filepath.dir(cfg.out); dir != "" && dir != "." {
		os.make_directory_all(dir)
	}

	odin_exe := _resolve_odin_exe()
	cmd := make([dynamic]string, context.temp_allocator)
	append(&cmd, odin_exe, "build", cfg.package_path)
	// Every package in this repo needs these flags (`moonhug` kept as compatibility alias for `haati`).
	append(&cmd, "-ignore-unknown-attributes", "-collection:haati=haati")
	if proj_root := strings.trim_space(os.get_env("HAATI_PROJECT", context.temp_allocator)); proj_root != "" {
		append(&cmd, fmt.tprintf("-collection:project=%s", proj_root))
	}
	append(&cmd, ..cfg.flags)
	if lf := _host_extra_linker_flags(); lf != "" {
		append(&cmd, lf)
	}
	append(&cmd, fmt.tprintf("-out:%s", rel))

	if spawn(cmd[:]) != 0 do return "", false

	cwd, _ := os.get_working_directory(context.temp_allocator)
	abs, _ := filepath.join({cwd, rel}, context.temp_allocator)
	return abs, true
}

@(private = "file")
_host_extra_linker_flags :: proc() -> string {
	cwd, _ := os.get_working_directory(context.temp_allocator)
	when ODIN_OS == .Linux {
		parts := make([dynamic]string, 0, 4, context.temp_allocator)
		append(&parts, "-Wl,-rpath,$ORIGIN", "-Wl,-export-dynamic")
		if os.is_dir("haati/lib/linux") {
			abs_lib, _ := filepath.join({cwd, "haati", "lib", "linux"}, context.temp_allocator)
			append(&parts, fmt.tprintf("-L%s", abs_lib), fmt.tprintf("-Wl,-rpath,%s", abs_lib))
		}
		return fmt.tprintf("-extra-linker-flags:%s", strings.join(parts[:], " ", context.temp_allocator))
	} else when ODIN_OS == .Darwin {
		parts := make([dynamic]string, 0, 8, context.temp_allocator)
		append(&parts, "-Wl,-rpath,@executable_path", "-Wl,-rpath,@executable_path/../Frameworks", "-Wl,-rpath,@loader_path")
		abs_darwin, _ := filepath.join({cwd, "haati", "lib", "darwin"}, context.temp_allocator)
		for lib_dir in ([?]string{abs_darwin, "/opt/homebrew/lib", "/usr/local/lib", "/opt/local/lib"}) {
			if os.is_dir(lib_dir) {
				append(&parts, fmt.tprintf("-L%s", lib_dir), fmt.tprintf("-Wl,-rpath,%s", lib_dir))
			}
		}
		return fmt.tprintf("-extra-linker-flags:%s", strings.join(parts[:], " ", context.temp_allocator))
	} else {
		_ = cwd
		return ""
	}
}

@(private = "file")
_resolve_odin_exe :: proc() -> string {
	exe_name := strings.concatenate({"odin", EXE_SUFFIX}, context.temp_allocator)
	cwd, err := os.get_working_directory(context.temp_allocator)
	if err == nil {
		cur := cwd
		for _ in 0 ..< 6 {
			bundled, berr := filepath.join({cur, "tools", "odin", exe_name}, context.temp_allocator)
			if berr == nil && os.exists(bundled) do return bundled
			parent := filepath.dir(cur)
			if parent == cur || parent == "" do break
			cur = parent
		}
	}
	if root_odin, rerr := filepath.join({ODIN_ROOT, exe_name}, context.temp_allocator); rerr == nil && os.exists(root_odin) {
		return root_odin
	}
	return "odin"
}

// Runs a built binary with THIS process's arguments appended after `extra` —
// that is the live-scene snapshot path when Play launched us. The rc flags
// are the config's, not the game's, and are not forwarded. Returns its exit
// code. The old scripts spelled this `exec "$binary" "$@"`.
run :: proc(exe: string, extra: ..string) -> int {
	cmd := make([dynamic]string, context.temp_allocator)
	append(&cmd, exe)
	append(&cmd, ..extra)
	for arg in os.args[1:] do if !_is_rc_flag(arg) do append(&cmd, arg)
	return spawn(cmd[:])
}

@(private = "file")
_bundled_odin_env :: proc(allocator := context.temp_allocator) -> []string {
	abs_odin, aerr := filepath.abs("tools/odin", context.temp_allocator)
	if aerr != nil || !os.is_dir(abs_odin) do return nil
	cur, err := os.environ(allocator)
	if err != nil do return nil
	out := make([dynamic]string, 0, len(cur) + 1, allocator)
	for kv in cur {
		if eq := strings.index_byte(kv, '='); eq > 0 && strings.equal_fold(kv[:eq], "ODIN_ROOT") do continue
		append(&out, kv)
	}
	append(&out, fmt.aprintf("ODIN_ROOT=%s", abs_odin, allocator = allocator))
	return out[:]
}

// Runs any command to completion with this process's stdio and working
// directory, returning its exit code (negative when it could not start).
spawn :: proc(command: []string) -> int {
	p, err := os.process_start({
		command = command,
		env     = _bundled_odin_env(),
		stdout  = os.stdout,
		stderr  = os.stderr,
		stdin   = os.stdin,
	})
	if err != nil {
		fmt.eprintf("run config: cannot start %v: %v\n", command, err)
		return -1
	}
	state, werr := os.process_wait(p)
	if werr != nil {
		fmt.eprintf("run config: wait failed for %v: %v\n", command, werr)
		return -1
	}
	return state.exit_code
}
