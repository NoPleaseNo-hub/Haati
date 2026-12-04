package mh

// Standalone shipping packager (`mh package`): builds optimized `packages/app`
// binary, stages & packs runtime assets into `<name>.pak` via `pack_assets`,
// copies required runtime shared libraries (`.dll` / `.so` / `.dylib`), and emits
// native macOS `<Name>.app` bundles and SteamOS/Linux `<Name>.sh` + `.desktop` launchers.
//
// Imports ONLY `core:*` (never `moonhug:`!).

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strings"

@(private = "file")
_Pkg_Manifest :: struct {
	name:       string,
	main_scene: string,
}

RUNTIME_DLLS := []string{
	"SDL3.dll",
	"SDL3_mixer.dll",
	"libgme.dll",
	"libogg-0.dll",
	"libopus-0.dll",
	"libopusfile-0.dll",
	"libwavpack-1.dll",
	"libxmp.dll",
}

@(private = "file")
_copy_file :: proc(src, dst: string) -> bool {
	data, err := os.read_entire_file(src, context.temp_allocator)
	if err != nil do return false
	when ODIN_OS != .Windows {
		if os.exists(dst) do _ = os.remove(dst)
	}
	return os.write_entire_file(dst, data) == nil
}

@(private = "file")
_chmod_executable_posix :: proc(path: string) {
	when ODIN_OS != .Windows {
		if !os.exists(path) do return
		for bin in ([?]string{"/bin/chmod", "/usr/bin/chmod"}) {
			if os.exists(bin) {
				p, err := os.process_start({command = {bin, "+x", path}})
				if err == nil {
					_, _ = os.process_wait(p)
				}
				break
			}
		}
	} else {
		_ = path
	}
}

@(private = "file")
_matches_runtime_lib_prefix :: proc(name: string) -> bool {
	return strings.has_prefix(name, "libSDL3") ||
		strings.has_prefix(name, "libgme") ||
		strings.has_prefix(name, "libogg") ||
		strings.has_prefix(name, "libopus") ||
		strings.has_prefix(name, "libwavpack") ||
		strings.has_prefix(name, "libxmp")
}

