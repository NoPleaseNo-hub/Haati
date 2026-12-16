package haati_tool

// Cross-platform one-time native dependency builder (`mh setup`):
//   1. Repairs `haati/packages/*` plugin links (`mklink /J` on Windows, `ln -s` on macOS/Linux).
//   2. Builds Odin's vendored C static libraries (`stb`, `cgltf`, `box2d`) with correct
//      Darwin (`arm64` / `amd64`) and Linux/SteamOS (`x64` / `arm64`) scripts & output paths.
//   3. Builds Haati's Dear ImGui v1.92.8-docking + SDL3 + SDL_GPU3 static archive
//      (`haati/external/odin-imgui/imgui_<os>_<arch>.a`) natively on macOS & SteamOS/Linux
//      with zero Python, GLFW, SDL2, or Vulkan-SDK bloat!

import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strings"

IMGUI_TAG      :: "v1.92.8-docking"
SDL3_HDR_TAG   :: "release-3.4.2"

Vendor_Lib :: struct {
	name:          string,
	artifacts:     []string, // Any existing artifact in this list means "already built"
	dir:           string,
	unix_cmd:      []string,
	win_cmd:       []string,
	note:          string,
	ensure_subdir: string,
}

@(private = "file")
_WIN_BUILD_BAT := [3]string{"cmd", "/C", "build.bat"}
@(private = "file")
_UNIX_BUILD_STB := [2]string{"sh", "build_stb.sh"}
@(private = "file")
_UNIX_BUILD_CGLTF := [2]string{"sh", "build_cgltf.sh"}
@(private = "file")
_UNIX_BUILD_BOX2D := [2]string{"bash", "build_box2d.sh"}
@(private = "file")
_WIN_PREBUILT_NOTE := [4]string{"cmd", "/C", "echo", "prebuilt on Windows"}

vendor_libs :: proc() -> []Vendor_Lib {
	stb_art:   string
	cgltf_art: string
	when ODIN_OS == .Windows {
		stb_art   = "stb/lib/stb_image.lib"
		cgltf_art = "cgltf/lib/cgltf.lib"
	} else when ODIN_OS == .Darwin {
		stb_art   = "stb/lib/darwin/stb_image.a"
		cgltf_art = "cgltf/lib/darwin/cgltf.a"
	} else {
		// Odin's `build_stb.sh` & `build_cgltf.sh` write directly to `../lib/*.a` on Linux!
		stb_art   = "stb/lib/stb_image.a"
		cgltf_art = "cgltf/lib/cgltf.a"
	}

	libs := make([dynamic]Vendor_Lib, context.temp_allocator)
	stb_arts := make([]string, 1, context.temp_allocator)
	stb_arts[0] = stb_art
	cgltf_arts := make([]string, 1, context.temp_allocator)
	cgltf_arts[0] = cgltf_art

	append(&libs,
		Vendor_Lib{
			name          = "stb",
			artifacts     = stb_arts,
			dir           = odin_vendor("stb", "src"),
			unix_cmd      = _UNIX_BUILD_STB[:],
			win_cmd       = _WIN_BUILD_BAT[:],
			note          = "image & font decoding",
			ensure_subdir = ODIN_OS == .Darwin ? odin_vendor("stb", "lib", "darwin") : odin_vendor("stb", "lib"),
		},
		Vendor_Lib{
			name          = "cgltf",
			artifacts     = cgltf_arts,
			dir           = odin_vendor("cgltf", "src"),
			unix_cmd      = _UNIX_BUILD_CGLTF[:],
			win_cmd       = _WIN_BUILD_BAT[:],
			note          = "glTF mesh import",
			ensure_subdir = ODIN_OS == .Darwin ? odin_vendor("cgltf", "lib", "darwin") : odin_vendor("cgltf", "lib"),
		},
	)

	when ODIN_OS != .Windows {
		b2_arts := make([dynamic]string, 0, 2, context.temp_allocator)
		when ODIN_OS == .Darwin {
			when ODIN_ARCH == .arm64 {
				append(&b2_arts, "box2d/lib/box2d_darwin_arm64.a")
			} else {
				append(&b2_arts, "box2d/lib/box2d_darwin_amd64_sse2.a")
			}
		} else {
			when ODIN_ARCH == .arm64 {
				append(&b2_arts, "box2d/lib/box2d_other_arm64.a", "box2d/lib/box2d_other.a")
			} else {
				append(&b2_arts, "box2d/lib/box2d_other_amd64_sse2.a")
			}
		}
		append(&libs, Vendor_Lib{
			name          = "box2d",
			artifacts     = b2_arts[:],
			dir           = odin_vendor("box2d"),
			unix_cmd      = _UNIX_BUILD_BOX2D[:],
			win_cmd       = _WIN_PREBUILT_NOTE[:],
			note          = "2D physics",
			ensure_subdir = odin_vendor("box2d", "lib"),
		})
	}
	return libs[:]
}

