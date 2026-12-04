#+build !windows
package engine

import "base:runtime"
import "core:os"
import "core:sync"
import "core:time"

BG_Process :: struct {
	proc_h: os.Process,
	active: bool,
	pid:    int,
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
		if err != nil || st.exited {
			_ = os.process_close(ph)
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
		_ = os.process_close(ph)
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
	return BG_Process{proc_h = ph, active = true, pid = ph.pid}, true
}

bg_process_poll :: proc(p: ^BG_Process) -> (exited: bool, exit_code: int) {
	if p == nil || !p.active do return true, 0
	st, err := os.process_wait(p.proc_h, 0)
	if err != nil || !st.exited do return false, 0
	_ = os.process_close(p.proc_h)
	p^ = {}
	return true, st.exit_code
}

bg_process_wait :: proc(p: ^BG_Process, timeout_ms: u32 = 25000) -> (exited: bool, exit_code: int) {
	if p == nil || !p.active do return true, 0
	wolf_guard_blocking_begin()
	defer wolf_guard_blocking_end()

	st, err := os.process_wait(p.proc_h, time.Duration(timeout_ms) * time.Millisecond)
	if err != nil || !st.exited {
		_ = os.process_kill(p.proc_h)
		_, _ = os.process_wait(p.proc_h, 250 * time.Millisecond)
		_ = os.process_close(p.proc_h)
		p^ = {}
		return false, -1
	}
	_ = os.process_close(p.proc_h)
	p^ = {}
	return true, st.exit_code
}

bg_process_kill :: proc(p: ^BG_Process) {
	if p == nil || !p.active do return
	_ = os.process_kill(p.proc_h)
	_, _ = os.process_wait(p.proc_h, 150 * time.Millisecond)
	_ = os.process_close(p.proc_h)
	p^ = {}
}
