package visual_script

// =============================================================================
// OPTION C HYBRID A+B — COMPOUND COMMENT-BUBBLE LAYOUT, INCREMENTAL DELTA-SHIFT
// & FREE-SPACE POCKET PLACEMENT (`vs_compound_layout.odin`)
// =============================================================================
// Provides:
//   1. Bottom-up recursive Sugiyama layout inside Comment-Bubble Compound Frames
//      (delegating directly to `engine.vg_layout_inline_bubble` — zero duplication!).
//   2. Multi-pass directional incremental delta-shift that pushes colliding sibling
//      cards/bubbles outward on expand and records exact per-UID deltas so `[Collapse]`
//      restores every sibling to its exact pre-expansion `(x, y)` coordinate!
//   3. Recursive upward propagation: expanding a nested sub-bubble inside a parent
//      bubble pushes inner siblings, grows the parent bubble frame, and pushes outer
//      canvas siblings seamlessly.
//   4. Option B Free-Space Pocket finder (`Shift + Expand`): locates the nearest
//      unoccupied quadrant on the canvas and attaches a dashed tether wire back to
//      the origin callsite without disturbing dense surrounding layouts.

import "core:math"
import "haati:engine"

VS_Bubble_Shift_Entry :: struct {
	uid:   int,
	delta: [2]f32,
}

VS_Bubble_Shift_Map :: map[int][dynamic]VS_Bubble_Shift_Entry

vs_bubble_shift_map_clear :: proc(m: ^VS_Bubble_Shift_Map) {
	if m == nil do return
	for _, &entries in m^ {
		delete(entries)
	}
	clear(m)
}

vs_bubble_shift_map_destroy :: proc(m: ^VS_Bubble_Shift_Map) {
	if m == nil do return
	for _, &entries in m^ {
		delete(entries)
	}
	delete(m^)
	m^ = nil
}

@(private = "file")
_vs_fallback_node_size :: proc(n: ^engine.VG_Node) -> [2]f32 {
	if n == nil do return {248.0, 96.0}
	if n.kind == .Reroute_Knot do return {42.0, 34.0}
	w := max(f32(236.0), f32(len(n.title)) * 8.2 + 96.0)
	if n.kind == .Odin_Function_Node do w = max(w, 328.0)
	else if n.kind == .Math_Expr {
		_, expr_card_w := engine.vg_math_expr_layout_metrics(n.math_expr)
		w = max(w, expr_card_w)
	}
	w = clamp(w, 160.0, 460.0)
	rows := max(len(n.inputs), len(n.outputs))
	h := f32(44.0) + f32(max(rows, 1)) * 24.0
	if n.kind == .Odin_Function_Node do h += 108.0
	else if n.kind == .Math_Expr do h += 64.0
	return {w, max(h, 84.0)}
}

// When an inline node (e.g. `.Math_Expr` / Condition) widens while the user types a longer
// expression, smoothly nudge colliding right-hand siblings inside the same scope outward so
// live editing never overlaps adjacent cards like `Branch (If / Else)`.
vs_nudge_siblings_after_node_grow :: proc(
	g:            ^engine.Visual_Graph,
	node_uid:     int,
	old_w, new_w: f32,
	margin:       f32 = 28.0,
) {
	if g == nil || node_uid <= 0 || new_w <= old_w + 1.0 do return
	nd := engine.vg_find_node(g, node_uid)
	if nd == nil do return
	old_right := nd.pos.x + old_w
	new_right := nd.pos.x + new_w
	// Find if any sibling in the same bubble / subgraph sits immediately to the right and now collides.
	need_dx: f32 = 0.0
	for &sib in g.nodes {
		if sib.uid == node_uid do continue
		if sib.inline_parent_uid != nd.inline_parent_uid do continue
		if nd.inline_parent_uid == 0 && sib.owner_proc != nd.owner_proc do continue
		if sib.pos.x < old_right - 16.0 do continue
		sib_sz := _vs_fallback_node_size(&sib)
		nd_sz  := _vs_fallback_node_size(nd)
		y_overlap := nd.pos.y < sib.pos.y + sib_sz.y + 12.0 && nd.pos.y + nd_sz.y + 12.0 > sib.pos.y
		if !y_overlap do continue
		req_x := new_right + margin
		if sib.pos.x < req_x {
			need_dx = max(need_dx, req_x - sib.pos.x)
		}
	}
	if need_dx <= 0.5 do return
	for &sib in g.nodes {
		if sib.uid == node_uid do continue
		if sib.inline_parent_uid != nd.inline_parent_uid do continue
		if nd.inline_parent_uid == 0 && sib.owner_proc != nd.owner_proc do continue
		if sib.pos.x >= old_right - 16.0 {
			sib.pos.x += need_dx
			if sib.inline_expanded {
				engine.vg_shift_inline_bubble_subtree(g, sib.uid, {need_dx, 0})
			}
		}
	}
}

