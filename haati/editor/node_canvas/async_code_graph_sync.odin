package node_canvas

// =============================================================================
// GENERIC ARENA-BACKED ASYNC CODE <-> GRAPH SYNC (`async_code_graph_sync.odin`)
// =============================================================================
// Parameterized on `$Graph_T` so BOTH Blueprint Studio (`.odin` <-> `Visual_Graph`)
// AND Shader Studio V2 (`.shader.glsl` <-> `Mat_Graph_V2`) share one battle-tested
// IronLane `.Background` worker with double-buffered `mem.Dynamic_Arena` scratchpads,
// typing debounce, Syntax-Error Hold, zero redundant UI-thread clones, and a shared
// non-blocking progress/warning pill overlay!

import "base:runtime"
import "core:fmt"
import "core:math"
import "core:mem"
import "core:strings"
import "core:sync"
import "core:time"
import "haati:editor/icons"
import thm "haati:editor/theme"
import "haati:engine"
import crash_journal "haati:engine/crash_journal"
import im "haati:external/odin-imgui"

ASYNC_GRAPH_SYNC_DEFAULT_DEBOUNCE_MS :: 280.0

Async_Sync_Lift_Result :: struct($Graph_T: typeid) {
	graph:         Graph_T,
	ok:            bool,
	renamed_count: int,
	err_line:      int,
	err_summary:   string, // allocated in the worker's arena_alloc (cloned by sync engine if needed)
}

Async_Code_Graph_Sync :: struct($Graph_T: typeid) {
	started:             bool,
	stop_requested:      bool,
	debounce_ms:         f64,
	graph_allocator:     runtime.Allocator,
	job_fence:           engine.Job_Fence,
	mu:                  sync.Mutex,

	// Callbacks supplied by domain studio (Odin Blueprint or GLSL Shader Graph)
	lift_fn:             proc(path, graph_name, src: string, has_snap: bool, snap: ^Graph_T, arena_alloc: runtime.Allocator) -> Async_Sync_Lift_Result(Graph_T),
	clone_fn:            proc(src: ^Graph_T, alloc: runtime.Allocator) -> Graph_T,
	destroy_fn:          proc(g: ^Graph_T),
	transfer_layout_fn:  proc(dst, prev: ^Graph_T) -> int,

	// Double-buffered persistent arenas (reset O(1) between revisions for zero heap churn)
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
	req_snapshot:        Graph_T,

	// In-flight & published results (written by IronLane worker, consumed by UI)
	in_flight:           bool,
	in_flight_since:     time.Tick,
	pub_revision:        u64,
	applied_revision:    u64,
	pub_path:            string,
	pub_has_graph:       bool,
	pub_graph:           Graph_T,
	pub_renamed_count:   int,
	pub_holding_err:     bool,
	pub_err_line:        int,
	pub_err_summary:     string,
}

async_sync_init :: proc(
	s:                  ^Async_Code_Graph_Sync($G),
	lift_fn:            proc(path, graph_name, src: string, has_snap: bool, snap: ^G, arena_alloc: runtime.Allocator) -> Async_Sync_Lift_Result(G),
	clone_fn:           proc(src: ^G, alloc: runtime.Allocator) -> G,
	destroy_fn:         proc(g: ^G),
	transfer_layout_fn: proc(dst, prev: ^G) -> int = nil,
	debounce_ms:        f64 = ASYNC_GRAPH_SYNC_DEFAULT_DEBOUNCE_MS,
	graph_allocator:    runtime.Allocator = {},
) {
	if s == nil do return
	sync.mutex_lock(&s.mu)
	defer sync.mutex_unlock(&s.mu)
	s.lift_fn            = lift_fn
	s.clone_fn           = clone_fn
	s.destroy_fn         = destroy_fn
	s.transfer_layout_fn = transfer_layout_fn
	s.debounce_ms        = debounce_ms > 0 ? debounce_ms : ASYNC_GRAPH_SYNC_DEFAULT_DEBOUNCE_MS
	s.graph_allocator    = graph_allocator
	if s.started do return
	prev_a := context.allocator
	context.allocator = runtime.default_allocator()
	defer context.allocator = prev_a
	mem.dynamic_arena_init(&s.arenas[0])
	mem.dynamic_arena_init(&s.arenas[1])
	s.arena_slot = 0
	s.started = true
	s.stop_requested = false
}

