#+build windows
package catalog

import "core:os"
import win32 "core:sys/windows"

@(private = "package")
_pak_mmap_open :: proc(f: ^os.File, file_size: u64) -> (view: []u8, os_handle: rawptr, ok: bool) {
	if f == nil || file_size == 0 || file_size > u64(max(int)) do return nil, nil, false
	fh := win32.HANDLE(os.fd(f))
	if fh == nil || fh == win32.INVALID_HANDLE_VALUE do return nil, nil, false

	hmap := win32.CreateFileMappingW(fh, nil, win32.PAGE_READONLY, 0, 0, nil)
	if hmap == nil do return nil, nil, false

	ptr := win32.MapViewOfFile(hmap, win32.FILE_MAP_READ, 0, 0, win32.SIZE_T(file_size))
	if ptr == nil {
		_ = win32.CloseHandle(hmap)
		return nil, nil, false
	}
	return ([^]u8)(ptr)[:int(file_size)], rawptr(hmap), true
}

@(private = "package")
_pak_mmap_close :: proc(view: ^[]u8, os_handle: ^rawptr) {
	if view != nil && len(view^) > 0 {
		_ = win32.UnmapViewOfFile(raw_data(view^))
		view^ = nil
	}
	if os_handle != nil && os_handle^ != nil {
		_ = win32.CloseHandle(win32.HANDLE(os_handle^))
		os_handle^ = nil
	}
}
