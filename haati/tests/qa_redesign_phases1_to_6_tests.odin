package tests

import "core:mem"
import "core:strings"
import "core:testing"
import "../engine"
import cc "haati:editor/code_canvas"
import cs "haati:editor/code_studio"
import nc "haati:editor/node_canvas"
import thm "haati:editor/theme"
import vs "haati:editor/visual_script"
import widgets "haati:editor/widgets"
import cad_csg "haati:packages/cad_csg"
import im "haati:external/odin-imgui"

// Phase 1: Verifies theme DPI/UI scaling helpers (`set_ui_scale`, `px`, `em`, `row_h`).
@(test)
test_phase1_theme_ui_scale_helpers :: proc(t: ^testing.T) {
	prev := thm.get_ui_scale()
	defer thm.set_ui_scale(prev)

	thm.set_ui_scale(1.5)
	testing.expect(t, abs(thm.get_ui_scale() - 1.5) < 0.001, "set_ui_scale(1.5) must persist")
	testing.expect(t, abs(thm.px(100.0) - 150.0) < 0.01, "px(100) at 1.5x must be 150")
	testing.expect(t, abs(thm.em(2.0) - 45.0) < 0.01, "em(2.0) at 1.5x must be 45 (2 * 15 * 1.5)")
	testing.expect(t, thm.row_h() >= 30.0, "row_h() at 1.5x must scale cleanly")

	// Clamp guard
	thm.set_ui_scale(0.1)
	testing.expect(t, thm.get_ui_scale() >= 0.60, "set_ui_scale must clamp low values >= 0.60")
	thm.set_ui_scale(9.0)
	testing.expect(t, thm.get_ui_scale() <= 2.50, "set_ui_scale must clamp high values <= 2.50")
}

// Phase 4: Verifies complete 34+ struct field tag autocomplete (struct-context guard, multi-tag,
// type-ranked scoring, single-quote rescue, Stage-A diagnostic, and 1-click Quick-Fix).
@(test)
test_phase4_struct_tag_autocomplete_and_quote_quickfix :: proc(t: ^testing.T) {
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

	// 1. Inside struct field backtick: multi-tag completion preserves earlier quoted tags!
	src_multi := "package demo\nFoo :: struct {\n\tspeed: f32 `range:\"0, 10\" hi`,\n}\n"
	cpos_multi := strings.index(src_multi, "hi`,") + 2
	items_m, rep_m, ok_m := cs.query_directive_or_tag_completions(src_multi, cpos_multi, context.temp_allocator)
	testing.expect(t, ok_m && len(items_m) > 0, "Multi-tag backtick completion must trigger after earlier quoted tag")
	testing.expect_value(t, src_multi[rep_m:cpos_multi], "hi")
	found_hide := false
	for it in items_m {
		if it.label == "hide" { found_hide = true; break }
	}
	testing.expect(t, found_hide, "Multi-tag completion for 'hi' must suggest `hide`")

	// 2. Numeric field type ranking: on `f32` with empty query inside `` `| ``, `range:"0, 10"` ranks above `color`!
	src_num := "package demo\nFoo :: struct {\n\tspeed: f32 ``,\n}\n"
	cpos_num := strings.index(src_num, "``") + 1
	items_n, _, ok_n := cs.query_directive_or_tag_completions(src_num, cpos_num, context.temp_allocator)
	testing.expect(t, ok_n && len(items_n) >= 10, "Empty backtick inside struct field must list rich tag catalog")
	range_rank, color_rank := 999, 999
	for it, idx in items_n {
		if it.label == `range:"0, 10"` do range_rank = idx
		if it.label == "color" do color_rank = idx
		testing.expect(t, !strings.has_prefix(it.label, "json:"), "Zero-JSON policy: struct tag autocomplete must not suggest json: tags")
	}
	testing.expectf(t, range_rank < color_rank, "On f32 field, range must rank ahead of color (range=%d, color=%d)", range_rank, color_rank)

	// 3. Raw backtick string inside a proc body MUST NOT trigger struct field tag completions!
	src_proc := "package demo\nfoo :: proc() {\n\ts := `hi`\n}\n"
	cpos_proc := strings.index(src_proc, "hi`") + 2
	_, _, ok_p := cs.query_directive_or_tag_completions(src_proc, cpos_proc, context.temp_allocator)
	testing.expect(t, !ok_p, "Raw backtick string inside a proc body must NOT trigger struct tag completions")

	// 4. Mistaken single-quoted `'hide'` on struct field -> autocomplete rescue + Stage-A diagnostic + 1-click Quick-Fix!
	src_sq := "package demo\nTestMarker :: struct {\n\tspeed: f32 'hide',\n}\n"
	diags := cs.lint_struct_field_quote_tags(src_sq, "test.odin", context.temp_allocator)
	testing.expectf(t, len(diags) == 1 && diags[0].line == 3, "Single-quoted struct tag must emit 1 Stage-A diagnostic on line 3 (got %d)", len(diags))
	if len(diags) == 1 {
		testing.expect(t, strings.contains(diags[0].message, "backticks"), "Diagnostic must explain backtick syntax")
		qfs := cs.build_line_quick_fixes(src_sq, 3, diags[0].message, false, context.temp_allocator)
		found_fix := false
		for qf in qfs {
			if qf.kind == .Replace_Line && strings.contains(qf.replacement, "`hide`") {
				found_fix = true
				break
			}
		}
		testing.expect(t, found_fix, "Quick-Fix must offer 1-click conversion from 'hide' to `hide`")
	}

	// 5. Bare tag keyword right after `<field>: <type> <prefix>` (`speed: f32 hi|` -> `` `hide` ``)
	bare_src := "TestMarker :: struct {\n\tspeed: f32 hi\n}\n"
	bare_cur := strings.index(bare_src, " hi") + 3
	bare_items, _, bare_ok := cs.query_directive_or_tag_completions(bare_src, bare_cur, context.temp_allocator)
	testing.expect(t, bare_ok && len(bare_items) > 0, "Bare tag keyword after struct field type must suggest backtick-wrapped tags")
	has_bare_hide := false
	for bi in bare_items {
		if bi.insert_text == "`hide`" do has_bare_hide = true
	}
	testing.expect(t, has_bare_hide, "Bare `hi` after struct field type must offer backtick-wrapped `` `hide` ``")

	// 6. Verify GI-off explicit opt-in toggles default OFF & smooth GTAO power
	testing.expect(t, !engine.graphics_settings.probe_diffuse_gi_when_gi_off, "probe_diffuse_gi_when_gi_off must default false")
	testing.expect(t, !engine.graphics_settings.ambient_enclosure_when_gi_off, "ambient_enclosure_when_gi_off must default false")
	testing.expect(t, engine.graphics_settings.gtao_power <= 1.30, "default gtao_power must be softened <= 1.30")
}

