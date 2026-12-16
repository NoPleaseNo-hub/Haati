package simulate

// In-editor simulation: tick the open scene in place, then roll it back.
// See docs/Simulate.md.
//
// Logic only, with no imgui or view dependency, so tests and tools drive a
// simulation without the editor root. Toolbar: editor/simulate_view.odin.
//
// The snapshot is the same bytes a save writes: capture is scene_serialize,
// restore is scene_reload_in_place_bytes.

import "base:runtime"
import "core:bytes"
import "core:strings"
import "core:time"
import "haati:engine"
import crash_journal "haati:engine/crash_journal"
import "haati:engine/log"
import input "haati:engine/input"
import "haati:editor/undo"

State :: enum {
    Stopped,
    Running,
    Paused,
}

// One runnable package the editor can tick. Rows come from the generated table
// (editor/sim_hosts_generated.odin), passed to install.
Host :: struct {
    name:         string,
    path:         string,
    update:       proc(dt: f32),
    fixed_update: proc(dt: f32),
}

// Editor-root state reached through callbacks: selection, phase dispatch and the
// persisted host name live in the root, which this package cannot import. An
// unset hook makes its step a no-op.
Hooks :: struct {
    selection_ids:       proc() -> []engine.Local_ID, // ids to restore after Stop
    selection_clear:     proc(),
    selection_add_id:    proc(s: ^engine.Scene, id: engine.Local_ID),
    phase:               proc(p: Phase),
    host_name_load:      proc() -> string,
    host_name_store:     proc(name: string),
    pause_changed:       proc(paused: bool),
    editor_update:       proc(dt: f32),       // editor_only plugin @(update) hooks (e.g. haati_demos)
    editor_fixed_update: proc(fixed_dt: f32), // editor_only plugin @(fixed_update) hooks
}

// Play-mode transitions (Unity's PlayModeStateChange). The root maps these onto
// engine.Phase values.
Phase :: enum {
    ExitingEditMode,
    EnteredPlayMode,
    ExitingPlayMode,
    EnteredEditMode,
}

_state: State
_hooks: Hooks
_hosts: []Host
_host: int

// The scene at Start, in the on-disk scene format, held in memory. Scenes are
// remembered by session id, not pointer: a scene unloaded during the run frees
// its struct, and a later scene can be allocated at the same address.
_snapshot: []byte
_scene_id: u32
_scene_path: string
_scene_guid: engine.Asset_GUID
_active_scene_dirty: bool
_any_scene_dirty: bool

// The scene set at Start: Stop unloads what the run loaded on top and reloads
// from their pre-Play snapshots what the run unloaded, so the editor sees the
// exact same scenes (including unsaved edits) again.
_Loaded_Scene :: struct {
    id:       u32, // engine.Scene.session_id
    path:     string,
    guid:     engine.Asset_GUID,
    dirty:    bool,
    snapshot: []byte,
}
_loaded_at_start: [dynamic]_Loaded_Scene

// Ids of the objects selected at Start. Handles hold a pool slot + generation and
// restore re-creates every object, so ids are what survives.
// Like every global here it outlives the caller, so it pins the default allocator.
_selection: [dynamic]engine.Local_ID

// Set by step, consumed by the next tick: advance one frame, then hold.
_step_pending: bool

// Last runtime assertion/VEH fault caught inside Play/Simulate `tick`.
_has_play_fault:  bool
_last_play_fault: crash_journal.Sandbox_Fault_Info

// Returns true when Play/Simulate is active AND the scene(s) had unsaved edits
// before Play started (so Quit Guard never drops pre-Play scene changes).
had_dirty_scene_at_start :: proc() -> bool {
    if _state == .Stopped do return false
    if _active_scene_dirty || _any_scene_dirty do return true
    for entry in _loaded_at_start {
        if entry.dirty do return true
    }
    return false
}

// Returns and clears the most recent runtime fault caught inside Play/Simulate.
take_last_play_fault :: proc() -> (crash_journal.Sandbox_Fault_Info, bool) {
    if !_has_play_fault do return {}, false
    f := _last_play_fault
    _last_play_fault = {}
    _has_play_fault  = false
    return f, true
}