// Cancels any pending debounced edit, invalidates any in-flight worker revision,
// discards unconsumed published graphs, and clears any Syntax-Error Hold badge.
async_sync_cancel :: proc(s: ^Async_Code_Graph_Sync($G)) {
	if s == nil do return
	sync.mutex_lock(&s.mu)
	defer sync.mutex_unlock(&s.mu)
	if !s.started do return
	prev_a := context.allocator
	context.allocator = runtime.default_allocator()
	defer context.allocator = prev_a

	s.req_revision       += 1
	s.dispatched_revision = s.req_revision
	s.pub_revision        = s.req_revision
	s.applied_revision    = s.req_revision
	if s.req_source != "" {
		delete(s.req_source)
		s.req_source = ""
	}
	if s.req_has_snapshot {
		if s.destroy_fn != nil do s.destroy_fn(&s.req_snapshot)
		s.req_snapshot = {}
		s.req_has_snapshot = false
	}
	if s.pub_has_graph {
		if s.destroy_fn != nil do s.destroy_fn(&s.pub_graph)
		s.pub_graph = {}
		s.pub_has_graph = false
	}
	if s.pub_err_summary != "" {
		delete(s.pub_err_summary)
		s.pub_err_summary = ""
	}
	s.pub_holding_err   = false
	s.pub_err_line      = 0
	s.pub_renamed_count = 0
}

async_sync_shutdown :: proc(s: ^Async_Code_Graph_Sync($G)) {
	if s == nil do return
	sync.mutex_lock(&s.mu)
	if !s.started {
		sync.mutex_unlock(&s.mu)
		return
	}
	s.stop_requested = true
	sync.mutex_unlock(&s.mu)

	engine.job_wait(&s.job_fence)

	sync.mutex_lock(&s.mu)
	prev_a := context.allocator
	context.allocator = runtime.default_allocator()
	defer context.allocator = prev_a
	if s.req_path        != "" do delete(s.req_path)
	if s.req_graph_name  != "" do delete(s.req_graph_name)
	if s.req_source      != "" do delete(s.req_source)
	if s.pub_path        != "" do delete(s.pub_path)
	if s.pub_err_summary != "" do delete(s.pub_err_summary)
	if s.req_has_snapshot && s.destroy_fn != nil do s.destroy_fn(&s.req_snapshot)
	if s.pub_has_graph    && s.destroy_fn != nil do s.destroy_fn(&s.pub_graph)
	mem.dynamic_arena_destroy(&s.arenas[0])
	mem.dynamic_arena_destroy(&s.arenas[1])
	s.started             = false
	s.stop_requested      = false
	s.arenas              = {}
	s.arena_slot          = 0
	s.req_revision        = 0
	s.dispatched_revision = 0
	s.req_edit_tick       = {}
	s.req_immediate       = false
	s.req_path            = ""
	s.req_graph_name      = ""
	s.req_source          = ""
	s.req_has_snapshot    = false
	s.req_snapshot        = {}
	s.in_flight           = false
	s.in_flight_since     = {}
	s.pub_revision        = 0
	s.applied_revision    = 0
	s.pub_path            = ""
	s.pub_has_graph       = false
	s.pub_graph           = {}
	s.pub_renamed_count   = 0
	s.pub_holding_err     = false
	s.pub_err_line        = 0
	s.pub_err_summary     = ""
	sync.mutex_unlock(&s.mu)
}

