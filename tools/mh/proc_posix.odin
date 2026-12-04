#+build !windows
package mh

@(require) import "core:fmt"
@(require) import "core:os"
@(require) import "core:strings"
import "core:sys/posix"

// process_alive reports whether a non-zombie process with this pid exists.
process_alive :: proc(pid: int) -> bool {
	if pid <= 0 do return false
	if posix.kill(posix.pid_t(pid), posix.Signal(0)) != .OK {
		if posix.errno() != .EPERM {
			return false
		}
	}
	when ODIN_OS == .Linux {
		stat_path := fmt.tprintf("/proc/%d/stat", pid)
		if data, err := os.read_entire_file(stat_path, context.temp_allocator); err == nil {
			s := string(data)
			if rp := strings.last_index_byte(s, ')'); rp >= 0 && rp + 2 < len(s) {
				st := s[rp + 2]
				if st == 'Z' || st == 'X' do return false
			}
		}
	}
	return true
}