// Phase 5 & 6: Verifies `reset_TestMarker` pointer nil-guard lifting, non-overlapping compound expand,
// non-runaway backward corridor wire routing, and struct field `hide` / container type lifting.
@(test)
test_phase5_and_6_expand_lifting_wire_router_and_struct_tags :: proc(t: ^testing.T) {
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

	src := `package sandbox_demo

import "haati:engine"

@(component={menu="Sandbox/TestMarker"})
TestMarker :: struct {
	using base: engine.CompData,
	speed:      f32 ` + "`range:\"0, 20\"`" + `,
	secret:     []f32 ` + "`hide`" + `,
	slots:      [4]i32,
}

reset_TestMarker :: proc(c: ^TestMarker) {
	if c == nil do return
	c.speed = 1.0
}
`
	g: engine.Visual_Graph
	defer engine.vg_destroy_graph(&g)
	_, ok_l := engine.vg_lift_odin_source_to_graph(&g, src, "sandbox_demo", context.temp_allocator)
	testing.expect(t, ok_l, "sandbox_demo must lift cleanly")

	// Phase 6: Verify struct fields lifted `hide` tag and container types accurately!
	testing.expect(t, len(g.structs) == 1 && g.structs[0].name == "TestMarker", "Expected TestMarker struct")
	if len(g.structs) == 1 {
		st := g.structs[0]
		found_speed, found_secret, found_slots := false, false, false
		for fld in st.fields {
			switch fld.name {
			case "speed":
				found_speed = true
				testing.expect(t, !fld.is_hidden, "speed should NOT be hidden")
			case "secret":
				found_secret = true
				testing.expect(t, fld.is_hidden, "secret with `hide` tag MUST lift is_hidden=true")
				testing.expect_value(t, engine.vg_struct_field_odin_type(&g, fld, context.temp_allocator), "[]f32")
			case "slots":
				found_slots = true
				testing.expect_value(t, engine.vg_struct_field_odin_type(&g, fld, context.temp_allocator), "[4]i32")
			}
		}
		testing.expect(t, found_speed && found_secret && found_slots, "All 3 TestMarker fields must lift cleanly")
	}

	// Phase 5: Verify `reset_TestMarker` auto-expanded cleanly with `Branch_If` + `Proc_Return` (not 1 mashed Odin_Stmt)
	// and ZERO overlapping cards inside the bubble!
	host_uid := 0
	for n in g.nodes {
		if n.inline_parent_uid == 0 && n.kind == .Odin_Function_Node && n.title == "reset_TestMarker" {
			host_uid = n.uid
			break
		}
	}
	testing.expect(t, host_uid > 0, "Expected reset_TestMarker Odin_Function_Node")
	if host_uid > 0 {
		has_entry, has_branch, has_return, has_set_speed, has_opaque_stmt := false, false, false, false, false
		child_idxs := make([dynamic]int, 0, 8, context.temp_allocator)
		for &n, ni in g.nodes {
			if n.inline_parent_uid != host_uid do continue
			append(&child_idxs, ni)
			if n.kind == .Custom_Proc_Entry do has_entry = true
			if n.kind == .Branch_If         do has_branch = true
			if n.kind == .Proc_Return       do has_return = true
			if n.kind == .Set_Variable && n.var_name == "c.speed" {
				has_set_speed = true
				testing.expect(t, len(n.inputs) > 1 && abs(n.inputs[1].default_f32 - 1.0) < 0.001, "Set c.speed must capture 1.0 literal default")
				_, miss := vs.vg_node_missing_var_name(&g, &n)
				testing.expect(t, !miss, "Set c.speed must NOT be flagged as MISSING VAR")
			}
			if n.kind == .Odin_Function_Node do has_opaque_stmt = true
		}
		testing.expect(t, has_entry && has_branch && has_return && has_set_speed, "reset_TestMarker inline expand must lift nil-guard AND c.speed = 1.0 into visual nodes")
		testing.expect(t, !has_opaque_stmt, "reset_TestMarker must lift cleanly with ZERO opaque Odin_Stmt fallback blobs")

		// Verify pairwise zero overlap between all children inside the expanded bubble!
		for a_k in 0 ..< len(child_idxs) {
			na := &g.nodes[child_idxs[a_k]]
			a_min, a_max := vs.vs_compound_node_effective_rect(&g, na)
			for b_k in a_k + 1 ..< len(child_idxs) {
				nb := &g.nodes[child_idxs[b_k]]
				b_min, b_max := vs.vs_compound_node_effective_rect(&g, nb)
				overlaps := a_min.x < b_max.x && a_max.x > b_min.x && a_min.y < b_max.y && a_max.y > b_min.y
				testing.expectf(t, !overlaps, "Expanded bubble children '%s' and '%s' must NOT overlap!", na.title, nb.title)
			}
		}
	}

	// Phase 5: Corridor wire router must NEVER shoot 160px runaway above overlapping cards on backward wires!
	obstacles := [2]nc.Canvas_Obstacle_Rect{
		{node_id = 0, min = {100, 100}, max = {410, 240}},
		{node_id = 1, min = {320, 100}, max = {640, 260}}, // Deliberately overlapping obstacle
	}
	from := im.Vec2{410, 150}
	to   := im.Vec2{320, 150}
	route := nc.canvas_route_wire_avoiding_obstacles(from, to, .Electronic_45, 1.0, obstacles[:], 0, 1)
	min_y := f32(1e9)
	for pi in 0 ..< route.count {
		if route.pts[pi].y < min_y do min_y = route.pts[pi].y
	}
	testing.expectf(t, min_y >= 40.0, "Corridor wire router must stay bounded above cards instead of 160px chimney runaway (min_y=%.1f)", min_y)
}

