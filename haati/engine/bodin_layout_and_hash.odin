package engine

// Deterministic Sugiyama DAG auto-layout, structural graph hashing & rename-preserving layout transfer.

import "core:math"
import "core:odin/ast"
import "core:slice"
import "core:strings"

// =============================================================================
// Deterministic Sugiyama Layered DAG Auto-Layout (`vg_auto_layout_graph`)
// =============================================================================

// Computes deterministic canvas-space input-box width and outer card width for `.Math_Expr`
// / Condition nodes so rendering, inline comment-bubble layout, and Sugiyama auto-layout all
// agree on exact width with zero black-bar overflow or neighbor collisions.
vg_math_expr_layout_metrics :: proc(expr: string) -> (box_w, card_w: f32) {
	trimmed := strings.trim_space(expr)
	est_txt_w := f32(max(len(trimmed), 4)) * 7.8 + 24.0
	box_w = clamp(est_txt_w, 76.0, 340.0)
	// 40px "Expr" label column + box_w + 28px horizontal card padding; floor at 218px for operator chips.
	card_w = max(218.0, 40.0 + box_w + 28.0)
	return box_w, card_w
}

@(private = "package")
_vg_estimate_node_size :: proc(n: ^VG_Node) -> [2]f32 {
	if n == nil do return {248, 88}
	if n.kind == .Reroute_Knot do return {42, 34}
	if n.kind == .Auto_Cast || n.kind == .Break_Loop || n.kind == .Continue_Loop {
		return {164, 72}
	}
	// Match rendered header width (`title` + icon + category badge like `◆ EVENT` / `ODIN`)
	w := max(f32(256.0), f32(len(n.title)) * 8.8 + 148.0)
	// Account for rendered left/right pin label widths (`name : type`) so cards never underestimate!
	max_in_ch  := 0
	max_out_ch := 0
	for ip in n.inputs {
		ch := len(ip.name) + (len(ip.custom_type_name) > 0 ? len(ip.custom_type_name) + 3 : 0)
		if ch > max_in_ch do max_in_ch = ch
	}
	for op in n.outputs {
		ch := len(op.name) + (len(op.custom_type_name) > 0 ? len(op.custom_type_name) + 3 : 0)
		if ch > max_out_ch do max_out_ch = ch
	}
	pin_est_w := f32(max_in_ch + max_out_ch) * 7.8 + 92.0
	if pin_est_w > w do w = pin_est_w

	#partial switch n.kind {
	case .Math_Expr:
		_, expr_card_w := vg_math_expr_layout_metrics(n.math_expr)
		w = max(w, expr_card_w)
	case .Odin_Function_Node:
		w = max(w, 344.0)
	case .Custom_Proc_Entry, .Event_Init, .Event_Tick, .Event_Destroy,
	     .Event_On_Trigger, .Event_On_Hit, .Event_On_Overlap_Enter, .Event_On_Overlap_Exit,
	     .Event_On_Gameplay_Event, .Event_Rig_Eval:
		w = max(w, 312.0)
	case .Bind_Input_Action, .Bind_Input_Vector, .Bind_Debug_Key, .Delegate_Bind, .EQS_Run_Query:
		w = max(w, 304.0)
	}
	w = clamp(w, 180.0, 520.0)
	rows := max(len(n.inputs), len(n.outputs))
	h := f32(48.0) + f32(max(rows, 1)) * 26.0
	if n.kind == .Math_Expr {
		h += 42.0
	} else if n.kind == .Odin_Function_Node {
		body_lines := 1
		for i in 0 ..< len(n.odin_body) {
			if n.odin_body[i] == '\n' do body_lines += 1
		}
		h += 96.0 + f32(min(body_lines, 6)) * 18.0
	} else if n.kind == .For_Loop || n.kind == .Bind_Input_Action {
		h += 68.0
	} else if n.kind == .Custom_Proc_Entry {
		h += 34.0
	}
	return {w, max(h, 88.0)}
}

VG_BUBBLE_PAD_LEFT   :: f32(52.0)
VG_BUBBLE_PAD_RIGHT  :: f32(52.0)
VG_BUBBLE_PAD_TOP    :: f32(60.0)
VG_BUBBLE_PAD_BOTTOM :: f32(36.0)
VG_BUBBLE_MIN_W      :: f32(420.0)
VG_BUBBLE_MIN_H      :: f32(210.0)

