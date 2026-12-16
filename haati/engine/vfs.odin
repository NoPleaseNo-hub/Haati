package engine

import "base:runtime"
import "core:mem"
import "core:os"
import "core:slice"
import "core:strings"
import "core:sync"
import "catalog"
import "log"

// Read-only thread-safe Virtual File System backed by a mounted memory-mapped `.pak` archive.
// Read-only mmap inside `catalog.pak_read_entry` combined with a RW mutex and O(1) lowercase
// index allows lock-free concurrent job-thread reads with zero OS seek races.

@(private = "file") _vfs_mu:         sync.RW_Mutex
@(private = "file") _vfs_pak:        catalog.Pak_Archive
@(private = "file") _vfs_lower_keys: map[string]string
@(private = "file") _vfs_mounted:    bool

@(private = "file")
_vfs_strip_prefix_ci :: proc(path, prefix: string) -> (rest: string, stripped: bool) {
	if prefix == "" || len(path) < len(prefix) do return path, false
	when ODIN_OS == .Windows {
		lp := strings.to_lower(path[:len(prefix)], context.temp_allocator)
		lpre := strings.to_lower(prefix, context.temp_allocator)
		if lp != lpre do return path, false
	} else {
		if path[:len(prefix)] != prefix do return path, false
	}
	if len(path) == len(prefix) do return "", true
	if path[len(prefix)] == '/' {
		return path[len(prefix)+1:], true
	}
	if strings.has_suffix(prefix, "/") {
		return path[len(prefix):], true
	}
	return path, false
}

@(private = "file")
_vfs_collapse_segments :: proc(raw_slashed: string, allocator := context.temp_allocator) -> string {
	drive := ""
	rest := raw_slashed
	if len(rest) >= 2 && rest[1] == ':' {
		drive = rest[:2]
		rest = rest[2:]
	}
	has_leading_slash := len(rest) > 0 && rest[0] == '/'
	parts := strings.split(rest, "/", context.temp_allocator)
	stack := make([dynamic]string, 0, len(parts), context.temp_allocator)
	for seg in parts {
		if seg == "" || seg == "." do continue
		if seg == ".." {
			if len(stack) > 0 && stack[len(stack)-1] != ".." {
				pop(&stack)
			} else if !has_leading_slash && drive == "" {
				append(&stack, seg)
			}
			continue
		}
		append(&stack, seg)
	}
	b := strings.builder_make(context.temp_allocator)
	if drive != "" {
		strings.write_string(&b, drive)
		if has_leading_slash || len(stack) > 0 do strings.write_byte(&b, '/')
	} else if has_leading_slash && len(stack) > 0 {
		strings.write_byte(&b, '/')
	}
	for i := 0; i < len(stack); i += 1 {
		if i > 0 do strings.write_byte(&b, '/')
		strings.write_string(&b, stack[i])
	}
	r, _ := strings.clone(strings.to_string(b), allocator)
	return r
}

// Normalizes `path` into forward-slashed `.pak`-relative form by cleaning `.` / `..`
// segments and stripping active project root, engine dirs, or CWD prefixes when present.
vfs_normalize_path :: proc(path: string, allocator := context.temp_allocator) -> string {
	if path == "" do return strings.clone("", allocator)
	slashed, _ := strings.replace_all(path, "\\", "/", context.temp_allocator)
	cleaned := _vfs_collapse_segments(slashed, context.temp_allocator)

	// Only query roots/CWD when path is absolute or drive-qualified (avoids per-call CWD syscall).
	is_abs := (len(cleaned) >= 1 && cleaned[0] == '/') || (len(cleaned) >= 2 && cleaned[1] == ':')
	if is_abs {
		roots := [4]string{
			active_project_root(),
			engine_haati_dir(context.temp_allocator),
			engine_root(context.temp_allocator),
			"",
		}
		if cwd, err := os.get_working_directory(context.temp_allocator); err == nil {
			cwds, _ := strings.replace_all(cwd, "\\", "/", context.temp_allocator)
			roots[3] = strings.trim_right(cwds, "/")
		}
		for r in roots {
			if r == "" do continue
			rclean := _vfs_collapse_segments(r, context.temp_allocator)
			if trimmed, ok := _vfs_strip_prefix_ci(cleaned, rclean); ok {
				cleaned = trimmed
				break
			}
		}
	}

	for strings.has_prefix(cleaned, "./") {
		cleaned = cleaned[2:]
	}
	cleaned = strings.trim_left(cleaned, "/")
	r, _ := strings.clone(cleaned, allocator)
	return r
}

