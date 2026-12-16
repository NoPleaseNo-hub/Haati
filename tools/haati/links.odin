package haati_tool

// Plugin links. Plugins live in plugins/ and core_components/ at the repository root,
// and a module is enabled by a link to it in haati/packages/ (presence in packages/ is
// the switch, the link avoids a copy). Git stores those links, but a clone
// does not always produce working ones:
//
// - Git for Windows checks links out as plain text files holding the target
//   path when core.symlinks is off, its default without Developer Mode.
// - A link created before its target existed during checkout can be the
//   wrong kind on Windows, or dangle anywhere.
//
// setup repairs both from the index, so the developer never edits a link by
// hand. It never removes a link (that is the enable switch) and never touches
// plugins/ itself.

import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strings"

PACKAGES_DIR :: "haati/packages"

Link_State :: enum {
	Healthy,     // symlink resolving to a directory
	Placeholder, // plain file holding the target path (core.symlinks off)
	Dangling,    // symlink whose target is missing or not a directory
	Directory,   // a real directory in place of the link (hand copy)
	Missing,     // nothing on disk
}

Link_Entry :: struct {
	path:   string, // haati/packages/<name>
	target: string, // what git says the link points to
}

// Every symlink git tracks under packages/, from the index rather than the
// working tree, so a broken checkout still tells us what SHOULD be there.
tracked_links :: proc(allocator := context.temp_allocator) -> []Link_Entry {
	state, out, _, err := os.process_exec({command = {"git", "ls-files", "-s", PACKAGES_DIR}}, allocator)
	if err != nil || state.exit_code != 0 do return nil
	entries := make([dynamic]Link_Entry, allocator)
	text := string(out)
	for line in strings.split_lines_iterator(&text) {
		// "<mode> <hash> <stage>\t<path>"
		if !strings.has_prefix(line, "120000 ") do continue
		tab := strings.index_byte(line, '\t')
		if tab < 0 do continue
		path := line[tab + 1:]
		// The blob holds the target text.
		_, blob, _, berr := os.process_exec({command = {"git", "show", fmt.tprintf(":%s", path)}}, allocator)
		if berr != nil do continue
		append(&entries, Link_Entry{path = path, target = strings.trim_space(string(blob))})
	}
	return entries[:]
}

link_state :: proc(e: Link_Entry) -> Link_State {
	if _, err := os.read_link(e.path, context.temp_allocator); err == nil {
		return .Healthy if os.is_dir(e.path) else .Dangling
	}
	if os.is_dir(e.path) do return .Directory
	if os.exists(e.path) do return .Placeholder
	return .Missing
}

// Recreates one link from the index. Runs after the whole tree exists, so the
// target is present and the link comes out as a directory link.
repair_link :: proc(e: Link_Entry) -> bool {
	// Use lstat so dangling symlinks/junctions (where os.exists returns false) are still unlinked.
	if info, lerr := os.lstat(e.path, context.temp_allocator); lerr == nil {
		removed := false
		if info.type == .Symlink {
			removed = _remove_dir_link_os(e.path) || (os.remove(e.path) == nil)
		} else {
			removed = os.remove(e.path) == nil
		}
		if !removed {
			fmt.eprintfln("  %-16s cannot remove broken entry", e.path)
			return false
		}
	}
	if code := run("git", "checkout", "--", e.path); code != 0 do return false
	return link_state(e) == .Healthy
}

@(private = "file")
_plugin_list_key :: proc(name: string, allocator := context.temp_allocator) -> string {
	when ODIN_OS == .Windows {
		return strings.to_lower(name, allocator)
	} else {
		return strings.clone(name, allocator)
	}
}

@(private = "file")
_read_plugin_name_set :: proc(path: string, allocator := context.temp_allocator) -> map[string]bool {
	data, err := os.read_entire_file(path, context.temp_allocator)
	if err != nil do return nil
	set := make(map[string]bool, 16, allocator)
	text := string(data)
	for raw_line in strings.split_lines_iterator(&text) {
		line := strings.trim_space(raw_line)
		if line == "" || strings.has_prefix(line, "#") do continue
		set[_plugin_list_key(line, allocator)] = true
	}
	return set
}

