package haati_tool

// Running other programs, finding things on disk. The pieces every command
// needs and neither Odin's core nor a shell gives us portably.

import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:time"

// Appended to every binary this tool produces, so one spelling names one file
// on every platform. Windows `odin build` also refuses an extension-less -out.
EXE :: ".exe" when ODIN_OS == .Windows else ""

// Flags every package in this repo needs. One definition — commands never repeat them.
COLLECTION_HAATI :: "-collection:haati=haati"
IGNORE_ATTRS     :: "-ignore-unknown-attributes"

// Unused imports and variables are compile errors here. They accumulate
// silently otherwise — a moved call leaves its import behind and nothing ever
// says so.
//
// Only this check, not full -vet: -vet-shadowing fires on `if x, ok := v.(T)`
// chains, where each branch reopens `ok` in its own scope, which is the
// idiomatic spelling and appears throughout the inspector and scene code.
// -vet-cast is also out — it reports the transmute in view_animation.odin as
// unneeded, but Asset_GUID is a distinct [16]u8 and Odin has no cast for that.
VET :: "-vet-unused"

// Unconditionally overrides `ODIN_ROOT` to bundled `<repo>/tools/odin` when present
// so external machine `ODIN_ROOT` installations never hijack stdlib/vendor resolution.
@(private = "file")
_env_with_bundled_odin_root :: proc(base_env: []string = nil) -> []string {
	bundled_root, ok := _bundled_tools_path("odin")
	if !ok || !os.is_dir(bundled_root) {
		return base_env
	}
	src := base_env
	if src == nil {
		cur, err := os.environ(context.temp_allocator)
		if err != nil do return nil
		src = cur
	}
	env := make([dynamic]string, 0, len(src) + 1, context.temp_allocator)
	for kv in src {
		if eq := strings.index_byte(kv, '='); eq > 0 && strings.equal_fold(kv[:eq], "ODIN_ROOT") {
			continue
		}
		append(&env, kv)
	}
	append(&env, fmt.tprintf("ODIN_ROOT=%s", bundled_root))
	return env[:]
}

// run_with_env executes a command to completion with optional extra `KEY=VAL` environment overrides.
run_with_env :: proc(extra_env: []string, command: ..string) -> int {
	env := _env_with_bundled_odin_root()
	if len(extra_env) > 0 {
		src := env
		if src == nil {
			if cur, eerr := os.environ(context.temp_allocator); eerr == nil {
				src = cur
			}
		}
		merged := make([dynamic]string, 0, len(src) + len(extra_env), context.temp_allocator)
		for kv in src {
			replaced := false
			if eq := strings.index_byte(kv, '='); eq > 0 {
				key := kv[:eq]
				for ekv in extra_env {
					if eeq := strings.index_byte(ekv, '='); eeq > 0 && strings.equal_fold(key, ekv[:eeq]) {
						replaced = true
						break
					}
				}
			}
			if !replaced do append(&merged, kv)
		}
		for ekv in extra_env do append(&merged, ekv)
		env = merged[:]
	}
	p, err := os.process_start({command = command, env = env, stdout = os.stdout, stderr = os.stderr, stdin = os.stdin})
	if err != nil {
		fmt.eprintfln("haati: cannot start %s: %v", command[0], err)
		return -1
	}
	state, werr := os.process_wait(p)
	if werr != nil {
		fmt.eprintfln("haati: wait failed for %s: %v", command[0], werr)
		return -1
	}
	return state.exit_code
}

// run executes a command to completion with this process's stdio, so compiler
// diagnostics and program output reach the terminal unbuffered and in order.
// Returns its exit code, or -1 when it could not start.
run :: proc(command: ..string) -> int {
	return run_with_env(nil, ..command)
}

// run_stdout_to_stderr redirects child stdout to stderr (used by `haati mcp` so
// compiler diagnostics never corrupt JSON-RPC framing on stdout).
run_stdout_to_stderr :: proc(command: ..string) -> int {
	p, err := os.process_start({command = command, env = _env_with_bundled_odin_root(), stdout = os.stderr, stderr = os.stderr, stdin = os.stdin})
	if err != nil {
		fmt.eprintfln("haati: cannot start %s: %v", command[0], err)
		return -1
	}
	state, werr := os.process_wait(p)
	if werr != nil {
		fmt.eprintfln("haati: wait failed for %s: %v", command[0], werr)
		return -1
	}
	return state.exit_code
}

