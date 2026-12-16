package engine

// =============================================================================
// TAG-ROUTED HOT GAMEPLAY EVENT BUS (`gameplay_events.odin`)
// =============================================================================
// Double-buffered, zero-allocation POD gameplay messaging over `core.Event_Bus`:
//   - Producers emit `hot.Hot_Gameplay_Event` via `gameplay_event_emit` / `hot.emit_event`
//     tagged with an interned hierarchical `Gameplay_Tag` (e.g. `"Combat.Damage"`, `"Door.Unlock"`).
//   - Native Odin systems can poll linearly via `gameplay_event_poll` / `hot.poll_events`.
//   - Live Blueprint / `.bodin` graphs AND native `@(hot_proc)` handlers subscribe by
//     SYMBOL NAME (`hot.bind_on_event(self, "Combat", "on_combat_event")`), never raw proc pointers,
//     so Blueprint handlers hot-swap in RAM in < 0.01 ms and native handlers survive SHM relaunch.

import "base:runtime"
import "core:strings"
import "core"
import hot "hot_api"

@(private = "file")
_Gameplay_Event_Sub :: struct {
	listener:    Transform_Handle,
	tag_filter:  Gameplay_Tag, // GAMEPLAY_TAG_NONE = wildcard (matches all events)
	target_proc: string,
}

@(private = "file")
_Gameplay_Global_Sub :: struct {
	tag_prefix:  string,
	target_proc: string,
}

@(private = "file")
_Delayed_Gameplay_Event :: struct {
	ev:        hot.Hot_Gameplay_Event,
	remaining: f32,
}

@(private = "file")
_GE_MAX_DELAYED_EVENTS :: 4096

@(private = "file")
_Gameplay_Event_State :: struct {
	initialized: bool,
	bus:         core.Event_Bus(hot.Hot_Gameplay_Event),
	subs:        [dynamic]_Gameplay_Event_Sub,
	global_subs: [dynamic]_Gameplay_Global_Sub,
	delayed:     [dynamic]_Delayed_Gameplay_Event,
}

@(private = "file")
_ge_state: _Gameplay_Event_State

@(private = "file")
_ensure_ge_state :: proc() {
	if _ge_state.initialized do return
	alloc := runtime.default_allocator()
	core.event_bus_init(&_ge_state.bus, 64, alloc)
	_ge_state.subs        = make([dynamic]_Gameplay_Event_Sub, 0, 32, alloc)
	_ge_state.global_subs = make([dynamic]_Gameplay_Global_Sub, 0, 16, alloc)
	_ge_state.delayed     = make([dynamic]_Delayed_Gameplay_Event, 0, 32, alloc)
	_ge_state.initialized = true
}

// Registers a persistent global/system `@(hot_event = "Tag.Name")` handler that survives Play/Stop resets.
gameplay_event_register_global_handler :: proc(tag_prefix: string, target_proc: string) {
	if target_proc == "" do return
	_ensure_ge_state()
	alloc := runtime.default_allocator()
	for &gs in _ge_state.global_subs {
		if gs.target_proc == target_proc && gs.tag_prefix == tag_prefix do return
	}
	append(&_ge_state.global_subs, _Gameplay_Global_Sub{
		tag_prefix  = tag_prefix != "" ? strings.clone(tag_prefix, alloc) : "",
		target_proc = strings.clone(target_proc, alloc),
	})
}

// Emits a POD gameplay event tagged with `tag_name` (hierarchical, e.g. `"Combat.Damage.Fire"`).
// `target == {}` broadcasts to all matching subscribers; non-zero `target` delivers only to `target`.
gameplay_event_emit :: proc(
	tag_name: string,
	sender:   Transform_Handle = {},
	target:   Transform_Handle = {},
	vec:      [4]f32           = {},
	flags:    u32              = 0,
) -> Gameplay_Tag {
	if tag_name == "" do return GAMEPLAY_TAG_NONE
	_ensure_ge_state()
	tag := gameplay_tag_make(tag_name)
	if tag == GAMEPLAY_TAG_NONE do return GAMEPLAY_TAG_NONE
	core.event_bus_push(&_ge_state.bus, hot.Hot_Gameplay_Event{
		tag    = tag,
		sender = transform_to_hot_entity(sender),
		target = transform_to_hot_entity(target),
		vec    = vec,
		flags  = flags,
	})
	return tag
}

// Emits a POD gameplay event using an already-interned `Gameplay_Tag` (zero string work).
gameplay_event_emit_tag :: proc(
	tag:    Gameplay_Tag,
	sender: Transform_Handle = {},
	target: Transform_Handle = {},
	vec:    [4]f32           = {},
	flags:  u32              = 0,
) {
	if tag == GAMEPLAY_TAG_NONE do return
	_ensure_ge_state()
	core.event_bus_push(&_ge_state.bus, hot.Hot_Gameplay_Event{
		tag    = tag,
		sender = transform_to_hot_entity(sender),
		target = transform_to_hot_entity(target),
		vec    = vec,
		flags  = flags,
	})
}