// Assumes caller holds at least a shared lock on `_vfs_mu`.
@(private = "file")
_vfs_lookup_key_locked :: proc(norm_path: string) -> (key: string, found: bool) {
	if !_vfs_mounted || norm_path == "" do return "", false
	if norm_path in _vfs_pak.entries do return norm_path, true
	if strings.has_prefix(norm_path, "haati/") {
		stripped := norm_path[len("haati/"):]
		if stripped in _vfs_pak.entries do return stripped, true
		low_s := strings.to_lower(stripped, context.temp_allocator)
		if orig, ok := _vfs_lower_keys[low_s]; ok do return orig, true
	}
	low := strings.to_lower(norm_path, context.temp_allocator)
	if orig, ok := _vfs_lower_keys[low]; ok do return orig, true
	return "", false
}

@(private = "file")
_vfs_clear_lower_keys_locked :: proc() {
	for k in _vfs_lower_keys {
		delete(k, runtime.default_allocator())
	}
	delete(_vfs_lower_keys)
	_vfs_lower_keys = nil
}

// Resolves mixed-case asset paths on case-sensitive Linux filesystems (`"Assets/Wood.png"` -> `"assets/wood.png"`)
// only as a cold fallback when exact `os.exists(path)` misses.
vfs_resolve_disk_path :: proc(path: string, allocator := context.temp_allocator) -> (resolved: string, found: bool) {
	if path == "" do return "", false
	if os.exists(path) {
		r, _ := strings.clone(path, allocator)
		return r, true
	}
	when ODIN_OS == .Linux {
		slashed, _ := strings.replace_all(path, "\\", "/", context.temp_allocator)
		is_abs := strings.has_prefix(slashed, "/")
		cur := is_abs ? "/" : "."
		parts := strings.split(strings.trim(slashed, "/"), "/", context.temp_allocator)
		if len(parts) == 0 do return "", false

		for seg in parts {
			if seg == "" || seg == "." do continue
			cand_exact := cur == "/" \
				? strings.concatenate({"/", seg}, context.temp_allocator) \
				: (cur == "." ? seg : strings.concatenate({cur, "/", seg}, context.temp_allocator))
			if os.exists(cand_exact) {
				cur = cand_exact
				continue
			}
			dh, derr := os.open(cur)
			if derr != nil do return "", false
			entries, rerr := os.read_dir(dh, -1, context.temp_allocator)
			os.close(dh)
			if rerr != nil do return "", false

			matched := ""
			for e in entries {
				if strings.equal_fold(e.name, seg) {
					matched = e.name
					break
				}
			}
			if matched == "" do return "", false
			cur = cur == "/" \
				? strings.concatenate({"/", matched}, context.temp_allocator) \
				: (cur == "." ? matched : strings.concatenate({cur, "/", matched}, context.temp_allocator))
		}
		if os.exists(cur) {
			r, _ := strings.clone(cur, allocator)
			return r, true
		}
	}
	return "", false
}

// Mounts `pak_path` as the active read-only `.pak` VFS (unmounting any prior mount).
vfs_mount_pak :: proc(pak_path: string) -> bool {
	if pak_path == "" do return false
	ar, ok := catalog.pak_open(pak_path, runtime.default_allocator())
	if !ok do return false

	alloc := runtime.default_allocator()
	lower_keys := make(map[string]string, len(ar.entries), alloc)
	for k in ar.entries {
		lk := strings.to_lower(k, alloc)
		if lk in lower_keys {
			delete(lk, alloc)
		} else {
			lower_keys[lk] = k
		}
	}

	sync.rw_mutex_lock(&_vfs_mu)
	if _vfs_mounted {
		_vfs_clear_lower_keys_locked()
		catalog.pak_close(&_vfs_pak)
		_vfs_mounted = false
	}
	_vfs_pak = ar
	_vfs_lower_keys = lower_keys
	_vfs_mounted = true
	count := len(_vfs_pak.entries)
	sync.rw_mutex_unlock(&_vfs_mu)

	log.infof("[VFS] Mounted read-only pak %s (%d entries)", pak_path, count)
	return true
}

// Unmounts the active `.pak` VFS if mounted and releases archive handles.
vfs_unmount :: proc() {
	sync.rw_mutex_lock(&_vfs_mu)
	if _vfs_mounted {
		_vfs_clear_lower_keys_locked()
		catalog.pak_close(&_vfs_pak)
		_vfs_mounted = false
	}
	sync.rw_mutex_unlock(&_vfs_mu)
}

