package tests

import "core:mem"
import "core:strings"
import "core:testing"
import "../engine"
import hot "haati:engine/hot_api"
import vs "haati:editor/visual_script"

@(private = "file")
_ce_rects_overlap :: #force_inline proc(a_min, a_max, b_min, b_max: [2]f32) -> bool {
	return a_min.x < b_max.x && a_max.x > b_min.x && a_min.y < b_max.y && a_max.y > b_min.y
}

// 1. Verifies void procs auto-expand by default into in-place Comment Bubbles with real proc names
//    (zero `_htnode_` / `_mhnode_` fallback names), returning procs stay compact, local calls lift
//    into expandable `.Call_Proc` nodes, auto-layout has zero overlaps, and untouched `.odin`
//    transpiles 100% byte-for-byte identically!
@(test)
test_void_procs_auto_expand_with_real_names_and_zero_matryoshka :: proc(t: ^testing.T) {
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	prev_alloc := context.allocator
	context.allocator = mem.tracking_allocator(&track)
	defer {
		free_all(context.temp_allocator)
		context.allocator = prev_alloc
		testing.expectf(t, len(track.allocation_map) == 0, "leaked %d allocations", len(track.allocation_map))
		testing.expectf(t, len(track.bad_free_array) == 0, "detected %d bad frees", len(track.bad_free_array))
		mem.tracking_allocator_destroy(&track)
	}

	src := `package collider_demo

import "haati:engine"

Box :: struct {
	size: [3]f32,
	mass: f32,
}

cleanup_box :: proc(comp: ^Box) {
	engine.comp_zero(comp)
}

reset_box :: proc(comp: ^Box) {
	cleanup_box(comp)
	comp.size = {1, 1, 1}
	comp.mass = 2.0
}

compute_volume :: proc(w: f32, h: f32, d: f32) -> f32 {
	return w * h * d
}
`
	g: engine.Visual_Graph
	defer engine.vg_destroy_graph(&g)

	diags, ok_lift := engine.vg_lift_odin_source_to_graph(&g, src, "collider_demo", context.temp_allocator)
	testing.expectf(t, ok_lift && len(diags) == 0, "lift must succeed cleanly (ok=%v diags=%d)", ok_lift, len(diags))

	cleanup_fn, reset_fn, vol_fn: ^engine.VG_Node
	for &n in g.nodes {
		testing.expectf(t, !strings.has_prefix(n.hot_proc_target, "_htnode_") && !strings.has_prefix(n.hot_proc_target, "_mhnode_"),
			"node '%s' must never keep legacy _htnode_/_mhnode_ hot_proc_target, got %q", n.title, n.hot_proc_target)
		if n.inline_parent_uid == 0 && n.kind == .Odin_Function_Node {
			switch n.title {
			case "cleanup_box":    cleanup_fn = &n
			case "reset_box":      reset_fn   = &n
			case "compute_volume": vol_fn     = &n
			}
		}
	}
	testing.expect(t, cleanup_fn != nil && reset_fn != nil && vol_fn != nil, "all 3 top-level procs must lift")
	if cleanup_fn == nil || reset_fn == nil || vol_fn == nil do return

	testing.expect_value(t, cleanup_fn.hot_proc_target, "cleanup_box")
	testing.expect_value(t, reset_fn.hot_proc_target, "reset_box")
	testing.expect_value(t, vol_fn.hot_proc_target, "compute_volume")

	// Void procs auto-expanded by default; returning proc stays compact
	testing.expect(t, cleanup_fn.inline_expanded, "void proc cleanup_box must auto-expand by default")
	testing.expect(t, reset_fn.inline_expanded, "void proc reset_box must auto-expand by default")
	testing.expect(t, !vol_fn.inline_expanded, "returning proc compute_volume must stay compact until expanded")

	// Verify reset_box lifted a real local Call_Proc("cleanup_box") child node (zero Matryoshka!)
	saw_local_call := false
	saw_entry      := false
	for &n in g.nodes {
		if n.inline_parent_uid != reset_fn.uid do continue
		if n.kind == .Custom_Proc_Entry do saw_entry = true
		if n.kind == .Call_Proc && n.call_import_alias == "" && n.hot_proc_target == "cleanup_box" {
			saw_local_call = true
		}
	}
	testing.expect(t, saw_entry && saw_local_call, "reset_box inline bubble must contain docked Entry and lifted local Call_Proc('cleanup_box')")

	// Verify zero bounding-box overlap among top-level nodes/bubbles after vg_auto_layout_graph
	_Box :: struct { uid: int, bmin, bmax: [2]f32 }
	boxes := make([dynamic]_Box, 0, 8, context.temp_allocator)
	for &n in g.nodes {
		if n.inline_parent_uid != 0 do continue
		rmin, rmax := vs.vs_compound_node_effective_rect(&g, &n)
		append(&boxes, _Box{uid = n.uid, bmin = rmin, bmax = rmax})
	}
	for i in 0 ..< len(boxes) {
		for j in i + 1 ..< len(boxes) {
			testing.expectf(t, !_ce_rects_overlap(boxes[i].bmin, boxes[i].bmax, boxes[j].bmin, boxes[j].bmax),
				"top-level nodes/bubbles %d and %d must not overlap after auto-layout", boxes[i].uid, boxes[j].uid)
		}
	}

	// Verify untouched .odin transpiles 100% byte-for-byte identical despite auto-expanded bubbles
	rt_src := vs.transpile_graph_to_clean_v2_odin(&g, src, context.temp_allocator, "collider_demo")
	testing.expect(t, rt_src == src, "auto-expanded inline bubbles must leave untouched .odin 100% byte-for-byte identical")
}