// Recursively shifts every direct child and nested sub-bubble descendant owned by `host_uid`.
vg_shift_inline_bubble_subtree :: proc(g: ^Visual_Graph, host_uid: int, delta: [2]f32) {
	if g == nil || host_uid <= 0 || (abs(delta.x) < 0.0001 && abs(delta.y) < 0.0001) do return
	host := vg_find_node(g, host_uid)
	if host == nil do return
	own_proc := ""
	if host.kind == .Custom_Proc_Entry && host.inline_parent_uid == 0 {
		own_proc = host.hot_proc_target != "" ? host.hot_proc_target : host.title
	}
	visited := make(map[int]bool, 16, context.temp_allocator)
	queue   := make([dynamic]int, 0, 16, context.temp_allocator)
	visited[host_uid] = true
	append(&queue, host_uid)

	for qi := 0; qi < len(queue); qi += 1 {
		cur_u := queue[qi]
		for &n in g.nodes {
			if visited[n.uid] do continue
			is_child := n.inline_parent_uid == cur_u
			if !is_child && cur_u == host_uid && own_proc != "" && n.inline_parent_uid == 0 && n.owner_proc == own_proc {
				is_child = true
			}
			if is_child {
				n.pos += delta
				visited[n.uid] = true
				append(&queue, n.uid)
			}
		}
	}
}

// Collects the indices of direct visual children rendered inside `host_uid`'s Comment-Bubble Frame.
@(private = "file")
_vg_collect_bubble_direct_children :: proc(g: ^Visual_Graph, host_uid: int, out: ^[dynamic]int) {
	if g == nil || host_uid <= 0 || out == nil do return
	host := vg_find_node(g, host_uid)
	if host == nil do return
	if host.kind == .Custom_Proc_Entry && host.inline_parent_uid == 0 {
		pnm := host.hot_proc_target != "" ? host.hot_proc_target : host.title
		for &n, ni in g.nodes {
			if n.inline_parent_uid == host_uid || (n.inline_parent_uid == 0 && (n.uid == host_uid || (pnm != "" && n.owner_proc == pnm))) {
				append(out, ni)
			}
		}
		return
	}
	for &n, ni in g.nodes {
		if n.inline_parent_uid == host_uid {
			append(out, ni)
		}
	}
}

// Computes the exact padded outer Comment-Bubble AABB (`bb_min..bb_max`) for an inline-expanded
// host node, recursively accounting for any nested expanded sub-bubbles inside it.
vg_compute_inline_bubble_bounds :: proc(
	g:            ^Visual_Graph,
	host_uid:     int,
	custom_sizes: map[int][2]f32 = nil,
	depth:        int = 0,
) -> (bb_min, bb_max: [2]f32, ok: bool) {
	if g == nil || host_uid <= 0 || depth > 16 do return {}, {}, false
	children := make([dynamic]int, 0, 12, context.temp_allocator)
	_vg_collect_bubble_direct_children(g, host_uid, &children)
	if len(children) == 0 do return {}, {}, false

	c_min := [2]f32{ 1e9,  1e9}
	c_max := [2]f32{-1e9, -1e9}
	for ci in children {
		nd := &g.nodes[ci]
		if nd.uid != host_uid && nd.inline_expanded {
			if smin, smax, sok := vg_compute_inline_bubble_bounds(g, nd.uid, custom_sizes, depth + 1); sok {
				c_min.x = min(c_min.x, smin.x)
				c_min.y = min(c_min.y, smin.y)
				c_max.x = max(c_max.x, smax.x)
				c_max.y = max(c_max.y, smax.y)
				continue
			}
		}
		sz := _vg_estimate_node_size(nd)
		if custom_sizes != nil {
			if csz, has_c := custom_sizes[nd.uid]; has_c && csz.x > 1.0 && csz.y > 1.0 {
				sz = csz
			}
		}
		c_min.x = min(c_min.x, nd.pos.x)
		c_min.y = min(c_min.y, nd.pos.y)
		c_max.x = max(c_max.x, nd.pos.x + sz.x)
		c_max.y = max(c_max.y, nd.pos.y + sz.y)
	}
	bb_min = {c_min.x - VG_BUBBLE_PAD_LEFT, c_min.y - VG_BUBBLE_PAD_TOP}
	bb_max = {
		max(c_max.x + VG_BUBBLE_PAD_RIGHT, bb_min.x + VG_BUBBLE_MIN_W),
		max(c_max.y + VG_BUBBLE_PAD_BOTTOM, bb_min.y + VG_BUBBLE_MIN_H),
	}
	return bb_min, bb_max, true
}

