package haati_tool

// The repo's own tools (prebuild, the generator pruner, the dependency
// gatherer) compiled once into builds/tools/ and reused while their sources
// are older than the binary. Odin has no build cache, so `odin run`
// recompiled each of them on every command, about 1.5 s per make.
// `mh clean` empties builds/, which is the reset.

import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"
import "core:time"

TOOLS_DIR :: "builds/tools"

// The root of the Odin installation the tools were built with. A tool binary
// whose fingerprint differs from the current Odin root or source tree is rebuilt.
ODIN_STAMP :: TOOLS_DIR + "/.odin-root"

@(private = "package")
_effective_odin_root :: proc() -> string {
	if bundled, ok := _bundled_tools_path("odin"); ok && os.is_dir(bundled) {
		return bundled
	}
	return ODIN_ROOT
}

// Rewrites the stamp when haati runs under a different Odin installation than
// the one the stamp names.
refresh_odin_stamp :: proc() {
	current, err := os.read_entire_file(ODIN_STAMP, context.temp_allocator)
	want := fmt.tprintf("%s\n", _effective_odin_root())
	if err == nil && string(current) == want do return
	os.make_directory_all(TOOLS_DIR)
	_ = os.write_entire_file(ODIN_STAMP, transmute([]byte)want)
}

// The binary for the tool whose package is `src`, built with `args` when it
// is missing or any .odin file under `src` or `deps` was added, removed, or changed.
tool_bin :: proc(name, src: string, deps: []string, args: ..string) -> (bin: string, ok: bool) {
	return tool_bin_ex(name, src, deps, false, ..args)
}

tool_bin_ex :: proc(name, src: string, deps: []string, force_rebuild: bool, args: ..string) -> (bin: string, ok: bool) {
	bin = fmt.tprintf("%s/%s%s", TOOLS_DIR, name, EXE)
	stamp_file := fmt.tprintf("%s/%s.srcstamp", TOOLS_DIR, name)
	fingerprint := _compute_tool_fingerprint(src, deps, args)

	bin_t, berr := os.modification_time_by_path(bin)
	stale := force_rebuild || berr != nil
	if !stale {
		stamp_t, serr := os.modification_time_by_path(ODIN_STAMP)
		if serr != nil || time.diff(bin_t, stamp_t) > 0 do stale = true
	}
	if !stale {
		prev_fp, fperr := os.read_entire_file(stamp_file, context.temp_allocator)
		if fperr != nil || string(prev_fp) != fingerprint do stale = true
	}
	if !stale && _any_odin_newer(src, bin_t) do stale = true
	if !stale do for d in deps do if _any_odin_newer(d, bin_t) { stale = true; break }
	if !stale do return bin, true

	os.make_directory_all(TOOLS_DIR)
	cmd := make([dynamic]string, context.temp_allocator)
	append(&cmd, odin_bin(), "build", src)
	has_vet := false
	for a in args {
		if a == VET do has_vet = true
		append(&cmd, a)
	}
	if !has_vet do append(&cmd, VET)
	append(&cmd, fmt.tprintf("-out:%s", bin))
	if !step(fmt.tprintf("%s build", name), ..cmd[:]) do return bin, false
	_ = os.write_entire_file(stamp_file, transmute([]u8)fingerprint)
	return bin, true
}

// The gen/ folder of every installed package: the generators prebuild
// compiles in (docs/Plugins.md, "Package generators").
package_gen_dirs :: proc() -> []string {
	out := make([dynamic]string, context.temp_allocator)
	handle, err := os.open("haati/packages")
	if err != nil do return out[:]
	defer os.close(handle)
	entries, rerr := os.read_dir(handle, -1, context.temp_allocator)
	if rerr != nil do return out[:]
	for e in entries {
		if strings.has_prefix(e.name, ".") do continue
		gen := fmt.tprintf("haati/packages/%s/gen", e.name)
		if info, serr := os.stat(gen, context.temp_allocator); serr == nil && info.type == .Directory do append(&out, gen)
	}
	return out[:]
}

@(private = "file")
_collect_odin_entries :: proc(dir: string, out: ^[dynamic]string) {
	handle, err := os.open(dir)
	if err != nil do return
	defer os.close(handle)
	entries, rerr := os.read_dir(handle, -1, context.temp_allocator)
	if rerr != nil do return
	for e in entries {
		if strings.has_prefix(e.name, ".") do continue
		full := fmt.tprintf("%s/%s", dir, e.name)
		info, serr := os.stat(full, context.temp_allocator)
		if serr != nil do continue
		if info.type == .Directory {
			_collect_odin_entries(full, out)
			continue
		}
		if strings.has_suffix(e.name, ".odin") {
			append(out, fmt.tprintf("%s|%d|%d", full, info.size, info.modification_time._nsec))
		}
	}
}