// sync_runtime_dlls copies runtime shared libraries (SDL3, SDL3_mixer, audio codecs)
// into `dst_dir`, skipping files whose size already matches so running builds stay untouched.
sync_runtime_dlls :: proc(dst_dir: string, strict: bool = false, bundle_system_libs: bool = false) -> bool {
	when ODIN_OS == .Windows {
		_ = bundle_system_libs
		os.make_directory_all(dst_dir)
		for dll in RUNTIME_DLLS {
			src := ""
			if os.exists(dll) {
				src = dll
			} else {
				alt := fmt.tprintf("haati/%s", dll)
				if os.exists(alt) {
					src = alt
				}
			}
			if src == "" do continue

			dst := fmt.tprintf("%s/%s", dst_dir, dll)
			src_info, serr := os.stat(src, context.temp_allocator)
			dst_info, derr := os.stat(dst, context.temp_allocator)
			if serr == nil && derr == nil && src_info.size == dst_info.size {
				continue
			}
			if file_is_write_locked(dst) {
				if strict {
					fmt.eprintfln("haati: %s is currently locked and cannot be updated", dst)
					return false
				}
				continue
			}
			if !_copy_file(src, dst) {
				fmt.eprintfln("haati: failed to copy %s -> %s", src, dst)
				if strict do return false
			}
		}
	} else when ODIN_OS == .Linux {
		os.make_directory_all(dst_dir)
		search_dirs := make([dynamic]string, 0, 8, context.temp_allocator)
		append(&search_dirs, "haati/lib/linux", "haati")
		if bundle_system_libs {
			append(
				&search_dirs,
				"/usr/local/lib",
				"/usr/lib",
				"/usr/lib64",
				"/usr/lib/x86_64-linux-gnu",
				"/usr/lib/aarch64-linux-gnu",
			)
		}
		copied_names := make(map[string]bool, 16, context.temp_allocator)
		for src_dir in search_dirs {
			dh, derr := os.open(src_dir)
			if derr != nil do continue
			entries, rerr := os.read_dir(dh, -1, context.temp_allocator)
			os.close(dh)
			if rerr != nil do continue
			for e in entries {
				if e.type == .Directory || copied_names[e.name] do continue
				if !strings.has_suffix(e.name, ".so") && !strings.contains(e.name, ".so.") do continue
				if !_matches_runtime_lib_prefix(e.name) do continue
				src := fmt.tprintf("%s/%s", src_dir, e.name)
				dst := fmt.tprintf("%s/%s", dst_dir, e.name)
				src_info, serr := os.stat(src, context.temp_allocator)
				if serr != nil do continue
				dst_info, dserr := os.stat(dst, context.temp_allocator)
				if dserr == nil && src_info.size == dst_info.size {
					copied_names[strings.clone(e.name, context.temp_allocator)] = true
					continue
				}
				if _copy_file(src, dst) {
					_chmod_executable_posix(dst)
					copied_names[strings.clone(e.name, context.temp_allocator)] = true
				} else if strict {
					fmt.eprintfln("haati: failed to copy %s -> %s", src, dst)
					return false
				}
			}
		}
	} else when ODIN_OS == .Darwin {
		os.make_directory_all(dst_dir)
		search_dirs := make([dynamic]string, 0, 6, context.temp_allocator)
		append(&search_dirs, "haati/lib/darwin", "haati")
		if bundle_system_libs {
			append(&search_dirs, "/opt/homebrew/lib", "/usr/local/lib", "/opt/local/lib")
		}
		copied_names := make(map[string]bool, 16, context.temp_allocator)
		for src_dir in search_dirs {
			dh, derr := os.open(src_dir)
			if derr != nil do continue
			entries, rerr := os.read_dir(dh, -1, context.temp_allocator)
			os.close(dh)
			if rerr != nil do continue
			for e in entries {
				if e.type == .Directory || copied_names[e.name] do continue
				if !strings.has_suffix(e.name, ".dylib") do continue
				if !_matches_runtime_lib_prefix(e.name) do continue
				src := fmt.tprintf("%s/%s", src_dir, e.name)
				dst := fmt.tprintf("%s/%s", dst_dir, e.name)
				src_info, serr := os.stat(src, context.temp_allocator)
				if serr != nil do continue
				dst_info, dserr := os.stat(dst, context.temp_allocator)
				if dserr == nil && src_info.size == dst_info.size {
					copied_names[strings.clone(e.name, context.temp_allocator)] = true
					continue
				}
				if _copy_file(src, dst) {
					_chmod_executable_posix(dst)
					adhoc_codesign_darwin(dst)
					copied_names[strings.clone(e.name, context.temp_allocator)] = true
				} else if strict {
					fmt.eprintfln("haati: failed to copy %s -> %s", src, dst)
					return false
				}
			}
		}
	}
	return true
}

@(private = "file")
_emit_macos_app_bundle :: proc(out_dir, app_name, exe_out, pak_out: string) {
	bundle_dir     := fmt.tprintf("%s/%s.app", out_dir, app_name)
	contents_dir   := fmt.tprintf("%s/Contents", bundle_dir)
	macos_dir      := fmt.tprintf("%s/MacOS", contents_dir)
	resources_dir  := fmt.tprintf("%s/Resources", contents_dir)
	frameworks_dir := fmt.tprintf("%s/Frameworks", contents_dir)
	_ = os.make_directory_all(macos_dir)
	_ = os.make_directory_all(resources_dir)
	_ = os.make_directory_all(frameworks_dir)

	bundle_exe := fmt.tprintf("%s/%s", macos_dir, app_name)
	_ = _copy_file(exe_out, bundle_exe)
	_chmod_executable_posix(bundle_exe)
	// Place `.pak` beside `Contents/MacOS/<AppName>` and in `Contents/Resources/` for CWD-agnostic VFS mounting!
	_ = _copy_file(pak_out, fmt.tprintf("%s/%s.pak", macos_dir, app_name))
	if os.exists("EditorIcon.png") {
		_ = _copy_file("EditorIcon.png", fmt.tprintf("%s/AppIcon.png", resources_dir))
	}
	_ = sync_runtime_dlls(frameworks_dir, false, true)

	plist := fmt.tprintf(
		"<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n" +
		"<!DOCTYPE plist PUBLIC \"-//Apple//DTD PLIST 1.0//EN\" \"http://www.apple.com/DTDs/PropertyList-1.0.dtd\">\n" +
		"<plist version=\"1.0\">\n" +
		"<dict>\n" +
		"\t<key>CFBundleExecutable</key>\n\t<string>%s</string>\n" +
		"\t<key>CFBundleIdentifier</key>\n\t<string>com.haati.%s</string>\n" +
		"\t<key>CFBundleName</key>\n\t<string>%s</string>\n" +
		"\t<key>CFBundlePackageType</key>\n\t<string>APPL</string>\n" +
		"\t<key>CFBundleShortVersionString</key>\n\t<string>1.0.0</string>\n" +
		"\t<key>LSMinimumSystemVersion</key>\n\t<string>11.0</string>\n" +
		"\t<key>NSHighResolutionCapable</key>\n\t<true/>\n" +
		"</dict>\n" +
		"</plist>\n",
		app_name,
		strings.to_lower(app_name, context.temp_allocator),
		app_name,
	)
	_ = os.write_entire_file(fmt.tprintf("%s/Info.plist", contents_dir), transmute([]u8)plist)
	adhoc_codesign_darwin(bundle_dir)
}