async_sync_notify_edit :: proc(
	s:               ^Async_Code_Graph_Sync($G),
	target_path:     string,
	graph_name:      string,
	source_text:     string,
	layout_snapshot: ^G = nil,
	immediate:       bool = false,
) {
	if s == nil || target_path == "" do return

	prev_a := context.allocator
	context.allocator = runtime.default_allocator()
	defer context.allocator = prev_a

	// If user cleared the buffer to whitespace, invalidate in-flight/debounced revisions,
	// discard any unconsumed `pub_graph`, and hold the last valid graph cleanly!
	if strings.trim_space(source_text) == "" {
		sync.mutex_lock(&s.mu)
		if !s.started || s.stop_requested {
			sync.mutex_unlock(&s.mu)
			return
		}
		s.req_revision       += 1
		s.dispatched_revision = s.req_revision
		s.pub_revision        = s.req_revision
		s.applied_revision    = s.req_revision
		if s.req_source != "" {
			delete(s.req_source)
			s.req_source = ""
		}
		if s.req_has_snapshot {
			if s.destroy_fn != nil do s.destroy_fn(&s.req_snapshot)
			s.req_snapshot     = {}
			s.req_has_snapshot = false
		}
		if s.pub_has_graph {
			if s.destroy_fn != nil do s.destroy_fn(&s.pub_graph)
			s.pub_graph     = {}
			s.pub_has_graph = false
		}
		if s.pub_path        != "" do delete(s.pub_path)
		if s.pub_err_summary != "" do delete(s.pub_err_summary)
		s.pub_path        = strings.clone(target_path)
		s.pub_holding_err = true
		s.pub_err_line    = 1
		s.pub_err_summary = strings.clone("Empty source — holding last valid graph")
		sync.mutex_unlock(&s.mu)
		return
	}

	sync.mutex_lock(&s.mu)
	if !s.started || s.stop_requested {
		sync.mutex_unlock(&s.mu)
		return
	}
	clone_cb := s.clone_fn
	sync.mutex_unlock(&s.mu)

	cloned_snap: G
	has_snap := false
	if layout_snapshot != nil && clone_cb != nil {
		cloned_snap = clone_cb(layout_snapshot, runtime.default_allocator())
		has_snap = true
	}

	sync.mutex_lock(&s.mu)
	if !s.started || s.stop_requested {
		destroy_cb := s.destroy_fn
		sync.mutex_unlock(&s.mu)
		if has_snap && destroy_cb != nil do destroy_cb(&cloned_snap)
		return
	}
	if s.req_path       != "" do delete(s.req_path)
	if s.req_graph_name != "" do delete(s.req_graph_name)
	if s.req_source     != "" do delete(s.req_source)
	if s.req_has_snapshot {
		if s.destroy_fn != nil do s.destroy_fn(&s.req_snapshot)
		s.req_has_snapshot = false
	}

	s.req_path       = strings.clone(target_path)
	s.req_graph_name = strings.clone(graph_name != "" ? graph_name : "graph")
	s.req_source     = strings.clone(source_text)
	if has_snap {
		s.req_snapshot     = cloned_snap
		s.req_has_snapshot = true
	}
	s.req_immediate = immediate
	s.req_edit_tick = time.tick_now()
	s.req_revision += 1
	sync.mutex_unlock(&s.mu)
	if immediate {
		_async_sync_try_dispatch_due(s, true)
	}
}

async_sync_status :: proc(s: ^Async_Code_Graph_Sync($G), allocator := context.temp_allocator) -> (
	busy:                 bool,
	progress_elapsed_sec: f64,
	holding_syntax_err:   bool,
	err_summary:          string,
	err_line:             int,
	pending_rev:          u64,
	done_rev:             u64,
) {
	if s == nil do return
	_async_sync_try_dispatch_due(s, false)
	sync.mutex_lock(&s.mu)
	defer sync.mutex_unlock(&s.mu)
	pending_rev = s.req_revision
	done_rev    = s.pub_revision
	busy        = s.started && (s.in_flight || s.req_revision > s.pub_revision)
	if busy {
		ref_tick := s.in_flight ? s.in_flight_since : s.req_edit_tick
		progress_elapsed_sec = time.duration_seconds(time.tick_since(ref_tick))
	}
	holding_syntax_err = s.pub_holding_err
	err_line           = s.pub_err_line
	if s.pub_err_summary != "" {
		err_summary = strings.clone(s.pub_err_summary, allocator)
	}
	return
}

async_sync_wait_idle :: proc(s: ^Async_Code_Graph_Sync($G), timeout_ms: int = 3000) -> bool {
	if s == nil do return true
	deadline := time.tick_add(time.tick_now(), time.Duration(max(timeout_ms, 10)) * time.Millisecond)
	for {
		_async_sync_try_dispatch_due(s, true)
		sync.mutex_lock(&s.mu)
		done := !s.started || (!s.in_flight && s.pub_revision >= s.req_revision)
		sync.mutex_unlock(&s.mu)
		if done do return true
		if time.tick_diff(time.tick_now(), deadline) <= 0 do return false
		time.sleep(2 * time.Millisecond)
	}
}