@(private = "file")
_plugin_is_disabled_by_default :: proc(plug_dir: string) -> bool {
	mpath := fmt.tprintf("%s/haati.plugin", plug_dir)
	data, err := os.read_entire_file(mpath, context.temp_allocator)
	if err != nil do return false
	text := string(data)
	for raw_line in strings.split_lines_iterator(&text) {
		line := strings.trim_space(raw_line)
		if line == "" || line[0] == '#' || line[0] == ';' do continue
		eq := strings.index_byte(line, '=')
		if eq <= 0 do continue
		key := strings.trim_space(line[:eq])
		if key != "disabled_by_default" do continue
		val := strings.trim_space(line[eq + 1:])
		return val == "true" || val == "1"
	}
	return false
}

// Ensures `haati/packages/<module>` links exist for `core_components/*` and
// enabled optional plugins under `plugins/*` (uses `mklink /J` NTFS junctions
// on Windows so zero Developer Mode or admin elevation is ever required, and
// `ln -s` on Unix). Optional plugins listed in `haati/packages/.disabled_plugins`
// or marked `"disabled_by_default": true` (unless listed in `.enabled_plugins`)
// remain unlinked.
ensure_package_links :: proc() -> bool {
	os.make_directory_all(PACKAGES_DIR)

	disabled_set := _read_plugin_name_set(fmt.tprintf("%s/.disabled_plugins", PACKAGES_DIR))
	enabled_set := _read_plugin_name_set(fmt.tprintf("%s/.enabled_plugins", PACKAGES_DIR))

	// Prune dangling symlinks/junctions inside packages/ whose target directory no longer exists.
	if ph, perr := os.open(PACKAGES_DIR); perr == nil {
		if pentries, prerr := os.read_dir(ph, -1, context.temp_allocator); prerr == nil {
			for pe in pentries {
				if strings.has_prefix(pe.name, ".") do continue
				cand := fmt.tprintf("%s/%s", PACKAGES_DIR, pe.name)
				_, lerr := os.read_link(cand, context.temp_allocator)
				is_link := pe.type == .Symlink || lerr == nil
				if !is_link do continue
				if _, sterr := os.stat(cand, context.temp_allocator); sterr != nil && !os.is_dir(cand) {
					_ = _remove_dir_link_os(cand)
				}
			}
		}
		os.close(ph)
	}

	all_ok := true
	for src_root in ([?]string{"core_components", "plugins"}) {
		h, err := os.open(src_root)
		if err != nil do continue
		entries, rerr := os.read_dir(h, -1, context.temp_allocator)
		os.close(h)
		if rerr != nil do continue

		for e in entries {
			if strings.has_prefix(e.name, ".") || e.name == "plugin_example" do continue
			plug_dir := fmt.tprintf("%s/%s", src_root, e.name)
			if !os.is_dir(plug_dir) do continue

			dst_link := fmt.tprintf("%s/%s", PACKAGES_DIR, e.name)
			if src_root == "plugins" {
				key := _plugin_list_key(e.name, context.temp_allocator)
				is_disabled := (key in disabled_set) || (_plugin_is_disabled_by_default(plug_dir) && !(key in enabled_set))
				if is_disabled {
					// If this plugin was previously linked, unlink its junction/symlink cleanly.
					if _, rlerr := os.read_link(dst_link, context.temp_allocator); rlerr == nil {
						_ = _remove_dir_link_os(dst_link)
					} else if linfo, lserr := os.lstat(dst_link, context.temp_allocator); lserr == nil && linfo.type == .Symlink {
						_ = _remove_dir_link_os(dst_link)
					}
					continue
				}
			}
			want_target := plug_dir
			if resolved_src, rserr := os.read_link(plug_dir, context.temp_allocator); rserr == nil && os.is_dir(resolved_src) {
				want_target = resolved_src
			}
			if abs_w, awerr := filepath.abs(want_target, context.temp_allocator); awerr == nil && abs_w != "" {
				want_target = abs_w
			}
			if clean_w, cwerr := filepath.clean(want_target, context.temp_allocator); cwerr == nil && clean_w != "" {
				want_target = clean_w
			}
			want_norm, _ := strings.replace_all(want_target, "\\", "/", context.temp_allocator)
			want_norm = strings.trim_right(want_norm, "/")

			need_create := !os.is_dir(dst_link)
			if !need_create {
				// Retarget stale Windows NTFS junctions / symlinks left behind after copying or relocating a repo.
				if cur_t, rerr := os.read_link(dst_link, context.temp_allocator); rerr == nil && cur_t != "" {
					resolved_cur := cur_t
					if !filepath.is_abs(cur_t) {
						if j, jerr := filepath.join({PACKAGES_DIR, cur_t}, context.temp_allocator); jerr == nil && j != "" {
							resolved_cur = j
						}
					}
					if abs_c, acerr := filepath.abs(resolved_cur, context.temp_allocator); acerr == nil && abs_c != "" {
						resolved_cur = abs_c
					}
					if clean_c, ccerr := filepath.clean(resolved_cur, context.temp_allocator); ccerr == nil && clean_c != "" {
						resolved_cur = clean_c
					}
					cur_norm, _ := strings.replace_all(resolved_cur, "\\", "/", context.temp_allocator)
					cur_norm = strings.trim_right(cur_norm, "/")
					when ODIN_OS == .Windows {
						same_target := strings.equal_fold(cur_norm, want_norm)
					} else {
						same_target := cur_norm == want_norm
					}
					if !same_target {
						_ = _remove_dir_link_os(dst_link)
						need_create = true
					}
				}
			}
			if need_create {
				if info, lerr := os.lstat(dst_link, context.temp_allocator); lerr == nil {
					if info.type == .Symlink {
						_ = _remove_dir_link_os(dst_link)
					} else if info.type != .Directory {
						_ = os.remove(dst_link)
					}
				}
				if !_create_dir_link(dst_link, plug_dir, fmt.tprintf("../../%s/%s", src_root, e.name)) {
					all_ok = false
				}
			}
		}
	}
	return all_ok
}

