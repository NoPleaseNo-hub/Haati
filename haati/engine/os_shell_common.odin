package engine

import "base:intrinsics"
import "core:os"
import "core:path/filepath"
import "core:strings"

OS_Folder_Pick_Callback :: #type proc(userdata: rawptr, selected_dir: string)

@(private = "package")
_os_folder_pick_shutting_down: i32

os_folder_pick_begin_shutdown :: proc() {
	intrinsics.atomic_store_explicit(&_os_folder_pick_shutting_down, 1, .Release)
	when ODIN_OS == .Windows {
		_os_folder_pick_windows_shutdown()
	}
}

// Strips trailing path separators while preserving filesystem roots (`/` and `C:/` or `C:\`).
// Prevents trailing-slash symlink/junction traversal in `os.lstat` (Windows `GetFileAttributesExW` & POSIX `lstat`).
@(private = "package")
_os_trim_trailing_seps :: proc(path: string) -> string {
	t := path
	for len(t) > 1 && (t[len(t) - 1] == '/' || t[len(t) - 1] == '\\') {
		when ODIN_OS == .Windows {
			if len(t) == 3 && t[1] == ':' do break
		}
		t = t[:len(t) - 1]
	}
	return t
}

@(phase={key=Shutdown})
_os_folder_pick_shutdown :: proc() {
	os_folder_pick_begin_shutdown()
}

@(private = "file")
_ASSET_COPY_MAX_DEPTH :: 32

@(private = "file")
_asset_copy_canon_path :: proc(p: string) -> string {
	abs, err := filepath.abs(p, context.temp_allocator)
	if err != nil do abs = p
	norm, _ := strings.replace_all(abs, "\\", "/", context.temp_allocator)
	for len(norm) > 1 && strings.has_suffix(norm, "/") {
		when ODIN_OS == .Windows {
			if len(norm) == 3 && norm[1] == ':' do break
		}
		norm = norm[:len(norm) - 1]
	}
	when ODIN_OS == .Windows {
		norm = strings.to_lower(norm, context.temp_allocator)
	}
	return norm
}

@(private = "file")
_asset_fs_copy_recursive_impl :: proc(src, dst: string, keep_meta_files: bool, depth: int) -> bool {
	if depth > _ASSET_COPY_MAX_DEPTH do return false
	src_lstat := _os_trim_trailing_seps(src)
	// Refuse symlink/junction sources to avoid infinite directory cycles or external traversal.
	if fi, serr := os.lstat(src_lstat, context.temp_allocator); serr == nil {
		defer os.file_info_delete(fi, context.temp_allocator)
		if fi.type == .Symlink do return false
	} else {
		return false
	}
	if os.is_dir(src) {
		if os.make_directory(dst) != nil && !os.is_dir(dst) do return false
		handle, err := os.open(src)
		if err != nil do return false
		defer os.close(handle)
		entries, rerr := os.read_dir(handle, -1, context.temp_allocator)
		if rerr != nil do return false
		defer os.file_info_slice_delete(entries, context.temp_allocator)
		ok := true
		for entry in entries {
			if entry.type == .Symlink do continue
			if !keep_meta_files && path_has_meta_suffix(entry.name) do continue
			sub_src, _ := filepath.join({src, entry.name}, context.temp_allocator)
			sub_dst, _ := filepath.join({dst, entry.name}, context.temp_allocator)
			if !_asset_fs_copy_recursive_impl(sub_src, sub_dst, keep_meta_files, depth + 1) do ok = false
		}
		return ok
	}
	if !keep_meta_files && path_has_meta_suffix(src) do return true
	data, rerr := os.read_entire_file(src, context.temp_allocator)
	if rerr != nil do return false
	return os_write_file_atomic(dst, data)
}

// Recursively copies a file or directory from `src` to `dst`.
// Skips `.meta` sidecar files by default so duplicated assets mint fresh GUIDs on AssetDB refresh.
// Guards against self/descendant directory copies, symlink/junction cycles, and torn writes.
asset_fs_copy_recursive :: proc(src, dst: string, keep_meta_files := false) -> bool {
	if src == "" || dst == "" do return false
	c_src := _asset_copy_canon_path(src)
	c_dst := _asset_copy_canon_path(dst)
	if c_src == c_dst do return false
	if os.is_dir(src) {
		prefix := strings.has_suffix(c_src, "/") ? c_src : strings.concatenate({c_src, "/"}, context.temp_allocator)
		if strings.has_prefix(c_dst, prefix) do return false
	}
	return _asset_fs_copy_recursive_impl(src, dst, keep_meta_files, 0)
}

