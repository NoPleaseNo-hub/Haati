#+build linux, darwin
package haati_tool

// POSIX `shm_open` / `mmap` pin for zero-disk Relaunch SHM across old-editor exit
// and new-editor boot on Linux / SteamOS and macOS Darwin.

import "base:intrinsics"
import "core:c"
import "core:strings"
import posix "core:sys/posix"
import "core:thread"
import "core:time"

@(private = "file")
_SHM_Bridge_Header :: struct {
	magic:       u64,
	total_bytes: u32,
	bridged:     u32,
	consumed:    u32,
	_reserved:   u32,
}

#assert(offset_of(_SHM_Bridge_Header, magic) == 0)
#assert(offset_of(_SHM_Bridge_Header, total_bytes) == 8)
#assert(offset_of(_SHM_Bridge_Header, bridged) == 12)
#assert(offset_of(_SHM_Bridge_Header, consumed) == 16)
#assert(size_of(_SHM_Bridge_Header) == 24)
#assert(align_of(_SHM_Bridge_Header) >= 8)

@(private = "file")
_SHM_MAGIC :: u64(0x4D48_5348_4D30_3031)

@(private = "file")
_Linux_SHM_Pin :: struct {
	fd:       posix.FD,
	view:     rawptr,
	shm_name: [160]u8,
}

SHM_Pin :: distinct rawptr

@(private = "file")
_release_thread: ^thread.Thread

@(private = "file")
_normalize_posix_shm_name :: proc(name: string, buf: []u8) -> string {
	if len(buf) < 32 || name == "" do return ""
	s := name
	if strings.has_prefix(s, "Local\\") {
		s = s[len("Local\\"):]
	} else if strings.has_prefix(s, "Global\\") {
		s = s[len("Global\\"):]
	}
	s = strings.trim_left(s, "/\\")
	if s == "" do return ""

	MAX_POSIX_SHM_BODY :: 29
	if len(s) <= MAX_POSIX_SHM_BODY {
		buf[0] = '/'
		n := 1
		for i := 0; i < len(s); i += 1 {
			ch := s[i]
			if ch == '\\' || ch == '/' do ch = '_'
			buf[n] = ch
			n += 1
		}
		buf[n] = 0
		return string(buf[:n])
	}

	h: u64 = 0xcbf29ce484222325
	for i := 0; i < len(s); i += 1 {
		ch := s[i]
		if ch == '\\' || ch == '/' do ch = '_'
		h ~= u64(ch)
		h *= 0x100000001b3
	}
	prefix_clean: [8]u8
	for i := 0; i < 8; i += 1 {
		ch := s[i]
		if ch == '\\' || ch == '/' do ch = '_'
		prefix_clean[i] = ch
	}
	hex_digits :: "0123456789abcdef"
	buf[0] = '/'
	buf[1] = 'h'
	buf[2] = 't'
	buf[3] = '_'
	for i := 0; i < 8; i += 1 {
		buf[4 + i] = prefix_clean[i]
	}
	buf[12] = '_'
	for i := 0; i < 16; i += 1 {
		shift := uint((15 - i) * 4)
		buf[13 + i] = hex_digits[(h >> shift) & 0xf]
	}
	buf[29] = 0
	return string(buf[:29])
}

shm_bridge_try_pin :: proc(shm_name: string) -> SHM_Pin {
	if shm_name == "" do return nil
	nbuf: [160]u8
	if _normalize_posix_shm_name(shm_name, nbuf[:]) == "" do return nil
	cname := cstring(raw_data(nbuf[:]))
	fd := posix.shm_open(cname, {.RDWR}, {})
	if fd < 0 do return nil

	st: posix.stat_t
	if posix.fstat(fd, &st) != .OK || st.st_size < posix.off_t(size_of(_SHM_Bridge_Header)) {
		posix.close(fd)
		return nil
	}

	view := posix.mmap(nil, c.size_t(size_of(_SHM_Bridge_Header)), {.READ, .WRITE}, {.SHARED}, fd, 0)
	if view == nil || view == posix.MAP_FAILED {
		posix.close(fd)
		return nil
	}
	hdr := cast(^_SHM_Bridge_Header)view
	if hdr.magic != _SHM_MAGIC {
		_ = posix.munmap(view, c.size_t(size_of(_SHM_Bridge_Header)))
		posix.close(fd)
		return nil
	}
	intrinsics.atomic_store(&hdr.bridged, 1)

	p := new(_Linux_SHM_Pin)
	p.fd = fd
	p.view = view
	p.shm_name = nbuf
	return SHM_Pin(p)
}

@(private = "file")
_release_pin_resources :: proc(p: ^_Linux_SHM_Pin, unlink: bool) {
	if p == nil do return
	if p.view != nil {
		_ = posix.munmap(p.view, c.size_t(size_of(_SHM_Bridge_Header)))
	}
	if p.fd >= 0 {
		posix.close(p.fd)
	}
	if unlink && p.shm_name[0] != 0 {
		_ = posix.shm_unlink(cstring(raw_data(p.shm_name[:])))
	}
	free(p)
}

@(private = "file")
_shm_release_worker :: proc(t: ^thread.Thread) {
	p := cast(^_Linux_SHM_Pin)t.user_args[0]
	if p == nil do return
	hdr := cast(^_SHM_Bridge_Header)p.view
	consumed := false
	for _ in 0 ..< 240 {
		if intrinsics.atomic_load(&hdr.consumed) != 0 {
			consumed = true
			break
		}
		time.sleep(50 * time.Millisecond)
	}
	_release_pin_resources(p, !consumed)
}

shm_bridge_release_when_consumed :: proc(pin: SHM_Pin) {
	if pin == nil do return
	p := cast(^_Linux_SHM_Pin)pin
	t := thread.create(_shm_release_worker)
	if t == nil {
		_release_pin_resources(p, false)
		return
	}
	t.user_args[0] = rawptr(p)
	_release_thread = t
	thread.start(t)
}

shm_bridge_close :: proc(pin: SHM_Pin) {
	if pin == nil do return
	_release_pin_resources(cast(^_Linux_SHM_Pin)pin, true)
}

shm_bridge_join :: proc() {
	if _release_thread != nil {
		thread.join(_release_thread)
		thread.destroy(_release_thread)
		_release_thread = nil
	}
}
