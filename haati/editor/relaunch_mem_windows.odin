#+build windows
package editor

import win32 "core:sys/windows"

foreign import kernel32_relaunch_mem "system:Kernel32.lib"

@(private = "file")
_MEMORYSTATUSEX :: struct {
	dwLength:                u32,
	dwMemoryLoad:            u32,
	ullTotalPhys:            u64,
	ullAvailPhys:            u64,
	ullTotalPageFile:        u64,
	ullAvailPageFile:        u64,
	ullTotalVirtual:         u64,
	ullAvailVirtual:         u64,
	ullAvailExtendedVirtual: u64,
}

@(private = "file")
@(default_calling_convention = "system")
foreign kernel32_relaunch_mem {
	GlobalMemoryStatusEx :: proc(lpBuffer: ^_MEMORYSTATUSEX) -> win32.BOOL ---
}

// Requires >= 1.5 GB available physical RAM before overlapping two editor processes
// during Seamless Doppelganger handoff; otherwise auto-falls back to Low-Memory Sequential.
@(private = "package")
_relaunch_has_doppelganger_ram_headroom :: proc() -> bool {
	MIN_AVAIL_BYTES :: u64(1536) * 1024 * 1024
	ms: _MEMORYSTATUSEX
	ms.dwLength = size_of(_MEMORYSTATUSEX)
	if !GlobalMemoryStatusEx(&ms) do return true
	return ms.ullAvailPhys >= MIN_AVAIL_BYTES
}