// 2. Verifies recursive nested sub-bubble expansion, self-recursion cycle guard, directional
//    delta-shift overlap avoidance, and exact lossless sibling coordinate restoration on collapse!
@(test)
test_recursive_nested_bubble_expand_cycle_guard_and_delta_shift_restore :: proc(t: ^testing.T) {
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	prev_alloc := context.allocator
	context.allocator = mem.tracking_allocator(&track)
	defer {
		free_all(context.temp_allocator)
		context.allocator = prev_alloc
		testing.expectf(t, len(track.allocation_map) == 0, "leaked %d allocations", len(track.allocation_map))
		testing.expectf(t, len(track.bad_free_array) == 0, "detected %d bad frees", len(track.bad_free_array))
		mem.tracking_allocator_destroy(&track)
	}

	src := `package nest_demo

import "haati:engine"

Box :: struct {
	size: [3]f32,
}

cleanup_box :: proc(comp: ^Box) {
	engine.comp_zero(comp)
}

reset_box :: proc(comp: ^Box) {
	cleanup_box(comp)
	comp.size = {1, 1, 1}
}

self_rec :: proc(n: i32) {
	self_rec(n)
}

compute_volume :: proc(w: f32, h: f32) -> f32 {
	return w * h
}
`
	g: engine.Visual_Graph
	defer engine.vg_destroy_graph(&g)
	_, ok_lift := engine.vg_lift_odin_source_to_graph(&g, src, "nest_demo", context.temp_allocator)
	testing.expect(t, ok_lift, "nest_demo must lift cleanly")

	shifts: vs.VS_Bubble_Shift_Map
	defer vs.vs_bubble_shift_map_destroy(&shifts)

	// Place a sibling node directly overlapping where `compute_volume` will expand!
	vol_uid := 0
	reset_uid := 0
	rec_uid := 0
	for &n in g.nodes {
		if n.inline_parent_uid == 0 && n.kind == .Odin_Function_Node {
			if n.title == "compute_volume" do vol_uid = n.uid
			if n.title == "reset_box"      do reset_uid = n.uid
			if n.title == "self_rec"       do rec_uid = n.uid
		}
	}
	testing.expect(t, vol_uid > 0 && reset_uid > 0 && rec_uid > 0, "must locate all 3 test procs")
	if vol_uid == 0 || reset_uid == 0 || rec_uid == 0 do return

	vol_pos := engine.vg_find_node(&g, vol_uid).pos
	sib_orig := vol_pos + {340.0, 20.0}
	sib_uid := engine.vg_add_node(&g, .Math_Float, sib_orig)

	// Expand `compute_volume` in-place -> must lift Proc_Return AND push `sib_uid` clear!
	exp_ok, exp_rec := vs.vs_compound_expand_node(&g, vol_uid, &shifts, false)
	testing.expect(t, exp_ok && !exp_rec, "compute_volume must expand cleanly in-place")

	bmin, bmax, bok := engine.vg_compute_inline_bubble_bounds(&g, vol_uid)
	testing.expect(t, bok, "compute_volume must produce valid bubble bounds")
	sib_n := engine.vg_find_node(&g, sib_uid)
	sib_min, sib_max := vs.vs_compound_node_effective_rect(&g, sib_n)
	testing.expect(t, !_ce_rects_overlap(bmin, bmax, sib_min, sib_max), "delta-shift must push sibling clear of expanded bubble")
	testing.expect(t, sib_n.pos != sib_orig, "sibling must have shifted from its colliding coordinate")

	// Collapse `compute_volume` -> must destroy transient children AND restore exact sibling coordinates!
	col_ok := vs.vs_compound_collapse_node(&g, vol_uid, &shifts)
	testing.expect(t, col_ok, "compute_volume collapse must succeed")
	sib_after := engine.vg_find_node(&g, sib_uid).pos
	testing.expectf(t, abs(sib_after.x - sib_orig.x) < 0.01 && abs(sib_after.y - sib_orig.y) < 0.01,
		"collapse must restore sibling to exact original position (want %v, got %v)", sib_orig, sib_after)
	rem_children := 0
	for n in g.nodes do if n.inline_parent_uid == vol_uid do rem_children += 1
	testing.expect_value(t, rem_children, 0)

	// Recursive nested expansion: expand `cleanup_box` Call_Proc inside `reset_box`!
	call_uid := 0
	for n in g.nodes {
		if n.inline_parent_uid == reset_uid && n.kind == .Call_Proc && n.hot_proc_target == "cleanup_box" {
			call_uid = n.uid
			break
		}
	}
	testing.expect(t, call_uid > 0, "reset_box must contain lifted Call_Proc('cleanup_box')")
	if call_uid > 0 {
		nest_ok, nest_rec := vs.vs_compound_expand_node(&g, call_uid, &shifts, false)
		testing.expect(t, nest_ok && !nest_rec, "nested cleanup_box call must expand into a nested sub-bubble")
		grand_cnt := 0
		for n in g.nodes do if n.inline_parent_uid == call_uid do grand_cnt += 1
		testing.expectf(t, grand_cnt >= 2, "nested sub-bubble must contain Entry + lifted engine.comp_zero (got %d)", grand_cnt)

		// Collapsing outer `reset_box` must recursively clean up BOTH direct children AND nested grandchildren!
		testing.expect(t, vs.vs_compound_collapse_node(&g, reset_uid, &shifts), "outer collapse must succeed")
		leftover := 0
		for n in g.nodes {
			if n.inline_parent_uid == reset_uid || n.inline_parent_uid == call_uid do leftover += 1
		}
		testing.expect_value(t, leftover, 0)
	}

	// Self-recursion guard: expanding `self_rec(...)` inside `self_rec` must be cleanly blocked!
	rec_call_uid := 0
	for n in g.nodes {
		if n.inline_parent_uid == rec_uid && n.kind == .Call_Proc && n.hot_proc_target == "self_rec" {
			rec_call_uid = n.uid
			break
		}
	}
	testing.expect(t, rec_call_uid > 0, "self_rec must contain recursive Call_Proc('self_rec')")
	if rec_call_uid > 0 {
		r_ok, r_blocked := vs.vs_compound_expand_node(&g, rec_call_uid, &shifts, false)
		testing.expect(t, !r_ok && r_blocked, "self-recursive call expansion must be blocked cleanly by ancestor cycle guard")
	}
}