// Consumes a completed worker graph with ZERO redundant UI-thread full-graph clone when caller uses `default_allocator`.
async_sync_poll_and_apply :: proc(
	s:             ^Async_Code_Graph_Sync($G),
	dst_graph:     ^G,
	expected_path: string = "",
	allocator      := context.temp_allocator,
) -> (
	applied:     bool,
	renamed:     int,
	holding_err: bool,
	err_msg:     string,
) {
	if s == nil || dst_graph == nil do return false, 0, false, ""
	_async_sync_try_dispatch_due(s, false)

	sync.mutex_lock(&s.mu)
	if expected_path != "" && s.pub_path != "" && !engine.paths_equal(s.pub_path, expected_path) {
		sync.mutex_unlock(&s.mu)
		return false, 0, false, ""
	}
	holding_err = s.pub_holding_err
	if s.pub_err_summary != "" {
		err_msg = strings.clone(s.pub_err_summary, allocator)
	}
	ready := s.pub_revision > s.applied_revision && s.pub_has_graph
	if !ready {
		sync.mutex_unlock(&s.mu)
		return false, 0, holding_err, err_msg
	}

	cand := s.pub_graph
	pub_rn := s.pub_renamed_count
	explicit_alloc := s.graph_allocator
	s.pub_graph = {}
	s.pub_has_graph = false
	s.applied_revision = s.pub_revision
	sync.mutex_unlock(&s.mu)

	prev_alloc := context.allocator
	def_alloc := runtime.default_allocator()
	target_alloc := explicit_alloc.procedure != nil ? explicit_alloc : prev_alloc
	context.allocator = def_alloc
	defer context.allocator = prev_alloc

	rn := 0
	if s.transfer_layout_fn != nil {
		rn = s.transfer_layout_fn(&cand, dst_graph)
	}
	if target_alloc.procedure == def_alloc.procedure && target_alloc.data == def_alloc.data {
		// Zero-copy ownership transfer!
		if s.destroy_fn != nil do s.destroy_fn(dst_graph)
		dst_graph^ = cand
	} else {
		context.allocator = target_alloc
		if s.destroy_fn != nil do s.destroy_fn(dst_graph)
		if s.clone_fn != nil {
			dst_graph^ = s.clone_fn(&cand, target_alloc)
		} else {
			dst_graph^ = cand
		}
		context.allocator = def_alloc
		if s.clone_fn != nil && s.destroy_fn != nil {
			s.destroy_fn(&cand)
		}
	}
	return true, max(rn, pub_rn), holding_err, err_msg
}

