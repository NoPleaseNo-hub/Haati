#+build linux
package overwatch_ipc

import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:sys/linux"
import posix "core:sys/posix"

@(private = "package")
_os_pid_is_non_zombie :: proc(pid: u32) -> bool {
	stat_path := fmt.tprintf("/proc/%d/stat", pid)
	if data, err := os.read_entire_file(stat_path, context.temp_allocator); err == nil {
		s := string(data)
		if rp := strings.last_index_byte(s, ')'); rp >= 0 && rp + 2 < len(s) {
			st := s[rp + 2]
			if st == 'Z' || st == 'X' do return false
		}
	}
	return true
}

current_working_set_mb :: proc() -> f32 {
	data, err := os.read_entire_file("/proc/self/statm", context.temp_allocator)
	if err != nil || len(data) == 0 do return 0
	parts := strings.fields(string(data), context.temp_allocator)
	if len(parts) < 2 do return 0
	rss_pages, pok := strconv.parse_u64(parts[1])
	if !pok do return 0
	page_sz := posix.sysconf(._PAGESIZE)
	if page_sz <= 0 do page_sz = 4096
	return f32(f64(rss_pages) * f64(page_sz) / (1024.0 * 1024.0))
}

current_thread_id :: proc() -> u32 {
	return u32(linux.gettid())
}

is_process_being_debugged :: proc(pid: u32) -> bool {
	path := pid == 0 ? "/proc/self/status" : fmt.tprintf("/proc/%d/status", pid)
	data, err := os.read_entire_file(path, context.temp_allocator)
	if err != nil || len(data) == 0 do return false
	return parse_linux_tracer_pid(string(data)) > 0
}