// run_timeout executes a command with a hard timeout so a hung test binary
// or subprocess (and its grandchildren on Windows via Job Object) is killed and reaped.
run_timeout :: proc(timeout: time.Duration, command: ..string) -> int {
	p, err := os.process_start({command = command, env = _env_with_bundled_odin_root(), stdout = os.stdout, stderr = os.stderr, stdin = os.stdin})
	if err != nil {
		fmt.eprintfln("haati: cannot start %s: %v", command[0], err)
		return -1
	}
	job := child_job_attach(p)
	state, werr := os.process_wait(p, timeout)
	if werr != nil {
		child_job_kill_and_close(job)
		_ = os.process_kill(p)
		_, _ = os.process_wait(p, 5 * time.Second)
		fmt.eprintfln("haati: %s timed out or wait failed after %v (%v) — killed process", command[0], timeout, werr)
		return -1
	}
	child_job_close(job)
	return state.exit_code
}

// run_test_checked runs the test command via inheritable OS pipes, streaming live
// stdout/stderr while scanning combined output for Tracking_Allocator errors.
run_test_checked :: proc(timeout: time.Duration, command: ..string) -> int {
	stdout_r, stdout_w, oerr := os.pipe()
	if oerr != nil {
		return run_timeout(timeout, ..command)
	}
	defer os.close(stdout_r)

	stderr_r, stderr_w, eerr := os.pipe()
	if eerr != nil {
		os.close(stdout_w)
		return run_timeout(timeout, ..command)
	}
	defer os.close(stderr_r)

	p: os.Process
	job: Child_Job
	{
		defer os.close(stdout_w)
		defer os.close(stderr_w)
		perr: os.Error
		p, perr = os.process_start({command = command, env = _env_with_bundled_odin_root(), stdout = stdout_w, stderr = stderr_w, stdin = os.stdin})
		if perr != nil {
			fmt.eprintfln("haati: cannot start %s: %v", command[0], perr)
			return -1
		}
		job = child_job_attach(p)
	}
	defer child_job_close(job)

	captured := make([dynamic]byte, 0, 16 * 1024, context.temp_allocator)
	start_tick := time.tick_now()
	stdout_done, stderr_done, waited: bool
	final_state: os.Process_State
	buf: [4096]byte = ---

	drain_pipe :: proc(pipe: ^os.File, sink: ^os.File, captured: ^[dynamic]byte, buf: []byte) -> (did_work: bool, done: bool) {
		for {
			has_data, herr := os.pipe_has_data(pipe)
			if herr != nil {
				return did_work, true
			}
			if !has_data {
				return did_work, false
			}
			n, rerr := os.read(pipe, buf)
			if n > 0 {
				_, _ = os.write(sink, buf[:n])
				append(captured, ..buf[:n])
				did_work = true
			}
			if rerr != nil {
				return did_work, true
			}
		}
	}

	for !stdout_done || !stderr_done {
		did_work := false
		if !stdout_done {
			w, d := drain_pipe(stdout_r, os.stdout, &captured, buf[:])
			if w do did_work = true
			if d do stdout_done = true
		}
		if !stderr_done {
			w, d := drain_pipe(stderr_r, os.stderr, &captured, buf[:])
			if w do did_work = true
			if d do stderr_done = true
		}
		if stdout_done && stderr_done do break

		if !waited {
			st, werr := os.process_wait(p, 0)
			if werr == nil {
				waited = true
				final_state = st
			} else if werr != .Timeout {
				waited = true
				fmt.eprintfln("haati: wait failed for %s: %v", command[0], werr)
				return -1
			}
		} else if !did_work {
			break
		}

		if !waited && time.tick_since(start_tick) > timeout {
			child_job_kill_and_close(job)
			job = nil
			_ = os.process_kill(p)
			_, _ = os.process_wait(p, 5 * time.Second)
			fmt.eprintfln("haati: %s timed out after %v — killed process", command[0], timeout)
			return -1
		}
		if !did_work && !waited {
			time.sleep(2 * time.Millisecond)
		}
	}

	if !waited {
		rem := max(timeout - time.tick_since(start_tick), time.Second)
		st, werr := os.process_wait(p, rem)
		if werr != nil {
			child_job_kill_and_close(job)
			job = nil
			_ = os.process_kill(p)
			_, _ = os.process_wait(p, 5 * time.Second)
			fmt.eprintfln("haati: %s timed out or wait failed after %v (%v) — killed process", command[0], timeout, werr)
			return -1
		}
		final_state = st
	}

	if final_state.exit_code != 0 {
		return final_state.exit_code
	}
	txt := string(captured[:])
	if strings.contains(txt, "+++ bad free") || strings.contains(txt, "+++ leak") {
		fmt.eprintln("haati: test runner reported Tracking_Allocator errors (+++ bad free / +++ leak) — failing test gate!")
		return 1
	}
	return 0
}