// 3. Verifies Option B Free-Space Pocket expansion (tethered, zero sibling movement, zero overlap)
//    and `.bodin` V3 serialization skipping transient nodes while round-tripping `inline_expanded`!
@(test)
test_option_b_free_space_pocket_tether_and_bodin_v3_roundtrip :: proc(t: ^testing.T) {
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	prev_alloc := context.allocator
	context.allocator = mem.tracking_allocator(&track)
	defer {
		free_all(context.temp_allocator)
		context.allocator = prev_alloc
		testing.expectf(t, len(track.allocation_map) == 0, "leaked %d allocations", len(track.allocation_map))
		testing.expectf(t, len(track.bad_free_array) == 0, "detected %d bad frees", len(track.bad_free_array))
		mem.tracking_allocator_destroy(&track)
	}

	src := `package pocket_demo

compute_scale :: proc(x: f32) -> f32 {
	return x * 2.0
}
`
	g: engine.Visual_Graph
	defer engine.vg_destroy_graph(&g)
	_, ok_l := engine.vg_lift_odin_source_to_graph(&g, src, "pocket_demo", context.temp_allocator)
	testing.expect(t, ok_l, "pocket_demo must lift cleanly")

	scale_uid := 0
	for n in g.nodes {
		if n.inline_parent_uid == 0 && n.kind == .Odin_Function_Node && n.title == "compute_scale" {
			scale_uid = n.uid
			break
		}
	}
	testing.expect(t, scale_uid > 0, "must find compute_scale node")
	if scale_uid == 0 do return

	scale_pos := engine.vg_find_node(&g, scale_uid).pos
	sib_orig  := scale_pos + {320.0, 0.0}
	sib_uid   := engine.vg_add_node(&g, .Math_Float, sib_orig)

	shifts: vs.VS_Bubble_Shift_Map
	defer vs.vs_bubble_shift_map_destroy(&shifts)

	// Shift+Expand (Option B Free-Space Pocket): must NOT disturb sibling AND must not overlap it!
	p_ok, p_rec := vs.vs_compound_expand_node(&g, scale_uid, &shifts, prefer_pocket = true)
	testing.expect(t, p_ok && !p_rec, "Option B free-space pocket expand must succeed")
	sn := engine.vg_find_node(&g, scale_uid)
	testing.expect_value(t, sn.inline_tether_origin_uid, scale_uid)
	testing.expect(t, engine.vg_find_node(&g, sib_uid).pos == sib_orig, "Option B pocket expand must not move sibling nodes")

	pmin, pmax, pok := engine.vg_compute_inline_bubble_bounds(&g, scale_uid)
	smin, smax := vs.vs_compound_node_effective_rect(&g, engine.vg_find_node(&g, sib_uid))
	testing.expect(t, pok && !_ce_rects_overlap(pmin, pmax, smin, smax), "Option B free-space pocket must not overlap sibling")

	// Serialize to `.bodin` V3 binary & deserialize: transient nodes must not bloat disk,
	// and `inline_expanded` must persist and automatically re-materialize lifted nodes on load!
	raw_b3 := engine.vg_serialize_bodin_v3(&g, {10, 20}, 1.0, 0, context.temp_allocator)
	testing.expect(t, len(raw_b3) > 0, "vg_serialize_bodin_v3 must succeed")

	rt: engine.Visual_Graph
	defer engine.vg_destroy_graph(&rt)
	_, _, _, ok_rt := engine.vg_parse_bodin_v3(&rt, raw_b3)
	testing.expect(t, ok_rt, "vg_parse_bodin_v3 must succeed")

	rt_scale_uid := 0
	for n in rt.nodes {
		if n.inline_parent_uid == 0 && n.kind == .Odin_Function_Node && n.title == "compute_scale" {
			testing.expect(t, n.inline_expanded, "inline_expanded bit 19 must persist through .bodin V3 round-trip")
			rt_scale_uid = n.uid
		}
	}
	testing.expect(t, rt_scale_uid > 0, "must find compute_scale after round-trip")
	rt_children := 0
	for n in rt.nodes do if n.inline_parent_uid == rt_scale_uid do rt_children += 1
	testing.expectf(t, rt_children >= 2, "round-tripped expanded node must re-materialize its lifted visual children (got %d)", rt_children)
}