// Shared deterministic Sugiyama layered DAG layout over an explicit subset of node indices.
@(private = "file")
_vg_sugiyama_layout_subset :: proc(
	g:        ^Visual_Graph,
	idx_list: []int,
	sizes:    [][2]f32,
	origin:   [2]f32,
	col_gap:  f32 = 84.0,
	row_gap:  f32 = 42.0,
) {
	cnt := len(idx_list)
	if cnt == 0 do return

	uid_to_local := make(map[int]int, cnt * 2, context.temp_allocator)
	for ni, li in idx_list {
		uid_to_local[g.nodes[ni].uid] = li
	}

	ranks     := make([]int, cnt, context.temp_allocator)
	lane_bias := make([]f32, cnt, context.temp_allocator)
	has_rank  := make([]bool, cnt, context.temp_allocator)

	// 1. Seed event/entry roots at rank 0
	for li in 0 ..< cnt {
		nd := &g.nodes[idx_list[li]]
		#partial switch nd.kind {
		case .Event_Init, .Event_Tick, .Event_Destroy, .Event_On_Trigger,
		     .Event_On_Hit, .Event_On_Overlap_Enter, .Event_On_Overlap_Exit,
		     .Event_On_Gameplay_Event, .Event_Rig_Eval, .Custom_Proc_Entry:
			ranks[li]     = 0
			has_rank[li]  = true
			lane_bias[li] = f32(li) * 10.0
		}
	}

	// 2. Longest-path relaxation along Exec wires (bounded to avoid cycles)
	for _ in 0 ..< min(cnt + 2, 32) {
		changed := false
		for w in g.wires {
			sl, ok_s := uid_to_local[w.from_uid]
			dl, ok_d := uid_to_local[w.to_uid]
			if !ok_s || !ok_d || sl == dl do continue
			sn := &g.nodes[idx_list[sl]]
			if w.from_pin < 0 || w.from_pin >= len(sn.outputs) do continue
			if sn.outputs[w.from_pin].pin_type != .Exec do continue
			if !has_rank[sl] {
				has_rank[sl] = true
				ranks[sl]    = 0
			}
			cand := ranks[sl] + 1
			if !has_rank[dl] || cand > ranks[dl] {
				ranks[dl]    = cand
				has_rank[dl] = true
				changed      = true
			}
			bias_delta := f32(0.0)
			if sn.kind == .Branch_If {
				bias_delta = w.from_pin == 0 ? -1.5 : 1.5
			} else if sn.kind == .For_Loop {
				bias_delta = w.from_pin == 0 ? 1.8 : -0.4
			} else if sn.kind == .Sequence {
				bias_delta = f32(w.from_pin) * 1.4
			}
			lane_bias[dl] = lane_bias[sl] + bias_delta
		}
		if !changed do break
	}

	// 3. Place pure/data feeder nodes to the left of their consumers
	for _ in 0 ..< min(cnt + 2, 16) {
		changed := false
		for w in g.wires {
			sl, ok_s := uid_to_local[w.from_uid]
			dl, ok_d := uid_to_local[w.to_uid]
			if !ok_s || !ok_d || sl == dl do continue
			sn := &g.nodes[idx_list[sl]]
			if w.from_pin < 0 || w.from_pin >= len(sn.outputs) do continue
			if sn.outputs[w.from_pin].pin_type == .Exec do continue
			if has_rank[dl] && !has_rank[sl] {
				ranks[sl]     = ranks[dl] - 1
				has_rank[sl]  = true
				lane_bias[sl] = lane_bias[dl] + 0.65 + f32(w.to_pin) * 0.25
				changed       = true
			} else if has_rank[dl] && has_rank[sl] && ranks[sl] >= ranks[dl] {
				has_exec_in := false
				for ip in sn.inputs do if ip.pin_type == .Exec { has_exec_in = true; break }
				if !has_exec_in {
					ranks[sl] = ranks[dl] - 1
					changed   = true
				}
			}
		}
		if !changed do break
	}

	// Normalize minimum rank to 0; unranked standalone nodes go cleanly into an extra lower band
	min_rank := 0
	for li in 0 ..< cnt {
		if has_rank[li] && ranks[li] < min_rank do min_rank = ranks[li]
	}
	max_rank := 0
	standalone := make([dynamic]int, 0, 8, context.temp_allocator)
	for li in 0 ..< cnt {
		if has_rank[li] {
			ranks[li] -= min_rank
			if ranks[li] > max_rank do max_rank = ranks[li]
		} else {
			append(&standalone, li)
		}
	}

	// 4. Bucket ranked nodes by column & compute column widths
	col_widths := make([]f32, max_rank + 1, context.temp_allocator)
	for li in 0 ..< cnt {
		if !has_rank[li] do continue
		r := ranks[li]
		if sizes[li].x > col_widths[r] do col_widths[r] = sizes[li].x
	}
	col_x := make([]f32, max_rank + 1, context.temp_allocator)
	cur_x := origin.x
	for r in 0 ..< len(col_widths) {
		col_x[r] = cur_x
		if col_widths[r] > 0 {
			cur_x += col_widths[r] + col_gap
		}
	}

	// 5. Sort nodes in each column by barycenter `lane_bias` and stack without overlaps
	_Col_Item :: struct { li: int, bias: f32, uid: int }
	max_y_bottom := origin.y
	for r in 0 ..< len(col_widths) {
		col_items := make([dynamic]_Col_Item, 0, 8, context.temp_allocator)
		for li in 0 ..< cnt {
			if has_rank[li] && ranks[li] == r {
				append(&col_items, _Col_Item{li = li, bias = lane_bias[li], uid = g.nodes[idx_list[li]].uid})
			}
		}
		if len(col_items) == 0 do continue
		slice.sort_by(col_items[:], proc(a, b: _Col_Item) -> bool {
			if abs(a.bias - b.bias) > 0.001 do return a.bias < b.bias
			return a.uid < b.uid
		})
		cur_y := origin.y
		for it in col_items {
			nd := &g.nodes[idx_list[it.li]]
			nd.pos = {math.round(col_x[r]), math.round(cur_y)}
			cur_y += sizes[it.li].y + row_gap
			if cur_y > max_y_bottom do max_y_bottom = cur_y
		}
	}

	// 6. Place standalone nodes (e.g. `@(pure)` / `@(node)` procs & expanded bubbles) neatly underneath
	if len(standalone) > 0 {
		sx := origin.x
		sy := math.round(max_y_bottom + (max_y_bottom > origin.y ? 48.0 : 0.0))
		row_h := f32(0.0)
		row_w := f32(0.0)
		for li, si in standalone {
			// Wrap row when exceeding 2200px or 4 compact items so wide expanded bubbles never collide!
			if si > 0 && (row_w + sizes[li].x > 2200.0 || si % 4 == 0) {
				sx    = origin.x
				sy   += row_h + row_gap + 16.0
				row_h = 0.0
				row_w = 0.0
			}
			nd := &g.nodes[idx_list[li]]
			nd.pos = {math.round(sx), math.round(sy)}
			sx    += sizes[li].x + col_gap
			row_w += sizes[li].x + col_gap
			if sizes[li].y > row_h do row_h = sizes[li].y
		}
	}
}