// Deferred stop state so scripts calling `scene.quit_game()` inside `tick()`
// never tear down and restore the Edit-Mode scene mid-iteration on the stack.
@(private = "file") _in_tick: bool
@(private = "file") _stop_requested: bool

request_stop :: proc() {
    if _state == .Stopped do return
    if _in_tick {
        _stop_requested = true
    } else {
        stop()
    }
}

install :: proc(hooks: Hooks, hosts: []Host) {
    _hooks = hooks
    _hosts = hosts
    _host = 0
    engine.register_quit_game_editor_hook(request_stop)
    if _hooks.host_name_load == nil do return
    want := _hooks.host_name_load()
    if want == "" do return
    for h, i in _hosts {
        if h.name == want {
            _host = i
            return
        }
    }
}

shutdown :: proc() {
    if _state != .Stopped do stop()
    prev := context.allocator
    context.allocator = runtime.default_allocator()
    defer context.allocator = prev
    _clear_loaded_scenes()
    delete(_loaded_at_start)
    _loaded_at_start = nil
    delete(_selection)
    _selection = nil
}

state :: proc() -> State {
    return _state
}

is_active :: proc() -> bool {
    return _state != .Stopped
}

// The scene captured at Start, or nil when stopped. The hierarchy asks so it
// can keep Unload off the one scene a Stop has to restore.
scene :: proc() -> ^engine.Scene {
    return _state != .Stopped ? engine.sm_scene_find_by_session_id(_scene_id) : nil
}

// True while the scene advances. Paused holds the world without leaving.
is_ticking :: proc() -> bool {
    return _state == .Running
}

// Ask to start next frame: editor previews (the sequencer's scrub, the
// animation window's) end on ExitingEditMode, and their per-frame restore
// only lands when a frame actually renders. Starting in the same call would
// snapshot and swap the scene between a preview's apply and its restore, so
// tracks release at visibly different moments. `pending_start` gives every
// preview one clean frame to unwind before start() runs.
//
// Callers use this instead of start(); start() stays the immediate form for
// tests and anything that has already quiesced.
request_start :: proc(paused := false, step_first := false) {
    if _state != .Stopped do return
    if !_pending_start {
        _fire(.ExitingEditMode)
        _exiting_edit_fired = true
    }
    _pending_start = true
    _pending_paused = paused
    _pending_step = step_first
}

// Whether a start is queued for the next tick_pending call.
start_pending :: proc() -> bool {
    return _pending_start
}

// One call per editor frame, before the views draw: runs a queued start.
tick_pending :: proc() {
    if !_pending_start do return
    _pending_start = false
    want_step := _pending_step
    _pending_step = false
    if start(_pending_paused) && want_step {
        _step_pending = true
    }
}

@(private) _pending_start: bool
@(private) _pending_paused: bool
@(private) _pending_step: bool
@(private) _exiting_edit_fired: bool
@(private = "file") _saved_time_scale: f32 = 1.0

