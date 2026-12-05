package visual_script

// =============================================================================
// ARENA-BACKED 100% ASYNC `.odin` <-> BLUEPRINT LIVE SYNC (`bodin_async_sync.odin`)
// =============================================================================
// Keeps the Odin Code Editor and Blueprint Graph Canvas continuously synced in
// RAM without clicking Compile and without ever stalling the UI thread:
//   - Lock-free IronLane `.Background` job dispatch with double-buffered
//     `mem.Dynamic_Arena` scratchpads (`mem.dynamic_arena_reset` per revision).
//   - `280 ms` typing debounce (or `0 ms` immediate when switching tabs/views).
//   - Syntax-Error Hold: partial/malformed keystrokes never shatter or blank the
//     active Blueprint graph — the last valid graph stays intact until valid.
//   - Structural Rename Identity Preservation: delegates to
//     `vg_transfer_graph_layout_preserving_renames` so renamed procedures keep
//     exact canvas `(x, y)` coordinates, wires, and comments.

import "base:runtime"
import "core:fmt"
import "core:math"
import "core:mem"
import "core:os"
import "core:strings"
import "core:sync"
import "core:time"
import cs "haati:editor/code_studio"
import "haati:editor/icons"
import thm "haati:editor/theme"
import "haati:engine"
import crash_journal "haati:engine/crash_journal"
import im "haati:external/odin-imgui"

BODIN_ASYNC_SYNC_DEBOUNCE_MS :: 280

@(private = "file")
_Async_Sync_State :: struct {
	started:             bool,
	stop_requested:      bool,
	job_fence:           engine.Job_Fence,
	mu:                  sync.Mutex,

	// Double-buffered persistent arenas (reset between revisions for zero heap churn)
	arenas:              [2]mem.Dynamic_Arena,
	arena_slot:          int,

	// Request state (written by UI thread)
	req_revision:        u64,
	dispatched_revision: u64,
	req_edit_tick:       time.Tick,
	req_immediate:       bool,
	req_path:            string,
	req_graph_name:      string,
	req_source:          string,
	req_has_snapshot:    bool,
	req_snapshot:        engine.Visual_Graph,

	// In-flight & published results (written by IronLane worker, consumed by UI)
	in_flight:           bool,
	in_flight_since:     time.Tick,
	pub_revision:        u64,
	applied_revision:    u64,
	pub_path:            string,
	pub_has_graph:       bool,
	pub_graph:           engine.Visual_Graph,
	pub_renamed_count:   int,
	pub_holding_err:     bool,
	pub_err_line:        int,
	pub_err_summary:     string,
}

@(private = "file")
_bsync: _Async_Sync_State

bodin_async_sync_init :: proc() {
	sync.mutex_lock(&_bsync.mu)
	defer sync.mutex_unlock(&_bsync.mu)
	if _bsync.started do return
	prev_a := context.allocator
	context.allocator = runtime.default_allocator()
	defer context.allocator = prev_a
	mem.dynamic_arena_init(&_bsync.arenas[0])
	mem.dynamic_arena_init(&_bsync.arenas[1])
	_bsync.arena_slot = 0
	_bsync.started = true
	_bsync.stop_requested = false
}

bodin_async_sync_shutdown :: proc() {
	sync.mutex_lock(&_bsync.mu)
	if !_bsync.started {
		sync.mutex_unlock(&_bsync.mu)
		return
	}
	_bsync.stop_requested = true
	sync.mutex_unlock(&_bsync.mu)

	engine.job_wait(&_bsync.job_fence)

	sync.mutex_lock(&_bsync.mu)
	prev_a := context.allocator
	context.allocator = runtime.default_allocator()
	defer context.allocator = prev_a
	if _bsync.req_path       != "" do delete(_bsync.req_path)
	if _bsync.req_graph_name != "" do delete(_bsync.req_graph_name)
	if _bsync.req_source     != "" do delete(_bsync.req_source)
	if _bsync.pub_path       != "" do delete(_bsync.pub_path)
	if _bsync.pub_err_summary != "" do delete(_bsync.pub_err_summary)
	if _bsync.req_has_snapshot do engine.vg_destroy_graph(&_bsync.req_snapshot)
	if _bsync.pub_has_graph    do engine.vg_destroy_graph(&_bsync.pub_graph)
	mem.dynamic_arena_destroy(&_bsync.arenas[0])
	mem.dynamic_arena_destroy(&_bsync.arenas[1])
	_bsync.started             = false
	_bsync.stop_requested      = false
	_bsync.arenas              = {}
	_bsync.arena_slot          = 0
	_bsync.req_revision        = 0
	_bsync.dispatched_revision = 0
	_bsync.req_edit_tick       = {}
	_bsync.req_immediate       = false
	_bsync.req_path            = ""
	_bsync.req_graph_name      = ""
	_bsync.req_source          = ""
	_bsync.req_has_snapshot    = false
	_bsync.req_snapshot        = {}
	_bsync.in_flight           = false
	_bsync.in_flight_since     = {}
	_bsync.pub_revision        = 0
	_bsync.applied_revision    = 0
	_bsync.pub_path            = ""
	_bsync.pub_has_graph       = false
	_bsync.pub_graph           = {}
	_bsync.pub_renamed_count   = 0
	_bsync.pub_holding_err     = false
	_bsync.pub_err_line        = 0
	_bsync.pub_err_summary     = ""
	sync.mutex_unlock(&_bsync.mu)
}