// Recursively runs local Sugiyama layout inside an inline-expanded Comment-Bubble Compound Frame
// (bottom-up for any nested expanded sub-bubbles), positions the outer bubble's top-left at
// `anchor_pos`, and returns the final padded outer bubble bounds `(bb_min, bb_max)`.
vg_layout_inline_bubble :: proc(
	g:            ^Visual_Graph,
	host_uid:     int,
	anchor_pos:   [2]f32,
	custom_sizes: map[int][2]f32 = nil,
	depth:        int = 0,
) -> (bb_min, bb_max: [2]f32, ok: bool) {
	if g == nil || host_uid <= 0 || depth > 16 do return {}, {}, false
	children := make([dynamic]int, 0, 12, context.temp_allocator)
	_vg_collect_bubble_direct_children(g, host_uid, &children)
	if len(children) == 0 do return {}, {}, false

	sizes := make([][2]f32, len(children), context.temp_allocator)
	sub_origins := make([][2]f32, len(children), context.temp_allocator)
	sub_has     := make([]bool, len(children), context.temp_allocator)

	// Bottom-up: pre-layout any nested expanded sub-bubble children at `{0, 0}` to know their full bubble size!
	for ci, li in children {
		nd := &g.nodes[ci]
		if nd.uid != host_uid && nd.inline_expanded {
			if smin, smax, sok := vg_layout_inline_bubble(g, nd.uid, {0, 0}, custom_sizes, depth + 1); sok {
				sizes[li]       = smax - smin
				sub_origins[li] = smin
				sub_has[li]     = true
				continue
			}
		}
		sz := _vg_estimate_node_size(nd)
		if custom_sizes != nil {
			if csz, has_c := custom_sizes[nd.uid]; has_c && csz.x > 1.0 && csz.y > 1.0 {
				sz = csz
			}
		}
		sizes[li] = sz
	}

	content_origin := anchor_pos + {VG_BUBBLE_PAD_LEFT, VG_BUBBLE_PAD_TOP}
	_vg_sugiyama_layout_subset(g, children[:], sizes, content_origin, 96.0, 44.0)

	// Translate any nested sub-bubbles' descendants from `{0, 0}` into their assigned slot `nd.pos`
	for ci, li in children {
		if !sub_has[li] do continue
		nd := &g.nodes[ci]
		delta := nd.pos - sub_origins[li]
		vg_shift_inline_bubble_subtree(g, nd.uid, delta)
	}

	return vg_compute_inline_bubble_bounds(g, host_uid, custom_sizes, depth)
}

