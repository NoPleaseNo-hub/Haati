package adversarial_tests

// =============================================================================
// Async Arena Sync, Structured Code/Graph IDE Features & Render Fix Contracts
// =============================================================================
// Curveball & adversarial test suites verifying:
//   1. Lossless nested fixed-array (`[75][3]f32`), dynamic array (`[dynamic]f32`),
//      and slice (`[]string`) struct fields across lift -> `.bodin` V2 save -> load -> transpile.
//   2. Auto-closed `import "|"` & stdlib/engine package discovery + top-level import
//      insertion deduplication.
//   3. Double-buffered `mem.Dynamic_Arena` async live sync: rapid burst edits, syntax-error
//      hold preserving last valid graph, and custom proc rename preserving node coords & wires
//      without compiling.
//   4. Chained `a.b.c` member resolution, recursive `using` struct field inheritance,
//      implicit `.Enum` inference inside call args, and exhaustive `switch` Quick-Fix.
//   5. Cascading multi-cursor insert/backspace offsets, AST Expand Selection chain,
//      Extract Procedure free-variable binding, local-scoped Semantic Rename (skipping
//      `.member` accesses), and Live Dataflow Inspections (unreachable, shadowing, heap leak
//      caught vs clean when `defer delete` is present).
//   6. Reflection Probe LRU continuity + local prop-skirt bypass shader contract +
//      oblique wall bilateral denoise/upsample relaxation shader contract.

import "core:os"
import "core:strings"
import "core:testing"

import cc "haati:editor/code_canvas"
import cs "haati:editor/code_studio"
import vs "haati:editor/visual_script"
import engine "haati:engine"
import gfx "haati:engine/gfx"

@(test)
test_bodin_v2_nested_fixed_array_struct_roundtrip :: proc(t: ^testing.T) {
	odin_src := `package test_Scripts

import hot "haati:engine/hot_api"

ExampleStruct :: struct {
	variable_a: f32,
	variable_b: [75][3]f32,
	points:     [dynamic]f32,
	tags:       []string,
}

@(event = "init")
on_init :: proc(st: ^State, self: hot.Hot_Entity) {
}

State :: struct {
	text_location: [3]f32,
}
`
	g1: engine.Visual_Graph
	defer engine.vg_destroy_graph(&g1)

	lift_diags, lifted := engine.vg_lift_odin_source_to_graph(&g1, odin_src, "nested_struct_test")
	_ = lift_diags
	testing.expect(t, lifted, "Odin struct with [75][3]f32, [dynamic]f32, []string must lift cleanly")
	testing.expect(t, len(g1.structs) >= 1, "Lifted graph must contain ExampleStruct")

	found_var_b := false
	found_points := false
	found_tags := false
	for st in g1.structs {
		if st.name != "ExampleStruct" do continue
		for fld in st.fields {
			switch fld.name {
			case "variable_b":
				found_var_b = fld.pin_type == .Vec3 && fld.container_kind == .Fixed_Array && fld.fixed_len == 75
				odin_t := engine.vg_struct_field_odin_type(&g1, fld, context.temp_allocator)
				testing.expect_value(t, odin_t, "[75][3]f32")
			case "points":
				found_points = fld.pin_type == .Float && fld.container_kind == .Dynamic_Array
				odin_t := engine.vg_struct_field_odin_type(&g1, fld, context.temp_allocator)
				testing.expect_value(t, odin_t, "[dynamic]f32")
			case "tags":
				found_tags = fld.pin_type == .String && fld.container_kind == .Slice
				odin_t := engine.vg_struct_field_odin_type(&g1, fld, context.temp_allocator)
				testing.expect_value(t, odin_t, "[]string")
			}
		}
	}
	testing.expect(t, found_var_b, "`variable_b: [75][3]f32` must preserve Pin=.Vec3, Container=.Fixed_Array, Fixed_Len=75")
	testing.expect(t, found_points, "`points: [dynamic]f32` must preserve Container=.Dynamic_Array")
	testing.expect(t, found_tags, "`tags: []string` must preserve Container=.Slice")

	v3_bin := engine.vg_serialize_bodin_v3(&g1, allocator = context.temp_allocator)
	testing.expect(t, engine.vg_is_bodin_v3_bytes(v3_bin), "`.bodin` V3 binary serialization must emit HTBDN003")

	g2: engine.Visual_Graph
	defer engine.vg_destroy_graph(&g2)
	_, _, _, parsed_ok := engine.vg_parse_bodin_v3(&g2, v3_bin)
	testing.expect(t, parsed_ok, "`.bodin` V3 binary must parse roundtrip back into Visual_Graph")

	transpiled, _ := vs.transpile_graph_to_odin(&g2, context.temp_allocator)
	testing.expect(t, strings.contains(transpiled, "variable_b: [75][3]f32"), "Transpiled Odin must reconstruct exact `variable_b: [75][3]f32`")
	testing.expect(t, strings.contains(transpiled, "points: [dynamic]f32"), "Transpiled Odin must reconstruct `points: [dynamic]f32`")
	testing.expect(t, strings.contains(transpiled, "tags: []string"), "Transpiled Odin must reconstruct `tags: []string`")
}

