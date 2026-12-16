package core

// =============================================================================
// DOUBLE-BUFFERED TYPED EVENT BUS (`core.Event_Bus($T)`)
// =============================================================================
// Idiomatic Odin Entity A <-> Entity B communication without OOP observer
// pointers, vtables, or re-entrancy crashes:
//   - Producers append plain value structs (`Damage_Event`, `Switch_Event`, etc.)
//     into `back` via `event_bus_push`.
//   - Consumers iterate `event_bus_read` (`front[:]`) linearly in cache order.
//   - Once per frame (or step boundary), `event_bus_swap` flips `front <-> back`
//     and clears the new `back` buffer (retaining backing capacity = 0 allocs/frame).

Event_Bus :: struct($T: typeid) {
	front: [dynamic]T,
	back:  [dynamic]T,
}

event_bus_init :: proc(b: ^Event_Bus($T), initial_cap := 32, allocator := context.allocator) {
	if b == nil do return
	b.front = make([dynamic]T, 0, initial_cap, allocator)
	b.back  = make([dynamic]T, 0, initial_cap, allocator)
}

event_bus_destroy :: proc(b: ^Event_Bus($T)) {
	if b == nil do return
	delete(b.front)
	delete(b.back)
	b.front = nil
	b.back  = nil
}

event_bus_push :: #force_inline proc(b: ^Event_Bus($T), ev: T) {
	if b == nil do return
	append(&b.back, ev)
}

event_bus_read :: #force_inline proc(b: ^Event_Bus($T)) -> []T {
	if b == nil do return nil
	return b.front[:]
}

event_bus_pending :: #force_inline proc(b: ^Event_Bus($T)) -> []T {
	if b == nil do return nil
	return b.back[:]
}

event_bus_swap :: #force_inline proc(b: ^Event_Bus($T)) {
	if b == nil do return
	b.front, b.back = b.back, b.front
	clear(&b.back)
}

event_bus_clear :: #force_inline proc(b: ^Event_Bus($T)) {
	if b == nil do return
	clear(&b.front)
	clear(&b.back)
}