// Arranges every subgraph in `g` cleanly left-to-right by topological Exec rank,
// aligns pure/data feeder nodes next to their consumers, separates branches/loops
// into clean Y lanes, and guarantees ZERO AABB overlaps between sibling cards & expanded bubbles.
vg_auto_layout_graph :: proc(g: ^Visual_Graph) {
	if g == nil || len(g.nodes) == 0 do return

	COL_GAP_X :: f32(84.0)
	ROW_GAP_Y :: f32(42.0)

	// 1. Pre-layout any inline-expanded root bubbles at `{0, 0}` so EventGraph reserves their full bubble box!
	bubble_sizes   := make(map[int][2]f32, 8, context.temp_allocator)
	bubble_origins := make(map[int][2]f32, 8, context.temp_allocator)
	for &n in g.nodes {
		if n.inline_parent_uid != 0 || !n.inline_expanded do continue
		if n.owner_proc != "" && n.kind != .Custom_Proc_Entry do continue
		if bmin, bmax, bok := vg_layout_inline_bubble(g, n.uid, {0, 0}); bok {
			bubble_sizes[n.uid]   = bmax - bmin
			bubble_origins[n.uid] = bmin
		}
	}

	// 2. Group non-transient nodes by `owner_proc` subgraph so each subgraph lays out cleanly independently.
	subgraphs := make([dynamic]string, 0, 4, context.temp_allocator)
	seen_sg   := make(map[string]bool, 8, context.temp_allocator)
	for n in g.nodes {
		if n.inline_parent_uid != 0 do continue
		if !(n.owner_proc in seen_sg) {
			seen_sg[n.owner_proc] = true
			append(&subgraphs, n.owner_proc)
		}
	}

	for sg in subgraphs {
		// Skip subgraphs already laid out as inline-expanded Custom_Proc_Entry bubbles
		if sg != "" {
			if en := vg_find_custom_proc_node(g, sg); en != nil && en.inline_expanded {
				continue
			}
		}
		idx_list := make([dynamic]int, 0, len(g.nodes), context.temp_allocator)
		for n, ni in g.nodes {
			if n.inline_parent_uid != 0 || n.owner_proc != sg do continue
			append(&idx_list, ni)
		}
		cnt := len(idx_list)
		if cnt == 0 do continue

		sizes := make([][2]f32, cnt, context.temp_allocator)
		for li in 0 ..< cnt {
			nd := &g.nodes[idx_list[li]]
			if bsz, is_bub := bubble_sizes[nd.uid]; is_bub {
				sizes[li] = bsz
			} else {
				sizes[li] = _vg_estimate_node_size(nd)
			}
		}
		_vg_sugiyama_layout_subset(g, idx_list[:], sizes, {60.0, 60.0}, COL_GAP_X, ROW_GAP_Y)

		// Translate every inline-expanded bubble's subtree into its assigned non-overlapping slot `nd.pos`
		for li in 0 ..< cnt {
			nd := &g.nodes[idx_list[li]]
			if borg, has_o := bubble_origins[nd.uid]; has_o {
				delta := nd.pos - borg
				if nd.kind == .Custom_Proc_Entry && nd.inline_parent_uid == 0 {
					nd.pos += {VG_BUBBLE_PAD_LEFT, VG_BUBBLE_PAD_TOP}
				}
				vg_shift_inline_bubble_subtree(g, nd.uid, delta)
			}
		}
	}
}

// =============================================================================
// Deterministic Structural Hashers & AST Doc-Comment Extractors
// =============================================================================

@(private = "package")
_vg_hash_str :: #force_inline proc(h: u64, s: string) -> u64 {
	res := (h ~ u64(len(s))) * 1099511628211
	for b in transmute([]u8)s {
		res = (res ~ u64(b)) * 1099511628211
	}
	return res
}

@(private = "package")
_vg_hash_u64 :: #force_inline proc(h, v: u64) -> u64 {
	return (h ~ v) * 1099511628211
}

@(private = "file")
_vg_hash_f32 :: #force_inline proc(h: u64, f: f32) -> u64 {
	return _vg_hash_u64(h, u64(transmute(u32)f))
}

@(private = "file")
_vg_hash_pin :: proc(h_in: u64, p: VG_Pin_Def) -> u64 {
	h := _vg_hash_str(h_in, p.name)
	h = _vg_hash_u64(h, u64(p.pin_type))
	h = _vg_hash_u64(h, u64(p.pass_mode))
	h = _vg_hash_u64(h, p.is_addressable ? 1 : 0)
	h = _vg_hash_u64(h, p.is_array ? 1 : 0)
	h = _vg_hash_u64(h, u64(p.container_kind))
	h = _vg_hash_str(h, p.custom_type_name)
	h = _vg_hash_f32(h, p.default_f32)
	h = _vg_hash_u64(h, u64(p.default_int))
	h = _vg_hash_u64(h, u64(p.default_i64))
	h = _vg_hash_u64(h, p.default_u64)
	h = _vg_hash_u64(h, transmute(u64)p.default_f64)
	h = _vg_hash_u64(h, p.default_bool ? 1 : 0)
	h = _vg_hash_f32(h, p.default_vec2.x); h = _vg_hash_f32(h, p.default_vec2.y)
	h = _vg_hash_f32(h, p.default_vec3.x); h = _vg_hash_f32(h, p.default_vec3.y); h = _vg_hash_f32(h, p.default_vec3.z)
	h = _vg_hash_f32(h, p.default_vec4.x); h = _vg_hash_f32(h, p.default_vec4.y); h = _vg_hash_f32(h, p.default_vec4.z); h = _vg_hash_f32(h, p.default_vec4.w)
	h = _vg_hash_str(h, p.default_str)
	h = _vg_hash_str(h, p.bound_expr)
	h = _vg_hash_u64(h, p.split_expanded ? 1 : 0)
	h = _vg_hash_str(h, p.split_parent_name)
	h = _vg_hash_str(h, p.split_field_name)
	return h
}

