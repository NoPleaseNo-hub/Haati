package haati_tool

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strconv"
import "core:strings"

COMPILE_MOUNT_MARKER :: "builds/.active_compile_mount"

@(private = "file")
_active_mount_link: string

Compile_Project_Mount :: struct {
	project_dir:          string, // normalized absolute project directory (or "")
	compiled_project_dir: string, // non-empty only when project has .odin code
	slug:                 string,
	link_path:            string,
	collection_flag:      string, // "-collection:project=<abs>" when project_dir != ""
	mounted_by_us:        bool,
	failed:               bool,   // true when lock acquisition or junction creation failed
	owner_pid:            int,
	owner_start_id:       u64,
	lock:                 Compile_Mount_Lock,
}

@(private = "file")
_LAUNCHER_CFG_JSON :: struct {
	last_project_path: string,
}

@(private = "package")
_path_has_cmd_metachars :: proc(p: string) -> bool {
	for i in 0 ..< len(p) {
		switch p[i] {
		case '&', '|', '^', '%', '<', '>', '"', ';', '!', '\r', '\n':
			return true
		}
	}
	return false
}

@(private = "package")
_remove_dir_link_os :: proc(link_path: string) -> bool {
	return os_remove_dir_link_native(link_path)
}

@(private = "package")
_is_safe_package_mount_path :: proc(link_path: string) -> bool {
	if link_path == "" do return false
	norm, _ := strings.replace_all(link_path, "\\", "/", context.temp_allocator)
	if !strings.has_prefix(norm, "haati/packages/") do return false
	rest := norm[len("haati/packages/"):]
	if rest == "" || rest == "." || rest == ".." || strings.contains(rest, "..") || strings.index_byte(rest, '/') >= 0 {
		return false
	}
	return true
}

@(private = "file")
_create_dir_link_os :: proc(link_path, target_dir: string) -> bool {
	abs_target, aerr := filepath.abs(target_dir, context.temp_allocator)
	if aerr != nil || abs_target == "" do abs_target = target_dir
	when ODIN_OS == .Windows {
		win_link, _ := strings.replace_all(link_path, "/", "\\", context.temp_allocator)
		win_target, _ := strings.replace_all(abs_target, "/", "\\", context.temp_allocator)
		if _path_has_cmd_metachars(win_link) || _path_has_cmd_metachars(win_target) {
			fmt.eprintfln("haati: refusing to create junction with unsafe cmd metacharacters: %q -> %q", win_link, win_target)
			return false
		}
		return run("cmd", "/C", "mklink", "/J", win_link, win_target) == 0
	} else {
		return os.symlink(abs_target, link_path) == nil
	}
}

@(private = "file")
_parse_mount_marker :: proc(raw: string) -> (owner_pid: int, owner_start_id: u64, link_path: string) {
	trimmed := strings.trim_space(raw)
	if trimmed == "" do return 0, 0, ""
	lines := strings.split_lines(trimmed, context.temp_allocator)
	if len(lines) >= 3 {
		pid, pid_ok := strconv.parse_int(strings.trim_space(lines[0]))
		st, st_ok := strconv.parse_u64(strings.trim_space(lines[1]))
		lp := strings.trim_space(lines[2])
		if pid_ok && pid > 0 {
			return pid, st_ok ? st : 0, lp
		}
	}
	if len(lines) >= 2 {
		pid, pid_ok := strconv.parse_int(strings.trim_space(lines[0]))
		lp := strings.trim_space(lines[1])
		if pid_ok && pid > 0 {
			return pid, 0, lp
		}
		return 0, 0, strings.trim_space(lines[0])
	}
	return 0, 0, trimmed
}