// Emits a POD gameplay event after `delay_sec` seconds (`delay_sec <= 0` pushes immediately).
// Ideal for delayed thermal/spark/audio reactions on targets without polling timers in scripts!
gameplay_event_emit_delayed :: proc(
	tag_name:  string,
	sender:    Transform_Handle = {},
	target:    Transform_Handle = {},
	vec:       [4]f32           = {},
	flags:     u32              = 0,
	delay_sec: f32              = 0,
) -> Gameplay_Tag {
	if tag_name == "" do return GAMEPLAY_TAG_NONE
	_ensure_ge_state()
	tag := gameplay_tag_make(tag_name)
	if tag == GAMEPLAY_TAG_NONE do return GAMEPLAY_TAG_NONE
	gameplay_event_emit_tag_delayed(tag, sender, target, vec, flags, delay_sec)
	return tag
}

// Emits an already-interned `Gameplay_Tag` event after `delay_sec` seconds.
gameplay_event_emit_tag_delayed :: proc(
	tag:       Gameplay_Tag,
	sender:    Transform_Handle = {},
	target:    Transform_Handle = {},
	vec:       [4]f32           = {},
	flags:     u32              = 0,
	delay_sec: f32              = 0,
) {
	if tag == GAMEPLAY_TAG_NONE do return
	_ensure_ge_state()
	ev := hot.Hot_Gameplay_Event{
		tag    = tag,
		sender = transform_to_hot_entity(sender),
		target = transform_to_hot_entity(target),
		vec    = vec,
		flags  = flags,
	}
	if delay_sec <= 0.0001 {
		core.event_bus_push(&_ge_state.bus, ev)
		return
	}
	if len(_ge_state.delayed) >= _GE_MAX_DELAYED_EVENTS do return
	append(&_ge_state.delayed, _Delayed_Gameplay_Event{
		ev        = ev,
		remaining = delay_sec,
	})
}

// Reads the active front-buffer slice of gameplay events from the most recent swap/pump.
gameplay_event_read_all :: proc() -> []hot.Hot_Gameplay_Event {
	if !_ge_state.initialized do return nil
	return core.event_bus_read(&_ge_state.bus)
}

// Polls front-buffer gameplay events matching optional `tag_prefix` (hierarchical) and optional `target_filter`.
gameplay_event_poll :: proc(
	tag_prefix:    string,
	target_filter: Transform_Handle,
	out:           []hot.Hot_Gameplay_Event,
) -> int {
	if !_ge_state.initialized || len(out) == 0 do return 0
	filter_tag := GAMEPLAY_TAG_NONE
	if tag_prefix != "" {
		ft, found := gameplay_tag_find(tag_prefix)
		if !found do return 0
		filter_tag = ft
	}
	want_target := target_filter != {}
	want_hot    := transform_to_hot_entity(target_filter)
	n := 0
	for ev in core.event_bus_read(&_ge_state.bus) {
		if filter_tag != GAMEPLAY_TAG_NONE && !gameplay_tag_matches(ev.tag, filter_tag) do continue
		if want_target {
			is_broadcast := ev.target.generation == 0
			if !is_broadcast && ev.target != want_hot do continue
		}
		out[n] = ev
		n += 1
		if n >= len(out) do break
	}
	return n
}

// Subscribes `listener` to events matching hierarchical `tag_prefix` (empty = all events)
// by handler symbol name `target_proc` (hot-swap & SHM-relaunch safe).
gameplay_event_bind :: proc(listener: Transform_Handle, tag_prefix: string, target_proc: string) {
	if listener == {} || Handle(listener).generation == 0 || target_proc == "" do return
	_ensure_ge_state()
	alloc := runtime.default_allocator()
	ftag := GAMEPLAY_TAG_NONE
	if tag_prefix != "" {
		ftag = gameplay_tag_make(tag_prefix)
		if ftag == GAMEPLAY_TAG_NONE do return // Reject malformed whitespace/dot-only tags instead of registering wildcard
	}
	ek := _entity_key(listener)
	for &sub in _ge_state.subs {
		if _entity_key(sub.listener) == ek && sub.tag_filter == ftag {
			if sub.target_proc != "" do delete(sub.target_proc, alloc)
			sub.listener    = listener
			sub.target_proc = strings.clone(target_proc, alloc)
			return
		}
	}
	append(&_ge_state.subs, _Gameplay_Event_Sub{
		listener    = listener,
		tag_filter  = ftag,
		target_proc = strings.clone(target_proc, alloc),
	})
}