// 4. Verifies Condition / Math_Expr adaptive box + card width metrics never overflow and
//    typing a longer condition nudges colliding right-hand siblings smoothly in +X.
@(test)
test_math_expr_adaptive_width_and_sibling_nudge :: proc(t: ^testing.T) {
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	prev_alloc := context.allocator
	context.allocator = mem.tracking_allocator(&track)
	defer {
		free_all(context.temp_allocator)
		context.allocator = prev_alloc
		testing.expectf(t, len(track.allocation_map) == 0, "leaked %d allocations", len(track.allocation_map))
		testing.expectf(t, len(track.bad_free_array) == 0, "detected %d bad frees", len(track.bad_free_array))
		mem.tracking_allocator_destroy(&track)
	}

	short_box, short_card := engine.vg_math_expr_layout_metrics("c == nil")
	long_box, long_card   := engine.vg_math_expr_layout_metrics("c == nil || (c.speed > 10.0 && c.active)")
	testing.expectf(t, short_box >= 76.0 && short_card > short_box + 40.0,
		"short Condition box (%.1f) must fit comfortably inside card (%.1f)", short_box, short_card)
	testing.expectf(t, long_box > short_box && long_card > short_card && long_card > long_box + 40.0,
		"long Condition box (%.1f) must grow smoothly inside card (%.1f)", long_box, long_card)
	testing.expect(t, long_card <= 460.0, "card width must remain capped at 460px")

	g: engine.Visual_Graph
	defer engine.vg_destroy_graph(&g)

	cond_uid   := engine.vg_add_node(&g, .Math_Expr, {100.0, 100.0})
	branch_uid := engine.vg_add_node(&g, .Branch_If, {100.0 + short_card + 24.0, 100.0})
	left_uid   := engine.vg_add_node(&g, .Math_Float, {-180.0, 100.0})

	cond_n := engine.vg_find_node(&g, cond_uid)
	delete(cond_n.math_expr)
	cond_n.math_expr = strings.clone("c == nil || (c.speed > 10.0 && c.active)")

	before_branch_x := engine.vg_find_node(&g, branch_uid).pos.x
	before_left_x   := engine.vg_find_node(&g, left_uid).pos.x

	vs.vs_nudge_siblings_after_node_grow(&g, cond_uid, short_card, long_card, 28.0)

	after_branch_x := engine.vg_find_node(&g, branch_uid).pos.x
	after_left_x   := engine.vg_find_node(&g, left_uid).pos.x
	testing.expectf(t, after_branch_x >= 100.0 + long_card + 28.0 - 0.5,
		"right-hand Branch sibling must nudge clear of widened Condition (got %.1f, need >= %.1f)",
		after_branch_x, 100.0 + long_card + 28.0)
	testing.expect(t, after_branch_x > before_branch_x, "Branch must have moved right")
	testing.expect_value(t, after_left_x, before_left_x)
}