// Removes any leftover compile-time project junction if a previous `haati` run was
// terminated mid-compile before its defer ran. Acquires the compile-mount lock
// unless `already_locked` is true, so an active sibling build's marker/junction
// is never raced.
sweep_stale_compile_mount :: proc(already_locked: bool = false) -> bool {
	lock: Compile_Mount_Lock
	if !already_locked {
		repo_key, _ := os.get_working_directory(context.temp_allocator)
		lock = compile_mount_lock_acquire(repo_key)
		if lock == nil do return true
	}
	defer if !already_locked do compile_mount_lock_release(lock)

	if !os.exists(COMPILE_MOUNT_MARKER) do return true
	data, err := os.read_entire_file(COMPILE_MOUNT_MARKER, context.temp_allocator)
	if err == nil {
		owner_pid, owner_start_id, stale_link := _parse_mount_marker(string(data))
		if owner_pid > 0 && owner_pid != os.get_pid() && process_matches_identity(owner_pid, owner_start_id) {
			return true
		}
		if stale_link != "" {
			if _active_mount_link != "" && strings.equal_fold(stale_link, _active_mount_link) {
				return true
			}
			if !_is_safe_package_mount_path(stale_link) {
				fmt.eprintfln("haati: refusing to unlink unsafe mount marker path %q", stale_link)
			} else if _, lerr := os.lstat(stale_link, context.temp_allocator); lerr == nil {
				fmt.printfln("haati: removing stale compile project mount %s", stale_link)
				if !_remove_dir_link_os(stale_link) {
					fmt.eprintfln("haati: failed to remove stale compile project mount %s", stale_link)
					return false
				}
			}
		}
	}
	_ = os.remove(COMPILE_MOUNT_MARKER)
	return true
}

@(private = "file")
_slug_from_dir :: proc(dir: string, allocator := context.temp_allocator) -> string {
	clean, _ := filepath.clean(dir, context.temp_allocator)
	name := filepath.base(clean)
	b := strings.builder_make(context.temp_allocator)
	prev_us := false
	for r in name {
		lo := r
		if lo >= 'A' && lo <= 'Z' do lo += 'a' - 'A'
		if (lo >= 'a' && lo <= 'z') || (lo >= '0' && lo <= '9') {
			strings.write_byte(&b, u8(lo))
			prev_us = false
		} else if !prev_us && strings.builder_len(b) > 0 {
			strings.write_byte(&b, '_')
			prev_us = true
		}
	}
	s := strings.trim(strings.to_string(b), "_")
	if len(s) == 0 do return strings.clone("game_project", allocator)
	if s[0] >= '0' && s[0] <= '9' {
		s = strings.concatenate({"p_", s}, context.temp_allocator)
	}
	switch s {
	case "package", "import", "foreign", "when", "if", "else", "for", "switch", "in",
	     "not_in", "do", "case", "break", "continue", "fallthrough", "defer", "return",
	     "proc", "struct", "union", "enum", "bit_set", "bit_field", "map", "dynamic",
	     "auto_cast", "cast", "transmute", "distinct", "opaque", "using", "inline",
	     "no_inline", "size_of", "align_of", "offset_of", "type_of", "typeid", "context",
	     "or_else", "or_return", "or_break", "or_continue", "nil", "true", "false",
	     "matrix", "where", "asm":
		s = strings.concatenate({"pkg_", s}, context.temp_allocator)
	}
	return strings.clone(s, allocator)
}