// Lists all `.pak` entry paths under `dir_prefix` matching optional `suffix` (sorted).
// Enables `.pak`-safe directory scanning for `.mhpose` profiles and asset folders.
vfs_list_dir :: proc(dir_prefix: string, suffix: string = "", allocator := context.temp_allocator) -> []string {
	norm_dir := strings.trim_right(vfs_normalize_path(dir_prefix, context.temp_allocator), "/")
	low_dir := strings.to_lower(norm_dir, context.temp_allocator)
	low_suf := strings.to_lower(suffix, context.temp_allocator)

	sync.rw_mutex_shared_lock(&_vfs_mu)
	if !_vfs_mounted {
		sync.rw_mutex_shared_unlock(&_vfs_mu)
		return nil
	}
	out := make([dynamic]string, 0, 16, allocator)
	for k in _vfs_pak.entries {
		lk := strings.to_lower(k, context.temp_allocator)
		if low_dir != "" {
			if !strings.has_prefix(lk, low_dir) do continue
			if len(lk) <= len(low_dir) || lk[len(low_dir)] != '/' do continue
		}
		if low_suf != "" && !strings.has_suffix(lk, low_suf) do continue
		append(&out, strings.clone(k, allocator))
	}
	sync.rw_mutex_shared_unlock(&_vfs_mu)
	slice.sort(out[:])
	return out[:]
}

// Returns true when a `.pak` archive is currently mounted.
vfs_is_mounted :: proc() -> bool {
	sync.rw_mutex_shared_lock(&_vfs_mu)
	defer sync.rw_mutex_shared_unlock(&_vfs_mu)
	return _vfs_mounted
}

// Returns true when `path` exists inside the currently mounted `.pak` archive.
vfs_has_file :: proc(path: string) -> bool {
	norm := vfs_normalize_path(path, context.temp_allocator)
	sync.rw_mutex_shared_lock(&_vfs_mu)
	defer sync.rw_mutex_shared_unlock(&_vfs_mu)
	_, ok := _vfs_lookup_key_locked(norm)
	return ok
}

// Returns true if `path` exists either in the mounted `.pak` VFS or on disk.
vfs_exists :: proc(path: string) -> bool {
	if path == "" do return false
	if vfs_has_file(path) do return true
	_, ok := vfs_resolve_disk_path(path, context.temp_allocator)
	return ok
}

// Returns a zero-copy read-only byte slice into the mounted `.pak`'s memory map if mapped
// (valid until `vfs_unmount()` — ideal for zero-RAM-copy streaming audio from `.pak` archives).
vfs_mmap_slice :: proc(path: string) -> (bytes: []u8, ok: bool) {
	if path == "" do return nil, false
	norm := vfs_normalize_path(path, context.temp_allocator)
	sync.rw_mutex_shared_lock(&_vfs_mu)
	defer sync.rw_mutex_shared_unlock(&_vfs_mu)
	key, in_pak := _vfs_lookup_key_locked(norm)
	if !in_pak do return nil, false
	return catalog.pak_entry_slice_mmap(&_vfs_pak, key)
}

@(private = "file")
_vfs_read_disk_file_aligned :: proc(path: string, allocator: runtime.Allocator) -> (bytes: []u8, err: os.Error) {
	f, oerr := os.open(path)
	if oerr != nil do return nil, oerr
	defer os.close(f)

	sz, serr := os.file_size(f)
	if serr != nil || sz < 0 {
		return os.read_entire_file(path, allocator)
	}
	if sz == 0 {
		return make([]u8, 0, allocator), nil
	}
	if u64(sz) > u64(max(int)) {
		return nil, os.General_Error.Invalid_File
	}
	// 16-byte alignment guarantees typed binary artifact views remain valid even on bump/temp arenas.
	buf, aerr := mem.alloc_bytes(int(sz), alignment = 16, allocator = allocator)
	if aerr != nil do return nil, aerr
	off := 0
	for off < len(buf) {
		n, rerr := os.read(f, buf[off:])
		if n > 0 do off += n
		if rerr != nil {
			if rerr == .EOF do break
			delete(buf, allocator)
			return nil, rerr
		}
		if n == 0 do break
	}
	return buf[:off], nil
}

// Reads `path` from the mounted `.pak` VFS first; falls back to disk (with Linux case fallback).
// Returned slices are 16-byte aligned so binary artifact parsers can cast typed views safely on any allocator.
vfs_read_entire_file :: proc(path: string, allocator := context.allocator) -> (bytes: []u8, err: os.Error) {
	if path == "" do return nil, os.General_Error.Invalid_Path
	norm := vfs_normalize_path(path, context.temp_allocator)

	sync.rw_mutex_shared_lock(&_vfs_mu)
	key, in_pak := _vfs_lookup_key_locked(norm)
	if in_pak {
		data, ok := catalog.pak_read_entry(&_vfs_pak, key, allocator)
		sync.rw_mutex_shared_unlock(&_vfs_mu)
		if !ok {
			return nil, os.General_Error.Invalid_File
		}
		return data, nil
	}
	sync.rw_mutex_shared_unlock(&_vfs_mu)

	if resolved, rok := vfs_resolve_disk_path(path, context.temp_allocator); rok {
		return _vfs_read_disk_file_aligned(resolved, allocator)
	}
	return _vfs_read_disk_file_aligned(path, allocator)
}
