package engine

// =============================================================================
// Wolf Guard Subsystem Circuit-Breakers & Directed Dependency Freeze Table
// =============================================================================
// Protects Odin gameplay & plugin `@(update)` ticks inside Play Mode by running
// leaf subsystems inside `crash_journal.sandbox_exec`. When a pure-Odin module
// panics or bounds-traps, only that module is tripped and its direct downstream
// dependents are frozen rather than killing the whole simulation or editor.
//
// Physics (`physics2d`, `physics3d`) run un-amputatable because unwinding out of
// solver worker locks corrupts physics state.

import "base:runtime"
import "core:fmt"
import "crash_journal"
import "log"

MAX_SUBSYSTEM_BREAKERS       :: 32
MAX_QUARANTINED_ENTITIES     :: 64

Subsystem_Breaker_Slot :: struct {
	pkg_name:   string,
	tripped:    bool,
	frozen_by:  string,
	last_fault: crash_journal.Sandbox_Fault_Info,
}

Quarantined_Entity_Slot :: struct {
	handle:     Handle,
	reason_buf: [160]u8,
	reason_len: int,
	script_buf: [96]u8,
	script_len: int,
	fault_line: i32,
}

@(private = "file")
_sub_breakers: struct {
	slots: [MAX_SUBSYSTEM_BREAKERS]Subsystem_Breaker_Slot,
	count: int,
}

@(private = "file")
_entity_quarantine: struct {
	slots: [MAX_QUARANTINED_ENTITIES]Quarantined_Entity_Slot,
	count: int,
}

@(private = "file")
_sub_find_or_add :: proc(pkg_name: string) -> ^Subsystem_Breaker_Slot {
	for i in 0 ..< _sub_breakers.count {
		if _sub_breakers.slots[i].pkg_name == pkg_name {
			return &_sub_breakers.slots[i]
		}
	}
	if _sub_breakers.count >= MAX_SUBSYSTEM_BREAKERS do return nil
	slot := &_sub_breakers.slots[_sub_breakers.count]
	_sub_breakers.count += 1
	slot^ = Subsystem_Breaker_Slot{pkg_name = pkg_name}
	return slot
}

@(private = "file")
_sub_is_non_amputatable :: proc(pkg_name: string) -> bool {
	return pkg_name == "physics3d" || pkg_name == "physics2d"
}

@(private = "file")
_sub_freeze_dependents :: proc(failed_pkg: string) {
	freeze_list: []string
	switch failed_pkg {
	case "animation":
		freeze_list = {"control_rig", "animation_sequencer"}
	case "sequencer":
		freeze_list = {"animation_sequencer"}
	case "control_rig":
		freeze_list = {"animation_sequencer"}
	case "cad_csg":
		freeze_list = {"navmesh_runtime"}
	case "audio":
		freeze_list = {"sequencer"}
	}
	for dep in freeze_list {
		if s := _sub_find_or_add(dep); s != nil && !s.tripped && s.frozen_by == "" {
			s.frozen_by = failed_pkg
			log.warning(fmt.tprintf("[Wolf Guard] Froze dependent module '%s' because '%s' tripped", dep, failed_pkg))
		}
	}
}

@(private = "file")
_Sub_Tick_Thunk :: struct {
	ctx: runtime.Context,
	fn:  proc(f32),
	dt:  f32,
}

@(private = "file")
_sub_tick_thunk_proc :: proc "c" (arg: rawptr) {
	th := (^_Sub_Tick_Thunk)(arg)
	c := th.ctx
	c.assertion_failure_proc = crash_journal.sandbox_assertion_failure_proc
	context = c
	th.fn(th.dt)
}

// Runs a generated `@(update)` subsystem tick behind a circuit-breaker + dependency freeze guard.
subsystem_run_guarded :: proc(pkg_name: string, proc_name: string, dt: f32, fn: proc(f32)) {
	if fn == nil do return
	if _sub_is_non_amputatable(pkg_name) || pkg_name == "" {
		fn(dt)
		return
	}

	slot := _sub_find_or_add(pkg_name)
	if slot != nil && (slot.tripped || slot.frozen_by != "") {
		return
	}

	thunk := _Sub_Tick_Thunk{ctx = context, fn = fn, dt = dt}
	fault, ok := crash_journal.sandbox_exec(_sub_tick_thunk_proc, &thunk)
	if !ok {
		if slot != nil {
			slot.tripped    = true
			slot.last_fault = fault
		}
		_sub_freeze_dependents(pkg_name)
		log.error(fmt.tprintf("[Wolf Guard] Module '%s' (%s) tripped (%s:%d): %s — module amputated",
			pkg_name, proc_name,
			crash_journal.sandbox_fault_file(&fault),
			fault.line,
			crash_journal.sandbox_fault_reason(&fault)))
	}
}

subsystem_tripped_count :: proc() -> int {
	n := 0
	for i in 0 ..< _sub_breakers.count {
		if _sub_breakers.slots[i].tripped do n += 1
	}
	return n
}

subsystem_first_tripped_info :: proc() -> (pkg_name: string, fault: crash_journal.Sandbox_Fault_Info, has: bool) {
	for i in 0 ..< _sub_breakers.count {
		s := &_sub_breakers.slots[i]
		if s.tripped {
			return s.pkg_name, s.last_fault, true
		}
	}
	return "", {}, false
}

subsystem_is_frozen_or_tripped :: proc(pkg_name: string) -> bool {
	for i in 0 ..< _sub_breakers.count {
		s := &_sub_breakers.slots[i]
		if s.pkg_name == pkg_name {
			return s.tripped || s.frozen_by != ""
		}
	}
	return false
}

subsystem_rearm_all :: proc() {
	for i in 0 ..< _sub_breakers.count {
		_sub_breakers.slots[i].tripped    = false
		_sub_breakers.slots[i].frozen_by  = ""
		_sub_breakers.slots[i].last_fault = {}
	}
}

// Per-entity fault quarantine: isolates a single misbehaving entity's script
// without stopping sibling entities or kicking the user out of Play Mode.
subsystem_quarantine_entity :: proc(h: Handle, script_name: string, reason: string, line: i32 = 0) {
	if h == {} do return
	for i in 0 ..< _entity_quarantine.count {
		if _entity_quarantine.slots[i].handle == h {
			s := &_entity_quarantine.slots[i]
			s.script_len = copy(s.script_buf[:], script_name)
			s.reason_len = copy(s.reason_buf[:], reason)
			s.fault_line = line
			return
		}
	}
	if _entity_quarantine.count >= MAX_QUARANTINED_ENTITIES do return
	s := &_entity_quarantine.slots[_entity_quarantine.count]
	_entity_quarantine.count += 1
	s^ = Quarantined_Entity_Slot{
		handle     = h,
		fault_line = line,
	}
	s.script_len = copy(s.script_buf[:], script_name)
	s.reason_len = copy(s.reason_buf[:], reason)
}

subsystem_is_entity_quarantined :: proc(h: Handle) -> bool {
	if h == {} || _entity_quarantine.count == 0 do return false
	for i in 0 ..< _entity_quarantine.count {
		if _entity_quarantine.slots[i].handle == h do return true
	}
	return false
}

subsystem_quarantined_entity_count :: proc() -> int {
	return _entity_quarantine.count
}

subsystem_clear_entity_quarantines :: proc() {
	_entity_quarantine.count = 0
}

// Called automatically on successful F7 Hot-Swap so fixed scripts/modules resume cleanly.
subsystem_rearm_on_hot_swap :: proc() {
	subsystem_rearm_all()
	subsystem_clear_entity_quarantines()
}