dir_has_odin_files :: proc(dir: string, depth: int = 0) -> bool {
	if dir == "" || !os.is_dir(dir) do return false
	visited := make(map[string]bool, 32, context.temp_allocator)
	_walk :: proc(cur: string, d: int, visited: ^map[string]bool) -> bool {
		if d > 16 || cur == "" || !os.is_dir(cur) do return false
		target := cur
		if link, lerr := os.read_link(cur, context.temp_allocator); lerr == nil && link != "" {
			if !filepath.is_abs(link) {
				if joined, jerr := filepath.join({filepath.dir(cur), link}, context.temp_allocator); jerr == nil && joined != "" {
					target = joined
				} else {
					target = link
				}
			} else {
				target = link
			}
		}
		canon := target
		if ap, aerr := filepath.abs(target, context.temp_allocator); aerr == nil && ap != "" {
			if cp, cerr := filepath.clean(ap, context.temp_allocator); cerr == nil && cp != "" {
				canon = cp
			} else {
				canon = ap
			}
		}
		norm, _ := strings.replace_all(canon, "\\", "/", context.temp_allocator)
		norm_key := strings.trim_right(norm, "/")
		when ODIN_OS == .Windows {
			key := strings.to_lower(norm_key, context.temp_allocator)
		} else {
			key := norm_key
		}
		if key in visited^ do return false
		visited^[key] = true

		h, err := os.open(cur)
		if err != nil do return false
		entries, rerr := os.read_dir(h, -1, context.temp_allocator)
		os.close(h)
		if rerr != nil do return false
		defer os.file_info_slice_delete(entries, context.temp_allocator)
		for e in entries {
			if strings.has_prefix(e.name, ".") do continue
			if e.type == .Regular {
				if strings.has_suffix(e.name, ".odin") {
					return true
				}
				continue
			}
			if e.type != .Directory && e.type != .Symlink do continue
			switch e.name {
			case "external", "library", "builds", "logs", "UserSettings", "ProjectSettings",
			     "samples", "cache", "Temp", "input_actions", "lib", "tests", "run_configs", "gen":
				continue
			}
			sub, jerr := filepath.join({cur, e.name}, context.temp_allocator)
			if jerr != nil do continue
			if e.type == .Symlink && !os.is_dir(sub) do continue
			if _walk(sub, d + 1, visited) do return true
		}
		return false
	}
	return _walk(dir, depth, &visited)
}

// Resolves which external project directory to compile with for a build command:
// --project=<dir> -> HAATI_PROJECT env -> UserSettings/launcher.json last_project_path.
// When explicit_only is true (e.g. `mh test`), ignores launcher.json and HAATI_PROJECT.
resolve_target_project_dir :: proc(args: []string, explicit_only: bool = false) -> string {
	if has_flag(args, "--project-hub") || has_flag(args, "--no-project") {
		return ""
	}
	raw := flag_value(args, "--project")
	if raw == "" && !explicit_only {
		if env_p, ok := os.lookup_env("HAATI_PROJECT", context.temp_allocator); ok {
			raw = strings.trim_space(env_p)
		}
	}
	if raw == "" && !explicit_only {
		if data, rerr := os.read_entire_file("UserSettings/launcher.json", context.temp_allocator); rerr == nil && len(data) > 0 {
			cfg: _LAUNCHER_CFG_JSON
			if json.unmarshal(data, &cfg, allocator = context.temp_allocator) == nil {
				raw = strings.trim_space(cfg.last_project_path)
			}
		}
	}
	if raw == "" do return ""
	abs_p, aerr := filepath.abs(raw, context.temp_allocator)
	if aerr != nil || abs_p == "" || !os.is_dir(abs_p) do return ""
	norm, _ := strings.replace_all(abs_p, "\\", "/", context.temp_allocator)
	return strings.trim_right(norm, "/")
}