@(private = "file")
_async_sync_try_dispatch_due :: proc(s: ^Async_Code_Graph_Sync($G), force_immediate: bool) {
	if engine.job_system_worker_count() == 0 {
		engine.job_system_init()
	}
	sync.mutex_lock(&s.mu)
	if !s.started || s.stop_requested || s.in_flight || s.req_revision <= s.dispatched_revision {
		sync.mutex_unlock(&s.mu)
		return
	}
	if !force_immediate && !s.req_immediate {
		elapsed := time.duration_milliseconds(time.tick_since(s.req_edit_tick))
		if elapsed < s.debounce_ms {
			sync.mutex_unlock(&s.mu)
			return
		}
	}
	s.in_flight = true
	s.in_flight_since = time.tick_now()
	s.dispatched_revision = s.req_revision
	sync.mutex_unlock(&s.mu)

	worker :: proc(ud: rawptr) {
		st := cast(^Async_Code_Graph_Sync(G))ud
		if st == nil do return
		context.assertion_failure_proc = crash_journal.assertion_failure

		sync.mutex_lock(&st.mu)
		if !st.started || st.stop_requested || st.lift_fn == nil {
			st.in_flight = false
			sync.mutex_unlock(&st.mu)
			return
		}

		cur_rev := st.req_revision
		st.dispatched_revision = cur_rev
		slot := st.arena_slot
		st.arena_slot = 1 - slot
		arena := &st.arenas[slot]
		prev_a := context.allocator
		context.allocator = runtime.default_allocator()
		mem.dynamic_arena_reset(arena)
		arena_alloc := mem.dynamic_arena_allocator(arena)

		path_cp  := strings.clone(st.req_path, arena_alloc)
		gname_cp := strings.clone(st.req_graph_name, arena_alloc)
		src_cp   := strings.clone(st.req_source, arena_alloc)
		has_snap := st.req_has_snapshot
		snap_g: G
		if has_snap && st.clone_fn != nil {
			snap_g = st.clone_fn(&st.req_snapshot, arena_alloc)
		}
		lift_cb := st.lift_fn
		context.allocator = prev_a
		sync.mutex_unlock(&st.mu)

		context.allocator = runtime.default_allocator()
		lifted := lift_cb(path_cp, gname_cp, src_cp, has_snap, has_snap ? &snap_g : nil, arena_alloc)

		sync.mutex_lock(&st.mu)
		st.in_flight = false
		if st.req_revision <= cur_rev {
			if st.pub_path        != "" do delete(st.pub_path)
			if st.pub_err_summary != "" do delete(st.pub_err_summary)
			st.pub_path = strings.clone(path_cp)

			if lifted.ok && lifted.err_summary == "" {
				if st.pub_has_graph && st.destroy_fn != nil {
					st.destroy_fn(&st.pub_graph)
				}
				st.pub_graph         = lifted.graph
				st.pub_has_graph     = true
				st.pub_renamed_count = lifted.renamed_count
				st.pub_holding_err   = false
				st.pub_err_line      = 0
				st.pub_err_summary   = ""
			} else {
				if st.destroy_fn != nil do st.destroy_fn(&lifted.graph)
				st.pub_holding_err = true
				st.pub_err_line    = lifted.err_line
				st.pub_err_summary = strings.clone(lifted.err_summary != "" ? lifted.err_summary : "Syntax incomplete")
			}
			st.pub_revision = cur_rev
		} else {
			if st.destroy_fn != nil do st.destroy_fn(&lifted.graph)
		}
		sync.mutex_unlock(&st.mu)

		_async_sync_try_dispatch_due(st, false)
	}

	engine.job_dispatch(worker, s, &s.job_fence, .Background)
}

// Shared animated async parsing veil/pill & amber Syntax-Error Hold badge for any graph canvas.
draw_async_sync_overlay :: proc(
	s:            ^Async_Code_Graph_Sync($G),
	canvas_min:   im.Vec2,
	canvas_max:   im.Vec2,
	sync_label:   string = "Syncing code to graph...",
	large_label:  string = "Parsing large edit — syncing graph...",
) -> (jump_to_line: int) {
	busy, elapsed, holding_err, err_sum, err_ln, _, _ := async_sync_status(s, context.temp_allocator)
	if !busy && !holding_err do return 0

	w := canvas_max.x - canvas_min.x
	h := canvas_max.y - canvas_min.y
	if w < 120.0 || h < 80.0 do return 0

	p  := thm.palette()
	dl := im.GetWindowDrawList()
	t  := f32(im.GetTime())

	if busy {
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

		cx := px + 22.0
		cy := py + 19.0
		for di in 0 ..< 3 {
			ang := t * 5.2 + f32(di) * 2.0943951
			dot_p := im.Vec2{cx + math.cos(ang) * 7.5, cy + math.sin(ang) * 7.5}
			alpha := 0.45 + 0.55 * (0.5 + 0.5 * math.sin(ang))
			im.DrawList_AddCircleFilled(dl, dot_p, 2.8, im.GetColorU32ImVec4(thm.with_alpha(p.accent, alpha)))
		}

		lbl := elapsed > 0.12 ? large_label : sync_label
		im.DrawList_AddText(dl, {px + 40.0, py + 10.0}, im.GetColorU32ImVec4(p.text_primary), fmt.ctprintf("%s", lbl))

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
			if im.SmallButton("Jump##async_sync_err_jmp") {
				jump_to_line = err_ln
			}
		}
	}
	return jump_to_line
}
