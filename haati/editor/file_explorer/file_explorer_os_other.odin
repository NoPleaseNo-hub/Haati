#+build !windows
package file_explorer

import "core:fmt"
import "core:os"
import "core:strings"
import engine "haati:engine"

@(private)
_os_copy_file_fast :: proc(src_path, target_path: string) -> bool {
	return false
}

@(private = "file")
_spawn_detached_ide :: proc(root: string, cmd: []string) -> bool {
	return engine.bg_process_spawn_detached(root, cmd)
}

@(private = "file")
_try_macos_app_bundle :: proc(app_paths: []string, args: []string, root: string) -> bool {
	when ODIN_OS == .Darwin {
		for app in app_paths {
			if app == "" || !os.is_dir(app) do continue
			cmd := make([dynamic]string, 0, len(args) + 4, context.temp_allocator)
			append(&cmd, "/usr/bin/open", "-a", app, "--args")
			for a in args do append(&cmd, a)
			if _spawn_detached_ide(root, cmd[:]) do return true
		}
		return false
	} else {
		_ = app_paths
		_ = args
		_ = root
		return false
	}
}

@(private)
_os_launch_external_ide :: proc(preset: External_IDE_Preset, custom_exe, root, file: string, line: int) -> bool {
	goto_arg := line > 1 ? fmt.tprintf("%s:%d", file, line) : file
	line_str := fmt.tprintf("%d", max(line, 1))

	try_bins :: proc(bins: []string, args: []string, root: string) -> bool {
		for bin in bins {
			if bin == "" do continue
			if strings.has_suffix(bin, ".app") {
				if _try_macos_app_bundle({bin}, args, root) do return true
				continue
			}
			if strings.contains_rune(bin, '/') {
				if !os.exists(bin) || os.is_dir(bin) do continue
			} else {
				if _, ok := engine.resolve_host_tool(bin, "", "", false); !ok do continue
			}
			cmd := make([dynamic]string, 0, len(args) + 1, context.temp_allocator)
			append(&cmd, bin)
			for a in args do append(&cmd, a)
			if _spawn_detached_ide(root, cmd[:]) do return true
		}
		return false
	}

	vscode_bins := [?]string{
		"code",
		"/usr/bin/code",
		"/usr/local/bin/code",
		"/opt/homebrew/bin/code",
		"/Applications/Visual Studio Code.app/Contents/Resources/app/bin/code",
		"/Applications/Visual Studio Code.app",
	}
	cursor_bins := [?]string{
		"cursor",
		"/usr/bin/cursor",
		"/usr/local/bin/cursor",
		"/opt/homebrew/bin/cursor",
		"/Applications/Cursor.app/Contents/Resources/app/bin/cursor",
		"/Applications/Cursor.app",
	}
	agy_bins := [?]string{
		"antigravity",
		"agy",
		"/usr/local/bin/antigravity",
		"/usr/local/bin/agy",
		"/opt/homebrew/bin/antigravity",
		"/opt/homebrew/bin/agy",
		"/Applications/Antigravity.app/Contents/Resources/app/bin/antigravity",
		"/Applications/Antigravity.app",
	}
	rider_bins := [?]string{
		"rider",
		"/opt/rider/bin/rider.sh",
		"/usr/local/bin/rider",
		"/Applications/Rider.app/Contents/MacOS/rider",
		"/Applications/Rider.app",
	}

	switch preset {
	case .Custom:
		if custom_exe == "" do return false
		lo := strings.to_lower(custom_exe, context.temp_allocator)
		if strings.contains(lo, "code") || strings.contains(lo, "cursor") || strings.contains(lo, "antigravity") || strings.contains(lo, "agy") {
			return try_bins({custom_exe}, {root, "-g", goto_arg}, root)
		}
		if line > 1 {
			return try_bins({custom_exe}, {root, "--line", line_str, file}, root)
		}
		return try_bins({custom_exe}, {root, file}, root)
	case .VS_Code:
		return try_bins(vscode_bins[:], {root, "-g", goto_arg}, root)
	case .Cursor:
		return try_bins(cursor_bins[:], {root, "-g", goto_arg}, root)
	case .Antigravity:
		return try_bins(agy_bins[:], {root, "-g", goto_arg}, root)
	case .Rider:
		args := line > 1 ? ([]string{root, "--line", line_str, file}) : ([]string{root, file})
		return try_bins(rider_bins[:], args, root)
	case .Auto_Detect:
		if custom_exe != "" && _os_launch_external_ide(.Custom, custom_exe, root, file, line) do return true
		if try_bins(agy_bins[:], {root, "-g", goto_arg}, root) do return true
		if try_bins(vscode_bins[:], {root, "-g", goto_arg}, root) do return true
		if try_bins(cursor_bins[:], {root, "-g", goto_arg}, root) do return true
		args := line > 1 ? ([]string{root, "--line", line_str, file}) : ([]string{root, file})
		if try_bins(rider_bins[:], args, root) do return true
		if try_bins({"zed", "kate"}, {goto_arg}, root) do return true
	}
	return false
}