odin_imgui_archive_path :: proc() -> string {
	os_part :: "windows" when ODIN_OS == .Windows else ("darwin" when ODIN_OS == .Darwin else "linux")
	arch_part :: "arm64" when ODIN_ARCH == .arm64 else "x64"
	ext_part :: "lib" when ODIN_OS == .Windows else "a"
	return fmt.tprintf("haati/external/odin-imgui/imgui_%s_%s.%s", os_part, arch_part, ext_part)
}

@(private = "file")
_find_sdl3_include_dir :: proc() -> string {
	if custom, ok := os.lookup_env("SDL3_INCLUDE_DIR", context.temp_allocator); ok && custom != "" {
		hdr, _ := filepath.join({custom, "SDL3", "SDL_gpu.h"}, context.temp_allocator)
		if os.exists(hdr) do return custom
	}
	candidates := [?]string{
		"haati/external/odin-imgui/backend_deps/SDL3/include",
		"builds/_imgui_cache/SDL3/include",
		"/opt/homebrew/include",
		"/usr/local/include",
		"/opt/local/include",
		"/usr/include",
		"/usr/include/x86_64-linux-gnu",
		"/usr/include/aarch64-linux-gnu",
	}
	for c in candidates {
		hdr, _ := filepath.join({c, "SDL3", "SDL_gpu.h"}, context.temp_allocator)
		if os.exists(hdr) do return c
	}
	return ""
}

@(private = "file")
_pick_posix_cxx_compiler :: proc() -> (cxx: string, ar_bin: string, ok: bool) {
	ar_path, ar_ok := resolve_system_tool("ar")
	if !ar_ok do return "", "", false
	when ODIN_OS == .Darwin {
		for cand in ([?]string{"clang++", "c++"}) {
			if p, fok := resolve_system_tool(cand); fok do return p, ar_path, true
		}
	} else {
		for cand in ([?]string{"g++", "clang++", "c++"}) {
			if p, fok := resolve_system_tool(cand); fok do return p, ar_path, true
		}
	}
	return "", "", false
}