// run_env is `run` with an explicit environment, for launching the editor
// with the variables it reads back (MH_LAUNCH, see launch_editor).
run_env :: proc(env: []string, command: ..string) -> int {
	p, err := os.process_start({command = command, env = _env_with_bundled_odin_root(env), stdout = os.stdout, stderr = os.stderr, stdin = os.stdin})
	if err != nil {
		fmt.eprintfln("haati: cannot start %s: %v", command[0], err)
		return -1
	}
	state, werr := os.process_wait(p)
	if werr != nil {
		fmt.eprintfln("haati: wait failed for %s: %v", command[0], werr)
		return -1
	}
	return state.exit_code
}

// spawn_detached_env_pid starts `command` without waiting on its lifetime and returns
// its OS PID so Seamless Doppelganger can detect premature child exit within 25 ms.
spawn_detached_env_pid :: proc(env: []string, command: ..string) -> (pid: int, ok: bool) {
	p, err := os.process_start({command = command, env = _env_with_bundled_odin_root(env)})
	if err != nil {
		fmt.eprintfln("haati: cannot start detached %s: %v", command[0], err)
		return 0, false
	}
	_, _ = os.process_wait(p, 0)
	return p.pid, true
}

// spawn_detached_env starts `command` without waiting on its lifetime, used during
// Relaunch so the `mh_relaunch` helper can exit immediately after SHM handoff
// instead of staying OS-locked for the entire life of the new editor session.
spawn_detached_env :: proc(env: []string, command: ..string) -> bool {
	_, ok := spawn_detached_env_pid(env, ..command)
	return ok
}

// Reports true when `path` exists on disk and is currently write-locked by a running OS process.
file_is_write_locked :: proc(path: string) -> bool {
	if !os.exists(path) || os.is_dir(path) do return false
	when ODIN_OS == .Windows {
		fd, err := os.open(path, {.Write})
		if err != nil do return true
		os.close(fd)
		return false
	} else {
		// On POSIX, opening an active executable for write returns ETXTBSY on Linux,
		// whereas dlopen'd shared libraries are never write-locked (always unlink before replacing).
		if strings.has_suffix(path, ".so") || strings.has_suffix(path, ".dylib") {
			return false
		}
		fd, err := os.open(path, {.Write})
		if err != nil do return true
		os.close(fd)
		return false
	}
}

// run_in_env runs a command in `dir` with an optional custom environment slice.
run_in_env :: proc(dir: string, env: []string, command: ..string) -> int {
	p, err := os.process_start({command = command, working_dir = dir, env = _env_with_bundled_odin_root(env), stdout = os.stdout, stderr = os.stderr, stdin = os.stdin})
	if err != nil {
		fmt.eprintfln("haati: cannot start %s in %s: %v", command[0], dir, err)
		return -1
	}
	state, werr := os.process_wait(p)
	if werr != nil {
		fmt.eprintfln("haati: wait failed for %s: %v", command[0], werr)
		return -1
	}
	return state.exit_code
}

