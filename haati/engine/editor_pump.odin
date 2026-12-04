package engine

import "base:runtime"

// Lightweight plugin-agnostic per-frame editor async commit pump registry.
// Lets engine subsystems / plugins (like Proving Ground) drain background
// Jobs V2 staged entity commits in Edit Mode when simulation update() ticks are paused.

@(private = "file")
_editor_frame_pumps: [dynamic]proc()

editor_frame_pump_register :: proc(cb: proc()) {
	if cb == nil do return
	prev_alloc := context.allocator
	context.allocator = runtime.default_allocator()
	defer context.allocator = prev_alloc
	if _editor_frame_pumps == nil {
		_editor_frame_pumps = make([dynamic]proc(), 0, 8)
	}
	for existing in _editor_frame_pumps {
		if existing == cb do return
	}
	append(&_editor_frame_pumps, cb)
}

editor_frame_pump_run :: proc() {
	for cb in _editor_frame_pumps {
		if cb != nil do cb()
	}
}

editor_frame_pump_shutdown :: proc() {
	if _editor_frame_pumps != nil {
		delete(_editor_frame_pumps)
		_editor_frame_pumps = nil
	}
}