mount_project_for_compile :: proc(args: []string, explicit_only: bool = false) -> Compile_Project_Mount {
	repo_key, _ := os.get_working_directory(context.temp_allocator)
	lock := compile_mount_lock_acquire(repo_key)
	if lock == nil {
		fmt.eprintln("haati: timed out waiting for compile-mount lock — refusing unlocked mount")
		return Compile_Project_Mount{failed = true}
	}
	_ = sweep_stale_compile_mount(already_locked = true)
	explicit_proj := strings.trim_space(flag_value(args, "--project"))
	proj_dir := resolve_target_project_dir(args, explicit_only)
	if proj_dir == "" {
		compile_mount_lock_release(lock)
		if explicit_proj != "" && !has_flag(args, "--project-hub") && !has_flag(args, "--no-project") {
			fmt.eprintfln("haati: error — --project directory does not exist: %q", explicit_proj)
			return Compile_Project_Mount{failed = true}
		}
		return {}
	}

	// Refuse self-referential / engine-tree mounts (e.g. `--project=.`, `--project=haati`, an ancestor
	// of the engine root, or an NTFS junction/symlink resolving into or above the engine root) which
	// would create a cyclic NTFS junction inside `haati/packages/`.
	_resolve_real_cli :: proc(p: string) -> string {
		clean_dev :: proc(s: string) -> (string, bool) {
			t := strings.trim_space(s)
			when ODIN_OS == .Windows {
				if len(t) >= 4 && (t[0] == '\\' || t[0] == '/') && (t[3] == '\\' || t[3] == '/') &&
				   (((t[1] == '\\' || t[1] == '/') && (t[2] == '?' || t[2] == '.')) || (t[1] == '?' && t[2] == '?')) {
					rest := t[4:]
					if len(rest) >= 4 && strings.equal_fold(rest[:3], "unc") && (rest[3] == '\\' || rest[3] == '/') {
						return strings.concatenate({"//", rest[4:]}, context.temp_allocator), true
					}
					if len(rest) >= 3 && ((rest[0] >= 'a' && rest[0] <= 'z') || (rest[0] >= 'A' && rest[0] <= 'Z')) &&
					   rest[1] == ':' && (rest[2] == '\\' || rest[2] == '/') {
						return rest, true
					}
					return "", false
				}
			}
			return t, true
		}
		t, ok_d := clean_dev(p)
		if !ok_d || t == "" do return ""
		norm, _ := strings.replace_all(t, "\\", "/", context.temp_allocator)
		when ODIN_OS == .Windows {
			is_drv_abs := len(norm) >= 3 && norm[1] == ':' && norm[2] == '/'
			is_unc_abs := strings.has_prefix(norm, "//")
			if !is_drv_abs && !is_unc_abs {
				wd, werr := os.get_working_directory(context.temp_allocator)
				if werr != nil || wd == "" do return ""
				wd_c, ok_wd := clean_dev(wd)
				if !ok_wd || wd_c == "" do return ""
				wd_n, _ := strings.replace_all(wd_c, "\\", "/", context.temp_allocator)
				wd_n = strings.trim_right(wd_n, "/")
				if len(norm) >= 1 && norm[0] == '/' {
					if len(wd_n) >= 2 && wd_n[1] == ':' {
						norm = strings.concatenate({wd_n[:2], norm}, context.temp_allocator)
					} else {
						return ""
					}
				} else if len(norm) >= 2 && norm[1] == ':' {
					if len(wd_n) >= 2 && strings.equal_fold(norm[:2], wd_n[:2]) {
						norm = len(norm) > 2 ? strings.concatenate({wd_n, "/", norm[2:]}, context.temp_allocator) : wd_n
					} else {
						return ""
					}
				} else {
					norm = strings.concatenate({wd_n, "/", norm}, context.temp_allocator)
				}
			}
		} else {
			if !strings.has_prefix(norm, "/") {
				wd, werr := os.get_working_directory(context.temp_allocator)
				if werr != nil || wd == "" do return ""
				norm = strings.concatenate({strings.trim_right(wd, "/"), "/", norm}, context.temp_allocator)
			}
		}
		split_root :: proc(s: string, segs: ^[dynamic]string) -> string {
			clear(segs)
			root, rest := "/", s
			when ODIN_OS == .Windows {
				if len(s) >= 2 && s[1] == ':' {
					root = strings.concatenate({s[:2], "/"}, context.temp_allocator)
					rest = len(s) > 2 ? strings.trim_left(s[2:], "/") : ""
				} else if strings.has_prefix(s, "//") {
					after := s[2:]
					if s1 := strings.index_byte(after, '/'); s1 > 0 {
						after2 := after[s1 + 1:]
						if s2 := strings.index_byte(after2, '/'); s2 > 0 {
							root = strings.concatenate({"//", after[:s1 + 1 + s2 + 1]}, context.temp_allocator)
							rest = after2[s2 + 1:]
						} else {
							root = strings.concatenate({"//", after, "/"}, context.temp_allocator)
							rest = ""
						}
					}
				}
			} else {
				rest = strings.trim_left(s, "/")
			}
			for seg in strings.split_iterator(&rest, "/") {
				if seg != "" && seg != "." do append(segs, seg)
			}
			return root
		}
		queue := make([dynamic]string, 0, 16, context.temp_allocator)
		root := split_root(norm, &queue)
		cur := root
		hops, idx := 0, 0
		for idx < len(queue) {
			seg := queue[idx]; idx += 1
			if seg == "" || seg == "." do continue
			if seg == ".." {
				if len(cur) > len(root) {
					tr := strings.trim_right(cur, "/")
					if sl := strings.last_index_byte(tr, '/'); sl >= len(root) - 1 {
						cur = sl + 1 <= len(root) ? root : tr[:sl]
					} else {
						cur = root
					}
				}
				continue
			}
			next := strings.has_suffix(cur, "/") \
				? strings.concatenate({cur, seg}, context.temp_allocator) \
				: strings.concatenate({cur, "/", seg}, context.temp_allocator)
			if fi, serr := os.lstat(next, context.temp_allocator); serr == nil {
				is_link := fi.type == .Symlink
				os.file_info_delete(fi, context.temp_allocator)
				if is_link {
					hops += 1
					if hops > 16 do return ""
					tgt, rerr := os.read_link(next, context.temp_allocator)
					if rerr != nil || tgt == "" do return ""
					tgt_c, ok_t := clean_dev(tgt)
					if !ok_t || tgt_c == "" do return ""
					tn, _ := strings.replace_all(tgt_c, "\\", "/", context.temp_allocator)
					tail := make([dynamic]string, 0, len(queue) - idx, context.temp_allocator)
					for k in idx ..< len(queue) do append(&tail, queue[k])
					when ODIN_OS == .Windows {
						t_drive_abs := len(tn) >= 3 && tn[1] == ':' && tn[2] == '/'
						t_unc_abs   := strings.has_prefix(tn, "//")
						t_root_rel  := len(tn) >= 1 && tn[0] == '/' && !t_unc_abs
						if t_drive_abs || t_unc_abs {
							root = split_root(tn, &queue)
						} else if t_root_rel {
							if len(root) >= 2 && root[1] == ':' {
								rooted := strings.concatenate({root[:2], tn}, context.temp_allocator)
								root = split_root(rooted, &queue)
							} else {
								return ""
							}
						} else if len(tn) >= 2 && tn[1] == ':' {
							return ""
						} else {
							comb := strings.has_suffix(cur, "/") \
								? strings.concatenate({cur, tn}, context.temp_allocator) \
								: strings.concatenate({cur, "/", tn}, context.temp_allocator)
							root = split_root(comb, &queue)
						}
					} else {
						if strings.has_prefix(tn, "/") {
							root = split_root(tn, &queue)
						} else {
							comb := strings.has_suffix(cur, "/") \
								? strings.concatenate({cur, tn}, context.temp_allocator) \
								: strings.concatenate({cur, "/", tn}, context.temp_allocator)
							root = split_root(comb, &queue)
						}
					}
					cur = root
					for ts in tail do append(&queue, ts)
					idx = 0
					continue
				}
			}
			cur = next
		}
		return strings.trim_right(cur, "/")
	}
	repo_norm, _ := strings.replace_all(repo_key, "\\", "/", context.temp_allocator)
	repo_norm = strings.trim_right(repo_norm, "/")
	_same_or_inside :: proc(child, parent: string) -> bool {
		if parent == "" do return false
		when ODIN_OS == .Windows {
			if strings.equal_fold(child, parent) do return true
			pref := strings.concatenate({parent, "/"}, context.temp_allocator)
			return len(child) > len(pref) && strings.equal_fold(child[:len(pref)], pref)
		} else {
			if child == parent do return true
			pref := strings.concatenate({parent, "/"}, context.temp_allocator)
			return len(child) > len(pref) && child[:len(pref)] == pref
		}
	}
	real_proj := _resolve_real_cli(proj_dir)
	real_repo := _resolve_real_cli(repo_norm)
	if _same_or_inside(proj_dir, repo_norm) || _same_or_inside(repo_norm, proj_dir) ||
	   real_proj == "" || (real_repo != "" && (_same_or_inside(real_proj, real_repo) || _same_or_inside(real_repo, real_proj))) {
		compile_mount_lock_release(lock)
		fmt.eprintfln("haati: error — --project directory %q cannot be the engine root, inside it, or an ancestor of it", proj_dir)
		return Compile_Project_Mount{failed = true}
	}

	slug := _slug_from_dir(proj_dir, context.temp_allocator)
	// Avoid colliding with any built-in core_components/<slug>, plugins/<slug>,
	// or an existing haati/packages/<slug> pointing elsewhere (e.g. an external
	// project folder named `app`, `audio`, `motion`, `text`, etc.).
	_link_points_to_proj :: proc(link_p, target_dir: string) -> bool {
		resolved, err := os.read_link(link_p, context.temp_allocator)
		if err != nil do return false
		if !filepath.is_abs(resolved) {
			if joined, jerr := filepath.join({PACKAGES_DIR, resolved}, context.temp_allocator); jerr == nil && joined != "" {
				resolved = joined
			}
		}
		abs_r, rerr := filepath.abs(resolved, context.temp_allocator)
		if rerr != nil do abs_r = resolved
		norm_r, _ := strings.replace_all(abs_r, "\\", "/", context.temp_allocator)
		norm_r = strings.trim_right(norm_r, "/")
		when ODIN_OS == .Windows {
			return strings.equal_fold(norm_r, target_dir)
		} else {
			return norm_r == target_dir
		}
	}
	_slug_collides :: proc(cand, target_dir: string) -> bool {
		if os.is_dir(fmt.tprintf("core_components/%s", cand)) || os.is_dir(fmt.tprintf("plugins/%s", cand)) {
			return true
		}
		lp := fmt.tprintf("%s/%s", PACKAGES_DIR, cand)
		if _, lerr := os.lstat(lp, context.temp_allocator); lerr == nil {
			if !os.is_dir(lp) || !_link_points_to_proj(lp, target_dir) {
				return true
			}
		}
		return false
	}
	if _slug_collides(slug, proj_dir) {
		base_slug := fmt.tprintf("proj_%s", slug)
		slug = base_slug
		for suffix := 2; _slug_collides(slug, proj_dir); suffix += 1 {
			slug = fmt.tprintf("%s_%d", base_slug, suffix)
		}
	}
	link_path := fmt.tprintf("%s/%s", PACKAGES_DIR, slug)
	mount := Compile_Project_Mount{
		project_dir     = proj_dir,
		slug            = slug,
		link_path       = link_path,
		collection_flag = fmt.tprintf("-collection:project=%s", proj_dir),
		lock            = lock,
	}

	if !dir_has_odin_files(proj_dir) {
		compile_mount_lock_release(mount.lock)
		mount.lock = nil
		return mount
	}
	mount.compiled_project_dir = proj_dir

	// Existing healthy manual package dir: keep untouched.
	// Remove dangling reparse points before mounting.
	if _, lerr := os.lstat(link_path, context.temp_allocator); lerr == nil {
		if os.is_dir(link_path) {
			return mount
		}
		_ = _remove_dir_link_os(link_path)
	}
	os.make_directory_all(PACKAGES_DIR)
	if _create_dir_link_os(link_path, proj_dir) {
		os.make_directory_all("builds")
		my_pid := os.get_pid()
		my_start := process_start_time_id(my_pid)
		marker_body := fmt.tprintf("%d\n%d\n%s\n", my_pid, my_start, link_path)
		tmp_marker := fmt.tprintf("%s.%d.tmp", COMPILE_MOUNT_MARKER, my_pid)
		if os.write_entire_file(tmp_marker, transmute([]u8)marker_body) == nil {
			_ = os.remove(COMPILE_MOUNT_MARKER)
			if os.rename(tmp_marker, COMPILE_MOUNT_MARKER) != nil {
				_ = os.write_entire_file(COMPILE_MOUNT_MARKER, transmute([]u8)marker_body)
				_ = os.remove(tmp_marker)
			}
		}
		if _active_mount_link != "" do delete(_active_mount_link)
		_active_mount_link = strings.clone(link_path)
		mount.mounted_by_us = true
		mount.owner_pid = my_pid
		mount.owner_start_id = my_start
	} else {
		fmt.eprintfln("haati: error — could not temporarily mount %s -> %s", link_path, proj_dir)
		compile_mount_lock_release(mount.lock)
		mount.lock = nil
		mount.failed = true
	}
	return mount
}