vg_hash_enum_decl :: proc(ed: VG_Enum_Decl) -> u64 {
	h := u64(14695981039346656037)
	h = _vg_hash_str(h, ed.name)
	h = _vg_hash_str(h, ed.backing_type)
	h = _vg_hash_u64(h, ed.has_bitset ? 1 : 0)
	h = _vg_hash_str(h, ed.bitset_name)
	h = _vg_hash_str(h, ed.bitset_backing_type)
	h = _vg_hash_u64(h, u64(len(ed.variants)))
	for v in ed.variants {
		h = _vg_hash_str(h, v)
	}
	h = _vg_hash_u64(h, u64(len(ed.variant_values)))
	for vv in ed.variant_values {
		h = _vg_hash_str(h, vv)
	}
	return h
}

vg_hash_struct_decl :: proc(sd: VG_Struct_Decl) -> u64 {
	h := u64(14695981039346656037)
	h = _vg_hash_str(h, sd.name)
	h = _vg_hash_str(h, sd.using_parent_name)
	h = _vg_hash_str(h, sd.using_field_name)
	h = _vg_hash_u64(h, u64(len(sd.fields)))
	for f in sd.fields {
		h = _vg_hash_str(h, f.name)
		h = _vg_hash_u64(h, u64(f.pin_type))
		h = _vg_hash_u64(h, u64(f.container_kind))
		h = _vg_hash_u64(h, u64(f.fixed_len))
		h = _vg_hash_str(h, f.custom_type)
		h = _vg_hash_u64(h, f.is_hidden ? 1 : 0)
		h = _vg_hash_u64(h, f.is_odin_string ? 1 : 0)
		h = _vg_hash_u64(h, f.is_using ? 1 : 0)
		h = _vg_hash_f32(h, f.default_f32)
		h = _vg_hash_u64(h, u64(f.default_int))
		h = _vg_hash_u64(h, f.default_u64)
		h = _vg_hash_u64(h, transmute(u64)f.default_f64)
		h = _vg_hash_u64(h, f.default_bool ? 1 : 0)
		h = _vg_hash_f32(h, f.default_vec2.x); h = _vg_hash_f32(h, f.default_vec2.y)
		h = _vg_hash_f32(h, f.default_vec3.x); h = _vg_hash_f32(h, f.default_vec3.y); h = _vg_hash_f32(h, f.default_vec3.z)
		h = _vg_hash_f32(h, f.default_vec4.x); h = _vg_hash_f32(h, f.default_vec4.y); h = _vg_hash_f32(h, f.default_vec4.z); h = _vg_hash_f32(h, f.default_vec4.w)
	}
	return h
}

vg_hash_bit_field_decl :: proc(bf: VG_Bit_Field_Decl) -> u64 {
	h := u64(14695981039346656037)
	h = _vg_hash_str(h, bf.name)
	h = _vg_hash_str(h, bf.backing_type)
	h = _vg_hash_u64(h, u64(len(bf.fields)))
	for f in bf.fields {
		h = _vg_hash_str(h, f.name)
		h = _vg_hash_str(h, f.type_name)
		h = _vg_hash_u64(h, u64(f.bit_width))
	}
	return h
}

vg_hash_variables :: proc(vars: []VG_Var_Decl) -> u64 {
	h := u64(14695981039346656037)
	h = _vg_hash_u64(h, u64(len(vars)))
	for v in vars {
		h = _vg_hash_str(h, v.name)
		h = _vg_hash_u64(h, u64(v.pin_type))
		h = _vg_hash_u64(h, v.is_array ? 1 : 0)
		h = _vg_hash_u64(h, v.is_using ? 1 : 0)
		h = _vg_hash_u64(h, u64(v.container_kind))
		h = _vg_hash_u64(h, u64(v.array_count))
		h = _vg_hash_u64(h, v.array_is_bounded ? 1 : 0)
		h = _vg_hash_str(h, v.custom_type_name)
		h = _vg_hash_f32(h, v.default_f32)
		h = _vg_hash_u64(h, u64(v.default_int))
		h = _vg_hash_u64(h, u64(v.default_i64))
		h = _vg_hash_u64(h, v.default_u64)
		h = _vg_hash_u64(h, transmute(u64)v.default_f64)
		h = _vg_hash_u64(h, v.default_bool ? 1 : 0)
		h = _vg_hash_f32(h, v.default_vec2.x)
		h = _vg_hash_f32(h, v.default_vec2.y)
		h = _vg_hash_f32(h, v.default_vec3.x)
		h = _vg_hash_f32(h, v.default_vec3.y)
		h = _vg_hash_f32(h, v.default_vec3.z)
		h = _vg_hash_f32(h, v.default_vec4.x)
		h = _vg_hash_f32(h, v.default_vec4.y)
		h = _vg_hash_f32(h, v.default_vec4.z)
		h = _vg_hash_f32(h, v.default_vec4.w)
		h = _vg_hash_str(h, v.default_str)
		h = _vg_hash_u64(h, v.instance_editable ? 1 : 0)
		h = _vg_hash_str(h, v.category)
		h = _vg_hash_str(h, v.tooltip_text)
		h = _vg_hash_f32(h, v.slider_min)
		h = _vg_hash_f32(h, v.slider_max)
		h = _vg_hash_u64(h, u64(len(v.default_f32_list)))
		for fv in v.default_f32_list {
			h = _vg_hash_f32(h, fv)
		}
	}
	return h
}