// Returns the visual canvas-space AABB `[rmin, rmax]` of `nd` (its full padded outer
// Comment-Bubble rect if `nd.inline_expanded`, otherwise its card rect).
vs_compound_node_effective_rect :: proc(
	g:            ^engine.Visual_Graph,
	nd:           ^engine.VG_Node,
	custom_sizes: map[int][2]f32 = nil,
) -> (rmin, rmax: [2]f32) {
	if nd == nil do return {}, {}
	if nd.inline_expanded {
		if bmin, bmax, ok := engine.vg_compute_inline_bubble_bounds(g, nd.uid, custom_sizes); ok {
			return bmin, bmax
		}
	}
	sz := _vs_fallback_node_size(nd)
	if custom_sizes != nil {
		if csz, ok_c := custom_sizes[nd.uid]; ok_c && csz.x > 1.0 && csz.y > 1.0 {
			sz = csz
		}
	}
	return nd.pos, nd.pos + sz
}

@(private = "file")
_vs_collect_descendant_uids :: proc(g: ^engine.Visual_Graph, root_uid: int, out: ^map[int]bool) {
	if g == nil || root_uid <= 0 || out == nil do return
	out^[root_uid] = true
	host := engine.vg_find_node(g, root_uid)
	own_proc := ""
	if host != nil && host.kind == .Custom_Proc_Entry && host.inline_parent_uid == 0 {
		own_proc = host.hot_proc_target != "" ? host.hot_proc_target : host.title
	}
	for {
		added := false
		for &n in g.nodes {
			if out^[n.uid] do continue
			if (n.inline_parent_uid != 0 && out^[n.inline_parent_uid]) ||
			   (own_proc != "" && n.inline_parent_uid == 0 && n.owner_proc == own_proc) {
				out^[n.uid] = true
				added = true
			}
		}
		if !added do break
	}
}

@(private = "file")
_vs_rects_overlap_with_margin :: #force_inline proc(a_min, a_max, b_min, b_max: [2]f32, margin: f32) -> bool {
	return a_min.x < b_max.x + margin && a_max.x + margin > b_min.x &&
	       a_min.y < b_max.y + margin && a_max.y + margin > b_min.y
}