// Ensures `haati/external/odin-imgui/imgui_<os>_<arch>.(lib|a)` exists, building it natively on macOS & Linux!
ensure_odin_imgui_archive :: proc(force: bool = false) -> bool {
	out_archive := odin_imgui_archive_path()
	if !force && os.exists(out_archive) {
		return true
	}
	when ODIN_OS == .Windows {
		fmt.eprintfln("haati: missing prebuilt %s", out_archive)
		return os.exists(out_archive)
	} else {
		cxx_bin, ar_bin, has_cxx := _pick_posix_cxx_compiler()
		if !has_cxx {
			fmt.eprintln("haati: cannot build Dear ImGui static archive — no C++ compiler (`clang++`/`g++`) or `ar` found on PATH!")
			when ODIN_OS == .Darwin {
				fmt.eprintln("    Install Xcode Command Line Tools: xcode-select --install")
			} else {
				fmt.eprintln("    Install build tools (SteamOS/Arch: `sudo pacman -S base-devel`, Ubuntu: `sudo apt install build-essential`)")
			}
			return false
		}

		cache_root := "builds/_imgui_cache"
		imgui_dir  := "builds/_imgui_cache/imgui"
		if os.is_dir("haati/external/odin-imgui/imgui") {
			imgui_dir = "haati/external/odin-imgui/imgui"
		}
		_ = os.make_directory_all(cache_root)

		imgui_cpp := fmt.tprintf("%s/imgui.cpp", imgui_dir)
		if !os.exists(imgui_cpp) {
			if _, has_git := resolve_system_tool("git"); !has_git {
				fmt.eprintln("haati: `git` is required once to fetch Dear ImGui v1.92.8-docking C++ sources")
				return false
			}
			fmt.printfln("  imgui   fetching Dear ImGui %s (shallow)...", IMGUI_TAG)
			if os.exists(imgui_dir) && _unlink_all_junctions_under(imgui_dir) {
				_ = os.remove_all(imgui_dir)
			}
			if run("git", "clone", "--depth", "1", "--branch", IMGUI_TAG, "https://github.com/ocornut/imgui.git", imgui_dir) != 0 {
				fmt.eprintln("  imgui   FAILED to clone Dear ImGui repository")
				return false
			}
		}

		sdl_inc := _find_sdl3_include_dir()
		if sdl_inc == "" {
			if _, has_git := resolve_system_tool("git"); !has_git {
				fmt.eprintln("haati: SDL3 headers (`SDL3/SDL_gpu.h`) not found and `git` unavailable to fetch them")
				return false
			}
			sdl_clone_dir := "builds/_imgui_cache/SDL3"
			fmt.printfln("  imgui   fetching SDL3 %s headers (shallow)...", SDL3_HDR_TAG)
			if os.exists(sdl_clone_dir) && _unlink_all_junctions_under(sdl_clone_dir) {
				_ = os.remove_all(sdl_clone_dir)
			}
			if run("git", "clone", "--depth", "1", "--branch", SDL3_HDR_TAG, "https://github.com/libsdl-org/SDL.git", sdl_clone_dir) != 0 {
				fmt.eprintln("  imgui   FAILED to fetch SDL3 headers")
				return false
			}
			sdl_inc = "builds/_imgui_cache/SDL3/include"
		}

		obj_dir := "builds/_imgui_cache/obj"
		if os.exists(obj_dir) && _unlink_all_junctions_under(obj_dir) {
			_ = os.remove_all(obj_dir)
		}
		_ = os.make_directory_all(obj_dir)

		cpp_sources := [?]string{
			fmt.tprintf("%s/imgui.cpp", imgui_dir),
			fmt.tprintf("%s/imgui_demo.cpp", imgui_dir),
			fmt.tprintf("%s/imgui_draw.cpp", imgui_dir),
			fmt.tprintf("%s/imgui_tables.cpp", imgui_dir),
			fmt.tprintf("%s/imgui_widgets.cpp", imgui_dir),
			fmt.tprintf("%s/backends/imgui_impl_sdl3.cpp", imgui_dir),
			fmt.tprintf("%s/backends/imgui_impl_sdlgpu3.cpp", imgui_dir),
			"haati/external/odin-imgui/dcimgui/dcimgui_nodefaultargfunctions.cpp",
			"haati/external/odin-imgui/dcimgui/dcimgui_nodefaultargfunctions_internal.cpp",
		}

		fmt.printfln("  imgui   compiling %s (%s)...", out_archive, filepath.base(cxx_bin))
		obj_files := make([dynamic]string, 0, len(cpp_sources), context.temp_allocator)
		for src_path in cpp_sources {
			if !os.exists(src_path) {
				fmt.eprintfln("  imgui   missing source file: %s", src_path)
				return false
			}
			stem := strings.trim_suffix(filepath.base(src_path), ".cpp")
			obj_out := fmt.tprintf("%s/%s.o", obj_dir, stem)

			cc_cmd := make([dynamic]string, 0, 24, context.temp_allocator)
			append(
				&cc_cmd,
				cxx_bin,
				"-DIMGUI_DISABLE_OBSOLETE_FUNCTIONS",
				"-DIMGUI_IMPL_API=extern\"C\"",
				"-fPIC",
				"-fno-exceptions",
				"-fno-rtti",
				"-fno-threadsafe-statics",
				"-std=c++11",
				"-O3",
				fmt.tprintf("-I%s", imgui_dir),
				fmt.tprintf("-I%s/backends", imgui_dir),
				"-Ihaati/external/odin-imgui/dcimgui",
				fmt.tprintf("-I%s", sdl_inc),
			)
			when ODIN_OS == .Darwin {
				when ODIN_ARCH == .arm64 {
					append(&cc_cmd, "-arch", "arm64", "-mmacosx-version-min=11.0")
				} else {
					append(&cc_cmd, "-arch", "x86_64", "-mmacosx-version-min=11.0")
				}
			}
			append(&cc_cmd, "-c", src_path, "-o", obj_out)
			if run(..cc_cmd[:]) != 0 {
				fmt.eprintfln("  imgui   FAILED compiling %s", src_path)
				return false
			}
			append(&obj_files, obj_out)
		}

		if os.exists(out_archive) {
			_ = os.remove(out_archive)
		}
		ar_cmd := make([dynamic]string, 0, len(obj_files) + 3, context.temp_allocator)
		append(&ar_cmd, ar_bin, "rcs", out_archive)
		append(&ar_cmd, ..obj_files[:])
		if run(..ar_cmd[:]) != 0 || !os.exists(out_archive) {
			fmt.eprintfln("  imgui   FAILED archiving %s", out_archive)
			return false
		}
		return true
	}
}