// Regression test for `_wire_batch_worker` `(start, end)` vs `(start, count)` bounds-check trap
// on multi-core `job_parallel_for` when a Blueprint canvas opens with >= 4 wires!
@(test)
test_parallel_wire_batch_routing_bounds_safe :: proc(t: ^testing.T) {
	if engine.job_system_worker_count() == 0 {
		engine.job_system_init(4)
	}
	obstacles := [2]nc.Canvas_Obstacle_Rect{
		{node_id = 10, min = {200, 100}, max = {440, 220}},
		{node_id = 11, min = {520, 140}, max = {760, 280}},
	}
	for wire_n in ([3]int{4, 16, 64}) {
		reqs := make([]nc.Canvas_Wire_Route_Req, wire_n, context.temp_allocator)
		outs := make([]nc.Canvas_Wire_Route, wire_n, context.temp_allocator)
		for i in 0 ..< wire_n {
			y := f32(80 + (i % 12) * 28)
			reqs[i] = nc.Canvas_Wire_Route_Req{
				from     = {120, y},
				to       = {820, y + 20},
				ignore_a = 10,
				ignore_b = 11,
			}
		}
		nc.canvas_route_wires_batch_parallel(reqs, outs, .Electronic_45, 1.0, obstacles[:])
		for i in 0 ..< wire_n {
			testing.expectf(t, outs[i].count >= 2, "Parallel wire route %d/%d must populate valid polyline", i, wire_n)
			testing.expectf(t, abs(outs[i].pts[0].x - reqs[i].from.x) < 0.01, "Route %d start must match request", i)
			testing.expectf(t, abs(outs[i].pts[outs[i].count - 1].x - reqs[i].to.x) < 0.01, "Route %d end must match request", i)
		}
	}
}

