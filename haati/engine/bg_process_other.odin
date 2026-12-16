#+build !windows
package engine

import "base:runtime"
import "core:os"
import "core:strings"
import "core:sync"
import "core:sys/posix"
import "core:time"

BG_Process :: struct {
	proc_h: os.Process,
	active: bool,
	pid:    int,
	pgid:   int,
}

@(private = "file")
_Detached_Reaper :: struct {
	mu:    sync.Mutex,
	count: int,
	procs: [64]os.Process,
}

@(private = "file")
_reaper: _Detached_Reaper

@(private = "file")
_reap_detached_children :: proc() {
	sync.mutex_lock(&_reaper.mu)
	defer sync.mutex_unlock(&_reaper.mu)
	write_i := 0
	for i in 0 ..< _reaper.count {
		ph := _reaper.procs[i]
		st, err := os.process_wait(ph, 0)
		if err != .Timeout && (err != nil || st.exited) {
			// os.process_wait closes the process handle when it returns non-Timeout.
		} else {
			_reaper.procs[write_i] = ph
			write_i += 1
		}
	}
	_reaper.count = write_i
}

// Spawns a fire-and-forget desktop helper (`xdg-open`, `dolphin`, external IDE)
// and tracks its handle in a non-blocking reaper ring so `<defunct>` zombies never accumulate.
bg_process_spawn_detached :: proc(working_dir: string, command: []string, env: []string = nil) -> bool {
	if len(command) == 0 do return false
	_reap_detached_children()
	ph, err := os.process_start({
		working_dir = working_dir,
		command     = command,
		env         = env,
	})
	if err != nil do return false

	sync.mutex_lock(&_reaper.mu)
	if _reaper.count < len(_reaper.procs) {
		_reaper.procs[_reaper.count] = ph
		_reaper.count += 1
		sync.mutex_unlock(&_reaper.mu)
	} else {
		sync.mutex_unlock(&_reaper.mu)
	}
	return true
}

bg_process_start_to_file :: proc(
	working_dir:           string,
	command:               []string,
	env:                   []string = nil,
	log_file_path:         string   = "",
	below_normal_priority: bool     = false,
) -> (proc_out: BG_Process, ok: bool) {
	if len(command) == 0 do return {}, false
	_reap_detached_children()

	out_fd: ^os.File = nil
	if len(log_file_path) > 0 {
		fd, ferr := os.open(log_file_path, {.Write, .Create, .Trunc})
		if ferr != nil do return {}, false
		out_fd = fd
	}
	defer if out_fd != nil do os.close(out_fd)

	actual_cmd := command
	if below_normal_priority && command[0] != "/usr/bin/nice" && os.exists("/usr/bin/nice") {
		wrapped := make([dynamic]string, 0, len(command) + 3, context.temp_allocator)
		append(&wrapped, "/usr/bin/nice", "-n", "10")
		for c in command do append(&wrapped, c)
		actual_cmd = wrapped[:]
	}
	// Place managed build/helper trees into their own session/process group BEFORE exec
	// when `/usr/bin/setsid` is available (Linux/SteamOS), so `bg_process_kill` terminates
	// the entire descendant tree (`odin run` -> `mh_relaunch` -> `prebuild` -> `odin build`).
	if len(actual_cmd) > 0 && actual_cmd[0] != "/usr/bin/setsid" && !strings.has_prefix(actual_cmd[0], "-") && os.exists("/usr/bin/setsid") {
		s_wrap := make([dynamic]string, 0, len(actual_cmd) + 1, context.temp_allocator)
		append(&s_wrap, "/usr/bin/setsid")
		for c in actual_cmd do append(&s_wrap, c)
		actual_cmd = s_wrap[:]
	}

	prev_a := context.allocator
	context.allocator = runtime.default_allocator()
	ph, err := os.process_start({
		working_dir = working_dir,
		command     = actual_cmd,
		env         = env,
		stdout      = out_fd,
		stderr      = out_fd,
	})
	context.allocator = prev_a
	if err != nil do return {}, false

	// Best-effort `setpgid` fallback for macOS / systems without `/usr/bin/setsid`.
	pgid := 0
	if ph.pid > 0 {
		_ = posix.setpgid(posix.pid_t(ph.pid), posix.pid_t(ph.pid))
		my_pg := posix.getpgid(0)
		ch_pg := posix.getpgid(posix.pid_t(ph.pid))
		if ch_pg == posix.pid_t(ph.pid) && ch_pg != my_pg {
			pgid = ph.pid
		}
	}
	return BG_Process{proc_h = ph, active = true, pid = ph.pid, pgid = pgid}, true
}

@(private = "file")
_posix_kill_process_tree :: proc(p: ^BG_Process) {
	if p == nil do return
	// Re-check pgid in case `/usr/bin/setsid` completed `setsid()` just after spawn returned.
	pg := p.pgid
	my_pg := posix.getpgid(0)
	if pg <= 0 && p.pid > 0 {
		ch_pg := posix.getpgid(posix.pid_t(p.pid))
		if ch_pg == posix.pid_t(p.pid) && ch_pg != my_pg {
			pg = p.pid
		}
	}
	if pg > 0 && posix.pid_t(pg) != my_pg {
		_ = posix.killpg(posix.pid_t(pg), .SIGKILL)
	}
	_ = os.process_kill(p.proc_h)
}

bg_process_poll :: proc(p: ^BG_Process) -> (exited: bool, exit_code: int) {
	if p == nil || !p.active do return true, 0
	st, err := os.process_wait(p.proc_h, 0)
	if err == .Timeout || (err == nil && !st.exited) do return false, 0
	p^ = {}
	return true, st.exit_code
}

bg_process_wait :: proc(p: ^BG_Process, timeout_ms: u32 = 25000) -> (exited: bool, exit_code: int) {
	if p == nil || !p.active do return true, 0
	wolf_guard_blocking_begin()
	defer wolf_guard_blocking_end()

	st, err := os.process_wait(p.proc_h, time.Duration(timeout_ms) * time.Millisecond)
	if err != nil || !st.exited {
		_posix_kill_process_tree(p)
		_, _ = os.process_wait(p.proc_h, 250 * time.Millisecond)
		p^ = {}
		return false, -1
	}
	p^ = {}
	return true, st.exit_code
}

bg_process_kill :: proc(p: ^BG_Process) {
	if p == nil || !p.active do return
	_posix_kill_process_tree(p)
	_, _ = os.process_wait(p.proc_h, 150 * time.Millisecond)
	p^ = {}
}

bg_process_detach :: proc(p: ^BG_Process) {
	if p == nil || !p.active do return
	ph := p.proc_h
	p^ = {}
	st, err := os.process_wait(ph, 0)
	if err != .Timeout && (err != nil || st.exited) do return
	sync.mutex_lock(&_reaper.mu)
	if _reaper.count < len(_reaper.procs) {
		_reaper.procs[_reaper.count] = ph
		_reaper.count += 1
	}
	sync.mutex_unlock(&_reaper.mu)
}
