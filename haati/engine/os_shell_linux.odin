#+build linux
package engine

// Linux / SteamOS desktop integration: FreeDesktop / KDE Plasma 5 & 6 Trash,
// pure-Odin XDG `~/.local/share/Trash` fallback, `xdg-open`, and Dolphin Reveal.

import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:time"

@(private = "file")
_run_shell_sync :: proc(cmd: []string) -> bool {
	if len(cmd) == 0 do return false
	if _, ok := resolve_host_tool(cmd[0], "", "", false); !ok do return false
	p, started := bg_process_start_to_file(".", cmd, nil, "")
	if !started do return false
	exited, code := bg_process_wait(&p, 5000)
	return exited && code == 0
}

// Pure-Odin FreeDesktop XDG Trash spec fallback (`$XDG_DATA_HOME/Trash` or `~/.local/share/Trash`)
// so deleting an asset on minimal Linux / SteamOS containers without `gio` / `kioclient` still trashes safely.
@(private = "file")
_xdg_move_to_trash_fallback :: proc(abs_path: string) -> bool {
	if abs_path == "" || !os.exists(abs_path) do return false
	trash_root := ""
	if xdg, ok := os.lookup_env("XDG_DATA_HOME", context.temp_allocator); ok && xdg != "" {
		trash_root, _ = filepath.join({xdg, "Trash"}, context.temp_allocator)
	} else if home, hok := os.lookup_env("HOME", context.temp_allocator); hok && home != "" {
		trash_root, _ = filepath.join({home, ".local", "share", "Trash"}, context.temp_allocator)
	}
	if trash_root == "" do return false

	files_dir, _ := filepath.join({trash_root, "files"}, context.temp_allocator)
	info_dir, _  := filepath.join({trash_root, "info"}, context.temp_allocator)
	if os.make_directory_all(files_dir) != nil || os.make_directory_all(info_dir) != nil {
		return false
	}

	base := filepath.base(abs_path)
	if base == "" || base == "." || base == "/" do return false

	chosen := base
	dst_file, _ := filepath.join({files_dir, chosen}, context.temp_allocator)
	if os.exists(dst_file) {
		ts := time.now()._nsec / 1_000_000
		chosen = fmt.tprintf("%s_%d", base, ts)
		dst_file, _ = filepath.join({files_dir, chosen}, context.temp_allocator)
	}

	now_utc := time.now()
	y, mon, d := time.date(now_utc)
	hr, min_v, sec := time.clock(now_utc)
	info_txt := fmt.tprintf("[Trash Info]\nPath=%s\nDeletionDate=%04d-%02d-%02dT%02d:%02d:%02d\n",
		abs_path, y, int(mon), d, hr, min_v, sec)
	info_file, _ := filepath.join({info_dir, strings.concatenate({chosen, ".trashinfo"}, context.temp_allocator)}, context.temp_allocator)
	_ = os.write_entire_file(info_file, transmute([]u8)info_txt)

	if os.rename(abs_path, dst_file) == nil {
		return true
	}
	_ = os.remove(info_file)
	return false
}

// Moves a file or folder into the FreeDesktop / SteamOS KDE Plasma 6 (`kioclient`) / GNOME (`gio`) Trash bin.
os_move_to_trash :: proc(path: string) -> bool {
	abs, aerr := filepath.abs(path, context.temp_allocator)
	if aerr != nil do return false
	if _run_shell_sync({"gio", "trash", abs}) do return true
	if _run_shell_sync({"kioclient", "move", abs, "trash:/"}) do return true
	if _run_shell_sync({"kioclient5", "move", abs, "trash:/"}) do return true
	if _run_shell_sync({"trash-put", abs}) do return true
	return _xdg_move_to_trash_fallback(abs)
}

// Opens a file or folder with its default Linux desktop application (`xdg-open`).
os_open_in_os :: proc(path: string) -> bool {
	abs, aerr := filepath.abs(path, context.temp_allocator)
	if aerr != nil do return false
	return bg_process_spawn_detached(".", {"xdg-open", abs})
}

// Reveals (selects) a file or folder in SteamOS KDE Dolphin, falling back to opening the parent folder.
os_reveal_in_os :: proc(path: string) -> bool {
	abs, aerr := filepath.abs(path, context.temp_allocator)
	if aerr != nil do return false
	if _, ok := resolve_host_tool("dolphin", "", "", false); ok {
		if bg_process_spawn_detached(".", {"dolphin", "--select", abs}) {
			return true
		}
	}
	target := abs
	if !os.is_dir(abs) {
		target = filepath.dir(abs)
	}
	return bg_process_spawn_detached(".", {"xdg-open", target})
}

os_shift_key_held :: proc() -> bool { return false }
