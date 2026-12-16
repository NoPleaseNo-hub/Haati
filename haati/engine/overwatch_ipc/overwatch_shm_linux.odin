#+build linux, darwin
package overwatch_ipc

// =============================================================================
// POSIX (Linux / SteamOS & macOS Darwin) Shared Memory & Wolf Guard Vault Mapping
// =============================================================================

import "core:c"
import "core:mem"
import posix "core:sys/posix"
import "core:time"

SHM_Mapping :: struct {
	handle:   rawptr,
	block:    ^Overwatch_SHM_Block,
	fd:       posix.FD,
	is_owner: bool,
	shm_name: [160]u8,
}

Vault_Mapping :: struct {
	handle:     rawptr,
	wake_event: rawptr,
	view:       rawptr,
	header:     ^Wolf_Guard_Vault_Header,
	fd:         posix.FD,
	is_owner:   bool,
	shm_name:   [160]u8,
}

@(private = "file")
_posix_open_and_map :: proc(
	name:       string,
	size_bytes: uint,
	create:     bool,
) -> (fd: posix.FD, view: rawptr, norm_buf: [160]u8, ok: bool) {
	if name == "" || size_bytes == 0 do return -1, nil, {}, false
	norm := posix_shm_normalize_name(name, norm_buf[:])
	if norm == "" do return -1, nil, {}, false
	cname := cstring(raw_data(norm_buf[:]))

	mode: posix.mode_t = {.IRUSR, .IWUSR}
	opened_fd: posix.FD = -1
	if create {
		// On macOS XNU, `ftruncate` fails with `EINVAL` if called on a pre-existing SHM segment!
		// Always unlink any stale segment of the same name before creating fresh.
		_ = posix.shm_unlink(cname)
		opened_fd = posix.shm_open(cname, {.RDWR, .CREAT, .EXCL}, mode)
		if opened_fd < 0 {
			opened_fd = posix.shm_open(cname, {.RDWR, .CREAT}, mode)
		}
	} else {
		opened_fd = posix.shm_open(cname, {.RDWR}, mode)
	}
	if opened_fd < 0 do return -1, nil, {}, false

	if create {
		if posix.ftruncate(opened_fd, posix.off_t(size_bytes)) != .OK {
			posix.close(opened_fd)
			_ = posix.shm_unlink(cname)
			return -1, nil, {}, false
		}
	} else {
		st: posix.stat_t
		if posix.fstat(opened_fd, &st) != .OK || st.st_size < posix.off_t(size_bytes) {
			posix.close(opened_fd)
			return -1, nil, {}, false
		}
	}

	mapped := posix.mmap(nil, c.size_t(size_bytes), {.READ, .WRITE}, {.SHARED}, opened_fd, 0)
	if mapped == nil || mapped == posix.MAP_FAILED {
		posix.close(opened_fd)
		if create do _ = posix.shm_unlink(cname)
		return -1, nil, {}, false
	}
	return opened_fd, mapped, norm_buf, true
}

shm_create :: proc(name: string) -> (m: SHM_Mapping, ok: bool) {
	sz := uint(size_of(Overwatch_SHM_Block))
	fd, view, nbuf, mok := _posix_open_and_map(name, sz, true)
	if !mok do return {}, false
	mem.zero(view, int(sz))
	return SHM_Mapping{
		handle   = view,
		block    = cast(^Overwatch_SHM_Block)view,
		fd       = fd,
		is_owner = true,
		shm_name = nbuf,
	}, true
}

shm_open :: proc(name: string) -> (m: SHM_Mapping, ok: bool) {
	sz := uint(size_of(Overwatch_SHM_Block))
	fd, view, nbuf, mok := _posix_open_and_map(name, sz, false)
	if !mok do return {}, false
	return SHM_Mapping{
		handle   = view,
		block    = cast(^Overwatch_SHM_Block)view,
		fd       = fd,
		shm_name = nbuf,
	}, true
}

shm_close :: proc(m: ^SHM_Mapping) {
	if m == nil do return
	was_mapped := m.block != nil || m.handle != nil
	if m.block != nil {
		_ = posix.munmap(m.block, c.size_t(size_of(Overwatch_SHM_Block)))
		m.block = nil
	}
	m.handle = nil
	// Never close fd 0 (STDIN) on a zero-initialized struct that was never opened!
	if was_mapped && m.fd >= 0 {
		posix.close(m.fd)
		m.fd = -1
	} else if m.fd > 0 {
		posix.close(m.fd)
		m.fd = -1
	}
	if m.is_owner && m.shm_name[0] != 0 {
		_ = posix.shm_unlink(cstring(raw_data(m.shm_name[:])))
	}
	m.shm_name = {}
	m.is_owner = false
}