// run_in is `run` with a working directory, for the vendored library builds
// that only work from their own source folder.
run_in :: proc(dir: string, command: ..string) -> int {
	return run_in_env(dir, nil, ..command)
}

// step runs a command and reports failure with the stage that failed, so a
// broken chain names its own broken link.
step :: proc(what: string, command: ..string) -> bool {
	if code := run(..command); code != 0 {
		fmt.eprintfln("haati: %s failed (exit %d)", what, code)
		return false
	}
	return true
}

// _bundled_tools_path resolves `<repo>/tools/...` so the bundled standalone
// toolchain (`tools/odin`, `tools/shader_tools`) always takes priority over
// global PATH or external ODIN_ROOT installs.
@(private = "package")
_bundled_tools_path :: proc(parts: ..string) -> (string, bool) {
	base := ""
	if root, ok := repo_root(); ok {
		base = root
	}
	seg := make([dynamic]string, 0, len(parts) + 2, context.temp_allocator)
	if base != "" do append(&seg, base)
	append(&seg, "tools")
	append(&seg, ..parts)
	cand, err := filepath.join(seg[:], context.temp_allocator)
	if err == nil && os.exists(cand) do return cand, true
	return "", false
}

@(private = "file")
_resolve_on_path :: proc(tool: string) -> (string, bool) {
	name := strings.concatenate({tool, EXE}, context.temp_allocator)
	path, found := os.lookup_env("PATH", context.temp_allocator)
	if !found do return "", false
	sep := ";" when ODIN_OS == .Windows else ":"
	for dir in strings.split(path, sep, context.temp_allocator) {
		if dir == "" do continue
		p, err := filepath.join({dir, name}, context.temp_allocator)
		if err == nil && os.exists(p) && !os.is_dir(p) do return p, true
	}
	return "", false
}

resolve_system_tool :: proc(tool: string) -> (string, bool) {
	return _resolve_on_path(tool)
}

// Returns `-extra-linker-flags:...` for Linux/SteamOS & macOS RPATHs, symbol export, and Homebrew/system library search paths.
host_extra_linker_flags :: proc(is_shared_lib: bool = false) -> string {
	when ODIN_OS == .Linux {
		parts := make([dynamic]string, 0, 4, context.temp_allocator)
		append(&parts, "-Wl,-rpath,$ORIGIN")
		if !is_shared_lib {
			append(&parts, "-Wl,-export-dynamic")
		}
		if os.is_dir("haati/lib/linux") {
			append(&parts, "-Lhaati/lib/linux", "-Wl,-rpath,haati/lib/linux")
		}
		return fmt.tprintf("-extra-linker-flags:%s", strings.join(parts[:], " ", context.temp_allocator))
	} else when ODIN_OS == .Darwin {
		_ = is_shared_lib
		parts := make([dynamic]string, 0, 8, context.temp_allocator)
		append(&parts, "-Wl,-rpath,@executable_path", "-Wl,-rpath,@executable_path/../Frameworks", "-Wl,-rpath,@loader_path")
		for lib_dir in ([?]string{"haati/lib/darwin", "/opt/homebrew/lib", "/usr/local/lib", "/opt/local/lib"}) {
			if os.is_dir(lib_dir) {
				append(&parts, fmt.tprintf("-L%s", lib_dir), fmt.tprintf("-Wl,-rpath,%s", lib_dir))
			}
		}
		return fmt.tprintf("-extra-linker-flags:%s", strings.join(parts[:], " ", context.temp_allocator))
	} else {
		_ = is_shared_lib
		return ""
	}
}

// Re-signs Mach-O binaries/dylibs/bundles ad-hoc on Apple Silicon & Intel macOS so `amfid` never sends SIGKILL.
adhoc_codesign_darwin :: proc(target_path: string) {
	when ODIN_OS == .Darwin {
		if target_path == "" || !os.exists(target_path) do return
		if !os.exists("/usr/bin/codesign") do return
		p, err := os.process_start({
			command = {"/usr/bin/codesign", "--force", "--deep", "-s", "-", target_path},
		})
		if err == nil {
			_, _ = os.process_wait(p)
		}
	} else {
		_ = target_path
	}
}