// Verifies the Typed Wildcard `Expression` / `Condition` node upgrade:
// - Auto-bool output on comparisons/logic (`a == b || a == c`, `c == nil`, `name == "hero"`)
// - Wildcard input pin type adoption from connected upstream wires (`Int`, `String`, `Bool`, `Raw_Ptr`)
// - Bytecode VM evaluation for polymorphic `==`, `||`, `&&`, `!`, `"string"`, and `nil`
// - Plain-English hover translation & beginner mistake linter (`if a = b or a = c` -> `a == b || a == c`)
@(test)
test_wildcard_expression_condition_vm_translator_and_linter :: proc(t: ^testing.T) {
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

	// 1. Boolean detection, var extraction (skipping string literals & `nil`), plain-English hover & linter
	testing.expect(t, engine.vg_math_expr_is_boolean_expr("a == b || a == c"), "comparison + OR must infer bool output")
	testing.expect(t, engine.vg_math_expr_is_boolean_expr("!invincible"), "unary ! must infer bool output")
	testing.expect(t, !engine.vg_math_expr_is_boolean_expr("x * 2.0 + sin(t)"), "arithmetic must keep float output")
	testing.expect(t, !engine.vg_math_expr_is_boolean_expr("a == b ? 1.0 : 0.0"), "ternary must not force bool output")

	vars_str := engine.vg_math_expr_extract_vars(`name == "hero" || c == nil`, context.temp_allocator)
	testing.expect_value(t, len(vars_str), 2)
	if len(vars_str) == 2 {
		testing.expect_value(t, vars_str[0], "name")
		testing.expect_value(t, vars_str[1], "c")
	}

	plain := engine.vg_math_expr_describe_plain_english("a == b || a == c", context.temp_allocator)
	testing.expect(t, strings.contains(plain, "True when") && strings.contains(plain, "equals") && strings.contains(plain, "OR"),
		"Plain-English translator must explain == and || cleanly")

	has_h, _, fix_e := engine.vg_math_expr_lint_beginner_syntax("if a = b or a = c", context.temp_allocator)
	testing.expect(t, has_h, "Linter must catch leading `if`, single `=`, and word `or`")
	testing.expect_value(t, fix_e, "a == b || a == c")

	has_h2, _, fix_e2 := engine.vg_math_expr_lint_beginner_syntax("not ready and tag = \"fire\"", context.temp_allocator)
	testing.expect(t, has_h2, "Linter must catch `not`, `and`, `=` while preserving strings")
	testing.expect_value(t, fix_e2, `!ready && tag == "fire"`)

	clean_h, _, _ := engine.vg_math_expr_lint_beginner_syntax(`name == "and or =" && !invincible`, context.temp_allocator)
	testing.expect(t, !clean_h, "Valid Odin expression (even with words inside quotes) must produce zero lint hints")

	// 2. Wildcard pin adoption + Bytecode VM evaluation (`a == b || a == c` on Int + `name == "hero"` on String)
	g: engine.Visual_Graph
	g.name = strings.clone("wildcard_expr_test")
	defer engine.vg_destroy_graph(&g)

	append(&g.variables, engine.VG_Var_Decl{name = strings.clone("a"), pin_type = .Int, default_int = 7})
	append(&g.variables, engine.VG_Var_Decl{name = strings.clone("b"), pin_type = .Int, default_int = 3})
	append(&g.variables, engine.VG_Var_Decl{name = strings.clone("c"), pin_type = .Int, default_int = 7})
	append(&g.variables, engine.VG_Var_Decl{name = strings.clone("hero_name"), pin_type = .String, default_str = strings.clone("hero")})
	append(&g.variables, engine.VG_Var_Decl{name = strings.clone("matched_int"), pin_type = .Bool})
	append(&g.variables, engine.VG_Var_Decl{name = strings.clone("matched_str"), pin_type = .Bool})

	u_init := engine.vg_add_node(&g, .Event_Init, {0, 0})
	u_ga   := engine.vg_add_node(&g, .Get_Variable, {0, 120}, "a")
	u_gb   := engine.vg_add_node(&g, .Get_Variable, {0, 180}, "b")
	u_gc   := engine.vg_add_node(&g, .Get_Variable, {0, 240}, "c")
	u_gn   := engine.vg_add_node(&g, .Get_Variable, {0, 300}, "hero_name")

	u_ci := engine.vg_add_node(&g, .Math_Expr, {240, 120}, "a == b || a == c")
	u_cs := engine.vg_add_node(&g, .Math_Expr, {240, 300}, `hero == "hero"`)
	u_si := engine.vg_add_node(&g, .Set_Variable, {520, 0}, "matched_int")
	u_ss := engine.vg_add_node(&g, .Set_Variable, {760, 0}, "matched_str")

	append(&g.wires, engine.VG_Wire{from_uid = u_ga, from_pin = 0, to_uid = u_ci, to_pin = 0})
	append(&g.wires, engine.VG_Wire{from_uid = u_gb, from_pin = 0, to_uid = u_ci, to_pin = 1})
	append(&g.wires, engine.VG_Wire{from_uid = u_gc, from_pin = 0, to_uid = u_ci, to_pin = 2})
	append(&g.wires, engine.VG_Wire{from_uid = u_gn, from_pin = 0, to_uid = u_cs, to_pin = 0})
	append(&g.wires, engine.VG_Wire{from_uid = u_init, from_pin = 0, to_uid = u_si, to_pin = 0})
	append(&g.wires, engine.VG_Wire{from_uid = u_ci,   from_pin = 0, to_uid = u_si, to_pin = 1})
	append(&g.wires, engine.VG_Wire{from_uid = u_si,   from_pin = 0, to_uid = u_ss, to_pin = 0})
	append(&g.wires, engine.VG_Wire{from_uid = u_cs,   from_pin = 0, to_uid = u_ss, to_pin = 1})

	n_ci := engine.vg_find_node(&g, u_ci)
	n_cs := engine.vg_find_node(&g, u_cs)
	engine.vg_sync_math_expr_pins(&g, n_ci)
	engine.vg_sync_math_expr_pins(&g, n_cs)

	testing.expect_value(t, n_ci.title, "Condition")
	testing.expect_value(t, n_ci.inputs[0].pin_type, engine.VG_Pin_Def{pin_type = .Int}.pin_type)
	testing.expect_value(t, n_ci.outputs[0].pin_type, engine.VG_Pin_Def{pin_type = .Bool}.pin_type)
	testing.expect_value(t, n_cs.inputs[0].pin_type, engine.VG_Pin_Def{pin_type = .String}.pin_type)
	testing.expect_value(t, n_cs.outputs[0].pin_type, engine.VG_Pin_Def{pin_type = .Bool}.pin_type)

	// Wildcard connection validator accepts typed values and rejects Exec/Delegate
	wc_ok_str, _ := engine.vg_can_connect_math_expr_wildcard(engine.VG_Pin_Def{pin_type = .String})
	wc_ok_ptr, _ := engine.vg_can_connect_math_expr_wildcard(engine.VG_Pin_Def{pin_type = .Raw_Ptr})
	wc_ok_exec, _ := engine.vg_can_connect_math_expr_wildcard(engine.VG_Pin_Def{pin_type = .Exec})
	testing.expect(t, wc_ok_str && wc_ok_ptr && !wc_ok_exec, "Wildcard validator must accept typed values and reject Exec")

	// Compile and run on the Register Bytecode VM
	bb: engine.VG_Runtime_Blackboard
	defer engine.vg_destroy_blackboard(&bb)
	engine.vg_sync_blackboard(&g, &bb)
	ok_run := engine.vg_vm_run_entry(&g, &bb, {}, 1.0 / 60.0, u_init)
	testing.expect(t, ok_run, "Wildcard Condition VM execution must succeed")
	testing.expect(t, bb.slots[4].val_bool, "7 == 3 || 7 == 7 must evaluate to true on VM")
	testing.expect(t, bb.slots[5].val_bool, `hero_name == "hero" must evaluate to true on VM`)

	// Transpiler must emit exact native Odin without wrapping string literals or int comparisons in f32()
	odin_out := vs.transpile_graph_to_clean_v2_odin(&g, "", context.temp_allocator, "wildcard_expr_test")
	testing.expectf(t, strings.contains(odin_out, "st.a == st.b || st.a == st.c"), "Transpiler must emit exact native Odin comparison:\n%s", odin_out)
	testing.expectf(t, strings.contains(odin_out, `string(st.hero_name) == "hero"`), "Transpiler must substitute outer ident while preserving string literal untouched:\n%s", odin_out)
}