@(private = "file")
_cleanup_project_generated_glue :: proc(dir: string, depth: int = 0) {
	if dir == "" || depth > 6 do return
	h, err := os.open(dir)
	if err != nil do return
	entries, rerr := os.read_dir(h, -1, context.temp_allocator)
	os.close(h)
	if rerr != nil do return
	for e in entries {
		if strings.has_prefix(e.name, ".") do continue
		full, _ := filepath.join({dir, e.name}, context.temp_allocator)
		if e.type == .Directory {
			if strings.equal_fold(e.name, "builds") || strings.equal_fold(e.name, "library") || strings.equal_fold(e.name, "cache") {
				continue
			}
			_cleanup_project_generated_glue(full, depth + 1)
			continue
		}
		if e.type != .Regular do continue
		is_glue := e.name == "components_ext_generated.odin" ||
		           e.name == "unions_generated.odin" ||
		           e.name == "bp_nodes_wrappers_generated.odin" ||
		           e.name == "hot_procs_generated.odin" ||
		           e.name == "type_registration_generated.odin"
		is_glue_meta := e.name == "components_ext_generated.odin.meta" ||
		                e.name == "unions_generated.odin.meta" ||
		                e.name == "bp_nodes_wrappers_generated.odin.meta" ||
		                e.name == "hot_procs_generated.odin.meta" ||
		                e.name == "type_registration_generated.odin.meta"
		if is_glue_meta {
			_ = os.remove(full)
			continue
		}
		if !is_glue do continue
		// Verify generated header before removing so hand-written code can never be deleted.
		if raw, rerr2 := os.read_entire_file(full, context.temp_allocator); rerr2 == nil {
			head := string(raw[:min(len(raw), 160)])
			if strings.contains(head, "Code generated") || strings.contains(head, "Generated by") || strings.contains(head, "DO NOT EDIT") || strings.contains(head, "Do not edit") {
				_ = os.remove(full)
				meta_full := strings.concatenate({full, ".meta"}, context.temp_allocator)
				if os.exists(meta_full) {
					_ = os.remove(meta_full)
				}
			}
		}
	}
}

