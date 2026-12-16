#+build !windows
package catalog

import "core:c"
import "core:os"
import posix "core:sys/posix"

@(private = "package")
_pak_mmap_open :: proc(f: ^os.File, file_size: u64) -> (view: []u8, os_handle: rawptr, ok: bool) {
	if f == nil || file_size == 0 || file_size > u64(max(int)) do return nil, nil, false
	fd := posix.FD(os.fd(f))
	if fd < 0 do return nil, nil, false

	ptr := posix.mmap(nil, c.size_t(file_size), {.READ}, {.PRIVATE}, fd, 0)
	if ptr == nil || ptr == posix.MAP_FAILED do return nil, nil, false
	return ([^]u8)(ptr)[:int(file_size)], nil, true
}

@(private = "package")
_pak_mmap_close :: proc(view: ^[]u8, os_handle: ^rawptr) {
	if view != nil && len(view^) > 0 {
		_ = posix.munmap(raw_data(view^), c.size_t(len(view^)))
		view^ = nil
	}
	if os_handle != nil {
		os_handle^ = nil
	}
}