@(private = "file")
_vg_hash_node_content :: proc(h_in: u64, n: ^VG_Node) -> u64 {
	if n == nil do return h_in
	h := _vg_hash_u64(h_in, u64(n.kind))
	h = _vg_hash_str(h, n.title)
	h = _vg_hash_u64(h, n.enabled ? 1 : 0)
	h = _vg_hash_str(h, n.owner_proc)
	h = _vg_hash_u64(h, n.proc_use_odin_body ? 1 : 0)
	h = _vg_hash_str(h, n.var_name)
	h = _vg_hash_u64(h, n.var_as_ref ? 1 : 0)
	h = _vg_hash_u64(h, u64(n.math_op))
	h = _vg_hash_u64(h, n.per_object_ts ? 1 : 0)
	h = _vg_hash_str(h, n.hot_proc_target)
	h = _vg_hash_str(h, n.call_import_path)
	h = _vg_hash_str(h, n.call_import_alias)
	h = _vg_hash_str(h, n.odin_body)
	h = _vg_hash_u64(h, n.is_pure ? 1 : 0)
	h = _vg_hash_str(h, n.math_expr)
	h = _vg_hash_u64(h, u64(n.for_mode))
	h = _vg_hash_u64(h, n.loop_reverse ? 1 : 0)
	h = _vg_hash_u64(h, u64(n.sub_op))
	h = _vg_hash_str(h, n.target_var_or_type)
	h = _vg_hash_str(h, n.action_name)
	h = _vg_hash_u64(h, u64(n.trigger_edge))
	h = _vg_hash_u64(h, u64(n.input_priority))
	h = _vg_hash_u64(h, n.consume_input ? 1 : 0)
	h = _vg_hash_u64(h, n.is_look_vector ? 1 : 0)
	h = _vg_hash_u64(h, u64(n.debug_key_code))
	h = _vg_hash_str(h, n.delegate_name)
	h = _vg_hash_u64(h, u64(len(n.inputs)))
	for p in n.inputs do h = _vg_hash_pin(h, p)
	h = _vg_hash_u64(h, u64(len(n.outputs)))
	for p in n.outputs do h = _vg_hash_pin(h, p)
	return h
}

vg_hash_odin_fn_node :: proc(n: ^VG_Node) -> u64 {
	return _vg_hash_node_content(u64(14695981039346656037), n)
}

vg_hash_event_chain :: proc(g: ^Visual_Graph, root_uid: int) -> u64 {
	if g == nil || root_uid <= 0 do return 0
	uid_to_local := make(map[int]int, 16, context.temp_allocator)
	visit_uids := make([dynamic]int, 0, 16, context.temp_allocator)
	uid_to_local[root_uid] = 0
	append(&visit_uids, root_uid)

	_is_root_kind :: #force_inline proc(k: VG_Node_Kind) -> bool {
		return k == .Event_Init || k == .Event_Tick || k == .Event_Destroy || k == .Event_On_Trigger ||
		       k == .Event_On_Hit || k == .Event_On_Overlap_Enter || k == .Event_On_Overlap_Exit ||
		       k == .Event_On_Gameplay_Event || k == .Event_Rig_Eval || k == .Custom_Proc_Entry
	}

	for vi := 0; vi < len(visit_uids); vi += 1 {
		u := visit_uids[vi]
		for w in g.wires {
			if w.from_uid == u && !(w.to_uid in uid_to_local) {
				if tn := vg_find_node(g, w.to_uid); tn != nil && !_is_root_kind(tn.kind) {
					uid_to_local[w.to_uid] = len(visit_uids)
					append(&visit_uids, w.to_uid)
				}
			}
			if w.to_uid == u && !(w.from_uid in uid_to_local) {
				if fn := vg_find_node(g, w.from_uid); fn != nil && !_is_root_kind(fn.kind) {
					is_exec_in := w.from_pin >= 0 && w.from_pin < len(fn.outputs) && fn.outputs[w.from_pin].pin_type == .Exec
					if !is_exec_in {
						uid_to_local[w.from_uid] = len(visit_uids)
						append(&visit_uids, w.from_uid)
					}
				}
			}
		}
	}

	h := u64(14695981039346656037)
	h = _vg_hash_u64(h, u64(len(visit_uids)))
	for u in visit_uids {
		h = _vg_hash_node_content(h, vg_find_node(g, u))
	}
	for w in g.wires {
		lf, ok_f := uid_to_local[w.from_uid]
		lt, ok_t := uid_to_local[w.to_uid]
		if ok_f && ok_t {
			h = _vg_hash_u64(h, u64(lf))
			h = _vg_hash_u64(h, u64(w.from_pin))
			h = _vg_hash_u64(h, u64(lt))
			h = _vg_hash_u64(h, u64(w.to_pin))
		}
	}
	return h
}