// Unsubscribes `listener` from `tag_prefix` (empty `tag_prefix` removes all subscriptions for `listener`).
gameplay_event_unbind :: proc(listener: Transform_Handle, tag_prefix: string = "") {
	if !_ge_state.initialized || listener == {} || Handle(listener).generation == 0 do return
	alloc := runtime.default_allocator()
	ek := _entity_key(listener)
	filter_all := (tag_prefix == "")
	ftag := GAMEPLAY_TAG_NONE
	if !filter_all {
		ft, found := gameplay_tag_find(tag_prefix)
		if !found do return
		ftag = ft
	}
	for i := len(_ge_state.subs) - 1; i >= 0; i -= 1 {
		if _entity_key(_ge_state.subs[i].listener) != ek do continue
		if !filter_all && _ge_state.subs[i].tag_filter != ftag do continue
		if _ge_state.subs[i].target_proc != "" do delete(_ge_state.subs[i].target_proc, alloc)
		ordered_remove(&_ge_state.subs, i)
	}
}

gameplay_event_unbind_all_for_entity :: proc(listener: Transform_Handle) {
	gameplay_event_unbind(listener, "")
}

// Appends unique live entities subscribed via `hot.bind_on_event` to `proc_name` (for WolfGuard Shadow Pre-Flight).
@(private = "package")
gameplay_event_entities_using_proc :: proc(proc_name: string, out: ^[dynamic]Transform_Handle, seen: ^map[u64]bool, w: ^World) {
	if !_ge_state.initialized || proc_name == "" || w == nil do return
	for sub in _ge_state.subs {
		if sub.target_proc != proc_name do continue
		if Handle(sub.listener).generation == 0 || !pool_valid(&w.transforms, Handle(sub.listener)) do continue
		ek := _entity_key(sub.listener)
		if !seen^[ek] {
			seen^[ek] = true
			append(out, sub.listener)
		}
	}
}