is_pid_alive :: proc(pid: u32) -> (alive: bool, exit_code: u32) {
	if pid == 0 do return false, 0
	if !_os_pid_is_non_zombie(pid) do return false, 0
	if posix.kill(posix.pid_t(pid), posix.Signal(0)) == .OK {
		return true, 259
	}
	err := posix.errno()
	if err == .EPERM {
		return true, 259
	}
	return false, 0
}

vault_shm_create :: proc(name: string) -> (m: Vault_Mapping, ok: bool) {
	sz := uint(WD_VAULT_CAP)
	fd, view, nbuf, mok := _posix_open_and_map(name, sz, true)
	if !mok do return {}, false
	mem.zero(view, size_of(Wolf_Guard_Vault_Header))
	hdr := cast(^Wolf_Guard_Vault_Header)view
	hdr.magic = WD_VAULT_MAGIC
	return Vault_Mapping{
		handle   = view,
		view     = view,
		header   = hdr,
		fd       = fd,
		is_owner = true,
		shm_name = nbuf,
	}, true
}

vault_shm_open :: proc(name: string) -> (m: Vault_Mapping, ok: bool) {
	sz := uint(WD_VAULT_CAP)
	fd, view, nbuf, mok := _posix_open_and_map(name, sz, false)
	if !mok do return {}, false
	return Vault_Mapping{
		handle   = view,
		view     = view,
		header   = cast(^Wolf_Guard_Vault_Header)view,
		fd       = fd,
		shm_name = nbuf,
	}, true
}

vault_shm_signal_wake :: proc(m: ^Vault_Mapping) {
	_ = m
}

vault_shm_close :: proc(m: ^Vault_Mapping) {
	if m == nil do return
	was_mapped := m.view != nil || m.handle != nil
	if m.view != nil {
		_ = posix.munmap(m.view, c.size_t(WD_VAULT_CAP))
		m.view = nil
		m.header = nil
	}
	m.handle = nil
	if (was_mapped && m.fd >= 0) || m.fd > 0 {
		posix.close(m.fd)
		m.fd = -1
	}
	if m.is_owner && m.shm_name[0] != 0 {
		_ = posix.shm_unlink(cstring(raw_data(m.shm_name[:])))
	}
	m.shm_name = {}
	m.is_owner = false
}

raw_shm_create :: proc(name: string, size_bytes: uint) -> (m: Raw_SHM_Mapping, ok: bool) {
	fd, view, nbuf, mok := _posix_open_and_map(name, size_bytes, true)
	if !mok do return {}, false
	return Raw_SHM_Mapping{
		handle   = view,
		view     = view,
		size     = size_bytes,
		is_owner = true,
		fd       = i32(fd),
		shm_name = nbuf,
	}, true
}

raw_shm_open :: proc(name: string, size_bytes: uint) -> (m: Raw_SHM_Mapping, ok: bool) {
	fd, view, nbuf, mok := _posix_open_and_map(name, size_bytes, false)
	if !mok do return {}, false
	return Raw_SHM_Mapping{
		handle   = view,
		view     = view,
		size     = size_bytes,
		fd       = i32(fd),
		shm_name = nbuf,
	}, true
}

raw_shm_close :: proc(m: ^Raw_SHM_Mapping, unlink_if_owner := false) {
	if m == nil do return
	was_mapped := m.view != nil || m.handle != nil
	if m.view != nil && m.size > 0 {
		_ = posix.munmap(m.view, c.size_t(m.size))
		m.view = nil
	}
	m.handle = nil
	if (was_mapped && m.fd >= 0) || m.fd > 0 {
		posix.close(posix.FD(m.fd))
		m.fd = -1
	}
	if unlink_if_owner && m.is_owner && m.shm_name[0] != 0 {
		_ = posix.shm_unlink(cstring(raw_data(m.shm_name[:])))
	}
	m.shm_name = {}
	m.size = 0
	m.is_owner = false
}

raw_shm_unlink :: proc(name: string) {
	buf: [160]u8
	if posix_shm_normalize_name(name, buf[:]) != "" {
		_ = posix.shm_unlink(cstring(raw_data(buf[:])))
	}
}

// Polls `pid` up to `timeout_ms` (`< 0` waits indefinitely) until it exits.
wait_pid_exit :: proc(pid: u32, timeout_ms: int) -> (exit_code: u32, ok: bool) {
	if pid == 0 do return 0, false
	t0 := time.tick_now()
	for {
		alive, code := is_pid_alive(pid)
		if !alive do return code == 0 ? 1 : code, true
		if timeout_ms >= 0 && time.duration_milliseconds(time.tick_since(t0)) >= f64(timeout_ms) {
			return 259, false
		}
		time.sleep(15 * time.Millisecond)
	}
}