@(private = "file")
_emit_linux_steamos_launchers :: proc(out_dir, app_name: string) {
	sh_path := fmt.tprintf("%s/%s.sh", out_dir, app_name)
	sh_src := fmt.tprintf(
		"#!/usr/bin/env sh\n" +
		"set -eu\n" +
		"HERE=\"$(CDPATH= cd -- \"$(dirname -- \"$0\")\" && pwd)\"\n" +
		"export LD_LIBRARY_PATH=\"$HERE:${{LD_LIBRARY_PATH:-}}\"\n" +
		"export SDL_VIDEO_WAYLAND_ALLOW_LIBDECOR=1\n" +
		"cd \"$HERE\"\n" +
		"exec \"$HERE/%s\" \"$@\"\n",
		app_name,
	)
	_ = os.write_entire_file(sh_path, transmute([]u8)sh_src)
	_chmod_executable_posix(sh_path)
	_chmod_executable_posix(fmt.tprintf("%s/%s", out_dir, app_name))

	if os.exists("EditorIcon.png") {
		_ = _copy_file("EditorIcon.png", fmt.tprintf("%s/%s.png", out_dir, app_name))
	}
	desktop_path := fmt.tprintf("%s/%s.desktop", out_dir, app_name)
	desktop_src := fmt.tprintf(
		"[Desktop Entry]\n" +
		"Type=Application\n" +
		"Name=%s\n" +
		"Exec=./%s.sh\n" +
		"Icon=%s\n" +
		"Categories=Game;\n" +
		"Terminal=false\n" +
		"StartupWMClass=%s\n",
		app_name,
		app_name,
		app_name,
		app_name,
	)
	_ = os.write_entire_file(desktop_path, transmute([]u8)desktop_src)
	_chmod_executable_posix(desktop_path)
}