@(private = "file")
_check_posix_sdl3_runtime :: proc() {
	when ODIN_OS == .Darwin {
		found := false
		for d in ([?]string{"haati/lib/darwin", "/opt/homebrew/lib", "/usr/local/lib", "/opt/local/lib"}) {
			p1 := fmt.tprintf("%s/libSDL3.dylib", d)
			p2 := fmt.tprintf("%s/libSDL3_mixer.dylib", d)
			if os.exists(p1) && os.exists(p2) {
				found = true
				break
			}
		}
		if !found {
			fmt.println("haati: note — SDL3 / SDL3_mixer dylibs not detected in standard paths. Install via Homebrew:\n    brew install sdl3 sdl3_mixer")
		}
	} else when ODIN_OS == .Linux {
		found := false
		for d in ([?]string{"haati/lib/linux", "/usr/lib", "/usr/lib64", "/usr/local/lib", "/usr/lib/x86_64-linux-gnu", "/usr/lib/aarch64-linux-gnu"}) {
			p1 := fmt.tprintf("%s/libSDL3.so", d)
			p2 := fmt.tprintf("%s/libSDL3.so.0", d)
			if os.exists(p1) || os.exists(p2) {
				found = true
				break
			}
		}
		if !found {
			fmt.println("haati: note — libSDL3.so not detected yet. Install SDL3 + SDL3_mixer:\n    SteamOS / Arch:  sudo pacman -S sdl3 sdl3_mixer\n    Ubuntu / Debian: sudo apt install libsdl3-dev libsdl3-mixer-dev")
		}
	}
}

cmd_setup :: proc(args: []string) -> int {
	force := has_flag(args, "--force")
	failed := 0
	built := 0

	// 1. Plugin links first: a clone with broken links cannot build anything.
	links_ok := repair_package_links()
	fmt.println()

	// 2. Build Odin's vendored C libraries (`stb`, `cgltf`, `box2d`) with pinned ODIN_ROOT.
	eff_odin_root := _effective_odin_root()
	env_vars := make([dynamic]string, context.temp_allocator)
	if cur_env, eerr := os.environ(context.temp_allocator); eerr == nil {
		for kv in cur_env {
			if len(kv) >= 10 && strings.equal_fold(kv[:10], "ODIN_ROOT=") do continue
			append(&env_vars, kv)
		}
	}
	append(&env_vars, fmt.tprintf("ODIN_ROOT=%s", eff_odin_root))

	fmt.printfln("haati: vendored libraries under %s", odin_vendor())
	for lib in vendor_libs() {
		already := false
		if !force {
			for rel_a in lib.artifacts {
				if os.exists(odin_vendor(rel_a)) {
					already = true
					break
				}
			}
		}
		if already {
			fmt.printfln("  %-7s already built", lib.name)
			continue
		}
		if !os.is_dir(lib.dir) {
			fmt.eprintfln("  %-7s SKIPPED — %s does not exist in this Odin installation", lib.name, lib.dir)
			continue
		}
		if lib.ensure_subdir != "" {
			_ = os.make_directory_all(lib.ensure_subdir)
		}
		fmt.printfln("  %-7s building (%s)", lib.name, lib.note)
		cmd := lib.unix_cmd
		when ODIN_OS == .Windows do cmd = lib.win_cmd
		if code := run_in_env(lib.dir, env_vars[:], ..cmd); code != 0 {
			fmt.eprintfln("  %-7s FAILED (exit %d)", lib.name, code)
			failed += 1
			continue
		}
		built += 1
	}

	// 3. Build Haati's Dear ImGui + SDL3 + SDL_GPU3 static archive on macOS / Linux.
	imgui_out := odin_imgui_archive_path()
	if !force && os.exists(imgui_out) {
		fmt.printfln("  %-7s already built (%s)", "imgui", imgui_out)
	} else {
		if ensure_odin_imgui_archive(force) {
			built += 1
		} else {
			failed += 1
		}
	}

	fmt.println()
	_check_posix_sdl3_runtime()
	if !have("glslc") || !have("spirv-cross") {
		fmt.println("haati: shader toolchain absent (glslc, spirv-cross) — optional, all .spv (Vulkan) and .msl (Metal) shaders are already precompiled.")
	}
	if failed > 0 {
		fmt.eprintfln("haati: %d native librar%s failed to build", failed, "y" if failed == 1 else "ies")
		return 1
	}
	if !links_ok {
		fmt.eprintln("haati: plugin links are broken, see above")
		return 1
	}
	fmt.printfln("haati: setup complete (%d built). Next: ./haati.sh run (or odin run tools/haati -- run)", built)
	return 0
}
