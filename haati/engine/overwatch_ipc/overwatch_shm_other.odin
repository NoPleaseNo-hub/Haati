#+build !windows
#+build !linux
#+build !darwin
package overwatch_ipc

SHM_Mapping :: struct {
	handle: rawptr,
	block:  ^Overwatch_SHM_Block,
}

shm_create :: proc(name: string) -> (m: SHM_Mapping, ok: bool) {
	b := new(Overwatch_SHM_Block)
	return SHM_Mapping{handle = b, block = b}, true
}

shm_open :: proc(name: string) -> (m: SHM_Mapping, ok: bool) {
	return {}, false
}

shm_close :: proc(m: ^SHM_Mapping) {
	if m != nil && m.block != nil {
		free(m.block)
		m.block = nil
		m.handle = nil
	}
}

current_working_set_mb :: proc() -> f32 {
	return 0
}

is_pid_alive :: proc(pid: u32) -> (alive: bool, exit_code: u32) {
	return false, 0
}

current_thread_id :: proc() -> u32 {
	return 0
}

is_process_being_debugged :: proc(pid: u32) -> bool {
	return false
}

Vault_Mapping :: struct {
	handle:     rawptr,
	wake_event: rawptr,
	view:       rawptr,
	header:     ^Wolf_Guard_Vault_Header,
}

vault_shm_create :: proc(name: string) -> (m: Vault_Mapping, ok: bool) {
	return {}, false
}

vault_shm_open :: proc(name: string) -> (m: Vault_Mapping, ok: bool) {
	return {}, false
}

vault_shm_signal_wake :: proc(m: ^Vault_Mapping) {}

vault_shm_close :: proc(m: ^Vault_Mapping) {}

raw_shm_create :: proc(name: string, size_bytes: uint) -> (m: Raw_SHM_Mapping, ok: bool) {
	return {}, false
}

raw_shm_open :: proc(name: string, size_bytes: uint) -> (m: Raw_SHM_Mapping, ok: bool) {
	return {}, false
}

raw_shm_close :: proc(m: ^Raw_SHM_Mapping, unlink_if_owner := false) {}

raw_shm_unlink :: proc(name: string) {}

wait_pid_exit :: proc(pid: u32, timeout_ms: int) -> (exit_code: u32, ok: bool) {
	return 0, false
}