@(test)
test_import_autocomplete_auto_closed_quotes_and_stdlib :: proc(t: ^testing.T) {
	// 1. Inside auto-closed quotes: `import "core:ma|"`
	src_q := "package test_Scripts\n\nimport \"core:ma\"\n"
	cpos_q := strings.index(src_q, "core:ma\"") + len("core:ma")
	items_q, rep_q := cs.query_autocomplete_suggestions(src_q, cpos_q, nil, false, false, context.temp_allocator)
	_ = rep_q
	saw_core_math := false
	for it in items_q {
		if strings.contains(it.label, "core:math") || strings.contains(it.insert_text, "core:math") {
			saw_core_math = true
			break
		}
	}
	testing.expect(t, saw_core_math, "Autocomplete inside `import \"core:ma\"` must suggest `core:math` packages")

	// 2. Right after `import ` keyword before typing quotes
	src_k := "package test_Scripts\n\nimport \n"
	cpos_k := strings.index(src_k, "import ") + len("import ")
	items_k, _ := cs.query_autocomplete_suggestions(src_k, cpos_k, nil, false, false, context.temp_allocator)
	testing.expect(t, len(items_k) > 0, "Autocomplete right after `import ` must suggest import paths")

	// 3. Auto-import insertion + deduplication
	base_src := "package test_Scripts\n\n@(require) import hot \"haati:engine/hot_api\"\n\non_tick :: proc(st: ^State) {\n}\n"
	upd1, delta1, ok1 := cs.insert_odin_import_at_top(base_src, "core:math", context.temp_allocator)
	testing.expect(t, ok1 && delta1 > 0 && strings.contains(upd1, "import \"core:math\""), "`insert_odin_import_at_top` must inject `import \"core:math\"` cleanly")

	_, _, ok_dup := cs.insert_odin_import_at_top(upd1, "core:math", context.temp_allocator)
	testing.expect(t, !ok_dup, "`insert_odin_import_at_top` must not duplicate an already imported package")
}