// Swaps the double-buffered event bus and dispatches all ready events to matching name-bound listeners.
// Resolves each handler by symbol name on dispatch so Blueprint VM graphs hot-swap in RAM with 0 rebuilds.
gameplay_event_pump :: proc(dt: f32) {
	// Drain completed `hot.async_dispatch` background jobs into the event bus BEFORE swapping.
	hot_async_drain_events()
	if !_ge_state.initialized do return
	// Advance delayed event queue before swapping the bus so matured events dispatch this frame.
	if len(_ge_state.delayed) > 0 {
		step := clamp(dt, f32(0), f32(0.1))
		for i := len(_ge_state.delayed) - 1; i >= 0; i -= 1 {
			_ge_state.delayed[i].remaining -= step
			if _ge_state.delayed[i].remaining <= 0.0001 {
				core.event_bus_push(&_ge_state.bus, _ge_state.delayed[i].ev)
				unordered_remove(&_ge_state.delayed, i)
			}
		}
	}
	core.event_bus_swap(&_ge_state.bus)
	events := core.event_bus_read(&_ge_state.bus)
	if len(events) == 0 do return
	w := ctx_world()

	// 1. Global/system `@(hot_event = "Tag.Name")` handlers (run even without entity listeners)
	if len(_ge_state.global_subs) > 0 {
		for ev in events {
			for gs in _ge_state.global_subs {
				if gs.tag_prefix != "" {
					ft, found := gameplay_tag_find(gs.tag_prefix)
					if !found || !gameplay_tag_matches(ev.tag, ft) do continue
				}
				if slot := hot_proc_slot_index(gs.target_proc, reserve_if_missing = false); slot >= 0 && hot_proc_slot_has_fn(slot) {
					frame: hot.Hot_Call_Frame
					frame.inputs[0] = {pin_type = .Entity,       val_ent  = ev.sender}
					frame.inputs[1] = {pin_type = .Entity,       val_ent  = ev.target}
					frame.inputs[2] = {pin_type = .Gameplay_Tag, val_u32  = u32(ev.tag)}
					frame.inputs[3] = {pin_type = .Vec4,         val_vec4 = ev.vec}
					frame.inputs[4] = {pin_type = .U32,          val_u32  = ev.flags}
					frame.input_count = 5
					t_ent := ev.target.generation != 0 ? hot_entity_to_transform(ev.target) : Transform_Handle{}
					_ = hot_proc_invoke_slot(slot, t_ent, dt, &frame)
				}
			}
		}
	}

	if w == nil do return

	// 2. Explicit entity subscriptions (`hot.bind_on_event`)
	if len(_ge_state.subs) > 0 {
		// Snapshot subscriptions onto temp allocator so handlers may safely bind/unbind during dispatch.
		snap := make([]_Gameplay_Event_Sub, len(_ge_state.subs), context.temp_allocator)
		for sub, i in _ge_state.subs {
			snap[i] = sub
			if sub.target_proc != "" {
				snap[i].target_proc = strings.clone(sub.target_proc, context.temp_allocator)
			}
		}

		for ev in events {
			is_broadcast := ev.target.generation == 0
			for sub in snap {
				if sub.listener == {} || !pool_valid(&w.transforms, Handle(sub.listener)) do continue
				if sub.tag_filter != GAMEPLAY_TAG_NONE && !gameplay_tag_matches(ev.tag, sub.tag_filter) do continue
				if !is_broadcast && transform_to_hot_entity(sub.listener) != ev.target do continue

				// 0. Live Blueprint Studio unsaved RAM preview hook (full 5-field Hot_Gameplay_Event, 0.01 ms hot-swap!)
				if visual_script_live_gameplay_event_hook != nil {
					if visual_script_live_gameplay_event_hook(sub.listener, sub.target_proc, dt, ev) {
						continue
					}
				} else if visual_script_live_callback_hook != nil {
					if visual_script_live_callback_hook(sub.listener, 0, sub.target_proc, dt, ev.vec.x, {ev.vec.x, ev.vec.y}, ev.flags != 0) {
						continue
					}
				}

				// 1. Native `@(hot_proc)` / `@(hot_event)` slot resolution by name (skipped when listener has a live override)
				if !_entity_has_live_override(w, sub.listener) {
					if slot := hot_proc_slot_index(sub.target_proc, reserve_if_missing = false); slot >= 0 && hot_proc_slot_has_fn(slot) {
						frame: hot.Hot_Call_Frame
						frame.inputs[0] = {pin_type = .Entity,       val_ent  = ev.sender}
						frame.inputs[1] = {pin_type = .Entity,       val_ent  = ev.target}
						frame.inputs[2] = {pin_type = .Gameplay_Tag, val_u32  = u32(ev.tag)}
						frame.inputs[3] = {pin_type = .Vec4,         val_vec4 = ev.vec}
						frame.inputs[4] = {pin_type = .U32,          val_u32  = ev.flags}
						frame.input_count = 5
						_ = hot_proc_invoke_slot(slot, sub.listener, dt, &frame)
						continue
					}
				}

				// 2. Live RAM Blueprint / `.bodin` custom proc handler (full 5-field payload, 0.01 ms hot-swap!)
				if _, r := transform_get_comp(sub.listener, VisualScriptRunner); r != nil && r.enabled {
					if g_disk := _get_or_load_disk_graph(r.graph_path); g_disk != nil {
						if st := _get_or_create_entity_state(sub.listener, g_disk, r); st != nil {
							_ = vg_eval_gameplay_event_proc_live(g_disk, &st.bb, sub.listener, dt, sub.target_proc, ev)
						}
					}
				}
			}
		}
	}

	// 3. Declarative Blueprint `.Event_On_Gameplay_Event` entry nodes on active VisualScriptRunner entities
	if pool := visual_script_runners(w); pool != nil {
		for ev in events {
			is_broadcast := ev.target.generation == 0
			it := pool_iterator(pool)
			for r, _ in pool_next(&it) {
				if r == nil || !r.enabled || r.owner == {} || !pool_valid(&w.transforms, Handle(r.owner)) do continue
				if !is_broadcast && transform_to_hot_entity(r.owner) != ev.target do continue
				if visual_script_live_gameplay_event_hook != nil {
					if visual_script_live_gameplay_event_hook(r.owner, "", dt, ev) {
						continue
					}
				}
				if g_disk := _get_or_load_disk_graph(r.graph_path); g_disk != nil {
					if st := _get_or_create_entity_state(r.owner, g_disk, r); st != nil {
						_ = vg_eval_gameplay_event_nodes_live(g_disk, &st.bb, r.owner, dt, ev)
					}
				}
			}
		}
	}
}

gameplay_event_reset :: proc() {
	if !_ge_state.initialized do return
	alloc := runtime.default_allocator()
	core.event_bus_clear(&_ge_state.bus)
	clear(&_ge_state.delayed)
	for sub in _ge_state.subs {
		if sub.target_proc != "" do delete(sub.target_proc, alloc)
	}
	clear(&_ge_state.subs)
}

@(phase={key=Phase.Shutdown})
gameplay_event_shutdown :: proc() {
	if !_ge_state.initialized do return
	gameplay_event_reset()
	alloc := runtime.default_allocator()
	for gs in _ge_state.global_subs {
		if gs.tag_prefix != ""  do delete(gs.tag_prefix, alloc)
		if gs.target_proc != "" do delete(gs.target_proc, alloc)
	}
	delete(_ge_state.global_subs)
	_ge_state.global_subs = nil
	core.event_bus_destroy(&_ge_state.bus)
	delete(_ge_state.subs)
	_ge_state.subs = nil
	delete(_ge_state.delayed)
	_ge_state.delayed = nil
	_ge_state.initialized = false
}