// Returns true when `path` ends with `.meta` (case-insensitive on Windows).
path_has_meta_suffix :: proc(path: string) -> bool {
	if len(path) < 5 do return false
	when ODIN_OS == .Windows {
		return strings.equal_fold(path[len(path) - 5:], ".meta")
	} else {
		return strings.has_suffix(path, ".meta")
	}
}

os_strip_device_prefix :: proc(p: string, alloc := context.temp_allocator) -> (cleaned: string, ok: bool) {
	t := strings.trim_space(p)
	when ODIN_OS == .Windows {
		// Validate Windows verbatim/NT prefixes: `\\?\`, `\\.\`, `\??\`, `//?/`, `//./`, `/??/`.
		// Only accept `<drive>:\...` or `UNC\...`; fail closed on NT/device namespaces
		// (`GLOBALROOT`, `Volume{...}`, `Device`, `pipe`, raw drive `\\?\C:`, drive-relative `\\?\C:foo`).
		if len(t) >= 4 && (t[0] == '\\' || t[0] == '/') && (t[3] == '\\' || t[3] == '/') &&
		   (((t[1] == '\\' || t[1] == '/') && (t[2] == '?' || t[2] == '.')) || (t[1] == '?' && t[2] == '?')) {
			rest := t[4:]
			if len(rest) >= 4 && strings.equal_fold(rest[:3], "unc") && (rest[3] == '\\' || rest[3] == '/') {
				return strings.concatenate({"//", rest[4:]}, alloc), true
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

@(private = "file")
_split_root_and_segments :: proc(abs_norm: string, out_segs: ^[dynamic]string) -> string {
	clear(out_segs)
	root := "/"
	rest := abs_norm
	when ODIN_OS == .Windows {
		if len(abs_norm) >= 2 && abs_norm[1] == ':' {
			drive := abs_norm[:2]
			root = strings.concatenate({drive, "/"}, context.temp_allocator)
			rest = len(abs_norm) > 2 ? strings.trim_left(abs_norm[2:], "/") : ""
		} else if strings.has_prefix(abs_norm, "//") {
			// UNC share `//server/share/...`
			after := abs_norm[2:]
			s1 := strings.index_byte(after, '/')
			if s1 > 0 {
				after2 := after[s1 + 1:]
				s2 := strings.index_byte(after2, '/')
				if s2 > 0 {
					root = strings.concatenate({"//", after[:s1 + 1 + s2 + 1]}, context.temp_allocator)
					rest = after2[s2 + 1:]
				} else {
					root = strings.concatenate({"//", after, "/"}, context.temp_allocator)
					rest = ""
				}
			}
		}
	} else {
		rest = strings.trim_left(abs_norm, "/")
	}
	for seg in strings.split_iterator(&rest, "/") {
		if seg != "" && seg != "." {
			append(out_segs, seg)
		}
	}
	return root
}

@(private = "file")
_os_make_abs_norm :: proc(path: string, alloc := context.temp_allocator) -> string {
	t, ok_dev := os_strip_device_prefix(path, context.temp_allocator)
	if !ok_dev || t == "" do return ""
	t_norm, _ := strings.replace_all(t, "\\", "/", context.temp_allocator)

	norm := t_norm
	when ODIN_OS == .Windows {
		is_drive_abs := len(t_norm) >= 3 && t_norm[1] == ':' && t_norm[2] == '/'
		is_unc_abs   := strings.has_prefix(t_norm, "//")
		is_drive_rel := len(t_norm) >= 2 && t_norm[1] == ':' && !is_drive_abs
		is_root_rel  := len(t_norm) >= 1 && t_norm[0] == '/' && !is_unc_abs
		if is_drive_abs || is_unc_abs {
			norm = t_norm
		} else {
			wd, werr := os.get_working_directory(context.temp_allocator)
			if werr != nil || wd == "" do return ""
			wd_clean, wd_ok := os_strip_device_prefix(wd, context.temp_allocator)
			if !wd_ok || wd_clean == "" do return ""
			wd_norm, _ := strings.replace_all(wd_clean, "\\", "/", context.temp_allocator)
			wd_norm = strings.trim_right(wd_norm, "/")
			if is_root_rel {
				if len(wd_norm) >= 2 && wd_norm[1] == ':' {
					norm = strings.concatenate({wd_norm[:2], t_norm}, context.temp_allocator)
				} else {
					return ""
				}
			} else if is_drive_rel {
				if len(wd_norm) >= 2 && wd_norm[1] == ':' && strings.equal_fold(t_norm[:2], wd_norm[:2]) {
					rel_tail := t_norm[2:]
					norm = rel_tail == "" ? wd_norm : strings.concatenate({wd_norm, "/", rel_tail}, context.temp_allocator)
				} else {
					return ""
				}
			} else {
				norm = strings.concatenate({wd_norm, "/", t_norm}, context.temp_allocator)
			}
		}
	} else {
		if !strings.has_prefix(t_norm, "/") {
			wd, werr := os.get_working_directory(context.temp_allocator)
			if werr != nil || wd == "" do return ""
			wd_norm := strings.trim_right(wd, "/")
			norm = strings.concatenate({wd_norm, "/", t_norm}, context.temp_allocator)
		}
	}
	return strings.clone(norm, alloc)
}

// Resolves `path` purely lexically (matching Win32 `CreateFileW` / `RtlDosPathNameToNtPathName_U`
// `..` collapse before junction resolution). Returns "" on device paths or invalid drive-relative paths.
os_resolve_lexical_path :: proc(path: string, alloc := context.temp_allocator) -> string {
	abs_norm := _os_make_abs_norm(path, context.temp_allocator)
	if abs_norm == "" do return ""
	cleaned, cerr := filepath.clean(abs_norm, context.temp_allocator)
	if cerr != nil || cleaned == "" do return ""
	out, _ := strings.replace_all(cleaned, "\\", "/", alloc)
	return out
}

// Resolves symlinks and Windows NTFS junctions along every existing component of `path`,
// preserving any non-existent tail components (e.g. a file about to be created).
// Never lexically collapses `symlink/..` before walking symlinks (prevents POSIX/Windows jail bypass).
// Returns "" if a symlink cycle (>16 hops), unreadable symlink, or unresolvable drive-relative path is encountered (fail closed).
os_resolve_real_path :: proc(path: string, alloc := context.temp_allocator) -> string {
	norm := _os_make_abs_norm(path, context.temp_allocator)
	if norm == "" do return ""

	queue := make([dynamic]string, 0, 16, context.temp_allocator)
	root := _split_root_and_segments(norm, &queue)
	cur := root

	hops := 0
	idx := 0
	for idx < len(queue) {
		seg := queue[idx]
		idx += 1
		if seg == "" || seg == "." do continue
		if seg == ".." {
			if len(cur) > len(root) {
				trimmed := strings.trim_right(cur, "/")
				if sl := strings.last_index_byte(trimmed, '/'); sl >= len(root) - 1 {
					cur = sl + 1 <= len(root) ? root : trimmed[:sl]
				} else {
					cur = root
				}
			}
			continue
		}

		next := strings.has_suffix(cur, "/") \
			? strings.concatenate({cur, seg}, context.temp_allocator) \
			: strings.concatenate({cur, "/", seg}, context.temp_allocator)

		fi, serr := os.lstat(next, context.temp_allocator)
		if serr == nil {
			is_link := fi.type == .Symlink
			os.file_info_delete(fi, context.temp_allocator)
			if is_link {
				hops += 1
				if hops > 16 do return ""
				target, rerr := os.read_link(next, context.temp_allocator)
				if rerr != nil || target == "" do return ""
				target_clean, target_ok := os_strip_device_prefix(target, context.temp_allocator)
				if !target_ok || target_clean == "" do return ""
				target_norm, _ := strings.replace_all(target_clean, "\\", "/", context.temp_allocator)
				tail := make([dynamic]string, 0, len(queue) - idx, context.temp_allocator)
				for k in idx ..< len(queue) do append(&tail, queue[k])

				when ODIN_OS == .Windows {
					t_drive_abs := len(target_norm) >= 3 && target_norm[1] == ':' && target_norm[2] == '/'
					t_unc_abs   := strings.has_prefix(target_norm, "//")
					t_root_rel  := len(target_norm) >= 1 && target_norm[0] == '/' && !t_unc_abs
					if t_drive_abs || t_unc_abs {
						root = _split_root_and_segments(target_norm, &queue)
						cur = root
					} else if t_root_rel && len(root) >= 2 && root[1] == ':' {
						rooted := strings.concatenate({root[:2], target_norm}, context.temp_allocator)
						root = _split_root_and_segments(rooted, &queue)
						cur = root
					} else if t_root_rel || (len(target_norm) >= 2 && target_norm[1] == ':') {
						return ""
					} else {
						combined := strings.has_suffix(cur, "/") \
							? strings.concatenate({cur, target_norm}, context.temp_allocator) \
							: strings.concatenate({cur, "/", target_norm}, context.temp_allocator)
						root = _split_root_and_segments(combined, &queue)
						cur = root
					}
				} else {
					if strings.has_prefix(target_norm, "/") {
						root = _split_root_and_segments(target_norm, &queue)
						cur = root
					} else {
						combined := strings.has_suffix(cur, "/") \
							? strings.concatenate({cur, target_norm}, context.temp_allocator) \
							: strings.concatenate({cur, "/", target_norm}, context.temp_allocator)
						root = _split_root_and_segments(combined, &queue)
						cur = root
					}
				}
				for ts in tail do append(&queue, ts)
				idx = 0
				continue
			}
		}
		cur = next
	}

	// Trim trailing slash except for filesystem/drive root (`/` or `C:/`)
	for len(cur) > 1 && strings.has_suffix(cur, "/") {
		when ODIN_OS == .Windows {
			if len(cur) == 3 && cur[1] == ':' do break
		}
		cur = cur[:len(cur) - 1]
	}
	return strings.clone(cur, alloc)
}

// Returns true when `path` is equal to or strictly inside `root_dir` after slash/case normalization.
os_path_within_dir :: proc(path, root_dir: string) -> bool {
	if path == "" || root_dir == "" do return false
	p := strings.trim_right(path, "/")
	r := strings.trim_right(root_dir, "/")
	when ODIN_OS == .Windows {
		if len(p) == 2 && p[1] == ':' do p = strings.concatenate({p, "/"}, context.temp_allocator)
		if len(r) == 2 && r[1] == ':' do r = strings.concatenate({r, "/"}, context.temp_allocator)
	}
	if p == "" || r == "" do return false
	if paths_equal(p, r) do return true
	pref := strings.has_suffix(r, "/") ? r : strings.concatenate({r, "/"}, context.temp_allocator)
	return len(p) > len(pref) && paths_equal(p[:len(pref)], pref)
}

// Returns true when `path` is a symlink or Windows NTFS junction/reparse point.
os_is_symlink_or_junction :: proc(path: string) -> bool {
	if path == "" do return false
	trimmed := _os_trim_trailing_seps(path)
	if trimmed == "" do return false
	fi, err := os.lstat(trimmed, context.temp_allocator)
	if err != nil do return false
	defer os.file_info_delete(fi, context.temp_allocator)
	return fi.type == .Symlink
}

// Returns true when a directory listing entry is a real directory or a directory
// symlink / Windows NTFS junction (which `os.read_dir` reports as `fi.type == .Symlink`).
os_entry_is_dir :: proc(fi_type: os.File_Type, full_path: string) -> bool {
	if fi_type == .Directory do return true
	if fi_type == .Symlink && full_path != "" {
		return os.is_dir(full_path)
	}
	return false
}

// Validates that `name` is a single safe filename segment with no path traversal,
// directory separators, drive letters, NUL/control characters, or reserved Windows names.
is_safe_filename_segment :: proc(name: string) -> bool {
	trimmed := strings.trim_space(name)
	if len(trimmed) == 0 || trimmed == "." || trimmed == ".." do return false
	if strings.has_suffix(trimmed, ".") || strings.has_suffix(trimmed, " ") do return false
	for i in 0 ..< len(trimmed) {
		c := trimmed[i]
		if c < 0x20 || c == '/' || c == '\\' || c == ':' || c == '*' || c == '?' || c == '"' || c == '<' || c == '>' || c == '|' {
			return false
		}
	}
	// Reject Windows reserved device names (CON, PRN, AUX, NUL, COM1..9, LPT1..9) with or without extension.
	stem := trimmed
	if dot := strings.index_byte(stem, '.'); dot >= 0 do stem = stem[:dot]
	upper := strings.to_upper(stem, context.temp_allocator)
	switch upper {
	case "CON", "PRN", "AUX", "NUL",
	     "COM1", "COM2", "COM3", "COM4", "COM5", "COM6", "COM7", "COM8", "COM9",
	     "LPT1", "LPT2", "LPT3", "LPT4", "LPT5", "LPT6", "LPT7", "LPT8", "LPT9":
		return false
	}
	return true
}

// Sanitizes arbitrary untrusted input (e.g. third-party glTF asset names) into a single safe
// filename segment guaranteed never to traverse directories or violate OS filename constraints.
sanitize_filename_segment :: proc(raw: string, fallback: string = "Asset", allocator := context.temp_allocator) -> string {
	trimmed := strings.trim_space(raw)
	b := strings.builder_make(0, max(len(trimmed), len(fallback)), allocator)
	for i in 0 ..< len(trimmed) {
		c := trimmed[i]
		if c < 0x20 || c == '/' || c == '\\' || c == ':' || c == '*' || c == '?' || c == '"' || c == '<' || c == '>' || c == '|' {
			strings.write_byte(&b, '_')
		} else {
			strings.write_byte(&b, c)
		}
	}
	res := strings.trim(strings.to_string(b), " .")
	if !is_safe_filename_segment(res) {
		return strings.clone(fallback, allocator)
	}
	return res
}