// Capture the open scene, then start ticking it. `paused` starts on frame zero
// without advancing, so the transition phases fire in the state callers observe.
start :: proc(paused := false) -> bool {
    if _state != .Stopped do return false
    _abort_exiting_edit :: proc() {
        if _exiting_edit_fired {
            _exiting_edit_fired = false
            _fire(.EnteredEditMode)
        }
    }
    if !available() {
        _abort_exiting_edit()
        log.error("Simulate: no sim host")
        return false
    }

    scene := engine.sm_scene_get_active()
    if scene == nil {
        _abort_exiting_edit()
        log.error("Simulate: no active scene")
        return false
    }

    // Stop transient Edit-Mode viewport previews (e.g. Scene 2D physics/menu preview)
    // BEFORE snapshotting the pre-Play scene so preview displacements never bake into Stop restore.
    if !_exiting_edit_fired {
        _fire(.ExitingEditMode)
        _exiting_edit_fired = true
    }

    snapshot, ok := engine.scene_serialize(scene)
    if !ok {
        _abort_exiting_edit()
        log.error("Simulate: failed to capture scene snapshot")
        return false
    }

    // The snapshot outlives this call by the whole length of the run, so it
    // cannot keep the CALLER's allocator: scene_serialize hands back memory
    // from context.allocator, and whoever pressed Play may be running on a
    // scoped or per-frame one. Reusing that memory rewrites bytes inside the
    // snapshot, which shows up as "snapshot restore failed" on Stop with the
    // scene left in its simulated state — a lost edit, at the point the user
    // is least expecting one. Pin it to the default allocator, like every
    // other global here.
    _snapshot = make([]byte, len(snapshot), runtime.default_allocator())
    copy(_snapshot, snapshot)
    delete(snapshot)
    _scene_id = scene.session_id
    _scene_path = strings.clone(scene.path, runtime.default_allocator())
    _scene_guid = scene.asset_guid
    _active_scene_dirty = scene.dirty
    _any_scene_dirty = scene.dirty
    if sm := engine.ctx_scene_manager(); sm != nil {
        for sc in sm.loaded[:sm.count] {
            if sc != nil && sc.dirty {
                _any_scene_dirty = true
                break
            }
        }
    }
    _record_loaded_scenes()

    {
        prev := context.allocator
        context.allocator = runtime.default_allocator()
        defer context.allocator = prev
        clear(&_selection)
        if _hooks.selection_ids != nil {
            for id in _hooks.selection_ids() do append(&_selection, id)
        }
    }

    engine.wg_firewall_reset()
    engine.clear_time_scale_override()
    _saved_time_scale = engine.time_scale()
    if _saved_time_scale <= 0.0 {
        log.warning("Simulate: time_scale was 0.0 on Play start; resetting to 1.0 so simulation is not frozen")
        engine.reset_time_scale()
        _saved_time_scale = 1.0
    }

    if !_exiting_edit_fired {
        _fire(.ExitingEditMode)
    }
    _exiting_edit_fired = false
    // From here undo only walks through what the run records (undo.play_begin).
    undo.play_begin(undo.get())
    _state = paused ? .Paused : .Running
    _sync_context()
    engine.fixed_reset()
    _fire(.EnteredPlayMode)
    if paused && _hooks.pause_changed != nil do _hooks.pause_changed(true)
    return true
}

// Roll the scene back to its state at Start.
stop :: proc() {
    _pending_start = false
    _pending_step = false
    _stop_requested = false
    if _state == .Stopped {
        if _exiting_edit_fired {
            _exiting_edit_fired = false
            _fire(.EnteredEditMode)
        }
        return
    }
    _exiting_edit_fired = false

    _fire(.ExitingPlayMode)

    // Selection first, while its handles are still live, so the inspector and
    // gizmos let go before anything is destroyed.
    if _hooks.selection_clear != nil do _hooks.selection_clear()

    // The run's scene edits leave the undo stack: they target objects Stop
    // replaces. Edits from before Play stay and find their objects again in
    // the restored scene. Asset edits stay.
    undo.play_end(undo.get())

    _restore_scene_set()
    restored := false
    if _snapshot != nil {
        if target := engine.sm_scene_find_by_session_id(_scene_id); target != nil {
            restored = _restore(target)
        } else if rebuilt := engine.scene_load_additive_bytes(_snapshot, _scene_guid, _scene_path, _scene_id, _active_scene_dirty); rebuilt != nil {
            // Active scene was unloaded or replaced during Play: recreate it
            // directly from the captured pre-Play snapshot and make it active.
            engine.sm_scene_set_active(rebuilt)
            if _hooks.selection_add_id != nil {
                for id in _selection do _hooks.selection_add_id(rebuilt, id)
            }
            clear(&_selection)
            restored = true
        }
    }
    if !restored && _snapshot != nil {
        log.error("Simulate: snapshot restore failed - the scene was NOT restored; reopen it from Project")
    }

    delete(_snapshot, runtime.default_allocator())
    _snapshot = nil
    _scene_id = 0
    _scene_guid = {}
    _active_scene_dirty = false
    _any_scene_dirty = false
    if _scene_path != "" {
        delete(_scene_path, runtime.default_allocator())
        _scene_path = ""
    }

    _state = .Stopped
    _sync_context()
    engine.fixed_reset()
    engine.clear_time_scale_override()
    engine.time_settings.time_scale = _saved_time_scale > 0.0 ? _saved_time_scale : 1.0
    engine.wg_firewall_reset()
    engine.subsystem_rearm_all()
    engine.debug_print_hud_clear()
    _fire(.EnteredEditMode)
}