// Seamless Polish Phase 2: Verifies slim `CSGVolume` (`<= 608 B`), zero Faker allocation on
// plain Brush Volumes, and leak-free binary TLV round-trip of optional `faker_data`.
@(test)
test_seamless_polish_csg_slim_and_faker_tlv_roundtrip :: proc(t: ^testing.T) {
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

	testing.expectf(t, size_of(cad_csg.CSGVolume) <= 608, "CSGVolume must stay <= 608 bytes, got %d", size_of(cad_csg.CSGVolume))

	// Plain Brush_Volume holds zero Faker payload
	plain: cad_csg.CSGVolume
	cad_csg.reset_CSGVolume(&plain)
	defer cad_csg.cleanup_CSGVolume(&plain)
	testing.expect(t, len(plain.faker_data) == 0 && cad_csg.csg_faker(&plain) == nil, "Plain Brush_Volume must not allocate faker_data")

	// Faker_Mesh allocates 1 CSG_Faker_State and round-trips cleanly through binary Scene TLV
	src_vol: cad_csg.CSGVolume
	cad_csg.reset_CSGVolume(&src_vol)
	defer cad_csg.cleanup_CSGVolume(&src_vol)
	src_vol.kind = .Faker_Mesh
	fk := cad_csg.csg_ensure_faker(&src_vol)
	fk.mesh_guid   = engine.Asset_GUID{1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16}
	fk.margin      = 0.075
	fk.mesh_offset = {1.25, -0.5, 2.0}
	fk.mesh_scale  = {1.5, 1.5, 1.5}

	encoded, ok_enc := engine.tlv_encode_any(&src_vol, typeid_of(cad_csg.CSGVolume), context.allocator)
	defer delete(encoded)
	testing.expect(t, ok_enc && len(encoded) > 0, "tlv_encode_any(CSGVolume) must produce non-empty bytes")

	dst_vol: cad_csg.CSGVolume
	cad_csg.reset_CSGVolume(&dst_vol)
	defer cad_csg.cleanup_CSGVolume(&dst_vol)
	ok_dec := engine.tlv_decode_into(encoded, &dst_vol, typeid_of(cad_csg.CSGVolume), context.allocator)
	testing.expect(t, ok_dec, "tlv_decode_into(CSGVolume) must succeed")
	dst_fk := cad_csg.csg_faker(&dst_vol)
	testing.expect(t, dst_fk != nil, "Decoded Faker_Mesh must restore faker_data")
	if dst_fk != nil {
		testing.expect_value(t, dst_fk.mesh_guid, fk.mesh_guid)
		testing.expect(t, abs(dst_fk.margin - 0.075) < 1e-4, "Decoded faker margin must match")
		testing.expect(t, abs(dst_fk.mesh_offset.x - 1.25) < 1e-4 && abs(dst_fk.mesh_scale.y - 1.5) < 1e-4, "Decoded faker transform must match")
	}
}