bodin_async_sync_notify_edit :: proc(
	target_path:     string,
	graph_name:      string,
	source_text:     string,
	layout_snapshot: ^engine.Visual_Graph = nil,
	immediate:       bool = false,
) {
	if target_path == "" || strings.trim_space(source_text) == "" do return
	bodin_async_sync_init()

	prev_a := context.allocator
	context.allocator = runtime.default_allocator()
	defer context.allocator = prev_a

	cloned_snap: engine.Visual_Graph
	has_snap := false
	if layout_snapshot != nil {
		cloned_snap = engine.vg_clone_graph(layout_snapshot, runtime.default_allocator())
		has_snap = true
	}

	sync.mutex_lock(&_bsync.mu)
	if _bsync.req_path       != "" do delete(_bsync.req_path)
	if _bsync.req_graph_name != "" do delete(_bsync.req_graph_name)
	if _bsync.req_source     != "" do delete(_bsync.req_source)
	if _bsync.req_has_snapshot {
		engine.vg_destroy_graph(&_bsync.req_snapshot)
		_bsync.req_has_snapshot = false
	}

	_bsync.req_path         = strings.clone(target_path)
	_bsync.req_graph_name   = strings.clone(graph_name != "" ? graph_name : "blueprint")
	_bsync.req_source       = strings.clone(source_text)
	if has_snap {
		_bsync.req_snapshot     = cloned_snap
		_bsync.req_has_snapshot = true
	}
	_bsync.req_immediate    = immediate
	_bsync.req_edit_tick    = time.tick_now()
	_bsync.req_revision    += 1
	sync.mutex_unlock(&_bsync.mu)
	if immediate {
		_bodin_try_dispatch_due(true)
	}
}

bodin_async_sync_status :: proc(allocator := context.temp_allocator) -> (
	busy:                 bool,
	progress_elapsed_sec: f64,
	holding_syntax_err:   bool,
	err_summary:          string,
	err_line:             int,
	pending_rev:          u64,
	done_rev:             u64,
) {
	_bodin_try_dispatch_due(false)
	sync.mutex_lock(&_bsync.mu)
	defer sync.mutex_unlock(&_bsync.mu)
	pending_rev = _bsync.req_revision
	done_rev = _bsync.pub_revision
	busy = _bsync.started && (_bsync.in_flight || _bsync.req_revision > _bsync.pub_revision)
	if busy {
		ref_tick := _bsync.in_flight ? _bsync.in_flight_since : _bsync.req_edit_tick
		progress_elapsed_sec = time.duration_seconds(time.tick_since(ref_tick))
	}
	holding_syntax_err = _bsync.pub_holding_err
	err_line = _bsync.pub_err_line
	if _bsync.pub_err_summary != "" {
		err_summary = strings.clone(_bsync.pub_err_summary, allocator)
	}
	return
}

bodin_async_sync_wait_idle :: proc(timeout_ms: int = 3000) -> bool {
	deadline := time.tick_add(time.tick_now(), time.Duration(max(timeout_ms, 10)) * time.Millisecond)
	for {
		_bodin_try_dispatch_due(true)
		sync.mutex_lock(&_bsync.mu)
		done := !_bsync.started || (!_bsync.in_flight && _bsync.pub_revision >= _bsync.req_revision)
		sync.mutex_unlock(&_bsync.mu)
		if done do return true
		if time.tick_diff(time.tick_now(), deadline) <= 0 do return false
		time.sleep(2 * time.Millisecond)
	}
}