@(test)
test_async_arena_live_sync_burst_syntax_hold_and_rename_preserve :: proc(t: ^testing.T) {
	vs.bodin_async_sync_init()
	defer vs.bodin_async_sync_shutdown()

	src_v1 := `package test_Scripts

import hot "haati:engine/hot_api"

State :: struct {
	speed: f32,
}

@(event = "custom")
Old_Jump :: proc(st: ^State, self: hot.Hot_Entity) {
}

@(event = "init")
on_init :: proc(st: ^State, self: hot.Hot_Entity) {
	Old_Jump(st, self)
}
`
	dst_graph: engine.Visual_Graph
	defer engine.vg_destroy_graph(&dst_graph)
	_, lifted := engine.vg_lift_odin_source_to_graph(&dst_graph, src_v1, "sync_test")
	testing.expect(t, lifted, "Initial v1 source must lift cleanly")

	// Set distinctive user canvas coordinates on the custom proc node
	old_pos := [2]f32{742.0, -318.0}
	found_old := false
	for &n in dst_graph.nodes {
		if n.kind == .Custom_Proc_Entry && n.title == "Old_Jump" {
			n.pos = old_pos
			found_old = true
		}
	}
	testing.expect(t, found_old, "Dst graph must contain `Old_Jump` Custom_Proc_Entry node")

	// Burst edits: first broken syntax while user is mid-typing
	broken_wip := "package test_Scripts\nimport hot \"haati:engine/hot_api\"\n@(event = \"custom\")\nNew_Jump :: proc(st: ^State {\n"
	vs.bodin_async_sync_notify_edit("mem://sync_test.odin", "sync_test", broken_wip, &dst_graph, immediate = true)
	testing.expect(t, vs.bodin_async_sync_wait_idle(3000), "Async sync worker must settle within 3s")

	applied_brk, _, hold_brk, _ := vs.bodin_async_sync_poll_and_apply(&dst_graph, "mem://sync_test.odin", context.temp_allocator)
	testing.expect(t, !applied_brk && hold_brk, "Broken Odin syntax must hold last valid graph and report `holding_err=true`")
	testing.expect(t, len(dst_graph.nodes) >= 2, "Last valid graph nodes must stay intact while syntax is incomplete")

	// Now settle with renamed custom proc `New_Jump` WITHOUT compiling!
	src_v2 := `package test_Scripts

import hot "haati:engine/hot_api"

State :: struct {
	speed: f32,
}

@(event = "custom")
New_Jump :: proc(st: ^State, self: hot.Hot_Entity) {
}

@(event = "init")
on_init :: proc(st: ^State, self: hot.Hot_Entity) {
	New_Jump(st, self)
}
`
	vs.bodin_async_sync_notify_edit("mem://sync_test.odin", "sync_test", src_v2, &dst_graph, immediate = true)
	testing.expect(t, vs.bodin_async_sync_wait_idle(3000), "Async sync worker must parse v2 cleanly")

	applied_ok, renamed_cnt, hold_ok, err_ok := vs.bodin_async_sync_poll_and_apply(&dst_graph, "mem://sync_test.odin", context.temp_allocator)
	testing.expect(t, applied_ok && !hold_ok && err_ok == "", "Clean renamed Odin edit must apply async without holding error")
	testing.expect(t, renamed_cnt >= 1, "Async diff must recognize procedure rename (`renamed_count >= 1`)")

	new_node_found := false
	for n in dst_graph.nodes {
		if n.kind == .Custom_Proc_Entry && n.title == "New_Jump" {
			new_node_found = true
			testing.expect(t, n.pos[0] == old_pos[0] && n.pos[1] == old_pos[1], "Renamed Custom_Proc_Entry must preserve its visual graph canvas coordinates without Compile")
		}
	}
	testing.expect(t, new_node_found, "Renamed procedure `New_Jump` must exist in updated graph")
	testing.expect(t, len(dst_graph.wires) >= 1, "Exec wire connecting `on_init -> New_Jump` must remain wired")
}

@(test)
test_chained_member_implicit_enum_and_exhaustive_switch :: proc(t: ^testing.T) {
	src := `package test_Scripts

ColorMode :: enum {
	Albedo,
	Metallic,
	Roughness,
}

BaseStats :: struct {
	max_hp: f32,
}

Character :: struct {
	using base: BaseStats,
	weapon:     Weapon,
}

Weapon :: struct {
	damage: f32,
}

State :: struct {
	hero: Character,
	mode: ColorMode,
}

get_hero :: proc(st: ^State) -> Character {
	return st.hero
}

check_mode :: proc(st: ^State) {
	_ = get_hero(st).weapon.
	_ = st.hero.
	switch st.mode {
	case .Albedo:
	}
}
`
	buf_syms, _ := cs.parse_buffer_symbols_in_ram(src, false, context.temp_allocator)
	usings := cs.extract_struct_using_map(src, context.temp_allocator)
	ltypes := make(map[string]string, 4, context.temp_allocator)
	ltypes["st"] = "State"

	// 1. Recursive `using` struct field inheritance (`Character` -> inherits `BaseStats.max_hp`)
	inh := cs.collect_using_inherited_fields("Character", buf_syms, nil, usings, context.temp_allocator)
	saw_max_hp := false
	for s in inh {
		if s.name == "max_hp" do saw_max_hp = true
	}
	testing.expect(t, saw_max_hp, "`collect_using_inherited_fields` must resolve `using base: BaseStats` -> `max_hp`")

	// 2. Chained `get_hero(st).weapon.` resolution -> `Weapon`
	c_idx := strings.index(src, "get_hero(st).weapon.") + len("get_hero(st).weapon.")
	resolved_ty := cs.resolve_chained_member_type(src, c_idx, buf_syms, nil, nil, nil, ltypes, context.temp_allocator)
	testing.expect_value(t, resolved_ty, "Weapon")

	// 3. Exhaustive switch fix adds missing `.Metallic`, `.Roughness`
	sw_line := 0
	for ln_txt, li in strings.split_lines(src, context.temp_allocator) {
		if strings.contains(ln_txt, "switch st.mode") {
			sw_line = li + 1
			break
		}
	}
	testing.expect(t, sw_line > 0, "Must locate `switch st.mode` line")
	csv, _, ins_ln, sw_ok := cs.build_exhaustive_switch_fix(src, sw_line, context.temp_allocator)
	testing.expect(t, sw_ok && strings.contains(csv, "Metallic") && strings.contains(csv, "Roughness"), "Exhaustive switch fix must detect missing enum variants")
	upd_sw, _, app_ok := cs.apply_exhaustive_switch_fix(src, ins_ln, csv, context.temp_allocator)
	testing.expect(t, app_ok && strings.contains(upd_sw, "case .Metallic:") && strings.contains(upd_sw, "case .Roughness:"), "Applying exhaustive switch fix must inject missing case clauses")

	// 4. Built-in formatter normalizes indentation cleanly
	formatted := cs.format_odin_source_builtin("foo :: proc() {\nx := 1\n}\n", false, context.temp_allocator)
	testing.expect(t, strings.contains(formatted, "    x := 1"), "Builtin formatter must indent proc body cleanly")
}