// Pushes colliding sibling cards/bubbles in the same scope outward by exact minimal
// `ΔWidth / ΔHeight + margin`, cascading up to 6 passes so no secondary overlaps remain,
// and recursively propagates to outer ancestor bubbles when expanding a nested sub-bubble!
// Exact per-UID shift deltas are accumulated into `shifts_out` for lossless collapse undo.
vs_compound_delta_shift_siblings :: proc(
	g:            ^engine.Visual_Graph,
	host_uid:     int,
	bubble_min:   [2]f32,
	bubble_max:   [2]f32,
	margin:       f32 = 36.0,
	custom_sizes: map[int][2]f32 = nil,
	shifts_out:   ^[dynamic]VS_Bubble_Shift_Entry = nil,
) -> (shifted_count: int) {
	if g == nil || host_uid <= 0 do return 0
	host := engine.vg_find_node(g, host_uid)
	if host == nil do return 0

	// Build accumulated shift table (preserves prior entries if propagating up from an inner bubble)
	acc_shifts := make(map[int][2]f32, 16, context.temp_allocator)
	if shifts_out != nil {
		for e in shifts_out^ {
			acc_shifts[e.uid] = acc_shifts[e.uid] + e.delta
		}
	}

	_shift_level :: proc(
		g:            ^engine.Visual_Graph,
		cur_host_uid: int,
		cur_bmin:     [2]f32,
		cur_bmax:     [2]f32,
		margin:       f32,
		custom_sizes: map[int][2]f32,
		acc_shifts:   ^map[int][2]f32,
	) {
		cur_host := engine.vg_find_node(g, cur_host_uid)
		if cur_host == nil do return

		// Exclude `cur_host` and all its descendants from being treated as siblings
		excluded := make(map[int]bool, 16, context.temp_allocator)
		_vs_collect_descendant_uids(g, cur_host_uid, &excluded)

		parent_u := cur_host.inline_parent_uid
		scope_op := parent_u == 0 ? cur_host.owner_proc : ""
		// For root Custom_Proc_Entry bubbles (`owner_proc == proc_nm`), their canvas siblings are EventGraph (`owner_proc == ""`)
		if parent_u == 0 && cur_host.kind == .Custom_Proc_Entry {
			scope_op = ""
		}

		_Item :: struct {
			uid:   int,
			rmin:  [2]f32,
			rmax:  [2]f32,
			fixed: bool, // true for the newly expanded bubble itself
		}
		items := make([dynamic]_Item, 0, 24, context.temp_allocator)
		append(&items, _Item{uid = cur_host_uid, rmin = cur_bmin, rmax = cur_bmax, fixed = true})

		for &nd in g.nodes {
			if excluded[nd.uid] do continue
			if nd.inline_parent_uid != parent_u do continue
			if parent_u == 0 {
				is_root_sib := nd.owner_proc == scope_op || (scope_op == "" && nd.kind == .Custom_Proc_Entry)
				if !is_root_sib do continue
			}
			// Skip nodes placed in a separate Option B pocket (they manage their own free space)
			if nd.inline_tether_origin_uid != 0 && nd.uid != cur_host_uid do continue
			smin, smax := vs_compound_node_effective_rect(g, &nd, custom_sizes)
			append(&items, _Item{uid = nd.uid, rmin = smin, rmax = smax, fixed = false})
		}

		if len(items) <= 1 do return

		// Monotonic multi-pass sweep-line push (pushes downstream siblings in +X / +Y so chains
		// cascade cleanly outward with provable convergence and zero ping-pong against upper rows!)
		for _ in 0 ..< 8 {
			any_moved := false
			for i in 0 ..< len(items) {
				a := items[i]
				for j in 1 ..< len(items) {
					if i == j do continue
					b := &items[j]
					if !_vs_rects_overlap_with_margin(a.rmin, a.rmax, b.rmin, b.rmax, margin) do continue
					a_ctr := (a.rmin + a.rmax) * 0.5
					b_ctr := (b.rmin + b.rmax) * 0.5
					if !a.fixed && (b_ctr.x < a_ctr.x - 1.0 || (abs(b_ctr.x - a_ctr.x) <= 1.0 && b_ctr.y < a_ctr.y - 1.0)) {
						continue
					}

					push_r := (a.rmax.x + margin) - b.rmin.x
					push_d := (a.rmax.y + margin) - b.rmin.y
					push_l := (b.rmax.x + margin) - a.rmin.x
					push_u := (b.rmax.y + margin) - a.rmin.y

					delta: [2]f32
					if a.fixed && b_ctr.x < a.rmin.x {
						delta = {-math.ceil(push_l), 0.0}
					} else if a.fixed && b_ctr.y < a.rmin.y {
						delta = {0.0, -math.ceil(push_u)}
					} else if push_r <= push_d * 1.15 {
						delta = {math.ceil(push_r), 0.0}
					} else {
						delta = {0.0, math.ceil(push_d)}
					}
					if abs(delta.x) < 0.5 && abs(delta.y) < 0.5 do continue

					b.rmin += delta
					b.rmax += delta
					if bn := engine.vg_find_node(g, b.uid); bn != nil {
						bn.pos += delta
						if bn.inline_expanded {
							engine.vg_shift_inline_bubble_subtree(g, bn.uid, delta)
						}
					}
					acc_shifts^[b.uid] = acc_shifts^[b.uid] + delta
					any_moved = true
				}
			}
			if !any_moved do break
		}
	}

	_shift_level(g, host_uid, bubble_min, bubble_max, margin, custom_sizes, &acc_shifts)

	// Recursive upward propagation: if we expanded a nested sub-bubble inside a parent bubble,
	// recompute each ancestor bubble's enlarged bounds and shift its outer siblings too!
	anc_uid := host.inline_parent_uid
	for hop := 0; anc_uid > 0 && hop < 12; hop += 1 {
		anc := engine.vg_find_node(g, anc_uid)
		if anc == nil do break
		if ab_min, ab_max, ab_ok := engine.vg_compute_inline_bubble_bounds(g, anc_uid, custom_sizes); ab_ok {
			_shift_level(g, anc_uid, ab_min, ab_max, margin, custom_sizes, &acc_shifts)
		}
		anc_uid = anc.inline_parent_uid
	}

	if shifts_out != nil {
		clear(shifts_out)
		for u, d in acc_shifts {
			if abs(d.x) > 0.01 || abs(d.y) > 0.01 {
				append(shifts_out, VS_Bubble_Shift_Entry{uid = u, delta = d})
				shifted_count += 1
			}
		}
	} else {
		for _, d in acc_shifts {
			if abs(d.x) > 0.01 || abs(d.y) > 0.01 do shifted_count += 1
		}
	}
	return shifted_count
}