bodin_async_sync_poll_and_apply :: proc(
	dst_graph:     ^engine.Visual_Graph,
	expected_path: string = "",
	allocator      := context.temp_allocator,
) -> (
	applied:     bool,
	renamed:     int,
	holding_err: bool,
	err_msg:     string,
) {
	if dst_graph == nil do return false, 0, false, ""
	_bodin_try_dispatch_due(false)

	sync.mutex_lock(&_bsync.mu)
	holding_err = _bsync.pub_holding_err
	if _bsync.pub_err_summary != "" {
		err_msg = strings.clone(_bsync.pub_err_summary, allocator)
	}
	ready := _bsync.pub_revision > _bsync.applied_revision && _bsync.pub_has_graph
	if ready && expected_path != "" && _bsync.pub_path != "" && !engine.paths_equal(_bsync.pub_path, expected_path) {
		ready = false
	}
	if !ready {
		sync.mutex_unlock(&_bsync.mu)
		return false, 0, holding_err, err_msg
	}

	caller_alloc := context.allocator
	prev_a := caller_alloc
	context.allocator = runtime.default_allocator()
	defer context.allocator = prev_a

	// Take ownership of published graph under mutex, preserving any live canvas positions/renames
	cand := _bsync.pub_graph
	pub_rn := _bsync.pub_renamed_count
	_bsync.pub_graph = {}
	_bsync.pub_has_graph = false
	_bsync.applied_revision = _bsync.pub_revision
	sync.mutex_unlock(&_bsync.mu)

	_, rn := engine.vg_transfer_graph_layout_preserving_renames(&cand, dst_graph)
	context.allocator = caller_alloc
	engine.vg_destroy_graph(dst_graph)
	dst_graph^ = engine.vg_clone_graph(&cand, caller_alloc)
	context.allocator = runtime.default_allocator()
	engine.vg_destroy_graph(&cand)
	return true, max(rn, pub_rn), holding_err, err_msg
}

@(private = "file")
_bodin_try_dispatch_due :: proc(force_immediate: bool) {
	if engine.job_system_worker_count() == 0 {
		engine.job_system_init()
	}
	sync.mutex_lock(&_bsync.mu)
	if !_bsync.started || _bsync.stop_requested || _bsync.in_flight || _bsync.req_revision <= _bsync.dispatched_revision {
		sync.mutex_unlock(&_bsync.mu)
		return
	}
	if !force_immediate && !_bsync.req_immediate {
		elapsed := time.duration_milliseconds(time.tick_since(_bsync.req_edit_tick))
		if elapsed < BODIN_ASYNC_SYNC_DEBOUNCE_MS {
			sync.mutex_unlock(&_bsync.mu)
			return
		}
	}
	_bsync.in_flight = true
	_bsync.in_flight_since = time.tick_now()
	_bsync.dispatched_revision = _bsync.req_revision
	sync.mutex_unlock(&_bsync.mu)
	engine.job_dispatch(_bodin_ironlane_job, nil, &_bsync.job_fence, .Background)
}