@(private = "package")
_compute_tool_fingerprint :: proc(src: string, deps: []string, args: []string) -> string {
	entries := make([dynamic]string, 0, 64, context.temp_allocator)
	_collect_odin_entries(src, &entries)
	for d in deps do _collect_odin_entries(d, &entries)
	slice.sort(entries[:])

	h: u64 = 0xcbf29ce484222325
	feed :: proc(h: ^u64, s: string) {
		for i in 0 ..< len(s) {
			h^ ~= u64(s[i])
			h^ *= 0x100000001b3
		}
		h^ ~= 0x0a
		h^ *= 0x100000001b3
	}
	feed(&h, _effective_odin_root())
	feed(&h, VET)
	for a in args do feed(&h, a)
	for e in entries do feed(&h, e)
	return fmt.tprintf("%d:%016x\n", len(entries), h)
}

// Whether any .odin file under `dir` (links followed) is strictly newer than `t`.
@(private = "package")
_any_odin_newer :: proc(dir: string, t: time.Time) -> bool {
	handle, err := os.open(dir)
	if err != nil do return false
	defer os.close(handle)
	entries, rerr := os.read_dir(handle, -1, context.temp_allocator)
	if rerr != nil do return false
	for e in entries {
		if strings.has_prefix(e.name, ".") do continue
		full := fmt.tprintf("%s/%s", dir, e.name)
		info, serr := os.stat(full, context.temp_allocator) // follows a link
		if serr != nil do continue
		if info.type == .Directory {
			if _any_odin_newer(full, t) do return true
			continue
		}
		if strings.has_suffix(e.name, ".odin") && time.diff(t, info.modification_time) > 0 do return true
	}
	return false
}

@(private = "file")
_collect_prebuild_scan_entries :: proc(dir: string, allow_assets: bool, include_plugin_content: bool, depth: int, out: ^[dynamic]string) {
	if depth > 16 do return
	handle, err := os.open(dir)
	if err != nil do return
	defer os.close(handle)
	entries, rerr := os.read_dir(handle, -1, context.temp_allocator)
	if rerr != nil do return
	for e in entries {
		if strings.has_prefix(e.name, ".") do continue
		full := fmt.tprintf("%s/%s", dir, e.name)
		info, serr := os.stat(full, context.temp_allocator)
		if serr != nil do continue
		if info.type == .Directory {
			switch e.name {
			case "tests", "run_configs", "stencils", "input_actions", "lib",
			     "external", "library", "builds", "logs", "UserSettings", "ProjectSettings", "cache", "Temp":
				continue
			case "samples", "gen":
				if !include_plugin_content do continue
			case "assets":
				if !allow_assets && !include_plugin_content do continue
			}
			_collect_prebuild_scan_entries(full, allow_assets, include_plugin_content, depth + 1, out)
			continue
		}
		if strings.has_suffix(e.name, "_generated.odin") do continue
		track := strings.has_suffix(e.name, ".odin") || e.name == "haati.plugin"
		if !track && include_plugin_content {
			track = strings.has_suffix(e.name, ".meta") ||
			        strings.has_suffix(e.name, ".scene") ||
			        strings.has_suffix(e.name, ".mat") ||
			        strings.has_suffix(e.name, ".bodin")
		}
		if track {
			append(out, fmt.tprintf("%s|%d|%d", full, info.size, info.modification_time._nsec))
		}
	}
}

// Computes an airtight fingerprint of every source/manifest/content file that
// `prebuild` inspects so unchanged consecutive builds skip re-parsing the tree.
@(private = "package")
_compute_prebuild_input_fingerprint :: proc(compiled_project_dir, prebuild_bin: string) -> string {
	entries := make([dynamic]string, 0, 512, context.temp_allocator)
	for root in ([?]string{"haati/editor", "haati/engine", "haati/engine_editor", "haati/hot_scripts"}) {
		_collect_prebuild_scan_entries(root, false, false, 0, &entries)
	}
	_collect_prebuild_scan_entries("haati/packages", true, false, 0, &entries)
	_collect_prebuild_scan_entries("core_components", true, true, 0, &entries)
	_collect_prebuild_scan_entries("plugins", true, true, 0, &entries)
	slice.sort(entries[:])

	h: u64 = 0xcbf29ce484222325
	feed :: proc(h: ^u64, s: string) {
		for i in 0 ..< len(s) {
			h^ ~= u64(s[i])
			h^ *= 0x100000001b3
		}
		h^ ~= 0x0a
		h^ *= 0x100000001b3
	}
	feed(&h, compiled_project_dir)
	if info, serr := os.stat(prebuild_bin, context.temp_allocator); serr == nil {
		feed(&h, fmt.tprintf("bin|%d|%d", info.size, info.modification_time._nsec))
	}
	// Also record exact package link names under haati/packages/ so enabling/disabling
	// a plugin (even an empty dir) invalidates immediately.
	if dh, derr := os.open("haati/packages"); derr == nil {
		defer os.close(dh)
		if pents, rerr := os.read_dir(dh, -1, context.temp_allocator); rerr == nil {
			names := make([dynamic]string, 0, len(pents), context.temp_allocator)
			for pe in pents {
				if strings.has_prefix(pe.name, ".") do continue
				append(&names, pe.name)
			}
			slice.sort(names[:])
			for n in names do feed(&h, fmt.tprintf("pkg:%s", n))
		}
	}
	for e in entries do feed(&h, e)
	return fmt.tprintf("%d:%016x\n", len(entries), h)
}
