package visual_script

// =============================================================================
// ARENA-BACKED 100% ASYNC `.odin` <-> BLUEPRINT LIVE SYNC (`bodin_async_sync.odin`)
// =============================================================================
// Thin Blueprint domain adapter over `node_canvas.Async_Code_Graph_Sync(Visual_Graph)`.
// All double-buffered arena scratchpads, IronLane `.Background` dispatch, typing
// debounce, Syntax-Error Hold, zero-copy ownership handoff, and progress/warning
// pill overlays live in `haati/editor/node_canvas/async_code_graph_sync.odin` and
// are shared directly with Shader Studio V2!

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:strings"
import cs "haati:editor/code_studio"
import nc "haati:editor/node_canvas"
import "haati:engine"
import im "haati:external/odin-imgui"

BODIN_ASYNC_SYNC_DEBOUNCE_MS :: 280

@(private = "file")
_bsync: nc.Async_Code_Graph_Sync(engine.Visual_Graph)

@(private = "file")
_bodin_clone_graph :: proc(src: ^engine.Visual_Graph, alloc: runtime.Allocator) -> engine.Visual_Graph {
	return engine.vg_clone_graph(src, alloc)
}

@(private = "file")
_bodin_destroy_graph :: proc(g: ^engine.Visual_Graph) {
	engine.vg_destroy_graph(g)
}

@(private = "file")
_bodin_transfer_layout :: proc(dst, prev: ^engine.Visual_Graph) -> int {
	_, rn := engine.vg_transfer_graph_layout_preserving_renames(dst, prev)
	return rn
}

@(private = "file")
_bodin_lift_worker :: proc(
	path_cp:     string,
	gname_cp:    string,
	src_cp:      string,
	has_snap:    bool,
	snap_g:      ^engine.Visual_Graph,
	arena_alloc: runtime.Allocator,
) -> nc.Async_Sync_Lift_Result(engine.Visual_Graph) {
	res: nc.Async_Sync_Lift_Result(engine.Visual_Graph)
	diags, lift_ok := engine.vg_lift_odin_source_to_graph(&res.graph, src_cp, gname_cp, arena_alloc)

	syn_err_msg  := ""
	syn_err_line := 0
	if len(diags) > 0 {
		syn_err_line = diags[0].line
		syn_err_msg  = fmt.aprintf("Ln %d: %s", diags[0].line, diags[0].message, allocator = arena_alloc)
	} else if !lift_ok {
		syn_err_msg = "Incomplete Odin syntax — waiting for valid block"
	} else {
		_, _, has_pkg := engine.extract_odin_package_name(src_cp, arena_alloc)
		if strings.trim_space(src_cp) != "" && !has_pkg {
			syn_err_line = 1
			syn_err_msg  = "Ln 1: Missing `package` declaration — holding last valid graph"
		} else {
			delim_errs := cs.check_odin_delimiter_balance(src_cp, arena_alloc)
			if len(delim_errs) > 0 {
				syn_err_line = delim_errs[0].line
				syn_err_msg  = fmt.aprintf("Ln %d: %s", delim_errs[0].line, delim_errs[0].message, allocator = arena_alloc)
			}
		}
	}

	if lift_ok && syn_err_msg == "" {
		if has_snap && snap_g != nil {
			_, res.renamed_count = engine.vg_transfer_graph_layout_preserving_renames(&res.graph, snap_g)
		} else if path_cp != "" {
			sib_b2 := engine.vg_odin_sibling_bodin_path(path_cp, arena_alloc)
			if sib_b2 != "" && os.exists(sib_b2) {
				if bdata, berr := os.read_entire_file(sib_b2, arena_alloc); berr == nil && engine.vg_is_bodin_sidecar_bytes(bdata) {
					_, _, _, _ = engine.vg_apply_bodin_v2_layout_overlay(&res.graph, string(bdata))
				}
			} else {
				_, _, _, _ = engine.vg_load_local_layout_cache(path_cp, &res.graph)
			}
		}
		res.ok = true
	} else {
		res.ok          = false
		res.err_line    = syn_err_line
		res.err_summary = syn_err_msg != "" ? syn_err_msg : "Odin syntax incomplete"
	}
	return res
}

bodin_async_sync_init :: proc() {
	nc.async_sync_init(
		&_bsync,
		_bodin_lift_worker,
		_bodin_clone_graph,
		_bodin_destroy_graph,
		_bodin_transfer_layout,
		BODIN_ASYNC_SYNC_DEBOUNCE_MS,
	)
}

bodin_async_sync_shutdown :: proc() {
	nc.async_sync_shutdown(&_bsync)
}

bodin_async_sync_cancel :: proc() {
	nc.async_sync_cancel(&_bsync)
}

bodin_async_sync_notify_edit :: proc(
	target_path:     string,
	graph_name:      string,
	source_text:     string,
	layout_snapshot: ^engine.Visual_Graph = nil,
	immediate:       bool = false,
) {
	if target_path == "" do return
	bodin_async_sync_init()
	nc.async_sync_notify_edit(
		&_bsync,
		target_path,
		graph_name != "" ? graph_name : "blueprint",
		source_text,
		layout_snapshot,
		immediate,
	)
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
	return nc.async_sync_status(&_bsync, allocator)
}

bodin_async_sync_wait_idle :: proc(timeout_ms: int = 3000) -> bool {
	return nc.async_sync_wait_idle(&_bsync, timeout_ms)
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
	// Match the exact allocator that owns `dst_graph` (`runtime.default_allocator()` for Blueprint
	// Studio's `_vs.graph`, or `dst_graph.nodes.allocator` / caller's `context.allocator` for standalone graphs)
	// so destroying and replacing `dst_graph` NEVER causes cross-allocator bad_free under Tracking_Allocator!
	owner_alloc := context.allocator
	if dst_graph == &_vs.graph {
		owner_alloc = runtime.default_allocator()
	} else if dst_graph != nil && dst_graph.nodes.allocator.procedure != nil {
		owner_alloc = dst_graph.nodes.allocator
	}
	prev_alloc := context.allocator
	context.allocator = owner_alloc
	defer context.allocator = prev_alloc
	return nc.async_sync_poll_and_apply(&_bsync, dst_graph, expected_path, allocator)
}

draw_bodin_async_sync_overlay :: proc(canvas_min, canvas_max: im.Vec2) -> (jump_to_line: int) {
	return nc.draw_async_sync_overlay(
		&_bsync,
		canvas_min,
		canvas_max,
		"Syncing Odin to Blueprint...",
		"Parsing large Odin edit — syncing Blueprint...",
	)
}