cmd_package :: proc(args: []string) -> int {
	out_dir := flag_value(args, "--out")
	if out_dir == "" do out_dir = "builds/dist"
	app_name := flag_value(args, "--name")
	scene := flag_value(args, "--scene")
	want_console := has_flag(args, "--console")

	mount := mount_project_for_compile(args)
	defer unmount_project_for_compile(&mount)

	src_catalog := "haati/library/catalog.json"
	if mount.project_dir != "" {
		manifest := _Pkg_Manifest{}
		mpath := fmt.tprintf("%s/haati.project", mount.project_dir)
		if mdata, merr := os.read_entire_file(mpath, context.temp_allocator); merr == nil && len(mdata) > 0 {
			_ = json.unmarshal(mdata, &manifest, allocator = context.temp_allocator)
		}
		if app_name == "" {
			if manifest.name != "" {
				app_name = manifest.name
			} else {
				context.allocator = context.temp_allocator
				app_name = filepath.base(mount.project_dir)
			}
		}
		if scene == "" && manifest.main_scene != "" {
			scene = manifest.main_scene
		}
		src_catalog = fmt.tprintf("%s/library/catalog.json", mount.project_dir)
	} else {
		if app_name == "" do app_name = "HaatiGame"
		if scene == "" do scene = "packages/app/assets/demo_menu/menu.scene"
	}

	if !prebuild_for_project(mount.compiled_project_dir) do return 1
	if !shaders_if_available() do return 1
	{
		dll_ext :: ".dll" when ODIN_OS == .Windows else (".dylib" when ODIN_OS == .Darwin else ".so")
		verify_dll := fmt.tprintf("builds/hot_cartridge_pkg_verify%s", dll_ext)
		hot_args := make([dynamic]string, context.temp_allocator)
		append(&hot_args, "--fast", "--release", fmt.tprintf("--out=%s", verify_dll))
		if mount.project_dir != "" {
			append(&hot_args, fmt.tprintf("--project=%s", mount.project_dir))
		}
		cmd_hot_res := hot_build_internal(hot_args[:], manage_mount = false)
		for ext in ([?]string{".dll", ".pdb", ".lib", ".exp", ".rdi", ".dylib", ".so"}) {
			_ = os.remove(fmt.tprintf("builds/hot_cartridge_pkg_verify%s", ext))
		}
		if cmd_hot_res != 0 do return 1
	}

	os.make_directory_all(out_dir)

	exe_out := fmt.tprintf("%s/%s%s", out_dir, app_name, EXE)
	build_cmd := make([dynamic]string, context.temp_allocator)
	append(&build_cmd, odin_bin(), "build", "haati/packages/app", IGNORE_ATTRS, COLLECTION_HAATI, COLLECTION_COMPAT)
	if mount.collection_flag != "" do append(&build_cmd, mount.collection_flag)
	append(&build_cmd, VET, "-o:speed", fmt.tprintf("-out:%s", exe_out))
	when ODIN_OS == .Windows {
		if !want_console {
			append(&build_cmd, "-subsystem:windows")
		}
		if os.exists(WIN_ICON_RC) {
			append(&build_cmd, fmt.tprintf("-resource:%s", WIN_ICON_RC))
		}
	} else {
		_ = want_console
		if lf := host_extra_linker_flags(false); lf != "" {
			append(&build_cmd, lf)
		}
	}
	if !step("shipping executable build", ..build_cmd[:]) do return 1
	adhoc_codesign_darwin(exe_out)

	if !os.exists(src_catalog) {
		fmt.printfln("mh: %s missing — bootstrapping headlessly from .meta files", src_catalog)
	}

	pack_bin, pok := tool_bin("pack_assets", "haati/prebuild/pack_assets", {"haati/engine/catalog"}, COLLECTION_HAATI, COLLECTION_COMPAT)
	if !pok do return 1

	stage_dir := fmt.tprintf("%s/_stage_data", out_dir)
	if os.exists(stage_dir) do os.remove_all(stage_dir)
	defer if os.exists(stage_dir) do os.remove_all(stage_dir)

	pak_out := fmt.tprintf("%s/%s.pak", out_dir, app_name)
	pak_args := make([dynamic]string, context.temp_allocator)
	append(&pak_args, pack_bin)
	if mount.project_dir != "" {
		append(&pak_args, fmt.tprintf("--project=%s", mount.project_dir))
	}
	append(&pak_args, src_catalog, stage_dir, pak_out)
	if scene != "" {
		append(&pak_args, scene)
	}
	if !step("asset pak archive", ..pak_args[:]) {
		return 1
	}

	when ODIN_OS == .Windows {
		if !sync_runtime_dlls(out_dir, strict = true) do return 1
	} else when ODIN_OS == .Linux {
		_ = sync_runtime_dlls(out_dir, false, true)
		_emit_linux_steamos_launchers(out_dir, app_name)
	} else when ODIN_OS == .Darwin {
		_ = sync_runtime_dlls(out_dir, false, true)
		_emit_macos_app_bundle(out_dir, app_name, exe_out, pak_out)
	}

	// Strip debug & linker artifacts from the shipping directory.
	if dh, derr := os.open(out_dir); derr == nil {
		entries, rerr := os.read_dir(dh, -1, context.temp_allocator)
		os.close(dh)
		if rerr == nil {
			strip_exts := []string{".pdb", ".ilk", ".exp", ".lib"}
			for e in entries {
				lower := strings.to_lower(e.name, context.temp_allocator)
				for ext in strip_exts {
					if strings.has_suffix(lower, ext) {
						_ = os.remove(fmt.tprintf("%s/%s", out_dir, e.name))
						break
					}
				}
			}
		}
	}

	fmt.printfln("mh: packaged %s + %s", exe_out, pak_out)
	return 0
}
