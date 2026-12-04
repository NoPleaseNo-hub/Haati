#+build windows
package file_explorer

import "core:strings"
import "core:sys/windows"

@(private)
_os_shell_launch :: proc(exe_path, params, work_dir: string) -> bool {
	w_exe := windows.utf8_to_wstring(exe_path, context.temp_allocator)
	w_params := windows.utf8_to_wstring(params, context.temp_allocator)
	w_dir := windows.utf8_to_wstring(work_dir, context.temp_allocator)
	show_cmd: i32 = strings.has_suffix(strings.to_lower(exe_path, context.temp_allocator), ".cmd") ? 0 : 1
	res := windows.ShellExecuteW(nil, nil, w_exe, w_params, w_dir, show_cmd)
	return int(uintptr(res)) > 32
}

@(private)
_os_copy_file_fast :: proc(src_path, target_path: string) -> bool {
	src_w := windows.utf8_to_wstring(src_path, context.temp_allocator)
	dest_w := windows.utf8_to_wstring(target_path, context.temp_allocator)
	return bool(windows.CopyFileW(src_w, dest_w, false))
}