// Restores every sibling node (and its nested bubble subtree, if expanded) that was
// shifted when `host_uid` expanded, returning them to their exact pre-expansion coordinates!
vs_compound_restore_delta_shifts :: proc(
	g:        ^engine.Visual_Graph,
	host_uid: int,
	shifts:   ^VS_Bubble_Shift_Map,
) -> (restored_count: int) {
	if g == nil || host_uid <= 0 || shifts == nil do return 0
	entries, has := shifts^[host_uid]
	if !has do return 0
	for e in entries {
		if nd := engine.vg_find_node(g, e.uid); nd != nil {
			inv := -e.delta
			nd.pos += inv
			if nd.inline_expanded {
				engine.vg_shift_inline_bubble_subtree(g, nd.uid, inv)
			}
			restored_count += 1
		}
	}
	delete(entries)
	delete_key(shifts, host_uid)
	return restored_count
}

// Option B Free-Space Pocket Finder: scans concentric candidate pockets around `origin_pos`
// (preferring right -> below-right -> below -> above-right -> left) and returns the closest
// zero-overlap top-left coordinate for placing a bubble of size `bubble_size`.
vs_compound_find_free_pocket :: proc(
	g:            ^engine.Visual_Graph,
	origin_pos:   [2]f32,
	bubble_size:  [2]f32,
	exclude_uid:  int,
	margin:       f32 = 48.0,
	custom_sizes: map[int][2]f32 = nil,
) -> [2]f32 {
	if g == nil do return origin_pos + {360.0, 0.0}

	excluded := make(map[int]bool, 16, context.temp_allocator)
	if exclude_uid > 0 {
		_vs_collect_descendant_uids(g, exclude_uid, &excluded)
	}

	_Rect :: struct { rmin, rmax: [2]f32 }
	obstacles := make([dynamic]_Rect, 0, len(g.nodes), context.temp_allocator)
	for &nd in g.nodes {
		if excluded[nd.uid] || nd.inline_parent_uid != 0 do continue
		if nd.owner_proc != "" && nd.kind != .Custom_Proc_Entry do continue
		omin, omax := vs_compound_node_effective_rect(g, &nd, custom_sizes)
		append(&obstacles, _Rect{rmin = omin, rmax = omax})
	}

	// Probe ordered directional offsets around `origin_pos` across expanding rings
	dirs := [8][2]f32{
		{ 1.0,  0.0},
		{ 1.0,  0.6},
		{ 0.0,  1.0},
		{ 1.0, -0.6},
		{ 0.0, -1.0},
		{-1.0,  0.0},
		{-1.0,  0.8},
		{-1.0, -0.8},
	}
	step_x := max(bubble_size.x * 0.65, 340.0)
	step_y := max(bubble_size.y * 0.75, 240.0)

	best_pos  := origin_pos + {380.0, 0.0}
	best_dist := f32(1e18)
	found_any := false

	for ring in 1 ..= 8 {
		rf := f32(ring)
		for dir in dirs {
			cand := [2]f32{
				math.round(origin_pos.x + dir.x * step_x * rf),
				math.round(origin_pos.y + dir.y * step_y * rf),
			}
			cmin := cand
			cmax := cand + bubble_size
			hit  := false
			for ob in obstacles {
				if _vs_rects_overlap_with_margin(cmin, cmax, ob.rmin, ob.rmax, margin) {
					hit = true
					break
				}
			}
			if !hit {
				d := (cand.x - origin_pos.x) * (cand.x - origin_pos.x) + (cand.y - origin_pos.y) * (cand.y - origin_pos.y)
				if d < best_dist {
					best_dist = d
					best_pos  = cand
					found_any = true
				}
			}
		}
		if found_any do return best_pos
	}

	// Deterministic far-right fallback below all existing obstacles
	max_y := origin_pos.y
	for ob in obstacles {
		if ob.rmax.y > max_y do max_y = ob.rmax.y
	}
	return {math.round(origin_pos.x), math.round(max_y + margin + 24.0)}
}