set_paused :: proc(paused: bool) {
    if _state == .Stopped do return
    was_paused := _state == .Paused
    _state = paused ? .Paused : .Running
    _sync_context()
    if was_paused != paused && _hooks.pause_changed != nil {
        _hooks.pause_changed(paused)
    }
}

toggle_pause :: proc() {
    switch _state {
    case .Running: set_paused(true)
    case .Paused:  set_paused(false)
    case .Stopped:
    }
}

// Advance one frame, then hold. From Running this pauses first; from Stopped it
// enters a held simulation.
step :: proc() {
    switch _state {
    case .Stopped:
        if !start(paused = true) do return
    case .Running:
        _state = .Paused
        _sync_context()
        if _hooks.pause_changed != nil do _hooks.pause_changed(true)
    case .Paused:
    }
    _step_pending = true
}

// Advance the simulation for one frame, in the app loop's order: fixed ticks from
// the accumulator, then the frame tick.
//
// A step advances exactly one fixed tick and one frame tick, ignoring the
// accumulator. A normal run uses it, so gameplay speed matches standalone.
tick :: proc(dt: f32) {
    if _state == .Stopped do return

    step := _step_pending
    _step_pending = false
    if !is_ticking() && !step do return

    host, ok := active_host()
    if !ok do return

    g_scale := engine.time_scale()
    step_dt := engine.fixed_dt() * (g_scale if g_scale > 0.0 else 1.0)
    engine.begin_frame_time(step_dt if step else dt)
    fdt     := step_dt if step else engine.scaled_fixed_dt()
    steps   := 1 if step else engine.fixed_frame_ticks(dt)

    _Sim_Step_Thunk :: struct {
        parent_ctx: runtime.Context,
        fn:         proc(dt: f32),
        dt:         f32,
    }
    _sim_step_thunk_proc :: proc "c" (arg: rawptr) {
        th := (^_Sim_Step_Thunk)(arg)
        ctx := th.parent_ctx
        ctx.assertion_failure_proc = crash_journal.sandbox_assertion_failure_proc
        context = ctx
        th.fn(th.dt)
    }

    t_sim_0 := time.tick_now()
    _in_tick = true
    _stop_requested = false
    use_fixed_burst := steps > 1
    if use_fixed_burst do engine.job_burst_begin()
    for _ in 0 ..< steps {
        engine.fixed_tick_begin()
        input.fixed_latch()
        if host.fixed_update != nil {
            thunk := _Sim_Step_Thunk{parent_ctx = context, fn = host.fixed_update, dt = fdt}
            fault, ok := crash_journal.sandbox_exec_with_timeout(_sim_step_thunk_proc, &thunk, 2000)
            if !ok {
                if use_fixed_burst do engine.job_burst_end()
                _in_tick = false
                _last_play_fault = fault
                _has_play_fault  = true
                log.errorf("[WolfGuard] Caught fixed_update fault (%s:%d %s): %s — stopping Play and rolling back scene",
                    crash_journal.sandbox_fault_file(&fault), fault.line,
                    crash_journal.sandbox_fault_proc(&fault), crash_journal.sandbox_fault_reason(&fault))
                stop()
                return
            }
            if _stop_requested || _state == .Stopped {
                if use_fixed_burst do engine.job_burst_end()
                _in_tick = false
                if _state != .Stopped do stop()
                return
            }
        }
        if _hooks.editor_fixed_update != nil {
            thunk := _Sim_Step_Thunk{parent_ctx = context, fn = _hooks.editor_fixed_update, dt = fdt}
            fault, ok := crash_journal.sandbox_exec_with_timeout(_sim_step_thunk_proc, &thunk, 2000)
            if !ok {
                if use_fixed_burst do engine.job_burst_end()
                _in_tick = false
                _last_play_fault = fault
                _has_play_fault  = true
                log.errorf("[WolfGuard] Caught editor_fixed_update fault (%s:%d %s): %s — stopping Play and rolling back scene",
                    crash_journal.sandbox_fault_file(&fault), fault.line,
                    crash_journal.sandbox_fault_proc(&fault), crash_journal.sandbox_fault_reason(&fault))
                stop()
                return
            }
            if _stop_requested || _state == .Stopped {
                if use_fixed_burst do engine.job_burst_end()
                _in_tick = false
                if _state != .Stopped do stop()
                return
            }
        }
        engine.fixed_tick_advance()
    }
    if use_fixed_burst do engine.job_burst_end()
    if host.update != nil || _hooks.editor_update != nil {
        engine.sim_update_begin()
        step_update_dt := step_dt if step else engine.scaled_dt(dt)
        if host.update != nil {
            thunk := _Sim_Step_Thunk{parent_ctx = context, fn = host.update, dt = step_update_dt}
            fault, ok := crash_journal.sandbox_exec_with_timeout(_sim_step_thunk_proc, &thunk, 2000)
            if !ok {
                engine.sim_update_end()
                _in_tick = false
                _last_play_fault = fault
                _has_play_fault  = true
                log.errorf("[WolfGuard] Caught update fault (%s:%d %s): %s — stopping Play and rolling back scene",
                    crash_journal.sandbox_fault_file(&fault), fault.line,
                    crash_journal.sandbox_fault_proc(&fault), crash_journal.sandbox_fault_reason(&fault))
                stop()
                return
            }
            if _stop_requested || _state == .Stopped {
                engine.sim_update_end()
                _in_tick = false
                if _state != .Stopped do stop()
                return
            }
        }
        if _hooks.editor_update != nil {
            thunk := _Sim_Step_Thunk{parent_ctx = context, fn = _hooks.editor_update, dt = step_update_dt}
            fault, ok := crash_journal.sandbox_exec_with_timeout(_sim_step_thunk_proc, &thunk, 2000)
            if !ok {
                engine.sim_update_end()
                _in_tick = false
                _last_play_fault = fault
                _has_play_fault  = true
                log.errorf("[WolfGuard] Caught editor_update fault (%s:%d %s): %s — stopping Play and rolling back scene",
                    crash_journal.sandbox_fault_file(&fault), fault.line,
                    crash_journal.sandbox_fault_proc(&fault), crash_journal.sandbox_fault_reason(&fault))
                stop()
                return
            }
            if _stop_requested || _state == .Stopped {
                engine.sim_update_end()
                _in_tick = false
                if _state != .Stopped do stop()
                return
            }
        }
        engine.sim_update_end()
    }
    _in_tick = false
    // Scrub world NaN/bounds once per render frame after fixed-ticks & update (not per substep).
    if steps > 0 || host.update != nil {
        engine.wg_firewall_scrub_world()
    }

    sim_ms := f32(time.duration_milliseconds(time.tick_since(t_sim_0)))
    _ = engine.wg_firewall_record_sim_frame(sim_ms, true)
    pause_reason_buf: [160]u8
    if req, rlen := engine.wg_firewall_take_soft_pause_request(pause_reason_buf[:]); req {
        reason_str := rlen > 0 ? string(pause_reason_buf[:rlen]) : "WolfGuard firewall paused Play Mode"
        _last_play_fault = crash_journal.Sandbox_Fault_Info{
            occurred = true,
        }
        _last_play_fault.reason_len = copy(_last_play_fault.reason[:], reason_str)
        _has_play_fault = true
        log.errorf("[WolfGuard Firewall] %s", reason_str)
        stop()
        return
    }
}