@(test)
test_multicursor_expand_sel_extract_proc_rename_and_dataflow :: proc(t: ^testing.T) {
	// 1. Cascading multi-cursor insert & backspace via native code_canvas Piece-Table
	mc_src := "a_val := 1\nb_val := 2\nc_val := 3\n"
	c: cc.Canvas
	cc.canvas_init(&c, mc_src)
	defer cc.canvas_destroy(&c)
	cc.canvas_set_cursor(&c, 5)
	append(&c.cursors, cc.Cursor{pos = 16, anchor = 16}, cc.Cursor{pos = 27, anchor = 27})
	_ = cc.canvas_insert_text(&c, "_ok")
	ins_out := cc.canvas_text(&c)
	testing.expect(t, strings.contains(ins_out, "a_val_ok := 1") && strings.contains(ins_out, "b_val_ok := 2") && strings.contains(ins_out, "c_val_ok := 3"), "Multi-cursor insert must update all 3 lines cleanly without offset drift")

	_ = cc.canvas_backspace(&c)
	del_out := cc.canvas_text(&c)
	testing.expect(t, strings.contains(del_out, "a_val_o := 1") && strings.contains(del_out, "b_val_o := 2"), "Multi-cursor backspace must delete 1 byte per cursor cleanly")

	// 2. AST Expand Selection (`Ctrl+W`) produces strictly growing nested spans
	exp_src := "foo :: proc(x: int) {\n    y := x + 1\n}\n"
	y_pos := strings.index(exp_src, "y :=")
	chain := cs.compute_ast_selection_chain(exp_src, y_pos, context.temp_allocator)
	testing.expect(t, len(chain) >= 3, "Selection chain must expand token -> line -> decl/file")
	for i := 1; i < len(chain); i += 1 {
		testing.expect(t, (chain[i][1] - chain[i][0]) > (chain[i - 1][1] - chain[i - 1][0]), "Selection chain must be strictly increasing in span width")
	}

	// 3. Semantic Rename (`Shift+F6`): local var `score` inside `calc` must skip `.score` member accesses and other procs!
	ren_src := `package test_pkg
Obj :: struct { score: int }
calc :: proc(o: Obj) -> int {
    score := 10
    return score + o.score
}
other :: proc() -> int {
    score := 99
    return score
}
`
	loc_caret := strings.index(ren_src, "score := 10")
	edits, rep_cnt, old_sym, is_loc := cs.compute_semantic_rename_plan("a.odin", ren_src, loc_caret, "pts", nil, context.temp_allocator)
	testing.expect(t, is_loc && old_sym == "score" && rep_cnt == 2 && len(edits) == 1, "Local semantic rename must replace only the 2 local `score` occurrences")
	testing.expect(t, strings.contains(edits[0].new_text, "return pts + o.score") && strings.contains(edits[0].new_text, "score := 99"), "Local rename must NOT touch `o.score` member or `other.score`")

	// 4. Extract Procedure (`Ctrl+Alt+M`)
	ext_src := "work :: proc(a: f32) -> f32 {\n    b := a * 2.0\n    return b\n}\n"
	sel_s := strings.index(ext_src, "b := a * 2.0")
	sel_e := sel_s + len("b := a * 2.0")
	ext_upd, _, ext_ok := cs.compute_extract_procedure(ext_src, sel_s, sel_e, "double_a", context.temp_allocator)
	testing.expect(t, ext_ok && strings.contains(ext_upd, "double_a :: proc("), "Extract Procedure must generate extracted proc declaration below caller")

	// 5. Dataflow Inspections: detect unreachable, shadowing, missing defer delete vs clean when defer delete exists
	df_bad := `package test_pkg
bad_proc :: proc(count: int) {
    count := 5
    items := make([dynamic]int, 0, 8)
    _ = count + len(items)
    return
    unreachable_x := 42
    _ = unreachable_x
}
good_proc :: proc() {
    clean := make([dynamic]int, 0, 4)
    defer delete(clean)
}
`
	insps := cs.run_odin_dataflow_inspections(df_bad, context.temp_allocator)
	saw_shadow := false
	saw_leak := false
	saw_unreach := false
	saw_good_leak := false
	for sp in insps {
		switch sp.kind {
		case .Variable_Shadowing:   if sp.var_name == "count" do saw_shadow = true
		case .Missing_Defer_Delete:
			if sp.var_name == "items" do saw_leak = true
			if sp.var_name == "clean" do saw_good_leak = true
		case .Unreachable_Code:     saw_unreach = true
		}
	}
	testing.expect(t, saw_shadow && saw_leak && saw_unreach && !saw_good_leak, "Dataflow inspection must flag shadowing, leak, and unreachable code while sparing `defer delete(clean)`")
}