@(private = "file")
_vg_clean_comment_group :: proc(cg: ^ast.Comment_Group, allocator := context.temp_allocator) -> string {
	if cg == nil || len(cg.list) == 0 do return ""
	b := strings.builder_make(0, 128, context.temp_allocator)
	for tk in cg.list {
		raw := strings.trim_space(strings.trim_suffix(tk.text, "\r"))
		if raw == "" do continue
		if strings.has_prefix(raw, "/*") && strings.has_suffix(raw, "*/") && len(raw) >= 4 {
			inner := raw[2:len(raw) - 2]
			lines := strings.split_lines(inner, context.temp_allocator)
			// Skip decorative border lines and trim leading `*`
			first_non_empty := -1
			last_non_empty := -1
			cleaned_lines := make([dynamic]string, 0, len(lines), context.temp_allocator)
			for ln in lines {
				t := strings.trim_space(strings.trim_suffix(ln, "\r"))
				if strings.has_prefix(t, "*") {
					t = strings.trim_space(strings.trim_prefix(t, "*"))
				}
				append(&cleaned_lines, t)
			}
			for cl, li in cleaned_lines {
				if cl != "" {
					if first_non_empty < 0 do first_non_empty = li
					last_non_empty = li
				}
			}
			if first_non_empty >= 0 {
				for li in first_non_empty ..= last_non_empty {
					if strings.builder_len(b) > 0 do strings.write_byte(&b, '\n')
					strings.write_string(&b, cleaned_lines[li])
				}
			}
		} else if strings.has_prefix(raw, "//") {
			ln_s := strings.trim_space(strings.trim_prefix(raw, "//"))
			if strings.builder_len(b) > 0 do strings.write_byte(&b, '\n')
			strings.write_string(&b, ln_s)
		}
	}
	res := strings.trim_space(strings.to_string(b))
	return res != "" ? strings.clone(res, allocator) : ""
}

@(private = "package")
_vg_extract_decl_doc_comment :: proc(f: ^ast.File, vd: ^ast.Value_Decl, allocator := context.temp_allocator) -> string {
	if vd == nil do return ""
	if vd.docs != nil && len(vd.docs.list) > 0 {
		if s := _vg_clean_comment_group(vd.docs, allocator); s != "" do return s
	}
	if f == nil || len(f.comments) == 0 do return ""
	decl_top_line := vd.pos.line
	for a in vd.attributes {
		if a != nil && a.pos.line > 0 && a.pos.line < decl_top_line {
			decl_top_line = a.pos.line
		}
	}
	for ci := len(f.comments) - 1; ci >= 0; ci -= 1 {
		cg := f.comments[ci]
		if cg == nil || len(cg.list) == 0 do continue
		last_tok := cg.list[len(cg.list) - 1]
		cg_end_line := last_tok.pos.line
		if strings.has_prefix(last_tok.text, "/*") {
			cg_end_line += strings.count(last_tok.text, "\n")
		}
		if cg_end_line >= decl_top_line - 2 && cg_end_line < decl_top_line {
			return _vg_clean_comment_group(cg, allocator)
		}
		if cg_end_line < decl_top_line - 2 do break
	}
	return ""
}

@(private = "package")
_vg_has_non_bp_attr :: proc(attrs: []^ast.Attribute) -> bool {
	for a in attrs {
		if a == nil do continue
		for el in a.elems {
			if el == nil do continue
			name := ""
			if id, ok_id := el.derived_expr.(^ast.Ident); ok_id {
				name = id.name
			} else if fv, ok_fv := el.derived_expr.(^ast.Field_Value); ok_fv {
				if fid, ok_f := fv.field.derived_expr.(^ast.Ident); ok_f {
					name = fid.name
				}
			}
			if name != "node" && name != "bp_node" && name != "pure" && name != "event" {
				return true
			}
		}
	}
	return false
}