// Seamless Polish Phase 3: Verifies universal cursor-anchored scroll zoom & grid reflow math.
@(test)
test_seamless_polish_scroll_zoom_anchor_and_grid_reflow :: proc(t: ^testing.T) {
	// 1D invariant: content coordinate under cursor remains identical after zoom in & out
	old_scroll := f32(420.0)
	cursor_rel := f32(180.0)
	old_scale  := f32(1.0)
	new_scale  := f32(1.45)
	new_scroll := widgets.compute_mouse_anchored_scroll(old_scroll, cursor_rel, old_scale, new_scale, 600.0)
	before_pt  := (old_scroll + cursor_rel) / old_scale
	after_pt   := (new_scroll + cursor_rel) / new_scale
	testing.expectf(t, abs(after_pt - before_pt) < 0.01, "Cursor-anchored zoom drifted: before=%.3f after=%.3f", before_pt, after_pt)

	// Clamping invariant: zooming out near top never returns negative scroll
	neg_guard := widgets.compute_mouse_anchored_scroll(10.0, 200.0, 1.5, 0.8, 600.0)
	testing.expect(t, neg_guard >= 0.0, "compute_mouse_anchored_scroll must never produce negative scroll")

	// Grid reflow invariant: hovering item #20 in a 6-col grid (row 3, col 2, frac 0.5)
	// reflowing to a 4-col grid (row 5, col 0, frac 0.5) pins item #20 under the same cursor_rel_y!
	old_pitch := f32(100.0)
	new_pitch := f32(140.0)
	cy := f32(150.0)
	old_sy := f32(3.5) * old_pitch - cy // item #20 (row 3, col 2) centered at cy
	reflow_sy := widgets.compute_grid_reflow_anchored_scroll(
		old_sy, 2.5 * old_pitch, cy,
		6, old_pitch, old_pitch,
		4, new_pitch, 50,
	)
	expected_sy := f32(5.5) * new_pitch - cy
	testing.expectf(t, abs(reflow_sy - expected_sy) < 0.1, "Grid reflow must pin item #20 at row 5.5: got %.2f expected %.2f", reflow_sy, expected_sy)
}