@(private = "file")
_bodin_ironlane_job :: proc(_ud: rawptr) {
	context.assertion_failure_proc = crash_journal.assertion_failure

	sync.mutex_lock(&_bsync.mu)
	if !_bsync.started || _bsync.stop_requested {
		_bsync.in_flight = false
		sync.mutex_unlock(&_bsync.mu)
		return
	}

	cur_rev := _bsync.req_revision
	_bsync.dispatched_revision = cur_rev
	// Swap double-buffered arena scratchpad & reset in O(1)
	slot := _bsync.arena_slot
	_bsync.arena_slot = 1 - slot
	arena := &_bsync.arenas[slot]
	prev_a := context.allocator
	context.allocator = runtime.default_allocator()
	mem.dynamic_arena_reset(arena)
	arena_alloc := mem.dynamic_arena_allocator(arena)

	path_cp  := strings.clone(_bsync.req_path, arena_alloc)
	gname_cp := strings.clone(_bsync.req_graph_name, arena_alloc)
	src_cp   := strings.clone(_bsync.req_source, arena_alloc)
	has_snap := _bsync.req_has_snapshot
	snap_g: engine.Visual_Graph
	if has_snap {
		snap_g = engine.vg_clone_graph(&_bsync.req_snapshot, arena_alloc)
	}
	context.allocator = prev_a
	sync.mutex_unlock(&_bsync.mu)

	// Perform heavy AST lifting + fast Stage-A syntax check completely off the UI thread!
	context.allocator = runtime.default_allocator()
	lifted: engine.Visual_Graph
	diags, lift_ok := engine.vg_lift_odin_source_to_graph(&lifted, src_cp, gname_cp, arena_alloc)

	// Check Stage-A syntax errors too (fast arena parse)
	syn_err_msg := ""
	syn_err_line := 0
	if len(diags) > 0 {
		syn_err_line = diags[0].line
		syn_err_msg = fmt.aprintf("Ln %d: %s", diags[0].line, diags[0].message, allocator = arena_alloc)
	} else if !lift_ok {
		syn_err_msg = "Incomplete Odin syntax — waiting for valid block"
	} else {
		delim_errs := cs.check_odin_delimiter_balance(src_cp, arena_alloc)
		if len(delim_errs) > 0 {
			syn_err_line = delim_errs[0].line
			syn_err_msg = fmt.aprintf("Ln %d: %s", delim_errs[0].line, delim_errs[0].message, allocator = arena_alloc)
		}
	}

	// Preserve layout & renamed proc positions BEFORE publishing!
	renamed_cnt := 0
	if lift_ok && syn_err_msg == "" {
		if has_snap {
			_, renamed_cnt = engine.vg_transfer_graph_layout_preserving_renames(&lifted, &snap_g)
		} else if path_cp != "" {
			sib_b2 := engine.vg_odin_sibling_bodin_path(path_cp, arena_alloc)
			if sib_b2 != "" && os.exists(sib_b2) {
				if bdata, berr := os.read_entire_file(sib_b2, arena_alloc); berr == nil && engine.vg_is_bodin_sidecar_bytes(bdata) {
					_, _, _, _ = engine.vg_apply_bodin_v2_layout_overlay(&lifted, string(bdata))
				}
			} else {
				_, _, _, _ = engine.vg_load_local_layout_cache(path_cp, &lifted)
			}
		}
	}

	sync.mutex_lock(&_bsync.mu)
	_bsync.in_flight = false
	if _bsync.req_revision <= cur_rev {
		if _bsync.pub_path        != "" do delete(_bsync.pub_path)
		if _bsync.pub_err_summary != "" do delete(_bsync.pub_err_summary)
		_bsync.pub_path = strings.clone(path_cp)

		if lift_ok && syn_err_msg == "" {
			if _bsync.pub_has_graph {
				engine.vg_destroy_graph(&_bsync.pub_graph)
			}
			_bsync.pub_graph         = lifted
			_bsync.pub_has_graph     = true
			_bsync.pub_renamed_count = renamed_cnt
			_bsync.pub_holding_err   = false
			_bsync.pub_err_line      = 0
			_bsync.pub_err_summary   = ""
		} else {
			// HOLD last valid graph cleanly: drop failed draft without corrupting published state!
			engine.vg_destroy_graph(&lifted)
			_bsync.pub_holding_err = true
			_bsync.pub_err_line    = syn_err_line
			_bsync.pub_err_summary = strings.clone(syn_err_msg != "" ? syn_err_msg : "Odin syntax incomplete")
		}
		_bsync.pub_revision = cur_rev
	} else {
		// Superseded by newer keystrokes while parsing — discard cleanly without touching UI!
		engine.vg_destroy_graph(&lifted)
	}
	sync.mutex_unlock(&_bsync.mu)

	_bodin_try_dispatch_due(false)
}