hosts :: proc() -> []Host {
    return _hosts
}

host_index :: proc() -> int {
    return _host
}

active_host :: proc() -> (Host, bool) {
    if _host < 0 || _host >= len(_hosts) do return {}, false
    return _hosts[_host], true
}

// True when `name` is the active sim host. Generated host-owned phase entries
// are guarded with this (phase_editor_run, phases_generated.odin).
host_is :: proc(name: string) -> bool {
    h, ok := active_host()
    return ok && h.name == name
}

// Stops a running simulation first: a scene must not tick with another game's
// update set.
set_host :: proc(idx: int) {
    if idx < 0 || idx >= len(_hosts) do return
    if idx == _host do return
    if is_active() do stop()
    _host = idx
    if _hooks.host_name_store != nil do _hooks.host_name_store(_hosts[idx].name)
}

// False when no runnable package is installed. The editor depends on none, so
// zero hosts is a valid build.
available :: proc() -> bool {
    _, ok := active_host()
    return ok
}

_record_loaded_scenes :: proc() {
    prev := context.allocator
    context.allocator = runtime.default_allocator()
    defer context.allocator = prev
    _clear_loaded_scenes()
    sm := engine.ctx_scene_manager()
    for i in 0 ..< sm.count {
        sc := sm.loaded[i]
        if sc == nil do continue
        var_snap: []byte = nil
        if sc.session_id != _scene_id {
            if raw_snap, ok := engine.scene_serialize(sc); ok {
                var_snap = make([]byte, len(raw_snap), runtime.default_allocator())
                copy(var_snap, raw_snap)
                delete(raw_snap)
            }
        }
        append(&_loaded_at_start, _Loaded_Scene{
            id       = sc.session_id,
            path     = strings.clone(sc.path),
            guid     = sc.asset_guid,
            dirty    = sc.dirty,
            snapshot = var_snap,
        })
    }
}