// High-level Option C Hybrid A+B Compound Expand:
//   - Lifts the target proc body into real visual nodes (`engine.vg_expand_odin_fn_inline`)
//   - Runs local bottom-up Sugiyama layout inside the bubble (`engine.vg_layout_inline_bubble`)
//   - If `prefer_pocket` (`Shift+Expand`): places bubble in nearest unoccupied Free-Space Pocket
//     with a dashed tether wire back to `host_uid` (zero sibling displacement!).
//   - Otherwise (default in-place): runs directional incremental delta-shift pushing colliding
//     siblings outward and saving exact per-UID shift deltas in `shifts` for lossless collapse!
vs_compound_expand_node :: proc(
	g:             ^engine.Visual_Graph,
	host_uid:      int,
	shifts:        ^VS_Bubble_Shift_Map,
	prefer_pocket: bool = false,
	custom_sizes:  map[int][2]f32 = nil,
) -> (ok: bool, blocked_recursion: bool) {
	if g == nil || host_uid <= 0 do return false, false
	host := engine.vg_find_node(g, host_uid)
	if host == nil || engine.vg_is_inline_odin_stmt_node(host) do return false, false

	// Check cycle guard explicitly so caller can surface a friendly status message!
	if host.kind == .Call_Blueprint_Proc || (host.kind == .Call_Proc && host.call_import_alias == "") {
		tgt_nm := host.hot_proc_target != "" ? host.hot_proc_target : host.title
		if engine.vg_inline_bubble_has_ancestor_proc(g, host_uid, tgt_nm) {
			return false, true
		}
	}

	// Restore any prior shifts for this host before re-expanding
	if shifts != nil {
		_ = vs_compound_restore_delta_shifts(g, host_uid, shifts)
	}

	anchor := host.pos
	_, _, ok_ex := engine.vg_expand_odin_fn_inline(g, host_uid)
	if !ok_ex do return false, false

	bmin, bmax, ok_lay := engine.vg_layout_inline_bubble(g, host_uid, anchor, custom_sizes)
	if !ok_lay do return true, false

	host = engine.vg_find_node(g, host_uid)
	if host == nil do return false, false

	if prefer_pocket {
		bsz := bmax - bmin
		pocket := vs_compound_find_free_pocket(g, anchor, bsz, host_uid, 48.0, custom_sizes)
		delta  := pocket - bmin
		engine.vg_shift_inline_bubble_subtree(g, host_uid, delta)
		if host.kind == .Custom_Proc_Entry && host.inline_parent_uid == 0 {
			host.pos += delta
		}
		host.inline_tether_origin_uid = host_uid
		return true, false
	}

	host.inline_tether_origin_uid = 0
	if shifts != nil {
		if shifts^ == nil {
			shifts^ = make(VS_Bubble_Shift_Map, 8)
		}
		rec := make([dynamic]VS_Bubble_Shift_Entry, 0, 8)
		_ = vs_compound_delta_shift_siblings(g, host_uid, bmin, bmax, 36.0, custom_sizes, &rec)
		if len(rec) > 0 {
			shifts^[host_uid] = rec
		} else {
			delete(rec)
		}
	} else {
		_ = vs_compound_delta_shift_siblings(g, host_uid, bmin, bmax, 36.0, custom_sizes, nil)
	}
	return true, false
}

// High-level Option C Compound Collapse:
//   - Collapses any nested expanded sub-bubbles inside `host_uid` first (restoring their inner shifts)
//   - Destroys transient lifted visual children (`engine.vg_collapse_inline_bubble_nodes`)
//   - Restores every delta-shifted sibling back to its exact original pre-expansion coordinate!
vs_compound_collapse_node :: proc(
	g:        ^engine.Visual_Graph,
	host_uid: int,
	shifts:   ^VS_Bubble_Shift_Map,
) -> bool {
	if g == nil || host_uid <= 0 do return false
	host := engine.vg_find_node(g, host_uid)
	if host == nil || !host.inline_expanded do return false

	// First restore shifts for any nested expanded sub-bubbles inside `host_uid` (deepest-first cleanup)
	if shifts != nil {
		desc := make(map[int]bool, 16, context.temp_allocator)
		_vs_collect_descendant_uids(g, host_uid, &desc)
		for du in desc {
			if du != host_uid {
				_ = vs_compound_restore_delta_shifts(g, du, shifts)
			}
		}
	}

	_ = engine.vg_collapse_inline_bubble_nodes(g, host_uid)
	if shifts != nil {
		_ = vs_compound_restore_delta_shifts(g, host_uid, shifts)
	}
	return true
}