@(private = "file")
_resolve_tool :: proc(tool, bundled_subdir, env_var: string, check_odin_root := false) -> (string, bool) {
	name := strings.concatenate({tool, EXE}, context.temp_allocator)
	if bundled_subdir != "" {
		if bundled, ok := _bundled_tools_path(bundled_subdir, name); ok && !os.is_dir(bundled) {
			return bundled, true
		}
	}
	if env_var != "" {
		if custom_dir, custom_ok := os.lookup_env(env_var, context.temp_allocator); custom_ok && custom_dir != "" {
			cand, cerr := filepath.join({custom_dir, name}, context.temp_allocator)
			if cerr == nil && os.exists(cand) && !os.is_dir(cand) do return cand, true
		}
	}
	if check_odin_root {
		root_bin, _ := filepath.join({ODIN_ROOT, name}, context.temp_allocator)
		if os.exists(root_bin) && !os.is_dir(root_bin) do return root_bin, true
	}
	return _resolve_on_path(tool)
}

// have reports whether a tool is available via bundled tools/, env override, ODIN_ROOT, or PATH.
have :: proc(tool: string) -> bool {
	if tool == "odin" {
		_, ok := _resolve_tool("odin", "odin", "", true)
		return ok
	}
	_, ok := resolve_shader_tool(tool)
	return ok
}

// resolve_shader_tool locates a CLI executable first in bundled `tools/shader_tools/`,
// then under MH_SHADER_TOOLS_DIR, and finally on PATH.
resolve_shader_tool :: proc(tool: string) -> (string, bool) {
	return _resolve_tool(tool, "shader_tools", "MH_SHADER_TOOLS_DIR", false)
}

// odin_bin resolves the Odin compiler binary: bundled `tools/odin/` first,
// then ODIN_ROOT, then PATH.
odin_bin :: proc() -> string {
	if p, ok := _resolve_tool("odin", "odin", "", true); ok {
		return p
	}
	return "odin"
}

// newer_than reports whether `out` exists and was written after `src`. False
// when either cannot be read, so an unreadable file rebuilds rather than
// silently keeping stale output.
newer_than :: proc(out, src: string) -> bool {
	out_t, oerr := os.modification_time_by_path(out)
	if oerr != nil do return false
	src_t, serr := os.modification_time_by_path(src)
	if serr != nil do return false
	return time.diff(src_t, out_t) > 0
}

// The Odin installation's vendor/ tree, preferring bundled `tools/odin/vendor/`
// before falling back to compile-time `ODIN_ROOT/vendor/`.
odin_vendor :: proc(rest: ..string) -> string {
	parts := make([dynamic]string, context.temp_allocator)
	if bundled_vendor, ok := _bundled_tools_path("odin", "vendor"); ok {
		append(&parts, bundled_vendor)
	} else {
		append(&parts, ODIN_ROOT, "vendor")
	}
	append(&parts, ..rest)
	joined, _ := filepath.join(parts[:], context.temp_allocator)
	return joined
}

// The repo root, found by walking up for the haati/ (or legacy moonhug/)
// folder every path here is relative to. Commands run from the root whatever directory invoked them.
repo_root :: proc() -> (root: string, ok: bool) {
	dir, err := os.get_working_directory(context.temp_allocator)
	if err != nil do return "", false
	for {
		for marker_name in ([?]string{"haati", "moonhug"}) {
			marker, jerr := filepath.join({dir, marker_name}, context.temp_allocator)
			if jerr == nil && os.is_dir(marker) do return dir, true
		}
		prev_alloc := context.allocator
		context.allocator = context.temp_allocator
		parent := filepath.dir(dir)
		context.allocator = prev_alloc
		if parent == dir do return "", false // filesystem root
		dir = parent
	}
}

chdir_repo_root :: proc() -> bool {
	root, ok := repo_root()
	if !ok {
		fmt.eprintln("haati: cannot find the repo root (no haati/ folder at or above the working directory)")
		return false
	}
	if err := os.set_working_directory(root); err != nil {
		fmt.eprintfln("haati: cannot enter repo root %s: %v", root, err)
		return false
	}
	return true
}