// Seamless Polish Phase 4A & 4B: Verifies anonymous-struct global var linter acceptance
// (`_splash: struct { ... }`), read-only Odin stdlib classification, and `#+build ignore` skip.
@(test)
test_seamless_polish_ide_stdlib_guard_and_anon_struct_linter :: proc(t: ^testing.T) {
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

	// Valid anonymous-struct/enum/bit_field global variable declarations must emit 0 lint errors
	splash_src := `package widgets

@(private = "file")
_splash: struct {
	tex:    rawptr,
	failed: bool,
}
`
	diags := cs.lint_odin_keyword_typos(splash_src, "splash_logo.odin", context.temp_allocator)
	testing.expectf(t, len(diags) == 0, "Anonymous struct global `_splash: struct { ... }` must yield 0 lint errors, got %d", len(diags))

	// Bundled Odin stdlib paths must classify as stdlib + read-only (NOT Core Engine Script!)
	testing.expect(t, cs.is_odin_stdlib_path("tools/odin/base/intrinsics/intrinsics.odin"), "tools/odin/base/ must be Odin stdlib")
	testing.expect(t, cs.is_odin_stdlib_path("C:/dev/Haati_Engine/tools/odin/core/fmt/fmt.odin"), "tools/odin/core/ must be Odin stdlib")
	testing.expect(t, cs.is_odin_stdlib_path("tools/odin/vendor/sdl3/sdl3.odin"), "tools/odin/vendor/ must be Odin stdlib")
	testing.expect(t, !cs.is_engine_script_path("tools/odin/base/intrinsics/intrinsics.odin"), "Odin stdlib must NOT be flagged as Core Engine Script")
	testing.expect(t, cs.is_protected_readonly_script_path("tools/odin/base/intrinsics/intrinsics.odin"), "Odin stdlib must be read-only")
	testing.expect(t, !cs.is_odin_stdlib_path("core_components/cad_csg/component_csg_volume.odin"), "Core engine component must NOT be Odin stdlib")
	testing.expect(t, cs.is_engine_script_path("core_components/cad_csg/component_csg_volume.odin"), "Core engine component must still classify as Engine Script")

	// `#+build ignore` doc stubs (like `intrinsics.odin`) must skip delimiter balance errors
	stub_src := "#+build ignore\npackage intrinsics\nsimd_approx_recip :: proc(x: #simd[N]T) -> #simd[N]T where type_is_float(T) ---\n"
	testing.expect(t, cs.odin_source_has_build_ignore(stub_src), "Must detect #+build ignore directive")
	testing.expect(t, len(cs.check_odin_delimiter_balance(stub_src, context.temp_allocator)) == 0, "Build-ignored doc stub must skip delimiter mismatch noise")
}