// Draws the animated async parsing veil/pill over the Blueprint Canvas during heavy edits,
// or the subtle amber "Syntax incomplete — holding last valid graph" pill when mid-typing.
draw_bodin_async_sync_overlay :: proc(canvas_min, canvas_max: im.Vec2) -> (jump_to_line: int) {
	busy, elapsed, holding_err, err_sum, err_ln, _, _ := bodin_async_sync_status(context.temp_allocator)
	if !busy && !holding_err do return 0

	w := canvas_max.x - canvas_min.x
	h := canvas_max.y - canvas_min.y
	if w < 120.0 || h < 80.0 do return 0

	p  := thm.palette()
	dl := im.GetWindowDrawList()
	t  := f32(im.GetTime())

	if busy {
		// Subtle non-blocking backdrop dim when user switched from large Odin edit mid-parse
		if elapsed > 0.12 {
			fade := clamp(f32((elapsed - 0.12) * 3.0), 0.0, 1.0)
			im.DrawList_AddRectFilled(dl, canvas_min, canvas_max, im.GetColorU32ImVec4(thm.with_alpha(p.bg_canvas, 0.28 * fade)))
		}

		pill_w: f32 = 310.0
		pill_h: f32 = 44.0
		px := canvas_min.x + (w - pill_w) * 0.5
		py := canvas_min.y + 14.0
		pmin := im.Vec2{px, py}
		pmax := im.Vec2{px + pill_w, py + pill_h}

		im.DrawList_AddRectFilled(dl, pmin, pmax, im.GetColorU32ImVec4(thm.with_alpha(p.bg_popup, 0.94)), 8.0)
		im.DrawList_AddRect(dl, pmin, pmax, im.GetColorU32ImVec4(thm.with_alpha(p.accent, 0.78)), 8.0, 1.3)

		// 3 sinusoidal orbital spinner dots
		cx := px + 22.0
		cy := py + 19.0
		for di in 0 ..< 3 {
			ang := t * 5.2 + f32(di) * 2.0943951
			dot_p := im.Vec2{cx + math.cos(ang) * 7.5, cy + math.sin(ang) * 7.5}
			alpha := 0.45 + 0.55 * (0.5 + 0.5 * math.sin(ang))
			im.DrawList_AddCircleFilled(dl, dot_p, 2.8, im.GetColorU32ImVec4(thm.with_alpha(p.accent, alpha)))
		}

		lbl := elapsed > 0.12 \
			? "Parsing large Odin edit — syncing Blueprint..." \
			: "Syncing Odin AST to Blueprint..."
		im.DrawList_AddText(dl, {px + 40.0, py + 10.0}, im.GetColorU32ImVec4(p.text_primary), fmt.ctprintf("%s", lbl))

		// Animated sliding shimmer bar along bottom of pill
		bar_x0 := px + 14.0
		bar_x1 := px + pill_w - 14.0
		bar_y0 := py + pill_h - 9.0
		bar_y1 := bar_y0 + 3.5
		im.DrawList_AddRectFilled(dl, {bar_x0, bar_y0}, {bar_x1, bar_y1}, im.GetColorU32ImVec4(thm.with_alpha(p.text_muted, 0.22)), 2.0)
		track_w := bar_x1 - bar_x0
		seg_w := track_w * 0.34
		phase := math.mod(t * 0.85, 1.0)
		sx0 := bar_x0 + (track_w - seg_w) * (0.5 - 0.5 * math.cos(phase * 6.2831853))
		im.DrawList_AddRectFilled(dl, {sx0, bar_y0}, {min(sx0 + seg_w, bar_x1), bar_y1}, im.GetColorU32ImVec4(p.accent), 2.0)
	} else if holding_err {
		pill_w := min(f32(390.0), w - 24.0)
		pill_h: f32 = 28.0
		px := canvas_max.x - pill_w - 12.0
		py := canvas_min.y + 10.0
		pmin := im.Vec2{px, py}
		pmax := im.Vec2{px + pill_w, py + pill_h}
		im.DrawList_AddRectFilled(dl, pmin, pmax, im.GetColorU32ImVec4(thm.with_alpha(p.bg_popup, 0.92)), 6.0)
		im.DrawList_AddRect(dl, pmin, pmax, im.GetColorU32ImVec4(thm.with_alpha(p.status_warning, 0.72)), 6.0, 1.1)

		short_err := err_sum != "" ? err_sum : "Syntax incomplete"
		msg_c := fmt.ctprintf("%s Holding last valid graph — %s", icons.ICON_MD_WARNING, short_err)
		im.DrawList_PushClipRect(dl, pmin, {pmax.x - 62.0, pmax.y}, true)
		im.DrawList_AddText(dl, {px + 8.0, py + 6.0}, im.GetColorU32ImVec4(p.status_warning), msg_c)
		im.DrawList_PopClipRect(dl)

		if err_ln > 0 {
			im.SetCursorScreenPos({pmax.x - 56.0, py + 4.0})
			if im.SmallButton("Jump##bsync_err_jmp") {
				jump_to_line = err_ln
			}
		}
	}
	return jump_to_line
}