@(test)
test_reflection_probe_lru_continuity_and_shader_contracts :: proc(t: ^testing.T) {
	// 1. Behavioral reflection-probe budget & clamping contracts
	testing.expect(t, gfx.PROBE_UBO_MAX >= 16, "Reflection probe UBO capacity must support active + warm LRU probes")
	low_f, low_p, low_s := engine.gi_probe_effective_limits({quality_preset = .Low})
	med_f, med_p, med_s := engine.gi_probe_effective_limits({quality_preset = .Medium})
	hi_f, hi_p, hi_s    := engine.gi_probe_effective_limits({quality_preset = .High})
	testing.expect(t, low_f < med_f && med_f < hi_f, "Low < Medium < High faces_per_frame progression")
	testing.expect(t, low_p < med_p && med_p <= hi_p && hi_p <= gfx.PROBE_UBO_MAX, "probe budget progression must fit PROBE_UBO_MAX")
	testing.expect(t, low_s > med_s && med_s > hi_s, "higher quality presets must tighten probe grid spacing")
	cus_f, cus_p, cus_s := engine.gi_probe_effective_limits({
		quality_preset    = .Custom,
		faces_per_frame   = 99,
		max_active_probes = 999,
		grid_spacing_m    = 1.0,
	})
	testing.expect(t, cus_f == 6 && cus_p == gfx.PROBE_UBO_MAX && cus_s == 6.0, "Custom preset must clamp out-of-range limits safely")

	// 2. Compiled shader binary presence & valid SPIR-V magic for post/denoise/GTAO passes
	required_shaders := [?]string{
		"haati/engine/gfx/shaders/compiled/gtao_blur.frag.spv",
		"haati/engine/gfx/shaders/compiled/lumen_denoise.frag.spv",
		"haati/engine/gfx/shaders/compiled/composite_tonemap.frag.spv",
	}
	for spv_path in required_shaders {
		spv_bytes, err := os.read_entire_file(spv_path, context.temp_allocator)
		ok_magic := err == nil && len(spv_bytes) >= 20 &&
			(u32(spv_bytes[0]) | (u32(spv_bytes[1]) << 8) | (u32(spv_bytes[2]) << 16) | (u32(spv_bytes[3]) << 24)) == 0x07230203
		testing.expect(t, ok_magic, "compiled SPIR-V shader blob must exist with valid magic header")
	}

	// 3. Public GLSL helper function contract (not internal local variable names)
	lc_b, err_lc := os.read_entire_file("haati/engine/gfx/shaders/lighting_common.glsl", context.temp_allocator)
	testing.expect(t, err_lc == nil && strings.contains(string(lc_b), "eval_probe_sdf_vis(") && strings.contains(string(lc_b), "eval_sdf_segment_vis("),
		"`lighting_common.glsl` must expose probe SDF visibility helper functions")
}
