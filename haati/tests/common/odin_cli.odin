package tests_common

// Cross-platform Odin compiler invocation helpers for tests.
// Replaces duplicated Windows-only `tools/odin/odin.exe` subprocess harnesses
// across `haati/tests` and `haati/tests/adversarial`.

import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "../../engine"

// Returns the bundled Odin compiler binary path (`tools/odin/odin.exe` on Windows,
// `tools/odin/odin` on POSIX), falling back to `engine.resolve_odin_binary`.
bundled_odin_exe :: proc(allocator := context.temp_allocator) -> string {
	exe_name :: "odin.exe" when ODIN_OS == .Windows else "odin"
	eng_r := engine.engine_root(context.temp_allocator)
	if eng_r != "" {
		if bundled, err := filepath.join({eng_r, "tools", "odin", exe_name}, context.temp_allocator); err == nil {
			if os.exists(bundled) && !os.is_dir(bundled) {
				cloned, _ := strings.clone(bundled, allocator)
				return cloned
			}
		}
	}
	return engine.resolve_odin_binary(allocator)
}

// Runs `odin check <pkg_dir> -collection:haati=<eng>/haati [-collection:project=<proj_dir>]
// -no-entry-point -ignore-unknown-attributes -vet-unused` using the bundled compiler.
run_odin_check_pkg_dir :: proc(
	pkg_dir:    string,
	proj_dir:   string = "",
	timeout_ms: u32    = 60000,
	allocator := context.temp_allocator,
) -> (ok: bool, exit_code: int, log_txt: string) {
	eng_r := engine.engine_root(context.temp_allocator)
	odin_bin := bundled_odin_exe(context.temp_allocator)
	if odin_bin == "" {
		msg, _ := strings.clone("bundled odin compiler not found", allocator)
		return false, -1, msg
	}
	haati_dir, _ := filepath.join({eng_r, "haati"}, context.temp_allocator)
	chk_log, _ := filepath.join({pkg_dir, fmt.tprintf("_test_odin_chk_%d.log", os.get_pid())}, context.temp_allocator)
	defer _ = os.remove(chk_log)

	args := make([dynamic]string, 0, 8, context.temp_allocator)
	append(&args, odin_bin, "check", pkg_dir, fmt.tprintf("-collection:haati=%s", haati_dir))
	if proj_dir != "" {
		append(&args, fmt.tprintf("-collection:project=%s", proj_dir))
	}
	append(&args, "-no-entry-point", "-ignore-unknown-attributes", "-vet-unused")

	bp, started := engine.bg_process_start_to_file(eng_r, args[:], nil, chk_log)
	if !started {
		msg, _ := strings.clone("failed to start bundled odin compiler", allocator)
		return false, -1, msg
	}
	exited, code := engine.bg_process_wait(&bp, timeout_ms)
	raw, _ := os.read_entire_file(chk_log, allocator)
	return exited && code == 0, code, string(raw)
}

// Writes `src` into an isolated temporary package folder `<eng>/builds/_test_odin_chk_<tag>_<pid>/<tag>.odin`,
// runs `run_odin_check_pkg_dir` against it, and cleans up the folder before returning.
run_odin_check_source :: proc(
	tag:        string,
	src:        string,
	proj_dir:   string = "",
	timeout_ms: u32    = 60000,
	allocator := context.temp_allocator,
) -> (ok: bool, exit_code: int, log_txt: string) {
	eng_r := engine.engine_root(context.temp_allocator)
	tmp_dir, _ := filepath.join({eng_r, "builds", fmt.tprintf("_test_odin_chk_%s_%d", tag, os.get_pid())}, context.temp_allocator)
	_ = os.remove_all(tmp_dir)
	_ = os.make_directory_all(tmp_dir)
	defer _ = os.remove_all(tmp_dir)

	out_file, _ := filepath.join({tmp_dir, fmt.tprintf("%s.odin", tag)}, context.temp_allocator)
	if os.write_entire_file(out_file, transmute([]u8)src) != nil {
		msg, _ := strings.clone("failed to write temp .odin file", allocator)
		return false, -1, msg
	}
	return run_odin_check_pkg_dir(tmp_dir, proj_dir, timeout_ms, allocator)
}