// 5. Verifies freeform inline Odin type parsing, arbitrary type preservation (f16, pointers,
//    arrays, bit_set, bit_field, local structs/enums), and prefix-preserving autocomplete!
@(test)
test_inline_odin_type_parser_and_autocomplete :: proc(t: ^testing.T) {
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	prev_alloc := context.allocator
	context.allocator = mem.tracking_allocator(&track)
	defer {
		free_all(context.temp_allocator)
		context.allocator = prev_alloc
		testing.expectf(t, len(track.allocation_map) == 0, "leaked %d allocations", len(track.allocation_map))
		testing.expectf(t, len(track.bad_free_array) == 0, "detected %d bad frees", len(track.bad_free_array))
		mem.tracking_allocator_destroy(&track)
	}

	// Prefix splitter must preserve vector literals while splitting container/pointer prefixes.
	p1, e1 := vs.vs_split_type_prefix("[3]f32")
	testing.expect_value(t, p1, "")
	testing.expect_value(t, e1, "[3]f32")

	p2, e2 := vs.vs_split_type_prefix("[dynamic]^f16")
	testing.expect_value(t, p2, "[dynamic]^")
	testing.expect_value(t, e2, "f16")

	p3, e3 := vs.vs_split_type_prefix("[8]u16")
	testing.expect_value(t, p3, "[8]")
	testing.expect_value(t, e3, "u16")

	src := `package gpu_types_demo

TestMarker :: struct {
	speed: f32,
}

DamageFlags :: enum u8 {
	Fire,
	Ice,
}

PackedHeader :: bit_field u8 {
	active: bool | 1,
	tier:   u8   | 3,
}
`
	g: engine.Visual_Graph
	defer engine.vg_destroy_graph(&g)
	_, ok_l := engine.vg_lift_odin_source_to_graph(&g, src, "gpu_types_demo", context.temp_allocator)
	testing.expect(t, ok_l, "gpu_types_demo must lift cleanly")

	// Parsing `f16` must preserve custom_type_name="f16" and emit `f16` verbatim via vg_var_odin_type_ex!
	pt_f16, ck_f16, fl_f16, cust_f16, canon_f16 := vs.vs_parse_odin_type_expr("f16", &g, context.temp_allocator)
	testing.expect_value(t, ck_f16, engine.VG_Container_Kind.Single)
	testing.expect_value(t, fl_f16, i32(0))
	testing.expect_value(t, cust_f16, "f16")
	testing.expect_value(t, canon_f16, "f16")
	v_f16 := engine.VG_Var_Decl{name = "half_val", pin_type = pt_f16, container_kind = ck_f16, custom_type_name = cust_f16}
	testing.expect_value(t, engine.vg_var_odin_type_ex(&g, v_f16, context.temp_allocator), "f16")

	// Parsing `[dynamic]f16` must preserve dynamic array of GPU `f16`!
	pt_df16, ck_df16, _, cust_df16, _ := vs.vs_parse_odin_type_expr("[dynamic]f16", &g, context.temp_allocator)
	testing.expect_value(t, ck_df16, engine.VG_Container_Kind.Dynamic_Array)
	testing.expect_value(t, cust_df16, "f16")
	v_df16 := engine.VG_Var_Decl{name = "gpu_buf", pin_type = pt_df16, container_kind = ck_df16, custom_type_name = cust_df16}
	testing.expect_value(t, engine.vg_var_odin_type_ex(&g, v_df16, context.temp_allocator), "[dynamic]f16")

	// Parsing `[3]f32` must stay `.Single` Vec3 (not Fixed_Array(3, f32))!
	pt_v3, ck_v3, _, _, _ := vs.vs_parse_odin_type_expr("[3]f32", &g, context.temp_allocator)
	testing.expect_value(t, ck_v3, engine.VG_Container_Kind.Single)
	testing.expect_value(t, pt_v3, hot.Hot_Pin_Type.Vec3)

	// Parsing `^TestMarker` and `bit_set[DamageFlags; u8]` must round-trip verbatim!
	pt_ptr, ck_ptr, _, cust_ptr, _ := vs.vs_parse_odin_type_expr("^TestMarker", &g, context.temp_allocator)
	v_ptr := engine.VG_Var_Decl{name = "ref", pin_type = pt_ptr, container_kind = ck_ptr, custom_type_name = cust_ptr}
	testing.expect_value(t, engine.vg_var_odin_type_ex(&g, v_ptr, context.temp_allocator), "^TestMarker")

	pt_bs, ck_bs, _, cust_bs, _ := vs.vs_parse_odin_type_expr("bit_set[DamageFlags; u8]", &g, context.temp_allocator)
	v_bs := engine.VG_Var_Decl{name = "flags", pin_type = pt_bs, container_kind = ck_bs, custom_type_name = cust_bs}
	testing.expect_value(t, engine.vg_var_odin_type_ex(&g, v_bs, context.temp_allocator), "bit_set[DamageFlags; u8]")

	// Prefix-preserving autocomplete: `[dynamic]f1` -> `[dynamic]f16`, `^Test` -> `^TestMarker`, `Pack` -> `PackedHeader`!
	s_f16 := vs.vs_collect_odin_type_suggestions(&g, "[dynamic]f1", 12, context.temp_allocator)
	found_df16 := false
	for sg in s_f16 do if sg.insert_text == "[dynamic]f16" do found_df16 = true
	testing.expect(t, found_df16, "autocomplete for '[dynamic]f1' must suggest '[dynamic]f16'")

	s_ptr := vs.vs_collect_odin_type_suggestions(&g, "^Test", 12, context.temp_allocator)
	found_ptr := false
	for sg in s_ptr do if sg.insert_text == "^TestMarker" do found_ptr = true
	testing.expect(t, found_ptr, "autocomplete for '^Test' must suggest '^TestMarker'")

	s_bf := vs.vs_collect_odin_type_suggestions(&g, "Pack", 12, context.temp_allocator)
	found_bf := false
	for sg in s_bf do if sg.insert_text == "PackedHeader" do found_bf = true
	testing.expect(t, found_bf, "autocomplete for 'Pack' must suggest local bit_field 'PackedHeader'")
}
