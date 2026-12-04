#+build !windows
#+build !linux
#+build !darwin
package overwatch_app

// Fallback no-op stubs for Overwatch V2 out-of-process hardware sampler.

sysmon_start :: proc(engine_pid: u32) {}
sysmon_stop :: proc() {}
sysmon_update_targets :: proc(engine_pid: u32, main_tid: u32, worker_count: u32, worker_tids: [64]u32, want_cpu, want_threads, want_gpu, want_mem: bool) {}
sysmon_read_snapshot :: proc() -> Sysmon_Snapshot { return {} }