@(private = "file")
_create_dir_link :: proc(dst_path: string, win_src_rel: string, unix_target: string) -> bool {
	when ODIN_OS == .Windows {
		win_dst, _ := strings.replace_all(dst_path, "/", "\\", context.temp_allocator)
		target_src := win_src_rel
		if resolved, rerr := os.read_link(win_src_rel, context.temp_allocator); rerr == nil && os.is_dir(resolved) {
			target_src = resolved
		} else if abs_p, aerr := filepath.abs(win_src_rel, context.temp_allocator); aerr == nil {
			target_src = abs_p
		}
		win_src, _ := strings.replace_all(target_src, "/", "\\", context.temp_allocator)
		if _path_has_cmd_metachars(win_dst) || _path_has_cmd_metachars(win_src) {
			fmt.eprintfln("haati: refusing to create junction with unsafe cmd metacharacters: %q -> %q", win_dst, win_src)
			return false
		}
		return run("cmd", "/C", "mklink", "/J", win_dst, win_src) == 0
	} else {
		_ = filepath.SEPARATOR
		return run("ln", "-s", unix_target, dst_path) == 0
	}
}

// The setup step. Returns false when a link is still broken afterwards.
repair_package_links :: proc() -> bool {
	links := tracked_links()
	if len(links) == 0 {
		ok := ensure_package_links()
		fmt.printfln("haati: verified local plugin links in %s", PACKAGES_DIR)
		return ok
	}
	fmt.printfln("haati: plugin links in %s", PACKAGES_DIR)

	need_symlinks := false
	broken := 0
	for e in links {
		name := e.path[len(PACKAGES_DIR) + 1:]
		switch link_state(e) {
		case .Healthy:
			fmt.printfln("  %-16s ok -> %s", name, e.target)
		case .Directory:
			// A real folder where the link should be. Deleting it could throw
			// away edits, so it is reported and left alone.
			fmt.eprintfln("  %-16s is a real directory, expected a link to %s (a copy? remove it by hand and rerun)", name, e.target)
			broken += 1
		case .Placeholder, .Dangling, .Missing:
			if !need_symlinks {
				// Only this clone's config, never the user's global git setup.
				need_symlinks = true
				_ = run("git", "config", "core.symlinks", "true")
			}
			if repair_link(e) {
				fmt.printfln("  %-16s repaired -> %s", name, e.target)
			} else {
				fmt.eprintfln("  %-16s BROKEN, could not create the link to %s", name, e.target)
				broken += 1
			}
		}
	}
	if broken > 0 {
		when ODIN_OS == .Windows {
			fmt.eprintln("haati: creating symlinks needs Developer Mode (Settings > For developers) or an elevated shell. Enable it, then rerun: odin run tools/haati -- setup")
		}
		return false
	}
	return true
}