_clear_loaded_scenes :: proc() {
    prev := context.allocator
    context.allocator = runtime.default_allocator()
    defer context.allocator = prev
    for l in _loaded_at_start {
        delete(l.path)
        if l.snapshot != nil do delete(l.snapshot)
    }
    clear(&_loaded_at_start)
}

// Back to the scene set of Start: scenes the run loaded additively go, scenes
// it unloaded come back from disk, and any other scenes present at Start are
// restored from their snapshots so runtime-spawned objects never leak.
_restore_scene_set :: proc() {
    sm := engine.ctx_scene_manager()
    // Iterate in reverse because `sm_scene_unload` compacts `sm.loaded` in place.
    for i := sm.count - 1; i >= 0; i -= 1 {
        sc := sm.loaded[i]
        if sc == nil do continue
        known := false
        for l in _loaded_at_start do if l.id == sc.session_id { known = true; break }
        if !known do engine.sm_scene_unload(sc)
    }
    for l in _loaded_at_start {
        if l.id == _scene_id do continue
        if existing := engine.sm_scene_find_by_session_id(l.id); existing != nil {
            if l.snapshot != nil {
                cur_snap, ser_ok := engine.scene_serialize(existing)
                same := ser_ok && bytes.equal(cur_snap, l.snapshot)
                delete(cur_snap)
                if !same {
                    if reloaded := engine.scene_reload_in_place_bytes(existing, l.snapshot, l.guid, l.path); reloaded != nil {
                        reloaded.dirty = l.dirty
                    }
                } else {
                    existing.dirty = l.dirty
                }
            }
            continue
        }
        if l.snapshot != nil {
            _ = engine.scene_load_additive_bytes(l.snapshot, l.guid, l.path, l.id, l.dirty)
        } else if l.path != "" {
            if reloaded := engine.scene_load_additive_path(l.path); reloaded != nil {
                reloaded.session_id = l.id
                reloaded.dirty = l.dirty
            }
        }
    }
    _clear_loaded_scenes()
}

// Deserialize the snapshot back over the simulated scene, then re-resolve
// selection by id. Scoped to that one scene, keeping its slot and active status;
// additively loaded scenes are untouched.
//
// Not atomic: on failure the target scene is already destroyed.
_restore :: proc(target: ^engine.Scene) -> bool {
    scene := engine.scene_reload_in_place_bytes(
        target, _snapshot, target.asset_guid, _scene_path)
    if scene == nil do return false
    engine.sm_scene_set_active(scene)
    scene.dirty = _active_scene_dirty

    // Objects the game destroyed are absent from the restored scene too, so they
    // do not resolve and drop out of the selection.
    if _hooks.selection_add_id != nil {
        for id in _selection do _hooks.selection_add_id(scene, id)
    }
    clear(&_selection)
    return true
}

// Feeds engine.application_is_playing(). True from Start to Stop, paused
// included.
_sync_context :: proc() {
    if uc := engine.ctx_get(); uc != nil {
        uc.is_playing = _state != .Stopped
    }
}

_fire :: proc(p: Phase) {
    if _hooks.phase != nil do _hooks.phase(p)
}
