package haati_tool

// haati — the repo's build and run entry point.
//
//   odin run tools/haati -- <command>   works anywhere Odin does, no setup
//   make <command>                      the same thing, shorter, if you have make
//
// A tool, not a script: shell scripts need a .sh and a .bat to cover every
// platform, and the two drift. Odin is already a hard dependency of this repo,
// so one program covers all of them — the same reasoning run configs already
// use (haati/editor/runconfig).
//
// The Makefile only FORWARDS to these commands. It holds no build knowledge,
// so there is one definition of how this repo builds and it lives here.
//
// This tool imports nothing from the moonhug collection on purpose: it must
// compile before the repo does, and needs no -collection flag to run.

import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strings"

VERSION :: "0.1.0"

g_cli_args: []string

Command :: struct {
	name:    string,
	summary: string,
	run:     proc(args: []string) -> int,
	// Commands that touch the repo run from its root, so relative paths mean
	// the same thing from any directory. help and setup do not: help needs no
	// repo at all, and setup only builds libraries in the Odin installation.
	in_repo: bool,
}

COMMANDS := []Command {
	{"setup", "build the vendored Odin libraries this repo links against", cmd_setup, true},
	{"run", "build and launch the editor", cmd_run, true},
	{"debug", "build with -debug and launch the editor", cmd_debug, true},
	{"build", "build the editor without launching it (-debug on by default; pass --release to strip symbols, --console)", cmd_build, true},
	{"check", "type-check with compiler ground truth (--fast, --json, --pkg=dir)", cmd_check, true},
	{"overwatch", "build the out-of-process Overwatch flight recorder", cmd_overwatch, true},
	{"app", "build and run the game (packages/app)", cmd_app, true},
	{"package", "package standalone shipping build + .pak archive (--out=dir, --name=App, --scene=path, --console)", cmd_package, true},
	{"scene-info", "print human/AI-readable summary of a binary or JSON .scene file", cmd_scene_info, false},
	{"test", "run the test suite (--stress / --adversarial, --name=pkg.test runs one)", cmd_test, true},
	{"prebuild", "run the code generators only", cmd_prebuild, true},
	{"deps", "gather plugin dependencies into haati.plugin (names: only those)", cmd_deps, true},
	{"migrate-meta", "convert legacy JSON haati_plugin.json & .meta files to Zero-JSON Haati-KV", cmd_migrate_meta, true},
	{"shaders", "recompile the built-in GLSL shaders", cmd_shaders, true},
	{"mcp", "build and run the MCP stdio shim", cmd_mcp, true},
	{"clean", "remove builds/ (--all also removes the library cache)", cmd_clean, true},
	{"help", "list these commands", cmd_help, false},
}

main :: proc() {
	args := os.args[1:]
	if len(args) == 0 {
		os.exit(cmd_help(nil))
	}
	name := args[0]
	for c in COMMANDS {
		if c.name == name {
			// Resolve relative `--project=<dir>` against caller's CWD (`HAATI_CALLER_CWD` from haati.bat/sh,
			// or process CWD when invoked directly) BEFORE `chdir_repo_root()`.
			caller_cwd := strings.trim_space(os.get_env("HAATI_CALLER_CWD", context.temp_allocator))
			cmd_args := make([]string, len(args) - 1, context.temp_allocator)
			copy(cmd_args, args[1:])
			_resolve_rel_path :: proc(raw, caller_cwd: string) -> string {
				if raw == "" || filepath.is_abs(raw) do return raw
				base_raw := raw
				if caller_cwd != "" {
					if joined, jerr := filepath.join({caller_cwd, raw}, context.temp_allocator); jerr == nil && joined != "" {
						base_raw = joined
					}
				}
				if abs_p, aerr := filepath.abs(base_raw, context.temp_allocator); aerr == nil && abs_p != "" {
					if cleaned, cerr := filepath.clean(abs_p, context.temp_allocator); cerr == nil && cleaned != "" {
						abs_p = cleaned
					}
					return abs_p
				}
				return raw
			}
			for i := 0; i < len(cmd_args); i += 1 {
				a := cmd_args[i]
				if (a == "--project" || a == "--out") && i + 1 < len(cmd_args) && !strings.has_prefix(cmd_args[i + 1], "--") {
					raw := strings.trim_space(cmd_args[i + 1])
					if raw != "" {
						cmd_args[i + 1] = _resolve_rel_path(raw, caller_cwd)
					}
					i += 1
					continue
				}
				for flag_pref in ([?]string{"--project=", "--out="}) {
					if !strings.has_prefix(a, flag_pref) do continue
					raw := strings.trim_space(a[len(flag_pref):])
					if raw != "" && !filepath.is_abs(raw) {
						cmd_args[i] = fmt.tprintf("%s%s", flag_pref, _resolve_rel_path(raw, caller_cwd))
					}
					break
				}
			}
			// Also resolve relative positional scene/file paths for `scene-info` against `HAATI_CALLER_CWD`.
			if name == "scene-info" {
				for i := 0; i < len(cmd_args); i += 1 {
					a := cmd_args[i]
					if (a == "--project" || a == "--out") && i + 1 < len(cmd_args) {
						i += 1
						continue
					}
					if a == "" || strings.has_prefix(a, "-") || filepath.is_abs(a) do continue
					cmd_args[i] = _resolve_rel_path(a, caller_cwd)
				}
			}
			if c.in_repo {
				if !chdir_repo_root() do os.exit(1)
				_ = sweep_stale_compile_mount()
				refresh_odin_stamp()
			}
			g_cli_args = cmd_args
			os.exit(c.run(cmd_args))
		}
	}
	fmt.eprintfln("haati: unknown command %q", name)
	cmd_help(nil)
	os.exit(1)
}

cmd_help :: proc(args: []string) -> int {
	fmt.println("haati — Haati Engine build tool")
	fmt.println()
	fmt.println("  odin run tools/haati -- <command>  (no external dependencies)")
	fmt.println("  make <command>                     (same, if you have make)")
	fmt.println()
	for c in COMMANDS {
		fmt.printfln("  %-9s %s", c.name, c.summary)
	}
	fmt.println()
	fmt.println("First time in a fresh clone: run setup, then run.")
	return 0
}

// --- flags -----------------------------------------------------------------

// has_flag reports whether "--name" was passed.
has_flag :: proc(args: []string, name: string) -> bool {
	for a in args do if a == name do return true
	return false
}

// flag_value reads "--name=value" or space-separated "--name value", returning "" when absent.
flag_value :: proc(args: []string, name: string) -> string {
	prefix := strings.concatenate({name, "="}, context.temp_allocator)
	for i := 0; i < len(args); i += 1 {
		a := args[i]
		if strings.has_prefix(a, prefix) do return a[len(prefix):]
		if a == name && i + 1 < len(args) && !strings.has_prefix(args[i + 1], "--") {
			return args[i + 1]
		}
	}
	return ""
}