unmount_project_for_compile :: proc(mount: ^Compile_Project_Mount) {
	if mount == nil do return
	defer {
		compile_mount_lock_release(mount.lock)
		mount.lock = nil
	}
	was_ours := mount.mounted_by_us
	if mount.mounted_by_us && mount.link_path != "" {
		_ = _remove_dir_link_os(mount.link_path)
		mount.mounted_by_us = false
		if _active_mount_link != "" {
			delete(_active_mount_link)
			_active_mount_link = ""
		}
	}
	if was_ours && os.exists(COMPILE_MOUNT_MARKER) {
		if data, err := os.read_entire_file(COMPILE_MOUNT_MARKER, context.temp_allocator); err == nil {
			mpid, mstart, mlink := _parse_mount_marker(string(data))
			if mpid == mount.owner_pid && mstart == mount.owner_start_id && strings.equal_fold(mlink, mount.link_path) {
				_ = os.remove(COMPILE_MOUNT_MARKER)
			}
		}
	}
	// Remove temporary build-time glue emitted inside the external project's `assets/` folder
	// (e.g. `components_ext_generated.odin` referencing engine-only `TypeKey` enum values) BEFORE
	// regenerating engine-only `*_generated.odin` so user scripts never inherit dangling type errors!
	if was_ours && mount.compiled_project_dir != "" {
		if assets_dir, aok := filepath.join({mount.compiled_project_dir, "assets"}, context.temp_allocator); aok == nil {
			_cleanup_project_generated_glue(assets_dir)
		}
		_ = prebuild_for_project("")
	}
}

env_with_compiled_project :: proc(proj_dir: string) -> []string {
	env := make([dynamic]string, context.temp_allocator)
	compiled_keys := [?]string{"MH_COMPILED_PROJECT_DIR"}
	if cur, err := os.environ(context.temp_allocator); err == nil {
		for kv in cur {
			if _env_key_matches(kv, compiled_keys[:]) do continue
			append(&env, kv)
		}
	}
	norm, _ := strings.replace_all(proj_dir, "\\", "/", context.temp_allocator)
	append(&env, fmt.tprintf("MH_COMPILED_PROJECT_DIR=%s", norm))
	return env[:]
}