// Seamless Polish Phase 4C: Verifies caret eviction on fold collapse, normal-mode header-click
// temporary peek + auto-collapse on leave, gutter pin override, and unclosed-`}` fold survival.
@(test)
test_seamless_polish_folding_eviction_peek_and_unclosed_brace :: proc(t: ^testing.T) {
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

	fm: cc.Fold_Map
	cc.fold_map_init(&fm, context.allocator)
	defer cc.fold_map_destroy(&fm)

	regs := [?]cc.Fold_Region{
		{start_line = 3, end_line = 8, header_key = "alpha :: proc() {"},
		{start_line = 10, end_line = 15, header_key = "beta :: proc() {"},
	}
	cc.fold_map_set_regions(&fm, regs[:], 16)

	// 1. Collapsing alpha while caret is inside line 5 -> eviction moves caret to line 3
	testing.expect(t, cc.fold_map_toggle_pin(&fm, 3, 16), "Toggle collapse on line 3 must succeed")
	testing.expect(t, fm.regions[0].collapsed, "alpha must be collapsed")
	ev_ln, evicted := cc.fold_map_evict_line_from_collapsed(&fm, 5)
	testing.expect(t, evicted && ev_ln == 3, "Caret inside collapsed alpha (line 5) must evict to line 3")

	// 2. Normal mode (smart_auto_collapse == false): clicking header line 3 temporarily expands alpha
	testing.expect(t, !fm.smart_auto_collapse, "Test starts with Smart Fold OFF")
	testing.expect(t, cc.fold_map_handle_caret_move(&fm, 3, true, 16), "Clicking collapsed header must temporarily expand")
	testing.expect(t, !fm.regions[0].collapsed && fm.regions[0].temp_expanded && !fm.regions[0].pinned_open, "alpha must be temp_expanded")

	// Moving caret inside alpha (line 5) keeps it open
	_ = cc.fold_map_handle_caret_move(&fm, 5, false, 16)
	testing.expect(t, !fm.regions[0].collapsed, "Moving inside temp-expanded alpha must keep it open")

	// Moving caret outside alpha (line 11) auto-collapses alpha back!
	testing.expect(t, cc.fold_map_handle_caret_move(&fm, 11, false, 16), "Leaving temp-expanded alpha must auto-collapse it")
	testing.expect(t, fm.regions[0].collapsed && !fm.regions[0].temp_expanded, "alpha must auto-collapse after leaving")

	// Pinning via gutter arrow keeps alpha open even after moving away
	testing.expect(t, cc.fold_map_toggle_pin(&fm, 3, 16), "Gutter pin expand must succeed")
	testing.expect(t, !fm.regions[0].collapsed && fm.regions[0].pinned_open, "alpha must be pinned_open")
	_ = cc.fold_map_handle_caret_move(&fm, 12, false, 16)
	testing.expect(t, !fm.regions[0].collapsed, "Pinned-open block must stay open after caret leaves")

	// 3. Header-key preservation across line shifts: collapse beta, shift lines by +4 -> stays collapsed!
	testing.expect(t, cc.fold_map_toggle_pin(&fm, 10, 16), "Collapse beta")
	shifted := [?]cc.Fold_Region{
		{start_line = 7, end_line = 12, header_key = "alpha :: proc() {"},
		{start_line = 14, end_line = 19, header_key = "beta :: proc() {"},
	}
	cc.fold_map_set_regions(&fm, shifted[:], 20)
	testing.expect(t, fm.regions[1].collapsed, "beta collapsed state must survive line shift via header_key")

	// 4. Unclosed `}` mid-edit in proc A must NOT swallow or destroy proc B's fold region!
	broken_src := `package fold_test

proc_a :: proc() {
	x := 1
	// closing brace temporarily deleted mid-edit

proc_b :: proc() {
	y := 2
	z := 3
}
`
	ast_folds := cs.compute_ast_fold_regions(broken_src, context.temp_allocator)
	found_b := false
	for fr in ast_folds {
		if strings.has_prefix(fr.header_text, "proc_b :: proc") {
			found_b = true
			testing.expect(t, fr.end_line > fr.start_line, "proc_b fold must retain valid multi-line span")
		}
		if strings.has_prefix(fr.header_text, "proc_a :: proc") {
			testing.expect(t, fr.end_line < 7, "unclosed proc_a must not swallow proc_b")
		}
	}
	testing.expect(t, found_b, "Deleting '}' inside proc_a must preserve proc_b's fold region")
}
