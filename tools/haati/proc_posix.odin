#+build !windows
package haati_tool

import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:sys/posix"
import "core:time"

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

process_start_time_id :: proc(pid: int) -> u64 {
	if pid <= 0 do return 0
	when ODIN_OS == .Linux {
		stat_path := fmt.tprintf("/proc/%d/stat", pid)
		if data, err := os.read_entire_file(stat_path, context.temp_allocator); err == nil {
			s := string(data)
			if rp := strings.last_index_byte(s, ')'); rp >= 0 && rp + 2 < len(s) {
				fields := strings.fields(s[rp + 2:], context.temp_allocator)
				// Field 3 (state) is fields[0]; field 22 (starttime) is fields[19].
				if len(fields) > 19 {
					if v, ok := strconv.parse_u64(fields[19]); ok do return v
				}
			}
		}
	}
	return 0
}

process_matches_identity :: proc(pid: int, start_id: u64) -> bool {
	if !process_alive(pid) do return false
	if start_id != 0 {
		cur := process_start_time_id(pid)
		if cur != 0 && cur != start_id do return false
	}
	return true
}

os_remove_dir_link_native :: proc(link_path: string) -> bool {
	if link_path == "" do return false
	return os.remove(link_path) == nil
}

Compile_Mount_Lock :: distinct rawptr

@(private = "file")
_POSIX_MOUNT_LOCK_FILE :: "builds/.active_compile_mount.lock"

compile_mount_lock_acquire :: proc(repo_key: string) -> Compile_Mount_Lock {
	_ = repo_key
	_ = os.make_directory_all("builds")
	for _ in 0 ..< 2400 {
		f, err := os.open(_POSIX_MOUNT_LOCK_FILE, {.Create, .Excl, .Write}, os.Permissions_Read_Write_All)
		if err == nil {
			body := fmt.tprintf("%d\n%d\n", os.get_pid(), process_start_time_id(os.get_pid()))
			_, _ = os.write(f, transmute([]u8)body)
			os.close(f)
			return Compile_Mount_Lock(uintptr(1))
		}
		if data, rerr := os.read_entire_file(_POSIX_MOUNT_LOCK_FILE, context.temp_allocator); rerr == nil {
			lines := strings.split_lines(strings.trim_space(string(data)), context.temp_allocator)
			lpid := 0
			lst: u64 = 0
			if len(lines) >= 1 { lpid, _ = strconv.parse_int(strings.trim_space(lines[0])) }
			if len(lines) >= 2 { lst, _ = strconv.parse_u64(strings.trim_space(lines[1])) }
			stale := false
			if lpid > 0 {
				stale = !process_matches_identity(lpid, lst)
			} else if st, serr := os.stat(_POSIX_MOUNT_LOCK_FILE, context.temp_allocator); serr == nil {
				// Avoid unlinking a freshly created 0-byte lockfile whose owner hasn't finished write() yet.
				stale = time.since(st.modification_time) > 2 * time.Second
			}
			if stale {
				_ = os.remove(_POSIX_MOUNT_LOCK_FILE)
				continue
			}
		}
		time.sleep(25 * time.Millisecond)
	}
	return nil
}

compile_mount_lock_release :: proc(lock: Compile_Mount_Lock) {
	if lock == nil do return
	if data, rerr := os.read_entire_file(_POSIX_MOUNT_LOCK_FILE, context.temp_allocator); rerr == nil {
		lines := strings.split_lines(strings.trim_space(string(data)), context.temp_allocator)
		lpid := 0
		if len(lines) >= 1 { lpid, _ = strconv.parse_int(strings.trim_space(lines[0])) }
		if lpid > 0 && lpid != os.get_pid() do return
	}
	_ = os.remove(_POSIX_MOUNT_LOCK_FILE)
}

Child_Job :: distinct rawptr

@(private = "file")
_POSIX_Child_Job :: struct {
	pid:  int,
	pgid: int,
}

@(private = "file")
_posix_kill_descendants_linux :: proc(root_pid: int) {
	when ODIN_OS == .Linux {
		if root_pid <= 0 do return
		entries, err := os.read_all_directory_by_path("/proc", context.temp_allocator)
		if err != nil do return
		ppid_map := make(map[int]int, 128, context.temp_allocator)
		for fi in entries {
			if fi.type != .Directory do continue
			cpid, pok := strconv.parse_int(fi.name)
			if !pok || cpid <= 0 do continue
			stat_path := fmt.tprintf("/proc/%d/stat", cpid)
			data, rerr := os.read_entire_file(stat_path, context.temp_allocator)
			if rerr != nil do continue
			s := string(data)
			if rp := strings.last_index_byte(s, ')'); rp >= 0 && rp + 2 < len(s) {
				fields := strings.fields(s[rp + 2:], context.temp_allocator)
				// fields[0]=state, fields[1]=ppid
				if len(fields) >= 2 {
					if pp, ok_pp := strconv.parse_int(fields[1]); ok_pp && pp > 0 {
						ppid_map[cpid] = pp
					}
				}
			}
		}
		my_pid := os.get_pid()
		for cpid, _ in ppid_map {
			if cpid == root_pid || cpid == my_pid do continue
			cur := cpid
			for _ in 0 ..< 64 {
				pp, has := ppid_map[cur]
				if !has || pp <= 1 do break
				if pp == root_pid {
					_ = posix.kill(posix.pid_t(cpid), .SIGKILL)
					break
				}
				cur = pp
			}
		}
	} else {
		_ = root_pid
	}
}

child_job_attach :: proc(p: os.Process) -> Child_Job {
	if p.pid <= 0 do return nil
	_ = posix.setpgid(posix.pid_t(p.pid), posix.pid_t(p.pid))
	my_pg := posix.getpgid(0)
	ch_pg := posix.getpgid(posix.pid_t(p.pid))
	pg := p.pid if (ch_pg == posix.pid_t(p.pid) && ch_pg != my_pg) else 0
	j := new(_POSIX_Child_Job)
	j.pid  = p.pid
	j.pgid = pg
	return Child_Job(j)
}

child_job_kill_and_close :: proc(job: Child_Job) {
	if job == nil do return
	j := cast(^_POSIX_Child_Job)job
	my_pg := posix.getpgid(0)
	pg := j.pgid
	if pg <= 0 && j.pid > 0 {
		ch_pg := posix.getpgid(posix.pid_t(j.pid))
		if ch_pg == posix.pid_t(j.pid) && ch_pg != my_pg {
			pg = j.pid
		}
	}
	if pg > 0 && posix.pid_t(pg) != my_pg {
		_ = posix.killpg(posix.pid_t(pg), .SIGKILL)
	}
	_posix_kill_descendants_linux(j.pid)
	if j.pid > 0 {
		_ = posix.kill(posix.pid_t(j.pid), .SIGKILL)
	}
	free(j)
}

child_job_close :: proc(job: Child_Job) {
	if job == nil do return
	free(cast(^_POSIX_Child_Job)job)
}

